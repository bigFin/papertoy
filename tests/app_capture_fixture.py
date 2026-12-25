# SPDX-License-Identifier: GPL-3.0-only
"""Exercise native app capture on isolated PipeWire graphs for either renderer."""
import contextlib
import json
import math
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess as sp
import time
import wave

A, B = "app-fixture-a", "app-fixture-b"
MIC, SINK, COLLISION = "app-fixture-mic", "app-fixture-sink", "app-fixture-collision"
CAPTURE = "paper-app-capture"


def until(description, probe, timeout=8):
    end = time.monotonic() + timeout
    while True:
        result = probe()
        if result:
            return result
        assert time.monotonic() < end, description
        time.sleep(0.05)


class Rig:
    def __init__(self, root, inherited, evidence):
        self.root = root
        root.mkdir()
        self.runtime = root / "run"
        self.runtime.mkdir(mode=0o700)
        self.config = root / "cfg" / "pipewire" / "pipewire.conf.d"
        self.config.mkdir(parents=True)
        self.logs = evidence or root
        self.logs.mkdir(parents=True, exist_ok=True)
        self.settings = dict(PIPEWIRE_RUNTIME_DIR=str(self.runtime), PIPEWIRE_REMOTE="pipewire-0",
                             PIPEWIRE_CORE="pipewire-0", XDG_CONFIG_HOME=str(root / "cfg"),
                             XDG_STATE_HOME=str(root / "state"), GIO_USE_VFS="local")
        self.env = {**inherited, **self.settings}
        for key in ("WIREPLUMBER_CONFIG_DIR", "PIPEWIRE_CONFIG_DIR", "PULSE_SERVER"):
            self.env.pop(key, None)
        self.lib = (Path(shutil.which("pw-record")).resolve().parent.parent / "lib/libpipewire-0.3.so.0").resolve(strict=True)
        self.shim = root / "test-interposer.so"
        sp.run(["cc", "-fPIC", "-shared", Path(__file__).with_name("pipewire_interpose.c"), "-ldl", "-o", self.shim], check=True)
        for node, amplitude in ((A, 22000), (B, 0)):
            with wave.open(str(root / (node + ".wav")), "wb") as wav:
                wav.setparams((2, 2, 48000, 0, "NONE", "not compressed"))
                period = b"".join(struct.pack("<hh", sample, sample) for sample in
                                  (int(amplitude * math.sin(math.tau * i / 800)) for i in range(800)))
                wav.writeframes(period * (60 * 25))

    def call(self, *cmd):
        return sp.check_output(cmd, env=self.env, timeout=5, stderr=sp.DEVNULL, text=True)

    def nodes(self):
        return {obj["info"]["props"].get("node.name"): obj for obj in json.loads(self.call("pw-dump", "Node"))}

    def properties(self, name):
        return self.nodes()[name]["info"]["props"]

    @contextlib.contextmanager
    def process(self, label, *cmd):
        with (self.logs / (label + ".log")).open("wb") as log, sp.Popen(cmd, env=self.env, stdout=log, stderr=log) as proc:
            try:
                yield proc
            finally:
                if proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=3)
                    except sp.TimeoutExpired:
                        proc.kill()
                        proc.wait(timeout=3)

    @staticmethod
    def device(name, cls):
        return ("{ factory.name = support.null-audio-sink "
                f"node.name = {name} media.class = {cls} audio.position = [ FL FR ] object.linger = true }}")

    @contextlib.contextmanager
    def server(self, label, kind=None, pads=0):
        sock = self.runtime / "pipewire-0"
        sock.unlink(missing_ok=True)
        startup = [f"{{ factory = metadata args = {{ metadata.name = pad-{n} }} }}" for n in range(pads)]
        if kind:
            startup.append("{ factory = adapter args = " + self.device(COLLISION, kind) + " }")
        startup += ["{ factory = adapter args = " + self.device(name, cls) + " }"
                    for name, cls in ((SINK, "Audio/Sink"), (MIC, "Audio/Source/Virtual"))]
        (self.config / "fixture.conf").write_text("context.objects = [\n" + "\n".join(startup) + "\n]\n")
        with self.process(label + "-pipewire", "pipewire") as server:
            until("private PipeWire socket", sock.is_socket)
            with self.process(label + "-policy", "wireplumber", "--profile=policy"):
                def policy_ready():
                    try:
                        return "Settings" in self.call("wpctl", "status")
                    except sp.CalledProcessError:
                        return False

                until("WirePlumber policy", policy_ready)
                nodes = self.nodes()
                for name in (SINK, MIC):
                    def set_default():
                        try:
                            self.call("wpctl", "set-default", str(nodes[name]["id"]))
                            return True
                        except sp.CalledProcessError:
                            return False

                    until(f"WirePlumber default {name}", set_default)
                yield server
        sock.unlink(missing_ok=True)

    def play(self, label, name):
        app_name = "Paper App A" if name == A else "Paper App B"
        return self.process(label, "pw-play", "--target", SINK, "-P",
                            f'{{ node.name = {name} application.name = "{app_name}" }}', self.root / (name + ".wav"))

    def prove_collision_is_linkable(self, label, serial):
        # This disposable control deliberately exercises the outdated numeric
        # target against the second daemon, not through either renderer.
        props = "{ node.name = collision-canary stream.capture.sink = false node.dont-fallback = true }"
        with self.process(label + "-canary", "pw-record", "--target", str(serial), "-P", props,
                          "--raw", "--rate", "48000", "--channels", "2", "--format", "s16", "/dev/null"):
            def linked():
                origin, edges = "", set()
                for line in self.call("pw-link", "-lo").splitlines():
                    if not line.startswith(" "):
                        origin = line
                    if origin.startswith(COLLISION + ":") and "|-> collision-canary:input_" in line:
                        edges.add(line.strip())
                return edges

            edges = until("collision endpoint can accept an unsafe numeric target", linked)
            print(f"{label} race control: unsafe numeric target made {len(edges)} link(s)", flush=True)

    @contextlib.contextmanager
    def watch(self, label):
        with self.process(label + "-links", "stdbuf", "-oL", "pw-link", "-lom") as monitor:
            watch = LinkWatch(self, self.logs / (label + "-links.log"), monitor)
            watch.fence()
            yield watch


class LinkWatch:
    def __init__(self, rig, log, monitor):
        self.rig, self.log, self.monitor = rig, log, monitor
        self.position = 0
        self.fences = 0

    def fence(self):
        # A new port is sent after all earlier link events on this connection.
        assert self.monitor.poll() is None
        name = f"app-fixture-fence-{self.fences}"
        self.fences += 1
        self.rig.call("pw-cli", "create-node", "adapter", self.rig.device(name, "Audio/Sink"))
        until("link subscription fence", lambda: f"+{name}:monitor_FL" in self.log.read_text())
        self.rig.call("pw-cli", "destroy", str(self.rig.nodes()[name]["id"]))

    def phase(self, label, allowed=None):
        self.fence()
        text = self.log.read_text()
        edges, origin = set(), None
        for line in text[self.position:].splitlines():
            if line.startswith(("+", "-", "*")) and not line[1:].startswith(" "):
                origin = line[1:]
            match = re.match(r"^\+\s+\|-> (.+)$", line)
            if match and match[1].startswith((CAPTURE + ":", "pw-record:")):
                edges.add((origin, match[1]))
        self.position = len(text)
        expected = {(f"{allowed}:output_{ch}", f"{CAPTURE}:input_{ch}") for ch in ("FL", "FR")} if allowed else set()
        assert edges == expected, (label, edges, expected, self.log)
        print(f"{label}: {sorted(edges)}", flush=True)


def quiet_for(client, seconds=0.65):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        assert client.quiet(), "audio was not silent"
        time.sleep(0.06)


def routing_overrides(rig, watch, launch):
    called = rig.logs / "routing-override-connect.log"
    called.unlink(missing_ok=True)
    env = {**rig.settings, "LD_PRELOAD": str(rig.shim), "PAPER_TEST_REAL_LIBRARY": str(rig.lib),
           "LD_LIBRARY_PATH": str(rig.lib.parent), "PAPER_TEST_CONNECT_CALLED": str(called)}
    with rig.play("override-loud-a", A):
        for label, key, value in (
            ("node-mic", "PIPEWIRE_NODE", str(rig.properties(MIC)["object.serial"])),
            ("node-sink", "PIPEWIRE_NODE", str(rig.properties(SINK)["object.serial"])),
            ("props-mic", "PIPEWIRE_PROPS", f'{{ target.object = "{MIC}" node.dont-fallback = false }}'),
            ("props-sink", "PIPEWIRE_PROPS", f'{{ target.object = "{SINK}" node.dont-fallback = false }}'),
            ("empty-node", "PIPEWIRE_NODE", ""),
            ("autoconnect", "PIPEWIRE_AUTOCONNECT", "false"),
            ("empty-autoconnect", "PIPEWIRE_AUTOCONNECT", ""),
        ):
            with launch(label, "paper app a", {**env, key: value}) as client:
                quiet_for(client, 1.1)
                assert CAPTURE not in rig.nodes(), (label, "unexpected capture node")
            assert not called.exists(), (label, "called pw_stream_connect")
            warning = f"per-app PipeWire capture refused: {key} can override stream routing".encode()
            stderr = client.logs()
            (rig.logs / (label + "-renderer.log")).write_bytes(stderr)
            assert stderr.count(warning) == 1, (label, stderr)
            watch.phase(f"{label} ({key}={value!r}): silent, zero connect calls, one warning, clean exit")

        # Empty PROPS applies no properties. A successful call also proves
        # that the connect interposer was active for the refused launches.
        with launch("empty-props", "paper app a", {**env, "PIPEWIRE_PROPS": "", "PIPEWIRE_LATENCY": "480/48000"}) as client:
            until("capture recovers with routing overrides removed", client.loud)
        assert called.read_text().splitlines()[0] == "pw_stream_connect"
        assert b"capture refused" not in client.logs()
        watch.phase("empty PROPS and latency only: connect detected, selected app audible", A)


def verify(root, env, launch, faults=True, evidence=None):
    rig = Rig(root, env, evidence)
    with rig.server("selection"), rig.watch("selection") as watch, rig.play("quiet-b", B):
        with launch("app-a", "paper app a", rig.settings) as a:
            quiet_for(a)
            with rig.play("loud-a", A):
                before = until("app A tone", a.loud)
            until("app A exact silence after stop", a.quiet)
            with rig.play("loud-a-restarted", A):
                after = until("app A tone after restart", a.loud)
        watch.phase(f"App A initial/recovered {before}, {after}", A)
        with rig.play("loud-a-control", A):
            with launch("app-b", "APP B", rig.settings) as b:
                until("native recorder for B", lambda: CAPTURE in rig.nodes())
                quiet_for(b)
            watch.phase("App B while loud A also plays", B)
            with launch("missing", "missing-app", rig.settings) as missing:
                quiet_for(missing)
                assert CAPTURE not in rig.nodes()
            watch.phase("missing app, no capture")
        routing_overrides(rig, watch, launch)
    if not faults:
        return

    with launch("unavailable", "paper app a", rig.settings) as client:
        quiet_for(client)
        with rig.server("crash") as daemon, rig.watch("crash") as watch, rig.play("before-crash", A):
            until("recover from missing socket", client.loud)
            watch.phase("unavailable socket recovered", A)
            daemon.kill()
            daemon.wait(timeout=3)
            until("crash clears energy", client.quiet)
        with rig.server("restarted"), rig.watch("restarted") as watch, rig.play("after-crash", A):
            until("recover after crash", client.loud)
            watch.phase("daemon crash recovered", A)

    blocker = root / "library-blocked"
    with rig.server("blocked"), rig.watch("blocked") as watch, rig.play("blocked-loud", A):
        settings = {**rig.settings, "LD_PRELOAD": str(rig.shim), "PAPER_TEST_BLOCK_LIBRARY": str(blocker)}
        with launch("silent-default", None, settings) as client:
            quiet_for(client)
            assert not blocker.exists(), "the silent default tried to dlopen PipeWire"
        watch.phase("silent default never tried to load PipeWire")
        with launch("missing-library", "paper app a", settings) as client:
            until("loader and PATH fallback attempted", lambda: blocker.exists() and len(blocker.read_text().splitlines()) >= 2)
            quiet_for(client)
            watch.phase("missing native library, no capture")

    for label, kind in (("mic", "Audio/Source"), ("sink", "Audio/Sink")):
        with rig.server(label + "-calibrate", kind):
            first_serial = rig.properties(COLLISION)["object.serial"]
        entered, release, returned = (root / f"{label}-{name}" for name in ("entered", "release", "returned"))
        settings = {**rig.settings, "LD_PRELOAD": str(rig.shim), "LD_LIBRARY_PATH": str(rig.lib.parent),
                    "PAPER_TEST_REAL_LIBRARY": str(rig.lib), "PAPER_TEST_ENTERED": str(entered),
                    "PAPER_TEST_RELEASE": str(release), "PAPER_TEST_RETURNED": str(returned)}
        with contextlib.ExitStack() as old:
            daemon = old.enter_context(rig.server(label + "-old"))
            watch = old.enter_context(rig.watch(label + "-old"))
            old.enter_context(rig.play(label + "-old-app", A))
            with launch(label + "-stale-serial", "paper app a", settings) as client:
                try:
                    serial = until("interposed pw_stream_connect reached", lambda: int(entered.read_text() or 0) if entered.exists() else 0)
                    assert serial == rig.properties(A)["object.serial"] and serial >= first_serial
                    watch.phase(f"{label} race: paused before stream connect")
                    daemon.kill()
                    daemon.wait(timeout=3)
                    old.close()
                    with rig.server(label + "-replacement", kind, serial - first_serial), rig.watch(label + "-replacement") as new:
                        props = rig.properties(COLLISION)
                        assert (props["object.serial"], props["media.class"]) == (serial, kind), props
                        rig.prove_collision_is_linkable(label, serial)
                        release.touch()
                        until("real pw_stream_connect returned on the old connection", lambda: returned.exists() and returned.read_text())
                        quiet_for(client, 1.2)
                        assert CAPTURE not in rig.nodes()
                        new.phase(f"{label} race: exact stale serial {serial} now {kind}, no links")
                        with rig.play(label + "-fresh-app", A):
                            until("app recovered after exact serial collision", client.loud)
                            new.phase(f"{label} race: recovery with collision endpoint still present", A)
                finally:
                    release.touch()

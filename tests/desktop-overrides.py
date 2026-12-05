#!/usr/bin/env python3
"""Sparse All Displays assignments, through real Rune controls on private mixed-scale Sway."""

import argparse
import contextlib
import json
from pathlib import Path
import re
import runpy
import signal
import subprocess as sp
import sys
import tempfile
import tomllib

S = runpy.run_path(str(Path(__file__).with_name("desktop-session.py")))
F, until, require, receipt, sway, live = (S[k] for k in ("F", "until", "require", "receipt", "sway", "live"))
MAIN, PEER, NEW = S["DISPLAY"], S["PEER"], "HEADLESS-3"


def field(d, mode, value):
    label = f"enter-{value}"

    def locate():
        for mask in (False, True):
            for line in F["read_ui"](d, label, mask):
                words = [w["text"].casefold() for w in line]
                want = mode.casefold().split()
                for i, w in enumerate(line):
                    if words[i : i + len(want)] == want:
                        last = line[i + len(want) - 1]
                        return int(last["left"]) + int(last["width"]) + 50, int(w["top"]) + int(w["height"]) // 2

    point = until("text field after " + mode, locate)
    F["click"](d, *point)
    d.run("wtype", "-s", "350", "-M", "ctrl", "-k", "a", "-m", "ctrl", "-d", "80", value, "-s", "120")
    receipt(d, label, control=mode, click=point, value=value)


def run(d, stack):
    all_ui = runpy.run_path(str(Path(__file__).with_name("desktop-all-displays.py")))
    audio = all_ui["A"]
    config = d.config / "pipewire/pipewire.conf.d/99-synthetic.conf"
    config.parent.mkdir(parents=True)
    config.write_text("context.spa-libs = { audiotestsrc = audiotestsrc/libspa-audiotestsrc }")
    receipt(d, "private audio", devices=audio["private_audio"](d, stack))
    monitor = all_ui["MONITOR"]
    stack.enter_context(audio["watch"](d, "whole-session", [monitor]))
    s = S["Session"](d, stack)

    def configure(out):
        sway(d, "output", out, "mode", "1280x960", "scale", "2", "pos", "1280", "0", "enable")
        outs = json.loads(d.run("swaymsg", "-rt", "get_outputs"))
        require({o["name"]: o["scale"] for o in outs if o["active"]} == {MAIN: 1, out: 2}, str(outs))

    configure(PEER)
    s.proxy.write_text(f"""#!{sys.executable}
import os,sys,json,hashlib
from pathlib import Path
with open({str(s.journal)!r},'a') as journal:
    print(json.dumps(dict(pid=os.getpid(),parent=os.getppid(),args=sys.argv[1:],managed=os.getenv('PAPERTOY_MANAGED'),source=hashlib.sha256(Path(sys.argv[-1]).read_bytes()).hexdigest())),file=journal)
fd=os.open({str(d.logs)!r}+'/wl-'+str(os.getpid())+'.log',os.O_CREAT|os.O_EXCL|os.O_WRONLY,0o600)
os.dup2(fd,2);os.close(fd);os.environ['WAYLAND_DEBUG']='client'
os.environ.update({F["renderer_env"](d)!r})
os.execv({str(d.args.renderer)!r},[{str(d.args.renderer)!r},*sys.argv[1:]])
""")
    s.proxy.chmod(0o700)
    # Pixel encodes both uniforms and which shader was submitted. An unexpected
    # dimension or rate is black in that channel and cannot pass any assertion.
    shader = """void mainImage(out vec4 c, in vec2 p) {
        vec2 s=iResolution.xy;
        float r=all(equal(s,vec2(1280,800))) ? 32. : all(equal(s,vec2(1280,960))) ? 64. :
                all(equal(s,vec2(321,181))) ? 96. : all(equal(s,vec2(240,160))) ? 128. : 0.;
        float g=iFrameRate==8. ? 48. : iFrameRate==12. ? 72. : iFrameRate==16. ? 96. : 0.;
        c=vec4(r,g,24.,255.)/255.;
    }\n"""
    cyan = s.library / "Cyan.glsl"
    cyan.write_text(shader.replace("g,24.", "g,144."))
    s.source.write_text(shader)
    seed = (
        "# preserve legacy All Displays exactly\nversion = 1\nrevision = 7\n[last_confirmed]\n"
        f"shader_path = {json.dumps(str(s.source))}\nshader_source = {json.dumps(shader)}\n"
        "selected_output = {policy = 'all'}\n[last_confirmed.render]\nfps_cap = 12\n"
    ).encode()
    s.profile.write_bytes(seed)
    (d.logs / "profile-7.toml").write_bytes(seed)

    def pixels(label, values):
        for name, rgb in values.items():
            F["pixels"](d, label + "-" + name, name, rgb, corners_only=name == MAIN)

    sparse = {MAIN: dict(fps_cap=8), PEER: dict(resolution=[321, 181])}
    changed = dict(resolution=[240, 160], fps_cap=16)

    def saved(rev, path, prefs, playback=False):
        def probe():
            raw = s.profile.read_bytes()
            doc = tomllib.loads(raw.decode())
            if doc["revision"] != rev:
                return
            want = dict(
                selected_output=dict(policy="all"),
                shader_path=str(path),
                shader_source=path.read_text(),
                render=prefs,
                overrides=sparse,
            )
            if playback:
                want["audio"] = "system-playback"
            require(doc == dict(version=1, revision=rev, last_confirmed=want), str(doc))
            return raw

        raw = until("exact revision " + str(rev), probe)
        (d.logs / f"profile-{rev}.toml").write_bytes(raw)
        receipt(d, "profile", revision=rev, sha256=S["digest"](raw))
        return raw

    def child(n, args):
        rows = s.rows()
        require(
            len(rows) == n
            and rows[-1]["args"][:-1] == args
            and rows[-1]["managed"] == "1"
            and rows[-1]["parent"] == app.pid
            and not any(live(r["pid"]) for r in rows[:-1]),
            str(rows),
        )
        return rows[-1]["pid"]

    def pacing(pid, label):
        def probe():
            text = (d.logs / f"wl-{pid}.log").read_text(errors="replace")
            names = dict(re.findall(r'(wl_output[#@]\d+)\.name\("([^"]+)"\)', text))
            layers = re.findall(
                r"get_layer_surface\(new id zwlr_layer_surface_v1[#@]\d+, (wl_surface[#@]\d+), (wl_output[#@]\d+),",
                text,
            )
            buffers = {
                bid: (int(w), int(h))
                for bid, w, h in re.findall(r"create_buffer\(new id (wl_buffer[#@]\d+), \d+, (\d+), (\d+),", text)
            }
            ans = {}
            for surf, out in layers:
                times = [
                    float(t) for t in re.findall(r"\[\s*([\d.]+)\].*-> " + surf + r"\.attach\(wl_buffer", text)
                ]
                if len(times) < 9:
                    return
                attached = re.findall(re.escape(surf) + r"\.attach\((wl_buffer[#@]\d+)", text)
                expected_size = (240, 160) if names[out] == MAIN else (321, 181)
                require(
                    all(buffers.get(b) == expected_size for b in attached), f"{names[out]}: wrong attached size"
                )
                ans[names[out]] = (times[8] - times[1]) / 7
            if set(ans) != {MAIN, PEER}:
                return
            require(ans[MAIN] >= 120 and 60 <= ans[PEER] < ans[MAIN], str(ans))
            return ans

        receipt(d, label, mean_attach_interval_ms=until("individual surface pacing", probe))

    def unchanged(expected):
        require(s.profile.read_bytes() == expected, "profile bytes changed")
        watch()
        receipt(d, "no directory mutations", expected_profile_sha256=S["digest"](expected))

    base = ["--all-displays"]
    overrides = ["--render-override", f":8:{MAIN}", "--render-override", f"321x181::{PEER}"]
    current = [*base, "--resolution", "240x160", "--frame-rate", "16", *overrides, "--no-audio"]
    watch = S["no_writes"](s.dir, stack)
    app = s.launch("controller", MAIN)
    pixels("legacy", {MAIN: (32, 72, 24), PEER: (64, 72, 24)})
    child(1, [*base, "--frame-rate", "12", "--no-audio"])
    s.press("draft", "Magenta")
    s.press("overrides", "Overrides")
    s.press("edit-main", MAIN)
    s.press("set-rate", "FPS cap")
    field(d, "FPS cap", "8")
    s.press("edit-peer", PEER)
    s.press("set-size", "Custom")
    field(d, "Custom", "321x181")
    unchanged(seed)
    s.press("apply-sparse", "Apply wallpaper")
    pixels("sparse", {MAIN: (32, 48, 24), PEER: (96, 72, 24)})
    old = saved(8, s.source, dict(fps_cap=12))
    child(2, [*base, "--frame-rate", "12", *overrides, "--no-audio"])
    watch = S["no_writes"](s.dir, stack)
    s.press("defaults", "Defaults")
    s.press("default-custom", "Custom")
    field(d, "Custom", "240x160")
    field(d, "FPS cap", "16")
    unchanged(old)
    s.press("apply-defaults", "Apply wallpaper")
    pixels("changed-defaults", {MAIN: (128, 48, 24), PEER: (96, 96, 24)})
    old = saved(9, s.source, changed)
    pid = child(3, current)
    pacing(pid, "8 vs 16 FPS")
    watch = S["no_writes"](s.dir, stack)
    sway(d, "output", PEER, "disable")
    sway(d, "create_output")
    configure(NEW)
    pixels("different-name", {MAIN: (128, 48, 24), NEW: (128, 96, 24)})
    s.press("open-assignments", "Overrides")
    S["status"](d, "unavailable", "disconnected")
    s.press("shader-only", "Cyan")
    unchanged(old)
    s.press("apply-shader", "Apply wallpaper")
    pixels("shader-only", {MAIN: (128, 48, 144), NEW: (128, 96, 144)})
    old = saved(10, cyan, changed)
    require(child(3, current) == pid and live(pid), "shader-only restarted")
    watch = S["no_writes"](s.dir, stack)
    sway(d, "output", NEW, "disable")
    configure(PEER)
    pixels("same-name", {MAIN: (128, 48, 144), PEER: (96, 96, 144)})
    require(child(3, current) == pid and live(pid), "hotplug restarted")
    s.press("edit-again", PEER)
    s.press("inherit-size", "Inherit size")
    cyan.write_text("broken shader")
    s.press("failed-replace", "Apply wallpaper")
    S["status"](d, "failed", "Renderer stopped")
    dead = child(4, [*current[:-5], *overrides[:2], "--no-audio"])
    require(not live(dead), "failed renderer still running")
    unchanged(old)
    s.press("retry", "Retry")
    pixels("retry", {MAIN: (128, 48, 144), PEER: (96, 96, 144)})
    require(live(child(5, current)), "Retry not running")
    s.quit("quit", app)
    unchanged(old)
    # Reopen the saved profile after Quit with its origin still broken. A
    # playback renderer must share one recorder, not start one per override.
    previous_app = app.pid
    app = s.launch("reopened", MAIN)
    pixels("reopened", {MAIN: (128, 48, 144), PEER: (96, 96, 144)})
    child(6, current)
    unchanged(old)
    cyan.write_text(shader.replace("g,24.", "g,144."))
    s.press("playback", "System playback")
    s.press("playback-shader", "Cyan")
    unchanged(old)
    s.press("playback-apply", "Apply wallpaper")
    saved(11, cyan, changed, True)
    playback_args = [*current[:-1], "--audio-reactive"]
    pid = child(7, playback_args)
    audio["linked"](d, monitor)
    (rec,) = all_ui["recorders"](d)
    recpid, serial = rec
    require(int(Path(f"/proc/{recpid}/stat").read_text().rsplit(")", 1)[1].split()[1]) == pid, "foreign recorder")
    s.press("playback-draft", "Magenta")
    s.press("playback-swap", "Apply wallpaper")
    pixels("shared-playback", {MAIN: (128, 48, 24), PEER: (96, 96, 24)})
    final = saved(12, s.source, changed, True)
    require(
        child(7, playback_args) == pid and all_ui["recorders"](d) == [rec],
        "shader-only replaced renderer or recorder",
    )
    audio["linked"](d, monitor)
    receipt(d, "one shared playback recorder", renderer=pid, recorder=recpid, serial=serial)
    watch = S["no_writes"](s.dir, stack)
    s.quit("quit-playback", app)
    until("recorder gone", lambda: not live(recpid) and not all_ui["recorders"](d))
    unchanged(final)
    return [r["pid"] for r in s.rows()] + [app.pid, previous_app, recpid]


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for key in ("renderer", "companion", "egl-vendor", "vulkan-icd"):
        p.add_argument(
            "--" + key, type=lambda arg: Path(arg).resolve(strict=True), required=key in ("renderer", "companion")
        )
    p.add_argument("--evidence", type=Path, required=True)
    args = p.parse_args()
    args.with_tray = False
    logs = args.evidence.resolve()
    logs.mkdir(parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix="pt-") as tmp, contextlib.ExitStack() as stack:
        d = F["Desktop"](Path(tmp), logs, args)
        receipt(
            d,
            "inputs",
            runtime=tmp,
            sha256={
                k: S["digest"](v.read_bytes())
                for k, v in vars(args).items()
                if isinstance(v, Path) and k != "evidence"
            },
        )
        F["start"](d, stack)
        owned = run(d, stack) + [p.pid for p in d.children.values()]
    F["SHARED"]["checkpoint"]()
    events = (logs / "whole-session-nodes.log").read_text()
    streams = [
        event
        for event in re.split(r"(?m)^(?=added:|changed:|removed:)", events)
        if event.startswith("added:") and 'media.class = "Stream/Input/Audio"' in event
    ]
    require(len(streams) == 1 and 'node.name = "pw-record"' in streams[0], f"wrong record history: {streams}")
    receipt(d, "fenced recording history", streams=len(streams))
    require(not Path(tmp).exists() and not any(map(live, owned)), "fixture leaked")
    receipt(d, "PASS: exact sparse overrides", runtime_removed=True, stopped=owned)


if __name__ == "__main__":
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, F["SHARED"]["interrupt"])
    try:
        main()
    except (F["Failure"], OSError, ValueError, sp.SubprocessError) as exc:
        F["SHARED"]["checkpoint"]()
        sys.exit(f"FAIL: {exc}")

#!/usr/bin/env python3
"""Native keyboard-only Settings audit, from a built package on private headless Sway.

Requires the existing desktop-session fixture tools and xkbcli. Use --evidence NEW_DIR.
No accessibility calls, pointer events, compositor keybindings, or injected app actions.
"""

import argparse
import array
import contextlib
import ctypes
import fcntl
import json
import os
from pathlib import Path
import re
import runpy
import signal
import socket
import struct
import tempfile
import time
import tomllib
import zlib

P = runpy.run_path(str(Path(__file__).with_name("desktop-package.py")))
S, F = P["S"], P["F"]
require, until, receipt = (F[k] for k in ("require", "until", "receipt"))


def ints(*words):
    return struct.pack("=" + "I" * len(words), *words)


IDLE_ORDER = [
    "Cyan",
    "Magenta",
    "New Shader",
    "Manage folders",
    "All Displays",
    "HEADLESS-1",
    "HEADLESS-2",
    "Native",
    "Custom",
    "Display rate",
    "FPS cap",
    "Wallpaper brightness",
    "Off",
    "System playback",
    "Enable login restore",
    "Apply wallpaper",
    "Hide settings",
    "Quit Papertoy Desktop",
]
RING = bytes.fromhex("92d2ca")  # Osaka Jade's solid dark focus outline.


def visible_focus(d, w, data, scale=1):
    points = [(p % w, p // w) for m in re.finditer(RING, data) if m.start() % 3 == 0 for p in [m.start() // 3]]
    require(len(points) > 80, "no visible focus-ring pixels; inspect latest native frame")
    xs, ys = zip(*points)
    left, top, right, bottom = min(xs), min(ys), max(xs) + 1, max(ys) + 1
    require(
        right - left > 22 * scale and 20 * scale <= bottom - top <= 48 * scale,
        "ambiguous keyboard focus outline",
    )
    # Read inside the visible outline, never from app internals or action coordinates.
    x1, x2, y1, y2 = left + 4 * scale, right - 4 * scale, top + 3 * scale, bottom - 3 * scale
    crop = b"".join(data[(y * w + x1) * 3 : (y * w + x2) * 3] for y in range(y1, y2))
    img = d.root / "ring.ppm"
    img.write_bytes(f"P6\n{x2 - x1} {y2 - y1}\n255\n".encode() + crop)
    text = d.run("tesseract", img, "stdout", "--psm", "7").decode().strip()

    def normalize(s):
        return re.sub(r"[^a-z0-9]", "", s.casefold())

    labels = IDLE_ORDER + ["Pause wallpaper", "Resume wallpaper", "Shader only", "Soft Glow"]
    # Rounded corners can be misread as letters, especially at high DPI.
    # Retry the inner surface, without substituting the expected label.
    if not any(normalize(s) == normalize(text) for s in labels):
        x1, x2 = left + 8 * scale, right - 8 * scale
        y1, y2 = top + 6 * scale, bottom - 6 * scale
        crop = b"".join(data[(y * w + x1) * 3 : (y * w + x2) * 3] for y in range(y1, y2))
        img.write_bytes(f"P6\n{x2 - x1} {y2 - y1}\n255\n".encode() + crop)
        text = d.run("tesseract", img, "stdout", "--psm", "7").decode().strip()

    match = [s for s in labels if normalize(s) == normalize(text)]
    receipt(
        d,
        "visible focus",
        ocr=text,
        control=match[0] if match else None,
        ring_bounds=[left, top, right, bottom],
        solid_pixels=len(points),
    )
    require(len(match) == 1, f"cannot identify focused label from {text!r}; inspect frame")
    return match[0]


class Keys:
    """One US evdev keyboard for the entire run, including before the window maps."""

    def __init__(self, d, stack):
        self.sock = stack.enter_context(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM))
        self.sock.settimeout(3)
        self.sock.connect(str(d.runtime / d.env["WAYLAND_DISPLAY"]))
        self.send(1, 1, ints(2))  # get_registry
        self.send(1, 0, ints(3))  # sync
        ids = {}
        while True:
            obj, word = struct.unpack("=II", self.sock.recv(8, socket.MSG_WAITALL))
            payload = self.sock.recv((word >> 16) - 8, socket.MSG_WAITALL)
            if obj == 3:
                break
            if obj == 2 and word & 65535 == 0:
                name, length = struct.unpack_from("=II", payload)
                ids[payload[8 : 8 + length - 1].decode()] = name
        for new_id, iface in ((4, "wl_seat"), (5, "zwp_virtual_keyboard_manager_v1")):
            string = iface.encode() + b"\0"
            self.send(
                2, 0, ints(ids[iface], len(string)) + string + b"\0" * (-len(string) % 4) + ints(1, new_id)
            )
        self.send(5, 0, ints(4, 6))
        keymap = d.run("xkbcli", "compile-keymap", "--layout", "us").rstrip(b"\0") + b"\0"
        with tempfile.TemporaryFile(dir=d.root) as f:
            f.write(keymap)
            f.flush()
            self.send(
                6,
                0,
                ints(1, len(keymap)),
                [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [f.fileno()]))],
            )
        until(
            "private virtual keyboard attached",
            lambda: any(i["type"] == "keyboard" for i in json.loads(d.run("swaymsg", "-rt", "get_inputs"))),
        )
        receipt(
            d,
            "keyboard",
            protocol="zwp_virtual_keyboard_v1",
            seat=ids["wl_seat"],
            keymap_sha256=S["digest"](keymap),
        )

    def send(self, obj, opcode, payload, ancillary=()):
        packet = ints(obj, ((8 + len(payload)) << 16) | opcode) + payload
        require(self.sock.sendmsg([packet], ancillary) == len(packet), "short keyboard write")

    def tap(self, name, hold=0.045):
        codes = {"Tab": 15, "Shift+Tab": 15, "Return": 28, "Space": 57}

        def key(code, state):
            self.send(6, 1, ints(int(time.monotonic() * 1000) & 0xFFFFFFFF, code, state))

        if name == "Shift+Tab":
            key(42, 1)
            self.send(6, 2, ints(1, 0, 0, 0))  # US Shift mask
        key(codes[name], 1)
        time.sleep(hold)
        key(codes[name], 0)
        if name == "Shift+Tab":
            key(42, 0)
            self.send(6, 2, ints(0, 0, 0, 0))
        time.sleep(0.18)


def png(w, h, data):
    def chunk(name, payload):
        return struct.pack(">I", len(payload)) + name + payload + struct.pack(">I", zlib.crc32(name + payload))

    rows = b"".join(b"\0" + data[i : i + 3 * w] for i in range(0, len(data), 3 * w))
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(rows, 4))
        + chunk(b"IEND", b"")
    )


def audit(d, stack, tracked):
    keys = Keys(d, stack)
    library = Path(d.env["XDG_DATA_HOME"]) / "papertoy/shaders"
    library.mkdir(parents=True)
    for label in ("Magenta", "Cyan"):
        (library / (label + ".glsl")).write_bytes(
            (S["SPIKE"] / "shaders" / (label + " field.glsl")).read_bytes()
        )
    profile = d.config / "papertoy/launcher.toml"
    launcher = d.args.package / "bin/papertoy-desktop"
    # If focus moves to login restore, its action must be able to succeed --
    # merely checking for an absent entry in an uninstalled package is vacuous.
    installed = d.root / "private profile"
    installed.symlink_to(d.args.package, target_is_directory=True)
    auto = d.config / "autostart" / (P["APP"] + ".desktop")
    env = dict(F["renderer_env"](d), WAYLAND_DEBUG="client", XDG_DATA_DIRS=str(installed / "share"))
    if d.args.vulkan_icd:
        env["VK_DRIVER_FILES"] = str(d.args.vulkan_icd)
    app = stack.enter_context(d.process("settings", launcher, extra=env, service=False))
    tracked.append(app.pid)
    n = F["window"](d, app.pid)
    require(n["app_id"] == P["APP"], "wrong app id")
    cmdline = Path(f"/proc/{app.pid}/cmdline").read_bytes().rstrip(b"\0").split(b"\0")
    args = list(map(os.fsdecode, cmdline))
    receipt(
        d,
        "launch",
        wrapper=str(launcher),
        wrapper_sha256=S["digest"](launcher.read_bytes()),
        executable=os.readlink(f"/proc/{app.pid}/exe"),
        argv=args,
        pid=app.pid,
        window=n["id"],
    )
    F["sway"](d, f"[con_id={n['id']}]", "resize", "set", "900", "650")
    F["sway"](d, f"[con_id={n['id']}]", "move", "position", "center")
    log = d.logs / "settings.log"
    until("idle Settings", lambda: "Choose a shader" in log.read_text(errors="replace"))
    time.sleep(0.5)
    serial = 0

    def frame(label):
        nonlocal serial
        w, h, data, _ = F["frame"](d, F["TARGET"])
        filename = f"{serial:02d}-{label}.png"
        (d.logs / filename).write_bytes(png(w, h, data))
        serial += 1
        receipt(d, "frame", file=filename, rgb_sha256=S["digest"](data))
        return data

    def press(key, label, hold=0.045):
        require(F["window"](d, app.pid)["id"] == n["id"], "keyboard target changed")
        offset = log.stat().st_size
        keys.tap(key, hold)
        with log.open("rb") as f:
            f.seek(offset)
            lines = [
                line.decode(errors="replace").strip()
                for line in f
                if re.search(rb"wl_keyboard[@#]\d+\.(?:key|modifiers)\(", line)
            ]
        receipt(d, "key", key=key, state=label, hold_seconds=hold, client_events=lines)
        code = {"Tab": 15, "Shift+Tab": 15, "Return": 28, "Space": 57}[key]
        require(
            any(f", {code}, 1)" in line for line in lines),
            "no matching key down in focused Settings client trace",
        )
        return frame(label)

    base = frame("idle")
    w = 1280
    require(RING not in base, "fixture focus-ring colour already present before Tab")
    order = IDLE_ORDER

    def focus(data):
        return visible_focus(d, w, data)

    def go(key, state):
        return focus(press(key, state))

    def seek(key, target, state):
        for i in range(20):
            if go(key, f"{state}-{i + 1}") == target:
                return
        raise F["Failure"](f"{target} not reached in {state}")

    first = {}
    for label in order:
        data = press("Tab", "forward")
        require(focus(data) == label, "unexpected forward focus order")
        first[label] = S["digest"](data)
    for label in list(reversed(order[:-1])) + [order[-1]]:
        data = press("Shift+Tab", "reverse")
        require(
            focus(data) == label and S["digest"](data) == first[label], "reverse focus order or ring changed"
        )
    require(not profile.exists() and not P["direct"](app.pid), "traversal changed wallpaper")
    receipt(d, "idle traversal", forward=order, reverse_matches=True, untouched_profile=True)

    # A conditional effect row must not evict focus from the mode that revealed it.
    seek("Shift+Tab", "System playback", "seek-audio")
    require(go("Return", "draft-playback") == "System playback", "revealing recipes displaced keyboard focus")
    require(go("Tab", "focus-shader-only") == "Shader only", "Shader only not reachable after playback")
    require(go("Tab", "focus-glow") == "Soft Glow", "Soft Glow not reachable")
    require(go("Space", "draft-glow") == "Soft Glow", "choosing an effect displaced focus")
    seek("Shift+Tab", "Off", "seek-off")
    require(go("Return", "draft-off") == "Off", "hiding recipes displaced keyboard focus")
    require(not profile.exists() and not P["direct"](app.pid), "drafting an effect started a renderer")
    receipt(d, "keyboard recipe draft", preserved_focus=True, untouched_profile=True)

    def words(data):
        path = d.root / "state.ppm"
        path.write_bytes(b"P6\n1280 800\n255\n" + data)
        # Sparse mode resolves separate buttons; a block pass preserves words
        # in the two-column summary when sparse mode fragments a status line.
        return " ".join(
            d.run("tesseract", path, "stdout", "--psm", mode).decode().strip().replace("\n", " ")
            for mode in ("11", "6")
        )

    def pending_status(data):
        # On this 1280×800 fixture, isolate the footer status column so OCR
        # doesn't combine the small status line with the neighboring draft.
        x0, x1, y0, y1 = 645, 1070, 623, 653
        crop = b"".join(data[(y * w + x0) * 3:(y * w + x1) * 3] for y in range(y0, y1))
        path = d.logs / "pending-status.ppm"
        path.write_bytes(f"P6\n{x1 - x0} {y1 - y0}\n255\n".encode() + crop)
        return d.run("tesseract", path, "stdout", "--psm", "7").decode().strip()

    def changed(label, text, key):
        shown = words(press(key, label))
        receipt(d, "draft", key=key, visible=shown)
        require(
            text in shown and not profile.exists() and not P["direct"](app.pid),
            "selection not reflected in an uncommitted draft",
        )

    seek("Tab", "Magenta", "choose-magenta")
    changed("magenta-selected", "Draft: Magenta", "Return")
    seek("Shift+Tab", "Cyan", "choose-cyan")
    # If Space is ignored, still test the independent Return path through Quit.
    shown = words(press("Space", "space-select-cyan"))
    space_ok = "Draft: Cyan" in shown
    receipt(d, "space activation", changed_to_cyan=space_ok, visible=shown)
    require(not profile.exists() and not P["direct"](app.pid), "Space implicitly applied the shader")
    seek("Tab", "Magenta", "back-to-magenta")
    changed("magenta-draft", "Draft: Magenta", "Return")
    seek("Shift+Tab", "Apply wallpaper", "seek-apply")
    press("Return", "apply")

    def child():
        (pid,) = P["direct"](app.pid)
        exe = os.readlink(f"/proc/{pid}/exe")
        require(
            Path(exe) == Path(args[args.index("--renderer") + 1]).with_name(".papertoy-wrapped"),
            "wrong renderer executable",
        )
        tracked.append(pid)
        receipt(d, "owned renderer", pid=pid, exe=exe, controller=app.pid)
        return pid

    def color(expected, label):
        def sample():
            w, h, data, _ = F["frame"](d, F["TARGET"])
            points = [(2, 2), (w - 3, 2), (2, h - 3), (w - 3, h - 3)]
            return all(data[(y * w + x) * 3 : (y * w + x) * 3 + 3] == expected for x, y in points)

        until(label, sample)
        receipt(d, label, corners=expected.hex())
        return frame(label)

    until("profile revision", profile.is_file)
    saved = profile.read_bytes()
    conf = tomllib.loads(saved.decode())
    source = library / "Magenta.glsl"
    require(
        conf["revision"] == 1
        and conf["last_confirmed"]["shader_source"] == source.read_text()
        and conf["last_confirmed"]["shader_path"] == str(source)
        and conf["last_confirmed"]["selected_output"] == F["TARGET"],
        "wrong applied profile",
    )
    (d.logs / "confirmed.toml").write_bytes(saved)
    running = child()
    color(bytes(F["COLORS"]["Magenta"]), "confirmed-pixels")
    seek("Shift+Tab", "Pause wallpaper", "seek-pause")
    # Hold this first deliberate press past Sway's actual repeat delay.
    rate, delay = map(int, re.findall(r"\.repeat_info\((\d+), (\d+)\)", log.read_text())[-1])
    require(rate > 0 and 0 < delay < 2000, "no bounded keyboard auto-repeat advertised")
    pause_offset = log.stat().st_size
    hold = delay / 1000 + 0.5
    press("Return", "pause", hold=hold)
    until("owned child gone", lambda: not P["direct"](app.pid) and not F["live"](running))
    paused_frame = color(base[(w * 2 + 2) * 3 : (w * 2 + 2) * 3 + 3], "paused-pixels")
    require(
        "Paused" in words(paused_frame) and profile.read_bytes() == saved, "pause state or profile incorrect"
    )
    paused_focus = focus(paused_frame)
    receipt(d, "focus after Pause", actual=paused_focus, retained_playback=paused_focus == "Resume wallpaper")
    if d.args.require_playback_focus:
        with log.open("rb") as f:
            f.seek(pause_offset)
            requests = f.read().count(b"Papertoy: Waiting for renderer")
        require(
            requests == 1 and paused_focus == "Resume wallpaper" and not auto.exists(),
            "held Return toggled twice, changed login restore, or lost playback focus",
        )
        # A lease on the private, confirmed file pauses its real open(2), not
        # the UI or a simulated worker. No Tab or seek between these Returns.
        resume_offset = log.stat().st_size
        with contextlib.ExitStack() as lease:
            old = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGIO})
            lease.callback(signal.pthread_sigmask, signal.SIG_SETMASK, old)
            fd = lease.enter_context(profile.open("r+b"))
            fcntl.fcntl(fd, fcntl.F_SETOWN, os.getpid())
            fcntl.fcntl(fd, fcntl.F_SETLEASE, fcntl.F_WRLCK)
            pending = press("Return", "immediate-resume")
            require(signal.sigtimedwait({signal.SIGIO}, 2) is not None, "Resume did not read saved profile")
            require(
                focus(pending) == "Resume wallpaper" and (
                    "Waiting for renderer" in words(pending) or "Waiting for renderer" in pending_status(pending)
                ),
                "pending Resume lost visible focus or did not show its status",
            )
            require(
                focus(press("Return", "resume-while-pending")) == "Resume wallpaper" and not auto.exists(),
                "pending activation moved focus or changed login restore",
            )
            with log.open("rb") as f:
                f.seek(resume_offset)
                require(f.read().count(b"Papertoy: Waiting for renderer") == 1, "duplicate pending request")
            receipt(d, "pending Resume focus", control="Resume wallpaper", requests=1, login_unchanged=True)
            fcntl.fcntl(fd, fcntl.F_SETLEASE, fcntl.F_UNLCK)
        data = color(bytes(F["COLORS"]["Magenta"]), "immediate-resumed-pixels")
        again = child()
        require(
            focus(data) == "Pause wallpaper"
            and again != running
            and not auto.exists()
            and profile.read_bytes() == saved,
            "fresh Return did not resume only playback",
        )
        receipt(
            d,
            "two deliberate Returns",
            first_request_count=requests,
            rate=rate,
            delay_ms=delay,
            hold_seconds=hold,
            resumed_pid=again,
            login_unchanged=True,
        )
        press("Return", "pause-again")
        until("second pause releases child", lambda: not P["direct"](app.pid) and not F["live"](again))
        require(
            focus(color(base[(w * 2 + 2) * 3 : (w * 2 + 2) * 3 + 3], "paused-again")) == "Resume wallpaper",
            "second Pause lost focus",
        )
    # The paused view intentionally omits Apply and Pause. Walk a complete cycle
    # instead of treating unavailable controls as keyboard navigation failures.
    cycle = []
    for _ in range(len(order) + 2):
        name = go("Tab", "paused-order")
        if cycle and name == cycle[0]:
            break
        cycle.append(name)
    expect = [name for name in order if name != "Apply wallpaper"]
    expect.insert(expect.index("Enable login restore"), "Resume wallpaper")
    require(
        len(cycle) == len(expect)
        and cycle == (expect * 2)[expect.index(cycle[0]) : expect.index(cycle[0]) + len(expect)],
        "wrong paused focus order",
    )
    receipt(d, "paused traversal", order=cycle, absent=["Apply wallpaper", "Pause wallpaper"])
    seek("Shift+Tab", "Resume wallpaper", "seek-resume")
    press("Return", "resume")
    data = color(bytes(F["COLORS"]["Magenta"]), "resumed-pixels")
    resumed_focus = focus(data)
    receipt(d, "focus after Resume", actual=resumed_focus, retained_playback=resumed_focus == "Pause wallpaper")
    resumed = child()
    require(
        resumed != running and profile.read_bytes() == saved,
        "Resume did not restore immutable confirmed state",
    )
    seek("Shift+Tab", "Quit Papertoy Desktop", "seek-quit")
    press("Return", "quit")
    until(
        "keyboard Quit stopped controller and owned renderer",
        lambda: app.poll() == 0 and not F["live"](resumed) and not F["toplevels"](d),
    )
    color(base[(w * 2 + 2) * 3 : (w * 2 + 2) * 3 + 3], "after-quit")
    require(profile.read_bytes() == saved, "Quit rewrote profile")
    receipt(
        d,
        "keyboard workflow",
        success=True,
        controller=app.pid,
        stopped_renderers=[running, resumed],
        confirmed=S["digest"](saved),
    )
    require(space_ok, "Space did not activate a focused shader; Return path succeeded")
    if d.args.require_playback_focus:
        require(
            paused_focus == "Resume wallpaper" and resumed_focus == "Pause wallpaper",
            f"playback focus moved to {paused_focus!r} after Pause and {resumed_focus!r} after Resume",
        )


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for k in ("package", "egl-vendor", "vulkan-icd"):
        p.add_argument("--" + k, type=lambda s: Path(s).resolve(strict=True), required=k == "package")
    p.add_argument("--evidence", type=Path, required=True)
    p.add_argument(
        "--require-playback-focus",
        action="store_true",
        help="also require the replacement Pause/Resume button to retain visible keyboard focus",
    )
    args = p.parse_args()
    args.with_tray = False
    args.renderer_only = True  # shared harness will NOT even create a pointer
    logs = args.evidence.resolve()
    logs.mkdir(mode=0o700, parents=True, exist_ok=False)
    tracked = []
    require(ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) == 0, "cannot claim private descendants")
    temp = tempfile.TemporaryDirectory(prefix="pt-k-")
    tmp = temp.name
    d = F["Desktop"](Path(tmp), logs, args)
    try:
        with temp, contextlib.ExitStack() as stack:
            stack.callback(P["reap"])
            F["start"](d, stack)
            tracked.extend(p.pid for p in d.children.values())
            audit(d, stack, tracked)
    except Exception as e:
        receipt(d, "FAIL", reason=str(e))
        raise
    finally:
        require(
            not Path(tmp).exists() and not any(map(F["live"], tracked)) and not P["descendants"](os.getpid()),
            "fixture leak",
        )
        receipt(d, "teardown", stopped=tracked, runtime=tmp, runtime_removed=True, remaining_descendants=[])
    receipt(d, "PASS", route="choose → Apply → Pause → Resume → Quit")


if __name__ == "__main__":
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, F["SHARED"]["interrupt"])
    main()

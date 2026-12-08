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


SETTINGS_ORDER = [
    "Settings",
    "All Displays",
    "HEADLESS-1",
    "HEADLESS-2",
    "Native",
    "Custom",
    "Display rate",
    "FPS cap",
    "Use shader preferences",
    "Override with display defaults",
    "Screensaver",
    "Lock screen",
    "Wallpaper brightness",
    "Off",
    "System playback",
    "Enable login restore",
    "Turn on Quiet mode",
    "Apply wallpaper",
    "Hide settings",
    "Quit Papertoy Desktop",
]
LIBRARY_ORDER = [
    "Library", "Live preview", "Cyan", "Magenta", "Shader render preferences",
    "Use as screensaver", "Export lock-screen still", "New Shader", "Edit a copy",
    "Manage folders", "File name", "Shader source", "Save a copy", "Validate",
    "Format GLSL", "Back to library", "Apply wallpaper", "Hide settings",
    "Quit Papertoy Desktop",
]
# Manage folders has no Apply (it never changes the wallpaper), but keeps the
# same window actions as the Library page. Traversal begins at Back to library,
# which is the first focusable control below the toolbar tabs.
FOLDERS_ORDER = [
    "Back to library", "Add bundled shaders", "Choose folder…",
    "Absolute folder path", "Add folder", "Hide settings", "Quit Papertoy Desktop",
]
EVDEV_CODES = {"Tab": 15, "Shift+Tab": 15, "Return": 28, "Space": 57, "Left": 105, "Right": 106}
RING = bytes.fromhex("92d2ca")  # Osaka Jade's solid dark focus outline.


def wallpaper_children(owner):
    # The preview sandbox can be a direct child, but the wallpaper renderer
    # itself is exec'd directly by the controller.
    children = []
    for pid in P["direct"](owner):
        with contextlib.suppress(FileNotFoundError, ProcessLookupError):
            if Path(os.readlink(f"/proc/{pid}/exe")).name == ".papertoy-wrapped":
                children.append(pid)
    return children


def visible_focus(d, w, data, scale=1):
    points = [(p % w, p // w) for m in re.finditer(RING, data) if m.start() % 3 == 0 for p in [m.start() // 3]]
    require(len(points) > 80, "no visible focus-ring pixels; inspect latest native frame")
    xs, ys = zip(*points)
    left, top, right, bottom = min(xs), min(ys), max(xs) + 1, max(ys) + 1
    require(
        right - left > 22 * scale and 20 * scale <= bottom - top <= 268 * scale,
        "ambiguous keyboard focus outline",
    )
    # Read inside the visible outline, never from app internals or action coordinates.
    img = d.root / "ring.ppm"

    def read(x1, x2, y1, y2, mode, zoom=1):
        rows = []
        for y in range(y1, y2):
            row = data[(y * w + x1) * 3 : (y * w + x2) * 3]
            if zoom != 1:
                row = b"".join(row[x : x + 3] * zoom for x in range(0, len(row), 3))
            rows.append(row * zoom)
        img.write_bytes(f"P6\n{(x2 - x1) * zoom} {(y2 - y1) * zoom}\n255\n".encode() + b"".join(rows))
        return d.run("tesseract", img, "stdout", "--psm", mode).decode().strip()

    multiline = bottom - top > 48 * scale
    text = read(left + 4 * scale, right - 4 * scale, top + 3 * scale, bottom - 3 * scale,
                "6" if multiline else "7")

    def normalize(s):
        return re.sub(r"[^a-z0-9]", "", s.casefold())

    def placeholder_label(text):
        token = normalize(text)
        if token == "filenamewithoutglsl":
            return "File name"
        if token.endswith("homeyoushaders"):
            return "Absolute folder path"

    labels = dict.fromkeys(SETTINGS_ORDER + LIBRARY_ORDER + FOLDERS_ORDER + [
        "Pause wallpaper", "Resume wallpaper", "Shader only", "Soft Glow",
    ])
    # Rounded corners can be misread as letters, especially at high DPI.
    # Retry the inner surface, without substituting the expected label.
    match = [s for s in labels if normalize(s) == normalize(text)]
    if not match and not multiline:
        # Text inputs can span the panel, but their placeholders hug the
        # left edge. Read that region without letting blank space or the
        # blinking caret confuse OCR.
        if right - left > 200 * scale:
            placeholder = read(left + 6 * scale, left + 190 * scale,
                               top + 3 * scale, bottom, "7", zoom=3 if scale == 1 else 1)
            if placeholder_label(placeholder):
                text = placeholder
        if not placeholder_label(text):
            text = read(left + 8 * scale, right - 8 * scale,
                        top + 6 * scale, bottom - 6 * scale, "7")
        match = [s for s in labels if normalize(s) == normalize(text)]
    if label := placeholder_label(text):
        match = [label]
    elif multiline:
        # At combined text and output scale the editor can pan its first line.
        # Identify the public GLSL by tokens still visible inside its outline.
        code = normalize(text)
        if all(token in code for token in ("mainimage", "vec4")) or all(
            token in code for token in ("fragcolor", "fragcoord")
        ):
            match = ["Shader source"]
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
        code = EVDEV_CODES[name]

        def key(code, state):
            self.send(6, 1, ints(int(time.monotonic() * 1000) & 0xFFFFFFFF, code, state))

        if name == "Shift+Tab":
            key(42, 1)
            self.send(6, 2, ints(1, 0, 0, 0))  # US Shift mask
        key(code, 1)
        time.sleep(hold)
        key(code, 0)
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
    # Leave room for the complete inline editor above the pinned footer.
    w, h = 1280, 1120
    F["sway"](d, f"output {F['TARGET']} mode --custom {w}x{h}")
    F["sway"](d, f"[con_id={n['id']}]", "resize", "set", "900", "1000")
    F["sway"](d, f"[con_id={n['id']}]", "move", "position", "center")
    log = d.logs / "settings.log"
    until("idle Settings", lambda: "Choose a shader" in log.read_text(errors="replace"))
    time.sleep(0.5)
    serial = 0

    def frame(label):
        nonlocal serial
        width, height, data, _ = F["frame"](d, F["TARGET"])
        require((width, height) == (w, h), "unexpected keyboard capture dimensions")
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
        code = EVDEV_CODES[key]
        require(
            any(f", {code}, 1)" in line for line in lines),
            "no matching key down in focused Settings client trace",
        )
        return frame(label)

    base = frame("idle")
    require(RING not in base, "fixture focus-ring colour already present before Tab")
    order = SETTINGS_ORDER

    def focus(data):
        return visible_focus(d, w, data)

    def go(key, state):
        return focus(press(key, state))

    def seek(key, target, state):
        for i in range(20):
            if go(key, f"{state}-{i + 1}") == target:
                return
        raise F["Failure"](f"{target} not reached in {state}")

    def switch_tabs(current, key, target):
        seek("Shift+Tab", current, f"seek-{current.lower()}-tab")
        require(go(key, f"focus-{target.lower()}-tab") == target, "arrow did not reach the other tab")
        press("Return", f"activate-{target.lower()}-tab")

    def words(data):
        path = d.root / "state.ppm"
        path.write_bytes(f"P6\n{w} {h}\n255\n".encode() + data)
        # Sparse mode resolves separate buttons; a block pass preserves words
        # in the two-column summary when sparse mode fragments a status line.
        return " ".join(
            d.run("tesseract", path, "stdout", "--psm", mode).decode().strip().replace("\n", " ")
            for mode in ("11", "6")
        )

    def live_notice(label):
        return re.search(r"Live preview\W+Silent", words(frame(label)))

    for label in LIBRARY_ORDER:
        data = press("Tab", "forward")
        require(focus(data) == label, f"unexpected forward focus order at {label}")
        if label == "Live preview":
            until("default live preview visible", lambda: live_notice("default-live"))
            require(go("Return", "toggle-to-still") == label, "turning off live preview moved focus")
            until("still preview visible", lambda: "Silent still" in words(frame("still")))
            require(go("Return", "toggle-to-live") == label, "turning on live preview moved focus")
            until("live preview restored", lambda: live_notice("live-restored"))
    for label in list(reversed(LIBRARY_ORDER[:-1])) + [LIBRARY_ORDER[-1]]:
        data = press("Shift+Tab", "reverse")
        require(focus(data) == label, f"unexpected reverse focus order at {label}")
    require(not profile.exists() and not wallpaper_children(app.pid), "traversal changed wallpaper")
    require(not profile.with_name("screensaver.glsl").exists(), "traversal set a screensaver")
    require(not profile.with_name("lock-screen.png").exists(), "traversal exported a lock-screen still")
    receipt(d, "idle traversal", forward=LIBRARY_ORDER, reverse_matches=True, untouched_profile=True,
            absent_screensaver=True)

    # Manage folders replaces the Library page, so the window actions only stay
    # reachable there if that page renders them too. Tab through an untouched
    # page from Back to library: this proves the same Hide/Quit controls appear,
    # in the same order, and that no Apply is offered (folders never change the
    # wallpaper). Activation of Hide and the dirty Quit guard are shared code
    # already exercised by desktop-library.py; this case guards the page itself.
    seek("Tab", "Manage folders", "seek-folders-entry")
    press("Return", "open-folders-clean")
    until("folders page visible", lambda: "Back to library" in words(frame("folders-open")))
    seek("Shift+Tab", "Back to library", "folders-seek-back-start")
    for label in FOLDERS_ORDER[1:]:
        require(go("Tab", "folders-forward") == label, f"unexpected folders focus order at {label}")
    for label in reversed(FOLDERS_ORDER[:-1]):
        require(go("Shift+Tab", "folders-reverse") == label, f"unexpected folders reverse order at {label}")
    require("Apply wallpaper" not in words(frame("folders-actions")), "Manage folders must not offer Apply")
    receipt(d, "folders traversal", forward=FOLDERS_ORDER, reverse_matches=True, absent=["Apply wallpaper"])
    press("Return", "leave-folders")
    until("library restored after folders", lambda: "New Shader" in words(frame("library-after-folders")))
    switch_tabs("Library", "Right", "Settings")
    for label in order[1:]:
        require(go("Tab", "settings-forward") == label, "unexpected Settings focus order")

    # A conditional effect row must not evict focus from the mode that revealed it.
    seek("Shift+Tab", "System playback", "seek-audio")
    require(go("Return", "draft-playback") == "System playback", "revealing recipes displaced keyboard focus")
    require(go("Tab", "focus-shader-only") == "Shader only", "Shader only not reachable after playback")
    require(go("Tab", "focus-glow") == "Soft Glow", "Soft Glow not reachable")
    require(go("Space", "draft-glow") == "Soft Glow", "choosing an effect displaced focus")
    seek("Shift+Tab", "Off", "seek-off")
    require(go("Return", "draft-off") == "Off", "hiding recipes displaced keyboard focus")
    require(not profile.exists() and not wallpaper_children(app.pid), "drafting an effect started wallpaper")
    receipt(d, "keyboard recipe draft", preserved_focus=True, untouched_profile=True)

    def pending_status(data):
        # Isolate the footer status column so OCR doesn't combine the small
        # status line with the neighboring draft.
        x0, x1, y0, y1 = 645, 1070, 958, 988
        crop = b"".join(data[(y * w + x0) * 3:(y * w + x1) * 3] for y in range(y0, y1))
        path = d.logs / "pending-status.ppm"
        path.write_bytes(f"P6\n{x1 - x0} {y1 - y0}\n255\n".encode() + crop)
        return d.run("tesseract", path, "stdout", "--psm", "7").decode().strip()

    def changed(label, text, key):
        shown = words(press(key, label))
        receipt(d, "draft", key=key, visible=shown)
        require(
            text in shown and not profile.exists() and not wallpaper_children(app.pid),
            "selection not reflected in an uncommitted draft",
        )

    switch_tabs("Settings", "Left", "Library")
    seek("Tab", "Magenta", "choose-magenta")
    changed("magenta-selected", "Draft: Magenta", "Return")
    seek("Shift+Tab", "Cyan", "choose-cyan")
    # If Space is ignored, still test the independent Return path through Quit.
    shown = words(press("Space", "space-select-cyan"))
    space_ok = "Draft: Cyan" in shown
    receipt(d, "space activation", changed_to_cyan=space_ok, visible=shown)
    require(not profile.exists() and not wallpaper_children(app.pid), "Space implicitly applied the shader")
    seek("Tab", "Magenta", "back-to-magenta")
    changed("magenta-draft", "Draft: Magenta", "Return")
    switch_tabs("Library", "Right", "Settings")
    seek("Tab", "Apply wallpaper", "seek-apply")
    press("Return", "apply")

    def child():
        (pid,) = wallpaper_children(app.pid)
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
    until("wallpaper child gone", lambda: not wallpaper_children(app.pid) and not F["live"](running))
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
        until("second pause releases child", lambda: not wallpaper_children(app.pid) and not F["live"](again))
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
    expect.insert(1, "Resume wallpaper")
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

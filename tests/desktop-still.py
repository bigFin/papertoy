#!/usr/bin/env python3
"""Exercise source-matched stills against a running wallpaper on private Wayland."""

import argparse
import asyncio
import contextlib
import ctypes
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import signal
import sys
import tempfile
import time
import tomllib

from dbus_next import Variant
from PIL import Image

HERE = Path(__file__).resolve().parent
A = runpy.run_path(str(HERE / "desktop-accessibility.py"))
K = runpy.run_path(str(HERE / "desktop-keyboard.py"))
P, F = A["P"], A["F"]
until, require, receipt = (F[k] for k in ("until", "require", "receipt"))
CAPTION = "Tidelines · Silent still. Brightness and playback effects not shown."
SOURCE = HERE.parent / "src/tidelines.glsl"


def sha(data):
    return hashlib.sha256(data).hexdigest()


def run(d, stack, args):
    d.env.update(
        GSETTINGS_BACKEND="memory",
        XDG_DATA_DIRS=str(args.package / "share"),
        VK_DRIVER_FILES=str(args.vulkan_icd),
        __EGL_VENDOR_LIBRARY_FILENAMES=str(args.egl_vendor),
    )
    F["start"](d, stack)
    keys = K["Keys"](d, stack)
    loop = asyncio.new_event_loop()
    stack.callback(loop.close)
    asyncio.set_event_loop(loop)

    def connect(addr):
        b = A["Bus"](loop, addr)
        stack.callback(b.close)
        return b

    def start(label, *argv, **kw):
        return stack.enter_context(d.process(label, *argv, **kw))

    def owns(b, name):
        return b.call(A["DBUS"], A["BPATH"], A["DBUS"], "NameHasOwner", "s", name)[0]

    sess = connect(d.env["DBUS_SESSION_BUS_ADDRESS"])
    start(
        "portal",
        sys.executable,
        A["__file__"],
        "--portal-service",
        extra={
            "PYTHONPATH": os.pathsep.join(
                str(Path(m.__file__).resolve().parents[1]) for m in (A["dbus_next"], Image)
            ),
            "PYTHONDONTWRITEBYTECODE": "1",
        },
    )
    until("private Settings portal", lambda: owns(sess, A["DEST"]))
    start("a11y", args.atspi_launcher, "--launch-immediately")
    until("private accessibility service", lambda: owns(sess, "org.a11y.Bus"))
    addr = sess.call("org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus", "GetAddress")[0]
    require(str(d.runtime) in addr, "unexpected accessibility bus")
    d.env["AT_SPI_BUS_ADDRESS"] = addr
    bus = connect(addr)
    sess.call(
        "org.a11y.Bus",
        "/org/a11y/bus",
        "org.freedesktop.DBus.Properties",
        "Set",
        "ssv",
        "org.a11y.Status",
        "IsEnabled",
        Variant("b", True),
    )
    if not owns(bus, A["REG"]):
        start("registry", args.atspi_launcher.with_name("at-spi2-registryd"))
    until("private registry", lambda: owns(bus, A["REG"]))
    library = Path(d.env["XDG_DATA_HOME"]) / "papertoy/shaders"
    library.mkdir(parents=True)
    magenta = library / "Magenta.glsl"
    magenta.write_bytes((P["S"]["SPIKE"] / "shaders/Magenta field.glsl").read_bytes())
    original = SOURCE.read_bytes()
    assert sha(original) == "73bdb285fa192348e5c978a1537181940b7add03e02b9ed14635425ee664da72"
    exact = library / "Shore.glsl"
    exact.write_bytes(original)
    near = original.replace(b"original", b"Original", 1)
    assert len(original) == len(near) and sum(a != b for a, b in zip(original, near)) == 1
    (library / "Tidelines.glsl").write_bytes(near)
    profile = d.config / "papertoy/launcher.toml"
    launcher = args.package / "bin/papertoy-desktop"
    app = start(
        "settings",
        "strace",
        "-D",
        "-f",
        "-qq",
        "-s",
        "256",
        "-e",
        "trace=execve,connect,openat",
        "-o",
        d.logs / "calls.trace",
        launcher,
        service=False,
    )
    window = F["window"](d, app.pid)
    con = f"[con_id={window['id']}]"
    require(window["app_id"] == P["APP"], "wrong Settings window")

    def apps():
        return bus.call(A["REG"], A["ROOT"], A["ACC"], "GetChildren")[0]

    ref = until(
        "real Settings registered",
        lambda: next((r for r in apps() if bus.pid(r[0]) == app.pid), None),
    )

    def tree():
        def read():
            try:
                return A["dump"](bus, ref)
            except RuntimeError as err:
                if "UnknownObject" not in str(err):
                    raise

        return until("stable Settings tree", read)

    def labels(rows):
        return {r["name"]: r for r in rows}

    def press(label):
        r = labels(tree())[label]
        require(
            bus.call(ref[0], r["path"], "org.a11y.atspi.Action", "DoAction", "i", 0)[0],
            label,
        )

    def pressed(label):
        return any(r["name"] == label and (r["checked"] or r["selected"] or r["pressed"]) for r in tree())

    def snap(stage):
        rows = tree()
        (d.logs / (stage + ".json")).write_text(json.dumps(rows, indent=2))
        (d.logs / (stage + ".png")).write_bytes(d.run("grim", "-o", F["TARGET"], "-t", "png", "-"))
        return rows

    until("Magenta initial draft", lambda: pressed("Magenta"))
    press(F["PEER"])
    until("peer selected", lambda: pressed(F["PEER"]))
    press("Apply wallpaper")
    saved = until("confirmed Magenta", lambda: profile.exists() and profile.read_bytes())
    (pid,) = P["direct"](app.pid)
    require(
        tomllib.loads(saved.decode())["last_confirmed"]
        == dict(shader_source=magenta.read_text(), shader_path=str(magenta), selected_output=F["PEER"]),
        "wrong confirmed shader or audio",
    )
    (d.logs / "confirmed.toml").write_bytes(saved)
    receipt(
        d,
        "binaries",
        launcher=str(launcher),
        launcher_sha256=sha(launcher.read_bytes()),
        companion_sha256=sha(Path(f"/proc/{app.pid}/exe").read_bytes()),
        renderer_sha256=sha(Path(f"/proc/{pid}/exe").read_bytes()),
    )

    def unchanged(stage):
        w, h, pixels, _ = F["frame"](d, F["PEER"])
        require(
            pixels == bytes([255, 0, 255]) * (w * h)
            and P["direct"](app.pid) == {pid}
            and profile.read_bytes() == saved,
            "browsing changed wallpaper",
        )
        receipt(
            d,
            stage,
            app=app.pid,
            renderer=pid,
            peer_sha256=sha(pixels),
            profile_sha256=sha(saved),
            window=window["id"],
        )

    until(
        "unobstructed Magenta wallpaper",
        lambda: F["frame"](d, F["PEER"])[2][:3] == bytes([255, 0, 255]),
    )
    unchanged("confirmed")
    keys.tap("Tab")
    until("first focus remains Magenta", lambda: labels(tree())["Magenta"]["focused"])
    keys.tap("Tab")
    until("second focus is exact copy", lambda: labels(tree())["Shore"]["focused"])
    keys.tap("Space")
    until("exact copy drafted", lambda: pressed("Shore"))
    rows = snap("exact")
    unchanged("selected exact copy")
    require(
        CAPTION in labels(rows),
        "Exact Tidelines source selected; silent still caption absent",
    )
    source_png = HERE.parent / "desktop/companion/src/art/tidelines.png"
    assert sha(source_png.read_bytes()) == "14e39b04bc8dd1195616314b23b6f37e5eac79ef1bea132c5bcdef564ee7fb52"
    src = Image.open(source_png).convert("RGB")
    palette = set(src.get_flattened_data())

    def check(stage, present, apply=True):
        from PIL import ImageChops, ImageStat

        rows = labels(snap(stage))
        img = Image.open(d.logs / (stage + ".png")).convert("RGB")
        hits = [
            (i % img.width, i // img.width) for i, p in enumerate(img.get_flattened_data()) if p in palette
        ]
        require(present == (CAPTION in rows), f"{stage}: wrong accessible caption")
        if present:
            require(not (rows[CAPTION]["states"][0] & (1 << 11)), "caption is focusable")
            require(len(hits) > 500, f"{stage}: no painted artwork")
            xs, ys = zip(*hits)
            box = (min(xs), min(ys), max(xs) + 1, max(ys) + 1)
            crop = img.crop(box)
            w, h = crop.size
            error = ImageStat.Stat(ImageChops.difference(src.resize((48, 27)), crop.resize((48, 27)))).rms
            receipt(d, "picture", stage=stage, box=box, rms=error)
            require(
                abs(w * 9 / 16 - h) < 2 and max(error) < 5,
                f"{stage}: wrong or clipped source frame",
            )
        else:
            require(len(hits) < 100, f"{stage}: art remained visible")
        require(
            bool(rows["Apply wallpaper"]["states"][0] & (1 << 8)) == apply,
            "wrong Apply availability",
        )
        unchanged(stage)
        return rows

    check("wide", True)
    require(labels(tree())["Shore"]["focused"], "revealing art stole keyboard focus")
    keys.tap("Tab")
    until("next focus is next shader, not the still", lambda: labels(tree())["Tidelines"]["focused"])
    press("Tidelines")
    until("near match selected", lambda: pressed("Tidelines"))
    check("same-name-one-byte", False)
    press("Shore")
    until("exact draft selected", lambda: pressed("Shore"))
    # Same inode, same length, same mtime. A metadata-only cache must not keep the picture.
    st = exact.stat()
    exact.write_bytes(near)
    os.utime(exact, ns=(st.st_atime_ns, st.st_mtime_ns))
    until("one-byte edit detected", lambda: CAPTION not in labels(tree()))
    check("edited-in-place", False)
    exact.write_bytes(original)
    until("exact bytes restored", lambda: CAPTION in labels(tree()))
    exact.rename(library / "Renamed.glsl")
    until(
        "missing exact draft",
        lambda: "Renamed" in labels(tree()) and "Shore" not in labels(tree()),
    )
    check("renamed-missing", False, False)
    os.mkfifo(exact)
    (library / "Renamed.glsl").rename(library / "Reef.glsl")
    until("catalog still updating beside FIFO", lambda: "Reef" in labels(tree()))
    check("fifo", False, False)
    exact.unlink()
    press("Reef")
    until("renamed exact source selected", lambda: pressed("Reef"))
    check("renamed-selected", True)
    press("System playback")
    until("playback options", lambda: "Soft Glow" in labels(tree()))
    press("Soft Glow")
    until("effect drafted", lambda: pressed("Soft Glow"))
    check("effect-draft", True)
    press("Off")
    until("Off drafted", lambda: pressed("Off"))

    def resize(w, h):
        F["sway"](d, con, "resize", "set", str(w), str(h))
        F["sway"](d, con, "move", "position", "center")
        time.sleep(0.4)

    def visible(stage):
        rows = check(stage, True)
        node = F["window"](d, app.pid)
        rect = node["rect"]
        client = node["window_rect"]
        x, y, w, h = rows["Apply wallpaper"]["window_extents"]
        x += rect["x"] + client["x"]
        y += rect["y"] + client["y"]
        button = Image.open(d.logs / (stage + ".png")).crop((x + 4, y + 3, x + w - 4, y + h - 3))
        button.resize((button.width * 2, button.height * 2)).save(d.logs / (stage + "-apply.png"))
        txt = d.run("tesseract", d.logs / (stage + "-apply.png"), "stdout", "--psm", "7").decode().casefold()
        (d.logs / (stage + ".ocr")).write_text(txt)
        require("apply wallpaper" in txt, stage + ": Apply not visibly painted")
        return rows

    visible("wide-visible")
    resize(560, 720)
    visible("narrow")
    resize(1220, 760)
    sess.call(
        A["DEST"],
        A["PPATH"],
        "org.papertoy.Test",
        "Set",
        "ssv",
        A["GNOME"],
        "text-scaling-factor",
        Variant("d", 2.0),
    )
    until(
        "rendered 200% text",
        lambda: labels(tree())["Shader library"]["window_extents"][3] >= 32,
    )
    visible("text-200")
    resize(900, 650)
    visible("default-text-200")
    resize(560, 720)
    visible("narrow-text-200")
    button = "Wallpaper brightness"
    field = "Wallpaper brightness percent"
    for _ in range(24):
        if labels(tree()).get(button, {}).get("focused"):
            break
        keys.tap("Tab")
    require(labels(tree()).get(button, {}).get("focused"), "stacked brightness not reachable by keyboard")
    require(field not in labels(tree()), "brightness initially expanded")
    keys.tap("Return")
    keys.tap("Tab")
    expanded = until("named stacked brightness field focused", lambda: (
        rows if (rows := labels(tree())).get(field, {}).get("focused") else None
    ))
    # Rune sets expanded on the accessibility node, but the pinned AccessKit
    # AT-SPI bridge does not translate it. Verify the named field and record
    # the native state separately so this does not claim an announcement.
    receipt(d, "stacked brightness", named_field_focused=True,
            atspi_expanded=bool(expanded[button]["states"][0] & (1 << 10)))
    keys.tap("Tab")
    until("stacked brightness reset focused",
          lambda: labels(tree()).get("Reset to 100%", {}).get("focused"))
    keys.tap("Shift+Tab")
    keys.tap("Shift+Tab")
    keys.tap("Return")
    until("brightness collapsed", lambda: field not in labels(tree()))
    unchanged("brightness disclosure at 200%")
    sess.call(
        A["DEST"],
        A["PPATH"],
        "org.papertoy.Test",
        "Set",
        "ssv",
        A["GNOME"],
        "text-scaling-factor",
        Variant("d", 1.0),
    )
    resize(900, 650)
    until(
        "regular text",
        lambda: labels(tree())["Shader library"]["window_extents"][3] == 16,
    )
    press("Manage folders")
    until("real folder management", lambda: "Choose folder…" in labels(tree()))
    require(
        "Add bundled shaders" in labels(tree()),
        "no way to discover the bundled example",
    )
    before = {p.name: p.read_bytes() for p in library.iterdir()}
    press("Add bundled shaders")
    prefs = profile.with_name("library.toml")

    root = Path(
        until(
            "example folder watched",
            lambda: prefs.exists() and tomllib.loads(prefs.read_text())["roots"][0],
        )
    )
    require(
        (root / "Tidelines.glsl").read_bytes() == original and
        (root / "Pipes.glsl").read_bytes() == (HERE.parent / "desktop/companion/examples/Pipes.glsl").read_bytes() and
        not (root.stat().st_mode & 0o222),
        "wrong contents or writable bundled folder",
    )
    press("Back to library")
    until("Reef still selected", lambda: pressed("Reef"))
    require("Pipes (bundled example)" in labels(tree()), "Pipes missing from the picker")
    names = [n for n in labels(tree()) if n.startswith("Tidelines (")]
    require(len(names) == 2, "expected separate bundled and same-name user rows")
    (bundled,) = [n for n in names if n != "Tidelines (shaders)"]
    press(bundled)
    until("bundled draft", lambda: pressed(bundled))
    check("bundled", True)
    require(
        before == {p.name: p.read_bytes() for p in library.iterdir()},
        "user files changed",
    )
    trace = (d.logs / "calls.trace").read_text()

    execs = re.findall(r'execve\("([^"]+)".*= 0', trace)
    forbidden = [
        s
        for s in trace.splitlines()
        if ("connect(" in s and re.search(r"pipewire-[0-9]|pulse/native", s))
        or ("openat(" in s and "/dev/snd/" in s)
    ]
    receipt(d, "silence", executables=execs, unexpected=forbidden)
    require(
        not forbidden and not any(re.search(r"pw-record|parec|arecord", p) for p in execs),
        "unexpected capture",
    )
    require(
        [Path(p).name for p in execs]
        == ["papertoy-desktop", "papertoy-companion", "papertoy", ".papertoy-wrapped"],
        "unexpected process in the Settings/renderer tree",
    )
    if args.capture_hero:
        target = F["TARGET"]

        def apply_and_capture(label, source, stage):
            before = F["frame"](d, target)[2][:3]
            press(label)
            until(f"{label} drafted", lambda: pressed(label))
            press(target)
            press("Apply wallpaper")

            def confirmed():
                entry = tomllib.loads(profile.read_text())["last_confirmed"]
                return entry["selected_output"] == target and entry["shader_source"] == source

            until(f"{label} confirmed on the Settings output", confirmed)
            until("wallpaper visible around Settings", lambda: F["frame"](d, target)[2][:3] != before)
            snap(stage)

        resize(780, 650)
        F["sway"](d, con, "move", "position", "24", "75")
        apply_and_capture("Pipes (bundled example)", (root / "Pipes.glsl").read_text(), "pipes-hero")
        resize(900, 650)
        apply_and_capture(bundled, original.decode(), "hero")


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for n in ("package", "atspi-launcher", "vulkan-icd", "egl-vendor"):
        p.add_argument("--" + n, required=True, type=lambda s: Path(s).resolve(strict=True))
    p.add_argument("--evidence", required=True, type=Path)
    p.add_argument("--capture-hero", action="store_true", help="also apply the bundled shaders on the private test output")
    args = p.parse_args()
    args.with_tray = False
    args.renderer_only = True
    args.evidence.mkdir(parents=True, exist_ok=False)
    require(ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) == 0, "cannot own descendants")
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, F["SHARED"]["interrupt"])
    with tempfile.TemporaryDirectory(prefix="t-") as tmp:
        d = F["Desktop"](Path(tmp), args.evidence.resolve(), args)
        try:
            with contextlib.ExitStack() as stack:
                stack.callback(P["reap"])
                run(d, stack, args)
        finally:
            require(not P["descendants"](os.getpid()), "fixture leaked processes")
    require(not Path(tmp).exists(), "private profile survived")
    receipt(d, "PASS", teardown=True)


if __name__ == "__main__":
    main()

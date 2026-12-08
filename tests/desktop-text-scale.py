#!/usr/bin/env python3
"""Measure real Settings glyphs and traverse enlarged layouts on private Sway.

Uses the desktop-accessibility.py fixture's typed Settings portal (dbus-next,
Pillow), not a Rune environment override. No AT-SPI, pointer, or host settings.
"""

import argparse
import contextlib
import csv
import ctypes
import json
import os
from pathlib import Path
import runpy
import signal
import sys
import tempfile
import time

K = runpy.run_path(str(Path(__file__).with_name("desktop-keyboard.py")))
A = runpy.run_path(str(Path(__file__).with_name("desktop-accessibility.py")))
F, P, require, until, receipt = (K[k] for k in ("F", "P", "require", "until", "receipt"))


def audit(d, stack, pids):
    F["start"](d, stack)
    keys = K["Keys"](d, stack)
    launch = d.args.package / "bin/papertoy-desktop"
    library = Path(d.env["XDG_DATA_HOME"]) / "papertoy/shaders"
    library.mkdir(parents=True)
    for name in ("Magenta", "Cyan"):
        (library / (name + ".glsl")).write_bytes(
            (P["S"]["SPIKE"] / "shaders" / (name + " field.glsl")).read_bytes()
        )
    stack.enter_context(
        d.process(
            "portal",
            sys.executable,
            Path(A["__file__"]),
            "--portal-service",
            extra={
                "PYTHONPATH": os.pathsep.join(
                    str(Path(mod.__file__).resolve().parents[1]) for mod in (A["dbus_next"], A["Image"])
                ),
                "PYTHONDONTWRITEBYTECODE": "1",
            },
        )
    )
    pids.extend(p.pid for p in d.children.values())
    portal_log = d.logs / "portal.log"
    until("private portal ready", lambda: "ready" in portal_log.read_text())
    bus = [
        "busctl",
        "--address=" + d.env["DBUS_SESSION_BUS_ADDRESS"],
        "--auto-start=no",
        "--json=short",
        "call",
    ]
    app_env = {"GSETTINGS_BACKEND": "memory"}
    if d.args.vulkan_icd:
        app_env["VK_DRIVER_FILES"] = str(d.args.vulkan_icd)

    def open_settings(label, factor):
        offset = portal_log.stat().st_size
        app = stack.enter_context(d.process(label, launch, extra=app_env, service=False))
        pids.append(app.pid)

        def read():
            for line in portal_log.read_bytes()[offset:].decode().splitlines():
                sender, op, ns, key, value = json.loads(line)
                if [op, ns, key, value] == ["ReadOne", A["GNOME"], "text-scaling-factor", factor]:
                    pid = json.loads(
                        d.run(*bus, A["DBUS"], A["BPATH"], A["DBUS"], "GetConnectionUnixProcessID", "s", sender)
                    )["data"][0]
                    if pid == app.pid:
                        return sender

        sender = until("packaged process read desktop preference", read)
        n = F["window"](d, app.pid)
        require(n["app_id"] == P["APP"], "wrong application")
        receipt(
            d,
            "portal read",
            label=label,
            factor=factor,
            sender=sender,
            pid=app.pid,
            exe=os.readlink(f"/proc/{app.pid}/exe"),
            wrapper=str(launch),
        )
        return app, f"[con_id={n['id']}]"

    def geometry(con, dpi, *, editor_room=False):
        # The multiline field is 256 zoomed points high. Keep the output
        # narrow, but give the field room above the pinned footer so its
        # outline and source are visible together at 200% text.
        height = (1800 if dpi == 1 else 4000) if editor_room else 800
        F["sway"](d, f"output {F['TARGET']} mode --custom 1280x{height}")
        F["sway"](d, "output", F["TARGET"], "scale", str(dpi))
        if dpi == 2 or editor_room:
            F["sway"](d, con, "fullscreen", "enable")
        else:
            F["sway"](d, con, "fullscreen", "disable")
            F["sway"](d, con, "resize", "set", "900", "650")
            F["sway"](d, con, "move", "position", "center")
        until(
            "correct private output scale",
            lambda: any(
                o["name"] == F["TARGET"] and o["scale"] == dpi and o["current_mode"]["height"] == height
                for o in json.loads(d.run("swaymsg", "-rt", "get_outputs"))
            ),
        )
        time.sleep(0.4)

    def capture(label):
        w, h, rgb, _ = F["frame"](d, F["TARGET"])
        file = d.logs / (label + ".png")
        file.write_bytes(K["png"](w, h, rgb))
        return file, w, rgb

    def measure(label):
        file, _, _ = capture(label)
        tsv = d.run("tesseract", file, "stdout", "-l", "eng", "--psm", "11", "tsv").decode()
        (d.logs / (label + ".tsv")).write_text(tsv)
        words = {}
        tokens = [r for r in csv.DictReader(tsv.splitlines(), delimiter="\t", quoting=csv.QUOTE_NONE) if r["level"] == "5"]
        for i, line in enumerate(tokens):
            token = line["text"].casefold().strip("‘’'\"")
            # Measure the heading, not a second occurrence in the status/caption.
            if token == "shader" and (i + 1 == len(tokens) or tokens[i + 1]["text"].casefold() != "library"):
                continue
            if token in ("shader", "choose", "magenta") and token not in words:
                words[token] = [int(line[key]) for key in ("left", "top", "width", "height")]
        receipt(d, "measured glyph boxes", frame=file.name, words=words)
        require(
            words.keys() == {"shader", "choose", "magenta"},
            "cannot identify heading, caption and shader button from rendered pixels",
        )
        return words

    def enlarged(label, normal, large):
        for word, (_, _, w, h) in large.items():
            w0, h0 = normal[word][2:]
            # Glyph ink can round differently at the two sizes, but a 150%
            # clamp must not pass as 200%. Both dimensions must nearly double.
            require(
                abs(w - 2 * w0) <= 3 and abs(h - 2 * h0) <= 3,
                f"{label} did not double {word}: {w0}x{h0} → {w}x{h}",
            )

    order = K["LIBRARY_ORDER"]

    def traverse(app, label, dpi, settings=False):
        def step(key, expected, name):
            keys.tap(key)
            # Some controls scroll into view on the next compositor frame.
            # Wait for the settled visible focus, without sending another key.
            def settled():
                w, h, rgb, _ = F["frame"](d, F["TARGET"])
                try:
                    actual = K["visible_focus"](d, w, rgb, 2 * dpi)
                except F["Failure"]:
                    return False
                if actual != expected:
                    return False
                (d.logs / f"{label}-{name}.png").write_bytes(K["png"](w, h, rgb))
                return True
            try:
                until(f"enlarged traversal reached {expected}", settled, timeout=4)
            except F["Failure"]:
                capture(f"{label}-{name}-failed")
                raise

        step("Tab", "Library", "initial-tab")
        if settings:
            step("Right", "Settings", "settings-tab")
            keys.tap("Return")
            capture(f"{label}-settings-page")
            controls = K["SETTINGS_ORDER"][1:]
        else:
            controls = order[1:]
        for i, expected in enumerate(controls, 1):
            step("Tab", expected, f"tab-{i:02d}")
        require(not K["wallpaper_children"](app.pid) and not (d.config / "papertoy/launcher.toml").exists(),
                "navigation applied wallpaper")
        keys.tap("Return")
        until("keyboard Quit", lambda: app.poll() == 0 and not F["toplevels"](d))
        receipt(
            d,
            "enlarged traversal",
            arm=label,
            dpi=dpi,
            text=2.0,
            labels=controls,
            quit_exit=app.returncode,
        )

    def set_text(factor):
        d.run(
            *bus, A["DEST"], A["PPATH"], "org.papertoy.Test", "Set", "ssv",
            A["GNOME"], "text-scaling-factor", "d", str(factor),
        )

    def compact():
        compact_app, con = open_settings("compact", 2.0)
        geometry(con, 1)
        rect = F["window"](d, compact_app.pid)["rect"]
        require(rect["width"] / 2 < 520 or rect["height"] / 2 < 300,
                "enlarged window does not exercise the compact layout")
        # The solid cyan shader must actually be visible before traversing the
        # pinned footer. A pending or failed preview takes a different layout.
        cyan = bytes(F["COLORS"]["Cyan"])
        try:
            until("cyan preview arrived in compact layout",
                  lambda: F["frame"](d, F["TARGET"])[2].count(cyan) > 1024)
        except F["Failure"]:
            capture("compact-preview-not-visible")
            raise
        traverse(compact_app, "compact-editor", 1)

    if d.args.compact_only:
        set_text(2.0)
        compact()
        return

    app, con = open_settings("live", 1.0)
    geometry(con, 1)
    base = measure("baseline")

    # Test live text without a preceding fullscreen/DPI transition. Otherwise
    # Sway can still be configuring the floating window when we scan its pixels.
    set_text(2.0)
    time.sleep(0.4)
    enlarged("live text size", base, measure("live-200"))
    receipt(d, "live zoom window geometry", rect=F["window"](d, app.pid)["rect"])
    geometry(con, 1, editor_room=True)
    traverse(app, "live-text", 1)
    cold, con = open_settings("cold", 2.0)
    geometry(con, 1)
    enlarged("cold text size", base, measure("cold-200"))
    geometry(con, 2, editor_room=True)
    traverse(cold, "combined", 2)
    settings, con = open_settings("settings", 2.0)
    geometry(con, 1)
    traverse(settings, "settings", 1, settings=True)
    compact()
    set_text(1.0)
    dpi_app, con = open_settings("dpi", 1.0)
    geometry(con, 2)
    enlarged("output DPI", base, measure("dpi-only"))
    require(not K["wallpaper_children"](dpi_app.pid), "DPI-only probe started wallpaper")


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for arg in ("package", "vulkan-icd"):
        p.add_argument("--" + arg, type=lambda s: Path(s).resolve(strict=True), required=arg == "package")
    p.add_argument("--evidence", type=Path, required=True)
    p.add_argument("--compact-only", action="store_true")
    args = p.parse_args()
    args.renderer_only, args.with_tray = True, False
    logs = args.evidence.resolve()
    logs.mkdir(parents=True, exist_ok=False)
    require(ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) == 0, "cannot claim fixture descendants")
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, F["SHARED"]["interrupt"])
    pids = []
    temp = tempfile.TemporaryDirectory(prefix="pt-zoom-")
    root = Path(temp.name)
    d = F["Desktop"](root, logs, args)
    try:
        with temp, contextlib.ExitStack() as stack:
            stack.callback(P["reap"])
            audit(d, stack, pids)
    finally:
        require(
            not root.exists() and not any(map(F["live"], pids)) and not P["descendants"](os.getpid()),
            "fixture leak",
        )
        receipt(d, "teardown", runtime_removed=True, stopped=pids)
    receipt(d, "PASS", route="independent live/cold 200% text, output DPI, and enlarged keyboard reachability")


if __name__ == "__main__":
    main()

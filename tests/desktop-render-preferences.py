#!/usr/bin/env python3
"""Library render recommendations and Wallpaper precedence on private Sway.

Use the arguments documented for desktop-displays.py, including wtype on PATH.
"""
import argparse
import contextlib
import csv
import json
from pathlib import Path
import runpy
import signal
import subprocess as sp
import sys
import tempfile
import tomllib

S = runpy.run_path(str(Path(__file__).with_name("desktop-session.py")))
F, until, require, receipt, live = (S[k] for k in ("F", "until", "require", "receipt", "live"))
MAIN, PEER = S["DISPLAY"], S["PEER"]


def run(d, stack):
    # Use the app's opaque variant for OCR against synthetic saturated colors.
    d.env["RUNE_REDUCE_TRANSPARENCY"] = "1"
    s = S["Session"](d, stack)
    shared = d.root / "Shared"
    shared.mkdir()
    other = shared / s.source.name
    other.write_bytes(s.cyan)
    library_prefs = s.dir / "library.toml"
    library_prefs.write_text(f"version = 1\nroots = [{json.dumps(str(shared))}]\n")
    library_raw = library_prefs.read_bytes()
    prefs = s.dir / "render-preferences.toml"
    seed = (
        "# last confirmed before recommendations existed\nversion = 1\nrevision = 7\n[last_confirmed]\n"
        f"shader_path = {json.dumps(str(s.source))}\nshader_source = {json.dumps(s.original.decode())}\n"
        "selected_output = {policy = 'all'}\n[last_confirmed.render]\nresolution = [640, 360]\nfps_cap = 24\n"
        f"[last_confirmed.overrides.{PEER}]\nresolution = [240, 160]\n"
    ).encode()
    s.profile.write_bytes(seed)

    def child(n, size, rate, source, target=None, running=True):
        def observe():
            rows = s.rows()
            if len(rows) < n:
                return
            tail = rows[-1]
            if target is None:
                args = ["--all-displays", "--resolution", size, "--frame-rate", str(rate),
                        "--render-override", f"240x160::{PEER}", "--no-audio"]
            else:
                args = ["--no-audio", "--output", target, "--resolution", size, "--frame-rate", str(rate)]
            require(len(rows) == n and tail["args"][:-1] == args, str(rows))
            require(tail["managed"] == "1" and tail["source"] == S["digest"](source), str(tail))
            require(not any(live(row["pid"]) for row in rows[:-1]), "superseded renderer survived")
            if live(tail["pid"]) == running:
                return tail["pid"]
        return until(f"managed child {n} with exact size, rate and shader bytes", observe)

    def pixels(label, color):
        F["pixels"](d, label, PEER, F["COLORS"][color])
        F["pixels"](d, label + "-main", MAIN, F["COLORS"][color], corners_only=True)

    def confirmed(revision, path, size, rate, target=None):
        def observe():
            raw = s.profile.read_bytes()
            doc = tomllib.loads(raw.decode())
            if doc["revision"] != revision:
                return
            expect = dict(shader_path=str(path), shader_source=path.read_bytes().decode(),
                          render=dict(resolution=size, fps_cap=rate),
                          selected_output=target or dict(policy="all"),
                          overrides={PEER: dict(resolution=[240, 160])})
            require(doc == dict(version=1, revision=revision, last_confirmed=expect), str(doc))
            return raw
        raw = until(f"launcher revision {revision}", observe)
        (d.logs / f"launcher-{revision}.toml").write_bytes(raw)
        return raw

    def local(expect):
        raw = prefs.read_bytes()
        require(tomllib.loads(raw.decode()) == expect, raw.decode())
        return raw

    def keys(*args):
        d.run("wtype", "-s", "300", *args, "-s", "100")

    def write(value):
        keys("-M", "ctrl", "-k", "a", "-m", "ctrl", "-d", "70", value)

    def picker_ocr(label, *extra):
        # Restrict OCR to the picker; saturated pixels outside the window
        # can interfere with reading its small labels in a full screen image.
        rect = F["window"](d, app.pid)["rect"]
        w, _, rgb, _ = F["frame"](d, MAIN)
        x, y = rect["x"] + 22, rect["y"] + 130
        width, height = rect["width"] // 2, 280
        rows = []
        for yy in range(y, y + height):
            start = (yy * w + x) * 3
            gray = rgb[start + 1:start + 3 * width:3]
            zoom = bytearray(2 * width)
            zoom[::2] = zoom[1::2] = gray
            rows.append(zoom * 2)
        image = d.logs / (label + ".pgm")
        image.write_bytes(f"P5\n{width * 2} {height * 2}\n255\n".encode() + b"".join(rows))
        return x, y, d.run("tesseract", image, "stdout", "-l", "eng", "--psm", "6", *extra).decode()

    def recommendation_status(label, phrase):
        def observe():
            words = " ".join(picker_ocr(label)[2].split())
            if phrase.casefold() in words.casefold():
                return words
        receipt(d, label, text=until(phrase, observe))

    def picker_press(label, control):
        want = control.casefold().split()

        def locate():
            x, y, tsv = picker_ocr(label, "tsv")
            words = [w for w in csv.DictReader(tsv.splitlines(), delimiter="\t", quoting=csv.QUOTE_NONE)
                     if w["level"] == "5"]
            for i, first in enumerate(words):
                match = words[i:i + len(want)]
                if [w["text"].casefold().strip("()") for w in match] == want:
                    last = match[-1]
                    return (x + (int(first["left"]) + int(last["left"]) + int(last["width"])) // 4,
                            y + (2 * int(first["top"]) + int(first["height"])) // 4)
        point = until(control, locate)
        F["click"](d, *point)
        receipt(d, label, control=control, click=point)

    def disclosure(label):
        picker_press(label, "Shader render preferences")

    def apply(label):
        s.press(label, "Apply wallpaper")

    def unchanged(raw, n):
        rows = s.rows()
        require(s.profile.read_bytes() == raw and len(rows) == n and live(rows[-1]["pid"]),
                "saving or editing preferences changed the running wallpaper")
        require(library_prefs.read_bytes() == library_raw and s.source.read_bytes() == s.original
                and other.read_bytes() == s.cyan, "a Library write touched a watched file or folder list")

    original_defaults = dict(resolution=[640, 360], fps_cap=24)
    expect = dict(version=1, shaders={str(s.source): dict(resolution=[320, 180])})
    app = s.launch("legacy", MAIN)
    pixels("legacy", "Magenta")
    child(1, "640x360", 24, s.original)
    require(not prefs.exists() and s.profile.read_bytes() == seed, "legacy restore migrated state")

    # Click a real disclosure and use Tab/Return to edit and save. An invalid
    # recommendation is rejected without making a preferences or launcher file.
    disclosure("open-first-preferences")
    keys("-k", "Tab")
    write("0x180")
    keys("-k", "Tab", "-k", "Tab", "-k", "Return")
    recommendation_status("invalid-recommendation", "Render size must be")
    require(not prefs.exists(), "invalid recommendation was saved")
    unchanged(seed, 1)
    keys("-M", "shift", "-k", "Tab", "-k", "Tab", "-m", "shift")
    write("320x180")
    keys("-k", "Tab", "-k", "Tab", "-k", "Return")
    recommendation_status("valid-recommendation", "Preferences saved")
    local(expect)
    unchanged(seed, 1)
    apply("apply-recommended-size")
    pixels("size-applied", "Magenta")
    child(2, "320x180", 24, s.original)
    saved = confirmed(8, s.source, [320, 180], 24)
    expect["wallpaper"] = dict(policy="use-shader", defaults=original_defaults)
    local(expect)

    s.press("shared-shader", "Magenta Shared")
    disclosure("open-shared-preferences")
    keys("-k", "Tab", "-k", "Tab")
    write("12")
    keys("-k", "Tab", "-k", "Return")
    recommendation_status("shared-recommendation", "Preferences saved")
    expect["shaders"][str(other)] = dict(fps_cap=12)
    local(expect)
    unchanged(saved, 2)
    apply("apply-recommended-rate")
    pixels("rate-applied", "Cyan")
    child(3, "640x360", 12, s.cyan)
    saved = confirmed(9, other, [640, 360], 12)
    # Change the recommendation without applying, then restart. Restore must
    # not use the new rate, and must neither write preferences nor confirm.
    disclosure("close-recommendation")
    disclosure("reopen-recommendation")
    keys("-k", "Tab", "-k", "Tab")
    write("20")
    keys("-k", "Tab", "-k", "Return")
    expect["shaders"][str(other)] = dict(fps_cap=20)
    new_local = local(expect)
    unchanged(saved, 3)
    s.quit("quit-for-restart", app)
    watch = S["no_writes"](s.dir, stack)
    app = s.launch("restart-with-new-recommendation", MAIN)
    pixels("restarted", "Cyan")
    child(4, "640x360", 12, s.cyan)
    require(s.profile.read_bytes() == saved and prefs.read_bytes() == new_local, "restart rewrote settings")
    watch()

    s.press("select-live-shared-file", "Magenta Shared")
    s.press("display-page", "Settings")
    s.press("ignore-recommendation", "Override with display defaults")
    unchanged(saved, 4)
    invalid = b"not valid GLSL;\n"
    other.write_bytes(invalid)
    apply("apply-failing-override")
    S["status"](d, "failed-apply", "Renderer stopped")
    child(5, "640x360", 24, invalid, running=False)
    expect["wallpaper"]["policy"] = "override"
    failed_local = local(expect)
    require(s.profile.read_bytes() == saved, "failed Apply confirmed a new profile")
    watch = S["no_writes"](s.dir, stack)
    s.press("retry-confirmed", "Retry")
    pixels("retried", "Cyan")
    child(6, "640x360", 12, s.cyan)
    require(s.profile.read_bytes() == saved and prefs.read_bytes() == failed_local, "Retry rewrote settings")
    watch()

    other.write_bytes(s.cyan)
    s.press("named-peer", PEER)
    apply("apply-named-with-override")
    F["pixels"](d, "named-peer-wallpaper", PEER, F["COLORS"]["Cyan"])
    child(7, "240x160", 24, s.cyan, PEER)
    saved = confirmed(10, other, [240, 160], 24, PEER)
    s.press("library-for-clear", "Library")
    disclosure("open-for-clear")
    picker_press("clear-recommendation", "Clear preferences")
    recommendation_status("cleared-recommendation", "Preferences cleared")
    del expect["shaders"][str(other)]
    local(expect)
    unchanged(saved, 7)
    (d.logs / "render-preferences.toml").write_bytes(prefs.read_bytes())
    s.quit("final-quit", app)
    return [row["pid"] for row in s.rows()]


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for key in ("renderer", "companion", "egl-vendor", "vulkan-icd"):
        p.add_argument("--" + key, type=lambda s: Path(s).resolve(strict=True), required=True)
    p.add_argument("--evidence", type=Path, required=True)
    args = p.parse_args()
    args.with_tray = False
    logs = args.evidence.resolve()
    logs.mkdir(parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix="pt-") as tmp, contextlib.ExitStack() as stack:
        d = F["Desktop"](Path(tmp), logs, args)
        receipt(d, "inputs", runtime=tmp, inputs={
            k: dict(path=str(v), sha256=S["digest"](v.read_bytes()))
            for k, v in vars(args).items() if isinstance(v, Path) and k != "evidence"
        })
        F["start"](d, stack)
        pids = [p.pid for p in d.children.values()] + run(d, stack)
    F["SHARED"]["checkpoint"]()
    require(not any(map(live, pids)) and not Path(tmp).exists(), "fixture survived cleanup")
    receipt(d, "PASS: render recommendations", stopped=pids, runtime_removed=True)


if __name__ == "__main__":
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, F["SHARED"]["interrupt"])
    try:
        main()
    except (F["Failure"], OSError, ValueError, sp.SubprocessError) as e:
        F["SHARED"]["checkpoint"]()
        sys.exit(f"FAIL: {e}")

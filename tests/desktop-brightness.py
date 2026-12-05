#!/usr/bin/env python3
"""Check RGB gain on private Sway, with the real companion and renderer."""

import argparse
import contextlib

import re
from pathlib import Path
import runpy
import signal
import subprocess as sp
import tempfile
import tomllib

S = runpy.run_path(str(Path(__file__).with_name("desktop-session.py")))
F = S["F"]
MAIN, PEER = F["TARGET"], F["PEER"]
red = "void mainImage(out vec4 c,in vec2 p){c=vec4(1,0,0,1);}\n"
green = red.replace("1,0,0,1", "0,1,0,1")

# Inspect the actual RGBA8 back buffer before its first Mesa swap. A Wayland
# screenshot has already composited alpha, so it cannot prove alpha invariance.
READBACK = r"""
#include <dlfcn.h>
#include <fcntl.h>
#include <stdlib.h>
#include <unistd.h>
unsigned int eglSwapBuffers(void *d,void *s) {
    static int once;
    if (!once++) {
        void *(*proc)(const char *)=dlsym(RTLD_NEXT,"eglGetProcAddress");
        void (*pixel)(int,int,int,int,unsigned,unsigned,void*)=proc("glReadPixels");
        unsigned char rgba[4]; pixel(75,75,1,1,0x1908,0x1401,rgba);
        int fd=open(getenv("PT_RGBA"),O_CREAT|O_EXCL|O_WRONLY,0600);
        if(fd<0 || write(fd,rgba,4)!=4) _exit(78); close(fd);
    }
    unsigned int (*swap)(void*,void*)=dlsym(RTLD_NEXT,"eglSwapBuffers");
    return swap(d,s);
}
"""


def post_and_alpha(d, s):
    so = d.root / "rgba.so"
    sp.run(
        ["cc", "-shared", "-nostdlib", "-fPIC", "-x", "c", "-", "-o", so],
        input=READBACK.encode(),
        check=True,
    )
    post = d.root / "post.glsl"
    pipeline = d.root / "fixture.toml"
    # Red becomes green only if every upstream pass receives full-strength red.
    # A base-only gain makes this blue, a gain before AND after makes it blue too.
    post.write_text(
        "#version 330 core\nin vec2 vUv; out vec4 fragColor; uniform sampler2D uInputTexture;\nvoid main(){vec4 v=texture(uInputTexture,vUv);fragColor=vec4(v.r>.9 ? vec3(0,1,0) : vec3(0,0,1),v.a);}"
    )
    pipeline.write_text(
        f'[[passes]]\nkind = base\npath = "{s.source}"\n[[passes]]\nkind = postprocess\neffect = glow_grade\nstrength = 0.70\n[[passes]]\nkind = postprocess\npath = "{post}"\n[audio]\nenabled = false\n'
    )
    s.source.write_text(red)
    for name, source in [("base", [s.source]), ("post", ["--pipeline", pipeline])]:
        for n, c in [(100, 255), (50, 128), (0, 0)]:
            label = f"rgba-{name}-{n}"
            out = d.logs / (label + ".rgba")
            argv = [
                d.args.renderer,
                "--no-audio",
                "--output",
                PEER,
                "--opacity",
                "0.375",
                "--brightness",
                str(n),
                *source,
            ]
            with d.process(
                label,
                "strace",
                "-D",
                "-f",
                "-qq",
                "-e",
                "trace=connect,execve,openat",
                "-o",
                d.logs / (label + ".trace"),
                *argv,
                extra=dict(F["renderer_env"](d), LD_PRELOAD=str(so), PT_RGBA=str(out)),
            ):
                raw = F["until"](
                    label,
                    lambda: out.exists()
                    and len(out.read_bytes()) == 4
                    and out.read_bytes(),
                )
                assert tuple(raw) == (
                    (c, 0, 0, 96) if name == "base" else (0, c, 0, 96)
                ), (label, raw)
                F["receipt"](d, label, rgba=list(raw), source=str(source))
            audit_silent(d.logs / (label + ".trace"))
    for bad in ["101", "-1", "50.5", "1_0", "NaN"]:
        res = sp.run(
            [d.args.renderer, "--no-audio", "--brightness", bad, s.source],
            env=d.env,
            cwd=d.cwd,
            capture_output=True,
            timeout=5,
        )
        assert (
            res.returncode == 1
            and b"brightness must be a whole percentage" in res.stderr
        ), (bad, res)
        F["receipt"](d, "rejected CLI brightness", value=bad)


def audit_silent(path):
    for line in path.read_text().splitlines():
        assert not (
            (
                "connect(" in line
                and re.search(r"pipewire-\d+|pulse/native|no-pulse", line)
            )
            or ("openat(" in line and "/dev/snd/" in line)
            or ("execve(" in line and re.search(r"pw-record|parec|arecord", line))
        ), line


def run(d, stack, case):
    s = S["Session"](d, stack)
    s.source.write_text(red)
    if case == "engine":
        for value, channel in [(None, 255), (50, 128), (0, 0)]:
            for name, src, rgb in [
                ("red", red, (channel, 0, 0)),
                ("green", green, (0, channel, 0)),
            ]:
                s.source.write_text(src)
                label = f"{name}-{value}"
                opts = [] if value is None else ["--brightness", str(value)]
                with d.process(
                    label,
                    d.args.renderer,
                    "--no-audio",
                    "--output",
                    PEER,
                    *opts,
                    s.source,
                    extra=F["renderer_env"](d),
                ):
                    F["pixels"](d, label, PEER, rgb)
        post_and_alpha(d, s)
        return
    other = s.library / "Green.glsl"
    other.write_text(green)
    # A black gain-zero frame must not be confused with a missing layer.
    stack.enter_context(d.process("underlay", "swaybg", "-c", "#234567"))
    bare = F["pixels"](d, "bare-main", MAIN, (35, 69, 103))
    F["pixels"](d, "bare-peer", PEER, bare)

    def launch(label):
        app = stack.enter_context(
            d.process(
                label,
                "strace",
                "-D",
                "-f",
                "-qq",
                "-s",
                "256",
                "-e",
                "trace=connect,execve,openat",
                "-o",
                d.logs / (label + ".trace"),
                d.args.companion,
                "--output",
                PEER,
                "--renderer",
                s.proxy,
                service=False,
            )
        )
        s.window(app.pid)
        return app

    def profile(rev, value, path, all_outputs=False):
        def probe():
            if not s.profile.exists():
                return
            raw = s.profile.read_bytes()
            doc = tomllib.loads(raw.decode())
            if doc["revision"] != rev:
                return
            want = {
                "shader_path": str(path),
                "shader_source": green if path == other else red,
                "selected_output": {"policy": "all"} if all_outputs else PEER,
            }
            if value != 100:
                want["brightness"] = value
            assert doc == {"version": 1, "revision": rev, "last_confirmed": want}, doc
            return raw

        raw = F["until"](f"confirmed rev {rev}", probe)
        (d.logs / f"confirmed-{rev}.toml").write_bytes(raw)
        F["receipt"](
            d, "confirmed", revision=rev, brightness=value, sha256=S["digest"](raw)
        )
        return raw

    def child(n, value):
        rows = s.rows()
        assert len(rows) == n and not any(F["live"](r["pid"]) for r in rows[:-1]), rows
        r = rows[-1]
        args = r["args"]
        assert (
            F["live"](r["pid"])
            and r["parent"] == app.pid
            and r["managed"] == "1"
            and "--no-audio" in args
        ), r
        assert (
            (args[args.index("--brightness") + 1] == str(value))
            if value != 100
            else "--brightness" not in args
        )
        return r["pid"]

    def colors(label, rgb, all_outputs=False):
        F["pixels"](d, label + "-peer", PEER, rgb)
        F["pixels"](
            d, label + "-main", MAIN, rgb if all_outputs else bare, corners_only=True
        )

    def key(*args):
        d.run("wtype", "-s", "160", *args, "-s", "160")

    def editor():
        # Audio is already off. Move back to the brightness disclosure,
        # open it with Return, then Tab into its editable field.
        s.press("audio-off", "Off")
        key(
            "-M",
            "shift",
            "-k",
            "Tab",
            "-m",
            "shift",
            "-s",
            "130",
            "-k",
            "Return",
            "-s",
            "130",
            "-k",
            "Tab",
        )

    def visible_value(label, value):
        def probe():
            path = d.logs / (label + ".ppm")
            width, _, pixels, ppm = F["frame"](d, MAIN)
            path.write_bytes(ppm)
            # Keep the running status out of the draft OCR. The footer moves
            # up when the running status wraps, so allow room for either height.
            x0, x1, y0, y1 = 210, 637, 584, 650
            draft = d.logs / (label + "-draft.ppm")
            rows = b"".join(pixels[(y * width + x0) * 3:(y * width + x1) * 3] for y in range(y0, y1))
            draft.write_bytes(f"P6\n{x1 - x0} {y1 - y0}\n255\n".encode() + rows)
            for image, mode in ((draft, "6"), (path, "11")):
                text = d.run("tesseract", image, "stdout", "--psm", mode).decode()
                if re.search(
                    rf"Display: (?:HEADLESS-2|All Displays)\s*[^\w\s]?\s*Brightness: {value}%",
                    text,
                ):
                    return text

        F["receipt"](d, label, text=F["until"](label, probe))

    def enter(value):
        key("-M", "ctrl", "-k", "a", "-m", "ctrl", "-d", "60", value)

    def reset():
        s.press("audio-off", "Off")
        key("-M", "shift", "-k", "Tab", "-m", "shift", "-s", "160", "-k", "Return")

    def stable(old, pid, n, rgb, label, all_outputs=False):
        assert (
            s.profile.read_bytes() == old
            and len(s.rows()) == n
            and s.rows()[-1]["pid"] == pid
            and F["live"](pid)
        )
        colors(label, rgb, all_outputs)

    app = launch("settings")
    s.press("choose", "Magenta")
    s.press("first-apply", "Apply wallpaper")
    colors("full", (255, 0, 0))
    first = child(1, 100)
    old = profile(1, 100, s.source)
    S["status"](d, "brightness-control", "Wallpaper brightness")
    watch = S["no_writes"](s.dir, stack)
    editor()
    enter("101")
    s.press("invalid", "Apply wallpaper")
    S["status"](d, "invalid-result", "whole brightness percentage")
    stable(old, first, 1, (255, 0, 0), "invalid-unchanged")
    watch()
    reset()
    key("-M", "shift", "-k", "Tab", "-m", "shift")
    enter("50")
    visible_value("half-draft", 50)
    stable(old, first, 1, (255, 0, 0), "draft-half")
    watch()
    s.press("half", "Apply wallpaper")
    old = profile(2, 50, s.source)
    half = child(2, 50)
    colors("half-red", (128, 0, 0))
    visible_value("half-confirmed", 50)
    assert half != first
    s.press("draft-green", "Green")
    stable(old, half, 2, (128, 0, 0), "before-managed-green")
    s.press("green", "Apply wallpaper")
    old = profile(3, 50, other)
    assert child(2, 50) == half
    colors("half-green", (0, 128, 0))
    # An invalid startup shader at a changed gain must not replace the saved
    # bytes. Recovery uses the saved green snapshot even with its origin broken.
    other.write_text("not GLSL")
    watch = S["no_writes"](s.dir, stack)
    s.press("reject-in-place", "Apply wallpaper")
    F["until"](
        "driver compile rejection on managed APPLY",
        lambda: "Shader compile error in Green"
        in (d.logs / "settings.log").read_text(),
    )
    stable(old, half, 2, (0, 128, 0), "rejected-in-place")
    watch()
    reset()
    stable(old, half, 2, (0, 128, 0), "draft-reset")
    watch()
    s.press("failed", "Apply wallpaper")
    S["status"](d, "recovered", "Restored Green")
    assert child(4, 50) != half
    colors("recovered-green", (0, 128, 0))
    assert s.profile.read_bytes() == old
    watch()
    other.write_text(green)
    s.press("select-all", "All Displays")
    s.press("all-reset", "Apply wallpaper")
    old = profile(4, 100, other, True)
    full = child(5, 100)
    colors("all-green", (0, 255, 0), True)
    reset()
    key("-M", "shift", "-k", "Tab", "-m", "shift")
    enter("0")
    stable(old, full, 5, (0, 255, 0), "draft-zero", True)
    s.press("zero", "Apply wallpaper")
    old = profile(5, 0, other, True)
    child(6, 0)
    colors("all-black", (0, 0, 0), True)
    s.quit("quit", app)
    watch = S["no_writes"](s.dir, stack)
    app = launch("reopened")
    visible_value("restored-draft", 0)
    colors("reopened-black", (0, 0, 0), True)
    pid = child(7, 0)
    assert s.profile.read_bytes() == old
    watch()
    editor()
    key("-k", "Tab", "-s", "160", "-k", "Return")
    visible_value("keyboard-reset", 100)
    stable(old, pid, 7, (0, 0, 0), "restart-reset-draft", True)
    watch()
    s.press("green-again", "Green")
    s.press("reset-apply", "Apply wallpaper")
    profile(6, 100, other, True)
    child(8, 100)
    colors("all-reset-green", (0, 255, 0), True)
    s.quit("quit-again", app)
    for name in ["settings", "reopened"]:
        audit_silent(d.logs / (name + ".trace"))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ("companion", "renderer", "vulkan-icd", "egl-vendor"):
        p.add_argument(
            "--" + name, type=lambda s: Path(s).resolve(strict=True), required=True
        )
    p.add_argument("--case", choices=["engine", "settings"], required=True)
    p.add_argument("--evidence", type=Path, required=True)
    args = p.parse_args()
    args.with_tray = False
    logs = args.evidence.resolve()
    logs.mkdir(parents=True, exist_ok=False)
    with (
        tempfile.TemporaryDirectory(prefix="pt-") as tmp,
        contextlib.ExitStack() as stack,
    ):
        d = F["Desktop"](Path(tmp), logs, args)
        F["start"](d, stack)
        F["receipt"](
            d,
            "inputs",
            renderer=S["digest"](args.renderer.read_bytes()),
            companion=S["digest"](args.companion.read_bytes()),
        )
        run(d, stack, args.case)
        owned = [p.pid for p in d.children.values()]
    assert not Path(tmp).exists() and not any(map(F["live"], owned))
    F["receipt"](d, "PASS", teardown=True)


if __name__ == "__main__":
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, F["SHARED"]["interrupt"])
    main()

#!/usr/bin/env python3
"""Check headless screensaver launch without a tray, compositor, or real profile."""

import argparse
import contextlib
import json
import os
from pathlib import Path
import runpy
import subprocess as sp
import sys
import tempfile

SOURCE_KEY = "user.papertoy.library-path-v1"
KEY_A = "/library/A/Same.glsl"
KEY_B = "/library/B/Same.glsl"


def preferences(path, *, policy="use-shader", fps=12):
    path.write_text(
        "version = 1\n"
        "[wallpaper]\npolicy = 'override'\n"
        "[wallpaper.defaults]\nresolution = [640, 480]\nfps_cap = 50\n"
        f"[screensaver]\npolicy = {json.dumps(policy)}\n"
        "[screensaver.defaults]\nresolution = [321, 181]\nfps_cap = 24\n"
        f"[shaders.{json.dumps(KEY_A)}]\nfps_cap = {fps}\n"
        f"[shaders.{json.dumps(KEY_B)}]\nresolution = [222, 111]\n"
        "[lock_still]\nresolution = [1280, 720]\n"
    )


def native(args, companion):
    fixture = runpy.run_path(str(Path(__file__).with_name("output-reconnect.py")))
    Desktop, until = fixture["Desktop"], fixture["until"]
    args.evidence.mkdir(parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix="pt-") as tmp, contextlib.ExitStack() as stack:
        d = Desktop(Path(tmp), args.evidence.resolve(), args)
        fixture["start_sway"](d, stack)
        fallback = d.root / "fallback.glsl"
        profile = d.root / "profile"
        profile.mkdir(mode=0o700)
        snapshot = profile / "screensaver.glsl"
        fallback.write_text("void mainImage(out vec4 c, in vec2 p) {c=vec4(0.,1.,0.,1.);}\n")
        snapshot.write_text(
            "void mainImage(out vec4 c, in vec2 p) {"
            "if (all(equal(iResolution.xy, vec2(321.,181.))) && iFrameRate == 12.) "
            "c = vec4(0.,0.,1.,1.); "
            "else c = iFrameRate == 30. ? vec4(1.,0.,0.,1.) : vec4(1.,1.,0.,1.);}\n"
        )
        argv = [
            companion, "--launch-screensaver", "--renderer", args.renderer.resolve(strict=True),
            "--profile-dir", profile, "--fallback", fallback,
            "--output", "HEADLESS-1", "--output", "HEADLESS-2",
        ]
        extra = {}
        if args.egl_vendor:
            extra["__EGL_VENDOR_LIBRARY_FILENAMES"] = str(args.egl_vendor.resolve(strict=True))
        if "LD_LIBRARY_PATH" in os.environ:
            extra["LD_LIBRARY_PATH"] = os.environ["LD_LIBRARY_PATH"]

        def pixels(rgb):
            return all(fixture["center"](d, output) == rgb
                       for output in ("HEADLESS-1", "HEADLESS-2"))

        before = snapshot.read_bytes()
        with d.process("selected", *argv, extra=extra):
            until("selected shader at 30 FPS paints both displays", lambda: pixels((255, 0, 0)))
        assert snapshot.read_bytes() == before and list(profile.iterdir()) == [snapshot]
        prefs = profile / "render-preferences.toml"
        preferences(prefs)
        os.setxattr(snapshot, SOURCE_KEY, KEY_A.encode())
        with d.process("custom", *argv, extra=extra):
            until("shader at 321x181 and 12 FPS paints both displays", lambda: pixels((0, 0, 255)))
        assert snapshot.read_bytes() == before
        prefs.unlink()
        snapshot.unlink()
        with d.process("fallback", *argv, extra=extra):
            until("bundled fallback paints both displays", lambda: pixels((0, 255, 0)))
        assert not list(profile.iterdir())
        print("PASS real renderer paints selected and fallback shaders on both displays")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("companion", type=Path)
    parser.add_argument("--renderer", type=Path, help="also test the real renderer with private Sway")
    parser.add_argument("--egl-vendor", type=Path)
    parser.add_argument("--evidence", type=Path)
    args = parser.parse_args()
    if args.renderer and not args.evidence:
        parser.error("--renderer requires --evidence")
    companion = args.companion.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="pt-launch-") as temp:
        root = Path(temp)
        profile = root / "profile"
        snapshot = profile / "screensaver.glsl"
        fallback = root / "Pipes.glsl"
        fallback.write_text("bundled\n")
        fallback.chmod(0o400)
        stub = root / "renderer"
        stub.write_text(
            f"#!{sys.executable}\n"
            "import json, os, pathlib, sys\n"
            "if 'REPLACE' in os.environ:\n"
            "    os.replace(os.environ['REPLACE'], os.environ['SNAPSHOT'])\n"
            "print(json.dumps(dict(args=sys.argv[1:-1], "
            "shader=pathlib.Path(sys.argv[-1]).read_text(), "
            "fd=sys.argv[-1], managed=os.getenv('PAPERTOY_MANAGED'))))\n"
        )
        stub.chmod(0o700)
        home = root / "home"
        home.mkdir()
        env = {
            "HOME": str(home),
            "PATH": os.environ["PATH"],
            "PAPERTOY_MANAGED": "1",
            "SNAPSHOT": str(snapshot),
        }
        for k in ("LD_LIBRARY_PATH",):
            if k in os.environ:
                env[k] = os.environ[k]
        argv = [
            companion, "--launch-screensaver", "--renderer", stub,
            "--profile-dir", profile, "--fallback", fallback,
            "--output", "DP-8", "--output", "DP-7",
        ]
        help_reply = sp.run(argv[:4] + ["--help"], env=env, capture_output=True, text=True, timeout=6)
        assert help_reply.returncode == 0 and "--profile-dir" in help_reply.stdout, help_reply

        def execute(extra=None, failure=False):
            result = sp.run(argv, env={**env, **(extra or {})},
                            capture_output=True, text=True, timeout=6)
            if failure:
                assert result.returncode != 0 and result.stdout == "", result
                return
            assert result.returncode == 0, result
            reply = json.loads(result.stdout)
            assert reply["managed"] is None and reply["fd"].startswith("/proc/self/fd/"), reply
            assert reply["args"][:2] == ["--screensaver", "--no-audio"], reply
            assert reply["args"][-4:] == [
                "--output", "id=DP-7,layer=overlay", "--output", "id=DP-8,layer=overlay",
            ], reply
            return reply

        default = ["--frame-rate", "30"]
        assert execute()["shader"] == "bundled\n"
        assert not profile.exists() and not list(home.iterdir()), "launch initialized desktop state"
        profile.mkdir(mode=0o700)
        snapshot.write_text("previous\n")
        snapshot.chmod(0o400)
        profile.chmod(0o755)
        execute(failure=True)
        profile.chmod(0o700)
        stale = execute()
        assert stale["shader"] == "previous\n" and stale["args"][2:-4] == default, stale

        next_ = profile / ".new"
        next_.write_text("replacement\n")
        assert execute({"REPLACE": str(next_)})["shader"] == "previous\n"
        assert execute()["shader"] == "replacement\n"

        os.setxattr(snapshot, SOURCE_KEY, b"relative-key")
        profile.chmod(0o500)
        assert execute()["args"][2:-4] == default, "invalid attribute changed defaults"
        assert sorted(p.name for p in profile.iterdir()) == ["screensaver.glsl"]
        profile.chmod(0o700)

        prefs = profile / "render-preferences.toml"
        preferences(prefs)
        os.setxattr(snapshot, SOURCE_KEY, KEY_A.encode())
        assert execute()["args"][2:-4] == ["--resolution", "321x181", "--frame-rate", "12"]
        next_.write_bytes(snapshot.read_bytes())
        os.setxattr(next_, SOURCE_KEY, KEY_B.encode())
        pinned = execute({"REPLACE": str(next_)})
        assert pinned["args"][2:-4] == ["--resolution", "321x181", "--frame-rate", "12"]
        assert execute()["args"][2:-4] == ["--resolution", "222x111", "--frame-rate", "24"]
        os.setxattr(snapshot, SOURCE_KEY, KEY_A.encode())
        old_inode = snapshot.stat().st_ino
        preferences(prefs, fps=16)
        assert execute()["args"][2:-4] == ["--resolution", "321x181", "--frame-rate", "16"]
        assert snapshot.stat().st_ino == old_inode
        preferences(prefs, policy="override")
        assert execute()["args"][2:-4] == ["--resolution", "321x181", "--frame-rate", "24"]
        prefs.write_text("malformed\n")
        assert execute()["args"][2:-4] == default
        assert prefs.read_text() == "malformed\n", "launcher rewrote malformed preferences"
        print("PASS recommendation precedence, same-byte selection change, live defaults and corrupt-preferences fallback")

        snapshot.unlink()
        snapshot.symlink_to(root / "missing.glsl")
        execute(failure=True)
        snapshot.unlink()
        os.mkfifo(snapshot)
        execute(failure=True)
        assert not list(home.iterdir()), "headless launch touched HOME"
        print("PASS legacy/default, descriptor pin across replacement, read-only profile, unsafe snapshot rejection")
    if args.renderer:
        native(args, companion)


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Check headless screensaver launch, optionally with a private Wayland renderer."""

import argparse
import contextlib
import json
import os
from pathlib import Path
import runpy
import signal
import socket
import subprocess as sp
import sys
import tempfile
import time

SOURCE_KEY = "user.papertoy.library-path-v1"
KEY_A = "/library/A/Same.glsl"
KEY_B = "/library/B/Same.glsl"
QUIET = "quiet-mode"


def publish_quiet(path, enabled):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as staged:
        staged.write(b"on\n" if enabled else b"off\n")
        staged.flush()
        os.fsync(staged.fileno())
    os.replace(staged.name, path)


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
        for sig in (signal.SIGINT, signal.SIGTERM):
            previous = signal.signal(sig, fixture["smoke"]["interrupt"])
            stack.callback(signal.signal, sig, previous)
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

        def center_pixels():
            return tuple(fixture["center"](d, output) for output in ("HEADLESS-1", "HEADLESS-2"))

        def pixels(rgb):
            return center_pixels() == (rgb, rgb)

        def publish_and_wait(proc, marker):
            assert proc.poll() is None, "screensaver exited before Quiet was enabled"
            start = time.monotonic()
            publish_quiet(marker, True)
            return require_exit(proc, start)

        def require_exit(proc, start):
            assert proc.wait(timeout=0.5) == 0, "Quiet did not cause a clean exit"
            elapsed = time.monotonic() - start
            assert elapsed <= 0.5, f"Quiet took {elapsed:.3f}s to stop the screensaver"
            return elapsed

        def wait_stopped(proc, label):
            until(label, lambda: "State:\tT" in Path(f"/proc/{proc.pid}/status").read_text())

        def require_cleared(start):
            until("Quiet releases both overlays", lambda: center_pixels() == bare, timeout=0.5)
            cleared = time.monotonic() - start
            assert cleared <= 0.5, f"both outputs took {cleared:.3f}s to clear"
            return cleared

        bare = center_pixels()

        before = snapshot.read_bytes()
        with d.process("selected", *argv, extra=extra):
            until("selected shader at 30 FPS paints both displays", lambda: pixels((255, 0, 0)))
        assert snapshot.read_bytes() == before and list(profile.iterdir()) == [snapshot]
        prefs = profile / "render-preferences.toml"
        preferences(prefs)
        os.setxattr(snapshot, SOURCE_KEY, KEY_A.encode())
        with d.process("custom", *argv, extra=extra):
            until("shader at 321x181 and 12 FPS paints both displays", lambda: pixels((0, 0, 255)))
        # Release both overlays without waiting for a slow configured frame.
        preferences(prefs, fps=1)
        quiet = profile / QUIET
        preserved = {p.name: (p.stat().st_ino, p.read_bytes(), os.listxattr(p))
                     for p in profile.iterdir()}
        with d.process("quiet-active", *argv, extra=extra, service=False) as proc:
            until("slow screensaver covers both displays", lambda: pixels((255, 255, 0)))
            start = time.monotonic()
            elapsed = publish_and_wait(proc, quiet)
            cleared = require_cleared(start)
        print(f"PASS active screensaver exited in {elapsed:.3f}s; both outputs cleared in {cleared:.3f}s")
        with d.process("quiet-skip", *argv, extra={**extra, "WAYLAND_DEBUG": "client"},
                       service=False) as proc:
            assert proc.wait(timeout=2) == 0
        assert not (d.logs / "quiet-skip.log").read_bytes(), "quiet launch contacted Wayland"
        # A direct invocation has no profile association, even if it opts in
        # to the independent screensaver/wallpaper handoff.
        with d.process("standalone-screensaver", args.renderer.resolve(strict=True),
                       "--screensaver", "--no-audio", "--output", "id=HEADLESS-1,layer=overlay",
                       fallback, extra={**extra, "PAPERTOY_SCREENSAVER_PROFILE": str(profile),
                                        "PAPERTOY_SCREENSAVER_BASELINE": "bogus"}):
            until("standalone screensaver ignores the unrelated profile",
                  lambda: fixture["center"](d, "HEADLESS-1") == (0, 255, 0))
        with d.process("ordinary-overlay", args.renderer.resolve(strict=True),
                       "--no-audio", "--output", "id=HEADLESS-1,layer=overlay", fallback,
                       extra={**extra, "PAPERTOY_SCREENSAVER_PROFILE": str(profile)}):
            until("ordinary overlay ignores the internal profile hint",
                  lambda: fixture["center"](d, "HEADLESS-1") == (0, 255, 0))
        publish_quiet(quiet, False)
        with d.process("quiet-resumed", *argv, extra=extra):
            until("the next launch uses the unchanged saved mode", lambda: pixels((255, 255, 0)))
        until("first resumed screensaver clears", lambda: center_pixels() == bare)

        # Stop the real, painted old PID before either transition. At resume
        # the state is already OFF, but its inode must no longer match.
        old_inode = quiet.stat().st_ino
        with d.process("quiet-stopped-pid", *argv, extra=extra, service=False) as proc:
            until("old screensaver paints both outputs", lambda: pixels((255, 255, 0)))
            old_pid = proc.pid
            with Path(f"/proc/{old_pid}/cmdline").open("rb") as cmdline:
                assert b"--internal-quiet-baseline" in cmdline.read()
            os.kill(old_pid, signal.SIGSTOP)
            try:
                wait_stopped(proc, "old renderer stopped")
                publish_quiet(quiet, True)
                publish_quiet(quiet, False)
                assert quiet.read_bytes() == b"off\n" and quiet.stat().st_ino != old_inode
                assert proc.poll() is None and pixels((255, 255, 0))
            finally:
                start = time.monotonic()
                os.kill(old_pid, signal.SIGCONT)
            elapsed = require_exit(proc, start)
            cleared = require_cleared(start)
        with d.process("quiet-after-cycle", *argv, extra=extra):
            until("fresh process paints with the retained OFF state", lambda: pixels((255, 255, 0)))
        print(f"PASS stopped PID {old_pid} exited {elapsed:.3f}s after SIGCONT; "
              f"both outputs cleared in {cleared:.3f}s; fresh launch painted")
        assert {p.name: (p.stat().st_ino, p.read_bytes(), os.listxattr(p))
                for p in profile.iterdir() if p != quiet} == preserved
        assert os.getxattr(snapshot, SOURCE_KEY) == KEY_A.encode()
        prefs.unlink()
        snapshot.unlink()
        with d.process("fallback", *argv, extra=extra):
            until("bundled fallback paints both displays", lambda: pixels((0, 255, 0)))
        until("ordinary fallback clears", lambda: center_pixels() == bare)
        quiet.unlink()
        profile.rmdir()

        # With an inherited Wayland FD the optional handoff is intentionally
        # off. Pause our isolated compositor so this live renderer cannot
        # receive a frame callback (or any other Wayland event) after Quiet.
        with socket.socket(socket.AF_UNIX) as wl:
            wl.connect(d.env["WAYLAND_DISPLAY"])
            with d.process("quiet-late-profile", *argv,
                           extra={**extra, "WAYLAND_SOCKET": str(wl.fileno())},
                           pass_fds=(wl.fileno(),), service=False) as proc:
                until("fallback covers both displays without a profile", lambda: pixels((0, 255, 0)))
                assert not profile.exists()
                compositor = d.children["sway"]
                os.kill(compositor.pid, signal.SIGSTOP)
                try:
                    # Confirm the stop before publishing; no frame callback can
                    # wake the renderer once the compositor is stopped.
                    wait_stopped(compositor, "fixture compositor stopped")
                    profile.mkdir(mode=0o700)
                    elapsed = publish_and_wait(proc, quiet)
                finally:
                    os.kill(compositor.pid, signal.SIGCONT)
        until("fallback overlays are gone", lambda: center_pixels() == bare)
        print(f"PASS absent-profile fallback exited in {elapsed:.3f}s with no Wayland events")
        print("PASS selected and fallback rendering, quiet skip and saved-profile resume")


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
            "assert sys.argv[1] == '--internal-quiet-profile'\n"
            "assert sys.argv[3] == '--internal-quiet-baseline'\n"
            "baseline = sys.argv[4]\n"
            "if baseline != 'absent':\n"
            "    fd = int(baseline)\n"
            "    st = os.fstat(fd)\n"
            "    baseline = [st.st_dev, st.st_ino, os.pread(fd, 5, 0).decode()]\n"
            "print(json.dumps(dict(args=sys.argv[5:-1], "
            "shader=pathlib.Path(sys.argv[-1]).read_text(), "
            "fd=sys.argv[-1], managed=os.getenv('PAPERTOY_MANAGED'), "
            "quiet_profile=sys.argv[2], quiet_baseline=baseline)))\n"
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
            assert reply["quiet_profile"] == str(profile), reply
            assert reply["args"][:2] == ["--screensaver", "--no-audio"], reply
            assert reply["args"][-4:] == [
                "--output", "id=DP-7,layer=overlay", "--output", "id=DP-8,layer=overlay",
            ], reply
            return reply

        default = ["--frame-rate", "30"]
        absent = execute()
        assert absent["shader"] == "bundled\n" and absent["quiet_baseline"] == "absent"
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

        quiet = profile / QUIET
        publish_quiet(quiet, False)
        stat = quiet.stat()
        assert execute()["quiet_baseline"] == [stat.st_dev, stat.st_ino, "off\n"]
        snapshot.unlink()
        snapshot.symlink_to(root / "missing.glsl")
        execute(failure=True)
        snapshot.unlink()
        os.mkfifo(snapshot)
        execute(failure=True)
        # Neither shader nor renderer can be used. A successful skip therefore
        # proves state is checked before shader selection and renderer exec.
        fallback.unlink()
        publish_quiet(quiet, True)
        stub.unlink()
        skipped = sp.run(argv, env=env, capture_output=True, text=True, timeout=1)
        assert skipped.returncode == 0 and not skipped.stdout and not skipped.stderr, skipped
        profile.chmod(0o755)
        execute(failure=True)
        profile.chmod(0o700)
        quiet.unlink()
        quiet.symlink_to(root / "missing-marker-target")
        execute(failure=True)
        assert quiet.is_symlink() and not (root / "missing-marker-target").exists()
        quiet.unlink()
        os.mkfifo(quiet)
        execute(failure=True)
        quiet.unlink()
        execute(failure=True)
        alias = root / "profile-alias"
        alias.symlink_to(profile, target_is_directory=True)
        publish_quiet(quiet, True)
        argv[argv.index(profile)] = f"{alias}/."
        execute(failure=True)
        assert not list(home.iterdir()), "headless launch touched HOME"
        print("PASS quiet skip before source and renderer access; unsafe profiles still rejected")
        print("PASS legacy/default, descriptor pin across replacement, read-only profile, unsafe snapshot rejection")
    if args.renderer:
        native(args, companion)


if __name__ == "__main__":
    main()

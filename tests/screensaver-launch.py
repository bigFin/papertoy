#!/usr/bin/env python3
"""Check headless screensaver launch without a tray, compositor, or real profile."""

import argparse
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile

SOURCE_KEY = "user.papertoy.library-path-v1"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("companion", type=Path)
    args = parser.parse_args()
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
        snapshot.unlink()
        snapshot.symlink_to(root / "missing.glsl")
        execute(failure=True)
        snapshot.unlink()
        os.mkfifo(snapshot)
        execute(failure=True)
        assert not list(home.iterdir()), "headless launch touched HOME"
        print("PASS legacy/default, descriptor pin across replacement, read-only profile, unsafe snapshot rejection")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Run Settings on real Weston (no wlr-layer-shell) nested inside disposable Sway."""

import argparse
import contextlib
from pathlib import Path
import runpy
import signal
import tempfile

S = runpy.run_path(str(Path(__file__).with_name("desktop-session.py")))
F, until, require, receipt, live = (S[k] for k in ("F", "until", "require", "receipt", "live"))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for key in ("renderer", "companion", "egl-vendor", "vulkan-icd"):
        p.add_argument(
            "--" + key, type=lambda s: Path(s).resolve(strict=True), required=key in ("renderer", "companion")
        )
    p.add_argument("--evidence", type=Path, required=True)
    a = p.parse_args()
    a.with_tray = False
    logs = a.evidence.resolve()
    logs.mkdir(parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix="pt-") as tmp, contextlib.ExitStack() as stack:
        d = F["Desktop"](Path(tmp), logs, a)
        F["start"](d, stack)
        weston = stack.enter_context(
            d.process(
                "weston",
                "weston",
                "--backend=wayland",
                "--renderer=pixman",
                "--shell=kiosk",
                "--no-config",
                "--width=1280",
                "--height=800",
                "--idle-time=0",
                "--socket=private-weston",
            )
        )
        until("Weston socket", lambda: (d.runtime / "private-weston").is_socket())
        n = F["window"](d, weston.pid)
        F["sway"](d, f"[con_id={n['id']}]", "fullscreen", "enable")
        s = S["Session"](d, stack)
        extra = {"WAYLAND_DISPLAY": "private-weston", **F["renderer_env"](d)}
        app = stack.enter_context(
            d.process("settings", a.companion, "--renderer", a.renderer, extra=extra, service=False)
        )
        S["status"](d, "ready", "Choose a shader")
        s.press("select", "Magenta")
        s.press("apply", "Apply wallpaper")
        S["status"](d, "reason", "does not support wallpaper layer-shell")
        require(not s.profile.exists(), "unsupported renderer confirmed on disk")
        s.press("retry", "Retry")
        S["status"](d, "usable", "Choose a shader")
        s.press("quit", "Quit Papertoy Desktop")
        until("Quit", lambda: app.poll() == 0)
        pids = [p.pid for p in d.children.values()] + [app.pid]
        receipt(
            d, "unsupported compositor", weston=weston.pid, settings=app.pid, profile_absent=not s.profile.exists()
        )
    require(not Path(tmp).exists() and not any(map(live, pids)), "teardown failed")
    receipt(d, "PASS", runtime_removed=True)


if __name__ == "__main__":
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, F["SHARED"]["interrupt"])
    main()

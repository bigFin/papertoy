#!/usr/bin/env python3
"""Playback and login startup on private Sway, D-Bus and PipeWire only."""

import argparse
import contextlib
import json
import os
import runpy
import signal
import subprocess as sp
import sys
import tempfile
import time
import tomllib
from pathlib import Path

S = runpy.run_path(str(Path(__file__).with_name("desktop-session.py")))
A = runpy.run_path(str(Path(__file__).with_name("audio-privacy.py")))
F, until, require, receipt, live = (S[k] for k in ("F", "until", "require", "receipt", "live"))
APP = "io.github.bigFin.PapertoyDesktop"


def run(d, stack, case):
    s = S["Session"](d, stack)
    if case == "tray-only":
        # The Home Manager marker is not relative to the active profile.
        s.dir = s.dir.rename(d.root / "alternate-profile")
        s.profile = s.dir / s.profile.name
    (s.library / "Cyan.glsl").write_bytes(s.cyan)
    entry_name = APP + ".desktop"
    # Model an installed package's immutable entry and a stable profile symlink.
    # The same gate accepts an actual packaged wrapper/entry via --package.
    package = d.args.package or d.root / "test-package"
    if not d.args.package:
        (package / "bin").mkdir(parents=True)
        launcher = package / "bin/papertoy-desktop"
        launcher.write_text(
            f'#!{sys.executable}\nimport os,sys\nos.execv({str(d.args.companion)!r}, [{str(d.args.companion)!r}, "--renderer", {str(d.args.renderer)!r}, *sys.argv[1:]])\n'
        )
        launcher.chmod(0o700)
        (package / "share/applications").mkdir(parents=True)
        (package / "share/applications" / entry_name).write_text(
            "[Desktop Entry]\nType=Application\nName=Papertoy Settings\nExec=" + str(launcher) + "\n"
        )
    profile = d.root / "installed profile"
    if d.args.package:
        # Install only into this disposable, explicitly named profile.
        sp.run(
            ["nix", "profile", "add", "--offline", "--profile", str(profile), str(package)], check=True, timeout=40
        )
    else:
        profile.symlink_to(package, target_is_directory=True)
    launcher = profile / "bin/papertoy-desktop"
    require(launcher.resolve() == (package / "bin/papertoy-desktop").resolve(), "wrong installed launcher")
    d.env["XDG_DATA_DIRS"] = str(profile / "share")
    d.env.update(F["renderer_env"](d))
    if case == "login":
        for wrong, why in [(None, "no WAYLAND_DISPLAY"), ("not-a-socket", "Wayland session socket")]:
            env = dict(d.env)
            if wrong is None:
                del env["WAYLAND_DISPLAY"]
            else:
                env["WAYLAND_DISPLAY"] = wrong
            ret = sp.run(
                [launcher, "--background"], env=env, stdin=sp.DEVNULL, capture_output=True, text=True, timeout=5
            )
            require(ret.returncode != 0 and why in ret.stderr, "invalid graphical session was not refused")
            receipt(d, "invalid session refused", display=wrong, code=ret.returncode, reason=ret.stderr.strip())
    def prepare_audio(desktop):
        conf = desktop.config / "pipewire/pipewire.conf.d/99-synthetic.conf"
        conf.parent.mkdir(parents=True)
        conf.write_text("context.spa-libs = { audiotestsrc = audiotestsrc/libspa-audiotestsrc }")
        A["private_audio"](desktop, stack)

    prepare_audio(d)
    auto = d.config / "autostart/io.github.bigFin.PapertoyDesktop.desktop"
    require(not auto.parent.exists(), "autostart not initially empty")
    target = S["PEER"]
    bare = F["pixels"](d, "bare", target)
    sentinel = stack.enter_context(
        d.process(
            "manual",
            d.args.renderer,
            "--output",
            S["DISPLAY"],
            "--no-audio",
            "--frame-rate",
            "8",
            F["shader"](d, "sentinel"),
        )
    )
    F["pixels"](d, "manual-before", S["DISPLAY"], F["COLORS"]["sentinel"])

    def launch(label, *args):
        return stack.enter_context(
            d.process(label, launcher, *args, extra={"WAYLAND_DEBUG": "client"}, service=False)
        )

    def children(pid):
        return {int(p) for t in Path(f"/proc/{pid}/task").glob("*/children") for p in t.read_text().split()}

    def verify_identity(owner, child, rec):
        def exe(p):
            return str(Path(f"/proc/{p}/exe").resolve(strict=True))

        args = Path(f"/proc/{owner}/cmdline").read_bytes().rstrip(b"\0").split(b"\0")
        if d.args.package:
            require(
                exe(owner) == str(d.args.companion)
                and os.fsdecode(args[args.index(b"--renderer") + 1]) == str(d.args.renderer)
                and exe(child) == str(d.args.renderer.with_name(".papertoy-wrapped")),
                "wrong package closure",
            )
        receipt(
            d,
            "owned processes",
            controller=owner,
            companion=exe(owner),
            renderer=child,
            renderer_exe=exe(child),
            recorder=rec,
            recorder_exe=exe(rec),
        )

    def recorder(owner, desktop=d):
        A["linked"](desktop, A["A"] + ":monitor")
        graph = {n["id"]: n for n in json.loads(desktop.run("pw-dump"))}
        (stream,) = [
            p
            for n in graph.values()
            if (p := n.get("info", {}).get("props", {})).get("media.class") == "Stream/Input/Audio"
        ]
        pid = int(graph[int(stream["client.id"])]["info"]["props"]["pipewire.sec.pid"])
        (child,) = children(owner.pid)
        require(pid in children(child), "recorder not owned")
        verify_identity(owner.pid, child, pid)
        return child, pid

    def quit(label, app):
        s.press(label, "Quit Papertoy Desktop")
        until("Quit", lambda: app.poll() == 0 and not F["toplevels"](d))

    def still_manual(label):
        require(sentinel.poll() is None, "manual renderer exited")
        if case == "quiet":
            # The tray host's 32-pixel bar covers the top edge of HEADLESS-1.
            # Measure the wallpaper beneath it, not the bar's black pixels.
            def sample():
                w, h, rgb, ppm = F["frame"](d, S["DISPLAY"])
                points = ((2, 40), (w - 3, 40), (2, h - 3), (w - 3, h - 3), (w // 2, h // 2))
                colors = [tuple(rgb[(y*w+x)*3:(y*w+x)*3+3]) for x, y in points]
                return (points, colors, ppm) if all(c == F["COLORS"]["sentinel"] for c in colors) else None

            points, colors, ppm = until("standalone wallpaper beneath the tray bar", sample)
            (d.logs / (label + ".ppm")).write_bytes(ppm)
            receipt(d, label, output=S["DISPLAY"], points=points, rgb=colors)
            return
        F["pixels"](d, label, S["DISPLAY"], F["COLORS"]["sentinel"], corners_only=True)

    def scroll_settings_bottom(app):
        rect = F["window"](d, app.pid)["rect"]
        F["sway"](d, "seat", "seat0", "cursor", "set",
                  str(rect["x"] + rect["width"] // 2), str(rect["y"] + rect["height"] // 2))
        F["wire"](d, 5, 3, int(time.monotonic() * 1000) & 0xffffffff, 0, 800 * 256)
        F["wire"](d, 5, 4)

    saved = (
        "# preserve this comment and exact bytes\nversion = 1\nrevision = 7\n[last_confirmed]\nshader_path = "
        + json.dumps(str(s.source))
        + "\nshader_source = "
        + json.dumps(s.original.decode())
        + "\nselected_output = "
        + json.dumps(target)
        + '\naudio = "system-playback"\n'
    ).encode()
    s.profile.write_bytes(saved)
    if case == "tray-only":
        s.source.unlink()  # Only the confirmed snapshot can supply Magenta.
    else:
        s.source.write_bytes(b"broken origin; restore must use snapshot")
    check = S["no_writes"](s.dir, stack)
    bar = stack.enter_context(contextlib.ExitStack())
    bus = ("busctl", "--address=" + d.env["DBUS_SESSION_BUS_ADDRESS"], "--auto-start=no", "--json=short")
    watcher = "org.kde.StatusNotifierWatcher"

    def items():
        raw = d.run(
            *bus,
            "get-property",
            watcher,
            "/StatusNotifierWatcher",
            watcher,
            "RegisteredStatusNotifierItems",
            check=False,
        )
        return json.loads(raw)["data"] if raw.strip() else None

    if case in ("tray", "services", "tray-only", "quiet"):
        bar.enter_context(d.process("swaybar", "swaybar", "-b", "smoke", "-s", d.env["SWAYSOCK"]))
        until("private tray host", lambda: items() == [])
    else:
        for name in (watcher, "org.freedesktop.StatusNotifierWatcher"):
            require(
                json.loads(
                    d.run(
                        *bus,
                        "call",
                        "org.freedesktop.DBus",
                        "/org/freedesktop/DBus",
                        "org.freedesktop.DBus",
                        "NameHasOwner",
                        "s",
                        name,
                    )
                )["data"]
                == [False],
                "unexpected tray host",
            )

    def action(label):
        (item,) = until("registered tray item", items)
        service, _, obj = item.partition("/")
        menu = json.loads(d.run(*bus, "get-property", service, "/" + obj, "org.kde.StatusNotifierItem", "Menu"))["data"]

        def entry():
            layout = json.loads(
                d.run(
                    *bus, "call", service, menu, "com.canonical.dbusmenu", "GetLayout", "iias", "0", "1", "1", "label"
                )
            )
            return next(
                (
                    i
                    for c in layout["data"][1][2]
                    for i, props, _ in [c["data"]]
                    if props.get("label", {}).get("data") == label
                ),
                None,
            )

        i = until("exported " + label, entry)
        d.run(
            *bus,
            "--expect-reply=no",
            "call",
            service,
            menu,
            "com.canonical.dbusmenu",
            "Event",
            "isvu",
            str(i),
            "clicked",
            "i",
            "0",
            "0",
        )
        receipt(d, "exported menu action", label=label, id=i, service=service)

    def quit_tray(app):
        action("Quit Papertoy Desktop")
        code = app.wait(timeout=12)
        require(code == 0, f"tray controller exited with {code}")
        until("tray item and window removed", lambda: items() == [] and not F["toplevels"](d))
        sockets = list(d.runtime.glob("papertoy-*.sock"))
        require(not sockets, f"session activation endpoint leaked: {sockets}")

    if case == "quiet":
        saver = (profile / "bin/papertoy-screensaver", "--profile-dir", s.dir,
                 "--fallback", s.library / "Cyan.glsl", "--output", target)
        marker = s.dir / "quiet-mode"
        require(not marker.exists(), "quiet must be off before the user requests it")

        def quiet_state(value):
            try:
                return marker.read_text() == value + "\n"
            except FileNotFoundError:
                return False

        def silent(desktop=d):
            return not any(
                n["info"]["props"].get("media.class") == "Stream/Input/Audio"
                for n in json.loads(desktop.run("pw-dump", "Node"))
            )

        app = launch("quiet-baseline", "--background")
        F["pixels"](d, "quiet-baseline-wallpaper", target, F["COLORS"]["Magenta"])
        first = recorder(app)
        require(not F["toplevels"](d), "background start mapped Settings")

        # The same private profile can be used from two Wayland sessions.
        # Use a different runtime and audio graph, not a second invocation
        # that would simply activate the existing companion.
        peer_root = stack.enter_context(tempfile.TemporaryDirectory(prefix="pt-quiet-"))
        peer_logs = d.logs / "shared-profile-peer"
        peer_logs.mkdir()
        peer = F["Desktop"](Path(peer_root), peer_logs, d.args)
        peer.env.update(F["renderer_env"](peer))
        F["start"](peer, stack)
        prepare_audio(peer)
        peer_app = stack.enter_context(peer.process(
            "quiet-peer", launcher, "--profile-dir", s.dir, "--background", service=False
        ))
        F["pixels"](peer, "quiet-peer-before", target, F["COLORS"]["Magenta"])
        peer_first = recorder(peer_app, peer)

        with d.process("quiet-active-overlay", *saver, service=False) as overlay:
            F["pixels"](d, "quiet-baseline-overlay", target, F["COLORS"]["Cyan"])
            require(overlay.poll() is None, "overlay exited before Quiet mode")
            action("Turn on Quiet mode")
            until("Quiet mode saved on", lambda: quiet_state("on"))
            until("owned animation and capture stopped", lambda:
                  overlay.poll() == 0 and not any(map(live, first))
                  and not children(app.pid) and silent())
        until("other Wayland session honors the same profile inhibit", lambda:
              not any(map(live, peer_first)) and not children(peer_app.pid) and silent(peer))
        F["pixels"](peer, "quiet-peer-cleared", target, bare)
        require(s.profile.read_bytes() == saved, "Quiet mode rewrote confirmed wallpaper")
        F["pixels"](d, "quiet-bare", target, bare)
        still_manual("quiet-standalone-untouched")
        with d.process("quiet-idle-attempt", *saver, service=False) as blocked:
            require(blocked.wait(timeout=4) == 0, "Quiet mode did not skip the idle launch")
        F["pixels"](d, "quiet-still-bare", target, bare)
        quit_tray(app)

        with A["watch"](d, "quiet-restart-and-exit-audio", silent=True):
            app = launch("quiet-cold-start", "--background")
            until("quiet tray registered again", lambda: len(items() or []) == 1)
            require(quiet_state("on") and s.profile.read_bytes() == saved, "Quiet mode did not persist")
            F["pixels"](d, "quiet-cold-still-bare", target, bare)
            action("Open settings")
            s.window(app.pid)
            s.press("quiet-recover-settings", "Settings")
            scroll_settings_bottom(app)
            s.press("quiet-off-settings", "Turn off Quiet mode")
            until("Quiet mode saved off", lambda: quiet_state("off"))
            require(not children(app.pid) and silent(), "turning Quiet mode off implicitly started playback")
            F["pixels"](d, "quiet-off-still-bare", target, bare)
        require(not children(peer_app.pid) and silent(peer), "other session resumed when Quiet turned off")
        F["pixels"](peer, "quiet-peer-still-bare", target, bare)
        require(s.profile.read_bytes() == saved, "leaving Quiet rewrote confirmed wallpaper")
        with d.process("quiet-overlay-available-again", *saver, service=False):
            F["pixels"](d, "quiet-overlay-restored", target, F["COLORS"]["Cyan"])
        s.press("quiet-explicit-apply", "Apply wallpaper")
        F["pixels"](d, "quiet-explicit-wallpaper", target, F["COLORS"]["Magenta"])
        second = recorder(app)
        require(set(first).isdisjoint(second), "explicit Apply retained stopped processes")
        quit_tray(app)
        until("explicit Apply processes stopped at quit", lambda: not any(map(live, second)))
        still_manual("quiet-standalone-after-quit")
        remove_package(d, profile, package, launcher)
        return [sentinel.pid, peer_app.pid, *first, *second, *peer_first, *[p.pid for p in peer.children.values()]]

    if case == "tray-only":

        def assert_idle(label, app, *, hidden=False):
            tray = until("registered tray item", items)
            require(len(tray) == 1 and app.poll() is None, "more than one controller or missing tray process")
            service = tray[0].partition("/")[0]
            owner = json.loads(
                d.run(
                    *bus,
                    "call",
                    "org.freedesktop.DBus",
                    "/org/freedesktop/DBus",
                    "org.freedesktop.DBus",
                    "GetConnectionUnixProcessID",
                    "s",
                    service,
                )
            )["data"]
            require(owner == [app.pid], "registered tray item is not owned by the controller")
            require(not children(app.pid), "idle controller started a child")
            require(
                not any(
                    n["info"]["props"].get("media.class") == "Stream/Input/Audio"
                    for n in json.loads(d.run("pw-dump", "Node"))
                ),
                "idle controller started capture",
            )
            if hidden:
                require(not F["toplevels"](d), "tray-only launch mapped Settings")
                trace = (d.logs / (label + ".log")).read_bytes()
                require(
                    b"wl_registry" in trace and b"get_toplevel(" not in trace,
                    "missing trace or transient Settings window",
                )
            F["pixels"](d, label, target, bare)
            require(s.profile.read_bytes() == saved, "idle controller changed confirmed bytes")
            check()
            receipt(d, "idle tray", stage=label, owner=app.pid, tray=tray, hidden=hidden)

        custom_profile = ("--profile-dir", s.dir)
        app = launch("tray-only", "--tray-only", *custom_profile)
        until("read-only bootstrap", lambda: "Idle. Use Apply wallpaper" in (d.logs / "tray-only.log").read_text())
        d.run(launcher, "--tray-only")
        d.run(launcher, "--background")
        assert_idle("tray-only", app, hidden=True)
        action("Open settings")
        s.window(app.pid)
        S["status"](d, "open-from-tray", "Idle. Use Apply wallpaper")
        assert_idle("open-from-tray", app)
        d.run("wtype", "-M", "alt", "-k", "F4", "-m", "alt")
        until("Settings hidden", lambda: not F["toplevels"](d))
        d.run("gio", "launch", profile / "share/applications" / entry_name)
        s.window(app.pid)
        assert_idle("open-from-launcher", app)
        quit_tray(app)
        check()
        require(
            s.profile.read_bytes() == saved and not auto.parent.exists(), "quitting idle changed startup or profile"
        )
        receipt(d, "quit idle without profile writes", sha256=S["digest"](saved))

        marker = d.config / "papertoy-desktop/start-in-tray-managed"
        marker.parent.mkdir()
        marker_target = d.root / "managed-tray-marker"
        marker_target.touch()
        marker.symlink_to(marker_target)
        auto.parent.mkdir()
        auto.write_text(
            "[Desktop Entry]\nType=Application\nName=Restore Papertoy wallpaper\nTerminal=false\n"
            'StartupNotify=false\nX-Papertoy-Managed=true\nExec="' + str(launcher) + '" --background\n'
        )
        legacy = auto.read_bytes()
        check_autostart = S["no_writes"](auto.parent, stack)
        app = launch("managed-background", "--background", *custom_profile)
        until(
            "managed read-only bootstrap",
            lambda: "Idle. Use Apply wallpaper" in (d.logs / "managed-background.log").read_text(),
        )
        assert_idle("managed-background", app, hidden=True)
        quit_tray(app)

        app = launch("managed-foreground", *custom_profile)
        s.window(app.pid)
        S["status"](d, "managed-foreground-idle", "Idle. Use Apply wallpaper")
        assert_idle("managed-foreground-idle", app)
        s.press("managed-startup-settings", "Settings")
        # The Startup section can sit below the scrollable render controls.
        scroll_settings_bottom(app)
        S["status"](d, "managed-startup-notice", "Your configuration manages startup")
        quit_tray(app)
        require(auto.read_bytes() == legacy, "managed startup modified the old login entry")
        check_autostart()
        check()

        marker.unlink()
        app = launch("tray-apply", "--tray-only", *custom_profile)
        action("Open settings")
        s.window(app.pid)
        S["status"](d, "tray-apply-idle", "Idle. Use Apply wallpaper")
        assert_idle("tray-apply-idle", app)
        s.press("manual-apply", "Apply wallpaper")
        S["status"](d, "manual-confirmed", "Confirmed Magenta")
        F["pixels"](d, "wallpaper-after-apply", target, F["COLORS"]["Magenta"])
        first = recorder(app)
        updated = tomllib.loads(s.profile.read_text())
        require(
            updated["revision"] == 8 and updated["last_confirmed"]["shader_source"] == s.original.decode(),
            "Apply did not confirm the saved snapshot",
        )
        quit_tray(app)
        until("Apply's renderer and recorder exited", lambda: not any(map(live, first)))
        require(auto.read_bytes() == legacy, "Apply or Quit modified the old login entry")
        check_autostart()
        bar.close()
        F["pixels"](d, "wallpaper-released", target, bare)
        still_manual("manual-after-quit")
        if d.args.package:
            remove_package(d, profile, package, launcher)
        return [sentinel.pid, *first]

    app = launch("foreground")
    s.window(app.pid)
    S["status"](d, "initial-status", "Restored Magenta")
    F["pixels"](d, "seed", target, F["COLORS"]["Magenta"])
    first = recorder(app)
    require(not auto.parent.exists(), "ordinary opening enabled autostart")
    if case == "pause":
        s.press("draft-shader", "Cyan")
        s.press("draft-display-settings", "Settings")
        s.press("draft-display", S["DISPLAY"])
        s.press("pause", "Pause wallpaper")
        S["status"](d, "paused", "Paused")
        until(
            "renderer, recorder and stream gone",
            lambda: not any(map(live, first))
            and not children(app.pid)
            and not any(
                n["info"]["props"].get("media.class") == "Stream/Input/Audio"
                for n in json.loads(d.run("pw-dump", "Node"))
            ),
        )
        F["pixels"](d, "released", target, bare)
        still_manual("manual-after-pause")
        with A["watch"](d, "paused-audio", silent=True):
            S["press_hide"](d)
            until("paused hidden", lambda: not F["toplevels"](d))
            d.run(launcher, "--background")
            require(not F["toplevels"](d) and not children(app.pid), "login resumed or raised paused controller")
            d.run("gio", "launch", profile / "share/applications" / entry_name)
            s.window(app.pid)
            S["status"](d, "still-paused", "Paused")
            require(not children(app.pid), "launcher implicitly resumed wallpaper")
        s.press("resume", "Resume wallpaper")
        S["status"](d, "resumed", "Restored Magenta")
        # On Library the display name only appears in the footer or the
        # renderer report, not in the list of available display choices.
        s.press("draft-library", "Library")
        S["status"](d, "draft-library-visible", "Shader library")
        S["status"](d, "draft-shader-preserved", "Draft: Cyan")
        S["status"](d, "draft-display-preserved", S["DISPLAY"])
        s.press("leave-preview-before-recorder-check", "Settings")
        S["status"](d, "settings-after-draft-check", "Display settings")
        until("wallpaper only, with preview stopped", lambda: len(children(app.pid)) == 1)
        F["pixels"](d, "resumed-snapshot", target, F["COLORS"]["Magenta"])
        second = recorder(app)
        require(set(first).isdisjoint(second), "resume retained previous processes")
        still_manual("manual-after-resume")
        quit("quit", app)
        require(not any(map(live, second)), "Quit left child or recorder")
        receipt(d, "pause and resume ownership", prior=first, resumed=second, untouched=sentinel.pid)
    elif case == "services":
        until("registered tray item", items)
        d.run("wtype", "-M", "alt", "-k", "F4", "-m", "alt")
        until("hidden before watcher exits", lambda: not F["toplevels"](d))
        bar.close()
        until("watcher gone", lambda: items() is None)
        d.run("gio", "launch", profile / "share/applications" / entry_name)
        s.window(app.pid)
        S["status"](d, "after-watcher", "Restored Magenta")
        require(recorder(app) == first, "watcher teardown or activation replaced the wallpaper")
        d.run("wtype", "-M", "alt", "-k", "F4", "-m", "alt")
        until("hidden before bus exits", lambda: not F["toplevels"](d))
        # These are *only* the private fixture's non-activating session services.
        private_bus = d.children.pop("bus")
        private_bus.terminate()
        private_bus.wait(timeout=5)
        d.run(launcher)  # The session Unix endpoint works without D-Bus activation.
        s.window(app.pid)
        S["status"](d, "after-bus", "Restored Magenta")
        require(
            children(app.pid) == {first[0]} and first[1] in children(first[0]), "bus loss replaced owned processes"
        )
        F["pixels"](d, "service-loss-wallpaper", target, F["COLORS"]["Magenta"])
        quit("quit-without-bus", app)
        require(not any(map(live, first)), "Quit after bus loss left the renderer or recorder")
        receipt(d, "watcher then session bus torn down", bus=private_bus.pid, renderer=first[0], recorder=first[1])
    elif case == "tray":
        d.run("wtype", "-M", "alt", "-k", "F4", "-m", "alt")
        until("Settings hidden", lambda: not F["toplevels"](d))
        action("Pause wallpaper")
        until("tray stopped capture and rendering", lambda: not children(app.pid) and not any(map(live, first)))
        F["pixels"](d, "paused-by-tray", target, bare)
        action("Resume wallpaper")
        F["pixels"](d, "resumed-by-tray", target, F["COLORS"]["Magenta"])
        second = recorder(app)
        require(
            set(first).isdisjoint(second) and not F["toplevels"](d),
            "tray action raised Settings or retained previous capture",
        )
        action("Quit Papertoy Desktop")
        until("tray Quit", lambda: app.poll() == 0 and not any(map(live, second)) and items() == [])
        bar.close()
    else:
        s.press("startup-settings", "Settings")
        s.press("explicit-opt-in", "Enable login restore")
        until("login entry persisted", auto.is_file)
        require(
            auto.is_file() and str(launcher) in auto.read_text() and "--background" in auto.read_text(),
            "opt-in did not retain stable package wrapper path",
        )
        (d.logs / "enabled.desktop").write_bytes(auto.read_bytes())
        quit("quit-first", app)
        require(not any(map(live, first)), "first Quit left a renderer or recorder")
        focus = stack.enter_context(
            d.process(
                "focus-sentinel", "foot", "-c", "/dev/null", "-a", "fixture.Focus", "sleep", "300", service=False
            )
        )
        until(
            "focused unrelated toplevel",
            lambda: any(n["app_id"] == "fixture.Focus" and n["focused"] for n in F["toplevels"](d)),
        )

        def focused():
            nodes = F["toplevels"](d)
            require(
                len(nodes) == 1 and nodes[0]["app_id"] == "fixture.Focus" and nodes[0]["focused"],
                "login mapped a window or stole focus",
            )
            receipt(
                d,
                "unrelated window still focused",
                window=nodes[0]["id"],
                pid=nodes[0]["pid"],
                app=nodes[0]["app_id"],
            )

        # GIO parses the real enabled .desktop entry; its TRACE records even a transient Settings toplevel.
        dispatch = stack.enter_context(
            d.process("login-entry", "gio", "launch", auto, extra={"WAYLAND_DEBUG": "client"}, service=False)
        )
        require(dispatch.wait(timeout=5) == 0, "login entry refused")
        F["pixels"](d, "background-snapshot", target, F["COLORS"]["Magenta"])
        focused()
        A["linked"](d, A["A"] + ":monitor")
        graph = {n["id"]: n for n in json.loads(d.run("pw-dump"))}
        (stream,) = [
            p
            for n in graph.values()
            if (p := n.get("info", {}).get("props", {})).get("media.class") == "Stream/Input/Audio"
        ]
        rec = int(graph[int(stream["client.id"])]["info"]["props"]["pipewire.sec.pid"])

        def parent(pid):
            return int(Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[1])

        child = parent(rec)
        owner = parent(child)
        verify_identity(owner, child, rec)
        d.run(launcher, "--background")
        focused()
        before_open = (d.logs / "login-entry.log").read_bytes()
        (d.logs / "before-activation.trace").write_bytes(before_open)
        require(
            b"wl_registry" in before_open and b"get_toplevel(" not in before_open,
            "missing trace or transient Settings toplevel",
        )
        d.run("gio", "launch", profile / "share/applications" / entry_name)
        explicit = until(
            "explicit launcher raised existing controller over sentinel",
            lambda: next(
                (n for n in F["toplevels"](d) if n["app_id"] == APP and n["pid"] == owner and n["focused"]), None
            ),
        )
        receipt(d, "explicit launcher focused Settings", window=explicit["id"], pid=owner)
        focus.terminate()
        focus.wait(3)
        s.window(owner)
        S["status"](d, "opened-background", "Restored Magenta")
        end = time.monotonic() + 1.25
        while time.monotonic() < end:
            require(
                children(owner) == {child} and rec in children(child),
                "activation replaced the background wallpaper",
            )
            time.sleep(0.05)
        still_manual("manual-after-login")
        s.press("disable-settings", "Settings")
        s.press("disable", "Disable login restore")
        until("login entry removed", lambda: not auto.exists())
        s.press("quit-login", "Quit Papertoy Desktop")
        until("background controller and descendants stopped", lambda: not any(map(live, (owner, child, rec))))
        receipt(
            d,
            "focus-free entry and same child on launcher open",
            owner=owner,
            child=child,
            recorder=rec,
            untouched=sentinel.pid,
        )
    check()
    require(s.profile.read_bytes() == saved, "profile bytes changed")
    (d.logs / "untouched-confirmed.toml").write_bytes(saved)
    receipt(d, "no profile directory mutations", sha256=S["digest"](saved))
    still_manual("manual-after-quit")
    if case == "login":
        for label, bad, message in [
            ("missing", None, "No saved wallpaper"),
            ("invalid", b"version = [\n", "Recovery needed"),
        ]:
            if bad is None:
                s.profile.unlink()
            else:
                s.profile.write_bytes(bad)
            unchanged = S["no_writes"](s.dir, stack)
            idle = launch(label, "--background")
            until("windowless reason in log", lambda: message in (d.logs / (label + ".log")).read_text())
            require(not children(idle.pid) and not F["toplevels"](d), "bad profile mapped or rendered")
            d.run("gio", "launch", profile / "share/applications" / entry_name)
            s.window(idle.pid)
            S["status"](d, label + "-visible", message)
            quit(label + "-quit", idle)
            unchanged()
            require(
                s.profile.read_bytes() == bad if bad is not None else not s.profile.exists(),
                "bad restore mutated profile",
            )
    if d.args.package:
        remove_package(d, profile, package, launcher)
        require(not auto.exists(), "autostart cleanup failed")
    return [sentinel.pid, *first]


def remove_package(d, profile, package, launcher):
    sp.run(["nix", "profile", "remove", "--offline", "--profile", str(profile), str(package)], check=True, timeout=40)
    require(not launcher.exists(), "package removal failed")
    receipt(d, "temporary package removed", package=str(package))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for key in ("renderer", "companion", "egl-vendor", "vulkan-icd", "package"):
        p.add_argument(
            "--" + key, type=lambda s: Path(s).resolve(strict=True), required=key in ("renderer", "companion")
        )
    p.add_argument("--case", choices=["pause", "login", "tray", "services", "tray-only", "quiet"], required=True)
    p.add_argument("--evidence", type=Path, required=True)
    args = p.parse_args()
    if args.case == "quiet" and args.package is None:
        p.error("--case quiet requires the actual --package")
    args.with_tray = args.case in ("tray", "services", "tray-only", "quiet")
    logs = args.evidence.resolve()
    logs.mkdir(parents=True, exist_ok=False)
    P = runpy.run_path(str(Path(__file__).with_name("desktop-package.py")))
    import ctypes

    require(ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) == 0, "cannot claim GIO children")
    with tempfile.TemporaryDirectory(prefix="pt-") as tmp, contextlib.ExitStack() as stack:
        stack.callback(P["reap"])
        d = F["Desktop"](Path(tmp), logs, args)
        receipt(
            d,
            "inputs",
            runtime=tmp,
            inputs={
                k: {"path": str(v), "sha256": S["digest"](v.read_bytes())}
                for k, v in vars(args).items()
                if isinstance(v, Path) and v.is_file()
            },
        )
        F["start"](d, stack)
        pids = run(d, stack, args.case) + [p.pid for p in d.children.values()]
    F["SHARED"]["checkpoint"]()
    require(not any(map(live, pids)) and not Path(tmp).exists(), "fixture survived cleanup")
    receipt(d, "PASS", case=args.case, runtime_removed=True)


if __name__ == "__main__":
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, F["SHARED"]["interrupt"])
    main()

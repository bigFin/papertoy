#!/usr/bin/env python3
"""Native Settings probe on private Sway, D-Bus and AT-SPI (no screen reader).

Requires dbus-next, Pillow, at-spi-bus-launcher, sway, swaymsg, grim, xkbcli,
Tesseract; --package names a built desktop output, not the build checkout.
"""

import argparse
import asyncio
import contextlib
import ctypes
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import signal
import sys
import tempfile
import time

import dbus_next
from dbus_next import Message, MessageType, Variant
from dbus_next.aio import MessageBus
from PIL import Image

P = runpy.run_path(str(Path(__file__).with_name("desktop-package.py")))
F = P["F"]
until, require, receipt = (F[k] for k in ("until", "require", "receipt"))
DEST, PPATH, SETTINGS = (
    "org.freedesktop.portal.Desktop",
    "/org/freedesktop/portal/desktop",
    "org.freedesktop.portal.Settings",
)
APPEAR, GNOME = "org.freedesktop.appearance", "org.gnome.desktop.interface"
REG, ROOT, ACC = (
    "org.a11y.atspi.Registry",
    "/org/a11y/atspi/accessible/root",
    "org.a11y.atspi.Accessible",
)
DBUS, BPATH = "org.freedesktop.DBus", "/org/freedesktop/DBus"


async def serve():
    """Synthetic Settings portal only: answer ReadOne, emit typed changes on request."""
    bus = await MessageBus().connect()
    vals = {
        (APPEAR, "color-scheme"): Variant("u", 1),
        (APPEAR, "contrast"): Variant("u", 0),
        (APPEAR, "reduced-motion"): Variant("u", 0),
        (GNOME, "enable-animations"): Variant("b", True),
        (GNOME, "text-scaling-factor"): Variant("d", 1.0),
    }

    def handle(m):
        if m.message_type != MessageType.METHOD_CALL or m.path != PPATH:
            return
        if m.interface == SETTINGS and m.member in ("ReadOne", "Read"):
            key = tuple(m.body)
            if key in vals:
                print(json.dumps([m.sender, m.member, *key, vals[key].value]), flush=True)
                return Message.new_method_return(m, "v", [vals[key]])
            return Message.new_error(m, "org.freedesktop.portal.Error.NotFound", "not supplied in fixture")
        if m.interface == "org.papertoy.Test" and m.member == "Set":
            ns, key, v = m.body
            vals[ns, key] = v
            bus.send(Message.new_signal(PPATH, SETTINGS, "SettingChanged", "ssv", [ns, key, v]))
            print(json.dumps([m.sender, "SettingChanged", ns, key, v.value]), flush=True)
            return Message.new_method_return(m)

    bus.add_message_handler(handle)
    await bus.request_name(DEST)
    print("ready", flush=True)
    await asyncio.Future()


class Bus:
    def __init__(self, loop, address):
        self.loop = loop
        self.conn = loop.run_until_complete(MessageBus(bus_address=address).connect())

    def call(self, dest, path, iface, name, sig="", *args):
        m = Message(
            destination=dest,
            path=path,
            interface=iface,
            member=name,
            signature=sig,
            body=list(args),
        )
        r = self.loop.run_until_complete(asyncio.wait_for(self.conn.call(m), 4))
        if r.message_type == MessageType.ERROR:
            raise RuntimeError(f"{name} {r.error_name}: {r.body}")
        return r.body

    def pid(self, name):
        return self.call(DBUS, BPATH, DBUS, "GetConnectionUnixProcessID", "s", name)[0]

    def close(self):
        self.conn.disconnect()
        self.loop.run_until_complete(self.conn.wait_for_disconnect())


def dump(bus, ref):
    result = []

    def visit(who, path, depth):
        def call(iface, name, sig="", *args):
            return bus.call(who, path, iface, name, sig, *args)[0]

        name = call("org.freedesktop.DBus.Properties", "Get", "ss", ACC, "Name").value
        role_id = call(ACC, "GetRole")
        role = {
            20: "filler",
            23: "frame",
            29: "label",
            39: "panel",
            43: "button",
            37: "page tab",
            38: "page tab list",
            49: "scroll pane",
            54: "status bar",
            61: "text",
            62: "toggle button",
            69: "window",
            75: "application",
            79: "entry",
            83: "heading",
            116: "static",
        }.get(role_id, str(role_id))
        states = call(ACC, "GetState")
        all_bits = sum(word << (i * 32) for i, word in enumerate(states))
        # at-spi2-core atspi-constants.h AtspiStateType (also retain raw state words).
        bits = {
            k: bool(all_bits & (1 << n))
            for k, n in [
                ("checked", 4),
                ("focused", 12),
                ("pressed", 20),
                ("selected", 23),
            ]
        }
        interfaces = call(ACC, "GetInterfaces")
        info = dict(
            path=path,
            depth=depth,
            role=role,
            name=name,
            states=states,
            **bits,
            interfaces=interfaces,
        )
        if depth > 0:
            info["attributes"] = call(ACC, "GetAttributes")
        if "org.a11y.atspi.Text" in interfaces:
            info["text"] = call("org.a11y.atspi.Text", "GetText", "ii", 0, -1)
        if "org.a11y.atspi.Component" in interfaces:
            info["window_extents"] = call("org.a11y.atspi.Component", "GetExtents", "u", 1)
        result.append(info)
        for child in call(ACC, "GetChildren"):
            visit(*child, depth + 1)

    visit(*ref, 0)
    return result


def probe(d, stack, args):
    d.env.update(GSETTINGS_BACKEND="memory", XDG_DATA_DIRS=str(args.package / "share"))
    if args.vulkan_icd:
        d.env["VK_DRIVER_FILES"] = str(args.vulkan_icd)
    F["start"](d, stack)
    keymod = runpy.run_path(str(Path(__file__).with_name("desktop-keyboard.py")))
    keys = keymod["Keys"](d, stack)
    loop = asyncio.new_event_loop()
    stack.callback(loop.close)
    asyncio.set_event_loop(loop)

    def connect(address):
        b = Bus(loop, address)
        stack.callback(b.close)
        return b

    sess = connect(d.env["DBUS_SESSION_BUS_ADDRESS"])

    def start(label, *cmd, extra=None):
        return stack.enter_context(d.process(label, *cmd, extra=extra))

    start(
        "portal",
        sys.executable,
        Path(__file__).resolve(),
        "--portal-service",
        extra={
            "PYTHONPATH": os.pathsep.join(
                str(Path(mod.__file__).resolve().parents[1]) for mod in (dbus_next, Image)
            ),
            "PYTHONDONTWRITEBYTECODE": "1",
        },
    )
    until(
        "fixture portal owns name",
        lambda: sess.call(DBUS, BPATH, DBUS, "NameHasOwner", "s", DEST)[0],
    )
    start("accessibility-bus", args.atspi_launcher, "--launch-immediately")
    until(
        "private a11y launcher",
        lambda: sess.call(DBUS, BPATH, DBUS, "NameHasOwner", "s", "org.a11y.Bus")[0],
    )
    address = sess.call("org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus", "GetAddress")[0]
    require(str(d.runtime) in address, "nonprivate AT-SPI address: " + address)
    a11y = connect(address)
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
    enabled = sess.call(
        "org.a11y.Bus",
        "/org/a11y/bus",
        "org.freedesktop.DBus.Properties",
        "Get",
        "ss",
        "org.a11y.Status",
        "IsEnabled",
    )[0].value
    require(enabled, "a11y status not enabled")

    def children():
        return a11y.call(REG, ROOT, ACC, "GetChildren")[0]

    if not a11y.call(DBUS, BPATH, DBUS, "NameHasOwner", "s", REG)[0]:
        start(
            "registry",
            args.atspi_launcher.with_name("at-spi2-registryd"),
            extra={"AT_SPI_BUS_ADDRESS": address},
        )
    until(
        "private registry ready",
        lambda: a11y.call(DBUS, BPATH, DBUS, "NameHasOwner", "s", REG)[0],
    )
    require(children() == [], "unexpected registered app before launch")
    receipt(d, "private registry", address=address, enabled=enabled, children_before=[])
    library = Path(d.env["XDG_DATA_HOME"]) / "papertoy/shaders"
    library.mkdir(parents=True)
    for name in ("Cyan", "Magenta"):
        (library / (name + ".glsl")).write_text("void mainImage(out vec4 c,in vec2 p) {c=vec4(1.);}\n")
    launch = args.package / "bin/papertoy-desktop"
    app = start("settings", launch)
    wnd = F["window"](d, app.pid)
    require(wnd["app_id"] == P["APP"], "wrong native window")
    exe = Path(f"/proc/{app.pid}/exe").resolve(strict=True)
    receipt(
        d,
        "exact launcher",
        package=str(args.package),
        wrapper_sha256=hashlib.sha256(launch.read_bytes()).hexdigest(),
        pid=app.pid,
        exe=str(exe),
        exe_sha256=hashlib.sha256(exe.read_bytes()).hexdigest(),
        app_id=wnd["app_id"],
    )
    F["sway"](d, f"[con_id={wnd['id']}]", "resize", "set", "900", "650")
    F["sway"](d, f"[con_id={wnd['id']}]", "move", "position", "center")

    def portal_read(key):
        for line in (d.logs / "portal.log").read_text().splitlines():
            if line.startswith("["):
                sender, op, ns, k, val = json.loads(line)
                if k == key and op == "ReadOne" and sess.pid(sender) == app.pid:
                    return [sender, ns, k, val]

    receipt(
        d,
        "packaged process portal reads",
        reads=[
            until(k, lambda: portal_read(k))
            for k in ("color-scheme", "reduced-motion", "text-scaling-factor")
        ],
    )
    ref = until(
        "packaged process registered on AT-SPI",
        lambda: next((r for r in children() if a11y.pid(r[0]) == app.pid), None),
    )
    obj = "org.a11y.atspi.Event.Object"
    a11y.call(
        DBUS,
        BPATH,
        DBUS,
        "AddMatch",
        "s",
        f"type='signal',interface='{obj}',sender='{ref[0]}'",
    )
    signals = []
    notices = None

    async def lookup_notice(member, path):
        # Submit the call on signal delivery, without waiting for key-up or a
        # settled tree. The native bus can process queries during the key tap.
        reply = await asyncio.wait_for(
            a11y.conn.call(
                Message(
                    destination=ref[0],
                    path=path,
                    interface="org.freedesktop.DBus.Properties",
                    member="Get",
                    signature="ss",
                    body=[ACC, "Name"],
                )
            ),
            4,
        )
        return dict(
            member=member,
            path=path,
            name=reply.body[0].value if reply.message_type == MessageType.METHOD_RETURN else None,
            error=reply.error_name,
        )

    def event(m):
        if (
            m.message_type == MessageType.SIGNAL
            and m.sender == ref[0]
            and m.interface == obj
            and m.member
            in ("Announcement", "StateChanged", "PropertyChange", "TextChanged", "ChildrenChanged")
        ):
            signals.append([m.path, m.member, m.body[:3], str(m.body[3].value)])
            if notices is not None:
                if m.member == "StateChanged" and m.body[:2] == ["focused", 1]:
                    notices.append(loop.create_task(lookup_notice("focus", m.path)))
                elif m.member == "ChildrenChanged" and m.body[0] == "add":
                    notices.append(loop.create_task(lookup_notice("child-add", m.body[3].value[1])))

    a11y.conn.add_message_handler(event)

    def stable_tree():
        try:
            return dump(a11y, ref)
        except RuntimeError as e:
            # A clipped node can be removed mid-walk while Tab scrolls the pane.
            if "org.freedesktop.DBus.Error.UnknownObject" not in str(e):
                raise
            return None

    def tree(label):
        rows = until("stable AT-SPI snapshot", stable_tree)
        (d.logs / (label + ".json")).write_text(json.dumps(rows, indent=2) + "\n")
        return rows

    def selected(rows, name):
        (r,) = [r for r in rows if r["name"] == name and "button" in r["role"]]
        return r["pressed"] or r["checked"] or r["selected"]

    def walk_children():
        # A single stale reference must not hide the rest of its siblings.
        rows = []

        def walk(who, path, parent):
            row = {"parent": parent, "path": path}
            rows.append(row)
            try:
                row["name"] = a11y.call(
                    who, path, "org.freedesktop.DBus.Properties", "Get", "ss", ACC, "Name"
                )[0].value
                kids = a11y.call(who, path, ACC, "GetChildren")[0]
            except RuntimeError as e:
                if "UnknownObject" not in str(e) and "UnknownInterface" not in str(e):
                    raise
                row["error"] = str(e)
                return
            for child in kids:
                walk(child[0], child[1], path)

        walk(ref[0], ref[1], None)
        return rows

    def traverse(label):
        nonlocal notices
        names = [
            "Cyan",
            "Magenta",
            "All Displays",
            "HEADLESS-1",
            "HEADLESS-2",
            "Native",
            "Custom",
            "Display rate",
            "FPS cap",
            "Off",
            "System playback",
            "Enable login restore",
            "Apply wallpaper",
            "Hide settings",
            "Quit Papertoy Desktop",
        ]
        trace = []
        previous = {r["path"] for r in walk_children()}
        for key, order in [("Tab", names), ("Shift+Tab", list(reversed(names[:-1])) + [names[-1]])]:
            for i, name in enumerate(order, 1):
                before = len(signals)
                notices = []
                loop.run_until_complete(asyncio.to_thread(keys.tap, key))
                loop.run_until_complete(asyncio.sleep(0.15))
                requests, notices = notices, None
                lookups = loop.run_until_complete(asyncio.gather(*requests))
                gained = [
                    s[0] for s in signals[before:] if s[1] == "StateChanged" and s[2][:2] == ["focused", 1]
                ]
                require(len(gained) == 1, f"no unambiguous focus signal after {key} {i}: {gained}")
                path = gained[0]
                row: dict = dict(key=key, step=i, expected=name, path=path)
                for attempt in range(2):
                    try:
                        row["name"] = a11y.call(
                            ref[0], path, "org.freedesktop.DBus.Properties", "Get", "ss", ACC, "Name"
                        )[0].value
                        row["box"] = a11y.call(
                            ref[0], path, "org.a11y.atspi.Component", "GetExtents", "u", 1
                        )[0]
                        row["focused"] = bool(a11y.call(ref[0], path, ACC, "GetState")[0][0] & (1 << 12))
                        row["role"] = a11y.call(ref[0], path, ACC, "GetRole")[0]
                        break
                    except RuntimeError as e:
                        if "UnknownObject" not in str(e) and "UnknownInterface" not in str(e):
                            raise
                        row.setdefault("errors", []).append(str(e))
                        if attempt == 0:
                            time.sleep(0.5)
                rows = walk_children()
                current = {r["path"] for r in rows}
                row["notices"] = lookups
                row["retired"] = {}
                for retired in sorted(previous - current):
                    try:
                        row["retired"][retired] = a11y.call(
                            ref[0], retired, "org.freedesktop.DBus.Properties", "Get", "ss", ACC, "Name"
                        )[0].value
                    except RuntimeError as e:
                        if "UnknownObject" not in str(e):
                            raise
                        row["retired"][retired] = None
                previous = current
                (d.logs / f"{label}-{key}-{i:02}.json").write_text(json.dumps(rows) + "\n")
                row["dangling_children"] = [r["path"] for r in rows if "error" in r]
                row["focus_enumerated"] = any(r["path"] == path for r in rows)
                row["passed"] = (
                    row.get("name") == name
                    and row.get("focused")
                    and row.get("role") in (43, 62)
                    and min(row["box"][2:]) > 0
                    and not row.get("errors")
                    and not row["dangling_children"]
                    and row["focus_enumerated"]
                    and [r["name"] for r in lookups if r["member"] == "focus"] == [name]
                    and not any(r["error"] for r in lookups if r["path"] in current)
                    and all(v is None for v in row["retired"].values())
                )
                trace.append(row)
        receipt(d, "keyboard AT-SPI traversal", layout=label, trace=trace)
        return trace

    before = tree("initial-tree")
    if args.regular:
        trace = traverse("regular")
        keys.tap("Return")
        until("regular Quit exits", lambda: app.poll() == 0)
        return [p.pid for p in d.children.values()], [r["expected"] for r in trace if not r["passed"]]
    require(any(r["role"] == "heading" for r in before), "no native heading")
    require(
        selected(before, "Cyan") and not selected(before, "Magenta"),
        "initial shader selection",
    )
    changed = [r for r in before if r["name"] == "Magenta" and "button" in r["role"]][0]
    acted = a11y.call(ref[0], changed["path"], "org.a11y.atspi.Action", "DoAction", "i", 0)[0]
    require(acted, "native action rejected")
    after = until(
        "native action updates selection",
        lambda: (t if selected(t := tree("selected-tree"), "Magenta") and not selected(t, "Cyan") else None),
    )
    receipt(
        d,
        "native AT-SPI",
        owner=ref,
        headings=[r["name"] for r in before if r["role"] == "heading"],
        buttons=[r["name"] for r in before if "button" in r["role"]],
        action="Magenta",
        before=False,
        after=selected(after, "Magenta"),
    )

    def setpref(ns, k, v):
        sess.call(DEST, PPATH, "org.papertoy.Test", "Set", "ssv", ns, k, v)

    def snap(label, dark=None):
        def check():
            rect = F["window"](d, app.pid)["rect"]
            w, h, data, ppm = F["frame"](d, F["TARGET"])
            image = Image.open(io.BytesIO(ppm)).convert("RGB")
            # Sample the pane inside the client, not Sway's wallpaper or decorations.
            scale = next(
                o["scale"]
                for o in json.loads(d.run("swaymsg", "-rt", "get_outputs"))
                if o["name"] == F["TARGET"]
            )
            at = (
                int((rect["x"] + rect["width"] * 0.8) * scale),
                int((rect["y"] + rect["height"] * 0.75) * scale),
            )
            rgb = image.getpixel(at)
            if dark is not None and (max(rgb) < 110 if dark else min(rgb) > 170) is False:
                return None
            image.save(d.logs / (label + ".png"))
            return dict(output=[w, h], window=rect, sample_point=at, sample=rgb, scale=scale)

        evidence = until(label, check)
        ocr = d.run("tesseract", d.logs / (label + ".png"), "stdout", "-l", "eng", "--psm", "11").decode()
        (d.logs / (label + ".txt")).write_text(ocr)
        receipt(d, label, **evidence)
        return ocr

    snap("dark", True)
    setpref(APPEAR, "color-scheme", Variant("u", 2))
    snap("light", False)

    def action(rows, name):
        (target,) = [r for r in rows if r["name"] == name and "button" in r["role"]]
        require(
            a11y.call(ref[0], target["path"], "org.a11y.atspi.Action", "DoAction", "i", 0)[0],
            "action rejected: " + name,
        )

    # Compare native frames across the same disclosure, not equal settled screenshots.
    def disclosure(label):
        action(before, "Native")
        # The Frame rate row reflows when Custom closes. Let it finish its
        # normal transition before comparing the same settled start in all arms.
        time.sleep(1.5)
        rect = F["window"](d, app.pid)
        wr = rect["window_rect"]
        outer = rect["rect"]
        bx, by, bw, _ = next(
            r["window_extents"] for r in before if r["name"] == "Custom" and "button" in r["role"]
        )
        x = outer["x"] + wr["x"] + bx + bw + 8
        y = outer["y"] + wr["y"] + by - 11

        def region():
            ppm = d.run("grim", "-g", f"{x},{y} 135x50", "-t", "ppm", "-")
            return hashlib.sha256(ppm).hexdigest()

        samples = [[-1, region()]]
        t = time.monotonic()
        action(before, "Custom")
        while time.monotonic() - t < 0.65:
            val = region()
            samples.append([round((time.monotonic() - t) * 1000, 1), val])
        (d.logs / (label + ".json")).write_text(json.dumps(samples, indent=2) + "\n")
        time.sleep(0.8)
        end = region()
        return {
            "region": [x, y, 135, 50],
            "frames": len(samples),
            "unique_frames": len({r[1] for r in samples}),
            "start": samples[0][1],
            "end": end,
            "first_final_ms": next(
                (samples[i][0] for i in range(1, len(samples)) if all(s[1] == end for s in samples[i:])), None
            ),
        }

    normal = disclosure("normal-motion-frames")
    setpref(APPEAR, "reduced-motion", Variant("u", 1))
    time.sleep(0.3)
    reduced = disclosure("reduced-motion-frames")
    setpref(APPEAR, "reduced-motion", Variant("u", 0))
    time.sleep(0.3)
    reverted = disclosure("normal-motion-again-frames")
    receipt(d, "disclosure samples", normal=normal, reduced=reduced, normal_again=reverted)
    require(
        normal["start"] == reduced["start"] == reverted["start"]
        and normal["end"] == reduced["end"] == reverted["end"]
        and normal["start"] != normal["end"],
        "disclosure endpoints differ",
    )
    require(
        reduced["unique_frames"] < min(normal["unique_frames"], reverted["unique_frames"]),
        "no measured reduction on disclosure",
    )
    setpref(APPEAR, "reduced-motion", Variant("u", 1))
    time.sleep(0.3)
    fields = tree("custom-tree")
    action(fields, "Apply wallpaper")

    def has_error():
        rows = tree("error-tree")
        return next((r for r in rows if "Enter a render size" in r["name"]), None)

    err = until("validation exposed on AT-SPI", has_error)
    entry = next(r for r in fields if r["role"] == "entry" and r["name"] == "Render width x height")
    receipt(
        d,
        "native validation",
        status=err,
        empty_field=entry,
        announcements=[s for s in signals if s[1] == "Announcement"],
    )
    require(
        a11y.call(ref[0], entry["path"], "org.a11y.atspi.Component", "GrabFocus")[0],
        "no field focus",
    )
    time.sleep(0.2)
    for state in (1, 0):
        keys.send(6, 1, keymod["ints"](int(time.monotonic() * 1000) & 0xFFFFFFFF, 8, state))  # evdev KEY_7
        time.sleep(0.1)
    entry = next(
        r for r in tree("typed-tree") if r["role"] == "entry" and r["name"] == "Render width x height"
    )
    receipt(d, "typed native entry", entry=entry)
    require(entry.get("text") == "7" and entry["focused"], "typed text or AT-SPI focus missing")
    action(fields, "Native")
    time.sleep(0.4)
    snap("light-before-text-scale", False)
    setpref(GNOME, "text-scaling-factor", Variant("d", 2.0))
    time.sleep(0.4)
    snap("light-text-200")
    tree("text-200-tree")
    setpref(GNOME, "text-scaling-factor", Variant("d", 1.0))
    F["sway"](d, "output", F["TARGET"], "scale", "2")
    F["sway"](d, f"[con_id={wnd['id']}]", "fullscreen", "enable")
    until("scale 2 fullscreen", lambda: F["window"](d, app.pid)["rect"]["width"] == 640)
    time.sleep(0.4)
    snap("light-output-200")
    expanded = tree("output-200-tree")

    def height(rows, name):
        return next(r["window_extents"][3] for r in rows if r["name"] == name)

    require(
        height(expanded, "Shader library") == 2 * height(before, "Shader library"),
        "wrong heading scale",
    )
    receipt(
        d,
        "scale comparison",
        normal_heading_height=height(before, "Shader library"),
        portal_text_200_heading_height=height(
            json.loads((d.logs / "text-200-tree.json").read_text()), "Shader library"
        ),
        output_200_heading_height=height(expanded, "Shader library"),
        text_scale_pixels_same=(d.logs / "light-before-text-scale.png").read_bytes()
        == (d.logs / "light-text-200.png").read_bytes(),
    )
    # A text-field interaction occurred before reflow: Rune may preserve
    # focus on Custom instead of resetting it. Start the round trip from a
    # known real control; still require every key, event, and exported path.
    quit_button, = [r for r in expanded if r["name"] == "Quit Papertoy Desktop" and r["role"] == "button"]
    require(a11y.call(ref[0], quit_button["path"], "org.a11y.atspi.Component", "GrabFocus")[0], "cannot anchor traversal")
    until("Quit focused before traversal", lambda: any(r["name"] == "Quit Papertoy Desktop" and r["focused"] for r in dump(a11y, ref)))
    focus = traverse("output-200")
    (d.logs / "native-signals.json").write_text(json.dumps(signals, indent=2) + "\n")
    # Resolve Quit from the current reflowed tree; only change the cold
    # startup preference after it exits (text scaling rebuilds the footer).
    new_rows = walk_children()
    (quit_row,) = [
        r
        for r in new_rows
        if r.get("name") == "Quit Papertoy Desktop" and a11y.call(ref[0], r["path"], ACC, "GetRole")[0] == 43
    ]
    receipt(d, "reflow Quit target", path=quit_row["path"])
    require(
        a11y.call(ref[0], quit_row["path"], "org.a11y.atspi.Action", "DoAction", "i", 0)[0],
        "Quit action rejected",
    )
    until("first process exits", lambda: app.poll() == 0)
    setpref(GNOME, "text-scaling-factor", Variant("d", 2.0))
    first_pid = app.pid
    d.children.pop("settings")
    F["sway"](d, "output", F["TARGET"], "scale", "1")
    app = start("settings-cold-reduced", launch)
    wnd = F["window"](d, app.pid)

    def cold_reads():
        found = {}
        for line in (d.logs / "portal.log").read_text().splitlines():
            if line.startswith("["):
                sender, op, ns, k, val = json.loads(line)
                if (
                    op == "ReadOne"
                    and ((k == "reduced-motion" and val == 1) or (k == "text-scaling-factor" and val == 2.0))
                    and sess.call(DBUS, BPATH, DBUS, "NameHasOwner", "s", sender)[0]
                    and sess.pid(sender) == app.pid
                ):
                    found[k] = [sender, val]
        return found if len(found) == 2 else None

    receipt(
        d,
        "new process preference readback",
        pid=app.pid,
        reads=until("new process reads", cold_reads),
    )
    F["sway"](d, f"[con_id={wnd['id']}]", "resize", "set", "900", "650")
    F["sway"](d, f"[con_id={wnd['id']}]", "move", "position", "center")
    ref = until(
        "second process accessible root",
        lambda: next((r for r in children() if a11y.pid(r[0]) == app.pid), None),
    )
    time.sleep(0.4)
    snap("cold-text-200", False)
    cold = tree("cold-text-200-tree")
    live_height = height(json.loads((d.logs / "text-200-tree.json").read_text()), "Shader library")
    cold_height = height(cold, "Shader library")
    baseline = height(before, "Shader library")
    unresolved = [[r["key"], r["step"]] for r in focus if not r["passed"]]
    findings = []
    if live_height <= baseline or cold_height <= baseline:
        findings.append("desktop text-size preference did not enlarge heading")
    if unresolved:
        findings.append("AT-SPI traversal, signal target, or tree export mismatch")
    receipt(
        d,
        "scoped results",
        baseline_height=baseline,
        live_200_height=live_height,
        cold_200_height=cold_height,
        unresolved_tabs=unresolved,
        findings=findings,
    )
    return [first_pid, *(p.pid for p in d.children.values())], findings


def main():
    if sys.argv[1:] == ["--portal-service"]:
        asyncio.run(serve())
        return
    p = argparse.ArgumentParser(description=__doc__)
    for k in ("package", "atspi-launcher", "vulkan-icd"):
        p.add_argument(
            "--" + k,
            type=lambda v: Path(v).resolve(strict=True),
            required=k != "vulkan-icd",
        )
    p.add_argument("--evidence", type=Path, required=True)
    p.add_argument("--regular", action="store_true", help="traverse the regular window on a fresh launch")
    a = p.parse_args()
    a.with_tray = False
    logs = a.evidence.resolve()
    logs.mkdir(parents=True, exist_ok=False)
    require(ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) == 0, "cannot claim fixture orphans")
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, F["SHARED"]["interrupt"])
    with (
        tempfile.TemporaryDirectory(prefix="a-") as root,
        contextlib.ExitStack() as stack,
    ):
        stack.callback(P["reap"])
        d = F["Desktop"](Path(root), logs, a)
        pids, findings = probe(d, stack, a)
    F["SHARED"]["checkpoint"]()
    require(
        not Path(root).exists() and not any(map(F["live"], pids)),
        "fixture survived cleanup",
    )
    receipt(d, "probe complete", runtime_removed=True, pids=pids, findings=findings)
    if findings:
        raise SystemExit(2)  # product findings, not harness failure


if __name__ == "__main__":
    main()

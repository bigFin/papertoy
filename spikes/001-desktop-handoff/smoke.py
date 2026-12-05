#!/usr/bin/env python3
"""Phase 1 native desktop handoff. See smoke.md. No host desktop or audio required."""

import argparse
import contextlib
import csv
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
from xml.sax.saxutils import escape

SHARED = runpy.run_path(str(Path(__file__).resolve().parents[2] / 'tests/wayland-smoke.py'))
Desktop, until, Failure = (SHARED[k] for k in ('Desktop', 'until', 'Failure'))
TARGET, PEER = 'HEADLESS-1', 'HEADLESS-2'
COLORS = {'Magenta': (255, 0, 255), 'Cyan': (0, 255, 255), 'sentinel': (0, 255, 0)}


def require(condition, message):
    if not condition:
        raise Failure(message)


def receipt(d, event, **info):
    print(event, json.dumps(info), flush=True)
    with (d.logs / 'events.jsonl').open('a') as f:
        print(json.dumps({'event': event, **info}), file=f)


def sway(d, *args):
    rows = json.loads(d.run('swaymsg', '-r', *args))
    require(rows and all(r['success'] for r in rows), f'Sway rejected {args}: {rows}')


def start(d, stack):
    d.env.update(WLR_BACKENDS='headless', WLR_HEADLESS_OUTPUTS='2', WLR_RENDERER='pixman',
                 WLR_LIBINPUT_NO_DEVICES='1', PULSE_SERVER=f'unix:{d.root}/no-pulse',
                 GDK_BACKEND='wayland', OMP_THREAD_LIMIT='1', XDG_SESSION_TYPE='wayland')
    bus = d.root / 'bus.conf'
    bus.write_text('<busconfig><type>session</type><listen>' + escape(d.env['DBUS_SESSION_BUS_ADDRESS'])
                   + '</listen><policy context="default"><allow own="*"/><allow send_destination="*"/>'
                     '<allow receive_sender="*"/></policy></busconfig>')  # no activatable services
    stack.enter_context(d.process('bus', 'dbus-daemon', '--nofork', f'--config-file={bus}'))
    until('private bus', lambda: (d.root / 'bus').is_socket())
    conf = d.root / 'sway.conf'
    bar = ('bar {\n id smoke\n swaybar_command true\n output HEADLESS-1\n position top\n'
           ' height 32\n workspace_buttons no\n binding_mode_indicator no\n tray_padding 3\n}\n') if d.args.with_tray else ''
    # Sway, not PaperToy, draws these decorations. Match the default app
    # theme in captures without changing the host compositor or app chrome.
    chrome = ('client.focused #53605b #283430 #c1c497 #92d2ca #53605b\n'
              'client.focused_inactive #34403c #1e2925 #c1c497 #34403c #34403c\n'
              'client.unfocused #34403c #111c18 #8b9d92 #34403c #34403c\n')
    conf.write_text(bar + chrome + 'xwayland disable\noutput HEADLESS-1 mode 1280x800 pos 0 0\n'
                    'output HEADLESS-2 mode 640x480 pos 1280 0\n'
                    'workspace 1 output HEADLESS-1\nfocus_follows_mouse no\n'
                    'for_window [shell="xdg_shell"] floating enable\nbindsym Mod1+F4 kill\n')
    stack.enter_context(d.process('sway', 'sway', '-c', conf))

    def sockets():
        d.check()
        ipc = [p for p in d.runtime.glob('sway-ipc.*.sock') if p.is_socket()]
        wl = [p for p in d.runtime.glob('wayland-*') if p.is_socket()]
        return (ipc[0], wl[0]) if ipc and wl else None

    ipc, wl = until('private Sway', sockets)
    d.env.update(WAYLAND_DISPLAY=wl.name, SWAYSOCK=str(ipc))
    outputs = json.loads(d.run('swaymsg', '-r', '-t', 'get_outputs'))
    require({o['name'] for o in outputs if o['active']} == {TARGET, PEER}, str(outputs))
    sway(d, 'workspace', '1')
    receipt(d, 'private compositor ready', outputs=[(o['name'], o['rect']) for o in outputs])
    if not getattr(d.args, 'renderer_only', False):
        # Headless Sway has no pointer. Keep a virtual device attached for the full UI run;
        # swaymsg cursor press can succeed without the client ever receiving a wl_pointer.
        d.pointer = stack.enter_context(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM))
        d.pointer.settimeout(4)
        d.pointer.connect(str(wl))
        wire(d, 1, 1, 2)  # wl_display.get_registry(new_id=2)
        manager = b'zwlr_virtual_pointer_manager_v1\0'
        mgr_id = None
        wire(d, 1, 0, 3)  # wl_display.sync(new_callback=3)
        while True:
            obj, word = struct.unpack('=II', d.pointer.recv(8, socket.MSG_WAITALL))
            size, op = word >> 16, word & 65535
            payload = d.pointer.recv(size-8, socket.MSG_WAITALL) if size > 8 else b''
            if obj == 2 and op == 0:
                global_id, n = struct.unpack_from('=II', payload)
                if payload[8:8+n] == manager:
                    mgr_id = global_id
            if obj == 3:
                break
        require(mgr_id is not None, 'compositor lacks virtual pointer protocol')
        interface = struct.unpack('=' + 'I' * ((len(manager)+3)//4), manager.ljust((len(manager)+3)//4*4, b'\0'))
        wire(d, 2, 0, mgr_id, len(manager), *interface, 1, 4)  # wl_registry.bind(manager v1, id=4)
        wire(d, 4, 0, 0, 5)  # create_virtual_pointer(default seat, id=5)
        until('private virtual pointer attached', lambda: any(i['type'] == 'pointer' for i in
              json.loads(d.run('swaymsg', '-r', '-t', 'get_inputs'))))


def wire(d, obj, op, *args):
    words = (obj, ((8 + 4*len(args)) << 16) | op, *args)
    d.pointer.sendall(struct.pack('=' + 'I'*len(words), *words))


def frame(d, output):
    d.output = output
    return d.frame()


def pixels(d, label, output, want=None, corners_only=False):
    """Use the compositor output, not the window preview, child logs, or app-reported state."""
    def sample():
        w, h, data, ppm = frame(d, output)
        points = [(2, 2), (w-3, 2), (2, h-3), (w-3, h-3)]
        if not corners_only:
            points.append((w//2, h//2))
        rgb = [tuple(data[(y*w+x)*3:(y*w+x)*3+3]) for x, y in points]
        if all(color == (want or rgb[0]) for color in rgb):
            (d.logs / f'{label}.ppm').write_bytes(ppm)
            receipt(d, label, output=output, points=points, rgb=rgb)
            return rgb[0]
        (d.logs / f'{label}-last.ppm').write_bytes(ppm)
    return until(f'{label}: {want} on {output}', sample)


def renderer_env(d):
    return {'__EGL_VENDOR_LIBRARY_FILENAMES': str(d.args.egl_vendor)} if d.args.egl_vendor else {}


def shader(d, name):
    path = d.root / f"smoke {name}'s shader.glsl"
    v = ','.join('1.' if c else '0.' for c in COLORS[name])
    path.write_text(f'void mainImage(out vec4 c, in vec2 p) {{ c=vec4({v},1.); }}\n')
    return path


def preflight(d, stack):
    first = pixels(d, 'bare', TARGET)
    peer = pixels(d, 'peer-bare', PEER)
    require(first not in COLORS.values() and peer not in COLORS.values(), 'ambiguous starting color')
    for name in ('Magenta', 'Cyan'):
        source = Path(__file__).resolve().parent / 'shaders' / (name + ' field.glsl')
        receipt(d, 'test shader', path=str(source), sha256=hashlib.sha256(source.read_bytes()).hexdigest())
        with d.process('direct-' + name, d.args.renderer, '--output', TARGET, '--frame-rate', '8',
                       source, extra=renderer_env(d)):
            pixels(d, 'direct-' + name, TARGET, COLORS[name])
            pixels(d, 'direct-' + name + '-peer', PEER, peer)
        pixels(d, 'removed-' + name, TARGET, first)
    sentinel = stack.enter_context(d.process('unowned', d.args.renderer, '--output', PEER, '--frame-rate',
                                             '8', shader(d, 'sentinel'), extra=renderer_env(d)))
    pixels(d, 'unowned-renderer', PEER, COLORS['sentinel'])
    return first, sentinel


def toplevels(d):
    def walk(n):
        if n.get('shell'):
            yield n
        for child in n.get('nodes', []) + n.get('floating_nodes', []):
            yield from walk(child)
    return list(walk(json.loads(d.run('swaymsg', '-r', '-t', 'get_tree'))))


def window(d, owner=None):
    def ready():
        windows = toplevels(d)
        require(len(windows) <= 1, f'duplicate toplevels: {[n["id"] for n in windows]}')
        if windows and windows[0]['visible'] and windows[0]['focused']:
            n = windows[0]
            require(not owner or n['pid'] == owner, f'new controller owns Settings: {n["pid"]} vs {owner}')
            return n
    return until('one focused Settings window', ready)


def click(d, x, y):
    ms = lambda: int(time.monotonic()*1000) & 0xffffffff
    wire(d, 5, 1, ms(), x, y, 1920, 800)  # motion_absolute over both configured outputs
    wire(d, 5, 4)  # frame
    for state in (1, 0):
        wire(d, 5, 2, ms(), 272, state)  # button(BTN_LEFT)
        wire(d, 5, 4)
        time.sleep(.06)


def read_ui(d, label, threshold=False, enlarge=False):
    # OCR rendered controls, not toolkit internals. Store the exact frame used for each action.
    path = d.logs / (label + '.ppm')
    w, h, data, ppm = frame(d, TARGET)
    path.write_bytes(ppm)
    if threshold:
        # Tesseract can give an empty page on light lettering on a dark surface.
        path = path.with_suffix('.pgm')
        mask = data[1::3].translate(bytes(255 if i < 140 else 0 for i in range(256)))
        path.write_bytes(f'P5\n{w} {h}\n255\n'.encode() + mask)
    elif enlarge:
        # Sparse OCR sometimes splits a small control label in two. Sample the
        # same rendered frame at 2x, then map word boxes back to native pixels.
        gray = data[1::3]
        row2 = bytearray(2 * len(gray))
        row2[::2] = row2[1::2] = gray
        mask = b''.join(row2[i:i+2*w] * 2 for i in range(0, len(row2), 2*w))
        path = path.with_suffix('.pgm')
        path.write_bytes(f'P5\n{2*w} {2*h}\n255\n'.encode() + mask)
    tsv = d.run('tesseract', path, 'stdout', '-l', 'eng', '--psm', '11', 'tsv').decode(errors='replace')
    (d.logs / (label + '.tsv')).write_text(tsv)
    lines = {}
    for word in csv.DictReader(tsv.splitlines(), delimiter='\t', quoting=csv.QUOTE_NONE):
        if word['level'] == '5' and word['text'].strip():
            if enlarge:
                for attr in ('left', 'top', 'width', 'height'):
                    word[attr] = str(int(word[attr]) // 2)
            key = tuple(word[k] for k in ('block_num', 'par_num', 'line_num'))
            lines.setdefault(key, []).append(word)
    return list(lines.values())


def push(d, label, text):
    def locate_tab(want):
        # Read the two adjacent tab labels separately from the preview image,
        # which can dominate full-window OCR for a solid-color shader.
        rect = window(d)['rect']
        w, h, rgb, _ = frame(d, TARGET)
        x0, y0 = max(0, rect['x']), max(0, rect['y'])
        x1, y1 = min(w, x0 + 210), min(h, y0 + 82)
        if x1 <= x0 or y1 <= y0:
            return None
        path = d.logs / (label + '-tabs.pgm')
        crop = b''.join(rgb[(y * w + x0) * 3 + 1:(y * w + x1) * 3:3] for y in range(y0, y1))
        mask = crop.translate(bytes(255 if i < 100 else 0 for i in range(256)))
        width = x1 - x0
        image = bytearray()
        for offset in range(0, len(mask), width):
            row = mask[offset:offset + width]
            double = bytearray(2 * width)
            double[::2] = double[1::2] = row
            image.extend(double * 2)
        path.write_bytes(f'P5\n{2*width} {2*(y1-y0)}\n255\n'.encode() + image)
        tsv = d.run('tesseract', path, 'stdout', '-l', 'eng', '--psm', '11', 'tsv').decode()
        rows = list(csv.DictReader(tsv.splitlines(), delimiter='\t', quoting=csv.QUOTE_NONE))
        for row in rows:
            if row['text'].strip('.,:;|[]()').lower() != 'library':
                continue
            for other in rows:
                if other['text'].strip('.,:;|[]()').lower() != 'settings':
                    continue
                if abs(int(row['top']) - int(other['top'])) < 16 and int(row['left']) < int(other['left']):
                    tab = row if want == 'library' else other
                    return (x0 + (2 * int(tab['left']) + int(tab['width'])) // 4,
                            y0 + (2 * int(tab['top']) + int(tab['height'])) // 4)

    def locate():
        want = text.lower().split()
        if want in (['library'], ['settings']) and (tab := locate_tab(want[0])):
            return tab
        for threshold, enlarge in ((False, False), (True, False), (False, True)):
            for line in read_ui(d, label, threshold, enlarge):
                # At 2x sparse OCR occasionally joins adjacent buttons in one
                # line and merges words in a button. Split only across the
                # physical gap, never by finding a substring in status text.
                groups = [[]]
                for word in line:
                    prev = groups[-1][-1] if groups[-1] else None
                    if enlarge and prev and int(word['left']) - int(prev['left']) - int(prev['width']) >= 16:
                        groups.append([])
                    groups[-1].append(word)
                for group in groups:
                    words = [w['text'].strip().strip('.,:;|[]()').lower() for w in group]
                    if words != want and not (enlarge and ''.join(words) == ''.join(want)):
                        continue
                    x1, y1 = int(group[0]['left']), int(group[0]['top'])
                    x2 = int(group[-1]['left']) + int(group[-1]['width'])
                    return ((x1 + x2)//2, y1 + int(group[0]['height'])//2)
    # A reflow can leave the old control visible while its replacement moves
    # into place. Click only a label that stays at the same native coordinate.
    def settled():
        first = locate()
        if first is None:
            return None
        time.sleep(.35)
        return first if locate() == first else None
    x, y = until('rendered button ' + text, settled)
    click(d, x, y)
    receipt(d, label, control=text, click=[x, y])


def live(pid):
    try:
        return Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()[0] != 'Z'
    except (FileNotFoundError, ProcessLookupError):
        return False


def companion(d, stack, bare, sentinel):
    bindir = d.root / "path with space's"
    bindir.mkdir()
    journal = d.logs / 'renderer-argv.jsonl'
    proxy = bindir / 'papertoy'
    # Interpose only at exec to record the child's argv/PID and optionally select its Mesa.
    # Refuse any audio-capable mode before it can start. The real renderer supplies all pixels.
    proxy.write_text(f'#!{sys.executable}\nimport json, os, sys\n'
                     f'with open({str(journal)!r}, "a") as f:\n'
                     ' print(json.dumps({"pid":os.getpid(), "argv":sys.argv[1:]}), file=f)\n'
                     'if any(s == "--demo" or s == "--pipeline" or s.startswith("--audio") for s in sys.argv[1:]): sys.exit(70)\n'
                     f'os.environ.update({renderer_env(d)!r})\n'
                     f'os.execv({str(d.args.renderer)!r}, [{str(d.args.renderer)!r}, *sys.argv[1:]])\n')
    proxy.chmod(0o700)
    (bindir / 'papertoy-desktop').symlink_to(d.args.companion)
    d.env['PATH'] = str(bindir) + os.pathsep + d.env['PATH']
    if d.args.vulkan_icd:
        d.env['VK_DRIVER_FILES'] = str(d.args.vulkan_icd)
    argv = [d.args.companion, '--renderer', proxy, '--output', TARGET]

    def records():
        return [json.loads(s) for s in journal.read_text().splitlines()] if journal.exists() else []

    def one_child(count):
        rows = records()
        require(len(rows) <= count, f'unexpected extra renderer launches: {rows}')
        pids = [r['pid'] for r in rows if live(r['pid'])]
        return pids[0] if len(rows) == count and len(pids) == 1 else None

    def launch(name, args=argv):
        return stack.enter_context(d.process(name, *args, service=False))

    for service in ('org.kde.StatusNotifierWatcher', 'org.freedesktop.StatusNotifierWatcher'):
        reply = d.run('busctl', '--address=' + d.env['DBUS_SESSION_BUS_ADDRESS'], '--auto-start=no',
                      '--json=short', 'call', 'org.freedesktop.DBus', '/org/freedesktop/DBus',
                      'org.freedesktop.DBus', 'NameHasOwner', 's', service)
        require(json.loads(reply)['data'] == [False], f'unexpected tray watcher before launch: {service}')
    # Cold race: neither process waits for readiness before the other starts.
    a, b = launch('launch-a'), launch('launch-b')
    n = window(d)
    def winner():
        dead = [p for p in (a, b) if p.poll() is not None]
        if dead:
            require(len(dead) == 1 and dead[0].returncode == 0, 'expected one successful activation client')
            return b if dead[0] is a else a
    leader = until('one surviving launcher', winner)
    owner = n['pid']
    require(n.get('app_id') == 'io.github.bigFin.PapertoyDesktop', f'unexpected window: {n.get("app_id")}')
    require(not records(), 'first/double launch started a renderer before Apply')
    # Keep wallpaper sampling points outside Settings even if it requests a tiled-sized window.
    sway(d, f'[con_id={n["id"]}]', 'floating', 'enable')
    sway(d, f'[con_id={n["id"]}]', 'resize', 'set', '900', '650')
    sway(d, f'[con_id={n["id"]}]', 'move', 'position', 'center')
    pixels(d, 'idle', TARGET, bare, corners_only=True)
    receipt(d, 'one idle controller', pid=owner, launch_pid=leader.pid, window=n['id'])
    push(d, 'choose-magenta', 'Magenta')
    require(not records(), 'draft selection launched the renderer before Apply')
    push(d, 'apply-magenta', 'Apply wallpaper')
    pixels(d, 'ui-magenta', TARGET, COLORS['Magenta'], corners_only=True)
    old = until('one managed renderer', lambda: one_child(1))
    push(d, 'choose-cyan', 'Cyan')
    pixels(d, 'draft-cyan-not-applied', TARGET, COLORS['Magenta'], corners_only=True)
    require(one_child(1) == old, 'draft selection replaced the renderer before Apply')
    push(d, 'apply-cyan', 'Apply wallpaper')
    pixels(d, 'ui-cyan', TARGET, COLORS['Cyan'], corners_only=True)
    child = until('restart replaced old renderer', lambda: one_child(2))
    require(child != old and not live(old), 'original renderer survived restart')
    for row in records():
        shaders = [s for s in row['argv'] if s.endswith('.glsl')]
        require(len(shaders) == 1 and ' ' in shaders[0] and Path(shaders[0]).is_file(),
                f'expected a single existing shader argument containing a space: {row}')
        args = row['argv']
        require('--output' in args and args[args.index('--output')+1] in (TARGET, 'id='+TARGET),
                f'expected exactly the selected output in argv: {row}')
    pixels(d, 'peer-still-green', PEER, COLORS['sentinel'])
    receipt(d, 'restart observed', old=old, new=child, unowned=sentinel.pid)
    d.run('wtype', '-M', 'alt', '-k', 'F4', '-m', 'alt')
    until('Settings closed', lambda: not toplevels(d))
    pixels(d, 'closed-cyan', TARGET, COLORS['Cyan'])
    require(live(owner) and one_child(2) == child, 'close lost the controller or renderer')
    repeat_a, repeat_b = launch('repeat-a'), launch('repeat-b')
    raised = window(d, owner)
    require(all(c.wait(timeout=5) == 0 for c in (repeat_a, repeat_b)) and one_child(2) == child,
            'duplicate activation failed or replaced the active renderer')
    receipt(d, 'two concurrent same-argv activations raised one window', pid=owner, window=raised['id'], child=child)
    d.run('wtype', '-M', 'alt', '-k', 'F4', '-m', 'alt')
    until('Settings closed before launcher activation', lambda: not toplevels(d))
    # Use the supplied .desktop entry, unchanged, if available. Otherwise report CLI activation only.
    activation = launch('reopen', ['gio', 'launch', d.args.desktop_entry] if d.args.desktop_entry else argv)
    reopened = window(d, owner)
    require(activation.wait(timeout=5) == 0 and one_child(2) == child, 'launcher failed or replaced renderer')
    receipt(d, 'reopened without tray', window=reopened['id'], pid=owner,
            via=str(d.args.desktop_entry or 'CLI argv'))
    push(d, 'quit', d.args.quit_label)
    until('Quit stopped the controller and renderer', lambda: not live(owner) and not live(child))
    pixels(d, 'quit-bare', TARGET, bare)
    pixels(d, 'quit-unowned', PEER, COLORS['sentinel'])
    require(sentinel.poll() is None and not toplevels(d), 'Quit affected unowned renderer or preserved window')
    receipt(d, 'Quit stopped only owned processes', unowned=sentinel.pid)
    # Failed exec is exercised only after the successful controller has fully exited.
    missing = bindir / 'missing renderer'
    failed = launch('missing', [d.args.companion, '--renderer', missing, '--output', TARGET])
    window(d)
    push(d, 'missing-apply', 'Apply wallpaper')
    def visible_error():
        for threshold in (False, True):
            words = ' '.join(w['text'] for line in read_ui(d, 'missing-error', threshold) for w in line)
            if re.search(r'not found|no such file|cannot (?:start|launch|find)|failed to (?:start|launch|spawn)|could not (?:start|launch|find|spawn)', words, re.I):
                return words
    error = until('visible launch failure', visible_error)
    require(len(records()) == 2, 'unexpected fallback renderer launch')
    receipt(d, 'missing renderer diagnosed', text=error)
    push(d, 'missing-quit', d.args.quit_label)
    until('missing renderer controller quit', lambda: not toplevels(d) and failed.poll() == 0)
    pixels(d, 'missing-bare', TARGET, bare)
    require(not any(d.config.glob('autostart/*.desktop')), 'companion installed private autostart entry')
    if d.args.with_tray:
        tray(d, stack, argv)


def tray(d, stack, argv):
    # Swaybar is the real SNI host/watcher. No direct Activate or synthetic DBus item.
    bar = stack.enter_context(d.process('tray-host', 'swaybar', '-b', 'smoke', '-s', d.env['SWAYSOCK']))
    name = 'org.kde.StatusNotifierWatcher'

    def prop():
        out = d.run('busctl', '--address=' + d.env['DBUS_SESSION_BUS_ADDRESS'], '--auto-start=no',
                    '--json=short', 'get-property', name, '/StatusNotifierWatcher', name,
                    'RegisteredStatusNotifierItems', check=False)
        return json.loads(out)['data'] if out.strip() else None

    until('empty private SNI host', lambda: prop() == [])
    _, _, _, empty = frame(d, TARGET)
    (d.logs / 'tray-empty.ppm').write_bytes(empty)
    controller = stack.enter_context(d.process('tray-app', *argv, service=False))
    n = window(d)
    until('one registered StatusNotifierItem', lambda: len(prop() or []) == 1)
    d.run('wtype', '-M', 'alt', '-k', 'F4', '-m', 'alt')
    until('Settings hidden before tray input', lambda: not toplevels(d))

    def icon():
        w, _, data, ppm = frame(d, TARGET)
        baseline = empty.split(b'\n', 3)[3]
        # The private bar has no clock, workspace buttons or other items. Click inside its only icon.
        changed = [(x, y) for y in range(2, 30) for x in range(w-64, w-1)
                   if data[3*(y*w+x):3*(y*w+x)+3] != baseline[3*(y*w+x):3*(y*w+x)+3]]
        if len(changed) >= 12:
            (d.logs / 'tray-icon.ppm').write_bytes(ppm)
            xs, ys = zip(*changed)
            return (min(xs)+max(xs))//2, (min(ys)+max(ys))//2

    point = until('rendered SNI icon on swaybar', icon)
    click(d, *point)
    m = window(d, n['pid'])
    receipt(d, 'real swaybar item reopened Settings', registered=prop(), host=bar.pid,
            controller=n['pid'], window=m['id'], click=point)
    push(d, 'tray-quit', d.args.quit_label)
    until('controller exited and item unregistered', lambda: controller.poll() == 0 and prop() == [])


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--renderer', type=Path, required=True, help='built Zig executable')
    mode = p.add_mutually_exclusive_group(required=True)
    mode.add_argument('--renderer-only', action='store_true', help='preflight only; never a companion pass')
    mode.add_argument('--companion', type=Path, help='built papertoy-desktop executable')
    p.add_argument('--desktop-entry', type=Path, help='reopen using gio launch of this unmodified entry')
    p.add_argument('--egl-vendor', type=Path, help='Mesa EGL JSON for the renderer only')
    p.add_argument('--vulkan-icd', type=Path, help='optional software Vulkan ICD for the companion')
    p.add_argument('--quit-label', default='Quit Papertoy Desktop', help='exact visible label of Settings Quit button')
    p.add_argument('--with-tray', action='store_true', help='also test native swaybar item activation in a fresh app')
    p.add_argument('--evidence', type=Path, help='fresh, nonexistent directory for screenshots/logs')
    args = p.parse_args()
    for k in ('renderer', 'companion', 'egl_vendor', 'desktop_entry', 'vulkan_icd'):
        if getattr(args, k):
            path = getattr(args, k).resolve(strict=True)
            require(path.is_file() and (k not in ('companion', 'renderer') or os.access(path, os.X_OK)), f'invalid {k}: {path}')
            setattr(args, k, path)
    tools = ['sway', 'swaymsg', 'grim', 'dbus-daemon']
    if args.companion:
        tools += ['tesseract', 'wtype', 'busctl'] + (['gio'] if args.desktop_entry else [])
    if args.with_tray:
        require(args.companion, '--with-tray requires --companion')
        tools += ['swaybar', 'true']
    for tool in tools:
        require(shutil.which(tool), f'{tool} not on PATH; see smoke.md')
    if args.evidence:
        logs = args.evidence.resolve()
        logs.mkdir(mode=0o700, parents=True, exist_ok=False)
    else:
        logs = Path(tempfile.mkdtemp(prefix='handoff-evidence-'))
    print(f'Evidence: {logs}', flush=True)
    with tempfile.TemporaryDirectory(prefix='pt-') as tmp:
        d = Desktop(Path(tmp), logs, args)
        receipt(d, 'artifacts', runtime=tmp, commands={t: shutil.which(t) for t in tools},
                inputs={k: {'path': str(v), 'sha256': hashlib.sha256(v.read_bytes()).hexdigest()}
                        for k, v in vars(args).items() if isinstance(v, Path) and k != 'evidence'})
        with contextlib.ExitStack() as stack:
            start(d, stack)
            bare, sentinel = preflight(d, stack)
            if args.companion:
                companion(d, stack, bare, sentinel)
        require(not live(sentinel.pid), 'fixture-owned sentinel survived teardown')
    SHARED['checkpoint']()
    receipt(d, 'PASS: ' + ('native companion' if args.companion else 'renderer preflight ONLY'),
            launcher_entry=bool(args.desktop_entry), swaybar_activation=args.with_tray,
            runtime_removed=not Path(tmp).exists())


if __name__ == '__main__':
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, SHARED['interrupt'])
    try:
        main()
    except (Failure, OSError, ValueError, subprocess.TimeoutExpired) as e:
        SHARED['checkpoint']()
        sys.exit(f'FAIL: {e}')

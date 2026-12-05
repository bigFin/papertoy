#!/usr/bin/env python3
"""Exercise output return, profile recovery and session ownership on private Wayland.

See spikes/001-desktop-handoff/smoke.md for the native tools. Supply the exact
transactional companion and managed renderer builds; no host settings are used.
"""
import argparse
import contextlib
import csv
import ctypes
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import signal
import subprocess as sp
import sys
import tempfile
import time
import tomllib

M = runpy.run_path(str(Path(__file__).with_name('managed-apply.py')))
F, SPIKE = M['F'], M['SPIKE']
until, require, receipt, sway, live = (F[k] for k in ('until', 'require', 'receipt', 'sway', 'live'))
DISPLAY, PEER = F['TARGET'], F['PEER']
RETURNING = 'HEADLESS-3'
COLORS = F['COLORS']


def digest(data):
    return hashlib.sha256(data).hexdigest()


def status(d, label, phrase):
    def text():
        for mask in (False, True):
            s = ' '.join(word['text'] for line in F['read_ui'](d, label, mask) for word in line)
            if phrase.casefold() in s.casefold():
                return s
    receipt(d, label, text=until('visible: ' + phrase, text))


def no_writes(path, stack):
    # Observe writes/attribute changes/moves/create/delete, including temporary
    # staging files. An unchanged checksum alone would miss a rewrite or rename.
    libc = ctypes.CDLL(None, use_errno=True)
    fd = libc.inotify_init1(os.O_NONBLOCK | os.O_CLOEXEC)
    require(fd >= 0, f'inotify_init1 errno={ctypes.get_errno()}')
    stack.callback(os.close, fd)
    mask = 0x002 | 0x004 | 0x008 | 0x040 | 0x080 | 0x100 | 0x200 | 0x400 | 0x800
    require(libc.inotify_add_watch(fd, os.fsencode(path), mask) >= 0, 'cannot watch private profile dir')

    def check():
        try:
            events = os.read(fd, 65536)
        except BlockingIOError:
            return
        raise F['Failure'](f'unexpected profile directory mutation: {events!r}')
    return check


def press_hide(d):
    # The ghost button's antialiased strokes disappear at the shared OCR
    # helper's 140 threshold. Use the same frame geometry with a lower cutoff.
    def locate():
        w, h, data, ppm = F['frame'](d, DISPLAY)
        (d.logs / 'hide.ppm').write_bytes(ppm)
        path = d.logs / 'hide.pgm'
        gray = data[1::3].translate(bytes(255 if i < 90 else 0 for i in range(256)))
        path.write_bytes(f'P5\n{w} {h}\n255\n'.encode() + gray)
        tsv = d.run('tesseract', path, 'stdout', '-l', 'eng', '--psm', '11', 'tsv').decode()
        (d.logs / 'hide.tsv').write_text(tsv)
        lines = {}
        for word in csv.DictReader(tsv.splitlines(), delimiter='\t', quoting=csv.QUOTE_NONE):
            if word['level'] == '5':
                lines.setdefault(tuple(word[k] for k in ('block_num','par_num','line_num')), []).append(word)
        for words in lines.values():
            if [w['text'].lower() for w in words] == ['hide','settings']:
                a, b = words
                return (int(a['left'])+int(b['left'])+int(b['width']))//2, int(a['top'])+int(a['height'])//2
    point = until('rendered Hide settings', locate)
    F['click'](d, *point)
    receipt(d, 'hide', control='Hide settings', click=point)


class Session:
    def __init__(self, d, stack):
        self.d, self.stack = d, stack
        self.dir = d.config / 'papertoy'
        self.dir.mkdir(mode=0o700)
        self.profile = self.dir / 'launcher.toml'
        self.library = Path(d.env['XDG_DATA_HOME']) / 'papertoy/shaders'
        self.library.mkdir(parents=True)
        self.source = self.library / 'Magenta.glsl'
        self.original = (SPIKE / 'shaders/Magenta field.glsl').read_bytes() + b'// preserve CRLF and spaces  \r\n'
        self.cyan = (SPIKE / 'shaders/Cyan field.glsl').read_bytes()
        self.source.write_bytes(self.original)
        self.journal = d.logs / 'children.jsonl'
        bindir = d.root / 'private-bin'
        bindir.mkdir()
        self.proxy = bindir / 'papertoy'
        self.proxy.write_text(f'''#!{sys.executable}
import os, sys, hashlib, json
from pathlib import Path
args=sys.argv[1:]
if any(a.startswith('--audio') or a in ('--demo','--pipeline') for a in args): sys.exit(70)
source, = [Path(a) for a in args if a.endswith('.glsl')]
with open({str(self.journal)!r}, 'a') as f:
    print(json.dumps(dict(pid=os.getpid(), parent=os.getppid(), args=args, managed=os.getenv('PAPERTOY_MANAGED'), source=hashlib.sha256(source.read_bytes()).hexdigest())), file=f)
os.environ.update({F['renderer_env'](d)!r})
os.execv({str(d.args.renderer)!r}, [{str(d.args.renderer)!r}, *args])
''')
        self.proxy.chmod(0o700)
        # Existing spike entry uses Exec=papertoy-desktop. Resolve it privately
        # to precisely the same binary as the controller (not an installed app).
        (bindir / 'papertoy-desktop').symlink_to(d.args.companion)
        d.env['PATH'] = str(bindir) + os.pathsep + d.env['PATH']
        if d.args.vulkan_icd:
            d.env['VK_DRIVER_FILES'] = str(d.args.vulkan_icd)

    def rows(self):
        return [json.loads(line) for line in self.journal.read_text().splitlines()] if self.journal.exists() else []

    def window(self, owner):
        n = F['window'](self.d, owner)
        require(n['app_id'] == 'io.github.bigFin.PapertoyDesktop', f'wrong app: {n["app_id"]}')
        for cmd in ('resize set 900 650', 'move position center'):
            sway(self.d, f'[con_id={n["id"]}]', *cmd.split())
        return n

    def launch(self, label, target):
        p = self.stack.enter_context(self.d.process(label, self.d.args.companion, '--output', target,
                                                   '--renderer', self.proxy, service=False))
        self.window(p.pid)
        return p

    def press(self, label, text):
        F['push'](self.d, label, text)

    def quit(self, label, app):
        self.press(label, 'Quit Papertoy Desktop')
        until('Settings and owned child exit', lambda: app.poll() == 0 and not F['toplevels'](self.d)
              and all(not live(row['pid']) for row in self.rows()))

    def verify_profile(self, target, source):
        def saved():
            if self.profile.exists():
                raw = self.profile.read_bytes()
                want = {'version': 1, 'revision': 1, 'last_confirmed': {'selected_output': target,
                        'shader_path': str(self.source), 'shader_source': source.decode()}}
                require(tomllib.loads(raw.decode()) == want, 'profile differs from exact confirmed request')
                return raw
        raw = until('confirmed profile revision 1', saved)
        (self.d.logs / 'confirmed.toml').write_bytes(raw)
        receipt(self.d, 'confirmed exact bytes', target=target, revision=1, profile=digest(raw), source=digest(source))
        return raw

    def verify_exec(self, row, app, target, source):
        args = row['args']
        require(row['parent'] == app.pid and row['managed'] == '1' and row['source'] == digest(source)
                and args.count('--output') == 1 and args[args.index('--output') + 1] == target,
                f'wrong child/source/target: {row}')


def output_return(s):
    d = s.d
    def outputs():
        return {o['name']: o['rect'] for o in json.loads(d.run('swaymsg', '-rt', 'get_outputs')) if o['active']}
    sway(d, 'create_output')
    # Place the third display in the gap below the peer. Keep the fixture
    # pointer's original 1920x800 logical extent both before and after return.
    def configure():
        sway(d, 'output', RETURNING, 'mode', '320x240', 'pos', '1280', '480', 'enable')
        until('exact third output enabled and positioned', lambda: outputs().get(RETURNING) ==
              {'x': 1280, 'y': 480, 'width': 320, 'height': 240})
    configure()
    bare = {out: F['pixels'](d, 'bare-' + out, out) for out in (DISPLAY, PEER, RETURNING)}
    require(not set(bare.values()).intersection(COLORS.values()), 'ambiguous initial colors')
    sway(d, 'output', RETURNING, 'disable')
    until('named output absent', lambda: set(outputs()) == {DISPLAY, PEER})
    receipt(d, 'target disabled', absent=RETURNING, present=outputs())
    check = no_writes(s.dir, s.stack)
    app = s.launch('controller', RETURNING)
    s.press('draft', 'Magenta')
    s.press('apply', 'Apply wallpaper')
    status(d, 'wait', 'Waiting for display')
    first, = s.rows()
    s.verify_exec(first, app, RETURNING, s.original)
    require(not live(first['pid']), 'absent renderer stayed alive')
    F['pixels'](d, 'no-fallback-main', DISPLAY, bare[DISPLAY], corners_only=True)
    F['pixels'](d, 'no-fallback-peer', PEER, bare[PEER])
    s.source.write_bytes(s.cyan)  # A reread would produce different pixels and bytes.
    configure()
    F['pixels'](d, 'returned-before-retry', RETURNING, bare[RETURNING])
    require(not s.profile.exists() and len(s.rows()) == 1, 'premature confirmation/renderer')
    check()
    receipt(d, 'no writes or fallback before Retry', present=outputs(), changed_origin=digest(s.cyan))
    s.press('retry', 'Retry')
    F['pixels'](d, 'returned-magenta', RETURNING, COLORS['Magenta'])
    s.verify_profile(RETURNING, s.original)
    _, new = s.rows()
    s.verify_exec(new, app, RETURNING, s.original)
    require(live(new['pid']) and s.source.read_bytes() == s.cyan, 'missing retry renderer or overwritten origin')
    F['pixels'](d, 'still-bare-main', DISPLAY, bare[DISPLAY], corners_only=True)
    F['pixels'](d, 'still-bare-peer', PEER, bare[PEER])
    s.quit('quit', app)
    F['pixels'](d, 'released-returned-output', RETURNING, bare[RETURNING])


def recovery(s, case):
    d = s.d
    poison = {'corrupt': b'version = [broken\n# keep me  \r\n',
              'newer': b'version = 77\n[future]\nopaque = "keep me"  \r\n'}[case]
    s.profile.write_bytes(poison)
    (d.logs / 'before.toml').write_bytes(poison)
    check = no_writes(s.dir, s.stack)
    bare = F['pixels'](d, 'bare', DISPLAY)
    app = s.launch('controller', DISPLAY)
    status(d, 'recovery-required', 'Recovery needed')
    s.press('choose', 'Magenta')
    s.press('blocked-apply', 'Apply wallpaper')
    status(d, 'apply-refused', 'needs recovery')
    s.press('unrepaired-retry', 'Retry')
    status(d, 'still-refused', 'Recovery needed')
    F['pixels'](d, 'untouched-output', DISPLAY, bare, corners_only=True)
    check()
    raw = s.profile.read_bytes()
    (d.logs / 'after-attempt.toml').write_bytes(raw)
    require(raw == poison and not s.rows(), 'unreadable profile rewritten or renderer launched')
    backup = s.profile.with_suffix('.backup')
    s.profile.rename(backup)  # Deliberate operator action, never a production reset.
    s.press('retry-after-backup', 'Retry')
    status(d, 'recovered-idle', 'Choose a shader')
    require(not s.profile.exists() and not s.rows(), 'empty recovery itself wrote or launched')
    s.press('recovered-apply', 'Apply wallpaper')
    F['pixels'](d, 'recovered-magenta', DISPLAY, COLORS['Magenta'], corners_only=True)
    s.verify_profile(DISPLAY, s.original)
    child, = s.rows()
    s.verify_exec(child, app, DISPLAY, s.original)
    require(backup.read_bytes() == poison and live(child['pid']), 'backup changed or no recovered child')
    receipt(d, 'explicit recovery', case=case, before=digest(poison), after_attempt=digest(raw), backup=digest(backup.read_bytes()))
    s.quit('quit', app)


def tray(s):
    d = s.d
    bare = F['pixels'](d, 'bare', DISPLAY)
    sentinel = s.stack.enter_context(d.process('manual', d.args.renderer, '--output', PEER, '--frame-rate', '8',
                              F['shader'](d, 'sentinel'), extra=F['renderer_env'](d)))
    def sentinel_ok(label):
        require(sentinel.poll() is None, 'manual renderer exited')
        F['pixels'](d, label, PEER, COLORS['sentinel'])
    sentinel_ok('manual-before')
    app = s.launch('controller-no-tray', DISPLAY)
    s.press('choose', 'Magenta')
    s.press('apply', 'Apply wallpaper')
    F['pixels'](d, 'owned-before-hide', DISPLAY, COLORS['Magenta'], corners_only=True)
    saved = s.verify_profile(DISPLAY, s.original)
    row, = s.rows()
    s.verify_exec(row, app, DISPLAY, s.original)
    failures = []
    def retained(label, app, child, count):
        # A newly mapped window can be visible before its asynchronous worker
        # finishes Restore. Check for replacement across a settled interval.
        end = time.monotonic() + 1.25
        while time.monotonic() < end:
            d.check()
            time.sleep(.05)
        rows = s.rows()
        unchanged = (app.poll() is None and live(child) and len(rows) == count and saved == s.profile.read_bytes())
        receipt(d, label, unchanged=unchanged, controller=app.pid, expected_child=child, history=rows,
                live_children=[r['pid'] for r in rows if live(r['pid'])], same_profile=saved == s.profile.read_bytes())
        if not unchanged:
            failures.append(label)  # Still exercise the independent Quit and Swaybar checks.
    press_hide(d)
    until('Settings hidden', lambda: not F['toplevels'](d))
    F['pixels'](d, 'hidden-wallpaper', DISPLAY, COLORS['Magenta'])
    retained('Hide retained session', app, row['pid'], 1)
    entry = d.args.desktop_entry
    name = 'org.kde.StatusNotifierWatcher'
    bus = ('busctl', '--address='+d.env['DBUS_SESSION_BUS_ADDRESS'], '--auto-start=no', '--json=short')
    for svc in (name, 'org.freedesktop.StatusNotifierWatcher'):
        require(json.loads(d.run(*bus, 'call', 'org.freedesktop.DBus', '/org/freedesktop/DBus',
                'org.freedesktop.DBus', 'NameHasOwner', 's', svc))['data'] == [False], 'unexpected tray host')
    d.run('gio', 'launch', entry)
    raised = s.window(app.pid)
    retained('desktop-entry activation retained session', app, row['pid'], 1)
    receipt(d, 'unchanged desktop entry raised original window without tray', entry=str(entry),
            pid=app.pid, window=raised['id'])
    s.quit('no-tray-quit', app)
    sentinel_ok('manual-after-settings-quit')
    F['pixels'](d, 'after-quit-bare', DISPLAY, bare)

    # Start an actual SNI host before launching the next controller. Disable
    # workspace, clock and status text so the header's only change is the icon.
    bar = s.stack.enter_context(d.process('swaybar', 'swaybar', '-b', 'smoke', '-s', d.env['SWAYSOCK'],
                                           extra={'WAYLAND_DEBUG': 'client'}))
    def items():
        out = d.run(*bus, 'get-property', name, '/StatusNotifierWatcher', name, 'RegisteredStatusNotifierItems', check=False)
        return json.loads(out)['data'] if out.strip() else None
    until('empty private SNI watcher', lambda: items() == [])
    until('empty swaybar submitted a real buffer', lambda: re.search(rb'wl_surface[@#]\d+\.attach\(wl_buffer',
                                                                     (d.logs / 'swaybar.log').read_bytes()))
    _, _, baseline, ppm = F['frame'](d, DISPLAY)
    (d.logs / 'tray-empty.ppm').write_bytes(ppm)
    count = len(s.rows()) + 1
    restored = s.launch('controller-with-tray', DISPLAY)
    registered = until('one registered item', lambda: a if len(a := items() or []) == 1 else None)
    row = until('restored managed child', lambda: rows[-1] if len(rows := s.rows()) == count else None)
    s.verify_exec(row, restored, DISPLAY, s.original)
    d.run('wtype', '-M', 'alt', '-k', 'F4', '-m', 'alt')
    until('WM close hides Settings', lambda: not F['toplevels'](d))
    retained('WM close retained session', restored, row['pid'], count)
    def icon():
        w, h, data, ppm = F['frame'](d, DISPLAY)
        pts = [(x, y) for y in range(2, 30) for x in range(w-64, w-1)
               if data[3*(w*y+x):3*(w*y+x)+3] != baseline[3*(w*y+x):3*(w*y+x)+3]]
        if len(pts) >= 12 and all(tuple(data[3*(w*y+x):3*(w*y+x)+3]) == COLORS['Magenta']
                                  for x, y in ((2, 42), (w-3, 42), (w//2, h//2), (w-3, h-3))):
            (d.logs / 'tray-hidden-wallpaper-and-item.ppm').write_bytes(ppm)
            xs, ys = zip(*pts)
            return (min(xs)+max(xs))//2, (min(ys)+max(ys))//2
    x, y = until('one tray icon above restored wallpaper', icon)
    F['click'](d, x, y)
    raised = s.window(restored.pid)
    retained('swaybar activation retained session', restored, row['pid'], count)
    sentinel_ok('manual-after-tray-activation')
    receipt(d, 'swaybar activation after WM close', host=bar.pid, item=registered, click=[x,y],
            controller=restored.pid, window=raised['id'], manual=sentinel.pid)
    d.run('wtype', '-M', 'alt', '-k', 'F4', '-m', 'alt')
    until('Settings hidden before menu Quit', lambda: not F['toplevels'](d))
    # Swaybar tests native primary activation above. As a separate protocol
    # check, drive the real exported DBusMenu Quit action while Settings is
    # closed; do not call this a physical right-click menu interaction.
    svc, _, obj = registered[0].partition('/')
    path = json.loads(d.run(*bus, 'get-property', svc, '/'+obj, 'org.kde.StatusNotifierItem', 'Menu'))['data']
    interface = 'com.canonical.dbusmenu'
    layout = json.loads(d.run(*bus, 'call', svc, path, interface, 'GetLayout', 'iias', '0', '1', '1', 'label'))
    (d.logs / 'tray-menu.json').write_text(json.dumps(layout, indent=2))
    actions = [c['data'] for c in layout['data'][1][2]]
    quit_id, = [i for i, props, _ in actions if props.get('label', {}).get('data') == 'Quit Papertoy Desktop']
    d.run(*bus, '--expect-reply=no', 'call', svc, path, interface, 'Event', 'isvu', str(quit_id), 'clicked', 'i', '0', '0')
    until('exported tray Quit stopped controller and owned children', lambda: restored.poll() == 0
          and all(not live(r['pid']) for r in s.rows()) and not F['toplevels'](d))
    receipt(d, 'hidden tray menu Quit via DBusMenu', service=svc, path=path, id=quit_id)
    until('item unregistered', lambda: items() == [])
    sentinel_ok('manual-after-tray-session-quit')
    require(s.profile.read_bytes() == saved, 'activation/quit rewrote profile bytes')
    receipt(d, 'Quit stopped owned children only', stopped=[r['pid'] for r in s.rows()], manual_alive=sentinel.pid)
    return failures


CASES = {'output': output_return, 'corrupt': lambda s: recovery(s, 'corrupt'),
         'newer': lambda s: recovery(s, 'newer'), 'tray': tray}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    def path(s):
        return Path(s).resolve(strict=True)
    for key in ('renderer', 'companion', 'egl-vendor', 'vulkan-icd'):
        p.add_argument('--'+key, type=path, required=key in ('renderer','companion'))
    p.add_argument('--desktop-entry', type=path, default=SPIKE / 'io.github.bigFin.PapertoyDesktop.desktop')
    p.add_argument('--case', choices=[*CASES, 'all'], default='all')
    p.add_argument('--evidence', type=Path, required=True)
    args = p.parse_args()
    logs = args.evidence.resolve()
    logs.mkdir(mode=0o700, parents=True, exist_ok=False)
    for case, run in CASES.items():
        if args.case not in ('all', case):
            continue
        args.with_tray = case == 'tray'
        dest = logs / case
        dest.mkdir()
        with tempfile.TemporaryDirectory(prefix='pt-') as tmp:
            d = F['Desktop'](Path(tmp), dest, args)
            tools = 'sway swaymsg dbus-daemon grim tesseract'.split() + ('swaybar busctl wtype gio'.split() if args.with_tray else [])
            for cmd in tools:
                require(shutil.which(cmd), f'{cmd} missing from PATH')
            files = {k: v for k, v in vars(args).items() if isinstance(v, Path) and k != 'evidence'}
            wrapped = args.renderer.with_name('.' + args.renderer.name + '-wrapped')
            if wrapped.is_file():
                files['renderer_unwrapped'] = wrapped
            receipt(d, 'inputs', runtime=tmp, tools={t: shutil.which(t) for t in tools},
                    inputs={k: {'path': str(v), 'sha256': digest(v.read_bytes())} for k, v in files.items()})
            with contextlib.ExitStack() as stack:
                F['start'](d, stack)
                s = Session(d, stack)
                failures = run(s)
                pids = [p.pid for p in d.children.values()] + [r['pid'] for r in s.rows()]
        F['SHARED']['checkpoint']()
        require(not any(map(live, pids)) and not Path(tmp).exists(), 'fixture survived cleanup')
        receipt(d, 'FAIL' if failures else 'PASS', case=case, runtime_removed=True, stopped=pids, failures=failures or [])
        require(not failures, f'{case}: {failures}; see {dest}/events.jsonl')


if __name__ == '__main__':
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, F['SHARED']['interrupt'])
    try:
        main()
    except (F['Failure'], OSError, ValueError, sp.SubprocessError) as e:
        F['SHARED']['checkpoint']()
        sys.exit(f'FAIL: {e}')

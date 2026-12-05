#!/usr/bin/env python3
"""Install a built desktop output in a fresh Nix profile; start by desktop ID on private Sway.

Example: python3 tests/desktop-package.py --package "$(nix build --no-link --print-out-paths .#desktop)" \
  --renderer "$(nix build --no-link --print-out-paths .#audio)/bin/papertoy" --evidence NEW_DIR
Use the native tools in desktop/companion/README.md plus gtk-launch. Optionally pass
--egl-vendor and --vulkan-icd for software rendering, and --with-tray for Swaybar.
"""
import argparse
import contextlib
import ctypes
import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import signal
import subprocess as sp
import tempfile
import time
import tomllib

S = runpy.run_path(str(Path(__file__).with_name('desktop-session.py')))
A = runpy.run_path(str(Path(__file__).with_name('audio-privacy.py')))
F = S['F']
until, require, receipt, live = (F[k] for k in ('until', 'require', 'receipt', 'live'))
APP = 'io.github.bigFin.PapertoyDesktop'


def direct(pid):
    return {int(n) for t in Path(f'/proc/{pid}/task').glob('*/children')
            for n in t.read_text().split()}


def descendants(pid):
    children = direct(pid)
    return children.union(*(descendants(c) for c in children))


def reap():
    # gtk-launch detaches its client. As Linux subreaper, own orphans from THIS
    # fixture only, including a failed startup before a compositor reports a PID.
    for sig in (signal.SIGTERM, signal.SIGKILL):
        for pid in descendants(os.getpid()):
            with contextlib.suppress(ProcessLookupError):
                os.kill(pid, sig)
        for _ in range(20):
            try:
                while os.waitpid(-1, os.WNOHANG)[0]:
                    pass
            except ChildProcessError:
                return
            time.sleep(.05)
    require(not descendants(os.getpid()), 'orphaned fixture descendants')


def test(d, stack, profile):
    a = d.args
    entry = Path('share/applications') / (APP + '.desktop')
    cli = Path('bin/papertoy-desktop')
    validator = Path('libexec/validate-glsl')
    icon = Path('share/icons/hicolor/scalable/apps') / (APP + '.svg')
    symbolic_name = APP + '-symbolic'
    symbolic = icon.with_name(symbolic_name + '.svg')
    root = Path(__file__).resolve().parents[1]
    notices = Path('share/licenses/papertoy-desktop')
    expected_notices = {notices / p.name: p for p in (root / 'desktop/companion/notices').iterdir()}
    expected_notices[notices / 'PaperToy-GPL-3.0.txt'] = root / 'LICENSE'
    installed = (entry, cli, validator, icon, symbolic, *expected_notices)
    nix = shutil.which('nix')
    def profile_cmd(*words):
        cmd = [nix, 'profile', words[0], '--offline', '--profile', str(profile), *map(str, words[1:])]
        return sp.run(cmd, check=True, text=True, capture_output=True, timeout=45).stdout
    profile_cmd('add', a.package)
    require(all((profile / path).resolve() == (a.package / path) for path in installed),
            'profile did not install the candidate files')
    require(all((profile / path).read_bytes() == source.read_bytes()
                for path, source in expected_notices.items()), 'packaged notices differ from their sources')
    require(os.access(profile / validator, os.X_OK), 'packaged shader validator is not executable')
    require(f'Icon={APP}' in (profile / entry).read_text().splitlines()
            and (profile / icon).read_bytes() == (root / 'desktop/companion/src/art/papertoy.svg').read_bytes(),
            'app menu entry does not reference the branded icon')
    require((profile / symbolic).read_bytes() == b''.join(
                line for line in (profile / icon).read_bytes().splitlines(keepends=True)
                if b'id="launcher-background"' not in line),
            'symbolic tray icon does not match the launcher dots')
    files = sorted(p.relative_to(a.package) for p in a.package.rglob('*') if not p.is_dir())
    require(files == sorted(installed), f'unexpected package files, autostart or services: {files}')
    def manifest():
        return json.loads(profile_cmd('list', '--json'))
    receipt(d, 'temp profile installed', manifest=manifest(), files=list(map(str, files)),
            package=str(a.package), renderer=str(a.renderer), entry=(profile / entry).read_text())
    d.env['XDG_DATA_DIRS'] = str(profile / 'share')
    F['start'](d, stack)
    conf = d.config / 'pipewire/pipewire.conf.d/99-synthetic.conf'
    conf.parent.mkdir(parents=True)
    conf.write_text('context.spa-libs = { audiotestsrc = audiotestsrc/libspa-audiotestsrc }')
    receipt(d, 'private audio graph', devices=A['private_audio'](d, stack))
    bus = ['busctl', '--address='+d.env['DBUS_SESSION_BUS_ADDRESS'], '--json=short', '--auto-start=no']
    watcher = 'org.kde.StatusNotifierWatcher'
    def items():
        out = d.run(*bus, 'get-property', watcher, '/StatusNotifierWatcher', watcher,
                    'RegisteredStatusNotifierItems', check=False)
        return json.loads(out)['data'] if out.strip() else None
    for name in (watcher, 'org.freedesktop.StatusNotifierWatcher'):
        require(json.loads(d.run(*bus, 'call', 'org.freedesktop.DBus', '/org/freedesktop/DBus',
                'org.freedesktop.DBus', 'NameHasOwner', 's', name))['data'] == [False], 'unexpected watcher')
    if a.with_tray:
        if a.quickshell:
            qml = d.root / 'tray.qml'
            qml.write_text('''import QtQuick
import Quickshell
import Quickshell.Services.SystemTray
PanelWindow {
    screen: Quickshell.screens.find(screen => screen.name === "HEADLESS-1")
    anchors { top: true; left: true }
    implicitWidth: 64
    implicitHeight: 40
    exclusiveZone: 0
    color: "#314159"
    Image {
        anchors.centerIn: parent
        width: 24
        height: 24
        source: SystemTray.items.values[0]?.icon ?? ""
    }
}
''')
            stack.enter_context(d.process('quickshell', a.quickshell, '-p', qml, extra={
                'QT_QPA_PLATFORM': 'wayland', 'QT_QUICK_BACKEND': 'software',
                'XDG_DATA_DIRS': str(d.root / 'empty-themes'),
            }))
        else:
            stack.enter_context(d.process('swaybar', 'swaybar', '-b', 'smoke', '-s', d.env['SWAYSOCK']))
        until('empty private tray', lambda: items() == [])
    lib = Path(d.env['XDG_DATA_HOME']) / 'papertoy/shaders'
    lib.mkdir(parents=True)
    cyan = (S['SPIKE'] / 'shaders/Cyan field.glsl').read_bytes()
    (lib / 'Cyan.glsl').write_bytes(cyan)
    shader = lib / 'Magenta.glsl'
    shader.write_bytes((S['SPIKE'] / 'shaders/Magenta field.glsl').read_bytes())
    saved = d.config / 'papertoy/launcher.toml'
    require(not saved.exists(), 'fixture is not fresh')
    empty = d.root / 'empty-bin'
    empty.mkdir()
    extra = {'PATH': str(empty), **F['renderer_env'](d)}
    if a.vulkan_icd:
        extra['VK_DRIVER_FILES'] = str(a.vulkan_icd)
    def launch(label):
        launched = stack.enter_context(d.process(label, shutil.which('gtk-launch'), APP, extra=extra, service=False))
        require(launched.wait(timeout=8) == 0, 'gtk-launch failed')
        # Keep the dispatch process context open through Quit: its cleanup
        # kills its group, which can also contain the detached Settings app.
        try:
            n = F['window'](d)
        except F['Failure']:
            (d.logs / (label + '-tree.json')).write_bytes(d.run('swaymsg', '-r', '-t', 'get_tree'))
            raise
        pid = n['pid']
        require(n['app_id'] == APP and pid in descendants(os.getpid()), 'wrong window/controller')
        args = (Path(f'/proc/{pid}/cmdline').read_bytes().rstrip(b'\0').split(b'\0'))
        env = Path(f'/proc/{pid}/environ').read_bytes().split(b'\0')
        require(args[1:] == [b'--validator', os.fsencode(a.package / validator),
                             b'--renderer', os.fsencode(a.renderer)] and b'PATH='+os.fsencode(empty) in env,
                f'not the installed controller/empty PATH: {args}')
        F['sway'](d, f'[con_id={n["id"]}]', 'resize', 'set', '900', '650')
        F['sway'](d, f'[con_id={n["id"]}]', 'move', 'position', 'center')
        receipt(d, label, controller=pid, executable=os.readlink(f'/proc/{pid}/exe'),
                argv=list(map(os.fsdecode, args)), path=str(empty), app_id=APP)
        return pid
    exe = a.renderer.with_name('.papertoy-wrapped')
    def wallpaper_children(owner):
        return [p for p in direct(owner) if Path(f'/proc/{p}/exe').resolve() == exe]
    def renderer(owner, mode):
        def sample():
            matches = wallpaper_children(owner)
            require(len(matches) <= 1, 'duplicate renderers')
            if matches:
                p, = matches
                args = list(map(os.fsdecode, Path(f'/proc/{p}/cmdline').read_bytes().rstrip(b'\0').split(b'\0')))
                require(args[1:-1] == [mode, '--output', F['PEER']], f'wrong renderer args: {args}')
                recorder = None
                if mode == '--audio-reactive':
                    graph = {n['id']: n for n in json.loads(d.run('pw-dump'))}
                    stream, = [n['info']['props'] for n in graph.values()
                               if n.get('info', {}).get('props', {}).get('media.class') == 'Stream/Input/Audio']
                    recorder = int(graph[int(stream['client.id'])]['info']['props']['pipewire.sec.pid'])
                    require(recorder in direct(p), 'record node was not opened by the packaged renderer')
                receipt(d, 'owned renderer', controller=owner, pid=p, executable=str(exe), argv=args,
                        recorder=recorder, recorder_exe=os.readlink(f'/proc/{recorder}/exe') if recorder else None)
                return p
        return until('packaged renderer', sample)
    def quit(owner, child):
        F['push'](d, 'quit-'+str(owner), 'Quit Papertoy Desktop')
        until('controller and child stopped', lambda: not live(owner) and not live(child) and not F['toplevels'](d))
    def confirm(rev, playback):
        def sample():
            if saved.is_file():
                raw = saved.read_bytes()
                data = tomllib.loads(raw.decode())
                if data['revision'] == rev:
                    want = dict(shader_path=str(shader), shader_source=shader.read_text(), selected_output=F['PEER'])
                    if playback:
                        want['audio'] = 'system-playback'
                    require(data == dict(version=1, revision=rev, last_confirmed=want), f'wrong profile: {data}')
                    (d.logs / f'profile-{rev}.toml').write_bytes(raw)
                    return raw
        return until(f'confirmed revision {rev}', sample)
    pids = []
    with A['watch'](d, 'fresh-off', silent=True):
        owner = launch('fresh')
        pids.append(owner)
        S['status'](d, 'idle', 'Choose a shader')
        require(not wallpaper_children(owner) and not saved.exists(),
                'fresh Library started or saved a wallpaper')
        if a.with_tray:
            (item,) = until('one registered item', lambda: rows if len(rows := items() or []) == 1 else None)
            svc, _, obj = item.partition('/')
            sni = (*bus, 'get-property', svc, '/' + (obj or 'StatusNotifierItem'), 'org.kde.StatusNotifierItem')
            name = json.loads(d.run(*sni, 'IconName'))['data']
            (width, height, argb), = json.loads(d.run(*sni, 'IconPixmap'))['data']
            require(name == '' and (width, height) == (24, 24)
                    and len(argb) == 24 * 24 * 4,
                    'tray must publish pixels without asking the panel to look up an icon name')
            pixels = {tuple(argb[i:i + 4]) for i in range(0, len(argb), 4)}
            require(argb[0] == 0 and any(a >= 220 for a, _, _, _ in pixels)
                    and all(a == 0 or r == g == b == 255 for a, r, g, b in pixels),
                    'tray pixmap is missing the white dots or transparent background')
            if a.quickshell:
                def tray_drawn():
                    stride, _, rgb, _ = F['frame'](d, F['TARGET'])
                    panel = b''.join(rgb[3 * stride * y:3 * (stride * y + 64)] for y in range(40))
                    dots = sum(min(p) > 120 and max(p) - min(p) < 30
                               for p in (panel[i:i + 3] for i in range(0, len(panel), 3)))
                    return (panel.count(b'\x31\x41\x59') > 1500 and dots > 5
                            and b'\xd9\x00\xd8' not in panel)
                try:
                    until('Quickshell draws the PaperToy logo without the app icon theme', tray_drawn)
                finally:
                    (d.logs / 'quickshell-tray.png').write_bytes(d.run('grim', '-o', F['TARGET'], '-t', 'png', '-'))
            (d.logs / 'branded-tray.png').write_bytes(d.run('grim', '-o', F['TARGET'], '-t', 'png', '-'))
            receipt(d, 'branded tray icon', width=width, height=height, icon_name=name)
        F['push'](d, 'choose-magenta', 'Magenta')
        F['push'](d, 'settings-tab', 'Settings')
        F['push'](d, 'target', F['PEER'])
        F['push'](d, 'apply-off', 'Apply wallpaper')
        F['pixels'](d, 'off-frame', F['PEER'], F['COLORS']['Magenta'])
        confirm(1, False)
        first = renderer(owner, '--no-audio')
        pids.append(first)
        F['push'](d, 'select-playback', 'System playback')
    monitor = A['A'] + ':monitor'
    with A['watch'](d, 'playback', [monitor]):
        F['push'](d, 'apply-playback', 'Apply wallpaper')
        A['linked'](d, monitor)
        raw = confirm(2, True)
        child = renderer(owner, '--audio-reactive')
        pids.append(child)
        require(not live(first), 'previous Off child survived')
        F['pixels'](d, 'playback-frame', F['PEER'], F['COLORS']['Magenta'])
        quit(owner, child)
    with A['watch'](d, 'restore', [monitor]):
        owner = launch('restored')
        A['linked'](d, monitor)
        child = renderer(owner, '--audio-reactive')
        pids.extend([owner, child])
        F['pixels'](d, 'restore-frame', F['PEER'], F['COLORS']['Magenta'])
        require(saved.read_bytes() == raw, 'restore rewrote the profile')
        # No Library choice during this launch: a display-only Apply must not
        # use Cyan (the first file) or re-read the now-edited Magenta on disk.
        shader.write_bytes(cyan)
        F['push'](d, 'restored-settings-tab', 'Settings')
        F['push'](d, 'all-after-restore', 'All Displays')
        F['push'](d, 'apply-display-only', 'Apply wallpaper')
        S['status'](d, 'confirmed-saved-shader', 'Confirmed Magenta on All Displays')
        F['pixels'](d, 'display-only-frame', F['PEER'], F['COLORS']['Magenta'])
        before = tomllib.loads(raw.decode())
        raw = saved.read_bytes()
        after = tomllib.loads(raw.decode())
        before['revision'] += 1
        before['last_confirmed']['selected_output'] = {'policy': 'all'}
        require(after == before and shader.read_bytes() == cyan,
                'settings-only Apply did not preserve the saved shader snapshot')
        (child,) = direct(owner)
        pids.append(child)
        quit(owner, child)
    if a.with_tray:
        until('item removed', lambda: items() == [])
    require(not (d.config / 'autostart').exists(), 'unexpected autostart')
    profile_cmd('remove', a.package)
    require(not any((profile / path).exists() for path in installed) and not manifest()['elements'],
            'profile removal left the package installed')
    require(saved.read_bytes() == raw and shader.exists(), 'removal damaged user files')
    receipt(d, 'temp profile removed', manifest=manifest(), shader=str(shader), profile_sha256=hashlib.sha256(raw).hexdigest())
    return pids + [p.pid for p in d.children.values()]


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for k in ('package', 'renderer', 'egl-vendor', 'vulkan-icd'):
        p.add_argument('--'+k, type=lambda s: Path(s).resolve(strict=True), required=k in ('package', 'renderer'))
    p.add_argument('--evidence', type=Path, required=True)
    p.add_argument('--with-tray', action='store_true')
    p.add_argument('--quickshell', type=Path, help='use Quickshell instead of Swaybar with --with-tray')
    a = p.parse_args()
    logs = a.evidence.resolve()
    logs.mkdir(parents=True, exist_ok=False)
    require(ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) == 0, 'cannot claim fixture descendants')
    with tempfile.TemporaryDirectory(prefix='pp-') as tmp, contextlib.ExitStack() as stack:
        stack.callback(reap)
        d = F['Desktop'](Path(tmp), logs, a)
        pids = test(d, stack, Path(tmp) / 'profile')
    F['SHARED']['checkpoint']()
    require(not any(map(live, pids)) and not Path(tmp).exists(), 'fixture teardown incomplete')
    receipt(d, 'PASS: desktop package', tray=a.with_tray, stopped=pids, runtime_removed=True)


if __name__ == '__main__':
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, F['SHARED']['interrupt'])
    main()

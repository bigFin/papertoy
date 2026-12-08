#!/usr/bin/env python3
"""Native Library changes in an open picker on private Sway and AT-SPI."""
import argparse
import asyncio
import contextlib
import ctypes
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import signal
import sys
import tempfile
import time
import tomllib

from dbus_next import MessageType, Variant
from PIL import Image

HERE = Path(__file__).resolve().parent
A = runpy.run_path(str(HERE / 'desktop-accessibility.py'))
K = runpy.run_path(str(HERE / 'desktop-keyboard.py'))
P, F = A['P'], A['F']
require, until, receipt = (F[k] for k in ('require', 'until', 'receipt'))

WAIT = 6.0


def digest(data):
    return hashlib.sha256(data).hexdigest()


def run(d, stack, args):
    package = args.package
    d.env.update(GSETTINGS_BACKEND='memory', XDG_DATA_DIRS=str(package / 'share'),
                 VK_DRIVER_FILES=str(args.vulkan_icd), __EGL_VENDOR_LIBRARY_FILENAMES=str(args.egl_vendor))
    F['start'](d, stack)
    if args.case == 'gallery':
        F['sway'](d, 'output', F['PEER'], 'pos', '1440', '0')
        F['sway'](d, 'output', F['TARGET'], 'mode', '1440x1000')
    keys = K['Keys'](d, stack)
    loop = asyncio.new_event_loop()
    stack.callback(loop.close)
    asyncio.set_event_loop(loop)

    def connect(addr):
        b = A['Bus'](loop, addr)
        stack.callback(b.close)
        return b

    def start(label, *args, **kw):
        return stack.enter_context(d.process(label, *args, **kw))

    def owner(b, name):
        return b.call(A['DBUS'], A['BPATH'], A['DBUS'], 'NameHasOwner', 's', name)[0]

    sess = connect(d.env['DBUS_SESSION_BUS_ADDRESS'])
    start('a11y', args.atspi_launcher, '--launch-immediately')
    until('private accessibility bus', lambda: owner(sess, 'org.a11y.Bus'))
    addr = sess.call('org.a11y.Bus', '/org/a11y/bus', 'org.a11y.Bus', 'GetAddress')[0]
    require(str(d.runtime) in addr, 'AT-SPI bus is not private')
    d.env['AT_SPI_BUS_ADDRESS'] = addr
    bus = connect(addr)
    sess.call('org.a11y.Bus', '/org/a11y/bus', 'org.freedesktop.DBus.Properties', 'Set', 'ssv',
              'org.a11y.Status', 'IsEnabled', Variant('b', True))
    if not owner(bus, A['REG']):
        start('registry', args.atspi_launcher.with_name('at-spi2-registryd'))
    until('private registry', lambda: owner(bus, A['REG']))

    def apps():
        return bus.call(A['REG'], A['ROOT'], A['ACC'], 'GetChildren')[0]

    require(not apps(), 'unexpected registered apps')
    library = Path(d.env['XDG_DATA_HOME']) / 'papertoy/shaders'
    default = library
    validating = args.case in ('validate', 'validate-stall')
    if args.case == 'editor' or validating:
        library = d.root / 'Configured shaders'
    if args.case in ('editor-empty', 'quiet-draft'):
        start('swaybar', 'swaybar', '-b', 'smoke', '-s', d.env['SWAYSOCK'])
        until('private tray host', lambda: owner(sess, 'org.kde.StatusNotifierWatcher'))
    if args.case != 'editor-empty':
        library.mkdir(parents=True)
        for name in (() if args.case == 'gallery' else ('Magenta', 'Cyan')):
            (library / (name + '.glsl')).write_bytes((P['S']['SPIKE'] / 'shaders' / (name + ' field.glsl')).read_bytes())
        if args.case == 'live':
            (library / 'Alternating.glsl').write_text(
                'void mainImage(out vec4 c, in vec2 p) {'
                ' c = iAudioActive != 0.0 ? vec4(1,0,0,1) :'
                ' mod(float(iFrame), 2.0) < 1.0 ? vec4(0,1,0,1) : vec4(0,0,1,1); }\n')
        if args.case == 'pace':
            pipes = HERE.parent / 'desktop/companion/examples/Pipes.glsl'
            (library / pipes.name).write_bytes(pipes.read_bytes())
    profile = d.config / 'papertoy/launcher.toml'
    if args.case in ('screensaver', 'lock-export'):
        profile = d.root / 'Custom profile' / 'launcher.toml'
    if args.case == 'copy':
        watched = d.root / 'Watched shaders'
        watched.mkdir()
        (library / 'Magenta.glsl').rename(watched / 'Magenta.glsl')
        profile.parent.mkdir(mode=0o700)
        prefs = profile.with_name('library.toml')
        prefs.write_text(f'version = 1\nroots = [{json.dumps(str(watched))}]\n')
    launch = package / 'bin/papertoy-desktop'
    if args.case == 'saved-cue':
        source = library / 'Cyan.glsl'
        saved = ('version = 1\nrevision = 1\n[last_confirmed]\n'
                 f'shader_path = {json.dumps(str(source))}\n'
                 f'shader_source = {json.dumps(source.read_text())}\n'
                 'selected_output = {policy = "all"}\n').encode()
        profile.parent.mkdir(mode=0o700)
        profile.write_bytes(saved)
        source.write_bytes((library / 'Magenta.glsl').read_bytes())
    else:
        require(not profile.exists(), 'expected no confirmed wallpaper')
    options = ['--shader-dir', library] if args.case == 'editor' or validating else []
    if args.case in ('screensaver', 'lock-export'):
        options += ['--profile-dir', profile.parent]
    if args.case == 'validate-stall':
        # First stall both a writer and reader. Subsequent checks hold an
        # actual compiler verdict until the test changes or discards its input.
        helper = d.root/'held-validator'
        helper.write_text(f'#!{sys.executable}\nimport os,sys,time,subprocess\nfrom pathlib import Path\n'
            f'root=Path({str(d.root)!r}); real={str(package/"libexec/validate-glsl")!r}\n'
            'assert sys.argv[1:]==["--validate-glsl"]\n'
            'if not (root/"helper.pid").exists():\n'
            ' (root/"helper.pid").write_text(str(os.getpid())); os.write(1,b"o"*131072); os.write(2,b"e"*131072); time.sleep(60); sys.exit(3)\n'
            'r=subprocess.run([real,"--validate-glsl"],input=sys.stdin.buffer.read(),capture_output=True,timeout=2)\n'
            '(root/"held.log").write_bytes(r.stderr); (root/"held").write_text(f"{os.getpid()} {r.returncode}")\n'
            'while not (root/"release").exists(): time.sleep(.005)\n'
            'os.write(2,r.stderr); sys.exit(r.returncode)\n')
        helper.chmod(0o755)
        # Exercise worker timing on a direct build with one fixture helper.
        # The ordinary validate case uses the launcher and its fixed helper.
        launch = args.companion
        options += ['--renderer', args.renderer, '--validator', helper]
    app_trace = {'WAYLAND_DEBUG': 'client'} if args.case == 'pace' else None
    app = start('settings', launch, *options, service=False, extra=app_trace)
    window = F['window'](d, app.pid)
    require(window['app_id'] == P['APP'], 'wrong window')
    ref = until('registered packaged app', lambda: next((r for r in apps() if bus.pid(r[0]) == app.pid), None))
    exe = Path(f'/proc/{app.pid}/exe').resolve(strict=True)
    receipt(d, 'package', package=str(package), launcher_sha256=digest(launch.read_bytes()), app_pid=app.pid,
            window_id=window['id'], exe=str(exe), exe_sha256=digest(exe.read_bytes()), atspi=addr)

    def tree():
        def snapshot():
            try:
                return A['dump'](bus, ref)
            except RuntimeError as e:
                if 'UnknownObject' not in str(e):
                    raise
        return until('stable native Settings tree', snapshot)

    def buttons(rows):
        return {r['name']: r for r in rows if 'button' in r['role']}

    def selected(rows, name):
        r = buttons(rows)[name]
        return any(r[k] for k in ('pressed', 'checked', 'selected'))

    def press(name):
        row = buttons(tree())[name]
        require(bus.call(ref[0], row['path'], 'org.a11y.atspi.Action', 'DoAction', 'i', 0)[0], 'rejected: ' + name)

    def tab(name):
        rows = tree()
        matches = [r for r in rows if r['name'] == name and 'tab' in r['role'].lower()]
        require(len(matches) == 1,
                f'expected one accessible tab {name}: {[(r["name"], r["role"]) for r in rows]}')
        require(bus.call(ref[0], matches[0]['path'], 'org.a11y.atspi.Action', 'DoAction', 'i', 0)[0],
                'tab activation rejected: ' + name)

    def capture(label):
        (d.logs / (label + '.png')).write_bytes(d.run('grim', '-o', F['TARGET'], '-t', 'png', '-'))

    def tray_action(label):
        watcher = 'org.kde.StatusNotifierWatcher'
        props = 'org.freedesktop.DBus.Properties'
        items = lambda: sess.call(watcher, '/StatusNotifierWatcher', props, 'Get', 'ss',
                                  watcher, 'RegisteredStatusNotifierItems')[0].value
        item, = until('registered tray item', items)
        service, _, obj = item.partition('/')
        menu = sess.call(service, '/' + obj, props, 'Get', 'ss', 'org.kde.StatusNotifierItem', 'Menu')[0].value
        iface = 'com.canonical.dbusmenu'

        def item_id():
            layout = sess.call(service, menu, iface, 'GetLayout', 'iias', 0, 1, ['label'])[1]
            return next((c.value[0] for c in layout[2]
                         if c.value[1].get('label', Variant('s', '')).value == label), None)

        q = until('exported tray action ' + label, item_id)
        sess.call(service, menu, iface, 'Event', 'isvu', q, 'clicked', Variant('i', 0), 0)

    if args.case == 'saved-cue':
        def notice():
            return next((r['name'] for r in tree() if
                         r['name'].startswith('Apply keeps the saved version of Cyan.')), None)

        text = until('Library explains the restored shader', notice)
        require('use the current file instead' in text, 'the cue does not explain how to switch versions')
        until('restored wallpaper is running', lambda: 'Pause wallpaper' in buttons(tree()))
        capture('saved-shader-cue')
        press('Cyan')
        until('reselecting the shader clears the saved-version cue', lambda: not notice())
        require(profile.read_bytes() == saved, 'restoring or selecting rewrote the profile')
        return True

    def scroll_library_top():
        rect = F['window'](d, app.pid)['rect']
        F['sway'](d, 'seat', 'seat0', 'cursor', 'set',
                  str(rect['x'] + 3 * rect['width'] // 4), str(rect['y'] + rect['height'] // 3))
        F['wire'](d, 5, 3, int(time.monotonic() * 1000) & 0xffffffff, 0, (-800 * 256) & 0xffffffff)
        F['wire'](d, 5, 4)

    until('idle Settings', lambda: any('Idle. Choose a shader' in r['name'] for r in tree()))
    if args.case == 'quiet-draft':
        press('Cyan')
        until('known live preview', lambda: any(r['name'].startswith('Live preview ·') for r in tree()))
        press('Edit a copy')
        until('shader editor focused', lambda: any(
            r['name'] == 'Shader source' and r['focused'] for r in tree()))
        draft = 'void mainImage(out vec4 c,vec2 p){c=vec4(0,1,0,1);}\n// Unsaved overnight draft'
        d.run('wtype', '-M', 'ctrl', '-k', 'a', '-m', 'ctrl', '--', draft)

        def edited():
            return any(r['name'] == 'Shader source' and r.get('text') == draft for r in tree())

        until('exact unsaved draft visible', edited)
        color = bytes((0, 255, 0))
        until('unsaved draft preview rendered before Quiet', lambda:
              F['frame'](d, F['TARGET'])[2].count(color) > 1024)
        helpers = P['descendants'](app.pid)
        require(helpers, 'draft did not start a preview helper')
        tray_action('Turn on Quiet mode')
        until('Quiet stops the draft preview helper', lambda:
              not P['direct'](app.pid) and all(not F['live'](pid) for pid in helpers))
        until('exact draft survived Quiet on', edited)
        capture('quiet-on-with-draft')
        tray_action('Turn off Quiet mode')
        until('Quiet off reported in Settings', lambda:
              any(r['name'].startswith('Quiet mode is off') for r in tree()))
        until('exact draft survived Quiet off', edited)
        # Give the existing auto preview debounce time to elapse while the
        # editor remains open, without moving focus or reselecting a shader.
        loop.run_until_complete(asyncio.sleep(0.8))
        require(not P['direct'](app.pid) and not profile.exists(),
                'turning Quiet off restarted rendering or wrote a wallpaper')
        require('Unsaved overnight draft' not in (library / 'Cyan.glsl').read_text(),
                'Quiet mode saved the draft over its source')
        capture('quiet-off-with-draft')
        receipt(d, 'Quiet preview stopped without losing draft', draft_sha256=digest(draft.encode()))
        return True
    if args.case == 'lock-export':
        png = profile.with_name('lock-screen.png')
        source = library / 'Magenta.glsl'
        F['sway'](d, f'[con_id={window["id"]}]', 'resize', 'set', '1150', '740')
        until('room for both mode controls', lambda: F['window'](d, app.pid)['rect']['height'] >= 700)

        def notice(phrase):
            return any(phrase in r['name'] for r in tree())

        def press_visible(name):
            try:
                until('available control: ' + name, lambda: name in buttons(tree()))
            except F['Failure']:
                capture('mode-control-not-visible')
                (d.logs / 'mode-control-tree.json').write_text(json.dumps(tree(), indent=2))
                raise
            press(name)

        def managed_wallpaper():
            owners = set()
            for pid in P['direct'](app.pid):
                try:
                    env = Path(f'/proc/{pid}/environ').read_bytes().split(b'\0')
                except FileNotFoundError:
                    continue
                if b'PAPERTOY_MANAGED=1' in env:
                    owners.add(pid)
            return owners

        def set_field(label, value):
            field = until(label + ' in Settings',
                          lambda: next((r for r in tree() if r['name'] == label), None))
            require(bus.call(ref[0], field['path'], 'org.a11y.atspi.Component', 'GrabFocus')[0],
                    label + ' did not focus')
            until(label + ' is focused',
                  lambda: any(r['name'] == label and r['focused'] for r in tree()))
            d.run('wtype', '-M', 'ctrl', '-k', 'a', '-m', 'ctrl', '--', value)
            until(label + ' edited', lambda: any(
                r['name'] == label and r.get('text') == value for r in tree()))

        def set_size(value, valid):
            tab('Settings')
            label = 'Lock-screen still width x height'
            if not any(r['name'] == label for r in tree()):
                press_visible('Lock screen')
            set_field(label, value)
            press_visible('Save lock-screen size')
            if valid:
                until('lock-screen size saved', lambda: notice('Lock-screen still size saved.'))
            else:
                until('oversized export size rejected',
                      lambda: notice('still export needs positive dimensions'))
            tab('Library')

        press('Magenta')
        press('Apply wallpaper')
        until('wallpaper confirmed', profile.is_file)
        until('one managed wallpaper process', lambda: len(managed_wallpaper()) == 1)
        renderer, = managed_wallpaper()
        saved = profile.read_bytes()
        local = profile.with_name('render-preferences.toml')
        tab('Settings')
        press_visible('Screensaver')
        press_visible('Use screensaver defaults only')
        set_field('Screensaver width x height', '333x187')
        set_field('Screensaver frames per second', '19')
        press_visible('Save screensaver defaults')
        until('screensaver defaults saved', lambda: notice('Screensaver defaults saved.'))
        require(tomllib.loads(local.read_text())['screensaver'] == dict(
                    policy='override', defaults=dict(resolution=[333, 187], fps_cap=19)),
                'screensaver defaults not saved separately')
        press_visible('Screensaver')
        tab('Library')
        set_size('4096x4096', valid=False)
        require(not png.exists(), 'editing the lock-screen size produced an export')
        set_size('321x181', valid=True)
        modes = tomllib.loads(local.read_text())
        require(modes['lock_still'] == dict(resolution=[321, 181])
                and modes['screensaver']['defaults']['resolution'] == [333, 187],
                'saving lock-screen size changed another mode')
        press('Export lock-screen still')
        until('completed PNG announced', lambda: notice('Exported') and png.is_file(), timeout=30)
        with Image.open(png) as image:
            require(image.size == (321, 181), f'wrong PNG size: {image.size}')
            require(image.convert('RGBA').getpixel((150, 90)) == (255, 0, 255, 255),
                    'selected shader did not produce a magenta opaque still')
        previous = png.read_bytes()
        (d.logs / 'lock-screen.png').write_bytes(previous)
        capture('lock-export-success')
        source.write_text('invalid shader!\n')
        press('Export lock-screen still')
        until('broken shader failed without replacing the still',
              lambda: notice('previous image is unchanged'), timeout=30)
        require(png.read_bytes() == previous, 'broken shader replaced the existing still')
        require(profile.read_bytes() == saved and managed_wallpaper() == {renderer},
                'lock export changed the wallpaper or its owner')
        require(not profile.with_name('screensaver.glsl').exists(), 'lock export selected a screensaver')
        receipt(d, 'lock-screen still', renderer=renderer, size=[321, 181], sha256=digest(previous))
        return True
    if args.case == 'screensaver':
        action = 'Use as screensaver'
        snapshot = profile.with_name('screensaver.glsl')
        default_snapshot = d.config / 'papertoy/screensaver.glsl'

        def notice(phrase):
            return any(phrase in r['name'] for r in tree())

        press('Magenta')
        tab('Settings')
        require(action not in buttons(tree()), 'screensaver action belongs only in Library')
        press('Apply wallpaper')
        until('confirmed wallpaper', profile.is_file)
        until('only wallpaper process', lambda: len(P['direct'](app.pid)) == 1)
        renderer, = P['direct'](app.pid)
        saved = profile.read_bytes()
        require(not snapshot.exists() and not default_snapshot.exists(), 'Apply also set a screensaver')

        tab('Library')
        press('Cyan')
        source = library / 'Cyan.glsl'
        original = source.read_bytes()
        press('Edit a copy')
        until('source focused', lambda: any(r['name'] == 'Shader source' and r['focused'] for r in tree()))
        edit = '// Unsaved draft must not become a screensaver'
        d.run('wtype', '-M', 'ctrl', '-k', 'a', '-m', 'ctrl', '--', edit)
        until('dirty editor', lambda: any(r.get('text') == edit for r in tree()))
        scroll_library_top()
        until('screensaver action exposed to AT-SPI', lambda: action in buttons(tree()))
        require(not snapshot.exists(), 'selection or editing set a screensaver')
        press(action)
        until('dirty guard explained', lambda: notice('discard your edits before setting the screensaver'))
        require(not snapshot.exists(), 'dirty guard wrote a snapshot')
        press('Magenta')
        until('dirty edit retained and still needs confirmation', lambda: 'Discard and switch' in buttons(tree()))
        press('Discard and switch')
        scroll_library_top()
        until('selection switched safely', lambda: selected(tree(), 'Magenta'))
        press('Cyan')
        press(action)
        until('screensaver save announced', lambda: notice('Saved Cyan as screensaver.'))
        require(notice('desktop idle manager controls when it runs and manages display power'),
                'save did not explain idle and power ownership')
        require(snapshot.read_bytes() == original and not default_snapshot.exists(),
                'wrong bytes or wrong profile directory')
        capture('screensaver-success')

        # Reject an unsafe profile directory without replacing the snapshot.
        press('Magenta')
        profile.parent.chmod(0o755)
        press(action)
        until('failed replacement explained', lambda: notice('No replacement made.'))
        require(snapshot.read_bytes() == original, 'failed save changed the previous snapshot')
        profile.parent.chmod(0o700)
        replacement = (library / 'Magenta.glsl').read_bytes()
        with snapshot.open('rb') as old:
            press(action)
            until('replacement announced', lambda: notice('Saved Magenta as screensaver.'))
            require(old.read() == original and snapshot.read_bytes() == replacement,
                    'replacement did not preserve the already open reader')
        tab('Settings')
        until('original wallpaper still running', lambda: P['direct'](app.pid) == {renderer})
        require(profile.read_bytes() == saved and source.read_bytes() == original,
                'screensaver action changed the wallpaper profile or source')
        receipt(d, 'screensaver snapshot', renderer=renderer, dirty_guard=True,
                first_sha256=digest(original), replacement_sha256=digest(replacement))
        return True
    if args.case == 'compact-editor':
        F['sway'](d, f'[con_id={window["id"]}]', 'resize', 'set', '540', '350')
        until('compact window', lambda: F['window'](d, app.pid)['rect']['height'] <= 370)
        # Bring the edit command into view using normal keyboard traversal.
        for _ in range(16):
            keys.tap('Tab')
            if buttons(tree()).get('Edit a copy', {}).get('focused'):
                break
        else:
            raise F['Failure']('Edit a copy was not reachable at compact size')
        keys.tap('Return')
        until('source focused by Edit a copy', lambda: any(
            r['name'] == 'Shader source' and r['focused'] for r in tree()))
        keys.tap('Shift+Tab')
        until('name focused', lambda: any(r['name'] == 'File name' and r['focused'] for r in tree()))
        keys.tap('Tab')
        until('source focused by Tab', lambda: any(r['name'] == 'Shader source' and r['focused'] for r in tree()))
        time.sleep(.35)
        capture('compact-editor-focus')
        w, _, rgb, _ = F['frame'](d, F['TARGET'])
        # AT-SPI identified the focused field. Check that both horizontal
        # edges of its actual focus outline are visible, not just a clipped
        # top edge; OCR of small GLSL is not reliable at this geometry.
        outline = {}
        for match in re.finditer(K['RING'], rgb):
            if match.start() % 3 == 0:
                y = match.start() // 3 // w
                outline[y] = outline.get(y, 0) + 1
        edges = sorted(y for y, count in outline.items() if count >= 100)
        require(edges and edges[-1] - edges[0] >= 64, 'the focused source field is clipped')
        require(not profile.exists(), 'compact editor navigation changed the wallpaper')
        return True
    if args.case == 'pace':
        press('Pipes')
        until('live Pipes', lambda: any(r['name'].startswith('Live preview ·') for r in tree()))
        until('editor loaded', lambda: any(r['name'] == 'Shader source' for r in tree()))
        press('Edit a copy')
        until('editor focused', lambda: any(r['name'] == 'Shader source' and r['focused'] for r in tree()))
        trace = d.logs / 'settings.log'
        surface = re.search(
            r'get_xdg_surface\([^,]+, (wl_surface#\d+)\)', trace.read_text(errors='replace'),
        )
        require(surface is not None, 'could not identify the Settings surface')
        commits = re.compile(r'\[\s*((?:\d{2}:\d{2}:)?\d+\.\d+)\].*'
                             + re.escape(surface[1]) + r'\.commit\(\)')

        def milliseconds(stamp):
            parts = stamp.split(':')
            if len(parts) == 1:  # Older libwayland logs monotonic milliseconds.
                return float(stamp)
            h, m, s = map(float, parts)
            return (3600 * h + 60 * m + s) * 1000

        def rate(label):
            time.sleep(.5)  # Exclude focus motion and the first frame or still.
            start = trace.stat().st_size
            time.sleep(3)
            with trace.open('rb') as f:
                f.seek(start)
                stamps = list(map(milliseconds, commits.findall(f.read().decode(errors='replace'))))
            gaps = sorted((b - a) % 86_400_000 for a, b in zip(stamps, stamps[1:]))
            receipt(d, 'preview cadence', mode=label, commits=len(stamps), per_second=round(len(stamps) / 3, 1),
                    p95_gap_ms=round(gaps[int(.95 * len(gaps))], 1) if gaps else None)
            return len(stamps)

        live = rate('animated, editor focused')
        tab('Settings')
        until('preview stopped', lambda: not P['direct'](app.pid))
        tab('Library')
        until('back at Library tab', lambda: any(
            r['name'] == 'Library' and (r['selected'] or r['checked'])
            for r in tree() if 'tab' in r['role'].lower()))
        scroll_library_top()
        until('back at Library', lambda: 'Live preview' in buttons(tree()))
        press('Live preview')
        until('still rendered', lambda: any('Preview ready. Silent still' in r['name'] for r in tree()))
        still = rate('still')
        require(live > still + 3, 'no sustained frame submissions from the live preview')
        require(not profile.exists(), 'the benchmark changed the wallpaper profile')
        return True
    if args.case == 'gallery':
        con = f'[con_id={window["id"]}]'
        sway = lambda *args: F['sway'](d, *args)
        sway('client.focused', '#24423a', '#24423a', '#d1eadf', '#5ba88c', '#24423a')
        sway(con, 'resize', 'set', '850', '850')
        sway(con, 'move', 'position', '40', '75')
        press('Manage folders')
        until('bundled action', lambda: 'Add bundled shaders' in buttons(tree()))
        press('Add bundled shaders')
        press('Back to library')
        pipes = 'Pipes (bundled example)'
        until('bundled Pipes listed', lambda: pipes in buttons(tree()))
        # Both helpers use software GL in this fixture. Render the still before
        # starting a full-size animated wallpaper so they don't compete for CPU.
        press('Live preview')
        press(pipes)
        def preview_verdict():
            return next((r['name'] for r in tree() if r['name'].startswith((
                'Preview ready.', 'Preview unavailable:', 'Preview could not', 'Cannot read the shader',
            ))), None)
        verdict = until('Pipes preview finished', preview_verdict)
        require(verdict.startswith('Preview ready.'), verdict)
        tab('Settings')
        until('Settings displayed', lambda: 'Wallpaper brightness' in buttons(tree()))
        press(F['TARGET'])
        press('Apply wallpaper')
        until('Pipes wallpaper ready', lambda: any('Confirmed Pipes on' in r['name'] for r in tree()))
        time.sleep(.35)
        capture('settings-pipes')
        tab('Library')
        until('Library displayed with preview', lambda: (preview_verdict() or '').startswith('Preview ready.'))
        time.sleep(.35)
        capture('library-pipes')
        press('Edit a copy')
        until('Pipes source focused', lambda: any(r['name'] == 'Shader source' and r['focused'] for r in tree()))
        keys.tap('Tab')
        until('Save a copy focused', lambda: buttons(tree()).get('Save a copy', {}).get('focused'))
        time.sleep(.35)
        capture('editor-pipes')
        return True
    if args.case == 'live':
        press('Magenta')
        tab('Settings')
        press('Apply wallpaper')
        until('confirmed profile', profile.is_file)
        saved = profile.read_bytes()
        until('only wallpaper runs outside Library', lambda: len(P['direct'](app.pid)) == 1)
        renderer, = P['direct'](app.pid)
        tab('Library')
        until('live preview is on by default', lambda: selected(tree(), 'Live preview'))
        press('Alternating')
        until('live frame displayed', lambda: any(r['name'].startswith('Live preview ·') for r in tree()))
        def shown(rgb):
            _, _, image, _ = F['frame'](d, F['TARGET'])
            return image[:3] == bytes(F['COLORS']['Magenta']) and image.count(bytes(rgb)) > 1000
        until('green animation frame', lambda: shown((0, 255, 0)))
        until('blue animation frame', lambda: shown((0, 0, 255)))
        old, = P['direct'](app.pid) - {renderer}
        old_tree = P['descendants'](old) | {old}
        press('Cyan')
        until('preview follows selection', lambda: shown(F['COLORS']['Cyan']))
        until('previous preview sandbox stopped', lambda: all(not F['live'](pid) for pid in old_tree))
        original = (library / 'Cyan.glsl').read_text()
        until('selected source appears without stealing focus', lambda: any(
            r['name'] == 'Shader source' and r.get('text') == original and not r['focused'] for r in tree()))
        press('Edit a copy')
        until('source focused', lambda: any(r['name'] == 'Shader source' and r['focused'] for r in tree()))

        def replace_source(code):
            d.run('wtype', '-M', 'ctrl', '-k', 'a', '-m', 'ctrl', '--', code)
            until('draft text updated', lambda: any(r.get('text') == code for r in tree()))

        replace_source('void mainImage(')
        until('broken draft reported', lambda: any(
            'Could not render a live preview' in r['name'] for r in tree()))
        require(shown(F['COLORS']['Cyan']), 'a bad edit displaced the last good preview')
        replace_source('void mainImage(out vec4 c,in vec2 p){c=vec4(1,1,0,1);}')
        until('valid unsaved draft rendered', lambda: shown((255, 255, 0)))
        press('Format GLSL')
        until('GLSL formatted in editor', lambda: any(
            'Formatted the draft' in r['name'] for r in tree()))
        until('formatted draft rendered', lambda: shown((255, 255, 0)))
        require((library / 'Cyan.glsl').read_text() == original, 'preview or formatting wrote the original shader')
        press('Apply wallpaper')
        until('unsaved draft cannot apply', lambda: any(
            'discard your edits before applying' in r['name'] for r in tree()))
        require(profile.read_bytes() == saved and renderer in P['direct'](app.pid),
                'Apply changed the wallpaper with unsaved edits')
        # The editor scrolled into view. Return to the shader list as a
        # person would; clipped controls can be absent from the AT-SPI tree.
        scroll_library_top()
        until('shader list visible again', lambda: 'Alternating' in buttons(tree()))
        press('Alternating')
        until('dirty selection is guarded', lambda: 'Discard and switch' in buttons(tree()))
        require(any(r['name'].startswith('Draft: Cyan') for r in tree()),
                'attempting to switch silently changed the selection')
        press('Discard and switch')
        until('confirmed selection change', lambda: selected(tree(), 'Alternating'))
        tab('Settings')
        until('leaving Library stops the helper', lambda: P['direct'](app.pid) == {renderer})
        require(profile.read_bytes() == saved, 'live preview changed the wallpaper profile')
        return True
    if args.case == 'preview':
        press('Magenta')
        tab('Settings')
        press('Apply wallpaper')
        until('confirmed profile', profile.is_file)
        saved = profile.read_bytes()
        until('only wallpaper runs outside Library', lambda: len(P['direct'](app.pid)) == 1)
        renderer, = P['direct'](app.pid)
        tab('Library')
        until('animation starts automatically', lambda: any(r['name'].startswith('Live preview ·') for r in tree()))
        press('Live preview')
        until('still appears when live is turned off', lambda: any('Preview ready. Silent still' in r['name'] for r in tree()))
        press('Cyan')
        until('silent preview ready', lambda: any('Preview ready. Silent still' in r['name'] for r in tree()))
        require(not selected(tree(), 'Live preview'), 'selection turned live preview back on')
        def image():
            w, h, rgb, _ = F['frame'](d, F['TARGET'])
            cyan = bytes(F['COLORS']['Cyan'])
            magenta = bytes(F['COLORS']['Magenta'])
            return K['png'](w, h, rgb) if rgb[:3] == magenta and rgb.count(cyan) > 1000 else None
        (d.logs / 'cyan-preview-over-magenta.png').write_bytes(until('visible cyan preview over magenta wallpaper', image))
        require(P['direct'](app.pid) == {renderer} and profile.read_bytes() == saved,
                'preview replaced the wallpaper renderer or changed the profile')
        press('Live preview')
        until('animation restarts when live is turned back on', lambda: any(
            r['name'].startswith('Live preview ·') for r in tree()))
        return True
    if args.case == 'copy':
        source = watched / 'Magenta.glsl'
        original = source.read_text()
        original_prefs = prefs.read_bytes()
        until('watched shader listed', lambda: 'Magenta' in buttons(tree()))
        press('Magenta')
        press('Edit a copy')
        until('original loaded into editor', lambda: any(
            r['focused'] and r['name'] == 'Shader source' and r.get('text') == original for r in tree()))
        keys.tap('Shift+Tab')
        until('name field focused', lambda: any(r['focused'] and r['name'] == 'File name' for r in tree()))
        d.run('wtype', '--', 'Custom copy')
        keys.tap('Tab')
        until('source field focused', lambda: any(r['focused'] and r['name'] == 'Shader source' for r in tree()))
        d.run('wtype', '-M', 'ctrl', '-k', 'End', '-m', 'ctrl', '--', '// local edit')
        until('copy edited', lambda: any(r.get('text') == original + '// local edit' for r in tree()))
        press('Save a copy')
        until('copy listed', lambda: 'Custom copy' in buttons(tree()))
        require(selected(tree(), 'Magenta'), 'saving a copy selected it')
        tab('Settings')
        until('preview stopped', lambda: not P['direct'](app.pid))
        require((library / 'Custom copy.glsl').read_text() == original + '// local edit'
                and source.read_text() == original and prefs.read_bytes() == original_prefs
                and not profile.exists()
                and not P['direct'](app.pid), 'copy changed the original or started a wallpaper')
        return True
    if args.case == 'tabs':
        library_rows = until('Library page only', lambda: r if
                             'Magenta' in buttons(r := tree()) and 'Wallpaper brightness' not in buttons(r) else None)
        require('Pause wallpaper' not in buttons(library_rows), 'idle playback action should not be present')
        def positions():
            rows = {r['name']: r for r in tree()}
            return (rows['Cyan']['window_extents'], rows['Shader preview']['window_extents'])
        def side_by_side():
            item, preview = positions()
            return item[0] + item[2] <= preview[0]
        until('wide Library puts the preview beside the list', side_by_side)
        con = f'[con_id={window["id"]}]'
        F['sway'](d, con, 'resize', 'set', '560', '650')
        def stacked():
            item, preview = positions()
            return preview[1] > item[1] and abs(preview[0] - item[0]) < 20
        until('narrow Library puts the preview below the list', stacked)
        F['sway'](d, con, 'resize', 'set', '900', '650')
        until('wide Library restores the split', side_by_side)
        press('Magenta')
        capture('library')
        tab('Settings')
        until('Settings page only', lambda: 'Wallpaper brightness' in buttons(r := tree())
              and 'Magenta' not in buttons(r))
        capture('settings')
        press('All Displays')
        until('All Displays exposes Overrides', lambda: 'Overrides' in buttons(tree()))
        press('Overrides')
        until('override disclosure keeps focus', lambda: buttons(tree()).get('Defaults', {}).get('focused'))
        keys.tap('Tab')
        until('Tab reaches a connector in Overrides', lambda: any(
            r['focused'] and r['name'] in (F['TARGET'], F['PEER']) for r in tree()))
        keys.tap('Shift+Tab')
        until('Shift+Tab returns to Defaults', lambda: buttons(tree()).get('Defaults', {}).get('focused'))
        keys.tap('Return')
        until('leaving overrides restores focus', lambda: buttons(tree()).get('Overrides', {}).get('focused'))
        press('Apply wallpaper')
        until('confirmed profile', profile.is_file)
        saved = profile.read_bytes()
        renderer, = P['direct'](app.pid)
        until('top-bar Pause on Settings', lambda: 'Pause wallpaper' in buttons(tree()))
        tab('Library')
        until('shader selection kept across tabs', lambda: 'Magenta' in buttons(r := tree()) and selected(r, 'Magenta'))
        press('New Shader')
        until('editor name field', lambda: any(r['focused'] and r['name'] == 'File name' for r in tree()))
        d.run('wtype', '--', 'Unfinished shader')
        tab('Settings')
        until('left editor for Settings', lambda: 'Wallpaper brightness' in buttons(tree()))
        tab('Library')
        until('unsaved name kept across tabs', lambda: any(
            r['name'] == 'File name' and r.get('text') == 'Unfinished shader' for r in tree()))
        capture('editor')
        tab('Settings')
        until('Apply remains available from Settings', lambda: 'Apply wallpaper' in buttons(tree()))
        press('Apply wallpaper')
        until('unsaved draft cannot apply from Settings', lambda: any(
            'discard your edits before applying' in r['name'] for r in tree()))
        tab('Library')
        until('top-bar Pause on editor', lambda: 'Pause wallpaper' in buttons(r := tree()) and 'Save' in buttons(r))
        press('Pause wallpaper')
        until('Resume replaces Pause on editor', lambda: any(
            name.startswith('Resume wallpaper') for name in buttons(tree())))
        require(renderer not in P['direct'](app.pid) and profile.read_bytes() == saved,
                'Pause changed the profile or left the wallpaper renderer running')
        capture('editor-paused')
        return True
    if args.case == 'editor-empty':
        press('New Shader')
        until('name focus',lambda:any(r['focused'] and r['name']=='File name' for r in tree()))
        d.run('wtype','-s','250','--','First shader')
        keys.tap('Tab'); until('source focus before editing',lambda:any(r['focused'] and r['name']=='Shader source' for r in tree()))
        d.run('wtype','-s','250','-M','ctrl','-k','End','-m','ctrl','--','// retained')
        expected = (HERE.parent/'desktop/companion/src/new-shader.glsl').read_bytes()+b'// retained'
        def edited():
            rows = tree()
            return rows if any(r['focused'] and r.get('text','').encode()==expected for r in rows) else None
        rows = until('keyboard edit received before close',edited)
        (d.logs/'before-hide.json').write_text(json.dumps(rows,indent=2))
        until('unsaved shader preview', lambda: any(
            r['name'].startswith('Live preview ·') for r in tree()))
        require(not profile.exists() and not library.exists() and not K['wallpaper_children'](app.pid),
                'editing an empty library caused side effects')
        def tray_quit():
            tray_action('Quit Papertoy Desktop')

        for quit_from_folders in (tray_quit, lambda: press('Quit Papertoy Desktop')):
            press('Manage folders')
            rows = until('folders open', lambda: r if 'Back to library' in buttons(r := tree()) else None)
            require('Hide settings' in buttons(rows) and 'Apply wallpaper' not in buttons(rows),
                    'folder manager is missing Hide or contains Apply')
            quit_from_folders()
            until('dirty quit confirmation above folders', lambda: 'Discard and quit' in buttons(tree()))
            until('safe quit default above folders', lambda: buttons(tree()).get('Keep editing', {}).get('focused'))
            keys.tap('Return')
            until('source retained after folders quit request', edited)

        d.run('wtype','-M','alt','-k','F4','-m','alt')
        until('WM close hides editor',lambda:not F['toplevels'](d))
        until('hidden editor releases preview helper', lambda: not P['direct'](app.pid))
        tray_quit()
        window = F['window'](d,app.pid)
        ref = until('reopened app tree',lambda:next((r for r in apps() if bus.pid(r[0])==app.pid),None))
        rows = until('unsaved quit asks confirmation',lambda:r if 'Discard and quit' in buttons(r:=tree()) else None)
        (d.logs/'reopened-confirm.json').write_text(json.dumps(rows,indent=2))
        until('safe quit default',lambda:buttons(tree()).get('Keep editing',{}).get('focused'))
        keys.tap('Return')
        rows = until('editor restored',lambda:r if 'Save' in buttons(r:=tree()) else None)
        (d.logs/'reopened-editor.json').write_text(json.dumps(rows,indent=2))
        until('source retained after hide and quit request',edited)
        keys.tap('Tab'); keys.tap('Return')
        rows = until('first file remains unselected',lambda:r if 'First shader' in buttons(r:=tree()) and not selected(r,'First shader') else None)
        require(not buttons(rows)['Apply wallpaper']['states'][0] & (1<<8),'unexpected Apply with no selected file')
        require((library/'First shader.glsl').read_bytes()==expected and not profile.exists()
                and not K['wallpaper_children'](app.pid), 'empty-library save affected renderer or profile')
        (d.logs/'empty-saved-tree.json').write_text(json.dumps(rows,indent=2))
        receipt(d,'saved first document', renderer_children=0,confirmed_profile=False, selected=False, source_sha256=digest(expected), tray_quit_cancelled=True)
        d.run('wtype','-M','alt','-k','F4','-m','alt'); until('clean hidden window',lambda:not F['toplevels'](d))
        tray_quit()
        require(app.wait(timeout=6)==0,'tray Quit did not quit clean hidden app')
        return True
    press('Magenta')
    until('Magenta selected', lambda: selected(tree(), 'Magenta'))
    press(F['PEER'])   # Press Apply in HEADLESS-1; HEADLESS-2 stays completely unobstructed.
    until('peer selected', lambda: selected(tree(), F['PEER']))
    press('Apply wallpaper')
    saved = until('confirmed profile', lambda: profile.exists() and profile.read_bytes())
    doc = tomllib.loads(saved.decode())
    magenta = library / 'Magenta.glsl'
    require(doc['revision'] == 1 and doc['last_confirmed'] == dict(shader_path=str(magenta),
            shader_source=magenta.read_text(), selected_output=F['PEER']), f'wrong confirmed state: {doc}')
    (d.logs / 'confirmed.toml').write_bytes(saved)
    pid, = P['direct'](app.pid)
    renderer_exe = Path(f'/proc/{pid}/exe').resolve(strict=True)
    argv = Path(f'/proc/{pid}/cmdline').read_bytes().rstrip(b'\0').split(b'\0')
    require(argv[1:-1] == [b'--no-audio', b'--output', F['PEER'].encode()], str(argv))
    receipt(d, 'applied Magenta', renderer_pid=pid, renderer_exe=str(renderer_exe),
            renderer_sha256=digest(renderer_exe.read_bytes()), argv=list(map(os.fsdecode, argv)))

    def unchanged(stage, rows):
        require(F['window'](d, app.pid)['id'] == window['id'], 'Settings window replaced')
        require(P['direct'](app.pid) == {pid} and F['live'](pid), 'renderer changed')
        raw = profile.read_bytes()
        require(raw == saved, 'confirmed profile bytes changed')
        w, h, pixels, _ = F['frame'](d, F['PEER'])
        require(pixels == bytes(F['COLORS']['Magenta']) * (w*h), 'peer not solid Magenta')
        Image.frombytes('RGB', (w,h), pixels).save(d.logs / (stage + '-wallpaper.png'))
        (d.logs / (stage + '-settings.png')).write_bytes(d.run('grim', '-o', F['TARGET'], '-t', 'png', '-'))
        (d.logs / (stage + '-tree.json')).write_text(json.dumps(rows, indent=2) + '\n')
        receipt(d, stage, window_id=window['id'], renderer_pid=pid, profile_sha256=digest(raw),
                output=F['PEER'], size=[w,h], rgb=[255,0,255], pixels_sha256=digest(pixels),
                selected=[n for n in buttons(rows) if (n in ('Amber','Cyan','Magenta') or n.startswith('Cyan (')) and selected(rows,n)])

    unchanged('confirmed', tree())
    if validating:
        watch = runpy.run_path(str(HERE/'desktop-session.py'))['no_writes']
        watches = [watch(p,stack) for p in (library,profile.parent)]
        press('Cyan'); until('distinct Cyan draft', lambda:selected(tree(),'Cyan'))
        press('New Shader'); until('new editor',lambda:'Save' in buttons(tree()))
        if 'Validate' not in buttons(tree()):
            unchanged('missing-validate',tree()); return False
        validate_editor(d, tree, buttons, keys, unchanged, args.case=='validate-stall')
        for check in watches: check()
        require(selected(tree(),'Cyan') and not default.exists(), 'validation changed library or draft')
        receipt(d,'validation isolation', library_mutations=0, profile_mutations=0, retained='Cyan')
        press('Quit Papertoy Desktop'); require(app.wait(timeout=8)==0 and not F['live'](pid),'unclean quit')
        return True
    if args.case == 'editor':
        check_profile = runpy.run_path(str(HERE/'desktop-session.py'))['no_writes'](profile.parent, stack)
        press('Cyan')
        rows = until('previous draft', lambda: r if selected(r := tree(), 'Cyan') else None)
        unchanged('draft', rows)
        if 'New Shader' not in buttons(rows):
            receipt(d, 'New Shader absent', controls=list(buttons(rows)))
            return False
        editor(d, tree, buttons, selected, keys, library, unchanged)
        check_profile()
        receipt(d, 'profile directory unchanged', inotify_mutations=0)
        require(not default.exists(), 'saved outside the configured shader root')
        press('Quit Papertoy Desktop')
        require(app.wait(timeout=8) == 0 and not F['live'](pid), 'unclean Quit')
        # Exercise the unedited template separately, after the no-Apply proof.
        with d.process('template-render', package/'bin/papertoy', '--no-audio', '--output', F['PEER'], library/'Template.glsl', extra=F['renderer_env'](d)):
            def amber():
                w,h,pixels,_ = F['frame'](d, F['PEER'])
                return pixels == bytes([255,153,51]) * (w*h)
            until('untouched template rendered amber', amber)
            receipt(d, 'standalone template', rgb=[255,153,51], silent_launch=True)
        return True
    if args.case in ('folders', 'portal'):
        extra = (library if args.case == 'portal' else d.runtime.parent) / 'Guest shaders'
        extra.mkdir()
        other = extra / 'Cyan.glsl'
        other.write_bytes(magenta.read_bytes())
        def focus(label):
            for _ in range(45):
                if any(r['focused'] and r['name'] == label for r in tree()):
                    return
                keys.tap('Tab')
            raise AssertionError(f'{label!r} not keyboard reachable')
        def activate(label):
            focus(label)
            keys.tap('Return')
        if 'Manage folders' not in buttons(tree()):
            receipt(d, 'cannot add root', expected=str(extra), available=list(buttons(tree())))
            return False
        activate('Manage folders')
        prefs = profile.with_name('library.toml')
        until('chooser receives page focus',lambda:buttons(tree())['Choose folder…']['focused'])
        def enter_folder():
            focus('Absolute folder path')
            d.run('wtype', '-s','250','--', str(extra))
            activate('Add folder')
        if args.case == 'portal':
            # No scripted dialog. These are the real front end and GTK backend
            # on our non-activating bus, running ONLY inside this private desktop.
            front, gtk = args.portal, args.portal_gtk
            cfg = d.config / 'xdg-desktop-portal/portals.conf'
            cfg.parent.mkdir(exist_ok=True)
            cfg.write_text('[preferred]\ndefault=gtk\n')
            env = dict(XDG_CURRENT_DESKTOP='sway', GDK_BACKEND='wayland',
                       XDG_DATA_DIRS=':'.join(str(p.parent.parent/'share') for p in [gtk,front]),
                       XDG_DESKTOP_PORTAL_DIR=str(gtk.parent.parent/'share/xdg-desktop-portal/portals'))
            backend = start('gtk-portal', gtk, '--verbose', extra=env)
            until('private GTK backend',lambda:owner(sess,'org.freedesktop.impl.portal.desktop.gtk'))
            frontend = start('desktop-portal', front, '--verbose', extra=env)
            until('private desktop portal',lambda:owner(sess,'org.freedesktop.portal.Desktop'))
            start('portal-monitor','dbus-monitor','--address',d.env['DBUS_SESSION_BUS_ADDRESS'], "interface='org.freedesktop.portal.Request'", "interface='org.freedesktop.impl.portal.FileChooser'", "interface='org.freedesktop.portal.FileChooser'", "type='method_return'")
            version = sess.call('org.freedesktop.portal.Desktop','/org/freedesktop/portal/desktop',
                                'org.freedesktop.DBus.Properties','Get','ss','org.freedesktop.portal.FileChooser','version')[0].value
            require(version >= 3,'portal lacks directory mode')
            activate('Choose folder…')
            until('GTK chooser to cancel',lambda:any(n['pid']==backend.pid and n['focused'] and n['name']=='Add shader folder' for n in F['toplevels'](d)))
            gtkref = until('GTK accessibility owner',lambda:next((r for r in apps() if bus.pid(r[0])==backend.pid),None))
            cancel = next(r for r in A['dump'](bus,gtkref) if r['name']=='Cancel' and 'button' in r['role'])
            require(bus.call(gtkref[0],cancel['path'],'org.a11y.atspi.Action','DoAction','i',0)[0],'GTK rejected Cancel')
            until('cancel returns to Settings',lambda: len(ws:=F['toplevels'](d))==1 and ws[0]['pid']==app.pid and ws[0]['focused'])
            require(not prefs.exists(),'cancel wrote preferences')
            unchanged('chooser-cancelled',tree())
            activate('Choose folder…')
            dialog = until('focused GTK portal chooser',lambda:next((n for n in F['toplevels'](d) if n['pid']==backend.pid and n['focused'] and n['visible']),None))
            require(dialog['name'] == 'Add shader folder' and dialog['focused'],str(dialog))
            receipt(d,'real folder chooser',front=frontend.pid,gtk=backend.pid,version=version,window=dialog['id'],title=dialog['name'])
            (d.logs/'chooser.png').write_bytes(d.run('grim','-o',F['TARGET'],'-t','png','-'))
            gtkrows = A['dump'](bus,gtkref)
            (d.logs/'chooser-tree.json').write_text(json.dumps(gtkrows,indent=2))
            # The dialog starts in the pinned root. Use its real folder row and Open control.
            target = next(r for r in gtkrows if r['name']=='Guest shaders')
            # GTK's window-relative coordinates include client-side shadows and
            # needn't line up with Sway's visible rectangle. Locate actual ink.
            import csv, io
            words = list(csv.DictReader(io.StringIO(d.run('tesseract',d.logs/'chooser.png','stdout','--psm','11','tsv').decode()),delimiter='\t'))
            word, = [w for w in words if w['text']=='Guest']
            F['click'](d,int(word['left'])+int(word['width'])//2,int(word['top'])+int(word['height'])//2)
            gtkrows = A['dump'](bus,gtkref)
            require(any(r['name']==target['name'] and r['selected'] for r in gtkrows),'GTK folder row not selected')
            accept = next(r for r in gtkrows if r['name'] in ('Open','Select') and 'button' in r['role'])
            require(bus.call(gtkref[0],accept['path'],'org.a11y.atspi.Action','DoAction','i',0)[0],'GTK rejected Open')
            time.sleep(.4)
            receipt(d,'chooser result',windows=[(n['name'],n['id'],n['focused']) for n in F['toplevels'](d)], prefs=prefs.read_text() if prefs.exists() else None, names=[r['name'] for r in tree()])
            (d.logs/'chooser-result.png').write_bytes(d.run('grim','-o',F['TARGET'],'-t','png','-'))
        else:
            # With no portal service, the same app must give an actionable fall-back.
            require(not owner(sess,'org.freedesktop.portal.Desktop'),'unexpected portal')
            activate('Choose folder…')
            until('unavailable chooser explained',lambda:any('chooser is unavailable' in r['name'] for r in tree()))
            rows = tree()
            require(any(r['name']=='Absolute folder path' and r['focused'] for r in rows),'fallback field not focused')
            unchanged('fallback-focused',rows)
            enter_folder()
        until('extra root saved separately', lambda: prefs.exists() and tomllib.loads(prefs.read_text()) == {'version': 1, 'roots': [str(extra)]})
        unchanged('added', tree())
        activate('Back to library')
        until('Back returns focus to Manage folders',lambda:buttons(tree())['Manage folders']['focused'])
        def both_cyans():
            rows = tree()
            return rows if len([n for n in buttons(rows) if n.startswith('Cyan')]) == 2 else None
        rows = until('both Cyan paths exposed', both_cyans)
        require(any('Guest shaders' in n for n in buttons(rows)) and any('shaders' in n and 'Guest' not in n for n in buttons(rows) if n.startswith('Cyan')), 'unqualified duplicates')
        unchanged('duplicates', rows)
        if args.case == 'portal':
            return True
        label, = [n for n in buttons(rows) if n.startswith('Cyan') and 'Guest' in n]
        activate(label)
        until('guest draft',lambda:selected(tree(),label))
        def missing_guest():
            rows = tree()
            if label in buttons(rows) or buttons(rows)['Apply wallpaper']['states'][0] & (1<<8): return None
            if selected(rows,'Cyan') or not any(str(other) in r['name'] and 'Restore' in r['name'] for r in rows): return None
            return rows
        away = extra.with_name('Disconnected')
        extra.rename(away)
        unchanged('root-offline',until('missing exact guest path',missing_guest))
        activate('Manage folders')
        until('explicit unavailable root',lambda:any('Unavailable' in r['name'] for r in tree()))
        extra.mkdir()
        other.write_bytes(magenta.read_bytes())
        until('folder reappeared',lambda:any(r['name']=='Added folder · Watching' for r in tree()))
        activate('Back to library')
        until('draft restored automatically',lambda:label in buttons(r:=tree()) and selected(r,label) and buttons(r)['Apply wallpaper']['states'][0] & (1<<8))
        unchanged('root-restored',tree())
        activate('Manage folders')
        require(not any(n.startswith('Remove') and str(library) in n for n in buttons(tree())), 'pinned root removable')
        before = other.read_bytes()
        activate('Remove folder: '+str(extra))
        require(tomllib.loads(prefs.read_text()) == dict(version=1,roots=[]) and other.read_bytes()==before,'Remove altered files or failed to persist')
        activate('Back to library')
        unchanged('removed',until('removed folder retains missing draft',missing_guest))
        activate('Manage folders')
        enter_folder()
        activate('Back to library')
        until('re-added root restores exact draft',lambda:label in buttons(r:=tree()) and selected(r,label))
        unchanged('re-added',tree())
        old_app,old_pid = app.pid,pid
        saved_prefs = prefs.read_bytes()
        activate('Quit Papertoy Desktop')
        require(app.wait(timeout=6)==0,'unclean Quit')
        until('renderer stopped after quit',lambda:not F['live'](old_pid))
        app = start('relaunched',launch,service=False)
        window = F['window'](d,app.pid)
        ref = until('relaunched AT-SPI owner',lambda:next((r for r in apps() if bus.pid(r[0])==app.pid),None))
        until('persisted duplicate roots',both_cyans)
        until('normal startup restores Magenta',lambda:any('Wallpaper running'==r['name'] for r in tree()))
        pid, = P['direct'](app.pid)
        require(app.pid!=old_app and pid!=old_pid and prefs.read_bytes()==saved_prefs,'did not relaunch from persisted preferences')
        unchanged('relaunched',tree())
        (d.logs/'library.toml').write_bytes(saved_prefs)
        return True
    keys.tap('Tab')
    until('Cyan has keyboard focus', lambda: buttons(tree())['Cyan']['focused'])
    keys.tap('Space')
    draft = until('Cyan draft selected', lambda: r if selected(r := tree(), 'Cyan') and not selected(r, 'Magenta') else None)
    require('Amber' not in buttons(draft), 'new item already present')
    unchanged('draft', draft)
    def enabled(rows):
        return bool(buttons(rows)['Apply wallpaper']['states'][0] & (1 << 8))  # ATSPI_STATE_ENABLED

    require(enabled(draft), 'Apply is unavailable for the initial Cyan path')
    if args.case == 'delete':
        path = library / 'Cyan.glsl'
        original = path.read_bytes()
        path.unlink()
        stop = time.monotonic() + WAIT
        while True:
            d.check()
            rows = tree()
            missing = ('Cyan' not in buttons(rows) and not enabled(rows) and
                       any('Cyan' in r['name'] and 'restore' in r['name'].lower() for r in rows))
            if missing or time.monotonic() >= stop:
                break
            time.sleep(.15)
        unchanged('after-delete', rows)
        receipt(d, 'delete result', visible='Cyan' in buttons(rows), apply_enabled=enabled(rows), missing=missing)
        if not missing:
            return False
        require(not selected(rows, 'Magenta'), 'deletion substituted Magenta')
        path.write_bytes(original)
        rows = until('returned Cyan selected and applicable', lambda: r if 'Cyan' in buttons(r := tree())
                     and selected(r, 'Cyan') and enabled(r) else None)
        unchanged('after-return', rows)
        return True
    obj = 'org.a11y.atspi.Event.Object'
    bus.call(A['DBUS'], A['BPATH'], A['DBUS'], 'AddMatch', 's',
             f"type='signal',interface='{obj}',sender='{ref[0]}'")
    signals = []

    def event(m):
        if m.message_type == MessageType.SIGNAL and m.interface == obj and m.sender == ref[0]:
            signals.append((m.member, m.path, str(m.body[:3])))

    bus.conn.add_message_handler(event)
    new = library / 'Amber.glsl'
    with new.open('x') as file:
        file.write('void mainImage(out vec4 c,in vec2 p){c=vec4(1.,.65,0.,1.);}\n')
    receipt(d, 'created', path=str(new), shader_sha256=digest(new.read_bytes()), active_draft=str(library/'Cyan.glsl'))
    start_time = time.monotonic()
    samples = 0
    while True:
        d.check()
        rows = tree()
        samples += 1
        if 'Amber' in buttons(rows) or time.monotonic() - start_time >= WAIT:
            break
        time.sleep(.15)
    elapsed = time.monotonic() - start_time
    unchanged('after-create', rows)
    require(selected(rows, 'Cyan') and not selected(rows, 'Magenta'), 'create changed the selected draft')
    shown = 'Amber' in buttons(rows)
    if shown:
        require(buttons(rows)['Cyan']['focused'], 'create displaced keyboard focus from Cyan')
        require(any(e[0] == 'ChildrenChanged' for e in signals), 'observer did not hear the actual insertion')
        loop.run_until_complete(asyncio.sleep(.2))
        checkpoint = len(signals)
        (library / 'ignored.txt').touch()
        loop.run_until_complete(asyncio.sleep(1.7))  # several open-window scan intervals
        rows = tree()
        quiet = signals[checkpoint:]
        receipt(d, 'unchanged listing', events=quiet, focused=buttons(rows)['Cyan']['focused'])
        require(not quiet and buttons(rows)['Cyan']['focused'], 'unchanged scan disturbed Settings')
        keys.tap('Space')
        require(selected(tree(), 'Cyan'), 'Space no longer activates the focused Cyan path')
    observed = [n for n in buttons(rows) if n in ('Amber','Cyan','Magenta')]
    receipt(d, 'create result', visible=shown, observed=observed, seconds=round(elapsed,3), samples=samples)
    return shown


def validate_editor(d, tree, buttons, keys, unchanged, stall):
    def focus(name):
        for _ in range(48):
            if any(r['focused'] and r['name']==name for r in tree()): return
            keys.tap('Tab')
        raise AssertionError('unreachable: '+name)
    def activate(name):
        focus(name); keys.tap('Return')
    def message(value):
        def match():
            rows = tree()
            return rows if any(value in v['name'] for v in rows) else None
        return until(value, match)
    def change(value):
        focus('Shader source'); d.run('wtype','-s','120','-M','ctrl','-k','a','-m','ctrl','--',value)
        until('actual keyboard buffer',lambda:any(r['name']=='Shader source' and r.get('text')==value for r in tree()))
    def back():
        activate('Back to library'); activate('Discard and return'); until('library',lambda:'New Shader' in buttons(tree()))
    if stall:
        change('// stalled'); start=time.monotonic(); activate('Validate'); message('Validating')
        pid=int(until('dummy started',lambda:(d.root/'helper.pid').exists() and (d.root/'helper.pid').read_text()))
        rows=message('timed out'); elapsed=time.monotonic()-start
        require(elapsed<10 and not Path(f'/proc/{pid}').exists(),'unbounded stall or helper not reaped')
        unchanged('timed-out',rows)
        hold,release=d.root/'held',d.root/'release'
        for stage,source,expected in [('stale-edited','void mainImage(out vec4 c,in vec2 p){c=vec4(1.);}//',0),('stale-reopened','#error obsolete',2)]:
            change(source); activate('Validate'); message('Validating')
            pid,code=map(int,until('real verdict held',lambda:hold.exists() and hold.read_text()).split())
            raw=(d.root/'held.log').read_bytes(); require(code==expected and b'llvmpipe' in raw,'wrong held verdict')
            (d.logs/(stage+'-compiler.log')).write_bytes(raw)
            if expected==0:
                change('// different'); change(source)  # Same bytes, different edit revision.
            else:
                back(); activate('New Shader'); focus('File name')
            require(Path(f'/proc/{pid}').exists(), 'helper was not held through document change')
            release.touch(); until('old helper reaped',lambda:not Path(f'/proc/{pid}').exists())
            rows=tree(); require(not any(any(v in r['name'] for v in ('timed out','Validating','Valid GLSL on','Invalid GLSL.','obsolete')) for r in rows),'stale result applied')
            unchanged(stage,rows); release.unlink(); hold.unlink()
        activate('Back to library'); receipt(d,'deadline',seconds=elapsed)
    else:
        # No file name: Validate must operate on bytes in memory only.
        template=(HERE.parent/'desktop/companion/src/new-shader.glsl').read_text()
        for stage,suffix,phrase in [('good','// unsaved','Valid GLSL'),('bad','#error keyboard_bad','Editor line 5.'),('corrected','// corrected','Valid GLSL')]:
            source=template+suffix
            focus('Shader source')
            d.run('wtype','-s','200','-M','ctrl','-k','End','-m','ctrl','-M','shift','-k','Home','-m','shift','--',suffix)
            until('last line edited by keyboard',lambda:any(v['name']=='Shader source' and v.get('text')==source for v in tree()))
            require(not any('Valid GLSL on' in v['name'] or 'Invalid GLSL.' in v['name'] for v in tree()),'editing retained a previous verdict')
            activate('Validate'); rows=message(phrase)
            if stage=='bad': require(any('1:5' in v['name'] and 'keyboard_bad' in v['name'] for v in rows),'missing raw diagnostic')
            require(any(r['name']=='Shader source' and r.get('text')==source for r in rows),'lost source')
            unchanged(stage,rows)
        back()
    until('library restored',lambda:'New Shader' in buttons(tree()))


def editor(d, tree, buttons, selected, keys, root, unchanged):
    def focused(name):
        return next((r for r in tree() if r['focused'] and r['name'] == name), None)
    def seek(name):
        for _ in range(45):
            if focused(name): return
            keys.tap('Tab')
        raise AssertionError('unreachable: '+name)
    def activate(name):
        seek(name)
        keys.tap('Return')
    def message(contains):
        def match():
            rows = tree()
            return rows if any(contains in r['name'] for r in rows) else None
        rows = until(contains, match)
        require(any(r['name']=='Shader source' and r.get('text','').encode()==expected for r in rows),'save error lost source text')
        return rows
    def change_name(value):
        seek('File name')
        d.run('wtype','-s','250','-M','ctrl','-k','a','-m','ctrl','--',value)
    def open_editor():
        activate('New Shader')
        until('entry focus',lambda:focused('File name'))
    def back():
        activate('Back to library')
        until('safe default focus',lambda:focused('Keep editing'))
    initial = {p.name:p.read_bytes() for p in root.iterdir()}
    template = (HERE.parent/'desktop/companion/src/new-shader.glsl').read_bytes()
    open_editor()
    rows = tree()
    require({'File name','Shader source'} <= {r['name'] for r in rows if r['role']=='label'},'missing visible label')
    require({'File name','Shader source'} <= {r['name'] for r in rows if r['role']=='entry'},'missing named entry')
    unchanged('opened',rows)
    change_name('Cyan')
    keys.tap('Tab'); until('source focus',lambda:focused('Shader source'))
    # Edit the working template, without overwriting it with fixture code.
    d.run('wtype','-s','250','-M','ctrl','-k','End','-m','ctrl','--','// edited by keyboard')
    expected = template + b'// edited by keyboard'
    keys.tap('Tab'); until('Tab exits the code editor',lambda:focused('Save'))
    keys.tap('Shift+Tab'); until('reverse tab into source',lambda:focused('Shader source'))
    rows = tree()
    require({'File name','Shader source'} <= {r['name'] for r in rows if 'org.a11y.atspi.EditableText' in r['interfaces']},'missing editable text interface on populated field')
    unchanged('edited',rows)
    back()
    unchanged('dirty-warning',tree())
    keys.tap('Return'); until('retained editor focus',lambda:focused('Shader source'))
    activate('Save'); unchanged('collision',message('Cyan.glsl already exists'))
    require((root/'Cyan.glsl').read_bytes()==initial['Cyan.glsl'],'collision replaced a file')
    external = root.parent/'outside.glsl'; external.write_bytes(b'outside')
    link = root/'Link.glsl'; link.symlink_to(external)
    change_name('Link'); activate('Save'); unchanged('symlink',message('Link.glsl already exists'))
    require(link.is_symlink() and external.read_bytes()==b'outside','symlink target changed')
    change_name('../outside'); activate('Save'); unchanged('bad-name',message('Invalid file name.'))
    change_name('Amber'); root.chmod(0o555)
    try:
        activate('Save'); unchanged('read-only',message('Could not save in'))
        require(not (root/'Amber.glsl').exists(), 'failed write published a file')
    finally: root.chmod(0o755)
    activate('Save')
    until('returned focus',lambda:focused('New Shader'))
    rows = until('catalog discovered saved file', lambda: r if 'Amber' in buttons(r := tree()) else None)
    require(selected(rows,'Cyan') and not selected(rows,'Amber'), 'save selected new path')
    actual = (root/'Amber.glsl').read_bytes()
    require(actual == expected, f'wrong authored bytes: {actual!r}')
    require({p.name for p in root.iterdir()} == set(initial)|{'Amber.glsl','Link.glsl'}, 'unexpected file(s)')
    unchanged('saved',rows); (d.logs/'Amber.glsl').write_bytes(actual)
    open_editor(); change_name('Not saved'); back(); activate('Discard and return')
    until('returned after explicit discard',lambda:focused('New Shader'))
    require(not (root/'Not saved.glsl').exists(),'discard wrote a file')
    open_editor(); change_name('Template'); activate('Save')
    until('template row',lambda:'Template' in buttons(tree()))
    require((root/'Template.glsl').read_bytes() == template,'discard failed to reset template')
    require(selected(tree(),'Cyan') and not selected(tree(),'Template'),'template stole picker selection')
    unchanged('template-saved',tree())
    receipt(d,'exact saved bytes', edited_sha256=digest(actual), template_sha256=digest(template), retained='Cyan')


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ('package', 'atspi-launcher', 'vulkan-icd', 'egl-vendor'):
        p.add_argument('--' + name, required=True, type=lambda v: Path(v).resolve(strict=True))
    p.add_argument('--evidence', required=True, type=Path)
    p.add_argument('--case', choices=('gallery', 'pace', 'live', 'preview', 'saved-cue', 'screensaver',
                                      'lock-export', 'copy', 'tabs', 'compact-editor', 'create', 'delete',
                                      'folders', 'portal', 'editor','editor-empty','validate','validate-stall',
                                      'quiet-draft'), required=True)
    for name in ('portal','portal-gtk'):
        p.add_argument('--'+name,type=Path)
    for name in ('companion', 'renderer'):
        p.add_argument('--'+name, type=lambda v: Path(v).resolve(strict=True),
                       help='Direct build used only by the validate-stall fixture')
    a = p.parse_args()
    if a.case == 'validate-stall' and not (a.companion and a.renderer):
        p.error('validate-stall requires --companion and --renderer')
    a.evidence.mkdir(parents=True, exist_ok=False)
    a.with_tray, a.renderer_only = (a.case in ('editor-empty', 'quiet-draft'),
                                  a.case not in ('pace', 'live', 'portal', 'screensaver', 'lock-export', 'quiet-draft'))
    require(ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) == 0, 'cannot own fixture descendants')
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, F['SHARED']['interrupt'])
    with tempfile.TemporaryDirectory(prefix='l-') as root:
        d = F['Desktop'](Path(root), a.evidence.resolve(), a)
        with contextlib.ExitStack() as stack:
            stack.callback(P['reap'])
            shown = run(d, stack, a)
    F['SHARED']['checkpoint']()
    require(not Path(root).exists() and not P['descendants'](os.getpid()), 'fixture survived teardown')
    receipt(d, 'teardown', runtime_removed=True, fixture_descendants=0)
    if not shown:
        print('FAIL: open Library did not reflect ' + a.case, file=sys.stderr)
        return 2
    print('PASS: ' + a.case + ' preserved the draft identity and confirmed wallpaper')
    return 0


if __name__ == '__main__':
    sys.exit(main())

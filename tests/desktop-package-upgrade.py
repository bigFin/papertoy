#!/usr/bin/env python3
"""Exercise a real flake profile upgrade and rollback in a disposable desktop.

Supply the complete source flakes and independently built .#desktop outputs for
A (pre-overrides) and B (overrides). Nothing is installed to the user's profile.
"""
import argparse
import contextlib
import ctypes
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import signal
import subprocess as sp
import tempfile
import tomllib

P = runpy.run_path(str(Path(__file__).with_name('desktop-package.py')))
O = runpy.run_path(str(Path(__file__).with_name('desktop-overrides.py')))
F, A, S = (P[k] for k in ('F', 'A', 'S'))
require, until, receipt, live = (F[k] for k in ('require', 'until', 'receipt', 'live'))
MAIN, PEER = F['TARGET'], F['PEER']
APP = P['APP']
ENTRY = Path('share/applications') / (APP + '.desktop')
CLI = Path('bin/papertoy-desktop')
SHADER = '''void mainImage(out vec4 c, in vec2 p) {
    vec2 s = iResolution.xy;
    c = all(equal(s,vec2(1280,800))) ? vec4(0.,1.,1.,1.) :
        all(equal(s,vec2(640,480))) ? vec4(1.,0.,1.,1.) :
        all(equal(s,vec2(321,181))) ? vec4(1.,1.,0.,1.) : vec4(1.,0.,0.,1.);
}
'''


def buffers(d, start):
    # The installed controller consumes its child's stderr. Observe the private
    # compositor instead, from just before this launch (not previous clients).
    def sample():
        with (d.logs / 'sway.log').open('rb') as f:
            f.seek(start)
            text = f.read().decode(errors='replace')
        names = dict(re.findall(r'(wl_output[#@]\d+)\.name\("([^"]+)"\)', text))
        layers = re.findall(r'get_layer_surface\(new id zwlr_layer_surface_v1[#@]\d+, (wl_surface[#@]\d+), (wl_output[#@]\d+), 0, "papertoy"\)', text)
        dims = {b: [int(w), int(h)] for b, w, h in re.findall(
            r'create_buffer\(new id (wl_buffer[#@]\d+), \d+, (\d+), (\d+),', text)}
        result = {}
        for surf, out in layers:
            attached = re.findall(re.escape(surf) + r'\.attach\((wl_buffer[#@]\d+)', text)
            if not attached or not all(b in dims for b in attached):
                return
            result[names[out]] = sorted(set(tuple(dims[b]) for b in attached))
        if set(result) == {MAIN, PEER}:
            require(result == {MAIN: [(1280, 800)], PEER: [(321, 181)]}, str(result))
            (d.logs / 'B-buffer-observation.log').write_text(text)
            return result
    receipt(d, 'attached buffers on restored B', sizes=until('both layer attachments', sample))


def run(d, stack):
    args = d.args
    profile, channel = d.root / 'profile', d.root / 'channel'
    nix = shutil.which('nix')
    def command(*items):
        cmd = [nix, 'profile', items[0], '--offline', '--profile', str(profile), *items[1:]]
        proc = sp.run(cmd, capture_output=True, text=True, timeout=90)
        receipt(d, 'nix', argv=cmd, exit=proc.returncode, stdout=proc.stdout, stderr=proc.stderr)
        proc.check_returncode()
        return proc.stdout

    def installed(stage, package):
        manifest = json.loads(command('list', '--json'))['elements']
        (element,) = manifest.values()
        require(element['storePaths'] == [str(package)] and element['active'], str(element))
        for path in (ENTRY, CLI):
            require((profile / path).resolve(strict=True) == package / path, str(path))
        require(f'Exec={package / CLI}\n' in (profile / ENTRY).read_text(), 'wrong desktop launcher')
        generation = (os.readlink(profile), str(profile.resolve(strict=True)))
        receipt(d, stage, package=str(package), generation=generation)
        return generation

    def executables(pkg):
        refs = sp.check_output(['nix-store', '--query', '--references', str(pkg)], text=True).splitlines()
        def unique(binname):
            (path,) = [p for ref in refs if (p := Path(ref) / 'bin' / binname).is_file()]
            return path
        return unique('papertoy-companion'), unique('papertoy')

    a, b = args.package_a, args.package_b
    ea, eb = executables(a), executables(b)
    require(a != b and all(x != y for x, y in zip(ea, eb)), 'not two distinct installed packages and binaries')
    shutil.copytree(args.source_a, channel, symlinks=True)
    command('add', 'path:' + str(channel) + '#desktop')
    ga = installed('installed A', a)
    d.env['XDG_DATA_DIRS'] = str(profile / 'share')
    d.env['WAYLAND_DEBUG'] = 'server'
    F['start'](d, stack)
    del d.env['WAYLAND_DEBUG']
    conf = d.config / 'pipewire/pipewire.conf.d/99-synthetic.conf'
    conf.parent.mkdir(parents=True)
    conf.write_text('context.spa-libs = { audiotestsrc = audiotestsrc/libspa-audiotestsrc }')
    receipt(d, 'private audio', devices=A['private_audio'](d, stack))
    stack.enter_context(A['watch'](d, 'off-throughout', silent=True))
    library = Path(d.env['XDG_DATA_HOME']) / 'papertoy/shaders'
    library.mkdir(parents=True)
    shader = library / 'Magenta.glsl'
    shader.write_text(SHADER)
    saved = d.config / 'papertoy/launcher.toml'
    empty = d.root / 'empty-bin'
    empty.mkdir()
    pids = []

    def launch(label, exes):
        env = dict(PATH=str(empty), **F['renderer_env'](d))
        if args.vulkan_icd:
            env['VK_DRIVER_FILES'] = str(args.vulkan_icd)

        launcher = stack.enter_context(d.process(label, shutil.which('gtk-launch'), APP, extra=env, service=False))
        require(launcher.wait(timeout=8) == 0, 'gtk-launch failed')
        window = F['window'](d)
        pid = window['pid']
        require(window['app_id'] == APP and pid in P['descendants'](os.getpid()) and
                Path(f'/proc/{pid}/exe').resolve() == exes[0], 'unexpected controller')
        argv = Path(f'/proc/{pid}/cmdline').read_bytes().rstrip(b'\0').split(b'\0')
        require(argv[1:] == [b'--renderer', os.fsencode(exes[1])] and
                b'PATH='+os.fsencode(empty) in Path(f'/proc/{pid}/environ').read_bytes().split(b'\0'), str(argv))
        for cmd in ('resize set 900 650', 'move position center'):
            F['sway'](d, f'[con_id={window["id"]}]', *cmd.split())
        pids.append(pid)
        receipt(d, label, app_id=APP, controller=str(exes[0]), pid=pid, renderer=str(exes[1]), path=str(empty))
        return pid

    def render(label, owner, exes, custom):
        expected = ['--all-displays', *(['--render-override', f'321x181::{PEER}'] if custom else []), '--no-audio']
        def probe():
            found = [p for p in P['direct'](owner) if Path(f'/proc/{p}/exe').resolve() == exes[1].with_name('.papertoy-wrapped')]
            require(len(found) <= 1, 'multiple renderer children')
            if found:
                pid, = found
                argv = list(map(os.fsdecode, Path(f'/proc/{pid}/cmdline').read_bytes().rstrip(b'\0').split(b'\0')))
                require(argv[1:-1] == expected, str(argv))
                return pid, argv
        F['pixels'](d, label+'-main', MAIN, (0, 255, 255), corners_only=True)
        F['pixels'](d, label+'-peer', PEER, (255, 255, 0) if custom else (255, 0, 255))
        pid, argv = until('actual renderer', probe)
        pids.append(pid)
        receipt(d, label+'-renderer', owner=owner, pid=pid, executable=os.readlink(f'/proc/{pid}/exe'), argv=argv)
        return pid

    def quit(owner, child=None):
        F['push'](d, 'quit-'+str(owner), 'Quit Papertoy Desktop')
        until('quit', lambda: not live(owner) and (not child or not live(child)) and not F['toplevels'](d))

    def snapshot(label, rev, custom):
        raw = saved.read_bytes()
        want: dict[str, object] = dict(shader_path=str(shader), shader_source=SHADER, selected_output={'policy': 'all'})
        if custom:
            want['overrides'] = {PEER: {'resolution': [321, 181]}}
        require(tomllib.loads(raw.decode()) == dict(version=1, revision=rev, last_confirmed=want), str(raw))
        (d.logs / (label + '.toml')).write_bytes(raw)
        receipt(d, label, revision=rev, sha256=S['digest'](raw))
        return raw

    owner = launch('A-fresh', ea)
    S['status'](d, 'A-idle', 'Choose a shader')
    def all_button():
        for mask in (False, True):
            for line in F['read_ui'](d, 'A-all', mask):
                if [w['text'].lower() for w in line] in (['all', 'displays'], ['al', 'displays']):
                    w = line[-1]
                    return int(w['left'])+int(w['width'])//2, int(w['top'])+int(w['height'])//2
    F['click'](d, *until('All Displays control', all_button))
    F['push'](d, 'A-apply', 'Apply wallpaper')
    child = render('A-save', owner, ea, False)
    old = snapshot('A-confirmed', 1, False)
    quit(owner, child)
    shutil.rmtree(channel)  # private mutable path flake; the profile itself stays installed
    shutil.copytree(args.source_b, channel, symlinks=True)
    command('upgrade', '--all')
    gb = installed('upgraded B', b)
    require(ga[0] != gb[0] and ga[1] != gb[1], 'upgrade did not change generation and store path')
    owner = launch('B-restore-A', eb)
    before = render('B-reads-A', owner, eb, False)
    require(saved.read_bytes() == old, 'upgrade altered A settings')
    F['push'](d, 'B-overrides', 'Overrides')
    F['push'](d, 'B-peer', PEER)
    F['push'](d, 'B-custom', 'Custom')
    O['field'](d, 'Custom', '321x181')
    require(saved.read_bytes() == old, 'draft wrote settings')
    F['push'](d, 'B-apply', 'Apply wallpaper')
    child = render('B-sparse', owner, eb, True)
    require(not live(before), 'replaced renderer still running')
    new = snapshot('B-confirmed', 2, True)
    quit(owner, child)
    start = (d.logs / 'sway.log').stat().st_size
    owner = launch('B-reopen', eb)
    buffers(d, start)
    child = render('B-reads-B', owner, eb, True)
    quit(owner, child)
    require(saved.read_bytes() == new, 'B restore rewrote its profile')

    command('rollback')
    require(installed('rolled back A', a) == ga, 'not the original exact generation')
    watch = S['no_writes'](saved.parent, stack)
    owner = launch('A-on-B', ea)
    S['status'](d, 'A-recovery', 'Recovery needed')
    require('unknown field `overrides`' in (d.logs / 'A-on-B.log').read_text(), 'unrelated recovery reason')
    require(not P['direct'](owner), 'old app started a renderer with incompatible B settings')
    quit(owner)
    require(saved.read_bytes() == new, 'rollback damaged B settings')
    watch()
    # Operator recovery, not an app migration. Move the original B file aside;
    # explicitly copy the independently saved A snapshot, no edits to either.
    retained = saved.with_name('launcher.B-preserved.toml')
    saved.rename(retained)
    shutil.copyfile(d.logs / 'A-confirmed.toml', saved)
    owner = launch('A-on-A', ea)
    child = render('rollback-A-reads-A', owner, ea, False)
    quit(owner, child)
    command('remove', '--all')
    require(not json.loads(command('list', '--json'))['elements'] and not (profile / ENTRY).exists()
            and not (profile / CLI).exists(), 'failed to uninstall')
    require(saved.read_bytes() == old and retained.read_bytes() == new and shader.read_text() == SHADER,
            'uninstall changed user files')
    receipt(d, 'uninstalled; both exact user snapshots retained', a=S['digest'](saved.read_bytes()),
            b=S['digest'](retained.read_bytes()), shader=S['digest'](shader.read_bytes()))
    return pids + [p.pid for p in d.children.values()]


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ('source-a', 'source-b', 'package-a', 'package-b', 'egl-vendor', 'vulkan-icd'):
        p.add_argument('--'+name, required=name.startswith(('source-', 'package-')),
                       type=lambda s: Path(s).resolve(strict=True))
    p.add_argument('--evidence', type=Path, required=True)
    args = p.parse_args()
    args.with_tray = False
    logs = args.evidence.resolve()
    logs.mkdir(parents=True, exist_ok=False)
    require(ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) == 0, 'cannot claim detached children')
    with tempfile.TemporaryDirectory(prefix='pu-') as tmp, contextlib.ExitStack() as stack:
        stack.callback(P['reap'])
        d = F['Desktop'](Path(tmp), logs, args)
        pids = run(d, stack)
    F['SHARED']['checkpoint']()
    require(not any(map(live, pids)) and not Path(tmp).exists(), 'fixture leaked')
    receipt(d, 'PASS: package upgrade and rollback', stopped=pids, runtime_removed=True)


if __name__ == '__main__':
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, F['SHARED']['interrupt'])
    main()

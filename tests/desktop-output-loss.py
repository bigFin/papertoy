#!/usr/bin/env python3
"""Lose a confirmed, named target during shader Apply, or unplug every fixture output.

Run with the desktop-session.py executable/driver flags and a fresh --evidence DIR.
Uses private Sway, real Settings controls, native EGL, and audio-privacy.py's private graph.
No physical monitors, live desktop settings, or host audio services are used.
"""
import argparse
import contextlib
import json
import os
from pathlib import Path
import re
import runpy
import signal
import subprocess as sp
import sys
import tempfile
import tomllib


S = runpy.run_path(str(Path(__file__).with_name('desktop-session.py')))
A = runpy.run_path(str(Path(__file__).with_name('audio-privacy.py')))
F, M = S['F'], S['M']
MAIN, TARGET = S['DISPLAY'], S['PEER']
require, until, receipt, sway, live = (S[k] for k in ('require', 'until', 'receipt', 'sway', 'live'))


def topology(d, label, wanted):
    # get_tree can retain Sway's __i3 scratch/fallback output even with no
    # wl_output. Check both the enabled test connectors and what clients see.
    rows = json.loads(d.run('swaymsg', '-rt', 'get_outputs'))
    require({o['name'] for o in rows if o['active']} == wanted, f'wrong enabled outputs: {rows}')
    tree = json.loads(d.run('swaymsg', '-rt', 'get_tree'))
    probe = sp.run(['grim', '-o', 'PT-NO-SUCH-OUTPUT', '-t', 'ppm', '-'], cwd=d.cwd,
                   env={**d.env, 'WAYLAND_DEBUG': 'client'}, capture_output=True, timeout=4)
    log = probe.stderr.decode(errors='replace')
    (d.logs / (label+'-registry.log')).write_text(log)
    advertised = set(re.findall(r'wl_output[#@]\d+\.name\("([^"]+)"\)', log))
    require(probe.returncode != 0 and advertised == wanted and
            ('unknown output' in log if wanted else 'no wl_output' in log), f'wrong client registry: {log[-800:]}')
    receipt(d, label, connectors={o['name']:o['active'] for o in rows}, wl_outputs=sorted(advertised),
            tree_outputs=[n['name'] for n in tree['nodes'] if n['type'] == 'output'])


def gate(s):
    d = s.d
    so = d.root / 'swap.so'
    sp.run(['cc', '-shared', '-nostdlib', '-fPIC', '-x', 'c', '-', '-o', so], input=M['GATE'].encode(), check=True)
    fds = []
    for name in ('at-swap', 'release-swap'):
        os.mkfifo(d.root / name, 0o600)
        fd = os.open(d.root / name, os.O_RDWR)
        s.stack.callback(os.close, fd)
        fds.append(fd)
    # Install the barrier only in the first owned renderer. Its PID, stdout,
    # stderr, managed control channel, and the real driver's return are intact.
    journal = s.proxy.with_suffix('.exec')
    s.proxy.rename(journal)
    s.proxy.write_text(f'''#!{sys.executable}
import os,sys
from pathlib import Path
if not Path({str(s.journal)!r}).exists():
    for var,name in [('PT_GATE_NOTIFY','at-swap'),('PT_GATE_RELEASE','release-swap')]:
        fd=os.open(Path({str(d.root)!r}) / name,os.O_RDWR); os.set_inheritable(fd,True); os.environ[var]=str(fd)
    os.environ['LD_PRELOAD']={str(so)!r}
os.execv({str(journal)!r},[{str(journal)!r},*sys.argv[1:]])
''')
    s.proxy.chmod(0o700)
    return fds


def named_wait(words):
    return re.search(r'waiting for display:?\s+' + re.escape(TARGET) + r'\b', words, re.I) is not None


def settled_status(d, label):
    # Accept failure states for observation so a RED still exercises recovery.
    def read():
        for mask in (False, True):
            words = ' '.join(w['text'] for line in F['read_ui'](d, label, mask) for w in line)
            # A newly moved Settings window can yield a partially redrawn or
            # poorly thresholded frame. Require the name in the status itself,
            # not a separate draft/selector label somewhere in the screenshot.
            if named_wait(words) or any(p in words.casefold() for p in ('renderer stopped', 'confirmed cyan', 'needs attention')):
                return words
    words = until('visible settled output-loss status', read)
    receipt(d, label, text=words)
    return words


def saved_barrier(s):
    """Hold the controller after real directory fsync, before FINALIZE."""
    d = s.d
    so = d.root / 'saved.so'
    code = r'''
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdlib.h>
#include <unistd.h>
int fsync(int fd) {
    int (*real)(int) = dlsym(RTLD_NEXT, "fsync");
    int rc = real(fd);
    if (!rc && faccessat(fd, ".gate-after-save", F_OK, 0) == 0) {
        int n = open(getenv("PT_SAVED"), O_WRONLY), r = open(getenv("PT_RESUME"), O_RDONLY);
        char c = 'S';
        if (write(n, &c, 1) != 1 || read(r, &c, 1) != 1) _exit(98);
        close(n); close(r);
    }
    return rc;
}
'''
    sp.run(['cc', '-shared', '-nostdlib', '-fPIC', '-x', 'c', '-', '-o', so], input=code.encode(), check=True)
    env = {'LD_PRELOAD': str(so)}
    fds = []
    for key in ('PT_SAVED', 'PT_RESUME'):
        path = d.root / key
        os.mkfifo(path, 0o600)
        env[key] = str(path)
        fd = os.open(path, os.O_RDWR)
        s.stack.callback(os.close, fd)
        fds.append(fd)
    return env, fds


def exercise(s, case, app_pids):
    d = s.d
    barrier = gate(s) if case == 'apply' else None
    cyan = s.library / 'Cyan.glsl'
    cyan.write_bytes(s.cyan)
    bare = {o: F['pixels'](d, 'bare-'+o, o) for o in (MAIN, TARGET)}
    require(not set(bare.values()).intersection(F['COLORS'].values()), 'ambiguous bare wallpaper')
    disk_barrier = None
    if case == 'after-save':
        env, disk_barrier = saved_barrier(s)
        app = s.stack.enter_context(d.process('controller', d.args.companion, '--output', MAIN,
                                              '--renderer', s.proxy, service=False, extra=env))
        s.window(app.pid)
    else:
        app = s.launch('controller', MAIN)
    app_pids.append(app.pid)
    S['status'](d, 'idle', 'Choose a shader')
    s.press('target', TARGET)
    s.press('seed', 'Magenta')
    s.press('apply-seed', 'Apply wallpaper')
    S['status'](d, 'confirmed', 'Confirmed Magenta')
    saved = s.verify_profile(TARGET, s.original)
    first, = s.rows()
    s.verify_exec(first, app, TARGET, s.original)
    F['pixels'](d, 'confirmed-pixels', TARGET, F['COLORS']['Magenta'])
    F['pixels'](d, 'confirmed-no-fallback', MAIN, bare[MAIN], corners_only=True)
    s.source.unlink()  # Recovery cannot reread Magenta's provenance.
    no_write = None if disk_barrier is not None else S['no_writes'](s.dir, s.stack)
    if barrier is not None:
        rx, tx = barrier
        s.press('candidate', 'Cyan')
        s.press('apply-candidate', 'Apply wallpaper')
        require(M['read_exact'](rx, 1, 'first native cyan EGL swap') == b'C', 'bad gate marker')
        F['pixels'](d, 'trial-held-old-pixels', TARGET, F['COLORS']['Magenta'])
        require(s.rows() == [first] and live(first['pid']) and s.profile.read_bytes() == saved,
                'candidate confirmed or child changed before swap')
        cyan.unlink()
        sway(d, 'output', TARGET, 'disable')
        topology(d, 'absent-at-swap', {MAIN})
        os.write(tx, b'G')
    elif disk_barrier is not None:
        synced, resume = disk_barrier
        (s.dir / '.gate-after-save').touch()
        s.press('candidate', 'Cyan')
        s.press('apply-candidate', 'Apply wallpaper')
        require(M['read_exact'](synced, 1, 'candidate directory fsync') == b'S', 'bad save gate')
        saved = s.profile.read_bytes()
        require(tomllib.loads(saved.decode()) == {'version': 1, 'revision': 2, 'last_confirmed': {
            'shader_path': str(cyan), 'selected_output': TARGET, 'shader_source': s.cyan.decode()}}, 'wrong disk decision')
        F['pixels'](d, 'confirmed-before-finalize', TARGET, F['COLORS']['Cyan'])
        receipt(d, 'directory synced before FINALIZE', revision=2, sha256=S['digest'](saved))
        no_write = S['no_writes'](s.dir, s.stack)
        cyan.unlink()
        sway(d, 'output', TARGET, 'disable')
        topology(d, 'absent-after-save', {MAIN})
        until('target retired before FINALIZE', lambda: not live(first['pid']))
        os.write(resume, b'G')
    else:
        # Drop the unassigned display first: the second transition removes the
        # last real wl_output, and the controller has no visible Settings window.
        sway(d, 'output', MAIN, 'disable')
        topology(d, 'last-connector', {TARGET})
        sway(d, 'output', TARGET, 'disable')
        topology(d, 'all-absent', set())
    until('lost renderer retired', lambda: not live(first['pid']))
    if case == 'all-outputs':
        require(app.poll() is None, 'controller died with its last output')
        sway(d, 'output', MAIN, 'enable')
        topology(d, 'unassigned-only', {MAIN})
    # Sway may move workspaces during loss. Move the actual Settings window
    # back to MAIN, without relaunching/activating the app or selecting a target.
    n, = F['toplevels'](d)
    sway(d, f'[con_id={n["id"]}]', 'move', 'container', 'to', 'output', MAIN)
    sway(d, f'[con_id={n["id"]}]', 'focus')
    s.window(app.pid)
    words = settled_status(d, 'absent-status')
    F['pixels'](d, 'absent-no-fallback', MAIN, bare[MAIN], corners_only=True)
    failures = []
    def check(ok, reason):
        if not ok:
            failures.append(reason)
    check(named_wait(words),
          'missing named Waiting for display status')
    def profile(label):
        raw = s.profile.read_bytes()
        (d.logs / (label+'.toml')).write_bytes(raw)
        receipt(d, label, same=raw == saved, sha256=S['digest'](raw))
        check(raw == saved, label + ': changed last confirmed bytes')
    profile('absent-profile')
    require(s.rows() == [first] and app.poll() is None, 'unexpected renderer relaunch/controller exit before Retry')
    sway(d, 'output', TARGET, 'enable')
    topology(d, 'exact-connector-returned', {MAIN, TARGET})
    F['pixels'](d, 'returned-before-retry', TARGET, bare[TARGET])
    require(s.rows() == [first], 'auto-launched before explicit Retry')
    s.press('retry', 'Retry')
    until('new owned child', lambda: len(s.rows()) >= 2)
    restored = until('restored wallpaper pixels', lambda: painted(d, bare[TARGET]))
    _, second = s.rows()
    require(live(second['pid']) and not live(first['pid']), 'stale or missing restored renderer')
    s.verify_exec(second, app, TARGET, s.original if restored == F['COLORS']['Magenta'] else s.cyan)
    F['pixels'](d, 'restored-no-fallback', MAIN, bare[MAIN], corners_only=True)
    receipt(d, 'Retry recovered', pid=second['pid'], color=restored, source=second['source'], original_missing=not s.source.exists())
    expected = 'Cyan' if case == 'after-save' else 'Magenta'
    check(restored == F['COLORS'][expected] and second['source'] == S['digest'](s.cyan if expected == 'Cyan' else s.original),
          f'Retry did not restore confirmed {expected}')
    profile('retry-profile')
    s.quit('quit', app)
    F['pixels'](d, 'quit-target-bare', TARGET, bare[TARGET])
    # The only layer-shell client in this desktop is the real renderer.
    # Each of the two measured wallpaper generations requests a specific
    # wl_output; a short-lived fallback between screencopies would need a
    # third layer request. A NULL (compositor-selected) target is not valid.
    requests = [l for l in (d.logs / 'sway.log').read_text(errors='replace').splitlines()
                if '.get_layer_surface(' in l]
    receipt(d, 'complete compositor layer history', requests=requests)
    check(len(requests) == 2 and all(re.search(r'wl_surface[#@]\d+, wl_output[#@]\d+, \d+, "papertoy"', l)
                                    for l in requests), 'extra wallpaper surface or implicit layer target')
    try:
        assert no_write is not None
        no_write()
    except F['Failure'] as e:
        (d.logs / 'unexpected-profile-writes.txt').write_text(str(e))
        failures.append('profile directory was modified after seed confirmation')
    return failures


def painted(d, bare):
    # The output not containing Settings should be uniform once restored. A
    # baseline can wrongly paint Cyan; record it rather than waiting for Magenta.
    w, h, data, _ = F['frame'](d, TARGET)
    i = 3*((h//2)*w+w//2)
    rgb = tuple(data[i:i+3])
    if rgb != bare:
        return F['pixels'](d, 'restored-pixels', TARGET, rgb)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for k in ('renderer','companion','egl-vendor','vulkan-icd'):
        p.add_argument('--'+k, type=lambda s: Path(s).resolve(strict=True), required=k in ('renderer','companion'))
    p.add_argument('--evidence', type=Path, required=True)
    p.add_argument('--case', choices=('apply','all-outputs','after-save','both'), default='both',
                   help='both = in-flight Apply and idle all-outputs loss; after-save separately tests a committed decision')
    args = p.parse_args()
    logs = args.evidence.resolve()
    logs.mkdir(mode=0o700, parents=True, exist_ok=False)
    args.with_tray = False
    failures = []
    for case in (('apply', 'all-outputs') if args.case == 'both' else (args.case,)):
        dest = logs / case
        dest.mkdir()
        pids = []
        with tempfile.TemporaryDirectory(prefix='pt-') as tmp:
            d = F['Desktop'](Path(tmp), dest, args)
            inputs = {k:v for k,v in vars(args).items() if isinstance(v,Path) and k != 'evidence'}
            wrapped = args.renderer.with_name('.'+args.renderer.name+'-wrapped')
            if wrapped.is_file():
                inputs['unwrapped_renderer'] = wrapped
            receipt(d, 'inputs', runtime=tmp, inputs={k:{'path':str(v), 'sha256':S['digest'](v.read_bytes())} for k,v in inputs.items()})
            with contextlib.ExitStack() as stack:
                d.env['WAYLAND_DEBUG'] = 'server'
                F['start'](d, stack)
                del d.env['WAYLAND_DEBUG']
                conf = d.config / 'pipewire/pipewire.conf.d/99-synthetic.conf'
                conf.parent.mkdir(parents=True)
                conf.write_text('context.spa-libs = { audiotestsrc = audiotestsrc/libspa-audiotestsrc }')
                endpoints = A['private_audio'](d, stack)
                s = S['Session'](d, stack)
                with A['watch'](d, 'quiet', silent=True):
                    errors = exercise(s, case, pids)
                require(A['devices'](d) == endpoints and A['default_is'](d,'Sink',A['A']) and
                        A['default_is'](d,'Source',A['MIC']), 'private endpoints/defaults changed')
                receipt(d, 'private graph unchanged', endpoints=endpoints, capture_nodes=0, added_links=0)
                pids += [r['pid'] for r in s.rows()] + [p.pid for p in d.children.values()]
        F['SHARED']['checkpoint']()
        require(not any(map(live, pids)) and not Path(tmp).exists(), 'runtime or fixture process survived')
        receipt(d, 'FAIL' if errors else 'PASS', case=case, stopped=pids, runtime_removed=True, errors=errors)
        failures.extend(f'{case}: {e}' for e in errors)
    require(not failures, '; '.join(failures))


if __name__ == '__main__':
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, F['SHARED']['interrupt'])
    try:
        main()
    except (F['Failure'], A['Failure'], OSError, ValueError, sp.SubprocessError) as exc:
        F['SHARED']['checkpoint']()
        sys.exit(f'FAIL: {exc}')

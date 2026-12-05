#!/usr/bin/env python3
"""Rune → managed renderer → atomic profile, in a private Sway/bus/XDG session."""
import argparse
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import runpy
import select
import signal
import subprocess as sp
import sys
import tempfile
import tomllib

MANAGED = runpy.run_path(str(Path(__file__).with_name('managed-apply.py')))
F = MANAGED['F']
TARGET = F['TARGET']
until, require, receipt = (F[k] for k in ('until', 'require', 'receipt'))

# Only fail fsync on this controller's private profile directory, after rename.
# The renderer, temporary file fsync and compositor never use this fault.
SYNC_FAULT = r'''
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <unistd.h>
int fsync(int fd) {
    const char *marker = getenv("PT_FAIL_MARKER");
    if (marker && faccessat(fd, marker, F_OK, 0) == 0) { errno = EIO; return -1; }
    int (*real)(int) = dlsym(RTLD_NEXT, "fsync"); return real(fd);
}
'''


def run(d, stack):
    library = Path(d.env['XDG_DATA_HOME']) / 'papertoy/shaders'
    library.mkdir(parents=True)
    directory = d.config / 'papertoy'
    directory.mkdir(mode=0o700)
    profile = directory / 'launcher.toml'
    sources = {}
    for color in ('Magenta', 'Cyan'):
        sources[color] = (MANAGED['SPIKE'] / 'shaders' / (color + ' field.glsl')).read_bytes() + b'// exact bytes, including final spaces  \r\n'
        (library / (color + '.glsl')).write_bytes(sources[color])
    cyan = library / 'Cyan.glsl'
    gate = d.root / 'swap.so'
    sp.run(['cc', '-shared', '-nostdlib', '-fPIC', '-x', 'c', '-', '-o', gate], input=MANAGED['GATE'].encode(), check=True)
    fault = d.root / 'sync-fault.so'
    sp.run(['cc', '-shared', '-nostdlib', '-fPIC', '-x', 'c', '-', '-o', fault], input=SYNC_FAULT.encode(), check=True)
    # Only the first owned renderer uses the real EGL swap barrier.
    notify, release = (d.root / n for n in ('notify', 'release'))
    for path in (notify, release):
        os.mkfifo(path, 0o600)
    journal = d.logs / 'children.jsonl'
    proxy = d.root / 'renderer with spaces'
    proxy.write_text(f'''#!{sys.executable}
import os, sys, json, hashlib
from pathlib import Path
first = not Path({str(journal)!r}).exists()
os.environ.pop('LD_PRELOAD', None)
source = next(Path(a) for a in sys.argv[1:] if a.endswith('.glsl'))
with open({str(journal)!r}, 'a') as f: print(json.dumps({{'pid':os.getpid(), 'args':sys.argv[1:], 'source_sha256':hashlib.sha256(source.read_bytes()).hexdigest()}}),file=f)
if any(a.startswith('--audio') or a in ('--pipeline','--demo') for a in sys.argv[1:]): sys.exit(70)
if first:
    for key,path in [('PT_GATE_NOTIFY',{str(notify)!r}),('PT_GATE_RELEASE',{str(release)!r})]:
        fd=os.open(path,os.O_RDWR); os.set_inheritable(fd,True); os.environ[key]=str(fd)
    os.environ['LD_PRELOAD']={str(gate)!r}
os.environ.update({F['renderer_env'](d)!r})
os.execv({str(d.args.renderer)!r},[{str(d.args.renderer)!r},*sys.argv[1:]])
''')
    proxy.chmod(0o700)
    rx, tx = os.open(notify, os.O_RDWR), os.open(release, os.O_RDWR)
    stack.callback(os.close, rx)
    stack.callback(os.close, tx)
    if d.args.vulkan_icd:
        d.env['VK_DRIVER_FILES'] = str(d.args.vulkan_icd)

    def launch(label, target=TARGET, extra_args=()):
        env = {'LD_PRELOAD': str(fault), 'PT_FAIL_MARKER': '.inject-failed-dir-sync'} if label == 'restored-controller' else {}
        p = stack.enter_context(d.process(label, d.args.companion, '--renderer', proxy, '--output', target, *extra_args, extra=env, service=False))
        n = F['window'](d)
        F['sway'](d, f'[con_id={n["id"]}]', 'resize', 'set', '900', '650')
        F['sway'](d, f'[con_id={n["id"]}]', 'move', 'position', 'center')
        return p

    def child(count):
        rows = [json.loads(line) for line in journal.read_text().splitlines()]
        require(len(rows) == count and F['live'](rows[-1]['pid']), f'unexpected child history: {rows}')
        return rows[-1]['pid']

    def pixels(label, color):
        F['pixels'](d, label, TARGET, F['COLORS'][color], corners_only=True)

    def verify(rev, color):
        raw = until('confirmed launcher.toml after real Apply', lambda: profile.exists() and profile.read_bytes())
        doc = tomllib.loads(raw.decode())
        require(doc == {'version': 1, 'revision': rev, 'last_confirmed': {'selected_output': TARGET,
                'shader_source': sources[color].decode(), 'shader_path': str(library / (color + '.glsl'))}}, f'unexpected profile: {doc}')
        (d.logs / f'profile-revision-{rev}.toml').write_bytes(raw)
        receipt(d, 'visible profile contents', revision=rev, shader=color, sha256=hashlib.sha256(raw).hexdigest())
        return raw

    def status(label, phrase):
        def visible():
            for mask in (False, True):
                words = ' '.join(w['text'] for line in F['read_ui'](d, label, mask) for w in line)
                if phrase.lower() in words.lower():
                    return words
        receipt(d, label, text=until(label, visible))

    press = lambda label, name: F['push'](d, label, name)
    app = launch('first-controller')
    status('ready-first-controller', 'Choose a shader')
    press('select-magenta', 'Magenta')
    require(not profile.exists() and not journal.exists(), 'selection had side effects')
    press('apply-magenta', 'Apply wallpaper')
    pixels('first-magenta', 'Magenta')
    old = verify(1, 'Magenta')
    pid = child(1)
    press('select-cyan', 'Cyan')
    cyan.unlink()
    press('apply-deleted', 'Apply wallpaper')
    status('missing-source', 'Cannot read')
    pixels('deleted-still-magenta', 'Magenta')
    require(profile.read_bytes() == old and child(1) == pid, 'missing source changed renderer/profile')
    cyan.write_bytes(b'not GLSL!\n')
    press('reject-cyan', 'Apply wallpaper')
    status('visible-rejection', 'syntax error')
    pixels('rejected-still-magenta', 'Magenta')
    require(profile.read_bytes() == old and child(1) == pid, 'rejection changed renderer/profile')
    cyan.write_bytes(sources['Cyan'])
    press('apply-cyan', 'Apply wallpaper')
    require(select.select([rx], [], [], 5)[0] and os.read(rx, 1) == b'C', 'candidate never reached EGL swap')
    pixels('held-still-magenta', 'Magenta')
    require(profile.read_bytes() == old, 'profile changed before first candidate swap')
    cyan.unlink()  # No caller may reopen the submitted file to persist or restore it.
    press('pending-select-magenta', 'Magenta')
    press('pending-second-apply', 'Apply wallpaper')
    os.write(tx, b'G')
    pixels('swapped-cyan', 'Cyan')
    status('confirmed-cyan', 'Confirmed Cyan')
    saved = verify(2, 'Cyan')
    require(child(1) == pid, 'successful switch restarted renderer')
    receipt(d, 'same owned renderer', pid=pid)
    press('quit', 'Quit Papertoy Desktop')
    until('clean quit', lambda: app.poll() == 0 and not F['live'](pid))
    restored = launch('restored-controller')
    pixels('restored-without-original', 'Cyan')
    new = child(2)
    require(json.loads(journal.read_text().splitlines()[-1])['source_sha256'] == hashlib.sha256(sources['Cyan']).hexdigest(), 'restore did not submit exact saved bytes')
    require(not cyan.exists() and saved == profile.read_bytes() and new != pid, 'restore rewrote provenance, revision or file')
    # Another cooperating writer advances the version under the directory lock.
    lock = os.open(directory, os.O_RDONLY)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        winner = saved.replace(b'revision = 2\n', b'revision = 3\n', 1)
        require(winner != saved, 'could not advance competing revision')
        with tempfile.NamedTemporaryFile(dir=directory, delete=False) as stage:
            stage.write(winner)
            stage.flush()
            os.fsync(stage.fileno())
        os.replace(stage.name, profile)
        os.fsync(lock)
    finally:
        os.close(lock)
    press('conflict-select', 'Magenta')
    press('conflict-apply', 'Apply wallpaper')
    status('conflict', 'Previous wallpaper restored')
    pixels('conflict-rolled-back', 'Cyan')
    require(profile.read_bytes() == winner and child(2) == new, 'conflict did not preserve winner and renderer')
    marker = directory / '.inject-failed-dir-sync'
    marker.touch()
    press('ambiguous-apply', 'Apply wallpaper')
    status('ambiguous-write', 'durability uncertain')
    uncertain = verify(4, 'Magenta')
    require(not F['live'](new), 'uncertain renderer still running')
    marker.unlink()
    press('retry-visible', 'Retry')
    pixels('restored-visible-revision', 'Magenta')
    new = child(3)
    require(profile.read_bytes() == uncertain, 'Retry made a second write')
    press('quit-restored', 'Quit Papertoy Desktop')
    until('clean restored quit', lambda: restored.poll() == 0 and not F['live'](new))
    # A nonexistent target is not permission to retarget onto HEADLESS-1.
    empty = d.root / 'absent-profile'
    missing = launch('absent-controller', 'PT-MISSING', ('--profile-dir', empty))
    status('ready-absent-controller', 'Choose a shader')
    press('absent-select', 'Magenta')
    press('absent-apply', 'Apply wallpaper')
    status('absent-pending', 'Waiting for display')
    (library / 'Magenta.glsl').unlink()
    press('absent-retry', 'Retry')
    status('absent-retained', 'Waiting for display')
    rows = [json.loads(line) for line in journal.read_text().splitlines()]
    require(len(rows) == 5 and all('PT-MISSING' in r['args'] and not F['live'](r['pid']) for r in rows[-2:]), 'retry lost missing target or kept a renderer')
    require(all(r['source_sha256'] == hashlib.sha256(sources['Magenta']).hexdigest() for r in rows[-2:]), 'retry lost original pending bytes')
    require(not (empty / 'launcher.toml').exists(), 'absent target confirmed on disk')
    press('absent-quit', 'Quit Papertoy Desktop')
    until('absent quit', lambda: missing.poll() == 0)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for k in ('renderer', 'companion', 'egl-vendor', 'vulkan-icd'):
        p.add_argument('--'+k, type=lambda s: Path(s).resolve(strict=True), required=k in ('renderer', 'companion'))
    p.add_argument('--evidence', type=Path, required=True)
    args = p.parse_args()
    args.with_tray = False
    args.evidence.mkdir(parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix='pt-') as tmp:
        d = F['Desktop'](Path(tmp), args.evidence.resolve(), args)
        receipt(d, 'inputs', **{k: {'path': str(v), 'sha256': hashlib.sha256(v.read_bytes()).hexdigest()} for k,v in vars(args).items() if isinstance(v, Path) and k != 'evidence'})
        with contextlib.ExitStack() as stack:
            F['start'](d, stack)
            run(d, stack)
    F['SHARED']['checkpoint']()
    receipt(d, 'PASS: native transactional desktop', runtime_removed=not Path(tmp).exists())


if __name__ == '__main__':
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, F['SHARED']['interrupt'])
    try:
        main()
    except (F['Failure'], OSError, ValueError, sp.TimeoutExpired) as e:
        F['SHARED']['checkpoint']()
        sys.exit(f'FAIL: {e}')

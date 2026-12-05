#!/usr/bin/env python3
"""Phase 2 process-death/deadline gate; same private Wayland/XDG setup as desktop-transaction.py."""
import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import runpy
import select
import signal
import socket
import subprocess as sp
import sys
import tempfile
import time
import tomllib

M = runpy.run_path(str(Path(__file__).with_name('managed-apply.py')))
F = M['F']
require, until, receipt = (F[k] for k in ('require', 'until', 'receipt'))
TARGET, PEER = F['TARGET'], F['PEER']

# Block only the worker doing a real profile save. File fsync has completed before
# rename; directory fsync is entered after rename. SIGKILL is not power failure.
SAVE_GATE = r'''
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
int fsync(int fd) {
    int (*real)(int) = dlsym(RTLD_NEXT, "fsync");
    const char *dir = getenv("PT_PROFILE");
    char flag, link[64], path[4096];
    int marker;
    if (!dir || (marker = open(getenv("PT_MODE"), O_RDONLY)) < 0) return real(fd);
    int n = read(marker, &flag, 1); close(marker);
    snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    ssize_t len = readlink(link, path, sizeof path - 1);
    if (n != 1 || len < 0) return real(fd);
    path[len] = 0;
    if (flag == 'B' && !strncmp(path, dir, strlen(dir)) && !strncmp(path + strlen(dir), "/.launcher-", 11)) {
        int result = real(fd); if (result) return result;
    } else if (!(flag == 'A' && !strcmp(path, dir))) return real(fd);
    int notify = open(getenv("PT_SAVE_NOTIFY"), O_WRONLY);
    if (notify < 0 || write(notify, &flag, 1) != 1) _exit(98);
    for (;;) pause();
}
'''


def digest(data):
    return hashlib.sha256(data).hexdigest()


def run(d, stack):
    if d.args.vulkan_icd:
        d.env['VK_DRIVER_FILES'] = str(d.args.vulkan_icd)
    library = Path(d.env['XDG_DATA_HOME']) / 'papertoy/shaders'
    library.mkdir(parents=True)
    directory = d.config / 'papertoy'
    directory.mkdir(mode=0o700)
    profile = directory / 'launcher.toml'
    paths = {c: library / (c+'.glsl') for c in ('Magenta', 'Cyan')}
    sources = {c: (M['SPIKE'] / 'shaders' / (c+' field.glsl')).read_bytes() for c in paths}
    for c, p in paths.items():
        p.write_bytes(sources[c])
    for label, code in [('swap', M['GATE']), ('save', SAVE_GATE)]:
        sp.run(['cc', '-shared', '-nostdlib', '-fPIC', '-x', 'c', '-', '-o', d.root / (label+'.so')],
               input=code.encode(), check=True)
    fds = {}
    for name in ('before-swap', 'allow-swap', 'save-notify'):
        path = d.root / name
        os.mkfifo(path, 0o600)
        fds[name] = os.open(path, os.O_RDWR)
        stack.callback(os.close, fds[name])
    control = stack.enter_context(socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET))
    control.bind(str(d.root / 'relay'))
    control.listen(1)
    control.settimeout(5)
    marker = d.root / 'intercept-next'
    journal = d.logs / 'renderers.jsonl'
    shim = d.root / 'renderer'
    # No extra child or impersonated renderer: split the reply pipe, give its two
    # ends to the fixture, then exec the real renderer under the same PID/PDEATHSIG.
    shim.write_text(f'''#!{sys.executable}
import os, sys, socket, json, hashlib
from pathlib import Path
root = Path({str(d.root)!r})
assert len(sys.argv) == 5 and sys.argv[1:4] == ['--no-audio', '--output', {TARGET!r}]
source = Path(sys.argv[4]).read_bytes()
with open({str(journal)!r}, 'a') as f:
    print(json.dumps(dict(pid=os.getpid(), parent=os.getppid(), source=hashlib.sha256(source).hexdigest())), file=f)
os.environ.pop('LD_PRELOAD', None)
if (root/'intercept-next').exists():
    (root/'intercept-next').unlink()
    with socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET) as sock:
        sock.connect(str(root/'relay'))
        r,w=os.pipe(); socket.send_fds(sock,[b'P'],[r,1]); os.dup2(w,1); os.close(w); os.close(r)
    for env, name in [('PT_GATE_NOTIFY','before-swap'),('PT_GATE_RELEASE','allow-swap')]:
        fd=os.open(root/name,os.O_RDWR); os.set_inheritable(fd,True); os.environ[env]=str(fd)
    os.environ['LD_PRELOAD']=str(root/'swap.so')
os.environ.update({F['renderer_env'](d)!r})
os.execv({str(d.args.renderer)!r},[{str(d.args.renderer)!r},*sys.argv[1:]])
''')
    shim.chmod(0o700)
    bare = F['pixels'](d, 'bare', TARGET)
    sentinel = stack.enter_context(d.process('unowned', d.args.renderer, '--output', PEER, '--frame-rate', '8',
                                            F['shader'](d, 'sentinel'), extra=F['renderer_env'](d)))
    def peer(label):
        require(sentinel.poll() is None, 'unowned renderer was stopped')
        F['pixels'](d, label+'-peer', PEER, F['COLORS']['sentinel'])

    save_mode = d.root / 'save-mode'
    def launch(label):
        p = stack.enter_context(d.process(label, d.args.companion, '--renderer', shim, '--output', TARGET,
                 extra={'LD_PRELOAD': str(d.root / 'save.so'), 'PT_PROFILE': str(directory),
                        'PT_MODE': str(save_mode), 'PT_SAVE_NOTIFY': str(d.root/'save-notify')}, service=False))
        win = F['window'](d, p.pid)
        F['sway'](d, f'[con_id={win["id"]}]', 'resize', 'set', '900', '650')
        F['sway'](d, f'[con_id={win["id"]}]', 'move', 'position', 'center')
        return p

    def channel():
        conn, _ = control.accept()
        with conn:
            msg, ends, _, _ = socket.recv_fds(conn, 1, 2)
        for fd in ends:
            stack.callback(os.close, fd)
        require(msg == b'P' and len(ends) == 2, 'missing private pipe descriptors')
        return ends

    def record(ends, op):
        raw = M['read_exact'](ends[0], 16, 'real renderer reply')
        _, _, _, ident, _ = M['HEADER'].unpack(raw)
        require(raw == M['wire'](op, ident) and ((ident == 0) == (op == 0x80)), f'unexpected reply {raw.hex()}')
        return raw

    def rows():
        return [json.loads(s) for s in journal.read_text().splitlines()]

    def child(count, color):
        history = rows()
        require(len(history) == count and [r for r in history if F['live'](r['pid'])] == history[-1:]
                and history[-1]['parent'] == app.pid and history[-1]['source'] == digest(sources[color]),
                f'wrong child, owner or startup snapshot: {history}')
        return history[-1]['pid']

    def status(label, phrase):
        def text():
            for mask in (False, True):
                words = ' '.join(w['text'] for line in F['read_ui'](d, label, mask) for w in line)
                if phrase.lower() in words.lower():
                    return words
        receipt(d, label, text=until(phrase, text))

    def px(label, color):
        F['pixels'](d, label, TARGET, F['COLORS'].get(color, bare), corners_only=True)

    def press(label, text):
        F['push'](d, label, text)

    def verify(label, revision, color):
        raw = profile.read_bytes()
        (d.logs / (label+'.toml')).write_bytes(raw)
        doc = tomllib.loads(raw.decode())
        require(doc == {'version': 1, 'revision': revision, 'last_confirmed': dict(shader_path=str(paths[color]),
                shader_source=sources[color].decode(), selected_output=TARGET)}, f'{label}: unexpected profile {doc}')
        return raw

    def trial(ends, label):
        press(label+'-select', 'Cyan')
        press(label+'-apply', 'Apply wallpaper')
        require(M['read_exact'](fds['before-swap'], 1, 'first cyan swap') == b'C', 'swap gate marker')
        require(not select.select([ends[0]], [], [], 0)[0], 'ack preceded real EGL swap')
        px(label+'-held', 'Magenta')
        require(profile.read_bytes() == old, 'profile changed before swap')
        os.write(fds['allow-swap'], b'G')
        raw = record(ends, 0x81)
        px(label+'-trial', 'Cyan')
        return raw

    def stopped(label, pid, count, phrase='Renderer stopped'):
        status(label+'-status', phrase)
        px(label+'-bare', None)
        peer(label)
        # Cover several idle worker polls; explicit Retry, not a restart loop.
        time.sleep(.7)
        require(not F['live'](pid) and len(rows()) == count and app.poll() is None, 'child not retired once')
        observed = profile.read_bytes()
        (d.logs/(label+'-after.toml')).write_bytes(observed)
        require(observed == old, f'{label}: unconfirmed candidate replaced the last confirmed profile')
        receipt(d, label+'-retired', owned=pid, launches=count, sentinel=sentinel.pid, unchanged=digest(old))

    def retry(label, count, intercept=False):
        if intercept:
            marker.touch()
        press(label+'-retry', 'Retry')
        ends = channel() if intercept else None
        if ends:
            os.write(ends[1], record(ends, 0x80))
        status(label+'-restore', 'Restored Magenta')
        px(label+'-pixels', 'Magenta')
        require(profile.read_bytes() == old, 'Retry rewrote profile')
        return child(count, 'Magenta'), ends

    marker.touch()
    app = launch('controller')
    status('idle', 'Choose a shader')
    press('seed-select', 'Magenta')
    press('seed-apply', 'Apply wallpaper')
    ends = channel()
    os.write(ends[1], record(ends, 0x80))
    status('seed-confirmed', 'Confirmed Magenta')
    old = verify('old', 1, 'Magenta')
    pid = child(1, 'Magenta')
    paths['Magenta'].unlink()  # Every Retry and restart must use disk, never provenance.
    swapped = trial(ends, 'crash')
    # A zombie group leader in /proc can precede the exit of its GPU threads.
    # pidfd readiness establishes that the exact owned process is waitable.
    dead = os.pidfd_open(pid)
    try:
        signal.pidfd_send_signal(dead, signal.SIGKILL)
        require(select.select([dead], [], [], 4)[0], 'SIGKILL did not complete before reply delivery')
    finally:
        os.close(dead)
    # Its genuine reply has the current ID *and* phase but its producer is dead.
    with contextlib.suppress(BrokenPipeError):
        os.write(ends[1], swapped)
    receipt(d, 'delayed real swap from dead child', pid=pid, header=swapped.hex())
    stopped('crash', pid, 1)

    pid, ends = retry('after-crash', 2, True)
    assert ends is not None
    late = trial(ends, 'timeout')
    stopped('timeout', pid, 2, 'timed out')
    pid, newer = retry('after-timeout', 3, True)
    assert newer is not None
    current = trial(newer, 'newer')
    require(current != late, 'transaction ID unexpectedly reused')
    try:
        os.write(ends[1], late)
    except BrokenPipeError:
        receipt(d, 'retired pipe refuses late reply', old=late.hex(), current=current.hex(), new_pid=pid)
    else:
        raise F['Failure']('retired renderer pipe still had a reader')
    require(profile.read_bytes() == old, 'late reply saved newer pending candidate')
    # Correct ID, wrong phase: the APPLY must not treat FINALIZED as SWAPPED.
    _, _, _, ident, _ = M['HEADER'].unpack(current)
    os.write(newer[1], M['wire'](0x82, ident))
    stopped('wrong-phase', pid, 3, 'unexpected APPLY reply')
    pid, _ = retry('after-phase', 4)
    os.kill(pid, signal.SIGKILL)
    stopped('idle-crash', pid, 4)
    pid, _ = retry('after-idle', 5)

    for count, (flag, label, color, revision) in enumerate([
            ('B', 'before-rename', 'Magenta', 1), ('A', 'after-rename', 'Cyan', 2)], 6):
        save_mode.write_text(flag)
        press(label+'-select', 'Cyan')
        press(label+'-apply', 'Apply wallpaper')
        require(M['read_exact'](fds['save-notify'], 1, label) == flag.encode(), 'wrong save phase')
        px(label+'-trial', 'Cyan')
        visible = verify(label+'-held', revision, color)
        if flag == 'B':
            require(visible == old, 'old file changed pre-rename')
            stage, = directory.glob('.launcher-*')
            staged = tomllib.loads(stage.read_text())
            require(staged['revision'] == 2 and staged['last_confirmed']['shader_source'] == sources['Cyan'].decode(),
                    'did not interrupt a complete staged candidate')
        app.kill()
        require(app.wait(3) == -signal.SIGKILL, 'controller did not die by SIGKILL')
        until('orphan renderer terminated', lambda: not F['live'](pid))
        px(label+'-bare', None)
        peer(label)
        require(profile.read_bytes() == visible and len(rows()) == count-1, 'controller death rewrote/restarted')
        receipt(d, label+'-interrupted', controller=app.pid, owned=pid, launches=len(rows()), visible=digest(visible))
        save_mode.unlink()
        if flag == 'A':
            paths['Cyan'].unlink()
        app = launch(label+'-restart')
        status(label+'-restored', 'Restored '+color)
        px(label+'-restored-pixels', color)
        pid = child(count, color)
        require(profile.read_bytes() == visible, 'restart rewrote interrupted save')
    press('quit', 'Quit Papertoy Desktop')
    until('Quit', lambda: app.poll() == 0 and not F['live'](pid))
    peer('quit')
    return sentinel.pid


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ('renderer', 'companion', 'egl-vendor', 'vulkan-icd'):
        p.add_argument('--'+name, type=lambda s: Path(s).resolve(strict=True), required=name in ('renderer', 'companion'))
    p.add_argument('--evidence', required=True, type=Path)
    args = p.parse_args()
    args.evidence.mkdir(parents=True, exist_ok=False)
    args.with_tray = False
    with tempfile.TemporaryDirectory(prefix='pt-') as tmp:
        d = F['Desktop'](Path(tmp), args.evidence.resolve(), args)
        receipt(d, 'inputs', **{k: dict(path=str(v), sha256=digest(v.read_bytes())) for k,v in vars(args).items()
                               if isinstance(v, Path) and k != 'evidence'})
        with contextlib.ExitStack() as stack:
            F['start'](d, stack)
            sentinel = run(d, stack)
        require(not F['live'](sentinel), 'sentinel survived fixture teardown')
    F['SHARED']['checkpoint']()
    receipt(d, 'PASS: native recovery', runtime_removed=not Path(tmp).exists())


if __name__ == '__main__':
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, F['SHARED']['interrupt'])
    try:
        main()
    except (F['Failure'], OSError, ValueError, sp.SubprocessError) as e:
        F['SHARED']['checkpoint']()
        sys.exit(f'FAIL: {e}')

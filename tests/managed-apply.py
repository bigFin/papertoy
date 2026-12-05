#!/usr/bin/env python3
"""Native single-output renderer transaction test and version 1 wire contract.

The launcher sets PAPERTOY_MANAGED=1 on its own child, supplies one plain GLSL
startup file and exactly one named --output (or --all-displays; see managed-all.py), with anonymous pipes as stdin and
stdout. No socket, discovery or credentials. Logs/compiler details use stderr.
Both directions use a 16-byte header: ASCII PT, u8 version 1, u8 opcode,
nonzero u64 transaction ID (except startup and terminal events), u32 payload byte count;
all integers big endian. Only APPLY has a payload: 1..1048576 exact shader
bytes, not a pathname, no NUL or terminator. No newline, padding, or JSON.

Requests: 1 APPLY (new strictly increasing ID), 2 FINALIZE, 3 ROLLBACK (both
reuse the trial ID). Send the first APPLY after READY; await its reply before
deciding. One trial at once. Replies (zero payload) echo the ID: 0x80 READY
(ID 0, startup swap), 0x81 SWAPPED (successful EGL swap, NOT presentation),
0x82 FINALIZED (old shader released), 0x83 ROLLED_BACK (old shader swapped),
0x90 COMPILE_ERROR, 0x91 LINK_ERROR, 0x92 BUSY, 0x93 STALE_OR_NO_TRIAL,
0x94 INVALID_SOURCE. Rejected APPLY IDs are consumed. Only SWAPPED permits
FINALIZE. New output selection needs a new child. 0x95 WAITING_FOR_OUTPUT
(ID 0) followed by exit 3 means the named output was missing at startup;
keep the request pending. 0x96 OUTPUT_LOST (ID 0, also followed by exit 3)
means the previously bound target global was removed. It may arrive instead
of a transaction reply or while idle. Discard the trial; Retry reloads disk.
An exit code alone does not identify display loss. READY, SWAPPED and ROLLED_BACK
order their successful EGL swap before a wl_display sync on the same connection;
neither a physical presentation nor continued presence after that fence is implied.
EOF at a record boundary exits the owned child. Malformed/truncated
framing or other fatal error terminates the stream; never treat EOF as success.
Drain both stdout and stderr while the renderer runs; a full reply pipe is a
fatal control error rather than a reason to freeze rendering.
"""
import argparse
import contextlib
import hashlib
import os
from pathlib import Path
import runpy
import select
import signal
import struct
import subprocess as sp
import sys
import tempfile
import time

SPIKE = Path(__file__).resolve().parents[1] / 'spikes/001-desktop-handoff'
F = runpy.run_path(str(SPIKE / 'smoke.py'))
HEADER = struct.Struct('>2sBBQI')
TARGET = F['TARGET']
MAGENTA, CYAN = F['COLORS']['Magenta'], F['COLORS']['Cyan']

# Hold the FIRST cyan swap before its call to Mesa. This makes an ack-on-compile
# bug deterministic. The real EGL driver and subsequent compositor capture are
# still required; no production test hooks or synthesized renderer replies.
GATE = r'''
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdlib.h>
#include <unistd.h>
unsigned int eglSwapBuffers(void *display, void *surface) {
    static int seen;
    unsigned int (*swap)(void *, void *) = dlsym(RTLD_NEXT, "eglSwapBuffers");
    if (!seen) {
        void *(*proc)(const char *) = dlsym(RTLD_NEXT, "eglGetProcAddress");
        void (*pixel)(int,int,int,int,unsigned,unsigned,void *) = proc("glReadPixels");
        unsigned char rgb[4];
        pixel(5,5,1,1,0x1908,0x1401,rgb); /* RGBA, UNSIGNED_BYTE */
        if (rgb[0]==0 && rgb[1]==255 && rgb[2]==255) {
            seen=1;
            char c='C';
            if (write(atoi(getenv("PT_GATE_NOTIFY")), &c, 1)!=1 ||
                read(atoi(getenv("PT_GATE_RELEASE")), &c, 1)!=1) _exit(99);
        }
    }
    return swap(display, surface);
}
'''


def wire(op, ident, payload=b''):
    return HEADER.pack(b'PT', 1, op, ident, len(payload)) + payload


def read_exact(fd, n, label):
    answer = b''
    deadline = time.monotonic() + 4
    while len(answer) < n:
        F['SHARED']['checkpoint']()
        if not select.select([fd], [], [], max(0, deadline-time.monotonic()))[0]:
            raise F['Failure'](f'timed out awaiting {label}')
        part = os.read(fd, n-len(answer))
        if not part:
            raise F['Failure'](f'unexpected EOF awaiting {label}')
        answer += part
    return answer


def checked_shader(color):
    # Exercise configured buffer size, not logical output size. Also make a
    # missing indexed UBO on rollback observable instead of drawing a constant.
    source = (SPIKE / 'shaders' / (color + ' field.glsl')).read_bytes()
    return source.replace(b'fragColor =', b'if (any(notEqual(iResolution.xy, vec2(321,181))) || iFrameRate != 8.) { fragColor = vec4(1,0,0,1); return; }\n    fragColor =')


def run(d):
    initial = d.root / 'Magenta startup.glsl'
    initial.write_bytes(checked_shader('Magenta'))
    candidate = checked_shader('Cyan')
    gate = d.root / 'swap.so'
    sp.run(['cc', '-shared', '-nostdlib', '-fPIC', '-x', 'c', '-', '-o', gate], input=GATE.encode(), check=True)
    with contextlib.ExitStack() as stack:
        notify, notify_w = os.pipe()
        release_r, release = os.pipe()
        for fd in (notify, notify_w, release_r, release):
            stack.callback(os.close, fd)
        env = {**d.env, **F['renderer_env'](d), 'PAPERTOY_MANAGED': '1', 'LD_PRELOAD': str(gate),
               'PT_GATE_NOTIFY': str(notify_w), 'PT_GATE_RELEASE': str(release_r)}
        err = stack.enter_context((d.logs / 'renderer.log').open('wb'))
        p = sp.Popen([d.args.renderer, '--output', f'id={TARGET},resolution=321x181,frame-rate=8', initial],
                     cwd=d.cwd, env=env, stdin=sp.PIPE, stdout=sp.PIPE, stderr=err, bufsize=0,
                     pass_fds=(notify_w, release_r))
        tx, rx = p.stdin, p.stdout
        assert tx is not None and rx is not None
        def stop():
            p.kill()
            p.wait(timeout=3)
            tx.close()
            rx.close()
        stack.callback(stop)
        d.children['renderer'] = p
        stack.callback(d.children.pop, 'renderer')
        F['receipt'](d, 'managed child', pid=p.pid, renderer=str(d.args.renderer),
                     sha256=hashlib.sha256(d.args.renderer.read_bytes()).hexdigest())
        def reply(op, ident, label):
            record = read_exact(rx.fileno(), HEADER.size, label)
            F['require'](record == wire(op, ident), f'{label}: unexpected {record.hex()}')
            F['receipt'](d, label, pid=p.pid, reply=record.hex())
        def pixels(label, color):
            F['require'](p.poll() is None, f'renderer exited at {label}: {p.returncode}')
            F['pixels'](d, label, TARGET, color)
        pixels('startup-magenta', MAGENTA)
        reply(0x80, 0, 'READY')
        invalid = wire(1, 1, b'not valid GLSL!\n')
        tx.write(invalid[:5])  # A partial header must not change the wallpaper.
        pixels('partial-magenta', MAGENTA)
        tx.write(invalid[5:])
        reply(0x90, 1, 'COMPILE_ERROR')
        F['require'](b'Shader log:' in (d.logs / 'renderer.log').read_bytes(), 'missing driver diagnostic on stderr')
        pixels('invalid-retained', MAGENTA)
        transaction = wire(1, 2, candidate)
        tx.write(transaction[:-1])
        F['require'](not select.select([rx], [], [], .1)[0], 'reply to incomplete candidate')
        tx.write(transaction[-1:])
        read_exact(notify, 1, 'first cyan EGL swap gate')
        F['require'](not select.select([rx], [], [], .2)[0], 'trial ack preceded EGL swap')
        pixels('before-cyan-swap', MAGENTA)
        os.write(release, b'G')
        reply(0x81, 2, 'SWAPPED')
        pixels('cyan-trial', CYAN)
        tx.write(wire(1, 3, candidate) + wire(2, 1))
        reply(0x92, 3, 'BUSY')
        reply(0x93, 1, 'STALE_FINALIZE')
        tx.write(wire(3, 2))
        reply(0x83, 2, 'ROLLED_BACK')
        pixels('rollback-magenta', MAGENTA)
        tx.write(wire(1, 4, candidate))
        reply(0x81, 4, 'SWAPPED_AGAIN')
        tx.write(wire(2, 4))
        reply(0x82, 4, 'FINALIZED')
        tx.write(wire(3, 4))
        reply(0x93, 4, 'NO_TRIAL')
        tx.write(wire(1, 3, candidate))
        reply(0x93, 3, 'REPLAYED_APPLY')
        tx.write(wire(1, 5, b'bad\x00source'))
        reply(0x94, 5, 'INVALID_SOURCE')
        pixels('finalized-cyan', CYAN)
        tx.close()
        F['require'](p.wait(timeout=3) == 0 and rx.read() == b'', 'unclean controller EOF')

    missing = sp.run([d.args.renderer, '--output', 'ABSENT-OUTPUT', initial], cwd=d.cwd,
                     env={**d.env, **F['renderer_env'](d), 'PAPERTOY_MANAGED': '1'},
                     input=b'', capture_output=True, timeout=4)
    F['require'](missing.returncode == 3 and missing.stdout == wire(0x95, 0),
                 f'expected WAITING and exit 3, got {missing.returncode}, {missing.stdout!r}')
    F['receipt'](d, 'WAITING_FOR_OUTPUT', exit=missing.returncode, reply=missing.stdout.hex())

    for name, data, diagnostic in (
        ('oversize', HEADER.pack(b'PT', 1, 1, 1, 1048577), b'InvalidControlLength'),
        ('truncated', wire(1, 1, b'abc')[:-1], b'TruncatedControlRecord'),
        ('unknown-version', HEADER.pack(b'PT', 2, 1, 1, 1), b'InvalidControlHeader'),
    ):
        failed = sp.run([d.args.renderer, '--output', TARGET, initial], cwd=d.cwd,
                        env={**d.env, **F['renderer_env'](d), 'PAPERTOY_MANAGED': '1'},
                        input=data, capture_output=True, timeout=4)
        F['require'](failed.returncode != 0 and diagnostic in failed.stderr and
                     failed.stdout in (b'', wire(0x80, 0)), f'{name}: {failed}')
        F['receipt'](d, name, exit=failed.returncode, diagnostic=diagnostic.decode())


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--renderer', required=True, type=Path)
    parser.add_argument('--egl-vendor', type=Path)
    parser.add_argument('--evidence', type=Path)
    args = parser.parse_args()
    args.renderer = args.renderer.resolve(strict=True)
    args.with_tray, args.renderer_only = False, True
    logs = args.evidence or Path(tempfile.mkdtemp(prefix='managed-apply-'))
    if args.evidence:
        logs.mkdir(parents=True, exist_ok=False)
    print('Evidence:', logs, flush=True)
    with tempfile.TemporaryDirectory(prefix='pt-') as tmp, contextlib.ExitStack() as stack:
        d = F['Desktop'](Path(tmp), logs, args)
        F['start'](d, stack)
        run(d)
    F['SHARED']['checkpoint']()
    print('PASS managed renderer; private runtime removed', flush=True)


if __name__ == '__main__':
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, F['SHARED']['interrupt'])
    try:
        main()
    except (F['Failure'], OSError, sp.SubprocessError) as exc:
        sys.exit(f'FAIL: {exc}')

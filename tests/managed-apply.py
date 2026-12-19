#!/usr/bin/env python3
"""Native single-output renderer transaction test and version 1 wire contract.

The launcher sets PAPERTOY_MANAGED=1 on its own child, supplies one plain GLSL
startup file and exactly one named --output (or --all-displays; see managed-all.py), with anonymous pipes as stdin and
stdout. No socket, discovery or credentials. Logs/compiler details use stderr.
Both directions use a 16-byte header: ASCII PT, u8 version 1, u8 opcode,
nonzero u64 transaction ID (except startup and terminal events), u32 payload byte count;
all integers big endian. Without opt-ins only APPLY has a payload: 1..1048576 exact shader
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

Opt in to live render parameters with PAPERTOY_MANAGED_PARAMS=1 (PT1 or
PT2). READY_PARAMS (0x84) replaces READY. SET_PARAMS (4) takes a 12-byte
record and replies PARAMS_PREPARED (0x85), without changing the drawing
until FINALIZE. APPLY_WITH_PARAMS (5) prefixes the source with the same
record and follows APPLY's swap/decision rules. Both start new IDs; 0x97
means invalid params, 0x98 means reservation failure, never output loss.

With params enabled, PAPERTOY_MANAGED_METER=1 and desktop-only live capture
configured, READY_PARAMS_METER (0x86) replaces READY_PARAMS on PT1 and PT2.
The meter starts disabled. METER_ENABLE (6) and METER_DISABLE (8) are
idempotent and reply METER_ACK (0x87). METER_SAMPLE (7) replies METER_DATA
(0x88) with eight bytes (level, bass, mid, treble, beat, impact, energy,
active), or empty METER_UNAVAILABLE (0x89) when disabled, inactive, stale,
or within 100 ms of the last data reply. Meter commands have no payload and
use nonzero IDs independent of trial IDs. All meter replies echo the request
ID. Commands sent without negotiation or with invalid framing are fatal.
There are no unsolicited meter packets.
"""
import argparse
import contextlib
import hashlib
import os
from pathlib import Path
import select
import signal
import subprocess as sp
import sys
import tempfile

import wayland_fixture as fixture
from wayland_fixture import CYAN, HEADER, MAGENTA, TARGET, checked_shader, read_exact, wire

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


def live_params(d, initial, candidate):
    full = bytes.fromhex('016400000064008700640000')
    dim = bytes.fromhex('013200000064008700640000')
    env = {**d.env, **fixture.renderer_env(d), 'PAPERTOY_MANAGED': '1', 'PAPERTOY_MANAGED_PARAMS': '1'}
    with (d.logs / 'params.log').open('wb') as log, sp.Popen(
            [d.args.renderer, '--output', f'id={TARGET},resolution=321x181,frame-rate=8',
             '--no-audio', '--audio-reactive', initial], env=env, cwd=d.cwd,
            stdin=sp.PIPE, stdout=sp.PIPE, stderr=log) as proc:
        def request(op, seq, status, payload=b''):
            if op:
                proc.stdin.write(wire(op, seq, payload))
                proc.stdin.flush()
            record = read_exact(proc.stdout.fileno(), 16, hex(status))
            fixture.require(record == wire(status, seq), f'{seq} unexpected {record.hex()}')
        try:
            request(0, 0, 0x84)
            request(4, 1, 0x97, full[:2] + b'\x01' + full[3:])
            request(4, 1, 0x93, dim)
            request(5, 2, 0x97, full[:4] + b'\x05' + full[5:] + candidate)
            request(4, 3, 0x97, full[:-1] + b'\x01')
            request(4, 4, 0x85, dim)
            fixture.pixels(d, 'uncommitted', TARGET, MAGENTA)
            request(1, 5, 0x92, candidate)
            request(3, 4, 0x83)
            fixture.pixels(d, 'discarded', TARGET, MAGENTA)
            request(4, 6, 0x85, dim)
            request(2, 6, 0x82)
            fixture.pixels(d, 'dim', TARGET, (128, 0, 128))
            request(5, 7, 0x90, full + b'not GLSL')
            fixture.pixels(d, 'compile-retained', TARGET, (128, 0, 128))
            request(5, 8, 0x81, full + candidate)
            fixture.pixels(d, 'combined-trial', TARGET, CYAN)
            request(3, 8, 0x83)
            fixture.pixels(d, 'restored', TARGET, (128, 0, 128))
            request(1, 9, 0x81, candidate)
            fixture.pixels(d, 'apply-inherits', TARGET, (0, 128, 128))
            request(3, 9, 0x83)
            request(5, 10, 0x81, full + candidate.ljust(1024 * 1024))
            request(2, 10, 0x82)
            fixture.pixels(d, 'combined-final', TARGET, CYAN)
            proc.stdin.close()
            fixture.require(proc.wait(timeout=3) == 0, 'params child failed')
        finally:
            proc.kill()


def rollback_resize(d):
    # Only fail framebuffer creation after the recipe-free trial has drawn
    # at the new size. Restoring the parked recipe then requires a resize.
    shim = d.root / 'rollback.so'
    fail = d.root / 'fail-framebuffer'
    sp.run(['cc', '-shared', '-nostdlib', '-fPIC', '-x', 'c', '-', '-o', shim], check=True, input=b'''
        #define _GNU_SOURCE
        #include <dlfcn.h>
        #include <stdlib.h>
        #include <string.h>
        #include <unistd.h>
        static unsigned (*check)(unsigned);
        static unsigned status(unsigned target) {
            return access(getenv("PT_FAIL_FBO"), F_OK) == 0 ? 0x8CD6 : check(target);
        }
        void *eglGetProcAddress(const char *name) {
            void *(*get)(const char *) = dlsym(RTLD_NEXT,"eglGetProcAddress");
            void *p = get(name);
            if (!strcmp(name,"glCheckFramebufferStatus")) { check = p; return status; }
            return p;
        }
    ''')
    env = {**d.env, **fixture.renderer_env(d), 'PAPERTOY_MANAGED': '1', 'PAPERTOY_MANAGED_PARAMS': '1',
           'LD_PRELOAD': str(shim), 'PT_FAIL_FBO': str(fail)}
    initial = d.root / 'recipe.glsl'
    initial.write_text('void mainImage(out vec4 c,in vec2 p){ c=vec4(1,0,1,1); }')
    plain = bytes.fromhex('016400000064008700640000')
    trial = b'void mainImage(out vec4 c,in vec2 p){ c=iResolution.x==800. ? vec4(1,1,0,1) : vec4(0,1,1,1); }'
    replacement = b'void mainImage(out vec4 c,in vec2 p){ c=vec4(0,1,0,1); }'
    log_path = d.logs / 'rollback-resize.log'
    with log_path.open('wb') as log, sp.Popen(
            [d.args.renderer, '--output', TARGET, '--audio-reactive', '--audio-recipe', 'soft-glow', initial],
            env=env, cwd=d.cwd, stdin=sp.PIPE, stdout=sp.PIPE, stderr=log) as proc:
        def request(op, seq, status, payload=b''):
            if op:
                proc.stdin.write(wire(op, seq, payload))
                proc.stdin.flush()
            reply = read_exact(proc.stdout.fileno(), 16, f'rollback resize {status:#x}')
            fixture.require(reply == wire(status, seq), f'{seq} unexpected {reply.hex()}')
        try:
            request(0, 0, 0x84)
            fixture.pixels(d, 'recipe-startup', TARGET, MAGENTA)
            request(5, 1, 0x81, plain + trial)
            fixture.pixels(d, 'plain-trial', TARGET, CYAN)
            fixture.sway(d, 'output', TARGET, 'mode', '800x600')
            fixture.pixels(d, 'resized-trial', TARGET, (255, 255, 0))
            fail.touch()
            request(3, 1, 0x83)
            fixture.require('suspending wallpaper on ' + TARGET in log_path.read_text(), 'rollback did not suspend')
            request(3, 1, 0x93)
            request(4, 2, 0x98, plain)
            request(1, 3, 0x98, replacement)  # Inherits the still-unavailable recipe.
            request(5, 4, 0x81, plain + replacement)
            request(2, 4, 0x82)
            fixture.pixels(d, 'recovered-without-configure', TARGET, (0, 255, 0))
            proc.stdin.close()
            fixture.require(proc.wait(timeout=4) == 0, 'resumed PT1 renderer failed')
        finally:
            proc.kill()
    fixture.sway(d, 'output', TARGET, 'mode', '640x480')


def radial_geometry(d):
    # Freeze only the transient uniforms so we can sample a known radius
    # even on slow software rendering. The packaged program draws the real
    # postprocess shader; grim reads the full native-size compositor output.
    shim = d.root / 'pulse.so'
    sp.run(['cc', '-shared', '-nostdlib', '-fPIC', '-x', 'c', '-', '-o', shim], check=True, input=b'''
        #define _GNU_SOURCE
        #include <dlfcn.h>
        #include <string.h>
        static void *(*get)(const char *);
        static void (*draw)(unsigned,int,unsigned,const void *);
        static void pulse(unsigned mode,int count,unsigned type,const void *indices) {
            void (*integer)(unsigned,int *) = get("glGetIntegerv");
            int (*location)(unsigned,const char *) = get("glGetUniformLocation");
            void (*one)(int,float) = get("glUniform1f");
            void (*four)(int,float,float,float,float) = get("glUniform4f");
            int p;
            integer(0x8B8D,&p); /* CURRENT_PROGRAM */
            if (location(p,"uEffect") >= 0) {
                one(location(p,"uShockAge"),.10f);
                one(location(p,"uShockStrength"),1.f);
                four(location(p,"uAudioState"),1,1,0,0);
                four(location(p,"uAudioVisualizer"),1,0,0,0);
            }
            draw(mode,count,type,indices);
        }
        void *eglGetProcAddress(const char *name) {
            get = dlsym(RTLD_NEXT,"eglGetProcAddress");
            void *p = get(name);
            if (!strcmp(name,"glDrawElements")) { draw = p; return pulse; }
            return p;
        }
    ''')
    shader = d.root / 'flat.glsl'
    shader.write_text('void mainImage(out vec4 c,in vec2 p) { c=vec4(.25,.25,.25,1); }')
    pipeline = d.root / 'pulse.toml'
    for width, height in [(1440, 3440), (3440, 1440)]:
        size = f'{width}x{height}'
        fixture.sway(d, 'output', TARGET, 'mode', size)
        for effect in ['shock_ring', 'impact_flash']:
            label = effect + '-' + size
            pipeline.write_text(f'[[passes]]\npath="{shader}"\n[[passes]]\nkind=postprocess\neffect={effect}\nstrength=1.0\n')
            with d.process(label, d.args.renderer, '--output', f'id={TARGET},resolution={size},frame-rate=2',
                           '--pipeline', pipeline, '--no-audio', extra={**fixture.renderer_env(d), 'LD_PRELOAD': str(shim)}):
                def sample():
                    w, h, rgb, _ = fixture.frame(d, TARGET)
                    if (w, h) != (width, height):
                        return None
                    center = 3 * (w * (h // 2) + w // 2)
                    horizontal, vertical = [[rgb[center + r * step] for r in range(0, 718, 3)]
                                            for step in (3, 3*w)]
                    peak = horizontal.index(max(horizontal)) * 3
                    if max(horizontal) - min(horizontal) < 20 or (effect == 'shock_ring' and not 500 < peak < 560):
                        return None
                    if effect == 'impact_flash' and horizontal[0] <= horizontal[-1]:
                        return None
                    return max(abs(x-y) for x, y in zip(horizontal, vertical)) + 1
                error = fixture.until(label + ' radial profile', sample) - 1
                fixture.require(error <= 1, f'{label}: radial profile differs by {error}')
                fixture.receipt(d, label, max_axis_error=error)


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
        env = {**d.env, **fixture.renderer_env(d), 'PAPERTOY_MANAGED': '1', 'LD_PRELOAD': str(gate),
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
        fixture.receipt(d, 'managed child', pid=p.pid, renderer=str(d.args.renderer),
                     sha256=hashlib.sha256(d.args.renderer.read_bytes()).hexdigest())
        def reply(op, ident, label):
            record = read_exact(rx.fileno(), HEADER.size, label)
            fixture.require(record == wire(op, ident), f'{label}: unexpected {record.hex()}')
            fixture.receipt(d, label, pid=p.pid, reply=record.hex())
        def pixels(label, color):
            fixture.require(p.poll() is None, f'renderer exited at {label}: {p.returncode}')
            fixture.pixels(d, label, TARGET, color)
        pixels('startup-magenta', MAGENTA)
        reply(0x80, 0, 'READY')
        invalid = wire(1, 1, b'not valid GLSL!\n')
        tx.write(invalid[:5])  # A partial header must not change the wallpaper.
        pixels('partial-magenta', MAGENTA)
        tx.write(invalid[5:])
        reply(0x90, 1, 'COMPILE_ERROR')
        fixture.require(b'Shader log:' in (d.logs / 'renderer.log').read_bytes(), 'missing driver diagnostic on stderr')
        pixels('invalid-retained', MAGENTA)
        transaction = wire(1, 2, candidate)
        tx.write(transaction[:-1])
        fixture.require(not select.select([rx], [], [], .1)[0], 'reply to incomplete candidate')
        tx.write(transaction[-1:])
        read_exact(notify, 1, 'first cyan EGL swap gate')
        fixture.require(not select.select([rx], [], [], .2)[0], 'trial ack preceded EGL swap')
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
        fixture.require(p.wait(timeout=3) == 0 and rx.read() == b'', 'unclean controller EOF')

    missing = sp.run([d.args.renderer, '--output', 'ABSENT-OUTPUT', initial], cwd=d.cwd,
                     env={**d.env, **fixture.renderer_env(d), 'PAPERTOY_MANAGED': '1'},
                     input=b'', capture_output=True, timeout=4)
    fixture.require(missing.returncode == 3 and missing.stdout == wire(0x95, 0),
                 f'expected WAITING and exit 3, got {missing.returncode}, {missing.stdout!r}')
    fixture.receipt(d, 'WAITING_FOR_OUTPUT', exit=missing.returncode, reply=missing.stdout.hex())

    for name, data, diagnostic in (
        ('oversize', HEADER.pack(b'PT', 1, 1, 1, 1048577), b'InvalidControlLength'),
        ('truncated', wire(1, 1, b'abc')[:-1], b'TruncatedControlRecord'),
        ('unknown-version', HEADER.pack(b'PT', 2, 1, 1, 1), b'InvalidControlHeader'),
        ('not-negotiated', wire(4, 1, bytes(12)), b'InvalidControlOperation'),
    ):
        failed = sp.run([d.args.renderer, '--output', TARGET, initial], cwd=d.cwd,
                        env={**d.env, **fixture.renderer_env(d), 'PAPERTOY_MANAGED': '1'},
                        input=data, capture_output=True, timeout=4)
        fixture.require(failed.returncode != 0 and diagnostic in failed.stderr and
                     failed.stdout in (b'', wire(0x80, 0)), f'{name}: {failed}')
        fixture.receipt(d, name, exit=failed.returncode, diagnostic=diagnostic.decode())
    live_params(d, initial, candidate)
    rollback_resize(d)
    radial_geometry(d)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--renderer', required=True, type=Path)
    parser.add_argument('--egl-vendor', type=Path)
    parser.add_argument('--evidence', type=Path)
    args = parser.parse_args()
    args.renderer = args.renderer.resolve(strict=True)
    logs = args.evidence or Path(tempfile.mkdtemp(prefix='managed-apply-'))
    if args.evidence:
        logs.mkdir(parents=True, exist_ok=False)
    print('Evidence:', logs, flush=True)
    with tempfile.TemporaryDirectory(prefix='pt-') as tmp, contextlib.ExitStack() as stack:
        d = fixture.Desktop(Path(tmp), logs, args)
        fixture.start_sway(d, stack)
        run(d)
    fixture.checkpoint()
    print('PASS managed renderer; private runtime removed', flush=True)


if __name__ == '__main__':
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, fixture.interrupt)
    try:
        main()
    except (fixture.Failure, OSError, sp.SubprocessError) as exc:
        sys.exit(f'FAIL: {exc}')

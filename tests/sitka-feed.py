#!/usr/bin/env python3
"""Exercise the live SITKFEED writer on private headless Wayland."""

import argparse
import contextlib
import errno
import fcntl
import os
from pathlib import Path
import signal
import struct
import subprocess as sp
import sys
import tempfile
import time

import wayland_fixture as fixture

CONTROL = struct.Struct('=QIIIIQQQQIIiI')
SEQ = struct.Struct('=Q')
WIDTH, HEIGHT = 640, 360
PAYLOAD = WIDTH * HEIGHT * 4

# Gate the first real swap; optionally make Mesa reject it. Independently,
# substitute one invalid GL blit so the capture error path runs before swap.
GATE = r'''
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef void (*Proc)(void);
typedef void (*Blit)(int,int,int,int,int,int,int,int,unsigned,unsigned);
static Blit real_blit;

static void bad_blit(int sx0,int sy0,int sx1,int sy1,int dx0,int dy0,int dx1,int dy1,
                     unsigned mask,unsigned filter) {
    if (dx1==640 && dy0==360 && dy1==0) filter=0;
    real_blit(sx0,sy0,sx1,sy1,dx0,dy0,dx1,dy1,mask,filter);
}

Proc eglGetProcAddress(const char *name) {
    Proc (*proc)(const char *) = dlsym(RTLD_NEXT, "eglGetProcAddress");
    Proc real = proc(name);
    if (real && getenv("FEED_BAD_BLIT") && !strcmp(name, "glBlitFramebuffer")) {
        real_blit = (Blit)real;
        return (Proc)bad_blit;
    }
    return real;
}

unsigned eglSwapBuffers(void *display, void *surface) {
    static int seen;
    unsigned (*swap)(void *, void *) = dlsym(RTLD_NEXT, "eglSwapBuffers");
    const char *notify = getenv("FEED_SWAP_NOTIFY");
    if (!seen++ && notify) {
        char c = 'S';
        if (write(atoi(notify), &c, 1) != 1 ||
            read(atoi(getenv("FEED_SWAP_RELEASE")), &c, 1) != 1) _exit(99);
        if (c == 'F') return swap(display, NULL);
    }
    return swap(display, surface);
}
'''


@contextlib.contextmanager
def renderer(d, name, shader, base, *, extra=None, pass_fds=(), all_displays=False):
    env = {**d.env, **fixture.renderer_env(d), 'PAPERTOY_MANAGED': '1', **(extra or {})}
    selection = ['--all-displays'] if all_displays else ['--output', fixture.TARGET]
    with (d.logs / f'{name}.log').open('wb') as stderr, sp.Popen(
        [d.args.renderer, '--backend', 'wayland', '--no-audio', '--resolution', '321x181',
         '--frame-rate', '8', '--feed-dir', base, *selection, shader],
        env=env, cwd=d.cwd, stdin=sp.PIPE, stdout=sp.PIPE, stderr=stderr,
        pass_fds=pass_fds, start_new_session=True,
    ) as proc:
        try:
            yield proc
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=3)


def reply(proc, status, ident=0):
    actual = fixture.read_exact(proc.stdout.fileno(), 16, hex(status))
    fixture.require(actual == fixture.wire(status, ident), f'unexpected managed reply: {actual.hex()}')


def request(proc, op, ident, status, payload=b''):
    proc.stdin.write(fixture.wire(op, ident, payload))
    proc.stdin.flush()
    reply(proc, status, ident)


def assert_locked(fd, expected):
    try:
        fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as exc:
        if not expected or exc.errno not in (errno.EACCES, errno.EAGAIN):
            raise
    else:
        fcntl.lockf(fd, fcntl.LOCK_UN)
        fixture.require(not expected, 'producer is missing its POSIX arena lock')


def snapshot(fd, proc, *, generation=None, live=1):
    def read_frame():
        seq = SEQ.unpack(os.pread(fd, SEQ.size, 24))[0]
        if seq & 1:
            return None
        ctrl = CONTROL.unpack(os.pread(fd, CONTROL.size, 0))
        if seq != ctrl[5]:
            return None
        side = ctrl[9]
        fixture.require(side in (0, 1), f'invalid side: {side}')
        payload = os.pread(fd, PAYLOAD, 4096 + side * PAYLOAD)
        if SEQ.unpack(os.pread(fd, SEQ.size, 24))[0] != seq:
            return None
        return ctrl, payload

    ctrl, payload = fixture.until('stable SITKFEED publication', read_frame)
    fixture.require(ctrl[:5] == (0x5349544B46454544, 1, WIDTH, HEIGHT, WIDTH * 4), str(ctrl))
    fixture.require(ctrl[10:] == (live, proc.pid, 0), str(ctrl))
    fixture.require(ctrl[7] > 0 and 0 < ctrl[8] <= time.monotonic_ns(), str(ctrl))
    fixture.require(ctrl[9] == (ctrl[7] - 1) % 2, str(ctrl))
    fixture.require(len(payload) == PAYLOAD and os.fstat(fd).st_size == 4096 + 2 * PAYLOAD, 'arena size mismatch')
    if generation is not None:
        fixture.require(ctrl[6] == generation, f'expected content generation {generation}: {ctrl}')
    assert_locked(fd, bool(live))
    return ctrl, payload


def pixel(payload, x, y):
    offset = (WIDTH * y + x) * 4
    return tuple(payload[offset:offset + 4])


def alpha_pixels(payload):
    top = pixel(payload, WIDTH // 2, HEIGHT // 4)
    bottom = pixel(payload, WIDTH // 2, 3 * HEIGHT // 4)
    transparent = pixel(payload, 4, 4)
    fixture.require(top in ((255, 128, 0, 128), (255, 129, 0, 127)), f'top half straight alpha: {top}')
    fixture.require(bottom == (0, 0, 255, 255), f'bottom half opaque blue: {bottom}')
    fixture.require(transparent == (0, 0, 0, 0), f'transparent pixel: {transparent}')


def swap_gated(d, shim, shader, candidate, fail):
    name = 'failed-swap' if fail else 'managed-feed'
    base = d.root / name
    path = base / fixture.TARGET / 'feed.shm'
    with contextlib.ExitStack() as stack:
        notify_r, notify_w = os.pipe()
        release_r, release_w = os.pipe()
        for fd in (notify_r, notify_w, release_r, release_w):
            stack.callback(os.close, fd)
        env = {'LD_PRELOAD': str(shim), 'FEED_SWAP_NOTIFY': str(notify_w), 'FEED_SWAP_RELEASE': str(release_r)}
        proc = stack.enter_context(renderer(d, name, shader, base, extra=env, pass_fds=(notify_w, release_r)))
        fixture.require(fixture.read_exact(notify_r, 1, 'first swap gate') == b'S', 'wrong gate marker')
        fixture.require(not path.exists(), 'arena was public before EGL swap')
        os.write(release_w, b'F' if fail else b'P')
        if fail:
            fixture.require(proc.wait(timeout=4) != 0, 'failed swap must not yield READY')
            fixture.require(not proc.stdout.read() and not path.exists(), 'failed swap published a feed or READY')
            fixture.require(not list(path.parent.glob('.feed*')), 'failed swap left a staging file')
            fixture.receipt(d, name, exit=proc.returncode, published=False)
            return
        reply(proc, 0x80)
        fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW)
        stack.callback(os.close, fd)
        first, p = snapshot(fd, proc, generation=1)
        alpha_pixels(p)
        request(proc, 1, 1, 0x90, b'not GLSL')
        unchanged, p = snapshot(fd, proc, generation=1)
        alpha_pixels(p)
        request(proc, 1, 2, 0x81, candidate)
        applied, p = snapshot(fd, proc, generation=2)
        fixture.require(pixel(p, WIDTH // 2, HEIGHT // 2) == (0, 255, 255, 255), 'apply pixels incorrect')
        request(proc, 3, 2, 0x83)
        rolled_back, p = snapshot(fd, proc, generation=3)
        alpha_pixels(p)
        fixture.require(first[7] <= unchanged[7] < applied[7] < rolled_back[7], 'frame index reset or stalled')
        proc.send_signal(signal.SIGTERM)
        fixture.require(proc.wait(timeout=3) == 0, 'SIGTERM did not exit cleanly')
        stopped, _ = snapshot(fd, proc, generation=3, live=0)
        fixture.require(stopped[5] > rolled_back[5], 'teardown did not advance sequence')
        fixture.receipt(d, name, frames=[c[7] for c in (first, unchanged, applied, rolled_back, stopped)], generations=[1, 2, 3])


def feed_failure(d, shim, opaque, name, expected_error):
    base = d.root / name
    path = base / fixture.TARGET / 'feed.shm'
    path.parent.mkdir(parents=True)
    if name == 'init-failure':
        # A directory symlink must not be traversed or prevent its peer rendering.
        path.parent.rmdir()
        path.parent.symlink_to(d.root / 'home', target_is_directory=True)
    if name == 'publish-failure':
        path.mkdir()
    env = {'LD_PRELOAD': str(shim), 'FEED_BAD_BLIT': '1'} if name == 'capture-failure' else {}
    all_displays = name == 'init-failure'
    with renderer(d, name, opaque, base, extra=env, all_displays=all_displays) as proc:
        reply(proc, 0x80)
        fixture.pixels(d, f'{name}-wallpaper', fixture.TARGET, fixture.CYAN)
        if all_displays:
            peer = base / fixture.PEER / 'feed.shm'
            fd = os.open(peer, os.O_RDWR | os.O_NOFOLLOW)
            try:
                snapshot(fd, proc, generation=1)
                proc.send_signal(signal.SIGINT)
                fixture.require(proc.wait(timeout=3) == 0, 'SIGINT did not exit cleanly')
                snapshot(fd, proc, generation=1, live=0)
            finally:
                os.close(fd)
        else:
            proc.stdin.close()
            fixture.require(proc.wait(timeout=3) == 0, 'managed EOF did not exit cleanly')
        fixture.require(not path.is_file() and not list(path.parent.glob('.feed*')), 'failed feed left a published/staging arena')
        text = (d.logs / f'{name}.log').read_text()
        warning = f'disabling Sitka wallpaper feed on {fixture.TARGET}: {expected_error}'
        fixture.require(text.count(warning) == 1, text)
        fixture.receipt(d, name, ready=True, wallpaper='cyan', published=False)


def handoff(d, initial, replacement):
    base = d.root / 'handoff'
    path = base / fixture.TARGET / 'feed.shm'
    lock = path.with_name('feed.lock')
    with contextlib.ExitStack() as stack:
        old = stack.enter_context(renderer(d, 'handoff-old', initial, base))
        reply(old, 0x80)
        old_fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW)
        stack.callback(os.close, old_fd)
        old_inode = os.fstat(old_fd).st_ino
        lock_inode = lock.stat().st_ino

        new = stack.enter_context(renderer(d, 'handoff-new', replacement, base))
        reply(new, 0x80)  # RunePaper waits for this before stopping the old producer.
        fixture.require(path.stat().st_ino == old_inode, 'replacement published while old producer was alive')
        snapshot(old_fd, old, generation=1)
        old.stdin.close()
        fixture.require(old.wait(timeout=3) == 0, 'old producer did not exit cleanly')
        stopped, _ = snapshot(old_fd, old, generation=1, live=0)

        fixture.until('replacement feed inode', lambda: path.stat().st_ino != old_inode, timeout=4)
        fixture.require(lock.stat().st_ino == lock_inode, 'handoff replaced the stable ownership lock')
        new_fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW)
        stack.callback(os.close, new_fd)
        current, payload = snapshot(new_fd, new, generation=1)
        fixture.require(pixel(payload, WIDTH // 2, HEIGHT // 2) == (0, 255, 255, 255), 'replacement pixels missing')
        fixture.require(snapshot(old_fd, old, generation=1, live=0)[0] == stopped, 'old inode changed after handoff')
        new.stdin.close()
        fixture.require(new.wait(timeout=3) == 0, 'replacement producer did not exit cleanly')
        snapshot(new_fd, new, generation=1, live=0)
        fixture.receipt(d, 'handoff', old_pid=old.pid, new_pid=new.pid, new_frame=current[7], lock_inode=lock_inode)


def posix_lock_handoff(d, shader):
    # Isolate the traditional ownership lock: no producer owns the directory
    # flock here, so F_SETLK contention must also remain retryable.
    base = d.root / 'posix-handoff'
    path = base / fixture.TARGET / 'feed.shm'
    path.parent.mkdir(parents=True)
    with path.with_name('feed.lock').open('wb') as lock:
        fcntl.lockf(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        with renderer(d, 'posix-handoff', shader, base) as proc:
            reply(proc, 0x80)
            fixture.require(not path.exists(), 'published despite POSIX lock contention')
            fcntl.lockf(lock, fcntl.LOCK_UN)
            fixture.until('feed after POSIX lock release', path.is_file, timeout=4)
            fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW)
            try:
                snapshot(fd, proc, generation=1)
                proc.stdin.close()
                fixture.require(proc.wait(timeout=3) == 0, 'producer did not exit cleanly')
                snapshot(fd, proc, generation=1, live=0)
            finally:
                os.close(fd)
            fixture.receipt(d, 'posix-handoff', pid=proc.pid, ready_before_release=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--renderer', required=True, type=Path)
    parser.add_argument('--egl-vendor', type=Path)
    parser.add_argument('--evidence', required=True, type=Path)
    args = parser.parse_args()
    args.renderer = args.renderer.resolve(strict=True)
    args.evidence = args.evidence.resolve()
    args.evidence.mkdir(parents=True)
    with tempfile.TemporaryDirectory(prefix='pt-feed-') as tmp, contextlib.ExitStack() as stack:
        d = fixture.Desktop(Path(tmp), args.evidence, args)
        shim = d.root / 'swap.so'
        sp.run(['cc', '-shared', '-fPIC', '-x', 'c', '-', '-o', shim, '-ldl'], input=GATE.encode(), check=True)
        shader, opaque = d.root / 'alpha.glsl', d.root / 'opaque.glsl'
        # The live shader wrapper applies surface opacity, not the shader's
        # own alpha, to RGB. Supply premultiplied shader output for the top half.
        shader.write_text('void mainImage(out vec4 c, in vec2 p) {\n'
                          '  c = p.x < 16. ? vec4(1.,0.,1.,0.) :\n'
                          '    p.y > iResolution.y * .5 ? vec4(.5,.25,0.,.5) : vec4(0.,0.,1.,1.);\n}\n')
        opaque.write_text('void mainImage(out vec4 c, in vec2 p) { c = vec4(0.,1.,1.,1.); }\n')
        fixture.start_sway(d, stack)
        swap_gated(d, shim, shader, opaque.read_bytes(), fail=False)
        swap_gated(d, shim, shader, opaque.read_bytes(), fail=True)
        for name, err in [('init-failure', 'NotDir'), ('capture-failure', 'FeedOpenGlFailed'), ('publish-failure', 'IsDir')]:
            feed_failure(d, shim, opaque, name, err)
        handoff(d, shader, opaque)
        posix_lock_handoff(d, opaque)
    fixture.checkpoint()
    print('PASS SITKFEED: 7 scenarios; private compositor removed', flush=True)


if __name__ == '__main__':
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, fixture.interrupt)
    try:
        main()
    except (fixture.Failure, OSError, sp.SubprocessError) as exc:
        sys.exit(f'FAIL: {exc}')

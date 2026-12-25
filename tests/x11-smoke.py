#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Exercise the packaged X11 renderer on an authenticated private Xvfb and PipeWire."""
import argparse
import contextlib
import ctypes as C
import os
from pathlib import Path
import re
import runpy
import select
import signal
import socket
import struct
import subprocess as sp
import tempfile
import time

import wayland_fixture as f

meter = runpy.run_path(str(Path(__file__).with_name('managed-meter.py')))
audio = meter['audio']
NATIVE = (800, 600)
P, I, U, XID = C.c_void_p, C.c_int, C.c_uint, C.c_ulong
CHECKS = 0
PACKETS = 0


class WindowAttributes(C.Structure):
    _fields_ = [(name, I) for name in ('x', 'y', 'width', 'height', 'border', 'depth')] + [
        ('visual', P), ('root', XID), ('window_class', I), ('bit_gravity', I), ('win_gravity', I),
        ('backing_store', I), ('backing_planes', XID), ('backing_pixel', XID), ('save_under', I),
        ('colormap', XID), ('map_installed', I), ('map_state', I), ('all_event_masks', C.c_long),
        ('your_event_mask', C.c_long), ('do_not_propagate_mask', C.c_long), ('override_redirect', I), ('screen', P),
    ]


def passed(label, **details):
    global CHECKS
    CHECKS += 1
    f.receipt(desktop, label, **details)


class X11:
    def __init__(self, display):
        def bind(lib, name, result, *args):
            func = getattr(lib, name)
            func.argtypes, func.restype = args, result
            setattr(self, name, func)

        x = C.CDLL('libX11.so.6')
        ext = C.CDLL('libXext.so.6')
        xtst = C.CDLL('libXtst.so.6')
        for name, result, args in [
            ('XOpenDisplay', P, (C.c_char_p,)), ('XCloseDisplay', I, (P,)),
            ('XDefaultRootWindow', XID, (P,)), ('XSync', I, (P, I)),
            ('XQueryTree', I, (P, XID, C.POINTER(XID), C.POINTER(XID), C.POINTER(C.POINTER(XID)), C.POINTER(U))),
            ('XFree', I, (P,)), ('XInternAtom', XID, (P, C.c_char_p, I)),
            ('XGetWindowProperty', I, (P, XID, XID, C.c_long, C.c_long, I, XID,
                                     C.POINTER(XID), C.POINTER(I), C.POINTER(XID), C.POINTER(XID), C.POINTER(P))),
            ('XCreateSimpleWindow', XID, (P, XID, I, I, U, U, U, XID, XID)),
            ('XCreateWindow', XID, (P, XID, I, I, U, U, U, I, U, P, XID, P)),
            ('XMapWindow', I, (P, XID)), ('XUnmapWindow', I, (P, XID)),
            ('XDestroyWindow', I, (P, XID)), ('XRaiseWindow', I, (P, XID)),
            ('XResizeWindow', I, (P, XID, U, U)), ('XSelectInput', I, (P, XID, C.c_long)),
            ('XCheckWindowEvent', I, (P, XID, C.c_long, P)),
            ('XGetWindowAttributes', I, (P, XID, C.POINTER(WindowAttributes))),
            ('XGetGeometry', I, (P, XID, C.POINTER(XID), C.POINTER(I), C.POINTER(I),
                                 C.POINTER(U), C.POINTER(U), C.POINTER(U), C.POINTER(U))),
            ('XGetImage', P, (P, XID, I, I, U, U, XID, I)), ('XGetPixel', XID, (P, I, I)),
            ('XDestroyImage', I, (P,)), ('XKeysymToKeycode', C.c_ubyte, (P, XID)),
            ('XGrabKeyboard', I, (P, XID, I, I, I, XID)), ('XUngrabKeyboard', I, (P, XID)),
            ('XGrabPointer', I, (P, XID, I, U, I, I, XID, XID, XID)), ('XUngrabPointer', I, (P, XID)),
        ]:
            bind(x, name, result, *args)
        bind(ext, 'XShapeGetRectangles', P, P, XID, I, C.POINTER(I), C.POINTER(I))
        bind(xtst, 'XTestFakeKeyEvent', I, P, U, I, XID)
        bind(xtst, 'XTestFakeButtonEvent', I, P, U, I, XID)
        bind(xtst, 'XTestFakeMotionEvent', I, P, I, I, I, XID)
        # Xlib reads XAUTHORITY from its process, not the child's environment.
        old = os.environ.get('XAUTHORITY')
        os.environ['XAUTHORITY'] = desktop.env['XAUTHORITY']
        try:
            self.d = self.XOpenDisplay(display.encode())
        finally:
            if old is None:
                del os.environ['XAUTHORITY']
            else:
                os.environ['XAUTHORITY'] = old
        f.require(self.d, f'cannot open private Xvfb {display}')
        self.root = self.XDefaultRootWindow(self.d)

    def sync(self):
        self.XSync(self.d, 0)

    def windows(self):
        root, parent, n, children = XID(), XID(), U(), C.POINTER(XID)()
        f.require(self.XQueryTree(self.d, self.root, C.byref(root), C.byref(parent), C.byref(children), C.byref(n)), 'QueryTree failed')
        try:
            return children[:n.value]
        finally:
            if children:
                self.XFree(children)

    def atom(self, name):
        return self.XInternAtom(self.d, name.encode(), 0)

    def prop(self, window, name):
        typ, fmt, n, left, data = XID(), I(), XID(), XID(), P()
        code = self.XGetWindowProperty(self.d, window, self.atom(name), 0, 64, 0, 0,
                                       C.byref(typ), C.byref(fmt), C.byref(n), C.byref(left), C.byref(data))
        f.require(code == 0 and not left.value, f'XGetWindowProperty {name}: {code}')
        try:
            if fmt.value == 32:
                return [item & 0xffffffff for item in C.cast(data, C.POINTER(XID))[:n.value]]
            return C.string_at(data, n.value) if fmt.value == 8 else None
        finally:
            if data:
                self.XFree(data)

    def paper(self):
        matches = [win for win in self.windows() if self.prop(win, 'WM_NAME') == b'papertoy']
        f.require(len(matches) <= 1, f'unexpected duplicate wallpaper windows: {matches}')
        return matches[0] if matches else None

    def shape(self, window, kind):
        n, order = I(), I()
        rects = self.XShapeGetRectangles(self.d, window, kind, C.byref(n), C.byref(order))
        if rects:
            self.XFree(rects)
        return n.value

    def geometry(self, window):
        root, x, y, w, h, border, depth = XID(), I(), I(), U(), U(), U(), U()
        f.require(self.XGetGeometry(self.d, window, C.byref(root), C.byref(x), C.byref(y), C.byref(w), C.byref(h),
                                    C.byref(border), C.byref(depth)), 'XGetGeometry failed')
        return (x.value, y.value, w.value, h.value)

    def attributes(self, window):
        attrs = WindowAttributes()
        f.require(self.XGetWindowAttributes(self.d, window, C.byref(attrs)), 'GetWindowAttributes failed')
        return attrs

    def pixel(self, window, x, y):
        # Use server readback at actual window/root coordinates, not an app
        # screenshot. Xvfb's 24- and 32-bit TrueColor visuals use these masks.
        img = self.XGetImage(self.d, window, x, y, 1, 1, XID(-1).value, 2)  # ZPixmap
        f.require(img, f'XGetImage({window:#x}, {x}, {y}) failed')
        try:
            pixel = self.XGetPixel(img, 0, 0)
            return tuple((pixel >> shift) & 255 for shift in (16, 8, 0))
        finally:
            self.XDestroyImage(img)

    def click(self):
        for state in (1, 0):
            f.require(self.XTestFakeButtonEvent(self.d, 1, state, 0), 'XTEST click failed')
        self.sync()

    def key(self):
        code = self.XKeysymToKeycode(self.d, ord('a'))
        for state in (1, 0):
            f.require(code and self.XTestFakeKeyEvent(self.d, code, state, 0), 'XTEST key failed')
        self.sync()

    def move(self, x, y):
        f.require(self.XTestFakeMotionEvent(self.d, 0, x, y, 0), 'XTEST motion failed')
        self.sync()


def start_xvfb(d, stack):
    auth = d.root / 'Xauthority'
    fields = [b'', b'', b'MIT-MAGIC-COOKIE-1', os.urandom(16)]
    with os.fdopen(os.open(auth, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'wb') as file:
        file.write(b'\xff\xff' + b''.join(struct.pack('>H', len(v)) + v for v in fields))
    d.env['XAUTHORITY'] = str(auth)
    r, w = os.pipe()
    with os.fdopen(r, 'rb') as read, os.fdopen(w, 'wb'):
        stack.enter_context(d.process('xvfb', 'Xvfb', '-displayfd', str(w), '-screen', '0', '800x600x24',
                                      '+extension', 'RANDR', '+extension', 'SHAPE', '+extension', 'XTEST',
                                      '-auth', str(auth), '-noreset', '-nolisten', 'tcp', pass_fds=(w,)))
        f.until('private Xvfb display number', lambda: select.select([read], [], [], 0)[0])
        display = read.readline().strip()
        f.require(display.isdigit(), 'Xvfb did not allocate a display; see xvfb.log')
    d.env.update(DISPLAY=':' + display.decode(), GALLIUM_DRIVER='llvmpipe', LP_NUM_THREADS='2')
    if d.args.egl_vendor:
        d.env['__EGL_VENDOR_LIBRARY_FILENAMES'] = str(d.args.egl_vendor)
    f.require('WAYLAND_DISPLAY' not in d.env and 'WAYLAND_SOCKET' not in d.env, 'fixture inherited Wayland')
    query = d.run('xrandr', '--query').decode()
    (d.logs / 'xrandr.txt').write_text(query)
    names = re.findall(r'^([^ ]+) connected (?:primary )?800x600\+0\+0\b', query, re.M)
    f.require(len(names) == 1, f'expected one active connector: {query}')
    return names[0]


@contextlib.contextmanager
def app(label, *args, extra=None, managed=False):
    d = desktop
    settings = {**d.env, **(extra or {})}
    if managed:
        settings['PAPERTOY_MANAGED'] = '1'
    if d.args.isolate_app_path:
        settings['PATH'] = str(d.cwd)
    log = d.logs / (label + '.log')
    with log.open('wb') as err, sp.Popen([d.args.renderer, *args], cwd=d.cwd, env=settings,
                                        stdin=sp.PIPE, stdout=sp.PIPE, stderr=err, start_new_session=True) as proc:
        try:
            yield proc
        except BaseException:
            if log.stat().st_size:
                print(f'{label} stderr: {log.read_text(errors="replace")[-2000:]}', flush=True)
            raise
        finally:
            if proc.poll() is None:
                proc.terminate()
            with contextlib.suppress(sp.TimeoutExpired):
                proc.wait(timeout=3)
            with contextlib.suppress(ProcessLookupError):
                os.killpg(proc.pid, signal.SIGKILL)
            proc.wait(timeout=3)


def exited(proc, expected):
    f.require(proc.wait(timeout=10) == expected, f'expected exit {expected}, got {proc.returncode}')


def paint(sh, name, content):
    path = sh.root / (name + '.glsl')
    path.write_bytes(content if isinstance(content, bytes) else content.encode())
    return path


def pixels(proc, window, size, expected):
    w, h = size
    coords = [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1), (w // 2, h // 2)]
    def check():
        f.require(proc.poll() is None, f'renderer exited: {proc.returncode}')
        values = [x11.pixel(window, x, y) for x, y in coords]
        return values if all(all(abs(a - b) <= 1 for a, b in zip(value, want))
                             for value, want in zip(values, expected)) else None
    return f.until(f'{expected} at {coords}', check)


def uniform(proc, window, size, rgb):
    return pixels(proc, window, size, [rgb] * 5)


def backend_and_pixels(connector, shader):
    magenta = (255, 0, 255)
    for label, flags, settings in [
        ('auto', [], {}), ('explicit-x11', ['--backend', 'x11'], {'WAYLAND_DISPLAY': 'bogus-wayland'}),
        ('named-output', ['--output', connector], {}),
    ]:
        with app(label, *flags, shader, extra=settings) as proc:
            rgb = uniform(proc, x11.root, NATIVE, magenta)
            win = x11.paper()
            f.require(win and x11.geometry(win) == (0, 0, *NATIVE), 'not a native fullscreen window')
            passed(label, connector=connector, size=NATIVE, rgb=rgb)
    for label, flags, settings, diagnostic in [
        ('explicit-wayland', ['--backend', 'wayland'], {'WAYLAND_DISPLAY': 'bogus-wayland'}, 'could not connect to Wayland'),
        ('auto-wayland-fails', [], {'WAYLAND_DISPLAY': 'bogus-wayland'}, 'could not connect to Wayland'),
        ('no-display', [], {'DISPLAY': ''}, 'no live display available'),
        ('bad-output', ['--output', 'unavailable-connector'], {}, 'not found'),
        ('oversize-render-target', ['--resolution', '4294967295x1'], {}, 'X11RenderSizeTooLarge'),
        ('bad-xid', ['--window-id', '0xffffffff'], {}, 'InvalidHostWindow'),
        ('zero-xid', ['--window-id', '0'], {}, 'nonzero decimal or hexadecimal'),
        ('overflow-xid', ['--window-id', '0x100000000'], {}, 'nonzero decimal or hexadecimal'),
        ('wayland-xid', ['--backend', 'wayland', '--window-id', '1'], {}, 'cannot be used with --backend wayland'),
        ('output-xid', ['--window-id', '1', '--output', connector], {}, 'cannot be combined'),
        ('all-displays-xid', ['--window-id', '1', '--all-displays'], {}, 'cannot be combined'),
        ('screensaver-xid', ['--window-id', '1', '--screensaver'], {}, 'cannot be combined'),
        ('managed-xid', ['--window-id', '1'], {'PAPERTOY_MANAGED': '1'}, 'cannot be combined'),
    ]:
        with app(label, *flags, shader, extra=settings) as proc:
            exited(proc, 1)
            f.require(diagnostic in (desktop.logs / (label + '.log')).read_text() and not x11.paper(), label)
            passed(label, exit=1, diagnostic=diagnostic)


def desktop_style(shader):
    under = x11.XCreateSimpleWindow(x11.d, x11.root, 0, 0, 150, 150, 0, 0, 0)
    try:
        x11.XSelectInput(x11.d, under, 1 << 2)  # ButtonPressMask
        x11.XMapWindow(x11.d, under)
        x11.sync()
        with app('desktop-style', shader) as proc:
            win = f.until('desktop window', x11.paper)
            f.require(x11.prop(win, '_NET_WM_WINDOW_TYPE') == [x11.atom('_NET_WM_WINDOW_TYPE_DESKTOP')], 'wrong window type')
            states = ['BELOW', 'STICKY', 'SKIP_TASKBAR', 'SKIP_PAGER']
            f.require(set(x11.prop(win, '_NET_WM_STATE')) == {x11.atom('_NET_WM_STATE_' + s) for s in states}, 'wrong window state')
            f.require(x11.prop(win, '_NET_WM_DESKTOP') == [0xffffffff], 'desktop must be sticky')
            f.require(x11.prop(win, 'WM_CLASS') == b'papertoy\0papertoy\0', 'wrong WM_CLASS')
            f.require(x11.shape(win, 2) == 0 and x11.shape(win, 0) > 0, 'only the input shape should be empty')
            f.until('desktop lowered', lambda: x11.windows().index(win) < x11.windows().index(under))
            x11.XRaiseWindow(x11.d, win)
            x11.sync()
            f.require(x11.windows().index(win) > x11.windows().index(under), 'desktop did not cover input sentinel')
            uniform(proc, x11.root, NATIVE, (255, 0, 255))
            x11.move(50, 50)
            x11.click()
            event = (C.c_long * 24)()
            f.until('click reaches hidden sentinel', lambda: x11.XCheckWindowEvent(x11.d, under, 1 << 2, C.byref(event)))
            passed('desktop-atoms-and-click-through', states=states, desktop='0xffffffff', input_rectangles=0)
    finally:
        x11.XDestroyWindow(x11.d, under)
        x11.sync()


def scaling(base):
    for label, args, size, gain, alpha in [
        ('native-quadrants', [], NATIVE, 255, 1),
        ('odd-resolution', ['--resolution', '321x181'], (321, 181), 255, 1),
        ('half-scale', ['--render-scale', '0.5'], (400, 300), 255, 1),
        ('direct-opacity-brightness', ['--brightness', '50', '--opacity', '0.5'], NATIVE, 64, 0.5),
        ('scaled-opacity-brightness', ['--render-scale', '0.5', '--brightness', '50', '--opacity', '0.5'], (400, 300), 64, 0.5),
    ]:
        w, h = size
        shader = paint(desktop, label, f'''void mainImage(out vec4 c, in vec2 p) {{
            vec2 uv = p / iResolution.xy;
            vec3 rgb = uv.y > 0.5 ? (uv.x < 0.5 ? vec3(1,0,0) : vec3(0,1,0))
                                 : (uv.x < 0.5 ? vec3(0,0,1) : vec3(1,1,0));
            if (all(lessThan(abs(uv - 0.5), vec2(0.03)))) rgb = vec3(1,0,1);
            c = all(equal(iResolution.xy, vec2({w},{h}))) ? vec4(rgb,{float(alpha)}) : vec4(1);
        }}''')
        want = [(gain, 0, 0), (0, gain, 0), (0, 0, gain), (gain, gain, 0), (gain, 0, gain)]
        with app(label, *args, shader) as proc:
            values = pixels(proc, x11.root, NATIVE, want)
            passed(label, render=size, drawable=NATIVE, rgb=values)

    label = 'five-fps'
    shader = paint(desktop, label, '''void mainImage(out vec4 c, in vec2 p) {
        c = vec4(float(iFrame % 256) / 255., float(iFrameRate == 5.), 1, 1);
    }''')
    with app(label, '--frame-rate', '5', shader) as proc:
        sample = lambda: x11.pixel(x11.root, 400, 300)
        f.until('5 FPS uniform', lambda: sample()[1:] == (255, 255))
        before = sample()[0]
        stamp = time.monotonic()
        while time.monotonic() - stamp < 1.1:
            f.checkpoint()
            time.sleep(0.02)
        elapsed = time.monotonic() - stamp
        after = sample()[0]
        delta = (after - before) % 256
        f.require(proc.poll() is None and 4 <= delta <= 6, f'drew {delta} frames in {elapsed:.3f}s at 5 FPS')
        passed(label, frames=delta, seconds=round(elapsed, 3))

    with app('scaled-hud', '--no-audio', '--audio-overlay', '--render-scale', '0.5', base) as proc:
        uniform(proc, x11.root, NATIVE, (255, 0, 255))
        xy = (96, 560)
        rgb = x11.pixel(x11.root, *xy)
        f.require(rgb != (255, 0, 255), 'audio HUD did not reach the scaled presentation framebuffer')
        passed('scaled-hud', point=xy, rgb=rgb)


def embed():
    host = x11.XCreateSimpleWindow(x11.d, x11.root, 43, 61, 320, 180, 0, 0, 0)
    x11.XMapWindow(x11.d, host)
    x11.sync()
    shader = paint(desktop, 'embed', '''void mainImage(out vec4 c, in vec2 p) {
        c = iResolution.x == 320. && iResolution.y == 180. ? vec4(0,1,0,1) :
            iResolution.x == 640. && iResolution.y == 360. ? vec4(0,1,1,1) : vec4(1,0,0,1);
    }''')
    try:
        with app('embed', '--window-id', hex(host), shader, extra={'WAYLAND_DISPLAY': 'bogus-wayland'}) as proc:
            uniform(proc, host, (320, 180), (0, 255, 0))
            f.require(x11.windows() == [host] and x11.geometry(host) == (43, 61, 320, 180), 'host was moved or reparented')
            f.require(not x11.prop(host, '_NET_WM_WINDOW_TYPE') and not x11.prop(host, 'WM_CLASS'), 'host was restyled')
            x11.XResizeWindow(x11.d, host, 640, 360)
            x11.sync()
            uniform(proc, host, (640, 360), (0, 255, 255))
            proc.terminate()
            exited(proc, 0)
            f.require(x11.windows() == [host] and x11.geometry(host) == (43, 61, 640, 360), 'host did not survive renderer exit')
            passed('embed-resize-and-preserve', initial=[320, 180], resized=[640, 360], exit=0)
        destroy_shader = paint(desktop, 'embed-destroy', meter['source'](1, '1,0,1'))
        with app('embed-destroy', '--window-id', str(host), destroy_shader) as proc:
            uniform(proc, host, (640, 360), (255, 0, 255))
            x11.XDestroyWindow(x11.d, host)
            host = None
            x11.sync()
            exited(proc, 0)
            passed('embed-host-destroyed', exit=0)
    finally:
        if host:
            x11.XDestroyWindow(x11.d, host)
            x11.sync()

    input_only = x11.XCreateWindow(x11.d, x11.root, 0, 0, 5, 5, 0, 0, 2, None, 0, None)
    x11.sync()
    try:
        with app('input-only', '--window-id', hex(input_only), shader) as proc:
            exited(proc, 1)
            f.require('InvalidHostWindow' in (desktop.logs / 'input-only.log').read_text(), 'InputOnly accepted')
            passed('input-only-rejected', exit=1)
    finally:
        x11.XDestroyWindow(x11.d, input_only)
        x11.sync()


def embed_visibility():
    host = x11.XCreateSimpleWindow(x11.d, x11.root, 43, 61, 320, 180, 0, 0, 0)
    x11.XMapWindow(x11.d, host)
    x11.sync()
    shader = paint(desktop, 'embed-visibility', '''void mainImage(out vec4 c, in vec2 p) {
        bool small = iResolution.xy == vec2(320,180);
        bool large = iResolution.xy == vec2(640,360);
        c = vec4(float(iFrame % 256) / 255., float(small), float(large), 1);
    }''')
    try:
        with app('embed-visibility', '--window-id', hex(host), '--frame-rate', '5', shader) as proc:
            def sample(width, height, colors):
                values = [x11.pixel(host, x, y) for x, y in ((0, 0), (width-1, 0), (0, height-1), (width-1, height-1), (width//2, height//2))]
                f.require(proc.poll() is None, 'renderer stopped before host destruction')
                return values[0] if all(rgb[1:] == colors for rgb in values) else None

            before = f.until('mapped host first frames', lambda: sample(320, 180, (255, 0)))
            x11.XUnmapWindow(x11.d, host)
            x11.XResizeWindow(x11.d, host, 640, 360)
            x11.sync()
            f.require(x11.attributes(host).map_state == 0 and x11.geometry(host) == (43, 61, 640, 360), 'host was not resized while unmapped')
            stamp = time.monotonic()
            while time.monotonic() - stamp < 1.1:
                f.checkpoint()
                time.sleep(0.02)
            f.require(proc.poll() is None and x11.attributes(host).map_state == 0, 'renderer stopped or remapped the host')
            x11.XMapWindow(x11.d, host)
            x11.sync()
            after = f.until('remapped host redraws at 640x360', lambda: sample(640, 360, (0, 255)))
            advanced = (after[0] - before[0]) % 256
            f.require(1 <= advanced <= 3, f'advanced {advanced} frames while hidden at 5 FPS')
            x11.XUnmapWindow(x11.d, host)
            x11.sync()
            f.require(x11.attributes(host).map_state == 0, 'host did not unmap before destroy')
            x11.XDestroyWindow(x11.d, host)
            host = None
            x11.sync()
            exited(proc, 0)
            passed('embed-unmap-remap-destroy', hidden_seconds=1.1, frames_advanced=advanced, remapped=[640, 360], exit=0)
    finally:
        if host:
            x11.XDestroyWindow(x11.d, host)
            x11.sync()


def dismiss(shader):
    for label in ('key', 'click', 'motion'):
        name = 'screensaver-' + label
        with app(name, '--screensaver', '--dismiss-on-input', shader) as proc:
            # Don't compete for the grab before the renderer gets it or wait
            # for the first frame before sending grace-period input.
            log = desktop.logs / (name + '.log')
            limit = time.monotonic() + 10
            while 'screensaver input grabs active' not in log.read_text():
                f.checkpoint()
                f.require(time.monotonic() < limit and proc.poll() is None, 'screensaver did not grab input')
                time.sleep(0.01)
            f.require(x11.XGrabKeyboard(x11.d, x11.root, 0, 1, 1, 0) == 1, 'keyboard was not grabbed')
            started = time.monotonic()
            if label == 'key':
                proc.send_signal(signal.SIGSTOP)
            try:
                x11.key()
                x11.move(100, 100)
                x11.click()
                x11.move(116, 100)
                if label == 'key':  # Grace-period events first dispatched *after* 500 ms.
                    time.sleep(0.62)
            finally:
                if label == 'key':
                    proc.send_signal(signal.SIGCONT)
            win = x11.paper()
            f.require(win and x11.geometry(win) == (0, 0, *NATIVE), 'screensaver is not fullscreen')
            f.require(x11.attributes(win).override_redirect, 'screensaver window is managed by the WM')
            uniform(proc, x11.root, NATIVE, (255, 0, 255))
            after_early = time.monotonic() - started
            time.sleep(max(0, 0.62 - after_early))
            f.require(proc.poll() is None, 'input during 500 ms grace dismissed screensaver')
            if label == 'motion':
                x11.move(130, 100)  # Initial point after the grace period.
                x11.move(135, 100)
                x11.move(138, 100)
                time.sleep(0.08)
                f.require(proc.poll() is None, 'motion at or below eight pixels dismissed screensaver')
                x11.move(139, 100)
            else:
                getattr(x11, label)()
            exited(proc, 0)
            f.require(x11.XGrabKeyboard(x11.d, x11.root, 0, 1, 1, 0) == 0, 'keyboard grab leaked')
            x11.XUngrabKeyboard(x11.d, 0)
            f.require(x11.XGrabPointer(x11.d, x11.root, 0, 1 << 2, 1, 1, 0, 0, 0) == 0, 'pointer grab leaked')
            x11.XUngrabPointer(x11.d, 0)
            x11.sync()
            passed('screensaver-' + label, grace_ms=500, queued_grace=(label == 'key'), exit=0)


def packet(proc, version, status, seq=0, timeout=12):
    global PACKETS
    fd = proc.stdout.fileno()
    magic, ver, actual, ident, length = f.HEADER.unpack(f.read_exact(fd, f.HEADER.size, 'managed response', timeout=timeout))
    statuses = status if isinstance(status, tuple) else (status,)
    f.require((magic, ver, ident) == (b'PT', version, seq) and actual in statuses and length == (8 if actual == 0x88 else 0),
              f'PT{version} seq={seq} got {(magic, ver, hex(actual), ident, length)}, expected {statuses}')
    PACKETS += 1
    data = f.read_exact(fd, length, 'managed meter payload')
    f.receipt(desktop, 'managed-packet', version=version, status=hex(actual), seq=seq, payload=data.hex())
    return data


def send(proc, version, op, seq, status, data=b''):
    proc.stdin.write(meter['wire'](version, op, seq, data))
    proc.stdin.flush()
    return packet(proc, version, status, seq)


def eof(proc):
    proc.stdin.close()
    exited(proc, 0)
    f.require(proc.stdout.read() == b'', 'unexpected trailing managed bytes')


def presentation_fault(connector):
    d = desktop
    library = d.root / 'presentation-fault.so'
    source = Path(__file__).resolve().with_name('x11-presentation-fault.c')
    d.run('cc', '-shared', '-fPIC', '-Wall', '-Wextra', '-Werror', '-o', library, source, '-ldl')
    shader = paint(d, 'presentation-fault', '''void mainImage(out vec4 c, in vec2 p) {
        c = vec4(1, float(iFrame % 256) / 255., float(iResolution.xy == vec2(400,300)), 1);
    }''')
    candidate = b'''void mainImage(out vec4 c, in vec2 p) {
        c = iResolution.xy == vec2(320,240) ? vec4(0,1,1,1) : vec4(1,0,0,1);
    }'''
    for op, label in [(1, 'apply'), (5, 'apply-with-params')]:
        name = 'presentation-fault-' + label
        marker = d.root / (name + '-armed')
        settings = {'LD_PRELOAD': str(library), 'PAPERTOY_TEST_X11_FBO_FAULT': str(marker)}
        if op == 5:
            settings['PAPERTOY_MANAGED_PARAMS'] = '1'
        with app(name, '--output', f'id={connector},render-scale=0.5,frame-rate=10', shader, managed=True, extra=settings) as proc:
            packet(proc, 1, 0x84 if op == 5 else 0x80)
            win = f.until('fault fixture desktop window', x11.paper)
            def resizer(size):
                x11.XResizeWindow(x11.d, win, *size)
                x11.sync()

            def confirmed_frame():
                f.require(proc.poll() is None, 'confirmed renderer died after FBO failure')
                rgb = x11.pixel(x11.root, 400, 300)
                return rgb if (rgb[0], rgb[2]) == (255, 255) else None

            # Force the normal resize to suspend, leaving the 400x300 target
            # alive. The same allocation then fails in candidate preparation.
            f.until('initial confirmed frame', confirmed_frame)
            marker.touch()
            log = d.logs / (name + '.log')
            def fail_resize(count):
                resizer((640, 480))
                f.until('suspended resize after injected GL_OUT_OF_MEMORY',
                        lambda: log.read_text().count('suspending X11 wallpaper resize: TargetAllocationFailed') > count)

            fail_resize(0)
            payload = (meter['FULL'] if op == 5 else b'') + candidate
            send(proc, 1, op, 1, 0x96, payload)
            f.require(proc.poll() is None, 'resource-limit reply terminated renderer')
            resizer(NATIVE)
            first = f.until('confirmed shader recovered at the old size', confirmed_frame)
            f.until('confirmed shader still advances', lambda: (color := confirmed_frame()) and color != first)

            fail_resize(log.read_text().count('suspending X11 wallpaper resize: TargetAllocationFailed'))
            marker.unlink()
            send(proc, 1, op, 2, 0x81, payload)
            uniform(proc, x11.root, (640, 480), (0, 255, 255))
            send(proc, 1, 2, 2, 0x82)
            eof(proc)
            passed(name, rejected='0x96', replacement='0x81', finalized='0x82', exit=0)


def audio_pixels(tone):
    d = desktop
    endpoint = audio['A'] + ':monitor'
    edges = [(f'pw-play:output_{ch}', f"{audio['A']}:playback_{ch}") for ch in ('FL', 'FR')]
    idle, live = (255, 0, 255), (0, 255, 255)
    shader = paint(d, 'audio-pixels', '''void mainImage(out vec4 c, in vec2 p) {
        c = iAudioActive > 0.5 && iAudioBass > 0.2 ? vec4(0,1,1,1) : vec4(1,0,1,1);
    }''')
    with audio['watch'](d, 'audio-pixels', [endpoint], playback_edges=edges), app(
            'audio-pixels', *meter['DESKTOP'], '--render-scale', '0.5', shader) as proc:
        audio['linked'](d, endpoint)
        uniform(proc, x11.root, NATIVE, idle)
        with d.process('audio-pixels-tone', 'pw-play', '--target', audio['A'], tone, service=False):
            uniform(proc, x11.root, NATIVE, live)
        uniform(proc, x11.root, NATIVE, idle)
        proc.terminate()
        exited(proc, 0)
        passed('audio-reactive-pixels', tone_hz=120, idle=idle, live=live, recovered=idle)


def managed_tests(connector, stack):
    d = desktop
    paths = {v: paint(d, f'initial-pt{v}', meter['source'](v, '1,0,1')) for v in (1, 2)}
    for version, shader in paths.items():
        flags = ['--bundle', shader] if version == 2 else [shader]
        output = ['--output', f'id={connector},resolution=321x181,frame-rate=10']
        prefix = f'pt{version}'
        with app(prefix + '-missing', '--output', 'unavailable-connector', *flags, managed=True) as proc:
            packet(proc, version, 0x95)
            exited(proc, 3)
            f.require(not proc.stdout.read(), 'unexpected missing-output data')
            passed(prefix + '-missing', status='0x95', exit=3)
        for label, ready, settings in [('plain', 0x80, {}), ('params', 0x84, {'PAPERTOY_MANAGED_PARAMS': '1'})]:
            with app(prefix + '-' + label, *output, *flags, extra=settings, managed=True) as proc:
                packet(proc, version, ready)
                eof(proc)
                passed(prefix + '-' + label, status=hex(ready), exit=0)

    conf = d.config / 'pipewire/pipewire.conf.d/99-synthetic.conf'
    conf.parent.mkdir(parents=True)
    conf.write_text('context.spa-libs = { audiotestsrc = audiotestsrc/libspa-audiotestsrc }')
    audio['private_audio'](d, stack)
    with audio['watch'](d, 'silent-default', silent=True), app('silent-default', paths[1]) as proc:
        uniform(proc, x11.root, NATIVE, (255, 0, 255))
        proc.terminate()
        exited(proc, 0)
    passed('silent-default-no-recorder')

    tone = meter['tone'](d)
    audio_pixels(tone)
    beat_clock_hybrid(tone)
    for version, shader in paths.items():
        label = f'pt{version}-transactions'
        flags = ['--bundle', shader] if version == 2 else [shader]
        # Exercise both the pinned connector and dynamic all-displays paths.
        output = ['--output', f'id={connector},resolution=321x181,frame-rate=10'] if version == 1 else [
            '--all-displays', '--render-override', f'321x181:10:{connector}']
        endpoint = audio['A'] + ':monitor'
        edges = [(f'pw-play:output_{ch}', f"{audio['A']}:playback_{ch}") for ch in ('FL', 'FR')]
        with audio['watch'](d, label, [endpoint], playback_edges=edges), app(
                label, *output, *meter['DESKTOP'], *flags, managed=True,
                extra={'PAPERTOY_MANAGED_PARAMS': '1', 'PAPERTOY_MANAGED_METER': '1'}) as proc:
            packet(proc, version, 0x86)
            audio['linked'](d, endpoint)
            recorder = meter['recorder_identity'](d, proc.pid)
            cyan = meter['source'](version, '0,1,1')
            green = meter['source'](version, '0,1,0')
            invalid = cyan.replace(b'vec4(0,1,1,1)', b'vec4(unknown)')
            if version == 2:
                # Re-encode: the bundle includes framing lengths and checksums.
                from bundle_fixture import encode, manifest
                invalid = encode(dict(version=1, image=dict(source='void mainImage(out vec4 c,in vec2 p){c=vec4(unknown);}', channels=[]),
                                      assets=manifest()['assets']))
            uniform(proc, x11.root, NATIVE, (255, 0, 255))
            send(proc, version, 1, 1, 0x81, cyan)
            uniform(proc, x11.root, NATIVE, (0, 255, 255))
            send(proc, version, 3, 1, 0x83)
            uniform(proc, x11.root, NATIVE, (255, 0, 255))
            send(proc, version, 1, 2, 0x81, cyan)
            send(proc, version, 2, 2, 0x82)
            uniform(proc, x11.root, NATIVE, (0, 255, 255))
            send(proc, version, 4, 3, 0x85, meter['DIM'])
            uniform(proc, x11.root, NATIVE, (0, 255, 255))
            send(proc, version, 2, 3, 0x82)
            uniform(proc, x11.root, NATIVE, (0, 128, 128))
            send(proc, version, 5, 4, 0x81, meter['FULL'] + green)
            uniform(proc, x11.root, NATIVE, (0, 255, 0))
            send(proc, version, 3, 4, 0x83)
            uniform(proc, x11.root, NATIVE, (0, 128, 128))
            send(proc, version, 1, 5, 0x90, invalid)
            uniform(proc, x11.root, NATIVE, (0, 128, 128))
            send(proc, version, 7, 1, 0x89)
            send(proc, version, 6, 1, 0x87)
            send(proc, version, 7, 1, 0x89)
            with d.process(label + '-tone', 'pw-play', '--target', audio['A'], tone, service=False):
                data = f.until('active private playback meter', lambda: send(proc, version, 7, 1, (0x88, 0x89)))
                f.require(data[0] > 0 and data[1] > 0 and data[7] == 255, f'invalid active meter: {data.hex()}')
                send(proc, version, 8, 1, 0x87)
                send(proc, version, 7, 1, 0x89)
                f.require(not select.select([proc.stdout], [], [], 0.2)[0], 'unsolicited meter data')
                f.require(meter['recorder_identity'](d, proc.pid) == recorder, 'recorder duplicated or replaced')
            eof(proc)
            f.until('recorder reaped at EOF', lambda: not Path(f'/proc/{recorder[0]}').exists() and not audio['recordings'](d))
            passed(label, ready='0x86', meter=data.hex(), recorder_pid=recorder[0], exit=0)


def output_loss(connector, shader):
    # Passing --fb keeps the Xvfb screen itself at its native size while
    # disabling its sole CRTC. Re-enable it before testing the next version.
    def mode(value):
        desktop.run('xrandr', '--fb', '800x600', '--output', connector,
                    *(['--mode', value] if value else ['--off']))

    restart = paint(desktop, 'reconnect', meter['source'](1, '0,1,1'))
    with app('output-reconnect', '--output', connector, restart) as proc:
        uniform(proc, x11.root, NATIVE, (0, 255, 255))
        old = x11.paper()
        restart.unlink()  # A rejoined output must use the resident source.
        mode(None)
        try:
            f.until('old desktop removed after losing CRTC', lambda: not x11.paper())
            uniform(proc, x11.root, NATIVE, (0, 0, 0))
        finally:
            mode('800x600')
        uniform(proc, x11.root, NATIVE, (0, 255, 255))
        new = x11.paper()
        f.require(new and old and old != new, 'renderer failed to replace the output window')
        passed('standalone-randr-reconnect', old=hex(old), new=hex(new))

    for version, op in ((1, 4), (2, 1)):
        initial = shader if version == 1 else paint(desktop, 'loss-bundle', meter['source'](2, '1,0,1'))
        flags = [initial] if version == 1 else ['--bundle', initial]
        settings = {'PAPERTOY_MANAGED_PARAMS': '1'} if op == 4 else {}
        with app(f'pt{version}-output-loss', '--all-displays', *flags, managed=True, extra=settings) as proc:
            packet(proc, version, 0x84 if op == 4 else 0x80)
            if op == 4:
                send(proc, version, 4, 1, 0x85, meter['DIM'])
            else:
                send(proc, version, 1, 1, 0x81, meter['source'](2, '0,1,1'))
            mode(None)
            try:
                status = 0x96 if version == 1 else 0x95
                packet(proc, version, status)
                exited(proc, 3)
                passed(f'pt{version}-output-loss', status=hex(status), operation='SET_PARAMS' if op == 4 else 'APPLY', exit=3)
            finally:
                mode('800x600')


def ephemeral_clock_address():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as reserved:
        reserved.bind(('127.0.0.1', 0))
        return reserved.getsockname()


def wait_clock_color(proc, label, predicate, timeout):
    deadline = time.monotonic() + timeout
    color = None
    while time.monotonic() < deadline:
        f.checkpoint()
        f.require(proc.poll() is None, f'clock renderer exited: {proc.returncode}')
        color = x11.pixel(x11.root, NATIVE[0] // 2, NATIVE[1] // 2)
        if predicate(*color):
            return color
        time.sleep(0.003)
    raise f.Failure(f'{label}: timed out, last pixel was {color}')


def beat_clock():
    shader = paint(desktop, 'beat-clock', '''
void mainImage(out vec4 c, in vec2 p) {
    c = vec4(iAudioBeat, iAudioBarAccent, 0.2 + 0.8 * iAudioActive, 1.0);
}
''')
    marker = desktop.root / 'capture-attempted'
    for name in ('wpctl', 'pw-dump', 'pw-record'):
        tool = desktop.cwd / name
        tool.write_text(f'#!/bin/sh\nprintf "%s\\n" "${{0##*/}} $*" >> "{marker}"\n')
        if name == 'pw-dump':
            with tool.open('a') as report:
                print('''printf '%s\\n' '[{"type":"PipeWire:Interface:Node","info":{"props":{"node.name":"fake-mic","media.class":"Audio/Source"}}}]' ''', file=report)
        tool.chmod(0o700)

    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
        address = ephemeral_clock_address()
        with app('beat-clock', '--beat-clock', str(address[1]), '--audio-time-reactive',
                 '--frame-rate', '120', '--resolution', '32x32', shader,
                 extra={'PATH': str(desktop.cwd)}) as proc:
            f.until('clock shader window', x11.paper)
            idle = lambda r, g, b: r == g == 0 and 50 <= b <= 52
            wait_clock_color(proc, 'shader rendered before first packet', idle, 6)
            udp.sendto(b'PAPERBEAT/1 60 64.5 4 1 1000 artery', address)
            wait_clock_color(proc, 'initial lock between beats', lambda r, g, b: r < 3 and g < 3 and b == 255, 0.4)
            beat = wait_clock_color(proc, 'interpolated next beat', lambda r, g, b: r > 55 and g < 3 and b == 255, 0.7)
            faded = wait_clock_color(proc, 'stale tail', lambda r, g, b: 60 < b < 245, 2.0)
            wait_clock_color(proc, 'expired clock', idle, 0.5)
            udp.sendto(b'{"v":1,"bpm":60,"beat":67.75,"quantum":4,"playing":true,"ts_ns":2000}', address)
            downbeat = wait_clock_color(proc, 'downbeat after JSON relock', lambda r, g, b: r > 55 and g > 55 and b == 255, 0.6)
            udp.sendto(b'PAPERBEAT/1 60 68 4 0 3000 artery', address)
            wait_clock_color(proc, 'stopped clock', idle, 0.4)
            f.require(not marker.exists(), 'clock-only mode started a PipeWire tool')
            proc.terminate()
            exited(proc, 0)
            passed('beat-clock text lock, stale fade, JSON relock, stop and no capture',
                   pulse=beat, fade=faded, bar=downbeat)

        hud_probe = desktop.root / 'hud-state.so'
        desktop.run('cc', '-std=c11', '-Wall', '-Wextra', '-Werror', '-shared', '-fPIC',
                    Path(__file__).resolve().with_name('audio-overlay-state.c'), '-o', hud_probe, '-ldl')
        ground_shader = paint(desktop, 'beat-clock-hud', 'void mainImage(out vec4 c, in vec2 p) { c = vec4(128, 104, 80, 255) / 255.0; }')
        ground = (128, 104, 80)
        address = ephemeral_clock_address()
        # At NATIVE 800x600: scale=0.75, margin=9. Base pill ends at x=87;
        # expanded LOCK <BPM> badge spans x=87..150, y_x11=560..590.
        badge_px = (120, 575)
        glass_px = (60, 575)
        with app('beat-clock-hud', '--beat-clock', str(address[1]), '--no-audio',
                 '--audio-overlay', '--frame-rate', '60', ground_shader,
                 extra={'PATH': str(desktop.cwd), 'LD_PRELOAD': str(hud_probe)}) as proc:
            f.until('beat-clock HUD window', x11.paper)
            f.until('beat-clock HUD idle glass and bare badge zone',
                    lambda: x11.pixel(x11.root, *glass_px) != ground and x11.pixel(x11.root, *badge_px) == ground, timeout=6)
            log_text = (desktop.logs / 'beat-clock-hud.log').read_text()
            f.require('HUD restored GL state: 1 0 1 0 0' in log_text.splitlines(), f'missing HUD GL state check: {log_text}')
            udp.sendto(b'PAPERBEAT/1 124 64 4 1 1000 artery', address)
            locked_color = f.until('beat-clock HUD lock badge visible',
                                   lambda: (c := x11.pixel(x11.root, *badge_px)) != ground and c, timeout=2)
            f.until('beat-clock HUD lock badge fades back to bare wallpaper when stale',
                    lambda: x11.pixel(x11.root, *badge_px) == ground, timeout=4.5)
            f.require(not marker.exists(), 'clock+overlay mode started a PipeWire tool')
            proc.terminate()
            exited(proc, 0)
            passed('beat-clock HUD lock badge expands, restores GL state, and fades on stale',
                   badge_pixel=locked_color, settled=ground)

        pipeline = desktop.root / 'beat-clock-source.toml'
        config = f'''[[passes]]
kind = base
path = "{shader.name}"
channels = ["0=audio"]

[audio]
enabled = {{}}
capture = source
target = "fake-mic"
'''
        for label, enabled, flags, expect_capture in (
                ('disabled-source', 'false', ['--audio-reactive'], False),
                ('clock-only-source', 'true', [], False),
                ('no-audio-source', 'true', ['--audio-reactive', '--no-audio'], False),
                ('enabled-source', 'true', ['--audio-reactive'], True)):
            pipeline.write_text(config.format(enabled))
            address = ephemeral_clock_address()
            with app(label, '--beat-clock', str(address[1]), '--pipeline', pipeline, *flags,
                     '--resolution', '32x32', extra={'PATH': str(desktop.cwd)}) as proc:
                wait_clock_color(proc, f'{label}: pipeline renders', idle, 6)
                udp.sendto(b'PAPERBEAT/1 60 64.5 4 1 0', address)
                wait_clock_color(proc, f'{label}: pipeline locks', lambda r, g, b: b == 255, 1)
                if expect_capture:
                    f.until('fake microphone recorder attempt', lambda: marker.exists()
                            and 'pw-record --target fake-mic' in marker.read_text())
                proc.terminate()
                exited(proc, 0)
                f.require(marker.exists() == expect_capture, f'{label}: unexpected recorder policy: '
                          f'{marker.read_text() if marker.exists() else "no attempt"}')
                passed(f'beat-clock pipeline {label}', recorder_attempt=expect_capture)
    for name in ('wpctl', 'pw-dump', 'pw-record'):
        (desktop.cwd / name).unlink()


def beat_clock_hybrid(tone):
    d = desktop
    shader = paint(d, 'beat-clock-hybrid', '''
void mainImage(out vec4 c, in vec2 p) {
    float fft = texelFetch(iChannel0, ivec2(3, 0), 0).r;
    c = vec4(iAudioBarAccent, iAudioBass > 0.2 ? 1.0 : 0.0, 0.2 + 0.8 * fft, 1.0);
}
''')
    endpoint = audio['A'] + ':monitor'
    edges = [(f'pw-play:output_{ch}', f"{audio['A']}:playback_{ch}") for ch in ('FL', 'FR')]
    address = ephemeral_clock_address()
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp, \
            audio['watch'](d, 'beat-clock-hybrid', [endpoint], playback_edges=edges), \
            app('beat-clock-hybrid', '--beat-clock', str(address[1]), *meter['DESKTOP'],
                '--channel', '0=audio', '--frame-rate', '120', '--resolution', '32x32', shader) as proc:
        audio['linked'](d, endpoint)
        uniform(proc, x11.root, NATIVE, (0, 0, 51))
        with d.process('beat-clock-tone', 'pw-play', '--target', audio['A'], tone, service=False):
            spectral = wait_clock_color(proc, 'hybrid bass and FFT before clock', lambda r, g, b: r == 0 and g == 255 and b > 200, 3)
            udp.sendto(b'PAPERBEAT/1 60 67.75 4 1 1000 artery', address)
            combined = wait_clock_color(proc, 'hybrid downbeat, bass and FFT', lambda r, g, b: r > 55 and g == 255 and b > 200, 0.6)
        proc.terminate()
        exited(proc, 0)
        passed('beat-clock hybrid keeps PipeWire bass and FFT during a downbeat', spectral=spectral, combined=combined)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--renderer', required=True, type=Path)
    parser.add_argument('--egl-vendor', type=Path)
    parser.add_argument('--evidence', type=Path)
    parser.add_argument('--isolate-app-path', action='store_true')
    parser.add_argument('--beat-clock-only', action='store_true', help='run only the loopback clock scenario, without PipeWire')
    args = parser.parse_args()
    args.renderer = args.renderer.resolve(strict=True)
    if args.egl_vendor:
        args.egl_vendor = args.egl_vendor.resolve(strict=True)
    logs = args.evidence or Path(tempfile.mkdtemp(prefix='x11-smoke-'))
    if args.evidence:
        logs.mkdir(parents=True, exist_ok=False)
    print(f'Package: {args.renderer}\nEvidence: {logs}', flush=True)
    global desktop, x11
    with tempfile.TemporaryDirectory(prefix='pt-x11-') as tmp, contextlib.ExitStack() as stack:
        desktop = f.Desktop(Path(tmp), logs, args)
        connector = start_xvfb(desktop, stack)
        x11 = X11(desktop.env['DISPLAY'])
        stack.callback(x11.XCloseDisplay, x11.d)
        beat_clock()
        if not args.beat_clock_only:
            base = paint(desktop, 'base', meter['source'](1, '1,0,1'))
            backend_and_pixels(connector, base)
            desktop_style(base)
            scaling(base)
            embed()
            embed_visibility()
            dismiss(base)
            presentation_fault(connector)
            managed_tests(connector, stack)
            output_loss(connector, base)
    f.checkpoint()
    print(f'PASS {CHECKS} X11 scenarios, {PACKETS} managed packets; private runtime removed', flush=True)


if __name__ == '__main__':
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, f.interrupt)
    main()

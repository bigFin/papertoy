"""Private headless Sway, frame sampling and managed renderer protocol helpers."""

import json
import os
from pathlib import Path
import runpy
import select
import struct
import time

# Share one signal checkpoint and isolated compositor with the reconnect test.
reconnect = runpy.run_path(str(Path(__file__).with_name('output-reconnect.py')))
Desktop, until, Failure = (reconnect[k] for k in ('Desktop', 'until', 'Failure'))
center, start_sway, sway = (reconnect[k] for k in ('center', 'start_sway', 'command'))
checkpoint, interrupt = (reconnect['smoke'][k] for k in ('checkpoint', 'interrupt'))
TARGET, PEER = 'HEADLESS-1', 'HEADLESS-2'
MAGENTA, CYAN = (255, 0, 255), (0, 255, 255)
HEADER = struct.Struct('>2sBBQI')


def require(condition, message):
    if not condition:
        raise Failure(message)


def receipt(d, event, **info):
    print(event, json.dumps(info), flush=True)
    with (d.logs / 'events.jsonl').open('a') as f:
        print(json.dumps({'event': event, **info}), file=f)


def frame(d, output):
    d.output = output
    return d.frame()


def pixels(d, label, output, want=None):
    """Use the compositor output, not the window preview, child logs, or app-reported state."""
    def sample():
        w, h, data, ppm = frame(d, output)
        points = [(2, 2), (w-3, 2), (2, h-3), (w-3, h-3)]
        points.append((w//2, h//2))
        rgb = [tuple(data[(y*w+x)*3:(y*w+x)*3+3]) for x, y in points]
        if all(color == (want or rgb[0]) for color in rgb):
            (d.logs / f'{label}.ppm').write_bytes(ppm)
            receipt(d, label, output=output, points=points, rgb=rgb)
            return rgb[0]
        (d.logs / f'{label}-last.ppm').write_bytes(ppm)
    return until(f'{label}: {want} on {output}', sample)


def renderer_env(d):
    return {'__EGL_VENDOR_LIBRARY_FILENAMES': str(d.args.egl_vendor)} if d.args.egl_vendor else {}


def wire(op, ident, payload=b''):
    return HEADER.pack(b'PT', 1, op, ident, len(payload)) + payload


def read_exact(fd, n, label, *, timeout=4):
    answer = b''
    deadline = time.monotonic() + timeout
    while len(answer) < n:
        checkpoint()
        if not select.select([fd], [], [], max(0, deadline-time.monotonic()))[0]:
            raise Failure(f'timed out awaiting {label}')
        part = os.read(fd, n-len(answer))
        if not part:
            raise Failure(f'unexpected EOF awaiting {label}')
        answer += part
    return answer


def checked_shader(color):
    # Exercise configured buffer size, not logical output size. Also make a
    # missing indexed UBO on rollback observable instead of drawing a constant.
    source = (Path(__file__).with_name('fixtures') / (color + ' field.glsl')).read_bytes()
    return source.replace(b'fragColor =', b'if (any(notEqual(iResolution.xy, vec2(321,181))) || iFrameRate != 8.) { fragColor = vec4(1,0,0,1); return; }\n    fragColor =')

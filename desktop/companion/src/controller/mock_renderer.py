#!/usr/bin/env python3
"""A v1 protocol peer for the controller tests, not a graphics or audio fixture."""
import os
from pathlib import Path
import struct
import sys
import time

root = Path(__file__).parent
pid = os.getpid()
wire = struct.Struct('>2sBBQI')

def send(op, request):
    sys.stdout.buffer.write(wire.pack(b'PT', 1, op, request, 0))
    sys.stdout.buffer.flush()

def gate(phase):
    if not (root / ('hold-' + phase)).exists():
        return
    (root / ('at-' + phase)).touch()
    while (root / ('hold-' + phase)).exists():
        time.sleep(0.005)

previous = root / 'pid'
if previous.exists():
    assert not Path('/proc', previous.read_text()).exists(), 'overlapping renderer children'
previous.write_text(str(pid))
shader = Path(sys.argv[-1])
assert os.getenv('PAPERTOY_MANAGED') == '1'
assert shader.parent == root and shader.suffix == '.glsl'
(root / 'argv').write_text('\n'.join(sys.argv[1:-1]))
(root / 'source').write_bytes(shader.read_bytes())
if (root / 'absent').exists():
    send(0x95, 0)
    sys.exit(3)
gate('ready')
send(0x80, 0)
while header := sys.stdin.buffer.read(wire.size):
    magic, version, op, request, size = wire.unpack(header)
    assert (magic, version) == (b'PT', 1)
    body = sys.stdin.buffer.read(size)
    if op == 1:
        (root / 'apply-source').write_bytes(body)
        if body == b'lose':
            send(0x96, 0)
            sys.exit(3)
        if body == b'reject':
            send(0x90, request)
        else:
            gate('swapped')
            send(0x81, request)
    elif op in (2, 3):
        assert not body
        send(0x80 + op, request)
    else:
        raise ValueError(op)

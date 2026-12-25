#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Exercise opt-in PT1 and PT2 meters on private headless Sway and PipeWire."""
import argparse
import contextlib
import math
import os
from pathlib import Path
import runpy
import select
import signal
import socket
import struct
import subprocess as sp
import tempfile
import time
import wave
from types import SimpleNamespace

from bundle_fixture import encode, manifest
import app_capture_fixture
import wayland_fixture as f

audio = runpy.run_path(str(Path(__file__).with_name('audio-privacy.py')))
DESKTOP = ['--audio-reactive', '--audio-capture', 'sink']
FULL = bytes.fromhex('016400000064008700640000')
DIM = bytes.fromhex('013200000064008700640000')
METER_INTERVAL_NS = 100_000_000


def wire(version, op, seq, data=b''):
    return f.HEADER.pack(b'PT', version, op, seq, len(data)) + data


@contextlib.contextmanager
def child(d, label, version, path, flags, params, meter, ready, error=None, on_eof=None,
          resolution='160x90', reply_timeout=4, beat_clock=False, ready_caps=None, extra_env=None):
    env = {**d.env, **f.renderer_env(d), 'PAPERTOY_MANAGED': '1'}
    if params:
        env['PAPERTOY_MANAGED_PARAMS'] = '1'
    if meter:
        env['PAPERTOY_MANAGED_METER'] = '1'
    if beat_clock:
        env['PAPERTOY_MANAGED_BEAT_CLOCK'] = '1'
    if d.args.isolate_app_path:
        env['PATH'] = str(d.cwd)
    env.update(extra_env or {})
    log_path = d.logs / (label + '.log')
    with log_path.open('wb') as log, sp.Popen(
            [d.args.renderer, '--output', f'id={f.TARGET},resolution={resolution},frame-rate=10',
             *flags, *(['--bundle'] if version == 2 else []), path],
            cwd=d.cwd, env=env, stdin=sp.PIPE, stdout=sp.PIPE, stderr=log, start_new_session=True) as proc:
        fd = proc.stdout.fileno()

        def expected_size(status):
            if status == 0x88:
                return 8
            if status == 0x8a:
                return 4
            if status == 0x8b:
                return 17
            return 0

        def read(seq, *statuses):
            header = f.read_exact(fd, f.HEADER.size, f'{label} {seq}', timeout=reply_timeout)
            magic, ver, status, got_seq, size = f.HEADER.unpack(header)
            f.require((magic, ver, got_seq) == (b'PT', version, seq) and status in statuses
                      and size == expected_size(status), f'{label}: unexpected {header.hex()}')
            payload = f.read_exact(fd, size, f'{label} payload')
            f.receipt(d, label, version=version, status=hex(status), seq=seq, payload=payload.hex())
            return payload

        def send(op, seq, status, data=b''):
            proc.stdin.write(wire(version, op, seq, data))
            proc.stdin.flush()
            return read(seq, *status) if isinstance(status, tuple) else read(seq, status)

        try:
            # Software EGL startup can take longer than a control round trip.
            f.require(select.select([fd], [], [], 12)[0], f'{label}: timed out waiting for READY')
            ready_payload = read(0, ready)
            if ready == 0x8a:
                f.require(ready_caps is not None, f'{label}: ready_caps expected for 0x8a READY')
                got_caps = struct.unpack('<I', ready_payload)[0]
                f.require(got_caps == ready_caps, f'{label}: expected caps {ready_caps:#x}, got {got_caps:#x}')
            yield proc, read, send
            proc.stdin.close()
            status = proc.wait(timeout=4)
            f.require(select.select([fd], [], [], 4)[0], f'{label}: stdout did not close')
            f.require(not os.read(fd, 1), f'{label}: unsolicited output')
            if error:
                f.require(status != 0 and f'error: {error}' in log_path.read_text(),
                          f'{label}: expected {error}, got exit {status}')
            else:
                f.require(status == 0, f'{label}: child exit {status}')
                if on_eof:
                    on_eof()
        except BaseException:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(proc.pid, signal.SIGKILL)
            proc.wait(timeout=4)
            raise


def source(version, rgb):
    glsl = f'void mainImage(out vec4 c, in vec2 p) {{ c=vec4({rgb},1); }}'
    if version == 1:
        return glsl.encode()
    return encode(dict(version=1, image=dict(source=glsl, channels=[]), assets=manifest()['assets']))


def new_render_params(d, version, path):
    name = f'pt{version}-new-render-params'
    resolution = '320x90' if version == 1 else '90x320'
    candidate = source(version, '0,1,1')
    # APPLY_WITH_PARAMS can JIT a new shader and recipe on the first draw.
    with child(d, name, version, path, DESKTOP, True, True, 0x86,
               resolution=resolution, reply_timeout=20) as (_, _, send):
        send(6, 1, 0x87)
        send(4, 1, 0x97, bytes.fromhex('016402090664008700640000'))  # style 9
        send(5, 2, 0x97, bytes.fromhex('016402061164008700640000') + candidate)  # recipe 17
        prism = bytes.fromhex('013202050664008700640000')  # aurora, prism-bloom
        send(4, 3, 0x85, prism)
        f.pixels(d, name + '-prepared', f.TARGET, (255, 0, 255))
        send(7, 3, 0x89)  # No capture server; meter still has its own ID space.
        send(2, 3, 0x82)
        f.pixels(d, name + '-prism', f.TARGET, (128, 0, 128))
        bass = bytes.fromhex('016402060764008700640000')  # liquid, bass-ripple
        send(5, 4, 0x81, bass + candidate)
        f.pixels(d, name + '-bass', f.TARGET, f.CYAN)
        send(3, 4, 0x83)
        f.pixels(d, name + '-restored', f.TARGET, (128, 0, 128))
        kaleido = bytes.fromhex('016402050864008700640000')  # aurora, kaleido-pulse
        send(5, 5, 0x81, kaleido + candidate)
        send(2, 5, 0x82)
        f.pixels(d, name + '-kaleido', f.TARGET, f.CYAN)

        send(4, 6, 0x85, bytes.fromhex('013202070664008700640000'))  # prism, prism-bloom
        f.pixels(d, name + '-prism-style-prepared', f.TARGET, f.CYAN)
        send(2, 6, 0x82)
        f.pixels(d, name + '-prism-style-final', f.TARGET, (0, 128, 128))
        send(5, 7, 0x81, bytes.fromhex('016402080864008700640000') + candidate)  # vortex, kaleido-pulse
        f.pixels(d, name + '-vortex-style-swapped', f.TARGET, f.CYAN)
        send(2, 7, 0x82)
        f.pixels(d, name + '-vortex-style-final', f.TARGET, f.CYAN)
        for seq, recipe_id in enumerate((11, 12, 13, 14, 15, 16), 8):
            send(4, seq, 0x85, bytes.fromhex(f'01640208{recipe_id:02x}64008700640000'))
            send(2, seq, 0x82)
            f.pixels(d, f'{name}-recipe-{recipe_id}', f.TARGET, f.CYAN)


def tone(d, seconds=10, name='tone', amplitude=12000):
    path = d.root / (name + '.wav')
    period = b''.join(struct.pack('<hh', x, x) for x in
                      (int(amplitude * math.sin(2 * math.pi * i / 400)) for i in range(400)))
    with wave.open(str(path), 'wb') as out:
        out.setparams((2, 2, 48000, 0, 'NONE', 'not compressed'))
        out.writeframes(period * (120 * seconds))
    return path


def recorder_identity(d, renderer_pid):
    # The audio supervisor spawns pw-record from its own thread, so check
    # every renderer task, not just the main thread's children.
    pids = set()
    for children in Path(f'/proc/{renderer_pid}/task').glob('*/children'):
        with contextlib.suppress(FileNotFoundError):
            for pid in children.read_text().split():
                with contextlib.suppress(FileNotFoundError):
                    argv0 = Path(f'/proc/{pid}/cmdline').read_bytes().split(b'\0', 1)[0]
                    if os.path.basename(argv0) == b'pw-record':
                        pids.add(int(pid))
    streams = audio['recordings'](d)
    f.require(len(pids) == len(streams) == 1,
              f'expected one pw-record child and stream, found PIDs {pids}, streams {streams}')
    return next(iter(pids)), next(iter(streams))


def check_meter_rate(d, name, version, proc, read, send):
    # Enclose all renderer writes between the first send and the last reply.
    # A 10 Hz meter can send at most 1 + floor(elapsed / 100 ms) data replies.
    start = end = time.monotonic_ns()
    requests = data = 0
    last_data_start = None
    while end - start < 4 * METER_INTERVAL_NS:
        sent = time.monotonic_ns()
        payload = send(7, 100 + requests, (0x88, 0x89))
        end = time.monotonic_ns()
        requests += 1
        if payload:
            if last_data_start is not None:
                f.require(end - last_data_start >= METER_INTERVAL_NS,
                          f'{name}: consecutive data replies less than 100 ms apart')
            last_data_start = sent
            data += 1
        time.sleep(0.005)
    elapsed = end - start
    max_data = 1 + elapsed // METER_INTERVAL_NS
    f.require(2 <= data <= max_data < requests,
              f'{name}: {data} data / {requests} requests in {elapsed / 1e6:.1f} ms; ceiling {max_data}')
    f.receipt(d, name + '-rate', elapsed_ms=elapsed / 1e6, requests=requests, data=data, max_data=max_data)

    # Send the controls in one batch. Only count a probe if the first sample
    # got data and the whole exchange completed strictly inside its cooldown.
    def toggle_inside_cooldown():
        probes = range(93, 97)
        records = [(7, 90), (8, 91), (6, 92), *((7, seq) for seq in probes)]
        sent = time.monotonic_ns()
        proc.stdin.write(b''.join(wire(version, op, seq) for op, seq in records))
        proc.stdin.flush()
        first = read(90, 0x88, 0x89)
        read(91, 0x87)
        read(92, 0x87)
        after_toggle = [read(seq, 0x88, 0x89) for seq in probes]
        elapsed = time.monotonic_ns() - sent
        if not first or elapsed >= METER_INTERVAL_NS:
            return False
        f.require(not any(after_toggle), f'{name}: disable/enable reset the cooldown')
        f.receipt(d, name + '-cooldown', elapsed_ms=elapsed / 1e6, unavailable=len(after_toggle))
        return True

    f.until(name + ' disable/enable inside meter cooldown', toggle_inside_cooldown)


def live(d, version, path, wav):
    name = f'pt{version}-live'
    endpoint = audio['A'] + ':monitor'
    play_edges = [(f'pw-play:output_{ch}', f"{audio['A']}:playback_{ch}") for ch in ('FL', 'FR')]

    def check_eof():
        pid, serial = shutdown_recorder
        f.until(name + ' recorder process and stream to disappear after stdin EOF',
                lambda: not Path(f'/proc/{pid}').exists() and not audio['recordings'](d), timeout=4)
        f.receipt(d, name + '-eof', recorder_pid=pid, recorder_serial=serial, process_gone=True, stream_gone=True)

    with audio['watch'](d, name, [endpoint], playback_edges=play_edges), \
            child(d, name, version, path, DESKTOP, True, True, 0x86, on_eof=check_eof) as (proc, read, send):
        audio['linked'](d, endpoint)
        recorder = recorder_identity(d, proc.pid)
        f.require(not select.select([proc.stdout], [], [], 0.25)[0], f'{name}: pre-enable push')
        send(7, 800, 0x89)
        send(6, 900, 0x87)
        send(6, 900, 0x87)
        send(7, 1, 0x89)  # Enable does not synthesize a sample in a quiet graph.

        def active_sample():
            data = send(7, 1, (0x88, 0x89))
            if data:
                f.require(data[0] > 0 and data[1] > 0 and data[7] == 255,
                          f'{name}: invalid level/bass/active {data.hex()}')
            return data

        with d.process(name + '-tone', 'pw-play', '--target', audio['A'], wav, service=False):
            f.until(name + ' tone meter data', active_sample)
            f.require(not select.select([proc.stdout], [], [], 0.25)[0], f'{name}: live push')
            check_meter_rate(d, name, version, proc, read, send)

            send(4, 1, 0x85, DIM)
            send(7, 1, (0x88, 0x89))
            send(2, 1, 0x82)
            f.pixels(d, name + '-dim', f.TARGET, (128, 0, 128))
            candidate = source(version, '0,1,1')
            send(1, 2, 0x81, candidate)
            send(8, 999, 0x87)
            send(8, 999, 0x87)
            send(7, 2, 0x89)
            send(3, 2, 0x83)
            f.pixels(d, name + '-rollback', f.TARGET, (128, 0, 128))
            send(5, 3, 0x81, FULL + candidate)
            send(6, 3, 0x87)
            f.until(name + ' reenabled meter data', active_sample)
            send(2, 3, 0x82)
            f.pixels(d, name + '-final', f.TARGET, f.CYAN)
            f.require(recorder_identity(d, proc.pid) == recorder, f'{name}: meter replaced or duplicated the recorder')
        # Wait past both the reply cap and the capture stall limit so the
        # unavailable reply cannot be explained by rate limiting.
        time.sleep(0.6)
        send(7, 1, 0x89)
        send(8, 3, 0x87)
        f.require(not select.select([proc.stdout], [], [], 0.25)[0], f'{name}: post-disable push')
        shutdown_recorder = recorder_identity(d, proc.pid)


def per_app(d, version, path):
    @contextlib.contextmanager
    def launch(label, name, env):
        label = f'pt{version}-app-{label}'
        if name is None:
            with child(d, label, version, path, [], True, True, 0x84, extra_env=env) as (proc, _, _):
                yield SimpleNamespace(quiet=lambda: proc.poll() is None)
            return
        capture = ['--audio-reactive', '--audio-capture', 'desktop', '--audio-app', name]
        with child(d, label, version, path, capture, True, True, 0x86, extra_env=env) as (_, _, send):
            send(6, 1, 0x87)

            def sample():
                time.sleep(0.12)  # Do not confuse rate limiting with silence.
                return send(7, 1, (0x88, 0x89))

            def loud():
                data = sample()
                return f'{data[0]}/{data[6]}' if data and data[0] and data[6] else None

            yield SimpleNamespace(quiet=lambda: not sample(), loud=loud,
                                  logs=(d.logs / (label + '.log')).read_bytes)

    label = f'native{version}'
    app_capture_fixture.verify(d.root / label, d.env, launch, faults=version == 1, evidence=d.logs / label)


def free_udp_port():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.bind(('127.0.0.1', 0))
        return sock.getsockname()[1]


def unpack_clock_status(payload):
    return struct.unpack('<BIIIHH', payload)


def beat_clock_telemetry(d, version, path):
    # Legacy peer without PAPERTOY_MANAGED_BEAT_CLOCK=1 stays on 0x86 and rejects 0x09.
    with child(d, f'pt{version}-clock-unnegotiated', version, path, DESKTOP, True, True, 0x86,
               error='InvalidControlOperation') as (proc, _, _):
        proc.stdin.write(wire(version, 9, 1))
        proc.stdin.flush()
        f.require(proc.wait(timeout=4) != 0, f'pt{version}: unnegotiated 0x09 was not fatal')

    # Negotiated capability bitmask matrix (0x8a READY_CAPS) and disabled clock query.
    for label, flags, params, meter, caps in [
            ('clock-only-caps', DESKTOP, False, False, 0x04),
            ('clock-params-caps', DESKTOP, True, False, 0x05),
            ('clock-silent-caps', ['--no-audio', *DESKTOP], True, True, 0x05),
            ('clock-all-caps', DESKTOP, True, True, 0x07)]:
        with child(d, f'pt{version}-{label}', version, path, flags, params, meter, 0x8a,
                   beat_clock=True, ready_caps=caps) as (_, _, send):
            status = unpack_clock_status(send(9, 1, 0x8b))
            f.require(status == (0, 0, 0, 0, 0, 0), f'pt{version}-{label}: expected disabled status, got {status}')

    # Malformed 0x09 queries terminate the control stream.
    for label, seq, length, error in [
            ('clock-invalid-id', 0, 0, 'InvalidTransactionId'),
            ('clock-invalid-length', 1, 1, 'InvalidControlLength')]:
        with child(d, f'pt{version}-{label}', version, path, DESKTOP, True, True, 0x8a,
                   beat_clock=True, ready_caps=0x07, error=error) as (proc, _, _):
            proc.stdin.write(f.HEADER.pack(b'PT', version, 9, seq, length))
            proc.stdin.flush()
            f.require(proc.wait(timeout=4) != 0, f'pt{version}-{label}: malformed 0x09 was not fatal')

    # Live loopback PAPERBEAT/1 UDP lock, interleave with meter + pending trial
    # (ROLLBACK and FINALIZE), 2-second expiry, and relock.
    port = free_udp_port()
    candidate = source(version, '0,1,1')
    name = f'pt{version}-clock-live'
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp, \
            child(d, name, version, path, [*DESKTOP, '--beat-clock', str(port)], True, True, 0x8a,
                  beat_clock=True, ready_caps=0x07, reply_timeout=20) as (_, _, send):
        # Unlocked before any datagrams arrive.
        unlocked = unpack_clock_status(send(9, 10, 0x8b))
        f.require(unlocked == (0x01, 0, 0, 0, 0, port), f'{name}: expected unlocked on {port}, got {unlocked}')

        # Lock via loopback PAPERBEAT/1 UDP datagram.
        udp.sendto(b'PAPERBEAT/1 124.50 64.00 4 1 0 test', ('127.0.0.1', port))
        locked_state = None
        seq = 11

        def is_locked():
            nonlocal locked_state, seq
            seq += 1
            st = unpack_clock_status(send(9, seq, 0x8b))
            if st[0] == 0x07:
                locked_state = st
                return True
            return False

        f.until(f'{name}: beat clock lock', is_locked, timeout=4)
        flags, bpm_centi, bar, beat, phase_milli, got_port = locked_state
        f.require((flags, bpm_centi, got_port) == (0x07, 12450, port)
                  and bar >= 17 and 1 <= beat <= 4 and 0 <= phase_milli <= 999,
                  f'{name}: unexpected locked telemetry {locked_state}')

        # Interleave 0x09 and meter commands with a pending trial -> ROLLBACK.
        send(6, 1, 0x87)
        send(1, 1, 0x81, candidate)
        interleaved = unpack_clock_status(send(9, 1, 0x8b))  # Reuses trial seq 1 in separate namespace.
        f.require(interleaved[0] == 0x07 and interleaved[1] == 12450 and interleaved[5] == port,
                  f'{name}: unexpected telemetry during pending trial {interleaved}')
        send(7, 1, 0x89)
        send(3, 1, 0x83)
        f.pixels(d, name + '-rollback', f.TARGET, (255, 0, 255))

        # Refresh lock, interleave 0x09 during APPLY_WITH_PARAMS -> FINALIZE.
        udp.sendto(b'PAPERBEAT/1 124.50 68.00 4 1 0 test', ('127.0.0.1', port))
        send(5, 2, 0x81, FULL + candidate)
        interleaved2 = unpack_clock_status(send(9, 2, 0x8b))
        f.require(interleaved2[0] == 0x07 and interleaved2[1] == 12450 and interleaved2[5] == port,
                  f'{name}: unexpected telemetry during apply_with_params {interleaved2}')
        send(2, 2, 0x82)
        f.pixels(d, name + '-finalize', f.TARGET, f.CYAN)

        # Wait past the 2-second CLOCK_BOOTTIME expiry window -> unlocked.
        time.sleep(2.15)
        expired = unpack_clock_status(send(9, 30, 0x8b))
        f.require(expired == (0x01, 0, 0, 0, 0, port), f'{name}: expected expired unlocked, got {expired}')

        # Relock with a paused transport packet (playing=0 -> flags=0x03, exact position).
        udp.sendto(b'PAPERBEAT/1 128.25 12.50 4 0 0 test', ('127.0.0.1', port))
        relocked_state = None

        def is_relocked():
            nonlocal relocked_state, seq
            seq += 1
            st = unpack_clock_status(send(9, seq, 0x8b))
            if st[0] == 0x03:
                relocked_state = st
                return True
            return False

        f.until(f'{name}: beat clock relock paused', is_relocked, timeout=4)
        f.require(relocked_state == (0x03, 12825, 4, 1, 500, port),
                  f'{name}: unexpected paused relock telemetry {relocked_state}')


def run(d, stack):
    paths = {v: d.root / f'initial-pt{v}' for v in (1, 2)}
    for v, path in paths.items():
        path.write_bytes(source(v, '1,0,1'))
        for label, flags, params, meter, ready in [
                ('plain', DESKTOP, False, False, 0x80), ('old-params', DESKTOP, True, False, 0x84),
                ('meter-without-params', DESKTOP, False, True, 0x80), ('silent', ['--no-audio', *DESKTOP], True, True, 0x84),
                ('source', ['--audio-reactive', '--audio-capture', 'source'], True, True, 0x84),
                ('mixed', ['--audio-reactive', '--audio-capture', 'both'], True, True, 0x84),
                ('no-capture-server', DESKTOP, True, True, 0x86)]:
            with child(d, f'pt{v}-{label}', v, path, flags, params, meter, ready) as (_, _, send):
                if label == 'no-capture-server':
                    send(6, 1, 0x87)
                    send(7, 2, 0x89)
        for label, negotiated, seq, length, error in [
                ('unnegotiated', False, 1, 0, 'InvalidControlOperation'),
                ('invalid-id', True, 0, 0, 'InvalidTransactionId'),
                ('invalid-length', True, 1, 1, 'InvalidControlLength')]:
            with child(d, f'pt{v}-{label}', v, path, DESKTOP, True, negotiated, 0x86 if negotiated else 0x84,
                       error=error) as (proc, _, _):
                # No body: reject a nonzero length from the header alone.
                proc.stdin.write(f.HEADER.pack(b'PT', v, 7, seq, length))
                proc.stdin.flush()
                f.require(proc.wait(timeout=4) != 0, f'{label}: malformed meter request was not fatal')
        new_render_params(d, v, path)
        beat_clock_telemetry(d, v, path)

    conf = d.config / 'pipewire/pipewire.conf.d/99-synthetic.conf'
    conf.parent.mkdir(parents=True)
    conf.write_text('context.spa-libs = { audiotestsrc = audiotestsrc/libspa-audiotestsrc }')
    audio['private_audio'](d, stack)
    wav = tone(d)
    for v, path in paths.items():
        live(d, v, path, wav)
        per_app(d, v, path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--renderer', required=True, type=Path)
    parser.add_argument('--egl-vendor', type=Path)
    parser.add_argument('--evidence', type=Path)
    parser.add_argument('--isolate-app-path', action='store_true')
    args = parser.parse_args()
    args.renderer = args.renderer.resolve(strict=True)
    logs = args.evidence or Path(tempfile.mkdtemp(prefix='managed-meter-'))
    if args.evidence:
        logs.mkdir(parents=True, exist_ok=False)
    print(f'Package: {args.renderer}\nEvidence: {logs}', flush=True)
    with tempfile.TemporaryDirectory(prefix='pt-') as tmp, contextlib.ExitStack() as stack:
        d = f.Desktop(Path(tmp), logs, args)
        f.start_sway(d, stack)
        run(d, stack)
    f.checkpoint()
    print('PASS PT1/PT2 meters and render params; private runtime removed')


if __name__ == '__main__':
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, f.interrupt)
    main()

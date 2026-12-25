#!/usr/bin/env python3
"""Renderer audio privacy gate. Usage: python3 tests/audio-privacy.py EXE [--egl-vendor JSON].

Needs headless Sway/grim, PipeWire CLI (including pw-play), SPA audiotestsrc, WirePlumber's policy
profile and stdbuf. No bus, hardware discovery, default-device setters or desktop
services. Evidence includes continuous graph events (not just graph snapshots).
"""
import argparse
import contextlib
import hashlib
import json
import math
import os
from pathlib import Path
import re
import runpy
import select
import shutil
import signal
import struct
import subprocess as sp
import sys
import tempfile
import time
import wave

from wayland_fixture import read_exact

S = runpy.run_path(str(Path(__file__).with_name('output-reconnect.py')))
until, Failure = S['until'], S['Failure']
A, B, MIC, SPARE = 'privacy-sink-a', 'privacy-sink-b', 'privacy-source', 'privacy-source-b'
OUTPUT = 'id=HEADLESS-1,resolution=160x90,frame-rate=10'


def require(condition, message):
    if not condition:
        raise Failure(message)


def device(d, name, cls, priority=100):
    factory = 'support.null-audio-sink' if cls == 'Sink' else 'audiotestsrc'
    # Give the synthetic source a full FFT window per graph cycle. Without
    # a latency hint it can exhaust SPA buffers before the recorder reads.
    latency = 'node.latency = 1024/48000' if cls == 'Source' else ''
    d.run('pw-cli', 'create-node', 'adapter', f'{{ factory.name = {factory} node.name = {name} '
          f'media.class = Audio/{cls} priority.session = {priority} {latency} audio.position = [ FL FR ] object.linger = true }}')


def devices(d):
    return {p['node.name']: (x['id'], p['object.serial'], p['media.class'])
            for x in json.loads(d.run('pw-dump', 'Node')) for p in [x['info']['props']]
            if p.get('media.class', '').startswith(('Audio/Sink', 'Audio/Source'))}


def default_is(d, cls, name):
    return f'node.name = "{name}"'.encode() in d.run('wpctl', 'inspect', f'@DEFAULT_AUDIO_{cls.upper()}@', check=False)


def private_audio(d, stack, suffix=''):
    stack.enter_context(d.process('pipewire' + suffix, 'pipewire'))
    until('private PipeWire socket', lambda: (d.runtime / 'pipewire-0').is_socket())
    stack.enter_context(d.process('wireplumber' + suffix, 'wireplumber', '-p', 'policy'))
    device(d, A, 'Sink', 900)
    device(d, B, 'Sink', 100)
    device(d, MIC, 'Source', 900)
    device(d, SPARE, 'Source', 100)
    until('private default endpoints', lambda: default_is(d, 'Sink', A) and default_is(d, 'Source', MIC))
    actual = devices(d)
    require({k: v[2] for k, v in actual.items()} == {A: 'Audio/Sink', B: 'Audio/Sink', MIC: 'Audio/Source',
                                                      SPARE: 'Audio/Source'}, f'unexpected audio devices: {actual}')
    return actual


@contextlib.contextmanager
def watch(d, label, allowed=(), silent=False, playback_edges=()):
    """Subscribe before launch; fence both subscriptions with a new port/node after cleanup."""
    nodes, links = [d.logs / (label + ext + '.log') for ext in ('-nodes', '-links')]
    with d.process(label + '-nodes', 'stdbuf', '-oL', 'pw-mon', '-N', '-a'), \
            d.process(label + '-links', 'stdbuf', '-oL', 'pw-link', '-lom'):
        until('graph subscriptions', lambda: MIC in nodes.read_text() and SPARE + ':capture_' in links.read_text())
        yield
        fence = 'privacy-event-fence-' + label
        device(d, fence, 'Sink', 1)
        try:
            until('ordered graph event fence', lambda: fence in nodes.read_text() and fence + ':monitor_' in links.read_text())
        finally:
            d.run('pw-cli', 'destroy', str(devices(d)[fence][0]))
        if silent:
            require('media.class = "Stream/Input/Audio"' not in nodes.read_text(), label + ': record stream opened')
        # This private graph has no other clients making links. Check every added
        # edge, including temporary ones that disappeared before a snapshot.
        last, edges = None, set()
        for line in links.read_text().splitlines():
            if line.startswith(('+', '*', '-')) and not line[1:].startswith(' '):
                last = line[1:]
            if re.match(r'^\+\s+\|-> ', line):
                edges.add((last, line.split('|-> ', 1)[1]))
        expected = {(f'{endpoint}_{ch}', 'pw-record:input_' + ch) for endpoint in allowed for ch in ('FL', 'FR')}
        expected.update(playback_edges)
        require(edges == expected, f'{label}: observed {sorted(edges)}, expected {sorted(expected)}')
        print(f'PASS {label}: {sorted(edges)}' + ('; no record node' if silent else ''), flush=True)


def linked(d, endpoint):
    def both():
        text = d.run('pw-link', '-lo').decode()
        return all(re.search(rf'^{endpoint}_{ch}\n\s+\|-> pw-record:input_{ch}$', text, re.M) for ch in ('FL', 'FR'))
    until('stereo links from ' + endpoint, both, timeout=18)


@contextlib.contextmanager
def renderer(d, label, args, *, managed=False, all_displays=False, extra=None, shutdown=None,
             binary=None, ignore_sigchld=False):
    env = {**d.env, **(extra or {}), 'WAYLAND_DEBUG': 'client'}
    if managed:
        env['PAPERTOY_MANAGED'] = '1'
    if d.args.egl_vendor:
        env['__EGL_VENDOR_LIBRARY_FILENAMES'] = str(d.args.egl_vendor)
    log = d.logs / (label + '.log')
    with log.open('wb') as err:
        target = ['--all-displays', '--resolution', '160x90', '--frame-rate', '10'] if all_displays else ['--output', OUTPUT]
        p = sp.Popen([binary or d.args.binary, *target, *args], cwd=d.cwd, env=env, stdin=sp.PIPE,
                     stdout=sp.PIPE, stderr=err, start_new_session=True,
                     preexec_fn=(lambda: signal.signal(signal.SIGCHLD, signal.SIG_IGN)) if ignore_sigchld else None)
        assert p.stdin is not None and p.stdout is not None
        try:
            d.children[label] = p
            def painting():
                d.check()
                return b'.attach(wl_buffer' in log.read_bytes()
            until(label + ' attaches a buffer', painting)
            if managed:
                ready = 0x84 if env.get('PAPERTOY_MANAGED_PARAMS') == '1' else 0x80
                require(select.select([p.stdout], [], [], 3)[0] and p.stdout.read(16) == struct.pack('>2sBBQI', b'PT', 1, ready, 0, 0),
                        'expected managed READY')
            yield p
            d.check()
            if shutdown:
                # Keep the group alive: only the renderer may stop its recorders.
                if shutdown == 'term':
                    p.terminate()
                else:
                    p.stdin.close()
                require(p.wait(timeout=3) == 0, label + ': renderer did not exit cleanly')
                require(not recordings(d, check=False), label + ': recording streams survived shutdown')
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(p.pid, 0)
                    raise Failure(label + ': child survived renderer')
        finally:
            d.children.pop(label)
            p.stdin.close()
            with contextlib.suppress(ProcessLookupError):
                os.killpg(p.pid, signal.SIGTERM)
            try:
                p.wait(timeout=2)
            finally:
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(p.pid, signal.SIGKILL)
                p.wait(timeout=2)
                p.stdout.close()


def recordings(d, check=True):
    if check:
        d.check()
    graph = json.loads(sp.check_output(['pw-dump', 'Node'], cwd=d.cwd, env=d.env, timeout=5))
    return {n['info']['props']['object.serial'] for n in graph
            if n['info']['props'].get('media.class') == 'Stream/Input/Audio'}


def ignored_sigchld(d, binary, env, shader, helpers):
    def children(proc):
        ids = set()
        for tasks in Path(f'/proc/{proc.pid}/task').glob('*/children'):
            with contextlib.suppress(FileNotFoundError):
                ids.update(int(pid) for pid in tasks.read_text().split())
        return ids

    def logged(label, needle):
        return needle in (d.logs / (label + '.log')).read_bytes()

    args = ['--audio-reactive', shader]
    kwargs = dict(binary=binary, extra={**env, 'PATH': str(helpers)}, shutdown='term', ignore_sigchld=True)
    with renderer(d, 'sigchld-missing-wpctl', args, **kwargs) as p:
        until('missing wpctl with ignored SIGCHLD', lambda: logged('sigchld-missing-wpctl', b'not found in PATH') and not children(p))
    wpctl = helpers / 'wpctl'
    wpctl.write_text(f'#!{shutil.which("bash")}\nexec {shutil.which("sleep")} 30\n')
    wpctl.chmod(0o755)
    with renderer(d, 'sigchld-timeout', args, **kwargs) as p:
        ids = until('hung lookup child', lambda: children(p))
        until('hung lookup was timed out and reaped', lambda: logged('sigchld-timeout', b'Timeout') and not children(p))
        require(not any(Path(f'/proc/{pid}').exists() for pid in ids), 'timed out helper is still alive')
    with renderer(d, 'sigchld-shutdown', args, **kwargs) as p:
        ids = until('lookup before shutdown', lambda: children(p))
    require(not any(Path(f'/proc/{pid}').exists() for pid in ids), 'shutdown left a helper alive')
    print('PASS inherited SIGCHLD=SIG_IGN: missing lookup, timeout and shutdown reaped helpers', flush=True)
    wpctl.unlink()


def all_displays_audio(d, shader):
    endpoint = A + ':monitor'
    def recorder(renderer_pid):
        graph = {n['id']: n for n in json.loads(d.run('pw-dump'))}
        streams = [n['info']['props'] for n in graph.values()
                   if n.get('info', {}).get('props', {}).get('media.class') == 'Stream/Input/Audio']
        require(len(streams) == 1, f'expected one recording stream, found {streams}')
        stream = streams[0]
        pid = int(graph[int(stream['client.id'])]['info']['props']['pipewire.sec.pid'])
        parent = int(Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()[1])
        require(parent == renderer_pid, f'recorder {pid} is not owned by {renderer_pid}')
        return pid, stream['object.serial']

    with watch(d, 'all-off', silent=True), renderer(d, 'all-off', ['--no-audio', shader], managed=True, all_displays=True):
        pass  # READY required; continuous graph watch fenced after teardown.
    with watch(d, 'all-playback', [endpoint]), renderer(d, 'all-playback', ['--audio-reactive', shader], managed=True, all_displays=True) as proc:
        linked(d, endpoint)
        old = recorder(proc.pid)
        require((d.logs / 'all-playback.log').read_text().count('.get_layer_surface(') == 2, 'expected two output layers')
        assert proc.stdin is not None and proc.stdout is not None
        for op, data, reply in ((1, b'void mainImage(out vec4 c,in vec2 p){c=vec4(0,1,1,1);}\n', 0x81), (2, b'', 0x82)):
            proc.stdin.write(struct.pack('>2sBBQI', b'PT', 1, op, 1, len(data)) + data)
            proc.stdin.flush()
            require(select.select([proc.stdout], [], [], 4)[0] and proc.stdout.read(16) == struct.pack('>2sBBQI', b'PT', 1, reply, 1, 0), 'missing group reply')
            require(recorder(proc.pid) == old, 'transaction replaced or duplicated the recording stream')
        print(f'PASS All Displays: two layers, renderer {proc.pid}, one recorder PID/serial {old} across Apply and Finalize', flush=True)

    with watch(d, 'live-params', [endpoint]), renderer(
            d, 'live-params', ['--audio-reactive', shader], managed=True, all_displays=True,
            extra={'PAPERTOY_MANAGED_PARAMS': '1'}, shutdown='eof') as proc:
        linked(d, endpoint)
        old = recorder(proc.pid)
        def request(op, seq, status, data=b''):
            proc.stdin.write(struct.pack('>2sBBQI', b'PT', 1, op, seq, len(data)) + data)
            proc.stdin.flush()
            require(select.select([proc.stdout], [], [], 4)[0] and
                    proc.stdout.read(16) == struct.pack('>2sBBQI', b'PT', 1, status, seq, 0),
                    f'live parameters {op}/{seq}: expected {status:#x}')
            require(recorder(proc.pid) == old, 'live parameters restarted or duplicated capture')
        for seq, effect in enumerate([5, 1, 2, 3, 4, 5, 0], 1):
            params = struct.pack('>6B3H', 1, 40 + seq, 3, seq % 5, effect, seq * 10, 135, 100 * seq, 0)
            request(4, seq, 0x85, params)
            request(3 if seq == 1 else 2, seq, 0x83 if seq == 1 else 0x82)
        request(5, 8, 0x81, bytes.fromhex('015003040564008700640000') + shader.read_bytes())
        request(3, 8, 0x83)
        print(f'PASS live controls: renderer {proc.pid}, one recorder PID/serial {old} across all styles, recipes and strengths', flush=True)


def audio_channels(d):
    shader = d.root / 'audio.glsl'
    shader.write_text("""
void mainImage(out vec4 c, in vec2 p) {
    c = vec4(1,0,0,1);
    if (iSampleRate != 48000. || iChannelResolution[0] != vec3(512,2,1)
        || textureSize(iChannel0,0) != ivec2(512,2)) return;
    const int fftRow = 0;
    const bool dual = false;
    if (dual && (iChannelResolution[1] != vec3(512,2,1) || iChannelTime[1] != iChannelTime[0]
                 || textureSize(iChannel1,9) != ivec2(1))) return;
    float peak = 0., low = 1., high = 0., sum = 0.;
    for (int i=0; i<512; i++) {
        float fft = texelFetch(iChannel0,ivec2(i,fftRow),0).r;
        float pcm = texelFetch(iChannel0,ivec2(i,1-fftRow),0).r;
        if (dual && (fft != texelFetch(iChannel1,ivec2(i,1),0).r
                  || pcm != texelFetch(iChannel1,ivec2(i,0),0).r)) return;
        peak = max(peak, fft);
        low = min(low, pcm);
        high = max(high, pcm);
        sum += pcm;
    }
    if (peak == 0. && high == 0. && iChannelTime[0] == 0.
        && (!dual || textureLod(iChannel1,vec2(.5),9.).r == 0.)) c = vec4(0,0,1,1);
    if (peak > .7 && low < .49 && high > .51 && abs(sum/512.-.5) < .1
        && iChannelTime[0] > .05 && (fftRow == 0 || textureLod(iChannel0,vec2(.5),9.).r > .1)
        && (!dual || textureLod(iChannel1,vec2(.5),9.).r > .1))
        c = vec4(0,1,0,1);
}
""")
    channel = ['--channel', '0=audio', shader]
    pipeline = d.root / 'channels.toml'
    base = f'[[passes]]\npath="{shader}"\nchannels=["0=audio,vflip=true,filter=mipmap"]\n'
    pipeline.write_text(base)
    def pixel(label, rgb):
        until(label, lambda: S['center'](d, 'HEADLESS-1') == rgb)
    for label, args in [('channel-only', channel),
                        ('channel-denied', ['--no-audio', '--audio-reactive', *channel]),
                        ('channel-pipeline', ['--pipeline', pipeline])]:
        with watch(d, label, silent=True), renderer(d, label, args):
            pixel(label, (0, 0, 255))

    endpoint = MIC + ':capture'
    original = shader.read_text()
    shader.write_text(original.replace('dual = false', 'dual = true'))
    with watch(d, 'channel-live', [endpoint]), renderer(d, 'channel-live', [
            '--audio-reactive', '--audio-target', MIC, '--audio-capture', 'source',
            '--channel', '1=audio,vflip=true,filter=mipmap', *channel]):
        linked(d, endpoint)
        pixel('matching normal and flipped FFT and waveform', (0, 255, 0))
        d.run('pw-cli', 'destroy', str(devices(d)[MIC][0]))
        pixel('cleared after disconnect', (0, 0, 255))
    device(d, MIC, 'Source', 900)
    until('synthetic source restored', lambda: default_is(d, 'Source', MIC))
    shader.write_text(original.replace('fftRow = 0', 'fftRow = 1'))
    pipeline.write_text(base + f'[audio]\nenabled=true\ncapture=source\ntarget="{MIC}"\n')
    with watch(d, 'channel-flipped', [endpoint]), renderer(d, 'channel-flipped', ['--pipeline', pipeline]):
        linked(d, endpoint)
        pixel('flipped waveform and FFT', (0, 255, 0))

    shader.write_text(original.replace('peak > .7', 'iAudioEnergy > .01 && peak > .7'))
    monitor = A + ':monitor'
    for label, mode, allowed, shutdown in [
            ('managed-source', 'source', [endpoint], 'eof'),
            ('managed-both-eof', 'both', [monitor, endpoint], 'eof')]:
        args = ['--audio-reactive', '--audio-capture', mode, *channel]
        with watch(d, label, allowed), renderer(d, label, args, managed=True, shutdown=shutdown) as proc:
            for port in allowed:
                linked(d, port)
            initial = recordings(d)
            require(len(initial) == len(allowed), f'{label}: unexpected recorders {initial}')
            pixel('managed live energy, FFT and PCM', (0, 255, 0))
            if label == 'managed-both-eof':
                candidate = shader.read_bytes().replace(b'c = vec4(0,1,0,1)', b'c = vec4(0,1,1,1)')
                for op, data, reply, rgb in [(1, candidate, 0x81, (0, 255, 255)), (3, b'', 0x83, (0, 255, 0))]:
                    proc.stdin.write(struct.pack('>2sBBQI', b'PT', 1, op, 1, len(data)) + data)
                    proc.stdin.flush()
                    require(select.select([proc.stdout], [], [], 4)[0] and
                            proc.stdout.read(16) == struct.pack('>2sBBQI', b'PT', 1, reply, 1, 0),
                            'missing managed audio channel transaction reply')
                    pixel('live audio channel across Apply and Rollback', rgb)
                    require(recordings(d) == initial, 'transaction changed the dual recorders')
    mixed_channels(d)


def mixed_channels(d):
    # The SPA source produces 440 Hz (bins 9-10). Put playback exactly on
    # bin 64 (3000 Hz) so neither signal alone can satisfy the mixed probe.
    wav = d.root / 'playback.wav'
    with wave.open(str(wav), 'wb') as tone:
        tone.setparams((2, 2, 48000, 0, 'NONE', ''))
        period = [int(6000 * math.sin(i * math.pi / 8)) for i in range(16)]
        tone.writeframes(b''.join(struct.pack('<hh', s, s) for s in period) * (3000 * 60))

    def playback(stage):
        require(default_is(d, 'Sink', A), 'private playback sink not selected')
        return d.process('playback-' + stage, 'pw-play', '--target', A, '-P',
                         'node.name=privacy-tone node.dont-fallback=true node.dont-move=true node.dont-reconnect=true', wav)

    shader = d.root / 'mixed.glsl'
    shader.write_text("""
void mainImage(out vec4 c, in vec2 p) {
    c = vec4(1,0,0,1);
    if (iSampleRate != 48000. || iChannelResolution[0] != vec3(512,2,1)) return;
    float peak = 0., low = 1., high = 0.;
    for (int i = 0; i < 512; ++i) {
        peak = max(peak, texelFetch(iChannel0, ivec2(i,0), 0).r);
        float pcm = texelFetch(iChannel0, ivec2(i,1), 0).r;
        low = min(low, pcm);
        high = max(high, pcm);
    }
    if (peak == 0. && high == 0. && iChannelTime[0] == 0. &&
        iAudioBands == vec4(0) && iAudioState.xy == vec2(0) && iAudioVisualizer == vec4(0))
        c = vec4(0,0,1,1);
    if (iChannelTime[0] <= .05 || iAudioEnergy <= .01 || low >= .49 || high <= .51) return;
    float mic = max(texelFetch(iChannel0, ivec2(9,0), 0).r, texelFetch(iChannel0, ivec2(10,0), 0).r);
    float sink = texelFetch(iChannel0, ivec2(64,0), 0).r;
    if (mic > .9 && sink > .9) c = vec4(0,1,0,1);
    if (mic > .9 && sink < .4) c = vec4(0,1,1,1);
    if (mic < .4 && sink > .9) c = vec4(1,1,0,1);
}
""")
    monitor, source = A + ':monitor', MIC + ':capture'
    edges = [('privacy-tone:output_' + ch, A + ':playback_' + ch) for ch in ('FL', 'FR')]
    args = ['--audio-reactive', '--audio-capture', 'both', '--channel', '0=audio', shader]

    def remove(*names):
        for name in names:
            d.run('pw-cli', 'destroy', str(devices(d)[name][0]))

    def probe(label, rgb):
        until(label, lambda: S['center'](d, 'HEADLESS-1') == rgb)

    def mixed(label, survivor=None):
        linked(d, monitor)
        linked(d, source)
        probe(label + ': simultaneous 440 and 3000 Hz', (0, 255, 0))
        current = recordings(d)
        require(len(current) == 2 and (not survivor or survivor < current),
                f'{label}: expected two recorders preserving {survivor}, got {current}')
        return current

    def remaining(port, initial, rgb):
        until('one recording stream remains', lambda: len(recordings(d)) == 1)
        time.sleep(2.5)  # Cross a discovery pass and the stale-data deadline.
        linked(d, port)
        probe('only the surviving tone from ' + port, rgb)
        current = recordings(d)
        require(len(current) == 1 and current < initial, 'healthy recorder was replaced')
        return current

    with watch(d, 'managed-both', [monitor, source], playback_edges=edges), \
            renderer(d, 'managed-both', args, managed=True, shutdown='term'):
        remove(B, SPARE)  # No automatic replacements when a default disappears.
        with playback('initial'):
            initial = mixed('initial')
        remove(A)
        mic = remaining(source, initial, (0, 255, 255))
        device(d, A, 'Sink', 900)
        until('playback restored', lambda: default_is(d, 'Sink', A))
        with playback('restored'):
            recovered = mixed('sink restored', mic)
            remove(MIC)
            sink = remaining(monitor, recovered, (255, 255, 0))
            device(d, MIC, 'Source', 900)
            mixed('source restored', sink)
        remove(A, MIC)
        until('both recorders gone', lambda: not recordings(d))
        probe('zero uniforms, FFT, PCM and channel clock', (0, 0, 255))
        device(d, A, 'Sink', 900)
        device(d, MIC, 'Source', 900)
        until('private defaults restored', lambda: default_is(d, 'Sink', A) and default_is(d, 'Source', MIC))
        with playback('restarted'):
            mixed('both restored before SIGTERM')
    device(d, B, 'Sink', 100)
    device(d, SPARE, 'Source', 100)


def run(d):
    shader = d.root / 'quiet.glsl'
    shader.write_text('void mainImage(out vec4 c, in vec2 uv) { c=vec4(1,0,1,1); }\n')
    def monitor(name):
        return name + ':monitor'

    def capture(name):
        return name + ':capture'
    play = ['--audio-reactive']
    with contextlib.ExitStack() as app, contextlib.ExitStack() as audio:
        private_audio(d, audio)
        missing_env = {}
        missing_binary = d.args.binary
        env = {**d.env, 'LP_NUM_THREADS': '1'}
        if d.args.egl_vendor:
            env['__EGL_VENDOR_LIBRARY_FILENAMES'] = str(d.args.egl_vendor)
        with watch(d, 'test-beat', silent=True), sp.Popen(
                [d.args.binary, '--preview-live-glsl', '--preview-test-beat', '01640300054b008700640000',
                 '--preview-test-beat-channel0', '--preview-meter'],
                env=env, cwd=d.cwd, stdin=sp.PIPE, stdout=sp.PIPE) as preview:
            try:
                preview.stdin.write(shader.read_bytes())
                preview.stdin.close()
                header = b'papertoy-live/2 384 216 rgba8 meter8\n'
                fd = preview.stdout.fileno()
                require(read_exact(fd, len(header), 'preview') == header, 'missing test beat header')
                for _ in range(3):
                    require(read_exact(fd, 8 + 384 * 216 * 4, 'test beat')[7] == 255, 'inactive synthetic meter')
                if d.args.audio_wrapper:
                    # Capture the exact executable and library path set by
                    # our own wrapper, without its recorder search path.
                    proc = Path(f'/proc/{preview.pid}')
                    missing_binary = (proc / 'exe').resolve(strict=True)
                    for item in (proc / 'environ').read_bytes().split(b'\0'):
                        if item.startswith(b'LD_LIBRARY_PATH='):
                            missing_env['LD_LIBRARY_PATH'] = os.fsdecode(item.split(b'=', 1)[1])
            finally:
                preview.kill()
        audio_channels(d)
        endpoints = devices(d)  # Both channel probes recreate synthetic devices.
        def quiet(label, args, **opts):
            with watch(d, label, silent=True), renderer(d, label, args, **opts):
                time.sleep(.5)
        quiet('missing-pin', [*play, '--audio-target', 'absent-sink', shader])
        quiet('wrong-class-pin', [*play, '--audio-target', str(endpoints[MIC][1]), shader])
        quiet('demo-off', ['--demo', '--no-audio', '--audio-overlay'])
        pipeline = d.root / 'source.toml'
        pipeline.write_text(f'[[passes]]\nkind = base\npath = "{shader}"\n[audio]\nenabled = true\ncapture = source\n')
        quiet('pipeline-off', ['--pipeline', pipeline, '--no-audio'])
        quiet('managed-default', [shader], managed=True)
        with watch(d, 'managed-visual-only-rejected', silent=True):
            rejected = sp.run([d.args.binary, '--output', OUTPUT, '--audio-visual-reactive',
                               '--audio-visual-style', 'heat', shader], cwd=d.cwd,
                              env={**d.env, 'PAPERTOY_MANAGED': '1'}, capture_output=True, input=b'', timeout=5)
            require(rejected.returncode == 1 and b'managed mode requires --audio-reactive' in rejected.stderr,
                    'managed visual modulation accepted without capture opt-in')
        quiet('managed-off', ['--no-audio', *play, shader], managed=True)
        for mode in ('source', 'both'):
            quiet('managed-off-' + mode, ['--no-audio', *play, '--audio-capture', mode, shader], managed=True)
        all_displays_audio(d, shader)
        for mode in ('source', 'both'):
            with watch(d, f'managed-{mode}-rejected', silent=True):
                rejected = sp.run([d.args.binary, '--output', OUTPUT, '--audio-capture', mode, shader],
                                  cwd=d.cwd, env={**d.env, 'PAPERTOY_MANAGED': '1'}, capture_output=True, input=b'', timeout=5)
                require(rejected.returncode == 1 and b'managed mode requires' in rejected.stderr,
                        f'managed {mode} was not rejected')
        helpers = d.root / 'helpers'
        helpers.mkdir()
        ignored_sigchld(d, missing_binary, missing_env, shader, helpers)
        (helpers / 'wpctl').symlink_to(shutil.which('wpctl'))
        # The Nix audio wrapper always adds pw-record back to PATH. Only for
        # the missing-command negative control, run its exact ELF directly.
        quiet('missing-recorder', [*play, shader], binary=missing_binary, extra={**missing_env, 'PATH': str(helpers)}, ignore_sigchld=True, shutdown='term')
        require(b'pw-record was not found' in (d.logs / 'missing-recorder.log').read_bytes(), 'missing-recorder not exercised; use a non-audio-wrapper binary')
        with watch(d, 'demo-default', [monitor(A)]), renderer(d, 'demo-default', ['--demo']):
            linked(d, monitor(A))
        with watch(d, 'managed-playback', [monitor(A)]), renderer(d, 'managed-playback', [*play, shader], managed=True, ignore_sigchld=True, shutdown='eof'):
            linked(d, monitor(A))
            require(len(recordings(d)) == 1, 'expected exactly one default sink recorder')
        # Remove the pinned device while its alternative is healthy; never set a default.
        for label, name, mode, endpoint, pin in [('pinned-sink', B, 'sink', monitor(B), str(endpoints[B][1])),
                                                ('pinned-source', MIC, 'source', capture(MIC), MIC)]:
            with watch(d, label, [endpoint]), renderer(d, label, [*play, '--audio-target', pin, '--audio-capture', mode, shader]):
                linked(d, endpoint)
                d.run('pw-cli', 'destroy', str(devices(d)[name][0]))
                time.sleep(2.5)  # Cover at least one normal analyzer refresh.
            device(d, name, mode.capitalize(), 900 if name == MIC else 100)
        with watch(d, 'default-change', [monitor(A), monitor(B)]), renderer(d, 'default-change', [*play, shader]):
            linked(d, monitor(A))
            d.run('pw-cli', 'destroy', str(devices(d)[A][0]))
            until('remaining sink becomes default', lambda: default_is(d, 'Sink', B))
            linked(d, monitor(B))
        d.run('pw-cli', 'destroy', str(devices(d)[B][0]))
        require(set(devices(d)) == {MIC, SPARE}, 'expected only synthetic sources to remain')
        quiet('no-sink', [*play, shader])
        device(d, A, 'Sink', 900)
        until('private sink restored', lambda: default_is(d, 'Sink', A))
        args = [*play, '--audio-capture', 'both', '--audio-debug', shader]
        with watch(d, 'dual-debug', [monitor(A), capture(MIC)]), renderer(d, 'dual-debug', args):
            log = d.logs / 'dual-debug.log'
            until('both debug targets', lambda: f'sink={A} source={MIC}' in log.read_text())
            d.run('pw-cli', 'destroy', str(devices(d)[A][0]))
            until('remaining debug target', lambda: f'sink=(none) source={MIC}' in log.read_text())
            linked(d, capture(MIC))
        device(d, A, 'Sink', 900)
        until('private sink restored after debug', lambda: default_is(d, 'Sink', A))
        with watch(d, 'backend-before-outage', [monitor(A)]):
            app.enter_context(renderer(d, 'backend-restart', [*play, shader]))
            linked(d, monitor(A))
        audio.close()
        require(not (d.runtime / 'pipewire-0').exists(), 'private PipeWire socket survived shutdown')
        until('same renderer observes backend outage', lambda: b'failed to resolve' in (d.logs / 'backend-restart.log').read_bytes())
        # The same live renderer retries after the server returns; no session bus.
        with contextlib.ExitStack() as audio:
            private_audio(d, audio, '-restarted')
            with watch(d, 'backend-recovery', [monitor(A)]):
                linked(d, monitor(A))


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('binary', type=lambda s: Path(s).resolve(strict=True))
    ap.add_argument('--audio-wrapper', action='store_true', help='test the Nix audio package; isolate its ELF for missing-recorder only')
    ap.add_argument('--egl-vendor', type=lambda s: Path(s).resolve(strict=True))
    ap.add_argument('--evidence', type=Path)
    args = ap.parse_args()
    logs = args.evidence or Path(tempfile.mkdtemp(prefix='privacy-'))
    if args.evidence:
        logs.mkdir(parents=True, exist_ok=False)
    print('Evidence:', logs, '\nRenderer:', args.binary, hashlib.sha256(args.binary.read_bytes()).hexdigest(), flush=True)
    with tempfile.TemporaryDirectory(prefix='pt-') as tmp, contextlib.ExitStack() as stack:
        d = S['Desktop'](Path(tmp), logs, args)
        S['start_sway'](d, stack)
        conf = d.config / 'pipewire/pipewire.conf.d/99-synthetic.conf'
        conf.parent.mkdir(parents=True)
        conf.write_text('context.spa-libs = { audiotestsrc = audiotestsrc/libspa-audiotestsrc }')
        run(d)
    S['smoke']['checkpoint']()
    print('PASS audio privacy; private runtime removed', flush=True)


if __name__ == '__main__':
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, S['smoke']['interrupt'])
    try:
        main()
    except (Failure, OSError, sp.SubprocessError) as exc:
        sys.exit(f'FAIL: {exc}')

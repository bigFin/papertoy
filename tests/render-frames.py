#!/usr/bin/env python3
"""Exercise the packaged offline renderer, including a real ffmpeg consumer."""
import argparse
from array import array
import json
import math
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import wave

from bundle_fixture import encode, manifest


RECIPES = ('soft-glow', 'pulse-zoom', 'heat-shift', 'impact-flash', 'shock-ring',
           'prism-bloom', 'bass-ripple', 'kaleido-pulse', 'film-grain', 'radial-blur',
           'vignette-pulse', 'scanline-sync', 'chroma-split', 'zoom-twist',
           'velvet-pulse', 'horizon-sway')
KICKS = (0.5, 1.0)
W, H, FPS = 320, 180, 30
STRIDE = W * H * 4
HEADER = b'papertoy-render/1 320 180 30 60 rgba8\n'
SHADER = '''void mainImage(out vec4 c, in vec2 p) {
    vec2 uv = p / iResolution.xy;
    float t = 0.5 + 0.45 * sin(uv.x * 48.0 + sin(uv.y * 18.0)) * cos(uv.y * 32.0);
    c = vec4(mix(vec3(0.06, 0.17, 0.16), vec3(0.46, 0.75, 0.63), t), 1);
}'''


def make_kicks(path):
    rate = 48000
    pcm = array('h')
    for i in range(rate * 2):
        t = i / rate
        d = t - (KICKS[1] if t >= KICKS[1] else KICKS[0])
        kick = 0 if d < 0 or d > 0.32 else math.exp(-d * 21) * math.sin(2 * math.pi * (54 * d + 3 * (1 - math.exp(-d * 45))))
        pcm.extend((round(kick * 31600), round(kick * 28700)))
    if sys.byteorder != 'little':
        pcm.byteswap()
    with wave.open(str(path), 'wb') as f:
        f.setparams((2, 2, rate, 0, 'NONE', 'not compressed'))
        f.writeframes(pcm.tobytes())


def make_float(path):
    rate = 44100
    raw = struct.pack('<44101f', *((0.70 * math.sin(2 * math.pi * 440 * i / rate)) for i in range(rate + 1)))
    fmt = b'fmt ' + struct.pack('<IHHIIHH', 16, 3, 1, rate, rate * 4, 4, 32)
    body = b'WAVE' + fmt + b'data' + struct.pack('<I', len(raw)) + raw
    path.write_bytes(b'RIFF' + struct.pack('<I', len(body)) + body)


def check_short_hits(run, root):
    shader = root / 'uniforms.glsl'
    shader.write_text('void mainImage(out vec4 c, in vec2 p) { c = vec4(iAudioActive, iAudioLevel, iAudioBeat, 1); }')
    wav = root / 'short.wav'
    hit = [round(31000 * math.sin(2 * math.pi * 90 * i / 48000)) for i in range(400)]
    for fps in (30, 60, 120, 240):
        width = 48000 // fps

        def export(samples):
            with wave.open(str(wav), 'wb') as f:
                f.setparams((1, 2, 48000, 0, 'NONE', 'not compressed'))
                f.writeframes(struct.pack(f'<{len(samples)}h', *samples))
            count = (len(samples) + width - 1) // width
            data = run('--render-frames', '16x16', '--frame-rate', str(fps), '--audio-wav', wav, shader)
            header, pixels = data.split(b'\n', 1)
            assert header == f'papertoy-render/1 16 16 {fps} {count} rgba8'.encode() and len(pixels) == count * 1024
            return [tuple(pixels[i:i+3]) for i in range(0, len(pixels), 1024)]

        # Start at sample zero so 120/240 fps cannot borrow an earlier
        # analysis hop. At 30 fps later silence must not erase the first hit.
        loud_frames = (len(hit) + width - 1) // width
        early = export(hit + [0] * (3 * width))
        assert all(all(rgb) for rgb in early[:loud_frames]), (fps, 'early hit', early)
        assert not any(any(rgb) for rgb in early[loud_frames:]), (fps, 'silence after hit', early)

        # End the WAV 137 samples into its last video frame. The tail must
        # affect that frame, even though the renderer supplies EOF padding.
        padding = 3 * width + 137 - len(hit)
        final = export([0] * padding + hit)
        assert not any(any(rgb) for rgb in final[:padding // width]), (fps, 'silence before hit', final)
        assert all(all(rgb) for rgb in final[padding // width:]), (fps, 'final hit', final)
        print(f'400-sample PCM16 at {fps} fps: frame-start Active/Level/Beat {early[:loud_frames]}; final frame {final[-1]}')


def check(renderer, vendor, root):
    # Deliberately no display, PipeWire runtime, or audio tools on PATH.
    env = dict(LIBGL_ALWAYS_SOFTWARE='1', GALLIUM_DRIVER='llvmpipe', LP_NUM_THREADS='1', EGL_LOG_LEVEL='fatal',
               MESA_SHADER_CACHE_DIR=str(root), __EGL_VENDOR_LIBRARY_FILENAMES=str(vendor),
               PATH='/nonexistent', WAYLAND_DISPLAY='nonexistent')

    def run(*args, **kwargs):
        result = subprocess.run([renderer, *args], capture_output=True, env=kwargs.get('env', env), timeout=45)
        assert result.returncode == 0 and not result.stderr, (args, result.returncode, result.stderr)
        return result.stdout

    shader = root / 'shader.glsl'
    shader.write_text(SHADER)
    wav = root / 'test.wav'
    make_kicks(wav)
    args = ('--render-frames', '320x180', '--frame-rate', '30', '--audio-wav', wav,
            '--audio-reactive', '--audio-recipe', 'radial-blur', '--audio-visual-reactive',
            '--audio-visual-style', 'aurora', shader)
    stream = run(*args)
    assert stream.startswith(HEADER)
    frames = stream[len(HEADER):]
    assert len(frames) == 60 * STRIDE
    print(f'{HEADER.decode().strip()}; {len(frames)} payload bytes')

    def frame(i):
        return frames[i * STRIDE:(i + 1) * STRIDE]

    quiet = frame(3)
    assert all(frame(i) == quiet for i in range(12)), 'visuals changed before the first kick'

    def changed(pixels):
        return sum(any(abs(pixels[i + c] - quiet[i + c]) > 3 for c in range(3)) for i in range(0, STRIDE, 4))

    for hit in KICKS:
        index = round(hit * FPS)
        assert frame(index - 1) == quiet, f'reaction began before {hit}s'
        delta = changed(frame(index))
        assert delta >= W * H // 5, (hit, index, delta)
        print(f'kick at {hit:.1f}s, frame {index}: {delta}/{W * H} pixels changed by >3')

    assert run('--raw-rgba', *args) == frames, 'repeat/raw export differs from headered export'
    direct = ('--render-frames', '320x180', '--frame-rate', '30', '--audio-wav', wav, shader)
    control = run(*direct)
    for style in ('prism', 'vortex'):
        flags = ('--audio-visual-reactive', '--audio-visual-style', style)
        active = run(*direct, *flags)[len(HEADER):]
        assert len(active) == len(frames) and active[:12 * STRIDE] == control[len(HEADER):len(HEADER) + 12 * STRIDE]
        assert run(*direct, *flags, '--audio-visual-strength', '0') == control
        deltas = [changed(active[int(t * FPS) * STRIDE:(int(t * FPS) + 1) * STRIDE]) for t in KICKS]
        assert min(deltas) >= W * H // 20, (style, deltas)
        print(f'{style}: kick frames changed {deltas} pixels; zero strength matches direct export')
    film_args = ('--render-frames', '64x36', '--duration', '0.7', '--audio-wav', wav, '--audio-reactive',
                 '--audio-recipe', 'film-grain', shader)
    assert run(*film_args) == run(*film_args), 'film grain depends on wall-clock time'
    for recipe in ('vignette-pulse', 'scanline-sync', 'chroma-split', 'zoom-twist', 'velvet-pulse', 'horizon-sway'):
        r_args = ('--render-frames', '320x180', '--frame-rate', '30', '--audio-wav', wav,
                  '--audio-reactive', '--audio-recipe', recipe, shader)
        active = run(*r_args)[len(HEADER):]
        assert len(active) == len(frames) and active[:12 * STRIDE] == control[len(HEADER):len(HEADER) + 12 * STRIDE], recipe
        assert run(*r_args, '--audio-recipe-strength', '0') == control, recipe
        deltas = [changed(active[int(t * FPS) * STRIDE:(int(t * FPS) + 1) * STRIDE]) for t in KICKS]
        assert min(deltas) >= W * H // 20, (recipe, deltas)
        print(f'{recipe}: kick frames changed {deltas} pixels; zero strength matches direct export')
    print('repeat exports are byte-identical with radial-blur and film-grain')

    movie = root / 'test.mp4'
    with subprocess.Popen([renderer, '--raw-rgba', *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env) as source:
        try:
            ffmpeg = subprocess.run(['ffmpeg', '-v', 'error', '-f', 'rawvideo', '-pix_fmt', 'rgba',
                                     '-s', f'{W}x{H}', '-r', str(FPS), '-i', '-', '-i', wav,
                                     '-c:v', 'libx264', '-threads', '2', '-pix_fmt', 'yuv420p', '-c:a', 'aac', movie],
                                    stdin=source.stdout, capture_output=True, timeout=45)
            assert ffmpeg.returncode == 0, ffmpeg.stderr
            assert source.wait(timeout=5) == 0 and not source.stderr.read()
        finally:
            if source.poll() is None:
                source.kill()
    streams = json.loads(subprocess.check_output(['ffprobe', '-v', 'error', '-show_streams', '-of', 'json', movie], timeout=10))['streams']
    video, sound = streams
    assert (video['codec_name'], video['width'], video['height'], video['avg_frame_rate'], video['nb_frames'], video['duration']) == ('h264', W, H, '30/1', '60', '2.000000')
    assert (sound['codec_name'], sound['sample_rate'], sound['channels'], sound['duration']) == ('aac', '48000', 2, '2.000000')
    subprocess.run(['ffmpeg', '-v', 'error', '-xerror', '-i', movie, '-f', 'null', '-'], check=True, timeout=15)
    print('ffprobe + full decode: H.264 320x180 30/1 fps, 60 frames; AAC 48 kHz stereo; both 2.000000 s')

    over = root / 'over.glsl'
    over.write_text('void mainImage(out vec4 c, in vec2 p) { c = vec4(1.5, 0.2, 0.1, 1.0); }')
    bypass = ('--render-frames', '24x16', '--frame-rate', '30', '--duration', '0.04', '--opacity', '0.5', '--audio-reactive', over)
    reference = run(*bypass)
    assert reference == b'papertoy-render/1 24 16 30 2 rgba8\n' + bytes([191, 26, 13, 128]) * (24 * 16 * 2)
    for recipe in RECIPES:
        assert run(*bypass, '--audio-recipe', recipe, '--audio-recipe-strength', '0') == reference, recipe
    print(f'overbright RGB + fractional opacity: {len(RECIPES)}/{len(RECIPES)} zero-strength recipes match direct bypass')

    probe, common = root / 'probe.glsl', root / 'common.glsl'
    common.write_text('float above(vec2 p) { return step(0.5, p.y / iResolution.y); }')
    probe.write_text('''void mainImage(out vec4 c, in vec2 p) {
    bool clock = iTime == float(iFrame) / 60. && iFrameRate == 60.
        && abs(iTimeDelta - (iFrame > 0 ? 1./60. : 0.)) < 0.000001;
    c = vec4(above(p), float(clock), float(iFrame)/255., 1.);
}''')
    data = run('--render-frames', '16x20', '--duration', '0.05', '--common', common, probe)
    expected = b'papertoy-render/1 16 20 60 3 rgba8\n'
    for i in range(3):
        expected += bytes([255, 255, i, 255]) * 160 + bytes([0, 255, i, 255]) * 160
    assert data == expected
    gain = run('--render-frames', '16x20', '--duration', '0.01', '--common', common, '--brightness', '50', probe)
    assert gain.split(b'\n', 1)[1] == bytes([128, 128, 0, 255]) * 160 + bytes([0, 128, 0, 255]) * 160
    print('default 60 fps, exact frame clock, top-down rows, Common and 50% brightness verified')
    probe.write_text('''void mainImage(out vec4 c, in vec2 p) {
    if (iFrame == 1) discard;
    c = vec4(1, 0, 0, 1);
}''')
    data = run('--render-frames', '16x16', '--duration', '0.03', '--raw-rgba', probe)
    assert data == bytes([255, 0, 0, 255]) * 256 + bytes(1024)
    print('discarded fragments are transparent, not stale pixels from the previous frame')

    float_wav = root / 'float.wav'
    make_float(float_wav)
    probe.write_text('''void mainImage(out vec4 c, in vec2 p) {
    float end = floor(float(iFrame+1) * 44100. / 59.) / 44100.;
    bool clock = iSampleRate == 44100. && abs(iChannelTime[0] - end) < 0.0000005
        && abs(iTime - float(iFrame)/59.) < 0.0000005 && iChannelResolution[0] == vec3(512, 2, 1);
    c = vec4(float(clock), texelFetch(iChannel0, ivec2(10, 0), 0).r,
             float(iFrame > 0 && iTimeDelta > 1./59.), 1.);
}''')
    data = run('--render-frames', '16x16', '--frame-rate', '59', '--audio-wav', float_wav,
               '--audio-time-reactive', '--channel', '0=audio', probe)
    hdr, rgba = data.split(b'\n', 1)
    assert hdr == b'papertoy-render/1 16 16 59 60 rgba8' and len(rgba) == 60 * 16 * 16 * 4
    assert set(rgba[0::4]) == {255} and max(rgba[1::4]) > 64 and max(rgba[2::4]) == 255
    print('float mono 44.1 kHz at 59 fps: 60 frames; exact chunk timestamps, FFT texture and reactive delta verified')
    check_short_hits(run, root)

    graph = root / 'test.bundle'
    graph.write_bytes(encode(manifest()))
    data = run('--render-frames', '16x16', '--duration', '0.05', '--bundle', graph)
    hdr, rgba = data.split(b'\n', 1)
    assert hdr == b'papertoy-render/1 16 16 60 3 rgba8' and len(rgba) == 3 * 1024
    assert [set(rgba[i * 1024 + 2:(i + 1) * 1024:4]) for i in range(3)] == [{1}, {2}, {3}]
    print('bundle feedback advances once per frame (blue 1, 2, 3)')

    corrupt = root / 'corrupt.wav'
    corrupt.write_bytes(wav.read_bytes()[:-1])
    fifo = root / 'audio.fifo'
    os.mkfifo(fifo)
    base = ('--render-frames', '16x16', '--duration', '0.01', shader)
    bad = [(base + (flag,), env) for flag in ('--validate-glsl', '--preview-glsl', '--preview-live-glsl',
                                               '--screensaver', '--all-displays', '--audio-debug', '--audio-overlay')]
    bad += [(base + ('--audio-wav', path), env) for path in (corrupt, fifo, root, shader, root / 'missing.wav')]
    bad += [(base, dict(env, PAPERTOY_MANAGED='1')),
            (('--preview-live-glsl', *base), env),
            (base, dict(env, __EGL_VENDOR_LIBRARY_FILENAMES='/nonexistent/mesa.json')),
            (('--render-frames', '16x16', shader), env), (('--duration', '1', shader), env)]
    for cmd in (base + ('--list-effects',), ('--audio-wav', 'missing.wav', '--list-effects'),
                ('--list-effects', '--duration', '1'), ('--list-effects', '--raw-rgba')):
        result = subprocess.run([renderer, *cmd], capture_output=True, timeout=5, env=env)
        assert result.returncode > 0 and not result.stdout and b'--list-effects cannot be combined' in result.stderr, (cmd, result)
    listing = run('--list-effects')
    for recipe in (b'radial-blur', b'vignette-pulse', b'scanline-sync', b'chroma-split', b'zoom-twist', b'velvet-pulse', b'horizon-sway'):
        assert recipe in listing, recipe
    print('4 --list-effects/offline flag conflicts rejected with no stdout; standalone listing preserved')
    broken_shader = root / 'bad.glsl'
    broken_shader.write_text('not a shader')
    bad.append((('--render-frames', '16x16', '--duration', '1', broken_shader), env))
    for cmd, runenv in bad:
        result = subprocess.run([renderer, *cmd], capture_output=True, timeout=5, env=runenv)
        assert result.returncode > 0 and not result.stdout, (cmd, result.returncode, result.stdout[:80])
    assert run(*base).startswith(b'papertoy-render/1 16 16 60 1 rgba8\n')
    with subprocess.Popen([renderer, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env) as child:
        assert child.stdout.read(len(HEADER)) == HEADER
        child.stdout.close()
        assert child.wait(timeout=5) == 0 and not child.stderr.read(), 'EPIPE should exit successfully'
    with open('/dev/full', 'wb') as full:
        result = subprocess.run([renderer, *base], stdout=full, stderr=subprocess.PIPE, env=env, timeout=5)
        assert result.returncode != 0 and result.stderr, 'other write failures must not be ignored'
    print(f'{len(bad)} invalid invocations emitted no bytes; recovery, EPIPE exit 0 and /dev/full error verified')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('renderer', type=Path)
    parser.add_argument('mesa_vendor', type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='papertoy-frames-') as temp:
        check(args.renderer.resolve(), args.mesa_vendor.resolve(), Path(temp))

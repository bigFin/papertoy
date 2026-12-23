#!/usr/bin/env python3
"""Capture the packaged audio HUD in native pixels on private Sway/PipeWire."""
import argparse
import contextlib
import math
from pathlib import Path
import runpy
import signal
import struct
import tempfile
import wave

import wayland_fixture as f


audio = runpy.run_path(str(Path(__file__).with_name('audio-privacy.py')))
GROUND = (128, 104, 80)
LIGHT = (160, 136, 112)
MODES = ((1920, 1080, 1), (3840, 2160, 2), (2520, 1080, 1), (1080, 2520, 1))
BRIGHTNESSES = (100, 50)


def soundtrack(root):
    path = root / 'hud.wav'
    # Three bands, with a sharp bass onset twice a second. All audio remains
    # in the private sink that the fixture verifies before playback.
    pcm = bytearray()
    for sample in range(24000):
        t = sample / 48000
        kick = .20 * math.exp(-t * 18) * math.sin(math.tau * 60 * t)
        tones = sum(a * math.sin(math.tau * hz * t) for a, hz in ((.22, 120), (.21, 600), (.23, 3600)))
        v = round(32767 * (kick + tones) * min(t * 600, 1))
        pcm += struct.pack('<hh', v, v)
    with wave.open(str(path), 'wb') as file:
        file.setparams((2, 2, 48000, 0, 'NONE', 'not compressed'))
        file.writeframes(pcm * 30)
    return path


def check_mode(d, shader, wav, probe, w, h, scale, brightness, *, force_blend=False):
    size = f'{w}x{h}'
    label = f'{size}-{brightness}pct' + ('-blend-enabled' if force_blend else '')
    gain = brightness / 100
    f.sway(d, 'output', f.TARGET, 'mode', size)
    f.until(size, lambda: f.frame(d, f.TARGET)[:2] == (w, h))
    argv = (d.args.renderer, '--output', f'id={f.TARGET},frame-rate=30', '--brightness', str(brightness))
    extra = f.renderer_env(d)
    split = 87 * scale
    shader.write_text(f'''void mainImage(out vec4 c, in vec2 p) {{
    vec3 ground = p.x < {split}.0 ? vec3(128,104,80) : vec3(160,136,112);
    c = vec4(ground/255., 1.);
}}
''')
    dark, light = (tuple(round(c * gain) for c in rgb) for rgb in (GROUND, LIGHT))
    background_row = bytes(dark) * split + bytes(light) * (w - split)
    baseline = background_row * h
    with d.process(f'{label}-no-hud', *argv, '--no-audio', shader, extra=extra):
        f.until(f'{size}: HUD absent without flag', lambda: f.frame(d, f.TARGET)[2] == baseline)
    f.until(f'{size}: no wallpaper', lambda: f.center(d, f.TARGET) == (0, 0, 0))

    def sample(rgb, x, y):  # Native GL bottom-left coordinates.
        start = ((h - 1 - y) * w + x) * 3
        return tuple(rgb[start:start+3])

    x0, y0 = 12 * scale, 12 * scale
    x1, y1 = x0 + 104 * scale, y0 + 40 * scale
    glass_x, dot_x = x0 + 69 * scale, x0 + 81 * scale
    dot_y = y0 + 20 * scale
    bar_x = [x0 + x * scale for x in (22, 33, 44, 55)]
    bar_y = range(y0 + 10 * scale, y0 + 31 * scale)
    probe_env = {**extra, 'LD_PRELOAD': str(probe)}
    if force_blend:
        probe_env['PAPERTOY_TEST_HUD_FORCE_BLEND'] = '1'
    with d.process(f'{label}-hud', *argv, '--audio-overlay', shader, extra=probe_env) as proc:
        audio['linked'](d, audio['A'] + ':monitor')

        def idle_frame():
            _, _, rgb, ppm = f.frame(d, f.TARGET)
            if sample(rgb, glass_x, dot_y) != dark and sample(rgb, w // 2, h // 2) == light:
                return rgb, ppm

        idle, image = f.until(f'{size}: idle glass HUD', idle_frame)
        (d.logs / f'{label}-idle.ppm').write_bytes(image)
        # The ungraded path leaves GL_ONE, while the 50% pipeline leaves
        # GL_CONSTANT_COLOR. The probe compares the program, all factors and
        # enable state before the HUD and at swap, not just the rendered pixels.
        factors = (1 if brightness == 100 else 0x8001, 0, 1, 0)
        marker = 'HUD restored GL state: ' + ' '.join(map(str, (*factors, int(force_blend))))
        f.require(marker in (d.logs / f'{label}-hud.log').read_text().splitlines(), f'{label}: missing state check')
        for y in range(h):
            start = y * w * 3
            row = idle[start:start + w * 3]
            if h - y1 <= y < h - y0:
                f.require(row[:x0 * 3] == background_row[:x0 * 3] and row[x1 * 3:] == background_row[x1 * 3:], size)
            else:
                f.require(row == background_row, size)
        f.require(all(sample(idle, x, y) == ground for x, ground in ((x0, dark), (x1 - 1, light)) for y in (y0, y1 - 1)),
                  f'{size}: rounded corners should show bare wallpaper')
        glass = sample(idle, glass_x, dot_y)
        glass_light = sample(idle, x0 + 91 * scale, dot_y)
        transmitted = [lighter - darker for lighter, darker in zip(glass_light, glass)]
        rim = sample(idle, glass_x, y1 - 1)
        next_row = sample(idle, glass_x, y1 - 2)
        f.require(all(abs(channel - 10 * gain) <= 1 for channel in transmitted),
                  f'{label}: glass must transmit ~31% of the background step: {transmitted}')
        f.require(25 * gain < min(glass) <= max(glass) < 90 * gain and min(rim) > max(next_row) + 20 * gain,
                  f'{size}: expected translucent dark glass and bright one-pixel rim: {(glass, rim, next_row)}')
        initial_dot = sample(idle, dot_x, dot_y)

        loaded = Path(f'/proc/{proc.pid}/maps').read_text()
        f.require('swrast_dri.so' in loaded or 'libgallium' in loaded, f'{size}: Mesa software driver not loaded')
        with d.process(f'{label}-tone', 'pw-play', '--target', audio['A'], wav, service=False):
            def live_frame():
                _, _, rgb, ppm = f.frame(d, f.TARGET)
                fills = [sum(sample(rgb, x, y)[1] - sample(idle, x, y)[1] >= 18 * gain for y in bar_y) for x in bar_x]
                dot = sample(rgb, dot_x, dot_y)
                if min(fills) >= 2 * scale and dot[1] >= initial_dot[1] + 35 * gain:
                    return fills, dot, ppm

            fills, dot, ppm = f.until(f'{size}: all four bands rise and kick dot pulses', live_frame, timeout=18)
            (d.logs / f'{label}-live.ppm').write_bytes(ppm)
        f.until(f'{size}: all HUD pixels settle after playback', lambda: f.frame(d, f.TARGET)[2] == idle, timeout=12)
        f.receipt(d, 'audio-hud', size=size, brightness=brightness, scale=scale, gl_state_restored=True,
                  prior_blend_enabled=force_blend,
                  blend_factors=factors, glass=glass, rim=rim, inner=next_row,
                  transmitted_step=transmitted, band_fill_pixels=fills,
                  dot_green=[initial_dot[1], dot[1]], recovered_exactly=True)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for arg in ('renderer', 'egl-vendor', 'evidence'):
        p.add_argument('--' + arg, type=Path, required=True)
    args = p.parse_args()
    args.renderer = args.renderer.resolve(strict=True)
    args.evidence.mkdir(parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix='pt-hud-') as tmp, contextlib.ExitStack() as stack:
        d = f.Desktop(Path(tmp), args.evidence, args)
        d.env.update(GALLIUM_DRIVER='llvmpipe', LP_NUM_THREADS='2')
        probe = d.root / 'hud-state.so'
        d.run('cc', '-std=c11', '-Wall', '-Wextra', '-Werror', '-shared', '-fPIC',
              Path(__file__).resolve().with_name('audio-overlay-state.c'), '-o', probe, '-ldl')
        f.start_sway(d, stack)
        conf = d.config / 'pipewire/pipewire.conf.d/99-synthetic.conf'
        conf.parent.mkdir(parents=True)
        conf.write_text('context.spa-libs = { audiotestsrc = audiotestsrc/libspa-audiotestsrc }')
        audio['private_audio'](d, stack)
        shader = d.root / 'flat.glsl'
        wav = soundtrack(d.root)
        for mode in MODES:
            for brightness in BRIGHTNESSES:
                check_mode(d, shader, wav, probe, *mode, brightness)
        check_mode(d, shader, wav, probe, *MODES[0], 100, force_blend=True)
    f.checkpoint()
    cases = len(MODES) * len(BRIGHTNESSES)
    print(f'PASS: {cases}/{cases} llvmpipe HUD mode/brightness cases plus 1 blend-enabled caller; GL state restored, private runtime removed', flush=True)


if __name__ == '__main__':
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, f.interrupt)
    main()

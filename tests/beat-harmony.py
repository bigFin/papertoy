#!/usr/bin/env python3
"""Measure palette and audio response in packaged software-EGL live previews."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from itertools import product
from pathlib import Path
import struct
import subprocess
import tempfile

from wayland_fixture import read_exact


STYLES = ('blend', 'pulse', 'drift', 'strobe', 'heat', 'aurora', 'liquid', 'prism', 'vortex')
RECIPES = ('none', 'soft-glow', 'pulse-zoom', 'heat-shift', 'impact-flash', 'shock-ring',
           'prism-bloom', 'bass-ripple', 'kaleido-pulse', 'film-grain', 'radial-blur',
           'vignette-pulse', 'scanline-sync', 'chroma-split', 'zoom-twist',
           'velvet-pulse', 'horizon-sway')
WIDTH, HEIGHT = 384, 216
FRAME_COUNT = 8
GRAY = b'void mainImage(out vec4 c, in vec2 p) { c = vec4(0.35, 0.35, 0.35, 1); }'
SAGE = b'void mainImage(out vec4 c, in vec2 p) { c = vec4(0.30, 0.62, 0.50, 1); }'
HIGH_CONTRAST_EVERFOREST = b'''void mainImage(out vec4 c, in vec2 p) {
    vec2 uv = p / iResolution.xy;
    float stripes = step(0.5, fract(uv.x * 16.0)) * step(0.5, fract(uv.y * 9.0));
    float ring = step(0.22, length(uv - 0.5)) * (1.0 - step(0.34, length(uv - 0.5)));
    c = vec4(mix(vec3(0.06, 0.14, 0.14), vec3(0.52, 0.82, 0.65), max(stripes, ring)), 1.0);
}'''
TEXTURED = b'''void mainImage(out vec4 c, in vec2 p) {
    vec2 uv = p / iResolution.xy;
    float waves = sin(uv.x * 55.0 + sin(uv.y * 21.0) * 1.8) * cos(uv.y * 31.0);
    float spot = exp(-16.0 * length(uv - vec2(0.32, 0.71)));
    c = vec4(mix(vec3(0.08, 0.18, 0.19), vec3(0.47, 0.78, 0.64),
                 clamp(0.46 + 0.38 * waves + 0.7 * spot, 0.0, 1.0)), 1.0);
}'''


def preview(renderer, env, source, style, recipe, *, recipe_strength=100, visual_strength=150):
    # Use the actual wire layout, not the shader enum order. No time modulation.
    record = struct.pack('>6B3H', 1, 100, 2 if style is not None else 0, style or 0,
                         recipe, recipe_strength, 135, visual_strength, 0)
    argv = [renderer, '--preview-live-glsl', '--preview-test-beat', record.hex(), '--preview-meter']
    with tempfile.TemporaryFile() as log, subprocess.Popen(
            argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log, env=env) as child:
        try:
            child.stdin.write(source)
            child.stdin.close()
            fd = child.stdout.fileno()
            header = f'papertoy-live/2 {WIDTH} {HEIGHT} rgba8 meter8\n'.encode()
            # The first draw may compile llvmpipe shaders and delay the next draw too.
            assert read_exact(fd, len(header), 'live meter header', timeout=20) == header
            frames = [(read_exact(fd, 8, 'meter', timeout=20 if i == 1 else 4),
                       read_exact(fd, WIDTH * HEIGHT * 4, 'frame')) for i in range(FRAME_COUNT)]
            assert all(m[7] == 255 and any(m[:7]) for m, _ in frames), record.hex()
            # Ensure that both an onset and its decay were actually captured.
            assert max(m[5] for m, _ in frames) - min(m[5] for m, _ in frames) >= 128, record.hex()
            return frames
        except Exception as exc:
            log.seek(0)
            raise RuntimeError(f'{record.hex()}: {log.read().decode(errors="replace")}') from exc
        finally:
            if child.poll() is None:
                child.kill()


def max_chroma(frame):
    return max(max(rgb) - min(rgb) for rgb in set(zip(frame[0::4], frame[1::4], frame[2::4])))


def red_minus_green(frame):
    return max(r - g for r, g in zip(frame[0::4], frame[1::4]))


def changed_pixels(left, right):
    # Count a pixel once if any RGB channel moved by more than 3 byte values.
    return sum(any(abs(left[i + c] - right[i + c]) > 3 for c in range(3))
               for i in range(0, len(left), 4))


def check(args, cache):
    env = dict(LIBGL_ALWAYS_SOFTWARE='1', GALLIUM_DRIVER='llvmpipe', LP_NUM_THREADS='1',
               MESA_SHADER_CACHE_DIR=cache, __EGL_VENDOR_LIBRARY_FILENAMES=str(args.mesa_vendor.resolve()))

    def frames(source, style, recipe, **strengths):
        return preview(args.renderer.resolve(), env, source, style, recipe, **strengths)

    def palette(job):
        (name, source, metric, _), style, recipe = job
        value = max(metric(frame) for _, frame in frames(source, style, recipe))
        return name, style, recipe, value

    palettes = [('gray', GRAY, max_chroma, 3), ('sage', SAGE, red_minus_green, 18)]
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        measurements = list(pool.map(palette, product(palettes, range(len(STYLES)), range(len(RECIPES)))))
    failures = []
    for name, _, _, limit in palettes:
        results = [(value, style, recipe) for key, style, recipe, value in measurements if key == name]
        worst, style, recipe = max(results)
        print(f'{name}: {len(results)} combinations × {FRAME_COUNT} frames; max={worst} '
              f'(limit {limit}, e.g. {STYLES[style]} + {RECIPES[recipe]})', flush=True)
        failures.extend((name, STYLES[style], RECIPES[recipe], value) for value, style, recipe in results if value > limit)
    assert not failures, failures

    # High-contrast Everforest edges must never produce positive R - G drift on the newer recipes.
    def edge_everforest(job):
        style, recipe = job
        value = max(red_minus_green(frame) for _, frame in frames(HIGH_CONTRAST_EVERFOREST, style, recipe))
        return style, recipe, value

    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        edge_results = list(pool.map(edge_everforest, product(range(len(STYLES)), (11, 12, 13, 14, 15, 16))))
    worst_edge, edge_style, edge_recipe = max((v, s, r) for s, r, v in edge_results)
    print(f'high-contrast everforest: {len(edge_results)} combinations × {FRAME_COUNT} frames; '
          f'max={worst_edge} (limit 0, e.g. {STYLES[edge_style]} + {RECIPES[edge_recipe]})', flush=True)
    edge_failures = [(STYLES[s], RECIPES[r], v) for s, r, v in edge_results if v > 0]
    assert not edge_failures, edge_failures

    reference = frames(TEXTURED, None, 0)[0][1]
    features = [(None, recipe) for recipe in (6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16)] + [(style, 0) for style in range(5, len(STYLES))]

    def bypass(cell):
        style, recipe = cell
        assert all(frame == reference for _, frame in frames(TEXTURED, style, recipe,
                   recipe_strength=0, visual_strength=0)), (STYLES[style], RECIPES[recipe], 'strength zero did not bypass')

    def modulation(feature):
        style, recipe = feature
        name = RECIPES[recipe] if recipe else STYLES[style]
        active = frames(TEXTURED, style, recipe)
        zero = frames(TEXTURED, style, recipe, recipe_strength=0, visual_strength=0)
        assert all(frame == reference for _, frame in zero), (name, 'strength zero did not bypass')
        # Pair a peak and a decay using the meter, not wall-clock assumptions.
        loud = max(active, key=lambda entry: entry[0][5])[1]
        quiet = min(active, key=lambda entry: entry[0][5])[1]
        delta = changed_pixels(loud, quiet)
        vs_bypass = changed_pixels(loud, reference)
        threshold = WIDTH * HEIGHT // 20
        assert min(delta, vs_bypass) >= threshold, (name, delta, vs_bypass, threshold)
        return f'{name}: {delta} peak-to-decay, {vs_bypass} peak-to-bypass pixels changed (threshold {threshold}); zero bypass exact'

    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        for result in pool.map(modulation, features):
            print(result, flush=True)
        cells = product(range(len(STYLES)), range(len(RECIPES)))
        count = sum(1 for _ in pool.map(bypass, cells))
    print(f'zero strength: {count}/{len(STYLES) * len(RECIPES)} combinations × {FRAME_COUNT} frames byte-identical to direct bypass', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('renderer', type=Path)
    parser.add_argument('mesa_vendor', type=Path)
    parser.add_argument('--jobs', type=int, default=4)
    args = parser.parse_args()
    # Reuse identical Mesa programs across the matrix, but not the user's cache.
    with tempfile.TemporaryDirectory(prefix='papertoy-harmony-') as cache:
        check(args, cache)


if __name__ == '__main__':
    main()

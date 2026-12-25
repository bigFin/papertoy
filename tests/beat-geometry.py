#!/usr/bin/env python3
"""Check zero-strength opacity and active beat geometry on private Sway/PipeWire."""
import argparse
import contextlib
from pathlib import Path
import runpy
import signal
import struct
import tempfile

import wayland_fixture as f


fixture = runpy.run_path(str(Path(__file__).with_name('managed-meter.py')))
audio = fixture['audio']
DESKTOP = fixture['DESKTOP']
OVERBRIGHT = b'void mainImage(out vec4 c, in vec2 p) { c = vec4(1.5, 0.2, 0.1, 1.0); }'
RECIPES = ((6, 'prism-bloom'), (7, 'bass-ripple'), (8, 'kaleido-pulse'),
           (9, 'film-grain'), (10, 'radial-blur'), (11, 'vignette-pulse'),
           (12, 'scanline-sync'), (13, 'chroma-split'), (14, 'zoom-twist'),
           (15, 'velvet-pulse'), (16, 'horizon-sway'))
STYLES = ((5, 'aurora'), (6, 'liquid'), (7, 'prism'), (8, 'vortex'))
# A first draw after FINALIZE may JIT-compile the built-in GL shader on llvmpipe.
COLD_DRAW_TIMEOUT = 20


def settings(send):
    transaction = 0

    def install(*, recipe=0, strength=100, style=0, visual_strength=600):
        nonlocal transaction
        transaction += 1
        params = struct.pack('>6B3H', 1, 100, 2 if style else 0, style, recipe, strength, 135, visual_strength, 0)
        send(4, transaction, 0x85, params)
        send(2, transaction, 0x82)

    return install


def zero_strength(d):
    path = d.root / 'overbright.glsl'
    path.write_bytes(OVERBRIGHT)
    with fixture['child'](d, 'overbright', 1, path, [*DESKTOP, '--opacity', '0.5'], True, True,
                          0x86, reply_timeout=COLD_DRAW_TIMEOUT) as (_, _, send):
        install = settings(send)
        f.pixels(d, 'no-recipe', f.TARGET, (191, 26, 13))
        baseline = f.frame(d, f.TARGET)[2]
        for recipe, name in RECIPES:
            # Require a different frame before every bypass check, so a stale
            # no-recipe frame can't make the exact match pass.
            for phase in ('activate', 'reactivate'):
                install(recipe=recipe)
                f.pixels(d, f'{name}-{phase}', f.TARGET, (128, 26, 13))
                install(recipe=recipe, strength=0)
                f.until(f'{name}-{phase}: exact overbright bypass', lambda: f.frame(d, f.TARGET)[2] == baseline)
            f.receipt(d, 'overbright-bypass', recipe=name, rgb=[191, 26, 13], exact_matches=2)

    custom = d.root / 'swap.glsl'
    custom.write_text('''#version 330 core
in vec2 vUv;
out vec4 color;
uniform sampler2D uInputTexture;
void main() { color = texture(uInputTexture, vUv).bgra; }
''')
    recipe_passes = [f'\n[[passes]]\nkind = postprocess\neffect = {name.replace("-", "_")}\nstrength = 0\n'
                     for _, name in RECIPES]
    base = f'[[passes]]\nkind = base\npath = "{path}"\n'
    swap = f'\n[[passes]]\nkind = postprocess\npath = "{custom}"\nstrength = 0\n'
    pipeline = d.root / 'chain.toml'
    captures = []
    for name, content in (('custom-only', base + swap),
                          ('mixed-chain', base + recipe_passes[0] + swap + ''.join(recipe_passes[1:3])),
                          ('new-mixed-chain', base + recipe_passes[3] + swap + recipe_passes[4]),
                          ('mega-mixed-chain', base + recipe_passes[5] + swap + ''.join(recipe_passes[6:8])),
                          ('twist-mixed-chain', base + recipe_passes[8] + swap),
                          ('r7-mixed-chain', base + recipe_passes[9] + swap + recipe_passes[10])):
        pipeline.write_text(content)
        f.until('bare output before next pipeline', lambda: f.center(d, f.TARGET) == (0, 0, 0))
        with d.process(name, d.args.renderer, '--output', f'id={f.TARGET}', '--no-audio',
                       '--pipeline', pipeline, '--opacity', '0.5', extra=f.renderer_env(d)):
            f.pixels(d, name, f.TARGET, (13, 26, 191))
            captures.append(f.frame(d, f.TARGET)[2])
    f.require(all(frame == captures[0] for frame in captures[1:]), 'disabled built-ins changed the zero-strength custom pass')
    f.receipt(d, 'mixed-chain-bypass', rgb=[13, 26, 191], exact=True, chains=len(captures) - 1)


def differs(left, right):
    return sum(max(abs(r - rr), abs(g - gg), abs(b - bb)) > 3
               for r, g, b, rr, gg, bb in zip(left[::3], left[1::3], left[2::3],
                                               right[::3], right[1::3], right[2::3]))


def start_audio(d, send, label, wav, stack):
    audio['linked'](d, audio['A'] + ':monitor')
    send(6, 100, 0x87)
    stack.enter_context(d.process(f'{label}-tone', 'pw-play', '--target', audio['A'], wav, service=False))
    f.until(f'{label}: active playback meter', lambda: send(7, 100, (0x88, 0x89)))


def active_geometry(d, wav, width, height):
    size = f'{width}x{height}'
    f.sway(d, 'output', f.TARGET, 'mode', size)
    f.until(f'output mode {size}', lambda: f.frame(d, f.TARGET)[:2] == (width, height))
    guard = f'if (iResolution.xy != vec2({width}, {height})) {{ c = vec4(1, 0, 0, 1); return; }}'
    shader = d.root / f'textured-{size}.glsl'
    shader.write_text(f'''void mainImage(out vec4 c, in vec2 p) {{
    {guard}
    vec2 uv = p / iResolution.xy;
    float t = 0.5 + 0.45 * sin(uv.x * 38.0 + sin(uv.y * 15.0)) * cos(uv.y * 29.0);
    c = vec4(mix(vec3(0.06, 0.17, 0.16), vec3(0.46, 0.75, 0.63), t), 1);
}}
''')
    with fixture['child'](d, f'textured-{size}', 1, shader, DESKTOP, True, True, 0x86,
                          resolution=size, reply_timeout=COLD_DRAW_TIMEOUT) as (_, _, send), contextlib.ExitStack() as play:
        install = settings(send)
        start_audio(d, send, f'textured-{size}', wav, play)
        baseline = f.frame(d, f.TARGET)[2]
        f.require(max(baseline[::3]) < 125 and max(baseline[1::3]) > 160, f'{size}: wrong render size or missing texture')
        for recipe, style, feature in [(r, 0, n) for r, n in RECIPES] + [(0, s, n) for s, n in STYLES]:
            install(recipe=recipe, style=style)

            def moved():
                _, _, rgb, ppm = f.frame(d, f.TARGET)
                delta = differs(baseline, rgb)
                if delta >= width * height // 20:
                    (d.logs / f'{size}-{feature}.ppm').write_bytes(ppm)
                    return delta

            delta = f.until(f'{size}: active {feature} changes textured pixels', moved)
            install(recipe=recipe, strength=0, style=style, visual_strength=0)  # Keep the same selections.
            f.until(f'{size}: {feature} exact bypass', lambda: f.frame(d, f.TARGET)[2] == baseline)
            f.receipt(d, 'textured-motion', size=size, feature=feature, changed_pixels=delta, exact_bypass=True)

    # A spatially textured radial probe makes changes in radius visible. At
    # 1:1 scale the four half-pixel-offset axes have identical physical radii.
    # Sample inside the short edge so the mirror cannot leave the source quad.
    probe = d.root / f'radial-{size}.glsl'
    probe.write_text(f'''void mainImage(out vec4 c, in vec2 p) {{
    {guard}
    float r = length(p - 0.5 * iResolution.xy) / min(iResolution.x, iResolution.y);
    c = vec4(vec3(0.50 + 0.30 * cos(r * 22.0)), 1);
}}
''')

    def profiles(rgb):
        x, y = width // 2, height // 2
        return [[rgb[3 * ((y + dy) * width + x + dx)]
                 for dx, dy in ((r, 0), (-r-1, 0), (0, r), (0, -r-1))]
                for r in range(1, int(min(width, height) * 0.40))]

    with fixture['child'](d, f'radial-{size}', 1, probe, DESKTOP, True, True, 0x86,
                          resolution=size, reply_timeout=COLD_DRAW_TIMEOUT) as (_, _, send), contextlib.ExitStack() as play:
        install = settings(send)
        start_audio(d, send, f'radial-{size}', wav, play)
        initial = f.frame(d, f.TARGET)[2]
        reference = profiles(initial)
        f.require(all(max(samples) == min(samples) for samples in reference), f'{size}: unscaled reference is not radial')
        radial_features = [(r, 0, n) for r, n in RECIPES if r in (7, 8, 10, 11, 15)] + [(0, s, n) for s, n in STYLES if s >= 7]
        for recipe, style, name in radial_features:
            install(recipe=recipe, style=style)

            def radial_motion():
                _, _, rgb, ppm = f.frame(d, f.TARGET)
                samples = profiles(rgb)
                changed = sum(a != b for a, b in zip(reference, samples))
                if changed >= 4:
                    # Zero axis error is a successful measurement, not “not ready”.
                    return max(max(axis) - min(axis) for axis in samples), changed, ppm

            error, changed, ppm = f.until(f'{size}: active radial {name}', radial_motion)
            (d.logs / f'radial-{size}-{name}.ppm').write_bytes(ppm)
            f.require(error <= 3, f'{name} {size}: equal-radius axes differ by {error} RGB levels')
            install(recipe=recipe, strength=0, style=style, visual_strength=0)
            f.until(f'{size}: {name} radial bypass', lambda: f.frame(d, f.TARGET)[2] == initial)
            f.receipt(d, 'equal-radius-axes', size=size, feature=name, max_axis_error=error,
                      radii=len(reference), changed_radii=changed)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--renderer', type=Path, required=True)
    p.add_argument('--egl-vendor', type=Path, required=True)
    p.add_argument('--evidence', type=Path, required=True)
    p.add_argument('--isolate-app-path', action='store_true')
    args = p.parse_args()
    args.renderer = args.renderer.resolve(strict=True)
    args.evidence.mkdir(parents=True, exist_ok=False)
    print(f'Package: {args.renderer}\nEvidence: {args.evidence}', flush=True)
    with tempfile.TemporaryDirectory(prefix='pt-') as tmp, contextlib.ExitStack() as stack:
        d = f.Desktop(Path(tmp), args.evidence, args)
        d.env['LP_NUM_THREADS'] = '2'
        f.start_sway(d, stack)
        zero_strength(d)
        conf = d.config / 'pipewire/pipewire.conf.d/99-synthetic.conf'
        conf.parent.mkdir(parents=True)
        conf.write_text('context.spa-libs = { audiotestsrc = audiotestsrc/libspa-audiotestsrc }')
        audio['private_audio'](d, stack)
        # Keep input alive through every trial, including software cold draws.
        wav = fixture['tone'](d, seconds=60)
        for width, height in ((320, 90), (90, 320)):
            active_geometry(d, wav, width, height)
    f.checkpoint()
    print('PASS zero-strength bypass and active portrait/ultrawide geometry; private runtime removed', flush=True)


if __name__ == '__main__':
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, f.interrupt)
    main()

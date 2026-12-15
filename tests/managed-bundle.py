#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Exercise PT2 on two private outputs with continuous PipeWire monitoring."""
import argparse
import contextlib
from pathlib import Path
import runpy
import signal
import subprocess as sp
import tempfile

import wayland_fixture as f
from bundle_fixture import encode, manifest

audio = runpy.run_path(str(Path(__file__).with_name('audio-privacy.py')))
outputs = (f.TARGET, f.PEER)


def wire(op, seq, data=b''):
    return f.HEADER.pack(b'PT', 2, op, seq, len(data)) + data


def sample(d, output, reverse, minimum=1):
    expected = [(255, 0), (0, 255), (0, 0), (255, 255)]
    if reverse:
        expected.reverse()

    def probe():
        w, h, data, _ = f.frame(d, output)
        offsets = [3*(w*y+x) for y in (h//4, 3*h//4) for x in (w//4, 3*w//4)]
        colors = [tuple(data[i:i+3]) for i in offsets]
        if [c[:2] for c in colors] == expected and min(c[2] for c in colors) >= minimum:
            f.receipt(d, 'quadrants', output=output, colors=colors)
            return colors[0][2]
    return f.until(f'{output} quadrants {expected} history >= {minimum}', probe)


@contextlib.contextmanager
def child(d, label, *args, expected_exit=0, fps=5, params=False, extra=None):
    env = {**d.env, **f.renderer_env(d), 'PAPERTOY_MANAGED': '1'}
    if params:
        env['PAPERTOY_MANAGED_PARAMS'] = '1'
    env.update(extra or {})
    with (d.logs / (label + '.log')).open('wb') as log, sp.Popen(
            [d.args.renderer, '--all-displays', '--frame-rate', str(fps), *args],
            cwd=d.cwd, env=env, stdin=sp.PIPE, stdout=sp.PIPE, stderr=log) as p:
        def request(op, seq, status, data=b''):
            if op:
                p.stdin.write(wire(op, seq, data))
                p.stdin.flush()
            reply = f.read_exact(p.stdout.fileno(), 16, hex(status))
            f.require(reply == wire(status, seq), f'expected {status:#x}/{seq}, got {reply.hex()}')
            f.receipt(d, label, status=hex(status), seq=seq)
        d.children[label] = p
        try:
            request(0, 0, 0x84 if params else 0x80)
            yield request
            p.stdin.close()
            f.require(p.wait(timeout=4) == expected_exit and not p.stdout.read(), 'unexpected child exit')
        finally:
            d.children.pop(label)
            p.kill()


def plain_graph():
    return dict(version=1, image=dict(source='void mainImage(out vec4 c,in vec2 p){c=vec4(1,0,1,1);}',
                                     channels=[]), assets=manifest()['assets'])


def live_params(d, path):
    full = bytes.fromhex('016400000064008700640000')
    dim = bytes.fromhex('013200000064008700640000')
    with child(d, 'params', '--bundle', path, '--no-audio', params=True) as request:
        before = [sample(d, out, False, 5) for out in outputs]
        request(4, 1, 0x97, full[:2] + b'\x02' + full[3:])
        request(4, 2, 0x85, dim)
        for out in outputs:
            sample(d, out, False)
        request(3, 2, 0x83)
        request(4, 3, 0x85, full)
        request(2, 3, 0x82)
        for out, prior in zip(outputs, before):
            f.require(sample(d, out, False) > prior, 'SET_PARAMS reset feedback')
        request(5, 4, 0x81, dim + encode(plain_graph()))
        for out in outputs:
            f.pixels(d, 'dim-trial-' + out, out, (128, 0, 128))
        request(3, 4, 0x83)
        for out, prior in zip(outputs, before):
            f.require(sample(d, out, False) > prior, 'combined rollback lost history')
        request(5, 5, 0x81, dim + encode(plain_graph()))
        request(2, 5, 0x82)
        f.sway(d, 'output', f.PEER, 'disable')
        f.pixels(d, 'peer-removed', f.TARGET, (128, 0, 128))
        f.sway(d, 'output', f.PEER, 'enable')
        f.pixels(d, 'dim-new-peer', f.PEER, (128, 0, 128))
        request(4, 6, 0x85, full)
        request(2, 6, 0x82)
        request(1, 7, 0x81, encode(plain_graph()))
        for out in outputs:
            f.pixels(d, 'inherited-' + out, out, f.MAGENTA)
        request(2, 7, 0x82)


def reservation_failure(d):
    # Start with one feedback pair per context. Fail the second context's
    # first additional framebuffer, after the first reservation succeeded.
    shim = d.root / 'allocation.so'
    sp.run(['cc', '-shared', '-nostdlib', '-fPIC', '-x', 'c', '-', '-o', shim], check=True, input=b'''
        #define _GNU_SOURCE
        #include <dlfcn.h>
        #include <string.h>
        static unsigned (*check)(unsigned);
        static unsigned status(unsigned target) {
            static int count;
            unsigned real = check(target);
            return ++count == 6 ? 0x8CD6 : real;
        }
        void *eglGetProcAddress(const char *name) {
            void *(*get)(const char *) = dlsym(RTLD_NEXT,"eglGetProcAddress");
            void *p = get(name);
            if (!strcmp(name,"glCheckFramebufferStatus")) { check = p; return status; }
            return p;
        }
    ''')
    doc = manifest()
    doc['buffers'][0] = dict(id='A', channels=[], source='''
        void mainImage(out vec4 c, in vec2 p) {
            c = iAudioVisualStyle.x == 4. ? vec4(0,1,1,1) : vec4(1,0,1,1);
        }''')
    path = d.root / 'reservation.ptbundle'
    path.write_bytes(encode(doc))
    endpoint = audio['MIC'] + ':capture'
    params = bytes.fromhex('013202040500008700000000')
    with audio['watch'](d, 'reservation-watch', [endpoint]), child(
            d, 'reservation', '--bundle', path, '--audio-reactive', '--audio-capture', 'source',
            params=True, extra={'LD_PRELOAD': str(shim)}) as request:
        audio['linked'](d, endpoint)
        request(4, 1, 0x98, params)
        for out in outputs:
            f.pixels(d, 'failed-reservation-' + out, out, f.MAGENTA)
        request(4, 2, 0x85, params)
        request(3, 2, 0x83)
        request(4, 3, 0x85, params)
        for out in outputs:
            f.pixels(d, 'prepared-' + out, out, f.MAGENTA)
        request(2, 3, 0x82)
        for out in outputs:
            f.pixels(d, 'buffer-style-' + out, out, (0, 128, 128))
        request(5, 4, 0x81, bytes.fromhex('016400000000008700000000') + encode(plain_graph()))
        f.pixels(d, 'trial-no-recipe', f.TARGET, f.MAGENTA)
        request(3, 4, 0x83)
        f.pixels(d, 'rollback-style', f.TARGET, (0, 128, 128))


def four_buffers():
    doc = manifest()
    for name in 'BCD':
        doc['buffers'].append(dict(id=name, **plain_graph()['image']))
    return doc


def pending_resize(d):
    # READY follows the first swap. The 1 Hz cap holds the next ordinary
    # draw back so the control request, not the next frame, sees the resize.
    path = d.root / 'pending.ptbundle'
    path.write_bytes(encode(plain_graph()))
    with child(d, 'pending', '--bundle', path, fps=1) as request:
        f.sway(d, 'output', f.PEER, 'mode', '3072x3072')
        request(1, 1, 0x96, encode(four_buffers()))
        for output in outputs:
            f.pixels(d, 'pending-retained-' + output, output, f.MAGENTA)
        request(1, 2, 0x81, encode(manifest()))
        for output in outputs:
            sample(d, output, False)
        request(2, 2, 0x82)
    f.sway(d, 'output', f.PEER, 'mode', '640x480')


def rollback_resize(d):
    path = d.root / 'rollback.ptbundle'
    path.write_bytes(encode(four_buffers()))
    with child(d, 'rollback', '--bundle', path) as request:
        request(1, 1, 0x81, encode(plain_graph()))
        f.sway(d, 'output', f.PEER, 'mode', '3072x3072')
        f.pixels(d, 'large-trial', f.PEER, f.MAGENTA)
        request(3, 1, 0x83)
        sample(d, f.TARGET, False)
        # The oversized peer is suspended, not a barrier to control messages.
        request(3, 1, 0x93)
        f.sway(d, 'output', f.PEER, 'mode', '640x480')
        sample(d, f.PEER, False, 2)
        # Suspend again and replace the graph while it is suspended. The
        # confirmed runner must rebuild when restored at its original size.
        def suspensions():
            return (d.logs / 'rollback.log').read_text().count('suspending wallpaper on ' + f.PEER)
        previous = suspensions()
        f.require(previous > 0, 'oversized rollback did not suspend the peer')
        f.sway(d, 'output', f.PEER, 'mode', '3072x3072')
        f.until('second suspension', lambda: suspensions() > previous)
        rescue = plain_graph()
        rescue['image']['source'] = """void mainImage(out vec4 c, in vec2 p) {
            c = iResolution.x > 1000. ? vec4(1,0,1,1) : vec4(0,1,1,1);
        }"""
        request(1, 2, 0x81, encode(rescue))
        f.pixels(d, 'rescue-large', f.PEER, f.MAGENTA)
        f.sway(d, 'output', f.PEER, 'mode', '640x480')
        f.pixels(d, 'rescue-small', f.PEER, f.CYAN)
        request(3, 2, 0x83)
        sample(d, f.PEER, False, 2)


def demand_cycle(d):
    mic, spare = audio['MIC'], audio['SPARE']
    endpoint = mic + ':capture'
    path = d.root / 'audio.ptbundle'
    doc = plain_graph()
    doc['image'] = dict(channels=[dict(slot=0, source='audio')], source="""
void mainImage(out vec4 c, in vec2 p) {
    float peak = 0.;
    for (int x=0; x<512; ++x)
        for (int y=0; y<2; ++y)
            peak = max(peak, texelFetch(iChannel0, ivec2(x,y), 0).r);
    c = vec4(1.,0.,0.,1.);
    if (peak == 0. && iChannelTime[0] == 0.) c = vec4(0.,0.,1.,1.);
    if (peak > .1 && iChannelTime[0] > .05) c = vec4(0.,1.,0.,1.);
}""")
    # Observe the reader's disconnect through its level reset. Absence of the
    # PipeWire node alone does not mean the last PCM block has drained.
    meter = plain_graph()
    meter['image']['source'] = """void mainImage(out vec4 c, in vec2 p) {
        c = iAudioEnergy > 0. ? vec4(1,1,0,1) : vec4(1,0,1,1);
    }"""
    probe, plain = encode(doc), encode(meter)
    path.write_bytes(probe)
    with audio['watch'](d, 'demand-watch', [endpoint]), child(
            d, 'demand', '--bundle', path, '--resolution', '16x16',
            '--audio-reactive', '--audio-capture', 'source') as request:
        audio['linked'](d, endpoint)
        f.pixels(d, 'live', f.TARGET, (0, 255, 0))
        request(1, 1, 0x81, plain)
        request(2, 1, 0x82)
        f.pixels(d, 'meter-active', f.TARGET, (255, 255, 0))
        # Remove the fallback first so discovery cannot select another input.
        for name in (spare, mic):
            d.run('pw-cli', 'destroy', str(audio['devices'](d)[name][0]))
        f.until('capture disconnected', lambda: not audio['recordings'](d))
        f.pixels(d, 'reader-disconnected', f.TARGET, f.MAGENTA)
        request(1, 2, 0x81, probe)
        f.pixels(d, 'silent-trial', f.TARGET, (0, 0, 255))
        request(3, 2, 0x83)
        f.pixels(d, 'back-to-plain', f.TARGET, f.MAGENTA)
        request(1, 3, 0x81, probe)
        request(2, 3, 0x82)
        request(1, 4, 0x81, plain)
        request(3, 4, 0x83)
        for output in outputs:
            f.pixels(d, 'silent-rollback-' + output, output, (0, 0, 255))
        audio['device'](d, mic, 'Source', 900)
        audio['linked'](d, endpoint)
        f.pixels(d, 'fresh', f.TARGET, (0, 255, 0))
        audio['device'](d, spare, 'Source', 100)


def recipe_cycle(d):
    def graph(gray):
        doc = plain_graph()
        doc['image']['source'] = f'''void mainImage(out vec4 c,in vec2 p) {{
            c = p.x < iResolution.x * 0.5 ? vec4(vec3({gray}), 1.) : vec4(0.);
        }}'''
        return encode(doc)

    def colors(output):
        w, h, data, _ = f.frame(d, output)
        left, right = (3 * (w * (h // 2) + x) for x in (w // 4, w * 3 // 4))
        return tuple(data[left:left + 3]), tuple(data[right:right + 3])

    backdrop = (0, 64, 128)

    def check(label, base, opacity):
        low = [round((base + 3) * opacity + c * (1 - opacity)) for c in backdrop]
        high = [round((base + 16) * opacity + c * (1 - opacity)) for c in backdrop]
        for out in outputs:
            def sample():
                left, right = colors(out)
                return (left, right) if all(lo <= c <= hi for c, lo, hi in zip(left, low, high)) and right == backdrop else None
            left, right = f.until(f'{label}: graded color and transparent backdrop on {out}', sample)
            f.receipt(d, label, output=out, graded=left, backdrop=right)

    path = d.root / 'recipe.ptbundle'
    path.write_bytes(graph(0.6))
    wallpaper = d.root / 'recipe-backdrop.glsl'
    wallpaper.write_text('void mainImage(out vec4 c,in vec2 p){ c=vec4(0.,64./255.,128./255.,1.); }')
    endpoint = audio['MIC'] + ':capture'
    with d.process('recipe-backdrop', d.args.renderer, '--no-audio', wallpaper, extra=f.renderer_env(d)):
        for out in outputs:
            f.pixels(d, 'recipe-backdrop-' + out, out, backdrop)
        for opacity in (1, 0.5):
            label = f'recipe-{opacity}'
            with audio['watch'](d, label + '-watch', [endpoint]), child(
                    d, label, '--bundle', path, '--audio-reactive', '--audio-capture', 'source',
                    '--opacity', str(opacity), '--audio-recipe', 'soft-glow', '--audio-recipe-strength', '1') as request:
                audio['linked'](d, endpoint)
                check(label + '-startup', 153, opacity)
                request(1, 1, 0x81, graph(0.7))
                check(label + '-trial', 179, opacity)
                request(3, 1, 0x83)
                check(label + '-rollback', 153, opacity)


def run(d):
    initial = d.root / 'initial.ptbundle'
    initial.write_bytes(encode(manifest()))
    live_params(d, initial)
    with d.process('standalone', d.args.renderer, '--bundle', initial, '--frame-rate', '5',
                   extra=f.renderer_env(d)):
        sample(d, f.TARGET, False)
    with d.process('saver', d.args.renderer, '--screensaver', '--no-audio', '--bundle', initial,
                   '--output', f'id={f.TARGET},layer=overlay', extra=f.renderer_env(d)):
        sample(d, f.TARGET, False)
    with child(d, 'swap', '--bundle', initial, '--audio-reactive', '--no-audio') as request:
        initial.unlink()
        for output in outputs:
            sample(d, output, False, 4)
        bad = manifest()
        bad['buffers'][0]['source'] = 'syntax error'
        for seq, data, status in [(1, b'bad', 0x94), (2, encode(bad), 0x90)]:
            request(1, seq, status, data)
            history = [sample(d, output, False) for output in outputs]
        # Above the PT1 limit, and different pixels come only from the asset.
        doc = manifest()
        doc['common'] += ' ' * (1024 * 1024 - 600)
        candidate = encode(doc, True)
        assert len(candidate) > 1024 * 1024
        request(1, 3, 0x81, candidate)
        for output in outputs:
            sample(d, output, True)
        request(1, 4, 0x92, b'busy')
        request(2, 4, 0x93)
        request(3, 3, 0x83)
        for output, before in zip(outputs, history):
            # Inspect the first restored frame, not a reset graph that later
            # catches up. Ignore stale compositor frames of the candidate.
            after = sample(d, output, False)
            f.require(after > before, f'{output}: history reset {before} -> {after}')
        request(1, 5, 0x81, candidate)
        request(2, 5, 0x82)
        f.sway(d, 'output', f.PEER, 'disable')
        sample(d, f.TARGET, True)
        f.sway(d, 'output', f.PEER, 'enable')
        for output in outputs:
            sample(d, output, True, 2)

    # The second output exceeds 512 MiB with four pairs; the first can
    # prepare all four. Reject without swapping, then accept a smaller graph.
    initial.write_bytes(encode(plain_graph()))
    with child(d, 'budget', '--managed-bundle', initial, '--render-override', '3000x3000:2:' + f.PEER) as request:
        request(1, 1, 0x96, encode(four_buffers()))
        for output in outputs:
            f.pixels(d, 'retained-' + output, output, f.MAGENTA)
        request(1, 2, 0x81, encode(manifest()))
        for output in outputs:
            sample(d, output, False)
        request(3, 2, 0x83)

    pending_resize(d)
    rollback_resize(d)
    initial.write_bytes(encode(manifest()))
    with child(d, 'retired', '--bundle', initial, expected_exit=3) as request:
        request(1, 1, 0x81, encode(manifest(), True))
        f.sway(d, 'output', f.PEER, 'disable')
        request(0, 0, 0x95)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--renderer', required=True, type=Path)
    parser.add_argument('--egl-vendor', type=Path)
    parser.add_argument('--evidence', type=Path)
    args = parser.parse_args()
    args.renderer = args.renderer.resolve(strict=True)
    logs = args.evidence or Path(tempfile.mkdtemp(prefix='managed-bundle-'))
    if args.evidence:
        logs.mkdir(parents=True, exist_ok=False)
    print('Evidence:', logs, flush=True)
    with tempfile.TemporaryDirectory(prefix='pt-') as tmp, contextlib.ExitStack() as stack:
        d = f.Desktop(Path(tmp), logs, args)
        f.start_sway(d, stack)
        conf = d.config / 'pipewire/pipewire.conf.d/99-synthetic.conf'
        conf.parent.mkdir(parents=True)
        conf.write_text('context.spa-libs = { audiotestsrc = audiotestsrc/libspa-audiotestsrc }')
        audio['private_audio'](d, stack)
        demand_cycle(d)
        recipe_cycle(d)
        reservation_failure(d)
        with audio['watch'](d, 'bundle-silent', silent=True):
            run(d)
    f.checkpoint()
    print('PASS managed bundles; private runtime removed')


if __name__ == '__main__':
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, f.interrupt)
    main()

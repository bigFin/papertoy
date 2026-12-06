#!/usr/bin/env python3
"""Native Soft Glow: real Settings, confirmed snapshots, fixed pixels, synthetic playback only."""
import array
import json
import math
from pathlib import Path
import re
import runpy
import signal
import subprocess as sp
import sys
import time
import tomllib
import wave

D = runpy.run_path(str(Path(__file__).with_name('desktop-audio.py')))
A, S, F, TARGET, until, require, receipt, live = (D[k] for k in ('A', 'S', 'F', 'TARGET', 'until', 'require', 'receipt', 'live'))
# A stationary, audio-blind landscape. No clock, input texture, or audio uniform.
SOURCE = b'''void mainImage(out vec4 c, in vec2 p) {
 vec2 uv=p/iResolution.xy;
 vec3 sky=mix(vec3(.87,.55,.41),vec3(.21,.29,.46),uv.y);
 float sun=1.-smoothstep(.139,.141,length((uv-vec2(.67,.65))*vec2(iResolution.x/iResolution.y,1.)));
 sky=mix(sky,vec3(.82,.67,.40),sun);
 float ridge=.34+.09*sin(uv.x*8.)+.035*cos(uv.x*17.);
 sky=mix(sky,vec3(.33,.32,.47),1.-smoothstep(ridge,ridge+.003,uv.y));
 float nearHill=.17+.05*cos(uv.x*7.)+.035*sin(uv.x*12.);
 c=vec4(mix(sky,vec3(.14,.20,.31),1.-smoothstep(nearHill,nearHill+.003,uv.y)),1.);
}\n'''


def run(d, stack):
    s, endpoints = D['setup'](d, stack)
    origin = s.library / 'Mesa.glsl'
    origin.write_bytes(SOURCE)
    sink = A['A']
    monitor = sink + ':monitor'
    wav = d.root / 'generated.wav'
    rate = 48000
    # Stereo guarantees two named ports and gives the two test arms identical PCM.
    pcm = array.array('h', (int(18000*math.sin(2*math.pi*220*n/rate)) for n in range(rate) for _ in range(2)))
    if sys.byteorder != 'little':
        pcm.byteswap()
    with wave.open(str(wav), 'wb') as out:
        out.setparams((2, 2, rate, 0, 'NONE', 'not compressed'))
        out.writeframes(pcm.tobytes()*5)

    def profile(n, audio=False, glow=False):
        expect = dict(selected_output=TARGET, shader_path=str(origin), shader_source=SOURCE.decode())
        if audio:
            expect['audio'] = 'system-playback'
        if glow:
            expect['recipe'] = 'soft-glow'
        def confirmed():
            if s.profile.exists():
                raw = s.profile.read_bytes()
                doc = tomllib.loads(raw.decode())
                if doc['revision'] == n:
                    require(doc == dict(version=1, revision=n, last_confirmed=expect), str(doc))
                    return raw
        raw = until('exact revision ' + str(n), confirmed)
        (d.logs / f'confirmed-{n}.toml').write_bytes(raw)
        return raw

    def renderer(count, flag, glow=False):
        rows = s.rows()
        args = [flag, '--output', TARGET] + (['--audio-recipe', 'soft-glow'] if glow else [])
        require(len(rows) == count and rows[-1]['args'][:-1] == args and rows[-1]['args'][-1].endswith('.glsl')
                and rows[-1]['managed'] == '1' and rows[-1]['parent'] == app.pid, str(rows))
        require(live(rows[-1]['pid']) and not any(live(r['pid']) for r in rows[:-1]), 'renderer overlap')
        return rows[-1]['pid']

    def no_recorder():
        return not any(o['info']['props'].get('media.class') == 'Stream/Input/Audio'
                       for o in json.loads(d.run('pw-dump', 'Node')))

    def sample(label, check):
        def probe():
            w, h, pixels, ppm = F['frame'](d, TARGET)
            i = 3 * ((h*35//100)*w + w*67//100)
            sun = tuple(pixels[i:i+3])
            if check(sun):
                return sun, ppm
        sun, ppm = until(label, probe)
        (d.logs / (label + '.ppm')).write_bytes(ppm)
        receipt(d, label, sun_rgb=sun, screenshot_sha256=S['digest'](ppm))
        return sun, ppm

    def playback(label, expect_glow):
        A['linked'](d, monitor)
        idle, base = sample(label+'-silence', lambda c: all(abs(x-y)<=1 for x,y in zip(c, (209,171,102))))
        time.sleep(.35)
        require(sample(label+'-still', lambda c:c==idle)[1] == base, 'nonstationary base shader')
        require(A['devices'](d) == endpoints and A['default_is'](d, 'Sink', sink), 'refusing nonfixture graph')
        with d.process(label+'-player', 'pw-play', '--target', sink, '-P', '{ node.name = recipe-player }', wav, service=False) as player:
            def playing():
                links = d.run('pw-link', '-lo').decode()
                return links if all(re.search(rf'^recipe-player:output_{ch}\n\s+\|-> {sink}:playback_{ch}$', links, re.M) for ch in ('FL','FR')) else None
            (d.logs / (label+'-links.txt')).write_text(until('stereo playback links', playing))
            time.sleep(.8)
            tone, lit = sample(label+'-tone', lambda c:c[0]>=idle[0]+6 if expect_glow else c==idle)
            require(player.poll() is None and ((base != lit) == expect_glow), 'wrong pixels during active playback')
            require(player.wait(timeout=8) == 0, 'player failed')
        after, _ = sample(label+'-release', lambda c:max(abs(x-y) for x,y in zip(c,idle))<=1)
        receipt(d, 'controlled playback comparison', recipe=expect_glow, idle=idle, tone=tone, release=after,
                pcm_sha256=S['digest'](wav.read_bytes()))

    edges = [('recipe-player:output_'+ch, sink+':playback_'+ch) for ch in ('FL','FR')]
    with A['watch'](d, 'all-recipe-transitions', [monitor], playback_edges=edges):
        with A['watch'](d, 'off-and-draft', silent=True):
            app = s.launch('settings', TARGET)
            S['status'](d, 'idle', 'Choose a shader')
            s.press('select-base', 'Mesa')
            s.press('settings-tab', 'Settings')
            s.press('apply-off', 'Apply wallpaper')
            saved = profile(1)
            first = renderer(1, '--no-audio')
            s.press('draft-playback', 'System playback')
            s.press('draft-glow', 'Soft Glow')
            (d.logs / 'settings-draft.png').write_bytes(d.run('grim', '-o', F['TARGET'], '-t', 'png', '-'))
            # The catalog blocks Apply once the selected source disappears.
            # The confirmed Off renderer and the profile must stay intact.
            origin.unlink()
            S['status'](d, 'missing-draft', 'Cannot read')
            require(renderer(1, '--no-audio') == first and s.profile.read_bytes()==saved, 'missing draft changed Off')
            origin.write_bytes(SOURCE)
            s.press('draft-shader-only', 'Shader only')
            for label, managed, args in [
                ('unknown-id', True, ['--audio-reactive', '--audio-recipe', 'other.toml', origin]),
                ('off', True, ['--audio-reactive', '--no-audio', '--audio-recipe', 'soft-glow', origin]),
                ('no-playback', True, ['--audio-recipe', 'soft-glow', origin]),
                ('standalone', False, ['--audio-reactive', '--audio-recipe', 'soft-glow', origin]),
                ('pipeline', True, ['--audio-reactive', '--audio-recipe', 'soft-glow', '--pipeline', d.root/'absent.toml']),
                ('source', True, ['--audio-reactive', '--audio-recipe', 'soft-glow', '--audio-capture', 'source', origin]),
                ('target', True, ['--audio-reactive', '--audio-recipe', 'soft-glow', '--audio-target', A['MIC'], origin]),
            ]:
                proc = sp.run([d.args.renderer, '--output', TARGET, *args], cwd=d.cwd,
                              env={**d.env,'PAPERTOY_MANAGED':'1' if managed else '0'}, capture_output=True, input=b'', timeout=5)
                require(proc.returncode == 1 and (b'--audio-recipe requires managed' in proc.stderr or b'managed mode requires' in proc.stderr), str(proc))
                receipt(d, 'rejected', case=label, detail=proc.stderr.decode().strip())
        s.press('apply-shader-only', 'Apply wallpaper')
        saved = profile(2, True)
        second = renderer(2, '--audio-reactive')
        playback('shader-only', False)
        s.press('select-glow', 'Soft Glow')
        require(s.profile.read_bytes()==saved and renderer(2, '--audio-reactive')==second, 'draft restarted playback')
        s.press('apply-glow', 'Apply wallpaper')
        saved = profile(3, True, True)
        renderer(3, '--audio-reactive', True)
        playback('soft-glow', True)
        s.quit('quit-glow', app)
        until('recorder gone after Quit', no_recorder)
        origin.unlink()
        app = s.launch('restored', TARGET)
        S['status'](d, 'restore-status', 'saved source')
        renderer(4, '--audio-reactive', True)
        playback('restored-glow', True)
        require(s.profile.read_bytes()==saved, 'restore rewrote profile')
        # Remove both sinks while sources remain. No alternate source link is allowed.
        for name in [A['B'], sink]:
            d.run('pw-cli', 'destroy', str(endpoints[name][0]))
        until('no sinks left', lambda: set(A['devices'](d))=={A['MIC'], A['SPARE']})
        time.sleep(2.6)
        renderer(4, '--audio-reactive', True)
        s.press('restored-settings-tab', 'Settings')
        s.press('draft-off', 'Off')
        s.press('restored-library-tab', 'Library')
        s.press('select-other', 'Magenta')
        s.press('confirm-settings-tab', 'Settings')
        s.press('confirm-off', 'Apply wallpaper')
        until('returned to Off', no_recorder)
        with A['watch'](d, 'off-after-recipe', silent=True):
            renderer(5, '--no-audio')
            F['pixels'](d, 'quiet-wallpaper', TARGET, F['COLORS']['Magenta'])
            doc=tomllib.loads(s.profile.read_text())
            require(doc['revision']==4 and 'audio' not in doc['last_confirmed'] and 'recipe' not in doc['last_confirmed'], str(doc))
            s.quit('quit-off', app)
            good = s.profile.read_bytes()
            damaged = good + b'\nrecipe = "external.toml"\n'
            s.profile.write_bytes(damaged)
            app = s.launch('recovery', TARGET)
            S['status'](d, 'unrecognized-recipe', 'Recovery needed')
            require(s.profile.read_bytes()==damaged and len(s.rows())==5, 'unrecognized recipe was used or rewritten')
            s.profile.write_bytes(good)
            s.press('recover-saved-off', 'Retry')
            S['status'](d, 'recovered-off', 'saved source')
            renderer(6, '--no-audio')
            require(s.profile.read_bytes()==good, 'Retry rewrote good profile')
            s.quit('quit-recovered', app)
    return [r['pid'] for r in s.rows()]


if __name__ == '__main__':
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, F['SHARED']['interrupt'])
    try:
        D['main'](run, 'native Soft Glow')
    except (F['Failure'], A['Failure'], OSError, ValueError, sp.SubprocessError) as e:
        F['SHARED']['checkpoint']()
        sys.exit(f'FAIL: {e}')

#!/usr/bin/env python3
"""Real surfaceless Mesa compiler and exit-status contract; never launch playback."""
import argparse
from pathlib import Path
import subprocess
from bundle_fixture import manifest, encode
from wayland_fixture import read_exact

p = argparse.ArgumentParser()
p.add_argument('renderer', type=Path)
p.add_argument('mesa_vendor', type=Path)
p.add_argument('--audio-shader', type=Path, help='also exercise a local audio-reactive wallpaper')
a = p.parse_args()
env = dict(LIBGL_ALWAYS_SOFTWARE='1', GALLIUM_DRIVER='llvmpipe',
           MESA_SHADER_CACHE_DISABLE='true', LP_NUM_THREADS='1',
           __EGL_VENDOR_LIBRARY_FILENAMES=str(a.mesa_vendor))
good = (Path(__file__).with_name('fixtures') / 'Cyan field.glsl').read_bytes()
effect_names = ('glow_grade', 'pulse_zoom', 'heat_shift', 'impact_flash', 'shock_ring',
                'prism_bloom', 'bass_ripple', 'kaleido_pulse', 'film_grain', 'radial_blur',
                'vignette_pulse', 'scanline_sync', 'chroma_split', 'zoom_twist',
                'velvet_pulse', 'horizon_sway')
recipe_ids = ('soft-glow', 'pulse-zoom', 'heat-shift', 'impact-flash', 'shock-ring',
              'prism-bloom', 'bass-ripple', 'kaleido-pulse', 'film-grain', 'radial-blur',
              'vignette-pulse', 'scanline-sync', 'chroma-split', 'zoom-twist',
              'velvet-pulse', 'horizon-sway')
for flag in ('--list-effects', '--list-recipes', '--list-styles', '--help'):
    result = subprocess.run([a.renderer.resolve(), flag], capture_output=True, env=env, timeout=8)
    text = (result.stdout + result.stderr).decode()
    assert result.returncode == 0, (flag, text)
    if flag == '--list-styles':
        lines = [line.split('\t') for line in result.stdout.decode().splitlines()]
        assert len(lines) == 9 and [cols[0] for cols in lines] == [str(i) for i in range(9)], lines
        assert [cols[1] for cols in lines] == ['blend', 'pulse', 'drift', 'strobe', 'heat', 'aurora', 'liquid', 'prism', 'vortex']
        assert all(len(cols) == 3 and cols[2] for cols in lines)
    elif flag == '--list-recipes':
        lines = [line.split('\t') for line in result.stdout.decode().splitlines()]
        assert len(lines) == 17 and [cols[0] for cols in lines] == [str(i) for i in range(17)], lines
        assert [cols[1] for cols in lines] == ['shader-only', *recipe_ids]
        assert all(len(cols) == 3 and cols[2] for cols in lines)
    else:
        assert all(recipe in text for recipe in recipe_ids), (flag, text)
        if flag == '--list-effects':
            assert all(name in text for name in effect_names), (flag, text)
        else:
            assert 'blend, pulse, drift, strobe, heat, aurora, liquid, prism, vortex' in text, (flag, text)
shader_path = str(Path(__file__).with_name('fixtures') / 'Cyan field.glsl')
list_conflicts = [
    (['--list-recipes', '--list-styles'], ('--list-recipes', '--list-styles')),
    (['--list-styles', '--list-effects'], ('--list-effects', '--list-styles')),
    (['--list-effects', '--list-recipes'], ('--list-effects', '--list-recipes')),
    (['--list-effects', '--list-recipes', '--list-styles'], ('--list-effects', '--list-recipes', '--list-styles')),
    (['--list-recipes', '--demo'], ('--list-recipes',)),
    (['--list-styles', '--demo'], ('--list-styles',)),
    (['--list-effects', '--demo'], ('--list-effects',)),
    (['--list-recipes', '--raw-rgba'], ('--list-recipes', '--raw-rgba')),
    (['--list-styles', '--raw-rgba'], ('--list-styles', '--raw-rgba')),
    (['--list-recipes', '--render-frames', '16x16', '--duration', '1'], ('--list-recipes', '--render-frames')),
    (['--list-styles', '--render-frames', '16x16', '--duration', '1'], ('--list-styles', '--render-frames')),
    (['--list-recipes', shader_path], ('--list-recipes',)),
    (['--list-styles', shader_path], ('--list-styles',)),
    (['--list-effects', shader_path], ('--list-effects',)),
    (['--list-recipes', '--beat-clock'], ('--list-recipes',)),
    (['--list-styles', '--audio-reactive'], ('--list-styles',)),
    (['--list-recipes', '--help'], ('--list-recipes', '--help')),
]
for conflict_args, expected_tokens in list_conflicts:
    r = subprocess.run([a.renderer.resolve(), *conflict_args], capture_output=True, env=env, timeout=8)
    err = r.stderr.decode()
    assert r.returncode != 0 and not r.stdout, (conflict_args, r.returncode, r.stdout, err)
    assert all(tok in err for tok in expected_tokens), (conflict_args, expected_tokens, err)
print(f'help and self-discovery listings cover sixteen recipes and nine visual styles; rejected {len(list_conflicts)} listing conflicts')
limit = 1024 * 1024
line_and_texture = b'''#if __LINE__ != 49
#error first user line must be 49
#endif
#ifndef texture
void mainImage(out vec4 c,in vec2 p) { c=vec4(0,1,0,1); }
#else
#error texture must be a function, not a macro
#endif
'''
cases = [
    ('no final newline', good.rstrip(b'\r\n'), 0, [b'papertoy-validate/1: llvmpipe']),
    ('user line 4', b'//1\n//2\nvoid mainImage(out vec4 c,in vec2 p){\nc=vec4(unknownSymbol);\n}\n', 2, [b'fragment compile:', b'1:4', b'unknownSymbol']),
    ('mixed line endings retain editor line 4', '\ufeff//1\r\n//2\rvoid\u00a0main\u200bImage(out vec4 c,in vec2 p){\nc=vec4(unknownSymbol);\r\n}\r'.encode(), 2, [b'1:4', b'unknownSymbol']),
    ('directional and regular texture overloads', b'void mainImage(out vec4 c,in vec2 p){c=texture(iChannel0,vec3(1,0,0))+texture(iChannel1,vec3(0,1,0),0.)+texture(iChannel2,p);}', 0, []),
    ('helper without entry point', b'float helper(){return 1.;}', 2, [b'No mainImage(out vec4, in vec2) entry point found (this looks like a Common/helper shader file).']),
    ('link', b'float missingFunction();\nvoid mainImage(out vec4 c,in vec2 p){c=vec4(missingFunction());}\n', 2, [b'program link:', b'missingFunction']),
    ('renderer line 49 and no texture macro', line_and_texture, 0, []),
    ('corrected', good, 0, []), ('exact limit', good.ljust(limit), 0, []),
    ('over limit', good.ljust(limit+1), 4, [b'1 MiB']),
    ('many errors', b'void mainImage(out vec4 c,in vec2 p){\n'+b''.join(f'c=vec4(unknown{i});\n'.encode() for i in range(1200))+b'}\n', 2, [b'fragment compile:']),
    ('unavailable', good, 3, [b'Validation unavailable:']),
]
simple = b'vec4 texture(sampler2D s,vec3 d){return vec4(1,0,0,0);}\n'
biased = b'vec4 texture(sampler2D s,vec3 d,float bias){return vec4(0,1,0,0);}\n'
both = simple + biased
line_guard = b'#if __LINE__ != 49\n#error wrong preamble length\n#endif\n'
directional = b'''void mainImage(out vec4 c,in vec2 p){
    c = texture(iChannel0,vec3(1)) + texture(iChannel1,vec3(1),0.);
    c.b = iResolution.z;
    c.a = 1.;
}'''
for name, helpers in [('simple', simple), ('biased', biased), ('both', both)]:
    cases.append(('custom directional ' + name, line_guard + helpers + directional, 0, []))
cases += [
    ('collision and bad source preserve original line', simple + b'void mainImage(out vec4 c,in vec2 p){c=vec4(unbound);}', 2,
     [b'0:49', b'1:1', b'texture', b'unbound']),
    ('collision followed by failed link', simple + b'float missing();void mainImage(out vec4 c,in vec2 p){c=vec4(missing());}',
     2, [b'fragment compile:', b'0:49', b'texture']),
]
for case, data, code, parts in cases:
    runenv = dict(env)
    if case == 'unavailable': runenv['__EGL_VENDOR_LIBRARY_FILENAMES'] = '/nonexistent/mesa.json'
    r = subprocess.run([a.renderer.resolve(), '--validate-glsl'], input=data, capture_output=True, env=runenv, timeout=8)
    assert r.returncode == code and not r.stdout and len(r.stderr) <= 17000 and all(x in r.stderr for x in parts), (case,r.returncode,r.stderr[:2000])
    print(case, 'exit', code, 'bytes', len(r.stderr), r.stderr[:500].decode(errors='replace').strip())

probe = (Path(__file__).with_name('fixtures') / 'unconfigured-channels.glsl').read_bytes()
r = subprocess.run([a.renderer.resolve(), '--preview-glsl'], input=probe, capture_output=True, env=env, timeout=8)
expected = b'papertoy-preview/1 384 216 rgba8\n' + bytes((0, 0, 0, 255)) * (384 * 216)
assert r.returncode == 0 and r.stdout == expected, (r.returncode, r.stdout[:48], r.stderr[:1000])
print('unconfigured channels preview exit 0: all 384x216 pixels black')

r = subprocess.run([a.renderer.resolve(), '--preview-glsl'], input=line_and_texture, capture_output=True, env=env, timeout=8)
assert r.returncode == 0 and r.stdout == b'papertoy-preview/1 384 216 rgba8\n' + bytes((0, 255, 0, 255)) * (384 * 216), r.stderr
print('line 49 and no texture macro in preview: all 384x216 pixels green')
for helpers, rgb in [(simple, (255, 0, 255)), (biased, (0, 255, 255)), (both, (255, 255, 255))]:
    r = subprocess.run([a.renderer.resolve(), '--preview-glsl'], input=line_guard + helpers + directional,
                       capture_output=True, env=env, timeout=8)
    assert r.returncode == 0 and r.stdout.split(b'\n', 1)[1] == bytes((*rgb, 255)) * (384 * 216), r.stderr
print('custom directional overloads and square pixels in preview')


def validate(data, code, token=b''):
    result = subprocess.run([a.renderer.resolve(), '--validate-glsl', '--bundle'],
                            input=data, capture_output=True, env=env, timeout=15)
    assert result.returncode == code and token in result.stderr and not result.stdout, result
    print('bundle validation', code, token)


doc = manifest()
validate(encode(dict(doc, common=doc['common'] + '\n' + both.decode())), 0)
for name, noise in zip("BCD", ("noise-rgba-64", "noise-gray-256", "noise-rgba-256")):
    doc['buffers'].append(dict(id=name, source=doc['image']['source'],
                               channels=[dict(slot=0, source=noise)]))
validate(encode(doc), 0)
for part, label in ((doc['buffers'][0], b'[Buffer A]'), (doc['image'], b'[Image]')):
    original = part['source']
    part['source'] = 'not GLSL'
    validate(encode(doc), 2, label)
    part['source'] = original
validate(encode(dict(doc, common='this is broken')), 2, b'[Common]')
validate(encode(doc)[:-1], 4)
validate(encode(dict(doc, common=' ' * limit)), 4)
validate(bytes(80 * limit + 1), 4, b'80 MiB')

dirty_doc = manifest()
dirty_doc['common'] = '\ufefffloat\u00a0buffer\u200bValue(){\r\nreturn 0.5;\r}\r'
dirty_doc['buffers'][0]['source'] = '\ufeffvoid\u00a0mainImage(out vec4 c,in vec2 p){\rc=vec4(bufferValue());\r\n}'
dirty_doc['image']['source'] = '\ufeffvoid\u00a0mainImage(out vec4 c,in vec2 p){\r\nc=texture(iChannel0,vec3(1,0,0));\r}'
dirty_doc['image']['channels'] = [dict(slot=0, source='buffer:A')]
dirty_data = encode(dirty_doc)
validate(dirty_data, 0)
r = subprocess.run([a.renderer.resolve(), '--preview-glsl', '--bundle'], input=dirty_data,
                   capture_output=True, env=env, timeout=12)
assert r.returncode == 0 and r.stdout == b'papertoy-preview/1 384 216 rgba8\n' + bytes([128, 128, 128, 255]) * (384 * 216), r.stderr
print('bundle Unicode Common, Buffer A and Image preview exit 0: RGB all 128')


def check_frame(frame, w, h, blue):
    assert len(frame) == w*h*4
    for x, y, r, g in [(0, 0, 255, 0), (w-1, 0, 0, 255), (0, h-1, 0, 0), (w-1, h-1, 255, 255)]:
        pos = 4*(w*y+x)
        assert frame[pos:pos+4] == bytes([r, g, blue, 255]), (x, y, frame[pos:pos+4])


for args, kind, w, h in [(['--preview-still', '--bundle'], 'preview', 384, 216),
                         (['--export-still', '64', '48', '--bundle'], 'still', 64, 48)]:
    r = subprocess.run([a.renderer.resolve(), *args], input=encode(doc), env=env,
                       capture_output=True, timeout=12)
    assert r.returncode == 0, r.stderr
    header, pixels = r.stdout.split(b'\n', 1)
    assert header == f'papertoy-{kind}/1 {w} {h} rgba8'.encode()
    check_frame(pixels, w, h, 8)
    print('bundle', kind, 'silent frame 8')

with subprocess.Popen([a.renderer.resolve(), '--preview-live', '--bundle'], env=env,
                      stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
    try:
        proc.stdin.write(encode(doc))
        proc.stdin.close()
        header = b'papertoy-live/1 384 216 rgba8\n'
        fd = proc.stdout.fileno()
        assert read_exact(fd, len(header), 'live header') == header
        for i in (1, 2):
            check_frame(read_exact(fd, 384*216*4, 'live frame'), 384, 216, i)
        print('bundle live frames 1, 2')
    finally:
        proc.kill()


def frames(source, *flags, count=3, mode='--preview-live-glsl'):
    with subprocess.Popen([a.renderer.resolve(), mode, *flags], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, env=env) as proc:
        try:
            proc.stdin.write(source)
            proc.stdin.close()
            header = b'papertoy-live/2 384 216 rgba8 meter8\n' if '--preview-meter' in flags else b'papertoy-live/1 384 216 rgba8\n'
            fd = proc.stdout.fileno()
            # Cold llvmpipe compiles the first frame and live preview can
            # also yield once for as long as that first render took.
            assert read_exact(fd, len(header), 'live header', timeout=20) == header
            return [(read_exact(fd, 8, 'meter', timeout=20 if i == 1 else 4) if '--preview-meter' in flags else None,
                     read_exact(fd, 384 * 216 * 4, 'rgba', timeout=20 if i == 1 else 4)) for i in range(count)]
        finally:
            proc.kill()


params = '016400000064008700640000'
reactive = '01500304055a008700960000'
beat = ['--preview-test-beat', params, '--preview-meter']
meter_shader = b'''void mainImage(out vec4 c, in vec2 p) {
    c = vec4(iAudioLevel, iAudioBass, iAudioBeat, 1.);
    if (p.x > 100.) c = vec4(iAudioImpact, iAudioEnergy, iAudioActive, 1.);
    if (p.x > 200.) c = vec4(iAudioMid, iAudioTreble, iResolution.z, 1.);
}'''
assert frames(good, '--preview-meter', count=1)[0][0] == bytes(8)
for meter, pixels in frames(meter_shader, *beat, count=6):
    assert meter[7] == 255 and any(meter[:7])
    for x, indices in [(0, [0, 1, 4]), (150, [5, 6, 7]), (250, [2, 3, 7])]:
        assert all(abs(pixels[4*x+i] - meter[j]) <= 1 for i, j in enumerate(indices)), (pixels[4*x:4*x+3], meter)
texture_shader = b'''void mainImage(out vec4 c,in vec2 p) {
    bool size = iChannelResolution[0] == vec3(512,2,1);
    c = vec4(texelFetch(iChannel0,ivec2(1,0),0).r, float(size),
             iChannelTime[0] > 0. ? texelFetch(iChannel0,ivec2(int(p.x),1),0).r : 0., 1.);
}'''
tex = frames(texture_shader, *beat, '--preview-test-beat-channel0', mode='--preview-live-gpu-glsl')
assert tex[0][1][:3] == bytes((255, 255, 0)) and all(frame[2] > 0 for _, frame in tex[1:])
assert tex[1][1] != tex[2][1]
assert frames(good, '--preview-test-beat', '013200000064008700640000', count=1)[0][1][:4] == bytes((0, 128, 128, 255))
for recipe in range(1, 17):
    record = params[:8] + f'{recipe:02x}' + params[10:]
    samples = frames(b'void mainImage(out vec4 c,in vec2 p){c=vec4(.6,.5,.4,1);}',
                     '--preview-test-beat', record, '--preview-meter', count=6)
    assert len({frame for _, frame in samples}) >= 2, recipe
if a.audio_shader:
    live = frames(a.audio_shader.read_bytes(), '--preview-test-beat', reactive, '--preview-meter', count=5)
    assert all(meter[7] and any(meter[:7]) for meter, _ in live)
    assert all(sum(abs(x-y) > 3 for x, y in zip(left[1], right[1])) > 1000
               for left, right in zip(live, live[1:]))
    print('changing audio frames:', a.audio_shader)
print('meter matches all eight uniforms; live texture, gain and sixteen recipes passed')

bad = [[mode, *flag] for mode in ['--validate-glsl', '--preview-glsl', '--export-still', '--screensaver', '--demo']
       for flag in [beat[:2], ['--preview-test-beat-channel0'], ['--preview-meter']]]
bad += [['--preview-live-glsl', '--preview-test-beat', text]
        for text in [params[:-1], params + '0', 'gg' + params[2:], '02' + params[2:], params[:-1] + '1',
                     params[:6] + '09' + params[8:], params[:8] + '11' + params[10:]]]
bad += [['--preview-live-glsl', '--preview-test-beat-channel0'],
        ['--preview-live-glsl', '--bundle', *beat, '--preview-test-beat-channel0'],
        ['--preview-live-glsl', '--preview-meter', '--preview-meter']]
for args in bad:
    r = subprocess.run([a.renderer.resolve(), *args], input=good, env=env, capture_output=True, timeout=4)
    assert r.returncode == 3 and not r.stdout and not r.stderr, (args, r)
print('rejected', len(bad), 'invalid preview options before EGL or wallpaper startup')

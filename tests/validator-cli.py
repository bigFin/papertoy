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
a = p.parse_args()
env = dict(LIBGL_ALWAYS_SOFTWARE='1', GALLIUM_DRIVER='llvmpipe',
           MESA_SHADER_CACHE_DISABLE='true', LP_NUM_THREADS='1',
           __EGL_VENDOR_LIBRARY_FILENAMES=str(a.mesa_vendor))
good = (Path(__file__).with_name('fixtures') / 'Cyan field.glsl').read_bytes()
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


def validate(data, code, token=b''):
    result = subprocess.run([a.renderer.resolve(), '--validate-glsl', '--bundle'],
                            input=data, capture_output=True, env=env, timeout=15)
    assert result.returncode == code and token in result.stderr and not result.stdout, result
    print('bundle validation', code, token)


doc = manifest()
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

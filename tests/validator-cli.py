#!/usr/bin/env python3
"""Real surfaceless Mesa compiler and exit-status contract; never launch playback."""
import argparse
from pathlib import Path
import subprocess

p = argparse.ArgumentParser()
p.add_argument('renderer', type=Path)
p.add_argument('mesa_vendor', type=Path)
a = p.parse_args()
env = dict(LIBGL_ALWAYS_SOFTWARE='1', GALLIUM_DRIVER='llvmpipe',
           MESA_SHADER_CACHE_DISABLE='true', LP_NUM_THREADS='1',
           __EGL_VENDOR_LIBRARY_FILENAMES=str(a.mesa_vendor))
good = (Path(__file__).with_name('fixtures') / 'Cyan field.glsl').read_bytes()
limit = 1024 * 1024
cases = [
    ('no final newline', good.rstrip(b'\r\n'), 0, [b'papertoy-validate/1: llvmpipe']),
    ('user line 4', b'//1\n//2\nvoid mainImage(out vec4 c,in vec2 p){\nc=vec4(unknownSymbol);\n}\n', 2, [b'fragment compile:', b'1:4', b'unknownSymbol']),
    ('link', b'float missingFunction();\nvoid mainImage(out vec4 c,in vec2 p){c=vec4(missingFunction());}\n', 2, [b'program link:', b'missingFunction']),
    ('renderer line semantics', b'#if __LINE__ == 1\n#error unexpected logical line\n#endif\n'+good, 0, []),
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

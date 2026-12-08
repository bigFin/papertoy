#!/usr/bin/env python3
"""Check dimensions, one opaque frame, shader inputs and rejection on the packaged helper."""
import subprocess
import sys

helper = sys.argv[1]
mode = "--export-still-glsl"


def render(*args, source=b""):
    return subprocess.run([helper, mode, *map(str, args)], input=source,
                          capture_output=True, timeout=30)


for w, h in [(321, 181), (181, 321), (4096, 2160)]:
    source = f"""void mainImage(out vec4 c, in vec2 p) {{
        bool still = iResolution.xy == vec2({w}.0, {h}.0) &&
            iTime == 0.75 && iTimeDelta == 0.0 && iFrame == 0 && iFrameRate == 0.0 &&
            iAudioBands == vec4(0) && iAudioActive == 0.0;
        c = !still ? vec4(0, 1, 0, 1) :
            p.y > {h // 2}.0 ? vec4(1, 0, 0, .25) : vec4(0, 0, 1, .5);
    }}
""".encode()
    frame = render(w, h, source=source)
    assert frame.returncode == 0 and b"papertoy-still/1: llvmpipe" in frame.stderr, frame.stderr
    header = f"papertoy-still/1 {w} {h} rgba8\n".encode()
    assert frame.stdout.startswith(header)
    rows = memoryview(frame.stdout)[len(header):]
    assert len(rows) == w * h * 4
    for y in range(h):
        color = b"\xff\0\0\xff" if y < h - h // 2 else b"\0\0\xff\xff"
        assert rows[y * w * 4:(y + 1) * w * 4] == color * w, (w, h, y)
    print(f"PASS: {w}x{h}, one opaque top-down software frame, fixed time, silent audio")

for args in [(), (1,), (1, 2, "--preview-glsl"), (0, 1), (1, -2), ("+1", 2),
             ("01", 2), ("1x1", 2), (4097, 1), (1, 4097), (4096, 2161), (2**64, 1)]:
    invalid = render(*args)
    assert invalid.returncode == 3 and not invalid.stdout, (args, invalid)
for legacy in ["--validate-glsl", "--preview-glsl", "--preview-live-glsl",
               "--preview-live-auto-glsl", "--format-glsl"]:
    invalid = subprocess.run([helper, legacy, "123"], capture_output=True, timeout=8)
    assert invalid.returncode == 3 and not invalid.stdout, (legacy, invalid)
invalid = render(1, 1, source=b"not GLSL")
assert invalid.returncode == 2 and not invalid.stdout, invalid
simple = b"void mainImage(out vec4 c, in vec2 p) { c = vec4(1); }\n"
limit = render(1, 1, source=simple.ljust(1024 * 1024, b" "))
assert limit.returncode == 0 and limit.stdout == b"papertoy-still/1 1 1 rgba8\n" + b"\xff" * 4, limit
oversized = render(1, 1, source=b" " * (1024 * 1024 + 1))
assert oversized.returncode == 4 and not oversized.stdout, oversized
print("PASS: argument arity, axis and pixel caps, compile failure and 1 MiB source cap")

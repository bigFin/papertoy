#!/usr/bin/env python3
"""Check packaged silent still and live previews without a Wayland session."""

import os
import select
import subprocess
import sys
import time

helper = sys.argv[1]
source = b"""void mainImage(out vec4 color, in vec2 p) {
    bool still = iResolution.xy == vec2(384.0, 216.0) &&
        iTime == 0.75 && iTimeDelta == 0.0 && iFrame == 0 &&
        iAudioBands == vec4(0.0) && iAudioActive == 0.0;
    color = !still ? vec4(0, 1, 0, 1) :
        p.y > 108.0 ? vec4(1, 0, 0, 0.5) : vec4(0, 0, 1, 0.5);
}
"""
header = b"papertoy-preview/1 384 216 rgba8\n"


def render(code):
    return subprocess.run([helper, "--preview-glsl"], input=code, capture_output=True, timeout=8)


frame = render(source)
assert frame.returncode == 0, frame.stderr.decode(errors="replace")
assert b"llvmpipe" in frame.stderr, frame.stderr
assert frame.stdout.startswith(header)
assert frame.stdout[len(header):] == (b"\xff\0\0\xff" * (384 * 108)
                                     + b"\0\0\xff\xff" * (384 * 108))
invalid = render(b"this is not GLSL\n")
assert invalid.returncode == 2 and not invalid.stdout, invalid
at_limit = render(source.ljust(1024 * 1024, b" "))
assert at_limit.returncode == 0 and at_limit.stdout == frame.stdout, at_limit.stderr
oversized = render(b" " * (1024 * 1024 + 1))
assert oversized.returncode == 4 and not oversized.stdout, oversized
print("PASS: packaged still, exact opaque top-down RGBA, fixed time, silent audio, GLSL diagnostics, input cap")

stream_header = b"papertoy-live/1 384 216 rgba8\n"
animation = b"""void mainImage(out vec4 c, in vec2 p) {
    bool silent = iAudioActive == 0.0 && iAudioBands == vec4(0);
    c = silent && iFrame > 0 && iTime > 0.0 ? vec4(0,1,0,1) : vec4(0,0,1,1);
}
"""

def exact(stream, length, timeout=8):
    end = time.monotonic() + timeout
    data = bytearray()
    while len(data) < length:
        left = end - time.monotonic()
        assert left > 0 and select.select([stream], [], [], left)[0], "live frame timed out"
        chunk = os.read(stream.fileno(), length - len(data))
        assert chunk, "live helper closed before returning the frame"
        data.extend(chunk)
    return bytes(data)


for mode in ("--preview-live-glsl", "--preview-live-auto-glsl"):
    with subprocess.Popen([helper, mode], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE) as live:
        try:
            live.stdin.write(animation)
            live.stdin.close()
            assert exact(live.stdout, len(stream_header)) == stream_header
            assert exact(live.stdout, 384 * 216 * 4) == b"\0\0\xff\xff" * (384 * 216)
            assert exact(live.stdout, 384 * 216 * 4) == b"\0\xff\0\xff" * (384 * 216)
        finally:
            live.terminate()
            live.wait(timeout=5)
    print(f"PASS: {mode} advances time and frame with silent audio")

unformatted = b"void mainImage(out vec4 c,in vec2 p){c=vec4(1);}\n"
formatted = subprocess.run(
    [helper, "--format-glsl"], input=unformatted, capture_output=True, timeout=4,
)
assert formatted.returncode == 0, formatted.stderr
assert b"\n    c = vec4(1);\n" in formatted.stdout, formatted.stdout
assert render(formatted.stdout).returncode == 0
broken = subprocess.run(
    [helper, "--format-glsl"], input=b"void mainImage() { vec4( ; }\n",
    capture_output=True, timeout=4,
)
assert broken.returncode != 0 and not broken.stdout and broken.stderr
print("PASS: sandboxed GLSL formatter accepts valid input and rejects broken syntax")

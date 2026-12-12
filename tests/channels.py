#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Check channel pixels and postprocess isolation on two private Sway outputs."""
import argparse
import contextlib
from pathlib import Path
import signal
import struct
import tempfile
import zlib

from wayland_fixture import Desktop, TARGET, PEER, Failure, center, checkpoint, frame, interrupt, pixels, start_sway, sway, until


def check_buffers(d):
    common = d.root / 'common.glsl'
    common.write_text('float stepSize() { return .25; } // no trailing newline')
    image = d.root / 'image.glsl'
    image.write_text('void mainImage(out vec4 c, in vec2 p) { c=vec4(stepSize(),0,1,1); } //')
    with d.app('common', '--common', common, image):
        pixels(d, 'common', TARGET, (64, 0, 255))

    pipeline = d.root / 'buffers.toml'
    a = d.root / 'a.glsl'
    # Retain the first three samples even if the compositor coalesces
    # frames during Mesa's initial shader compilation.
    a.write_text("""void mainImage(out vec4 c, in vec2 p) {
    vec4 old = texture(iChannel0, p/iResolution.xy);
    bool ok = iChannelResolution[0] == vec3(iResolution.xy,1)
        && (iFrame == 0 ? old == vec4(0) && iChannelTime[0] == 0.
                        : abs(iChannelTime[0] - (iTime-iTimeDelta)) < .001)
        && old.r == float(min(iFrame,3))*stepSize();
    float marker = iFrame == 0 ? (iResolution.x == 800. ? -2. : -.5) : old.a;
    c = iFrame < 3 ? vec4(old.r+stepSize(), old.rg, marker) : old;
    if (!ok) c = vec4(-1);
} //""")
    image.write_text("""void mainImage(out vec4 c, in vec2 p) {
    vec4 a = textureLod(iChannel0,vec2(.5),1.);
    bool ok = iChannelTime[0] == iTime && iFrameRate == 2.
        && a.r == float(min(iFrame+1,3))*stepSize() && iFrame >= 2 && a.g == .5
        && a.a == (iResolution.x == 800. ? -2. : -.5);
    c = vec4(a.b, -a.a, a.r, 1.);
    if (iResolution.x == 800.) c.rb = c.br;
    if (iResolution.x == 320.) c.r = float(min(iFrame,16))/16.;
    if (!ok) c = vec4(1,0,1,1);
} //""")
    counter = """[pipeline]
common="common.glsl"
[[buffers]]
id="A"
path="a.glsl"
channels=["0=buffer:A,filter=mipmap"]
[[passes]]
kind=base
path="image.glsl"
channels=["0=buffer:A,filter=mipmap"]
"""
    pipeline.write_text(counter)
    args = ['--no-audio', '--frame-rate', '2', '--pipeline', pipeline]
    with d.app('counter', *args):
        pixels(d, 'counter', TARGET, (64, 128, 191))
        sway(d, 'output', TARGET, 'mode', '800x600')
        pixels(d, 'resized-history', TARGET, (191, 255, 64))

    # Changing logical size while holding the render size fixed must not
    # restart the counter. Glow uses the same built-in pass as Soft Glow;
    # the visible swizzle makes the final postprocess path observable.
    (d.root / 'swap.glsl').write_text("""#version 330 core
uniform sampler2D uInputTexture;
in vec2 vUv;
out vec4 color;
void main() { color=texture(uInputTexture,vUv).bgra; }
""")
    pipeline.write_text(counter + """[[passes]]
kind=postprocess
effect=glow_grade
[[passes]]
kind=postprocess
path="swap.glsl"
""")
    with d.app('feedback-post', '--resolution', '320x240', *args):
        def marker():
            w, h, data, _ = frame(d, TARGET)
            offset = (w*(h//2)+w//2)*3
            return (w, h), tuple(data[offset:offset+3])

        def established():
            _, rgb = marker()
            if rgb[:2] == (191, 128) and 48 <= rgb[2] < 255:
                return rgb[2]

        before = until('postprocess history', established)
        print('post-history', before, flush=True)
        sway(d, 'output', TARGET, 'mode', '640x480')

        def configured():
            size, rgb = marker()
            if size == (640, 480) and rgb[2] != before:
                if rgb[:2] != (191, 128) or not before < rgb[2] <= before + 128:
                    raise Failure(f'same-size configure broke feedback: {rgb}')
                return rgb
        print('same render size', until('same render size, next frame', configured), flush=True)

    # Declare B first. B doubles current A; A uses last B, so B progresses
    # through .125, .375, .875 rather than lagging a frame.
    a.write_text("""void mainImage(out vec4 c, in vec2 p) {
    vec3 b = texture(iChannel0,vec2(.5)).rgb;
    c = vec4(b.r+.0625, iTime, iTimeDelta, float(iFrame));
}""")
    (d.root / 'b.glsl').write_text("""void mainImage(out vec4 c, in vec2 p) {
    vec4 a = texture(iChannel0,vec2(.5));
    bool ok = a.a == float(iFrame) && iChannelTime[0] == iTime
        && abs(a.g-iTime)<.002 && abs(a.b-iTimeDelta)<.002;
    vec4 old = texture(iChannel1,vec2(.5));
    c = iFrame < 3 ? vec4(a.r*2.,old.rg,1) : old;
    if (!ok) c = vec4(-1);
}""")
    image.write_text("""void mainImage(out vec4 c, in vec2 p) {
    c = texture(iChannel0,vec2(.5)).bgra;
    if (texture(iChannel1,vec2(.5)).a != float(iFrame)) c = vec4(1,0,1,1);
}""")
    pipeline.write_text("""[[buffers]]
id="B"
path="b.glsl"
channels=["0=buffer:A","1=buffer:B"]
[[buffers]]
id="A"
path="a.glsl"
channels=["0=buffer:B"]
[[passes]]
kind=base
path="image.glsl"
channels=["0=buffer:B","1=buffer:A"]
""")
    with d.app('ordered', *args):
        pixels(d, 'ordered-history', TARGET, (32, 96, 223))

    # Both new passes run after B, despite D being listed first. Only the
    # final draw should see the 50% gain; no pass may own another's texture.
    (d.root / 'c.glsl').write_text("""void mainImage(out vec4 c, in vec2 p) {
    bool ok = texelFetch(iChannel1,ivec2(0),0) == vec4(1,0,0,1)
        && iChannelResolution[2] == vec3(64,64,1)
        && iChannelResolution[3] == vec3(512,2,1);
    c = ok ? texture(iChannel0,vec2(.5)) : vec4(0);
}""")
    (d.root / 'd.glsl').write_text("""void mainImage(out vec4 c, in vec2 p) {
    c = texture(iChannel0,vec2(.5));
}""")
    pipeline.write_text(pipeline.read_text().replace('0=buffer:B","1=buffer:A', '0=buffer:D","1=buffer:A') + """
[[buffers]]
id="D"
path="d.glsl"
channels=["0=buffer:C"]
[[buffers]]
id="C"
path="c.glsl"
channels=["0=buffer:B","1=file=textures/four,colors.png","2=noise-rgba-64","3=audio"]
""")
    with d.app('four-buffers', '--brightness', '50', *args):
        pixels(d, 'four-buffers', TARGET, (16, 48, 112))

    # Keep the same surface and process. The counter only restarts from a
    # transparent previous target at frame zero; stale history latches red.
    a.write_text("""void mainImage(out vec4 c, in vec2 p) {
    vec4 old = texture(iChannel0,vec2(.5));
    bool ok = iFrame == 0 ? old == vec4(0) : old == vec4(float(iFrame));
    c = ok ? vec4(float(iFrame+1)) : vec4(-1);
}""")
    image.write_text("""void mainImage(out vec4 c, in vec2 p) {
    bool ok = texture(iChannel0,vec2(.5)) == vec4(float(iFrame+1));
    c = !ok ? vec4(1,0,0,1) : iFrame < 5 ? vec4(0,1,0,1) : vec4(0,0,1,1);
}""")
    pipeline.write_text(''.join(f'[[buffers]]\nid="{name}"\npath="a.glsl"\nchannels=["0=buffer:{name}"]\n'
                                for name in 'ABCD')
                        + '[[passes]]\nkind=base\npath="image.glsl"\nchannels=["0=buffer:A"]\n')
    with d.app('budget-resume', *args):
        pixels(d, 'before-budget', TARGET, (0, 0, 255))
        sway(d, 'output', TARGET, 'mode', '3072x3072')
        log = d.logs / 'budget-resume.log'
        until('feedback budget rejection', lambda: 'FeedbackBudgetExceeded' in log.read_text())
        sway(d, 'output', TARGET, 'mode', '640x480')
        pixels(d, 'resumed-cleared', TARGET, (0, 255, 0))
        pixels(d, 'resumed-running', TARGET, (0, 0, 255))
        if log.read_text().count(f'Rendering on output: {TARGET} ') != 1:
            raise Failure('resize replaced the wallpaper instead of resuming it')


def check_png(d):
    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))

    red, green, blue, yellow = (255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 0)
    image = d.root / 'textures' / 'four,colors.png'
    image.parent.mkdir()
    raw = bytes((0, *red, *green, 0, *blue, *yellow))
    image.write_bytes(b'\x89PNG\r\n\x1a\n'
                      + chunk(b'IHDR', struct.pack('>IIBBBBB', 2, 2, 8, 2, 0, 0, 0))
                      + chunk(b'IDAT', zlib.compress(raw)) + chunk(b'IEND', b''))
    shader = d.root / 'png.glsl'
    pipeline = d.root / 'png.toml'
    for flip in (False, True):
        label = 'png-pipeline' if flip else 'png-cli'
        path = image.relative_to(pipeline.parent) if flip else image
        specs = [f'0=file={path},wrap=repeat,filter=nearest,vflip=false',
                 f'1=file={path},wrap=clamp,filter=linear,vflip=true',
                 f'3=file={path},filter=mipmap']
        shader.write_text("""
void mainImage(out vec4 c, in vec2 p) {
    bool ok = iChannelResolution[0] == vec3(2,2,1) && iChannelResolution[1] == vec3(2,2,1)
        && iChannelResolution[3] == vec3(2,2,1) && textureSize(iChannel3,1) == ivec2(1)
        && iChannelTime[0] == 0. && iChannelTime[1] == 0. && iChannelTime[3] == 0.
        && texture(iChannel0,vec2(1.375,.25)) == vec4(1,0,0,1)
        && texture(iChannel1,vec2(1.375,.25)) == vec4(1,1,0,1)
        && all(lessThan(abs(texture(iChannel1,vec2(.5,.25)).rgb - vec3(.5)),vec3(.005)))
        && all(lessThan(abs(textureLod(iChannel3,vec2(.5),1.).rgb - vec3(.5,.5,.25)),vec3(.005)));
    vec2 uv = .25 + .5 * floor(2. * p / iResolution.xy);
    c = ok ? texture(CHANNEL, uv) : vec4(1,0,1,1);
}
""".replace('CHANNEL', 'iChannel1' if flip else 'iChannel0'))
        if flip:
            assert d.cwd != pipeline.parent
            pipeline.write_text('[[passes]]\nkind=base\npath="png.glsl"\nchannels=['
                                + ','.join(f'"{spec}"' for spec in specs) + ']\n')
            args = ['--pipeline', pipeline]
        else:
            args = [arg for spec in specs for arg in ('--channel', spec)] + [shader]
        with d.app(label, '--no-audio', *args):
            for output in (TARGET, PEER):
                def sample():
                    w, h, data, ppm = frame(d, output)
                    rgb = [tuple(data[i:i+3]) for y in (h//4, 3*h//4) for x in (w//4, 3*w//4)
                           for i in [(y*w+x)*3]]
                    (d.logs / f'{label}-{output}.ppm').write_bytes(ppm)
                    # The compositor captures top first, opposite GL's y axis.
                    if rgb == ([red, green, blue, yellow] if flip else [blue, yellow, red, green]):
                        return rgb
                print(label, output, until(label + output, sample), flush=True)


def check(d):
    check_png(d)
    check_buffers(d)
    shader = d.root / 'channels.glsl'
    shader.write_text("""
void mainImage(out vec4 c, in vec2 p) {
    bool ok = iSampleRate == 48000. && iChannelTime[0] == 0. && iChannelTime[3] == 0.
        && iChannelResolution[0] == vec3(512,2,1) && iChannelResolution[3] == vec3(512,2,1)
        && textureSize(iChannel0, 0) == ivec2(512,2) && textureSize(iChannel3, 9) == ivec2(1)
        && texelFetch(iChannel0, ivec2(int(p.x)%512,int(p.y)%2), 0) == vec4(0,0,0,1)
        && textureLod(iChannel3,vec2(.5),9.) == vec4(0,0,0,1);
    c = ok ? vec4(0,1,0,1) : vec4(1,0,0,1);
}
""")
    with d.app('audio-off', '--channel', '0=audio', '--channel', '3=audio,filter=mipmap', shader):
        for output in (TARGET, PEER):
            pixels(d, 'audio-off' + output, output, (0, 255, 0))

    shader.write_text("""
void mainImage(out vec4 c, in vec2 p) {
    vec4 a = texture2D(iChannel0, vec2(0.5 / 256.0));
    vec4 b = texture(iChannel1, vec2(-1.0));
    vec4 black = texture(iChannel2, vec2(0.5));
    vec4 flipped = texelFetch(iChannel3, ivec2(0), 0);
    bool ok = iResolution.xy == vec2(320,240)
        && iChannelResolution[0] == vec3(256,256,1)
        && iChannelResolution[1] == vec3(256,256,1)
        && iChannelResolution[2] == vec3(0)
        && iChannelResolution[3] == vec3(64,64,1)
        && iChannelTime[0] == 0. && iChannelTime[2] == 0.
        && textureSize(iChannel0, 8) == ivec2(1)
        && round(a*255.) == vec4(193,92,2,137)
        && round(b*255.) == vec4(206,206,206,255)
        && black == vec4(0,0,0,1)
        && round(flipped*255.) == vec4(109,194,152,74);
    c = ok ? vec4(a.r, b.g, flipped.r, 1) : vec4(1,0,0,1);
}
""")
    specs = ['0=noise-rgba-256,filter=mipmap', '1=noise-gray-256,wrap=clamp,filter=nearest',
             '3=noise-rgba-64,vflip=true']
    flags = [arg for spec in specs for arg in ('--channel', spec)]
    post = d.root / 'post.glsl'
    # The post target has no mipmaps. A lingering mipmap sampler on unit 0
    # makes the input incomplete, turning this pixel black.
    post.write_text("""#version 330 core
uniform sampler2D uInputTexture;
in vec2 vUv;
out vec4 color;
void main() { color = texture(uInputTexture, vUv).bgra; }
""")
    pipeline = d.root / 'pipeline.toml'
    pipeline.write_text('[[passes]]\nkind=base\npath="channels.glsl"\nchannels=[\n'
                        + ''.join(f'  "{spec}",\n' for spec in specs)
                        + ']\n[[passes]]\nkind=postprocess\npath="post.glsl"\n')
    plain = d.root / 'plain.glsl'
    plain.write_text("""void mainImage(out vec4 c, in vec2 p) {
    c = vec4(0,1,1,1);
    for (int i = 0; i < 4; ++i)
        if (iChannelResolution[i] != vec3(0) || iChannelTime[i] != 0.) c = vec4(1,0,0,1);
}
""")
    for label, args, rgb in [
        ('plain', [plain], (0, 255, 255)),
        ('channels', [*flags, '--render-scale', '0.5', shader], (193, 206, 109)),
        ('post', ['--resolution', '320x240', '--pipeline', pipeline], (109, 206, 193)),
        ('plain-again', [plain], (0, 255, 255)),
    ]:
        with d.app(label, '--no-audio', *args):
            for output in (TARGET, PEER):
                pixels(d, label + output, output, rgb)

    # A single post pass reuses the same texture as the next base draw's
    # target. Check consecutive frames, not repeated captures of one frame.
    probe = Path(__file__).with_name('fixtures') / 'unconfigured-channels.glsl'
    shader.write_bytes(probe.read_bytes())
    pipeline.write_text('[[passes]]\nkind=base\npath="channels.glsl"\n'
                        '[[passes]]\nkind=postprocess\npath="post.glsl"\n')
    with d.app('unconfigured', '--no-audio', '--frame-rate', '2', '--pipeline', pipeline):
        def sample():
            rgb = center(d, TARGET)
            if rgb == (0, 0, 255):  # The post shader swaps red and blue.
                raise Failure('unconfigured channel sampled a texture or exposed the framebuffer')
            return rgb

        for green in (64, 128, 191):
            until(f'unconfigured frame marker {green}', lambda: sample() == (0, green, 0))
            print('unconfigured post pixel', (0, green, 0), flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    parser.add_argument('--egl-vendor', type=Path)
    args = parser.parse_args()
    args.binary = args.binary.resolve(strict=True)
    args.isolate_app_path = False
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, interrupt)
    logs = Path(tempfile.mkdtemp(prefix='pt-channels-'))
    print(f'Logs and frames: {logs}', flush=True)
    with tempfile.TemporaryDirectory(prefix='pt-') as root, contextlib.ExitStack() as stack:
        desktop = Desktop(Path(root), logs, args)
        start_sway(desktop, stack)
        check(desktop)
    checkpoint()

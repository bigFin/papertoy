# SPDX-License-Identifier: GPL-3.0-only
"""A tiny graph whose RG quadrants identify the asset and B counts feedback."""
import json
import struct


def manifest():
    return dict(version=1, common="const float stepSize = 1./255.;",
                assets=[dict(id="tile", width=2, height=2, format="rgba8", offset=0, length=16)],
                buffers=[dict(id="A", source="""
void mainImage(out vec4 c, in vec2 p) {
    vec2 uv = p / iResolution.xy;
    vec2 tile = texture(iChannel1, uv).rg;
    float previous = texture(iChannel0, uv).b;
    float silence = texture(iChannel2, uv).r + iAudioActive;
    c = vec4(tile, previous + stepSize + silence, 1.);
}""", channels=[dict(slot=0, source="buffer:A"), dict(slot=1, source="asset:tile",
                    filter="nearest", vflip=True), dict(slot=2, source="audio")])],
                image=dict(source="""void mainImage(out vec4 c, in vec2 p) {
    c = texture(iChannel0, p / iResolution.xy);
}""", channels=[dict(slot=0, source="buffer:A")]))


def encode(doc, reverse=False):
    text = json.dumps(doc).encode()
    colors = [(255, 0), (0, 255), (0, 0), (255, 255)]
    if reverse:
        colors.reverse()
    return b'PTBND001' + struct.pack('>I', len(text)) + text + b''.join(
        bytes((r, g, 0, 255)) for r, g in colors)

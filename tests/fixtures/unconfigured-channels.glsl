// SPDX-License-Identifier: GPL-3.0-only
void mainImage(out vec4 color, in vec2 p) {
    vec2 uv = p / iResolution.xy;
    vec3 sampled = texture(iChannel0, uv).rgb + texture(iChannel1, uv).rgb
                 + texture(iChannel2, uv).rgb + texture(iChannel3, uv).rgb;
    // A freshly cleared framebuffer can itself be black. Detect its binding
    // even when sampling it happens to return black on this driver.
    ivec2 size = ivec2(iResolution.xy);
    bool feedback = textureSize(iChannel0, 0) == size || textureSize(iChannel1, 0) == size
                 || textureSize(iChannel2, 0) == size || textureSize(iChannel3, 0) == size;
    // Preview (frame zero) should be black. Green marks distinct live frames.
    color = feedback || sampled != vec3(0) ? vec4(1,0,0,1)
                                          : vec4(0, float(iFrame % 4) / 4., 0, 1);
}

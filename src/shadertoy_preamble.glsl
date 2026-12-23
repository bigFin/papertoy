// Adapted from https://github.com/ghostty-org/ghostty/blob/main/src/renderer/shaders/shadertoy_prefix.glsl (2024 Mitchell Hashimoto, MIT)
#version 330 core
layout(std140) uniform Globals {
    uniform vec3 iResolution;
    uniform float iTime, iTimeDelta, iFrameRate;
    uniform int iFrame;
    uniform float iChannelTime[4];
    uniform vec3 iChannelResolution[4];
    uniform vec4 iMouse, iDate;
    uniform float iSampleRate;
    uniform vec4 iAudioBands, iAudioState, iAudioVisualizer, iAudioVisualFx, iAudioVisualStyle;
};
uniform sampler2D iChannel0, iChannel1, iChannel2, iChannel3;
in vec4 gl_FragCoord;
layout(location = 0) out vec4 _fragColor;
// GLSL hides the built-in overload set after the first user overload. Capture the built-ins first, then forward their original signatures.
#define PT_TEX(f,g,r,s,p) r f(s t,p uv) { return g(t,uv); }
#define PT_BIAS(f,g,r,s,p) PT_TEX(f,g,r,s,p) r f(s t,p uv,float b) { return g(t,uv,b); }
#define PT_COLOR(f,g,s,p) PT_BIAS(f,g,vec4,sampler ## s,p) PT_BIAS(f,g,ivec4,isampler ## s,p) PT_BIAS(f,g,uvec4,usampler ## s,p)
#define PT_CORE(f,g) PT_COLOR(f,g,1D,float) PT_COLOR(f,g,2D,vec2) PT_COLOR(f,g,3D,vec3) PT_COLOR(f,g,Cube,vec3) PT_COLOR(f,g,1DArray,vec2) PT_COLOR(f,g,2DArray,vec3) PT_BIAS(f,g,float,sampler1DShadow,vec3) PT_BIAS(f,g,float,sampler2DShadow,vec3) PT_BIAS(f,g,float,samplerCubeShadow,vec4) PT_BIAS(f,g,float,sampler1DArrayShadow,vec3) PT_TEX(f,g,float,sampler2DArrayShadow,vec4) PT_TEX(f,g,vec4,sampler2DRect,vec2) PT_TEX(f,g,ivec4,isampler2DRect,vec2) PT_TEX(f,g,uvec4,usampler2DRect,vec2) PT_TEX(f,g,float,sampler2DRectShadow,vec3)
PT_CORE(papertoySample,texture)
PT_CORE(texture,papertoySample)
#undef PT_CORE
#undef PT_COLOR
#undef PT_BIAS
#undef PT_TEX
// Keep the equirectangular overloads on separate lines for the directional fallback.
vec2 papertoyDirToEquirect(vec3 dir) { vec3 d = normalize(dir); return vec2(atan(d.z, d.x) / 6.28318530718 + 0.5, asin(clamp(d.y, -1.0, 1.0)) / 3.14159265359 + 0.5);
}
vec4 texture(sampler2D s, vec3 dir) { return papertoySample(s, papertoyDirToEquirect(dir)); }
vec4 texture(sampler2D s, vec3 dir, float bias) { return papertoySample(s, papertoyDirToEquirect(dir), bias); }
#define texture2D texture
#define iAudioLevel iAudioBands.x
#define iAudioBass iAudioBands.y
#define iAudioMid iAudioBands.z
#define iAudioTreble iAudioBands.w
#define iAudioBeat iAudioState.x
#define iAudioActive iAudioState.y
#define iAudioBarAccent iAudioState.z
#define iAudioImpact iAudioVisualizer.x
#define iAudioEnergy iAudioVisualizer.y
#define iAudioDrive iAudioVisualizer.z
#define iAudioBrightness iAudioVisualizer.w
#define iAudioVisualPulse iAudioVisualFx.x
#define iAudioVisualWarp iAudioVisualFx.y
#define iAudioVisualGlow iAudioVisualFx.z
#define iAudioVisualEnergy iAudioVisualFx.w
#define mainImage papertoyUserMainImage

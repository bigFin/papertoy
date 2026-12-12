// Adapted from https://github.com/ghostty-org/ghostty/blob/main/src/renderer/shaders/shadertoy_prefix.glsl
// Copyright (c) 2024 Mitchell Hashimoto, License: MIT
#version 330 core

layout(std140) uniform Globals {
    uniform vec3    iResolution;
    uniform float   iTime;
    uniform float   iTimeDelta;
    uniform float   iFrameRate;
    uniform int     iFrame;
    uniform float   iChannelTime[4];
    uniform vec3    iChannelResolution[4];
    uniform vec4    iMouse;
    uniform vec4    iDate;
    uniform float   iSampleRate;
    uniform vec4    iAudioBands;
    uniform vec4    iAudioState;
    uniform vec4    iAudioVisualizer;
    uniform vec4    iAudioVisualFx;
    uniform vec4    iAudioVisualStyle;
};

// Texture units are assigned after linking (GLSL 330).
uniform sampler2D iChannel0;
uniform sampler2D iChannel1;
uniform sampler2D iChannel2;
uniform sampler2D iChannel3;

/* layout(location = 0) */ in vec4 gl_FragCoord;
layout(location = 0) out vec4 _fragColor;

#define texture2D texture
#define iAudioLevel iAudioBands.x
#define iAudioBass iAudioBands.y
#define iAudioMid iAudioBands.z
#define iAudioTreble iAudioBands.w
#define iAudioBeat iAudioState.x
#define iAudioActive iAudioState.y
#define iAudioImpact iAudioVisualizer.x
#define iAudioEnergy iAudioVisualizer.y
#define iAudioDrive iAudioVisualizer.z
#define iAudioBrightness iAudioVisualizer.w
#define iAudioVisualPulse iAudioVisualFx.x
#define iAudioVisualWarp iAudioVisualFx.y
#define iAudioVisualGlow iAudioVisualFx.z
#define iAudioVisualEnergy iAudioVisualFx.w

#define mainImage papertoyUserMainImage

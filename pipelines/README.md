# Pipeline Files

Paper Toy now supports a minimal pipeline file format through:

```console
papertoy --pipeline <file>
```

A pipeline file defines:

- optional shared GLSL and up to four feedback buffers
- one base shader
- zero to four ordered post-process passes
- audio capture settings
- unified time and visual modulation settings

## Common and feedback buffers

```toml
[pipeline]
common = "common.glsl"

[[buffers]]
id = "A"
path = "buffer_a.glsl"
channels = ["0=buffer:A", "1=noise-rgba-256"]

[[buffers]]
id = "B"
path = "buffer_b.glsl"
channels = ["0=buffer:A"]

[[passes]]
kind = base
path = "image.glsl"
channels = ["0=buffer:B"]
```

All paths resolve relative to the pipeline file. Common is optional; its
functions appear after the uniforms and before each buffer and Image source,
not in postprocess shaders. For Common and Image alone you can also run
`papertoy --common common.glsl image.glsl`. Managed playback requires a plain shader.

Use unique uppercase IDs `A`–`D` and define every referenced buffer. Order
in the file doesn't matter: Paper Toy draws A, B, C, D (skipping absent
buffers), then Image, then postprocessing. Each pass sees the same clock,
frame number and audio snapshot. Earlier buffers supply their current output;
self and later buffers supply the previous frame. `iChannelTime` follows the
sampled frame (zero for empty history). Buffer channels use the render size,
`wrap=clamp`, `filter=linear` and `vflip=false` by default. Wrap and filter
are configurable, including mipmaps. Live buffers reject `vflip=true`.

History starts transparent black and resets with `iFrame` on render-size
changes only. Feedback uses signed RGBA16F where available; a warning signals
an RGBA8 fallback that clamps values to 0–1. The 512 MiB budget per output
reserves both textures per buffer at full precision, including requested
mipmaps. Lower `--render-scale` if the graph is too large. Opacity and visual
effects apply to Image, not feedback; brightness applies to the final draw.

## Base shader channels

Put `channels` on the base pass or a buffer, never postprocess, instead of passing `--channel` with
`--pipeline`. Use up to four unique slots, one quoted spec per slot:

```toml
[[passes]]
kind = base
path = "shader.glsl"
channels = [
  "0=textures/albedo.png,filter=mipmap,wrap=repeat,vflip=true",
  "1=noise-gray-256",
  "2=audio",
  "3=noise-rgba-64,filter=nearest,wrap=clamp,vflip=true",
]
```

Local PNG paths resolve from the directory containing the pipeline file,
just like shader paths. Slot 0 above reads `textures/albedo.png` beside the
pipeline and places its top row at `uv.y = 1`. The default `vflip=false`
places that row at `uv.y = 0`. Files must be regular files up to 32 MiB,
at most 4096 pixels per axis and 64 MiB decoded (128 MiB across slots). The
[same sampler options and defaults](../README.md#shadertoy-texture-channels)
apply as on the command line. The array can also fit on one line.

The example leaves `iChannel2` at zero. To record playback for the 512×2
spectrum and waveform, add this table to the pipeline:

```toml
[audio]
enabled = true
```

When an audio channel is present, neither modulation nor the overlay grants
capture permission. `--no-audio` overrides the table and opens no stream.

## Environment

Tracked example pipelines use `PAPERTOY_DEFAULT_SHADER` so machine-local shader
paths do not need to be committed.

Example:

```console
export PAPERTOY_DEFAULT_SHADER=/storage/SyncBox/shaders/stochastic-asym-quads-everforest-dark-medium.glsl
papertoy --pipeline pipelines/desktop-audio.example.toml
```

## Schema

```toml
[[passes]]
kind = base
path = "${PAPERTOY_DEFAULT_SHADER}"

[[passes]]
kind = postprocess
effect = pulse_zoom
strength = 0.95

[[passes]]
kind = postprocess
effect = glow_grade
strength = 0.85

[[passes]]
kind = postprocess
effect = heat_shift
strength = 0.55

[[passes]]
kind = postprocess
path = "audio-soft-vignette.post.glsl"
strength = 0.85

[audio]
enabled = true
capture = sink
target = "auto"

[modulation]
time_reactive = true
time_strength = 2.0
visual_reactive = false
visual_strength = 1.0
visual_style = blend
```

Notes:

- `path` may be absolute, relative to the pipeline file, or `${ENV_VAR}`.
- `capture` is `sink` (playback only, the default), `source` (input such as a
  microphone), or `both` (mix default playback and input). With `both`, omit
  `target` or use `"auto"`; `--audio-target` cannot pin two devices either.
  Managed rendering uses a plain shader rather than a pipeline. It requires
  `--audio-reactive` with `--audio-capture sink|source|both`, defaults to
  playback only, and honors `--no-audio` regardless of mode.
- `target = "auto"` means use automatic device selection.
- `visual_style` is one of `blend`, `pulse`, `drift`, `strobe`, `heat`.
- enum-style values such as `kind`, `effect`, `capture`, and `visual_style`
  may be written as bare identifiers or quoted strings.
- this version requires exactly one `kind = base` pass
- this version allows up to four ordered `kind = postprocess` passes
- each postprocess pass defines either `effect` for a built-in pass or `path`
  for a custom GLSL fragment shader, but not both
- built-in postprocess effects are `pulse_zoom`, `glow_grade`, `heat_shift`,
  `impact_flash`, and `shock_ring`
- `time_strength`, `visual_strength`, and postprocess `strength` must be
  non-negative finite numbers
- tracked presets keep `visual_reactive = false` so the base shader is not
  pre-graded before postprocess passes run

Compatibility:

- `[pipeline] base = "..."` still works as legacy sugar for a single base pass

## Built-In Effects

Run `papertoy --list-effects` to print the built-in effect list and strength
guidance from the CLI.

| Effect | Feel | Main audio drivers | Good use |
| --- | --- | --- | --- |
| `pulse_zoom` | zoom, contrast, subtle swirl | impact, energy, brightness | first pass after the base shader |
| `glow_grade` | glow, saturation, contrast lift | energy, brightness | grading and bloom-like polish |
| `heat_shift` | warm chromatic shimmer | bass, impact, energy | color movement and heat haze |
| `impact_flash` | flash, ring, vignette | beat, impact, brightness | beat accents near the end of a chain |
| `shock_ring` | radial ripple and color separation | beat, impact, drive, brightness | deliberately trippy accent chains |

`strength` scales the audio-reactive inputs for that pass. Effects are ordered:
each postprocess pass samples the output of the previous pass. The CLI strength
values are tuning hints, not hard validation limits.

## Custom Postprocess Shaders

Custom postprocess shader files are full GLSL 330 core fragment shaders. They
sample the previous pass from `uInputTexture` using normalized coordinates and
write `fragColor`. The input uses premultiplied alpha, so preserve the sampled
alpha and keep RGB premultiplied in the output. For operations on straight
color, divide RGB by nonzero alpha before grading, and multiply by alpha again
when writing the result.

Available inputs:

- `in vec2 vUv`
- `uniform sampler2D uInputTexture`
- `uniform vec2 uResolution`
- `uniform vec4 uAudioBands`
- `uniform vec4 uAudioState`
- `uniform vec4 uAudioVisualizer`
- `uniform float uTime`
- `uniform float uStrength`

Example:

```glsl
#version 330 core

in vec2 vUv;
out vec4 fragColor;

uniform sampler2D uInputTexture;
uniform vec4 uAudioVisualizer;
uniform float uStrength;

void main() {
    vec4 src = texture(uInputTexture, vUv);
    src.rgb = min(src.rgb + vec3(0.08, 0.04, 0.02) * uAudioVisualizer.x * uStrength * src.a, vec3(src.a));
    fragColor = src;
}
```

## CLI Interaction

In this version, `--pipeline` owns audio and modulation settings. These flags
cannot be combined with `--pipeline`:

- `--audio-reactive`
- `--audio-target`
- `--audio-capture`
- `--audio-time-reactive`
- `--audio-time-strength`
- `--audio-visual-reactive`
- `--audio-visual-strength`
- `--audio-visual-style`

The remaining top-level runtime controls still come from the CLI:

- `--output`
- `--frame-rate`
- `--resolution`
- `--audio-debug`
- `--audio-overlay`

## Examples

See [PRESETS.md](PRESETS.md) for a compact preset catalog with intensity,
visual feel, and quick commands. See [TUNING.md](TUNING.md) for per-preset
tuning notes.

- [desktop-audio.example.toml](desktop-audio.example.toml)
- [desktop-audio-post.example.toml](desktop-audio-post.example.toml) uses a
  four-pass built-in effect chain
- [desktop-audio-soft.example.toml](desktop-audio-soft.example.toml) uses a
  gentler three-pass chain for daily desktop use
- [desktop-audio-shock.example.toml](desktop-audio-shock.example.toml)
  showcases the more intense `shock_ring` effect
- [desktop-audio-custom-post.example.toml](desktop-audio-custom-post.example.toml)
  combines a built-in effect with a custom GLSL postprocess pass
- [desktop-audio-liquid.example.toml](desktop-audio-liquid.example.toml)
  adds a custom orbital liquid-warp pass for smoother music-reactive motion
- [desktop-audio-prism-rift.example.toml](desktop-audio-prism-rift.example.toml)
  adds a custom folded prism pass for more aggressive chromatic movement
- [desktop-audio-feedback-tunnel.example.toml](desktop-audio-feedback-tunnel.example.toml)
  adds a recursive-looking multi-sample zoom tunnel
- [desktop-audio-deep-space.example.toml](desktop-audio-deep-space.example.toml)
  composes the tunnel and liquid custom passes for a spacious preset
- [desktop-static.example.toml](desktop-static.example.toml)

## Current Limits

Postprocess chaining is linear: each postprocess pass samples the previous pass
output, and the final postprocess pass renders to the wallpaper surface.
Only Shadertoy buffers support feedback. Postprocess outputs cannot be
referenced as channels, and pass order cannot be customized beyond A–D,
Image and the ordered postprocess chain.

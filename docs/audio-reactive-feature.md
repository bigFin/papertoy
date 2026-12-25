# Audio-Reactive Feature

## Status

Paper Toy now supports audio-reactive shader inputs and optional audio-driven
time modulation. Pipeline files can also use built-in or custom GLSL
postprocess effects that consume the same audio signals.

Current implementation goals:

- capture live audio from PipeWire
- expose generic audio uniforms to shaders
- support both sink-monitor capture and microphone/source capture
- provide an opt-in compatibility mode for unmodified `iTime`-driven shaders
- compose built-in and custom audio-reactive postprocess effects in pipeline
  files

This is intentionally still a feature branch feature. The current behavior is
useful and fun, but not yet the final shape of a polished visualizer system.

## Shadertoy audio textures

`papertoy --audio-reactive --channel 0=audio shader.glsl` feeds `iChannel0`
from the existing recorder. Slots 0–3 share the same capture and FFT.
For pipelines use `channels = ["0=audio"]` on the base pass and
`enabled = true` under `[audio]`. With an audio channel configured, only
that table or `--audio-reactive` authorizes capture in standalone rendering.
Managed shaders and bundles require `--audio-reactive` for capture.
`--no-audio` always prevents it.

Read the red component of this 512×2 texture:

```glsl
float spectrum = texture(iChannel0, vec2(x, 0.25)).r;
float waveform = texture(iChannel0, vec2(x, 0.75)).r * 2.0 - 1.0;
```

The reader mixes stereo to 48 kHz mono. Every 512 frames it applies a
1024-point Hann window and FFT. Row 0 contains bins 0–511 at 46.875 Hz
spacing. The analyzer measures DC separately and excludes Nyquist before
windowing so neither spreads into adjacent bins. One-sided amplitudes
account for window gain and map linearly in
decibels from −100 to −30 dB (the WebAudio `AnalyserNode` default range),
clamped to bytes 0–255. Row 1 contains the most recent 512 samples, oldest
first, mapped from −1…1 to 0…255. Linear filtering and clamp are the defaults.
`vflip=true` swaps the rows for that slot. Normal and flipped slots can coexist;
each output allocates one texture per requested orientation.

`iSampleRate` is 48000. Live silence has zero spectrum and a waveform near
byte 128. Disabled or disconnected capture, or about 500 ms without frames,
clears **both** rows and resets `iChannelTime` to zero. While live, the slot's
time counts captured frames divided by 48000. A slot isn't needed for musical
uniforms: they use the same FFT with a separate capture timeline for the texture.

## Current CLI

### Enable Audio Inputs

```console
papertoy --audio-reactive SHADER_FILE
```

This captures audio and exposes shader uniforms:

- `iAudioLevel`
- `iAudioBass`
- `iAudioMid`
- `iAudioTreble`
- `iAudioBeat`
- `iAudioActive`
- `iAudioImpact`
- `iAudioEnergy`
- `iAudioDrive`
- `iAudioBrightness`

Bass, mid and treble come from distinct FFT bands. Positive spectral changes,
weighted toward kick frequencies, drive beat and impact. Automatic gain adjusts
to the mix over time; silent frames bypass it and publish exact zeroes.

### Capture Mode

```console
papertoy --audio-reactive --audio-capture sink SHADER_FILE
papertoy --audio-reactive --audio-capture source SHADER_FILE
papertoy --audio-reactive --audio-capture both --channel 0=audio SHADER_FILE
```

Capture modes:

- `sink`: capture the output of the selected/default playback device
- `source`: capture the selected/default source, such as a microphone
- `both`: mix the default playback monitor and default input. Omit
  `--audio-target`: a single pin cannot select both devices.

The default is `sink`.

### Explicit Target

```console
papertoy --audio-reactive --audio-target <node-name-or-serial> SHADER_FILE
```

This overrides automatic device selection.

### Audio-Modulated Time

```console
papertoy --audio-reactive --audio-time-reactive SHADER_FILE
papertoy --audio-reactive --audio-time-reactive --audio-time-strength 2.5 SHADER_FILE
```

This mode is intended as a compatibility layer for shaders that only use
`iTime`. It is fun and useful, but it should not be treated as the final
general-purpose visualizer mapping.

### Response strengths

For shaders and bundles, standalone and managed rendering use the same controls:

| Enable | Strength | Default | Range |
| --- | --- | --- | --- |
| `--audio-time-reactive` | `--audio-time-strength` | `1.35` | finite, 0 to 10 inclusive |
| `--audio-visual-reactive` | `--audio-visual-strength` | `1.0` | finite, 0 to 10 inclusive |
| `--audio-recipe <id>` | `--audio-recipe-strength` | by recipe | finite, 0 to 1 inclusive |

All three strengths reject a leading minus sign, including `-0`.
`--audio-reactive` alone supplies shader uniforms without changing time,
coordinates, colors or adding a pass. Strengths tune only the selected
responses. Soft Glow scales the energy and brightness used by a separate
postprocess pass, not the original shader's audio uniforms.

```console
papertoy --audio-reactive --audio-recipe soft-glow --audio-recipe-strength 0.45 SHADER_FILE
```

In managed mode only `--audio-reactive` authorizes capture. Add it when
selecting `--audio-capture` or enabling visual or time modulation.
It monitors playback only unless you explicitly select `source` or `both`.
It rejects target pins, overlays and debug output. To select `blend`, `pulse`,
`drift`, `strobe`, `heat`, `aurora`, `liquid`, `prism`, or `vortex` with `--audio-visual-style`, enable
`--audio-visual-reactive` and omit `--no-audio`.
`aurora` adds slow, lit curtains; `liquid` adds ripples and moving highlights;
`prism` shimmers through small crystalline facets; `vortex` gently swirls and
brightens the center. These styles take their highlights from the shader's colors.
Without an audio channel, standalone time and visual switches can
start capture on their own. `--no-audio` prevents capture even with modulation enabled.
The sixteen recipes are `soft-glow`, `pulse-zoom`, `heat-shift`, `impact-flash`,
`shock-ring`, `prism-bloom`, `bass-ripple`, `kaleido-pulse`, `film-grain`, `radial-blur`,
`vignette-pulse`, `scanline-sync`, `chroma-split`, `zoom-twist`, `velvet-pulse`, and `horizon-sway`.
They require `--audio-reactive` without `--no-audio` (or `--beat-clock`).
For pipelines, set strengths in the pipeline file.

### Pipeline Postprocess Effects

Pipeline files can enable audio capture and then chain built-in or custom
postprocess effects:

```console
papertoy --pipeline pipelines/desktop-audio-post.example.toml
```

Those effects use the same analyzer vocabulary as shaders. The current built-in
set is:

- `pulse_zoom`: impact-driven zoom, contrast, and subtle swirl
- `glow_grade`: energy and brightness driven glow, saturation, and contrast
- `heat_shift`: bass and impact driven warm color shift with chromatic motion
- `impact_flash`: beat and impact driven flash, ring, and vignette
- `shock_ring`: animated radial ripple and color separation for more chaotic
  moments
- `prism_bloom`: soft bloom with a treble-driven prism shimmer at edges
- `bass_ripple`: bass-driven liquid waves with concentric crests on kicks
- `kaleido_pulse`: mirrored radial folds that blend in on musical peaks
- `film_grain`: monochrome grain and palette-aware edge lift driven by energy and treble
- `radial_blur`: outward zoom trails and a palette-aware glow on kicks
- `vignette_pulse`: breathing dark and luminous edge vignette synced to the beat
- `scanline_sync`: subtle CRT phosphor scanline shimmer synced to beat and energy
- `chroma_split`: radial and horizontal RGB micro-dispersion on kick impacts (zero shift at rest)
- `zoom_twist`: gentle micro-rotation and zoom sway on beat impacts with smooth edge clamping
- `velvet_pulse`: deep sub-bass breathing radial vignette with highlight-safe palette bloom
- `horizon_sway`: gentle beat-locked horizon parallax micro-drift with subtle edge refraction halo

Custom postprocess passes use `kind = postprocess` with `path = "file.glsl"`.
They receive the previous pass as `uInputTexture`, normalized `vUv`
coordinates, `uStrength`, and the same audio vectors as built-in effects.

### Live Overlay

```console
papertoy --audio-overlay SHADER_FILE
papertoy --pipeline pipelines/desktop-audio-post.example.toml --audio-overlay
```

This draws a translucent pill in the bottom-left corner. The four bars show
Bass, Mid, Treble, and Energy from left to right. The dot at the right pulses
on kicks. When `--beat-clock` is locked, the pill smoothly expands to show a
pulsing sync dot and `LOCK <BPM>` readout, fading out when unlocked or stale.
The HUD is opt-in and not available in managed mode or offline
exports. The overlay can enable capture only without an audio channel and
without `--no-audio`.

## Current Behavior

### Device Selection

When no explicit `--audio-target` is provided:

- `--audio-capture sink` resolves `@DEFAULT_AUDIO_SINK@`
- `--audio-capture source` resolves `@DEFAULT_AUDIO_SOURCE@`
- `--audio-capture both` resolves both independently. Each recorder is
  downmixed to mono at 48 kHz. Both the uniforms and FFT/PCM texture use
  `clamp(playback + input, -1, 1)`, so a silent side doesn't halve the
  other side's level. If one device disappears, the other continues while
  Papertoy retries. If neither supplies frames for 500 ms, both outputs clear.

The selected target is printed to the terminal when the backend starts or
rebinds.

The implementation also periodically re-resolves the default device so it can
recover from backend death or default-device changes.

### Analyzer Outputs

There are two layers of outputs:

Raw-ish inputs:

- level
- bass
- mid
- treble
- beat

Derived visualizer signals:

- impact
- energy
- drive
- brightness

The derived signals are meant to be closer to what visuals actually need than
raw audio band values.

## Practical Notes

- Audio-reactive uniforms are the main feature.
- Audio-time-reactive mode is a secondary compatibility mode.
- Pipeline postprocess effects are the preferred path for reusable generic
  visual reactions, whether built-in or custom GLSL.
- `--audio-overlay` is useful while tuning analyzers, presets, and effects.
- Sink-monitor capture is the intended default for music-reactive visuals.
- Source mode is still valuable as a live-performance or mic-reactive mode.

## Known Limitations

- Generic time warping is fun but not a canonical visualizer mapping.
- Unmodified shaders will only react as much as time modulation allows.
- The strongest results will likely come from shaders explicitly using the new
  audio uniforms or from pipeline effects composed around the shader output.
- Output removal stops rendering on that output. Creating wallpaper surfaces for
  newly connected outputs still requires restarting Papertoy.
- Runtime behavior has been tested through manual iteration, but this branch
  still needs broader real-world tuning.

## Recommended Next Steps

### High Priority

- Tune smoothing, decay, and weighting for the derived visualizer signals.

### Likely Direction

- Treat `impact`, `energy`, `drive`, and `brightness` as the primary generic
  visualizer vocabulary.
- Use those signals for visible parameters such as zoom, displacement, glow,
  contrast, palette intensity, or camera motion.
- Keep time warping as an optional special mode rather than the main mapping.
- Keep built-in effects composable and parameter-light until real preset
  requirements justify richer per-effect parameters.

### Explicitly Out Of Scope For This Branch Direction

- Adding a library of bundled example shaders to `src`
- Treating one shader-specific mapping as the universal solution
- Overfitting the analyzer to a single track or single visual style

## Suggested Review Units

This feature is currently split into small commits that can be reviewed or
rebased independently:

- audio-reactive shader uniforms and PipeWire capture
- derived visualizer signals
- sink-monitor capture fix
- explicit capture mode selection
- pipeline files and built-in/custom postprocess effects
- shared postprocess execution and linear postprocess chaining
- custom GLSL postprocess presets for softer, liquid, prism-style, and
  feedback-tunnel audio reactions
- composition presets that combine existing built-in and custom passes

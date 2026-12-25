# PaperToy

Run Shadertoy-compatible GLSL shaders as animated wallpapers on Wayland or X11.
Choose a render size and frame rate per display, or let the renderer follow
all connected outputs. Wayland requires layer-shell. X11 requires RandR 1.3,
XShape 1.1 and an EGL driver with X11 desktop OpenGL support.

On Linux, try the bundled **Tidelines** shader with the `.#audio` package.
It includes the PipeWire tools for reacting to music on your default output:

```sh
nix run github:bigFin/papertoy#audio -- --demo
```

For a GUI, use [RunePaper](https://github.com/bigFin/runepaper). The
[legacy/desktop branch](https://github.com/bigFin/papertoy/tree/legacy/desktop)
is preserved for recovery of the old GUI.

This fork builds on [sin-ack/papertoy](https://github.com/sin-ack/papertoy),
the original Wayland shader wallpaper renderer. The fork adds PipeWire audio
inputs, post-processing pipelines, shader validation and previews, managed
shader changes, and [screensaver handoff](docs/screensaver-integration.md).

## Showcase

https://github.com/user-attachments/assets/8d6ae569-8fed-4ae5-aa11-4a3db6d13167

Shader: Balatro main menu background shader *(not publicly available)*

![Papertoy running the "Seascape" shader](https://github.com/user-attachments/assets/010e225e-0952-4511-a1cf-715389ebf907)

Shader: *Seascape* by TDM - https://www.shadertoy.com/view/Ms2SD1

![Papertoy running the "Auroras" shader](https://github.com/user-attachments/assets/6db0bcd8-7d63-4720-9596-8b14114c158b)

Shader: *Auroras* by Nimitz - https://www.shadertoy.com/view/XtGGRt

## Dependencies

- Debian and variants: `libwayland-client0 libwayland-egl1 libegl1 libglvnd0 libffi8 libpng16-16` (or `libpng16-16t64`), `libx11-6 libxrandr2 libxext6`
- Gentoo: `dev-util/wayland media-libs/glvnd dev-libs/libffi media-libs/libpng x11-libs/libX11 x11-libs/libXrandr x11-libs/libXext`

## Install

From this checkout, choose one Nix package. Both install the `papertoy` CLI:

- `nix profile add .#default` installs the renderer. It uses audio tools from your `PATH`.
- `nix profile add .#audio` also supplies `wpctl`, `pw-dump`, and `pw-record` on Linux.

Without Nix, [build this fork from source](#build) and copy `zig-out/bin/papertoy`
to a directory on your `PATH`, such as `~/.local/bin`.

## Usage

Use `papertoy --brightness 50 shader.glsl` to halve the wallpaper's final RGB values, including post-processing. The default is `100`; `0` makes the wallpaper black without changing its alpha. This does not adjust monitor brightness.

Try **Tidelines**, the audio-reactive wallpaper bundled in the binary:

```sh
papertoy --demo
```

Play music on your default PipeWire output: bass widens the waves and the
teal contours turn amber as the music grows louder. In silence, the tide
keeps moving. The demo monitors playback, not your microphone. It uses your
running PipeWire session and needs `wpctl` and `pw-record`. On Linux, the opt-in
Nix package `.#audio` supplies both if they are missing from your `PATH`.
Press Ctrl+C to stop.

To use your own Shadertoy shader instead:
```console
$ papertoy /path/to/shader.glsl
```

PaperToy defaults to `--backend auto`: it uses Wayland when `WAYLAND_DISPLAY`
or `WAYLAND_SOCKET` is set and nonempty, otherwise X11 when `DISPLAY` is set.
If Wayland cannot connect, PaperToy reports the error instead of falling back.

- **Wayland** uses layer-shell to place wallpaper and `wp_viewporter` to scale a
  render buffer to the output. Its screensaver can [pause managed backgrounds on
  the covered outputs](docs/screensaver-integration.md).
- **X11** uses a framebuffer (FBO) to scale in the renderer and takes its default
  frame rate from RandR. Use `--backend x11` to select it explicitly and
  `xrandr --query` to find connector names. Wallpaper windows let clicks pass
  through. Transparency depends on the X11 compositor and window visual.
  `--window-id 0x123456` renders into an existing window without changing its
  placement or ownership. `--screensaver --dismiss-on-input` opens a silent
  fullscreen overlay that dismisses on input after a 500 ms grace period. It
  does not pause managed backgrounds and is not a screen locker.

> [!IMPORTANT]
> Use `--channel` for [local PNG, noise and audio textures](#shadertoy-texture-channels).
> Use a [pipeline](pipelines/README.md#common-and-feedback-buffers) for Common and Buffer A–D feedback.

### Check a shader without changing the wallpaper

```sh
papertoy --validate-glsl < shader.glsl
```

Validation uses surfaceless EGL. Set `LIBGL_ALWAYS_SOFTWARE=1` to use Mesa's
software renderer. The renderer also accepts
`--preview-glsl`, `--preview-live-glsl`, `--preview-live-gpu-glsl` and
`--export-still-glsl WIDTH HEIGHT` for clients that consume binary frames.
For managed plain GLSL playback, see the [PT v1 pipe protocol](tests/managed-apply.py).

### Self-contained wallpapers

`papertoy --bundle scene.ptbundle` loads Image, Common, feedback buffers
and embedded RGBA8 textures without external asset paths. An audio channel
does not start capture: opt in with `--audio-reactive`; `--no-audio` wins.

```sh
papertoy --validate-glsl --bundle < scene.ptbundle
papertoy --preview-still --bundle < scene.ptbundle > preview.rgba
papertoy --preview-live --bundle < scene.ptbundle
papertoy --export-still 1920 1080 --bundle < scene.ptbundle > still.rgba
```

With `PAPERTOY_MANAGED=1`, `--bundle FILE` or `--managed-bundle FILE`
selects PT v2 for transactional whole-graph swaps across outputs. See the
[bundle format, preview framing and PT v2 protocol](docs/bundle-format.md).

### Options

- `--feed-dir <path>`: On Wayland, publish a 640×360 Sitka wallpaper feed per output at `<path>/<output>/feed.shm`. Use a dedicated directory such as `"$XDG_RUNTIME_DIR/sitka-feed"`; PaperToy creates it with owner-only permissions. If a feed fails, the wallpaper keeps rendering.
- `--output <config>`: Configure individual outputs. Can be specified multiple times.

  **Format:** `id=<name>[,resolution=<WxH>|render-scale=<factor>][,frame-rate=<fps>][,layer=<layer>]`

  For compatibility with older versions, `--output <name>` is also accepted as shorthand for `--output "id=<name>"`.

  **Parameters:**
  - `id`: The name of the output (e.g., `DP-1`, `HDMI-A-1`). Use `xrandr --query` on X11 or your Wayland compositor's output command (for example, `swaymsg -t get_outputs`).
  - `resolution`: Set the shader's render size in pixels (e.g., `1920x1080`). The result is scaled to fill the output. Wayland requires `wp_viewporter`; X11 scales in the renderer.
  - `render-scale`: Render at a fraction of this output's native pixel dimensions, e.g. `--output "id=DP-1,render-scale=0.75,frame-rate=30"`.
  - `frame-rate`: Limit the frame rate (e.g., `30`, `60`). Defaults to compositor frame callbacks on Wayland or the RandR mode's refresh rate on X11 (60 FPS if unknown).
  - `layer`: Wayland only. Set the layer-shell level: `background`, `bottom`, `top`, or `overlay`. Defaults to `background`.

- `--opacity <f>`: Multiply the final shader alpha by a finite value from `0.0` (fully transparent) to `1.0` (opaque). Defaults to `1.0`.

- `--frame-rate <fps>`: Set the default frame rate for selected outputs. Per-output `frame-rate` values override this.
- `--resolution <WxH>`: Set the default render size in pixels for selected outputs.
- `--render-scale <factor>`: Multiply each native pixel dimension by `0.25` to `1.0` (default `1.0`). Below `1.0`, dimensions round down to even pixels (minimum 2, except a 1-pixel axis stays 1). Wayland uses `wp_viewporter` to fill the output; X11 blits from the scaled framebuffer into the full window. `iResolution` reports the render size. Choose either resolution or render scale globally and at most one per output. Either per-output setting replaces the global size setting.
  Before rounding down, Papertoy advances the product to the next larger IEEE 754 `f64` value. This keeps `1440 × 0.7` at 1008 pixels and `1600 × 0.58` at 928, but also rounds `1920 × 0.49999999999999994` to 960 rather than 958.
- `--list-effects`: Print the built-in postprocess effects available to pipeline files and exit.
- `--list-recipes`: Print all beat recipes as sorted `id<TAB>name<TAB>description` lines (from `0` for `shader-only` through `16`) and exit without initializing Wayland, X11, EGL, or PipeWire.
- `--list-styles`: Print all visual styles as sorted `id<TAB>name<TAB>description` lines (`0` through `8`) and exit without initializing Wayland, X11, EGL, or PipeWire.
- `--audio-reactive`: Enable PipeWire audio uniforms. `--audio-capture sink` (also `desktop`) monitors playback only (the default); `source` selects an input such as a microphone; `both` mixes default playback and input. `--audio-target` can pin only one device, so it cannot be used with `both`.
- `--audio-app <name>`: With `--audio-reactive`, listen only to a named app's playback stream. This also works in managed mode with `--audio-capture desktop`. This is a CLI option for shaders, demos and bundles, not a pipeline config key. It cannot be combined with input or mixed capture, `--audio-target`, screensaver or offline rendering.
- `--beat-clock [PORT]`: Sync shader beats to a local transport without opening audio capture. Add `--audio-reactive` for live bands and FFT alongside the transport pulses.
- `--audio-time-reactive` modulates `iTime`. `--audio-time-strength <f>` defaults to `1.35`.
- `--audio-visual-reactive` adds coordinate and color modulation. `--audio-visual-strength <f>` defaults to `1.0`. Both time and visual strengths accept finite values from `0` through `10` inclusive.
- `--audio-reactive --audio-recipe <id>` adds a beat filter to a shader or bundle. Choose from 16 theme-harmonious recipes: `soft-glow`, `pulse-zoom`, `heat-shift`, `impact-flash`, `shock-ring`, `prism-bloom`, `bass-ripple`, `kaleido-pulse`, `film-grain`, `radial-blur`, `vignette-pulse`, `scanline-sync`, `chroma-split`, `zoom-twist`, `velvet-pulse`, or `horizon-sway`. `--audio-recipe-strength <f>` accepts `0` through `1` inclusive and defaults to the selected effect's value (strength `0` performs an exact direct bypass).

- `--audio-visual-style <style>` selects `blend` (default), `pulse`, `drift`, `strobe`, `heat`, `aurora`, `liquid`, `prism`, or `vortex`. It requires `--audio-visual-reactive`; with `--no-audio`, it also requires `--beat-clock`.
- `--no-audio`: Disable capture, including for the demo and pipelines.
- `--audio-overlay`: Show Bass, Mid, Treble, Energy, and a kick indicator in a translucent bottom-left HUD. When `--beat-clock` is locked, the pill smoothly expands to display a pulsing sync dot and `LOCK <BPM>` badge, fading out when unlocked or stale. Standalone rendering only.

Strengths reject a minus sign, even on zero, and never turn on capture or effects by themselves. Managed rendering
supports these same strengths. Managed `--audio-reactive` monitors only playback
unless you explicitly add `--audio-capture source` or `--audio-capture both`.
Managed mode requires `--audio-reactive` for capture, including with visual modulation, and never
accepts `--audio-target`. `--no-audio` always prevents capture.

For example, `papertoy --audio-reactive --audio-app 'Firefox' shader.glsl`
loads `libpipewire-0.3.so.0` only when requested. If it is not on the system
library path, PaperToy looks beside the PipeWire installation that supplies
`pw-record` on `PATH`. The name must be 1 to 128 bytes without ASCII
control characters. Matching ignores case and prefers exact matches
over substrings, checking the application name, process binary and node name
in that order. Ties go to the lowest PipeWire object serial. If the app is
absent or closes, capture goes silent and waits for it to return. It never
switches to a microphone or the desktop mix. Discovery and capture share one
connection, so a server restart cannot retarget the old stream serial.
Per-app capture stays silent and logs one warning if `PIPEWIRE_NODE` or
`PIPEWIRE_AUTOCONNECT` is set (even to an empty value), or if `PIPEWIRE_PROPS`
is non-empty. PipeWire can use those variables to override stream routing.
Unset them before launching with `--audio-app`.

Without `--output`, Papertoy follows all outputs: a newly connected monitor
gets the global resolution and frame-rate defaults. With `--output`, only the
named outputs get a wallpaper. Each must be present at startup; if you unplug
one, Papertoy waits for the same name and restores its resolution, frame rate,
and layer without restarting. Other monitors keep rendering, and the process
stays running even when none of its selected outputs are connected.

Audio-reactive shader uniforms and pipeline files are documented separately:

- [Audio-reactive feature notes](docs/audio-reactive-feature.md)
- [Pipeline files](pipelines/README.md)
- [Pipeline presets](pipelines/PRESETS.md)

### Sync to Artery or Ableton Live (`paper-beat-clock/1`)

```sh
papertoy --beat-clock --demo                           # Clock only; no PipeWire
papertoy --beat-clock 41921 --audio-reactive shader.glsl # Clock + live audio
python3 tools/ableton-beat-bridge.py --demo-bpm 124      # Test sender (port 41920)
```

Papertoy binds IPv4 loopback only (`127.0.0.1`, default UDP port `41920`).
Use `--beat-clock PORT` or `--beat-clock=PORT` to select a decimal port from
`1024` to `65535`. `--no-audio` still disables all capture without disabling the
clock. The clock cannot be used with `--render-frames`. One transport sender per
port is recommended; any local process can send to the port.
With `--pipeline`, adding `--audio-reactive` leaves the pipeline's existing
capture policy in control; it does not enable a disabled source.

- **Artery (Blood audio suite):** Send Artery's transport BPM, continuous beat
  position, beats per bar, and play state as UDP datagrams to the same loopback
  port. Send periodic updates (e.g. 10 Hz), plus immediate updates on stop,
  resume, tempo changes, and seeks. Use `artery` as the optional source name.
- **Ableton Live:** Enable the `Ableton_MCP` control surface from `ableton-mcp`
  in Live's MIDI settings. Run `python3 tools/ableton-beat-bridge.py` on the same
  machine. It polls the control surface's read-only `read_set` endpoint on
  `127.0.0.1:3360`; use `--mcp-port` (or `ABLETON_MCP_PORT`) if needed, and
  `--port` to match Papertoy's UDP port. Live's control-surface update rate and
  the display refresh still apply; no audio onset detector is involved.

Send one single-line UTF-8 message per datagram, with no newline, up to 256 bytes:

```text
PAPERBEAT/1 124.000 64.000 4.000 1 18492038412000 artery
```

Fields: `bpm beat_pos quantum playing source_ts_ns [source_name]`. BPM must be
finite and in `20..300`; the continuous beat position must be finite and
nonnegative; `quantum` is the finite number of beats per bar (`1..16`). Use `1`
for playback or `0` for stopped, then an unsigned 64-bit source timestamp in
nanoseconds. The source name is an optional single token. The timestamp is
metadata: Papertoy maps kernel receive timestamps onto its own monotonic
clock and discards expired packets left in the receive queue. The equivalent JSON
has the same bounds, a boolean `playing`, and an optional `source` string:

```json
{"v":1,"bpm":124.0,"beat":64.0,"quantum":4.0,"playing":true,"ts_ns":18492038412000,"source":"artery"}
```

The receiver advances phase between updates, slews small timing errors, and
snaps to seeks larger than half a beat. Set beat zero on a downbeat; bars repeat
at multiples of `quantum`. Shaders get `iAudioBeat`, `iAudioImpact`,
`iAudioBarAccent`, `iAudioDrive`, `iAudioEnergy`, and `iAudioActive`. Clock-only
mode leaves spectral bands and FFT silent. Hybrid mode keeps the live spectral
data and uses the clock for beat/impact and an added downbeat pulse. After two
seconds without a valid packet, clock values fade over 250 ms to silence or,
in hybrid mode, back to live audio. A stopped transport silences the clock
pulses immediately.

In managed mode, a companion can opt into pull-based beat-clock status
telemetry by setting `PAPERTOY_MANAGED_BEAT_CLOCK=1`. PaperToy then sends a
capability READY header (`0x8a`) with a 4-byte little-endian capability bitmask
(bit 0 for params, bit 1 for desktop meter, bit 2 for beat-clock status) while
keeping older clients without that opt-in on the original empty-body READY
handshake (`0x80`, `0x84`, or `0x86`). Sending opcode `0x09` with a nonzero ID
and empty body returns opcode `0x8b` carrying 17 little-endian bytes: `flags`
(`u8`: bit 0 enabled, bit 1 locked under the 2-second `CLOCK_BOOTTIME` timeout,
bit 2 playing), `bpm_centi` (`u32`, BPM times 100 or 0 when unlocked), `bar`
(`u32`, 1-based bar or 0), `beat` (`u32`, 1-based beat in bar or 0),
`phase_milli` (`u16`, 0 to 999), and `port` (`u16`, bound loopback UDP port or
0 when disabled). PaperToy reads this state directly from its existing beat
clock receiver without opening another socket. See
[docs/bundle-format.md](docs/bundle-format.md) for full wire details.

### Export video frames without a display server

Render a shader with an Ableton WAV bounce and encode the video and original audio together:

```sh
papertoy --render-frames 1920x1080 --raw-rgba --audio-wav beat.wav --audio-reactive --audio-recipe radial-blur shader.glsl | ffmpeg -f rawvideo -pix_fmt rgba -s 1920x1080 -r 60 -i - -i beat.wav -c:v libx264 -pix_fmt yuv420p -c:a aac output.mp4
```

- No Wayland, X11 or PipeWire session is needed. The renderer uses headless desktop OpenGL through EGL. Export speed depends on the shader, resolution and GPU.
- Use a standalone shader (including `--common` and `--channel`) or `--bundle FILE`. WAV input accepts RIFF/WAVE PCM16 and IEEE float32, mono or stereo. To sample the FFT/waveform from a standalone shader, bind `--channel 0=audio`.
- `--render-frames WxH` accepts `16x16` through `7680x4320` or the corresponding portrait sizes. `--frame-rate` defaults to 60 and accepts 1–240 fps. Export lasts for the WAV duration unless `--duration SECONDS` overrides it. Without a WAV, `--duration` is required and audio is silent. A partial final frame rounds up; extending past the WAV pads with silence. Maximum duration is 2,147,483,647 frames.
- Without `--raw-rgba`, stdout starts with `papertoy-render/1 W H FPS TOTAL_FRAMES rgba8` and a newline. The following bytes are consecutive top-down RGBA8 frames without row padding. `--opacity` scales both RGB and alpha, as it does in live playback. Use `--raw-rgba` for tools such as `ffmpeg` that expect pixels only.
- `iTime` always equals `iFrame / fps`. Audio comes from each frame's sample window at the WAV's native sample rate, exposed as `iSampleRate`. With `--audio-time-reactive`, only `iTimeDelta` gets the audio speed multiplier so `iTime` stays locked to the soundtrack.

The tracked pipeline examples include audio-reactive postprocess chains:

```console
$ PAPERTOY_DEFAULT_SHADER=/path/to/shader.glsl \
    papertoy --pipeline pipelines/desktop-audio-post.example.toml
```

Additional pipeline examples include calmer, more intense, liquid, prism,
feedback-tunnel, and custom GLSL postprocess presets under
[pipelines](pipelines/).

### Shadertoy texture channels

```sh
papertoy shader.glsl --channel 0=noise-rgba-256,filter=mipmap --channel 1=noise-gray-256
papertoy shader.glsl --audio-reactive --channel 0=audio
papertoy shader.glsl --channel 0=path/to/image.png,filter=mipmap,wrap=repeat,vflip=true
```

Use `--channel` once per slot (0–3) with a standalone shader. Sample
`iChannel0` through `iChannel3` with `texture` or `texture2D`. Paper Toy
generates deterministic RGBA8 noise locally: `noise-rgba-256` and
`noise-rgba-64` have four random components; `noise-gray-256` is opaque gray.
The number is the width and height in pixels. Options are `filter=linear|nearest|mipmap`,
`wrap=repeat|clamp` and `vflip=false|true` (first value is the noise default).
`iChannelResolution[i]` is `(width, height, 1)` for a texture and zero otherwise.
With channels enabled, missing slots sample opaque black.

For a local PNG, use a `.png` path or `file=` for other extensions, built-in
names or commas (e.g. `--channel 0=file=my,tex.png,filter=nearest`). With
`file=`, only `,filter=`, `,wrap=` and `,vflip=` start options. CLI paths are
relative to the working directory; pipeline paths are relative to the TOML file.
Paper Toy reads regular files at startup, never downloads images, and uploads
RGBA8 without gamma or sRGB conversion. Limits: 32 MiB per file, 4096 pixels
per axis, 64 MiB decoded per image, 128 MiB decoded across slots. The same
path and orientation share storage within a pass even with different samplers.

PNG defaults are `filter=linear,wrap=repeat,vflip=false`. The top PNG row
maps to `uv.y = 0`. Use `vflip=true` to put it at `uv.y = 1` for shaders
using bottom-left `gl_FragCoord` coordinates.

`audio` defaults to linear filtering, clamp and no flip. Read `.r` at `y=0.25`
for the spectrum and `y=0.75` for the waveform. `vflip=true` swaps these rows
for that slot. All slots use the same source, with one 512×2 texture per
requested orientation on each output. `iSampleRate` is 48000 for live capture
and the native rate for WAV export. `iChannelTime[i]` counts analyzed samples
in seconds, or is zero when no audio source is running.

**An audio channel never authorizes recording.** With an audio channel configured,
use `--audio-reactive` or set `[audio] enabled = true` in the pipeline.
`--no-audio` always wins. Without
permission, or when capture disconnects or stalls, both rows are zero. Live
silence has a [waveform near 0.5](docs/audio-reactive-feature.md#shadertoy-audio-textures).

For a standalone Image shader, `papertoy --common common.glsl image.glsl`
prepends shared GLSL after the built-in uniforms. For feedback, run
`papertoy --pipeline pipeline.toml` and define `[pipeline].common` (optional),
`[[buffers]]` and [per-pass channels](pipelines/README.md#common-and-feedback-buffers).
For example, `channels = ["0=buffer:A"]` on A reads its previous frame;
the same channel on Image reads the new frame. Use uppercase A–D. Buffer
channels default to clamp and linear filtering and reject `vflip=true`.
They require a pipeline or bundle, not `--channel`. Neither `--demo` nor managed playback
accepts `--common`. The demo and bundles reject `--channel`; managed plain GLSL accepts only
audio slots with `--audio-reactive` and rejects pipelines.

### Configuration Examples

**1. Performance Mode (Recommended for 4K)**
Render at half resolution (1080p on 4K) to save GPU power, but keep the window fullscreen.
```console
$ papertoy shader.glsl --render-scale 0.5
```

**2. Multi-Monitor Setup**
Configure a high-refresh main monitor and a slower secondary monitor.
```console
$ papertoy shader.glsl \
    --output "id=DP-1,frame-rate=144" \
    --output "id=HDMI-A-1,resolution=1920x1080,frame-rate=30"
```

**3. Custom Resolution**
Render at a specific size and stretch the result to fill the output.
```console
$ papertoy shader.glsl --output "id=DP-1,resolution=800x600"
```

**4. Compatibility Options**
Older single-output invocations still work.
```console
$ papertoy shader.glsl --output DP-1 --frame-rate 30 --resolution 1920x1080
```

## Build

### Nix

```sh
nix build .#default                 # ./result/bin/papertoy
nix build .#audio                   # Linux wrapper with audio tools
nix build .#foreign                 # unwrapped binary for distribution
nix run .#build -- test --summary all
nix flake check
```

Use `nix develop` for a Zig shell. See [integration tests](tests/README.md)
and [binary cache setup](docs/nix-cache.md).

Run `nix run .#audio -- --demo` to launch the bundled wallpaper with its audio
tools on Linux. If you already have `wpctl` and `pw-record` on your `PATH`, use
the smaller default package: `nix run . -- --demo`.

### Bare metal

#### Dependencies

- Zig 0.15.2
- `libpng` (Debian: `libpng-dev`; Gentoo: `media-libs/libpng`)
- `utf8proc` (Debian: `libutf8proc-dev`; Gentoo: `dev-libs/utf8proc`)
- PipeWire development headers on Linux (Debian: `libpipewire-0.3-dev`)
- `libwayland`
  - Debian and variants: `libwayland-dev`
  - Gentoo: `dev-util/wayland`
- `libglvnd`
  - Debian and variants: `libglvnd-dev`
  - Gentoo: `media-libs/glvnd`
- `pkg-config` and X11 development headers
  - Debian and variants: `libx11-dev libxrandr-dev libxext-dev libxrender-dev`
  - Gentoo: `x11-libs/libX11 x11-libs/libXrandr x11-libs/libXext x11-libs/libXrender`

#### Steps

1. Install the listed dependencies above.
2. Clone the repository.
3. Run `zig build -Doptimize=ReleaseFast`

The binary will be located at `zig-out/bin/papertoy`.

## License

Copyright (c) 2025, sin-ack. Released under the GNU General Public License, version 3.

The Shadertoy preamble is from the Ghostty project. Copyright (c) 2024 Mitchell Hashimoto, License: MIT

The wlr-layer-shell-unstable-v1 protocol is from the wlr-protocols project. Copyright (c) 2017 Drew DeVault, License: MIT

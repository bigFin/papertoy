# Papertoy

[![justforfunnoreally.dev badge](https://img.shields.io/badge/justforfunnoreally-dev-9ff)](https://justforfunnoreally.dev)

Run a Shadertoy-compatible shader as an animated wallpaper on Wayland. Requires
running a wlroots-compatible Wayland compositor.

## Showcase

![Papertoy Settings in Osaka Jade Transparent, with the Pipes wallpaper visible through the window](docs/images/papertoy-desktop.png)

**Papertoy Desktop:** the optional Wayland settings app and tray. Browse your
shader library, preview shaders live or as a silent still without changing
your wallpaper, edit a copy, and choose what runs on each display. The
screenshot shows **Pipes** running behind Settings in Osaka Jade Transparent.

[Library and preview pane](docs/images/papertoy-library.png) ·
[Inline shader copy editor](docs/images/papertoy-editor.png) ·
[Screensaver and lock screen integration](docs/screensaver-integration.md)

https://github.com/user-attachments/assets/8d6ae569-8fed-4ae5-aa11-4a3db6d13167

Shader: Balatro main menu background shader *(not publicly available)*

![Papertoy running the "Seascape" shader](https://github.com/user-attachments/assets/010e225e-0952-4511-a1cf-715389ebf907)

Shader: *Seascape* by TDM - https://www.shadertoy.com/view/Ms2SD1

![Papertoy running the "Auroras" shader](https://github.com/user-attachments/assets/6db0bcd8-7d63-4720-9596-8b14114c158b)

Shader: *Auroras* by Nimitz - https://www.shadertoy.com/view/XtGGRt

## Dependencies

You'll most likely have these installed if you have a Wayland compositor anyway.

- Debian and variants: `libwayland-client0 libwayland-egl1 libegl1 libglvnd0 libffi8`
- Gentoo: `dev-util/wayland media-libs/glvnd dev-libs/libffi`

## Install

1. **Desktop (Linux Wayland):** Import `inputs.papertoy.homeManagerModules.default`
   and set `programs.papertoy.enable = true` to install Settings and start
   the tray at graphical sign-in without restoring wallpaper. To install it
   without Home Manager, use `nix profile add .#desktop` from this checkout.
   See [desktop setup and the tray opt-out](desktop/companion/README.md).
2. **Renderer only:** Use `nix profile add .#default` from this checkout, or
   `nix profile add .#audio` on Linux to include the PipeWire command-line
   tools. Both provide the `papertoy` CLI without Settings or a tray service.

Without Nix, [download the latest renderer release](https://github.com/sin-ack/papertoy/releases/latest)
or [build it from source](#build), then place `papertoy` somewhere in your
`PATH` (for example, `~/.local/bin`).

Once I'm happy with the stability I'll probably go for system packages.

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
$ zig-out/bin/papertoy /path/to/shader.glsl
```

> [!IMPORTANT]
> Currently, only shaders that don't use any channels are supported. This is
> being worked on.

### Options

- `--output <config>`: Configure individual outputs. Can be specified multiple times.

  **Format:** `id=<name>[,resolution=<WxH>][,frame-rate=<fps>][,layer=<layer>]`

  For compatibility with older versions, `--output <name>` is also accepted as shorthand for `--output "id=<name>"`.

  **Parameters:**
  - `id`: The name of the output (e.g., `DP-1`, `HDMI-A-1`). Run `swaymsg -t get_outputs` or similar to find yours.
  - `resolution`: Set the shader's render size in pixels (e.g., `1920x1080`). The result is scaled to fill the output. Requires `wp_viewporter` from the compositor.
  - `frame-rate`: Limit the frame rate (e.g., `30`, `60`). Defaults to compositor frame callbacks.
  - `layer`: Set the layer-shell level: `background`, `bottom`, `top`, or `overlay`. Defaults to `background`.

- `--opacity <f>`: Multiply the final shader alpha by a finite value from `0.0` (fully transparent) to `1.0` (opaque). Defaults to `1.0`.

- `--frame-rate <fps>`: Set the default frame rate for selected outputs. Per-output `frame-rate` values override this.
- `--resolution <WxH>`: Set the default render size in pixels for selected outputs. Per-output `resolution` values override this.
- `--list-effects`: Print the built-in postprocess effects available to pipeline files and exit.
- `--audio-overlay`: Draw a compact live audio analyzer overlay on the wallpaper.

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

The tracked pipeline examples include audio-reactive postprocess chains:

```console
$ PAPERTOY_DEFAULT_SHADER=/path/to/shader.glsl \
    papertoy --pipeline pipelines/desktop-audio-post.example.toml
```

Additional pipeline examples include calmer, more intense, liquid, prism,
feedback-tunnel, and custom GLSL postprocess presets under
[pipelines](pipelines/).

### Configuration Examples

**1. Performance Mode (Recommended for 4K)**
Render at half resolution (1080p on 4K) to save GPU power, but keep the window fullscreen.
```console
$ papertoy shader.glsl --output "id=HDMI-A-1,resolution=1920x1080"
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

Run `nix run .#audio -- --demo` to launch the bundled wallpaper with its audio
tools on Linux. If you already have `wpctl` and `pw-record` on your `PATH`, use
the smaller default package: `nix run . -- --demo`.

### Bare metal

#### Dependencies

- Zig 0.15.2
- `libwayland`
  - Debian and variants: `libwayland-dev`
  - Gentoo: `dev-util/wayland`
- `libglvnd`
  - Debian and variants: `libglvnd-dev`
  - Gentoo: `media-libs/glvnd`

#### Steps

1. Install the listed dependencies above.
2. Clone the repository.
3. Run `zig build -Doptimize=ReleaseFast`

The binary will be located at `zig-out/bin/papertoy`.

## License

Copyright (c) 2025, sin-ack. Released under the GNU General Public License, version 3.

The Shadertoy preamble is from the Ghostty project. Copyright (c) 2024 Mitchell Hashimoto, License: MIT

The wlr-layer-shell-unstable-v1 protocol is from the wlr-protocols project. Copyright (c) 2017 Drew DeVault, License: MIT

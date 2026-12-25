# Local display integration smoke tests

## Native X11

```sh
package=$(nix build --no-link --print-out-paths .#audio)
mesa=$(nix build --no-link --print-out-paths --inputs-from . nixpkgs#mesa)
python3 tests/x11-smoke.py --renderer "$package/bin/papertoy" --isolate-app-path \
    --egl-vendor "$mesa/share/glvnd/egl_vendor.d/50_mesa.json"
```

This runs on a private, authenticated **800×600 Xvfb** with no Wayland socket
or use of the host audio session. It checks backend selection, RandR names
and output loss, actual desktop pixels, EWMH properties, click-through,
scaling, opacity, the frame-rate cap, embedding (including unmap/remap), and
screensaver input. It forces a presentation framebuffer allocation failure
during two managed transactions, then checks recovery. It also checks PT1/PT2
meter replies and audio-reactive pixels with a private 120 Hz playback tone.
The beat-clock scenarios send real loopback UDP packets and read the resulting
shader pixels, including a downbeat alongside PipeWire bass and FFT. Use
`--beat-clock-only` for the standalone clock lock, fade, recovery, and pipeline
capture-policy checks without starting PipeWire or WirePlumber. The pipeline
checks intercept recorder attempts with a fake microphone, not a host device.
The fixture needs `Xvfb`, `xrandr`, `cc`, Mesa software EGL, and the same PipeWire
and WirePlumber tools as the managed-meter fixture below. Python uses `ctypes`
to load `libX11.so.6`, `libXext.so.6` and `libXtst.so.6`; on NixOS, put their
`lib` directories on the test runner's `LD_LIBRARY_PATH`. They are not test
dependencies of the production package. Omit `--isolate-app-path` if testing a
binary that uses PipeWire tools from the caller's `PATH`.

## Wayland

```sh
python3 tests/wayland-smoke.py ./result/bin/papertoy
```

Pass the **built executable** you intend to ship (for the flake's default package, `nix build` creates `./result`). The script needs no Python packages and does not build Papertoy. It exits zero only if both checks pass. It prints the executable path and a scratch directory with service logs, Wayland traces, monitor links and native PPM frames; remove that directory when you no longer need it.

For the opt-in Linux Nix package (`nix build .#audio`), add `--isolate-app-path` to verify that the installed wrapper supplies `wpctl` and `pw-record`. This gives only Papertoy an empty directory as its `PATH`; the fixture still uses the tools below. Omit the flag for the default package, source builds, and portable releases, which use the caller's tools.

**Linux prerequisites:** Python 3.8+, Xvfb, Niri with its nested X11 backend and fractional scaling, `grim` with PPM capture, `dbus-daemon`, and Mesa software EGL. Audio needs PipeWire (`pipewire`, `pw-dump`, `pw-link`, `pw-play`, `pw-record`, and the null-sink SPA plugin) and WirePlumber 0.5+ (`wireplumber -p policy`, `wpctl`). Put the commands on `PATH`. No running desktop or sound server is required.

### What a pass proves

- **Fullscreen rendering:** Papertoy renders a shader at a requested **321×181**, deliberately smaller than the output. The shader is magenta only for that exact `iResolution.xy`, green otherwise. Starting from a black desktop, the test checks the four outermost pixels and the center of a native capture at **100% and 125%** scale. The client trace must set the logical viewport destination before attaching the first buffer; when Mesa exposes `wl_shm` buffer allocations, those must also be 321×181.
- **Playback response:** The packaged `--demo` runs from an empty directory, with no capture target or shader overrides. The test verifies the private stereo null sink is the default, checks its monitor-to-`pw-record` links, and plays a 120 Hz WAV into **that sink only**. It requires two changing, cool-colored idle frames, more than 35% red-dominant samples during playback, and a return to a cool palette with less than 2% red-dominant samples after playback. These thresholds test **Tidelines**, not arbitrary shaders.

The fixture uses a new Xvfb display, private Niri socket, home/XDG directories, a non-activating session bus, and a private PipeWire runtime. WirePlumber runs policy only, not hardware discovery. The script checks there is no other source or sink before playing. It does not restart desktop services, change the host default sink, or record the host microphone. Ctrl-C and SIGTERM tear down the test processes. This is a single-output software rendering check, not a GPU benchmark, hotplug/reconnect test, or hardware audio test.

### NixOS: separate the compositor and client libraries if needed

If Niri cannot load an X11 library (`niri.log`), supply `--niri-x11-libs` from the **compositor's** nixpkgs. If Papertoy fails EGL initialization (`viewport-1.log`), supply `--egl-vendor` from the **application's** nixpkgs. For example, from this checkout, with `nixpkgs` pointing to the host revision:

```sh
mesa=$(nix build --no-link --print-out-paths --inputs-from . nixpkgs#mesa)
xlibs=$(nix build --no-link --print-out-paths nixpkgs#libx11^out nixpkgs#libxi^out \
    nixpkgs#libxrandr^out nixpkgs#libxcursor^out |
    while read -r pkg; do printf '%s/lib\n' "$pkg"; done | paste -sd:)
python3 tests/wayland-smoke.py ./result/bin/papertoy \
    --egl-vendor "$mesa/share/glvnd/egl_vendor.d/50_mesa.json" --niri-x11-libs "$xlibs"
```

The two flags affect different processes; neither changes system driver discovery. If socket creation fails because `TMPDIR` is too long, select a shorter writable directory and rerun. For audio startup failures check `pipewire.log`, `wireplumber.log` and `demo.log` in the printed evidence directory.

## Output removal and reconnect

```sh
python3 tests/output-reconnect.py ./result/bin/papertoy
```

This separate Linux fixture runs a **private headless Sway** with two outputs, pixman, and software EGL. It needs Python 3, `sway`, `swaymsg`, `grim`, and `/proc`; it does not use the host compositor or start audio. Use **Sway 1.12 / wlroots 0.20.2** or a version whose headless backend removes and re-announces `wl_output` on disable/enable and resumes page flips. Older versions can accept the commands without doing this. On NixOS, put `$(nix build --no-link --print-out-paths nixpkgs#sway-unwrapped)/bin` on `PATH` and pass the same `--egl-vendor` option as above.

- **Explicit selection:** disabling `HEADLESS-1` leaves `HEADLESS-2` bare. The process waits without consuming a full CPU, then paints red on a fresh registry global. The shader returns red only at `111x77` with `iFrameRate == 15`; the Wayland trace confirms the bottom layer and configure acknowledgement before its first buffer.
- **Automatic selection:** the original surface on `HEADLESS-2` continues submitting buffers both while its peer is absent and after the replacement has painted. Only `HEADLESS-1` gets a replacement, and a subsequently created `HEADLESS-3` picks up the global defaults. Both cases delete the shader file after startup, so a replacement must use the original source.

The fixture also verifies that invalid base GLSL is fatal with outputs present at launch or when the first output appears later. In the deferred case, it also checks custom post-process compile and link failures. The script prints the package path, test PIDs, and evidence directory. This tests compositor hotplug events, not physical cable detection or reconnecting to a restarted compositor.

## Sitka wallpaper feed

```sh
python3 tests/sitka-feed.py --renderer ./zig-out/bin/papertoy --evidence ./feed-evidence
```

Use the private headless Sway prerequisites above, plus `cc`; on NixOS pass
`--egl-vendor` as needed. The fixture reads the actual shared-memory arena to
check orientation, straight alpha, lock ownership, and counters through managed
apply and rollback. It gates the first EGL swap to check that no arena appears
before success, and verifies clean `SIGTERM` and `SIGINT` shutdown. Forced feed
init, GL capture, and rename failures must still leave the wallpaper and managed
`READY` working. It also starts a replacement renderer before the old producer
exits and checks that the new renderer takes over after the locks are released.
The fixture does not run the Sitka/Qt consumer.

## Screensaver and wallpaper handoff

```sh
python3 tests/screensaver-handoff.py ./result/bin/papertoy --evidence ./handoff-evidence
```

Use the private headless Sway prerequisites above, plus `cc`. The test uses
Wayland traces to count actual buffer submissions on two displays. A
translucent overlay lets Sway continue compositing the wallpaper, so normal
occlusion cannot make the pause check pass. The test covers one and both
displays, overlapping screensavers, a failed shader, death before the first
swap, normal stop, `SIGKILL`, explicit shader rollback, and an output
replacement. `--baseline` omits the pause handshake as a negative control.
This does not test physical presentation, AC detection, the idle timer, or
authentication.

## Managed shader changes

Use the same Sway, `grim`, Mesa and `cc` setup as the handoff test. Each run
needs a fresh evidence directory. On NixOS, add `--egl-vendor` as above.

```sh
python3 tests/managed-apply.py --renderer ./result/bin/papertoy --evidence ./apply-evidence
python3 tests/managed-all.py --renderer ./result/bin/papertoy --evidence ./all-evidence
```

The tests check replies on the managed pipes against actual compositor pixels,
including rejected shaders, rollback, and finalization on one or more outputs.

### Managed desktop audio meter

```sh
python3 tests/managed-meter.py --renderer ./result/bin/papertoy --evidence ./meter-evidence
```

Use the headless Sway setup above, `nix build .#audio`, and the PipeWire and
WirePlumber fixture tools (`pw-cli`, `pw-dump`, `pw-link`, `pw-mon`, `pw-play`,
`wpctl`, and the null-sink and `audiotestsrc` SPA plugins). Add `--egl-vendor`
if needed and `--isolate-app-path` to test the audio wrapper's helper lookup.
The test checks negotiation and malformed records in PT1 and PT2, pulls meter
data from a private desktop sink, checks the reply cap and lack of unsolicited
meter data, and interleaves meter and trial IDs while checking compositor
pixels. It also checks per-app meter isolation and reconnect with a loud app,
a silent app, a missing name, and a synthetic default microphone. The app
fixture also uses `cc` to build a test-only interposer for daemon restarts
and exact serial reuse by a source or sink. Link events are saved under
`native1` and `native2` in the evidence directory. The test
checks that the existing desktop recording stream is not replaced or
duplicated and shuts down at EOF. It does not use the host audio session.

## GLSL validator

```sh
package=$(nix build --no-link --print-out-paths .#audio)
mesa=$(nix build --no-link --print-out-paths --inputs-from . nixpkgs#mesa)
python3 tests/validator-cli.py "$package/bin/papertoy" "$mesa/share/glvnd/egl_vendor.d/50_mesa.json"
python3 tests/beat-harmony.py "$package/bin/papertoy" "$mesa/share/glvnd/egl_vendor.d/50_mesa.json"
```

This runs the renderer directly with software Mesa, without a compositor. It
checks valid GLSL without a final newline, compiler and linker diagnostics,
input and diagnostic limits, and the exit status when EGL is unavailable.
The harmony check samples eight live frames for each of 63 style/recipe
combinations on both grayscale and Everforest sage. It also checks the three
new recipes and two new styles individually on a textured shader, requiring
visible motion with a synthetic beat and exact bypass at strength zero.

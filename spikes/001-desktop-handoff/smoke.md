# Private Wayland smoke tests

Run from the repository root. The fixture uses its own headless Sway session,
two virtual outputs, D-Bus, and profile directories. It does not use the live
desktop or any live profile. On NixOS use Sway **unwrapped**, without desktop
startup scripts.

For the standalone renderer, put `sway`, `swaymsg`, `grim`, `dbus-daemon`, and
Python 3 on `PATH`. Use the Mesa EGL manifest from the renderer's pinned
Nixpkgs:

```sh
renderer=$(nix build --no-link --print-out-paths .#default)/bin/papertoy
mesa=$(nix build --no-link --print-out-paths --inputs-from . nixpkgs#mesa)
python3 spikes/001-desktop-handoff/smoke.py --renderer-only \
  --renderer "$renderer" --egl-vendor "$mesa/share/glvnd/egl_vendor.d/50_mesa.json" \
  --evidence ./tmp/renderer-smoke
```

That test paints the Magenta and Cyan fixtures on one output and verifies the
other stays untouched. For the packaged desktop test, additionally put
`gtk-launch`, `busctl`, `tesseract` (with English data), and the PipeWire and
WirePlumber tools on `PATH`. Supply a Mesa software Vulkan ICD for the Rune
window:

```sh
package=$(nix build --no-link --print-out-paths .#desktop)
renderer=$(nix build --no-link --print-out-paths .#audio)/bin/papertoy
python3 tests/desktop-package.py --package "$package" --renderer "$renderer" \
  --egl-vendor "$mesa/share/glvnd/egl_vendor.d/50_mesa.json" \
  --vulkan-icd /path/to/lvp_icd.x86_64.json --evidence ./tmp/desktop-package
```

Repeat with `--with-tray` and a different evidence directory if `swaybar` is
available. The test installs only into a temporary Nix profile, launches from
the desktop entry, checks playback restore, and removes the temporary
installation. Other fixtures list their additional dependencies in their
module docstrings. Use a short writable `TMPDIR` so Wayland and D-Bus socket
paths fit.

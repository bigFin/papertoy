# PaperToy Desktop artwork

## Tidelines still

`tidelines.png` is an unmodified 384 × 216 wallpaper-only capture of the repository's original `src/tidelines.glsl`, not a stock illustration. Papertoy rendered its bundled demo with audio disabled on a private Wayland output. The frame was sampled 750 ms after the first recognizable frame; this does not specify the shader's exact time uniform. There is no playback effect, crop, grade or overlaid text. The renderer is not invoked to display this image.

- Shader SHA-256: `73bdb285fa192348e5c978a1537181940b7add03e02b9ed14635425ee664da72`. `../../examples/Tidelines.glsl` is a byte-for-byte copy, including its original GPL-3.0-only notice.
- PNG SHA-256: `14e39b04bc8dd1195616314b23b6f37e5eac79ef1bea132c5bcdef564ee7fb52`.
- Authoring record: `evidence/gui-still-preview/RECEIPT.md` and `checks.json` in the local project evidence directory.

Only these exact shader bytes identify this still. If the example changes, generate and verify a new silent capture before changing the match source. An unknown shader has no picture.

## PaperToy app and tray icon

`papertoy.svg` is Afterframe: a white dot-matrix triangle with smaller dots
trailing behind it on pure black. The desktop package installs the SVG for
app menus. The tray sends a 24×24 PNG raster directly so it also works without
an installed icon theme. Regenerate it from this directory:

```sh
rsvg-convert --width 24 --height 24 --output papertoy-tray.png papertoy.svg
```

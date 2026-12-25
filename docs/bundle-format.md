<!-- SPDX-License-Identifier: GPL-3.0-only -->
# PaperToy bundles and managed protocol v2

A `.ptbundle` carries one complete Shadertoy graph. It cannot refer to a
file, URL, capture device or environment variable. It **does** run GLSL on the
GPU. Size limits are not a sandbox or a guarantee of short shader runtimes.

## Playback and stdin helpers

```sh
papertoy --bundle wallpaper.ptbundle
papertoy --screensaver --no-audio --output id=DP-1,layer=overlay --bundle wallpaper.ptbundle
papertoy --validate-glsl --bundle < wallpaper.ptbundle
papertoy --preview-still --bundle < wallpaper.ptbundle > preview.rgba
papertoy --preview-live --bundle < wallpaper.ptbundle
papertoy --export-still 1920 1080 --bundle < wallpaper.ptbundle > still.rgba
```

Use the bundle instead of a positional shader, `--demo`, `--pipeline`,
`--common` or `--channel`. Screensavers still require `--no-audio` and
explicit overlay outputs. Only `--audio-reactive` authorizes capture for
bundle playback. `--no-audio` wins even with that flag. An `audio` channel
alone only requests a texture, which stays silent without capture.
In managed mode, pass `--audio-reactive --audio-visual-reactive` to opt into
capture and visual modulation; `--audio-visual-style` only selects the style.

In the helper commands `--bundle` is a switch, not a path. The existing
`--preview-glsl`, `--preview-live-glsl`, `--preview-live-gpu-glsl` and
`--export-still-glsl WIDTH HEIGHT` names also accept it. Each reads one
bundle through EOF, without Wayland or capture. Exit 0 means success, 2
compile/link failure, 3 unavailable renderer or invalid dimensions, 4 invalid
or oversized input. Diagnostics go to stderr. Validation builds Common as
part of each configured pass, even unused buffers. On failure, `[Buffer A]`
through `[Buffer D]` or `[Image]` identifies the pass; a separate `[Common]`
diagnostic can identify a broken shared fragment.

Binary stdout starts with `papertoy-preview/1 384 216 rgba8\n`,
`papertoy-live/1 384 216 rgba8\n` or `papertoy-still/1 WIDTH HEIGHT rgba8\n`
followed by opaque, top-down RGBA bytes. Live writes one header and retains
history between frames. Stills start at 0.75 s; with buffers they run eight
frames (0–7) at 1/60 s intervals and return only the last. Export axes must
be 1–4096 with at most 4096 × 2160 pixels.

Only `--preview-live-glsl` and `--preview-live-gpu-glsl` accept these options:

- `--preview-test-beat 01640300054b008700640000` supplies a synthetic 124 BPM
  signal without opening an audio device. The argument is the 12-byte
  [render record](#live-render-parameters-pt1-and-pt2) as 24 hex digits.
  This example enables both modulations and Shock Ring at 75%.
- Add `--preview-test-beat-channel0` for a synthetic 512×2 FFT and waveform
  on plain GLSL's `iChannel0`. Bundles use their declared audio slots instead.
- `--preview-meter` changes the header to `papertoy-live/2 384 216 rgba8 meter8\n`.
  Each frame begins with eight bytes (level, bass, mid, treble, beat, impact,
  energy, active, each scaled to 0–255) followed by 331,776 RGBA bytes.
  Without a test beat the meter reads zero.

## PTBND001

Concatenate the following, without alignment padding, terminators or footer:

1. Eight literal ASCII bytes `PTBND001`.
2. A big-endian unsigned 32-bit manifest length, from 1 byte to 2 MiB inclusive.
3. Exactly that many bytes of UTF-8 JSON.
4. The raw asset payload, at most 64 MiB. The entire file must fit in 80 MiB.

For example, this Python code creates a complete bundle without assets:

```python
import json, struct
from pathlib import Path

doc = {"version": 1, "image": {
    "source": "void mainImage(out vec4 c,in vec2 p){c=texture(iChannel0,p/64.);}",
    "channels": [{"slot": 0, "source": "noise-rgba-64"}]}}
manifest = json.dumps(doc, separators=(",", ":")).encode("utf-8")
Path("noise.ptbundle").write_bytes(b"PTBND001" + struct.pack(">I", len(manifest)) + manifest)
```

Unknown fields, duplicate keys and wrong JSON types are invalid. Numbers
are unsigned decimal integers, not strings, fractions or exponents.

- `version` must be `1`. Optional `common` is a GLSL string or `null`.
- `image` requires `source` and `channels`. Optional `buffers` is an array
  of at most four such objects, each also having a distinct uppercase `id`
  `"A"`–`"D"`. Pass sources are nonempty GLSL strings. No GLSL may contain
  NUL. The decoded UTF-8 bytes of Common and all pass sources together must
  fit in 1 MiB.
- Optional `assets` is an array of up to eight objects, for example
  `{"id":"tile","width":2,"height":2,"format":"rgba8","offset":0,"length":16}`.
  IDs are unique, case-sensitive ASCII `[A-Za-z0-9_-]{1,64}`. Width and
  height are u32, 1–4096. Only `rgba8` is supported: four consecutive bytes
  R, G, B, A per pixel, tightly packed rows, first row at texture y=0 unless
  flipped. No PNG decoding or color conversion. Offset and length are u64
  bytes **relative to the start of the payload**. Length must equal
  `width * height * 4`. Ranges must partition the payload exactly: no
  overlap, gaps, out-of-bounds reads or trailing bytes.
- Each `channels` array contains 0–4 objects with distinct `slot` integers
  0–3 and a `source` string: `noise-rgba-256`, `noise-gray-256`,
  `noise-rgba-64`, `audio`, `buffer:A` through `buffer:D`, or `asset:ID`.
  References must resolve in the same manifest. Optional `filter` is
  `linear` (default), `nearest` or `mipmap`; `wrap` is `clamp` or `repeat`
  (default clamp for audio and buffers, repeat otherwise). Optional `vflip`
  is boolean, default false, and cannot be true for buffers. Execution
  order is A–D then Image. A buffer samples earlier buffers this frame and
  itself or later buffers from the previous frame.

## Managed pipes: PT version 2

The parent sets `PAPERTOY_MANAGED=1`, supplies anonymous stdin/stdout pipes,
one named `--output` or `--all-displays`, and `--bundle FILE` (equivalently
`--managed-bundle FILE`, valid only in managed mode). This fixes version 2
for the session. A positional GLSL startup file still selects [version 1](../tests/managed-apply.py)
with its original 1 MiB limit and status codes. Never mix versions.

Each record starts with 16 bytes: `PT`, byte `0x02`, one opcode byte,
big-endian u64 sequence, big-endian u32 byte count (Python `>2sBBQI`).
Without opt-ins, replies have no body and only APPLY (`0x01`) carries bytes: one complete
bundle, 1 byte through 80 MiB. Use increasing nonzero sequences even after
rejection. Wait for READY, then for SWAPPED before sending FINALIZE (`0x02`)
or ROLLBACK (`0x03`) with the trial sequence and zero length.

| Reply | Meaning |
|---|---|
| `80` READY | Startup swap completed, sequence zero. |
| `81` SWAPPED | Every output prepared and swapped the trial. |
| `82` FINALIZED | Previous runners released; confirmed bytes retained for new outputs. |
| `83` ROLLED_BACK | Previous runners restored and trial released. Unchanged sizes retain feedback. |
| `90` COMPILE_ERROR | A pass failed compilation or linking. |
| `92` BUSY | Another trial is outstanding. |
| `93` INVALID_STATE | Replayed sequence or no matching trial. |
| `94` INVALID_SOURCE | Invalid bundle. |
| `95` WAITING_FOR_OUTPUT | Sequence zero, exit 3: requested output unavailable, last output gone or trial participant lost. Discard the trial and restart from confirmed state. |
| `96` RESOURCE_LIMIT | Candidate allocation, texture upload or feedback budget failed. |

Codes are hexadecimal. Each output has an unshared GL context. Rejected
preparation leaves the old graph running everywhere. APPLY checks pending
output sizes before preparing any candidate. During a trial both
generations are resident; each graph has a 512 MiB feedback budget per
output. If an output grows during a trial and the restored graph no longer
fits, ROLLBACK still completes. That output keeps its last presented frame
until a new configuration or a smaller graph lets it resume. Other outputs
continue normally. Newly attached outputs join after the decision. Swaps precede a
Wayland sync, not a guarantee of simultaneous physical presentation.
Drain replies and stderr continuously. Invalid framing (including a length
above the session cap), truncation and fatal display errors end the stream;
EOF is not a decision acknowledgement.

While a trial is pending, either graph can keep an authorized audio texture
active. When neither needs it, PaperToy clears FFT history, pixels and the
channel clock. A later graph starts silent until fresh samples arrive.

## Live render parameters (PT1 and PT2)

Set `PAPERTOY_MANAGED_PARAMS=1` on the managed child. Wait for `84`
READY_PARAMS (or `86` READY_PARAMS_METER, below, or `8a` READY_CAPS with
capability bit 0 set when `PAPERTOY_MANAGED_BEAT_CLOCK=1` is also enabled)
instead of `80` before using either new operation. Both take
new increasing transaction IDs and share the existing one-trial limit.

- `04` SET_PARAMS takes exactly one record. `85` PARAMS_PREPARED means all
  outputs reserved any needed postprocess resources. FINALIZE draws with
  the new settings before replying; ROLLBACK discards the reservation.
  Neither recompiles the user shader or clears feedback.
- `05` APPLY_WITH_PARAMS takes a record followed by an ordinary APPLY body.
  The 1 or 80 MiB cap applies only to that body. SWAPPED includes the new
  settings; ROLLBACK restores both the previous shader and settings. In
  either protocol, if a resized output cannot allocate the restored targets,
  rollback still completes. The output keeps its last frame until another
  configure or a replacement that fits, such as a trial without a recipe.

The record uses big-endian `>6B3H`: schema `1`, brightness (0–100), flags
(bit 0 time, bit 1 visual), style (0–8: blend, pulse, drift, strobe, heat,
aurora, liquid, prism, vortex), recipe (0–16: none, soft-glow, pulse-zoom, heat-shift,
impact-flash, shock-ring, prism-bloom, bass-ripple, kaleido-pulse, film-grain, radial-blur,
vignette-pulse, scanline-sync, chroma-split, zoom-twist, velvet-pulse, horizon-sway),
recipe strength (0–100), time and visual strengths (each 0–1000), then zero.
All strengths are percentages. Without authorized capture, flags and recipe
must be zero. This protocol cannot change capture or channel selection.
`97` INVALID_PARAMS and `98` PARAM_RESOURCE_LIMIT consume the ID without
changing the running wallpaper. Subsequent APPLYs and new outputs inherit
the last finalized settings.

## Pull-based desktop audio meter (PT1 and PT2)

With `PAPERTOY_MANAGED_PARAMS=1` and `PAPERTOY_MANAGED_METER=1`, PaperToy
replies `86` READY_PARAMS_METER (ID zero, empty body), or `8a` READY_CAPS
(ID zero, 4-byte little-endian capability bitmask with bit 1 set) when
`PAPERTOY_MANAGED_BEAT_CLOCK=1` is also enabled, only if desktop-only
capture is configured (`--audio-reactive --audio-capture sink`, with no
`--no-audio`). Silent, microphone and mixed capture keep the ordinary
handshake (or omit bit 1 in `8a` READY_CAPS). Negotiation does not mean an
audio stream is already live.

| Request | Reply |
|---|---|
| `06` METER_ENABLE | `87` METER_ACK; idempotent. |
| `07` METER_SAMPLE | `88` METER_DATA with eight bytes: level, bass, mid, treble, beat, impact, energy, active. `89` METER_UNAVAILABLE (empty) when disabled, without a fresh active snapshot, or within 100 ms of the last data reply. |
| `08` METER_DISABLE | `87` METER_ACK; idempotent. |

The meter starts disabled and sends no unsolicited packets. Requests carry
no body and must use a nonzero ID in a separate namespace from trials. Each
reply echoes its request ID. A meter request without negotiation, a zero ID,
or a nonzero length terminates the stream. Requests neither change capture
nor alter render parameters, trial state or feedback.

## Pull-based beat-clock status telemetry (PT1 and PT2)

Set `PAPERTOY_MANAGED_BEAT_CLOCK=1` on the managed child to opt into beat-clock
status queries. When this opt-in is absent, PaperToy keeps the exact legacy
empty-body READY reply (`80`, `84`, or `86`) and rejects opcode `09` as an
invalid control operation.

When `PAPERTOY_MANAGED_BEAT_CLOCK=1` is set, PaperToy sends `8a` READY_CAPS
(ID zero) with a 4-byte little-endian `u32` capability bitmask:

- Bit 0 (`0x01`): live render parameters (`PAPERTOY_MANAGED_PARAMS=1`)
- Bit 1 (`0x02`): desktop audio meter (params + `PAPERTOY_MANAGED_METER=1` + sink capture)
- Bit 2 (`0x04`): beat-clock status queries

| Request | Reply |
|---|---|
| `09` BEAT_CLOCK_STATUS (empty body, nonzero ID) | `8b` BEAT_CLOCK_STATUS with a 17-byte little-endian payload (`<BIIIHH`): `flags` (`u8`: bit 0 configured/enabled, bit 1 locked within the 2 s `CLOCK_BOOTTIME` window, bit 2 playing), `bpm_centi` (`u32`: BPM * 100, or 0 when unlocked), `bar` (`u32`: 1-based bar number, or 0 when unlocked), `beat` (`u32`: 1-based beat in bar, or 0 when unlocked), `phase_milli` (`u16`: beat phase 0 to 999), and `port` (`u16`: bound loopback UDP port, or 0 when disabled). |

Queries read directly from the existing beat-clock receiver without opening a
second UDP socket, and use their own nonzero request IDs independent of trial
and meter sequences.

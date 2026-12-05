#!/usr/bin/env python3
"""Check Osaka Jade against changing wallpaper pixels in a private Sway session."""

import argparse
import contextlib
from pathlib import Path
import runpy
import tempfile

F = runpy.run_path(str(Path(__file__).with_name("desktop-package.py")))["F"]
require, until = F["require"], F["until"]


def check(d, stack, reduced):
    F["start"](d, stack)
    target = F["TARGET"]
    renderer_env = F["renderer_env"](d)
    with d.process("settings", d.args.package / "bin/papertoy-desktop",
                   extra={**renderer_env, "VK_DRIVER_FILES": str(d.args.vulkan_icd),
                          "RUNE_REDUCE_TRANSPARENCY": "1" if reduced else "0"},
                   service=False) as app:
        window = F["window"](d, app.pid)
        rect = window["rect"]
        x = rect["x"] + 3 * rect["width"] // 4
        y = rect["y"] + 2 * rect["height"] // 3
        samples = []
        for label in ("Magenta", "Cyan"):
            shader = F["shader"](d, label)
            with d.process(label, d.args.renderer, "--no-audio", "--output", target,
                           shader, extra=renderer_env):
                expected = bytes(F["COLORS"][label])

                def sample():
                    w, _, data, _ = F["frame"](d, target)
                    if data[:3] == expected:
                        i = 3 * (y * w + x)
                        return tuple(data[i:i + 3])

                samples.append(until(f"{label} under Settings", sample))
                (d.logs / (label.lower() + ".png")).write_bytes(
                    d.run("grim", "-o", target, "-t", "png", "-")
                )

        if reduced:
            require(samples == [(17, 28, 24)] * 2, f"opaque Jade ground: {samples}")
        else:
            magenta, cyan = samples
            require(magenta[0] > cyan[0] + 8 and cyan[1] > magenta[1] + 8
                    and max(magenta + cyan) < 100,
                    f"expected a dark Jade tint that shows the wallpaper: {samples}")
        F["receipt"](d, "Osaka Jade", reduced_transparency=reduced, samples=samples)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for k in ("package", "renderer", "egl-vendor", "vulkan-icd"):
        p.add_argument("--" + k, type=lambda v: Path(v).resolve(strict=True), required=True)
    p.add_argument("--evidence", type=Path, required=True)
    args = p.parse_args()
    args.with_tray = False
    args.renderer_only = True
    for reduced in (False, True):
        logs = args.evidence.resolve() / ("opaque" if reduced else "transparent")
        logs.mkdir(parents=True)
        with tempfile.TemporaryDirectory(prefix="pt-jade-") as tmp, contextlib.ExitStack() as stack:
            d = F["Desktop"](Path(tmp), logs, args)
            check(d, stack, reduced)
        require(not Path(tmp).exists(), "private test session survived")


if __name__ == "__main__":
    main()

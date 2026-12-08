#!/usr/bin/env python3
"""Verify renderer-owned screensaver handoff in private Wayland sessions."""

import argparse
import contextlib
import os
from pathlib import Path
import re
import runpy
import signal
import subprocess as sp
import tempfile
import time

RECONNECT = runpy.run_path(str(Path(__file__).with_name("output-reconnect.py")))
MANAGED = runpy.run_path(str(Path(__file__).with_name("managed-apply.py")))
Desktop, until, Failure = (RECONNECT[x] for x in ("Desktop", "until", "Failure"))
center, start_sway, command = (RECONNECT[x] for x in ("center", "start_sway", "command"))
checkpoint = RECONNECT["smoke"]["checkpoint"]
A, B = "HEADLESS-1", "HEADLESS-2"
GATE = r"""
#include <dlfcn.h>
#include <stdlib.h>
#include <unistd.h>

unsigned int eglSwapBuffers(void *display, void *surface) {
    static int seen;
    unsigned int (*swap)(void *, void *) = dlsym(RTLD_NEXT, "eglSwapBuffers");
    if (!seen++) {
        char token = 'F';
        if (write(atoi(getenv("PT_NOTIFY_FD")), &token, 1) != 1
                || read(atoi(getenv("PT_RELEASE_FD")), &token, 1) != 1) _exit(99);
    }
    return swap(display, surface);
}
"""


def require(value, message):
    if not value:
        raise Failure(message)


class Trace:
    def __init__(self, path):
        self.path = path

    def read(self):
        return self.path.read_text(errors="replace")

    def surfaces(self):
        return {name: surface for name, (surface, _) in self.layer_creations().items()}

    def layer_creations(self):
        log = self.read()
        names = dict(re.findall(r'(wl_output[#@]\d+)\.name\("([^"]+)"\)', log))
        pairs = re.finditer(
            r'get_layer_surface\(new id zwlr_layer_surface_v1[#@]\d+, '
            r'(wl_surface[#@]\d+), (wl_output[#@]\d+), \d+, "papertoy"',
            log,
        )
        # Wayland proxy IDs can be reused immediately after a removal. The
        # creation's position in the trace identifies a distinct lifetime.
        return {names[m[2]]: (m[1], m.start()) for m in pairs}

    def mark(self):
        return len(self.read())

    def count(self, surface, start=0):
        return self.read()[start:].count(f"{surface}.attach(wl_buffer")


def wallpaper(d, stack, shader):
    path = d.logs / "managed-wallpaper.log"
    proc = sp.Popen(
        [d.args.binary, "--no-audio", "--all-displays", "--resolution", "160x90",
         "--frame-rate", "15", shader],
        cwd=d.cwd,
        env={**d.env, "PAPERTOY_MANAGED": "1", "WAYLAND_DEBUG": "client"},
        stdin=sp.PIPE,
        stdout=sp.PIPE,
        stderr=stack.enter_context(path.open("wb")),
        start_new_session=True,
    )

    def close():
        if proc.poll() is None:
            proc.kill()
        proc.wait(timeout=3)
        proc.stdin.close()
        proc.stdout.close()

    stack.callback(close)

    def reply(op, ident):
        got = MANAGED["read_exact"](proc.stdout.fileno(), MANAGED["HEADER"].size, "managed status")
        require(got == MANAGED["wire"](op, ident), f"unexpected managed reply {got.hex()}")

    reply(0x80, 0)
    return proc, Trace(path), reply


def window(seconds):
    deadline = time.monotonic() + seconds
    while (left := deadline - time.monotonic()) > 0:
        checkpoint()
        time.sleep(min(left, 0.1))


def check(d, stack):
    managed_src = d.root / "wallpaper.glsl"
    managed_src.write_text("void mainImage(out vec4 c, in vec2 p) {c=vec4(1.,0.,0.,1.);}\n")
    saver_src = d.root / "saver.glsl"
    saver_src.write_text("void mainImage(out vec4 c, in vec2 p) {c=vec4(0.,0.,1.,1.);}\n")
    invalid = d.root / "invalid.glsl"
    invalid.write_text("invalid shader!\n")
    managed, trace, reply = wallpaper(d, stack, managed_src)
    surfaces = trace.surfaces()
    require(set(surfaces) == {A, B}, f"could not map wallpaper surfaces: {surfaces}")
    baseline = (255, 0, 0)
    for output in (A, B):
        until(f"baseline pixels on {output}", lambda: center(d, output) == baseline)

    def overlay(label, outputs, *, announcing=True, source=saver_src, service=True,
                extra=None, pass_fds=()):
        flags = ["--screensaver"] if announcing and not d.args.baseline else []
        # Translucency keeps the wallpaper in the scene. A generic overlay on
        # the same compositor serves as a control for frame callback behavior.
        flags += ["--no-audio", "--opacity", "0.65"]
        for output in outputs:
            flags += ["--output", f"id={output},resolution=160x90,frame-rate=15,layer=overlay"]
        return d.process(label, d.args.binary, *flags, source,
                         extra={"WAYLAND_DEBUG": "client", **(extra or {})},
                         pass_fds=pass_fds, service=service)

    def visible(output):
        red, _, blue = center(d, output)
        return red < 230 and blue > 80

    def advancing(stage, outputs=(A, B)):
        mark = trace.mark()
        until(stage, lambda: all(trace.count(surfaces[o], mark) >= 4 for o in outputs), timeout=3)

    def quiet(stage, covered=(A,), peer=(B,)):
        # Allow a bounded first-swap fence/recheck before measuring.
        window(0.45)
        mark = trace.mark()
        window(0.6)
        counts = {o: trace.count(surfaces[o], mark) for o in (*covered, *peer)}
        require(all(counts[o] == 0 for o in covered), f"{stage}: wallpaper still submitting: {counts}")
        require(all(counts[o] >= 3 for o in peer), f"{stage}: uncovered wallpaper stopped: {counts}")
        require(managed.poll() is None, f"{stage}: wallpaper was stopped instead of paused")
        print(f"PASS {stage}: {counts}", flush=True)

    with overlay("generic-overlay", (A,), announcing=False):
        until("generic overlay paints", lambda: visible(A))
        advancing("ordinary translucent overlay does not pause wallpaper")
    until("generic overlay leaves", lambda: center(d, A) == baseline)
    with overlay("invalid", (A,), source=invalid, service=False) as bad:
        require(bad.wait(timeout=4) != 0, "invalid screensaver unexpectedly succeeded")
        require("failed to compile shader" in (d.logs / "invalid.log").read_text(),
                "invalid screensaver did not reach the shader compiler")
        advancing("failed screensaver does not pause wallpaper")
    with overlay("missing-output", ("ABSENT",), service=False) as missing:
        require(missing.wait(timeout=4) != 0, "missing screensaver output unexpectedly succeeded")
        require("output with name 'ABSENT' not found" in (d.logs / "missing-output.log").read_text(),
                "missing output test did not reach output discovery")
        advancing("missing screensaver output does not pause wallpaper")
    print("PASS ordinary overlays and failed screensavers do not pause wallpaper", flush=True)

    with contextlib.ExitStack() as pipes:
        gate = d.root / "before-first-swap.so"
        sp.run(["cc", "-shared", "-fPIC", "-x", "c", "-", "-o", str(gate)],
               input=GATE.encode(), check=True)
        read_notify, notify = os.pipe()
        release, write_release = os.pipe()
        for fd in (read_notify, notify, release, write_release):
            pipes.callback(os.close, fd)
        extra = {"LD_PRELOAD": str(gate), "PT_NOTIFY_FD": str(notify),
                 "PT_RELEASE_FD": str(release)}
        with overlay("killed-before-first-swap", (A,), service=False, extra=extra,
                     pass_fds=(notify, release)) as pending:
            require(MANAGED["read_exact"](read_notify, 1, "first overlay EGL swap") == b"F",
                    "wrong gate phase")
            require(center(d, A) == baseline, "overlay painted before its first swap")
            advancing("wallpaper continues while first overlay swap is pending")
            pending.kill()
            pending.wait(timeout=3)
            advancing("pre-swap SIGKILL leaves no wallpaper pause")
    print("PASS a live overlay that has not swapped does not claim coverage", flush=True)

    with overlay("announcing-a", (A,), service=False) as first:
        until("first screensaver paints", lambda: visible(A))
        quiet("only the covered output pauses")
        with overlay("announcing-overlap", (A,), service=False) as second:
            # Repeated attaches prove the second overlay submitted; a pixel
            # change alone would be ambiguous with the first overlay present.
            other = Trace(d.logs / "announcing-overlap.log")
            until("second overlay submits four buffers",
                  lambda: (s := other.surfaces().get(A)) and other.count(s) >= 4)
            first.kill()
            first.wait(timeout=3)
            quiet("killing one owner leaves the other claim intact")
            second.kill()
            second.wait(timeout=3)
            until("last overlay disappears", lambda: center(d, A) == baseline)
            advancing("SIGKILL releases the last claim")
    print("PASS wallpaper resumes on the original surfaces after SIGKILL", flush=True)

    with overlay("announcing-both", (A, B)):
        until("both screensaver outputs paint", lambda: visible(A) and visible(B))
        quiet("all covered outputs pause", covered=(A, B), peer=())
        # A deliberate shader transaction still receives explicit swap replies
        # even when ordinary animation is suppressed on every output.
        cyan = b"void mainImage(out vec4 c, in vec2 p) {c=vec4(0.,1.,1.,1.);}\n"
        managed.stdin.write(MANAGED["wire"](1, 1, cyan))
        managed.stdin.flush()
        reply(0x81, 1)
        managed.stdin.write(MANAGED["wire"](3, 1))
        managed.stdin.flush()
        reply(0x83, 1)
        quiet("rollback preserves the pause", covered=(A, B), peer=())
    advancing("normal overlay exit resumes both managed outputs")
    for output in (A, B):
        until(f"rolled-back wallpaper on {output}", lambda: center(d, output) == baseline)
    require(trace.surfaces() == surfaces, "wallpaper surfaces were replaced")
    print("PASS both outputs resume with the original wallpaper after normal exit", flush=True)

    with overlay("announcing-hotplug", (A, B)):
        until("hotplug trial paints", lambda: visible(A) and visible(B))
        quiet("hotplug baseline", covered=(A, B), peer=())
        old = trace.layer_creations()[A]
        command(d, "output", A, "disable")
        command(d, "output", A, "enable")
        until("replacement wallpaper surface appears",
              lambda: (s := trace.layer_creations().get(A)) and s != old)
        # The reconnected overlay is entitled to pause the replacement only
        # after its own replacement surface submits. Removing just this overlay
        # afterwards must leave no stale claim from the old connector.
        other = Trace(d.logs / "announcing-hotplug.log")
        until("replacement overlay surface paints", lambda: visible(A)
              and len(re.findall(r'get_layer_surface\(', other.read())) >= 3)
        surfaces.update(trace.surfaces())
        quiet("reconnected covered outputs pause", covered=(A, B), peer=())
    advancing("reconnected wallpaper resumes without stale coverage")

    # A manual renderer on the very same connector must not participate, even
    # if the compositor can see its buffer behind the same active claim.
    managed.stdin.close()
    require(managed.wait(timeout=3) == 0, "managed wallpaper could not stop normally")
    trace = Trace(d.logs / "manual-wallpaper.log")
    with d.process("manual-wallpaper", d.args.binary, "--no-audio",
                   "--output", f"id={A},resolution=160x90,frame-rate=15",
                   managed_src, extra={"WAYLAND_DEBUG": "client"}):
        until("manual wallpaper paints", lambda: center(d, A) == baseline)
        surfaces = trace.surfaces()
        with overlay("manual-covered", (A,)):
            until("overlay on manual wallpaper paints", lambda: visible(A))
            advancing("standalone wallpaper continues despite coverage", (A,))
    print("PASS standalone wallpaper is not paused", flush=True)


def check_niri(d, stack):
    shader = d.root / "wallpaper.glsl"
    shader.write_text("void mainImage(out vec4 c, in vec2 p) {c = vec4(1.,0.,0.,1.);}\n")
    saver = d.root / "saver.glsl"
    saver.write_text("void mainImage(out vec4 c, in vec2 p) {c = vec4(0.,0.,1.,1.);}\n")
    managed, trace, _ = wallpaper(d, stack, shader)
    surface = trace.surfaces()[d.output]
    until("nested Niri wallpaper painted", lambda: center(d, d.output) == (255, 0, 0))
    for announce in (False, True):
        flags = ["--screensaver"] if announce else []
        with d.process(f"niri-saver-{announce}", d.args.binary, *flags, "--no-audio",
                       "--opacity", "0.65", "--output",
                       f"id={d.output},resolution=160x90,frame-rate=15,layer=overlay", saver):
            until("nested Niri overlay painted", lambda: center(d, d.output)[2] > 80)
            window(0.45)
            mark = trace.mark()
            window(0.6)
            frames = trace.count(surface, mark)
            require(frames == 0 if announce else frames >= 3,
                    f"Niri submitted {frames} wallpaper frames with announcing={announce}")
            require(managed.poll() is None, "Niri wallpaper process was restarted")
    mark = trace.mark()
    until("nested Niri wallpaper drawing after overlay exit",
          lambda: center(d, d.output) == (255, 0, 0) and trace.count(surface, mark) >= 4)
    print("PASS nested Niri pauses and resumes managed wallpaper on the original surface", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--egl-vendor", type=Path)
    parser.add_argument("--evidence", type=Path, required=True)
    parser.add_argument("--baseline", action="store_true",
                        help="omit --screensaver to demonstrate the changed assertion fails")
    parser.add_argument("--niri", action="store_true", help="use the one-output nested Niri case")
    parser.add_argument("--niri-x11-libs", help="colon-separated X11 library paths for Niri")
    args = parser.parse_args()
    args.binary = args.binary.resolve(strict=True)
    args.evidence.mkdir(parents=True, exist_ok=False)
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, RECONNECT["smoke"]["interrupt"])
    with tempfile.TemporaryDirectory(prefix="pt-") as tmp, contextlib.ExitStack() as stack:
        d = Desktop(Path(tmp), args.evidence.resolve(), args)
        if args.niri:
            d.start(stack)
        if args.egl_vendor:
            d.env["__EGL_VENDOR_LIBRARY_FILENAMES"] = str(args.egl_vendor.resolve(strict=True))
        if args.niri:
            check_niri(d, stack)
        else:
            start_sway(d, stack)
            check(d, stack)


if __name__ == "__main__":
    main()

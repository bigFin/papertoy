#!/usr/bin/env python3
"""Native renderer-wide v1 transactions: same wire bytes as managed-apply.py.

--all-displays is an explicit managed alternative to exactly one named --output.
READY covers all startup globals. APPLY covers the live globals at admission;
newcomers stay bare until FINALIZE or ROLLBACK, then use that decision's source.
One shared profile, not simultaneous physical presentation. A lost snapshot
member terminates with OUTPUT_LOST + exit 3 even if a peer survives. Between
transactions peers continue; zero outputs means OUTPUT_LOST (startup: WAITING).
Unverifiable EGL failures stop the process without a successful transaction reply.
"""

import argparse
import contextlib
import gzip
import json
import os
from pathlib import Path
import re
import runpy
import select
import signal
import subprocess as sp
import sys
import tempfile

M = runpy.run_path(str(Path(__file__).with_name("managed-apply.py")))
F, wire, read_exact = (M[k] for k in ("F", "wire", "read_exact"))
sway, require, receipt = (F[k] for k in ("sway", "require", "receipt"))
A, B = F["TARGET"], F["PEER"]
MAGENTA, CYAN = M["MAGENTA"], M["CYAN"]

# Gate the first distinct *second surface* for both colors. Reject one marked
# fragment during real compilation only on the second context, and log every
# cyan swap so an accidental first-surface trial cannot hide behind rollback.
INTERPOSE = r"""
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
static void (*source)(unsigned,int,const char **,const int *);
static void shader_source(unsigned shader,int n,const char **s,const int *len) {
    static void *first;
    if (n==3 && len && memmem(s[1],len[1],"PT_BREAK_SECOND",15)) {
        void *(*current)(void)=dlsym(RTLD_NEXT,"eglGetCurrentContext");
        if (!first) first=current();
        else if (first!=current()) {
            const char *bad="not valid GLSL"; source(shader,1,&bad,0); return;
        }
    }
    source(shader,n,s,len);
}
void *eglGetProcAddress(const char *name) {
    void *(*real)(const char *)=dlsym(RTLD_NEXT,"eglGetProcAddress");
    void *p=real(name);
    if (!strcmp(name,"glShaderSource")) { source=p; return shader_source; }
    return p;
}
unsigned int eglSwapBuffers(void *d,void *s) {
    static void *first[3]; static int done[3];
    unsigned int (*swap)(void *,void *)=dlsym(RTLD_NEXT,"eglSwapBuffers");
    void (*pixel)(int,int,int,int,unsigned,unsigned,void *)=eglGetProcAddress("glReadPixels");
    unsigned char rgb[4]; pixel(5,5,1,1,0x1908,0x1401,rgb);
    int c=rgb[2]==255 && rgb[0]==255 && !rgb[1] ? 0 : rgb[2]==255 && !rgb[0] && rgb[1]==255 ? 1 : -1;
    if (c==1) write(2,"[cyan-swap]\n",12);
    if (c==0 && done[1]) c=2; /* first rollback after the candidate gate */
    if (c>=0 && !done[c]) {
        if (!first[c]) first[c]=s;
        else if (first[c]!=s) {
            done[c]=1; char cmd="MCR"[c];
            if (write(atoi(getenv("PT_NOTIFY")),&cmd,1)!=1 || read(atoi(getenv("PT_RELEASE")),&cmd,1)!=1) _exit(99);
            if (cmd=='F') return 0;
            unsigned rc=swap(d,s);
            if (c==1 && rc==1) write(2,"[second-cyan-EGL-TRUE]\n",sizeof("[second-cyan-EGL-TRUE]\n")-1);
            return rc;
        }
    }
    return swap(d,s);
}
"""


def topology(d, want):
    p = sp.run(
        ["grim", "-o", "PT-NO-SUCH-OUTPUT", "-t", "ppm", "-"],
        env={**d.env, "WAYLAND_DEBUG": "client"},
        cwd=d.cwd,
        capture_output=True,
        timeout=4,
    )
    names = set(re.findall(rb'wl_output[#@]\d+\.name\("([^"]+)"\)', p.stderr))
    require(
        p.returncode != 0
        and {n.decode() for n in names} == want
        and (want or b"no wl_output" in p.stderr),
        str(p.stderr[-800:]),
    )
    receipt(d, "registry", outputs=sorted(want))


def pixels(d, label, target, color=None):
    value = F["pixels"](d, label + "-" + target, target, color)
    for p in d.logs.glob("*.ppm"):
        p.with_suffix(".ppm.gz").write_bytes(gzip.compress(p.read_bytes(), mtime=0))
        p.unlink()
    return value


def split_pixels(d, label):
    # Successful EGL return on the first surface doesn't mean its frame is
    # already in the compositor's capture. Wait for the visible split.
    def probe():
        colors = {}
        for o in (A, B):
            _, _, data, _ = F["frame"](d, o)
            colors[o] = tuple(data[:3])
        return colors if set(colors.values()) == {MAGENTA, CYAN} else None

    colors = F["until"](label, probe)
    for o, color in colors.items():
        pixels(d, label, o, color)
    return colors


class Child:
    def __init__(self, d, stack, label, initial, so):
        self.d, self.label = d, label
        self.notify, nw = os.pipe()
        rr, self.release = os.pipe()
        for fd in (self.notify, nw, rr, self.release):
            stack.callback(os.close, fd)
        self.log = d.logs / (label + ".log")
        err = stack.enter_context(self.log.open("wb"))
        self.p = sp.Popen(
            [
                d.args.renderer,
                "--all-displays",
                "--resolution",
                "321x181",
                "--frame-rate",
                "8",
                "--no-audio",
                initial,
            ],
            env={
                **d.env,
                **F["renderer_env"](d),
                "PAPERTOY_MANAGED": "1",
                "WAYLAND_DEBUG": "client",
                "PT_NOTIFY": str(nw),
                "PT_RELEASE": str(rr),
                "LD_PRELOAD": str(so),
            },
            cwd=d.cwd,
            stdin=sp.PIPE,
            stdout=sp.PIPE,
            stderr=err,
            bufsize=0,
            pass_fds=(nw, rr),
        )
        stack.callback(self.stop)
        assert self.p.stdin is not None and self.p.stdout is not None
        self.tx, self.rx = self.p.stdin, self.p.stdout
        receipt(d, "child", case=label, pid=self.p.pid, renderer=str(d.args.renderer))

    def stop(self):
        self.p.kill()
        self.p.wait(timeout=3)
        self.tx.close()
        self.rx.close()

    def held(self, marker):
        ready = select.select([self.notify, self.rx], [], [], 6)[0]
        require(
            self.notify in ready,
            f"{self.label}: expected second {marker!r} swap before any reply/exit; see {self.log}",
        )
        require(
            read_exact(self.notify, 1, "gate") == marker
            and not select.select([self.rx], [], [], 0.15)[0],
            "acknowledged held second swap",
        )
        receipt(
            self.d,
            "second distinct surface held; no reply",
            marker=marker.decode(),
            pid=self.p.pid,
        )

    def send(self, op, ident, data=b""):
        self.tx.write(wire(op, ident, data))

    def reply(self, op, ident):
        data = read_exact(self.rx.fileno(), 16, "managed reply")
        require(
            data == wire(op, ident),
            f"got {data.hex()}, expected {wire(op, ident).hex()}",
        )
        receipt(
            self.d, "wire reply", case=self.label, pid=self.p.pid, record=data.hex()
        )

    def terminal(self, code):
        status = self.p.wait(timeout=4)
        require(
            status == code and self.rx.read() == b"",
            f"unexpected terminal status/extra reply: {status}",
        )
        receipt(self.d, "terminal", case=self.label, pid=self.p.pid, code=status)


def run(d):
    sway(d, "output", B, "scale", "2")
    rows = json.loads(d.run("swaymsg", "-rt", "get_outputs"))
    scales = {r["name"]: r["scale"] for r in rows if r["active"]}
    require(scales == {A: 1, B: 2}, str(scales))
    receipt(d, "mixed scale", scales=scales)
    bare = {o: pixels(d, "bare", o) for o in (A, B)}
    require(
        all(v not in (MAGENTA, CYAN) for v in bare.values()), "ambiguous bare color"
    )
    initial = d.root / "initial.glsl"
    initial.write_bytes(M["checked_shader"]("Magenta"))
    cyan = M["checked_shader"]("Cyan")
    so = d.root / "second.so"
    sp.run(
        ["cc", "-shared", "-nostdlib", "-fPIC", "-x", "c", "-", "-o", so],
        check=True,
        input=INTERPOSE.encode(),
    )
    for case in ("success", "egl-failure", "member-loss"):
        with contextlib.ExitStack() as stack:
            c = Child(d, stack, case, initial, so)
            c.held(b"M")
            os.write(c.release, b"G")
            c.reply(0x80, 0)
            for o in (A, B):
                pixels(d, case + "-seed", o, MAGENTA)
            if case == "success":
                c.send(1, 1, cyan + b"\n// PT_BREAK_SECOND\n")
                c.reply(0x90, 1)
                require(
                    b"[cyan-swap]" not in c.log.read_bytes(),
                    "changed first surface before second compiled",
                )
                for o in (A, B):
                    pixels(d, "compile-rejected", o, MAGENTA)
            c.send(1, 2, cyan)
            c.held(b"C")
            colors = split_pixels(d, case + "-held")
            held = next(o for o in colors if colors[o] == MAGENTA)
            if case == "egl-failure":
                os.write(c.release, b"F")
                rc = c.p.wait(timeout=4)
                require(
                    rc not in (0, 3) and c.rx.read() == b"",
                    f"false confirmation/loss {rc}",
                )
                for o in (A, B):
                    pixels(d, "failed-renderer-gone", o, bare[o])
                receipt(
                    d, "failed second swap; no reply; both surfaces retired", code=rc
                )
            elif case == "member-loss":
                sway(d, "output", held, "disable")
                topology(d, {A, B} - {held})
                # A fresh global with the identical connector name must not
                # satisfy the in-flight snapshot, even if live count is unchanged.
                sway(d, "output", held, "enable")
                topology(d, {A, B})
                os.write(c.release, b"G")
                c.reply(0x96, 0)
                c.terminal(3)
                require(
                    b"[second-cyan-EGL-TRUE]" in c.log.read_bytes(),
                    "did not exercise a successful swap on removed global",
                )
                receipt(
                    d, "successful second EGL swap did not confirm a replaced global"
                )
            else:
                sway(d, "create_output")
                new = "HEADLESS-3"
                topology(d, {A, B, new})
                blank = pixels(d, "new-during-swap", new)
                require(blank not in (CYAN, MAGENTA), "newcomer unexpectedly assigned")
                os.write(c.release, b"G")
                c.reply(0x81, 2)
                pixels(d, "new-awaiting-decision", new, blank)
                for o in (A, B):
                    pixels(d, "trial", o, CYAN)
                c.send(3, 2)
                c.held(b"R")
                split_pixels(d, "rollback-held")
                pixels(d, "new-during-rollback", new, blank)
                os.write(c.release, b"G")
                c.reply(0x83, 2)
                for o in (A, B, new):
                    pixels(d, "rollback", o, MAGENTA)
                c.send(1, 3, cyan)
                c.reply(0x81, 3)
                c.send(2, 3)
                c.reply(0x82, 3)
                for o in (A, B, new):
                    pixels(d, "final", o, CYAN)
                sway(d, "output", new, "disable")
                topology(d, {A, B})
                sway(d, "output", new, "enable")
                pixels(d, "rejoined-with-finalized-source", new, CYAN)
                for o in (new, B, A):
                    sway(d, "output", o, "disable")
                topology(d, set())
                c.reply(0x96, 0)
                c.terminal(3)
                with contextlib.ExitStack() as idle_stack:
                    empty = Child(d, idle_stack, "zero-startup", initial, so)
                    empty.reply(0x95, 0)
                    empty.terminal(3)
                for o in (A, B):
                    sway(d, "output", o, "enable")
                topology(d, {A, B})


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--renderer", required=True, type=Path)
    p.add_argument("--egl-vendor", type=Path)
    p.add_argument("--evidence", required=True, type=Path)
    args = p.parse_args()
    args.renderer = args.renderer.resolve(strict=True)
    args.evidence.mkdir(parents=True, exist_ok=False)
    args.with_tray, args.renderer_only = False, True
    with (
        tempfile.TemporaryDirectory(prefix="pt-") as tmp,
        contextlib.ExitStack() as stack,
    ):
        d = F["Desktop"](Path(tmp), args.evidence, args)
        F["start"](d, stack)
        run(d)
    F["SHARED"]["checkpoint"]()
    print("PASS renderer-wide managed transaction; private runtime removed", flush=True)


if __name__ == "__main__":
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, F["SHARED"]["interrupt"])
    try:
        main()
    except (F["Failure"], OSError, sp.SubprocessError) as exc:
        sys.exit(f"FAIL: {exc}")

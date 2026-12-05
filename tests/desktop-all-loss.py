#!/usr/bin/env python3
"""Real Settings All Displays: total loss, explicit Retry, no profile rewrite.

Use desktop-session.py's binary/driver flags and a fresh --evidence directory.
Uses its private headless Sway and a private synthetic PipeWire graph (audio Off).
Linux pidfd_info (6.13+) records renderer exit statuses without taking ownership.
"""
import argparse
import contextlib
import fcntl
import gzip
import os
from pathlib import Path
import re
import runpy
import shutil
import signal
import struct
import subprocess as sp
import sys
import tempfile

L = runpy.run_path(str(Path(__file__).with_name('desktop-output-loss.py')))
S, F, A = L['S'], L['F'], L['A']
MAIN, PEER = S['DISPLAY'], S['PEER']
require, until, receipt, sway, live = (S[k] for k in ('require', 'until', 'receipt', 'sway', 'live'))


class Desktop(F['Desktop']):
    @contextlib.contextmanager
    def process(self, label, *args, **kwargs):
        with super().process(label, *args, **kwargs) as p:
            self.tracked[label] = p
            yield p


def topology(d, label, outputs):
    L['topology'](d, label, outputs)
    log = (d.logs / (label+'-registry.log')).read_text()
    globals_ = re.findall(r'wl_registry[#@]\d+\.global\((\d+), "wl_output",', log)
    require(len(globals_) == len(outputs), f'wrong public wl_output globals: {globals_}')
    receipt(d, label+' globals', count=len(globals_), ids=globals_)


def press(d, label, control):
    # Confirm layout in two independent frames rather than injecting a click
    # at the first OCR coordinates following a resize or output re-layout.
    previous = None
    def stable():
        nonlocal previous
        want = control.casefold().split()
        for threshold in (False, True):
            for line in F['read_ui'](d, label, threshold):
                words = [w['text'].casefold().strip('.,:;|[]()') for w in line]
                # At native scale Tesseract can merge the two lowercase l's;
                # the full isolated button line still distinguishes it from
                # the draft/status. The subsequent argv and TOML prove policy.
                all_button = control == 'All Displays' and words == ['al', 'displays']
                if words != want and not all_button:
                    continue
                p = ((int(line[0]['left']) + int(line[-1]['left']) + int(line[-1]['width']))//2,
                     int(line[0]['top']) + int(line[0]['height'])//2)
                last, previous = previous, p
                return p if p == last else None
        previous = None
    point = until('settled button '+control, stable)
    F['click'](d, *point)
    receipt(d, label, control=control, click=point)


def renderer_exit(fd):
    # PIDFD_GET_INFO, v0 struct (64 bytes); PIDFD_INFO_EXIT survives reap.
    data = bytearray(64)
    struct.pack_into('=Q', data, 0, 1 << 3)
    fcntl.ioctl(fd, 0xc040ff0b, data, True)
    require(struct.unpack_from('=Q', data)[0] & (1 << 3), 'kernel did not return exit status')
    return os.waitstatus_to_exitcode(struct.unpack_from('=i', data, 60)[0])


def exercise(s):
    d = s.d
    # The exec journal never filters or changes argv. Rendering, managed
    # replies and process lifetime belong to the actual child of Settings.
    s.proxy.write_text(f'''#!{sys.executable}
import hashlib,json,os,sys
from pathlib import Path
args=sys.argv[1:]
with open({str(s.journal)!r}, 'a') as log:
    print(json.dumps(dict(pid=os.getpid(), parent=os.getppid(), args=args, managed=os.getenv('PAPERTOY_MANAGED'), source=hashlib.sha256(Path(args[-1]).read_bytes()).hexdigest())), file=log)
os.environ.update({F['renderer_env'](d)!r})
os.execv({str(d.args.renderer)!r}, [{str(d.args.renderer)!r}, *args])
''')
    bare = {out: F['pixels'](d, 'bare-'+out, out) for out in (MAIN, PEER)}
    magenta = F['COLORS']['Magenta']
    require(magenta not in bare.values(), 'bare outputs already match test shader')
    app = s.launch('controller', MAIN)
    def layout():
        n, = F['toplevels'](d)
        criterion = f'[con_id={n["id"]}]'
        sway(d, criterion, 'move', 'container', 'to', 'output', MAIN)
        sway(d, criterion, 'focus')
        sway(d, criterion, 'resize', 'set', '1000', '740')
        sway(d, criterion, 'move', 'position', 'center')
        F['window'](d, app.pid)
    layout()
    S['status'](d, 'idle', 'Choose a shader')
    press(d, 'select-all', 'All Displays')
    press(d, 'select-source', 'Magenta')
    press(d, 'apply', 'Apply wallpaper')
    def painted(label, out):
        F['pixels'](d, label+'-'+out, out, magenta, corners_only=out == MAIN)
    def child(count):
        rows = s.rows()
        require(len(rows) == count and all(not live(r['pid']) for r in rows[:-1]), f'extra or stale child: {rows}')
        r = rows[-1]
        require(live(r['pid']) and r['parent'] == app.pid and r['managed'] == '1'
                and r['args'][:-1] == ['--all-displays', '--no-audio'] and r['args'][-1].endswith('.glsl')
                and r['source'] == S['digest'](s.original), f'incorrect owned renderer or snapshot: {r}')
        fd = os.pidfd_open(r['pid'])
        s.stack.callback(os.close, fd)
        return r, fd
    for out in (MAIN, PEER):
        painted('seed', out)
    saved = s.verify_profile({'policy': 'all'}, s.original)
    check = S['no_writes'](s.dir, s.stack)
    first, fd = child(1)
    s.source.unlink()
    receipt(d, 'deleted original', path=str(s.source), source=first['source'])
    def unchanged(label):
        raw = s.profile.read_bytes()
        (d.logs / (label+'.toml')).write_bytes(raw)
        check()
        require(raw == saved and not s.source.exists(), 'profile changed or provenance returned: '+label)
        receipt(d, label, sha256=S['digest'](raw), profile_directory_mutations=0)
    sway(d, 'output', PEER, 'disable')
    topology(d, 'one-left', {MAIN})
    painted('survivor', MAIN)
    require(s.rows() == [first] and live(first['pid']), 'partial loss replaced the child')
    sway(d, 'output', MAIN, 'disable')
    topology(d, 'zero', set())
    until('old renderer retired', lambda: not live(first['pid']))
    require(s.rows() == [first] and app.poll() is None, 'unexpected relaunch or Settings exit at zero outputs')
    receipt(d, 'zero-target retirement', renderer=first['pid'], exit=renderer_exit(fd), controller=app.pid)
    unchanged('zero-profile')
    sway(d, 'output', MAIN, 'enable')
    topology(d, 'first-return', {MAIN})
    layout()
    # This is the All policy's complete waiting status, not the named status
    # ("Waiting for display: <name>. Reconnect it ...") or a target button.
    S['status'](d, 'all-policy-wait', 'Waiting for display. Connect a display, then Retry')
    F['pixels'](d, 'one-returned-bare', MAIN, bare[MAIN], corners_only=True)
    sway(d, 'output', PEER, 'enable')
    topology(d, 'both-return', {MAIN, PEER})
    S['status'](d, 'still-waiting', 'Waiting for display. Connect a display, then Retry')
    for out in (MAIN, PEER):
        F['pixels'](d, 'before-retry-'+out, out, bare[out], corners_only=out == MAIN)
    require(s.rows() == [first], 'automatic renderer launch before explicit Retry')
    unchanged('before-retry-profile')
    press(d, 'explicit-retry', 'Retry')
    for out in (MAIN, PEER):
        painted('retry', out)
    second, recovered_fd = child(2)
    require(first['pid'] != second['pid'], 'Retry did not create a new renderer')
    unchanged('retry-profile')
    press(d, 'quit', 'Quit Papertoy Desktop')
    until('Quit closed original controller and restored child', lambda: app.poll() == 0 and not F['toplevels'](d)
          and not live(second['pid']))
    receipt(d, 'explicit Quit', controller=app.pid, exit=app.returncode,
            renderer=second['pid'], renderer_exit=renderer_exit(recovered_fd))
    for out in (MAIN, PEER):
        F['pixels'](d, 'released-'+out, out, bare[out])
    unchanged('quit-profile')
    require(s.rows() == [first, second], 'unexpected launch after Retry')


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for key in ('renderer', 'companion', 'egl-vendor', 'vulkan-icd'):
        p.add_argument('--'+key, type=lambda s: Path(s).resolve(strict=True), required=key in ('renderer', 'companion'))
    p.add_argument('--evidence', type=Path, required=True)
    args = p.parse_args()
    args.with_tray = False
    logs = args.evidence.resolve()
    logs.mkdir(mode=0o700, parents=True, exist_ok=False)
    tmp = tempfile.TemporaryDirectory(prefix='pt-')
    root = Path(tmp.name)
    d = Desktop(root, logs, args)
    d.tracked = {}
    s = None
    try:
        with tmp, contextlib.ExitStack() as stack:
            files = {k:v for k,v in vars(args).items() if isinstance(v, Path) and k != 'evidence'}
            wrapped = args.renderer.with_name('.'+args.renderer.name+'-wrapped')
            if wrapped.is_file():
                files['renderer_elf'] = wrapped
            receipt(d, 'inputs', inputs={k:{'path':str(v),'sha256':S['digest'](v.read_bytes())} for k,v in files.items()}, runtime=str(root))
            F['start'](d, stack)
            conf = d.config / 'pipewire/pipewire.conf.d/99-synthetic.conf'
            conf.parent.mkdir(parents=True)
            conf.write_text('context.spa-libs = { audiotestsrc = audiotestsrc/libspa-audiotestsrc }')
            endpoints = A['private_audio'](d, stack)
            s = S['Session'](d, stack)
            with A['watch'](d, 'off', silent=True):
                exercise(s)
            require(A['devices'](d) == endpoints and A['default_is'](d,'Sink',A['A']) and A['default_is'](d,'Source',A['MIC']), 'audio devices/defaults changed')
            receipt(d, 'Off continuous graph verified', record_nodes=0, links=0, endpoints=endpoints)
    finally:
        stopped = {label:dict(pid=p.pid, exit=p.poll()) for label,p in d.tracked.items()}
        pids = [p.pid for p in d.tracked.values()] + ([r['pid'] for r in s.rows()] if s else [])
        for frame in [*logs.glob('*.ppm'), *logs.glob('*.pgm')]:
            with frame.open('rb') as source, gzip.open(str(frame)+'.gz', 'wb', compresslevel=1) as dest:
                shutil.copyfileobj(source, dest)
            frame.unlink()
        receipt(d, 'cleanup', services=stopped, surviving=[pid for pid in pids if live(pid)], runtime_removed=not root.exists())
        require(not any(map(live, pids)) and not root.exists(), 'private fixture survived cleanup')
    F['SHARED']['checkpoint']()
    receipt(d, 'PASS', case='All Displays loss and explicit Retry')


if __name__ == '__main__':
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, F['SHARED']['interrupt'])
    try:
        main()
    except (F['Failure'], A['Failure'], OSError, ValueError, sp.SubprocessError) as exc:
        F['SHARED']['checkpoint']()
        sys.exit(f'FAIL: {exc}')

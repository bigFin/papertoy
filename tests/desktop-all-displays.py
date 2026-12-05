#!/usr/bin/env python3
"""Rune All Displays Apply, second-surface save fence, and conflict rollback.

Real compositor, private synthetic playback graph, unmodified managed wire.
Use a fresh --evidence directory. The launcher shim journals before exec; only
its child sees the existing managed-all EGL interposer.
"""

import argparse
import contextlib
import fcntl
import gzip
import hashlib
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
import tomllib

S = runpy.run_path(str(Path(__file__).with_name('desktop-session.py')))
A = runpy.run_path(str(Path(__file__).with_name('audio-privacy.py')))
G = runpy.run_path(str(Path(__file__).with_name('managed-all.py')))
F, until, require, receipt, live = (S[k] for k in ('F', 'until', 'require', 'receipt', 'live'))
MAIN, PEER = S['DISPLAY'], S['PEER']
MONITOR = A['A'] + ':monitor'


def install_gate(d, stack, s):
    so = d.root / 'second.so'
    sp.run(['cc', '-shared', '-nostdlib', '-fPIC', '-x', 'c', '-', '-o', so],
           input=G['INTERPOSE'].encode(), check=True)
    notify, release = (d.root / n for n in ('notify', 'release'))
    fds = []
    for path in (notify, release):
        os.mkfifo(path, 0o600)
        fd = os.open(path, os.O_RDWR)
        stack.callback(os.close, fd)
        fds.append(fd)
    s.proxy.write_text(f'''#!{sys.executable}
import hashlib, json, os, sys
from pathlib import Path
with open({str(s.journal)!r}, 'a') as f:
    print(json.dumps(dict(pid=os.getpid(), parent=os.getppid(), args=sys.argv[1:], managed=os.getenv('PAPERTOY_MANAGED'), source=hashlib.sha256(Path(sys.argv[-1]).read_bytes()).hexdigest())), file=f)
for key, path in [('PT_NOTIFY', {str(notify)!r}), ('PT_RELEASE', {str(release)!r})]:
    fd=os.open(path,os.O_RDWR); os.set_inheritable(fd, True); os.environ[key]=str(fd)
fd=os.open({str(d.logs / 'renderer.log')!r}, os.O_WRONLY|os.O_CREAT|os.O_APPEND, 0o600)
os.dup2(fd,2); os.close(fd)
os.environ.update({F['renderer_env'](d)!r}, LD_PRELOAD={str(so)!r})
os.execv({str(d.args.renderer)!r}, [{str(d.args.renderer)!r}, *sys.argv[1:]])
''')
    rx, tx = fds

    def held(marker):
        require(select.select([rx], [], [], 6)[0] and os.read(rx, 1) == marker,
                f'missing held second distinct swap for {marker!r}')
        receipt(d, 'second distinct EGL surface held', marker=marker.decode())
    return held, lambda: os.write(tx, b'G')


def pixels(d, label, colors):
    for out, color in colors.items():
        F['pixels'](d, label + '-' + out, out, color, corners_only=(out == MAIN))


def split(d, label, want):
    def probe():
        colors = {out: tuple(F['frame'](d, out)[2][:3]) for out in (MAIN, PEER)}
        return colors if set(colors.values()) == set(want) else None
    colors = until(label, probe)
    pixels(d, label, colors)


def profile(d, s, rev, path):
    def check():
        if not s.profile.exists():
            return
        raw = s.profile.read_bytes()
        doc = tomllib.loads(raw.decode())
        if doc['revision'] != rev:
            return
        expected = dict(shader_source=path.read_bytes().decode(), shader_path=str(path),
                        selected_output={'policy': 'all'}, audio='system-playback')
        require(doc == dict(version=1, revision=rev, last_confirmed=expected), f'wrong profile: {doc}')
        return raw
    raw = until(f'exact All Displays revision {rev}', check)
    (d.logs / f'profile-{rev}.toml').write_bytes(raw)
    receipt(d, 'matched exact All Displays profile', revision=rev, sha256=S['digest'](raw))
    return raw


def competitor(s, saved):
    lock = os.open(s.dir, os.O_RDONLY)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        require(s.profile.read_bytes() == saved, 'unexpected competing base')
        winner = b'# competitor; preserve exact bytes\n' + saved.replace(b'revision = 2\n', b'revision = 3\n', 1)
        require(tomllib.loads(winner.decode())['revision'] == 3, 'wrong competing revision')
        with tempfile.NamedTemporaryFile(dir=s.dir, delete=False) as stage:
            stage.write(winner)
            stage.flush()
            os.fsync(stage.fileno())
        os.replace(stage.name, s.profile)
        os.fsync(lock)
        return winner
    finally:
        os.close(lock)


def recorders(d):
    graph = {n['id']: n for n in json.loads(d.run('pw-dump'))}
    return [(int(graph[int(p['client.id'])]['info']['props']['pipewire.sec.pid']), p['object.serial'])
            for n in graph.values() if (p := n.get('info', {}).get('props', {})).get('media.class') == 'Stream/Input/Audio']


def run(d, stack):
    F['sway'](d, 'output', PEER, 'mode', '1280x960', 'scale', '2', 'pos', '1280', '0')
    outputs = {o['name']: [o['scale'], o['rect']] for o in json.loads(d.run('swaymsg', '-rt', 'get_outputs')) if o['active']}
    require(outputs == {MAIN: [1, dict(x=0,y=0,width=1280,height=800)],
                        PEER: [2, dict(x=1280,y=0,width=640,height=480)]}, str(outputs))
    receipt(d, 'mixed scales and logical geometry', outputs=outputs)
    bare = {out: F['pixels'](d, 'bare-' + out, out) for out in outputs}
    require(len(set(bare.values())) == 1 and not set(bare.values()).intersection(F['COLORS'].values()), str(bare))
    magenta, cyan = F['COLORS']['Magenta'], F['COLORS']['Cyan']
    conf = d.config / 'pipewire/pipewire.conf.d/99-synthetic.conf'
    conf.parent.mkdir(parents=True)
    conf.write_text('context.spa-libs = { audiotestsrc = audiotestsrc/libspa-audiotestsrc }')
    receipt(d, 'private endpoints', devices=A['private_audio'](d, stack), remote=d.env['PIPEWIRE_RUNTIME_DIR'])
    s = S['Session'](d, stack)
    cyan_file = s.library / 'Cyan.glsl'
    cyan_file.write_bytes(s.cyan)
    held, release = install_gate(d, stack, s)
    with A['watch'](d, 'timeline', [MONITOR]):
        app = s.launch('controller', MAIN)
        S['status'](d, 'ready', 'Choose a shader')
        with contextlib.ExitStack() as watch:
            unchanged = S['no_writes'](s.dir, watch)
            # On the unselected button OCR can merge the two lowercase l's.
            # Only accept the standalone two-word control, not a status line.
            def policy_button():
                for mask in (False, True):
                    for line in F['read_ui'](d, 'policy', mask):
                        if [w['text'].casefold() for w in line] in (['all', 'displays'], ['al', 'displays']):
                            w = line[1]
                            return int(w['left'])+int(w['width'])//2, int(w['top'])+int(w['height'])//2
            point = until('visible All Displays button', policy_button)
            F['click'](d, *point)
            receipt(d, 'policy', control='All Displays', click=point)
            s.press('audio', 'System playback')
            s.press('seed', 'Magenta')
            require(not s.rows() and not s.profile.exists(), 'draft launched or persisted')
            s.press('apply-magenta', 'Apply wallpaper')
            held(b'M')
            split(d, 'startup-held', [magenta, bare[MAIN]])
            require(not s.profile.exists(), 'premature startup save')
            unchanged()
            release()
        pixels(d, 'seed-confirmed', dict.fromkeys(outputs, magenta))
        old = profile(d, s, 1, s.source)
        row, = s.rows()
        pid = row['pid']
        require(row['parent'] == app.pid and row['managed'] == '1' and row['source'] == S['digest'](s.original)
                and row['args'][:-1] == ['--all-displays', '--audio-reactive'] and row['args'][-1].endswith('.glsl'), str(row))
        elf = Path(f'/proc/{pid}/exe').resolve(strict=True)
        with elf.open('rb') as f:
            receipt(d, 'running renderer ELF', pid=pid, path=str(elf), sha256=hashlib.file_digest(f, 'sha256').hexdigest())
        A['linked'](d, MONITOR)
        recorder, = recorders(d)
        recpid, serial = recorder
        require(int(Path(f'/proc/{recpid}/stat').read_text().rsplit(')',1)[1].split()[1]) == pid,
                'recorder parent differs from renderer')

        def ownership(label):
            require(s.rows() == [row] and live(pid) and recorders(d) == [recorder], f'ownership changed: {label}')
            receipt(d, label, controller=app.pid, renderer=pid, recorder=recpid, serial=serial)

        ownership('seed ownership')
        with contextlib.ExitStack() as watch:
            unchanged = S['no_writes'](s.dir, watch)
            s.press('cyan', 'Cyan')
            s.press('apply-cyan', 'Apply wallpaper')
            held(b'C')
            split(d, 'cyan-held', [magenta, cyan])
            ownership('held ownership')
            require(s.profile.read_bytes() == old, 'revision 1 changed before second swap')
            unchanged()
            receipt(d, 'no directory writes before second swap', profile_sha256=S['digest'](old))
            release()
        pixels(d, 'all-cyan', dict.fromkeys(outputs, cyan))
        S['status'](d, 'cyan-confirmed', 'Confirmed Cyan')
        saved = profile(d, s, 2, cyan_file)
        require(b'[second-cyan-EGL-TRUE]' in (d.logs / 'renderer.log').read_bytes(), 'real second swap did not succeed')
        ownership('confirmed ownership')
        s.press('conflict-draft', 'Magenta')
        s.press('conflict-apply', 'Apply wallpaper')
        held(b'R')  # managed-all gates the second magenta surface following cyan.
        split(d, 'magenta-trial-held', [magenta, cyan])
        # Freeze only the private controller, not the renderer or Wayland, so
        # both trial frames are observable before its real save/rollback decision.
        os.kill(app.pid, signal.SIGSTOP)
        try:
            until('controller stopped', lambda: Path(f'/proc/{app.pid}/stat').read_text().rsplit(')', 1)[1].split()[0] == 'T')
            release()
            pixels(d, 'both-trial-magenta', dict.fromkeys(outputs, magenta))
            winner = competitor(s, saved)
            (d.logs / 'competitor.toml').write_bytes(winner)
            unchanged = S['no_writes'](s.dir, stack)
        finally:
            os.kill(app.pid, signal.SIGCONT)
        S['status'](d, 'conflict-restored', 'Previous wallpaper restored')
        pixels(d, 'both-rolled-back', dict.fromkeys(outputs, cyan))
        ownership('rollback ownership')
        s.quit('quit', app)
        until('playback helper and stream gone', lambda: not live(recpid) and not recorders(d))
        pixels(d, 'after-quit', bare)
        require(s.profile.read_bytes() == winner and s.rows() == [row], 'Quit or conflict clobbered winner/started another renderer')
        unchanged()
        receipt(d, 'competitor untouched through rollback and Quit', sha256=S['digest'](winner), controller_exit=app.returncode)
    events = (d.logs / 'timeline-nodes.log').read_text()
    streams = [event for event in re.split(r'(?m)^(?=added:|changed:|removed:)', events)
               if event.startswith('added:') and 'media.class = "Stream/Input/Audio"' in event]
    require(len(streams) == 1 and 'node.name = "pw-record"' in streams[0], f'wrong record node history: {streams}')
    receipt(d, 'fenced whole-session audio', streams=len(streams), monitor=MONITOR, channels=['FL','FR'])
    return [pid, recpid, app.pid]


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for key in ('renderer','companion','egl-vendor','vulkan-icd'):
        p.add_argument('--'+key, type=lambda arg: Path(arg).resolve(strict=True), required=key in ('renderer','companion'))
    p.add_argument('--evidence', type=Path, required=True)
    args = p.parse_args()
    args.with_tray = False
    logs = args.evidence.resolve()
    logs.mkdir(parents=True, exist_ok=False)
    try:
        with tempfile.TemporaryDirectory(prefix='pt-') as tmp, contextlib.ExitStack() as stack:
            d = F['Desktop'](Path(tmp), logs, args)
            receipt(d, 'inputs', runtime=tmp, inputs={k: {'path':str(v),'sha256':S['digest'](v.read_bytes())}
                    for k,v in vars(args).items() if isinstance(v,Path) and k != 'evidence'})
            F['start'](d, stack)
            owned = run(d, stack) + [p.pid for p in d.children.values()]
        F['SHARED']['checkpoint']()
        require(not Path(tmp).exists() and not any(map(live, owned)), 'fixture leaked')
        receipt(d, 'PASS: real Rune All Displays Apply and rollback', runtime_removed=True, stopped=owned)
    finally:
        for frame in sorted([*logs.glob('*.ppm'), *logs.glob('*.pgm')]):
            frame.with_suffix(frame.suffix + '.gz').write_bytes(gzip.compress(frame.read_bytes(), mtime=0))
            frame.unlink()


if __name__ == '__main__':
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, F['SHARED']['interrupt'])
    try:
        main()
    except (F['Failure'], A['Failure'], OSError, ValueError, sp.SubprocessError) as exc:
        F['SHARED']['checkpoint']()
        sys.exit(f'FAIL: {exc}')

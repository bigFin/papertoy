#!/usr/bin/env python3
"""Click Rune Settings through Off → playback → Off in a private synthetic PipeWire graph."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import re
import runpy
import signal
import subprocess as sp
import sys
import tempfile
import tomllib

S = runpy.run_path(str(Path(__file__).with_name('desktop-session.py')))
A = runpy.run_path(str(Path(__file__).with_name('audio-privacy.py')))
F, until, require, receipt, live = (S[k] for k in ('F', 'until', 'require', 'receipt', 'live'))
TARGET = S['PEER']
MONITOR = A['A'] + ':monitor'


def setup(d, stack):
    config = d.config / 'pipewire/pipewire.conf.d/99-synthetic.conf'
    config.parent.mkdir(parents=True)
    config.write_text('context.spa-libs = { audiotestsrc = audiotestsrc/libspa-audiotestsrc }')
    devices = A['private_audio'](d, stack)
    receipt(d, 'private endpoints', devices=devices, remote=d.env['PIPEWIRE_RUNTIME_DIR'],
            bus=d.env['DBUS_SESSION_BUS_ADDRESS'], config=d.env['XDG_CONFIG_HOME'])
    s = S['Session'](d, stack)

    # This proxy journals all arguments without changing the protocol or removing
    # flags. Only the real renderer opens Wayland and starts the real audio helper.
    s.proxy.write_text(f'''#!{sys.executable}
import json, os, sys
with open({str(s.journal)!r}, 'a') as journal:
    print(json.dumps(dict(pid=os.getpid(), parent=os.getppid(), managed=os.getenv('PAPERTOY_MANAGED'), args=sys.argv[1:])), file=journal)
os.environ.update({F['renderer_env'](d)!r})
os.execv({str(d.args.renderer)!r}, [{str(d.args.renderer)!r}, *sys.argv[1:]])
''')
    return s, devices


def run(d, stack):
    s, _ = setup(d, stack)
    cyan = s.library / 'Cyan.glsl'
    cyan.write_bytes(s.cyan)
    def child(count, flag):
        rows = s.rows()
        require(len(rows) == count, f'wrong renderer count: {rows}')
        row = rows[-1]
        require(row['args'][:-1] == [flag, '--output', TARGET] and row['args'][-1].endswith('.glsl')
                and row['managed'] == '1' and row['parent'] == app.pid, f'wrong managed launch: {row}')
        require(live(row['pid']) and not any(live(r['pid']) for r in rows[:-1]), f'wrong child lifetime: {rows}')
        return row['pid']
    def profile(rev, path, playback):
        def check():
            if not s.profile.exists():
                return
            raw = s.profile.read_bytes()
            doc = tomllib.loads(raw.decode())
            if doc['revision'] != rev:
                return
            expected = dict(shader_path=str(path), shader_source=path.read_bytes().decode(), selected_output=TARGET)
            if playback:
                expected['audio'] = 'system-playback'
            require(doc == dict(version=1, revision=rev, last_confirmed=expected), f'wrong saved profile: {doc}')
            return raw
        raw = until('exact confirmed profile', check)
        (d.logs / f'profile-{rev}.toml').write_bytes(raw)
        return raw
    def pixels(label, color):
        F['pixels'](d, label, TARGET, F['COLORS'][color])
    def no_recorder():
        return not any(n['info']['props'].get('media.class') == 'Stream/Input/Audio'
                       for n in json.loads(d.run('pw-dump', 'Node')))
    watch = A['watch']
    # One monitor covers every transition; nested, event-fenced watches prove
    # that neither Off interval opened even a transient stream.
    with watch(d, 'whole-session', [MONITOR]):
        with watch(d, 'initial-off', silent=True):
            app = s.launch('controller', TARGET)
            S['status'](d, 'idle', 'Choose a shader')
            s.press('choose-magenta', 'Magenta')
            s.press('apply-default', 'Apply wallpaper')
            pixels('off-wallpaper', 'Magenta')
            saved = profile(1, s.source, False)
            first = child(1, '--no-audio')
            s.press('choose-playback', 'System playback')
            require(s.profile.read_bytes() == saved and child(1, '--no-audio') == first, 'draft started capture')
        s.press('apply-playback', 'Apply wallpaper')
        A['linked'](d, MONITOR)
        pixels('playback-wallpaper', 'Magenta')
        profile(2, s.source, True)
        second = child(2, '--audio-reactive')
        s.press('choose-cyan', 'Cyan')
        s.press('shader-only', 'Apply wallpaper')
        pixels('playback-cyan', 'Cyan')
        saved = profile(3, cyan, True)
        require(child(2, '--audio-reactive') == second, 'shader Apply restarted playback')
        s.quit('quit-playback', app)
        until('recorder gone after Quit', no_recorder)
        app = s.launch('restored', TARGET)
        A['linked'](d, MONITOR)
        pixels('restored-cyan', 'Cyan')
        require(s.profile.read_bytes() == saved, 'playback restore rewrote profile')
        third = child(3, '--audio-reactive')
        s.press('restored-shader', 'Magenta')
        s.press('apply-restored-draft', 'Apply wallpaper')
        pixels('restored-magenta', 'Magenta')
        require(child(3, '--audio-reactive') == third, 'restored draft forgot playback')
        profile(4, s.source, True)
        # The short Off button can be grouped on the same OCR line as Audio.
        def off_point():
            for line in F['read_ui'](d, 'choose-off'):
                for w in line:
                    if w['text'].strip().casefold() == 'off':
                        return int(w['left']) + int(w['width'])//2, int(w['top']) + int(w['height'])//2
        point = until('rendered Off button', off_point)
        F['click'](d, *point)
        receipt(d, 'choose-off', control='Off', click=point)
        A['linked'](d, MONITOR)
        # A stalled helper cannot notice a broken stdout pipe. Off must stop it
        # deliberately rather than waiting for the next PCM write. Identify the
        # exact recorder from the private graph and verify renderer parentage.
        graph = {n['id']: n for n in json.loads(d.run('pw-dump'))}
        stream, = [n['info']['props'] for n in graph.values() if n.get('info', {}).get('props', {}).get('media.class') == 'Stream/Input/Audio']
        pid = int(graph[int(stream['client.id'])]['info']['props']['pipewire.sec.pid'])
        fd = os.pidfd_open(pid)
        stack.callback(os.close, fd)
        def state():
            return Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()
        require(int(state()[1]) == third, 'recorder does not belong to the managed renderer')
        signal.pidfd_send_signal(fd, signal.SIGSTOP)
        def cleanup_helper():
            with contextlib.suppress(ProcessLookupError):
                signal.pidfd_send_signal(fd, signal.SIGKILL)
        stack.callback(cleanup_helper)
        until('private recorder stopped', lambda: state()[0] == 'T')
        receipt(d, 'stalled owned recorder', renderer=third, recorder=pid)
        s.press('apply-off', 'Apply wallpaper')
        until('playback stream removed after Off', no_recorder)
        require(not live(pid), 'Off left the owned recorder alive')
        with watch(d, 'back-off', silent=True):
            saved = profile(5, s.source, False)
            child(4, '--no-audio')
            pixels('off-again', 'Magenta')
            s.quit('quit-off', app)
            app = s.launch('restored-off', TARGET)
            pixels('restored-off-wallpaper', 'Magenta')
            require(s.profile.read_bytes() == saved, 'restore rewrote profile')
            child(5, '--no-audio')
            s.quit('final-quit', app)
        # The nested watches have used their own fence names already. Fence
        # the outer subscriptions again with a globally unique event, including
        # both sides of the Off transition before the second quiet watch began.
        fence = 'end-of-desktop-audio'
        A['device'](d, fence, 'Sink', 1)
        nodes = d.logs / 'whole-session-nodes.log'
        links = d.logs / 'whole-session-links.log'
        until('whole-session completion fence', lambda: fence in nodes.read_text() and fence + ':monitor_' in links.read_text())
        added = [event for event in re.split(r'(?m)^(?=added:|changed:|removed:)', nodes.read_text())
                 if event.startswith('added:') and 'media.class = "Stream/Input/Audio"' in event]
        require(len(added) == 2 and all('node.name = "pw-record"' in event for event in added),
                f'expected only the two playback launches to open streams: {added}')
        receipt(d, 'only requested record nodes', added=len(added))
    return [r['pid'] for r in s.rows()]


def main(case=run, title='desktop audio'):
    p = argparse.ArgumentParser(description=__doc__)
    for k in ('renderer', 'companion', 'egl-vendor', 'vulkan-icd'):
        p.add_argument('--'+k, type=lambda s: Path(s).resolve(strict=True), required=k in ('renderer', 'companion'))
    p.add_argument('--evidence', type=Path, required=True)
    args = p.parse_args()
    args.with_tray = False
    logs = args.evidence.resolve()
    logs.mkdir(parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix='pt-') as tmp, contextlib.ExitStack() as stack:
        d = F['Desktop'](Path(tmp), logs, args)
        receipt(d, 'inputs', runtime=tmp, inputs={k:{'path':str(v), 'sha256':S['digest'](v.read_bytes())}
                for k,v in vars(args).items() if isinstance(v, Path) and k != 'evidence'})
        F['start'](d, stack)
        pids = case(d, stack) + [p.pid for p in d.children.values()]
    F['SHARED']['checkpoint']()
    require(not any(map(live, pids)) and not Path(tmp).exists(), 'fixture survived cleanup')
    receipt(d, 'PASS: ' + title, stopped=pids, runtime_removed=True)


if __name__ == '__main__':
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, F['SHARED']['interrupt'])
    try:
        main()
    except (F['Failure'], A['Failure'], OSError, ValueError, sp.SubprocessError) as e:
        F['SHARED']['checkpoint']()
        sys.exit(f'FAIL: {e}')

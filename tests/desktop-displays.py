#!/usr/bin/env python3
"""Native named-output, resolution and frame-cap handoff on private mixed-scale Sway."""
import argparse
import contextlib
import json

from pathlib import Path
import re
import runpy
import signal
import subprocess as sp
import sys
import tempfile
import tomllib

S = runpy.run_path(str(Path(__file__).with_name('desktop-session.py')))
F, until, require, receipt, sway, live = (S[k] for k in ('F', 'until', 'require', 'receipt', 'sway', 'live'))
MAIN, TARGET = S['DISPLAY'], S['PEER']


def run(d, stack):
    s = S['Session'](d, stack)
    rows = s.rows
    # Tee no protocol through a mock. Exec the exact binary, with Wayland
    # tracing confined to this renderer (never the UI, pointer or compositor).
    journal = s.proxy.with_suffix('.journal')
    s.proxy.rename(journal)
    s.proxy.write_text(f'''#!{sys.executable}
import os,sys
fd=os.open({str(d.logs)!r} + '/wl-' + str(os.getpid()) + '.log', os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
os.dup2(fd,2); os.close(fd)
os.environ['WAYLAND_DEBUG']='client'
os.execv({str(journal)!r},[{str(journal)!r},*sys.argv[1:]])
''')
    s.proxy.chmod(0o700)
    def outputs():
        return {o['name']: o for o in json.loads(d.run('swaymsg', '-rt', 'get_outputs')) if o['active']}
    def configure(name):
        # Keep the pointer's 1920x800 logical coordinate space unchanged.
        sway(d, 'output', name, 'mode', '1280x960', 'scale', '2', 'pos', '1280', '0', 'enable')
        until('mixed-scale exact mode', lambda: name in (o := outputs()) and o[MAIN]['scale'] == 1
              and o[name]['scale'] == 2 and o[name]['rect'] == {'x':1280,'y':0,'width':640,'height':480})
    configure(TARGET)
    bare = F['pixels'](d, 'bare-main', MAIN)
    cyan_path = s.library / 'Cyan.glsl'
    cyan_path.write_bytes(S['M']['checked_shader']('Cyan'))
    source = S['M']['checked_shader']('Magenta').replace(b'if (any', b'if (all(equal(iResolution.xy, vec2(1280,960)))) { fragColor=vec4(0,1,0,1); return; } if (any')
    s.source.write_bytes(source)

    def check_child(number, args):
        def checked():
            history = rows()
            if len(history) < number:
                return
            require(len(history) == number, f'extra renderer: {history}')
            row = history[-1]
            require(row['args'][:-1] == args and row['args'][-1].endswith('.glsl') and row['managed'] == '1', str(row))
            require(not any(live(r['pid']) for r in history[:-1]), 'superseded renderer still alive')
            return row['pid']
        return until('exact child argv', checked)
    def check_profile(revision, path, render):
        def checked():
            if not s.profile.exists():
                return
            raw = s.profile.read_bytes()
            p = tomllib.loads(raw.decode())
            if p['revision'] != revision:
                return
            want = dict(shader_path=str(path), shader_source=path.read_text(), selected_output=TARGET)
            if render:
                want['render'] = render
            require(p == dict(version=1, revision=revision, last_confirmed=want), f'wrong confirmation: {p}')
            return raw
        raw = until('exact saved preferences', checked)
        (d.logs / f'profile-{revision}.toml').write_bytes(raw)
        return raw
    def pixels(label, color):
        F['pixels'](d, label, TARGET, F['COLORS'][color])
        F['pixels'](d, label+'-only', MAIN, bare, corners_only=True)
    def buffer(pid, w, h, capped=False):
        trace = d.logs / f'wl-{pid}.log'
        def observed():
            text = trace.read_text(errors='replace')
            buffers = {bid:(int(x),int(y)) for bid,x,y in re.findall(r'create_buffer\(new id wl_buffer[#@](\d+), \d+, (\d+), (\d+),', text)}
            attached = re.findall(r'\.attach\(wl_buffer[#@](\d+)', text)
            # Native can attach a logical-size buffer before the compositor's
            # preferred scale arrives. Require the current attached buffer.
            if not attached or buffers.get(attached[-1]) != (w,h):
                return
            if capped:
                # On this client there is exactly one layer/surface. Take the
                # first steady stream of eight buffer attaches (not frame callbacks).
                # libwayland emits either elapsed milliseconds or HH:MM:SS.ffffff.
                def milliseconds(stamp):
                    hour, minute, second = stamp.split(':') if ':' in stamp else (None, None, stamp)
                    if hour is None:
                        return float(second)
                    return (int(hour) * 3600 + int(minute) * 60 + float(second)) * 1000
                times = [milliseconds(t) for t in re.findall(
                    r'\[\s*([\d:.]+)\].*-> wl_surface[#@]\d+\.attach\(wl_buffer', text)]
                if len(times) < 9:
                    return
                elapsed = times[8] - times[1]
                require(elapsed >= 7*120, f'8 FPS cap exceeded: {times[1:9]}')
                receipt(d, 'buffer pacing', pid=pid, intervals=7, elapsed_ms=elapsed)
                require(set(buffers.values()) == {(w,h)}, f'wrong custom buffer sizes: {buffers}')
            return True
        until('actual shm buffer and attach', observed)
        receipt(d, 'renderer buffer', pid=pid, size=[w,h])

    app = s.launch('controller', MAIN)
    S['status'](d,'ready','Choose a shader')
    s.press('display-settings', 'Settings')
    s.press('target', TARGET)
    s.press('first-library', 'Library')
    s.press('magenta', 'Magenta')
    s.press('apply-native', 'Apply wallpaper')
    pixels('native', 'sentinel')
    normal = ['--no-audio', '--output', TARGET]
    first = check_child(1, normal)
    buffer(first, 1280, 960)
    legacy = check_profile(1, s.source, None)
    s.press('render-settings', 'Settings')
    s.press('choose-custom', 'Custom')
    # Empty custom input is not an instruction to stop or reset the old renderer.
    s.press('invalid-apply', 'Apply wallpaper')
    S['status'](d, 'invalid-size', 'Enter a render size')
    require(s.profile.read_bytes() == legacy and live(first) and len(rows()) == 1, 'invalid size changed renderer/profile')
    def enter(label, mode, value):
        def locate():
            for mask in (False,True):
                for line in F['read_ui'](d,label,mask):
                    words = [w['text'].casefold() for w in line]
                    want = mode.split()
                    for i,w in enumerate(line):
                        if words[i:i+len(want)] == want:
                            end = line[i+len(want)-1]
                            # Both fields sit to the right of their mode button.
                            return int(end['left'])+int(end['width'])+50,int(w['top'])+int(w['height'])//2
        point = until('visible mode '+mode,locate)
        F['click'](d,*point)
        # wtype creates a virtual keyboard per process; wait for the seat's
        # keyboard enter before sending the first (sometimes only) digit.
        d.run('wtype','-s','350','-d','80',value,'-s','120')
        receipt(d,label,mode=mode,value=value,click=point)
    enter('enter-size','custom','321x181')
    s.press('cap', 'FPS cap')
    enter('enter-fps','fps cap','8')
    s.press('apply-custom', 'Apply wallpaper')
    pixels('custom', 'Magenta')
    custom = [*normal, '--resolution', '321x181', '--frame-rate', '8']
    second = check_child(2, custom)
    buffer(second,321,181,capped=True)
    prefs = dict(resolution=[321,181], fps_cap=8)
    check_profile(2,s.source,prefs)
    s.press('swap-library', 'Library')
    s.press('cyan','Cyan')
    s.press('swap','Apply wallpaper')
    pixels('swapped', 'Cyan')
    saved = check_profile(3,cyan_path,prefs)
    require(check_child(2, custom) == second and live(second), 'shader-only Apply restarted')
    # A restarted renderer can fail after the previous child is gone. Never
    # report preservation of that surface or advance the known-good revision.
    s.press('uncap-settings', 'Settings')
    s.press('uncap', 'Display rate')
    cyan_path.write_text('invalid shader!')
    s.press('restart-invalid','Apply wallpaper')
    S['status'](d, 'stopped', 'Renderer stopped')
    dead = check_child(3, custom[:-2])
    require(not live(dead) and s.profile.read_bytes() == saved, 'failed restart changed saved profile')
    s.press('retry','Retry')
    pixels('restored-after-failure','Cyan')
    check_child(4,custom)
    require(saved == s.profile.read_bytes(), 'Retry wrote the file')
    # The wallpaper uses the saved cap after Retry, but the unapplied
    # Display rate choice is still in the draft. Don't touch the controls
    # before applying the still-invalid file again.
    s.press('apply-retained-draft','Apply wallpaper')
    S['status'](d, 'retained-draft-stopped', 'Renderer stopped')
    dead = check_child(5,custom[:-2])
    require(not live(dead) and s.profile.read_bytes() == saved, 'retry discarded the draft or changed the saved profile')
    s.press('retry-retained-draft','Retry')
    pixels('restored-after-retained-draft','Cyan')
    check_child(6,custom)
    require(saved == s.profile.read_bytes(), 'second Retry wrote the file')
    s.quit('quit',app)
    # Model a renamed connector: a different name at identical geometry must
    # never inherit this assignment. Sway headless does not rename in place.
    sway(d, 'output', TARGET, 'disable')
    sway(d, 'create_output')
    replacement = 'HEADLESS-3'
    configure(replacement)
    require(set(outputs()) == {MAIN,replacement}, 'unexpected output topology')
    # The UI OCR helpers capture MAIN even when the renderer targets a peer.
    app = s.launch('absent-on-restart', MAIN)
    S['status'](d, 'missing', f'for display: {TARGET}')
    absent = check_child(7,custom)
    require(not live(absent) and saved == s.profile.read_bytes(), 'missing saved target was confirmed')
    F['pixels'](d, 'replacement-bare', replacement, bare)
    F['pixels'](d, 'main-bare', MAIN, bare, corners_only=True)
    sway(d,'output',replacement,'disable')
    configure(TARGET)
    s.press('retry-original','Retry')
    pixels('exact-restore','Cyan')
    final = check_child(8,custom)
    buffer(final,321,181,capped=True)
    # Applying another shader, without touching the restored controls, must
    # use the saved draft preferences, not native/display-rate defaults.
    s.press('restored-draft','Magenta')
    s.press('apply-restored-draft','Apply wallpaper')
    pixels('restored-draft-magenta','Magenta')
    require(check_child(8,custom) == final and live(final), 'restored fields did not match running renderer')
    check_profile(4,s.source,prefs)
    s.quit('final-quit',app)
    return [r['pid'] for r in rows()]


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for k in ('renderer','companion','egl-vendor','vulkan-icd'):
        p.add_argument('--'+k,type=lambda s: Path(s).resolve(strict=True),required=k in ('renderer','companion'))
    p.add_argument('--evidence',type=Path,required=True)
    args = p.parse_args()
    args.with_tray = False
    logs = args.evidence.resolve()
    logs.mkdir(parents=True,exist_ok=False)
    with tempfile.TemporaryDirectory(prefix='pt-') as tmp, contextlib.ExitStack() as stack:
        d = F['Desktop'](Path(tmp),logs,args)
        receipt(d,'inputs', runtime=tmp, inputs={k:{'path':str(v),'sha256':S['digest'](v.read_bytes())} for k,v in vars(args).items() if isinstance(v,Path) and k!='evidence'})
        F['start'](d, stack)
        pids = [p.pid for p in d.children.values()] + run(d, stack)
    F['SHARED']['checkpoint']()
    require(not any(map(live,pids)) and not Path(tmp).exists(),'fixture survived cleanup')
    receipt(d,'PASS: display preferences',stopped=pids,runtime_removed=True)


if __name__ == '__main__':
    for sig in (signal.SIGINT,signal.SIGTERM):
        signal.signal(sig,F['SHARED']['interrupt'])
    try:
        main()
    except (F['Failure'], OSError, ValueError, sp.SubprocessError) as e:
        F['SHARED']['checkpoint']()
        sys.exit(f'FAIL: {e}')

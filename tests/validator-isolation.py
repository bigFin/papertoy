#!/usr/bin/env python3
"""Trace the opt-in, namespace-wrapped Mesa helper, not a wallpaper process."""
import argparse
import json
from pathlib import Path
import re
import subprocess

p = argparse.ArgumentParser(description=__doc__)
p.add_argument('helper', type=Path)
p.add_argument('evidence', type=Path)
a = p.parse_args()
a.evidence.mkdir(parents=True, exist_ok=False)
good = (Path(__file__).resolve().parents[1]/'desktop/companion/src/new-shader.glsl').read_bytes()
for label, source, code in [('good', good, 0), ('bad', good.replace(b'0.6', b'unknownColor'), 2),
                            ('preview', good, 0)]:
    mode = 'preview' if label == 'preview' else 'validate'
    trace = a.evidence/(label+'.trace')
    result = subprocess.run(['strace','-f','-qq','-s','256','-e','trace=connect,openat,execve',
                              '-o', trace, a.helper.resolve(),f'--{mode}-glsl'], input=source,
                            stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=8)
    (a.evidence/(label+'.stderr')).write_bytes(result.stderr)
    rows = trace.read_text().splitlines()
    connects = [x for x in rows if 'connect(' in x]
    devices = [x for x in rows if re.search(r'openat\(.*"/dev/(?:snd|dri|nvidia)',x)]
    assert result.returncode == code and f'papertoy-{mode}/1: llvmpipe'.encode() in result.stderr, result.stderr
    if mode == 'preview':
        header = b'papertoy-preview/1 384 216 rgba8\n'
        assert result.stdout.startswith(header) and len(result.stdout) == len(header) + 384 * 216 * 4
    else:
        assert not result.stdout
    # glibc can check for the absent name-service socket. Reject all other
    # connection attempts, and require Mesa's render-device probe to fail.
    nscd_probes = [x for x in connects if re.fullmatch(
        r'\d+\s+connect\(\d+, \{sa_family=AF_UNIX, sun_path="/var/run/nscd/socket"\}, \d+\)'
        r'\s+= -1 ENOENT \(No such file or directory\)', x)]
    assert connects == nscd_probes and all('"/dev/dri"' in x and '= -1 ENOENT' in x for x in devices), (connects,devices)
    if code: assert b'1:3' in result.stderr and b'unknownColor' in result.stderr
    print(json.dumps(dict(case=label,exit=code,desktop_or_network_connect_attempts=0,absent_nscd_probes=len(nscd_probes),device_opens=0,absent_dri_probes=len(devices),backend='llvmpipe')))

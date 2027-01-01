from pathlib import Path
root=Path(__file__).resolve().parent
s='''#!/bin/bash
set -euo pipefail
[[ $EUID == 0 ]] || { echo 'Run with sudo bash';exit 1; }
umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
'''
for name in ('public.py','radar_api.py','private-exit.sh'):
    s+='cat >'+name+" <<'RADAR_END'\n"+(root/name).read_text()+'RADAR_END\n'
s+='install -m 700 private-exit.sh /usr/local/sbin/sohrabi-private\n'
(root/'Sohrabi-Public-2.4.0.sh').write_text(s+(root/'public-install.sh').read_text())

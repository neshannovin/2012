from pathlib import Path
root=Path(__file__).resolve().parent
s='''#!/bin/bash
set -euo pipefail
[[ $EUID == 0 ]] || { echo 'Use sudo bash'; exit 1; }
umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
'''
for name in ('reader.py','radar_api.py','view-pair.sh'):
    s+='cat >'+name+" <<'RADAR_END'\n"+(root/name).read_text()+'RADAR_END\n'
(root/'Sohrabi-Live-2.3.1.sh').write_text(s+(root/'view-install.sh').read_text())

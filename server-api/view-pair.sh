#!/bin/bash
set -euo pipefail
[[ $EUID == 0 && ${1:-} =~ ^[a-zA-Z0-9.-]+$ && ${2:-22} =~ ^[0-9]{1,5}$ ]] || { echo 'sudo sohrabi-view HOST [PORT]'; exit 1; }
cd /etc/sohrabi-api
fp=$(ssh-keygen -E sha256 -lf /etc/ssh/ssh_host_ed25519_key.pub | awk '{print $2}')
seed=$(python3 - <<'PY'
import base64,struct,pathlib
def field(buf):
    size=struct.unpack('>I',buf[:4])[0]
    return buf[4:4+size],buf[4+size:]
raw=base64.b64decode(''.join(pathlib.Path('view').read_text().splitlines()[1:-1]))
assert raw.startswith(b'openssh-key-v1\0')
buf=raw[15:]
for _ in range(3): _,buf=field(buf)
pub,buf=field(buf[4:])
priv,_=field(buf)
kind,rest=field(priv[8:])
public,rest=field(rest)
secret,_=field(rest)
assert kind==b'ssh-ed25519' and len(secret)==64 and secret[32:]==public
print(secret[:32].hex())
PY
)
code="SR2|$1|${2:-22}|$fp|$seed|$(cat token)"
echo 'PRIVATE - APP ONLY'
echo "$code"
if command -v qrencode >/dev/null; then printf '%s' "$code" | qrencode -t ANSIUTF8; fi

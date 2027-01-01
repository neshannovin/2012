#!/bin/bash
set -euo pipefail
umask 077
host=${1:-}
port=${2:-22}
[[ $host =~ ^[a-zA-Z0-9.-]+$ && $port =~ ^[0-9]{1,5}$ ]] && ((port>0 && port<=65535)) || { echo 'Usage: sudo bash Sohrabi-Live-2.3.1.sh PUBLIC_IP [SSH_PORT] [--rotate]'; exit 1; }
systemctl is-active --quiet sohrabi-radar
systemctl is-active --quiet sohrabi-api
/opt/sohrabi-radar/budget-check
test -s /etc/ssh/ssh_host_ed25519_key.pub
d=/etc/sohrabi-api
home=/var/lib/sohrabi-view
test -s "$d/token"
test -s "$d/cert"
if ! id sohrabiview >/dev/null 2>&1; then
  test ! -e "$home"
  useradd --system --user-group --no-create-home -d "$home" -s /bin/sh -p '*' sohrabiview
fi
[[ $(getent passwd sohrabiview | cut -d: -f6) == "$home" ]]
install -d -m 755 -o root -g root "$home" "$home/.ssh"
if [[ ! -s "$d/view" || ${3:-} == --rotate ]]; then
  ssh-keygen -q -t ed25519 -N '' -C radar-reader -f "$work/new"
  install -m 600 "$work/new" "$d/view"
fi
echo "restrict,command=\"/usr/bin/python3 -IB /opt/sohrabi-radar/reader.py\" $(ssh-keygen -y -f "$d/view")" > "$work/auth"
install -m 644 "$work/auth" "$home/.ssh/authorized_keys"
install -m 644 "$d/cert" /opt/sohrabi-radar/view.crt
install -m 644 reader.py /opt/sohrabi-radar/reader.py
install -m 755 view-pair.sh /usr/local/sbin/sohrabi-view
api=/opt/sohrabi-radar/radar_api.py
cp "$api" "$work/old"
install -m 644 radar_api.py "$api"
systemctl restart sohrabi-api
sleep 2
if ! systemctl is-active --quiet sohrabi-api; then
  install -m 644 "$work/old" "$api"
  systemctl restart sohrabi-api
  echo 'API upgrade failed. Previous version restored.'
  exit 1
fi
awk '{print "live-local",$1,$2}' /etc/ssh/ssh_host_ed25519_key.pub > "$work/known"
printf '{"token":"%s"}\n' "$(cat "$d/token")" |
ssh -T -F /dev/null -p "$port" -o ConnectTimeout=8 -o BatchMode=yes -o IdentitiesOnly=yes -o HostKeyAlias=live-local -o HostKeyAlgorithms=ssh-ed25519 -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$work/known" -i "$d/view" sohrabiview@127.0.0.1 radar-read |
python3 -c 'import sys,json
r=json.load(sys.stdin)
if r["status"]!=200: raise SystemExit("API status "+str(r["status"]))
d=r["data"]
print("LIVE OK | feeds",len(d["Sources"]),"| verified",len(d["Best"]),"| pending",d["Pending"])'
/usr/local/sbin/sohrabi-view "$host" "$port"

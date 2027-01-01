#!/bin/bash
set -euo pipefail
[[ $EUID == 0 ]] || exit 1
systemctl is-active --quiet sohrabi-radar
/opt/sohrabi-radar/budget-check
echo '365a055cfbe1f45caa66d9562e00f0a69e8f0ecb88b7189c316d83f77aa2d575  /etc/sohrabi-radar/catalog.txt' | sha256sum -c -
if [[ ${1:-} != --origin ]] && ! command -v cloudflared >/dev/null; then
  apt-get update -qq
  apt-get install -y --no-install-recommends cloudflared
fi
install -d -m 755 /opt/sohrabi-public
install -m 644 public.py radar_api.py /opt/sohrabi-public/
cat >/etc/systemd/system/sohrabi-public.service <<'UNIT'
[Unit]
Description=Sohrabi public results only
After=sohrabi-radar.service
[Service]
User=sohrabiradar
Group=sohrabiradar
Slice=sohrabiradar.slice
ExecStartPre=/opt/sohrabi-radar/budget-check
ExecStart=/usr/bin/python3 -EBs /opt/sohrabi-public/public.py
Restart=on-failure
RestartSec=20
CPUQuota=5%
MemoryMax=96M
MemorySwapMax=0
TasksMax=10
Nice=15
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ProtectControlGroups=yes
CapabilityBoundingSet=
InaccessiblePaths=-/etc/sohrabi-api
RestrictAddressFamilies=AF_INET AF_UNIX
[Install]
WantedBy=multi-user.target
UNIT
chmod 644 /etc/systemd/system/sohrabi-public.service
systemctl daemon-reload
systemctl enable sohrabi-public
systemctl restart sohrabi-public
ready=0
for i in {1..90}; do
  if curl -fs --max-time 3 --compressed http://127.0.0.1:18443/v1/best | python3 -c 'import json,sys;d=json.load(sys.stdin); print("PUBLIC OK | feeds:",len(d["Sources"]),"| routes:",len(d["Best"]))' 2>/dev/null; then ready=1;break; fi
  sleep 2
done
[[ $ready == 1 ]] || { echo 'No fresh report. Check sudo sohrabi-report --status and retry.';exit 1; }
if [[ ${1:-} == --origin ]]; then
  systemctl disable --now sohrabi-preview.service 2>/dev/null || true
  echo 'Use your stable HTTPS tunnel to http://127.0.0.1:18443'
  exit 0
fi
cat >/etc/systemd/system/sohrabi-preview.service <<UNIT
[Unit]
Description=Sohrabi preview HTTPS
After=network-online.target sohrabi-public.service
[Service]
DynamicUser=yes
Slice=sohrabiradar.slice
Environment=GOMAXPROCS=1 GOMEMLIMIT=56MiB
ExecStart=$(command -v cloudflared) tunnel --no-autoupdate --url http://127.0.0.1:18443
Restart=always
RestartSec=20
CPUQuota=6%
MemoryMax=90M
MemorySwapMax=0
TasksMax=18
ProtectHome=yes
NoNewPrivileges=yes
PrivateTmp=yes
[Install]
WantedBy=multi-user.target
UNIT
chmod 644 /etc/systemd/system/sohrabi-preview.service
cat >/usr/local/sbin/sohrabi-host <<'HOST'
#!/bin/bash
set -euo pipefail
id=$(systemctl show -p InvocationID --value sohrabi-preview)
[[ -n $id ]]
journalctl "_SYSTEMD_INVOCATION_ID=$id" -o cat --no-pager | grep -Eo 'https://[a-z0-9-]+\.trycloudflare\.com' | tail -1 | cut -d/ -f3
HOST
chmod 755 /usr/local/sbin/sohrabi-host
systemctl daemon-reload
systemctl enable --now sohrabi-preview
for i in {1..50}; do
  host=$(/usr/local/sbin/sohrabi-host || true)
  if [[ -n $host ]] && curl -fs --compressed --max-time 7 "https://$host/v1/best" | python3 -c 'import sys,json;assert "Best" in json.load(sys.stdin)' 2>/dev/null; then
    echo "HTTPS OK | server-url.txt"
    echo "$host"
    exit 0
  fi
  sleep 2
done
echo 'HTTPS not verified. Check sudo journalctl -u sohrabi-preview -n 20'
exit 1

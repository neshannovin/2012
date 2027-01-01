#!/bin/bash
# Optional. Dedicated web-only SSH identity, never distributed with the app.
set -euo pipefail
umask 077
[[ $EUID == 0 ]] || exit 1
dir=/etc/sohrabi-exit
if [[ ${1:-} == --disable ]]; then
  systemctl disable --now sohrabi-exit-guard.service
  pkill -u sohrabiexit -x sshd || true
  pkill -u sohrabiexit -x sshd-session || true
  exit
fi
host=${1:-}
port=${2:-22}
[[ $host =~ ^[a-zA-Z0-9.-]+$ && $port =~ ^[0-9]{1,5}$ ]] && ((port>0 && port<=65535)) || { echo 'Supply public host and SSH port'; exit 1; }
systemctl is-active --quiet ssh.service
command -v nft >/dev/null
/usr/sbin/sshd -t
test -s /etc/ssh/ssh_host_ed25519_key.pub
install -d -m 700 "$dir"
if ! id sohrabiexit &>/dev/null; then
  useradd --system --user-group --no-create-home --home-dir /var/empty/sohrabiexit --shell /usr/sbin/nologin -p '*' sohrabiexit
  touch "$dir/owned"
fi
[[ -f "$dir/owned" && $(getent passwd sohrabiexit|cut -d: -f7) == /usr/sbin/nologin ]] || exit 1
uid=$(id -u sohrabiexit)
cat > "$dir/rules" <<RULES
table inet sohrabi_exit {
 chain guard {
   type filter hook output priority filter; policy accept;
   meta skuid != $uid return
   ct direction reply return
   ip daddr 127.0.0.53 udp dport 53 return
   fib daddr type local reject
   meta nfproto ipv6 reject
   ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/3 } reject
   tcp dport { 80, 443 } return
   reject
 }
}
RULES
nft -c -f "$dir/rules" 2>/dev/null || {
  nft list table inet sohrabi_exit >/dev/null
  sed 's/table inet sohrabi_exit {/table inet sohrabi_check {/' "$dir/rules" | nft -c -f -
}
if [[ ! -s "$dir/client" || ${3:-} == --rotate ]]; then
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  ssh-keygen -q -t ed25519 -N '' -C sohrabi-private -f "$work/client"
  install -m 600 "$work/client" "$dir/client"
fi
echo "restrict,port-forwarding,command=\"/usr/sbin/nologin\" $(ssh-keygen -y -f "$dir/client")" > "$dir/key"
cat >/etc/systemd/system/sohrabi-exit-guard.service <<'UNIT'
[Unit]
Description=Private SSH exit destination limits
After=nftables.service
[Service]
Type=oneshot
RemainAfterExit=yes
RuntimeDirectory=sohrabi-exit
RuntimeDirectoryMode=0755
ExecStartPre=-/usr/sbin/nft delete table inet sohrabi_exit
ExecStart=/usr/sbin/nft -f /etc/sohrabi-exit/rules
ExecStartPost=/usr/bin/install -m 644 /etc/sohrabi-exit/key /run/sohrabi-exit/authorized_keys
ExecStop=/usr/bin/rm -f /run/sohrabi-exit/authorized_keys
[Install]
WantedBy=multi-user.target
UNIT
chmod 644 /etc/systemd/system/sohrabi-exit-guard.service
config=/etc/ssh/sshd_config
candidate=$(mktemp "$dir/check.XXXXXX")
cp "$config" "$candidate"
if ! grep -q '^# Sohrabi private exit 2.4$' "$config"; then
cat >>"$candidate" <<'CONF'

# Sohrabi private exit 2.4
Match User sohrabiexit
    AuthorizedKeysFile /run/sohrabi-exit/authorized_keys
    AuthenticationMethods publickey
    AllowTcpForwarding local
    PermitOpen *:80 *:443
    PermitListen none
    AllowStreamLocalForwarding no
    PermitTTY no
    AllowAgentForwarding no
    PermitTunnel no
    PermitUserRC no
    X11Forwarding no
    MaxSessions 0
    ForceCommand /usr/sbin/nologin
CONF
fi
/usr/sbin/sshd -t -f "$candidate"
settings=$(/usr/sbin/sshd -T -f "$candidate" -C user=sohrabiexit,host=localhost,addr=127.0.0.1)
for option in 'allowtcpforwarding local' 'maxsessions 0' 'permitopen *:80 *:443' 'authorizedkeysfile /run/sohrabi-exit/authorized_keys' 'allowstreamlocalforwarding no'; do
  grep -Fxq "$option" <<<"$settings" || { echo "SSH policy mismatch: $option";exit 1; }
done
if ! cmp -s "$candidate" "$config"; then
  cp -p "$config" "$dir/before"
  cat "$candidate" > "$config"
  if ! /usr/sbin/sshd -t || ! systemctl reload ssh.service; then
    cat "$dir/before" > "$config"
    systemctl reload ssh.service
    exit 1
  fi
fi
rm -f "$candidate"
systemctl daemon-reload
systemctl enable sohrabi-exit-guard.service
systemctl restart sohrabi-exit-guard.service
pin=$(awk '{print $2}' /etc/ssh/ssh_host_ed25519_key.pub | tr '+/' '-_' | tr -d '=')
secret=$(base64 -w0 "$dir/client" | tr '+/' '-_' | tr -d '=')
pass="sohrabissh://$host:$port?pin=$pin&key=$secret"
echo 'PRIVATE ONLY - do not share, commit or screenshot'
echo "$pass"
if command -v qrencode >/dev/null; then printf '%s' "$pass" | qrencode -t ANSIUTF8; fi

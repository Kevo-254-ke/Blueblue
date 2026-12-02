#!/bin/bash

set -u

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info() { printf '%b[INFO]%b %s\n' "$YELLOW" "$NC" "$*"; }
ok()   { printf '%b[OK]%b %s\n' "$GREEN" "$NC" "$*"; }
warn() { printf '%b[WARN]%b %s\n' "$YELLOW" "$NC" "$*"; }
err()  { printf '%b[ERR]%b %s\n' "$RED" "$NC" "$*" >&2; }

usage() {
  cat <<'EOF'
Usage: ./uninstall.sh [--yes] [--purge-packages] [--keep-packages]

Safely reverses the Blueblue/setup.sh installation: stops/removes services,
cron jobs, installed scripts, and Blueblue config/data. Optionally purges
stack-related apt packages.

Options:
  --yes             Skip confirmation prompt.
  --purge-packages  Purge stack-related apt packages (default).
  --keep-packages   Do not purge apt packages; only remove Blueblue files/services.
  -h, --help        Show this help.

Notes:
  - This cannot fully undo apt upgrade/dist-upgrade or all shared system tweaks.
  - It backs up modified system files before editing them.
  - Review /etc/ssh/sshd_config after uninstall if you need custom SSH settings.
EOF
}

YES=0
PURGE_PACKAGES=1
for arg in "$@"; do
  case "$arg" in
    --yes) YES=1 ;;
    --purge-packages) PURGE_PACKAGES=1 ;;
    --keep-packages) PURGE_PACKAGES=0 ;;
    -h|--help) usage; exit 0 ;;
    *) err "Unknown argument: $arg"; usage; exit 1 ;;
  esac
done

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  err "Please run as root."
  exit 1
fi

if ! command -v apt-get >/dev/null 2>&1; then
  err "This uninstall script supports Debian/Ubuntu systems with apt-get."
  exit 1
fi

if [ "$YES" -ne 1 ]; then
  echo "This will remove Blueblue-installed services, configs, cron jobs, and scripts."
  if [ "$PURGE_PACKAGES" -eq 1 ]; then
    echo "It will also purge stack-related packages: nginx, dropbear, stunnel4, fail2ban, vnstat, rclone, wondershaper, chrony, certbot."
  else
    echo "APT packages will be kept."
  fi
  read -r -p "Continue? [y/N]: " ans
  case "${ans:-}" in
    y|Y|yes|YES) ;;
    *) echo "Canceled."; exit 1 ;;
  esac
fi

export DEBIAN_FRONTEND=noninteractive
APT_GET=(apt-get -o DPkg::Lock::Timeout=600)
BACKUP_DIR="/root/.blueblue-uninstall-backup-$(date +%Y%m%d%H%M%S)"
mkdir -p "$BACKUP_DIR"

backup_file() {
  local src="$1"
  if [ -f "$src" ]; then
    mkdir -p "$BACKUP_DIR$(dirname "$src")"
    cp -a "$src" "$BACKUP_DIR$src"
    ok "Backed up $src"
  fi
}

remove_path() {
  local path="$1"
  if [ -e "$path" ] || [ -L "$path" ]; then
    rm -rf -- "$path"
    ok "Removed $path"
  fi
}

remove_line_exact() {
  local file="$1" line="$2"
  [ -f "$file" ] || return 0
  if grep -Fxq "$line" "$file"; then
    local tmp
    tmp=$(mktemp)
    grep -Fvx "$line" "$file" > "$tmp"
    cat "$tmp" > "$file"
    rm -f "$tmp"
  fi
}

info "Stopping and disabling Blueblue services"
SERVICES=(xray nginx ws-stunnel stunnel5 rc-local ssh-ws vnstat)
for svc in "${SERVICES[@]}"; do
  systemctl stop "$svc" >/dev/null 2>&1 || true
  systemctl disable "$svc" >/dev/null 2>&1 || true
done
pkill -x badvpn-udpgw >/dev/null 2>&1 || true
pkill -f 'badvpn-udpgw --listen-addr 127.0.0.1:7[123]00' >/dev/null 2>&1 || true
if command -v screen >/dev/null 2>&1; then
  while read -r s; do
    [ -n "$s" ] || continue
    screen -S "$s" -X quit >/dev/null 2>&1 || true
  done < <(screen -ls 2>/dev/null | awk '/badvpn/{print $1}')
fi
ok "Services stopped/disabled where present"

info "Removing systemd units and init scripts"
remove_path /etc/systemd/system/xray.service
remove_path /etc/systemd/system/xray.service.d
remove_path /etc/systemd/system/xray@.service
remove_path /etc/systemd/system/ws-stunnel.service
remove_path /etc/systemd/system/stunnel5.service
remove_path /etc/systemd/system/rc-local.service
remove_path /etc/systemd/system/ssh-ws.service
remove_path /etc/init.d/stunnel5
systemctl daemon-reload >/dev/null 2>&1 || true
systemctl reset-failed >/dev/null 2>&1 || true
ok "Systemd/init cleanup done"

info "Removing cron jobs created by setup"
remove_path /etc/cron.d/xp_otm
remove_path /etc/cron.d/cl_otm
remove_path /etc/cron.d/cleaner
remove_path /etc/cron.d/re_otm
if [ -f /etc/crontab ]; then
  backup_file /etc/crontab
  sed -i -E '/^[[:space:]]*0[[:space:]]+(0|1|2|3|4|5|6|7|23)[[:space:]]+\*[[:space:]]+\*[[:space:]]+\*?[[:space:]]*root[[:space:]]+(\/usr\/bin\/)?(xp|delete|cleaner|reboot|backup)$/d' /etc/crontab
  sed -i -E '/^[[:space:]]*5[[:space:]]+23[[:space:]]+\*[[:space:]]+\*[[:space:]]+\*?[[:space:]]*root[[:space:]]+\/usr\/bin\/backup$/d' /etc/crontab
  sed -i -E '/^[[:space:]]*\*[[:space:]]+\*[[:space:]]+\*[[:space:]]+\*[[:space:]]+\*?[[:space:]]*root[[:space:]]+\/usr\/bin\/xp$/d' /etc/crontab
fi
# Clean root crontab entries added by installers
if command -v crontab >/dev/null 2>&1; then
  crontab -l 2>/dev/null | grep -v '/usr/local/bin/ssl_renew.sh' | grep -v '/root/.acme.sh/acme.sh --cron' | crontab - 2>/dev/null || true
fi
systemctl restart cron >/dev/null 2>&1 || systemctl restart crond >/dev/null 2>&1 || true

info "Removing installed command scripts"
BINARIES=(
  /usr/bin/add-ws /usr/bin/add-ssws /usr/bin/add-socks /usr/bin/add-vless
  /usr/bin/add-tr /usr/bin/add-trgo /usr/bin/autoreboot /usr/bin/restart
  /usr/bin/tendang /usr/bin/clearlog /usr/bin/running /usr/bin/cek-trafik
  /usr/bin/cek-speed /usr/bin/cek-bandwidth /usr/bin/cek-ram /usr/bin/limit-speed
  /usr/bin/menu-vless /usr/bin/menu-vmess /usr/bin/menu-socks /usr/bin/menu-ss
  /usr/bin/menu-trojan /usr/bin/menu-trgo /usr/bin/menu-ssh /usr/bin/usernew
  /usr/bin/menu /usr/bin/xraychanger /usr/bin/wbm /usr/bin/xp /usr/bin/dns
  /usr/bin/netf /usr/bin/bbr /usr/bin/del-xrays /usr/bin/user-xrays
  /usr/bin/backup /usr/bin/restore /usr/bin/cleaner
)
for b in "${BINARIES[@]}"; do remove_path "$b"; done

info "Removing Blueblue-created files and directories"
remove_path /usr/local/bin/ws-stunnel
remove_path /usr/local/bin/ws-dropbear
remove_path /usr/local/bin/stunnel5
remove_path /usr/local/bin/stunnel
remove_path /usr/bin/badvpn-udpgw
remove_path /usr/local/bin/xray
remove_path /usr/bin/xray
remove_path /etc/xray
remove_path /usr/local/etc/xray
remove_path /var/log/xray
remove_path /var/lib/scrz-prem
remove_path /etc/v2ray
remove_path /root/domain
remove_path /etc/myipvps
remove_path /home/.ver
remove_path /etc/log-create-user.log
remove_path /home/limit
remove_path /root/log-limit.txt
remove_path /root/log-reboot.txt
remove_path /home/re_otm
remove_path /etc/stunnel5
remove_path /etc/nginx/conf.d/xray.conf
if [ -f /etc/nginx/nginx.conf ] && grep -q 'sshws' /etc/nginx/nginx.conf 2>/dev/null; then
  backup_file /etc/nginx/nginx.conf
  remove_path /etc/nginx/nginx.conf
fi
if [ -f /etc/nginx/conf.d/vps.conf ] && grep -q '127.0.0.1:700' /etc/nginx/conf.d/vps.conf 2>/dev/null; then
  backup_file /etc/nginx/conf.d/vps.conf
  remove_path /etc/nginx/conf.d/vps.conf
fi
remove_path /usr/local/ddos
remove_path /usr/local/sbin/ddos
remove_path /usr/local/bin/ssl_renew.sh
remove_path /etc/iptables.up.rules
remove_path /root/log-install.txt
remove_path /root/.blueblue-ssl
remove_path /etc/afak.conf
remove_path /home/vps/public_html
remove_path /var/www/html

info "Cleaning /etc/rc.local badvpn entries"
if [ -f /etc/rc.local ]; then
  backup_file /etc/rc.local
  sed -i '/screen -dmS badvpn badvpn-udpgw/d' /etc/rc.local
  sed -i '/echo 1 > \/proc\/sys\/net\/ipv6\/conf\/all\/disable_ipv6/d' /etc/rc.local
  ok "Cleaned /etc/rc.local Blueblue lines if present"
fi

info "Reverting /root/.profile menu hook"
if [ -f /root/.profile ]; then
  if grep -qE '^[[:space:]]*menu[[:space:]]*$' /root/.profile || grep -q 'Blueblue' /root/.profile 2>/dev/null; then
    backup_file /root/.profile
  fi
  sed -i '/^[[:space:]]*menu[[:space:]]*$/d' /root/.profile
  # remove a trailing clear inserted by setup just before menu
  awk 'NR==FNR{a[NR]=$0; next} {b[NR]=$0} END{for(i=1;i<=NR;i++){if(b[i]~/^[[:space:]]*clear[[:space:]]*$/ && b[i+1]~/^[[:space:]]*menu[[:space:]]*$/) continue; print b[i]}}' /root/.profile /root/.profile > /root/.profile.tmp && mv /root/.profile.tmp /root/.profile || true
fi

info "Removing sysctl/limits/modules-load lines added by setup"
if [ -f /etc/modules-load.d/modules.conf ]; then
  backup_file /etc/modules-load.d/modules.conf
  sed -i '/^tcp_bbr$/d' /etc/modules-load.d/modules.conf
fi
if [ -f /etc/sysctl.conf ]; then
  backup_file /etc/sysctl.conf
  for l in \
    'net.core.default_qdisc = fq' \
    'net.ipv4.tcp_congestion_control = bbr' \
    'fs.file-max = 51200' \
    'net.core.rmem_max = 67108864' \
    'net.core.wmem_max = 67108864' \
    'net.core.netdev_max_backlog = 250000' \
    'net.core.somaxconn = 4096' \
    'net.ipv4.tcp_syncookies = 1' \
    'net.ipv4.tcp_tw_reuse = 1' \
    'net.ipv4.tcp_fin_timeout = 30' \
    'net.ipv4.tcp_keepalive_time = 1200' \
    'net.ipv4.ip_local_port_range = 10000 65000' \
    'net.ipv4.tcp_max_syn_backlog = 8192' \
    'net.ipv4.tcp_max_tw_buckets = 5000' \
    'net.ipv4.tcp_fastopen = 3' \
    'net.ipv4.tcp_mem = 25600 51200 102400' \
    'net.ipv4.tcp_rmem = 4096 87380 67108864' \
    'net.ipv4.tcp_wmem = 4096 65536 67108864' \
    'net.ipv4.tcp_mtu_probing = 1'; do
    remove_line_exact /etc/sysctl.conf "$l"
  done
  sysctl -p >/dev/null 2>&1 || true
  ok "Cleaned sysctl.conf Blueblue lines"
fi
if [ -f /etc/security/limits.conf ]; then
  backup_file /etc/security/limits.conf
  for l in '* soft nofile 51200' '* hard nofile 51200' 'root soft nofile 51200' 'root hard nofile 51200'; do
    remove_line_exact /etc/security/limits.conf "$l"
  done
  ok "Cleaned limits.conf Blueblue lines"
fi

info "Removing iptables FORWARD rules added by setup"
if command -v iptables >/dev/null 2>&1; then
  for s in get_peers announce_peer find_node BitTorrent "BitTorrent protocol" "peer_id=" ".torrent" "announce.php?passkey=" torrent announce info_hash; do
    while iptables -C FORWARD -m string --string "$s" --algo bm -j DROP >/dev/null 2>&1; do
      iptables -D FORWARD -m string --string "$s" --algo bm -j DROP >/dev/null 2>&1 || break
    done
  done
  if command -v netfilter-persistent >/dev/null 2>&1; then
    netfilter-persistent save >/dev/null 2>&1 || true
  elif command -v iptables-save >/dev/null 2>&1; then
    iptables-save > /etc/iptables.up.rules 2>/dev/null || true
  fi
  ok "Removed Blueblue torrent-block FORWARD rules if present"
fi

info "Reverting SSH/dropbear config changes made by setup"
if [ -f /etc/ssh/sshd_config ]; then
  backup_file /etc/ssh/sshd_config
  sed -i '/^Port 40000$/d' /etc/ssh/sshd_config
  sed -i '/^Port 2253$/d' /etc/ssh/sshd_config
  sed -i '/^Banner \/etc\/issue.net$/d' /etc/ssh/sshd_config
  # Only remove lines that setup appended verbatim near end; avoid over-broad changes.
  sed -i '/^X11Forwarding yes$/d' /etc/ssh/sshd_config
  sed -i '/^AllowTcpForwarding yes$/d' /etc/ssh/sshd_config
  sed -i '/^PermitRootLogin yes$/d' /etc/ssh/sshd_config
  sed -i '/^PubkeyAuthentication yes$/d' /etc/ssh/sshd_config
  sed -i '/^PasswordAuthentication yes$/d' /etc/ssh/sshd_config
  systemctl restart ssh >/dev/null 2>&1 || systemctl restart sshd >/dev/null 2>&1 || true
  ok "Cleaned Blueblue sshd_config lines (backup at $BACKUP_DIR)"
fi
if [ -f /etc/default/dropbear ]; then
  backup_file /etc/default/dropbear
  sed -i 's@DROPBEAR_BANNER="/etc/issue.net"@DROPBEAR_BANNER=""@g' /etc/default/dropbear
fi
if [ -f /etc/pam.d/common-password ]; then
  warn "/etc/pam.d/common-password may have been overwritten by setup; backup kept only if previously modified by this script run. Consider: apt-get -o Dpkg::Options::='--force-confmiss' reinstall libpam-runtime"
fi
remove_path /etc/issue.net

info "Optional cleanup of acme.sh installed by ins-xray"
if [ -d /root/.acme.sh ]; then
  warn "Left /root/.acme.sh in place (may be used by other certificates). Remove manually if desired."
fi

if [ "$PURGE_PACKAGES" -eq 1 ]; then
  info "Purging stack-related apt packages"
  PKGS=(
    nginx nginx-common nginx-full nginx-core nginx-light
    dropbear stunnel4 stunnel5
    fail2ban vnstat rclone wondershaper chrony certbot python3-certbot-nginx
    xray
  )
  "${APT_GET[@]}" remove --purge -y "${PKGS[@]}" >/dev/null 2>&1 || warn "Some packages could not be purged; check apt output manually."
  "${APT_GET[@]}" autoremove -y >/dev/null 2>&1 || true
  ok "Package purge attempted"
  if command -v gem >/dev/null 2>&1; then
    gem uninstall lolcat -a -x >/dev/null 2>&1 || true
  fi
else
  warn "Skipped package purge (--keep-packages)."
fi

info "Final notes"
warn "Not reversed automatically: apt upgrade/dist-upgrade effects, and non-stack utility packages installed by setup."
warn "System files modified by setup were backed up under: $BACKUP_DIR"
warn "If SSH access changed, review $BACKUP_DIR/etc/ssh/sshd_config and restore as needed."

ok "Blueblue uninstall completed."

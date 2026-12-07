#!/usr/bin/env bash
# =============================================================================
#  vm-provision.sh — TUI (gum) za pripremu multi-OS Linux servera
#  (klon iz vCenter templejta ili sistem podignut od nule)
#  Ubuntu 20.04/22.04/24.04/26.04 · RHEL/Rocky/Alma/CentOS Stream 8/9/10
#
#  Pokretanje:   sudo vm-provision
#  Opcije:       --dry-run      samo prikazuje komande, ništa ne menja
#                --step N       odmah pokreće korak N
#                --list         lista koraka
#
#  Status koraka:  /var/lib/vm-provision/   (zapamćene vrednosti + ✓ koraci)
#  Log:            /var/log/vm-provision.log
#  Bekapovi:       /root/vm-provision-backup/<datum-vreme>/
# =============================================================================

set -uo pipefail

# ============================ PODESIVO =======================================
AUTO_DIR="${AUTO_DIR:-}"                  # folder sa domen podfolderima – prazno = sama traži
AUTO_DIR_CANDIDATES=(/auto /root/auto /opt/auto /srv/auto)
CYNET_SCRIPT="cy_easyinstall"             # Cynet installer u svakom domen folderu (binarni fajl, bez .sh)
OLD_USER_DEFAULT="${OLD_USER_DEFAULT:-ubuntu}"                # user iz templejta koji se preimenuje
TEMP_USER_DEFAULT=""                      # privremeni admin; prazno = user koji je pokrenuo pripremu (pamti se)
# DNS, search domen i NTP serveri se NE upisuju ovde – čitaju se sa mašine
# (netplan / NetworkManager konekcija / chrony – svaki templejt ima svoje za lokaciju)
ZBX_VERSION_DEFAULT="7.4"                 # podrazumevana Zabbix verzija agenta (8.0, 7.4, 7.2, 7.0, 6.4, 6.0, 5.0)
ZBX_CONF="/etc/zabbix/zabbix_agent2.conf"
SERVICES=(ssh vmtoolsd zabbix-agent2 cyservice)   # ssh → sshd na RHEL (automatski)
NETPLAN_DIR="${VMPROV_NETPLAN_DIR:-/etc/netplan}"
NETPLAN_ROLLBACK_SEC_DEFAULT=600          # auto-rollback mreže ako se ne potvrdi (sek)
# =============================================================================

STATE_DIR="${VMPROV_STATE_DIR:-/var/lib/vm-provision}"
VARS="$STATE_DIR/vars"
LOG_FILE="${VMPROV_LOG_FILE:-/var/log/vm-provision.log}"
BACKUP_ROOT="${VMPROV_BACKUP_ROOT:-/root/vm-provision-backup}"
REPORT_DIR="${VMPROV_REPORT_DIR:-/root}"
CYNET_COPY_DIR="${VMPROV_CYNET_COPY_DIR:-/root/cynet-install}"
BACKUP_DIR="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
ROLLBACK_UNIT="vmprov-net-rollback"
DRY_RUN="${DRY_RUN:-0}"
PART=""   # globalna promenljiva: poslednja napravljena particija

# Boje: SAMO zelena, crvena i crna (bez plave i žute).
# Osnovni ANSI kodovi (0–15) rade i na vCenter konzoli.
#   2 = zelena (glavna, ✓, okviri, meni)   1 = crvena (✗ greška)
#   9 = svetlocrvena (⚠ upozorenje)          0 = crna (tekst na zelenoj pozadini)
C_MAIN=2; C_WARN=9; C_ERR=1; C_BLACK=0

STEPS=(
  "step_info|Pregled sistema (OS, mreža, diskovi, servisi)"
  "step_ntp|Vreme i NTP (zona, NTP serveri, sinhronizacija)"
  "step_update_start|Update sistema – početni (apt / dnf)"
  "step_base|Osnovni paketi (open-vm-tools, LVM, growpart...) – za sistem od nule"
  "step_hostname|Promena hostname-a (+ /etc/hosts, cloud-init)"
  "step_identity|Identitet klona: nove SSH host ključeve + machine-id"
  "step_disks|Diskovi i storage (meni: proširenje, novi disk/LVM, label, fstab, share)"
  "step_zabbix|Zabbix agent2 – instalacija ako ga nema + Server= / ServerActive= / Hostname="
  "step_cynet|Cynet: instalacija / deinstalacija (sa diska ili CD-ROM / ISO)"
  "step_user_rename|User: preimenuj usera iz templejta → novi (ili napravi novog)"
  "step_update_end|Update sistema – završni"
  "step_services|Provera servisa (ssh/sshd, vmtoolsd, zabbix-agent2, cyservice)"
  "step_network|Mreža: bekap + nova IP/VLAN (netplan ili NetworkManager) + apply"
  "step_tmpadmin|Brisanje privremenog admin usera i njegovog home foldera"
  "step_final|Završna provera + izveštaj"
)

# ============================ POMOĆNE FUNKCIJE ===============================
ts()     { date '+%F %T'; }
log()    { echo "[$(ts)] $*" >> "$LOG_FILE"; }
info()   { gum style --foreground "$C_MAIN" "$*"; log "INFO $*"; }
warn()   { gum style --foreground "$C_WARN" "⚠ $*"; log "WARN $*"; }
ok()     { gum style --foreground "$C_MAIN" "✓ $*"; log "OK   $*"; }
err()    { gum style --foreground "$C_ERR" "✗ $*"; log "ERR  $*"; }
dim()    { gum style "$*"; }   # običan tekst, bez boje
# Širina linija (max 100)
# Linije su pola širine terminala (između 30 i 50 znakova)
term_cols() { local c; c=$(( $(tput cols 2>/dev/null || echo 80) / 2 )); ((c > 50)) && c=50; ((c < 30)) && c=30; echo "$c"; }
hline() {  # hline "znak" "tekst"  →  ── tekst ──────────
  local ch=$1 t=${2:-} n
  n=$(( $(term_cols) - ${#t} - 4 )); ((n < 3)) && n=3
  printf '%s%s %s ' "$ch" "$ch" "$t"; printf "%${n}s" '' | sed "s/ /$ch/g"; echo
}
# Veća celina unutar koraka (npr. "Passive checks", "Bekap i upis")
section() { echo; gum style --bold --foreground "$C_MAIN" "$(hline '═' "▶ $*")"; log "--- $* ---"; }
header() { gum style --border double --border-foreground "$C_MAIN" --padding "0 2" --bold "$*"; }
box()    { gum style --border rounded --border-foreground "$C_MAIN" --padding "1 2" "$@"; }
pause()  { echo; dim "Enter za povratak..."; read -r _ </dev/tty; }

confirm() { echo >&2; gum confirm --affirmative "Da" --negative "Ne" "$1"; }

# ask "Pitanje" "podrazumevano" "placeholder"
ask() {
  local v
  echo >&2
  v=$(gum input --prompt "› $1: " --value "${2:-}" --placeholder "${3:-}" --width 100) || return 1
  printf '%s' "$v"
}
# ask_req – ne prihvata praznu vrednost
ask_req() {
  local v
  while true; do
    v=$(ask "$@") || return 1
    [[ -n $v ]] && { printf '%s' "$v"; return 0; }
    warn "Vrednost je obavezna." >&2
  done
}
choose() { local h=$1; shift; echo >&2; gum choose --header "$h" "$@"; }

# run "opis" komanda arg...   (izlaz ide i u log)
run() {
  local desc=$1 rc; shift
  echo; gum style --foreground "$C_MAIN" "$(hline '─' "$desc")"
  dim "\$ $*"; log "RUN  $*"
  if [[ $DRY_RUN == 1 ]]; then warn "DRY-RUN – preskočeno"; return 0; fi
  "$@" 2>&1 | tee -a "$LOG_FILE"; rc=${PIPESTATUS[0]}
  if ((rc == 0)); then ok "$desc"; else err "$desc (exit $rc)"; fi
  return "$rc"
}
# run_sh "opis" "shell string sa pipe/redirect"
run_sh() { local desc=$1; shift; run "$desc" bash -c "$1"; }
# run_tty – za interaktivne komande (bez tee)
run_tty() {
  local desc=$1 rc; shift
  echo; gum style --foreground "$C_MAIN" "$(hline '─' "$desc")"
  dim "\$ $*"; log "RUN(tty) $*"
  if [[ $DRY_RUN == 1 ]]; then warn "DRY-RUN – preskočeno"; return 0; fi
  "$@"; rc=$?
  if ((rc == 0)); then ok "$desc"; else err "$desc (exit $rc)"; fi
  return "$rc"
}

backup_file() {
  [[ -e $1 ]] || return 0
  mkdir -p "$BACKUP_DIR$(dirname "$1")"
  cp -a "$1" "$BACKUP_DIR$1" && dim "  bekap: $BACKUP_DIR$1"
  log "BACKUP $1 -> $BACKUP_DIR$1"
}

setvar() {
  mkdir -p "$STATE_DIR"; touch "$VARS"
  grep -v "^$1=" "$VARS" > "$VARS.tmp" || true
  printf '%s=%q\n' "$1" "$2" >> "$VARS.tmp"; mv "$VARS.tmp" "$VARS"
}
getvar() { ( [[ -f $VARS ]] && source "$VARS"; printf '%s' "${!1:-}" ); }
# Privremeni admin = user koji je PRVI pokrenuo skriptu na ovom klonu (zapamti se),
# osim ako je to stari user iz templejta ili root.
temp_user() {
  local t=${TEMP_USER_DEFAULT:-$(getvar TEMP_USER)}
  if [[ -z $t && ${SYS_PROFILE:-template} == template && -n ${SUDO_USER:-} && $SUDO_USER != root && $SUDO_USER != "$OLD_USER_DEFAULT" && $SUDO_USER != "$(getvar NEW_USER)" ]]; then
    t=$SUDO_USER; setvar TEMP_USER "$t"
  fi
  echo "$t"
}
step_no() { local i; for i in "${!STEPS[@]}"; do [[ ${STEPS[$i]%%|*} == "$1" ]] && { echo $((i+1)); return; }; done; }
step_fn()     { echo "${STEPS[$(( $1 - 1 ))]%%|*}"; }        # broj → ime funkcije
mark_done()  { mkdir -p "$STATE_DIR"; date '+%F %T' > "$STATE_DIR/$(step_fn "$1").done"; }
is_done()    { [[ -f $STATE_DIR/$(step_fn "$1").done ]]; }


valid_ip() {
  local ip=$1 o
  [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS=. read -ra o <<<"$ip"
  for x in "${o[@]}"; do ((10#$x <= 255)) || return 1; done
}
mask2cidr() {
  local n=0 o; local IFS=.
  for o in $1; do
    case $o in
      255) n=$((n+8));; 254) n=$((n+7));; 252) n=$((n+6));; 248) n=$((n+5));;
      240) n=$((n+4));; 224) n=$((n+3));; 192) n=$((n+2));; 128) n=$((n+1));;
      0) ;; *) return 1;;
    esac
  done
  echo "$n"
}

# ---- Provera interneta: gleda ISTO što koristi apt (mirror iz sources + apt proxy) ----
# Bez curl-a: DNS preko getent, veza preko bash /dev/tcp.
apt_proxy() {  # proxy za apt ili dnf/yum
  local p
  if [[ $OS_FAMILY == rhel ]]; then
    p=$(sed -nE 's/^[[:space:]]*proxy[[:space:]]*=[[:space:]]*(.+)$/\1/p' /etc/dnf/dnf.conf /etc/yum.conf 2>/dev/null | grep -vi '^_none_$' | head -1)
  else
    p=$(apt-config dump 2>/dev/null | sed -nE 's/^Acquire::(http|https)::Proxy "([^"]+)";/\2/p' | grep -vi '^DIRECT$' | head -1)
  fi
  echo "${p:-${https_proxy:-${http_proxy:-}}}"
}
apt_urls() {  # scheme://host[:port] iz izvora paketa (apt sources / yum.repos.d)
  if [[ $OS_FAMILY == rhel ]]; then
    grep -hE '^[[:space:]]*(baseurl|mirrorlist|metalink)[[:space:]]*=' /etc/yum.repos.d/*.repo 2>/dev/null \
      | grep -oE 'https?://[^/ "$]+' | sort -u | head -5
  else
    grep -rhoE 'https?://[^/ "]+' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null | sort -u | head -5
  fi
}
tcp_ok() { timeout 5 bash -c "</dev/tcp/$1/$2" 2>/dev/null; }
url_hostport() {  # http://host:port → "host port"
  local u=${1#*://} sch=${1%%://*} h p
  u=${u%%/*}; u=${u##*@}; h=${u%:*}; p=${u##*:}
  [[ $h == "$p" || ! $p =~ ^[0-9]+$ ]] && { h=$u; [[ $sch == https ]] && p=443 || p=80; }
  echo "$h $p"
}

check_internet() {
  local proxy h p u any_dns=0 any_net=0 urls
  proxy=$(apt_proxy)
  if [[ -n $proxy ]]; then
    read -r h p <<<"$(url_hostport "$proxy")"
    dim "  $PKG koristi proxy: $proxy"
    if ! valid_ip "$h" && ! getent ahosts "$h" >/dev/null; then err "DNS ne razrešava proxy $h"; return 1; fi
    if tcp_ok "$h" "$p"; then ok "Internet preko proxy-ja $h:$p radi"; return 0; fi
    err "Proxy $h:$p nije dostupan"; return 1
  fi
  mapfile -t urls < <(apt_urls); ((${#urls[@]})) || urls=(http://archive.ubuntu.com)
  for u in "${urls[@]}"; do
    read -r h p <<<"$(url_hostport "$u")"
    if valid_ip "$h" || getent ahosts "$h" >/dev/null; then
      any_dns=1
      if tcp_ok "$h" "$p"; then ok "Veza ka $h:$p radi (apt izvor)"; any_net=1; break
      else dim "  $h:$p – DNS radi, ali nema veze"; fi
    else
      dim "  $h – DNS ne razrešava"
    fi
  done
  ((any_net)) && return 0
  if ((any_dns)); then err "DNS radi, ali nema veze ka izvorima paketa (firewall / gateway?)"
  else err "DNS ne razrešava izvore paketa (proveri DNS: cat /etc/resolv.conf)"; fi
  return 1
}

svc_ok() {
  systemctl is-active --quiet "$1" && return 0
  [[ $1 == ssh ]] && systemctl is-active --quiet ssh.socket && return 0   # Ubuntu 22.04+
  return 1
}
svc_exists() { systemctl cat "$1" &>/dev/null; }

# Detaljna provera jednog servisa + dodatne provere po servisu
svc_check() {
  local s=$1 st en pid since rc=0
  if ! svc_exists "$s"; then err "$s: servis ne postoji"; return 1; fi
  st=$(systemctl is-active "$s"); en=$(systemctl is-enabled "$s" 2>/dev/null)
  pid=$(systemctl show -p MainPID --value "$s")
  since=$(systemctl show -p ActiveEnterTimestamp --value "$s")
  if svc_ok "$s"; then
    ok "$s: $st | autostart: $en | PID $pid | od: ${since:-?}"
  else
    err "$s: $st | autostart: $en"; rc=1
    journalctl -u "$s" -n 15 --no-pager
  fi
  [[ $en == enabled || $en == alias || $en == static ]] || { [[ $s == ssh ]] || warn "$s nije u autostartu (systemctl enable $s)"; }
  case $s in
    vmtoolsd|open-vm-tools)
      command -v vmware-toolbox-cmd >/dev/null && dim "  VMware Tools verzija: $(vmware-toolbox-cmd -v 2>/dev/null)"
      dim "  paket open-vm-tools: $(pkg_version open-vm-tools || echo 'nije instaliran')"
      ;;
    cyservice)
      dim "  procesi: $(pgrep -u root -f -l 'cy' 2>/dev/null | grep -vi 'cron' | awk '{print $2}' | sort -u | xargs)"
      dim "  restartovan $(systemctl show -p NRestarts --value cyservice) puta od starta"
      [[ $(systemctl show -p NRestarts --value cyservice) =~ ^[1-9] ]] && warn "  cyservice se restartuje – proveri: journalctl -u cyservice"
      ;;
    zabbix-agent2)
      dim "  verzija: $(pkg_version zabbix-agent2)"
      ;;
    ssh|sshd)
      systemctl is-active --quiet ssh.socket && dim "  ssh.socket aktivan (socket activation)"
      ;;
  esac
  return $rc
}

# ============================ OS / DISTRIBUCIJA ===============================
# Podržano: Ubuntu 20.04 / 22.04 / 24.04 / 26.04
#           RHEL 8 / 9 / 10 i kompatibilni (Rocky, AlmaLinux, CentOS Stream, Oracle Linux)
OS_RELEASE_FILE="${OS_RELEASE_FILE:-/etc/os-release}"   # menja se samo u testovima
OS_ID=""; OS_VER=""; OS_MAJOR=""; OS_NAME=""; OS_FAMILY=""; OS_CODENAME=""
PKG=""; SSH_SVC=""; ADMIN_GROUP=""; NET_BACKEND=""

detect_os() {
  local ID="" VERSION_ID="" ID_LIKE="" PRETTY_NAME="" VERSION_CODENAME="" i
  # shellcheck disable=SC1090
  [[ -r $OS_RELEASE_FILE ]] && . "$OS_RELEASE_FILE"
  OS_ID=${ID,,}; OS_VER=$VERSION_ID; OS_MAJOR=${VERSION_ID%%.*}; OS_CODENAME=${VERSION_CODENAME:-}
  OS_NAME=${PRETTY_NAME:-$ID $VERSION_ID}
  case " $OS_ID ${ID_LIKE,,} " in
    *" ubuntu "*|*" debian "*)                                   OS_FAMILY=debian ;;
    *" rhel "*|*" centos "*|*" fedora "*|*" rocky "*|*" almalinux "*) OS_FAMILY=rhel ;;
    *)                                                          OS_FAMILY=unknown ;;
  esac
  if [[ $OS_FAMILY == rhel ]]; then
    PKG=dnf; command -v dnf >/dev/null 2>&1 || PKG=yum
    SSH_SVC=sshd; ADMIN_GROUP=wheel
  else
    PKG=apt; SSH_SVC=ssh; ADMIN_GROUP=sudo
  fi
  if [[ -n ${NET_BACKEND_OVERRIDE:-} ]]; then NET_BACKEND=$NET_BACKEND_OVERRIDE
  elif [[ $OS_FAMILY == debian ]] && command -v netplan >/dev/null 2>&1; then NET_BACKEND=netplan
  elif command -v nmcli >/dev/null 2>&1; then NET_BACKEND="nm"
  else NET_BACKEND=none; fi
  for i in "${!SERVICES[@]}"; do
    [[ ${SERVICES[$i]} == ssh || ${SERVICES[$i]} == sshd ]] && SERVICES[i]=$SSH_SVC
  done
  return 0
}

os_supported() {
  case $OS_FAMILY:$OS_ID:$OS_MAJOR in
    debian:ubuntu:20|debian:ubuntu:22|debian:ubuntu:24|debian:ubuntu:26) return 0 ;;
    rhel:*:8|rhel:*:9|rhel:*:10) return 0 ;;
  esac
  return 1
}

# ---- paketi (apt / dnf) ----
pkg_name() {  # logičko ime → ime paketa za ovu distribuciju
  case $OS_FAMILY:$1 in
    debian:growpart)   echo cloud-guest-utils ;;
    rhel:growpart)     echo cloud-utils-growpart ;;
    debian:nfs-client) echo nfs-common ;;
    rhel:nfs-client)   echo nfs-utils ;;
    debian:nfs-server) echo nfs-kernel-server ;;
    rhel:nfs-server)   echo nfs-utils ;;
    *:xfs)             echo xfsprogs ;;
    *:cifs)            echo cifs-utils ;;
    *:semanage)        echo policycoreutils-python-utils ;;
    *)                 echo "$1" ;;
  esac
}
pkg_install() {
  if [[ $OS_FAMILY == debian ]]; then run "apt install $*" env DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
  else run "$PKG install $*" "$PKG" -y install "$@"; fi
}
pkg_purge() {
  if [[ $OS_FAMILY == debian ]]; then run "apt purge $*" apt-get -y purge "$@"
  else run "$PKG remove $*" "$PKG" -y remove "$@"; fi
}
pkg_installed() {
  if [[ $OS_FAMILY == debian ]]; then dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'
  else rpm -q "$1" &>/dev/null; fi
}
pkg_version() {
  if [[ $OS_FAMILY == debian ]]; then dpkg-query -W -f='${Version}' "$1" 2>/dev/null
  else rpm -q --qf '%{VERSION}-%{RELEASE}' "$1" 2>/dev/null; fi
}
pkg_find() {  # instalirani paketi čije ime sadrži regex (mala slova)
  if [[ $OS_FAMILY == debian ]]; then dpkg -l 2>/dev/null | awk -v r="$1" '$1 ~ /^ii/ && tolower($2) ~ r {print $2}' | xargs
  else rpm -qa --qf '%{NAME}\n' 2>/dev/null | awk -v r="$1" 'tolower($0) ~ r' | sort -u | xargs; fi
}
ensure_pkg() {  # ensure_pkg komanda logičko-ime-paketa
  command -v "$1" >/dev/null && return 0
  warn "Nedostaje '$1' – instaliram paket $(pkg_name "$2")"
  pkg_install "$(pkg_name "$2")"
}

pkg_update_all() {
  section "Provera interneta"
  check_internet || confirm "Nema interneta. Nastaviti ipak?" || return 1
  if [[ $OS_FAMILY == debian ]]; then
    section "Priprema (sshd folder, dpkg)"
    export DEBIAN_FRONTEND=noninteractive
    ensure_sshd_rundir
    fix_dpkg || return 1
    section "APT update / upgrade / autoremove"
    run "apt update"     apt-get update || return 1
    run "apt upgrade"    apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade || return 1
    ensure_sshd_rundir
    fix_dpkg
    run "apt autoremove" apt-get -y autoremove --purge
  else
    section "${PKG^^} makecache / upgrade / autoremove"
    run "$PKG makecache"  "$PKG" -y makecache || return 1
    run "$PKG upgrade"    "$PKG" -y upgrade || return 1
    run "$PKG autoremove" "$PKG" -y autoremove
  fi
  pkg_installed zabbix-agent2 && ok "zabbix-agent2 verzija: $(pkg_version zabbix-agent2)"
  reboot_required && warn "Sistem traži reboot"
  return 0
}
no_reboot_required() { ! reboot_required; }
reboot_required() {
  if [[ $OS_FAMILY == debian ]]; then [[ -f /var/run/reboot-required ]]
  else
    # needs-restarting -r: 1 = treba reboot, 0 = ne treba
    "$PKG" needs-restarting --help &>/dev/null || return 1
    ! "$PKG" needs-restarting -r &>/dev/null
  fi
}

# ---- firewall (ufw / firewalld) ----
fw_type() {
  if command -v firewall-cmd >/dev/null && firewall-cmd --state &>/dev/null; then echo firewalld
  elif command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q 'Status: active'; then echo ufw
  else echo none; fi
}
fw_port_open() {  # fw_port_open 10050/tcp
  case $(fw_type) in
    firewalld) firewall-cmd --query-port="$1" &>/dev/null ;;
    ufw)       ufw status 2>/dev/null | grep -qE "^${1%/*}(/${1#*/})?[[:space:]].*ALLOW" ;;
    *)         return 0 ;;
  esac
}
fw_allow_port() {  # fw_allow_port 10050/tcp "opis"
  case $(fw_type) in
    firewalld) run "firewalld: otvori $1 ($2)" firewall-cmd --permanent --add-port="$1" && run "firewall-cmd --reload" firewall-cmd --reload ;;
    ufw)       run "ufw: otvori $1 ($2)" ufw allow "$1" ;;
    *)         dim "  Firewall nije aktivan – ništa za otvaranje" ;;
  esac
}
fw_allow_service() {  # fw_allow_service samba|nfs [izvor-mreža]
  case $(fw_type) in
    firewalld)
      if [[ $1 == nfs ]]; then
        for s in nfs mountd rpc-bind; do run "firewalld: $s" firewall-cmd --permanent --add-service="$s"; done
      else run "firewalld: $1" firewall-cmd --permanent --add-service="$1"; fi
      run "firewall-cmd --reload" firewall-cmd --reload ;;
    ufw)
      if [[ $1 == nfs ]]; then run "ufw: NFS" ufw allow from "${2:-any}" to any port nfs
      else run "ufw: Samba" ufw allow samba; fi ;;
  esac
}

# ---- SELinux ----
selinux_enforcing() { command -v getenforce >/dev/null && [[ $(getenforce 2>/dev/null) == Enforcing ]]; }
selinux_label_samba() {  # trajni samba_share_t kontekst za folder
  selinux_enforcing || return 0
  if command -v semanage >/dev/null || ensure_pkg semanage semanage; then
    run "SELinux: samba_share_t za $1" semanage fcontext -a -t samba_share_t "$1(/.*)?"
    run "restorecon $1" restorecon -R "$1"
  else
    run "SELinux: chcon samba_share_t (privremeno)" chcon -R -t samba_share_t "$1"
  fi
}

# ============================ NTP / VREME ======================================
ntp_backend() {
  if systemctl cat chronyd &>/dev/null || systemctl cat chrony &>/dev/null; then echo chrony
  elif systemctl cat systemd-timesyncd &>/dev/null; then echo timesyncd
  else echo none; fi
}
chrony_svc()  { systemctl cat chronyd &>/dev/null && echo chronyd || echo chrony; }
chrony_conf() {
  local f
  for f in /etc/chrony.conf /etc/chrony/chrony.conf; do [[ -f $f ]] && { echo "$f"; return; }; done
  [[ $OS_FAMILY == rhel ]] && echo /etc/chrony.conf || echo /etc/chrony/chrony.conf
}
# fajlovi u kojima chrony može imati server/pool linije (Ubuntu 24.04+: sources.d)
chrony_src_files() { chrony_conf; ls /etc/chrony/sources.d/*.sources /etc/chrony.d/*.conf 2>/dev/null; }
ntp_servers() {  # trenutni NTP serveri, razdvojeni zarezom
  local f
  case $(ntp_backend) in
    chrony)
      for f in $(chrony_src_files); do
        [[ -f $f ]] && awk '$1=="server"||$1=="pool"{print $2}' "$f"
      done | awk '!s[$0]++' | paste -sd, - | sed 's/,/, /g' ;;
    timesyncd)
      cat /etc/systemd/timesyncd.conf /etc/systemd/timesyncd.conf.d/*.conf 2>/dev/null \
        | sed -n 's/^NTP=//p' | tail -1 | xargs | sed 's/ /, /g' ;;
  esac
}
ntp_synced() { [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null) == yes ]]; }
valid_host() { valid_ip "$1" || [[ $1 =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; }

step_ntp() {
  local be tz cur_tz servers cur_srv svc conf f i
  local -a srv_arr
  section "Trenutno vreme"
  timedatectl 2>/dev/null
  be=$(ntp_backend); cur_srv=$(ntp_servers)
  box "NTP servis:  $be" "NTP serveri: ${cur_srv:-(nisu podešeni / podrazumevani)}" \
      "Sinhronizovano: $(ntp_synced && echo da || echo NE)"

  section "Vremenska zona"
  cur_tz=$(timedatectl show -p Timezone --value 2>/dev/null)
  tz=$(ask_req "Vremenska zona – Enter = zadrži" "${cur_tz:-Europe/Belgrade}") || return 1
  if [[ $tz != "$cur_tz" ]]; then
    timedatectl list-timezones 2>/dev/null | grep -qx "$tz" || { err "Nepoznata zona: $tz (primer: Europe/Belgrade)"; return 1; }
    run "timedatectl set-timezone $tz" timedatectl set-timezone "$tz" || return 1
  else dim "  zona bez izmene"; fi

  section "NTP servis"
  if [[ $be == none ]]; then
    warn "Nema NTP servisa (chrony / systemd-timesyncd)"
    confirm "Instalirati chrony?" || return 1
    pkg_install chrony || return 1
    [[ $DRY_RUN == 1 ]] || be=chrony
  fi
  [[ $be == none ]] && be=chrony
  ok "Koristi se: $be"

  section "NTP serveri"
  servers=$(ask_req "NTP serveri (zarezom) – Enter = zadrži iz templejta" "$cur_srv" "npr. ntp1.domen.local, 10.0.0.1") || return 1
  read -ra srv_arr <<<"$(tr ',;' '  ' <<<"$servers")"
  for i in "${srv_arr[@]}"; do valid_host "$i" || { err "Neispravan NTP server: $i"; return 1; }; done

  if [[ $(tr -d ' ' <<<"$servers") != $(tr -d ' ' <<<"$cur_srv") ]]; then
    section "Upis NTP konfiguracije"
    if [[ $be == chrony ]]; then
      conf=$(chrony_conf)
      for f in $(chrony_src_files); do
        [[ -f $f ]] || continue
        backup_file "$f"
        run_sh "Zakomentariši stare server/pool linije ($f)" \
          "sed -i -E '/^# >>> vm-provision NTP/,/^# <<< vm-provision NTP/d; s/^([[:space:]]*(server|pool)[[:space:]])/# vm-provision: \\1/' '$f'"
      done
      run_sh "Novi NTP serveri u $conf" \
        "{ echo '# >>> vm-provision NTP'; for s in ${srv_arr[*]}; do echo \"server \$s iburst\"; done; echo '# <<< vm-provision NTP'; } >> '$conf'"
      svc=$(chrony_svc)
    else
      run_sh "systemd-timesyncd: NTP=${srv_arr[*]}" \
        "mkdir -p /etc/systemd/timesyncd.conf.d && printf '[Time]\nNTP=%s\n' '${srv_arr[*]}' > /etc/systemd/timesyncd.conf.d/50-vm-provision.conf"
      svc=systemd-timesyncd
    fi
  else
    dim "  NTP serveri bez izmene"
    [[ $be == chrony ]] && svc=$(chrony_svc) || svc=systemd-timesyncd
  fi

  section "Pokretanje i sinhronizacija"
  run "Uključi NTP (timedatectl set-ntp true)" timedatectl set-ntp true
  run "enable --now $svc" systemctl enable --now "$svc"
  run "Restart $svc" systemctl restart "$svc" || return 1
  [[ $DRY_RUN == 1 ]] && return 0
  info "Čekam sinhronizaciju (do 60 s)..."
  [[ $be == chrony ]] && chronyc -a makestep &>/dev/null
  for i in $(seq 1 30); do ntp_synced && break; sleep 2; done
  if [[ $be == chrony ]]; then chronyc -n sources 2>/dev/null; chronyc tracking 2>/dev/null | grep -E 'Reference|System time|Leap'
  else timedatectl timesync-status 2>/dev/null | head -12; fi
  if ntp_synced; then ok "Vreme je sinhronizovano ($(date '+%F %T %Z'))"
  else warn "Još nije sinhronizovano – proveri da li su NTP serveri dostupni (UDP 123)"; fi
  setvar NTP_SERVERS "$servers"
  return 0
}

# ============================ ZABBIX – INSTALACIJA =============================
# Verzije koje se nude (najnovija prva). Agent sme biti ISTE ili STARIJE verzije od Zabbix servera/proxy-ja.
ZBX_VERSIONS=("8.0 (LTS)" "7.4" "7.2" "7.0 (LTS)" "6.4" "6.0 (LTS)" "5.0 (LTS)")

# Raspored na repo.zabbix.com: 7.2+ → /zabbix/X.Y/release/<os>/... ; 7.0 i starije → /zabbix/X.Y/<os>/...
zbx_new_layout() { local M=${1%%.*} m=${1#*.}; ((M > 7 || (M == 7 && m >= 2))); }

# Mogući URL-ovi zabbix-release paketa za ovaj OS (prvi koji postoji se koristi)
zbx_repo_candidates() {
  local v=$1 base dist arch; arch=$(uname -m)
  base="https://repo.zabbix.com/zabbix/$v"; zbx_new_layout "$v" && base="$base/release"
  if [[ $OS_FAMILY == debian ]]; then
    echo "$base/ubuntu/pool/main/z/zabbix-release/zabbix-release_latest_${v}+ubuntu${OS_VER}_all.deb"
  else
    case $OS_ID in
      rocky) dist=rocky ;; almalinux) dist=alma ;; centos) dist=centos ;; ol) dist=oracle ;; *) dist=rhel ;;
    esac
    if zbx_new_layout "$v"; then
      echo "$base/$dist/$OS_MAJOR/noarch/zabbix-release-latest-${v}.el${OS_MAJOR}.noarch.rpm"
      [[ $dist != rhel ]] && echo "$base/rhel/$OS_MAJOR/noarch/zabbix-release-latest-${v}.el${OS_MAJOR}.noarch.rpm"
    else
      echo "$base/$dist/$OS_MAJOR/$arch/zabbix-release-latest-${v}.el${OS_MAJOR}.noarch.rpm"
      [[ $dist != rhel ]] && echo "$base/rhel/$OS_MAJOR/$arch/zabbix-release-latest-${v}.el${OS_MAJOR}.noarch.rpm"
    fi
  fi
  return 0
}
url_exists() { command -v curl >/dev/null || return 0; curl -fsIL -m 15 -o /dev/null "$1"; }
# zbx_repo_url X.Y → prvi postojeći URL; bez provere (--any) vraća prvi kandidat
zbx_repo_url() {
  local u
  if [[ ${2:-} == --any ]]; then zbx_repo_candidates "$1" | head -1; return 0; fi
  while read -r u; do url_exists "$u" && { echo "$u"; return 0; }; done < <(zbx_repo_candidates "$1")
  return 1
}

# Trenutni Zabbix repo na mašini: verzija i (Ubuntu) codename – npr. "7.4 focal"
zbx_repo_current() {
  local f l
  if [[ $OS_FAMILY == debian ]]; then
    l=$(grep -rhoE 'repo\.zabbix\.com/zabbix/[0-9.]+(/release|/stable)?/ubuntu[^ ]* +[a-z]+' /etc/apt/sources.list.d/ 2>/dev/null | head -1)
    [[ -n $l ]] && echo "$(sed -E 's#.*zabbix/([0-9.]+).*#\1#' <<<"$l") $(awk '{print $NF}' <<<"$l")"
    # deb822 (.sources): Suites: noble
    if [[ -z $l ]]; then
      for f in /etc/apt/sources.list.d/*zabbix*.sources; do
        [[ -f $f ]] || continue
        echo "$(grep -oE 'zabbix/[0-9.]+' "$f" | head -1 | cut -d/ -f2) $(awk '/^Suites:/{print $2; exit}' "$f")"; return 0
      done
    fi
  else
    rpm -q --qf '%{VERSION}\n' zabbix-release 2>/dev/null | head -1
  fi
}

# Uklanja zabbix-release (repo) – posle se može dodati druga verzija
zbx_repo_remove() {
  if [[ $OS_FAMILY == debian ]]; then
    pkg_installed zabbix-release && run "Uklanjanje zabbix-release (repo)" apt-get -y purge zabbix-release
    run_sh "Brisanje zaostalih zabbix apt izvora" "rm -f /etc/apt/sources.list.d/zabbix*.list /etc/apt/sources.list.d/zabbix*.sources"
    run "apt update" apt-get update
  else
    pkg_installed zabbix-release && run "Uklanjanje zabbix-release (repo)" "$PKG" -y remove zabbix-release
    run "$PKG clean all" "$PKG" clean all
  fi
}

# Pamti Server/ServerActive/Hostname pre uklanjanja – nova instalacija dobija podrazumevani conf
zbx_save_settings() {
  [[ -f $ZBX_CONF ]] || return 0
  setvar ZBX_OLD_SERVER "$(zbx_get Server)"
  setvar ZBX_OLD_SERVERACTIVE "$(zbx_get ServerActive)"
  setvar ZBX_OLD_HOSTNAME "$(zbx_get Hostname)"
  backup_file "$ZBX_CONF"
  ok "Zapamćena podešavanja: Server=$(zbx_get Server)  ServerActive=$(zbx_get ServerActive)  Hostname=$(zbx_get Hostname)"
}

zbx_uninstall() {
  local rm_repo
  section "Deinstalacija zabbix-agent2"
  box "Instalirano: zabbix-agent2 $(pkg_version zabbix-agent2)" "Repo: $(zbx_repo_current | grep . || echo nepoznat)"
  confirm "Deinstalirati zabbix-agent2? (konfiguracija ide u bekap)" || return 1
  zbx_save_settings
  run "Stop zabbix-agent2" systemctl disable --now zabbix-agent2
  if [[ $OS_FAMILY == debian ]]; then run "apt purge zabbix-agent2" apt-get -y purge 'zabbix-agent2*' || return 1
  else run "$PKG remove zabbix-agent2" "$PKG" -y remove 'zabbix-agent2*' || return 1; fi
  rm_repo=$(choose "Zabbix repozitorijum (zabbix-release)?" "Ukloni i repo" "Zadrži repo") || rm_repo=Zadrži
  [[ $rm_repo == Ukloni* ]] && zbx_repo_remove
  [[ $DRY_RUN == 1 ]] && return 0
  pkg_installed zabbix-agent2 && { err "zabbix-agent2 je i dalje instaliran"; return 1; }
  ok "zabbix-agent2 deinstaliran (stara konfiguracija je u bekapu: $BACKUP_DIR$ZBX_CONF)"
}

zbx_install() {
  local src v url tmp cur exact pkgspec
  section "Instalacija zabbix-agent2"
  src=$(choose "Odakle instalirati zabbix-agent2?" \
      "Zvanični Zabbix repozitorijum – izbor verzije (preporučeno)" \
      "Repozitorijum distribucije (često starija verzija)" \
      "Ne instaliraj") || return 1
  [[ $src == Ne* ]] && return 1
  check_internet || confirm "Nema interneta. Nastaviti ipak?" || return 1
  pkgspec=zabbix-agent2
  if [[ $src == Zvanični* ]]; then
    gum style --border rounded --border-foreground "$C_MAIN" --padding "0 2" \
      "Agent mora biti ISTE ili STARIJE verzije od Zabbix servera / proxy-ja." \
      "Noviji server radi sa starijim agentima; noviji agent od servera nije podržan."
    v=$(gum choose --header "Zabbix verzija agenta" --selected "$(getvar ZBX_VERSION | sed 's/^$/'"$ZBX_VERSION_DEFAULT"'/')" \
        "${ZBX_VERSIONS[@]}" "Druga verzija (unos, npr. 6.2)") || return 1
    if [[ $v == Druga* ]]; then
      v=$(ask_req "Zabbix verzija (X.Y)" "" "npr. 6.2") || return 1
      [[ $v =~ ^[0-9]+\.[0-9]+$ ]] || { err "Format: X.Y (npr. 6.0)"; return 1; }
    fi
    v=${v%% *}
    exact=$(ask "Tačna verzija agenta (prazno = najnovija u $v, npr. ${v}.48)" "" "${v}.48") || return 1
    [[ -z $exact || $exact =~ ^$v\.[0-9]+$ ]] || { err "Tačna verzija mora biti u grani $v (npr. $v.48)"; return 1; }
    if [[ $DRY_RUN == 1 ]]; then url=$(zbx_repo_url "$v" --any)
    else url=$(zbx_repo_url "$v") || { err "Zabbix $v nema paket za $OS_NAME na repo.zabbix.com – izaberi drugu verziju"; zbx_repo_candidates "$v" | sed 's/^/    probano: /'; return 1; }; fi
    box "Zabbix $v${exact:+ (tačno $exact)} za $OS_NAME" "$url"

    # postojeći Zabbix repo druge verzije ili za DRUGU verziju OS-a (npr. focal na noble) mora prvo napolje
    cur=$(zbx_repo_current)
    if [[ -n $cur ]]; then
      read -r cv cc <<<"$cur"
      if [[ $cv != "$v" || ( $OS_FAMILY == debian && -n ${cc:-} && -n $OS_CODENAME && $cc != "$OS_CODENAME" ) ]]; then
        warn "Postojeći Zabbix repo: $cur  (potreban: $v${OS_CODENAME:+ $OS_CODENAME})"
        [[ $OS_FAMILY == debian && -n ${cc:-} && $cc != "$OS_CODENAME" ]] && \
          warn "Repo je za drugu verziju Ubuntu-a ($cc) – njegovi paketi traže biblioteke kojih ovde nema (npr. libssl1.1)"
        confirm "Ukloniti postojeći Zabbix repo i dodati $v?" || return 1
        zbx_repo_remove
      fi
    fi

    if [[ $OS_FAMILY == debian ]]; then
      ensure_pkg curl curl || return 1
      tmp=$(mktemp --suffix=.deb)
      run "Preuzimanje zabbix-release $v" curl -fsSL -o "$tmp" "$url" || { rm -f "$tmp"; return 1; }
      run "dpkg -i zabbix-release" dpkg -i "$tmp" || { rm -f "$tmp"; return 1; }
      rm -f "$tmp"
      run "apt update" apt-get update || return 1
      if [[ -n $exact ]]; then
        local full; full=$(apt-cache madison zabbix-agent2 2>/dev/null | awk -v e="$exact" '$3 ~ "^(1:)?"e"-" {print $3; exit}')
        [[ -z $full && $DRY_RUN != 1 ]] && { err "Verzija $exact nije u repou. Dostupne:"; apt-cache madison zabbix-agent2 | awk '{print "    "$3}' | head -15; return 1; }
        pkgspec="zabbix-agent2=${full:-$exact}"
      fi
    else
      # EPEL ima svoje zabbix pakete – moraju biti isključeni da ne bi bilo mešanja
      if [[ -f /etc/yum.repos.d/epel.repo ]] && ! grep -q '^excludepkgs=.*zabbix' /etc/yum.repos.d/epel.repo; then
        backup_file /etc/yum.repos.d/epel.repo
        run_sh "EPEL: isključi zabbix pakete" "sed -i '/^\[epel\]/a excludepkgs=zabbix*' /etc/yum.repos.d/epel.repo"
      fi
      run "Instalacija zabbix-release $v" "$PKG" -y install "$url" || return 1
      run "$PKG clean all" "$PKG" clean all
      [[ -n $exact ]] && pkgspec="zabbix-agent2-$exact"
    fi
    setvar ZBX_VERSION "$v"
  fi
  pkg_install "$pkgspec" || return 1
  run "enable --now zabbix-agent2" systemctl enable --now zabbix-agent2
  ok "zabbix-agent2 $(pkg_version zabbix-agent2) instaliran"
}

# Agent već postoji (npr. u vCenter templejtu): zadrži / druga verzija / deinstaliraj
zbx_manage_existing() {
  local act
  section "Postojeći zabbix-agent2"
  box "Instalirano: zabbix-agent2 $(pkg_version zabbix-agent2 || echo '?')" \
      "Zabbix repo:  $(zbx_repo_current | grep . || echo 'nije nađen')" \
      "Servis:       $(systemctl is-active zabbix-agent2 2>/dev/null)"
  act=$(choose "zabbix-agent2 je već instaliran. Šta radiš?" \
      "Zadrži – samo podesi konfiguraciju" \
      "Instaliraj drugu verziju (zameni postojeću)" \
      "Deinstaliraj zabbix-agent2" \
      "Ništa – preskoči Zabbix") || return 1
  case $act in
    Zadrži*)  return 0 ;;
    Instal*)  zbx_save_settings
              run "Stop zabbix-agent2" systemctl stop zabbix-agent2
              if [[ $OS_FAMILY == debian ]]; then run "apt purge zabbix-agent2" apt-get -y purge 'zabbix-agent2*' || return 1
              else run "$PKG remove zabbix-agent2" "$PKG" -y remove 'zabbix-agent2*' || return 1; fi
              zbx_install || return 1; return 0 ;;
    Deinst*)  zbx_uninstall; return 2 ;;
    *)        return 2 ;;
  esac
}

# Passive checks: server se javlja agentu na 10050 – port mora biti otvoren
zbx_firewall() {
  [[ $(fw_type) == none ]] && return 0
  if fw_port_open 10050/tcp; then ok "Firewall ($(fw_type)): 10050/tcp je otvoren"
  else
    warn "Firewall ($(fw_type)) ne propušta 10050/tcp – passive checks neće raditi"
    confirm "Otvoriti 10050/tcp?" && fw_allow_port 10050/tcp "Zabbix passive checks"
  fi
}

# ============================ MREŽA – zajedničko ===============================
NET_ROLLBACK="$STATE_DIR/net-rollback.sh"
NET_IP=""; NET_GW=""; NET_DNS=(); NET_SEARCH=()

# net_ask trenutna-ip trenutni-gw dns-iz-templejta search-iz-templejta
net_ask() {
  local ip mask pfx gw dns search d
  section "Nova mrežna podešavanja"
  ip=$(ask_req "IP (CIDR '10.0.0.5/24' ili 'IP MASKA')" "$(getvar NEW_IP)" "trenutno: $1") || return 1
  if [[ $ip == *" "* ]]; then
    read -r ip mask <<<"$ip"
    pfx=$(mask2cidr "$mask") || { err "Neispravna maska $mask"; return 1; }
    ip="$ip/$pfx"; info "→ $ip"
  fi
  [[ $ip == */* ]] || { err "Fali prefiks (/24...)"; return 1; }
  valid_ip "${ip%/*}" && [[ ${ip#*/} =~ ^[0-9]+$ ]] && ((${ip#*/} <= 32)) || { err "Neispravna IP adresa"; return 1; }
  gw=$(ask_req "Gateway" "$(getvar NEW_GW)" "trenutno: $2") || return 1
  valid_ip "$gw" || { err "Neispravan gateway"; return 1; }
  dns=$(ask_req "DNS (zarezom) – Enter = zadrži iz templejta" "$3" "npr. 10.0.0.53, 10.0.0.54") || return 1
  read -ra NET_DNS <<<"$(tr ',;' '  ' <<<"$dns")"
  for d in "${NET_DNS[@]}"; do valid_ip "$d" || { err "Neispravan DNS: $d"; return 1; }; done
  search=$(ask "Search domen(i), opciono – Enter = zadrži" "$4") || return 1
  read -ra NET_SEARCH <<<"$(tr ',;' '  ' <<<"$search")"
  NET_IP=$ip; NET_GW=$gw
}

# net_apply iface "telo rollback skripte (sh)" komanda-za-primenu...
net_apply() {
  local iface=$1 rb=$2 mode secs ip=$NET_IP gw=$NET_GW; shift 2
  section "Primena"
  mode=$(choose "Kako primeniti?" \
    "Apply sa AUTO-ROLLBACK-om (preporučeno preko SSH)" \
    "Apply odmah, bez rollback-a (vCenter konzola)" \
    "Ne primenjuj sada (važi posle reboot-a)") || return 1
  case $mode in
    *ROLLBACK*)
      secs=$(ask_req "Rollback za koliko sekundi ako ne potvrdiš" "$NETPLAN_ROLLBACK_SEC_DEFAULT") || return 1
      if [[ $DRY_RUN == 1 ]]; then
        warn "DRY-RUN – rollback (${secs}s) i primena nisu pokrenuti"; dim "  rollback:"; echo "$rb" | sed 's/^/    /'
        dim "  primena: $*"; return 0
      fi
      mkdir -p "${NET_ROLLBACK%/*}"
      { echo '#!/bin/sh'; echo "$rb"
        echo "echo \"[\$(date '+%F %T')] MREŽNI ROLLBACK izvršen\" >> \"$LOG_FILE\""; } > "$NET_ROLLBACK"
      chmod +x "$NET_ROLLBACK"
      systemctl stop "$ROLLBACK_UNIT.timer" &>/dev/null; systemctl reset-failed "$ROLLBACK_UNIT" &>/dev/null
      run "Rollback zakazan za ${secs}s" systemd-run --unit="$ROLLBACK_UNIT" --on-active="${secs}s" "$NET_ROLLBACK" || return 1
      gum style --border thick --border-foreground "$C_WARN" --padding "1 2" \
        "SSH veza na staroj IP će sada verovatno pući." \
        "1. U vCenter-u prebaci mrežni adapter na novi VLAN / Port Group" \
        "2. Poveži se na novu IP: ssh <user>@${ip%/*}" \
        "3. Pokreni ponovo: sudo vm-provision  →  potvrdi novu mrežu" \
        "Ako ne potvrdiš za ${secs}s, stara mreža se vraća automatski."
      confirm "Primeniti sada?" || { systemctl stop "$ROLLBACK_UNIT.timer"; return 1; }
      systemctl reset-failed vmprov-net-apply &>/dev/null
      systemd-run --unit=vmprov-net-apply --collect "$@"
      sleep 4
      ip -br a show "$iface"; ip route show default
      if ping -c2 -W2 "$gw" &>/dev/null; then ok "Gateway $gw odgovara"; else warn "Gateway $gw ne odgovara (VLAN u vCenter-u?)"; fi
      confirm_network
      ;;
    *bez*)
      confirm "Primeniti odmah (bez rollback-a)?" || return 1
      run "Primena: $*" "$@" || return 1
      [[ $DRY_RUN == 1 ]] && return 0
      sleep 3; ip -br a show "$iface"; ip route show default
      ping -c2 -W2 "$gw" &>/dev/null && ok "Gateway $gw odgovara" || warn "Gateway $gw ne odgovara (VLAN u vCenter-u?)"
      ;;
    *) ok "Konfiguracija snimljena – primeniće se pri sledećem boot-u" ;;
  esac
  return 0
}

cloudinit_disable_net() {
  [[ -d /etc/cloud/cloud.cfg.d ]] || return 0
  run_sh "cloud-init: ne dira mrežu" "echo 'network: {config: disabled}' > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg"
}

step_network() {
  case $NET_BACKEND in
    netplan) step_netplan ;;
    nm)      step_nm ;;
    *)       err "Ne prepoznajem upravljanje mrežom (nema netplan ni nmcli)"; return 1 ;;
  esac
}

# ============================ MREŽA – NetworkManager (RHEL) ====================
nm_get() { nmcli -g "$2" connection show "$1" 2>/dev/null; }

step_nm() {
  local ifaces iface def_if con uuid cur_method cur_addrs cur_ip cur_gw cur_dns cur_search dns_src file nb rb
  local raw_gw raw_dns raw_search
  local -a cons
  mapfile -t ifaces < <(ip -o link show | awk -F': ' '$2!="lo"{print $2}' | cut -d@ -f1)
  def_if=$(ip route show default | awk '{print $5; exit}')
  section "Trenutna mreža (NetworkManager)"
  ip -br a; ip route show default
  nmcli -f NAME,UUID,TYPE,DEVICE connection show 2>/dev/null

  iface=$(gum choose --header "Mrežni interfejs" --selected "${def_if:-${ifaces[0]}}" "${ifaces[@]}") || return 1
  con=$(nmcli -g GENERAL.CONNECTION device show "$iface" 2>/dev/null)
  if [[ -z $con || $con == "--" ]]; then
    mapfile -t cons < <(nmcli -g NAME connection show 2>/dev/null)
    ((${#cons[@]})) || { err "Nema NetworkManager konekcija"; return 1; }
    con=$(choose "$iface nema aktivnu konekciju – koju menjaš?" "${cons[@]}") || return 1
  fi
  uuid=$(nm_get "$con" connection.uuid)
  cur_method=$(nm_get "$con" ipv4.method)
  cur_addrs=$(nm_get "$con" ipv4.addresses)
  cur_ip=$(cut -d, -f1 <<<"$cur_addrs" | xargs)
  [[ -z $cur_ip ]] && cur_ip=$(ip -o -4 addr show dev "$iface" | awk '{print $4; exit}')
  raw_gw=$(nm_get "$con" ipv4.gateway); raw_dns=$(nm_get "$con" ipv4.dns); raw_search=$(nm_get "$con" ipv4.dns-search)
  cur_gw=$raw_gw
  [[ -z $cur_gw ]] && cur_gw=$(ip route show default dev "$iface" 2>/dev/null | awk '{print $3; exit}')
  # DNS/search iz konekcije templejta (izvor istine); resolv.conf samo kao rezerva
  cur_dns=$(sed 's/,/, /g' <<<"$raw_dns")
  cur_search=$(sed 's/,/, /g' <<<"$raw_search")
  if [[ -n $cur_dns ]]; then dns_src="iz NM konekcije (templejt)"
  else
    cur_dns=$(awk '/^nameserver/{print $2}' /etc/resolv.conf 2>/dev/null | paste -sd, - | sed 's/,/, /g')
    [[ -n $cur_dns ]] && dns_src="iz /etc/resolv.conf (u konekciji nije nađen)" || dns_src="NIJE PRONAĐEN – unesi ručno"
  fi
  box "Konekcija: $con  ($iface, $cur_method)" \
      "IP:       ${cur_ip:-?}" "Gateway:  ${cur_gw:-?}" \
      "DNS:      ${cur_dns:-?}   ← $dns_src" \
      "Search:   ${cur_search:-(nema)}"

  net_ask "$cur_ip" "$cur_gw" "$cur_dns" "$cur_search" || return 1

  section "Izmene (staro → novo)"
  box "Konekcija:  $con" \
      "Metod:      $cur_method  →  manual" \
      "IP:         ${cur_addrs:-—}  →  $NET_IP" \
      "Gateway:    ${cur_gw:-—}  →  $NET_GW" \
      "DNS:        ${cur_dns:-—}  →  ${NET_DNS[*]}" \
      "Search:     ${cur_search:-—}  →  ${NET_SEARCH[*]:-—}"
  confirm "Snimiti izmene u konekciju '$con'?" || return 1

  section "Bekap i upis"
  nb="$BACKUP_DIR/networkmanager"; mkdir -p "$nb"
  file=$(nmcli -g UUID,FILENAME connection show 2>/dev/null | awk -F: -v u="$uuid" '$1==u{print $2}')
  nmcli connection show "$uuid" > "$nb/$uuid.txt" 2>/dev/null
  if [[ -n $file && -f $file ]]; then cp -a "$file" "$nb/"; ok "Bekap: $nb/$(basename "$file")"
  else ok "Bekap podešavanja: $nb/$uuid.txt"; fi
  log "BACKUP NM $con ($uuid) -> $nb"
  setvar NET_BACKUP "$nb"
  cloudinit_disable_net
  run "nmcli connection modify $con" nmcli connection modify "$uuid" \
      ipv4.method manual ipv4.addresses "$NET_IP" ipv4.gateway "$NET_GW" \
      ipv4.dns "$(IFS=,; echo "${NET_DNS[*]}")" ipv4.dns-search "$(IFS=,; echo "${NET_SEARCH[*]}")" \
      ipv4.ignore-auto-dns yes connection.autoconnect yes || return 1
  setvar NEW_IP "$NET_IP"; setvar NEW_GW "$NET_GW"

  # rollback: vrati fajl konekcije (ako postoji), inače stare vrednosti preko nmcli
  if [[ -n $file && -f $nb/$(basename "$file") ]]; then
    rb="cp -a '$nb/$(basename "$file")' '$file'
nmcli connection reload
nmcli connection up '$uuid'"
  else
    rb="nmcli connection modify '$uuid' ipv4.method '$cur_method' ipv4.addresses '$cur_addrs' ipv4.gateway '$raw_gw' ipv4.dns '$raw_dns' ipv4.dns-search '$raw_search'
nmcli connection up '$uuid'"
  fi
  net_apply "$iface" "$rb" nmcli connection up "$uuid"
}

# ============================ PROFIL: templejt ili čist sistem =================
# Mašina iz templejta već ima open-vm-tools, zabbix-agent2, Cynet i usera iz templejta.
# Ako nedostaje bar 3 od 4 – sistem je podignut od nule.
SYS_PROFILE=""
sys_missing() {  # ispisuje šta nedostaje (po jedna stavka u redu)
  pkg_installed open-vm-tools || echo "open-vm-tools"
  pkg_installed zabbix-agent2 || svc_exists zabbix-agent2 || echo "zabbix-agent2"
  cy_installed                || echo "Cynet"
  id "$OLD_USER_DEFAULT" &>/dev/null || echo "user $OLD_USER_DEFAULT (iz templejta)"
}
detect_profile() {
  local n; n=$(sys_missing | wc -l)
  if ((n >= 3)); then SYS_PROFILE=fresh; else SYS_PROFILE=template; fi
}
profile_name() { [[ $SYS_PROFILE == fresh ]] && echo "čist sistem (od nule)" || echo "iz templejta"; }

# Kandidati za instalaciju: "prikaz|paket|razlog"
base_candidates() {
  local virt; virt=$(systemd-detect-virt 2>/dev/null || echo none)
  if [[ $virt == vmware ]] && ! pkg_installed open-vm-tools; then echo "open-vm-tools|open-vm-tools|VMware gost: vCenter vidi IP/hostname, čist shutdown, quiesce snapshot"; fi
  command -v lvs      >/dev/null || echo "lvm2|lvm2|LVM (diskovi)"
  command -v parted   >/dev/null || echo "parted|parted|particije za nove diskove"
  command -v growpart >/dev/null || echo "growpart|$(pkg_name growpart)|proširenje particije"
  command -v curl     >/dev/null || echo "curl|curl|preuzimanje (Zabbix repo, provere)"
  command -v git      >/dev/null || echo "git|git|ažuriranje vm-provision skripte"
  [[ $(ntp_backend) == none ]]   && echo "chrony|chrony|NTP – tačno vreme"
  if [[ $OS_FAMILY == rhel ]] && selinux_enforcing && ! command -v semanage >/dev/null; then
    echo "semanage|$(pkg_name semanage)|SELinux konteksti (Samba share)"
  fi
  return 0
}

step_base() {
  local -a cand names sel_pkgs
  local line sel n p
  section "Profil sistema"
  box "Profil: $(profile_name)" "Nedostaje: $(sys_missing | paste -sd, - | sed 's/,/, /g' | sed 's/^$/ništa/')" \
      "Virtualizacija: $(systemd-detect-virt 2>/dev/null || echo nepoznato)"
  [[ $SYS_PROFILE == fresh ]] && info "Sistem je podignut od nule – zabbix-agent2 se instalira u koraku $(step_no step_zabbix), Cynet u koraku $(step_no step_cynet)."

  section "Osnovni paketi"
  mapfile -t cand < <(base_candidates)
  if ((${#cand[@]} == 0)); then ok "Svi osnovni paketi su već instalirani"; return 0; fi
  names=()
  # gum --selected razdvaja stavke zarezom – zato u nazivima nema zareza
  for line in "${cand[@]}"; do names+=("${line%%|*} – $(cut -d'|' -f3 <<<"$line" | tr ',' ';')"); done
  echo
  sel=$(gum choose --no-limit --header "Space = označi/odznači, Enter = instaliraj označeno" \
        --selected "$(IFS=,; echo "${names[*]}")" "${names[@]}") || return 1
  [[ -z $sel ]] && { dim "  ništa nije izabrano"; return 0; }
  sel_pkgs=()
  while read -r n; do
    [[ -z $n ]] && continue
    for line in "${cand[@]}"; do [[ $n == "${line%%|*} –"* ]] && sel_pkgs+=("$(cut -d'|' -f2 <<<"$line")"); done
  done <<<"$sel"
  ((${#sel_pkgs[@]})) || return 0
  pkg_install "${sel_pkgs[@]}" || return 1
  for p in "${sel_pkgs[@]}"; do
    case $p in
      open-vm-tools) run "enable --now open-vm-tools" systemctl enable --now "$( [[ $OS_FAMILY == rhel ]] && echo vmtoolsd || echo open-vm-tools )" ;;
      chrony)        run "enable --now chrony" systemctl enable --now "$(chrony_svc)" ;;
    esac
  done
  [[ $DRY_RUN == 1 ]] || { svc_exists vmtoolsd && svc_check vmtoolsd; }
  return 0
}

# ============================ CYNET: mreža, kernel i sysdig =====================
# Adrese koje Cynet agent mora da dosegne (443). Dopuni po potrebi.
# Uz ove, proveravaju se i adrese nađene u CynetEPSArguments.txt izabranog domena.
CYNET_HOSTS=(cdn.cynet.com sav.cynet.com)
# sysdig/scap/falco kao ceo deo imena paketa (razdvojeno -/_ ili na kraju), da "landscape" ne upada
CY_SYSDIG_RE='(^|[-_])(sysdig|scap|falco)([-_]|$)'

# host[:port] → da li odgovara (DNS + TCP; preko proxy-ja ako je podešen)
host_reachable() {
  local h=${1%%:*} p=443 proxy
  [[ $1 == *:* ]] && p=${1##*:}
  proxy=$(apt_proxy)
  if command -v curl >/dev/null; then
    # bilo koji HTTP odgovor (i 403/404) znači da je server dostupan
    curl -sS -o /dev/null --connect-timeout 8 -m 15 ${proxy:+-x "$proxy"} "https://$h:$p/" 2>/dev/null && return 0
    [[ -n $proxy ]] && return 1
  fi
  getent ahosts "$h" >/dev/null || return 2
  tcp_ok "$h" "$p"
}

# Adrese iz CynetEPSArguments.txt (URL-ovi i imena servera)
cy_args_hosts() {
  local f=${1:-}
  [[ -f $f ]] || return 0
  grep -oE '(https?://)?[A-Za-z0-9]([A-Za-z0-9-]*\.)+[A-Za-z]{2,}(:[0-9]+)?' "$f" 2>/dev/null \
    | sed -E 's#^https?://##' | grep -viE '\.(txt|deb|rpm|sh|lua|exe|msi)$' | sort -u
}

cy_net_check() {  # cy_net_check [putanja do CynetEPSArguments.txt]
  local h rc bad=0
  local -a hosts=("${CYNET_HOSTS[@]}")
  mapfile -t -O "${#hosts[@]}" hosts < <(cy_args_hosts "${1:-}")
  section "Cynet – dostupnost servera"
  [[ -n $(apt_proxy) ]] && dim "  preko proxy-ja: $(apt_proxy)"
  for h in $(printf '%s\n' "${hosts[@]}" | awk '!s[$0]++'); do
    host_reachable "$h"; rc=$?
    case $rc in
      0) ok "$h – dostupan" ;;
      2) err "$h – DNS ne razrešava"; bad=1 ;;
      *) err "$h – nema veze (firewall / proxy?)"; bad=1 ;;
    esac
  done
  ((bad)) && warn "Cynet agent neće moći da se registruje/ažurira dok ove adrese nisu dostupne (TCP 443)."
  return $bad
}

# GA (osnovni) kernel po verziji Ubuntu-a; noviji kernel = HWE
ubuntu_ga_kernel() { case $OS_VER in 20.04) echo 5.4 ;; 22.04) echo 5.15 ;; 24.04) echo 6.8 ;; 26.04) echo 7.0 ;; esac; }
kernel_is_hwe() {
  [[ $OS_FAMILY == debian ]] || return 1
  local ga run; ga=$(ubuntu_ga_kernel); run=$(uname -r | cut -d. -f1,2)
  [[ -n $ga && $run != "$ga" ]]
}
kernel_headers_ok() { [[ -d /lib/modules/$(uname -r)/build ]]; }
sysdig_dkms_line() { command -v dkms >/dev/null && dkms status 2>/dev/null | grep -iE 'scap|sysdig|falco'; }
sysdig_module_loaded() { lsmod 2>/dev/null | grep -qE '^(scap|sysdig_probe|falco)\b'; }

# Kernel + sysdig (Cynet) – sve provere i ponuđena rešenja
cy_kernel_check() {
  local kr ga flavor dk pkgs hdr mod broken act
  section "Kernel i sysdig (Cynet)"
  kr=$(uname -r); ga=$(ubuntu_ga_kernel)
  flavor="—"; [[ $OS_FAMILY == debian ]] && { kernel_is_hwe && flavor="HWE (noviji od GA $ga)" || flavor="GA"; }
  pkgs=$(pkg_find "$CY_SYSDIG_RE")
  dk=$(sysdig_dkms_line)
  kernel_headers_ok && hdr="da" || hdr="NE"
  sysdig_module_loaded && mod="da" || mod="ne"
  broken=""; [[ $OS_FAMILY == debian ]] && broken=$(dpkg --audit 2>/dev/null | grep -iE "$CY_SYSDIG_RE")
  box "Kernel:           $kr  ($flavor)" \
      "Kernel headers:   $hdr" \
      "sysdig paketi:    ${pkgs:-nema}" \
      "DKMS:             ${dk:-nema podataka}" \
      "Modul učitan:     $mod" \
      "dpkg nedovršeno:  ${broken:+DA – $broken}${broken:-ne}"
  [[ -z $pkgs ]] && { ok "sysdig nije zasebno instaliran – Cynet sam rešava drajver (kernel modul ili eBPF)."; return 0; }

  # sve u redu?
  if [[ -z $broken && $hdr == da ]] && grep -q "$kr" <<<"$dk" && grep -qi installed <<<"$dk"; then
    ok "sysdig DKMS modul je izgrađen za $kr"; return 0
  fi
dim "  DKMS kernel modul nije izgrađen za kernel $kr. To obično NIJE problem: Cynet/sysdig u tom"
  dim "  slučaju sam pređe na eBPF ili skine odgovarajući drajver. Popravka ispod je opciona –"
  dim "  koristi je samo ako Cynet prijavljuje problem sa drajverom."
  local lg; lg=$(ls -1t /var/lib/dkms/{scap,sysdig}/*/build/make.log 2>/dev/null | head -1)
  [[ -n $lg ]] && dim "  DKMS log: $lg"
  while true; do
    local -a kopts=()
    [[ $hdr == NE ]] && kopts+=("Instaliraj kernel headers za $kr")
    kopts+=("Ponovo izgradi DKMS modul za $kr (+ dovrši dpkg)")
    kernel_is_hwe && [[ $OS_VER == 22.04 || $OS_VER == 24.04 ]] && kopts+=("Pređi na GA kernel ($ga) – podrazumevani pri boot-u")
    kopts+=("Prikaži DKMS log" "Ništa – nastavi")
    act=$(choose "Kernel modul za sysdig (opciono – Cynet radi i preko eBPF-a)" "${kopts[@]}") || return 1
    case $act in
      "Instaliraj kernel headers"*)
        if [[ $OS_FAMILY == debian ]]; then pkg_install "linux-headers-$kr" && hdr=da
        else pkg_install "kernel-devel-$kr" && hdr=da; fi ;;
      "Ponovo izgradi"*)
        if ! command -v dkms >/dev/null; then
          warn "dkms nije instaliran (bez njega se modul ne može izgraditi)"
          confirm "Instalirati dkms$([[ $hdr == NE ]] && echo ' i kernel headers')?" || continue
          pkg_install dkms || return 1
          [[ $hdr == NE ]] && { pkg_install "$([[ $OS_FAMILY == debian ]] && echo "linux-headers-$kr" || echo "kernel-devel-$kr")" && hdr=da; }
          command -v dkms >/dev/null || { err "dkms i dalje nije dostupan"; continue; }
        fi
        run_sh "Brisanje starih crash izveštaja" "rm -f /var/crash/*.crash"
        run "dkms autoinstall -k $kr" dkms autoinstall -k "$kr"
        [[ $OS_FAMILY == debian ]] && run "dpkg --configure -a" dpkg --configure -a
        [[ $DRY_RUN == 1 ]] && return 0
        dk=$(sysdig_dkms_line); echo "$dk"
        grep -q "$kr" <<<"$dk" && grep -qi installed <<<"$dk" && { ok "DKMS modul izgrađen"; run "modprobe scap" modprobe scap; return 0; }
        err "Izgradnja i dalje ne prolazi – ova verzija sysdig-a verovatno ne podržava kernel $kr" ;;
      "Pređi na GA"*) kernel_switch_ga && return 0 ;;
      "Prikaži DKMS log"*) tail -n 40 "$(ls -1t /var/lib/dkms/{scap,sysdig}/*/build/make.log 2>/dev/null | head -1)" 2>/dev/null || dim "  nema loga" ;;
      *) return 0 ;;
    esac
  done
}

# Ubuntu: instaliraj GA kernel, ukloni HWE meta paket (nema više automatskog prelaska na HWE),
# i postavi GA kernel kao podrazumevani u GRUB-u. HWE kernel ostaje instaliran kao rezerva.
kernel_switch_ga() {
  local ga meta_hwe gaver entry
  ga=$(ubuntu_ga_kernel); meta_hwe="linux-generic-hwe-$OS_VER"
  box "Prelazak na GA kernel $ga (Ubuntu $OS_VER)" \
      "1. apt install linux-generic (GA kernel + headers)" \
      "2. apt remove $meta_hwe (bez automatskog prelaska na HWE)" \
      "3. GRUB: podrazumevani kernel = najnoviji $ga" \
      "4. reboot (na kraju)  – HWE kernel ostaje kao rezerva u GRUB meniju"
  confirm "Nastaviti?" || return 1
  pkg_install linux-generic || return 1
  pkg_installed "$meta_hwe" && run "apt remove $meta_hwe" apt-get -y remove "$meta_hwe"
  if [[ $DRY_RUN == 1 ]]; then warn "DRY-RUN – GRUB se ne menja"; return 0; fi
  gaver=$(ls -1 /boot/vmlinuz-"$ga".* 2>/dev/null | sed 's#.*/vmlinuz-##' | sort -V | tail -1)
  [[ -n $gaver ]] || { err "GA kernel $ga nije nađen u /boot"; return 1; }
  entry="Advanced options for Ubuntu>Ubuntu, with Linux $gaver"
  backup_file /etc/default/grub
  run_sh "GRUB_DEFAULT → $gaver" "sed -i 's|^GRUB_DEFAULT=.*|GRUB_DEFAULT=\"$entry\"|' /etc/default/grub"
  run "update-grub" update-grub || return 1
  run "linux-headers-$gaver" apt-get install -y "linux-headers-$gaver"
  ok "Posle reboot-a radi kernel $gaver. Proveri: uname -r, pa ponovo korak $(step_no step_cynet) (provera)."
  warn "Reboot je potreban – ponuđen je u koraku $(step_no step_final), ili odmah: systemctl reboot"
}

# ============================ ZATVARANJE TEMPLEJTA (seal) =======================
# Radi se SAMO na templejt mašini, pre gašenja i pretvaranja u templejt u vCenter-u.
seal_template() {
  local w sel item
  local -a items
  clear; header "Zatvaranje templejta (seal)"
  gum style --border thick --border-foreground "$C_ERR" --padding "1 2" \
    "Ovo se radi SAMO na TEMPLEJT mašini, pre gašenja i Convert to Template." \
    "Briše istoriju, logove, identitet mašine (machine-id, SSH ključeve...) i status skripte," \
    "da bi svaki klon krenuo čist. Na običnoj mašini ovo NE pokreći."
  w=$(ask "Upiši TEMPLEJT za potvrdu" "" "TEMPLEJT") || return 1
  [[ $w == TEMPLEJT ]] || { warn "Odustato"; return 1; }

  items=(
    "Ažuriraj vm-provision skriptu (git pull)"
    "Očisti keš paketa (apt/dnf clean)"
    "Obriši logove (journal · /var/log · wtmp/btmp/lastlog)"
    "Obriši bash istoriju svih usera"
    "Obriši /tmp i /var/tmp"
    "Isprazni machine-id (svaki klon dobija novi pri boot-u)"
    "Obriši random-seed"
    "Obriši SSH host ključeve (+ automatsko pravljenje novih pri boot-u)"
    "Obriši status · log · bekapove i izveštaje vm-provision-a"
  )
  command -v cloud-init >/dev/null && items+=("cloud-init clean (cloud-init kreće iz početka na klonu)")
  sel=$(gum choose --no-limit --header "Space = označi/odznači, Enter = izvrši označeno" \
        --selected "$(IFS=,; echo "${items[*]:0:9}")" "${items[@]}") || return 1
  [[ -z $sel ]] && return 0
  while read -r item; do
    [[ -z $item ]] && continue
    section "$item"
    case $item in
      Ažuriraj*) self_update --no-restart ;;
      "Očisti keš"*)
        if [[ $OS_FAMILY == debian ]]; then run "apt autoremove" apt-get -y autoremove --purge; run "apt clean" apt-get clean
        else run "$PKG autoremove" "$PKG" -y autoremove; run "$PKG clean all" "$PKG" clean all; fi ;;
      "Obriši logove"*)
        run "journalctl --rotate" journalctl --rotate
        run "journalctl --vacuum-time=1s" journalctl --vacuum-time=1s
        run_sh "Rotirani logovi (*.gz, *.1, *.old)" "find /var/log -type f \( -name '*.gz' -o -name '*.[0-9]' -o -name '*.old' \) -delete"
        run_sh "Pražnjenje logova u /var/log" "find /var/log -type f \( -name '*.log' -o -name 'messages' -o -name 'secure' -o -name 'syslog' -o -name 'wtmp' -o -name 'btmp' -o -name 'lastlog' \) -exec truncate -s 0 {} +" ;;
      "Obriši bash"*)
        run_sh "bash istorija (root i /home/*)" "for f in /root/.bash_history /home/*/.bash_history; do [ -f \"\$f\" ] && : > \"\$f\"; done"
        dim "  trenutna sesija: na kraju izađi sa 'history -c && history -w && unset HISTFILE && exit'" ;;
      "Obriši /tmp"*) run_sh "/tmp i /var/tmp" "find /tmp /var/tmp -mindepth 1 -xdev -delete 2>/dev/null; true" ;;
      "Isprazni machine-id"*)
        run_sh "machine-id → prazan" ": > /etc/machine-id && rm -f /var/lib/dbus/machine-id && ln -sf /etc/machine-id /var/lib/dbus/machine-id" ;;
      "Obriši random-seed"*) run "random-seed" rm -f /var/lib/systemd/random-seed ;;
      "Obriši SSH"*)
        # bez ključeva sshd ne bi startovao – servis ih pravi pri prvom boot-u klona (pre sshd)
        run_sh "Servis vmprov-ssh-keygen (novi ključevi pri boot-u)" "printf '%s\n' '[Unit]' 'Description=vm-provision: novi SSH host kljucevi ako ne postoje' 'ConditionPathExistsGlob=!/etc/ssh/ssh_host_*_key' 'Before=ssh.service sshd.service ssh.socket' '' '[Service]' 'Type=oneshot' 'ExecStart=/usr/bin/ssh-keygen -A' '' '[Install]' 'WantedBy=multi-user.target' > /etc/systemd/system/vmprov-ssh-keygen.service && systemctl daemon-reload && systemctl enable vmprov-ssh-keygen.service"
        run_sh "Brisanje SSH host ključeva" "rm -f /etc/ssh/ssh_host_*" ;;
      "Obriši status"*)
        run_sh "Status, bekapovi i izveštaji vm-provision-a" "find '$STATE_DIR' -mindepth 1 ! -name .lock -delete; rm -rf '$BACKUP_ROOT' '$REPORT_DIR'/vm-provision-report-*.txt; : > '$LOG_FILE'" ;;
      cloud-init*) run "cloud-init clean --logs" cloud-init clean --logs ;;
    esac
  done <<<"$sel"
  section "Gotovo"
  ok "Templejt je očišćen."
  dim "  Sledeće: ugasi mašinu i u vCenter-u: Convert to Template (ili Clone to Template)."
  if confirm "Ugasiti mašinu sada (poweroff)?"; then
    dim "  istorija ove sesije se ne čuva"; unset HISTFILE
    run "poweroff" systemctl poweroff
  fi
}

# ============================ AŽURIRANJE SKRIPTE ================================
self_update() {
  local dir cur new n
  dir=$(dirname "$(readlink -f "$0")")
  if ! git -C "$dir" rev-parse --git-dir &>/dev/null; then
    err "$dir nije git repo – ažuriraj ručno (vidi UPUTSTVO, poglavlje 11)"; return 1
  fi
  cur=$(git -C "$dir" log -1 --format='%h %cs')
  info "Trenutna verzija: $cur"
  run_tty "git fetch" git -C "$dir" fetch origin || { err "Nema veze sa GitHub-om (ili treba token za privatan repo)"; return 1; }
  n=$(git -C "$dir" rev-list --count HEAD..origin/main 2>/dev/null || echo 0)
  if [[ $DRY_RUN != 1 && $n == 0 ]] && git -C "$dir" merge-base --is-ancestor origin/main HEAD 2>/dev/null; then
    ok "Već je najnovija verzija ($cur)"; return 0
  fi
  info "Nove izmene ($n):"; git -C "$dir" log --oneline HEAD..origin/main 2>/dev/null | head -15 | sed 's/^/    /'
  confirm "Preuzeti novu verziju?" || return 1
  if ! run "git pull --ff-only" git -C "$dir" pull --ff-only origin main; then
    warn "Istorija se razlikuje (lokalne izmene ili promenjena istorija na GitHub-u)."
    confirm "Zameniti lokalnu kopiju verzijom sa GitHub-a? (lokalne izmene se gube)" || return 1
    run "git reset --hard origin/main" git -C "$dir" reset --hard origin/main || return 1
  fi
  git -C "$dir" config pull.ff only
  new=$(git -C "$dir" log -1 --format='%h %cs')
  ok "Ažurirano: $cur → $new"
  [[ ${1:-} == --no-restart || $DRY_RUN == 1 ]] && return 0
  confirm "Pokrenuti novu verziju odmah?" && { flock -u 9 2>/dev/null; exec "$0"; }
  return 0
}

# ============================ DIJAGNOSTIKA AGENATA (Cynet + Zabbix) =============
# Ne oslanja se na unapred upisane adrese: gleda sa kim agent STVARNO razgovara (ss),
# šta piše u njegovoj konfiguraciji na disku, status servisa i greške u journal-u.

# Udaljene adrese sa kojima su procesi servisa trenutno povezani (IP:port)
svc_remote_peers() {
  local s=$1 pids p
  pids=$(systemctl show -p MainPID --value "$s" 2>/dev/null)
  [[ -z $pids || $pids == 0 ]] && return 0
  # glavni proces + deca (Cynet ima više procesa)
  pids="$pids $(pgrep -P "$pids" 2>/dev/null | xargs)"
  for p in $pids; do
    ss -tnpH state established 2>/dev/null | grep -F "pid=$p," | awk '{print $4}'
  done | sort -u
}
# IP → ime (reverse DNS), ako postoji
ip_name() { getent hosts "${1%:*}" 2>/dev/null | awk '{print $2; exit}'; }
# Kratka DNS provera imena (dig ako postoji, inače getent)
dns_lookup() {
  if command -v dig >/dev/null; then dig +short "$1" 2>/dev/null | head -3 | xargs
  else getent ahosts "$1" 2>/dev/null | awk '{print $1}' | sort -u | head -3 | xargs; fi
}
# Greške u journal-u servisa od poslednjeg boot-a
svc_journal_errors() { journalctl -u "$1" -b -p warning --no-pager -o short-iso 2>/dev/null | tail -n "${2:-10}"; }

# Cynet konfiguracija na disku: folder programa iz ExecStart-a → imena servera u konfiguraciji
cy_conf_hosts() {
  local exe dir
  exe=$(systemctl show -p ExecStart --value cyservice 2>/dev/null | grep -oE 'path=[^ ;]+' | head -1 | cut -d= -f2)
  [[ -z $exe ]] && exe=$(systemctl show -p ExecStart --value cyservice 2>/dev/null | grep -oE '/[^ ;]+' | head -1)
  [[ -n $exe ]] || return 0
  dir=$(dirname "$exe")
  # nikad ne pretražuj koren ili sistemske foldere – samo folder Cynet programa
  [[ -d $dir && $dir != / && $dir != /usr/bin && $dir != /usr/sbin && $dir != /bin && $dir != /sbin ]] || return 0
  echo "# $dir"
  find "$dir" -maxdepth 2 -type f -size -2M \( -iname '*.conf' -o -iname '*.cfg' -o -iname '*.json' -o -iname '*.ini' -o -iname '*.txt' -o -iname '*.xml' -o -iname '*.yaml' \) \
    -exec grep -ohiE '([a-z0-9-]+\.)+cynet\.com|https?://[^ "<>]+' {} + 2>/dev/null | sed -E 's#^https?://##; s#/.*##' | sort -u
}

diag_cynet() {
  local peers p n hosts h
  section "Cynet – servis"
  if ! svc_exists cyservice; then warn "cyservice ne postoji – Cynet nije instaliran"; return 1; fi
  svc_check cyservice
  section "Cynet – greške u journal-u (od boot-a)"
  n=$(svc_journal_errors cyservice 100 | grep -vc '^-- ')
  if ((n > 0)); then warn "$n upozorenja/grešaka:"; svc_journal_errors cyservice 10 | sed 's/^/    /'
  else ok "Nema upozorenja ni grešaka u journal-u"; fi
  section "Cynet – sa kim agent STVARNO razgovara (ss)"
  mapfile -t peers < <(svc_remote_peers cyservice)
  if ((${#peers[@]})); then
    for p in "${peers[@]}"; do ok "$p  ${p:+$(ip_name "$p")}"; done
  else
    warn "Nema uspostavljenih konekcija – agent ne razgovara sa Cynet serverom (mreža, proxy ili agent ne radi)"
  fi
  section "Cynet – adrese iz konfiguracije i DNS"
  mapfile -t hosts < <({ cy_conf_hosts; printf '%s\n' "${CYNET_HOSTS[@]}"; } | awk '!s[$0]++')
  for h in "${hosts[@]}"; do
    [[ $h == \#* ]] && { dim "  konfiguracija: ${h#\# }"; continue; }
    [[ -z $h ]] && continue
    if [[ -n $(dns_lookup "$h") ]]; then
      if host_reachable "$h"; then ok "$h → $(dns_lookup "$h")  (443 dostupan)"
      else warn "$h → $(dns_lookup "$h")  (443 NIJE dostupan)"; fi
    else err "$h – DNS ne razrešava"; fi
  done
  dim "  Napomena: ako nema konekcija, a DNS i 443 rade, proveri status agenta u Cynet konzoli (Endpoints)."
  [[ -n $(pkg_find "$CY_SYSDIG_RE") ]] && cy_kernel_check
  dim "  Detaljna provera agenata (konekcije, DNS, greške): meni → ✚ Dijagnostika agenata, ili: sudo vm-provision --diag"
  return 0
}

diag_zabbix() {
  local peers p n srv act h port lg
  section "Zabbix agent2 – servis"
  if ! svc_exists zabbix-agent2; then warn "zabbix-agent2 ne postoji"; return 1; fi
  svc_check zabbix-agent2
  section "Zabbix agent2 – lokalni test"
  if command -v zabbix_agent2 >/dev/null; then
    zabbix_agent2 -t agent.ping 2>/dev/null | sed 's/^/    /'
    zabbix_agent2 -t agent.hostname 2>/dev/null | sed 's/^/    /'
    zabbix_agent2 -t agent.version 2>/dev/null | sed 's/^/    /'
  fi
  section "Zabbix agent2 – konfiguracija"
  srv=$(zbx_get Server); act=$(zbx_get ServerActive)
  box "Server=        ${srv:-—}   (passive: server se javlja agentu na 10050)" \
      "ServerActive=  ${act:-isključeno}   (active: agent šalje serveru na 10051)" \
      "Hostname=      $(zbx_get Hostname | sed 's/^$/(automatski: ime mašine)/')"
  section "Zabbix agent2 – mreža"
  if ss -tlnH 2>/dev/null | grep -q ':10050 '; then ok "Sluša na 10050 (passive)"; else err "NE sluša na 10050"; fi
  if [[ $(fw_type) != none ]]; then fw_port_open 10050/tcp && ok "Firewall ($(fw_type)) propušta 10050/tcp" || err "Firewall ($(fw_type)) NE propušta 10050/tcp"; fi
  mapfile -t peers < <(svc_remote_peers zabbix-agent2; ss -tnH state established '( sport = :10050 )' 2>/dev/null | awk '{print $4}')
  if ((${#peers[@]})); then for p in $(printf '%s\n' "${peers[@]}" | sort -u); do ok "konekcija: $p  $(ip_name "$p")"; done
  else dim "  trenutno nema uspostavljenih konekcija (passive provere dolaze periodično)"; fi
  if [[ -n $act ]]; then
    IFS=, read -ra list <<<"$act"
    for h in "${list[@]}"; do
      port=10051; [[ $h == *:* ]] && { port=${h##*:}; h=${h%:*}; }
      valid_ip "$h" || dim "  DNS $h → $(dns_lookup "$h")"
      tcp_ok "$h" "$port" && ok "Active: $h:$port dostupan" || err "Active: $h:$port NIJE dostupan"
    done
  fi
  section "Zabbix agent2 – greške (journal i log)"
  n=$(svc_journal_errors zabbix-agent2 100 | grep -vc '^-- ')
  ((n > 0)) && { warn "journal: $n upozorenja/grešaka"; svc_journal_errors zabbix-agent2 5 | sed 's/^/    /'; } || ok "journal: bez grešaka"
  lg=/var/log/zabbix/zabbix_agent2.log
  if [[ -f $lg ]]; then
    n=$(tail -n 300 "$lg" | grep -ciE 'error|cannot|failed|refused')
    ((n > 0)) && { warn "$lg: $n grešaka u poslednjih 300 linija"; tail -n 300 "$lg" | grep -iE 'error|cannot|failed|refused' | tail -5 | sed 's/^/    /'; } || ok "$lg: bez grešaka"
  fi
  dim "  Provera sa Zabbix servera/proxy-ja:  zabbix_get -s $(ip -o -4 addr show scope global | awk '{print $4}' | cut -d/ -f1 | head -1) -k agent.ping   (očekivano: 1)"
  return 0
}

step_diag() {
  clear; header "Dijagnostika agenata (Cynet + Zabbix)"
  diag_cynet
  diag_zabbix
  return 0
}

# ============================ UKLANJANJE vm-provision SA MAŠINE ================
# Za kraj, kad je mašina sređena: briše skriptu i njene tragove (fajlove, status,
# log, bekapove, izveštaje, gum + Charm repo, bash istoriju), a NE dira podešavanja
# sistema (hostname, useri, mreža, diskovi, Zabbix, Cynet, NTP, cloud-init zaštite).
# Fajlovi koji moraju ostati, a imaju "vm-provision" u imenu/sadržaju, se preimenuju.

# Folder skripte – prihvata se samo ako je to stvarno vm-provision repo
self_dir_safe() {
  local d; d=$(dirname "$(readlink -f "$0")")
  [[ -f $d/vm-provision.sh && -f $d/UPUTSTVO.md ]] && echo "$d"
}
# Linkovi (npr. /usr/local/sbin/vm-provision) koji pokazuju na skriptu
self_links() {
  local f t; t=$(readlink -f "$0")
  for f in /usr/local/sbin/* /usr/local/bin/* /usr/sbin/vm-provision /usr/bin/vm-provision; do
    [[ -L $f && $(readlink -f "$f") == "$t" ]] && echo "$f"
  done 2>/dev/null
}

remove_self() {
  local w sel item dir links who_other f
  local -a items
  clear; header "Uklanjanje vm-provision sa ove mašine"
  if systemctl is-active --quiet "$ROLLBACK_UNIT.timer" 2>/dev/null; then
    err "Aktivan je mrežni AUTO-ROLLBACK. Prvo potvrdi ili vrati mrežu (glavni meni), pa onda uklanjaj."; return 1
  fi
  dir=$(self_dir_safe); links=$(self_links | xargs)
  gum style --border thick --border-foreground "$C_ERR" --padding "1 2" \
    "Briše se: skripta (${dir:-folder nije prepoznat – ostaje}), ${links:-link}," \
    "status, log, bekapovi, izveštaji, kopija Cynet installera sa CD-a, gum + Charm repo, bash istorija." \
    "NE dira se: hostname, useri, mreža, diskovi/fstab, Zabbix, Cynet, NTP, SSH, cloud-init zaštite." \
    "Na kraju: reboot."
  who_other=$(who 2>/dev/null | awk '{print $1}' | sort -u | grep -v "^${SUDO_USER:-root}$")
  [[ -n $who_other ]] && warn "Ulogovani su i drugi useri ($who_other) – njihova bash istorija se upisuje kad izađu."
  w=$(ask "Upiši UKLONI za potvrdu" "" "UKLONI") || return 1
  [[ $w == UKLONI ]] || { warn "Odustato"; return 1; }

  items=(
    "Skripta i link (git repo vm-provision)"
    "Status · log · bekapovi · izveštaji · fstab bekapovi"
    "Kopija Cynet installera sa CD-a i mount point"
    "Servis vmprov-ssh-keygen (ako je korišćen seal)"
    "gum i Charm repozitorijum"
    "Preimenuj fajlove koji ostaju (cloud-init · NTP) – bez imena skripte"
    "Bash istorija (root i svi useri)"
  )
  local opt_logs="Sistemski logovi: ukloni redove sa 'vm-provision' iz tekst logova + journal vacuum"
  sel=$(gum choose --no-limit --header "Space = označi/odznači, Enter = izvrši (posle toga reboot)" \
        --selected "$(IFS=,; echo "${items[*]}")" "${items[@]}" "$opt_logs") || return 1
  [[ -z $sel ]] && return 0
  confirm "Poslednja potvrda: ukloniti i restartovati mašinu?" || return 1

  # --- sve osim onoga što bi presekло gum/skriptu (to ide na kraju)
  while read -r item; do
    [[ -z $item ]] && continue
    case $item in
      "Status ·"*)
        section "Status, log, bekapovi, izveštaji"
        run_sh "bekapovi i izveštaji" "rm -rf '$BACKUP_ROOT' '$REPORT_DIR'/vm-provision-report-*.txt /etc/fstab.bak-*"
        run_sh "profile.d podsetnik" "rm -f /etc/profile.d/vm-provision.sh"
        run_sh "transient jedinice vmprov-*" "systemctl reset-failed 'vmprov-*' 2>/dev/null; true" ;;
      "Kopija Cynet"*)
        section "Cynet kopija i mount point"
        findmnt "$CDROM_MNT" >/dev/null 2>&1 && run "umount $CDROM_MNT" umount "$CDROM_MNT"
        run_sh "kopija Cynet installera" "rm -rf '$CYNET_COPY_DIR'; rmdir '$CDROM_MNT' 2>/dev/null; true" ;;
      "Servis vmprov"*)
        section "Servis vmprov-ssh-keygen"
        run_sh "vmprov-ssh-keygen" "systemctl disable vmprov-ssh-keygen.service 2>/dev/null; rm -f /etc/systemd/system/vmprov-ssh-keygen.service; systemctl daemon-reload" ;;
      "Preimenuj"*)
        section "Fajlovi koji ostaju (bez imena skripte)"
        [[ -f /etc/cloud/cloud.cfg.d/99-vm-provision-hostname.cfg ]] && \
          run "cloud-init: 99-preserve-hostname.cfg" mv /etc/cloud/cloud.cfg.d/99-vm-provision-hostname.cfg /etc/cloud/cloud.cfg.d/99-preserve-hostname.cfg
        [[ -f /etc/systemd/timesyncd.conf.d/50-vm-provision.conf ]] && \
          run "timesyncd: 50-ntp.conf" mv /etc/systemd/timesyncd.conf.d/50-vm-provision.conf /etc/systemd/timesyncd.conf.d/50-ntp.conf
        for f in $(chrony_src_files); do
          [[ -f $f ]] && grep -q 'vm-provision' "$f" && run "chrony: komentari u $f" sed -i 's/vm-provision/ntp/g' "$f"
        done ;;
      "Sistemski logovi"*)
        section "Sistemski logovi"
        run_sh "Redovi sa 'vm-provision' iz tekst logova" \
          "grep -rlZ 'vm-provision' /var/log --include='*.log' --include=syslog --include=messages --include=secure 2>/dev/null | xargs -0 -r sed -i '/vm-provision/d'"
        run "journalctl --rotate" journalctl --rotate
        run "journalctl --vacuum-time=1s" journalctl --vacuum-time=1s ;;
    esac
  done <<<"$sel"

  # --- provera šta je ostalo (pre brisanja same skripte, statusa i loga)
  section "Šta je još ostalo"
  local left; left=$(find / -xdev \( -iname '*vm-provision*' -o -iname '*vmprov*' \) \
        ! -path "${dir:-/nema}*" ! -path "$STATE_DIR*" ! -path "$LOG_FILE" 2>/dev/null | head -20)
  [[ -n $left ]] && { dim "  (van skripte, statusa i loga koji se brišu na kraju):"; sed 's/^/    /' <<<"$left"; } || ok "Ništa van skripte, statusa i loga"

  # --- na kraju: gum, bash istorija, skripta, status, log (posle ovoga nema gum menija)
  local do_gum=0 do_self=0 do_hist=0
  grep -q '^gum i Charm' <<<"$sel" && do_gum=1
  grep -q '^Skripta i link' <<<"$sel" && do_self=1
  grep -q '^Bash istorija' <<<"$sel" && do_hist=1
  echo
  if ((do_gum)); then
    echo "── gum i Charm repozitorijum"
    if [[ $DRY_RUN == 1 ]]; then echo "  DRY-RUN – preskočeno"
    elif [[ $OS_FAMILY == debian ]]; then apt-get -y purge gum >/dev/null 2>&1; rm -f /etc/apt/sources.list.d/charm.list /etc/apt/keyrings/charm.gpg; apt-get update >/dev/null 2>&1
    else "$PKG" -y remove gum >/dev/null 2>&1; rm -f /etc/yum.repos.d/charm.repo; fi
  fi
  if ((do_hist)); then
    echo "── bash istorija (root i svi useri)"
    [[ $DRY_RUN == 1 ]] || for f in /root/.bash_history /home/*/.bash_history; do [[ -f $f ]] && : > "$f"; done
  fi
  if ((do_self)); then
    echo "── skripta: ${dir:-(folder nije prepoznat – ostaje)} ${links}"
    if [[ $DRY_RUN != 1 ]]; then
      for f in $links; do rm -f "$f"; done
      [[ -n $dir ]] && rm -rf "$dir"
    fi
  fi
  echo "── status i log vm-provision-a"
  [[ $DRY_RUN == 1 ]] || { rm -rf "$STATE_DIR"; rm -f "$LOG_FILE"; }

  echo
  if [[ $DRY_RUN == 1 ]]; then echo "DRY-RUN – reboot je preskočen."; return 0; fi
  # istorija trenutne (root) sesije – isto što i: history -c && history -w && unset HISTFILE
  history -c 2>/dev/null; HISTFILE=/dev/null; : > /root/.bash_history 2>/dev/null
  echo "Gotovo. Za čistu istoriju i ostalih otvorenih sesija izađi iz njih bez čuvanja."
  echo "Restart za 5 sekundi..."
  sleep 5
  systemctl reboot
}

# ============================ KORACI ==========================================

step_info() {
  local users
  users=$(awk -F: '$3>=1000 && $3<65534{print $1}' /etc/passwd | xargs)
  box "Hostname:   $(hostname)" "OS:         $OS_NAME" "Kernel:     $(uname -r)" \
      "Familija:   $OS_FAMILY  (paketi: $PKG, mreža: $NET_BACKEND, ssh: $SSH_SVC, admin grupa: $ADMIN_GROUP)" \
      "CPU:        $(nproc)    RAM: $(free -h | awk '/Mem:/{print $2}')" \
      "Korisnici:  $users" "Pokrenuto:  ${SUDO_USER:-root}" \
      "Machine-id: $(cat /etc/machine-id 2>/dev/null)" \
      "SELinux:    $(getenforce 2>/dev/null || echo 'nema')    Firewall: $(fw_type)"
  os_supported || warn "$OS_NAME nije na listi testiranih verzija"
  detect_profile
  box "Profil: $(profile_name)" "Nedostaje: $(sys_missing | paste -sd, - | sed 's/,/, /g' | sed 's/^$/ništa/')"
  section "Mreža"
  ip -br a; ip route show default
  section "Vreme / NTP"
  timedatectl 2>/dev/null | grep -E 'Local time|Time zone|synchronized|NTP service'
  dim "  NTP: $(ntp_backend) – $(ntp_servers)"
  section "Diskovi i LVM"
  lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT
  info "Zauzeće:";    df -hT -x tmpfs -x devtmpfs -x squashfs -x overlay
  if command -v vgs >/dev/null; then info "LVM:"; vgs; lvs; fi
  if [[ $NET_BACKEND == netplan ]]; then
    section "Netplan"
    ls -l /etc/netplan/
  else
    section "NetworkManager"
    nmcli -f NAME,UUID,TYPE,DEVICE connection show 2>/dev/null
  fi
  section "Servisi"
  for s in "${SERVICES[@]}"; do
    if ! svc_exists "$s"; then dim "  $s: ne postoji"
    elif svc_ok "$s"; then ok "$s"; else warn "$s nije aktivan"; fi
  done
  return 0
}

# sshd traži /run/sshd ("Missing privilege separation directory").
# Folder je RuntimeDirectory od ssh.service i systemd ga BRIŠE kad se ssh zaustavi
# (dpkg-reconfigure i apt upgrade openssh-server rade restart) – pa "sshd -t" pukne.
# Rešenje: RuntimeDirectoryPreserve=yes + folder uvek postoji (i posle reboot-a).
ensure_sshd_rundir() {
  [[ $OS_FAMILY == debian ]] || return 0   # RHEL koristi /var/empty/sshd
  local dropin=/etc/systemd/system/ssh.service.d/10-keep-rundir.conf
  if [[ ! -f $dropin ]]; then
    run_sh "ssh.service: ne briši /run/sshd pri stop/restart" \
      "mkdir -p ${dropin%/*} && printf '[Service]\nRuntimeDirectoryPreserve=yes\n' > $dropin && systemctl daemon-reload"
  fi
  if [[ ! -f /etc/tmpfiles.d/sshd-rundir.conf ]]; then
    run_sh "tmpfiles.d: /run/sshd pri boot-u" "echo 'd /run/sshd 0755 root root -' > /etc/tmpfiles.d/sshd-rundir.conf"
  fi
  [[ -d /run/sshd ]] || run "mkdir /run/sshd" install -d -m 0755 -o root -g root /run/sshd
}

# Ako je ranije pukao apt/dpkg, paketi ostaju napola konfigurisani
fix_dpkg() {
  [[ $OS_FAMILY == debian ]] || return 0
  [[ -n $(dpkg --audit 2>/dev/null) ]] || return 0
  warn "dpkg ima nedovršene pakete – popravljam"
  run_sh "Brisanje starih crash izveštaja (apport 'File exists')" "rm -f /var/crash/*.crash"
  run "dpkg --configure -a" dpkg --configure -a
  run "apt -f install" apt-get -y -f install
  [[ $DRY_RUN == 1 || -z $(dpkg --audit 2>/dev/null) ]] && return 0
  warn "I dalje nedovršeni paketi:"; dpkg --audit 2>/dev/null | sed 's/^/    /' | head -10
  if dpkg --audit 2>/dev/null | grep -qi sysdig; then
    gum style --border thick --border-foreground "$C_WARN" --padding "1 2" \
      "sysdig (koristi ga Cynet) ne može da izgradi kernel modul (DKMS) za kernel $(uname -r)." \
      "NE uklanjaj sysdig – Cynet ga koristi." \
      "1. linux-headers za ovaj kernel:  apt install linux-headers-$(uname -r)" \
      "2. log greške:  ls /var/lib/dkms/scap/*/build/make.log" \
      "3. ako ova verzija sysdig-a ne podržava novi kernel: GA kernel umesto HWE," \
      "   ili novija verzija Cynet/sysdig paketa (Cynet podrška)" \
      "Detaljna provera i rešenja (headers, DKMS, GA kernel): korak $(step_no step_cynet) → Ništa – samo provera"
    confirm "Nastaviti update uprkos ovome?" || return 1
  fi
  return 0
}

step_update_start() { pkg_update_all; }
step_update_end()   { pkg_update_all; }

# Fajlovi u kojima često ostane staro ime mašine (samo se prijavljuju – ne menjaju se sami)
HOSTNAME_SCAN=(/etc/hosts /etc/mailname /etc/postfix/main.cf /etc/zabbix/zabbix_agent2.conf
               /etc/zabbix/zabbix_agent2.d /etc/motd /etc/issue /etc/sysconfig/network)

step_hostname() {
  local cur new dom def_dom fqdn line f hits
  cur=$(hostname)
  section "Trenutno ime"
  hostnamectl 2>/dev/null | grep -iE 'hostname' || dim "  $cur"
  new=$(ask_req "Novi hostname (kratko ime)" "$(getvar NEW_HOSTNAME)" "npr. srv-app01") || return 1
  [[ $new =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || { err "Neispravan hostname (slova, brojevi, crtica)"; return 1; }
  # domen za FQDN: zapamćen → hostname -d → prvi search domen iz resolv.conf
  def_dom=$(getvar NEW_DOMAIN)
  [[ -z $def_dom ]] && def_dom=$(hostname -d 2>/dev/null)
  [[ -z $def_dom ]] && def_dom=$(awk '$1=="search"{print $2; exit}' /etc/resolv.conf 2>/dev/null)
  # Polje je PRAZNO po pravilu (FQDN se retko upisuje), pa Enter = bez domena, bez greške.
  # Pronađeni domen se nudi samo kao predlog (hint), ne upisuje se u polje.
  def_dom=$(tr -d '[:space:]' <<<"$def_dom"); def_dom=${def_dom#.}; def_dom=${def_dom%.}
  [[ $def_dom =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || def_dom=""
  dom=$(ask "Domen za FQDN (opciono, Enter = bez domena)" "" "${def_dom:-npr. domen.local}") || return 1
  dom=$(tr -d '[:space:]' <<<"$dom"); dom=${dom#.}; dom=${dom%.}
  [[ -z $dom || $dom =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || { err "Neispravan domen"; return 1; }
  fqdn=$new; [[ -n $dom ]] && fqdn="$new.$dom"
  line="127.0.1.1	${dom:+$fqdn }$new"
  box "Staro ime:  $cur" "Novo ime:   $new" "FQDN:       $fqdn" "/etc/hosts: $line"
  confirm "Promeniti hostname?" || return 1
  setvar NEW_HOSTNAME "$new"; setvar NEW_DOMAIN "$dom"

  section "Bekap i promena hostname-a"
  backup_file /etc/hosts
  backup_file /etc/hostname
  # hostnamectl menja SAMO /etc/hostname – /etc/hosts mora ručno, inače se novo ime ne razrešava lokalno
  # (sudo zna da visi ili javlja "unable to resolve host")
  run "hostnamectl set-hostname $new" hostnamectl set-hostname "$new" || return 1
  run "hostnamectl --pretty (isto ime)" hostnamectl set-hostname --pretty "$new"
  if grep -q '^127\.0\.1\.1' /etc/hosts; then
    run_sh "/etc/hosts → $line" "sed -i 's/^127\.0\.1\.1.*/$line/' /etc/hosts"
  else
    run_sh "/etc/hosts → $line" "printf '%s\n' '$line' >> /etc/hosts"
  fi
  # staro ime i u ostalim redovima /etc/hosts (npr. RHEL: "10.x.x.x  staro.domen staro")
  if [[ $cur != "$new" ]] && grep -v '^127\.0\.1\.1' /etc/hosts | grep -v '^\s*#' | grep -qw "$cur"; then
    warn "Staro ime '$cur' postoji i u drugim redovima /etc/hosts:"
    grep -v '^127\.0\.1\.1' /etc/hosts | grep -v '^\s*#' | grep -w "$cur" | sed 's/^/    /'
    confirm "Zameniti '$cur' sa '$new' i u tim redovima?" && \
      run_sh "/etc/hosts: $cur → $new" "sed -i -E '/^127\.0\.1\.1/!{/^[[:space:]]*#/!s/(^|[[:space:].])$cur([[:space:].]|\$)/\1$new\2/g}' /etc/hosts"
  fi
  # da cloud-init ne vrati stari hostname posle reboot-a
  if [[ -d /etc/cloud/cloud.cfg.d ]]; then
    run_sh "cloud-init: preserve_hostname: true" \
      "echo 'preserve_hostname: true' > /etc/cloud/cloud.cfg.d/99-vm-provision-hostname.cfg"
  fi

  section "Provera"
  [[ $DRY_RUN == 1 ]] && return 0
  hostnamectl 2>/dev/null | grep -iE 'hostname'
  if getent hosts "$new" | grep -q .; then ok "Novo ime se razrešava lokalno: $(getent hosts "$new" | head -1 | xargs)"
  else err "'$new' se NE razrešava (proveri /etc/hosts) – sudo može da visi"; fi
  [[ -n $dom ]] && { [[ $(hostname -f 2>/dev/null) == "$fqdn" ]] && ok "FQDN: $fqdn" || warn "hostname -f vraća '$(hostname -f 2>/dev/null)', a očekivano je '$fqdn'"; }
  # gde je još ostalo staro ime – samo prijava
  if [[ $cur != "$new" ]]; then
    hits=""
    for f in "${HOSTNAME_SCAN[@]}"; do
      [[ -e $f ]] || continue
      hits+=$(grep -rlw -- "$cur" "$f" 2>/dev/null | grep -v '^/etc/hosts$')$'\n'
    done
    hits=$(sed '/^$/d' <<<"$hits")
    if [[ -n $hits ]]; then
      warn "Staro ime '$cur' je ostalo u:"; sed 's/^/    /' <<<"$hits"
      grep -q zabbix <<<"$hits" && dim "    → Zabbix: korak $(step_no step_zabbix) (Hostname=)"
    else ok "Staro ime '$cur' nije nađeno u drugim konfiguracijama"; fi
  fi
  warn "Programi i sesije koje već rade (uključujući ovu) i dalje vide staro ime – odjavi se i ponovo uloguj, a najbolje reboot na kraju (korak $(step_no step_final))."
  ok "Hostname je sada: $(hostname)"
}

fp_of() { ssh-keygen -lf "$1" 2>/dev/null | awk '{print $2}'; }   # SHA256:...

step_identity() {
  section "SSH host ključevi"
  if confirm "Obrisati SSH host ključeve iz templejta i generisati nove?"; then
    local f t old_dir="$BACKUP_DIR/ssh-host-keys-old" rows=() same=0 o n
    local -A OLD_FP=()
    # 1. Zapamti stare fingerprint-e (čuva se samo .pub, ne privatni ključevi templejta)
    mkdir -p "$old_dir"; chmod 700 "$BACKUP_DIR"
    for f in /etc/ssh/ssh_host_*_key.pub; do
      [[ -f $f ]] || continue
      t=$(basename "$f" .pub); OLD_FP[$t]=$(fp_of "$f"); cp -a "$f" "$old_dir/"
    done
    section "Stari ključevi (templejt)"
    info "Stari ključevi (iz templejta):"
    for t in "${!OLD_FP[@]}"; do echo "  $t  ${OLD_FP[$t]}"; done

    # 2. Brisanje + regeneracija
    ensure_sshd_rundir
    section "Brisanje i generisanje novih ključeva"
    run_sh "rm -rf /etc/ssh/ssh_host_*" "rm -rf /etc/ssh/ssh_host_*" || return 1
    if [[ $OS_FAMILY == debian ]]; then
      run "dpkg-reconfigure openssh-server" dpkg-reconfigure -f noninteractive openssh-server
    else
      run "ssh-keygen -A (novi host ključevi)" ssh-keygen -A || return 1
      command -v restorecon >/dev/null && run "SELinux: restorecon /etc/ssh" restorecon -R /etc/ssh
    fi
    if [[ $DRY_RUN != 1 ]] && ! ls /etc/ssh/ssh_host_*_key &>/dev/null; then
      run "ssh-keygen -A (rezerva – ključevi nisu napravljeni)" ssh-keygen -A || return 1
    fi
    ensure_sshd_rundir
    run "sshd -t (provera konfiguracije)" sshd -t || return 1
    run "Restart $SSH_SVC" systemctl restart "$SSH_SVC" || return 1
    [[ $DRY_RUN == 1 ]] && return 0

    # 3. Poređenje staro ↔ novo
    for f in /etc/ssh/ssh_host_*_key.pub; do
      t=$(basename "$f" .pub); n=$(fp_of "$f"); o=${OLD_FP[$t]:-}
      if [[ -z $o ]];        then rows+=("＋ $(printf '%-24s' "$t") NOV tip ključa      $n")
      elif [[ $o == "$n" ]]; then rows+=("✗ $(printf '%-24s' "$t") ISTI KAO STARI!     $n"); same=1
      else                        rows+=("✓ $(printf '%-24s' "$t") promenjen"); rows+=("    staro: $o"); rows+=("    novo:  $n"); fi
    done
    for t in "${!OLD_FP[@]}"; do [[ -f /etc/ssh/$t.pub ]] || rows+=("－ $(printf '%-24s' "$t") nije ponovo generisan"); done
    section "Poređenje: staro ↔ novo"
    info "Poređenje host ključeva:"
    box "${rows[@]}"
    printf '%s\n' "${rows[@]}" > "$STATE_DIR/ssh-fingerprints.txt"
    log "SSH fingerprints: $(printf '%s | ' "${rows[@]}")"
    ((same)) && { err "Neki ključ je ostao isti kao u templejtu!"; return 1; }
    ok "Svi host ključevi su novi (stari .pub sačuvani u $old_dir)"
    svc_check "$SSH_SVC"
    warn "SSH klijent će prijaviti promenjen host key – očekivano (na svom računaru: ssh-keygen -R <ip>)."
  fi
  section "machine-id"
  if confirm "Regenerisati /etc/machine-id (klonovi ne smeju imati isti)?"; then
    dim "Stari: $(cat /etc/machine-id)"
    run_sh "Novi machine-id" \
      "rm -f /etc/machine-id /var/lib/dbus/machine-id && systemd-machine-id-setup && ln -sf /etc/machine-id /var/lib/dbus/machine-id" || return 1
    ok "Novi machine-id: $(cat /etc/machine-id)"
  fi
  # iSCSI initiator ime mora biti jedinstveno (Ubuntu server ima open-iscsi; dupli IQN = problemi na deljenom storage-u)
  if [[ -f /etc/iscsi/initiatorname.iscsi ]] && command -v iscsi-iname >/dev/null; then
    dim "  iSCSI: $(grep -h '^InitiatorName' /etc/iscsi/initiatorname.iscsi)"
    if confirm "Generisati novo iSCSI initiator ime (klonovi ne smeju imati isto)?"; then
      backup_file /etc/iscsi/initiatorname.iscsi
      run_sh "Novo iSCSI initiator ime" "echo \"InitiatorName=\$(iscsi-iname)\" > /etc/iscsi/initiatorname.iscsi"
      systemctl is-active --quiet iscsid && run "Restart iscsid" systemctl restart iscsid
    fi
  fi
  # seme za generator slučajnih brojeva iz templejta ne treba deliti
  [[ -f /var/lib/systemd/random-seed ]] && run "Novo random-seed (posle reboot-a)" rm -f /var/lib/systemd/random-seed
  return 0
}

# ============================ DISKOVI / STORAGE ===============================
fs_order() { [[ $OS_FAMILY == rhel ]] && echo "xfs ext4" || echo "ext4 xfs"; }
part_name() { if [[ $1 =~ [0-9]$ ]]; then echo "${1}p1"; else echo "${1}1"; fi; }

# Diskovi bez particija, bez potpisa (fs/LVM) i nemontirani
free_disks() {
  local d
  while read -r d; do
    [[ $d == /dev/fd* || $d == /dev/sr* ]] && continue
    [[ $(lsblk -no NAME "$d" | wc -l) -eq 1 ]] || continue
    [[ -z $(blkid -p "$d" 2>/dev/null) ]] || continue
    pvs "$d" &>/dev/null && continue
    echo "$d"
  done < <(lsblk -dnpo NAME,TYPE | awk '$2=="disk"{print $1}')
}

# disk_pick "naslov" → ispisuje izabrani prazan disk
disk_pick() {
  local fd sel
  mapfile -t fd < <(free_disks)
  if ((${#fd[@]} == 0)); then
    warn "Nema novih praznih diskova. Dodaj disk u vCenter-u pa izaberi 'Rescan'." >&2; return 1
  fi
  sel=$(for d in "${fd[@]}"; do echo "$d  $(lsblk -dno SIZE "$d")"; done | gum choose --header "$1") || return 1
  echo "${sel%% *}"
}

# make_partition disk lvm|linux → GPT, jedna particija preko celog diska (radi i >2TB); rezultat u $PART
make_partition() {
  local disk=$1 type=$2
  run "GPT tabela na $disk" parted -s "$disk" mklabel gpt || return 1
  run "Particija preko celog diska" parted -s -a optimal "$disk" mkpart primary 0% 100% || return 1
  [[ $type == lvm ]] && { run "LVM flag" parted -s "$disk" set 1 lvm on || return 1; }
  run "partprobe" partprobe "$disk"
  udevadm settle
  PART=$(part_name "$disk")
  [[ $DRY_RUN == 1 || -b $PART ]] || { err "Particija $PART se ne vidi"; return 1; }
}

# growpart za particiju; ako je PV ceo disk – samo rescan
grow_partition() {
  local dev name pk pn out rc
  dev=$(readlink -f "$1"); name=$(basename "$dev")
  if [[ -f /sys/class/block/$name/partition ]]; then
    pn=$(cat "/sys/class/block/$name/partition")
    pk=$(lsblk -no PKNAME "$dev" | head -1)
    [[ -w /sys/class/block/$pk/device/rescan ]] && echo 1 > "/sys/class/block/$pk/device/rescan"
    ensure_pkg growpart growpart || return 1
    dim "\$ growpart /dev/$pk $pn"; log "RUN growpart /dev/$pk $pn"
    if [[ $DRY_RUN == 1 ]]; then warn "DRY-RUN – preskočeno"; return 0; fi
    out=$(growpart "/dev/$pk" "$pn" 2>&1); rc=$?
    echo "$out" | tee -a "$LOG_FILE"
    if ((rc == 0)); then ok "Particija $dev proširena"
    elif grep -q NOCHANGE <<<"$out"; then warn "Na /dev/$pk nema novog prostora (da li je disk povećan u vCenter-u?)"
    else err "growpart nije uspeo"; return 1; fi
  else
    [[ -w /sys/class/block/$name/device/rescan ]] && echo 1 > "/sys/class/block/$name/device/rescan"
    ok "$dev je ceo disk (bez particije) – urađen rescan"
  fi
}

# ---- fstab: bekap pre SVAKE izmene + upis + test + vraćanje ako pukne ----
FSTAB_BK=""
backup_fstab() {
  FSTAB_BK="/etc/fstab.bak-$(date +%Y%m%d-%H%M%S)"
  cp -a /etc/fstab "$FSTAB_BK" || { err "Bekap fstab-a nije uspeo – prekidam"; return 1; }
  mkdir -p "$BACKUP_DIR/etc"; cp -a /etc/fstab "$BACKUP_DIR/etc/fstab.$(date +%H%M%S)"
  ok "Bekap fstab-a: $FSTAB_BK"; log "BACKUP /etc/fstab -> $FSTAB_BK"
}
fstab_has_mp() { awk -v m="$1" '$1 !~ /^#/ && $2==m {f=1} END{exit !f}' /etc/fstab; }

# fstab_add "spec" mountpoint fstype "opcije" pass
fstab_add() {
  local spec=$1 mp=$2 fs=$3 opts=$4 pass=$5 line
  fstab_has_mp "$mp" && { err "U /etc/fstab već postoji unos za $mp"; return 1; }
  line="$spec  $mp  $fs  $opts  0  $pass"
  box "Novi red u /etc/fstab:" "$line"
  confirm "Upisati u /etc/fstab?" || return 1
  section "Bekap fstab-a i upis"
  backup_fstab || return 1
  run "mkdir -p $mp" mkdir -p "$mp" || return 1
  run_sh "Upis u /etc/fstab" "printf '%s\n' '$line' >> /etc/fstab" || return 1
  run "systemctl daemon-reload" systemctl daemon-reload
  if ! run "mount -a (test fstab-a)" mount -a; then
    err "mount -a nije prošao – vraćam fstab iz $FSTAB_BK"
    [[ $DRY_RUN == 1 ]] || { cp -a "$FSTAB_BK" /etc/fstab; systemctl daemon-reload; }
    return 1
  fi
  run "findmnt --verify" findmnt --verify
  [[ $DRY_RUN == 1 ]] && return 0
  if findmnt "$mp" >/dev/null; then ok "$mp je montiran"; df -hT "$mp"
  else warn "$mp još nije montiran (automount se kači pri prvom pristupu)"; fi
}

# Lokalni disk/volumen u fstab preko UUID-a
fstab_add_uuid() {
  local dev=$1 mp=$2 fs=$3 uuid pass=2
  [[ $fs == xfs ]] && pass=0
  uuid=$(blkid -s UUID -o value "$dev" 2>/dev/null)
  [[ $DRY_RUN == 1 && -z $uuid ]] && uuid="DRYRUN-UUID"
  [[ -n $uuid ]] || { err "Ne mogu da pročitam UUID za $dev"; return 1; }
  dim "  $(blkid "$dev" 2>/dev/null)"
  fstab_add "UUID=$uuid" "$mp" "$fs" "defaults,nofail" "$pass"
}

# ask_label "default" fs → label (ext4 max 16, xfs max 12 znakova)
ask_label() {
  local def=$1 fs=$2 max=16 l
  [[ $fs == xfs ]] && max=12
  while true; do
    l=$(ask_req "Label (max $max znakova)" "${def:0:$max}") || return 1
    [[ ${#l} -le $max && $l =~ ^[A-Za-z0-9_-]+$ ]] && { echo "$l"; return 0; }
    warn "Label: do $max znakova, samo slova, brojevi, _ i -" >&2
  done
}
ask_mountpoint() {
  local mp
  mp=$(ask_req "Mount point" "$1") || return 1
  [[ $mp == /* && $mp != / ]] || { err "Mount point mora biti apsolutna putanja (npr. /mnt/data)" >&2; return 1; }
  fstab_has_mp "$mp" && { err "$mp već postoji u /etc/fstab" >&2; return 1; }
  if [[ -d $mp && -n $(ls -A "$mp" 2>/dev/null) ]]; then
    warn "$mp nije prazan – sadržaj će biti sakriven ispod mount-a" >&2
    confirm "Nastaviti?" || return 1
  fi
  echo "$mp"
}
make_fs() {  # make_fs dev fs label
  [[ $2 == xfs ]] && { ensure_pkg mkfs.xfs xfs || return 1; }
  if [[ $2 == xfs ]]; then run "mkfs.xfs -L $3 $1" mkfs.xfs -f -L "$3" "$1"
  else run "mkfs.ext4 -L $3 $1" mkfs.ext4 -F -L "$3" "$1"; fi
}

# pick_volume [lvm] → SEL_MP SEL_SRC SEL_FS
pick_volume() {
  local only_lvm=${1:-} sel line
  local -a list=()
  while read -r line; do
    set -- $line
    [[ $1 == /boot* ]] && continue
    [[ -n $only_lvm ]] && ! lvs "$2" &>/dev/null && continue
    list+=("$(printf '%-22s %-48s %-5s %s' "$1" "$2" "$3" "$(df -h --output=size "$1" | tail -1 | xargs)")")
  done < <(findmnt -rno TARGET,SOURCE,FSTYPE -t ext4,xfs)
  ((${#list[@]})) || { err "Nema odgovarajućih volumena"; return 1; }
  sel=$(choose "Koji volumen? (mount  izvor  fs  veličina)" "${list[@]}") || return 1
  read -r SEL_MP SEL_SRC SEL_FS _ <<<"$sel"
}

# lv_extend src vg → pita koliko i radi lvextend -r
lv_extend() {
  local src=$1 vg=$2 amount gb
  vgs "$vg"
  if [[ $DRY_RUN != 1 && $(vgs --noheadings -o vg_free_count "$vg" | xargs) == 0 ]]; then
    warn "U VG $vg nema slobodnog prostora."; return 0
  fi
  amount=$(choose "Koliko prostora dodati u $src?" "Sav slobodan prostor (+100%FREE)" "Tačno zadat broj GB") || return 1
  if [[ $amount == Sav* ]]; then
    run "lvextend -l +100%FREE -r $src" lvextend -l +100%FREE -r "$src" || return 1
  else
    gb=$(ask_req "Koliko GB dodati" "" "npr. 20") || return 1
    [[ $gb =~ ^[0-9]+$ ]] || { err "Unesi ceo broj"; return 1; }
    run "lvextend -L +${gb}G -r $src" lvextend -L "+${gb}G" -r "$src" || return 1
  fi
}

# ---------- operacije u meniju ----------
disk_rescan() {
  section "Rescan diskova"
  run_sh "SCSI rescan (novi diskovi)" 'for h in /sys/class/scsi_host/host*/scan; do echo "- - -" > "$h"; done'
  run_sh "Rescan veličine postojećih diskova" 'for d in /sys/class/block/*/device/rescan; do echo 1 > "$d"; done 2>/dev/null; true'
  udevadm settle
  disk_overview
}

disk_overview() {
  section "Diskovi"
  lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,UUID,MOUNTPOINT
  local free; free=$(free_disks)
  if [[ -n $free ]]; then info "Novi (prazni) diskovi:"; while read -r d; do echo "  $d  $(lsblk -dno SIZE "$d")"; done <<<"$free"
  else dim "Nema novih praznih diskova."; fi
  section "LVM"
  if command -v pvs >/dev/null; then pvs; vgs; lvs; fi
  info "Zauzeće:"; df -hT -x tmpfs -x devtmpfs -x squashfs -x overlay
  section "fstab"
  grep -vE '^\s*(#|$)' /etc/fstab
}

# A) Postojeći disk povećan u vCenter-u
disk_grow_existing() {
  section "A) Postojeći disk povećan"
  local vg pv
  local -a pvl
  pick_volume || return 1
  if lvs "$SEL_SRC" &>/dev/null; then
    vg=$(lvs --noheadings -o vg_name "$SEL_SRC" | xargs)
    mapfile -t pvl < <(pvs --noheadings -o pv_name -S vg_name="$vg" | xargs -n1)
    if ((${#pvl[@]} > 1)); then pv=$(choose "VG $vg ima više diskova – koji je povećan?" "${pvl[@]}") || return 1
    else pv=${pvl[0]}; fi
    box "Volumen: $SEL_MP ($SEL_SRC)" "VG: $vg   PV: $pv" "growpart → pvresize → lvextend -r"
    confirm "Nastaviti?" || return 1
    grow_partition "$pv" || return 1
    run "pvresize $pv" pvresize "$pv" || return 1
    lv_extend "$SEL_SRC" "$vg" || return 1
  else
    box "Volumen: $SEL_MP ($SEL_SRC, $SEL_FS) – bez LVM-a" "growpart → $([[ $SEL_FS == xfs ]] && echo xfs_growfs || echo resize2fs)"
    confirm "Nastaviti?" || return 1
    grow_partition "$SEL_SRC" || return 1
    if [[ $SEL_FS == xfs ]]; then run "xfs_growfs $SEL_MP" xfs_growfs "$SEL_MP" || return 1
    else run "resize2fs $SEL_SRC" resize2fs "$SEL_SRC" || return 1; fi
  fi
  df -hT "$SEL_MP"
}

# B) Nov disk → u POSTOJEĆI LVM (VG)
disk_add_to_vg() {
  section "B) Nov disk → postojeći LVM"
  local vg disk lv sel
  local -a vgl lvl
  mapfile -t vgl < <(vgs --noheadings -o vg_name,vg_size,vg_free 2>/dev/null | awk '{printf "%-20s veličina %-10s slobodno %s\n",$1,$2,$3}')
  ((${#vgl[@]})) || { err "Nema postojećih VG"; return 1; }
  vg=$(choose "U koji postojeći VG dodaješ disk?" "${vgl[@]}") || return 1; vg=${vg%% *}
  disk=$(disk_pick "Novi disk za VG $vg") || return 1
  confirm "Particionisati $disk i dodati ga u VG $vg? (briše sve na $disk)" || return 1
  make_partition "$disk" lvm || return 1
  run "pvcreate $PART" pvcreate -y "$PART" || return 1
  run "vgextend $vg $PART" vgextend "$vg" "$PART" || return 1
  mapfile -t lvl < <(lvs --noheadings -o lv_path,lv_size -S vg_name="$vg" | while read -r p s; do
                       printf '%-40s %-10s %s\n' "$p" "$s" "$(findmnt -rno TARGET -S "$p" 2>/dev/null)"; done)
  sel=$(choose "Koji volumen proširiti novim prostorom?" "${lvl[@]}" "Nijedan – ostavi slobodno u VG za kasnije") || return 1
  [[ $sel == Nijedan* ]] && { ok "Prostor ostaje slobodan u $vg"; vgs "$vg"; return 0; }
  lv=${sel%% *}
  lv_extend "$(readlink -f "$lv")" "$vg"
}

# C) Nov disk → NOV zaseban LVM (format, label, mount, fstab UUID)
disk_new_lvm() {
  section "C) Nov disk → nov zaseban LVM"
  local disk name vg lv mp fs label size gb lvdev
  disk=$(disk_pick "Izaberi NOV disk za zaseban LVM") || return 1
  name=$(ask_req "Namena / naziv (data, db, backup, logs...)" "data") || return 1
  [[ $name =~ ^[a-z][a-z0-9_]*$ ]] || { err "Samo mala slova, brojevi i _"; return 1; }
  vg=$(ask_req "Volume Group" "${name}-vg") || return 1
  vgs "$vg" &>/dev/null && { err "VG $vg već postoji (za dodavanje u postojeći izaberi opciju B)"; return 1; }
  lv=$(ask_req "Logical Volume" "${name}-lv") || return 1
  fs=$(choose "Fajl sistem" $(fs_order)) || return 1
  label=$(ask_label "$name" "$fs") || return 1
  mp=$(ask_mountpoint "/mnt/$name") || return 1
  size=$(choose "Veličina LV-a" "Ceo disk (100%FREE)" "Zadat broj GB (ostatak ostaje u VG)") || return 1
  gb=""
  if [[ $size == Zadat* ]]; then
    gb=$(ask_req "Veličina u GB" "" "npr. 50") || return 1
    [[ $gb =~ ^[0-9]+$ ]] || { err "Unesi ceo broj"; return 1; }
  fi
  box "Disk:        $disk ($(lsblk -dno SIZE "$disk"))" "Particija:   GPT $(part_name "$disk") (LVM)" \
      "VG / LV:     $vg / $lv  (${gb:+${gb}G}${gb:-100%FREE})" "FS / label:  $fs / $label" \
      "Mount:       $mp" "fstab:       UUID=…  $mp  $fs  defaults,nofail"
  confirm "Kreirati? (SVI podaci na $disk se brišu)" || return 1
  make_partition "$disk" lvm || return 1
  run "pvcreate $PART" pvcreate -y "$PART" || return 1
  run "vgcreate $vg" vgcreate "$vg" "$PART" || return 1
  if [[ -n $gb ]]; then run "lvcreate ${gb}G" lvcreate -y -L "${gb}G" -n "$lv" "$vg" || return 1
  else run "lvcreate 100%FREE" lvcreate -y -l 100%FREE -n "$lv" "$vg" || return 1; fi
  lvdev="/dev/$vg/$lv"
  make_fs "$lvdev" "$fs" "$label" || return 1
  fstab_add_uuid "$lvdev" "$mp" "$fs" || return 1
  setvar "DISK_${name}" "$lvdev $mp"
}

# D) Nov disk → bez LVM-a (obična particija)
disk_new_plain() {
  section "D) Nov disk → bez LVM-a"
  local disk name mp fs label
  disk=$(disk_pick "Izaberi NOV disk (bez LVM-a)") || return 1
  name=$(ask_req "Namena / naziv" "data") || return 1
  fs=$(choose "Fajl sistem" $(fs_order)) || return 1
  label=$(ask_label "$name" "$fs") || return 1
  mp=$(ask_mountpoint "/mnt/$name") || return 1
  box "Disk: $disk ($(lsblk -dno SIZE "$disk"))" "Particija: GPT $(part_name "$disk")" \
      "FS / label: $fs / $label" "Mount: $mp  (fstab preko UUID-a)"
  warn "Bez LVM-a disk se kasnije proširuje samo povećanjem u vCenter-u (ne dodavanjem diska)."
  confirm "Kreirati? (SVI podaci na $disk se brišu)" || return 1
  make_partition "$disk" linux || return 1
  make_fs "$PART" "$fs" "$label" || return 1
  fstab_add_uuid "$PART" "$mp" "$fs"
}

# E) Mount mrežnog share-a (SMB/CIFS ili NFS) trajno u fstab
share_mount() {
  section "E) Mrežni share → fstab"
  local type src mp user dom pass cred uid opts nm
  type=$(choose "Tip share-a" "SMB / CIFS (Windows share)" "NFS") || return 1
  if [[ $type == SMB* ]]; then
    ensure_pkg mount.cifs cifs || return 1
    src=$(ask_req "Share" "" "//server.domen.local/share") || return 1
    [[ $src == //*/* ]] || { err "Format: //server/share"; return 1; }
    nm=$(basename "$src")
    mp=$(ask_mountpoint "/mnt/$nm") || return 1
    user=$(ask_req "Korisnik" "") || return 1
    dom=$(ask "Domen (opciono)" "") || return 1
    pass=$(gum input --password --prompt "› Lozinka: ") || return 1
    uid=$(ask_req "Vlasnik fajlova na Linuxu (user)" "$(getvar NEW_USER)") || return 1
    id "$uid" &>/dev/null || { err "User $uid ne postoji"; return 1; }
    cred="/root/.smbcred-$nm"
    if [[ $DRY_RUN != 1 ]]; then
      umask 077
      { echo "username=$user"; echo "password=$pass"; [[ -n $dom ]] && echo "domain=$dom"; } > "$cred"
      chmod 600 "$cred"; ok "Kredencijali: $cred (chmod 600)"
    fi
    opts="credentials=$cred,uid=$(id -u "$uid"),gid=$(id -g "$uid"),file_mode=0660,dir_mode=0770,vers=3.0,_netdev,nofail,x-systemd.automount"
    fstab_add "$src" "$mp" cifs "$opts" 0
  else
    ensure_pkg mount.nfs nfs-client || return 1
    src=$(ask_req "NFS export" "" "server:/export/putanja") || return 1
    [[ $src == *:/* ]] || { err "Format: server:/putanja"; return 1; }
    mp=$(ask_mountpoint "/mnt/$(basename "${src#*:}")") || return 1
    opts="defaults,_netdev,nofail,x-systemd.automount"
    fstab_add "$src" "$mp" nfs "$opts" 0
  fi
}

# F) Napravi share iz lokalnog foldera (Samba ili NFS export)
share_create() {
  section "F) Deljenje foldera (Samba / NFS)"
  local type dir name users ro clients nopts line
  type=$(choose "Kako deliti folder?" "Samba (SMB – Windows klijenti)" "NFS export (Linux klijenti)") || return 1
  dir=$(ask_req "Folder koji se deli" "" "npr. /mnt/data/share") || return 1
  [[ $dir == /* ]] || { err "Apsolutna putanja"; return 1; }
  [[ -d $dir ]] || { confirm "$dir ne postoji – napraviti?" && run "mkdir -p $dir" mkdir -p "$dir" || return 1; }
  if [[ $type == Samba* ]]; then
    ensure_pkg smbd samba || return 1
    name=$(ask_req "Ime share-a" "$(basename "$dir")") || return 1
    grep -q "^\[$name\]" /etc/samba/smb.conf && { err "Share [$name] već postoji"; return 1; }
    users=$(ask_req "Dozvoljeni korisnici (Linux user ili @grupa, razmak)" "$(getvar NEW_USER)") || return 1
    ro=$(choose "Pristup" "čitanje i pisanje" "samo čitanje") || return 1
    [[ $ro == samo* ]] && ro=yes || ro=no
    backup_file /etc/samba/smb.conf
    run_sh "Dodavanje [$name] u smb.conf" "printf '\n[%s]\n   path = %s\n   valid users = %s\n   read only = %s\n   browseable = yes\n   create mask = 0660\n   directory mask = 0770\n' '$name' '$dir' '$users' '$ro' >> /etc/samba/smb.conf" || return 1
    if ! run "testparm" testparm -s; then err "smb.conf neispravan – vraćam"; cp -a "$BACKUP_DIR/etc/samba/smb.conf" /etc/samba/smb.conf; return 1; fi
    for u in $users; do
      [[ $u == @* ]] && continue
      pdbedit -L 2>/dev/null | grep -q "^$u:" || { info "Samba lozinka za $u:"; run_tty "smbpasswd -a $u" smbpasswd -a "$u"; }
    done
    local smbsvc=smbd; [[ $OS_FAMILY == rhel ]] && smbsvc=smb
    selinux_label_samba "$dir"
    run "enable --now $smbsvc" systemctl enable --now "$smbsvc" || return 1
    run "Restart $smbsvc" systemctl restart "$smbsvc" || return 1
    fw_allow_service samba
    svc_check "$smbsvc"
    ok "Share: \\\\$(hostname)\\$name"
  else
    ensure_pkg exportfs nfs-server || return 1
    clients=$(ask_req "Dozvoljeni klijenti (IP ili mreža)" "" "npr. 192.168.10.0/24") || return 1
    nopts=$(ask_req "NFS opcije" "rw,sync,no_subtree_check") || return 1
    line="$dir  $clients($nopts)"
    grep -qE "^${dir}[[:space:]]" /etc/exports 2>/dev/null && { err "$dir je već u /etc/exports"; return 1; }
    backup_file /etc/exports
    run_sh "Upis u /etc/exports: $line" "printf '%s\n' '$line' >> /etc/exports" || return 1
    run "exportfs -ra" exportfs -ra || return 1
    run "Restart nfs-server" systemctl enable --now nfs-server
    fw_allow_service nfs "$clients"
    exportfs -v
    ok "Klijent: mount $(hostname):$dir /mnt/..."
  fi
}

step_disks() {
  local op
  while true; do
    echo
    op=$(choose "Diskovi i storage – šta je urađeno u vCenter-u / šta treba?" \
      "0) Rescan diskova + pregled (lsblk, LVM, fstab)" \
      "A) Postojeći disk POVEĆAN → proširi particiju/LVM/fajl sistem" \
      "B) NOV disk → ubaci u POSTOJEĆI LVM (VG) i proširi volumen" \
      "C) NOV disk → NOV zaseban LVM + format + label + mount + fstab" \
      "D) NOV disk → bez LVM-a + format + label + mount + fstab" \
      "E) Mrežni share (SMB/NFS) → trajni mount u fstab" \
      "F) Napravi share iz foldera (Samba / NFS export)" \
      "P) Samo pregled stanja" \
      "← Gotovo, nazad") || return 0
    case ${op:0:1} in
      0) disk_rescan ;;
      A) disk_grow_existing ;;
      B) disk_add_to_vg ;;
      C) disk_new_lvm ;;
      D) disk_new_plain ;;
      E) share_mount ;;
      F) share_create ;;
      P) disk_overview ;;
      *) return 0 ;;
    esac
    pause
  done
}

# Svi zabbix agent2 conf fajlovi (glavni + Include iz zabbix_agent2.d)
zbx_files() { echo "$ZBX_CONF"; find "$(dirname "$ZBX_CONF")/zabbix_agent2.d" -name '*.conf' 2>/dev/null; }
# Gde je ključ aktivno (nezakomentarisano) definisan
zbx_where() { grep -lE "^$1=" $(zbx_files) 2>/dev/null; }
zbx_get()   { grep -hE "^$1=" $(zbx_files) 2>/dev/null | head -1 | cut -d= -f2-; }

# zbx_set Kljuc Vrednost – menja u svakom fajlu gde postoji; ako ne postoji,
# upisuje ispod "# $1=" linije u glavnom conf-u (pravo mesto u sekciji)
zbx_set() {
  local k=$1 v=$2 f files
  files=$(zbx_where "$k")
  if [[ -n $files ]]; then
    for f in $files; do
      backup_file "$f"
      run_sh "$k=$v  ($f)" "sed -i 's|^$k=.*|$k=$v|' '$f'"
    done
  else
    backup_file "$ZBX_CONF"
    if grep -qE "^# $k=" "$ZBX_CONF"; then
      run_sh "$k=$v (dodato u sekciju)" "sed -i '0,/^# $k=/{/^# $k=/a $k=$v
}' '$ZBX_CONF'"
    else
      run_sh "$k=$v (dodato na kraj)" "printf '%s=%s\n' '$k' '$v' >> '$ZBX_CONF'"
    fi
  fi
}

# zbx_comment Kljuc – zakomentariše ključ u svim fajlovima gde je aktivan
zbx_comment() {
  local f
  for f in $(zbx_where "$1"); do
    backup_file "$f"
    run_sh "$1= zakomentarisan ($f)" "sed -i 's/^$1=/# $1=/' '$f'"
  done
}

# Server može biti lista: IP, DNS ili CIDR, odvojeno zarezom
valid_zbx_list() {
  local item
  IFS=, read -ra items <<<"$1"
  for item in "${items[@]}"; do
    item=$(xargs <<<"$item"); item=${item%:*}; item=${item%/*}
    valid_ip "$item" || [[ $item =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || return 1
  done
}

# Hostname= mora biti ISTO kao "Host name" hosta u Zabbix web interfejsu
# (bitno za active checks i autoregistraciju; za passive skoro nebitno)
zbx_hostname() {
  local cur mach act h f sel
  cur=$(zbx_get Hostname); mach=$(hostname); act=$(zbx_get ServerActive)
  box "Zabbix Hostname= (ime hosta kako ga vidi Zabbix server)" \
      "Trenutno:      ${cur:-nije postavljeno → agent koristi ime mašine}" \
      "Ime mašine:    $mach" \
      "ServerActive:  ${act:-prazno (samo passive – Hostname skoro nebitan)}"
  [[ -n $cur && $cur != "$mach" ]] && warn "Hostname=$cur se razlikuje od imena mašine – ako je to ime templejta, svi klonovi bi se javljali pod istim imenom"
  sel=$(choose "Hostname= u zabbix_agent2.conf" \
      "Postavi na ime mašine ($mach)" \
      "Upiši drugo ime (kako se host zove u Zabbix-u)" \
      "Zakomentariši Hostname= (agent sam uzima ime mašine)" \
      "Ne menjaj (${cur:-ostaje automatski})") || return 1
  case $sel in
    Postavi*) zbx_set Hostname "$mach" ;;
    Upiši*)
      h=$(ask_req "Host name u Zabbix-u (tačno isto, pazi na mala/velika slova)" "${cur:-$mach}") || return 1
      [[ ${#h} -le 128 && $h =~ ^[A-Za-z0-9._\ -]+$ ]] || { err "Dozvoljeno: slova, brojevi, tačka, razmak, _ i - (max 128)"; return 1; }
      zbx_set Hostname "$h" ;;
    Zakomentariši*)
      zbx_comment Hostname
      if [[ -n $(zbx_where HostnameItem) ]]; then
        warn "HostnameItem=$(zbx_get HostnameItem) – agent će ime uzeti odatle"
      else
        ok "Agent koristi HostnameItem=system.hostname → $mach"
      fi ;;
    *) dim "Hostname= bez izmene" ;;
  esac
  return 0
}

step_zabbix() {
  if pkg_installed zabbix-agent2; then
    zbx_manage_existing; case $? in 1) return 1 ;; 2) return 0 ;; esac
  elif [[ ! -f $ZBX_CONF ]]; then
    zbx_install || { warn "zabbix-agent2 nije instaliran – preskačem konfiguraciju"; return 0; }
  fi
  [[ -f $ZBX_CONF || $DRY_RUN == 1 ]] || { err "Nema $ZBX_CONF"; return 1; }
  [[ -f $ZBX_CONF ]] || return 0
  local cur_srv cur_act srv act amode f
  cur_srv=$(zbx_get Server); cur_act=$(zbx_get ServerActive)
  # posle reinstalacije conf je podrazumevani (127.0.0.1) – ponudi zapamćene vrednosti
  local old_srv old_act
  old_srv=$(getvar ZBX_OLD_SERVER); old_act=$(getvar ZBX_OLD_SERVERACTIVE)
  if [[ $cur_srv =~ ^(127\.0\.0\.1|)$ && -n $old_srv && ! $old_srv =~ ^127\.0\.0\.1 ]]; then
    cur_srv=$old_srv; info "Server= iz prethodne instalacije: $cur_srv"
  fi
  [[ $cur_act =~ ^(127\.0\.0\.1|)$ && -n $old_act && ! $old_act =~ ^127\.0\.0\.1 ]] && cur_act=$old_act

  section "Trenutna Zabbix konfiguracija"
  info "Trenutne vrednosti (glavni conf + zabbix_agent2.d):"
  for f in $(zbx_files); do
    grep -nE '^(Server|ServerActive|Hostname|HostnameItem)=' "$f" 2>/dev/null | sed "s|^|  $f:|"
  done
  box "Passive checks  →  Server=        ${cur_srv:-(nije postavljeno)}" \
      "Active checks   →  ServerActive=  ${cur_act:-(nije postavljeno / isključeno)}"

  # --- Passive checks: Server= (uvek) ---
  section "Passive checks – Server="
  srv=$(ask_req "Server= (passive) – nova IP Zabbix servera/proxy-ja" "$cur_srv" "npr. 192.168.10.20") || return 1
  srv=$(tr -d ' ' <<<"$srv")
  valid_zbx_list "$srv" || { err "Neispravna adresa: $srv"; return 1; }

  # --- Active checks: ServerActive= (po potrebi) ---
  section "Active checks – ServerActive="
  # 127.0.0.1 / localhost = podrazumevana vrednost iz paketa → agent kuca sam sebi (greške u logu)
  local adef=() off="Isključi active checks (zakomentariši # ServerActive=)"
  if [[ $cur_act =~ ^(127\.0\.0\.1|localhost|::1)(:[0-9]+)?$ ]]; then
    warn "ServerActive=$cur_act je podrazumevana vrednost iz paketa – active checks ne rade i pune log greškama"
    adef=(--selected "$off")
  fi
  amode=$(gum choose --header "Active checks – ServerActive=" "${adef[@]}" \
      "Ne menjaj (ostaje: ${cur_act:-zakomentarisano / isključeno})" \
      "Postavi isto kao Server ($srv)" \
      "Unesi drugu adresu" \
      "$off") || return 1
  case $amode in
    "Postavi"*) act=$srv ;;
    "Unesi"*)   act=$(ask_req "ServerActive= (IP[:port], zarezom)" "${cur_act:-$srv}") || return 1
                act=$(tr -d ' ' <<<"$act")
                valid_zbx_list "$act" || { err "Neispravna adresa: $act"; return 1; } ;;
    "Isključi"*) act="#OFF" ;;
    *)          act="" ;;
  esac

  local act_txt="bez izmene"
  [[ $act == "#OFF" ]] && act_txt="$cur_act  →  # ServerActive=  (active checks isključeni)"
  [[ -n $act && $act != "#OFF" ]] && act_txt="$cur_act  →  $act"
  box "Server=        $cur_srv  →  $srv" \
      "ServerActive=  $act_txt"
  confirm "Upisati i restartovati zabbix-agent2?" || return 1

  section "Upis u konfiguraciju"
  zbx_set Server "$srv"
  if [[ $act == "#OFF" ]]; then zbx_comment ServerActive
  elif [[ -n $act ]]; then zbx_set ServerActive "$act"; fi

  section "Hostname="
  zbx_hostname || return 1

  section "Provera konfiguracije i restart"
  if zabbix_agent2 --help 2>&1 | grep -q -- '-T'; then
    run "Provera konfiguracije (zabbix_agent2 -T)" zabbix_agent2 -T -c "$ZBX_CONF" || return 1
  fi
  run "Restart zabbix-agent2" systemctl restart zabbix-agent2 || return 1
  sleep 3
  section "Provera rada agenta"
  zbx_firewall
  zbx_verify
}

# Provera posle izmene: servis, port 10050, efektivne vrednosti, veza ka serveru, log
zbx_verify() {
  local a h p
  svc_check zabbix-agent2 || return 1
  if ss -tlnH 2>/dev/null | grep -q ':10050 '; then ok "Agent sluša na portu 10050 (passive checks)"
  else warn "Port 10050 nije otvoren"; fi
  info "Efektivne vrednosti:"
  grep -hE '^(Server|ServerActive|Hostname)=' $(zbx_files) | sed 's/^/  /'
  a=$(zbx_get ServerActive)
  if [[ -z $a ]]; then
    ok "Active checks isključeni (# ServerActive=) – provera veze ka 10051 se preskače"
  else
    IFS=, read -ra list <<<"$a"
    for h in "${list[@]}"; do
      p=10051; [[ $h == *:* ]] && { p=${h##*:}; h=${h%:*}; }
      if timeout 3 bash -c "</dev/tcp/$h/$p" 2>/dev/null; then ok "Active: veza ka $h:$p radi"
      else warn "Active: nema veze ka $h:$p (firewall / pogrešna IP?)"; fi
    done
  fi
  local lg=/var/log/zabbix/zabbix_agent2.log since errs
  if [[ -f $lg ]]; then
    # samo linije posle POSLEDNJEG starta agenta (stare greške od pre restarta se ne računaju)
    since=$(grep -n 'Starting Zabbix Agent' "$lg" | tail -1 | cut -d: -f1)
    errs=$(tail -n +"${since:-1}" "$lg" | grep -iE 'error|cannot|failed')
    # ako su active checks isključeni, greške vezane za active/10051/heartbeat se ignorišu
    [[ -z $a ]] && errs=$(grep -viE 'active check|:10051|heartbeat' <<<"$errs")
    info "Poslednje linije loga:"
    tail -n 8 "$lg"
    if [[ -n $errs ]]; then warn "U logu (od poslednjeg starta) ima grešaka:"; echo "$errs" | tail -n 5
    else ok "Nema grešaka u logu od poslednjeg starta"; fi
  fi
  return 0
}

# ============================ CYNET ============================================
# Izvor installera:  1) folder na disku (/auto, /root/auto... ili pretraga)
#                    2) CD-ROM / ISO ubačen u vCenter-u (Cynet ISO)
#                    3) ručno unesena putanja
# Installer: tačno ime iz podešavanja ILI cy*easyinstall[.sh] (mala/velika slova).
# Nikad ne sme da pokupi cy_uninstall.sh – zato ! -iname '*uninstall*'
CY_FIND_EXPR=( \( -name "$CYNET_SCRIPT" -o -iname 'cy*easyinstall' -o -iname 'cy*easyinstall.sh' \) ! -iname '*uninstall*' )
CDROM_MNT="${VMPROV_CDROM_MNT:-/mnt/vmprov-cdrom}"
CY_FROM_CD=0; CY_CD_DEV=""

cy_find() { find "$1" -maxdepth "${2:-3}" -type f "${CY_FIND_EXPR[@]}" 2>/dev/null | sort; }
# /root/auto/<domen>/x/cy.sh → /root/auto ;  /auto/<domen>/cy.sh → /auto ;  /home/u/auto/<domen>/cy.sh → /home/u/auto
cy_root_of() {
  local IFS=/; local -a p; read -ra p <<<"${1#/}"
  case ${p[0]} in
    root|opt|srv) echo "/${p[0]}/${p[1]}" ;;
    home)         echo "/home/${p[1]}/${p[2]}" ;;
    *)            echo "/${p[0]}" ;;
  esac
}
auto_dir_ok() { [[ -d $1 && -n $(cy_find "$1" 4 | head -1) ]]; }

# Folder na disku – bez pitanja; vraća 1 ako ga nema
find_auto_dir_quiet() {
  local c found saved
  saved=$(getvar AUTO_DIR)
  for c in "$AUTO_DIR" "$saved" "${AUTO_DIR_CANDIDATES[@]}"; do
    [[ -n $c && $c != "$CDROM_MNT" ]] && auto_dir_ok "$c" && { AUTO_DIR=$c; return 0; }
  done
  found=$(find /root /opt /srv /home /auto -maxdepth 5 -xdev -type f "${CY_FIND_EXPR[@]}" 2>/dev/null | head -1)
  [[ -n $found ]] && { AUTO_DIR=$(cy_root_of "$found"); auto_dir_ok "$AUTO_DIR" && return 0; }
  AUTO_DIR=""; return 1
}

# ---- CD-ROM / ISO ----
cdrom_devs()  { lsblk -dpno NAME,TYPE 2>/dev/null | awk '$2=="rom"{print $1}'; }
cdrom_media() { local d; for d in $(cdrom_devs); do [[ -n $(blkid -o value -s TYPE "$d" 2>/dev/null) ]] && { echo "$d"; return 0; }; done; return 1; }
cdrom_label() { blkid -o value -s LABEL "$1" 2>/dev/null; }
# montira CD (samo za čitanje) ako već nije montiran; ispisuje mount point
cdrom_mount() {
  local dev=$1 mp
  mp=$(findmnt -rno TARGET -S "$dev" 2>/dev/null | head -1)
  if [[ -n $mp ]]; then echo "$mp"; return 0; fi
  mkdir -p "$CDROM_MNT"
  run "Montiranje $dev (samo za čitanje)" mount -o ro "$dev" "$CDROM_MNT" >&2 || return 1
  echo "$CDROM_MNT"
}
cdrom_release() {
  [[ $CY_FROM_CD == 1 && -n $CY_CD_DEV ]] || return 0
  section "CD-ROM"
  if confirm "Odmontirati i izbaciti CD ($CY_CD_DEV)? (u vCenter-u posle možeš da isključiš ISO)"; then
    [[ $(findmnt -rno TARGET -S "$CY_CD_DEV" 2>/dev/null) == "$CDROM_MNT" ]] && run "umount $CDROM_MNT" umount "$CDROM_MNT"
    command -v eject >/dev/null && run "eject $CY_CD_DEV" eject "$CY_CD_DEV"
  fi
}

# Bira izvor installera: postavlja AUTO_DIR (koren u kome se traže domeni) i CY_FROM_CD
cy_pick_source() {
  local disk="" cd="" opts=() sel lbl p
  CY_FROM_CD=0; CY_CD_DEV=""
  while true; do
    opts=()
    find_auto_dir_quiet && disk=$AUTO_DIR || disk=""
    cd=$(cdrom_media) || cd=""
    [[ -n $disk ]] && opts+=("Folder na disku: $disk")
    if [[ -n $cd ]]; then lbl=$(cdrom_label "$cd"); opts+=("CD-ROM / ISO: $cd${lbl:+ ($lbl)}"); fi
    if [[ -z $disk && -z $cd ]]; then
      gum style --border thick --border-foreground "$C_WARN" --padding "1 2" \
        "Cynet installer nije nađen ni na disku ni na CD-ROM-u." \
        "Ubaci Cynet ISO: vCenter → VM → Edit Settings → CD/DVD drive" \
        "  → Datastore ISO File → izaberi ISO → ✓ Connected" \
        "CD/DVD uređaji na mašini: $(cdrom_devs | xargs | sed 's/^$/nema/')"
    fi
    opts+=("↻ Ponovo proveri (ubacio sam ISO)" "✎ Unesi putanju ručno" "✗ Odustani")
    sel=$(choose "Odakle instalirati Cynet?" "${opts[@]}") || return 1
    case $sel in
      "Folder na disku"*) AUTO_DIR=$disk; setvar AUTO_DIR "$AUTO_DIR"; ok "Izvor: $AUTO_DIR"; return 0 ;;
      "CD-ROM"*)
        p=$(cdrom_mount "$cd") || { err "Montiranje CD-a nije uspelo"; continue; }
        if [[ $DRY_RUN != 1 ]] && ! auto_dir_ok "$p"; then
          err "Na CD-u ($p) nema Cynet installera. Sadržaj:"; find "$p" -maxdepth 2 | sort | sed 's/^/  /' | head -30; continue
        fi
        AUTO_DIR=$p; CY_FROM_CD=1; CY_CD_DEV=$cd; ok "Izvor: CD-ROM $cd → $p"; return 0 ;;
      "↻"*) run_sh "SCSI rescan (CD-ROM)" 'for h in /sys/class/scsi_host/host*/scan; do echo "- - -" > "$h"; done 2>/dev/null; true'
            udevadm settle 2>/dev/null; sleep 2; continue ;;
      "✎"*)
        p=$(ask_req "Putanja do foldera sa installerom (ili domen podfolderima)" "/root/auto") || return 1
        if auto_dir_ok "$p"; then AUTO_DIR=$p; setvar AUTO_DIR "$AUTO_DIR"; ok "Izvor: $p"; return 0; fi
        err "U $p nema Cynet installera (do 4 nivoa dubine)"; continue ;;
      *) return 1 ;;
    esac
  done
}

# ---- Cynet: provera instalacije i deinstalacija ----
cy_pkgs()      { pkg_find cynet; }
cy_installed() { svc_exists cyservice || [[ -n $(cy_pkgs) ]]; }

cy_uninstall() {
  local un="" d pkgs
  d=$(getvar DOMAIN)
  find_auto_dir_quiet >/dev/null 2>&1 || true
  # prvo uninstaller iz domena koji je korišćen, pa bilo koji (disk, pa kopija sa CD-a)
  [[ -n $d && -n $AUTO_DIR && -f $AUTO_DIR/$d/cy_uninstall.sh ]] && un="$AUTO_DIR/$d/cy_uninstall.sh"
  [[ -z $un && -n $AUTO_DIR ]] && un=$(find "$AUTO_DIR" -maxdepth 3 -type f -iname 'cy_uninstall*' 2>/dev/null | sort | head -1)
  [[ -z $un ]] && un=$(find "$CYNET_COPY_DIR" -maxdepth 3 -type f -iname 'cy_uninstall*' 2>/dev/null | sort | head -1)
  pkgs=$(cy_pkgs)
  box "Deinstalacija Cynet-a" \
      "Uninstaller:  ${un:-nije nađen}" \
      "Paketi:       ${pkgs:-nema}" \
      "cyservice:    $(systemctl is-active cyservice 2>/dev/null || echo ne postoji)"
  err "Posle deinstalacije mašina ostaje BEZ Cynet zaštite."
  confirm "Deinstalirati Cynet?" || return 1
  if [[ -n $un ]]; then
    run "chmod +x $un" chmod +x "$un"
    ( cd "$(dirname "$un")" && run_tty "Cynet deinstalacija" "./$(basename "$un")" ) || warn "Uninstaller je vratio grešku – proveravam stanje"
  elif [[ -n $pkgs ]]; then
    warn "Nema cy_uninstall.sh – uklanjam pakete preko $PKG"
    pkg_purge $pkgs || return 1
  else
    err "Nema ni uninstallera ni Cynet paketa"; return 1
  fi
  [[ $DRY_RUN == 1 ]] && return 0
  sleep 5; systemctl daemon-reload
  if systemctl is-active --quiet cyservice 2>/dev/null; then err "cyservice i dalje radi"; return 1; fi
  pkgs=$(cy_pkgs)
  if [[ -n $pkgs ]]; then
    warn "Ostali su paketi: $pkgs"
    confirm "Ukloniti ih ($PKG)?" && pkg_purge $pkgs
  fi
  if cy_installed; then warn "Ostaci Cynet-a i dalje postoje (servis ili paket) – proveri ručno"
  else ok "Cynet deinstaliran (nema servisa ni paketa)"; fi
  setvar CYNET_STATE "uninstalled"
}

step_cynet() {
  local dom dir inst rel copy
  local -a cands doms

  section "Postojeća instalacija"
  if cy_installed; then
    info "Cynet je već instaliran na ovoj mašini:"
    svc_exists cyservice && svc_check cyservice
    dim "  paketi: $(cy_pkgs)"
    local act
    act=$(choose "Šta radiš sa Cynet-om?" \
        "Ništa – samo provera" \
        "Deinstaliraj" \
        "Deinstaliraj pa instaliraj ponovo (izbor domena)" \
        "Instaliraj ponovo preko postojeće") || return 1
    case $act in
      Ništa*)        cy_net_check "$(find_auto_dir_quiet >/dev/null 2>&1; ls "$AUTO_DIR"/"$(getvar DOMAIN)"/CynetEPSArguments.txt 2>/dev/null)"; cy_kernel_check; return 0 ;;
      "Deinstaliraj") cy_uninstall; return ;;
      Deinstaliraj*) cy_uninstall || return 1 ;;
      *)             : ;;
    esac
  else
    dim "  Cynet nije instaliran"
  fi

  section "Izvor installera"
  cy_pick_source || return 1

  section "Izbor domena"
  # domen = folder u kome je installer (relativno u odnosu na izvor); "." = installer u korenu (npr. CD jednog domena)
  mapfile -t cands < <(cy_find "$AUTO_DIR" 4)
  if ((${#cands[@]} == 0)) && [[ $DRY_RUN == 1 ]]; then warn "DRY-RUN – CD nije montiran, sadržaj se ne vidi"; return 0; fi
  ((${#cands[@]})) || { err "U $AUTO_DIR nema Cynet installera"; return 1; }
  mapfile -t doms < <(for inst in "${cands[@]}"; do rel=$(dirname "${inst#"$AUTO_DIR"/}"); [[ $inst == "$AUTO_DIR/${inst##*/}" ]] && rel="."; echo "$rel"; done | awk '!s[$0]++')
  if ((${#doms[@]} == 1)); then dom=${doms[0]}; ok "Domen: $dom"
  else dom=$(choose "Domen (folder u $AUTO_DIR)" "${doms[@]}") || return 1; fi
  [[ $dom == "." ]] && dir=$AUTO_DIR || dir="$AUTO_DIR/$dom"
  mapfile -t cands < <(cy_find "$dir" 1)
  if ((${#cands[@]} > 1)); then inst=$(choose "Više installera u $dom – koji pokrećem?" "${cands[@]}") || return 1
  else inst=${cands[0]}; fi
  [[ $dom == "." ]] && dom=$(cdrom_label "$CY_CD_DEV"); dom=${dom:-cdrom}
  setvar DOMAIN "${dom%%/*}"
  CY_RUN=$(basename "$inst")
  ok "Installer: $inst"

  # CD je samo za čitanje – installer se pokreće iz kopije na disku (sa CynetEPSArguments.txt tog domena)
  if [[ $CY_FROM_CD == 1 ]]; then
    section "Kopiranje sa CD-a"
    copy="$CYNET_COPY_DIR/${dom//\//_}"
    run "mkdir -p $copy" mkdir -p "$copy" || return 1
    run "Kopiranje $dir → $copy" cp -a "$dir/." "$copy/" || return 1
    run "chmod +x" chmod -R u+x "$copy" || return 1
    dir=$copy
  else
    run "chmod +x $CY_RUN" chmod +x "$inst"
  fi

  cy_kernel_check
  cy_net_check "$dir/CynetEPSArguments.txt" || confirm "Cynet serveri nisu dostupni. Nastaviti instalaciju ipak?" || return 1

  if [[ -z $(getvar NEW_HOSTNAME) ]]; then
    warn "Hostname još nije promenjen (korak $(step_no step_hostname)) – Cynet će registrovati mašinu kao '$(hostname)'"
    confirm "Nastaviti ipak?" || return 1
  fi
  section "Provera interneta"
  check_internet || confirm "Nema interneta – Cynet treba net. Nastaviti ipak?" || return 1
  section "Instalacija"
  confirm "Pokrenuti $dir/$CY_RUN ?" || return 1
  if [[ $DRY_RUN == 1 ]]; then run_tty "Cynet instalacija ($dom)" "$dir/$CY_RUN"
  else ( cd "$dir" && run_tty "Cynet instalacija ($dom)" "./$CY_RUN" ) || { cdrom_release; return 1; }; fi
  cdrom_release
  section "Provera servisa posle instalacije"
  info "Čekam da se cyservice podigne..."; sleep 10
  [[ $DRY_RUN == 1 ]] && return 0
  svc_check cyservice || { err "cyservice nije aktivan"; return 1; }
  setvar CYNET_STATE "installed"
  cy_kernel_check
  svc_check vmtoolsd
}

# Novi stalni admin user (za sistem od nule, kad nema usera iz templejta)
user_create() {
  local new full p1 p2 keys
  section "Novi user"
  new=$(ask_req "Username" "$(getvar NEW_USER)") || return 1
  [[ $new =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || { err "Neispravan username"; return 1; }
  id "$new" &>/dev/null && { err "User $new već postoji"; return 1; }
  full=$(ask "Ime i prezime (opciono)" "") || return 1
  box "Novi user: $new" "Grupa: $ADMIN_GROUP (admin)" "Home: /home/$new" "${full:+Ime: $full}"
  confirm "Napraviti usera?" || return 1
  run "useradd $new" useradd -m -s /bin/bash -G "$ADMIN_GROUP" ${full:+-c "$full"} "$new" || return 1
  section "Lozinka"
  while true; do
    p1=$(gum input --password --prompt "› Lozinka: ") || return 1
    p2=$(gum input --password --prompt "› Ponovi:  ") || return 1
    [[ -n $p1 && $p1 == "$p2" ]] && break
    warn "Lozinke se ne poklapaju ili su prazne"
  done
  if [[ $DRY_RUN == 1 ]]; then warn "DRY-RUN – lozinka nije postavljena"
  else echo "$new:$p1" | chpasswd && ok "Lozinka postavljena"; fi
  # SSH ključevi trenutnog usera → novi user (da login ključem radi odmah)
  keys="/home/${SUDO_USER:-root}/.ssh/authorized_keys"; [[ ${SUDO_USER:-root} == root ]] && keys=/root/.ssh/authorized_keys
  if [[ -s $keys ]] && confirm "Kopirati SSH ključeve ($keys) novom useru?"; then
    run "SSH ključevi → $new" install -D -m 600 -o "$new" -g "$new" "$keys" "/home/$new/.ssh/authorized_keys"
    run "chmod 700 ~/.ssh" chmod 700 "/home/$new/.ssh"
  fi
  setvar NEW_USER "$new"
  [[ $DRY_RUN == 1 ]] || { id "$new"; ok "User $new napravljen ($ADMIN_GROUP)"; }
}

step_user_rename() {
  local old new full p1 p2 f
  local -a hu
  if id "$OLD_USER_DEFAULT" &>/dev/null; then
    old=$(ask_req "Postojeći user iz templejta" "$OLD_USER_DEFAULT") || return 1
  else
    # nema usera iz templejta (npr. sistem od nule) – preimenuj nekog postojećeg, napravi novog ili preskoči
    mapfile -t hu < <(awk -F: '$3>=1000 && $3<65534{print $1}' /etc/passwd | grep -vx "${SUDO_USER:-root}")
    old=$(choose "Nema usera '$OLD_USER_DEFAULT'. Šta radiš?" "${hu[@]/#/Preimenuj: }" \
          "＋ Napravi novog usera" "Preskoči (useri ostaju kakvi jesu)") || return 1
    case $old in
      "Preimenuj: "*) old=${old#Preimenuj: } ;;
      "＋"*)          user_create; return ;;
      *)              dim "  preskočeno"; return 0 ;;
    esac
  fi
  id "$old" &>/dev/null || { err "User $old ne postoji"; return 1; }
  [[ ${SUDO_USER:-} == "$old" ]] && { err "Ulogovan si kao $old – uloguj se kao privremeni admin ($(temp_user)) i pokreni ponovo."; return 1; }
  new=$(ask_req "Novi username" "$(getvar NEW_USER)") || return 1
  [[ $new =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || { err "Neispravan username"; return 1; }
  id "$new" &>/dev/null && { err "User $new već postoji"; return 1; }
  full=$(ask "Ime i prezime (GECOS, opciono)" "") || return 1

  box "$old → $new" "/home/$old → /home/$new" "grupa $old → $new" "${full:+Ime: $full}"
  confirm "Preimenovati?" || return 1

  section "Gašenje sesija starog usera"
  if pgrep -u "$old" >/dev/null; then
    warn "User $old ima aktivne procese:"; ps -u "$old" -o pid,cmd --no-headers | head -20
    confirm "Ugasiti sesije i procese usera $old?" || return 1
    run "loginctl terminate-user $old" loginctl terminate-user "$old"
    run "pkill -u $old" pkill -KILL -u "$old"; sleep 2
  fi
  section "Preimenovanje"
  local old_groups; old_groups=$(id -nG "$old" 2>/dev/null)
  run "usermod -l $new $old"          usermod -l "$new" "$old" || return 1
  run "usermod -d /home/$new -m"      usermod -d "/home/$new" -m "$new" || return 1
  getent group "$old" >/dev/null && run "groupmod -n $new $old" groupmod -n "$new" "$old"
  # ostala mesta gde se pominje ime usera (usermod -l ih ne menja svuda)
  local f
  for f in /etc/subuid /etc/subgid; do
    if [[ -f $f ]] && grep -q "^$old:" "$f"; then backup_file "$f"; run_sh "$f: $old → $new" "sed -i 's/^$old:/$new:/' '$f'"; fi
  done
  for f in /var/spool/cron/crontabs/$old /var/spool/cron/$old; do
    [[ -f $f ]] && run "crontab: $old → $new" mv "$f" "${f%/*}/$new"
  done
  [[ -f /var/mail/$old ]] && run "mail spool: $old → $new" mv "/var/mail/$old" "/var/mail/$new"
  [[ $OS_FAMILY == rhel ]] && command -v restorecon >/dev/null && run "SELinux: restorecon /home/$new" restorecon -R "/home/$new"

  # Admin pravo: grupe se nasleđuju sa preimenovanjem (isti UID), a sudo/wheel se dodaje
  # i eksplicitno – da novi user sigurno ima admin pravo pre nego što se obriše privremeni admin
  section "Admin ($ADMIN_GROUP) pravo"
  dim "  grupe koje $old ima i koje $new nasleđuje: ${old_groups:-?}"
  run "usermod -aG $ADMIN_GROUP $new" usermod -aG "$ADMIN_GROUP" "$new" || return 1
  [[ -n $full ]] && run "chfn -f \"$full\" $new" chfn -f "$full" "$new"

  section "sudoers"
  # sudoers.d fajlovi koji pominju starog usera
  for f in $(grep -lw "$old" /etc/sudoers.d/* 2>/dev/null); do
    backup_file "$f"
    run_sh "sudoers: $f" "sed -i 's/\b$old\b/$new/g' '$f'"
    if ! visudo -cf "$f" >/dev/null; then err "visudo greška u $f – vraćam"; cp -a "$BACKUP_DIR$f" "$f"; fi
  done

  section "Lozinka"
  if confirm "Postaviti lozinku za $new?"; then
    while true; do
      p1=$(gum input --password --prompt "› Lozinka: ") || break
      p2=$(gum input --password --prompt "› Ponovi:  ") || break
      [[ -n $p1 && $p1 == "$p2" ]] && break
      warn "Lozinke se ne poklapaju ili su prazne"
    done
    if [[ -n ${p1:-} && ${p1:-} == "${p2:-}" ]]; then
      if [[ $DRY_RUN == 1 ]]; then warn "DRY-RUN – lozinka nije postavljena"
      else echo "$new:$p1" | chpasswd && ok "Lozinka postavljena"; fi
    fi
  fi
  section "Rezultat"
  setvar NEW_USER "$new"
  run "id $new" id "$new"
  run "ls -la /home" ls -la /home
  if [[ $DRY_RUN != 1 ]]; then
    id -nG "$new" | grep -qw "$ADMIN_GROUP" && ok "$new ima admin pravo ($ADMIN_GROUP)" || { err "$new NIJE u $ADMIN_GROUP grupi – privremeni admin se NE SME brisati"; return 1; }
  fi
}

step_services() {
  local s rows=() failed=()
  for s in "${SERVICES[@]}"; do
    if ! svc_exists "$s"; then rows+=("✗ $(printf '%-15s' "$s") ne postoji"); failed+=("$s"); continue; fi
    if svc_ok "$s"; then rows+=("✓ $(printf '%-15s' "$s") active   ($(systemctl is-enabled "$s" 2>/dev/null))")
    else rows+=("✗ $(printf '%-15s' "$s") $(systemctl is-active "$s")"); failed+=("$s"); fi
  done
  section "Pregled servisa"
  box "${rows[@]}"
  section "Detalji po servisu"
  for s in "${SERVICES[@]}"; do svc_check "$s"; done
  section "Zabbix agent"
  if svc_exists zabbix-agent2; then info "Zabbix:"; zbx_verify; fi
  [[ -n $(pkg_find "$CY_SYSDIG_RE") ]] && cy_kernel_check
  if [[ -n $(systemctl --failed --no-legend) ]]; then warn "Failed jedinice:"; systemctl --failed --no-pager; fi
  for s in "${failed[@]}"; do
    svc_exists "$s" || continue
    if confirm "$s nije aktivan – restart + enable?"; then
      run "enable --now $s" systemctl enable --now "$s"
      journalctl -u "$s" -n 15 --no-pager
    fi
  done
  if confirm "Prikazati detaljan status svih servisa?"; then
    for s in "${SERVICES[@]}"; do svc_exists "$s" && systemctl --no-pager -n 3 status "$s"; echo; done
  fi
  return 0
}

# netplan_read <iface> <dns|search>  → vrednosti iz postojećih $NETPLAN_DIR/*.yaml, razdvojene zarezom
# Prvo traži pod tim interfejsom; ako ga nema (drugo ime NIC-a na klonu), uzima prvi koji nađe.
netplan_read() {
  local iface=$1 field=$2 key out=""
  [[ $field == dns ]] && key=addresses || key=search
  if command -v python3 >/dev/null && python3 -c 'import yaml' 2>/dev/null; then
    out=$(python3 - "$iface" "$key" "$NETPLAN_DIR" <<'PY'
import sys, glob, yaml
iface, key = sys.argv[1], sys.argv[2]
mine, other = [], []
for f in sorted(glob.glob(sys.argv[3] + '/*.yaml')):
    try:
        d = yaml.safe_load(open(f)) or {}
    except Exception:
        continue
    net = d.get('network') or {}
    for sec in ('ethernets', 'vlans', 'bonds', 'bridges'):
        for name, cfg in (net.get(sec) or {}).items():
            vals = ((cfg or {}).get('nameservers') or {}).get(key) or []
            (mine if name == iface else other).extend(str(v) for v in vals)
res = []
for v in (mine or other):
    if v not in res:
        res.append(v)
print(', '.join(res))
PY
)
  fi
  if [[ -z $out ]] && command -v netplan >/dev/null; then
    out=$(netplan get "ethernets.$iface.nameservers.$key" 2>/dev/null | sed -n 's/^- //p' | xargs | sed 's/ /, /g')
  fi
  printf '%s' "$out"
}

step_netplan() {
  local ifaces iface def_if cur_ip cur_gw cur_dns np_dns np_search dns_src nb
  mapfile -t ifaces < <(ip -o link show | awk -F': ' '$2!="lo"{print $2}' | cut -d@ -f1)
  def_if=$(ip route show default | awk '{print $5; exit}')
  section "Trenutna mreža"
  info "Trenutna konfiguracija:"
  ip -br a; ip route show default
  for f in $NETPLAN_DIR/*.yaml; do [[ -f $f ]] && { dim "── $f"; cat "$f"; }; done

  iface=$(gum choose --header "Mrežni interfejs" --selected "${def_if:-${ifaces[0]}}" "${ifaces[@]}") || return 1
  cur_ip=$(ip -o -4 addr show dev "$iface" | awk '{print $4; exit}')
  cur_gw=$(ip route show default dev "$iface" 2>/dev/null | awk '{print $3; exit}')
  # DNS/search iz netplan-a templejta (izvor istine); resolvectl samo kao rezerva
  np_dns=$(netplan_read "$iface" dns)
  np_search=$(netplan_read "$iface" search)
  cur_dns=$(resolvectl dns "$iface" 2>/dev/null | cut -d: -f2- | xargs | sed 's/ /, /g')
  if [[ -n $np_dns ]]; then dns_src="iz $NETPLAN_DIR (templejt)"
  elif [[ -n $cur_dns ]]; then dns_src="iz resolvectl (u netplan-u nije nađen)"; np_dns=$cur_dns
  else dns_src="NIJE PRONAĐEN – unesi ručno"; fi
  box "Pročitano sa sistema za $iface:" \
      "IP:       ${cur_ip:-?}" "Gateway:  ${cur_gw:-?}" \
      "DNS:      ${np_dns:-?}   ← $dns_src" \
      "Search:   ${np_search:-(nema)}"

  net_ask "$cur_ip" "$cur_gw" "$np_dns" "$np_search" || return 1
  local ip=$NET_IP gw=$NET_GW
  local -a dns_arr=("${NET_DNS[@]}") search_arr=("${NET_SEARCH[@]}")

  section "Netplan fajl"
  # --- Koji postojeći netplan fajl se menja (ime se NE menja) ---
  local target tmp f others=() np_files cand
  mapfile -t np_files < <(ls $NETPLAN_DIR/*.yaml 2>/dev/null)
  mapfile -t cand < <(grep -lE "^[[:space:]]+$iface:" "${np_files[@]}" 2>/dev/null)
  if ((${#cand[@]} == 1)); then target=${cand[0]}
  elif ((${#cand[@]} > 1)); then target=$(choose "Interfejs $iface je u više fajlova – koji menjaš?" "${cand[@]}") || return 1
  elif ((${#np_files[@]} == 1)); then target=${np_files[0]}
  elif ((${#np_files[@]} > 1)); then target=$(choose "Koji netplan fajl menjaš?" "${np_files[@]}") || return 1
  else target=$NETPLAN_DIR/50-cloud-init.yaml; warn "U $NETPLAN_DIR nema fajla – praviću $target"; fi
  for f in "${cand[@]}"; do [[ $f != "$target" ]] && others+=("$f"); done
  info "Menja se postojeći fajl: $target"

  # --- Nova sadržina: izmena samo IP/GW/DNS/search za $iface, ostalo ostaje ---
  tmp=$(mktemp)
  if [[ -f $target ]] && python3 -c 'import yaml' 2>/dev/null; then
    python3 - "$target" "$iface" "$ip" "$gw" "$(IFS=,; echo "${dns_arr[*]}")" "$(IFS=,; echo "${search_arr[*]}")" > "$tmp" <<'PY' || { err "Ne mogu da pročitam $target"; rm -f "$tmp"; return 1; }
import sys, yaml
f, iface, ip, gw, dns, search = sys.argv[1:7]
d = yaml.safe_load(open(f)) or {}
net = d.get('network') or {}; d['network'] = net
net.setdefault('version', 2)
eth = net.get('ethernets') or {}; net['ethernets'] = eth
if iface not in eth and len(eth) == 1:          # NIC na klonu drugačije ime
    old = next(iter(eth)); c = eth.pop(old) or {}
    c.pop('match', None); c.pop('set-name', None)
    eth[iface] = c
    print(f"Napomena: interfejs '{old}' u fajlu preimenovan u '{iface}'", file=sys.stderr)
cfg = eth.get(iface) or {}; eth[iface] = cfg
cfg['dhcp4'] = False
cfg.pop('gateway4', None)
cfg['addresses'] = [ip]
rest = [r for r in (cfg.get('routes') or []) if str(r.get('to')) not in ('default', '0.0.0.0/0')]
cfg['routes'] = [{'to': 'default', 'via': gw}] + rest
ns = cfg.get('nameservers') or {}
ns['addresses'] = [x for x in dns.split(',') if x]
if search: ns['search'] = [x for x in search.split(',') if x]
else: ns.pop('search', None)
cfg['nameservers'] = ns
yaml.safe_dump(d, sys.stdout, default_flow_style=None, sort_keys=False)
PY
  else
    warn "python3-yaml nije dostupan – fajl $target se piše iz početka (isto ime)"
    {
      echo "network:"
      echo "  version: 2"
      echo "  ethernets:"
      echo "    $iface:"
      echo "      dhcp4: false"
      echo "      addresses: [$ip]"
      echo "      routes:"
      echo "        - to: default"
      echo "          via: $gw"
      echo "      nameservers:"
      echo "        addresses: [$(IFS=,; echo "${dns_arr[*]}" | sed 's/,/, /g')]"
      ((${#search_arr[@]})) && echo "        search: [$(IFS=,; echo "${search_arr[*]}" | sed 's/,/, /g')]"
    } > "$tmp"
  fi

  section "Izmene (staro → novo)"
  info "Izmene u $target:"
  if [[ -f $target ]]; then diff -u --label "staro: $target" --label "novo: $target" "$target" "$tmp" | sed 's/^/  /'
  else box "$(cat "$tmp")"; fi
  ((${#others[@]})) && warn "Interfejs $iface je definisan i u: ${others[*]} – ti fajlovi idu u bekap da ne bi pregazili izmenu"
  confirm "Snimiti izmene u $target?" || { rm -f "$tmp"; return 1; }

  section "Bekap i upis"
  # Bekap celog $NETPLAN_DIR (van $NETPLAN_DIR, jer netplan čita sve *.yaml)
  nb="$BACKUP_DIR/netplan"
  mkdir -p "$nb"; cp -a $NETPLAN_DIR/. "$nb/"
  ok "Bekap: $nb"; log "BACKUP $NETPLAN_DIR -> $nb"
  setvar NETPLAN_BACKUP "$nb"; setvar NETPLAN_TARGET "$target"
  if [[ $DRY_RUN == 1 ]]; then warn "DRY-RUN – fajl nije upisan"; rm -f "$tmp"; return 0; fi
  for f in "${others[@]}"; do rm -f "$f"; dim "  uklonjen (u bekapu): $f"; done
  install -m 600 "$tmp" "$target"; rm -f "$tmp"
  ok "Upisano u $target (isto ime fajla, chmod 600)"
  # cloud-init ne sme da prepiše mrežu pri sledećem boot-u
  if [[ -d /etc/cloud/cloud.cfg.d ]]; then
    echo "network: {config: disabled}" > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
    ok "cloud-init mrežna konfiguracija isključena"
  fi
  if ! run "netplan generate (validacija)" netplan generate; then
    err "Neispravan netplan – vraćam stari"
    rm -f $NETPLAN_DIR/*.yaml; cp -a "$nb"/*.yaml $NETPLAN_DIR/ 2>/dev/null; return 1
  fi
  setvar NEW_IP "$ip"; setvar NEW_GW "$gw"

  net_apply "$iface" "rm -f $NETPLAN_DIR/*.yaml
cp -a '$nb'/*.yaml $NETPLAN_DIR/
chmod 600 $NETPLAN_DIR/*.yaml
netplan apply" netplan apply
}

# Ako je rollback tajmer aktivan – pitaj da li mreža radi
confirm_network() {
  systemctl is-active --quiet "$ROLLBACK_UNIT.timer" || return 0
  gum style --border thick --border-foreground "$C_WARN" --padding "0 2" \
    "Aktivan je mrežni AUTO-ROLLBACK" "$(systemctl list-timers "$ROLLBACK_UNIT.timer" --no-pager --no-legend | awk '{print "Ističe za: "$4" "$5}')" \
    "IP: $(ip -o -4 addr show scope global | awk '{print $2" "$4}' | xargs)"
  local a
  a=$(choose "Da li nova mreža radi?" "Radi – OTKAŽI rollback" "Ne radi – vrati staru mrežu ODMAH" "Kasnije") || return 0
  case $a in
    Radi*) systemctl stop "$ROLLBACK_UNIT.timer"; ok "Rollback otkazan – nova mreža je trajna"; log "Nova mreža potvrđena";;
    Ne*)   systemctl stop "$ROLLBACK_UNIT.timer"; "$NET_ROLLBACK"; warn "Stara mreža vraćena";;
  esac
}

step_tmpadmin() {
  local tu nu others f
  tu=$(ask "Privremeni user za brisanje (prazno = nema/preskoči)" "$(temp_user)") || return 1
  [[ -z $tu ]] && { ok "Nema privremenog usera – preskočeno"; return 0; }
  if ! id "$tu" &>/dev/null; then
    ok "User $tu ne postoji"
    [[ -d /home/$tu ]] && confirm "Obrisati zaostali /home/$tu?" && run "rm -rf /home/$tu" rm -rf "/home/$tu"
    return 0
  fi
  if [[ ${SUDO_USER:-} == "$tu" ]]; then
    nu=$(getvar NEW_USER)
    err "Ulogovan si kao $tu – ne može da obriše samog sebe."
    box "Odjavi se i uloguj kao ${nu:-novi user}, pa:" "sudo $0 --step $(step_no step_tmpadmin)"
    return 1
  fi
  section "Provera pre brisanja"
  others=$(getent group "$ADMIN_GROUP" | cut -d: -f4 | tr ',' '\n' | grep -vx "$tu" | grep -v '^$' | xargs)
  if [[ -z $others ]]; then err "Nema drugog usera u $ADMIN_GROUP grupi – zaključao bi se! Prekidam."; return 1; fi
  ok "Ostali sudo useri: $others"
  who | grep -w "$tu" && warn "$tu je trenutno ulogovan"
  confirm "Obrisati usera $tu i /home/$tu?" || return 1
  section "Brisanje"
  run "loginctl terminate-user $tu" loginctl terminate-user "$tu"
  pgrep -u "$tu" >/dev/null && run "pkill -u $tu" pkill -KILL -u "$tu"; sleep 2
  for f in $(grep -lw "$tu" /etc/sudoers.d/* 2>/dev/null); do
    dim "── $f"; cat "$f"
    if confirm "Obrisati sudoers fajl $f?"; then backup_file "$f"; run "rm $f" rm -f "$f"; fi
  done
  run "userdel -r $tu" userdel -r "$tu"
  [[ -d /home/$tu ]] && run "rm -rf /home/$tu" rm -rf "/home/$tu"
  getent group "$tu" >/dev/null && run "groupdel $tu" groupdel "$tu"
  id "$tu" &>/dev/null && { err "$tu i dalje postoji"; return 1; }
  ok "$tu obrisan"
}

REPORT=()
chk() {
  local d=$1; shift
  if "$@" &>/dev/null; then ok "$d"; REPORT+=("[ OK ] $d"); else err "$d"; REPORT+=("[FAIL] $d"); fi
}
step_final() {
  local nh nu tu old=$OLD_USER_DEFAULT gw mp rep s fails
  tu=$(temp_user)
  nh=$(getvar NEW_HOSTNAME); nu=$(getvar NEW_USER)
  gw=$(ip route show default | awk '{print $3; exit}')
  REPORT=()
  section "Provere"
  info "Provere:"
  [[ -n $nh ]] && chk "Hostname = $nh" test "$(hostname)" = "$nh"
  chk "/etc/hosts sadrži $(hostname)" grep -qw "$(hostname)" /etc/hosts
  [[ -n $nu ]] && chk "User $nu postoji" id "$nu"
  [[ -n $nu ]] && chk "$nu je u $ADMIN_GROUP grupi" bash -c "id -nG '$nu' | grep -qw $ADMIN_GROUP"
  chk "User $old ne postoji"  bash -c "! id '$old'"
  if [[ -n $tu ]]; then
    chk "Privremeni user $tu ne postoji" bash -c "! id '$tu'"
    chk "/home/$tu ne postoji"           test ! -d "/home/$tu"
  fi
  chk "fstab ispravan (findmnt --verify)" findmnt --verify
  while read -r mp; do chk "Montirano: $mp" findmnt "$mp"; done \
    < <(awk '$1 !~ /^#/ && $2 ~ /^\// && $3 != "swap" {print $2}' /etc/fstab)
  chk "Default ruta postoji" test -n "$gw"
  [[ -n $gw ]] && chk "Gateway $gw odgovara" ping -c2 -W2 "$gw"
  chk "DNS radi (archive.ubuntu.com)" getent hosts archive.ubuntu.com
  chk "Internet (apt izvori / proxy)" check_internet
  for s in "${SERVICES[@]}"; do chk "Servis $s aktivan" svc_ok "$s"; done
  chk "Nema failed servisa" bash -c '[[ -z $(systemctl --failed --no-legend) ]]'
  chk "Netplan rollback nije na čekanju" bash -c "! systemctl is-active --quiet $ROLLBACK_UNIT.timer"
  chk "Vreme sinhronizovano (NTP)" ntp_synced
  # sysdig DKMS modul se NE proverava kao uslov: Cynet radi i preko eBPF-a kad kernel modul nije izgrađen
  if cy_installed; then chk "Cynet serveri dostupni (${CYNET_HOSTS[*]})" cy_net_check; fi
  chk "Reboot nije potreban" no_reboot_required

  section "Izveštaj"
  rep="$REPORT_DIR/vm-provision-report-$(hostname)-$(date +%Y%m%d-%H%M).txt"
  {
    echo "=== VM PROVISION IZVEŠTAJ  $(ts) ==="
    echo "OS: $OS_NAME   vm-provision: $(script_version)"
    echo "Hostname: $(hostname)   Domen: $(getvar DOMAIN)   User: ${nu:-?}"
    echo; printf '%s\n' "${REPORT[@]}"
    echo; echo "--- IP ---";      ip -br a; ip route
    echo; echo "--- DNS ---";     grep -E '^(nameserver|search)' /etc/resolv.conf 2>/dev/null
    if [[ $NET_BACKEND == netplan ]]; then echo; echo "--- Netplan ---"; cat /etc/netplan/*.yaml 2>/dev/null
    else echo; echo "--- NetworkManager ---"; nmcli -f NAME,DEVICE,IP4.ADDRESS,IP4.GATEWAY,IP4.DNS device show 2>/dev/null; fi
    echo; echo "--- Vreme / NTP ---"; timedatectl 2>/dev/null; echo "NTP serveri: $(ntp_servers)"
    echo; echo "--- Diskovi ---"; lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT
    echo; df -hT -x tmpfs -x devtmpfs -x squashfs -x overlay
    echo; command -v vgs >/dev/null && { vgs; lvs; }
    echo; echo "--- fstab ---";   grep -v '^#' /etc/fstab | grep -v '^$'
    echo; echo "--- SSH host key fingerprint ---"
    for f in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf "$f"; done
    echo; echo "machine-id: $(cat /etc/machine-id)"
    echo; echo "--- Servisi ---"
    for s in "${SERVICES[@]}"; do printf '%-15s %s\n' "$s" "$(systemctl is-active "$s" 2>/dev/null)"; done
  } > "$rep" 2>&1

  fails=$(printf '%s\n' "${REPORT[@]}" | grep -c FAIL)
  gum style --border rounded --border-foreground "$C_MAIN" --padding "1 2" --margin "1 0" \
    "$(gum style --foreground "$C_MAIN" 'Operation Summary')" "" \
    "Hostname:  $(hostname)" \
    "User:      ${nu:-?}" \
    "IP:        $(ip -o -4 addr show scope global | awk '{print $4}' | xargs)" \
    "Gateway:   ${gw:-?}" \
    "Domen:     $(getvar DOMAIN)" \
    "Provere:   $(( ${#REPORT[@]} - fails ))/${#REPORT[@]} OK" \
    "Izveštaj:  $rep"
  ((fails == 0)) && ok "Sve provere prošle" || warn "$fails provera nije prošlo – vidi izveštaj"
  if confirm "Reboot mašine sada (preporučeno posle svih izmena)?"; then
    run "reboot" systemctl reboot
  fi
  ((fails == 0))
}

# ============================ MENI ===========================================
status_bar() {
  local ip; ip=$(ip -o -4 addr show scope global | awk '{print $4}' | xargs)
  gum style --border double --border-foreground "$C_MAIN" --padding "0 2" \
    "$(gum style --bold --foreground "$C_MAIN" "VM PROVISION – priprema Linux servera · $OS_NAME")   verzija: $(script_version)" \
    "host: $(hostname)   user: ${SUDO_USER:-root}   ip: ${ip:-?}   domen: $(getvar DOMAIN)" \
    "profil: $(profile_name)" \
    "$([[ $DRY_RUN == 1 ]] && echo '*** DRY-RUN – ništa se ne menja ***')"
}

run_step() {
  local i=$1 fn title n=$(( $1 + 1 ))
  IFS='|' read -r fn title <<<"${STEPS[$i]}"
  clear; header "$(printf '%02d' "$n"). $title"
  log "===== KORAK $n: $title (user: ${SUDO_USER:-root}, dry-run: $DRY_RUN) ====="
  if "$fn"; then
    [[ $DRY_RUN == 1 ]] || mark_done "$n"
    ok "Korak $n završen"; return 0
  fi
  warn "Korak $n nije završen"; return 1
}

quit_script() {
  clear; dim "Log: $LOG_FILE   Bekapovi: $BACKUP_ROOT"
  dim "Nastavak kasnije: sudo vm-provision (urađeni koraci su zapamćeni)"
  exit 0
}

# Posle koraka: nastavi redom / ponovi / meni / izlaz.  Ispisuje: next | repeat | menu
after_step() {
  local i=$1 ok_txt=$2 nxt=$(( $1 + 1 )) opts=() a
  if ((nxt < ${#STEPS[@]})); then
    local mark="○"; is_done $((nxt+1)) && mark="✓"
    opts+=("→ Nastavi: $mark $(printf '%02d' $((nxt+1))). ${STEPS[$nxt]#*|}")
  fi
  opts+=("↻ Ponovi ovaj korak" "☰ Povratak u meni" "✗ Izlaz iz skripte")
  a=$(choose "Korak $(printf '%02d' $((i+1))) $ok_txt – šta dalje?" "${opts[@]}") || { echo menu; return; }
  case $a in
    "→"*) echo next ;;
    "↻"*) echo repeat ;;
    "✗"*) echo quit ;;
    *)    echo menu ;;
  esac
}

# Pokreće korak i nudi nastavak redom dok korisnik ne izabere meni
run_from() {
  local i=$1 res a
  while ((i < ${#STEPS[@]})); do
    if run_step "$i"; then res="završen ✓"; else res="NIJE završen ✗"; fi
    a=$(after_step "$i" "$res")
    case $a in
      quit)   quit_script ;;
      next)   i=$((i+1)) ;;
      repeat) : ;;
      *)      return ;;
    esac
  done
  ok "Prošao si kroz sve korake."; pause
}

run_all() {
  local i n title act auto=0
  for i in "${!STEPS[@]}"; do
    n=$((i+1)); is_done "$n" && continue
    title=${STEPS[$i]#*|}
    if ((auto)); then act=Pokreni     # posle "Nastavi" ne pitaj ponovo
    else
      clear; status_bar
      act=$(choose "Sledeći korak → $(printf '%02d' "$n"). $title" "Pokreni" "Preskoči" "Stani (povratak u meni)") || return
    fi
    auto=0
    case $act in
      Pokreni)
        local res a
        while true; do
          if run_step "$i"; then res="završen ✓"; else res="NIJE završen ✗"; fi
          a=$(after_step "$i" "$res")
          [[ $a == quit ]] && quit_script
          [[ $a == repeat ]] || break
        done
        [[ $a == menu ]] && return
        auto=1 ;;
      Preskoči) continue ;;
      *) return ;;
    esac
  done
  ok "Prošao si kroz sve korake."; pause
}

reset_status() {
  local done_items=() i sel n
  for i in "${!STEPS[@]}"; do is_done $((i+1)) && done_items+=("$(printf '%02d' $((i+1))). ${STEPS[$i]#*|}"); done
  ((${#done_items[@]})) || { dim "Nijedan korak nije označen."; pause; return; }
  sel=$(gum choose --no-limit --header "Space = označi, Enter = resetuj" "${done_items[@]}") || return
  while read -r n; do [[ -n $n ]] && rm -f "$STATE_DIR/$(step_fn $((10#${n%%.*}))).done"; done <<<"$sel"
}

# Uputstvo (UPUTSTVO.md pored skripte; link /usr/local/sbin/vm-provision se razrešava)
show_manual() {
  local doc; doc="$(dirname "$(readlink -f "$0")")/UPUTSTVO.md"
  if [[ -f $doc ]]; then less "$doc"
  else warn "Nema $doc – uradi: cd /opt/vm-provision && git pull"; pause; fi
}

main_menu() {
  local items i n title next sel idx sel_args
  while true; do
    clear; status_bar
    confirm_network
    items=(); next=""
    for i in "${!STEPS[@]}"; do
      n=$((i+1)); title=${STEPS[$i]#*|}
      if is_done "$n"; then items+=("✓ $(printf '%02d' "$n"). $title")
      else items+=("○ $(printf '%02d' "$n"). $title"); [[ -z $next ]] && next="○ $(printf '%02d' "$n"). $title"; fi
    done
    items+=("▶ Pokreni sve preostale korake redom" "↺ Resetuj status koraka" "☰ Prikaži log" "? Uputstvo"
            "✚ Dijagnostika agenata (Cynet + Zabbix)"
            "⇣ Ažuriraj skriptu sa GitHub-a" "◆ Zatvori templejt (seal) – samo na templejt mašini"
            "✖ Ukloni vm-provision sa ove mašine (+ reboot)" "✗ Izlaz")
    sel_args=(); [[ -n $next ]] && sel_args=(--selected "$next")
    sel=$(gum choose --height 24 --header "↑↓ izbor · Enter pokreni   (✓ urađeno, ○ nije)" "${sel_args[@]}" "${items[@]}") || break
    case $sel in
      "▶"*) run_all ;;
      "↺"*) reset_status ;;
      "☰"*) less +G "$LOG_FILE" ;;
      "?"*) show_manual ;;
      "⇣"*) clear; header "Ažuriranje skripte"; self_update; pause ;;
      "✚"*) step_diag; pause ;;
      "◆"*) seal_template; pause ;;
      "✖"*) remove_self; pause ;;
      "✗"*) break ;;
      *) idx=$(sed -E 's/^[^0-9]*([0-9]+)\..*/\1/' <<<"$sel"); run_from $((10#$idx - 1)) ;;
    esac
  done
  clear; dim "Log: $LOG_FILE   Bekapovi: $BACKUP_ROOT"
}

ensure_gum() {
  command -v gum >/dev/null && return 0
  echo "gum (TUI alat) nije instaliran. Instaliram iz Charm repozitorijuma..."
  read -rp "Nastaviti? [Y/n] " a </dev/tty; [[ $a =~ ^[Nn] ]] && exit 1
  if [[ $OS_FAMILY == rhel ]]; then
    printf '[charm]\nname=Charm\nbaseurl=https://repo.charm.sh/yum/\nenabled=1\ngpgcheck=1\ngpgkey=https://repo.charm.sh/yum/gpg.key\n' > /etc/yum.repos.d/charm.repo
    rpm --import https://repo.charm.sh/yum/gpg.key && "$PKG" -y install gum || exit 1
    return 0
  fi
  apt-get update && apt-get install -y curl gpg ca-certificates || exit 1
  mkdir -p /etc/apt/keyrings
  curl -fsSL https://repo.charm.sh/apt/gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/charm.gpg || exit 1
  echo "deb [signed-by=/etc/apt/keyrings/charm.gpg] https://repo.charm.sh/apt/ * *" > /etc/apt/sources.list.d/charm.list
  apt-get update && apt-get install -y gum || exit 1
}

usage() {
  echo "Upotreba: sudo $0 [--dry-run] [--step N] [--list] [--update] [--seal]"
  echo "  --update   ažuriraj skriptu sa GitHub-a (git pull)"
  echo "  --seal     zatvori templejt pre Convert to Template (samo na templejt mašini)"
  echo "  --diag     dijagnostika agenata: Cynet i Zabbix (servis, greške, konekcije, DNS)"
  echo "  --remove   ukloni vm-provision i sve tragove sa ove mašine, pa reboot (ne dira podešavanja)"
  echo; for i in "${!STEPS[@]}"; do printf '  %2d. %s\n' $((i+1)) "${STEPS[$i]#*|}"; done
}

# Verzija skripte: git commit (ako je kloniran repo), inače datum fajla
script_version() {
  local d; d=$(dirname "$(readlink -f "$0" 2>/dev/null || echo "$0")")
  git -C "$d" log -1 --format='%h %cs' 2>/dev/null || date -r "$(readlink -f "$0" 2>/dev/null || echo "$0")" '+%F' 2>/dev/null || echo "?"
}

# Testovi učitavaju samo funkcije (tests/run-tests.sh)
[[ ${VMPROV_SOURCE_ONLY:-0} == 1 ]] && return 0

# ============================ START ==========================================
STEP_ARG=""
while (($#)); do
  case $1 in
    --dry-run) DRY_RUN=1 ;;
    --step)    STEP_ARG=${2:-}; shift ;;
    --seal)    STEP_ARG=seal ;;
    --update)  STEP_ARG=update ;;
    --diag)    STEP_ARG=diag ;;
    --remove|--uninstall) STEP_ARG=remove ;;
    --list|-l|--help|-h) usage; exit 0 ;;
    *) usage; exit 1 ;;
  esac
  shift
done

if [[ $EUID -ne 0 ]]; then
  re_args=()
  case $STEP_ARG in seal) re_args+=(--seal) ;; update) re_args+=(--update) ;; diag) re_args+=(--diag) ;; remove) re_args+=(--remove) ;; "") ;; *) re_args+=(--step "$STEP_ARG") ;; esac
  [[ $DRY_RUN == 1 ]] && re_args+=(--dry-run)
  exec sudo "$0" "${re_args[@]}"
fi

mkdir -p "$STATE_DIR"; touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
exec 9>"$STATE_DIR/.lock"
if ! flock -n 9; then
  echo "vm-provision je već pokrenut u drugoj sesiji (zaključano: $STATE_DIR/.lock). Završi tu sesiju pa pokušaj ponovo."
  exit 1
fi
log "===== START vm-provision $(script_version) (user: ${SUDO_USER:-root}, dry-run: $DRY_RUN) ====="
detect_os
detect_profile
temp_user >/dev/null
ensure_gum
# gum podrazumevano koristi ljubičasto-plavu i roze – sve prebaci na zelenu/crnu
export GUM_CHOOSE_HEADER_FOREGROUND=$C_MAIN GUM_CHOOSE_CURSOR_FOREGROUND=$C_MAIN \
       GUM_CHOOSE_SELECTED_FOREGROUND=$C_MAIN GUM_CHOOSE_ITEM_FOREGROUND="" \
       GUM_CONFIRM_PROMPT_FOREGROUND=$C_MAIN \
       GUM_CONFIRM_SELECTED_BACKGROUND=$C_MAIN GUM_CONFIRM_SELECTED_FOREGROUND=$C_BLACK \
       GUM_CONFIRM_UNSELECTED_BACKGROUND=$C_BLACK GUM_CONFIRM_UNSELECTED_FOREGROUND=$C_MAIN \
       GUM_INPUT_PROMPT_FOREGROUND=$C_MAIN GUM_INPUT_CURSOR_FOREGROUND=$C_MAIN \
       GUM_INPUT_PLACEHOLDER_FOREGROUND=$C_MAIN GUM_INPUT_HEADER_FOREGROUND=$C_MAIN

log "Profil: $SYS_PROFILE | nedostaje: $(sys_missing | paste -sd, -)"
log "OS: $OS_NAME | familija: $OS_FAMILY | paketi: $PKG | mreža: $NET_BACKEND | ssh: $SSH_SVC | admin grupa: $ADMIN_GROUP"
if ! os_supported; then
  warn "$OS_NAME nije na listi testiranih (Ubuntu 20/22/24/26, RHEL-familija 8/9/10)"
  confirm "Nastaviti ipak?" || exit 1
fi

if [[ $STEP_ARG == seal ]]; then seal_template; exit $?; fi
if [[ $STEP_ARG == update ]]; then self_update; exit $?; fi
if [[ $STEP_ARG == diag ]]; then step_diag; exit $?; fi
if [[ $STEP_ARG == remove ]]; then remove_self; exit $?; fi
if [[ -n $STEP_ARG ]]; then
  [[ $STEP_ARG =~ ^[0-9]+$ ]] && ((STEP_ARG >= 1 && STEP_ARG <= ${#STEPS[@]})) || { usage; exit 1; }
  confirm_network
  run_from $((STEP_ARG - 1))
  main_menu; exit 0
fi
main_menu

#!/usr/bin/env bash
# =============================================================================
#  vm-provision.sh — TUI (gum) za pripremu kloniranog Ubuntu templejta (vCenter)
#
#  Pokretanje:   sudo /auto/vm-provision.sh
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
AUTO_DIR=""                               # folder sa domen podfolderima – prazno = sama traži
AUTO_DIR_CANDIDATES=(/auto /root/auto /opt/auto /srv/auto)
CYNET_SCRIPT="cy_easyinstall"             # Cynet installer u svakom domen folderu (binarni fajl, bez .sh)
OLD_USER_DEFAULT="ubuntu"                 # user iz templejta koji se preimenuje
TEMP_USER_DEFAULT=""                      # privremeni admin; prazno = user koji je pokrenuo pripremu (pamti se)
# DNS i search domen se NE upisuju ovde – čitaju se iz postojećeg /etc/netplan
# (svaki templejt/lokacija ima svoj netplan sa svojim DNS-om)
ZBX_CONF="/etc/zabbix/zabbix_agent2.conf"
SERVICES=(ssh vmtoolsd zabbix-agent2 cyservice)
NETPLAN_ROLLBACK_SEC_DEFAULT=600          # auto-rollback mreže ako se ne potvrdi (sek)
# =============================================================================

STATE_DIR="/var/lib/vm-provision"
VARS="$STATE_DIR/vars"
LOG_FILE="/var/log/vm-provision.log"
BACKUP_ROOT="/root/vm-provision-backup"
BACKUP_DIR="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
ROLLBACK_UNIT="vmprov-netplan-rollback"
DRY_RUN="${DRY_RUN:-0}"
PART=""   # globalna promenljiva: poslednja napravljena particija

# Boje: SAMO zelena, crvena i crna (bez plave i žute).
# Osnovni ANSI kodovi (0–15) rade i na vCenter konzoli.
#   2 = zelena (glavna, ✓, okviri, meni)   1 = crvena (✗ greška)
#   9 = svetlocrvena (⚠ upozorenje)          0 = crna (tekst na zelenoj pozadini)
C_MAIN=2; C_WARN=9; C_ERR=1; C_BLACK=0

STEPS=(
  "step_info|Pregled sistema (stanje pre izmena)"
  "step_update_start|Update sistema – početni (apt update/upgrade/autoremove)"
  "step_hostname|Promena hostname-a (+ /etc/hosts, cloud-init)"
  "step_identity|Identitet klona: nove SSH host ključeve + machine-id"
  "step_disks|Diskovi i storage (meni: proširenje, novi disk/LVM, label, fstab, share)"
  "step_zabbix|Zabbix agent2 – Server= (passive) / ServerActive= (active) + restart"
  "step_cynet|Cynet: instalacija / deinstalacija (izbor domena iz podfoldera)"
  "step_user_rename|Preimenovanje usera ubuntu → novi user"
  "step_update_end|Update sistema – završni"
  "step_services|Provera servisa (ssh, vmtoolsd, zabbix-agent2, cyservice)"
  "step_netplan|Netplan: bekap + nova IP/VLAN konfiguracija + apply"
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
  mkdir -p "$BACKUP_DIR"
  cp -a --parents "$1" "$BACKUP_DIR/" && dim "  bekap: $BACKUP_DIR$1"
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
  if [[ -z $t && -n ${SUDO_USER:-} && $SUDO_USER != root && $SUDO_USER != "$OLD_USER_DEFAULT" && $SUDO_USER != "$(getvar NEW_USER)" ]]; then
    t=$SUDO_USER; setvar TEMP_USER "$t"
  fi
  echo "$t"
}
step_no() { local i; for i in "${!STEPS[@]}"; do [[ ${STEPS[$i]%%|*} == "$1" ]] && { echo $((i+1)); return; }; done; }
mark_done()  { mkdir -p "$STATE_DIR"; date '+%F %T' > "$STATE_DIR/step$1.done"; }
is_done()    { [[ -f $STATE_DIR/step$1.done ]]; }

ensure_pkg() {  # ensure_pkg komanda paket
  command -v "$1" >/dev/null && return 0
  warn "Nedostaje '$1' – instaliram paket $2"
  run "apt install $2" apt-get install -y "$2"
}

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
apt_proxy() {
  local p
  p=$(apt-config dump 2>/dev/null | sed -nE 's/^Acquire::(http|https)::Proxy "([^"]+)";/\2/p' | grep -vi '^DIRECT$' | head -1)
  echo "${p:-${https_proxy:-${http_proxy:-}}}"
}
apt_urls() {  # scheme://host[:port] iz apt izvora (stari i deb822 format)
  grep -rhoE 'https?://[^/ "]+' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null | sort -u | head -5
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
    dim "  apt koristi proxy: $proxy"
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
  if ((any_dns)); then err "DNS radi, ali nema veze ka apt izvorima (firewall / gateway?)"
  else err "DNS ne razrešava apt izvore (proveri: resolvectl status)"; fi
  return 1
}

svc_ok() {
  systemctl is-active --quiet "$1" && return 0
  [[ $1 == ssh ]] && systemctl is-active --quiet ssh.socket && return 0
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
      dim "  paket open-vm-tools: $(dpkg-query -W -f='${Version}' open-vm-tools 2>/dev/null || echo 'nije instaliran')"
      ;;
    cyservice)
      dim "  procesi: $(pgrep -u root -f -l 'cy' 2>/dev/null | grep -vi 'cron' | awk '{print $2}' | sort -u | xargs)"
      dim "  restartovan $(systemctl show -p NRestarts --value cyservice) puta od starta"
      [[ $(systemctl show -p NRestarts --value cyservice) =~ ^[1-9] ]] && warn "  cyservice se restartuje – proveri: journalctl -u cyservice"
      ;;
    zabbix-agent2)
      dim "  verzija: $(dpkg-query -W -f='${Version}' zabbix-agent2 2>/dev/null)"
      ;;
    ssh)
      systemctl is-active --quiet ssh.socket && dim "  ssh.socket aktivan (socket activation)"
      ;;
  esac
  return $rc
}

# ============================ KORACI ==========================================

step_info() {
  local os users
  os=$(. /etc/os-release; echo "$PRETTY_NAME")
  users=$(awk -F: '$3>=1000 && $3<65534{print $1}' /etc/passwd | xargs)
  box "Hostname:   $(hostname)" "OS:         $os" "Kernel:     $(uname -r)" \
      "CPU:        $(nproc)    RAM: $(free -h | awk '/Mem:/{print $2}')" \
      "Korisnici:  $users" "Pokrenuto:  ${SUDO_USER:-root}" \
      "Machine-id: $(cat /etc/machine-id 2>/dev/null)"
  section "Mreža"
  ip -br a; ip route show default
  section "Diskovi i LVM"
  lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT
  info "Zauzeće:";    df -hT -x tmpfs -x devtmpfs -x squashfs -x overlay
  if command -v vgs >/dev/null; then info "LVM:"; vgs; lvs; fi
  section "Netplan"
  ls -l /etc/netplan/
  section "Servisi"
  info "Servisi:"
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
  if [[ -n $(dpkg --audit 2>/dev/null) ]]; then
    warn "dpkg ima nedovršene pakete – popravljam"
    run "dpkg --configure -a" dpkg --configure -a
    run "apt -f install" apt-get -y -f install
  fi
}

apt_update_all() {
  section "Provera interneta"
  check_internet || confirm "Nema interneta. Nastaviti ipak?" || return 1
  section "Priprema (sshd folder, dpkg)"
  export DEBIAN_FRONTEND=noninteractive
  ensure_sshd_rundir
  fix_dpkg
  section "APT update / upgrade / autoremove"
  run "apt update"     apt-get update || return 1
  run "apt upgrade"    apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade || return 1
  ensure_sshd_rundir
  fix_dpkg
  run "apt autoremove" apt-get -y autoremove --purge
  if dpkg -s zabbix-agent2 &>/dev/null; then
    ok "zabbix-agent2 verzija: $(dpkg-query -W -f='${Version}' zabbix-agent2)"
  fi
  [[ -f /var/run/reboot-required ]] && warn "Sistem traži reboot ($(cat /var/run/reboot-required.pkgs 2>/dev/null | xargs))"
  return 0
}
step_update_start() { apt_update_all; }
step_update_end()   { apt_update_all; }

step_hostname() {
  local cur new
  cur=$(hostname)
  dim "Trenutni hostname: $cur"
  new=$(ask_req "Novi hostname" "$(getvar NEW_HOSTNAME)" "npr. srv-app01") || return 1
  [[ $new =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || { err "Neispravan hostname (slova, brojevi, crtica)"; return 1; }
  confirm "Promeniti hostname '$cur' → '$new'?" || return 1
  setvar NEW_HOSTNAME "$new"
  section "Bekap i promena hostname-a"
  backup_file /etc/hosts
  backup_file /etc/hostname
  run "hostnamectl set-hostname $new" hostnamectl set-hostname "$new" || return 1
  if grep -q '^127\.0\.1\.1' /etc/hosts; then
    run_sh "/etc/hosts → 127.0.1.1 $new" "sed -i 's/^127\.0\.1\.1.*/127.0.1.1\t$new/' /etc/hosts"
  else
    run_sh "/etc/hosts → 127.0.1.1 $new" "printf '127.0.1.1\t%s\n' '$new' >> /etc/hosts"
  fi
  # da cloud-init ne vrati stari hostname posle reboot-a
  if [[ -d /etc/cloud/cloud.cfg.d ]]; then
    run_sh "cloud-init: preserve_hostname: true" \
      "echo 'preserve_hostname: true' > /etc/cloud/cloud.cfg.d/99-vm-provision-hostname.cfg"
  fi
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
    run "dpkg-reconfigure openssh-server" dpkg-reconfigure -f noninteractive openssh-server
    if [[ $DRY_RUN != 1 ]] && ! ls /etc/ssh/ssh_host_*_key &>/dev/null; then
      run "ssh-keygen -A (fallback – dpkg-reconfigure nije napravio ključeve)" ssh-keygen -A || return 1
    fi
    ensure_sshd_rundir
    run "sshd -t (provera konfiguracije)" sshd -t || return 1
    run "Restart ssh" systemctl restart ssh || return 1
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
    svc_check ssh
    warn "SSH klijent će prijaviti promenjen host key – očekivano (na svom računaru: ssh-keygen -R <ip>)."
  fi
  section "machine-id"
  if confirm "Regenerisati /etc/machine-id (klonovi ne smeju imati isti)?"; then
    dim "Stari: $(cat /etc/machine-id)"
    run_sh "Novi machine-id" \
      "rm -f /etc/machine-id /var/lib/dbus/machine-id && systemd-machine-id-setup && ln -sf /etc/machine-id /var/lib/dbus/machine-id" || return 1
    ok "Novi machine-id: $(cat /etc/machine-id)"
  fi
  return 0
}

# ============================ DISKOVI / STORAGE ===============================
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
    ensure_pkg growpart cloud-guest-utils || return 1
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
  [[ $2 == xfs ]] && { ensure_pkg mkfs.xfs xfsprogs || return 1; }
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
  fs=$(choose "Fajl sistem" ext4 xfs) || return 1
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
  fs=$(choose "Fajl sistem" ext4 xfs) || return 1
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
    ensure_pkg mount.cifs cifs-utils || return 1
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
    ensure_pkg mount.nfs nfs-common || return 1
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
    run "Restart smbd" systemctl restart smbd || return 1
    ufw status 2>/dev/null | grep -q "Status: active" && run "ufw allow Samba" ufw allow samba
    svc_check smbd
    ok "Share: \\\\$(hostname)\\$name"
  else
    ensure_pkg exportfs nfs-kernel-server || return 1
    clients=$(ask_req "Dozvoljeni klijenti (IP ili mreža)" "" "npr. 192.168.10.0/24") || return 1
    nopts=$(ask_req "NFS opcije" "rw,sync,no_subtree_check") || return 1
    line="$dir  $clients($nopts)"
    grep -qE "^${dir}[[:space:]]" /etc/exports 2>/dev/null && { err "$dir je već u /etc/exports"; return 1; }
    backup_file /etc/exports
    run_sh "Upis u /etc/exports: $line" "printf '%s\n' '$line' >> /etc/exports" || return 1
    run "exportfs -ra" exportfs -ra || return 1
    run "Restart nfs-server" systemctl enable --now nfs-server
    ufw status 2>/dev/null | grep -q "Status: active" && run "ufw allow NFS" ufw allow from "$clients" to any port nfs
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
  [[ -f $ZBX_CONF ]] || { warn "Nema $ZBX_CONF – preskačem"; return 0; }
  local cur_srv cur_act srv act amode f
  cur_srv=$(zbx_get Server); cur_act=$(zbx_get ServerActive)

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

# Pronalazi folder sa domen podfolderima u kojima je Cynet installer (imena se čitaju sa diska).
# Redosled: AUTO_DIR iz podešavanja → zapamćen → poznate lokacije → pretraga → ručni unos
# Cynet installer: tačno ime iz podešavanja ILI cy*easyinstall[.sh] (mala/velika slova),
# do 3 nivoa ispod domen foldera (npr. <domen>/cy_easyinstall ili <domen>/cynet/CY_EasyInstall.sh)
# Nikad ne sme da pokupi cy_uninstall.sh – zato ! -iname '*uninstall*'
CY_FIND_EXPR=( \( -name "$CYNET_SCRIPT" -o -iname 'cy*easyinstall' -o -iname 'cy*easyinstall.sh' \) ! -iname '*uninstall*' )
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

find_auto_dir() {
  local c found saved
  saved=$(getvar AUTO_DIR)
  for c in "$AUTO_DIR" "$saved" "${AUTO_DIR_CANDIDATES[@]}"; do
    [[ -n $c ]] && auto_dir_ok "$c" && { AUTO_DIR=$c; break; }
  done
  if ! auto_dir_ok "${AUTO_DIR:-/nema}"; then
    info "Tražim Cynet installer ($CYNET_SCRIPT) po disku..."
    found=$(find /root /opt /srv /home /auto -maxdepth 5 -xdev -type f "${CY_FIND_EXPR[@]}" 2>/dev/null | head -1)
    if [[ -n $found ]]; then
      dim "  nađen: $found"
      AUTO_DIR=$(cy_root_of "$found")
    fi
  fi
  if ! auto_dir_ok "${AUTO_DIR:-/nema}"; then
    warn "Nisam našao Cynet installer automatski"
    AUTO_DIR=$(ask_req "Putanja do foldera u kome su domen podfolderi" "/root/auto") || return 1
    [[ -d $AUTO_DIR ]] || { err "Folder $AUTO_DIR ne postoji"; return 1; }
    if ! auto_dir_ok "$AUTO_DIR"; then
      err "U $AUTO_DIR nema fajla $CYNET_SCRIPT (do 4 nivoa dubine). Sadržaj:"
      find "$AUTO_DIR" -maxdepth 2 | sort | sed 's/^/  /' | head -40
      return 1
    fi
  fi
  setvar AUTO_DIR "$AUTO_DIR"
  ok "Cynet folder: $AUTO_DIR"
}

# ---- Cynet: provera instalacije i deinstalacija ----
cy_pkgs()      { dpkg -l 2>/dev/null | awk '$1 ~ /^ii/ && tolower($2) ~ /cynet/ {print $2}' | xargs; }
cy_installed() { svc_exists cyservice || [[ -n $(cy_pkgs) ]]; }

cy_uninstall() {
  local un="" d pkgs
  d=$(getvar DOMAIN)
  # prvo uninstaller iz domena koji je korišćen, pa bilo koji
  [[ -n $d && -f $AUTO_DIR/$d/cy_uninstall.sh ]] && un="$AUTO_DIR/$d/cy_uninstall.sh"
  [[ -z $un ]] && un=$(find "$AUTO_DIR" -maxdepth 3 -type f -iname 'cy_uninstall*' 2>/dev/null | sort | head -1)
  pkgs=$(cy_pkgs)
  box "Deinstalacija Cynet-a" \
      "Uninstaller:  ${un:-nije nađen}" \
      "Paketi:       ${pkgs:-nema}" \
      "cyservice:    $(systemctl is-active cyservice 2>/dev/null || echo ne postoji)"
  err "Posle deinstalacije mašina ostaje BEZ Cynet zaštite."
  confirm "Deinstalirati Cynet?" || return 1
  if [[ -n $un ]]; then
    chmod +x "$un"
    ( cd "$(dirname "$un")" && run_tty "Cynet deinstalacija" "./$(basename "$un")" ) || warn "Uninstaller je vratio grešku – proveravam stanje"
  elif [[ -n $pkgs ]]; then
    warn "Nema cy_uninstall.sh – uklanjam pakete preko apt-a"
    run "apt purge $pkgs" apt-get -y purge $pkgs || return 1
  else
    err "Nema ni uninstallera ni Cynet paketa"; return 1
  fi
  [[ $DRY_RUN == 1 ]] && return 0
  sleep 5; systemctl daemon-reload
  # provera da je stvarno uklonjen
  if systemctl is-active --quiet cyservice 2>/dev/null; then err "cyservice i dalje radi"; return 1; fi
  pkgs=$(cy_pkgs)
  if [[ -n $pkgs ]]; then
    warn "Ostali su paketi: $pkgs"
    confirm "Ukloniti ih sa apt purge?" && run "apt purge $pkgs" apt-get -y purge $pkgs
  fi
  if cy_installed; then warn "Ostaci Cynet-a i dalje postoje (servis ili paket) – proveri ručno"
  else ok "Cynet deinstaliran (nema servisa ni paketa)"; fi
  setvar CYNET_STATE "uninstalled"
}

step_cynet() {
  local dom dir inst
  local -a cands
  section "Cynet folder"
  find_auto_dir || return 1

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
      Ništa*)        return 0 ;;
      "Deinstaliraj") cy_uninstall; return ;;
      Deinstaliraj*) cy_uninstall || return 1 ;;
      *)             : ;;
    esac
  fi

  section "Izbor domena"
  mapfile -t doms < <(find "$AUTO_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort)
  ((${#doms[@]})) || { err "Nema domen foldera u $AUTO_DIR"; return 1; }
  dom=$(choose "Domen (folder u $AUTO_DIR)" "${doms[@]}") || return 1
  setvar DOMAIN "$dom"
  mapfile -t cands < <(cy_find "$AUTO_DIR/$dom" 3)
  if ((${#cands[@]} == 0)); then
    err "U $AUTO_DIR/$dom nema Cynet installera. Sadržaj:"
    find "$AUTO_DIR/$dom" -maxdepth 2 | sort | sed 's/^/  /' | head -40
    return 1
  elif ((${#cands[@]} > 1)); then
    inst=$(choose "Više installera u $dom – koji pokrećem?" "${cands[@]}") || return 1
  else
    inst=${cands[0]}
  fi
  dir=$(dirname "$inst"); CY_RUN=$(basename "$inst")
  ok "Installer: $inst"

  if [[ -z $(getvar NEW_HOSTNAME) ]]; then
    warn "Hostname još nije promenjen (korak 3) – Cynet će registrovati mašinu kao '$(hostname)'"
    confirm "Nastaviti ipak?" || return 1
  fi
  section "Provera interneta"
  check_internet || confirm "Nema interneta – Cynet treba net. Nastaviti ipak?" || return 1
  section "Instalacija"
  confirm "Pokrenuti $inst ?" || return 1
  chmod +x "$inst"
  ( cd "$dir" && run_tty "Cynet instalacija ($dom)" "./$CY_RUN" ) || return 1
  section "Provera servisa posle instalacije"
  info "Čekam da se cyservice podigne..."; sleep 10
  [[ $DRY_RUN == 1 ]] && return 0
  svc_check cyservice || { err "cyservice nije aktivan"; return 1; }
  setvar CYNET_STATE "installed"
  svc_check vmtoolsd
}

step_user_rename() {
  local old new full p1 p2 f
  old=$(ask_req "Postojeći user" "$OLD_USER_DEFAULT") || return 1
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
  run "usermod -l $new $old"          usermod -l "$new" "$old" || return 1
  run "usermod -d /home/$new -m"      usermod -d "/home/$new" -m "$new" || return 1
  getent group "$old" >/dev/null && run "groupmod -n $new $old" groupmod -n "$new" "$old"
  [[ -n $full ]] && run "chfn -f" chfn -f "$full" "$new"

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
  id "$new"; ls -ld "/home/$new" 2>/dev/null
  id -nG "$new" | grep -qw sudo && ok "$new je u sudo grupi" || warn "$new NIJE u sudo grupi (sudo usermod -aG sudo $new)"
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

# netplan_read <iface> <dns|search>  → vrednosti iz postojećih /etc/netplan/*.yaml, razdvojene zarezom
# Prvo traži pod tim interfejsom; ako ga nema (drugo ime NIC-a na klonu), uzima prvi koji nađe.
netplan_read() {
  local iface=$1 field=$2 key out=""
  [[ $field == dns ]] && key=addresses || key=search
  if command -v python3 >/dev/null && python3 -c 'import yaml' 2>/dev/null; then
    out=$(python3 - "$iface" "$key" <<'PY'
import sys, glob, yaml
iface, key = sys.argv[1], sys.argv[2]
mine, other = [], []
for f in sorted(glob.glob('/etc/netplan/*.yaml')):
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
  local ifaces iface def_if cur_ip cur_gw cur_dns np_dns np_search dns_src ip mask pfx gw dns search mode secs nb
  mapfile -t ifaces < <(ip -o link show | awk -F': ' '$2!="lo"{print $2}' | cut -d@ -f1)
  def_if=$(ip route show default | awk '{print $5; exit}')
  section "Trenutna mreža"
  info "Trenutna konfiguracija:"
  ip -br a; ip route show default
  for f in /etc/netplan/*.yaml; do [[ -f $f ]] && { dim "── $f"; cat "$f"; }; done

  iface=$(gum choose --header "Mrežni interfejs" --selected "${def_if:-${ifaces[0]}}" "${ifaces[@]}") || return 1
  cur_ip=$(ip -o -4 addr show dev "$iface" | awk '{print $4; exit}')
  cur_gw=$(ip route show default dev "$iface" 2>/dev/null | awk '{print $3; exit}')
  # DNS/search iz netplan-a templejta (izvor istine); resolvectl samo kao rezerva
  np_dns=$(netplan_read "$iface" dns)
  np_search=$(netplan_read "$iface" search)
  cur_dns=$(resolvectl dns "$iface" 2>/dev/null | cut -d: -f2- | xargs | sed 's/ /, /g')
  if [[ -n $np_dns ]]; then dns_src="iz /etc/netplan (templejt)"
  elif [[ -n $cur_dns ]]; then dns_src="iz resolvectl (u netplan-u nije nađen)"; np_dns=$cur_dns
  else dns_src="NIJE PRONAĐEN – unesi ručno"; fi
  box "Pročitano sa sistema za $iface:" \
      "IP:       ${cur_ip:-?}" "Gateway:  ${cur_gw:-?}" \
      "DNS:      ${np_dns:-?}   ← $dns_src" \
      "Search:   ${np_search:-(nema)}"

  section "Nova mrežna podešavanja"
  ip=$(ask_req "IP (CIDR '10.0.0.5/24' ili 'IP MASKA')" "$(getvar NEW_IP)" "trenutno: $cur_ip") || return 1
  if [[ $ip == *" "* ]]; then
    read -r ip mask <<<"$ip"
    pfx=$(mask2cidr "$mask") || { err "Neispravna maska $mask"; return 1; }
    ip="$ip/$pfx"; info "→ $ip"
  fi
  [[ $ip == */* ]] || { err "Fali prefiks (/24...)"; return 1; }
  valid_ip "${ip%/*}" && [[ ${ip#*/} =~ ^[0-9]+$ ]] && ((${ip#*/} <= 32)) || { err "Neispravna IP adresa"; return 1; }
  gw=$(ask_req "Gateway" "$(getvar NEW_GW)" "trenutno: $cur_gw") || return 1
  valid_ip "$gw" || { err "Neispravan gateway"; return 1; }
  dns=$(ask_req "DNS (zarezom) – Enter = zadrži iz templejta" "$np_dns" "npr. 10.0.0.53, 10.0.0.54") || return 1
  read -ra dns_arr <<<"$(tr ',;' '  ' <<<"$dns")"
  for d in "${dns_arr[@]}"; do valid_ip "$d" || { err "Neispravan DNS: $d"; return 1; }; done
  search=$(ask "Search domen(i), opciono – Enter = zadrži" "$np_search") || return 1
  read -ra search_arr <<<"$(tr ',;' '  ' <<<"$search")"

  section "Netplan fajl"
  # --- Koji postojeći netplan fajl se menja (ime se NE menja) ---
  local target tmp f others=() np_files cand
  mapfile -t np_files < <(ls /etc/netplan/*.yaml 2>/dev/null)
  mapfile -t cand < <(grep -lE "^[[:space:]]+$iface:" "${np_files[@]}" 2>/dev/null)
  if ((${#cand[@]} == 1)); then target=${cand[0]}
  elif ((${#cand[@]} > 1)); then target=$(choose "Interfejs $iface je u više fajlova – koji menjaš?" "${cand[@]}") || return 1
  elif ((${#np_files[@]} == 1)); then target=${np_files[0]}
  elif ((${#np_files[@]} > 1)); then target=$(choose "Koji netplan fajl menjaš?" "${np_files[@]}") || return 1
  else target=/etc/netplan/50-cloud-init.yaml; warn "U /etc/netplan nema fajla – praviću $target"; fi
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
  # Bekap celog /etc/netplan (van /etc/netplan, jer netplan čita sve *.yaml)
  nb="$BACKUP_DIR/netplan"
  mkdir -p "$nb"; cp -a /etc/netplan/. "$nb/"
  ok "Bekap: $nb"; log "BACKUP /etc/netplan -> $nb"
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
    rm -f /etc/netplan/*.yaml; cp -a "$nb"/*.yaml /etc/netplan/ 2>/dev/null; return 1
  fi
  setvar NEW_IP "$ip"; setvar NEW_GW "$gw"

  section "Primena"
  mode=$(choose "Kako primeniti?" \
    "Apply sa AUTO-ROLLBACK-om (preporučeno preko SSH)" \
    "Apply odmah, bez rollback-a (vCenter konzola)" \
    "Ne primenjuj sada (važi posle reboot-a)") || return 1

  case $mode in
    *ROLLBACK*)
      secs=$(ask_req "Rollback za koliko sekundi ako ne potvrdiš" "$NETPLAN_ROLLBACK_SEC_DEFAULT") || return 1
      cat > "$STATE_DIR/netplan-rollback.sh" <<EOF
#!/bin/sh
rm -f /etc/netplan/*.yaml
cp -a "$nb"/*.yaml /etc/netplan/
chmod 600 /etc/netplan/*.yaml
netplan apply
echo "[\$(date '+%F %T')] NETPLAN ROLLBACK izvršen (vraćen $nb)" >> "$LOG_FILE"
EOF
      chmod +x "$STATE_DIR/netplan-rollback.sh"
      systemctl stop "$ROLLBACK_UNIT.timer" &>/dev/null; systemctl reset-failed "$ROLLBACK_UNIT" &>/dev/null
      run "Rollback zakazan za ${secs}s" systemd-run --unit="$ROLLBACK_UNIT" --on-active="${secs}s" "$STATE_DIR/netplan-rollback.sh" || return 1
      gum style --border thick --border-foreground "$C_WARN" --padding "1 2" \
        "SSH veza na staroj IP će sada verovatno pući." \
        "1. U vCenter-u prebaci mrežni adapter na novi VLAN / Port Group" \
        "2. Poveži se na novu IP: ssh <user>@${ip%/*}" \
        "3. Pokreni ponovo: sudo $0  →  potvrdi novu mrežu" \
        "Ako ne potvrdiš za ${secs}s, stara mreža se vraća automatski."
      confirm "Primeniti sada?" || { systemctl stop "$ROLLBACK_UNIT.timer"; return 1; }
      systemd-run --unit=vmprov-netplan-apply --collect netplan apply
      sleep 4
      ip -br a show "$iface"; ip route show default
      if ping -c2 -W2 "$gw" &>/dev/null; then ok "Gateway $gw odgovara"; else warn "Gateway $gw ne odgovara (VLAN u vCenter-u?)"; fi
      confirm_network
      ;;
    *bez*)
      confirm "Primeniti odmah (bez rollback-a)?" || return 1
      run "netplan apply" netplan apply || return 1
      sleep 3; ip -br a show "$iface"; ip route show default
      ping -c2 -W2 "$gw" &>/dev/null && ok "Gateway $gw odgovara" || warn "Gateway $gw ne odgovara (VLAN u vCenter-u?)"
      ;;
    *) ok "Konfiguracija snimljena – primeniće se pri sledećem boot-u / netplan apply" ;;
  esac
  return 0
}

# Ako je rollback tajmer aktivan – pitaj da li mreža radi
confirm_network() {
  systemctl is-active --quiet "$ROLLBACK_UNIT.timer" || return 0
  gum style --border thick --border-foreground "$C_WARN" --padding "0 2" \
    "Aktivan je netplan AUTO-ROLLBACK" "$(systemctl list-timers "$ROLLBACK_UNIT.timer" --no-pager --no-legend | awk '{print "Ističe za: "$4" "$5}')" \
    "IP: $(ip -o -4 addr show scope global | awk '{print $2" "$4}' | xargs)"
  local a
  a=$(choose "Da li nova mreža radi?" "Radi – OTKAŽI rollback" "Ne radi – vrati staru mrežu ODMAH" "Kasnije") || return 0
  case $a in
    Radi*) systemctl stop "$ROLLBACK_UNIT.timer"; ok "Rollback otkazan – nova mreža je trajna"; log "Netplan potvrđen";;
    Ne*)   systemctl stop "$ROLLBACK_UNIT.timer"; "$STATE_DIR/netplan-rollback.sh"; warn "Stara mreža vraćena";;
  esac
}

step_tmpadmin() {
  local tu nu others f
  tu=$(ask_req "Privremeni user za brisanje" "$(temp_user)") || return 1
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
  others=$(getent group sudo | cut -d: -f4 | tr ',' '\n' | grep -vx "$tu" | grep -v '^$' | xargs)
  if [[ -z $others ]]; then err "Nema drugog usera u sudo grupi – zaključao bi se! Prekidam."; return 1; fi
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
  [[ -n $nu ]] && chk "$nu je u sudo grupi" bash -c "id -nG '$nu' | grep -qw sudo"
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
  chk "Reboot nije potreban" test ! -f /var/run/reboot-required

  section "Izveštaj"
  rep="/root/vm-provision-report-$(hostname)-$(date +%Y%m%d-%H%M).txt"
  {
    echo "=== VM PROVISION IZVEŠTAJ  $(ts) ==="
    echo "Hostname: $(hostname)   Domen: $(getvar DOMAIN)   User: ${nu:-?}"
    echo; printf '%s\n' "${REPORT[@]}"
    echo; echo "--- IP ---";      ip -br a; ip route
    echo; echo "--- DNS ---";     resolvectl dns 2>/dev/null
    echo; echo "--- Netplan ---"; cat /etc/netplan/*.yaml 2>/dev/null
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
    "$(gum style --bold --foreground "$C_MAIN" 'VM PROVISION – Ubuntu templejt')" \
    "host: $(hostname)   user: ${SUDO_USER:-root}   ip: ${ip:-?}   domen: $(getvar DOMAIN)" \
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
  while read -r n; do [[ -n $n ]] && rm -f "$STATE_DIR/step$((10#${n%%.*})).done"; done <<<"$sel"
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
    items+=("▶ Pokreni sve preostale korake redom" "↺ Resetuj status koraka" "☰ Prikaži log" "? Uputstvo" "✗ Izlaz")
    sel_args=(); [[ -n $next ]] && sel_args=(--selected "$next")
    sel=$(gum choose --height 24 --header "↑↓ izbor · Enter pokreni   (✓ urađeno, ○ nije)" "${sel_args[@]}" "${items[@]}") || break
    case $sel in
      "▶"*) run_all ;;
      "↺"*) reset_status ;;
      "☰"*) less +G "$LOG_FILE" ;;
      "?"*) show_manual ;;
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
  apt-get update && apt-get install -y curl gpg ca-certificates || exit 1
  mkdir -p /etc/apt/keyrings
  curl -fsSL https://repo.charm.sh/apt/gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/charm.gpg || exit 1
  echo "deb [signed-by=/etc/apt/keyrings/charm.gpg] https://repo.charm.sh/apt/ * *" > /etc/apt/sources.list.d/charm.list
  apt-get update && apt-get install -y gum || exit 1
}

usage() {
  echo "Upotreba: sudo $0 [--dry-run] [--step N] [--list]"
  echo; for i in "${!STEPS[@]}"; do printf '  %2d. %s\n' $((i+1)) "${STEPS[$i]#*|}"; done
}

# ============================ START ==========================================
STEP_ARG=""
while (($#)); do
  case $1 in
    --dry-run) DRY_RUN=1 ;;
    --step)    STEP_ARG=${2:-}; shift ;;
    --list|-l|--help|-h) usage; exit 0 ;;
    *) usage; exit 1 ;;
  esac
  shift
done

if [[ $EUID -ne 0 ]]; then
  re_args=(); [[ -n $STEP_ARG ]] && re_args+=(--step "$STEP_ARG"); [[ $DRY_RUN == 1 ]] && re_args+=(--dry-run)
  exec sudo "$0" "${re_args[@]}"
fi

mkdir -p "$STATE_DIR"; touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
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

if [[ -n $STEP_ARG ]]; then
  [[ $STEP_ARG =~ ^[0-9]+$ ]] && ((STEP_ARG >= 1 && STEP_ARG <= ${#STEPS[@]})) || { usage; exit 1; }
  confirm_network
  run_from $((STEP_ARG - 1))
  main_menu; exit 0
fi
main_menu

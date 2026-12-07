#!/usr/bin/env bash
# =============================================================================
#  Testovi za vm-provision.sh – bez prave mašine.
#  Za svaku distribuciju (tests/os-release/*) skripta se učitava sa simuliranim
#  sistemskim komandama (tests/mock) i svaki korak se izvršava u DRY-RUN režimu.
#  Proverava se: prepoznavanje OS-a, izbor apt/dnf, netplan/nmcli, ssh/sshd,
#  sudo/wheel, firewall, SELinux, Zabbix repo URL, i da nijedan korak ne pukne.
#
#  Pokretanje:  bash tests/run-tests.sh            (sve distribucije)
#               bash tests/run-tests.sh rocky-9.6  (samo jedna)
# =============================================================================
set -u
T=$(cd "$(dirname "$0")" && pwd); ROOT=$(dirname "$T"); SCRIPT=$ROOT/vm-provision.sh
PASS=0; FAIL=0; FAILS=()
pass() { PASS=$((PASS+1)); printf '    ✓ %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); FAILS+=("$CUR: $1"); printf '    ✗ %s\n' "$1"; }
expect()    { grep -qF -- "$2" "$3" && pass "$1" || fail "$1 (nema: $2)"; }
expect_no() { grep -qF -- "$2" "$3" && fail "$1 (ima: $2)" || pass "$1"; }

run_os() {
  local fx=$1 name; name=$(basename "$fx"); CUR=$name
  local W; W=$(mktemp -d)
  local fam=rhel; [[ $name == ubuntu-* ]] && fam=debian
  local major; major=$(sed -nE 's/^VERSION_ID="?([0-9]+).*/\1/p' "$fx")
  local ver;   ver=$(sed -nE 's/^VERSION_ID="?([0-9.]+)"?/\1/p' "$fx")
  mkdir -p "$W/state" "$W/backup" "$W/auto/dom1" "$W/netplan"
  # netplan templejta (stari format sa gateway4 – skripta treba da ga prebaci u routes)
  cat > "$W/netplan/50-cloud-init.yaml" <<'NP'
network:
  version: 2
  renderer: networkd
  ethernets:
    ens192:
      dhcp4: false
      addresses: [10.20.30.40/24]
      gateway4: 10.20.30.1
      nameservers:
        addresses: [10.20.1.10, 10.20.1.11]
        search: [lab.local]
NP
  export VMPROV_NETPLAN_DIR="$W/netplan"
  touch "$W/auto/dom1/cy_easyinstall" "$W/auto/dom1/cy_uninstall.sh" "$W/auto/dom1/CynetEPSArguments.txt"
  chmod +x "$W/auto/dom1/"*
  printf '%s\n' '### Option: Server' '# Server=' 'Server=127.0.0.1' '' '### Option: ServerActive' '# ServerActive=' 'ServerActive=127.0.0.1' '' '# Hostname=' 'Hostname=Zabbix server' > "$W/zabbix_agent2.conf"

  # ---- okruženje za ovu distribuciju
  export PATH="$T/mock:$PATH" MOCK_LOG="$W/mock.log" GUM_ANSWERS="$W/answers"
  export OS_RELEASE_FILE=$fx DRY_RUN=1 VMPROV_SOURCE_ONLY=1 AUTO_DIR="$W/auto"
  export VMPROV_STATE_DIR="$W/state" VMPROV_LOG_FILE="$W/vmprov.log" VMPROV_BACKUP_ROOT="$W/backup" VMPROV_REPORT_DIR="$W" VMPROV_CYNET_COPY_DIR="$W/cynet-install"
  export MOCK_FAMILY=$fam MOCK_ADMINS="noviuser,tmpadmin"
  if [[ $fam == rhel ]]; then
    export MOCK_UNITS="sshd vmtoolsd zabbix-agent2 cyservice chronyd" MOCK_FW=firewalld MOCK_SELINUX=Enforcing
    export NET_BACKEND_OVERRIDE=nm MOCK_INSTALLED="cyneteps open-vm-tools"
  else
    local ntp=systemd-timesyncd; ((major >= 26)) && ntp=chrony
    export MOCK_UNITS="ssh ssh.socket vmtoolsd zabbix-agent2 cyservice $ntp" MOCK_FW=none MOCK_SELINUX=Disabled
    export NET_BACKEND_OVERRIDE=netplan MOCK_INSTALLED="cyneteps open-vm-tools"
  fi
  cat > "$GUM_ANSWERS" <<'EOF'
Novi hostname	srv-test01
Novi username	noviuser
IP \(CIDR	10.50.60.70 255.255.255.0
^› Gateway	10.50.60.1
Server= \(passive\)	10.0.0.20
Active checks	Isključi
Hostname= u zabbix	ime mašine
!Šta radiš sa Cynet	Deinstaliraj$
!Diskovi i storage	^P\)
Diskovi i storage	Gotovo
Kako primeniti	ROLLBACK
Zabbix verzija	^7\.4
NTP serveri	ntp1.lab.local, 10.20.1.1
EOF

  echo "── $name ($fam, major $major)"
  # ---- 1) prepoznavanje OS-a (u podljusci, da se ne meša sa drugim distribucijama)
  (
    # shellcheck disable=SC1090
    source "$SCRIPT"; detect_os; detect_profile
    echo "PROFILE=$SYS_PROFILE"
    echo "OS_FAMILY=$OS_FAMILY PKG=$PKG SSH_SVC=$SSH_SVC ADMIN_GROUP=$ADMIN_GROUP NET_BACKEND=$NET_BACKEND MAJOR=$OS_MAJOR"
    echo "SERVICES=${SERVICES[*]}"
    os_supported && echo SUPPORTED=yes || echo SUPPORTED=no
    echo "ZBX74=$(zbx_repo_url 7.4)"
    echo "ZBX70=$(zbx_repo_url 7.0)"
    echo "ZBX80=$(zbx_repo_url 8.0)"
    echo "ZBX60=$(zbx_repo_url 6.0)"
  ) > "$W/detect.out" 2>&1
  if [[ $fam == rhel ]]; then
    expect "familija rhel / dnf / sshd / wheel / nm" "OS_FAMILY=rhel PKG=dnf SSH_SVC=sshd ADMIN_GROUP=wheel NET_BACKEND=nm MAJOR=$major" "$W/detect.out"
    expect "servisi koriste sshd" "SERVICES=sshd vmtoolsd" "$W/detect.out"
    local dist=rhel; case $name in rocky-*) dist=rocky ;; almalinux-*) dist=alma ;; centos-*) dist=centos ;; esac
    expect "Zabbix 7.4 URL" "ZBX74=https://repo.zabbix.com/zabbix/7.4/release/$dist/$major/noarch/zabbix-release-latest-7.4.el$major.noarch.rpm" "$W/detect.out"
    expect "Zabbix 7.0 URL" "ZBX70=https://repo.zabbix.com/zabbix/7.0/$dist/$major/" "$W/detect.out"
  else
    expect "familija debian / apt / ssh / sudo / netplan" "OS_FAMILY=debian PKG=apt SSH_SVC=ssh ADMIN_GROUP=sudo NET_BACKEND=netplan MAJOR=$major" "$W/detect.out"
    expect "Zabbix 7.4 URL" "ZBX74=https://repo.zabbix.com/zabbix/7.4/release/ubuntu/pool/main/z/zabbix-release/zabbix-release_latest_7.4+ubuntu${ver}_all.deb" "$W/detect.out"
    expect "Zabbix 7.0 URL" "ZBX70=https://repo.zabbix.com/zabbix/7.0/ubuntu/pool/main/z/zabbix-release/zabbix-release_latest_7.0+ubuntu${ver}_all.deb" "$W/detect.out"
  fi
  expect "verzija je podržana" "SUPPORTED=yes" "$W/detect.out"
  expect "profil: iz templejta" "PROFILE=template" "$W/detect.out"
  if [[ $fam == rhel ]]; then
    expect "Zabbix 8.0 URL (release raspored)" "ZBX80=https://repo.zabbix.com/zabbix/8.0/release/" "$W/detect.out"
    expect "Zabbix 6.0 URL (stari raspored)"   "zabbix-release-latest-6.0.el$major.noarch.rpm" "$W/detect.out"
  else
    expect "Zabbix 8.0 URL (release raspored)" "ZBX80=https://repo.zabbix.com/zabbix/8.0/release/ubuntu/pool/main/z/zabbix-release/zabbix-release_latest_8.0+ubuntu${ver}_all.deb" "$W/detect.out"
    expect "Zabbix 6.0 URL (stari raspored)"   "ZBX60=https://repo.zabbix.com/zabbix/6.0/ubuntu/pool/main/z/zabbix-release/zabbix-release_latest_6.0+ubuntu${ver}_all.deb" "$W/detect.out"
  fi

  # ---- 2) svaki korak u DRY-RUN režimu
  local st out rc
  for st in step_info step_ntp step_update_start step_base step_hostname step_identity step_disks \
            step_zabbix step_cynet step_user_rename step_services step_network step_final; do
    out="$W/$st.out"
    /usr/bin/timeout 20 bash -c 'source "$1"; detect_os; detect_profile; ZBX_CONF="$2"; "$3"' _ "$SCRIPT" "$W/zabbix_agent2.conf" "$st" > "$out" 2>&1 </dev/null; rc=$?
    ((rc == 124)) && { fail "$st – ZAGLAVIO (20 s) – poslednje: $(grep -E '\[gum' "$out" | tail -1)"; continue; }
    if grep -qE 'syntax error|unbound variable|command not found|bad substitution|bad array subscript|integer expression expected' "$out"; then
      fail "$st – bash greška: $(grep -m1 -E 'syntax error|unbound variable|command not found|bad substitution|bad array|integer expression' "$out")"
    elif [[ $st != step_final ]] && ((rc != 0)); then
      fail "$st – izlazni kod $rc (poslednje: $(grep -vE '^\s*$|\[gum' "$out" | tail -1))"
    else
      pass "$st prolazi"
    fi
  done

  # ---- 3) da li su izabrane prave komande za distribuciju
  if [[ $fam == rhel ]]; then
    expect "update: dnf upgrade"            '$ dnf -y upgrade'                         "$W/step_update_start.out"
    expect_no "update: bez apt-get"         'apt-get'                                  "$W/step_update_start.out"
    expect "SSH: ssh-keygen -A"             '$ ssh-keygen -A'                          "$W/step_identity.out"
    expect "SSH: SELinux restorecon"        '$ restorecon -R /etc/ssh'                 "$W/step_identity.out"
    expect "SSH: restart sshd"              '$ systemctl restart sshd'                 "$W/step_identity.out"
    expect_no "SSH: bez dpkg-reconfigure"   'dpkg-reconfigure'                         "$W/step_identity.out"
    expect "NTP: chronyd"                   'enable --now chronyd'                     "$W/step_ntp.out"
    expect "Zabbix: firewalld 10050"        '$ firewall-cmd --permanent --add-port=10050/tcp' "$W/step_zabbix.out"
    expect "Zabbix: Server= upis"           'Server=10.0.0.20'                         "$W/step_zabbix.out"
    expect "Zabbix: ServerActive isključen" '# ServerActive='                          "$W/step_zabbix.out"
    expect "Mreža: nmcli modify"            '$ nmcli connection modify 5fb06bd0-0bb0-7ffb-45f1-d6edd65f3e03 ipv4.method manual ipv4.addresses 10.50.60.70/24 ipv4.gateway 10.50.60.1 ipv4.dns 10.20.1.10,10.20.1.11 ipv4.dns-search lab.local' "$W/step_network.out"
    expect "Mreža: DNS iz NM konekcije"     'iz NM konekcije (templejt)'               "$W/step_network.out"
    expect "Mreža: rollback nmcli up"       "nmcli connection up '5fb06bd0"            "$W/step_network.out"
    expect "User: wheel grupa"              'wheel'                                    "$W/step_user_rename.out"
    expect "Cynet: uninstall"               'cy_uninstall.sh'                          "$W/step_cynet.out"
  else
    expect "update: apt-get upgrade"        '$ apt-get -y -o Dpkg::Options::=--force-confdef' "$W/step_update_start.out"
    expect_no "update: bez dnf"             '$ dnf'                                    "$W/step_update_start.out"
    expect "SSH: dpkg-reconfigure"          '$ dpkg-reconfigure -f noninteractive openssh-server' "$W/step_identity.out"
    expect "SSH: restart ssh"               '$ systemctl restart ssh'                  "$W/step_identity.out"
    expect "SSH: /run/sshd zaštita"         'RuntimeDirectoryPreserve'                 "$W/step_identity.out"
    if ((major >= 26)); then expect "NTP: chrony" 'enable --now chrony' "$W/step_ntp.out"
    else expect "NTP: systemd-timesyncd" 'enable --now systemd-timesyncd' "$W/step_ntp.out"; fi
    expect "Zabbix: Server= upis"           'Server=10.0.0.20'                         "$W/step_zabbix.out"
    expect "Mreža: netplan routes"          'via: 10.50.60.1'                          "$W/step_network.out"
    expect "Mreža: maska → /24"             '10.50.60.70/24'                           "$W/step_network.out"
    expect "Mreža: DNS iz netplan-a"        '10.20.1.10, 10.20.1.11   ← iz'             "$W/step_network.out"
    expect "Mreža: isto ime fajla"          'Menja se postojeći fajl: '"$W"'/netplan/50-cloud-init.yaml' "$W/step_network.out"
    expect "Mreža: gateway4 uklonjen"       '-      gateway4: 10.20.30.1'              "$W/step_network.out"
    expect "User: sudo grupa"               'sudo'                                     "$W/step_user_rename.out"
  fi
  expect "Hostname: hostnamectl"            '$ hostnamectl set-hostname srv-test01'    "$W/step_hostname.out"
  expect "User: usermod -l"                 '$ usermod -l noviuser'                    "$W/step_user_rename.out"
  expect "User: usermod -d -m"              '$ usermod -d /home/noviuser -m noviuser'  "$W/step_user_rename.out"
  expect "User: groupmod -n"                '$ groupmod -n noviuser'                   "$W/step_user_rename.out"
  if [[ $fam == rhel ]]; then expect "User: dodat u wheel" '$ usermod -aG wheel noviuser' "$W/step_user_rename.out"
  else expect "User: dodat u sudo" '$ usermod -aG sudo noviuser' "$W/step_user_rename.out"; fi
  expect "User: provera id + ls /home"      '$ ls -la /home'                           "$W/step_user_rename.out"
  expect "Osnovni paketi: templejt ima sve" 'Svi osnovni paketi su već instalirani'    "$W/step_base.out"
  expect "Diskovi: pregled i izlaz"         'LVM'                                      "$W/step_disks.out"

  # ---- 4) Zabbix kad agent NIJE instaliran → instalacija iz zvaničnog repoa
  out="$W/zbx_install.out"
  MOCK_UNITS="${MOCK_UNITS/zabbix-agent2/}" /usr/bin/timeout 20 bash -c 'source "$1"; ZBX_CONF="$2"; detect_os; step_zabbix' _ "$SCRIPT" "$W/nema.conf" > "$out" 2>&1 </dev/null
  if [[ $fam == rhel ]]; then
    expect "Zabbix install: dnf zabbix-release" "\$ dnf -y install https://repo.zabbix.com/zabbix/7.4/release/" "$out"
  else
    expect "Zabbix install: zabbix-release deb" "zabbix-release_latest_7.4+ubuntu${ver}_all.deb" "$out"
    expect "Zabbix install: dpkg -i"            '$ dpkg -i' "$out"
  fi
  if [[ $fam == rhel ]]; then expect "Zabbix install: paket zabbix-agent2" '$ dnf -y install zabbix-agent2' "$out"
  else expect "Zabbix install: paket zabbix-agent2" 'apt-get install -y zabbix-agent2' "$out"; fi

  # ---- 5) Zabbix VEĆ instaliran (kao u templejtu): deinstalacija i zamena drugom verzijom
  out="$W/zbx_uninstall.out"
  printf '%s\t%s\n' 'je već instaliran' 'Deinstaliraj' 'Zabbix repozitorijum' 'Ukloni' > "$W/ans_un"
  GUM_ANSWERS="$W/ans_un" MOCK_INSTALLED="$MOCK_INSTALLED zabbix-agent2 zabbix-release" \
    /usr/bin/timeout 20 bash -c 'source "$1"; ZBX_CONF="$2"; detect_os; step_zabbix' _ "$SCRIPT" "$W/zabbix_agent2.conf" > "$out" 2>&1 </dev/null
  if [[ $fam == rhel ]]; then expect "Zabbix: deinstalacija (dnf remove)" '$ dnf -y remove zabbix-agent2*' "$out"
  else expect "Zabbix: deinstalacija (apt purge)" '$ apt-get -y purge zabbix-agent2*' "$out"; fi
  expect "Zabbix: deinstalacija – podešavanja zapamćena" 'Zapamćena podešavanja: Server=127.0.0.1' "$out"
  expect "Zabbix: deinstalacija – uklonjen repo" 'Uklanjanje zabbix-release' "$out"

  out="$W/zbx_reinstall.out"
  printf '%s\t%s\n' 'je već instaliran' 'drugu verziju' 'Zabbix verzija agenta' '^6\.0' 'Tačna verzija' '6.0.48' > "$W/ans_re"
  GUM_ANSWERS="$W/ans_re" MOCK_INSTALLED="$MOCK_INSTALLED zabbix-agent2" \
    /usr/bin/timeout 20 bash -c 'source "$1"; ZBX_CONF="$2"; detect_os; step_zabbix' _ "$SCRIPT" "$W/zabbix_agent2.conf" > "$out" 2>&1 </dev/null
  grep -qE 'command not found|unbound variable|syntax error' "$out" && fail "Zabbix zamena verzije – bash greška: $(grep -m1 -E 'command not found|unbound variable|syntax error' "$out")"
  expect "Zabbix: zamena – repo 6.0" '/zabbix/6.0/' "$out"
  if [[ $fam == rhel ]]; then expect "Zabbix: tačna verzija 6.0.48" '$ dnf -y install zabbix-agent2-6.0.48' "$out"
  else expect "Zabbix: tačna verzija 6.0.48" 'apt-get install -y zabbix-agent2=6.0.48' "$out"; fi

  # ---- 6) Cynet: dostupnost servera (CYNET_HOSTS + adrese iz CynetEPSArguments.txt)
  out="$W/cy_net.out"
  printf '%s\n' '-server my-tenant.cynet.com -port 443' > "$W/args.txt"
  /usr/bin/timeout 20 bash -c 'source "$1"; detect_os; cy_net_check "$2"' _ "$SCRIPT" "$W/args.txt" > "$out" 2>&1 </dev/null
  expect "Cynet mreža: cdn.cynet.com"            'cdn.cynet.com – dostupan'      "$out"
  expect "Cynet mreža: sav.cynet.com"            'sav.cynet.com – dostupan'      "$out"
  expect "Cynet mreža: adresa iz Arguments fajla" 'my-tenant.cynet.com – dostupan' "$out"

  # ---- 7) Kernel i sysdig: DKMS nije izgrađen → ponovna izgradnja
  out="$W/cy_kernel.out"
  printf '%s\t%s\n' '!sysdig \(Cynet\) – šta' 'Ponovo izgradi' 'sysdig \(Cynet\) – šta' 'Ništa' > "$W/ans_k"
  GUM_ANSWERS="$W/ans_k" MOCK_INSTALLED="$MOCK_INSTALLED sysdig" MOCK_DKMS="scap/8.0.0: added" \
    /usr/bin/timeout 20 bash -c 'source "$1"; detect_os; cy_kernel_check' _ "$SCRIPT" > "$out" 2>&1 </dev/null
  expect "Kernel/sysdig: prepoznat neizgrađen modul" 'sysdig DKMS modul NIJE izgrađen' "$out"
  expect "Kernel/sysdig: dkms autoinstall"          '$ dkms autoinstall -k'          "$out"
  grep -qE 'command not found|unbound variable|syntax error' "$out" && fail "Kernel/sysdig – bash greška: $(grep -m1 -E 'command not found|unbound variable|syntax error' "$out")"

  # ---- 7b) Dijagnostika agenata (Cynet + Zabbix)
  out="$W/diag.out"
  /usr/bin/timeout 30 bash -c 'source "$1"; ZBX_CONF="$2"; detect_os; step_diag' _ "$SCRIPT" "$W/zabbix_agent2.conf" > "$out" 2>&1 </dev/null
  grep -qE 'command not found|unbound variable|syntax error' "$out" && fail "Dijagnostika – bash greška: $(grep -m1 -E 'command not found|unbound variable|syntax error' "$out")"
  expect "Dijagnostika: Cynet servis"          'Cynet – servis'                         "$out"
  expect "Dijagnostika: Cynet konekcije (ss)"  'Cynet – sa kim agent STVARNO razgovara' "$out"
  expect "Dijagnostika: Cynet DNS"             'cdn.cynet.com →'                        "$out"
  expect "Dijagnostika: Zabbix mreža"          'Zabbix agent2 – mreža'                  "$out"
  expect "Dijagnostika: Zabbix savet za server" 'zabbix_get -s'                         "$out"

  # ---- 7c) Uklanjanje vm-provision sa mašine (dry-run: ništa se ne briše ni ne rebootuje)
  out="$W/remove.out"
  printf '%s\t%s\n' 'Upiši UKLONI' 'UKLONI' 'Poslednja potvrda' 'yes' > "$W/ans_rm"
  GUM_ANSWERS="$W/ans_rm" /usr/bin/timeout 30 bash -c 'source "$1"; detect_os; remove_self' _ "$SCRIPT" > "$out" 2>&1 </dev/null
  grep -qE 'command not found|unbound variable|syntax error' "$out" && fail "Uklanjanje – bash greška: $(grep -m1 -E 'command not found|unbound variable|syntax error' "$out")"
  expect "Uklanjanje: ne dira podešavanja (napomena)" 'NE dira se: hostname' "$out"
  expect "Uklanjanje: bekapovi/izveštaji" 'bekapovi i izveštaji' "$out"
  expect "Uklanjanje: preimenovanje (ostaju fajlovi)" 'Fajlovi koji ostaju' "$out"
  expect "Uklanjanje: skripta i status na kraju" 'status i log vm-provision-a' "$out"
  expect "Uklanjanje: DRY-RUN ne rebootuje" 'DRY-RUN – reboot je preskočen' "$out"
  expect_no "Uklanjanje: u DRY-RUN nema restarta" 'Restart za 5 sekundi' "$out"

  # ---- 8) Zatvaranje templejta (seal) – sve stavke u dry-run
  out="$W/seal.out"
  printf '%s\t%s\n' 'Upiši TEMPLEJT' 'TEMPLEJT' 'Ugasiti mašinu' 'no' 'Preuzeti novu verziju' 'no' > "$W/ans_s"
  GUM_ANSWERS="$W/ans_s" /usr/bin/timeout 30 bash -c 'source "$1"; detect_os; seal_template' _ "$SCRIPT" > "$out" 2>&1 </dev/null
  grep -qE 'command not found|unbound variable|syntax error' "$out" && fail "Seal – bash greška: $(grep -m1 -E 'command not found|unbound variable|syntax error' "$out")"
  expect "Seal: logovi"            '$ journalctl --vacuum-time=1s'          "$out"
  expect "Seal: machine-id"        'machine-id → prazan'                    "$out"
  expect "Seal: SSH ključevi + servis za nove pri boot-u" 'vmprov-ssh-keygen' "$out"
  expect "Seal: bash istorija"     'bash istorija (root i /home/*)'         "$out"
  expect "Seal: status skripte"    'Status, bekapovi i izveštaji'           "$out"

  [[ ${KEEP:-0} == 1 ]] && echo "    (izlazi: $W)" || rm -rf "$W"
}

# ============================================================================
#  Sistem podignut OD NULE: nema open-vm-tools, zabbix-agent2, Cynet-a ni usera
#  iz templejta; Cynet installer je na CD-ROM-u (ISO u vCenter-u)
# ============================================================================
run_fresh() {
  local fx=$1 name; name=$(basename "$fx"); CUR="$name (od nule)"
  local W; W=$(mktemp -d)
  local fam=rhel; [[ $name == ubuntu-* ]] && fam=debian
  local grp=wheel; [[ $fam == debian ]] && grp=sudo
  mkdir -p "$W/state" "$W/backup" "$W/emptyauto" "$W/cdrom/DOMEN-X"
  touch "$W/cdrom/DOMEN-X/cy_easyinstall" "$W/cdrom/DOMEN-X/cy_uninstall.sh" "$W/cdrom/DOMEN-X/CynetEPSArguments.txt"
  export PATH="$T/mock:$PATH" MOCK_LOG="$W/mock.log" GUM_ANSWERS="$W/answers"
  export OS_RELEASE_FILE=$fx DRY_RUN=1 VMPROV_SOURCE_ONLY=1 AUTO_DIR="$W/emptyauto" OLD_USER_DEFAULT=nepostojeci
  export VMPROV_STATE_DIR="$W/state" VMPROV_LOG_FILE="$W/vmprov.log" VMPROV_BACKUP_ROOT="$W/backup" VMPROV_REPORT_DIR="$W" VMPROV_CYNET_COPY_DIR="$W/cynet-install"
  export MOCK_FAMILY=$fam MOCK_INSTALLED="" MOCK_CDROM="$W/cdrom" MOCK_VIRT=vmware MOCK_ADMINS="root"
  if [[ $fam == rhel ]]; then export MOCK_UNITS="sshd" MOCK_FW=firewalld MOCK_SELINUX=Enforcing NET_BACKEND_OVERRIDE=nm
  else export MOCK_UNITS="ssh ssh.socket" MOCK_FW=none MOCK_SELINUX=Disabled NET_BACKEND_OVERRIDE=netplan; fi
  printf '%s\t%s\n' \
    'Odakle instalirati Cynet' 'CD-ROM' \
    'Nema usera'               'Napravi' \
    '^› Username'              'adminuser' \
    'Privremeni user'          '' \
    'NTP serveri'              'ntp1.lab.local' > "$GUM_ANSWERS"

  echo "── $name – SISTEM OD NULE ($fam)"
  ( source "$SCRIPT"; detect_os; detect_profile; echo "PROFILE=$SYS_PROFILE"; echo "MISSING=$(sys_missing | paste -sd, -)" ) > "$W/detect.out" 2>&1
  expect "profil: čist sistem" "PROFILE=fresh" "$W/detect.out"
  expect "nedostaje open-vm-tools, zabbix, Cynet" "MISSING=open-vm-tools,zabbix-agent2,Cynet" "$W/detect.out"
  local st out rc
  for st in step_info step_base step_ntp step_cynet step_user_rename step_tmpadmin; do
    out="$W/$st.out"
    /usr/bin/timeout 20 bash -c 'source "$1"; detect_os; detect_profile; "$2"' _ "$SCRIPT" "$st" > "$out" 2>&1 </dev/null; rc=$?
    if ((rc == 124)); then fail "$st – ZAGLAVIO (20 s) – poslednje: $(grep -E '\[gum' "$out" | tail -1)"
    elif grep -qE 'syntax error|unbound variable|command not found|bad substitution|bad array subscript' "$out"; then
      fail "$st – bash greška: $(grep -m1 -E 'syntax error|unbound variable|command not found|bad substitution|bad array' "$out")"
    elif ((rc != 0)); then fail "$st – izlazni kod $rc (poslednje: $(grep -vE '^\s*$|\[gum' "$out" | tail -1))"
    else pass "$st prolazi"; fi
  done
  expect "pregled: profil čist sistem"        'Profil: čist sistem (od nule)'  "$W/step_info.out"
  if [[ $fam == rhel ]]; then
    expect "osnovni paketi: dnf open-vm-tools"  '$ dnf -y install open-vm-tools'   "$W/step_base.out"
    expect "osnovni paketi: vmtoolsd start"     '$ systemctl enable --now vmtoolsd' "$W/step_base.out"
  else
    expect "osnovni paketi: apt open-vm-tools"  'apt-get install -y open-vm-tools'  "$W/step_base.out"
    expect "osnovni paketi: open-vm-tools start" '$ systemctl enable --now open-vm-tools' "$W/step_base.out"
  fi
  expect "osnovni paketi: chrony instaliran i uključen" '$ systemctl enable --now chrony' "$W/step_base.out"
  expect "Cynet: nađen CD-ROM"                 'CD-ROM / ISO: /dev/sr0 (CYNET_ISO)' "$W/step_cynet.out"
  expect "Cynet: domen sa CD-a"                'Domen: DOMEN-X'                     "$W/step_cynet.out"
  expect "Cynet: kopija sa CD-a na disk"       "\$ cp -a $W/cdrom/DOMEN-X/. $W/cynet-install/DOMEN-X/" "$W/step_cynet.out"
  expect "Cynet: pokretanje iz kopije"         "$W/cynet-install/DOMEN-X/cy_easyinstall" "$W/step_cynet.out"
  expect "Cynet: ponudi izbacivanje CD-a"      'Odmontirati i izbaciti CD'          "$W/step_cynet.out"
  expect "User: nov user sa admin pravom"      "\$ useradd -m -s /bin/bash -G $grp adminuser" "$W/step_user_rename.out"
  expect "Privremeni user: preskočeno"         'Nema privremenog usera'             "$W/step_tmpadmin.out"
  [[ ${KEEP:-0} == 1 ]] && echo "    (izlazi: $W)"
  unset MOCK_CDROM OLD_USER_DEFAULT
}

fixtures=("$T"/os-release/*)
[[ $# -gt 0 ]] && fixtures=("${@/#/$T/os-release/}")
for fx in "${fixtures[@]}"; do run_os "$fx"; done
# od nule: starija i novija verzija iz obe familije (ili samo tražene)
fresh=("$T/os-release/ubuntu-20.04" "$T/os-release/ubuntu-26.04" "$T/os-release/rhel-8.10" "$T/os-release/rocky-9.6" "$T/os-release/almalinux-10.0")
[[ $# -gt 0 ]] && fresh=("${fixtures[@]}")
for fx in "${fresh[@]}"; do run_fresh "$fx"; done
echo
echo "══ Rezultat: $PASS prošlo, $FAIL palo ══"
((FAIL)) && printf '  ✗ %s\n' "${FAILS[@]}"
((FAIL == 0))

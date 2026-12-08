# VM-PROVISION – priprema multi-OS Linux servera

📖 **Detaljno uputstvo: [UPUTSTVO.md](UPUTSTVO.md)** (otvara se i iz menija skripte: „? Uputstvo“)
⚡ **Brzi start (jedna strana): [BRZI-START.md](BRZI-START.md)** · 📝 **Izmene: [CHANGELOG.md](CHANGELOG.md)**

Interactive TUI tool (Bash + Gum) for post-deployment provisioning, network configuration, and template preparation of multi-OS Linux servers (Ubuntu & RHEL families).

![Glavni meni vm-provision](docs/glavni-meni.png)

*Glavni meni (koraci sa ✓ urađeni, ○ preostali; dole dijagnostika, ažuriranje, zatvaranje templejta, uklanjanje).*
Koraci idu redom kroz meni, svaki traži potvrdu, nudi trenutne vrednosti kao podrazumevane i pamti šta je urađeno (✓).

## Podržani sistemi (prepoznaju se automatski)

| Familija | Verzije | Paketi | Mreža | SSH | Admin grupa | Firewall | NTP |
|----------|---------|--------|-------|-----|-------------|----------|-----|
| Ubuntu | 20.04 · 22.04 · 24.04 · 26.04 | apt | netplan | ssh | sudo | ufw | timesyncd / chrony |
| RHEL · Rocky · AlmaLinux · CentOS Stream · Oracle | 8 · 9 · 10 | dnf | NetworkManager | sshd | wheel | firewalld + SELinux | chrony |

**Profil se prepoznaje sam:** *iz templejta* (ima open-vm-tools, zabbix-agent2, Cynet, usera iz templejta) ili *čist sistem* (od nule): tada skripta nudi instalaciju onoga što fali, Cynet sa CD-ROM-a / ISO-a i pravljenje novog admin usera.

## Koraci

| # | Korak |
|---|-------|
| 1 | Pregled sistema: OS, profil, mreža, vreme, diskovi, servisi |
| 2 | Vreme i NTP: zona, NTP serveri (čitaju se sa mašine), sinhronizacija |
| 3 | Update – početni (`apt` / `dnf` upgrade + autoremove) |
| 4 | Osnovni paketi koji nedostaju: open-vm-tools, LVM, growpart, chrony... (za sistem od nule) |
| 5 | Hostname (+ `/etc/hosts`, cloud-init) |
| 6 | Identitet klona: nove SSH host ključeve (poređenje staro/novo), novi `machine-id`, iSCSI initiator, random-seed |
| 7 | Diskovi i storage – meni: proširenje (growpart/LVM), nov disk u postojeći ili nov LVM, label, fstab preko UUID-a, SMB/NFS mount, Samba/NFS share |
| 8 | Zabbix agent2 – instalacija (**verzija 8.0 … 5.0 i tačna verzija iz liste**, **dodatni pluginovi**: mongodb/postgresql/mssql…), zamena verzije ili deinstalacija, popravka pogrešnog repoa, `Server=` / `ServerActive=` / `Hostname=`, firewall 10050 |
| 9 | Cynet – instalacija / deinstalacija, sa diska **ili CD-ROM-a / ISO-a**, domeni se čitaju iz podfoldera; provera dostupnosti Cynet servera (443); posle instalacije provera da `cyservice` radi (active + enabled) |
| 10 | User: preimenovanje usera iz templejta (`usermod -l`, `-d -m`, `groupmod -n`, `chfn`) + admin pravo (`sudo` / `wheel`), ili **nov user sa admin pravom** |
| 11 | Update – završni |
| 12 | Provera servisa: ssh/sshd, vmtoolsd, zabbix-agent2, cyservice |
| 13 | Mreža: nova IP/VLAN preko netplan-a ili NetworkManager-a, bekap, **auto-rollback** |
| 14 | Brisanje privremenog admin usera (opciono na sistemu od nule) |
| 15 | Završna provera + izveštaj + reboot |

**Van koraka (meni):** ✚ dijagnostika agenata (Cynet + Zabbix) · ⇣ ažuriranje skripte · ◆ zatvaranje templejta (seal) · ✖ uklanjanje vm-provision-a (+ reboot)

## Instalacija i pokretanje

```bash
# jednom, u templejtu
git clone https://github.com/nsimic2022/vm-provision.git /opt/vm-provision
chmod +x /opt/vm-provision/vm-provision.sh
ln -sf /opt/vm-provision/vm-provision.sh /usr/local/sbin/vm-provision

# na svakom klonu
sudo vm-provision               # meni
sudo vm-provision --dry-run     # samo prikazuje komande, ništa ne menja
sudo vm-provision --step 13     # direktno jedan korak
sudo vm-provision --list
sudo vm-provision --diag        # dijagnostika agenata (Cynet + Zabbix)
sudo vm-provision --update      # ažuriranje skripte sa GitHub-a
sudo vm-provision --seal        # zatvaranje templejta (samo na templejt mašini)
sudo vm-provision --remove      # uklanjanje vm-provision-a sa mašine (+ reboot)
```

Ažuriranje: `cd /opt/vm-provision && git pull`

## Testovi

```bash
bash tests/run-tests.sh          # 15 verzija OS-a (+5 „od nule“), svi koraci u dry-run režimu sa simuliranim komandama
```

## Fajlovi na mašini

| Putanja | Sadržaj |
|---------|---------|
| `/var/lib/vm-provision/` | urađeni koraci i zapamćene vrednosti |
| `/var/log/vm-provision.log` | log svih komandi |
| `/root/vm-provision-backup/<datum>/` | bekapovi (netplan / NetworkManager, fstab, hosts, chrony, zabbix, sudoers, SSH .pub) |
| `/root/vm-provision-report-<host>-<datum>.txt` | završni izveštaj |

## Sadržaj repozitorijuma

| Fajl / folder | Šta je |
|---------------|--------|
| `vm-provision.sh` | skripta (jedan fajl) |
| `UPUTSTVO.md` | detaljno uputstvo |
| `BRZI-START.md` | kratko uputstvo na jednoj strani |
| `CHANGELOG.md` | šta je menjano i kada |
| `tests/run-tests.sh` | automatski testovi |
| `tests/os-release/` | `/etc/os-release` za svaku podržanu verziju OS-a |
| `tests/mock/` | simulirane sistemske komande za testove |

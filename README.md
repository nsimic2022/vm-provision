# vm-provision

📖 **Detaljno uputstvo: [UPUTSTVO.md](UPUTSTVO.md)** (otvara se i iz menija skripte: „? Uputstvo“)

TUI skripta (bash + [gum](https://github.com/charmbracelet/gum)) za pripremu **Linux servera kloniranog iz vCenter templejta**.
Koraci idu redom kroz meni, svaki traži potvrdu, nudi trenutne vrednosti kao podrazumevane i pamti šta je urađeno (✓).

## Podržani sistemi (prepoznaju se automatski)

| Familija | Verzije | Paketi | Mreža | SSH | Admin grupa | Firewall | NTP |
|----------|---------|--------|-------|-----|-------------|----------|-----|
| Ubuntu | 20.04 · 22.04 · 24.04 · 26.04 | apt | netplan | ssh | sudo | ufw | timesyncd / chrony |
| RHEL · Rocky · AlmaLinux · CentOS Stream · Oracle | 8 · 9 · 10 | dnf | NetworkManager | sshd | wheel | firewalld + SELinux | chrony |

## Koraci

| # | Korak |
|---|-------|
| 1 | Pregled sistema: OS, mreža, vreme, diskovi, servisi |
| 2 | Vreme i NTP: zona, NTP serveri (čitaju se sa mašine), sinhronizacija |
| 3 | Update – početni (`apt` / `dnf` upgrade + autoremove) |
| 4 | Hostname (+ `/etc/hosts`, cloud-init) |
| 5 | Nove SSH host ključeve (poređenje staro/novo) + novi `machine-id` |
| 6 | Diskovi i storage – meni: proširenje (growpart/LVM), nov disk u postojeći ili nov LVM, label, fstab preko UUID-a, SMB/NFS mount, Samba/NFS share |
| 7 | Zabbix agent2 – **instalacija iz zvaničnog repoa ako ga nema** (7.4 / 7.0 LTS), `Server=` / `ServerActive=` / `Hostname=`, firewall 10050 |
| 8 | Cynet – instalacija / deinstalacija, domeni se čitaju iz podfoldera |
| 9 | Preimenovanje usera iz templejta → novi user |
| 10 | Update – završni |
| 11 | Provera servisa: ssh/sshd, vmtoolsd, zabbix-agent2, cyservice |
| 12 | Mreža: nova IP/VLAN preko netplan-a ili NetworkManager-a, bekap, **auto-rollback** |
| 13 | Brisanje privremenog admin usera |
| 14 | Završna provera + izveštaj + reboot |

## Instalacija i pokretanje

```bash
# jednom, u templejtu
git clone https://github.com/nsimic2022/vm-provision.git /opt/vm-provision
chmod +x /opt/vm-provision/vm-provision.sh
ln -sf /opt/vm-provision/vm-provision.sh /usr/local/sbin/vm-provision

# na svakom klonu
sudo vm-provision               # meni
sudo vm-provision --dry-run     # samo prikazuje komande, ništa ne menja
sudo vm-provision --step 12     # direktno jedan korak
sudo vm-provision --list
```

Ažuriranje: `cd /opt/vm-provision && git pull`

## Testovi

```bash
bash tests/run-tests.sh          # 15 verzija OS-a, svi koraci u dry-run režimu sa simuliranim komandama
```

## Fajlovi na mašini

| Putanja | Sadržaj |
|---------|---------|
| `/var/lib/vm-provision/` | urađeni koraci i zapamćene vrednosti |
| `/var/log/vm-provision.log` | log svih komandi |
| `/root/vm-provision-backup/<datum>/` | bekapovi (netplan / NetworkManager, fstab, hosts, chrony, zabbix, sudoers, SSH .pub) |
| `/root/vm-provision-report-<host>-<datum>.txt` | završni izveštaj |

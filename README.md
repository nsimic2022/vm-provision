# vm-provision

📖 **Detaljno uputstvo: [UPUTSTVO.md](UPUTSTVO.md)** (otvara se i iz menija skripte: „? Uputstvo“)

TUI skripta (bash + [gum](https://github.com/charmbracelet/gum)) za pripremu **Ubuntu servera kloniranog iz vCenter templejta**.
Koraci idu redom kroz meni, svaki traži potvrdu, nudi trenutne vrednosti kao podrazumevane i pamti šta je urađeno (✓).

## Koraci

| # | Korak |
|---|-------|
| 1 | Pregled sistema (stanje pre izmena) |
| 2 | Update sistema – početni (`apt update/upgrade/autoremove`) |
| 3 | Hostname (+ `/etc/hosts`, cloud-init `preserve_hostname`) |
| 4 | Identitet klona: nove SSH host ključeve (`rm -rf /etc/ssh/ssh_host_*` → `dpkg-reconfigure openssh-server`, poređenje staro/novo) + novi `machine-id` |
| 5 | Diskovi i storage – meni (vidi ispod) |
| 6 | Zabbix agent2 – `Server=` (passive checks) / `ServerActive=` (active checks), restart i provera |
| 7 | Cynet instalacija ili deinstalacija (`cy_uninstall.sh`, provera da su servis i paketi uklonjeni) – folder (`/auto`, `/root/auto`...) se pronalazi sam, izbor domena (imena se čitaju iz podfoldera), `./cy_easyinstall` |
| 8 | Preimenovanje usera `ubuntu` → novi user (home, grupa, GECOS, sudoers, lozinka) |
| 9 | Update sistema – završni |
| 10 | Provera servisa: `ssh`, `vmtoolsd`, `zabbix-agent2`, `cyservice` |
| 11 | Netplan – menja **postojeći** fajl templejta (isto ime), DNS se čita iz njega, bekap + apply sa auto-rollback-om |
| 12 | Brisanje privremenog admin usera i njegovog home foldera (pokreće se kao novi user) |
| 13 | Završna provera + izveštaj u `/root` |

### Korak 5 – Diskovi i storage (bira se scenario)

- **0** Rescan diskova bez reboot-a + pregled
- **A** Postojeći disk povećan u vCenter-u → `growpart` → `pvresize` → `lvextend -r` (ili `resize2fs` / `xfs_growfs` bez LVM-a)
- **B** Nov disk → u **postojeći** VG (`pvcreate`, `vgextend`) + proširenje izabranog LV-a
- **C** Nov disk → **nov zaseban LVM** + format (ext4/xfs) + label + mount point + fstab
- **D** Nov disk → bez LVM-a + format + label + mount + fstab
- **E** Mrežni share (SMB/CIFS ili NFS) → trajni mount u fstab
- **F** Deljenje foldera preko Samba-e ili NFS export-a

fstab: unos **preko UUID-a** sa `nofail`, bekap `/etc/fstab.bak-<datum>` pre svake izmene, `daemon-reload`, `mount -a`, `findmnt --verify` i automatsko vraćanje bekapa ako `mount -a` padne.

## Instalacija i pokretanje

```bash
sudo cp vm-provision.sh /auto/ && sudo chmod 700 /auto/vm-provision.sh
sudo /auto/vm-provision.sh --dry-run   # samo prikazuje komande, ništa ne menja
sudo /auto/vm-provision.sh             # meni
sudo /auto/vm-provision.sh --step 11   # direktno jedan korak
sudo /auto/vm-provision.sh --list
```

Skripta treba da stoji van home foldera privremenog usera (npr. u `/opt`), jer se on na kraju briše.
Ako `gum` nije instaliran, skripta ga instalira iz Charm apt repozitorijuma (preporuka: instalirati ga u templejt).

## Tipičan tok

1. Kloniraj templejt u vCenter-u, podesi CPU/RAM/diskove.
2. Uloguj se kao privremeni admin i pokreni skriptu → koraci 1–11 (skripta zapamti ko je privremeni admin).
3. Netplan (korak 11) zakazuje auto-rollback mreže; u vCenter-u prebaci NIC na novi VLAN, poveži se na novu IP kao **novi user** i potvrdi mrežu u meniju.
4. Kao novi user: korak 12 (brisanje privremenog usera) i 13 (završna provera, reboot).

## Fajlovi

| Putanja | Sadržaj |
|---------|---------|
| `/var/lib/vm-provision/` | urađeni koraci i zapamćene vrednosti |
| `/var/log/vm-provision.log` | log svih komandi |
| `/root/vm-provision-backup/<datum>/` | bekapovi (`netplan`, `fstab`, `hosts`, zabbix conf, stari SSH `.pub` ključevi...) |
| `/root/vm-provision-report-<host>-<datum>.txt` | završni izveštaj |

## Podešavanja

Na vrhu skripte: `AUTO_DIR` (prazno = skripta sama traži folder sa domen podfolderima, npr. `/auto` ili `/root/auto`), `CYNET_SCRIPT`, `OLD_USER_DEFAULT`, `TEMP_USER_DEFAULT` (prazno = user koji je pokrenuo pripremu), `ZBX_CONF`, `SERVICES`, `NETPLAN_ROLLBACK_SEC_DEFAULT`.

Namenjeno za Ubuntu 22.04 / 24.04 (netplan `routes: - to: default`).

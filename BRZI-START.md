# vm-provision – brzi start

Kratko uputstvo na jednoj strani. Detalji su u [UPUTSTVO.md](UPUTSTVO.md).

## 1. Instalacija skripte (jednom: u templejtu ili na novom sistemu)

```bash
apt install -y git || dnf install -y git
git clone https://github.com/nsimic2022/vm-provision.git /opt/vm-provision
chmod +x /opt/vm-provision/vm-provision.sh
ln -sf /opt/vm-provision/vm-provision.sh /usr/local/sbin/vm-provision
git -C /opt/vm-provision config pull.ff only
```

Ažuriranje: `cd /opt/vm-provision && git pull`

## 2. Pokretanje

```bash
sudo vm-provision               # meni
sudo vm-provision --dry-run     # proba: prikazuje komande, ništa ne menja
sudo vm-provision --step 8      # samo jedan korak
sudo vm-provision --list        # lista koraka
sudo vm-provision --diag        # dijagnostika: Cynet i Zabbix (servis, greške, konekcije, DNS)
sudo vm-provision --update      # ažuriraj skriptu sa GitHub-a
sudo vm-provision --seal        # zatvori templejt – SAMO na templejt mašini
sudo vm-provision --remove      # ukloni vm-provision + tragove, pa reboot (ne dira podešavanja)
```

Tasteri: ↑↓ izbor · Enter potvrda · ←→ Da/Ne · Space označi (više stavki) · Esc odustani

## 3. Mašina iz vCenter templejta

| # | Šta | Napomena |
|---|-----|----------|
| 1 | Pregled | ništa ne menja |
| 2 | NTP | Enter = zadrži servere iz templejta |
| 3 | Update | |
| 4 | Osnovni paketi | obično „sve je instalirano“ |
| 5 | Hostname | + domen za FQDN |
| 6 | SSH ključevi, machine-id, iSCSI | obavezno na svakom klonu |
| 7 | Diskovi | A = povećan disk · B/C = nov disk u LVM · E = zakači tuđi share (rw/ro) · F = deli lokalni folder |
| 8 | Zabbix | Server= (passive), ServerActive= po potrebi, Hostname= |
| 9 | Cynet | domen iz `/root/auto` ili ISO; proveri Cynet servere (443); posle instalacije da `cyservice` radi (active + enabled) |
| 10 | User | `ubuntu` → novo ime + sudo |
| 11–12 | Update, servisi | |
| 13 | Mreža | auto-rollback → vCenter: novi VLAN → login na novu IP → „Radi – OTKAŽI rollback“ |
| 14 | Brisanje privremenog admina | kao **novi** user: `sudo vm-provision --step 14` |
| 15 | Završna provera | izveštaj u `/root`, reboot |

## 4. Sistem podignut od nule

Isti meni; skripta prepozna „čist sistem“ i:
- **korak 4** ponudi open-vm-tools, LVM, growpart, chrony...
- **korak 8** instalira zabbix-agent2 (izbor verzije: 8.0 … 5.0, i tačna verzija)
- **korak 9** uzima Cynet sa **CD-ROM-a / ISO-a** (vCenter: CD/DVD → Datastore ISO → Connected)
- **korak 10** napravi **novog usera sa sudo/wheel pravom**
- **korak 14** može da se preskoči (prazan unos)

## 5. Najčešći problemi

| Problem | Rešenje |
|---------|---------|
| `git pull`: divergent branches | `git fetch origin && git reset --hard origin/main` |
| Zabbix: `Depends: libssl1.1` | Zabbix repo za pogrešan Ubuntu (npr. focal na noble) → korak 8 → „Instaliraj drugu verziju“ |
| `Missing privilege separation directory: /run/sshd` | skripta ispravlja sama; ručno: vidi UPUTSTVO, poglavlje 12 |
| „Nema interneta“, a apt/dnf radi | provera prati apt/dnf proxy i izvore; vidi poruku (DNS / veza / proxy) |
| Posle promene mreže nema veze | VLAN u vCenter-u? Za 10 min se stara mreža vraća sama |
| Cynet ISO se ne vidi | vCenter: CD/DVD → **Connected** → „Ponovo proveri“ |
| sysdig (Cynet) DKMS greška | obično nije problem (Cynet koristi eBPF); ne uklanjaj sysdig; bitno je da `cyservice` radi |
| Da li Cynet / Zabbix agent stvarno radi? | `sudo vm-provision --diag` (status, greške, sa kim agent razgovara, DNS, 443 / 10050 / 10051) |
| „vm-provision je već pokrenut“ | završi drugu sesiju (zaključavanje sprečava dva istovremena pokretanja) |

## 6. Gde je šta

Log `/var/log/vm-provision.log` · bekapovi `/root/vm-provision-backup/<datum>/` · izveštaj `/root/vm-provision-report-*.txt` · status `/var/lib/vm-provision/`

## 7. Templejt

Pre *Convert to Template* na templejt mašini: `sudo vm-provision --seal` (istorija, logovi, machine-id, SSH ključevi sa automatskim pravljenjem novih pri boot-u, keš, status skripte), pa poweroff.

# vm-provision – Multi-OS Linux Server Provisioning

VM-PROVISION is an interactive TUI (Terminal User Interface) tool written in Bash (powered by gum) for fast, safe, and standardized post-deployment provisioning of Ubuntu and RHEL-based Linux servers.
Designed for both virtual machines cloned from vCenter templates and fresh bare-metal/clean installations, it automates critical setup steps—from clone identity reset and LVM storage expansion to network configuration with auto-rollback protection, as well as Zabbix and Cynet agent deployment and diagnostics.

> Kratka verzija na jednoj strani: [BRZI-START.md](BRZI-START.md) · Šta je novo: [CHANGELOG.md](CHANGELOG.md)

**Podržani sistemi** (skripta ih sama prepoznaje):

| Familija | Verzije | Paketi | Mreža | SSH servis | Admin grupa | Firewall | NTP |
|----------|---------|--------|-------|------------|-------------|----------|-----|
| Ubuntu | 20.04, 22.04, 24.04, 26.04 | `apt` | netplan | `ssh` | `sudo` | ufw | systemd-timesyncd ili chrony |
| RHEL i kompatibilni (Rocky, AlmaLinux, CentOS Stream, Oracle) | 8, 9, 10 | `dnf` | NetworkManager (`nmcli`) | `sshd` | `wheel` | firewalld (+ SELinux) | chrony |

Ista skripta radi na svim ovim sistemima. Na drugim verzijama upozori i pita da li da nastavi.

**Dva profila** (skripta ih prepoznaje sama i prikazuje u zaglavlju menija):

| Profil | Kako se prepoznaje | Razlika |
|--------|--------------------|---------|
| **iz templejta** | postoje open-vm-tools, zabbix-agent2, Cynet i user iz templejta (`ubuntu`) | sve se proverava i podešava; user iz templejta se preimenuje; privremeni admin (onaj ko je pokrenuo skriptu) se na kraju briše |
| **čist sistem (od nule)** | nedostaje bar 3 od te 4 stvari | korak 4 nudi instalaciju onoga što fali (open-vm-tools, LVM, growpart, chrony...); zabbix-agent2 se instalira u koraku 8; Cynet može sa CD-ROM-a (ISO); umesto preimenovanja nudi pravljenje novog usera sa admin pravom; privremeni admin nije obavezan |

---

## Sadržaj

1. [Čemu služi skripta](#1-čemu-služi-skripta)
2. [Šta sistem treba da ima](#2-šta-sistem-treba-da-ima)
3. [Instalacija skripte (templejt ili nov sistem)](#3-instalacija-skripte-templejt-ili-nov-sistem)
4. [Tok rada](#4-tok-rada)
5. [Rad sa menijem](#5-rad-sa-menijem)
6. [Koraci 1–15 detaljno](#6-koraci-115-detaljno)
7. [Korak 7 – diskovi i storage](#7-korak-7--diskovi-i-storage)
8. [Korak 13 – mreža (netplan / NetworkManager) i auto-rollback](#8-korak-13--mreža-netplan--networkmanager-i-auto-rollback)
9. [Gde se šta čuva](#9-gde-se-šta-čuva)
10. [Vraćanje iz bekapa](#10-vraćanje-iz-bekapa)
11. [Ažuriranje skripte](#11-ažuriranje-skripte)
12. [Rešavanje problema](#12-rešavanje-problema)
13. [Podešavanja na vrhu skripte](#13-podešavanja-na-vrhu-skripte)
14. [Testovi](#14-testovi)
15. [Poznata ograničenja i preporuke](#15-poznata-ograničenja-i-preporuke)
16. [Dijagnostika agenata (Cynet + Zabbix)](#16-dijagnostika-agenata-cynet--zabbix)
17. [Zatvaranje templejta (seal)](#17-zatvaranje-templejta-seal)
18. [Uklanjanje vm-provision sa mašine](#18-uklanjanje-vm-provision-sa-mašine)

---

## 1. Čemu služi skripta

Svaki nov server, bilo da je kloniran iz templejta ili instaliran od nule, treba da prođe isti niz poslova: vreme i NTP, update, osnovni paketi (open-vm-tools...), novi hostname, novi SSH ključevi, diskovi, Zabbix, Cynet, admin user, nova IP adresa i VLAN, brisanje privremenog admina. Skripta vodi kroz te poslove preko menija:

- koraci idu **redom**, a svaki može da se pokrene i **posebno**
- svaki korak **pokaže trenutno stanje** i ponudi ga kao podrazumevanu vrednost, pa samo menjaš ono što treba
- pre svake promene pravi **bekap** i traži **potvrdu**
- pamti koji su koraci urađeni (oznaka ✓), pa možeš da prekineš i nastaviš kasnije
- sve komande i njihov izlaz upisuje u **log**
- sama prepoznaje **distribuciju** (Ubuntu ili RHEL familija) i **profil** (iz templejta ili od nule) i prema tome bira komande

Ništa se ne izvršava samo od sebe. Za svaku izmenu se pita „Da/Ne“.

---

## 2. Šta sistem treba da ima

Tabela opisuje mašinu **iz templejta**. Za sistem podignut **od nule** dovoljni su podržan OS, user sa sudo/wheel pravom i internet. Ono što nedostaje skripta ponudi da instalira ili napravi: osnovne pakete u koraku 4, Zabbix agent u koraku 8, Cynet (sa CD-ROM-a) u koraku 9 i novog admin usera u koraku 10.

| Šta | Zašto |
|-----|-------|
| Ubuntu 20.04–26.04 ili RHEL/Rocky/Alma/CentOS Stream 8–10 | vidi tabelu na početku |
| Privremeni admin user sa sudo pravima | njim se radi cela priprema, a na kraju se briše |
| User koji se preimenuje (na Ubuntu `ubuntu`; ako ga nema, skripta ponudi listu usera) | postaje stalni user mašine |
| Mrežna konfiguracija sa IP adresom, gateway-om i **DNS-om za tu lokaciju** (netplan na Ubuntu, NetworkManager konekcija na RHEL) | skripta čita DNS odatle; ništa nije upisano u skripti |
| NTP serveri za tu lokaciju (chrony / timesyncd), ako ih koristite | skripta ih čita i nudi kao podrazumevane |
| Internet sa te IP adrese | za `apt`/`dnf`, Zabbix repo i Cynet instalaciju |
| Folder sa Cynet domenima, npr. `/root/auto/<domen>/` – **ili Cynet ISO u CD/DVD drajvu** | u svakom domen folderu `cy_easyinstall`, `CynetEPSArguments.txt`, `cy_uninstall.sh` |
| `open-vm-tools` | proverava se |
| `zabbix-agent2` (nije obavezan) | ako ga nema, skripta ga instalira iz zvaničnog Zabbix repozitorijuma |
| `git`, a po želji i `gum` | `gum` se instalira sam ako ga nema (apt ili dnf repo) |

Struktura Cynet foldera:
```
/root/auto/
├── <domen-1>/
│   ├── cy_easyinstall          ← installer (binarni fajl, bez .sh)
│   ├── CynetEPSArguments.txt   ← parametri za taj domen
│   └── cy_uninstall.sh
├── <domen-2>/
└── <domen-3>/
```
Skripta sama pronalazi folder (`/auto`, `/root/auto`, `/opt/auto`, `/srv/auto` ili pretragom po disku). Imena domena čita iz podfoldera, pa se nov domen folder sam pojavi u meniju.

**Cynet ISO** može imati istu strukturu (domen podfolderi) ili samo jedan domen, sa installerom u korenu ISO-a. VM mora imati CD/DVD uređaj (u vCenter-u: *Edit Settings → Add New Device → CD/DVD Drive*, ako ga nema).

---

## 3. Instalacija skripte (templejt ili nov sistem)

**U templejtu** se radi jednom, pa je svaki klon već ima. **Na sistemu od nule** se radi na samoj mašini, odmah posle instalacije OS-a. Komande su iste, kao root:

```bash
apt install -y git        # Ubuntu
dnf install -y git        # RHEL / Rocky / Alma
git clone https://github.com/nsimic2022/vm-provision.git /opt/vm-provision
chmod +x /opt/vm-provision/vm-provision.sh
ln -sf /opt/vm-provision/vm-provision.sh /usr/local/sbin/vm-provision
vm-provision --list        # provera
```

Posle ovoga postoji komanda `vm-provision`: na templejtu i na svakom klonu, odnosno na novom sistemu.

Ako `git` nije dostupan (npr. nema još pristupa GitHub-u), dovoljno je prebaciti `vm-provision.sh` i `UPUTSTVO.md` u `/opt/vm-provision/` (scp, USB, ISO) i napraviti isti link. Alat `gum` za meni skripta instalira sama (iz Charm apt ili dnf repozitorijuma).

**Podsetnik pri logovanju (opciono).** Dok mašina nije završena, pri svakom logovanju ispisuje se podsetnik:
```bash
tee /etc/profile.d/vm-provision.sh >/dev/null <<'EOF'
if [ ! -f /var/lib/vm-provision/step_final.done ]; then
  echo
  echo "  >>> Mašina nije završena. Pokreni:  sudo vm-provision"
  echo
fi
EOF
```

> ⚠ **Na samom templejtu ne pokreći korake.** Status urađenih koraka (`/var/lib/vm-provision/`) bi se onda prenosio na sve klonove. Ako se to ipak desi, pre gašenja templejta obriši ga: `rm -rf /var/lib/vm-provision`.

---

## 4. Tok rada

### Mašina iz templejta

```
vCenter: Clone → CPU / RAM / diskovi (proširi postojeći ili dodaj nov)
   │
   ▼
Login kao privremeni admin (stara IP adresa, stari VLAN)
   │  sudo vm-provision
   ▼
Koraci 1–12   NTP, update, osnovni paketi, hostname, ključevi, diskovi,
              Zabbix, Cynet, user (preimenovanje / nov), update, servisi
   │
   ▼
Korak 13      mreža (netplan / nmcli) → nova IP (auto-rollback za 10 min)
   │          vCenter: mrežni adapter → novi VLAN / Port Group
   ▼
Login kao NOVI user na NOVOJ IP
   │  sudo vm-provision  → „Radi – OTKAŽI rollback“
   ▼
Korak 14      brisanje privremenog admina
Korak 15      završna provera + izveštaj + reboot
```

Zašto je baš ovim redom:
- **NTP (2) ide prvo**, jer pogrešno vreme ume da pokvari `apt`/`dnf` (potpisi repozitorijuma) i Cynet instalaciju.
- **Hostname (5) ide pre Cynet-a (9)**, jer se Cynet registruje pod imenom mašine.
- **Zabbix (8), Cynet (9) i update (11) idu pre promene mreže (13)**, dok mašina još sigurno ima internet sa stare IP adrese.
- **Osnovni paketi (4) idu odmah posle update-a**, da bi diskovi, Zabbix i ostalo imali potrebne alate.
- **Novi user dobija admin pravo (10)** (`sudo` / `wheel`) pre nego što se privremeni admin obriše.
- **Privremeni admin se briše (14) tek kad se uloguješ kao novi user**, jer user ne može da obriše samog sebe.

### Sistem podignut od nule

```
Instalacija OS-a (Ubuntu ili RHEL familija) + user sa sudo/wheel pravom
   │  instaliraj skriptu (poglavlje 3), po potrebi ubaci Cynet ISO u vCenter-u
   ▼
sudo vm-provision          → u zaglavlju: „profil: čist sistem (od nule)“
   │
Korak 2–3     NTP, update
Korak 4       osnovni paketi: open-vm-tools, LVM, growpart, chrony... (sve označeno)
Korak 5–7     hostname, SSH ključevi / machine-id, diskovi
Korak 8       Zabbix agent2: instalacija iz zvaničnog repoa + Server= ...
Korak 9       Cynet: izvor CD-ROM / ISO → kopija na disk → instalacija → izbaci CD
Korak 10      nov user sa admin pravom (ili preskoči, ako je instalacioni user stalni)
Korak 11–13   update, servisi, mreža (ako IP treba da se promeni)
Korak 14      privremeni admin – prazan unos = preskoči (ako ga nema)
Korak 15      završna provera + izveštaj + reboot
```

---

## 5. Rad sa menijem

![Glavni meni](docs/glavni-meni.png)


```bash
sudo vm-provision               # glavni meni
sudo vm-provision --step 8      # odmah korak 8
sudo vm-provision --dry-run     # samo prikazuje komande, NIŠTA ne menja
sudo vm-provision --list        # lista koraka
sudo vm-provision --diag        # dijagnostika agenata: Cynet i Zabbix (poglavlje 16)
sudo vm-provision --update      # ažuriranje skripte sa GitHub-a (poglavlje 11)
sudo vm-provision --seal        # zatvaranje templejta – SAMO na templejt mašini (poglavlje 17)
sudo vm-provision --remove      # ukloni vm-provision i tragove, pa reboot (poglavlje 18)
```

**Tasteri**

| Taster | Radnja |
|--------|--------|
| ↑ ↓ | kretanje kroz meni |
| Enter | izbor / potvrda |
| ← → | Da / Ne u pitanjima |
| Esc ili Ctrl+C | odustajanje od trenutnog pitanja (korak se prekida i ne označava se kao urađen) |
| Space | označavanje više stavki („Osnovni paketi“ i „Resetuj status“) |

**Glavni meni**

- U zaglavlju: OS, **verzija skripte** (git commit i datum), hostname, user, IP, Cynet domen i **profil** (iz templejta / čist sistem).
- Skripta ne može da radi u dve sesije istovremeno (zaključavanje); druga sesija dobije poruku i izađe.
- `✓ 03. ...` – korak je urađen, `○ 04. ...` – nije urađen. Kursor stoji na prvom neurađenom.
- **▶ Pokreni sve preostale korake redom** – za svaki neurađen korak pita „Pokreni / Preskoči / Stani“.
- **↺ Resetuj status koraka** – skida ✓ sa koraka koje izabereš (na primer da bi ih ponovio u režimu „Pokreni sve“).
- **☰ Prikaži log** – otvara log (izlaz iz pregleda sa `q`).
- **? Uputstvo** – otvara ovo uputstvo.
- **✚ Dijagnostika agenata** – Cynet i Zabbix: servis, greške, stvarne konekcije, DNS (poglavlje 16).
- **⇣ Ažuriraj skriptu sa GitHub-a** – `git pull` uz prikaz šta je novo (poglavlje 11).
- **◆ Zatvori templejt (seal)** – samo na templejt mašini (poglavlje 17).
- **✖ Ukloni vm-provision sa ove mašine** – za kraj, kad je mašina sređena (poglavlje 18).
- **✗ Izlaz**

**Posle svakog koraka** biraš šta dalje:
```
Korak 08 završen ✓ – šta dalje?
> → Nastavi: ○ 09. Cynet ...
  ↻ Ponovi ovaj korak
  ☰ Povratak u meni
  ✗ Izlaz iz skripte
```
Ako korak nije uspeo, piše „NIJE završen ✗“, pa ga možeš ponoviti.

**Dugačak ispis (pregledi, dijagnostika).** Duge preglede (pregled sistema, „0“ i „P“ u diskovima, dijagnostika agenata) skripta otvara u pregledaču: pomeranje strelicama i PgUp/PgDn, pretraga sa `/`, izlaz sa `q`. Kratak ispis se prikaže normalno. Ceo tok je uvek i u logu („☰ Prikaži log“, takođe pregledač).

**Kako se čita ispis**

```
══ ▶ Passive checks – Server= ══════════    ← veća celina u koraku
── Restart zabbix-agent2 ───────────────    ← jedna komanda
$ systemctl restart zabbix-agent2           ← tačna komanda koja se izvršava
✓ Restart zabbix-agent2                     ← uspelo
✗ ...                                       ← greška (crveno)
⚠ ...                                       ← upozorenje (svetlocrveno)
```

**Dry-run.** Sa `--dry-run` skripta prolazi kroz sva pitanja i prikazuje komande koje bi izvršila, ali ništa ne menja i ne označava korake kao urađene. Preporuka je da prvi put tako probaš na probnom klonu.

---

## 6. Koraci 1–15 detaljno

### 1. Pregled sistema
Ne menja ništa. Prikazuje prepoznati OS, **profil i šta nedostaje** (open-vm-tools, zabbix-agent2, Cynet, user iz templejta), šta skripta za taj OS koristi (paketi, mreža, ssh, admin grupa), hostname, CPU i RAM, korisnike, machine-id, SELinux i firewall, mrežu, vreme i NTP, diskove i LVM, netplan fajlove ili NM konekcije i stanje servisa. Korisno je da vidiš stanje pre izmena.

### 2. Vreme i NTP
- prikaže trenutno vreme, zonu, NTP servis i da li je vreme sinhronizovano
- **vremenska zona**: Enter zadržava trenutnu; nova se proverava sa listom zona (npr. `Europe/Belgrade`)
- **NTP servis**: koristi postojeći (chrony ili systemd-timesyncd); ako nema nijednog, ponudi instalaciju chrony-ja
- **NTP serveri**: čitaju se sa mašine i nude kao podrazumevani; Enter ih zadržava
  - chrony: stare `server`/`pool` linije se zakomentarišu (`# vm-provision: ...`), a novi serveri upisuju u blok `# >>> vm-provision NTP`; ponovno pokretanje zamenjuje taj blok, ne dodaje nov
  - timesyncd: `/etc/systemd/timesyncd.conf.d/50-vm-provision.conf`
- `timedatectl set-ntp true`, restart servisa, čeka sinhronizaciju do 60 sekundi i prikaže izvore (`chronyc sources` / `timesync-status`)
- bekap svakog menjanog fajla

### 3. Update sistema – početni
- proveri internet (videti [Rešavanje problema](#12-rešavanje-problema))
- **Ubuntu**: pripremi `/run/sshd`, završi nedovršene `dpkg` instalacije, pa `apt update` → `apt upgrade` → `apt autoremove --purge`. Konfiguracioni fajlovi se ne prepisuju (`--force-confold`).
- **RHEL**: `dnf makecache` → `dnf upgrade` → `dnf autoremove`. Izmenjeni konfiguracioni fajlovi ostaju, a nova verzija se sačuva kao `.rpmnew`.
- prikaže verziju `zabbix-agent2` i upozori ako sistem traži reboot (`/var/run/reboot-required` ili `dnf needs-restarting -r`)

### 4. Osnovni paketi
- prikaže **profil** (iz templejta / čist sistem), šta nedostaje i vrstu virtualizacije
- ponudi listu paketa koji fale, sve označeno; Space označava ili odznačava, Enter instalira:
  - `open-vm-tools` – samo na VMware-u (vCenter vidi IP i hostname, radi čist shutdown i quiesce snapshot)
  - `lvm2`, `parted`, `growpart` (`cloud-guest-utils` / `cloud-utils-growpart`) – za diskove
  - `curl`, `git` – Zabbix repo i ažuriranje skripte
  - `chrony` – ako nema nijednog NTP servisa
  - `policycoreutils-python-utils` – na RHEL-u sa uključenim SELinux-om
- posle instalacije uključi `vmtoolsd` / `open-vm-tools` i chrony
- na mašini iz templejta obično samo napiše „Svi osnovni paketi su već instalirani“

### 5. Promena hostname-a
`hostnamectl` menja samo `/etc/hostname`. Ako `/etc/hosts` ostane sa starim imenom, novo ime se ne razrešava lokalno: `sudo` zna da visi ili da javlja „unable to resolve host“, a programi pucaju na neočekivane načine. Zato korak radi sve odjednom:
- pita za novo kratko ime i **domen za FQDN**. Polje za domen je **prazno po pravilu** (FQDN se retko upisuje), pa Enter znači „bez domena“ i ne daje grešku; pronađeni domen (`hostname -d` ili prvi `search` iz `/etc/resolv.conf`) se nudi samo kao predlog. Bez domena je FQDN jednak imenu mašine, a `/etc/hosts` dobija red `127.0.1.1  <ime>`.
- `hostnamectl set-hostname <ime>` i `--pretty <ime>`
- `/etc/hosts`: red `127.0.1.1  <ime>.<domen> <ime>`
- ako se staro ime pojavljuje i u **drugim redovima** `/etc/hosts` (npr. `10.x.x.x staro.domen staro`), ponudi zamenu; komentari se ne diraju
- kaže cloud-init-u da ne vraća staro ime posle reboot-a (`preserve_hostname: true`)
- bekap `/etc/hosts` i `/etc/hostname`
- **provera**: da se novo ime razrešava (`getent hosts`), da `hostname -f` vraća FQDN, i **gde je još ostalo staro ime** (`/etc/mailname`, Postfix, Zabbix, `/etc/motd`, `/etc/issue`...); to se samo prijavljuje, a za Zabbix uputi na korak 8
- napomena: programi i sesije koji već rade (i trenutna SSH sesija, prompt, `$SESSION_MANAGER`) vide staro ime dok se ne odjaviš, pa je najbolje uraditi reboot na kraju (korak 15)

### 6. Identitet klona: SSH ključevi i machine-id
Svi klonovi imaju iste ključeve kao templejt, a to se mora promeniti.

**SSH host ključevi**
1. pročita i zapamti otiske (fingerprint) starih ključeva; kao bekap čuva samo `.pub` fajlove
2. `rm -rf /etc/ssh/ssh_host_*`
3. Ubuntu: `dpkg-reconfigure openssh-server` (a ako to ne napravi ključeve, `ssh-keygen -A`); RHEL: `ssh-keygen -A` i `restorecon -R /etc/ssh` (SELinux)
4. `sshd -t`, pa restart servisa (`ssh` na Ubuntu, `sshd` na RHEL)
5. tabela **staro ↔ novo** za svaki tip ključa; ako je neki ostao isti, korak javlja grešku

Posle ovoga tvoj SSH klijent prijavljuje „REMOTE HOST IDENTIFICATION HAS CHANGED“. To je očekivano. Na svom računaru pokreni: `ssh-keygen -R <ip-adresa>`.

**machine-id** – pravi novi `/etc/machine-id`, jer klonovi ne smeju imati isti.

**iSCSI initiator ime** – ako postoji `/etc/iscsi/initiatorname.iscsi` (Ubuntu server ima open-iscsi), ponudi novo ime (`iscsi-iname`). Dva klona sa istim IQN-om prave probleme na deljenom storage-u.

**random-seed** – briše `/var/lib/systemd/random-seed` iz templejta; novo seme se pravi pri sledećem boot-u.

### 7. Diskovi i storage
Ima svoj podmeni, opisan u [poglavlju 7](#7-korak-7--diskovi-i-storage).

### 8. Zabbix agent2
**Ako je agent već instaliran** (npr. u vCenter templejtu), prikaže verziju, Zabbix repo i stanje servisa i pita:
- **Zadrži** – samo se podešava konfiguracija (dole)
- **Instaliraj drugu verziju** – zapamti `Server=`/`ServerActive=`/`Hostname=`, napravi bekap conf-a, ukloni agenta i instalira izabranu verziju; zapamćene vrednosti se nude u konfiguraciji
- **Deinstaliraj** – bekap conf-a, `apt purge` / `dnf remove`, po izboru i uklanjanje Zabbix repoa (`zabbix-release`)
- **Ništa** – preskače Zabbix

**Instalacija** (agent ne postoji ili se menja verzija):
- **zvanični Zabbix repozitorijum** (preporučeno), izbor verzije: **8.0 LTS, 7.4, 7.2, 7.0 LTS, 6.4, 6.0 LTS, 5.0 LTS** ili unos druge (X.Y)
- posle dodavanja repoa, **tačna verzija se bira iz liste** dostupnih u toj grani (ili „Najnovija“); kucanje je samo opcija „Unesi ručno“, da se izbegne ponavljanje greške oko decimala
- **dodatni pluginovi** (zasebni paketi: `zabbix-agent2-plugin-mongodb`, `-postgresql`, `-mssql`...) biraju se iz liste posle instalacije agenta; osnovni pluginovi su već ugrađeni u `zabbix-agent2`
- **Agent mora biti iste ili starije verzije od Zabbix servera/proxy-ja.** Noviji server radi sa starijim agentima, a agent noviji od servera nije podržan. Verzija se zato bira prema serveru/proxy-ju, a ne prema mašini: ista verzija važi za sve mašine koje rade sa tim serverom.
- skripta pre instalacije proveri da za izabranu verziju **postoji paket za ovaj OS** (npr. stare verzije nemaju pakete za Ubuntu 26.04 ili RHEL 10) i javi ako ne postoji
- **postojeći Zabbix repo druge verzije, ili za drugu verziju OS-a** (npr. repo za Ubuntu 20.04 „focal“ na Ubuntu 24.04 „noble“) skripta prepozna i ponudi da ga zameni. Takav pogrešan repo je čest uzrok greške `zabbix-agent2 : Depends: libssl1.1`: paketi za 20.04 traže biblioteku koje na 24.04 nema.
  - Ubuntu: `zabbix-release_latest_<verzija>+ubuntu<20.04…26.04>_all.deb` (verzija OS-a se uzima sa mašine) → `dpkg -i` → `apt install zabbix-agent2`
  - RHEL: `zabbix-release-latest-<verzija>.el<8|9|10>.noarch.rpm` (rhel/rocky/alma/centos) → `dnf install zabbix-agent2`; ako postoji EPEL, u njemu se isključe zabbix paketi (`excludepkgs=zabbix*`)
- ili **repozitorijum distribucije** (obično starija verzija)
- posle instalacije: `systemctl enable --now zabbix-agent2`, pa se nastavlja konfiguracija

Zatim prikaže trenutne vrednosti iz `zabbix_agent2.conf` i iz `zabbix_agent2.d/*.conf`.

| Deo | Šta se radi |
|-----|-------------|
| **Passive checks – `Server=`** | uvek se pita; upisuješ IP adresu Zabbix servera ili proxy-ja (može više, odvojeno zarezom) |
| **Active checks – `ServerActive=`** | biraš: ne menjaj / isto kao Server / druga adresa / **isključi (zakomentariši)** |
| **`Hostname=`** | biraš: ime mašine / drugo ime / zakomentariši / ne menjaj |

- Vrednost se menja u onom fajlu u kome je stvarno upisana. Ako nije nigde upisana, upisuje se u odgovarajuću sekciju glavnog fajla.
- `ServerActive=127.0.0.1` je podrazumevana vrednost iz paketa i ne radi ništa korisno, samo puni log greškama. Skripta to prepozna i odmah ponudi isključivanje.
- **`Hostname=`** mora biti tačno isto kao „Host name“ hosta u Zabbix web interfejsu. Bitno je za active checks i autoregistraciju; za passive checks skoro da nije bitno. Ako ostane ime templejta, svi klonovi se javljaju pod istim imenom.
- **Firewall**: na RHEL-u (firewalld) i na Ubuntu sa uključenim ufw-om proveri da li je port **10050/tcp** otvoren za passive checks; ako nije, ponudi da ga otvori.
- Posle izmene: provera konfiguracije (`zabbix_agent2 -T`), restart, pa provera:
  - da li servis radi
  - da li agent sluša na portu 10050
  - veza ka ServerActive:10051, samo ako su active checks uključeni
  - greške u logu, i to samo od poslednjeg pokretanja agenta; kad su active checks isključeni, greške o njima se ne računaju

### 9. Cynet
- prvo proveri postojeću instalaciju (za deinstalaciju izvor nije potreban)
- **izvor installera** – skripta ponudi ono što nađe:
  - **folder na disku** (`/auto`, `/root/auto`, `/opt/auto`, `/srv/auto` ili pretraga)
  - **CD-ROM / ISO** – Cynet ISO ubačen u vCenter-u (*VM → Edit Settings → CD/DVD drive → Datastore ISO File → ✓ Connected*); skripta ga montira samo za čitanje
  - „Ponovo proveri“ – kad tek ubaciš ISO (radi i rescan)
  - ručni unos putanje
- domeni se čitaju iz podfoldera izvora; ako je installer u korenu ISO-a (ISO jednog domena), nema izbora domena
- **ako je Cynet već instaliran**, pita: ništa (samo provera) / deinstaliraj / deinstaliraj pa instaliraj ponovo / instaliraj ponovo preko postojeće
- instalacija: `cd <folder>/<domen> && ./cy_easyinstall`, iz foldera domena, da bi pročitao `CynetEPSArguments.txt` tog domena
- **sa CD-a**: folder domena se prvo kopira u `/root/cynet-install/<domen>`, jer je CD samo za čitanje, pa se installer pokreće iz kopije; posle instalacije ponudi odmontiranje i izbacivanje CD-a (zatim u vCenter-u isključi ISO)
- `cy_uninstall.sh` se **nikad** ne bira kao installer
- deinstalacija: `cy_uninstall.sh` iz istog domena; ako ga nema, uklanjanje Cynet paketa (`apt purge` / `dnf remove`). Na kraju proveri da nema ni servisa ni paketa.
- **pre instalacije**: **provera dostupnosti Cynet servera** na portu 443 — adrese iz `CYNET_HOSTS` (podrazumevano `cdn.cynet.com`, `sav.cynet.com`) **i adrese iz `CynetEPSArguments.txt` izabranog domena**, preko proxy-ja ako je podešen. Ako nisu dostupne, pita da li da nastavi.
- posle instalacije: provera da `cyservice` radi (active) i da je u autostartu (enabled), plus `vmtoolsd`
- „Ništa – samo provera“ (kad je Cynet već instaliran): proveri da `cyservice` radi i da je enabled; ako ne radi, ponudi `enable --now`
- upozorava ako hostname još nije promenjen ili nema interneta

> **Napomena o sysdig/kernel modulu:** Cynet koristi sysdig. Ako kernel modul (DKMS) ne može da se izgradi za aktuelni kernel, Cynet sam pređe na eBPF ili skine odgovarajući drajver — zato skripta oko toga ništa ne proverava ni ne popravlja; bitno je samo da `cyservice` radi. Ako Cynet ipak prijavi problem sa drajverom, to se rešava sa Cynet podrškom (odgovarajući kernel ili novija verzija agenta).

### 10. User – preimenovanje ili nov user
**Preimenovanje usera iz templejta** (podrazumevan je `ubuntu`), istim komandama kao ručno:
```bash
usermod -l noviuser stariuser                 # novo ime
usermod -d /home/noviuser -m noviuser         # premešta home folder
groupmod -n noviuser stariuser                # preimenuje grupu
chfn -f "Ime Prezime" noviuser                # puno ime (opciono)
usermod -aG sudo noviuser                     # admin pravo (na RHEL-u: wheel)
id noviuser; ls -la /home                     # provera
```
- grupe se nasleđuju sa preimenovanjem (isti UID), a admin grupa (`sudo` / `wheel`) se dodaje i eksplicitno; ako je posle toga novi user nema, korak javlja grešku, pa se privremeni admin ne sme brisati

**Ako usera iz templejta nema** (sistem od nule), skripta ponudi:
- preimenovanje nekog od postojećih usera
- **pravljenje novog usera sa admin pravom**: `useradd -m -s /bin/bash -G sudo|wheel`, lozinka i (po želji) kopiranje SSH ključeva trenutnog usera
- preskakanje

Ostalo:
- ažurira i mesta koja `usermod -l` ne menja svuda: `/etc/subuid`, `/etc/subgid`, crontab (`/var/spool/cron/...`) i mail spool (`/var/mail/...`); na RHEL-u `restorecon -R /home/<novi>` (SELinux)
- ispravlja `/etc/sudoers.d` fajlove u kojima se pominje stari user (uz proveru sa `visudo`)
- postavlja lozinku; unosi se dva puta i nigde se ne upisuje
- ako je stari user ulogovan, ponudi da ugasi njegove sesije
- ne može da preimenuje usera kojim si trenutno ulogovan

### 11. Update sistema – završni
Isto kao korak 3. Pokreće se dok je mašina još na staroj mreži.

### 12. Provera servisa
Za `ssh` (na RHEL-u `sshd`), `vmtoolsd`, `zabbix-agent2` i `cyservice` prikaže status, autostart, PID i od kada servis radi, plus dodatne podatke (verzije, broj restartova Cynet-a, `ssh.socket`). Za servis koji ne radi ponudi `enable --now` i prikaže poslednje linije loga. Na kraju ponovi proveru Zabbix-a. Za detaljnu proveru agenata: meni „✚ Dijagnostika agenata“ ili `sudo vm-provision --diag`.

### 13. Mreža (netplan / NetworkManager)
Opisano u [poglavlju 8](#8-korak-13--mreža-netplan--networkmanager-i-auto-rollback).

### 14. Brisanje privremenog admina
- **pokreće se kao NOVI user** (ili drugi user sa sudo/wheel pravom), jer user ne može da obriše samog sebe
- privremeni admin je user koji je **prvi pokrenuo skriptu** na tom klonu; skripta ga zapamti i ponudi
- na sistemu od nule privremeni admin nije obavezan: prazan unos preskače korak
- proveri da postoji drugi user u admin grupi (`sudo` na Ubuntu, `wheel` na RHEL); inače prekida, da ne bi ostao bez pristupa
- gasi sesije i procese, nudi brisanje njegovih `sudoers.d` fajlova, pa `userdel -r` i brisanje home foldera

### 15. Završna provera i izveštaj
Proverava:
- hostname i `/etc/hosts`
- novog usera i da je u admin grupi (`sudo` / `wheel`)
- da user iz templejta i privremeni admin više ne postoje (privremeni samo ako je zapamćen)
- fstab (`findmnt --verify`) i da su svi diskovi iz fstab-a montirani
- default rutu, gateway, DNS i internet
- da je vreme sinhronizovano (NTP)
- ako je Cynet instaliran: da su Cynet serveri dostupni
- servise i da nema servisa u stanju „failed“
- da nema rollback-a mreže na čekanju i da nije potreban reboot

Pravi izveštaj `/root/vm-provision-report-<host>-<datum>.txt` (OS, IP adrese, rute, DNS, netplan ili NM, vreme i NTP, diskovi, LVM, fstab, SSH otisci, machine-id, servisi), prikaže rezime i ponudi reboot.

---

## 7. Korak 7 – diskovi i storage

U podmeniju biraš scenario prema onome što je urađeno u vCenter-u. Posle svake operacije vraćaš se u podmeni, pa ih možeš uraditi koliko god treba. Izlaz je stavka „← Gotovo, nazad“.

| Opcija | Kada | Šta radi |
|--------|------|----------|
| **0** Rescan + pregled | posle izmene diskova u vCenter-u | skenira nove i povećane diskove **bez reboot-a**; prikaže diskove, LVM i fstab |
| **A** Postojeći disk povećan | u vCenter-u si povećao disk | LVM: `growpart` → `pvresize` → `lvextend -r`; bez LVM-a: `growpart` → `resize2fs` / `xfs_growfs`. Radi i za RHEL root (`rhel-root`, `rl-root`, `almalinux-root`...), koji se prepoznaje sam. |
| **B** Nov disk → postojeći LVM | dodao si disk koji treba da proširi postojeći volumen | `pvcreate` → `vgextend` → biraš koji LV proširuješ (ili prostor ostaje slobodan u VG) |
| **C** Nov disk → nov LVM | poseban volumen (data, db, backup, logs...) | GPT particija → `pvcreate` → `vgcreate <ime>-vg` → `lvcreate <ime>-lv` → format + **label** → mount → fstab |
| **D** Nov disk bez LVM-a | jednostavan disk | GPT particija → format + label → mount → fstab |
| **E** ZAKAČI tuđi share → fstab | ovoj mašini treba share sa **drugog servera/NAS-a** (SMB ili NFS) | upisuješ udaljenu adresu (`//server/share` ili `server:/export`); biraš pristup (čitanje+pisanje / samo čitanje); skripta pre upisa proveri da se server razrešava i da je port otvoren; trajni mount `_netdev,nofail,x-systemd.automount` |
| **F** DELI lokalni folder | **ova mašina** postaje server i deli svoj folder | upisuješ **lokalni** folder; Samba (Windows, uz izbor čitanje/pisanje) ili NFS export (Linux) |

> **E vs F:** E je kad *tebi treba tuđi* share (upisuješ udaljenu adresu). F je kad *ti deliš* folder drugima (upisuješ lokalni folder). Ako ti je ponuđena samo lokalna putanja, u meniju si na F.
| **P** Pregled | – | prikaz stanja: diskovi, LVM, zauzeće, fstab, i **mrežni share-ovi** (montirani SMB/NFS na ovoj mašini + šta ova mašina deli preko Samba-e/NFS-a) |

**Pravila za fstab (C, D, E)**
- lokalni diskovi se upisuju **preko UUID-a**: `UUID=…  /mnt/data  ext4  defaults,nofail  0  2` (za xfs je poslednja kolona `0`)
- `nofail` sprečava da se server zaglavi pri boot-u ako disk nestane
- pre **svake** izmene pravi bekap `/etc/fstab.bak-YYYYMMDD-HHMMSS`
- prikaže tačan red i traži potvrdu
- posle upisa: `systemctl daemon-reload` → `mount -a` → `findmnt --verify`
- ako `mount -a` padne, **sam vrati stari fstab**
- ne dozvoljava dva unosa za isti mount point

**Label**: ext4 najviše 16 znakova, xfs najviše 12 (slova, brojevi, `_` i `-`).

**Fajl sistem**: podrazumevan je **ext4 na Ubuntu**, a **xfs na RHEL-u** (kao što je i root na RHEL-u).

**Primer C – disk za bazu**
```
Disk: /dev/sdc (100G) → naziv: db → VG db-vg, LV db-lv → xfs, label db
→ mount /mnt/db → fstab UUID
Kasnije, kad baza poraste: u vCenter-u povećaš sdc → opcija A → izabereš /mnt/db
               ili dodaš nov disk → opcija B → VG db-vg → LV db-lv
```

**Napomene**
- Particije se uvek prave kao GPT, pa rade i za diskove veće od 2 TB.
- Bez LVM-a disk se kasnije može proširiti samo povećanjem u vCenter-u, ne dodavanjem novog diska.
- XFS može samo da se proširuje, ne i da se smanjuje.
- SMB lozinka se čuva u `/root/.smbcred-<share>` (chmod 600), ne u fstab-u.
- Pre opcije F skripta pravi bekap `smb.conf` i `/etc/exports`. Ako Samba konfiguracija nije ispravna (`testparm`), vraća stari `smb.conf`.
- Opcija F na RHEL-u: Samba servis je `smb` (na Ubuntu `smbd`). Kad je SELinux uključen, folder dobija trajni `samba_share_t` kontekst (`semanage fcontext` + `restorecon`). Firewall se otvara preko firewalld-a (`samba`, odnosno `nfs` + `mountd` + `rpc-bind`) ili ufw-a.
- Paketi koji nedostaju instaliraju se sami pod pravim imenom za distribuciju (npr. `cloud-guest-utils` / `cloud-utils-growpart`, `nfs-common` / `nfs-utils`).

---

## 8. Korak 13 – mreža (netplan / NetworkManager) i auto-rollback

Skripta sama bira način: **netplan** na Ubuntu, **NetworkManager (`nmcli`)** na RHEL-u. Unos, prikaz izmena, bekap i auto-rollback izgledaju isto.

**Šta skripta čita sa mašine**
- interfejs (podrazumevan je onaj sa default rutom)
- trenutnu IP adresu i gateway
- **DNS i search domen iz konfiguracije templejta**; svaka lokacija ima svoj, ništa nije upisano u skripti
  - Ubuntu: iz postojećeg netplan fajla
  - RHEL: iz NetworkManager konekcije tog interfejsa (`ipv4.dns`, `ipv4.dns-search`)

**Unos**
- IP adresa kao `10.0.0.5/24` ili kao `10.0.0.5 255.255.255.0` (maska se sama pretvori u `/24`)
- gateway
- DNS i search: Enter zadržava vrednosti iz templejta

**Upis – Ubuntu (netplan)**
- menja se **postojeći netplan fajl, pod istim imenom**; nov fajl se ne pravi
- menja se samo deo za izabrani interfejs (IP, gateway, DNS, search); ostalo ostaje
- stari `gateway4:` se zamenjuje zapisom `routes: - to: default`
- pre snimanja prikaže razliku staro → novo
- bekap celog `/etc/netplan` ide u `/root/vm-provision-backup/<datum>/netplan`
- cloud-init dobija zabranu da menja mrežu (`99-disable-network-config.cfg`)
- `netplan generate` proverava ispravnost; ako ne prođe, vraća se stara konfiguracija

**Upis – RHEL (NetworkManager)**
- menja se **postojeća konekcija** tog interfejsa, ne pravi se nova
- prikaže tabelu staro → novo (metod, IP, gateway, DNS, search)
- bekap: fajl konekcije (`/etc/NetworkManager/system-connections/*.nmconnection` ili `ifcfg-*` na RHEL 8) i ispis `nmcli connection show` u `/root/vm-provision-backup/<datum>/networkmanager`
- `nmcli connection modify <konekcija> ipv4.method manual ipv4.addresses … ipv4.gateway … ipv4.dns … ipv4.dns-search …`
- primena: `nmcli connection up <konekcija>`

**Načini primene**

| Način | Kada |
|-------|------|
| **Apply sa AUTO-ROLLBACK-om** (preporučeno) | preko SSH-a |
| Apply bez rollback-a | sa vCenter konzole |
| Ne primenjuj sada | primeniće se posle reboot-a |

**Kako radi auto-rollback**
1. skripta zakaže vraćanje stare mreže, podrazumevano za **600 sekundi** (netplan: vraćaju se stari fajlovi; NetworkManager: vraća se fajl konekcije, odnosno stare vrednosti, pa `nmcli connection up`)
2. primeni novu konfiguraciju; SSH veza na staroj IP adresi puca
3. **u vCenter-u prebaciš mrežni adapter na novi VLAN / Port Group**
4. povežeš se na **novu IP adresu** kao novi user i pokreneš `sudo vm-provision`
5. na vrhu menija dobiješ pitanje „Da li nova mreža radi?“ → izaberi **„Radi – OTKAŽI rollback“**

Ako za 10 minuta ne potvrdiš, stara mreža se vraća sama, pa ponovo možeš da se povežeš na staru IP adresu. Ponuđena je i opcija „Ne radi – vrati staru mrežu ODMAH“.

---

## 9. Gde se šta čuva

| Putanja | Sadržaj |
|---------|---------|
| `/opt/vm-provision/` | skripta i ovo uputstvo (git repo) |
| `/usr/local/sbin/vm-provision` | link na skriptu |
| `/var/lib/vm-provision/` | urađeni koraci (`<korak>.done`, npr. `step_final.done`), zapamćene vrednosti (`vars`), SSH otisci, skripta za rollback mreže |
| `/var/log/vm-provision.log` | log svih komandi i njihovog izlaza (chmod 600) |
| `/root/vm-provision-backup/<datum-vreme>/` | bekapovi: `netplan/` ili `networkmanager/`, `etc/fstab.*`, `hosts`, `hostname`, chrony/timesyncd, zabbix conf, sudoers, stari SSH `.pub` ključevi |
| `/etc/fstab.bak-<datum-vreme>` | bekap fstab-a pre svake izmene |
| `/root/vm-provision-report-<host>-<datum>.txt` | završni izveštaj |
| `/root/.smbcred-<share>` | kredencijali za SMB mount |
| `/root/cynet-install/<domen>/` | kopija Cynet installera sa CD-ROM-a (odatle se pokreće; uninstaller se traži i ovde) |
| `/mnt/vmprov-cdrom` | mount point za Cynet ISO (samo za čitanje), ako CD već nije montiran |
| `/etc/chrony.conf` ili `/etc/chrony/chrony.conf` | NTP serveri u bloku `# >>> vm-provision NTP` |
| `/etc/systemd/timesyncd.conf.d/50-vm-provision.conf` | NTP serveri za systemd-timesyncd |
| `/etc/systemd/system/ssh.service.d/10-keep-rundir.conf` | ispravka za `/run/sshd` (samo Ubuntu) |
| `/etc/cloud/cloud.cfg.d/99-*.cfg` | cloud-init: ne dira hostname ni mrežu |

---

## 10. Vraćanje iz bekapa

**fstab**
```bash
ls -1t /etc/fstab.bak-* | head          # najnoviji bekapovi
cp -a /etc/fstab.bak-20261203-101500 /etc/fstab
systemctl daemon-reload && mount -a
```

**Netplan**
```bash
ls /root/vm-provision-backup/                       # izaberi datum
rm -f /etc/netplan/*.yaml
cp -a /root/vm-provision-backup/<datum>/netplan/*.yaml /etc/netplan/
chmod 600 /etc/netplan/*.yaml && netplan apply
```

**NetworkManager (RHEL)**
```bash
ls /root/vm-provision-backup/<datum>/networkmanager/
cp -a /root/vm-provision-backup/<datum>/networkmanager/<ime>.nmconnection /etc/NetworkManager/system-connections/
nmcli connection reload && nmcli connection up <ime>
```

**NTP (chrony)** – blok `# >>> vm-provision NTP` obriši, a stare linije `# vm-provision: server ...` odkomentariši; ili vrati fajl iz bekapa:
```bash
cp -a /root/vm-provision-backup/<datum>/etc/chrony.conf /etc/chrony.conf      # RHEL
systemctl restart chronyd
```

**Bilo koji drugi fajl** – u bekapu je sačuvana cela putanja:
```bash
cp -a /root/vm-provision-backup/<datum>/etc/zabbix/zabbix_agent2.conf /etc/zabbix/
systemctl restart zabbix-agent2
```

**Ponavljanje koraka:** iz menija pokreneš korak ponovo, ili mu prvo skineš ✓ preko „↺ Resetuj status“.

---

## 11. Ažuriranje skripte

**Iz menija:** „⇣ Ažuriraj skriptu sa GitHub-a“ ili `sudo vm-provision --update`. Prikaže trenutnu verziju i spisak novih izmena, pa posle potvrde uradi `git pull`. Ako se istorija razlikuje, ponudi `git reset --hard origin/main` (lokalne izmene se gube) i na kraju ponudi pokretanje nove verzije.

**Ručno:**
```bash
cd /opt/vm-provision && git pull
git log --oneline -1          # koja je verzija
```
Link `vm-provision` odmah pokreće novu verziju.

- **Osveži i templejt**, da novi klonovi dobiju novu verziju.
- Ako je repo **privatan**, `git pull` traži username i token (GitHub → Settings → Developer settings → Fine-grained token → samo ovaj repo → Contents: Read-only). Obična GitHub lozinka ne radi.
- Ako `git pull` javi grešku (na primer zbog lokalnih izmena ili posle promene istorije na GitHub-u):
  ```bash
  cd /opt/vm-provision && git fetch origin && git reset --hard origin/main
  ```

---

## 12. Rešavanje problema

**„Missing privilege separation directory: /run/sshd“** (Ubuntu)
Na 22.04 i novijim ssh radi preko `ssh.socket`, a systemd briše `/run/sshd` pri restartu ssh-a. Skripta to ispravlja sama (koraci 3, 6 i 11). Ručno:
```bash
mkdir -p /etc/systemd/system/ssh.service.d
printf '[Service]\nRuntimeDirectoryPreserve=yes\n' > /etc/systemd/system/ssh.service.d/10-keep-rundir.conf
systemctl daemon-reload; mkdir -p /run/sshd; dpkg --configure -a; sshd -t && echo OK
```

**„Nema interneta“, a `apt` radi**
Provera gleda isto što koristi menadžer paketa: proxy (ako je podešen) ili servere iz `/etc/apt/sources.list*`, odnosno `/etc/yum.repos.d/*.repo` (i `proxy=` iz `/etc/dnf/dnf.conf`). Poruka kaže šta tačno ne radi: DNS, veza ili proxy. Za proveru:
```bash
apt-config dump | grep -i proxy
grep -rhE '^(deb|URIs)' /etc/apt/sources.list /etc/apt/sources.list.d/
cat /etc/resolv.conf
# RHEL:
grep -i proxy /etc/dnf/dnf.conf
grep -hE '^(baseurl|mirrorlist|metalink)' /etc/yum.repos.d/*.repo
```

**Vreme nije sinhronizovano**
Proveri da li su NTP serveri dostupni (UDP 123) i šta kaže `chronyc sources -v` (ili `timedatectl timesync-status`). Ako je sat jako pomeren, `chronyc makestep` ga odmah ispravi.

**Zabbix: `Depends: libssl1.1` / „nema kandidata“**
Skoro uvek znači da je dodat Zabbix repo za **drugu verziju Ubuntu-a** (npr. `zabbix-release_..._ubuntu20.04` na 24.04). Provera: `grep -r zabbix /etc/apt/sources.list.d/` – na kraju reda mora biti codename ove mašine (`noble` za 24.04, `jammy` za 22.04, `focal` za 20.04). Rešenje: korak 8 → „Instaliraj drugu verziju“ (ili nova instalacija); skripta ukloni pogrešan repo i doda pravi. **Ne instaliraj ručno `libssl1.1`** sa starijeg Ubuntu-a – nema bezbednosnih ispravki.

**sysdig (Cynet) – „Bad return status for module build“ (DKMS)**
Kernel modul se nije izgradio za aktuelni kernel. Obično nije problem: Cynet pređe na eBPF ili sam skine drajver — bitno je da `cyservice` radi (`systemctl status cyservice`). **Ne uklanjaj sysdig** (Cynet ga koristi). Ako je `dpkg` ostao sa nedovršenim paketom i blokira `apt`, pokreni `sudo dpkg --configure -a` i `sudo apt -f install`. Ako Cynet prijavi problem sa drajverom, reši sa Cynet podrškom (odgovarajući kernel ili novija verzija agenta).

**Zabbix agent ne može da se instalira**
Za novu verziju OS-a Zabbix ponekad kasni sa paketima. Proveri da li postoji paket za tvoju verziju na `repo.zabbix.com`, izaberi drugu Zabbix verziju (7.0 LTS) ili instaliraj iz repozitorijuma distribucije.

**RHEL: Zabbix server ne dobija podatke (passive checks)**
Port 10050/tcp je zatvoren na firewalld-u. U koraku 8 skripta ponudi da ga otvori, a ručno: `firewall-cmd --permanent --add-port=10050/tcp && firewall-cmd --reload`.

**Zabbix: „cannot connect to [127.0.0.1]:10051“**
U `ServerActive=` je ostala podrazumevana vrednost iz paketa. U koraku 8 izaberi „Isključi active checks“ ili upiši pravi server.

**Cynet: „nisam našao installer“**
Ako nema foldera na disku, ubaci Cynet ISO u vCenter-u (CD/DVD drive → Datastore ISO File → ✓ Connected) i izaberi „Ponovo proveri“. Za folder ili ISO bez installera skripta ispiše sadržaj. Installer mora da se zove `cy_easyinstall` (ili `cy*easyinstall.sh`) i da bude u `<folder>/<domen>/`, najviše 3 nivoa dublje.

**Cynet: CD-ROM se ne vidi**
- VM nema CD/DVD uređaj: u vCenter-u *Edit Settings → Add New Device → CD/DVD Drive* (za dodavanje uređaja VM obično mora biti ugašena).
- ISO je izabran, ali nije povezan: u vCenter-u štikliraj **Connected** (i *Connect At Power On*), pa u skripti izaberi „Ponovo proveri“.
- Ručna provera: `lsblk -o NAME,TYPE,FSTYPE,LABEL | grep rom` i `blkid /dev/sr0`.

**Novi user nema sudo pravo**
Korak 10 javlja grešku ako novi user posle preimenovanja nije u `sudo`/`wheel` grupi. Ručno: `usermod -aG sudo <user>` (RHEL: `wheel`), pa se odjavi i ponovo uloguj. Dok to nije rešeno, **ne briši privremenog admina**.

**SSH: „REMOTE HOST IDENTIFICATION HAS CHANGED“**
Očekivano posle koraka 6. Na svom računaru: `ssh-keygen -R <ip-adresa>`.

**Posle promene mreže ne mogu da se povežem**
Proveri da li je mrežni adapter u vCenter-u na novom VLAN-u. Ako ne potvrdiš, auto-rollback za 10 minuta vraća staru mrežu. Sa vCenter konzole možeš odmah: `sudo vm-provision` → „Ne radi – vrati staru mrežu ODMAH“.

**Mrežni share: „could not resolve address for <ime>“ / `mount -a` padne**
Ime servera se ne razrešava preko DNS-a. Skripta to proverava pre upisa, a ako ipak padne na `mount -a`, sama vrati stari `/etc/fstab` iz bekapa (ništa nije pokvareno). Proveri: `getent hosts <ime>` (prazno = DNS ne zna za ime), `cat /etc/resolv.conf` (pravi DNS/search?), `nc -zv <ime> 445` (SMB) ili `2049` (NFS). Rešenje: ispravi ime, podesi DNS (korak 13), ili u „Udaljeni share“ upiši **IP umesto imena** (`//10.x.x.x/share`).

**`mount -a` pada posle dodavanja diska**
Skripta je već vratila stari fstab. Proveri `lsblk -f` i `blkid`, pa pokušaj ponovo.

**Korak 14: „ne može da obriše samog sebe“**
Odjavi se, uloguj se kao novi user, pa: `sudo vm-provision --step 14`.

**„vm-provision je već pokrenut u drugoj sesiji“**
Skripta je zaključana dok radi (`/var/lib/vm-provision/.lock`). Završi drugu sesiju. Ako je druga sesija pukla (npr. prekid SSH-a), zaključavanje nestaje samo kad se taj proces završi: `ps aux | grep vm-provision`.

**Treba pogledati šta se tačno izvršilo**
U meniju „☰ Prikaži log“, ili `less +G /var/log/vm-provision.log`.

---

## 13. Podešavanja na vrhu skripte

| Promenljiva | Podrazumevano | Opis |
|-------------|---------------|------|
| `AUTO_DIR` | prazno | folder sa Cynet domenima; prazno znači da ga skripta traži sama |
| `AUTO_DIR_CANDIDATES` | `/auto /root/auto /opt/auto /srv/auto` | gde prvo traži |
| `CYNET_SCRIPT` | `cy_easyinstall` | ime installera |
| `OLD_USER_DEFAULT` | `ubuntu` | user iz templejta koji se preimenuje (ako ne postoji, skripta ponudi listu) |
| `TEMP_USER_DEFAULT` | prazno | privremeni admin; prazno znači user koji je prvi pokrenuo skriptu (samo za mašinu iz templejta) |
| `ZBX_CONF` | `/etc/zabbix/zabbix_agent2.conf` | Zabbix konfiguracija |
| `ZBX_VERSION_DEFAULT` | `7.4` | Zabbix verzija koja je podrazumevano označena pri instalaciji agenta (8.0, 7.4, 7.2, 7.0, 6.4, 6.0, 5.0) |
| `ZBX_VERSIONS` | `8.0 … 5.0` | lista verzija koje se nude |
| `SERVICES` | `ssh vmtoolsd zabbix-agent2 cyservice` | servisi koji se proveravaju (`ssh` → `sshd` na RHEL-u, automatski) |
| `NETPLAN_ROLLBACK_SEC_DEFAULT` | `600` | posle koliko sekundi se vraća stara mreža |
| `CYNET_HOSTS` | `cdn.cynet.com sav.cynet.com` | Cynet adrese koje se proveravaju (uz adrese iz `CynetEPSArguments.txt`) |

`AUTO_DIR` i `OLD_USER_DEFAULT` mogu da se zadaju i pri pokretanju, npr. `sudo AUTO_DIR=/data/cynet vm-provision`. Mount point za Cynet ISO menja se sa `VMPROV_CDROM_MNT`.

Boje: samo zelena (glavna), crvena (greške i upozorenja) i crna, osnovne ANSI boje koje rade i na vCenter konzoli.

---

## 14. Testovi

Skripta ima automatske testove koji je prolaze **bez prave mašine**, za svih 15 podržanih verzija (profil „iz templejta“) i za 5 verzija u profilu „od nule“ (Cynet sa CD-ROM-a, nov user):
Ubuntu 20.04/22.04/24.04/26.04, RHEL 8.10/9.6/10.0, Rocky 8/9/10, AlmaLinux 8/9/10 i CentOS Stream 9/10.

```bash
bash tests/run-tests.sh               # sve verzije (nekoliko minuta)
bash tests/run-tests.sh rocky-9.6     # samo jedna
KEEP=1 bash tests/run-tests.sh ubuntu-24.04   # sačuvaj izlaz svakog koraka za pregled
```

Kako rade:
- `tests/os-release/` sadrži `/etc/os-release` za svaku verziju
- `tests/mock/` simulira sistemske komande (`gum`, `nmcli`, `dnf`, `rpm`, `apt-get`, `systemctl`, `timedatectl`, `firewall-cmd`...), a odgovori na pitanja su upisani unapred
- profil „od nule“ simulira mašinu bez open-vm-tools, zabbix-agent2, Cynet-a i usera iz templejta, sa Cynet ISO-om u CD-ROM-u (proverava se: instalacija osnovnih paketa, Cynet sa CD-a preko kopije na disku, nov user sa `sudo`/`wheel` pravom, preskakanje privremenog admina)
- svaki korak se izvršava u **dry-run** režimu: ništa se ne menja, a proverava se da je izabrana prava komanda za tu distribuciju (npr. `dnf` umesto `apt`, `nmcli` umesto netplan-a, `sshd` umesto `ssh`, `wheel` umesto `sudo`, tačan Zabbix URL) i da nijedan korak ne pukne niti zaglavi

Testovi **ne zamenjuju** probu na pravom klonu: ne proveravaju stvarno ponašanje vCenter-a, diskova, mreže, Cynet-a i servisa.

---

## 15. Poznata ograničenja i preporuke

- **Cynet na klonovima.** Cynet se instalira na svakom klonu, iz domen foldera templejta (`/root/auto/<domen>`) ili sa ISO-a (npr. kad treba novija verzija), pa svaki klon dobija svoj identitet. Cynet agent ne treba instalirati u sam templejt pre kloniranja.
- **Cynet adrese.** `cdn.cynet.com` i `sav.cynet.com` (`CYNET_HOSTS`) nisu zvanično objavljen spisak i mogu se promeniti. Zato skripta proverava i adrese iz `CynetEPSArguments.txt`, a dijagnostika (poglavlje 16) pokazuje **sa kim agent stvarno razgovara**. Ako se adrese promene, dopuni `CYNET_HOSTS` na vrhu skripte.
- **sysdig i noviji kerneli.** Cynet koristi sysdig. Na novijem (HWE) kernelu kernel modul ume da se ne izgradi, ali Cynet tada koristi eBPF ili skine drugi drajver, pa `cyservice` i dalje radi. Skripta se oko toga ne petlja. Ako Cynet prijavi problem sa drajverom, reši sa njihovom podrškom (odgovarajući kernel ili novija verzija agenta).
- **Zabbix verzija.** Agent mora biti iste ili starije verzije od Zabbix servera/proxy-ja. Stare verzije (5.0, 6.x) često nemaju pakete za najnovije OS-ove (Ubuntu 26.04, RHEL 10); skripta to proveri pre instalacije.
- **`gum` iz Charm repozitorijuma.** Za meni se instalira `gum` iz spoljnog (Charm) repozitorijuma, koji ostaje dodat u sistem (`/etc/apt/sources.list.d/charm.list` ili `/etc/yum.repos.d/charm.repo`). Ako to nije poželjno, posle pripreme se repo može ukloniti, a `gum` ostaje instaliran.
- **Testovi su simulacija.** Automatski testovi proveravaju logiku za 15 verzija OS-a, ali ne i stvarno ponašanje vCenter-a, diskova, mreže, Cynet-a i servisa. Novu verziju skripte prvo probaj sa `--dry-run`, pa na probnom klonu.
- **Na templejtu se ne pokreću koraci** (status bi se preneo na klonove). Za pripremu templejta pred kloniranje postoji posebna opcija „Zatvori templejt“ (poglavlje 17).

---

## 16. Dijagnostika agenata (Cynet + Zabbix)

Meni „✚ Dijagnostika agenata“ ili `sudo vm-provision --diag`. Ništa ne menja, samo proverava i pokazuje. Ne oslanja se na unapred upisane adrese, nego gleda šta agent stvarno radi.

**Cynet**
| Provera | Kako |
|---------|------|
| servis | `systemctl` status, autostart, PID, broj restartova |
| greške | `journalctl -u cyservice -b -p warning` (od poslednjeg boot-a) |
| **sa kim agent stvarno razgovara** | `ss -tnp` za proces `cyservice` i njegove procese → IP:port (i ime, ako postoji reverse DNS) |
| adrese iz konfiguracije | imena servera iz konfiguracionih fajlova u folderu Cynet programa (iz `ExecStart` servisa) + `CYNET_HOSTS` |
| DNS i 443 | `dig` (ili `getent`) + veza na 443 (preko proxy-ja ako je podešen) |

Ako nema uspostavljenih konekcija, a DNS i 443 rade, proveri status mašine u **Cynet konzoli (Endpoints)**.

**Zabbix agent2**
| Provera | Kako |
|---------|------|
| servis | `systemctl` status, verzija |
| lokalni test | `zabbix_agent2 -t agent.ping`, `agent.hostname`, `agent.version` |
| konfiguracija | `Server=`, `ServerActive=`, `Hostname=` |
| passive | sluša li na 10050, propušta li firewall 10050/tcp, aktivne konekcije sa servera |
| active | DNS i veza ka `ServerActive` na 10051 |
| greške | journal i `/var/log/zabbix/zabbix_agent2.log` |
| sa servera | ispiše komandu za Zabbix server/proxy: `zabbix_get -s <IP> -k agent.ping` (očekivano `1`) |

**Ručno, iste provere:**
```bash
# Cynet
systemctl status cyservice
journalctl -u cyservice -b -p warning --no-pager | tail -20
ss -tnp | grep -i cy                       # sa kim razgovara (IP:port)
dig +short cdn.cynet.com                   # ili: getent hosts cdn.cynet.com
curl -sS -o /dev/null -w '%{http_code}\n' https://cdn.cynet.com   # bilo koji HTTP kod = server dostupan

# Zabbix agent2
systemctl status zabbix-agent2
zabbix_agent2 -t agent.ping
ss -tlnp | grep 10050                      # passive: sluša li
grep -E '^(Server|ServerActive|Hostname)=' /etc/zabbix/zabbix_agent2.conf
tail -50 /var/log/zabbix/zabbix_agent2.log | grep -iE 'error|cannot|failed'
nc -zv <zabbix-server> 10051               # active: ka serveru
# na Zabbix serveru/proxy-ju:
zabbix_get -s <IP-mašine> -k agent.ping    # očekivano: 1
```

---

## 17. Zatvaranje templejta (seal)

Meni „◆ Zatvori templejt“ ili `sudo vm-provision --seal`. **Samo na templejt mašini**, pre gašenja i *Convert to Template*. Traži da upišeš `TEMPLEJT` za potvrdu.

Ponudi listu, sve označeno; Space označava ili odznačava:
| Stavka | Šta radi |
|--------|----------|
| Ažuriraj vm-provision | `git pull`, da klonovi dobiju najnoviju skriptu |
| Keš paketa | `apt autoremove` + `apt clean` / `dnf autoremove` + `dnf clean all` |
| Logovi | `journalctl --vacuum-time=1s`, brisanje rotiranih logova, pražnjenje `/var/log/*` (wtmp, btmp, lastlog...) |
| Bash istorija | prazni `.bash_history` za root i sve usere |
| /tmp i /var/tmp | brisanje sadržaja |
| machine-id | prazan `/etc/machine-id` – svaki klon dobija novi pri prvom boot-u |
| random-seed | brisanje |
| SSH host ključevi | brisanje + servis `vmprov-ssh-keygen` koji pri prvom boot-u klona napravi nove **pre** sshd-a (inače se klonu ne bi moglo pristupiti preko SSH-a) |
| Status vm-provision-a | brisanje statusa, loga, bekapova i izveštaja |
| cloud-init clean | (ako postoji) cloud-init kreće iz početka na klonu – nije označeno podrazumevano |

Na kraju ponudi gašenje (poweroff). Posle toga u vCenter-u: *Convert to Template* (ili *Clone to Template*). Za trenutnu sesiju istorija se ne čuva.

Napomena: kad se ključevi i machine-id obrišu u templejtu, korak 6 na klonu i dalje radi, ali se tad samo proveri da su ključevi novi.

---

## 18. Uklanjanje vm-provision sa mašine

Meni „✖ Ukloni vm-provision sa ove mašine“ ili `sudo vm-provision --remove`. Za **kraj**, kad je mašina potpuno sređena. Briše skriptu i njene tragove, a **ne dira podešavanja sistema**. Traži da upišeš `UKLONI`, pa poslednju potvrdu, i na kraju radi **reboot**.

**Briše se (po izboru, sve označeno):**
| Stavka | Šta |
|--------|-----|
| Skripta i link | git repo (`/opt/vm-provision`) i link (`/usr/local/sbin/vm-provision`) |
| Status · log · bekapovi · izveštaji | `/var/lib/vm-provision`, `/var/log/vm-provision.log`, `/root/vm-provision-backup`, `/root/vm-provision-report-*.txt`, `/etc/fstab.bak-*`, podsetnik u `/etc/profile.d` |
| Kopija Cynet installera sa CD-a | `/root/cynet-install`, mount point `/mnt/vmprov-cdrom` |
| Servis vmprov-ssh-keygen | ako je ostao od „Zatvori templejt“ |
| gum i Charm repozitorijum | `gum` paket + `charm.list` / `charm.repo` |
| Bash istorija | prazni `.bash_history` za root i sve usere |
| Sistemski logovi (opc.) | uklanja redove sa „vm-provision“ iz tekst logova + journal vacuum |

**Ne dira se** (rezultat pripreme): hostname, useri, mreža, diskovi i fstab, Zabbix, Cynet, NTP, SSH, i cloud-init zaštite (`preserve_hostname`, `disable-network-config`).

**Fajlovi koji ostaju, ali se preimenuju** (da u imenu/sadržaju nema „vm-provision“): cloud-init hostname (`99-preserve-hostname.cfg`), NTP (`50-ntp.conf`, komentari u chrony konfiguraciji). Ovi fajlovi se **ne brišu** jer bi bez njih posle reboot-a stari hostname ili mreža mogli da se vrate.

**Istorija:** opcija prazni `.bash_history` fajlove i čisti istoriju trenutne (root) sesije, što je isto kao `history -c && history -w && unset HISTFILE`. Ako su u istom trenutku otvorene i druge sesije, one svoju istoriju upisuju kad se zatvore — izađi iz njih bez čuvanja (`unset HISTFILE` pa `exit`, ili ih zatvori pre uklanjanja). Skripta na to upozori ako vidi druge ulogovane usere.

Posle reboot-a na mašini ne ostaje trag vm-provision-a, a sva podešavanja rade kao pre.

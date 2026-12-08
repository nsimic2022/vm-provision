# Izmene (CHANGELOG)

Najnovije prvo. Verzija skripte koja radi na mašini vidi se u zaglavlju menija (git commit i datum).

## 2026-12-08 (3)
- **Zabbix verzija bez kucanja:** major verzija (8.0 LTS … 5.0) iz liste, pa se posle dodavanja repoa **tačna verzija bira iz ponuđenih** (ili „Najnovija“); ručni unos ostaje samo kao opcija – nema više ponavljanja greške oko decimala
- **Zabbix dodatni pluginovi:** pri instalaciji agenta ponuđen izbor zasebnih plugin paketa (`zabbix-agent2-plugin-mongodb`, `-postgresql`, `-mssql`...)

## 2026-12-08 (2)
- **Mrežni share (E):** pre upisa u fstab skripta proveri da se server razrešava (DNS) i da je port otvoren (445/2049) i jasno kaže ako ne može, umesto da tek `mount -a` padne. (Ako ipak padne, kao i do sada vraća fstab iz bekapa.)

## 2026-12-08
- **Dugački ispisi u pregledaču:** pregled sistema, pregled diskova („0“ i „P“) i dijagnostika otvaraju se u pageru – pomeranje strelicama/PgUp/PgDn, izlaz `q` (kratak ispis ostaje normalan)
- **Pregled stanja (P):** dodat prikaz mrežnih share-ova – montirani SMB/NFS na ovoj mašini i šta ova mašina deli (Samba/NFS server)
- **Diskovi, opcija E (zakači tuđi share):** dodat izbor pristupa – čitanje+pisanje (rw) ili samo čitanje (ro); za SMB i NFS se upisuje u fstab (CIFS i restriktivni file/dir mode kod ro)
- Jasniji natpisi: **E = ZAKAČI tuđi share** (udaljena adresa) vs **F = DELI lokalni folder** (ova mašina = server); dopunjeno uputstvo

## 2026-12-07 (4)
- **Cynet pojednostavljen:** izbačena provera/popravka kernela i sysdig DKMS modula iz toka (pravila lažne alarme, npr. `landscape-common` prepoznat kao sysdig). Sada: nema Cynet → instaliraj; ima → proveri da `cyservice` radi (active) i da je u autostartu (enabled), i ponudi pokretanje. Cynet sam rešava drajver (kernel modul ili eBPF).

## 2026-12-07 (3)
- **Uklanjanje vm-provision-a** (meni ✖ ili `--remove`): briše skriptu, link, status, log, bekapove, izveštaje, Cynet kopiju, gum + Charm repo i bash istoriju; preimenuje fajlove koji ostaju (cloud-init, NTP); ne dira podešavanja; čisti istoriju i radi reboot
- Izveštaj, Cynet kopija i bekapovi dobili promenljive putanje (`VMPROV_REPORT_DIR`, `VMPROV_CYNET_COPY_DIR`) – testovi više ne pišu u `/root`

## 2026-12-07 (2)
- **Dijagnostika agenata** (meni ✚ ili `--diag`): Cynet i Zabbix – servis, greške u journal-u/logu, **sa kim agent stvarno razgovara** (`ss`), adrese iz Cynet konfiguracije, DNS (`dig`/`getent`), 443 / 10050 / 10051, lokalni `zabbix_agent2 -t`, komanda za `zabbix_get` sa servera
- **Cynet**: provera dostupnosti servera (`CYNET_HOSTS` + adrese iz `CynetEPSArguments.txt`) pre instalacije i u završnoj proveri
- **Kernel i sysdig**: GA/HWE kernel, headers, DKMS status, modul učitan; rešenja: headers, ponovna izgradnja, prelazak na GA kernel (Ubuntu 22.04/24.04)
- **Zatvaranje templejta** (meni ◆ ili `--seal`): istorija, logovi, machine-id, random-seed, SSH ključevi (+ servis za nove pri boot-u), keš, status skripte, cloud-init clean, poweroff
- **Ažuriranje skripte** iz menija (⇣ ili `--update`): prikaz novih izmena, `git pull`, rešavanje promenjene istorije, pokretanje nove verzije
- Ispravka: višestruki izbor (gum) nije označavao stavke sa zarezom u nazivu (osnovni paketi)
- Testovi: 1000+ provera; simulacija gum-a sada radi kao pravi gum (tačno poklapanje kod --selected)

## 2026-12-07
- **Zabbix**: izbor verzije agenta (8.0 LTS, 7.4, 7.2, 7.0 LTS, 6.4, 6.0 LTS, 5.0 LTS ili unos) i tačne verzije (npr. `6.0.48`); provera da paket postoji za taj OS pre instalacije
- **Zabbix**: kada je agent već instaliran – zadrži / instaliraj drugu verziju (pamti `Server=`, `ServerActive=`, `Hostname=`) / deinstaliraj (po izboru i repo)
- **Zabbix**: prepoznaje repo za pogrešnu verziju OS-a (npr. Ubuntu 20.04 „focal“ na 24.04 „noble“ → greška `libssl1.1`) i nudi zamenu
- **Update**: sysdig (Cynet) koji ne može da izgradi DKMS modul se prepoznaje i objašnjava; ako korisnik odustane, update staje
- **Identitet klona**: novo iSCSI initiator ime (ako postoji open-iscsi) i novo `random-seed`
- **User**: pri preimenovanju se ažuriraju i `/etc/subuid`, `/etc/subgid`, crontab i mail spool; na RHEL-u `restorecon` na home folderu
- **Zaključavanje**: skripta ne može da se pokrene dvaput u isto vreme
- **Verzija skripte** u zaglavlju menija, logu i izveštaju
- Dokumentacija: `BRZI-START.md`, `CHANGELOG.md`, dopunjeno uputstvo

## 2026-12-06
- **Hostname**: FQDN u `/etc/hosts`, zamena starog imena u svim redovima `/etc/hosts` (bez komentara), `--pretty`, provera da se novo ime razrešava i gde je ostalo staro ime

## 2026-12-03
- **Sistem od nule**: profil „iz templejta / čist sistem“, korak „Osnovni paketi“, Cynet sa CD-ROM-a / ISO-a, nov user sa admin pravom, preimenovani user dobija `sudo`/`wheel`
- **Multi-OS**: Ubuntu 20.04–26.04 i RHEL/Rocky/AlmaLinux/CentOS Stream 8–10 (apt/dnf, netplan/NetworkManager, ssh/sshd, sudo/wheel, ufw/firewalld, SELinux)
- **NTP** korak (zona, NTP serveri, sinhronizacija)
- **Zabbix**: instalacija agenta iz zvaničnog repoa ako ga nema; firewall 10050
- Testovi: 15 verzija OS-a + 5 „od nule“, simulirane komande, dry-run
- Uklonjena interna imena iz koda i istorije; domeni se čitaju iz foldera
- Uputstvo (`UPUTSTVO.md`) i stavka „? Uputstvo“ u meniju
- Posle svakog koraka: nastavi / ponovi / meni / izlaz; vizuelno odvajanje celina
- Provera interneta prati apt/dnf proxy i izvore paketa
- Cynet: installer `cy_easyinstall` (bez .sh), deinstalacija, `cy_uninstall.sh` se nikad ne bira kao installer
- Zabbix: isključivanje active checks, izbor `Hostname=`

## 2026-12-02
- Prva verzija: TUI meni (gum), hostname, SSH ključevi, diskovi (growpart/LVM/fstab preko UUID-a), Zabbix `Server=`, Cynet, preimenovanje usera, netplan sa auto-rollback-om, brisanje privremenog admina, završni izveštaj

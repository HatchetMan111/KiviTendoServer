# 🧾 KiviTendoServer – Kivitendo-Installer für Proxmox VE

Ein-Klick-Installer für [Kivitendo](https://github.com/kivitendo/kivitendo-erp) auf Proxmox VE –
im Stil der Proxmox VE Community Scripts (eigenständig, **kein** offizielles Community-Script vorhanden).

Kivitendo ist ein deutsches Open-Source-Web-ERP (GPL-2.0-or-later) mit Rechnungsstellung,
Eingangsrechnungen, Buchungsvorbereitung, DATEV-Export, UStVA-Werten, ZUGFeRD/XRechnung,
DMS, Bankimport und Auswertungen (BWA, Kontenblatt, Saldenliste, OP-Liste, GuV/Bilanz).
Dieser Installer bringt die Anwendung in einen unprivilegierten LXC-Container –
vollständig lokal im eigenen LAN, ohne Cloud-Zwang.

## Was kann Kivitendo?

Kivitendo ist ein vollständiges **Warenwirtschafts- und Finanzbuchhaltungs-ERP** für kleine und
mittlere Unternehmen mit Fokus auf den deutschen Markt (SKR03/SKR04, DATEV, UStVA, GoBD).
Alles läuft lokal im eigenen Container – typische Aufgaben:

| Bereich | Funktionen |
|---|---|
| **Stammdaten & CRM** | Kunden, Lieferanten, Kontakte mit Adressen, Ansprechpartnern, Bankdaten, Konditionen und CRM-Notizen; Artikel, Dienstleistungen, Baugruppen/Stücklisten, Sortimente; Projekte; Preisregeln/Staffelpreise und Preisaktualisierung; Anforderungsspezifikationen |
| **Verkauf (AR)** | Angebote, Aufträge, Auftragsbestätigungen, Lieferscheine, Rechnungen, Gutschriften, Reklamationen; periodische Rechnungen, Sammel-Rechnungslauf und -druck, Mahnwesen, Briefe; Auftragseingang, Lieferplanung und Verkaufsauswertungen |
| **Einkauf (AP)** | Anfragen (RFQ), Bestellungen, Bestellbestätigungen, Lieferscheine/Wareneingang, Lieferantenrechnungen, Reklamationen; Disposition (knapper Bestand, Bestellkorb); E-Rechnungs-Import |
| **Lager & Fertigung** | Bestände, Ein-/Aus-/Umlagerungen, Produktion von Baugruppen aus Stücklisten, Inventur, Bestandszählung mit Abgleich, Lagerjournal sowie Bestands- und Verbrauchsreports |
| **Buchhaltung & Finanzen** | Kontenrahmen SKR03/SKR04, Kontenplan, Buchungsvorbereitung und Buchungsgruppen, Steuerzonen; Kasse und Bank, Zahlungen, Bankimport (CSV, MT940, CAMT.053), Bankabgleich; SEPA-Lastschriften und -Überweisungen; DATEV-Export-Assistent und DATEV-Pay-Postings-Import; GoBD-Export, Jahresabschluss |
| **Auswertungen & Controlling** | Saldenliste, BWA, GuV/Erfolgsrechnung, Bilanz, UStVA, Finanzübersicht, Liquiditätsvorschau, Debitoren-/Kreditoren-OP (AR/AP Aging), Journal, Finanzcontrolling, Lieferplan, Lieferwert, Verkaufsreport, Projekt- und Auftragspositionsauswertung |
| **E-Rechnungen** | ZUGFeRD/Factur-X und XRechnung: Erstellung/Validierung von Rechnungs-PDFs mit eingebettetem XML sowie Import von E-Rechnungen (z. B. Lieferantenrechnungen); in der Mandantenkonfiguration aktivierbar |
| **Dokumente & Organisation** | Dokumentenmanagement (Anhänge/Dokumente an Datensätzen, Archiv `kivi_documents`), LaTeX-/PDF-Vorlagen, Serienbriefe, E-Mail-Journal, Wiedervorlagen/TODOs, Zeiterfassung, Hintergrundjobs über den `kivitendo-task-server` |
| **Schnittstellen** | DATEV, ZUGFeRD/Factur-X/XRechnung, GoBD, CSV-Importe, Bankformate CSV/MT940/CAMT.053, SEPA-XML; Webshop-Anbindung an Shopware, Shopware 6 und WooCommerce (Bestellungen und Artikel) |
| **Mandanten & Benutzer** | Mehrere Mandanten über den Admin-Bereich/Datenbank-Datasets, Benutzer, Gruppen und feingranulare Rechte, Druckerverwaltung, Mandantenkonfiguration |

**Was Kivitendo nicht ist:** kein Lohn-/Gehaltsabrechnungsprogramm, kein eigener Webshop (nur
Anbindung an bestehende Shops) und keine Bank-Direktschnittstelle (Bankdaten kommen per Import
und SEPA-Dateien). Die Web-UI läuft standardmäßig per HTTP im LAN – für Zugriff von außen einen
Reverse-Proxy mit HTTPS davorschalten oder ein VPN nutzen.

## Der Einzeiler

Auf dem Proxmox-Host als root:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KiviTendoServer/main/install/kivitendo.sh)"
```

Optionen hängen direkt hinter dem schließenden Anführungszeichen:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KiviTendoServer/main/install/kivitendo.sh)" -- --id 215 --port 8080 --admin-password MeinPasswort1
```

## Was das Script tut

1. Prüft Host/Architektur, wählt Storage automatisch (Thin-Pools `lvmthin` → `zfspool` → `btrfs` vor `dir`/`lvm`, nie blind die Host-Root-Platte) und lädt ein passendes Debian-12/13-Template (`debian-13-standard`, arch-gefiltert amd64/arm64).
2. Legt einen **unprivilegierten LXC** an (`nesting=1,keyctl=1`, `onboot=1`, nächste freie CT-ID via `pvesh get /cluster/nextid`).
3. Installiert im Container: Apache 2 + FastCGI (`mod_fcgid`), PostgreSQL, alle Kivitendo-Perl-Module und TeX Live (für LaTeX-PDF-Vorlagen).
4. Pinnt Kivitendo auf **`release-4.1.0`** (änderbar mit `--app-version`), legt `kivitendo.conf` mit automatisch generierten Passwörtern an.
5. Richtet PostgreSQL automatisch ein:
   - Rolle `kivitendo` (LOGIN, CREATEDB), Datenbanken `kivitendo_auth` und `kivitendo`, Extension `pg_trgm`
   - Auth-Schema (`auth.*`) + alle Auth-Upgrades
   - Mandanten-Basisschema (`lx-office.sql`) + Kontenrahmen **SKR03** (oder `--chart SKR04`) + alle 726 Datenbank-Upgrades
   - Mandant, Admin-Benutzer (PBKDF2-Passwort), Gruppe „Vollzugriff“ mit allen Rechten, Benutzerprofil, Mitarbeiter-Datensatz, Task-Server-Zuordnung
6. Startet `apache2` (Port 8080 → Alias `/kivitendo-erp`) und den `kivitendo-task-server` (systemd-Unit, läuft als `www-data`).
7. Verifiziert: alle drei Services aktiv, Login-Seite & Admin-Seite per HTTP 200 mit erwartetem Marker, **echter Login-Test** per POST (`admin` + Passwort → HTTP 302) sowie Erreichbarkeit vom Proxmox-Host.

## Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| Einzelplatz/Kleinbetrieb (Default) | 2 | 4096 MB | 16 GB |
| Mehrere Benutzer / viele Belege | 4 | 6144–8192 MB | 24–32 GB |

Default: **2 vCPU, 4 GB RAM, 1 GB Swap, 16 GB Disk**. TeX Live belegt ~2 GB, PostgreSQL + Perl-Module + Dokumente den Rest.
RAM- und Disk-Bedarf lassen sich mit `--memory`, `--disk`, `--cores`, `--swap` anpassen.

## Optionen

```
--id ID              Container-ID (Default: nächste freie via pvesh)
--hostname NAME      Container-Hostname (Default: kivitendo)
--storage NAME       Storage für rootfs (Default: automatisch – Thin-Pool vor dir)
--rootfs GB, --disk GB  Disk-Größe (Default: 16)
--cores N            vCPUs (Default: 2)
--memory MB          RAM (Default: 4096)
--swap MB            Swap (Default: 1024)
--bridge BR          Netzwerk-Bridge (Default: vmbr0)
--ip CIDR            Statt DHCP, z. B. 192.168.178.50/24
--gateway GW         Gateway für statische IP
--password PW        Root-Passwort des Containers (Default: generiert)
--sshkey PFAD|URL    Public-Key-Datei oder URL für SSH-Key-Login als root
--port PORT          Web-UI-Port im Container (Default: 8080)
--app-version REF    Kivitendo-Tag/Branch/Commit (Default: release-4.1.0)
--chart SKR03|SKR04  Kontenrahmen (Default: SKR03)
--admin-user NAME    App-Benutzer + Admin-Bereich (Default: admin)
--admin-password PW  Passwort für Admin-Bereich/App-Login
                     (Default: generiert; bei --update setzt eine Angabe das Passwort neu)
--client-name NAME   Mandantenname (Default: Kivitendo; bei --update änderbar)
--force              Vorhandenen Container gleichen Namens ersetzen (löscht ALLE Daten!)
--yes / -y / --non-interactive  Rückfragen überspringen
--update             Code-Update + automatische DB-Upgrades (Daten bleiben erhalten)
--uninstall          Container stoppen und löschen (fragt nach, außer --yes)
--status             Status, URL, Version, Zugangsdaten
--backup [DATEI]     Backup ziehen (pg_dump + Konfiguration + Dokumente)
--logs [N]           Letzte N Log-Zeilen (Default: 80)
--debug              Vollständiges bash -x-Trace
--help               Hilfe
```

Env-Variablen für Automatisierung (mit `--non-interactive`): `KIVI_CT_ID`, `KIVI_PORT`, `KIVI_ADMIN_PASSWORD`.

## Nach der Installation

Das Script gibt am Ende URL und Zugangsdaten aus:

- **App-UI:** `http://<CT-IP>:8080/kivitendo-erp/`
- **Admin-Bereich:** `http://<CT-IP>:8080/kivitendo-erp/admin.pl`
- **App-Login:** Benutzer `admin` / generiertes Passwort (bzw. `--admin-user` / `--admin-password`)
- **Admin-Passwort:** dasselbe initiale Passwort (getrennt änderbar; steht in `config/kivitendo.conf` auf dem Container bzw. in `/etc/kivitendo/install.env`, nur root-lesbar)

Erste Schritte:

1. URL öffnen und anmelden.
2. Im Mandanten Firmendaten (Anschrift, Steuernummer, USt-IdNr., Bankverbindung, Kontenrahmen-Einstellungen) pflegen.
3. Passwort ändern (Admin-Bereich → Benutzer bearbeiten; das Admin-Passwort in `config/kivitendo.conf`).
4. Rechnungen/Belege erfassen; PDF-Ausgabe nutzt die installierte TeX-Live-Umgebung.

## Update

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KiviTendoServer/main/install/kivitendo.sh)" -- --update
```

- aktualisiert den Code auf `release-4.1.0` (oder `--app-version REF`)
- wendet ausstehende Auth- und Datenbank-Upgrades automatisch an (inkl. Superuser-Extension `pg_trgm`)
- lässt `kivitendo.conf`, PostgreSQL-Datenbanken, Belege (`kivi_documents`) und Benutzerdaten unangetastet
- startet Apache und Task-Server neu und verifiziert die Installation erneut

Mit `--update --app-version <tag|branch|commit>` lässt sich eine andere Version ausrollen.
`--admin-password NeuesPasswort` setzt bei `--update` das Admin-/App-Passwort neu; `--client-name` benennt den Mandanten um; `--port` ändert den Web-Port.

## Backup & Rücksicherung

```bash
# Backup auf den Host ziehen (Standard: /root/kivitendo-backup-<stamp>.tar.gz)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KiviTendoServer/main/install/kivitendo.sh)" -- --backup
```

Enthält `kivitendo_auth.dump` und `kivitendo.dump` (`pg_dump -Fc`), `config/kivitendo.conf`,
`kivi_documents/`, `users/` und `webdav/`.

Rücksicherung (Kurzform, im Container als root):

```bash
pct push <CTID> /root/kivitendo-backup-....tar.gz /root/backup.tar.gz
pct exec <CTID> -- bash -c '
  TMP=$(mktemp -d); tar -xzf /root/backup.tar.gz -C "$TMP"
  runuser -u postgres -- dropdb --if-exists kivitendo_auth
  runuser -u postgres -- dropdb --if-exists kivitendo
  runuser -u postgres -- createdb -O kivitendo -E UTF8 -T template0 kivitendo_auth
  runuser -u postgres -- createdb -O kivitendo -E UTF8 -T template0 kivitendo
  runuser -u postgres -- pg_restore -d kivitendo_auth --no-owner "$TMP/kivitendo_auth.dump"
  runuser -u postgres -- pg_restore -d kivitendo --no-owner "$TMP/kivitendo.dump"
  cp "$TMP/config/kivitendo.conf" /var/www/kivitendo-erp/config/kivitendo.conf
  cp -a "$TMP/kivi_documents/." /var/www/kivitendo-erp/kivi_documents/
  cp -a "$TMP/users/." /var/www/kivitendo-erp/users/
  cp -a "$TMP/webdav/." /var/www/kivitendo-erp/webdav/
  chown -R www-data:www-data /var/www/kivitendo-erp/{users,spool,templates,webdav,kivi_documents} /var/www/kivitendo-erp/config/kivitendo.conf
  systemctl restart apache2 kivitendo-task-server
'
```

Zusätzlich empfiehlt sich ein regelmäßiger Proxmox-Snapshot/Backup des Containers.

## Logs, Status, Deinstallieren

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KiviTendoServer/main/install/kivitendo.sh)" -- --status
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KiviTendoServer/main/install/kivitendo.sh)" -- --logs 100
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KiviTendoServer/main/install/kivitendo.sh)" -- --uninstall
```

`--uninstall` stoppt und löscht den Container inklusive aller Buchhaltungsdaten (fragt nach; `--yes` überspringt die Rückfrage). Vorher `--backup` ziehen.

## Architektur im Container

| Pfad / Dienst | Zweck |
|---|---|
| `/var/www/kivitendo-erp` | Kivitendo-Code (Git-Checkout auf `release-4.1.0`) |
| `/var/www/kivitendo-erp/config/kivitendo.conf` | Konfiguration (`www-data`, 0640) – Admin-Passwort, DB-Zugang |
| `/var/www/kivitendo-erp/kivi_documents` | Dokumentenarchiv (DMS) |
| `/var/www/kivitendo-erp/users`, `spool`, `templates`, `webdav` | Laufzeitdaten (gehören `www-data`) |
| `/etc/kivitendo/install.env` | Installer-Zustand (Port, Version, Passwörter; root-only 0600) |
| Apache 2 (`apache2.service`, Port 8080) | `Alias /kivitendo-erp → public`, `AliasMatch *.pl → fcgi/dispatcher.fcgi` |
| `kivitendo-task-server.service` | Hintergrundjobs (`scripts/task_server.pl`, User `www-data`) |
| PostgreSQL | DBs `kivitendo_auth` (Auth/Mandanten/Benutzer) und `kivitendo` (Buchhaltungsdaten) |

## Stolpersteine & Hinweise

- **Kein TLS ab Werk:** Die UI läuft per HTTP im LAN (Port 8080). Für Zugriff von außen einen Reverse-Proxy mit HTTPS davorschalten oder VPN nutzen.
- **Admin-Passwort:** Kivitendo speichert das Admin-Passwort (für `admin.pl`) im Klartext in `config/kivitendo.conf` (Upstream-Design). Das App-Login-Passwort liegt gehasht (PBKDF2) in der Auth-DB.
- **Kontenrahmen:** SKR03 (Default) oder SKR04 werden beim ersten Anlegen importiert; ein Wechsel später ist aufwendig. Bei Bedarf direkt bei der Installation `--chart SKR04` setzen.
- **TeX Live:** Wird für PDF-Vorlagen mitinstalliert und belegt ~2 GB. Bei sehr kleinem Storage `--disk` entsprechend erhöhen.
- **DNS/apt:** Der Installer prüft DNS im Container dreimal und setzt bei Bedarf Fallback-Nameserver plus DHCP-Hook. Schlägt `apt-get` fehl, zeigt die Fehlerkette das Setup-Log und `journalctl`.
- **Ressourcen:** PostgreSQL + Apache/FastCGI + LaTeX-PDF-Erzeugung brauchen RAM; unter 2 GB wird es eng, Default sind 4 GB.
- **Updates:** `--update` ist idempotent und wendet DB-Upgrades automatisch an. Vor größeren Versionen vorher `--backup` ziehen.
- **Kein offizielles Community-Script:** `community-scripts/ProxmoxVE` enthält kein Kivitendo-Script; dieser Installer ist eigenständig.

## Tests

```bash
bash harness/run.sh
```

Der Mock-Harness testet `install/kivitendo.sh` End-to-End gegen eine gemockte Proxmox-Umgebung
(201 Assertions): Syntax/Shellcheck, eingebettete Deploy-Dateien (exakter Abgleich mit `deploy/`),
Perl-Syntaxcheck des Bootstraps, Install-Flow (Default + alle Optionen), Template-/Arch-Filter,
Storage-Ranking, bestehende Container/`--force`, belegte ID, Update inkl. Passwort-Reset und
Persistenz, Status, Uninstall, Backup, Logs, Service-/HTTP-/DNS-Fehlerpfade sowie `$0`-Fallback.

Der Perl-Bootstrap (`deploy/kivitendo-setup.pl`) wurde zusätzlich real gegen eine lokale
PostgreSQL-Instanz ausgeführt (frisches Schema, 82 Auth-Upgrades, 726 DB-Upgrades, Passwort-Hash-
und `SL::Auth`-Login-Prüfung, idempotenter Re-Run, SKR04-Lauf).

Live getestet auf einem Proxmox-VE-9.1.1-Host: frischer Einzeiler-Lauf (unprivilegierter
Debian-13-LXC, automatische Storage-Wahl, PostgreSQL-Bootstrap mit SKR03, alle drei Services
aktiv, Login-/Admin-Seite HTTP 200, Browser-Login mit Session, `scripts/installation_check.pl -r -l`
„All OK“ inkl. LaTeX), außerdem `--update` (idempotent, Daten erhalten), `--status`, `--logs`,
`--backup` (pg_dump + Konfiguration + Dokumente) und `pct reboot` mit erneuter Login-Prüfung.

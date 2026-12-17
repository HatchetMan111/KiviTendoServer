#!/usr/bin/env bash
# =============================================================================
#  🧪 KiviTendoServer – Mock-Harness
#  Testet install/kivitendo.sh end-to-end gegen eine gemockte Proxmox-Umgebung:
#   - `unshare -rm` mappt den Harness-User auf root (EUID-Prüfung des Scripts)
#   - pct/pvesh/pveam/pvesm/qm/curl/openssl/uname/sleep als Mocks (Fakebin),
#     echte Binaries via /usr/bin:/bin, env -i gegen Phils Profil-grep-Funktion
#   - Inner-Script & Bootstrap werden statisch geprüft (bash -n, Perl-Syntax mit
#     Stubs, exakter Abgleich mit deploy/) – der Installationsfluss selbst läuft
#     über den pct-Mock (inner-run, env, install.env-Simulation).
#  Usage: bash harness/run.sh   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$HERE")
SCRIPT="$ROOT/install/kivitendo.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }
command -v unshare >/dev/null 2>&1 || { echo "✘ unshare fehlt (util-linux)"; exit 1; }
command -v perl >/dev/null 2>&1 || { echo "✘ perl fehlt"; exit 1; }

FAKEBIN="$HERE/bin"
WORK=$(mktemp -d /tmp/kivitendo-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
cleanup() {
    if [[ "$KEEP" == "1" ]]; then
        echo "(Behalten: $WORK)"
    else
        rm -rf "$WORK"
    fi
}
trap cleanup EXIT

PASS=0
FAIL=0
FAILED_CASES=()
CUR=""

ok_case()   { PASS=$((PASS + 1)); echo "  ✔ $1"; }
fail_case() { FAIL=$((FAIL + 1)); FAILED_CASES+=("$1"); echo "  ✘ $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }

# Liefert den Pfad eines frischen State-Verzeichnisses mit Defaults.
new_state() {
    local name="$1"
    local st="$WORK/$name"
    rm -rf "$st"
    mkdir -p "$st"
    echo "x86_64" > "$st/uname_m"
    echo "$st"
}

run_installer() {
    local state="$1"; shift
    if [[ "${HARNESS_AS_ROOT:-1}" == "1" ]]; then
        unshare -rm env -i \
            PATH="$FAKEBIN:/usr/bin:/bin" \
            HOME=/root TERM=dumb \
            HARNESS_STATE="$state" \
            bash "$SCRIPT" "$@" 2>&1
    else
        env -i \
            PATH="$FAKEBIN:/usr/bin:/bin" \
            HOME=/root TERM=dumb \
            HARNESS_STATE="$state" \
            bash "$SCRIPT" "$@" 2>&1
    fi
}

assert_rc()     { [[ "$1" == "$2" ]] && ok_case "$3" || fail_case "$3" "Exit $1, erwartet $2"; }
assert_out()    { if printf '%s' "$OUT" | /bin/grep -qF -- "$1"; then ok_case "$2"; else fail_case "$2" "Nicht in Ausgabe: '$1' — $(printf '%s' "$OUT" | head -c 300)"; fi; }
assert_out_re() { if printf '%s' "$OUT" | /bin/grep -qE -- "$1"; then ok_case "$2"; else fail_case "$2" "Nicht in Ausgabe (Regex): '$1' — $(printf '%s' "$OUT" | head -c 300)"; fi; }
assert_not_out(){ if printf '%s' "$OUT" | /bin/grep -qF -- "$1"; then fail_case "$2" "Darf nicht vorkommen: '$1'"; else ok_case "$2"; fi; }
assert_log()    {
    local st="$1" file="$2" pat="$3" label="$4"
    if [[ -f "$st/$file" ]] && /bin/grep -qF -- "$pat" "$st/$file"; then ok_case "$label"
    else fail_case "$label" "Erwartet in $file: '$pat' — $( [[ -f "$st/$file" ]] && head -c 400 "$st/$file" )"; fi
}
assert_no_log() {
    local st="$1" file="$2" pat="$3" label="$4"
    if [[ -f "$st/$file" ]] && /bin/grep -qF -- "$pat" "$st/$file"; then fail_case "$label" "Darf nicht in $file stehen: '$pat'"
    else ok_case "$label"; fi
}
assert_file()   { [[ -f "$1" ]] && ok_case "$2" || fail_case "$2" "Datei fehlt: $1"; }
assert_contains(){ if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then ok_case "$3"; else fail_case "$3" "${1} enthält nicht: $2"; fi; }

echo "━━━ Kivitendo-Installer-Harness ━━━"

# ── 1) Struktur, Syntax, Embedded-Deploy ───────────────────────────────────
echo "— Struktur & Syntax"
if bash -n "$SCRIPT" 2>/dev/null; then ok_case "bash -n install/kivitendo.sh"; else fail_case "bash -n install/kivitendo.sh" "Syntaxfehler"; fi
if command -v shellcheck >/dev/null 2>&1; then
    if shellcheck -S warning "$SCRIPT" >/dev/null 2>&1; then ok_case "shellcheck -S warning sauber"; else fail_case "shellcheck" "$(shellcheck -S warning "$SCRIPT" 2>&1 | head -5)"; fi
else
    ok_case "shellcheck übersprungen (nicht installiert)"
fi

TMP_INNER="$WORK/inner-extract"
mkdir -p "$TMP_INNER"
awk '/<<.INNEREOF./{f=1;next} /^INNEREOF$/{f=0} f' "$SCRIPT" > "$TMP_INNER/setup-inner.sh"
awk '/<<.BOOTSTRAPEOF./{f=1;next} /^BOOTSTRAPEOF$/{f=0} f' "$SCRIPT" > "$TMP_INNER/kivitendo-setup.pl"
awk '/<<.UNITEOF./{f=1;next} /^UNITEOF$/{f=0} f' "$SCRIPT" > "$TMP_INNER/kivitendo-task-server.service"

if bash -n "$TMP_INNER/setup-inner.sh" 2>/dev/null; then ok_case "bash -n Inner-Setup-Script (extrahiert)"; else fail_case "bash -n Inner-Setup-Script" "Syntaxfehler"; fi

if cmp -s "$ROOT/deploy/kivitendo-setup.pl" "$TMP_INNER/kivitendo-setup.pl"; then ok_case "Embedded Bootstrap == deploy/kivitendo-setup.pl"; else fail_case "Embedded Bootstrap == deploy" "Dateien weichen ab"; fi
if cmp -s "$ROOT/deploy/kivitendo-task-server.service" "$TMP_INNER/kivitendo-task-server.service"; then ok_case "Embedded Service-Unit == deploy/kivitendo-task-server.service"; else fail_case "Embedded Service-Unit == deploy" "Dateien weichen ab"; fi
if /bin/grep -q '__DEPLOY_' "$SCRIPT"; then fail_case "Keine Platzhalter mehr" "Platzhalter im Installer gefunden"; else ok_case "Keine Platzhalter mehr im Installer"; fi

# Perl-Syntaxcheck des Bootstraps mit Stub-Modulen (kein echtes Kivitendo nötig)
STUBS="$WORK/perlstubs"
mkdir -p "$STUBS/SL/Auth" "$STUBS/SL/Layout"
write_stub() { mkdir -p "$(dirname "$STUBS/$1")"; printf '%s\n' "$2" > "$STUBS/$1"; }
write_stub "CGI.pm" 'package CGI; sub import {} 1;'
write_stub "DBI.pm" 'package DBI; our $errstr=""; sub import {} 1;'
write_stub "SL/Auth.pm" 'package SL::Auth; sub import {} sub new { bless {}, shift } 1;'
write_stub "SL/Auth/Password.pm" 'package SL::Auth::Password; sub import {} 1;'
write_stub "SL/DBConnect.pm" 'package SL::DBConnect; sub import {} 1;'
write_stub "SL/DBUpgrade2.pm" 'package SL::DBUpgrade2; sub import {} 1;'
write_stub "SL/Form.pm" 'package SL::Form; sub import {} 1;'
write_stub "SL/InstanceConfiguration.pm" 'package SL::InstanceConfiguration; sub import {} 1;'
write_stub "SL/Layout/None.pm" 'package SL::Layout::None; sub import {} 1;'
write_stub "SL/Locale.pm" 'package SL::Locale; sub import {} 1;'
write_stub "SL/LXDebug.pm" 'package LXDebug; use constant STDERR_TARGET => 1; sub import {} 1;'
write_stub "SL/LxOfficeConf.pm" 'package SL::LxOfficeConf; sub import {} 1;'
write_stub "SL/Request.pm" 'package SL::Request; sub import {} 1;'
if perl -I"$STUBS" -c "$TMP_INNER/kivitendo-setup.pl" >/dev/null 2>"$WORK/perl-c.err"; then
    ok_case "perl -c Bootstrap (mit Stub-Modulen)"
else
    fail_case "perl -c Bootstrap" "$(head -5 "$WORK/perl-c.err")"
fi

# Inner-Script-Inhalte (statisch)
INNER_MISSING=""
for pat in \
    "apt-get update" "apt-get install" "postgresql" "apache2" "libapache2-mod-fcgid" \
    "texlive-latex-extra" "libdbd-pg-perl" "librose-db-object-perl" "libimager-qrcode-perl" \
    "a2enmod fcgid headers" "--no-install-recommends" "curl -sSL" "AliasMatch ^/kivitendo-erp/[^/]+\\.pl\$ /var/www/kivitendo-erp/fcgi/dispatcher.fcgi" \
    "Listen %s" "FcgidMaxRequestLen 104857600" "apache2ctl configtest" \
    "kivitendo.conf" "admin_password = \${ADMIN_PASSWORD}" "document_path = \${APP_DIR}/kivi_documents" \
    "database" "kivitendo_auth" "CREATE ROLE kivitendo LOGIN CREATEDB" \
    "CREATE EXTENSION IF NOT EXISTS pg_trgm" "git -C \"\$APP_DIR\" fetch" "checkout -q --force FETCH_HEAD" \
    "chown -R www-data:www-data" "install.env" "KIVI_SUPERUSER_UPGRADES_READY" \
    "kivitendo-installer-bootstrap.pl" "KIVI_RESET_PASSWORD" "safe.directory" "--depth 2" \
    "kivitendo-task-server.service" "systemctl restart kivitendo-task-server" \
    "systemctl restart apache2" "action=LoginScreen/login" "AUTH}password" \
    "curl -s -L -b /tmp/kivi.cookies" "kivitendo - \${KIVI_ADMIN_USER} -" "eingeloggt, HTTP 200" \
    "admin_password\\|administration" "HTTP 200" "setup-inner.sh" "Setup abgeschlossen" ; do
    if ! /bin/grep -qF -- "$pat" "$TMP_INNER/setup-inner.sh"; then INNER_MISSING="$INNER_MISSING | $pat"; fi
done
if [[ -z "$INNER_MISSING" ]]; then ok_case "Inner-Script-Struktur (Pakete, Apache/FCGI, DB, Bootstrap, Login-Test)"; else fail_case "Inner-Script-Struktur" "fehlt:$INNER_MISSING"; fi
if /bin/grep -q "cat > \"\$TMP_DIR/setup-inner.sh\" <<'INNEREOF'" "$SCRIPT"; then ok_case "INNEREOF ist quoted (keine Host-Expansion)"; else fail_case "INNEREOF quoting" "Heredoc nicht quoted"; fi
if /bin/grep -qF 'raw.githubusercontent.com/HatchetMan111/KiviTendoServer/main/install/kivitendo.sh' "$SCRIPT" || /bin/grep -qF "https://raw.githubusercontent.com/\${REPO_OWNER}/\${REPO_NAME}/\${REPO_REF}/install/kivitendo.sh" "$SCRIPT"; then
    ok_case "ONE_LINER zeigt auf Repo-Raw-URL (KiviTendoServer)"
else
    fail_case "ONE_LINER" "Raw-URL stimmt nicht"
fi
if /bin/grep -qF 'UPSTREAM_REF_DEFAULT="release-4.1.0"' "$SCRIPT" && /bin/grep -qF 'UPSTREAM_REPO="kivitendo-erp"' "$SCRIPT"; then
    ok_case "Upstream-Pin release-4.1.0 / kivitendo-erp"
else
    fail_case "Upstream-Pin" "Pin/Repo falsch"
fi
if /bin/grep -qF 'SKR03) CHART="Germany-DATEV-SKR03EU"' "$SCRIPT" && /bin/grep -qF 'SKR04) CHART="Germany-DATEV-SKR04EU"' "$SCRIPT"; then
    ok_case "Kontenrahmen-Mapping SKR03/SKR04"
else
    fail_case "Kontenrahmen-Mapping" "Mapping fehlt"
fi

# ── 2) Help ────────────────────────────────────────────────────────────────
echo "— Help & Argumente"
ST=$(new_state help)
OUT=$(run_installer "$ST" --help 2>&1); RC=$?
assert_rc "$RC" 0 "--help exit 0"
assert_out "Kivitendo – Proxmox-Installer" "--help: Titel"
assert_out "--app-version REF" "--help: --app-version dokumentiert"
assert_out "--backup [DATEI]" "--help: --backup dokumentiert"
assert_out "--logs [N]" "--help: --logs dokumentiert"
assert_out "--non-interactive" "--help: --non-interactive dokumentiert"

# ── 3) Standard-Installation ───────────────────────────────────────────────
echo "— Install-Flow (Default)"
ST=$(new_state install_default)
OUT=$(run_installer "$ST" 2>&1); RC=$?
assert_rc "$RC" 0 "Install: exit 0"
assert_out "Nächste freie CT-ID: 150" "Install: freie ID via pvesh (150)"
assert_log "$ST" "pct.log" "create 150 local:vztmpl/debian-13-standard_13.2-1_amd64.tar.zst" "Install: Template debian-13 amd64 gewählt"
assert_log "$ST" "pct.log" "--hostname kivitendo" "Install: hostname kivitendo"
assert_log "$ST" "pct.log" "--cores 2" "Install: 2 vCPU (Default)"
assert_log "$ST" "pct.log" "--memory 4096" "Install: 4096 MB RAM (Default)"
assert_log "$ST" "pct.log" "--swap 1024" "Install: 1024 MB Swap (Default)"
assert_log "$ST" "pct.log" "--rootfs local-lvm:16" "Install: 16 GB auf Thin-Pool local-lvm (auto)"
assert_out "Container-Disk: local-lvm, 16 GB (frei: ~" "Install: Storage-Freianzeige in MB"
assert_log "$ST" "pct.log" "--unprivileged 1" "Install: unprivilegierter CT"
assert_log "$ST" "pct.log" "--features nesting=1,keyctl=1" "Install: features nesting+keyctl"
assert_log "$ST" "pct.log" "--onboot 1" "Install: onboot 1 (Reboot-sicher)"
assert_log "$ST" "pct.log" "--start 1" "Install: --start 1"
assert_log "$ST" "pct.log" "ip=dhcp,firewall=0" "Install: net0 DHCP + firewall=0"
assert_log "$ST" "pct.log" "push 150" "Install: Dateien per pct push in CT"
assert_log "$ST" "pct.log" "/root/setup-inner.sh" "Install: setup-inner.sh gepusht"
assert_log "$ST" "pct.log" "/root/kivitendo-bootstrap.pl" "Install: Bootstrap-Perl gepusht"
assert_log "$ST" "pct.log" "kivitendo-task-server.service" "Install: Service-Unit gepusht"
assert_file "$ST/inner-run" "Install: Inner-Setup wurde ausgeführt"
assert_contains "$ST/inner-env.log" "KIVI_PORT=8080" "Install: Inner bekommt PORT=8080"
assert_contains "$ST/inner-env.log" "KIVI_REF=release-4.1.0" "Install: Inner bekommt Ref-Pin"
assert_contains "$ST/inner-env.log" "KIVI_CHART=Germany-DATEV-SKR03EU" "Install: Inner bekommt SKR03"
assert_contains "$ST/inner-env.log" "KIVI_ADMIN_USER=admin" "Install: Inner bekommt Admin-User"
assert_contains "$ST/inner-env.log" "KIVI_ADMIN_PASSWORD=HarnessRootPass1" "Install: Inner bekommt generiertes Admin-PW"
assert_contains "$ST/inner-env.log" "KIVI_DB_PASSWORD=deadbeefcafebabe1234567890abcdef" "Install: Inner bekommt DB-PW (hex)"
assert_contains "$ST/inner-env.log" "KIVI_RESET_PASSWORD=0" "Install: kein Passwort-Reset beim Neuanlegen"
assert_out "Service postgresql läuft" "Install: Verifikation PostgreSQL"
assert_out "Service apache2 läuft" "Install: Verifikation Apache"
assert_out "Service kivitendo-task-server läuft" "Install: Verifikation Task-Server"
assert_out "Login-Seite erreichbar: http://10.0.0.77:8080/kivitendo-erp/" "Install: Verifikation Login-Seite (Host)"
assert_out "Admin-Seite erreichbar: http://10.0.0.77:8080/kivitendo-erp/admin.pl" "Install: Verifikation Admin-Seite (Host)"
assert_out "Kivitendo ist bereit" "Install: Summary-Header"
assert_out "🌐 Kivitendo:      http://10.0.0.77:8080/kivitendo-erp/" "Install: Summary URL"
assert_out "🔐 Admin-Bereich:  http://10.0.0.77:8080/kivitendo-erp/admin.pl" "Install: Summary Admin-URL"
assert_out "Benutzer: admin / Passwort: HarnessRootPass1" "Install: Summary Login-Zugangsdaten"
assert_out "📦 Version:        4.1.0 · Kontenrahmen SKR03 · Mandant Kivitendo" "Install: Summary Version/Chart/Mandant"
assert_out "Root-PW CT:     HarnessRootPass1" "Install: Root-PW angezeigt"
assert_out "--status" "Install: Summary Status-Befehl"
assert_out "--backup" "Install: Summary Backup-Befehl"
assert_log "$ST" "curl.log" "/kivitendo-erp/controller.pl?action=LoginScreen/user_login" "Install: Host-Check Login-URL"
assert_log "$ST" "curl.log" "/kivitendo-erp/admin.pl" "Install: Host-Check Admin-URL"

# ── 4) Optionen ────────────────────────────────────────────────────────────
echo "— Optionen"
ST=$(new_state options2)
cat > "$ST/pvesm_status" <<'PV'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local            dir      active        10000000         9000000         1000000   90.00%
data-lvm         lvmthin  active       180000000        20000000       160000000   11.11%
PV
OUT=$(run_installer "$ST" --id 210 --port 8099 --hostname kivi --cores 4 --memory 6144 --swap 512 \
    --disk 24 --storage data-lvm --ip 192.168.178.50/24 --gateway 192.168.178.1 \
    --admin-user chef --admin-password Geheim123 --client-name "Muster GmbH" --chart SKR04 \
    --app-version release-4.1.0 2>&1); RC=$?
assert_rc "$RC" 0 "Optionen: exit 0"
assert_log "$ST" "pct.log" "create 210" "Optionen: --id 210"
assert_log "$ST" "pct.log" "--rootfs data-lvm:24" "Optionen: --storage data-lvm + --disk 24"
assert_log "$ST" "pct.log" "--hostname kivi" "Optionen: --hostname kivi"
assert_log "$ST" "pct.log" "--cores 4" "Optionen: --cores 4"
assert_log "$ST" "pct.log" "--memory 6144" "Optionen: --memory 6144"
assert_log "$ST" "pct.log" "--swap 512" "Optionen: --swap 512"
assert_log "$ST" "pct.log" "--rootfs data-lvm:24" "Optionen: --disk 24"
assert_log "$ST" "pct.log" "ip=192.168.178.50/24,gateway=192.168.178.1,firewall=0" "Optionen: statische IP + Gateway"
assert_contains "$ST/inner-env.log" "KIVI_PORT=8099" "Optionen: Port 8099 an Inner"
assert_contains "$ST/inner-env.log" "KIVI_ADMIN_USER=chef" "Optionen: Admin-User chef"
assert_contains "$ST/inner-env.log" "KIVI_ADMIN_PASSWORD=Geheim123" "Optionen: Admin-Passwort übernommen"
assert_contains "$ST/inner-env.log" "KIVI_CLIENT_NAME=Muster GmbH" "Optionen: Mandantenname mit Leerzeichen"
assert_contains "$ST/inner-env.log" "KIVI_CHART=Germany-DATEV-SKR04EU" "Optionen: Chart SKR04"
assert_out "http://192.168.178.50:8099/kivitendo-erp/" "Optionen: Summary-URL mit statischer IP + Port 8099"
assert_out "Benutzer: chef / Passwort: Geheim123" "Optionen: Summary-Zugangsdaten"
assert_out "Kontenrahmen SKR04 · Mandant Muster GmbH" "Optionen: Summary SKR04 + Mandant"

# Umgebungsvariablen (--non-interactive)
ST=$(new_state envvars)
OUT=$(unshare -rm env -i PATH="$FAKEBIN:/usr/bin:/bin" HOME=/root TERM=dumb HARNESS_STATE="$ST" \
    KIVI_CT_ID=222 KIVI_PORT=8098 KIVI_ADMIN_PASSWORD=EnvPass123 \
    bash -c "$(cat "$SCRIPT")" --non-interactive 2>&1); RC=$?
assert_rc "$RC" 0 "Env-Variablen: exit 0"
assert_log "$ST" "pct.log" "create 222" "Env: KIVI_CT_ID=222"
assert_contains "$ST/inner-env.log" "KIVI_PORT=8098" "Env: KIVI_PORT=8098"
assert_contains "$ST/inner-env.log" "KIVI_ADMIN_PASSWORD=EnvPass123" "Env: KIVI_ADMIN_PASSWORD"
assert_out "http://10.0.0.77:8098/kivitendo-erp/" "Env: Summary-Port 8098"

# ── 5) Validierung / Fehlerpfade ───────────────────────────────────────────
echo "— Validierung"
ST=$(new_state badport); OUT=$(run_installer "$ST" --port 99999 2>&1); assert_out "Ungültiger Port" "Fehler: Port 99999"
ST=$(new_state badmem); OUT=$(run_installer "$ST" --memory abc 2>&1); assert_out "Ungültiger RAM-Wert" "Fehler: RAM abc"
ST=$(new_state badcores); OUT=$(run_installer "$ST" --cores 0 2>&1); assert_out "Ungültige Core-Anzahl" "Fehler: cores 0"
ST=$(new_state baddisk); OUT=$(run_installer "$ST" --disk 4 2>&1); assert_out "Ungültige Disk-Größe" "Fehler: Disk 4 GB"
ST=$(new_state badip); OUT=$(run_installer "$ST" --ip foo 2>&1); assert_out "Ungültige IP" "Fehler: IP foo"
ST=$(new_state badgw); OUT=$(run_installer "$ST" --ip 192.168.1.5/24 --gateway nope 2>&1); assert_out "Ungültiges Gateway" "Fehler: Gateway nope"
ST=$(new_state gwonly); OUT=$(run_installer "$ST" --gateway 192.168.1.1 2>&1); assert_out "--gateway geht nur zusammen" "Fehler: Gateway ohne statische IP"
ST=$(new_state badchart); OUT=$(run_installer "$ST" --chart SKR99 2>&1); assert_out "Unbekannter Kontenrahmen" "Fehler: Chart SKR99"
ST=$(new_state baduser); OUT=$(run_installer "$ST" --admin-user 'bad user' 2>&1); assert_out "Ungültiger Admin-Benutzer" "Fehler: Admin-User mit Leerzeichen"
ST=$(new_state badpw); OUT=$(run_installer "$ST" --admin-password 'bad pw!' 2>&1); assert_out "Ungültiges Admin-Passwort" "Fehler: Admin-Passwort mit Leerzeichen/Sonderzeichen"
ST=$(new_state badclient); OUT=$(run_installer "$ST" --client-name 'bad;rm' 2>&1); assert_out "Ungültiger Mandantenname" "Fehler: Mandantenname mit Sonderzeichen"
ST=$(new_state badref); OUT=$(run_installer "$ST" --app-version '--evil' 2>&1); assert_out "Ungültige App-Version" "Fehler: Ref mit --"
ST=$(new_state missingval); OUT=$(run_installer "$ST" --id 2>&1); assert_out "braucht einen Wert" "Fehler: --id ohne Wert"
ST=$(new_state unkopt); OUT=$(run_installer "$ST" --gibtsnicht 2>&1); assert_out "Unbekannte Option: --gibtsnicht" "Fehler: unbekannte Option"
ST=$(new_state rootless); OUT=$(HARNESS_AS_ROOT=0 run_installer "$ST" 2>&1); assert_out "Bitte als root ausführen" "Fehler: Root-Check (ohne unshare)"

# ── 6) Template-/Arch-Filter, Storage-Szenarien ────────────────────────────
echo "— Template & Storage"
ST=$(new_state tmpl_download)
: > "$ST/pveam_list"
printf 'vztmpl/debian-13-standard_13.2-1_arm64.tar.zst\nvztmpl/debian-13-standard_13.2-1_amd64.tar.zst\nvztmpl/debian-12-standard_12.12-1_amd64.tar.zst\n' > "$ST/pveam_avail"
OUT=$(run_installer "$ST" 2>&1); RC=$?
assert_rc "$RC" 0 "Template-Download: exit 0"
assert_log "$ST" "pveam.log" "available --section system" "Template: pveam available abgefragt"
assert_log "$ST" "pveam.log" "download local debian-13-standard_13.2-1_amd64.tar.zst" "Template: korrektes amd64-Template geladen (nicht arm64)"
assert_log "$ST" "pct.log" "local:vztmpl/debian-13-standard_13.2-1_amd64.tar.zst" "Template: pct create nutzt amd64-Template"

ST=$(new_state tmpl_noarch)
: > "$ST/pveam_list"
echo 'vztmpl/debian-13-standard_13.2-1_arm64.tar.zst' > "$ST/pveam_avail"
OUT=$(run_installer "$ST" 2>&1)
assert_out "Kein debian-12/13-standard-Template für amd64" "Template: falsche Arch → klarer Abbruch"

ST=$(new_state arch_arm)
echo "aarch64" > "$ST/uname_m"
: > "$ST/pveam_list"
printf 'vztmpl/debian-13-standard_13.2-1_amd64.tar.zst\nvztmpl/debian-13-standard_13.2-1_arm64.tar.zst\n' > "$ST/pveam_avail"
OUT=$(run_installer "$ST" 2>&1); RC=$?
assert_rc "$RC" 0 "Template arm64-Host: exit 0"
assert_log "$ST" "pct.log" "debian-13-standard_13.2-1_arm64.tar.zst" "Template: arm64-Host wählt arm64-Template"

ST=$(new_state storage_thin)
cat > "$ST/pvesm_status" <<'PV'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local            dir      active        10000000         9000000         1000000   90.00%
zfs-pool         zfspool  active        90000000        10000000        80000000   11.11%
big-lvm          lvmthin  active       180000000        20000000       160000000   11.11%
PV
OUT=$(run_installer "$ST" 2>&1); RC=$?
assert_rc "$RC" 0 "Storage: exit 0"
assert_log "$ST" "pct.log" "--rootfs big-lvm:16" "Storage: lvmthin schlägt zfspool+dir (Rang + Platz)"

ST=$(new_state storage_dir)
cat > "$ST/pvesm_status" <<'PV'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local            dir      active        71126168        36877748        30589668   51.85%
PV
OUT=$(run_installer "$ST" 2>&1); RC=$?
assert_rc "$RC" 0 "Storage dir-only (genug Platz): exit 0"
assert_out "dir-Storage" "Storage dir-only: Warnung vor Host-Root-Platte"
assert_log "$ST" "pct.log" "--rootfs local:16" "Storage dir-only: nutzt local (dir) als Fallback"

ST=$(new_state storage_pve_live)
cat > "$ST/pvesm_status" <<'PV'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local            dir      active        71126168        36877748        30589668   51.85%
local-lvm        lvmthin  active       165195776       156902948         8292827   94.98%
PV
OUT=$(run_installer "$ST" 2>&1); RC=$?
assert_rc "$RC" 0 "Storage PVE-Live-Layout (local-lvm fast voll): exit 0"
assert_out "Automatisch gewählt: local (Typ dir)" "Storage Live: wählt local mit genug Platz statt vollem local-lvm"
assert_out "dir-Storage" "Storage Live: Warnung vor dir-Storage"
assert_log "$ST" "pct.log" "--rootfs local:16" "Storage Live: rootfs auf local:16"

ST=$(new_state storage_insufficient)
cat > "$ST/pvesm_status" <<'PV'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local-lvm        lvmthin  active       165195776       156902948         8292827   94.98%
PV
OUT=$(run_installer "$ST" 2>&1); RC=$?
[[ "$RC" -ne 0 ]] && ok_case "Storage zu voll: Exit != 0" || fail_case "Storage zu voll: Exit != 0" "Exit war 0"
assert_out "hat nur ~8098 MB frei" "Storage zu voll: klare Meldung mit freiem Platz"
assert_out "--disk verkleinern" "Storage zu voll: Handlungsoptionen genannt"
assert_no_log "$ST" "pct.log" "create " "Storage zu voll: kein pct create"

ST=$(new_state storage_bad)
OUT=$(run_installer "$ST" --storage gibtsnicht 2>&1)
assert_out "Storage 'gibtsnicht' existiert nicht" "Storage: unbekannter Storage abgelehnt"

# ── 7) Existierender Container / --force / belegte ID ──────────────────────
echo "— Existierender CT & --force"
ST=$(new_state existing)
printf '150 running kivitendo\n' > "$ST/ct_list"
OUT=$(run_installer "$ST" 2>&1)
assert_out "existiert bereits" "Existierender CT: Abbruch"
assert_out "--update" "Existierender CT: Update-Hinweis"
assert_no_log "$ST" "pct.log" "create 150" "Existierender CT: kein zweites pct create"

ST=$(new_state force_no)
printf '150 running kivitendo\n' > "$ST/ct_list"
OUT=$(run_installer "$ST" --force </dev/null 2>&1)
assert_out "Keine Bestätigung erhalten" "--force ohne --yes: Rückfrage erzwungen"
assert_no_log "$ST" "pct.log" "destroy 150" "--force ohne --yes: nichts gelöscht"

ST=$(new_state force_yes)
printf '150 running kivitendo\n' > "$ST/ct_list"
OUT=$(run_installer "$ST" --force --yes 2>&1); RC=$?
assert_rc "$RC" 0 "--force --yes: exit 0"
assert_log "$ST" "pct.log" "stop 150" "--force --yes: CT gestoppt"
assert_log "$ST" "pct.log" "destroy 150 --purge" "--force --yes: CT gelöscht"
assert_log "$ST" "pct.log" "create 150" "--force --yes: neu erstellt"

ST=$(new_state id_used)
printf '150 stopped anderes\n' > "$ST/ct_list"
OUT=$(run_installer "$ST" --id 150 2>&1)
assert_out "Die ID 150 ist bereits vergeben" "Belegte --id: klarer Abbruch"
assert_no_log "$ST" "pct.log" "create 150" "Belegte --id: kein create"

# ── 8) Update ──────────────────────────────────────────────────────────────
echo "— Update-Flow"
ST=$(new_state update)
printf '150 stopped kivitendo\n' > "$ST/ct_list"
cat > "$ST/install_env" <<'ENV'
STORED_PORT='8090'
STORED_REF='release-4.1.0'
STORED_CHART='Germany-DATEV-SKR03EU'
STORED_ADMIN_USER='admin'
STORED_CLIENT_NAME='Firma Muster'
STORED_ADMIN_PASSWORD='StoredPass1'
STORED_DB_PASSWORD='storeddbpass123'
ENV
OUT=$(run_installer "$ST" --update --app-version release-4.1.1 --yes 2>&1); RC=$?
assert_rc "$RC" 0 "Update: exit 0"
assert_log "$ST" "pct.log" "start 150" "Update: gestoppten CT gestartet"
assert_file "$ST/inner-run" "Update: Inner-Setup erneut ausgeführt"
assert_contains "$ST/inner-env.log" "KIVI_PORT=8090" "Update: Port aus install.env übernommen"
assert_contains "$ST/inner-env.log" "KIVI_REF=release-4.1.1" "Update: neue Ref an Inner"
assert_contains "$ST/inner-env.log" "KIVI_RESET_PASSWORD=0" "Update: kein Passwort-Reset ohne --admin-password"
assert_out "Update abgeschlossen" "Update: Erfolgsmeldung"
assert_out "blieben erhalten" "Update: Daten bleiben erhalten"
assert_out "http://10.0.0.77:8090/kivitendo-erp/" "Update: Summary nutzt gespeicherten Port 8090"
assert_out "Passwort: StoredPass1" "Update: Summary zeigt gespeichertes Passwort"
assert_out "Mandant Firma Muster" "Update: Summary zeigt gespeicherten Mandanten"

ST=$(new_state update_pw)
printf '150 running kivitendo\n' > "$ST/ct_list"
cat > "$ST/install_env" <<'ENV'
STORED_PORT='8090'
STORED_REF='release-4.1.0'
STORED_CHART='Germany-DATEV-SKR03EU'
STORED_ADMIN_USER='admin'
STORED_CLIENT_NAME='Kivitendo'
STORED_ADMIN_PASSWORD='StoredPass1'
STORED_DB_PASSWORD='storeddbpass123'
ENV
OUT=$(run_installer "$ST" --update --port 8095 --admin-password NewPass99 2>&1); RC=$?
assert_rc "$RC" 0 "Update mit neuem Port+Passwort: exit 0"
assert_contains "$ST/inner-env.log" "KIVI_PORT=8095" "Update: neuer Port 8095"
assert_contains "$ST/inner-env.log" "KIVI_RESET_PASSWORD=1" "Update: Reset-Flag gesetzt"
assert_contains "$ST/inner-env.log" "KIVI_ADMIN_PASSWORD=NewPass99" "Update: neues Passwort an Inner"
assert_out "Benutzer: admin / Passwort: NewPass99" "Update: Summary zeigt neues Passwort"

ST=$(new_state update_none)
OUT=$(run_installer "$ST" --update 2>&1)
assert_out "Kein Container mit Hostname 'kivitendo'" "Update ohne CT: klarer Hinweis"
assert_out "--id <CT-ID>" "Update ohne CT: --id-Hinweis"

# ── 9) Status ──────────────────────────────────────────────────────────────
echo "— Status"
ST=$(new_state status_run)
printf '150 running kivitendo\n' > "$ST/ct_list"
cat > "$ST/install_env" <<'ENV'
STORED_PORT='8090'
STORED_REF='release-4.1.0'
STORED_CHART='Germany-DATEV-SKR03EU'
STORED_ADMIN_USER='admin'
STORED_CLIENT_NAME='Kivitendo'
STORED_ADMIN_PASSWORD='StoredPass1'
STORED_DB_PASSWORD='storeddbpass123'
ENV
OUT=$(run_installer "$ST" --status 2>&1); RC=$?
assert_rc "$RC" 0 "Status (läuft): exit 0"
assert_out "Service:   postgresql läuft" "Status: PostgreSQL-Zeile"
assert_out "Service:   apache2 läuft" "Status: Apache-Zeile"
assert_out "Service:   kivitendo-task-server läuft" "Status: Task-Server-Zeile"
assert_out "http://10.0.0.77:8090/kivitendo-erp/" "Status: URL mit gespeichertem Port"
assert_out "Admin:     http://10.0.0.77:8090/kivitendo-erp/admin.pl" "Status: Admin-URL"
assert_out "Version:   4.1.0" "Status: Version"
assert_out "App-Login: admin / StoredPass1" "Status: Zugangsdaten"
assert_out "HTTP:      Login-Seite erreichbar" "Status: Login-HTTP-Check"
assert_out "HTTP:      Admin-Seite erreichbar" "Status: Admin-HTTP-Check"

ST=$(new_state status_stop)
printf '150 stopped kivitendo\n' > "$ST/ct_list"
OUT=$(run_installer "$ST" --status 2>&1); RC=$?
assert_rc "$RC" 0 "Status (gestoppt): exit 0"
assert_out "nicht gestartet" "Status (gestoppt): Warnung"
assert_out "pct start 150" "Status (gestoppt): Start-Hinweis"

ST=$(new_state status_none)
OUT=$(run_installer "$ST" --status 2>&1); RC=$?
assert_rc "$RC" 0 "Status (kein CT): exit 0"
assert_out "Kein Container mit Hostname 'kivitendo'" "Status (kein CT): Hinweis"

# $0-Fallback: bash -c "$(cat script)" --status
ST=$(new_state status_z0)
printf '150 running kivitendo\n' > "$ST/ct_list"
OUT=$(cd /tmp && unshare -rm env -i PATH="$FAKEBIN:/usr/bin:/bin" HOME=/root TERM=dumb \
        HARNESS_STATE="$ST" bash -c "$(cat "$SCRIPT")" --status 2>&1)
assert_out "Status Kivitendo" "\$0-Fallback: bash -c SCRIPT --status erkennt Option"

ST=$(new_state status_z0_dash)
printf '150 running kivitendo\n' > "$ST/ct_list"
OUT=$(cd /tmp && unshare -rm env -i PATH="$FAKEBIN:/usr/bin:/bin" HOME=/root TERM=dumb \
        HARNESS_STATE="$ST" bash -c "$(cat "$SCRIPT")" -- --status 2>&1)
assert_not_out "Unbekannte Option: --" "README-Form -- --status: Trennstrich wird akzeptiert"
assert_out "Status Kivitendo" "README-Form -- --status funktioniert"

# ── 10) Uninstall ──────────────────────────────────────────────────────────
echo "— Uninstall"
ST=$(new_state rm_yes)
printf '150 running kivitendo\n' > "$ST/ct_list"
OUT=$(run_installer "$ST" --uninstall --yes </dev/null 2>&1); RC=$?
assert_rc "$RC" 0 "Uninstall --yes: exit 0"
assert_log "$ST" "pct.log" "destroy 150 --purge" "Uninstall --yes: CT gelöscht"
assert_out "Container 150 entfernt" "Uninstall --yes: Erfolgsmeldung"

ST=$(new_state rm_no)
printf '150 running kivitendo\n' > "$ST/ct_list"
OUT=$(run_installer "$ST" --uninstall </dev/null 2>&1)
assert_out "Keine Bestätigung erhalten" "Uninstall ohne --yes: Abbruch"
assert_no_log "$ST" "pct.log" "destroy 150" "Uninstall ohne --yes: nichts gelöscht"

ST=$(new_state rm_none)
OUT=$(run_installer "$ST" --uninstall --yes 2>&1); RC=$?
assert_rc "$RC" 0 "Uninstall ohne CT: exit 0"
assert_out "nichts zu tun" "Uninstall ohne CT: Hinweis"

# ── 11) Backup & Logs ──────────────────────────────────────────────────────
echo "— Backup & Logs"
ST=$(new_state backup)
printf '150 running kivitendo\n' > "$ST/ct_list"
BK="$WORK/kivi-test-backup.tar.gz"
OUT=$(run_installer "$ST" --backup "$BK" 2>&1); RC=$?
assert_rc "$RC" 0 "Backup: exit 0"
assert_log "$ST" "pct.log" "pg_dump -Fc kivitendo_auth" "Backup: pg_dump Auth-DB"
assert_log "$ST" "pct.log" "pg_dump -Fc kivitendo " "Backup: pg_dump Mandanten-DB"
assert_log "$ST" "pct.log" "pull 150 /root/kivitendo-backup.tar.gz $BK" "Backup: Tarball auf Host gepullt"
assert_file "$BK" "Backup: Datei auf Host angelegt"
assert_out "Backup erstellt: ${BK}" "Backup: Erfolgsmeldung mit Pfad"
assert_out "kivitendo_auth.dump" "Backup: Inhalt dokumentiert"
assert_file "$ST/backup-run" "Backup: Inner-Backup lief"

ST=$(new_state logs)
printf '150 running kivitendo\n' > "$ST/ct_list"
OUT=$(run_installer "$ST" --logs 20 2>&1); RC=$?
assert_rc "$RC" 0 "Logs: exit 0"
assert_out "Kivitendo-Logs (letzte 20 Zeilen)" "Logs: Header mit Zeilenzahl"
assert_log "$ST" "pct.log" "journalctl -u apache2" "Logs: journalctl abgefragt"
assert_out "(mock-journal)" "Logs: Log-Ausgabe sichtbar"

ST=$(new_state logs_stop)
printf '150 stopped kivitendo\n' > "$ST/ct_list"
OUT=$(run_installer "$ST" --logs 2>&1); RC=$?
assert_rc "$RC" 0 "Logs (gestoppt): exit 0"
assert_out "Container 150 läuft nicht" "Logs (gestoppt): Hinweis"

# ── 12) Verifikations- und DNS-Fehlerpfade ─────────────────────────────────
echo "— Fehlerpfade (Service/HTTP/DNS)"
ST=$(new_state svc_fail)
echo "apache2" > "$ST/fail_service"
OUT=$(run_installer "$ST" 2>&1); RC=$?
[[ "$RC" -ne 0 ]] && ok_case "Service-Fail: Exit != 0" || fail_case "Service-Fail: Exit != 0" "Exit war 0"
assert_out "Service apache2 läuft nicht" "Service-Fail: klare Meldung"
assert_out "systemctl status" "Service-Fail: Diagnose-Kette"

ST=$(new_state http_fail)
echo "000" > "$ST/host_login_code"
OUT=$(run_installer "$ST" 2>&1); RC=$?
[[ "$RC" -ne 0 ]] && ok_case "HTTP-Fail: Exit != 0" || fail_case "HTTP-Fail: Exit != 0" "Exit war 0"
assert_out "Login-Seite antwortet nicht mit Kivitendo-Marker" "HTTP-Fail: klare Meldung"
assert_out "apache2ctl configtest" "HTTP-Fail: Diagnose (apachectl/Fehler)"

ST=$(new_state http_badbody)
printf '500 Internal Server Error\n' > "$ST/host_login_body"
OUT=$(run_installer "$ST" 2>&1); RC=$?
[[ "$RC" -ne 0 ]] && ok_case "HTTP-Body-Fail: Exit != 0" || fail_case "HTTP-Body-Fail: Exit != 0" "Exit war 0"
assert_out "Login-Seite antwortet nicht mit Kivitendo-Marker" "HTTP-Body-Fail: Marker-Prüfung greift"

ST=$(new_state admin_fail)
printf 'nope\n' > "$ST/host_admin_body"
OUT=$(run_installer "$ST" 2>&1); RC=$?
[[ "$RC" -ne 0 ]] && ok_case "Admin-Fail: Exit != 0" || fail_case "Admin-Fail: Exit != 0" "Exit war 0"
assert_out "Admin-Seite antwortet nicht" "Admin-Fail: klare Meldung"

ST=$(new_state admin_redirect)
touch "$ST/host_admin_redirect"
OUT=$(run_installer "$ST" 2>&1); RC=$?
assert_rc "$RC" 0 "Admin-Redirect (302 → login): Install exit 0"
assert_out "Admin-Seite erreichbar: http://10.0.0.77:8080/kivitendo-erp/admin.pl (HTTP 200)" "Admin-Redirect: curl folgt Redirect (-L) und sieht 200"

ST=$(new_state dns_fail)
echo "1" > "$ST/dnsfail"
OUT=$(run_installer "$ST" 2>&1); RC=$?
assert_rc "$RC" 0 "DNS-Fail: Install läuft mit Fallback weiter"
assert_out "DNS im Container defekt" "DNS-Fail: Warnung"
assert_out "DNS-Fallback aktiv" "DNS-Fail: Fallback greift"
assert_file "$ST/dnsfix" "DNS-Fail: resolv.conf/Hook geschrieben"

echo ""
echo "━━━ Ergebnis: $PASS bestanden, $FAIL fehlgeschlagen ━━━"
if [[ $FAIL -gt 0 ]]; then
    printf '  ✘ %s\n' "${FAILED_CASES[@]}"
    exit 1
fi
exit 0

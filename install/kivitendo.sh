#!/usr/bin/env bash
# =============================================================================
#  🧾 Kivitendo – One-Click-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/KiviTendoServer
#
#  Erstellt einen unprivilegierten LXC-Container und installiert darin
#  Kivitendo (https://github.com/kivitendo/kivitendo-erp, Release-Pin
#  release-4.1.0): ein deutsches Open-Source-Web-ERP mit Rechnungen,
#  Buchungsvorbereitung, DATEV-Export, UStVA-Werten, ZUGFeRD/XRechnung,
#  DMS und Auswertungen. Die Nutzung ist lokal im eigenen LAN.
#
#  Architektur im Container: Apache 2 + FastCGI (fCGId), PostgreSQL,
#  Perl-Anwendung (kein Docker, kein Node-Build). Der Installer richtet
#  Auth-Datenbank, Mandant, Kontenrahmen (SKR03/SKR04), Admin-Benutzer und
#  die Gruppe "Vollzugriff" automatisch ein – inklusive Login-Test.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KiviTendoServer/main/install/kivitendo.sh)"
#
#  Mit Optionen (direkt hinter dem schließenden Anführungszeichen):
#    ... " --id 215 --port 8080 --memory 4096 --admin-password MeinPasswort1
#
#  Update / Deinstall / Status / Backup / Logs / Debug:
#    ... " --update | --uninstall | --status | --backup | --logs | --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen („…“) sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.0"
APP_NAME="kivitendo"
UPSTREAM_OWNER="kivitendo"
UPSTREAM_REPO="kivitendo-erp"
UPSTREAM_REPO_URL="https://github.com/${UPSTREAM_OWNER}/${UPSTREAM_REPO}.git"
UPSTREAM_REF_DEFAULT="release-4.1.0"
APP_REF="$UPSTREAM_REF_DEFAULT"
REPO_OWNER="HatchetMan111"
REPO_NAME="KiviTendoServer"
REPO_REF="main"
APP_DIR="/var/www/kivitendo-erp"
CT_ID="${KIVI_CT_ID:-}"      # leer = nächste freie ID (pvesh get /cluster/nextid)
CT_HOSTNAME="kivitendo"
CT_STORAGE=""                # leer = automatisch (Thin-Pools vor dir-Storages)
CT_ROOTFS=16                 # GB – Debian + TeX Live (~2 GB) + PostgreSQL + Dokumente
CT_CORES=2
CT_MEMORY=4096              # MB – Apache/FastCGI + PostgreSQL + PDF/TeX-Erzeugung
CT_SWAP=1024
CT_BRIDGE="vmbr0"
CT_IP="dhcp"
CT_GATEWAY=""                # nur bei statischer IP nötig, z. B. 192.168.178.1
CT_PASSWORD=""               # leer = automatisch generieren
CT_SSHKEY=""                 # Pfad ODER URL zu einer Public-Key-Datei (optional)
SSH_KEY_FILE=""
PORT=8080                    # Web-UI-Port im Container (Apache)
PORT_GIVEN=false
ADMIN_USER="admin"           # App-Benutzer + Admin-Bereich
ADMIN_PASSWORD=""            # leer = automatisch generieren
ADMIN_PASSWORD_GIVEN=false
ADMIN_USER_GIVEN=false
CLIENT_NAME="Kivitendo"
CLIENT_NAME_GIVEN=false      # Name des Mandanten (in der App änderbar)
CHART_KEY="SKR03"            # SKR03 (Default) oder SKR04
CHART_GIVEN=false
CHART="Germany-DATEV-SKR03EU"
FORCE_RECREATE=false
UNINSTALL=false
UPDATE=false
STATUS_CHECK=false
BACKUP_MODE=false
BACKUP_FILE=""
SHOW_LOGS=false
LOGS_LINES=80
ASSUME_YES=false
TMP_DIR=""
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"
DB_PASSWORD_GEN=""
# shellcheck disable=SC2016  # Absicht: Literal, das zum Ausgeben gedacht ist
ONE_LINER="bash -c \"\$(wget -qLO - https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/${REPO_REF}/install/kivitendo.sh)\""
LOGIN_PATH="/kivitendo-erp/controller.pl?action=LoginScreen/user_login"
ADMIN_PATH="/kivitendo-erp/admin.pl"

# Env-Fallbacks für --non-interactive / Automatisierung
PORT="${KIVI_PORT:-$PORT}"
if [[ -n "${KIVI_PORT:-}" ]]; then PORT_GIVEN=true; fi
if [[ -n "${KIVI_ADMIN_PASSWORD:-}" ]]; then ADMIN_PASSWORD="$KIVI_ADMIN_PASSWORD"; ADMIN_PASSWORD_GIVEN=true; fi

# ── Farben & Logging ───────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
    # letzte Pufferzeilen des tee-Hintergrundjobs noch ausgeben
    sleep 0.3 2>/dev/null || true
}
trap cleanup EXIT

on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 30 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${CT_ID:-}" ]] && pct status "$CT_ID" &>/dev/null; then
        info "Container-Diagnose:"
        pct exec "$CT_ID" -- sh -c '
            echo "--- Setup-Log (letzte 40 Zeilen) ---"
            tail -n 40 /var/log/kivitendo-setup.log 2>/dev/null || true
            echo "--- systemctl status (Auszug) ---"
            systemctl status apache2 kivitendo-task-server postgresql --no-pager -l 2>&1 | tail -n 30 || true
            echo "--- journalctl (letzte 25 Zeilen) ---"
            journalctl -u apache2 -u kivitendo-task-server -u postgresql --no-pager 2>/dev/null | tail -n 25 || true
            echo "--- Apache error.log (letzte 20 Zeilen) ---"
            tail -n 20 /var/log/apache2/error.log 2>/dev/null || true
            echo "--- Listener ---"
            ss -tlnp 2>/dev/null | head -n 15 || true
        ' 2>/dev/null | sed 's/^/    /' || true
        info "Container $CT_ID wurde NICHT gelöscht – Inspektion: pct enter $CT_ID"
        info "Aufräumen: pct stop $CT_ID && pct destroy $CT_ID --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfsfunktionen (Host) ─────────────────────────────────────────────────
find_ct_id_by_hostname() {
    pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" '$NF==h {print $1; exit}'
}

find_free_id() {
    local id="" used
    if command -v pvesh >/dev/null 2>&1; then
        id=$(pvesh get /cluster/nextid 2>/dev/null | tr -d '[:space:]' || true)
    fi
    if [[ "$id" =~ ^[0-9]+$ && "$id" -ge 100 ]]; then
        echo "$id"
        return 0
    fi
    used=$({ pct list 2>/dev/null; qm list 2>/dev/null; } | awk 'NR>1 {print $1}' || true)
    id=100
    while grep -qx "$id" <<< "$used"; do
        id=$((id + 1))
    done
    echo "$id"
}

resolve_ct_id() {
    if [[ -n "$CT_ID" ]]; then
        if pct status "$CT_ID" &>/dev/null; then
            echo "$CT_ID"
        else
            warn "Kein Container mit ID $CT_ID gefunden."
        fi
        return 0
    fi
    find_ct_id_by_hostname
}

get_ct_ip() {
    local ct_id="$1"
    if [[ "$CT_IP" != "dhcp" ]]; then
        echo "${CT_IP%%/*}"
        return 0
    fi
    pct exec "$ct_id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
    return 0
}

wait_for_ct_network() {
    local id="$1" tries=0 ip=""
    info "Warte auf Netzwerk im Container (DHCP) ..."
    while true; do
        ip=$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)
        if [[ -n "$ip" ]]; then
            ok "Container-IP: $ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 60 ]]; then
            err "Container hat nach 60 s keine IP bekommen."
            info "Prüfe: pct exec $id -- ip a   und DHCP am Bridge-Interface ($CT_BRIDGE)"
            return 1
        fi
        sleep 1
    done
}

verify_ct_dns() {
    # 3 Erfolge hintereinander verlangen (einzelner getent-Erfolg ist flaky).
    local id="$1" ok_count=0 tries=0
    info "Prüfe DNS im Container (3x hintereinander) ..."
    while true; do
        if pct exec "$id" -- getent hosts github.com >/dev/null 2>&1; then
            ok_count=$((ok_count + 1))
            if [[ $ok_count -ge 3 ]]; then
                ok "DNS im Container funktioniert (3x bestätigt)"
                return 0
            fi
        else
            ok_count=0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 10 ]]; then
            break
        fi
        sleep 2
    done
    local host_ns ns_list
    host_ns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    ns_list="1.1.1.1 8.8.8.8 9.9.9.9"
    if [[ -n "$host_ns" ]]; then
        ns_list="$host_ns $ns_list"
    fi
    warn "DNS im Container defekt – schreibe Fallback-Nameserver ($ns_list) nach /etc/resolv.conf"
    pct exec "$id" -- sh -c "printf 'nameserver %s\n' $ns_list > /etc/resolv.conf"
    pct exec "$id" -- bash -c 'mkdir -p /etc/dhcp/dhclient-enter-hooks.d && printf "make_resolv_conf() { :; }\n" > /etc/dhcp/dhclient-enter-hooks.d/no-dns'
    if pct exec "$id" -- getent hosts github.com >/dev/null 2>&1; then
        ok "DNS-Fallback aktiv und gegen DHCP-Überschreiben geschützt – Auflösung funktioniert"
        return 0
    fi
    die "DNS im Container weiterhin ohne Funktion (auch mit Fallback).\n  Prüfe: pct exec $id -- cat /etc/resolv.conf && pct exec $id -- ping -c2 1.1.1.1\n  Firewall/Router: ausgehende DNS-Anfragen (Port 53) am Bridge-Netz erlauben."
}

ensure_ct_running() {
    local ct_id="$1" state
    state=$(pct status "$ct_id" 2>/dev/null || echo "unknown")
    if [[ "$state" == *"running"* ]]; then
        return 0
    fi
    warn "Container $ct_id läuft nicht (Status: ${state}) – starte ihn ..."
    if ! pct start "$ct_id" 2>&1 | tail -2; then
        die "Container $ct_id konnte nicht gestartet werden.\n  Manuell prüfen: pct start $ct_id && pct status $ct_id"
    fi
    info "Warte auf Netzwerk des Containers ..."
    local i ip=""
    for i in $(seq 1 60); do
        ip=$(pct exec "$ct_id" -- hostname -I 2>/dev/null | tr -d ' \n' || true)
        if [[ -n "$ip" ]]; then
            ok "Container läuft (IP: ${ip%% *})"
            return 0
        fi
        sleep 1
    done
    die "Container $ct_id hat nach 60 s keine IP (Bridge/Netz prüfen: pct exec $ct_id -- ip a)"
}

host_arch() {
    case "$(uname -m 2>/dev/null || echo unbekannt)" in
        x86_64)        echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *)             echo "" ;;
    esac
}

verify_ct_started() {
    local id="$1" state out=""
    state=$(pct status "$id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" == "running" ]]; then
        ok "Container $id läuft (Status: running)"
        return 0
    fi
    warn "Container $id läuft NICHT (Status: ${state:-unbekannt}) – 'pct create --start 1' hat es nicht gestartet."
    out=$(pct start "$id" 2>&1 || true)
    while IFS= read -r line; do echo "    $line"; done <<< "$out"
    if pct status "$id" 2>/dev/null | grep -q 'status: running'; then
        warn "Container $id läuft nach manuellem pct start – fahre fort."
        return 0
    fi
    die "Container $id startet nicht.\n  pct start sagte: ${out:-<keine Ausgabe>}\n  Häufigste Ursache: Template-Architektur ≠ Host-Architektur ($(uname -m) → $(host_arch || echo unbekannt)).\n  Manuell prüfen: pct start $id && pct status $id"
}

# ── Storage-Wahl: Thin-Pools vor dir-Storages ──────────────────────────────
storage_rank() {
    case "$1" in
        lvmthin)                     echo 0 ;;
        zfspool)                     echo 1 ;;
        btrfs)                       echo 2 ;;
        lvm)                         echo 3 ;;
        cephfs)                      echo 4 ;;
        rbd)                         echo 5 ;;
        nfs|cifs|glusterfs|sheepdog) echo 6 ;;
        dir)                         echo 9 ;;
        *)                           echo 7 ;;
    esac
}

size_to_mb() {
    local v="$1" unit n
    # `pvesm status` gibt die Spalten "Total (KiB)/Used (KiB)/Available (KiB)"
    # als reine KiB-Zahlen aus (z. B. 30589668.00). Ältere/alternative Formate
    # hängen K/M/G/T an. Beides → MB.
    if [[ "$v" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        n="${v%%.*}"
        echo $(( n / 1024 ))
        return 0
    fi
    unit="${v: -1}"
    n="${v%[A-Za-z]}"
    n="${n%%.*}"
    if ! [[ "$n" =~ ^[0-9]+$ ]]; then
        echo 0
        return 0
    fi
    case "$unit" in
        K|k) echo $(( n / 1024 )) ;;
        M|m) echo "$n" ;;
        G|g) echo $(( n * 1024 )) ;;
        T|t) echo $(( n * 1024 * 1024 )) ;;
        *)   echo 0 ;;
    esac
}

detect_storage() {
    # need_mb = benötigter Platz (MB). Storages mit genug Platz werden nach
    # Rang bevorzugt (lvmthin → zfspool → … → dir); reicht keiner, wird der
    # beste Rang als Fallback geliefert (do_install bricht dann mit klarer
    # Meldung ab, statt auf der Host-Root-Platte zu landen).
    local need_mb="${1:-0}"
    local out="" name type avail rank mb
    local fit_name="" fit_rank=99 fit_mb=-1
    local fb_name="" fb_rank=99 fb_mb=-1
    out=$(pvesm status --content rootdir 2>/dev/null || true)
    if [[ -z "$out" ]]; then
        out=$(pvesm status 2>/dev/null || true)
    fi
    while read -r name type avail; do
        if [[ -z "${name:-}" || "$name" == "Name" ]]; then
            continue
        fi
        mb=$(size_to_mb "${avail:--}")
        rank=$(storage_rank "$type")
        if [[ "$need_mb" -le 0 || "$mb" -ge "$need_mb" ]]; then
            if [[ $rank -lt $fit_rank || ( $rank -eq $fit_rank && $mb -gt $fit_mb ) ]]; then
                fit_name="$name"; fit_rank=$rank; fit_mb=$mb
            fi
        else
            if [[ $rank -lt $fb_rank || ( $rank -eq $fb_rank && $mb -gt $fb_mb ) ]]; then
                fb_name="$name"; fb_rank=$rank; fb_mb=$mb
            fi
        fi
    done <<< "$(awk 'NR>1 { if (NF>=7) { if ($3=="active") print $1, $2, $6 } else if (NF==6) { print $1, $2, $5 } }' <<< "$out")"
    if [[ -n "$fit_name" ]]; then echo "$fit_name"; else echo "$fb_name"; fi
}

storage_free_mb() {
    local storage="$1" avail
    avail=$(pvesm status 2>/dev/null | awk -v s="$storage" 'NR>1 { if (NF>=7 && $1==s && $3=="active") { print $6; exit } else if (NF==6 && $1==s) { print $5; exit } }')
    size_to_mb "${avail:--}"
}

storage_type() {
    pvesm status 2>/dev/null | awk -v s="$1" '$1==s {print $2; exit}' || true
}

find_template_storage() {
    local s=""
    s=$(pvesm status --content vmtmpl 2>/dev/null | awk 'NR>1 && $1=="local" {print $1; exit}' || true)
    if [[ -z "$s" ]]; then
        s=$(pvesm status --content vmtmpl 2>/dev/null | awk 'NR>1 {print $1; exit}' || true)
    fi
    echo "${s:-local}"
}

pick_template() {
    grep -o "debian-1[23]-standard[^ ]*_${1}\.tar[^ ]*" | sort -rV | head -1 || true
}

# Liest einen Wert aus /etc/kivitendo/install.env im Container.
get_ct_env() {
    local ct_id="$1" key="$2"
    case "$key" in
        STORED_PORT|STORED_REF|STORED_CHART|STORED_ADMIN_USER|STORED_CLIENT_NAME|STORED_ADMIN_PASSWORD|STORED_DB_PASSWORD) ;;
        *) return 0 ;;
    esac
    pct exec "$ct_id" -- sed -n "s/^${key}='\(.*\)'/\1/p" /etc/kivitendo/install.env 2>/dev/null | head -1 || true
}

get_ct_version() {
    pct exec "$1" -- cat "$APP_DIR/VERSION" 2>/dev/null | head -1 | tr -d '[:space:]' || true
}

valid_cidr() {
    local v="$1" ip mask o
    [[ "$v" == */* ]] || return 1
    ip="${v%%/*}"; mask="${v##*/}"
    [[ "$mask" =~ ^[0-9]+$ && "$mask" -ge 1 && "$mask" -le 32 ]] || return 1
    IFS=. read -r -a parts <<< "$ip"
    [[ ${#parts[@]} -eq 4 ]] || return 1
    for o in "${parts[@]}"; do
        [[ "$o" =~ ^[0-9]+$ && "$o" -le 255 ]] || return 1
    done
    return 0
}

valid_ipv4() {
    local o
    IFS=. read -r -a parts <<< "$1"
    [[ ${#parts[@]} -eq 4 ]] || return 1
    for o in "${parts[@]}"; do
        [[ "$o" =~ ^[0-9]+$ && "$o" -le 255 ]] || return 1
    done
    return 0
}

gen_admin_pass() {
    local p=""
    p=$(openssl rand -base64 18 2>/dev/null | tr -dc 'A-Za-z0-9' | cut -c1-16 || true)
    if [[ ${#p} -lt 8 ]]; then
        p="Kivi$(date +%s)"
    fi
    printf '%s' "$p"
}

gen_db_pass() {
    local p=""
    p=$(openssl rand -hex 16 2>/dev/null | tr -dc 'a-f0-9' || true)
    if [[ ${#p} -lt 16 ]]; then
        p="kivi$(date +%s%N)"
    fi
    printf '%s' "$p"
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    local args=("$@")
    # `bash -c "SCRIPT" -- --update` setzt $0="--" und übergibt Optionen in $@;
    # `bash -c "SCRIPT" --update` setzt $0="--update" direkt. Beides abfangen.
    if [[ "$0" == -* && "$0" != "--" && "$0" != "-s" ]]; then
        args=("$0" "$@")
    fi
    if [[ ${#args[@]} -gt 0 && "${args[0]}" == "--" ]]; then
        args=("${args[@]:1}")
    fi
    local i=0 n=${#args[@]} opt val
    while [[ $i -lt $n ]]; do
        opt="${args[$i]}"
        case "$opt" in
            --id|--hostname|--storage|--rootfs|--disk|--cores|--memory|--swap|--bridge|--ip|--gateway|--password|--sshkey|--port|--app-version|--admin-user|--admin-password|--chart|--client-name)
                if [[ $((i + 1)) -ge $n ]]; then
                    die "Option $opt braucht einen Wert (–help zeigt alle Optionen)."
                fi
                val="${args[$((i + 1))]}"
                i=$((i + 2))
                case "$opt" in
                    --id)            CT_ID="$val" ;;
                    --hostname)      CT_HOSTNAME="$val" ;;
                    --storage)       CT_STORAGE="$val" ;;
                    --rootfs|--disk) CT_ROOTFS="$val" ;;
                    --cores)         CT_CORES="$val" ;;
                    --memory)        CT_MEMORY="$val" ;;
                    --swap)          CT_SWAP="$val" ;;
                    --bridge)        CT_BRIDGE="$val" ;;
                    --ip)            CT_IP="$val" ;;
                    --gateway)       CT_GATEWAY="$val" ;;
                    --password)      CT_PASSWORD="$val" ;;
                    --sshkey)        CT_SSHKEY="$val" ;;
                    --port)          PORT="$val"; PORT_GIVEN=true ;;
                    --app-version)   APP_REF="$val" ;;
                    --admin-user)    ADMIN_USER="$val"; ADMIN_USER_GIVEN=true ;;
                    --admin-password) ADMIN_PASSWORD="$val"; ADMIN_PASSWORD_GIVEN=true ;;
                    --chart)         CHART_KEY="$val"; CHART_GIVEN=true ;;
                    --client-name)   CLIENT_NAME="$val"; CLIENT_NAME_GIVEN=true ;;
                esac
                ;;
            --force)           FORCE_RECREATE=true; i=$((i + 1)) ;;
            --yes|-y|--non-interactive) ASSUME_YES=true; i=$((i + 1)) ;;
            --update)          UPDATE=true; i=$((i + 1)) ;;
            --uninstall)       UNINSTALL=true; i=$((i + 1)) ;;
            --status)          STATUS_CHECK=true; i=$((i + 1)) ;;
            --backup)
                BACKUP_MODE=true
                i=$((i + 1))
                if [[ $i -lt $n && "${args[$i]}" != -* ]]; then
                    BACKUP_FILE="${args[$i]}"
                    i=$((i + 1))
                fi
                ;;
            --logs)
                SHOW_LOGS=true
                i=$((i + 1))
                if [[ $i -lt $n && "${args[$i]}" =~ ^[0-9]+$ ]]; then
                    LOGS_LINES="${args[$i]}"
                    i=$((i + 1))
                fi
                ;;
            --debug)           set -x; i=$((i + 1)) ;;
            --help|-h)         print_help; exit 0 ;;
            *) die "Unbekannte Option: ${args[$i]}  (–help zeigt alle Optionen)" ;;
        esac
    done

    # ── Validierung ────────────────────────────────────────────────────────
    if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [[ "$PORT" -lt 1 || "$PORT" -gt 65535 ]]; then
        die "Ungültiger Port: '$PORT' (1–65535 erwartet, z. B. --port 8080)"
    fi
    if ! [[ "$CT_CORES" =~ ^[0-9]+$ ]] || [[ "$CT_CORES" -lt 1 || "$CT_CORES" -gt 64 ]]; then
        die "Ungültige Core-Anzahl: '$CT_CORES' (1–64 erwartet)"
    fi
    if ! [[ "$CT_MEMORY" =~ ^[0-9]+$ ]] || [[ "$CT_MEMORY" -lt 512 ]]; then
        die "Ungültiger RAM-Wert: '$CT_MEMORY' (MB, mindestens 512)"
    fi
    if ! [[ "$CT_SWAP" =~ ^[0-9]+$ ]]; then
        die "Ungültiger Swap-Wert: '$CT_SWAP' (MB, 0 erlaubt)"
    fi
    if ! [[ "$CT_ROOTFS" =~ ^[0-9]+$ ]] || [[ "$CT_ROOTFS" -lt 8 ]]; then
        die "Ungültige Disk-Größe: '$CT_ROOTFS' (GB, mindestens 8 – Kivitendo braucht TeX Live + PostgreSQL)"
    fi
    if ! [[ "$CT_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
        die "Ungültiger Hostname: '$CT_HOSTNAME' (lowercase a-z, 0-9, '-')"
    fi
    if [[ -n "$CT_ID" ]] && { ! [[ "$CT_ID" =~ ^[0-9]+$ ]] || [[ "$CT_ID" -lt 100 ]]; }; then
        die "Ungültige CT-ID: '$CT_ID' (numerisch, ≥ 100)"
    fi
    if ! [[ "$APP_REF" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]]; then
        die "Ungültige App-Version/Ref: '$APP_REF' (z. B. release-4.1.0, master)"
    fi
    if ! [[ "$ADMIN_USER" =~ ^[A-Za-z0-9._-]{1,32}$ ]]; then
        die "Ungültiger Admin-Benutzer: '$ADMIN_USER' (a-z, A-Z, 0-9, . _ -; max. 32 Zeichen)"
    fi
    local client_name_re='^[A-Za-z0-9._ -]{1,64}$'
    if ! [[ "$CLIENT_NAME" =~ $client_name_re ]]; then
        die "Ungültiger Mandantenname: '$CLIENT_NAME' (Buchstaben, Zahlen, Leerzeichen, . _ -; max. 64 Zeichen)"
    fi
    if $ADMIN_PASSWORD_GIVEN && ! [[ "$ADMIN_PASSWORD" =~ ^[A-Za-z0-9._@-]{6,128}$ ]]; then
        die "Ungültiges Admin-Passwort (6–128 Zeichen: A-Z a-z 0-9 . _ @ -)."
    fi
    if ! [[ "$LOGS_LINES" =~ ^[0-9]+$ ]] || [[ "$LOGS_LINES" -lt 1 || "$LOGS_LINES" -gt 5000 ]]; then
        die "Ungültige Zeilenzahl für --logs: '$LOGS_LINES'"
    fi
    case "${CHART_KEY^^}" in
        SKR03) CHART="Germany-DATEV-SKR03EU"; CHART_KEY="SKR03" ;;
        SKR04) CHART="Germany-DATEV-SKR04EU"; CHART_KEY="SKR04" ;;
        *) die "Unbekannter Kontenrahmen: '$CHART_KEY' (erlaubt: SKR03, SKR04)" ;;
    esac
    if [[ "$CT_IP" != "dhcp" ]] && ! valid_cidr "$CT_IP"; then
        die "Ungültige IP: '$CT_IP' (dhcp oder CIDR wie 192.168.178.50/24 erwartet)"
    fi
    if [[ -n "$CT_GATEWAY" ]] && ! valid_ipv4 "$CT_GATEWAY"; then
        die "Ungültiges Gateway: '$CT_GATEWAY' (IPv4 wie 192.168.178.1 erwartet)"
    fi
    if [[ -n "$CT_GATEWAY" && "$CT_IP" == "dhcp" ]]; then
        die "--gateway geht nur zusammen mit einer statischen --ip (z. B. --ip 192.168.178.50/24)."
    fi
}

print_help() {
    cat <<'EOF'
🧾 Kivitendo – Proxmox-Installer (deutsches Open-Source-Web-ERP/Rechnungsbuchhaltung)

Installation:   bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/KiviTendoServer/main/install/kivitendo.sh)"

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 215):
  --id ID              Container-ID (Default: nächste freie ID via pvesh)
  --hostname NAME      Container-Hostname (Default: kivitendo)
  --storage NAME       Storage für rootfs (Default: automatisch – Thin-Pool vor dir)
  --rootfs GB, --disk GB  Disk-Größe (Default: 16 – Debian + TeX Live + PostgreSQL)
  --cores N            vCPUs (Default: 2)
  --memory MB          RAM (Default: 4096)
  --swap MB            Swap (Default: 1024)
  --bridge BR          Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR            Statt DHCP, z. B. 192.168.178.50/24 (+ --gateway 192.168.178.1)
  --gateway GW         Gateway für statische IP
  --password PW        Root-Passwort des Containers (Default: automatisch generiert)
  --sshkey PFAD|URL    Public-Key-Datei oder URL – SSH-Key-Login als root im CT
  --port PORT          Web-UI-Port im Container (Default: 8080)
  --app-version REF    Kivitendo-Tag/Branch/Commit (Default: release-4.1.0)
  --chart SKR03|SKR04  Kontenrahmen für den Mandanten (Default: SKR03)
  --admin-user NAME    App-Benutzer + Admin-Bereich (Default: admin)
  --admin-password PW  Passwort für Admin-Bereich/App-Login (Default: generiert;
                       bei --update setzt eine Angabe das Passwort neu)
  --client-name NAME   Name des Mandanten (Default: Kivitendo; später änderbar)
  --force              Vorhandenen Container mit gleichem Hostname ersetzen (löscht Daten!)
  --yes / -y / --non-interactive  Rückfragen überspringen
  --update             Kivitendo im bestehenden Container aktualisieren
                       (Code-Update + automatische DB-Upgrades; Daten bleiben erhalten)
  --uninstall          Container stoppen und löschen (fragt nach, außer --yes)
  --status             Status, URL, Version und Zugangsdaten anzeigen
  --backup [DATEI]     Backup ziehen (pg_dump beider DBs + Konfiguration/Dokumente)
  --logs [N]           Letzte N Log-Zeilen (Apache, PostgreSQL, Task-Server, Setup)
  --debug              Vollständiges bash -x-Trace

Env-Variablen für Automatisierung (mit --non-interactive):
  KIVI_CT_ID, KIVI_PORT, KIVI_ADMIN_PASSWORD

Modus:  Install (Default) / --update / --uninstall / --status / --backup / --logs
EOF
}

# ── In-Container-Setup-Script (idempotent) ─────────────────────────────────
# QUOTETER Heredoc ('INNEREOF') – nichts wird vom HOST expandiert; alle Werte
# kommen als Umgebungsvariablen via `pct exec -- env ...`.
write_inner_script() {
    cat > "$TMP_DIR/setup-inner.sh" <<'INNEREOF'
#!/usr/bin/env bash
# =============================================================================
# Kivitendo In-Container-Setup (idempotent – safe für Update & Re-Run)
# env: KIVI_PORT, KIVI_REF, KIVI_REPO_URL, KIVI_ADMIN_USER, KIVI_CLIENT_NAME,
#      KIVI_CHART, KIVI_RESET_PASSWORD, KIVI_ADMIN_PASSWORD, KIVI_DB_PASSWORD,
#      KIVI_HOST_DNS
# =============================================================================
set -Eeuo pipefail
trap 'echo "✘ Setup-Fehler: exit $? in Zeile $LINENO: $BASH_COMMAND" >&2' ERR
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C
umask 022

die(){ echo "✘ $1" >&2; exit 1; }
log(){ echo ">>> $*"; }

APP_DIR=/var/www/kivitendo-erp
ENV_FILE=/etc/kivitendo/install.env

: "${KIVI_PORT:?KIVI_PORT fehlt}"
: "${KIVI_REF:?KIVI_REF fehlt}"
: "${KIVI_REPO_URL:?KIVI_REPO_URL fehlt}"
[[ "$KIVI_PORT" =~ ^[0-9]+$ && "$KIVI_PORT" -ge 1 && "$KIVI_PORT" -le 65535 ]] || die "Ungültiger Port: $KIVI_PORT"
KIVI_ADMIN_USER="${KIVI_ADMIN_USER:-admin}"
KIVI_CLIENT_NAME="${KIVI_CLIENT_NAME:-Kivitendo}"
KIVI_CHART="${KIVI_CHART:-Germany-DATEV-SKR03EU}"

# Bestehende Zugangsdaten/Setup-Werte übernehmen (Update / Re-Run)
# shellcheck disable=SC2034  # werden aus install.env gesourct und unten verwendet
STORED_PORT="" STORED_REF="" STORED_CHART="" STORED_ADMIN_USER="" STORED_CLIENT_NAME=""
STORED_ADMIN_PASSWORD="" STORED_DB_PASSWORD=""
if [ -f "$ENV_FILE" ]; then
    # shellcheck disable=SC1090
    . "$ENV_FILE"
fi

DB_PASSWORD="${STORED_DB_PASSWORD:-${KIVI_DB_PASSWORD:-}}"
RESET_PASSWORD=0
if [ "${KIVI_RESET_PASSWORD:-0}" = "1" ] && [ -n "${KIVI_ADMIN_PASSWORD:-}" ]; then
    ADMIN_PASSWORD="$KIVI_ADMIN_PASSWORD"
    RESET_PASSWORD=1
else
    ADMIN_PASSWORD="${STORED_ADMIN_PASSWORD:-${KIVI_ADMIN_PASSWORD:-}}"
fi
[ -n "$DB_PASSWORD" ] || die "DB-Passwort fehlt (weder gespeichert noch übergeben)."
[ -n "$ADMIN_PASSWORD" ] || die "Admin-Passwort fehlt (weder gespeichert noch übergeben)."
[[ "$DB_PASSWORD" =~ ^[A-Za-z0-9]+$ ]] || die "DB-Passwort enthält unerlaubte Zeichen."

mkdir -p /etc/kivitendo
( umask 077; cat > "$ENV_FILE" <<ENVEOF
STORED_PORT='${KIVI_PORT}'
STORED_REF='${KIVI_REF}'
STORED_CHART='${KIVI_CHART}'
STORED_ADMIN_USER='${KIVI_ADMIN_USER}'
STORED_CLIENT_NAME='${KIVI_CLIENT_NAME}'
STORED_ADMIN_PASSWORD='${ADMIN_PASSWORD}'
STORED_DB_PASSWORD='${DB_PASSWORD}'
ENVEOF
)
chmod 600 "$ENV_FILE"

if [ -n "${KIVI_HOST_DNS:-}" ]; then
    log "DNS festschreiben (DHCP-DNS nicht überschreiben) ..."
    mkdir -p /etc/dhcp/dhclient-enter-hooks.d
    printf '# KiviTendoServer: resolv.conf nicht von DHCP überschreiben lassen\nmake_resolv_conf() { :; }\n' > /etc/dhcp/dhclient-enter-hooks.d/no-dns
    printf 'nameserver %s\nnameserver 1.1.1.1\nnameserver 9.9.9.9\n' "$KIVI_HOST_DNS" > /etc/resolv.conf
fi

log "Pakete installieren (Apache/FCGI, PostgreSQL, Perl-Module, TeX Live) ..."
apt-get update -qq -o Acquire::Retries=3
apt-get install -y -qq --no-install-recommends -o Acquire::Retries=3 \
    apache2 \
    ca-certificates \
    curl \
    git \
    ghostscript \
    latexmk \
    libalgorithm-checkdigits-perl \
    libapache2-mod-fcgid \
    libarchive-zip-perl \
    libauthen-sasl-perl \
    libcam-pdf-perl \
    libcgi-pm-perl \
    libclone-perl \
    libconfig-std-perl \
    libcrypt-pbkdf2-perl \
    libcryptx-perl \
    libdaemon-generic-perl \
    libdatetime-event-cron-perl \
    libdatetime-perl \
    libdatetime-set-perl \
    libdbd-pg-perl \
    libdbi-perl \
    libemail-address-perl \
    libemail-mime-perl \
    libencode-imaputf7-perl \
    libexception-class-perl \
    libfcgi-perl \
    libfile-copy-recursive-perl \
    libfile-flock-perl \
    libfile-mimeinfo-perl \
    libfile-slurp-perl \
    libgd-gd2-perl \
    libhtml-restrict-perl \
    libimage-info-perl \
    libimager-perl \
    libimager-qrcode-perl \
    libipc-run-perl \
    libjson-perl \
    liblist-moreutils-perl \
    liblist-utilsby-perl \
    libmail-imapclient-perl \
    libmath-round-perl \
    libnet-smtp-ssl-perl \
    libnet-sslglue-perl \
    libparams-validate-perl \
    libpbkdf2-tiny-perl \
    libpdf-api2-perl \
    libregexp-ipv6-perl \
    librest-client-perl \
    librose-db-object-perl \
    librose-db-perl \
    librose-object-perl \
    libset-infinite-perl \
    libsort-naturally-perl \
    libstring-shellquote-perl \
    libtemplate-perl \
    libtext-csv-xs-perl \
    libtext-iconv-perl \
    libtext-unidecode-perl \
    libtry-tiny-perl \
    liburi-perl \
    libuuid-tiny-perl \
    libwww-perl \
    libxml-libxml-perl \
    libxml-writer-perl \
    libyaml-perl \
    openssl \
    poppler-utils \
    postgresql \
    postgresql-contrib \
    python3-passlib \
    ssl-cert \
    texlive-binaries \
    texlive-fonts-recommended \
    texlive-lang-german \
    texlive-lang-greek \
    texlive-latex-extra \
    texlive-latex-recommended \
    texlive-luatex \
    texlive-plain-generic
apt-get clean
echo "    Paketinstallation abgeschlossen."

log "PostgreSQL starten und Datenbanken vorbereiten ..."
systemctl enable --now postgresql >/dev/null 2>&1 || systemctl start postgresql

runuser -u postgres -- psql -v ON_ERROR_STOP=1 -q -c "DO \$\$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'kivitendo') THEN
    CREATE ROLE kivitendo LOGIN CREATEDB PASSWORD '${DB_PASSWORD}';
  ELSE
    ALTER ROLE kivitendo WITH LOGIN CREATEDB PASSWORD '${DB_PASSWORD}';
  END IF;
END
\$\$;" || die "PostgreSQL-Rolle 'kivitendo' konnte nicht angelegt/aktualisiert werden."

ensure_db() {
    local db="$1" exists=""
    exists=$(runuser -u postgres -- psql -tAc "SELECT 1 FROM pg_database WHERE datname='${db}'" 2>/dev/null | tr -d '[:space:]' || true)
    if [ "$exists" != "1" ]; then
        log "Datenbank ${db} anlegen ..."
        runuser -u postgres -- createdb -O kivitendo -E UTF8 -T template0 "$db" 2>/tmp/createdb.err \
            || runuser -u postgres -- createdb -O kivitendo -E UTF8 -T template0 --lc-collate=C.UTF-8 --lc-ctype=C.UTF-8 "$db" \
            || die "Datenbank ${db} konnte nicht angelegt werden: $(cat /tmp/createdb.err 2>/dev/null)"
    fi
}
ensure_db kivitendo_auth
ensure_db kivitendo

if runuser -u postgres -- psql -v ON_ERROR_STOP=1 -q -d kivitendo -c 'CREATE EXTENSION IF NOT EXISTS pg_trgm;' >/dev/null 2>&1 \
   && [ "$(runuser -u postgres -- psql -d kivitendo -tAc "SELECT 1 FROM pg_extension WHERE extname='pg_trgm'" 2>/dev/null | tr -d '[:space:]')" = "1" ]; then
    log "PostgreSQL-Extension pg_trgm aktiv."
    SUPERUSER_UPGRADES_READY=1
else
    die "pg_trgm-Extension konnte nicht angelegt werden (kritisch für Kivitendo-Upgrades)."
fi

log "Kivitendo-Quellcode (${KIVI_REF}) nach ${APP_DIR} laden ..."
mkdir -p "$APP_DIR"
if [ ! -d "$APP_DIR/.git" ]; then
    git -C "$APP_DIR" init -q
fi
git -C "$APP_DIR" remote get-url origin >/dev/null 2>&1 || git -C "$APP_DIR" remote add origin "$KIVI_REPO_URL"
git -C "$APP_DIR" remote set-url origin "$KIVI_REPO_URL"
# depth 2: login.pl (SL::Git) fragt HEAD~1..HEAD ab und braucht den Vorgänger.
if git -C "$APP_DIR" fetch -q --depth 2 origin "$KIVI_REF" 2>/dev/null; then
    :
elif git -C "$APP_DIR" fetch -q --depth 2 origin "refs/tags/$KIVI_REF" 2>/dev/null; then
    :
elif git -C "$APP_DIR" fetch -q --depth 2 origin "refs/heads/$KIVI_REF" 2>/dev/null; then
    :
else
    die "Kivitendo-Ref '${KIVI_REF}' konnte nicht von ${KIVI_REPO_URL} geladen werden. Prüfe --app-version (z. B. release-4.1.0)."
fi
git -C "$APP_DIR" checkout -q --force FETCH_HEAD
if [ ! -f "$APP_DIR/VERSION" ] || [ ! -f "$APP_DIR/fcgi/dispatcher.fcgi" ]; then
    die "Kivitendo-Checkout unvollständig (VERSION oder fcgi/dispatcher.fcgi fehlt)."
fi
# login.pl (SL::Git) liest die Git-Historie als www-data. Der Code bleibt
# root-owned; safe.directory systemweit setzen, sonst landet "dubious ownership"
# im Apache-Log.
if ! git config --system --get-all safe.directory 2>/dev/null | grep -qxF "$APP_DIR"; then
    git config --system --add safe.directory "$APP_DIR" 2>/dev/null || true
fi

CONF="$APP_DIR/config/kivitendo.conf"
if [ ! -f "$CONF" ]; then
    log "kivitendo.conf anlegen ..."
    mkdir -p "$APP_DIR/config"
    cat > "$CONF" <<CONFEOF
[authentication]
admin_password = ${ADMIN_PASSWORD}
module = DB
cookie_name = kivitendo_session_id
session_timeout = 480

[authentication/database]
host = 127.0.0.1
port = 5432
db = kivitendo_auth
user = kivitendo
password = ${DB_PASSWORD}

[system]
language = de
stylesheet = design40
default_manager = german

[paths]
userspath = users
spool = spool
templates = templates
document_path = ${APP_DIR}/kivi_documents

[mail_delivery]
method =

[print_templates]
latex = 1
excel = 0
opendocument = 0
CONFEOF
    chown www-data:www-data "$CONF"
    chmod 0640 "$CONF"
else
    log "kivitendo.conf vorhanden – bleibt erhalten."
    chown www-data:www-data "$CONF" 2>/dev/null || true
    chmod 0640 "$CONF" 2>/dev/null || true
fi

log "Verzeichnisse und Rechte vorbereiten ..."
mkdir -p "$APP_DIR/users" "$APP_DIR/spool" "$APP_DIR/templates" "$APP_DIR/webdav/links" "$APP_DIR/kivi_documents"
chown -R www-data:www-data "$APP_DIR/users" "$APP_DIR/spool" "$APP_DIR/templates" "$APP_DIR/webdav" "$APP_DIR/kivi_documents"
chmod 0750 "$APP_DIR/kivi_documents"

log "Apache konfigurieren (Port ${KIVI_PORT}) ..."
a2enmod fcgid headers >/dev/null
a2dissite default-ssl >/dev/null 2>&1 || true
printf 'ServerName localhost\n' > /etc/apache2/conf-available/servername.conf
a2enconf servername >/dev/null 2>&1 || true
printf 'Listen %s\n' "$KIVI_PORT" > /etc/apache2/ports.conf
cat > /etc/apache2/sites-available/000-default.conf <<'VHOSTEOF'
<VirtualHost *:__PORT__>
    ServerName localhost
    ServerAdmin webmaster@localhost
    DocumentRoot /var/www/html

    <Directory /var/www/html>
        Options -Indexes +FollowSymLinks
        AllowOverride None
        Require all granted
        DirectoryIndex index.html
    </Directory>

    AddHandler fcgid-script .fpl
    FcgidMaxRequestLen 104857600
    FcgidIOTimeout 32000

    AliasMatch ^/kivitendo-erp/[^/]+\.pl$ /var/www/kivitendo-erp/fcgi/dispatcher.fcgi
    Alias       /kivitendo-erp            /var/www/kivitendo-erp/public

    <Directory "/var/www/kivitendo-erp/fcgi">
        Options +ExecCGI
        Require all granted
    </Directory>

    <Directory "/var/www/kivitendo-erp/public">
        Options -ExecCGI +FollowSymlinks
        Require all granted
    </Directory>

    ErrorLog ${APACHE_LOG_DIR}/error.log
    CustomLog ${APACHE_LOG_DIR}/access.log combined
</VirtualHost>
VHOSTEOF
sed -i "s/__PORT__/${KIVI_PORT}/g" /etc/apache2/sites-available/000-default.conf
mkdir -p /var/www/html
cat > /var/www/html/index.html <<'HTMLEOF'
<!doctype html>
<html lang="de">
<head>
  <meta charset="utf-8">
  <meta http-equiv="refresh" content="0; url=/kivitendo-erp/">
  <title>Kivitendo</title>
</head>
<body>
  <p><a href="/kivitendo-erp/">Kivitendo öffnen</a></p>
</body>
</html>
HTMLEOF
a2ensite 000-default >/dev/null
apache2ctl configtest

log "Datenbank einrichten / aktualisieren (Auth-DB, Mandant, Admin-Benutzer) ..."
install -m 0755 -o root -g root /root/kivitendo-bootstrap.pl "$APP_DIR/scripts/kivitendo-installer-bootstrap.pl"
cd "$APP_DIR"
runuser -u www-data -- env \
    KIVI_ADMIN_USER="$KIVI_ADMIN_USER" \
    KIVI_ADMIN_PASSWORD="$ADMIN_PASSWORD" \
    KIVI_CLIENT_NAME="$KIVI_CLIENT_NAME" \
    KIVI_CHART="$KIVI_CHART" \
    KIVI_DATASET_DB="kivitendo" \
    KIVI_RESET_PASSWORD="$RESET_PASSWORD" \
    KIVI_SUPERUSER_UPGRADES_READY="$SUPERUSER_UPGRADES_READY" \
    perl "$APP_DIR/scripts/kivitendo-installer-bootstrap.pl"

log "Task-Server-Unit installieren und starten ..."
install -m 0644 -o root -g root /root/kivitendo-task-server.service /etc/systemd/system/kivitendo-task-server.service
systemctl daemon-reload
systemctl enable kivitendo-task-server >/dev/null 2>&1 || true
systemctl restart kivitendo-task-server

log "Apache (neu) starten ..."
systemctl enable apache2 >/dev/null 2>&1 || true
systemctl restart apache2

log "Warte auf Kivitendo-Web-UI (Port ${KIVI_PORT}) ..."
BASE="http://127.0.0.1:${KIVI_PORT}/kivitendo-erp"
LOGIN_URL="${BASE}/controller.pl?action=LoginScreen/user_login"
ADMIN_URL="${BASE}/admin.pl"
LOGIN_OK=0
code=""
for _ in $(seq 1 30); do
    code=$(curl -sSL -o /tmp/kivi-login.html -w '%{http_code}' --max-time 5 "$LOGIN_URL" || true)
    if [ "$code" = "200" ] && grep -qi 'kivitendo' /tmp/kivi-login.html; then
        LOGIN_OK=1
        break
    fi
    sleep 1
done
if [ "$LOGIN_OK" != "1" ]; then
    die "Login-Seite antwortet nicht (HTTP ${code:-000}) auf $LOGIN_URL
  Debug: tail -n 40 /var/log/apache2/error.log; journalctl -u apache2 -n 30"
fi
echo "    ✔ Login-Seite: HTTP 200"

ADMIN_OK=0
for _ in $(seq 1 10); do
    code=$(curl -sSL -o /tmp/kivi-admin.html -w '%{http_code}' --max-time 5 "$ADMIN_URL" || true)
    if [ "$code" = "200" ] && grep -qi 'admin_password\|administration' /tmp/kivi-admin.html; then
        ADMIN_OK=1
        break
    fi
    sleep 1
done
if [ "$ADMIN_OK" != "1" ]; then
    die "Admin-Seite antwortet nicht (HTTP ${code:-000}) auf $ADMIN_URL
  Debug: tail -n 40 /var/log/apache2/error.log"
fi
echo "    ✔ Admin-Seite: HTTP 200"

CLIENT_ID=$(runuser -u postgres -- psql -d kivitendo_auth -tAc "SELECT id FROM auth.clients WHERE is_default LIMIT 1" | tr -d '[:space:]')
[ -n "$CLIENT_ID" ] || die "Kein Standard-Mandant in kivitendo_auth gefunden."

rm -f /tmp/kivi.cookies /tmp/kivi-login-post.html
curl -s -c /tmp/kivi.cookies -o /dev/null --max-time 5 "$LOGIN_URL" || true
# Browser-konformer POST (action im Body) + Redirects folgen und die
# eingeloggte Startseite (Titel "kivitendo - <user> - <version>") prüfen.
# Ein reiner 302-Check wäre zu schwach: auch ein fehlgeschlagener Login
# kann über login.pl?action=company_logo umleiten.
login_code=$(curl -s -L -b /tmp/kivi.cookies -c /tmp/kivi.cookies -o /tmp/kivi-login-post.html -w '%{http_code}' --max-time 15 \
    --data-urlencode 'action=LoginScreen/login' \
    --data-urlencode "{AUTH}login=${KIVI_ADMIN_USER}" \
    --data-urlencode "{AUTH}password=${ADMIN_PASSWORD}" \
    --data-urlencode "{AUTH}client_id=${CLIENT_ID}" \
    "${BASE}/controller.pl" || true)
if [ "$login_code" = "200" ] && grep -qF "kivitendo - ${KIVI_ADMIN_USER} -" /tmp/kivi-login-post.html; then
    echo "    ✔ Login-Test mit Benutzer '${KIVI_ADMIN_USER}' erfolgreich (eingeloggt, HTTP 200)"
else
    echo "    ✘ Login-Test fehlgeschlagen (HTTP ${login_code}); Antwortauszug:" >&2
    head -c 800 /tmp/kivi-login-post.html >&2 2>/dev/null || true
    echo >&2
    die "Login mit Benutzer '${KIVI_ADMIN_USER}' und gesetztem Passwort funktioniert nicht."
fi
rm -f /tmp/kivi.cookies /tmp/kivi-login.html /tmp/kivi-admin.html /tmp/kivi-login-post.html

rm -f /root/setup-inner.sh /root/kivitendo-bootstrap.pl /root/kivitendo-task-server.service
log "Setup abgeschlossen."
INNEREOF
}

write_bootstrap_script() {
    cat > "$TMP_DIR/kivitendo-bootstrap.pl" <<'BOOTSTRAPEOF'
#!/usr/bin/perl
# =============================================================================
#  KiviTendoServer – Datenbank-Bootstrap (Auth-DB, Mandant, Admin-Benutzer)
#
#  Läuft im Container als www-data aus /var/www/kivitendo-erp/scripts/.
#  Idempotent – auch für --update geeignet:
#    1. Auth-Datenbank (kivitendo_auth): Schema anlegen + offene Upgrades
#    2. Mandanten-Datenbank (kivitendo): Basisschema + Kontenrahmen + Upgrades
#    3. Mandant, Admin-Benutzer, Gruppe "Vollzugriff", Rechte, Employee
#  Das Admin-Passwort wird nur bei Neuanlage gesetzt (oder mit
#  KIVI_RESET_PASSWORD=1). Die Logik folgt dem offiziellen Test-Setup aus
#  t/000setup_database.t (Reihenfolge: Auth-Schema -> Auth-Upgrades ->
#  Basisschema -> Mandant/User -> Datenbank-Upgrades -> Feature-Defaults).
# =============================================================================
use strict;
use warnings;
no warnings 'once';
use utf8;

BEGIN {
  use FindBin;
  unshift(@INC, $FindBin::Bin . '/../modules/override');
  push   (@INC, $FindBin::Bin . '/..');
  push   (@INC, $FindBin::Bin . '/../modules/fallback');
}

use CGI qw(-no_xhtml);
use DBI;
use SL::Auth;
use SL::Auth::Password;
use SL::DBConnect;
use SL::DBUpgrade2;
use SL::Form;
use SL::InstanceConfiguration;
use SL::Layout::None;
use SL::Locale;
use SL::LXDebug;
use SL::LxOfficeConf;
use SL::Request;

binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');
$| = 1;

my $admin_login    = $ENV{KIVI_ADMIN_USER} || 'admin';
my $admin_password = defined $ENV{KIVI_ADMIN_PASSWORD} ? $ENV{KIVI_ADMIN_PASSWORD} : '';
my $client_name    = $ENV{KIVI_CLIENT_NAME} || 'Kivitendo';
my $chart          = $ENV{KIVI_CHART} || 'Germany-DATEV-SKR03EU';
my $dataset_db     = $ENV{KIVI_DATASET_DB} || 'kivitendo';
my $reset_password = ($ENV{KIVI_RESET_PASSWORD} || '') eq '1';
my $superuser_ok   = ($ENV{KIVI_SUPERUSER_UPGRADES_READY} || '') eq '1';

sub info_msg { print "==> $_[0]\n"; }
sub die_msg  { print STDERR "FEHLER: $_[0]\n"; exit 1; }

# Im Anwendungsverzeichnis arbeiten (relative Pfade wie sql/lx-office.sql,
# config/kivitendo.conf, VERSION werden von Kivitendo relativ zum CWD erwartet).
chdir("$FindBin::Bin/..") or die_msg("chdir ins Kivitendo-Verzeichnis fehlgeschlagen: $!");

SL::LxOfficeConf->read;

my $db_cfg = $::lx_office_conf{'authentication/database'} || {};
die_msg("config/kivitendo.conf: Abschnitt [authentication/database] fehlt")
  unless $db_cfg->{db} && $db_cfg->{user};

my $db_host     = $db_cfg->{host} || '127.0.0.1';
my $db_port     = $db_cfg->{port} || 5432;
my $db_user     = $db_cfg->{user};
my $db_password = defined $db_cfg->{password} ? $db_cfg->{password} : '';
my $auth_db     = $db_cfg->{db};

my $chart_file = "sql/${chart}-chart.sql";
die_msg("Unbekannter Kontenrahmen '$chart' ($chart_file fehlt)") unless -f $chart_file;

package main;

$::lxdebug = LXDebug->new(target => LXDebug::STDERR_TARGET);
$::lxdebug->disable_sub_tracing;
$::locale        = Locale->new('de');
$::form          = Form->new('');
$::form->{login} = $admin_login;
$::form->{defaultcurrency} = 'EUR';
$::request       = SL::Request->new(
  cgi    => CGI->new({}),
  layout => SL::Layout::None->new,
);
$::auth          = SL::Auth->new;
$::instance_conf = SL::InstanceConfiguration->new;

# ---------------------------------------------------------------------------
# 1) Auth-Datenbank: Schema + Upgrades
# ---------------------------------------------------------------------------
my $auth_dbh = $::auth->dbconnect(1);
die_msg("Keine Verbindung zur Auth-Datenbank '$auth_db' ($db_host:$db_port): " . ($DBI::errstr // 'unbekannt'))
  unless $auth_dbh;

my ($auth_ready) = $auth_dbh->selectrow_array(q{
  SELECT COUNT(*) FROM information_schema.tables
  WHERE table_schema = 'auth' AND table_name = 'user'
});

if (!$auth_ready) {
  info_msg("Lege Auth-Schema in '$auth_db' an (sql/auth_db.sql) ...");
  my $updater = SL::DBUpgrade2->new(form => $::form, return_on_error => 1, auth => 1);
  my $err = $updater->process_query($auth_dbh, 'sql/auth_db.sql');
  die_msg("Auth-Schema (sql/auth_db.sql) fehlgeschlagen: $err") if $err;
}

info_msg("Wende Auth-Datenbank-Upgrades an ...");
my $auth_upgrader = SL::DBUpgrade2->new(form => $::form, return_on_error => 1, auth => 1, silent => 1);
$auth_upgrader->parse_dbupdate_controls;
my @auth_pending = $auth_upgrader->unapplied_upgrade_scripts($auth_dbh);
for my $control (@auth_pending) {
  info_msg("  Auth-Upgrade: $control->{file}");
  my $err = $auth_upgrader->process_file($auth_dbh, "sql/Pg-upgrade2-auth/$control->{file}", $control);
  die_msg("Auth-Upgrade $control->{file} fehlgeschlagen: $err") if $err;
}
my @auth_left = $auth_upgrader->unapplied_upgrade_scripts($auth_dbh);
die_msg("Auth-Upgrades nicht vollständig angewendet: " . join(', ', map { $_->{file} } @auth_left)) if @auth_left;

# ---------------------------------------------------------------------------
# 2) Mandanten-Datenbank: Basisschema + Kontenrahmen
# ---------------------------------------------------------------------------
my $dsn = "dbi:Pg:dbname=$dataset_db;host=$db_host;port=$db_port";
my $dbh = SL::DBConnect->connect($dsn, $db_user, $db_password, SL::DBConnect->get_options());
die_msg("Keine Verbindung zur Mandanten-Datenbank '$dataset_db' ($db_host:$db_port): " . ($DBI::errstr // 'unbekannt'))
  unless $dbh;

my ($dataset_ready) = $dbh->selectrow_array(q{
  SELECT COUNT(*) FROM information_schema.tables
  WHERE table_schema = 'public' AND table_name = 'defaults'
});

if (!$dataset_ready) {
  info_msg("Lege Basisschema in '$dataset_db' an (sql/lx-office.sql) ...");
  my $updater = SL::DBUpgrade2->new(form => $::form, return_on_error => 1, silent => 1);
  my $err = $updater->process_query($dbh, 'sql/lx-office.sql');
  die_msg("Basisschema (sql/lx-office.sql) fehlgeschlagen: $err") if $err;

  info_msg("Importiere Kontenrahmen '$chart' ...");
  $err = $updater->process_query($dbh, $chart_file);
  die_msg("Kontenrahmen '$chart' ($chart_file) fehlgeschlagen: $err") if $err;

  $dbh->do(q{
    UPDATE defaults
       SET coa = ?, accounting_method = 'cash', profit_determination = 'income',
           inventory_system = 'periodic', curr = 'EUR'
  }, undef, $chart) or die_msg("defaults-Initialisierung fehlgeschlagen: " . $dbh->errstr);
}

my ($has_schema_info) = $dbh->selectrow_array(q{
  SELECT COUNT(*) FROM information_schema.tables
  WHERE table_schema = 'public' AND table_name = 'schema_info'
});
if (!$has_schema_info) {
  $dbh->do(q{
    CREATE TABLE schema_info (
      tag   text,
      login text,
      itime timestamp DEFAULT now(),
      PRIMARY KEY (tag)
    )
  }) or die_msg("schema_info konnte nicht angelegt werden: " . $dbh->errstr);
}

# ---------------------------------------------------------------------------
# 3) Mandant, Admin-Benutzer, Gruppe, Rechte (in der Auth-DB)
# ---------------------------------------------------------------------------
my ($client_id) = $auth_dbh->selectrow_array(
  q{SELECT id FROM auth.clients WHERE dbhost = ? AND dbport = ? AND dbname = ?},
  undef, $db_host, $db_port, $dataset_db
);

if (!$client_id) {
  ($client_id) = $auth_dbh->selectrow_array(
    q{INSERT INTO auth.clients (name, dbhost, dbport, dbname, dbuser, dbpasswd, is_default)
      VALUES (?, ?, ?, ?, ?, ?, TRUE) RETURNING id},
    undef, $client_name, $db_host, $db_port, $dataset_db, $db_user, $db_password
  );
  die_msg("Mandant konnte nicht angelegt werden: " . ($auth_dbh->errstr // 'keine ID')) unless $client_id;
  info_msg("Mandant '$client_name' angelegt (ID $client_id).");
} else {
  my ($old_name) = $auth_dbh->selectrow_array(q{SELECT name FROM auth.clients WHERE id = ?}, undef, $client_id);
  if (defined $old_name && $old_name ne $client_name) {
    my $renamed = eval { $auth_dbh->do(q{UPDATE auth.clients SET name = ? WHERE id = ?}, undef, $client_name, $client_id); 1 };
    info_msg($renamed ? "Mandantenname auf '$client_name' aktualisiert." : "Hinweis: Mandantenname konnte nicht auf '$client_name' geändert werden (evtl. bereits vergeben).");
  }
}

my ($default_client) = $auth_dbh->selectrow_array(q{SELECT id FROM auth.clients WHERE is_default = TRUE LIMIT 1});
if (!$default_client) {
  $auth_dbh->do(q{UPDATE auth.clients SET is_default = TRUE WHERE id = ?}, undef, $client_id)
    or die_msg("Mandant konnte nicht als Standard gesetzt werden: " . $auth_dbh->errstr);
}

my ($user_id) = $auth_dbh->selectrow_array(q{SELECT id FROM auth."user" WHERE login = ?}, undef, $admin_login);
if (!$user_id) {
  die_msg("Kein Admin-Passwort übergeben (KIVI_ADMIN_PASSWORD ist leer).") unless length $admin_password;
  my $hash = SL::Auth::Password->hash(login => $admin_login, password => $admin_password);
  ($user_id) = $auth_dbh->selectrow_array(
    q{INSERT INTO auth."user" (login, password) VALUES (?, ?) RETURNING id},
    undef, $admin_login, $hash
  );
  die_msg("Admin-Benutzer konnte nicht angelegt werden: " . ($auth_dbh->errstr // 'keine ID')) unless $user_id;
  info_msg("Admin-Benutzer '$admin_login' angelegt (ID $user_id).");
} elsif ($reset_password) {
  die_msg("Kein neues Admin-Passwort übergeben (KIVI_ADMIN_PASSWORD ist leer).") unless length $admin_password;
  my $hash = SL::Auth::Password->hash(login => $admin_login, password => $admin_password);
  $auth_dbh->do(q{UPDATE auth."user" SET password = ? WHERE id = ?}, undef, $hash, $user_id)
    or die_msg("Admin-Passwort konnte nicht geändert werden: " . $auth_dbh->errstr);
  info_msg("Admin-Passwort für '$admin_login' zurückgesetzt.");
}

my ($group_id) = $auth_dbh->selectrow_array(q{SELECT id FROM auth."group" WHERE name = ?}, undef, 'Vollzugriff');
if (!$group_id) {
  ($group_id) = $auth_dbh->selectrow_array(
    q{INSERT INTO auth."group" (name, description) VALUES (?, ?) RETURNING id},
    undef, 'Vollzugriff', 'Vollzugriff (alle Rechte)'
  );
  die_msg("Gruppe konnte nicht angelegt werden: " . ($auth_dbh->errstr // 'keine ID')) unless $group_id;
  info_msg("Gruppe 'Vollzugriff' angelegt (ID $group_id).");
}

for my $link (
  [ 'auth.clients_users',  'client_id', 'user_id',  $client_id, $user_id ],
  [ 'auth.clients_groups', 'client_id', 'group_id', $client_id, $group_id ],
  [ 'auth.user_group',     'user_id',   'group_id', $user_id,   $group_id ],
) {
  my ($table, $col1, $col2, $v1, $v2) = @$link;
  my ($exists) = $auth_dbh->selectrow_array(
    "SELECT 1 FROM $table WHERE $col1 = ? AND $col2 = ?", undef, $v1, $v2
  );
  next if $exists;
  $auth_dbh->do("INSERT INTO $table ($col1, $col2) VALUES (?, ?)", undef, $v1, $v2)
    or die_msg("Verknüpfung in $table fehlgeschlagen: " . $auth_dbh->errstr);
}

my @rights = $::auth->all_rights;
my $added_rights = 0;
for my $right (@rights) {
  my ($exists) = $auth_dbh->selectrow_array(
    q{SELECT 1 FROM auth.group_rights WHERE group_id = ? AND "right" = ?},
    undef, $group_id, $right
  );
  next if $exists;
  $auth_dbh->do(
    q{INSERT INTO auth.group_rights (group_id, "right", granted) VALUES (?, ?, TRUE)},
    undef, $group_id, $right
  ) or die_msg("Recht '$right' konnte nicht gesetzt werden: " . $auth_dbh->errstr);
  $added_rights++;
}
info_msg(scalar(@rights) . " Rechte geprüft, $added_rights neu gesetzt.");

my ($cfg_count) = $auth_dbh->selectrow_array(
  q{SELECT COUNT(*) FROM auth.user_config WHERE user_id = ?}, undef, $user_id
);
if (!$cfg_count) {
  my %config = (
    default_printer_id       => '',
    template_format          => '',
    default_media            => '',
    email                    => 'admin@localhost',
    tel                      => '',
    dateformat               => 'dd.mm.yy',
    show_form_details        => '',
    name                     => 'Administrator',
    signature                => '',
    hide_cvar_search_options => '',
    numberformat             => '1.000,00',
    favorites                => '',
    copies                   => '',
    menustyle                => 'v3',
    fax                      => '',
    stylesheet               => 'design40.css',
    mandatory_departments    => 0,
    countrycode              => 'de',
  );
  my $sth = $auth_dbh->prepare(q{INSERT INTO auth.user_config (user_id, cfg_key, cfg_value) VALUES (?, ?, ?)})
    or die_msg("user_config prepare fehlgeschlagen: " . $auth_dbh->errstr);
  for my $key (sort keys %config) {
    $sth->execute($user_id, $key, $config{$key})
      or die_msg("user_config '$key' fehlgeschlagen: " . $sth->errstr);
  }
  $sth->finish;
}

# Task-Server soll Hintergrundjobs für diesen Mandanten ausführen
$auth_dbh->do(
  q{UPDATE auth.clients SET task_server_user_id = ? WHERE id = ? AND task_server_user_id IS NULL},
  undef, $user_id, $client_id
) or die_msg("task_server_user_id konnte nicht gesetzt werden: " . $auth_dbh->errstr);

my $client = $::auth->set_client($client_id);
die_msg("Mandant $client_id konnte nicht geladen werden.") unless $client;

%::myconfig = $::auth->read_user(login => $admin_login);
for my $key (qw(dbhost dbport dbname dbuser dbpasswd)) {
  $::myconfig{$key} = {
    dbhost => $db_host, dbport => $db_port, dbname => $dataset_db,
    dbuser => $db_user, dbpasswd => $db_password,
  }->{$key};
}
$::form->{$_} = $::myconfig{$_} for qw(dbhost dbport dbname dbuser dbpasswd);
$::form->{dbconnect} = $dsn;

my ($emp_id) = $dbh->selectrow_array(q{SELECT id FROM employee WHERE login = ?}, undef, $admin_login);
if (!$emp_id) {
  $dbh->do(q{INSERT INTO employee (login, name) VALUES (?, ?)}, undef, $admin_login, 'Administrator')
    or die_msg("Employee '$admin_login' konnte nicht angelegt werden: " . $dbh->errstr);
}

# ---------------------------------------------------------------------------
# 4) Datenbank-Upgrades der Mandanten-DB
# ---------------------------------------------------------------------------
info_msg("Wende Datenbank-Upgrades auf '$dataset_db' an ...");
my $upgrader = SL::DBUpgrade2->new(form => $::form, return_on_error => 1, silent => 1);
$upgrader->parse_dbupdate_controls;
my @pending = $upgrader->unapplied_upgrade_scripts($dbh);
info_msg(scalar(@pending) . " Upgrade(s) ausstehend.");

for my $control (@pending) {
  if ($control->{superuser_privileges}) {
    if (!$superuser_ok) {
      die_msg("Upgrade $control->{file} benötigt Superuser-Rechte (CREATE EXTENSION) – KIVI_SUPERUSER_UPGRADES_READY ist nicht gesetzt.");
    }
    info_msg("  Upgrade $control->{file}: Extension wurde vorab als postgres angelegt – wird als erledigt markiert.");
    $dbh->do(q{INSERT INTO schema_info (tag, login) VALUES (?, ?)}, undef, $control->{tag}, $admin_login)
      or die_msg("schema_info-Eintrag für $control->{tag} fehlgeschlagen: " . $dbh->errstr);
    next;
  }
  info_msg("  DB-Upgrade: $control->{file}");
  my $err = $upgrader->process_file($dbh, "sql/Pg-upgrade2/$control->{file}", $control);
  die_msg("DB-Upgrade $control->{file} fehlgeschlagen: $err") if $err;
}
my @left = $upgrader->unapplied_upgrade_scripts($dbh);
die_msg("Datenbank-Upgrades nicht vollständig angewendet: " . join(', ', map { $_->{file} } @left)) if @left;

# ---------------------------------------------------------------------------
# 5) Feature-Defaults + Basiswährung (wie SL::User::dbcreate)
# ---------------------------------------------------------------------------
my ($has_currencies) = $dbh->selectrow_array(q{
  SELECT COUNT(*) FROM information_schema.tables
  WHERE table_schema = 'public' AND table_name = 'currencies'
});
if ($has_currencies) {
  my ($eur_id) = $dbh->selectrow_array(q{SELECT id FROM currencies WHERE name = ?}, undef, 'EUR');
  if (!$eur_id) {
    ($eur_id) = $dbh->selectrow_array(q{INSERT INTO currencies (name) VALUES (?) RETURNING id}, undef, 'EUR');
  }
  $dbh->do(q{
    UPDATE defaults
       SET accounting_method = 'cash', profit_determination = 'income',
           inventory_system = 'periodic', precision = 0.01, currency_id = ?,
           feature_balance = TRUE, feature_datev = TRUE, feature_erfolgsrechnung = FALSE,
           feature_eurechnung = TRUE, feature_ustva = TRUE
  }, undef, $eur_id) or die_msg("Feature-Defaults konnten nicht gesetzt werden: " . $dbh->errstr);
} else {
  info_msg("Hinweis: currencies-Tabelle fehlt nach Upgrades – Feature-Defaults nicht gesetzt.");
}


info_msg("Bootstrap fertig: Mandant '$client_name' (ID $client_id), Admin '$admin_login' (ID $user_id), Kontenrahmen $chart.");
exit 0;
BOOTSTRAPEOF
}

write_service_unit() {
    cat > "$TMP_DIR/kivitendo-task-server.service" <<'UNITEOF'
[Unit]
Description=Kivitendo background jobs server
Wants=network-online.target postgresql.service
After=network-online.target postgresql.service

[Service]
Type=forking
User=www-data
Group=www-data
WorkingDirectory=/var/www/kivitendo-erp
ExecStart=/var/www/kivitendo-erp/scripts/task_server.pl start
ExecStop=/var/www/kivitendo-erp/scripts/task_server.pl stop
Restart=always
RestartSec=5
ProtectSystem=full
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
UNITEOF
}

run_inner_setup() {
    local ct_id="$1" reset_flag="${2:-0}"
    header "⚙️  Installiere Kivitendo im Container $ct_id"
    local host_dns=""
    host_dns=$(grep -h '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | grep -v '^127\.' | head -1 || true)
    write_inner_script
    write_bootstrap_script
    write_service_unit
    pct push "$ct_id" "$TMP_DIR/setup-inner.sh" /root/setup-inner.sh
    pct push "$ct_id" "$TMP_DIR/kivitendo-bootstrap.pl" /root/kivitendo-bootstrap.pl
    pct push "$ct_id" "$TMP_DIR/kivitendo-task-server.service" /root/kivitendo-task-server.service

    local env_args=(
        KIVI_PORT="$PORT"
        KIVI_REF="$APP_REF"
        KIVI_REPO_URL="$UPSTREAM_REPO_URL"
        KIVI_ADMIN_USER="$ADMIN_USER"
        KIVI_CLIENT_NAME="$CLIENT_NAME"
        KIVI_CHART="$CHART"
        KIVI_HOST_DNS="${host_dns:-1.1.1.1}"
        KIVI_RESET_PASSWORD="$reset_flag"
    )
    if [[ -n "$ADMIN_PASSWORD" ]]; then
        env_args+=(KIVI_ADMIN_PASSWORD="$ADMIN_PASSWORD")
    fi
    if [[ -n "$DB_PASSWORD_GEN" ]]; then
        env_args+=(KIVI_DB_PASSWORD="$DB_PASSWORD_GEN")
    fi
    # pipefail, damit ein Inner-Crash nicht durch `tee` maskiert wird.
    pct exec "$ct_id" -- env "${env_args[@]}" bash -c 'set -o pipefail; bash /root/setup-inner.sh 2>&1 | tee /var/log/kivitendo-setup.log'
}

# ── Verifikation ───────────────────────────────────────────────────────────
check_http_marker() {
    # URL MARKER – gibt "CODE" zurück, Body wird in $HTTP_BODY abgelegt
    local url="$1" marker="$2" resp=""
    HTTP_BODY=""
    resp=$(curl -sL --max-time 5 -w $'\n%{http_code}' "$url" 2>/dev/null || true)
    HTTP_CODE="${resp##*$'\n'}"
    HTTP_BODY="${resp%$'\n'*}"
    [[ -n "$HTTP_CODE" ]] || HTTP_CODE="000"
    if [[ "$HTTP_CODE" == "200" ]] && grep -qiE -- "$marker" <<< "$HTTP_BODY"; then
        return 0
    fi
    return 1
}

verify_installation() {
    local ct_id="$1" svc tries=0 diag
    header "✅ Verifikation"

    for svc in postgresql apache2 kivitendo-task-server; do
        tries=0
        while true; do
            if pct exec "$ct_id" -- systemctl is-active --quiet "$svc" 2>/dev/null; then
                ok "Service $svc läuft"
                break
            fi
            tries=$((tries + 1))
            if [[ $tries -ge 30 ]]; then
                diag=$(pct exec "$ct_id" -- sh -c '
                    echo "--- systemctl status (Auszug) ---"
                    systemctl status apache2 kivitendo-task-server postgresql --no-pager -l 2>&1 | tail -n 30
                    echo "--- journalctl (letzte 30 Zeilen) ---"
                    journalctl -u apache2 -u kivitendo-task-server -u postgresql --no-pager 2>/dev/null | tail -n 30
                    echo "--- Apache error.log (letzte 20 Zeilen) ---"
                    tail -n 20 /var/log/apache2/error.log 2>/dev/null || true
                    echo "--- Setup-Log (letzte 20 Zeilen) ---"
                    tail -n 20 /var/log/kivitendo-setup.log 2>/dev/null || true
                ' 2>/dev/null || true)
                die "Service $svc läuft nicht.\n${diag}\n  Service manuell prüfen: pct exec $ct_id -- systemctl status $svc --no-pager"
            fi
            sleep 1
        done
    done

    local ct_ip login_url admin_url
    ct_ip=$(get_ct_ip "$ct_id")
    if [[ -z "$ct_ip" ]]; then
        die "Container $ct_id hat keine IP – Netzwerk/Bridge prüfen: pct exec $ct_id -- ip a"
    fi
    login_url="http://${ct_ip}:${PORT}${LOGIN_PATH}"
    admin_url="http://${ct_ip}:${PORT}${ADMIN_PATH}"

    tries=0
    while true; do
        if check_http_marker "$login_url" 'kivitendo'; then
            ok "Login-Seite erreichbar: http://${ct_ip}:${PORT}/kivitendo-erp/ (HTTP 200)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 30 ]]; then
            diag=$(pct exec "$ct_id" -- sh -c '
                echo "--- Listener auf Port '"$PORT"' ---"
                ss -tlnp 2>/dev/null | grep -E "[:.]'"$PORT"'" || echo "  (KEIN Listener auf Port '"$PORT"')"
                echo "--- apache2ctl configtest ---"
                apache2ctl configtest 2>&1 || true
                echo "--- Apache error.log (letzte 20 Zeilen) ---"
                tail -n 20 /var/log/apache2/error.log 2>/dev/null || true
                echo "--- journalctl -u apache2 (letzte 15 Zeilen) ---"
                journalctl -u apache2 --no-pager 2>/dev/null | tail -n 15 || true
            ' 2>/dev/null || true)
            die "Login-Seite antwortet nicht mit Kivitendo-Marker (HTTP ${HTTP_CODE:-000}) auf ${login_url}.
${diag}
  Innerer Login-Test: pct exec $ct_id -- tail -n 40 /var/log/kivitendo-setup.log"
        fi
        sleep 1
    done

    tries=0
    while true; do
        if check_http_marker "$admin_url" 'admin_password|administration'; then
            ok "Admin-Seite erreichbar: http://${ct_ip}:${PORT}/kivitendo-erp/admin.pl (HTTP 200)"
            break
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 15 ]]; then
            die "Admin-Seite antwortet nicht mit erwartetem Marker (HTTP ${HTTP_CODE:-000}) auf ${admin_url}.
  Debug: pct exec $ct_id -- tail -n 40 /var/log/apache2/error.log"
        fi
        sleep 1
    done
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    local ct_id="$1" ct_ip version shown_user shown_pass shown_chart shown_client
    ct_ip=$(get_ct_ip "$ct_id")
    if [[ -z "$ct_ip" ]]; then
        ct_ip="<IP-ADRESSE>"
    fi
    version=$(get_ct_version "$ct_id")
    shown_user=$(get_ct_env "$ct_id" STORED_ADMIN_USER);     [[ -n "$shown_user" ]] || shown_user="$ADMIN_USER"
    shown_pass=$(get_ct_env "$ct_id" STORED_ADMIN_PASSWORD); [[ -n "$shown_pass" ]] || shown_pass="$ADMIN_PASSWORD"
    shown_chart=$(get_ct_env "$ct_id" STORED_CHART);         [[ -n "$shown_chart" ]] || shown_chart="$CHART_KEY"
    shown_client=$(get_ct_env "$ct_id" STORED_CLIENT_NAME);  [[ -n "$shown_client" ]] || shown_client="$CLIENT_NAME"
    case "$shown_chart" in
        Germany-DATEV-SKR03EU) shown_chart="SKR03" ;;
        Germany-DATEV-SKR04EU) shown_chart="SKR04" ;;
    esac

    header "🧾  Kivitendo ist bereit!"

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  🌐 Kivitendo:      http://${ct_ip}:${PORT}/kivitendo-erp/${NC}"
    echo -e "  ${GREEN}  🔐 Admin-Bereich:  http://${ct_ip}:${PORT}/kivitendo-erp/admin.pl${NC}"
    echo -e "  ${GREEN}  👤 App-Login:      Benutzer: ${shown_user} / Passwort: ${shown_pass}${NC}"
    echo -e "  ${GREEN}  🔑 Admin-Passwort: ${shown_pass} (nur für admin.pl)${NC}"
    if [[ -n "$version" ]]; then
        echo -e "  ${GREEN}  📦 Version:        ${version} · Kontenrahmen ${shown_chart} · Mandant ${shown_client}${NC}"
    else
        echo -e "  ${GREEN}  📦 Kontenrahmen:   ${shown_chart} · Mandant ${shown_client}${NC}"
    fi
    echo -e "  ${GREEN}  🐚 Container:      CT ${ct_id} · pct enter ${ct_id}${NC}"
    if [[ -n "$CT_PASSWORD" ]]; then
        echo -e "  ${GREEN}  🔒 Root-PW CT:     ${CT_PASSWORD}${NC}"
    fi
    echo -e "  ${GREEN}  🔧 Installer:      v${INSTALLER_VERSION}${NC}"
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${CYAN}Erste Schritte:${NC}"
    echo "  1. http://${ct_ip}:${PORT}/kivitendo-erp/ öffnen und mit"
    echo "     Benutzer '${shown_user}' / Passwort '${shown_pass}' anmelden."
    echo "  2. Mandant '${shown_client}' öffnen, Firmendaten (Anschrift, Steuernummer,"
    echo "     USt-IdNr., Bankverbindung) unter Einstellungen pflegen."
    echo "  3. Passwort ändern (Admin-Bereich → Benutzer bearbeiten; das Passwort für"
    echo "     admin.pl steht in /etc/kivitendo/install.env – nur für root lesbar)."
    echo "  4. Rechnungen/Belege anlegen; PDF-Vorlagen nutzen TeX Live (LaTeX)."
    echo "     DATEV-Export, UStVA-Werte, ZUGFeRD/XRechnung sind eingebaut."
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:    ${ONE_LINER} --status"
    echo "  Update:    ${ONE_LINER} --update"
    echo "  Backup:    ${ONE_LINER} --backup"
    echo "  Logs:      ${ONE_LINER} --logs 100"
    echo "  Deinstall: ${ONE_LINER} --uninstall"
    echo "  Shell:     pct enter ${ct_id}"
    echo ""
    warn "Kivitendo ist ein Buchhaltungsprogramm: regelmäßig --backup ausführen (oder"
    warn "Proxmox-Snapshot/Backup des Containers). Dokumente liegen unter"
    warn "${APP_DIR}/kivi_documents, DBs in PostgreSQL (kivitendo_auth, kivitendo)."
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    header "🧾 Installiere Kivitendo (LXC)"
    info "Installer-Version: v${INSTALLER_VERSION}"

    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v pct >/dev/null 2>&1; then
        die "pct nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi

    local existing
    existing=$(find_ct_id_by_hostname || true)
    if [[ -n "$existing" ]]; then
        if $FORCE_RECREATE; then
            if ! $ASSUME_YES; then
                local answer=""
                warn "Container $existing ($CT_HOSTNAME) wird mit ALLEN Daten gelöscht."
                if ! read -r -t 60 -p "Wirklich neu aufsetzen? (ja/NEIN): " answer; then
                    die "Keine Bestätigung erhalten – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --force --yes"
                fi
                if [[ "$answer" != "ja" ]]; then
                    die "Abgebrochen – nichts gelöscht."
                fi
            fi
            warn "--force: stoppe und lösche Container $existing."
            pct stop "$existing" || true
            pct destroy "$existing" --purge
        else
            die "Container $existing ($CT_HOSTNAME) existiert bereits.\n  Update:  ${ONE_LINER} --update\n  Neu aufsetzen (löscht Daten!):  ${ONE_LINER} --force"
        fi
    fi
    if [[ -n "$CT_ID" ]]; then
        if pct status "$CT_ID" &>/dev/null || qm status "$CT_ID" &>/dev/null; then
            die "Die ID $CT_ID ist bereits vergeben.\n  Frei lassen (nächste freie ID) oder eine andere --id wählen."
        fi
    fi

    header "🧱 Container-Template"
    local arch template="" t_arch tmpl_storage
    arch=$(host_arch)
    if [[ -z "$arch" ]]; then
        die "Host-Architektur $(uname -m) wird nicht unterstützt (amd64/arm64 erwartet)."
    fi
    info "Host-Architektur: $(uname -m) → Template-Suffix '${arch}'"
    tmpl_storage=$(find_template_storage)
    template=$(pveam list "$tmpl_storage" 2>/dev/null | pick_template "$arch")
    if [[ -z "$template" ]]; then
        info "Kein passendes Debian-12/13-Template (${arch}) auf '${tmpl_storage}' vorhanden – lade es herunter ..."
        pveam update
        template=$(pveam available --section system 2>/dev/null | pick_template "$arch")
        if [[ -z "$template" ]]; then
            die "Kein debian-12/13-standard-Template für ${arch} gefunden (pveam available leer?)."
        fi
        pveam download "$tmpl_storage" "$template"
    fi
    ok "Template: ${tmpl_storage}:${template}"
    t_arch="${template%.tar*}"
    t_arch="${t_arch##*_}"
    if [[ "$t_arch" != "$arch" ]]; then
        die "Template '${template}' passt nicht zur Host-Architektur ($(uname -m) → ${arch}).\n  Bitte ein ${arch}-Template bereitstellen: pveam available --section system | grep ${arch}"
    fi

    header "💾 Storage"
    if [[ -z "$CT_STORAGE" ]]; then
        CT_STORAGE=$(detect_storage $(( CT_ROOTFS * 1024 )))
        if [[ -z "$CT_STORAGE" ]]; then
            die "Kein Storage für Container (rootdir) gefunden.\n  Übersicht: pvesm status   – dann: ${ONE_LINER} --storage NAME"
        fi
        info "Automatisch gewählt: ${CT_STORAGE} (Typ $(storage_type "$CT_STORAGE"))"
    fi
    if [[ "$(storage_type "$CT_STORAGE")" == "dir" ]]; then
        warn "Storage '${CT_STORAGE}' ist ein dir-Storage (liegt auf dem Dateisystem des Hosts,"
        warn "meist der Host-Root-Platte). Kein Thin-Pool (local-lvm/ZFS) gefunden –"
        warn "bei Bedarf: ${ONE_LINER} --storage local-lvm"
    fi
    if ! pvesm status 2>/dev/null | awk -v s="$CT_STORAGE" '$1==s {f=1} END {exit f ? 0 : 1}'; then
        die "Storage '$CT_STORAGE' existiert nicht auf diesem Host.\n  Übersicht: pvesm status"
    fi
    local free_mb
    free_mb=$(storage_free_mb "$CT_STORAGE")
    if [[ "$free_mb" -gt 0 && "$free_mb" -lt $(( CT_ROOTFS * 1024 )) ]]; then
        die "Storage '${CT_STORAGE}' hat nur ~${free_mb} MB frei, benötigt werden ${CT_ROOTFS} GB ($(( CT_ROOTFS * 1024 )) MB).\n  Anderen Storage wählen (--storage NAME), Platz freiräumen oder --disk verkleinern.\n  Übersicht: pvesm status"
    fi
    ok "Container-Disk: ${CT_STORAGE}, ${CT_ROOTFS} GB (frei: ~${free_mb:-?} MB)"

    if [[ -z "$CT_ID" ]]; then
        CT_ID=$(find_free_id)
        info "Nächste freie CT-ID: $CT_ID"
    fi
    if [[ -z "$CT_PASSWORD" ]]; then
        CT_PASSWORD=$(openssl rand -base64 12 2>/dev/null || true)
        if [[ -z "$CT_PASSWORD" ]]; then
            CT_PASSWORD="kivitendo-$(date +%s)"
        fi
    fi
    if [[ -z "$ADMIN_PASSWORD" ]]; then
        ADMIN_PASSWORD=$(gen_admin_pass)
    fi
    DB_PASSWORD_GEN=$(gen_db_pass)

    header "🚀 Erzeuge Container $CT_ID ($CT_HOSTNAME)"
    local net0="name=eth0,bridge=${CT_BRIDGE},ip=${CT_IP}"
    if [[ -n "$CT_GATEWAY" ]]; then
        net0+=",gateway=${CT_GATEWAY}"
    fi
    net0+=",firewall=0"
    local ssh_keys_args=()
    if [[ -n "$CT_SSHKEY" ]]; then
        if [[ "$CT_SSHKEY" == http://* || "$CT_SSHKEY" == https://* ]]; then
            info "Lade SSH-Public-Key herunter ..."
            curl -fsSL --retry 3 -o "$TMP_DIR/sshkey.pub" "$CT_SSHKEY" || die "SSH-Key-URL nicht ladbar: $CT_SSHKEY"
        elif [[ -f "$CT_SSHKEY" ]]; then
            cp "$CT_SSHKEY" "$TMP_DIR/sshkey.pub"
        else
            die "SSH-Key-Datei nicht gefunden: $CT_SSHKEY"
        fi
        if [[ ! -s "$TMP_DIR/sshkey.pub" ]]; then
            die "SSH-Key-Datei ist leer: $CT_SSHKEY"
        fi
        SSH_KEY_FILE="$TMP_DIR/sshkey.pub"
        ok "SSH-Public-Key wird in den Container installiert (ssh-key-Login als root)"
        ssh_keys_args=(--ssh-public-keys "$SSH_KEY_FILE")
    fi
    pct create "$CT_ID" "${tmpl_storage}:vztmpl/${template}" \
        --hostname "$CT_HOSTNAME" \
        --cores "$CT_CORES" \
        --memory "$CT_MEMORY" \
        --swap "$CT_SWAP" \
        --rootfs "${CT_STORAGE}:${CT_ROOTFS}" \
        --net0 "$net0" \
        --unprivileged 1 \
        --features nesting=1,keyctl=1 \
        --onboot 1 \
        --start 1 \
        --password "$CT_PASSWORD" \
        "${ssh_keys_args[@]}"
    verify_ct_started "$CT_ID"

    wait_for_ct_network "$CT_ID"
    verify_ct_dns "$CT_ID"

    run_inner_setup "$CT_ID" 0
    verify_installation "$CT_ID"
    print_summary "$CT_ID"
}

# ── Update ─────────────────────────────────────────────────────────────────
do_update() {
    header "🔄 Update Kivitendo (Code + automatische DB-Upgrades)"

    local ct_id
    ct_id=$(resolve_ct_id)
    if [[ -z "$ct_id" ]]; then
        die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden.\n  Erst installieren:  ${ONE_LINER}\n  Oder per ID:  ${ONE_LINER} --update --id <CT-ID>"
    fi
    CT_ID="$ct_id"

    ensure_ct_running "$ct_id"
    verify_ct_dns "$ct_id"

    if ! $PORT_GIVEN; then
        local stored_port
        stored_port=$(get_ct_env "$ct_id" STORED_PORT)
        if [[ "$stored_port" =~ ^[0-9]+$ ]]; then
            PORT="$stored_port"
        fi
    fi
    if ! $ADMIN_USER_GIVEN; then
        local stored_admin
        stored_admin=$(get_ct_env "$ct_id" STORED_ADMIN_USER)
        if [[ -n "$stored_admin" ]]; then
            ADMIN_USER="$stored_admin"
        fi
    fi
    if ! $CLIENT_NAME_GIVEN; then
        local stored_client
        stored_client=$(get_ct_env "$ct_id" STORED_CLIENT_NAME)
        if [[ -n "$stored_client" ]]; then
            CLIENT_NAME="$stored_client"
        fi
    fi
    if ! $CHART_GIVEN; then
        local stored_chart
        stored_chart=$(get_ct_env "$ct_id" STORED_CHART)
        case "$stored_chart" in
            Germany-DATEV-SKR03EU) CHART="Germany-DATEV-SKR03EU"; CHART_KEY="SKR03" ;;
            Germany-DATEV-SKR04EU) CHART="Germany-DATEV-SKR04EU"; CHART_KEY="SKR04" ;;
        esac
    fi
    local reset_flag=0
    if $ADMIN_PASSWORD_GIVEN; then
        reset_flag=1
    fi

    run_inner_setup "$ct_id" "$reset_flag"
    verify_installation "$ct_id"

    ok "Update abgeschlossen – Datenbank und Dokumente blieben erhalten, ausstehende DB-Upgrades wurden angewendet."
    print_summary "$ct_id"
}

# ── Backup ─────────────────────────────────────────────────────────────────
do_backup() {
    header "💾 Kivitendo-Backup ziehen"

    local ct_id
    ct_id=$(resolve_ct_id)
    if [[ -z "$ct_id" ]]; then
        die "Kein Container mit Hostname '$CT_HOSTNAME' gefunden."
    fi
    CT_ID="$ct_id"
    ensure_ct_running "$ct_id"

    local stamp file
    stamp=$(date +%Y%m%d-%H%M%S)
    file="${BACKUP_FILE:-/root/kivitendo-backup-${stamp}.tar.gz}"
    case "$file" in
        /*) ;;
        *) file="$(pwd)/$file" ;;
    esac

    info "Sichere PostgreSQL-Datenbanken, Konfiguration und Dokumente im Container ..."
    pct exec "$ct_id" -- bash -c '
        set -Eeuo pipefail
        TMP=$(mktemp -d)
        trap "rm -rf $TMP" EXIT
        runuser -u postgres -- pg_dump -Fc kivitendo_auth > "$TMP/kivitendo_auth.dump"
        runuser -u postgres -- pg_dump -Fc kivitendo     > "$TMP/kivitendo.dump"
        tar -czf /root/kivitendo-backup.tar.gz -C "$TMP" kivitendo_auth.dump kivitendo.dump \
            -C /var/www/kivitendo-erp config/kivitendo.conf kivi_documents users webdav
    '
    pct pull "$ct_id" /root/kivitendo-backup.tar.gz "$file"
    pct exec "$ct_id" -- rm -f /root/kivitendo-backup.tar.gz

    if [[ -s "$file" ]]; then
        ok "Backup erstellt: ${file} ($(du -h "$file" | awk '{print $1}'))"
        info "Enthält: kivitendo_auth.dump, kivitendo.dump (pg_dump -Fc), config/kivitendo.conf, kivi_documents, users, webdav"
        info "Rücksicherung (Kurzform): tar entpacken, DBs mit pg_restore -C -d postgres einspielen, Dateien nach /var/www/kivitendo-erp kopieren, Rechte www-data, Services neu starten."
    else
        die "Backup-Datei fehlt oder ist leer: $file"
    fi
}

# ── Logs ───────────────────────────────────────────────────────────────────
do_logs() {
    header "📜 Kivitendo-Logs (letzte ${LOGS_LINES} Zeilen)"

    local ct_id
    ct_id=$(resolve_ct_id)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden."
        return 0
    fi
    CT_ID="$ct_id"

    local state
    state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" != "running" ]]; then
        warn "Container $ct_id läuft nicht (${state:-unbekannt}) – Logs nicht abrufbar."
        info "Starten: pct start $ct_id"
        return 0
    fi

    pct exec "$ct_id" -- sh -c "
        echo '=== Setup-Log: /var/log/kivitendo-setup.log ==='
        tail -n ${LOGS_LINES} /var/log/kivitendo-setup.log 2>/dev/null || echo '(kein Setup-Log)'
        echo '=== journalctl: apache2 / kivitendo-task-server / postgresql ==='
        journalctl -u apache2 -u kivitendo-task-server -u postgresql --no-pager -n ${LOGS_LINES} 2>/dev/null || true
        echo '=== Apache error.log ==='
        tail -n ${LOGS_LINES} /var/log/apache2/error.log 2>/dev/null || true
    " || true
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  Deinstalliere Kivitendo"

    local ct_id
    ct_id=$(resolve_ct_id)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden – nichts zu tun."
        return 0
    fi
    CT_ID="$ct_id"

    warn "Container $ct_id ($CT_HOSTNAME) wird GESTOPPT und GELÖSCHT."
    warn "Dabei gehen alle Buchhaltungsdaten verloren (PostgreSQL-DBs, Belege, Konfiguration)!"
    if ! $ASSUME_YES; then
        local answer=""
        if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
            die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --uninstall --yes"
        fi
        if [[ "$answer" != "ja" ]]; then
            die "Abgebrochen – nichts gelöscht."
        fi
    fi
    pct stop "$ct_id" || true
    pct destroy "$ct_id" --purge
    ok "Container $ct_id entfernt."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_status() {
    header "📊 Status Kivitendo"
    info "Installer-Version: v${INSTALLER_VERSION}"

    local ct_id
    ct_id=$(resolve_ct_id)
    if [[ -z "$ct_id" ]]; then
        warn "Kein Container mit Hostname '$CT_HOSTNAME' gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    CT_ID="$ct_id"

    pct list 2>/dev/null | awk -v id="$ct_id" '$1==id {print "Container:  " $1 " (" $2 ") – " $4}'

    local state
    state=$(pct status "$ct_id" 2>/dev/null | awk '{print $2}' || true)
    if [[ "$state" != "running" ]]; then
        warn "Container $ct_id ist nicht gestartet (${state:-unbekannt}) – Service/Version/Web-UI ohne Start nicht prüfbar."
        info "Starten:    pct start $ct_id"
        return 0
    fi

    local svc
    for svc in postgresql apache2 kivitendo-task-server; do
        if pct exec "$ct_id" -- systemctl is-active --quiet "$svc" 2>/dev/null; then
            ok "Service:   $svc läuft"
        else
            err "Service:   $svc läuft NICHT"
        fi
    done

    local stored_port ip version
    stored_port=$(get_ct_env "$ct_id" STORED_PORT)
    if $PORT_GIVEN; then :; elif [[ "$stored_port" =~ ^[0-9]+$ ]]; then PORT="$stored_port"; fi
    ip=$(get_ct_ip "$ct_id")
    version=$(get_ct_version "$ct_id")
    echo ""
    info "URL:       http://${ip:-<IP>}:${PORT}/kivitendo-erp/"
    info "Admin:     http://${ip:-<IP>}:${PORT}/kivitendo-erp/admin.pl"
    if [[ -n "$version" ]]; then
        local status_chart
        status_chart=$(get_ct_env "$ct_id" STORED_CHART)
        case "$status_chart" in
            Germany-DATEV-SKR03EU) status_chart="SKR03" ;;
            Germany-DATEV-SKR04EU) status_chart="SKR04" ;;
        esac
        info "Version:   ${version} (${status_chart:-Kontenrahmen})"
    fi
    if [[ -n "$ip" ]]; then
        if check_http_marker "http://${ip}:${PORT}${LOGIN_PATH}" 'kivitendo'; then
            ok "HTTP:      Login-Seite erreichbar (HTTP 200)"
        else
            warn "HTTP:      Login-Seite antwortet nicht wie erwartet (HTTP ${HTTP_CODE:-000})"
        fi
        if check_http_marker "http://${ip}:${PORT}${ADMIN_PATH}" 'admin_password|administration'; then
            ok "HTTP:      Admin-Seite erreichbar (HTTP 200)"
        else
            warn "HTTP:      Admin-Seite antwortet nicht wie erwartet (HTTP ${HTTP_CODE:-000})"
        fi
    fi
    local shown_user shown_pass
    shown_user=$(get_ct_env "$ct_id" STORED_ADMIN_USER)
    shown_pass=$(get_ct_env "$ct_id" STORED_ADMIN_PASSWORD)
    if [[ -n "$shown_user" || -n "$shown_pass" ]]; then
        info "App-Login: ${shown_user:-admin} / ${shown_pass:-<gespeichert>}"
    fi
    info "Logs:      ${ONE_LINER} --logs 100"
    info "Update:    ${ONE_LINER} --update"
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"
TMP_DIR=$(mktemp -d)

if $UNINSTALL; then
    do_uninstall
elif $UPDATE; then
    do_update
elif $STATUS_CHECK; then
    do_status
elif $BACKUP_MODE; then
    do_backup
elif $SHOW_LOGS; then
    do_logs
else
    do_install
fi

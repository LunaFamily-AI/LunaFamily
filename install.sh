#!/usr/bin/env bash
# ============================================================================
# LunaFamily — On-Premise One-Command-Installer
# ============================================================================
# Installiert die On-Premise-Version (Single-Tenant) auf einem Kundenserver.
# Registrierung und Aktivierung erfolgen danach im Browser, im
# Einrichtungs-Assistenten der Installation. Empfohlen: herunterladen,
# prüfen, ausführen:
#
#   curl -fsSLO https://get.lunafamily.eu/install.sh
#   sudo bash install.sh
#
# Mit eigener Domain und automatischem HTTPS (Caddy + Let's Encrypt):
#
#   sudo bash install.sh --domain familie.example.de --email admin@example.de
#
# Kurzform (ohne Prüfung): curl -fsSL https://get.lunafamily.eu/install.sh | sudo bash
# Wer schon einen Aktivierungscode hat, kürzt mit --code XXXX-XXXX-XXXX ab.
#
# TLS ist IMMER an. Ohne --domain stellt Caddy selbst ein Zertifikat aus
# (`tls internal`), damit die Installation im Heimnetz erreichbar bleibt, ohne
# Familiendaten im Klartext über das Netz zu schicken. Wer einen eigenen
# TLS-Terminator davorsetzt, schaltet mit --plain-http bewusst ab.
#
# Was das Skript tut:
#   1. Prüft Docker + Docker Compose (bietet Installation an)
#   2. Nur mit --code/--recover: aktiviert die Installation beim Lizenzserver;
#      sonst geschieht das im Browser-Assistenten
#   3. Generiert lokale Secrets (DB-Passwort, JWT-Zugang, JWT-Refresh,
#      JWT-2FA, Encryption-Keys)
#   4. Lädt Compose-Stack, zieht Images, startet alles
#   5. Migriert die Datenbank und wartet auf den Health-Check
#   6. Gibt die Zugangs-URL aus → Admin-Anlage erfolgt im Browser-Wizard
#
# Re-Run = Update: Bestehende Secrets/Lizenz bleiben, nur Images werden aktualisiert.
# ============================================================================

set -euo pipefail

# Dateirechte-Vorgabe fuer ALLES, was dieses Skript anlegt: weder Gruppe noch
# Welt. Betrifft backend.env, data/license.lic und die heruntergeladenen
# Compose-Dateien — sie enthalten Datenbankpasswort, JWT-Geheimnisse und den
# Registry-Zugang. `gen_secret()` setzt fuer secrets/ ohnehin 600; hier geht es
# um alles andere.
umask 077

# ─── Defaults (per Flag oder ENV überschreibbar) ─────────────────────────────
# EINE Stelle für die Domain: Alle Hosts des Installers werden daraus abgeleitet.
# Ändert sich die Domain, genügt diese Zeile (oder LF_BASE_DOMAIN beim Aufruf).
BASE_DOMAIN="${LF_BASE_DOMAIN:-lunafamily.eu}"
# Lizenzserver (Aktivierung, Wiederherstellung, Heartbeat): neutraler Name
# lizenz.<Basis-Domain>; nur die On-Prem-Pfade sind dort freigegeben.
ACTIVATION_URL="${LF_ACTIVATION_URL:-https://lizenz.${BASE_DOMAIN}/api}"
# Rückruf-Adresse des OAuth-Relays (Microsoft/Google), abgeleitet
OAUTH_RELAY_URL="${LF_OAUTH_RELAY_URL:-https://app.${BASE_DOMAIN}/api/oauth/relay}"
# Öffentliche Images auf GHCR (kein Login nötig); überschreibbar mit LF_REGISTRY.
# Keyless-Signaturen müssen vom Signier-Workflow DERSELBEN Org kommen, in der die
# Images liegen (dessen Token signiert nur eigene Pakete). REGISTRY und
# SIGNIER_IDENTITAET also zusammen passend setzen.
REGISTRY="${LF_REGISTRY:-ghcr.io/lunafamily-ai}"
# Keyless-Prüf-Identität (Sigstore/OIDC) an EINER Stelle: geprüft wird gegen die
# Identität des Signier-Workflows im öffentlichen On-Prem-Repo, nicht gegen einen
# Schlüssel. Bei Org-/Repo-Umbenennung hier nachziehen (dann neu signieren!).
SIGNIER_IDENTITAET="${LF_SIGNIER_IDENTITAET:-^https://github.com/LunaFamily-AI/LunaFamily/\.github/workflows/onprem-signieren\.yml@refs/(heads/main|tags/.*)\$}"
SIGNIER_ISSUER="${LF_SIGNIER_ISSUER:-https://token.actions.githubusercontent.com}"
INSTALL_DIR="${LF_INSTALL_DIR:-/opt/lunafamily}"
HTTP_PORT_ARG=""; SCANNER_BIND_ARG=""; ASSET_VERZ=""; KEIN_START="false"; OCR_ENGINE_ARG=""
CODE=""
# Wiederherstellung statt Aktivierung (Serververlust, Neuinstallation, Umzug)
RECOVER_EMAIL=""
RECOVER_CODE=""
DOMAIN=""
ADMIN_EMAIL=""
# Adresse, unter der die Familie LunaFamily im Browser öffnet — für Links in
# Mails (Passwort zurücksetzen, Anmeldung, Impressum). Ohne Angabe abgeleitet
# aus --domain bzw. der Server-IP; bei --plain-http kennt nur der Betreiber
# die Adresse seines TLS-Terminators.
PUBLIC_URL_ARG=""
# Anzahl der Proxys vor dem Backend, nur bei --plain-http frei (sonst 2).
PROXY_HOPS_ARG=""
ASSUME_YES="false"
# TLS-Betriebsart: "acme" (öffentliche Domain), "internal" (selbst ausgestelltes
# Zertifikat, Vorgabe) oder "none" (nur mit --plain-http, eigener Terminator).
TLS_MODE="internal"
# Getrennt mitgeschrieben, weil TLS_MODE je nach Reihenfolge der Flags vom
# jeweils letzten überschrieben wird: `--plain-http --domain x` hinterliesse
# sonst "acme", und der Widerspruch fiele niemandem auf.
PLAIN_HTTP_GEWUENSCHT="false"

COMPOSE_FILE="docker-compose.onprem.yml"

# ─── Ausgabe-Helfer ──────────────────────────────────────────────────────────
RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'; BLUE=$'\033[0;34m'; NC=$'\033[0m'
step() { printf '\n%s▶ %s%s\n' "$BLUE" "$1" "$NC"; }
ok()   { printf '%s✅ %s%s\n' "$GREEN" "$1" "$NC"; }
warn() { printf '%s⚠️  %s%s\n' "$YELLOW" "$1" "$NC"; }
die()  { printf '%s❌ %s%s\n' "$RED" "$1" "$NC" >&2; exit 1; }

usage() {
  cat <<'EOF'
LunaFamily On-Premise Installer

Verwendung:
  install.sh [Optionen]
  install.sh --code <AKTIVIERUNGSCODE> [Optionen]
  install.sh --recover <KONTO-E-MAIL> [Optionen]

Ohne --code und --recover startet LunaFamily im Einrichtungsmodus: Registrierung,
Code-Eingabe oder Umzug erledigst du danach im Browser.

Optional (eines von beiden):
  --code <CODE>          Aktivierungscode, falls du schon einen hast
  --recover <E-MAIL>     Bestehende Lizenz auf diesen Server holen (nach
                         Serververlust, Neuinstallation oder Umzug). Liegt die
                         bisherige data/license.lic hier, geht es sofort;
                         sonst kommt ein Code an die hinterlegte Adresse, den
                         das Skript abfragt (oder: --recover-code <CODE>).

Verschlüsselung (eine der drei Varianten — TLS ist immer an):

  --domain <DOMAIN>      EMPFOHLEN. Öffentliche Domain; Caddy holt automatisch
                         ein Let's-Encrypt-Zertifikat und setzt HSTS.
  --email <EMAIL>        Kontakt-E-Mail für Let's Encrypt (mit --domain empfohlen)

  (ohne Angabe)          Vorgabe: Caddy stellt selbst ein Zertifikat aus
                         ("tls internal"). Die Installation ist im Heimnetz
                         unter https://<server-ip> erreichbar; der Browser
                         warnt einmalig vor dem unbekannten Aussteller.
  --self-signed          Schreibt diese Vorgabe ausdrücklich hin.

  --plain-http           NUR wenn ein eigener TLS-Terminator (Reverse Proxy,
                         Firewall-Appliance) davorsteht. Liefert unverschlüsselt
                         auf Port 80 aus. Ohne Terminator laufen Kalender,
                         Gesundheitsdaten und Anmeldedaten im Klartext durchs
                         Netz.
  --public-url <URL>     Adresse, unter der LunaFamily im Browser geöffnet wird
                         (z. B. https://familie.example.de). Für Links in Mails,
                         etwa „Passwort zurücksetzen“. Mit --plain-http dringend
                         empfohlen; sonst abgeleitet aus --domain bzw. Server-IP.
  --proxy-hops <N>       Nur mit --plain-http: Anzahl der Proxys vor dem Backend
                         (nginx zählt mit). Vorgabe 2, wenn --public-url mit
                         https:// beginnt (Terminator davor), sonst 1.

Weitere Optionen:
  --dir <PFAD>           Installationsverzeichnis (Default: /opt/lunafamily)
  --http-port <PORT>     Nur mit --plain-http: Frontend nur auf 127.0.0.1:<PORT>
                         statt 0.0.0.0:80 — für einen Reverse Proxy auf DEMSELBEN
                         Rechner, wenn Port 80 schon belegt ist.
  --scanner-bind <IP>    Scanner-Eingang (WebDAV, Port 4034) auf dieser
                         LAN-Adresse des Servers freigeben (Vorgabe: nur lokal).
  --umzug               Ist die Lizenz auf einem anderen Server aktiv, ohne Rückfrage
                         hierher umziehen (der alte Server fällt auf den kostenlosen
                         Umfang zurück).
  --ocr-engine <E>       Texterkennung: paddle (braucht AVX) oder tesseract.
                         Vorgabe: nach CPU — paddle mit AVX, sonst tesseract.
  --assets <ORDNER>      Compose-Datei und Caddyfile aus diesem Ordner statt
                         aus dem signaturgeprüften Programmpaket. Ohne
                         Signaturprüfung — nur für einen selbst geprüften Ordner.
  --kein-start           Alles einrichten (Lizenz, Secrets, Konfiguration), aber
                         nichts starten — für eine Datenübernahme vor dem ersten
                         Start. Danach install.sh mit denselben Optionen erneut.
  --kein-pull            Images liegen schon lokal (docker load): nur ziehen, was
                         erreichbar ist, und mit lokalen Images starten
                         (auch LF_KEIN_PULL=1).
  --lizenz-uebernehmen   Umzug derselben Installation: data/license.lic (und ggf.
                         Instanzschlüssel/Heartbeat-Kette) liegt schon hier —
                         keine neue Aktivierung, keine neue Instanz.
  --yes                  Keine Rückfragen (z.B. Docker-Auto-Installation bestätigen)
  -h, --help             Diese Hilfe

Beispiele:
  install.sh
  install.sh --domain familie.example.de --email me@example.de
  install.sh --plain-http --public-url https://familie.example.de   # eigener Reverse Proxy davor
  install.sh --code ABCD-1234-WXYZ                  # mit vorhandenem Code
  install.sh --recover familie@example.de           # Lizenz wiederherstellen
EOF
}

# ─── Argument-Parsing ────────────────────────────────────────────────────────
while [ $# -gt 0 ]; do
  case "$1" in
    --code)   CODE="${2:-}"; shift 2 ;;
    --recover) RECOVER_EMAIL="${2:-}"; shift 2 ;;
    --recover-code) RECOVER_CODE="${2:-}"; shift 2 ;;
    --umzug) UMZUG_JA=true; shift ;;
    --domain) DOMAIN="${2:-}"; TLS_MODE="acme"; shift 2 ;;
    --email)  ADMIN_EMAIL="${2:-}"; shift 2 ;;
    --public-url) PUBLIC_URL_ARG="${2:-}"; shift 2 ;;
    --proxy-hops) PROXY_HOPS_ARG="${2:-}"; shift 2 ;;
    --self-signed) TLS_MODE="internal"; shift ;;
    --plain-http)  TLS_MODE="none"; PLAIN_HTTP_GEWUENSCHT="true"; shift ;;
    --dir)    INSTALL_DIR="${2:-}"; shift 2 ;;
    --http-port) HTTP_PORT_ARG="${2:-}"; shift 2 ;;
    --scanner-bind) SCANNER_BIND_ARG="${2:-}"; shift 2 ;;
    --assets) ASSET_VERZ="${2:-}"; shift 2 ;;
    --ocr-engine) OCR_ENGINE_ARG="${2:-}"; shift 2 ;;
    --kein-start) KEIN_START="true"; shift ;;
    --kein-pull) KEIN_PULL="true"; shift ;;
    --lizenz-uebernehmen) LIZENZ_UEBERNEHMEN="true"; shift ;;
    --yes|-y) ASSUME_YES="true"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unbekannte Option: $1 (--help für Hilfe)" ;;
  esac
done

# --plain-http und --domain widersprechen einander: Wer eine Domain nennt, will
# ein Zertifikat dafür. Lieber abbrechen als stillschweigend eines von beiden
# gewinnen lassen.
if [ "$PLAIN_HTTP_GEWUENSCHT" = "true" ] && [ -n "$DOMAIN" ]; then
  die "--plain-http und --domain schliessen einander aus. Entweder Caddy holt ein Zertifikat für die Domain, oder ein eigener Terminator übernimmt das."
fi

# --domain landet in .env, Caddyfile und backend.env (FRONTEND_URL) — nur ein
# Hostname, sonst bricht ein Zeichen wie | oder ein Zeilenumbruch die Dateien.
if [ -n "$DOMAIN" ]; then
  printf '%s' "$DOMAIN" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$' \
    || die "--domain erwartet einen Hostnamen, z. B. familie.example.de"
fi

# --public-url: nur Schema und Host (optional Port), kein Pfad — sonst entstehen
# Links wie https://x/app/reset-password, die nginx nicht kennt.
if [ -n "$PUBLIC_URL_ARG" ]; then
  PUBLIC_URL_ARG="${PUBLIC_URL_ARG%/}"
  printf '%s' "$PUBLIC_URL_ARG" | grep -Eq '^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?$' \
    || die "--public-url erwartet http(s)://host[:port] ohne Pfad, z. B. https://familie.example.de"
fi

# --proxy-hops: nur, wo es keinen festen Wert gibt. Mit Caddy sind es immer
# zwei (Caddy → nginx → Backend). Zu niedrig teilt die ganze Familie eine
# Login-Sperre, zu hoch macht die Client-IP über X-Forwarded-For fälschbar.
if [ -n "$PROXY_HOPS_ARG" ]; then
  [ "$TLS_MODE" = "none" ] \
    || die "--proxy-hops gilt nur mit --plain-http; mit Caddy steht der Wert fest (2)."
  printf '%s' "$PROXY_HOPS_ARG" | grep -Eq '^[1-5]$' \
    || die "--proxy-hops erwartet eine Zahl von 1 bis 5 (nginx zählt mit)."
fi

# --http-port: Reverse Proxy auf demselben Rechner (Umzug .177, 2026-11-19).
if [ -n "$HTTP_PORT_ARG" ]; then
  [ "$TLS_MODE" = "none" ] || die "--http-port gilt nur mit --plain-http (mit Caddy liegt das Frontend fest auf 127.0.0.1:8080)."
  printf '%s' "$HTTP_PORT_ARG" | grep -Eq '^[0-9]{2,5}$' && [ "$HTTP_PORT_ARG" -ge 1024 ] && [ "$HTTP_PORT_ARG" -le 65535 ] \
    || die "--http-port erwartet einen Port von 1024 bis 65535."
fi
# --plain-http: Die Adresse für Links in Mails leitet sich hier nicht sicher
# ab (der Terminator davor bestimmt Schema und Port), und das Backend nimmt
# nur https:// an (außer localhost). Ohne gültige Adresse fehlen die Links,
# und die Programmadressen antworten mit einem Fehler.
if [ "$TLS_MODE" = "none" ] && ! printf '%s' "$PUBLIC_URL_ARG" | grep -Eq '^(https://|http://(localhost|127\.0\.0\.1)(:|$))'; then
  die "--plain-http braucht --public-url https://<adresse> (die Adresse, unter der der eigene TLS-Terminator erreichbar ist)."
fi
# Texterkennung je nach CPU: PaddleOCR stürzt ohne AVX
# beim Laden ab (SIGILL, z. B. VM mit QEMU-Standard-CPU) — dann Tesseract.
# Geprüft VOR der Installation, damit kein Dienst ins Leere startet.
cpu_hat_avx() { grep -qw avx "${CPUINFO:-/proc/cpuinfo}" 2>/dev/null; }
case "$OCR_ENGINE_ARG" in
  "") if cpu_hat_avx; then OCR_ENGINE_WAHL=paddle; else OCR_ENGINE_WAHL=tesseract; fi ;;
  paddle) cpu_hat_avx || die "--ocr-engine paddle braucht eine CPU mit AVX; diese hat keins (bei einer VM: CPU-Typ host durchreichen) — oder --ocr-engine tesseract."
          OCR_ENGINE_WAHL=paddle ;;
  tesseract) OCR_ENGINE_WAHL=tesseract ;;
  *) die "--ocr-engine erwartet paddle oder tesseract" ;;
esac

# --scanner-bind: eine private IPv4-Adresse (der Eingang spricht http).
if [ -n "$SCANNER_BIND_ARG" ]; then
  printf '%s' "$SCANNER_BIND_ARG" | grep -Eq '^(10\.[0-9]{1,3}|192\.168|172\.(1[6-9]|2[0-9]|3[01]))\.[0-9]{1,3}\.[0-9]{1,3}$' \
    || die "--scanner-bind erwartet eine private IPv4-Adresse des Servers (z. B. 192.168.1.20) — der Scanner-Eingang ist unverschlüsselt und gehört nicht ins Internet."
fi
if [ -n "$ASSET_VERZ" ]; then
  ASSET_VERZ="$(cd "$ASSET_VERZ" 2>/dev/null && pwd)" || die "--assets: Ordner nicht gefunden."
  [ -f "$ASSET_VERZ/docker-compose.onprem.yml" ] || die "--assets: docker-compose.onprem.yml fehlt in $ASSET_VERZ."
fi

# ─── 1. Vorbedingungen ───────────────────────────────────────────────────────
step "Prüfe Voraussetzungen"

# Ohne root setzt chown die Besitzer der Geheimnisse und Datenordner nicht —
# der Stack startet dann, aber der Migrate-Dienst kann sie nicht lesen.
[ "$(id -u)" -eq 0 ] || die "Bitte als root ausführen: sudo bash install.sh …"

# Schreibt SCHLUESSEL=WERT in die .env — ersetzt eine vorhandene Zeile, statt
# eine zweite anzuhaengen. Ohne das sammelt ein Re-Run (= Update) bei jedem Lauf
# eine weitere FRONTEND_BIND-Zeile an, und welche gewinnt, haengt an der
# Lesereihenfolge von Compose.
set_env() {
  local schluessel="$1" wert="$2"
  touch .env
  if grep -q "^${schluessel}=" .env 2>/dev/null; then
    # Trennzeichen | statt / — Werte koennen Schraegstriche enthalten.
    sed -i "s|^${schluessel}=.*|${schluessel}=${wert}|" .env
  else
    printf '%s=%s\n' "$schluessel" "$wert" >> .env
  fi
}

# Adresse für Links in Mails aus TLS_MODE, DOMAIN, PUBLIC_URL_ARG, SERVER_IP.
# Leer, wenn sie sich nicht bestimmen lässt.
frontend_url_ableiten() {
  if [ -n "$PUBLIC_URL_ARG" ]; then printf '%s' "$PUBLIC_URL_ARG"; return; fi
  case "$TLS_MODE" in
    acme)     printf 'https://%s' "$DOMAIN" ;;
    internal) [ -n "$SERVER_IP" ] && printf 'https://%s' "$SERVER_IP" ;;
    none)     [ -n "$SERVER_IP" ] && printf 'http://%s' "$SERVER_IP" ;;
  esac
  return 0
}

# Proxys vor dem Backend bei --plain-http: ausdrücklich (--proxy-hops), sonst
# 2, wenn --public-url https:// ist (Terminator davor), sonst nur nginx (1).
proxy_hops_ableiten() {
  if [ -n "$PROXY_HOPS_ARG" ]; then printf '%s' "$PROXY_HOPS_ARG"
  elif printf '%s' "$PUBLIC_URL_ARG" | grep -q '^https://'; then printf 2
  else printf 1
  fi
}

# Wie set_env, aber in backend.env (env_file des Backends, chmod 600 bleibt —
# sed -i übernimmt die Rechte). Nur für Werte, die der Installer besitzt.
set_backend_env() {
  local schluessel="$1" wert="$2"
  if grep -q "^${schluessel}=" backend.env 2>/dev/null; then
    sed -i "s|^${schluessel}=.*|${schluessel}=${wert}|" backend.env
  else
    printf '%s=%s\n' "$schluessel" "$wert" >> backend.env
  fi
}

confirm() {
  [ "$ASSUME_YES" = "true" ] && return 0
  printf '%s [j/N] ' "$1"
  read -r answer </dev/tty || return 1
  case "$answer" in [jJyY]*) return 0 ;; *) return 1 ;; esac
}

# Lizenz-Fingerabdruck im Container: Compose hängt /etc/machine-id read-only
# ein. Fehlt die Datei, legte Docker dort ein Verzeichnis an.
if [ ! -s /etc/machine-id ]; then
  if command -v systemd-machine-id-setup >/dev/null 2>&1; then
    systemd-machine-id-setup >/dev/null 2>&1 || true
  fi
  [ -s /etc/machine-id ] || die "/etc/machine-id fehlt (Rechnerkennung). Bitte anlegen: systemd-machine-id-setup oder dbus-uuidgen > /etc/machine-id"
fi

if ! command -v docker >/dev/null 2>&1; then
  warn "Docker ist nicht installiert."
  if confirm "Docker jetzt automatisch installieren (get.docker.com)?"; then
    curl -fsSL https://get.docker.com | sh || die "Docker-Installation fehlgeschlagen"
    ok "Docker installiert"
  else
    die "Docker wird benötigt. Bitte installieren: https://docs.docker.com/engine/install/"
  fi
fi

if ! docker compose version >/dev/null 2>&1; then
  if dpkg -s docker.io >/dev/null 2>&1; then compose_paket=docker-compose-v2; else compose_paket=docker-compose-plugin; fi
  die "Docker Compose v2 wird benötigt (Befehl 'docker compose'). Installieren: apt-get install $compose_paket"
fi

# Arbeitsspeicher: Der mitgelieferte Virenscanner (ClamAV) hält seine
# Signaturen im RAM (~1,5 GB), dazu Datenbank, Backend und Frontend. Unter
# 4 GB nur warnen, nicht abbrechen — kleine Server mit Swap laufen, nur
# langsamer.
if [ -r /proc/meminfo ]; then
  MEM_MB=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)
  if [ "${MEM_MB:-0}" -gt 0 ] && [ "$MEM_MB" -lt 3584 ]; then
    warn "Nur ${MEM_MB} MB Arbeitsspeicher. Empfohlen sind mindestens 4 GB — der Virenscanner allein braucht etwa 1,5 GB."
  fi
fi

command -v curl >/dev/null 2>&1 || die "curl wird benötigt."
command -v openssl >/dev/null 2>&1 || die "openssl wird benötigt."

# JSON-Parser bestimmen (jq bevorzugt, sonst python3)
JSON_TOOL=""
if command -v jq >/dev/null 2>&1; then JSON_TOOL="jq"
elif command -v python3 >/dev/null 2>&1; then JSON_TOOL="python3"
else die "jq oder python3 wird zum Verarbeiten der Server-Antwort benötigt."; fi

# json_get <json-string> <key-path>   (jq-Pfad, z.B. .registry.username)
json_get() {
  if [ "$JSON_TOOL" = "jq" ]; then
    printf '%s' "$1" | jq -r "$2 // empty"
  else
    # jq-Pfad (.a.b) → python-Keys
    LF_PY_PATH="$2" python3 - "$1" <<'PY'
import json, os, sys
data = json.loads(sys.argv[1])
path = os.environ["LF_PY_PATH"].lstrip(".")
cur = data
for part in path.split("."):
    if isinstance(cur, dict) and part in cur and cur[part] is not None:
        cur = cur[part]
    else:
        cur = ""
        break
print(cur if not isinstance(cur, (dict, list)) else json.dumps(cur))
PY
  fi
}

# Fest eingebaute Ziele für die Images: genau ghcr.io/lunafamily-ai oder ein Host
# unter lunafamily.eu. Docker spricht sie ohne Schema und ohne Port immer über
# https an; beides ist deshalb hier nicht erlaubt. Verglichen wird der ganze,
# zerlegte Name, nicht der Textanfang. Gleichlautend in update-onprem.sh.
registry_erlaubt() { # registry_erlaubt <Präfix>
  local teil='[a-z0-9]+([._-][a-z0-9]+)*'
  [ "$1" = "ghcr.io/lunafamily-ai" ] && return 0
  [[ "$1" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)*lunafamily\.eu(/${teil})*$ ]]
}

# registry_aus_antwort <Antwort-JSON>: Registry-Angaben der Aktivierungsantwort übernehmen.
# - REGISTRY kommt NUR aus registry.imagePrefix (vollständiger Image-Pfad) und nur,
#   wenn registry_erlaubt ihn kennt; sonst Abbruch, bevor etwas geladen wird.
#   Ein leerer Wert lässt die Vorgabe stehen.
# - registry.server ist nur der Login-Host und muss der Host von REGISTRY sein,
#   sonst gingen die Zugangsdaten an einen fremden Rechner.
# - Hat der Betreiber LF_REGISTRY gesetzt, gilt seine Wahl: Das Präfix der Antwort
#   zählt nicht, Zugangsdaten nur, wenn sie ausdrücklich für diesen Host sind.
# - REG_USER/REG_PASS leer = öffentliche Images, kein docker login.
registry_aus_antwort() {
  local antwort="$1" prefix
  prefix="$(json_get "$antwort" '.registry.imagePrefix')"
  REG_SERVER="$(json_get "$antwort" '.registry.server')"
  REG_USER="$(json_get "$antwort" '.registry.username')"
  REG_PASS="$(json_get "$antwort" '.registry.password')"
  if [ -n "${LF_REGISTRY:-}" ]; then
    if [ "$REG_SERVER" != "${REGISTRY%%/*}" ]; then REG_SERVER=""; REG_USER=""; REG_PASS=""; fi
    return 0
  fi
  if [ -n "$prefix" ]; then
    registry_erlaubt "$prefix" || registry_abbruch "$prefix"
    REGISTRY="$prefix"
  fi
  if [ -n "$REG_SERVER" ] && [ "$REG_SERVER" != "${REGISTRY%%/*}" ]; then registry_abbruch "$REG_SERVER"; fi
  return 0
}
registry_abbruch() { # registry_abbruch <abgelehntes Ziel>
  die "Der Lizenzserver nennt ein unbekanntes Ziel für die Programmdateien ($(printf '%s' "$1" | tr -cd 'A-Za-z0-9._:/-' | cut -c1-100)). Es wurde nichts geladen. Bitte support@lunafamily.eu melden. Die Lizenz ist gespeichert; weiter geht es danach mit --lizenz-uebernehmen statt --code."
}

# registry_festhalten: REGISTRY für Compose und Updater in die .env. Ein dort schon
# eingetragenes fremdes Ziel gilt nur, wenn es der Betreiber gewählt hat (LF_REGISTRY;
# vermerkt als REGISTRY_VOM_BETREIBER=ja).
registry_festhalten() {
  local alt
  alt="$(sed -n 's/^REGISTRY=//p' .env 2>/dev/null | tail -1 || true)"
  if [ -n "${LF_REGISTRY:-}" ]; then
    set_env REGISTRY "$LF_REGISTRY"
    set_env REGISTRY_VOM_BETREIBER ja
  elif [ -n "$alt" ]; then
    registry_erlaubt "$alt" || grep -q '^REGISTRY_VOM_BETREIBER=ja$' .env \
      || die "In $INSTALL_DIR/.env steht ein unbekanntes Ziel für die Programmdateien (REGISTRY). Ist es gewollt, install.sh mit LF_REGISTRY=<Ziel> aufrufen; sonst die Zeile löschen."
    REGISTRY="$alt"
  else
    set_env REGISTRY "$REGISTRY"
  fi
}

# json_body <schlüssel> <wert> ... → JSON-Objekt aus Zeichenketten, sauber
# maskiert (der alte Lizenz-Token ist selbst JSON und enthält Anführungszeichen).
json_body() {
  if [ "$JSON_TOOL" = "jq" ]; then
    local args=() filter="{" k
    while [ $# -gt 1 ]; do
      args+=(--arg "$1" "$2"); filter="$filter\"$1\": \$$1,"; shift 2
    done
    jq -cn "${args[@]}" "${filter%,}}"
  else
    python3 -c 'import json,sys; a=sys.argv[1:]; print(json.dumps(dict(zip(a[0::2],a[1::2]))))' "$@"
  fi
}

# UUIDv7 (zeitgeordnet) für die Instanz-ID der Wiederherstellung.
uuid_v7() {
  local ts r v
  ts="$(printf '%012x' "$(date +%s%3N)")"
  r="$(openssl rand -hex 10)"
  v="$(printf '%x' $(( (0x${r:3:1} & 0x3) | 0x8 )))"
  printf '%s-%s-7%s-%s%s-%s' "${ts:0:8}" "${ts:8:4}" "${r:0:3}" "$v" "${r:4:3}" "${r:7:12}"
}

# S2S-Zugang (OAuth) aus der Antwort des Lizenzservers an das Backend übergeben: Es liest
# data/instanz-zugang.json beim Start, speichert den Zugang verschlüsselt in
# der Datenbank und löscht die Datei (InstanzZugangUebergabeService). In
# backend.env darf er in Produktion nicht stehen. Bis 2026-10-01 verwarf
# dieses Skript den Zugang — die Instanz hatte dann keinen Weg zum Lizenzserver.
zugang_uebergeben() { # zugang_uebergeben <json-antwort>
  local oauth
  oauth="$(json_get "$1" '.oauth')"
  if [ -n "$oauth" ] && [ -n "$(json_get "$oauth" '.client_id')" ]; then
    printf '%s' "$oauth" > data/instanz-zugang.json
    chmod 600 data/instanz-zugang.json
    ok "S2S-Zugang zum Lizenzserver übergeben (wird beim ersten Start übernommen)"
  else
    warn "Kein S2S-Zugang in der Antwort — die Verbindung zum Lizenzserver fehlt, bis er erneut ausgestellt wird."
  fi
}

ok "Docker $(docker --version | awk '{print $3}' | tr -d ',') + Compose vorhanden"

# ─── 2. Installationsverzeichnis ─────────────────────────────────────────────
step "Installationsverzeichnis vorbereiten: $INSTALL_DIR"
mkdir -p "$INSTALL_DIR" || die "Konnte $INSTALL_DIR nicht anlegen (Rechte? 'sudo'?)"
cd "$INSTALL_DIR"
mkdir -p secrets data uploads logs backups update
# Update-Ablage (onprem-update-zeitfenster): Das Backend schreibt dort den
# Zeitplan (zeitplan.json), der Host-Updater den Stand (status.json). Eigener
# Zustand und Sicherungen des Updaters liegen NICHT dort, sondern in
# update-intern/ und update-sicherungen/ (root, 700, in keinem Container).
mkdir -p update-intern update-sicherungen
chmod 700 update-intern update-sicherungen
# Sicherungen sind vollständige Abzüge der Familien-Datenbank — nur der
# Backend-Container darf hinein (Rechte unten, nach den Secrets).
chmod 700 backups
# Bind-Mount-Ziel für ClockGuardService (Anti-Uhr-Rollback) — muss als Datei
# existieren, bevor docker compose sie als :rw-Datei mountet (siehe
# docker-compose.onprem.yml). Bleibt leer, ClockGuardService legt beim ersten
# Start automatisch einen frischen, signierten Zustand an.
[ -f data/.clock-state.json ] || touch data/.clock-state.json
# Keyless-Signatur (Sigstore/OIDC): KEIN eingebetteter
# Schlüssel mehr. Abbilder werden gegen die Identität des Signier-Workflows im
# öffentlichen On-Prem-Repo geprüft (Fulcio-Zertifikat, Rekor-Transparenzlog) —
# siehe SIGNIER_IDENTITAET/SIGNIER_ISSUER oben, an update-onprem.sh weitergereicht.
# install.sh richtet nur den Updater ein (siehe unten), der prüft; der
# Zieh-Schritt vertraut der Registry wie bisher.

IS_UPDATE="false"
if [ -f data/license.lic ] && [ -f secrets/db_password.txt ]; then
  IS_UPDATE="true"
  ok "Bestehende Installation erkannt → Update-Modus (Secrets & Lizenz bleiben erhalten)"
fi

# ─── Lizenz v1: Instanzschlüssel, Umzugsfrage, Heartbeat-Kette ──────────────
# Die Installation erzeugt ihr eigenes Schlüsselpaar; nur die öffentlichen
# Schlüssel gehen an den Lizenzserver. Format: PKCS8-/SPKI-DER, Base64.
instanz_schluessel_anlegen() { # instanz_schluessel_anlegen <datei>
  local datei="$1" tmp sp se pp pe
  [ -s "$datei" ] && return 0
  tmp="$(mktemp -d)"
  openssl genpkey -algorithm ed25519 -outform DER -out "$tmp/s.der" 2>/dev/null \
    && openssl genpkey -algorithm x25519 -outform DER -out "$tmp/e.der" 2>/dev/null \
    || { rm -rf "$tmp"; die "OpenSSL kann keine Ed25519/X25519-Schlüssel erzeugen (OpenSSL ab 1.1.1 nötig)."; }
  openssl pkey -inform DER -in "$tmp/s.der" -pubout -outform DER -out "$tmp/sp.der" 2>/dev/null
  openssl pkey -inform DER -in "$tmp/e.der" -pubout -outform DER -out "$tmp/ep.der" 2>/dev/null
  sp="$(base64 -w0 < "$tmp/s.der")"; pp="$(base64 -w0 < "$tmp/sp.der")"
  se="$(base64 -w0 < "$tmp/e.der")"; pe="$(base64 -w0 < "$tmp/ep.der")"
  rm -rf "$tmp"
  ( umask 077
    printf '{"version":1,"erzeugtAm":"%s","signierenPrivat":"%s","signierenOeffentlich":"%s","einwickelnPrivat":"%s","einwickelnOeffentlich":"%s"}' \
      "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" "$sp" "$pp" "$se" "$pe" > "$datei.tmp" && mv "$datei.tmp" "$datei" )
}

# instanz_oeffentlich <datei> → {"signieren":"…","einwickeln":"…"} (nie die privaten)
instanz_oeffentlich() {
  local j; j="$(cat "$1")"
  printf '{"signieren":"%s","einwickeln":"%s"}' \
    "$(json_get "$j" '.signierenOeffentlich')" "$(json_get "$j" '.einwickelnOeffentlich')"
}

# json_mischen <json> <schlüssel> <json-wert> → <json> mit zusätzlichem Feld
json_mischen() {
  if [ "$JSON_TOOL" = "jq" ]; then
    printf '%s' "$1" | jq -c --arg k "$2" --argjson v "$3" '. + {($k): $v}'
  else
    python3 -c 'import json,sys; d=json.loads(sys.argv[1]); d[sys.argv[2]]=json.loads(sys.argv[3]); print(json.dumps(d))' "$1" "$2" "$3"
  fi
}

# cp_post <url> <body> → setzt HTTP_STATUS und HTTP_RESP (auch bei 4xx, z. B. 409)
cp_post() {
  local roh
  roh="$(curl -sS -X POST "$1" -H 'Content-Type: application/json' -d "$2" -w '\n%{http_code}' 2>/dev/null)" || return 1
  HTTP_STATUS="${roh##*$'\n'}"
  HTTP_RESP="${roh%$'\n'*}"
}

# umzug_bestaetigen <409-Antwort>: „Hierher umziehen?“ (Betreiber: nur diese Frage).
# --umzug beantwortet sie ohne Rückfrage mit Ja.
umzug_bestaetigen() {
  local gesehen
  gesehen="$(json_get "$1" '.currentInstanceHint.lastSeenAt')"
  warn "Diese Lizenz ist auf einem anderen Server aktiv (zuletzt gesehen: ${gesehen:-unbekannt})."
  warn "Beim Umzug fällt die alte Installation auf den kostenlosen Umfang zurück; ein zweiter Server braucht ein zweites Abo."
  [ "${UMZUG_JA:-false}" = "true" ] && return 0
  confirm "Hierher umziehen?"
}

# kette_aus_antwort <json> <instanceId> <datei>: erste Heartbeat-Kette aus der
# Antwort (counter, nextToken, licenseId, signedState). Ohne diese Felder
# (älterer Lizenzserver) nichts schreiben: dann läuft der Übergang beim ersten Start.
# Die Signatur prüft das Backend beim nächsten Heartbeat; hier zählt nur, dass
# Zähler und Token zum Lizenzserver passen.
kette_aus_antwort() {
  local j="$1" id="$2" datei="$3" token counter lizenz payload gnade zeit
  token="$(json_get "$j" '.nextToken')"; counter="$(json_get "$j" '.counter')"
  [ -n "$token" ] && [ -n "$counter" ] || return 0
  lizenz="$(json_get "$j" '.licenseId')"
  payload="$(json_get "$j" '.signedState.payload')"
  gnade="$( [ -n "$payload" ] && json_get "$payload" '.graceUntil' || true)"
  zeit="$(json_get "$j" '.serverTime')"
  [ -n "$zeit" ] || zeit="$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"
  [ -n "$gnade" ] || gnade="$(date -u -d '+7 days' +%Y-%m-%dT%H:%M:%S.000Z)"
  ( umask 077
    printf '{"version":1,"instanceId":"%s","licenseId":"%s","counter":%s,"token":"%s","bestaetigtAm":"%s","graceUntil":"%s","status":"aktiv"}' \
      "$id" "${lizenz:-$id}" "$counter" "$token" "$zeit" "$gnade" > "$datei.tmp" && mv "$datei.tmp" "$datei" )
}

# ─── 3. Aktivierung beim Lizenzserver (nur bei Erstinstallation) ─────────────
host_fingerprint() {
  # Host-stabiler Fingerprint (NICHT container-flüchtig): machine-id + erste MAC + hostname
  local mid mac
  mid="$(cat /etc/machine-id 2>/dev/null || cat /var/lib/dbus/machine-id 2>/dev/null || echo unknown)"
  mac="$(cat /sys/class/net/*/address 2>/dev/null | grep -v '00:00:00:00:00:00' | head -n1 || echo unknown)"
  printf '%s|%s|%s' "$mid" "$mac" "$(hostname)" | openssl dgst -sha256 | awk '{print $NF}'
}

if [ "$IS_UPDATE" = "false" ] && [ -n "$RECOVER_EMAIL" ]; then
  [ -z "$CODE" ] || die "--code und --recover schliessen einander aus."
  printf '%s' "$RECOVER_EMAIL" | grep -Eq '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' \
    || die "--recover braucht die E-Mail-Adresse des Kontos."

  step "Stelle bestehende Lizenz wieder her"
  INSTANCE_ID="$(uuid_v7)"
  ALTER_TOKEN=""
  [ -f data/license.lic ] && ALTER_TOKEN="$(cat data/license.lic)"
  # Antwort immer neutral (verrät nicht, ob es das Konto gibt); der Lizenzserver drosselt.
  # Lizenz v1: mit gültigem altem Token nimmt recovery die
  # öffentlichen Schlüssel an und fragt bei aktiver anderer Instanz mit 409.
  instanz_schluessel_anlegen data/instanz-schluessel.json
  RECOVERY_BODY="$(json_body app LF_ONPREM email "$RECOVER_EMAIL" instance_id "$INSTANCE_ID" license_token "$ALTER_TOKEN")"
  [ -n "$ALTER_TOKEN" ] && RECOVERY_BODY="$(json_mischen "$RECOVERY_BODY" publicKeys "$(instanz_oeffentlich data/instanz-schluessel.json)")"
  cp_post "$ACTIVATION_URL/onprem/v1/recovery" "$RECOVERY_BODY" \
    || die "Wiederherstellung nicht erreichbar. Internet/Firewall ok? Zu viele Versuche? Dann in einigen Minuten erneut."
  if [ "$HTTP_STATUS" = "409" ] && [ "$(json_get "$HTTP_RESP" '.code')" = "INSTANCE_ALREADY_ACTIVE" ]; then
    umzug_bestaetigen "$HTTP_RESP" || die "Abgebrochen — die bestehende Installation bleibt aktiv."
    RECOVERY_BODY="$(json_mischen "$RECOVERY_BODY" modus '"umzug"')"
    RECOVERY_BODY="$(json_mischen "$RECOVERY_BODY" challengeId "\"$(json_get "$HTTP_RESP" '.challengeId')\"")"
    cp_post "$ACTIVATION_URL/onprem/v1/recovery" "$RECOVERY_BODY" \
      || die "Wiederherstellung nicht erreichbar. Internet/Firewall ok?"
  fi
  case "$HTTP_STATUS" in 2??) ;; *) die "Wiederherstellung fehlgeschlagen ($HTTP_STATUS). Zu viele Versuche? Dann in einigen Minuten erneut.";; esac

  LICENSE_TOKEN="$(json_get "$HTTP_RESP" '.license_token')"
  [ -n "$LICENSE_TOKEN" ] || LICENSE_TOKEN="$(json_get "$HTTP_RESP" '.licenseToken')"
  [ -n "$LICENSE_TOKEN" ] && kette_aus_antwort "$HTTP_RESP" "$INSTANCE_ID" data/heartbeat-kette.json
  if [ -z "$LICENSE_TOKEN" ]; then
    MELDUNG="$(json_get "$HTTP_RESP" '.message')"
    printf '%s\n' "${MELDUNG:-Falls ein Konto zu dieser Adresse existiert, haben wir einen Code an die hinterlegte E-Mail-Adresse geschickt.}"
    if [ -z "$RECOVER_CODE" ]; then
      [ -r /dev/tty ] || die "Kein Terminal für die Code-Eingabe — bitte erneut mit --recover-code <CODE> aufrufen."
      printf 'Code aus der E-Mail: ' > /dev/tty
      read -r RECOVER_CODE < /dev/tty
    fi
    # Lizenz v1: öffentliche Schlüssel mitschicken; bei aktiver alter
    # Installation fragt der Lizenzserver mit 409 „Hierher umziehen?“ (Code bleibt gültig)
    instanz_schluessel_anlegen data/instanz-schluessel.json
    REDEEM_BODY="$(json_mischen "$(json_body app LF_ONPREM instance_id "$INSTANCE_ID" code "$RECOVER_CODE")" \
      publicKeys "$(instanz_oeffentlich data/instanz-schluessel.json)")"
    cp_post "$ACTIVATION_URL/onprem/v1/recovery/redeem" "$REDEEM_BODY" \
      || die "Code konnte nicht eingelöst werden. Internet/Firewall ok?"
    if [ "$HTTP_STATUS" = "409" ] && [ "$(json_get "$HTTP_RESP" '.code')" = "INSTANCE_ALREADY_ACTIVE" ]; then
      umzug_bestaetigen "$HTTP_RESP" || die "Abgebrochen — die bestehende Installation bleibt aktiv."
      REDEEM_BODY="$(json_mischen "$REDEEM_BODY" modus '"umzug"')"
      REDEEM_BODY="$(json_mischen "$REDEEM_BODY" challengeId "\"$(json_get "$HTTP_RESP" '.challengeId')\"")"
      cp_post "$ACTIVATION_URL/onprem/v1/recovery/redeem" "$REDEEM_BODY" \
        || die "Code konnte nicht eingelöst werden. Internet/Firewall ok?"
    fi
    LICENSE_TOKEN="$(json_get "$HTTP_RESP" '.license_token')"
    [ -n "$LICENSE_TOKEN" ] || LICENSE_TOKEN="$(json_get "$HTTP_RESP" '.licenseToken')"
    [ -n "$LICENSE_TOKEN" ] && kette_aus_antwort "$HTTP_RESP" "$INSTANCE_ID" data/heartbeat-kette.json
    [ -n "$LICENSE_TOKEN" ] || die "$(json_get "$HTTP_RESP" '.message' || true) Code ungültig oder abgelaufen — Wiederherstellung neu starten."
  fi

  printf '%s' "$LICENSE_TOKEN" > data/license.lic
  ok "Lizenz wiederhergestellt und unter data/license.lic gespeichert"
  zugang_uebergeben "$HTTP_RESP"
  warn "Die Wiederherstellung liefert keinen Registry-Zugang — die Images müssen öffentlich oder bereits eingeloggt sein."

elif [ "$IS_UPDATE" = "false" ] && [ "${LIZENZ_UEBERNEHMEN:-false}" = "true" ]; then
  # Umzug DERSELBEN Installation (z. B. nativ → Docker auf demselben Rechner):
  # Lizenz, Instanzschlüssel und Heartbeat-Kette liegen schon in data/. Keine
  # neue Aktivierung — sonst entstünde eine neue Instanz, die die alte ablöst,
  # und der Rückweg wäre verbaut.
  [ -z "$CODE" ] && [ -z "$RECOVER_EMAIL" ] || die "--lizenz-uebernehmen schliesst --code und --recover aus."
  [ -s data/license.lic ] || die "--lizenz-uebernehmen: data/license.lic fehlt."
  step "Übernehme vorhandene Lizenz"
  ok "Lizenz aus data/license.lic übernommen — keine neue Aktivierung"

elif [ "$IS_UPDATE" = "false" ] && [ -z "$CODE" ]; then
  # Einrichtungsmodus: ohne Lizenz startet das
  # Backend den Assistenten; dort Registrierung, Code-Eingabe oder Umzug.
  step "Einrichtung im Browser"
  ok "Kein Aktivierungscode nötig — Registrierung und Aktivierung erfolgen im Assistenten"

elif [ "$IS_UPDATE" = "false" ]; then

  step "Aktiviere Installation beim Lizenzserver"
  FINGERPRINT="$(host_fingerprint)"
  # Lizenz v1: öffentliche Schlüssel mit (der Lizenzserver ignoriert sie, bis die Route
  # angeschlossen ist); der Fingerabdruck ist nur noch ein Hinweis.
  instanz_schluessel_anlegen data/instanz-schluessel.json
  ACTIVATE_BODY="$(json_mischen "$(json_body code "$CODE" machineFingerprint "$FINGERPRINT" appVersion onprem-installer)" \
    publicKeys "$(instanz_oeffentlich data/instanz-schluessel.json)")"

  cp_post "$ACTIVATION_URL/onprem/v1/self-service/activate" "$ACTIVATE_BODY" \
    || die "Aktivierung fehlgeschlagen. Internet/Firewall ok?"
  if [ "$HTTP_STATUS" = "409" ] && [ "$(json_get "$HTTP_RESP" '.code')" = "INSTANCE_ALREADY_ACTIVE" ]; then
    umzug_bestaetigen "$HTTP_RESP" || die "Abgebrochen — die bestehende Installation bleibt aktiv."
    ACTIVATE_BODY="$(json_mischen "$ACTIVATE_BODY" modus '"umzug"')"
    ACTIVATE_BODY="$(json_mischen "$ACTIVATE_BODY" challengeId "\"$(json_get "$HTTP_RESP" '.challengeId')\"")"
    cp_post "$ACTIVATION_URL/onprem/v1/self-service/activate" "$ACTIVATE_BODY" \
      || die "Aktivierung fehlgeschlagen. Internet/Firewall ok?"
  fi
  # Konto derselben E-Mail-Adresse wird gerade geschlossen: Datum nennen, kein „Code gültig?“.
  if [ "$HTTP_STATUS" = "409" ] && [ "$(json_get "$HTTP_RESP" '.code')" = "ACCOUNT_DELETION_PENDING" ]; then
    SCHLIESSUNG="$(json_get "$HTTP_RESP" '.schliessungAm' || true)"
    SCHLIESSUNG="$(TZ=Europe/Berlin date -d "$SCHLIESSUNG" +%d.%m.%Y 2>/dev/null || printf '%s' "$SCHLIESSUNG" | cut -c1-10)"
    die "Das bestehende Konto dieser E-Mail-Adresse wird ${SCHLIESSUNG:+am $SCHLIESSUNG }geschlossen. Danach ist eine neue Registrierung möglich."
  fi
  case "$HTTP_STATUS" in 2??) ;; *) die "Aktivierung fehlgeschlagen ($HTTP_STATUS): $(json_get "$HTTP_RESP" '.message' || true) Code gültig?";; esac

  LICENSE_TOKEN="$(json_get "$HTTP_RESP" '.licenseToken')"
  [ -n "$LICENSE_TOKEN" ] && kette_aus_antwort "$HTTP_RESP" "$(json_get "$HTTP_RESP" '.instanceId')" data/heartbeat-kette.json

  [ -n "$LICENSE_TOKEN" ] || die "Server-Antwort enthielt keinen Lizenz-Token."
  printf '%s' "$LICENSE_TOKEN" > data/license.lic
  ok "Lizenz erhalten und unter data/license.lic gespeichert"
  zugang_uebergeben "$HTTP_RESP"
  registry_aus_antwort "$HTTP_RESP"   # nach dem Speichern: Der Code ist verbraucht

  if [ -n "$REG_USER" ] && [ -n "$REG_PASS" ]; then
    REG_HOST="${REG_SERVER:-${REGISTRY%%/*}}"   # Login-Host: server, sonst Host-Anteil von REGISTRY
    printf '%s' "$REG_PASS" | docker login "$REG_HOST" -u "$REG_USER" --password-stdin >/dev/null 2>&1 \
      || die "Registry-Login fehlgeschlagen ($REG_HOST)."
    ok "Bei Registry angemeldet: $REG_HOST"
  else
    warn "Keine Registry-Credentials erhalten — Images müssen öffentlich oder bereits eingeloggt sein."
  fi
fi

# ─── 4. Secrets & backend.env generieren (idempotent) ────────────────────────
step "Secrets generieren"
gen_secret() { # gen_secret <datei> <bytes>
  if [ ! -s "$1" ]; then openssl rand -hex "$2" > "$1"; fi
  chmod 600 "$1"
}
gen_secret secrets/db_password.txt 24
# Laufzeitrolle statt Cluster-Superuser — eigenes Passwort, damit das Backend
# nie als Superuser verbindet. lunafamily-migrate legt die Rolle beim Start
# damit an bzw. aktualisiert sie.
gen_secret secrets/db_app_password.txt 24
gen_secret secrets/jwt_secret.txt 32
gen_secret secrets/jwt_refresh_secret.txt 32
# Eigenes Geheimnis für das 2FA-Zwischentoken — ohne es wäre dieses Token
# mit demselben Schlüssel signiert wie ein Zugangstoken.
gen_secret secrets/jwt_2fa_secret.txt 32
# Redis-Passwort (fix-background-execution 6.3): Redis startet mit --requirepass,
# das Backend liest dasselbe Secret.
gen_secret secrets/redis_password.txt 24
[ -f secrets/smtp_pass.txt ] || { : > secrets/smtp_pass.txt; chmod 600 secrets/smtp_pass.txt; }
ok "Secrets unter secrets/ (chmod 600)"

# ─── Einrichtungscode ────────────────────────────────────────────────────────
# Ohne ihn wurde Inhaber, wer den Einrichtungsassistenten zuerst erreichte.
# Nur bei einer Erstinstallation: 128 bit Zufall, auf der Platte nur der
# SHA-256 (Format wie im Backend), der Code
# selbst erscheint ausschließlich am Ende dieses Laufs auf der Konsole — nie
# in einer Logdatei. Das Backend löscht die Datei, sobald Inhaber und Lizenz
# stehen. Neu erzeugen: docker exec lunafamily-backend node
# dist/backend/src/cli/einrichtungscode.js
EINRICHTUNGSCODE=""
if [ "$IS_UPDATE" != "true" ]; then
  roh="$(openssl rand -hex 16)"  # Hex: keine „-“ im Code (Trennzeichen der Anzeige)
  printf '%s' "$roh" | sha256sum | awk '{print $1}' > data/einrichtungscode.sha256
  chmod 600 data/einrichtungscode.sha256
  EINRICHTUNGSCODE="$(printf '%s' "$roh" | sed -E 's/(.{4})/\1-/g; s/-$//')"
  unset roh
fi

# Rechte für den Backend-Container (distroless nonroot, UID 65532): Er liest
# seine Secrets und schreibt in data/uploads/logs/backups. Vorher gehörte alles
# root (Secrets 600) bzw. backups UID 1000 — der Container konnte weder
# JWT_SECRET lesen noch schreiben und startete nicht (gefunden 2026-09-29,
# Test-Installation). db_password liest nur lunafamily-db (root) → bleibt root.
# db_app_password lesen Backend und lunafamily-migrate (root ohne
# CAP_DAC_OVERRIDE) → Eigentümer 65532, Gruppe root, 640.
BACKEND_UID=65532
chown -R "$BACKEND_UID:$BACKEND_UID" data uploads logs backups 2>/dev/null || true
chmod 700 backups
# Update-Ablage: das Backend legt zeitplan.json atomar an (tmp + rename) —
# braucht Schreibrecht im Verzeichnis; Dateien des Updaters bleiben root (644).
chown "$BACKEND_UID:$BACKEND_UID" update 2>/dev/null || true
chmod 750 update
for s in jwt_secret jwt_refresh_secret jwt_2fa_secret smtp_pass; do
  chown "$BACKEND_UID:$BACKEND_UID" "secrets/$s.txt" 2>/dev/null || true
  chmod 600 "secrets/$s.txt"
done
chown "$BACKEND_UID:0" secrets/db_app_password.txt 2>/dev/null || true
chmod 640 secrets/db_app_password.txt
# redis_password lesen Backend (UID 65532) und Redis (UID redis, über group_add
# 65532 im Compose) → Eigentümer 65532, Gruppe 65532, 640.
chown "$BACKEND_UID:$BACKEND_UID" secrets/redis_password.txt 2>/dev/null || true
chmod 640 secrets/redis_password.txt
ok "Rechte für den Backend-Container gesetzt (UID $BACKEND_UID)"

if [ ! -f backend.env ]; then
  step "backend.env erzeugen (Encryption-Keys)"
  # WhatsApp (Evolution API): Key wird auch für den Compose-Container gebraucht
  # (siehe unten, ${EVOLUTION_API_KEY:?...} in docker-compose.onprem.yml) —
  # daher einmal generieren und in beide Dateien schreiben.
  EVOLUTION_API_KEY_GENERATED=$(openssl rand -hex 32)
  cat > backend.env <<EOF
# Auto-generiert vom LunaFamily On-Premise-Installer — NICHT teilen!
NODE_ENV=production
DEPLOYMENT_MODE=single-tenant
SINGLE_TENANT_ID=family-local-001

# Mitgelieferte Dienste (Redis, Virenscanner); zentrale Dienste aus
REDIS_ENABLED=true
CLAMAV_ENABLED=true
CLAMAV_HOST=lunafamily-clamav
CLAMAV_PORT=3310
CONTROLPANEL_ENABLED=false
# Eigener Mailserver für Mails an Familienmitglieder: in der App unter
# Einstellungen → Mailserver einrichten (oder SMTP_HOST/SMTP_USER hier, Vorrang).

# Field-Level PII-Verschlüsselung (AES-256-GCM) — einmalig generiert, niemals ändern!
ENCRYPTION_KEY=$(openssl rand -hex 32)
ENCRYPTION_SALT=$(openssl rand -hex 16)
CRYPTO_ENCRYPTION_KEY=$(openssl rand -hex 32)

# Lizenz-Server (Heartbeat / Phone-Home)
LICENSE_SERVER_URL=$ACTIVATION_URL

# Microsoft-OAuth-Relay (optional)
OAUTH2_RELAY_CALLBACK_URL=${OAUTH_RELAY_URL}

# WhatsApp (optional, nur bei lizenziertem Modul) — Evolution API läuft als
# eigener Container im selben Compose-Stack, Backend erreicht ihn intern über
# den Docker-DNS-Namen (nicht über das Internet/die öffentliche Domain).
EVOLUTION_API_URL=http://lunafamily-evolution-api:8080
EVOLUTION_API_KEY=$EVOLUTION_API_KEY_GENERATED
WHATSAPP_WEBHOOK_SECRET=$(openssl rand -hex 32)
PUBLIC_URL=http://lunafamily-backend:4033

# Dauerhafter Ablageort der Dateien (eingehängtes ./uploads, siehe Compose)
STORAGE_LOCAL_PATH=/app/backend/uploads
EOF
  chmod 600 backend.env
  ok "backend.env erzeugt"
else
  ok "backend.env existiert bereits — unverändert übernommen"
fi

# Lizenzserver-Adresse auch in die .env: Compose setzt LICENSE_SERVER_URL mit
# eigenem Vorgabewert und überstimmt damit backend.env. Ohne diese Zeile ging
# der Heartbeat bei abweichendem Lizenzserver an den Standardserver und kam
# als „nicht mehr registriert“ zurück (Kundentest 2026-11-26).
set_env LICENSE_SERVER_URL "$ACTIVATION_URL"

# Integritätsschlüssel des Audit-Protokolls (BSI OPS.1.1.5, HMAC-Kette).
# Ohne ihn schreibt das Backend Einträge ohne Integritätsschutz, und der
# Löschnachweis lässt sich nicht pseudonymisiert führen. Nur ergänzen, wenn er
# fehlt — ein vorhandener Schlüssel darf sich NIE ändern, sonst verifiziert die
# bestehende Kette nicht mehr.
# Schlüssel für verschlüsselte Sicherungen — ohne ihn antwortet jede
# Sicherungs-Route mit 503 (BackupEncryptionService). Nur ergänzen, wenn er
# fehlt: ein geänderter Schlüssel macht bestehende Sicherungen unlesbar.
if ! grep -q '^BACKUP_MASTER_KEY=.\+' backend.env; then
  sed -i '/^BACKUP_MASTER_KEY=$/d' backend.env
  printf '\n# Sicherungs-Schlüssel — einmalig erzeugt, niemals ändern!\nBACKUP_MASTER_KEY=%s\n' \
    "$(openssl rand -hex 32)" >> backend.env
  ok "BACKUP_MASTER_KEY erzeugt"
fi

if ! grep -q '^AUDIT_HMAC_KEY=' backend.env; then
  printf '\n# Audit-Integritätsschlüssel — einmalig erzeugt, niemals ändern!\nAUDIT_HMAC_KEY=%s\n' \
    "$(openssl rand -hex 32)" >> backend.env
  ok "AUDIT_HMAC_KEY erzeugt"
fi

# Blindindex-Schlüssel (Suche in verschlüsselten IBANs/Telefonnummern) —
# getrennt vom Verschlüsselungsschlüssel. Nur ergänzen, wenn er fehlt: Bis
# `blindindex-neu-berechnen` gelaufen ist, findet das Backend den Bestand auch
# unter dem bisherigen Stand.
if ! grep -q '^BLINDINDEX_KEY=.\+' backend.env; then
  sed -i '/^BLINDINDEX_KEY=$/d' backend.env
  printf '\n# Blindindex-Schlüssel — Wechsel nur über BLINDINDEX_KEY_OLD + blindindex-neu-berechnen\nBLINDINDEX_KEY=%s\n' \
    "$(openssl rand -hex 32)" >> backend.env
  ok "BLINDINDEX_KEY erzeugt"
fi

# Adresse für Links in Mails (FRONTEND_URL). Bis 2026-10-21 setzte der
# Installer sie nicht; das Backend fiel auf http://localhost:6173 zurück, und
# jeder Link zum Zurücksetzen des Passworts führte ins Leere. Der Installer
# besitzt den Wert wie TRUST_PROXY_HOPS: Ein erneuter Lauf (anderer
# TLS-Modus, neue Domain) setzt ihn neu; eine eigene Adresse mit --public-url.
# Ohne `hostname -I` (z. B. Alpine) brach der Installer hier still ab (pipefail).
SERVER_IP="$( (hostname -I 2>/dev/null || true) | awk '{print $1}')"
FRONTEND_URL_WERT="$(frontend_url_ableiten)"
if [ -n "$FRONTEND_URL_WERT" ]; then
  # LF_APP_URL ist der neue Name,
  # FRONTEND_URL bleibt eine Fassung lang als Rückfall
  set_backend_env LF_APP_URL "$FRONTEND_URL_WERT"
  set_backend_env FRONTEND_URL "$FRONTEND_URL_WERT"
  ok "Adresse für Links in Mails: $FRONTEND_URL_WERT"
else
  warn "Server-IP nicht ermittelbar — Links in Mails (Passwort zurücksetzen) fehlen."
  warn "Erneut ausführen mit --public-url https://<adresse>."
fi

# Basisdomain des Herstellers (Domain an einer Stelle). Das Backend leitet
# daraus seine Vorgaben ab (get., lizenz., Relay, Audience) — derselbe Wert wie oben im
# Installer. Der Installer besitzt ihn: ein erneuter Lauf setzt ihn neu.
set_backend_env LF_BASE_DOMAIN "$BASE_DOMAIN"

# Ablageort der Dateien für ältere backend.env nachtragen (bis 2026-10-21
# fehlte er; das Backend schrieb ins tmpfs, nach jedem Neustart war alles weg).
# Compose setzt ihn ebenfalls — das hier greift, wenn die Compose-Datei lokal
# geändert ist und der Updater sie deshalb nicht ersetzt.
grep -q '^STORAGE_LOCAL_PATH=.\+' backend.env || set_backend_env STORAGE_LOCAL_PATH /app/backend/uploads

# Virenscanner (lunafamily-clamav) für ältere backend.env einschalten — bis
# 2026-11 stand dort CLAMAV_ENABLED=false, ohne Scanner lehnt das Backend
# jeden Upload ab. Compose setzt die Werte ebenfalls (Vorrang); das hier hält
# backend.env stimmig und greift bei lokal geänderter Compose-Datei.
set_backend_env CLAMAV_ENABLED true
set_backend_env CLAMAV_HOST lunafamily-clamav
set_backend_env CLAMAV_PORT 3310

# Registry-Variable für Compose persistieren (Updater & Pull nutzen sie)
registry_festhalten

# EVOLUTION_API_KEY auch in .env (für docker-compose-Variablensubstitution im
# lunafamily-evolution-api-Container — env_file gilt nur fürs Backend, nicht
# für Compose selbst) — muss mit dem Wert in backend.env übereinstimmen.
if [ -n "${EVOLUTION_API_KEY_GENERATED:-}" ]; then
  grep -q '^EVOLUTION_API_KEY=' .env 2>/dev/null || printf 'EVOLUTION_API_KEY=%s\n' "$EVOLUTION_API_KEY_GENERATED" >> .env
elif ! grep -q '^EVOLUTION_API_KEY=.\+' .env 2>/dev/null && grep -q '^EVOLUTION_API_KEY=.\+' backend.env 2>/dev/null; then
  # Erstlauf nach backend.env abgebrochen: Ohne den Wert in .env startet
  # Compose gar nicht mehr (2026-11-23 auf der Testinstanz gefunden).
  grep '^EVOLUTION_API_KEY=' backend.env | head -n1 >> .env
fi

# ─── Prüfwerkzeug und Begleitdateien ─────────────────────────────────────────
# Compose-Datei und Caddyfile bestimmen, wie LunaFamily auf diesem Server läuft.
# Sie kommen deshalb nicht per Download, sondern aus dem signierten
# Migrate-Abbild — aus genau dem Digest, dessen Signatur geprüft wurde (wie
# beim Updater). Ohne gültige Signatur keine Installation. Nur --assets
# (eigener Ordner, Wahl des Betreibers) umgeht das.
COSIGN_VERSION="v2.6.5"
COSIGN_SHA256_AMD64="c3b4f5410e608af03a5eb0aaac84a4313d8da131248e08ff1759ac70c79d1644"
COSIGN_SHA256_ARM64="426193b4c5da4d4d643e822f48fe0cc8a476ca1782a272704831f5a0cef716d7"

# cosign in fester Version mit fester Prüfsumme. Rückgabe 1 = nicht verfügbar.
cosign_bereitstellen() {
  command -v cosign >/dev/null 2>&1 && return 0
  [ "$(id -u)" -eq 0 ] || return 1
  local arch soll tmp
  case "$(uname -m)" in
    x86_64|amd64)  arch=amd64; soll="$COSIGN_SHA256_AMD64" ;;
    aarch64|arm64) arch=arm64; soll="$COSIGN_SHA256_ARM64" ;;
    *) return 1 ;;
  esac
  tmp="$(mktemp)"
  if curl -fsSL --proto '=https' --proto-redir '=https' "https://github.com/sigstore/cosign/releases/download/${COSIGN_VERSION}/cosign-linux-${arch}" -o "$tmp" \
     && [ "$(sha256sum "$tmp" | cut -d' ' -f1)" = "$soll" ]; then
    install -m 755 "$tmp" /usr/local/bin/cosign; rm -f "$tmp"; return 0
  fi
  rm -f "$tmp"; return 1
}

# Setzt BEGLEIT_VERZ (0700, wird am Ende entfernt) mit docker-compose.onprem.yml
# und — falls im Abbild — Caddyfile.onprem.
begleitdateien_aus_abbild() {
  local abbild="${REGISTRY}/lunafamily-migrate:onprem" digest cid
  cosign_bereitstellen \
    || die "Das Prüfwerkzeug cosign ${COSIGN_VERSION} ließ sich nicht einrichten (Internet? Architektur $(uname -m)?). Ohne Prüfung wird nichts installiert."
  if [ "${KEIN_PULL:-false}" != "true" ] && [ "${LF_KEIN_PULL:-}" != "1" ]; then
    docker pull -q "$abbild" >/dev/null || die "Programmpaket $abbild nicht ladbar (Netzwerk/Registry-Zugang prüfen)."
  fi
  digest="$(docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$abbild" 2>/dev/null \
            | grep -F "${REGISTRY}/lunafamily-migrate@sha256:" | head -n1)"
  [ -n "$digest" ] || die "Kennung (Digest) von $abbild nicht ermittelbar — ohne sie keine Signaturprüfung."
  cosign initialize >/dev/null 2>&1 || true
  cosign verify "$digest" \
      --certificate-identity-regexp "$SIGNIER_IDENTITAET" \
      --certificate-oidc-issuer "$SIGNIER_ISSUER" >/dev/null 2>&1 \
    || die "Signatur des Programmpakets nicht bestätigt ($digest). Es wurde nichts installiert. Bitte support@lunafamily.eu melden."
  ok "Signatur geprüft: ${digest##*@}"
  BEGLEIT_VERZ="$(mktemp -d)"; chmod 700 "$BEGLEIT_VERZ"
  trap 'rm -rf "${BEGLEIT_VERZ:-/nonexistent}"' EXIT
  cid="$(docker create "$digest" 2>/dev/null)" || die "Programmpaket nicht anlegbar."
  docker cp "$cid:/onprem/docker-compose.onprem.yml" "$BEGLEIT_VERZ/docker-compose.onprem.yml" >/dev/null 2>&1 \
    || { docker rm "$cid" >/dev/null 2>&1; die "Compose-Datei fehlt im Programmpaket."; }
  docker cp "$cid:/onprem/Caddyfile.onprem" "$BEGLEIT_VERZ/Caddyfile.onprem" >/dev/null 2>&1 || true
  docker rm "$cid" >/dev/null 2>&1 || true
}

# ─── 5. Compose-Stack & ggf. Caddy übernehmen ────────────────────────────────
if [ -n "$ASSET_VERZ" ]; then
  step "Compose-Stack aus $ASSET_VERZ übernehmen"
  install -m 644 "$ASSET_VERZ/docker-compose.onprem.yml" "$COMPOSE_FILE" || die "Konnte $COMPOSE_FILE nicht kopieren."
else
  step "Compose-Stack aus dem signaturgeprüften Programmpaket holen"
  begleitdateien_aus_abbild
  install -m 644 "$BEGLEIT_VERZ/docker-compose.onprem.yml" "$COMPOSE_FILE" || die "Konnte $COMPOSE_FILE nicht übernehmen."
fi
ok "$COMPOSE_FILE übernommen"

# ─── 5b. TLS ─────────────────────────────────────────────────────────────────
# TLS ist die Vorgabe, nicht die Option. Bis zum 2026-09-11 lieferte ein Lauf ohne --domain die
# Anwendung unverschluesselt auf Port 80 aus, und die Abschlussmeldung nannte
# diese http://-Adresse als regulaeren Zugang — Anmeldedaten, Kalender und
# Gesundheitsdaten liefen im Klartext durchs Heimnetz.
#
# In BEIDEN TLS-Varianten liegt das Frontend nur noch auf 127.0.0.1:8080;
# erreichbar von aussen ist ausschliesslich Caddy auf 80/443. Ein von aussen
# erreichbarer Klartext-Port bleibt damit nur bei --plain-http uebrig, und den
# muss der Betreiber ausdruecklich verlangen.
COMPOSE_PROFILE_ARGS=()
case "$TLS_MODE" in
  acme)
    step "HTTPS aktivieren für $DOMAIN (Caddy + Let's Encrypt)"
    if [ -n "$ASSET_VERZ" ]; then
      install -m 644 "$ASSET_VERZ/Caddyfile.onprem" Caddyfile || die "Konnte Caddyfile.onprem nicht kopieren."
    else
      [ -f "$BEGLEIT_VERZ/Caddyfile.onprem" ] \
        || die "Das Programmpaket enthält noch keine Caddyfile (ältere Ausgabe). Bitte später erneut versuchen oder support@lunafamily.eu melden."
      install -m 644 "$BEGLEIT_VERZ/Caddyfile.onprem" Caddyfile || die "Konnte Caddyfile.onprem nicht übernehmen."
    fi
    set_env LF_DOMAIN "$DOMAIN"
    [ -n "$ADMIN_EMAIL" ] && set_env LF_ACME_EMAIL "$ADMIN_EMAIL"
    set_env FRONTEND_BIND 127.0.0.1
    set_env FRONTEND_HTTP_PORT 8080
    set_env TRUST_PROXY_HOPS 2   # Caddy → nginx → Backend
    COMPOSE_PROFILE_ARGS=(--profile with-tls)
    ok "Caddy-Profil aktiviert (Let's Encrypt für $DOMAIN, HSTS an)"
    ;;

  internal)
    step "HTTPS aktivieren (selbst ausgestelltes Zertifikat)"
    # Bewusst hier geschrieben: Der Installer selbst ist signiert, die Datei
    # ist kurz genug, um sie mitzuliefern.
    #
    # Kein HSTS: Der Zugang laeuft ueber eine IP-Adresse, und fuer IP-Adressen
    # gilt HSTS ohnehin nicht. Auf einen spaeter vergebenen Hostnamen gesetzt
    # wuerde es den Browser dauerhaft an ein selbst ausgestelltes Zertifikat
    # binden und den Umstieg auf --domain zur Fehlersuche machen.
    cat > Caddyfile <<'CADDY'
# ============================================================================
# LunaFamily On-Premise — Caddy ohne oeffentliche Domain
# ============================================================================
# Vom Installer geschrieben (install.sh, TLS_MODE=internal). Caddy stellt ueber
# seine eingebaute lokale CA selbst ein Zertifikat fuer den angefragten Namen
# bzw. die IP aus. Der Browser warnt einmalig vor dem unbekannten Aussteller;
# die Verbindung ist trotzdem verschluesselt.
#
# Die lokale CA liegt im Volume caddy_data unter
# pki/authorities/local/root.crt — wer die Warnung loswerden will, importiert
# sie einmalig als vertrauenswuerdige Wurzel.
# ============================================================================

:443 {
	encode gzip
	# on_demand: Ohne Hostnamen im Site-Block weiss Caddy nicht, fuer welchen
	# Namen es das Zertifikat ausstellen soll — der TLS-Handschlag brach mit
	# „internal error“ ab, HTTPS ging nie (gefunden 2026-09-29). Ausgestellt
	# wird nur von der eigenen lokalen CA fuer den angefragten Namen/die IP;
	# Caddys Warnung „no protections“ betrifft hier nur lokale Zertifikate.
	tls internal {
		on_demand
	}
	reverse_proxy lunafamily-frontend:80
}

# Port 80 nur zur Weiterleitung — nichts wird hier unverschluesselt ausgeliefert.
:80 {
	redir https://{host}{uri} permanent
}
CADDY
    set_env FRONTEND_BIND 127.0.0.1
    set_env FRONTEND_HTTP_PORT 8080
    set_env TRUST_PROXY_HOPS 2   # Caddy → nginx → Backend
    COMPOSE_PROFILE_ARGS=(--profile with-tls)
    ok "Caddy-Profil aktiviert (eigenes Zertifikat, Port 80 leitet auf 443 um)"
    ;;

  none)
    warn "--plain-http: die Anwendung wird UNVERSCHLUESSELT auf Port ${HTTP_PORT_ARG:-80} ausgeliefert."
    warn "Das ist nur vertretbar, wenn ein eigener TLS-Terminator davorsteht."
    if [ -n "$HTTP_PORT_ARG" ]; then
      # Reverse Proxy auf demselben Rechner: nur lokal erreichbar.
      set_env FRONTEND_BIND 127.0.0.1
      set_env FRONTEND_HTTP_PORT "$HTTP_PORT_ARG"
    else
      set_env FRONTEND_BIND 0.0.0.0
      set_env FRONTEND_HTTP_PORT 80
    fi
    # Nur nginx vor dem Backend — es sei denn, ein eigener TLS-Terminator
    # steht davor, dann ist es einer mehr. Eine https://-Adresse unter
    # --public-url verrät ihn; sonst gilt 1, oder ausdrücklich --proxy-hops.
    PROXY_HOPS_WERT="$(proxy_hops_ableiten)"
    if [ "$PROXY_HOPS_WERT" = 1 ] && printf '%s' "$PUBLIC_URL_ARG" | grep -q '^https://'; then
      warn "--proxy-hops 1, aber --public-url ist https:// — steht doch ein Terminator davor,"
      warn "sieht das Backend nur dessen IP: Login-Sperre und Begrenzungen träfen alle gemeinsam."
    fi
    set_env TRUST_PROXY_HOPS "$PROXY_HOPS_WERT"
    ;;
esac

# Scanner-Eingang im Heimnetz (Vorgabe der Compose-Datei: nur 127.0.0.1)
[ -n "$SCANNER_BIND_ARG" ] && set_env SCANNER_BIND "$SCANNER_BIND_ARG"

set_env OCR_ENGINE "$OCR_ENGINE_WAHL"
if [ "$OCR_ENGINE_WAHL" = paddle ]; then ok "Texterkennung: PaddleOCR (CPU mit AVX)"
else ok "Texterkennung: Tesseract$(cpu_hat_avx || printf ' (CPU ohne AVX)')"; fi

if [ "$KEIN_START" = "true" ]; then
  ok "Eingerichtet ohne Start (--kein-start) in $INSTALL_DIR."
  printf '   Nach der Datenübernahme install.sh mit denselben Optionen erneut aufrufen\n'
  printf '   (ohne --kein-start, ohne --code/--recover) — dann wird gestartet.\n'
  exit 0
fi

# ─── 6. Starten ──────────────────────────────────────────────────────────────
# --kein-pull / LF_KEIN_PULL=1: Images liegen schon lokal (z. B. per docker load
# ohne Registry-Zugang). Gezogen wird trotzdem, was geht; Fehlschläge zählen
# nicht. Gestartet wird mit --pull never — fehlt ein Image lokal, bricht der
# Start klar ab statt mit einem anderen Stand zu laufen.
[ "${LF_KEIN_PULL:-}" = "1" ] && KEIN_PULL="true"
UP_PULL=()
if [ "${KEIN_PULL:-false}" = "true" ]; then
  step "Images ziehen, soweit erreichbar (--kein-pull: lokale Images zählen)"
  docker compose -f "$COMPOSE_FILE" "${COMPOSE_PROFILE_ARGS[@]}" pull --ignore-pull-failures \
    || warn "Nicht alle Images ließen sich ziehen — es gelten die lokal vorhandenen."
  UP_PULL=(--pull never)
else
  step "Images ziehen (kann beim ersten Mal dauern)"
  docker compose -f "$COMPOSE_FILE" "${COMPOSE_PROFILE_ARGS[@]}" pull \
    || die "docker compose pull fehlgeschlagen (Registry-Login/Netzwerk prüfen)."
fi

step "Stack starten"
docker compose -f "$COMPOSE_FILE" "${COMPOSE_PROFILE_ARGS[@]}" up -d "${UP_PULL[@]}" \
  || die "docker compose up fehlgeschlagen${KEIN_PULL:+ (--kein-pull: fehlt ein Image lokal?)}."

# ─── 7. Health-Check abwarten ────────────────────────────────────────────────
step "Warte auf Backend (Health-Check)"
HEALTH_URL="http://127.0.0.1:4033/api/health"
# Wartezeit in Sekunden (LF_HEALTH_WARTEN, Vorgabe 180): langsame Rechner bzw.
# große Bestände brauchen beim ersten Start länger.
ATTEMPTS=$(( ${LF_HEALTH_WARTEN:-180} / 3 ))
i=0
until curl -fsS "$HEALTH_URL" >/dev/null 2>&1; do
  i=$((i + 1))
  if [ "$i" -ge "$ATTEMPTS" ]; then
    warn "Backend wurde nach $((ATTEMPTS * 3))s nicht gesund. Platte: $(df --output=pcent / | tail -1 | tr -d ' ') belegt (ab 90 % meldet das Backend „krank“). Logs prüfen:"
    printf '   Letzte Antwort: %s\n' "$(curl -sS -o /dev/null -w 'HTTP %{http_code}' --max-time 5 "$HEALTH_URL" 2>&1 | head -1)"
    printf '   Container-Status: %s\n' "$(docker inspect -f '{{.State.Health.Status}}' lunafamily-backend 2>/dev/null || echo unbekannt)"
    printf '   docker compose -f %s logs -f lunafamily-backend\n' "$COMPOSE_FILE"
    die "Health-Check fehlgeschlagen."
  fi
  sleep 3
done
ok "Backend ist gesund"
printf '   Hinweis: Der Virenscanner lädt beim ersten Start seine Signaturen\n'
printf '   (einige Minuten). Bis dahin sind Datei-Uploads noch nicht möglich.\n'

# ─── 7b. Wächter für den Werks-Reset (Familie löschen) ───────────────────────
# Nach der Familienlöschung legt das Backend data/werksreset-angefordert ab;
# den Rest (Datenbank neu) macht der migrate-Container beim nächsten
# `docker compose up -d` (abo-ein-kanal 12.1/12.2). Dieser systemd-Wächter
# löst das sofort aus, statt auf den Betreiber zu warten. Ohne systemd/root
# zeigt die Anwendung den Befehl selbst an.
werksreset_waechter_einrichten() {
  local verz="$1" datei="$2" profile="$3"
  command -v systemctl >/dev/null 2>&1 || { warn "Kein systemd — Werks-Reset-Wächter nicht eingerichtet (Befehl steht dann in der Anwendung)."; return 0; }
  [ "$(id -u)" -eq 0 ] || { warn "Nicht als root — Werks-Reset-Wächter nicht eingerichtet."; return 0; }
  cat > /etc/systemd/system/lunafamily-werksreset.path <<UNIT
[Unit]
Description=LunaFamily: Werks-Reset nach der Familienlöschung erkennen

[Path]
PathExists=${verz}/data/werksreset-angefordert

[Install]
WantedBy=multi-user.target
UNIT
  cat > /etc/systemd/system/lunafamily-werksreset.service <<UNIT
[Unit]
Description=LunaFamily: Werks-Reset ausführen (migrate löscht und legt die Datenbank neu an)
After=docker.service

[Service]
Type=oneshot
WorkingDirectory=${verz}
# up -d startet den beendeten migrate-Container erneut; danach warten, bis das
# Backend die Marke weggeräumt hat (höchstens 10 Minuten), damit der Wächter
# nicht im Kreis läuft.
ExecStart=/bin/sh -c 'docker compose -f ${datei} ${profile} up -d; i=0; while [ -e ${verz}/data/werksreset-angefordert ] && [ \$i -lt 60 ]; do sleep 10; i=\$((i+1)); done; if [ -e ${verz}/data/werksreset-angefordert ]; then echo "Werks-Reset haengt seit 10 Minuten: bitte docker compose logs migrate backend pruefen (der Waechter versucht es erneut)" >&2; fi'
UNIT
  systemctl daemon-reload && systemctl enable --now lunafamily-werksreset.path >/dev/null 2>&1 \
    && ok "Werks-Reset-Wächter eingerichtet (systemd)" \
    || warn "Werks-Reset-Wächter konnte nicht aktiviert werden."
}
werksreset_waechter_einrichten "$INSTALL_DIR" "$COMPOSE_FILE" "${COMPOSE_PROFILE_ARGS[*]:-}"

# Sicherung einspielen: Das Backend hat keinen Eigentümer-Zugang. Es legt den
# entschlüsselten Dump und data/einspielen-angefordert ab; dieser Wächter startet
# migrate im Modus `einspielen` (Eigentümer) und legt dessen letzte Zeile als
# data/einspielen-ergebnis.json ab. Dump und Marke räumt das Backend.
einspielen_waechter_einrichten() {
  local verz="$1" datei="$2" profile="$3"
  command -v systemctl >/dev/null 2>&1 || { warn "Kein systemd — Einspiel-Wächter nicht eingerichtet (Befehl steht dann in der Anwendung)."; return 0; }
  [ "$(id -u)" -eq 0 ] || { warn "Nicht als root — Einspiel-Wächter nicht eingerichtet."; return 0; }
  cat > /etc/systemd/system/lunafamily-einspielen.path <<UNIT
[Unit]
Description=LunaFamily: Sicherung einspielen (Auftrag des Backends erkennen)

[Path]
PathExists=${verz}/data/einspielen-angefordert

[Install]
WantedBy=multi-user.target
UNIT
  cat > /etc/systemd/system/lunafamily-einspielen.service <<UNIT
[Unit]
Description=LunaFamily: Sicherung als Eigentümer einspielen (migrate)
After=docker.service

[Service]
Type=oneshot
WorkingDirectory=${verz}
# Ergebnis = letzte Zeile der migrate-Ausgabe (JSON ohne Inhalte); danach
# warten, bis das Backend die Marke weggeräumt hat (höchstens 10 Minuten).
ExecStart=/bin/sh -c 'docker compose -f ${datei} ${profile} run --rm -T lunafamily-migrate einspielen 2>/dev/null | tail -n 1 > ${verz}/data/einspielen-ergebnis.tmp; mv -f ${verz}/data/einspielen-ergebnis.tmp ${verz}/data/einspielen-ergebnis.json; i=0; while [ -e ${verz}/data/einspielen-angefordert ] && [ \$i -lt 60 ]; do sleep 10; i=\$((i+1)); done'
UNIT
  systemctl daemon-reload && systemctl enable --now lunafamily-einspielen.path >/dev/null 2>&1 \
    && ok "Einspiel-Wächter eingerichtet (systemd)" \
    || warn "Einspiel-Wächter konnte nicht aktiviert werden."
}
einspielen_waechter_einrichten "$INSTALL_DIR" "$COMPOSE_FILE" "${COMPOSE_PROFILE_ARGS[*]:-}"

# ─── 7b. Automatische, signaturgeprüfte Updates ──────────────────────────────
# Ersetzt Watchtower (siehe update-onprem.sh). Der Kunde braucht dafür weder
# GitHub-Zugang noch einen Runner: Er zieht aus derselben Registry wie bei der
# Installation (Zugang vom Lizenzserver, im Docker-Login abgelegt), und jedes
# Abbild wird gegen den eingebetteten Schlüssel geprüft, bevor es läuft.
#   1. cosign installieren (feste Version, feste SHA-256 — dieselbe Hauptversion
#      wie in der CI, die signiert).
#   2. update-onprem.sh aus dem Migrate-Abbild holen, nachdem dessen Signatur
#      stimmt (docker cp, wird hier nicht ausgeführt).
#   3. systemd-Timer alle 15 Minuten: `update-onprem.sh --wenn-fenster` liest
#      den Zeitplan aus LunaFamily (Einstellungen → System-Update; Vorgabe
#      „nur benachrichtigen“, K-U1) und installiert nur im gewählten Fenster
#      oder auf „Jetzt aktualisieren“ — vorher Platz-Schutz und Sicherung.
#      Kennt der geholte Updater --wenn-fenster noch nicht (älteres Abbild),
#      bleibt es beim täglichen Timer von früher.
# Abschalten: systemctl disable --now lunafamily-update.timer

updater_einrichten() {
  local verz="$1" datei="$2" profile="$3"
  command -v systemctl >/dev/null 2>&1 || { warn "Kein systemd — automatische Updates nicht eingerichtet (Update von Hand: $verz/update-onprem.sh)."; return 0; }
  [ "$(id -u)" -eq 0 ] || { warn "Nicht als root — automatische Updates nicht eingerichtet."; return 0; }

  # 1. cosign (schon bei Schritt 5 bereitgestellt, außer mit --assets)
  cosign_bereitstellen || { warn "cosign nicht verfügbar — keine automatischen Updates."; return 0; }

  # 2. Updater aus dem geprüften Migrate-Abbild
  local abbild="${REGISTRY}/lunafamily-migrate:onprem" cid
  cosign initialize >/dev/null 2>&1 || true   # TUF-Wurzel (Fulcio/Rekor) für keyless-Verify
  if ! cosign verify "$abbild" \
         --certificate-identity-regexp "$SIGNIER_IDENTITAET" \
         --certificate-oidc-issuer "$SIGNIER_ISSUER" >/dev/null 2>&1; then
    warn "Signatur von $abbild nicht bestätigt — Updater nicht installiert, keine automatischen Updates."
    return 0
  fi
  cid="$(docker create "$abbild" 2>/dev/null)" || { warn "Migrate-Abbild nicht anlegbar — keine automatischen Updates."; return 0; }
  if docker cp "$cid:/onprem/update-onprem.sh" "$verz/update-onprem.sh" >/dev/null 2>&1; then
    chmod 700 "$verz/update-onprem.sh"
  else
    docker rm "$cid" >/dev/null 2>&1 || true
    warn "update-onprem.sh steckt noch nicht im Migrate-Abbild — keine automatischen Updates (Abbild ist älter als diese Installer-Fassung)."
    return 0
  fi
  docker rm "$cid" >/dev/null 2>&1 || true

  # 3. Timer. COMPOSE_PROFILES gibt dem Updater das Profil mit (with-tls → Caddy).
  local env_profile=""
  case "$profile" in *with-tls*) env_profile="Environment=COMPOSE_PROFILES=with-tls" ;; esac
  if grep -q -- '--wenn-fenster' "$verz/update-onprem.sh"; then
    # Zeitfenster aus LunaFamily: alle 15 Minuten nachsehen (Anforderungen,
    # Fenster, Bewährung, Status). Der Updater schreibt die Einheiten selbst
    # (eine Quelle, dieselbe, mit der er Bestandsinstallationen umstellt).
    COMPOSE_FILE="${verz}/${datei}" COMPOSE_PROFILES="${env_profile#Environment=COMPOSE_PROFILES=}" \
      "$verz/update-onprem.sh" --timer-einrichten >/dev/null 2>&1 \
      && ok "Automatische Updates eingerichtet (Zeitfenster in LunaFamily: Einstellungen → System-Update; Vorgabe nur benachrichtigen; Protokoll: journalctl -u lunafamily-update)" \
      || warn "Update-Timer konnte nicht aktiviert werden."
    return 0
  fi
  # Älterer Updater ohne Zeitfenster: täglicher Timer wie bisher
  cat > /etc/systemd/system/lunafamily-update.service <<UNIT
[Unit]
Description=LunaFamily: signaturgeprüfte Aktualisierung (update-onprem.sh)
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
WorkingDirectory=${verz}
Environment=COMPOSE_FILE=${verz}/${datei}
${env_profile}
ExecStart=${verz}/update-onprem.sh
TimeoutStartSec=30min
UNIT
  cat > /etc/systemd/system/lunafamily-update.timer <<UNIT
[Unit]
Description=LunaFamily: täglich nach neuen, signierten Abbildern suchen

[Timer]
OnCalendar=*-*-* 03:00:00
RandomizedDelaySec=2h
Persistent=true

[Install]
WantedBy=timers.target
UNIT
  systemctl daemon-reload && systemctl enable --now lunafamily-update.timer >/dev/null 2>&1 \
    && ok "Automatische Updates eingerichtet (täglich ab 03:00, signaturgeprüft; Protokoll: journalctl -u lunafamily-update)" \
    || warn "Update-Timer konnte nicht aktiviert werden."
}
updater_einrichten "$INSTALL_DIR" "$COMPOSE_FILE" "${COMPOSE_PROFILE_ARGS[*]:-}"

# ─── 8. Abschluss ────────────────────────────────────────────────────────────
[ -n "$SERVER_IP" ] || SERVER_IP="<server-ip>"

# Keine http://-Adresse als regulärer Zugang mehr. Ohne TLS wird
# sie zwar noch genannt — sie ist dann der einzige Weg — aber mit einem
# Warnblock davor, der sagt, was das bedeutet.
case "$TLS_MODE" in
  acme)     ACCESS_URL="https://$DOMAIN" ;;
  internal) ACCESS_URL="https://$SERVER_IP" ;;
  none)     ACCESS_URL="http://$SERVER_IP" ;;
esac
[ -n "$PUBLIC_URL_ARG" ] && ACCESS_URL="$PUBLIC_URL_ARG"

if [ "$TLS_MODE" = "internal" ]; then
  cat <<EOF

${YELLOW}────────────────────────────────────────────────────────────────${NC}
${YELLOW}  Hinweis zum Zertifikat${NC}
${YELLOW}────────────────────────────────────────────────────────────────${NC}

  Die Verbindung ist verschlüsselt, aber das Zertifikat hat LunaFamily
  selbst ausgestellt. Der Browser warnt deshalb beim ersten Aufruf
  ("Verbindung nicht sicher") — das ist hier erwartbar.

  Warnung dauerhaft loswerden, zwei Wege:
    1. Eigene Domain verwenden und neu installieren mit --domain <domain>
       (dann holt Caddy ein öffentlich anerkanntes Zertifikat).
    2. Die lokale Wurzel einmalig im Betriebssystem/Browser vertrauen:
       docker compose -f $COMPOSE_FILE cp \
         lunafamily-caddy:/data/caddy/pki/authorities/local/root.crt \
         ./lunafamily-root.crt

EOF
fi

# ─── Sicherheits-Check ───────────────────────────────────────────────────────
# Prüft nach dem Start, was der Installer nicht erzwingen kann, und warnt —
# bricht nie ab. Rechte von Geheimnissen werden still korrigiert.
sicherheits_check() {
  local f modus ziel quelle typen roh bind port offen=""
  step "Sicherheits-Check"

  # 1. Geheimnisse und Lizenzdaten: nie für alle lesbar (Gruppe 640 ist für
  #    db_app_password/redis_password gewollt, siehe oben)
  for f in .env backend.env secrets/* data/*.json data/license.lic; do
    [ -f "$f" ] || continue
    modus="$(stat -c '%a' "$f" 2>/dev/null)" || continue
    if [ "${modus: -1}" != "0" ]; then
      chmod o-rwx "$f" && warn "$f war für alle lesbar ($modus) — korrigiert."
    fi
  done
  ok "Geheimnisse und Lizenzdaten nur für den Dienst lesbar"

  # 2. Sicherungen nur verschlüsselt: offene Dumps im Sicherungsordner melden
  offen="$(find backups update-sicherungen -type f \( -name '*.sql' -o -name '*.dump' -o -name '*.tar' -o -name '*.gz' \) 2>/dev/null | head -3)"
  if [ -n "$offen" ]; then
    warn "Unverschlüsselte Sicherungsdateien gefunden (z. B. $(printf '%s' "$offen" | head -1)). Bitte verschlüsselt ablegen oder löschen."
  else
    ok "Sicherungen liegen nur verschlüsselt vor"
  fi

  # 3. Von außen erreichbar nur 80/443 (Scanner-Eingang 4034 nur im Heimnetz)
  offen=""
  while read -r roh; do
    for bind in $(printf '%s' "$roh" | grep -oE '([0-9.]+|\[[0-9a-f:]*\]):[0-9]+->' | sed 's/->$//'); do
      port="${bind##*:}"; ziel="${bind%:*}"
      case "$ziel" in 127.*|"[::1]") continue ;; esac
      case "$port" in 80|443) continue ;; esac
      if [ "$port" = "4034" ] && printf '%s' "$ziel" | grep -Eq '^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)'; then continue; fi
      offen="$offen $ziel:$port"
    done
  done < <(docker ps --filter 'name=^lunafamily-' --format '{{.Ports}}' 2>/dev/null)
  if [ -n "$offen" ]; then
    warn "Zusätzlich nach außen geöffnet:$offen — vorgesehen sind nur 80 und 443."
  else
    ok "Nach außen nur 80/443 geöffnet"
  fi

  # 4. Festplattenverschlüsselung: nur Hinweis (Daten liegen in $INSTALL_DIR
  #    und in den Docker-Volumes)
  if command -v findmnt >/dev/null 2>&1 && command -v lsblk >/dev/null 2>&1; then
    typen=""
    for ziel in "$INSTALL_DIR" "$(docker info -f '{{.DockerRootDir}}' 2>/dev/null)"; do
      [ -n "$ziel" ] && [ -e "$ziel" ] || continue
      quelle="$(findmnt -no SOURCE -T "$ziel" 2>/dev/null | sed 's/\[.*//')"
      [ -b "$quelle" ] || { typen="${typen}unbekannt "; continue; }
      lsblk -s -no TYPE "$quelle" 2>/dev/null | grep -q crypt && typen="${typen}crypt " || typen="${typen}offen "
    done
    case "$typen" in
      *offen*) warn "Die Festplatte mit den Familiendaten ist nicht verschlüsselt. Wir empfehlen eine Festplattenverschlüsselung (z. B. LUKS), damit bei Diebstahl des Geräts niemand die Daten lesen kann." ;;
      *crypt*) ok "Familiendaten liegen auf einer verschlüsselten Festplatte" ;;
      *) warn "Ob die Festplatte verschlüsselt ist, ließ sich nicht feststellen. Wir empfehlen eine Festplattenverschlüsselung (z. B. LUKS)." ;;
    esac
  fi
}
sicherheits_check

if [ "$TLS_MODE" = "none" ]; then
  cat <<EOF

${RED}════════════════════════════════════════════════════════════════${NC}
${RED}  ⚠️  KEINE VERSCHLÜSSELUNG — nur mit eigenem TLS-Terminator${NC}
${RED}════════════════════════════════════════════════════════════════${NC}

  Diese Installation liefert auf Port 80 unverschlüsselt aus. Ohne einen
  vorgeschalteten TLS-Terminator laufen Anmeldedaten, Kalender, Gesundheits-
  und Kontaktdaten der Familie im Klartext durch das Netz — jedes Gerät im
  selben Netz kann mitlesen und Sitzungen übernehmen.

  Über das Netz dürfen so KEINE Familiendaten übertragen werden.

  Hinter dem eigenen Terminator prüfen:
    - Links in Mails (Passwort zurücksetzen) zeigen auf:  ${FRONTEND_URL_WERT:-<keine>}
      Stimmt das nicht: erneut mit --public-url https://<adresse> ausführen.
    - Proxys vor dem Backend (TRUST_PROXY_HOPS):          ${PROXY_HOPS_WERT}
      Terminator + nginx = 2. Steht der Wert zu niedrig, sieht das Backend
      nur die IP des Terminators: Die Login-Sperre nach fünf Fehlversuchen
      sperrt dann die ganze Familie. Ändern mit --proxy-hops <N>.

  Verschlüsselung nachrüsten:
    - Eigene Domain:     erneut mit --domain <domain> --email <mail> ausführen
    - Ohne Domain:       erneut ohne --plain-http ausführen (Caddy stellt dann
                         selbst ein Zertifikat aus)

EOF
fi

cat <<EOF

${GREEN}════════════════════════════════════════════════════════════════${NC}
${GREEN}  ✅ LunaFamily On-Premise läuft!${NC}
${GREEN}════════════════════════════════════════════════════════════════${NC}

  Öffne im Browser:   ${BLUE}${ACCESS_URL}${NC}
  Dort führt dich der Einrichtungs-Assistent durch Registrierung (oder Code,
  Wiederherstellung, Umzug) und das Inhaber-Konto.
${EINRICHTUNGSCODE:+
  ${YELLOW}Einrichtungscode:   ${EINRICHTUNGSCODE}${NC}
  Der Assistent fragt als Erstes danach. Er steht nur hier — bitte notieren.
  Verloren? Neu erzeugen mit:
    docker exec lunafamily-backend /nodejs/bin/node dist/backend/src/cli/einrichtungscode.js
}
  Verzeichnis:        $INSTALL_DIR
  Update:             sudo $INSTALL_DIR/update-onprem.sh   (prüft die Signatur; oder in LunaFamily: Einstellungen → System-Update)
  Logs:               docker compose -f $COMPOSE_FILE logs -f
  Stoppen:            docker compose -f $COMPOSE_FILE down

EOF

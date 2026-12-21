#!/usr/bin/env bash
# =============================================================================
# Geprüfte Aktualisierung einer On-Premise-Installation
# =============================================================================
# Ersetzt Watchtower.
#
# WAS VORHER PASSIERTE
# --------------------
# `containrrr/watchtower` zog jede Nacht um 03:00 Uhr das Tag `:onprem` und
# startete die Container damit neu. Ein Tag ist ein Zeiger, kein Inhalt: Wer
# `:onprem` in der Registry überschreiben kann, hat binnen 24 Stunden Code auf
# jeder On-Premise-Installation ausgeführt — ohne Zutun des Kunden und ohne
# dass irgendetwas geprüft worden wäre.
#
# Die Signaturprüfung im Git-Pfad half dagegen nicht: Der
# On-Premise-Kunde aktualisiert über Container, nicht über git.
#
# WAS JETZT PASSIERT
# ------------------
# 1. Der Digest hinter `:onprem` wird aufgelöst — der Inhalt, nicht der Zeiger.
# 2. `cosign verify` prüft die Signatur KEYLESS gegen die Signier-Identität (OIDC).
# 3. Erst danach wird gezogen und neu gestartet, und zwar auf dem Digest.
#
# Fehlt der Schlüssel oder schlägt die Prüfung fehl, bricht der Lauf ab und die
# Installation bleibt, wie sie ist. Eine alte, laufende Fassung ist besser als
# eine neue, deren Herkunft niemand kennt.
#
# EINRICHTUNG
# -----------
#   (keyless — kein Schlüssel; geprüft wird die Workflow-Identität, s. u.)
#   cosign                       im PATH (https://docs.sigstore.dev/cosign/)
#
# Aufruf (Update im Zeitfenster):
#   update-onprem.sh --wenn-fenster   systemd-Timer alle 15 min (install.sh);
#                                     Zeitfenster, „Jetzt“, „Zurück“ und
#                                     „Wiederherstellen“ kommen aus LunaFamily
#   update-onprem.sh                  sofort aktualisieren (von Hand)
# Vor jedem Update: Platz-Schutz und eine geprüfte, verschlüsselte Sicherung;
# danach 48 h Bewährung, dann werden alte LunaFamily-Abbilder entfernt.
# Einzelheiten im Abschnitt „Update im Zeitfenster“ unten.
#
# COMPOSE-DATEI (seit 2026-10-21)
# -------------------------------
# Die Gesundheitsprüfung steht in der Compose-Datei und überschreibt die des
# Abbilds — ein Fix im Abbild allein erreicht Bestandsinstallationen nie
# (gefunden: „node“ fehlt in distroless, Backend dauerhaft „unhealthy“).
# Deshalb wird die Datei mit erneuert, und zwar NUR aus dem geprüften Digest
# des Migrate-Abbilds (dort liegt sie samt der Liste aller je ausgelieferten
# Fassungen, signiert wie das Abbild). Kein eigener Download.
#   - gleicht die Datei des Kunden einer ausgelieferten Fassung → ersetzen
#     (Sicherung *.bak-<Zeit>, Diff im Protokoll, vorher `compose config`)
#   - sonst: lokal geändert → NICHT ersetzen, melden, Diff zeigen
# Nach dem Neustart wird auf das gesunde Backend gewartet; schlägt das fehl,
# geht es zurück auf die gesicherte Datei und die Abbilder von vorher.
# =============================================================================

set -euo pipefail

COMPOSE_DATEI="${COMPOSE_FILE:-/opt/lunafamily/docker-compose.onprem.yml}"
# Keyless-Signatur (Sigstore/OIDC): geprüft wird gegen die Identität des
# Signier-Workflows, nicht gegen einen Schlüssel. Identität/Issuer an EINER Stelle;
# bei Org-/Repo-Umbenennung hier nachziehen (dann neu signieren).
SIGNIER_IDENTITAET="${LF_SIGNIER_IDENTITAET:-^https://github.com/LunaFamily-AI/LunaFamily/\.github/workflows/onprem-signieren\.yml@refs/(heads/main|tags/.*)\$}"
SIGNIER_ISSUER="${LF_SIGNIER_ISSUER:-https://token.actions.githubusercontent.com}"
# Registry der Installation: Umgebung > REGISTRY= in der .env neben der
# Compose-Datei (schreibt install.sh; Kunden ziehen aus der Registry, deren
# Zugang der Lizenzserver bei der Aktivierung ausgibt) > ghcr.io/lunafamily-ai.
# Ohne diesen Schritt fragte der Updater eine Registry, bei der der Kunde
# gar nicht angemeldet ist. Ein Ziel aus der .env gilt nur, wenn es fest
# eingebaut ist (registry_erlaubt) oder der Betreiber es gewählt hat
# (REGISTRY_VOM_BETREIBER=ja, schreibt install.sh bei LF_REGISTRY).
REGISTRY_AUS_ENV="$(sed -n 's/^REGISTRY=//p' "$(dirname "$COMPOSE_DATEI")/.env" 2>/dev/null | tail -1 || true)"
REGISTRY_GEWAEHLT="nein"
if [ -n "${REGISTRY:-}" ] || grep -q '^REGISTRY_VOM_BETREIBER=ja$' "$(dirname "$COMPOSE_DATEI")/.env" 2>/dev/null; then REGISTRY_GEWAEHLT="ja"; fi
REGISTRY="${REGISTRY:-${REGISTRY_AUS_ENV:-ghcr.io/lunafamily-ai}}"
# Genau ghcr.io/lunafamily-ai oder ein Host unter lunafamily.eu, ohne Schema und Port
# (Docker spricht sie immer über https an). Gleichlautend in install.sh.
registry_erlaubt() { # registry_erlaubt <Präfix>
    local teil='[a-z0-9]+([._-][a-z0-9]+)*'
    [ "$1" = "ghcr.io/lunafamily-ai" ] && return 0
    [[ "$1" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)*lunafamily\.eu(/${teil})*$ ]]
}
DIENSTE=("lunafamily-backend" "lunafamily-frontend" "lunafamily-migrate" "lunafamily-ocr")

log() { printf '%s [%s] %s\n' "$(date -Iseconds)" "$1" "$2"; }

abbruch() {
    log "ERROR" "$1"
    log "ERROR" "Aktualisierung abgebrochen. Die Installation läuft unverändert weiter."
    exit 1
}


# --- Compose-Abgleich (Funktionen) -------------------------------------------
# Werden nur von main() aufgerufen; Tests binden das Skript per `source` ein
# und rufen sie einzeln auf (main läuft dann nicht, siehe Ende der Datei).

# Compose-Datei und Fassungsliste aus GENAU dem geprüften Digest holen.
# $1 = <registry>/lunafamily-migrate@sha256:…   $2 = Zielverzeichnis
compose_aus_abbild() {
    local abbild="$1" ziel="$2" cid
    case "$abbild" in *@sha256:*) ;; *) log "ERROR" "Compose nur aus einem Digest, nicht aus „$abbild“"; return 1 ;; esac
    docker pull --quiet "$abbild" > /dev/null || return 1
    cid="$(docker create "$abbild")" || return 1
    if docker cp "$cid:/onprem/docker-compose.onprem.yml" "$ziel/docker-compose.onprem.yml" > /dev/null 2>&1 \
        && docker cp "$cid:/onprem/compose-fassungen.sha256" "$ziel/compose-fassungen.sha256" > /dev/null 2>&1; then
        # Den Updater selbst gleich mit (optional; erneuert nach einem
        # erfolgreichen Update, siehe updater_erneuern)
        docker cp "$cid:/onprem/update-onprem.sh" "$ziel/update-onprem.sh" > /dev/null 2>&1 || true
        docker rm "$cid" > /dev/null
        return 0
    fi
    docker rm "$cid" > /dev/null
    return 1
}

# Ausgabe: gleich | ersetzen | lokal_geaendert | uneinig
# $1 = Datei des Kunden   $2 = neue Fassung   $3 = Fassungsliste
compose_abgleichen() {
    local alt neu
    alt="$(sha256sum "$1" | cut -d' ' -f1)"
    neu="$(sha256sum "$2" | cut -d' ' -f1)"
    # Neue Fassung muss selbst in der mitgelieferten Liste stehen (stimmiges Release)
    if ! grep -qx "$neu" "$3"; then echo uneinig; return 0; fi
    if [ "$alt" = "$neu" ]; then echo gleich; return 0; fi
    if grep -qx "$alt" "$3"; then echo ersetzen; else echo lokal_geaendert; fi
}

# Neue Fassung prüfen und einsetzen. Ausgabe (stdout): Pfad der Sicherung.
# $1 = Datei des Kunden   $2 = neue Fassung
compose_ersetzen() {
    local ziel="$1" neu="$2" verz tmp sicherung
    verz="$(dirname "$ziel")"
    tmp="$verz/.docker-compose.onprem.yml.neu.$$"
    cp "$neu" "$tmp"
    chmod --reference="$ziel" "$tmp" 2>/dev/null || true
    chown --reference="$ziel" "$tmp" 2>/dev/null || true
    if ! docker compose --project-directory "$verz" -f "$tmp" config -q > /dev/null 2>&1; then
        rm -f "$tmp"
        # stderr: stdout dieser Funktion ist der Pfad der Sicherung (wird eingefangen)
        log "ERROR" "Neue Compose-Datei besteht die Prüfung (compose config) nicht — die bisherige bleibt." >&2
        return 1
    fi
    sicherung="$ziel.bak-$(date +%Y%m%d%H%M%S)"
    cp -p "$ziel" "$sicherung"
    diff -u "$ziel" "$tmp" | sed 's/^/    /' >&2 || true
    mv "$tmp" "$ziel"
    echo "$sicherung"
}

# Compose-Datei aus einer GEPRÜFTEN Quelle erneuern (Verzeichnis mit
# docker-compose.onprem.yml und compose-fassungen.sha256 — in main() frisch
# aus dem signaturgeprüften Migrate-Digest geholt). Setzt COMPOSE_SICHERUNG.
# $1 = Quellverzeichnis
compose_erneuern() {
    local quelle="$1"
    COMPOSE_SICHERUNG=""
    case "$(compose_abgleichen "$COMPOSE_DATEI" "$quelle/docker-compose.onprem.yml" "$quelle/compose-fassungen.sha256")" in
        gleich)
            log "INFO" "Compose-Datei ist aktuell." ;;
        ersetzen)
            log "INFO" "Compose-Datei wird erneuert (Unterschiede):"
            if COMPOSE_SICHERUNG="$(compose_ersetzen "$COMPOSE_DATEI" "$quelle/docker-compose.onprem.yml")"; then
                log "INFO" "Compose-Datei erneuert, Sicherung: $COMPOSE_SICHERUNG"
            else
                COMPOSE_SICHERUNG=""
            fi ;;
        lokal_geaendert)
            log "WARN" "Compose-Datei ist lokal geändert und wird NICHT ersetzt. Unterschiede zur neuen Fassung:"
            diff -u "$COMPOSE_DATEI" "$quelle/docker-compose.onprem.yml" | sed 's/^/    /' || true
            log "WARN" "Änderungen bitte von Hand übernehmen — die neue Fassung liegt im Migrate-Abbild unter /onprem/." ;;
        *)
            log "WARN" "Compose-Datei im Abbild passt nicht zu dessen Fassungsliste — die bisherige bleibt." ;;
    esac
}

# Abbilder der laufenden Dienste als :vor-update markieren (Rückweg).
# Gibt 1 zurück, wenn kein Dienst lief (Erstinstallation: kein Abbild-Rückweg).
vorstand_merken() {
    local dienst cid bild gemerkt=1
    for dienst in "${DIENSTE[@]}"; do
        cid="$(docker compose -f "$COMPOSE_DATEI" ps -a -q "$dienst" 2>/dev/null | head -n1)"
        [ -n "$cid" ] || continue
        bild="$(docker inspect -f '{{.Image}}' "$cid" 2>/dev/null)" || continue
        docker tag "$bild" "${REGISTRY}/${dienst}:vor-update" && gemerkt=0
    done
    return "$gemerkt"
}

# Auf ein gesundes Backend warten. 0 = gesund.
# Gesund heißt: Docker meldet „healthy“ — oder, falls die Gesundheitsprüfung
# selbst kaputt ist (lokal geänderte Compose-Datei mit altem Befehl), antwortet
# /api/health auf dem Rechner mit 200.
backend_gesund_abwarten() {
    local sekunden="${1:-240}" cid status
    for _ in $(seq 1 $((sekunden / 5))); do
        cid="$(docker compose -f "$COMPOSE_DATEI" ps -q lunafamily-backend 2>/dev/null | head -n1)"
        if [ -n "$cid" ]; then
            status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}ohne{{end}}' "$cid" 2>/dev/null || echo weg)"
            [ "$status" = healthy ] && return 0
            [ "$(docker inspect -f '{{.State.Running}}' "$cid" 2>/dev/null)" = true ] || return 1
            if [ "$status" = unhealthy ] && curl -fsS -m 5 -o /dev/null "${BACKEND_HEALTH_URL:-http://127.0.0.1:4033/api/health}" 2>/dev/null; then
                log "WARN" "Backend antwortet, aber seine Gesundheitsprüfung ist defekt (Compose-Datei lokal geändert?)."
                return 0
            fi
        fi
        sleep 5
    done
    return 1
}

# Rückweg: gesicherte Compose-Datei und Abbilder von vorher.
# $1 = Sicherung der Compose-Datei (leer: nicht ersetzt)   $2 = 0, wenn :vor-update gesetzt
zuruecksetzen() {
    local sicherung="$1" bilder="$2"
    if [ -n "$sicherung" ] && [ -f "$sicherung" ]; then
        cp -p "$sicherung" "$COMPOSE_DATEI"
        log "WARN" "Compose-Datei zurückgesetzt auf $sicherung"
    fi
    if [ "$bilder" = 0 ]; then
        export LUNAFAMILY_BACKEND_REF=":vor-update" LUNAFAMILY_FRONTEND_REF=":vor-update" LUNAFAMILY_MIGRATE_REF=":vor-update" LUNAFAMILY_OCR_REF=":vor-update"
        log "WARN" "Starte die Abbilder von vor dem Update"
    fi
    docker compose -f "$COMPOSE_DATEI" up -d --remove-orphans
}

# Dateien, die ein Backend ohne STORAGE_LOCAL_PATH ins tmpfs geschrieben hat,
# nach ./uploads kopieren — bevor der Neustart sie löscht. `docker cp` sieht
# tmpfs-Mounts nicht, und das distroless-Abbild hat weder Shell noch tar:
# deshalb liest das node im Container jede Datei einzeln aus. Vorhandenes in
# ./uploads wird nicht überschrieben.
TMPFS_UPLOADS=/tmp/lunafamily-uploads
uploads_aus_tmpfs_retten() {
    local verz="$1" cid liste rel ziel anzahl=0
    cid="$(docker compose -f "$COMPOSE_DATEI" ps -q lunafamily-backend 2>/dev/null | head -n1)"
    [ -n "$cid" ] || return 0
    liste="$(mktemp)"
    # Relative Pfade, NUL-getrennt; fehlt das Verzeichnis, ist die Liste leer
    docker exec "$cid" /nodejs/bin/node -e '
        const fs = require("fs"), path = require("path"), wurzel = process.argv[1];
        const gehe = (d) => { for (const e of fs.readdirSync(d, { withFileTypes: true })) {
            const p = path.join(d, e.name);
            if (e.isDirectory()) gehe(p); else if (e.isFile()) process.stdout.write(path.relative(wurzel, p) + "\0");
        } };
        try { gehe(wurzel); } catch {}' "$TMPFS_UPLOADS" > "$liste" 2>/dev/null || { rm -f "$liste"; return 0; }
    while IFS= read -r -d '' rel; do
        case "$rel" in ''|/*|*..*) continue ;; esac
        ziel="$verz/uploads/$rel"
        [ -e "$ziel" ] && continue
        mkdir -p "$(dirname "$ziel")"
        if docker exec "$cid" /nodejs/bin/node -e 'process.stdout.write(require("fs").readFileSync(process.argv[1]))' \
            "$TMPFS_UPLOADS/$rel" > "$ziel.rettung" 2>/dev/null; then
            mv "$ziel.rettung" "$ziel"
            anzahl=$((anzahl + 1))
        else
            rm -f "$ziel.rettung"
            log "WARN" "Datei aus dem tmpfs nicht lesbar: $rel"
        fi
    done < "$liste"
    rm -f "$liste"
    [ "$anzahl" -eq 0 ] || log "INFO" "$anzahl Datei(en) aus dem tmpfs des Backends nach uploads/ gerettet"
    return 0
}

# FRONTEND_URL einer Bestandsinstallation ableiten (leer, wenn unbekannt):
# Domain aus .env (LF_DOMAIN) → https://<domain>; Caddyfile ohne Domain
# (tls internal) → https://<erste Server-IP>; ohne Caddy nichts.
frontend_url_bestand() {
    local verz="$1" domain ip
    domain="$(sed -n 's/^LF_DOMAIN=//p' "$verz/.env" 2>/dev/null | tail -1)"
    if [ -n "$domain" ]; then printf 'https://%s' "$domain"; return 0; fi
    [ -f "$verz/Caddyfile" ] || return 0
    ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    [ -n "$ip" ] && printf 'https://%s' "$ip"
    return 0
}

# ─── Postgres-Hauptversion anheben (alle auf 17) ──────────
# Ein Datenverzeichnis einer älteren Hauptversion startet mit dem neuen Abbild
# nicht. Weg: Dump mit dem alten Abbild, Volume-Kopie als Rückweg, leeres
# Datenverzeichnis mit dem neuen Abbild anlegen, Dump einspielen, Bestand
# vergleichen. Die Kopie bleibt liegen (Name im Protokoll), bis der Betreiber
# sie löscht.

# Zielversion aus der (neuen) Compose-Datei, z. B. 17
pg_ziel_version() {
    docker compose -f "$COMPOSE_DATEI" config --images 2>/dev/null \
        | sed -nE 's#^(docker\.io/(library/)?)?postgres:([0-9]+).*#\3#p' | head -n1
}

# Volume des Datenverzeichnisses aus dem bestehenden Container
pg_volume() {
    local cid="$1"
    docker inspect -f '{{range .Mounts}}{{if eq .Destination "/var/lib/postgresql/data"}}{{.Name}}{{end}}{{end}}' "$cid" 2>/dev/null
}

# Hauptversion des vorhandenen Datenbestands (leer: keiner)
pg_bestand_version() {
    local volume="$1" bild="$2"
    docker run --rm --network none --entrypoint cat -v "$volume:/d:ro" "$bild" /d/pgdata/PG_VERSION 2>/dev/null | tr -d '[:space:]'
}

# Bestandsliste: je Datenbank jede Tabelle mit exakter Zeilenzahl, nach Namen
# sortiert (Statistikwerte taugen nicht: nach dem Einspielen stehen sie auf 0).
pg_bestand() {
    local cid="$1" nutzer="$2" db
    for db in $(docker exec "$cid" psql -U "$nutzer" -d postgres -Atc \
        "SELECT datname FROM pg_database WHERE NOT datistemplate ORDER BY 1"); do
        docker exec "$cid" psql -U "$nutzer" -d "$db" -Atc "
            SELECT format('%s %s.%s=%s', current_database(), schemaname, tablename,
                   (xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM %I.%I', schemaname, tablename), false, true, '')))[1]::text)
            FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema')
            ORDER BY schemaname, tablename" || return 1
    done
}

pg_gesund_abwarten() {
    local cid="$1" i
    for i in $(seq 1 60); do
        [ "$(docker inspect -f '{{.State.Health.Status}}' "$cid" 2>/dev/null)" = healthy ] && return 0
        sleep 2
    done
    return 1
}

# Volume-Inhalt kopieren ($1 → $2), mit dem Postgres-Abbild (vorhanden, kein Netz)
pg_volume_kopieren() {
    docker run --rm --network none --entrypoint sh -v "$1:/von:ro" -v "$2:/nach" "$3" \
        -c 'cp -a /von/. /nach/'
}

# Gibt 0 zurück, wenn nichts zu tun war oder die Anhebung gelang; 1 bei
# Fehlschlag (dann ist der alte Bestand wiederhergestellt und läuft).
postgres_anheben() {
    local verz cid volume alt ziel altbild neubild nutzer zeit dump kopie vorher nachher neucid
    verz="$(dirname "$COMPOSE_DATEI")"
    cid="$(docker compose -f "$COMPOSE_DATEI" ps -a -q lunafamily-db 2>/dev/null | head -n1)"
    [ -n "$cid" ] || return 0                        # Erstinstallation
    ziel="$(pg_ziel_version)"; [ -n "$ziel" ] || return 0
    volume="$(pg_volume "$cid")"; [ -n "$volume" ] || return 0
    altbild="$(docker inspect -f '{{.Config.Image}}' "$cid")"
    alt="$(pg_bestand_version "$volume" "$altbild")"
    [ -n "$alt" ] || return 0
    [ "$alt" = "$ziel" ] && return 0
    if [ "$alt" -gt "$ziel" ]; then
        log "ERROR" "Datenbestand ist Postgres $alt, die Compose-Datei will $ziel — ein Zurückstufen gibt es nicht."
        return 1
    fi
    nutzer="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$cid" | sed -n 's/^POSTGRES_USER=//p')"
    nutzer="${nutzer:-lunafamily_user}"
    neubild="postgres:${ziel}-alpine"
    zeit="$(date +%Y%m%d-%H%M%S)"
    dump="$verz/backups/postgres${alt}-vor-anhebung-$zeit.sql"
    kopie="${volume}_pg${alt}_${zeit}"
    log "INFO" "Postgres $alt → $ziel: Datenbestand wird angehoben (Rückweg: Volume $kopie, Dump $dump)."

    docker compose -f "$COMPOSE_DATEI" stop lunafamily-backend lunafamily-migrate > /dev/null 2>&1 || true
    docker start "$cid" > /dev/null && pg_gesund_abwarten "$cid" || { log "ERROR" "Alte Datenbank startet nicht."; return 1; }
    vorher="$(pg_bestand "$cid" "$nutzer")" || { log "ERROR" "Bestand der alten Datenbank nicht lesbar."; return 1; }
    mkdir -p "$verz/backups"
    ( umask 077; docker exec "$cid" pg_dumpall -U "$nutzer" > "$dump" ) \
        && tail -n 5 "$dump" | grep -q 'PostgreSQL database cluster dump complete' \
        || { log "ERROR" "Dump unvollständig ($dump) — nichts geändert."; return 1; }
    docker stop "$cid" > /dev/null
    docker pull --quiet "$neubild" > /dev/null || { log "ERROR" "Abbild $neubild nicht ladbar."; docker start "$cid" > /dev/null; return 1; }
    docker volume create "$kopie" > /dev/null \
        && pg_volume_kopieren "$volume" "$kopie" "$neubild" \
        || { log "ERROR" "Volume-Kopie fehlgeschlagen — nichts geändert."; docker start "$cid" > /dev/null; return 1; }
    docker run --rm --network none --entrypoint sh -v "$volume:/d" "$neubild" -c 'rm -rf /d/pgdata'
    docker rm "$cid" > /dev/null
    if docker compose -f "$COMPOSE_DATEI" up -d lunafamily-db > /dev/null 2>&1 \
        && neucid="$(docker compose -f "$COMPOSE_DATEI" ps -q lunafamily-db | head -n1)" \
        && pg_gesund_abwarten "$neucid" \
        && docker exec -i "$neucid" psql -U "$nutzer" -d postgres -q -v ON_ERROR_STOP=0 < "$dump" > "$verz/backups/postgres-anhebung-$zeit.log" 2>&1 \
        && nachher="$(pg_bestand "$neucid" "$nutzer")" \
        && [ "$vorher" = "$nachher" ]; then
        log "INFO" "Postgres $ziel läuft, Bestand gleich ($(printf '%s\n' "$nachher" | wc -l) Tabellen mit gleicher Zeilenzahl)."
        log "INFO" "Rückweg-Kopie $kopie und $dump bitte nach einigen Tagen Betrieb löschen."
        return 0
    fi
    log "ERROR" "Anhebung fehlgeschlagen — stelle Postgres $alt wieder her."
    [ -n "$vorher" ] && [ -n "${nachher:-}" ] && diff <(echo "$vorher") <(echo "$nachher") | sed 's/^/    /' | head -20
    docker compose -f "$COMPOSE_DATEI" rm -sf lunafamily-db > /dev/null 2>&1 || true
    docker run --rm --network none --entrypoint sh -v "$volume:/d" "$neubild" -c 'rm -rf /d/pgdata'
    pg_volume_kopieren "$kopie" "$volume" "$neubild"
    return 1
}


# =============================================================================
# Update im Zeitfenster
# =============================================================================
# Das Backend (distroless, ohne Docker) und dieser Updater sprechen nur über
# zwei Dateien im Update-Verzeichnis (im Backend: LF_UPDATE_DIR, eingehängt
# als ./update):
#   zeitplan.json — schreibt das Backend (Modus, Fenster, Anforderungen
#                   „Jetzt“, „Zurück“, „Wiederherstellen“), liest der Updater.
#                   Das Backend setzt Anforderungen nie zurück: Der Updater
#                   merkt sich den Zeitstempel der zuletzt erledigten selbst.
#   status.json   — schreibt NUR der Updater (Schema 1, Felder wie
#                   Update-Stand im Backend ohne version/commit), liest das Backend.
# Eigener Zustand des Updaters (Fenster-Marke, erledigte Anforderungen,
# Bewährung) liegt NICHT dort, sondern in update-intern/ (root, 700, in keinen
# Container eingehängt) — das Backend kann ihn nicht verändern.
# Sicherungen liegen in update-sicherungen/ (root, 700): NICHT in ./backups,
# denn das Backend räumt dort Unterverzeichnisse ohne Mandant als „verwaist“ ab.
#
# Aufrufe:
#   update-onprem.sh                 sofort aktualisieren (wie bisher, jetzt
#                                    mit Platz-Schutz, Sicherung, Bewährung)
#   update-onprem.sh --wenn-fenster  Timer (alle 15 min): Anforderungen,
#                                    Zeitfenster, Bewährung, Status
#   update-onprem.sh --timer-einrichten   systemd-Einheiten schreiben

INSTALL_VERZ="$(dirname "$COMPOSE_DATEI")"
LF_UPDATE_DIR="${LF_UPDATE_DIR:-$INSTALL_VERZ/update}"
UPDATER_INTERN="${LF_UPDATER_INTERN:-$INSTALL_VERZ/update-intern}"
SICHERUNG_VERZ="${LF_UPDATE_SICHERUNGEN:-$INSTALL_VERZ/update-sicherungen}"
FENSTER_MIN=60                                   # Fenster: [uhrzeit, uhrzeit+60 min)
BEWAEHRUNG_S="${LF_BEWAEHRUNG_S:-172800}"        # 48 h (K-U3)
PRUEF_ABSTAND_S="${LF_PRUEF_ABSTAND_S:-21600}"   # Registry höchstens alle 6 h fragen
ANFORDERUNG_HOECHSTALTER_S=86400                 # ältere Anforderungen verfallen
SICHERUNGEN_BEHALTEN=3
GIB=1073741824
# Geschätzte entpackte Größe je Abbild (Bytes), wenn die Registry keine nennt.
# Großzügig gemessen an den Abbildern von 2026-12 (backend 1,5 GB, ocr 2,8 GB).
declare -A BILD_SCHAETZUNG=(
    [lunafamily-backend]=$((2 * GIB)) [lunafamily-frontend]=$((GIB / 2))
    [lunafamily-migrate]=$((GIB)) [lunafamily-ocr]=$((4 * GIB))
)
# Gleiche Verschlüsselung wie die übrigen Sicherungsskripte (BSI TR-02102-1):
# AES-256-CBC, PBKDF2 (SHA-512, 100 000 Runden), Salz; Passwort ist der
# vorhandene BACKUP_MASTER_KEY aus backend.env (K-U2), nur über die Umgebung
# an openssl (nie argv/Prozessliste). Entschlüsseln von Hand:
#   LF_BACKUP_ENC_PASS=<BACKUP_MASTER_KEY> openssl enc -d -aes-256-cbc -md sha512 \
#     -pbkdf2 -iter 100000 -pass env:LF_BACKUP_ENC_PASS -in <datei>.enc -out <datei>
OPENSSL_ENC=(enc -aes-256-cbc -md sha512 -pbkdf2 -iter 100000 -salt -pass env:LF_BACKUP_ENC_PASS)
OPENSSL_DEC=(enc -d -aes-256-cbc -md sha512 -pbkdf2 -iter 100000 -pass env:LF_BACKUP_ENC_PASS)

declare -A Z=()       # Zustand des Updaters (update-intern/zustand)
declare -A DIGESTS=()
GRUND=""

# --- Kleine Prüfer: nur harmlose Werte in Zustand und status.json ------------
ist_iso()      { [[ "${1:-}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?(Z|[+-][0-9]{2}:[0-9]{2})$ ]]; }
ist_kennung()  { [[ "${1:-}" =~ ^[A-Za-z0-9_.-]{1,64}$ ]]; }        # wie KENNUNG im Backend
ist_version()  { [[ "${1:-}" =~ ^[0-9A-Za-z.+-]{1,40}$ ]]; }        # wie VERSION im Backend
ist_digest()   { [[ "${1:-}" =~ ^sha256:[0-9a-f]{64}$ ]]; }
iso_jetzt()    { date -u +%Y-%m-%dT%H:%M:%SZ; }
iso_aus_epoch() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
epoch_aus_iso() { ist_iso "$1" && date -u -d "$1" +%s 2>/dev/null; }

# --- JSON lesen: jq, sonst python3 (wie install.sh) ---------------------------
# json_feld <datei> <pfad .a.b> → Text; Liste → "a,b"; fehlt/null → leer.
# Rückgabe 2: Datei ist kein JSON.
json_feld() {
    local datei="$1" pfad="$2"
    if command -v jq > /dev/null 2>&1; then
        jq -e . "$datei" > /dev/null 2>&1 || return 2
        jq -r "($pfad) // empty | if type == \"array\" then map(tostring) | join(\",\") elif type == \"object\" then \"{}\" else tostring end" "$datei" 2>/dev/null
        return 0
    fi
    python3 -I - "$datei" "$pfad" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding='utf-8'))
except Exception:
    sys.exit(2)
for k in [p for p in sys.argv[2].split('.') if p]:
    d = d.get(k) if isinstance(d, dict) else None
if d is None or d is False:
    pass
elif isinstance(d, list):
    print(','.join(str(x).lower() if isinstance(x, bool) else str(x) for x in d))
elif isinstance(d, dict):
    print('{}')
else:
    print(d)
PY
}

# --- Zustand des Updaters (KEY=WERT, nie per `source` gelesen) ----------------
zustand_laden() {
    local datei="$UPDATER_INTERN/zustand" k v
    Z=()
    [ -f "$datei" ] || return 0
    while IFS='=' read -r k v; do
        [[ "$k" =~ ^[A-Z][A-Z0-9_]{0,40}$ ]] || continue
        [[ "$v" =~ ^[A-Za-z0-9_.:+,@=/-]{0,300}$ ]] || continue
        Z["$k"]="$v"
    done < "$datei"
}

zustand_speichern() {
    local tmp k
    mkdir -p "$UPDATER_INTERN" && chmod 700 "$UPDATER_INTERN" || return 1
    tmp="$(mktemp "$UPDATER_INTERN/.zustand.XXXXXX")" || return 1
    for k in "${!Z[@]}"; do
        [ -n "${Z[$k]}" ] && printf '%s=%s\n' "$k" "${Z[$k]}"
    done | sort > "$tmp"
    mv -f "$tmp" "$UPDATER_INTERN/zustand"
}

# --- Zeitplan (zeitplan.json, Schema 1) ---------------------------------------
# Spiegelt zeitplanAusDatei() im Backend: Fehlt die Datei, ist sie kein JSON,
# ein Symlink, zu groß, Schema fremd oder ein Feld ungültig → „manuell“ und
# keine Anforderungen (fail-closed: kein ungewolltes Update).
zeitzone_gueltig() {
    local z="${1:-}"
    [ "${#z}" -le 64 ] && [[ "$z" =~ ^[A-Za-z][A-Za-z0-9_+/-]*$ ]] || return 1
    case "$z" in *..*) return 1 ;; esac
    # `TZ=Unbekannt date` fällt still auf UTC zurück — deshalb die Datei prüfen.
    [ "$z" = UTC ] || [ -f "/usr/share/zoneinfo/$z" ]
}

zeitplan_lesen() {
    local datei="$LF_UPDATE_DIR/zeitplan.json" v modus tage uhr zone t
    ZP_MODUS=manuell; ZP_TAGE=""; ZP_UHRZEIT="03:00"; ZP_ZONE="UTC"
    ZP_JETZT=""; ZP_ZURUECK=""; ZP_BEHALTEN=""; ZP_WH_ID=""; ZP_WH_AM=""
    if [ ! -f "$datei" ] || [ -L "$datei" ] || [ "$(stat -c %s "$datei" 2>/dev/null || echo 0)" -gt 65536 ]; then
        log "WARN" "zeitplan.json fehlt oder ist unbrauchbar — behandelt als „nur manuell“."
        return 0
    fi
    v="$(json_feld "$datei" .version)" || { log "WARN" "zeitplan.json ist kein gültiges JSON — „nur manuell“."; return 0; }
    modus="$(json_feld "$datei" .modus)"; tage="$(json_feld "$datei" .tage)"
    uhr="$(json_feld "$datei" .uhrzeit)"; zone="$(json_feld "$datei" .zeitzone)"
    local ungueltig=""
    [ "$v" = 1 ] || ungueltig="Schema"
    case "$modus" in automatisch|benachrichtigen|manuell) ;; *) ungueltig="modus" ;; esac
    [[ "$uhr" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || ungueltig="uhrzeit"
    zeitzone_gueltig "$zone" || ungueltig="zeitzone"
    if [ -n "$tage" ]; then
        [[ "$tage" =~ ^[1-7](,[1-7])*$ ]] || ungueltig="tage"
        [ "$(tr ',' '\n' <<< "$tage" | sort | uniq -d)" = "" ] || ungueltig="tage"
    fi
    [ "$modus" = automatisch ] && [ -z "$tage" ] && ungueltig="tage"
    if [ -n "$ungueltig" ]; then
        log "WARN" "zeitplan.json ungültig ($ungueltig) — behandelt als „nur manuell“."
        return 0
    fi
    ZP_MODUS="$modus"; ZP_TAGE="$tage"; ZP_UHRZEIT="$uhr"; ZP_ZONE="$zone"
    t="$(json_feld "$datei" .jetztAngefordert)"; ist_iso "$t" && ZP_JETZT="$t"
    t="$(json_feld "$datei" .zurueckAngefordert)"; ist_iso "$t" && ZP_ZURUECK="$t"
    t="$(json_feld "$datei" .behaltenAngefordert)"; ist_iso "$t" && ZP_BEHALTEN="$t"
    t="$(json_feld "$datei" .wiederherstellenAngefordert.am)"
    v="$(json_feld "$datei" .wiederherstellenAngefordert.sicherungId)"
    if ist_iso "$t" && ist_kennung "$v"; then ZP_WH_AM="$t"; ZP_WH_ID="$v"; fi
    return 0
}

# Zeitzone des Rechners (für die Vorgabe), sonst Europe/Berlin
host_zeitzone() {
    local z=""
    command -v timedatectl > /dev/null 2>&1 && z="$(timedatectl show -p Timezone --value 2>/dev/null)"
    [ -n "$z" ] || z="$(cat /etc/timezone 2>/dev/null)"
    [ -n "$z" ] || z="$(readlink /etc/localtime 2>/dev/null | sed -n 's#.*/zoneinfo/##p')"
    zeitzone_gueltig "$z" && printf '%s' "$z" || printf 'Europe/Berlin'
}

# Vorgabe schreiben, wenn die Datei fehlt — gleicher Inhalt wie
# vorgabeZeitplan() im Backend (K-U1: nur benachrichtigen, So 03:00).
# $1 = automatisch: Bestandsinstallation mit dem alten täglichen Timer — die
# bisherigen nächtlichen Updates laufen weiter (täglich 03:00), jetzt mit
# Sicherung und Bewährung. Der Admin kann es in LunaFamily ändern.
zeitplan_vorgabe_anlegen() {
    local modus="${1:-benachrichtigen}" tage="[7]" datei="$LF_UPDATE_DIR/zeitplan.json" tmp
    [ -e "$datei" ] && return 0
    [ "$modus" = automatisch ] && tage="[1,2,3,4,5,6,7]"
    tmp="$(mktemp "$LF_UPDATE_DIR/.zeitplan.json.XXXXXX")" || return 1
    printf '{\n  "version": 1,\n  "modus": "%s",\n  "tage": %s,\n  "uhrzeit": "03:00",\n  "zeitzone": "%s",\n  "geaendertAm": null,\n  "jetztAngefordert": null,\n  "zurueckAngefordert": null,\n  "behaltenAngefordert": null,\n  "wiederherstellenAngefordert": null\n}\n' \
        "$modus" "$tage" "$(host_zeitzone)" > "$tmp"
    chown 65532:65532 "$tmp" 2>/dev/null || true
    chmod 640 "$tmp"
    mv -n "$tmp" "$datei"; rm -f "$tmp"
    log "INFO" "Update-Zeitplan angelegt (Modus: $modus)."
}

# --- Zeitfenster --------------------------------------------------------------
# fenster_kennung <tage "1,7"> <HH:MM> <zone> <epoch>
# Offen, wenn die Ortszeit in [uhrzeit, uhrzeit+60 min) liegt und der
# Wochentag des Fensterbeginns gewählt ist (auch über Mitternacht).
# Ausgabe: Kennung „YYYY-MM-DDTHH:MM@zone“ des Fensterbeginns; Rückgabe 1 = zu.
fenster_kennung() {
    local tage=",$1," uhr="$2" zone="$3" t="$4" s m tag datum h mi
    zeitzone_gueltig "$zone" || return 1
    s=$((10#${uhr%%:*} * 60 + 10#${uhr##*:}))
    read -r tag datum h mi < <(TZ="$zone" date -d "@$t" '+%u %F %H %M')
    m=$((10#$h * 60 + 10#$mi))
    if [ "$m" -ge "$s" ] && [ "$m" -lt $((s + FENSTER_MIN)) ]; then
        case "$tage" in *",$tag,"*) printf '%sT%s@%s\n' "$datum" "$uhr" "$zone"; return 0 ;; esac
        return 1
    fi
    # Fenster hat gestern begonnen und reicht über Mitternacht
    if [ $((s + FENSTER_MIN)) -gt 1440 ] && [ "$m" -lt $((s + FENSTER_MIN - 1440)) ]; then
        read -r tag datum < <(TZ="$zone" date -d "@$((t - m * 60 - 60))" '+%u %F')
        case "$tage" in *",$tag,"*) printf '%sT%s@%s\n' "$datum" "$uhr" "$zone"; return 0 ;; esac
    fi
    return 1
}

# anforderung_neu <iso> <zuletzt erledigt (iso|leer)> <jetzt-epoch>
# Neu = gültig, jünger als die zuletzt erledigte und höchstens 24 h alt.
anforderung_neu() {
    local am erledigt
    am="$(epoch_aus_iso "$1")" || return 1
    [ -n "$am" ] || return 1
    [ $(( $3 - am )) -le "$ANFORDERUNG_HOECHSTALTER_S" ] || return 1
    [ -z "$2" ] && return 0
    erledigt="$(epoch_aus_iso "$2")" || return 0
    [ "$am" -gt "$erledigt" ]
}

# aktion_bestimmen <jetzt-epoch> → wiederherstellen | zurueck | jetzt |
# fenster <kennung> | pruefen | nichts. Je Lauf genau eine Aktion; weitere
# Anforderungen folgen im nächsten Lauf. Liest ZP_* und Z[].
aktion_bestimmen() {
    local t="$1" kennung
    if [ -n "$ZP_WH_AM" ] && anforderung_neu "$ZP_WH_AM" "${Z[WH_ERLEDIGT]:-}" "$t"; then echo wiederherstellen; return; fi
    if [ -n "$ZP_ZURUECK" ] && anforderung_neu "$ZP_ZURUECK" "${Z[ZURUECK_ERLEDIGT]:-}" "$t"; then echo zurueck; return; fi
    # „Neue Version behalten“ nach einem Befund
    if [ -n "$ZP_BEHALTEN" ] && anforderung_neu "$ZP_BEHALTEN" "${Z[BEHALTEN_ERLEDIGT]:-}" "$t"; then echo behalten; return; fi
    if [ -n "$ZP_JETZT" ] && anforderung_neu "$ZP_JETZT" "${Z[JETZT_ERLEDIGT]:-}" "$t"; then echo jetzt; return; fi
    if [ "$ZP_MODUS" = automatisch ] && kennung="$(fenster_kennung "$ZP_TAGE" "$ZP_UHRZEIT" "$ZP_ZONE" "$t")" \
        && [ "$kennung" != "${Z[LETZTES_FENSTER]:-}" ]; then
        echo "fenster $kennung"; return
    fi
    if [ "$ZP_MODUS" != manuell ] && [ $(( t - ${Z[LETZTE_PRUEFUNG]:-0} )) -ge "$PRUEF_ABSTAND_S" ]; then
        echo pruefen; return
    fi
    echo nichts
}

# --- Platz-Schutz -------------------------------------------------------------
# platz_bedarf_bytes <bilder> <db-groesse> <dateisystem-groesse>
# Bedarf = neue Abbilder + Sicherung (DB × 1,1) + Puffer max(5 GiB, 10 %).
platz_bedarf_bytes() {
    local puffer=$(( $3 / 10 ))
    [ "$puffer" -ge $((5 * GIB)) ] || puffer=$((5 * GIB))
    echo $(( $1 + $2 * 11 / 10 + puffer ))
}
gb() { awk -v b="$1" 'BEGIN { printf "%.1f", b / 1073741824 }'; }

# Entpackte Größe eines Abbilds aus dem Registry-Manifest schätzen
# (komprimierte Schichten × 2,5); leer, wenn unbekannt.
abbild_groesse_schaetzen() {
    local ref="$1" roh arch kind summe
    command -v docker > /dev/null 2>&1 && docker buildx version > /dev/null 2>&1 || return 0
    roh="$(docker buildx imagetools inspect --raw "$ref" 2>/dev/null)" || return 0
    case "$(uname -m)" in aarch64|arm64) arch=arm64 ;; *) arch=amd64 ;; esac
    if command -v jq > /dev/null 2>&1; then
        kind="$(jq -r --arg a "$arch" '.manifests[]? | select(.platform.os == "linux" and .platform.architecture == $a) | .digest' <<< "$roh" 2>/dev/null | head -n1)"
        [ -n "$kind" ] && roh="$(docker buildx imagetools inspect --raw "${ref%@*}@$kind" 2>/dev/null)"
        summe="$(jq '[.layers[]?.size] | add // 0' <<< "$roh" 2>/dev/null)"
    else
        kind="$(python3 -I -c 'import json,sys; d=json.loads(sys.stdin.read()); print(next((m["digest"] for m in d.get("manifests",[]) if m.get("platform",{}).get("os")=="linux" and m.get("platform",{}).get("architecture")==sys.argv[1]),""))' "$arch" <<< "$roh" 2>/dev/null)"
        [ -n "$kind" ] && roh="$(docker buildx imagetools inspect --raw "${ref%@*}@$kind" 2>/dev/null)"
        summe="$(python3 -I -c 'import json,sys; print(sum(l.get("size",0) for l in json.loads(sys.stdin.read()).get("layers",[])))' <<< "$roh" 2>/dev/null)"
    fi
    [[ "$summe" =~ ^[0-9]+$ ]] && [ "$summe" -gt 0 ] && echo $(( summe * 5 / 2 ))
    return 0
}

db_container() { docker compose -f "$COMPOSE_DATEI" ps -q lunafamily-db 2>/dev/null | head -n1; }
db_nutzer() {
    local n
    n="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$1" 2>/dev/null | sed -n 's/^POSTGRES_USER=//p')"
    printf '%s' "${n:-lunafamily_user}"
}

docker_wurzel() {
    local w
    w="$(docker info -f '{{.DockerRootDir}}' 2>/dev/null)"
    [ -d "$w" ] && printf '%s' "$w" || printf '/'
}

# Freier Platz in Bytes: Abbilder (Docker-Wurzel) und Sicherungen können auf
# verschiedenen Platten liegen — vorsichtig zählt der knappere Ort.
freier_platz_bytes() {
    local a b
    mkdir -p "$SICHERUNG_VERZ" 2>/dev/null
    a="$(df -B1 --output=avail "$(docker_wurzel)" 2>/dev/null | tail -n1 | tr -dc 0-9)"
    b="$(df -B1 --output=avail "$SICHERUNG_VERZ" 2>/dev/null | tail -n1 | tr -dc 0-9)"
    [ -n "$a" ] || a="${b:-0}"; [ -n "$b" ] || b="$a"
    if [ "$b" -lt "$a" ]; then echo "$b"; else echo "$a"; fi
}

# Prüft den Platz für die in DIGESTS genannten Abbilder. Setzt Z[PLATZ_*].
platz_pruefen() {
    local dienst bilder=0 g db=0 cid nutzer docker_wurzel fs frei bedarf
    for dienst in "${DIENSTE[@]}"; do
        g="$(abbild_groesse_schaetzen "${REGISTRY}/${dienst}@${DIGESTS[$dienst]}")"
        [ -n "$g" ] || g="${BILD_SCHAETZUNG[$dienst]}"
        bilder=$((bilder + g))
    done
    cid="$(db_container)"
    if [ -n "$cid" ]; then
        nutzer="$(db_nutzer "$cid")"
        db="$(docker exec "$cid" psql -U "$nutzer" -d postgres -Atc "SELECT COALESCE(sum(pg_database_size(datname)),0) FROM pg_database" 2>/dev/null | tr -dc 0-9)"
        [ -n "$db" ] || db=0
    fi
    docker_wurzel="$(docker_wurzel)"
    fs="$(df -B1 --output=size "$docker_wurzel" | tail -n1 | tr -dc 0-9)"
    frei="$(freier_platz_bytes)"
    bedarf="$(platz_bedarf_bytes "$bilder" "$db" "$fs")"
    Z[PLATZ_FREI]="$(gb "$frei")"; Z[PLATZ_BEDARF]="$(gb "$bedarf")"
    log "INFO" "Platz: frei $(gb "$frei") GB, Bedarf $(gb "$bedarf") GB (Abbilder $(gb "$bilder"), Datenbank $(gb "$db") × 1,1, Puffer)."
    [ "$frei" -ge "$bedarf" ]
}

# Freien Platz für die Anzeige auffrischen (ohne Bedarf)
platz_frei_messen() {
    local frei
    frei="$(freier_platz_bytes)"
    [ -n "$frei" ] && Z[PLATZ_FREI]="$(gb "$frei")"
    return 0
}

# --- Status (status.json, Schema 1) -------------------------------------------
js() { if [ -n "${1:-}" ]; then printf '"%s"' "$1"; else printf 'null'; fi; }
zahl_oder() { if [[ "${1:-}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }

# Sicherungen, neueste zuerst: "id am version groesseMb" je Zeile
sicherungen_auflisten() {
    local d id am version mb
    [ -d "$SICHERUNG_VERZ" ] || return 0
    for d in $(find "$SICHERUNG_VERZ" -mindepth 1 -maxdepth 1 -type d -name 'lfu-*' -printf '%f\n' 2>/dev/null | sort -r); do
        [ -f "$SICHERUNG_VERZ/$d/manifest" ] || continue
        id="$(manifest_wert "$SICHERUNG_VERZ/$d" ID)"; am="$(manifest_wert "$SICHERUNG_VERZ/$d" AM)"
        version="$(manifest_wert "$SICHERUNG_VERZ/$d" VERSION)"
        ist_kennung "$id" && ist_iso "$am" && ist_version "$version" || continue
        mb="$(du -sm "$SICHERUNG_VERZ/$d" 2>/dev/null | cut -f1)"
        printf '%s %s %s %s\n' "$id" "$am" "$version" "${mb:-0}"
    done
}

# Baut status.json aus Z[] und der Sicherungsliste (stdin). Alle Texte sind
# vorher geprüft (Kennung/Version/ISO), deshalb ohne Escaping gültiges JSON.
status_json() {
    local zuletzt="$1" phase="${Z[PHASE]:-ruhe}" verf=null erg=null rw=null bef=null sich="" id am ver mb grund commit
    case "$phase" in ruhe|angefordert|sicherung|laden|pruefen|migration|tausch|warten|bewaehrung) ;; *) phase=ruhe ;; esac
    if ist_version "${Z[VERF_VERSION]:-}" && ist_iso "${Z[VERF_SEIT]:-}"; then
        commit="${Z[VERF_COMMIT]:-}"; [[ "$commit" =~ ^[0-9a-f]{7,40}$ ]] || commit=""
        verf="$(printf '{"version":"%s","commit":"%s","seit":"%s"}' "${Z[VERF_VERSION]}" "$commit" "${Z[VERF_SEIT]}")"
    fi
    case "${Z[ERG_ART]:-}" in
        erfolg|zurueckgerollt|fehler|zu_wenig_platz|sicherung_fehlgeschlagen)
            if ist_iso "${Z[ERG_AM]:-}"; then
                grund="${Z[ERG_GRUND]:-}"; ist_kennung "$grund" || grund=""
                erg="$(printf '{"art":"%s","am":"%s","vonVersion":"%s","nachVersion":"%s","grund":%s}' \
                    "${Z[ERG_ART]}" "${Z[ERG_AM]}" "$(ist_version "${Z[ERG_VON]:-}" && echo "${Z[ERG_VON]}")" \
                    "$(ist_version "${Z[ERG_NACH]:-}" && echo "${Z[ERG_NACH]}")" "$(js "$grund")")"
            fi ;;
    esac
    if ist_version "${Z[RW_VERSION]:-}" && ist_iso "${Z[RW_BIS]:-}"; then
        rw="$(printf '{"version":"%s","bis":"%s"}' "${Z[RW_VERSION]}" "${Z[RW_BIS]}")"
    fi
    case "${Z[BEF_ART]:-}" in
        absturz|neustart|unhealthy)
            ist_iso "${Z[BEF_AM]:-}" && ist_kennung "${Z[BEF_DIENST]:-}" \
                && bef="$(printf '{"art":"%s","am":"%s","dienst":"%s"}' "${Z[BEF_ART]}" "${Z[BEF_AM]}" "${Z[BEF_DIENST]}")" ;;
    esac
    while read -r id am ver mb; do
        [ -n "$id" ] || continue
        sich="${sich:+$sich,}$(printf '{"id":"%s","am":"%s","version":"%s","groesseMb":%s}' "$id" "$am" "$ver" "$(zahl_oder "$mb" 0)")"
    done < <(head -n "$SICHERUNGEN_BEHALTEN")
    printf '{\n  "schema": 1,\n  "phase": "%s",\n  "verfuegbar": %s,\n  "letztesErgebnis": %s,\n  "rueckweg": %s,\n  "bewaehrungBis": %s,\n  "befund": %s,\n  "platz": {"freiGb": %s, "bedarfGb": %s},\n  "sicherungen": [%s],\n  "updaterZuletztGesehen": "%s"\n}\n' \
        "$phase" "$verf" "$erg" "$rw" "$(ist_iso "${Z[BEW_BIS]:-}" && js "${Z[BEW_BIS]}" || echo null)" "$bef" \
        "$(zahl_oder "${Z[PLATZ_FREI]:-}" 0)" "$(zahl_oder "${Z[PLATZ_BEDARF]:-}" null)" "$sich" "$zuletzt"
}

# Atomar schreiben (temporäre Datei im selben Verzeichnis, dann mv). Die
# Datei gehört root und ist lesbar (644) — das Backend liest nur.
status_schreiben() {
    local tmp
    mkdir -p "$LF_UPDATE_DIR" || return 1
    tmp="$(mktemp "$LF_UPDATE_DIR/.status.json.XXXXXX")" || return 1
    if sicherungen_auflisten | status_json "$(iso_jetzt)" > "$tmp"; then
        chmod 644 "$tmp"
        mv -f "$tmp" "$LF_UPDATE_DIR/status.json"
    else
        rm -f "$tmp"; return 1
    fi
}

phase_setzen() {
    Z[PHASE]="$1"
    zustand_speichern || true
    status_schreiben || log "WARN" "status.json nicht schreibbar."
}
ruhephase() { if [ -n "${Z[BEW_BIS]:-}" ]; then echo bewaehrung; else echo ruhe; fi; }

# ergebnis_setzen <art> <von> <nach> <grund|leer>
ergebnis_setzen() {
    Z[ERG_ART]="$1"; Z[ERG_AM]="$(iso_jetzt)"
    Z[ERG_VON]="$(ist_version "$2" && echo "$2")"; Z[ERG_NACH]="$(ist_version "$3" && echo "$3")"
    Z[ERG_GRUND]="$(ist_kennung "${4:-}" && echo "$4")"
    log "INFO" "Ergebnis: $1${4:+ ($4)} — von ${2:-?} nach ${3:-?}"
}

# --- Versionen und Digests ----------------------------------------------------
# Datei aus einem Container lesen (auch distroless: docker cp → tar)
container_datei() { docker cp "$1:$2" - 2>/dev/null | tar -xOf - 2>/dev/null; }

laufende_version() {
    local cid v
    cid="$(docker compose -f "$COMPOSE_DATEI" ps -a -q lunafamily-backend 2>/dev/null | head -n1)"
    [ -n "$cid" ] && v="$(container_datei "$cid" /app/backend/VERSION | tr -d '[:space:]')"
    ist_version "${v:-}" && printf '%s' "$v" || printf 'unbekannt'
}

# Version eines Abbilds aus einer Datei darin; Rückfall: Kurzform des Digests
abbild_version() { # <ref@digest> <pfad> [json]
    local cid v=""
    if cid="$(docker create "$1" 2>/dev/null)"; then
        if [ "${3:-}" = json ]; then
            v="$(container_datei "$cid" "$2" | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
        else
            v="$(container_datei "$cid" "$2" | tr -d '[:space:]')"
        fi
        docker rm "$cid" > /dev/null 2>&1 || true
    fi
    if ist_version "$v"; then printf '%s' "$v"; else printf 'digest-%s' "$(printf '%s' "${1##*sha256:}" | cut -c1-12)"; fi
}

# Digest (sha256:…) des Abbilds, auf dem ein Dienst gerade läuft; leer = unbekannt
laufender_digest() {
    local cid bild
    cid="$(docker compose -f "$COMPOSE_DATEI" ps -a -q "$1" 2>/dev/null | head -n1)"
    [ -n "$cid" ] || return 0
    bild="$(docker inspect -f '{{.Image}}' "$cid" 2>/dev/null)" || return 0
    docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$bild" 2>/dev/null \
        | sed -n "s#^${REGISTRY}/$1@\(sha256:[0-9a-f]\{64\}\)\$#\1#p" | head -n1
}

# Alle Digests in DIGESTS laufen schon? Gibt es zu einem Dienst (noch) keinen
# Container, zählt der festgehaltene Verweis in .env.
digests_laufen() {
    local dienst d name
    for dienst in "${DIENSTE[@]}"; do
        d="$(laufender_digest "$dienst")"
        if [ -z "$d" ]; then
            name="$(tr '[:lower:]' '[:upper:]' <<< "${dienst#lunafamily-}")"
            d="$(sed -n "s/^LUNAFAMILY_${name}_REF=@//p" "$INSTALL_VERZ/.env" 2>/dev/null | tail -n1)"
        fi
        [ "$d" = "${DIGESTS[$dienst]}" ] || return 1
    done
}

# Kurzkennung der Fassung (alle vier Digests, feste Reihenfolge)
digest_kennung() {
    local dienst
    for dienst in "${DIENSTE[@]}"; do printf '%s ' "${DIGESTS[$dienst]:-}"; done | sha256sum | cut -c1-16
}

# Digests hinter :onprem auflösen und JEDEN keyless prüfen (erst alle, dann
# umschalten). Setzt DIGESTS; bei Fehler GRUND und Rückgabe 1.
digests_pruefen() {
    local dienst abbild digest
    DIGESTS=()
    if [ "$REGISTRY_GEWAEHLT" != "ja" ] && ! registry_erlaubt "$REGISTRY"; then
        GRUND=registry_nicht_erlaubt
        log "ERROR" "Unbekanntes Ziel für die Programmdateien in der .env (REGISTRY). Es wird nichts geladen. Ist es gewollt, install.sh einmal mit LF_REGISTRY=<Ziel> aufrufen."
        return 1
    fi
    command -v cosign > /dev/null 2>&1 || { GRUND=cosign_fehlt; log "ERROR" "cosign ist nicht installiert. Ohne Signaturprüfung wird nicht aktualisiert."; return 1; }
    # TUF-Wurzel (Fulcio/Rekor) einmal einrichten — ohne sie schlägt der erste Verify fehl.
    cosign initialize > /dev/null 2>&1 || true
    for dienst in "${DIENSTE[@]}"; do
        abbild="${REGISTRY}/${dienst}:onprem"
        log "INFO" "Löse Digest auf: $abbild"
        if ! digest="$(docker buildx imagetools inspect "$abbild" --format '{{.Manifest.Digest}}' 2>/dev/null)"; then
            # Rückfall für ältere Docker-Fassungen ohne buildx imagetools.
            docker pull --quiet "$abbild" > /dev/null 2>&1 || { GRUND=registry_nicht_erreichbar; log "ERROR" "Abbild nicht erreichbar: $abbild"; return 1; }
            digest="$(docker image inspect "$abbild" --format '{{index .RepoDigests 0}}' | cut -d@ -f2)"
        fi
        ist_digest "$digest" || { GRUND=registry_nicht_erreichbar; log "ERROR" "Digest für $abbild liess sich nicht bestimmen."; return 1; }
        log "INFO" "Prüfe Signatur (keyless): ${dienst}@${digest}"
        if ! cosign verify "${REGISTRY}/${dienst}@${digest}" \
               --certificate-identity-regexp "$SIGNIER_IDENTITAET" \
               --certificate-oidc-issuer "$SIGNIER_ISSUER" > /dev/null 2>&1; then
            GRUND=signatur_ungueltig
            log "ERROR" "Signatur für ${dienst}@${digest} ist NICHT gültig. Das Abbild stammt nicht von uns — oder nicht mehr."
            return 1
        fi
        log "INFO" "Signatur gültig: ${dienst}@${digest}"
        DIGESTS["$dienst"]="$digest"
    done
}

# --- .env: Verweise der laufenden Fassung festhalten --------------------------
# Ohne diese Zeilen fiele jedes spätere `docker compose up` (Werks-Reset-
# Wächter, Neustart von Hand) auf das Tag :onprem zurück — das nach dem
# Aufräumen fehlt und dann ungeprüft aus der Registry käme.
# env_refs_setzen <backend> <frontend> <migrate> <ocr>   (je "@sha256:…" oder ":tag")
env_refs_setzen() {
    local datei="$INSTALL_VERZ/.env" namen=(BACKEND FRONTEND MIGRATE OCR) i=0 wert
    [ -f "$datei" ] || { : > "$datei"; chmod 600 "$datei"; }
    for wert in "$@"; do
        if [ "$i" -lt 4 ] && [[ "$wert" =~ ^(@sha256:[0-9a-f]{64}|:[A-Za-z0-9_.-]{1,64})$ ]]; then
            sed -i "/^LUNAFAMILY_${namen[$i]}_REF=/d" "$datei"
            printf 'LUNAFAMILY_%s_REF=%s\n' "${namen[$i]}" "$wert" >> "$datei"
        fi
        i=$((i + 1))
    done
}

# Verweise aus einem Sicherungs-Manifest (Fassung vor dem Update); fehlt ein
# Digest, bleibt :vor-update.
env_refs_aus_manifest() {
    local m="$1" refs=() k d
    for k in BACKEND FRONTEND MIGRATE OCR; do
        d="$(manifest_wert "$m" "DIGEST_$k")"
        if ist_digest "$d"; then refs+=("@$d"); else refs+=(":vor-update"); fi
    done
    env_refs_setzen "${refs[@]}"
}

# --- Sicherung vor jedem Update (K-U2) ----------------------------------------
# Ablage: update-sicherungen/lfu-<UTC-Zeit>/ (700), darin je Datenbank
# <db>.dump.enc (pg_dump -Fc, verschlüsselt), konfig.tar.enc (.env,
# backend.env, secrets/, Compose-Datei, Caddyfile, zeitplan.json, Lizenz- und
# Einstellungsdateien aus data/), manifest (Version, Digests, Datenbanken —
# ohne Geheimnisse) und SHA256SUMS. Klartext-Dumps berühren die Platte nie:
# pg_dump → openssl → Datei; geprüft wird entschlüsselt über pg_restore -l
# und einen vollständigen Lesedurchlauf.

manifest_wert() { [ -f "$1/manifest" ] && sed -n "s/^$2=//p" "$1/manifest" | tail -n1; }

sicherungsschluessel() {
    local k
    k="$(sed -n 's/^BACKUP_MASTER_KEY=//p' "$INSTALL_VERZ/backend.env" 2>/dev/null | tail -n1 | tr -d '[:space:]')"
    [[ "$k" =~ ^[0-9a-fA-F]{64}$ ]] && printf '%s' "$k"
}

verschluesseln()  { LF_BACKUP_ENC_PASS="$1" openssl "${OPENSSL_ENC[@]}"; }   # stdin → stdout
entschluesseln()  { LF_BACKUP_ENC_PASS="$1" openssl "${OPENSSL_DEC[@]}"; }

# Datenbanken des Clusters (ohne Vorlagen und „postgres“); Namen streng geprüft
db_liste() {
    docker exec "$1" psql -U "$2" -d postgres -Atc \
        "SELECT datname FROM pg_database WHERE NOT datistemplate AND datname <> 'postgres' ORDER BY 1"
}

# sicherung_anlegen <anlass> → setzt SICHERUNG_ID / SICHERUNG_DIR. Rückgabe 1
# bei jedem Fehler (dann ist das halbe Verzeichnis entfernt).
sicherung_anlegen() {
    local anlass="$1" schluessel cid nutzer dbs db id dir am compose_name k d dateien=() f
    SICHERUNG_ID=""; SICHERUNG_DIR=""
    schluessel="$(sicherungsschluessel)" || { GRUND=kein_sicherungsschluessel; log "ERROR" "BACKUP_MASTER_KEY fehlt in backend.env — keine Sicherung möglich."; return 1; }
    cid="$(db_container)"; [ -n "$cid" ] || { GRUND=datenbank_fehlt; log "ERROR" "Datenbank-Container nicht gefunden."; return 1; }
    nutzer="$(db_nutzer "$cid")"
    dbs="$(db_liste "$cid" "$nutzer")" || { GRUND=datenbank_nicht_lesbar; log "ERROR" "Datenbankliste nicht lesbar."; return 1; }
    [ -n "$dbs" ] || { GRUND=datenbank_nicht_lesbar; log "ERROR" "Keine Datenbank gefunden."; return 1; }
    am="$(iso_jetzt)"; id="lfu-$(date -u +%Y%m%dT%H%M%SZ)"
    dir="$SICHERUNG_VERZ/$id"
    ( umask 077; mkdir -p "$SICHERUNG_VERZ" && chmod 700 "$SICHERUNG_VERZ" && mkdir "$dir" ) \
        || { GRUND=sicherung_nicht_schreibbar; log "ERROR" "Sicherungsverzeichnis nicht anlegbar."; return 1; }
    log "INFO" "Sicherung $id ($anlass) …"
    for db in $dbs; do
        [[ "$db" =~ ^[A-Za-z0-9_]{1,63}$ ]] || { GRUND=datenbank_name; log "ERROR" "Ungewöhnlicher Datenbankname — Sicherung abgebrochen."; rm -rf "$dir"; return 1; }
        if ! ( set -o pipefail; umask 077
               docker exec "$cid" pg_dump -U "$nutzer" -Fc -d "$db" | verschluesseln "$schluessel" > "$dir/$db.dump.enc" ); then
            GRUND=pg_dump_fehlgeschlagen; log "ERROR" "pg_dump für $db fehlgeschlagen."; rm -rf "$dir"; return 1
        fi
        # Prüfung: entschlüsseln → Inhaltsverzeichnis lesbar (pg_restore -l)
        # und das ganze Archiv einmal vollständig lesbar.
        if ! ( set -o pipefail; entschluesseln "$schluessel" < "$dir/$db.dump.enc" | docker exec -i "$cid" pg_restore -l > /dev/null ) \
           || ! ( set -o pipefail; entschluesseln "$schluessel" < "$dir/$db.dump.enc" | docker exec -i "$cid" pg_restore -f /dev/null ); then
            GRUND=sicherung_pruefung; log "ERROR" "Sicherung von $db besteht die Prüfung (pg_restore) nicht."; rm -rf "$dir"; return 1
        fi
    done
    # Einstellungen: nur vorhandene Dateien, relativ zum Installationsverzeichnis
    compose_name="$(basename "$COMPOSE_DATEI")"
    for f in .env backend.env secrets "$compose_name" Caddyfile update/zeitplan.json; do
        [ -e "$INSTALL_VERZ/$f" ] && dateien+=("$f")
    done
    while IFS= read -r f; do dateien+=("data/$f"); done < <(find "$INSTALL_VERZ/data" -maxdepth 1 -type f \( -name '*.json' -o -name '*.lic' \) ! -name 'einspielen*' -printf '%f\n' 2>/dev/null)
    if ! ( set -o pipefail; umask 077; tar -C "$INSTALL_VERZ" -cf - "${dateien[@]}" | verschluesseln "$schluessel" > "$dir/konfig.tar.enc" ) \
       || ! ( set -o pipefail; entschluesseln "$schluessel" < "$dir/konfig.tar.enc" | tar -tf - > /dev/null ); then
        GRUND=sicherung_konfig; log "ERROR" "Einstellungen nicht sicherbar."; rm -rf "$dir"; return 1
    fi
    {
        printf 'ID=%s\nAM=%s\nANLASS=%s\nVERSION=%s\nDBS=%s\nCOMPOSE=%s\n' \
            "$id" "$am" "$anlass" "$(laufende_version)" "$(printf '%s' "$dbs" | tr '\n' ',' | sed 's/,$//')" "$compose_name"
        for k in BACKEND FRONTEND MIGRATE OCR; do
            d="$(laufender_digest "lunafamily-$(tr '[:upper:]' '[:lower:]' <<< "$k")")"
            printf 'DIGEST_%s=%s\n' "$k" "$d"
        done
    } > "$dir/manifest"
    ( cd "$dir" && sha256sum ./*.enc manifest > SHA256SUMS )
    chmod 600 "$dir"/*; chmod 700 "$dir"
    SICHERUNG_ID="$id"; SICHERUNG_DIR="$dir"
    log "INFO" "Sicherung $id fertig ($(du -sm "$dir" | cut -f1) MB, geprüft, verschlüsselt)."
}

# Die neuesten 3 behalten; $1 = Kennung, die zusätzlich bleiben muss
sicherungen_rotieren() {
    local d behalten="${1:-}" n=0
    for d in $(find "$SICHERUNG_VERZ" -mindepth 1 -maxdepth 1 -type d -name 'lfu-*' -printf '%f\n' 2>/dev/null | sort -r); do
        n=$((n + 1))
        [ "$n" -le "$SICHERUNGEN_BEHALTEN" ] && continue
        [ "$d" = "$behalten" ] && continue
        rm -rf "${SICHERUNG_VERZ:?}/$d" && log "INFO" "Alte Sicherung $d entfernt."
    done
}

sicherung_unversehrt() { ( cd "$1" && sha256sum -c --quiet SHA256SUMS > /dev/null 2>&1 ); }

# Datenbanken aus einer Sicherung zurückspielen. Je Datenbank: in eine neue
# Datenbank einspielen, erst wenn das gelang, tauschen (umbenennen) und die
# alte löschen — ein Fehlschlag mittendrin lässt den Bestand stehen.
# Das Backend muss gestoppt sein. Rückgabe 1 bei Fehler.
dbs_wiederherstellen() {
    local dir="$1" schluessel cid nutzer db besitzer neu alt existiert
    schluessel="$(sicherungsschluessel)" || { log "ERROR" "BACKUP_MASTER_KEY fehlt."; return 1; }
    sicherung_unversehrt "$dir" || { log "ERROR" "Sicherung beschädigt (SHA256SUMS)."; return 1; }
    cid="$(db_container)"; [ -n "$cid" ] || return 1
    nutzer="$(db_nutzer "$cid")"
    for db in $(manifest_wert "$dir" DBS | tr ',' ' '); do
        [[ "$db" =~ ^[A-Za-z0-9_]{1,50}$ ]] && [ -f "$dir/$db.dump.enc" ] || { log "ERROR" "Sicherung unvollständig ($db)."; return 1; }
        neu="${db}__lfneu"; alt="${db}__lfalt"
        besitzer="$(docker exec -e PGOPTIONS="-c client_min_messages=warning" "$cid" psql -U "$nutzer" -d postgres -Atc "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = '$db'")"
        existiert=ja
        [[ "$besitzer" =~ ^[A-Za-z0-9_]{1,63}$ ]] || { besitzer="$nutzer"; existiert=nein; }
        log "INFO" "Spiele Datenbank $db aus der Sicherung zurück …"
        docker exec -e PGOPTIONS="-c client_min_messages=warning" "$cid" psql -U "$nutzer" -d postgres -q -v ON_ERROR_STOP=1 \
            -c "DROP DATABASE IF EXISTS \"$neu\"" -c "CREATE DATABASE \"$neu\" OWNER \"$besitzer\" TEMPLATE template0" > /dev/null \
            || { log "ERROR" "Hilfsdatenbank für $db nicht anlegbar."; return 1; }
        if ! ( set -o pipefail; entschluesseln "$schluessel" < "$dir/$db.dump.enc" \
               | docker exec -i "$cid" pg_restore -U "$nutzer" -d "$neu" --exit-on-error > /dev/null ); then
            docker exec -e PGOPTIONS="-c client_min_messages=warning" "$cid" psql -U "$nutzer" -d postgres -q -c "DROP DATABASE IF EXISTS \"$neu\"" > /dev/null 2>&1 || true
            log "ERROR" "Einspielen von $db fehlgeschlagen — Bestand unverändert."
            return 1
        fi
        # Tausch: Verbindungen trennen, umbenennen, alte löschen
        if [ "$existiert" = ja ]; then
            docker exec -e PGOPTIONS="-c client_min_messages=warning" "$cid" psql -U "$nutzer" -d postgres -q -v ON_ERROR_STOP=1 \
                -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$db' AND pid <> pg_backend_pid()" \
                -c "DROP DATABASE IF EXISTS \"$alt\"" \
                -c "ALTER DATABASE \"$db\" RENAME TO \"$alt\"" > /dev/null \
                || { log "ERROR" "Tausch der Datenbank $db fehlgeschlagen — Bestand unverändert."; return 1; }
        fi
        docker exec -e PGOPTIONS="-c client_min_messages=warning" "$cid" psql -U "$nutzer" -d postgres -q -v ON_ERROR_STOP=1 \
            -c "ALTER DATABASE \"$neu\" RENAME TO \"$db\"" > /dev/null \
            || { log "ERROR" "Tausch der Datenbank $db fehlgeschlagen (Bestand liegt unter $alt)."; return 1; }
        docker exec -e PGOPTIONS="-c client_min_messages=warning" "$cid" psql -U "$nutzer" -d postgres -q -c "DROP DATABASE IF EXISTS \"$alt\" WITH (FORCE)" > /dev/null 2>&1 || true
    done
    log "INFO" "Datenbanken aus der Sicherung $(manifest_wert "$dir" ID) zurückgespielt."
}

# Compose-Datei aus der Sicherung zurücklegen (mit .bak der jetzigen)
compose_aus_sicherung() {
    local dir="$1" schluessel name tmp
    schluessel="$(sicherungsschluessel)" || return 1
    name="$(manifest_wert "$dir" COMPOSE)"; [[ "$name" =~ ^[A-Za-z0-9_.-]{1,100}$ ]] || return 1
    tmp="$(mktemp "$INSTALL_VERZ/.compose-sicherung.XXXXXX")" || return 1
    if ( set -o pipefail; entschluesseln "$schluessel" < "$dir/konfig.tar.enc" | tar -xOf - "$name" > "$tmp" ) && [ -s "$tmp" ]; then
        cmp -s "$tmp" "$COMPOSE_DATEI" || { cp -p "$COMPOSE_DATEI" "$COMPOSE_DATEI.bak-$(date +%Y%m%d%H%M%S)"; cat "$tmp" > "$COMPOSE_DATEI"; }
        rm -f "$tmp"; return 0
    fi
    rm -f "$tmp"; return 1
}

# Zeilen ans Manifest hängen (spätere gelten) und die Prüfsummen erneuern
manifest_ergaenzen() {
    local dir="$1"; shift
    printf '%s\n' "$@" >> "$dir/manifest"
    ( cd "$dir" && sha256sum ./*.enc manifest > SHA256SUMS )
}

# Anzahl eingespielter Migrationen der Hauptdatenbank; leer = unbekannt
migrationen_zaehlen() {
    local cid nutzer db
    cid="$(db_container)"; [ -n "$cid" ] || return 0
    nutzer="$(db_nutzer "$cid")"
    db="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$cid" 2>/dev/null | sed -n 's/^POSTGRES_DB=//p')"
    docker exec "$cid" psql -U "$nutzer" -d "${db:-lunafamily}" -Atc \
        "SELECT count(*) FROM _prisma_migrations WHERE finished_at IS NOT NULL" 2>/dev/null | tr -dc 0-9
}

# --- Migration getrennt vom Tausch --------------------------------------------
# Läuft vor dem Start des neuen Backends, damit ein Fehlschlag erkennbar ist
# (Rückweg mit Datenbank aus der Sicherung). 0 = Migration erfolgreich.
migration_ausfuehren() {
    local cid code
    docker compose -f "$COMPOSE_DATEI" up -d --no-deps lunafamily-db > /dev/null 2>&1 || return 1
    cid="$(db_container)"; [ -n "$cid" ] && pg_gesund_abwarten "$cid" || return 1
    docker compose -f "$COMPOSE_DATEI" up -d --no-deps --force-recreate lunafamily-migrate > /dev/null 2>&1 || return 1
    cid="$(docker compose -f "$COMPOSE_DATEI" ps -a -q lunafamily-migrate | head -n1)"; [ -n "$cid" ] || return 1
    code="$(timeout 1800 docker wait "$cid" 2>/dev/null)"
    [ "$code" = 0 ] && return 0
    log "ERROR" "Migration fehlgeschlagen (Exit ${code:-Zeitüberschreitung}). Protokoll: docker compose -f $COMPOSE_DATEI logs lunafamily-migrate"
    return 1
}

# Wartezeit auf „gesund“: mindestens start_period + interval × (retries + 1)
# der Gesundheitsprüfung (in der Startzeit zählt „unhealthy“ nicht).
gesund_wartezeit() {
    local cid sp iv re s min="${WARTEN_GESUND_S:-240}"
    cid="$(docker compose -f "$COMPOSE_DATEI" ps -q lunafamily-backend 2>/dev/null | head -n1)"
    if [ -n "$cid" ] && read -r sp iv re < <(docker inspect -f '{{with .Config.Healthcheck}}{{.StartPeriod}} {{.Interval}} {{.Retries}}{{end}}' "$cid" 2>/dev/null) \
        && [[ "$sp$iv$re" =~ ^[0-9]+$ ]]; then
        s=$(( sp / 1000000000 + iv / 1000000000 * (re + 1) + 30 ))
        [ "$s" -gt "$min" ] && min="$s"
    fi
    echo "$min"
}

# --- Bewährungszeit (48 h) und Aufräumen --------------------------------------
BEWAEHRUNG_DIENSTE=(lunafamily-backend lunafamily-frontend lunafamily-ocr)

# befund_bewerten <basis-cid> <basis-neustarts> <cid> <status> <health> <neustarts> <oom> <exit>
# → absturz | neustart | unhealthy | neu (Container neu angelegt: Basis
# erneuern) | leer (in Ordnung). Von Hand gestoppt (Exit 0/137/143) ist kein Absturz.
befund_bewerten() {
    local bcid="$1" bneu="$2" cid="$3" status="$4" health="$5" neu="$6" oom="$7" code="$8"
    [ -n "$cid" ] || return 0
    if [ "$oom" = true ] || [ "$status" = restarting ]; then echo absturz; return 0; fi
    if { [ "$status" = exited ] || [ "$status" = dead ]; } && ! [[ "$code" =~ ^(0|137|143)$ ]]; then
        echo absturz; return 0
    fi
    if [ "$cid" != "$bcid" ]; then echo neu; return 0; fi
    [[ "$neu" =~ ^[0-9]+$ ]] && [[ "$bneu" =~ ^[0-9]+$ ]] && [ "$neu" -gt "$bneu" ] && { echo neustart; return 0; }
    [ "$health" = unhealthy ] && echo unhealthy
    return 0
}

# Zustand der LunaFamily-Container: "dienst cid status health neustarts oom exit"
container_lage() {
    local dienst cid
    for dienst in "${BEWAEHRUNG_DIENSTE[@]}"; do
        cid="$(docker compose -f "$COMPOSE_DATEI" ps -a -q "$dienst" 2>/dev/null | head -n1)"
        [ -n "$cid" ] || continue
        printf '%s %s ' "$dienst" "$cid"
        docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}ohne{{end}} {{.RestartCount}} {{.State.OOMKilled}} {{.State.ExitCode}}' "$cid" 2>/dev/null || echo "weg ohne 0 false 0"
    done
}

# Grundlinie: "dienst=cid:neustarts,…"
bewaehrung_basis() {
    local dienst cid status health neu oom code teile=""
    while read -r dienst cid status health neu oom code; do
        teile="${teile:+$teile,}$dienst=$cid:$neu"
    done < <(container_lage)
    printf '%s' "$teile"
}

# bewaehrung_entscheiden <jetzt-epoch> <bis-epoch> <befund ja|nein>
# → laeuft | aufraeumen | befund_offen
bewaehrung_entscheiden() {
    if [ "$1" -lt "$2" ]; then echo laeuft
    elif [ "$3" = ja ]; then echo befund_offen     # K-U3: nur melden, Rückweg bleibt
    else echo aufraeumen; fi
}

bewaehrung_beginnen() { # <vonVersion> <sicherung-id>
    local bis
    bis="$(iso_aus_epoch $(( $(date +%s) + BEWAEHRUNG_S )))"
    Z[BEW_BIS]="$bis"; Z[BEW_SICHERUNG]="$2"; Z[BEW_BASIS]="$(bewaehrung_basis)"
    Z[RW_VERSION]="$(ist_version "$1" && echo "$1")"; Z[RW_BIS]="$bis"
    Z[BEF_ART]=""; Z[BEF_AM]=""; Z[BEF_DIENST]=""
}

bewaehrung_beenden() {
    Z[BEW_BIS]=""; Z[BEW_SICHERUNG]=""; Z[BEW_BASIS]=""
    Z[RW_VERSION]=""; Z[RW_BIS]=""
    Z[BEF_ART]=""; Z[BEF_AM]=""; Z[BEF_DIENST]=""
}

# Ein Timerlauf in der Bewährung: Befund festhalten (nur melden), nach Ablauf
# ohne Befund aufräumen.
bewaehrung_pruefen() {
    local bis jetzt dienst cid status health neu oom code bcid bneu art basis_neu=""
    [ -n "${Z[BEW_BIS]:-}" ] || return 0
    bis="$(epoch_aus_iso "${Z[BEW_BIS]}")" || { bewaehrung_beenden; return 0; }
    jetzt="$(date +%s)"
    while read -r dienst cid status health neu oom code; do
        bcid="$(tr ',' '\n' <<< "${Z[BEW_BASIS]:-}" | sed -n "s/^$dienst=\([^:]*\):.*/\1/p")"
        bneu="$(tr ',' '\n' <<< "${Z[BEW_BASIS]:-}" | sed -n "s/^$dienst=[^:]*:\(.*\)/\1/p")"
        art="$(befund_bewerten "$bcid" "$bneu" "$cid" "$status" "$health" "$neu" "$oom" "$code")"
        case "$art" in
            neu) basis_neu=ja ;;
            absturz|neustart|unhealthy)
                if [ -z "${Z[BEF_ART]:-}" ]; then
                    Z[BEF_ART]="$art"; Z[BEF_AM]="$(iso_jetzt)"; Z[BEF_DIENST]="$dienst"
                    log "WARN" "Befund in der Bewährungszeit: $dienst ($art). Rückweg bleibt bis zur Entscheidung des Admins."
                fi ;;
        esac
    done < <(container_lage)
    [ -n "$basis_neu" ] && Z[BEW_BASIS]="$(bewaehrung_basis)"
    case "$(bewaehrung_entscheiden "$jetzt" "$bis" "$([ -n "${Z[BEF_ART]:-}" ] && echo ja || echo nein)")" in
        aufraeumen)
            log "INFO" "Bewährungszeit ohne Befund vorbei — alte LunaFamily-Abbilder werden entfernt."
            bilder_aufraeumen
            bewaehrung_beenden
            Z[PHASE]=ruhe ;;
        befund_offen) Z[PHASE]=bewaehrung ;;
        *) Z[PHASE]=bewaehrung ;;
    esac
}

# bilder_auswaehlen <registry> <datei mit benutzten Abbild-IDs>
# stdin: `docker images --no-trunc --format '{{.Repository}} {{.Tag}} {{.ID}}'`
# Ausgabe: zu entfernende Verweise (repo:tag, bei <none> die ID). Nur
# <registry>/lunafamily-{backend,frontend,migrate,ocr}; nie ein Abbild, auf dem
# ein Container steht (laufend oder gestoppt). Fremde Abbilder und Volumes nie.
bilder_auswaehlen() {
    local registry="$1" benutzt="$2" repo tag id
    declare -A gesehen=()
    while read -r repo tag id; do
        case "$repo" in
            "$registry/lunafamily-backend"|"$registry/lunafamily-frontend"|"$registry/lunafamily-migrate"|"$registry/lunafamily-ocr") ;;
            *) continue ;;
        esac
        grep -qxF "$id" "$benutzt" && continue
        if [ "$tag" = "<none>" ]; then
            [ -n "${gesehen[$id]:-}" ] && continue
            gesehen[$id]=1; echo "$id"
        else
            echo "$repo:$tag"
        fi
    done
}

bilder_aufraeumen() {
    local benutzt ref vorher nachher
    benutzt="$(mktemp)"
    docker ps -aq --no-trunc | while read -r c; do docker inspect -f '{{.Image}}' "$c" 2>/dev/null; done > "$benutzt"
    if [ ! -s "$benutzt" ]; then rm -f "$benutzt"; log "WARN" "Keine Container gefunden — es wird nichts entfernt."; return 0; fi
    vorher="$(df -B1 --output=avail "$(docker_wurzel)" 2>/dev/null | tail -n1 | tr -dc 0-9)"
    docker images --no-trunc --format '{{.Repository}} {{.Tag}} {{.ID}}' | bilder_auswaehlen "$REGISTRY" "$benutzt" | while read -r ref; do
        docker rmi "$ref" > /dev/null 2>&1 && log "INFO" "Entfernt: $ref" || log "WARN" "Nicht entfernt (noch verwendet?): $ref"
    done
    rm -f "$benutzt"
    nachher="$(df -B1 --output=avail "$(docker_wurzel)" 2>/dev/null | tail -n1 | tr -dc 0-9)"
    [ -n "$vorher" ] && [ -n "$nachher" ] && log "INFO" "Aufgeräumt: $(gb $(( nachher > vorher ? nachher - vorher : 0 ))) GB frei geworden."
    return 0
}

# --- Timer (systemd) ----------------------------------------------------------
# Alle 15 Minuten --wenn-fenster. Der Timer entscheidet nichts — das Fenster
# kommt aus zeitplan.json. Bestandsinstallationen mit dem alten täglichen
# Timer stellt der Updater selbst um (timer_umstellen).
UNIT_VERZ="${LF_SYSTEMD_VERZ:-/etc/systemd/system}"

timer_einheiten_schreiben() { # <installationsverzeichnis> <compose-datei absolut> [compose-profile]
    local verz="$1" datei="$2" profile="${3:-}" env_profile=""
    [ -n "$profile" ] && env_profile="Environment=COMPOSE_PROFILES=$profile"
    cat > "$UNIT_VERZ/lunafamily-update.service" <<UNIT
[Unit]
Description=LunaFamily: signaturgeprüfte Aktualisierung im Zeitfenster (update-onprem.sh)
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
WorkingDirectory=${verz}
Environment=COMPOSE_FILE=${datei}
${env_profile}
ExecStart=${verz}/update-onprem.sh --wenn-fenster
TimeoutStartSec=2h
UNIT
    cat > "$UNIT_VERZ/lunafamily-update.timer" <<UNIT
[Unit]
Description=LunaFamily: alle 15 Minuten Update-Zeitplan, Anforderungen und Bewährung prüfen

[Timer]
OnCalendar=*:0/15
RandomizedDelaySec=60
Persistent=false

[Install]
WantedBy=timers.target
UNIT
}

# Alte Einheit (täglich, ohne --wenn-fenster)?
timer_veraltet() { [ -f "$1" ] && ! grep -q -- '--wenn-fenster' "$1"; }

# Bestandsinstallation umstellen. Rückgabe 0, wenn umgestellt wurde.
timer_umstellen() {
    local dienst="$UNIT_VERZ/lunafamily-update.service" profile
    [ "$(id -u)" -eq 0 ] && command -v systemctl > /dev/null 2>&1 || return 1
    timer_veraltet "$dienst" || return 1
    profile="$(sed -n 's/^Environment=COMPOSE_PROFILES=//p' "$dienst" | tail -n1)"
    timer_einheiten_schreiben "$INSTALL_VERZ" "$COMPOSE_DATEI" "$profile"
    systemctl daemon-reload > /dev/null 2>&1 && systemctl restart lunafamily-update.timer > /dev/null 2>&1 || true
    log "INFO" "Update-Timer umgestellt: alle 15 Minuten, Zeitfenster aus den Einstellungen in LunaFamily."
    return 0
}

# Updater selbst erneuern — nur aus dem signaturgeprüften Migrate-Digest
# (wie die Compose-Datei); mv ersetzt die Datei, das laufende Skript bleibt.
updater_erneuern() {
    local neu="$1" ziel="$INSTALL_VERZ/update-onprem.sh" tmp
    [ -s "$neu" ] && [ -f "$ziel" ] || return 0
    cmp -s "$neu" "$ziel" && return 0
    bash -n "$neu" 2>/dev/null || { log "WARN" "Neuer Updater besteht die Syntaxprüfung nicht — der bisherige bleibt."; return 0; }
    tmp="$(mktemp "$INSTALL_VERZ/.update-onprem.sh.XXXXXX")" || return 0
    cat "$neu" > "$tmp"; chmod 700 "$tmp"; mv -f "$tmp" "$ziel"
    log "INFO" "Updater erneuert (aus dem geprüften Migrate-Abbild)."
}

# --- Abläufe ------------------------------------------------------------------
vorbereiten() {
    local alt_timer=""
    mkdir -p "$UPDATER_INTERN" "$LF_UPDATE_DIR" "$SICHERUNG_VERZ"
    chmod 700 "$UPDATER_INTERN" "$SICHERUNG_VERZ"
    chown 65532:65532 "$LF_UPDATE_DIR" 2>/dev/null || true
    chmod 750 "$LF_UPDATE_DIR" 2>/dev/null || true
    timer_umstellen && alt_timer=ja
    if [ -n "$alt_timer" ]; then zeitplan_vorgabe_anlegen automatisch; else zeitplan_vorgabe_anlegen; fi
    zustand_laden
}

bild_ref() { echo "${REGISTRY}/$1@${DIGESTS[$1]}"; }

# update_ausfuehren <anlass>: Prüfen → Platz → Laden → Sicherung → Migration
# → Tausch → Warten → Bewährung. Rückgabe 0 = aktuell oder erfolgreich.
update_ausfuehren() {
    local anlass="$1" von nach dienst sicher_dir wartezeit arbeit mig_vorher mig_nachher
    von="$(laufende_version)"
    phase_setzen pruefen
    if ! digests_pruefen; then
        ergebnis_setzen fehler "$von" "" "$GRUND"; phase_setzen "$(ruhephase)"; return 1
    fi
    if digests_laufen; then
        log "INFO" "Die Installation läuft bereits auf den aktuellen, signierten Abbildern."
        Z[VERF_VERSION]=""; Z[VERF_SEIT]=""; Z[VERF_KENNUNG]=""
        phase_setzen "$(ruhephase)"; return 0
    fi
    # Eine Fassung, die schon einmal zurückgerollt wurde, versucht das
    # Zeitfenster nicht erneut (jede Runde hieße Sicherung, Ausfall, Rückweg);
    # „Jetzt aktualisieren“ bleibt möglich.
    if [ "$anlass" = fenster ] && [ "$(digest_kennung)" = "${Z[FEHL_KENNUNG]:-}" ]; then
        log "WARN" "Diese Fassung ist schon einmal gescheitert — im Zeitfenster kein neuer Versuch (nur über „Jetzt aktualisieren“)."
        phase_setzen "$(ruhephase)"; return 0
    fi
    if ! platz_pruefen; then
        log "ERROR" "Zu wenig Platz für das Update — es wird nichts heruntergeladen."
        ergebnis_setzen zu_wenig_platz "$von" "${Z[VERF_VERSION]:-}" ""; phase_setzen "$(ruhephase)"; return 1
    fi
    phase_setzen laden
    for dienst in "${DIENSTE[@]}"; do
        docker pull --quiet "$(bild_ref "$dienst")" > /dev/null \
            || { log "ERROR" "Laden fehlgeschlagen: $(bild_ref "$dienst")"; ergebnis_setzen fehler "$von" "" laden_fehlgeschlagen; phase_setzen "$(ruhephase)"; return 1; }
    done
    nach="$(abbild_version "$(bild_ref lunafamily-backend)" /app/backend/VERSION)"

    # --- 1b. Compose-Datei aus dem geprüften Migrate-Digest (erst NACH der Signaturprüfung)
    arbeit="$(mktemp -d)"
    COMPOSE_QUELLE=""
    if compose_aus_abbild "${REGISTRY}/lunafamily-migrate@${DIGESTS[lunafamily-migrate]}" "$arbeit"; then
        COMPOSE_QUELLE="$arbeit"
    else
        log "WARN" "Das Abbild enthält noch keine Compose-Datei (älteres Release) — die bisherige bleibt."
    fi

    # Dateien aus dem tmpfs retten, solange das alte Backend noch läuft
    uploads_aus_tmpfs_retten "$INSTALL_VERZ"

    # --- Sicherung: Backend angehalten, damit nach der Sicherung nichts mehr
    # geschrieben wird (ein Rückspielen verliert dann keine Daten).
    phase_setzen sicherung
    docker compose -f "$COMPOSE_DATEI" stop lunafamily-backend > /dev/null 2>&1 || true
    if ! sicherung_anlegen update; then
        docker compose -f "$COMPOSE_DATEI" start lunafamily-backend > /dev/null 2>&1 || true
        ergebnis_setzen sicherung_fehlgeschlagen "$von" "$nach" "$GRUND"; phase_setzen "$(ruhephase)"
        rm -rf "$arbeit"; return 1
    fi
    sicher_dir="$SICHERUNG_DIR"
    # MIGRATION=ja (vorsichtig), bis nach der Migration feststeht, ob sie etwas
    # eingespielt hat — davon hängt ab, ob „Zurück“ die Datenbank zurückspielt.
    manifest_ergaenzen "$sicher_dir" "ZIEL_VERSION=$nach" "MIGRATION=ja"
    sicherungen_rotieren "${Z[BEW_SICHERUNG]:-}"

    COMPOSE_SICHERUNG=""
    [ -n "$COMPOSE_QUELLE" ] && compose_erneuern "$COMPOSE_QUELLE"
    bestand_nachziehen

    # Auf den Digest, nicht auf das Tag: Zwischen Prüfung und Start könnte
    # `:onprem` sonst schon wieder auf etwas anderes zeigen.
    export LUNAFAMILY_BACKEND_REF="@${DIGESTS[lunafamily-backend]}"
    export LUNAFAMILY_FRONTEND_REF="@${DIGESTS[lunafamily-frontend]}"
    export LUNAFAMILY_MIGRATE_REF="@${DIGESTS[lunafamily-migrate]}"
    export LUNAFAMILY_OCR_REF="@${DIGESTS[lunafamily-ocr]}"

    # Rückweg vorbereiten: laufende Abbilder als :vor-update markieren
    BILDER_GEMERKT=1
    vorstand_merken && BILDER_GEMERKT=0

    if ! postgres_anheben; then
        log "ERROR" "Postgres-Anhebung fehlgeschlagen — Rückweg auf den Stand vor dem Update."
        zuruecksetzen "$COMPOSE_SICHERUNG" "$BILDER_GEMERKT" > /dev/null 2>&1 || true
        env_refs_aus_manifest "$sicher_dir"
        Z[FEHL_KENNUNG]="$(digest_kennung)"
        ergebnis_setzen zurueckgerollt "$von" "$nach" postgres_anhebung; phase_setzen "$(ruhephase)"
        rm -rf "$arbeit"; return 1
    fi

    phase_setzen migration
    mig_vorher="$(migrationen_zaehlen)"
    if ! migration_ausfuehren; then
        Z[FEHL_KENNUNG]="$(digest_kennung)"
        docker compose -f "$COMPOSE_DATEI" stop lunafamily-backend > /dev/null 2>&1 || true
        if dbs_wiederherstellen "$sicher_dir"; then
            zuruecksetzen "$COMPOSE_SICHERUNG" "$BILDER_GEMERKT" > /dev/null 2>&1 || true
            env_refs_aus_manifest "$sicher_dir"
            ergebnis_setzen zurueckgerollt "$von" "$nach" migration_fehlgeschlagen
        else
            # Datenbank nicht sicher zurückgespielt: Backend bleibt AUS, damit
            # nichts auf einen halben Stand schreibt. Sicherung liegt bereit.
            log "ERROR" "Datenbank konnte nicht zurückgespielt werden. Backend bleibt angehalten. Sicherung: $sicher_dir"
            ergebnis_setzen fehler "$von" "$nach" db_wiederherstellung_fehlgeschlagen
        fi
        phase_setzen "$(ruhephase)"; rm -rf "$arbeit"; return 1
    fi

    mig_nachher="$(migrationen_zaehlen)"
    if [ -n "$mig_vorher" ] && [ "$mig_vorher" = "$mig_nachher" ]; then
        manifest_ergaenzen "$sicher_dir" "MIGRATION=nein"
    fi

    phase_setzen tausch
    log "INFO" "Starte Dienste auf den geprüften Abbildern neu..."
    docker compose -f "$COMPOSE_DATEI" up -d --remove-orphans

    phase_setzen warten
    wartezeit="$(gesund_wartezeit)"
    if ! backend_gesund_abwarten "$wartezeit"; then
        log "ERROR" "Backend nach dem Update nicht gesund — Rückweg."
        Z[FEHL_KENNUNG]="$(digest_kennung)"
        zuruecksetzen "$COMPOSE_SICHERUNG" "$BILDER_GEMERKT" || true
        env_refs_aus_manifest "$sicher_dir"
        log "ERROR" "Aktualisierung zurückgenommen. Bitte das Protokoll prüfen: docker compose -f $COMPOSE_DATEI logs lunafamily-backend"
        ergebnis_setzen zurueckgerollt "$von" "$nach" nicht_gesund; phase_setzen "$(ruhephase)"
        rm -rf "$arbeit"; return 1
    fi

    env_refs_setzen "$LUNAFAMILY_BACKEND_REF" "$LUNAFAMILY_FRONTEND_REF" "$LUNAFAMILY_MIGRATE_REF" "$LUNAFAMILY_OCR_REF"
    log "INFO" "Aktualisierung abgeschlossen ($anlass, $von → $nach):"
    for dienst in "${DIENSTE[@]}"; do log "INFO" "  ${dienst}@${DIGESTS[$dienst]}"; done
    bewaehrung_beginnen "$von" "$SICHERUNG_ID"
    Z[FEHL_KENNUNG]=""
    Z[VERF_VERSION]=""; Z[VERF_SEIT]=""; Z[VERF_KENNUNG]=""
    ergebnis_setzen erfolg "$von" "$nach" ""
    phase_setzen bewaehrung
    [ -n "$COMPOSE_QUELLE" ] && updater_erneuern "$COMPOSE_QUELLE/update-onprem.sh"
    rm -rf "$arbeit"
    einrichtung_offen_hinweis "$INSTALL_VERZ"
    return 0
}

# Nur nachsehen, ob eine neuere, signierte Fassung bereitsteht (Modus
# „benachrichtigen“, auch „automatisch“ außerhalb des Fensters). Installiert nie.
verfuegbar_pruefen() {
    local kennung ref version
    Z[LETZTE_PRUEFUNG]="$(date +%s)"
    if ! digests_pruefen; then
        log "WARN" "Prüfung auf neue Fassung nicht möglich ($GRUND)."; return 0
    fi
    if digests_laufen; then
        Z[VERF_VERSION]=""; Z[VERF_SEIT]=""; Z[VERF_KENNUNG]=""; return 0
    fi
    kennung="$(digest_kennung)"
    [ "$kennung" = "${Z[VERF_KENNUNG]:-}" ] && return 0
    # Version aus dem (kleinen) Migrate-Abbild lesen; danach wieder entfernen,
    # solange es nicht installiert wird.
    ref="${REGISTRY}/lunafamily-migrate@${DIGESTS[lunafamily-migrate]}"
    version="$(abbild_version "$ref" /onprem/version.json json)"
    docker rmi "$ref" > /dev/null 2>&1 || true
    Z[VERF_KENNUNG]="$kennung"; Z[VERF_VERSION]="$version"; Z[VERF_COMMIT]=""; Z[VERF_SEIT]="$(iso_jetzt)"
    if [ "$ZP_MODUS" = automatisch ]; then
        log "INFO" "Neue signierte Fassung verfügbar: $version — wird im nächsten Zeitfenster installiert."
    else
        log "INFO" "Neue signierte Fassung verfügbar: $version — wird nur auf Anforderung installiert."
    fi
}

# „Zurück zur vorigen Version“ (K-U3) — nur solange ein Rückweg besteht.
# Sind die Abbilder des Rückwegs da (per Digest lokal oder signaturgeprüft
# aus der Registry, sonst lokal als :vor-update)? Erst prüfen, dann die
# Datenbank anfassen — sonst liefe neuer Code auf der alten Datenbank
# (On-Prem-Test 2026-12-21: Datenbank zurückgespielt, Abbilder fehlten).
rueckweg_abbilder_bereit() { # <sicherungsverzeichnis>
    local m="$1" k d dienst
    for k in BACKEND FRONTEND MIGRATE OCR; do
        dienst="lunafamily-$(printf '%s' "$k" | tr '[:upper:]' '[:lower:]')"
        d="$(manifest_wert "$m" "DIGEST_$k")"
        if ist_digest "$d"; then
            abbild_bereitstellen "$dienst" "$d" && continue
        else
            docker image inspect "${REGISTRY}/${dienst}:vor-update" > /dev/null 2>&1 && continue
        fi
        log "ERROR" "Abbild für den Rückweg fehlt: $dienst — es wird nichts verändert."
        return 1
    done
}

zurueck_ausfuehren() {
    local von dir dienst
    von="$(laufende_version)"
    dir="$SICHERUNG_VERZ/${Z[BEW_SICHERUNG]:-x}"
    if [ -z "${Z[RW_VERSION]:-}" ] || [ ! -f "$dir/manifest" ]; then
        log "WARN" "Kein Rückweg vorhanden."; ergebnis_setzen fehler "$von" "" kein_rueckweg; return 1
    fi
    if ! rueckweg_abbilder_bereit "$dir"; then
        ergebnis_setzen fehler "$von" "${Z[RW_VERSION]}" abbild_fehlt; return 1
    fi
    # Die Fassung, von der der Admin zurückgeht, versucht das Zeitfenster
    # nicht wieder von selbst (nur „Jetzt aktualisieren“).
    for dienst in "${DIENSTE[@]}"; do DIGESTS["$dienst"]="$(laufender_digest "$dienst")"; done
    Z[FEHL_KENNUNG]="$(digest_kennung)"
    phase_setzen tausch
    docker compose -f "$COMPOSE_DATEI" stop lunafamily-backend > /dev/null 2>&1 || true
    if [ "$(manifest_wert "$dir" MIGRATION)" = ja ]; then
        # Das Update hat migriert: alter Code passt nur zur alten Datenbank.
        # Daten seit dem Update gingen dabei verloren — deshalb vorher den
        # jetzigen Stand sichern (auch dieser Schritt bleibt umkehrbar).
        if ! sicherung_anlegen zurueck; then
            docker compose -f "$COMPOSE_DATEI" start lunafamily-backend > /dev/null 2>&1 || true
            ergebnis_setzen sicherung_fehlgeschlagen "$von" "${Z[RW_VERSION]}" "$GRUND"; phase_setzen "$(ruhephase)"; return 1
        fi
        sicherungen_rotieren "${Z[BEW_SICHERUNG]}"
        if ! dbs_wiederherstellen "$dir"; then
            docker compose -f "$COMPOSE_DATEI" start lunafamily-backend > /dev/null 2>&1 || true
            ergebnis_setzen fehler "$von" "${Z[RW_VERSION]}" db_wiederherstellung_fehlgeschlagen; phase_setzen "$(ruhephase)"; return 1
        fi
    fi
    compose_aus_sicherung "$dir" || log "WARN" "Compose-Datei aus der Sicherung nicht lesbar — die jetzige bleibt."
    env_refs_aus_manifest "$dir"
    unset LUNAFAMILY_BACKEND_REF LUNAFAMILY_FRONTEND_REF LUNAFAMILY_MIGRATE_REF LUNAFAMILY_OCR_REF
    docker compose -f "$COMPOSE_DATEI" up -d --remove-orphans
    phase_setzen warten
    if backend_gesund_abwarten "$(gesund_wartezeit)"; then
        ergebnis_setzen zurueckgerollt "$von" "${Z[RW_VERSION]}" auf_anforderung
        bewaehrung_beenden; phase_setzen ruhe; return 0
    fi
    ergebnis_setzen fehler "$von" "${Z[RW_VERSION]}" nicht_gesund; phase_setzen "$(ruhephase)"; return 1
}

# Abbild per Digest bereitstellen (lokal oder signaturgeprüft aus der Registry)
abbild_bereitstellen() { # <dienst> <digest>
    local ref="${REGISTRY}/$1@$2"
    docker image inspect "$ref" > /dev/null 2>&1 && return 0
    command -v cosign > /dev/null 2>&1 && cosign verify "$ref" \
        --certificate-identity-regexp "$SIGNIER_IDENTITAET" \
        --certificate-oidc-issuer "$SIGNIER_ISSUER" > /dev/null 2>&1 \
        && docker pull --quiet "$ref" > /dev/null 2>&1
}

# Eine der Sicherungen wiederherstellen (Datenbanken, Compose-Datei, Fassung
# der Abbilder). Vorher eine Sicherung des jetzigen Stands, damit auch das
# Wiederherstellen rückgängig zu machen ist.
wiederherstellen_ausfuehren() {
    local id="$1" von dir k d dienst
    von="$(laufende_version)"
    dir="$SICHERUNG_VERZ/$id"
    if ! ist_kennung "$id" || [ ! -f "$dir/manifest" ] || ! sicherung_unversehrt "$dir"; then
        log "WARN" "Sicherung $id unbekannt oder beschädigt."
        ergebnis_setzen fehler "$von" "" sicherung_unbekannt; return 1
    fi
    for k in BACKEND FRONTEND MIGRATE OCR; do
        d="$(manifest_wert "$dir" "DIGEST_$k")"; dienst="lunafamily-$(tr '[:upper:]' '[:lower:]' <<< "$k")"
        if ist_digest "$d" && ! abbild_bereitstellen "$dienst" "$d"; then
            log "ERROR" "Abbild der Sicherung nicht verfügbar: $dienst@$d"
            ergebnis_setzen fehler "$von" "$(manifest_wert "$dir" VERSION)" abbild_fehlt; return 1
        fi
    done
    phase_setzen sicherung
    docker compose -f "$COMPOSE_DATEI" stop lunafamily-backend > /dev/null 2>&1 || true
    if ! sicherung_anlegen wiederherstellen; then
        docker compose -f "$COMPOSE_DATEI" start lunafamily-backend > /dev/null 2>&1 || true
        ergebnis_setzen sicherung_fehlgeschlagen "$von" "$(manifest_wert "$dir" VERSION)" "$GRUND"; phase_setzen "$(ruhephase)"; return 1
    fi
    phase_setzen tausch
    if ! dbs_wiederherstellen "$dir"; then
        docker compose -f "$COMPOSE_DATEI" start lunafamily-backend > /dev/null 2>&1 || true
        ergebnis_setzen fehler "$von" "$(manifest_wert "$dir" VERSION)" wiederherstellung_fehlgeschlagen
        phase_setzen "$(ruhephase)"; return 1
    fi
    compose_aus_sicherung "$dir" || log "WARN" "Compose-Datei aus der Sicherung nicht lesbar — die jetzige bleibt."
    env_refs_aus_manifest "$dir"
    unset LUNAFAMILY_BACKEND_REF LUNAFAMILY_FRONTEND_REF LUNAFAMILY_MIGRATE_REF LUNAFAMILY_OCR_REF
    docker compose -f "$COMPOSE_DATEI" up -d --remove-orphans
    phase_setzen warten
    bewaehrung_beenden
    sicherungen_rotieren "$id"
    if backend_gesund_abwarten "$(gesund_wartezeit)"; then
        ergebnis_setzen erfolg "$von" "$(manifest_wert "$dir" VERSION)" wiederhergestellt
        phase_setzen ruhe; return 0
    fi
    ergebnis_setzen fehler "$von" "$(manifest_wert "$dir" VERSION)" nicht_gesund; phase_setzen ruhe; return 1
}

# „Neue Version behalten“: Der Admin entscheidet nach
# einem Befund in der Bewährungszeit, die laufende Fassung zu behalten. Dann
# wird wie nach einer Bewährung ohne Befund aufgeräumt und der Rückweg
# geschlossen. Ohne offene Bewährung tut die Anforderung nichts.
behalten_ausfuehren() {
    if [ -z "${Z[BEW_BIS]:-}" ] || [ -z "${Z[RW_VERSION]:-}" ]; then
        log "INFO" "„Behalten“ angefordert, aber kein Rückweg offen — nichts zu tun."
        return 0
    fi
    log "INFO" "Neue Fassung wird behalten — alte LunaFamily-Abbilder werden entfernt."
    bilder_aufraeumen
    bewaehrung_beenden
    Z[PHASE]=ruhe
}

# Ein Timerlauf (alle 15 min). updaterZuletztGesehen wird in JEDEM Lauf
# geschrieben — das Backend meldet sonst nach 30 min „nicht erreichbar“.
lauf_wenn_fenster() {
    local aktion jetzt
    vorbereiten
    zeitplan_lesen
    jetzt="$(date +%s)"
    bewaehrung_pruefen
    aktion="$(aktion_bestimmen "$jetzt")"
    # Anforderungen VOR der Ausführung als erledigt merken: Bricht der Lauf ab,
    # wiederholt der nächste Timerlauf sie nicht im Kreis.
    case "$aktion" in
        wiederherstellen)
            Z[WH_ERLEDIGT]="$ZP_WH_AM"; phase_setzen angefordert
            wiederherstellen_ausfuehren "$ZP_WH_ID" || true ;;
        zurueck)
            Z[ZURUECK_ERLEDIGT]="$ZP_ZURUECK"; phase_setzen angefordert
            zurueck_ausfuehren || true ;;
        behalten)
            Z[BEHALTEN_ERLEDIGT]="$ZP_BEHALTEN"
            behalten_ausfuehren ;;
        jetzt)
            Z[JETZT_ERLEDIGT]="$ZP_JETZT"; phase_setzen angefordert
            update_ausfuehren jetzt || true ;;
        fenster\ *)
            Z[LETZTES_FENSTER]="${aktion#fenster }"; zustand_speichern
            log "INFO" "Update-Fenster offen (${aktion#fenster })."
            update_ausfuehren fenster || true ;;
        pruefen) verfuegbar_pruefen ;;
    esac
    # Nach dem Lauf steht die Phase immer auf ruhe oder bewaehrung
    Z[PHASE]="$(ruhephase)"
    platz_frei_messen
    zustand_speichern
    status_schreiben
}

# Nur einen Lauf zur Zeit (Timer und Aufruf von Hand)
sperre_nehmen() {
    mkdir -p "$UPDATER_INTERN" && chmod 700 "$UPDATER_INTERN"
    command -v flock > /dev/null 2>&1 || return 0
    exec 9> "$UPDATER_INTERN/lauf.sperre"
    flock -n 9 || { log "INFO" "Ein anderer Update-Lauf ist aktiv — dieser endet."; exit 0; }
}

# Altlasten von Bestandsinstallationen nachziehen (vor dem Neustart; jeder
# Schritt nur ergänzend, idempotent).
bestand_nachziehen() {
    # --- 2b. Proxy-Kette für Bestandsinstallationen ------------------------------
    # Bis 2026-09-18 setzte install.sh TRUST_PROXY_HOPS nicht; mit Caddy vor nginx
    # sah das Backend jede Anfrage mit der IP von Caddy. Liegt ein Caddyfile neben
    # der Compose-Datei, läuft Caddy — dann sind es zwei Hops. Ein vorhandener
    # Wert wird nicht angefasst.
    if [ -f "$INSTALL_VERZ/Caddyfile" ] && ! grep -q '^TRUST_PROXY_HOPS=' "$INSTALL_VERZ/.env" 2>/dev/null; then
        printf 'TRUST_PROXY_HOPS=2\n' >> "$INSTALL_VERZ/.env"
        log "INFO" "TRUST_PROXY_HOPS=2 in .env ergänzt (Caddy → nginx → Backend)"
    fi

    # --- 2b½. Adresse für Links in Mails (FRONTEND_URL) -------------------------
    # Bis 2026-10-21 setzte install.sh sie nicht; das Backend fiel auf
    # http://localhost:6173 zurück, jeder Link „Passwort zurücksetzen“ führte ins
    # Leere. Nur ergänzen, nie ersetzen: mit Domain (LF_DOMAIN) deren https://-
    # Adresse, mit Caddy ohne Domain die Server-IP. Ohne Caddy (--plain-http)
    # kennt nur der Betreiber die Adresse seines Terminators — dann Hinweis.
    if [ -f "$INSTALL_VERZ/backend.env" ] && ! grep -q '^FRONTEND_URL=.\+' "$INSTALL_VERZ/backend.env"; then
        frontend_url="$(frontend_url_bestand "$INSTALL_VERZ")"
        if [ -n "$frontend_url" ]; then
            sed -i '/^FRONTEND_URL=$/d' "$INSTALL_VERZ/backend.env"
            printf '\n# Adresse für Links in Mails (vom Updater ergänzt)\nFRONTEND_URL=%s\n' "$frontend_url" >> "$INSTALL_VERZ/backend.env"
            log "INFO" "FRONTEND_URL=$frontend_url in backend.env ergänzt (Links in Mails)"
        else
            log "WARN" "FRONTEND_URL fehlt in backend.env — Links in Mails (Passwort zurücksetzen) funktionieren nicht. Bitte FRONTEND_URL=https://<adresse> eintragen."
        fi
    fi

    # LF_APP_URL: neuer Name derselben Adresse.
    # Bestand hat nur FRONTEND_URL — Wert übernehmen, nie ersetzen. Ohne den
    # Eintrag fiele das Backend mit Warnung auf FRONTEND_URL zurück.
    if [ -f "$INSTALL_VERZ/backend.env" ] && ! grep -q '^LF_APP_URL=.\+' "$INSTALL_VERZ/backend.env"; then
        app_url="$(grep -m1 '^FRONTEND_URL=.\+' "$INSTALL_VERZ/backend.env" | cut -d= -f2-)"
        if [ -n "$app_url" ]; then
            sed -i '/^LF_APP_URL=$/d' "$INSTALL_VERZ/backend.env"
            printf '\n# Adresse der App (vom Updater aus FRONTEND_URL übernommen)\nLF_APP_URL=%s\n' "$app_url" >> "$INSTALL_VERZ/backend.env"
            log "INFO" "LF_APP_URL=$app_url in backend.env ergänzt"
        fi
    fi

    # --- 2b¾. Ablageort der Dateien (STORAGE_LOCAL_PATH) --------------------------
    # Bis 2026-10-21 fehlte er überall; das Backend schrieb alle Dateien ins tmpfs
    # (/tmp/lunafamily-uploads), nach jedem Neustart waren sie weg. Die neue
    # Compose-Datei setzt ihn; backend.env zusätzlich, falls die Compose-Datei
    # lokal geändert ist und nicht ersetzt wurde. Vor dem Umschalten noch die
    # Dateien aus dem laufenden Container retten — der Neustart leert das tmpfs.
    if [ -f "$INSTALL_VERZ/backend.env" ] && ! grep -q '^STORAGE_LOCAL_PATH=.\+' "$INSTALL_VERZ/backend.env"; then
        printf '\n# Dauerhafter Ablageort der Dateien (vom Updater ergänzt)\nSTORAGE_LOCAL_PATH=/app/backend/uploads\n' >> "$INSTALL_VERZ/backend.env"
        log "INFO" "STORAGE_LOCAL_PATH in backend.env ergänzt (Dateien bleiben über Neustarts erhalten)"
    fi

    # --- 2c. Laufzeitrollen-Secret für Bestandsinstallationen --------------------
    # Früher verband sich das Backend als Cluster-Superuser. Neuinstallationen
    # bekommen secrets/db_app_password.txt über install.sh; eine Bestandsinstallation,
    # die nur über dieses Skript aktualisiert wird, durchläuft install.sh nie erneut
    # — deshalb hier nachziehen. lunafamily-migrate legt die Rolle beim nächsten
    # Start damit an; bis dahin bleibt
    # das Backend auf dem alten Zugang, weil loader.onprem.js ohne die Datei nichts
    # überschreibt.
    if [ ! -s "$INSTALL_VERZ/secrets/db_app_password.txt" ]; then
        openssl rand -hex 24 > "$INSTALL_VERZ/secrets/db_app_password.txt"
        chmod 600 "$INSTALL_VERZ/secrets/db_app_password.txt"
        log "INFO" "secrets/db_app_password.txt angelegt (Laufzeitrolle wird beim Neustart eingerichtet)"
    fi

    # --- 2c½. Redis-Passwort für Bestandsinstallationen --------------------------
    # Redis läuft seit fix-background-execution (6.x) mit --requirepass aus
    # secrets/redis_password.txt, und das Backend startet in Produktion nicht mehr
    # ohne dieses Passwort. Neuinstallationen bekommen die Datei über install.sh;
    # Bestandsinstallationen hier. Redis hält keine dauerhaften Daten (--save ""),
    # der Neustart mit Passwort ist verlustfrei; laufende Queue-Jobs gehen verloren.
    if [ ! -s "$INSTALL_VERZ/secrets/redis_password.txt" ]; then
        openssl rand -hex 24 > "$INSTALL_VERZ/secrets/redis_password.txt"
        chmod 600 "$INSTALL_VERZ/secrets/redis_password.txt"
        log "INFO" "secrets/redis_password.txt angelegt (Redis läuft ab dem Neustart mit Passwort)"
    fi

    # --- 2d. Sicherungsordner für Bestandsinstallationen -------------------------
    # Seit 2026-09-29 bindet docker-compose.onprem.yml ./backups ein. Fehlt der
    # Ordner, legt Docker ihn als root an, und der Container (node, UID 1000)
    # kann keine Sicherung schreiben.
    if [ ! -d "$INSTALL_VERZ/backups" ]; then
        mkdir -p "$INSTALL_VERZ/backups"
        chmod 700 "$INSTALL_VERZ/backups"
        log "INFO" "Sicherungsordner backups/ angelegt"
    fi

    # --- 2d½. Sicherungs-Schlüssel für Bestandsinstallationen -------------------
    # install.sh erzeugte BACKUP_MASTER_KEY bis 2026-09-29 nicht — ohne ihn
    # antwortet jede Sicherungs-Route mit 503. Nur ergänzen, nie ersetzen.
    if [ -f "$INSTALL_VERZ/backend.env" ] && ! grep -q '^BACKUP_MASTER_KEY=.\+' "$INSTALL_VERZ/backend.env"; then
        sed -i '/^BACKUP_MASTER_KEY=$/d' "$INSTALL_VERZ/backend.env"
        printf '\n# Sicherungs-Schlüssel — einmalig erzeugt, niemals ändern!\nBACKUP_MASTER_KEY=%s\n' \
            "$(openssl rand -hex 32)" >> "$INSTALL_VERZ/backend.env"
        log "INFO" "BACKUP_MASTER_KEY ergänzt (Sicherungen waren bisher nicht möglich)"
    fi

    # --- 2e. Rechte für den Backend-Container (distroless nonroot, UID 65532) ----
    # Wie install.sh (dort begründet): Secrets lesbar, data/uploads/logs/backups
    # beschreibbar; db_password bleibt root, db_app_password 65532:root 640.
    # Idempotent — zieht Bestandsinstallationen nach (vorher root bzw. UID 1000).
    BACKEND_UID=65532
    (
        cd "$INSTALL_VERZ" || exit 0
        mkdir -p data uploads logs backups
        chown -R "$BACKEND_UID:$BACKEND_UID" data uploads logs backups 2>/dev/null || true
        # Update-Ablage (Update im Zeitfenster): Das Backend schreibt dort
        # zeitplan.json und liest status.json. Nur das Verzeichnis selbst bekommt
        # den Eigentümer, Dateien des Updaters bleiben root (lesbar, 644).
        mkdir -p update
        chown "$BACKEND_UID:$BACKEND_UID" update 2>/dev/null || true
        chmod 750 update
        for s in jwt_secret jwt_refresh_secret jwt_2fa_secret smtp_pass; do
            [ -f "secrets/$s.txt" ] || continue
            chown "$BACKEND_UID:$BACKEND_UID" "secrets/$s.txt" 2>/dev/null || true
            chmod 600 "secrets/$s.txt"
        done
        if [ -f secrets/db_app_password.txt ]; then
            chown "$BACKEND_UID:0" secrets/db_app_password.txt 2>/dev/null || true
            chmod 640 secrets/db_app_password.txt
        fi
        # Backend (65532) und Redis (group_add 65532) lesen redis_password: 65532:65532 640.
        if [ -f secrets/redis_password.txt ]; then
            chown "$BACKEND_UID:$BACKEND_UID" secrets/redis_password.txt 2>/dev/null || true
            chmod 640 secrets/redis_password.txt
        fi
    )
    log "INFO" "Rechte für den Backend-Container geprüft (UID $BACKEND_UID)"
}

main() {
    # Fehler behandeln die Abläufe selbst (Status, Rückweg) — ein stiller
    # Abbruch durch `set -e` mitten im Update hinterließe keinen Status.
    set +eu
    [ -f "$COMPOSE_DATEI" ] || abbruch "Compose-Datei nicht gefunden ($COMPOSE_DATEI)."
    case "${1:-}" in
        --wenn-fenster)
            sperre_nehmen
            lauf_wenn_fenster
            ;;
        --timer-einrichten)
            [ "$(id -u)" -eq 0 ] || abbruch "Nur als root."
            timer_einheiten_schreiben "$INSTALL_VERZ" "$COMPOSE_DATEI" "${COMPOSE_PROFILES:-}"
            systemctl daemon-reload && systemctl enable --now lunafamily-update.timer > /dev/null 2>&1 \
                || abbruch "Update-Timer konnte nicht aktiviert werden."
            ;;
        ''|--jetzt)
            # Direkter Aufruf (von Hand, oder der alte tägliche Timer einer
            # Bestandsinstallation, den vorbereiten() gleich umstellt).
            command -v cosign > /dev/null 2>&1 || abbruch "cosign ist nicht installiert. Ohne Signaturprüfung wird nicht aktualisiert."
            sperre_nehmen
            vorbereiten
            zeitplan_lesen
            bewaehrung_pruefen
            update_ausfuehren direkt; rc=$?
            Z[PHASE]="$(ruhephase)"
            platz_frei_messen; zustand_speichern; status_schreiben
            [ "$rc" -eq 0 ] || { log "ERROR" "Aktualisierung nicht durchgeführt (${Z[ERG_GRUND]:-${Z[ERG_ART]:-Fehler}}). Die Installation läuft auf der bisherigen Fassung."; exit 1; }
            ;;
        *)
            echo "Aufruf: $0 [--wenn-fenster | --timer-einrichten]" >&2
            exit 2 ;;
    esac
}

# Hinweis, solange die Einrichtung nicht abgeschlossen ist (Datei data/einrichtungscode.sha256).
einrichtung_offen_hinweis() {
    local verz="$1"
    [ -f "$verz/data/einrichtungscode.sha256" ] || return 0
    log "WARN" "Einrichtung offen: Die Instanz ist noch nicht eingerichtet. Im Browser den Assistenten öffnen und den Einrichtungscode eingeben."
    log "WARN" "Code verloren? Neuen erzeugen: docker exec lunafamily-backend /nodejs/bin/node dist/backend/src/cli/einrichtungscode.js"
}

# Nur beim Aufruf als Programm ausführen — nicht, wenn ein Test die Datei per
# `source` einbindet, um einzelne Funktionen zu prüfen.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi

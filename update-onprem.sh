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
# Aufruf per systemd-Timer oder cron, z. B. täglich:
#   0 3 * * *  /opt/lunafamily/update-onprem.sh >> /var/log/lunafamily-update.log 2>&1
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
# gar nicht angemeldet ist.
REGISTRY_AUS_ENV="$(sed -n 's/^REGISTRY=//p' "$(dirname "$COMPOSE_DATEI")/.env" 2>/dev/null | tail -1 || true)"
REGISTRY="${REGISTRY:-${REGISTRY_AUS_ENV:-ghcr.io/lunafamily-ai}}"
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

main() {
# --- Voraussetzungen ---------------------------------------------------------
command -v cosign > /dev/null 2>&1 || abbruch "cosign ist nicht installiert. Ohne Signaturprüfung wird nicht aktualisiert."
# Keyless: kein Schlüssel-Pin mehr. Geprüft wird unten gegen die feste
# Signier-Identität ($SIGNIER_IDENTITAET / $SIGNIER_ISSUER). TUF-Wurzel
# (Fulcio/Rekor) einmal einrichten — ohne sie schlägt der erste Verify fehl.
cosign initialize > /dev/null 2>&1 || true
[ -f "$COMPOSE_DATEI" ] || abbruch "Compose-Datei nicht gefunden ($COMPOSE_DATEI)."

# --- 1. Digests auflösen und prüfen -----------------------------------------
# Erst ALLE prüfen, dann erst umschalten. Sonst liefe die Installation nach
# einem Fehlschlag auf halber Strecke mit einem neuen Backend und einem alten
# Frontend — ein Zustand, den niemand getestet hat.
declare -A DIGESTS

for dienst in "${DIENSTE[@]}"; do
    abbild="${REGISTRY}/${dienst}:onprem"
    log "INFO" "Löse Digest auf: $abbild"

    if ! digest="$(docker buildx imagetools inspect "$abbild" --format '{{.Manifest.Digest}}' 2>/dev/null)"; then
        # Rückfall für ältere Docker-Fassungen ohne buildx imagetools.
        docker pull --quiet "$abbild" > /dev/null || abbruch "Abbild nicht erreichbar: $abbild"
        digest="$(docker image inspect "$abbild" --format '{{index .RepoDigests 0}}' | cut -d@ -f2)"
    fi

    [ -n "$digest" ] || abbruch "Digest für $abbild liess sich nicht bestimmen."

    log "INFO" "Prüfe Signatur (keyless): ${dienst}@${digest}"
    if ! cosign verify "${REGISTRY}/${dienst}@${digest}" \
           --certificate-identity-regexp "$SIGNIER_IDENTITAET" \
           --certificate-oidc-issuer "$SIGNIER_ISSUER" > /dev/null 2>&1; then
        abbruch "Signatur für ${dienst}@${digest} ist NICHT gültig. Das Abbild stammt nicht von uns — oder nicht mehr."
    fi
    log "INFO" "Signatur gültig: ${dienst}@${digest}"
    DIGESTS["$dienst"]="$digest"
done

# --- 1b. Compose-Datei aus dem geprüften Migrate-Digest -----------------------
COMPOSE_SICHERUNG=""
ARBEIT_COMPOSE="$(mktemp -d)"
trap 'rm -rf "$ARBEIT_COMPOSE"' EXIT
if compose_aus_abbild "${REGISTRY}/lunafamily-migrate@${DIGESTS[lunafamily-migrate]}" "$ARBEIT_COMPOSE"; then
    compose_erneuern "$ARBEIT_COMPOSE"
else
    log "WARN" "Das Abbild enthält noch keine Compose-Datei (älteres Release) — die bisherige bleibt."
fi

# --- 2. Umschalten -----------------------------------------------------------
# Auf den Digest, nicht auf das Tag: Zwischen Prüfung und Start könnte `:onprem`
# sonst schon wieder auf etwas anderes zeigen. Genau diese Lücke macht ein
# veränderliches Tag unbrauchbar für einen Update-Kanal.
export LUNAFAMILY_BACKEND_REF="@${DIGESTS[lunafamily-backend]}"
export LUNAFAMILY_FRONTEND_REF="@${DIGESTS[lunafamily-frontend]}"
export LUNAFAMILY_MIGRATE_REF="@${DIGESTS[lunafamily-migrate]}"
export LUNAFAMILY_OCR_REF="@${DIGESTS[lunafamily-ocr]}"

# --- 2b. Proxy-Kette für Bestandsinstallationen ------------------------------
# Bis 2026-09-18 setzte install.sh TRUST_PROXY_HOPS nicht; mit Caddy vor nginx
# sah das Backend jede Anfrage mit der IP von Caddy. Liegt ein Caddyfile neben
# der Compose-Datei, läuft Caddy — dann sind es zwei Hops. Ein vorhandener
# Wert wird nicht angefasst.
INSTALL_VERZ="$(dirname "$COMPOSE_DATEI")"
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
uploads_aus_tmpfs_retten "$INSTALL_VERZ"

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

# Rückweg vorbereiten: laufende Abbilder als :vor-update markieren
BILDER_GEMERKT=1
vorstand_merken && BILDER_GEMERKT=0

# Postgres-Hauptversion: vor dem Neustart, sonst startet die Datenbank nicht.
if ! postgres_anheben; then
    log "ERROR" "Postgres-Anhebung fehlgeschlagen — Rückweg auf den Stand vor dem Update."
    zuruecksetzen "$COMPOSE_SICHERUNG" "$BILDER_GEMERKT" || true
    exit 1
fi

log "INFO" "Starte Dienste auf den geprüften Abbildern neu..."
docker compose -f "$COMPOSE_DATEI" up -d --remove-orphans

if ! backend_gesund_abwarten "${WARTEN_GESUND_S:-240}"; then
    log "ERROR" "Backend nach dem Update nicht gesund — Rückweg."
    zuruecksetzen "$COMPOSE_SICHERUNG" "$BILDER_GEMERKT" || true
    log "ERROR" "Aktualisierung zurückgenommen. Bitte das Protokoll prüfen: docker compose -f $COMPOSE_DATEI logs lunafamily-backend"
    exit 1
fi

log "INFO" "Aktualisierung abgeschlossen:"
for dienst in "${DIENSTE[@]}"; do
    log "INFO" "  ${dienst}@${DIGESTS[$dienst]}"
done

# Einrichtung noch offen? Solange
# die Code-Datei liegt, kann nur mit dem Einrichtungscode eingerichtet werden.
einrichtung_offen_hinweis "$INSTALL_VERZ"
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

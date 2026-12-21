# LunaFamily — On-Premise

**LunaFamily** ist das digitale Zuhause für deine Familie: Termine, Aufgaben, Dokumente,
Finanzen, Gesundheit und mehr — alles an einem Ort, auf der eigenen Maschine.

Mit der **On-Premise-Version** läuft LunaFamily komplett auf **deinem eigenen Server**.
Deine Daten verlassen niemals dein Haus.

---

## Was LunaFamily kann

- 📅 **Termine & Kalender** — gemeinsamer Familienkalender, Erinnerungen, wiederkehrende Termine
- ✅ **Aufgaben & To-dos** — Aufgaben verteilen, Unteraufgaben, Kategorien, Einkaufslisten
- 👨‍👩‍👧‍👦 **Familienstammbaum** — Verwandtschaft, Geburtstage, Kontakte übersichtlich
- 🗂️ **Dokumenten-Tresor** — Verträge, Zeugnisse, Versicherungen sicher ablegen (mit Virenscan)
- 💶 **Finanzen & Banking** — Konten, Umsätze, Verträge im Blick
- 🍎 **Ernährung & Gesundheit** — Kalorien-Tracker, Gewicht, Gesundheitsdaten
- 📓 **Tagebuch & Notizen** — private Einträge, teilbar innerhalb der Familie
- ✉️ **Nachrichten** — interne Familien-Kommunikation
- 📱 **Mobile-App** — iOS & Android, funktioniert auch offline (automatische Synchronisierung)

---

## Kostenlos & Premium

LunaFamily ist **teilweise kostenlos**. Die Grundfunktionen kannst du dauerhaft gratis nutzen,
erweiterte Module schaltest du mit einer Lizenz frei.

| Funktion | Kostenlos | Premium (Lizenz) |
|---|:---:|:---:|
| Termine & Kalender | ✅ | ✅ |
| Aufgaben & To-dos | ✅ | ✅ |
| Kontakte & Familienstammbaum | ✅ | ✅ |
| Mobile-App (offline) | ✅ | ✅ |
| Dokumenten-Tresor (Virenscan) | — | ✅ |
| Finanzen & Banking | — | ✅ |
| Ernährung & Gesundheit | — | ✅ |
| Tagebuch & Nachrichten | — | ✅ |
| KI-Funktionen | — | ✅ |

> Welche Module aktiv sind, bestimmt deine Lizenz. Ohne Lizenz läuft LunaFamily im
> kostenlosen Umfang weiter. Upgrade jederzeit möglich — ohne Neuinstallation.

---

## Installation

### Voraussetzungen

- Ein Linux-Server (z. B. Mini-PC zuhause, NAS oder gemieteter Server)
- **Mindestens 4 GB Arbeitsspeicher** — der mitgelieferte Virenscanner braucht
  allein etwa 1,5 GB
- **Ausgehender Internetzugang** zu `database.clamav.net`, damit der Virenscanner
  seine Signaturen aktuell hält
- **Docker** + **Docker Compose v2** *(installiert der Installer bei Bedarf automatisch)*
- Eine **E-Mail-Adresse** für dein Konto

### 1. Registrieren — auf der Homepage oder später im Browser

Beide Wege führen zum selben Ergebnis:

- **Vorab auf der Homepage:** Registriere dich auf https://lunafamily.eu/onpremise.
  Du bestätigst deine Adresse mit einem 6-stelligen Code und bekommst danach
  deinen **Aktivierungscode** per E-Mail. Er gilt 14 Tage.
- **Erst installieren:** Überspringe diesen Schritt. Der Einrichtungs-Assistent
  registriert dich nach der Installation im Browser.

### 2. Installieren — herunterladen, prüfen, ausführen

```bash
curl -fsSLO https://get.lunafamily.eu/install.sh
sudo bash install.sh --code DEIN-AKTIVIERUNGSCODE
```

Ohne Aktivierungscode lässt du `--code` weg.

**Signatur prüfen (empfohlen, vor dem Ausführen):** Jede Fassung von `install.sh` ist
signiert. Mit [cosign](https://docs.sigstore.dev/cosign/system_config/installation/)
stellst du fest, ob die Datei unverändert aus diesem Repository stammt:

```bash
curl -fsSLO https://get.lunafamily.eu/install.sh.cosign.bundle
cosign verify-blob \
  --bundle install.sh.cosign.bundle \
  --certificate-identity-regexp '^https://github.com/LunaFamily-AI/LunaFamily/\.github/workflows/onprem-signieren\.yml@refs/(heads/main|tags/.*)$' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  install.sh
```

Erscheint `Verified OK`, ist die Datei echt. Bei jeder anderen Ausgabe die Datei
**nicht ausführen** und support@lunafamily.eu schreiben.

Der Installer kümmert sich um Datenbank, Sicherheit und Start und nennt dir am
Ende die Adresse deiner Installation und einen Einrichtungscode.

**Empfohlen — mit eigener Domain & öffentlich anerkanntem Zertifikat:**

```bash
sudo bash install.sh --domain familie.example.de --email du@example.de
```

Kurzform ohne Prüfung: `curl -fsSL https://get.lunafamily.eu/install.sh | sudo bash`

Der Installer lädt die Programmdateien nur von `ghcr.io/lunafamily-ai` oder von
Adressen unter `lunafamily.eu`. Nennt der Lizenzserver ein anderes Ziel, bricht er ab.
Wer die Images selbst spiegelt, gibt sein Ziel mit `LF_REGISTRY=<Ziel>` an.

### 3. Einrichten im Browser

Öffne die genannte Adresse. Der Assistent fragt nach dem Einrichtungscode. Hast du
ohne Aktivierungscode installiert, registrierst du dich hier mit deiner
E-Mail-Adresse (Code per Mail). Danach legst du das Inhaber-Konto an. Hast du
schon ein Konto oder ziehst von einer anderen Installation um, wählst du dort
„Bestehendes Konto verbinden“ bzw. „Umziehen“.

### Verschlüsselung

LunaFamily wird **immer verschlüsselt ausgeliefert**. Es gibt drei Varianten:

| Aufruf | Zugang | Zertifikat |
|---|---|---|
| `--domain <domain> --email <mail>` | `https://<domain>` | Let's Encrypt, öffentlich anerkannt, mit HSTS |
| *(ohne Angabe — Vorgabe)* | `https://<server-ip>` | von LunaFamily selbst ausgestellt; der Browser warnt einmalig |
| `--plain-http` | `http://<server-ip>` | **keins** — nur zulässig, wenn ein eigener TLS-Terminator davorsteht |

Die Installation bleibt in allen drei Varianten aus dem Heimnetz erreichbar. In den
beiden TLS-Varianten nimmt Caddy die Verbindungen auf den Ports 80/443 an und leitet
Port 80 auf HTTPS um; das Frontend selbst ist nur noch lokal gebunden.

Zur Warnung des Browsers bei der Vorgabe-Variante: die Verbindung ist verschlüsselt,
nur der Aussteller ist dem Browser unbekannt. Wer die Warnung loswerden will, nutzt
entweder `--domain` oder importiert die lokale Wurzel einmalig als vertrauenswürdig —
der Installer zeigt den passenden Befehl an.

**`--plain-http` ohne vorgeschalteten TLS-Terminator bedeutet:** Anmeldedaten,
Kalender, Gesundheits- und Kontaktdaten laufen im Klartext durch das Netz. Jedes Gerät
im selben Netz kann mitlesen und Sitzungen übernehmen. Über das Netz dürfen so keine
Familiendaten übertragen werden.

---

## Verwaltung

Alle Befehle im Installationsverzeichnis (Standard: `/opt/lunafamily`):

```bash
# Auf neueste Version aktualisieren
docker compose -f docker-compose.onprem.yml pull
docker compose -f docker-compose.onprem.yml up -d

# Logs ansehen
docker compose -f docker-compose.onprem.yml logs -f

# Stoppen / Starten
docker compose -f docker-compose.onprem.yml down
docker compose -f docker-compose.onprem.yml up -d
```

> **Updates:** Der Installer richtet eine Update-Prüfung ein (systemd-Timer,
> alle 15 Minuten). In LunaFamily legst du unter Einstellungen → System-Update
> fest, ob dein Server nur Bescheid gibt (Vorgabe) oder in einem Zeitfenster
> selbst aktualisiert. Vor jedem Update prüft er die Signatur der Images und
> legt eine Sicherung an. Abschalten: `systemctl disable --now lunafamily-update.timer`.

### Virenscanner

Jede hochgeladene Datei — Dokumente, Belege, Profilbilder, Logos — wird vor dem
Speichern auf Schadsoftware geprüft. Dafür läuft ein eigener Virenscanner
(ClamAV) als Teil der Installation mit; einrichten musst du nichts.

- **Erster Start:** Der Scanner lädt seine Signaturen und braucht dafür einige
  Minuten. Bis er bereit ist, sind Datei-Uploads noch nicht möglich; alles
  andere funktioniert bereits.
- **Aktualisierung:** Die Signaturen werden automatisch mehrmals pro Stunde
  aus dem Internet (`database.clamav.net`) aktualisiert. Ist der Zugang
  gesperrt, arbeitet der Scanner mit dem zuletzt geladenen Stand weiter.
- **Zustand prüfen:** `docker compose -f docker-compose.onprem.yml ps lunafamily-clamav`
  — „healthy“ heißt: bereit.

Ist der Scanner nicht erreichbar, lehnt LunaFamily Uploads ab, statt Dateien
ungeprüft anzunehmen.

### Eigene KI im Heimnetz

Unter **Einstellungen → KI** lässt sich eine eigene KI eintragen, z. B. Ollama
oder ein OpenAI-kompatibler Server. Erlaubt sind Adressen im Heimnetz
(`10.x`, `172.16–31.x`, `192.168.x`), auch per `http`.

- **KI auf einem anderen Rechner:** dessen LAN-Adresse eintragen, z. B.
  `http://192.168.178.120:3000/v1`.
- **KI auf demselben Rechner:** `http://host.docker.internal:<Port>` eintragen.
  `localhost` zeigt im Container auf LunaFamily selbst, nicht auf den Rechner.
  Die KI muss dafür auf der Docker-Schnittstelle lauschen, nicht nur auf
  `127.0.0.1`.
- **Gesperrt** sind Link-Local- und Metadaten-Adressen (`169.254.x.x`, `fe80::`).
- Die frühere Variable `AI_LOCAL_ENDPOINT_ALLOWLIST` in `backend.env` wird dafür
  nicht mehr gebraucht. Ist sie gesetzt, gilt sie weiter.

### Daten & Backup

Deine Daten liegen in Docker-Volumes und im Installationsverzeichnis:
`secrets/`, `data/`, `uploads/`, `logs/`. Für ein Backup genügt es, das
Installationsverzeichnis und das Datenbank-Volume zu sichern.

#### Schlüssel und Wiederherstellungscode sicher verwahren

Die Sicherungen aus der App sind verschlüsselt. Den Schlüssel dazu trägt jede
Sicherung geschützt in sich; geöffnet wird er mit dem Hauptschlüssel
`BACKUP_MASTER_KEY` aus `backend.env` (vom Installer einmalig erzeugt).

- **`backend.env` und `secrets/` zusätzlich getrennt vom Server aufbewahren**
  (z. B. verschlüsselter USB-Stick oder Passwort-Manager). Ohne diese Dateien
  lassen sich die Sicherungen auf einem neuen Server nicht öffnen.
- **`BACKUP_MASTER_KEY` nie ändern.** Ein neuer Wert macht alle bisherigen
  Sicherungen unlesbar.
- **Wiederherstellungscode anlegen:** In der App unter *Einstellungen →
  Sicherung* kann der Inhaber einen Wiederherstellungscode erzeugen. Er wird
  **genau einmal** angezeigt und nirgends gespeichert — ausdrucken oder im
  Passwort-Manager ablegen, nicht auf demselben Server. Ein neuer Code ersetzt
  den alten.

**Notfall: neuer Server, alte `backend.env` verloren.** LunaFamily neu
installieren, die Sicherungsdatei in das Sicherungsverzeichnis kopieren und
den Schlüssel mit dem Wiederherstellungscode übernehmen:

```bash
docker exec -it lunafamily-backend /nodejs/bin/node dist/backend/src/cli/sicherungsschluessel-aus-code.js <Sicherungsdatei>
```

Der Code wird abgefragt (nicht als Argument, damit er nicht in der
Befehlshistorie landet). Danach die Sicherung wie gewohnt in der App einspielen.
Ohne `backend.env` **und** ohne Wiederherstellungscode kann niemand die
Sicherungen öffnen — auch LunaFamily nicht.

---

### Lizenzprüfung und Datenschutz

Dein Server meldet sich einmal am Tag beim Anbieter, um die Lizenz zu
bestätigen. Dabei werden keine Daten deiner Familie übertragen. Ohne
Verbindung läuft dein Server 7 Tage unverändert weiter und danach im
kostenlosen Umfang; deine Daten bleiben lesbar und exportierbar.

## Optionen des Installers

| Option | Beschreibung |
|---|---|
| `--code <CODE>` | Optional. Aktivierungscode aus der E-Mail; ohne ihn registrierst du dich im Browser |
| `--domain <DOMAIN>` | Aktiviert HTTPS (Let's Encrypt) für diese Domain |
| `--email <EMAIL>` | Kontakt-E-Mail für das Zertifikat |
| `--dir <PFAD>` | Installationsverzeichnis (Standard: `/opt/lunafamily`) |
| `--yes` | Keine Rückfragen (automatische Installation) |

---

## Hilfe & Support

- 🌐 Website: https://lunafamily.eu
- ✉️ Support: support@lunafamily.eu

Deine Familie. Deine Daten. Dein Server.

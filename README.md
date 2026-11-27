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
- 💬 **Messenger (WhatsApp)** — Termin-/Aufgaben-Benachrichtigungen über eine selbstgehostete, On-Premise-exklusive WhatsApp-Anbindung (inoffizielle Anbindung, siehe Hinweis in den Einstellungen)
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
| Messenger (WhatsApp) | — | ✅ |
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
- Einen **Aktivierungscode** — den bekommst du per E-Mail nach der Registrierung

### 1. Registrieren

Registriere dich auf **https://lunafamily.eu/onpremise** mit deiner E-Mail-Adresse.
Du erhältst eine Bestätigungs-E-Mail und danach deinen **Aktivierungscode**.

### 2. Installieren — ein einziger Befehl

Führe auf deinem Server diesen Befehl aus:

```bash
curl -fsSL https://get.lunafamily.eu | bash -s -- --code DEIN-AKTIVIERUNGS-CODE
```

Das war's. Der Installer kümmert sich um alles: Lizenz, Datenbank, Sicherheit und Start.

**Empfohlen — mit eigener Domain & öffentlich anerkanntem Zertifikat:**

```bash
curl -fsSL https://get.lunafamily.eu | bash -s -- \
    --code DEIN-AKTIVIERUNGS-CODE \
    --domain familie.example.de \
    --email du@example.de
```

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

### 3. Loslegen

Öffne anschließend die vom Installer angezeigte Adresse im Browser — `https://<server-ip>`
bzw. deine Domain — und lege im **Einrichtungs-Assistenten** dein Administrator-Konto an.
Fertig!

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

> **Updates kommen derzeit nicht automatisch.** Für ein Update entweder das
> Installationsskript erneut ausführen (Zugangsdaten, Lizenz und Daten bleiben
> erhalten) oder die beiden Befehle unter „Auf neueste Version aktualisieren“.
> Dabei wird die Signatur der Images noch nicht geprüft. Automatische,
> signaturgeprüfte Updates mit Hinweis im Admin-Bereich sind in Arbeit.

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

Ihr Server meldet sich einmal am Tag beim Anbieter, um die Lizenz zu
bestätigen. Dabei werden nur technische Kennungen übertragen (Installations-
und Lizenzkennung, Programmversion, Anzahl der Benutzer), keine Daten Ihrer
Familie. Ohne Verbindung läuft Ihr Server 7 Tage unverändert weiter und
danach im kostenlosen Umfang; Ihre Daten bleiben lesbar und exportierbar.

## Optionen des Installers

| Option | Beschreibung |
|---|---|
| `--code <CODE>` | **Pflicht.** Dein Aktivierungscode aus der E-Mail |
| `--domain <DOMAIN>` | Aktiviert HTTPS (Let's Encrypt) für diese Domain |
| `--email <EMAIL>` | Kontakt-E-Mail für das Zertifikat |
| `--dir <PFAD>` | Installationsverzeichnis (Standard: `/opt/lunafamily`) |
| `--yes` | Keine Rückfragen (automatische Installation) |

---

## Hilfe & Support

- 🌐 Website: https://lunafamily.eu
- ✉️ Support: support@lunafamily.online

Deine Familie. Deine Daten. Dein Server.

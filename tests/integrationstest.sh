#!/usr/bin/env bash
# Integrationstest: baut das Abbild und prueft es gegen einen
# Wegwerf-Webserver — keine einzige echte Fremd-URL wird angefasst.
#
#   tests/integrationstest.sh              aufraeumen am Ende
#   tests/integrationstest.sh --behalten   Aufbau stehen lassen
set -euo pipefail

cd "$(dirname "$0")/.."

BEHALTEN=0
[[ "${1:-}" == "--behalten" ]] && BEHALTEN=1

# Compose-Projektname. Laufen mehrere Tests parallel auf einem Docker-Host,
# bekommt jeder per WEBCRON_TEST_PROJEKT einen eigenen Namen.
PROJEKT="${WEBCRON_TEST_PROJEKT:-webcron-test}"

COMPOSE=(docker compose -f docker-compose.test.yml -p "$PROJEKT")

# Zwischendateien pro Lauf, damit parallele Laeufe sich nicht stoeren.
ARBEIT=$(mktemp -d)

aufraeumen() {
    if [[ $BEHALTEN -eq 1 ]]; then
        echo
        echo "Aufbau bleibt stehen. Abbauen mit:"
        echo "  ${COMPOSE[*]} down -v"
        return
    fi
    echo
    echo "--- Abbau ---"
    rm -rf "$ARBEIT"
    "${COMPOSE[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
}
trap aufraeumen EXIT

fehler=0
pruefe() {  # pruefe "<Beschreibung>" <Befehl...>
    local beschreibung="$1"; shift
    if "$@" >"$ARBEIT/pruefung.log" 2>&1; then
        echo "  OK    $beschreibung"
    else
        echo "  FEHL  $beschreibung"
        sed 's/^/          /' "$ARBEIT/pruefung.log" | head -20
        fehler=$((fehler + 1))
    fi
}
pruefe_scheitert() {  # wie pruefe, aber der Befehl MUSS fehlschlagen
    local beschreibung="$1"; shift
    if "$@" >"$ARBEIT/pruefung.log" 2>&1; then
        echo "  FEHL  $beschreibung (Befehl war unerwartet erfolgreich)"
        sed 's/^/          /' "$ARBEIT/pruefung.log" | head -20
        fehler=$((fehler + 1))
    else
        echo "  OK    $beschreibung"
    fi
}

log_enthaelt() {  # log_enthaelt <dienst> <muster>
    "${COMPOSE[@]}" logs "$1" 2>/dev/null | grep -q "$2"
}

# Wartet, bis ein Muster im Log eines Dienstes auftaucht. Ein starres
# `sleep` reicht nicht: Auf langsamen CI-Runnern hinkt der Docker-Logstrom
# dem Ereignis um Sekunden hinterher — genau daran ist ein Lauf schon
# gescheitert, obwohl der Aufruf selbst laengst durch war.
warte_auf_log() {  # warte_auf_log <dienst> <muster> <sekunden>
    local rest="$3"
    while (( rest > 0 )); do
        log_enthaelt "$1" "$2" && return 0
        sleep 1
        rest=$((rest - 1))
    done
    log_enthaelt "$1" "$2"
}

ui_prozess_nobody() {
    "${COMPOSE[@]}" exec -T webcron ps -o user,args | grep '[h]ttpd' | grep -q '^nobody'
}

status_ui() {
    "${COMPOSE[@]}" exec -T webcron curl -sf http://127.0.0.1:8080/cgi-bin/status
}

echo "--- Aufbau (Projekt: $PROJEKT) ---"
"${COMPOSE[@]}" up -d --build

echo
echo "--- Konfigurationspruefung ---"
pruefe "gueltige Konfiguration wird angenommen" \
    "${COMPOSE[@]}" run --rm --no-deps webcron --pruefen
pruefe_scheitert "kaputte Konfiguration wird abgelehnt" \
    "${COMPOSE[@]}" run --rm --no-deps -e WEBCRON_JOBS=/tests/kaputt.cron webcron --pruefen
pruefe_scheitert "fehlende Konfiguration fuehrt zum Abbruch" \
    "${COMPOSE[@]}" run --rm --no-deps -e WEBCRON_JOBS=/gibts/nicht webcron --pruefen
pruefe_scheitert "kaputte Kopfzeile wird abgelehnt" \
    "${COMPOSE[@]}" run --rm --no-deps -e WEBCRON_JOBS=/tests/kaputt-kopf.cron webcron --pruefen

# Header-Werte sind Secrets. Sie duerfen in keiner Ausgabe auftauchen —
# genau das ist schon passiert: Die Startausgabe druckte die rohe Crontab
# samt X-Cron-Secret-Wert in die Container-Logs.
"${COMPOSE[@]}" run --rm --no-deps -e WEBCRON_JOBS=/tests/kopf.cron webcron --pruefen \
    > "$ARBEIT/pruefen-ausgabe.txt" 2>&1 || true
pruefe "--pruefen nennt den Header-Namen (maskiert)" \
    grep -q 'X-Cron-Secret:\*\*\*' "$ARBEIT/pruefen-ausgabe.txt"
pruefe_scheitert "--pruefen verraet den Header-Wert nicht" \
    grep -q 'geheim' "$ARBEIT/pruefen-ausgabe.txt"

# Konfigurationsdatei mit Windows-Zeilenenden (CRLF) ist gueltig, eine mit
# Steuerzeichen nicht -- beides wird im Container erzeugt, nicht im Repo
# (git koennte Zeilenenden umschreiben).
pruefe "Konfiguration mit CRLF-Zeilenenden wird angenommen" \
    "${COMPOSE[@]}" run --rm --no-deps --entrypoint sh webcron -c \
    "printf '* * * * *  http://ziel/takt  X-K:v\\r\\n' > /tmp/j.cron && WEBCRON_JOBS=/tmp/j.cron webcron --pruefen"
pruefe_scheitert "Konfiguration mit Steuerzeichen wird abgelehnt" \
    "${COMPOSE[@]}" run --rm --no-deps --entrypoint sh webcron -c \
    "printf '* * * * *  http://ziel/ta\\033kt\\n' > /tmp/j.cron && WEBCRON_JOBS=/tmp/j.cron webcron --pruefen"

# Rechte der Konfigurationsdatei: Die Testdaten sind nur fuer root lesbar
# (siehe docker-compose.test.yml) -- wie im Betrieb. Eine fuer alle lesbare
# Datei muss eine Warnung ausloesen, eine unlesbare einen klaren Abbruch.
"${COMPOSE[@]}" run --rm --no-deps webcron --pruefen > "$ARBEIT/rechte-root.txt" 2>&1 || true
pruefe "nur root lesbare Konfiguration wird angenommen" \
    grep -q 'Konfiguration in Ordnung' "$ARBEIT/rechte-root.txt"
pruefe_scheitert "nur root lesbare Konfiguration: keine Warnung" \
    grep -q WARNUNG "$ARBEIT/rechte-root.txt"
"${COMPOSE[@]}" run --rm --no-deps --entrypoint sh webcron -c \
    'cp /tests/takt.cron /tmp/offen.cron && chmod 644 /tmp/offen.cron && WEBCRON_JOBS=/tmp/offen.cron webcron --pruefen' \
    > "$ARBEIT/rechte-offen.txt" 2>&1 || true
pruefe "fuer alle lesbare Konfiguration: --pruefen warnt" \
    grep -q WARNUNG "$ARBEIT/rechte-offen.txt"
rc=0
"${COMPOSE[@]}" run --rm --no-deps --entrypoint sh webcron -c \
    'cp /tests/takt.cron /tmp/zu.cron && chmod 000 /tmp/zu.cron && WEBCRON_JOBS=/tmp/zu.cron webcron --pruefen' \
    > "$ARBEIT/rechte-zu.txt" 2>&1 || rc=$?
pruefe "Konfiguration ohne Leserecht: Abbruch mit Exit != 0" test "$rc" -ne 0
pruefe "Konfiguration ohne Leserecht: Meldung nennt das Problem" \
    grep -q 'nicht lesbar' "$ARBEIT/rechte-zu.txt"

# Meldungen zu kaputten Zeilen duerfen keine Teile der Zeile nennen: sie
# landen in den Container-Logs. Je Fall: --pruefen muss scheitern und darf
# keinen der Werte 'geheimN' ausgeben.
lehne_ab_ohne_wert() {  # lehne_ab_ohne_wert "<Beschreibung>" "<Zeile>"
    local beschreibung="$1" zeile="$2"
    if "${COMPOSE[@]}" run --rm --no-deps --entrypoint sh webcron -c \
        "printf '%s\\n' '$zeile' > /tmp/j.cron && WEBCRON_JOBS=/tmp/j.cron webcron --pruefen" \
        > "$ARBEIT/ablehnung.txt" 2>&1; then
        echo "  FEHL  $beschreibung (wurde angenommen)"
        fehler=$((fehler + 1))
    elif grep -q 'geheim' "$ARBEIT/ablehnung.txt"; then
        echo "  FEHL  $beschreibung (Meldung nennt einen Wert)"
        sed 's/^/          /' "$ARBEIT/ablehnung.txt" | head -20
        fehler=$((fehler + 1))
    else
        echo "  OK    $beschreibung"
    fi
}
lehne_ab_ohne_wert "Meldung nennt bei fehlendem Cron-Feld die Zeile nicht" \
    '0 0 1 http://ziel/x?token=geheim5 X-K:geheim6'
lehne_ab_ohne_wert "Meldung nennt bei verschobenen Feldern die URL nicht" \
    '0 0 1 http://ziel/x?token=geheim5 X-K:geheim6 X-L:geheim6'
lehne_ab_ohne_wert "Meldung nennt bei falschem Schema die URL nicht" \
    '0 0 1 1 * htps://nutzer:geheim5@ziel/x?t=geheim5'
lehne_ab_ohne_wert "Meldung nennt bei ungueltigem Header-Namen den Wert nicht" \
    '0 0 1 1 * http://ziel/x X_Api_Key:geheim6'
lehne_ab_ohne_wert "Meldung nennt bei 'Authorization:Bearer <token>' das Token nicht" \
    '0 0 1 1 * http://ziel/x Authorization:Bearer geheim7'
# Unkodiertes # im Passwort: der Host-Teil endete am #, Name und
# Passwortanfang stuenden als "Host" in Logs und Status-UI.
lehne_ab_ohne_wert "unkodiertes # im Passwort wird abgelehnt, ohne Name und Passwort zu nennen" \
    '0 0 1 1 * https://geheim8:Abc#geheim8@ziel/x'
lehne_ab_ohne_wert "unkodiertes / im Passwort wird abgelehnt, ohne Name und Passwort zu nennen" \
    '0 0 1 1 * https://geheim8:Abc/geheim8@ziel/x'
# Ergibt das Stueck vor dem # bzw. ? zufaellig einen gueltigen Host[:Port],
# entscheidet das @ dahinter: im Fragment oder in einem Query-String direkt
# hinter dem Host abgelehnt. curl fragte sonst den Namen als Host an.
lehne_ab_ohne_wert "Passwort aus Ziffern vor einem unkodierten # wird abgelehnt" \
    '0 0 1 1 * http://geheim9:123#geheim9@ziel/x'
lehne_ab_ohne_wert "Token ohne Doppelpunkt vor einem unkodierten # wird abgelehnt" \
    '0 0 1 1 * https://geheim9#rest@ziel/x'
lehne_ab_ohne_wert "unkodiertes ? im Passwort wird abgelehnt" \
    '0 0 1 1 * https://geheim9@geheim9?x@ziel/x'
# Ein @ im Pfad bleibt erlaubt (/@name). Bei einem unkodierten / im Passwort
# fragt curl dann den Namen als Host an: Die Zeile wird angenommen, der Host
# maskiert, und beim Abruf ersetzt webcron curls Fehlermeldung ("Could not
# resolve host: <Name>") -- kein Log nennt Name oder Passwort.
"${COMPOSE[@]}" run --rm --no-deps --entrypoint sh webcron -c \
    "printf '%s\\n' '* * * * * http://geheim9:123/geheim9@ziel/x' > /tmp/j.cron && WEBCRON_JOBS=/tmp/j.cron webcron --pruefen" \
    > "$ARBEIT/at-hinten.txt" 2>&1 || true
pruefe "@ im Pfad: Zeile angenommen, Host maskiert" \
    grep -q 'http://\*\*\*/\*\*\*' "$ARBEIT/at-hinten.txt"
pruefe_scheitert "@ im Pfad: Ausgabe nennt weder Name noch Passwort" \
    grep -q 'geheim9' "$ARBEIT/at-hinten.txt"
"${COMPOSE[@]}" run --rm --no-deps --entrypoint sh webcron -c \
    "printf '%s\\n' '* * * * * http://geheim9:123/geheim9@ziel/x' > /tmp/j.cron && WEBCRON_JOBS=/tmp/j.cron webcron --einmal" \
    > "$ARBEIT/at-hinten-abruf.txt" 2>&1 || true
pruefe "@ im Pfad, Abruf: curls Fehlermeldung wird ersetzt" \
    grep -q 'curl-Fehlermeldung unterdrueckt' "$ARBEIT/at-hinten-abruf.txt"
pruefe_scheitert "@ im Pfad, Abruf: kein Log nennt Name oder Passwort" \
    grep -q 'geheim9' "$ARBEIT/at-hinten-abruf.txt"

# Scheitert mktemp, bricht webcron-abruf ab, ohne irgendetwas zu loeschen
# (frueher stand dort ein Ausweichpfad /dev/null, den die Trap entfernte).
# mktemp scheitert hier an einem Verzeichnis ohne Schreibrecht (root hat im
# Testaufbau kein CAP_DAC_OVERRIDE); eine Attrappe in /tmp ginge nicht, denn
# Dockers tmpfs ist noexec.
# Das Skript in Hochkommas soll erst im Container expandiert werden:
# shellcheck disable=SC2016
pruefe "ohne Zwischendatei: Abbruch mit Meldung, /dev/null bleibt Geraet" \
    "${COMPOSE[@]}" run --rm --no-deps --entrypoint sh webcron -c '
        mkdir -p /tmp/l/jobs
        echo http://ziel/takt > /tmp/l/jobs/1
        chmod 555 /tmp/l
        WEBCRON_LAUFDIR=/tmp/l webcron-abruf --job 1 2>/tmp/fehler; rc=$?
        [ "$rc" = 2 ] && grep -q Zwischendatei /tmp/fehler && [ -c /dev/null ]'

# Abbruch vor dem Abruf (hier: Jobdatei fehlt) meldet sich wie jeder
# gescheiterte Aufruf: FEHLER-Zeile im Log und FEHLER-Stand fuer die
# Status-UI -- sonst zeigte sie weiter das letzte OK.
# shellcheck disable=SC2016
"${COMPOSE[@]}" run --rm --no-deps --entrypoint sh webcron -c '
    mkdir -p /tmp/l/jobs
    WEBCRON_LAUFDIR=/tmp/l webcron-abruf --job 3; echo "rc=$?"
    cut -f4 /tmp/l/status/3' > "$ARBEIT/frueh.txt" 2>&1 || true
pruefe "fehlende Jobdatei: Exit 2" grep -qx 'rc=2' "$ARBEIT/frueh.txt"
pruefe "fehlende Jobdatei: FEHLER-Zeile im Log" \
    grep -q 'FEHLER  HTTP 000  0s  Job 3' "$ARBEIT/frueh.txt"
pruefe "fehlende Jobdatei: Status-UI zeigt FEHLER" grep -qx 'FEHLER' "$ARBEIT/frueh.txt"

echo
echo "--- Einmal-Modus ---"
pruefe "erreichbare URL wird als OK gewertet" \
    "${COMPOSE[@]}" run --rm -e WEBCRON_JOBS=/tests/einmal.cron webcron --einmal
pruefe_scheitert "HTTP 404 wird als Fehler gewertet" \
    "${COMPOSE[@]}" run --rm -e WEBCRON_JOBS=/tests/fehl.cron webcron --einmal
pruefe "Kopfzeile wird mitgesendet (Ziel verlangt X-Cron-Secret)" \
    "${COMPOSE[@]}" run --rm -e WEBCRON_JOBS=/tests/kopf.cron webcron --einmal
pruefe_scheitert "Gegenprobe: ohne Kopfzeile lehnt das Ziel mit 403 ab" \
    "${COMPOSE[@]}" run --rm -e WEBCRON_JOBS=/tests/kopf-ohne.cron webcron --einmal

"${COMPOSE[@]}" run --rm -e WEBCRON_JOBS=/tests/verbindung-fehlt.cron webcron --einmal \
    > "$ARBEIT/verbindung.txt" 2>&1 || true
pruefe "Aufruf ohne Verbindung wird als Fehler gemeldet" \
    grep -q 'FEHLER' "$ARBEIT/verbindung.txt"
pruefe_scheitert "die Ausgabe zu einer gescheiterten Verbindung nennt keinen URL-Teil" \
    grep -q 'geheim4' "$ARBEIT/verbindung.txt"

# Nach einer Serverantwort (5xx) wird nicht wiederholt: Der Server hat den
# Aufruf womoeglich schon begonnen.
pruefe_scheitert "HTTP 503 wird als Fehler gewertet" \
    "${COMPOSE[@]}" run --rm -e WEBCRON_JOBS=/tests/serverfehler.cron webcron --einmal
# Der Logstrom hinkt hinterher: erst auf die erste Anfrage warten, dann zaehlen.
genau_eine_anfrage() {  # genau_eine_anfrage <pfad>
    warte_auf_log ziel "GET $1" 30 || return 1
    sleep 3
    test "$("${COMPOSE[@]}" logs ziel 2>/dev/null | grep -c "GET $1")" -eq 1
}
pruefe "nach HTTP 503 kein zweiter Aufruf (genau eine Anfrage beim Ziel)" \
    genau_eine_anfrage /dienst-weg

pruefe_scheitert "Kopfzeilen-Job folgt keiner Weiterleitung (3xx ist Fehler)" \
    "${COMPOSE[@]}" run --rm -e WEBCRON_JOBS=/tests/weiter.cron webcron --einmal
pruefe_scheitert "das Weiterleitungsziel wurde nie angefragt" \
    log_enthaelt ziel 'GET /sekundaer'
# Jobs ohne Kopfzeilen folgen nur auf denselben Host: Eine kompromittierte
# Zielseite darf webcron nicht auf andere Hosts (lokales Netz) lenken.
pruefe "Job ohne Kopfzeilen folgt einer Weiterleitung auf denselben Host" \
    "${COMPOSE[@]}" run --rm -e WEBCRON_JOBS=/tests/weiter-selbst.cron webcron --einmal
pruefe "das Ziel auf demselben Host wurde angefragt" \
    warte_auf_log ziel 'GET /selbst-ziel' 10
pruefe_scheitert "Job ohne Kopfzeilen folgt keiner Weiterleitung auf einen fremden Host" \
    "${COMPOSE[@]}" run --rm -e WEBCRON_JOBS=/tests/weiter-fremd.cron webcron --einmal
pruefe_scheitert "das Ziel auf dem fremden Host wurde nie angefragt" \
    log_enthaelt ziel 'GET /fremd-ziel'

echo
echo "--- Zeitplan-Betrieb (warte auf den ersten Takt, bis zu 90 s) ---"
pruefe "supercronic ruft die URL nach Zeitplan auf" \
    warte_auf_log ziel 'GET /takt' 90
pruefe "der Aufruf steht als OK in den Container-Logs" \
    warte_auf_log webcron 'OK  *HTTP 200 .* Job 1  http://ziel/\*\*\*' 30
pruefe "auch der Kopfzeilen-Job kommt durch die Crontab (HTTP 200 auf /kopf)" \
    warte_auf_log webcron 'OK  *HTTP 200 .* Job 5  http://ziel/\*\*\*' 30
pruefe_scheitert "das Startprotokoll verraet den Header-Wert nicht" \
    log_enthaelt webcron 'geheim'
pruefe "URL mit %-Kodierung kommt samt Kopfzeile an (Ziel antwortet 200)" \
    warte_auf_log webcron 'OK  *HTTP 200 .* Job 4  http://ziel/\*\*\*' 30
pruefe "der Aufruf mit Query-String kam beim Ziel an" \
    warte_auf_log ziel 'GET /takt?token=geheim2' 30
pruefe_scheitert "der Query-String steht in keinem Log von webcron (crond-Joblog eingeschlossen)" \
    log_enthaelt webcron 'geheim2'
pruefe "eckige Klammern in der URL kommen wortwoertlich beim Ziel an (kein curl-Globbing)" \
    warte_auf_log ziel 'GET /takt?a\[0\]=1&token=geheim3' 30
pruefe_scheitert "kein Log von webcron nennt den Query-String mit Klammern (curl-Fehlermeldung)" \
    log_enthaelt webcron 'geheim3'
pruefe_scheitert "kein Log von webcron meldet ein ungueltiges curl-Muster" \
    log_enthaelt webcron 'bad range'
# Auch der Pfad kann ein Secret sein (Drupal /cron/<key>, Webhook-IDs):
# Logs und Status-UI nennen nur Schema und Host.
pruefe_scheitert "kein Log von webcron nennt einen URL-Pfad" \
    log_enthaelt webcron 'ziel/takt'
pruefe_scheitert "kein Log von webcron nennt den Pfad eines Kopfzeilen-Jobs" \
    log_enthaelt webcron 'ziel/kopf'
# maskiere() bereinigt curls Fehlerausgabe. Geprueft wird die Funktion aus dem
# Abbild mit dessen sed: userinfo endet am letzten @, ein rohes @ im Passwort
# bleibt nicht teilweise stehen.
# shellcheck disable=SC2016
maskiert() {  # maskiert <text>: Ausgabe von maskiere() aus webcron-abruf
    "${COMPOSE[@]}" exec -T webcron sh -c \
        'eval "$(sed -n "/^maskiere() {/,/^}/p" /usr/local/bin/webcron-abruf)"; printf "%s\n" "$1" | maskiere' \
        sh "$1"
}
pruefe "maskiere() schneidet userinfo am letzten @ ab (rohes @ im Passwort)" \
    test "$(maskiert 'curl: (6) https://nutzer:p@ss@h.example/pfad?x=1')" = 'curl: (6) https://***@h.example/***'
pruefe "maskiere() maskiert auch den Host bei unkodiertem # im Passwort" \
    test "$(maskiert 'curl: (3) https://nutzer:Abc#123@h.example/pfad')" = 'curl: (3) https://***/***'
pruefe "maskiere() maskiert auch den Host bei unkodiertem / im Passwort" \
    test "$(maskiert 'curl: (3) https://nutzer:Abc/123@h.example/pfad')" = 'curl: (3) https://***/***'

echo
echo "--- Kein root-Prozess (#25) ---"
# Nach dem Start laeuft kein Prozess mehr als root: supercronic (PID 1) als
# webcron, die Status-UI als nobody. `ps` zeigt die Benutzernamen.
prozesse() { "${COMPOSE[@]}" exec -T webcron ps -o user,pid,args; }
prozesse > "$ARBEIT/prozesse.txt" || : > "$ARBEIT/prozesse.txt"
pruefe "es laeuft ein supercronic" grep -q '[s]upercronic' "$ARBEIT/prozesse.txt"
# Das `ps` selbst startet `docker exec` als root und taucht in der Liste auf.
pruefe_scheitert "kein Prozess laeuft als root" \
    sh -c "grep -v 'ps -o user' '$ARBEIT/prozesse.txt' | grep -q '^root'"
pruefe "supercronic ist PID 1 und gehoert webcron" grep -Eq '^webcron +1 .*supercronic' "$ARBEIT/prozesse.txt"
pruefe_scheitert "der Zeitplaner (webcron) kann die Konfiguration nicht lesen" \
    "${COMPOSE[@]}" exec -T --user webcron webcron cat /tests/takt.cron
# Ein Probelauf per docker exec neben dem laufenden Dienst: eigenes
# Laufverzeichnis, Abrufe als webcron -- die Jobdateien des Dienstes bleiben.
pruefe "--einmal per docker exec neben dem laufenden Dienst" \
    "${COMPOSE[@]}" exec -T webcron webcron --einmal
# shellcheck disable=SC2016
pruefe "--einmal laesst kein Laufverzeichnis in /tmp zurueck" \
    "${COMPOSE[@]}" exec -T webcron sh -c 'test -z "$(find /tmp -mindepth 1 -maxdepth 1)"'
pruefe "Gegenprobe: der Zeitplaner liest seine eigene Jobdatei" \
    "${COMPOSE[@]}" exec -T --user webcron webcron cat /run/webcron/jobs/1

echo
echo "--- Status-UI ---"
status_ui > "$ARBEIT/statusseite.html" || : > "$ARBEIT/statusseite.html"
pruefe "Status-UI (httpd) laeuft als nobody" \
    ui_prozess_nobody
pruefe_scheitert "nobody kann die Jobdateien (Secrets) nicht lesen" \
    "${COMPOSE[@]}" exec -T --user nobody webcron cat /run/webcron/jobs/2
# $WEBCRON_JOBS soll erst im Container expandiert werden:
# shellcheck disable=SC2016
pruefe_scheitert "nobody kann auch die Konfigurationsdatei selbst nicht lesen" \
    "${COMPOSE[@]}" exec -T --user nobody webcron sh -c 'cat "$WEBCRON_JOBS"'
# shellcheck disable=SC2016
pruefe "Gegenprobe: root liest die Konfigurationsdatei" \
    "${COMPOSE[@]}" exec -T webcron sh -c 'cat "$WEBCRON_JOBS"'
pruefe_scheitert "Dateisystem ist schreibgeschuetzt" \
    "${COMPOSE[@]}" exec -T webcron touch /usr/schreibtest
pruefe "Statusseite antwortet" test -s "$ARBEIT/statusseite.html"
pruefe "Statusseite zeigt den Job (Nummer, Schema und Host)" \
    grep -q 'Job 1: http://ziel/\*\*\*' "$ARBEIT/statusseite.html"
pruefe_scheitert "Statusseite nennt keinen URL-Pfad" grep -q "ziel/takt" "$ARBEIT/statusseite.html"
pruefe "Statusseite zeigt das Ergebnis OK" grep -q "OK (HTTP 200)" "$ARBEIT/statusseite.html"

echo
echo "--- Healthcheck (#28) ---"
# Der Healthcheck ruft die Status-UI per su-exec als nobody ab. Auch mit
# cap_drop ALL, SETUID/SETGID und no-new-privileges wie im Betrieb muss
# Docker den Container als healthy melden.
gesund() {  # gesund <sekunden>: wartet, bis Docker "healthy" meldet
    local id stand="" i
    id=$("${COMPOSE[@]}" ps -q webcron)
    for ((i = 0; i < $1; i++)); do
        stand=$(docker inspect -f '{{.State.Health.Status}}' "$id") || return 1
        [[ $stand == healthy ]] && return 0
        sleep 1
    done
    echo "Stand nach $1 s: $stand"
    docker inspect -f '{{json .State.Health.Log}}' "$id"
    return 1
}
pruefe "Docker meldet den Container als healthy" gesund 60

echo
if [[ $fehler -gt 0 ]]; then
    echo "ERGEBNIS: $fehler Pruefung(en) fehlgeschlagen"
    exit 1
fi
echo "ERGEBNIS: alle Pruefungen bestanden"

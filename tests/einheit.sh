#!/bin/sh
# Einheitstest ohne Docker: prueft webcron --pruefen (Host-Teil der URL) und
# webcron-abruf gegen eine curl-Attrappe -- Wiederholungen, Weiterleitungen
# und was davon im Log landet. Braucht nur sh, sed, mktemp und date; laeuft
# auf dem CI-Laeufer wie auf einem Entwicklerrechner.
#
#   sh tests/einheit.sh
set -u
cd "$(dirname "$0")/.." || exit 1
REPO=$(pwd)

# Als root saehe webcron-abruf /proc/1/fd/1 als beschreibbar an und schriebe
# sein Log dorthin statt in die Ausgabe, die dieser Test liest.
if [ -w /proc/1/fd/1 ]; then
    echo "tests/einheit.sh: nicht als root bzw. nicht als Besitzer von PID 1 ausfuehren" >&2
    exit 2
fi

ARBEIT=$(mktemp -d "${TMPDIR:-/tmp}/webcron-einheit.XXXXXX") || exit 1
trap 'rm -rf "$ARBEIT"' EXIT
mkdir "$ARBEIT/bin"

# curl-Attrappe: liest die Konfiguration wie curl von stdin, schreibt die
# angefragte URL nach $ATTRAPPE_AUFRUFE und antwortet je nach $ATTRAPPE_MODUS.
# Fehlermeldungen im Wortlaut von curl -- sie nennen den Host ohne ://.
cat > "$ARBEIT/bin/curl" <<'ATTRAPPE'
#!/bin/sh
url=$(sed -n 's/^url = "\(.*\)"$/\1/p')
[ -n "$url" ] || { echo "Attrappe: keine url in der Konfiguration" >&2; exit 99; }
printf '%s\n' "$url" >> "$ATTRAPPE_AUFRUFE"
hp="${url#*://}"; hp="${hp%%[/?#]*}"; hp="${hp##*@}"
case "$hp" in *:*) host="${hp%:*}"; port="${hp##*:}" ;; *) host="$hp"; port=80 ;; esac
anzahl=$(wc -l < "$ATTRAPPE_AUFRUFE" | tr -d ' ')
# Notbremse: Ohne Sprunggrenze liefe webcron-abruf sonst endlos weiter.
[ "$anzahl" -le 50 ] || { echo "Attrappe: zu viele Aufrufe" >&2; exit 99; }
case "$ATTRAPPE_MODUS" in
    ok)          printf '200 ' ;;
    503)         printf '503 ' ;;
    aufloesung)  echo "curl: (6) Could not resolve host: $host" >&2; exit 6 ;;
    verbindung)  echo "curl: (7) Failed to connect to $host port $port after 0 ms: Couldn't connect to server" >&2; exit 7 ;;
    zeit)        echo "curl: (28) Operation timed out after 1000 milliseconds with 0 bytes received" >&2; exit 28 ;;
    weiter)      printf '302 %s' "$ATTRAPPE_ZIEL" ;;
    weiter-einmal)
        if [ "$anzahl" -eq 1 ]; then printf '302 %s' "$ATTRAPPE_ZIEL"; else printf '200 '; fi ;;
    *) echo "Attrappe: unbekannter Modus" >&2; exit 99 ;;
esac
ATTRAPPE
chmod 755 "$ARBEIT/bin/curl"

TEST_PATH="$ARBEIT/bin:$PATH"
if [ "$(PATH="$TEST_PATH" command -v curl)" != "$ARBEIT/bin/curl" ]; then
    echo "tests/einheit.sh: die curl-Attrappe steht nicht vorn im PATH" >&2
    exit 2
fi

fehler=0
ok()   { echo "  OK    $1"; }
fehl() { echo "  FEHL  $1"; sed 's/^/          /' "$ARBEIT/aus" | head -20; fehler=$((fehler + 1)); }

# abruf <modus> <ziel> <url> [Kopfzeile ...]: ein Lauf von webcron-abruf.
# Danach: $rc, $ARBEIT/aus (Log), $ARBEIT/aufrufe (je Anfrage eine URL).
abruf() {
    a_modus="$1"; a_ziel="$2"; shift 2
    rm -rf "$ARBEIT/l"
    mkdir -p "$ARBEIT/l/jobs"
    printf '%s\n' "$@" > "$ARBEIT/l/jobs/1"
    : > "$ARBEIT/aufrufe"
    rc=0
    PATH="$TEST_PATH" ATTRAPPE_MODUS="$a_modus" ATTRAPPE_ZIEL="$a_ziel" \
        ATTRAPPE_AUFRUFE="$ARBEIT/aufrufe" WEBCRON_LAUFDIR="$ARBEIT/l" \
        WEBCRON_VERSUCHE=1 \
        sh "$REPO/bin/webcron-abruf" --job 1 > "$ARBEIT/aus" 2>&1 || rc=$?
    aufrufe=$(wc -l < "$ARBEIT/aufrufe" | tr -d ' ')
}
anfragen() {  # anfragen <beschreibung> <erwartete Zahl>
    if [ "$aufrufe" -eq "$2" ]; then ok "$1 ($2 Anfrage(n))"; else fehl "$1: $aufrufe statt $2 Anfrage(n)"; fi
}
log_ohne() {  # log_ohne <beschreibung> <wert>
    if grep -q "$2" "$ARBEIT/aus"; then fehl "$1"; else ok "$1"; fi
}
log_mit() {  # log_mit <beschreibung> <muster>
    if grep -q "$2" "$ARBEIT/aus"; then ok "$1"; else fehl "$1"; fi
}
ergebnis() {  # ergebnis <beschreibung> OK|FEHLER
    if [ "$2" = OK ]; then soll=0; else soll=1; fi
    if [ "$rc" -eq "$soll" ] && grep -q "  $2 " "$ARBEIT/aus"; then ok "$1"; else fehl "$1 (rc=$rc)"; fi
}

echo "--- webcron-abruf: Zugangsdaten im Log ---"
# Unkodiertes / im Passwort bei gueltigem Host[:Port]: curl fragt den Namen
# als Host an und nennte ihn (und die Passwortziffern als Port) im Log.
abruf aufloesung "" 'http://geheimA:123/geheimA@ziel/x'
ergebnis "@ hinter dem Host-Teil, Name nicht aufloesbar: FEHLER" FEHLER
log_ohne "@ hinter dem Host-Teil: Log nennt den Namen nicht (curl-Exit 6)" geheimA
log_mit "@ hinter dem Host-Teil: Log sagt, dass die Meldung unterdrueckt ist" 'curl-Fehlermeldung unterdrueckt (curl-Exit 6)'
abruf verbindung "" 'http://geheimA:4711/geheimA@ziel/x'
log_ohne "@ hinter dem Host-Teil: Log nennt weder Name noch Passwortziffern (curl-Exit 7)" 'geheimA\|4711'
# Ohne curl-Fehlermeldung: Die FEHLER-Zeile selbst maskiert auch den Host.
abruf 503 "" 'http://geheimA:123/geheimA@ziel/x'
log_ohne "@ hinter dem Host-Teil: FEHLER-Zeile maskiert den Host" geheimA
log_mit "@ hinter dem Host-Teil: FEHLER-Zeile zeigt http://***/***" 'http://\*\*\*/\*\*\*'
# Gegenprobe: Bei einer sauberen URL bleibt curls Meldung (maskiert) stehen.
abruf aufloesung "" 'http://nutzer:geheimB@ziel/x?t=geheimB'
log_mit "saubere URL: curls Meldung bleibt stehen" 'Could not resolve host: ziel'
log_ohne "saubere URL: Log nennt weder Passwort noch Query-String" geheimB

echo
echo "--- webcron-abruf: Wiederholung ---"
abruf aufloesung "" 'http://ziel/x'
anfragen "Name nicht aufloesbar (Exit 6): einmal wiederholt" 2
abruf verbindung "" 'http://ziel/x'
anfragen "keine Verbindung (Exit 7): einmal wiederholt" 2
abruf zeit "" 'http://ziel/x'
anfragen "Timeout (Exit 28): nicht wiederholt" 1
abruf 503 "" 'http://ziel/x'
anfragen "HTTP 503: nicht wiederholt" 1
ergebnis "HTTP 503: FEHLER" FEHLER

echo
echo "--- webcron-abruf: Weiterleitungen ---"
abruf weiter-einmal 'https://h.example/b' 'https://h.example/a'
anfragen "https -> https, derselbe Host: befolgt" 2
ergebnis "https -> https, derselbe Host: OK" OK
abruf weiter 'http://h.example/b' 'https://h.example/a'
anfragen "https -> http: nicht befolgt" 1
ergebnis "https -> http: FEHLER" FEHLER
log_mit "https -> http: Meldung nennt die nicht befolgte Weiterleitung" 'nicht befolgt'
abruf weiter 'http://h.example:8443/b' 'https://h.example:8443/a'
anfragen "https -> http, gleicher Port: nicht befolgt" 1
abruf weiter-einmal 'https://h.example/b' 'http://h.example/a'
anfragen "http -> https, derselbe Host, Port 443: befolgt" 2
abruf weiter 'https://anders.example/b' 'https://h.example/a'
anfragen "fremder Host: nicht befolgt" 1
abruf weiter 'https://h.example:8443/b' 'https://h.example/a'
anfragen "anderer Port: nicht befolgt" 1
abruf weiter 'https://h.example/b' 'https://h.example/a' 'X-K:v'
anfragen "Job mit Kopfzeilen: keiner Weiterleitung gefolgt" 1
ergebnis "Job mit Kopfzeilen, 3xx: FEHLER" FEHLER
abruf weiter 'https://h.example/a' 'https://h.example/a'
anfragen "Schleife: hoechstens 10 Weiterleitungen" 11
abruf weiter-einmal 'https://h.example/b' 'https://nutzer:pw@h.example/a'
if [ "$(sed -n 2p "$ARBEIT/aufrufe")" = 'https://nutzer:pw@h.example/b' ]; then
    ok "derselbe Host: Zugangsdaten gelten weiter"
else
    fehl "derselbe Host: Zugangsdaten gelten weiter"
fi

echo
echo "--- webcron --pruefen: Host-Teil der URL ---"
JOBS_DATEI="$ARBEIT/jobs.cron"
pruefen() {  # pruefen ok|fehl <URL>
    printf '* * * * * %s\n' "$2" > "$JOBS_DATEI"
    chmod 600 "$JOBS_DATEI"
    if WEBCRON_JOBS="$JOBS_DATEI" sh "$REPO/bin/webcron" --pruefen > "$ARBEIT/aus" 2>&1; then ist=ok; else ist=fehl; fi
    if [ "$ist" != "$1" ]; then
        fehl "'$2' sollte $1 sein, ist aber $ist"
    elif [ "$1" = fehl ] && grep -q geheim "$ARBEIT/aus"; then
        fehl "'$2' abgelehnt, aber die Meldung nennt einen Wert"
    else
        ok "$1: $2"
    fi
}
pruefen ok   'http://ziel/x'
pruefen ok   'https://nutzer:pw@ziel:8443/x'
pruefen ok   'https://ziel/@name'
pruefen ok   'https://ziel/?mail=a@b.example'
pruefen ok   'https://ziel/x#a@b'
# @ im Pfad bleibt erlaubt; webcron-abruf unterdrueckt curls Meldung (oben).
pruefen ok   'http://geheim9:123/geheim9@ziel/x'
pruefen fehl 'https://geheim1:Abc#geheim1@ziel/x'
pruefen fehl 'https://geheim2:2024#geheim2@ziel/'
pruefen fehl 'https://geheim3#rest@ziel/'
pruefen fehl 'https://geheim4@geheim4?x@ziel/'
pruefen fehl 'https://geheim5@geheim5?x/y@ziel/'
pruefen fehl 'http://geheim6:123#geheim6@ziel/x'
pruefen fehl 'https://ziel?mail=geheim7@b.example'

echo
if [ "$fehler" -gt 0 ]; then
    echo "ERGEBNIS: $fehler Pruefung(en) fehlgeschlagen"
    exit 1
fi
echo "ERGEBNIS: alle Pruefungen bestanden"

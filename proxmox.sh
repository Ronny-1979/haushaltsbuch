#!/usr/bin/env bash
# Haushaltsbuch als LXC auf Proxmox VE. Auf dem Proxmox-Host als root ausführen.
#   Neu:     bash proxmox.sh
#   Update:  bash proxmox.sh update <CT-ID>
set -Eeuo pipefail
RAW=${HB_RAW:-https://raw.githubusercontent.com/Ronny-1979/haushaltsbuch/main}

LOG=${HB_LOG:-/var/log/haushaltsbuch-proxmox.log}
GAUGE=""; ERRMSG=""
die() { ERRMSG=$*; [ -n "$GAUGE" ] || printf '\033[1;31mFehler: %s\033[0m\n' "$*" >&2; exit 1; }
wt() { whiptail --backtitle "Haushaltsbuch" "$@" 3>&1 1>&2 2>&3; }
cancel() { echo "Abgebrochen, es wurde nichts angelegt."; exit 0; }
note() { wt --msgbox "$1" 10 70 || true; }
storages() { pvesm status -content "$1" | awk 'NR>1 && $3=="active"{print $1}'; }

# input VARIABLE "Frage" "Vorschlag" [Prüfmuster]
input() {
  local v
  while :; do
    v=$(wt --inputbox "$2" 10 70 "$3") || cancel
    [[ $v =~ ${4:-.} ]] && break
    note "Ungültige Eingabe: $v"
  done
  printf -v "$1" '%s' "$v"
}

[ "$(id -u)" = 0 ] || die "Bitte als root ausführen."
command -v pct >/dev/null || die "Das Script muss auf dem Proxmox-Host laufen."

TMP=$(mktemp -d); ID=""; CREATED=""; DONE=""

gauge_start() { # Titel
  mkfifo "$TMP/gauge"
  whiptail --backtitle "Haushaltsbuch" --title "$1" --gauge "Bitte warten ..." 8 72 0 < "$TMP/gauge" &
  GAUGE=$!
  exec 9> "$TMP/gauge"
}
progress() { printf 'XXX\n%s\n%s\nXXX\n' "$1" "$2" >&9; }
gauge_stop() {
  [ -n "$GAUGE" ] || return 0
  exec 9>&-; wait "$GAUGE" 2>/dev/null || true; GAUGE=""; rm -f "$TMP/gauge"
}
clean_log() { sed 's/\x1b\[[0-9;]*[a-zA-Z]//g' | tr '\r' '\n'; }

# Führt install.sh im Container aus und zeigt den Fortschritt an
install_with_progress() { # Befehl ...
  local start pid new step p=35 text="Installation startet" n m
  start=$(wc -c < "$LOG")
  "$@" >> "$LOG" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    new=$(tail -c +"$((start + 1))" "$LOG" | clean_log)
    step=$(grep -a '^==> ' <<<"$new" | tail -n1 || true)
    case $step in
      *"System prüfen"*)          p=35; text="System wird geprüft" ;;
      *"Pakete installieren"*)
        n=$(grep -acE '^(Get:|Unpacking |Setting up )' <<<"$new" || true)
        p=$((38 + n * 40 / 300)); [ "$p" -le 78 ] || p=78
        m=$(grep -aE '^(Unpacking|Setting up) ' <<<"$new" | tail -n1 | awk '{print ($1=="Setting"?$3:$2)}' || true)
        text="Programme werden installiert ${m:+($m)}" ;;
      *"Backup vor"*)             p=79; text="Backup wird erstellt" ;;
      *"Dateien anlegen"*)        p=80; text="Haushaltsbuch wird eingerichtet" ;;
      *"Admin-Zugang"*)           p=84; text="Admin-Zugang wird angelegt" ;;
      *"Webserver"*)              p=87; text="Webserver und Dienste werden gestartet" ;;
      *"Bon-Erkennung"*)
        p=90; text="Bon-Erkennung wird eingerichtet"
        if [ "${OCR:-}" = ollama ]; then
          m=$(tail -c 600 "$LOG" | clean_log | grep -aoE '[0-9]+%' | tail -n1 || true)
          text="KI wird heruntergeladen, das dauert ${m:+($m)}"
        fi ;;
      *"Funktion prüfen"*)        p=98; text="Funktion wird geprüft" ;;
    esac
    progress "$p" "$text"
    sleep 1
  done
  wait "$pid"
}

cleanup() {
  local rc=$?
  gauge_stop
  if [ "$rc" -ne 0 ] && [ -s "$LOG" ]; then
    { echo "${ERRMSG:-Die Installation wurde abgebrochen.}"; echo "Vollständiges Protokoll: $LOG"; echo; tail -n 40 "$LOG" | clean_log; } > "$TMP/fehler"
    wt --title "Fehler" --scrolltext --textbox "$TMP/fehler" 20 76 || cat "$TMP/fehler"
  fi
  if [ -n "$CREATED" ] && [ -z "$DONE" ]; then
    if wt --title "Installation nicht fertig" --defaultno --yesno "Den angelegten Container $ID wieder löschen?" 9 60; then
      pct stop "$ID" >> "$LOG" 2>&1 || true
      pct destroy "$ID" >> "$LOG" 2>&1 && echo "Container $ID gelöscht."
    else
      echo "Container $ID bleibt."
    fi
  fi
  [ "$rc" -eq 0 ] || [ -z "$CREATED" ] || echo "Protokoll: $LOG"
  rm -rf "$TMP"
}
trap cleanup EXIT
( umask 077; : > "$LOG" )
# Immer den neuesten Stand holen: GitHub liefert ".../main/..." einige Minuten lang aus dem Zwischenspeicher
if [ -z "${HB_RAW:-}" ]; then
  SHA=$(curl -fsSL -m 15 -H 'Accept: application/vnd.github.sha' https://api.github.com/repos/Ronny-1979/haushaltsbuch/commits/main 2>> "$LOG" || true)
  [[ $SHA =~ ^[0-9a-f]{40}$ ]] && RAW=${RAW%/main}/$SHA
  echo "Quelle: $RAW" >> "$LOG"
fi
curl -fsSL "$RAW/install.sh" -o "$TMP/install.sh" 2>> "$LOG" || die "install.sh konnte nicht geladen werden."

if [ "${1:-}" = update ]; then
  ID=${2:?CT-ID angeben}; pct status "$ID" | grep -q running || die "Container $ID läuft nicht."
  pct exec "$ID" -- test -f /etc/haushaltsbuch/install.env || die "In Container $ID ist kein Haushaltsbuch."
  gauge_start "Haushaltsbuch wird aktualisiert"
  progress 32 "Dateien werden übertragen"
  pct push "$ID" "$TMP/install.sh" /root/install.sh >> "$LOG" 2>&1
  install_with_progress pct exec "$ID" -- env HB_AUTO=1 bash /root/install.sh || die "Das Update ist fehlgeschlagen."
  progress 100 "Fertig"; sleep 1; gauge_stop
  wt --title "Fertig" --msgbox "Haushaltsbuch in Container $ID wurde aktualisiert.\nVorher wurde ein Backup erstellt." 9 64 || true
  echo "Haushaltsbuch in Container $ID aktualisiert."
  exit 0
fi
[ -z "${1:-}" ] || die "Unbekannte Option $1"
command -v whiptail >/dev/null || die "whiptail fehlt: apt install whiptail"

MODE=$(wt --title "Haushaltsbuch installieren" --menu "Wie soll installiert werden?" 12 70 2 \
  standard "Wenige Fragen, sinnvolle Vorgaben" \
  erweitert "Alles selbst einstellen") || cancel

VAR=$(wt --title "Bon-Erkennung" --menu "KI-Modelle brauchen eine schnelle CPU. Sie lassen sich\nspäter auch in der Weboberfläche nachladen." 14 74 3 \
  1 "Minimal (Tesseract)   4 GB Platte, 1 GB RAM" \
  2 "KI klein (2b)         8 GB Platte, 6 GB RAM" \
  3 "KI groß (4b)         10 GB Platte, 8 GB RAM") || cancel
case $VAR in
  1) OCR=tesseract; MODEL="";           DISK=4;  RAM=1024; CORES=2 ;;
  2) OCR=ollama;    MODEL=qwen3-vl:2b;  DISK=8;  RAM=6144; CORES=4 ;;
  3) OCR=ollama;    MODEL=qwen3-vl:4b;  DISK=10; RAM=8192; CORES=4 ;;
esac

ID=$(pvesh get /cluster/nextid); NAME=haushaltsbuch; BRIDGE=vmbr0; IP=dhcp; GW=""; PORT=8080

# Speicher für die Festplatte
ITEMS=()
while read -r s free; do ITEMS+=("$s" "$free GB frei"); done < <(pvesm status -content rootdir | awk 'NR>1 && $3=="active"{printf "%s %.0f\n", $1, $6/1048576}')
[ ${#ITEMS[@]} -gt 0 ] || die "Kein Speicher für Container gefunden."
ROOTFS=${ITEMS[0]}
if [ ${#ITEMS[@]} -gt 2 ]; then
  ROOTFS=$(wt --title "Speicher" --menu "Wo soll die Festplatte angelegt werden?" 16 70 6 "${ITEMS[@]}") || cancel
fi

if [ "$MODE" = erweitert ]; then
  input ID "Container-ID" "$ID" '^[1-9][0-9]{2,8}$'
  input NAME "Name des Containers" "$NAME" '^[a-zA-Z0-9][a-zA-Z0-9-]{0,62}$'
  input DISK "Festplatte in GB" "$DISK" '^[1-9][0-9]*$'
  input RAM "Arbeitsspeicher in MB" "$RAM" '^[1-9][0-9]{2,}$'
  input CORES "CPU-Kerne" "$CORES" '^[1-9][0-9]*$'
  ITEMS=()
  for b in /sys/class/net/vmbr*; do [ -e "$b" ] && ITEMS+=("${b##*/}" "Netzwerk-Bridge"); done
  if [ ${#ITEMS[@]} -gt 2 ]; then BRIDGE=$(wt --title "Netzwerk" --menu "Bridge auswählen" 15 60 6 "${ITEMS[@]}") || cancel; fi
  input IP "IP-Adresse: dhcp oder fest, z. B. 192.168.1.50/24" "$IP" '^(dhcp|([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2})$'
  if [ "$IP" != dhcp ]; then input GW "Gateway (Router)" "${IP%.*}.1" '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; fi
  input PORT "Port der Weboberfläche" "$PORT" '^[1-9][0-9]{0,4}$'
fi
! pct status "$ID" >/dev/null 2>&1 && ! qm status "$ID" >/dev/null 2>&1 || die "ID $ID ist schon belegt."
NET="name=eth0,bridge=$BRIDGE,ip=$IP${GW:+,gw=$GW}"

input ADMIN "Name des Admins (Anmeldung in der App)" admin
while :; do
  PASS=$(wt --passwordbox "Admin-Passwort (mindestens 8 Zeichen)" 10 60) || cancel
  PASS2=$(wt --passwordbox "Passwort wiederholen" 10 60) || cancel
  [ "$PASS" = "$PASS2" ] && [ ${#PASS} -ge 8 ] && break
  note "Zu kurz oder nicht gleich, bitte nochmal."
done

wt --title "Jetzt anlegen?" --yesno "Container:  $ID ($NAME)
Festplatte: $DISK GB auf $ROOTFS
RAM / CPU:  $RAM MB / $CORES Kerne
Netzwerk:   $BRIDGE, $IP, Port $PORT
Erkennung:  ${MODEL:-Tesseract}
Admin:      $ADMIN" 15 64 || cancel

gauge_start "Installation läuft"
progress 2 "Debian-Vorlage wird gesucht"
TSTORE=$(storages vztmpl | head -n1); [ -n "$TSTORE" ] || die "Kein Speicher für Vorlagen gefunden."
pveam update >> "$LOG" 2>&1 || echo "Vorlagenliste konnte nicht aktualisiert werden." >> "$LOG"
ARCH=$(dpkg --print-architecture)   # nur Vorlagen passend zum Prozessor (amd64/arm64)
AVAIL=$(pveam available --section system 2>> "$LOG" | awk '{print $2}')
TPL=""; for v in 13 12; do TPL=$(grep "^debian-$v-standard_.*_$ARCH\.tar" <<<"$AVAIL" | sort -V | tail -n1) && break; done
[ -n "$TPL" ] || die "Keine Debian-Vorlage für $ARCH gefunden."
if ! pveam list "$TSTORE" 2>> "$LOG" | grep -qF -- "$TPL"; then
  progress 5 "Debian-Vorlage wird heruntergeladen"
  pveam download "$TSTORE" "$TPL" >> "$LOG" 2>&1
fi

progress 15 "Container $ID wird angelegt (${DISK} GB)"
pct create "$ID" "$TSTORE:vztmpl/$TPL" --hostname "$NAME" --cores "$CORES" --memory "$RAM" --swap 512 \
  --rootfs "$ROOTFS:$DISK" --net0 "$NET" --unprivileged 1 --features nesting=1 --onboot 1 --ostype debian --timezone host >> "$LOG" 2>&1
CREATED=1
progress 22 "Container wird gestartet"
pct start "$ID" >> "$LOG" 2>&1

progress 28 "Warten auf das Netzwerk"
ok=""; for _ in $(seq 60); do pct exec "$ID" -- getent hosts deb.debian.org >/dev/null 2>&1 && { ok=1; break; }; sleep 2; done
[ -n "$ok" ] || die "Container $ID hat kein Netzwerk. Bridge und IP prüfen."
TZNAME=$(cat /etc/timezone 2>/dev/null || echo Europe/Berlin)
pct exec "$ID" -- sh -c "echo '$TZNAME' > /etc/timezone" >> "$LOG" 2>&1

progress 32 "Dateien werden übertragen"
( umask 077; printf 'export HB_AUTO=1 HB_PORT=%q HB_OCR=%q HB_MODEL=%q HB_ADMIN=%q HB_PASS=%q\n' "$PORT" "$OCR" "$MODEL" "$ADMIN" "$PASS" > "$TMP/env" )
pct push "$ID" "$TMP/install.sh" /root/install.sh >> "$LOG" 2>&1
pct push "$ID" "$TMP/env" /root/.hb-env --perms 600 >> "$LOG" 2>&1
install_with_progress pct exec "$ID" -- bash -c '. /root/.hb-env; rm -f /root/.hb-env; exec bash /root/install.sh' \
  || die "Die Installation im Container ist fehlgeschlagen."
DONE=1
CTIP=$(pct exec "$ID" -- hostname -I 2>> "$LOG" | awk '{print $1}')

ERKENNUNG=Tesseract
if [ "$OCR" = ollama ]; then
  if grep -aq "Ollama oder Modell konnte nicht\|GB frei sein\|es wird nur Tesseract" "$LOG"; then
    ERKENNUNG="Tesseract (KI ging nicht, in der App nachholbar)"
  else ERKENNUNG="Tesseract und $MODEL"; fi
fi
progress 100 "Fertig"; sleep 1; gauge_stop

HINWEIS=$(grep -a "läuft nicht (prüfen" "$LOG" | clean_log | grep -a "Dienst" || true)
cat > "$TMP/info" <<INFO
Adresse:    http://$CTIP:$PORT
Anmeldung:  $ADMIN (dein gewähltes Passwort)

Container:  $ID ($NAME)
Festplatte: $DISK GB auf $ROOTFS
RAM / CPU:  $RAM MB / $CORES Kerne
Netzwerk:   $BRIDGE, $IP
Erkennung:  $ERKENNUNG

Wichtig (Befehle auf dem Proxmox-Host):
  Backup:    pct exec $ID -- haushaltsbuch backup
  Passwort:  pct exec $ID -- haushaltsbuch password $ADMIN
  Update:    siehe README auf GitHub
Ein Backup läuft zusätzlich jede Nacht im Container.
$([ "$IP" = dhcp ] && echo "Tipp: Die IP im Router fest vergeben, sonst kann sie sich ändern.")
$HINWEIS
INFO
wt --title "Installation fertig" --msgbox "$(cat "$TMP/info")" 22 76 || true
clear 2>/dev/null || true
cat "$TMP/info"

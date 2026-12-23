#!/usr/bin/env bash
# Haushaltsbuch als LXC auf Proxmox VE. Auf dem Proxmox-Host als root ausführen.
#   Neu:     bash proxmox.sh
#   Update:  bash proxmox.sh update <CT-ID>
set -Eeuo pipefail
RAW=${HB_RAW:-https://raw.githubusercontent.com/Ronny-1979/haushaltsbuch/main}

say() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
die() { printf '\033[1;31mFehler: %s\033[0m\n' "$*" >&2; exit 1; }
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
cleanup() {
  rm -rf "$TMP"
  if [ -n "$CREATED" ] && [ -z "$DONE" ]; then
    if wt --title "Installation nicht fertig" --yesno "Den angelegten Container $ID wieder löschen?" 9 60; then
      pct stop "$ID" >/dev/null 2>&1 || true
      pct destroy "$ID" && echo "Container $ID gelöscht."
    else
      echo "Container $ID bleibt. Protokoll: pct exec $ID -- cat /var/log/haushaltsbuch/install.log"
    fi
  fi
}
trap cleanup EXIT
curl -fsSL "$RAW/install.sh" -o "$TMP/install.sh" || die "install.sh konnte nicht geladen werden."

if [ "${1:-}" = update ]; then
  ID=${2:?CT-ID angeben}; pct status "$ID" | grep -q running || die "Container $ID läuft nicht."
  pct exec "$ID" -- test -f /etc/haushaltsbuch/install.env || die "In Container $ID ist kein Haushaltsbuch."
  pct push "$ID" "$TMP/install.sh" /root/install.sh
  pct exec "$ID" -- env HB_AUTO=1 bash /root/install.sh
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

say "Debian-Vorlage holen"
TSTORE=$(storages vztmpl | head -n1); [ -n "$TSTORE" ] || die "Kein Speicher für Vorlagen gefunden."
pveam update >/dev/null || echo "Vorlagenliste konnte nicht aktualisiert werden."
ARCH=$(dpkg --print-architecture)   # nur Vorlagen passend zum Prozessor (amd64/arm64)
AVAIL=$(pveam available --section system | awk '{print $2}')
TPL=""; for v in 13 12; do TPL=$(grep "^debian-$v-standard_.*_$ARCH\.tar" <<<"$AVAIL" | sort -V | tail -n1) && break; done
[ -n "$TPL" ] || die "Keine Debian-Vorlage für $ARCH gefunden."
pveam list "$TSTORE" | grep -qF -- "$TPL" || pveam download "$TSTORE" "$TPL"

say "Container $ID anlegen (${DISK} GB auf $ROOTFS)"
pct create "$ID" "$TSTORE:vztmpl/$TPL" --hostname "$NAME" --cores "$CORES" --memory "$RAM" --swap 512 \
  --rootfs "$ROOTFS:$DISK" --net0 "$NET" --unprivileged 1 --features nesting=1 --onboot 1 --ostype debian --timezone host
CREATED=1
pct start "$ID"

say "Auf das Netzwerk warten"
ok=""; for _ in $(seq 60); do pct exec "$ID" -- getent hosts deb.debian.org >/dev/null 2>&1 && { ok=1; break; }; sleep 2; done
[ -n "$ok" ] || die "Container $ID hat kein Netzwerk. Bridge und IP prüfen."
TZNAME=$(cat /etc/timezone 2>/dev/null || echo Europe/Berlin)
pct exec "$ID" -- sh -c "echo '$TZNAME' > /etc/timezone"

say "Haushaltsbuch installieren"
( umask 077; printf 'export HB_AUTO=1 HB_PORT=%q HB_OCR=%q HB_MODEL=%q HB_ADMIN=%q HB_PASS=%q\n' "$PORT" "$OCR" "$MODEL" "$ADMIN" "$PASS" > "$TMP/env" )
pct push "$ID" "$TMP/install.sh" /root/install.sh
pct push "$ID" "$TMP/env" /root/.hb-env --perms 600
pct exec "$ID" -- bash -c '. /root/.hb-env; rm -f /root/.hb-env; exec bash /root/install.sh' \
  || die "Installation fehlgeschlagen."
DONE=1

CTIP=$(pct exec "$ID" -- hostname -I | awk '{print $1}')
say "Fertig!  http://$CTIP:$PORT  (CT $ID, Anmeldung: $ADMIN)"

#!/usr/bin/env bash
# Haushaltsbuch als LXC auf Proxmox VE. Auf dem Proxmox-Host als root ausführen.
#   Neu:     bash proxmox.sh
#   Update:  bash proxmox.sh update <CT-ID>
set -Eeuo pipefail
RAW=${HB_RAW:-https://raw.githubusercontent.com/Ronny-1979/haushaltsbuch/main}

say() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
die() { printf '\033[1;31mFehler: %s\033[0m\n' "$*" >&2; exit 1; }
ask() { local a=""; read -rp "$1${2:+ [$2]}: " a </dev/tty || true; printf '%s' "${a:-${2:-}}"; }
storages() { pvesm status -content "$1" | awk 'NR>1 && $3=="active"{print $1}'; }
pick() { # Inhaltstyp, Frage
  local list first s; list=$(storages "$1"); [ -n "$list" ] || die "Kein Speicher für '$1' gefunden."
  first=$(head -n1 <<<"$list"); grep -qx local-lvm <<<"$list" && [ "$1" = rootdir ] && first=local-lvm
  s=$(ask "$2 ($(tr '\n' ' ' <<<"$list" | sed 's/ $//'))" "$first")
  grep -qx -- "$s" <<<"$list" || die "Speicher '$s' gibt es nicht."
  printf '%s' "$s"
}
num() { [[ $1 =~ ^[0-9]+$ ]] || die "Keine Zahl: $1"; }

[ "$(id -u)" = 0 ] || die "Bitte als root ausführen."
command -v pct >/dev/null || die "Das Script muss auf dem Proxmox-Host laufen."
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
curl -fsSL "$RAW/install.sh" -o "$TMP/install.sh" || die "install.sh konnte nicht geladen werden."

if [ "${1:-}" = update ]; then
  ID=${2:?CT-ID angeben}; pct status "$ID" | grep -q running || die "Container $ID läuft nicht."
  pct exec "$ID" -- test -f /etc/haushaltsbuch/install.env || die "In Container $ID ist kein Haushaltsbuch."
  pct push "$ID" "$TMP/install.sh" /root/install.sh
  pct exec "$ID" -- env HB_AUTO=1 bash /root/install.sh
  exit 0
fi
[ -z "${1:-}" ] || die "Unbekannte Option $1"

say "Container einstellen (Enter = Vorschlag)"
ID=$(ask "CT-ID" "$(pvesh get /cluster/nextid)"); num "$ID"
! pct status "$ID" >/dev/null 2>&1 && ! qm status "$ID" >/dev/null 2>&1 || die "ID $ID ist schon belegt."
NAME=$(ask "Name" haushaltsbuch)
echo "  1) Minimal: Bon-Erkennung mit Tesseract   (4 GB Platte, 1 GB RAM, 1 Kern)"
echo "  2) KI klein: zusätzlich qwen3-vl:2b        (8 GB Platte, 6 GB RAM, 4 Kerne)"
echo "  3) KI groß: zusätzlich qwen3-vl:4b         (10 GB Platte, 8 GB RAM, 4 Kerne)"
MODEL=""
case "$(ask "Variante" 1)" in
  1) OCR=tesseract; DISK_DEF=4;  RAM_DEF=1024; CORE_DEF=1 ;;
  2) OCR=ollama; MODEL=qwen3-vl:2b; DISK_DEF=8;  RAM_DEF=6144; CORE_DEF=4 ;;
  3) OCR=ollama; MODEL=qwen3-vl:4b; DISK_DEF=10; RAM_DEF=8192; CORE_DEF=4 ;;
  *) die "Bitte 1, 2 oder 3." ;;
esac
ROOTFS=$(pick rootdir "Speicher für die Festplatte")
DISK=$(ask "Festplatte in GB" $DISK_DEF); num "$DISK"
RAM=$(ask "RAM in MB" $RAM_DEF); num "$RAM"
CORES=$(ask "CPU-Kerne" $CORE_DEF); num "$CORES"
BRIDGE=$(ask "Netzwerk-Bridge" vmbr0)
IP=$(ask "IP-Adresse (dhcp oder z. B. 192.168.1.50/24)" dhcp)
NET="name=eth0,bridge=$BRIDGE,ip=$IP"
if [ "$IP" != dhcp ]; then
  [[ $IP == */* ]] || die "Feste IP bitte mit /24 angeben."
  NET="$NET,gw=$(ask "Gateway (Router)" "${IP%.*}.1")"
fi
PORT=$(ask "Port der Weboberfläche" 8080); num "$PORT"
ADMIN=$(ask "Name des Admins" admin)
while :; do
  read -rsp "Admin-Passwort (mind. 8 Zeichen): " PASS </dev/tty; echo
  read -rsp "Passwort wiederholen: " PASS2 </dev/tty; echo
  [ "$PASS" = "$PASS2" ] && [ ${#PASS} -ge 8 ] && break
  echo "Zu kurz oder nicht gleich, bitte nochmal."
done

say "Debian-Vorlage holen"
TSTORE=$(storages vztmpl | head -n1); [ -n "$TSTORE" ] || die "Kein Speicher für Vorlagen gefunden."
pveam update >/dev/null || echo "Vorlagenliste konnte nicht aktualisiert werden."
AVAIL=$(pveam available --section system | awk '{print $2}')
TPL=""; for v in 13 12; do TPL=$(grep "^debian-$v-standard" <<<"$AVAIL" | sort -V | tail -n1) && break; done
[ -n "$TPL" ] || die "Keine Debian-Vorlage gefunden."
pveam list "$TSTORE" | grep -qF -- "$TPL" || pveam download "$TSTORE" "$TPL"

say "Container $ID anlegen (${DISK} GB auf $ROOTFS)"
pct create "$ID" "$TSTORE:vztmpl/$TPL" --hostname "$NAME" --cores "$CORES" --memory "$RAM" --swap 512 \
  --rootfs "$ROOTFS:$DISK" --net0 "$NET" --unprivileged 1 --features nesting=1 --onboot 1 --ostype debian --timezone host
trap 'rm -rf "$TMP"; echo "Abgebrochen. Container $ID entfernen: pct stop $ID; pct destroy $ID"' ERR
pct start "$ID"

say "Auf das Netzwerk warten"
ok=""; for _ in $(seq 60); do pct exec "$ID" -- getent hosts deb.debian.org >/dev/null 2>&1 && { ok=1; break; }; sleep 2; done
[ -n "$ok" ] || die "Container $ID hat kein Netzwerk. Bridge und IP prüfen (entfernen: pct stop $ID; pct destroy $ID)."
TZNAME=$(cat /etc/timezone 2>/dev/null || echo Europe/Berlin)
pct exec "$ID" -- sh -c "echo '$TZNAME' > /etc/timezone"

say "Haushaltsbuch installieren"
( umask 077; printf 'export HB_AUTO=1 HB_PORT=%q HB_OCR=%q HB_MODEL=%q HB_ADMIN=%q HB_PASS=%q\n' "$PORT" "$OCR" "$MODEL" "$ADMIN" "$PASS" > "$TMP/env" )
pct push "$ID" "$TMP/install.sh" /root/install.sh
pct push "$ID" "$TMP/env" /root/.hb-env --perms 600
pct exec "$ID" -- bash -c '. /root/.hb-env; rm -f /root/.hb-env; exec bash /root/install.sh' \
  || die "Installation fehlgeschlagen. Protokoll: pct exec $ID -- cat /var/log/haushaltsbuch/install.log"

CTIP=$(pct exec "$ID" -- hostname -I | awk '{print $1}')
say "Fertig!  http://$CTIP:$PORT  (CT $ID, Anmeldung: $ADMIN)"

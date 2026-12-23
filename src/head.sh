#!/usr/bin/env bash
# Haushaltsbuch – Installation / Update:  bash install.sh      Entfernen:  bash install.sh --uninstall
set -Eeuo pipefail
export LANG=C.UTF-8 LC_ALL=C.UTF-8; unset LANGUAGE   # keine locale-Warnungen
APP=/opt/haushaltsbuch; DATA=/var/lib/haushaltsbuch; ETC=/etc/haushaltsbuch; BACKUPS=/var/backups/haushaltsbuch; LOGDIR=/var/log/haushaltsbuch
LOG=$LOGDIR/install.log
say()  { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mHinweis: %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mFehler: %s\033[0m\n' "$*" >&2; exit 1; }
ask()  { local q=$1 def=${2:-} a=""; if [ -r /dev/tty ] && [ -z "${HB_AUTO:-}" ]; then read -rp "$q${def:+ [$def]}: " a </dev/tty || true; fi; printf '%s' "${a:-$def}"; }

[ "$(id -u)" = 0 ] || die "Bitte als root ausführen (sudo bash install.sh)."

uninstall() {
  [ "$(ask 'Haushaltsbuch wirklich entfernen? (j/N)' "${HB_YES:-N}")" = j ] || exit 0
  systemctl disable --now haushaltsbuch-worker.service haushaltsbuch-backup.timer haushaltsbuch-ki.path haushaltsbuch-pull.path 2>/dev/null || true
  rm -f /etc/systemd/system/haushaltsbuch-{worker.service,backup.service,backup.timer} /etc/nginx/sites-enabled/haushaltsbuch \
        /etc/nginx/sites-available/haushaltsbuch /etc/php/*/fpm/pool.d/haushaltsbuch.conf /etc/logrotate.d/haushaltsbuch /usr/local/bin/haushaltsbuch \
        /etc/systemd/system/haushaltsbuch-{ki,pull}.{path,service} /usr/local/sbin/haushaltsbuch-ki
  systemctl daemon-reload || true
  systemctl reload nginx 2>/dev/null || true
  for s in /etc/php/*/fpm; do v=${s#/etc/php/}; systemctl restart "php${v%/fpm}-fpm" 2>/dev/null || true; done
  rm -rf "$APP"
  if [ "$(ask 'Auch ALLE Daten und Bons löschen? (j/N)' N)" = j ]; then rm -rf "$DATA" "$ETC"; userdel haushaltsbuch 2>/dev/null || true; else warn "Daten bleiben in $DATA"; fi
  echo "Entfernt. Backups bleiben in $BACKUPS. nginx, PHP und Ollama wurden nicht deinstalliert."
  exit 0
}
case "${1:-}" in --uninstall) uninstall ;; "") ;; *) die "Unbekannte Option $1" ;; esac

mkdir -p "$LOGDIR"; exec > >(tee -a "$LOG") 2>&1
trap 'die "Abbruch in Zeile $LINENO. Details: $LOG"' ERR
echo "--- $(date) ---"

say "System prüfen"
. /etc/os-release
case "$ID:$VERSION_ID" in debian:12|debian:13|ubuntu:24.04) ;; *) [ -n "${HB_FORCE:-}" ] || die "Unterstützt: Debian 12/13, Ubuntu 24.04 (gefunden: $PRETTY_NAME)";; esac
command -v systemctl >/dev/null || die "systemd wird benötigt."
RAM=$(awk '/MemTotal/{print int($2/1024/1024+0.5)}' /proc/meminfo)
FREE=$(df -BG --output=avail /var | tail -1 | tr -dc 0-9)
GPU="keine gefunden"; if command -v nvidia-smi >/dev/null && nvidia-smi -L >/dev/null 2>&1; then GPU=NVIDIA; elif [ -e /dev/kfd ]; then GPU=AMD; fi
echo "$PRETTY_NAME, RAM: ${RAM} GB, frei: ${FREE} GB, Grafikkarte: $GPU"
[ "$FREE" -ge 2 ] || die "Mindestens 2 GB freier Speicher nötig."

OLD=0; PORT_DEF=8080
if [ -f "$ETC/install.env" ]; then OLD=1; . "$ETC/install.env"; PORT_DEF=$PORT; fi

say "Pakete installieren"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q --no-install-recommends nginx php-fpm php-cli php-sqlite3 php-mbstring tesseract-ocr tesseract-ocr-deu \
  imagemagick poppler-utils sqlite3 curl ca-certificates iproute2 logrotate

PORT=${HB_PORT:-$(ask "Port der Weboberfläche" "$PORT_DEF")}
[[ $PORT =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || die "Ungültiger Port."
if { [ "$OLD" = 0 ] || [ "$PORT" != "$PORT_DEF" ]; } && [ "$PORT" != 80 ] && ss -ltnH "sport = :$PORT" | grep -q .; then die "Port $PORT ist schon belegt."; fi

if [ "$OLD" = 1 ] && [ -x /usr/local/bin/haushaltsbuch ]; then say "Backup vor dem Update"; /usr/local/bin/haushaltsbuch backup; fi

say "Dateien anlegen"
id haushaltsbuch >/dev/null 2>&1 || useradd --system --home-dir "$DATA" --shell /usr/sbin/nologin haushaltsbuch
mkdir -p "$APP/public" "$DATA/uploads" "$DATA/sessions" "$ETC" "$BACKUPS"

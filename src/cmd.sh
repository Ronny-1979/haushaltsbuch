#!/usr/bin/env bash
set -euo pipefail
DATA=/var/lib/haushaltsbuch; BACKUPS=/var/backups/haushaltsbuch
[ "$(id -u)" = 0 ] || { echo "Bitte als root ausführen."; exit 1; }
PHPSVC="php$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;')-fpm"
backup() {
  local t out; t=$(mktemp -d); out="$BACKUPS/hb-$(date +%Y%m%d-%H%M%S)-$$.tar.gz"
  sqlite3 "$DATA/haushaltsbuch.sqlite" ".backup '$t/haushaltsbuch.sqlite'"
  tar -czf "$out" -C "$t" haushaltsbuch.sqlite -C "$DATA" uploads
  rm -rf "$t"; chmod 600 "$out"
  ls -1t "$BACKUPS"/hb-*.tar.gz | tail -n +15 | xargs -r rm -f
  echo "Backup: $out"
}
case "${1:-}" in
  backup) backup ;;
  restore)
    f=${2:?Backup-Datei angeben}; [ -f "$f" ] || { echo "Nicht gefunden: $f"; exit 1; }
    t=$(mktemp -d); tar -xzf "$f" -C "$t"
    [ "$(sqlite3 "$t/haushaltsbuch.sqlite" 'PRAGMA integrity_check')" = ok ] || { echo "Backup ist beschädigt."; exit 1; }
    backup
    systemctl stop haushaltsbuch-worker "$PHPSVC"
    rm -rf "$DATA/uploads" "$DATA"/haushaltsbuch.sqlite*
    cp -a "$t/haushaltsbuch.sqlite" "$t/uploads" "$DATA/"
    chown -R haushaltsbuch:haushaltsbuch "$DATA"; rm -rf "$t"
    systemctl start "$PHPSVC" haushaltsbuch-worker
    echo "Wiederhergestellt." ;;
  password)
    read -rsp "Neues Passwort: " p; echo
    HB_PASS=$p runuser -u haushaltsbuch --preserve-environment -- php /opt/haushaltsbuch/cli.php password "${2:?Name angeben}" && echo "Geändert." ;;
  status) systemctl --no-pager status nginx "$PHPSVC" haushaltsbuch-worker || true ;;
  logs) tail -n 50 /var/log/haushaltsbuch/*.log ;;
  *) echo "haushaltsbuch {backup|restore DATEI|password NAME|status|logs}" ;;
esac

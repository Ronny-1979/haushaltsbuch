#!/bin/sh
set -e
cd "$(dirname "$0")/src"
emit() { printf 'cat > %s <<'\''__HB_ENDE__'\''\n' "$1"; cat "$2"; printf '__HB_ENDE__\n'; }
{
  cat head.sh
  for f in lib.php ocr.php ki.php push.php public/sw.js worker.php cli.php public/index.php public/app.js public/app.css; do emit "\"\$APP/$f\"" "app/$f"; done
  emit '"$APP/public/favicon.svg"' app/public/favicon.svg
  emit '"$APP/public/manifest.json"' app/public/manifest.json
  for f in apple-touch-icon icon-192 icon-512; do
    printf 'base64 -d > "$APP/public/%s.png" <<'\''__HB_ENDE__'\''\n' "$f"; base64 "app/public/$f.png"; printf '__HB_ENDE__\n'
  done
  emit /usr/local/bin/haushaltsbuch cmd.sh
  echo 'chmod 755 /usr/local/bin/haushaltsbuch'
  emit /usr/local/sbin/haushaltsbuch-ki ki.sh
  echo 'chmod 755 /usr/local/sbin/haushaltsbuch-ki'
  cat tail.sh
} > ../install.sh

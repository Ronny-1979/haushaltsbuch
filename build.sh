#!/bin/sh
set -e
cd "$(dirname "$0")/src"
emit() { printf 'cat > %s <<'\''__HB_ENDE__'\''\n' "$1"; cat "$2"; printf '__HB_ENDE__\n'; }
{
  cat head.sh
  for f in lib.php ocr.php worker.php cli.php public/index.php public/app.js public/app.css; do emit "\"\$APP/$f\"" "app/$f"; done
  emit /usr/local/bin/haushaltsbuch cmd.sh
  echo 'chmod 755 /usr/local/bin/haushaltsbuch'
  cat tail.sh
} > ../install.sh

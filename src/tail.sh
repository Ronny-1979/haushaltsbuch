chown -R root:root "$APP"; chmod -R u=rwX,go=rX "$APP"
chown -R haushaltsbuch:haushaltsbuch "$DATA"; chmod 750 "$DATA"; chmod 700 "$BACKUPS"
printf 'data="%s"\nollama="http://127.0.0.1:11434"\n' "$DATA" > "$ETC/config.ini"; chmod 644 "$ETC/config.ini"
printf 'PORT=%s\n' "$PORT" > "$ETC/install.env"
touch "$LOGDIR/php.log" "$LOGDIR/worker.log"; chown haushaltsbuch:adm "$LOGDIR/php.log" "$LOGDIR/worker.log"
cli() { runuser -u haushaltsbuch -- php "$APP/cli.php" "$@"; }
cli init

if ! cli has-admin; then
  say "Admin-Zugang anlegen"
  ADMIN=${HB_ADMIN:-$(ask "Name des Admins" admin)}
  PASS=${HB_PASS:-}
  if [ -z "$PASS" ]; then
    [ -r /dev/tty ] || die "HB_PASS setzen."
    while :; do
      read -rsp "Passwort (mind. 8 Zeichen): " PASS </dev/tty; echo
      read -rsp "Passwort wiederholen: " PASS2 </dev/tty; echo
      [ "$PASS" = "$PASS2" ] && [ ${#PASS} -ge 8 ] && break
      warn "Zu kurz oder nicht gleich, bitte nochmal."
    done
  fi
  HB_PASS=$PASS runuser -u haushaltsbuch --preserve-environment -- php "$APP/cli.php" admin "$ADMIN"
fi

say "Webserver und Dienste einrichten"
PHPV=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;')
cat > "/etc/php/$PHPV/fpm/pool.d/haushaltsbuch.conf" <<POOL
[haushaltsbuch]
user = haushaltsbuch
group = haushaltsbuch
listen = /run/php/haushaltsbuch.sock
listen.owner = www-data
listen.group = www-data
pm = ondemand
pm.max_children = 8
pm.process_idle_timeout = 10m
catch_workers_output = yes
env[PATH] = /usr/local/bin:/usr/bin:/bin
php_admin_value[upload_max_filesize] = 20M
php_admin_value[post_max_size] = 200M
php_admin_value[max_file_uploads] = 20
php_admin_value[memory_limit] = 256M
php_admin_value[date.timezone] = $(cat /etc/timezone 2>/dev/null || echo Europe/Berlin)
php_admin_value[error_log] = $LOGDIR/php.log
php_admin_flag[log_errors] = on
php_admin_flag[display_errors] = off
POOL
IP6=""; [ -e /proc/net/if_inet6 ] && IP6="listen [::]:$PORT;"
cat > /etc/nginx/sites-available/haushaltsbuch <<NGX
server {
    listen $PORT;
    $IP6
    server_name _;
    root $APP/public;
    client_max_body_size 200m;
    location = / { try_files /nichts @app; }
    location = /index.php { try_files /nichts @app; }
    location ~ ^/app\.(js|css)\$ { expires 1h; }
    location ~ ^/(sw\\.js|favicon\\.svg|manifest\\.json|apple-touch-icon\\.png|icon-(192|512)\\.png)\$ { expires 1h; }
    location / { return 404; }
    location @app {
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME $APP/public/index.php;
        fastcgi_pass unix:/run/php/haushaltsbuch.sock;
        fastcgi_read_timeout 120;
    }
}
NGX
ln -sf /etc/nginx/sites-available/haushaltsbuch /etc/nginx/sites-enabled/haushaltsbuch
[ "$PORT" = 80 ] && rm -f /etc/nginx/sites-enabled/default

cat > /etc/systemd/system/haushaltsbuch-worker.service <<UNIT
[Unit]
Description=Haushaltsbuch Bon-Erkennung
After=network.target ollama.service
[Service]
User=haushaltsbuch
Environment=OMP_THREAD_LIMIT=2
ExecStart=/usr/bin/php $APP/worker.php
Restart=always
RestartSec=5
PrivateTmp=true
StandardOutput=append:$LOGDIR/worker.log
StandardError=append:$LOGDIR/worker.log
[Install]
WantedBy=multi-user.target
UNIT
cat > /etc/systemd/system/haushaltsbuch-backup.service <<UNIT
[Unit]
Description=Haushaltsbuch Backup
[Service]
Type=oneshot
ExecStart=/usr/local/bin/haushaltsbuch backup
UNIT
cat > /etc/systemd/system/haushaltsbuch-backup.timer <<UNIT
[Unit]
Description=Tägliches Haushaltsbuch Backup
[Timer]
OnCalendar=*-*-* 03:30
Persistent=true
[Install]
WantedBy=timers.target
UNIT
printf '%s/*.log {\n  weekly\n  rotate 4\n  compress\n  missingok\n  notifempty\n  copytruncate\n  su root adm\n}\n' "$LOGDIR" > /etc/logrotate.d/haushaltsbuch
chown root:adm "$LOGDIR"; chmod 775 "$LOGDIR"

cat > /etc/systemd/system/haushaltsbuch-ki.path <<UNIT
[Path]
PathExists=$DATA/ki.request
[Install]
WantedBy=multi-user.target
UNIT
cat > /etc/systemd/system/haushaltsbuch-ki.service <<UNIT
[Unit]
Description=Haushaltsbuch KI installieren
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/haushaltsbuch-ki
StandardOutput=append:$LOGDIR/ki.log
StandardError=append:$LOGDIR/ki.log
UNIT
cat > /etc/systemd/system/haushaltsbuch-pull.path <<UNIT
[Path]
PathExists=$DATA/pull.request
[Install]
WantedBy=multi-user.target
UNIT
cat > /etc/systemd/system/haushaltsbuch-pull.service <<UNIT
[Unit]
Description=Haushaltsbuch Modell herunterladen
After=ollama.service
[Service]
Type=oneshot
User=haushaltsbuch
ExecStart=/usr/bin/php $APP/cli.php pull
UNIT

[ -e /proc/net/if_inet6 ] || sed -i "/listen \[::\]/d" /etc/nginx/sites-available/default 2>/dev/null || true
nginx -t
systemctl daemon-reload
systemctl enable nginx "php$PHPV-fpm" haushaltsbuch-worker.service haushaltsbuch-backup.timer haushaltsbuch-ki.path haushaltsbuch-pull.path
systemctl restart "php$PHPV-fpm" nginx haushaltsbuch-worker.service haushaltsbuch-backup.timer haushaltsbuch-ki.path haushaltsbuch-pull.path

say "Bon-Erkennung"
SUGGEST=""
if [ "$RAM" -ge 8 ]; then SUGGEST=qwen3-vl:4b; elif [ "$RAM" -ge 5 ]; then SUGGEST=qwen3-vl:2b; fi

echo "Tesseract ist installiert und funktioniert immer."
if [ "$OLD" = 1 ] && [ -z "${HB_OCR:-}" ]; then
  echo "Einstellung zur Erkennung bleibt unverändert."
else
  if [ -n "$SUGGEST" ]; then
    echo "Zusätzlich möglich: Vision-Modell über Ollama (genauer, ohne Grafikkarte langsam). Vorschlag: $SUGGEST"
    WANT=${HB_OCR:-$([ "$(ask 'Vision-Modell installieren? (j/N)' N)" = j ] && echo ollama || echo tesseract)}
  else
    warn "Weniger als 5 GB RAM: es wird nur Tesseract verwendet."
    WANT=${HB_OCR:-tesseract}
  fi
  cli set engine tesseract
  if [ "$WANT" = ollama ]; then
    MODEL=${HB_MODEL:-$(ask "Modell" "${SUGGEST:-qwen3-vl:2b}")}
    NEED=4; [ "$MODEL" = qwen3-vl:2b ] || NEED=5
    if [ "$FREE" -lt "$NEED" ]; then warn "Für $MODEL müssen $NEED GB frei sein. Übersprungen."
    elif /usr/local/sbin/haushaltsbuch-ki && ollama pull "$MODEL"; then cli set model "$MODEL"; cli set engine ollama
    else warn "Ollama oder Modell konnte nicht installiert werden. Es läuft Tesseract; später einfach install.sh mit HB_OCR=ollama erneut starten."
    fi
  fi
fi

apt-get clean

say "Funktion prüfen"
curl -fsS "http://127.0.0.1:$PORT/" | grep -q Haushaltsbuch || die "Die Weboberfläche antwortet nicht."
for s in haushaltsbuch-worker.service haushaltsbuch-ki.path haushaltsbuch-pull.path haushaltsbuch-backup.timer; do
  systemctl is-active --quiet "$s" || warn "Dienst $s läuft nicht (prüfen: systemctl status $s)"
done
IP=$(hostname -I 2>/dev/null | awk '{print $1}')
say "Fertig!  Haushaltsbuch: http://${IP:-SERVER-IP}:$PORT"
echo "Befehle: haushaltsbuch {backup|restore DATEI|password NAME|status|logs}"

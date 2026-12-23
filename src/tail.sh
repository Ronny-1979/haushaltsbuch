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

[ -e /proc/net/if_inet6 ] || sed -i "/listen \[::\]/d" /etc/nginx/sites-available/default 2>/dev/null || true
nginx -t
systemctl daemon-reload
systemctl enable nginx "php$PHPV-fpm" haushaltsbuch-worker.service haushaltsbuch-backup.timer
systemctl restart "php$PHPV-fpm" nginx haushaltsbuch-worker.service haushaltsbuch-backup.timer

say "Bon-Erkennung"
SUGGEST=""
if [ "$RAM" -ge 8 ]; then SUGGEST=qwen3-vl:4b; elif [ "$RAM" -ge 5 ]; then SUGGEST=qwen3-vl:2b; fi

# Ohne Grafikkarte nur den CPU-Teil von Ollama entpacken (spart rund 2,4 GB)
install_ollama() {
  if [ "$GPU" != "keine gefunden" ]; then
    curl -fsSL https://ollama.com/install.sh -o /tmp/ollama-install.sh && sh /tmp/ollama-install.sh
    return
  fi
  curl -fsSL "https://ollama.com/download/ollama-linux-$(dpkg --print-architecture).tar.zst" \
    | zstd -d | tar -x -C /usr --exclude='*cuda*' --exclude='*mlx*' --exclude='*vulkan*' --exclude='*jetpack*' || return 1
  id ollama >/dev/null 2>&1 || useradd --system --create-home --home-dir /usr/share/ollama --shell /usr/sbin/nologin ollama || return 1
  cat > /etc/systemd/system/ollama.service <<'UNIT'
[Unit]
Description=Ollama
After=network-online.target
[Service]
ExecStart=/usr/bin/ollama serve
User=ollama
Group=ollama
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
UNIT
}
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
    elif {
        { command -v ollama >/dev/null || { apt-get install -y -q zstd && install_ollama; }; } &&
        mkdir -p /etc/systemd/system/ollama.service.d &&
        printf '[Service]\nEnvironment="OLLAMA_HOST=127.0.0.1:11434"\n' > /etc/systemd/system/ollama.service.d/nur-lokal.conf &&
        systemctl daemon-reload && systemctl enable ollama && systemctl restart ollama &&
        for _ in $(seq 30); do curl -fs http://127.0.0.1:11434/api/tags >/dev/null && break; sleep 2; done &&
        ollama pull "$MODEL"
      }; then cli set model "$MODEL"; cli set engine ollama
    else warn "Ollama oder Modell konnte nicht installiert werden. Es läuft Tesseract; später einfach install.sh mit HB_OCR=ollama erneut starten."
    fi
  fi
fi

apt-get clean

say "Funktion prüfen"
curl -fsS "http://127.0.0.1:$PORT/" | grep -q Haushaltsbuch || die "Die Weboberfläche antwortet nicht."
IP=$(hostname -I 2>/dev/null | awk '{print $1}')
say "Fertig!  Haushaltsbuch: http://${IP:-SERVER-IP}:$PORT"
echo "Befehle: haushaltsbuch {backup|restore DATEI|password NAME|status|logs}"

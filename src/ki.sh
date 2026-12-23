#!/usr/bin/env bash
# Installiert Ollama (läuft als root). Wird von install.sh oder aus der Weboberfläche gestartet.
set -uo pipefail
STATE=/run/haushaltsbuch-ki
rm -f /var/lib/haushaltsbuch/ki.request
export DEBIAN_FRONTEND=noninteractive
echo running > "$STATE"; chmod 644 "$STATE"

install_ollama() {
  apt-get install -y -q zstd curl || { apt-get update -q && apt-get install -y -q zstd curl; } || return 1
  if { command -v nvidia-smi >/dev/null && nvidia-smi -L >/dev/null 2>&1; } || [ -e /dev/kfd ]; then
    curl -fsSL https://ollama.com/install.sh -o /tmp/ollama-install.sh && sh /tmp/ollama-install.sh
    return
  fi
  # Ohne Grafikkarte nur den CPU-Teil entpacken (spart rund 2,4 GB)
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

start_ollama() {
  mkdir -p /etc/systemd/system/ollama.service.d &&
  printf '[Service]\nEnvironment="OLLAMA_HOST=127.0.0.1:11434"\n' > /etc/systemd/system/ollama.service.d/nur-lokal.conf &&
  systemctl daemon-reload && systemctl enable ollama && systemctl restart ollama || return 1
  for _ in $(seq 30); do curl -fs http://127.0.0.1:11434/api/tags >/dev/null && return 0; sleep 2; done
  return 1
}

if { command -v ollama >/dev/null || install_ollama; } && start_ollama; then
  echo ok > "$STATE"
else
  echo error > "$STATE"; exit 1
fi

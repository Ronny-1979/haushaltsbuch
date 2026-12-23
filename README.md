# Haushaltsbuch

Proxmox-Host (legt den LXC an):

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/Ronny-1979/haushaltsbuch/main/proxmox.sh)"
```

Update:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/Ronny-1979/haushaltsbuch/main/proxmox.sh)" _ update <CT-ID>
```

Ohne Proxmox (Debian 12/13, Ubuntu 24.04): `sudo bash install.sh`

KI-Modelle: Einstellungen → Bon-Erkennung. Reicht der Platz oder RAM nicht, auf dem Proxmox-Host:

```bash
pct resize <CT-ID> rootfs +6G
pct set <CT-ID> -memory 8192 -cores 4
```

Im Container: `haushaltsbuch backup|restore|password|status|logs`

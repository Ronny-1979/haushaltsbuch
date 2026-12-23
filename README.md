# Haushaltsbuch

Proxmox-Host (legt den LXC an):

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/Ronny-1979/haushaltsbuch/main/proxmox.sh)"
```

Update:

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/Ronny-1979/haushaltsbuch/main/proxmox.sh)" _ update <CT-ID>
```

Ohne Proxmox (Ubuntu 24.04, Debian 12/13): `sudo bash install.sh`

Im Container: `haushaltsbuch backup|restore|password|status|logs`

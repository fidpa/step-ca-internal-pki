# Vaultwarden with step-ca TLS

Deploy Vaultwarden (Bitwarden-compatible password manager) with TLS termination using step-ca certificates.

---

## Overview

This example demonstrates:
- Vaultwarden container with nginx TLS termination
- step-ca certificates for HTTPS
- WebSocket support (for real-time sync)
- Secure credential storage for internal services

---

## Prerequisites

- Docker & Docker Compose installed
- step-ca Root CA certificate installed on client machines (see [CLIENT_TRUST.md](../../docs/CLIENT_TRUST.md))
- step-ca certificate issued for `vaultwarden.internal` (see below)

> **Port Conflict Warning**: This example binds to ports `80:80` and `443:443`. If you have other services (e.g., Nextcloud, Portainer) on the same host, you must either:
> - Use a shared reverse proxy (Traefik, nginx-proxy) for all services
> - Change port mappings in `docker-compose.yml` (e.g., `8443:443`)
> - Run services on separate hosts

---

## Certificate Request

Generate certificate for Vaultwarden:

```bash
# Copy template
sudo cp ../../examples/cert-request-template.sh /tmp/vaultwarden-cert-request.sh

# Edit DNS SANs and IP SANs
sudo nano /tmp/vaultwarden-cert-request.sh
# Set:
# declare -a DNS_SANS=(
#     "vaultwarden.internal"
#     "vault.internal"
# )
# declare -a IP_SANS=(
#     "192.168.1.100"  # Your server IP
# )
# SERVICE_NAME="vaultwarden"

# Run as root
sudo /tmp/vaultwarden-cert-request.sh

# Verify certificates created
ls -l /etc/ssl/step-ca/vaultwarden*
# Expected:
# vaultwarden.crt
# vaultwarden.key
# vaultwarden-fullchain.crt
```

---

## Deployment

### 1. Clone Configuration

```bash
# Create directory
mkdir -p ~/vaultwarden-step-ca
cd ~/vaultwarden-step-ca

# Copy files from this example
cp /path/to/step-ca-internal-pki/examples/vaultwarden/* .
```

### 2. Configure Environment

```bash
cp example.env .env
chmod 600 .env
nano .env
```

| Variable | Meaning |
|----------|---------|
| `SIGNUPS_ALLOWED` | `true` while you create your accounts, `false` afterwards. Without the line, signups are closed |
| `ADMIN_TOKEN` | Password of the admin panel, for example from `openssl rand -base64 48`. Empty disables the panel |

Set your host name under `DOMAIN` in `docker-compose.yml`. The `SMTP_*` values there are
placeholders: Vaultwarden runs without mail, but invitations and password hints need it.

### 3. Start Services

```bash
# Start Vaultwarden + nginx
docker compose up -d

# Check logs
docker compose logs -f

# Verify containers running
docker compose ps
# Expected:
# NAME                 STATUS
# vaultwarden          Up
# vaultwarden-nginx    Up
```

### 4. Initial Setup

Open browser: `https://vaultwarden.internal`

1. **Create your accounts**, while `SIGNUPS_ALLOWED=true`
   - Email: `you@example.com`
   - Password: **Strong master password** (16+ characters)

2. **Close signups** as soon as you have them: until then, everybody who reaches the page
   can create one
   - Edit `.env`: `SIGNUPS_ALLOWED=false`
   - Apply: `docker compose up -d`

3. **Access Admin Panel** (optional, needs `ADMIN_TOKEN` in `.env`):
   - URL: `https://vaultwarden.internal/admin`
   - Token: Your `ADMIN_TOKEN`. No account is an administrator by itself

---

## Verification

### HTTPS Test

```bash
# Test TLS connection
curl -v https://vaultwarden.internal

# Expected:
# * SSL connection using TLSv1.3 / TLS_AES_256_GCM_SHA384
# * Server certificate:
# *  subject: CN=vaultwarden
# *  issuer: CN=Your Intermediate CA
# * SSL certificate verify ok.
```

> **Note**: CN equals SERVICE_NAME (short name), SANs contain the FQDNs. Modern TLS clients validate SANs, not CN.

### WebSocket Test

Open browser DevTools -> **Network** tab -> Filter: **WS**

Login to Vaultwarden and check for WebSocket connection:

```
Status: 101 Switching Protocols
Upgrade: websocket
```

---

## Certificate Renewal

### Auto-Renewal Setup

Install the renewal script and the unit templates as described in
[SETUP.md, Phase 5](../../docs/SETUP.md#phase-5-set-up-auto-renewal), as
`step-ca-renew-vaultwarden.service` and `step-ca-renew-vaultwarden.timer`. Set in the
service:

```ini
Environment="SERVICE_NAME=vaultwarden"
Environment="SERVICE_RELOAD_CMD=docker restart vaultwarden-nginx"
```

The container has to restart: it mounts the certificate files one by one, and after a
renewal `nginx -s reload` would load the old ones again.

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now step-ca-renew-vaultwarden.timer
```

---

## Monitoring

### Prometheus Metrics

Export Vaultwarden certificate expiry to Prometheus:

```bash
# Create exporter service
sudo tee /etc/systemd/system/step-ca-exporter-vaultwarden.service << 'EOF'
[Unit]
Description=step-ca Vaultwarden Certificate Exporter
OnFailure=step-ca-failure-notify@%N.service

[Service]
Type=oneshot
Environment="SERVICE_NAME=vaultwarden"
Environment="OUTPUT_FILE=/var/lib/node_exporter/textfile_collector/step_ca_vaultwarden.prom"
# Leave these two out in exactly one exporter unit per host (monitoring/README.md)
Environment="EXPORT_CA_METRICS=false"
Environment="EXPORT_CONTAINER_METRIC=false"
TimeoutStartSec=60
ExecStart=/usr/local/bin/cert-exporter.sh
User=root
EOF

# Create timer
sudo tee /etc/systemd/system/step-ca-exporter-vaultwarden.timer << 'EOF'
[Unit]
Description=step-ca Vaultwarden Certificate Exporter Timer

[Timer]
OnCalendar=hourly
Persistent=true

[Install]
WantedBy=timers.target
EOF

# Enable
sudo systemctl daemon-reload
sudo systemctl enable --now step-ca-exporter-vaultwarden.timer
```

---

## Backup

### Vaultwarden Data Backup

**Important**: Vaultwarden stores all data in SQLite database (`/data/db.sqlite3`).

```bash
# Backup Vaultwarden data. --volumes-from takes /data from the container, wherever it is
# stored (here: ./data). Vaultwarden is stopped for a moment so that the database is
# complete.
docker compose stop vaultwarden
docker run --rm --volumes-from vaultwarden -v "$(pwd)":/backup \
    alpine sh -c "umask 077 && tar czf /backup/vaultwarden-backup-$(date +%Y%m%d).tar.gz /data"
docker compose start vaultwarden

# Check: the archive must contain the database
sudo tar tzf vaultwarden-backup-$(date +%Y%m%d).tar.gz data/db.sqlite3

# Restore
docker compose stop vaultwarden
docker run --rm --volumes-from vaultwarden -v "$(pwd)":/backup \
    alpine tar xzf /backup/vaultwarden-backup-YYYYMMDD.tar.gz -C /
docker compose start vaultwarden
```

### Automated Backup Script

```bash
#!/bin/bash
# /usr/local/bin/backup-vaultwarden.sh
set -uo pipefail

BACKUP_DIR="/opt/backups/vaultwarden"
RETENTION_DAYS=30
NAME="vaultwarden-$(date +%Y%m%d-%H%M%S).tar.gz"

umask 077
mkdir -p "$BACKUP_DIR" && chmod 700 "$BACKUP_DIR" || exit 1

# Create backup, with Vaultwarden stopped for a moment so that the database is complete
trap 'docker start vaultwarden > /dev/null' EXIT
docker stop vaultwarden > /dev/null || exit 1
docker run --rm --volumes-from vaultwarden -v "$BACKUP_DIR":/backup \
    alpine sh -c "umask 077 && tar czf '/backup/$NAME' /data"

# Without the database it is no backup. Then the old ones stay, too.
if ! tar tzf "$BACKUP_DIR/$NAME" data/db.sqlite3 > /dev/null; then
    echo "Backup failed: $BACKUP_DIR/$NAME" >&2
    exit 1
fi

# Remove old backups
find "$BACKUP_DIR" -name "vaultwarden-*.tar.gz" -mtime +$RETENTION_DAYS -delete
```

---

## Troubleshooting

### "Invalid credentials" After Restore

**Cause**: Browser cached old session.

**Fix**: Clear browser cache or use incognito mode.

### WebSocket Connection Fails (Sync Issues)

**Cause**: nginx not configured for WebSocket upgrade.

**Fix**: Already configured in provided `nginx.conf`:

```nginx
location /notifications/ {
    proxy_pass http://vaultwarden;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
}
```

Older configurations send this path to port 3012. Vaultwarden no longer listens there.

Verify, expected is status 101 after you have logged in:

```bash
docker compose logs nginx | grep notifications
```

### Certificate Not Trusted

**Cause**: Root CA not installed on client machine.

**Fix**: Install Root CA (see [CLIENT_TRUST.md](../../docs/CLIENT_TRUST.md)).

### Admin Panel Returns 404

**Cause**: `ADMIN_TOKEN` is not set. The panel is disabled then.

**Fix**: Set `ADMIN_TOKEN` in `.env` and apply it:

```bash
docker compose up -d
```

---

## Security Best Practices

### Disable Public Signups

After creating necessary accounts, in `.env`, followed by `docker compose up -d`:

```bash
SIGNUPS_ALLOWED=false
```

### Use Strong Admin Token

Generate cryptographically secure token:

```bash
openssl rand -base64 48
```

### Enable Two-Factor Authentication

1. Login to Vaultwarden
2. **Settings** -> **Two-step Login**
3. Enable **Authenticator App** (TOTP)

### Regular Backups

- Backup **before** any upgrade
- Test restore procedure periodically
- Store backups off-site (3-2-1 rule)

---

## Further Reading

- [Vaultwarden Wiki](https://github.com/dani-garcia/vaultwarden/wiki) - Official documentation
- [Vaultwarden Docker](https://hub.docker.com/r/vaultwarden/server) - Docker Hub
- [NGINX_TLS.md](../../docs/NGINX_TLS.md) - TLS configuration details
- [SETUP.md](../../docs/SETUP.md) - step-ca setup guide

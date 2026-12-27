# Certificate Renewal

Automatic certificate renewal scripts for step-ca issued certificates.

## Directory Structure

```
renewal/
└── renew-service-cert.sh    # Auto-renewal script for service certificates
```

## Files

| File | Description | Usage |
|------|-------------|-------|
| `renew-service-cert.sh` | Auto-renew service certificates | `./renew-service-cert.sh` |

## Quick Start

```bash
# Show help and usage
./renew-service-cert.sh --help

# Run renewal check (requires root for service reload)
sudo SERVICE_NAME=myservice ./renew-service-cert.sh

# Renew immediately, bypassing the threshold
# (e.g. after adding SANs to the .san file)
sudo SERVICE_NAME=myservice ./renew-service-cert.sh --force

# Configure via systemd timer (recommended)
# See ../systemd/ for templates
```

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `STEP_CA_HOME` | `/opt/step-ca` | step-ca installation directory |
| `STEP_CA_CERT_DIR` | `/etc/ssl/step-ca` | Certificate storage directory |
| `STEP_CA_PASSWORD_FILE` | `$STEP_CA_HOME/secrets/password` | Passphrase of an encrypted Intermediate CA key, ignored if empty |
| `SERVICE_NAME` | `service` | Service identifier |
| `RENEWAL_THRESHOLD` | `30` | Days before expiry to renew. A whole number without unit |
| `CERT_VALIDITY_DAYS` | lifetime of the current certificate | Lifetime of the new certificate in days |
| `SERVICE_RELOAD_CMD` | `systemctl reload-or-restart nginx` | Command to reload service |
| `SERVICE_RELOAD_TIMEOUT` | `120` | Seconds before a hanging reload counts as failed |

## Workflow

1. **Check**: Days until expiry, and whether certificate, key and fullchain belong together
2. **Decide**: Fewer than `RENEWAL_THRESHOLD` days left, files that do not match (after an interrupted deployment), or `--force`
3. **Request**: New key + CSR generated, SANs from `<SERVICE_NAME>.san`, extensions from `<SERVICE_NAME>.ext`, lifetime from the current certificate
4. **Sign**: One signer at a time, locked with `flock` on the Intermediate CA key
5. **Verify**: Public-key match (cert ↔ new key) + full chain verification
6. **Deploy**: New files and `.bak` copies are written and compared first, then moved into `STEP_CA_CERT_DIR`. Owner, group and mode of the existing files are kept
7. **Reload**: `SERVICE_RELOAD_CMD` executes to apply the new certificate (rollback on failure or timeout)

The script exits with 0 if it renewed or nothing was due, and with 1 on any failure. After
a failure the previous certificate is in place. There are two exceptions, and the log names
them: no complete previous set existed, then the new certificate stays, or the file system
refused to put the old files back.

**Interrupted deployment**: if a power loss leaves certificate and key that do not match, the
`.bak` files are the last complete set. The next run keeps them, issues a new certificate and
returns to them if the reload fails. nginx does not start with such a pair, so the reload
command has to start a stopped service: `systemctl reload-or-restart`, not `systemctl reload`.

**Service in a container**: use `SERVICE_RELOAD_CMD=docker restart <container>`. A container
that mounts the certificate files one by one keeps the old ones until it is restarted;
`nginx -s reload` inside it succeeds and goes on serving the old certificate.

**Changing SANs**: Edit `${STEP_CA_CERT_DIR}/${SERVICE_NAME}.san`, then run once
with `--force` — the next timer run alone would not re-issue until the threshold.

**Changing the lifetime**: Run once with `--force` and `CERT_VALIDITY_DAYS` set. Later
renewals keep it.

**Failure visibility**: Renewals run unattended — install
`../systemd/step-ca-failure-notify@.service.template` with your notification command, so a
failed nightly run notifies you instead of surfacing as a browser warning weeks later.

## Integration with systemd

For automated daily checks, use the systemd templates:

```bash
# Install the script
sudo install -m 755 renew-service-cert.sh /usr/local/bin/

# Copy templates
sudo cp ../systemd/step-ca-renew.service.template /etc/systemd/system/step-ca-renew-myservice.service
sudo cp ../systemd/step-ca-renew.timer.template /etc/systemd/system/step-ca-renew-myservice.timer

# Set SERVICE_NAME and SERVICE_RELOAD_CMD
sudo nano /etc/systemd/system/step-ca-renew-myservice.service

# Enable timer
sudo systemctl daemon-reload
sudo systemctl enable --now step-ca-renew-myservice.timer
```

## Requirements

- **OpenSSL**: For certificate operations
- **Root access**: For service reload
- **Intermediate CA**: Must be available for signing

## See Also

- [← Back to Root](../README.md)
- [systemd Templates](../systemd/)
- [Setup Guide](../docs/SETUP.md)

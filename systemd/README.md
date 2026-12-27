# systemd Units

systemd service and timer templates for automatic certificate renewal.

## Directory Structure

```
systemd/
├── step-ca-renew.service.template            # Service unit template
├── step-ca-renew.timer.template              # Timer unit template
├── step-ca-failure-notify@.service.template  # OnFailure notification hook
├── check-time-sync.service                   # Clock synchronization check
└── check-time-sync.timer                     # Hourly timer for it
```

## Files

| File | Type | Description |
|------|------|-------------|
| `step-ca-renew.service.template` | Service | Renewal service template |
| `step-ca-renew.timer.template` | Timer | Daily execution timer |
| `step-ca-failure-notify@.service.template` | Service | Notification when a renewal, time check, exporter or backup fails (`OnFailure=`) |
| `check-time-sync.service`, `check-time-sync.timer` | Service, Timer | Hourly check that the clock is synchronized |

## Quick Install

```bash
# The script that the unit runs
sudo install -m 755 ../renewal/renew-service-cert.sh /usr/local/bin/

# Copy templates for your service (naming convention: step-ca-renew-<service>.*)
sudo cp step-ca-renew.service.template /etc/systemd/system/step-ca-renew-myservice.service
sudo cp step-ca-renew.timer.template /etc/systemd/system/step-ca-renew-myservice.timer

# Notification on failure, one unit for all services
sudo cp step-ca-failure-notify@.service.template /etc/systemd/system/step-ca-failure-notify@.service

# Edit service file
sudo nano /etc/systemd/system/step-ca-renew-myservice.service
# Set: SERVICE_NAME, SERVICE_RELOAD_CMD
sudo nano /etc/systemd/system/step-ca-failure-notify@.service
# Set: ExecStart

# Reload and enable
sudo systemctl daemon-reload
sudo systemctl enable --now step-ca-renew-myservice.timer

# Verify
systemctl list-timers | grep step-ca-renew
```

## Template Reference

### step-ca-renew.service.template

Key settings to customize:

```ini
[Service]
# Set your service name
Environment="SERVICE_NAME=myservice"

# Set reload command for your service
Environment="SERVICE_RELOAD_CMD=systemctl reload-or-restart nginx"

# Optional: Custom paths
Environment="STEP_CA_HOME=/opt/step-ca"
Environment="STEP_CA_CERT_DIR=/etc/ssl/step-ca"
Environment="RENEWAL_THRESHOLD=30"
```

> **Note**: The template deliberately sets no `Restart=`. systemd rejects
> `Restart=on-failure` for `Type=oneshot` units before v254 (Debian 12 ships
> v252) — the unit would fail to load. The daily timer is the retry mechanism.

### step-ca-renew.timer.template

Default schedule: Daily at a random time

```ini
[Timer]
OnCalendar=daily
RandomizedDelaySec=3600
Persistent=true
```

### step-ca-failure-notify@.service.template

Renewals run unattended at night — without a notification hook, a silently
failing renewal stays invisible until the certificate expires ~30 days later
(or until your Prometheus alerts fire, if you deployed `../monitoring/`).

The units of this repository already name it under `OnFailure=`. The part after the `@`
is the unit that failed, so one file serves them all:

```bash
# 1. Set your notification command (webhook, mail, ntfy, ...) in ExecStart
sudo cp step-ca-failure-notify@.service.template /etc/systemd/system/step-ca-failure-notify@.service
sudo nano /etc/systemd/system/step-ca-failure-notify@.service
sudo systemctl daemon-reload

# 2. Test the notification path once
sudo systemctl start step-ca-failure-notify@test.service
```

If the file is missing, a failed renewal still fails visibly in `systemctl --failed`, but
nobody is told.

### check-time-sync.service

```bash
sudo install -m 755 ../monitoring/check-time-sync.sh /usr/local/bin/
sudo cp check-time-sync.service check-time-sync.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now check-time-sync.timer
sudo systemctl start check-time-sync.service && journalctl -u check-time-sync.service -n 10
```

**Tip — persistent file log**: On busy hosts, journald retention can be shorter
than one night; a failed 03:30 run may leave no trace by morning. Uncomment the
`StandardOutput=append:` lines in the renew service template to keep a
persistent log at `/var/log/step-ca-renew.log`.

## Multiple Services

For multiple services, create separate unit files:

```bash
# Service 1: Vaultwarden
sudo cp step-ca-renew.service.template /etc/systemd/system/step-ca-renew-vaultwarden.service
sudo cp step-ca-renew.timer.template /etc/systemd/system/step-ca-renew-vaultwarden.timer

# Service 2: Nextcloud
sudo cp step-ca-renew.service.template /etc/systemd/system/step-ca-renew-nextcloud.service
sudo cp step-ca-renew.timer.template /etc/systemd/system/step-ca-renew-nextcloud.timer

# Enable all timers
sudo systemctl enable --now step-ca-renew-vaultwarden.timer step-ca-renew-nextcloud.timer
```

## Monitoring

```bash
# Check timer status
systemctl list-timers --all | grep step-ca-renew

# Check last run
journalctl -u step-ca-renew-myservice.service -n 50

# Manual trigger (WARNING: This will renew immediately if threshold is met!)
sudo systemctl start step-ca-renew-myservice.service
```

## Troubleshooting

**Timer not running?**
```bash
systemctl status step-ca-renew-myservice.timer
```

**Service failed?**
```bash
journalctl -u step-ca-renew-myservice.service --since "1 hour ago"
```

**Check certificate expiry manually:**
```bash
openssl x509 -in /etc/ssl/step-ca/myservice.crt -noout -enddate
```

## Security Hardening — `ReadWritePaths` Caveat

If your service template uses `ProtectSystem=strict` for sandboxing, **every directory the renewal script writes to must be listed under `ReadWritePaths=`** — otherwise filesystem writes fail with `Read-only file system` even for the script's own user.

Common paths the renewal script writes to:

| Path | What's written | Required when |
|------|----------------|----------------|
| `/etc/ssl/step-ca/` | New service certificate + key | Always |
| `/opt/step-ca/certs/` | Serial number file `intermediate_ca.srl` | Always |
| `/run/<your-state-dir>/` | Alert cooldown state files | If you use alert-throttling helpers |

The template lists the first two. A log file set with `StandardOutput=append:...` needs no
entry, systemd opens it before the restrictions apply.

**Example drop-in**: `/etc/systemd/system/step-ca-renew-myservice.service.d/paths.conf`

```ini
[Service]
ReadWritePaths=/run/myproject-state
```

Entries of a drop-in are added to those of the unit.

After creating the drop-in: `sudo systemctl daemon-reload`.

> **Real-world bug**: Without `ReadWritePaths`, an alert helper that writes a cooldown state file to `/run/...` would silently fail to throttle and could spam emails every cron interval. Always test the renewal once and inspect logs for `Read-only file system`. A run that has nothing to renew does not write anything and proves nothing: [SETUP.md](../docs/SETUP.md#step-3-enable-timer) shows how to raise the threshold for a single run.

## See Also

- [← Back to Root](../README.md)
- [Renewal Scripts](../renewal/)
- [Setup Guide](../docs/SETUP.md)

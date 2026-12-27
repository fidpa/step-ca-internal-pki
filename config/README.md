# Configuration Files

Docker Compose stack configuration for step-ca deployment.

## Directory Structure

```
config/
└── step-ca-stack.yml    # Docker Compose file for step-ca container
```

## Files

| File | Description | Customization |
|------|-------------|---------------|
| `step-ca-stack.yml` | step-ca Docker Compose deployment | Through variables, see below |

## Quick Start

```bash
# Create required directories
sudo mkdir -p /opt/step-ca/{certs,secrets,config,db}

# Create the CA in them: docs/SETUP.md, phases 1 to 3

# The container runs as UID 1000 and has to read everything
sudo chown -R 1000:1000 /opt/step-ca

# Deploy step-ca container
docker compose -f config/step-ca-stack.yml up -d --wait

# Verify
docker ps | grep step-ca
```

## Configuration Reference

### step-ca-stack.yml

| Setting | Default | Description |
|---------|---------|-------------|
| `ports` | `127.0.0.1:9643:9443` | HTTPS API and ACME directory, this host only |
| `user` | `1000:1000` | Container UID:GID (match volume owner) |
| `healthcheck.interval` | `30s` | Health check frequency |

There is no port for HTTP-01 challenges: step-ca connects to port 80 of the machine that
requests the certificate.

### Variables

Set them in a `.env` file next to the stack file, or in the environment of
`docker compose`:

| Variable | Default | Description |
|----------|---------|-------------|
| `STEP_CA_BIND_ADDRESS` | `127.0.0.1` | Address the port is published on. ACME clients on other machines need the address of this server. Docker bypasses ufw: with `0.0.0.0` the CA is open to the whole network |
| `STEP_CA_PORT` | `9643` | Host port |
| `STEP_CA_HOME` | `/opt/step-ca` | Directory with `config`, `db`, `certs` and `secrets` |
| `STEP_CA_CONTAINER` | `step-ca` | Container name |

```bash
# Example: /opt/step-ca/.env
STEP_CA_BIND_ADDRESS=192.168.1.50
STEP_CA_PORT=8643
```

## Volume Mounts

| Container Path | Host Path | Purpose |
|----------------|-----------|---------|
| `/home/step/config` | `/opt/step-ca/config` | CA configuration (ca.json) |
| `/home/step/db` | `/opt/step-ca/db` | Certificate database |
| `/home/step/certs` | `/opt/step-ca/certs` | CA certificates |
| `/home/step/secrets` | `/opt/step-ca/secrets` | Private keys |

**Important**: Create these directories and configure `ca.json` before first start. See [docs/SETUP.md](../docs/SETUP.md) for complete instructions.

## See Also

- [← Back to Root](../README.md)
- [Setup Guide](../docs/SETUP.md)
- [Architecture](../docs/ARCHITECTURE.md)

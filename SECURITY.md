# Security Policy

## Reporting a Vulnerability

If you discover a security vulnerability in this project, please report it responsibly.

**Contact**: security@fidpa.dev

We will respond within 72 hours and provide a timeline for fixes.

**Please do NOT open a public issue for security vulnerabilities.**

---

## Supported Versions

We provide security updates for the following versions:

| Version | Supported          | Notes                          |
| ------- | ------------------ | ------------------------------ |
| 1.x     | ✅ Yes             | Active development             |
| 0.9.x   | ⚠️ Security fixes only | Upgrade to 1.0.0 recommended |
| < 0.9.0 | ❌ No              | No longer supported            |

---

## Security Features

This project implements the following security measures:

### PKI Security
- **Offline Root CA**: Air-gapped, GPG-encrypted private key, multiple backups (3-2-1 rule)
- **Short-Lived Certificates**: 90 days validity (step-ca default)
- **Auto-Renewal**: 30-day threshold prevents expiry
- **Certificate Revocation**: CRL support (⚠️ EXPERIMENTAL)

### Production Security
- **TLS 1.3/1.2 only**: Modern cipher suites (see [NGINX_TLS.md](docs/NGINX_TLS.md))
- **HSTS**: HTTP Strict Transport Security enabled
- **No revocation checking**: step-ca has no OCSP responder, so there is nothing to staple (see [NGINX_TLS.md](docs/NGINX_TLS.md#ocsp-stapling-not-available-here)). The 90-day lifetime takes its place
- **Monitoring**: Prometheus alerts 25/7/1 days before certificate expiry

### Operational Security
- **No Secrets in Code**: All sensitive data in environment variables or separate files
- **Minimal Privileges**: Scripts follow principle of least privilege
- **Secure Defaults**: Conservative TLS configurations (Modern/Intermediate profiles)

---

## Known Security Considerations

### Serial Number Race Condition (RESOLVED in v1.0.0)

✅ **Status**: Fixed via flock locking in v1.0.0

**Original Issue**: When multiple services request certificates simultaneously, the `-CAcreateserial` flag could cause serial number collisions.

**Resolution**: All signing operations use `flock -x` to serialize access to the serial file (`intermediate_ca.srl`). Runs for several services can overlap; signing and deployment happen one after the other.

```bash
# How it works (internal implementation)
exec 200< "$CA_KEY"     # Opened for reading, nothing is created
flock -x -w 60 200      # Exclusive lock, 60s timeout
openssl x509 -req ... -CAserial "$CA_SERIAL" -CAcreateserial ...
```

The lock is taken on the Intermediate CA key itself: whoever may sign can take it, and
nobody else can hold it. Up to v1.3.9 it was a file in `/var/lock`, which any local user
could create first and thereby block every renewal.

**Files affected**: `renewal/renew-service-cert.sh`, `examples/cert-request-template.sh`

---

### Atomic Certificate Deployment (IMPLEMENTED in v1.0.0)

✅ **Status**: Implemented via staged deployment + atomic `mv`

**Original Issue**: Using `cp` for certificate deployment could leave partial files if interrupted (e.g., disk full, process killed).

**Resolution**: New files are staged with `.new` suffix, checked, and moved into place:
1. Copy to `cert.crt.new`, `cert.key.new`, `cert-fullchain.crt.new` and compare each copy with its source, so a full disk stops the run here
2. Take over owner, group and mode of the files they replace
3. Back up the current files as `.bak`, checked the same way
4. `mv` to the final location; if one of the three fails, the others are put back
5. Trap handler cleans up `.new` files on failure

**What remains**: each `mv` is atomic, the three together are not. A power loss or
`SIGKILL` between them leaves a certificate next to the wrong key. The next run of
`renew-service-cert.sh` notices that they do not belong together and renews at once,
whatever the days left; until then, a service that restarts cannot load the pair. The
repair keeps the `.bak` files, the last complete set, and goes back to them if the reload
fails. `SERVICE_RELOAD_CMD` has to start a stopped service, as `systemctl
reload-or-restart` and `docker restart` do; `systemctl reload` does not.

---

### Intermediate CA Key Storage

⚠️ **Trade-off**: The Intermediate CA private key is stored **unencrypted** on the production server for automated certificate renewal.

**Mitigation Options**:
1. **Accept Risk**: For homelab/internal use, risk is acceptable with proper Docker security
2. **Passphrase in a file**: Encrypt the key and keep the passphrase in `secrets/password`, which container and renewal script read. Protects a copy of the key alone, not of the directory
3. **GPG Encryption**: Encrypt key with GPG (requires manual decryption for renewal)
4. **Hardware Security Module (HSM)**: Store key in HSM (YubiKey, Nitrokey, AWS CloudHSM - requires step-ca Enterprise Edition)

**Impact**: If Docker container is compromised, attacker can issue certificates for your internal domain. Clients will trust these certificates until Root CA is rotated.

**Recommendation**:
- For **homelab/SMB**: Accept risk + monitor container security
- For **production enterprise**: Use HSM-backed Intermediate CA

See [docs/ARCHITECTURE.md § Security Boundaries](docs/ARCHITECTURE.md#security-boundaries) and [§ Intermediate CA Compromise](docs/ARCHITECTURE.md#intermediate-ca-compromise).

---

## Security Disclosure Timeline

If you report a vulnerability, we follow this process:

1. **Day 0**: Vulnerability reported
2. **Day 1-3**: Initial response + severity assessment
3. **Day 3-14**: Fix development (depending on severity)
4. **Day 14-21**: Fix deployed + Security Advisory published
5. **Day 21+**: Full public disclosure (if applicable)

**Critical vulnerabilities** (e.g., Root CA key compromise, certificate validation bypass) are prioritized and fixed within 7 days.

---

## Security Best Practices for Users

When deploying this PKI system:

1. ✅ **Backup Root CA securely**: 3 copies, 2 media types, 1 offsite (see [BACKUP.md](docs/BACKUP.md))
2. ✅ **Limit Docker exposure**: The stack publishes step-ca on 127.0.0.1; set `STEP_CA_BIND_ADDRESS` only if ACME clients need it
3. ✅ **Monitor certificate expiry**: Set up Prometheus alerts (see [monitoring/](monitoring/))
4. ✅ **Use Strong Passwords**: Protect GPG-encrypted Root CA key with strong passphrase
5. ✅ **Regular Audits**: Review `/etc/ssl/step-ca/*.crt` quarterly on every host. There is no central list: certificates signed with OpenSSL are recorded nowhere, so a certificate issued with a stolen key does not show up in any inventory
6. ✅ **Keep step-ca Updated**: Monitor [step-ca releases](https://github.com/smallstep/certificates/releases)

---

## Vulnerability Disclosure History

No security vulnerabilities have been reported as of 2026-01-20.

---

## Contact

For security-related questions or to report a vulnerability:

- **Email**: security@fidpa.dev
- **GPG Key**: Available on request
- **Response Time**: Within 72 hours

For general questions, use [GitHub Issues](https://github.com/fidpa/step-ca-internal-pki/issues).

---

**Last Updated**: 2026-01-20

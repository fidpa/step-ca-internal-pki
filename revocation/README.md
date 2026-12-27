# Certificate Revocation

⚠️ **EXPERIMENTAL** - Certificate revocation tools for step-ca.

## Directory Structure

```
revocation/
└── revoke-cert.sh    # Certificate revocation script (EXPERIMENTAL)
```

## Files

| File | Description | Status |
|------|-------------|--------|
| `revoke-cert.sh` | Revoke certificates via step-ca API | ⚠️ EXPERIMENTAL |

## Important Notice

**This script is NOT compatible with the default Two-Tier PKI architecture.**

The default architecture uses OpenSSL signing (not step-ca API), so certificates are NOT registered in step-ca's database. The `revoke-cert.sh` script uses `step ca revoke` which requires database registration.

### For Default Architecture (OpenSSL-signed certificates)

Use manual OpenSSL revocation:

```bash
# 1. Revoke the certificate
openssl ca -revoke /path/to/cert.pem -config openssl.cnf

# 2. Generate updated CRL
openssl ca -gencrl -out crl.pem -config openssl.cnf

# 3. Distribute CRL to clients
```

### For ACME/API-issued certificates

If you're using step-ca's ACME protocol or API to issue certificates:

```bash
# Revocation is authorized with the password of a JWK provisioner. The ACME provisioner
# from docs/SETUP.md cannot do that; add a JWK one to ca.json first.
# The password file belongs to root, chmod 600.
PW=STEP_CA_PROVISIONER_PASSWORD_FILE=/root/provisioner-password

# Revoke by certificate file
sudo "$PW" ./revoke-cert.sh --cert /path/to/cert.pem --reason superseded

# Revoke by serial number: decimal, or hex as `openssl x509 -serial` prints it with 0x
sudo "$PW" ./revoke-cert.sh --serial 0x<SERIAL> --reason keyCompromise
```

Without the password file, the script asks for the password on the terminal. It exits
with 0 only if the CA has confirmed the revocation.

## Revocation Reasons (RFC 5280)

Passed on to the CA as reason code. step-ca 0.29.0 records it in its log only: the CRL lists
serial number and date, so clients do not learn the reason.

| Reason | Use Case |
|--------|----------|
| `keyCompromise` | Private key exposed or stolen |
| `affiliationChanged` | Service ownership changed |
| `superseded` | Certificate replaced with new one |
| `cessationOfOperation` | Service decommissioned |
| `unspecified` | Other/unknown reason |

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `STEP_CA_CONTAINER` | `step-ca` | Docker container name |
| `STEP_CA_CA_URL` | `https://localhost:9443` | CA URL as seen from inside the container |
| `STEP_CA_PROVISIONER` | `admin` | JWK provisioner that authorizes the revocation |
| `STEP_CA_PROVISIONER_PASSWORD_FILE` | none, asks on the terminal | File on the host with the provisioner password |
| `CRL_ENDPOINT` | `https://localhost:9643/1.0/crl` | CRL distribution endpoint |

## See Also

- [← Back to Root](../README.md)
- [Architecture (Revocation Section)](../docs/ARCHITECTURE.md)
- [Troubleshooting](../docs/TROUBLESHOOTING.md)

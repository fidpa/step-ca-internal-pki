#!/bin/bash
# Copyright (c) 2026 Marc Allgeier (fidpa)
# SPDX-License-Identifier: MIT
# https://github.com/fidpa/step-ca-internal-pki

# step-ca Service Certificate Request Template
#
# Purpose: Request a new certificate from step-ca Intermediate CA
# Usage: Customize this template for your service
#
# Configuration: Edit the variables below
#   SERVICE_NAME       - Your service identifier (e.g., "myservice")
#   DNS_SANS           - DNS Subject Alternative Names
#   IP_SANS            - IP Subject Alternative Names
#   CERT_VALIDITY_DAYS - Lifetime in days
#   cert_extensions    - X.509 extensions
#
# Written to STEP_CA_CERT_DIR:
#   <service>.crt, <service>.key, <service>-fullchain.crt
#   <service>.san, <service>.ext - read by renewal/renew-service-cert.sh, so a
#                                  renewed certificate has the same SANs and
#                                  extensions; its lifetime is taken from the
#                                  certificate it replaces
#
# Example:
#   SERVICE_NAME="vaultwarden"
#   DNS_SANS=("vaultwarden.internal" "passwords.internal")
#   IP_SANS=("10.0.0.2")

set -uo pipefail

# ============================================================================
# CUSTOMIZE THESE VARIABLES
# ============================================================================

# Service name (used for certificate filename AND Common Name)
# Note: CN = SERVICE_NAME (short name), SANs contain FQDNs
# Modern TLS clients validate SANs, not CN - this is RFC 6125 compliant
readonly SERVICE_NAME="myservice"

# DNS Subject Alternative Names (SANs)
declare -a DNS_SANS=(
    "myservice.internal"
    # "myservice.example.com"  # Add more if needed
)

# IP Subject Alternative Names
declare -a IP_SANS=(
    "10.0.0.2"
    # "192.168.1.100"  # Add more if needed
)

# ============================================================================
# CONFIGURATION (usually no need to change)
# ============================================================================

readonly CERT_VALIDITY_DAYS=90

# Extensions of this certificate. Replace the call with your own lines to deviate
# from the default (e.g. extendedKeyUsage = serverAuth). Leave out subjectAltName.
cert_extensions() {
    default_extensions
}

readonly STEP_CA_HOME="${STEP_CA_HOME:-/opt/step-ca}"
readonly STEP_CA_CERT_DIR="${STEP_CA_CERT_DIR:-/etc/ssl/step-ca}"
# Passphrase of an encrypted Intermediate CA key (ignored if missing or empty)
readonly STEP_CA_PASSWORD_FILE="${STEP_CA_PASSWORD_FILE:-${STEP_CA_HOME}/secrets/password}"

readonly CA_CERT="${STEP_CA_HOME}/certs/intermediate_ca.crt"
readonly CA_KEY="${STEP_CA_HOME}/secrets/intermediate_ca_key"
readonly CA_SERIAL="${STEP_CA_HOME}/certs/intermediate_ca.srl"
readonly ROOT_CA="${STEP_CA_HOME}/certs/root_ca.crt"

readonly TARGET_BASE="${STEP_CA_CERT_DIR}/${SERVICE_NAME}"

# Temporary directory
TMPDIR=""

# ============================================================================
# FUNCTIONS
# ============================================================================

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

error() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] ERROR: $*" >&2
}

# Check required dependencies
check_dependencies() {
    local missing=()

    # Required dependencies
    if ! command -v openssl >/dev/null 2>&1; then
        missing+=("openssl")
    fi

    # Exit if required dependencies are missing
    if [[ ${#missing[@]} -gt 0 ]]; then
        error "Missing required dependencies: ${missing[*]}"
        error "Install with: apt-get install ${missing[*]}"
        exit 1
    fi
}

cleanup() {
    if [[ -n "$TMPDIR" && -d "$TMPDIR" ]]; then
        rm -rf "$TMPDIR"
    fi
    rm -f "${STAGED_FILES[@]}"
}

STAGED_FILES=()
trap cleanup EXIT

# --- BEGIN shared block (identical in renewal/renew-service-cert.sh and
# examples/cert-request-template.sh, enforced by tests/consistency.bats) ---

# Extensions of a service certificate, used when no <service>.ext exists.
# Note: keyEncipherment is left out - it's RSA-specific; ECDSA uses digitalSignature only
default_extensions() {
    cat << 'EOFEXT'
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always,issuer
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature
extendedKeyUsage = serverAuth, clientAuth
EOFEXT
}

# Targets that have a <target>.bak to go back to
declare -A BACKED_UP=()
# Targets whose existing .bak is that way back and must not be replaced
declare -A KEEP_BACKUP=()

# True if certificate, key and fullchain belong together. They do not after a power
# loss or SIGKILL between the renames of a deployment.
deployed_files_match() {
    local cert="$1" key="$2" fullchain="$3"
    local cert_pubkey key_pubkey cert_id fullchain_id

    cert_pubkey=$(openssl x509 -in "$cert" -noout -pubkey 2>/dev/null) || return 1
    key_pubkey=$(openssl pkey -in "$key" -passin pass: -pubout 2>/dev/null) || return 1
    cert_id=$(openssl x509 -in "$cert" -noout -fingerprint -sha256 2>/dev/null) || return 1
    fullchain_id=$(openssl x509 -in "$fullchain" -noout -fingerprint -sha256 2>/dev/null) || return 1
    [[ "$cert_pubkey" == "$key_pubkey" && "$cert_id" == "$fullchain_id" ]]
}

# Usage: choose_rollback <certificate> <key> <fullchain>, before deploy_files.
# After an interrupted deployment the .bak files are the last complete set. Backing up
# the broken one over them would leave no working certificate to go back to.
# Returns 1 if there is no complete set at all.
choose_rollback() {
    local target

    deployed_files_match "$1" "$2" "$3" && return 0
    if deployed_files_match "$1.bak" "$2.bak" "$3.bak"; then
        for target in "$@"; do
            KEEP_BACKUP["$target"]=1
        done
    else
        return 1
    fi
}

# Copy a file next to its target as <target>.new and compare the content: cp can
# leave a truncated file behind on a full disk. An existing target passes on its
# owner, group and mode, so a service that reads its key as non-root keeps access.
stage_file() {
    local source="$1" target="$2" default_mode="$3"

    STAGED_FILES+=("${target}.new" "${target}.bak.new")
    install -m 600 "$source" "${target}.new" || return 1
    cmp -s "$source" "${target}.new" || return 1
    if [[ -e "$target" ]]; then
        cp --attributes-only --preserve=mode,ownership "$target" "${target}.new" || return 1
    else
        chmod "$default_mode" "${target}.new" || return 1
    fi
}

# Keep the current file as <target>.bak. The previous backup is replaced only
# once the new one is complete.
backup_file() {
    local target="$1"

    if [[ -n "${KEEP_BACKUP[$target]:-}" ]]; then
        BACKED_UP["$target"]=1
        return 0
    fi
    [[ -e "$target" ]] || return 0
    cp -p "$target" "${target}.bak.new" || return 1
    cmp -s "$target" "${target}.bak.new" || return 1
    mv -f "${target}.bak.new" "${target}.bak" || return 1
    BACKED_UP["$target"]=1
}

# Put the previous files back. A rename needs no free disk space.
restore_files() {
    local target rc=0

    for target in "$@"; do
        if [[ -n "${BACKED_UP[$target]:-}" ]]; then
            mv -f "${target}.bak" "$target" || rc=1
        else
            rm -f "$target" || rc=1
        fi
    done
    return "$rc"
}

# Usage: deploy_files <source> <target> <default mode> [<source> <target> <mode> ...]
# Nothing is replaced until every new file and every backup is complete on disk.
# rename(2) is atomic per file, not for the group: if one rename fails, the files
# already replaced are put back. Signals are ignored for the renames.
#
# Returns 0 deployed, 1 failed and the previous files are in place, 2 failed halfway
# and could not be undone: new and old files may be mixed.
deploy_files() {
    local -a targets=() replaced=()
    local target rc

    while [[ $# -ge 3 ]]; do
        stage_file "$1" "$2" "$3" || return 1
        targets+=("$2")
        shift 3
    done
    sync "${targets[@]/%/.new}" || return 1
    for target in "${targets[@]}"; do
        backup_file "$target" || return 1
    done

    trap '' HUP INT TERM
    for target in "${targets[@]}"; do
        if ! mv -f "${target}.new" "$target"; then
            # A kept backup is a complete set only if all of its files are put back
            [[ ${#KEEP_BACKUP[@]} -eq 0 ]] || replaced=("${targets[@]}")
            rc=1
            restore_files "${replaced[@]}" || rc=2
            trap - HUP INT TERM
            return "$rc"
        fi
        replaced+=("$target")
    done
    trap - HUP INT TERM
}

# --- END shared block ---

# ============================================================================
# PRE-FLIGHT CHECKS
# ============================================================================

# Check dependencies before proceeding
check_dependencies

# Root check
if [[ $EUID -ne 0 ]]; then
    error "Must run as root (required for certificate deployment)"
    exit 1
fi

# Check CA files exist
if [[ ! -f "$CA_CERT" ]]; then
    error "Intermediate CA not found: $CA_CERT"
    exit 1
fi

if [[ ! -f "$CA_KEY" ]]; then
    error "Intermediate CA key not found: $CA_KEY"
    exit 1
fi

if [[ ! -f "$ROOT_CA" ]]; then
    error "Root CA not found: $ROOT_CA"
    exit 1
fi

# Create certificate directory if it doesn't exist
if [[ ! -d "$STEP_CA_CERT_DIR" ]]; then
    log "Creating certificate directory: $STEP_CA_CERT_DIR"
    if ! mkdir -p "$STEP_CA_CERT_DIR"; then
        error "Cannot create certificate directory: $STEP_CA_CERT_DIR"
        exit 1
    fi
    chmod 755 "$STEP_CA_CERT_DIR"
fi

# ============================================================================
# MAIN
# ============================================================================

log "=== Certificate Request for ${SERVICE_NAME} ==="
log "DNS SANs: ${DNS_SANS[*]}"
log "IP SANs: ${IP_SANS[*]}"

# Create secure temp directory
if ! TMPDIR=$(mktemp -d -p /tmp step-ca-cert-request.XXXXXX); then
    error "Cannot create a temporary directory in /tmp"
    exit 1
fi
chmod 700 "$TMPDIR"

# Build SAN configuration
for i in "${!DNS_SANS[@]}"; do
    echo "DNS.$((i+1)) = ${DNS_SANS[$i]}"
done > "$TMPDIR/service.san"
for i in "${!IP_SANS[@]}"; do
    echo "IP.$((i+1)) = ${IP_SANS[$i]}"
done >> "$TMPDIR/service.san"
cert_extensions > "$TMPDIR/service.ext"

# Create CSR configuration
log "Creating CSR configuration..."
cat > "$TMPDIR/csr.cnf" << EOF
[req]
prompt = no
default_md = sha256
req_extensions = req_ext
distinguished_name = dn

[dn]
# CN must match SERVICE_NAME for renewal compatibility (see renewal/renew-service-cert.sh)
CN = ${SERVICE_NAME}

[req_ext]
subjectAltName = @alt_names

[alt_names]
$(cat "$TMPDIR/service.san")
EOF

# Generate private key
log "Generating private key (ECDSA P-256)..."
if ! openssl ecparam -genkey -name prime256v1 -noout -out "$TMPDIR/key.pem" 2>/dev/null; then
    error "Failed to generate private key"
    exit 1
fi
chmod 600 "$TMPDIR/key.pem"

# Create CSR
log "Creating Certificate Signing Request (CSR)..."
if ! openssl req -new -key "$TMPDIR/key.pem" -out "$TMPDIR/csr.pem" -config "$TMPDIR/csr.cnf" 2>/dev/null; then
    error "Failed to create CSR"
    exit 1
fi

# Create signing extensions
cat > "$TMPDIR/ext.cnf" << EOF
[v3_ca]
$(cat "$TMPDIR/service.ext")
subjectAltName = @alt_names

[alt_names]
$(cat "$TMPDIR/service.san")
EOF

# An encrypted CA key needs its passphrase. Without a password file openssl asks for it.
CA_KEY_PASS=()
if [[ -s "$STEP_CA_PASSWORD_FILE" ]]; then
    CA_KEY_PASS=(-passin "file:${STEP_CA_PASSWORD_FILE}")
fi

# One signer at a time, so that no serial number is handed out twice. The lock is
# taken on the CA key itself, for the reasons given in renewal/renew-service-cert.sh.
if ! exec 200< "$CA_KEY"; then
    error "Cannot read Intermediate CA key: $CA_KEY"
    exit 1
fi
if ! flock -x -w 60 200; then
    error "Another run is signing with the Intermediate CA (timeout after 60s)"
    exit 1
fi

# Sign certificate with Intermediate CA
# Note: -CAserial uses explicit path (avoids CWD write issues)
# Signing stderr stays visible on purpose: suppressing it hides the actual
# CA error (bad extfile, unreadable key, serial trouble) behind a generic message
log "Signing certificate with Intermediate CA..."
if ! openssl x509 -req \
    -in "$TMPDIR/csr.pem" \
    -CA "$CA_CERT" \
    -CAkey "$CA_KEY" "${CA_KEY_PASS[@]}" \
    -CAserial "$CA_SERIAL" -CAcreateserial \
    -out "$TMPDIR/cert.pem" \
    -days "$CERT_VALIDITY_DAYS" \
    -sha256 \
    -extfile "$TMPDIR/ext.cnf" \
    -extensions v3_ca; then
    error "Failed to sign certificate (check previous errors)"
    exit 1
fi

# Create fullchain (cert + intermediate)
if ! cat "$TMPDIR/cert.pem" "$CA_CERT" > "$TMPDIR/fullchain.pem"; then
    error "Failed to create fullchain"
    exit 1
fi

# Verify certificate
log "Verifying certificate chain..."
if ! openssl verify -CAfile "$ROOT_CA" -untrusted "$CA_CERT" "$TMPDIR/cert.pem" >/dev/null 2>&1; then
    error "Certificate verification failed!"
    exit 1
fi

# The .san and .ext files are required for auto-renewal
log "Deploying certificate..."
choose_rollback "${TARGET_BASE}.crt" "${TARGET_BASE}.key" "${TARGET_BASE}-fullchain.crt"
deploy_files \
    "$TMPDIR/cert.pem" "${TARGET_BASE}.crt" 644 \
    "$TMPDIR/key.pem" "${TARGET_BASE}.key" 600 \
    "$TMPDIR/fullchain.pem" "${TARGET_BASE}-fullchain.crt" 644 \
    "$TMPDIR/service.san" "${TARGET_BASE}.san" 644 \
    "$TMPDIR/service.ext" "${TARGET_BASE}.ext" 644
DEPLOY_RC=$?
if [[ $DEPLOY_RC -eq 2 ]]; then
    error "Deployment failed halfway and could not be undone - check the .bak files in $STEP_CA_CERT_DIR"
    exit 1
elif [[ $DEPLOY_RC -ne 0 ]]; then
    error "Deployment failed (disk full?) - existing files stay in place"
    exit 1
fi
exec 200<&-
log "Certificate deployment successful"

log "Certificate issued successfully!"
log "Certificate: ${TARGET_BASE}.crt"
log "Private key: ${TARGET_BASE}.key"
log "Full chain: ${TARGET_BASE}-fullchain.crt"
log "Renewal configuration: ${TARGET_BASE}.san, ${TARGET_BASE}.ext"
log "Valid for: ${CERT_VALIDITY_DAYS} days"

# Display certificate details
log "Certificate details:"
openssl x509 -in "${TARGET_BASE}.crt" -noout -text | \
    grep -A 2 "Subject Alternative Name:"

log "Done! Remember to:"
log "1. Configure your service to use the new certificate"
log "2. Set up auto-renewal (see renewal/renew-service-cert.sh)"
log "3. Reload your service (e.g., systemctl reload nginx)"

#!/bin/bash
# Copyright (c) 2026 Marc Allgeier (fidpa)
# SPDX-License-Identifier: MIT
# https://github.com/fidpa/step-ca-internal-pki

# step-ca Service Certificate Renewal Script
#
# Purpose: Auto-renew service certificates signed by step-ca Intermediate CA
# Trigger: Run via systemd timer (recommended: daily)
# Requirements: openssl, root access (for service reload)
#
# Configuration via environment variables:
#   STEP_CA_HOME           - step-ca installation directory (default: /opt/step-ca)
#   STEP_CA_CERT_DIR       - Certificate storage directory (default: /etc/ssl/step-ca)
#   STEP_CA_PASSWORD_FILE  - Passphrase of an encrypted Intermediate CA key
#                            (default: $STEP_CA_HOME/secrets/password, ignored if empty)
#   SERVICE_NAME           - Service identifier (default: service)
#   RENEWAL_THRESHOLD      - Days before expiry to renew, whole number (default: 30)
#   CERT_VALIDITY_DAYS     - Lifetime of the new certificate in days
#                            (default: same lifetime as the current certificate)
#   SERVICE_RELOAD_CMD     - Command to reload service (default: systemctl reload-or-restart nginx)
#   SERVICE_RELOAD_TIMEOUT - Seconds before a hanging reload counts as failed (default: 120)
#
# Files per service in STEP_CA_CERT_DIR:
#   <service>.san - Subject Alternative Names (required)
#   <service>.ext - X.509 extensions of the certificate (optional, written by
#                   examples/cert-request-template.sh)
#
# Exit codes:
#   0 - Renewed, or no renewal needed
#   1 - Failed; the previous certificate is in place unless the log says otherwise
#
# Example systemd timer setup:
#   OnCalendar=daily
#   Environment="SERVICE_NAME=myservice"

set -uo pipefail

# Help function
usage() {
    cat << 'EOF'
step-ca Service Certificate Renewal Script

USAGE:
    renew-service-cert.sh [OPTIONS]

OPTIONS:
    -h, --help     Show this help message and exit
    --force        Renew immediately, bypassing the days-left threshold
                   (useful after editing the .san file: re-issue with new SANs)

DESCRIPTION:
    Auto-renew service certificates signed by step-ca Intermediate CA.
    Designed to run via systemd timer (daily checks).

ENVIRONMENT VARIABLES:
    STEP_CA_HOME           step-ca installation directory (default: /opt/step-ca)
    STEP_CA_CERT_DIR       Certificate storage directory (default: /etc/ssl/step-ca)
    STEP_CA_PASSWORD_FILE  Passphrase of an encrypted Intermediate CA key
                           (default: $STEP_CA_HOME/secrets/password, ignored if empty)
    SERVICE_NAME           Service identifier (default: service)
    RENEWAL_THRESHOLD      Days before expiry to renew, whole number (default: 30)
    CERT_VALIDITY_DAYS     Lifetime of the new certificate in days
                           (default: same lifetime as the current certificate)
    SERVICE_RELOAD_CMD     Command to reload service (default: systemctl reload-or-restart nginx)
    SERVICE_RELOAD_TIMEOUT Seconds before a hanging reload counts as failed (default: 120)

EXIT CODES:
    0    Renewed, or no renewal needed
    1    Failed; the previous certificate is in place unless the log says otherwise

REQUIREMENTS:
    - openssl
    - root access (for service reload)
    - Intermediate CA certificate and key in STEP_CA_HOME

EXAMPLES:
    # Renew certificate for "myservice"
    sudo SERVICE_NAME=myservice renew-service-cert.sh

    # Run with custom threshold (60 days)
    sudo SERVICE_NAME=nextcloud RENEWAL_THRESHOLD=60 renew-service-cert.sh

SEE ALSO:
    docs/SETUP.md - Certificate renewal setup
    systemd/step-ca-renew.timer.template - Automated renewal via systemd

EOF
    exit 0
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
        echo "[ERROR] $(date '+%Y-%m-%d %H:%M:%S') Missing required dependencies: ${missing[*]}" >&2
        echo "[ERROR] $(date '+%Y-%m-%d %H:%M:%S') Install with: apt-get install ${missing[*]}" >&2
        exit 1
    fi
}

# Parse arguments
FORCE_RENEWAL=0
for arg in "$@"; do
    case "$arg" in
        -h|--help) usage ;;
        --force) FORCE_RENEWAL=1 ;;
        *)
            echo "[ERROR] Unknown argument: $arg" >&2
            echo "Usage: $0 [--force] [-h|--help]" >&2
            exit 1
            ;;
    esac
done

# Check dependencies before proceeding
check_dependencies

# Configuration (override via environment)
readonly STEP_CA_HOME="${STEP_CA_HOME:-/opt/step-ca}"
readonly STEP_CA_CERT_DIR="${STEP_CA_CERT_DIR:-/etc/ssl/step-ca}"
readonly STEP_CA_PASSWORD_FILE="${STEP_CA_PASSWORD_FILE:-${STEP_CA_HOME}/secrets/password}"
readonly SERVICE_NAME="${SERVICE_NAME:-service}"
readonly RENEWAL_THRESHOLD="${RENEWAL_THRESHOLD:-30}"
# Not "reload": it fails on a stopped service. After a power loss between the renames of a
# deployment, nginx does not start at boot because certificate and key do not match.
readonly SERVICE_RELOAD_CMD="${SERVICE_RELOAD_CMD:-systemctl reload-or-restart nginx}"
readonly SERVICE_RELOAD_TIMEOUT="${SERVICE_RELOAD_TIMEOUT:-120}"
CERT_VALIDITY_DAYS="${CERT_VALIDITY_DAYS:-}"

# Lifetime used when the current certificate cannot serve as the reference
readonly DEFAULT_VALIDITY_DAYS=90

# Derived paths
readonly LOG_PREFIX="[step-ca-renewal:${SERVICE_NAME}]"
readonly CERT_PATH="${STEP_CA_CERT_DIR}/${SERVICE_NAME}.crt"
readonly FULLCHAIN_PATH="${STEP_CA_CERT_DIR}/${SERVICE_NAME}-fullchain.crt"
readonly KEY_PATH="${STEP_CA_CERT_DIR}/${SERVICE_NAME}.key"
readonly SAN_CONFIG="${STEP_CA_CERT_DIR}/${SERVICE_NAME}.san"
readonly EXT_CONFIG="${STEP_CA_CERT_DIR}/${SERVICE_NAME}.ext"
readonly CA_CERT="${STEP_CA_HOME}/certs/intermediate_ca.crt"
readonly CA_KEY="${STEP_CA_HOME}/secrets/intermediate_ca_key"
readonly CA_SERIAL="${STEP_CA_HOME}/certs/intermediate_ca.srl"
readonly ROOT_CA="${STEP_CA_HOME}/certs/root_ca.crt"

# Temporary directory (secure)
TMPDIR=""

# Simple inline logging (no external dependencies)
log_info()  { echo "[INFO]  $(date '+%Y-%m-%d %H:%M:%S') $LOG_PREFIX $*"; }
log_error() { echo "[ERROR] $(date '+%Y-%m-%d %H:%M:%S') $LOG_PREFIX $*" >&2; }
log_success() { echo "[OK]    $(date '+%Y-%m-%d %H:%M:%S') $LOG_PREFIX $*"; }

# Cleanup function - runs on EXIT (success or failure)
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

# Root check
if [[ $EUID -ne 0 ]]; then
    log_error "Must run as root (required for service reload)"
    exit 1
fi

# Validate numbers: bash treats a failing comparison like "not below the threshold"
is_whole_number() { [[ "$1" =~ ^(0|[1-9][0-9]*)$ ]]; }

if ! is_whole_number "$RENEWAL_THRESHOLD"; then
    log_error "RENEWAL_THRESHOLD must be a whole number of days without unit, got: '$RENEWAL_THRESHOLD'"
    exit 1
fi
if ! is_whole_number "$SERVICE_RELOAD_TIMEOUT" || [[ "$SERVICE_RELOAD_TIMEOUT" -eq 0 ]]; then
    log_error "SERVICE_RELOAD_TIMEOUT must be a number of seconds above 0, got: '$SERVICE_RELOAD_TIMEOUT'"
    exit 1
fi
if [[ -n "$CERT_VALIDITY_DAYS" ]] && { ! is_whole_number "$CERT_VALIDITY_DAYS" || [[ "$CERT_VALIDITY_DAYS" -eq 0 ]]; }; then
    log_error "CERT_VALIDITY_DAYS must be a number of days above 0, got: '$CERT_VALIDITY_DAYS'"
    exit 1
fi

# Verify certificate exists
if [[ ! -f "$CERT_PATH" ]]; then
    log_error "Certificate not found: $CERT_PATH"
    log_info "Hint: Run initial certificate request first"
    exit 1
fi

# Verify CA files exist
if [[ ! -f "$CA_CERT" ]]; then
    log_error "Intermediate CA not found: $CA_CERT"
    exit 1
fi

if [[ ! -f "$CA_KEY" ]]; then
    log_error "Intermediate CA key not found: $CA_KEY"
    exit 1
fi

if [[ ! -f "$ROOT_CA" ]]; then
    log_error "Root CA not found: $ROOT_CA"
    exit 1
fi

# Decide whether to renew
RENEWAL_REASON=""
DAYS_LEFT=0
CURRENT_VALIDITY_DAYS=0
if CERT_DATES=$(openssl x509 -in "$CERT_PATH" -noout -startdate -enddate 2>/dev/null) &&
   START_EPOCH=$(date -d "$(sed -n 's/^notBefore=//p' <<< "$CERT_DATES")" +%s) &&
   EXPIRY_EPOCH=$(date -d "$(sed -n 's/^notAfter=//p' <<< "$CERT_DATES")" +%s); then
    DAYS_LEFT=$(( (EXPIRY_EPOCH - $(date +%s)) / 86400 ))
    CURRENT_VALIDITY_DAYS=$(( (EXPIRY_EPOCH - START_EPOCH + 43200) / 86400 ))
    log_info "Certificate expires in $DAYS_LEFT days (threshold: $RENEWAL_THRESHOLD)"

    if [[ $DAYS_LEFT -lt $RENEWAL_THRESHOLD ]]; then
        RENEWAL_REASON="fewer than $RENEWAL_THRESHOLD days left"
    elif ! deployed_files_match "$CERT_PATH" "$KEY_PATH" "$FULLCHAIN_PATH"; then
        RENEWAL_REASON="certificate, key and fullchain do not belong together (interrupted deployment?)"
    fi
else
    RENEWAL_REASON="certificate is unreadable: $CERT_PATH"
fi
[[ $FORCE_RENEWAL -eq 1 ]] && RENEWAL_REASON="force renewal requested (--force) - bypassing threshold"

if [[ -z "$RENEWAL_REASON" ]]; then
    log_info "No renewal needed ($DAYS_LEFT days remaining)"
    exit 0
fi
log_info "Starting renewal: $RENEWAL_REASON"

# Keep the lifetime the certificate was issued with. A certificate that lives no
# longer than the threshold would be due again on the next run, so it is no reference.
if [[ -z "$CERT_VALIDITY_DAYS" ]]; then
    if [[ $CURRENT_VALIDITY_DAYS -gt $RENEWAL_THRESHOLD ]]; then
        CERT_VALIDITY_DAYS=$CURRENT_VALIDITY_DAYS
    else
        CERT_VALIDITY_DAYS=$DEFAULT_VALIDITY_DAYS
    fi
fi

# Create secure temporary directory
if ! TMPDIR=$(mktemp -d -p /tmp step-ca-renewal.XXXXXX); then
    log_error "Cannot create a temporary directory in /tmp"
    exit 1
fi
chmod 700 "$TMPDIR"

# Load SAN configuration from external file if exists
if [[ -f "$SAN_CONFIG" ]]; then
    log_info "Loading SANs from: $SAN_CONFIG"
    # Expected format: DNS.1 = example.com\nIP.1 = 10.0.0.1
    if ! cp "$SAN_CONFIG" "$TMPDIR/alt_names.tmp"; then
        log_error "Cannot read SAN configuration: $SAN_CONFIG"
        exit 1
    fi
else
    log_error "SAN configuration not found: $SAN_CONFIG"
    log_info "Create ${SERVICE_NAME}.san with your Subject Alternative Names"
    log_info "Example format:"
    log_info "  DNS.1 = service.internal"
    log_info "  IP.1 = 10.0.0.1"
    exit 1
fi

# Extensions the certificate was issued with
if [[ -f "$EXT_CONFIG" ]]; then
    log_info "Loading extensions from: $EXT_CONFIG"
    if ! cp "$EXT_CONFIG" "$TMPDIR/extensions.tmp"; then
        log_error "Cannot read extensions: $EXT_CONFIG"
        exit 1
    fi
else
    default_extensions > "$TMPDIR/extensions.tmp"
fi

# Create CSR config
cat > "$TMPDIR/renewal.cnf" << EOFCNF
[req]
prompt = no
default_md = sha256
req_extensions = req_ext
distinguished_name = dn

[dn]
CN = ${SERVICE_NAME}

[req_ext]
subjectAltName = @alt_names

[alt_names]
$(cat "$TMPDIR/alt_names.tmp")
EOFCNF

# Generate new key and CSR
if ! openssl ecparam -genkey -name prime256v1 -noout -out "$TMPDIR/key.pem" 2>/dev/null; then
    log_error "Failed to generate private key"
    exit 1
fi
chmod 600 "$TMPDIR/key.pem"

if ! openssl req -new -key "$TMPDIR/key.pem" -out "$TMPDIR/renewal.csr" -config "$TMPDIR/renewal.cnf" 2>/dev/null; then
    log_error "Failed to generate CSR"
    exit 1
fi

# Create signing extensions config
cat > "$TMPDIR/renewal-ext.cnf" << EOFEXT
[v3_ca]
$(cat "$TMPDIR/extensions.tmp")
subjectAltName = @alt_names

[alt_names]
$(cat "$TMPDIR/alt_names.tmp")
EOFEXT

# An encrypted CA key needs its passphrase from a file: there is no terminal under systemd
CA_KEY_PASS=()
if [[ -s "$STEP_CA_PASSWORD_FILE" ]]; then
    CA_KEY_PASS=(-passin "file:${STEP_CA_PASSWORD_FILE}")
fi

# One signer at a time: concurrent runs would hand out the same serial number, and
# two runs for the same service would mix up their files. The lock is taken on the
# CA key itself, opened for reading: whoever may sign can take it, nobody else can
# hold it, and no lock file has to be created (which a sandboxed unit could not, and
# which a file left in /var/lock by another user would prevent).
if ! exec 200< "$CA_KEY"; then
    log_error "Cannot read Intermediate CA key: $CA_KEY"
    exit 1
fi
if ! flock -x -w 60 200; then
    log_error "Another run is signing with the Intermediate CA (timeout after 60s)"
    exit 1
fi

# Sign with Intermediate CA
# Note: -CAserial uses explicit path (required for systemd ProtectSystem=strict)
# Signing stderr stays visible on purpose: suppressing it hides the actual
# CA error (bad extfile, unreadable key, serial trouble) behind a generic message
if ! openssl x509 -req \
    -in "$TMPDIR/renewal.csr" \
    -CA "$CA_CERT" \
    -CAkey "$CA_KEY" "${CA_KEY_PASS[@]}" \
    -CAserial "$CA_SERIAL" -CAcreateserial \
    -out "$TMPDIR/renewal.crt" \
    -days "$CERT_VALIDITY_DAYS" \
    -sha256 \
    -extfile "$TMPDIR/renewal-ext.cnf" \
    -extensions v3_ca; then
    log_error "Failed to sign certificate (check previous errors)"
    exit 1
fi

# Belt and suspenders: the signed certificate must embed the public key of
# the key generated above (guards against deploying a stale or foreign cert)
if [[ "$(openssl x509 -in "$TMPDIR/renewal.crt" -noout -pubkey 2>/dev/null)" != \
      "$(openssl pkey -in "$TMPDIR/key.pem" -pubout 2>/dev/null)" ]]; then
    log_error "Public key mismatch: signed certificate does not match generated key"
    exit 1
fi

# Create fullchain
if ! cat "$TMPDIR/renewal.crt" "$CA_CERT" > "$TMPDIR/renewal-fullchain.crt"; then
    log_error "Failed to create fullchain"
    exit 1
fi

# Verify new certificate
if ! openssl verify -CAfile "$ROOT_CA" -untrusted "$CA_CERT" "$TMPDIR/renewal.crt" >/dev/null 2>&1; then
    log_error "Certificate verification failed!"
    exit 1
fi

log_info "Certificate verified (valid for $CERT_VALIDITY_DAYS days), deploying..."

ROLLBACK_POSSIBLE=true
choose_rollback "$CERT_PATH" "$KEY_PATH" "$FULLCHAIN_PATH" || ROLLBACK_POSSIBLE=false
deploy_files \
    "$TMPDIR/renewal.crt" "$CERT_PATH" 644 \
    "$TMPDIR/key.pem" "$KEY_PATH" 600 \
    "$TMPDIR/renewal-fullchain.crt" "$FULLCHAIN_PATH" 644
DEPLOY_RC=$?
if [[ $DEPLOY_RC -eq 2 ]]; then
    log_error "Deployment failed halfway and could not be undone - check the .bak files in $STEP_CA_CERT_DIR"
    exit 1
elif [[ $DEPLOY_RC -ne 0 ]]; then
    log_error "Deployment failed (disk full?) - the previous files stay in place"
    exit 1
fi
exec 200<&-
log_info "Certificate deployment successful"

# Reload service
# SECURITY NOTE: SERVICE_RELOAD_CMD is admin-configured via environment variable.
# Do NOT use user-provided input here. Running it in a shell is safe when configured
# by trusted admins only (e.g., SERVICE_RELOAD_CMD="systemctl reload-or-restart nginx").
export SERVICE_NAME CERT_PATH KEY_PATH FULLCHAIN_PATH
reload_service() {
    timeout --kill-after=10 "$SERVICE_RELOAD_TIMEOUT" bash -c "$SERVICE_RELOAD_CMD"
}

reload_service
RELOAD_RC=$?
if [[ $RELOAD_RC -ne 0 ]]; then
    if [[ $RELOAD_RC -eq 124 || $RELOAD_RC -eq 137 ]]; then
        log_error "Service reload timed out after ${SERVICE_RELOAD_TIMEOUT}s"
    else
        log_error "Service reload failed (exit code $RELOAD_RC)"
    fi
    if [[ "$ROLLBACK_POSSIBLE" == false ]]; then
        log_error "No complete previous certificate to go back to - the new one stays in place"
        exit 1
    fi
    log_info "Rolling back..."
    if ! restore_files "$CERT_PATH" "$KEY_PATH" "$FULLCHAIN_PATH"; then
        log_error "Rollback incomplete - check the .bak files in $STEP_CA_CERT_DIR"
        exit 1
    fi
    reload_service || log_error "Service reload failed with the previous certificate as well"
    exit 1
fi

log_success "Certificate renewed successfully!"

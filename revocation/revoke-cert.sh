#!/bin/bash
# Copyright (c) 2026 Marc Allgeier (fidpa)
# SPDX-License-Identifier: MIT
# https://github.com/fidpa/step-ca-internal-pki

# ╔════════════════════════════════════════════════════════════════════════════╗
# ║  ⚠️  EXPERIMENTAL - NOT COMPATIBLE WITH DEFAULT ARCHITECTURE  ⚠️           ║
# ╠════════════════════════════════════════════════════════════════════════════╣
# ║  This script uses 'step ca revoke' which requires certificates to be       ║
# ║  registered in step-ca's database. The default Two-Tier PKI architecture   ║
# ║  uses OpenSSL signing (not step-ca API), so certificates are NOT in the    ║
# ║  database and this script WILL NOT WORK.                                   ║
# ║                                                                            ║
# ║  For the default architecture, use manual OpenSSL revocation:              ║
# ║    1. openssl ca -revoke <cert> -config openssl.cnf                        ║
# ║    2. openssl ca -gencrl -out crl.pem -config openssl.cnf                  ║
# ║                                                                            ║
# ║  See docs/ARCHITECTURE.md § Revocation Process for details.                ║
# ╚════════════════════════════════════════════════════════════════════════════╝
#
# step-ca Certificate Revocation Script (EXPERIMENTAL)
#
# Purpose: Revoke certificates via step-ca API (requires API-issued certificates)
# Requirements: openssl, docker (for step-ca container access), curl (for CRL verification)
#
# Configuration via environment variables:
#   STEP_CA_CONTAINER      - Docker container name (default: step-ca)
#   STEP_CA_CA_URL         - CA URL as seen from inside the container
#                            (default: https://localhost:9443)
#   STEP_CA_PROVISIONER    - JWK provisioner that authorizes the revocation
#                            (default: admin)
#   STEP_CA_PROVISIONER_PASSWORD_FILE
#                          - File on this host with the provisioner password. Without
#                            it, step asks for provisioner and password on the terminal.
#   CRL_ENDPOINT           - CRL distribution endpoint (default: https://localhost:9643/1.0/crl)
#
# Usage:
#   revoke-cert.sh --serial <SERIAL> --reason <REASON>
#   revoke-cert.sh --cert <CERT_FILE> --reason <REASON>
#
# Reasons: keyCompromise, affiliationChanged, superseded, cessationOfOperation, unspecified
#
# Exit codes: 0 revoked (or dry run), 1 not revoked. A CRL that does not list the
# certificate yet is a warning, not a failure.

set -uo pipefail

# Configuration (override via environment)
readonly STEP_CA_CONTAINER="${STEP_CA_CONTAINER:-step-ca}"
readonly STEP_CA_CA_URL="${STEP_CA_CA_URL:-https://localhost:9443}"
readonly STEP_CA_PROVISIONER="${STEP_CA_PROVISIONER:-admin}"
readonly STEP_CA_PROVISIONER_PASSWORD_FILE="${STEP_CA_PROVISIONER_PASSWORD_FILE:-}"
readonly CRL_ENDPOINT="${CRL_ENDPOINT:-https://localhost:9643/1.0/crl}"

# Seconds before an unresponsive Docker daemon, CA or CRL endpoint counts as failed
readonly CALL_TIMEOUT=60

# Derived paths
readonly LOG_PREFIX="[step-ca-revoke]"

# Valid revocation reasons (RFC 5280)
readonly VALID_REASONS=("keyCompromise" "affiliationChanged" "superseded" "cessationOfOperation" "unspecified")

# Variables
SERIAL=""
CERT_FILE=""
REASON=""
DRY_RUN=false

# Simple inline logging
log_info()  { echo "[INFO]  $(date '+%Y-%m-%d %H:%M:%S') $LOG_PREFIX $*"; }
log_error() { echo "[ERROR] $(date '+%Y-%m-%d %H:%M:%S') $LOG_PREFIX $*" >&2; }
log_warn()  { echo "[WARN]  $(date '+%Y-%m-%d %H:%M:%S') $LOG_PREFIX $*" >&2; }

# Check required dependencies
check_dependencies() {
    local missing=()

    # Required dependencies
    if ! command -v openssl >/dev/null 2>&1; then
        missing+=("openssl")
    fi

    if ! command -v docker >/dev/null 2>&1; then
        missing+=("docker")
    fi

    # Optional dependencies (warn but don't fail)
    if ! command -v curl >/dev/null 2>&1; then
        log_warn "curl not found - CRL verification will be skipped"
    fi

    # Exit if required dependencies are missing
    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "Missing required dependencies: ${missing[*]}"
        log_error "Install with: apt-get install ${missing[*]}"
        exit 1
    fi
}

# Usage
usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Revoke a certificate from the step-ca PKI.

Options:
  --serial <SERIAL>     Certificate serial number, decimal or hex. Digits only are
                        read as decimal: prefix such a hex number with 0x.
  --cert <FILE>         Certificate file (extracts serial automatically)
  --reason <REASON>     Revocation reason (required)
  --dry-run             Show what would be done without executing
  -h, --help            Show this help message

Valid Reasons:
  keyCompromise         Private key was compromised
  affiliationChanged    Certificate holder changed affiliation
  superseded            Certificate replaced by newer one
  cessationOfOperation  Service/entity no longer operating
  unspecified           No specific reason

Examples:
  # Revoke by serial number
  $(basename "$0") --serial 0x123456789abcdef --reason keyCompromise

  # Revoke by certificate file
  $(basename "$0") --cert /etc/ssl/step-ca/old-service.crt --reason superseded

  # Dry run (preview only)
  $(basename "$0") --cert /tmp/test.crt --reason unspecified --dry-run

Environment: STEP_CA_CONTAINER, STEP_CA_CA_URL, STEP_CA_PROVISIONER,
STEP_CA_PROVISIONER_PASSWORD_FILE, CRL_ENDPOINT (see revocation/README.md)

EOF
    exit "${1:-0}"
}

# Validate reason
validate_reason() {
    local reason="$1"
    for valid in "${VALID_REASONS[@]}"; do
        if [[ "$reason" == "$valid" ]]; then
            return 0
        fi
    done
    return 1
}

# Convert a hex number of any length to decimal. Serial numbers have up to 160 bits,
# more than shell arithmetic can hold, hence the groups of nine decimal digits.
hex_to_decimal() {
    local hex="$1" carry i j
    local -a groups=(0)

    for ((i = 0; i < ${#hex}; i++)); do
        carry=$((16#${hex:i:1}))
        for ((j = 0; j < ${#groups[@]}; j++)); do
            carry=$((groups[j] * 16 + carry))
            groups[j]=$((carry % 1000000000))
            carry=$((carry / 1000000000))
        done
        [[ $carry -eq 0 ]] || groups+=("$carry")
    done

    printf '%d' "${groups[-1]}"
    for ((j = ${#groups[@]} - 2; j >= 0; j--)); do
        printf '%09d' "${groups[j]}"
    done
    echo
}

# Print a serial number as decimal, the only form step-ca accepts throughout: it
# compares the subject of the token with the decimal serial number.
normalize_serial() {
    local serial="$1"

    if [[ "$serial" =~ ^[0-9]+$ ]]; then
        sed 's/^0*\([0-9]\)/\1/' <<< "$serial"
    elif [[ "$serial" =~ ^(0[xX])?([0-9a-fA-F]+)$ ]]; then
        hex_to_decimal "${BASH_REMATCH[2]}"
    else
        log_error "Not a serial number: $serial (expected decimal or hex)"
        return 1
    fi
}

# Extract serial from certificate file
extract_serial() {
    local cert_file="$1"

    if [[ ! -f "$cert_file" ]]; then
        log_error "Certificate file not found: $cert_file"
        return 1
    fi

    # Extract serial number (hex format, uppercase)
    local serial
    serial=$(openssl x509 -in "$cert_file" -noout -serial 2>/dev/null | cut -d= -f2)

    if [[ -z "$serial" ]]; then
        log_error "Failed to extract serial from: $cert_file"
        return 1
    fi

    echo "0x$serial"
}

# Get certificate info for logging
get_cert_info() {
    local cert_file="$1"

    if [[ -f "$cert_file" ]]; then
        local subject cn expiry
        subject=$(openssl x509 -in "$cert_file" -noout -subject 2>/dev/null | sed 's/subject=//')
        cn=$(echo "$subject" | grep -oP 'CN\s*=\s*\K[^,]+' || echo "unknown")
        expiry=$(openssl x509 -in "$cert_file" -noout -enddate 2>/dev/null | cut -d= -f2)
        echo "CN=$cn, Expires=$expiry"
    else
        echo "Serial=$SERIAL (no cert file)"
    fi
}

# Check if step-ca container is running
check_container() {
    if ! command -v docker >/dev/null 2>&1; then
        log_error "Docker not available"
        return 1
    fi

    if ! timeout "$CALL_TIMEOUT" docker ps --filter "name=$STEP_CA_CONTAINER" --format "{{.Names}}" 2>/dev/null | grep -q "^${STEP_CA_CONTAINER}$"; then
        log_error "step-ca container is not running"
        return 1
    fi

    # Check health (optional, non-fatal)
    local status
    status=$(timeout "$CALL_TIMEOUT" docker inspect --format='{{.State.Health.Status}}' "$STEP_CA_CONTAINER" 2>/dev/null || echo "unknown")

    if [[ "$status" != "healthy" && "$status" != "unknown" ]]; then
        log_warn "step-ca container health status: $status"
    fi

    return 0
}

# Revoke certificate using step CLI in container
revoke_certificate() {
    local serial="$1"
    local reason="$2"

    log_info "Revoking certificate: Serial=$serial, Reason=$reason"

    # --reason is free text for the log, --reasonCode is the RFC 5280 code. step-ca 0.29.0
    # logs both and lists neither in the CRL.
    local -a ca=(--ca-url "$STEP_CA_CA_URL" --root "/home/step/certs/root_ca.crt")
    local -a revoke=(step ca revoke "$serial" --reason "$reason" --reasonCode "$reason" "${ca[@]}")

    if [[ "$DRY_RUN" == true ]]; then
        log_info "[DRY RUN] Would execute: docker exec $STEP_CA_CONTAINER ${revoke[*]}"
        return 0
    fi

    # Without a password file, step prompts. That needs a terminal, and its output
    # must not be captured, or the prompt stays invisible.
    if [[ -z "$STEP_CA_PROVISIONER_PASSWORD_FILE" ]]; then
        if [[ ! -t 0 || ! -t 1 ]]; then
            log_error "No terminal to ask for the provisioner password: set STEP_CA_PROVISIONER_PASSWORD_FILE"
            return 1
        fi
        if ! docker exec -it "$STEP_CA_CONTAINER" "${revoke[@]}"; then
            log_error "Revocation failed"
            return 1
        fi
        log_info "Revocation successful"
        return 0
    fi

    if [[ ! -r "$STEP_CA_PROVISIONER_PASSWORD_FILE" ]]; then
        log_error "Cannot read password file: $STEP_CA_PROVISIONER_PASSWORD_FILE"
        return 1
    fi

    # The password goes in via stdin and the one-time token via the environment, so
    # neither shows up in the process list
    local output token token_errors
    token_errors=$(mktemp) || return 1
    if ! token=$(timeout "$CALL_TIMEOUT" docker exec -i "$STEP_CA_CONTAINER" \
        step ca token "$serial" --revoke \
        --provisioner "$STEP_CA_PROVISIONER" \
        --provisioner-password-file /dev/stdin \
        "${ca[@]}" < "$STEP_CA_PROVISIONER_PASSWORD_FILE" 2> "$token_errors"); then
        log_error "Cannot get a revocation token: $(cat "$token_errors")"
        rm -f "$token_errors"
        return 1
    fi
    rm -f "$token_errors"

    if ! output=$(STEP_TOKEN="$token" timeout "$CALL_TIMEOUT" \
        docker exec -e STEP_TOKEN "$STEP_CA_CONTAINER" "${revoke[@]}" 2>&1); then
        log_error "Revocation failed: $output"
        return 1
    fi

    log_info "Revocation successful: $output"
    return 0
}

# Verify CRL contains revoked certificate
verify_crl() {
    local serial="$1"

    log_info "Verifying CRL update..."

    # Download current CRL
    local crl_file crl_text
    if ! crl_file=$(mktemp); then
        log_warn "Could not create a temporary file for the CRL"
        return 1
    fi
    if ! curl -s --max-time "$CALL_TIMEOUT" "$CRL_ENDPOINT" -o "$crl_file" 2>/dev/null; then
        rm -f "$crl_file"
        log_warn "Could not download CRL for verification"
        return 1
    fi

    # Convert to text. An empty CRL lists no serial numbers, something else is no CRL.
    if ! crl_text=$(openssl crl -in "$crl_file" -inform DER -text -noout 2>/dev/null); then
        rm -f "$crl_file"
        log_warn "No valid CRL at $CRL_ENDPOINT"
        return 1
    fi
    rm -f "$crl_file"

    local listed
    while read -r listed; do
        if [[ "$(hex_to_decimal "$listed")" == "$serial" ]]; then
            log_info "✅ Certificate serial $serial found in CRL"
            return 0
        fi
    done < <(sed -n 's/^ *Serial Number: *\([0-9A-Fa-f]*\).*/\1/p' <<< "$crl_text")

    log_warn "Certificate serial $serial not yet visible in CRL (may need refresh)"
    return 1
}

# Parse command line arguments
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --serial)
                SERIAL="$2"
                shift 2
                ;;
            --cert)
                CERT_FILE="$2"
                shift 2
                ;;
            --reason)
                REASON="$2"
                shift 2
                ;;
            --dry-run)
                DRY_RUN=true
                shift
                ;;
            -h|--help)
                usage 0
                ;;
            *)
                log_error "Unknown option: $1"
                usage 1
                ;;
        esac
    done
}

# Main function
main() {
    parse_args "$@"

    # Check dependencies before proceeding
    check_dependencies

    # EXPERIMENTAL WARNING
    log_warn "╔════════════════════════════════════════════════════════════════════╗"
    log_warn "║  ⚠️  EXPERIMENTAL: This script may not work with your setup!        ║"
    log_warn "║  It requires certificates issued via step-ca API (in database).    ║"
    log_warn "║  Default architecture uses OpenSSL signing → certs NOT in DB.      ║"
    log_warn "║  See docs/ARCHITECTURE.md § Revocation for manual OpenSSL method.  ║"
    log_warn "╚════════════════════════════════════════════════════════════════════╝"
    echo ""

    # Validate inputs
    if [[ -z "$SERIAL" && -z "$CERT_FILE" ]]; then
        log_error "Either --serial or --cert is required"
        usage 1
    fi

    if [[ -z "$REASON" ]]; then
        log_error "--reason is required"
        usage 1
    fi

    if ! validate_reason "$REASON"; then
        log_error "Invalid reason: $REASON"
        log_error "Valid reasons: ${VALID_REASONS[*]}"
        exit 1
    fi

    # Extract serial from cert file if provided
    if [[ -n "$CERT_FILE" ]]; then
        SERIAL=$(extract_serial "$CERT_FILE")
        if [[ -z "$SERIAL" ]]; then
            exit 1
        fi
        log_info "Extracted serial from certificate: $SERIAL"
        log_info "Certificate info: $(get_cert_info "$CERT_FILE")"
    fi
    SERIAL=$(normalize_serial "$SERIAL") || exit 1

    # Root check (required for docker exec in some configurations)
    if [[ $EUID -ne 0 && "$DRY_RUN" == false ]]; then
        log_error "Must run as root (required for docker exec)"
        exit 1
    fi

    # Check container
    if ! check_container; then
        exit 1
    fi

    # Perform revocation
    if ! revoke_certificate "$SERIAL" "$REASON"; then
        exit 1
    fi

    # Verify CRL (non-fatal if fails)
    if [[ "$DRY_RUN" == false ]]; then
        sleep 2  # Wait for CRL regeneration
        verify_crl "$SERIAL" || true
    fi

    log_info "Certificate revocation complete"
    return 0
}

# Entry point
main "$@"

#!/bin/bash
# Copyright (c) 2026 Marc Allgeier (fidpa)
# SPDX-License-Identifier: MIT
# https://github.com/fidpa/step-ca-internal-pki
#
# ==============================================================================
# generate-intermediate-csr.sh - Generate Intermediate CA Key + CSR
# ==============================================================================
# Purpose:  Generate Intermediate CA private key + CSR on the production server.
#           The CSR is then transported to the air-gapped Root CA host for
#           signing (see sign-intermediate-ca.sh).
#
# Run on:   Production server (NOT air-gapped — Internet OK)
# Run as:   regular user with sudo
#
# Output:
#   /opt/step-ca/secrets/intermediate_ca_key   (ECDSA P-256, 600, owned by 1000:1000)
#   /tmp/intermediate_ca.csr                   (transfer this to the air-gapped host)
#
# Configuration via environment variables (defaults shown):
#   STEP_CA_DIR        "/opt/step-ca"
#   INTERMEDIATE_CN    "HomeLab Intermediate CA"
#   INTERMEDIATE_O     "HomeLab"
#   INTERMEDIATE_C     "US"
#   CONTAINER_UID      "1000"
#   CONTAINER_GID      "1000"
#
# Example:
#   INTERMEDIATE_CN="My Internal Intermediate CA 2026" \
#   INTERMEDIATE_O="Acme Corp" \
#   INTERMEDIATE_C="DE" \
#     ./generate-intermediate-csr.sh
# ==============================================================================

set -euo pipefail

# ------------------------------------------------------------------------------
# Configuration (override via ENV)
# ------------------------------------------------------------------------------
readonly STEP_CA_DIR="${STEP_CA_DIR:-/opt/step-ca}"
readonly INTERMEDIATE_CN="${INTERMEDIATE_CN:-HomeLab Intermediate CA}"
readonly INTERMEDIATE_O="${INTERMEDIATE_O:-HomeLab}"
readonly INTERMEDIATE_C="${INTERMEDIATE_C:-US}"
readonly CONTAINER_UID="${CONTAINER_UID:-1000}"
readonly CONTAINER_GID="${CONTAINER_GID:-1000}"

readonly KEY_PATH="${STEP_CA_DIR}/secrets/intermediate_ca_key"
readonly CSR_PATH="/tmp/intermediate_ca.csr"

# ------------------------------------------------------------------------------
# Helper Functions
# ------------------------------------------------------------------------------
if [[ -t 1 ]]; then
    GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
else
    GREEN='' YELLOW='' RED='' NC=''
fi

info()    { echo -e "${GREEN}ℹ️  $*${NC}"; }
warn()    { echo -e "${YELLOW}⚠️  $*${NC}"; }
die()     { echo -e "${RED}❌ $*${NC}" >&2; exit 1; }

# ------------------------------------------------------------------------------
# Pre-flight Checks
# ------------------------------------------------------------------------------
[[ ${EUID} -eq 0 ]] && die "Do not run as root! Use a regular user account (script will sudo as needed)."

command -v openssl &> /dev/null || die "openssl not installed!"

# Look with sudo: the secrets directory is 700 and may belong to somebody else. For
# an unprivileged [[ -f ]], a key it is not allowed to see is a key that does not exist.
sudo -v || die "sudo is required."

if ! sudo test -d "${STEP_CA_DIR}/secrets"; then
    die "step-ca secrets directory missing: ${STEP_CA_DIR}/secrets (run setup first)"
fi

if sudo test -e "${KEY_PATH}"; then
    warn "Intermediate key already exists at ${KEY_PATH}"
    read -rp "Overwrite? This will INVALIDATE any existing signed Intermediate cert! [y/N] " confirm
    [[ "${confirm,,}" == "y" ]] || die "Aborted."
fi

# ------------------------------------------------------------------------------
# Generate Key + CSR
# ------------------------------------------------------------------------------
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "🔐 Intermediate CA Key + CSR Generation"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "  Subject:  /C=${INTERMEDIATE_C}/O=${INTERMEDIATE_O}/CN=${INTERMEDIATE_CN}"
echo "  Key:      ${KEY_PATH} (ECDSA P-256, 600, ${CONTAINER_UID}:${CONTAINER_GID})"
echo "  CSR:      ${CSR_PATH}"
echo ""
read -rp "Press ENTER to continue or Ctrl+C to abort..."

# Key and CSR belong together. Both are created under temporary names, and the
# existing key is replaced last, once the matching CSR is in place.
readonly KEY_NEW="${KEY_PATH}.new"
CSR_NEW=$(mktemp "${CSR_PATH}.XXXXXX")
readonly CSR_NEW

cleanup() {
    rm -f "${CSR_NEW}"
    sudo rm -f "${KEY_NEW}"
}
trap cleanup EXIT

info "Generating ECDSA P-256 private key..."
sudo openssl ecparam -genkey -name prime256v1 -noout -out "${KEY_NEW}"
sudo chmod 600 "${KEY_NEW}"
sudo chown "${CONTAINER_UID}:${CONTAINER_GID}" "${KEY_NEW}"

echo ""
info "Generating CSR..."
# NOTE: --profile intermediate-ca in step certificate sign will inject the
# correct extensions (basicConstraints:CA, keyUsage:keyCertSign,cRLSign),
# so the CSR itself only carries Subject. Keeps it simple.
# shellcheck disable=SC2024 # root reads the key, the calling user writes the CSR
sudo openssl req -new -utf8 \
    -key "${KEY_NEW}" \
    -subj "/C=${INTERMEDIATE_C}/O=${INTERMEDIATE_O}/CN=${INTERMEDIATE_CN}" \
    > "${CSR_NEW}"
chmod 644 "${CSR_NEW}"
openssl req -in "${CSR_NEW}" -verify -noout 2> /dev/null || die "Generated CSR is invalid."

mv -f "${CSR_NEW}" "${CSR_PATH}" \
    || die "Cannot replace ${CSR_PATH} (owned by another user?). The existing key is unchanged."
sudo mv -f "${KEY_NEW}" "${KEY_PATH}" \
    || die "Cannot install the key. ${CSR_PATH} does not match ${KEY_PATH}, do not sign it."
info "Key created: ${KEY_PATH}"

echo ""
info "Verifying CSR..."
openssl req -in "${CSR_PATH}" -verify -noout 2>&1 | head -2
openssl req -in "${CSR_PATH}" -text -noout | grep -E "Subject:|Public Key Algorithm|ASN1 OID" | head -5

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "✅ DONE"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "Next steps:"
echo ""
echo "1. Transfer CSR to your air-gapped Root CA host:"
echo "   scp ${CSR_PATH} user@air-gapped-host:/path/to/usb/"
echo "   (or copy to USB stick)"
echo ""
echo "2. On the air-gapped host, run: scripts/sign-intermediate-ca.sh"
echo ""
echo "3. Bring back intermediate_ca.crt and install:"
echo "   sudo install -o ${CONTAINER_UID} -g ${CONTAINER_GID} -m 644 \\"
echo "       intermediate_ca.crt ${STEP_CA_DIR}/certs/intermediate_ca.crt"
echo ""
warn "Keep ${KEY_PATH} secure — anyone with this key can issue valid service certs!"
echo ""

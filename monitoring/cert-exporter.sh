#!/bin/bash
# Copyright (c) 2026 Marc Allgeier (fidpa)
# SPDX-License-Identifier: MIT
# https://github.com/fidpa/step-ca-internal-pki

# step-ca Certificate Exporter for Prometheus
#
# Purpose: Export certificate expiry metrics for Prometheus textfile collector
# Output: Prometheus metrics to stdout or file
# Requirements: openssl, docker (for container health check)
#
# Configuration via environment variables:
#   STEP_CA_HOME            - step-ca installation directory (default: /opt/step-ca)
#   STEP_CA_CERT_DIR        - Certificate storage directory (default: /etc/ssl/step-ca)
#   OUTPUT_FILE             - Metrics output file (default: stdout)
#   SERVICE_NAME            - Service certificate name (default: service)
#   DOCKER_CONTAINER        - Docker container name (default: step-ca)
#   EXPORT_CONTAINER_METRIC - Export step_ca_container_up (default: true).
#                             Set to "false" on cert-consumer hosts that do not
#                             run the step-ca container - otherwise the
#                             StepCAContainerDown alert fires permanently there.
#   EXPORT_CA_METRICS       - Export the metrics of root and intermediate CA
#                             (default: true). With one exporter per service on
#                             the same host, set this and EXPORT_CONTAINER_METRIC
#                             to "false" on all but one: node_exporter rejects a
#                             series that occurs in two files.
#
# Exported Metrics:
#   step_ca_cert_expiry_seconds{type,service_name|cn} - Unix epoch of expiry
#   step_ca_cert_days_remaining{type,service_name|cn} - Days until expiry
#   step_ca_container_up - Docker container (1=running, 0=down or unhealthy)
#   step_ca_scrape_timestamp_seconds{service_name} - Scrape timestamp
#
# Note: Service certs use 'service_name' label, CA certs use 'cn' label
#
# Exit codes:
#   0 - Metrics written
#   1 - Metrics could not be written; an existing OUTPUT_FILE is unchanged
#
# Example systemd timer:
#   OnCalendar=hourly
#   Environment="OUTPUT_FILE=/var/lib/node_exporter/textfile_collector/step_ca.prom"

set -uo pipefail

# Help function
usage() {
    cat << 'EOF'
step-ca Certificate Exporter for Prometheus

USAGE:
    cert-exporter.sh [OPTIONS]

OPTIONS:
    -h, --help     Show this help message and exit

DESCRIPTION:
    Export certificate expiry metrics for Prometheus textfile collector.
    Outputs metrics to stdout or file (for node_exporter textfile collector).

ENVIRONMENT VARIABLES:
    STEP_CA_HOME            step-ca installation directory (default: /opt/step-ca)
    STEP_CA_CERT_DIR        Certificate storage directory (default: /etc/ssl/step-ca)
    OUTPUT_FILE             Metrics output file (default: stdout)
    SERVICE_NAME            Service certificate name (default: service)
    DOCKER_CONTAINER        Docker container name (default: step-ca)
    EXPORT_CONTAINER_METRIC Export step_ca_container_up (default: true).
                            Set "false" on hosts without the step-ca container,
                            otherwise StepCAContainerDown fires permanently.
    EXPORT_CA_METRICS       Export root and intermediate CA (default: true).
                            With one exporter per service on the same host, set
                            this and EXPORT_CONTAINER_METRIC to "false" on all
                            but one: node_exporter rejects duplicate series.

EXPORTED METRICS:
    step_ca_cert_expiry_seconds{type,LABEL}         Unix epoch of certificate expiry
    step_ca_cert_days_remaining{type,LABEL}         Days until certificate expiry
        LABEL is service_name for type="service", cn for "intermediate" and "root"
    step_ca_container_up                            Docker container (1=running, 0=down or unhealthy)
    step_ca_scrape_timestamp_seconds{service_name}  Scrape timestamp

EXIT CODES:
    0    Metrics written
    1    Metrics could not be written; an existing OUTPUT_FILE is unchanged

REQUIREMENTS:
    - openssl
    - docker (for container health check)

EXAMPLES:
    # Output to stdout
    cert-exporter.sh

    # Write to Prometheus textfile collector directory
    OUTPUT_FILE=/var/lib/node_exporter/textfile_collector/step_ca.prom cert-exporter.sh

    # Monitor specific service
    SERVICE_NAME=nextcloud cert-exporter.sh

SEE ALSO:
    monitoring/prometheus-rules.yml - Alert rules for certificate expiry
    monitoring/grafana-dashboard.json - Certificate monitoring dashboard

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

    # Optional dependencies (warn but don't fail)
    if ! command -v docker >/dev/null 2>&1; then
        echo "[WARN] $(date '+%Y-%m-%d %H:%M:%S') Docker not found - container health checks will be skipped" >&2
    fi

    # Exit if required dependencies are missing
    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "[ERROR] $(date '+%Y-%m-%d %H:%M:%S') Missing required dependencies: ${missing[*]}" >&2
        echo "[ERROR] $(date '+%Y-%m-%d %H:%M:%S') Install with: apt-get install ${missing[*]}" >&2
        exit 1
    fi
}

# Parse arguments
[[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && usage

# Check dependencies before proceeding
check_dependencies

# Configuration (override via environment)
readonly STEP_CA_HOME="${STEP_CA_HOME:-/opt/step-ca}"
readonly STEP_CA_CERT_DIR="${STEP_CA_CERT_DIR:-/etc/ssl/step-ca}"
readonly SERVICE_NAME="${SERVICE_NAME:-service}"
readonly DOCKER_CONTAINER="${DOCKER_CONTAINER:-step-ca}"
readonly EXPORT_CONTAINER_METRIC="${EXPORT_CONTAINER_METRIC:-true}"
readonly EXPORT_CA_METRICS="${EXPORT_CA_METRICS:-true}"
OUTPUT_FILE="${OUTPUT_FILE:-}"  # Empty = stdout

# Certificate paths
readonly SERVICE_CERT="${STEP_CA_CERT_DIR}/${SERVICE_NAME}.crt"
readonly INTERMEDIATE_CA="${STEP_CA_HOME}/certs/intermediate_ca.crt"
readonly ROOT_CA="${STEP_CA_HOME}/certs/root_ca.crt"

# Temp file for atomic writes
TMP_FILE=""

# Simple inline logging
log_error() { echo "[ERROR] $(date '+%Y-%m-%d %H:%M:%S') $*" >&2; }

# Cleanup function
cleanup() {
    if [[ -n "$TMP_FILE" && -f "$TMP_FILE" ]]; then
        rm -f "$TMP_FILE"
    fi
}
trap cleanup EXIT

# Function: Get certificate expiry in seconds since epoch
get_cert_expiry() {
    local cert_path="$1"

    if [[ ! -f "$cert_path" ]]; then
        echo "0"  # Certificate not found
        return
    fi

    local expiry_date
    if ! expiry_date=$(openssl x509 -in "$cert_path" -noout -enddate 2>/dev/null | cut -d= -f2); then
        echo "0"  # Invalid certificate
        return
    fi

    date -d "$expiry_date" +%s 2>/dev/null || echo "0"
}

# Function: Get certificate common name
get_cert_cn() {
    local cert_path="$1"

    if [[ ! -f "$cert_path" ]]; then
        echo "unknown"
        return
    fi

    # One attribute per line, UTF-8 as is: the default output differs between OpenSSL
    # versions in how it separates, quotes and escapes. A backslash still comes doubled.
    local cn
    cn=$(openssl x509 -in "$cert_path" -noout -subject -nameopt multiline,utf8,-esc_msb 2>/dev/null | \
        sed -n 's/^ *commonName *= //p' | sed -n '1{s/\\\\/\\/g;p}')
    echo "${cn:-unknown}"
}

# Function: Escape a Prometheus label value (backslash and double quote)
escape_label() {
    local value="$1"
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    printf '%s' "$value"
}

# Function: Calculate days remaining
days_remaining() {
    local expiry_epoch="$1"
    local now_epoch
    now_epoch=$(date +%s)

    if [[ "$expiry_epoch" -eq 0 ]]; then
        echo "0"
        return
    fi

    echo $(( (expiry_epoch - now_epoch) / 86400 ))
}

# Function: Check Docker container state, including its health check if it has one
check_container_health() {
    local container="$1"
    local state

    if ! command -v docker >/dev/null 2>&1; then
        echo "0"  # Docker not available
        return
    fi

    # The time limit covers a Docker daemon that accepts the call and never answers
    state=$(timeout 10 docker container inspect \
        --format '{{.State.Status}}/{{if .State.Health}}{{.State.Health.Status}}{{end}}' \
        "$container" 2>/dev/null)
    case "$state" in
        running/unhealthy) echo "0" ;;
        running/*)         echo "1" ;;
        *)                 echo "0" ;;  # Not running, unknown, or no answer from Docker
    esac
}

# Collect metrics
NOW=$(date +%s)

SERVICE_EXPIRY=$(get_cert_expiry "$SERVICE_CERT")
# Use SERVICE_NAME directly for consistent alert grouping (not CN from certificate)
SERVICE_LABEL=$(escape_label "$SERVICE_NAME")
SERVICE_DAYS=$(days_remaining "$SERVICE_EXPIRY")

INTERMEDIATE_EXPIRY=$(get_cert_expiry "$INTERMEDIATE_CA")
INTERMEDIATE_CN=$(escape_label "$(get_cert_cn "$INTERMEDIATE_CA")")
INTERMEDIATE_DAYS=$(days_remaining "$INTERMEDIATE_EXPIRY")

ROOT_EXPIRY=$(get_cert_expiry "$ROOT_CA")
ROOT_CN=$(escape_label "$(get_cert_cn "$ROOT_CA")")
ROOT_DAYS=$(days_remaining "$ROOT_EXPIRY")

# Container health only where the step-ca container actually runs
# (cert-consumer hosts export certificate metrics without step_ca_container_up)
CONTAINER_UP="n/a"
if [[ "$EXPORT_CONTAINER_METRIC" == "true" ]]; then
    CONTAINER_UP=$(check_container_health "$DOCKER_CONTAINER")
fi

# Generate Prometheus metrics
METRICS=$(
    echo "# HELP step_ca_cert_expiry_seconds Unix epoch of certificate expiry"
    echo "# TYPE step_ca_cert_expiry_seconds gauge"
    echo "step_ca_cert_expiry_seconds{type=\"service\",service_name=\"${SERVICE_LABEL}\"} ${SERVICE_EXPIRY}"
    if [[ "$EXPORT_CA_METRICS" == "true" ]]; then
        echo "step_ca_cert_expiry_seconds{type=\"intermediate\",cn=\"${INTERMEDIATE_CN}\"} ${INTERMEDIATE_EXPIRY}"
        echo "step_ca_cert_expiry_seconds{type=\"root\",cn=\"${ROOT_CN}\"} ${ROOT_EXPIRY}"
    fi

    echo ""
    echo "# HELP step_ca_cert_days_remaining Days until certificate expiry"
    echo "# TYPE step_ca_cert_days_remaining gauge"
    echo "step_ca_cert_days_remaining{type=\"service\",service_name=\"${SERVICE_LABEL}\"} ${SERVICE_DAYS}"
    if [[ "$EXPORT_CA_METRICS" == "true" ]]; then
        echo "step_ca_cert_days_remaining{type=\"intermediate\",cn=\"${INTERMEDIATE_CN}\"} ${INTERMEDIATE_DAYS}"
        echo "step_ca_cert_days_remaining{type=\"root\",cn=\"${ROOT_CN}\"} ${ROOT_DAYS}"
    fi

    if [[ "$EXPORT_CONTAINER_METRIC" == "true" ]]; then
        echo ""
        echo "# HELP step_ca_container_up step-ca Docker container (1=running, 0=down or unhealthy)"
        echo "# TYPE step_ca_container_up gauge"
        echo "step_ca_container_up ${CONTAINER_UP}"
    fi

    echo ""
    echo "# HELP step_ca_scrape_timestamp_seconds Unix epoch of metric collection"
    echo "# TYPE step_ca_scrape_timestamp_seconds gauge"
    echo "step_ca_scrape_timestamp_seconds{service_name=\"${SERVICE_LABEL}\"} ${NOW}"
)

if [[ -z "$OUTPUT_FILE" ]]; then
    # Output to stdout
    printf '%s\n' "$METRICS" || exit 1
    exit 0
fi

# Atomic write to file (textfile collector pattern). Every step is checked: a timer
# that reports success while no metrics arrive leaves all expiry alerts silent.
if ! TMP_FILE=$(mktemp "${OUTPUT_FILE}.XXXXXX"); then
    log_error "Cannot create a file next to $OUTPUT_FILE (directory missing or not writable?)"
    exit 1
fi
if ! printf '%s\n' "$METRICS" > "$TMP_FILE" ||
   ! chmod 644 "$TMP_FILE" ||
   ! mv -f "$TMP_FILE" "$OUTPUT_FILE"; then
    log_error "Cannot write metrics to $OUTPUT_FILE"
    exit 1
fi

#!/bin/bash
# Copyright (c) 2026 Marc Allgeier (fidpa)
# SPDX-License-Identifier: MIT
# https://github.com/fidpa/step-ca-internal-pki

# Starts config/step-ca-stack.yml with the ca.json from docs/SETUP.md, checks health
# check, port and renewal in a container, then revokes a certificate at a second step-ca
# that has a JWK provisioner. Called by tests/run.sh.
#
# Container names, project name, port and directory are its own: a step-ca that runs on
# this machine is not touched.
#
# Requirements: docker with compose, openssl, curl, python3
# Exit codes: 0 all checks passed, 1 a check failed, 2 the checks could not run

set -uo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 2
WORK=$(mktemp -d) || exit 2
PREFIX="scip-stack-$$"
IMAGE=$(sed -n 's/^ *image: \([^ ]*\).*/\1/p' "$REPO/config/step-ca-stack.yml")
NGINX=$(sed -n 's/^ *image: \(nginx:.*\)$/\1/p' "$REPO/examples/vaultwarden/docker-compose.yml")
[[ -n "$IMAGE" && -n "$NGINX" ]] || exit 2

export STEP_CA_HOME="$WORK/step-ca" STEP_CA_CONTAINER="$PREFIX-ca"
STEP_CA_PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])') || exit 2
export STEP_CA_PORT
COMPOSE=(docker compose --project-name "$PREFIX" --file "$REPO/config/step-ca-stack.yml")

# The files belong to UID 1000 or root, so a container removes them
cleanup() {
    "${COMPOSE[@]}" down --timeout 1 >/dev/null 2>&1
    docker rm -fv "$PREFIX-jwk" "$PREFIX-nginx" >/dev/null 2>&1
    docker run --rm --user 0 --entrypoint sh --volume "$WORK:/work" "$IMAGE" -c 'rm -rf /work/*' >/dev/null 2>&1
    rm -rf "$WORK"
}
trap cleanup EXIT

FAILED=0
COUNT=0
check() { # <description> <command...>
    local description="$1" output
    shift
    COUNT=$((COUNT + 1))
    if output=$("$@" 2>&1); then
        echo "ok $COUNT $description"
    else
        echo "not ok $COUNT $description"
        sed 's/^/#   /' <<< "$output"
        FAILED=1
    fi
}

# --- The stack as documented ---------------------------------------------------

mkdir -p "$STEP_CA_HOME"/{certs,secrets,config,db} "$WORK/ssl"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$WORK/root.key" \
    -out "$STEP_CA_HOME/certs/root_ca.crt" -days 30 -subj "/CN=Test Root" 2>/dev/null
openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$STEP_CA_HOME/secrets/intermediate_ca_key" \
    -out "$WORK/inter.csr" -subj "/CN=Test Intermediate" 2>/dev/null
printf 'basicConstraints=critical,CA:TRUE,pathlen:0\nkeyUsage=critical,keyCertSign,cRLSign\nsubjectKeyIdentifier=hash\n' > "$WORK/inter.ext"
openssl x509 -req -in "$WORK/inter.csr" -CA "$STEP_CA_HOME/certs/root_ca.crt" -CAkey "$WORK/root.key" \
    -CAcreateserial -days 20 -extfile "$WORK/inter.ext" -out "$STEP_CA_HOME/certs/intermediate_ca.crt" 2>/dev/null || exit 2
: > "$STEP_CA_HOME/secrets/password"
awk '/^cat > \/opt\/step-ca\/config\/ca.json/ { p = 1; next } p && /^EOF$/ { exit } p' \
    "$REPO/docs/SETUP.md" > "$STEP_CA_HOME/config/ca.json"
[[ -s "$STEP_CA_HOME/config/ca.json" ]] || { echo "No ca.json in docs/SETUP.md" >&2; exit 2; }
ROOT_CRT="$WORK/root_ca.crt"
cp "$STEP_CA_HOME/certs/root_ca.crt" "$ROOT_CRT"
docker run --rm --user 0 --entrypoint chown --volume "$STEP_CA_HOME:/ca" "$IMAGE" -R 1000:1000 /ca || exit 2

check "stack: becomes healthy" "${COMPOSE[@]}" up --detach --wait --wait-timeout 90
check "stack: answers on 127.0.0.1" curl -sf --max-time 5 --cacert "$ROOT_CRT" "https://localhost:$STEP_CA_PORT/health"

published_on_loopback_only() {
    local addresses
    addresses=$(docker port "$STEP_CA_CONTAINER") || return 1
    echo "$addresses"
    [[ -n "$addresses" ]] && ! grep -v ' 127\.0\.0\.1:' <<< "$addresses" | grep -q .
}
check "stack: is published on 127.0.0.1 only" published_on_loopback_only

health_check_notices_failure() {
    local health
    health=$(docker inspect --format '{{json .Config.Healthcheck.Test}}' "$STEP_CA_CONTAINER" |
        python3 -c 'import json,sys; print("\n".join(json.load(sys.stdin)[1:]))') || return 1
    mapfile -t health <<< "$health"
    docker exec "$STEP_CA_CONTAINER" "${health[@]}" || return 1
    # The same command against a port on which nothing listens
    ! docker exec "$STEP_CA_CONTAINER" "${health[@]/9443/9444}"
}
check "stack: the health check fails if the CA does not answer" health_check_notices_failure

# --- A renewed certificate reaches nginx in a container ------------------------

served_serial() {
    openssl s_client -connect "$(docker port "$PREFIX-nginx" 443 | head -1)" </dev/null 2>/dev/null |
        openssl x509 -noout -serial
}
renewal_reaches_nginx() {
    local new
    printf 'events{}\nhttp{server{listen 443 ssl;ssl_certificate /etc/nginx/ssl/fullchain.crt;ssl_certificate_key /etc/nginx/ssl/cert.key;}}\n' > "$WORK/nginx.conf"
    for name in old new; do
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$WORK/ssl/$name.key" \
            -out "$WORK/ssl/$name.crt" -days 1 -subj "/CN=$name" 2>/dev/null
    done
    cp "$WORK/ssl/old.key" "$WORK/ssl/s.key"
    cp "$WORK/ssl/old.crt" "$WORK/ssl/s.crt"
    docker run --detach --name "$PREFIX-nginx" --publish 127.0.0.1::443 \
        --volume "$WORK/nginx.conf:/etc/nginx/nginx.conf:ro" \
        --volume "$WORK/ssl/s.crt:/etc/nginx/ssl/fullchain.crt:ro" \
        --volume "$WORK/ssl/s.key:/etc/nginx/ssl/cert.key:ro" "$NGINX" >/dev/null || return 1
    new=$(openssl x509 -in "$WORK/ssl/new.crt" -noout -serial)
    # As the renewal script does it: a rename, then SERVICE_RELOAD_CMD of the guides
    mv "$WORK/ssl/new.key" "$WORK/ssl/s.key"
    mv "$WORK/ssl/new.crt" "$WORK/ssl/s.crt"
    docker restart --time 1 "$PREFIX-nginx" >/dev/null || return 1
    for _ in $(seq 20); do
        [[ "$(served_serial)" == "$new" ]] && return 0
        sleep 0.5
    done
    return 1
}
check "examples: nginx serves the new certificate after docker restart" renewal_reaches_nginx
reload_commands_restart() {
    ! grep -rn 'SERVICE_RELOAD_CMD=.*docker.*nginx -s reload' "$REPO" --include='*.md' --include='*.template'
}
check "examples: no guide reloads nginx inside a container" reload_commands_restart

# --- Revocation ----------------------------------------------------------------

jwk_ca() {
    docker run --detach --name "$PREFIX-jwk" --env DOCKER_STEPCA_INIT_NAME=Test \
        --env DOCKER_STEPCA_INIT_DNS_NAMES=localhost --env DOCKER_STEPCA_INIT_PASSWORD=geheim "$IMAGE" >/dev/null || return 1
    for _ in $(seq 60); do
        docker exec "$PREFIX-jwk" step ca health >/dev/null 2>&1 && break
        sleep 0.5
    done
    # shellcheck disable=SC2016 # expands in the container
    docker exec "$PREFIX-jwk" sh -c 'echo geheim > /tmp/pw
        step ca certificate foo.internal /tmp/foo.crt /tmp/foo.key --provisioner admin --provisioner-password-file /tmp/pw' || return 1
    docker exec "$PREFIX-jwk" cat /tmp/foo.crt > "$WORK/foo.crt"
}
check "revocation: test certificate from a second step-ca" jwk_ca

# The script wants root for docker exec. A copy without that check does not need sudo.
revoke() {
    echo geheim > "$WORK/password"
    sed 's/\$EUID -ne 0/1 -eq 0/' "$REPO/revocation/revoke-cert.sh" > "$WORK/revoke.sh"
    ! diff -q "$REPO/revocation/revoke-cert.sh" "$WORK/revoke.sh" >/dev/null || return 1
    STEP_CA_CONTAINER="$PREFIX-jwk" STEP_CA_CA_URL=https://localhost:9000 CRL_ENDPOINT=http://127.0.0.1:1/crl \
        STEP_CA_PROVISIONER_PASSWORD_FILE="$WORK/password" \
        bash "$WORK/revoke.sh" --cert "$WORK/foo.crt" --reason keyCompromise
}
check "revocation: --cert revokes and exits with 0" revoke
revoked_with_code() {
    docker logs "$PREFIX-jwk" 2>&1 | grep path=/revoke | grep 'reasonCode=1 '
}
check "revocation: the CA records reason code 1 (keyCompromise)" revoked_with_code

echo "1..$COUNT"
exit "$FAILED"

#!/bin/bash
# Copyright (c) 2026 Marc Allgeier (fidpa)
# SPDX-License-Identifier: MIT
# https://github.com/fidpa/step-ca-internal-pki

# Checks examples/ and monitoring/prometheus-rules.yml with the programs that read them:
# docker compose, nginx, vaultwarden and promtool. Called by tests/run.sh.
#
# Requirements: docker with compose, openssl
# Exit codes: 0 all checks passed, 1 a check failed, 2 the checks could not run

set -uo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 2
WORK=$(mktemp -d) || exit 2
PREFIX="scip-examples-$$"

cleanup() {
    docker rm -fv "$PREFIX-vw" "$PREFIX-nginx" >/dev/null 2>&1
    docker network rm "$PREFIX" >/dev/null 2>&1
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
fails() { ! "$@"; }

# Copy an example, with the placeholders of generic/ filled in
for example in generic nextcloud portainer vaultwarden; do
    mkdir "$WORK/$example"
    cp "$REPO/examples/$example"/* "$WORK/$example/" || exit 2
done
sed -i 's/SERVICE_NAME/myservice/g; s/SERVICE_IMAGE/nginx:1/; s/BACKEND_HOST/myservice/; s/BACKEND_PORT/80/' \
    "$WORK/generic/docker-compose.yml" "$WORK/generic/nginx.conf"

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$WORK/cert.key" \
    -out "$WORK/fullchain.crt" -days 1 -subj /CN=test 2>/dev/null || exit 2
chmod 644 "$WORK/cert.key"
NGINX=$(sed -n 's/^ *image: \(nginx:.*\)$/\1/p' "$REPO/examples/vaultwarden/docker-compose.yml")
[[ -n "$NGINX" ]] || exit 2

compose_config() { (cd "$WORK/$1" && docker compose config --quiet); }
nginx_test() {
    docker run --rm --add-host "$1:127.0.0.1" --add-host myservice:127.0.0.1 \
        --volume "$WORK/$1/nginx.conf:/etc/nginx/nginx.conf:ro" \
        --volume "$WORK/fullchain.crt:/etc/nginx/ssl/fullchain.crt:ro" \
        --volume "$WORK/cert.key:/etc/nginx/ssl/cert.key:ro" "$NGINX" nginx -t
}

check "nextcloud: compose refuses to start without passwords" fails compose_config nextcloud
cp "$WORK/nextcloud/example.env" "$WORK/nextcloud/.env"
check "nextcloud: compose refuses to start with the unchanged example.env" fails compose_config nextcloud
sed -i 's/PASSWORD=$/PASSWORD=test/' "$WORK/nextcloud/.env"
cp "$WORK/vaultwarden/example.env" "$WORK/vaultwarden/.env"

for example in generic nextcloud portainer vaultwarden; do
    check "$example: docker-compose.yml is valid" compose_config "$example"
    check "$example: nginx accepts nginx.conf" nginx_test "$example"
done

# A tag that moves replaces the major version on the next pull
moving_tags() {
    local images
    images=$(sed -n 's/^ *image: *\([^ ]*\).*/\1/p' "$REPO"/examples/*/docker-compose.yml "$REPO/config/step-ca-stack.yml")
    [[ -n "$images" ]] && grep -vE '^SERVICE_IMAGE$|:v?[0-9]+\.[0-9]+\.[0-9]+' <<< "$images"
}
check "images: every tag names a full version" fails moving_tags

# The environment of the vaultwarden example, with the container started from it
vaultwarden_start() { # <SIGNUPS_ALLOWED> <ADMIN_TOKEN>
    local image env=()
    image=$(sed -n 's/^ *image: \(vaultwarden.*\)$/\1/p' "$WORK/vaultwarden/docker-compose.yml")
    while read -r line; do env+=(--env "$line"); done < <(cd "$WORK/vaultwarden" &&
        SIGNUPS_ALLOWED="$1" ADMIN_TOKEN="$2" docker compose config --format json |
        python3 -c 'import json,sys; [print(k+"="+v) for k,v in json.load(sys.stdin)["services"]["vaultwarden"]["environment"].items()]')
    [[ ${#env[@]} -ge 5 ]] || return 1
    docker rm -fv "$PREFIX-vw" "$PREFIX-nginx" >/dev/null 2>&1
    docker run --detach --name "$PREFIX-vw" --network "$PREFIX" --network-alias vaultwarden \
        --env I_REALLY_WANT_VOLATILE_STORAGE=true "${env[@]}" "$image" >/dev/null || return 1
    docker run --detach --name "$PREFIX-nginx" --network "$PREFIX" \
        --volume "$WORK/vaultwarden/nginx.conf:/etc/nginx/nginx.conf:ro" \
        --volume "$WORK/fullchain.crt:/etc/nginx/ssl/fullchain.crt:ro" \
        --volume "$WORK/cert.key:/etc/nginx/ssl/cert.key:ro" "$NGINX" >/dev/null || return 1
    for _ in $(seq 60); do
        docker exec "$PREFIX-nginx" curl -skf https://localhost/alive >/dev/null 2>&1 && return 0
        sleep 0.5
    done
    docker logs "$PREFIX-vw"
    return 1
}
http_status() { # <path> <expected> [curl option...]
    local path="$1" expected="$2" status
    shift 2
    status=$(docker exec "$PREFIX-nginx" curl -sk --http1.1 --max-time 3 -o /dev/null -w '%{http_code}' "$@" "https://localhost$path")
    [[ "$status" == "$expected" ]] || { echo "$path: $status instead of $expected"; return 1; }
}
signups_disabled() {
    docker exec "$PREFIX-nginx" curl -sk https://localhost/api/config | grep -o '"disableUserRegistration":[a-z]*' | grep -q "$1"
}

docker network create "$PREFIX" >/dev/null || exit 2
check "vaultwarden: starts behind nginx with example.env" vaultwarden_start true ""
check "vaultwarden: signups are open for the first account" signups_disabled false
check "vaultwarden: admin panel is off without ADMIN_TOKEN" http_status /admin 404
check "vaultwarden: nginx passes the WebSocket handshake on" http_status "/notifications/anonymous-hub?token=x" 101 \
    -H "Connection: Upgrade" -H "Upgrade: websocket" -H "Sec-WebSocket-Version: 13" -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=="
check "vaultwarden: restarts with signups closed and a token" vaultwarden_start false test-token
check "vaultwarden: signups are closed" signups_disabled true
check "vaultwarden: admin panel is on" http_status /admin 200

# Alert rules. The renewal threshold comes from the script, so that both stay in step.
RENEWAL_DAYS=$(sed -n 's/^readonly RENEWAL_THRESHOLD="${RENEWAL_THRESHOLD:-\([0-9]*\)}"$/\1/p' "$REPO/renewal/renew-service-cert.sh")
[[ -n "$RENEWAL_DAYS" ]] || exit 2
sed "s/@RENEWAL_DAY@/$((RENEWAL_DAYS - 1))/g" "$REPO/tests/prometheus-rules-test.yml" > "$WORK/rules-test.yml"
cp "$REPO/monitoring/prometheus-rules.yml" "$WORK/"
chmod 755 "$WORK"
chmod 644 "$WORK/rules-test.yml" "$WORK/prometheus-rules.yml"
check "prometheus: alert rules behave as documented" docker run --rm --volume "$WORK:/work:ro" \
    --entrypoint promtool prom/prometheus:v3.17.0 test rules /work/rules-test.yml

echo "1..$COUNT"
exit "$FAILED"

#!/usr/bin/env bats
# monitoring/cert-exporter.sh, monitoring/check-time-sync.sh, revocation/revoke-cert.sh
# with stand-ins for docker, chronyc and timedatectl. tests/check-stack.sh runs the
# revocation and the health check against a real step-ca.

load helpers

setup() {
    require_container
    CA_DIR="$BATS_TEST_TMPDIR/ca"
    CERT_DIR="$BATS_TEST_TMPDIR/ssl"
    EXPORTER="$REPO/monitoring/cert-exporter.sh"
    TIME_SYNC="$REPO/monitoring/check-time-sync.sh"
    export SERVICE_NAME=myservice EXPORT_CONTAINER_METRIC=false
}

# --- cert-exporter.sh ----------------------------------------------------------

@test "exporter: days remaining of all three certificates" {
    make_ca
    issue_cert 20
    sleep 1.1
    out=$("$EXPORTER" 2>/dev/null)
    grep -qx 'step_ca_cert_days_remaining{type="service",service_name="myservice"} 19' <<< "$out"
    grep -qx 'step_ca_cert_days_remaining{type="intermediate",cn="Test Intermediate"} 1799' <<< "$out"
    grep -qx 'step_ca_cert_days_remaining{type="root",cn="Test Root"} 3649' <<< "$out"
}

@test "exporter: cannot create the output file, fails" {
    OUTPUT_FILE=/nowhere/x.prom run "$EXPORTER"
    [ "$status" -eq 1 ]
}

@test "exporter: full disk fails and keeps the previous metrics" {
    echo previous > /small/x.prom
    dd if=/dev/zero of=/small/fill bs=1k 2>/dev/null || true
    OUTPUT_FILE=/small/x.prom run "$EXPORTER"
    kept=$(cat /small/x.prom)
    count=$(find /small -name 'x.prom*' | wc -l)
    rm -f /small/*
    [ "$status" -eq 1 ]
    [ "$kept" = previous ]
    [ "$count" -eq 1 ]
}

@test "exporter: writes a readable file" {
    OUTPUT_FILE="$BATS_TEST_TMPDIR/x.prom" run "$EXPORTER"
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$BATS_TEST_TMPDIR/x.prom")" = 644 ]
    grep -q '^step_ca_scrape_timestamp_seconds{service_name="myservice"} ' "$BATS_TEST_TMPDIR/x.prom"
}

@test "exporter: quotes, commas, backslashes and umlauts in a CA name are escaped" {
    mkdir -p "$CA_DIR/certs"
    openssl req -x509 -utf8 -newkey rsa:2048 -nodes -keyout "$CA_DIR/k" -out "$CA_DIR/certs/root_ca.crt" \
        -subj '/O=A, B/CN=Müller "Nord", Inc. \\ CA' 2>/dev/null
    out=$(STEP_CA_HOME="$CA_DIR" "$EXPORTER" 2>/dev/null)
    grep -qF 'step_ca_cert_expiry_seconds{type="root",cn="Müller \"Nord\", Inc. \\ CA"} ' <<< "$out"
}

@test "exporter: two services on one host share no series" {
    make_ca
    SERVICE_NAME=a "$EXPORTER" > "$BATS_TEST_TMPDIR/a" 2>/dev/null
    SERVICE_NAME=b EXPORT_CA_METRICS=false "$EXPORTER" > "$BATS_TEST_TMPDIR/b" 2>/dev/null
    duplicates=$(grep -hv '^#' "$BATS_TEST_TMPDIR/a" "$BATS_TEST_TMPDIR/b" | grep . | sed 's/ [^ ]*$//' | sort | uniq -d)
    [ -z "$duplicates" ]
    [ "$(grep -c '^step_ca_scrape_timestamp_seconds' "$BATS_TEST_TMPDIR/b")" -eq 1 ]
}

@test "exporter: container metric follows state and health check" {
    export EXPORT_CONTAINER_METRIC=true
    fake_command docker <<'EOF'
#!/bin/bash
[[ "$1 $2" == "container inspect" ]] || exit 1
[[ -n "$FAKE_STATE" ]] || exit 1
echo "$FAKE_STATE"
EOF
    while read -r state expected; do
        [[ "$state" == none ]] && state=""
        FAKE_STATE="$state" run "$EXPORTER"
        grep -qx "step_ca_container_up $expected" <<< "$output" || { echo "$state"; false; }
    done <<'EOF'
running/ 1
running/healthy 1
running/starting 1
running/unhealthy 0
exited/unhealthy 0
paused/healthy 0
none 0
EOF
}

# --- check-time-sync.sh --------------------------------------------------------

# $FAKE_NTP: answer of timedatectl. $FAKE_OFFSET / $FAKE_LEAP: answer of chronyc.
fake_time_tools() {
    fake_command timedatectl <<< $'#!/bin/bash\n[[ -n "$FAKE_NTP" ]] || exit 1\necho "NTPSynchronized=$FAKE_NTP"'
    fake_command chronyc <<'EOF'
#!/bin/bash
[[ -n "$FAKE_OFFSET" ]] || { echo "506 Cannot talk to daemon"; exit 1; }
echo "Last offset     : $FAKE_OFFSET seconds"
echo "Leap status     : ${FAKE_LEAP:-Normal}"
EOF
}

@test "time sync: no tool available is unknown, not OK" {
    run ! command -v timedatectl chronyc ntpstat
    run "$TIME_SYNC"
    [ "$status" -eq 2 ]
}

@test "time sync: tools without an answer are unknown, not OK" {
    fake_time_tools
    run "$TIME_SYNC"
    [ "$status" -eq 2 ]
}

@test "time sync: synchronized, not synchronized, offset below and above the limit" {
    fake_time_tools
    FAKE_NTP=yes run "$TIME_SYNC"
    [ "$status" -eq 0 ]
    FAKE_NTP=no run "$TIME_SYNC"
    [ "$status" -eq 1 ]
    FAKE_NTP=yes FAKE_OFFSET=-4.9 MAX_OFFSET_SECONDS=5 run "$TIME_SYNC"
    [ "$status" -eq 0 ]
    FAKE_NTP=yes FAKE_OFFSET=-5.1 MAX_OFFSET_SECONDS=5 run "$TIME_SYNC"
    [ "$status" -eq 1 ]
    FAKE_OFFSET=+0.000000000 FAKE_LEAP="Not synchronised" run "$TIME_SYNC"
    [ "$status" -eq 1 ]
}

@test "time sync: ntpstat without an answer (2) is not the same as unsynchronized (1)" {
    fake_time_tools
    fake_command ntpstat <<< $'#!/bin/bash\nexit "$FAKE_NTPSTAT"'
    FAKE_NTP=yes FAKE_NTPSTAT=2 run "$TIME_SYNC"
    [ "$status" -eq 0 ]
    FAKE_NTPSTAT=2 run "$TIME_SYNC"
    [ "$status" -eq 2 ]
    FAKE_NTPSTAT=0 run "$TIME_SYNC"
    [ "$status" -eq 0 ]
    FAKE_NTP=yes FAKE_NTPSTAT=1 run "$TIME_SYNC"
    [ "$status" -eq 1 ]
}

# --- revoke-cert.sh ------------------------------------------------------------

# Stands in for docker: logs the arguments and what arrives via stdin and STEP_TOKEN
fake_docker() {
    fake_command docker <<EOF
#!/bin/bash
echo "\$*" >> "$BATS_TEST_TMPDIR/docker.log"
case "\$1" in
    ps) echo step-ca ;;
    inspect) echo healthy ;;
    exec)
        case "\$*" in
            *"ca token"*) echo "stdin=\$(cat)" >> "$BATS_TEST_TMPDIR/docker.log"; echo TOKEN ;;
            *"ca revoke"*) echo "token=\$STEP_TOKEN" >> "$BATS_TEST_TMPDIR/docker.log"; echo revoked ;;
        esac ;;
esac
EOF
    echo geheim > "$BATS_TEST_TMPDIR/password"
    export STEP_CA_PROVISIONER_PASSWORD_FILE="$BATS_TEST_TMPDIR/password" CRL_ENDPOINT=http://127.0.0.1:1/crl
}

@test "revoke: success is exit 0, reason goes in as code, serial as decimal" {
    fake_docker
    make_ca
    issue_cert > /dev/null
    hex=$(serial "$CERT_DIR/myservice.crt" | cut -d= -f2)
    run "$REPO/revocation/revoke-cert.sh" --cert "$CERT_DIR/myservice.crt" --reason keyCompromise
    [ "$status" -eq 0 ]
    grep -q -- '--reasonCode keyCompromise' "$BATS_TEST_TMPDIR/docker.log"
    grep -qx 'token=TOKEN' "$BATS_TEST_TMPDIR/docker.log"
    decimal=$(sed -n 's/.*ca revoke \([0-9]*\) .*/\1/p' "$BATS_TEST_TMPDIR/docker.log")
    # openssl prints the hex form of a decimal number
    [ "$(openssl prime "$decimal" | cut -d' ' -f1 | sed 's/^0*//')" = "$(sed 's/^0*//' <<< "$hex")" ]
}

@test "revoke: password and token never appear in arguments" {
    fake_docker
    run "$REPO/revocation/revoke-cert.sh" --serial 0xAB --reason superseded
    [ "$status" -eq 0 ]
    grep -qx 'stdin=geheim' "$BATS_TEST_TMPDIR/docker.log"
    run ! grep -E '^exec .*(geheim|TOKEN$|TOKEN )' <(grep -v -- '-e STEP_TOKEN' "$BATS_TEST_TMPDIR/docker.log")
}

@test "revoke: serial in hex, 0x hex and decimal; anything else is refused" {
    fake_docker
    while read -r given expected; do
        : > "$BATS_TEST_TMPDIR/docker.log"
        run "$REPO/revocation/revoke-cert.sh" --serial "$given" --reason unspecified
        [ "$status" -eq 0 ]
        grep -q "ca revoke $expected " "$BATS_TEST_TMPDIR/docker.log" || { echo "$given"; false; }
    done <<'EOF'
123456789abcdef 81985529216486895
0x10 16
0010 10
CF79F8252E11B1193A224F704D0AE30B 275783496030641716991126270987719074571
EOF
    : > "$BATS_TEST_TMPDIR/docker.log"
    run "$REPO/revocation/revoke-cert.sh" --serial "12 34" --reason unspecified
    [ "$status" -eq 1 ]
    run ! grep -q "ca revoke" "$BATS_TEST_TMPDIR/docker.log"
}

@test "revoke: without password file and terminal it fails instead of hanging" {
    fake_docker
    unset STEP_CA_PROVISIONER_PASSWORD_FILE
    run timeout 20 "$REPO/revocation/revoke-cert.sh" --serial 0xAB --reason unspecified < /dev/null
    [ "$status" -eq 1 ]
    [[ "$output" == *STEP_CA_PROVISIONER_PASSWORD_FILE* ]]
}

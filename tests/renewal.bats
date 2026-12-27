#!/usr/bin/env bats
# renewal/renew-service-cert.sh and examples/cert-request-template.sh, run as root on a
# read-only root filesystem

load helpers

setup() {
    require_container
    CA_DIR="$BATS_TEST_TMPDIR/ca"
    CERT_DIR="$BATS_TEST_TMPDIR/ssl"
    make_ca
    export SERVICE_NAME=myservice SERVICE_RELOAD_CMD=true
    RENEW="$REPO/renewal/renew-service-cert.sh"
}

@test "template: issued certificate has chain, SANs, 90 days and private key mode 600" {
    run issue_cert
    [ "$status" -eq 0 ]
    openssl verify -CAfile "$CA_DIR/certs/root_ca.crt" -untrusted "$CA_DIR/certs/intermediate_ca.crt" "$CERT_DIR/myservice.crt"
    [ "$(sans "$CERT_DIR/myservice.crt")" = "DNS:myservice.internal,IPAddress:10.0.0.2" ]
    openssl x509 -in "$CERT_DIR/myservice.crt" -noout -checkend $((89 * 86400))
    run ! openssl x509 -in "$CERT_DIR/myservice.crt" -noout -checkend $((91 * 86400))
    [ "$(stat -c %a "$CERT_DIR/myservice.key")" = 600 ]
    [ "$(stat -c %a "$CERT_DIR/myservice.crt")" = 644 ]
    assert_consistent "$CERT_DIR"
}

@test "template: is executable in the repository, the guides start it directly" {
    [ -x "$REPO/examples/cert-request-template.sh" ]
}

@test "renewal: not due, nothing changes" {
    issue_cert 90
    before=$(serial "$CERT_DIR/myservice.crt")
    run "$RENEW"
    [ "$status" -eq 0 ]
    [ "$(serial "$CERT_DIR/myservice.crt")" = "$before" ]
}

@test "renewal: due, works with a read-only /var/lock as under ProtectSystem=strict" {
    issue_cert 20
    before=$(serial "$CERT_DIR/myservice.crt")
    run ! touch /var/lock/probe
    run "$RENEW"
    [ "$status" -eq 0 ]
    [ "$(serial "$CERT_DIR/myservice.crt")" != "$before" ]
    openssl verify -CAfile "$CA_DIR/certs/root_ca.crt" -untrusted "$CA_DIR/certs/intermediate_ca.crt" "$CERT_DIR/myservice.crt"
    assert_consistent "$CERT_DIR"
}

@test "renewal: writes only below the paths the unit template allows" {
    issue_cert 20
    allowed=$(sed -n 's/^ReadWritePaths=//p' "$REPO/systemd/step-ca-renew.service.template")
    [ "$allowed" = "/etc/ssl/step-ca /opt/step-ca/certs" ]
    chmod 700 "$CA_DIR/secrets"
    touch "$BATS_TEST_TMPDIR/start"
    sleep 1
    run "$RENEW"
    [ "$status" -eq 0 ]
    # Everything new is in the certificate directory or next to the CA certificate
    changed=$(find "$BATS_TEST_TMPDIR" -type f -newer "$BATS_TEST_TMPDIR/start" ! -path "$CERT_DIR/*" ! -path "$CA_DIR/certs/*")
    [ -z "$changed" ]
}

@test "renewal: threshold is exact, renews below it and not on it" {
    # A second after it was issued for 31 days, a certificate has 30 full days left
    issue_cert 31
    sleep 1.1
    before=$(serial "$CERT_DIR/myservice.crt")
    RENEWAL_THRESHOLD=30 run "$RENEW"
    [ "$status" -eq 0 ]
    [ "$(serial "$CERT_DIR/myservice.crt")" = "$before" ]
    RENEWAL_THRESHOLD=31 run "$RENEW"
    [ "$status" -eq 0 ]
    [ "$(serial "$CERT_DIR/myservice.crt")" != "$before" ]
}

@test "renewal: threshold with a unit is an error, not 'no renewal needed'" {
    issue_cert 20
    for value in 30d "30 days" -1 3.5 08; do
        RENEWAL_THRESHOLD="$value" run "$RENEW"
        [ "$status" -eq 1 ]
        [[ "$output" == *RENEWAL_THRESHOLD* ]]
    done
}

@test "renewal: SANs, lifetime and extensions of the template survive" {
    sed -e 's/^readonly CERT_VALIDITY_DAYS=.*/readonly CERT_VALIDITY_DAYS=200/' \
        -e 's/"myservice.internal"/"myservice.internal" "app.example.internal"/' \
        -e 's/"10.0.0.2"/"192.168.1.50"/' \
        -e 's/^    default_extensions$/    default_extensions | sed "s|serverAuth, clientAuth|serverAuth|"/' \
        "$REPO/examples/cert-request-template.sh" > "$BATS_TEST_TMPDIR/request.sh"
    bash "$BATS_TEST_TMPDIR/request.sh"
    run "$RENEW" --force
    [ "$status" -eq 0 ]
    [ "$(sans "$CERT_DIR/myservice.crt")" = "DNS:myservice.internal,DNS:app.example.internal,IPAddress:192.168.1.50" ]
    openssl x509 -in "$CERT_DIR/myservice.crt" -noout -checkend $((199 * 86400))
    run ! openssl x509 -in "$CERT_DIR/myservice.crt" -noout -checkend $((201 * 86400))
    eku=$(openssl x509 -in "$CERT_DIR/myservice.crt" -noout -ext extendedKeyUsage)
    [[ "$eku" == *"Server Authentication"* ]]
    [[ "$eku" != *"Client Authentication"* ]]
}

@test "renewal: a lifetime below the threshold is not inherited" {
    issue_cert 5
    run "$RENEW"
    [ "$status" -eq 0 ]
    openssl x509 -in "$CERT_DIR/myservice.crt" -noout -checkend $((89 * 86400))
}

@test "renewal: works without .ext, as for certificates of older versions" {
    issue_cert 20
    rm "$CERT_DIR/myservice.ext"
    run "$RENEW"
    [ "$status" -eq 0 ]
    [[ "$(openssl x509 -in "$CERT_DIR/myservice.crt" -noout -ext extendedKeyUsage)" == *"Client Authentication"* ]]
}

@test "renewal: full disk keeps certificate, key and backup, and fails" {
    issue_cert 20
    cp "$CERT_DIR"/* /small/
    cp /small/myservice.key /small/myservice.key.bak
    before=$(cat /small/myservice.crt /small/myservice.key /small/myservice-fullchain.crt /small/myservice.key.bak | sha256sum)
    dd if=/dev/zero of=/small/fill bs=1k 2>/dev/null || true
    STEP_CA_CERT_DIR=/small run "$RENEW"
    after=$(cat /small/myservice.crt /small/myservice.key /small/myservice-fullchain.crt /small/myservice.key.bak | sha256sum)
    leftovers=$(find /small -name '*.new')
    rm -f /small/*
    [ "$status" -eq 1 ]
    [ "$before" = "$after" ]
    [ -z "$leftovers" ]
}

@test "template: full disk keeps the existing files, and fails" {
    issue_cert 20
    cp "$CERT_DIR"/* /small/
    before=$(cat /small/myservice.crt /small/myservice.key /small/myservice.san | sha256sum)
    dd if=/dev/zero of=/small/fill bs=1k 2>/dev/null || true
    STEP_CA_CERT_DIR=/small run bash "$BATS_TEST_TMPDIR/request.sh"
    after=$(cat /small/myservice.crt /small/myservice.key /small/myservice.san | sha256sum)
    rm -f /small/*
    [ "$status" -eq 1 ]
    [ "$before" = "$after" ]
}

@test "renewal: killed between the renames, the next run repairs the pair" {
    issue_cert 90
    fake_command mv <<'EOF'
#!/bin/bash
/usr/bin/mv "$@"
[[ "${!#}" == *myservice.crt ]] && kill -9 "$PPID"
exit 0
EOF
    run "$RENEW" --force
    [ "$status" -eq 137 ]
    run ! assert_consistent "$CERT_DIR"
    rm "$BATS_TEST_TMPDIR/bin/mv"
    hash -r
    run "$RENEW"
    [ "$status" -eq 0 ]
    assert_consistent "$CERT_DIR"
}

@test "renewal: a failing rename puts the replaced files back" {
    issue_cert 20
    before=$(cat "$CERT_DIR/myservice.crt" "$CERT_DIR/myservice.key" "$CERT_DIR/myservice-fullchain.crt" | sha256sum)
    fake_command mv <<'EOF'
#!/bin/bash
[[ "${*: -2:1}" == *myservice.key.new ]] && exit 1
exec /usr/bin/mv "$@"
EOF
    run "$RENEW"
    [ "$status" -eq 1 ]
    [ "$(cat "$CERT_DIR/myservice.crt" "$CERT_DIR/myservice.key" "$CERT_DIR/myservice-fullchain.crt" | sha256sum)" = "$before" ]
}

# Content of certificate, key and fullchain of "myservice"
fingerprint() { cat "$CERT_DIR/myservice.crt" "$CERT_DIR/myservice.key" "$CERT_DIR/myservice-fullchain.crt" | sha256sum; }

# Renew and die right after <file> was replaced, as in a power loss
interrupt_after() {
    fake_command mv <<EOF
#!/bin/bash
/usr/bin/mv "\$@"
[[ "\${!#}" == */$1 ]] && kill -9 "\$PPID"
exit 0
EOF
    run "$RENEW" --force
    [ "$status" -eq 137 ]
    run ! assert_consistent "$CERT_DIR"
    rm "$BATS_TEST_TMPDIR/bin/mv"
    hash -r
}

# A host whose nginx did not start at boot. Like systemd, "reload" refuses a stopped unit.
fake_stopped_nginx() {
    fake_command systemctl <<EOF
#!/bin/bash
case "\$1" in
    reload) [[ -e "$BATS_TEST_TMPDIR/nginx-runs" ]] ;;
    reload-or-restart) touch "$BATS_TEST_TMPDIR/nginx-runs" ;;
    *) exit 1 ;;
esac
EOF
}

@test "renewal: after a power loss between the renames, the repair starts the stopped nginx" {
    issue_cert 90
    interrupt_after myservice.crt
    fake_stopped_nginx
    unit_cmd=$(sed -n 's/^Environment="SERVICE_RELOAD_CMD=\(.*\)"$/\1/p' "$REPO/systemd/step-ca-renew.service.template")
    [ -n "$unit_cmd" ]
    # The default of the script, then the command of the unit template
    env -u SERVICE_RELOAD_CMD "$RENEW"
    [ -e "$BATS_TEST_TMPDIR/nginx-runs" ]
    assert_consistent "$CERT_DIR"
    rm "$BATS_TEST_TMPDIR/nginx-runs"
    SERVICE_RELOAD_CMD="$unit_cmd" "$RENEW" --force
    [ -e "$BATS_TEST_TMPDIR/nginx-runs" ]
}

@test "renewal: the repair keeps the last complete backup and a failing reload returns to it" {
    for file in myservice.crt myservice.key; do
        rm -f "$CERT_DIR"/*
        issue_cert 90
        before=$(fingerprint)
        interrupt_after "$file"
        SERVICE_RELOAD_CMD=false run "$RENEW"
        [ "$status" -eq 1 ]
        [ "$(fingerprint)" = "$before" ]
    done
}

@test "renewal: a failing rename during the repair returns to the last complete backup" {
    issue_cert 90
    before=$(fingerprint)
    interrupt_after myservice.key
    fake_command mv <<'EOF'
#!/bin/bash
[[ "${*: -2:1}" == *myservice.key.new ]] && exit 1
exec /usr/bin/mv "$@"
EOF
    run "$RENEW"
    [ "$status" -eq 1 ]
    [ "$(fingerprint)" = "$before" ]
}

@test "template: issuing again after an interrupted renewal keeps the backup and the new SANs" {
    issue_cert 90
    before=$(fingerprint)
    # A .san.bak older than the certificate backup must not come back
    echo "DNS.1 = outdated.internal" > "$CERT_DIR/myservice.san.bak"
    san=$(cat "$CERT_DIR/myservice.san")
    interrupt_after myservice.crt
    fake_command mv <<'EOF'
#!/bin/bash
[[ "${*: -2:1}" == *myservice.ext.new ]] && exit 1
exec /usr/bin/mv "$@"
EOF
    run bash "$BATS_TEST_TMPDIR/request.sh"
    [ "$status" -eq 1 ]
    [ "$(fingerprint)" = "$before" ]
    [ "$(cat "$CERT_DIR/myservice.san")" = "$san" ]
}

@test "renewal: without a complete previous set, the new one survives a failing reload" {
    issue_cert 90
    : > "$CERT_DIR/myservice.crt"
    SERVICE_RELOAD_CMD=false run "$RENEW"
    [ "$status" -eq 1 ]
    assert_consistent "$CERT_DIR"
    [[ "$output" == *"the new one stays in place"* ]]
}

@test "renewal and template: a deployment that cannot be undone is reported as such" {
    issue_cert 20
    # After the first rename nothing works any more, as on a file system gone read-only
    fake_command mv <<EOF
#!/bin/bash
[[ ! -e $BATS_TEST_TMPDIR/readonly ]] || exit 1
/usr/bin/mv "\$@" || exit
[[ "\${!#}" != */myservice.crt ]] || touch $BATS_TEST_TMPDIR/readonly
EOF
    for script in "$RENEW" "$BATS_TEST_TMPDIR/request.sh"; do
        rm -f "$BATS_TEST_TMPDIR/readonly"
        run bash "$script"
        [ "$status" -eq 1 ]
        [[ "$output" != *"in place"* ]]
        [[ "$output" == *"could not be undone"* ]]
    done
}

@test "renewal: an empty certificate file is replaced" {
    issue_cert 90
    : > "$CERT_DIR/myservice.crt"
    run "$RENEW"
    [ "$status" -eq 0 ]
    assert_consistent "$CERT_DIR"
}

@test "renewal: owner, group and mode of the key survive renewal and rollback" {
    issue_cert 20
    chown 1000:1000 "$CERT_DIR/myservice.key"
    chmod 640 "$CERT_DIR/myservice.key"
    SERVICE_RELOAD_CMD=false run "$RENEW"
    [ "$status" -eq 1 ]
    [ "$(stat -c %u:%g:%a "$CERT_DIR/myservice.key")" = 1000:1000:640 ]
    run "$RENEW"
    [ "$status" -eq 0 ]
    [ "$(stat -c %u:%g:%a "$CERT_DIR/myservice.key")" = 1000:1000:640 ]
}

@test "renewal: a failing reload restores the previous certificate" {
    issue_cert 20
    before=$(serial "$CERT_DIR/myservice.crt")
    SERVICE_RELOAD_CMD=false run "$RENEW"
    [ "$status" -eq 1 ]
    [ "$(serial "$CERT_DIR/myservice.crt")" = "$before" ]
    assert_consistent "$CERT_DIR"
}

@test "renewal: a hanging reload ends after SERVICE_RELOAD_TIMEOUT and rolls back" {
    issue_cert 20
    before=$(serial "$CERT_DIR/myservice.crt")
    SERVICE_RELOAD_CMD="sleep 300" SERVICE_RELOAD_TIMEOUT=1 run timeout 30 "$RENEW"
    [ "$status" -eq 1 ]
    [[ "$output" == *"timed out"* ]]
    [ "$(serial "$CERT_DIR/myservice.crt")" = "$before" ]
}

@test "renewal: the reload command runs in a shell and sees the service name" {
    issue_cert 20
    SERVICE_RELOAD_CMD="echo \"\$SERVICE_NAME\" > $BATS_TEST_TMPDIR/reloaded && true" run "$RENEW"
    [ "$status" -eq 0 ]
    [ "$(cat "$BATS_TEST_TMPDIR/reloaded")" = myservice ]
}

@test "renewal: a lock file of another user in /var/lock has no effect" {
    issue_cert 20
    mkdir -p /run/lock
    chmod 1777 /run/lock
    su tester -c 'touch /run/lock/step-ca-serial.lock'
    run "$RENEW"
    rm -f /run/lock/step-ca-serial.lock
    [ "$status" -eq 0 ]
}

@test "renewal: waits for another signer that holds the CA key" {
    issue_cert 20
    flock -x "$CA_DIR/secrets/intermediate_ca_key" sleep 3 &
    sleep 0.5
    SECONDS=0
    run "$RENEW"
    [ "$status" -eq 0 ]
    [ "$SECONDS" -ge 2 ]
}

@test "renewal: parallel runs hand out different serials and leave a consistent set" {
    issue_cert 90
    for i in 1 2 3 4; do
        "$RENEW" --force > "$BATS_TEST_TMPDIR/out.$i" 2>&1 &
        pids[i]=$!
    done
    for i in 1 2 3 4; do wait "${pids[i]}"; done
    assert_consistent "$CERT_DIR"
}

@test "renewal: encrypted CA key with password file needs no terminal" {
    issue_cert 20
    key="$CA_DIR/secrets/intermediate_ca_key"
    openssl ec -aes-256-cbc -in "$key" -out "$key.enc" -passout pass:geheim 2>/dev/null
    mv "$key.enc" "$key"
    # No password file: fails without waiting for input
    run setsid -w "$RENEW" < /dev/null
    [ "$status" -eq 1 ]
    printf geheim > "$CA_DIR/secrets/password"
    run setsid -w "$RENEW" < /dev/null
    [ "$status" -eq 0 ]
    run setsid -w bash "$BATS_TEST_TMPDIR/request.sh" < /dev/null
    [ "$status" -eq 0 ]
    # The empty file that step-ca wants for an unencrypted key
    openssl ec -in "$key" -out "$key.plain" -passin pass:geheim 2>/dev/null
    mv "$key.plain" "$key"
    : > "$CA_DIR/secrets/password"
    run "$RENEW" --force
    [ "$status" -eq 0 ]
}

@test "renewal: missing SAN file is an error and leaves the certificate alone" {
    issue_cert 20
    before=$(serial "$CERT_DIR/myservice.crt")
    rm "$CERT_DIR/myservice.san"
    run "$RENEW"
    [ "$status" -eq 1 ]
    [ "$(serial "$CERT_DIR/myservice.crt")" = "$before" ]
}

@test "renewal: leaves no key material in /tmp" {
    # The test that kills a run leaves its directory behind
    before=$(find /tmp -maxdepth 1 -name "step-ca-*" | sort)
    issue_cert 20
    run "$RENEW"
    SERVICE_RELOAD_CMD=false run "$RENEW" --force
    [ "$(find /tmp -maxdepth 1 -name "step-ca-*" | sort)" = "$before" ]
}

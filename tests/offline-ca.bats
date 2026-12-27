#!/usr/bin/env bats
# The scripts in scripts/, run as an unprivileged user with the real step and gpg. The
# container has no network, so the air-gap check passes as on an offline machine.

load helpers

setup() {
    require_container
    HOME_DIR="/home/tester/$BATS_TEST_NUMBER"
    USB="$HOME_DIR/usb"
    KEYS="$HOME_DIR/keys"
    BIN="$HOME_DIR/bin"
    mkdir -p "$USB" "$KEYS" "$BIN"
    # gpg without a terminal: takes the passphrase from the environment
    cat > "$BIN/gpg" <<'EOF'
#!/bin/bash
args=()
while [[ $# -gt 0 ]]; do
    if [[ "$1" == --pinentry-mode ]]; then shift 2; else args+=("$1"); shift; fi
done
exec /usr/bin/gpg --batch --pinentry-mode loopback --passphrase "${TEST_PASSPHRASE:-geheim}" "${args[@]}"
EOF
    chmod 755 "$BIN/gpg"
    chown -R tester:tester "$HOME_DIR"
}

# Run a command as tester with $BIN first in PATH. ENTER answers the prompt.
as_tester() {
    sudo -u tester env HOME="$HOME_DIR" PATH="$BIN:/usr/bin:/bin" "$@" <<< ""
}

fake() { # <name>, script from stdin
    cat > "$BIN/$1"
    chmod 755 "$BIN/$1"
}

create_root() { as_tester "$@" bash "$REPO/scripts/create-root-ca.sh"; }
sign() { as_tester "USB_MOUNT=$USB" "$@" bash "$REPO/scripts/sign-intermediate-ca.sh"; }

# Root CA in $KEYS, its certificate and a CSR on $USB
prepare_signing() {
    create_root
    cp "$HOME_DIR"/.ca-creation-*/root_ca.key.gpg "$KEYS/"
    cp "$HOME_DIR"/.ca-creation-*/root_ca.crt "$USB/"
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$HOME_DIR/inter.key" \
        -out "$USB/intermediate_ca.csr" -subj "/CN=Test Intermediate" 2>/dev/null
    chown -R tester:tester "$HOME_DIR"
}

no_plain_key_left() {
    ! grep -rlE -- '-----BEGIN (EC )?(RSA )?PRIVATE KEY-----' "$HOME_DIR"/.ca-*
}

# --- create-root-ca.sh ---------------------------------------------------------

@test "create-root-ca: certificate, encrypted key, valid checksums, no plain key file" {
    run create_root
    [ "$status" -eq 0 ]
    cd "$HOME_DIR"/.ca-creation-*
    [[ "$(openssl x509 -in root_ca.crt -noout -text)" == *"secp384r1"* ]]
    sha256sum -c checksums.sha256
    [ ! -e root_ca.key ]
    no_plain_key_left
}

@test "create-root-ca: RSA works" {
    run create_root CA_KEY_TYPE=RSA
    [ "$status" -eq 0 ]
    [[ "$(openssl x509 -in "$HOME_DIR"/.ca-creation-*/root_ca.crt -noout -text)" == *"(4096 bit)"* ]]
}

@test "create-root-ca: a failing shred is an error and names the file" {
    fake shred <<< $'#!/bin/bash\necho "shred: Input/output error" >&2\nexit 1'
    run create_root
    [ "$status" -ne 0 ]
    [[ "$output" == *"STILL ON DISK"*root_ca.key* ]]
    [[ "$output" != *"COMPLETE"* ]]
}

@test "create-root-ca: works without sha256sum" {
    # Everything from /usr/bin except sha256sum, plus shasum as on macOS
    for tool in /usr/bin/*; do
        [[ -e "$BIN/${tool##*/}" || "${tool##*/}" == sha256sum ]] || ln -s "$tool" "$BIN/"
    done
    fake shasum <<< $'#!/bin/bash\nshift 2\nexec /usr/bin/sha256sum "$@"'
    run sudo -u tester env HOME="$HOME_DIR" PATH="$BIN" bash "$REPO/scripts/create-root-ca.sh" <<< ""
    [ "$status" -eq 0 ]
    [ -s "$HOME_DIR"/.ca-creation-*/checksums.sha256 ]
}

@test "air-gap: any reachable network stops both scripts" {
    prepare_signing
    for tool in ping curl; do
        fake "$tool" <<< $'#!/bin/bash\nexit 0'
        run create_root
        [ "$status" -eq 1 ]
        [[ "$output" == *"NETWORK DETECTED"* ]]
        run sign "ROOT_KEY_DIR=$KEYS"
        [ "$status" -eq 1 ]
        [[ "$output" == *"NETWORK DETECTED"* ]]
        rm "$BIN/$tool"
    done
}

@test "air-gap: without ping and curl the TCP probe decides" {
    run ! command -v ping
    run ! command -v curl
    # timeout stands for the only tool the probe needs
    fake timeout <<< $'#!/bin/bash\nexit 0'
    run create_root
    [ "$status" -eq 1 ]
    [[ "$output" == *"NETWORK DETECTED"* ]]
}

@test "air-gap: with no tool to check, the script refuses to run" {
    for tool in /usr/bin/*; do
        [[ -e "$BIN/${tool##*/}" || "${tool##*/}" == timeout ]] || ln -s "$tool" "$BIN/"
    done
    run sudo -u tester env HOME="$HOME_DIR" PATH="$BIN" bash "$REPO/scripts/create-root-ca.sh" <<< ""
    [ "$status" -eq 1 ]
    [[ "$output" == *"Cannot verify the air-gap"* ]]
}

# Start a script, wait until gpg runs, send the signal to the process group
interrupt_at_gpg() { # <signal> <script> [VAR=value...]
    local signal="$1" script="$2" pid
    shift 2
    fake gpg <<EOF
#!/bin/bash
[[ "\$1" == --version ]] && { echo "gpg (test)"; exit 0; }
[[ " \$* " == *" --decrypt "* ]] && /usr/bin/gpg --batch --pinentry-mode loopback --passphrase geheim "\$@"
touch "$HOME_DIR/at-gpg"
sleep 20
EOF
    setsid sudo -u tester env HOME="$HOME_DIR" PATH="$BIN:/usr/bin:/bin" "$@" \
        bash "$script" <<< "" > "$HOME_DIR/out" 2>&1 &
    pid=$!
    for _ in $(seq 100); do [[ -e "$HOME_DIR/at-gpg" ]] && break; sleep 0.1; done
    [[ -e "$HOME_DIR/at-gpg" ]]
    pkill "-$signal" -u tester -f "$script"
    pkill "-$signal" -u tester -x sleep || true
    wait "$pid"
}

@test "create-root-ca: interrupted while the key is in plain text, the key is wiped" {
    run interrupt_at_gpg TERM "$REPO/scripts/create-root-ca.sh"
    [ "$status" -ne 0 ]
    [ ! -e "$HOME_DIR"/.ca-creation-*/root_ca.key ]
}

@test "sign-intermediate-ca: interrupted while the key is decrypted, the key is wiped" {
    prepare_signing
    run interrupt_at_gpg TERM "$REPO/scripts/sign-intermediate-ca.sh" "USB_MOUNT=$USB" "ROOT_KEY_DIR=$KEYS"
    [ "$status" -ne 0 ]
    [ ! -e "$HOME_DIR"/.ca-signing-*/root_ca.key ]
}

# --- sign-intermediate-ca.sh ---------------------------------------------------

@test "sign-intermediate-ca: key on its own drive, no warning, valid chain" {
    prepare_signing
    run sign "ROOT_KEY_DIR=$KEYS"
    [ "$status" -eq 0 ]
    [[ "$output" != *"ROOT KEY ON TRANSPORT DRIVE"* ]]
    openssl verify -CAfile "$USB/root_ca.crt" "$USB/intermediate_ca.crt"
    [[ "$(openssl x509 -in "$USB/intermediate_ca.crt" -noout -text)" == *"CA:TRUE, pathlen:0"* ]]
    [ ! -e "$USB/root_ca.key.gpg" ]
    [ ! -e "$HOME_DIR"/.ca-signing-*/root_ca.key ]
}

@test "sign-intermediate-ca: key on the transport drive still works, with a warning" {
    prepare_signing
    mv "$KEYS/root_ca.key.gpg" "$USB/"
    run sign
    [ "$status" -eq 0 ]
    [[ "$output" == *"ROOT KEY ON TRANSPORT DRIVE"* ]]
    [[ "$output" == *"ANOTHER drive"* ]]
    openssl verify -CAfile "$USB/root_ca.crt" "$USB/intermediate_ca.crt"
}

@test "sign-intermediate-ca: a failing shred is an error, nothing is copied" {
    prepare_signing
    fake shred <<< $'#!/bin/bash\nexit 1'
    run sign "ROOT_KEY_DIR=$KEYS"
    [ "$status" -ne 0 ]
    [[ "$output" == *"STILL ON DISK"*root_ca.key* ]]
    [ ! -e "$USB/intermediate_ca.crt" ]
}

@test "sign-intermediate-ca: wrong passphrase fails and leaves nothing behind" {
    prepare_signing
    run sign "ROOT_KEY_DIR=$KEYS" TEST_PASSPHRASE=falsch
    [ "$status" -ne 0 ]
    [ ! -e "$USB/intermediate_ca.crt" ]
    [ ! -e "$HOME_DIR"/.ca-signing-*/root_ca.key ]
}

@test "sign-intermediate-ca: default mount point on Linux is /mnt/usb" {
    run as_tester bash "$REPO/scripts/sign-intermediate-ca.sh"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Expected: /mnt/usb"* ]]
}

# --- generate-intermediate-csr.sh ----------------------------------------------

generate() { # <answers> [VAR=value...]
    local answers="$1"
    shift
    printf '%b' "$answers" | sudo -u tester env "STEP_CA_DIR=$HOME_DIR/step-ca" "$@" \
        bash "$REPO/scripts/generate-intermediate-csr.sh"
}

csr_matches_key() {
    [ "$(openssl req -in /tmp/intermediate_ca.csr -noout -pubkey)" = \
      "$(openssl pkey -in "$HOME_DIR/step-ca/secrets/intermediate_ca_key" -pubout)" ]
}

@test "generate-intermediate-csr: key and CSR match, also on the second run" {
    rm -f /tmp/intermediate_ca.csr
    mkdir -p "$HOME_DIR/step-ca/secrets"
    chown -R tester "$HOME_DIR/step-ca"
    run generate '\n'
    [ "$status" -eq 0 ]
    csr_matches_key
    [ "$(stat -c %u:%a "$HOME_DIR/step-ca/secrets/intermediate_ca_key")" = 1000:600 ]
    before=$(sha256sum < "$HOME_DIR/step-ca/secrets/intermediate_ca_key")
    run generate 'y\n\n'
    [ "$status" -eq 0 ]
    [ "$(sha256sum < "$HOME_DIR/step-ca/secrets/intermediate_ca_key")" != "$before" ]
    csr_matches_key
}

@test "generate-intermediate-csr: asks before replacing a key it cannot see" {
    rm -f /tmp/intermediate_ca.csr
    mkdir -p "$HOME_DIR/step-ca/secrets"
    echo OLD > "$HOME_DIR/step-ca/secrets/intermediate_ca_key"
    chown -R root:root "$HOME_DIR/step-ca/secrets"
    chmod 700 "$HOME_DIR/step-ca/secrets"
    run generate '\n\n'
    [ "$status" -eq 1 ]
    [[ "$output" == *"already exists"* ]]
    [ "$(cat "$HOME_DIR/step-ca/secrets/intermediate_ca_key")" = OLD ]
}

@test "generate-intermediate-csr: a CSR of another user leaves the key unchanged" {
    mkdir -p "$HOME_DIR/step-ca/secrets"
    echo OLD > "$HOME_DIR/step-ca/secrets/intermediate_ca_key"
    chown -R tester "$HOME_DIR/step-ca"
    rm -f /tmp/intermediate_ca.csr
    touch /tmp/intermediate_ca.csr
    run generate 'y\n\n'
    rm -f /tmp/intermediate_ca.csr
    [ "$status" -eq 1 ]
    [ "$(cat "$HOME_DIR/step-ca/secrets/intermediate_ca_key")" = OLD ]
    [ ! -e "$HOME_DIR/step-ca/secrets/intermediate_ca_key.new" ]
}

@test "generate-intermediate-csr: umlauts in the name survive" {
    rm -f /tmp/intermediate_ca.csr
    mkdir -p "$HOME_DIR/step-ca/secrets"
    run generate '\n' "INTERMEDIATE_O=Müller GmbH"
    [ "$status" -eq 0 ]
    [[ "$(openssl req -in /tmp/intermediate_ca.csr -noout -subject -nameopt utf8)" == *"Müller GmbH"* ]]
}

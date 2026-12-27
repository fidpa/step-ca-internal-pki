#!/usr/bin/env bats
# Scripts and commands that exist only as code blocks in the documentation, taken from
# there and run with /opt redirected into a test directory

load helpers

setup() {
    require_container
    OPT="$BATS_TEST_TMPDIR/opt"
    LOCAL="$OPT/backups/step-ca"
    REMOTE="$BATS_TEST_TMPDIR/remote"
    chmod 755 "$BATS_TEST_TMPDIR"
    mkdir -p "$OPT/step-ca"/{secrets,config,db,certs} "$REMOTE"
    echo CA-KEY > "$OPT/step-ca/secrets/intermediate_ca_key"
    chmod 600 "$OPT/step-ca/secrets/intermediate_ca_key"
}

# Print the first code block of docs/BACKUP.md that contains <text>
code_block() {
    awk -v text="$1" '
        /^ *```/ { if (inside) { if (index(block, text)) { printf "%s", block; exit } inside = 0 }
                   else { inside = 1; block = "" } next }
        inside { block = block $0 "\n" }' "$REPO/docs/BACKUP.md"
}

run_backup() {
    code_block 'RETENTION_DAYS=30' | sed "s#\"/opt/#\"$OPT/#" > "$BATS_TEST_TMPDIR/backup.sh"
    grep -q "$OPT/step-ca" "$BATS_TEST_TMPDIR/backup.sh" || return 99
    bash -c "umask 022; exec bash '$BATS_TEST_TMPDIR/backup.sh'"
}

run_offsite() {
    code_block 'REMOTE_HOST=' | sed -n "/<< 'EOF'/,/^EOF/{//!p}" |
        sed -e "s#\"/opt/#\"$OPT/#" -e "s#^REMOTE_PATH=.*#REMOTE_PATH=\"$REMOTE\"#" > "$BATS_TEST_TMPDIR/offsite.sh"
    grep -q "$REMOTE" "$BATS_TEST_TMPDIR/offsite.sh" || return 99
    # ssh runs the command here instead of on another host
    fake_command ssh <<'EOF'
#!/bin/bash
while [[ "$1" == -* ]]; do shift 2; done
shift
exec bash -c "$*"
EOF
    bash "$BATS_TEST_TMPDIR/offsite.sh"
}

@test "BACKUP.md: backup is readable for root only, even with umask 022" {
    run run_backup
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$LOCAL")" = 700 ]
    [ -z "$(find "$LOCAL" -type f -perm /077)" ]
    run ! sudo -u tester cat "$LOCAL/latest.tar.gz"
}

@test "BACKUP.md: latest.tar.gz and the checksum point to the new archive" {
    run_backup
    [ "$(tar xzOf "$LOCAL/latest.tar.gz" secrets/intermediate_ca_key)" = CA-KEY ]
    cd "$LOCAL"
    sha256sum -c "$(basename "$(readlink latest.tar.gz)" .tar.gz).sha256"
}

@test "BACKUP.md: without the CA key the backup fails and leaves nothing behind" {
    rm "$OPT/step-ca/secrets/intermediate_ca_key"
    run run_backup
    [ "$status" -ne 0 ]
    [ "$status" -ne 99 ]
    [ -z "$(ls "$LOCAL")" ]
}

@test "BACKUP.md: offsite sync copies, and keeps the copies if the local directory is empty" {
    run_backup
    run run_offsite
    [ "$status" -eq 0 ]
    [ "$(find "$REMOTE" -name '*.tar.gz' | wc -l)" -eq 1 ]
    rm "$LOCAL"/*
    run run_offsite
    [ "$status" -eq 1 ]
    [ "$(find "$REMOTE" -name '*.tar.gz' | wc -l)" -eq 1 ]
}

@test "BACKUP.md: a damaged local archive does not replace the offsite copy" {
    run_backup
    run_offsite
    before=$(cat "$REMOTE"/*.tar.gz | sha256sum)
    echo damaged > "$(readlink -f "$LOCAL/latest.tar.gz")"
    run run_offsite
    [ "$status" -eq 0 ]
    [ "$(cat "$REMOTE"/*.tar.gz | sha256sum)" = "$before" ]
}

@test "BACKUP.md: offsite sync removes copies after 90 days" {
    run_backup
    touch -d '91 days ago' "$REMOTE/step-ca-backup-old.tar.gz"
    touch -d '60 days ago' "$REMOTE/step-ca-backup-kept.tar.gz"
    run run_offsite
    [ "$status" -eq 0 ]
    [ ! -e "$REMOTE/step-ca-backup-old.tar.gz" ]
    [ -e "$REMOTE/step-ca-backup-kept.tar.gz" ]
}

@test "BACKUP.md: the paper backup can be read back" {
    cd "$BATS_TEST_TMPDIR"
    head -c 3000 /dev/urandom > key
    GNUPGHOME="$BATS_TEST_TMPDIR/gnupg"
    export GNUPGHOME
    mkdir -m 700 "$GNUPGHOME"
    gpg --batch --pinentry-mode loopback --passphrase geheim --symmetric --output root_ca_key.pem.gpg key
    cp root_ca_key.pem.gpg original.gpg
    # A QR code stands for a copy of the text; zbarimg adds a line break
    fake_command qrencode <<< $'#!/bin/bash\ncp "$4" "$2"'
    fake_command zbarimg <<< $'#!/bin/bash\ncat "${!#}"\necho'
    code_block 'qr-part-' > create.sh
    bash create.sh
    [ "$(find . -name 'qr-part-*.png' | wc -l)" -ge 2 ]
    rm root_ca_key.pem.gpg paper-backup.txt
    code_block 'zbarimg' | grep -v 'gpg --decrypt' > restore.sh
    bash restore.sh
    cmp root_ca_key.pem.gpg original.gpg
}

@test "CLIENT_TRUST.md: the chain check of the guide accepts a service certificate" {
    CA_DIR="$BATS_TEST_TMPDIR/ca"
    CERT_DIR="$BATS_TEST_TMPDIR/ssl"
    make_ca
    issue_cert > /dev/null
    command=$(grep -m1 '^openssl verify -CAfile /path/to/root_ca.crt' "$REPO/docs/CLIENT_TRUST.md")
    command=${command//\/path\/to\/root_ca.crt/$CA_DIR/certs/root_ca.crt}
    command=${command//\/tmp\/intermediate_ca.crt/$CA_DIR/certs/intermediate_ca.crt}
    command=${command//\/tmp\/service.crt/$CERT_DIR/myservice.crt}
    run bash -c "$command"
    [ "$status" -eq 0 ]
}

@test "NGINX_TLS.md: the TLS statistics count versions and ciphers" {
    echo '1.2.3.4 - - [x] "GET / HTTP/1.1" 200 1 "-" "curl" TLS=TLSv1.3/TLS_AES_256_GCM_SHA384' > "$BATS_TEST_TMPDIR/access.log"
    grep "^awk '{print \$NF}'" "$REPO/docs/NGINX_TLS.md" |
        sed "s#/var/log/nginx/access.log#$BATS_TEST_TMPDIR/access.log#" > "$BATS_TEST_TMPDIR/stats.sh"
    run bash "$BATS_TEST_TMPDIR/stats.sh"
    [ "${#lines[@]}" -eq 2 ]
    [[ "${lines[0]}" == *"1 TLS=TLSv1.3" ]]
    [[ "${lines[1]}" == *"1 TLS_AES_256_GCM_SHA384" ]]
}

@test "generic/README.md: the key check accepts a matching pair" {
    CA_DIR="$BATS_TEST_TMPDIR/ca"
    CERT_DIR="$BATS_TEST_TMPDIR/ssl"
    make_ca
    issue_cert > /dev/null
    grep '/etc/ssl/step-ca/myservice\..* | sha256sum$' "$REPO/examples/generic/README.md" |
        sed -e "s#/etc/ssl/step-ca#$CERT_DIR#" -e 's/^sudo //' > "$BATS_TEST_TMPDIR/check.sh"
    run bash "$BATS_TEST_TMPDIR/check.sh"
    [ "${#lines[@]}" -eq 2 ]
    [ "${lines[0]}" = "${lines[1]}" ]
    [ "${lines[0]%% *}" != "$(sha256sum < /dev/null | cut -d' ' -f1)" ]
}

@test "SETUP.md: does not write a .san file over the one of the template" {
    run ! grep -nE '(>|tee) */etc/ssl/step-ca/[a-z]+\.san' "$REPO/docs/SETUP.md"
}

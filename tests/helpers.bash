# Helpers for the bats files. Run them through tests/run.sh, not on your own machine.
# shellcheck shell=bash

bats_require_minimum_version 1.5.0

REPO="${REPO:-/repo}"

# Refuse to run outside the test container: several tests need root, and one fills a disk
require_container() {
    [[ -f /.dockerenv && -d /small ]] || {
        echo "Run the tests through tests/run.sh" >&2
        return 1
    }
}

# Create a root and an intermediate CA in $CA_DIR and an empty $CERT_DIR
make_ca() {
    export STEP_CA_HOME="$CA_DIR" STEP_CA_CERT_DIR="$CERT_DIR"
    mkdir -p "$CA_DIR/certs" "$CA_DIR/secrets" "$CERT_DIR"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
        -keyout "$CA_DIR/root.key" -out "$CA_DIR/certs/root_ca.crt" \
        -days 3650 -subj "/CN=Test Root" 2>/dev/null
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
        -keyout "$CA_DIR/secrets/intermediate_ca_key" -out "$CA_DIR/inter.csr" \
        -subj "/CN=Test Intermediate" 2>/dev/null
    printf 'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\nsubjectKeyIdentifier=hash\n' \
        > "$CA_DIR/inter.ext"
    openssl x509 -req -in "$CA_DIR/inter.csr" -CA "$CA_DIR/certs/root_ca.crt" \
        -CAkey "$CA_DIR/root.key" -CAcreateserial -days 1800 -extfile "$CA_DIR/inter.ext" \
        -out "$CA_DIR/certs/intermediate_ca.crt" 2>/dev/null
}

# Issue the certificate of "myservice" with the template, with <days> left (default 90)
issue_cert() {
    local days="${1:-90}"
    sed "s/^readonly CERT_VALIDITY_DAYS=.*/readonly CERT_VALIDITY_DAYS=$days/" \
        "$REPO/examples/cert-request-template.sh" > "$BATS_TEST_TMPDIR/request.sh"
    bash "$BATS_TEST_TMPDIR/request.sh"
}

serial() { openssl x509 -in "$1" -noout -serial; }
sans() { openssl x509 -in "$1" -noout -ext subjectAltName | tail -n +2 | tr -d ' '; }
cert_pubkey() { openssl x509 -in "$1" -noout -pubkey || echo "no certificate"; }
key_pubkey() { openssl pkey -in "$1" -pubout || echo "no key"; }

# Certificate, key and fullchain of "myservice" in <dir> belong together
assert_consistent() {
    [ "$(cert_pubkey "$1/myservice.crt")" = "$(key_pubkey "$1/myservice.key")" ] || return 1
    [ -n "$(serial "$1/myservice.crt")" ] || return 1
    [ "$(serial "$1/myservice.crt")" = "$(serial "$1/myservice-fullchain.crt")" ] || return 1
}

# Put an executable <name> with the script from stdin first in PATH
fake_command() {
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    cat > "$BATS_TEST_TMPDIR/bin/$1"
    chmod 755 "$BATS_TEST_TMPDIR/bin/$1"
    case ":$PATH:" in
        *":$BATS_TEST_TMPDIR/bin:"*) ;;
        *) export PATH="$BATS_TEST_TMPDIR/bin:$PATH" ;;
    esac
}

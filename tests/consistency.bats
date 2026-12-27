#!/usr/bin/env bats
# Things that are written down in more than one place and have to agree

load helpers

shared_block() { sed -n '/^# --- BEGIN shared block/,/^# --- END shared block/p' "$1"; }

@test "renewal script and template share deployment code and default extensions" {
    block=$(shared_block "$REPO/renewal/renew-service-cert.sh")
    [ "$(wc -l <<< "$block")" -gt 50 ]
    [ "$block" = "$(shared_block "$REPO/examples/cert-request-template.sh")" ]
}

@test "the air-gap check is the same in both offline scripts" {
    check() { sed -n '/^network_reachable() {/,/^}/p' "$1"; }
    [ -n "$(check "$REPO/scripts/create-root-ca.sh")" ]
    [ "$(check "$REPO/scripts/create-root-ca.sh")" = "$(check "$REPO/scripts/sign-intermediate-ca.sh")" ]
}

@test "alert thresholds in monitoring/README.md match the rules" {
    while read -r alert days; do
        grep -q "^| \`$alert\` | <$days day" "$REPO/monitoring/README.md" || { echo "$alert $days"; false; }
    done < <(awk '/- alert:/ { alert = $3 } /expr: step_ca_cert_days_remaining/ { print alert, $NF }' "$REPO/monitoring/prometheus-rules.yml")
    [ "$(grep -c '^| `StepCA' "$REPO/monitoring/README.md")" -eq "$(grep -c -- '- alert:' "$REPO/monitoring/prometheus-rules.yml")" ]
}

@test "dashboard panels in monitoring/README.md exist" {
    panels=$(sed -n '/^\*\*Panels:\*\*/,/^---/s/^- \([^.]*\).*/\1/p' "$REPO/monitoring/README.md")
    [ "$(wc -l <<< "$panels")" -ge 4 ]
    while read -r panel; do
        grep -qF "\"title\": \"$panel\"" "$REPO/monitoring/grafana-dashboard.json" || { echo "$panel"; false; }
    done <<< "$panels"
}

@test "every service that a timer or OnFailure starts has a time limit and a notification" {
    for unit in "$REPO/systemd/step-ca-renew.service.template" "$REPO/systemd/check-time-sync.service"; do
        grep -q '^OnFailure=step-ca-failure-notify@%N.service$' "$unit"
        grep -q '^TimeoutStartSec=' "$unit"
    done
    [ -f "$REPO/systemd/step-ca-failure-notify@.service.template" ]
    grep -q '^TimeoutStartSec=' "$REPO/systemd/step-ca-failure-notify@.service.template"
}

@test "no unit, guide or default reloads a service with a command that fails if it is stopped" {
    run ! grep -rnE 'SERVICE_RELOAD_CMD.*systemctl reload ' "$REPO" --include='*.md' --include='*.sh' \
        --include='*.template' --exclude=CHANGELOG.md --exclude-dir=.claude
    [ "$status" -eq 1 ]
}

@test "every file that the guides copy or install exists" {
    for file in renewal/renew-service-cert.sh monitoring/cert-exporter.sh monitoring/check-time-sync.sh \
        systemd/step-ca-renew.service.template systemd/step-ca-renew.timer.template \
        examples/nextcloud/example.env examples/vaultwarden/example.env; do
        [ -s "$REPO/$file" ] || { echo "$file"; false; }
    done
    for script in "$REPO"/{scripts,renewal,revocation,monitoring,examples,tests}/*.sh; do
        [ -x "$script" ] || { echo "$script is not executable"; false; }
    done
}

@test "relative links in the documentation lead to a file and a heading" {
    broken=$(cd "$REPO" && find . -name '*.md' -not -path './.git/*' -not -path './.claude/*' -not -name LINKEDIN_POST.md | while read -r file; do
        grep -oE '\]\([^)]+\)' "$file" | sed 's/^](//; s/)$//' | grep -vE '^(https?:|mailto:)' | while read -r link; do
            target=${link%%#*}
            path="$file"
            [[ -z "$target" ]] || path="$(dirname "$file")/$target"
            [[ -e "$path" ]] || { echo "$file: $link"; continue; }
            [[ "$link" == *'#'* && -f "$path" ]] || continue
            # GitHub: lower case, punctuation removed, spaces to hyphens
            grep -E '^#+ ' "$path" | sed -E 's/^#+ +//' | tr '[:upper:]' '[:lower:]' |
                sed -E 's/[^[:alnum:] _-]//g; s/ /-/g' | grep -qxF -- "${link#*#}" || echo "$file: $link"
        done
    done)
    [ -z "$broken" ] || { echo "$broken"; false; }
}

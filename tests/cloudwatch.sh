#!/usr/bin/env bash
# Run on Debian or Ubuntu with bash tests/cloudwatch.sh. No AWS account or systemd required.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/bin"
export PATH="$work/bin:$PATH"

cat >"$work/bin/systemctl" <<'SH'
#!/bin/sh
case "$*" in
    'is-active --quiet amazon-cloudwatch-agent') test -f "$agent/running" ;;
    'enable --now amazon-cloudwatch-agent') touch "$agent/running" ;;
    'is-active amazon-cloudwatch-agent') test -f "$agent/running" && echo active ;;
    *) exit 2 ;;
esac
SH
cat >"$work/bin/amazon-cloudwatch-agent-ctl" <<'SH'
#!/bin/sh
set -eu
printf '%s\n' "$@" >"$agent/ctl.args"
case "$*" in
    "-a append-config -m ec2 -c file:$agent/etc/config.json" | \
    "-a append-config -m ec2 -s -c file:$agent/etc/config.json") ;;
    *) exit 2 ;;
esac
jq -e 'type == "object"' "$agent/etc/config.json" >/dev/null
cp "$agent/etc/config.json" "$agent/etc/amazon-cloudwatch-agent.d/file_config.json"
SH
chmod +x "$work/bin/"*

check_role_summary() (
    local endpoint='http://169.254.169.254/latest' calls="$agent/imds.requests"
    local reply token_rc=0 lookup_rc=0 summary unknown='unknown (IMDSv2 lookup failed)'
    curl() {
        local url="${!#}" header IFS=' '
        printf '%s\n' "$url" >>"$calls"
        case "$url" in
            "$endpoint/api/token")
                [[ " $* " == *' --request PUT '* && " $* " == *' X-aws-ec2-metadata-token-ttl-seconds: '* ]] || return 22
                printf 'fixture-token'
                return "$token_rc" ;;
            "$endpoint/meta-data/iam/security-credentials/")
                IFS= read -r header || return 22
                [[ "$header" == 'X-aws-ec2-metadata-token: fixture-token' ]] || return 22
                printf '%s' "$reply"
                return "$lookup_rc" ;;
            *) return 22 ;;
        esac
    }

    summary="$(print_summary)"
    [[ ! -e "$calls" && "$summary" != *'EC2 IAM role:'* ]]
    INSTALL_CLOUDWATCH=true
    reply=$'example-server-role\n\n200'
    summary="$(print_summary)"
    grep -Fxq 'CloudWatch  : active' <<<"$summary"
    grep -Fxq 'EC2 IAM role: example-server-role' <<<"$summary"

    reply=$'not found\n404'
    [[ "$(ec2_iam_role_status)" == 'not found in instance metadata' ]]
    reply=$'forbidden\n403'
    [[ "$(ec2_iam_role_status)" == "$unknown" ]]
    lookup_rc=28
    [[ "$(ec2_iam_role_status)" == "$unknown" ]]
    token_rc=22
    : >"$calls"
    summary="$(print_summary)"
    grep -Fxq "EC2 IAM role: $unknown" <<<"$summary"
    [[ "$(<"$calls")" == "$endpoint/api/token" && "$summary" != *'fixture-token'* ]]
)

check_bootstrap() (
    local bootstrap="$1"
    # Load the installer's functions without running the system bootstrap.
    sed '/^main "\$@"$/d' "$repo/$bootstrap" >"$work/functions.sh"
    source "$work/functions.sh"
    as_root() { "$@"; }
    export agent="$work/$bootstrap"
    config="$agent/etc/config.json"
    reload="$agent/etc/reload-config.sh"
    fragments="$agent/etc/amazon-cloudwatch-agent.d"
    saved="$fragments/file_config.json"
    LOG_FILE="$work/$bootstrap.log"
    mkdir -p "$agent/bin"
    cp "$work/bin/amazon-cloudwatch-agent-ctl" "$agent/bin/"

    configure_cloudwatch "$agent"
    jq -e '.metrics.metrics_collected | keys == ["disk","mem","swap"]' "$config" >/dev/null
    cmp "$config" "$saved"
    [[ -x "$reload" && -f "$agent/running" ]]
    check_role_summary </dev/null

    # Leave a pending edit and an unrelated active fragment across a bootstrap rerun.
    printf '{"metrics":{"namespace":"Edited"}}\n' >"$config"
    printf '{"logs":{}}\n' >"$fragments/ssm_logs"
    rm "$agent/ctl.args"
    configure_cloudwatch "$agent"
    [[ ! -e "$agent/ctl.args" ]]
    jq -e '.metrics.namespace == "Edited"' "$config" >/dev/null
    jq -e '.metrics.metrics_collected.disk' "$saved" >/dev/null

    (cd / && "$reload")
    grep -Fxq -- '-s' "$agent/ctl.args"
    cmp "$config" "$saved"
    [[ "$(<"$fragments/ssm_logs")" == '{"logs":{}}' ]]

    printf '{\n' >"$config"
    if "$reload" 2>/dev/null; then
        echo "Reload accepted invalid JSON" >&2
        exit 1
    fi
    jq -e '.metrics.namespace == "Edited"' "$saved" >/dev/null

    # Recover the editable source from its active copy, even with other fragments.
    rm "$config" "$agent/ctl.args"
    configure_cloudwatch "$agent"
    cmp "$config" "$saved"
    [[ ! "$config" -ef "$saved" && ! -e "$agent/ctl.args" ]]

    # An installation with only a differently managed input gets a local supplement.
    rm "$config" "$saved" "$agent/running"
    configure_cloudwatch "$agent"
    [[ "$(<"$config")" == '{}' && ! -e "$agent/ctl.args" && -f "$agent/running" ]]
    [[ "$(<"$fragments/ssm_logs")" == '{"logs":{}}' ]]

    # Older bootstraps could keep the primary JSON outside the fragment directory.
    mv "$fragments/ssm_logs" "$agent/etc/amazon-cloudwatch-agent.json"
    rm "$config" "$agent/running"
    configure_cloudwatch "$agent"
    [[ "$(<"$config")" == '{}' && ! -e "$agent/ctl.args" ]]
    [[ "$(<"$agent/etc/amazon-cloudwatch-agent.json")" == '{"logs":{}}' ]]
    printf 'Passed CloudWatch configuration checks for %s\n' "$bootstrap"
)

check_bootstrap bootstrap_debian13.sh
check_bootstrap bootstrap_ubuntu.sh

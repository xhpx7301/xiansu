#!/usr/bin/env bash
set -Eeuo pipefail

script="$(cd "$(dirname "$0")/.." && pwd)/adaptive-traffic.sh"
test_dir="$(mktemp -d)"
trap 'rm -rf -- "$test_dir"' EXIT
source <(sed -e "s|^readonly CONFIG_DIR=.*|readonly CONFIG_DIR=\"$test_dir\"|" \
    -e '/^case "${1:-}" in/,$d' "$script")

ALERT_ENABLED=true
ALERT_LOW_MBPS=1
DOWNLOAD_RATE_LIMIT=3750000
DOWNLOAD_TIMEOUT_SECONDS=0
DOWNLOAD_BUSY_AVOID=false
DOWNLOAD_JITTER_MIN_PCT=100
DOWNLOAD_COOLDOWN_SECONDS=0
DOWNLOAD_CONGESTION_BACKOFF=false
PEAK_DOWNLOAD_MODE=full
ST_BW_IN_ACTIVE=0
fake_calls="$test_dir/calls"
fake_cs=0
allow_second=1
mock_mode=slow
log() { :; }
write_worker_status() { :; }
now_epoch_var() { printf -v "$1" '%s' "$(date +%s)"; }
read_uptime_cs_var() { fake_cs=$((fake_cs + 300)); printf -v "$1" '%s' "$fake_cs"; }
select_next_download_source() {
    local failed="$2" url host
    if [[ "$failed" != *'|https://source-a.test/file|'* ]]; then
        url=https://source-a.test/file
        host=source-a.test
    elif [ "$allow_second" -eq 1 ] && [[ "$failed" != *'|https://source-b.test/file|'* ]]; then
        url=https://source-b.test/file
        host=source-b.test
    else
        return 1
    fi
    printf -v "$3" '%s' "$url"
    printf -v "$4" '%s' ''
    printf -v "$5" '%s' "$host"
    printf -v "$6" '%s' 443
}
curl() {
    local count
    read -r count < "$fake_calls"
    count=$((count + 1))
    printf '%s\n' "$count" > "$fake_calls"
    if [ "$mock_mode" = recover ]; then
        if [ "$count" -le 2 ]; then printf '2000000\n'; else printf '999999999\n'; fi
    elif [ "$count" -le 6 ]; then
        printf '100000\n'
    else
        printf '999999999\n'
    fi
}

printf '0\n' > "$fake_calls"
(run_download_worker 100000000 2026121101)
IFS=' ' read -r kind epoch first_bps second_bps effective_bps first_host second_host < "$BW_SIGNAL_FILE"
[ "$kind" = ALERT ] && [ "$first_host" = source-a.test ] && [ "$second_host" = source-b.test ]
[ "$first_bps" -lt 1000000 ] && [ "$second_bps" -lt 1000000 ]

rm -f "$BW_SIGNAL_FILE"
printf '0\n' > "$fake_calls"
allow_second=0
(run_download_worker 100000000 2026121102)
[ ! -f "$BW_SIGNAL_FILE" ] || { echo '单一来源不应触发入站告警' >&2; exit 1; }

printf '0\n' > "$fake_calls"
mock_mode=recover
ST_BW_IN_ACTIVE=1
(run_download_worker 100000000 2026121103)
IFS=' ' read -r kind epoch latest_bps effective_bps host < "$BW_SIGNAL_FILE"
[ "$kind" = RECOVER ] && [ "$latest_bps" -ge 1000000 ] && [ "$host" = source-a.test ]
echo '入站双源复核、单源不告警和恢复信号测试通过'

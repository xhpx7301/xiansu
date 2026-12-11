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
DOWNLOAD_CONGESTION_COOLDOWN_SECONDS=0
PEAK_DOWNLOAD_MODE=full
ST_BW_IN_ACTIVE=0
fake_calls="$test_dir/calls"
fake_ranges="$test_dir/ranges"
fake_cs=0
fake_step_cs=300
allow_second=1
mock_mode=slow
log() { :; }
write_worker_status() { :; }
mark_source_cooldown() { :; }
now_epoch_var() { printf -v "$1" '%s' "$(date +%s)"; }
read_uptime_cs_var() { fake_cs=$((fake_cs + fake_step_cs)); printf -v "$1" '%s' "$fake_cs"; }
select_next_download_source() {
    local failed="$2" url host
    if [[ "$failed" != *'|https://source-a.test/file|'* ]]; then
        url=https://source-a.test/file
        host=source-a.test
    elif [ "$allow_second" -eq 1 ] && [[ "$failed" != *'|https://source-b.test/file|'* ]]; then
        url=https://source-b.test/file
        host=source-b.test
    elif [ "$allow_second" -eq 1 ] && [[ "$failed" != *'|https://source-c.test/file|'* ]]; then
        url=https://source-c.test/file
        host=source-c.test
    else
        return 1
    fi
    printf -v "$3" '%s' "$url"
    printf -v "$4" '%s' ''
    printf -v "$5" '%s' "$host"
    printf -v "$6" '%s' 443
}
curl() {
    local count prev='' arg
    for arg in "$@"; do
        if [ "$prev" = '--range' ]; then
            printf '%s\n' "$arg" >> "$fake_ranges"
        fi
        prev="$arg"
    done
    read -r count < "$fake_calls"
    count=$((count + 1))
    printf '%s\n' "$count" > "$fake_calls"
    if [ "$mock_mode" = recover ]; then
        if [ "$count" -le 2 ]; then printf '2000000\n'; else printf '999999999\n'; fi
    elif [ "$mock_mode" = fast_recover ]; then
        printf '318961\n'
    elif [ "$mock_mode" = mixed_congestion ]; then
        # 前3批中速(3Mbps，触发拥塞换源但不低于1Mbps)，
        # 第4-5批在source-b超低速(仅2批，不应触发双源告警)，第6批恢复。
        if [ "$count" -le 3 ]; then
            printf '1125000\n'
        elif [ "$count" -le 5 ]; then
            printf '100000\n'
        else
            printf '999999999\n'
        fi
    elif [ "$count" -le 6 ]; then
        printf '100000\n'
    else
        printf '999999999\n'
    fi
}

printf '0\n' > "$fake_calls"
: > "$fake_ranges"
(run_download_worker 100000000 2026121101)
IFS=' ' read -r kind epoch first_bps second_bps effective_bps first_host second_host < "$BW_SIGNAL_FILE"
[ "$kind" = ALERT ] && [ "$first_host" = source-a.test ] && [ "$second_host" = source-b.test ]
[ "$first_bps" -lt 1000000 ] && [ "$second_bps" -lt 1000000 ]
# 进入低速探测后 Range 上限应自动收缩（<= 2 MiB，1 Mbps 阈值为 512 KiB 即 0-524287）
grep -qx '0-524287' "$fake_ranges" || { echo '低速探测期间未收缩 Range 批次上限' >&2; exit 1; }

rm -f "$BW_SIGNAL_FILE"
printf '0\n' > "$fake_calls"
allow_second=0
(run_download_worker 100000000 2026121102)
[ ! -f "$BW_SIGNAL_FILE" ] || { echo '单一来源不应触发入站告警' >&2; exit 1; }

allow_second=1
printf '0\n' > "$fake_calls"
mock_mode=recover
ST_BW_IN_ACTIVE=1
(run_download_worker 100000000 2026121103)
IFS=' ' read -r kind epoch latest_bps effective_bps host < "$BW_SIGNAL_FILE"
[ "$kind" = RECOVER ] && [ "$latest_bps" -ge 1000000 ] && [ "$host" = source-a.test ]

# 高速恢复（单批 311 KiB 仅耗时 10cs = 0.1s）同样应能连续两批解除入站告警
rm -f "$BW_SIGNAL_FILE"
printf '0\n' > "$fake_calls"
mock_mode=fast_recover
fake_step_cs=10
ST_BW_IN_ACTIVE=1
(run_download_worker 637922 2026121104)
IFS=' ' read -r kind epoch latest_bps effective_bps host < "$BW_SIGNAL_FILE"
[ "$kind" = RECOVER ] && [ "$latest_bps" -ge 1000000 ] && [ "$host" = source-a.test ]

# 开启拥塞退避时：中速拥塞换源后不得把旧源的低速批次串算给新源
rm -f "$BW_SIGNAL_FILE"
printf '0\n' > "$fake_calls"
mock_mode=mixed_congestion
fake_step_cs=300
ST_BW_IN_ACTIVE=0
DOWNLOAD_CONGESTION_BACKOFF=true
DOWNLOAD_CONGESTION_RATIO_PCT=40
DOWNLOAD_CONGESTION_SLOW_BATCHES=3
(run_download_worker 100000000 2026121105)
[ ! -f "$BW_SIGNAL_FILE" ] || { echo '拥塞换源后不应串算旧源低速批次数触发告警' >&2; exit 1; }

# 开启拥塞退避且双源真低速时，拥塞退避不得截胡第二源复核，仍应发出入站告警
rm -f "$BW_SIGNAL_FILE"
printf '0\n' > "$fake_calls"
mock_mode=slow
DOWNLOAD_CONGESTION_BACKOFF=true
DOWNLOAD_CONGESTION_SLOW_BATCHES=2
(run_download_worker 100000000 2026121106)
IFS=' ' read -r kind epoch first_bps second_bps effective_bps first_host second_host < "$BW_SIGNAL_FILE"
[ "$kind" = ALERT ] && [ "$first_host" = source-a.test ] && [ "$second_host" = source-b.test ]

# 不限速模式（DOWNLOAD_RATE_LIMIT=""）也应支持入站双源复核告警
rm -f "$BW_SIGNAL_FILE"
printf '0\n' > "$fake_calls"
DOWNLOAD_RATE_LIMIT=""
DOWNLOAD_CONGESTION_BACKOFF=false
(run_download_worker 100000000 2026121107)
IFS=' ' read -r kind epoch first_bps second_bps effective_bps first_host second_host < "$BW_SIGNAL_FILE"
[ "$kind" = ALERT ] && [ "$effective_bps" -eq 0 ]

echo '入站双源复核、低速缩批、高速恢复、拥塞协同与不限速模式测试通过'

#!/usr/bin/env bash
set -Eeuo pipefail

script="$(cd "$(dirname "$0")/.." && pwd)/adaptive-traffic.sh"
test_dir="$(mktemp -d)"
trap 'rm -rf -- "$test_dir"' EXIT

source <(sed -e "s|^readonly CONFIG_DIR=.*|readonly CONFIG_DIR=\"$test_dir\"|" \
    -e '/^case "${1:-}" in/,$d' "$script")

# 1. 动态 Send-Q 阈值根据 tcp_notsent_lowat 自适应
lowat_file="$test_dir/tcp_notsent_lowat"
TCP_NOTSENT_LOWAT_FILE="$lowat_file"

printf '131072\n' > "$lowat_file"
[ "$(proxy_sendq_threshold_bytes)" -eq 98304 ]

printf '4294967295\n' > "$lowat_file"
[ "$(proxy_sendq_threshold_bytes)" -eq 131072 ]

printf '16384\n' > "$lowat_file"
[ "$(proxy_sendq_threshold_bytes)" -eq 32768 ]

# 2. proxy_send_queue_stats：覆盖 ali-sz (lowat=128KiB) 单连接、多连接聚合与防误报
printf '131072\n' > "$lowat_file"
PROXY_PORTS="49912"
have() { [ "$1" = ss ] || command -v "$1" >/dev/null 2>&1; }

mock_ss_out=''
ss() { printf '%s\n' "$mock_ss_out"; }

# 单条代理连接 140000 B（低于旧版 256KiB，但已顶到 128KiB lowat）应命中
mock_ss_out='ESTAB 0 140000 [::ffff:172.17.16.22]:49912 [::ffff:198.51.100.1]:5342'
IFS=' ' read -r q_cnt q_bytes <<< "$(proxy_send_queue_stats)"
[ "$q_cnt" -eq 1 ] && [ "$q_bytes" -eq 140000 ]

# 多条并发连接各 55000 B（单条均不足 96KiB，总计 220000 B >= 192KiB）应命中聚合
mock_ss_out=$(cat <<'EOF'
ESTAB 0 55000 [::ffff:172.17.16.22]:49912 [::ffff:198.51.100.1]:5342
ESTAB 0 55000 [::ffff:172.17.16.22]:49912 [::ffff:198.51.100.1]:5343
ESTAB 0 55000 [::ffff:172.17.16.22]:49912 [::ffff:198.51.100.1]:5344
ESTAB 0 55000 [::ffff:172.17.16.22]:49912 [::ffff:198.51.100.1]:5345
EOF
)
IFS=' ' read -r q_cnt q_bytes <<< "$(proxy_send_queue_stats)"
[ "$q_cnt" -eq 4 ] && [ "$q_bytes" -eq 220000 ]

# 单条小积压（40000 B）与非代理端口高积压（:443 500000 B）不应命中
mock_ss_out=$(cat <<'EOF'
ESTAB 0 40000 [::ffff:172.17.16.22]:49912 [::ffff:198.51.100.1]:5342
ESTAB 0 500000 172.17.16.22:443 198.51.100.2:12345
EOF
)
IFS=' ' read -r q_cnt q_bytes <<< "$(proxy_send_queue_stats)"
[ "$q_cnt" -eq 0 ] && [ "$q_bytes" -eq 0 ]

# 3. update_outbound_alert_state：抖动容错、连续两次未命中归零、满时告警、30秒恢复
ALERT_ENABLED=true
ALERT_LOW_MBPS=3
ALERT_DURATION_SECONDS=45
ST_BW_OUT_ACTIVE=0
ST_BW_OUT_START_EPOCH=0
OUTBOUND_LOW_SINCE=0
OUTBOUND_LOW_SEC=0
OUTBOUND_MISS_STREAK=0
OUTBOUND_RECOVER_SINCE=0
alerts_fired=0
recoveries_fired=0
log() { :; }
record_bandwidth_alert() { alerts_fired=$((alerts_fired + 1)); }
record_bandwidth_recovery() { recoveries_fired=$((recoveries_fired + 1)); }

# 连续 5 次（25s）命中 -> 1 次偶发抖动未命中不归零 -> 再连续 4 次（累计 45s）触发告警
t=1000
for _ in 1 2 3 4 5; do
    t=$((t + 5))
    ! update_outbound_alert_state "$t" 5 1 1 "diag"
done
[ "$OUTBOUND_LOW_SEC" -eq 25 ] && [ "$alerts_fired" -eq 0 ]

t=$((t + 5))
! update_outbound_alert_state "$t" 5 0 1 "diag"
[ "$OUTBOUND_LOW_SEC" -eq 25 ] && [ "$OUTBOUND_MISS_STREAK" -eq 1 ]

for _ in 1 2 3; do
    t=$((t + 5))
    ! update_outbound_alert_state "$t" 5 1 1 "diag"
done
[ "$OUTBOUND_LOW_SEC" -eq 40 ] && [ "$alerts_fired" -eq 0 ]

t=$((t + 5))
update_outbound_alert_state "$t" 5 1 1 "diag"
[ "$ST_BW_OUT_ACTIVE" -eq 1 ] && [ "$alerts_fired" -eq 1 ]

# 告警态下连续 30s 解除条件后发送恢复通知
t=$((t + 5))
! update_outbound_alert_state "$t" 5 0 1 "diag"
[ "$ST_BW_OUT_ACTIVE" -eq 1 ] && [ "$recoveries_fired" -eq 0 ]

t=$((t + 25))
! update_outbound_alert_state "$t" 5 0 1 "diag"
[ "$ST_BW_OUT_ACTIVE" -eq 1 ] && [ "$recoveries_fired" -eq 0 ]

t=$((t + 5))
update_outbound_alert_state "$t" 5 0 1 "diag"
[ "$ST_BW_OUT_ACTIVE" -eq 0 ] && [ "$recoveries_fired" -eq 1 ]

# 连续 2 次未命中应彻底清零，避免零散脉冲拼凑触发
for _ in 1 2 3; do
    t=$((t + 5))
    ! update_outbound_alert_state "$t" 5 1 1 "diag"
done
[ "$OUTBOUND_LOW_SEC" -eq 15 ]
t=$((t + 5)); ! update_outbound_alert_state "$t" 5 0 1 "diag"
t=$((t + 5)); ! update_outbound_alert_state "$t" 5 0 1 "diag"
[ "$OUTBOUND_LOW_SEC" -eq 0 ] && [ "$OUTBOUND_LOW_SINCE" -eq 0 ] && [ "$OUTBOUND_MISS_STREAK" -eq 0 ]

echo '出站动态 Send-Q 阈值、多连接聚合与抖动容错状态机测试通过'

#!/usr/bin/env bash
set -Eeuo pipefail

script="$(cd "$(dirname "$0")/.." && pwd)/adaptive-traffic.sh"
test_dir="$(mktemp -d)"
trap 'rm -rf -- "$test_dir"' EXIT

# 只加载函数，并让通知队列落在临时目录。
source <(sed -e "s|^readonly CONFIG_DIR=.*|readonly CONFIG_DIR=\"$test_dir\"|" \
    -e '/^case "${1:-}" in/,$d' "$script")
ALERT_ENABLED=true
ALERT_WECOM_MODE=app
ALERT_COOLDOWN_SECONDS=3600
ST_BW_LAST_SENT_EPOCH=0
mock_calls="$test_dir/calls"
mock_last_msg="$test_dir/last_msg"
printf '0\n' > "$mock_calls"
mock_fail_until=2
log() { :; }
sleep() { :; }
send_wecom_text() {
    local count
    printf '%s' "$1" > "$mock_last_msg"
    read -r count < "$mock_calls"
    count=$((count + 1))
    printf '%s\n' "$count" > "$mock_calls"
    [ "$count" -gt "$mock_fail_until" ]
}
assert_calls() {
    local count
    read -r count < "$mock_calls"
    [ "$count" -eq "$1" ] || { echo "期望发送 $1 次，实际 $count 次" >&2; exit 1; }
}

now="$(date +%s)"
write_bandwidth_signal ALERT "$now" 100 200 300 source-a source-b
IFS=' ' read -r signal_kind signal_time first_speed second_speed effective_speed first_source second_source < "$BW_SIGNAL_FILE"
[ "$signal_kind" = ALERT ] && [ "$signal_time" = "$now" ] && [ "$second_speed" = 200 ] && [ "$second_source" = source-b ]
queue_bandwidth_notice alert '测试异常' "$now"
process_bandwidth_notices
assert_calls 3
[ -f "$BW_SENT_FILE" ]
read -r first_sent < "$BW_SENT_FILE"

queue_bandwidth_notice alert '冷却内的第二条异常' "$now"
process_bandwidth_notices
assert_calls 3

queue_bandwidth_notice recovery '测试解除' "$now"
process_bandwidth_notices
assert_calls 4
read -r second_sent < "$BW_SENT_FILE"
[ "$first_sent" -eq "$second_sent" ]

rm -f "$BW_SENT_FILE"
mock_fail_until=100
queue_bandwidth_notice alert '测试失败后重试' "$now"
process_bandwidth_notices
assert_calls 7
notice="$(find "$BW_NOTICE_DIR" -name 'notice.*' -print -quit)"
[ -n "$notice" ]
[ "$(sed -n '2p' "$notice")" -eq 3 ]
[ ! -f "$BW_SENT_FILE" ]

# 模拟两次重试窗口到期，累计九次失败后保留失败记录。
for expected in 10 13; do
    sed -i '3c0' "$notice"
    process_bandwidth_notices
    assert_calls "$expected"
done
[ ! -f "$notice" ]
[ "$(find "$BW_NOTICE_DIR" -name 'failed.notice.*' | wc -l)" -eq 1 ]

# 校验多行通知模板：不含 xiansu/主机名，正文多行，ST_BW_LAST_ALERT_DETAIL 为单行安全摘要
rm -f "$BW_SENT_FILE"
mock_fail_until=0
record_bandwidth_alert '出站' "告警阈值：< 3 Mbps（累计持续 45 秒）"$'\n'"发送队列：144.73 KiB（1 条连接）" "$now"
process_bandwidth_notices
grep -q '^【疑似出站链路异常】$' "$mock_last_msg"
grep -q '^告警阈值：< 3 Mbps（累计持续 45 秒）$' "$mock_last_msg"
grep -q '^发送队列：144.73 KiB（1 条连接）$' "$mock_last_msg"
! grep -qi 'xiansu' "$mock_last_msg"
! grep -q "$(hostname -s 2>/dev/null || printf 'ali-sz')" "$mock_last_msg"
[[ "$ST_BW_LAST_ALERT_DETAIL" != *$'\n'* ]]
[[ "$ST_BW_LAST_ALERT_DETAIL" == *'；'* ]]
echo '通知队列、多行模板、成功冷却、解除消息和失败重试测试通过'

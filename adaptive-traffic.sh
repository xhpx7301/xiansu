#!/usr/bin/env bash
# Adaptive traffic controller for Linux servers.
# It monitors /proc/net/dev, applies staged rate limiting via tc (CAKE or TBF+FQ/FQ-CoDel),
# and can asynchronously fill an hourly inbound target from a configured URL.

set -Eeuo pipefail
IFS=$'\n\t'

readonly SCRIPT_VERSION="2.5.0"
readonly CONFIG_DIR="/etc/adaptive-traffic"
readonly CONFIG_FILE="$CONFIG_DIR/config.env"
readonly STATE_FILE="$CONFIG_DIR/state.env"
readonly LOG_FILE="$CONFIG_DIR/adaptive-traffic.log"
readonly PID_FILE="$CONFIG_DIR/adaptive-traffic.pid"
readonly DOWNLOAD_PID_FILE="$CONFIG_DIR/download.pid"
readonly DOWNLOAD_STATUS_FILE="$CONFIG_DIR/download.status"
readonly WORKER_CTRL_FILE="$CONFIG_DIR/worker.ctrl"
readonly GEO_CACHE_FILE="$CONFIG_DIR/geo_cache.tsv"
readonly SOURCE_HEALTH_FILE="$CONFIG_DIR/source_health.tsv"
readonly BW_SIGNAL_FILE="$CONFIG_DIR/bandwidth.signal"
readonly BW_NOTICE_DIR="$CONFIG_DIR/bandwidth-notices"
readonly BW_SENT_FILE="$CONFIG_DIR/bandwidth-last-sent"
readonly DEFAULT_DOWNLOAD_BACKUP_URLS='https://mirrors.huaweicloud.com/debian/ls-lR.gz,https://mirrors.aliyun.com/debian/ls-lR.gz,https://dldir1.qq.com/weixin/Universal/Linux/WeChatLinux_x86_64.deb,https://dldir1v6.qq.com/weixin/Universal/Linux/WeChatLinux_x86_64.deb'
readonly SERVICE_FILE="/etc/systemd/system/adaptive-traffic.service"
readonly INSTALL_PATH="/usr/local/bin/adaptive-traffic.sh"
readonly SHORTCUT_PATH="/usr/local/bin/xs"
readonly SCRIPT_URL="https://raw.githubusercontent.com/xhpx7301/xiansu/main/adaptive-traffic.sh"
readonly DOWNLOAD_CHECK_INTERVAL_SECONDS=3600
readonly LOG_MAX_BYTES=5242880
if [ -f /usr/share/zoneinfo/Asia/Shanghai ]; then
    readonly DISPLAY_TZ="Asia/Shanghai"
else
    readonly DISPLAY_TZ="CST-8"
fi
readonly NFT_STATS_TABLE="xs_traffic_stats"

COLOR_OUTPUT=0
RUN_IFACE=''
EFFECTIVE_QDISC=''
ACTIVE_QDISC_LABEL='none'
ACTIVE_CAKE_MODE=''
IFB_INITIALIZED=0
DOWNLOAD_WORKER_PID=''
WORKER_REPORTED_BYTES=0
SLEEP_PID=''
CACHED_HOUR_BUCKET=-1
CACHED_HOUR=''
CACHED_MONTH=''

log() {
    mkdir -p "$CONFIG_DIR"
    if [ -f "$LOG_FILE" ]; then
        local log_size
        log_size="$(wc -c < "$LOG_FILE" 2>/dev/null || printf '0')"
        if [[ "$log_size" =~ ^[0-9]+$ ]] && [ "$log_size" -ge "$LOG_MAX_BYTES" ]; then
            mv -f "$LOG_FILE" "${LOG_FILE}.1" 2>/dev/null || true
        fi
    fi
    printf '%s %s\n' "$(date -Is)" "$*" | tee -a "$LOG_FILE"
}

die() { log "ERROR: $*" >&2; exit 1; }

need_root() { [ "$(id -u)" -eq 0 ] || die "请以 root 运行"; }

have() { command -v "$1" >/dev/null 2>&1; }

is_uint() { [[ "${1:-}" =~ ^[0-9]+$ ]]; }

now_epoch_var() {
    if ! printf -v "$1" '%(%s)T' -1 2>/dev/null; then
        printf -v "$1" '%s' "$(date +%s)"
    fi
}

read_uptime_cs_var() {
    local up _ sec frac
    if IFS=$' \t' read -r up _ < /proc/uptime 2>/dev/null && [[ "$up" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        sec="${up%%.*}"
        if [[ "$up" == *.* ]]; then frac="${up#*.}00"; else frac="00"; fi
        printf -v "$1" '%d' "$((10#$sec * 100 + 10#${frac:0:2}))"
    else
        local ep
        now_epoch_var ep
        printf -v "$1" '%d' "$((ep * 100))"
    fi
}

beijing_date() {
    TZ="$DISPLAY_TZ" date "$@"
}

beijing_hour_month_vars() {
    local now="$1" bucket
    bucket=$((now / 3600))
    if [ "$bucket" -ne "$CACHED_HOUR_BUCKET" ] || [ -z "$CACHED_HOUR" ] || [ -z "$CACHED_MONTH" ]; then
        IFS=' ' read -r CACHED_HOUR CACHED_MONTH <<< "$(beijing_date -d "@$now" '+%Y%m%d%H %Y%m' 2>/dev/null || beijing_date '+%Y%m%d%H %Y%m')"
        CACHED_HOUR_BUCKET="$bucket"
    fi
    printf -v "$2" '%s' "$CACHED_HOUR"
    printf -v "$3" '%s' "$CACHED_MONTH"
}

next_hour_epoch() {
    local now="$1"
    printf '%s' "$(((now / 3600 + 1) * 3600))"
}

beijing_minute_of_day_var() {
    local now="$1"
    printf -v "$2" '%d' "$((((now + 28800) % 86400) / 60))"
}

is_num() {
    [[ "${1:-}" =~ ^[0-9]+([.][0-9]+)?$ ]]
}

min_float_str() {
    awk -v a="$1" -v b="$2" 'BEGIN { print (a < b) ? a : b }'
}

is_peak_now() {
    local now="$1" cur_min win sh sm eh em smin emin
    local -a windows
    [ "$PEAK_ENABLED" = true ] || return 1
    beijing_minute_of_day_var "$now" cur_min
    IFS=',' read -ra windows <<< "$PEAK_WINDOW"
    for win in "${windows[@]}"; do
        sh="${win%%:*}"
        sm="${win#*:}"; sm="${sm%%-*}"
        eh="${win#*-}"; eh="${eh%%:*}"
        em="${win##*:}"
        smin=$((10#$sh * 60 + 10#$sm))
        emin=$((10#$eh * 60 + 10#$em))
        if [ "$smin" -lt "$emin" ]; then
            [ "$cur_min" -ge "$smin" ] && [ "$cur_min" -lt "$emin" ] && return 0
        else
            { [ "$cur_min" -ge "$smin" ] || [ "$cur_min" -lt "$emin" ]; } && return 0
        fi
    done
    return 1
}

load_config_from_file() {
    local cfg_file="$1"
    unset IFACE RATE_STAGES ACTIVE_RATE_MBPS RECOVERY_RATE_MBPS RECOVERY_SECONDS \
        RECOVERY_MODE RECOVERY_DECAY_RATIO DIRECTION QDISC_TYPE CAKE_RTT_MS CAKE_OVERHEAD \
        PEAK_ENABLED PEAK_WINDOW PEAK_RATE_STAGES PEAK_DOWNLOAD_MODE \
        RETRANS_ENABLED RETRANS_WINDOW_SECONDS RETRANS_MIN_RATE_MBPS RETRANS_MIN_OUTSEGS \
        RETRANS_TRIGGER_PCT RETRANS_TRIGGER_SECONDS RETRANS_CLEAR_PCT RETRANS_EMERGENCY_MBPS \
        TRAFFIC_STATS_MODE PROXY_PORTS PROXY_PORT DOWNLOAD_ENABLED DOWNLOAD_RX_FRACTION \
        MAX_DOWNLOAD_BYTES_PER_HOUR DOWNLOAD_URL DOWNLOAD_BACKUP_URLS DOWNLOAD_RATE_LIMIT DOWNLOAD_TIMEOUT_SECONDS \
        DOWNLOAD_JITTER_MIN_PCT DOWNLOAD_COOLDOWN_SECONDS DOWNLOAD_BUSY_AVOID \
        DOWNLOAD_CONGESTION_BACKOFF DOWNLOAD_CONGESTION_RATIO_PCT \
        DOWNLOAD_CONGESTION_SLOW_BATCHES DOWNLOAD_CONGESTION_COOLDOWN_SECONDS \
        DOWNLOAD_CN_PREFLIGHT DOWNLOAD_CN_STRICT
    unset ALERT_ENABLED ALERT_LOW_MBPS ALERT_DURATION_SECONDS ALERT_COOLDOWN_SECONDS ALERT_WECOM_MODE ALERT_WECOM_WEBHOOK ALERT_WECOM_APP_FILE
    # shellcheck disable=SC1090
    . "$cfg_file"
    IFACE="${IFACE:-}"
    RATE_STAGES="${RATE_STAGES:-160:15,120:15,80:25,60:0}"
    RECOVERY_RATE_MBPS="${RECOVERY_RATE_MBPS:-10}"
    if [ -z "${ACTIVE_RATE_MBPS:-}" ]; then
        if is_num "$RECOVERY_RATE_MBPS" && awk -v r="$RECOVERY_RATE_MBPS" 'BEGIN { exit !(r > 20) }'; then
            ACTIVE_RATE_MBPS="$RECOVERY_RATE_MBPS"
        else
            ACTIVE_RATE_MBPS=20
        fi
    fi
    RECOVERY_SECONDS="${RECOVERY_SECONDS:-25}"
    RECOVERY_MODE="${RECOVERY_MODE:-gradual}"
    RECOVERY_DECAY_RATIO="${RECOVERY_DECAY_RATIO:-1}"
    DIRECTION="${DIRECTION:-egress}"
    QDISC_TYPE="${QDISC_TYPE:-auto}"
    CAKE_RTT_MS="${CAKE_RTT_MS:-50}"
    CAKE_OVERHEAD="${CAKE_OVERHEAD:-ethernet}"
    PEAK_ENABLED="${PEAK_ENABLED:-true}"
    PEAK_WINDOW="${PEAK_WINDOW:-19:30-23:30}"
    PEAK_RATE_STAGES="${PEAK_RATE_STAGES:-140:15,100:15,70:25,50:0}"
    PEAK_DOWNLOAD_MODE="${PEAK_DOWNLOAD_MODE:-half}"
    RETRANS_ENABLED="${RETRANS_ENABLED:-true}"
    RETRANS_WINDOW_SECONDS="${RETRANS_WINDOW_SECONDS:-30}"
    RETRANS_MIN_RATE_MBPS="${RETRANS_MIN_RATE_MBPS:-8}"
    RETRANS_MIN_OUTSEGS="${RETRANS_MIN_OUTSEGS:-500}"
    RETRANS_TRIGGER_PCT="${RETRANS_TRIGGER_PCT:-8}"
    RETRANS_TRIGGER_SECONDS="${RETRANS_TRIGGER_SECONDS:-15}"
    RETRANS_CLEAR_PCT="${RETRANS_CLEAR_PCT:-3}"
    RETRANS_EMERGENCY_MBPS="${RETRANS_EMERGENCY_MBPS:-40}"
    TRAFFIC_STATS_MODE="${TRAFFIC_STATS_MODE:-interface}"
    PROXY_PORTS="${PROXY_PORTS:-${PROXY_PORT:-49912}}"
    DOWNLOAD_ENABLED="${DOWNLOAD_ENABLED:-true}"
    DOWNLOAD_RX_FRACTION="${DOWNLOAD_RX_FRACTION:-2}"
    MAX_DOWNLOAD_BYTES_PER_HOUR="${MAX_DOWNLOAD_BYTES_PER_HOUR:-0}"
    DOWNLOAD_URL="${DOWNLOAD_URL:-}"
    DOWNLOAD_BACKUP_URLS="${DOWNLOAD_BACKUP_URLS-$DEFAULT_DOWNLOAD_BACKUP_URLS}"
    DOWNLOAD_RATE_LIMIT="${DOWNLOAD_RATE_LIMIT-3750000}"
    DOWNLOAD_TIMEOUT_SECONDS="${DOWNLOAD_TIMEOUT_SECONDS:-1800}"
    DOWNLOAD_JITTER_MIN_PCT="${DOWNLOAD_JITTER_MIN_PCT:-70}"
    DOWNLOAD_COOLDOWN_SECONDS="${DOWNLOAD_COOLDOWN_SECONDS:-5}"
    DOWNLOAD_BUSY_AVOID="${DOWNLOAD_BUSY_AVOID:-true}"
    DOWNLOAD_CONGESTION_BACKOFF="${DOWNLOAD_CONGESTION_BACKOFF:-true}"
    DOWNLOAD_CONGESTION_RATIO_PCT="${DOWNLOAD_CONGESTION_RATIO_PCT:-40}"
    DOWNLOAD_CONGESTION_SLOW_BATCHES="${DOWNLOAD_CONGESTION_SLOW_BATCHES:-3}"
    DOWNLOAD_CONGESTION_COOLDOWN_SECONDS="${DOWNLOAD_CONGESTION_COOLDOWN_SECONDS:-1800}"
    DOWNLOAD_CN_PREFLIGHT="${DOWNLOAD_CN_PREFLIGHT:-true}"
    DOWNLOAD_CN_STRICT="${DOWNLOAD_CN_STRICT:-false}"
    ALERT_ENABLED="${ALERT_ENABLED:-true}"
    ALERT_LOW_MBPS="${ALERT_LOW_MBPS:-3}"
    ALERT_DURATION_SECONDS="${ALERT_DURATION_SECONDS:-45}"
    ALERT_COOLDOWN_SECONDS="${ALERT_COOLDOWN_SECONDS:-3600}"
    ALERT_WECOM_MODE="${ALERT_WECOM_MODE:-webhook}"
    ALERT_WECOM_WEBHOOK="${ALERT_WECOM_WEBHOOK:-}"
    ALERT_WECOM_APP_FILE="${ALERT_WECOM_APP_FILE:-$CONFIG_DIR/wecom-app.json}"
}

load_config() {
    if [ ! -f "$CONFIG_FILE" ]; then
        mkdir -p "$CONFIG_DIR"
        cat > "$CONFIG_FILE" <<'EOF'
# 网卡留空时自动使用默认路由的网卡
IFACE=""
# 平峰限速阶段（适配 200M 轻量）：速率 Mbps，持续秒数；最后一个阶段 0 表示持续运行
RATE_STAGES="160:15,120:15,80:25,60:0"
# 北京时间晚高峰策略：在高峰时段自动收紧限速阶段，平滑热切换不断流
PEAK_ENABLED=true
# 北京时间晚高峰时段（支持逗号分隔多段与跨零点，如 19:30-23:30 或 20:00-01:00）
PEAK_WINDOW="19:30-23:30"
# 晚高峰限速阶段
PEAK_RATE_STAGES="140:15,100:15,70:25,50:0"
# 晚高峰补流行为：normal 正常速率，half 速率减半，pause 暂停拉起新补流
PEAK_DOWNLOAD_MODE="half"
# 高负载降挡阈值 (Mbps)：吞吐率 >= 该值时累加活跃计时并逐步降挡
ACTIVE_RATE_MBPS=20
# 低负载恢复阈值 (Mbps)：吞吐率 < 该值时开始回血/恢复；介于两阈值之间冻结当前挡位
RECOVERY_RATE_MBPS=10
# 恢复模式：gradual 渐进回血（按倍率逐秒回退活跃计时）；reset 连续低速满 RECOVERY_SECONDS 后直接重置
RECOVERY_MODE="gradual"
# gradual 模式每低速 1 秒回退的活跃秒数（如 1 表示 1:1 渐进回血）
RECOVERY_DECAY_RATIO=1
# gradual 模式下为最低挡最大缓冲秒数（防止超长下载后恢复过慢）；reset 模式下为重置所需连续低速秒数
RECOVERY_SECONDS=25
# egress 只限制出站；both 同时把入站导入 IFB 后限速
DIRECTION="egress"
# 队列算法：auto 优先 CAKE，不支持时自动回退至 TBF + FQ/FQ-CoDel；也可指定 cake 或 tbf
QDISC_TYPE="auto"
# CAKE 队列目标 RTT（毫秒）与帧开销补偿（ethernet 或 none）
CAKE_RTT_MS=50
CAKE_OVERHEAD="ethernet"
# TCP 重传率异常自保：30s 滑动重传率连续高企时主动降挡并锁定应急上限，回落后恢复
RETRANS_ENABLED=true
RETRANS_WINDOW_SECONDS=30
RETRANS_MIN_RATE_MBPS=8
RETRANS_MIN_OUTSEGS=500
RETRANS_TRIGGER_PCT=8
RETRANS_TRIGGER_SECONDS=15
RETRANS_CLEAR_PCT=3
RETRANS_EMERGENCY_MBPS=40
# 是否按小时补充入站流量。默认开启；false 时只统计和限速
DOWNLOAD_ENABLED=true
# 统计模式：interface 整卡；port 只统计代理端口的 TCP/UDP 流量
TRAFFIC_STATS_MODE="interface"
# 代理监听端口列表；端口模式统计这些端口的 TCP/UDP
PROXY_PORTS="49912"
# 目标为：每小时入站达到出站的 2 倍（即入站比出站多 100%）
DOWNLOAD_RX_FRACTION=2
# 每小时下载上限（字节），0 表示不设上限；不设上限才能在高流量时完成 2 倍目标
MAX_DOWNLOAD_BYTES_PER_HOUR=0
# 腾讯镜像中的公开 npm 包（主下载源）；可替换为你有权访问的腾讯对象/软件包 URL
DOWNLOAD_URL='https://mirrors.tencent.com/npm/lodash/-/lodash-4.17.21.tgz'
# 备用下载源列表（逗号分隔；默认内置华为云、阿里云及微信官方大陆 CDN 跨厂商直链，支持独立双源复核与自动轮询切换）
DOWNLOAD_BACKUP_URLS='https://mirrors.huaweicloud.com/debian/ls-lR.gz,https://mirrors.aliyun.com/debian/ls-lR.gz,https://dldir1.qq.com/weixin/Universal/Linux/WeChatLinux_x86_64.deb,https://dldir1v6.qq.com/weixin/Universal/Linux/WeChatLinux_x86_64.deb'
# 大陆 IP 归属防污染预检（阿里 DoH 兜底解析 + 24h GeoIP 缓存，防止 DNS 污染跑海外 CDN）
DOWNLOAD_CN_PREFLIGHT=true
# GeoIP 查询接口全部不可达时是否严格拦截（false 表示仅拦截明确非 CN 的 IP，接口超时时信任阿里 DoH）
DOWNLOAD_CN_STRICT=false
# 下载请求的速率上限，curl 使用字节/秒；3750000 约等于 30 Mbps
DOWNLOAD_RATE_LIMIT="3750000"
# 每轮下载的总超时秒数（按整轮总耗时计算），防止异常 URL 长时间阻塞
DOWNLOAD_TIMEOUT_SECONDS=1800
# 补充下载速率随机抖动下限百分比（70-100，100 表示不抖动）与批间随机冷却秒数上限（0 表示不冷却）
DOWNLOAD_JITTER_MIN_PCT=70
DOWNLOAD_COOLDOWN_SECONDS=5
# 业务出站高负载或重传自保期间自动避让/降速补流
DOWNLOAD_BUSY_AVOID=true
# 基于实际下载速率衰减的入站拥塞长退避：连续慢速批次达到阈值时中止本轮并进入冷却
DOWNLOAD_CONGESTION_BACKOFF=true
DOWNLOAD_CONGESTION_RATIO_PCT=40
DOWNLOAD_CONGESTION_SLOW_BATCHES=3
DOWNLOAD_CONGESTION_COOLDOWN_SECONDS=1800
# 被动疑似限速告警：代理发送队列持续积压且出站低速，或补充下载经跨源复核连续低速
ALERT_ENABLED=true
ALERT_LOW_MBPS=3
ALERT_DURATION_SECONDS=45
ALERT_COOLDOWN_SECONDS=3600
# 企业微信群机器人 Webhook；留空时只在 xs 首页和服务日志记录
ALERT_WECOM_MODE="webhook"
ALERT_WECOM_WEBHOOK=""
EOF
        log "已创建默认配置：$CONFIG_FILE"
    fi
    load_config_from_file "$CONFIG_FILE"
}

valid_port_list() {
    local ports_csv="$1" port seen=','
    local -a ports
    [[ "$ports_csv" =~ ^[1-9][0-9]*(,[1-9][0-9]*)*$ ]] || return 1
    IFS=',' read -ra ports <<< "$ports_csv"
    for port in "${ports[@]}"; do
        [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || return 1
        [[ "$seen" != *",$port,"* ]] || return 1
        seen+="$port,"
    done
}

valid_url() {
    local url="$1"
    [[ "$url" == https://* ]] || return 1
    [[ "$url" != *[[:space:]]* ]] || return 1
    [[ "$url" != *"'"* ]] || return 1
    [[ "$url" != *'"'* ]] || return 1
    [[ "$url" != *$'\r'* ]] || return 1
    [[ "$url" != *$'\n'* ]] || return 1
}

valid_backup_urls() {
    local csv="$1" u
    local -a items=()
    [ -n "$csv" ] || return 0
    IFS=',' read -ra items <<< "$csv"
    for u in "${items[@]}"; do
        [ -n "$u" ] || return 1
        valid_url "$u" || return 1
    done
    return 0
}

extract_url_host_port() {
    local _eh_url="$1" _eh_host_var="$2" _eh_port_var="$3" _eh_auth _eh_rest _eh_host _eh_port
    _eh_rest="${_eh_url#https://}"
    _eh_auth="${_eh_rest%%/*}"
    _eh_auth="${_eh_auth%%\?*}"
    if [[ "$_eh_auth" == \[*\]* ]]; then
        _eh_host="${_eh_auth#\[}"
        _eh_host="${_eh_host%%\]*}"
        _eh_port="${_eh_auth#*\]}"
        _eh_port="${_eh_port#:}"
    elif [[ "$_eh_auth" == *:* ]]; then
        _eh_host="${_eh_auth%%:*}"
        _eh_port="${_eh_auth##*:}"
    else
        _eh_host="$_eh_auth"
        _eh_port="443"
    fi
    is_uint "${_eh_port:-}" && [ "$_eh_port" -ge 1 ] && [ "$_eh_port" -le 65535 ] || _eh_port="443"
    printf -v "$_eh_host_var" '%s' "$_eh_host"
    printf -v "$_eh_port_var" '%s' "$_eh_port"
}

is_global_ipv4() {
    local ip="$1" a b c d
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    a=$((10#${BASH_REMATCH[1]})); b=$((10#${BASH_REMATCH[2]}))
    c=$((10#${BASH_REMATCH[3]})); d=$((10#${BASH_REMATCH[4]}))
    [ "$a" -le 255 ] && [ "$b" -le 255 ] && [ "$c" -le 255 ] && [ "$d" -le 255 ] || return 1
    [ "$a" -eq 0 ] && return 1
    [ "$a" -eq 10 ] && return 1
    [ "$a" -eq 127 ] && return 1
    [ "$a" -eq 169 ] && [ "$b" -eq 254 ] && return 1
    [ "$a" -eq 172 ] && [ "$b" -ge 16 ] && [ "$b" -le 31 ] && return 1
    [ "$a" -eq 192 ] && [ "$b" -eq 168 ] && return 1
    [ "$a" -eq 100 ] && [ "$b" -ge 64 ] && [ "$b" -le 127 ] && return 1
    [ "$a" -eq 192 ] && [ "$b" -eq 0 ] && [ "$c" -eq 0 ] && return 1
    [ "$a" -eq 192 ] && [ "$b" -eq 0 ] && [ "$c" -eq 2 ] && return 1
    [ "$a" -eq 198 ] && [ "$b" -ge 18 ] && [ "$b" -le 19 ] && return 1
    [ "$a" -eq 198 ] && [ "$b" -eq 51 ] && [ "$c" -eq 100 ] && return 1
    [ "$a" -eq 203 ] && [ "$b" -eq 0 ] && [ "$c" -eq 113 ] && return 1
    [ "$a" -ge 224 ] && return 1
    return 0
}

resolve_host_alidns_doh() {
    local host="$1" ep resp ip seen=' ' out=''
    for ep in "https://223.5.5.5/resolve?name=${host}&type=A" "https://dns.alidns.com/resolve?name=${host}&type=A"; do
        resp="$(curl -fsSL --connect-timeout 4 --max-time 6 "$ep" 2>/dev/null || true)"
        [ -n "$resp" ] || continue
        while IFS= read -r ip; do
            if is_global_ipv4 "$ip" && [[ "$seen" != *" $ip "* ]]; then
                seen+="$ip "
                out+="${out:+$'\n'}$ip"
            fi
        done < <(printf '%s' "$resp" | grep -oE '"data":"[0-9.]+"' | cut -d'"' -f4 || true)
        [ -n "$out" ] && { printf '%s\n' "$out"; return 0; }
    done
    return 1
}

lookup_ip_country() {
    local _li_ip="$1" _li_out="$2" _li_now _li_cached='' _li_resp _li_cc='' _li_tmp
    now_epoch_var _li_now
    if [ -r "$GEO_CACHE_FILE" ]; then
        _li_cached="$(awk -F'\t' -v ip="$_li_ip" -v now="$_li_now" '$1==ip && (now - $3) < 86400 {print $2; exit}' "$GEO_CACHE_FILE" 2>/dev/null || true)"
        if [[ "$_li_cached" =~ ^[A-Z]{2}$ ]]; then
            printf -v "$_li_out" '%s' "$_li_cached"
            return 0
        fi
    fi

    _li_resp="$(curl -fsSL --connect-timeout 4 --max-time 6 "https://ipwho.is/${_li_ip}" 2>/dev/null || true)"
    if [[ "$_li_resp" == *'"success":true'* ]]; then
        _li_cc="$(printf '%s' "$_li_resp" | grep -oE '"country_code":"[A-Z]{2}"' | head -n1 | cut -d'"' -f4 || true)"
    fi
    if ! [[ "$_li_cc" =~ ^[A-Z]{2}$ ]]; then
        _li_resp="$(curl -fsSL --connect-timeout 4 --max-time 6 "https://ipinfo.io/${_li_ip}/country" 2>/dev/null | tr -d '[:space:]' || true)"
        [[ "$_li_resp" =~ ^[A-Z]{2}$ ]] && _li_cc="$_li_resp"
    fi
    [[ "$_li_cc" =~ ^[A-Z]{2}$ ]] || return 1

    mkdir -p "$CONFIG_DIR"
    _li_tmp="$(mktemp "$CONFIG_DIR/geo.XXXXXX")"
    {
        if [ -r "$GEO_CACHE_FILE" ]; then
            awk -F'\t' -v ip="$_li_ip" -v now="$_li_now" '$1 != ip && (now - $3) < 86400' "$GEO_CACHE_FILE" 2>/dev/null | tail -n 199 || true
        fi
        printf '%s\t%s\t%s\n' "$_li_ip" "$_li_cc" "$_li_now"
    } > "$_li_tmp"
    mv "$_li_tmp" "$GEO_CACHE_FILE"
    printf -v "$_li_out" '%s' "$_li_cc"
    return 0
}

preflight_url_cn() {
    local _pf_url="$1" _pf_out="$2" _pf_host='' _pf_port='' _pf_ip='' _pf_cc='' _pf_seen=' ' _pf_non_cn=0 _pf_checked=0 _pf_first_doh=''
    local -a _pf_sys_ips=() _pf_doh_ips=()
    extract_url_host_port "$_pf_url" _pf_host _pf_port
    [ -n "$_pf_host" ] || return 1

    if is_global_ipv4 "$_pf_host"; then
        if lookup_ip_country "$_pf_host" _pf_cc; then
            [ "$_pf_cc" = CN ] || return 1
            printf -v "$_pf_out" '%s' "$_pf_host"
            return 0
        fi
        [ "$DOWNLOAD_CN_STRICT" != true ] && { printf -v "$_pf_out" '%s' "$_pf_host"; return 0; }
        return 1
    fi

    if have getent; then
        while IFS= read -r _pf_ip; do
            if is_global_ipv4 "$_pf_ip" && [[ "$_pf_seen" != *" $_pf_ip "* ]]; then
                _pf_seen+="$_pf_ip "
                _pf_sys_ips+=("$_pf_ip")
            fi
        done < <(getent ahostsv4 "$_pf_host" 2>/dev/null | awk '{print $1}' || true)
    fi

    for _pf_ip in "${_pf_sys_ips[@]}"; do
        [ "$_pf_checked" -lt 3 ] || break
        _pf_checked=$((_pf_checked + 1))
        if lookup_ip_country "$_pf_ip" _pf_cc; then
            if [ "$_pf_cc" = CN ]; then
                printf -v "$_pf_out" '%s' "$_pf_ip"
                return 0
            fi
            _pf_non_cn=1
        fi
    done

    # 若系统 DNS 未返回确认的中国大陆 IP（可能为 Fake-IP / 海外解析 / DNS 污染），改用阿里 DoH 校验
    while IFS= read -r _pf_ip; do
        [ -n "$_pf_ip" ] || continue
        [ -n "$_pf_first_doh" ] || _pf_first_doh="$_pf_ip"
        _pf_doh_ips+=("$_pf_ip")
    done < <(resolve_host_alidns_doh "$_pf_host" || true)

    _pf_checked=0
    for _pf_ip in "${_pf_doh_ips[@]}"; do
        [ "$_pf_checked" -lt 4 ] || break
        _pf_checked=$((_pf_checked + 1))
        if lookup_ip_country "$_pf_ip" _pf_cc; then
            if [ "$_pf_cc" = CN ]; then
                printf -v "$_pf_out" '%s' "$_pf_ip"
                return 0
            fi
            _pf_non_cn=1
        fi
    done

    if [ "$_pf_non_cn" -eq 0 ] && [ "$DOWNLOAD_CN_STRICT" != true ]; then
        if [ -n "$_pf_first_doh" ]; then
            log "GeoIP 查询暂不可达，采用阿里 DoH 解析 IP：$_pf_host -> $_pf_first_doh"
            printf -v "$_pf_out" '%s' "$_pf_first_doh"
            return 0
        elif [ "${#_pf_sys_ips[@]}" -gt 0 ]; then
            log "GeoIP 查询暂不可达，沿用系统解析 IP：$_pf_host -> ${_pf_sys_ips[0]}"
            printf -v "$_pf_out" '%s' "${_pf_sys_ips[0]}"
            return 0
        fi
    fi
    return 1
}

source_in_cooldown() {
    local url="$1" now="$2" until
    [ -r "$SOURCE_HEALTH_FILE" ] || return 1
    until="$(awk -F'\t' -v u="$url" '$1==u {print $2; exit}' "$SOURCE_HEALTH_FILE" 2>/dev/null || true)"
    is_uint "${until:-}" && [ "$until" -gt "$now" ]
}

mark_source_cooldown() {
    local url="$1" until="$2" reason="$3" now tmp
    now_epoch_var now
    mkdir -p "$CONFIG_DIR"
    tmp="$(mktemp "$CONFIG_DIR/srchealth.XXXXXX")"
    {
        if [ -r "$SOURCE_HEALTH_FILE" ]; then
            awk -F'\t' -v u="$url" -v now="$now" '$1 != u && $2 > now' "$SOURCE_HEALTH_FILE" 2>/dev/null || true
        fi
        printf '%s\t%s\t%s\n' "$url" "$until" "$reason"
    } > "$tmp"
    mv "$tmp" "$SOURCE_HEALTH_FILE"
}

clear_source_cooldown() {
    local url="$1" now tmp
    [ -r "$SOURCE_HEALTH_FILE" ] || return 0
    now_epoch_var now
    tmp="$(mktemp "$CONFIG_DIR/srchealth.XXXXXX")"
    awk -F'\t' -v u="$url" -v now="$now" '$1 != u && $2 > now' "$SOURCE_HEALTH_FILE" 2>/dev/null > "$tmp" || true
    mv "$tmp" "$SOURCE_HEALTH_FILE"
}

build_candidate_urls() {
    local seen='|' u
    local -a backups=()
    if [ -n "${DOWNLOAD_URL:-}" ]; then
        seen+="$DOWNLOAD_URL|"
        printf '%s\n' "$DOWNLOAD_URL"
    fi
    if [ -n "${DOWNLOAD_BACKUP_URLS:-}" ]; then
        IFS=',' read -ra backups <<< "$DOWNLOAD_BACKUP_URLS"
        for u in "${backups[@]}"; do
            if [ -n "$u" ] && [[ "$seen" != *"|$u|"* ]]; then
                seen+="$u|"
                printf '%s\n' "$u"
            fi
        done
    fi
}

valid_rate_stages_str() {
    local label="$1" stages_str="$2" stage rate seconds
    local -a stages=()
    IFS=',' read -ra stages <<< "$stages_str"
    if [ "${#stages[@]}" -eq 0 ]; then
        echo "配置错误：${label} 不能为空" >&2
        return 1
    fi
    for stage in "${stages[@]}"; do
        if [[ "$stage" != *:* ]]; then
            echo "配置错误：${label} 格式错误：$stage" >&2
            return 1
        fi
        rate="${stage%%:*}"; seconds="${stage#*:}"
        if ! is_num "$rate" || ! awk -v x="$rate" 'BEGIN { exit !(x > 0) }'; then
            echo "配置错误：${label} 速率必须大于 0：$stage" >&2
            return 1
        fi
        if ! is_uint "$seconds"; then
            echo "配置错误：${label} 持续时间必须是整数：$stage" >&2
            return 1
        fi
    done
    return 0
}

valid_peak_window() {
    local win_str="$1" win sh sm eh em smin emin
    local -a windows=()
    [ -n "$win_str" ] || return 1
    IFS=',' read -ra windows <<< "$win_str"
    [ "${#windows[@]}" -gt 0 ] || return 1
    for win in "${windows[@]}"; do
        [[ "$win" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]-([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || return 1
        sh="${win%%:*}"
        sm="${win#*:}"; sm="${sm%%-*}"
        eh="${win#*-}"; eh="${eh%%:*}"
        em="${win##*:}"
        smin=$((10#$sh * 60 + 10#$sm))
        emin=$((10#$eh * 60 + 10#$em))
        [ "$smin" -ne "$emin" ] || return 1
    done
    return 0
}

validate_config() {
    local err=0
    if [[ "$DIRECTION" != egress && "$DIRECTION" != both ]]; then
        echo "配置错误：DIRECTION 必须是 egress 或 both" >&2; err=1
    fi
    if [[ "$QDISC_TYPE" != auto && "$QDISC_TYPE" != cake && "$QDISC_TYPE" != tbf ]]; then
        echo "配置错误：QDISC_TYPE 必须是 auto、cake 或 tbf" >&2; err=1
    fi
    if ! is_uint "$CAKE_RTT_MS" || [ "$CAKE_RTT_MS" -lt 1 ] || [ "$CAKE_RTT_MS" -gt 1000 ]; then
        echo "配置错误：CAKE_RTT_MS 必须是 1 到 1000 的整数" >&2; err=1
    fi
    if [[ "$CAKE_OVERHEAD" != ethernet && "$CAKE_OVERHEAD" != none ]]; then
        echo "配置错误：CAKE_OVERHEAD 必须是 ethernet 或 none" >&2; err=1
    fi
    if [[ "$PEAK_ENABLED" != true && "$PEAK_ENABLED" != false ]]; then
        echo "配置错误：PEAK_ENABLED 必须是 true 或 false" >&2; err=1
    fi
    if ! valid_peak_window "$PEAK_WINDOW"; then
        echo "配置错误：PEAK_WINDOW 须为 HH:MM-HH:MM（支持逗号分隔，且起止时间不能相同）" >&2; err=1
    fi
    if [[ "$PEAK_DOWNLOAD_MODE" != normal && "$PEAK_DOWNLOAD_MODE" != half && "$PEAK_DOWNLOAD_MODE" != pause ]]; then
        echo "配置错误：PEAK_DOWNLOAD_MODE 必须是 normal、half 或 pause" >&2; err=1
    fi
    if [[ "$RETRANS_ENABLED" != true && "$RETRANS_ENABLED" != false ]]; then
        echo "配置错误：RETRANS_ENABLED 必须是 true 或 false" >&2; err=1
    fi
    if ! is_uint "$RETRANS_WINDOW_SECONDS" || [ "$RETRANS_WINDOW_SECONDS" -lt 10 ] || [ "$RETRANS_WINDOW_SECONDS" -gt 120 ]; then
        echo "配置错误：RETRANS_WINDOW_SECONDS 必须是 10 到 120 的整数" >&2; err=1
    fi
    if ! is_num "$RETRANS_MIN_RATE_MBPS"; then
        echo "配置错误：RETRANS_MIN_RATE_MBPS 必须是非负数字" >&2; err=1
    fi
    if ! is_uint "$RETRANS_MIN_OUTSEGS" || [ "$RETRANS_MIN_OUTSEGS" -lt 1 ]; then
        echo "配置错误：RETRANS_MIN_OUTSEGS 必须是正整数" >&2; err=1
    fi
    if ! is_num "$RETRANS_TRIGGER_PCT" || ! is_num "$RETRANS_CLEAR_PCT"; then
        echo "配置错误：RETRANS_TRIGGER_PCT 和 RETRANS_CLEAR_PCT 必须是非负数字" >&2; err=1
    elif ! awk -v t="$RETRANS_TRIGGER_PCT" -v c="$RETRANS_CLEAR_PCT" 'BEGIN { exit !(t > c && t <= 100) }'; then
        echo "配置错误：RETRANS_TRIGGER_PCT 必须大于 RETRANS_CLEAR_PCT 且不超过 100" >&2; err=1
    fi
    if ! is_uint "$RETRANS_TRIGGER_SECONDS" || [ "$RETRANS_TRIGGER_SECONDS" -lt 1 ]; then
        echo "配置错误：RETRANS_TRIGGER_SECONDS 必须是正整数" >&2; err=1
    fi
    if ! is_num "$RETRANS_EMERGENCY_MBPS"; then
        echo "配置错误：RETRANS_EMERGENCY_MBPS 必须是非负数字（0 表示不额外压低速率）" >&2; err=1
    fi
    if [[ "$TRAFFIC_STATS_MODE" != interface && "$TRAFFIC_STATS_MODE" != port ]]; then
        echo "配置错误：TRAFFIC_STATS_MODE 必须是 interface 或 port" >&2; err=1
    fi
    if ! valid_port_list "$PROXY_PORTS"; then
        echo "配置错误：PROXY_PORTS 必须是逗号分隔且不重复的 1 到 65535 端口" >&2; err=1
    fi
    if [ "$TRAFFIC_STATS_MODE" = port ] && ! have nft; then
        echo "配置错误：端口统计模式需要 nftables（nft 命令）" >&2; err=1
    fi
    if [[ "$DOWNLOAD_ENABLED" != true && "$DOWNLOAD_ENABLED" != false ]]; then
        echo "配置错误：DOWNLOAD_ENABLED 必须是 true 或 false" >&2; err=1
    fi
    if [[ "$ALERT_ENABLED" != true && "$ALERT_ENABLED" != false ]]; then
        echo "配置错误：ALERT_ENABLED 必须是 true 或 false" >&2; err=1
    fi
    if ! is_num "$ALERT_LOW_MBPS" || ! awk -v x="$ALERT_LOW_MBPS" 'BEGIN {exit !(x > 0 && x <= 20)}'; then
        echo "配置错误：ALERT_LOW_MBPS 必须在 (0, 20] Mbps" >&2; err=1
    fi
    if ! is_uint "$ALERT_DURATION_SECONDS" || [ "$ALERT_DURATION_SECONDS" -lt 15 ] || [ "$ALERT_DURATION_SECONDS" -gt 600 ]; then
        echo "配置错误：ALERT_DURATION_SECONDS 必须在 15 到 600 秒" >&2; err=1
    fi
    if ! is_uint "$ALERT_COOLDOWN_SECONDS" || [ "$ALERT_COOLDOWN_SECONDS" -lt 60 ]; then
        echo "配置错误：ALERT_COOLDOWN_SECONDS 必须不少于 60 秒" >&2; err=1
    fi
    if [ -n "$ALERT_WECOM_WEBHOOK" ] && ! [[ "$ALERT_WECOM_WEBHOOK" =~ ^https://qyapi\.weixin\.qq\.com/cgi-bin/webhook/send\?key=[A-Za-z0-9_-]+$ ]]; then
        echo "配置错误：ALERT_WECOM_WEBHOOK 必须是企业微信机器人完整 HTTPS 地址" >&2; err=1
    fi
    if [[ "$ALERT_WECOM_MODE" != webhook && "$ALERT_WECOM_MODE" != app ]]; then
        echo "配置错误：ALERT_WECOM_MODE 必须是 webhook 或 app" >&2; err=1
    fi
    if [ "$ALERT_WECOM_MODE" = app ] && { ! have python3 || [ ! -r "$ALERT_WECOM_APP_FILE" ]; }; then
        echo "配置错误：自建应用模式需要 python3 和可读的 $ALERT_WECOM_APP_FILE" >&2; err=1
    fi
    if [[ "$RECOVERY_MODE" != gradual && "$RECOVERY_MODE" != reset ]]; then
        echo "配置错误：RECOVERY_MODE 必须是 gradual 或 reset" >&2; err=1
    fi
    if ! is_uint "$RECOVERY_SECONDS" || [ "$RECOVERY_SECONDS" -le 0 ]; then
        echo "配置错误：RECOVERY_SECONDS 必须是大于 0 的整数" >&2; err=1
    fi
    if ! is_num "$ACTIVE_RATE_MBPS"; then
        echo "配置错误：ACTIVE_RATE_MBPS 必须是非负数字" >&2; err=1
    fi
    if ! is_num "$RECOVERY_RATE_MBPS"; then
        echo "配置错误：RECOVERY_RATE_MBPS 必须是非负数字" >&2; err=1
    fi
    if is_num "$ACTIVE_RATE_MBPS" && is_num "$RECOVERY_RATE_MBPS"; then
        if ! awk -v a="$ACTIVE_RATE_MBPS" -v r="$RECOVERY_RATE_MBPS" 'BEGIN { exit !(a >= r) }'; then
            echo "配置错误：ACTIVE_RATE_MBPS ($ACTIVE_RATE_MBPS) 必须大于或等于 RECOVERY_RATE_MBPS ($RECOVERY_RATE_MBPS)" >&2; err=1
        fi
    fi
    if ! is_num "$RECOVERY_DECAY_RATIO" || ! awk -v x="$RECOVERY_DECAY_RATIO" 'BEGIN { exit !(x > 0 && x <= 10) }'; then
        echo "配置错误：RECOVERY_DECAY_RATIO 必须在 (0, 10] 之间" >&2; err=1
    fi
    if ! is_uint "$MAX_DOWNLOAD_BYTES_PER_HOUR"; then
        echo "配置错误：MAX_DOWNLOAD_BYTES_PER_HOUR 必须是非负整数" >&2; err=1
    fi
    if ! is_uint "$DOWNLOAD_TIMEOUT_SECONDS"; then
        echo "配置错误：DOWNLOAD_TIMEOUT_SECONDS 必须是非负整数" >&2; err=1
    fi
    if [ -n "$DOWNLOAD_RATE_LIMIT" ] && ! is_uint "$DOWNLOAD_RATE_LIMIT"; then
        echo "配置错误：DOWNLOAD_RATE_LIMIT 必须是非负整数或留空" >&2; err=1
    fi
    if ! is_uint "$DOWNLOAD_JITTER_MIN_PCT" || [ "$DOWNLOAD_JITTER_MIN_PCT" -lt 20 ] || [ "$DOWNLOAD_JITTER_MIN_PCT" -gt 100 ]; then
        echo "配置错误：DOWNLOAD_JITTER_MIN_PCT 必须是 20 到 100 的整数" >&2; err=1
    fi
    if ! is_uint "$DOWNLOAD_COOLDOWN_SECONDS" || [ "$DOWNLOAD_COOLDOWN_SECONDS" -gt 300 ]; then
        echo "配置错误：DOWNLOAD_COOLDOWN_SECONDS 必须是 0 到 300 的整数" >&2; err=1
    fi
    if [[ "$DOWNLOAD_BUSY_AVOID" != true && "$DOWNLOAD_BUSY_AVOID" != false ]]; then
        echo "配置错误：DOWNLOAD_BUSY_AVOID 必须是 true 或 false" >&2; err=1
    fi
    if [[ "$DOWNLOAD_CONGESTION_BACKOFF" != true && "$DOWNLOAD_CONGESTION_BACKOFF" != false ]]; then
        echo "配置错误：DOWNLOAD_CONGESTION_BACKOFF 必须是 true 或 false" >&2; err=1
    fi
    if [[ "$DOWNLOAD_CN_PREFLIGHT" != true && "$DOWNLOAD_CN_PREFLIGHT" != false ]]; then
        echo "配置错误：DOWNLOAD_CN_PREFLIGHT 必须是 true 或 false" >&2; err=1
    fi
    if [[ "$DOWNLOAD_CN_STRICT" != true && "$DOWNLOAD_CN_STRICT" != false ]]; then
        echo "配置错误：DOWNLOAD_CN_STRICT 必须是 true 或 false" >&2; err=1
    fi
    if ! valid_backup_urls "$DOWNLOAD_BACKUP_URLS"; then
        echo "配置错误：DOWNLOAD_BACKUP_URLS 必须是逗号分隔的有效 https:// URL（或留空）" >&2; err=1
    fi
    if ! is_uint "$DOWNLOAD_CONGESTION_RATIO_PCT" || [ "$DOWNLOAD_CONGESTION_RATIO_PCT" -lt 10 ] || [ "$DOWNLOAD_CONGESTION_RATIO_PCT" -gt 90 ]; then
        echo "配置错误：DOWNLOAD_CONGESTION_RATIO_PCT 必须是 10 到 90 的整数" >&2; err=1
    fi
    if ! is_uint "$DOWNLOAD_CONGESTION_SLOW_BATCHES" || [ "$DOWNLOAD_CONGESTION_SLOW_BATCHES" -lt 1 ] || [ "$DOWNLOAD_CONGESTION_SLOW_BATCHES" -gt 20 ]; then
        echo "配置错误：DOWNLOAD_CONGESTION_SLOW_BATCHES 必须是 1 到 20 的整数" >&2; err=1
    fi
    if ! is_uint "$DOWNLOAD_CONGESTION_COOLDOWN_SECONDS" || [ "$DOWNLOAD_CONGESTION_COOLDOWN_SECONDS" -gt 7200 ]; then
        echo "配置错误：DOWNLOAD_CONGESTION_COOLDOWN_SECONDS 必须是 0 到 7200 的整数" >&2; err=1
    fi
    if ! is_num "$DOWNLOAD_RX_FRACTION" || ! awk -v x="$DOWNLOAD_RX_FRACTION" 'BEGIN { exit !(x >= 0 && x <= 10) }'; then
        echo "配置错误：DOWNLOAD_RX_FRACTION 必须在 0 到 10 之间" >&2; err=1
    fi
    if [ "$DOWNLOAD_ENABLED" = true ]; then
        if [ -z "$DOWNLOAD_URL" ] || ! valid_url "$DOWNLOAD_URL"; then
            echo "配置错误：DOWNLOAD_URL 必须是有效的 https:// URL（不含空白或引号）" >&2; err=1
        fi
    fi
    valid_rate_stages_str "RATE_STAGES" "$RATE_STAGES" || err=1
    valid_rate_stages_str "PEAK_RATE_STAGES" "$PEAK_RATE_STAGES" || err=1
    return "$err"
}

detect_iface() {
    if [ -n "$IFACE" ]; then
        ip link show dev "$IFACE" >/dev/null 2>&1 || { echo "网卡不存在：$IFACE" >&2; return 1; }
        printf '%s' "$IFACE"
        return 0
    fi
    ip route show default 2>/dev/null | awk 'NR==1 {for (i=1;i<=NF;i++) if ($i=="dev") {print $(i+1); exit}}'
}

read_counters_vars() {
    local iface="$1" line rest rx tx _
    while IFS= read -r line; do
        line="${line#"${line%%[![:space:]]*}"}"
        if [[ "$line" == "$iface:"* ]]; then
            rest="${line#*:}"
            IFS=$' \t' read -r rx _ _ _ _ _ _ _ tx _ <<< "$rest"
            is_uint "${rx:-}" || rx=0
            is_uint "${tx:-}" || tx=0
            printf -v "$2" '%s' "$rx"
            printf -v "$3" '%s' "$tx"
            return 0
        fi
    done < /proc/net/dev
    printf -v "$2" '0'
    printf -v "$3" '0'
}

read_tcp_snmp_vars() {
    local line seen_header=0 i out_idx=-1 ret_idx=-1
    local -a headers values
    [ -r /proc/net/snmp ] || return 1
    while IFS= read -r line; do
        if [[ "$line" == Tcp:* ]]; then
            if [ "$seen_header" -eq 0 ]; then
                IFS=$' \t' read -ra headers <<< "$line"
                for i in "${!headers[@]}"; do
                    [ "${headers[$i]}" = OutSegs ] && out_idx="$i"
                    [ "${headers[$i]}" = RetransSegs ] && ret_idx="$i"
                done
                seen_header=1
            else
                [ "$out_idx" -ge 0 ] && [ "$ret_idx" -ge 0 ] || return 1
                IFS=$' \t' read -ra values <<< "$line"
                is_uint "${values[$out_idx]:-}" && is_uint "${values[$ret_idx]:-}" || return 1
                printf -v "$1" '%s' "${values[$out_idx]}"
                printf -v "$2" '%s' "${values[$ret_idx]}"
                return 0
            fi
        fi
    done < /proc/net/snmp
    return 1
}

port_list_label() {
    printf '%s' "${PROXY_PORTS//,/, }"
}

setup_port_counters() {
    local iface="$1" port
    local -a ports
    IFS=',' read -ra ports <<< "$PROXY_PORTS"
    nft list table inet "$NFT_STATS_TABLE" >/dev/null 2>&1 || nft add table inet "$NFT_STATS_TABLE"
    nft list counter inet "$NFT_STATS_TABLE" proxy_rx >/dev/null 2>&1 || nft add counter inet "$NFT_STATS_TABLE" proxy_rx
    nft list counter inet "$NFT_STATS_TABLE" proxy_tx >/dev/null 2>&1 || nft add counter inet "$NFT_STATS_TABLE" proxy_tx
    nft list chain inet "$NFT_STATS_TABLE" input >/dev/null 2>&1 || nft add chain inet "$NFT_STATS_TABLE" input '{ type filter hook input priority 0; policy accept; }'
    nft list chain inet "$NFT_STATS_TABLE" output >/dev/null 2>&1 || nft add chain inet "$NFT_STATS_TABLE" output '{ type filter hook output priority 0; policy accept; }'
    nft flush chain inet "$NFT_STATS_TABLE" input
    nft flush chain inet "$NFT_STATS_TABLE" output
    for port in "${ports[@]}"; do
        nft add rule inet "$NFT_STATS_TABLE" input iifname "$iface" tcp dport "$port" ct direction original counter name proxy_rx
        nft add rule inet "$NFT_STATS_TABLE" input iifname "$iface" udp dport "$port" ct direction original counter name proxy_rx
        nft add rule inet "$NFT_STATS_TABLE" output oifname "$iface" tcp sport "$port" ct direction reply counter name proxy_tx
        nft add rule inet "$NFT_STATS_TABLE" output oifname "$iface" udp sport "$port" ct direction reply counter name proxy_tx
    done
}

cleanup_port_counters() {
    if have nft; then
        nft delete table inet "$NFT_STATS_TABLE" 2>/dev/null || true
    fi
}

read_port_counters_vars() {
    local out rx='' tx=''
    out="$(nft list table inet "$NFT_STATS_TABLE" 2>/dev/null || true)"
    [ -n "$out" ] || return 1
    IFS=' ' read -r rx tx <<< "$(printf '%s\n' "$out" | awk '
        /counter[[:space:]]+proxy_rx/ { target="rx" }
        /counter[[:space:]]+proxy_tx/ { target="tx" }
        /\}/ { target="" }
        /bytes[[:space:]]+[0-9]+/ {
            for (i=1; i<NF; i++) if ($i == "bytes") {
                if (target == "rx") rx=$(i+1)
                else if (target == "tx") tx=$(i+1)
            }
        }
        END { if (rx != "" && tx != "") print rx, tx }
    ')"
    is_uint "${rx:-}" && is_uint "${tx:-}" || return 1
    printf -v "$1" '%s' "$rx"
    printf -v "$2" '%s' "$tx"
}

read_stats_counters_vars() {
    local iface="$1"
    if [ "$TRAFFIC_STATS_MODE" = port ]; then
        local port_rx port_tx estimated
        read_port_counters_vars port_rx port_tx || return 1
        # 代理转发的远端连接不使用监听端口，客户端双向字节之和近似代理完整链路的各方向流量。
        estimated=$((port_rx + port_tx))
        printf -v "$2" '%s' "$estimated"
        printf -v "$3" '%s' "$estimated"
    else
        read_counters_vars "$iface" "$2" "$3"
    fi
}

stats_identity() {
    local iface="$1"
    if [ "$TRAFFIC_STATS_MODE" = port ]; then
        printf 'port:%s:%s' "$iface" "$PROXY_PORTS"
    else
        printf 'interface:%s' "$iface"
    fi
}

rate_to_tc() {
    awk -v rate="$1" 'BEGIN { printf "%.3fmbit", rate }'
}

setup_ifb_ingress() {
    local iface="$1"
    if ! ip link show ifb-at >/dev/null 2>&1; then
        modprobe ifb numifbs=1 2>/dev/null || true
        ip link add ifb-at type ifb 2>/dev/null || true
    fi
    ip link set dev ifb-at up
    tc qdisc replace dev "$iface" handle ffff: ingress
    if ! tc filter replace dev "$iface" parent ffff: protocol all pref 1 handle 1 flower action mirred egress redirect dev ifb-at 2>/dev/null; then
        tc filter del dev "$iface" parent ffff: pref 1 2>/dev/null || true
        tc filter add dev "$iface" parent ffff: protocol all pref 1 u32 match u32 0 0 action mirred egress redirect dev ifb-at
    fi
    IFB_INITIALIZED=1
}

apply_qdisc_on_dev() {
    local dev="$1" tc_rate="$2" burst="$3" preferred_leaf=''
    local -a cake_args
    if [ "$EFFECTIVE_QDISC" = cake ]; then
        if [ "$ACTIVE_CAKE_MODE" != basic ]; then
            cake_args=(besteffort triple-isolate nonat nowash no-ack-filter split-gso rtt "${CAKE_RTT_MS}ms")
            [ "$CAKE_OVERHEAD" = ethernet ] && cake_args+=(ethernet)
            if tc qdisc change dev "$dev" root handle 1: cake bandwidth "$tc_rate" "${cake_args[@]}" 2>/dev/null; then
                ACTIVE_CAKE_MODE="full"
                ACTIVE_QDISC_LABEL="cake"
                return 0
            fi
            if tc qdisc replace dev "$dev" root handle 1: cake bandwidth "$tc_rate" "${cake_args[@]}" 2>/dev/null; then
                ACTIVE_CAKE_MODE="full"
                ACTIVE_QDISC_LABEL="cake"
                return 0
            fi
            [ "$ACTIVE_CAKE_MODE" = full ] && return 1 || ACTIVE_CAKE_MODE="basic"
        fi
        if tc qdisc change dev "$dev" root handle 1: cake bandwidth "$tc_rate" besteffort 2>/dev/null; then
            ACTIVE_QDISC_LABEL="cake"
            return 0
        fi
        if tc qdisc replace dev "$dev" root handle 1: cake bandwidth "$tc_rate" besteffort 2>/dev/null; then
            ACTIVE_QDISC_LABEL="cake"
            return 0
        fi
        EFFECTIVE_QDISC="tbf"
        log "网卡 $dev 不支持 CAKE 队列，自动回退至 TBF + FQ/FQ-CoDel"
    fi

    if tc qdisc change dev "$dev" root handle 1: tbf rate "$tc_rate" burst "${burst}b" latency 50ms 2>/dev/null; then
        [ "$ACTIVE_QDISC_LABEL" != none ] || ACTIVE_QDISC_LABEL="tbf"
        return 0
    fi
    tc qdisc replace dev "$dev" root handle 1: tbf rate "$tc_rate" burst "${burst}b" latency 50ms
    preferred_leaf="$(cat /proc/sys/net/core/default_qdisc 2>/dev/null || true)"
    if [ "$dev" != ifb-at ] && [ "$preferred_leaf" = fq ]; then
        if tc qdisc replace dev "$dev" parent 1:1 handle 10: fq 2>/dev/null; then
            ACTIVE_QDISC_LABEL="tbf+fq"
            return 0
        fi
    fi
    if tc qdisc replace dev "$dev" parent 1:1 handle 10: fq_codel 2>/dev/null; then
        ACTIVE_QDISC_LABEL="tbf+fq_codel"
    elif tc qdisc replace dev "$dev" parent 1:1 handle 10: fq 2>/dev/null; then
        ACTIVE_QDISC_LABEL="tbf+fq"
    else
        ACTIVE_QDISC_LABEL="tbf"
    fi
}

qdisc_present_on_dev() {
    local dev="$1" out
    out="$(tc qdisc show dev "$dev" root 2>/dev/null || true)"
    if [ "$EFFECTIVE_QDISC" = cake ]; then
        [[ "$out" == *"qdisc cake"* ]]
    else
        [[ "$out" == *"qdisc tbf"* ]]
    fi
}

apply_rate() {
    local iface="$1" rate="$2"
    local tc_rate burst
    tc_rate="$(rate_to_tc "$rate")"
    # 最小突发 64 KiB，避免 KVM/云主机虚拟网卡 GSO/TSO 超级包在低速下被 TBF 丢弃。
    burst="$(awk -v r="$rate" 'BEGIN {b=r*1000000/8/10; if (b<65536) b=65536; if (b>1048576) b=1048576; printf "%d", b}')"

    if [ -z "$EFFECTIVE_QDISC" ]; then
        if [ "$QDISC_TYPE" = cake ] || [ "$QDISC_TYPE" = auto ]; then
            modprobe sch_cake 2>/dev/null || true
            EFFECTIVE_QDISC="cake"
        else
            EFFECTIVE_QDISC="tbf"
        fi
    fi

    apply_qdisc_on_dev "$iface" "$tc_rate" "$burst"

    if [ "$DIRECTION" = both ]; then
        if [ "$IFB_INITIALIZED" -eq 0 ] || ! ip link show ifb-at >/dev/null 2>&1; then
            setup_ifb_ingress "$iface"
        fi
        apply_qdisc_on_dev ifb-at "$tc_rate" "$burst"
    fi
}

cleanup_tc() {
    local iface="$1"
    [ -n "$iface" ] || return 0
    tc qdisc del dev "$iface" root 2>/dev/null || true
    tc filter del dev "$iface" parent ffff: 2>/dev/null || true
    tc qdisc del dev "$iface" ingress 2>/dev/null || true
    tc qdisc del dev ifb-at root 2>/dev/null || true
    ip link del ifb-at 2>/dev/null || true
    IFB_INITIALIZED=0
}

stage_rate() {
    local elapsed="$1" stages_str="${2:-$RATE_STAGES}" stage rate seconds total=0
    local -a stages
    IFS=',' read -ra stages <<< "$stages_str"
    for stage in "${stages[@]}"; do
        rate="${stage%%:*}"; seconds="${stage#*:}"
        if [ "$seconds" -eq 0 ] || [ "$elapsed" -lt $((total + seconds)) ]; then
            printf '%s' "$rate"
            return
        fi
        total=$((total + seconds))
    done
    printf '%s' "${stages[-1]%%:*}"
}

finite_stage_seconds() {
    local stages_str="${1:-$RATE_STAGES}" stage seconds total=0
    local -a stages
    IFS=',' read -ra stages <<< "$stages_str"
    for stage in "${stages[@]}"; do
        seconds="${stage#*:}"
        if [ "$seconds" -eq 0 ]; then
            break
        fi
        total=$((total + seconds))
    done
    printf '%s' "$total"
}

advance_one_stage_elapsed_cs() {
    local elapsed="$1" stages_str="${2:-$RATE_STAGES}" stage seconds total=0
    local -a stages
    IFS=',' read -ra stages <<< "$stages_str"
    for stage in "${stages[@]}"; do
        seconds="${stage#*:}"
        if [ "$seconds" -eq 0 ]; then
            printf '%s' "$((elapsed * 100))"
            return
        fi
        total=$((total + seconds))
        if [ "$elapsed" -lt "$total" ]; then
            printf '%s' "$((total * 100))"
            return
        fi
    done
    printf '%s' "$((elapsed * 100))"
}

state_init_defaults() {
    ST_STATS_SCHEMA=0
    ST_STATS_IDENTITY=''
    ST_CURRENT_RATE='none'
    ST_ACTIVE_QDISC='none'
    ST_ACTIVE_PROFILE='offpeak'
    ST_ACTIVE_SECONDS=0
    ST_RETRANS_PCT='0.0'
    ST_RETRANS_ALERT=0
    ST_LAST_STATS_RX=0
    ST_LAST_STATS_TX=0
    ST_HOUR=0
    ST_HOUR_START_EPOCH=0
    ST_HOUR_ACCUM_RX=0
    ST_HOUR_ACCUM_TX=0
    ST_HOUR_DOWNLOAD_BYTES=0
    ST_MONTH=0
    ST_MONTH_START_EPOCH=0
    ST_MONTH_ACCUM_RX=0
    ST_MONTH_ACCUM_TX=0
    ST_MONTH_DOWNLOAD_BYTES=0
    ST_MONTH_DOWNLOAD_CHECKS=0
    ST_DOWNLOAD_LAST_STATUS='未检查'
    ST_DOWNLOAD_LAST_DEFICIT_BYTES=0
    ST_DOWNLOAD_LAST_BYTES=0
    ST_DOWNLOAD_LAST_CHECK_EPOCH=0
    ST_DOWNLOAD_LAST_FINISHED_EPOCH=0
    ST_DOWNLOAD_LAST_CHECK_HOUR=''
    ST_DOWNLOAD_TOTAL_BYTES=0
    ST_DOWNLOAD_NEXT_CHECK_EPOCH=0
    ST_DOWNLOAD_COOLDOWN_UNTIL=0
    ST_BW_LAST_ALERT_TYPE='无'
    ST_BW_LAST_ALERT_EPOCH=0
    ST_BW_LAST_ALERT_DETAIL='无'
    ST_BW_LAST_SENT_EPOCH=0
    ST_BW_OUT_ACTIVE=0
    ST_BW_OUT_START_EPOCH=0
    ST_BW_IN_ACTIVE=0
    ST_BW_IN_START_EPOCH=0
    # 兼容 v1.6.x 旧状态字段，用于无缝迁移
    ST_LEGACY_HOUR_START_RX=0
    ST_LEGACY_HOUR_START_TX=0
    ST_LEGACY_MONTH_START_RX=0
    ST_LEGACY_MONTH_START_TX=0
}

state_load_all() {
    state_init_defaults
    [ -f "$STATE_FILE" ] || return 0
    local k v
    while IFS='=' read -r k v; do
        case "$k" in
            STATS_SCHEMA) ST_STATS_SCHEMA="$v" ;;
            STATS_IDENTITY) ST_STATS_IDENTITY="$v" ;;
            CURRENT_RATE) ST_CURRENT_RATE="$v" ;;
            ACTIVE_QDISC) ST_ACTIVE_QDISC="$v" ;;
            ACTIVE_PROFILE) ST_ACTIVE_PROFILE="$v" ;;
            ACTIVE_SECONDS) ST_ACTIVE_SECONDS="$v" ;;
            RETRANS_PCT) ST_RETRANS_PCT="$v" ;;
            RETRANS_ALERT) ST_RETRANS_ALERT="$v" ;;
            LAST_STATS_RX) ST_LAST_STATS_RX="$v" ;;
            LAST_STATS_TX) ST_LAST_STATS_TX="$v" ;;
            HOUR) ST_HOUR="$v" ;;
            HOUR_START_EPOCH) ST_HOUR_START_EPOCH="$v" ;;
            HOUR_ACCUM_RX) ST_HOUR_ACCUM_RX="$v" ;;
            HOUR_ACCUM_TX) ST_HOUR_ACCUM_TX="$v" ;;
            HOUR_DOWNLOAD_BYTES) ST_HOUR_DOWNLOAD_BYTES="$v" ;;
            MONTH) ST_MONTH="$v" ;;
            MONTH_START_EPOCH) ST_MONTH_START_EPOCH="$v" ;;
            MONTH_ACCUM_RX) ST_MONTH_ACCUM_RX="$v" ;;
            MONTH_ACCUM_TX) ST_MONTH_ACCUM_TX="$v" ;;
            MONTH_DOWNLOAD_BYTES) ST_MONTH_DOWNLOAD_BYTES="$v" ;;
            MONTH_DOWNLOAD_CHECKS) ST_MONTH_DOWNLOAD_CHECKS="$v" ;;
            DOWNLOAD_LAST_STATUS) ST_DOWNLOAD_LAST_STATUS="$v" ;;
            DOWNLOAD_LAST_DEFICIT_BYTES) ST_DOWNLOAD_LAST_DEFICIT_BYTES="$v" ;;
            DOWNLOAD_LAST_BYTES) ST_DOWNLOAD_LAST_BYTES="$v" ;;
            DOWNLOAD_LAST_CHECK_EPOCH) ST_DOWNLOAD_LAST_CHECK_EPOCH="$v" ;;
            DOWNLOAD_LAST_FINISHED_EPOCH) ST_DOWNLOAD_LAST_FINISHED_EPOCH="$v" ;;
            DOWNLOAD_LAST_CHECK_HOUR) ST_DOWNLOAD_LAST_CHECK_HOUR="$v" ;;
            DOWNLOAD_TOTAL_BYTES) ST_DOWNLOAD_TOTAL_BYTES="$v" ;;
            DOWNLOAD_NEXT_CHECK_EPOCH) ST_DOWNLOAD_NEXT_CHECK_EPOCH="$v" ;;
            DOWNLOAD_COOLDOWN_UNTIL) ST_DOWNLOAD_COOLDOWN_UNTIL="$v" ;;
            BW_LAST_ALERT_TYPE) ST_BW_LAST_ALERT_TYPE="$v" ;;
            BW_LAST_ALERT_EPOCH) ST_BW_LAST_ALERT_EPOCH="$v" ;;
            BW_LAST_ALERT_DETAIL) ST_BW_LAST_ALERT_DETAIL="$v" ;;
            BW_LAST_SENT_EPOCH) ST_BW_LAST_SENT_EPOCH="$v" ;;
            BW_OUT_ACTIVE) ST_BW_OUT_ACTIVE="$v" ;;
            BW_OUT_START_EPOCH) ST_BW_OUT_START_EPOCH="$v" ;;
            BW_IN_ACTIVE) ST_BW_IN_ACTIVE="$v" ;;
            BW_IN_START_EPOCH) ST_BW_IN_START_EPOCH="$v" ;;
            HOUR_START_RX) ST_LEGACY_HOUR_START_RX="$v" ;;
            HOUR_START_TX) ST_LEGACY_HOUR_START_TX="$v" ;;
            MONTH_START_RX) ST_LEGACY_MONTH_START_RX="$v" ;;
            MONTH_START_TX) ST_LEGACY_MONTH_START_TX="$v" ;;
        esac
    done < "$STATE_FILE"

    is_uint "$ST_STATS_SCHEMA" || ST_STATS_SCHEMA=0
    is_uint "$ST_ACTIVE_SECONDS" || ST_ACTIVE_SECONDS=0
    is_uint "$ST_RETRANS_ALERT" || ST_RETRANS_ALERT=0
    [[ "$ST_ACTIVE_PROFILE" == peak || "$ST_ACTIVE_PROFILE" == offpeak ]] || ST_ACTIVE_PROFILE='offpeak'
    is_num "$ST_RETRANS_PCT" || ST_RETRANS_PCT='0.0'
    is_uint "$ST_LAST_STATS_RX" || ST_LAST_STATS_RX=0
    is_uint "$ST_LAST_STATS_TX" || ST_LAST_STATS_TX=0
    is_uint "$ST_HOUR_START_EPOCH" || ST_HOUR_START_EPOCH=0
    is_uint "$ST_HOUR_ACCUM_RX" || ST_HOUR_ACCUM_RX=0
    is_uint "$ST_HOUR_ACCUM_TX" || ST_HOUR_ACCUM_TX=0
    is_uint "$ST_HOUR_DOWNLOAD_BYTES" || ST_HOUR_DOWNLOAD_BYTES=0
    is_uint "$ST_MONTH_START_EPOCH" || ST_MONTH_START_EPOCH=0
    is_uint "$ST_MONTH_ACCUM_RX" || ST_MONTH_ACCUM_RX=0
    is_uint "$ST_MONTH_ACCUM_TX" || ST_MONTH_ACCUM_TX=0
    is_uint "$ST_MONTH_DOWNLOAD_BYTES" || ST_MONTH_DOWNLOAD_BYTES=0
    is_uint "$ST_MONTH_DOWNLOAD_CHECKS" || ST_MONTH_DOWNLOAD_CHECKS=0
    is_uint "$ST_DOWNLOAD_LAST_DEFICIT_BYTES" || ST_DOWNLOAD_LAST_DEFICIT_BYTES=0
    is_uint "$ST_DOWNLOAD_LAST_BYTES" || ST_DOWNLOAD_LAST_BYTES=0
    is_uint "$ST_DOWNLOAD_LAST_CHECK_EPOCH" || ST_DOWNLOAD_LAST_CHECK_EPOCH=0
    is_uint "$ST_DOWNLOAD_LAST_FINISHED_EPOCH" || ST_DOWNLOAD_LAST_FINISHED_EPOCH=0
    is_uint "$ST_DOWNLOAD_TOTAL_BYTES" || ST_DOWNLOAD_TOTAL_BYTES=0
    is_uint "$ST_DOWNLOAD_NEXT_CHECK_EPOCH" || ST_DOWNLOAD_NEXT_CHECK_EPOCH=0
    is_uint "$ST_DOWNLOAD_COOLDOWN_UNTIL" || ST_DOWNLOAD_COOLDOWN_UNTIL=0
    is_uint "$ST_BW_LAST_ALERT_EPOCH" || ST_BW_LAST_ALERT_EPOCH=0
    is_uint "$ST_BW_LAST_SENT_EPOCH" || ST_BW_LAST_SENT_EPOCH=0
    [[ "$ST_BW_OUT_ACTIVE" == 0 || "$ST_BW_OUT_ACTIVE" == 1 ]] || ST_BW_OUT_ACTIVE=0
    is_uint "$ST_BW_OUT_START_EPOCH" || ST_BW_OUT_START_EPOCH=0
    [[ "$ST_BW_IN_ACTIVE" == 0 || "$ST_BW_IN_ACTIVE" == 1 ]] || ST_BW_IN_ACTIVE=0
    is_uint "$ST_BW_IN_START_EPOCH" || ST_BW_IN_START_EPOCH=0
    is_uint "$ST_LEGACY_HOUR_START_RX" || ST_LEGACY_HOUR_START_RX=0
    is_uint "$ST_LEGACY_HOUR_START_TX" || ST_LEGACY_HOUR_START_TX=0
    is_uint "$ST_LEGACY_MONTH_START_RX" || ST_LEGACY_MONTH_START_RX=0
    is_uint "$ST_LEGACY_MONTH_START_TX" || ST_LEGACY_MONTH_START_TX=0
}

state_save_all() {
    local tmp
    mkdir -p "$CONFIG_DIR"
    tmp="$(mktemp "$CONFIG_DIR/state.XXXXXX")"
    cat > "$tmp" <<EOF
STATS_SCHEMA=2
STATS_IDENTITY=$ST_STATS_IDENTITY
CURRENT_RATE=$ST_CURRENT_RATE
ACTIVE_QDISC=$ST_ACTIVE_QDISC
ACTIVE_PROFILE=$ST_ACTIVE_PROFILE
ACTIVE_SECONDS=$ST_ACTIVE_SECONDS
RETRANS_PCT=$ST_RETRANS_PCT
RETRANS_ALERT=$ST_RETRANS_ALERT
LAST_STATS_RX=$ST_LAST_STATS_RX
LAST_STATS_TX=$ST_LAST_STATS_TX
HOUR=$ST_HOUR
HOUR_START_EPOCH=$ST_HOUR_START_EPOCH
HOUR_ACCUM_RX=$ST_HOUR_ACCUM_RX
HOUR_ACCUM_TX=$ST_HOUR_ACCUM_TX
HOUR_DOWNLOAD_BYTES=$ST_HOUR_DOWNLOAD_BYTES
MONTH=$ST_MONTH
MONTH_START_EPOCH=$ST_MONTH_START_EPOCH
MONTH_ACCUM_RX=$ST_MONTH_ACCUM_RX
MONTH_ACCUM_TX=$ST_MONTH_ACCUM_TX
MONTH_DOWNLOAD_BYTES=$ST_MONTH_DOWNLOAD_BYTES
MONTH_DOWNLOAD_CHECKS=$ST_MONTH_DOWNLOAD_CHECKS
DOWNLOAD_LAST_STATUS=$ST_DOWNLOAD_LAST_STATUS
DOWNLOAD_LAST_DEFICIT_BYTES=$ST_DOWNLOAD_LAST_DEFICIT_BYTES
DOWNLOAD_LAST_BYTES=$ST_DOWNLOAD_LAST_BYTES
DOWNLOAD_LAST_CHECK_EPOCH=$ST_DOWNLOAD_LAST_CHECK_EPOCH
DOWNLOAD_LAST_FINISHED_EPOCH=$ST_DOWNLOAD_LAST_FINISHED_EPOCH
DOWNLOAD_LAST_CHECK_HOUR=$ST_DOWNLOAD_LAST_CHECK_HOUR
DOWNLOAD_TOTAL_BYTES=$ST_DOWNLOAD_TOTAL_BYTES
DOWNLOAD_NEXT_CHECK_EPOCH=$ST_DOWNLOAD_NEXT_CHECK_EPOCH
DOWNLOAD_COOLDOWN_UNTIL=$ST_DOWNLOAD_COOLDOWN_UNTIL
BW_LAST_ALERT_TYPE=$ST_BW_LAST_ALERT_TYPE
BW_LAST_ALERT_EPOCH=$ST_BW_LAST_ALERT_EPOCH
BW_LAST_ALERT_DETAIL=$ST_BW_LAST_ALERT_DETAIL
BW_LAST_SENT_EPOCH=$ST_BW_LAST_SENT_EPOCH
BW_OUT_ACTIVE=$ST_BW_OUT_ACTIVE
BW_OUT_START_EPOCH=$ST_BW_OUT_START_EPOCH
BW_IN_ACTIVE=$ST_BW_IN_ACTIVE
BW_IN_START_EPOCH=$ST_BW_IN_START_EPOCH
EOF
    mv "$tmp" "$STATE_FILE"
}

send_wecom_app_text() {
    local message="$1"
    python3 - "$ALERT_WECOM_APP_FILE" "$message" <<'PY'
import hashlib
import json
import os
import sys
import time
import urllib.parse
import urllib.request

path, message = sys.argv[1:3]

def request_json(url, payload=None):
    data = None if payload is None else json.dumps(payload, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(url, data=data, headers={"Content-Type": "application/json; charset=utf-8"})
    with urllib.request.urlopen(req, timeout=12) as response:
        return json.load(response)

try:
    with open(path, encoding="utf-8") as f:
        conf = json.load(f)
    corp_id = str(conf["corp_id"]).strip()
    secret = str(conf["secret"]).strip()
    agent_id = int(conf["agent_id"])
    to_user = str(conf.get("to_user") or "@all").strip()
    base = str(conf.get("proxy_base") or "https://qyapi.weixin.qq.com").strip().rstrip("/")
    if base.endswith("/cgi-bin"):
        base = base[:-8]
    if not base.startswith("https://") or not corp_id or not secret or not to_user:
        raise ValueError("自建应用配置不完整")
    cache_path = os.path.join(os.path.dirname(path), "wecom-token-cache.json")
    cache_key = hashlib.sha256(f"{base}|{corp_id}|{agent_id}|{secret}".encode()).hexdigest()

    def token(force=False):
        if not force:
            try:
                with open(cache_path, encoding="utf-8") as f:
                    cached = json.load(f)
                if cached.get("cache_key") == cache_key and cached.get("expires_at", 0) > time.time() + 120:
                    return cached["token"]
            except (OSError, ValueError, KeyError):
                pass
        query = urllib.parse.urlencode({"corpid": corp_id, "corpsecret": secret})
        data = request_json(f"{base}/cgi-bin/gettoken?{query}")
        if data.get("errcode") != 0 or not data.get("access_token"):
            raise RuntimeError(f"获取 access_token 失败（错误码 {data.get('errcode')}）")
        cached = {"cache_key": cache_key, "token": data["access_token"],
                  "expires_at": time.time() + max(60, int(data.get("expires_in") or 7200) - 200)}
        tmp_path = cache_path + f".{os.getpid()}.tmp"
        fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(cached, f)
        os.replace(tmp_path, cache_path)
        return cached["token"]

    body = message.encode("utf-8")[:2048].decode("utf-8", "ignore")
    payload = {"touser": to_user, "msgtype": "text", "agentid": agent_id,
               "text": {"content": body}, "safe": 0, "enable_duplicate_check": 0}
    for attempt in range(2):
        access_token = token(force=bool(attempt))
        query = urllib.parse.urlencode({"access_token": access_token})
        result = request_json(f"{base}/cgi-bin/message/send?{query}", payload)
        code = result.get("errcode")
        if code in (40014, 42001, 41001) and attempt == 0:
            continue
        if code != 0:
            raise RuntimeError(f"应用消息发送失败（错误码 {code}）")
        if str(result.get("invaliduser") or "").strip("| "):
            raise RuntimeError("接收成员无效或不在应用可见范围内")
        break
except Exception as exc:
    print(f"企业微信自建应用通知失败：{exc if isinstance(exc, (ValueError, RuntimeError)) else type(exc).__name__}", file=sys.stderr)
    sys.exit(1)
PY
}

send_wecom_text() {
    local message="$1" escaped response
    if [ "$ALERT_WECOM_MODE" = app ]; then
        send_wecom_app_text "$message"
        return
    fi
    [ -n "$ALERT_WECOM_WEBHOOK" ] || return 1
    escaped="${message//\\/\\\\}"
    escaped="${escaped//\"/\\\"}"
    escaped="${escaped//$'\n'/\\n}"
    response="$(curl -fsS --connect-timeout 4 --max-time 8 -H 'Content-Type: application/json; charset=utf-8' \
        --data-binary "{\"msgtype\":\"text\",\"text\":{\"content\":\"$escaped\"}}" \
        "$ALERT_WECOM_WEBHOOK" 2>/dev/null)" || return 1
    [[ "$response" =~ \"errcode\"[[:space:]]*:[[:space:]]*0([,}]|$) ]]
}

sync_bandwidth_sent_epoch() {
    local sent
    [ -f "$BW_SENT_FILE" ] || return 1
    read -r sent < "$BW_SENT_FILE" || return 1
    is_uint "$sent" || return 1
    if [ "$sent" -gt "$ST_BW_LAST_SENT_EPOCH" ]; then
        ST_BW_LAST_SENT_EPOCH="$sent"
        return 0
    fi
    return 1
}

queue_bandwidth_notice() {
    local kind="$1" message="$2" now="$3" file
    { [ "$ALERT_WECOM_MODE" = app ] || [ -n "$ALERT_WECOM_WEBHOOK" ]; } || return 0
    mkdir -p "$BW_NOTICE_DIR"
    chmod 700 "$BW_NOTICE_DIR"
    file="$(mktemp "$BW_NOTICE_DIR/notice.${now}.XXXXXX")" || return 1
    printf '%s\n0\n0\n%s\n%s\n' "$now" "$kind" "$message" > "$file"
}

process_bandwidth_notices() (
    trap - EXIT INT TERM
    [ -d "$BW_NOTICE_DIR" ] || return 0
    exec 9> "$BW_NOTICE_DIR/.lock"
    flock -n 9 || return 0
    local file created attempts due kind message now sent try ok tmp
    for file in "$BW_NOTICE_DIR"/notice.*; do
        [ -f "$file" ] || continue
        { read -r created; read -r attempts; read -r due; read -r kind; } < "$file"
        is_uint "$created" && is_uint "$attempts" && is_uint "$due" || { rm -f "$file"; continue; }
        now_epoch_var now
        if [ $((now - created)) -gt 3600 ]; then
            log "过期的企业微信提醒已丢弃（${kind}）"
            rm -f "$file"
            continue
        fi
        [ "$now" -ge "$due" ] || return 0
        if [ "$kind" = alert ]; then
            sent="$ST_BW_LAST_SENT_EPOCH"
            if [ -f "$BW_SENT_FILE" ]; then
                read -r sent < "$BW_SENT_FILE" || true
                is_uint "$sent" || sent="$ST_BW_LAST_SENT_EPOCH"
            fi
            if [ $((now - sent)) -lt "$ALERT_COOLDOWN_SECONDS" ]; then
                log "企业微信疑似限速提醒处于冷却期，已合并本次提醒"
                rm -f "$file"
                continue
            fi
        fi
        message="$(tail -n +5 "$file")"
        ok=0
        for try in 1 2 3; do
            attempts=$((attempts + 1))
            if send_wecom_text "$message"; then ok=1; break; fi
            [ "$try" -lt 3 ] && sleep 5
        done
        if [ "$ok" -eq 1 ]; then
            now_epoch_var now
            if [ "$kind" = alert ]; then
                tmp="$(mktemp "$CONFIG_DIR/bandwidth-sent.XXXXXX")"
                printf '%s\n' "$now" > "$tmp"
                mv "$tmp" "$BW_SENT_FILE"
            fi
            log "企业微信${kind}提醒发送成功"
            rm -f "$file"
        elif [ "$attempts" -ge 9 ]; then
            log "企业微信${kind}提醒累计尝试 ${attempts} 次仍失败，已停止重试"
            mv "$file" "$BW_NOTICE_DIR/failed.${file##*/}"
        else
            now_epoch_var now
            tmp="$(mktemp "$BW_NOTICE_DIR/retry.XXXXXX")"
            printf '%s\n%s\n%s\n%s\n%s\n' "$created" "$attempts" "$((now + 60))" "$kind" "$message" > "$tmp"
            mv "$tmp" "$file"
            log "企业微信${kind}提醒发送失败，60 秒后重试（已尝试 ${attempts}/9 次）"
            return 0
        fi
    done
)

record_bandwidth_alert() {
    local kind="$1" detail="$2" now="$3" summary message
    [ "$ALERT_ENABLED" = true ] || return 1
    summary="${detail//$'\n'/；}"
    ST_BW_LAST_ALERT_TYPE="$kind"
    ST_BW_LAST_ALERT_EPOCH="$now"
    ST_BW_LAST_ALERT_DETAIL="$summary"
    log "疑似${kind}链路异常：${summary}；需结合外部测速和阿里云监控确认"
    message="【疑似${kind}链路异常】"$'\n'"${detail}"$'\n'"时间：$(format_full_time "$now") 北京时间"$'\n'"建议：请结合外部测速、阿里云监控和当前 tc 上限确认。"
    queue_bandwidth_notice alert "$message" "$now"
}

record_bandwidth_recovery() {
    local kind="$1" detail="$2" now="$3" summary message
    summary="${detail//$'\n'/；}"
    ST_BW_LAST_ALERT_TYPE="${kind}恢复"
    ST_BW_LAST_ALERT_EPOCH="$now"
    ST_BW_LAST_ALERT_DETAIL="$summary"
    log "${kind}链路疑似异常条件已解除：${summary}"
    message="【${kind}疑似异常解除】"$'\n'"${detail}"$'\n'"时间：$(format_full_time "$now") 北京时间"$'\n'"说明：被动监控仅确认告警条件解除，链路能力仍需外部测速确认。"
    queue_bandwidth_notice recovery "$message" "$now"
}

proxy_sendq_threshold_bytes() {
    local lowat_file="${TCP_NOTSENT_LOWAT_FILE:-/proc/sys/net/ipv4/tcp_notsent_lowat}"
    local lowat='' thresh=131072
    if [ -r "$lowat_file" ]; then
        IFS= read -r lowat < "$lowat_file" 2>/dev/null || lowat=''
    fi
    if is_uint "${lowat:-}" && [ "$lowat" -gt 0 ] && [ "$lowat" -lt 4294967295 ]; then
        thresh=$((lowat * 3 / 4))
        [ "$thresh" -ge 32768 ] || thresh=32768
        [ "$thresh" -le 131072 ] || thresh=131072
    fi
    printf '%s' "$thresh"
}

proxy_send_queue_stats() {
    have ss || { printf '0 0\n'; return; }
    local sockets single_thresh agg_thresh
    single_thresh="$(proxy_sendq_threshold_bytes)"
    agg_thresh=$((single_thresh * 2))
    [ "$agg_thresh" -ge 196608 ] || agg_thresh=196608
    sockets="$(ss -Htn state established 2>/dev/null || true)"
    printf '%s\n' "$sockets" | awk -v csv="$PROXY_PORTS" -v single_th="$single_thresh" -v agg_th="$agg_thresh" '
        BEGIN {split(csv, p, ","); for (i in p) ports[p[i]]=1}
        {
            local_port=$4
            sub(/^.*:/, "", local_port)
            q=$3+0
            if (ports[local_port] && q >= 16384) {
                agg_count++
                agg_bytes+=q
                if (q >= single_th) {
                    single_count++
                    single_bytes+=q
                }
            }
        }
        END {
            if (single_count > 0) printf "%d %d\n", single_count, agg_bytes
            else if (agg_count >= 2 && agg_bytes >= agg_th) printf "%d %d\n", agg_count, agg_bytes
            else printf "0 0\n"
        }
    '
}

update_outbound_alert_state() {
    local now="$1" probe_dt="$2" condition="$3" speed_ready="$4" diag="$5"
    [ "$probe_dt" -ge 1 ] || probe_dt=1
    [ "$probe_dt" -le 10 ] || probe_dt=10
    if [ "$condition" -eq 1 ]; then
        OUTBOUND_MISS_STREAK=0
        OUTBOUND_RECOVER_SINCE=0
        [ "$OUTBOUND_LOW_SINCE" -gt 0 ] || OUTBOUND_LOW_SINCE="$now"
        OUTBOUND_LOW_SEC=$((OUTBOUND_LOW_SEC + probe_dt))
        if [ "$ST_BW_OUT_ACTIVE" -eq 0 ] && [ "$OUTBOUND_LOW_SEC" -ge "$ALERT_DURATION_SECONDS" ]; then
            ST_BW_OUT_ACTIVE=1
            ST_BW_OUT_START_EPOCH="$OUTBOUND_LOW_SINCE"
            record_bandwidth_alert '出站' "告警阈值：< ${ALERT_LOW_MBPS} Mbps（累计持续 ${OUTBOUND_LOW_SEC} 秒）"$'\n'"${diag}" "$now"
            return 0
        fi
        return 1
    fi
    if [ "$ST_BW_OUT_ACTIVE" -eq 0 ]; then
        if [ "$OUTBOUND_LOW_SEC" -gt 0 ]; then
            OUTBOUND_MISS_STREAK=$((OUTBOUND_MISS_STREAK + 1))
            if [ "$OUTBOUND_MISS_STREAK" -ge 2 ]; then
                OUTBOUND_LOW_SEC=0
                OUTBOUND_LOW_SINCE=0
                OUTBOUND_MISS_STREAK=0
            fi
        fi
        return 1
    fi
    OUTBOUND_LOW_SEC=0
    OUTBOUND_LOW_SINCE=0
    OUTBOUND_MISS_STREAK=0
    if [ "$speed_ready" -eq 1 ]; then
        [ "$OUTBOUND_RECOVER_SINCE" -gt 0 ] || OUTBOUND_RECOVER_SINCE="$now"
        if [ $((now - OUTBOUND_RECOVER_SINCE)) -ge 30 ]; then
            record_bandwidth_recovery '出站' "异常持续：$((now - ST_BW_OUT_START_EPOCH)) 秒（告警阈值 < ${ALERT_LOW_MBPS} Mbps）"$'\n'"${diag}" "$now"
            ST_BW_OUT_ACTIVE=0
            ST_BW_OUT_START_EPOCH=0
            OUTBOUND_RECOVER_SINCE=0
            return 0
        fi
    else
        OUTBOUND_RECOVER_SINCE=0
    fi
    return 1
}

write_bandwidth_signal() {
    local tmp IFS=' '
    tmp="$(mktemp "$CONFIG_DIR/bandwidth.XXXXXX")" || return 1
    printf '%s\n' "$*" > "$tmp"
    mv "$tmp" "$BW_SIGNAL_FILE"
}

format_bytes() {
    awk -v bytes="${1:-0}" 'BEGIN {
        if (bytes < 0) bytes = 0
        if (bytes >= 1099511627776) printf "%.2f TiB", bytes / 1099511627776
        else if (bytes >= 1073741824) printf "%.2f GiB", bytes / 1073741824
        else if (bytes >= 1048576) printf "%.2f MiB", bytes / 1048576
        else if (bytes >= 1024) printf "%.2f KiB", bytes / 1024
        else printf "%.0f B", bytes
    }'
}

format_rate_stages() {
    local stages_str="${1:-$RATE_STAGES}" stage rate seconds index=1 output='' duration
    local -a stages
    IFS=',' read -ra stages <<< "$stages_str"
    for stage in "${stages[@]}"; do
        rate="${stage%%:*}"
        seconds="${stage#*:}"
        if [ "$seconds" -eq 0 ]; then
            duration='持续运行'
        else
            duration="持续 ${seconds} 秒"
        fi
        [ -n "$output" ] && output+=' → '
        output+="第${index}阶段 ${rate} Mbps ${duration}"
        index=$((index + 1))
    done
    printf '%s' "$output"
}

format_time() {
    local epoch="${1:-0}"
    if is_uint "$epoch" && [ "$epoch" -gt 0 ]; then
        beijing_date -d "@$epoch" '+%m-%d %H:%M' 2>/dev/null || printf '%s' '-'
    else
        printf '%s' '-'
    fi
}

format_full_time() {
    local epoch="${1:-0}"
    if is_uint "$epoch" && [ "$epoch" -gt 0 ]; then
        beijing_date -d "@$epoch" '+%Y-%m-%d %H:%M' 2>/dev/null || printf '%s' '-'
    else
        printf '%s' '-'
    fi
}

calc_deficit_bytes() {
    local hour_rx="$1" hour_tx="$2" hour_dl="$3" effective_rx target deficit
    # 异步补充下载发生在跨小时后，用于补足上一小时缺口，不应抵扣当前小时自身的入站目标。
    if [ "$TRAFFIC_STATS_MODE" = port ]; then
        effective_rx="$hour_rx"
    else
        effective_rx=$((hour_rx - hour_dl))
        [ "$effective_rx" -ge 0 ] || effective_rx=0
    fi
    target="$(awk -v tx="$hour_tx" -v fraction="$DOWNLOAD_RX_FRACTION" 'BEGIN {printf "%.0f", tx*fraction}')"
    deficit=$((target - effective_rx))
    [ "$deficit" -gt 0 ] || deficit=0
    if [ "$MAX_DOWNLOAD_BYTES_PER_HOUR" -gt 0 ] && [ "$deficit" -gt "$MAX_DOWNLOAD_BYTES_PER_HOUR" ]; then
        deficit="$MAX_DOWNLOAD_BYTES_PER_HOUR"
    fi
    printf '%s' "$deficit"
}

write_worker_status() {
    local status="$1" downloaded="$2" deficit="$3" finished="$4" cooldown_until="${5:-0}" tmp
    mkdir -p "$CONFIG_DIR"
    tmp="$(mktemp "$CONFIG_DIR/dlstatus.XXXXXX")"
    cat > "$tmp" <<EOF
WORKER_STATUS=$status
WORKER_DOWNLOADED=$downloaded
WORKER_DEFICIT=$deficit
WORKER_FINISHED_EPOCH=$finished
WORKER_COOLDOWN_UNTIL=$cooldown_until
EOF
    mv "$tmp" "$DOWNLOAD_STATUS_FILE"
}

read_worker_status() {
    W_STATUS=''
    W_DOWNLOADED=0
    W_DEFICIT=0
    W_FINISHED_EPOCH=0
    W_COOLDOWN_UNTIL=0
    [ -f "$DOWNLOAD_STATUS_FILE" ] || return 1
    local k v
    while IFS='=' read -r k v; do
        case "$k" in
            WORKER_STATUS) W_STATUS="$v" ;;
            WORKER_DOWNLOADED) W_DOWNLOADED="$v" ;;
            WORKER_DEFICIT) W_DEFICIT="$v" ;;
            WORKER_FINISHED_EPOCH) W_FINISHED_EPOCH="$v" ;;
            WORKER_COOLDOWN_UNTIL) W_COOLDOWN_UNTIL="$v" ;;
        esac
    done < "$DOWNLOAD_STATUS_FILE"
    is_uint "$W_DOWNLOADED" || W_DOWNLOADED=0
    is_uint "$W_DEFICIT" || W_DEFICIT=0
    is_uint "$W_FINISHED_EPOCH" || W_FINISHED_EPOCH=0
    is_uint "$W_COOLDOWN_UNTIL" || W_COOLDOWN_UNTIL=0
    return 0
}

write_worker_ctrl() {
    local mode="$1" tmp
    mkdir -p "$CONFIG_DIR"
    tmp="$(mktemp "$CONFIG_DIR/wctrl.XXXXXX")"
    printf '%s\n' "$mode" > "$tmp"
    mv "$tmp" "$WORKER_CTRL_FILE"
}

read_worker_ctrl() {
    local mode='0'
    if [ -r "$WORKER_CTRL_FILE" ]; then
        IFS= read -r mode < "$WORKER_CTRL_FILE" 2>/dev/null || mode='0'
    fi
    is_uint "$mode" || mode=0
    printf '%s' "$mode"
}

calc_congestion_cooldown_until() {
    local now="$1" min_cd cd_sec
    if [ "$DOWNLOAD_CONGESTION_COOLDOWN_SECONDS" -le 0 ]; then
        printf '0'
        return
    fi
    min_cd=$((DOWNLOAD_CONGESTION_COOLDOWN_SECONDS / 2))
    [ "$min_cd" -ge 1 ] || min_cd=1
    cd_sec=$((min_cd + RANDOM % (DOWNLOAD_CONGESTION_COOLDOWN_SECONDS - min_cd + 1)))
    printf '%s' "$((now + cd_sec))"
}

select_next_download_source() {
    local _sn_now="$1" _sn_failed="$2" _sn_out_url="$3" _sn_out_ip="$4" _sn_out_host="$5" _sn_out_port="$6"
    local _sn_cand _sn_ip='' _sn_h='' _sn_p=''
    while IFS= read -r _sn_cand; do
        [ -n "$_sn_cand" ] || continue
        [[ "$_sn_failed" == *"|$_sn_cand|"* ]] && continue
        if source_in_cooldown "$_sn_cand" "$_sn_now"; then
            continue
        fi
        if [ "$DOWNLOAD_CN_PREFLIGHT" = true ]; then
            if ! preflight_url_cn "$_sn_cand" _sn_ip; then
                log "跳过下载源 $_sn_cand：未通过大陆 IP 归属预检（疑似 DNS 污染或非大陆节点），冷却 30 分钟"
                mark_source_cooldown "$_sn_cand" $((_sn_now + 1800)) "non_cn_or_dns"
                continue
            fi
            clear_source_cooldown "$_sn_cand"
        fi
        extract_url_host_port "$_sn_cand" _sn_h _sn_p
        printf -v "$_sn_out_url" '%s' "$_sn_cand"
        printf -v "$_sn_out_ip" '%s' "$_sn_ip"
        printf -v "$_sn_out_host" '%s' "$_sn_h"
        printf -v "$_sn_out_port" '%s' "$_sn_p"
        return 0
    done < <(build_candidate_urls)
    return 1
}

run_download_worker() {
    local deficit="$1" target_hour="$2"
    local downloaded=0 unit_bytes=0 batch=1 max_batch=50 round_start round_deadline now remaining_time
    local current_url='' resolved_ip='' url_host='' url_port='' failed_in_round='|' use_range=1 req_bytes=0
    local escaped_url='' batch_cfg batch_out batch_err curl_pid='' curl_ok=0 got=0 failed=0 timed_out=0 peak_paused=0
    local congestion_aborted=0 cooldown_until=0 slow_batches=0 slow_source_switches=0 alert_slow_batches=0 alert_fast_batches=0 alert_signaled=0 alert_unverified=0 alert_threshold_bps=0 batch_bps=0
    local alert_probing=0 alert_eff_ok=0 probe_bytes=0 max_range_bytes=8388608
    local alert_first_source_url='' alert_first_source_host='' alert_first_source_bps=0
    local alert_next_url='' alert_next_ip='' alert_next_host='' alert_next_port='' alert_alt_found=0
    local batch_start_cs=0 batch_end_cs=0 batch_cs=0
    local final_status err_msg i busy_mode=0 busy_logged=0 eff_limit=0 pct=100 target_batch_bytes=33554432
    local min_cool=0 cool_sec=0 transient_fails=0
    local -a curl_args

    batch_cfg="$(mktemp "$CONFIG_DIR/curlcfg.XXXXXX")"
    batch_out="$(mktemp "$CONFIG_DIR/curlout.XXXXXX")"
    batch_err="$(mktemp "$CONFIG_DIR/curlerr.XXXXXX")"
    WORKER_BATCH_CFG="$batch_cfg"
    WORKER_BATCH_OUT="$batch_out"
    WORKER_BATCH_ERR="$batch_err"
    WORKER_CURL_PID=''

    worker_cleanup() {
        if [ -n "${WORKER_CURL_PID:-}" ]; then
            kill -TERM "$WORKER_CURL_PID" 2>/dev/null || true
            wait "$WORKER_CURL_PID" 2>/dev/null || true
        fi
        rm -f -- "${WORKER_BATCH_CFG:-}" "${WORKER_BATCH_OUT:-}" "${WORKER_BATCH_ERR:-}"
    }
    trap worker_cleanup EXIT
    trap 'exit 143' INT TERM

    now_epoch_var round_start
    alert_threshold_bps="$(awk -v mbps="$ALERT_LOW_MBPS" 'BEGIN {printf "%.0f", mbps*1000000}')"
    round_deadline=0
    if [ "$DOWNLOAD_TIMEOUT_SECONDS" -gt 0 ]; then
        round_deadline=$((round_start + DOWNLOAD_TIMEOUT_SECONDS))
    fi

    if ! select_next_download_source "$round_start" "$failed_in_round" current_url resolved_ip url_host url_port; then
        write_worker_status "失败" 0 "$deficit" "$round_start" 0
        log "小时 ${target_hour} 目标缺口：${deficit} bytes，无可用下载源（均未通过大陆 IP 预检或处于冷却中）"
        return 0
    fi

    escaped_url="${current_url//\\/\\\\}"
    escaped_url="${escaped_url//\"/\\\"}"

    write_worker_status "下载中" 0 "$deficit" 0
    log "小时 ${target_hour} 目标缺口：${deficit} bytes，异步开始下载：$current_url（预检 IP=${resolved_ip:-未启用}）"

    while [ "$deficit" -gt 0 ]; do
        now_epoch_var now
        remaining_time=0
        if [ "$round_deadline" -gt 0 ]; then
            remaining_time=$((round_deadline - now))
            if [ "$remaining_time" -le 0 ]; then
                timed_out=1
                log "补充下载达到单轮总超时上限（${DOWNLOAD_TIMEOUT_SECONDS}s），结束本轮"
                break
            fi
        fi

        if [ "$PEAK_DOWNLOAD_MODE" = pause ] && is_peak_now "$now"; then
            peak_paused=1
            log "当前处于北京时间晚高峰（PEAK_DOWNLOAD_MODE=pause），暂停本轮剩余补流"
            break
        fi

        busy_mode=0
        if [ "$DOWNLOAD_BUSY_AVOID" = true ]; then
            busy_mode="$(read_worker_ctrl)"
            if [ "$busy_mode" -ge 2 ]; then
                if [ "$busy_logged" -eq 0 ]; then
                    log "检测到业务出站高负载或重传自保，补流暂停避让"
                    busy_logged=1
                fi
                sleep 5
                continue
            fi
        fi
        busy_logged=0

        eff_limit=0
        if [ -n "$DOWNLOAD_RATE_LIMIT" ] && [ "$DOWNLOAD_RATE_LIMIT" -gt 0 ]; then
            eff_limit="$DOWNLOAD_RATE_LIMIT"
            if [ "$PEAK_DOWNLOAD_MODE" = half ] && is_peak_now "$now"; then
                eff_limit=$((eff_limit / 2))
            fi
            if [ "$busy_mode" -eq 1 ]; then
                eff_limit=$((eff_limit / 2))
            fi
            if [ "$DOWNLOAD_JITTER_MIN_PCT" -lt 100 ]; then
                pct=$((DOWNLOAD_JITTER_MIN_PCT + RANDOM % (100 - DOWNLOAD_JITTER_MIN_PCT + 1)))
                eff_limit=$((eff_limit * pct / 100))
            fi
            [ "$eff_limit" -ge 65536 ] || eff_limit=65536
        fi

        if [ "$eff_limit" -gt 0 ]; then
            target_batch_bytes=$((eff_limit * 8))
            [ "$target_batch_bytes" -ge 2097152 ] || target_batch_bytes=2097152
            [ "$target_batch_bytes" -le 33554432 ] || target_batch_bytes=33554432
        else
            target_batch_bytes=33554432
        fi

        alert_probing=0
        max_range_bytes=8388608
        if [ "$ALERT_ENABLED" = true ] && [ "$alert_signaled" -eq 0 ] && { [ "$alert_slow_batches" -gt 0 ] || [ -n "$alert_first_source_url" ]; }; then
            alert_probing=1
            probe_bytes=$((alert_threshold_bps / 2))
            [ "$probe_bytes" -ge 524288 ] || probe_bytes=524288
            [ "$probe_bytes" -le 2097152 ] || probe_bytes=2097152
            [ "$target_batch_bytes" -le "$probe_bytes" ] || target_batch_bytes="$probe_bytes"
            max_range_bytes="$probe_bytes"
        fi

        if [ "$unit_bytes" -gt 0 ]; then
            batch=$((deficit / unit_bytes))
            [ "$batch" -ge 1 ] || batch=1
            local bytes_cap_batch=$((target_batch_bytes / unit_bytes))
            [ "$bytes_cap_batch" -ge 1 ] || bytes_cap_batch=1
            [ "$batch" -le "$bytes_cap_batch" ] || batch="$bytes_cap_batch"
            [ "$batch" -le "$max_batch" ] || batch="$max_batch"
        else
            batch=1
        fi

        : > "$batch_cfg"
        for ((i = 0; i < batch; i++)); do
            printf 'url = "%s"\noutput = "/dev/null"\n' "$escaped_url" >> "$batch_cfg"
        done

        curl_args=(-fL --retry 2 --connect-timeout 15 -sS -w '%{size_download}\n')
        [ "$remaining_time" -gt 0 ] && curl_args+=(--max-time "$remaining_time")
        [ "$eff_limit" -gt 0 ] && curl_args+=(--limit-rate "$eff_limit")
        [ -n "$resolved_ip" ] && curl_args+=(--resolve "${url_host}:${url_port}:${resolved_ip}")
        if [ "$use_range" -eq 1 ]; then
            req_bytes="$deficit"
            [ "$req_bytes" -le "$max_range_bytes" ] || req_bytes="$max_range_bytes"
            curl_args+=(--range "0-$((req_bytes - 1))")
        fi

        read_uptime_cs_var batch_start_cs
        curl "${curl_args[@]}" -K "$batch_cfg" > "$batch_out" 2>"$batch_err" &
        curl_pid=$!
        WORKER_CURL_PID="$curl_pid"
        if wait "$curl_pid"; then curl_ok=1; else curl_ok=0; fi
        curl_pid=""
        WORKER_CURL_PID=''
        read_uptime_cs_var batch_end_cs
        batch_cs=$((batch_end_cs - batch_start_cs))
        [ "$batch_cs" -gt 0 ] || batch_cs=1

        got="$(awk '{if ($1 ~ /^[0-9]+([.][0-9]+)?$/) s+=$1} END {printf "%.0f", s+0}' "$batch_out" 2>/dev/null || printf '0')"
        is_uint "$got" || got=0
        if [ "$got" -gt 0 ]; then
            downloaded=$((downloaded + got))
            if [ "$got" -ge "$deficit" ]; then
                deficit=0
            else
                deficit=$((deficit - got))
            fi
            if [ "$unit_bytes" -eq 0 ] && [ "$curl_ok" -eq 1 ]; then
                unit_bytes=$((got / batch))
                [ "$unit_bytes" -ge 1 ] || unit_bytes=1
            fi
            write_worker_status "下载中" "$downloaded" "$deficit" 0
        fi

        if [ "$curl_ok" -eq 0 ]; then
            now_epoch_var now
            if [ "$round_deadline" -gt 0 ] && [ "$now" -ge "$round_deadline" ]; then
                timed_out=1
                log "补充下载达到单轮总超时上限（${DOWNLOAD_TIMEOUT_SECONDS}s），结束本轮"
                break
            fi
            if [ "$use_range" -eq 1 ] && [ "$got" -eq 0 ] && [ "$transient_fails" -eq 0 ]; then
                use_range=0
                log "下载源 $current_url 不兼容 Range 分段或返回异常，回退普通 GET 重试"
                continue
            fi
            transient_fails=$((transient_fails + 1))
            err_msg="$(head -n 1 "$batch_err" 2>/dev/null || true)"
            if [ "$transient_fails" -le 2 ] && { [ "$round_deadline" -eq 0 ] || [ $((round_deadline - now)) -gt 20 ]; }; then
                log "下载批次失败（${err_msg:-curl 返回错误}），15s 后退避重试（第 ${transient_fails}/2 次）"
                sleep 15
                continue
            fi
            mark_source_cooldown "$current_url" $((now + 300)) "download_failed"
            failed_in_round+="${current_url}|"
            if select_next_download_source "$now" "$failed_in_round" current_url resolved_ip url_host url_port; then
                escaped_url="${current_url//\\/\\\\}"
                escaped_url="${escaped_url//\"/\\\"}"
                unit_bytes=0
                transient_fails=0
                use_range=1
                slow_batches=0
                log "主源连续失败（${err_msg:-curl 返回错误}），自动切换备用下载源：$current_url（预检 IP=${resolved_ip:-未启用}）"
                continue
            fi
            failed=1
            [ "$DOWNLOAD_CONGESTION_BACKOFF" = true ] && cooldown_until="$(calc_congestion_cooldown_until "$now")"
            log "所有可用下载源均失败（最后错误：${err_msg:-curl 返回错误}），下一小时重试"
            break
        fi
        transient_fails=0
        [ "$got" -gt 0 ] || break

        # 入站需两个不同下载源各连续三个有效低速批次；单源低速只记日志。
        alert_eff_ok=0
        if [ "$eff_limit" -eq 0 ] || (( eff_limit * 16 >= alert_threshold_bps * 3 )); then
            alert_eff_ok=1
        fi
        if [ "$ALERT_ENABLED" = true ] && [ "$alert_eff_ok" -eq 1 ]; then
            batch_bps=$((got * 800 / batch_cs))
            if [ "$batch_cs" -ge 200 ] && [ "$got" -ge 65536 ] && [ "$batch_bps" -lt "$alert_threshold_bps" ] && [ "$deficit" -gt 0 ]; then
                alert_fast_batches=0
                alert_slow_batches=$((alert_slow_batches + 1))
                if [ "$alert_slow_batches" -ge 3 ] && [ "$alert_signaled" -eq 0 ]; then
                    now_epoch_var now
                    if [ -z "$alert_first_source_url" ]; then
                        alert_first_source_url="$current_url"
                        alert_first_source_host="$url_host"
                        alert_first_source_bps="$batch_bps"
                        failed_in_round+="${current_url}|"
                        alert_alt_found=0
                        while select_next_download_source "$now" "$failed_in_round" alert_next_url alert_next_ip alert_next_host alert_next_port; do
                            if [ "$alert_next_host" != "$alert_first_source_host" ]; then
                                alert_alt_found=1
                                break
                            fi
                            failed_in_round+="${alert_next_url}|"
                        done
                        if [ "$alert_alt_found" -eq 1 ]; then
                            current_url="$alert_next_url"
                            resolved_ip="$alert_next_ip"
                            url_host="$alert_next_host"
                            url_port="$alert_next_port"
                            escaped_url="${current_url//\\/\\\\}"
                            escaped_url="${escaped_url//\"/\\\"}"
                            unit_bytes=0
                            use_range=1
                            slow_batches=0
                            alert_slow_batches=0
                            log "下载源 ${alert_first_source_host} 连续 3 批低于 ${ALERT_LOW_MBPS} Mbps，切换 ${url_host} 复核入站"
                            continue
                        fi
                        if [ "$alert_unverified" -eq 0 ]; then
                            log "下载源 ${alert_first_source_host} 低速，但无第二个可用来源，暂不发送疑似入站限速提醒"
                            alert_unverified=1
                        fi
                    elif [ "$url_host" != "$alert_first_source_host" ]; then
                        write_bandwidth_signal ALERT "$now" "$alert_first_source_bps" "$batch_bps" "$((eff_limit * 8))" "$alert_first_source_host" "$url_host" || true
                        alert_signaled=1
                    fi
                fi
            elif [ "$batch_bps" -ge "$alert_threshold_bps" ] && { { [ "$batch_cs" -ge 200 ] && [ "$got" -ge 65536 ]; } || { [ "$batch_cs" -ge 5 ] && [ "$got" -ge 262144 ]; }; }; then
                alert_slow_batches=0
                if [ "$alert_signaled" -eq 1 ] || [ "$ST_BW_IN_ACTIVE" -eq 1 ]; then
                    alert_fast_batches=$((alert_fast_batches + 1))
                    if [ "$alert_fast_batches" -ge 2 ]; then
                        now_epoch_var now
                        write_bandwidth_signal RECOVER "$now" "$batch_bps" "$((eff_limit * 8))" "$url_host" || true
                        alert_signaled=0
                        ST_BW_IN_ACTIVE=0
                        alert_fast_batches=0
                        alert_first_source_url=''
                    fi
                fi
            elif [ "$batch_cs" -ge 200 ] && [ "$got" -ge 65536 ]; then
                alert_slow_batches=0
                alert_fast_batches=0
            fi
        fi

        if [ "$DOWNLOAD_CONGESTION_BACKOFF" = true ] && [ "$eff_limit" -gt 0 ] && [ "$deficit" -gt 0 ] && [ "$batch_cs" -ge 200 ] && [ "$got" -ge 65536 ]; then
            if (( got * 10000 < eff_limit * batch_cs * DOWNLOAD_CONGESTION_RATIO_PCT )); then
                slow_batches=$((slow_batches + 1))
                log "补充下载速率衰减（本批实测 $(awk -v g="$got" -v cs="$batch_cs" 'BEGIN {printf "%.2f", g*800/(cs*1000000)}') Mbps < 阈值 $(awk -v e="$eff_limit" -v p="$DOWNLOAD_CONGESTION_RATIO_PCT" 'BEGIN {printf "%.2f", e*8/1000000*p/100}') Mbps，连续 ${slow_batches}/${DOWNLOAD_CONGESTION_SLOW_BATCHES} 批）"
                if [ "$slow_batches" -ge "$DOWNLOAD_CONGESTION_SLOW_BATCHES" ]; then
                    if [ "$ALERT_ENABLED" = true ] && [ "$alert_eff_ok" -eq 1 ] && [ "$alert_signaled" -eq 0 ] && [ "$alert_slow_batches" -gt 0 ] && [ "$alert_slow_batches" -lt 3 ]; then
                        log "正在等待入站低速复核（${alert_slow_batches}/3），暂缓本轮拥塞切换/中止"
                    else
                        now_epoch_var now
                        mark_source_cooldown "$current_url" $((now + 1800)) "slow_source"
                        failed_in_round+="${current_url}|"
                        slow_source_switches=$((slow_source_switches + 1))
                        if [ "$alert_signaled" -eq 0 ] && [ "$slow_source_switches" -le 1 ] && select_next_download_source "$now" "$failed_in_round" current_url resolved_ip url_host url_port; then
                            escaped_url="${current_url//\\/\\\\}"
                            escaped_url="${escaped_url//\"/\\\"}"
                            unit_bytes=0
                            transient_fails=0
                            use_range=1
                            slow_batches=0
                            alert_slow_batches=0
                            log "当前源持续低速，切换备用下载源验证：$current_url（预检 IP=${resolved_ip:-未启用}）"
                            continue
                        fi
                        congestion_aborted=1
                        cooldown_until="$(calc_congestion_cooldown_until "$now")"
                        log "连续 ${slow_batches} 批下载速率低于预期 ${DOWNLOAD_CONGESTION_RATIO_PCT}%，疑似入站拥塞/限速，中止本轮补流并冷却 $((cooldown_until > now ? cooldown_until - now : 0))s"
                        break
                    fi
                fi
            else
                slow_batches=0
            fi
        fi

        if [ "$deficit" -gt 0 ] && [ "$DOWNLOAD_COOLDOWN_SECONDS" -gt 0 ]; then
            min_cool=$((DOWNLOAD_COOLDOWN_SECONDS / 2))
            [ "$min_cool" -ge 1 ] || min_cool=1
            cool_sec=$((min_cool + RANDOM % (DOWNLOAD_COOLDOWN_SECONDS - min_cool + 1)))
            if [ "$round_deadline" -gt 0 ]; then
                now_epoch_var now
                remaining_time=$((round_deadline - now))
                [ "$remaining_time" -gt 0 ] || continue
                [ "$cool_sec" -lt "$remaining_time" ] || cool_sec="$remaining_time"
            fi
            [ "$cool_sec" -gt 0 ] && sleep "$cool_sec"
        fi
    done

    now_epoch_var now
    if [ "$deficit" -le 0 ]; then
        final_status="已完成"
    elif [ "$congestion_aborted" -eq 1 ]; then
        final_status="拥塞退避"
    elif [ "$failed" -eq 1 ]; then
        final_status="失败"
    elif [ "$peak_paused" -eq 1 ]; then
        final_status="晚高峰暂停"
    elif [ "$timed_out" -eq 1 ]; then
        final_status="部分完成"
    else
        final_status="部分完成"
    fi
    write_worker_status "$final_status" "$downloaded" "$deficit" "$now" "$cooldown_until"
    log "本轮下载结束（${final_status}），实收 ${downloaded} bytes，剩余缺口：${deficit} bytes"
}

sync_worker_progress() {
    local inc
    read_worker_status || return 1
    if [ "$W_DOWNLOADED" -gt "$WORKER_REPORTED_BYTES" ]; then
        inc=$((W_DOWNLOADED - WORKER_REPORTED_BYTES))
        WORKER_REPORTED_BYTES="$W_DOWNLOADED"
        ST_DOWNLOAD_LAST_BYTES="$W_DOWNLOADED"
        ST_HOUR_DOWNLOAD_BYTES=$((ST_HOUR_DOWNLOAD_BYTES + inc))
        ST_MONTH_DOWNLOAD_BYTES=$((ST_MONTH_DOWNLOAD_BYTES + inc))
        ST_DOWNLOAD_TOTAL_BYTES=$((ST_DOWNLOAD_TOTAL_BYTES + inc))
        return 0
    fi
    return 1
}

poll_download_worker() {
    [ -n "$DOWNLOAD_WORKER_PID" ] || return 1
    local changed=0 now
    if sync_worker_progress; then
        changed=1
    fi
    if ! kill -0 "$DOWNLOAD_WORKER_PID" 2>/dev/null; then
        wait "$DOWNLOAD_WORKER_PID" 2>/dev/null || true
        DOWNLOAD_WORKER_PID=''
        rm -f "$DOWNLOAD_PID_FILE"
        if sync_worker_progress; then
            changed=1
        fi
        if read_worker_status; then
            if [ -n "$W_STATUS" ] && [ "$W_STATUS" != "下载中" ]; then
                ST_DOWNLOAD_LAST_STATUS="$W_STATUS"
            else
                ST_DOWNLOAD_LAST_STATUS="失败"
            fi
            if [ "$W_FINISHED_EPOCH" -gt 0 ]; then
                ST_DOWNLOAD_LAST_FINISHED_EPOCH="$W_FINISHED_EPOCH"
            else
                now_epoch_var now
                ST_DOWNLOAD_LAST_FINISHED_EPOCH="$now"
            fi
            if [ "$W_COOLDOWN_UNTIL" -gt 0 ]; then
                ST_DOWNLOAD_COOLDOWN_UNTIL="$W_COOLDOWN_UNTIL"
            elif [ "$ST_DOWNLOAD_LAST_STATUS" = "已完成" ]; then
                ST_DOWNLOAD_COOLDOWN_UNTIL=0
            fi
        else
            ST_DOWNLOAD_LAST_STATUS="失败"
            now_epoch_var now
            ST_DOWNLOAD_LAST_FINISHED_EPOCH="$now"
        fi
        WORKER_REPORTED_BYTES=0
        state_save_all
        return 0
    fi
    [ "$changed" -eq 1 ] && return 0 || return 1
}

stop_download_worker() {
    [ -n "$DOWNLOAD_WORKER_PID" ] || return 0
    if kill -0 "$DOWNLOAD_WORKER_PID" 2>/dev/null; then
        kill -TERM "$DOWNLOAD_WORKER_PID" 2>/dev/null || true
        local i
        for i in 1 2 3 4 5 6; do
            kill -0 "$DOWNLOAD_WORKER_PID" 2>/dev/null || break
            sleep 0.5
        done
        if kill -0 "$DOWNLOAD_WORKER_PID" 2>/dev/null; then
            kill -KILL "$DOWNLOAD_WORKER_PID" 2>/dev/null || true
        fi
    fi
    wait "$DOWNLOAD_WORKER_PID" 2>/dev/null || true
    sync_worker_progress || true
    if [ "$ST_DOWNLOAD_LAST_STATUS" = "下载中" ]; then
        ST_DOWNLOAD_LAST_STATUS="已中断"
        now_epoch_var ST_DOWNLOAD_LAST_FINISHED_EPOCH
    fi
    DOWNLOAD_WORKER_PID=''
    WORKER_REPORTED_BYTES=0
    rm -f "$DOWNLOAD_PID_FILE"
}

trigger_hourly_check() {
    local target_hour="$1" prev_hour_rx="$2" prev_hour_tx="$3" prev_hour_dl="$4" now="$5"
    local deficit

    ST_DOWNLOAD_LAST_CHECK_EPOCH="$now"
    ST_DOWNLOAD_LAST_CHECK_HOUR="$target_hour"
    ST_MONTH_DOWNLOAD_CHECKS=$((ST_MONTH_DOWNLOAD_CHECKS + 1))

    if [ "$DOWNLOAD_ENABLED" != true ]; then
        ST_DOWNLOAD_LAST_DEFICIT_BYTES=0
        ST_DOWNLOAD_LAST_BYTES=0
        ST_DOWNLOAD_LAST_STATUS="已关闭"
        ST_DOWNLOAD_LAST_FINISHED_EPOCH="$now"
        return 0
    fi

    if [ -n "$DOWNLOAD_WORKER_PID" ] && kill -0 "$DOWNLOAD_WORKER_PID" 2>/dev/null; then
        log "小时 ${target_hour} 到达检查点，但上一轮补充下载仍在进行中，跳过重复启动"
        return 0
    fi

    deficit="$(calc_deficit_bytes "$prev_hour_rx" "$prev_hour_tx" "$prev_hour_dl")"
    ST_DOWNLOAD_LAST_DEFICIT_BYTES="$deficit"
    ST_DOWNLOAD_LAST_BYTES=0

    if [ "$deficit" -le 0 ]; then
        ST_DOWNLOAD_LAST_STATUS="无缺口"
        ST_DOWNLOAD_LAST_FINISHED_EPOCH="$now"
        return 0
    fi

    if [ "$PEAK_DOWNLOAD_MODE" = pause ] && is_peak_now "$now"; then
        ST_DOWNLOAD_LAST_STATUS="晚高峰暂停"
        ST_DOWNLOAD_LAST_FINISHED_EPOCH="$now"
        log "小时 ${target_hour} 缺口 ${deficit} bytes，当前处于北京时间晚高峰（PEAK_DOWNLOAD_MODE=pause），跳过本轮补流"
        return 0
    fi

    if [ "$DOWNLOAD_CONGESTION_BACKOFF" = true ] && [ "$ST_DOWNLOAD_COOLDOWN_UNTIL" -gt "$now" ]; then
        ST_DOWNLOAD_LAST_STATUS="拥塞退避"
        ST_DOWNLOAD_LAST_FINISHED_EPOCH="$now"
        log "小时 ${target_hour} 缺口 ${deficit} bytes，处于入站拥塞退避冷却期（剩余 $((ST_DOWNLOAD_COOLDOWN_UNTIL - now))s），跳过本轮补流"
        return 0
    fi

    rm -f "$DOWNLOAD_STATUS_FILE"
    WORKER_REPORTED_BYTES=0
    ST_DOWNLOAD_LAST_STATUS="下载中"
    state_save_all
    run_download_worker "$deficit" "$target_hour" &
    DOWNLOAD_WORKER_PID=$!
    printf '%s\n' "$DOWNLOAD_WORKER_PID" > "$DOWNLOAD_PID_FILE"
}

cleanup_run() {
    if [ -n "${SLEEP_PID:-}" ]; then
        kill -TERM "$SLEEP_PID" 2>/dev/null || true
    fi
    stop_download_worker
    if [ -n "${RUN_IFACE:-}" ]; then
        cleanup_tc "$RUN_IFACE"
    fi
    ST_CURRENT_RATE="none"
    ST_ACTIVE_QDISC="none"
    ST_ACTIVE_PROFILE="offpeak"
    ST_ACTIVE_SECONDS=0
    ST_RETRANS_PCT="0.0"
    ST_RETRANS_ALERT=0
    state_save_all 2>/dev/null || true
    rm -f "$PID_FILE" "$DOWNLOAD_PID_FILE" "$WORKER_CTRL_FILE" "$BW_SIGNAL_FILE"
    RUN_IFACE=''
}

show_dashboard() {
    load_config
    state_load_all
    local iface service_state now hour month beijing_now rx=0 tx=0 live_drx=0 live_dtx=0
    local hour_rx hour_tx month_rx month_tx business_hour_rx business_month_rx effective_hour_rx effective_month_rx
    local target gap ratio month_target month_gap rate_label qdisc_label direction_text
    local service_color download_color download_state gap_color month_start_time
    local profile_label active_stages_disp retrans_label retrans_color peak_dl_label
    local blue='' green='' yellow='' cyan='' dim='' reset=''

    if [ "$COLOR_OUTPUT" -eq 1 ] || [ -t 1 ]; then
        blue=$'\033[94m'; green=$'\033[92m'; yellow=$'\033[93m'; cyan=$'\033[96m'
        dim=$'\033[92m'; reset=$'\033[0m'
    fi

    iface="$(detect_iface 2>/dev/null || true)"
    [ -n "$iface" ] || iface="unknown"
    service_state="$(systemctl is-active adaptive-traffic.service 2>/dev/null || true)"
    [ -n "$service_state" ] || service_state="inactive"
    now_epoch_var now
    beijing_hour_month_vars "$now" hour month
    beijing_now="$(beijing_date -d "@$now" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || beijing_date '+%Y-%m-%d %H:%M:%S')"

    if [ "$iface" != unknown ]; then
        read_stats_counters_vars "$iface" rx tx 2>/dev/null || { rx=0; tx=0; }
    fi

    local cur_identity
    cur_identity="$(stats_identity "$iface")"

    if [ "$ST_STATS_SCHEMA" -ge 2 ] && [ "$ST_STATS_IDENTITY" = "$cur_identity" ]; then
        if [ "$rx" -ge "$ST_LAST_STATS_RX" ]; then live_drx=$((rx - ST_LAST_STATS_RX)); else live_drx="$rx"; fi
        if [ "$tx" -ge "$ST_LAST_STATS_TX" ]; then live_dtx=$((tx - ST_LAST_STATS_TX)); else live_dtx="$tx"; fi
        if [ "$ST_HOUR" = "$hour" ]; then
            hour_rx=$((ST_HOUR_ACCUM_RX + live_drx))
            hour_tx=$((ST_HOUR_ACCUM_TX + live_dtx))
        else
            hour_rx=0; hour_tx=0; ST_HOUR_DOWNLOAD_BYTES=0
        fi
        if [ "$ST_MONTH" = "$month" ]; then
            month_rx=$((ST_MONTH_ACCUM_RX + live_drx))
            month_tx=$((ST_MONTH_ACCUM_TX + live_dtx))
        else
            month_rx=0; month_tx=0; ST_MONTH_DOWNLOAD_BYTES=0
        fi
    else
        # 兼容 v1.6.x 状态文件在升级后尚未重启前的展示
        if [ "$ST_HOUR" = "$hour" ]; then
            hour_rx=$((rx - ST_LEGACY_HOUR_START_RX)); [ "$hour_rx" -ge 0 ] || hour_rx=0
            hour_tx=$((tx - ST_LEGACY_HOUR_START_TX)); [ "$hour_tx" -ge 0 ] || hour_tx=0
        else
            hour_rx=0; hour_tx=0; ST_HOUR_DOWNLOAD_BYTES=0
        fi
        if [ "$ST_MONTH" = "$month" ]; then
            month_rx=$((rx - ST_LEGACY_MONTH_START_RX)); [ "$month_rx" -ge 0 ] || month_rx=0
            month_tx=$((tx - ST_LEGACY_MONTH_START_TX)); [ "$month_tx" -ge 0 ] || month_tx=0
        else
            month_rx=0; month_tx=0; ST_MONTH_DOWNLOAD_BYTES=0
        fi
    fi

    if [ "$TRAFFIC_STATS_MODE" = port ]; then
        business_hour_rx="$hour_rx"; business_month_rx="$month_rx"
        effective_hour_rx="$business_hour_rx"
        effective_month_rx=$((month_rx + ST_MONTH_DOWNLOAD_BYTES))
    else
        business_hour_rx=$((hour_rx - ST_HOUR_DOWNLOAD_BYTES)); [ "$business_hour_rx" -ge 0 ] || business_hour_rx=0
        business_month_rx=$((month_rx - ST_MONTH_DOWNLOAD_BYTES)); [ "$business_month_rx" -ge 0 ] || business_month_rx=0
        effective_hour_rx="$business_hour_rx"
        effective_month_rx="$month_rx"
    fi

    month_target="$(awk -v tx="$month_tx" -v fraction="$DOWNLOAD_RX_FRACTION" 'BEGIN {printf "%.0f", tx*fraction}')"
    month_gap=$((month_target - effective_month_rx)); [ "$month_gap" -gt 0 ] || month_gap=0
    target="$(awk -v tx="$hour_tx" -v fraction="$DOWNLOAD_RX_FRACTION" 'BEGIN {printf "%.0f", tx*fraction}')"
    gap=$((target - effective_hour_rx)); [ "$gap" -gt 0 ] || gap=0
    if [ "$hour_tx" -gt 0 ]; then
        ratio="$(awk -v rx="$effective_hour_rx" -v tx="$hour_tx" 'BEGIN {printf "%.1f%%", rx/tx*100}')"
    else
        ratio="--"
    fi

    month_start_time="$(format_full_time "$ST_MONTH_START_EPOCH")"
    if [ "$ST_CURRENT_RATE" = "none" ]; then
        if [ "$service_state" = activating ]; then rate_label="启动中"; else rate_label="未运行"; fi
    else
        rate_label="${ST_CURRENT_RATE} Mbps"
    fi
    case "$ST_ACTIVE_QDISC" in
        cake) qdisc_label="CAKE" ;;
        tbf+fq) qdisc_label="TBF+FQ" ;;
        tbf+fq_codel) qdisc_label="TBF+FQ-CoDel" ;;
        tbf) qdisc_label="TBF" ;;
        *) qdisc_label="$QDISC_TYPE" ;;
    esac
    [ "$DIRECTION" = both ] && direction_text="双向" || direction_text="出站"
    if [ "$service_state" = active ]; then service_color="$green"; else service_color="$yellow"; fi
    if [ "$DOWNLOAD_ENABLED" = true ]; then download_state="已开启"; download_color="$green"; else download_state="已关闭"; download_color="$dim"; fi
    if [ "$gap" -eq 0 ]; then gap_color="$green"; else gap_color="$yellow"; fi
    if [ "$PEAK_ENABLED" = true ]; then
        if is_peak_now "$now"; then
            profile_label="晚高峰 (${PEAK_WINDOW})"
            active_stages_disp="$PEAK_RATE_STAGES"
        else
            profile_label="平峰 (晚高峰 ${PEAK_WINDOW})"
            active_stages_disp="$RATE_STAGES"
        fi
    else
        profile_label="平峰 (晚高峰已关闭)"
        active_stages_disp="$RATE_STAGES"
    fi
    if [ "$RETRANS_ENABLED" != true ]; then
        retrans_label="已关闭"
        retrans_color="$dim"
    elif [ "$ST_RETRANS_ALERT" -eq 1 ]; then
        retrans_label="应急锁定 (${ST_RETRANS_PCT}% ≥ ${RETRANS_TRIGGER_PCT}%)"
        retrans_color="$yellow"
    else
        retrans_label="正常 (${ST_RETRANS_PCT}%)"
        retrans_color="$green"
    fi
    case "$PEAK_DOWNLOAD_MODE" in
        half) peak_dl_label="晚高峰折半" ;;
        pause) peak_dl_label="晚高峰暂停" ;;
        *) peak_dl_label="晚高峰全速" ;;
    esac

    printf '%s=== 自适应限速与流量管理 v%s ===%s\n' "$blue" "$SCRIPT_VERSION" "$reset"
    printf '%s服务：%s%-10s%s | 网卡：%s%-12s%s | 限速方向：%s%s%s | 队列：%s%s%s\n' \
        "$dim" "$service_color" "$service_state" "$reset" "$cyan" "$iface" "$reset" "$yellow" "$direction_text" "$reset" "$cyan" "$qdisc_label" "$reset"
    if [ "$TRAFFIC_STATS_MODE" = port ]; then
        printf '流量统计模式：%s代理端口统计（估算）%s | 端口（TCP/UDP）：%s%s%s\n' "$cyan" "$reset" "$blue" "$(port_list_label)" "$reset"
    else
        printf '流量统计模式：%s整卡统计%s\n' "$cyan" "$reset"
    fi
    printf '当前限速：%s%s%s | 活跃计时：%s%ss%s | 时段：%s%s%s\n' \
        "$yellow" "$rate_label" "$reset" "$yellow" "$ST_ACTIVE_SECONDS" "$reset" "$cyan" "$profile_label" "$reset"
    printf '生效阶段：%s%s%s\n' "$cyan" "$(format_rate_stages "$active_stages_disp")" "$reset"
    printf '重传自保：%s%s%s（≥%s%%/%ss 应急 ≤%sM）| CAKE：%s%sms/%s%s\n' \
        "$retrans_color" "$retrans_label" "$reset" "$RETRANS_TRIGGER_PCT" "$RETRANS_TRIGGER_SECONDS" "$RETRANS_EMERGENCY_MBPS" "$cyan" "$CAKE_RTT_MS" "$CAKE_OVERHEAD" "$reset"
    if [ "$ALERT_ENABLED" = true ]; then
        local alert_channel='未配置'
        if [ "$ALERT_WECOM_MODE" = app ] && [ -r "$ALERT_WECOM_APP_FILE" ]; then
            alert_channel='自建应用'
        elif [ "$ALERT_WECOM_MODE" = webhook ] && [ -n "$ALERT_WECOM_WEBHOOK" ]; then
            alert_channel='群机器人'
        fi
        printf '疑似限速监控：%s已开启%s（< %s Mbps；出站 %s 秒 / 入站双源各 3 批）| 企业微信：%s\n' \
            "$green" "$reset" "$ALERT_LOW_MBPS" "$ALERT_DURATION_SECONDS" "$alert_channel"
    else
        printf '疑似限速监控：%s已关闭%s\n' "$dim" "$reset"
    fi
    if [ "$ST_BW_LAST_ALERT_EPOCH" -gt 0 ]; then
        printf '最近链路事件：%s%s%s | %s | %s\n' "$yellow" "$ST_BW_LAST_ALERT_TYPE" "$reset" "$(format_full_time "$ST_BW_LAST_ALERT_EPOCH")" "$ST_BW_LAST_ALERT_DETAIL"
    fi
    if [ "$ST_BW_OUT_ACTIVE" -eq 1 ] || [ "$ST_BW_IN_ACTIVE" -eq 1 ]; then
        printf '疑似异常待解除：出站 %s | 入站 %s\n' "$([ "$ST_BW_OUT_ACTIVE" -eq 1 ] && printf '是' || printf '否')" "$([ "$ST_BW_IN_ACTIVE" -eq 1 ] && printf '是' || printf '否')"
    fi
    if [ "$RECOVERY_MODE" = gradual ]; then
        printf '高载降挡：≥ %s%s Mbps%s | 渐进回血：< %s%s Mbps%s（%s%sx%s，底挡缓冲 %s%ss%s）| 北京时间：%s%s%s\n' \
            "$yellow" "$ACTIVE_RATE_MBPS" "$reset" "$yellow" "$RECOVERY_RATE_MBPS" "$reset" "$cyan" "$RECOVERY_DECAY_RATIO" "$reset" "$yellow" "$RECOVERY_SECONDS" "$reset" "$cyan" "$beijing_now" "$reset"
    else
        printf '高载降挡：≥ %s%s Mbps%s | 恢复重置：< %s%s Mbps%s 持续 %s%s 秒%s | 北京时间：%s%s%s\n' \
            "$yellow" "$ACTIVE_RATE_MBPS" "$reset" "$yellow" "$RECOVERY_RATE_MBPS" "$reset" "$yellow" "$RECOVERY_SECONDS" "$reset" "$cyan" "$beijing_now" "$reset"
    fi
    printf '%s本小时累计（北京时间）%s | 入站(RX)：%s%s%s | 出站(TX)：%s%s%s | 入/出：%s%s%s\n' \
        "$dim" "$reset" "$cyan" "$(format_bytes "$hour_rx")" "$reset" "$yellow" "$(format_bytes "$hour_tx")" "$reset" "$green" "$ratio" "$reset"
    printf '入站拆分：%s %s（用于本小时目标）| 本小时执行上轮补充 %s\n' \
        "$(if [ "$TRAFFIC_STATS_MODE" = port ]; then printf '代理入站估算'; else printf '自然入站约'; fi)" "$(format_bytes "$business_hour_rx")" "$(format_bytes "$ST_HOUR_DOWNLOAD_BYTES")"
    printf '当前小时目标：出站 × %s%s%s = %s%s%s | 当前小时缺口：%s%s%s\n' \
        "$yellow" "$DOWNLOAD_RX_FRACTION" "$reset" "$green" "$(format_bytes "$target")" "$reset" "$gap_color" "$(format_bytes "$gap")" "$reset"
    local backup_count=0
    if [ -n "${DOWNLOAD_BACKUP_URLS:-}" ]; then
        local -a _bk_arr=()
        IFS=',' read -ra _bk_arr <<< "$DOWNLOAD_BACKUP_URLS"
        backup_count="${#_bk_arr[@]}"
    fi
    printf '补充下载：%s%s%s | 速率上限：%s%s Mbps%s | 源池：%s1+%s 源（CN预检%s）%s\n' \
        "$download_color" "$download_state" "$reset" "$yellow" "$(awk -v bytes="${DOWNLOAD_RATE_LIMIT:-0}" 'BEGIN {if (bytes > 0) printf "%.1f", bytes*8/1000000; else printf "不限速"}')" "$reset" "$cyan" "$backup_count" "$([ "$DOWNLOAD_CN_PREFLIGHT" = true ] && printf '开' || printf '关')" "$reset"
    printf '补充策略：%s%s / 抖动%s%% / 避让%s / 拥塞退避%s%s\n' \
        "$cyan" "$peak_dl_label" "$DOWNLOAD_JITTER_MIN_PCT" "$([ "$DOWNLOAD_BUSY_AVOID" = true ] && printf '开' || printf '关')" "$([ "$DOWNLOAD_CONGESTION_BACKOFF" = true ] && printf '开' || printf '关')" "$reset"
    local cooldown_suffix=''
    if [ "$DOWNLOAD_CONGESTION_BACKOFF" = true ] && [ "$ST_DOWNLOAD_COOLDOWN_UNTIL" -gt "$now" ]; then
        cooldown_suffix="（冷却至 $(format_time "$ST_DOWNLOAD_COOLDOWN_UNTIL")）"
    fi
    printf '补充记录：%s%s%s%s | 检查缺口：%s | 本次：%s%s%s | 上次：%s | 下次：%s | 累计：%s\n' \
        "$download_color" "$ST_DOWNLOAD_LAST_STATUS" "$cooldown_suffix" "$reset" "$(format_bytes "$ST_DOWNLOAD_LAST_DEFICIT_BYTES")" "$cyan" "$(format_bytes "$ST_DOWNLOAD_LAST_BYTES")" "$reset" "$(format_time "$ST_DOWNLOAD_LAST_CHECK_EPOCH")" "$(format_time "$ST_DOWNLOAD_NEXT_CHECK_EPOCH")" "$(format_bytes "$ST_DOWNLOAD_TOTAL_BYTES")"
    printf '本月累计（北京时间）：统计入站 %s | 出站 %s | 目标入站 %s\n' \
        "$(format_bytes "$month_rx")" "$(format_bytes "$month_tx")" "$(format_bytes "$month_target")"
    printf '本月入站拆分：%s %s | 补充下载 %s | 合计用于目标 %s\n' \
        "$(if [ "$TRAFFIC_STATS_MODE" = port ]; then printf '代理入站估算'; else printf '其他入站约'; fi)" "$(format_bytes "$business_month_rx")" "$(format_bytes "$ST_MONTH_DOWNLOAD_BYTES")" "$(format_bytes "$effective_month_rx")"
    printf '统计起始时间：%s | 本月累计缺口：%s | 已补充：%s | 检查 %s 次\n' \
        "$month_start_time" "$(format_bytes "$month_gap")" "$(format_bytes "$ST_MONTH_DOWNLOAD_BYTES")" "$ST_MONTH_DOWNLOAD_CHECKS"
    printf '%s------------------------------------------------------------%s\n' "$dim" "$reset"
}

run() {
    have ip || die "缺少 iproute2（ip 命令）"
    have tc || die "缺少 iproute2（tc 命令）"
    have awk || die "缺少 awk"
    have curl || die "缺少 curl"
    have flock || die "缺少 flock（util-linux）"
    load_config
    validate_config || die "配置校验失败，请检查 $CONFIG_FILE"

    local iface identity now hour month
    local prev_raw_rx=0 prev_raw_tx=0 raw_rx=0 raw_tx=0 rx=0 tx=0
    local prev_cs=0 now_cs=0 dt_cs=100 d_rx=0 d_tx=0 sample_bytes=0 sample_bps=0
    local active_threshold_bps=0 recovery_threshold_bps=0 recovery_cs=0 decay_ratio_pct=100
    local active_profile='offpeak' new_profile='offpeak' active_stages="$RATE_STAGES"
    local finite_stage_sec=0 max_elapsed_cs=0 decay_cs=0 elapsed_cs=0 low_rate_cs=0 elapsed=0
    local current_rate='' stage_target='' applied_rate='' last_state_flush=0 last_port_poll=0 last_qdisc_check=0 state_dirty=0
    local snmp_ok=0 cur_out=0 cur_ret=0 prev_out=0 prev_ret=0 d_out=0 d_ret=0
    local win_idx=0 win_out_sum=0 win_ret_sum=0 tx15_idx=0 tx15_bytes_sum=0 tx15_cs_sum=0 tx15_bps=0
    local retrans_win=30 retrans_min_bps=0 retrans_trigger_x10=80 retrans_clear_x10=30 retrans_trigger_cs=1500
    local retrans_pct_x10=0 retrans_pct_str='0.0' retrans_high_cs=0 retrans_alert=0 active_flow=0
    local busy_mode=0 new_busy_mode=0 i last_alert_probe=0 alert_probe_dt=5 alert_threshold_bps=0 queued_count=0 queued_bytes=0
    OUTBOUND_LOW_SINCE=0
    OUTBOUND_LOW_SEC=0
    OUTBOUND_MISS_STREAK=0
    OUTBOUND_RECOVER_SINCE=0
    local bw_signal_type='' bw_signal_epoch=0 bw_arg1='' bw_arg2='' bw_arg3='' bw_arg4='' bw_arg5='' bw_eff_text=''
    local alert_speed_bps=0 alert_speed_ready=0 port_alert_rx=0 port_alert_tx=0 port_alert_prev_tx=0 port_alert_prev_cs=0 port_alert_have_base=0
    local port_alert_idx=0 port_alert_samples=0 port_alert_bytes_sum=0 port_alert_cs_sum=0 port_alert_delta=0 port_alert_cs=0
    local alert_port_text='' alert_tx15_text='' alert_queue_text='' alert_diag='' alert_diag_in='' alert_condition=0
    local -a win_out_arr=() win_ret_arr=() tx15_bytes_arr=() tx15_cs_arr=() port_alert_bytes_arr=() port_alert_cs_arr=()

    iface="$(detect_iface)" || die "无法检测默认路由网卡"
    [ -n "$iface" ] || die "无法检测默认路由网卡"

    if [ "$TRAFFIC_STATS_MODE" = port ]; then
        setup_port_counters "$iface"
    else
        cleanup_port_counters
    fi

    # 清理上次可能残留的 IFB/ingress 规则
    if [ "$DIRECTION" != both ]; then
        tc filter del dev "$iface" parent ffff: 2>/dev/null || true
        tc qdisc del dev "$iface" ingress 2>/dev/null || true
        tc qdisc del dev ifb-at root 2>/dev/null || true
        ip link del ifb-at 2>/dev/null || true
    fi

    RUN_IFACE="$iface"
    mkdir -p "$CONFIG_DIR"
    printf '%s\n' "$$" > "$PID_FILE"
    trap cleanup_run EXIT
    trap 'exit 0' INT TERM

    active_threshold_bps="$(awk -v m="$ACTIVE_RATE_MBPS" 'BEGIN {printf "%.0f", m*1000000}')"
    recovery_threshold_bps="$(awk -v m="$RECOVERY_RATE_MBPS" 'BEGIN {printf "%.0f", m*1000000}')"
    alert_threshold_bps="$(awk -v m="$ALERT_LOW_MBPS" 'BEGIN {printf "%.0f", m*1000000}')"
    recovery_cs=$((RECOVERY_SECONDS * 100))
    decay_ratio_pct="$(awk -v r="$RECOVERY_DECAY_RATIO" 'BEGIN {printf "%.0f", r*100}')"
    [ "$decay_ratio_pct" -gt 0 ] || decay_ratio_pct=100

    retrans_win="$RETRANS_WINDOW_SECONDS"
    [ "$retrans_win" -ge 10 ] || retrans_win=30
    retrans_min_bps="$(awk -v m="$RETRANS_MIN_RATE_MBPS" 'BEGIN {printf "%.0f", m*1000000}')"
    retrans_trigger_x10="$(awk -v p="$RETRANS_TRIGGER_PCT" 'BEGIN {printf "%.0f", p*10}')"
    retrans_clear_x10="$(awk -v p="$RETRANS_CLEAR_PCT" 'BEGIN {printf "%.0f", p*10}')"
    retrans_trigger_cs=$((RETRANS_TRIGGER_SECONDS * 100))
    for ((i = 0; i < retrans_win; i++)); do
        win_out_arr[i]=0
        win_ret_arr[i]=0
    done
    for ((i = 0; i < 15; i++)); do
        tx15_bytes_arr[i]=0
        tx15_cs_arr[i]=0
    done
    for ((i = 0; i < 3; i++)); do
        port_alert_bytes_arr[i]=0
        port_alert_cs_arr[i]=0
    done
    if [ "$RETRANS_ENABLED" = true ] && read_tcp_snmp_vars prev_out prev_ret; then
        snmp_ok=1
    fi

    read_counters_vars "$iface" prev_raw_rx prev_raw_tx
    read_uptime_cs_var prev_cs
    if [ "$TRAFFIC_STATS_MODE" = port ] && read_port_counters_vars port_alert_rx port_alert_prev_tx; then
        port_alert_prev_cs="$prev_cs"
        port_alert_have_base=1
    fi
    now_epoch_var now
    beijing_hour_month_vars "$now" hour month
    identity="$(stats_identity "$iface")"

    if is_peak_now "$now"; then
        active_profile="peak"
        active_stages="$PEAK_RATE_STAGES"
    else
        active_profile="offpeak"
        active_stages="$RATE_STAGES"
    fi
    finite_stage_sec="$(finite_stage_seconds "$active_stages")"
    max_elapsed_cs=$(((finite_stage_sec + RECOVERY_SECONDS) * 100))

    if ! read_stats_counters_vars "$iface" rx tx; then
        rx=0; tx=0
    fi

    state_load_all
    rm -f "$BW_SIGNAL_FILE"
    [ "$ST_BW_OUT_ACTIVE" -eq 0 ] || [ "$ST_BW_OUT_START_EPOCH" -gt 0 ] || ST_BW_OUT_START_EPOCH="$now"
    [ "$ST_BW_IN_ACTIVE" -eq 0 ] || [ "$ST_BW_IN_START_EPOCH" -gt 0 ] || ST_BW_IN_START_EPOCH="$now"

    # 清理异常退出遗留的“下载中”状态
    if [ "$ST_DOWNLOAD_LAST_STATUS" = "下载中" ]; then
        ST_DOWNLOAD_LAST_STATUS="已中断"
    fi

    # 从旧版本（v1.x）首次升级到 v2.0 时，将历史默认比例 1.333333 / 1.4 一次性迁移为 2
    if [ -f "$STATE_FILE" ] && [ "$ST_STATS_SCHEMA" -lt 2 ]; then
        migrate_legacy_fraction || true
    fi

    # 统计来源变更（网卡/模式/端口变化）时重建基线；若为 v1.6.x 升级则无缝迁移历史累计值
    if [ "$ST_STATS_IDENTITY" != "$identity" ]; then
        ST_STATS_IDENTITY="$identity"
        ST_LAST_STATS_RX="$rx"
        ST_LAST_STATS_TX="$tx"
        ST_MONTH="$month"
        ST_MONTH_START_EPOCH="$now"
        ST_MONTH_ACCUM_RX=0
        ST_MONTH_ACCUM_TX=0
        ST_MONTH_DOWNLOAD_BYTES=0
        ST_MONTH_DOWNLOAD_CHECKS=0
        ST_HOUR="$hour"
        ST_HOUR_START_EPOCH="$now"
        ST_HOUR_ACCUM_RX=0
        ST_HOUR_ACCUM_TX=0
        ST_HOUR_DOWNLOAD_BYTES=0
        ST_DOWNLOAD_LAST_CHECK_HOUR=''
        ST_DOWNLOAD_NEXT_CHECK_EPOCH="$(next_hour_epoch "$now")"
        log "统计来源初始化或变更，建立基线：$identity"
    else
        if [ "$ST_STATS_SCHEMA" -lt 2 ]; then
            # 从 v1.6.x 基线偏移模型平滑迁移至 v2.0 增量累计模型
            if [ "$ST_MONTH" = "$month" ] && [ "$rx" -ge "$ST_LEGACY_MONTH_START_RX" ] && [ "$tx" -ge "$ST_LEGACY_MONTH_START_TX" ]; then
                ST_MONTH_ACCUM_RX=$((rx - ST_LEGACY_MONTH_START_RX))
                ST_MONTH_ACCUM_TX=$((tx - ST_LEGACY_MONTH_START_TX))
            else
                ST_MONTH="$month"
                ST_MONTH_START_EPOCH="$now"
                ST_MONTH_ACCUM_RX=0
                ST_MONTH_ACCUM_TX=0
                ST_MONTH_DOWNLOAD_BYTES=0
                ST_MONTH_DOWNLOAD_CHECKS=0
            fi
            if [ "$ST_HOUR" = "$hour" ] && [ "$rx" -ge "$ST_LEGACY_HOUR_START_RX" ] && [ "$tx" -ge "$ST_LEGACY_HOUR_START_TX" ]; then
                ST_HOUR_ACCUM_RX=$((rx - ST_LEGACY_HOUR_START_RX))
                ST_HOUR_ACCUM_TX=$((tx - ST_LEGACY_HOUR_START_TX))
            else
                ST_HOUR="$hour"
                ST_HOUR_START_EPOCH="$now"
                ST_HOUR_ACCUM_RX=0
                ST_HOUR_ACCUM_TX=0
                ST_HOUR_DOWNLOAD_BYTES=0
            fi
            ST_LAST_STATS_RX="$rx"
            ST_LAST_STATS_TX="$tx"
            log "已从旧版本统计基线无缝迁移至增量累计模型：$identity"
        else
            # 同一统计来源重启或机器重启：保留本月/本小时历史累计，仅累加重启后的增量
            local boot_drx=0 boot_dtx=0
            if [ "$rx" -ge "$ST_LAST_STATS_RX" ]; then boot_drx=$((rx - ST_LAST_STATS_RX)); else boot_drx="$rx"; log "检测到统计计数器归零（如系统重启），保留历史累计继续统计"; fi
            if [ "$tx" -ge "$ST_LAST_STATS_TX" ]; then boot_dtx=$((tx - ST_LAST_STATS_TX)); else boot_dtx="$tx"; fi
            ST_LAST_STATS_RX="$rx"
            ST_LAST_STATS_TX="$tx"

            if [ "$ST_MONTH" = "$month" ]; then
                ST_MONTH_ACCUM_RX=$((ST_MONTH_ACCUM_RX + boot_drx))
                ST_MONTH_ACCUM_TX=$((ST_MONTH_ACCUM_TX + boot_dtx))
            else
                ST_MONTH="$month"
                ST_MONTH_START_EPOCH="$now"
                ST_MONTH_ACCUM_RX=0
                ST_MONTH_ACCUM_TX=0
                ST_MONTH_DOWNLOAD_BYTES=0
                ST_MONTH_DOWNLOAD_CHECKS=0
                log "开始统计北京时间月份 $month"
            fi

            if [ "$ST_HOUR" = "$hour" ]; then
                ST_HOUR_ACCUM_RX=$((ST_HOUR_ACCUM_RX + boot_drx))
                ST_HOUR_ACCUM_TX=$((ST_HOUR_ACCUM_TX + boot_dtx))
                log "继续统计北京时间小时 $hour，沿用已有累计"
            else
                ST_HOUR="$hour"
                ST_HOUR_START_EPOCH="$now"
                ST_HOUR_ACCUM_RX=0
                ST_HOUR_ACCUM_TX=0
                ST_HOUR_DOWNLOAD_BYTES=0
                log "开始统计北京时间小时 $hour"
            fi
        fi
        ST_DOWNLOAD_NEXT_CHECK_EPOCH="$(next_hour_epoch "$now")"
    fi

    ST_STATS_SCHEMA=2
    applied_rate="$(stage_rate 0 "$active_stages")"
    apply_rate "$iface" "$applied_rate"
    ST_CURRENT_RATE="$applied_rate"
    ST_ACTIVE_QDISC="$ACTIVE_QDISC_LABEL"
    ST_ACTIVE_PROFILE="$active_profile"
    ST_ACTIVE_SECONDS=0
    ST_RETRANS_PCT="0.0"
    ST_RETRANS_ALERT=0
    write_worker_ctrl 0
    last_state_flush="$now"
    last_port_poll="$now"
    last_qdisc_check="$now"
    last_alert_probe="$now"
    state_save_all

    log "启动 v$SCRIPT_VERSION，网卡=$iface，统计=$identity，方向=$DIRECTION，队列=${ACTIVE_QDISC_LABEL}（配置=$QDISC_TYPE，CAKE_RTT=${CAKE_RTT_MS}ms/${CAKE_OVERHEAD}），当前时段=${active_profile}，生效阶段=${active_stages}，晚高峰=${PEAK_ENABLED}(${PEAK_WINDOW})，重传自保=${RETRANS_ENABLED}(≥${RETRANS_TRIGGER_PCT}%/${RETRANS_TRIGGER_SECONDS}s->${RETRANS_EMERGENCY_MBPS}M)，降挡≥${ACTIVE_RATE_MBPS}M/回血<${RECOVERY_RATE_MBPS}M（${RECOVERY_MODE} ${RECOVERY_DECAY_RATIO}x，缓冲${RECOVERY_SECONDS}s），初始限速=${applied_rate} Mbps，目标倍率=$DOWNLOAD_RX_FRACTION"

    while :; do
        sleep 1 &
        SLEEP_PID=$!
        wait "$SLEEP_PID" 2>/dev/null || true
        SLEEP_PID=''

        read_counters_vars "$iface" raw_rx raw_tx
        read_uptime_cs_var now_cs
        now_epoch_var now
        beijing_hour_month_vars "$now" hour month
        dt_cs=$((now_cs - prev_cs))
        [ "$dt_cs" -gt 0 ] || dt_cs=100
        prev_cs="$now_cs"

        if [ "$raw_rx" -ge "$prev_raw_rx" ]; then d_rx=$((raw_rx - prev_raw_rx)); else d_rx="$raw_rx"; fi
        if [ "$raw_tx" -ge "$prev_raw_tx" ]; then d_tx=$((raw_tx - prev_raw_tx)); else d_tx="$raw_tx"; fi
        prev_raw_rx="$raw_rx"
        prev_raw_tx="$raw_tx"

        # 维护 15 秒出站均速窗口，用于 TCP 重传率活跃门限判断
        tx15_bytes_sum=$((tx15_bytes_sum - tx15_bytes_arr[tx15_idx] + d_tx))
        tx15_cs_sum=$((tx15_cs_sum - tx15_cs_arr[tx15_idx] + dt_cs))
        tx15_bytes_arr[tx15_idx]="$d_tx"
        tx15_cs_arr[tx15_idx]="$dt_cs"
        tx15_idx=$(((tx15_idx + 1) % 15))
        if [ "$tx15_cs_sum" -gt 0 ]; then
            tx15_bps=$((tx15_bytes_sum * 800 / tx15_cs_sum))
        else
            tx15_bps=0
        fi

        # 30 秒滑动窗口 TCP 重传率异常自保
        if [ "$snmp_ok" -eq 1 ] && read_tcp_snmp_vars cur_out cur_ret; then
            if [ "$cur_out" -ge "$prev_out" ]; then d_out=$((cur_out - prev_out)); else d_out=0; fi
            if [ "$cur_ret" -ge "$prev_ret" ]; then d_ret=$((cur_ret - prev_ret)); else d_ret=0; fi
            prev_out="$cur_out"
            prev_ret="$cur_ret"
            win_out_sum=$((win_out_sum - win_out_arr[win_idx] + d_out))
            win_ret_sum=$((win_ret_sum - win_ret_arr[win_idx] + d_ret))
            win_out_arr[win_idx]="$d_out"
            win_ret_arr[win_idx]="$d_ret"
            win_idx=$(((win_idx + 1) % retrans_win))
            if [ "$win_out_sum" -gt 0 ]; then
                retrans_pct_x10=$((win_ret_sum * 1000 / win_out_sum))
            else
                retrans_pct_x10=0
            fi
            retrans_pct_str="$((retrans_pct_x10 / 10)).$((retrans_pct_x10 % 10))"
            ST_RETRANS_PCT="$retrans_pct_str"

            if [ "$tx15_bps" -ge "$retrans_min_bps" ] && [ "$win_out_sum" -ge "$RETRANS_MIN_OUTSEGS" ]; then
                active_flow=1
            else
                active_flow=0
            fi

            if [ "$active_flow" -eq 1 ] && [ "$retrans_pct_x10" -ge "$retrans_trigger_x10" ]; then
                retrans_high_cs=$((retrans_high_cs + dt_cs))
                if [ "$retrans_high_cs" -ge "$retrans_trigger_cs" ] && [ "$retrans_alert" -eq 0 ]; then
                    retrans_alert=1
                    ST_RETRANS_ALERT=1
                    elapsed_cs="$(advance_one_stage_elapsed_cs "$((elapsed_cs / 100))" "$active_stages")"
                    if [ "$RECOVERY_MODE" = gradual ] && [ "$elapsed_cs" -gt "$max_elapsed_cs" ]; then
                        elapsed_cs="$max_elapsed_cs"
                    fi
                    state_dirty=1
                    log "重传率异常自保触发：${retrans_win}s 重传率 ${retrans_pct_str}%（OutSegs=${win_out_sum}, Retrans=${win_ret_sum}），主动降挡并启用应急上限"
                fi
            else
                retrans_high_cs=0
                if [ "$retrans_alert" -eq 1 ] && { [ "$retrans_pct_x10" -le "$retrans_clear_x10" ] || [ "$active_flow" -eq 0 ]; }; then
                    retrans_alert=0
                    ST_RETRANS_ALERT=0
                    state_dirty=1
                    log "重传率恢复正常（${retrans_pct_str}%），解除应急锁定"
                fi
            fi
        fi

        # 检查北京时间晚高峰时段切换（保留 elapsed_cs，仅按新阶段上限裁剪并热改 tc）
        if is_peak_now "$now"; then new_profile="peak"; else new_profile="offpeak"; fi
        if [ "$new_profile" != "$active_profile" ]; then
            active_profile="$new_profile"
            ST_ACTIVE_PROFILE="$active_profile"
            if [ "$active_profile" = peak ]; then
                active_stages="$PEAK_RATE_STAGES"
                log "进入北京时间晚高峰时段（${PEAK_WINDOW}），切换限速阶段：$active_stages"
            else
                active_stages="$RATE_STAGES"
                log "退出北京时间晚高峰时段，恢复平峰限速阶段：$active_stages"
            fi
            finite_stage_sec="$(finite_stage_seconds "$active_stages")"
            max_elapsed_cs=$(((finite_stage_sec + RECOVERY_SECONDS) * 100))
            if [ "$RECOVERY_MODE" = gradual ] && [ "$elapsed_cs" -gt "$max_elapsed_cs" ]; then
                elapsed_cs="$max_elapsed_cs"
            fi
            state_dirty=1
        fi

        # egress 模式仅按出站采样，避免入站/补充下载干扰出站限速；both 模式按单向峰值采样。
        if [ "$DIRECTION" = both ]; then
            if [ "$d_rx" -gt "$d_tx" ]; then sample_bytes="$d_rx"; else sample_bytes="$d_tx"; fi
        else
            sample_bytes="$d_tx"
        fi
        sample_bps=$((sample_bytes * 800 / dt_cs))

        # 低吞吐本身不能说明限速：必须同时有代理 TCP 发送队列持续积压。
        if [ "$ALERT_ENABLED" = true ] && [ $((now - last_alert_probe)) -ge 5 ]; then
            alert_probe_dt=$((now - last_alert_probe))
            last_alert_probe="$now"
            alert_speed_bps="$tx15_bps"
            alert_speed_ready=1
            if [ "$TRAFFIC_STATS_MODE" = port ]; then
                alert_speed_ready=0
                if read_port_counters_vars port_alert_rx port_alert_tx; then
                    if [ "$port_alert_have_base" -eq 1 ] && [ "$port_alert_tx" -ge "$port_alert_prev_tx" ]; then
                        port_alert_delta=$((port_alert_tx - port_alert_prev_tx))
                        port_alert_cs=$((now_cs - port_alert_prev_cs))
                        [ "$port_alert_cs" -gt 0 ] || port_alert_cs=100
                        port_alert_bytes_sum=$((port_alert_bytes_sum - port_alert_bytes_arr[port_alert_idx] + port_alert_delta))
                        port_alert_cs_sum=$((port_alert_cs_sum - port_alert_cs_arr[port_alert_idx] + port_alert_cs))
                        port_alert_bytes_arr[port_alert_idx]="$port_alert_delta"
                        port_alert_cs_arr[port_alert_idx]="$port_alert_cs"
                        port_alert_idx=$(((port_alert_idx + 1) % 3))
                        [ "$port_alert_samples" -ge 3 ] || port_alert_samples=$((port_alert_samples + 1))
                        if [ "$port_alert_samples" -ge 3 ] && [ "$port_alert_cs_sum" -gt 0 ]; then
                            alert_speed_bps=$((port_alert_bytes_sum * 800 / port_alert_cs_sum))
                            alert_speed_ready=1
                        fi
                    else
                        port_alert_samples=0
                        port_alert_bytes_sum=0
                        port_alert_cs_sum=0
                    fi
                    port_alert_prev_tx="$port_alert_tx"
                    port_alert_prev_cs="$now_cs"
                    port_alert_have_base=1
                else
                    port_alert_have_base=0
                    port_alert_samples=0
                    port_alert_bytes_sum=0
                    port_alert_cs_sum=0
                fi
            fi
            IFS=' ' read -r queued_count queued_bytes <<< "$(proxy_send_queue_stats)"
            alert_port_text='未启用端口统计'
            if [ "$TRAFFIC_STATS_MODE" = port ] && [ "$alert_speed_ready" -eq 1 ]; then
                alert_port_text="$(awk -v b="$alert_speed_bps" 'BEGIN {printf "%.2f Mbps", b/1000000}')"
            fi
            alert_tx15_text="$(awk -v b="$tx15_bps" 'BEGIN {printf "%.2f Mbps", b/1000000}')"
            alert_queue_text="$(format_bytes "${queued_bytes:-0}")"
            alert_diag="代理出站：${alert_port_text}"$'\n'"整卡出站：${alert_tx15_text}（15秒均速）"$'\n'"发送队列：${alert_queue_text}（${queued_count} 条连接）"$'\n'"当前 tc 上限：${applied_rate} Mbps | TCP 重传率：${ST_RETRANS_PCT}%"
            alert_diag_in="代理出站：${alert_port_text} | 整卡出站：${alert_tx15_text}"$'\n'"发送队列：${alert_queue_text}（${queued_count} 条连接）"$'\n'"当前 tc 上限：${applied_rate} Mbps | TCP 重传率：${ST_RETRANS_PCT}%"
            alert_condition=0
            if [ "$alert_speed_ready" -eq 1 ] && [ "${queued_count:-0}" -gt 0 ] && [ "$alert_speed_bps" -lt "$alert_threshold_bps" ] && \
                awk -v rate="$applied_rate" -v low="$ALERT_LOW_MBPS" 'BEGIN {exit !(rate >= low*5)}'; then
                alert_condition=1
            fi
            if update_outbound_alert_state "$now" "$alert_probe_dt" "$alert_condition" "$alert_speed_ready" "$alert_diag"; then
                state_dirty=1
            fi
            if sync_bandwidth_sent_epoch; then state_dirty=1; fi
            (process_bandwidth_notices || true) &
        fi
        if [ -f "$BW_SIGNAL_FILE" ]; then
            IFS=' ' read -r bw_signal_type bw_signal_epoch bw_arg1 bw_arg2 bw_arg3 bw_arg4 bw_arg5 < "$BW_SIGNAL_FILE" || true
            rm -f "$BW_SIGNAL_FILE"
            if is_uint "$bw_signal_epoch" && [ $((now - bw_signal_epoch)) -ge 0 ] && [ $((now - bw_signal_epoch)) -le 120 ]; then
                if [ -z "$alert_diag_in" ]; then
                    alert_diag_in="当前 tc 上限：${applied_rate} Mbps | TCP 重传率：${ST_RETRANS_PCT}%"
                fi
                if [ "$bw_signal_type" = ALERT ] && [ "$ST_BW_IN_ACTIVE" -eq 0 ] && is_uint "$bw_arg1" && is_uint "$bw_arg2" && is_uint "$bw_arg3" ]; then
                    ST_BW_IN_ACTIVE=1
                    ST_BW_IN_START_EPOCH="$bw_signal_epoch"
                    bw_eff_text="$(if [ "$bw_arg3" -gt 0 ]; then awk -v b="$bw_arg3" 'BEGIN {printf "%.2f Mbps", b/1000000}'; else printf '不限速'; fi)"
                    record_bandwidth_alert '入站' "告警阈值：< ${ALERT_LOW_MBPS} Mbps（跨源复核连续低速）"$'\n'"来源 1（${bw_arg4}）：$(awk -v b="$bw_arg1" 'BEGIN {printf "%.2f", b/1000000}') Mbps"$'\n'"来源 2（${bw_arg5}）：$(awk -v b="$bw_arg2" 'BEGIN {printf "%.2f", b/1000000}') Mbps"$'\n'"有效下载上限：${bw_eff_text}"$'\n'"${alert_diag_in}" "$now"
                    state_dirty=1
                elif [ "$bw_signal_type" = RECOVER ] && [ "$ST_BW_IN_ACTIVE" -eq 1 ] && is_uint "$bw_arg1" && is_uint "$bw_arg2" ]; then
                    bw_eff_text="$(if [ "$bw_arg2" -gt 0 ]; then awk -v b="$bw_arg2" 'BEGIN {printf "%.2f Mbps", b/1000000}'; else printf '不限速'; fi)"
                    record_bandwidth_recovery '入站' "异常持续：$((now - ST_BW_IN_START_EPOCH)) 秒（告警阈值 < ${ALERT_LOW_MBPS} Mbps）"$'\n'"恢复来源：${bw_arg3}（连续两批达标）"$'\n'"最近批次：$(awk -v b="$bw_arg1" 'BEGIN {printf "%.2f", b/1000000}') Mbps（有效上限 ${bw_eff_text}）"$'\n'"${alert_diag_in}" "$now"
                    ST_BW_IN_ACTIVE=0
                    ST_BW_IN_START_EPOCH=0
                    state_dirty=1
                fi
            fi
        fi

        if [ "$sample_bps" -ge "$active_threshold_bps" ]; then
            low_rate_cs=0
            elapsed_cs=$((elapsed_cs + dt_cs))
            if [ "$RECOVERY_MODE" = gradual ] && [ "$elapsed_cs" -gt "$max_elapsed_cs" ]; then
                elapsed_cs="$max_elapsed_cs"
            fi
        elif [ "$retrans_alert" -eq 0 ] && [ "$sample_bps" -lt "$recovery_threshold_bps" ]; then
            if [ "$RECOVERY_MODE" = gradual ]; then
                if [ "$elapsed_cs" -gt 0 ]; then
                    decay_cs=$((dt_cs * decay_ratio_pct / 100))
                    [ "$decay_cs" -gt 0 ] || decay_cs=1
                    if [ "$elapsed_cs" -le "$decay_cs" ]; then
                        elapsed_cs=0
                        log "渐进回血完成：活跃计时归零，满额恢复第一阶段"
                    else
                        elapsed_cs=$((elapsed_cs - decay_cs))
                    fi
                fi
            else
                low_rate_cs=$((low_rate_cs + dt_cs))
                if [ "$low_rate_cs" -ge "$recovery_cs" ] && [ "$elapsed_cs" -gt 0 ]; then
                    elapsed_cs=0
                    low_rate_cs=0
                    log "流量恢复：连续 ${RECOVERY_SECONDS}s 低于 ${RECOVERY_RATE_MBPS} Mbps，重新应用第一阶段"
                fi
            fi
        else
            # 位于 [RECOVERY_RATE_MBPS, ACTIVE_RATE_MBPS) 迟滞舒适区或重传自保锁定期间：冻结当前挡位
            low_rate_cs=0
        fi

        elapsed=$((elapsed_cs / 100))
        stage_target="$(stage_rate "$elapsed" "$active_stages")"
        if [ "$retrans_alert" -eq 1 ] && awk -v e="$RETRANS_EMERGENCY_MBPS" 'BEGIN { exit !(e > 0) }'; then
            current_rate="$(min_float_str "$stage_target" "$RETRANS_EMERGENCY_MBPS")"
        else
            current_rate="$stage_target"
        fi
        if [ "$current_rate" != "$applied_rate" ]; then
            local prev_applied="$applied_rate"
            apply_rate "$iface" "$current_rate"
            applied_rate="$current_rate"
            ST_CURRENT_RATE="$current_rate"
            ST_ACTIVE_QDISC="$ACTIVE_QDISC_LABEL"
            ST_ACTIVE_SECONDS="$elapsed"
            state_dirty=1
            if awk -v cur="$current_rate" -v prev="$prev_applied" 'BEGIN { exit !(cur > prev) }'; then
                log "恢复限速：${current_rate} Mbps（队列 ${ACTIVE_QDISC_LABEL}，时段 ${active_profile}，剩余活跃 ${elapsed}s）"
            else
                log "应用限速：${current_rate} Mbps（队列 ${ACTIVE_QDISC_LABEL}，时段 ${active_profile}，活跃 ${elapsed}s）"
            fi
        fi

        # 通知后台补充下载当前业务负载状态（0=正常，1=降半避让，2=暂停避让）
        if [ "$retrans_alert" -eq 1 ] || { [ "$elapsed" -ge "$finite_stage_sec" ] && [ "$sample_bps" -ge "$active_threshold_bps" ]; }; then
            new_busy_mode=2
        elif [ "$sample_bps" -ge "$active_threshold_bps" ] || [ "$elapsed" -gt 0 ]; then
            new_busy_mode=1
        else
            new_busy_mode=0
        fi
        if [ "$new_busy_mode" -ne "$busy_mode" ]; then
            busy_mode="$new_busy_mode"
            write_worker_ctrl "$busy_mode"
        fi

        # 每 60s 巡检 tc qdisc 是否被外部操作清除，若丢失则自愈恢复
        if [ $((now - last_qdisc_check)) -ge 60 ]; then
            if ! qdisc_present_on_dev "$iface" || { [ "$DIRECTION" = both ] && { ! ip link show ifb-at >/dev/null 2>&1 || ! qdisc_present_on_dev ifb-at; }; }; then
                log "检测到网卡队列丢失，自动恢复 ${applied_rate} Mbps 限速规则"
                apply_rate "$iface" "$applied_rate"
            fi
            last_qdisc_check="$now"
        fi

        # 更新流量统计（interface 模式零 fork 直接复用 raw_rx/raw_tx；port 模式每 5s 或跨小时采样 nft）
        local stats_updated=0
        if [ "$TRAFFIC_STATS_MODE" = interface ]; then
            rx="$raw_rx"; tx="$raw_tx"
            stats_updated=1
        elif [ "$ST_HOUR" != "$hour" ] || [ $((now - last_port_poll)) -ge 5 ]; then
            if read_stats_counters_vars "$iface" rx tx; then
                stats_updated=1
                last_port_poll="$now"
            fi
        fi

        if [ "$stats_updated" -eq 1 ]; then
            local inc_rx=0 inc_tx=0
            if [ "$rx" -ge "$ST_LAST_STATS_RX" ]; then inc_rx=$((rx - ST_LAST_STATS_RX)); else inc_rx="$rx"; fi
            if [ "$tx" -ge "$ST_LAST_STATS_TX" ]; then inc_tx=$((tx - ST_LAST_STATS_TX)); else inc_tx="$tx"; fi
            ST_LAST_STATS_RX="$rx"
            ST_LAST_STATS_TX="$tx"
            ST_HOUR_ACCUM_RX=$((ST_HOUR_ACCUM_RX + inc_rx))
            ST_HOUR_ACCUM_TX=$((ST_HOUR_ACCUM_TX + inc_tx))
            ST_MONTH_ACCUM_RX=$((ST_MONTH_ACCUM_RX + inc_rx))
            ST_MONTH_ACCUM_TX=$((ST_MONTH_ACCUM_TX + inc_tx))
        fi

        # 同步后台下载进度与结束状态
        if poll_download_worker; then
            state_dirty=1
        fi

        # 整点跨小时结算：先结算上一小时缺口，再切换小时/月份基线，然后异步拉起下载
        if [ "$ST_HOUR" != "$hour" ]; then
            local closing_hour="$ST_HOUR"
            local closing_rx="$ST_HOUR_ACCUM_RX"
            local closing_tx="$ST_HOUR_ACCUM_TX"
            local closing_dl="$ST_HOUR_DOWNLOAD_BYTES"
            local should_check=0

            if [ "$closing_hour" != 0 ] && [ "$closing_hour" != "$ST_DOWNLOAD_LAST_CHECK_HOUR" ]; then
                should_check=1
            fi

            # 跨月时先切换新月统计基线；随后在 00:00 触发的补量下载实际落入新月网卡流量，其计数与补充量一致归属新月
            if [ "$ST_MONTH" != "$month" ]; then
                ST_MONTH="$month"
                ST_MONTH_START_EPOCH="$now"
                ST_MONTH_ACCUM_RX=0
                ST_MONTH_ACCUM_TX=0
                ST_MONTH_DOWNLOAD_BYTES=0
                ST_MONTH_DOWNLOAD_CHECKS=0
                log "开始统计北京时间月份 $month"
            fi

            ST_HOUR="$hour"
            ST_HOUR_START_EPOCH="$now"
            ST_HOUR_ACCUM_RX=0
            ST_HOUR_ACCUM_TX=0
            ST_HOUR_DOWNLOAD_BYTES=0
            ST_DOWNLOAD_NEXT_CHECK_EPOCH="$(next_hour_epoch "$now")"
            log "开始统计北京时间小时 $hour（上一小时 ${closing_hour} 统计 RX=${closing_rx} TX=${closing_tx} 补充=${closing_dl}）"

            if [ "$should_check" -eq 1 ]; then
                trigger_hourly_check "$closing_hour" "$closing_rx" "$closing_tx" "$closing_dl" "$now"
            fi
            state_dirty=1
        fi

        if [ "$state_dirty" -eq 1 ] || [ $((now - last_state_flush)) -ge 5 ]; then
            ST_ACTIVE_SECONDS="$elapsed"
            state_save_all
            last_state_flush="$now"
            state_dirty=0
        fi
    done
}

install_script_file() {
    local source_script="${BASH_SOURCE[0]:-}" temp_file fetch_url
    mkdir -p "$(dirname "$INSTALL_PATH")"

    if [ -f "$source_script" ] && [[ "$source_script" != /dev/fd/* ]]; then
        source_script="$(readlink -f "$source_script" 2>/dev/null || printf '%s' "$source_script")"
        if [ "$source_script" != "$INSTALL_PATH" ]; then
            install -m 0755 "$source_script" "$INSTALL_PATH"
        else
            chmod 0755 "$INSTALL_PATH"
        fi
    else
        temp_file="$(mktemp)"
        fetch_url="${SCRIPT_URL}?_=$(date +%s)"
        if ! curl -fsSL -H 'Cache-Control: no-cache' -H 'Pragma: no-cache' --connect-timeout 15 --max-time 120 "$fetch_url" -o "$temp_file"; then
            rm -f "$temp_file"
            die "无法从 GitHub 下载最新脚本：$SCRIPT_URL"
        fi
        if ! bash -n "$temp_file"; then
            rm -f "$temp_file"
            die "GitHub 返回的脚本语法检查失败"
        fi
        install -m 0755 "$temp_file" "$INSTALL_PATH"
        rm -f "$temp_file"
    fi
    ln -sfn "$INSTALL_PATH" "$SHORTCUT_PATH"
}

write_service_file() {
    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Adaptive staged traffic controller
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$INSTALL_PATH run
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
KillMode=control-group
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
}

install_service() {
    need_root
    have curl || die "安装和更新需要 curl"
    install_script_file
    load_config
    mkdir -p "$CONFIG_DIR"
    chmod 600 "$CONFIG_FILE" 2>/dev/null || true
    write_service_file
    systemctl daemon-reload
    systemctl enable --now adaptive-traffic.service
    log "服务已安装并启动：adaptive-traffic.service"
    log "快捷命令：xs；脚本路径：$INSTALL_PATH"
}

migrate_legacy_fraction() {
    [ -f "$CONFIG_FILE" ] || return 0
    local legacy_fraction=''
    legacy_fraction="$(awk -F= '
        $1 == "DOWNLOAD_RX_FRACTION" {
            value=$2
            gsub(/[[:space:]"\047]/, "", value)
            if (value == "1.333333" || value == "1.4") { print value; exit }
        }
    ' "$CONFIG_FILE")"
    if [ -n "$legacy_fraction" ]; then
        if set_config_value_raw DOWNLOAD_RX_FRACTION 2; then
            log "已将旧默认入站目标比例从 ${legacy_fraction} 迁移为 2（目标入站为出站的 2 倍）"
        fi
    fi
}

update_script() {
    need_root
    have curl || die "更新需要 curl"
    local temp_file remote_version current_version fetch_url
    temp_file="$(mktemp)"
    echo "正在从 GitHub 获取最新脚本..."
    fetch_url="${SCRIPT_URL}?_=$(date +%s)"
    if ! curl -fsSL -H 'Cache-Control: no-cache' -H 'Pragma: no-cache' --connect-timeout 15 --max-time 120 "$fetch_url" -o "$temp_file"; then
        rm -f "$temp_file"
        die "下载失败：$SCRIPT_URL"
    fi
    if ! bash -n "$temp_file"; then
        rm -f "$temp_file"
        die "远程脚本语法检查失败，已取消更新"
    fi
    current_version="$(grep -E '^readonly SCRIPT_VERSION=' "$INSTALL_PATH" 2>/dev/null | head -1 | cut -d'"' -f2 || true)"
    remote_version="$(grep -E '^readonly SCRIPT_VERSION=' "$temp_file" | head -1 | cut -d'"' -f2 || true)"
    install -m 0755 "$temp_file" "$INSTALL_PATH"
    rm -f "$temp_file"
    ln -sfn "$INSTALL_PATH" "$SHORTCUT_PATH"

    migrate_legacy_fraction || true

    if [ -f "$SERVICE_FILE" ] || systemctl is-enabled adaptive-traffic.service >/dev/null 2>&1; then
        write_service_file
        systemctl daemon-reload
        if systemctl is-active --quiet adaptive-traffic.service 2>/dev/null || systemctl is-enabled adaptive-traffic.service >/dev/null 2>&1; then
            systemctl restart adaptive-traffic.service
        fi
    fi
    echo "更新完成：${current_version:-未知} -> ${remote_version:-未知}"
    echo "当前安装路径：$INSTALL_PATH；快捷命令：$SHORTCUT_PATH"
    log "脚本已从 GitHub 更新：${current_version:-未知} -> ${remote_version:-未知}"
}

uninstall_service() {
    need_root
    load_config 2>/dev/null || true
    local iface
    iface="$(detect_iface 2>/dev/null || true)"
    systemctl disable --now adaptive-traffic.service 2>/dev/null || true
    [ -n "$iface" ] && cleanup_tc "$iface"
    cleanup_port_counters
    rm -f "$SERVICE_FILE" "$SHORTCUT_PATH" "$INSTALL_PATH" "$PID_FILE" "$DOWNLOAD_PID_FILE"
    systemctl daemon-reload
    log "服务、快捷命令、限速队列、端口统计表和安装脚本已移除；配置和日志保留在 $CONFIG_DIR"
}

status() {
    show_dashboard
    printf '配置文件：%s\n' "$CONFIG_FILE"
    printf '快捷命令：%s\n' "$(if [ -L "$SHORTCUT_PATH" ]; then echo "已安装 ($SHORTCUT_PATH)"; else echo '未安装'; fi)"
    printf '最近日志：\n'; tail -n 20 "$LOG_FILE" 2>/dev/null || true
}

pause_menu() {
    read -r -p "按回车返回菜单..." _ || true
}

menu_option() {
    local number="$1" label="$2" blue='' green='' reset=''
    if [ "$COLOR_OUTPUT" -eq 1 ] || [ -t 1 ]; then
        blue=$'\033[94m'; green=$'\033[92m'; reset=$'\033[0m'
    fi
    printf '  %s%s%s. %s%s%s\n' "$blue" "$number" "$reset" "$green" "$label" "$reset"
}

show_tc_status() {
    need_root
    load_config
    local iface
    iface="$(detect_iface)" || return 1
    [ -n "$iface" ] || { echo "无法检测默认路由网卡" >&2; return 1; }
    show_one_tc_stats "$iface" "出站网卡"
    if [ "$DIRECTION" = both ] && ip link show ifb-at >/dev/null 2>&1; then
        echo
        show_one_tc_stats ifb-at "入站整形 IFB"
    fi
}

show_one_tc_stats() {
    local iface="$1" label="$2" raw kind handle rate burst latency bytes packets drops overlimits backlog
    echo "[$label：$iface]"
    raw="$(tc -s qdisc show dev "$iface" 2>/dev/null || true)"
    if [ -z "$raw" ]; then
        echo "  未发现流量队列规则。"
        return 0
    fi
    while IFS='|' read -r kind handle rate burst latency bytes packets drops overlimits backlog; do
        [ -n "$kind" ] || continue
        case "$kind" in
            cake) kind="CAKE 智能队列" ;;
            tbf) kind="TBF 令牌桶" ;;
            fq_codel) kind="FQ-CoDel 公平队列" ;;
            fq) kind="FQ 公平队列" ;;
            ingress) kind="Ingress 入站入口" ;;
            pfifo_fast) kind="PFIFO_FAST 先进先出" ;;
            noqueue) kind="无队列" ;;
            *) kind="$kind 队列" ;;
        esac
        printf '  队列类型：%s（句柄 %s）\n' "$kind" "$handle"
        if [ -n "$rate" ]; then printf '  限速速率：%s\n' "$rate"; else echo '  限速速率：队列未声明固定速率'; fi
        [ -n "$burst" ] && printf '  突发额度：%s\n' "$burst"
        [ -n "$latency" ] && printf '  队列延迟：%s\n' "$latency"
        printf '  累计发送：%s | 数据包：%s\n' "$(format_bytes "${bytes:-0}")" "${packets:-0}"
        printf '  丢包：%s | 超限次数：%s | 当前积压：%s\n' "${drops:-0}" "${overlimits:-0}" "${backlog:-0}"
    done < <(printf '%s\n' "$raw" | awk '
        function emit() { if (kind != "") print kind "|" handle "|" rate "|" burst "|" latency "|" bytes "|" packets "|" drops "|" overlimits "|" backlog }
        /^qdisc / {
            emit()
            kind=$2; handle=$3; rate=""; burst=""; latency=""; bytes=0; packets=0; drops=0; overlimits=0; backlog="0b"
            for (i=1;i<=NF;i++) {
                if ($i=="rate" || $i=="bandwidth") rate=$(i+1)
                if ($i=="burst") burst=$(i+1)
                if ($i=="lat") latency=$(i+1)
            }
        }
        /^ Sent / {
            for (i=1;i<=NF;i++) {
                if ($i=="Sent") bytes=$(i+1)
                if ($i=="pkt") packets=$(i-1)
                if ($i ~ /dropped/) {v=$(i+1); gsub(/[(),]/,"",v); drops=v}
                if ($i=="overlimits") {v=$(i+1); gsub(/[(),]/,"",v); overlimits=v}
            }
        }
        /^ backlog / { backlog=$2; emit(); kind="" }
        END { emit() }
    ')
}

edit_config() {
    need_root
    load_config
    local editor="${EDITOR:-}"
    if [ -z "$editor" ]; then
        if have nano; then editor=nano; elif have vi; then editor=vi; else echo "未找到 nano 或 vi" >&2; return 1; fi
    fi
    "$editor" "$CONFIG_FILE"
}

set_config_value_raw() {
    local key="$1" rhs="$2" temp_file
    mkdir -p "$CONFIG_DIR"
    temp_file="$(mktemp "$CONFIG_DIR/config.XXXXXX")"
    awk -F= -v key="$key" -v rhs="$rhs" '
        $1 == key { print key "=" rhs; found=1; next }
        { print }
        END { if (!found) print key "=" rhs }
    ' "$CONFIG_FILE" > "$temp_file"
    if ! bash -n "$temp_file" 2>/dev/null; then
        rm -f "$temp_file"
        echo "配置文件语法校验失败，未保存。" >&2
        return 1
    fi
    if ! (load_config_from_file "$temp_file" && validate_config); then
        rm -f "$temp_file"
        echo "配置值校验失败，未保存。" >&2
        return 1
    fi
    chmod 600 "$temp_file"
    mv "$temp_file" "$CONFIG_FILE"
    load_config
}

set_config_value() {
    set_config_value_raw "$1" "$2" || return 1
    if systemctl is-active --quiet adaptive-traffic.service 2>/dev/null; then
        systemctl restart adaptive-traffic.service
        echo "配置已保存，服务已重启应用。"
    else
        echo "配置已保存；服务当前未运行，启动或重启服务后生效。"
    fi
}

configure_one() {
    local key="$1" title="$2" current value rhs
    current="${!key:-}"
    read -r -p "$title [$current]: " value
    [ -n "$value" ] || { echo "未修改。"; return 0; }
    rhs="$value"
    case "$key" in
        IFACE)
            if [ "$value" = auto ]; then
                rhs='""'
            else
                [[ "$value" =~ ^[A-Za-z0-9_.:-]+$ ]] || { echo "网卡名称格式无效。"; return 1; }
                ip link show dev "$value" >/dev/null 2>&1 || { echo "网卡不存在：$value"; return 1; }
                rhs="\"$value\""
            fi
            ;;
        RATE_STAGES|PEAK_RATE_STAGES)
            [[ "$value" =~ ^[0-9]+([.][0-9]+)?:[0-9]+(,[0-9]+([.][0-9]+)?:[0-9]+)*$ ]] || { echo '格式示例：160:15,120:15,80:25,60:0'; return 1; }
            rhs="\"$value\""
            ;;
        PEAK_ENABLED|RETRANS_ENABLED|DOWNLOAD_BUSY_AVOID|DOWNLOAD_CONGESTION_BACKOFF|DOWNLOAD_CN_PREFLIGHT|DOWNLOAD_CN_STRICT|ALERT_ENABLED)
            [[ "$value" == true || "$value" == false ]] || { echo "请输入 true 或 false。"; return 1; }
            ;;
        PEAK_WINDOW)
            valid_peak_window "$value" || { echo "格式示例：19:30-23:30 或 20:00-01:00"; return 1; }
            rhs="\"$value\""
            ;;
        PEAK_DOWNLOAD_MODE)
            [[ "$value" == normal || "$value" == half || "$value" == pause ]] || { echo "请输入 normal、half 或 pause。"; return 1; }
            rhs="\"$value\""
            ;;
        CAKE_RTT_MS)
            is_uint "$value" && [ "$value" -ge 1 ] && [ "$value" -le 1000 ] || { echo "请输入 1 到 1000 的整数毫秒数。"; return 1; }
            ;;
        CAKE_OVERHEAD)
            [[ "$value" == ethernet || "$value" == none ]] || { echo "请输入 ethernet 或 none。"; return 1; }
            rhs="\"$value\""
            ;;
        RETRANS_EMERGENCY_MBPS)
            is_num "$value" || { echo "请输入非负数字（0 表示不额外压低）。"; return 1; }
            ;;
        DOWNLOAD_JITTER_MIN_PCT)
            is_uint "$value" && [ "$value" -ge 20 ] && [ "$value" -le 100 ] || { echo "请输入 20 到 100 的整数。"; return 1; }
            ;;
        DOWNLOAD_COOLDOWN_SECONDS)
            is_uint "$value" && [ "$value" -le 300 ] || { echo "请输入 0 到 300 的整数。"; return 1; }
            ;;
        DOWNLOAD_CONGESTION_RATIO_PCT)
            is_uint "$value" && [ "$value" -ge 10 ] && [ "$value" -le 90 ] || { echo "请输入 10 到 90 的整数。"; return 1; }
            ;;
        DOWNLOAD_CONGESTION_SLOW_BATCHES)
            is_uint "$value" && [ "$value" -ge 1 ] && [ "$value" -le 20 ] || { echo "请输入 1 到 20 的整数。"; return 1; }
            ;;
        DOWNLOAD_CONGESTION_COOLDOWN_SECONDS)
            is_uint "$value" && [ "$value" -le 7200 ] || { echo "请输入 0 到 7200 的整数。"; return 1; }
            ;;
        ALERT_LOW_MBPS)
            is_num "$value" && awk -v x="$value" 'BEGIN {exit !(x > 0 && x <= 20)}' || { echo "请输入 (0, 20] Mbps。"; return 1; }
            ;;
        ALERT_DURATION_SECONDS)
            is_uint "$value" && [ "$value" -ge 15 ] && [ "$value" -le 600 ] || { echo "请输入 15 到 600 秒。"; return 1; }
            ;;
        ALERT_COOLDOWN_SECONDS)
            is_uint "$value" && [ "$value" -ge 60 ] || { echo "冷却时间至少 60 秒。"; return 1; }
            ;;
        ACTIVE_RATE_MBPS|RECOVERY_RATE_MBPS|DOWNLOAD_RX_FRACTION|RECOVERY_DECAY_RATIO)
            [[ "$value" =~ ^[0-9]+([.][0-9]+)?$ ]] || { echo "请输入非负数字。"; return 1; }
            if [ "$key" = DOWNLOAD_RX_FRACTION ]; then
                awk -v x="$value" 'BEGIN {exit !(x <= 10)}' || { echo "比例最大为 10。"; return 1; }
            elif [ "$key" = RECOVERY_DECAY_RATIO ]; then
                awk -v x="$value" 'BEGIN {exit !(x > 0 && x <= 10)}' || { echo "回血倍率必须在 (0, 10] 之间。"; return 1; }
            fi
            ;;
        RECOVERY_MODE)
            [[ "$value" == gradual || "$value" == reset ]] || { echo "请输入 gradual 或 reset。"; return 1; }
            rhs="\"$value\""
            ;;
        RECOVERY_SECONDS|MAX_DOWNLOAD_BYTES_PER_HOUR|DOWNLOAD_TIMEOUT_SECONDS)
            is_uint "$value" || { echo "请输入非负整数。"; return 1; }
            [ "$key" != RECOVERY_SECONDS ] || [ "$value" -gt 0 ] || { echo "恢复秒数必须大于 0。"; return 1; }
            ;;
        DIRECTION)
            [[ "$value" == egress || "$value" == both ]] || { echo "请输入 egress 或 both。"; return 1; }
            rhs="\"$value\""
            ;;
        QDISC_TYPE)
            [[ "$value" == auto || "$value" == cake || "$value" == tbf ]] || { echo "请输入 auto、cake 或 tbf。"; return 1; }
            rhs="\"$value\""
            ;;
        TRAFFIC_STATS_MODE)
            [[ "$value" == interface || "$value" == port ]] || { echo "请输入 interface 或 port。"; return 1; }
            rhs="\"$value\""
            ;;
        ALERT_WECOM_MODE)
            [[ "$value" == webhook || "$value" == app ]] || { echo "请输入 webhook 或 app。"; return 1; }
            rhs="\"$value\""
            ;;
        DOWNLOAD_ENABLED)
            [[ "$value" == true || "$value" == false ]] || { echo "请输入 true 或 false。"; return 1; }
            ;;
        DOWNLOAD_RATE_LIMIT)
            [[ "$value" =~ ^[0-9]+([.][0-9]+)?$ ]] || { echo "请输入 Mbps 数字；输入 0 表示不限速。"; return 1; }
            if awk -v x="$value" 'BEGIN {exit !(x == 0)}'; then
                rhs='""'
            else
                rhs="\"$(awk -v mbps="$value" 'BEGIN {printf "%.0f", mbps*1000000/8}')\""
            fi
            ;;
        DOWNLOAD_URL)
            valid_url "$value" || { echo "请输入有效的 https:// URL（不含空白或引号）。"; return 1; }
            rhs="'$value'"
            rm -f "$SOURCE_HEALTH_FILE"
            ;;
        DOWNLOAD_BACKUP_URLS)
            if [ "$value" = none ] || [ "$value" = clear ]; then
                rhs="''"
            else
                valid_backup_urls "$value" || { echo "请输入逗号分隔的有效 https:// URL（输入 clear 清空）。"; return 1; }
                rhs="'$value'"
            fi
            rm -f "$SOURCE_HEALTH_FILE"
            ;;
        *) echo "不支持修改此配置项。"; return 1 ;;
    esac
    set_config_value "$key" "$rhs"
}

configure_wecom_webhook() {
    local value
    read -r -s -p "粘贴企业微信群机器人完整 Webhook（输入 clear 清空，留空取消）：" value
    echo
    [ -n "$value" ] || { echo "未修改。"; return 0; }
    if [ "$value" = clear ]; then
        set_config_value ALERT_WECOM_WEBHOOK '""'
        return
    fi
    [[ "$value" =~ ^https://qyapi\.weixin\.qq\.com/cgi-bin/webhook/send\?key=[A-Za-z0-9_-]+$ ]] || { echo "Webhook 地址格式无效。"; return 1; }
    set_config_value ALERT_WECOM_WEBHOOK "\"$value\""
}

alert_submenu() {
    local choice
    while true; do
        clear 2>/dev/null || true
        load_config
        echo "====== 疑似限速监控与提醒 ======"
        menu_option 1 "监控开关（当前：$ALERT_ENABLED）"
        menu_option 2 "低速阈值（当前：< $ALERT_LOW_MBPS Mbps）"
        menu_option 3 "持续时间（当前：$ALERT_DURATION_SECONDS 秒）"
        menu_option 4 "提醒冷却（当前：$ALERT_COOLDOWN_SECONDS 秒）"
        menu_option 5 "通知方式（当前：$ALERT_WECOM_MODE；app 自建应用 / webhook 群机器人）"
        menu_option 6 "配置群机器人 Webhook（当前：$([ -n "$ALERT_WECOM_WEBHOOK" ] && printf '已配置' || printf '未配置')）"
        menu_option 7 "发送企业微信测试消息"
        menu_option 0 "返回配置菜单"
        read -r -p "请选择 [0-7]: " choice
        case "$choice" in
            1) configure_one ALERT_ENABLED "启用疑似限速监控？true/false" || true; pause_menu ;;
            2) configure_one ALERT_LOW_MBPS "低速阈值 Mbps" || true; pause_menu ;;
            3) configure_one ALERT_DURATION_SECONDS "出站持续低速秒数" || true; pause_menu ;;
            4) configure_one ALERT_COOLDOWN_SECONDS "企业微信提醒最短间隔秒数" || true; pause_menu ;;
            5) configure_one ALERT_WECOM_MODE "通知方式（app 自建应用，webhook 群机器人）" || true; pause_menu ;;
            6) configure_wecom_webhook || true; pause_menu ;;
            7)
                if [ "$ALERT_WECOM_MODE" = app ] && [ ! -r "$ALERT_WECOM_APP_FILE" ]; then
                    echo "请先配置自建应用凭据文件：$ALERT_WECOM_APP_FILE"
                elif [ "$ALERT_WECOM_MODE" = webhook ] && [ -z "$ALERT_WECOM_WEBHOOK" ]; then
                    echo "请先配置企业微信机器人 Webhook。"
                elif send_wecom_text "【测试提醒】"$'\n'"企业微信通知通道正常"$'\n'"当前阈值：< ${ALERT_LOW_MBPS} Mbps（持续 ${ALERT_DURATION_SECONDS} 秒）"$'\n'"时间：$(format_full_time "$(date +%s)") 北京时间"; then
                    echo "测试消息已发送。"
                else
                    echo "测试消息发送失败，请检查机器人地址和服务器出网。"
                fi
                pause_menu ;;
            0) return 0 ;;
            *) echo "无效选项"; sleep 1 ;;
        esac
    done
}

port_list_menu() {
    local choice value index new_port old_port updated port_number
    local -a ports
    while true; do
        clear 2>/dev/null || true
        load_config
        echo "====== 代理端口管理 ======"
        echo "当前端口（TCP/UDP）："
        IFS=',' read -ra ports <<< "$PROXY_PORTS"
        for index in "${!ports[@]}"; do
            port_number=$((index + 1))
            printf '  %s. %s\n' "$port_number" "${ports[$index]}"
        done
        menu_option 1 "添加端口"
        menu_option 2 "修改端口"
        menu_option 3 "删除端口"
        menu_option 4 "直接设置端口列表"
        menu_option 0 "返回流量补充菜单"
        echo
        read -r -p "请选择 [0-4]: " choice
        case "$choice" in
            1)
                read -r -p "输入要添加的端口：" new_port
                [[ "$new_port" =~ ^[1-9][0-9]*$ ]] && [ "$new_port" -le 65535 ] || { echo "端口无效。"; pause_menu; continue; }
                [[ ",$PROXY_PORTS," != *",$new_port,"* ]] || { echo "端口已存在。"; pause_menu; continue; }
                set_config_value PROXY_PORTS "\"$PROXY_PORTS,$new_port\"" || true; pause_menu ;;
            2)
                read -r -p "输入要修改的序号（1 开始）：" index
                read -r -p "输入新的端口：" new_port
                [[ "$index" =~ ^[1-9][0-9]*$ ]] && [[ "$new_port" =~ ^[1-9][0-9]*$ ]] && [ "$new_port" -le 65535 ] || { echo "序号或端口无效。"; pause_menu; continue; }
                IFS=',' read -ra ports <<< "$PROXY_PORTS"
                [ "$index" -le "${#ports[@]}" ] || { echo "序号不存在。"; pause_menu; continue; }
                old_port="${ports[$((index - 1))]}"
                [[ "$new_port" = "$old_port" || ",$PROXY_PORTS," != *",$new_port,"* ]] || { echo "新端口已存在。"; pause_menu; continue; }
                ports[$((index - 1))]="$new_port"
                updated="$(IFS=,; printf '%s' "${ports[*]}")"
                set_config_value PROXY_PORTS "\"$updated\"" || true; pause_menu ;;
            3)
                IFS=',' read -ra ports <<< "$PROXY_PORTS"
                [ "${#ports[@]}" -gt 1 ] || { echo "至少保留一个端口。"; pause_menu; continue; }
                read -r -p "输入要删除的序号（1 开始）：" index
                [[ "$index" =~ ^[1-9][0-9]*$ ]] && [ "$index" -le "${#ports[@]}" ] || { echo "序号不存在。"; pause_menu; continue; }
                unset 'ports[index-1]'
                updated="$(IFS=,; printf '%s' "${ports[*]}")"
                set_config_value PROXY_PORTS "\"$updated\"" || true; pause_menu ;;
            4)
                read -r -p "输入逗号分隔端口列表（例如 49912,443）：" value
                valid_port_list "$value" || { echo "端口列表无效或存在重复端口。"; pause_menu; continue; }
                set_config_value PROXY_PORTS "\"$value\"" || true; pause_menu ;;
            0) return 0 ;;
            *) echo "无效选项"; sleep 1 ;;
        esac
    done
}

reset_traffic_stats() {
    need_root
    load_config
    local iface rx=0 tx=0 now hour month was_active confirm
    read -r -p "确认重置小时、本月和补充下载统计？配置与限速策略不会改变。输入 yes 继续：" confirm
    [ "$confirm" = yes ] || { echo "已取消。"; return 0; }
    iface="$(detect_iface)" || return 1
    [ -n "$iface" ] || { echo "无法检测默认路由网卡" >&2; return 1; }
    was_active=0
    if systemctl is-active --quiet adaptive-traffic.service 2>/dev/null; then
        was_active=1
        systemctl stop adaptive-traffic.service || { echo "停止服务失败，未重置统计。"; return 1; }
    fi
    if [ "$TRAFFIC_STATS_MODE" = port ]; then setup_port_counters "$iface"; fi
    read_stats_counters_vars "$iface" rx tx 2>/dev/null || { rx=0; tx=0; }
    now_epoch_var now
    beijing_hour_month_vars "$now" hour month

    state_init_defaults
    ST_STATS_SCHEMA=2
    ST_STATS_IDENTITY="$(stats_identity "$iface")"
    ST_LAST_STATS_RX="$rx"
    ST_LAST_STATS_TX="$tx"
    ST_MONTH="$month"
    ST_MONTH_START_EPOCH="$now"
    ST_HOUR="$hour"
    ST_HOUR_START_EPOCH="$now"
    ST_DOWNLOAD_NEXT_CHECK_EPOCH="$(next_hour_epoch "$now")"
    state_save_all
    rm -f "$DOWNLOAD_STATUS_FILE"

    log "流量统计已由管理菜单手动重置：北京时间 $hour，网卡=$iface，rx=$rx tx=$tx"
    echo "统计已重置：北京时间 $hour；小时、本月和补充下载累计从现在开始。"
    if [ "$was_active" -eq 1 ]; then
        systemctl start adaptive-traffic.service || { echo "统计已重置，但服务启动失败，请查看 systemctl status adaptive-traffic.service。"; return 1; }
        echo "服务已恢复运行。"
    fi
}

config_submenu() {
    local category choice
    while true; do
        clear 2>/dev/null || true
        load_config
        echo "========== 配置管理 =========="
        menu_option 1 "限速策略与网卡"
        menu_option 2 "不对等流量补充"
        menu_option 3 "编辑完整原始配置"
        menu_option 4 "重置小时、本月和补充统计"
        menu_option 5 "疑似限速监控与企业微信提醒"
        menu_option 0 "返回主菜单"
        echo
        read -r -p "请选择 [0-5]: " category
        case "$category" in
            1)
                while true; do
                    clear 2>/dev/null || true
                    load_config
                    echo "====== 限速策略与网卡 ======"
                    menu_option 1 "网卡（当前：${IFACE:-自动检测}）"
                    menu_option 2 "平峰分阶段速率（当前：$RATE_STAGES）"
                    menu_option 3 "高载降挡阈值（当前：≥ $ACTIVE_RATE_MBPS Mbps）"
                    menu_option 4 "低载恢复阈值（当前：< $RECOVERY_RATE_MBPS Mbps）"
                    menu_option 5 "恢复模式（当前：$RECOVERY_MODE；gradual 渐进 / reset 重置）"
                    menu_option 6 "渐进回血倍率（当前：${RECOVERY_DECAY_RATIO}x）"
                    menu_option 7 "底挡缓冲/恢复等待秒数（当前：$RECOVERY_SECONDS 秒）"
                    menu_option 8 "限速方向（当前：$DIRECTION）"
                    menu_option 9 "队列算法（当前：$QDISC_TYPE；auto/cake/tbf）"
                    menu_option 10 "CAKE RTT 参数（当前：${CAKE_RTT_MS}ms / ${CAKE_OVERHEAD}）"
                    menu_option 11 "晚高峰策略开关（当前：$PEAK_ENABLED）"
                    menu_option 12 "晚高峰时段（当前：$PEAK_WINDOW）"
                    menu_option 13 "晚高峰分阶段速率（当前：$PEAK_RATE_STAGES）"
                    menu_option 14 "TCP 重传率自保开关（当前：$RETRANS_ENABLED）"
                    menu_option 15 "重传应急兜底速率（当前：${RETRANS_EMERGENCY_MBPS} Mbps）"
                    menu_option 0 "返回配置菜单"
                    read -r -p "请选择 [0-15]: " choice
                    case "$choice" in
                        1) configure_one IFACE "网卡名（输入 auto 自动检测）" || true; pause_menu ;;
                        2) configure_one RATE_STAGES "平峰分阶段速率 Mbps:秒数" || true; pause_menu ;;
                        3) configure_one ACTIVE_RATE_MBPS "达到该吞吐率时开始推进降挡 (Mbps)" || true; pause_menu ;;
                        4) configure_one RECOVERY_RATE_MBPS "低于该吞吐率时开始恢复回血 (Mbps)" || true; pause_menu ;;
                        5) configure_one RECOVERY_MODE "恢复模式（gradual 渐进回血，reset 连续低速重置）" || true; pause_menu ;;
                        6) configure_one RECOVERY_DECAY_RATIO "每低速 1 秒回退多少活跃秒数（如 1）" || true; pause_menu ;;
                        7) configure_one RECOVERY_SECONDS "gradual 底挡缓冲秒数 / reset 连续低速秒数" || true; pause_menu ;;
                        8) configure_one DIRECTION "输入 egress 或 both" || true; pause_menu ;;
                        9) configure_one QDISC_TYPE "队列算法（auto/cake/tbf）" || true; pause_menu ;;
                        10) configure_one CAKE_RTT_MS "CAKE 目标 RTT 毫秒数（默认 50）" || true; pause_menu ;;
                        11) configure_one PEAK_ENABLED "启用北京时间晚高峰策略？输入 true 或 false" || true; pause_menu ;;
                        12) configure_one PEAK_WINDOW "晚高峰时段（如 19:30-23:30）" || true; pause_menu ;;
                        13) configure_one PEAK_RATE_STAGES "晚高峰分阶段速率 Mbps:秒数" || true; pause_menu ;;
                        14) configure_one RETRANS_ENABLED "启用 30s TCP 重传率自保？输入 true 或 false" || true; pause_menu ;;
                        15) configure_one RETRANS_EMERGENCY_MBPS "重传自保应急速率上限 Mbps（0 表示不额外压低）" || true; pause_menu ;;
                        0) break ;;
                        *) echo "无效选项"; sleep 1 ;;
                    esac
                done
                ;;
            2)
                while true; do
                    clear 2>/dev/null || true
                    load_config
                    local rate_mbps
                    rate_mbps="$(awk -v bytes="${DOWNLOAD_RATE_LIMIT:-0}" 'BEGIN {if (bytes > 0) printf "%.2f", bytes*8/1000000; else printf "0 (不限速)"}')"
                    echo "====== 不对等流量补充 ======"
                    menu_option 1 "自动补充开关（当前：$DOWNLOAD_ENABLED）"
                    menu_option 2 "统计模式（当前：$TRAFFIC_STATS_MODE）"
                    menu_option 3 "代理端口管理（当前：$(port_list_label)；TCP/UDP）"
                    menu_option 4 "入站/出站目标比例（当前：$DOWNLOAD_RX_FRACTION）"
                    menu_option 5 "每小时最大补充量（当前：$MAX_DOWNLOAD_BYTES_PER_HOUR bytes；0 为不限）"
                    menu_option 6 "下载速度上限（当前：$rate_mbps Mbps；0 为不限）"
                    menu_option 7 "腾讯镜像下载 URL"
                    menu_option 8 "单轮下载总超时（当前：$DOWNLOAD_TIMEOUT_SECONDS 秒；0 为不限）"
                    menu_option 9 "晚高峰补流策略（当前：$PEAK_DOWNLOAD_MODE；normal/half/pause）"
                    menu_option 10 "速率抖动下限比例（当前：${DOWNLOAD_JITTER_MIN_PCT}%；100 为不抖动）"
                    menu_option 11 "批间随机冷却上限（当前：${DOWNLOAD_COOLDOWN_SECONDS}s；0 为不冷却）"
                    menu_option 12 "业务高负载自动避让（当前：$DOWNLOAD_BUSY_AVOID）"
                    menu_option 13 "入站拥塞长退避开关（当前：$DOWNLOAD_CONGESTION_BACKOFF；连续${DOWNLOAD_CONGESTION_SLOW_BATCHES}批<${DOWNLOAD_CONGESTION_RATIO_PCT}%）"
                    menu_option 14 "拥塞长退避冷却上限（当前：${DOWNLOAD_CONGESTION_COOLDOWN_SECONDS}s；0 为不跨轮冷却）"
                    menu_option 15 "备用下载源列表（当前：$([ -n "$DOWNLOAD_BACKUP_URLS" ] && printf '已配置备用源' || printf '无')）"
                    menu_option 16 "大陆 IP 归属防污染预检（当前：$DOWNLOAD_CN_PREFLIGHT）"
                    menu_option 0 "返回配置菜单"
                    read -r -p "请选择 [0-16]: " choice
                    case "$choice" in
                        1) configure_one DOWNLOAD_ENABLED "启用自动下载补足？输入 true 或 false" || true; pause_menu ;;
                        2) configure_one TRAFFIC_STATS_MODE "统计模式（interface 整卡，port 代理端口）" || true; pause_menu ;;
                        3) port_list_menu ;;
                        4) configure_one DOWNLOAD_RX_FRACTION "目标入站/出站比例（2 表示入站为出站的 2 倍）" || true; pause_menu ;;
                        5) configure_one MAX_DOWNLOAD_BYTES_PER_HOUR "每小时最大下载字节数（0 为不限）" || true; pause_menu ;;
                        6) configure_one DOWNLOAD_RATE_LIMIT "下载限速 Mbps（30 表示 30 Mbps，0 为不限）" || true; pause_menu ;;
                        7) configure_one DOWNLOAD_URL "主下载 URL" || true; pause_menu ;;
                        8) configure_one DOWNLOAD_TIMEOUT_SECONDS "单轮下载总超时秒数（0 为不限）" || true; pause_menu ;;
                        9) configure_one PEAK_DOWNLOAD_MODE "晚高峰补流模式（normal/half/pause）" || true; pause_menu ;;
                        10) configure_one DOWNLOAD_JITTER_MIN_PCT "速率抖动下限百分比（20-100，推荐 70）" || true; pause_menu ;;
                        11) configure_one DOWNLOAD_COOLDOWN_SECONDS "批间随机冷却上限秒数（0-300，推荐 5）" || true; pause_menu ;;
                        12) configure_one DOWNLOAD_BUSY_AVOID "业务繁忙时自动降半/暂停补流？输入 true 或 false" || true; pause_menu ;;
                        13) configure_one DOWNLOAD_CONGESTION_BACKOFF "启用入站拥塞长退避？输入 true 或 false" || true; pause_menu ;;
                        14) configure_one DOWNLOAD_CONGESTION_COOLDOWN_SECONDS "拥塞长退避冷却上限秒数（0-7200，默认 1800）" || true; pause_menu ;;
                        15) configure_one DOWNLOAD_BACKUP_URLS "逗号分隔备用 URL（输入 clear 清空）" || true; pause_menu ;;
                        16) configure_one DOWNLOAD_CN_PREFLIGHT "启用大陆 IP 归属防污染预检？输入 true 或 false" || true; pause_menu ;;
                        0) break ;;
                        *) echo "无效选项"; sleep 1 ;;
                    esac
                done
                ;;
            3)
                edit_config || true
                load_config
                if validate_config; then
                    echo "配置校验通过。"
                    if systemctl is-active --quiet adaptive-traffic.service 2>/dev/null; then
                        echo "提示：返回主菜单选择“重启服务并应用配置”使其生效。"
                    fi
                else
                    echo "配置校验失败：服务不会应用当前无效配置，请修正后再重启。"
                fi
                pause_menu
                ;;
            4) reset_traffic_stats || true; pause_menu ;;
            5) alert_submenu ;;
            0) return 0 ;;
            *) echo "无效选项"; sleep 1 ;;
        esac
    done
}

service_action() {
    need_root
    local action="$1"
    if ! systemctl "$action" adaptive-traffic.service; then
        echo "服务操作失败：$action"
        journalctl -u adaptive-traffic.service -n 12 --no-pager 2>/dev/null || true
        return 1
    fi
    if [ "$action" = start ] || [ "$action" = restart ]; then
        local state i
        for i in 1 2 3 4 5 6 7 8 9 10; do
            state="$(systemctl is-active adaptive-traffic.service 2>/dev/null || true)"
            [ "$state" = active ] && { echo "服务已启动：$action"; return 0; }
            [[ "$state" == failed || "$state" == inactive || "$state" == deactivating ]] && break
            sleep 1
        done
        echo "服务未进入运行状态，当前状态：${state:-未知}"
        journalctl -u adaptive-traffic.service -n 12 --no-pager 2>/dev/null || true
        return 1
    fi
    echo "服务操作完成：$action"
}

show_menu() {
    need_root
    COLOR_OUTPUT=1
    load_config
    while true; do
        clear 2>/dev/null || true
        show_dashboard
        menu_option 1 "查看服务状态、配置和最近日志"
        menu_option 2 "启动服务"
        menu_option 3 "停止服务并清理限速"
        menu_option 4 "重启服务并应用配置"
        menu_option 5 "查看实时服务日志"
        menu_option 6 "查看 tc 限速统计"
        menu_option 7 "配置管理（二级菜单）"
        menu_option 8 "从 GitHub 获取最新脚本"
        menu_option 9 "卸载服务和 xs 快捷命令"
        menu_option 0 "退出"
        echo
        read -r -p "请选择 [0-9]: " choice
        case "$choice" in
            1) status; pause_menu ;;
            2) service_action start || true; pause_menu ;;
            3) service_action stop || true; pause_menu ;;
            4) service_action restart || true; pause_menu ;;
            5) journalctl -u adaptive-traffic.service -f || true ;;
            6) show_tc_status || true; pause_menu ;;
            7) config_submenu ;;
            8) update_script; exec "$INSTALL_PATH" menu ;;
            9) uninstall_service; echo "卸载完成。"; return 0 ;;
            0) return 0 ;;
            *) echo "无效选项"; sleep 1 ;;
        esac
    done
}

usage() {
    cat <<EOF
用法：sudo $0 <命令>

命令：
  install      创建默认配置并安装 systemd 服务
  menu         打开交互式管理菜单
  run          前台运行控制器（服务会调用此命令）
  status       查看服务、小时计数和最近日志
  update       从 GitHub 获取最新脚本
  uninstall    停止并移除服务，保留配置和日志

安装后编辑：$CONFIG_FILE
EOF
}

case "${1:-}" in
    install) install_service ;;
    ''|menu|xs) show_menu ;;
    run) need_root; run ;;
    status) status ;;
    update) update_script ;;
    uninstall) uninstall_service ;;
    *) usage; exit 2 ;;
esac

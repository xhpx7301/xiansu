# 自适应限速与不对等流量工具

这是一个面向 Linux 代理服务器的 Bash 脚本。它参考 `realm-xwPF` 的整机流量统计方式，读取 `/proc/net/dev` 的网卡计数器，并使用 `tc` 对网卡流量进行分阶段限速。

## 功能

- 默认平峰限速阶段：`160 Mbps` 持续 15 秒 → `120 Mbps` 持续 15 秒 → `80 Mbps` 持续 25 秒 → 最后保持 `60 Mbps`。
- 北京时间晚高峰策略（默认 `19:30–23:30`）：进入时段后保留活跃计时热切换至 `140 Mbps` 持续 15 秒 → `100 Mbps` 持续 15 秒 → `70 Mbps` 持续 25 秒 → 最后保持 `50 Mbps`，不断流不丢队列；支持跨零点与多时段配置。
- 默认限速方向为出站，限制整张网卡上的出站流量；`egress` 模式下仅按出站速率判定阶段，避免入站或补充下载干扰出站限速。
- 队列算法默认 `auto`：优先使用 `CAKE` 智能队列（默认配置 `rtt 50ms`、`ethernet` 帧开销补偿及 `triple-isolate / split-gso / nonat / nowash / no-ack-filter`，不支持高级参数时自动兼容回退），内核不支持 CAKE 时回退至 `TBF + FQ/FQ-CoDel`；主循环每 60 秒巡检队列，丢失时自动自愈恢复。
- TCP 重传率异常自保：每秒读取 `/proc/net/snmp`，在出站活跃时计算 30 秒滑动重传率；若连续 15 秒 ≥ `8%`，不等吞吐量计时满立即主动降挡并锁定应急上限（默认 `40 Mbps`），直到重传率回落 ≤ `3%` 后恢复。
- 双阈值迟滞与渐进回血：吞吐率 `≥ 20 Mbps` 累加活跃计时推进降挡；`< 10 Mbps` 按 `1:1` 逐秒渐进回血（最低挡带 `25 秒` 缓冲上限，避免超长下载后恢复过慢，也避免反复满血爆发触发云商限速）；介于 `10–20 Mbps` 时冻结当前挡位。同时保留 `RECOVERY_MODE="reset"` 传统连续低速重置模式。
- 按北京时间（UTC+8）小时和月度采用增量累计统计整机入站和出站字节数；服务重启和服务器重启都不会清零本月累计。
- 支持整卡统计和多个代理端口统计；端口模式可统计 TCP/UDP 49912 等固定监听端口。
- 状态面板分别显示网卡总入站和脚本补充下载量，便于判断实际补充情况。
- 按北京时间每月 1 日 00:00 重置月度统计，显示本月累计入站、出站、当前缺口和实际补充流量。
- 默认目标为：入站流量达到出站流量的 `2` 倍，即入站比出站多 100%。
- 发现入站缺口后，在后台异步子进程中从配置的腾讯 npm 镜像批量复用连接（HTTP Keep-Alive / HTTP/2）下载文件补足，不阻塞每秒限速采样，并按整轮总耗时执行超时控制。
- 补充下载支持多源轮询与大陆 IP 归属防污染预检（主源腾讯 npm 镜像 + 华为云、阿里云及微信官方大陆 CDN 跨厂商备用源并配合有界 `Range` 分段拉取；拉取前优先校验系统 DNS 与阿里 DoH 解析是否为中国大陆全局 IP，命中并绑定 `--resolve` 直连，非大陆/污染源自动冷却 30 分钟并无缝切换备用源）。
- 补充下载同时支持晚高峰自动控速（`PEAK_DOWNLOAD_MODE="half"` 默认折半）、速率随机抖动（`70%–100%`）、批间随机冷却、业务出站高负载避让，以及基于**实际下载速率衰减**的入站拥塞长退避（连续 3 批实测速率低于目标速率 40% 时提前中止本轮并进入 15–30 分钟冷却）。
- 补充下载默认上限为 `3750000` 字节/秒（约 `30 Mbps`，晚高峰折半约 `15 Mbps`）。
- 下载内容写入 `/dev/null`，不会在硬盘上累积下载文件；日志文件达到 5 MiB 自动轮转。
- 支持通过 IFB 对入站和出站同时限速。
- `xs` 首页提供终端状态面板，集中显示服务、网卡、队列算法、小时流量、当前限速阶段和入站补充缺口。
- 被动监控疑似链路低速：代理端口出站持续有发送队列积压且低于阈值，或补充下载经两个来源复核低速时，在首页和日志记录，并可通过企业微信群机器人或自建应用推送异常及条件解除通知。

## 环境要求

- Linux、root 权限和 Bash
- `iproute2`，提供 `ip` 和 `tc`
- `awk`、`curl`、`systemd`
- 使用端口统计模式时还需要 `nftables`，提供 `nft`

脚本不会在 Windows 上直接运行，应该上传到 Linux 服务器执行。

## 安装

### 一键安装

在 Linux 服务器上执行以下命令，会安装服务并创建 `xs` 管理快捷命令：

```bash
curl -fsSL https://raw.githubusercontent.com/xhpx7301/xiansu/main/adaptive-traffic.sh | sudo bash -s install
```

安装完成后直接运行管理菜单：

```bash
sudo xs
```

也可以使用 wget：

```bash
wget -qO- https://raw.githubusercontent.com/xhpx7301/xiansu/main/adaptive-traffic.sh | sudo bash -s install
```

### 本地脚本安装

```bash
chmod +x adaptive-traffic.sh
sudo ./adaptive-traffic.sh install
```

安装命令会创建并启动 `adaptive-traffic.service`，默认配置位于：

```text
/etc/adaptive-traffic/config.env
```

修改配置后重启服务：

```bash
sudo systemctl restart adaptive-traffic.service
```

## `xs` 管理菜单

执行 `sudo xs` 后可以管理：

首页状态面板明确显示“整卡统计”或“代理端口统计（估算）”；代理端口模式还会单独列出当前统计的 TCP/UDP 端口。面板同时显示服务运行状态、网卡、限速方向、已应用速率，以及“本小时累计（北京时间）”的入站/出站流量、实际入出比例、目标入站量和待补缺口。小时和月度统计会分别列出脚本补充下载量；整卡模式将总入站减去已记录补充量，展示其他入站估算值，端口模式则展示代理端口入站。月度统计同时显示统计起始时间、累计缺口和检查次数。同一个北京时间小时内重启服务会沿用已有小时基线，避免把重启后的流量误标成完整一小时。

“当前小时缺口”只计算当前北京时间小时；“本月累计缺口”从本月统计基线开始，包含本月此前所有小时的累计差额，因此可能大于当前小时缺口。首次升级到支持统计模式的版本时会重新建立月度和小时基线，之后服务重启会沿用同一统计模式的基线。若希望手动重新开始统计，可在“配置管理 → 重置小时、本月和补充统计”中操作。该选项会要求输入 `yes` 确认；服务运行时会先停止再恢复，并重置小时、本月和补充下载统计，不修改限速或下载配置。

1. 查看服务状态、当前配置、小时统计和最近日志
2. 启动服务
3. 停止服务并清理 `tc` 限速
4. 重启服务并应用配置
5. 查看实时 systemd 日志
6. 查看网卡和 `tc` 限速统计
7. 配置管理二级菜单：限速策略、恢复条件、整卡/端口统计模式、代理端口管理、流量补充、疑似限速监控与企业微信提醒、下载限速，以及重置小时、本月和补充统计
8. 从 GitHub 获取最新脚本并自动重启服务
9. 卸载服务、脚本和 `xs` 快捷命令

配置管理中的“编辑完整原始配置”仍可打开 `/etc/adaptive-traffic/config.env`，适合修改高级参数；常用配置建议通过二级菜单修改，保存后会自动校验并在服务运行时重启应用。

“查看 `tc` 限速统计”会将内核队列输出整理为中文，显示网卡、队列类型、当前限速、突发额度、队列延迟、累计发送量、数据包、丢包、超限次数和队列积压。

启动或重启服务后，菜单会等待服务进入 `active`；如果仍显示 `activating` 或启动失败，会自动输出最近 12 条 systemd 日志，便于定位 `tc`、网卡或权限问题。

更新功能只替换脚本，不会覆盖 `/etc/adaptive-traffic/config.env`、统计状态或日志。也可以直接执行：

```bash
sudo /usr/local/bin/adaptive-traffic.sh update
```

## 默认配置

```bash
IFACE=""
RATE_STAGES="160:15,120:15,80:25,60:0"
PEAK_ENABLED=true
PEAK_WINDOW="19:30-23:30"
PEAK_RATE_STAGES="140:15,100:15,70:25,50:0"
PEAK_DOWNLOAD_MODE="half"
ACTIVE_RATE_MBPS=20
RECOVERY_RATE_MBPS=10
RECOVERY_MODE="gradual"
RECOVERY_DECAY_RATIO=1
RECOVERY_SECONDS=25
DIRECTION="egress"
QDISC_TYPE="auto"
CAKE_RTT_MS=50
CAKE_OVERHEAD="ethernet"
RETRANS_ENABLED=true
RETRANS_WINDOW_SECONDS=30
RETRANS_MIN_RATE_MBPS=8
RETRANS_MIN_OUTSEGS=500
RETRANS_TRIGGER_PCT=8
RETRANS_TRIGGER_SECONDS=15
RETRANS_CLEAR_PCT=3
RETRANS_EMERGENCY_MBPS=40

DOWNLOAD_ENABLED=true
TRAFFIC_STATS_MODE="interface"
PROXY_PORTS="49912"
DOWNLOAD_RX_FRACTION=2
MAX_DOWNLOAD_BYTES_PER_HOUR=0
DOWNLOAD_URL='https://mirrors.tencent.com/npm/lodash/-/lodash-4.17.21.tgz'
DOWNLOAD_BACKUP_URLS='https://mirrors.huaweicloud.com/debian/ls-lR.gz,https://mirrors.aliyun.com/debian/ls-lR.gz,https://dldir1.qq.com/weixin/Universal/Linux/WeChatLinux_x86_64.deb,https://dldir1v6.qq.com/weixin/Universal/Linux/WeChatLinux_x86_64.deb'
DOWNLOAD_CN_PREFLIGHT=true
DOWNLOAD_CN_STRICT=false
DOWNLOAD_RATE_LIMIT="3750000"
DOWNLOAD_TIMEOUT_SECONDS=1800
DOWNLOAD_JITTER_MIN_PCT=70
DOWNLOAD_COOLDOWN_SECONDS=5
DOWNLOAD_BUSY_AVOID=true
DOWNLOAD_CONGESTION_BACKOFF=true
DOWNLOAD_CONGESTION_RATIO_PCT=40
DOWNLOAD_CONGESTION_SLOW_BATCHES=3
DOWNLOAD_CONGESTION_COOLDOWN_SECONDS=1800
ALERT_ENABLED=true
ALERT_LOW_MBPS=3
ALERT_DURATION_SECONDS=45
ALERT_COOLDOWN_SECONDS=3600
ALERT_WECOM_MODE="webhook"
ALERT_WECOM_WEBHOOK=""
```

## 疑似限速监控与企业微信提醒

在 `xs → 配置管理 → 疑似限速监控与企业微信提醒` 中选择通知方式并发送测试消息。`webhook` 模式使用企业微信群机器人地址；`app` 模式使用企业微信自建应用，需在服务器创建仅 root 可读的 `/etc/adaptive-traffic/wecom-app.json`：

```json
{
  "corp_id": "企业ID",
  "agent_id": 1000005,
  "secret": "应用Secret",
  "proxy_base": "https://你的API代理域名",
  "to_user": "接收成员UserID"
}
```

自建应用模式在 `/etc/adaptive-traffic/config.env` 设置 `ALERT_WECOM_MODE="app"`，需要 `python3`。脚本会缓存 access_token，并在 token 失效时刷新重试；若企业微信返回无效接收成员，会把测试判为失败。凭据文件权限应为 `600`，不要提交到 GitHub。未配置通知渠道时，本地监控仍会在首页和服务日志显示最近疑似告警。

默认低速阈值为 `3 Mbps`（可配置范围 `(0, 20] Mbps`），默认持续时间为 `45 秒`。出站告警需要满足以下条件：代理 TCP 连接存在有效发送队列积压（单条连接发送队列达到根据内核 `tcp_notsent_lowat` 自适应计算的门槛 `32~128 KiB`，或至少 2 条连接合计积压达到 `≥ 192 KiB`）、15 秒出站平均速率低于阈值，且当前脚本的 `tc` 上限至少为阈值的 5 倍；每 5 秒采样累加满 `45 秒` 触发告警（允许偶发 1 次瞬时采样抖动，连续 2 次未命中则清零重计）。代理端口统计模式使用端口出站计数判断低速，同时在通知中列出整卡速度；整卡模式仍用整卡速度。UDP 连接没有 TCP 发送队列，不能触发这项被动出站告警。出站告警条件连续解除 30 秒后发送解除通知。

入站告警只在每小时补充下载实际运行时判断（要求本批不限速或有效下载上限不低于告警阈值的 `1.5` 倍）：两个不同下载来源分别连续 3 个有效批次低于阈值才告警，低速检测要求每批至少 2 秒且至少收到 64 KiB，且进入低速复核后会自动缩小单批下载与 Range 上限（`512 KiB~2 MiB`）避免真限速时卡死超时；无法换源时只记日志，不发入站告警。后续连续两批恢复到阈值以上（≥ 2 秒且 ≥ 64 KiB，或高速下载 ≥ 50 ms 且 ≥ 256 KiB）时发送条件解除通知。通知列出两个来源的实测速率、本批实际下载上限、代理端口及整卡出站速度、发送队列、当前 `tc` 上限。企业微信异常提醒默认至少间隔 1 小时；条件解除通知不受该冷却限制。消息发送失败后会有限重试，只有成功才计入冷却；待发送消息在服务重启后仍可继续处理，超过 1 小时的旧消息会丢弃。通知队列位于 `/etc/adaptive-traffic/bandwidth-notices/`，需要 `flock`（util-linux）。

这是**疑似链路异常提醒**，无法单独确定阿里云是否对实例限速。空闲时低吞吐不会触发出站告警；没有补充任务时不会主动下载测速。单个客户端慢速、下载源拥堵、丢包或脚本自身限速也可能影响结果。收到提醒后，结合 `xs` 显示的当前 `tc` 上限、重传率、阿里云控制台带宽曲线与其他网络的实际传输测试判断。[阿里云轻量实例监控](https://help.aliyun.com/zh/simple-application-server/user-guide/view-instance-monitoring-information/)可查看带宽与流量；[阿里云资源限制说明](https://help.aliyun.com/zh/simple-application-server/product-overview/limits)指出套餐带宽为峰值上限，不是业务承诺值。

开启补充流量并应用目标比例：

```bash
sudo nano /etc/adaptive-traffic/config.env
```

确认至少包含：

```bash
DOWNLOAD_ENABLED=true
TRAFFIC_STATS_MODE="interface"
PROXY_PORTS="49912"
DOWNLOAD_RX_FRACTION=2
MAX_DOWNLOAD_BYTES_PER_HOUR=0
DOWNLOAD_URL='https://mirrors.tencent.com/npm/lodash/-/lodash-4.17.21.tgz'
DOWNLOAD_BACKUP_URLS='https://mirrors.huaweicloud.com/debian/ls-lR.gz,https://mirrors.aliyun.com/debian/ls-lR.gz,https://dldir1.qq.com/weixin/Universal/Linux/WeChatLinux_x86_64.deb,https://dldir1v6.qq.com/weixin/Universal/Linux/WeChatLinux_x86_64.deb'
DOWNLOAD_CN_PREFLIGHT=true
DOWNLOAD_CN_STRICT=false
DOWNLOAD_RATE_LIMIT="3750000"
```

`DOWNLOAD_RX_FRACTION=2` 的含义是：

```text
目标入站 = 出站 × 2
需要补充的入站 = 目标入站 - 已有入站
```

统计模式：

- `TRAFFIC_STATS_MODE="interface"`：统计整张网卡。补充下载仍会计入总 RX，但面板会单独显示脚本实际下载量和扣除补充后的其他入站估算值。
- `TRAFFIC_STATS_MODE="port"`：通过 nftables 统计指定代理监听端口的 TCP/UDP 客户端双向流量。代理到目标网站的连接不使用监听端口，所以脚本用客户端入站加出站，分别估算代理完整链路的入站和出站。端口列表使用 `PROXY_PORTS="49912,443"` 这样的逗号分隔格式。端口模式需要服务器安装 `nft`，并只适合代理确实固定使用这些端口的情况；它是估算值，不等于服务商账单统计。

在 `xs → 配置管理 → 不对等流量补充 → 代理端口管理` 可以添加、按序号修改、按序号删除或直接设置整个列表。至少保留一个端口，不允许重复端口；每个端口同时统计 TCP 和 UDP。保存后若服务正在运行，会自动重启应用。旧配置中的单端口 `PROXY_PORT` 会继续读取；首次通过菜单保存端口列表后，以新字段 `PROXY_PORTS` 为准。

端口模式下，腾讯镜像下载不会命中代理监听端口，因此不会被计入代理业务估算值；下载补充量仍会单独计入目标计算。代理程序如果使用透明代理、NAT、额外监听端口或本机回环连接，估算可能偏离实际值，应使用整卡模式核对服务商流量。

补充下载使用 HTTPS，默认镜像的远端端口是 443，本机源端口由系统临时分配。端口统计规则同时校验连接方向：只计入客户端发往代理端口的请求及代理返回给客户端的响应，避免下载连接的临时端口恰好与代理端口相同而被误计入。

例如某小时出站 30 GB、自然入站 30 GB，目标入站为 60 GB，脚本会额外下载约 30 GB。

补充下载的检查周期为每个北京时间整点（每 60 分钟一次）。每个北京时间小时切换时，服务会结算上一小时的缺口并立即切换新小时统计；只有目标入站量高于上一小时自然入站量时才在后台异步拉起补充下载，不阻塞每秒限速采样。由于异步下载发生在整点之后（属于补足上一小时的缺口），脚本不会把它误抵扣给新小时的目标计算，从而保证连续多小时高流量时依然准确维持 2 倍比例；月度累计则会完整计入所有补充下载量。下载内容直接写入 `/dev/null`，通过批量 URL 复用连接以减少 TLS 握手开销，达到缺口或整轮总超时上限后停止。默认目标是入站达到出站的 2 倍（即多 100%）。从旧版本（`1.333333` 或 `1.4`）升级时会自动一次性迁移为 `2`，并无缝保留当前小时和本月的已有统计。

状态面板会显示北京时间当前时间和补充记录，包括上次检查时间、检查结果、本次实际下载量、下次检查时间和累计下载量。也可以直接查看：

```bash
sudo grep -E '^(MONTH|DOWNLOAD_)' /etc/adaptive-traffic/state.env
sudo journalctl -u adaptive-traffic.service --since '2 hours ago' --no-pager | grep -E '小时目标缺口|下载失败|本轮下载结束'
```

其中 `已完成` 表示本轮达到缺口，`无缺口` 表示检查时无需下载，`部分完成` 表示下载受到文件大小、超时或其他条件限制，`失败` 表示请求失败。补充量按 curl 实际收到的文件字节数记录，避免将同时发生的代理 RX 算作补充；整卡模式的“其他入站”是估算值，端口模式的代理端口流量由 nftables 计数器提供。

## 限速和恢复逻辑

脚本每秒读取一次网卡收发计数器并按真实时间间隔折算吞吐率。采用**双阈值迟滞 + 渐进回血**状态机：

```text
平峰高流量活跃 0–15 秒    160 Mbps（晚高峰 140 Mbps）
平峰高流量活跃 15–30 秒   120 Mbps（晚高峰 100 Mbps）
平峰高流量活跃 30–55 秒    80 Mbps（晚高峰  70 Mbps）
平峰高流量活跃超过 55 秒   60 Mbps（晚高峰  50 Mbps；重传异常触发时应急封顶 40 Mbps）
```

- **高负载降挡**：仅当采样吞吐率 `≥ ACTIVE_RATE_MBPS`（默认 `20 Mbps`）时累加活跃计时并推进降挡；
- **迟滞舒适区**：吞吐率介于 `[RECOVERY_RATE_MBPS, ACTIVE_RATE_MBPS)`（默认 `10–20 Mbps`）时冻结当前挡位，正常看视频等中低负载不会被推向最低挡；
- **渐进回血（`RECOVERY_MODE="gradual"`，默认）**：吞吐率 `< RECOVERY_RATE_MBPS`（默认 `10 Mbps`）且未处于重传自保锁定状态时，每低速 1 秒使活跃计时按 `RECOVERY_DECAY_RATIO`（默认 `1`）回退 1 秒，依次平滑回升，不会因偶发 1 秒脉冲前功尽弃；最低挡活跃计时封顶在 `有限阶段总时长 + RECOVERY_SECONDS`（默认 `80s`），既保证长下载结束后约 25 秒就能脱离底挡，又防止频繁满血爆发踩中云商 QoS 限速线；
- **晚高峰动态收紧（`PEAK_ENABLED=true`）**：北京时间进入 `PEAK_WINDOW`（默认 `19:30-23:30`）时保留当前 `elapsed_cs`（按新阶段总时长上限裁剪）并热切换为 `PEAK_RATE_STAGES`，全程不断流；
- **TCP 重传率异常自保（`RETRANS_ENABLED=true`）**：当 15 秒出站均速 `≥ 8 Mbps` 且 30 秒 `OutSegs ≥ 500` 时，若 30 秒滑动重传率连续 15 秒 `≥ 8%`，立即向下一挡推进并锁定在 `min(当前挡位, RETRANS_EMERGENCY_MBPS)`（默认 `40 Mbps`），同时冻结回血，直到重传率回落至 `≤ 3%` 或业务空闲后自动解除；
- 如需传统“连续低速满 N 秒一次性重置到第一阶段”，可将 `RECOVERY_MODE` 设为 `reset`。

`DIRECTION="egress"` 仅对出站方向限速，并只按出站速率判定限速阶段。设置为 `DIRECTION="both"` 时，脚本会创建 `ifb-at`，使用固定优先级过滤器把入站流量导入后再同时对出站与入站限速（按单向峰值判定限速阶段）。队列算法默认 `QDISC_TYPE="auto"`，优先使用 `CAKE`，内核不支持时自动回退至 `TBF + FQ/FQ-CoDel`（动态换挡优先使用 `tc qdisc change` 避免清空队列）。`tc` 是网卡级规则，服务器已有其他 qdisc 或流量整形配置时应先检查，避免规则互相覆盖。

## 补充下载说明

腾讯镜像地址已经写入默认配置。脚本使用 `curl -o /dev/null`，下载数据不会保存到磁盘，只会产生网络流量。

`curl --limit-rate` 使用字节/秒，不是 bit/s：

```text
3750000 bytes/s × 8 = 30 Mbps
```

如果将 `MAX_DOWNLOAD_BYTES_PER_HOUR` 设置为具体数值，达到上限后可能无法完成入站为出站 `2` 倍的目标；设置为 `0` 表示不设置每小时补充上限。

## 查看和卸载

```bash
sudo ./adaptive-traffic.sh status
sudo systemctl status adaptive-traffic.service
sudo journalctl -u adaptive-traffic.service -f
sudo ./adaptive-traffic.sh uninstall
```

状态、日志和配置目录：

```text
/etc/adaptive-traffic/
```

小时和月度统计使用北京时间（UTC+8）边界。整卡模式统计整张网卡；端口模式统计代理端口。实际吞吐会受到线路容量、协议开销、TCP 重传和服务商计费规则影响。

#!/bin/bash
# =============================================================
# disconnect_reconnect_controller.sh — 离线补偿场景的断连/重连控制器 V3
#
# V3 三轮实测迭代的关键设计：
#   1. WS 连接识别：nginx 代理下 8065 连接混合 WS 上游与 HTTP 池（keepalive 2048）。
#      用 ss -tni 字节计数分类：bytes_received/bytes_acked > 4 → WS 连接
#      （实测 10 用户精确对应 10 条）。随机选会误选池连接导致断连无效。
#   2. SYN 阻断：断连期间 REJECT 全部到 MM 的新建连接 SYN——ltagent 被 REJECT 后
#      会用新源端口秒级重连绕过旧规则（实测 4s 恢复），SYN 阻断使其无法重建。
#   3. 巡逻补刀（兜底）：每 2s 扫描，保护名单（断连时刻存活连接=在线用户）之外的
#      新连接一律补刀。SYN 阻断生效时补刀为 0，仅作安全网。
#   4. 重连：iptables -F 清空整条链（含补刀规则），用户自动重连。
#
# 断连方法（自动检测，按优先级）:
#   method=conntrack  用 conntrack -D 删除连接跟踪条目（需 conntrack-tools）
#   method=sskill     用 ss -K 强制关闭内核 socket（需 iproute2 >= 4.x）
#   method=iptables   用 iptables REJECT 阻断流量（需 root + iptables）
#   method=auto       自动检测可用方法（默认）
#
# 用法:
#   scripts/disconnect_reconnect_controller.sh \
#       --run-dir <结果目录> \
#       --total-users <总用户数> \
#       --disconnect-ratio <断连比例> \
#       --disconnect-at <断连时间秒> \
#       --reconnect-at <重连时间秒> \
#       --duration <总持续时间秒> \
#       [--method auto|conntrack|sskill|iptables] \
#       [--mm-host <Mattermost主机，必填>] \
#       [--mm-port <Mattermost端口，默认8065>]
#
# 示例:
#   scripts/disconnect_reconnect_controller.sh \
#       --run-dir /opt/.../S04_OFFLINE_100U_20261201_160000 \
#       --total-users 100 \
#       --disconnect-ratio 0.3 \
#       --disconnect-at 90 \
#       --reconnect-at 150 \
#       --duration 300 \
#       --mm-host <MATTERMOST_HOST> \
#       --mm-port 8065
#
# 产出文件（写入 RUN_DIR）:
#   disconnected-users.txt     断连用户列表（每行一个标识，格式 local_addr）
#   reconnect-events.csv       重连事件记录
#   disconnect-controller.log  控制器运行日志
#
# 重要：Mattermost 部署在远程服务器（如 <MATTERMOST_HOST>:8065），
#       ltagent 在本机发起 WebSocket 连接到远程地址。
#       本控制器在本机操作，断开 ltagent → Mattermost 的出站连接。
# =============================================================

set -euo pipefail

# ---- 默认参数 ----
RUN_DIR=""
TOTAL_USERS=0
DISCONNECT_RATIO=0.3
DISCONNECT_AT=90
RECONNECT_AT=150
DURATION=300
METHOD="auto"
MM_HOST=""
MM_PORT=8065
LT_ROOT="${LT_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"

# 兼容旧参数 --ws-port
while [[ $# -gt 0 ]]; do
  case "$1" in
    --run-dir)          RUN_DIR="$2"; shift 2 ;;
    --total-users)      TOTAL_USERS="$2"; shift 2 ;;
    --disconnect-ratio) DISCONNECT_RATIO="$2"; shift 2 ;;
    --disconnect-at)    DISCONNECT_AT="$2"; shift 2 ;;
    --reconnect-at)     RECONNECT_AT="$2"; shift 2 ;;
    --duration)         DURATION="$2"; shift 2 ;;
    --method)           METHOD="$2"; shift 2 ;;
    --mm-host)          MM_HOST="$2"; shift 2 ;;
    --mm-port)          MM_PORT="$2"; shift 2 ;;
    --ws-port)          MM_PORT="$2"; shift 2 ;;  # 向后兼容
    --lt-root)          LT_ROOT="$2"; shift 2 ;;
    -h|--help)
      head -60 "$0"
      exit 0 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

# WS_PORT 保持兼容（内部使用 MM_PORT）
WS_PORT="$MM_PORT"

# ---- 参数校验 ----
if [[ -z "$RUN_DIR" ]]; then
  echo "Error: --run-dir is required"
  exit 1
fi
if [[ ! -d "$RUN_DIR" ]]; then
  echo "Error: RUN_DIR does not exist: $RUN_DIR"
  exit 1
fi
if [[ "$TOTAL_USERS" -le 0 ]]; then
  echo "Error: --total-users must be > 0"
  exit 1
fi
if [[ -z "$MM_HOST" ]]; then
  echo "Error: 需要通过 --mm-host 指定 Mattermost 主机地址"
  exit 1
fi

DISCONNECT_COUNT=$(awk -v r="$DISCONNECT_RATIO" -v t="$TOTAL_USERS" 'BEGIN { printf "%d", r * t }')
RECONNECT_DURATION=$((DURATION - RECONNECT_AT))

LOG_FILE="$RUN_DIR/disconnect-controller.log"
DISCONNECTED_USERS_FILE="$RUN_DIR/disconnected-users.txt"
RECONNECT_EVENTS_FILE="$RUN_DIR/reconnect-events.csv"

log() {
  local ts
  ts=$(date '+%Y-%m-%d %H:%M:%S')
  echo "[$ts] $*" | tee -a "$LOG_FILE"
}

# ---- 初始化输出文件 ----
echo "user_id" > "$DISCONNECTED_USERS_FILE" 2>/dev/null || true
echo "user_id,disconnect_at,reconnect_at,backfill_duration_ms,backfill_message_count" > "$RECONNECT_EVENTS_FILE"
: > "$LOG_FILE"

# ============================================================
# 断连方法检测
# ============================================================
detect_method() {
  if [[ "$METHOD" != "auto" ]]; then
    echo "$METHOD"
    return
  fi

  # 1. 尝试 conntrack
  if command -v conntrack >/dev/null 2>&1; then
    if conntrack -L >/dev/null 2>&1; then
      echo "conntrack"
      return
    fi
  fi

  # 2. 尝试 ss -K（需要 root + 内核支持 CONFIG_INET_DIAG_DESTROY）
  #    ss -K 需要内核 >= 4.x，通过 uname -r 检测
  if command -v ss >/dev/null 2>&1; then
    KERNEL_MAJOR=$(uname -r | cut -d. -f1)
    if [[ "$KERNEL_MAJOR" -ge 4 ]]; then
      # 内核 >= 4.x，ss -K 应该可用
      echo "sskill"
      return
    fi
  fi

  # 3. 尝试 iptables
  if command -v iptables >/dev/null 2>&1; then
    if iptables -L -n >/dev/null 2>&1; then
      echo "iptables"
      return
    fi
  fi

  echo "none"
}

# ============================================================
# 断连方法实现
#
# 所有方法的操作目标：ltagent(本机) → Mattermost(远程 MM_HOST:MM_PORT)
# - 断连：阻断或杀掉本机到 MM_HOST:MM_PORT 的出站 WebSocket 连接
# - 重连：恢复网络通路，ltagent 自动检测断开后重连
#
# 参数: $1 = local_addr  (本机 source 地址，格式 IP:PORT)
# ============================================================

# ---- 断连方法：conntrack ----
# 删除本机到远程的连接跟踪条目
disconnect_conntrack() {
  local local_addr="$1"
  local local_ip local_port
  local_ip=$(echo "$local_addr" | sed 's/:.*//')
  local_port=$(echo "$local_addr" | sed 's/.*://')

  # 删除本机→远程方向的条目
  conntrack -D -s "$local_ip" -p tcp --sport "$local_port" --dport "$MM_PORT" \
            -d "$MM_HOST" 2>/dev/null || true
  # 同时删除远程→本机方向的条目
  conntrack -D -d "$local_ip" -p tcp --dport "$local_port" --sport "$MM_PORT" \
            -s "$MM_HOST" 2>/dev/null || true
}

reconnect_conntrack() {
  # conntrack 断连后重连不需要清除规则（条目已被删除）
  # 新连接会自动创建新的 conntrack 条目
  :
}

# ---- 断连方法：ss -K（内核级强制关闭） ----
# 按本机 source 地址精确杀连接
disconnect_sskill() {
  local local_addr="$1"
  # ss -K 按本地源地址匹配，强制关闭
  ss -K src "$local_addr" 2>/dev/null || true
  # 同时尝试按目标匹配（覆盖部分情况）
  ss -K dst "$MM_HOST:$MM_PORT" 2>/dev/null || true
}

reconnect_sskill() {
  # ss -K 是一次性操作，不需要清除规则
  # ltagent 会自动检测断开并重连
  :
}

# ---- 断连方法：iptables REJECT ----
# 使用 OUTPUT 链按源端口精确阻断指定用户的出站连接
# 断连阶段添加规则（每个断连用户一条 --sport 规则），重连阶段逐条删除
IPTABLES_CHAIN="LT_OFFLINE_COMP"

disconnect_iptables_setup() {
  # 创建专用链（如不存在）
  iptables -N "$IPTABLES_CHAIN" 2>/dev/null || true
  # 确保链被 OUTPUT 引用（因为断连目标是出站连接）
  iptables -C OUTPUT -j "$IPTABLES_CHAIN" 2>/dev/null || iptables -I OUTPUT 1 -j "$IPTABLES_CHAIN"
}

# iptables 精确断连：按源端口阻断指定用户的出站连接
disconnect_iptables() {
  local local_addr="$1"
  local local_ip local_port
  local_ip=$(echo "$local_addr" | sed 's/:.*//')
  local_port=$(echo "$local_addr" | sed 's/.*://')

  # 按源端口精确匹配，只阻断该用户的出站连接
  # --sport 匹配本机源端口，确保只断开指定用户而非全部
  iptables -C "$IPTABLES_CHAIN" -s "$local_ip" -p tcp --sport "$local_port" \
    -d "$MM_HOST" --dport "$MM_PORT" \
    -j REJECT --reject-with tcp-reset 2>/dev/null || \
    iptables -A "$IPTABLES_CHAIN" -s "$local_ip" -p tcp --sport "$local_port" \
    -d "$MM_HOST" --dport "$MM_PORT" \
    -j REJECT --reject-with tcp-reset
}

reconnect_iptables() {
  local local_addr="$1"
  local local_ip local_port
  local_ip=$(echo "$local_addr" | sed 's/:.*//')
  local_port=$(echo "$local_addr" | sed 's/.*://')

  # 删除该用户的 REJECT 规则，允许重连
  iptables -D "$IPTABLES_CHAIN" -s "$local_ip" -p tcp --sport "$local_port" \
    -d "$MM_HOST" --dport "$MM_PORT" \
    -j REJECT --reject-with tcp-reset 2>/dev/null || true
}

disconnect_iptables_cleanup() {
  # 清空链并删除引用
  iptables -D OUTPUT -j "$IPTABLES_CHAIN" 2>/dev/null || true
  iptables -F "$IPTABLES_CHAIN" 2>/dev/null || true
  iptables -X "$IPTABLES_CHAIN" 2>/dev/null || true
}

# ---- 统一断连/重连入口 ----
do_disconnect() {
  local local_addr="$1"
  case "$ACTIVE_METHOD" in
    conntrack)  disconnect_conntrack "$local_addr" ;;
    sskill)     disconnect_sskill "$local_addr" ;;
    iptables)   disconnect_iptables "$local_addr" ;;
  esac
}

do_reconnect() {
  local local_addr="$1"
  case "$ACTIVE_METHOD" in
    conntrack)  reconnect_conntrack "$local_addr" ;;
    sskill)     reconnect_sskill "$local_addr" ;;
    iptables)   reconnect_iptables "$local_addr" ;;
  esac
}

# ============================================================
# 主流程
# ============================================================

log "=========================================="
log "  离线补偿断连/重连控制器"
log "=========================================="
log "RUN_DIR:           $RUN_DIR"
log "TOTAL_USERS:       $TOTAL_USERS"
log "DISCONNECT_RATIO:  $DISCONNECT_RATIO"
log "DISCONNECT_COUNT:  $DISCONNECT_COUNT"
log "DISCONNECT_AT:     ${DISCONNECT_AT}s"
log "RECONNECT_AT:      ${RECONNECT_AT}s"
log "DURATION:          ${DURATION}s"
log "MM_HOST:           $MM_HOST"
log "MM_PORT:           $MM_PORT"
log "REQUESTED_METHOD:  $METHOD"

# ---- 检测断连方法 ----
ACTIVE_METHOD=$(detect_method)
log "ACTIVE_METHOD:     $ACTIVE_METHOD"

if [[ "$ACTIVE_METHOD" == "none" ]]; then
  log "[FATAL] 无可用断连方法！"
  log "  请安装以下任一工具："
  log "    yum install -y conntrack-tools   (推荐，conntrack 方法)"
  log "    或确保 iproute2 >= 4.x           (ss -K 方法)"
  log "    或确保 iptables 可用             (iptables 方法)"
  exit 1
fi

log "  -> 将使用 $ACTIVE_METHOD 方法断连"
log "=========================================="

# iptables 方法需要预先创建链
if [[ "$ACTIVE_METHOD" == "iptables" ]]; then
  disconnect_iptables_setup
  log "[SETUP] iptables 专用链 $IPTABLES_CHAIN 已创建（OUTPUT 链）"
fi

# ---- Step 1: 等待断连时刻 ----
GUARD_KILLS=0
log "[Step 1] 等待 ${DISCONNECT_AT}s 到达断连时刻..."
START_EPOCH=$(date +%s)
sleep "$DISCONNECT_AT"
log "[Step 1] 断连时刻到达"

# ---- Step 2: 执行断连 ----
log "[Step 2] 开始断连 $DISCONNECT_COUNT 个用户（方法: $ACTIVE_METHOD）..."

# 查找 WebSocket 连接
# nginx 代理架构下，到 MM_HOST:MM_PORT 的连接混合了两类：
#   - WS 上游连接（每用户 1 条，接收主导：bytes_received >> bytes_acked）
#   - HTTP 池连接（keepalive 2048，发送主导：posts 请求）
# 随机选会误选池连接（193213 轮教训：杀错连接，接收无影响）。
# 用 ss -tni 字节计数分类：接收/发送 > 4 → WS 连接（实测 10 用户精确对应 10 条）。
WS_CONNECTIONS=""
WS_COUNT=0

# 模式 1：字节特征识别 WS 上游连接（首选，最精确）
WS_CONNECTIONS=$(ss -tni dst "${MM_HOST}:${MM_PORT}" 2>/dev/null | awk '
/ESTAB|estab/ { addr=$4; next }
/bytes_acked/ {
  match($0, /bytes_acked:[0-9]+/); sent=substr($0, RSTART+12, RLENGTH-12)+0
  match($0, /bytes_received:[0-9]+/); recv=substr($0, RSTART+15, RLENGTH-15)+0
  r=(sent>0)?recv/sent:999
  if (r>4) print addr
}' | head -"$TOTAL_USERS" 2>/dev/null || true)
WS_COUNT=$(echo "$WS_CONNECTIONS" | grep -c . 2>/dev/null || echo 0)
log "[Step 2] 字节特征分类: 识别出 $WS_COUNT 条 WS 上游连接（接收/发送>4）"

# 模式 2：字节特征失效时，退化到全端口匹配（可能误选池连接，仅兜底）
if [[ "$WS_COUNT" -eq 0 ]]; then
  log "[Step 2][WARN] 字节特征分类为 0，退化为全端口匹配（可能误选 HTTP 池连接）..."
  WS_CONNECTIONS=$(ss -tnp 2>/dev/null | grep "${MM_HOST}:${MM_PORT}" | awk '{print $4}' | head -"$TOTAL_USERS" 2>/dev/null || true)
  WS_COUNT=$(echo "$WS_CONNECTIONS" | grep -c . 2>/dev/null || echo 0)
fi

# 模式 3：仅按端口匹配（不限定 IP，兼容某些代理场景）
if [[ "$WS_COUNT" -eq 0 ]]; then
  log "[Step 2] 全端口匹配未找到，尝试仅按端口 ${MM_PORT} 匹配..."
  WS_CONNECTIONS=$(ss -tnp 2>/dev/null | grep ":${MM_PORT}" | awk '{print $4}' | head -"$TOTAL_USERS" 2>/dev/null || true)
  WS_COUNT=$(echo "$WS_CONNECTIONS" | grep -c . 2>/dev/null || echo 0)
fi

log "[Step 2] 当前找到 $WS_COUNT 个 WebSocket 连接"

if [[ "$WS_COUNT" -eq 0 ]]; then
  log "[WARN] 未找到任何 WebSocket 连接！"
  log "  可能原因："
  log "    1. ltagent 尚未建立 WebSocket 连接"
  log "    2. 连接使用了非标准端口或经过代理"
  log "  尝试列出所有 TCP 连接供诊断："
  ss -tnp 2>/dev/null | head -20 | while read -r line; do
    log "    $line"
  done
  log "[WARN] 跳过断连步骤（无连接可断开）"
  ACTUAL_DISCONNECTED=0
else
  if [[ "$WS_COUNT" -lt "$DISCONNECT_COUNT" ]]; then
    log "[WARN] WebSocket 连接数 ($WS_COUNT) 少于预期断连数 ($DISCONNECT_COUNT)，将断开全部找到的连接"
    DISCONNECT_COUNT=$WS_COUNT
  fi

  # 随机选择要断连的连接
  # WS_CONNECTIONS 的每行是 local_addr（本机 source 地址，格式 IP:PORT）
  DISCONNECT_EPOCH=$(date +%s)
  echo "$WS_CONNECTIONS" | shuf | head -"$DISCONNECT_COUNT" | while read -r local_addr; do
    if [[ -n "$local_addr" ]]; then
      # 执行断连
      do_disconnect "$local_addr"

      # 记录断连用户（用 local_addr 作为标识）
      echo "$local_addr" >> "$DISCONNECTED_USERS_FILE"
      log "[Step 2] 断开 ($ACTIVE_METHOD): $local_addr → ${MM_HOST}:${MM_PORT}"
    fi
  done

  # ---- 构建保护名单（补刀循环的关键） ----
  # 断连时刻存活的全部连接（不限 100 条，含 nginx 上游 HTTP 池连接）都是
  # 在线用户的合法连接，受保护；之后新出现的连接 = 断连用户的重连，必须补刀。
  PROTECTED_FILE="$RUN_DIR/.protected_conns"
  BLOCKED_FILE="$RUN_DIR/.blocked_conns"
  SELECTED_FILE="$RUN_DIR/.selected_conns"
  tail -n +2 "$DISCONNECTED_USERS_FILE" > "$SELECTED_FILE"
  ss -tn 2>/dev/null | grep "${MM_HOST}:${MM_PORT}" | awk '{print $4}' | sort -u \
    | grep -Fxv -f "$SELECTED_FILE" > "$PROTECTED_FILE" || true
  : > "$BLOCKED_FILE"
  PROTECTED_COUNT=$(wc -l < "$PROTECTED_FILE")
  log "[Step 2] 保护名单: $PROTECTED_COUNT 条在线连接（补刀循环将绕开它们）"

  # 对于 iptables 方法，需要等待一小段时间让规则生效并断开已有连接
  if [[ "$ACTIVE_METHOD" == "iptables" ]]; then
    # ---- SYN 阻断（防重连绕过的核心） ----
    # 实测：仅按旧端口 REJECT 时，ltagent 用新端口重连即可绕过（闪断 4s）；
    # 巡逻补刀（2s 间隔）仍是事后补救，断连窗口接收率仅降到 96%。
    # 关键洞察：保护名单中的在线连接都是【已建立】状态，不会再发 SYN；
    # 断连期间所有新 SYN 只可能来自 ① 断连用户重连（目标）② nginx 新建 HTTP 池连接（可接受的附带损伤）。
    # 因此直接 REJECT 全部新 SYN，断连用户在整个窗口内【无法建立任何新连接】，真正持续离线。
    iptables -A "$IPTABLES_CHAIN" -p tcp -d "$MM_HOST" --dport "$MM_PORT" --syn \
      -j REJECT --reject-with tcp-reset
    log "[Step 2] SYN 阻断已启用：断连期间禁止新建到 ${MM_HOST}:${MM_PORT} 的连接（防重连绕过）"
    log "[Step 2] iptables 规则已添加，等待 3s 让现有连接超时断开..."
    sleep 3
  fi

  ACTUAL_DISCONNECTED=$(($(wc -l < "$DISCONNECTED_USERS_FILE") - 1))
  log "[Step 2] 实际断连用户数: $ACTUAL_DISCONNECTED"
fi

# ---- Step 3: 断连保持阶段（巡逻补刀循环） ----
# ltagent 被 REJECT 后 ~5s 内用新源端口自动重连，绕过旧端口规则（实测 ws 4s 恢复 100）。
# 必须持续补刀：新出现且不在保护名单的连接一律再次断连。
DISCONNECT_EPOCH="${DISCONNECT_EPOCH:-$(date +%s)}"
RECONNECT_WAIT=$((RECONNECT_AT - DISCONNECT_AT))
GUARD_END=$((DISCONNECT_EPOCH + RECONNECT_WAIT))
log "[Step 3] 断连保持 ${RECONNECT_WAIT}s：每 2s 巡逻补刀，直到重连时刻..."
GUARD_KILLS=0
while :; do
  NOW=$(date +%s)
  REMAIN=$((GUARD_END - NOW))
  [[ "$REMAIN" -le 0 ]] && break
  sleep 2
  # 全量扫描当前到 MM 的连接
  CUR_CONNS=$(ss -tn 2>/dev/null | grep "${MM_HOST}:${MM_PORT}" | awk '{print $4}' | sort -u || true)
  [[ -z "$CUR_CONNS" ]] && continue
  while IFS= read -r addr; do
    [[ -z "$addr" ]] && continue
    # 在保护名单 → 在线用户，跳过
    grep -Fxq "$addr" "$PROTECTED_FILE" 2>/dev/null && continue
    # 已补刀过 → 跳过（避免日志刷屏；iptables -C 本身也幂等）
    grep -Fxq "$addr" "$BLOCKED_FILE" 2>/dev/null && continue
    # 新出现的连接 = 断连用户重连 → 补刀
    do_disconnect "$addr"
    echo "$addr" >> "$BLOCKED_FILE"
    GUARD_KILLS=$((GUARD_KILLS + 1))
    log "[Step 3] 补刀 ($ACTIVE_METHOD): $addr（断连用户重连尝试，累计 ${GUARD_KILLS} 次）"
  done <<< "$CUR_CONNS"
done
log "[Step 3] 重连时刻到达，补刀循环结束（共补刀 $GUARD_KILLS 次）"

# ---- Step 4: 执行重连 ----
RECONNECT_EPOCH=$(date +%s)
log "[Step 4] 开始重连（方法: $ACTIVE_METHOD）..."

if [[ "$ACTIVE_METHOD" == "iptables" ]]; then
  # iptables: 直接清空整条链（同时清除初始规则 + 补刀规则），比逐条删除更可靠
  iptables -F "$IPTABLES_CHAIN" 2>/dev/null || true
  log "[Step 4] iptables 链 $IPTABLES_CHAIN 已清空（含 $GUARD_KILLS 条补刀规则）"
else
  while IFS= read -r user_line; do
    [[ "$user_line" == "user_id" ]] && continue
    do_reconnect "$user_line"
    log "[Step 4] 重连: $user_line"
  done < "$DISCONNECTED_USERS_FILE"
fi

# 记录重连事件（对全部断连用户）
while IFS= read -r user_line; do
  [[ "$user_line" == "user_id" ]] && continue
  echo "${user_line},${DISCONNECT_EPOCH},${RECONNECT_EPOCH},0,0" >> "$RECONNECT_EVENTS_FILE"
done < "$DISCONNECTED_USERS_FILE"
log "[Step 4] iptables 规则已清除，等待 ltagent 自动重连..."
log "[Step 4] 重连完成"

# ---- Step 5: 等待补拉完成 ----
BACKFILL_WAIT=30
log "[Step 5] 等待 ${BACKFILL_WAIT}s 补拉完成..."
sleep "$BACKFILL_WAIT"
log "[Step 5] 补拉等待结束"

# ---- Step 6: 等待剩余时间 ----
ELAPSED=$((RECONNECT_AT + BACKFILL_WAIT))
REMAINING=$((DURATION - ELAPSED))
if [[ "$REMAINING" -gt 0 ]]; then
  log "[Step 6] 稳定阶段：等待 ${REMAINING}s..."
  sleep "$REMAINING"
fi

# ---- 清理 iptables 链（如使用） ----
if [[ "$ACTIVE_METHOD" == "iptables" ]]; then
  disconnect_iptables_cleanup
  log "[CLEANUP] iptables 专用链 $IPTABLES_CHAIN 已清理"
fi

# 清理巡逻补刀的临时文件
rm -f "$RUN_DIR/.protected_conns" "$RUN_DIR/.blocked_conns" "$RUN_DIR/.selected_conns" 2>/dev/null || true

log "=========================================="
log "  控制器执行完成"
log "=========================================="
log "断连方法:     $ACTIVE_METHOD"
log "Mattermost:   $MM_HOST:$MM_PORT"
log "断连用户列表: $DISCONNECTED_USERS_FILE"
log "重连事件:     $RECONNECT_EVENTS_FILE"
log "日志:         $LOG_FILE"
log "=========================================="

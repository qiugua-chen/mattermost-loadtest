#!/bin/bash
# =============================================================
# generate_run_summary.sh — 将新指标追加到 post-summary.txt
#
# 设计原则：
#   - 不创建独立文件，不改变原有汇总风格
#   - 从 window-report.txt / arrive-rate-summary.txt / receiver-latency-summary.txt
#     / message-order-check.txt 提取关键指标，以 key=value 格式追加到 post-summary.txt 末尾
#   - 幂等：重复执行不会产生重复内容
#   - 如果旧版 run-summary.txt 存在，自动清理
#
# 追加到 post-summary.txt 的内容格式（与原文件风格一致）:
#
#   ========== 消息投递窗口 ==========
#   窗口持续=60s
#   目标用户=50
#   ...
#   ========== 在线到达率 ==========
#   到达率_posted=234104
#   到达率_missed=0
#   ...
#   ========== 消息乱序检测 ==========
#   乱序_检测消息数=6852
#   乱序_乱序消息数=1904
#   ...
#
# 用法:
#   scripts/generate_run_summary.sh <run_dir>
# =============================================================

set -euo pipefail

RUN_DIR="${1:-}"
if [[ -z "$RUN_DIR" || ! -d "$RUN_DIR" ]]; then
  echo "Error: 结果目录不存在: ${RUN_DIR:-<empty>}"
  echo "Usage: $0 <run_dir>"
  exit 1
fi

# ---- 文件路径 ----
POST_SUMMARY="$RUN_DIR/post-summary.txt"
WINDOW_REPORT="$RUN_DIR/window-report.txt"
ARRIVE_RATE="$RUN_DIR/arrive-rate-summary.txt"
LATENCY_SUMMARY="$RUN_DIR/receiver-latency-summary.txt"
ORDER_CHECK="$RUN_DIR/message-order-check.txt"
OLD_RUN_SUMMARY="$RUN_DIR/run-summary.txt"   # 旧版产物，需清理

# ---- 追加段标记（用于幂等控制，不输出到文件中）----
# 用第一个段落标题作为截断标记，重复执行时从该行开始删除后重写
APPEND_MARKER="========== 消息投递窗口 =========="

# ---- 清理旧版 run-summary.txt（如果存在）----
if [[ -f "$OLD_RUN_SUMMARY" ]]; then
  rm -f "$OLD_RUN_SUMMARY"
fi

# ---- 辅助函数：从 key=value 文件提取值 ----
# 用法: extract_kv <file> <key_pattern>
extract_kv() {
  local file="$1"
  local pattern="$2"
  if [[ ! -f "$file" ]]; then
    echo ""
    return
  fi
  local line
  line=$(grep -m1 "$pattern" "$file" 2>/dev/null || true)
  if [[ -z "$line" ]]; then
    echo ""
    return
  fi
  echo "$line" | sed 's/.*=//' | sed 's/^[ \t]*//;s/[ \t]*$//'
}

# ---- 辅助函数：从 "标签: 值" 格式文件提取值 ----
# 用法: extract_colon <file> <pattern>
extract_colon() {
  local file="$1"
  local pattern="$2"
  if [[ ! -f "$file" ]]; then
    echo ""
    return
  fi
  local line
  line=$(grep -m1 "$pattern" "$file" 2>/dev/null || true)
  if [[ -z "$line" ]]; then
    echo ""
    return
  fi
  echo "$line" | sed 's/.*:[ \t]*//' | sed 's/^[ \t]*//;s/[ \t]*$//'
}

# ---- 辅助函数：从 window-report 同行多 key=value 精确提取 ----
# 用法: extract_window <pattern>  (pattern 中已含 \K)
extract_window() {
  local pattern="$1"
  if [[ ! -f "$WINDOW_REPORT" ]]; then
    echo ""
    return
  fi
  grep -oP "$pattern" "$WINDOW_REPORT" 2>/dev/null || echo ""
}

# ---- 提取窗口报告指标 ----
# window-report.txt 格式示例:
#   窗口=[1701395912,1701395972) 持续=60s 目标用户=50 事件排空=10s
#   WebSocket最低连接数=50
#   posted事件增量=6574
#   ws_posted_events:5674
#   ws_missed_events:0
#   结果=INVALID
#   原因=no successful posts in the window
win_duration=$(extract_window '持续=\K[^ ]+')
win_users=$(extract_window '目标用户=\K[^ ]+')
win_drain=$(extract_window '事件排空=\K[^ ]+')
win_ws_min=$(extract_window 'WebSocket最低连接数=\K[^ ]+')
win_posted_delta=$(extract_window 'posted事件增量=\K[^ ]+')
win_ws_posted=$(extract_window 'ws_posted_events:\K[0-9]+')
win_ws_missed=$(extract_window 'ws_missed_events:\K[0-9]+')
win_result=$(extract_window '^结果=\K.*')
win_reason=$(grep '^原因=' "$WINDOW_REPORT" 2>/dev/null | head -1 | sed 's/^原因=//' || true)
[[ -z "$win_reason" ]] && win_reason=""

# ---- 提取到达率指标 ----
# arrive-rate-summary.txt 格式示例:
#   期望接收事件数 (posted):          234104
#   未收到事件数 (missed):             0
#   在线到达率:                         100.0000%
#   消息丢失率:                         0.0000%
arrive_posted=$(extract_colon "$ARRIVE_RATE" "posted")
arrive_missed=$(extract_colon "$ARRIVE_RATE" "missed")
arrive_rate=$(extract_colon "$ARRIVE_RATE" "^在线到达率")
arrive_loss=$(extract_colon "$ARRIVE_RATE" "^消息丢失率")

# ---- 提取接收延迟分布指标 ----
# receiver-latency-summary.txt 格式示例:
#   样本数=45161
#   平均接收延迟=78.741 ms
#   最小接收延迟=4.453 ms
#   P50=32.362 ms
#   P90=174.688 ms
#   P95=243.122 ms
#   P99=463.017 ms
#   最大接收延迟=5251.454 ms
lat_n=$(extract_kv "$LATENCY_SUMMARY" "^样本数=")
lat_avg=$(extract_kv "$LATENCY_SUMMARY" "^平均接收延迟=")
lat_min=$(extract_kv "$LATENCY_SUMMARY" "^最小接收延迟=")
lat_p50=$(extract_kv "$LATENCY_SUMMARY" "^P50=")
lat_p90=$(extract_kv "$LATENCY_SUMMARY" "^P90=")
lat_p95=$(extract_kv "$LATENCY_SUMMARY" "^P95=")
lat_p99=$(extract_kv "$LATENCY_SUMMARY" "^P99=")
lat_max=$(extract_kv "$LATENCY_SUMMARY" "^最大接收延迟=")

# ---- 提取乱序检测指标 ----
# message-order-check.txt 格式示例:
#   检测消息数（含跨用户）:                             6852
#   乱序消息数:                                   1904
#   乱序率:                                     27.7875%
#   时间戳来源: epoch * 1000 - latency_ms（推算）
order_total=$(extract_colon "$ORDER_CHECK" "^检测消息数")
order_disordered=$(extract_colon "$ORDER_CHECK" "^乱序消息数")
order_rate=$(extract_colon "$ORDER_CHECK" "^乱序率")
order_ts_source=$(grep "时间戳来源:" "$ORDER_CHECK" 2>/dev/null | head -1 | sed 's/.*时间戳来源:[ \t]*//' || true)
[[ -z "$order_ts_source" ]] && order_ts_source=""

# 判断检测模式
if echo "$order_ts_source" | grep -q "推算" 2>/dev/null; then
  order_mode="fallback推算"
elif echo "$order_ts_source" | grep -q "nano" 2>/dev/null; then
  order_mode="精确模式"
else
  order_mode=""
fi

# ---- 生成追加内容 ----
# 幂等策略：
#   1. 如果 post-summary.txt 中已有 APPEND_MARKER，截断到标记前
#   2. 在文件末尾追加新的指标段
#   3. 如果 post-summary.txt 不存在，仅输出新增段（不创建空壳）

APPEND_CONTENT=""

# 消息投递窗口
if [[ -f "$WINDOW_REPORT" ]]; then
  APPEND_CONTENT+="========== 消息投递窗口 =========="$'\n'
  [[ -n "$win_duration"     ]] && APPEND_CONTENT+="窗口持续=${win_duration}"$'\n'
  [[ -n "$win_users"        ]] && APPEND_CONTENT+="窗口目标用户=${win_users}"$'\n'
  [[ -n "$win_drain"        ]] && APPEND_CONTENT+="窗口事件排空=${win_drain}"$'\n'
  [[ -n "$win_ws_min"       ]] && APPEND_CONTENT+="窗口WebSocket最低连接数=${win_ws_min}"$'\n'
  [[ -n "$win_posted_delta" ]] && APPEND_CONTENT+="窗口posted事件增量=${win_posted_delta}"$'\n'
  [[ -n "$win_ws_posted"    ]] && APPEND_CONTENT+="窗口ws_posted_events=${win_ws_posted}"$'\n'
  [[ -n "$win_ws_missed"    ]] && APPEND_CONTENT+="窗口ws_missed_events=${win_ws_missed}"$'\n'
  [[ -n "$win_result"       ]] && APPEND_CONTENT+="窗口结果=${win_result}"$'\n'
  [[ -n "$win_reason"       ]] && APPEND_CONTENT+="窗口原因=${win_reason}"$'\n'
fi

# 在线到达率
if [[ -f "$ARRIVE_RATE" ]]; then
  APPEND_CONTENT+="========== 在线到达率 =========="$'\n'
  [[ -n "$arrive_posted" ]] && APPEND_CONTENT+="到达率_posted=${arrive_posted}"$'\n'
  [[ -n "$arrive_missed" ]] && APPEND_CONTENT+="到达率_missed=${arrive_missed}"$'\n'
  [[ -n "$arrive_rate"   ]] && APPEND_CONTENT+="在线到达率=${arrive_rate}"$'\n'
  [[ -n "$arrive_loss"   ]] && APPEND_CONTENT+="消息丢失率=${arrive_loss}"$'\n'
fi

# 接收延迟分布
if [[ -f "$LATENCY_SUMMARY" ]]; then
  APPEND_CONTENT+="========== 接收延迟分布 =========="$'\n'
  [[ -n "$lat_n"   ]] && APPEND_CONTENT+="延迟_样本数=${lat_n}"$'\n'
  [[ -n "$lat_avg" ]] && APPEND_CONTENT+="延迟_平均=${lat_avg}"$'\n'
  [[ -n "$lat_min" ]] && APPEND_CONTENT+="延迟_最小=${lat_min}"$'\n'
  [[ -n "$lat_p50" ]] && APPEND_CONTENT+="延迟_P50=${lat_p50}"$'\n'
  [[ -n "$lat_p90" ]] && APPEND_CONTENT+="延迟_P90=${lat_p90}"$'\n'
  [[ -n "$lat_p95" ]] && APPEND_CONTENT+="延迟_P95=${lat_p95}"$'\n'
  [[ -n "$lat_p99" ]] && APPEND_CONTENT+="延迟_P99=${lat_p99}"$'\n'
  [[ -n "$lat_max" ]] && APPEND_CONTENT+="延迟_最大=${lat_max}"$'\n'
fi

# 消息乱序检测
if [[ -f "$ORDER_CHECK" ]]; then
  APPEND_CONTENT+="========== 消息乱序检测 =========="$'\n'
  [[ -n "$order_total"     ]] && APPEND_CONTENT+="乱序_检测消息数=${order_total}"$'\n'
  [[ -n "$order_disordered" ]] && APPEND_CONTENT+="乱序_乱序消息数=${order_disordered}"$'\n'
  [[ -n "$order_rate"      ]] && APPEND_CONTENT+="乱序率=${order_rate}"$'\n'
  [[ -n "$order_ts_source" ]] && APPEND_CONTENT+="乱序时间戳来源=${order_ts_source}"$'\n'
  [[ -n "$order_mode"      ]] && APPEND_CONTENT+="乱序检测模式=${order_mode}"$'\n'
fi

# ---- 执行追加 ----
if [[ -z "$APPEND_CONTENT" ]]; then
  echo "[SKIP] 无新指标可追加（window-report/arrive-rate/latency-summary/order-check 均不存在）"
  exit 0
fi

if [[ -f "$POST_SUMMARY" ]]; then
  # 幂等：如果已有追加标记，截断到标记前
  if grep -qF "$APPEND_MARKER" "$POST_SUMMARY" 2>/dev/null; then
    # 截断：保留标记之前的原始内容
    local_marker_escaped="${APPEND_MARKER//\//\\/}"
    sed -i "/${local_marker_escaped}/,\$d" "$POST_SUMMARY"
    # 删除文件末尾的空行（防止多次执行累积空行）
    sed -i -e :a -e '/^\n*$/{$d;N;ba}' "$POST_SUMMARY"
  fi

  # 追加新指标（不输出标记行）
  {
    echo ""
    printf '%s' "$APPEND_CONTENT"
  } >> "$POST_SUMMARY"

  echo "[OK] 新指标已追加到: $POST_SUMMARY"
else
  # post-summary.txt 不存在（如登录场景），仅创建含新指标段的文件
  {
    printf '%s' "$APPEND_CONTENT"
  } > "$POST_SUMMARY"

  echo "[OK] post-summary.txt 不存在，已创建仅含新指标的文件: $POST_SUMMARY"
fi

# ---- 输出追加的内容预览 ----
echo ""
echo "===== 追加内容预览 ====="
printf '%s' "$APPEND_CONTENT"
echo "========================"

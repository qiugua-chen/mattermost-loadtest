#!/bin/bash
# =============================================================
# summarize_arrive_rate.sh — 消息在线到达率汇总脚本
#
# 从 ltagent-status.csv 提取 WebSocket 事件计数，计算在线到达率。
# 到达率 = 1 - ws_missed_events / ws_posted_events
#
# ltagent-status.csv 为 per-epoch 快照（每秒一行），
# ws_posted_events / ws_missed_events 为该 epoch 内的增量计数，
# 因此对全文件求和得到整个 run 的总量。
#
# 实际表头格式:
#   epoch,target_users,actual_users,loadtest_errors,http_requests,
#   http_errors,http_timeouts,ws_connections,ws_posted_events,ws_missed_events
#
# 用法:
#   scripts/summarize_arrive_rate.sh "$RUN_DIR/ltagent-status.csv" \
#     | tee "$RUN_DIR/arrive-rate-summary.txt"
#
# 依赖: awk
# =============================================================

set -euo pipefail

STATUS_CSV="${1:-}"
if [[ -z "$STATUS_CSV" || ! -f "$STATUS_CSV" ]]; then
  echo "Error: ltagent-status.csv not found: ${STATUS_CSV:-<empty>}"
  echo "Usage: $0 <ltagent-status.csv>"
  exit 1
fi

# 空文件检查（0 字节）
if [[ ! -s "$STATUS_CSV" ]]; then
  echo "Error: ltagent-status.csv 为空文件（0 字节）: $STATUS_CSV"
  echo "Usage: $0 <ltagent-status.csv>"
  exit 1
fi

# 读取第一行作为表头
HEADER=$(head -1 "$STATUS_CSV")
if [[ -z "$HEADER" || "$HEADER" =~ ^[[:space:]]*$ ]]; then
  echo "Error: ltagent-status.csv 第一行为空，无法解析表头: $STATUS_CSV"
  echo "Usage: $0 <ltagent-status.csv>"
  exit 1
fi

# 解析列名，定位 posted/missed 列号
posted_col=0
missed_col=0
col_idx=0
IFS=',' read -ra COLS <<< "$HEADER"
for col in "${COLS[@]}"; do
  col_idx=$((col_idx + 1))
  if [[ "$col" == *ws_posted_events* ]]; then posted_col=$col_idx; fi
  if [[ "$col" == *ws_missed_events* ]]; then missed_col=$col_idx; fi
done

if [[ "$posted_col" -eq 0 ]]; then
  echo "Error: ws_posted_events column not found in header: $HEADER"
  exit 1
fi
if [[ "$missed_col" -eq 0 ]]; then
  echo "Error: ws_missed_events column not found in header: $HEADER"
  exit 1
fi

echo "=========================================="
echo "  消息在线到达率汇总"
echo "=========================================="
echo "数据源: $STATUS_CSV"
echo "------------------------------------------"
echo ""

# ---- 对全文件求和 ws_posted_events 和 ws_missed_events ----
# per-epoch 增量值，求和得到整个 run 的总量
# 跳过第1行（表头），从第2行开始求和
result=$(awk -F',' -v pc="$posted_col" -v mc="$missed_col" '
  NR > 1 && NF >= pc && NF >= mc {
    posted += $pc
    missed += $mc
  }
  END {
    printf "%d %d", posted+0, missed+0
  }
' "$STATUS_CSV")

posted=$(echo "$result" | awk '{print $1}')
missed=$(echo "$result" | awk '{print $2}')

# ---- 计算到达率 ----
if [[ "$posted" -gt 0 ]]; then
  arrive_pct=$(awk -v p="$posted" -v m="$missed" 'BEGIN {
    rate = (1.0 - m / p) * 100
    printf "%.4f", rate
  }')
  loss_pct=$(awk -v p="$posted" -v m="$missed" 'BEGIN {
    printf "%.4f", m / p * 100
  }')
else
  arrive_pct="N/A"
  loss_pct="N/A"
fi

# ---- 输出 ----
printf "%-40s %s\n" "期望接收事件数 (posted):" "$posted"
printf "%-40s %s\n" "未收到事件数 (missed):" "$missed"
echo ""
printf "%-40s %s\n" "在线到达率:" "${arrive_pct}%"
printf "%-40s %s\n" "消息丢失率:" "${loss_pct}%"
echo ""
echo "------------------------------------------"
echo "说明:"
echo "  - 在线到达率 = 1 - ws_missed_events / ws_posted_events"
echo "  - ws_posted_events / ws_missed_events 为 per-epoch 增量，对全 run 求和"
echo "  - ws_posted_events: ltagent 每秒收到的 WebSocket posted 事件数"
echo "  - ws_missed_events: ltagent 每秒未收到的 posted 事件数（含超时、断连）"
echo "  - 本指标仅覆盖在线用户的实时到达率，不包含:"
echo "    * 消息乱序检测（需对比 send_unix_nano 时间戳序列）"
echo "    * 离线消息补偿（需另设断连-重连-补拉场景）"
echo "=========================================="

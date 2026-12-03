#!/bin/bash
# =============================================================
# check_message_order.sh — 消息乱序检测脚本
#
# 从 receiver-latency.csv 中提取发送时间戳序列，按 receiver 分组，
# 检查是否存在乱序（后一条消息的发送时间戳早于前一条）。
#
# 支持两种 CSV 格式:
#
# 1) 含 send_unix_nano 埋点（推荐）:
#    ...,send_unix_nano,...,receiver,...
#    直接使用 send_unix_nano 作为发送时间戳
#
# 2) 标准格式（fallback，无埋点时自动降级）:
#    epoch,controller_id,channel_id,post_id,latency_ms
#    用 send_time = epoch * 1000 - latency_ms 推算发送时间戳（毫秒），
#    按 controller_id 分组检测单调递增
#
# 用法:
#   scripts/check_message_order.sh "$RUN_DIR/receiver-latency.csv" \
#     | tee "$RUN_DIR/message-order-check.txt"
#
# 依赖: awk
# =============================================================

set -euo pipefail

LATENCY_CSV="${1:-}"
if [[ -z "$LATENCY_CSV" || ! -f "$LATENCY_CSV" ]]; then
  echo "Error: receiver-latency.csv not found: ${LATENCY_CSV:-<empty>}"
  echo "Usage: $0 <receiver-latency.csv>"
  exit 1
fi

echo "=========================================="
echo "  消息乱序检测"
echo "=========================================="
echo "数据源: $LATENCY_CSV"
echo "------------------------------------------"
echo ""

# ---- 检测乱序 ----
# 策略:
#   1. 优先使用 send_unix_nano 列（纳秒级埋点）
#   2. 若不存在，降级为 send_time = epoch * 1000 - latency_ms（毫秒级推算）
#   分组键: receiver 列 > controller_id 列 > 整体
#   判定: 同一分组内，后一条 send_time < 前一条 → 乱序 +1
awk -F',' '
  NR==1 {
    for (i=1; i<=NF; i++) {
      col = $i
      # 发送时间戳列
      if (col ~ /send_unix_nano/)      nano_col = i
      if (col ~ /^epoch$/)             epoch_col = i
      if (col ~ /latency_ms/)          latency_col = i
      # 分组列
      if (col ~ /receiver/)            recv_col = i
      if (col ~ /controller_id/)       ctrl_col = i
      # 频道列（用于细化分组）
      if (col ~ /channel_id/)          chan_col = i
    }

    # 确定发送时间戳来源
    if (nano_col) {
      mode = "nano"
      print "  时间戳来源: send_unix_nano（埋点）"
    } else if (epoch_col && latency_col) {
      mode = "derived"
      print "  时间戳来源: epoch * 1000 - latency_ms（推算）"
      print "  注意: 未检测到 send_unix_nano 列，使用推算时间戳，精度为毫秒级"
    } else {
      print "Error: 无法确定发送时间戳（缺少 send_unix_nano 或 epoch+latency_ms）"
      exit 1
    }

    # 确定分组键
    if (recv_col) {
      key_cols = "recv"
      print "  分组方式: 按 receiver 列"
    } else if (ctrl_col) {
      key_cols = "ctrl"
      print "  分组方式: 按 controller_id 列"
    } else {
      key_cols = "all"
      print "  分组方式: 整体（未找到 receiver/controller_id 列）"
    }

    if (chan_col) {
      use_chan = 1
      print "  频道细分: 是（channel_id）"
    }
    print ""
    next
  }

  {
    # 计算发送时间戳
    if (mode == "nano") {
      ts = $nano_col + 0
      if (ts == 0) next
    } else {
      e = $epoch_col + 0
      l = $latency_col + 0
      if (e == 0) next
      ts = e * 1000 - l
    }

    # 确定分组键
    if (key_cols == "recv") {
      key = $recv_col
    } else if (key_cols == "ctrl") {
      key = $ctrl_col
    } else {
      key = "all"
    }
    if (use_chan && chan_col) {
      key = key "|" $chan_col
    }
    if (key == "") key = "unknown"

    if (key in last_ts) {
      total++
      if (ts < last_ts[key]) {
        out_of_order[key]++
        disordered++
      }
    }
    last_ts[key] = ts
    receivers[key] = 1
  }

  END {
    total_checked = total + 0
    total_disordered = disordered + 0

    printf "%-40s %d\n", "检测消息数（含跨用户）:", total_checked
    printf "%-40s %d\n", "乱序消息数:", total_disordered

    if (total_checked > 0) {
      rate = total_disordered / total_checked * 100
      printf "%-40s %.4f%%\n", "乱序率:", rate
    } else {
      printf "%-40s %s\n", "乱序率:", "N/A"
    }

    printf "\n%-40s %d\n", "检测的用户/频道组数:", length(receivers)

    if (total_disordered > 0) {
      print ""
      print "乱序分布（按用户|频道）:"
      for (k in out_of_order) {
        printf "  %s: %d 次乱序\n", k, out_of_order[k]
      }
    }

    print ""
    if (total_disordered == 0) {
      if (total_checked > 0) {
        print "结论: 未检测到消息乱序。"
      } else {
        print "结论: 有效数据不足，无法判定。"
      }
    } else {
      if (mode == "derived") {
        printf "结论: 推算模式下检测到 %d 次乱序（乱序率 %.2f%%）。\n", total_disordered, rate
        print "  ⚠ 注意: fallback 推算用 epoch（秒级接收时间）反推发送时间，"
        print "  同一秒内多条消息的先后顺序由 latency_ms 波动决定，会产生虚高乱序。"
        print "  此结果仅作粗略参考，精确乱序检测需部署 send_unix_nano 埋点后重新运行。"
      } else {
        print "结论: 检测到消息乱序，需排查 WebSocket 事件并发处理逻辑。"
      }
    }
  }
' "$LATENCY_CSV"

echo ""
echo "------------------------------------------"
echo "说明:"
echo "  - 乱序检测按 receiver（或 controller_id）分组，检查发送时间戳是否单调递增"
echo "  - 优先使用 send_unix_nano 埋点；无埋点时用 epoch*1000-latency_ms 推算"
echo "  - 乱序率 = 乱序消息数 / 检测消息总数"
echo "  - fallback 推算模式因 epoch 为秒级精度，同一秒内多条消息的序关系"
echo "    由 latency_ms 波动决定，乱序率会虚高，仅作粗略参考"
echo "  - 本检测仅覆盖在线接收的消息，不包含:"
echo "    * 离线消息补偿的乱序（需断连-重连-补拉场景）"
echo "    * 跨 receiver 的乱序（不同用户间无序关系）"
echo "=========================================="

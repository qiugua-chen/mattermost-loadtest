#!/usr/bin/env bash
# =============================================================
# summarize_receiver_latency.sh — 接收延迟分布汇总脚本
#
# 从 receiver-latency.csv 统计接收延迟分位值（P50/P90/P95/P99），
# 产出整个 run 的延迟分布汇总。
#
# 表头格式:
#   epoch,controller_id,channel_id,post_id,latency_ms[,send_unix_nano,...]
#
# 用法:
#   scripts/summarize_receiver_latency.sh "$RUN_DIR/receiver-latency.csv" \
#     | tee "$RUN_DIR/receiver-latency-summary.txt"
#
# 依赖: gawk（asort 函数）
# =============================================================

set -euo pipefail

file="${1:?用法: summarize_receiver_latency.sh receiver-latency.csv}"

if [ ! -s "$file" ]; then
  echo "receiver latency file is empty: $file"
  exit 1
fi

awk -F',' '
NR == 1 {
  # 按列名定位 latency_ms 列（兼容未来新增 send_unix_nano 等列）；缺省回退第 5 列
  lat_col = 5
  for (i = 1; i <= NF; i++) {
    if ($i ~ /latency_ms/) lat_col = i
  }
  next
}
$lat_col != "" {
  n++
  a[n] = $lat_col
  sum += $lat_col
  if (min == "" || $lat_col < min) min = $lat_col
  if ($lat_col > max) max = $lat_col
}
END {
  if (n == 0) {
    print "无接收延迟样本"
    exit
  }

  asort(a)

  p50_idx = int(n*0.50); if (p50_idx < 1) p50_idx = 1
  p90_idx = int(n*0.90); if (p90_idx < 1) p90_idx = 1
  p95_idx = int(n*0.95); if (p95_idx < 1) p95_idx = 1
  p99_idx = int(n*0.99); if (p99_idx < 1) p99_idx = 1

  print "========== 接收延迟分布汇总 =========="
  print "文件=" FILENAME
  print "样本数=" n
  printf "平均接收延迟=%.3f ms\n", sum/n
  printf "最小接收延迟=%.3f ms\n", min
  printf "P50=%.3f ms\n", a[p50_idx]
  printf "P90=%.3f ms\n", a[p90_idx]
  printf "P95=%.3f ms\n", a[p95_idx]
  printf "P99=%.3f ms\n", a[p99_idx]
  printf "最大接收延迟=%.3f ms\n", max
}
' "$file"

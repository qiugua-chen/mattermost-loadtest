#!/bin/bash
# =============================================================
# verify_offline_compensation.sh — 离线消息补偿验证 V3
#
# 用法: verify_offline_compensation.sh <run_dir>
#
# V3 核心修正（基于 S02_DIRECT_100U_20261201_180004 实测数据）：
#   1. 补拉检测改为「窗口 post_id 在重连后重新出现」判据，
#      不再用 epoch*1000-latency_ms 推算发送时间（秒级 epoch 边界误判严重）
#   2. 重复率引入基线对比：正常消息在 receiver-latency.csv 中
#      结构性存在 N 行/post_id（双方各记一行），补拉集行数超出基线才算重复
#   3. 乱序率仅在确认补拉集合上统计；样本不足时输出 N/A
#   4. 补拉完整性分母为窗口内全部消息，注明为上限估计
#
# 判定标准:
#   1. 补拉完整性 >= 99.9%
#   2. 补拉延迟 P99 <= 60000ms（样本不足时 N/A）
#   3. 补拉乱序率 <= 0.1%（样本不足时 N/A）
#   4. 补拉重复率 <= 5%（超出结构基线部分）
# =============================================================

set -euo pipefail

RUN_DIR="${1:-}"
if [[ -z "$RUN_DIR" || ! -d "$RUN_DIR" ]]; then
  echo "Error: 结果目录不存在: ${RUN_DIR:-<empty>}" >&2
  echo "Usage: $0 <run_dir>" >&2
  exit 1
fi

LATENCY_CSV="$RUN_DIR/receiver-latency.csv"
DISCONNECTED_USERS="$RUN_DIR/disconnected-users.txt"
RECONNECT_EVENTS="$RUN_DIR/reconnect-events.csv"

echo "=========================================="
echo "  离线消息补偿验证 V3"
echo "=========================================="
echo "结果目录: $RUN_DIR"
echo "------------------------------------------"

# ---- 文件检查 ----
echo ""
echo "=== 文件检查 ==="
FILES_OK=true
for f in receiver-latency.csv disconnected-users.txt reconnect-events.csv; do
  if [[ -f "$RUN_DIR/$f" ]]; then
    echo "  ✓ $f: $(wc -c < "$RUN_DIR/$f") bytes"
  else
    echo "  ✗ $f 缺失"
    FILES_OK=false
  fi
done
if [[ "$FILES_OK" != "true" ]]; then
  echo "Error: 关键文件缺失，无法验证" >&2
  exit 1
fi

# ---- 时间窗口 ----
echo ""
echo "=== 时间窗口 ==="
DISCONNECT_AT=$(awk -F, 'NR==2 {print $2; exit}' "$RECONNECT_EVENTS")
RECONNECT_AT=$(awk -F, 'NR==2 {print $3; exit}' "$RECONNECT_EVENTS")
DISCONNECT_COUNT=$(($(wc -l < "$DISCONNECTED_USERS") - 1))

if [[ -z "$DISCONNECT_AT" || -z "$RECONNECT_AT" ]]; then
  echo "Error: 无法从 reconnect-events.csv 提取断连/重连时刻" >&2
  exit 1
fi

echo "  断连时刻 (disconnect_at): $DISCONNECT_AT"
echo "  重连时刻 (reconnect_at):  $RECONNECT_AT"
echo "  断连持续: $((RECONNECT_AT - DISCONNECT_AT))s"
echo "  断连用户数: $DISCONNECT_COUNT"

# ---- 核心分析（单次扫描） ----
echo ""
echo "=== 核心分析：窗口消息重连后重现检测 ==="

ANALYSIS=$(awk -F, -v disc="$DISCONNECT_AT" -v recon="$RECONNECT_AT" '
NR==1 { next }
{
  epoch=$1+0; lat=$5+0; pid=$4; cid=$3
  if (epoch>=disc && epoch<=recon) { win[pid]=1; winepoch[pid]=epoch }
  if (epoch>recon) {
    post_rows++
    if (lat>gmax) gmax=lat
    if (pid in win) {
      # 窗口消息在重连后重现 = 补拉候选
      reap_rows++
      reap_n[pid]++
      reap_lat[reap_rows]=lat
      reap_cid[reap_rows]=cid
      reap_pid[reap_rows]=pid
    } else {
      # 重连后的正常新消息（结构基线）
      norm_n[pid]++
    }
  }
}
END{
  wn=0; for(p in win) wn++
  rn=0; for(p in reap_n) rn++
  printf "WIN_UNIQUE=%d\n", wn
  printf "REAP_UNIQUE=%d\n", rn
  printf "REAP_ROWS=%d\n", reap_rows
  printf "POST_ROWS=%d\n", post_rows
  printf "GLOBAL_MAX_LAT=%d\n", gmax

  # 正常消息结构基线: rows/post_id 的众数
  nn=0; for(p in norm_n) { nn++; ndist[norm_n[p]]++ }
  bmode=0; bcnt=0
  for(k in ndist) if (ndist[k]>bcnt) { bcnt=ndist[k]; bmode=k }
  printf "NORM_UNIQUE=%d\n", nn
  printf "BASELINE_ROWS_PER_POST=%d\n", bmode

  # 补拉集延迟列表（供百分位计算，输出到临时文件由外部排序）
  for(i=1; i<=reap_rows; i++) printf "LAT %.1f\n", reap_lat[i]

  # 补拉集重复: 超出基线部分
  excess=0
  for(p in reap_n) if (reap_n[p]>bmode) excess += (reap_n[p]-bmode)
  printf "REAP_EXCESS_DUP=%d\n", excess
}' "$LATENCY_CSV")

# 提取分析结果
WIN_UNIQUE=$(echo "$ANALYSIS" | grep '^WIN_UNIQUE=' | cut -d= -f2)
REAP_UNIQUE=$(echo "$ANALYSIS" | grep '^REAP_UNIQUE=' | cut -d= -f2)
REAP_ROWS=$(echo "$ANALYSIS" | grep '^REAP_ROWS=' | cut -d= -f2)
POST_ROWS=$(echo "$ANALYSIS" | grep '^POST_ROWS=' | cut -d= -f2)
GLOBAL_MAX_LAT=$(echo "$ANALYSIS" | grep '^GLOBAL_MAX_LAT=' | cut -d= -f2)
NORM_UNIQUE=$(echo "$ANALYSIS" | grep '^NORM_UNIQUE=' | cut -d= -f2)
BASELINE=$(echo "$ANALYSIS" | grep '^BASELINE_ROWS_PER_POST=' | cut -d= -f2)
REAP_EXCESS_DUP=$(echo "$ANALYSIS" | grep '^REAP_EXCESS_DUP=' | cut -d= -f2)

echo "  断连窗口消息（唯一 post_id）: $WIN_UNIQUE"
echo "  重连后重现的窗口消息:         $REAP_UNIQUE 个 / $REAP_ROWS 行"
echo "  重连后正常新消息:             $NORM_UNIQUE 个（结构基线 $BASELINE 行/post_id）"
echo "  重连后全局最大延迟:           ${GLOBAL_MAX_LAT}ms"

if [[ "$REAP_UNIQUE" -le 1 ]]; then
  echo ""
  echo "  ★ 关键发现: 断连期间 $WIN_UNIQUE 条消息中，重连后仅 $REAP_UNIQUE 条重现"
  echo "    → ltagent WebSocket 重连后未发生消息补拉"
fi

# ---- 指标 1: 补拉完整性 ----
echo ""
echo "=== 指标 1: 补拉完整性 ==="
if [[ "$WIN_UNIQUE" -gt 0 ]]; then
  COMPLETENESS=$(awk -v r="$REAP_UNIQUE" -v w="$WIN_UNIQUE" 'BEGIN{printf "%.4f", r/w*100}')
else
  COMPLETENESS="0.0000"
fi
echo "  断连窗口消息数:     $WIN_UNIQUE"
echo "  重连后补拉收到数:   $REAP_UNIQUE"
echo "  补拉完整性:         ${COMPLETENESS}%"
echo "  (注: 分母为全频道窗口消息，含未断连用户频道，为上限估计)"
if awk -v c="$COMPLETENESS" 'BEGIN{exit !(c>=99.9)}'; then
  M1="✓ PASS (≥ 99.9%)"
else
  M1="✗ FAIL (< 99.9%)"
fi
echo "  判定: $M1"

# ---- 指标 2: 补拉延迟 ----
echo ""
echo "=== 指标 2: 补拉延迟 ==="
if [[ "$REAP_ROWS" -ge 10 ]]; then
  LAT_STATS=$(echo "$ANALYSIS" | grep '^LAT ' | awk '{print $2}' | sort -n | awk '
    { a[NR]=$1; sum+=$1; if(NR==1) min=$1 }
    END {
      p90=a[int((NR*90+99)/100)]; p95=a[int((NR*95+99)/100)]; p99=a[int((NR*99+99)/100)]
      printf "MIN=%.1f AVG=%.2f P90=%.2f P95=%.2f P99=%.2f\n", min, sum/NR, p90, p95, p99
    }')
  eval "$LAT_STATS"
  echo "  样本数:   $REAP_ROWS"
  echo "  最小延迟: ${MIN}ms"
  echo "  平均延迟: ${AVG}ms"
  echo "  P90:      ${P90}ms"
  echo "  P95:      ${P95}ms"
  echo "  P99:      ${P99}ms"
  if awk -v p="$P99" 'BEGIN{exit !(p<=60000)}'; then
    M2="✓ PASS (P99 ≤ 60000ms)"
  else
    M2="✗ FAIL (P99 > 60000ms)"
  fi
  echo "  判定: $M2"
  M2_VAL="${P99}ms"
else
  echo "  补拉样本不足 ($REAP_ROWS < 10)，无法统计延迟分布"
  M2="- N/A (补拉样本不足)"
  M2_VAL="N/A"
fi

# ---- 指标 3: 补拉乱序率 ----
echo ""
echo "=== 指标 3: 补拉乱序率 ==="
if [[ "$REAP_ROWS" -ge 10 ]]; then
  # 第二遍扫描：按文件顺序取重现行的 (channel, 窗口内原始epoch)，检查同频道内是否单调
  OO_RESULT=$(awk -F, -v disc="$DISCONNECT_AT" -v recon="$RECONNECT_AT" '
    NR==FNR {
      if (FNR==1) next
      e=$1+0
      if (e>=disc && e<=recon) winepoch[$4]=e
      next
    }
    FNR==1 { next }
    {
      e=$1+0; pid=$4; cid=$3
      if (e>recon && (pid in winepoch)) {
        if (cid in last_ep) {
          total++
          if (winepoch[pid] < last_ep[cid]) ooo++
        }
        last_ep[cid]=winepoch[pid]
      }
    }
    END { printf "OOO=%d TOTAL=%d\n", ooo+0, total+0 }
  ' "$LATENCY_CSV" "$LATENCY_CSV")
  OOO=$(echo "$OO_RESULT" | grep -oP 'OOO=\K\d+')
  OO_TOTAL=$(echo "$OO_RESULT" | grep -oP 'TOTAL=\K\d+')
  if [[ "$OO_TOTAL" -gt 0 ]]; then
    OO_RATE=$(awk -v o="$OOO" -v t="$OO_TOTAL" 'BEGIN{printf "%.4f", o/t*100}')
  else
    OO_RATE="0.0000"
  fi
  echo "  检测消息数(补拉): $OO_TOTAL"
  echo "  乱序消息数:       $OOO"
  echo "  乱序率:           ${OO_RATE}%"
  if awk -v r="$OO_RATE" 'BEGIN{exit !(r<=0.1)}'; then
    M3="✓ PASS (≤ 0.1%)"
  else
    M3="✗ FAIL (> 0.1%)"
  fi
  echo "  判定: $M3"
  M3_VAL="${OO_RATE}%"
else
  echo "  补拉样本不足 ($REAP_ROWS < 10)，无法统计乱序率"
  M3="- N/A (补拉样本不足)"
  M3_VAL="N/A"
fi

# ---- 指标 4: 消息重复率（基线对比） ----
echo ""
echo "=== 指标 4: 消息重复率 ==="
echo "  结构基线: 正常消息 $BASELINE 行/post_id（双方各记一行属正常）"
if [[ "$REAP_ROWS" -ge 10 ]]; then
  DUP_RATE=$(awk -v e="$REAP_EXCESS_DUP" -v r="$REAP_ROWS" 'BEGIN{printf "%.4f", e/r*100}')
  echo "  检测消息数(补拉): $REAP_ROWS"
  echo "  超出基线的重复行: $REAP_EXCESS_DUP"
  echo "  重复率:           ${DUP_RATE}%"
  if awk -v r="$DUP_RATE" 'BEGIN{exit !(r<=5)}'; then
    M4="✓ PASS (≤ 5%，与结构基线一致)"
  else
    M4="✗ FAIL (> 5%)"
  fi
  echo "  判定: $M4"
  M4_VAL="${DUP_RATE}%"
else
  echo "  补拉样本不足 ($REAP_ROWS < 10)，无法统计重复率"
  M4="- N/A (补拉样本不足)"
  M4_VAL="N/A"
fi

# ---- 汇总 ----
echo ""
echo "=========================================="
echo "  验证汇总"
echo "=========================================="
echo "  补拉完整性: ${COMPLETENESS}% (目标 ≥ 99.9%)"
echo "  补拉延迟P99: ${M2_VAL} (目标 ≤ 60000ms)"
echo "  补拉乱序率: ${M3_VAL} (目标 ≤ 0.1%)"
echo "  消息重复率: ${M4_VAL} (目标 ≈ 结构基线)"
echo ""
echo "  数据概要:"
echo "    断连窗口唯一消息数:   $WIN_UNIQUE"
echo "    重连后重现唯一消息数: $REAP_UNIQUE"
echo "    重连后总行数:         $POST_ROWS"
echo "    结构基线(行/post_id): $BASELINE"
echo ""

if [[ "$M1" == ✓* && "$M3" != ✗* && "$M4" != ✗* ]]; then
  echo "  总体判定: ✓ 通过"
  EXIT_CODE=0
else
  echo "  总体判定: ✗ 未通过"
  if [[ "$REAP_UNIQUE" -le 1 ]]; then
    echo ""
    echo "  结论: ltagent 在 WebSocket 断线重连后未补拉断连期间消息"
    echo "        断连 $((RECONNECT_AT - DISCONNECT_AT))s 内 $WIN_UNIQUE 条消息中仅 $REAP_UNIQUE 条被补拉"
    echo "        → 离线消息补偿能力未覆盖"
  fi
  EXIT_CODE=1
fi
echo "=========================================="

exit $EXIT_CODE

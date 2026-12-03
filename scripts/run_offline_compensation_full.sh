#!/bin/bash
# run_offline_compensation_full.sh — 离线补偿场景一键执行编排（docs/SCENARIOS.md 第 9 节的自动化落地）
# 流程: 启动压测 → 等待正式窗口开始 → 启动断连控制器 → 等待全部结束 → V3 校验 → 补充证据
set -euo pipefail

# 从脚本位置推导仓库根目录（scripts/ 的上级）
LT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export LT_ROOT

source "$LT_ROOT/runtime/env/loadtest.env"
source "$LT_ROOT/runtime/env/monitoring.env"
source "$LT_ROOT/runtime/env/target.env" 2>/dev/null || true
source "$LT_ROOT/loadtest-stage-functions.sh"

# 断连目标参数化：默认指向本机 nginx 代理端点，可通过环境变量覆盖
LT_OFFLINE_MM_HOST="${LT_OFFLINE_MM_HOST:-127.0.0.1}"
LT_OFFLINE_MM_PORT="${LT_OFFLINE_MM_PORT:-18065}"

# 记录基线目录（防止误选中上一轮的历史目录）
BASELINE_DIR=$(ls -td results/runs/S02_DIRECT_* 2>/dev/null | head -1)
echo "基线目录: ${BASELINE_DIR:-无}"

echo "=== [$(date '+%F %T')] Step 1: 启动压测 lt_run_direct_gated 100 300 ==="
lt_run_direct_gated 100 300 &
PRESS_PID=$!
echo "PRESS_PID=$PRESS_PID"

# 等待【新】run 目录创建（必须不同于基线目录）
RUN_DIR=""
for i in $(seq 1 90); do
  LATEST=$(ls -td results/runs/S02_DIRECT_* 2>/dev/null | head -1)
  if [ -n "$LATEST" ] && [ "$LATEST" != "$BASELINE_DIR" ]; then
    RUN_DIR="$LATEST"
    break
  fi
  sleep 1
done
if [ -z "$RUN_DIR" ]; then
  echo "FATAL: 90s 内未找到【新】运行目录"
  exit 1
fi
echo "RUN_DIR=$RUN_DIR（本轮新建）"

# 等待正式发消息窗口开始（action-start-epoch.txt），让断连时刻精确对齐窗口+90s
echo "=== [$(date '+%F %T')] Step 2: 等待登录与 WebSocket 就绪 ==="
for i in $(seq 1 240); do
  [ -f "$RUN_DIR/action-start-epoch.txt" ] && break
  sleep 1
done
if [ ! -f "$RUN_DIR/action-start-epoch.txt" ]; then
  echo "FATAL: 240s 内窗口未开始"
  exit 1
fi
ACTION_START=$(cat "$RUN_DIR/action-start-epoch.txt")
echo "=== [$(date '+%F %T')] 窗口开始 epoch=$ACTION_START ==="

echo "=== [$(date '+%F %T')] Step 3: 启动断连控制器（90s 断连 30%，150s 重连）==="
# 目标指向 nginx 代理端点（LT_OFFLINE_MM_HOST:LT_OFFLINE_MM_PORT）而非远程 8065：
# nginx 上游 keepalive 池连接会被重连复用，绕过 8065 侧的 SYN 阻断；
# 本机侧 SYN 阻断可直接阻止 ltagent 重建 WS，HTTP 发送走 Go 已建立的池连接不受影响。
bash "$LT_ROOT/scripts/disconnect_reconnect_controller.sh" \
  --run-dir "$RUN_DIR" --total-users 100 --disconnect-ratio 0.3 \
  --disconnect-at 90 --reconnect-at 150 --duration 300 \
  --method auto --mm-host "$LT_OFFLINE_MM_HOST" --mm-port "$LT_OFFLINE_MM_PORT" &
CTRL_PID=$!
echo "CTRL_PID=$CTRL_PID"

wait $PRESS_PID
echo "=== [$(date '+%F %T')] Step 4: 压测作业结束（bash 作业已返回）==="
pkill -x ltagent 2>/dev/null; sleep 2; pkill -9 -x ltagent 2>/dev/null
wait $CTRL_PID
echo "=== [$(date '+%F %T')] Step 5: 控制器结束 ==="

# 残留检查（验证 SIGTERM 兜底效果）
if pgrep -x ltagent >/dev/null; then
  echo "WARN: ltagent 仍有残留"
else
  echo "ltagent 进程: 无残留（SIGTERM 兜底正常）"
fi
if iptables -L LT_OFFLINE_COMP -n >/dev/null 2>&1; then
  echo "WARN: iptables 链残留"
else
  echo "iptables 链: 无残留（控制器清理正常）"
fi

echo "=== [$(date '+%F %T')] Step 6: V3 离线补偿校验 ==="
bash "$LT_ROOT/scripts/verify_offline_compensation.sh" "$RUN_DIR"
echo "VERIFY_EXIT=$?"

echo "=== [$(date '+%F %T')] Step 6b: 离线补偿指标追加到 post-summary.txt ==="
bash "$LT_ROOT/scripts/append_offline_summary.sh" "$RUN_DIR"

# 补充证据 A: 分阶段接收行速率（断连是否只影响 30% 用户）
echo ""
echo "=== 补充证据: 分阶段接收速率 ==="
DISC_AT=$(awk -F, 'NR==2{print $2; exit}' "$RUN_DIR/reconnect-events.csv")
RECON_AT=$(awk -F, 'NR==2{print $3; exit}' "$RUN_DIR/reconnect-events.csv")
awk -F, -v a="$ACTION_START" -v d="$DISC_AT" -v r="$RECON_AT" '
NR>1 {
  e=$1+0
  if (e < d) pre++
  else if (e <= r) during++
  else post++
}
END {
  ps=(d>a)?pre/(d-a):0; ds=(r>d)?during/(r-d):0
  printf "  窗口前段(0~%ds): %d 行, %.1f 行/s\n", d-a, pre, ps
  printf "  断连期间(%ds):    %d 行, %.1f 行/s\n", r-d, during, ds
  printf "  重连后:           %d 行\n", post
  if (ps>0) printf "  断连期间速率/前段速率 = %.1f%%（预期≈70%%±，接近0%%说明误伤全员）\n", ds/ps*100
}' "$RUN_DIR/receiver-latency.csv"

# 补充证据 B: 发送错误统计（per-port iptables 应不影响发送路径）
echo ""
echo "=== 补充证据: 发送错误统计 ==="
TOTAL_ERR=$(grep -c "create direct post" "$RUN_DIR/console.log" 2>/dev/null || echo 0)
echo "  console.log 发消息错误总数: $TOTAL_ERR（全局阻断时会达数千）"

echo ""
echo "=== [$(date '+%F %T')] 全部完成 ==="
echo "ALL_DONE_MARKER"

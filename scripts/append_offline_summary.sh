#!/bin/bash
# append_offline_summary.sh - 将离线补偿校验结果以 key=value 幂等追加到 post-summary.txt
# 用法: bash append_offline_summary.sh <结果目录>
# 幂等: 重复执行先截断旧块再重写，不累积
set -u

RUN_DIR="${1:-}"
if [ -z "$RUN_DIR" ]; then
    echo "用法: $0 <结果目录>"; exit 1
fi
[ -d "$RUN_DIR" ] || { echo "ERROR: 目录不存在: $RUN_DIR"; exit 1; }
SUMMARY="$RUN_DIR/post-summary.txt"
[ -f "$SUMMARY" ] || { echo "ERROR: post-summary.txt 不存在: $SUMMARY"; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
VERIFY="$SCRIPT_DIR/verify_offline_compensation.sh"
[ -f "$VERIFY" ] || VERIFY="/opt/mattermost-load-test-ng/scripts/verify_offline_compensation.sh"
[ -f "$VERIFY" ] || { echo "ERROR: 找不到 verify_offline_compensation.sh"; exit 1; }

# 跳过条件: 该目录不是离线补偿场景(无断连用户清单)时直接退出
[ -f "$RUN_DIR/disconnected-users.txt" ] || { echo "SKIP: 非离线补偿场景目录(无 disconnected-users.txt)"; exit 0; }

MARKER="========== 离线消息补偿 =========="
OLD_MARKER="========== 离线消息补偿(5.4) =========="

# 幂等: 若已存在该块(含旧版 (5.4) 标记), 截断移除(含块后内容到文件尾, 本块恒为末块)
LINE=$(grep -nF -e "$MARKER" -e "$OLD_MARKER" "$SUMMARY" | head -1 | cut -d: -f1)
if [ -n "$LINE" ]; then
    head -n $((LINE-1)) "$SUMMARY" > "$SUMMARY.tmp.offline"
    # 去掉尾部多余空行
    while [ -s "$SUMMARY.tmp.offline" ] && [ -z "$(tail -1 "$SUMMARY.tmp.offline")" ]; do
        sed -i '$ d' "$SUMMARY.tmp.offline"
    done
    mv "$SUMMARY.tmp.offline" "$SUMMARY"
fi

# 注: verify 输出含 ANSI 颜色码与行首缩进空格, 先剥离再做锚定匹配, 否则 ^行首 匹配失败
VOUT=$(bash "$VERIFY" "$RUN_DIR" 2>&1 | sed -e 's/\x1b\[[0-9;]*m//g' -e 's/^[[:space:]]*//')

# 提取字段(容错: 取不到则 N/A)
DISC_EPOCH=$(echo "$VOUT" | grep "disconnect_at" | grep -oE '[0-9]+' | tail -1)
RECO_EPOCH=$(echo "$VOUT" | grep "reconnect_at" | grep -oE '[0-9]+' | tail -1)
DURATION=$(echo "$VOUT" | awk -F': ' '/^断连持续/{gsub(/ /,"",$2); print $2; exit}')
DISC_USERS=$(echo "$VOUT" | awk -F': ' '/^断连用户数/{gsub(/ /,"",$2); print $2; exit}')
WINDOW_MSGS=$(echo "$VOUT" | grep "断连窗口消息（唯一 post_id）" | grep -oE '[0-9]+' | tail -1)
COMPENSATED=$(echo "$VOUT" | grep "重连后重现的窗口消息" | grep -oE '[0-9]+' | head -1)
MAX_LAT=$(echo "$VOUT" | grep "重连后全局最大延迟" | grep -oE '[0-9]+ms' | head -1)
# 汇总块字段(同名行取最后一处, 即"验证汇总"段)
INTEGRITY=$(echo "$VOUT" | awk -F': ' '/^补拉完整性:/{v=$2} END{print v}' | awk '{print $1}')
INTEGRITY_JUDGE=$(echo "$VOUT" | grep '^判定:' | head -1 | grep -oE '(PASS|FAIL)')
LAT_P99=$(echo "$VOUT" | awk -F': ' '/^补拉延迟P99:/{v=$2} END{print v}' | awk '{print $1}')
OOO=$(echo "$VOUT" | awk -F': ' '/^补拉乱序率:/{v=$2} END{print v}' | awk '{print $1}')
DUP=$(echo "$VOUT" | awk -F': ' '/^消息重复率:/{v=$2} END{print v}' | awk '{print $1}')
OVERALL=$(echo "$VOUT" | grep '^总体判定' | sed 's/^总体判定: *//; s/^[✗✓] *//')
CONCLUSION=$(echo "$VOUT" | grep '^→' | tail -1 | sed 's/^→ *//')
[ -z "$CONCLUSION" ] && CONCLUSION=$(echo "$VOUT" | grep '^结论:' | sed 's/^结论: *//')

# 空值兜底
for v in DISC_EPOCH RECO_EPOCH DURATION DISC_USERS WINDOW_MSGS COMPENSATED MAX_LAT INTEGRITY INTEGRITY_JUDGE LAT_P99 OOO DUP OVERALL CONCLUSION; do
    eval "[ -z \"\${$v:-}\" ] && $v=N/A"
done

{
    echo ""
    echo "$MARKER"
    echo "断连时刻_epoch=$DISC_EPOCH"
    echo "重连时刻_epoch=$RECO_EPOCH"
    echo "断连持续=$DURATION"
    echo "断连用户数=$DISC_USERS"
    echo "断连窗口唯一消息数=$WINDOW_MSGS"
    echo "重连后补拉重现数=$COMPENSATED"
    echo "补拉完整性=$INTEGRITY"
    echo "补拉完整性判定=$INTEGRITY_JUDGE"
    echo "补拉延迟P99=$LAT_P99"
    echo "补拉乱序率=$OOO"
    echo "消息重复率=$DUP"
    echo "重连后全局最大延迟=$MAX_LAT"
    echo "总体判定=$OVERALL"
    echo "结论=$CONCLUSION"
} >> "$SUMMARY"

echo "OK: 已追加离线补偿指标到 $SUMMARY"

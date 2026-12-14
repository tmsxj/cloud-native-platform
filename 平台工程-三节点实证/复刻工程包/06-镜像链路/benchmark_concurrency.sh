#!/bin/bash
# ========================================================================
# 【可复刻工程包 · 06-镜像链路】benchmark_concurrency.sh
# 用途：并发数对比压测（N=1/2/4/6/8，纯传输不含 load/MD5），每档拉固定字节数按 N 分片并发。
# 执行位置：h1，root。
# 前置条件：US 上有一个真实 tar.gz 包。
# 实测结论：N=1 断流不可用；N=2/4/6 速率 882~930KB/s 无差异；N=8 的 1092KB/s 因最后跑、链路状态变化混淆，不能判定最优 → 生产取 N=4。
# ⚠️ 坑：本脚本有"整 MB 除法余数"的小 bug（N=6 时实收 100MB≠预期 105MB），看速率即可，别纠结实收值。
# ========================================================================
# H1 侧 · 并发数对比压测（纯传输，不含 load/MD5）
# 每档拉固定字节数，按 N 分片独立 SSH 并发；写本地临时文件以校验实收字节数
# 用法: benchmark_concurrency.sh [每档MB=100]
set -uo pipefail
PKG="/root/h1test-node20.tar.gz"
HOST="us-direct"
LOAD_MB="${1:-100}"
SEGDIR="/tmp/nbench-segs"
LOG="/tmp/nbench.log"
SSH_OPT="-o BatchMode=yes -o ConnectTimeout=20 -o ServerAliveInterval=30 -o ServerAliveCountMax=4"

log() { printf '[%s] %s\n' "$(TZ=Asia/Shanghai date '+%F %T %Z')" "$*" | tee -a "$LOG"; }
: > "$LOG"
rm -rf "$SEGDIR"; mkdir -p "$SEGDIR"

log "=== 并发对比开始: 包=$PKG 每档=${LOAD_MB}MB ==="
EXPECTED=$(( LOAD_MB * 1024 * 1024 ))

for N in 1 2 4 6 8; do
    rm -f "$SEGDIR"/seg* 2>/dev/null
    CHUNK=$(( LOAD_MB / N ))
    [[ "$CHUNK" -lt 1 ]] && CHUNK=1
    log "--- N=$N  CHUNK=${CHUNK}MB ---"
    T0=$(date +%s)
    PIDS=""
    for k in $(seq 0 $((N-1))); do
        START=$(( k * CHUNK ))
        [[ "$START" -ge "$LOAD_MB" ]] && break
        CNT=$CHUNK
        # 最后一片补上整MB除法的余数，保证 N 片合计恰好 = LOAD_MB
        if [[ "$k" -eq "$((N-1))" ]]; then
            CNT=$(( LOAD_MB - START ))
        fi
        [[ "$CNT" -le 0 ]] && break
        (
            ssh -n $SSH_OPT "$HOST" \
                "dd if='$PKG' bs=1M skip=$START count=$CNT status=none" \
                > "$SEGDIR/seg$k" 2>>"$LOG"
        ) &
        PIDS="$PIDS $!"
    done
    wait $PIDS 2>/dev/null || true
    T1=$(date +%s)
    SEC=$(( T1 - T0 ))
    [[ "$SEC" -lt 1 ]] && SEC=1
    GOT=0
    for f in "$SEGDIR"/seg*; do
        [[ -f "$f" ]] || continue
        GOT=$(( GOT + $(stat -c %s "$f") ))
    done
    RATE=$(( GOT / SEC / 1024 ))
    if [[ "$GOT" -ne "$EXPECTED" ]]; then
        log "N=$N : ${GOT}B/${SEC}s = ${RATE}KB/s  [WARN 实收 ${GOT} != 预期 ${EXPECTED}]"
    else
        log "N=$N : ${GOT}B/${SEC}s = ${RATE}KB/s  [OK]"
    fi
done

rm -rf "$SEGDIR"
log "=== 全部完成 ==="

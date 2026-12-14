#!/bin/bash
# ========================================================================
# 【可复刻工程包 · 06-镜像链路】h1_pull_from_us.sh
# 用途：h1 从 US 公网直连多连接并发拉镜像包 → MD5 校验 → gzip/tar 结构校验 → docker load → 可选推 Harbor。
# 执行位置：h1，root。
# 前置条件：US 侧包与 .md5 已生成；SSH 别名 us-direct；HARBOR_PASS 从环境变量传入。
# 验证：result 文件 RESULT=DONE、MD5 一致、LOADED_IMAGES 非空。
# ⚠️ 坑：N=1 单连接会 SSH Timeout 断流（实测 72MB 未收满）；生产默认 N=4（N=2/4/6 速率无实质差异，国际出口抖动才是主导变量）。
# ========================================================================
# H1 侧 · 从 US 公网直连多连接并发拉取镜像包 -> MD5 校验 -> 结构校验 -> docker load
# 专为家庭宽带国际出口设计：单连接 ~1MB/s，4~6 并发可到 ~1.5MB/s
# 分片断点续传 + 失败重试 + 幂等跳过；需 root 运行（docker + /root/.ssh 密钥）
# 用法: h1_pull_from_us.sh <US上的包名> <jobid> [push_target|none] [并发数N=4]
set -euo pipefail

NAME="${1:?用法: $0 <US包名> <jobid> [push_target|none] [N=4]}"
JOBID="${2:?用法: $0 <US包名> <jobid> [push_target|none] [N=4]}"
PUSH_TARGET="${3:-none}"
N="${4:-4}"

US_HOST="us-direct"
US_DIR="/root"
LOAD_DIR="/opt/h1-load"
JOBDIR="/root/h1-jobs/$JOBID"
PART="$LOAD_DIR/.$NAME.part"
FINAL="$LOAD_DIR/$NAME"
LOG="$JOBDIR/stage3-us.log"
STATE="$JOBDIR/stage3-us.state"
RESULT="$JOBDIR/stage3-us.result"
MD5_LOCAL="$LOAD_DIR/$NAME.md5"
MAX_RETRY=6
CHUNK_RETRY=5
SSH_OPT="-o BatchMode=yes -o ConnectTimeout=20 -o ServerAliveInterval=30 -o ServerAliveCountMax=4 -o StrictHostKeyChecking=no"
HARBOR_USER="admin"
HARBOR_PASS="${HARBOR_PASS:?请先 export HARBOR_PASS=<Harbor管理员口令>}"

mkdir -p "$JOBDIR" "$LOAD_DIR"
: > "$LOG"

log() { printf '[%s] %s\n' "$(TZ=Asia/Shanghai date '+%F %T %Z')" "$*" | tee -a "$LOG"; }
set_state() { printf '%s\n' "$1" > "$STATE"; log "STATE=$1"; }
fail() {
    log "FAILED: $*"
    printf 'FAILED: %s\n' "$*" > "$RESULT"
    printf 'FAILED\n' > "$STATE"
    exit 1
}
trap 'rc=$?; printf "[%s] FAILED: unexpected exit rc=%s\n" "$(TZ=Asia/Shanghai date "+%F %T %Z")" "$rc" | tee -a "$LOG"; printf "FAILED\n" > "$STATE"; exit $rc' ERR

T0=$(date +%s)
set_state RUNNING
log "JOBID=$JOBID NAME=$NAME PUSH=$PUSH_TARGET N=$N (H1=$(hostname))"

# ---- 1. 读取 US 侧文件大小与 MD5 ----
log "[1/6] 读取 US 侧 $US_DIR/$NAME 的大小与 MD5"
REMOTE_SIZE=""
REMOTE_MD5=""
for i in 1 2 3; do
    REMOTE_SIZE="$(ssh -n $SSH_OPT "$US_HOST" "stat -c %s '$US_DIR/$NAME'" 2>/dev/null | tr -d '[:space:]')" || true
    REMOTE_MD5="$(ssh -n $SSH_OPT "$US_HOST" "cat '$US_DIR/$NAME.md5' 2>/dev/null" 2>/dev/null | awk '{print $1}' | tr -d '[:space:]')" || true
    [[ "$REMOTE_SIZE" =~ ^[0-9]+$ && "$REMOTE_SIZE" -gt 0 && ${#REMOTE_MD5} -eq 32 ]] && break
    log "  第 $i 次读取失败(size=$REMOTE_SIZE md5=$REMOTE_MD5)，5s 后重试"
    sleep 5
done
[[ "$REMOTE_SIZE" =~ ^[0-9]+$ && "$REMOTE_SIZE" -gt 0 ]] || fail "无法取得 US 侧有效文件大小"
[[ ${#REMOTE_MD5} -eq 32 ]] || fail "无法取得 US 侧有效 MD5"
log "  REMOTE_SIZE=${REMOTE_SIZE}B REMOTE_MD5=$REMOTE_MD5"

# ---- 2. 幂等：本地已完整且 MD5 一致则跳过 ----
if [[ -f "$FINAL" ]]; then
    LOCAL_MD5="$(md5sum "$FINAL" | awk '{print $1}')"
    if [[ "$LOCAL_MD5" == "$REMOTE_MD5" && "$(stat -c %s "$FINAL")" -eq "$REMOTE_SIZE" ]]; then
        log "  本地包已存在且 MD5/大小一致，跳过传输"
        SKIP_TRANSFER=1
    else
        log "  同名文件不一致，改名留档后重拉"
        mv -f "$FINAL" "$FINAL.bad-$(date +%Y%m%d%H%M%S)"
    fi
fi

# ---- 3. 多连接分片并发拉取 ----
if [[ "${SKIP_TRANSFER:-0}" -ne 1 ]]; then
    log "[2/6] 多连接并发拉取 (N=$N, 最多 $MAX_RETRY 轮)"
    # 按字节均分；每片用 iflag=skip_bytes,count_bytes 高效字节级续传（避免 bs=1 逐字节 seek）
    CHUNK_BYTES=$(( (REMOTE_SIZE + N - 1) / N ))
    log "  分块: TOTAL=${REMOTE_SIZE}B CHUNK=${CHUNK_BYTES}B x $N"
    TR_OK=0
    for round in $(seq 1 "$MAX_RETRY"); do
        log "  --- 第 $round/$MAX_RETRY 轮 ---"
        PIDS=""
        FAILFLAG="$JOBDIR/.chunkfail"
        rm -f "$FAILFLAG"
        for k in $(seq 0 $((N-1))); do
            START_BYTE=$(( k * CHUNK_BYTES ))
            [[ "$START_BYTE" -ge "$REMOTE_SIZE" ]] && break
            SEG_SIZE_EXPECT=$CHUNK_BYTES
            REMAIN=$(( REMOTE_SIZE - START_BYTE ))
            [[ "$SEG_SIZE_EXPECT" -gt "$REMAIN" ]] && SEG_SIZE_EXPECT=$REMAIN
            SEG="$LOAD_DIR/.$NAME.seg$k"
            (
                for cr in $(seq 1 "$CHUNK_RETRY"); do
                    HAVE=$(stat -c %s "$SEG" 2>/dev/null || echo 0)
                    [[ "$HAVE" -ge "$SEG_SIZE_EXPECT" ]] && break
                    # 只取尚缺的字节：绝对偏移 = START_BYTE + HAVE
                    OFF=$(( START_BYTE + HAVE ))
                    LEN=$(( SEG_SIZE_EXPECT - HAVE ))
                    ssh -n $SSH_OPT "$US_HOST" \
                        "dd if='$US_DIR/$NAME' bs=4M iflag=skip_bytes,count_bytes skip=$OFF count=$LEN status=none" \
                        >> "$SEG" 2>>"$LOG" && break
                    sleep $(( cr * 3 ))
                done
                GOT=$(stat -c %s "$SEG" 2>/dev/null || echo 0)
                if [[ "$GOT" -ne "$SEG_SIZE_EXPECT" ]]; then
                    echo "seg$k got=$GOT expect=$SEG_SIZE_EXPECT" >> "$FAILFLAG"
                fi
            ) &
            PIDS="$PIDS $!"
        done
        wait $PIDS 2>/dev/null || true
        if [[ -f "$FAILFLAG" ]]; then
            log "  本轮有分片未完成:"; cat "$FAILFLAG" >> "$LOG"
            sleep 5
            continue
        fi
        # 按序拼接
        : > "$PART"
        for k in $(seq 0 $((N-1))); do
            SEG="$LOAD_DIR/.$NAME.seg$k"
            [[ -f "$SEG" ]] && cat "$SEG" >> "$PART"
        done
        if [[ "$(stat -c %s "$PART")" -eq "$REMOTE_SIZE" ]]; then
            TR_OK=1
            break
        fi
        log "  拼接后大小不符: $(stat -c %s "$PART") != $REMOTE_SIZE"
    done
    [[ "$TR_OK" -eq 1 ]] || fail "分片拉取连续 $MAX_RETRY 轮未完成，各 seg 已保留供续传"
    T1=$(date +%s)
    TRANSFER_SEC=$((T1-T0))
    TAR_SIZE=$(stat -c %s "$PART")
    log "  传输完成 ${TAR_SIZE}B / ${TRANSFER_SEC}s"
else
    T1=$(date +%s)
    TRANSFER_SEC=0
    TAR_SIZE=$(stat -c %s "$FINAL")
    cp -f "$FINAL" "$PART"
fi

# ---- 4. MD5 比对 ----
log "[3/6] MD5 比对"
LOCAL_MD5="$(md5sum "$PART" | awk '{print $1}')"
log "  LOCAL_MD5=$LOCAL_MD5"
[[ "$LOCAL_MD5" == "$REMOTE_MD5" ]] || fail "MD5 不一致 remote=$REMOTE_MD5 local=$LOCAL_MD5"
set_state MD5_OK

# ---- 5. 结构校验 ----
log "[4/6] 数据包结构校验 (gzip CRC + tar -tf)"
gzip -t "$PART" >> "$LOG" 2>&1 || fail "gzip CRC 校验失败"
gzip -dc "$PART" 2>>"$LOG" | tar -tf - > /dev/null || fail "tar 结构校验失败"
set_state VERIFIED
mv -f "$PART" "$FINAL"
printf '%s  %s\n' "$REMOTE_MD5" "$NAME" > "$MD5_LOCAL"
# 清理分片
rm -f "$LOAD_DIR"/."$NAME".seg* 2>/dev/null || true
T2=$(date +%s)
VERIFY_SEC=$((T2-T1))

# ---- 6. docker load + 可选推 Harbor ----
log "[5/6] docker load"
LOAD_OUT="$(gzip -dc "$FINAL" | docker load 2>&1)" || fail "docker load 失败"
printf '%s\n' "$LOAD_OUT" >> "$LOG"
LOADED="$(printf '%s\n' "$LOAD_OUT" | awk '/^Loaded image:/{print $3}' | paste -sd, -)"
[[ -n "$LOADED" ]] || fail "docker load 未输出 Loaded image"
log "  LOADED=$LOADED"
set_state LOADED

PUSH_RESULT="SKIPPED"
if [[ "$PUSH_TARGET" != "none" && -n "$PUSH_TARGET" ]]; then
    log "[6/6] 推送 Harbor: $PUSH_TARGET"
    FIRST="$(printf '%s\n' "$LOADED" | cut -d, -f1)"
    echo "$HARBOR_PASS" | docker login 192.168.1.61 -u "$HARBOR_USER" --password-stdin >> "$LOG" 2>&1 || fail "docker login 失败"
    docker tag "$FIRST" "$PUSH_TARGET" >> "$LOG" 2>&1 || fail "docker tag 失败"
    docker push "$PUSH_TARGET" >> "$LOG" 2>&1 || fail "docker push 失败"
    PUSH_RESULT="OK"
else
    log "[6/6] 未指定 push_target，跳过 Harbor 推送"
fi

T3=$(date +%s)
DEN=$TRANSFER_SEC; [[ "$DEN" -gt 0 ]] || DEN=1
RATE=$(( TAR_SIZE / DEN / 1024 ))
cat > "$RESULT" <<EOF
RESULT=DONE
SOURCE=US_DIRECT
NAME=$NAME
MD5=$REMOTE_MD5
TAR_SIZE_BYTES=$TAR_SIZE
PARALLEL_N=$N
TRANSFER_SEC=$TRANSFER_SEC
VERIFY_SEC=$VERIFY_SEC
LOAD_PUSH_SEC=$((T3-T2))
AVG_RATE_KBPS=$RATE
LOADED_IMAGES=$LOADED
PUSH_TARGET=$PUSH_TARGET
PUSH_RESULT=$PUSH_RESULT
CACHE_PATH=$FINAL
TOTAL_SEC=$((T3-T0))
EOF
set_state DONE
log "[完成] $FINAL (${TAR_SIZE}B) 平均 ${RATE}KB/s，总耗时 $((T3-T0))s"

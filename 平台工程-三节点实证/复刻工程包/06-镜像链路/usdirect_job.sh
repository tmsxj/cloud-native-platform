#!/bin/bash
# ========================================================================
# 【可复刻工程包 · 06-镜像链路】usdirect_job.sh
# 用途：US 直连拉取的后台任务控制器——start/list/status/tail/stop，用 setsid nohup 脱离终端跑长任务。
# 执行位置：h1，root。
# 前置条件：h1_pull_from_us.sh 在同目录且可执行。
# 验证：usdirect_job.sh status <jobid> 看 STATE 和 result。
# ⚠️ 坑：stop 用 kill -TERM -PID 杀整个进程组（分片子进程也在组内），否则孤儿 SSH 会继续占连接。
# ========================================================================
# H1 侧 · US直连多并发拉取 后台任务控制器
# 需 root 运行（docker + /root/.ssh 密钥）
# 用法:
#   usdirect_job.sh start <US包名> [push_target|none] [N=4]   后台启动
#   usdirect_job.sh list                                      列出任务
#   usdirect_job.sh status <jobid>                            查看状态与结果
#   usdirect_job.sh tail <jobid> [行数]                       查看日志
#   usdirect_job.sh stop <jobid>                              终止任务
#   usdirect_job.sh run <name> <jobid> <target> <N>           内部入口
set -euo pipefail

BASE="/root/h1-jobs"
PULL="/root/h1_pull_from_us.sh"
SELF="/root/usdirect_job.sh"
mkdir -p "$BASE"

cmd_start() {
    NAME="${1:?用法: $SELF start <US包名> [push_target|none] [N=4]}"
    TARGET="${2:-none}"
    N="${3:-4}"
    SAFE="$(printf '%s' "$NAME" | sed 's|[/:@]|_|g')"
    JOBID="usdirect-$SAFE-$(date +%Y%m%d-%H%M%S)"
    JOBDIR="$BASE/$JOBID"
    mkdir -p "$JOBDIR"
    printf '%s\n' "$NAME" > "$JOBDIR/name"
    printf '%s\n' "$TARGET" > "$JOBDIR/target"
    printf '%s\n' "$N" > "$JOBDIR/parallel"
    printf 'QUEUED\n' > "$JOBDIR/state"
    printf '%s\n' "$(TZ=Asia/Shanghai date '+%F %T %Z')" > "$JOBDIR/created"
    : > "$JOBDIR/log"
    setsid nohup "$SELF" run "$NAME" "$JOBID" "$TARGET" "$N" </dev/null >/dev/null 2>&1 &
    PID=$!
    printf '%s\n' "$PID" > "$JOBDIR/pid"
    echo "JOBID=$JOBID"
    echo "PID=$PID"
    echo "查状态: $SELF status $JOBID"
    echo "看日志: $SELF tail $JOBID"
}

cmd_run() {
    NAME="${1:?}"; JOBID="${2:?}"; TARGET="${3:-none}"; N="${4:-4}"
    JOBDIR="$BASE/$JOBID"
    log() { printf '[%s] %s\n' "$(TZ=Asia/Shanghai date '+%F %T %Z')" "$*" | tee -a "$JOBDIR/log"; }
    set_state() { printf '%s\n' "$1" > "$JOBDIR/state"; log "STATE=$1"; }
    set_state RUNNING
    log "START name=$NAME target=$TARGET N=$N"
    "$PULL" "$NAME" "$JOBID" "$TARGET" "$N" >> "$JOBDIR/log" 2>&1 || {
        printf 'FAILED\n' > "$JOBDIR/state"
        log "拉取脚本失败，详见 $JOBDIR/stage3-us.log"
        exit 1
    }
    cp -f "$JOBDIR/stage3-us.result" "$JOBDIR/result" 2>/dev/null || true
    set_state DONE
    log "全部完成"
}

cmd_list() {
    printf '%-52s %-10s %-4s %s\n' JOBID STATE N NAME
    for d in $(ls -1dt "$BASE"/usdirect-*/ 2>/dev/null | head -20); do
        [[ -f "$d/state" ]] || continue
        printf '%-52s %-10s %-4s %s\n' "$(basename "$d")" "$(cat "$d/state")" \
            "$(cat "$d/parallel" 2>/dev/null)" "$(cat "$d/name" 2>/dev/null)"
    done
}

cmd_status() {
    JOBID="${1:?用法: $SELF status <jobid>}"
    JOBDIR="$BASE/$JOBID"
    [[ -d "$JOBDIR" ]] || { echo "无此任务: $JOBID"; exit 1; }
    echo "JOBID=$JOBID"
    echo "NAME=$(cat "$JOBDIR/name" 2>/dev/null)"
    echo "TARGET=$(cat "$JOBDIR/target" 2>/dev/null)"
    echo "PARALLEL=$(cat "$JOBDIR/parallel" 2>/dev/null)"
    echo "STATE=$(cat "$JOBDIR/state" 2>/dev/null)"
    PID="$(cat "$JOBDIR/pid" 2>/dev/null || true)"
    if [[ -n "$PID" ]] && kill -0 "$PID" 2>/dev/null; then echo "PROCESS=RUNNING (pid=$PID)"; else echo "PROCESS=STOPPED"; fi
    echo "STAGE=$(cat "$JOBDIR/stage3-us.state" 2>/dev/null || echo -)"
    echo "--- RESULT ---"
    cat "$JOBDIR/result" 2>/dev/null || echo "(未完成)"
    echo "--- 最近日志 ---"
    tail -n 10 "$JOBDIR/log" 2>/dev/null || true
}

cmd_tail() {
    JOBID="${1:?}"; N="${2:-30}"
    tail -n "$N" "$BASE/$JOBID/log" 2>/dev/null || echo "无日志"
}

cmd_stop() {
    JOBID="${1:?}"
    JOBDIR="$BASE/$JOBID"
    [[ -d "$JOBDIR" ]] || { echo "无此任务: $JOBID"; exit 1; }
    PID="$(cat "$JOBDIR/pid" 2>/dev/null || true)"
    if [[ -n "$PID" ]]; then kill -TERM "-$PID" 2>/dev/null || kill -TERM "$PID" 2>/dev/null || true; fi
    printf 'STOPPED\n' > "$JOBDIR/state"
    echo "已请求停止: $JOBID (pid=$PID)"
}

case "${1:-}" in
    start)  shift; cmd_start "$@" ;;
    run)    shift; cmd_run "$@" ;;
    list)   shift; cmd_list "$@" ;;
    status) shift; cmd_status "$@" ;;
    tail)   shift; cmd_tail "$@" ;;
    stop)   shift; cmd_stop "$@" ;;
    *) echo "用法: $SELF {start <name> [target] [N]|list|status <jobid>|tail <jobid> [n]|stop <jobid>}"; exit 1 ;;
esac

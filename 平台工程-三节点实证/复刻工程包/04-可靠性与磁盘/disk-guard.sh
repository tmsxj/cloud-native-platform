#!/bin/bash
# ========================================================================
# 【可复刻工程包 · 04-可靠性与磁盘】disk-guard.sh
# 用途：节点磁盘水位保护 v2。WARN=72 / CRIT=80，早于 kubelet 85% 硬驱逐线；清 /tmp 大归档 + 镜像 + 容器日志；暴露 node_exporter textfile 指标。
# 执行位置：每台节点，由 disk-guard.timer 每 10 分钟触发。
# 前置条件：crictl 可用；/var/lib/node-exporter/textfile 目录存在。
# 验证：systemctl start disk-guard.service 后看 /var/log/disk-guard.log 实际读数（不是手动 bash 跑！）。
# ⚠️ 最大的坑：systemd 的 Environment= 会覆盖脚本内默认值——改阈值必须同步改 service 或删掉 Environment 行，否则手动跑生效、timer 自动跑还是旧值。
# ========================================================================
# 节点磁盘水位保护 v2 —— 2026-11-24 改造
#
# 事故背景（2026-11-24 21:45，k8s-worker1）：
#   /tmp 出现 259MB 镜像归档 all.tar.gz，ctr import 解压使磁盘 74% -> 85%+，
#   触发 kubelet imagefs.available<15% 硬驱逐，linkerd-viz/prometheus 被驱逐 12 个副本。
#
# v1 为何没拦住（三个独立缺陷，缺一不可）：
#   ① 执行窗口 1 小时（*:15:00）：21:15 测得 74% 后跳过，21:44 突发写入完全在盲区
#   ② 清理手段不匹配：crictl rmi --prune 只删无 tag 的 dangling 镜像，
#      对 /tmp 大文件、对正在使用的镜像层完全无效（22:15 实测清理 0 个）
#   ③ 阈值倒挂：CRIT=88 高于 kubelet 硬驱逐线 85%，
#      等它启动"追加清理"时 Pod 早已被驱逐
#
# v2 改动：
#   - WARN 75->72、CRIT 88->80（全部前移到 kubelet 85% 驱逐线之前）
#   - 新增 /tmp 大归档清理（直击本次故障形态）
#   - CRIT 分支新增容器日志截断（/var/log/pods 单文件 >50M）
#   - 执行频率由 timer 提升到 10 分钟（见 disk-guard.timer）
set -uo pipefail

WARN="${WARN:-72}"
CRIT="${CRIT:-80}"
EVICT_LINE="${EVICT_LINE:-85}"
LOG="/var/log/disk-guard.log"
TEXTFILE_DIR="/var/lib/node-exporter/textfile"
STATE_MARK="/var/run/disk-guard.state"
TMP_AGE_MIN="${TMP_AGE_MIN:-30}"
TMP_MIN_MB="${TMP_MIN_MB:-100}"

log() { echo "[$(date '+%F %T')] $*" | tee -a "$LOG"; }

usage() { df --output=pcent / | tail -1 | tr -dc '0-9'; }

clean_tmp_archives() {
  local n=0 f
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    if rm -f "$f" 2>/dev/null; then
      n=$((n + 1))
      log "  删除 /tmp 归档: $f"
    fi
  done < <(find /tmp -maxdepth 1 -type f \( -name '*.tar' -o -name '*.tar.gz' -o -name '*.tgz' \) \
             -mmin +"$TMP_AGE_MIN" -size +"${TMP_MIN_MB}"M 2>/dev/null)
  [ "$n" -gt 0 ] && log "  /tmp 归档共清理 ${n} 个"
  return 0
}

truncate_pod_logs() {
  local n=0 f
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    if : > "$f" 2>/dev/null; then n=$((n + 1)); fi
  done < <(find /var/log/pods -name '*.log' -size +50M 2>/dev/null)
  [ "$n" -gt 0 ] && log "  截断超大容器日志 ${n} 个"
  return 0
}

BEFORE=$(usage)
log "==== 检查开始，根分区使用率 ${BEFORE}% ===="

PRUNED=0
AFTER=$BEFORE

if [ "$BEFORE" -ge "$WARN" ]; then
  clean_tmp_archives
  PRUNED=$(crictl rmi --prune 2>&1 | grep -c '^Deleted' || true)
  AFTER=$(usage)
  log "清理未使用镜像 ${PRUNED} 个，使用率 ${BEFORE}% -> ${AFTER}%"

  if [ "$AFTER" -ge "$CRIT" ]; then
    log "仍高于 ${CRIT}%，追加清理容器日志与 journal"
    truncate_pod_logs
    journalctl --vacuum-size=50M >/dev/null 2>&1 || true
    AFTER=$(usage)
    log "追加清理后使用率 ${AFTER}%"
  fi
else
  log "使用率未达阈值 ${WARN}%，跳过清理"
fi

if [ "$AFTER" -ge "$EVICT_LINE" ]; then
  log "!!! EVICTION_IMMINENT: 使用率 ${AFTER}% 已达 kubelet 驱逐线 ${EVICT_LINE}%，Pod 随时被驱逐"
fi

STATUS=0
MSG="ok"
if [ "$AFTER" -ge "$CRIT" ]; then STATUS=2; MSG="critical"; fi
if [ "$AFTER" -ge "$WARN" ] && [ "$AFTER" -lt "$CRIT" ]; then STATUS=1; MSG="warn"; fi

if [ -d "$TEXTFILE_DIR" ]; then
  TMP="$TEXTFILE_DIR/.disk-guard.prom.$$"
  HN=$(hostname)
  {
    echo "# HELP node_disk_guard_usage_percent 根分区使用率"
    echo "# TYPE node_disk_guard_usage_percent gauge"
    echo "node_disk_guard_usage_percent{node=\"${HN}\"} ${AFTER}"
    echo "# HELP node_disk_guard_pruned_images 本次清理镜像数"
    echo "# TYPE node_disk_guard_pruned_images gauge"
    echo "node_disk_guard_pruned_images{node=\"${HN}\"} ${PRUNED}"
    echo "# HELP node_disk_guard_status 0=ok 1=warn 2=critical"
    echo "# TYPE node_disk_guard_status gauge"
    echo "node_disk_guard_status{node=\"${HN}\"} ${STATUS}"
  } > "$TMP" 2>/dev/null && mv "$TMP" "$TEXTFILE_DIR/disk-guard.prom" 2>/dev/null
fi

if [ "$STATUS" -ne 0 ]; then
  echo "$MSG" > "$STATE_MARK" 2>/dev/null || true
  logger -t disk-guard "根分区使用率 ${AFTER}% 状态=${MSG}"
else
  rm -f "$STATE_MARK" 2>/dev/null || true
fi

log "==== 检查结束 status=${MSG} 使用率=${AFTER}% ===="
exit 0

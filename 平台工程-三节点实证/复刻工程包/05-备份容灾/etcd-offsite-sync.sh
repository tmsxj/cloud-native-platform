#!/bin/bash
# ========================================================================
# 【可复刻工程包 · 05-备份容灾】etcd-offsite-sync.sh
# 用途：etcd 快照异地同步 m1→h1（timer 每日 02:30，集群内 CronJob 02:00 先生成快照）。
# 执行位置：m1，root。
# 前置条件：备份专用 SSH 密钥；h1:/data/etcd-backups 存在。
# 验证：日志末尾"校验一致，异地备份有效"；远端保留 7 份。
# ⚠️ 坑：只同步 etcd-snapshot-*.db，远端多余文件不删——避免误删其他备份。
# ========================================================================
# etcd 快照异地同步：m1 本地快照 -> h1:/data/etcd-backups
# 由 etcd-offsite-sync.timer 每日 02:30 触发（集群内 CronJob 02:00 先生成快照）
set -euo pipefail

SRC=/var/lib/etcd/snapshots
REMOTE=root@192.168.1.61
RDST=/data/etcd-backups
KEY=/root/.ssh/id_etcd_backup
KEEP=7

log() { echo "[$(date '+%F %T')] $*"; }

log "开始同步 $SRC -> $REMOTE:$RDST"
# 只同步快照文件；远端多余的其他文件不删
rsync -az --include='etcd-snapshot-*.db' --exclude='*' \
  -e "ssh -i $KEY -o StrictHostKeyChecking=no -o BatchMode=yes -o ConnectTimeout=8" \
  "$SRC/" "$REMOTE:$RDST/"

log "远端滚动保留 $KEEP 份"
ssh -i $KEY -o BatchMode=yes -o ConnectTimeout=8 root@192.168.1.61 \
  "cd $RDST && ls -1t etcd-snapshot-*.db 2>/dev/null | tail -n +$((KEEP+1)) | xargs -r rm -f; echo -n '远端现有份数: '; ls -1 etcd-snapshot-*.db 2>/dev/null | wc -l"

# 校验：最新一份的 md5 两地一致
LATEST=$(ls -1t "$SRC"/etcd-snapshot-*.db 2>/dev/null | head -1)
if [ -n "$LATEST" ]; then
  N=$(basename "$LATEST")
  M1=$(md5sum "$LATEST" | awk '{print $1}')
  MH=$(ssh -i $KEY -o BatchMode=yes -o ConnectTimeout=8 root@192.168.1.61 "md5sum $RDST/$N 2>/dev/null | awk '{print \$1}'")
  log "最新快照 $N"
  log "  m1 md5 = $M1"
  log "  h1 md5 = $MH"
  if [ "$M1" = "$MH" ] && [ -n "$MH" ]; then
    log "校验一致，异地备份有效"
  else
    log "ERROR 校验不一致！"
    exit 1
  fi
fi
log "完成"

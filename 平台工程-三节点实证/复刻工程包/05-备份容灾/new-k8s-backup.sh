#!/bin/bash
# ========================================================================
# 【可复刻工程包 · 05-备份容灾】new-k8s-backup.sh
# 用途：Layer1 备份 h1→w2。只备份"丢了重建不出来"的数据（GitLab 仓库/配置、Grafana 看板、Harbor 元数据与密钥、Sealed Secrets 私钥），rsync --link-dest 硬链接快照保留 7 份。
# 执行位置：h1，root（cron 03:30）。
# 前置条件：SSH 备份密钥；w2 备份目录；飞书通知配置 /etc/k8s-backup/feishu.env。
# 验证：看 /var/log/k8s-backup.log + w2 上 MANIFEST.txt；失败时 latest 指针不动。
# ⚠️ 坑：PG 目录不能裸 rsync（必须 --exclude=postgresql/ + pg_dump）；Grafana 裸 grafana.db 撕裂，只认 02:40 CronJob 的 Online Backup 一致性快照。
# ========================================================================
###############################################################################
# K8s 集群核心数据备份 —— Layer 1: h1 -> w2
#
# 设计原则：只备份"丢了就重建不出来"的数据，而不是备份所有数据。
#
# 备份对象（约 1.2G）：
#   1. GitLab 仓库数据    —— GitOps 的 source of truth（ArgoCD 同步源）
#   2. GitLab 配置
#   3. Grafana 看板库      —— 所有自建 dashboard
#   4. Harbor PostgreSQL   —— 项目/仓库/tag/扫描结果元数据
#   5. Harbor 密钥与配置    —— 少了它 Harbor 起不来
#
# 明确不备份（可重建，故不占备份空间）：
#   - /data/registry 33G   镜像 blob，上游镜像可重拉，自建镜像由 save-images.sh 单独归档
#   - /data/containerd、/data/docker、trivy 缓存
#   - Prometheus / Loki / GitLab logs  历史数据，低价值
#
# 策略：rsync --link-dest 硬链接快照，未变化文件不占额外空间，保留 7 份
###############################################################################
set -uo pipefail

TS=$(date +%Y%m%d_%H%M%S)
DATE_TAG=$(date +%Y%m%d)

DEST="tmsxj@192.168.1.53"
BASE="/data/k8s-backup/h1-data"
SNAP="$BASE/$DATE_TAG"
KEY="/root/.ssh/id_backup"
KEEP=7
LOG="/var/log/k8s-backup.log"
STATUS_DIR="/var/lib/k8s-backup"
STATUS="$STATUS_DIR/status.json"
LOCK="/var/lock/k8s-backup.lock"
CONF="/etc/k8s-backup/feishu.env"

mkdir -p "$STATUS_DIR" 2>/dev/null

log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }

SSH_OPTS="-i $KEY -o StrictHostKeyChecking=no -o BatchMode=yes -o ConnectTimeout=10"

# ---------------------------------------------------------------- 飞书通知
notify() {
  local level="$1" title="$2" body="$3"
  [ -f "$CONF" ] || return 0
  # shellcheck disable=SC1090
  . "$CONF" 2>/dev/null || return 0
  [ -n "${FEISHU_WEBHOOK:-}" ] || return 0

  local ts color
  ts=$(date +%s)
  case "$level" in
    error) color="red" ;;
    warn)  color="orange" ;;
    *)     color="green" ;;
  esac
  local sign
  sign=$(printf '' | openssl dgst -sha256 -hmac "$(printf '%s\n%s' "$ts" "$FEISHU_SECRET")" -binary | base64)

  local payload
  payload=$(cat <<EOF
{"timestamp":"$ts","sign":"$sign","msg_type":"interactive","card":{
"config":{"wide_screen_mode":true},
"header":{"template":"$color","title":{"tag":"plain_text","content":"$title"}},
"elements":[{"tag":"div","text":{"tag":"lark_md","content":"$body"}}]}}
EOF
)
  curl -s -m 15 -X POST -H 'Content-Type: application/json' \
       -d "$payload" "$FEISHU_WEBHOOK" >/dev/null 2>&1 || log "飞书通知发送失败"
}

# ---------------------------------------------------------------- 互斥锁
exec 9>"$LOCK"
if ! flock -n 9; then
  log "已有备份进程在运行，本次跳过"
  exit 0
fi

START=$(date +%s)
FAILED=0
FAIL_ITEMS=""
log "==== 备份开始 $TS ===="

# ---------------------------------------------------------------- 连通性
if ! ssh $SSH_OPTS "$DEST" "mkdir -p $SNAP/harbor" 2>>"$LOG"; then
  log "FATAL: 无法连接备份目标 $DEST"
  notify error "❌ 集群备份失败" "**时间**：$(date '+%F %T')
**原因**：无法连接 w2 (192.168.1.53)
**影响**：本次备份未执行，请检查 w2 状态与网络"
  exit 1
fi

# 硬链接基准：上一次成功快照
# 注意：若 latest 已指向当天快照（同日重跑），不能再以其为 link-dest，
# 否则 rsync 会因 link-dest 与 dest 同目录而行为异常。
LINKDEST=""
LATEST_TARGET=$(ssh $SSH_OPTS "$DEST" "basename \"\$(readlink -f $BASE/latest 2>/dev/null)\" 2>/dev/null" 2>/dev/null)
if [ -n "${LATEST_TARGET:-}" ] && [ "$LATEST_TARGET" != "latest" ] && [ "$LATEST_TARGET" != "$DATE_TAG" ]; then
  LINKDEST="--link-dest=../latest"
  log "增量基准: latest -> $LATEST_TARGET"
elif [ "$LATEST_TARGET" = "$DATE_TAG" ]; then
  log "同日重跑，本次执行完整传输（不使用硬链接基准）"
else
  log "首次全量备份（无增量基准）"
fi

# --------------------------------------------------- 1. NFS 核心数据
# 注意：gitlab-gitlab-data 内含 PostgreSQL 数据目录（postgresql/data + pg_wal），
# 在线裸拷贝 WAL 会得到不一致状态，恢复时 PG 可能崩溃。因此排除之，
# 改由第 2 步用 pg_dump 做一致性逻辑导出。
for item in gitlab-gitlab-data gitlab-gitlab-config monitoring-grafana; do
  EXTRA_EXCLUDE=""
  [ "$item" = "gitlab-gitlab-data" ] && EXTRA_EXCLUDE="--exclude=/postgresql/"
  # Grafana 的 grafana.db 是活跃 SQLite，在线裸拷可能撕裂。改由集群内 CronJob
  # grafana-db-snapshot（02:40）用 SQLite Online Backup API 产出 snapshots/*.db，
  # 这里只同步一致性快照，不把不可信的裸库带进备份。
  [ "$item" = "monitoring-grafana" ] && \
    EXTRA_EXCLUDE="--exclude=/grafana.db --exclude=/grafana.db-journal --exclude=/grafana.db-wal"
  log "同步 /srv/nfs-k8s/$item ..."
  if rsync -aHAX --numeric-ids --no-owner --no-group --delete \
       --exclude='*.pid' --exclude='*.sock' --exclude='lost+found' \
       $EXTRA_EXCLUDE \
       $LINKDEST -e "ssh $SSH_OPTS" \
       "/srv/nfs-k8s/$item/" "$DEST:$SNAP/$item/" >>"$LOG" 2>&1; then
    log "  ✓ $item"
  else
    FAILED=$((FAILED + 1)); FAIL_ITEMS="$FAIL_ITEMS $item"
    log "  ✗ $item 同步失败"
  fi
done

# --------------------------------------------------- 1b. 清理遗留裸库
# --exclude 会让 rsync 的 --delete 保护被排除的文件，因此早先逻辑拷进去的
# grafana.db 不会被自动删掉。这里显式清理，确保备份里只有一致性快照，
# 杜绝"误把撕裂副本当有效备份恢复"的可能。
ssh $SSH_OPTS "$DEST" \
  "rm -f $SNAP/monitoring-grafana/grafana.db \
         $SNAP/monitoring-grafana/grafana.db-journal \
         $SNAP/monitoring-grafana/grafana.db-wal" 2>/dev/null

# --------------------------------------------------- 2. GitLab PostgreSQL
# GitLab 的 PG 使用 peer 认证且只监听 unix socket，必须在 Pod 内经 kubectl exec 导出。
export KUBECONFIG=/etc/k8s-backup/kubeconfig
KUBECTL=/usr/local/bin/kubectl
GL_FILE="gitlab/gitlab-pg-$TS.sql.gz"

log "导出 GitLab PostgreSQL（一致性快照）..."
ssh $SSH_OPTS "$DEST" "mkdir -p $SNAP/gitlab $SNAP/monitoring" 2>/dev/null

GL_POD=$($KUBECTL get pods -n gitlab -o name 2>/dev/null | grep -E '^pod/gitlab-[a-z0-9]+-[a-z0-9]+$' | head -1)
if [ -z "${GL_POD:-}" ]; then
  FAILED=$((FAILED + 1)); FAIL_ITEMS="$FAIL_ITEMS gitlab-pg"
  log "  ✗ 未找到 GitLab Pod，跳过数据库导出"
elif $KUBECTL exec -n gitlab "$GL_POD" -- \
      su gitlab-psql -s /bin/bash -c \
      "PGHOST=/var/opt/gitlab/postgresql /opt/gitlab/embedded/bin/pg_dump gitlabhq_production" \
      2>>"$LOG" | gzip -6 \
   | ssh $SSH_OPTS "$DEST" "cat > $SNAP/$GL_FILE" 2>>"$LOG"; then
  GLSIZE=$(ssh $SSH_OPTS "$DEST" "stat -c%s $SNAP/$GL_FILE 2>/dev/null || echo 0")
  if [ "${GLSIZE:-0}" -gt 50000 ]; then
    log "  ✓ GitLab PG 导出 ${GLSIZE} 字节"
  else
    FAILED=$((FAILED + 1)); FAIL_ITEMS="$FAIL_ITEMS gitlab-pg"
    log "  ✗ GitLab PG 体积异常（${GLSIZE} 字节），疑似导出失败"
  fi
else
  FAILED=$((FAILED + 1)); FAIL_ITEMS="$FAIL_ITEMS gitlab-pg"
  log "  ✗ GitLab PG 导出失败"
fi

# --------------------------------------------------- 3. Grafana 数据库校验
# 裸 grafana.db 已在第 1 步排除。这里的权威副本是集群内 CronJob
# （grafana-db-snapshot，02:40 跑）用 SQLite Online Backup API 产出的一致性快照，
# 产出时已自证 PRAGMA integrity_check = ok 并写同名 .ok 标记。
GF_SNAP=$(ssh $SSH_OPTS "$DEST" "ls -1 $SNAP/monitoring-grafana/snapshots/grafana-*.db 2>/dev/null | sort | tail -1" 2>/dev/null)
if [ -n "${GF_SNAP:-}" ]; then
  GFSIZE=$(ssh $SSH_OPTS "$DEST" "stat -c%s '$GF_SNAP' 2>/dev/null || echo 0")
  GFOK=$(ssh $SSH_OPTS "$DEST" "cat '$GF_SNAP.ok' 2>/dev/null" 2>/dev/null)
  if [ "${GFSIZE:-0}" -gt 100000 ] && [ -n "${GFOK:-}" ]; then
    log "  ✓ Grafana 一致性快照 $(basename "$GF_SNAP") ${GFSIZE} 字节（$GFOK）"
  else
    FAILED=$((FAILED + 1)); FAIL_ITEMS="$FAIL_ITEMS grafana-db"
    log "  ✗ Grafana 快照异常（${GFSIZE} 字节 / 标记：${GFOK:-缺失}）"
  fi
else
  # 没有一致性快照就视为失败：宁可报警，也不要悄悄回退成"裸库撕裂副本"
  FAILED=$((FAILED + 1)); FAIL_ITEMS="$FAIL_ITEMS grafana-db"
  log "  ✗ 未找到 Grafana 一致性快照（检查 monitoring/grafana-db-snapshot CronJob）"
fi

# --------------------------------------------------- 4. Harbor PostgreSQL
log "导出 Harbor PostgreSQL ..."
PGDUMP_REL="harbor/harbor-pg-$TS.sql.gz"
if docker exec harbor-db pg_dumpall -U postgres 2>>"$LOG" | gzip -6 \
   | ssh $SSH_OPTS "$DEST" "cat > $SNAP/$PGDUMP_REL" 2>>"$LOG"; then
  PGSIZE=$(ssh $SSH_OPTS "$DEST" "stat -c%s $SNAP/$PGDUMP_REL 2>/dev/null || echo 0")
  if [ "${PGSIZE:-0}" -gt 200000 ]; then
    log "  ✓ Harbor PG 导出 ${PGSIZE} 字节"
  else
    FAILED=$((FAILED + 1)); FAIL_ITEMS="$FAIL_ITEMS harbor-pg"
    log "  ✗ Harbor PG 导出异常（${PGSIZE} 字节）"
  fi
else
  FAILED=$((FAILED + 1)); FAIL_ITEMS="$FAIL_ITEMS harbor-pg"
  log "  ✗ Harbor PG 导出失败"
fi

# --------------------------------------------------- 3. Harbor 配置与密钥
log "打包 Harbor 配置与密钥 ..."
TARBALL="/tmp/harbor-conf-$TS.tar.gz"
if tar -czf "$TARBALL" -C /data secret -C /data/harbor harbor.yml docker-compose.yml common 2>>"$LOG" \
   && scp -q -i "$KEY" -o StrictHostKeyChecking=no "$TARBALL" "$DEST:$SNAP/harbor/harbor-conf-$TS.tar.gz" 2>>"$LOG"; then
  log "  ✓ Harbor 配置与密钥"
  rm -f "$TARBALL"
else
  FAILED=$((FAILED + 1)); FAIL_ITEMS="$FAIL_ITEMS harbor-conf"
  log "  ✗ Harbor 配置打包失败"
  rm -f "$TARBALL"
fi

# --------------------------------------------------- 3c. Sealed Secrets 私钥
# 集群所有 SealedSecret 的唯一解密私钥。丢失 = 全部密文永久无法解出
# （controller 会重新生成新密钥，但旧 SealedSecret 里的密文只有旧私钥能解）。
# 刻意不做 --delete：密钥轮换时旧私钥必须保留，才能解历史 SealedSecret。
log "备份 Sealed Secrets 私钥 ..."
if [ -d /etc/sealed-secrets ] && [ -n "$(ls -A /etc/sealed-secrets 2>/dev/null)" ]; then
  if ssh $SSH_OPTS "$DEST" "mkdir -p $SNAP/sealed-secrets" 2>>"$LOG" \
     && rsync -a -e "ssh $SSH_OPTS" /etc/sealed-secrets/ "$DEST:$SNAP/sealed-secrets/" >>"$LOG" 2>&1 \
     && ssh $SSH_OPTS "$DEST" "chmod 700 $SNAP/sealed-secrets; chmod 600 $SNAP/sealed-secrets/* 2>/dev/null; true"; then
    KEYN=$(ssh $SSH_OPTS "$DEST" "ls -1 $SNAP/sealed-secrets/*.yaml 2>/dev/null | wc -l")
    if [ "${KEYN:-0}" -ge 1 ]; then
      log "  ✓ Sealed Secrets 私钥（${KEYN} 个）"
    else
      FAILED=$((FAILED + 1)); FAIL_ITEMS="$FAIL_ITEMS sealing-key"
      log "  ✗ Sealed Secrets 私钥未落到备份"
    fi
  else
    FAILED=$((FAILED + 1)); FAIL_ITEMS="$FAIL_ITEMS sealing-key"
    log "  ✗ Sealed Secrets 私钥传输失败"
  fi
else
  FAILED=$((FAILED + 1)); FAIL_ITEMS="$FAIL_ITEMS sealing-key"
  log "  ✗ /etc/sealed-secrets 不存在或为空（集群重建后私钥将无法恢复）"
fi

# --------------------------------------------------- 4. 生成清单并校验
log "生成备份清单 ..."
MANIFEST=$(ssh $SSH_OPTS "$DEST" "cd $SNAP && du -sh . 2>/dev/null | cut -f1; find . -type f | wc -l" 2>/dev/null)
SIZE=$(echo "$MANIFEST" | sed -n 1p)
FCOUNT=$(echo "$MANIFEST" | sed -n 2p)
log "备份总量: ${SIZE:-?} / 文件数: ${FCOUNT:-?}"

{
  echo "snapshot: $DATE_TAG"
  echo "created:  $TS"
  echo "size:     ${SIZE:-unknown}"
  echo "files:    ${FCOUNT:-unknown}"
  echo "failed:   $FAILED"
  echo "items:   $FAIL_ITEMS"
} > /tmp/manifest-$TS.txt
scp -q -i "$KEY" -o StrictHostKeyChecking=no /tmp/manifest-$TS.txt "$DEST:$SNAP/MANIFEST.txt" 2>/dev/null
rm -f /tmp/manifest-$TS.txt

# --------------------------------------------------- 5. 仅在有失败时阻断 latest
if [ "$FAILED" -eq 0 ]; then
  ssh $SSH_OPTS "$DEST" "cd $BASE && ln -sfn $DATE_TAG latest" 2>/dev/null
  log "latest -> $DATE_TAG"
else
  log "存在失败项，latest 指针保持不变（保护上一次可用快照）"
fi

# --------------------------------------------------- 6. 滚动清理
REMOVED=$(ssh $SSH_OPTS "$DEST" "cd $BASE && ls -1d 20[0-9][0-9][0-9][0-9][0-9][0-9] 2>/dev/null | sort | head -n -$KEEP | xargs -r rm -rf; ls -1d 20[0-9][0-9][0-9][0-9][0-9][0-9] 2>/dev/null | wc -l" 2>/dev/null)
log "清理完成，当前保留快照数: ${REMOVED:-?}"

# --------------------------------------------------- 7. 状态与通知
DUR=$(( $(date +%s) - START ))
STATUS_STR="success"
[ "$FAILED" -gt 0 ] && STATUS_STR="partial"

cat > "$STATUS" <<EOF
{"ts":"$TS","status":"$STATUS_STR","failed_count":$FAILED,"failed_items":"${FAIL_ITEMS# }","duration_s":$DUR,"size":"${SIZE:-unknown}","files":"${FCOUNT:-unknown}","kept":${REMOVED:-0}}
EOF
log "==== 备份结束 status=$STATUS_STR 耗时=${DUR}s ===="

# --------------------------------------------------- 8. 暴露 Prometheus 指标
# 推送到 w2 的 node-exporter textfile 目录，供告警规则消费。
# 采用 .tmp + mv 原子写，避免 node-exporter 读到半个文件。
NOW_EPOCH=$(date +%s)
if [ "$FAILED" -eq 0 ]; then
  LAST_SUCCESS=$NOW_EPOCH
  echo "$NOW_EPOCH" > /var/lib/k8s-backup/last_success 2>/dev/null
else
  LAST_SUCCESS=$(cat /var/lib/k8s-backup/last_success 2>/dev/null || echo 0)
fi

PROM_PAYLOAD=$(cat <<EOF
# HELP k8s_backup_status 备份任务状态 1=成功 0=失败
# TYPE k8s_backup_status gauge
k8s_backup_status{layer="local"} $([ "$FAILED" -eq 0 ] && echo 1 || echo 0)
# HELP k8s_backup_last_run_timestamp_seconds 最近一次执行时间
# TYPE k8s_backup_last_run_timestamp_seconds gauge
k8s_backup_last_run_timestamp_seconds{layer="local"} $NOW_EPOCH
# HELP k8s_backup_last_success_timestamp_seconds 最近一次成功时间
# TYPE k8s_backup_last_success_timestamp_seconds gauge
k8s_backup_last_success_timestamp_seconds{layer="local"} $LAST_SUCCESS
# HELP k8s_backup_duration_seconds 本次执行耗时
# TYPE k8s_backup_duration_seconds gauge
k8s_backup_duration_seconds{layer="local"} $DUR
# HELP k8s_backup_failed_items 本次失败项数量
# TYPE k8s_backup_failed_items gauge
k8s_backup_failed_items{layer="local"} $FAILED
# HELP k8s_backup_snapshots_kept 保留快照份数
# TYPE k8s_backup_snapshots_kept gauge
k8s_backup_snapshots_kept{layer="local"} ${REMOVED:-0}
EOF
)

printf '%s\n' "$PROM_PAYLOAD" | ssh $SSH_OPTS "$DEST" \
  "cat > /var/lib/node-exporter/textfile/k8s-backup-local.prom.tmp && \
   mv /var/lib/node-exporter/textfile/k8s-backup-local.prom.tmp /var/lib/node-exporter/textfile/k8s-backup-local.prom" \
  2>>"$LOG" || log "指标推送失败（不影响备份结果）"

if [ "$FAILED" -eq 0 ]; then
  notify info "✅ 集群备份完成" "**时间**：$(date '+%F %T')
**数据量**：${SIZE:-?}（${FCOUNT:-?} 个文件）
**耗时**：${DUR}s
**保留**：${REMOVED:-?} 份快照
**位置**：w2:/data/k8s-backup/h1-data/$DATE_TAG"
else
  notify error "⚠️ 集群备份部分失败" "**时间**：$(date '+%F %T')
**失败项**：${FAIL_ITEMS}
**成功部分**：${SIZE:-?}
**耗时**：${DUR}s
**说明**：latest 指针未更新，上一次可用快照仍保留"
fi

exit $([ "$FAILED" -eq 0 ] && echo 0 || echo 2)

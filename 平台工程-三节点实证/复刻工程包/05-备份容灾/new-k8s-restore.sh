#!/bin/bash
# ========================================================================
# 【可复刻工程包 · 05-备份容灾】new-k8s-restore.sh
# 用途：恢复脚本。默认 dry-run（只打印命令），必须显式 --apply 才真执行；支持 --source ns 从异地恢复。
# 执行位置：h1，root。
# 前置条件：确认快照存在（--list）；人必须在环。
# 验证：dry-run 逐行核对后再 --apply；每类恢复后按脚本内"验证要点"确认。
# ⚠️ 铁律：恢复顺序 GitLab→Harbor→Grafana→Sealed Secrets；Sealed Secrets 私钥必须先灌回再重建，否则 Git 里全部密文永久不可解。
# ========================================================================
###############################################################################
# K8s 集群核心数据恢复脚本
#
# 设计原则：默认 dry-run（只打印将执行的命令），必须显式 --apply 才真正操作。
# 恢复是不可逆的高风险动作，人必须在环。
#
# 用法：
#   ./k8s-restore.sh --what gitlab            # 查看 GitLab 恢复步骤（不执行）
#   ./k8s-restore.sh --what gitlab --apply    # 真正执行
#   ./k8s-restore.sh --source ns --what all   # 从异地 NS 恢复全部
#   ./k8s-restore.sh --list                   # 列出可用快照
#
# 恢复顺序建议（全量重建场景）：
#   1. 先恢复 GitLab（ArgoCD 的 source of truth）
#   2. 再恢复 Harbor（镜像仓库）
#   3. 最后 Grafana（观测）
#   etcd 恢复见 _集群开关机_20261122/etcd_restore_drill.sh
###############################################################################
set -uo pipefail

WHAT=""
SOURCE="w2"          # w2 | ns
SNAPSHOT="latest"
APPLY=0
LIST=0

W2_BASE="/data/k8s-backup/h1-data"
W2_HOST="tmsxj@192.168.1.53"
SSH_KEY="${SSH_KEY:-/root/.ssh/id_backup}"     # h1 上的备份专用密钥
W2_SSH="ssh -q -i $SSH_KEY -o StrictHostKeyChecking=no $W2_HOST"
NS_HOST="ubuntu@<异地带外节点公网IP>"
NS_PORT=22022
NS_BASE="/data/k8s-backup/h1-data"
NS_SSH="ssh -q -p $NS_PORT $NS_HOST"

GREEN=$'\033[32m'; RED=$'\033[31m'; YELLOW=$'\033[33m'; CYAN=$'\033[36m'; NC=$'\033[0m'

usage() {
  sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

while [ $# -gt 0 ]; do
  case "$1" in
    --what)     WHAT="$2"; shift 2 ;;
    --source)   SOURCE="$2"; shift 2 ;;
    --snapshot) SNAPSHOT="$2"; shift 2 ;;
    --apply)    APPLY=1; shift ;;
    --list)     LIST=1; shift ;;
    -h|--help)  usage ;;
    *) echo "未知参数: $1"; usage ;;
  esac
done

# ---------------------------------------------------------------- 获取源路径
if [ "$SOURCE" = "ns" ]; then
  SRC_BASE="$NS_BASE"
  SRC_PREFIX="$NS_SSH"
else
  SRC_BASE="$W2_BASE"
  SRC_PREFIX="$W2_SSH"
fi

run_src() {
  if [ -n "$SRC_PREFIX" ]; then
    $SRC_PREFIX "$1"
  else
    bash -c "$1"
  fi
}

if [ "$LIST" -eq 1 ]; then
  echo "${CYAN}可用快照（source=$SOURCE）：${NC}"
  run_src "ls -1d $SRC_BASE/20* 2>/dev/null | sort"
  echo
  echo "当前 latest 指向：$(run_src "basename \"\$(readlink -f $SRC_BASE/latest 2>/dev/null)\" 2>/dev/null")"
  exit 0
fi

[ -z "$WHAT" ] && { echo "必须指定 --what gitlab|grafana|harbor|all（或 --list 查看快照）"; exit 1; }

SNAPDIR="$SRC_BASE/$SNAPSHOT"
if ! run_src "test -d $SNAPDIR" 2>/dev/null; then
  echo "${RED}快照不存在: $SNAPDIR${NC}"
  echo "用 --list 查看可用快照"
  exit 1
fi

echo "${YELLOW}========================================${NC}"
echo "${YELLOW} 恢复配置${NC}"
echo "${YELLOW}========================================${NC}"
echo "  数据源     : $SOURCE ($SNAPDIR)"
echo "  快照       : $SNAPSHOT"
echo "  恢复对象   : $WHAT"
echo "  执行模式   : $([ "$APPLY" -eq 1 ] && echo "${RED}真实执行${NC}" || echo "dry-run（仅打印）")"
echo

step() { echo "${CYAN}▶ $*${NC}"; }
cmd()  {
  echo "    ${GREEN}\$ $*${NC}"
  if [ "$APPLY" -eq 1 ]; then
    bash -c "$*"
  fi
}

# ---------------------------------------------------------------- GitLab
restore_gitlab() {
  echo "${YELLOW}--- GitLab 恢复 ---${NC}"
  echo "原理：GitLab 服务器数据 = 仓库文件(git-data) + PostgreSQL 元数据"
  echo "     仓库文件文件级安全（bare repo 静态），元数据必须用 pg_dump 恢复"
  echo

  step "1/4 停止 GitLab（避免恢复期间写入）"
  cmd "kubectl -n gitlab scale deploy gitlab --replicas=0"
  cmd "kubectl -n gitlab wait --for=delete pod -l app=gitlab --timeout=180s"

  step "2/4 恢复仓库数据到 NFS（h1:/srv/nfs-k8s/gitlab-gitlab-data）"
  echo "    ${YELLOW}注意：目标目录会被覆盖，先确认已有备份${NC}"
  if [ "$SOURCE" = "ns" ]; then
    cmd "rsync -aHAX --delete -e \"ssh -p $NS_PORT\" $NS_HOST:$SNAPDIR/gitlab-gitlab-data/ /srv/nfs-k8s/gitlab-gitlab-data/"
  else
    cmd "rsync -aHAX --delete -e \"ssh -q -i $SSH_KEY\" tmsxj@192.168.1.53:$SNAPDIR/gitlab-gitlab-data/ /srv/nfs-k8s/gitlab-gitlab-data/"
  fi

  step "3/4 启动 GitLab 并等待就绪"
  cmd "kubectl -n gitlab scale deploy gitlab --replicas=1"
  cmd "kubectl -n gitlab wait --for=condition=ready pod -l app=gitlab --timeout=900s"

  step "4/4 恢复 PostgreSQL 元数据"
  echo "    ${YELLOW}顺序关键：必须等 GitLab 完成首次初始化（PG 已建库）后再导入${NC}"
  GL_POD_HINT='GL_POD=$(kubectl -n gitlab get pods -o name | grep -E "^pod/gitlab-[a-z0-9]+-[a-z0-9]+$" | head -1)'
  cmd "$GL_POD_HINT"
  if [ "$SOURCE" = "ns" ]; then
    cmd "$NS_SSH 'zcat $SNAPDIR/gitlab/gitlab-pg-*.sql.gz' | kubectl -n gitlab exec -i \$GL_POD -- /opt/gitlab/bin/gitlab-psql -d gitlabhq_production"
  else
    cmd "$W2_SSH 'zcat $SNAPDIR/gitlab/gitlab-pg-*.sql.gz' | kubectl -n gitlab exec -i \$GL_POD -- /opt/gitlab/bin/gitlab-psql -d gitlabhq_production"
  fi
  cmd "kubectl -n gitlab exec \$GL_POD -- /opt/gitlab/bin/gitlab-psql -tAc 'select count(*) from projects'"

  echo
  echo "${YELLOW}验证要点：${NC}"
  echo "  - 项目数应与备份时一致（备份时为 1）"
  echo "  - 登录 GitLab 能看到仓库与 CI 变量解密正常（依赖 gitlab-secrets.json，已在 gitlab-gitlab-config 中）"
  echo "  - ArgoCD 应能重新拉取 gitops-demo 仓库"
}

# ---------------------------------------------------------------- Grafana
restore_grafana() {
  echo "${YELLOW}--- Grafana 恢复 ---${NC}"
  step "1/4 停止 Grafana"
  cmd "kubectl -n monitoring scale deploy grafana --replicas=0"

  step "2/4 回灌目录（插件/看板等）"
  if [ "$SOURCE" = "ns" ]; then
    cmd "$NS_SSH 'tar -C $SNAPDIR/monitoring-grafana -cf - .' | tar -C /srv/nfs-k8s/monitoring-grafana -xf -"
  else
    cmd "$W2_SSH 'tar -C $SNAPDIR/monitoring-grafana -cf - .' | tar -C /srv/nfs-k8s/monitoring-grafana -xf -"
  fi
  cmd "chown -R 472:472 /srv/nfs-k8s/monitoring-grafana"

  # 备份里不再存裸 grafana.db（已排除），权威副本是 snapshots/ 下由 SQLite
  # Online Backup API 产出、且自证 integrity_check=ok 的一致性快照。
  step "3/4 用一致性快照落成 grafana.db"
  cmd 'S=$(ls -1 /srv/nfs-k8s/monitoring-grafana/snapshots/grafana-*.db 2>/dev/null | sort | tail -1); if [ -z "$S" ]; then if [ -f /srv/nfs-k8s/monitoring-grafana/grafana.db ]; then echo "WARN: 该快照内无一致性副本（2026-11-23 前的旧快照），回退用裸 grafana.db，可能撕裂"; exit 0; fi; echo "FAIL: 备份里既无快照也无 grafana.db"; exit 1; fi; cp -f "$S" /srv/nfs-k8s/monitoring-grafana/grafana.db; chown 472:472 /srv/nfs-k8s/monitoring-grafana/grafana.db; echo "已用 $(basename "$S") 作为 grafana.db"'

  step "4/4 启动并验证"
  cmd "kubectl -n monitoring scale deploy grafana --replicas=1"
  cmd "kubectl -n monitoring wait --for=condition=ready pod -l app=grafana --timeout=300s"

  echo
  echo "${YELLOW}验证要点：${NC}"
  echo "  - 登录 Grafana 确认 3 个看板（k8s-cluster-overview / k8s-logs / k8s-traces）都在"
  echo "  - 数据源三向关联（Prometheus/Loki/Tempo）仍有效"
  echo "  - 若看板缺失，可从快照旁的 .ok 文件看当时 dashboards 计数"
}

# ---------------------------------------------------------------- Harbor
restore_harbor() {
  echo "${YELLOW}--- Harbor 恢复 ---${NC}"
  echo "原理：Harbor = registry 镜像 blob(33G，可重新推送/拉取) + PostgreSQL 元数据 + 密钥"
  echo "     恢复关键是元数据与密钥；镜像 blob 若未备份则需重新构建推送"
  echo

  step "1/4 停止 Harbor 服务"
  cmd "docker compose -f /data/harbor/docker-compose.yml down"

  step "2/4 恢复配置与密钥（缺 secretkey 会导致已存密码无法解密）"
  if [ "$SOURCE" = "ns" ]; then
    cmd "$NS_SSH 'cat $SNAPDIR/harbor/harbor-conf-*.tar.gz' | tar -xzf - -C /"
  else
    cmd "$W2_SSH 'cat $SNAPDIR/harbor/harbor-conf-*.tar.gz' | tar -xzf - -C /"
  fi

  step "3/4 启动 Harbor 并恢复数据库"
  cmd "docker compose -f /data/harbor/docker-compose.yml up -d"
  cmd "sleep 60   # 等 PG 就绪"
  if [ "$SOURCE" = "ns" ]; then
    cmd "$NS_SSH 'zcat $SNAPDIR/harbor/harbor-pg-*.sql.gz' | docker exec -i harbor-db psql -U postgres"
  else
    cmd "$W2_SSH 'zcat $SNAPDIR/harbor/harbor-pg-*.sql.gz' | docker exec -i harbor-db psql -U postgres"
  fi
  cmd "docker restart nginx harbor-core   # 重启使连接重建"

  step "4/4 验证"
  cmd "docker ps --format '{{.Names}}\t{{.Status}}' | grep harbor"
  cmd "curl -s -o /dev/null -w '%{http_code}' http://192.168.1.61/api/v2.0/health"

  echo
  echo "${YELLOW}验证要点：${NC}"
  echo "  - 9 个 Harbor 容器全部 healthy"
  echo "  - 项目列表与镜像 tag 完整（元数据来自 PG）"
  echo "  - 若 /data/registry 未备份，需重新 docker push 所有自建镜像"
}

# ---------------------------------------------------------------- Sealed Secrets
restore_sealing() {
  echo "${YELLOW}--- Sealed Secrets 私钥恢复 ---${NC}"
  echo "原理：集群内所有 SealedSecret 的密文，只有原私钥能解。"
  echo "     controller 重建时会自动生成新私钥，必须先灌回旧私钥，"
  echo "     否则 Git 里那些 SealedSecret 全部永久不可解（不是暂时，是不可逆）。"
  echo

  step "1/4 取回私钥到本机 /etc/sealed-secrets（供未来重建复用）"
  cmd "mkdir -p /etc/sealed-secrets"
  if [ "$SOURCE" = "ns" ]; then
    cmd "$NS_SSH 'cat $SNAPDIR/sealed-secrets/*.yaml' > /tmp/sealing-key.yaml"
  else
    cmd "$W2_SSH 'cat $SNAPDIR/sealed-secrets/*.yaml' > /tmp/sealing-key.yaml"
  fi
  cmd "install -m 600 /tmp/sealing-key.yaml /etc/sealed-secrets/sealing-key.yaml"
  cmd "rm -f /tmp/sealing-key.yaml"

  step "2/4 灌回集群（label sealedsecrets.bitnami.com/sealed-secrets-key 随清单带出）"
  cmd "kubectl apply -f /etc/sealed-secrets/sealing-key.yaml"

  step "3/4 重启 controller 让它重新扫描密钥"
  cmd "kubectl -n kube-system rollout restart deploy/sealed-secrets-controller"
  cmd "kubectl -n kube-system rollout status deploy/sealed-secrets-controller --timeout=180s"

  step "4/4 列出集群内全部私钥并核对指纹"
  cmd "kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o name"
  cmd "kubectl -n kube-system logs deploy/sealed-secrets-controller --tail=20 | grep -i 'private key'"

  echo
  echo "${YELLOW}验证要点：${NC}"
  echo "  - controller 日志出现 'Found 2 private key(s)'（原来那把 + 重建时新生成那把）"
  echo "  - kubeseal --fetch-cert 的 sha256 指纹应为 2A:E1:16:A9 ... 4D:ED（原证书）"
  echo "  - 任取一个 SealedSecret 看 status.conditions → 应为 True（解密成功）"
}

case "$WHAT" in
  gitlab)  restore_gitlab ;;
  grafana) restore_grafana ;;
  harbor)  restore_harbor ;;
  sealing) restore_sealing ;;
  all)
    restore_gitlab
    echo; echo
    restore_grafana
    echo; echo
    restore_harbor
    echo; echo
    restore_sealing
    ;;
  *) echo "未知恢复对象: $WHAT（可选 gitlab|grafana|harbor|sealing|all）"; exit 1 ;;
esac

echo
if [ "$APPLY" -eq 0 ]; then
  echo "${YELLOW}以上为 dry-run 输出。确认无误后追加 --apply 执行。${NC}"
else
  echo "${GREEN}恢复流程执行完毕，请按上面的验证要点逐项确认。${NC}"
fi

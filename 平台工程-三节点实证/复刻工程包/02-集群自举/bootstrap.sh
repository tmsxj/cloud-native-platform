#!/usr/bin/env bash
# ========================================================================
# 【可复刻工程包 · 02-集群自举】bootstrap.sh
# 用途：空集群 → 完整平台层的总装机脚本。6 步：命名空间→CRD→集群级资源→ArgoCD 本体→仓库凭据→app-of-apps 根应用。
# 执行位置：有 cluster-admin 的 kubeconfig 所在机器（本机 Git Bash 或 m1）。
# 前置条件：GIT_TOKEN 环境变量=GitLab 只读 PAT；Harbor 与 GitLab 在集群内可达。
# 验证：kubectl -n argocd get app 出现平台子应用并逐步 Synced/Healthy。
# ⚠️ 铁律：ArgoCD 不能管自己的安装（会自杀式中断），所以第 4 步必须由脚本 apply。
# ========================================================================
# ============================================================================
# cluster-bootstrap / bootstrap.sh
#   空集群 → 完整平台层。幂等，可重复执行。
#
#   用法：
#     export GIT_TOKEN=<只读 PAT>
#     ./bootstrap.sh              # 全流程
#     ./bootstrap.sh prereq       # 只跑 1-3 步（命名空间/CRD/集群级资源）
#     ./bootstrap.sh argocd       # 只跑 4-6 步（ArgoCD 本体 + root app）
#
#   前置条件：
#     - kubeconfig 已指向目标集群，且拥有 cluster-admin
#     - Harbor（192.168.1.61）可达，containerd 已配置镜像加速
#     - GitLab（gitlab.gitlab.svc.cluster.local）可达
# ============================================================================
set -euo pipefail

cd "$(dirname "$0")"

GIT_URL="${GIT_URL:-http://gitlab.gitlab.svc.cluster.local/root/cluster-bootstrap.git}"
GIT_USER="${GIT_USER:-argo-bot}"
ARGOCD_VER="v3.3.4"
MODE="${1:-all}"

info() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[warn] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[fail] %s\033[0m\n' "$*" >&2; exit 1; }

need_kubectl() {
  command -v kubectl >/dev/null 2>&1 || die "找不到 kubectl"
  kubectl cluster-info >/dev/null 2>&1 || die "kubeconfig 不可用"
}

# ---------------------------------------------------------------------------
# 1. 命名空间
# ---------------------------------------------------------------------------
step_namespaces() {
  info "1/6 创建命名空间"
  kubectl apply -f 00-prereq/namespaces.yaml
}

# ---------------------------------------------------------------------------
# 2. CRD
#    必须 --server-side：Gateway API / ArgoCD 的 CRD schema 巨大，
#    client-side apply 会写 last-applied-configuration 注解，
#    超过 256KB 上限直接报错（本项目踩过的坑）。
# ---------------------------------------------------------------------------
step_crds() {
  info "2/6 安装 CRD（server-side apply）"
  kubectl apply --server-side --force-conflicts -f 00-prereq/crds/ 2>&1 \
    | grep -v "unchanged" || true
  kubectl wait --for condition=Established --timeout=120s \
    crd/gateways.gateway.networking.k8s.io \
    crd/applications.argoproj.io 2>/dev/null || warn "部分 CRD 未就绪，继续"
}

# ---------------------------------------------------------------------------
# 3. 集群级资源（StorageClass / ClusterRole / ClusterRoleBinding）
#    GatewayClass 由 platform-gateway 应用管理，不在这里 apply
# ---------------------------------------------------------------------------
step_cluster_scope() {
  info "3/6 集群级资源"
  kubectl apply -f 00-prereq/storageclasses.yaml
  [ -f 00-prereq/clusterroles.yaml ] && kubectl apply -f 00-prereq/clusterroles.yaml
  [ -f 00-prereq/clusterrolebindings.yaml ] && kubectl apply -f 00-prereq/clusterrolebindings.yaml
  return 0
}

# ---------------------------------------------------------------------------
# 4. ArgoCD 本体
#    鸡生蛋问题：ArgoCD 不能管自己的安装，所以这一步是脚本化的。
#    install/ 清单已把镜像全部指向 Harbor，dex 副本数 0（不启 SSO）。
# ---------------------------------------------------------------------------
step_argocd() {
  info "4/6 安装 ArgoCD ${ARGOCD_VER}"
  kubectl apply --server-side --force-conflicts -n argocd \
    -f argocd/install/argocd-${ARGOCD_VER}.yaml 2>&1 | grep -v "unchanged" || true
  kubectl -n argocd rollout status deploy/argocd-server --timeout=600s
  kubectl -n argocd rollout status deploy/argocd-repo-server --timeout=600s
  kubectl -n argocd rollout status deploy/argocd-applicationset-controller --timeout=600s || true
  kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=600s
}

# ---------------------------------------------------------------------------
# 5. 仓库凭据 + AppProject
# ---------------------------------------------------------------------------
step_repo_creds() {
  : "${GIT_TOKEN:?请先 export GIT_TOKEN=<只读 PAT>}"
  info "5/6 仓库凭据与 AppProject"
  kubectl apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: cluster-bootstrap-repo
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: repository
type: Opaque
stringData:
  type: git
  url: "${GIT_URL}"
  username: "${GIT_USER}"
  password: "${GIT_TOKEN}"
EOF

  kubectl apply -f argocd/projects/platform-project.yaml
}

# ---------------------------------------------------------------------------
# 6. app-of-apps 根应用
# ---------------------------------------------------------------------------
step_root() {
  info "6/6 创建 root Application（app-of-apps）"
  kubectl apply -f argocd/root-app.yaml
  echo
  echo "root 已提交，子应用由 ArgoCD 自行创建。观察："
  echo "  kubectl -n argocd get app -w"
  echo "或等 60s 后执行：  kubectl -n argocd get app"
}

# ---------------------------------------------------------------------------
main() {
  need_kubectl
  case "$MODE" in
    all)    step_namespaces; step_crds; step_cluster_scope; step_argocd; step_repo_creds; step_root ;;
    prereq) step_namespaces; step_crds; step_cluster_scope ;;
    argocd) step_argocd; step_repo_creds; step_root ;;
    *)      die "未知参数: $MODE（可选 all|prereq|argocd）" ;;
  esac

  info "完成"
  cat <<'EOF'

后续（手动，故意不自动化）：
  · 平台组件首次同步完成后，逐个确认健康：
      kubectl -n argocd get app
  · Secret 数据不在 Git，从备份恢复：
      F:/运维/项目管理2026/_数据备份_20261123/k8s-restore.sh --list
  · 观察 24h 无异常后，可把子应用 selfHeal 打开（改 gen_apps.py 后重生成）
EOF
}
main

#!/usr/bin/env bash
# ========================================================================
# 【可复刻工程包 · 03-可观测与告警】silence.sh
# 用途：通过 Alertmanager 容器内的 amtool 管理静默（发版时屏蔽指定 matcher 的告警）。
# 执行位置：任意能 kubectl exec 到 monitoring/deploy/alertmanager 的机器。
# 前置条件：kubectl 可用；MONITORING_NS 默认 monitoring。
# 验证：./silence.sh list 能看到静默；./silence.sh check <matcher> 命中。
# ⚠️ 铁律：绝不静默 severity=heartbeat——那是证明通知链路还活着的 Watchdog。
# ========================================================================
# 发版静默工具 —— 通过 AM 容器内的 amtool 管理 silence
# 只静默指定 matcher 的告警，不影响 Watchdog 心跳和其它服务的告警。
#
# 用法：
#   ./silence.sh start <时长> <备注> <matcher...>
#   ./silence.sh list
#   ./silence.sh expire <silence-id>
#   ./silence.sh check <matcher...>          # 查 matcher 当前是否被静默
#
# 示例：
#   ./silence.sh start 2h "order-api v1.2.3 发版" service_name=order-api
#   ./silence.sh start 30m "全平台维护" 'severity=~(warning|critical)'
#   ./silence.sh list
#   ./silence.sh expire 8f3a1b2c
#   ./silence.sh check service_name=order-api
#
# 注意：
#   - matcher 用 Prometheus 语法：key=value / key=~regex / key!=value
#   - 发版结束务必 expire，或让 --duration 自然到期（默认 1h）
#   - 不要把 severity=heartbeat 静默掉，否则失去告警链路存活信号

set -euo pipefail

KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
export KUBECONFIG
KUBECTL="${KUBECTL:-kubectl}"
NS="${MONITORING_NS:-monitoring}"
AM_POD="${AM_POD:-deploy/alertmanager}"

# amtool 在 AM 容器内，本地不依赖安装
# 容器内 amtool 不会自动发现本地 AM，必须显式指定 URL
AM_URL="${AM_URL:-http://127.0.0.1:9093}"
am() {
  "$KUBECTL" -n "$NS" exec "$AM_POD" -- amtool --alertmanager.url="$AM_URL" "$@"
}

usage() {
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
  exit 1
}

cmd="${1:-}"; shift || true

case "$cmd" in
  start)
    [ $# -ge 3 ] || usage
    duration="$1"; comment="$2"; shift 2
    echo "[silence] 创建：时长=$duration 备注=$comment matcher=$*"
    id=$(am silence add -d "$duration" -a "${USER:-ops}" -c "$comment" "$@" 2>&1 | tail -1)
    echo "[silence] 已创建 ID: $id"
    echo "[silence] 确认当前生效："
    am silence query "$@" 2>/dev/null | head -10 || true
    ;;
  list)
    am silence query -o extended 2>&1 | head -40
    ;;
  expire)
    [ $# -ge 1 ] || usage
    echo "[silence] 删除 $1"
    am silence expire "$1" 2>&1
    ;;
  check)
    [ $# -ge 1 ] || usage
    echo "[silence] 查询 matcher: $*"
    am silence query "$@" 2>&1 | head -10
    ;;
  *)
    usage
    ;;
esac

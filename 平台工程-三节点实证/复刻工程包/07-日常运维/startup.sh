#!/bin/bash
# ========================================================================
# 【可复刻工程包 · 07-日常运维】startup.sh
# 用途：集群开机 + 自愈——启动 4 台 VM → 等 SSH/Harbor/K8s API → NTP 校验 → 修 ErrImagePull → ArgoCD hard refresh → 验收。
# 执行位置：本机 Git Bash。
# 前置条件：VMware Workstation 已装；vmrun/kubectl 路径按本机写死（复刻时改）。
# 验证：末尾输出节点 Ready/Pod 未就绪数/应用健康数。
# ⚠️ 坑：本机 curl 走代理，所有 HTTP 探测必须带 --noproxy '*'，否则误判服务不通。
# ========================================================================
# ============================================================
# 集群开机 + 自愈（本机 Git Bash 运行）
#   bash "F:/运维/项目管理2026/_集群开关机_20261122/startup.sh"
# 流程：启动4台VM -> 等SSH -> 等Harbor healthy -> 修ErrImagePull
#       -> ArgoCD hard refresh -> 验收
# 注意：本机 curl 走代理，所有 HTTP 探测必须带 --noproxy '*'
# ============================================================
set -u
VMRUN="/f/VMware-Workstation/vmrun.exe"
KUBECTL="/c/Users/zjx/bin/kubectl.exe"
VMS=("F:\\VMs\\m1\\m1.vmx" "F:\\VMs\\w1\\w1.vmx" "F:\\VMs\\w2\\w2.vmx" "F:\\VMs\\h1\\h1.vmx")
HOSTS=(m1 w1 w2 h1)
MAXWAIT=600   # 单阶段最长等待秒数

say(){ echo "[$(date +%H:%M:%S)] $*"; }
wait_for(){ # wait_for <描述> <检查命令>
  local desc="$1" cmd="$2" i=0
  say "等待：$desc"
  while [ $i -lt $MAXWAIT ]; do
    if eval "$cmd" >/dev/null 2>&1; then say "  OK：$desc"; return 0; fi
    sleep 10; i=$((i+10))
  done
  say "  TIMEOUT：$desc"; return 1
}

# ---------- 1. 启动 VM ----------
say "=== 1/6 启动虚拟机 ==="
for vmx in "${VMS[@]}"; do
  "$VMRUN" start "$vmx" >/dev/null 2>&1 && say "  started: $vmx" || say "  跳过（可能已运行）: $vmx"
done

# ---------- 2. 等 SSH ----------
say "=== 2/6 等待 SSH ==="
for h in "${HOSTS[@]}"; do
  wait_for "SSH $h" "timeout 4 ssh -o BatchMode=yes -o ConnectTimeout=3 $h true" || say "  !! $h SSH 未就绪，后续检查可能失败"
done

# ---------- 3. 等 Harbor ----------
# h1 上 harbor-autostart.service 会在 docker 起来后自动 docker compose up -d --wait
say "=== 3/6 等待 Harbor 就绪 ==="
wait_for "Harbor systemd 单元" "ssh -o BatchMode=yes h1 'systemctl is-active harbor-autostart.service | grep -q active'" \
  || say "  !! 自启单元异常，手动补救：ssh h1 'echo 123 | sudo -S systemctl start harbor-autostart.service'"
wait_for "Harbor HTTP 200" "ssh -o BatchMode=yes h1 \"curl --noproxy '*' -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1/ | grep -q 200\""

# ---------- 4. 等 K8s API ----------
say "=== 4/6 等待 K8s API ==="
wait_for "kubectl 可用" "$KUBECTL get nodes"

# ---------- 5. 自愈 ----------
say "=== 5/6 自愈 ==="
# 5z. 时间同步校验：频繁开关机后若 NTP 未就绪，证书/Token/日志会错乱
say "  [时间同步]"
for h in m1 w1 w2 h1; do
  SYNC=$(timeout 6 ssh -o BatchMode=yes -o ConnectTimeout=4 "$h" \
    "timedatectl show -p SystemClockSynchronized --value 2>/dev/null" 2>/dev/null | tr -d '\r')
  TNOW=$(timeout 6 ssh -o BatchMode=yes -o ConnectTimeout=4 "$h" \
    "date -u '+%s'" 2>/dev/null | tr -d '\r')
  if [ "$SYNC" = "yes" ]; then
    say "    $h: synchronized=yes, utc_epoch=$TNOW"
  else
    say "    !! $h 未同步（synchronized=$SYNC），触发强制重同步"
    if [ "$h" = "h1" ]; then
      timeout 10 ssh -o BatchMode=yes -o ConnectTimeout=4 h1 \
        "echo 123 | sudo -S systemctl restart chrony" >/dev/null 2>&1
    else
      timeout 10 ssh -o BatchMode=yes -o ConnectTimeout=4 "$h" \
        "echo 123 | sudo -S systemctl restart systemd-timesyncd" >/dev/null 2>&1
    fi
  fi
done
# 对比本机与 m1 的 UTC 时间戳，偏差 > 60s 视为异常
LOCAL_EPOCH=$(date -u +%s)
M1_EPOCH=$(timeout 6 ssh -o BatchMode=yes -o ConnectTimeout=4 m1 "date -u '+%s'" 2>/dev/null | tr -d '\r')
if [ -n "$M1_EPOCH" ]; then
  DRIFT=$(( LOCAL_EPOCH > M1_EPOCH ? LOCAL_EPOCH - M1_EPOCH : M1_EPOCH - LOCAL_EPOCH ))
  if [ "$DRIFT" -gt 60 ]; then
    say "    !! 本机与 m1 时间偏差 ${DRIFT}s（>60s），请检查宿主机时钟！"
  else
    say "    本机↔m1 时间偏差 ${DRIFT}s（正常）"
  fi
fi

# 5a. 修 ErrImagePull / ImagePullBackOff：Harbor 晚于 kubelet 启动时会出现
BAD=$($KUBECTL get pods -A --no-headers 2>/dev/null | awk '$4 ~ /ErrImagePull|ImagePullBackOff/ {print $1" "$2}')
if [ -n "$BAD" ]; then
  say "  发现拉镜像失败的 Pod，重建："
  echo "$BAD" | while read ns pod; do
    [ -z "$ns" ] && continue
    say "    delete $ns/$pod"
    $KUBECTL -n "$ns" delete pod "$pod" --wait=false >/dev/null 2>&1
  done
else
  say "  无 ErrImagePull Pod"
fi

# 5b. ArgoCD Unknown：controller 重启后访问 GitLab 的瞬时拒绝
UNK=$($KUBECTL -n argocd get applications --no-headers 2>/dev/null | awk '$2=="Unknown" {print $1}')
if [ -n "$UNK" ]; then
  say "  发现 Unknown 应用，触发 hard refresh："
  for a in $UNK; do
    say "    refresh $a"
    $KUBECTL -n argocd annotate application "$a" argocd.argoproj.io/refresh=hard --overwrite >/dev/null 2>&1
  done
else
  say "  无 Unknown 应用"
fi

# ---------- 6. 验收 ----------
say "=== 6/6 验收 ==="
sleep 20
NODES=$($KUBECTL get nodes --no-headers 2>/dev/null | awk '$2=="Ready"{n++}END{print n+0}')
PODS=$($KUBECTL get pods -A --no-headers 2>/dev/null | wc -l)
# 注意：get pods -A 列序为 NAMESPACE NAME READY STATUS ...，READY 在第 3 列
NOTREADY=$($KUBECTL get pods -A --no-headers 2>/dev/null | awk '{split($3,a,"/");if($3~/^[0-9]+\/[0-9]+$/&&a[1]<a[2])n++}END{print n+0}')
APPS=$($KUBECTL -n argocd get applications --no-headers 2>/dev/null | awk '$2=="Synced"&&$3=="Healthy"{n++}END{print n+0}')
ARGO=$(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' --max-time 10 http://192.168.1.51:32080/)
GITLAB=$(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' --max-time 10 http://192.168.1.51:31080/)
echo "-------------------------------------------"
echo "  节点 Ready     : $NODES/3"
echo "  Pod 总数       : $PODS (未就绪 $NOTREADY)"
echo "  ArgoCD 应用OK  : $APPS/4"
echo "  ArgoCD HTTP    : $ARGO   GitLab HTTP: $GITLAB"
echo "-------------------------------------------"
if [ "$NODES" = "3" ] && [ "$NOTREADY" = "0" ] && [ "$APPS" = "4" ]; then
  say "开机完成，集群健康 ✅"
else
  say "仍有异常，请人工检查（参见日志与 README）"
fi

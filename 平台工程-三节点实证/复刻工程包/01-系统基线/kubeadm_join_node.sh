#!/bin/bash
# ========================================================================
# 【可复刻工程包 · 01-系统基线】kubeadm_join_node.sh
# 用途：worker 节点加入集群。
# 执行位置：每个 worker（w1/w2），root。
# 前置条件：master 已 init；拿到 master 输出的完整 join 命令作为唯一参数。
# 验证：master 上 kubectl get nodes 出现新节点（初始 NotReady 属正常，等 CNI 起来）。
# ⚠️ 坑：必须显式 --cri-socket 指向 containerd，否则 kubeadm 会去找 dockershim。
# ========================================================================
# ============================================================
# Worker 节点加入集群 - 在克隆并 init_clone.sh 后的 node 上执行
# 用法: sudo bash kubeadm_join_node.sh '<join命令>'
#   join命令从 master 的 kubeadm token create --print-join-command 获取
# 例: sudo bash kubeadm_join_node.sh 'kubeadm join 192.168.1.51:6443 --token xxx ...'
# ============================================================
set -e

JOIN_CMD="$1"

if [ -z "$JOIN_CMD" ]; then
    echo "用法: sudo bash $0 '<kubeadm join ... 完整命令>'"
    exit 1
fi

echo "===== [0/3] 前置检查 ====="
echo -n "主机名="; hostname
echo -n "IP="; ip -br addr show eth0 | awk '{print $3}'
echo -n "ip_forward="; cat /proc/sys/net/ipv4/ip_forward
echo -n "containerd="; systemctl is-active containerd
echo -n "sandbox镜像="; grep -E "^\s*sandbox\s*=" /etc/containerd/config.toml

echo "===== [1/3] 预拉镜像(从国内源) ====="
kubeadm config images pull --image-repository registry.aliyuncs.com/google_containers --kubernetes-version v1.37.2 || \
  echo "[WARN] 预拉失败，join 时会自动拉"

echo "===== [2/3] 执行 join ====="
eval "$JOIN_CMD --cri-socket unix:///run/containerd/containerd.sock"

echo "===== [3/3] 在 master 上确认节点(需手动) ====="
echo "请到 master 执行: kubectl get nodes"
echo "节点状态 NotReady 属正常，等 Calico/CNI 起来后转 Ready"

echo "============================================"
echo "Worker 加入命令已执行完成。"
echo "============================================"

#!/bin/bash
# ========================================================================
# 【可复刻工程包 · 01-系统基线】kubeadm_init_master.sh
# 用途：master 节点 kubeadm init，拉起控制面 + Calico，并输出 join 命令。
# 执行位置：master（m1），root。
# 前置条件：init_clone.sh 已执行；containerd/模块/sysctl 已就绪；kubeadm v1.37.2 已装。
# 验证：kubectl get nodes Ready；kubectl get pods -n kube-system 全 Running。
# ⚠️ 坑：Calico 在线 apply 常因 GitHub raw 不可达失败——预案是先在代理机器下载 calico.yaml 再 scp。
# ========================================================================
# ============================================================
# Master 节点初始化 - 在克隆并 init_clone.sh 后的 master 上执行
# 前置：已完成 init_clone.sh、containerd 已配好国内 pause 镜像
# 用法: sudo bash kubeadm_init_master.sh [Pod CIDR] [Service CIDR]
# ============================================================
set -e

POD_CIDR="${1:-10.244.0.0/16}"
SVC_CIDR="${2:-10.96.0.0/12}"
VERSION="v1.37.2"
REPO="registry.aliyuncs.com/google_containers"

echo "===== [0/6] 前置检查 ====="
echo -n "主机名="; hostname
echo -n "IP="; ip -br addr show eth0 | awk '{print $3}'
echo -n "ip_forward="; cat /proc/sys/net/ipv4/ip_forward
echo -n "containerd="; systemctl is-active containerd
echo -n "kubeadm="; kubeadm version -o short

echo "===== [1/6] 预拉镜像 ====="
kubeadm config images pull --image-repository "$REPO" --kubernetes-version "$VERSION"

echo "===== [2/6] kubeadm init ====="
kubeadm init \
  --apiserver-advertise-address="$(ip -4 addr show eth0 | grep -oP 'inet \K[\d.]+')" \
  --image-repository="$REPO" \
  --kubernetes-version="$VERSION" \
  --pod-network-cidr="$POD_CIDR" \
  --service-cidr="$SVC_CIDR" \
  --cri-socket=unix:///run/containerd/containerd.sock \
  --ignore-preflight-errors=NumCPU,Mem

echo "===== [3/6] 配置 kubectl ====="
mkdir -p /root/.kube
cp -f /etc/kubernetes/admin.conf /root/.kube/config
chown root:root /root/.kube/config
# 也给 tmsxj 用户配一份
mkdir -p /home/tmsxj/.kube
cp /etc/kubernetes/admin.conf /home/tmsxj/.kube/config
chown -R tmsxj:tmsxj /home/tmsxj/.kube

echo "===== [4/6] 安装 Calico 网络插件 ====="
CALICO_VER="v3.33.1"
kubectl apply -f "https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VER}/manifests/calico.yaml" || \
  echo "[WARN] Calico 在线应用失败（国内常因 GitHub raw 不可达）。预案：先在有代理的机器下载 calico.yaml 后 scp 到本机，再 kubectl apply -f calico.yaml"

echo "===== [5/6] 等待节点 Ready ====="
for i in $(seq 1 30); do
  STATUS=$(kubectl get nodes 2>/dev/null | tail -n +2 | awk '{print $2}' | head -1)
  [ "$STATUS" = "Ready" ] && break
  sleep 10
done
kubectl get nodes
kubectl get pods -n kube-system

echo "===== [6/6] 输出 join 命令(保存好) ====="
kubeadm token create --print-join-command

echo "============================================"
echo "Master 初始化完成。用上面输出的 join 命令加入 node。"
echo "============================================"

#!/bin/bash
# ========================================================================
# 【可复刻工程包 · 01-系统基线】init_clone.sh
# 用途：克隆机首次启动的"去身份化"——改主机名、重新生成 machine-id 和 SSH host key、注入管理公钥。
# 执行位置：每台新克隆出来的 VM 上执行一次（root）。
# 前置条件：VMware 已克隆完成并首次开机；第二参数传本机 PC 的 ssh-ed25519 公钥。
# 验证：hostname 正确；/etc/machine-id 四台各不相同；ssh <新主机> 免密可登。
# ⚠️ 坑：不换 machine-id 会导致克隆机在集群里被识别成同一节点。
# ========================================================================
# ============================================================
# 克隆机首次启动初始化 - 在每台克隆出来的机器上执行一次
# 用法: sudo bash init_clone.sh <新主机名> [公钥字符串]
# 例:   sudo bash init_clone.sh k8s-master1 "ssh-ed25519 AAAA... t1-login"
# 若不传公钥，则本机PC暂不能免密登录，需后续手工注入
# ============================================================
set -e

NEWHOST="${1:-k8s-node1}"
PUBKEY="${2:-}"

if [ "$(id -u)" -ne 0 ]; then
    echo "请用 sudo 运行"; exit 1
fi

echo "===== [1/5] 设置主机名: $NEWHOST ====="
hostnamectl set-hostname "$NEWHOST"
sed -i "s/127.0.1.1 .*/127.0.1.1 $NEWHOST/" /etc/hosts
grep 127.0.1.1 /etc/hosts

echo "===== [2/5] 生成新 machine-id ====="
systemd-machine-id-setup
echo -n "machine-id="; cat /etc/machine-id

echo "===== [3/5] 重建 SSH host keys ====="
ssh-keygen -A
echo -n "host key数="; ls /etc/ssh/ssh_host_*key 2>/dev/null | wc -l
systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true

echo "===== [4/5] 注入管理公钥 ====="
if [ -n "$PUBKEY" ]; then
    mkdir -p /home/tmsxj/.ssh
    echo "$PUBKEY" > /home/tmsxj/.ssh/authorized_keys
    chown -R tmsxj:tmsxj /home/tmsxj/.ssh
    chmod 700 /home/tmsxj/.ssh
    chmod 600 /home/tmsxj/.ssh/authorized_keys
    echo "公钥已注入"
else
    echo "未传公钥，跳过（后续手工注入）"
fi

echo "===== [5/5] 验证网络与组件 ====="
echo -n "IP="; ip -br addr show eth0 | awk '{print $3}'
echo -n "containerd="; systemctl is-active containerd
echo -n "kubeadm="; kubeadm version -o short
echo -n "网关="; ip route | grep default | awk '{print $3}'

echo "============================================"
echo "克隆机 $NEWHOST 初始化完成。"
echo "下一步: kubeadm init (master) 或 kubeadm join (node)"
echo "============================================"

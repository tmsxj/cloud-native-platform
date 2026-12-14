#!/bin/bash
# ========================================================================
# 【可复刻工程包 · 04-可靠性与磁盘】migrate-containerd.sh
# 用途：containerd 数据目录从根盘迁到独立盘（/var/lib/containerd → /data/containerd），不停机预拷贝 + 12 秒切换窗口 + 失败自动回滚。
# 执行位置：根盘吃紧的节点（w1），root。
# 前置条件：目标盘已挂载并 rsync 预拷贝；确认 OLD/NEW 路径正确。
# 验证：df -h / /data；crictl images 数量不减少；Pod 全部恢复 Running。
# ⚠️ 坑①：必须加 containerd.service.d/10-wait-data.conf 的 RequiresMountsFor=/data，否则挂载失败时 containerd 静默写回根盘空目录，镜像"消失"。坑②：crictl rmi --prune 只删 dangling，对 8.5G 活跃层无效。
# ========================================================================
# containerd 数据目录迁移：/var/lib/containerd -> /data/containerd
# 动机：根分区 18G 已用 81%，/data 是独立 20G 盘仅用 24K。
# 目标：根分区使用率降到 ~35%，彻底消除 kubelet imagefs 硬驱逐风险。
# 回滚：cp config.toml.bak-20261124 -> config.toml，重启 containerd+kubelet
set -uo pipefail
LOG=/var/log/containerd-migrate.log
OLD=/var/lib/containerd
NEW=/data/containerd

exec >> "$LOG" 2>&1
echo "================ $(date '+%F %T') 开始迁移 ================"

[ -d "$OLD" ] || { echo "FATAL: 源目录 $OLD 不存在"; exit 1; }
[ -d "$NEW" ] || { echo "FATAL: 目标目录 $NEW 不存在"; exit 1; }
[ "$(ls -A "$OLD" | wc -l)" -gt 0 ] || { echo "FATAL: 源目录为空"; exit 1; }

echo "--- 步骤1: 增量预同步（服务仍运行）"
rsync -a "$OLD/" "$NEW/" || { echo "FATAL: 预同步失败"; exit 1; }

echo "--- 步骤2: 停止 kubelet 与 containerd"
systemctl stop kubelet
systemctl stop containerd
sleep 2

echo "--- 步骤3: 最终一致性同步"
if ! rsync -a --delete "$OLD/" "$NEW/"; then
  echo "FATAL: 最终同步失败，回滚并恢复服务"
  systemctl start containerd; sleep 3; systemctl start kubelet
  exit 1
fi

echo "--- 步骤4: 修改 containerd root 配置"
cp /etc/containerd/config.toml /etc/containerd/config.toml.bak-20261124
sed -i "s|^root = '/var/lib/containerd'|root = '/data/containerd'|" /etc/containerd/config.toml
CUR=$(grep -m1 '^root' /etc/containerd/config.toml)
echo "当前配置: $CUR"
case "$CUR" in
  *"/data/containerd"*) : ;;
  *) echo "FATAL: root 未改成功，回滚配置并恢复"
     cp /etc/containerd/config.toml.bak-20261124 /etc/containerd/config.toml
     systemctl start containerd; sleep 3; systemctl start kubelet
     exit 1 ;;
esac

echo "--- 步骤5: 确保 /data 挂载后才启动 containerd"
mkdir -p /etc/systemd/system/containerd.service.d
cat > /etc/systemd/system/containerd.service.d/10-wait-data.conf <<'EOF'
[Unit]
RequiresMountsFor=/data
EOF
systemctl daemon-reload

echo "--- 步骤6: 启动服务"
systemctl start containerd
sleep 5
systemctl start kubelet

echo "--- 结果"
systemctl is-active containerd kubelet
df -h / /data | tail -2
echo "================ $(date '+%F %T') 迁移结束 ================"

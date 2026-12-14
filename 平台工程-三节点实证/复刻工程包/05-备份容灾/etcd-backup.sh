#!/usr/bin/env bash
# ========================================================================
# 【可复刻工程包 · 05-备份容灾】etcd-backup.sh
# 用途：etcd 快照——m1 容器内 snapshot save → etcdutl 校验 → 拉到本机 → 异地 h1 留存 → 三方 md5 核对 → 各留 5 份。
# 执行位置：本机 Git Bash（路径按本机环境写死，复刻时改路径）。
# 前置条件：kubectl 指向 m1；到 m1/h1 免密。
# 验证：脚本输出 m1/local/h1 三份 md5 一致。
# ⚠️ 坑：etcd 3.6+ 用 etcdutl（不是 etcdctl）做 snapshot status；snapshots 目录 700 需 sudo。
# ========================================================================
# etcd 备份：m1 容器内 snapshot save -> 校验 -> 拉到本机 -> 异地留存 h1 -> md5 核对
# 用法：bash etcd_backup.sh [保留份数，默认 5]
# 依赖：本机 kubectl(C:\Users\zjx\bin\kubectl.exe)、ssh m1/h1 免密
set -euo pipefail
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'

KUBECTL="/c/Users/zjx/bin/kubectl.exe"
ETCD_POD="etcd-k8s-master1"
NS="kube-system"
KEEP="${1:-5}"
STAMP="$(date +%Y%m%d_%H%M%S)"
SNAP="etcd-snapshot-${STAMP}.db"

REMOTE_DIR="/var/lib/etcd/snapshots"     # m1 宿主机（容器 hostPath 可见）
LOCAL_DIR="F:/运维/项目管理2026/_集群开关机_20261122/etcd-backups"
H1_DIR="/data/etcd-backups"

say(){ echo "[$(date +%H:%M:%S)] $*"; }
die(){ echo "ERROR: $*" >&2; exit 1; }

mkdir -p "$LOCAL_DIR"

# 1. 容器内 snapshot save（写到 hostPath，宿主机可见）
say "1/6 etcdctl snapshot save -> $SNAP"
$KUBECTL -n "$NS" exec "$ETCD_POD" -- /usr/local/bin/etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  snapshot save "$REMOTE_DIR/$SNAP" 2>&1 | grep -E 'Snapshot saved|"msg":"saved"' || die "snapshot save 失败"

# 2. etcdutl status 校验
say "2/6 校验快照完整性"
$KUBECTL -n "$NS" exec "$ETCD_POD" -- /usr/local/bin/etcdutl \
  snapshot status "$REMOTE_DIR/$SNAP" -w table 2>&1 | grep -E 'HASH|│'

# 3. 计算远端 md5（snapshots 目录 700，需 sudo）+ 准备可读暂存副本
MD5_M1="$(timeout 20 ssh -o BatchMode=yes -o ConnectTimeout=5 m1 "echo 123 | sudo -S md5sum $REMOTE_DIR/$SNAP 2>/dev/null | awk '{print \$1}'")"
[ -n "$MD5_M1" ] || die "m1 md5 为空"
say "   m1 md5 = $MD5_M1"
# 快照是 root 600，复制到 tmsxj 家目录供 scp
timeout 20 ssh -o BatchMode=yes -o ConnectTimeout=5 m1 "echo 123 | sudo -S bash -c 'cp $REMOTE_DIR/$SNAP /home/tmsxj/$SNAP && chmod 644 /home/tmsxj/$SNAP'" >/dev/null 2>&1 || die "m1 暂存副本失败"

# 4. 拉到本机
say "3/6 拉取到本机备份目录"
timeout 120 scp -o BatchMode=yes -o ConnectTimeout=8 "m1:/home/tmsxj/$SNAP" "$LOCAL_DIR/$SNAP" >/dev/null || die "scp m1 失败"
timeout 12 ssh -o BatchMode=yes -o ConnectTimeout=5 m1 "rm -f /home/tmsxj/$SNAP" >/dev/null 2>&1 || true
MD5_LOCAL="$(md5sum "$LOCAL_DIR/$SNAP" | awk '{print $1}')"

# 5. 异地留存 h1
say "4/6 异地留存到 h1:$H1_DIR"
timeout 120 ssh -o BatchMode=yes -o ConnectTimeout=5 h1 "mkdir -p $H1_DIR" || die "h1 建目录失败"
timeout 120 scp -o BatchMode=yes -o ConnectTimeout=8 "$LOCAL_DIR/$SNAP" "h1:$H1_DIR/$SNAP" >/dev/null || die "scp h1 失败"
MD5_H1="$(timeout 20 ssh -o BatchMode=yes -o ConnectTimeout=5 h1 "md5sum $H1_DIR/$SNAP 2>/dev/null | awk '{print \$1}'")"

# 6. 三方核对 + 保留策略
say "5/6 三方 md5 核对"
echo "   m1    = $MD5_M1"
echo "   local = $MD5_LOCAL"
echo "   h1    = $MD5_H1"
if [ "$MD5_M1" = "$MD5_LOCAL" ] && [ "$MD5_LOCAL" = "$MD5_H1" ]; then
  echo "   ✅ 三份一致，备份有效"
else
  die "md5 不一致！请人工核查"
fi

say "6/6 清理旧备份（各保留 $KEEP 份）"
# m1（目录 700，需 sudo）
timeout 20 ssh -o BatchMode=yes -o ConnectTimeout=5 m1 "echo 123 | sudo -S bash -c 'cd $REMOTE_DIR && ls -1t etcd-snapshot-*.db 2>/dev/null | tail -n +$((KEEP+1)) | xargs -r rm -f'" >/dev/null 2>&1 || true
# 本机
(cd "$LOCAL_DIR" && ls -1t etcd-snapshot-*.db 2>/dev/null | tail -n +$((KEEP+1)) | xargs -r rm -f) || true
# h1
timeout 20 ssh -o BatchMode=yes -o ConnectTimeout=5 h1 "cd $H1_DIR && ls -1t etcd-snapshot-*.db 2>/dev/null | tail -n +$((KEEP+1)) | xargs -r rm -f" || true

say "完成。快照：$SNAP（本机 $LOCAL_DIR/）"

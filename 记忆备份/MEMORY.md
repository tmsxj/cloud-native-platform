# 项目长期笔记（精简索引，2026-12-14 整理）

> **完整版原文（37 条高危坑全文）见 `MEMORY-ARCHIVE-20261123.md`**，逐日细节见 `2026-11-2*.md`、`2026-12-13.md`。本文件只放高频索引，避免注入截断。

## 环境
h1=.61（Harbor **HTTP 80** + NFS + 备份）｜m1=.51（master 2C6G，证书绑 .51）｜w1=.52 / w2=.53（w2 38G 存备份，w1 18G）｜ns=<NS主机公网IP>:22022（异地备份 6MB/s）。
同一物理机 i5-13400F/32G。kubectl `C:\Users\zjx\bin\kubectl.exe`；vmrun `F:\VMware-Workstation\vmrun.exe`。Git Bash 容器路径加 `MSYS_NO_PATHCONV=1`，此时 KUBECONFIG 必须写 `C:/Users/zjx/.kube/config`。

## 集群现状（截至 12-13）
K8s 1.37.2 + containerd 2.4.2，3 节点 **84 Pod Running+1 Completed**。入口唯一 **Gateway API + Envoy Gateway v1.10**（:31030/:32137），**别装 ingress-nginx**；网关按 Host 路由，必须 `--resolve x.local:32137:192.168.1.51`，IP 直连 404。
ArgoCD v3.3.4（dex 已移除）+ GitLab + Linkerd + Sealed Secrets；监控 MinIO/Tempo/Loki/Prometheus/AM/Grafana/feishu-bridge（**Grafana 看板 file provisioning，UI 改动不生效**）。告警 **12 组 45 条** + Loki ruler，15 规则组；sre-evidence ns 四项业务实证。
**网络已改造（12-13）**：VM 网卡桥接 → Host-only(VMnet1)，宿主加辅助 IP `192.168.1.122` + WinNat；VM IP 不变、K8s 零改动。详见 `2026-12-13.md`。

## 铁律（高频，全文版见归档）
- **改集群必须先改 Git**（GitLab `root/cluster-bootstrap` = 平台层 SSOT，236 对象；ArgoCD 11 子 App）——手工 kubectl 会被回滚；**ArgoCD 不管自己的安装**；`automated: {}` 的 selfHeal=false，删组件不会自动拉回。
- **Sealed Secrets 私钥** `kube-system/sealed-secrets-keyg2vnq`（2036-11-20）三处备份（集群 + h1 `/etc/sealed-secrets/` + w2/NS 快照），**丢了 6 个密文永久解不开**。凭据明文 `_凭据治理_20261123/CREDENTIALS.md`（勿入 Git）。
- **备份链** `h1→(7s)→w2→(199s)→ns`，各 7 份硬链接；每日 02:00 etcd / 02:40 Grafana 一致性快照 / 03:30 h1→w2 / 04:30 w2→NS（时区显式）；恢复 `k8s-restore.sh --apply`。
- **PDB 三档**：A 多副本 `minAvailable:N-1` / B 单副本不可中断 `minAvailable:1`（allowed=0 卡 drain）/ C 明确不加（清单写清）。验证只能走 **Eviction API**（`drain --dry-run` 无效）；PDB 只挡自愿中断。
- **改告警三确认**：`/api/v1/rules` lastError 空 + CM 改完删 Pod（subPath 不热更）+ ArgoCD `refresh=hard`；低流量告警必须加绝对量门槛。
- **systemd 脚本验证用 `systemctl start`**，手动 bash 通过不代表 timer 生效；保护阈值必须早于平台硬限（kubelet 85% → guard CRIT ≤80）。
- Git push 走 `port-forward svc/gitlab 8081:80`；本机有出口代理，curl 要 `--noproxy '*'`，**看到 502 先怀疑自己的代理**。
- 其余 30+ 条坑（PG rsync / CRD `--server-side` / Harbor `$` / LimitRange 静默封顶 / helm 空值 / Loki NFS / ArgoCD operation 卡死 / Unknown Pod 强删 / VMware 热加盘…）**按关键词查归档全文**。

## 待办（2026-12-14）
🔴 **w1 新建 linkerd 注入 Pod 仍失败**（11-25 未定位，12-13 重启过 VM **但未确认是否验证**）：下次开机第一件事用测试 Pod 验证 `iptables-save`，在此之前 w1 不能滚动更新/扩容注入负载（proxy-injector 已加 `NotIn w1` 规避）。
🔴 **w1 30G 新盘待 GUI 添加**（`F:\VMs\w1\w1-data2.vmdk` 已创建；命令行改 vmx 会被 Workstation 缓存覆盖）。
🟡 单故障域（3 VM 同一物理机，架构性）｜master1 CPU requests 94% 且 `limits 1800m < requests 1890m` 倒挂｜`platform-linkerd` Degraded｜`argocd.local` 经 31030 返 404｜NAT 规则重启后待验证 `ping 223.5.5.5`。
🟢 不做 HA 多 master；linkerd-identity-issuer 2027-07-10 到期（已有告警兜底）。

## 服务速查
ns 服务器自托管：showdoc（Docker，宿主机 `/var/www/html` 是活库，容器内 `/showdoc_data/html` 是死副本；已关注册 + 清 webshell + 升级镜像，备份在 `~/showdoc-backup-before-upgrade-20261127.tar.gz`）；另有 gitea/vaultwarden/wiki.js/vikunja/uptime-kuma。
ns SSH 已加固：`/etc/ssh/sshd_config.d/10-hardening.conf`（关密码登录 + 剔除 hmac-sha1；**cloud-init 的 50-cloud-init.conf 会开密码登录，靠 10- 序号压它**）。

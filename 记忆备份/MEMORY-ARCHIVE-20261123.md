# 项目长期笔记（2026-11-23）

> 细节见 `memory/2026-11-23.md` 与各产物 README。

## 节点与环境

| 别名 | 地址 | 说明 |
|---|---|---|
| h1 | .61 | Harbor(**HTTP 80**) + NFS + 备份执行方 |
| m1 | .51 | master 2C6G，证书绑 .51 |
| w1/w2 | .52/.53 | worker；w2 38G 存备份+镜像归档；w1 仅 18G |
| ns | <NS主机公网IP>:22022 | 异地备份 6MB/s，23G |

同一台物理机（i5-13400F/32G）。kubectl `C:\Users\zjx\bin\kubectl.exe`。SSH `t1_key`/`wiki.pem`/`us_ed25519`；VMware `F:\VMware-Workstation\vmrun.exe`。
Git Bash：容器路径需 `MSYS_NO_PATHCONV=1`，此时 KUBECONFIG 须写 `C:/Users/zjx/.kube/config`。

## 集群现状

K8s 1.37.2 + containerd 2.4.2，3 节点 67 Pod。入口唯一 **Gateway API + Envoy Gateway v1.10**（HTTP :31030 / HTTPS :32137），**别再装 ingress-nginx**。
⚠️ 网关按 **Host 头**路由，用 IP 访问只会得到 Envoy 的 404，必须 `--resolve x.local:32137:192.168.1.51`。
组件：ArgoCD v3.3.4（**dex 已移除**，53 对象）+ GitLab 16.11 + Linkerd 2.14.10 + Sealed Secrets v0.32.0 + metrics-server + HPA。监控：MinIO+Tempo+Loki+Prometheus+AM+Grafana+feishu-bridge（**Grafana 看板走 file provisioning，UI 改动不生效**）。
**可观测已闭环**：otel-collector 用 spanmetrics 从 trace 派生 RED 指标（:8890），`order-api` 样例服务一次请求同时产 span + `traceID=` 日志 + /metrics，日志↔链路双向实测通。告警 **9 组 36 条**（节点/Pod/工作负载/GitOps/备份/业务RED/自监控/心跳）+ **Loki ruler 日志告警**（`loki-rules` CM 从 Git 读，`LogErrorSpike`：2m>3 条 ERROR）；14 条误报已清零，`Watchdog` 恒 firing 证明通知链路活着；端到端注入实测：firing→AM→飞书（发送失败 0）。发版静默用 `tools/silence.sh`（AM 容器内 amtool）。恢复 RTO：数据 10~15 分 / 完整重建 1~1.5 小时。**15 个规则组**（新增 slo-recording/slo-alerts/probe-alerts）+ **sre-evidence ns**（MySQL 主从/Redis/MQTT/blackbox，imagePullPolicy:Never 靠 ctr import）。
CI 4 阶段，Runner K8s executor，dind `dind-harbor:24`+`DOCKER_BUILDKIT=0`，基础镜像 `nginx:1.29-alpine-patched`（**不跑 apk upgrade**）。

## 自举体系

GitLab `root/cluster-bootstrap`(id=2 私有) = 平台层 SSOT，**236 对象**。分层：
Tier0 基础设施(模板机脚本) → Tier1 命名空间/55 CRD/RBAC/SC/**ArgoCD 本体**(`bootstrap.sh` 幂等) → Tier2 **11 个子 Application/159 对象**(root `platform-root`)。
**ArgoCD 不管自己的安装**（否则死循环+同步中自杀式中断）。**改集群必须先改 Git**——手工 kubectl 会被 ArgoCD 回滚。
Secret：6 个「不可重建」项以 SealedSecret 密文入库，其余 16 个由组件自生成，只留清单 `SECRETS-INVENTORY.md`。

## 凭据

11-23 全量轮换，明文 `_凭据治理_20261123/CREDENTIALS.md`（勿入 Git）。
自动化：Harbor robot `robot$image-updater-demo+ci-pipeline`、GitLab `argo-bot`(只读 `<GITLAB_ARGO_BOT_PAT>`)/`ci-bot`(只写)/`cluster-bootstrap`(api，2027-02-21 到期)。
**GitLab root PAT**：`<GITLAB_ROOT_PAT>`（有效）；旧 `<GITLAB_旧PAT_已撤销>` **已 revoked**。
**Sealed Secrets 私钥** `kube-system/sealed-secrets-keyg2vnq`（2036-11-20），三处：集群 + h1 `/etc/sealed-secrets/`(0600) + w2/NS 快照；**丢了 6 个密文永久解不开**。

## 备份体系

`h1 →(7s,970M)→ w2 →(199s,5MB/s)→ ns`，各留 7 份硬链接快照。h1 03:30 / w2 04:30（**时区必须显式**）。
每日：02:00 etcd → **02:40 Grafana 一致性快照**(CronJob，SQLite Online Backup；容器无 sqlite3，PVC 是 RWX 故另起 Pod；备份排除裸 grafana.db) → 03:30 h1→w2 → 04:30 w2→NS。
每月 1 日 05:00：自建镜像归档 4 个（kubectl-tool/ops-tool/dind-harbor/nginx-patched，328MB）→ w2+NS 各 3 份。
恢复 `k8s-restore.sh` 默认 dry-run，须 `--apply`，支持 `--source ns`。

## 高危坑

1. **PG 目录不能裸 rsync** → `--exclude=postgresql/` + `pg_dump`；GitLab 须 `su gitlab-psql` + 显式 `PGHOST=`。
2. 告警规则缩进 `  - name:`→`    rules:`→`      - alert:`；ConfigMap 热更 ~60s；subPath 永不热更。
3. **CRD 必须 `--server-side`**（注解 >256KB）；Prometheus Service 端口 80；etcd 3.6+ 用 `etcdutl`。
4. Harbor robot 名含 `$` → 用户名单引号写死；`DOCKER_AUTH_CONFIG` 在 K8s executor 不生效。
5. 验口令用 `/api/v2.0/users`，别用全 public 的 `/projects`；GitLab CE 不支持 protected branch 用户白名单。
6. w1 18G 跑 CI 易 DiskPressure，已加 `disk-guard.sh`（每时 15 分，>75% 清镜像）。
7. **ArgoCD `automated: {}` 不能写 `prune: false`**（bool false 被 omitempty 丢弃 → 永久 OutOfSync）。
8. **网关类禁开 prune**：envoy 按 Gateway 动态生成 `envoy-default-eg-*`，会删建抖动。
9. **本机访问集群域名**须 `curl --noproxy '*' --resolve x.local:32137:192.168.1.51`；**别用 IP 直连**（Envoy 按 Host 路由 → 404）。
   **git push 三坑**：IP 会 404 / 自签证书要 `http.sslVerify=false` / 本机 127.0.0.1:57754 有代理会拦（`upstream connect failed: 不知道这样的主机 11001`）。正解：`git -c http.proxy= -c https.proxy= -c http.sslVerify=false push`，或 `port-forward svc/gitlab 8081:80` 走本地（最稳）。
   **看到 502 先怀疑自己的出口代理**，别急着查集群。
10. Harbor 是 HTTP 80；克隆机先跑 `fix_harbor_containerd.sh`。
11. **`ctr ns rm` 要求 image/snapshot 全空**，overlayfs 快照有父子依赖需多轮循环删（KEY 是第 1 列）。
12. bash `UID` 只读；`kubectl diff` 中间文件别放 `/tmp`（Windows python 读不到）。
13. **LimitRange `default-resources` 会静默封顶**（`argocd` ns 曾把容器限到 256Mi → application-controller OOMKilled 3 次，应用卡 OutOfSync 且 operationState 永挂 Running）。`kubectl get deploy` 看不出，只能 `get pod -o yaml`。**新 ns 一律显式声明 resources**。
14. **helm 清单直接入 Git 必然永久 OutOfSync**：API server 丢空值（`initContainers: []`/`annotations: {}`）、又自动补默认值（`serviceAccount`/`periodSeconds`/`progressDeadlineSeconds`）。解法是「以线上值反向补全 Git」，但 `emptyDir: {}`/`securityContext`/`resources` 这类**空对象即有效配置不能删**。
15. SealedSecret：label 必须写 `spec.template.metadata.labels`（顶层不传递）；接管已存在的 Secret 要加 `sealedsecrets.bitnami.com/managed: "true"` 且**重启 controller 才生效**（改注解不触发 reconcile）。
16. **otelcol 自身占 8888**（self-telemetry）→ prometheus exporter 必须换端口（本集群用 **8890**）。spanmetrics 指标名是 `traces_span_metrics_*`（span 单数）。
17. **Grafana 数据源无热加载**：改 `datasources.yaml` 要 **version 递增 + 重启 pod** 才生效（dashboard 有 updateIntervalSeconds，datasource 没有）。重启用 `delete pod -l app=grafana`，别用 rollout restart。
18. **平台层 11 个子应用全 `automated: {}` → selfHeal=false**：删了组件 ArgoCD 只报 OutOfSync **不会自动拉回**，必须人工 sync（7 秒恢复）。业务 demo 才是 `{prune:true,selfHeal:true}`。
19. **幽灵告警**：`kube_pod_status_phase` 对已删 Pod 残留且所有 phase 都=1 → 13 条假 PodPending。必须 `and on(namespace,pod,uid) kube_pod_info`（**带 uid**，静态 Pod 换 uid 后只按名字 join 会认领旧 series）。node 类规则统一加 `node!=""`，否则缺 label 的残留 series 会聚出"100% CPU 幽灵节点"。
20. **低流量告警必须加绝对量门槛**：0.07 QPS 服务错 1 个请求就算 100% 错误率。比例>5% **AND** 错误速率>0.05/s；P95>1s **AND** 流量>0.2 QPS。别靠调高比例阈值（真故障变钝）。
21. **改告警规则三确认**：`/api/v1/rules` 每组 `lastError` 空 / CM 改完**删 pod 重建**（subPath 永不热更）/ ArgoCD 用 **`refresh=hard`**（normal 会拿缓存 revision 报 Synced 但内容没变）。`DeploymentReplicasMismatch` 曾用 `available != spec` 因 node-exporter 伪指标退化成 many-to-many，**从上线起从未成功求值过**——改用 ksm 原生 `kube_deployment_status_replicas_unavailable > 0`。
22. **Loki 2.9 ruler 四坑**（缺一不生效）：API 写规则存 MinIO 重建即丢（要 ConfigMap 挂 `loki-rules`）/ CM key 不能含 `/`（挂到 `/etc/loki/rules/demo/`，key 成文件名）/ 必须 `enable_api: true` + `storage.type: local`（否则扫 rules-temp、managers=0）/ 规则顶层必须 `groups:`（否则 rulefmt.RuleGroups 报错）。
23. **Loki 2.9 + NFS 会 CrashLoop**：`unlinkat .../tsdb-shipper-active/wal/...: directory not empty`，清一次又坏。治本 `-tsdb.shipper.active-index-directory=/tmp/loki-tsdb/active`（**只能 CLI flag，顶层 YAML 写 `tsdb_shipper:` 报 field not found**）+ 挂 emptyDir；WAL 是可重建缓存，权威数据在 MinIO。
24. **ArgoCD operation 卡 Running**（apply 失败后）：`refresh=hard` 无效（阻塞新 revision 获取），**重启 application-controller** 立刻全量 resync。发版静默用 `tools/silence.sh`（容器内 amtool 要显式 `--alertmanager.url`）；别静默 `severity=heartbeat`。
25. **`crictl rmi --prune` 只删无 tag 的 dangling 镜像**，对正在使用的镜像层完全无效（实测清理数 0，8.5G 纹丝不动）。磁盘告警要靠**清理动作与故障形态匹配** + 容量余量，不能指望 prune。
26. **systemd `Environment=` 优先级高于脚本内默认值**。改 systemd 托管脚本的阈值时必须 `sed -i '/^Environment=/d'` 或同步改 service，否则**手动跑生效、timer 自动跑还是老值**。验证一律用 `systemctl start <unit>` + 看日志实际读数，别手动 `bash script.sh`。
27. **containerd root 迁移到别的挂载点**必须加 `containerd.service.d/10-wait-data.conf`（`RequiresMountsFor=/data`），否则该挂载点未挂载时 containerd 会静默写到同路径的空目录，镜像全部「消失」。
28. **保护类脚本的阈值必须严格早于平台硬限**：kubelet 硬驱逐线 = imagefs 可用率低于 15%（即 used > 85%），guard 的 CRIT 必须 ≤80 才来得及动作。CRIT 88 这种「报警线在驱逐线后面」的配置等于没有任何保护。
29. **GitLab push 只能走 port-forward**：`kubectl -n gitlab port-forward svc/gitlab 8081:80` 后 push 到 `http://oauth2:<PAT>@127.0.0.1:8081/root/cluster-bootstrap.git`。用 `192.168.1.51:32137` 会 404——Gateway 按 Host 路由，域名是 `gitlab.local`。
30. **w1 磁盘结构**：根盘 sda 18G(LVM 无剩余 VFree) / **sdb 20G 挂 /data（containerd 已迁此，61%）** / sdc 15G 挂 /var/log/custom_logs（空）。根分区 2026-11-24 从 82% 降到 46%。
31. **PDB 三档语义**：A 保护型（多副本 `minAvailable:N-1`）/ B 刹车型（单副本但不可中断 `minAvailable:1` → allowed=0，故意卡住 drain 逼人工介入）/ C 明确不加（单副本可重建，**清单里点名写清**防被人"顺手补全"成伪保护）。全集群 11 条见 `platform/pdb/pdbs.yaml`。
32. **验证 PDB 只能用 Eviction API**：`kubectl drain --dry-run=server` 在此版本不生效（超时无输出）；`kubectl create/replace --raw .../eviction` 也不行（kubectl 不认 Eviction kind）。正解 `kubectl proxy` 后 `curl -X POST /api/v1/namespaces/<ns>/pods/<pod>/eviction`，返回 429=被拦、201=放行。**PDB 只挡自愿中断，vmrun stop/断电完全不挡。**
33. **kube-state-metrics 的 ClusterRole 曾经完全不在 Git 里**（手工建的孤儿资源），且漏 7 类资源 → 指标静默缺失而看板不报错。2026-11-25 已补 11 组规则入库 `platform/monitoring/clusterrole-kube-state-metrics.yaml`。**改 RBAC 后必须重启 KSM Pod**（informer backoff），生效证据 = `kube_storageclass_info` 从 0 条变 1 条。教训：**RBAC 缺失不让监控挂，只让监控静默变瞎**。
34. **⚠️ w1 重启后 linkerd-init 永久失败（2026-11-25，未定位）**：新 netns 里 `iptables-save (legacy)` 报 `Cannot initialize: Permission denied (you must be root)`，**privileged 也复现**（排除 capability）。11 项对比全排除（镜像 digest/内核/containerd config/securityContext/xtables.lock/sysctl/host 侧 legacy/netns 内表/calico/taint），补 `xt_owner`+`xt_REDIRECT` 模块也无效。**存量 40 个注入 Pod 正常，只有新建的失败**。规避：proxy-injector 加 `nodeAffinity NotIn k8s-worker1` + 控制面 toleration → 落 m1。**w1 现在不能承接任何新建 linkerd 注入 Pod（不能滚动更新/扩容）**，下次维护窗口第一件事是重启 w1 验证。
35. **Unknown 状态 Pod 必须强删才会重建**：VM 硬关机后 Pod 卡 `Unknown`，而 **Deployment 认为副本还在，不会创建新 Pod**，表现为"工作负载副本数 0 但看起来有 Pod"。`kubectl delete pod --grace-period=0 --force` 才行。
36. **GitLab 是慢启动单体**：reconfigure 需 ~5 分钟，而默认 liveness 10s 超时会连杀 3 次进重启循环。必须给 `initialDelaySeconds ≥ 300`。重启 GitLab 后别急着判断失败，先 `gitlab-ctl status` 看内部服务是否全 run。
37. **VMware Workstation 无法命令行热加盘**：创建 vmdk + 改 vmx 后，**Workstation 启动时会用缓存覆盖 vmx**（vmx 恢复原大小，vmware.log 里连 `scsi0:3` 都没有），guest 扫描 SCSI 总线也看不到新盘。必须走 GUI（VM > Settings > Add）或在完全脱离 GUI 的状态下改。w1 的 30G 盘 `w1-data2.vmdk` 已创建待添加。

## 待办

**🔴 最高优先级（11-25 事故遗留）**
- **w1 不能承接新建 linkerd 注入 Pod**（见坑 #34）。任何部署到 w1 的注入负载都会 Init:Error。下次维护窗口第一件事：重启 w1 并用测试 Pod 验证 `iptables-save` 是否恢复；若仍失败则转向"w1 长期不承载注入负载"方案。
- **w1 的 30G 新盘待 GUI 添加**（`F:\VMs\w1\w1-data2.vmdk` 已创建，见坑 #37）。

**容量与可用性（11-24 审计，11-25 部分完成）**
- **w1 `/data` 12G/20G（61%）**，已由 kubelet `imageGC 70/60` 兜住（三节点均改），稳定在 60-70%。长期仍需扩盘或把 CI Runner 迁出 w1。
- ~~CPU requests w2 100%~~ → **已解除**：requests 瘦身后 w2 86%（释放 280m）。master1 仍 94%，且 `limits 1800m < requests 1890m` 语义倒挂（需 Kyverno 校验 `requests <= limits`）。
- ~~PDB 仅 1 条~~ → **已补齐 10 条**（6 A 档 + 4 B 档）。剩余动作：单副本关键组件（prometheus/grafana/argocd-server/sealed-secrets）想真正高可用仍需多副本，PDB 只能保证"维护时不静默杀"。
- 单故障域：3 台 VM 在同一台 i5-13400F 上，物理机宕 = 全站挂（架构性，改不了）。

**其他**
**linkerd-identity-issuer 2027-07-10 到期**（到期 mTLS 全断；已有 cert 告警兜底）｜MinIO `minioadmin`｜VM SSH `tmsxj/123`｜alpine 3.19 EOL｜`nginx-base` 补丁镜像按月重建推进 tag。
已完成（11-24，勿再列待办）：gateway-tls SealedSecret 纳管 ✅｜Argo Rollouts 金丝雀 ✅｜证书到期监控 ✅｜Kyverno 准入 ✅｜故障注入演练 ✅｜**四项业务负载实证** ✅（`sre-evidence` ns：MySQL 主从+Redis / MQTT 50 连接 / blackbox 双路拨测 / SLO burn-rate，详见 RUNBOOK §14-18）｜**w1 磁盘压力根治** ✅（guard v2 + containerd 迁 /data，82%→46%，RUNBOOK §19）。
不做：HA 多 master。

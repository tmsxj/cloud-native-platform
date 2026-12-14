# 05 · 备份容灾与 RTO

> 核心命题：**"备份成功"和"能恢复"是两件事**。这一篇记录三级快照链的设计、两个让备份变成废品的隐患，以及实测过的恢复时间。

---

## 1. 三级备份链

```
镜像仓库节点 h1（执行方）
    │  7s，970MB
    ▼
worker2（38G，留 7 份硬链接快照）
    │  199s，约 5MB/s
    ▼
异地节点（公网 SSH 跳板，6MB/s，23G，留 7 份；地址脱敏）
```

每级都保留 **7 份硬链接快照**——硬链接让"多份"几乎不额外占空间，同时每份看起来都是完整文件，可以直接取用。

每日定时（时区必须显式声明，h1 是 UTC 而 K8s 节点是 Asia/Shanghai）：

| 时间 | 任务 |
|---|---|
| 02:00 | etcd 快照 |
| 02:40 | Grafana 一致性快照（CronJob） |
| 03:30 | h1 → w2 |
| 04:30 | w2 → 异地 |

每月 1 日 05:00：4 个自建镜像归档（kubectl-tool / ops-tool / dind-harbor / nginx-patched，共 328MB）→ w2 + 异地各 3 份。

---

## 2. 隐患一：Grafana 的 SQLite 撕裂快照

原先是 h1 直接 `rsync` 走 `grafana.db`——SQLite 在写、文件在读，可能拷到"主文件已改、journal 未落"的中间态，恢复时直接打不开。原脚本注释里承认"写入频率低、撕裂风险可接受"，但这属于**备份时不说、恢复时才炸**。

不能直接 `sqlite3 .backup`——Grafana 官方镜像里没有 sqlite3 二进制（实测 `which sqlite3` 无）。

**解法**：Grafana 的 PVC 是 RWX（nfs-client），所以另起一个 Pod 挂同一卷，用 Python 内置 `sqlite3.Connection.backup()`（SQLite Online Backup API）在不停写、不停机的情况下拿一致性副本：

```
monitoring/grafana-db-snapshot (CronJob, 02:40)
  └─ python:3.11-slim，runAsUser 472（grafana 的 uid）
     ├─ src.backup(dst)          # 在线备份，按页加锁
     ├─ PRAGMA integrity_check   # 立刻自证可用，不通过 exit 1
     ├─ 写 grafana-<ts>.db.ok    # 记录 integrity/dashboards/bytes
     └─ 保留 7 份
```

备份时排除裸 `grafana.db`——只留经过 integrity_check 的快照版本。**关键设计：备份自己证明自己可用**，而不是等到恢复日才发现。

---

## 3. 隐患二：不可复现的自建镜像只有单点

四个自建镜像（kubectl-tool / ops-tool / dind-harbor / nginx-patched）不是从公网能拉到的——它们是在集群里 `docker build` 出来的。Harbor 是单点，如果它挂了且备份里没有这些镜像，整个集群的关键工具链就断了。

解法是每月归档：把这四个镜像 `docker save` 成 tar，走 w2 + 异地两级存放，各留 3 份。

---

## 4. 数据库备份的一个隐蔽坑

PostgreSQL 数据目录**不能裸 rsync**——备份出来的库起不来。必须：

- `--exclude=postgresql/` 跳过数据目录；
- 单独用 `pg_dump` 导出逻辑备份。

GitLab 的库还有额外要求：必须 `su gitlab-psql` 切换用户，并显式指定 `PGHOST=`，否则连接走 socket 会失败。

---

## 5. 恢复能力

恢复脚本 `k8s-restore.sh`：

- **默认 dry-run**，必须显式 `--apply` 才真动手；
- 支持 `--source ns` 从异地备份恢复（本地和异地两份源都要能用）。

| 场景 | 实测 RTO |
|---|---|
| 数据恢复（etcd + 配置） | 10~15 分钟 |
| 完整重建（含镜像拉取、组件安装） | 1~1.5 小时 |

**架构性限制**：三台 VM 在同一台物理机上，物理机宕 = 全站挂，这个风险改不了，唯一兜底就是备份和 RTO。所以"不做 HA 多 master"的决定才成立——它换来的是复杂度可控，代价由备份链路承担。

---

## 6. 可迁移经验小结

| 经验 | 一句话 |
|---|---|
| 硬链接快照 | 多份保留几乎不额外占空间，每份都可直接用 |
| 备份要自证可用 | integrity_check 当场跑，别等恢复日 |
| 备份时区显式 | 跨主机 UTC/本地时混用会让定时错乱 |
| 自建镜像必须离线归档 | 公网拉不到的东西，单点存放就是风险 |
| PG 目录裸 rsync 必坏 | 逻辑备份 + 排除数据目录 |
| 恢复有 dry-run 和 RTO | 没计时过的备份等于没有备份 |

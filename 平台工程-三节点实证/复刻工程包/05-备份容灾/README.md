# 阶段 5 · 备份容灾

> 数据可恢复。三级快照链：etcd → Grafana 一致性快照 → h1→w2 → w2→异地，各留 7 份。

## 本阶段文件

| 文件 | 作用 |
|---|---|
| [new-k8s-backup.sh](./new-k8s-backup.sh) | Layer1 备份 h1→w2：只备不可重建数据，硬链接快照保留 7 份 |
| [new-k8s-restore.sh](./new-k8s-restore.sh) | 恢复（默认 dry-run，须 --apply）：GitLab/Harbor/Grafana/Sealed Secrets |
| [etcd-backup.sh](./etcd-backup.sh) | etcd 快照：m1→本机→h1 三方 md5 核对 |
| [etcd-offsite-sync.sh](./etcd-offsite-sync.sh) | etcd 快照 m1→h1 异地同步，保留 7 份 |
| [backup-cronjobs.yaml](./backup-cronjobs.yaml) | etcd(02:00) / Grafana 一致性快照(02:40) CronJob |

## 关键提示

顺序：GitLab→Harbor→Grafana→Sealed Secrets。PG 目录禁裸 rsync；Grafana 裸库撕裂，只认一致性快照；私钥丢了密文永久解不开。

---

← 返回[复刻工程包首页](../README.md) · 全流程见[00-复刻执行手册](../00-复刻执行手册.md)

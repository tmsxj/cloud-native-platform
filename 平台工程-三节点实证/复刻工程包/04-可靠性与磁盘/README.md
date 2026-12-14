# 阶段 4 · 可靠性与磁盘

> 抗磁盘打爆：水位保护脚本 + containerd 数据迁到独立盘。两个都是踩过事故后加的。

## 本阶段文件

| 文件 | 作用 |
|---|---|
| [disk-guard.sh](./disk-guard.sh) | 磁盘水位保护 v2：WARN72/CRIT80，清 /tmp 大归档 + 镜像 + 日志，暴露 textfile 指标 |
| [migrate-containerd.sh](./migrate-containerd.sh) | containerd 从根盘迁到 /data：预拷贝 + 12 秒切换 + 自动回滚 |

## 关键提示

最大坑：systemd Environment= 覆盖脚本阈值——验证必须 systemctl start 看日志，不能手动 bash。阈值必须早于 kubelet 85% 驱逐线。

---

← 返回[复刻工程包首页](../README.md) · 全流程见[00-复刻执行手册](../00-复刻执行手册.md)

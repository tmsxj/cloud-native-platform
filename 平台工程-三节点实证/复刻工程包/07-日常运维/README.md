# 阶段 7 · 日常运维

> 集群建成后的开关机循环，含开机自愈（修 ErrImagePull、ArgoCD hard refresh、NTP 校验）。

## 本阶段文件

| 文件 | 作用 |
|---|---|
| [startup.sh](./startup.sh) | 开机：启动 VM → 等 SSH/Harbor/API → 自愈 → 验收（Git Bash 跑） |
| [shutdown.ps1](./shutdown.ps1) | 优雅关机：w2→w1→m1→h1，h1 最后停（PowerShell 跑） |

## 关键提示

所有 HTTP 探测必须带 --noproxy '*'（本机 curl 走代理）。刻意不 drain，避免下次开机分布失衡。

---

← 返回[复刻工程包首页](../README.md) · 全流程见[00-复刻执行手册](../00-复刻执行手册.md)

# 阶段 6 · 镜像链路

> 从 US 云主机拉镜像到 h1。单连接跑不满跨洋带宽，用 4 并发字节级分片 + 断点续传 + MD5 校验。

## 本阶段文件

| 文件 | 作用 |
|---|---|
| [h1_pull_from_us.sh](./h1_pull_from_us.sh) | 4 并发分片拉取 → MD5 校验 → gzip/tar 结构校验 → docker load → 推 Harbor |
| [benchmark_concurrency.sh](./benchmark_concurrency.sh) | 并发数压测（N=1/2/4/6/8），实测 N=1 断流、N=4 最优 |
| [usdirect_job.sh](./usdirect_job.sh) | 后台任务控制器：start/list/status/tail/stop，setsid 脱离终端 |

## 关键提示

口令从 HARBOR_PASS 环境变量读（不在脚本里）。国际出口抖动是主导变量，并发数次要；NS 中转轻量套餐带宽硬上限 0.34MB/s。

---

← 返回[复刻工程包首页](../README.md) · 全流程见[00-复刻执行手册](../00-复刻执行手册.md)

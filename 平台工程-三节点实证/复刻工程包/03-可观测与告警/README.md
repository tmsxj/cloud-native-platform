# 阶段 3 · 可观测与告警

> 指标/日志/链路三向关联 + 分级告警 + PDB 可用性基线。配置由 monitoring / pdb 子应用从 Git 同步。

## 本阶段文件

| 文件 | 作用 |
|---|---|
| [monitoring-configmaps.yaml](./monitoring-configmaps.yaml) | AM 路由 / 飞书桥 / Grafana 三向数据源 / Loki / Tempo / otel / Prometheus 规则 / Loki ruler |
| [pdbs.yaml](./pdbs.yaml) | PDB 三档：A 保护型 / B 刹车型 / C 明确不加 |
| [silence.sh](./silence.sh) | 发版静默工具（AM 容器内 amtool），绝不静默 heartbeat |

## 关键提示

关键端口：otel prometheus exporter=8890（8888 被 self-telemetry 占用）。数据源无热加载，改完要 version++ 并删 pod。

---

← 返回[复刻工程包首页](../README.md) · 全流程见[00-复刻执行手册](../00-复刻执行手册.md)

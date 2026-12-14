# 01 · 三层自举与 GitOps 单一真相源

> 核心命题：**一套集群如何做到"删掉后可以按 Git 一字不差重建"**，以及为什么 ArgoCD 绝对不能管理自己的安装。

---

## 1. 问题：能跑 ≠ 能重建

集群建设到中期时，所有组件都在跑，但状态是"只活在终端历史里"——某次调试时手改了 ConfigMap、某次赶时间 `kubectl apply` 了一个临时清单，两周后没人说得清线上到底和 Git 差在哪。这种集群的可靠性是假的：它依赖某个人的记忆。

目标因此定为四件事：**可重建、可观测、可告警、可收敛**。这一篇只讲第一件和第四件。

---

## 2. 设计：三层自举模型

```
Tier0 基础设施
  OS / containerd / kubeadm 引导的 apiserver·etcd·scheduler / Calico
  → 人工 + 模板机脚本；鸡生蛋问题，无法自动化

Tier1 引导壳
  Namespace / 55 个 CRD / StorageClass / RBAC / ArgoCD 本体
  → bootstrap.sh，幂等可重入

Tier2 平台层
  16 个子 Application / 159 个对象
  → ArgoCD app-of-apps（root: platform-root）
```

平台层对象合计 **236 个**，全部进 Git。`bootstrap.sh` 是 Tier1 的入口，装的是"能装 ArgoCD 的最小集合"；ArgoCD 起来之后，由它自己去同步 Tier2。

### 为什么 ArgoCD 不管自己的安装

这是整套设计里最反直觉、也最容易被推翻的一条：

- 如果把 ArgoCD 本体也写成一个 Application，那么要同步 ArgoCD 就得先有 ArgoCD——**死循环**；
- 即使绕过第一步，同步过程中 ArgoCD 自我重启，会造成**自杀式中断**（operation 卡在 Running，应用全部 OutOfSync）；
- 所以 ArgoCD 的安装属于 Tier1，由引导壳脚本负责；它只管 Tier2 及之后的东西。

**面试话术**：*「GitOps 不是把所有东西都塞进 Git 就完了，要先划分边界。管理面本身必须在管理体系之外，否则会出现自举悖论。我的分层是：基础设施人工、引导壳脚本幂等、平台层才交给 ArgoCD。」*

---

## 3. `automated: {}` 的真实语义（坑点）

平台层 16 个子应用统一用 `automated: {}`，它等价于：

| 项 | 实际值 | 后果 |
|---|---|---|
| 自动同步 Git 变更 | ✅ 开 | 改 Git 后自动下发 |
| prune | ❌ 关 | 不会删 Git 里已移除的对象 |
| selfHeal | ❌ 关 | **手动删了组件，只报 OutOfSync，不会自动拉回** |

三个必须知道的细节：

1. **入口类应用绝对不能开 prune**。Envoy Gateway 会按 Gateway 动态生成 `envoy-default-eg-*`；monitoring 会生成 token、PVC、EndpointSlice。开了 prune，这些"控制器自生成的孩子"会被当成多余资源反复删建，网关持续抖动。
2. **`automated: {}` 里不能写 `prune: false`**。YAML bool 的 `false` 会被 `omitempty` 丢掉，等于没写；更糟的是会让应用永久 OutOfSync。正确写法就是留空 `{}`。
3. **selfHeal=false 是主动选择，不是疏漏**。业务演示应用才开了 `{prune: true, selfHeal: true}`——业务代码改了要自动回滚，平台组件则不允许被"自动纠正"掩盖漂移。代价是：删掉组件要人工点 sync（实测 7 秒恢复）。

---

## 4. Secret 分两层

不是所有 Secret 都适合进 Git：

| 类别 | 数量 | 处理方式 |
|---|---|---|
| **不可重建**（丢了就永久丢） | 6 | SealedSecret 密文入 Git，私钥单独保护 |
| 组件自生成并轮转 | 16 | 不进 Git，只在清单 `SECRETS-INVENTORY.md` 里留名字 |

私钥丢失的后果不是"重新生成一个"就能解决——SealedSecret 的密文只能用生成时的私钥解，controller 生成新私钥后，旧密文永久打不开。所以私钥有三份：集群内一个 Secret、镜像仓库节点 `/etc/sealed-secrets/`（0600）、另两个节点/异地各一份快照。

**SealedSecret 的两个易错点**：

- label 必须写在 `spec.template.metadata.labels`，写在顶层不会传递到最终 Secret；
- 接管一个已存在的 Secret 要加 `sealedsecrets.bitnami.com/managed: "true"`，而且**必须重启 controller 才生效**——只改注解不会触发 reconcile。

---

## 5. 漂移治理：为什么手工 kubectl 是红线

Kubernetes 的声明式模型里，"我 apply 了什么"和"Git 里写了什么"必须一致，否则 ArgoCD 的 diff 就失去意义。这套集群的规矩是：**先改 Git，再让 ArgoCD 同步；绝不反向操作**。

踩过的两个真实漂移：

1. **kube-state-metrics 的 ClusterRole 曾经完全不在 Git 里**——是手工建的孤儿资源，而且漏了 storageclass、volumeattachment、ingress 等 7 类资源的读取权限。后果极具迷惑性：监控没挂、看板没报错，只是**某些指标静默缺失**。后来补齐 11 组权限入库、重启 Pod，证据是 `kube_storageclass_info` 从 0 条变成 1 条。
   - 教训：**RBAC 缺失不会让监控崩溃，只会让它静默变瞎**。
2. **Helm 清单原样入 Git 必然永久 OutOfSync**：API server 会丢掉空值（`initContainers: []`、`annotations: {}`），又自动补默认值（`serviceAccount`、`periodSeconds`、`progressDeadlineSeconds`）。解法是"以线上实际值反向补全 Git"，但注意 `emptyDir: {}` / `securityContext` / `resources` 这类**空对象本身就是有效配置，不能删**。

---

## 6. 恢复能力

| 场景 | RTO |
|---|---|
| 数据恢复（etcd + 配置） | 10~15 分钟 |
| 完整重建（含镜像拉取、组件安装） | 1~1.5 小时 |

`bootstrap.sh` 幂等可重入，重复执行不会破坏已装好的东西；恢复脚本支持 `--source` 选择本地或异地备份源，默认是 dry-run，必须显式 `--apply` 才动手。

---

## 7. 可迁移经验小结

| 经验 | 一句话 |
|---|---|
| 分层先于自动化 | 先划清"谁管理谁"，再谈自动化，否则会造出自举悖论 |
| 控制器自生成资源不进 Git | 给这类应用开 prune 等于和控制器对着干 |
| 空 `automated: {}` 是特性 | selfHeal 关掉是有意的，代价要写进文档 |
| Secret 分类 | 只有"不可重建"的才值得加密入 Git |
| RBAC 是静默故障高发区 | 权限缺失表现为指标消失，不是服务报错 |
| 恢复要计时 | 没测过 RTO 的备份等于没有备份 |

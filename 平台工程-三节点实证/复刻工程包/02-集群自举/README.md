# 阶段 2 · 集群自举

> 从裸集群到完整平台层。核心是 bootstrap.sh，它分六步把 ArgoCD 本体和 app-of-apps 拉起来，之后所有组件由 ArgoCD 从 Git 同步。

## 本阶段文件

| 文件 | 作用 |
|---|---|
| [bootstrap.sh](./bootstrap.sh) | 六步总装机脚本：命名空间→CRD→集群级→ArgoCD→仓库凭据→root app |
| [00-prereq_namespaces.yaml](./00-prereq_namespaces.yaml) | 平台层全部命名空间（Tier1 基础设施） |
| [platform-project.yaml](./platform-project.yaml) | AppProject 权限收敛：唯一仓库 + 命名空间白名单 |
| [root-app.yaml](./root-app.yaml) | app-of-apps 根应用：指向 argocd/apps 目录自动创建子应用 |

## 关键提示

前置：GitLab 仓库 + 只读 PAT（export GIT_TOKEN）。铁律：ArgoCD 不管自己安装；CRD 必须 --server-side。

---

← 返回[复刻工程包首页](../README.md) · 全流程见[00-复刻执行手册](../00-复刻执行手册.md)

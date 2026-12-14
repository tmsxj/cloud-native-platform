# 02 · Gateway API 统一入口

> 核心命题：**Ingress NGINX 退役后，2026 年的入口选型怎么做**，以及一个容易被忽略的陷阱——入口类应用为什么禁止自动清理。

---

## 1. 为什么换掉 ingress-nginx

Kubernetes 官方在 2026-03-24 宣布 Ingress NGINX 退役，Ingress API 功能冻结。新集群没有必要再上一个已经被判死刑的组件，所以直接选了：

- **Gateway API v1.6.1**（CRD 由实现内置编译）
- **Envoy Gateway v1.10.0**（vendor 中立、社区活跃，兼容目标 K8s 版本）
- 数据面 Envoy `distroless-v1.40.1`

这套组合与服务网格不冲突：Linkerd 管东西向（服务到服务），Gateway 管南北向（外部到集群），职责互补。

| 组件 | 版本 |
|---|---|
| Gateway API CRD | v1.6.1（EG 安装清单自带 10 个 CRD，无需单独装） |
| Envoy Gateway | v1.10.0 |
| 入口方式 | HTTP NodePort 31030 / HTTPS NodePort 32137 |

---

## 2. 部署要点

官方 `install.yaml`（4.1MB）直接 `kubectl apply --server-side` 会踩坑吗？会——CRD 注解超过 256KB，普通 apply 会报元数据过大。**CRD 必须走 server-side apply**，这是这套栈的一个硬约束。

镜像全部切到内网镜像仓库，控制面加 `control-plane` toleration（否则 master 上起不来）。路由结构是 GatewayClass → Gateway → HTTPRoute，三个 `.local` 域名通过 ReferenceGrant 跨命名空间路由到各自服务。

---

## 3. 最反直觉的一点：按 Host 头路由，IP 直连必 404

Gateway 按 Host 头决定转发到哪个后端。用 IP 访问时 Host 头是 IP，没有任何一条 HTTPRoute 匹配，得到的就是 Envoy 自己的 404——**看起来像"服务挂了"，实际是请求根本没进路由**。

正确访问方式：

```bash
curl --noproxy '*' --resolve argocd.local:32137:192.168.1.51 https://argocd.local:32137
```

两个细节：

- `--resolve` 把域名解析到 NodePort 所在节点，让 Host 头正确；
- `--noproxy '*'` 绕开本机 HTTP 代理，否则会遇到 502/000。

**排障顺序因此变了**：以前收集"服务不可达"，先看 Service/Endpoint；现在**先确认 Host 头对不对**，再看后端。看到 502 或 000，先怀疑自己的出口代理。

---

## 4. 为什么入口类应用禁止 prune

Envoy Gateway 会根据 Gateway 对象**动态生成** `envoy-default-eg-*` 这样的资源；monitoring 命名空间也会生成 token、PVC、EndpointSlice。这些资源不在 Git 里——它们是控制器的输出，不是输入。

如果给 ArgoCD Application 开了 `prune: true`：

1. ArgoCD 对比 Git 与线上，发现这些资源"Git 里没有"；
2. 判定为多余资源，删除；
3. 控制器发现资源缺失，重新生成；
4. 回到第 1 步——**无限删建循环**，表现为网关抖动、连接间歇失败。

所以入口类应用的 `automated` 必须留空 `{}`（prune/selfHeal 都关）。这一条写进了红线清单，属于"后来者最容易顺手补全"的设置。

---

## 5. 可迁移经验小结

| 经验 | 一句话 |
|---|---|
| 退役组件不上新集群 | ingress-nginx 已停，新项目直接 Gateway API |
| CRD 用 server-side apply | 注解超 256KB 是常态 |
| Host 路由改变了排障入口 | 收不到响应先查 Host 头，不是先查 Service |
| 控制器生成物不进 Git | 对这类资源开 prune 等于和控制器对着干 |
| 网络类错误先查本机代理 | 502/000 大概率是出口代理，不是集群 |

# 阶段 1 · 系统基线

> 把裸 VM 变成可用 K8s 节点。这一步的所有脚本都在 root 下跑，且不依赖集群——先做系统层再做集群层。

## 本阶段文件

| 文件 | 作用 |
|---|---|
| [init_clone.sh](./init_clone.sh) | 克隆机去身份化：主机名 / machine-id / SSH host key / 管理公钥 |
| [99-kubernetes-cri.conf](./99-kubernetes-cri.conf) | containerd CRI 配置：SystemdCgroup=true + pause 镜像 + 桥接 iptables |
| [k8s-modules.conf](./k8s-modules.conf) | 内核模块：br_netfilter + overlay，systemd-modules-load 加载 |
| [kubeadm_init_master.sh](./kubeadm_init_master.sh) | master 初始化 + Calico + 输出 join 命令 |
| [kubeadm_join_node.sh](./kubeadm_join_node.sh) | worker 加入集群（显式 --cri-socket） |

## 关键提示

顺序：每台 VM 先 init_clone → 放两个 .conf → master 跑 init → worker 跑 join。

---

← 返回[复刻工程包首页](../README.md) · 全流程见[00-复刻执行手册](../00-复刻执行手册.md)

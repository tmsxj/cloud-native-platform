# ========================================================================
# 【可复刻工程包 · 07-日常运维】shutdown.ps1
# 用途：集群优雅关机（PowerShell 原生调 vmrun，勿用 Git Bash）。顺序 w2→w1→m1→h1，h1 最后停让镜像仓库尽量晚下线。
# 执行位置：Windows PowerShell（-ExecutionPolicy Bypass）。
# 前置条件：VMware Workstation 已装。
# 验证：vmrun list 显示 Total running VMs: 0。
# ⚠️ 说明：刻意不做 drain——避免 Pod 被挤到其他节点导致下次开机分布失衡。
# ========================================================================
# 集群优雅关机（PowerShell 原生调用 vmrun，勿用 Git Bash 调）
# 运行：powershell.exe -ExecutionPolicy Bypass -File "F:\运维\项目管理2026\_集群开关机_20261122\shutdown.ps1"
# 顺序：worker2 -> worker1 -> master -> h1（h1 最后，让镜像仓库尽量晚停）
$vmrun = "F:\VMware-Workstation\vmrun.exe"
$vms = @(
  "F:\VMs\w2\w2.vmx",
  "F:\VMs\w1\w1.vmx",
  "F:\VMs\m1\m1.vmx",
  "F:\VMs\h1\h1.vmx"
)
foreach ($vm in $vms) {
  Write-Host "==> soft-stop $vm"
  & $vmrun stop $vm soft
  if (-not $?) { Write-Host "FAILED: $vm"; break }
}
Write-Host "==> remaining"
& $vmrun list

# offline-pack.ps1
# 离线运行时包导出 / 导入命令行入口；并提供修复计划概览（Plan）。
# 用法：
#   导出： .\offline-pack.ps1 -Mode Export -Ids llamacpp-engine,sdcpp-engine -Dir D:\offline-runtime
#   整目录导出（跳过权重）：追加 -WholeDir
#   导入： .\offline-pack.ps1 -Mode Import -Dir D:\offline-runtime -TargetRoot <装载器目录>
#   计划： .\offline-pack.ps1 -Mode Plan
# 说明：不导出数 GB 模型权重与用户 Token；导入前校验离线清单与逐文件哈希。
param(
    [ValidateSet('Export', 'Import', 'Plan')][string]$Mode = 'Export',
    [string[]]$Ids = @(),
    [Parameter(Mandatory = $true)][string]$Dir,
    [string]$TargetRoot = '',
    [switch]$WholeDir
)

$module = Join-Path $PSScriptRoot 'RuntimeBootstrap.ps1'
if (-not (Test-Path -LiteralPath $module)) { throw "RuntimeBootstrap.ps1 不存在：$module" }
. $module

if ($Mode -eq 'Export') {
    if ($Ids.Count -eq 0) { throw '导出时需用 -Ids 指定 manifest 中登记的组件 id' }
    $res = Export-RtOfflinePackage -Ids $Ids -DestDir $Dir -WholeDir:$WholeDir
    Write-Host ("导出完成：{0} 个文件 -> {1}" -f $res.Entries.Count, $res.ManifestPath)
    if ($res.Skipped.Count -gt 0) { $res.Skipped | ForEach-Object { Write-Host ("跳过：" + $_) } }
} elseif ($Mode -eq 'Import') {
    $res = Import-RtOfflinePackage -OfflineDir $Dir -InstallState (Get-RtInstallState) -TargetRoot $TargetRoot
    if ($res.Ok) {
        Write-Host "导入完成：全部组件校验并原子安装成功。"
    } else {
        $res.Failed | ForEach-Object { Write-Host ("失败：" + $_.Id + " / " + $_.Reason) }
        exit 1
    }
} else {
    # Plan：无当前模型计划时输出组件就绪概览 + 修复任务队列 + 可用动作。
    $state = Get-RtInstallState
    $man = Get-RtManifest
    foreach ($c in @($man.components)) {
        $st = Get-RtEffectiveComponentStatus -Comp $c -InstallState $state
        Write-Host (' - {0} [{1}] {2}' -f $c.id, $c.category, $st)
    }
    $rp = Get-ModelRepairPlan $null $null
    Write-Host ''
    Write-Host (Format-RtQueueSummary $rp)
    Write-Host ''
    Write-Host '可用动作：'
    foreach ($a in (Get-RtUIActions $null)) { Write-Host (' - ' + $a.Label + '（' + $a.Action + '）') }
}

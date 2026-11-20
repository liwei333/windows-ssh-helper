# SSH 连接助手 - 卸载脚本
# 删除桌面快捷方式与本工具添加的防火墙规则，并恢复 sshd 原始服务设置。
# 保留：sshd 服务、主机密钥、sshd_config、authorized_keys、日志与基线记录（供追溯）。

param([switch]$KeepServiceSettings)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-IsAdmin)) {
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'))
    if ($KeepServiceSettings) { $argList += '-KeepServiceSettings' }
    $p = Start-Process -FilePath (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList $argList -Verb RunAs -PassThru
    $p.WaitForExit()
    exit $p.ExitCode
}

$desktop = [Environment]::GetFolderPath('Desktop')
$lnk = Join-Path $desktop 'SSH 连接助手.lnk'
if (Test-Path -LiteralPath $lnk) {
    Remove-Item -LiteralPath $lnk -Force
    Write-Host "已删除桌面快捷方式：$lnk"
}

if (-not $KeepServiceSettings) {
    $restore = Join-Path $root 'Restore-OriginalSettings.ps1'
    if (Test-Path -LiteralPath $restore) {
        & (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') -NoProfile -ExecutionPolicy Bypass -File $restore -NoElevate
    }
} else {
    Write-Host '按要求保留 sshd 服务设置（未回退）。'
}

Write-Host ''
Write-Host '卸载完成：程序文件仍在原目录，可手动删除整个工具目录。'
Write-Host 'sshd 服务、主机密钥、sshd_config、authorized_keys 均未删除。'

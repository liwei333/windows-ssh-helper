# SSH 连接助手 - 回退脚本
# 作用：把 sshd 启动类型和失败恢复恢复到安装前记录（config\baseline.json），
#       并删除本助手添加的防火墙规则。
# 不会删除 sshd 服务、主机密钥、sshd_config、authorized_keys，也不改动既有防火墙规则。

param([switch]$NoElevate)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-IsAdmin) -and -not $NoElevate) {
    Write-Host '回退需要管理员权限，正在请求 UAC…'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'))
    $p = Start-Process -FilePath (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList $argList -Verb RunAs -PassThru
    $p.WaitForExit()
    Write-Host '回退脚本已结束。'
    exit $p.ExitCode
}

$resultFile = Join-Path $env:TEMP ('sshhelper-restore-' + [guid]::NewGuid().ToString('N') + '.json')
$elevArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + (Join-Path $root 'SshHelper.Elevated.ps1') + '"'), '-Action', 'RestoreBaseline', '-ResultFile', ('"' + $resultFile + '"'))
$ep = Start-Process -FilePath (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList $elevArgs -PassThru -WindowStyle Hidden
$ep.WaitForExit()

if (Test-Path -LiteralPath $resultFile) {
    $j = [System.IO.File]::ReadAllText($resultFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue
    Write-Host $j.message
    foreach ($d in $j.details) { Write-Host ('  - ' + $d) }
    if (-not $j.success) { exit 1 }
} else {
    Write-Host '回退脚本未返回结果。' -ForegroundColor Red
    exit 1
}

Write-Host ''
Write-Host '注意：sshd 服务本身、主机密钥、sshd_config、authorized_keys 均未被删除或修改；'
Write-Host '      桌面快捷方式如需移除，请手动删除「SSH 连接助手.lnk」或运行 Uninstall-SshHelper.ps1。'
exit 0

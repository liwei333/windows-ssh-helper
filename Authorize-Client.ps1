# SSH 连接助手 - 便捷授权入口（可选，命令行方式）
# 用法：右键「使用 PowerShell 运行」，或在终端中执行：
#    powershell -ExecutionPolicy Bypass -File .\Authorize-Client.ps1 -ClientIp 192.168.96.31

param(
    [Parameter(Mandatory = $true)]
    [string]$ClientIp,
    [string]$Ports = ''
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$libDir = Join-Path $root 'lib'
. (Join-Path $libDir 'SshHelper.Common.ps1')
. (Join-Path $libDir 'SshHelper.Admin.ps1')
$settings = Get-HelperSettings

$err = Test-ClientIpv4 -Ip $ClientIp
if ($err) { Write-Host $err -ForegroundColor Red; exit 1 }

if (-not $Ports) {
    $listener = Get-SshdListenerSnapshot -Service (Get-ServiceSnapshot)
    $Ports = (@($listener.AllPorts) -join ',')
}
if (-not $Ports) { $Ports = '22' }

if (-not (Test-IsAdmin)) {
    Write-Host '正在请求管理员权限（UAC）…'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'), '-ClientIp', $ClientIp, '-Ports', $Ports)
    try {
        $p = Start-Process -FilePath (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList $argList -Verb RunAs -PassThru -ErrorAction Stop
    } catch {
        Write-Host '已取消管理员授权，未修改防火墙。' -ForegroundColor Yellow
        exit 1
    }
    $p.WaitForExit()
    exit $p.ExitCode
}

$changes = New-Object System.Collections.ArrayList
$results = Add-ClientAuthorization -ClientIp $ClientIp -Ports @($Ports -split ',' | ForEach-Object { [int]$_.Trim() }) -RulePrefix $settings.rulePrefix -RuleGroup $settings.ruleGroup -Profiles $settings.profile -Changes $changes
foreach ($c in $changes) { Write-Host $c }
foreach ($r in $results) { Write-Host ("[端口 " + $r.Port + '] ' + $r.Message) }
exit 0

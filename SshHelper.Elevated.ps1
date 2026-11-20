# SSH 连接助手 - 提权执行脚本（由主程序通过标准 UAC 启动）
# 只执行明确的系统设置操作，并把结果写入 JSON 供主程序读取。

param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('EnsureService', 'AddClient', 'RevokeHelperRules', 'RestoreBaseline')]
    [string]$Action,

    [string]$ResultFile = '',
    [string]$ClientIp = '',
    [string]$Ports = '',

    # 安装时使用
    [switch]$ConfigureOnly,
    [switch]$InstallMode
)

$ErrorActionPreference = 'Stop'
$script:Root = $PSScriptRoot
$script:LibDir = Join-Path $script:Root 'lib'
. (Join-Path $script:LibDir 'SshHelper.Common.ps1')
. (Join-Path $script:LibDir 'SshHelper.Admin.ps1')

$script:Settings = Get-HelperSettings
$changes = New-Object System.Collections.ArrayList
$success = $false
$message = ''

function Write-Result {
    param([bool]$Ok, [string]$Msg)
    $payload = [ordered]@{
        success   = $Ok
        message   = $Msg
        action    = $Action
        computer  = [Environment]::MachineName
        timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz')
        elevated  = (Test-IsAdmin)
        details   = @($changes)
    }
    $json = $payload | ConvertTo-Json -Depth 6
    if ($ResultFile) {
        [System.IO.File]::WriteAllText($ResultFile, $json, (New-Object System.Text.UTF8Encoding($false)))
    }
    Write-Output $json
}

try {
    if (-not (Test-IsAdmin)) { throw '提权失败：当前进程不是管理员权限。' }

    switch ($Action) {
        'EnsureService' {
            [void]$changes.Add('开始检查 sshd 服务设置（目标：开机自动启动 + 失败自动恢复 + 服务运行）。')
            $null = Set-SshdAutostart -Changes $changes
            $null = Set-SshdFailureRecovery -Changes $changes
            $running = Start-SshdServiceIfNeeded -Changes $changes
            $final = Get-SshdServiceConfig
            if ($final.StartCode -ne 2) { throw "校验失败：sshd 启动类型不是自动（当前 $($final.StartCode)）。" }
            if ($final.FailureReset -ne 86400) { throw "校验失败：sshd 失败恢复未生效（重置周期 $($final.FailureReset)）。" }
            if (-not $running) { throw 'sshd 服务仍未运行，请查看系统事件日志或服务依赖。' }
            $success = $true
            $message = 'sshd 已设置为开机自动启动并配置失败恢复，当前服务正在运行。'
            Write-AdminLog ("EnsureService 完成：" + ($changes -join ' | '))
        }

        'AddClient' {
            $portList = @()
            foreach ($p in ($Ports -split ',')) {
                if ($p.Trim() -match '^\d+$') { $portList += [int]$p.Trim() }
            }
            if ($portList.Count -eq 0) { $portList = @(22) }
            [void]$changes.Add("准备为客户端 $ClientIp 添加 SSH 入站授权（TCP 端口 " + ($portList -join ',') + '）。')
            $results = Add-ClientAuthorization -ClientIp $ClientIp -Ports $portList -RulePrefix $script:Settings.rulePrefix -RuleGroup $script:Settings.ruleGroup -Profiles $script:Settings.profile -Changes $changes
            $added = @($results | Where-Object { $_.Action -eq 'added' })
            $success = $true
            if ($added.Count -gt 0) {
                $message = "已新增 " + $added.Count + " 条授权规则（来源 $ClientIp）。既有规则与来源保持不变。"
            } else {
                $message = "未新增规则：$ClientIp 的访问已被现有规则覆盖。"
            }
            Write-AdminLog ("AddClient $ClientIp：" + ($changes -join ' | '))
        }

        'RevokeHelperRules' {
            [void]$changes.Add('开始删除本助手添加的防火墙规则（不动既有规则）。')
            $null = Remove-HelperRules -RulePrefix $script:Settings.rulePrefix -Changes $changes
            $success = $true
            $message = '已删除本助手添加的防火墙规则，既有规则未受影响。'
            Write-AdminLog ("RevokeHelperRules：" + ($changes -join ' | '))
        }

        'RestoreBaseline' {
            $baselinePath = Join-Path $script:Root 'config\baseline.json'
            if (-not (Test-Path -LiteralPath $baselinePath)) { throw "未找到基线文件：$baselinePath" }
            $baseline = [System.IO.File]::ReadAllText($baselinePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            [void]$changes.Add('按安装前基线恢复 sshd 服务设置。')

            $scExe = Join-Path $env:WINDIR 'System32\sc.exe'
            $current = Get-SshdServiceConfig

            # 启动类型：优先使用安装时记录的数值，兼容只有文本的旧基线
            $origStart = -1
            if ($null -ne $baseline.service.PSObject.Properties['startCode'] -and $null -ne $baseline.service.startCode) {
                $origStart = [int]$baseline.service.startCode
            } else {
                $text = [string]$baseline.service.startType
                $origStart = switch ($text) { 'Automatic' { 2 } 'Manual' { 3 } 'Disabled' { 4 } 'Boot' { 0 } 'System' { 1 } default { -1 } }
            }

            if ($origStart -eq 3) {
                $r = Invoke-NativeText -FilePath $scExe -Arguments @('config', 'sshd', 'start=', 'demand')
                if ($r.ExitCode -ne 0) { throw ('恢复启动类型失败：' + $r.StdOut + ' ' + $r.StdErr) }
                [void]$changes.Add("sshd 启动类型：$($current.StartCode) → 3（手动，安装前状态）。")
            } elseif ($origStart -eq 4) {
                $r = Invoke-NativeText -FilePath $scExe -Arguments @('config', 'sshd', 'start=', 'disabled')
                if ($r.ExitCode -ne 0) { throw ('恢复启动类型失败：' + $r.StdOut + ' ' + $r.StdErr) }
                [void]$changes.Add("sshd 启动类型：$($current.StartCode) → 4（已禁用，安装前状态）。")
            } elseif ($origStart -eq 2) {
                $r = Invoke-NativeText -FilePath $scExe -Arguments @('config', 'sshd', 'start=', 'auto')
                [void]$changes.Add("安装前启动类型已是自动，保持为 2。")
            } else {
                [void]$changes.Add("未能从基线确定安装前启动类型（原始记录：$($baseline.service.startType)），启动类型保持不变。")
            }

            # 失败恢复：优先按基线中的结构化动作恢复
            $restored = $false
            if ($null -ne $baseline.service.PSObject.Properties['failureActions'] -and @($baseline.service.failureActions).Count -gt 0) {
                $acts = @()
                foreach ($a in @($baseline.service.failureActions)) {
                    $kind = [string]$a.type
                    $delay = [int]$a.delayMs
                    $acts += switch ($kind) { 'Restart' { "restart/$delay" } 'RunCommand' { "run/$delay" } default { "//$delay" } }
                }
                $reset = [int]$baseline.service.failureReset
                $r = Invoke-NativeText -FilePath $scExe -Arguments @('failure', 'sshd', 'reset=', [string]$reset, 'actions=', ($acts -join '/'))
                if ($r.ExitCode -ne 0) { throw ('恢复失败恢复设置失败：' + $r.StdOut + ' ' + $r.StdErr) }
                [void]$changes.Add("sshd 失败恢复：已恢复为安装前设置（" + ($acts -join '/') + "，重置 $reset 秒）。")
                $restored = $true
            }
            if (-not $restored) {
                $r = Invoke-NativeText -FilePath $scExe -Arguments @('failure', 'sshd', 'reset=', '0', 'actions=', '')
                if ($r.ExitCode -ne 0) { throw ('清空失败恢复设置失败：' + $r.StdOut + ' ' + $r.StdErr) }
                [void]$changes.Add('sshd 失败恢复：基线显示安装前未配置，已清空失败恢复动作。')
            }

            $removed = @(Remove-HelperRules -RulePrefix $script:Settings.rulePrefix -Changes $changes)
            $success = $true
            $message = '已恢复 sshd 服务启动类型与失败恢复设置，并删除本助手添加的防火墙规则。'
            Write-AdminLog ("RestoreBaseline：" + ($changes -join ' | '))
        }
    }
} catch {
    $success = $false
    $message = '操作失败：' + $_.Exception.Message
    [void]$changes.Add('错误详情：' + $_.Exception.Message)
    Write-AdminLog ("失败 [$Action]：" + $_.Exception.Message)
}

if (-not $success) {
    try {
        if ($ResultFile) {
            $payload = [ordered]@{
                success   = $false
                message   = $message
                action    = $Action
                computer  = [Environment]::MachineName
                timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz')
                elevated  = (Test-IsAdmin)
                details   = @($changes)
            }
            [System.IO.File]::WriteAllText($ResultFile, ($payload | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
        }
    } catch { }
    exit 2
}

try {
    if ($ResultFile) {
        $payload = [ordered]@{
            success   = $true
            message   = $message
            action    = $Action
            computer  = [Environment]::MachineName
            timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz')
            elevated  = (Test-IsAdmin)
            details   = @($changes)
        }
        [System.IO.File]::WriteAllText($ResultFile, ($payload | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
    }
} catch { }
exit 0

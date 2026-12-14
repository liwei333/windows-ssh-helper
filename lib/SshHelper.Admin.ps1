# SSH 连接助手 - 管理员操作库（需要管理员权限）
# 只做：服务启动类型、失败恢复、启动服务、按需添加 SSH 入站授权规则。
# 不触碰 sshd_config、主机密钥、authorized_keys，不修改既有防火墙规则内容。
# 说明：所有读取都走注册表或独立进程，避免受系统显示语言与 $ErrorActionPreference 影响。

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-AdminLog {
    param([string]$Message)
    try {
        $dir = Join-Path (Get-HelperRoot) 'logs'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $line = '{0}  {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
        Add-Content -LiteralPath (Join-Path $dir 'admin.log') -Value $line -Encoding UTF8
    } catch { }
}

function Get-ServiceRegistryConfig {
    param([string]$ServiceName = 'sshd')
    $info = [pscustomobject]@{
        Exists         = $false
        StartCode      = -1
        FailureReset   = -1
        FailureActions = @()
        Error          = $null
    }
    $path = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
    try {
        $key = Get-ItemProperty -Path $path -ErrorAction Stop
        $info.Exists = $true
        $info.StartCode = [int]$key.Start
        $raw = $key.FailureActions
        if ($null -ne $raw) {
            $bytes = [byte[]]@($raw)
            if ($bytes.Length -ge 20) {
                $info.FailureReset = [int][System.BitConverter]::ToUInt32($bytes, 0)
                $count = [int][System.BitConverter]::ToUInt32($bytes, 12)
                $maxBySize = [int][math]::Floor(($bytes.Length - 16) / 8)
                if ($count -lt 0 -or $count -gt $maxBySize) { $count = $maxBySize }
                if ($count -gt 0) {
                    $start = $bytes.Length - ($count * 8)
                    $acts = @()
                    for ($i = 0; $i -lt $count; $i++) {
                        $off = $start + ($i * 8)
                        $type = [System.BitConverter]::ToUInt32($bytes, $off)
                        $delay = [System.BitConverter]::ToUInt32($bytes, $off + 4)
                        $acts += [pscustomobject]@{ Index = ($i + 1); Type = [int]$type; DelayMs = [int]$delay }
                    }
                    $info.FailureActions = $acts
                }
            }
        }
    } catch {
        $info.Exists = $false
        $info.Error = $_.Exception.Message
    }
    return $info
}

function Get-SshdServiceConfig {
    $svc = [pscustomobject]@{
        Exists         = $false
        Status         = 'Unknown'
        StartCode      = -1
        FailureReset   = -1
        FailureActions = @()
        RawQc          = ''
        RawQfailure    = ''
    }
    try {
        $s = Get-Service -Name 'sshd' -ErrorAction Stop
        $svc.Exists = $true
        $svc.Status = [string]$s.Status
    } catch { return $svc }

    $reg = Get-ServiceRegistryConfig -ServiceName 'sshd'
    if ($reg.Exists) {
        $svc.StartCode = $reg.StartCode
        $svc.FailureReset = $reg.FailureReset
        $svc.FailureActions = @($reg.FailureActions)
    }

    $scExe = Join-Path $env:WINDIR 'System32\sc.exe'
    $qc = Invoke-NativeText -FilePath $scExe -Arguments @('qc', 'sshd')
    $svc.RawQc = $qc.StdOut
    if ($svc.StartCode -lt 0 -and $qc.StdOut -match 'START_TYPE\s*:\s*(\d+)') {
        $svc.StartCode = [int]$Matches[1]
    }
    $qf = Invoke-NativeText -FilePath $scExe -Arguments @('qfailure', 'sshd')
    $svc.RawQfailure = $qf.StdOut
    return $svc
}

function Get-StartTypeText {
    param([int]$Code)
    switch ($Code) {
        2 { return '自动' }
        3 { return '手动' }
        4 { return '已禁用' }
        0 { return '引导启动' }
        1 { return '系统启动' }
        default { return "未知($Code)" }
    }
}

function Set-SshdAutostart {
    <#
      将 sshd 设置为自动启动（START_TYPE = 2）。
      已符合时不重复修改。
    #>
    param([System.Collections.ArrayList]$Changes)
    $info = Get-SshdServiceConfig
    if (-not $info.Exists) { throw '未找到 sshd 服务，无法设置开机自动启动。' }
    if ($info.StartCode -eq 2) {
        [void]$Changes.Add('sshd 启动类型已经是「自动」，未重复修改。')
        return (Get-SshdServiceConfig)
    }
    $scExe = Join-Path $env:WINDIR 'System32\sc.exe'
    $res = Invoke-NativeText -FilePath $scExe -Arguments @('config', 'sshd', 'start=', 'auto')
    if ($res.ExitCode -ne 0) { throw ('设置 sshd 启动类型失败：' + $res.StdOut + ' ' + $res.StdErr) }
    $after = Get-SshdServiceConfig
    if ($after.StartCode -ne 2) { throw "设置后启动类型仍不是自动（当前 $($after.StartCode)）。" }
    [void]$Changes.Add('sshd 启动类型：' + (Get-StartTypeText $info.StartCode) + ' → 自动（开机自动启动）。')
    return $after
}

function Set-SshdFailureRecovery {
    <#
      失败恢复：第 1/2/3 次失败分别等待 60/120/300 秒后重启，24 小时后计数重置。
      已符合时不重复配置。
    #>
    param([System.Collections.ArrayList]$Changes)
    $desiredDelays = @(60000, 120000, 300000)
    $desiredReset = 86400
    $info = Get-SshdServiceConfig
    if (-not $info.Exists) { throw '未找到 sshd 服务，无法配置失败恢复。' }

    $currentDelays = @($info.FailureActions | Where-Object { $_.Type -eq 1 } | ForEach-Object { $_.DelayMs })
    $matches = ($currentDelays.Count -eq 3 -and $info.FailureReset -eq $desiredReset)
    if ($matches) {
        for ($i = 0; $i -lt 3; $i++) { if ($currentDelays[$i] -ne $desiredDelays[$i]) { $matches = $false } }
    }
    if ($matches) {
        [void]$Changes.Add('sshd 失败恢复已符合预期（60/120/300 秒重启，24 小时重置计数），未重复配置。')
        return (Get-SshdServiceConfig)
    }

    $scExe = Join-Path $env:WINDIR 'System32\sc.exe'
    $res = Invoke-NativeText -FilePath $scExe -Arguments @('failure', 'sshd', 'reset=', [string]$desiredReset, 'actions=', 'restart/60000/restart/120000/restart/300000')
    if ($res.ExitCode -ne 0) { throw ('配置 sshd 失败恢复失败：' + $res.StdOut + ' ' + $res.StdErr) }
    $after = Get-SshdServiceConfig
    $afterDelays = @($after.FailureActions | Where-Object { $_.Type -eq 1 } | ForEach-Object { $_.DelayMs })
    if ($afterDelays.Count -lt 1 -or $after.FailureReset -ne $desiredReset) {
        throw "配置后未读到预期的失败恢复设置（重置周期 $($after.FailureReset)，动作 $($afterDelays -join ',')）。"
    }
    $beforeText = if ($currentDelays.Count -gt 0) { (($currentDelays | ForEach-Object { [int]($_ / 1000) }) -join '/') + ' 秒' } else { '未配置' }
    $afterText = (($afterDelays | ForEach-Object { [int]($_ / 1000) }) -join '/') + ' 秒'
    [void]$Changes.Add("sshd 失败恢复：$beforeText → $afterText 重启，重置周期 $($after.FailureReset) 秒（24 小时）。")
    return $after
}

function Start-SshdServiceIfNeeded {
    param([System.Collections.ArrayList]$Changes, [string]$Reason = '')
    $svc = Get-Service -Name 'sshd' -ErrorAction Stop
    if ($svc.Status -eq 'Running') {
        [void]$Changes.Add('sshd 服务已在运行，未重启。')
        return $true
    }
    $tag = if ($Reason) { "sshd 服务未运行（$($svc.Status)，$Reason）" } else { "sshd 服务未运行（$($svc.Status)）" }
    try {
        Start-Service -Name 'sshd' -ErrorAction Stop
    } catch {
        [void]$Changes.Add("$tag，尝试启动失败：" + $_.Exception.Message)
        return $false
    }
    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline) {
        if ((Get-Service -Name 'sshd').Status -eq 'Running') {
            [void]$Changes.Add("$tag，已启动，当前状态：正在运行。")
            return $true
        }
        Start-Sleep -Milliseconds 400
    }
    $now = (Get-Service -Name 'sshd').Status
    [void]$Changes.Add("$tag，已发出启动请求，当前状态：$now。")
    return ($now -eq 'Running')
}

# ---------------------------------------------------------------- 防火墙授权

function Get-Ipv4AsNumber {
    param([string]$Ip)
    $b = ([System.Net.IPAddress]::Parse($Ip)).GetAddressBytes()
    return ([int64]$b[0] * 16777216) + ([int64]$b[1] * 65536) + ([int64]$b[2] * 256) + [int64]$b[3]
}

function Test-ClientIpv4 {
    param([string]$Ip)
    if ([string]::IsNullOrWhiteSpace($Ip)) { return '请输入客户端 IPv4 地址。' }
    $t = $Ip.Trim()
    if ($t -notmatch '^\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}$') { return '格式不正确，请输入形如 192.168.1.100 的 IPv4 地址。' }
    $parsed = $null
    if (-not [System.Net.IPAddress]::TryParse($t, [ref]$parsed)) { return '不是有效的 IPv4 地址。' }
    $b = $parsed.GetAddressBytes()
    if ($b.Length -ne 4) { return '仅支持 IPv4 地址。' }
    if ($b[0] -eq 0) { return '不能使用 0.0.0.0/8 网段地址。' }
    if ($b[0] -eq 127) { return '不能使用回环地址（127.x.x.x）。' }
    if ($b[0] -ge 224) { return '不能使用组播或保留地址（224.0.0.0 及以上）。' }
    if ($t -eq '255.255.255.255') { return '不能使用广播地址。' }
    return $null
}

function Get-SshdExecutablePath {
    $p = Join-Path $env:WINDIR 'System32\OpenSSH\sshd.exe'
    if (Test-Path -LiteralPath $p) { return $p }
    try {
        $key = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\sshd' -ErrorAction Stop
        if ($key.ImagePath) { return ([string]$key.ImagePath -replace '^"|"$', '') }
    } catch { }
    return $null
}

function Get-FirewallRuleStore {
    <#
      返回规则存储中的全部入站允许规则（已解析）。
      不依赖 Get-NetFirewallRule，避免受限权限与系统语言问题。
    #>
    $regPath = 'HKLM:\SYSTEM\CurrentControlSet\Services\SharedAccess\Parameters\FirewallPolicy\FirewallRules'
    $rules = New-Object System.Collections.ArrayList
    try {
        $props = Get-ItemProperty -Path $regPath -ErrorAction Stop
        foreach ($prop in $props.PSObject.Properties) {
            if ($prop.Name -like 'PS*') { continue }
            $fields = @{}
            foreach ($part in ([string]$prop.Value -split '\|')) {
                if ($part -match '^([A-Za-z0-9]+)=(.*)$') { $fields[$Matches[1]] = $Matches[2] }
            }
            [void]$rules.Add([pscustomobject]@{ Name = $prop.Name; Fields = $fields; Raw = [string]$prop.Value })
        }
    } catch { }
    return @($rules)
}

function Test-RuleAllowsPort {
    param($Fields, [int]$Port)
    $appMatch = ([string]$Fields['App']) -match 'sshd\.exe'
    $portMatch = $false
    $lport = [string]$Fields['LPort']
    if ($lport) {
        foreach ($it in ($lport -split ',')) {
            $t = $it.Trim()
            if ($t -match '^(\d+)$' -and [int]$Matches[1] -eq $Port) { $portMatch = $true }
            elseif ($t -match '^(\d+)-(\d+)$' -and $Port -ge [int]$Matches[1] -and $Port -le [int]$Matches[2]) { $portMatch = $true }
            elseif ($t -in @('Any', '*')) { $portMatch = $true }
        }
    }
    return [pscustomobject]@{ Matched = ($portMatch -or $appMatch); AppMatch = $appMatch; PortMatch = $portMatch }
}

function Test-PortSourceAlreadyAllowed {
    <#
      判断指定端口是否已存在启用中的入站允许规则，且来源覆盖 $ClientIp。
      用于避免重复添加相同授权。
    #>
    param([string]$ClientIp, [int]$Port)
    foreach ($rule in (Get-FirewallRuleStore)) {
        $f = $rule.Fields
        if ($f['Dir'] -ne 'In' -or $f['Action'] -ne 'Allow') { continue }
        if ($f['Active'] -and $f['Active'] -ne 'TRUE') { continue }
        if ($f['Protocol'] -and $f['Protocol'] -notin @('6', '256')) { continue }
        $m = Test-RuleAllowsPort -Fields $f -Port $Port
        if (-not $m.Matched) { continue }
        $sources = @()
        foreach ($key in @('RA4', 'RA', 'RA6')) {
            if ($f[$key]) { foreach ($x in ([string]$f[$key] -split ',')) { if ($x.Trim()) { $sources += $x.Trim() } } }
        }
        if ($sources.Count -eq 0) {
            return [pscustomobject]@{ Covered = $true; ByRule = $rule.Name; Detail = '现有规则允许所有来源' }
        }
        foreach ($src in $sources) {
            if ($src -in @('*', 'Any', '0.0.0.0/0', '::/0')) {
                return [pscustomobject]@{ Covered = $true; ByRule = $rule.Name; Detail = '现有规则允许所有来源' }
            }
            if ($src -eq $ClientIp) {
                return [pscustomobject]@{ Covered = $true; ByRule = $rule.Name; Detail = "现有规则已允许 $ClientIp" }
            }
            if ($src.Contains('/')) {
                try {
                    $parts = $src -split '/'
                    $bits = [int]$parts[1]
                    $netNum = Get-Ipv4AsNumber $parts[0]
                    $ipNum = Get-Ipv4AsNumber $ClientIp
                    $mask = if ($bits -le 0) { [int64]0 } else { [int64]([math]::Pow(2, 32) - [math]::Pow(2, 32 - $bits)) }
                    if (($ipNum -band $mask) -eq ($netNum -band $mask)) {
                        return [pscustomobject]@{ Covered = $true; ByRule = $rule.Name; Detail = "现有规则 $src 已覆盖 $ClientIp" }
                    }
                } catch { }
            }
        }
    }
    return [pscustomobject]@{ Covered = $false; ByRule = ''; Detail = '' }
}

function Get-HelperRuleState {
    param([string]$RuleName)
    foreach ($rule in (Get-FirewallRuleStore)) {
        if ($rule.Name -ne $RuleName) { continue }
        return [pscustomobject]@{
            Name      = $rule.Name
            Value     = $rule.Raw
            Sources   = [string]$rule.Fields['RA4']
            LocalPort = [string]$rule.Fields['LPort']
            App       = [string]$rule.Fields['App']
            Profile   = [string]$rule.Fields['Profile']
        }
    }
    return $null
}

function Get-ExistingHelperRuleNames {
    param([string]$RulePrefix)
    $names = @()
    foreach ($rule in (Get-FirewallRuleStore)) {
        if ($rule.Name.StartsWith($RulePrefix, [System.StringComparison]::OrdinalIgnoreCase)) { $names += $rule.Name }
    }
    return @($names | Select-Object -Unique)
}

function Add-ClientAuthorization {
    param(
        [string]$ClientIp,
        [int[]]$Ports,
        [string]$RulePrefix,
        [string]$RuleGroup,
        [string]$Profiles,
        [System.Collections.ArrayList]$Changes
    )

    $err = Test-ClientIpv4 -Ip $ClientIp
    if ($err) { throw $err }
    if (-not $Ports -or @($Ports).Count -eq 0) { $Ports = @(22) }

    $sshdPath = Get-SshdExecutablePath
    if (-not $sshdPath) { throw '未找到 sshd.exe，无法限定程序范围。' }

    $netsh = Join-Path $env:WINDIR 'System32\netsh.exe'
    $results = @()
    foreach ($port in @($Ports | Select-Object -Unique)) {
        $ruleName = "$RulePrefix$ClientIp-$port"
        if (Get-HelperRuleState -RuleName $ruleName) {
            [void]$Changes.Add("端口 $port：本助手已存在相同授权规则（$ruleName），未重复添加。")
            $results += [pscustomobject]@{ Port = $port; RuleName = $ruleName; Action = 'skipped-exists'; Message = '已存在相同授权，未重复添加。' }
            continue
        }
        $covered = Test-PortSourceAlreadyAllowed -ClientIp $ClientIp -Port $port
        if ($covered.Covered) {
            [void]$Changes.Add("端口 $port：$($covered.Detail)（规则 $($covered.ByRule)），未新增规则。")
            $results += [pscustomobject]@{ Port = $port; RuleName = $covered.ByRule; Action = 'skipped-covered'; Message = $covered.Detail }
            continue
        }

        $desc = "SSH 连接助手：允许 $ClientIp 访问本机 SSH 服务（TCP $port，程序 sshd.exe）"
        $created = $null

        # 优先使用 New-NetFirewallRule（支持分组显示）；不可用时回退到 netsh。
        try {
            if (Get-Command New-NetFirewallRule -ErrorAction SilentlyContinue) {
                $null = New-NetFirewallRule -Name $ruleName -DisplayName $ruleName -Group $RuleGroup `
                    -Description $desc -Direction Inbound -Action Allow -Enabled True `
                    -Profile $Profiles -Program $sshdPath -Protocol TCP -LocalPort $port `
                    -RemoteAddress $ClientIp -ErrorAction Stop
                $created = Get-HelperRuleState -RuleName $ruleName
            }
        } catch {
            $created = $null
            [void]$Changes.Add("端口 $port：New-NetFirewallRule 失败（$($_.Exception.Message)），改用 netsh 重试。")
        }

        if (-not $created) {
            $res = Invoke-NativeText -FilePath $netsh -Arguments @(
                'advfirewall', 'firewall', 'add', 'rule',
                "name=$ruleName",
                'dir=in', 'action=allow', 'enable=yes',
                "profile=$Profiles",
                "program=$sshdPath",
                'protocol=TCP',
                "localport=$port",
                "remoteip=$ClientIp",
                "description=$desc"
            ) -TimeoutMs 30000
            $created = Get-HelperRuleState -RuleName $ruleName
            if (-not $created) {
                throw ("添加防火墙规则失败（端口 $port）：" + $res.StdOut + ' ' + $res.StdErr)
            }
        }
        [void]$Changes.Add("端口 $port：已新增授权规则 $ruleName（来源 $ClientIp，程序 sshd.exe，配置文件 $Profiles）。")
        $results += [pscustomobject]@{ Port = $port; RuleName = $ruleName; Action = 'added'; Message = "已新增授权：$ClientIp → TCP $port" }
    }
    return $results
}

function Remove-HelperRules {
    param([string]$RulePrefix, [System.Collections.ArrayList]$Changes)
    $names = @(Get-ExistingHelperRuleNames -RulePrefix $RulePrefix)
    if ($names.Count -eq 0) {
        [void]$Changes.Add('未发现本助手添加的防火墙规则，无需删除。')
        return @()
    }
    $netsh = Join-Path $env:WINDIR 'System32\netsh.exe'
    $removed = @()
    foreach ($n in $names) {
        $res = Invoke-NativeText -FilePath $netsh -Arguments @('advfirewall', 'firewall', 'delete', 'rule', "name=$n") -TimeoutMs 30000
        if (Get-HelperRuleState -RuleName $n) {
            [void]$Changes.Add("删除规则 $n 失败：" + $res.StdOut + ' ' + $res.StdErr)
        } else {
            [void]$Changes.Add("已删除本助手添加的规则：$n")
            $removed += $n
        }
    }
    return $removed
}

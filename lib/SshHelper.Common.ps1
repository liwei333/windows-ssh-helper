# SSH 连接助手 - 公共逻辑（网络 / 服务 / 监听 / 防火墙 / 指纹 / 文本）
# 本文件只读取信息，不修改系统设置。

$script:HelperRoot = $PSScriptRoot
if ((Split-Path -Leaf $script:HelperRoot) -ieq 'lib') {
    $script:HelperRoot = Split-Path -Parent $script:HelperRoot
}

function Get-HelperRoot { return $script:HelperRoot }

function Get-HelperSettings {
    $path = Join-Path (Get-HelperRoot) 'config\settings.json'
    $defaults = [ordered]@{
        deviceName              = '小美1'
        sshUser                 = 'liugang'
        expectedEd25519Sha256   = 'SHA256:X9uat2WemxYfZajfeRPsDWm27EqEQYbb92EpUts57qA'
        recordedIpv4            = '192.168.96.137'
        recordedIpv4Note        = '历史记录，仅作参考，程序每次动态读取'
        rulePrefix              = 'SshHelper-Allow-'
        ruleGroup               = 'SSH 连接助手'
        profile                 = 'Private,Public'
        version                 = '1.0.0'
    }
    $result = [ordered]@{}
    foreach ($k in $defaults.Keys) { $result[$k] = $defaults[$k] }
    $result['settingsError'] = $null
    if (Test-Path -LiteralPath $path) {
        try {
            $text = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
            $json = $text | ConvertFrom-Json
            foreach ($name in @($result.Keys)) {
                $prop = $json.PSObject.Properties[$name]
                if ($null -ne $prop -and $null -ne $prop.Value) { $result[$name] = $prop.Value }
            }
        } catch {
            $result['settingsError'] = '配置文件读取失败：' + $_.Exception.Message
        }
    } else {
        $result['settingsError'] = '未找到 config\settings.json，已使用内置默认值。'
    }
    return [pscustomobject]$result
}

# ---------------------------------------------------------------- 外部命令调用

function Invoke-NativeText {
    <#
      以独立进程执行外部命令并同时读取 stdout/stderr。
      这样不会因为 $ErrorActionPreference=Stop 而被写往 stderr 的正常提示打断。
      返回对象：ExitCode / StdOut / StdErr
    #>
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [int]$TimeoutMs = 15000
    )
    $os = $null
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $FilePath
        $psi.Arguments = ($Arguments -join ' ')
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
        $p = [System.Diagnostics.Process]::Start($psi)
        $stdout = $p.StandardOutput.ReadToEnd()
        $stderr = $p.StandardError.ReadToEnd()
        if (-not $p.WaitForExit($TimeoutMs)) {
            try { $p.Kill() } catch { }
            return [pscustomobject]@{ ExitCode = -1; StdOut = $stdout; StdErr = '命令执行超时。' }
        }
        return [pscustomobject]@{ ExitCode = $p.ExitCode; StdOut = $stdout; StdErr = $stderr }
    } catch {
        return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = $_.Exception.Message }
    }
}

# ---------------------------------------------------------------- 服务失败恢复（注册表）

function Get-ServiceFailureActions {
    <#
      从注册表直接读取 FailureActions 二进制，读取结果与系统显示语言无关。
      结构：DWORD 重置周期(秒) + 2 个指针偏移 + DWORD 动作数(n)，
            随后是 n 条 SC_ACTION（每条 8 字节：DWORD 类型 + DWORD 延迟毫秒）。
      动作数组起点按 "总长度 - n*8" 计算，避免不同系统的头部差异。
    #>
    $result = [pscustomobject]@{
        Configured  = $false
        ResetPeriod = 0
        Actions     = @()
        Error       = $null
    }
    try {
        $key = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\sshd' -ErrorAction Stop
        $raw = $key.FailureActions
        if ($null -eq $raw) { return $result }
        $bytes = [byte[]]@($raw)
        if ($bytes.Length -lt 20) { return $result }

        $result.ResetPeriod = [int][System.BitConverter]::ToUInt32($bytes, 0)
        $count = [int][System.BitConverter]::ToUInt32($bytes, 12)
        $maxBySize = [int][math]::Floor(($bytes.Length - 16) / 8)
        if ($count -lt 0 -or $count -gt $maxBySize) { $count = $maxBySize }
        if ($count -le 0) { return $result }
        $start = $bytes.Length - ($count * 8)

        $actions = @()
        for ($i = 0; $i -lt $count; $i++) {
            $offset = $start + ($i * 8)
            $type = [System.BitConverter]::ToUInt32($bytes, $offset)
            $delay = [System.BitConverter]::ToUInt32($bytes, $offset + 4)
            $kind = switch ($type) { 0 { 'None' } 1 { 'Restart' } 2 { 'RunCommand' } 3 { 'Reboot' } default { "Unknown($type)" } }
            $actions += [pscustomobject]@{ Index = ($i + 1); Kind = $kind; DelayMs = [int]$delay }
        }
        $result.Actions = $actions
        $result.Configured = (@($actions | Where-Object { $_.Kind -eq 'Restart' }).Count -gt 0)
        return $result
    } catch {
        $result.Error = $_.Exception.Message
        return $result
    }
}

# ---------------------------------------------------------------- 网络地址

function Get-LanCandidates {
    param([string]$RecordedIpv4 = '')

    Add-Type -AssemblyName System.Net.NetworkInformation -ErrorAction SilentlyContinue
    $virtualPattern = 'Wi-?Fi Direct|Virtual Adapter|VMware|VirtualBox|Hyper-?V|vEthernet|Microsoft KM-TEST|TAP Adapter|WireGuard|Tailscale|ZeroTier|Npcap|Docker|WSL|Hamachi|Kernel Debug|Pseudo-Interface|VPN|Teredo|ISATAP|Hosted Network|Bluetooth|Loopback'
    $list = New-Object System.Collections.ArrayList

    foreach ($ni in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        try {
            if ($ni.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
            $type = $ni.NetworkInterfaceType
            if ($type -ne [System.Net.NetworkInformation.NetworkInterfaceType]::Ethernet -and
                $type -ne [System.Net.NetworkInformation.NetworkInterfaceType]::Wireless80211) { continue }

            $name = [string]$ni.Name
            $desc = [string]$ni.Description
            if (($desc + ' ' + $name) -match $virtualPattern) { continue }

            $props = $ni.GetIPProperties()
            $gateways = @()
            foreach ($g in $props.GatewayAddresses) {
                if ($g.Address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork -and
                    $g.Address.ToString() -ne '0.0.0.0') { $gateways += $g.Address.ToString() }
            }

            foreach ($ua in $props.UnicastAddresses) {
                if ($ua.Address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
                $ip = $ua.Address.ToString()
                if ($ip -match '^127\.' -or $ip -match '^169\.254\.' -or $ip -eq '0.0.0.0') { continue }

                $isWireless = ($type -eq [System.Net.NetworkInformation.NetworkInterfaceType]::Wireless80211)
                $score = 0
                if ($gateways.Count -gt 0) { $score += 100 }
                if ($isWireless) { $score += 5 } else { $score += 10 }
                if ($RecordedIpv4 -and $ip -eq $RecordedIpv4) { $score += 1 }

                $speed = 0
                try { if ($ni.Speed -gt 0) { $speed = [int][math]::Round($ni.Speed / 1MB, 0) } } catch { }

                [void]$list.Add([pscustomobject]@{
                    IPv4          = $ip
                    PrefixLength  = $ua.PrefixLength
                    InterfaceName = $name
                    Description   = $desc
                    IsWireless    = $isWireless
                    HasGateway    = ($gateways.Count -gt 0)
                    Gateway       = ($gateways -join ', ')
                    SpeedMbps     = $speed
                    Display       = "$ip  ·  $name"
                    Score         = $score
                })
            }
        } catch { }
    }

    return @($list | Sort-Object -Property @{ Expression = 'Score'; Descending = $true }, @{ Expression = 'InterfaceName'; Descending = $false })
}

# ---------------------------------------------------------------- 服务状态

function Get-ServiceSnapshot {
    $snap = [pscustomobject]@{
        Name          = 'sshd'
        Exists        = $false
        Status        = 'Unknown'
        StatusText    = '未知'
        StartType     = 'Unknown'
        StartTypeText = '未知'
        ProcessId     = 0
        QcRaw         = ''
        QfailureRaw   = ''
        FailureText   = '未配置'
        Error         = $null
    }

    try {
        $svc = Get-Service -Name 'sshd' -ErrorAction Stop
        $snap.Exists = $true
        $snap.Status = [string]$svc.Status
    } catch {
        $snap.Error = '无法查询 sshd 服务：' + $_.Exception.Message
        return $snap
    }

    try {
        $qc = (Invoke-NativeText -FilePath (Join-Path $env:WINDIR 'System32\sc.exe') -Arguments @('qc', 'sshd')).StdOut
        $snap.QcRaw = $qc
        if ($qc -match 'START_TYPE\s*:\s*(\d+)') {
            $code = [int]$Matches[1]
            $snap.StartType = switch ($code) { 2 { 'Automatic' } 3 { 'Manual' } 4 { 'Disabled' } 0 { 'Boot' } 1 { 'System' } default { "Unknown($code)" } }
            $snap.StartTypeText = switch ($code) { 2 { '自动（开机启动）' } 3 { '手动' } 4 { '已禁用' } 0 { '引导启动' } 1 { '系统启动' } default { "未知($code)" } }
        }
    } catch { }

    try {
        $qx = (Invoke-NativeText -FilePath (Join-Path $env:WINDIR 'System32\sc.exe') -Arguments @('queryex', 'sshd')).StdOut
        if ($qx -match 'PID\s*:\s*(\d+)') { $snap.ProcessId = [int]$Matches[1] }
        if ($snap.Status -eq 'Unknown' -and $qx -match 'STATE\s*:\s*\d+\s+(\w+)') { $snap.Status = $Matches[1] }
    } catch { }

    try {
        $qf = (Invoke-NativeText -FilePath (Join-Path $env:WINDIR 'System32\sc.exe') -Arguments @('qfailure', 'sshd')).StdOut
        $snap.QfailureRaw = $qf
        $fx = Get-ServiceFailureActions
        if ($fx.Configured) {
            $parts = @()
            foreach ($a in $fx.Actions) { $parts += ("第 $($a.Index) 次失败后 $([int]($a.DelayMs / 1000)) 秒重启") }
            $snap.FailureText = ($parts -join '，') + "；$([int]($fx.ResetPeriod / 3600)) 小时重置计数"
        } elseif ($qf -match 'RESTART') {
            $parts = @()
            $i = 1
            foreach ($m in [regex]::Matches($qf, 'RESTART\s*:\s*(\d+)\s*ms')) {
                $parts += ("第 $i 次失败后 $([int]([int]$m.Groups[1].Value / 1000)) 秒重启")
                $i++
            }
            $snap.FailureText = ($parts -join '，')
        } else {
            $snap.FailureText = '未配置失败恢复'
        }
    } catch {
        $snap.FailureText = '无法读取失败恢复设置'
    }

    $snap.StatusText = switch ($snap.Status) {
        'Running'      { '正在运行' }
        'Stopped'      { '已停止' }
        'StartPending' { '正在启动' }
        'StopPending'  { '正在停止' }
        'Paused'       { '已暂停' }
        default        { [string]$snap.Status }
    }
    return $snap
}

# ---------------------------------------------------------------- 端口与监听

function Get-ConfiguredSshPorts {
    $ports = New-Object System.Collections.ArrayList
    $addresses = New-Object System.Collections.ArrayList
    $source = '默认 22（配置未显式指定）'
    $errorText = $null
    $configPath = Join-Path $env:ProgramData 'ssh\sshd_config'

    if (Test-Path -LiteralPath $configPath) {
        try {
            foreach ($line in (Get-Content -LiteralPath $configPath -ErrorAction Stop)) {
                $t = ([string]$line).Trim()
                if ($t.Length -eq 0 -or $t.StartsWith('#')) { continue }
                if ($t -match '^Port\s+(\d+)\s*$') {
                    [void]$ports.Add([int]$Matches[1])
                } elseif ($t -match '^ListenAddress\s+(\S+)\s*$') {
                    [void]$addresses.Add($Matches[1])
                    if ($Matches[1] -match ':(\d+)$') { [void]$ports.Add([int]$Matches[1]) }
                }
            }
            if ($ports.Count -gt 0) { $source = 'sshd_config 显式配置' }
        } catch {
            $errorText = '无法读取 sshd_config：' + $_.Exception.Message
        }
    } else {
        $errorText = '未找到 sshd_config，按默认端口 22 处理。'
    }

    if ($ports.Count -eq 0) { [void]$ports.Add(22) }
    return [pscustomobject]@{
        Ports           = @($ports | Select-Object -Unique)
        Source          = $source
        Error           = $errorText
        ListenAddresses = @($addresses)
    }
}

function Get-TcpListeners {
    $result = New-Object System.Collections.ArrayList
    $raw = @()
    try {
        $nt = Invoke-NativeText -FilePath (Join-Path $env:WINDIR 'System32\netstat.exe') -Arguments @('-ano', '-p', 'tcp') -TimeoutMs 12000
        $raw = @($nt.StdOut -split "`r?`n")
    } catch { return @() }
    if ($raw.Count -eq 0) { return @() }
    foreach ($line in $raw) {
        if ([string]$line -match '^\s*TCP\s+(\[[^\]]+\]|[0-9\.\*]+):(\d+)\s+(\[[^\]]+\]|[0-9\.\*]+):(\d+)\s+(\S+)\s+(\d+)?\s*$') {
            $procId = 0
            if ($Matches[6]) { $procId = [int]$Matches[6] }
            [void]$result.Add([pscustomobject]@{
                LocalAddress  = $Matches[1]
                LocalPort     = [int]$Matches[2]
                RemoteAddress = $Matches[3]
                RemotePort    = [int]$Matches[4]
                State         = $Matches[5]
                ProcessId     = $procId
            })
        }
    }
    return @($result)
}

function Get-SshdListenerSnapshot {
    param($Service)

    $config = Get-ConfiguredSshPorts
    $all = @(Get-TcpListeners)
    $listeners = @()
    $matchMode = ''
    $errorText = $null

    if ($Service -and $Service.ProcessId -gt 0) {
        $listeners = @($all | Where-Object { $_.State -eq 'LISTENING' -and $_.ProcessId -eq $Service.ProcessId })
        if ($listeners.Count -gt 0) { $matchMode = "由 sshd 服务进程 PID $($Service.ProcessId) 监听" }
    }

    if ($listeners.Count -eq 0) {
        $fallback = @()
        foreach ($l in ($all | Where-Object { $_.State -eq 'LISTENING' -and ($config.Ports -contains $_.LocalPort) })) {
            $pname = ''
            try { $pname = (Get-Process -Id $l.ProcessId -ErrorAction Stop).ProcessName } catch { }
            if ($pname -eq 'sshd') {
                $fallback += $l
                if (-not $matchMode) { $matchMode = "由 sshd 进程（PID $($l.ProcessId)）监听" }
            }
        }
        $listeners = $fallback
    }

    if ($Service -and $Service.Status -ne 'Running') {
        $errorText = 'sshd 服务未运行，未检测到监听。'
    } elseif ($listeners.Count -eq 0) {
        $errorText = 'sshd 服务正在运行，但未找到该服务的 TCP 监听端口。'
    }

    $ports = New-Object System.Collections.ArrayList
    foreach ($p in $config.Ports) { [void]$ports.Add([int]$p) }
    foreach ($l in $listeners) { [void]$ports.Add([int]$l.LocalPort) }
    if ($ports.Count -eq 0) { [void]$ports.Add(22) }

    $primaryPort = if ($listeners.Count -gt 0) { [int]$listeners[0].LocalPort } else { [int]$config.Ports[0] }

    $lanIps = @(Get-LanCandidates | ForEach-Object { $_.IPv4 })
    $lanListeners = @()
    foreach ($l in $listeners) {
        $la = ([string]$l.LocalAddress).Trim('[', ']')
        if ($la -eq '0.0.0.0' -or $la -eq '::' -or $la -eq '::ffff:0.0.0.0' -or $lanIps -contains $la) {
            $lanListeners += $l
        }
    }

    $textParts = @()
    foreach ($l in ($listeners | Sort-Object -Property @{ Expression = { if (([string]$_.LocalAddress) -like '*:*') { 2 } else { 1 } } }, LocalPort)) {
        $proto = if (([string]$l.LocalAddress) -like '*:*') { 'IPv6' } else { 'IPv4' }
        $textParts += "$($l.LocalAddress):$($l.LocalPort)（$proto）"
    }
    $listeningText = if ($textParts.Count -gt 0) { $textParts -join '、' } else { '未监听' }

    return [pscustomobject]@{
        ConfiguredPorts = @($config.Ports)
        ConfigSource    = $config.Source
        ConfigError     = $config.Error
        ListenAddresses = @($config.ListenAddresses)
        AllPorts        = @($ports | Select-Object -Unique)
        PrimaryPort     = $primaryPort
        Listeners       = @($listeners)
        LanListeners    = @($lanListeners)
        HasSshdListener = ($listeners.Count -gt 0)
        LanUsable       = ($lanListeners.Count -gt 0)
        MatchMode       = $matchMode
        ListeningText   = $listeningText
        Error           = $errorText
    }
}

# ---------------------------------------------------------------- 防火墙读取

function ConvertFrom-FirewallRuleValue {
    <#
      解析防火墙规则存储中的 v2.x 值字符串。
      同一键可能出现多次（如 Profile=Private|Profile=Public），此时用逗号合并。
    #>
    param([string]$Value)
    $fields = @{}
    foreach ($part in ($Value -split '\|')) {
        if ($part -match '^([A-Za-z0-9]+)=(.*)$') {
            $key = $Matches[1]
            $val = $Matches[2]
            if ($fields.ContainsKey($key) -and [string]$fields[$key]) {
                if ((@(([string]$fields[$key]) -split ',')) -notcontains $val) {
                    $fields[$key] = [string]$fields[$key] + ',' + $val
                }
            } else {
                $fields[$key] = $val
            }
        }
    }
    return $fields
}

function Get-Ipv4Number {
    param([string]$Ip)
    $b = ([System.Net.IPAddress]::Parse($Ip)).GetAddressBytes()
    return ([int64]$b[0] * 16777216) + ([int64]$b[1] * 65536) + ([int64]$b[2] * 256) + [int64]$b[3]
}

function Test-Ipv4InSource {
    param([string]$Ip, [string]$Source)
    $s = ([string]$Source).Trim()
    if ($s.Length -eq 0) { return $false }
    if ($s -in @('*', 'Any', '0.0.0.0/0')) { return $true }
    if ($s -eq 'LocalSubnet') { return $false }
    try {
        if ($s.Contains('/')) {
            $parts = $s -split '/'
            $network = Get-Ipv4Number $parts[0]
            $bits = [int]$parts[1]
            if ($bits -lt 0 -or $bits -gt 32) { return $false }
            $mask = if ($bits -eq 0) { [int64]0 } else { [int64](4294967295 - ([math]::Pow(2, 32 - $bits) - 1)) }
            $value = Get-Ipv4Number $Ip
            return (($value -band $mask) -eq ($network -band $mask))
        }
        if ($s -match '^(\d+\.\d+\.\d+\.\d+)-(\d+\.\d+\.\d+\.\d+)$') {
            $start = Get-Ipv4Number $Matches[1]
            $end = Get-Ipv4Number $Matches[2]
            $value = Get-Ipv4Number $Ip
            return ($value -ge $start -and $value -le $end)
        }
        return ([string]([System.Net.IPAddress]::Parse($s)) -eq [string]([System.Net.IPAddress]::Parse($Ip)))
    } catch {
        return $false
    }
}

function Get-FirewallSnapshot {
    param(
        [int[]]$Ports = @(22),
        [string]$RulePrefix = 'SshHelper-Allow-'
    )

    $snap = [pscustomobject]@{
        Available = $false
        Error     = $null
        Rules     = @()
        AnySource = $false
        Text      = '未核实'
        Source    = '未读取'
    }
    $regPath = 'HKLM:\SYSTEM\CurrentControlSet\Services\SharedAccess\Parameters\FirewallPolicy\FirewallRules'
    $matched = New-Object System.Collections.ArrayList
    $readError = $null

    try {
        $props = Get-ItemProperty -Path $regPath -ErrorAction Stop
        foreach ($prop in $props.PSObject.Properties) {
            if ($prop.Name -like 'PS*') { continue }
            $f = ConvertFrom-FirewallRuleValue ([string]$prop.Value)
            if (-not $f.ContainsKey('Dir') -or $f['Dir'] -ne 'In') { continue }
            if (-not $f.ContainsKey('Action') -or $f['Action'] -ne 'Allow') { continue }
            if ($f.ContainsKey('Active') -and $f['Active'] -ne 'TRUE') { continue }
            $protocol = [string]$f['Protocol']
            if ($protocol -and $protocol -notin @('6', '256')) { continue }

            $lport = [string]$f['LPort']
            $app = [string]$f['App']
            $portMatch = $false
            if ($lport) {
                foreach ($item in ($lport -split ',')) {
                    $it = $item.Trim()
                    if ($it -match '^(\d+)$') {
                        if ($Ports -contains [int]$Matches[1]) { $portMatch = $true }
                    } elseif ($it -match '^(\d+)-(\d+)$') {
                        $lo = [int]$Matches[1]; $hi = [int]$Matches[2]
                        foreach ($p in $Ports) { if ($p -ge $lo -and $p -le $hi) { $portMatch = $true } }
                    } elseif ($it -eq 'Any' -or $it -eq '*') {
                        $portMatch = $true
                    }
                }
            }
            $appMatch = ($app -match 'sshd\.exe')
            if (-not $portMatch -and -not $appMatch) { continue }

            $sourceTokens = @()
            foreach ($field in @('RA4', 'RA', 'RA6')) {
                if ($f.ContainsKey($field) -and [string]$f[$field]) {
                    foreach ($t in ([string]$f[$field] -split ',')) {
                        $tt = $t.Trim()
                        if ($tt.Length -gt 0) { $sourceTokens += $tt }
                    }
                }
            }
            $any = ($sourceTokens.Count -eq 0)
            foreach ($t in $sourceTokens) {
                if ($t -in @('*', 'Any', '0.0.0.0/0', '::/0')) { $any = $true }
            }
            $display = $prop.Name
            if ($f.ContainsKey('Name') -and [string]$f['Name']) { $display = [string]$f['Name'] }

            [void]$matched.Add([pscustomobject]@{
                RuleId      = $prop.Name
                DisplayName = $display
                Enabled     = $true
                Profile     = [string]$f['Profile']
                LocalPort   = $lport
                App         = $app
                Sources     = @($sourceTokens)
                AnySource   = $any
                IsHelper    = ([string]$prop.Name).StartsWith($RulePrefix, [System.StringComparison]::OrdinalIgnoreCase)
                RawValue    = [string]$prop.Value
            })
        }
        $snap.Available = $true
        $snap.Source = '防火墙规则存储'
    } catch {
        $readError = $_.Exception.Message
    }

    if (-not $snap.Available) {
        try {
            $rules = @(Get-NetFirewallRule -Direction Inbound -Action Allow -ErrorAction Stop)
            foreach ($rule in $rules) {
                try {
                    $pf = $rule | Get-NetFirewallPortFilter -ErrorAction Stop
                    $af = $rule | Get-NetFirewallAddressFilter -ErrorAction Stop
                    $appFilter = $rule | Get-NetFirewallApplicationFilter -ErrorAction SilentlyContinue
                    $lports = @($pf.LocalPort)
                    $portMatch = $false
                    foreach ($lp in $lports) {
                        if ([string]$lp -match '^(\d+)$') {
                            if ($Ports -contains [int]$Matches[1]) { $portMatch = $true }
                        } elseif ([string]$lp -in @('Any', '*')) {
                            $portMatch = $true
                        }
                    }
                    $appMatch = ($appFilter -and [string]$appFilter.Program -match 'sshd\.exe')
                    if (-not $portMatch -and -not $appMatch) { continue }
                    $sources = @($af.RemoteAddress | Where-Object { $_ })
                    $any = ($sources.Count -eq 0) -or ($sources -contains 'Any')
                    [void]$matched.Add([pscustomobject]@{
                        RuleId      = [string]$rule.Name
                        DisplayName = [string]$rule.DisplayName
                        Enabled     = ([string]$rule.Enabled -eq 'True')
                        Profile     = [string]$rule.Profile
                        LocalPort   = ($lports -join ',')
                        App         = $(if ($appFilter) { [string]$appFilter.Program } else { '' })
                        Sources     = $sources
                        AnySource   = $any
                        IsHelper    = ([string]$rule.Name).StartsWith($RulePrefix, [System.StringComparison]::OrdinalIgnoreCase)
                        RawValue    = ''
                    })
                } catch { }
            }
            $snap.Available = $true
            $snap.Source = '防火墙命令查询'
        } catch {
            $snap.Error = '无法读取防火墙规则（普通权限下可能被限制）：' + $readError
            $snap.Text = '未核实（' + $snap.Error + '）'
            return $snap
        }
    }

    $snap.Rules = @($matched)
    foreach ($r in $matched) { if ($r.AnySource) { $snap.AnySource = $true } }
    $snap.Text = Format-FirewallSources -Firewall $snap -Port ($Ports[0])
    return $snap
}

function Format-FirewallSources {
    param($Firewall, [int]$Port)
    if (-not $Firewall.Available) { return '未核实（' + $Firewall.Error + '）' }
    if ($Firewall.Rules.Count -eq 0) { return "未找到允许 TCP $Port 的入站规则（来源未核实）" }
    $parts = @()
    foreach ($r in $Firewall.Rules) {
        $sources = if ($r.AnySource) { '所有来源' } else { ($r.Sources -join '、') }
        $state = if ($r.Enabled) { '已启用' } else { '已禁用' }
        $tag = if ($r.IsHelper) { '，本助手添加' } else { '' }
        $parts += "$sources（规则：$($r.DisplayName)$tag；$state）"
    }
    return ($parts -join '；')
}

function Test-AddressAllowedByFirewall {
    param($Firewall, [string]$Ip)
    if (-not $Firewall -or -not $Firewall.Available -or -not $Ip) { return $null }
    foreach ($r in $Firewall.Rules) {
        if (-not $r.Enabled) { continue }
        if ($r.AnySource) { return $true }
        foreach ($src in $r.Sources) {
            if (Test-Ipv4InSource -Ip $Ip -Source $src) { return $true }
        }
    }
    return $false
}

# ---------------------------------------------------------------- 主机指纹

function Get-Sha256FingerprintFromBase64 {
    param([string]$Base64)
    $raw = [Convert]::FromBase64String($Base64)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash($raw) } finally { $sha.Dispose() }
    return 'SHA256:' + [Convert]::ToBase64String($hash).TrimEnd('=')
}

function Get-HostKeySnapshot {
    param(
        [int]$Port = 22,
        [string]$Expected = '',
        [switch]$SkipScan
    )

    $result = [pscustomobject]@{
        Fingerprint = $null
        Source      = '未读取'
        Error       = $null
        Match       = '未核实'
        MatchText   = '未核实'
        Expected    = $Expected
    }

    $pubPath = Join-Path $env:ProgramData 'ssh\ssh_host_ed25519_key.pub'
    try {
        $text = Get-Content -LiteralPath $pubPath -Raw -Encoding ASCII -ErrorAction Stop
        $tokens = @($text.Trim() -split '\s+')
        if ($tokens.Count -lt 2 -or $tokens[0] -notmatch '^ssh-ed25519$') {
            throw '公钥文件内容不是 ssh-ed25519。'
        }
        $result.Fingerprint = Get-Sha256FingerprintFromBase64 $tokens[1]
        $result.Source = '服务器公钥文件 ssh_host_ed25519_key.pub'
    } catch {
        $fileError = $_.Exception.Message
        $keyscan = Join-Path $env:WINDIR 'System32\OpenSSH\ssh-keyscan.exe'
        $scanError = '未找到 ssh-keyscan.exe。'
        if ($SkipScan) {
            $scanError = 'sshd 未运行，未执行实时读取。'
        } elseif (Test-Path -LiteralPath $keyscan) {
            $scan = Invoke-NativeText -FilePath $keyscan -Arguments @('-T', '5', '-t', 'ed25519', '-p', [string]$Port, '127.0.0.1') -TimeoutMs 12000
            $line = @($scan.StdOut -split "`r?`n" | Where-Object { $_ -match '^127\.0\.0\.1\s+ssh-ed25519\s+' } | Select-Object -First 1)
            if ($line.Count -gt 0 -and $line[0] -match 'ssh-ed25519\s+(\S+)') {
                $result.Fingerprint = Get-Sha256FingerprintFromBase64 $Matches[1]
                $result.Source = "本机 sshd 实时读取（127.0.0.1:$Port，仅读取公钥信息）"
            } else {
                $scanError = "ssh-keyscan 未返回 Ed25519 主机公钥（127.0.0.1:$Port 可能未监听）。"
            }
        }
        if (-not $result.Fingerprint) {
            $result.Error = "公钥文件不可读（$fileError）；$scanError"
        }
    }

    if ($result.Fingerprint) {
        if ($Expected) {
            if ($result.Fingerprint -eq $Expected) {
                $result.Match = '一致'
                $result.MatchText = "一致（已记录：$Expected）"
            } else {
                $result.Match = '不一致'
                $result.MatchText = "不一致（已记录：$Expected；程序不会自动更换密钥，请人工核对）"
            }
        } else {
            $result.Match = '未核实'
            $result.MatchText = '未核实（配置中未记录指纹）'
        }
    } else {
        $result.Match = '未核实'
        $result.MatchText = "未核实（$($result.Error)）"
    }
    return $result
}

# ---------------------------------------------------------------- 就绪判定

function Get-SshReadiness {
    param($Service, $Listener, [object[]]$Candidates)
    $reasons = @()
    if (-not $Service -or $Service.Status -ne 'Running') { $reasons += 'sshd 服务未运行' }
    if (-not $Listener.HasSshdListener) { $reasons += '未检测到 sshd 的 TCP 端口监听' }
    elseif (-not $Listener.LanUsable) { $reasons += '监听未覆盖局域网地址' }
    if (-not $Candidates -or @($Candidates).Count -eq 0) { $reasons += '未获取到局域网 IPv4' }
    return [pscustomobject]@{ Ready = ($reasons.Count -eq 0); Reasons = $reasons }
}

# ---------------------------------------------------------------- 连接信息文本

function Format-SnapshotTime {
    param([datetime]$Time)
    $offset = [System.DateTimeOffset]::new($Time).Offset
    $sign = if ($offset -lt [TimeSpan]::Zero) { '-' } else { '+' }
    $tz = Get-TimeZone
    $tzName = [string]$tz.DisplayName
    if (-not $tzName) { $tzName = [string]$tz.Id }
    $tzName = $tzName.Trim()
    if ($tzName.StartsWith('(')) {
        $tzName = ($tzName -replace '^\([^)]*\)\s*', '').Trim()
    }
    if (-not $tzName) { $tzName = [string]$tz.Id }
    $zone = $tzName
    if ($tz.Id -and $tzName -ne $tz.Id) { $zone = "$tzName / $($tz.Id)" }
    return $Time.ToString('yyyy-MM-dd HH:mm:ss') + ' ' + $sign + $offset.ToString('hh\:mm') + "（$zone）"
}

function New-ConnectionInfoText {
    param($Snapshot)

    $s = $Snapshot
    $ip = if ($s.Selected) { $s.Selected.IPv4 } else { '尚未获取到局域网 IP' }
    $iface = if ($s.Selected) { "$($s.Selected.InterfaceName)（$($s.Selected.Description)）" } else { '尚未获取到局域网 IP' }
    $port = $s.Listener.PrimaryPort
    $readiness = Get-SshReadiness -Service $s.Service -Listener $s.Listener -Candidates $s.Candidates

    $serviceText = "$($s.Service.StatusText)"
    if ($s.Service.Exists) { $serviceText += "（服务 $($s.Service.Name)，启动类型：$($s.Service.StartTypeText)）" }
    if ($s.Service.Error) { $serviceText += "；$($s.Service.Error)" }

    $listenText = $s.Listener.ListeningText
    if ($s.Listener.HasSshdListener) { $listenText += "（$($s.Listener.MatchMode)）" }
    elseif ($s.Listener.Error) { $listenText += "；$($s.Listener.Error)" }

    $fpText = if ($s.HostKey.Fingerprint) { "$($s.HostKey.Fingerprint)（来源：$($s.HostKey.Source)）" } else { "无法读取（$($s.HostKey.Error)）" }
    $fwText = Format-FirewallSources -Firewall $s.Firewall -Port $port

    $readinessText = if ($readiness.Ready) {
        '就绪（仅表示本机已具备 SSH 接入条件，不代表任何客户端已成功登录）'
    } else {
        '未就绪（' + ($readiness.Reasons -join '；') + '）'
    }

    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add("设备名称：$($s.Settings.deviceName)")
    [void]$lines.Add("Windows 主机名：$($s.HostName)")
    [void]$lines.Add("检查时间：$(Format-SnapshotTime -Time $s.CheckedAt)")
    [void]$lines.Add("当前局域网 IPv4：$ip")
    [void]$lines.Add("网卡名称：$iface")
    [void]$lines.Add("SSH 端口：$port")
    [void]$lines.Add("SSH 登录用户：$($s.Settings.sshUser)")
    [void]$lines.Add("SSH 服务状态：$serviceText")
    [void]$lines.Add("SSH 监听状态：$listenText")
    [void]$lines.Add("服务器 Ed25519 指纹：$fpText")
    [void]$lines.Add("与已记录指纹是否一致：$($s.HostKey.MatchText)")
    [void]$lines.Add("SSH 防火墙允许来源：$fwText")
    [void]$lines.Add("SSH 就绪判定：$readinessText")
    [void]$lines.Add('')
    [void]$lines.Add('Mac 连接命令：')
    if ($s.Selected) {
        [void]$lines.Add("ssh -p $port -o StrictHostKeyChecking=yes $($s.Settings.sshUser)@$ip")
    } else {
        [void]$lines.Add('（尚未获取到局域网 IP，暂无法生成连接命令）')
    }
    [void]$lines.Add('')
    [void]$lines.Add('客户端说明：')
    [void]$lines.Add('请使用客户端自己已获授权的 SSH 密钥。若需要指定私钥，使用客户端本机实际路径，不复制其他电脑的私钥。')
    [void]$lines.Add('')
    [void]$lines.Add('说明：以上状态仅证明 Windows 本机已准备就绪，不代表任何客户端已完成实际登录验证。')

    return ($lines -join "`r`n")
}

function Copy-TextToClipboard {
    param([string]$Text)
    for ($i = 0; $i -lt 8; $i++) {
        try {
            [System.Windows.Forms.Clipboard]::SetText($Text)
            return $true
        } catch {
            Start-Sleep -Milliseconds 150
        }
    }
    return $false
}

# ---------------------------------------------------------------- 基线快照

function New-BaselineSnapshot {
    param([string]$ExpectedFingerprint = '')

    $svc = Get-ServiceSnapshot
    $listener = Get-SshdListenerSnapshot -Service $svc
    $ports = @($listener.AllPorts)
    if ($ports.Count -eq 0) { $ports = @(22) }
    $fw = Get-FirewallSnapshot -Ports $ports
    $key = Get-HostKeySnapshot -Port $listener.PrimaryPort -Expected $ExpectedFingerprint
    $desktop = [Environment]::GetFolderPath('Desktop')
    $settings = Get-HelperSettings

    $rawRules = @()
    foreach ($r in $fw.Rules) {
        $rawRules += [ordered]@{
            ruleId      = $r.RuleId
            displayName = $r.DisplayName
            enabled     = $r.Enabled
            profile     = $r.Profile
            localPort   = $r.LocalPort
            app         = $r.App
            sources     = @($r.Sources)
            anySource   = $r.AnySource
        }
    }

    $sf = Get-ServiceFailureActions

    return [ordered]@{
        recordedAt      = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss zzz')
        computer        = [Environment]::MachineName
        user            = [Environment]::UserName
        deviceName      = $settings.deviceName
        service         = [ordered]@{
            name            = 'sshd'
            status          = $svc.Status
            startType       = $svc.StartType
            startCode       = $(if ($svc.StartType -eq 'Automatic') { 2 } elseif ($svc.StartType -eq 'Manual') { 3 } elseif ($svc.StartType -eq 'Disabled') { 4 } elseif ($svc.StartType -eq 'Boot') { 0 } elseif ($svc.StartType -eq 'System') { 1 } else { -1 })
            pid             = $svc.ProcessId
            failureReset    = $sf.ResetPeriod
            failureActions  = @($sf.Actions | ForEach-Object { [ordered]@{ type = $_.Kind; delayMs = $_.DelayMs } })
            qcRaw           = $svc.QcRaw
            qfailure        = $svc.QfailureRaw
        }
        failureActions  = $svc.QfailureRaw
        sshPorts        = @($ports)
        hostKey         = [ordered]@{
            type        = 'ssh-ed25519'
            fingerprint = $key.Fingerprint
            source      = $key.Source
        }
        firewallRules   = $rawRules
        firewallSource  = $fw.Source
        shortcutExisted = (Test-Path -LiteralPath (Join-Path $desktop 'SSH 连接助手.lnk'))
        notes           = '安装前原始状态；本工具不修改 sshd_config、主机密钥和客户端授权公钥。'
    }
}

function Write-BaselineText {
    param($Baseline, [string]$Path)
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add('SSH 连接助手 - 安装前原始状态记录')
    [void]$lines.Add('=======================================')
    [void]$lines.Add("记录时间：$($Baseline.recordedAt)")
    [void]$lines.Add("计算机：$($Baseline.computer)    用户：$($Baseline.user)")
    [void]$lines.Add('')
    [void]$lines.Add('【sshd 服务】')
    [void]$lines.Add("状态：$($Baseline.service.status)")
    [void]$lines.Add("启动类型：$($Baseline.service.startType)（Manual = 手动，Automatic = 自动）")
    [void]$lines.Add("PID：$($Baseline.service.pid)")
    [void]$lines.Add('--- sc qc sshd ---')
    [void]$lines.Add([string]$Baseline.service.qcRaw)
    [void]$lines.Add('--- sc qfailure sshd ---')
    [void]$lines.Add([string]$Baseline.failureActions)
    [void]$lines.Add('')
    [void]$lines.Add('【SSH 入站防火墙规则（原始）】')
    if ($Baseline.firewallRules.Count -eq 0) {
        [void]$lines.Add('（未读取到匹配规则）')
    } else {
        foreach ($r in $Baseline.firewallRules) {
            $src = if ($r.anySource) { '所有来源' } else { ($r.sources -join '、') }
            [void]$lines.Add("- $($r.displayName) | 来源：$src | 端口：$($r.localPort) | 程序：$($r.app) | 配置文件：$($r.profile) | 启用：$($r.enabled)")
        }
    }
    [void]$lines.Add('')
    [void]$lines.Add('【服务器 Ed25519 指纹】')
    [void]$lines.Add("指纹：$($Baseline.hostKey.fingerprint)")
    [void]$lines.Add("来源：$($Baseline.hostKey.source)")
    [void]$lines.Add('')
    [void]$lines.Add("【桌面快捷方式安装前是否存在】$($Baseline.shortcutExisted)")
    [void]$lines.Add('')
    [void]$lines.Add('说明：本记录用于回退参考。回退脚本只恢复 sshd 启动类型、失败恢复和本工具添加的防火墙规则，')
    [void]$lines.Add('      不触碰 sshd_config、主机密钥和 authorized_keys。')
    [System.IO.File]::WriteAllLines($Path, $lines.ToArray(), (New-Object System.Text.UTF8Encoding($true)))
}

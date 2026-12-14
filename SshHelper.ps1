# SSH 连接助手 - 主界面（PowerShell + WinForms）
# 普通查看与复制不需要管理员权限；启动服务、修改系统设置时使用标准 UAC 提权。

param(
    [switch]$SelfTest,
    [string]$SelfTestOutput = ''
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# 隐藏本进程自带的控制台窗口（快捷方式里也会用 -WindowStyle Hidden，这里是双保险）
try {
    $sig = '[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow(); [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);'
    $win = Add-Type -MemberDefinition $sig -Name 'SshHelperConsole' -Namespace 'SshHelperNative' -PassThru
    $hwnd = $win::GetConsoleWindow()
    if ($hwnd -ne [IntPtr]::Zero) { [void]$win::ShowWindow($hwnd, 0) }
} catch { }

$script:Root = $PSScriptRoot
$script:LibDir = Join-Path $script:Root 'lib'
. (Join-Path $script:LibDir 'SshHelper.Common.ps1')
. (Join-Path $script:LibDir 'SshHelper.Admin.ps1')

$script:Settings = Get-HelperSettings
$script:Snapshot = $null
$script:SelectedIp = $null
$script:LastCopyText = ''
$script:UpdatingUi = $false
$script:Busy = $false
$script:IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

$script:ColorText = [System.Drawing.Color]::FromArgb(28, 36, 48)
$script:ColorOk = [System.Drawing.Color]::FromArgb(0, 118, 62)
$script:ColorBad = [System.Drawing.Color]::FromArgb(184, 32, 32)
$script:ColorWarn = [System.Drawing.Color]::FromArgb(168, 88, 0)
$script:ColorMuted = [System.Drawing.Color]::FromArgb(92, 100, 112)
$script:FontBase = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)

function Write-GuiLog {
    param([string]$Message)
    try {
        $dir = Join-Path $script:Root 'logs'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Add-Content -LiteralPath (Join-Path $dir 'gui.log') -Value ('{0}  {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message) -Encoding UTF8
    } catch { }
}

# ------------------------------------------------------------------ 采集快照

function Get-UiSnapshot {
    $candidates = @(Get-LanCandidates -RecordedIpv4 $script:Settings.recordedIpv4)
    $service = Get-ServiceSnapshot
    $listener = Get-SshdListenerSnapshot -Service $service
    $skipScan = ($service.Status -ne 'Running')
    $fwPorts = @($listener.AllPorts)
    if ($fwPorts.Count -eq 0) { $fwPorts = @(22) }
    $firewall = Get-FirewallSnapshot -Ports $fwPorts -RulePrefix $script:Settings.rulePrefix
    $hostKey = Get-HostKeySnapshot -Port $listener.PrimaryPort -Expected $script:Settings.expectedEd25519Sha256 -SkipScan:$skipScan

    $selected = $null
    if ($candidates.Count -gt 0) {
        if ($script:SelectedIp) {
            $selected = $candidates | Where-Object { $_.IPv4 -eq $script:SelectedIp } | Select-Object -First 1
        }
        if (-not $selected) { $selected = $candidates[0] }
        $script:SelectedIp = $selected.IPv4
    } else {
        $script:SelectedIp = $null
    }

    return [pscustomobject]@{
        Settings   = $script:Settings
        HostName   = [Environment]::MachineName
        CheckedAt  = Get-Date
        Candidates = $candidates
        Selected   = $selected
        Service    = $service
        Listener   = $listener
        Firewall   = $firewall
        HostKey    = $hostKey
    }
}

# ------------------------------------------------------------------ 控件工厂

function New-Label {
    param(
        [string]$Text = '',
        [System.Drawing.Font]$Font = $script:FontBase,
        [System.Drawing.Color]$Color = $script:ColorText,
        [bool]$Wrap = $false
    )
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $Text
    $l.Font = $Font
    $l.ForeColor = $Color
    $l.AutoSize = $true
    if ($Wrap) { $l.MaximumSize = New-Object System.Drawing.Size(470, 0) }
    return $l
}

function New-Button {
    param([string]$Text, [int]$Width = 116)
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.Font = $script:FontBase
    $b.Width = $Width
    $b.Height = 33
    $b.UseVisualStyleBackColor = $true
    return $b
}

# ------------------------------------------------------------------ 窗体

$form = New-Object System.Windows.Forms.Form
$form.Text = 'SSH 连接助手'
$form.Font = $script:FontBase
$form.StartPosition = 'CenterScreen'
$form.ClientSize = New-Object System.Drawing.Size(1030, 770)
$form.MinimumSize = New-Object System.Drawing.Size(960, 700)
$form.BackColor = [System.Drawing.Color]::FromArgb(243, 246, 250)
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Dpi

$main = New-Object System.Windows.Forms.TableLayoutPanel
$main.Dock = 'Fill'
$main.ColumnCount = 2
$main.RowCount = 3
$main.Padding = New-Object System.Windows.Forms.Padding(14, 10, 14, 6)
[void]$main.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 55)))
[void]$main.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 45)))
[void]$main.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$main.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$main.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 46)))
$form.Controls.Add($main)

# ---- 顶部标题
$header = New-Object System.Windows.Forms.Panel
$header.Dock = 'Top'
$header.Height = 62
$header.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)
$main.Controls.Add($header, 0, 0)
$main.SetColumnSpan($header, 2)

$title = New-Label -Text 'SSH 连接助手' -Font (New-Object System.Drawing.Font('Microsoft YaHei UI', 16, [System.Drawing.FontStyle]::Bold)) -Color ([System.Drawing.Color]::FromArgb(24, 38, 62))
$title.Location = New-Object System.Drawing.Point(2, 0)
$header.Controls.Add($title)

$subtitle = New-Label -Text ("设备：{0}   ·   Windows 主机名：{1}   ·   每次打开或刷新都重新读取实际状态" -f $script:Settings.deviceName, [Environment]::MachineName) -Color $script:ColorMuted
$subtitle.Location = New-Object System.Drawing.Point(4, 34)
$header.Controls.Add($subtitle)

$adminLabel = New-Object System.Windows.Forms.Label
$adminLabel.Font = $script:FontBase
$adminLabel.ForeColor = $script:ColorMuted
$adminLabel.AutoSize = $false
$adminLabel.Width = 230
$adminLabel.Height = 20
$adminLabel.TextAlign = 'MiddleRight'
$adminLabel.Anchor = 'Top,Right'
$adminLabel.Location = New-Object System.Drawing.Point(778, 8)
$header.Controls.Add($adminLabel)

# ---- 左侧信息卡
$leftCard = New-Object System.Windows.Forms.Panel
$leftCard.Dock = 'Fill'
$leftCard.AutoScroll = $true
$leftCard.Margin = New-Object System.Windows.Forms.Padding(0, 0, 10, 0)
$leftCard.BackColor = [System.Drawing.Color]::White
$main.Controls.Add($leftCard, 0, 1)

$grid = New-Object System.Windows.Forms.TableLayoutPanel
$grid.Dock = 'Top'
$grid.ColumnCount = 2
$grid.AutoSize = $true
$grid.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
$grid.Padding = New-Object System.Windows.Forms.Padding(14, 12, 14, 12)
[void]$grid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 140)))
[void]$grid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
$leftCard.Controls.Add($grid)

$script:GridRow = 0

function Add-InfoRow {
    param([string]$Caption, $Control, [switch]$Wrap)
    $row = $script:GridRow
    [void]$grid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    $grid.RowCount = $grid.RowStyles.Count

    $cap = New-Label -Text $Caption -Color $script:ColorMuted
    $cap.Margin = New-Object System.Windows.Forms.Padding(0, 7, 8, 6)
    $cap.Anchor = 'Top,Left'

    $Control.Margin = New-Object System.Windows.Forms.Padding(0, 5, 0, 5)
    $Control.Anchor = 'Top,Left'
    if ($Wrap) { $Control.MaximumSize = New-Object System.Drawing.Size(470, 0) }

    $grid.Controls.Add($cap, 0, $row)
    $grid.Controls.Add($Control, 1, $row)
    $script:GridRow = $row + 1
    return $Control
}

$lblDevice = Add-InfoRow -Caption '设备名称' -Control (New-Label -Text $script:Settings.deviceName)
$lblHost = Add-InfoRow -Caption 'Windows 主机名' -Control (New-Label -Text [Environment]::MachineName)

# 局域网 IP 行（含多网卡选择）
$ipPanel = New-Object System.Windows.Forms.TableLayoutPanel
$ipPanel.AutoSize = $true
$ipPanel.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
$ipPanel.ColumnCount = 1
$ipPanel.RowCount = 3
$ipPanel.Margin = New-Object System.Windows.Forms.Padding(0)
[void]$ipPanel.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$ipPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$ipPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$ipPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))

$lblIp = New-Label -Text '尚未获取到局域网 IP' -Color $script:ColorBad
$lblIp.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 12.5, [System.Drawing.FontStyle]::Bold)
$lblIp.Margin = New-Object System.Windows.Forms.Padding(0, 1, 0, 2)
$ipPanel.Controls.Add($lblIp, 0, 0)

$cmbIp = New-Object System.Windows.Forms.ComboBox
$cmbIp.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
$cmbIp.Width = 340
$cmbIp.Font = $script:FontBase
$cmbIp.Visible = $false
$cmbIp.Margin = New-Object System.Windows.Forms.Padding(0, 2, 0, 2)
$ipPanel.Controls.Add($cmbIp, 0, 1)

$lblIpHint = New-Label -Text '检测到多个局域网入口，请选择要发送给客户端的地址。' -Color $script:ColorWarn
$lblIpHint.Visible = $false
$lblIpHint.Margin = New-Object System.Windows.Forms.Padding(0, 3, 0, 2)
$ipPanel.Controls.Add($lblIpHint, 0, 2)

Add-InfoRow -Caption '当前局域网 IPv4' -Control $ipPanel | Out-Null
$lblNic = Add-InfoRow -Caption '网卡名称' -Control (New-Label -Text '—' -Wrap $true)

$userRow = New-Object System.Windows.Forms.FlowLayoutPanel
$userRow.AutoSize = $true
$userRow.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
$userRow.WrapContents = $false
$userRow.Margin = New-Object System.Windows.Forms.Padding(0)
$lblUser = New-Label -Text $script:Settings.sshUser
$lblUser.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10.5, [System.Drawing.FontStyle]::Bold)
$lblPort = New-Label -Text '端口 22' -Color $script:ColorMuted
$lblPort.Margin = New-Object System.Windows.Forms.Padding(18, 2, 0, 0)
$userRow.Controls.Add($lblUser)
$userRow.Controls.Add($lblPort)
Add-InfoRow -Caption 'SSH 登录用户 / 端口' -Control $userRow | Out-Null

$lblService = Add-InfoRow -Caption 'SSH 服务状态' -Control (New-Label -Text '读取中…' -Wrap $true)
$lblListen = Add-InfoRow -Caption '端口监听状态' -Control (New-Label -Text '读取中…' -Wrap $true)
$lblReady = Add-InfoRow -Caption 'SSH 就绪判定' -Control (New-Label -Text '读取中…' -Wrap $true)
$lblFinger = Add-InfoRow -Caption 'Ed25519 指纹' -Control (New-Label -Text '读取中…' -Wrap $true)
$lblFingerMatch = Add-InfoRow -Caption '指纹比对' -Control (New-Label -Text '读取中…' -Wrap $true)
$lblFirewall = Add-InfoRow -Caption '防火墙允许来源' -Control (New-Label -Text '读取中…' -Wrap $true)
$lblClientWarn = Add-InfoRow -Caption '客户端可达性' -Control (New-Label -Text '读取中…' -Wrap $true)

$tip = New-Object System.Windows.Forms.ToolTip
$tip.AutoPopDelay = 30000
foreach ($c in @($lblDevice, $lblHost, $lblNic, $lblService, $lblListen, $lblReady, $lblFinger, $lblFingerMatch, $lblFirewall, $lblClientWarn)) {
    $tip.SetToolTip($c, '')
}

# ---- 右侧预览
$rightPanel = New-Object System.Windows.Forms.TableLayoutPanel
$rightPanel.Dock = 'Fill'
$rightPanel.ColumnCount = 1
$rightPanel.RowCount = 2
$rightPanel.Margin = New-Object System.Windows.Forms.Padding(0)
[void]$rightPanel.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$rightPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$rightPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
$main.Controls.Add($rightPanel, 1, 1)

$previewTitle = New-Label -Text '连接信息预览（「复制连接信息」复制的就是下面这段纯文本）' -Color $script:ColorMuted
$previewTitle.Margin = New-Object System.Windows.Forms.Padding(2, 0, 0, 6)
$rightPanel.Controls.Add($previewTitle, 0, 0)

$preview = New-Object System.Windows.Forms.TextBox
$preview.Multiline = $true
$preview.ReadOnly = $true
$preview.ScrollBars = 'Vertical'
$preview.WordWrap = $true
$preview.Dock = 'Fill'
$preview.BackColor = [System.Drawing.Color]::White
$preview.ForeColor = $script:ColorText
$preview.Font = New-Object System.Drawing.Font('Consolas', 9.5)
$preview.Text = '正在读取…'
$rightPanel.Controls.Add($preview, 0, 1)

# ---- 底部按钮
$buttonBar = New-Object System.Windows.Forms.FlowLayoutPanel
$buttonBar.Dock = 'Fill'
$buttonBar.FlowDirection = 'LeftToRight'
$buttonBar.WrapContents = $false
$buttonBar.Padding = New-Object System.Windows.Forms.Padding(0, 8, 0, 0)
$main.Controls.Add($buttonBar, 0, 2)
$main.SetColumnSpan($buttonBar, 2)

$btnRefresh = New-Button -Text '刷新状态' -Width 124
$btnStart = New-Button -Text '启动 SSH' -Width 124
$btnCopy = New-Button -Text '复制连接信息' -Width 148
$btnAuthorize = New-Button -Text '授权客户端 IP…' -Width 168
$btnClose = New-Button -Text '关闭' -Width 88
foreach ($b in @($btnRefresh, $btnStart, $btnCopy, $btnAuthorize, $btnClose)) {
    $b.Margin = New-Object System.Windows.Forms.Padding(0, 0, 8, 0)
    $buttonBar.Controls.Add($b)
}

$statusStrip = New-Object System.Windows.Forms.StatusStrip
$statusStrip.Font = $script:FontBase
$lblStatus = New-Object System.Windows.Forms.ToolStripStatusLabel
$lblStatus.Text = '就绪'
$lblStatus.Spring = $true
$lblStatus.TextAlign = 'MiddleLeft'
$lblStatusRight = New-Object System.Windows.Forms.ToolStripStatusLabel
$lblStatusRight.Text = ''
[void]$statusStrip.Items.Add($lblStatus)
[void]$statusStrip.Items.Add($lblStatusRight)
$form.Controls.Add($statusStrip)

$form.AcceptButton = $btnRefresh

# ------------------------------------------------------------------ 渲染

function Set-StatusText {
    param([string]$Text, [System.Drawing.Color]$Color = $script:ColorText)
    $lblStatus.Text = $Text
    $lblStatus.ForeColor = $Color
}

function Update-Ui {
    $snap = Get-UiSnapshot
    $script:Snapshot = $snap
    $s = $snap
    $script:UpdatingUi = $true
    try {
        $lblDevice.Text = $s.Settings.deviceName
        $lblHost.Text = $s.HostName
        $tip.SetToolTip($lblDevice, '设备名称来自 config\settings.json；主机名为系统实际名称。')

        # 局域网地址
        $cmbIp.Items.Clear()
        if ($s.Candidates.Count -eq 0) {
            $lblIp.Text = '尚未获取到局域网 IP'
            $lblIp.ForeColor = $script:ColorBad
            $lblIpHint.Visible = $false
            $cmbIp.Visible = $false
            $lblNic.Text = '未找到已连接的有线/无线网卡（已排除回环、虚拟网卡与 169.254 地址）'
            $lblNic.ForeColor = $script:ColorBad
        } else {
            foreach ($c in $s.Candidates) { [void]$cmbIp.Items.Add($c.Display) }
            $lblIp.Text = $s.Selected.IPv4
            $lblIp.ForeColor = $script:ColorText
            $nicText = "$($s.Selected.InterfaceName)（$($s.Selected.Description)）"
            if ($s.Selected.Gateway) { $nicText += "  ·  网关 $($s.Selected.Gateway)" }
            $lblNic.Text = $nicText
            $lblNic.ForeColor = $script:ColorText
            if ($s.Candidates.Count -gt 1) {
                $idx = 0
                for ($i = 0; $i -lt $s.Candidates.Count; $i++) {
                    if ($s.Candidates[$i].IPv4 -eq $s.Selected.IPv4) { $idx = $i }
                }
                $cmbIp.SelectedIndex = $idx
                $cmbIp.Visible = $true
                $lblIpHint.Visible = $true
            } else {
                $cmbIp.Visible = $false
                $lblIpHint.Visible = $false
            }
        }
        $tip.SetToolTip($lblIp, [string]$lblIp.Text)
        $tip.SetToolTip($lblNic, [string]$lblNic.Text)

        $lblUser.Text = $s.Settings.sshUser
        $lblPort.Text = "端口 $($s.Listener.PrimaryPort)"

        # 服务
        if (-not $s.Service.Exists) {
            $lblService.Text = '未找到 sshd 服务'
            $lblService.ForeColor = $script:ColorBad
        } else {
            $svcText = "$($s.Service.StatusText)（服务 sshd · 启动类型 $($s.Service.StartTypeText)）"
            if ($s.Service.Status -eq 'Running') { $svcText += "  ·  失败恢复：$($s.Service.FailureText)" }
            $lblService.Text = $svcText
            $lblService.ForeColor = if ($s.Service.Status -eq 'Running') { $script:ColorOk } else { $script:ColorBad }
        }
        $tip.SetToolTip($lblService, [string]$lblService.Text)

        # 监听
        if ($s.Listener.HasSshdListener) {
            $lblListen.Text = "$($s.Listener.ListeningText)  ·  $($s.Listener.MatchMode)"
            $lblListen.ForeColor = if ($s.Listener.LanUsable) { $script:ColorOk } else { $script:ColorWarn }
        } else {
            $lblListen.Text = "未监听（$($s.Listener.Error)）"
            $lblListen.ForeColor = $script:ColorBad
        }
        $tip.SetToolTip($lblListen, [string]$lblListen.Text)

        # 就绪
        $readiness = Get-SshReadiness -Service $s.Service -Listener $s.Listener -Candidates $s.Candidates
        if ($readiness.Ready) {
            $lblReady.Text = '就绪（本机条件已满足；不代表任何客户端已实际登录成功）'
            $lblReady.ForeColor = $script:ColorOk
        } else {
            $lblReady.Text = '未就绪：' + ($readiness.Reasons -join '；')
            $lblReady.ForeColor = $script:ColorBad
        }
        $tip.SetToolTip($lblReady, [string]$lblReady.Text)

        # 指纹
        if ($s.HostKey.Fingerprint) {
            $lblFinger.Text = $s.HostKey.Fingerprint
            $lblFinger.ForeColor = $script:ColorText
            $lblFingerMatch.Text = $s.HostKey.MatchText
            $lblFingerMatch.ForeColor = switch ($s.HostKey.Match) {
                '一致' { $script:ColorOk }
                '不一致' { $script:ColorBad }
                default { $script:ColorWarn }
            }
        } else {
            $lblFinger.Text = '无法读取（' + $s.HostKey.Error + '）'
            $lblFinger.ForeColor = $script:ColorWarn
            $lblFingerMatch.Text = '未核实（无法读到实际指纹，不使用历史值替代）'
            $lblFingerMatch.ForeColor = $script:ColorWarn
        }
        $tip.SetToolTip($lblFinger, ([string]$lblFinger.Text + '  来源：' + $s.HostKey.Source))
        $tip.SetToolTip($lblFingerMatch, [string]$lblFingerMatch.Text)

        # 防火墙
        if ($s.Firewall.Available) {
            $lblFirewall.Text = Format-FirewallSources -Firewall $s.Firewall -Port $s.Listener.PrimaryPort
            $lblFirewall.ForeColor = if ($s.Firewall.AnySource) { $script:ColorWarn } else { $script:ColorText }
        } else {
            $lblFirewall.Text = '未核实（' + $s.Firewall.Error + '）'
            $lblFirewall.ForeColor = $script:ColorWarn
        }
        $tip.SetToolTip($lblFirewall, [string]$lblFirewall.Text)

        # 客户端可达性提示
        if (-not $s.Firewall.Available) {
            $lblClientWarn.Text = '防火墙来源未核实（权限不足），无法判断客户端是否被放行。'
            $lblClientWarn.ForeColor = $script:ColorWarn
        } elseif ($s.Firewall.AnySource) {
            $lblClientWarn.Text = '当前入站规则允许所有来源；若客户端 IP 变化通常仍可连接。'
            $lblClientWarn.ForeColor = $script:ColorMuted
        } elseif ($s.Firewall.Rules.Count -eq 0) {
            $lblClientWarn.Text = "未找到允许 TCP $($s.Listener.PrimaryPort) 的入站规则，客户端可能无法连接。"
            $lblClientWarn.ForeColor = $script:ColorBad
        } else {
            $srcAll = @()
            foreach ($r in $s.Firewall.Rules) { $srcAll += $r.Sources }
            $lblClientWarn.Text = '入站规则仅允许：' + (($srcAll | Select-Object -Unique) -join '、') + '。客户端 IP 不在其中时，请用「授权客户端 IP…」添加。'
            $lblClientWarn.ForeColor = $script:ColorWarn
        }
        $tip.SetToolTip($lblClientWarn, [string]$lblClientWarn.Text)

        # 预览
        $text = New-ConnectionInfoText -Snapshot $snap
        $script:LastCopyText = $text
        $preview.Text = $text
        $preview.SelectionStart = 0
        $preview.SelectionLength = 0

        $lblStatusRight.Text = if ($script:IsAdmin) { '当前权限：管理员' } else { '当前权限：标准用户（修改系统设置时弹出 UAC）' }
        $adminLabel.Text = if ($script:IsAdmin) { '已以管理员身份运行' } else { '标准用户运行 · 需要时弹出 UAC' }
    } finally {
        $script:UpdatingUi = $false
    }
    Set-StatusText -Text ('最近刷新：' + (Format-SnapshotTime -Time $snap.CheckedAt)) -Color $script:ColorMuted
}

# ------------------------------------------------------------------ 提权调用

function Invoke-ElevatedAction {
    param([string]$Action, [hashtable]$Extra = @{})

    $elevated = Join-Path $script:Root 'SshHelper.Elevated.ps1'
    if (-not (Test-Path -LiteralPath $elevated)) { throw "缺少提权脚本：$elevated" }
    $resultFile = Join-Path $env:TEMP ('sshhelper-elev-' + [guid]::NewGuid().ToString('N') + '.json')
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + $elevated + '"'), '-Action', $Action, '-ResultFile', ('"' + $resultFile + '"'))
    foreach ($k in $Extra.Keys) {
        $argList += ('-' + $k)
        $argList += ('"' + [string]$Extra[$k] + '"')
    }

    $proc = $null
    try {
        $proc = Start-Process -FilePath (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList $argList -Verb RunAs -PassThru -ErrorAction Stop
    } catch {
        return [pscustomobject]@{ Success = $false; Canceled = $true; Message = '已取消管理员授权（UAC），未做任何系统修改。'; Details = @() }
    }

    if (-not $proc.WaitForExit(180000)) {
        try { $proc.Kill() } catch { }
        return [pscustomobject]@{ Success = $false; Canceled = $false; Message = '提权操作超时（180 秒）。'; Details = @() }
    }

    if (Test-Path -LiteralPath $resultFile) {
        try {
            $json = [System.IO.File]::ReadAllText($resultFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue
            return [pscustomobject]@{
                Success  = [bool]$json.success
                Canceled = $false
                Message  = [string]$json.message
                Details  = @($json.details)
            }
        } catch {
            Write-GuiLog ('读取提权结果失败：' + $_.Exception.Message)
        }
    }
    return [pscustomobject]@{ Success = $false; Canceled = $false; Message = '提权脚本未返回结果（可能被取消或执行失败）。'; Details = @() }
}

function Show-Result {
    param($Result, [string]$Title = 'SSH 连接助手')
    if ($Result.Canceled) {
        Set-StatusText -Text '已取消管理员授权，未修改系统设置。' -Color $script:ColorMuted
        return
    }
    $detail = if ($Result.Details -and @($Result.Details).Count -gt 0) { "`r`n`r`n" + (@($Result.Details) -join "`r`n") } else { '' }
    $icon = if ($Result.Success) { 'Information' } else { 'Warning' }
    [System.Windows.Forms.MessageBox]::Show(($Result.Message + $detail), $Title, 'OK', $icon) | Out-Null
}

# ------------------------------------------------------------------ 刷新与按钮

function Invoke-Refresh {
    if ($script:Busy) { return }
    $script:Busy = $true
    $btnRefresh.Enabled = $false
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    Set-StatusText -Text '正在读取网络、服务、监听、防火墙与指纹…' -Color $script:ColorMuted
    [System.Windows.Forms.Application]::DoEvents()
    try {
        Update-Ui
    } catch {
        Write-GuiLog ('刷新失败：' + $_.Exception.Message)
        Set-StatusText -Text ('刷新失败：' + $_.Exception.Message) -Color $script:ColorBad
    } finally {
        $btnRefresh.Enabled = $true
        $form.Cursor = [System.Windows.Forms.Cursors]::Default
        $script:Busy = $false
    }
}

$btnRefresh.Add_Click({ Invoke-Refresh })

$cmbIp.Add_SelectedIndexChanged({
    if ($script:UpdatingUi) { return }
    if ($script:Snapshot -and $cmbIp.SelectedIndex -ge 0 -and $cmbIp.SelectedIndex -lt $script:Snapshot.Candidates.Count) {
        $script:SelectedIp = $script:Snapshot.Candidates[$cmbIp.SelectedIndex].IPv4
        Invoke-Refresh
    }
})

$btnStart.Add_Click({
    if (-not $script:Snapshot) { Invoke-Refresh }
    if (-not $script:Snapshot) { return }
    if (-not $script:Snapshot.Service.Exists) {
        [System.Windows.Forms.MessageBox]::Show('未找到 sshd 服务，无法启动。', 'SSH 连接助手', 'OK', 'Warning') | Out-Null
        return
    }
    if ($script:Snapshot.Service.Status -eq 'Running') {
        [System.Windows.Forms.MessageBox]::Show(
            "sshd 服务已在运行，本程序不会无故重启服务。" + "`r`n`r`n如需重新读取状态，请点击「刷新状态」。",
            'SSH 连接助手', 'OK', 'Information') | Out-Null
        return
    }
    $answer = [System.Windows.Forms.MessageBox]::Show(
        "将通过管理员授权（UAC）执行：" + "`r`n" +
        "  · 把 sshd 启动类型设为「自动（开机启动）」" + "`r`n" +
        "  · 配置失败恢复（60/120/300 秒后重试，24 小时重置）" + "`r`n" +
        "  · 启动 sshd 服务" + "`r`n`r`n" +
        "不会修改 sshd_config、主机密钥、客户端授权公钥和既有防火墙规则。" + "`r`n`r`n是否继续？",
        'SSH 连接助手', 'YesNo', 'Question')
    if ($answer -ne 'Yes') { return }

    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    Set-StatusText -Text '正在请求管理员权限并启动 sshd…' -Color $script:ColorWarn
    try { $r = Invoke-ElevatedAction -Action 'EnsureService' }
    finally { $form.Cursor = [System.Windows.Forms.Cursors]::Default }
    Show-Result -Result $r
    Invoke-Refresh
})

$btnCopy.Add_Click({
    if (-not $script:Snapshot) { Invoke-Refresh }
    if (-not $script:Snapshot) { return }
    $text = New-ConnectionInfoText -Snapshot $script:Snapshot
    if (Copy-TextToClipboard -Text $text) {
        Set-StatusText -Text ('已复制连接信息 · ' + (Format-SnapshotTime -Time (Get-Date))) -Color $script:ColorOk
        $lblStatusRight.Text = '已复制到剪贴板'
    } else {
        [System.Windows.Forms.MessageBox]::Show('复制到剪贴板失败，请稍后重试。', 'SSH 连接助手', 'OK', 'Warning') | Out-Null
    }
})

$btnClose.Add_Click({ $form.Close() })

$btnAuthorize.Add_Click({
    if (-not $script:Snapshot) { Invoke-Refresh }
    if (-not $script:Snapshot) { return }
    Show-AuthorizeDialog
})

# ------------------------------------------------------------------ 授权对话框

function Show-AuthorizeDialog {
    $snap = $script:Snapshot
    $ports = @($snap.Listener.AllPorts)
    if ($ports.Count -eq 0) { $ports = @(22) }
    $portText = ($ports -join ',')

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = '授权客户端 IP'
    $dlg.Font = $script:FontBase
    $dlg.StartPosition = 'CenterParent'
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.ShowInTaskbar = $false
    $dlg.ClientSize = New-Object System.Drawing.Size(620, 486)
    $dlg.BackColor = [System.Drawing.Color]::White

    $lblIntro = New-Label -Text ("仅为「SSH 服务 + 实际 TCP 端口 $portText」新增一条入站允许规则，来源限定为下面填写的客户端地址。" + "`r`n" + '既有允许来源和既有规则会保留；不关闭防火墙，也不放行所有来源。') -Wrap $true
    $lblIntro.Location = New-Object System.Drawing.Point(18, 16)
    $lblIntro.Width = 580
    $dlg.Controls.Add($lblIntro)

    $lblIpCaption = New-Label -Text '客户端 IPv4：'
    $lblIpCaption.Location = New-Object System.Drawing.Point(18, 92)
    $dlg.Controls.Add($lblIpCaption)

    $txtIp = New-Object System.Windows.Forms.TextBox
    $txtIp.Width = 210
    $txtIp.Location = New-Object System.Drawing.Point(118, 89)
    $txtIp.Font = New-Object System.Drawing.Font('Consolas', 10.5)
    $dlg.Controls.Add($txtIp)

    $lblCheck = New-Label -Text '' -Color $script:ColorMuted -Wrap $true
    $lblCheck.Location = New-Object System.Drawing.Point(18, 122)
    $lblCheck.Width = 580
    $dlg.Controls.Add($lblCheck)

    $grp = New-Object System.Windows.Forms.GroupBox
    $grp.Text = '准备新增的规则（点击「确认授权」并经 UAC 后执行）'
    $grp.Location = New-Object System.Drawing.Point(18, 156)
    $grp.Size = New-Object System.Drawing.Size(584, 226)
    $dlg.Controls.Add($grp)

    $txtPreview = New-Object System.Windows.Forms.TextBox
    $txtPreview.Multiline = $true
    $txtPreview.ReadOnly = $true
    $txtPreview.ScrollBars = 'Vertical'
    $txtPreview.Dock = 'Fill'
    $txtPreview.Font = New-Object System.Drawing.Font('Consolas', 9)
    $txtPreview.BackColor = [System.Drawing.Color]::FromArgb(250, 250, 251)
    $grp.Controls.Add($txtPreview)

    $lblNote = New-Label -Text '该操作仅在你主动点击后执行，不会在安装或每次启动时自动添加来源。' -Color $script:ColorMuted -Wrap $true
    $lblNote.Location = New-Object System.Drawing.Point(18, 392)
    $lblNote.Width = 584
    $dlg.Controls.Add($lblNote)

    $btnConfirm = New-Button -Text '确认授权' -Width 110
    $btnConfirm.Location = New-Object System.Drawing.Point(368, 430)
    $btnCancel = New-Button -Text '取消' -Width 90
    $btnCancel.Location = New-Object System.Drawing.Point(490, 430)
    $dlg.Controls.Add($btnConfirm)
    $dlg.Controls.Add($btnCancel)
    $dlg.AcceptButton = $btnConfirm
    $dlg.CancelButton = $btnCancel

    $renderPreview = {
        param([string]$ip)
        $btnConfirm.Text = '确认授权'
        $err = Test-ClientIpv4 -Ip $ip
        if ($err) {
            $txtPreview.Text = '请先填写有效的客户端 IPv4 地址。' + "`r`n`r`n" + '格式示例：192.168.1.100'
            $btnConfirm.Enabled = $false
            $lblCheck.Text = $err
            $lblCheck.ForeColor = $script:ColorWarn
            return
        }
        $clean = $ip.Trim()
        $covered = Test-PortSourceAlreadyAllowed -ClientIp $clean -Port $ports[0]
        if ($covered.Covered) {
            $txtPreview.Text = "现有规则已覆盖该地址，无需新增。" + "`r`n`r`n" + '说明：' + $covered.Detail + "`r`n规则：" + $covered.ByRule + "`r`n`r`n点击「确认授权」不会重复添加规则。"
            $btnConfirm.Text = '确认（无需变更）'
            $btnConfirm.Enabled = $true
            $lblCheck.Text = '格式有效；该地址已在现有允许来源内。'
            $lblCheck.ForeColor = $script:ColorOk
            return
        }
        $btnConfirm.Enabled = $true
        $lblCheck.Text = '格式有效，可以授权。'
        $lblCheck.ForeColor = $script:ColorOk
        $lines = @()
        $idx = 1
        foreach ($p in $ports) {
            $lines += "规则 $idx"
            $lines += "  规则名称：$($script:Settings.rulePrefix)$clean-$p"
            $lines += '  方向 / 操作：入站 / 允许'
            $lines += '  协议：TCP'
            $lines += "  本地端口：$p"
            $lines += "  远程地址：$clean （仅此一个地址）"
            $lines += '  程序：C:\Windows\System32\OpenSSH\sshd.exe'
            $lines += "  配置文件：$($script:Settings.profile)"
            $lines += "  分组：$($script:Settings.ruleGroup)"
            $lines += ''
            $idx++
        }
        $lines += '既有规则与允许来源保持不变。'
        $txtPreview.Text = ($lines -join "`r`n")
    }

    $txtIp.Add_TextChanged({ & $renderPreview $txtIp.Text })
    $btnCancel.Add_Click({ $dlg.DialogResult = 'Cancel'; $dlg.Close() })

    $btnConfirm.Add_Click({
        $err = Test-ClientIpv4 -Ip $txtIp.Text
        if ($err) {
            [System.Windows.Forms.MessageBox]::Show($err, '授权客户端 IP', 'OK', 'Warning') | Out-Null
            return
        }
        $clean = $txtIp.Text.Trim()
        $covered = Test-PortSourceAlreadyAllowed -ClientIp $clean -Port $ports[0]
        if ($covered.Covered) {
            [System.Windows.Forms.MessageBox]::Show(("现有规则已覆盖 $clean（" + $covered.Detail + "）。`r`n`r`n未做任何修改。"), '授权客户端 IP', 'OK', 'Information') | Out-Null
            $dlg.DialogResult = 'OK'
            $dlg.Close()
            return
        }
        $dlg.UseWaitCursor = $true
        $r = Invoke-ElevatedAction -Action 'AddClient' -Extra @{ ClientIp = $clean; Ports = $portText }
        $dlg.UseWaitCursor = $false
        Show-Result -Result $r -Title '授权客户端 IP'
        if ($r.Success -or $r.Canceled) {
            if ($r.Success) {
                $dlg.DialogResult = 'OK'
                $dlg.Close()
            }
        }
    })

    & $renderPreview ''
    [void]$dlg.ShowDialog($form)
    Invoke-Refresh
}

# ------------------------------------------------------------------ 启动

$form.Add_Shown({ Invoke-Refresh })
$form.Add_FormClosed({ })

# 兜底：界面线程中的未处理异常写入日志并用中文提示，避免弹出 .NET 原始错误框
[System.Windows.Forms.Application]::add_ThreadException({
    param($sender, $e)
    $msg = $e.Exception.Message
    Write-GuiLog ('未处理异常：' + $msg + "`r`n" + $e.Exception.StackTrace)
    [System.Windows.Forms.MessageBox]::Show(
        ('程序遇到一个问题：' + "`r`n" + $msg + "`r`n`r`n" + '已记录到 logs\gui.log，可以点击「刷新状态」重试。'),
        'SSH 连接助手', 'OK', 'Warning') | Out-Null
})

$null = $form.Handle

if ($SelfTest) {
    try {
        Update-Ui
        $report = New-Object System.Collections.ArrayList
        [void]$report.Add('SELFTEST_OK')
        [void]$report.Add('--- status ---')
        [void]$report.Add('device=' + $lblDevice.Text)
        [void]$report.Add('host=' + $lblHost.Text)
        [void]$report.Add('ip=' + $lblIp.Text)
        [void]$report.Add('nic=' + $lblNic.Text)
        [void]$report.Add('port=' + $lblPort.Text)
        [void]$report.Add('service=' + $lblService.Text)
        [void]$report.Add('listen=' + $lblListen.Text)
        [void]$report.Add('ready=' + $lblReady.Text)
        [void]$report.Add('fingerprint=' + $lblFinger.Text)
        [void]$report.Add('fingerprintMatch=' + $lblFingerMatch.Text)
        [void]$report.Add('firewall=' + $lblFirewall.Text)
        [void]$report.Add('clientWarn=' + $lblClientWarn.Text)
        [void]$report.Add('--- copy text ---')
        [void]$report.Add($script:LastCopyText)
        $out = if ($SelfTestOutput) { $SelfTestOutput } else { Join-Path $script:Root 'logs\selftest.txt' }
        $dir = Split-Path -Parent $out
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [System.IO.File]::WriteAllLines($out, $report.ToArray(), (New-Object System.Text.UTF8Encoding($true)))
        Write-Output 'SELFTEST_OK'
        Write-Output ('output=' + $out)
    } catch {
        Write-Output ('SELFTEST_FAIL: ' + $_.Exception.Message)
        Write-GuiLog ('自检失败：' + $_.Exception.Message)
        exit 1
    }
    $form.Dispose()
    exit 0
}

[System.Windows.Forms.Application]::EnableVisualStyles()
try {
    [void]$form.ShowDialog()
} catch {
    Write-GuiLog ('界面异常：' + $_.Exception.Message + "`r`n" + $_.ScriptStackTrace)
    [System.Windows.Forms.MessageBox]::Show(('程序发生异常：' + "`r`n" + $_.Exception.Message), 'SSH 连接助手', 'OK', 'Error') | Out-Null
} finally {
    $form.Dispose()
}

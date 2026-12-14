# SSH 连接助手 - 安装脚本
# 该脚本会通过 UAC 提权执行，完成：安装程序文件、写基线、配置 sshd、创建桌面快捷方式、首次自检。

param(
    [string]$SourceRoot = $PSScriptRoot,
    [string]$InstallRoot = '',
    [ValidateNotNullOrEmpty()][string]$DeviceName = [Environment]::MachineName,
    [ValidateNotNullOrEmpty()][string]$SshUser = [Environment]::UserName,
    [switch]$SkipServiceConfig,
    [switch]$SkipShortcut,
    [switch]$NoElevate
)

$ErrorActionPreference = 'Stop'

$source = [System.IO.Path]::GetFullPath($SourceRoot)
if (-not (Test-Path -LiteralPath (Join-Path $source 'SshHelper.ps1'))) {
    throw "安装源目录不正确：$source（缺少 SshHelper.ps1）"
}

if (-not $InstallRoot) {
    $InstallRoot = Join-Path $env:USERPROFILE 'Tools\SSH-Helper'
}
$dest = [System.IO.Path]::GetFullPath($InstallRoot)
if ($source.TrimEnd('\') -ieq $dest.TrimEnd('\')) {
    throw '请从下载后解压的目录运行安装，不要从已安装的 Tools\SSH-Helper 目录运行。'
}

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Log {
    param([string]$Message)
    Write-Host $Message
    try {
        $logDir = Join-Path $dest 'logs'
        if (Test-Path -LiteralPath $logDir) {
            Add-Content -LiteralPath (Join-Path $logDir 'install.log') -Value ('{0}  {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message) -Encoding UTF8
        }
    } catch { }
}

# ---------------------------------------------------------------- 自提权

if (-not (Test-IsAdmin) -and -not $NoElevate) {
    Write-Host '需要管理员权限完成安装（复制程序、配置服务、创建桌面快捷方式）。正在请求 UAC…'
    $self = Join-Path $source 'Install-SshHelper.ps1'
    $childArgs = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', ('"' + $self + '"'),
        '-SourceRoot', ('"' + $source + '"'),
        '-InstallRoot', ('"' + $dest + '"'),
        '-DeviceName', ('"' + $DeviceName + '"'),
        '-SshUser', ('"' + $SshUser + '"')
    )
    if ($SkipServiceConfig) { $childArgs += '-SkipServiceConfig' }
    if ($SkipShortcut) { $childArgs += '-SkipShortcut' }
    try {
        $p = Start-Process -FilePath (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList $childArgs -Verb RunAs -PassThru -ErrorAction Stop
    } catch {
        throw '已取消管理员授权，安装未执行。'
    }
    $p.WaitForExit()
    exit $p.ExitCode
}

if (-not (Test-IsAdmin)) { throw '安装需要管理员权限。' }

# ---------------------------------------------------------------- 目录

Write-Log "安装源：$source"
Write-Log "安装目标：$dest"

$utf8Bom = New-Object System.Text.UTF8Encoding($true)
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Set-FileContent {
    param([string]$Path, [string]$Content, [bool]$Bom = $true)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $enc = if ($Bom) { $utf8Bom } else { $utf8NoBom }
    [System.IO.File]::WriteAllText($Path, $Content, $enc)
}

if (-not (Test-Path -LiteralPath $dest)) { New-Item -ItemType Directory -Path $dest -Force | Out-Null }
foreach ($sub in @('lib', 'config', 'logs', 'docs')) {
    $p = Join-Path $dest $sub
    if (-not (Test-Path -LiteralPath $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
}

# 清理源码目录中不应复制的测试产物（不做删除，仅按白名单复制）
Copy-Item -LiteralPath (Join-Path $source 'SshHelper.ps1') -Destination (Join-Path $dest 'SshHelper.ps1') -Force
Copy-Item -LiteralPath (Join-Path $source 'SshHelper.Elevated.ps1') -Destination (Join-Path $dest 'SshHelper.Elevated.ps1') -Force
Copy-Item -LiteralPath (Join-Path $source 'Install-SshHelper.ps1') -Destination (Join-Path $dest 'Install-SshHelper.ps1') -Force
foreach ($f in @('SshHelper.Common.ps1', 'SshHelper.Admin.ps1')) {
    Copy-Item -LiteralPath (Join-Path $source ("lib\$f")) -Destination (Join-Path $dest ("lib\$f")) -Force
}
Copy-Item -LiteralPath (Join-Path $source 'Uninstall-SshHelper.ps1') -Destination (Join-Path $dest 'Uninstall-SshHelper.ps1') -Force
Copy-Item -LiteralPath (Join-Path $source 'Restore-OriginalSettings.ps1') -Destination (Join-Path $dest 'Restore-OriginalSettings.ps1') -Force
Copy-Item -LiteralPath (Join-Path $source 'Authorize-Client.ps1') -Destination (Join-Path $dest 'Authorize-Client.ps1') -Force

$settingsPath = Join-Path $dest 'config\settings.json'
if (-not (Test-Path -LiteralPath $settingsPath)) {
    $templatePath = Join-Path $source 'config\settings.json'
    $initialSettings = [System.IO.File]::ReadAllText($templatePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $initialSettings | Add-Member -NotePropertyName 'deviceName' -NotePropertyValue $DeviceName -Force
    $initialSettings | Add-Member -NotePropertyName 'sshUser' -NotePropertyValue $SshUser -Force
    Set-FileContent -Path $settingsPath -Content ($initialSettings | ConvertTo-Json -Depth 8) -Bom $false
    Write-Log '已为当前电脑生成 config\settings.json（保留已有配置不被覆盖）。'
} else {
    Write-Log '配置文件已存在，保留现有设置（不覆盖用户修改）。'
}

# ---------------------------------------------------------------- 记录基线

$commonPath = Join-Path $dest 'lib\SshHelper.Common.ps1'
. $commonPath
$settings = Get-HelperSettings

$baselinePath = Join-Path $dest 'config\baseline.json'
$baselineTextPath = Join-Path $dest 'docs\baseline.txt'
if (-not (Test-Path -LiteralPath $baselinePath)) {
    try {
        $baseline = New-BaselineSnapshot -ExpectedFingerprint $settings.expectedEd25519Sha256
        Set-FileContent -Path $baselinePath -Content ($baseline | ConvertTo-Json -Depth 8) -Bom $false
        Set-FileContent -Path $baselineTextPath -Content ('') -Bom $true
        Write-BaselineText -Baseline ([pscustomobject]$baseline) -Path $baselineTextPath
        Write-Log '已记录安装前原始服务设置：config\baseline.json 与 docs\baseline.txt'
    } catch {
        Write-Log ('记录基线失败（不影响安装）：' + $_.Exception.Message)
    }
} else {
    Write-Log '基线文件已存在，保留首次安装记录（不覆盖）。'
}

# ---------------------------------------------------------------- 配置服务

if (-not $SkipServiceConfig) {
    Write-Log '正在配置 sshd：开机自动启动 + 失败恢复 + 启动服务。'
    $resultFile = Join-Path $env:TEMP ('sshhelper-install-' + [guid]::NewGuid().ToString('N') + '.json')
    $elevArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + (Join-Path $dest 'SshHelper.Elevated.ps1') + '"'), '-Action', 'EnsureService', '-ResultFile', ('"' + $resultFile + '"'))
    $ep = Start-Process -FilePath (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList $elevArgs -PassThru -WindowStyle Hidden
    $ep.WaitForExit()
    if (Test-Path -LiteralPath $resultFile) {
        $j = [System.IO.File]::ReadAllText($resultFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue
        Write-Log ('服务配置结果：' + $j.message)
        foreach ($d in $j.details) { Write-Log ('  - ' + $d) }
        if (-not $j.success) { throw ('服务配置失败：' + $j.message) }
    } else {
        throw '服务配置未返回结果。'
    }

    # 复制安装日志到目标目录
}

# ---------------------------------------------------------------- 快捷方式

if (-not $SkipShortcut) {
    $desktop = [Environment]::GetFolderPath('Desktop')
    $lnkPath = Join-Path $desktop 'SSH 连接助手.lnk'
    $mainScript = Join-Path $dest 'SshHelper.ps1'
    $target = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $working = $dest
    $icon = Join-Path $env:WINDIR 'System32\OpenSSH\sshd.exe'
    if (-not (Test-Path -LiteralPath $icon)) { $icon = Join-Path $env:WINDIR 'System32\shell32.dll' }

    $shell = New-Object -ComObject WScript.Shell
    $lnk = $shell.CreateShortcut($lnkPath)
    $lnk.TargetPath = $target
    $lnk.Arguments = '-NoLogo -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "' + $mainScript + '"'
    $lnk.WorkingDirectory = $working
    $lnk.Description = 'SSH 连接助手 - 查看本机 SSH 状态并复制连接信息'
    $lnk.IconLocation = "$icon,0"
    $lnk.WindowStyle = 1
    $lnk.Save()
    $check = Test-Path -LiteralPath $lnkPath
    Write-Log ("桌面快捷方式：$lnkPath（存在：$check）")
    if (-not $check) { throw '创建桌面快捷方式失败。' }
}

# ---------------------------------------------------------------- 首次自检

$selftestOut = Join-Path $dest 'logs\selftest.txt'
try {
    $stArgs = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"' + (Join-Path $dest 'SshHelper.ps1') + '"'), '-SelfTest', '-SelfTestOutput', ('"' + $selftestOut + '"'))
    $stp = Start-Process -FilePath (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList $stArgs -PassThru -WindowStyle Hidden -Wait
    if (Test-Path -LiteralPath $selftestOut) {
        Write-Log "首次自检已写入：$selftestOut"
    } else {
        Write-Log '首次自检未生成输出（不影响安装，可在程序中点击「刷新状态」）。'
    }
} catch {
    Write-Log ('首次自检异常：' + $_.Exception.Message)
}

Write-Log '安装完成。'
Write-Host ''
Write-Host '安装完成！' -ForegroundColor Green
Write-Host "程序位置：$dest"
Write-Host "桌面快捷方式：$(Join-Path ([Environment]::GetFolderPath('Desktop')) 'SSH 连接助手.lnk')"
exit 0

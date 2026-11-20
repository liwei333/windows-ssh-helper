# SSH 连接助手（小美1 / LIUGANG）

一个轻量的 PowerShell + WinForms 小工具，用来在 Windows 本机查看 SSH 接入状态，并把连接信息一键复制给另一台电脑上的 Codex。

## 从源码安装

本仓库保存小美1上已安装的助手源码。需要 Windows PowerShell 5.1、系统自带的 WinForms，以及已安装的 Windows OpenSSH Server；安装脚本会请求管理员 UAC 授权。

下载仓库 ZIP 并解压，或使用 Git 克隆后，在 Windows PowerShell 中进入源码目录执行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install-SshHelper.ps1
```

默认安装到当前用户的 `%USERPROFILE%\Tools\SSH-Helper`，并创建桌面快捷方式。请从下载或克隆的源码目录运行安装脚本，不要在已安装的目标目录中运行，避免源文件与目标文件相同。

当前 `config\settings.json` 和代码内置默认值针对小美1，包括设备名、登录用户、历史 IP 和可信主机指纹。在其他 Windows 电脑上使用前，应按目标电脑的实际信息更新配置，不能沿用小美1的主机指纹或假定客户端公钥已获授权。

仓库不包含小美1的运行日志和安装前回退基线；安装时会在目标电脑首次生成 `config\baseline.json` 及 `docs\baseline.txt`。这些文件仅供对应电脑本地使用，不应复制其他电脑的基线作为回退依据。

- 程序目录：`C:\Users\liugang\Tools\SSH-Helper`
- 桌面快捷方式：`C:\Users\liugang\Desktop\SSH 连接助手.lnk`
- 运行环境：Windows 自带 Windows PowerShell 5.1 + .NET WinForms，未安装任何额外开发环境

## 日常使用

1. 双击桌面上的“SSH 连接助手”。
2. 程序每次打开或点击“刷新状态”都会重新读取：局域网 IPv4、网卡名称、sshd 服务状态、端口监听、防火墙来源、服务器 Ed25519 指纹。
3. 点“复制连接信息”，得到一段纯文本，直接发给另一台电脑上的 Codex。

普通查看和复制**不需要管理员权限**。只有下面两个动作会弹出标准 UAC：

- “启动 SSH”：把 sshd 设为开机自动启动、配置失败恢复、在服务停止时启动服务。
- “授权客户端 IP…”：为用户主动填写的客户端地址新增一条 SSH 入站允许规则。

## 界面字段说明

| 字段 | 含义 |
| --- | --- |
| 设备名称 | 配置中的友好名（`config\settings.json` 的 `deviceName`，当前为“小美1”） |
| Windows 主机名 | 系统实际主机名（当前 `LIUGANG`） |
| 当前局域网 IPv4 | 每次动态读取，排除回环、`169.254.x.x` 和虚拟网卡；有多个入口时可下拉选择 |
| 网卡名称 | 与所选地址对应的网卡名称、描述与网关 |
| SSH 登录用户 / 端口 | 登录用户（`liugang`）与实际 TCP 端口（从 sshd_config 与监听中读取） |
| SSH 服务状态 | sshd 服务状态 + 启动类型 + 失败恢复摘要 |
| 端口监听状态 | 由 sshd 进程实际持有的监听地址与端口 |
| SSH 就绪判定 | 服务运行 + 端口由 sshd 监听 + 存在可用局域网地址，三者同时满足才显示“就绪” |
| Ed25519 指纹 | 只读取 `ssh_host_ed25519_key.pub` 或本机 `ssh-keyscan` 的公钥信息计算，不接触私钥 |
| 指纹比对 | 与 `config\settings.json` 中记录的指纹比对，不一致会明确提示，不会自动更换密钥 |
| 防火墙允许来源 | 读取现有 SSH 入站规则的来源限制；权限不足时明确显示“未核实” |

“就绪”只说明 **Windows 本机**已具备接入条件，不代表任何客户端已完成实际登录。

## 做了哪些系统设置

1. `sshd` 启动类型：手动 → 自动（开机自动启动，不依赖用户登录桌面）。
2. `sshd` 失败恢复：第 1/2/3 次失败后分别等待 60/120/300 秒重启，24 小时重置计数。
3. sshd 服务已在运行时不重启。

**没有改动**：`sshd_config`、主机密钥、`authorized_keys` / `administrators_authorized_keys`、既有防火墙规则内容。没有重装 OpenSSH，也没有重新生成密钥。

## 授权客户端 IP

“授权客户端 IP…”只在用户主动点击后执行：

- 只新增“入站 / 允许 / TCP / 实际 SSH 端口 / 程序 sshd.exe / 来源=用户填写的单个地址”的规则；
- 规则名形如 `SshHelper-Allow-<IP>-<端口>`，分组“SSH 连接助手”，便于识别与回退；
- 既有允许来源和既有规则全部保留；
- 同一地址已存在授权时不会再添加（显示“已存在相同授权”或“现有规则已覆盖”）。

不会关闭防火墙，不会放行所有来源，也不会在安装或每次启动时自动添加来源。

## 回退

需要恢复安装前状态时（管理员权限）：

```powershell
powershell -ExecutionPolicy Bypass -File "C:\Users\liugang\Tools\SSH-Helper\Restore-OriginalSettings.ps1"
```

该脚本按 `config\baseline.json` 恢复 sshd 的启动类型与失败恢复，并删除本助手添加的防火墙规则；不触碰服务本身、主机密钥、配置文件与客户端公钥。

完整卸载（包含删除桌面快捷方式）：

```powershell
powershell -ExecutionPolicy Bypass -File "C:\Users\liugang\Tools\SSH-Helper\Uninstall-SshHelper.ps1"
```

## 目录结构

```
C:\Users\liugang\Tools\SSH-Helper\
├─ SshHelper.ps1                主程序（界面 + 状态采集）
├─ SshHelper.Elevated.ps1       提权执行体（服务设置 / 防火墙授权 / 回退）
├─ Install-SshHelper.ps1        安装脚本（可重复运行，幂等）
├─ Uninstall-SshHelper.ps1      卸载脚本
├─ Restore-OriginalSettings.ps1 回退脚本
├─ Authorize-Client.ps1         命令行授权入口（可选）
├─ lib\
│   ├─ SshHelper.Common.ps1     只读采集逻辑（网络/服务/监听/防火墙/指纹/文本）
│   └─ SshHelper.Admin.ps1      管理员操作逻辑（服务配置/防火墙增删）
├─ config\
│   ├─ settings.json            设备名、登录用户、已记录指纹、规则前缀
│   └─ baseline.json            安装前原始状态（首次安装时写入，之后不覆盖）
├─ docs\baseline.txt            人类可读的安装前状态记录
└─ logs\                        安装、管理员操作、界面错误日志
```

## 日志

- `logs\install.log`：安装过程
- `logs\admin.log`：提权操作明细（每次改了什么）
- `logs\gui.log`：界面异常
- `logs\selftest.txt`：最近一次自检输出

清空日志不影响功能；`config\baseline.json` 请勿删除，回退依赖它。

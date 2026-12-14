# SSH 连接助手

Windows 本机 SSH 状态查看工具：读取局域网地址、sshd 服务、端口监听、防火墙允许来源和 Ed25519 主机公钥指纹，并复制连接信息给另一台电脑。

## 下载安装（推荐）

1. 登录有权限访问此私有仓库的 GitHub 账号，打开 [Releases](https://github.com/liwei333/windows-ssh-helper/releases/latest)。
2. 下载附件 **SSH-Helper-v1.1.0-windows.zip**，在资源管理器中右键选择“全部解压”。不要直接在压缩包里运行。
3. 打开解压后的 `SSH-Helper` 文件夹，双击 **Install.cmd**，批准 Windows 的 UAC 提示。
4. 安装结束后双击桌面的“SSH 连接助手”。

默认安装到当前用户的 `%USERPROFILE%\Tools\SSH-Helper`。请从下载后解压的目录安装，不要将源码直接覆盖进已经安装的目标目录。

`Install.cmd` 使用 `-SkipServiceConfig`：安装助手、生成本机配置、记录本机安装前状态和创建桌面快捷方式，保留现有 sshd 服务设置。服务存在但未启动时，可以在助手中点击“启动 SSH”，确认后设置开机自动启动、失败恢复并启动服务。服务已经运行时，界面的“启动 SSH”不会重新配置服务；需要配置自动启动和恢复时，按下方完整安装命令执行。

需要 Windows PowerShell 5.1、.NET WinForms。安装脚本不会下载安装 OpenSSH Server；如果助手提示“未找到 sshd 服务”，先在 Windows 的“可选功能”中安装 OpenSSH Server，再配置服务。无需安装 Python、Node.js 或其他开发环境。

## 每台电脑独立配置

首次安装自动将实际 Windows 主机名设为设备名称、发起安装的当前用户设为 SSH 登录用户；这些值在 UAC 前获取，随后写入本机配置。IP 每次动态读取。

想将设备显示为“4070电脑”，或 SSH 登录用户与当前用户不同，可以在首次安装时从解压目录的 Windows PowerShell 执行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install-SshHelper.ps1 -DeviceName "4070电脑" -SshUser "实际SSH用户名" -SkipServiceConfig
```

已有安装不会覆盖 `config\settings.json`；需要修改时，编辑已安装目录中的该文件并刷新助手。重新安装时添加参数不会改写已有配置。

新安装包不携带其他电脑的主机指纹、历史 IP、客户端公钥、私钥、日志和回退基线。预期指纹初始为空，因此首次显示“未核实（配置中未记录指纹）”是正常状态。实际指纹仍从本机公钥文件或本机 sshd 实时读取。人工核对后，可将本机实际指纹写入安装目录 `config\settings.json` 的 `expectedEd25519Sha256`，用于后续变化检测。

助手不会自动信任新指纹或生成/替换主机密钥。

## 日常使用

- **刷新状态**：重新读取本机局域网 IPv4、网卡、sshd 服务、实际端口监听、防火墙允许来源和 Ed25519 指纹。
- **复制连接信息**：复制右侧预览的纯文本，可发送给另一台电脑上的 Codex。
- **启动 SSH**：服务未运行时，经确认和 UAC，设置自动启动、失败恢复并启动服务；正在运行时不重启。
- **授权客户端 IP…**：经预览、确认和 UAC，仅为填写的单个 IPv4 地址新增 SSH 入站允许规则。已有规则保留，不自动添加来源。

普通查看与复制不需要管理员权限。部分防火墙信息如果因权限不足无法读取，会明确显示“未核实”。

“授权客户端 IP”只配置防火墙；SSH 登录还需要目标 Windows 用户和客户端 SSH 公钥的既有授权。助手不改写 `authorized_keys`。客户端应使用自己的密钥，不要复制其他电脑的私钥。

“SSH 就绪”只表示本机服务、监听和局域网地址满足检查条件。连接是否可用，仍需从客户端实际登录验证。

## 完整安装与命令行

如果需要在安装时配置 sshd 自动启动和失败恢复，在解压目录执行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Install-SshHelper.ps1
```

该操作需要已安装 OpenSSH Server。服务已运行时不重启；不会修改 `sshd_config`、主机密钥、客户端授权公钥或既有防火墙规则。

完整安装设置：sshd 自动启动；第 1/2/3 次失败分别等待 60/120/300 秒重启，24 小时重置计数。安装会请求 UAC；如果 UAC 要求输入另一个管理员账户的凭据，建议先停止并确认安装账户与桌面位置，当前安装流程针对同一账户的 UAC 提权。

## 回退与卸载

在 Windows PowerShell 执行：

```powershell
# 恢复本机安装前服务设置，并删除本助手添加的防火墙规则
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\Tools\SSH-Helper\Restore-OriginalSettings.ps1"

# 卸载入口：默认先恢复服务设置并撤销助手创建的防火墙规则，再删除桌面快捷方式
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\Tools\SSH-Helper\Uninstall-SshHelper.ps1"
```

卸载脚本保留程序目录、日志和基线供追溯，不删除 sshd 服务、密钥或客户端授权。保留服务设置的卸载参数为 `-KeepServiceSettings`。

`config\baseline.json` 与 `docs\baseline.txt` 在本机首次安装时生成。请保留它们供本机回退使用，不要用另一台电脑的基线替换。

## 文件结构

```text
SSH-Helper/
  Install.cmd                 双击安装入口（保留现有服务配置）
  Install-SshHelper.ps1        安装、生成本机配置、记录基线、创建快捷方式
  SshHelper.ps1                WinForms 主界面
  SshHelper.Elevated.ps1       需要 UAC 的服务/防火墙/回退操作
  Authorize-Client.ps1         可选的命令行防火墙授权入口
  Restore-OriginalSettings.ps1
  Uninstall-SshHelper.ps1
  lib/
    SshHelper.Common.ps1       状态采集与文本输出
    SshHelper.Admin.ps1        服务与防火墙操作
  config/settings.json        通用配置模板（无机器专属身份）
  README.md
```

本机运行后另外生成 `logs/`、`config/baseline.json` 与 `docs/baseline.txt`，这些文件不放入仓库或发行包。

## v1.1.0 验证范围

发布前使用 Windows PowerShell 5.1 解析所有 PowerShell 脚本，检查新配置的机器隔离行为、首次生成配置与已有配置保留，并运行主界面 SelfTest。测试不执行真实安装，不改写测试电脑的 sshd、密钥或防火墙。

4070 上的双击安装、UAC、桌面显示与客户端实际 SSH 登录仍需在目标电脑完成；自动自检通过不代表跨电脑登录已成功。

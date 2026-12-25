# Codex Store Fix

Windows 下 Microsoft Store / UWP 应用无法通过本地代理联网的修复脚本，以及 Codex 桌面应用安装故障的排障记录（2026-11-29）。

## 快速开始

在项目目录中打开 PowerShell，执行：

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\Fix-StoreProxy.ps1
```

脚本会检测系统代理、请求管理员权限并为已安装的目标 UWP 包添加 loopback 豁免。当前版本的 `CheckNetIsolation` 输出解析适用于中文 Windows。可使用 `-Status` 查看状态，或使用 `-SkipVerify` 跳过启动 Store 进行验证的步骤。


本目录内容：

| 文件 | 说明 |
|---|---|
| `README.md` | 本文档：故障根因、修复过程、验证方法 |
| `Fix-StoreProxy.ps1` | 一键修复脚本：让 UWP 应用（Store 等）能用本地代理 |
| `LICENSE` | MIT 开源许可证 |

原始排障报告 `codex-fix-report.txt` 含本机信息，仅本地留档。

## 结论
`codex` CLI 已装好并可直接使用；**Microsoft Store 已修复并验证**（能正常加载首页商品）；
桌面应用已在重启后自动装好（`26.1120.6357.0`，服务 Running）。

## Store 修复（独立问题，10:5x 已解决并验证）
现象：Store 能启动，但首页转圈/报错，日志大量
`0x80072EFD (无法连接)` / `0x80072EE2 (超时)`。

根因：Clash Verge 只开了**系统代理**（`enable_tun_mode: false`，无 TUN 网卡），
UWP 应用运行在 AppContainer 里，**默认禁止访问 127.0.0.1**，
所以 Store 指向 `127.0.0.1:7897` 的 SYN 被静默丢弃（TCP 一直 SynSent）。

修复：给三个包加 loopback 豁免（管理员，cmd 调用方式见下方“坑”）：
```
CheckNetIsolation LoopbackExempt -a -n=Microsoft.WindowsStore_8wekyb3d8bbwe
CheckNetIsolation LoopbackExempt -a -n=Microsoft.StorePurchaseApp_8wekyb3d8bbwe
CheckNetIsolation LoopbackExempt -a -n=Microsoft.DesktopAppInstaller_8wekyb3d8bbwe
```
验证：Store 到 7897 的连接由 `SynSent` 变为 8 条 `Established`，
窗口能渲染首页（Black Friday / 热门游戏 / 新潮应用），错误事件消失。

**坑**：`CheckNetIsolation ... -a -n=xxx` 在 PowerShell 里传参会被破坏，
静默返回 `错误: 参数无效 (87)`，而且屏幕上还会打印帮助文本，极易误判为成功。
必须用 **cmd** 调用，或用 `-p=<SID>`。

> 注：`ProxyOverride` 加微软域名让它走直连**无效**（UWP 仍走系统代理），已还原。
> 若以后想彻底摆脱此问题，可在 Clash Verge 里开启 **TUN 模式**（需服务模式）。

## 真正的故障原因
1. 旧版 Codex 桌面应用（MSIX `OpenAI.Codex_26.1103.4239.0_x64__2p2nqsd0c76g0`）被卸载，
   但留下了一个**残留的打包服务**：
   `CodexSandboxService.OpenAI.Codex`
   其 `ImagePath` 仍指向已被删除的 `...\26.1103.4239.0\app\resources\codex-windows-sandbox-service.exe`。
2. 该服务的 SCM 安全描述符只授权了 `Authenticated Users` + 旧包的服务 SID，
   **Administrators 完全不在 ACL 里**，所以 `sc delete` / `reg delete` 全部“拒绝访问”。
3. 新版应用 `26.1120.6357.0` 的清单里带 `windows.service` 扩展，注册时与这个残留服务
   同名冲突 → 部署失败 `0x80073CF6`。这就是 Store 里“装不上”的真正原因
   （Store 本身没坏，其它包正常）。
4. 另外 `~/.codex/config.toml` 里 `notify` 和 `node_repl` MCP 仍指向 26.1103 的旧路径。

## 已做的修复
- 用管理员权限通过 .NET 删除注册表键
  `HKLM\SYSTEM\CurrentControlSet\Services\CodexSandboxService.OpenAI.Codex`（成功）。
  但 SCM 仍缓存该服务，查询配置返回 `ERROR_FILE_NOT_FOUND(2)` → **需重启清空 SCM 内存记录**。
- 清除了一个 `Status=NotAvailable` 的残留框架包
  `OpenAI.CodexPrimaryRuntime.v26-1112-737-0`。
- 通过 winget 安装 Codex CLI `OpenAI.Codex 0.172.0`（含 ripgrep、VC++ 运行库依赖）。
- winget 未生成 `codex` 命令别名，已手动补：
  `%LOCALAPPDATA%\Programs\OpenAI\Codex\bin\codex.cmd`
  （该目录本来就在用户 PATH 里，且原本是个不存在的空路径）
- 该启动器内设置了 `HTTPS_PROXY/HTTP_PROXY/ALL_PROXY=http://127.0.0.1:7897`。
  原因：Codex 用的是 Rust reqwest，**不读 Windows 系统代理**，因此在 Clash TUN 环境下
  直连 `chatgpt.com` 会超时，每轮对话先卡 5 次 WebSocket 重试（约 75~110 秒）。
  加上代理后单轮从 **119 秒降到 10 秒**。
  仅对 codex 生效，不影响其它程序；若 Clash 关闭，用 `if not defined` 逻辑可自行覆盖。

## 重启后会自动完成（无人值守）
计划任务 `CodexAppInstallAfterReboot`：登录后 90 秒，以当前用户的最高权限运行
`%TEMP%\codex-final\finish.ps1`，它会：

1. 等网络就绪（最多约 2 分钟）；
2. `winget install 9PLM9XGG6VKS`（Store 包，失败重试 3 次，间隔 45 秒）；
3. 安装成功后，把 `~/.codex/config.toml` 里残留的旧包路径
   `OpenAI.Codex_26.1103.4239.0_...` 批量改成实际安装的新包全名
   （改前备份为 `config.toml.bak-before-fix`）；
4. 删除本次排障产生的所有临时脚本/日志；
5. 删除计划任务自身；
6. 删除自己的目录。

结果报告：`.\codex-fix-report.txt`
（含每次尝试的 winget 输出、包全名、服务状态）

## 重启后请确认
```powershell
Get-AppxPackage OpenAI.Codex | Select-Object PackageFullName,Status
codex app                            # 启动桌面应用
codex doctor                         # 不应再有 windows.service 相关错误
```
看报告：`notepad .\codex-fix-report.txt`（`installed=True` 即成功）

## 其它观察
- 存在两个本地账户 `CodexSandboxOffline` / `CodexSandboxOnline`，是 Codex 沙箱服务建的，
  属正常现象，删掉反而可能影响沙箱功能。
- 若报告显示安装失败，直接手动执行：
  `winget install --id 9PLM9XGG6VKS --source msstore`
  （需在管理员终端里运行，因为该包要注册 `windows.service` 扩展）

## 重启后实测结果（2026-11-29 11:02）
- 桌面应用：`OpenAI.Codex` **26.1120.6357.0**，Status = Ok ✓
- 沙箱服务：`CodexSandboxService.OpenAI.Codex` = **Running / Automatic** ✓
  （证明重启清掉 SCM 残留记录后，`windows.service` 扩展能正常注册）
- `config.toml` 旧路径已自动改写为 26.1120.6357.0 ✓
- 计划任务、临时目录、临时文件均已自动删除 ✓
- 注意：报告里 `network-ready=False` 且 winget 首次报 `0x80072efd`，
  说明刚登录时代理/Store 还没就绪；包最终仍装上了（Store 自带的待装队列重试所致）。
  以后若要手动装，登录后等 1~2 分钟再执行更稳。

## 工具脚本：Fix-StoreProxy.ps1
位置：`.\Fix-StoreProxy.ps1`（与本文件同目录）

一键修复 "Store/UWP 应用无法使用本地代理"（就是本次踩到的那个坑），
自动检测系统代理端口、按需添加 loopback 豁免、并实测连通性。

```powershell
# 修复（自动提权，可重复执行，已存在则跳过）
powershell -ExecutionPolicy Bypass -File .\Fix-StoreProxy.ps1

# 只看状态（不需要管理员）
powershell.exe -ExecutionPolicy Bypass -File .\Fix-StoreProxy.ps1 -Status

# 删除目标包的 loopback 豁免（包括此前已有的豁免）
powershell.exe -ExecutionPolicy Bypass -File .\Fix-StoreProxy.ps1 -Remove

# 给别的 UWP 应用也加豁免
powershell.exe -ExecutionPolicy Bypass -File .\Fix-StoreProxy.ps1 -Family Microsoft.YourPhone_8wekyb3d8bbwe
```

设计要点：
- **必须用 cmd.exe 调用 CheckNetIsolation**：`-a -n=xxx` 若由 PowerShell 直接传参，
  会静默返回 87「参数无效」并打印帮助文本，很容易误判成功（本脚本已内置规避）。
- 提权后子窗口会立即关闭，脚本用临时 cmd 包装 + 日志重定向把结果回显到父窗口。
- 验证阶段若发现连接卡在 `SynSent`，会自动重启 Store 复测（豁免只对新连接生效）。

## 许可证

本项目采用 [MIT 许可证](LICENSE)。

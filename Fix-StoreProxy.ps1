<#
.SYNOPSIS
    修复 Microsoft Store / UWP 应用无法通过本地代理(127.0.0.1)上网的问题。

.DESCRIPTION
    现象：
      - 开了代理（如 Clash 的 127.0.0.1:7897）后，Microsoft Store 首页转圈、
        提示"无法加载页面"，日志里是 0x80072EFD / 0x80072EE2。
      - Store 进程到 127.0.0.1:<代理端口> 的 TCP 连接一直停在 SynSent。
      - 浏览器一切正常，只有 Store / UWP 应用上不了网。

    原因：
      UWP 应用运行在 AppContainer 里，出于网络隔离，默认禁止访问 loopback(127.0.0.1)。
      它虽然读到了系统代理设置，但连不上本地代理端口，于是所有请求超时。

    修复：
      为目标包族添加 loopback 豁免（CheckNetIsolation LoopbackExempt -a）。
      豁免是持久化的，重启后依然有效。

.PARAMETER Status
    只显示当前状态，不做任何修改（不需要管理员）。

.PARAMETER Remove
    删除本脚本涉及的豁免，还原到修复前（需要管理员）。

.PARAMETER Family
    额外要处理的包族名，可多次指定，例如
    -Family Microsoft.YourPhone_8wekyb3d8bbwe

.PARAMETER SkipVerify
    跳过最后的连通性验证（验证会启动 Store 窗口）。

.EXAMPLE
    .\Fix-StoreProxy.ps1
    默认：检测代理 -> 添加豁免 -> 验证连通性

.EXAMPLE
    .\Fix-StoreProxy.ps1 -Status
    只看看现在有没有豁免

.EXAMPLE
    .\Fix-StoreProxy.ps1 -Remove
    撤销本脚本添加的豁免

.NOTES
    需要管理员权限（除 -Status 外），脚本会自动请求提权。
    关键坑：CheckNetIsolation 的 "-a -n=xxx" 参数如果直接由 PowerShell 传递，
    会被解析坏并**静默失败**（返回 87 参数无效，还会顺带打印帮助文本，极易误判成功）。
    因此本脚本统一通过 cmd.exe 调用。
#>
[CmdletBinding()]
param(
    [switch]$Status,
    [switch]$Remove,
    [string[]]$Family,
    [switch]$SkipVerify,
    [int]$VerifySeconds = 20
)

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# ---------------------------------------------------------------- 基础工具
function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-CNI {
    # 必须走 cmd.exe：PowerShell 直接传 -a -n=xxx 会参数解析失败(87)且不易察觉
    param([string]$Arguments)
    $out = & "$env:SystemRoot\System32\cmd.exe" /c "CheckNetIsolation LoopbackExempt $Arguments" 2>&1
    [pscustomobject]@{
        Output = ($out | Out-String)
        Code   = $LASTEXITCODE
    }
}

function Get-Exemptions {
    $r = Invoke-CNI '-s'
    $list = @()
    $cur = $null
    foreach ($line in ($r.Output -split "`r?`n")) {
        if ($line -match '名称:\s*(.+?)\s*$') { $cur = $matches[1]; continue }
        if ($line -match 'SID:\s*(S-1-15-2-\S+)') {
            if ($cur) {
                $list += [pscustomobject]@{ Name = $cur.Trim(); Sid = $matches[1].Trim() }
                $cur = $null
            }
        }
    }
    $list
}

function Get-SystemProxy {
    $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    $p = Get-ItemProperty -Path $k -ErrorAction SilentlyContinue
    if (-not $p -or $p.ProxyEnable -ne 1 -or -not $p.ProxyServer) { return $null }
    $raw = $p.ProxyServer
    $hostPort = $raw
    if ($raw -match '=') {
        # 形如 http=127.0.0.1:7897;https=127.0.0.1:7897
        $pair = ($raw -split ';' | Where-Object { $_ -match '^\s*https?=' } | Select-Object -First 1)
        if ($pair) { $hostPort = ($pair -split '=', 2)[1] }
    }
    $h = $hostPort; $port = 0
    if ($hostPort -match '^\[?(.+?)\]?:(\d+)$') { $h = $matches[1]; $port = [int]$matches[2] }
    [pscustomobject]@{ Raw = $raw; Host = $h; Port = $port }
}

# ---------------------------------------------------------------- 目标包族
$defaultFamilies = @(
    'Microsoft.WindowsStore_8wekyb3d8bbwe'
    'Microsoft.StorePurchaseApp_8wekyb3d8bbwe'
    'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe'
)
$targets = @()
foreach ($f in ($defaultFamilies + $Family)) {
    if ($f -and ($targets -notcontains $f)) { $targets += $f }
}
# 只处理本机确实装了的包，避免写入无意义的 SID
$installed = @()
foreach ($f in $targets) {
    $pkgName = ($f -split '_')[0]
    if (Get-AppxPackage -Name $pkgName -ErrorAction SilentlyContinue) { $installed += $f }
    else { Write-Host ("  [跳过] 未安装: " + $f) -ForegroundColor DarkGray }
}
$targets = $installed

# ---------------------------------------------------------------- 头部信息
Write-Host ''
Write-Host '==== 修复 Microsoft Store / UWP 无法使用本地代理 ====' -ForegroundColor Cyan
$proxy = Get-SystemProxy
if ($proxy) {
    Write-Host ("系统代理      : " + $proxy.Raw)
    Write-Host ("代理地址      : " + $proxy.Host + ':' + $proxy.Port)
} else {
    Write-Host '系统代理      : 未启用（ProxyEnable=0 或没有 ProxyServer）' -ForegroundColor Yellow
    Write-Host '                如果代理是 TUN 模式，通常不需要本脚本。' -ForegroundColor DarkGray
}
Write-Host ''

# ---------------------------------------------------------------- -Status
if ($Status) {
    $cur = Get-Exemptions
    Write-Host '--- 当前 loopback 豁免 ---' -ForegroundColor Cyan
    if (-not $cur) { Write-Host '  (无)' -ForegroundColor Yellow }
    foreach ($e in $cur) { Write-Host ("  {0}`n      {1}" -f $e.Name, $e.Sid) }
    Write-Host ''
    Write-Host '--- 目标包族状态 ---' -ForegroundColor Cyan
    foreach ($f in $targets) {
        $hit = $cur | Where-Object { $_.Name -ieq $f }
        if ($hit) { Write-Host ("  [已豁免] " + $f) -ForegroundColor Green }
        else { Write-Host ("  [未豁免] " + $f) -ForegroundColor Yellow }
    }
    return
}

# ---------------------------------------------------------------- 需要管理员
if (-not (Test-Admin)) {
    Write-Host '需要管理员权限，正在提权执行...' -ForegroundColor Yellow

    $tmpCmd = Join-Path $env:TEMP ('Fix-StoreProxy-{0}.cmd' -f $PID)
    $tmpLog = Join-Path $env:TEMP ('Fix-StoreProxy-{0}.log' -f $PID)
    Remove-Item $tmpLog -Force -ErrorAction SilentlyContinue

    $sw = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath))
    if ($Remove) { $sw += '-Remove' }
    if ($SkipVerify) { $sw += '-SkipVerify' }
    foreach ($f in $Family) { $sw += @('-Family', ('"{0}"' -f $f)) }

    $lines = @(
        '@echo off'
        'chcp 65001 >nul'
        ('powershell.exe {0} > "{1}" 2>&1' -f ($sw -join ' '), $tmpLog)
    )
    Set-Content -Path $tmpCmd -Value $lines -Encoding ASCII

    try {
        Start-Process -FilePath "$env:SystemRoot\System32\cmd.exe" -Verb RunAs -Wait `
            -WindowStyle Hidden -ArgumentList '/c', $tmpCmd
    } catch {
        Write-Host ('提权失败: ' + $_.Exception.Message) -ForegroundColor Red
        Remove-Item $tmpCmd -Force -ErrorAction SilentlyContinue
        exit 1
    }

    Write-Host ''
    if (Test-Path $tmpLog) {
        Get-Content $tmpLog -Encoding utf8 | ForEach-Object { Write-Host $_ }
    } else {
        Write-Host '（未取到提权窗口的输出，可运行 -Status 查看结果）' -ForegroundColor DarkGray
    }
    Remove-Item $tmpCmd, $tmpLog -Force -ErrorAction SilentlyContinue
    return
}

# ---------------------------------------------------------------- 撤销
if ($Remove) {
    Write-Host '--- 撤销 loopback 豁免 ---' -ForegroundColor Cyan
    $cur = Get-Exemptions
    foreach ($f in $targets) {
        if ($cur | Where-Object { $_.Name -ieq $f }) {
            $r = Invoke-CNI ('-d -n=' + $f)
            if ($r.Code -eq 0) { Write-Host ("  [已删除] " + $f) -ForegroundColor Green }
            else { Write-Host ("  [失败{0}] {1}" -f $r.Code, $f) -ForegroundColor Red }
        } else {
            Write-Host ("  [无需处理] " + $f) -ForegroundColor DarkGray
        }
    }
    Write-Host ''
    Write-Host '已还原。Store 若仍打不开，重启 Store 再试。' -ForegroundColor Cyan
    return
}

# ---------------------------------------------------------------- 添加豁免
Write-Host '--- 添加 loopback 豁免 ---' -ForegroundColor Cyan
$cur = Get-Exemptions
$added = 0
foreach ($f in $targets) {
    if ($cur | Where-Object { $_.Name -ieq $f }) {
        Write-Host ("  [已存在] " + $f) -ForegroundColor DarkGray
        continue
    }
    $r = Invoke-CNI ('-a -n=' + $f)
    if ($r.Code -eq 0 -and $r.Output -match '完成') {
        Write-Host ("  [已添加] " + $f) -ForegroundColor Green
        $added++
    } else {
        Write-Host ("  [失败{0}] {1}" -f $r.Code, $f) -ForegroundColor Red
        Write-Host ('      ' + ($r.Output.Trim() -replace "`r?`n", ' ')) -ForegroundColor DarkGray
    }
}

Write-Host ''
Write-Host '--- 结果 ---' -ForegroundColor Cyan
$cur = Get-Exemptions
foreach ($f in $targets) {
    $hit = $cur | Where-Object { $_.Name -ieq $f }
    if ($hit) { Write-Host ("  [OK]   {0}  {1}" -f $f, $hit.Sid) -ForegroundColor Green }
    else { Write-Host ("  [MISS] " + $f) -ForegroundColor Red }
}
Write-Host ("本次新增: " + $added) -ForegroundColor Cyan

# ---------------------------------------------------------------- 验证
if ($SkipVerify) { return }
if (-not $proxy -or $proxy.Port -eq 0) {
    Write-Host ''
    Write-Host '没有可用的系统代理端口，跳过连通性验证。' -ForegroundColor Yellow
    return
}
if ($proxy.Host -ne '127.0.0.1' -and $proxy.Host -ne 'localhost') {
    Write-Host ''
    Write-Host '代理不在 loopback 上，理论上无需豁免；仍执行验证。' -ForegroundColor Yellow
}

Write-Host ''
Write-Host '--- 验证 Store 能否连上代理 ---' -ForegroundColor Cyan
$listen = Get-NetTCPConnection -LocalPort $proxy.Port -State Listen -ErrorAction SilentlyContinue
if (-not $listen) {
    Write-Host ('  代理端口 {0} 没有在监听，请先启动代理软件。' -f $proxy.Port) -ForegroundColor Yellow
    return
}

$storeProc = Get-Process WinStore.App -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $storeProc) {
    Write-Host '  Store 未运行，正在启动...' -ForegroundColor DarkGray
    Start-Process 'explorer.exe' -ArgumentList 'shell:AppsFolder\Microsoft.WindowsStore_8wekyb3d8bbwe!App'
    Start-Sleep -Seconds $VerifySeconds
    $storeProc = Get-Process WinStore.App -ErrorAction SilentlyContinue | Select-Object -First 1
}

if (-not $storeProc) {
    Write-Host '  无法确认 Store 进程（可能被策略/精简系统移除）。' -ForegroundColor Yellow
    return
}

$conns = Get-NetTCPConnection -OwningProcess $storeProc.Id -RemotePort $proxy.Port -ErrorAction SilentlyContinue
$est = @($conns | Where-Object { $_.State -eq 'Established' }).Count
$syn = @($conns | Where-Object { $_.State -eq 'SynSent' }).Count

# 已有连接会卡在 SynSent，豁免对新连接才生效 —— 重启 Store 再复测一次
if ($syn -gt 0) {
    Write-Host '  检测到卡住的连接，重启 Store 后复测...' -ForegroundColor DarkGray
    $storeProc | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    Start-Process 'explorer.exe' -ArgumentList 'shell:AppsFolder\Microsoft.WindowsStore_8wekyb3d8bbwe!App'
    Start-Sleep -Seconds $VerifySeconds
    $storeProc = Get-Process WinStore.App -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($storeProc) {
        $conns = Get-NetTCPConnection -OwningProcess $storeProc.Id -RemotePort $proxy.Port -ErrorAction SilentlyContinue
        $est = @($conns | Where-Object { $_.State -eq 'Established' }).Count
        $syn = @($conns | Where-Object { $_.State -eq 'SynSent' }).Count
    }
}

Write-Host ("  Store PID      : " + $storeProc.Id)
Write-Host ("  到代理已建立   : " + $est)
Write-Host ("  卡在 SynSent   : " + $syn)
if ($est -gt 0 -and $syn -eq 0) {
    Write-Host '  结论: 修复成功 ✓ Store 已能通过代理上网。' -ForegroundColor Green
} elseif ($syn -gt 0) {
    Write-Host '  结论: 仍被拦截 ✗ 请确认是在管理员权限下运行，并重启 Store 再试。' -ForegroundColor Red
} else {
    Write-Host '  结论: 暂无到代理的连接（Store 可能没在发请求），可打开 Store 首页复测。' -ForegroundColor Yellow
}

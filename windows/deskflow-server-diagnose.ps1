<#
.SYNOPSIS
    Deskflow Windows 服务端（控制端）诊断与日志加固脚本。

.DESCRIPTION
    Ubuntu 作为 Deskflow client 时 Ctrl 会锁死。根因分析表明：
      - 卡住的按键状态保存在 Ubuntu 的 X server 里（XTest 注入），
        所以现场快照只在 Ubuntu 上，Windows 上不会有 stuck-*.txt。
      - 但"漏发 key-up"发生在 Windows 服务端这一侧，需要在 Windows 上取证。

    本脚本做三件事：
      1. 体检：定位便携版目录与 settings\Deskflow.conf，
         读出版本号、当前日志设置、是否真的处于便携模式。
      2. 加固：开启文件日志并提到 DEBUG 级（可选 VERBOSE）。
         Deskflow 服务端默认不写日志，这是 Windows 上没日志可看的原因。
      3. 取证：导出服务端配置与运行状态，便于和 Ubuntu 侧快照对齐时间线。

.PARAMETER Action
    Check    仅体检并打印报告（默认，不修改任何文件）
    Enable   开启文件日志 + DEBUG 级别（会备份原配置）
    Verbose  同 Enable 但日志级别设为 VERBOSE（量很大，只在短时复现时用）
    Report   导出取证报告到桌面

.PARAMETER DeskflowDir
    Deskflow 便携版所在目录（含 deskflow.exe）。
    省略时依次尝试：运行中的进程路径、脚本目录、当前目录、常见下载路径。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\deskflow-server-diagnose.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\deskflow-server-diagnose.ps1 -Action Enable

.NOTES
    只修改 Deskflow 自己的配置文件，不写注册表、不装服务、不改系统设置。
    修改前自动备份 Deskflow.conf。
#>

[CmdletBinding()]
param(
    [ValidateSet('Check', 'Enable', 'Verbose', 'Report')]
    [string]$Action = 'Check',

    [string]$DeskflowDir = ''
)

$ErrorActionPreference = 'Stop'

function Write-Head($text) {
    Write-Host ''
    Write-Host "== $text ==" -ForegroundColor Cyan
}
function Write-Kv($key, $value) {
    Write-Host ("  {0,-22} {1}" -f $key, $value)
}
function Write-Ok($text)    { Write-Host "  [OK]   $text" -ForegroundColor Green }
function Write-Warn2($text) { Write-Host "  [WARN] $text" -ForegroundColor Yellow }
function Write-Err2($text)  { Write-Host "  [FAIL] $text" -ForegroundColor Red }

function Find-DeskflowDir {
    param([string]$Hint)

    $candidates = New-Object System.Collections.Generic.List[string]
    if ($Hint) { $candidates.Add($Hint) }

    # 运行中的进程路径最可靠
    try {
        $proc = Get-Process -Name 'deskflow', 'deskflow-core' -ErrorAction SilentlyContinue |
                Where-Object { $_.Path } | Select-Object -First 1
        if ($proc -and $proc.Path) { $candidates.Add((Split-Path -Parent $proc.Path)) }
    } catch { }

    $scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
    $candidates.Add($scriptDir)
    $candidates.Add((Get-Location).Path)

    foreach ($base in @("$env:USERPROFILE\Downloads", "$env:USERPROFILE\Desktop", "$env:USERPROFILE\Documents", 'C:\Program Files', 'C:\Program Files (x86)', 'D:\', 'C:\')) {
        if (-not $base -or -not (Test-Path $base)) { continue }
        try {
            Get-ChildItem -Path $base -Directory -Filter 'Deskflow*' -ErrorAction SilentlyContinue |
                Select-Object -First 3 | ForEach-Object { $candidates.Add($_.FullName) }
        } catch { }
    }

    foreach ($dir in $candidates) {
        if (-not $dir -or -not (Test-Path $dir)) { continue }
        if (Test-Path (Join-Path $dir 'deskflow.exe')) { return (Resolve-Path $dir).Path }
        $sub = Get-ChildItem -Path $dir -Recurse -Depth 2 -Filter 'deskflow.exe' -File -ErrorAction SilentlyContinue |
               Select-Object -First 1
        if ($sub) { return $sub.DirectoryName }
    }
    return $null
}

function Read-Ini([string]$Path) {
    $ini = @{}
    if (-not (Test-Path $Path)) { return $ini }
    $section = ''
    foreach ($line in Get-Content -LiteralPath $Path -Encoding UTF8) {
        $t = $line.Trim()
        if ($t -eq '' -or $t.StartsWith(';') -or $t.StartsWith('#')) { continue }
        if ($t -match '^\[(.+)\]$') { $section = $matches[1]; continue }
        $idx = $t.IndexOf('=')
        if ($idx -lt 1) { continue }
        $k = $t.Substring(0, $idx).Trim()
        $v = $t.Substring($idx + 1).Trim()
        $ini["$section/$k"] = $v
    }
    return $ini
}

function Set-IniKey([string]$Path, [string]$Section, [string]$Key, [string]$Value) {
    $lines = Get-Content -LiteralPath $Path -Encoding UTF8
    $out = New-Object System.Collections.Generic.List[string]
    $inSection = $false
    $done = $false
    foreach ($line in $lines) {
        $t = $line.Trim()
        if ($t -match '^\[(.+)\]$') {
            if ($inSection -and -not $done) { $out.Add("$Key=$Value"); $done = $true }
            $inSection = ($matches[1] -eq $Section)
            $out.Add($line)
            continue
        }
        if ($inSection -and $t -match "^$([regex]::Escape($Key))\s*=") {
            $out.Add("$Key=$Value")
            $done = $true
            continue
        }
        $out.Add($line)
    }
    if ($inSection -and -not $done) { $out.Add("$Key=$Value"); $done = $true }
    if (-not $done) {
        $out.Add('')
        $out.Add("[$Section]")
        $out.Add("$Key=$Value")
    }
    Set-Content -LiteralPath $Path -Value $out -Encoding UTF8
}

Write-Head 'Deskflow Windows 服务端诊断'
Write-Host "  时间: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
Write-Host "  主机: $env:COMPUTERNAME"
Write-Host "  动作: $Action"

$dir = Find-DeskflowDir -Hint $DeskflowDir
if (-not $dir) {
    Write-Err2 '找不到 deskflow.exe。请用 -DeskflowDir 指定便携版目录，例如：'
    Write-Host '    -DeskflowDir "D:\Tools\Deskflow"' -ForegroundColor DarkGray
    exit 1
}
Write-Ok "Deskflow 目录: $dir"

$exe  = Join-Path $dir 'deskflow.exe'
$conf = Join-Path $dir 'settings\Deskflow.conf'

Write-Head '版本'
$ver = $null
foreach ($e in @($exe, (Join-Path $dir 'deskflow-core.exe'))) {
    if ($ver) { break }
    if (Test-Path $e) {
        try { $ver = (Get-Item $e).VersionInfo.ProductVersion } catch { }
    }
}
if ($ver) { Write-Kv 'ProductVersion' $ver } else { Write-Warn2 '无法从 exe 读取版本' }

$verOk = $false
if ($ver -and $ver -match '(\d+)\.(\d+)') {
    $maj = [int]$matches[1]; $min = [int]$matches[2]
    if ($maj -gt 1 -or ($maj -eq 1 -and $min -ge 27)) { $verOk = $true }
}
if ($verOk) {
    Write-Ok '版本 >= 1.27.0，已包含 Windows 侧 modifier key-up 修复'
} else {
    Write-Warn2 '版本低于 1.27.0 或无法判定！该版本存在已修复的 modifier 漏发 bug，建议升级'
}

Write-Head '便携模式与配置文件'
$portableIsReal = Test-Path $conf
if ($portableIsReal) {
    Write-Ok "便携配置: $conf"
} else {
    $sysConf = Join-Path $env:ProgramData 'Deskflow\Deskflow.conf'
    if (Test-Path $sysConf) {
        Write-Warn2 "settings\Deskflow.conf 不存在，程序实际使用: $sysConf"
        Write-Host '        （便携模式要求有 settings\Deskflow.conf，缺失时回落到 ProgramData）' -ForegroundColor DarkGray
        $conf = $sysConf
    } else {
        Write-Warn2 "配置文件尚未生成: $conf （首次保存设置后出现）"
    }
}

$ini = Read-Ini $conf
if ($ini.Count -gt 0) {
    Write-Head '当前关键设置'
    Write-Kv 'coreMode'     $(if ($ini['core/coreMode'])     { $ini['core/coreMode'] }     else { '(未设置)' })
    Write-Kv 'computerName' $(if ($ini['core/computerName']) { $ini['core/computerName'] } else { '(未设置)' })
    Write-Kv 'port'         $(if ($ini['core/port'])         { $ini['core/port'] }         else { '(未设置)' })
    Write-Kv 'languageSync' $(if ($ini['client/languageSync']) { $ini['client/languageSync'] } else { '(未设置)' })
    Write-Kv 'log/toFile'   $(if ($ini['log/toFile'])        { $ini['log/toFile'] }        else { '(未设置=false)' })
    Write-Kv 'log/level'    $(if ($ini['log/level'])         { $ini['log/level'] }         else { '(未设置=INFO)' })
    Write-Kv 'log/file'     $(if ($ini['log/file'])          { $ini['log/file'] }          else { '(未设置)' })

    if ($ini['core/coreMode'] -and $ini['core/coreMode'] -ne '0') {
        Write-Warn2 "coreMode=$($ini['core/coreMode'])，可能不是服务端模式（server 通常为 0）"
    }
    if ($ini['log/toFile'] -ne 'true') {
        Write-Warn2 '未开启文件日志 —— 这是 Windows 上找不到 log 的原因'
    }
}

Write-Head '运行状态'
$procs = Get-Process -Name 'deskflow', 'deskflow-core' -ErrorAction SilentlyContinue
if ($procs) {
    foreach ($p in $procs) {
        $st = try { $p.StartTime.ToString('yyyy-MM-dd HH:mm:ss') } catch { '?' }
        Write-Kv $p.ProcessName ("PID={0}  启动于 {1}" -f $p.Id, $st)
    }
} else {
    Write-Warn2 'Deskflow 进程未运行'
}

try {
    $conn = Get-NetTCPConnection -LocalPort 24800 -ErrorAction SilentlyContinue
    if ($conn) {
        foreach ($c in $conn) {
            Write-Kv 'TCP 24800' ("{0}:{1} -> {2}:{3} [{4}]" -f $c.LocalAddress, $c.LocalPort, $c.RemoteAddress, $c.RemotePort, $c.State)
        }
    } else {
        Write-Warn2 '没有 24800 端口连接（客户端可能未连上）'
    }
} catch { }

switch ($Action) {

    'Enable' {
        Write-Head '开启文件日志（DEBUG）'
        if (-not (Test-Path $conf)) {
            Write-Err2 "配置文件不存在，无法修改: $conf"
            Write-Host '        请先启动 Deskflow 并保存一次设置。' -ForegroundColor DarkGray
            break
        }
        $bak = "$conf.bak-" + (Get-Date -Format 'yyyyMMdd-HHmmss')
        Copy-Item -LiteralPath $conf -Destination $bak -Force
        Write-Ok "已备份: $bak"

        $logPath = (Join-Path $dir 'deskflow.log').Replace('\', '/')
        Set-IniKey -Path $conf -Section 'log' -Key 'toFile' -Value 'true'
        Set-IniKey -Path $conf -Section 'log' -Key 'level'  -Value 'DEBUG'
        Set-IniKey -Path $conf -Section 'log' -Key 'file'   -Value $logPath
        Write-Ok 'log/toFile = true'
        Write-Ok 'log/level  = DEBUG'
        Write-Ok "log/file   = $logPath"

        Write-Host ''
        Write-Warn2 '需重启 Deskflow 生效（重启服务端也会顺带清掉客户端残留的 Ctrl）'
        Write-Host '        复现一次卡键后，把下面这个文件发出来：' -ForegroundColor DarkGray
        Write-Host "        $logPath" -ForegroundColor DarkGray
    }

    'Verbose' {
        Write-Head '开启文件日志（VERBOSE）'
        if (-not (Test-Path $conf)) {
            Write-Err2 "配置文件不存在，无法修改: $conf"
            break
        }
        $bak = "$conf.bak-" + (Get-Date -Format 'yyyyMMdd-HHmmss')
        Copy-Item -LiteralPath $conf -Destination $bak -Force
        Write-Ok "已备份: $bak"

        $logPath = (Join-Path $dir 'deskflow.log').Replace('\', '/')
        Set-IniKey -Path $conf -Section 'log' -Key 'toFile' -Value 'true'
        Set-IniKey -Path $conf -Section 'log' -Key 'level'  -Value 'VERBOSE'
        Set-IniKey -Path $conf -Section 'log' -Key 'file'   -Value $logPath
        Write-Ok 'log/level = VERBOSE'
        Write-Warn2 'VERBOSE 记录每个按键，文件增长很快；复现一次后请改回 DEBUG'
        Write-Host "        日志: $logPath" -ForegroundColor DarkGray
    }

    'Report' {
        Write-Head '导出取证报告'
        $stamp  = Get-Date -Format 'yyyyMMdd-HHmmss'
        $report = Join-Path ([Environment]::GetFolderPath('Desktop')) "deskflow-server-report-$stamp.txt"

        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine('Deskflow Windows server report')
        [void]$sb.AppendLine("time:       $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
        [void]$sb.AppendLine("host:       $env:COMPUTERNAME")
        [void]$sb.AppendLine("os:         $([Environment]::OSVersion.VersionString)")
        [void]$sb.AppendLine("dir:        $dir")
        [void]$sb.AppendLine("version:    $ver")
        [void]$sb.AppendLine("conf:       $conf")
        [void]$sb.AppendLine('')

        [void]$sb.AppendLine('== processes ==')
        if ($procs) { foreach ($p in $procs) { [void]$sb.AppendLine(("{0} pid={1}" -f $p.ProcessName, $p.Id)) } }
        else { [void]$sb.AppendLine('(none)') }
        [void]$sb.AppendLine('')

        [void]$sb.AppendLine('== tcp 24800 ==')
        try {
            Get-NetTCPConnection -LocalPort 24800 -ErrorAction SilentlyContinue |
                ForEach-Object { [void]$sb.AppendLine(("{0}:{1} -> {2}:{3} [{4}]" -f $_.LocalAddress, $_.LocalPort, $_.RemoteAddress, $_.RemotePort, $_.State)) }
        } catch { [void]$sb.AppendLine('(unavailable)') }
        [void]$sb.AppendLine('')

        [void]$sb.AppendLine('== ipv4 ==')
        Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            ForEach-Object { [void]$sb.AppendLine(("{0}  {1}" -f $_.IPAddress, $_.InterfaceAlias)) }
        [void]$sb.AppendLine('')

        [void]$sb.AppendLine('== settings/Deskflow.conf ==')
        if (Test-Path $conf) { [void]$sb.AppendLine((Get-Content -LiteralPath $conf -Raw)) } else { [void]$sb.AppendLine('(missing)') }
        [void]$sb.AppendLine('')

        $serverConf = Join-Path (Split-Path -Parent $conf) 'Deskflow-server.conf'
        [void]$sb.AppendLine("== server screens config ($serverConf) ==")
        if (Test-Path $serverConf) { [void]$sb.AppendLine((Get-Content -LiteralPath $serverConf -Raw)) } else { [void]$sb.AppendLine('(missing)') }

        Set-Content -LiteralPath $report -Value $sb.ToString() -Encoding UTF8
        Write-Ok "报告已生成: $report"
        Write-Host ''
        Write-Host '  请把这个文件的完整内容发回来。' -ForegroundColor DarkGray
    }

    default {
        Write-Head '建议'
        if (-not $verOk) {
            Write-Host '  1) 升级到 Deskflow >= 1.27.0（Windows 侧漏发 key-up 的 bug 已在该版本修复）'
        }
        if ($ini['log/toFile'] -ne 'true') {
            Write-Host '  2) 运行 -Action Enable 开启 DEBUG 文件日志，否则复现时无据可查'
        }
        Write-Host '  3) 复现卡键后运行 -Action Report 导出配置与状态'
        Write-Host ''
        Write-Host '  提示：卡键现场快照只存在于 Ubuntu 客户端（在 X server 里），' -ForegroundColor DarkGray
        Write-Host '        Windows 上不会有 stuck-*.txt；这里的日志查的是"为什么漏发 key-up"。' -ForegroundColor DarkGray
    }
}

Write-Host ''

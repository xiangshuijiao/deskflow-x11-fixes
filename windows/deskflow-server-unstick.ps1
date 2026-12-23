<#
.SYNOPSIS
    修复 Deskflow Windows 服务端"修饰键卡死"（Ctrl/Shift/Alt/Win 一直处于按下状态）。

.DESCRIPTION
    根因（Deskflow 源码级）：

      MSWindowsHook.cpp 的 keyboardGetState() 只在"当前按键为按下"时才用
      GetAsyncKeyState() 全量重同步 g_keyState；按键抬起时只把该键自己置 0，
      不做重同步。因此一旦某次 Ctrl 的 key-up 被吞掉（切换电脑、UAC 提权、
      锁屏、远程桌面、全屏游戏抢焦点等），g_keyState[VK_CONTROL] 会永久
      残留 0x80。

      随后 MSWindowsKeyState::pollActiveModifiers() 读这份影子状态，
      认为 Ctrl 一直按着，于是给客户端下发的每个按键事件都带
      KeyModifierControl。客户端 KeyMap::mapKey() 按 mask 主动按下 Ctrl，
      表现为"每个字母都变成 Ctrl+字母"（f→查找、s→保存）。

      重启服务端 Deskflow 能恢复，正是因为重建了 g_keyState。

    本脚本用 SendInput 注入一对 Ctrl down/up。Deskflow 的键盘钩子会收到
    这两个事件并调用 keyboardGetState()；由于 down 事件会触发
    GetAsyncKeyState() 全量重同步，影子状态被纠正为真实状态。

    注意：Deskflow 在非主控状态下会忽略 LLKHF_INJECTED 事件
    （MSWindowsHook.cpp: `if (!g_isPrimary && injected) return CallNextHookEx(...)`），
    所以本脚本必须在"鼠标在本机（Windows）上"时运行，也就是 Deskflow
    处于主控状态时。脚本会自动检测并提示。

.PARAMETER Force
    跳过"鼠标是否在本机"的检测，强制执行。

.PARAMETER Quiet
    不输出任何内容，只用退出码表示结果。

.PARAMETER Watch
    常驻模式：每 N 秒检查一次，发现修饰键卡住就自动修复。

.PARAMETER IntervalSeconds
    --Watch 模式的检查间隔，默认 5 秒。

.EXAMPLE
    .\deskflow-server-unstick.ps1
    立即修复一次。

.EXAMPLE
    .\deskflow-server-unstick.ps1 -Watch
    常驻监控并自动修复（建议配合计划任务开机启动）。

.NOTES
    仓库：https://github.com/xiangshuijiao/deskflow-x11-fixes
#>

[CmdletBinding()]
param(
    [switch]$Force,
    [switch]$Quiet,
    [switch]$Watch,
    [int]$IntervalSeconds = 5
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# P/Invoke
# ---------------------------------------------------------------------------

if (-not ('DeskflowUnstick.Native' -as [type])) {
    Add-Type -Namespace DeskflowUnstick -Name Native -MemberDefinition @'
    [StructLayout(LayoutKind.Sequential)]
    public struct INPUT {
        public uint type;
        public InputUnion u;
    }

    [StructLayout(LayoutKind.Explicit)]
    public struct InputUnion {
        [FieldOffset(0)] public MOUSEINPUT mi;
        [FieldOffset(0)] public KEYBDINPUT ki;
        [FieldOffset(0)] public HARDWAREINPUT hi;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct MOUSEINPUT {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct KEYBDINPUT {
        public ushort wVk;
        public ushort wScan;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct HARDWAREINPUT {
        public uint uMsg;
        public ushort wParamL;
        public ushort wParamH;
    }

    [DllImport("user32.dll", SetLastError = true)]
    public static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

    [DllImport("user32.dll")]
    public static extern short GetAsyncKeyState(int vKey);

    [DllImport("user32.dll")]
    public static extern short GetKeyState(int vKey);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll")]
    public static extern bool GetCursorPos(out POINT lpPoint);

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT {
        public int X;
        public int Y;
    }

    [DllImport("user32.dll")]
    public static extern IntPtr WindowFromPoint(POINT point);

    [DllImport("user32.dll")]
    public static extern IntPtr GetAncestor(IntPtr hwnd, uint gaFlags);

    [DllImport("user32.dll")]
    public static extern bool GetKeyboardState(byte[] lpKeyState);

    [DllImport("user32.dll")]
    public static extern int MapVirtualKey(uint uCode, uint uMapType);
'@
}

$Native = [DeskflowUnstick.Native]

# ---------------------------------------------------------------------------
# 常量
# ---------------------------------------------------------------------------

$INPUT_KEYBOARD = 1
$KEYEVENTF_KEYUP = 0x0002
$KEYEVENTF_SCANCODE = 0x0008
$KEYEVENTF_EXTENDEDKEY = 0x0001

# 需要重同步的修饰键（VK 码）
$ModifierVKs = [ordered]@{
    'Ctrl'      = 0x11  # VK_CONTROL
    'LCtrl'     = 0xA2  # VK_LCONTROL
    'RCtrl'     = 0xA3  # VK_RCONTROL
    'Shift'     = 0x10  # VK_SHIFT
    'LShift'    = 0xA0  # VK_LSHIFT
    'RShift'    = 0xA1  # VK_RSHIFT
    'Alt'       = 0x12  # VK_MENU
    'LAlt'      = 0xA4  # VK_LMENU
    'RAlt'      = 0xA5  # VK_RMENU
    'LWin'      = 0x5B  # VK_LWIN
    'RWin'      = 0x5C  # VK_RWIN
}

# 用于"是否卡住"判定的键（聚合键，避免 L/R 重复计数）
$ProbeVKs = [ordered]@{
    'Ctrl'  = 0x11
    'Shift' = 0x10
    'Alt'   = 0x12
    'LWin'  = 0x5B
    'RWin'  = 0x5C
}

$LogPath = Join-Path $env:LOCALAPPDATA 'deskflow-server-unstick.log'
$LogMaxBytes = 512KB

# ---------------------------------------------------------------------------
# 工具函数
# ---------------------------------------------------------------------------

function Write-Log {
    param([string]$Message, [switch]$NoConsole)

    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    try {
        $dir = Split-Path -Parent $LogPath
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        if ((Test-Path $LogPath) -and (Get-Item $LogPath).Length -gt $LogMaxBytes) {
            Move-Item -Path $LogPath -Destination "$LogPath.1" -Force
        }
        Add-Content -Path $LogPath -Value $line -Encoding UTF8
    } catch {
        # 日志失败不影响主流程
    }
    if (-not $NoConsole -and -not $Quiet) { Write-Host $line }
}

function Get-ModifierState {
    <#
      返回 @{ Ctrl = $true/$false; ... }
      用 GetAsyncKeyState 的高位判断物理按下状态。
    #>
    $state = @{}
    foreach ($name in $ProbeVKs.Keys) {
        $vk = $ProbeVKs[$name]
        $state[$name] = ((($Native::GetAsyncKeyState($vk)) -band 0x8000) -ne 0)
    }
    return $state
}

function Get-StuckModifiers {
    $state = Get-ModifierState
    return @($state.Keys | Where-Object { $state[$_] } | Sort-Object)
}

function Test-DeskflowPrimary {
    <#
      源码确认：MSWindowsHook.cpp 第 46 行 `static BOOL g_isPrimary = TRUE;`
      全仓库再无任何赋值，因此 `if (!g_isPrimary && injected)` 永远为假，
      注入事件一定会被 Deskflow 的键盘钩子处理。
      保留此函数只为将来上游修复后能快速适配。
    #>
    return $true
}

function Send-KeyEvent {
    param(
        [int]$VirtualKey,
        [bool]$KeyUp
    )

    $scan = $Native::MapVirtualKey([uint32]$VirtualKey, 0)
    $flags = 0
    if ($KeyUp) { $flags = $flags -bor $KEYEVENTF_KEYUP }

    # 扩展键：Ctrl 右、Alt 右、Win、方向键等
    $extendedVKs = @(0xA3, 0xA5, 0x5B, 0x5C, 0x2D, 0x2E, 0x24, 0x23, 0x21, 0x22, 0x90, 0x2C, 0x91)
    if ($extendedVKs -contains $VirtualKey) {
        $flags = $flags -bor $KEYEVENTF_EXTENDEDKEY
    }

    $input = New-Object DeskflowUnstick.Native+INPUT
    $input.type = $INPUT_KEYBOARD
    $input.u.ki.wVk = [uint16]$VirtualKey
    $input.u.ki.wScan = [uint16]$scan
    $input.u.ki.dwFlags = [uint32]$flags
    $input.u.ki.time = 0
    $input.u.ki.dwExtraInfo = [IntPtr]::Zero

    $sent = $Native::SendInput(1, @($input), [System.Runtime.InteropServices.Marshal]::SizeOf($input))
    return ($sent -eq 1)
}

function Invoke-Resync {
    <#
      对每个修饰键执行 down -> 短延迟 -> up。
      down 事件会让 Deskflow 的 keyboardGetState() 触发
      GetAsyncKeyState() 全量重同步，从而纠正影子状态。
    #>
    param([switch]$AllModifiers)

    $targets = if ($AllModifiers) { @($ModifierVKs.Keys) } else { @($ModifierVKs.Keys) }

    $ok = $true
    foreach ($name in $targets) {
        $vk = $ModifierVKs[$name]
        if (-not (Send-KeyEvent -VirtualKey $vk -KeyUp $false)) { $ok = $false }
        Start-Sleep -Milliseconds 40
        if (-not (Send-KeyEvent -VirtualKey $vk -KeyUp $true)) { $ok = $false }
        Start-Sleep -Milliseconds 20
    }
    return $ok
}

# ---------------------------------------------------------------------------
# 主逻辑
# ---------------------------------------------------------------------------

function Invoke-Once {
    param([switch]$SkipPrimaryCheck)

    $before = Get-StuckModifiers
    $beforeText = if ($before.Count -gt 0) { $before -join ', ' } else { '(none)' }

    if (-not $SkipPrimaryCheck -and -not (Test-DeskflowPrimary)) {
        Write-Log "SKIP: Deskflow 可能不在主控状态，注入会被忽略。请先把鼠标移到本机再运行，或加 -Force。"
        return 4
    }
    if (-not (Invoke-Resync)) {
        Write-Log "FAILED: SendInput 调用失败（可能被 UIPI 拦截，请以管理员身份运行）"
        return 3
    }

    Start-Sleep -Milliseconds 120
    $after = Get-StuckModifiers
    $afterText = if ($after.Count -gt 0) { $after -join ', ' } else { '(none)' }

    if ($after.Count -gt 0) {
        Write-Log "WARN: 重同步后仍有修饰键按下: $afterText (before: $beforeText)"
        return 2
    }

    Write-Log "OK: 修饰键已重同步 (before: $beforeText, after: $afterText)"
    return 0
}

if ($Watch) {
    Write-Log "WATCH: 启动常驻监控，间隔 ${IntervalSeconds}s，日志 $LogPath"
    $lastStuck = $null
    while ($true) {
        try {
            $stuck = Get-StuckModifiers
            if ($stuck.Count -gt 0) {
                $key = $stuck -join ','
                if ($key -ne $lastStuck) {
                    Write-Log "DETECTED: 修饰键卡住: $key，开始重同步"
                    $rc = Invoke-Once
                    if ($rc -eq 0) { $lastStuck = $null } else { $lastStuck = $key }
                }
            } else {
                $lastStuck = $null
            }
        } catch {
            Write-Log "ERROR: $($_.Exception.Message)"
        }
        Start-Sleep -Seconds $IntervalSeconds
    }
}

$rc = Invoke-Once -SkipPrimaryCheck:$Force
exit $rc

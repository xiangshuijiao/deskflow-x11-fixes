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
      表现为"每个字母都变成 Ctrl+字母"（f 变查找、s 变保存）。

      重启服务端 Deskflow 能恢复，正是因为重建了 g_keyState。

    本脚本用 SendInput 注入一对 Ctrl down/up。Deskflow 的键盘钩子会收到
    这两个事件并调用 keyboardGetState()；由于 down 事件会触发
    GetAsyncKeyState() 全量重同步，影子状态被纠正为真实状态。

    注入一定被处理：MSWindowsHook.cpp 第 46 行声明
    'static BOOL g_isPrimary = TRUE'，全仓库再无任何赋值，所以
    'if (!g_isPrimary && injected)' 是死代码。

.PARAMETER Force
    保留参数，当前无额外作用（注入总是被处理）。

.PARAMETER Quiet
    不输出任何内容，只用退出码表示结果。

.PARAMETER Watch
    常驻模式：每 N 秒检查一次，发现修饰键卡住就自动修复。

.PARAMETER IntervalSeconds
    -Watch 模式的检查间隔，默认 5 秒。

.PARAMETER IdleSeconds
    -Watch 模式下，用户空闲多少秒才执行重同步，默认 3 秒。
    避免在打字过程中打断输入。

.EXAMPLE
    .\deskflow-server-unstick.ps1
    立即修复一次。

.EXAMPLE
    .\deskflow-server-unstick.ps1 -Watch
    常驻监控并自动修复（建议配合计划任务开机启动）。

.NOTES
    仓库：https://github.com/xiangshuijiao/deskflow-x11-fixes
    需要 PowerShell 5.1 或更高版本。
#>

[CmdletBinding()]
param(
    [switch]$Force,
    [switch]$Quiet,
    [switch]$Watch,
    [int]$IntervalSeconds = 5,
    [int]$IdleSeconds = 3
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# P/Invoke + 注入逻辑（全部放在 C# 里，避免 PowerShell 值类型赋值陷阱）
# ---------------------------------------------------------------------------

if (-not ('DeskflowUnstick.Native' -as [type])) {
    Add-Type -Namespace DeskflowUnstick -Name Native -MemberDefinition @'
    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
    public struct INPUT {
        public uint type;
        public InputUnion u;
    }

    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Explicit)]
    public struct InputUnion {
        [System.Runtime.InteropServices.FieldOffset(0)] public MOUSEINPUT mi;
        [System.Runtime.InteropServices.FieldOffset(0)] public KEYBDINPUT ki;
        [System.Runtime.InteropServices.FieldOffset(0)] public HARDWAREINPUT hi;
    }

    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
    public struct MOUSEINPUT {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public System.IntPtr dwExtraInfo;
    }

    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
    public struct KEYBDINPUT {
        public ushort wVk;
        public ushort wScan;
        public uint dwFlags;
        public uint time;
        public System.IntPtr dwExtraInfo;
    }

    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
    public struct HARDWAREINPUT {
        public uint uMsg;
        public ushort wParamL;
        public ushort wParamH;
    }

    [System.Runtime.InteropServices.DllImport("user32.dll", SetLastError = true)]
    public static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    public static extern short GetAsyncKeyState(int vKey);

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    public static extern int MapVirtualKey(uint uCode, uint uMapType);

    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
    public struct LASTINPUTINFO {
        public uint cbSize;
        public uint dwTime;
    }

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    public static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);

    private const uint INPUT_KEYBOARD = 1;
    private const uint KEYEVENTF_KEYUP = 0x0002;
    private const uint KEYEVENTF_EXTENDEDKEY = 0x0001;

    private static bool IsExtendedKey(int vk) {
        switch (vk) {
            case 0xA3:  // VK_RCONTROL
            case 0xA5:  // VK_RMENU
            case 0x5B:  // VK_LWIN
            case 0x5C:  // VK_RWIN
            case 0x2D:  // VK_INSERT
            case 0x2E:  // VK_DELETE
            case 0x24:  // VK_HOME
            case 0x23:  // VK_END
            case 0x21:  // VK_PRIOR
            case 0x22:  // VK_NEXT
            case 0x90:  // VK_NUMLOCK
            case 0x2C:  // VK_SNAPSHOT
            case 0x91:  // VK_SCROLL
                return true;
            default:
                return false;
        }
    }

    // 注入一次按键事件。返回 true 表示 SendInput 成功。
    public static bool SendKey(int vk, bool keyUp) {
        uint flags = 0;
        if (keyUp) flags |= KEYEVENTF_KEYUP;
        if (IsExtendedKey(vk)) flags |= KEYEVENTF_EXTENDEDKEY;

        INPUT item = new INPUT();
        item.type = INPUT_KEYBOARD;
        item.u.ki.wVk = (ushort)vk;
        item.u.ki.wScan = (ushort)MapVirtualKey((uint)vk, 0);
        item.u.ki.dwFlags = flags;
        item.u.ki.time = 0;
        item.u.ki.dwExtraInfo = System.IntPtr.Zero;

        INPUT[] arr = new INPUT[] { item };
        uint sent = SendInput(1, arr, System.Runtime.InteropServices.Marshal.SizeOf(typeof(INPUT)));
        return sent == 1;
    }

    // 该虚拟键当前是否物理按下。
    public static bool IsDown(int vk) {
        return (GetAsyncKeyState(vk) & 0x8000) != 0;
    }

    // 距离最后一次键盘/鼠标输入过去了多少毫秒。
    public static uint GetIdleMilliseconds() {
        LASTINPUTINFO lii = new LASTINPUTINFO();
        lii.cbSize = (uint)System.Runtime.InteropServices.Marshal.SizeOf(typeof(LASTINPUTINFO));
        if (!GetLastInputInfo(ref lii)) return 0;
        return (uint)System.Environment.TickCount - lii.dwTime;
    }
'@
}

# ---------------------------------------------------------------------------
# 常量
# ---------------------------------------------------------------------------

# 需要重同步的修饰键（VK 码）
$ModifierVKs = [ordered]@{
    'Ctrl'   = 0x11  # VK_CONTROL
    'LCtrl'  = 0xA2  # VK_LCONTROL
    'RCtrl'  = 0xA3  # VK_RCONTROL
    'Shift'  = 0x10  # VK_SHIFT
    'LShift' = 0xA0  # VK_LSHIFT
    'RShift' = 0xA1  # VK_RSHIFT
    'Alt'    = 0x12  # VK_MENU
    'LAlt'   = 0xA4  # VK_LMENU
    'RAlt'   = 0xA5  # VK_RMENU
    'LWin'   = 0x5B  # VK_LWIN
    'RWin'   = 0x5C  # VK_RWIN
}

# 用于"是否卡住"判定的聚合键（避免 L/R 重复计数）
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

function Get-StuckModifiers {
    $stuck = @()
    foreach ($name in $ProbeVKs.Keys) {
        if ([DeskflowUnstick.Native]::IsDown($ProbeVKs[$name])) {
            $stuck += $name
        }
    }
    return @($stuck)
}

function Invoke-Resync {
    # 对每个修饰键执行 down -> 短延迟 -> up。
    # down 事件会让 Deskflow 的 keyboardGetState() 触发
    # GetAsyncKeyState() 全量重同步，从而纠正影子状态。
    $ok = $true
    foreach ($name in $ModifierVKs.Keys) {
        $vk = $ModifierVKs[$name]
        if (-not [DeskflowUnstick.Native]::SendKey($vk, $false)) { $ok = $false }
        Start-Sleep -Milliseconds 40
        if (-not [DeskflowUnstick.Native]::SendKey($vk, $true)) { $ok = $false }
        Start-Sleep -Milliseconds 20
    }
    return $ok
}

# ---------------------------------------------------------------------------
# 主逻辑
# ---------------------------------------------------------------------------

function Invoke-Once {
    # 注意：不能用 GetAsyncKeyState 判断"是否卡住"。
    # 这个故障的根因是 Deskflow 自己的影子状态（g_keyState / m_keys），
    # 而 GetAsyncKeyState 读的是 Windows 内核的真实键盘状态。
    # Ctrl 物理上早就松开了，所以 GetAsyncKeyState 永远返回 up，
    # 即使故障正在发生也检测不到。
    #
    # 因此这里只做"无条件重同步"，把 before/after 作为参考信息记录。
    $before = Get-StuckModifiers
    $beforeText = if ($before.Count -gt 0) { $before -join ', ' } else { '(none)' }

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
    # 常驻模式：空闲时无条件重同步。
    #
    # 为什么不用"检测到卡住才修"：如上所述，GetAsyncKeyState 看不到
    # Deskflow 的影子状态，无法可靠检测。而重同步本身是幂等的、
    # 无副作用的（注入一对 down/up，Deskflow 会立刻全量重同步），
    # 所以改成"空闲就修"更可靠。
    #
    # 用 GetLastInputInfo 保证只在用户没有输入时动手，避免打断打字。
    $idleMs = [int]($IdleSeconds * 1000)
    Write-Log "WATCH: 启动常驻监控，间隔 ${IntervalSeconds}s，空闲阈值 ${IdleSeconds}s，日志 $LogPath"
    while ($true) {
        try {
            $idle = [DeskflowUnstick.Native]::GetIdleMilliseconds()
            if ($idle -ge $idleMs) {
                $rc = Invoke-Once
                if ($rc -ne 0) {
                    Write-Log "WATCH: 重同步返回 $rc"
                }
                # 修完再等一个完整间隔，避免连续触发
                Start-Sleep -Seconds $IntervalSeconds
                continue
            }
        } catch {
            Write-Log "ERROR: $($_.Exception.Message)"
        }
        Start-Sleep -Seconds $IntervalSeconds
    }
}

$exitCode = Invoke-Once

# 交互式运行时不要 exit，否则会直接关掉用户的终端窗口。
# 计划任务 / 管道调用时 stdin 被重定向，此时才设置退出码。
$interactive = $false
try {
    $interactive = -not [Console]::IsInputRedirected
} catch {
    $interactive = $false
}

if ($interactive) {
    if (-not $Quiet) {
        Write-Host ""
        Write-Host ("退出码: {0}" -f $exitCode) -ForegroundColor DarkGray
    }
} else {
    exit $exitCode
}

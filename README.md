# Deskflow X11 修复方案

> Ubuntu / X11 作为 Deskflow **客户端**时的五个顽固故障的完整修复：
> ① Ctrl 等修饰键随机"锁死" ② 切回本机后完全无法打字 ③ Windows 复制的图片在本机粘不出来。
>
> 全部为**外部补丁**，不修改 Deskflow 源码、不重新编译、不替换 Flatpak 包。
> 升级 Deskflow 后依然有效。
>
> **核心修复 `dfguard` 是纯客户端方案**：通过 `LD_PRELOAD` 拦截
> `XTestFakeKeyEvent`，在客户端就地识别并丢弃服务端下发的合成修饰键，
> **不需要改动 Windows 服务端**。

---

## 快速开始

```bash
git clone https://github.com/xiangshuijiao/deskflow-x11-fixes.git
cd deskflow-x11-fixes
./install.sh --dry-run     # 先看看会做什么
./install.sh               # 安装
```

安装后按提示完成两步手动配置（Deskflow 退出钩子 + Windows 剪贴板上限），见 [安装后配置](#安装后配置)。

验证：

```bash
~/.local/bin/deskflow-input-doctor --check ; echo "rc=$?"   # 期望 rc=0
~/.local/bin/deskflow-unstick --check      ; echo "rc=$?"   # 期望 rc=0
tail -f ~/.local/share/dfguard.log                          # dfguard 决策日志
```

---

## 五个故障的根因

### 故障 1：Ctrl / Shift / Super 随机锁死

**现象**：按住 Ctrl 跨屏切换后，Ctrl 一直处于按下状态，所有按键都变成快捷键；重启 Deskflow 客户端**无效**，重启服务端才恢复。

**根因**（`src/lib/deskflow/KeyState.cpp`）：

| 位置 | 问题 |
|---|---|
| `KeyState::updateKeyState()` | 把 X server 里残留的按键写入 `m_keys[key] = 1`，但 `m_syntheticKeys` 保持 0 |
| `KeyState::fakeAllKeysUp()` | 只释放 `m_syntheticKeys > 0` 的键 → **残留键永远释放不掉** |
| `KeyState::fakeKeyUp()` | `m_serverKeys[serverID] == 0` 时静默 `return false`，key-up 被丢弃 |
| `XWindowsKeyState::clearStaleModifiers()` | X11 下是**空实现** |

**为什么重启客户端无效**：XTest 注入的按键状态保存在 **X server** 里，与 Deskflow 进程生命周期无关。重启客户端不会清除它；重启服务端会触发 `leaveSecondary() → fakeAllKeysUp()`，所以能恢复。

**修复**：`deskflow-unstick` 直接向 X server 发 key-release，绕过 Deskflow 的状态机。

### 故障 2：切回本机后完全无法打字

**现象**：从 Windows 切回 Ubuntu 后，键盘完全没反应，但鼠标正常；`xset q` 显示所有 indicator 都是 off，X 层根本没有卡键。

**根因**（`src/lib/platform/XWindowsComputer.cpp`）：

```
leave()  第 312 行  XGetInputFocus(&m_lastFocus, ...)      ← 保存当前焦点
         第 315-317 行  XSetInputFocus(m_window, ...)      ← 把焦点交给 1×1 hider 窗口

enter()  第 234-237 行  XSetInputFocus(m_lastFocus, ...)   ← 恢复"保存的"焦点
```

`m_window` 是 `openWindow()` 在 `m_isPrimary == false` 分支创建的 **1×1、InputOnly、override-redirect、Depth 0** 窗口（位置正好在屏幕中心）。

**污染路径**：`Computer::leave()`（`Computer.cpp:162`）对 `!m_entered` 只 `LOG_WARN` 不 `return`，允许二次 leave。若在焦点**已经是 hider** 的情况下再次 leave，`m_lastFocus` 就被保存成 hider 自己；回到本机 `enter()` 恢复这个 hider → 焦点落在不可接收键盘输入的窗口 → **完全无法打字**。

上游从未修过（`git log -S "m_lastFocus"` 只有一次重命名 commit `7b39663`）。

**为什么"弱化 X11 焦点"选项挡不住**：该选项只影响 `leave()` 时是否抢焦点（`XWindowsComputer.cpp:315` 的 `if (m_isPrimary || !m_weakFocus)`），**不影响 `enter()` 恢复焦点**（第 234-237 行无条件恢复）。

**修复**：`deskflow-input-doctor` 识别这个特征窗口并重置焦点；`deskflow-stuck-watch` 每 10 秒体检，连续 3 次异常自动修复。

### 故障 3：Windows 复制的图片在本机粘不出来（文字正常）

**现象**：Windows 上复制截图 → Ubuntu 上 Ctrl+V 无反应；但文字正常。反向（Ubuntu → Windows）图片和文字都正常。

**根因**（`src/lib/platform/XWindowsClipboard.cpp` 构造函数第 66-77 行）：

X11 客户端只注册了**一个**图片转换器：

```cpp
m_converters.push_back(new XWindowsClipboardBMPConverter(m_display));  // 只暴露 image/bmp
```

而 Chromium / Electron 系应用（VS Code、Chrome、Edge）的富文本输入框**只从 `image/png` 读剪贴板图片**。实测 Deskflow 持有剪贴板时：

```
$ xclip -o -selection clipboard -t TARGETS
TARGETS
MULTIPLE
TIMESTAMP
image/bmp          ← 只有 BMP，没有 PNG
```

反向正常是因为 Windows 端 `MSWindowsClipboardBitmapConverter` 认 `CF_DIB`，BMP 能转。

**修复**：`deskflow-clipboard-png` 监听剪贴板所有权变化，发现"有 `image/bmp` 但没有 `image/png`"时，解码 BMP → 重新以 `image/png` + `image/bmp`（原样透传）+ 文本多 target 发布。

### 故障 4：剪贴板桥接拖死事件循环导致丢键

**现象**：键盘时好时坏，鼠标始终正常。

**根因**：Deskflow 读 X11 剪贴板只等 0.25 秒（`XWindowsClipboard.cpp:1222`，
源码注释 `FIXME -- is this too short?`）。桥接早期版本失败后无退避重试，
实测 17:47–17:52 五分钟内写了 7311 条 `image/bmp advertised but fetch failed`，
反复阻塞 Deskflow 事件循环。

**本机没有物理键盘**（`/proc/bus/input/devices` 只有 Power Button / Sleep Button /
Video Bus / Eee PC WMI hotkeys），所有按键都靠 Deskflow 用 XTest 注入。
事件循环一卡，注入就丢，用户看到的就是"键盘没反应"。

**修复**：桥接加指数退避（1s → 2s → 4s → 8s → 16s → 30s）+ 日志限流
（相同消息 10 秒内只记一次）。

---

### 故障 5：每个字母都变成 Ctrl+字母（服务端 mask 污染）

**现象**：鼠标完全正常，但 `f` → 查找、`s` → 保存。`XQueryKeymap` 显示
**所有 256 个 keycode 全部抬起**，X 层完全干净。`deskflow-unstick` 无效。
**重启 Windows 服务端 Deskflow 立即恢复。**

**根因**（`src/lib/platform/MSWindowsHook.cpp:161-200`）：

```cpp
static void keyboardGetState(BYTE keys[], DWORD vkCode, bool kf_up)
{
  g_keyState[vkCode] = kf_up ? 0 : 0x80;   // 只清当前键
  SHORT key = GetAsyncKeyState(vkCode);
  if (key & 0x80) {                        // ★ 只有"按下"时才全量重同步
    for (int i = 0; i < kVirtualKeyCount; ++i) {
      key = GetAsyncKeyState(i);
      g_keyState[i] = (BYTE)((key < 0) ? 0x80u : 0);
    }
  }
}
```

Ctrl 的 key-up 一旦被吞（切电脑 / UAC / 锁屏 / RDP / 全屏游戏），
`g_keyState[VK_CONTROL]` **永久残留 `0x80`**。
`MSWindowsKeyState::pollActiveModifiers()` 读这份影子状态，认为 Ctrl 一直按着，
于是下发的每个按键事件都带 `KeyModifierControl`；客户端
`KeyState::fakeKeyDown()` 调 `m_keyMap.mapKey(..., mask, ...)` **按 mask 主动按下 Ctrl**。

**为什么 X 层干净**：Ctrl 是客户端按 mask 主动注入、注入完立刻释放的，
所以 `XQueryKeymap` 抓不到残留——只有 XI2 抓包能看到事件本身带 `effective: 0x4`。

**为什么 `deskflow-unstick` 无效**：实测确认 **X 会丢弃冗余 key-up**。
X 认为某键已抬起时，再发 key-up 不产生任何事件：

```
旧逻辑（只发 key-up）:  应用收到事件 = []              ❌
新逻辑（down→up）:      应用收到事件 = [Press, Release]  ✅
```

**修复：`dfguard`（纯客户端，根治，不动 Windows）**

`dfguard.so` 通过 `LD_PRELOAD` 注入 Deskflow 客户端，拦截两个符号：

| 符号 | 调用点 | 作用 |
|---|---|---|
| `XTestFakeKeyEvent` | `XWindowsKeyState::fakeKey()` | 唯一的按键注入点 |
| `XNextEvent` | `XWindowsEventQueueBuffer::getEvent()` | 两条服务端消息之间的边界 |

**判据是批次边界，不是时间**：污染时 `KeyMap::keysForModifierState()`
为了满足过期 mask，会在**同一批次**内连续注入 `Ctrl-down` + `字母-down`
（`KeyState::fakeKeys()` 遍历时无 sleep，实测间隔 4–12µs）。而真实的
Ctrl+C，Ctrl-down 和 c-down 来自两条独立消息，中间必然经过一次
`XNextEvent` 返回。

所以：**被 guard 的修饰键 down，若在下一次 `XNextEvent` 返回前就跟着
非修饰键 down，一定是 synthetic 的** → 丢弃它。

修饰键 down 先挂起不注入：同批次出现非修饰键 down → 丢弃；同批次出现
该修饰键 up → 丢弃这一对；批次结束 → 补发（真实的"进入本机时 Ctrl 已
按着"仍正常）；挂起超 100ms → 补发（安全网）。

实测（真实 X server，`t4.c` 模拟 Deskflow 批次结构）：

| 用例 | 无 guard | 有 guard |
|---|---|---|
| 污染 `Ctrl↓ f↓ f↑ Ctrl↑` 同批次 | `f` 带 `state=0x4` ❌ | `f` 带 `state=0x0` ✅ |
| 真实 Ctrl+C（跨批次） | `c` 带 `state=0x4` ✅ | `c` 带 `state=0x4` ✅ |
| 污染 `Ctrl↓ Ctrl↑` 同批次 | 一对多余事件 ❌ | 无事件 ✅ |
| 真实长按 Ctrl 连打 3 键 | 全部 `state=0x4` ✅ | 全部 `state=0x4` ✅ |

配置：`DFGUARD_GUARD_MODS`（默认 `control`）、`DFGUARD_BATCH_US`
（默认 100000）、`DFGUARD_DEBUG`、`DFGUARD_LOG`。默认只记录真正的拦截，
日志每天只有几行；`DFGUARD_DEBUG=1` 才记录每次决策。

回滚：`flatpak override --user --unset-env=LD_PRELOAD org.deskflow.deskflow`

**兜底层（保留）**：

- `deskflow-unstick --force` 发 down→up 序列，强制应用收到一对完整事件
- `core/enterCommand` 每次鼠标进入本机自动重同步
- 看门狗被动监听 XI2，连续 3 次"事件带修饰位但 X 层干净"就自动缓解

**已弃用**：`windows/deskflow-server-unstick.ps1`（需改动 Windows，
用户已选择纯客户端方案，仅作参考保留）

---

## 组件清单

| 文件 | 作用 |
|---|---|
| `dfguard/dfguard.c` | **核心修复**。`LD_PRELOAD` 拦截 `XTestFakeKeyEvent` + `XNextEvent`，按批次边界识别并丢弃服务端下发的合成修饰键。纯客户端，不动 Windows |
| `bin/deskflow-unstick` | 应急释放卡住的修饰键。`--force` 强制 down→up 重同步（修应用层卡键），`--force-all` 含 Shift，`--all` 释放所有键，`--check` 只检测，`--quiet` 静默，`--tag` 日志前缀 |
| `bin/deskflow-input-doctor` | 五类故障体检：A 修饰键卡住(rc=1) / B 键盘被 grab(rc=2) / C 焦点错位(rc=3) / E 事件带修饰位(rc=5) / 健康(rc=0)。`--fix` 急救，`--probe-events` 启用 E 类探测（有副作用） |
| `bin/deskflow-stuck-watch` | 看门狗。修饰键按住 ≥10s 且无鼠标操作 → 自动释放；每 10s 调 doctor 体检，连续 3 次异常 → 自动 `--fix`；被动监听 XI2 检测服务端 mask 污染 |
| `bin/deskflow-clipboard-png` | 剪贴板 PNG 桥接。纯 ctypes 原生 X11，支持 INCR 大图 |
| `bin/deskflow-restart` | 每日定时重启 Deskflow（清理长期运行累积的错误） |
| `systemd/*.service` `*.timer` | 上述脚本的用户级 systemd 单元 |
| `windows/deskflow-server-diagnose.ps1` | Windows 服务端体检 / 开日志 / 导出报告 |
| `windows/deskflow-server-unstick.ps1` | **已弃用**。Windows 服务端修饰键重同步，需改动 Windows。已被 `dfguard` 取代，仅作参考保留 |
| `docs/ROOT-CAUSE.md` | 完整根因分析（含代码行号、上游 issue 编号） |
| `docs/TROUBLESHOOTING.md` | 故障排查手册（按结论码索引） |
| `docs/MIGRATION.md` | 换电脑迁移清单 |
| `docs/deskflow.conf.example` | Deskflow 配置参考 |
| `CHANGELOG.md` | 变更记录与根因定位过程 |

---

## 安装后配置

### 1. Deskflow 进入 / 退出钩子

让鼠标进入本机时自动重同步修饰键，离开时自动释放残留修饰键。

GUI：**编辑 → 首选项 → 高级** → 勾选「启用进入命令」和「启用退出命令」：

```
进入命令：/home/<你的用户名>/.local/bin/deskflow-unstick --force --quiet --tag enter-hook
退出命令：/home/<你的用户名>/.local/bin/deskflow-unstick --quiet --tag exit-hook
```

或直接改配置文件（Flatpak 路径）：

```
~/.var/app/org.deskflow.deskflow/config/Deskflow/Deskflow.conf
```

```ini
[core]
enableEnterCommand=true
enableExitCommand=true
enterCommand=/home/<你的用户名>/.local/bin/deskflow-unstick --force --quiet --tag enter-hook
exitCommand=/home/<你的用户名>/.local/bin/deskflow-unstick --quiet --tag exit-hook
```

> **enter 用 `--force`，exit 不用。** `--force` 会发 down→up 重同步序列，
> 能清掉应用层残留的修饰键状态；exit 时 X 层状态通常已经干净，只需普通释放。
>
> `--force` 默认跳过 Shift（避免打断正在进行的选区），需要时加 `--force-all`。

### 2. Windows 服务端修饰键重同步（根治 Ctrl 卡服务端）

把 `windows/deskflow-server-unstick.ps1` 复制到 Windows，然后：

```powershell
# 立即修复一次
.\deskflow-server-unstick.ps1

# 常驻监控（建议配合计划任务开机启动）
.\deskflow-server-unstick.ps1 -Watch

# 自定义空闲阈值（默认 3 秒）
.\deskflow-server-unstick.ps1 -Watch -IdleSeconds 5
```

> **关于 `-Watch` 的检测方式**：不能用 `GetAsyncKeyState` 判断"是否卡住"。
> 这个故障的根因是 Deskflow 自己的影子状态（`g_keyState` / `m_keys`），
> 而 `GetAsyncKeyState` 读的是 Windows 内核的真实键盘状态。Ctrl 物理上
> 早就松开了，所以它永远返回 up，即使故障正在发生也检测不到。
>
> 因此 `-Watch` 改为**空闲时无条件重同步**：用 `GetLastInputInfo` 判断
> 用户已空闲 `-IdleSeconds` 秒（默认 3）就执行一次。重同步是幂等的、
> 无副作用的，健康时跑也无害。

原理：`MSWindowsHook::keyboardGetState()` 只在按键**按下**时全量重同步
影子键盘状态，抬起时只清当前键。Ctrl 的 key-up 一旦被吞（切电脑 / UAC /
锁屏 / RDP / 全屏游戏），`g_keyState[VK_CONTROL]` 永久残留 `0x80`，
服务端下发的每个按键事件都带 `KeyModifierControl`，客户端按 mask 主动
按下 Ctrl，表现为“每个字母都变成 Ctrl+字母”。

脚本用 `SendInput` 注入 Ctrl down/up，down 事件触发
`GetAsyncKeyState()` 全量重同步，影子状态被纠正。

> **如果报 `表达式或语句中包含意外的标记`**：说明你拿到的是旧版本文件。
> 旧版没有 UTF-8 BOM，PowerShell 5.1 会按系统 ANSI 代码页（中文 Windows
> 是 GBK）解码，中文注释变乱码后破坏语法解析。当前版本已改为
> **UTF-8 with BOM + CRLF**，请重新下载。
>
> 若仍失败，可手动转换编码：
>
> ```powershell
> $p = '.\deskflow-server-unstick.ps1'
> $t = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)
> [IO.File]::WriteAllText($p, $t, (New-Object Text.UTF8Encoding $true))
> ```

**执行策略**：若提示"无法加载文件，因为在此系统上禁止运行脚本"：

```powershell
# 仅对当前会话生效（推荐）
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass

# 或直接绕过
powershell -ExecutionPolicy Bypass -File .\deskflow-server-unstick.ps1
```

### 3. Windows 服务端剪贴板上限

**不要设成 100MB 以上。** 上游 issue [#10514](https://github.com/deskflow/deskflow/issues/10514) 报告 1.27.0 在 100MB 限制下，大图会让 Windows 服务端**停止接受连接**（1.26.0 则崩溃 `0xc0000409`）。

建议 **16–32MB**。Deskflow 默认值是 3 MiB（`Settings.cpp:387`）。

---

## 日常使用

```bash
# 打不了字时手动体检（五类故障一次分清）
deskflow-input-doctor

# 急救（重置焦点 / 释放卡键）
deskflow-input-doctor --fix

# Ctrl 卡住时手动释放（X 层有残留）
deskflow-unstick

# 每个字母都变成 Ctrl+字母（X 层干净但应用层卡键）
deskflow-unstick --force

# 连 Shift 一起重同步（默认跳过 Shift，避免打断选区）
deskflow-unstick --force --force-all

# 看日志
tail -f ~/.local/share/deskflow-stuck/watch.log
tail -f ~/.local/share/deskflow-clipboard-png.log
tail -f ~/.local/share/deskflow-unstick.log

# 服务状态
systemctl --user status deskflow-stuck-watch deskflow-clipboard-png
```

### 结论码对照

| rc | 含义 | 处理 |
|---|---|---|
| 0 | 健康 | 若仍打不了字，问题在具体应用 |
| 1 | A 修饰键卡住 | `deskflow-unstick` |
| 2 | B 键盘被 grab | 找出并重启占用键盘的程序 |
| 3 | C 焦点错位 | `deskflow-input-doctor --fix` |
| 4 | 无法连 X display | 检查 `DISPLAY` / `XAUTHORITY` |
| 5 | E 服务端 mask 污染 | Windows 端跑 `deskflow-server-unstick.ps1` |

### 诊断"每个字母都变成 Ctrl+字母"

```bash
# 1. 确认 X 层是否干净
deskflow-unstick --check ; echo "rc=$?"     # rc=0 说明 X 层干净

# 2. 抓包看事件本身是否带修饰位（会注入一个真实的 f，注意焦点）
deskflow-input-doctor --probe-events
# 输出 [E] 段：mask=0x04 表示事件带 CtrlMask -> 服务端污染

# 3. 本机缓解
deskflow-unstick --force

# 4. 根治：Windows 端
#    .\deskflow-server-unstick.ps1
```

---

## 卸载

```bash
./install.sh --uninstall
```

日志保留在 `~/.local/share/deskflow-*`。

---

## 适用范围

- **仅 X11**。Wayland 下 Deskflow 走 `PortalClipboard`（原生支持 `image/png`），不需要这些修复。
- 已在 Ubuntu 20.04.6 / kernel 5.15 / GNOME / Deskflow 1.27.0（Flatpak）验证。
- 脚本只依赖 `python3` + `libX11` + `libXtst`，无第三方 Python 包。

---

## 上游状态

| 问题 | 上游状态 |
|---|---|
| `fakeAllKeysUp()` 只清 synthetic 键 | 未修 |
| `m_lastFocus` 被污染成 hider | 未修（从未有人报过） |
| X11 只暴露 `image/bmp` | 未修（`PortalClipboard` 已支持 PNG，但 X11 路径没有） |
| 大剪贴板导致服务端崩溃 | [#10514](https://github.com/deskflow/deskflow/issues/10514) OPEN |
| `image/bmp` 数据损坏 | [#9822](https://github.com/deskflow/deskflow/issues/9822) OPEN |

如果你也遇到这些问题，欢迎去上游点个赞或补充复现信息。

---

## License

MIT（脚本本身）。根因分析中引用的 Deskflow 源码片段版权归 Deskflow 项目所有（GPL-2.0-only）。

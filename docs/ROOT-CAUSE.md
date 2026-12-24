# 根因分析（含代码行号）

基于 Deskflow `v1.27.0`（commit `60385b8`）源码。所有行号对应该 tag。

---

## 故障 1：修饰键锁死

### 代码路径

`src/lib/deskflow/KeyState.cpp`

```cpp
// 第 747 行附近
void KeyState::updateKeyState()
{
    ...
    // 从 X server 读到的残留按键，直接写进 m_keys
    m_keys[key] = true;          // ← m_syntheticKeys 保持 false
    ...
}

// 第 942 行附近
void KeyState::fakeAllKeysUp()
{
    for (KeyButton i = 0; i < m_keys.size(); ++i) {
        if (m_keys[i] && m_syntheticKeys[i] > 0) {   // ← 只释放 synthetic 键
            fakeKeyUp(i);
        }
    }
}

// 第 899 行附近
bool KeyState::fakeKeyUp(KeyButton button)
{
    if (m_serverKeys[serverID] == 0) {
        return false;            // ← 静默丢弃 key-up
    }
    ...
}
```

`src/lib/platform/XWindowsKeyState.cpp`

```cpp
void XWindowsKeyState::clearStaleModifiers()
{
    // X11 下是空实现
}
```

### 为什么重启客户端无效

XTest 注入的按键状态保存在 **X server** 中，与 Deskflow 进程生命周期无关：

```
Deskflow client (XTestFakeKeyEvent Ctrl down)
        ↓
   X server 记录 Ctrl 处于按下状态
        ↓
Deskflow client 崩溃 / 重启
        ↓
   X server 仍然认为 Ctrl 按下   ← 状态跨进程存活
```

重启服务端能恢复，是因为服务端重连会触发 `leaveSecondary() → fakeAllKeysUp()`。

### 修复

`deskflow-unstick` 用 `XTestFakeKeyEvent(display, keycode, False, 0)` 直接向 X server 发 key-release，绕过 Deskflow 的状态机。

---

## 故障 2：焦点被污染成 hider 窗口

### 代码路径

`src/lib/platform/XWindowsComputer.cpp`

```cpp
// 第 955-992 行：openWindow() 的 m_isPrimary == false 分支
// 创建 1×1、InputOnly、override-redirect、Depth 0 的窗口
// 位置在屏幕中心 (m_xCenter, m_yCenter)

// 第 312-317 行：leave()
XGetInputFocus(m_display, &m_lastFocus, &m_lastFocusRevert);   // 保存当前焦点
...
if (m_isPrimary || !m_weakFocus) {
    XSetInputFocus(m_display, m_window, RevertToPointerRoot, CurrentTime);  // 交给 hider
}

// 第 234-237 行：enter()
if (m_lastFocus != None) {
    XWindowsUtil::ErrorLock lock(m_display);
    XSetInputFocus(m_display, m_lastFocus, m_lastFocusRevert, CurrentTime);  // 无条件恢复
}
```

`src/lib/deskflow/Computer.cpp`

```cpp
// 第 162 行：leave()
bool Computer::leave()
{
    LOG_INFO("leaving computer");
    if (!m_entered) {
        LOG_WARN("computer already left");   // ← 只警告，不 return
    }
    ...
    m_computer->leave();                     // ← 仍然执行
    ...
}

// 第 114 行：disable()
void Computer::disable()
{
    if (!m_isPrimary && m_entered) {
        leave();
    }
    ...
}
```

`src/lib/client/Client.cpp`

```cpp
// 第 540 行：cleanupComputer()
void Client::cleanupComputer()
{
    ...
    m_computer->disable();   // → Computer::disable() → leave()
}
```

### 污染路径

```
1. 正常切到 Windows
   leave()  → m_lastFocus = VS Code 窗口  ✓
            → 焦点交给 hider

2. 某种原因再次 leave()（重连、cleanupComputer、断线重连…）
   Computer::leave() 只 LOG_WARN "computer already left"，仍然执行
   leave()  → m_lastFocus = hider 窗口   ✗ 污染！

3. 切回 Ubuntu
   enter()  → XSetInputFocus(hider)      ✗ 焦点落在 1×1 InputOnly 窗口
            → 键盘事件无人接收 → 完全无法打字
```

### 为什么"弱化 X11 焦点"挡不住

该选项只控制 `leave()` 时是否抢焦点：

```cpp
if (m_isPrimary || !m_weakFocus) {          // ← weakFocus 只影响这里
    XSetInputFocus(m_display, m_window, ...);
}
```

`enter()` 的恢复逻辑（第 234-237 行）**没有任何条件判断**，无论 weakFocus 是否开启都会恢复 `m_lastFocus`。

### 特征窗口

```
窗口 ID: 0x04600004（每次启动会变）
尺寸:    1×1
类别:    InputOnly
Depth:   0
位置:    屏幕中心 (960, 540)
override_redirect: yes
名字:    <无>
```

`xdotool getwindowpid` 报 "no pid"（override-redirect 窗口没有 `_NET_WM_PID`）。属主需靠 `xlsclients` 排除法推断。

### 修复

`deskflow-input-doctor` 用上述特征识别，`--fix` 时把焦点重置为指针下的真实窗口（找不到则退回 `PointerRoot`）。

`deskflow-stuck-watch` 每 10 秒体检，连续 3 次异常才动手（避免与 Deskflow 正常切屏抢焦点）。

---

## 故障 3：X11 只暴露 image/bmp

### 代码路径

`src/lib/platform/XWindowsClipboard.cpp` 构造函数第 66-77 行：

```cpp
// add converters, most desired first
m_converters.push_back(new XWindowsClipboardHTMLConverter(m_display, "text/html"));
m_converters.push_back(new XWindowsClipboardHTMLConverter(m_display, "application/x-moz-nativehtml"));
m_converters.push_back(new XWindowsClipboardBMPConverter(m_display));   // ← 唯一的图片转换器
m_converters.push_back(new XWindowsClipboardUTF8Converter(m_display, "text/plain;charset=UTF-8", true));
...
```

`XWindowsClipboardBMPConverter` 只注册了 `image/bmp` 一个 atom：

```cpp
XWindowsClipboardBMPConverter::XWindowsClipboardBMPConverter(Display *display)
    : m_atom(XInternAtom(display, "image/bmp", False))   // ← 只有这一个
{
}
```

对比 Wayland 路径 `PortalClipboard.h` 第 30 行：

```cpp
static constexpr SupportedMime kSupportedMimes[] = {
    {"image/png", IClipboard::Format::Bitmap},   // ← Wayland 有 PNG
    {"text/plain;charset=utf-8", IClipboard::Format::Text},
    {"text/plain", IClipboard::Format::Text},
};
```

### 为什么只有 Electron 系应用受影响

| 应用 | 读剪贴板图片时请求的 MIME |
|---|---|
| Chromium / Electron（VS Code、Chrome、Edge） | `image/png` |
| Firefox | `image/png` |
| GIMP / Krita / Inkscape | `image/bmp` 或 `image/png` 都认 |
| LibreOffice | `image/png` |

实测 VS Code 二进制里的 MIME 字符串：

```
$ strings /usr/share/code/code | grep -E "^image/(png|bmp)$"
image/bmp
image/png
```

两个都有，但 Chromium 的剪贴板读取逻辑优先请求 `image/png`，拿不到就认为"没有图片"。

### 修复

`deskflow-clipboard-png` 监听 `CLIPBOARD` 所有权变化：

```
1. 轮询 XGetSelectionOwner(CLIPBOARD)
2. owner 变化 → XConvertSelection(TARGETS) 读取 target 列表
3. 若 "image/bmp" 存在且 "image/png" 不存在：
   a. XConvertSelection(image/bmp) 读取 BMP（支持 INCR）
   b. 解码 BMP → RGBA（纯 Python，支持 1/4/8/16/24/32bpp）
   c. 编码 PNG（zlib）
   d. XSetSelectionOwner(CLIPBOARD) 接管
   e. 响应后续 SelectionRequest，提供 image/png + image/bmp（原样透传）+ 文本
```

**为什么原样透传 BMP**：避免 24bpp→32bpp 膨胀把内容顶过服务端 3MB 上限，也保证只认 `image/bmp` 的应用拿到原始数据。

**为什么不会死循环**：桥接发布后剪贴板里已有 `image/png`，Deskflow 再接管时会被第 3 步的判断跳过。

---

## 故障 4：剪贴板桥接拖死 Deskflow 事件循环

### 代码路径

`src/lib/platform/XWindowsClipboard.cpp:1222`

```cpp
static const auto s_timeout = 0.25;  // FIXME -- is this too short?
```

Deskflow 读取 X11 剪贴板时只等 0.25 秒。源码作者自己都标注了疑问。

### 触发链

1. 桥接每 0.5 秒轮询一次剪贴板 owner
2. 发现只有 `image/bmp` 就调 `fetch()` 取数据，超时 5 秒
3. 大图或服务端繁忙时 `fetch()` 失败
4. 桥接立刻重试（无退避），日志每秒写约 20 条
5. Deskflow 同时也在抢剪贴板，反复超时
6. **Deskflow 事件循环被阻塞，XTest 注入的按键事件丢失**

实测日志：17:47–17:52 五分钟内 7311 条 `image/bmp advertised but fetch failed`。

### 为什么表现为"打不了字"

本机没有物理键盘（`/proc/bus/input/devices` 只有 Power Button / Sleep Button /
Video Bus / Eee PC WMI hotkeys）。所有按键都靠 Deskflow 用 XTest 注入。
事件循环一卡，注入就丢，用户看到的就是"键盘没反应"。

### 修复

`deskflow-clipboard-png` 加指数退避（1s → 2s → 4s → 8s → 16s → 30s）
和日志限流（相同消息 10 秒内只记一次）。成功发布或剪贴板已带
`image/png` 时重置退避。

---

## 故障 5：Ctrl 卡在 Windows 服务端（"每个字母都变成 Ctrl+字母"）

这是最隐蔽的一类，也是"重启控制端 Deskflow 就能恢复"的真正原因。

### 症状

- 鼠标完全正常
- 每个字母都变成 Ctrl+字母：`f` → 查找，`s` → 保存
- `XQueryKeymap` 显示**所有 256 个 keycode 全部抬起**，X 层完全干净
- `deskflow-unstick`（只发 key-up）**完全无效**
- 重启 Windows 服务端 Deskflow 立即恢复

### 代码路径

`src/lib/platform/MSWindowsHook.cpp:161-200`

```cpp
static void keyboardGetState(BYTE keys[], DWORD vkCode, bool kf_up)
{
  std::scoped_lock lock(g_keyStateMutex);

  // 只把"当前这个键"置位/清零
  g_keyState[vkCode] = kf_up ? 0 : 0x80;
  g_keyState[VK_SHIFT] = g_keyState[VK_LSHIFT] | g_keyState[VK_RSHIFT];

  SHORT key = GetAsyncKeyState(vkCode);

  if (key & 0x80) {
    // ★ 只有当前键是"按下"时才全量重同步
    for (int i = 0; i < kVirtualKeyCount; ++i) {
      key = GetAsyncKeyState(i);
      g_keyState[i] = (BYTE)((key < 0) ? 0x80u : 0);
    }
  }
  ...
}
```

**关键缺陷**：全量重同步只在 `key & 0x80`（当前键按下）时发生。
按键**抬起**时不做重同步，只把该键自己清零。

### 污染路径

1. 用户按 Ctrl，hook 收到 down → `g_keyState[VK_CONTROL] = 0x80`
2. 切换电脑 / UAC 提权 / 锁屏 / 远程桌面 / 全屏游戏抢焦点
3. Ctrl 的 key-up 被吞掉，`keyboardGetState` 从未收到 `kf_up=true`
4. `g_keyState[VK_CONTROL]` **永久残留 0x80**
5. `MSWindowsKeyState::pollActiveModifiers()`（`MSWindowsKeyState.cpp:792-816`）
   读这份影子状态，认为 Ctrl 一直按着
6. `MSWindowsComputer::onKey()`（`MSWindowsComputer.cpp:1076`）
   把 `state` 写进 `KeyInfo::m_mask`
7. 服务端下发的每个按键事件都带 `KeyModifierControl`
8. 客户端 `ServerProxy::keyDown()`（`ServerProxy.cpp:580-590`）
   原样转发 mask
9. 客户端 `KeyState::fakeKeyDown()`（`KeyState.cpp:790+`）
   调 `m_keyMap.mapKey(..., mask, ...)`，**按 mask 主动按下 Ctrl**
10. 用户看到的就是"每个字母都变成 Ctrl+字母"

### 为什么 X 层完全干净

Ctrl 是客户端**按 mask 主动注入**的，注入完立刻释放。所以
`XQueryKeymap` 抓不到残留——只有 XI2 抓包能看到事件本身带
`effective: 0x4`。

### 为什么 deskflow-unstick 无效

实测确认：**X 会丢弃冗余 key-up**。当 X 认为某键已抬起时，再发
key-up 不产生任何事件，应用永远收不到 KeyRelease。

```
旧逻辑（只发 key-up）:  应用收到事件 = []          ❌
新逻辑（down->up）:     应用收到事件 = [Press, Release]  ✅
```

### 为什么重启服务端能恢复

重启会重建 `g_keyState`，影子状态归零，mask 恢复正常。

### 修复：dfguard（纯客户端，根治）

`dfguard/dfguard.c` 编译成 `dfguard.so`，通过 `LD_PRELOAD` 注入
Deskflow 客户端进程，**不需要改动 Windows 服务端**。

#### 拦截点

| 符号 | 调用点 | 作用 |
|---|---|---|
| `XTestFakeKeyEvent` | `XWindowsKeyState::fakeKey()`（`XWindowsKeyState.cpp:265-282`） | 唯一的按键注入点 |
| `XNextEvent` | `XWindowsEventQueueBuffer::getEvent()`（`XWindowsEventQueueBuffer.cpp:133`） | 两条服务端消息之间的边界 |

两个符号在 `/app/bin/deskflow-core` 里都是 `U`（PLT 调用），
可被 `LD_PRELOAD` 拦截（已用 `nm -D` 确认）。

#### 判据：批次边界

污染时 `KeyMap::keysForModifierState()`（`KeyMap.cpp:807-920`）
为了满足过期的 mask，会在**同一批次**内连续注入
`Ctrl-down` + `字母-down`。`KeyState::fakeKeys()`
（`KeyState.cpp:1059-1092`）遍历 keystroke 时**没有任何 sleep**，
实测批次内间隔只有 **4–12µs**。

而真实的 Ctrl+C，Ctrl-down 和 c-down 来自**两条独立的服务端消息**，
中间必然经过至少一次 `XNextEvent` 返回。

所以判据是：

> 一个被 guard 的修饰键 down，如果在**下一次 `XNextEvent` 返回之前**
> 就跟着一个非修饰键 down，它一定是 synthetic 的。

这个判据不依赖时间，因此不会因为网络抖动或系统卡顿而误判。

#### 处理方式

修饰键 down 先**挂起**，不立即注入：

- 同一批次内出现非修饰键 down → **丢弃**挂起的修饰键 down
  （污染确认，字母键干净）
- 同一批次内出现该修饰键的 up → **丢弃**这一对
  （污染确认，且没有多余事件）
- 批次结束（`XNextEvent` 返回）→ **补发**挂起的修饰键 down
  （真实的"进入本机时 Ctrl 已经按着"场景仍然正常）
- 挂起超过 `DFGUARD_BATCH_US`（默认 100ms）→ 补发
  （安全网，防止修饰键永久丢失）

#### 实测验证

用 `t4.c`（忠实模拟 Deskflow 的批次结构 + 阻塞式 `XNextEvent`）
在真实 X server 上验证：

| 用例 | 无 guard | 有 guard |
|---|---|---|
| 污染：`Ctrl↓ f↓ f↑ Ctrl↑` 同一批次 | `f` 带 `state=0x4` ❌ | `f` 带 `state=0x0` ✅ |
| 真实 Ctrl+C：`Ctrl↓` → 批次结束 → `c↓ c↑ Ctrl↑` | `c` 带 `state=0x4` ✅ | `c` 带 `state=0x4` ✅ |
| 污染：`Ctrl↓ Ctrl↑` 同一批次 | 一对多余事件 ❌ | 无事件 ✅ |
| 真实长按 Ctrl 连打 3 个键 | 全部带 `state=0x4` ✅ | 全部带 `state=0x4` ✅ |

#### 配置

| 环境变量 | 默认 | 说明 |
|---|---|---|
| `DFGUARD_GUARD_MODS` | `control` | `control,shift,mod1,mod4,mod5` 或 `all` |
| `DFGUARD_BATCH_US` | `100000` | 挂起修饰键的最长等待（µs） |
| `DFGUARD_DEBUG` | 关 | 设为 `1` 记录每次决策（含健康按键）。默认只记录真正的拦截，日志每天只有几行 |
| `DFGUARD_LOG` | `$HOME/.local/share/dfguard.log` | 日志路径 |

Flatpak 注入：

```bash
flatpak override --user \
  --env=LD_PRELOAD=$HOME/.local/lib/dfguard/dfguard.so \
  --env=DFGUARD_LOG=$HOME/.local/share/dfguard.log \
  org.deskflow.deskflow
```

回滚：

```bash
flatpak override --user --unset-env=LD_PRELOAD org.deskflow.deskflow
```

#### 为什么不用时间阈值

初版用"修饰键 down 后 3000µs 内出现非修饰键 down"作为判据。
实测批次内间隔只有 4–12µs，阈值余量很大，但真实 Ctrl+C 的两条
消息如果因为网络抖动被合并处理，间隔可能小于 3ms，会误判。
批次边界判据没有这个风险。

#### 兜底层（保留）

dfguard 是主动防御，下面三层仍然保留作为兜底：

**`deskflow-unstick --force`**：发 down→up 重同步序列，强制应用
收到一对完整事件，清掉应用侧残留的修饰键状态。默认跳过 Shift
（`--force-all` 才包含），避免打断正在进行的选区。

**`core/enableEnterCommand=true` + `core/enterCommand`**：
`Computer::enter()`（`Computer.cpp:132-160`）在 `enterSecondary()`
之后执行 enter command，所以每次鼠标进入本机都会自动重同步一次。

**`deskflow-stuck-watch` 的 `EventModifierWatcher`**：被动监听 XI2
事件，连续 3 次"事件带修饰位但 X 层干净"就判定为污染并自动缓解。
必须被动——主动探测会往用户正在编辑的窗口里注入真实的 `f`，而
`XGrabKeyboard` 挡不住 XTest 注入（已实测）。

#### 已弃用：Windows 服务端脚本

`windows/deskflow-server-unstick.ps1` 用 `SendInput` 注入一对
Ctrl down/up，靠 down 事件触发 `keyboardGetState()` 全量重同步。
原理正确（`MSWindowsHook.cpp:46` 的 `g_isPrimary` 恒为 TRUE，
注入一定被处理），但需要改动 Windows 且依赖计划任务常驻。
用户已选择纯客户端方案，此脚本仅作参考保留。


---

## 相关上游 issue

| Issue | 标题 | 状态 |
|---|---|---|
| [#10514](https://github.com/deskflow/deskflow/issues/10514) | Large image on the shared clipboard: Windows server stops accepting connections (1.27.0) or crashes with 0xc0000409 (1.26.0) | OPEN |
| [#9822](https://github.com/deskflow/deskflow/issues/9822) | image/bmp data on clipboard corrupted between X11 server and client | OPEN |
| [#10512](https://github.com/deskflow/deskflow/issues/10512) | Windows client stops reading from the TLS socket during large clipboard transfers | OPEN |
| [#10342](https://github.com/deskflow/deskflow/issues/10342) | macOS client to Wayland/KDE server: clipboard fails to update after switching between image and text copy pastes | OPEN |

---

## 版本指纹

用于确认对端版本：

| 字符串 | v1.26.0 | v1.27.0 |
|---|---|---|
| `syncing keyboard state after desk switch` | 0 处 | 10 处（commit `acd02a0`） |

v1.27.0 独有的 4 个 modifier 修复（均不在 v1.26.0）：

- `5094580` fix: from windows side send a key up if it was down before
- `141779b` fix: resync Windows keys from low-level hook state
- `079dee7` fix: preserve resolved Windows key button
- `6740d30` fix: release keys before x11 kb map refresh

v1.27.0 之后 36 个 commit 中**无** KeyState / XWindowsKeyState / clipboard 改动。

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

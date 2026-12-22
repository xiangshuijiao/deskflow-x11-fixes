# Deskflow X11 修复方案

> Ubuntu / X11 作为 Deskflow **客户端**时的三个顽固故障的完整修复：
> ① Ctrl 等修饰键随机"锁死" ② 切回本机后完全无法打字 ③ Windows 复制的图片在本机粘不出来。
>
> 全部为**外部补丁**，不修改 Deskflow 源码、不重新编译、不替换 Flatpak 包。
> 升级 Deskflow 后依然有效。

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
```

---

## 三个故障的根因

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

---

## 组件清单

| 文件 | 作用 |
|---|---|
| `bin/deskflow-unstick` | 应急释放卡住的修饰键。`--all` 释放所有键，`--check` 只检测，`--quiet` 静默，`--tag` 日志前缀 |
| `bin/deskflow-input-doctor` | 四类故障体检：A 修饰键卡住(rc=1) / B 键盘被 grab(rc=2) / C 焦点错位(rc=3) / 健康(rc=0)。`--fix` 急救 |
| `bin/deskflow-stuck-watch` | 看门狗。修饰键按住 ≥10s 且无鼠标操作 → 自动释放；每 10s 调 doctor 体检，连续 3 次异常 → 自动 `--fix` |
| `bin/deskflow-clipboard-png` | 剪贴板 PNG 桥接。纯 ctypes 原生 X11，支持 INCR 大图 |
| `bin/deskflow-restart` | 每日定时重启 Deskflow（清理长期运行累积的错误） |
| `systemd/*.service` `*.timer` | 上述脚本的用户级 systemd 单元 |
| `windows/deskflow-server-diagnose.ps1` | Windows 服务端体检 / 开日志 / 导出报告 |
| `docs/ROOT-CAUSE.md` | 完整根因分析（含代码行号、上游 issue 编号） |
| `docs/TROUBLESHOOTING.md` | 故障排查手册（按结论码索引） |
| `docs/MIGRATION.md` | 换电脑迁移清单 |
| `docs/deskflow.conf.example` | Deskflow 配置参考 |
| `CHANGELOG.md` | 变更记录与根因定位过程 |

---

## 安装后配置

### 1. Deskflow 退出钩子

让切回本机时自动释放残留修饰键。

GUI：**编辑 → 首选项 → 高级** → 勾选「启用退出命令」，命令填：

```
/home/<你的用户名>/.local/bin/deskflow-unstick --quiet --tag exit-hook
```

或直接改配置文件（Flatpak 路径）：

```
~/.var/app/org.deskflow.deskflow/config/Deskflow/Deskflow.conf
```

```ini
[core]
enableExitCommand=true
exitCommand=/home/<你的用户名>/.local/bin/deskflow-unstick --quiet --tag exit-hook
```

> 选 **exit** 而不是 **enter**：enter 钩子会在"按住 Ctrl 跨屏"时打断操作。

### 2. Windows 服务端剪贴板上限

**不要设成 100MB 以上。** 上游 issue [#10514](https://github.com/deskflow/deskflow/issues/10514) 报告 1.27.0 在 100MB 限制下，大图会让 Windows 服务端**停止接受连接**（1.26.0 则崩溃 `0xc0000409`）。

建议 **16–32MB**。Deskflow 默认值是 3 MiB（`Settings.cpp:387`）。

---

## 日常使用

```bash
# 打不了字时手动体检
deskflow-input-doctor

# 急救（重置焦点）
deskflow-input-doctor --fix

# Ctrl 卡住时手动释放
deskflow-unstick

# 看日志
tail -f ~/.local/share/deskflow-stuck/watch.log
tail -f ~/.local/share/deskflow-clipboard-png.log
tail -f ~/.local/share/deskflow-unstick.log

# 服务状态
systemctl --user status deskflow-stuck-watch deskflow-clipboard-png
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

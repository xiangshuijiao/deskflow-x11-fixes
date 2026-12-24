# 故障排查

## 打不了字

先跑体检，它会告诉你是哪一类：

```bash
deskflow-input-doctor
```

| 结论码 | 含义 | 处理 |
|---|---|---|
| 0 | 健康 | 问题在应用层，与 Deskflow / X11 无关 |
| 1 | 修饰键卡住 | `deskflow-unstick` |
| 2 | 键盘被某程序 grab | 找出并重启该程序（截图工具、录屏、远程桌面） |
| 3 | 焦点错位 | `deskflow-input-doctor --fix` |
| 4 | 连不上 X | 检查 `DISPLAY` / `XAUTHORITY` |
| 5 | 服务端 mask 污染 | 由 `dfguard` 自动拦截（无需操作） |

### 结论码 3：焦点错位

```bash
deskflow-input-doctor --fix
```

如果反复出现，说明 Deskflow 在反复污染焦点。看日志确认：

```bash
grep FOCUS ~/.local/share/deskflow-stuck/watch.log | tail -20
```

日志里 `override=1` 才是真的 Deskflow hider 窗口；`override=0` 是正常应用的辅助窗口（如 fcitx 候选窗），不应报警。

### 结论码 2：键盘被 grab

```bash
# 找出谁持有键盘 grab
xdotool key --clearmodifiers F1   # 如果没反应，说明确实被 grab
```

常见元凶：截图工具（Flameshot、Spectacle）、录屏（OBS）、远程桌面（AnyDesk、TeamViewer）、密码管理器弹窗。

> 注意：菜单弹出、拖放、GTK 剪贴板操作都会**短暂**持有 grab。doctor 已改为连续重试 3 次，单次失败不算故障。

### 结论码 5：每个字母都变成 Ctrl+字母

**症状**：鼠标完全正常，但 `f` → 查找、`s` → 保存。`deskflow-unstick`
（只发 key-up）**完全无效**。重启 Windows 服务端 Deskflow 立即恢复。

**先确认 X 层是否干净**：

```bash
deskflow-unstick --check ; echo "rc=$?"
# rc=0 说明 X 层完全干净，问题不在 X
```

**再抓包看事件本身是否带修饰位**：

```bash
deskflow-input-doctor --probe-events
```

看 `[E]` 段：

```
[E] 按键事件修饰位（XI2 抓包）
  ❌ 注入的裸 'f' 事件带修饰位: Ctrl (mask=0x04)
```

`mask=0x04` 就是 `ControlMask`。这说明 Ctrl 不是 X 层残留，而是
**Deskflow 服务端下发的 mask 里带了 Control**，客户端按 mask 主动按下 Ctrl。

> `--probe-events` 会往当前焦点窗口注入一个真实的 `f`，注意先切到
> 一个无关窗口（比如终端）再跑。

**本机缓解**：

```bash
deskflow-unstick --force
```

`--force` 发 down→up 重同步序列，强制应用收到一对完整事件，清掉应用侧
残留的修饰键状态。默认跳过 Shift（避免打断选区），需要时加 `--force-all`。

**根治**：`dfguard` 已自动拦截，无需任何操作。

`dfguard.so` 通过 `LD_PRELOAD` 注入 Deskflow 客户端，拦截
`XTestFakeKeyEvent` + `XNextEvent`。污染时 `KeyMap::keysForModifierState()`
会在同一批次内连续注入 `Ctrl-down` + `字母-down`；dfguard 按批次边界识别
并丢弃这个合成修饰键，字母键干净送达。

确认 dfguard 在工作：

```bash
flatpak override --user --show org.deskflow.deskflow | grep LD_PRELOAD
tail -20 ~/.local/share/dfguard.log
# 期望看到: dropped synthetic modifier 0x25 (before key, batch Nus)
```

若日志里没有 `loaded`，说明 Deskflow 还没重启或注入失败：

```bash
~/.local/bin/deskflow-restart
```

原理见 [ROOT-CAUSE.md](ROOT-CAUSE.md#故障-5ctrl-卡在-windows-服务端每个字母都变成-ctrl字母)。

**为什么 `deskflow-unstick` 旧逻辑无效**：实测确认 X 会丢弃冗余 key-up。
X 认为某键已抬起时，再发 key-up 不产生任何事件：

```
旧逻辑（只发 key-up）:  应用收到事件 = []              ❌
新逻辑（down→up）:      应用收到事件 = [Press, Release]  ✅
```

---

## Ctrl 卡住

```bash
deskflow-unstick              # 释放所有卡住的修饰键（X 层有残留时用）
deskflow-unstick --force      # 强制 down→up 重同步（X 层干净但应用层卡键时用）
deskflow-unstick --force --force-all   # 连 Shift 一起重同步
deskflow-unstick --all        # 释放当前按下的所有键
deskflow-unstick --check      # 只检测，rc=1 表示有卡键
```

> **两种卡键要分清**：
> - X 层有残留（`--check` 返回 1）→ 用普通 `deskflow-unstick`
> - X 层干净但应用层卡键（`--check` 返回 0，但每个字母都变 Ctrl+字母）
>   → 用 `deskflow-unstick --force`，根治需在 Windows 端跑
>   `deskflow-server-unstick.ps1`

看门狗会自动处理（按住 ≥10 秒且无鼠标操作）。日志：

```bash
tail -f ~/.local/share/deskflow-stuck/watch.log
```

看到 `RELEASED Control_L(37) after 10.0s` 就是自动释放成功。

### 为什么重启 Deskflow 客户端没用

XTest 注入的按键状态保存在 X server 里，与 Deskflow 进程无关。详见 [ROOT-CAUSE.md](ROOT-CAUSE.md#故障-1修饰键锁死)。

---

## 图片粘不出来

先确认剪贴板里有没有 `image/png`：

```bash
xclip -o -selection clipboard -t TARGETS
```

**有 `image/png`** → 桥接正常工作，问题在应用侧。

**只有 `image/bmp`** → 桥接没生效，检查：

```bash
systemctl --user status deskflow-clipboard-png
tail -20 ~/.local/share/deskflow-clipboard-png.log
```

日志里应该有 `published image/png WxH`。如果没有：

1. 确认是 X11 会话：`echo $XDG_SESSION_TYPE` 应为 `x11`
2. 确认 `DISPLAY` 和 `XAUTHORITY` 正确：
   ```bash
   systemctl --user show deskflow-clipboard-png -p Environment
   ```
3. 手动跑一次看报错：
   ```bash
   DCP_VERBOSE=1 ~/.local/bin/deskflow-clipboard-png --once
   ```

### 大图（>3MB）粘不出来

服务端有剪贴板上限。检查 Windows 端 Deskflow 设置里的「限制为」，建议 **16–32MB**。

**不要设成 100MB 以上** —— 上游 issue [#10514](https://github.com/deskflow/deskflow/issues/10514) 报告大图会让 Windows 服务端停止接受连接。

---

## 服务起不来

```bash
systemctl --user status deskflow-stuck-watch deskflow-clipboard-png
journalctl --user -u deskflow-stuck-watch -n 50
```

常见原因：

| 现象 | 原因 | 处理 |
|---|---|---|
| `cannot open X display` | `DISPLAY` / `XAUTHORITY` 不对 | 改单元文件里的 `Environment=` |
| `ModuleNotFoundError` | 用了系统 python 但缺库 | 本方案只用标准库 + ctypes，不应出现 |
| 服务反复重启 | X 还没就绪 | `Restart=always` 会自动重试，等几秒 |

### 确认 XAUTHORITY 路径

不同发行版 / 显示管理器路径不同：

```bash
# 当前会话的
echo $XAUTHORITY

# 常见路径
ls /run/user/$(id -u)/gdm/Xauthority        # GDM
ls /run/user/$(id -u)/lightdm/Xauthority    # LightDM
ls ~/.Xauthority                            # 传统
```

单元文件里用的是 `%t/gdm/Xauthority`（`%t` = `/run/user/<uid>`）。如果你的路径不同，改成实际值。

---

## 看门狗误报

如果日志里频繁出现 `FOCUS-BAD` 但焦点其实正常：

```bash
grep FOCUS-BAD ~/.local/share/deskflow-stuck/watch.log | tail -5
```

看 `override=` 字段：

- `override=1` → 真的 Deskflow hider，应该修
- `override=0` → 正常应用的辅助窗口，**不应报警**（如果报了，说明版本旧了，更新脚本）

如果 `INPUT-UNHEALTHY code=2` 频繁出现但键盘其实能用，是瞬时 grab 误报。当前版本已改为连续重试 3 次。

---

## 完全禁用某个组件

```bash
# 只停看门狗（保留剪贴板桥接）
systemctl --user disable --now deskflow-stuck-watch

# 只停剪贴板桥接
systemctl --user disable --now deskflow-clipboard-png

# 停每日重启
systemctl --user disable --now deskflow-restart.timer
```

---

## 收集诊断信息

```bash
{
  echo "=== 系统 ==="
  lsb_release -a 2>/dev/null; uname -r
  echo "XDG_SESSION_TYPE=$XDG_SESSION_TYPE  DISPLAY=$DISPLAY  XAUTHORITY=$XAUTHORITY"
  echo
  echo "=== Deskflow ==="
  ps -eo pid,args | grep -E "deskflow" | grep -v grep
  flatpak list 2>/dev/null | grep -i deskflow
  echo
  echo "=== 服务 ==="
  systemctl --user is-active deskflow-stuck-watch deskflow-clipboard-png deskflow-restart.timer
  echo
  echo "=== 体检 ==="
  ~/.local/bin/deskflow-input-doctor
  echo
  echo "=== 剪贴板 ==="
  xclip -o -selection clipboard -t TARGETS 2>&1
  echo
  echo "=== 日志 ==="
  tail -30 ~/.local/share/deskflow-stuck/watch.log
  tail -10 ~/.local/share/deskflow-clipboard-png.log
} > /tmp/deskflow-diag.txt 2>&1
echo "已保存到 /tmp/deskflow-diag.txt"
```

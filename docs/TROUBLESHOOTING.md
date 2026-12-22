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

---

## Ctrl 卡住

```bash
deskflow-unstick              # 释放所有卡住的修饰键
deskflow-unstick --all        # 释放当前按下的所有键
deskflow-unstick --check      # 只检测，rc=1 表示有卡键
```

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

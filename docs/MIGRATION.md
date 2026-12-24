# 换电脑后的迁移清单

从旧机器迁到新机器时，按这个顺序做。

---

## 1. 新机器前置条件

```bash
# 确认是 X11 会话（Wayland 不需要本方案）
echo $XDG_SESSION_TYPE          # 期望 x11

# 确认依赖
python3 -V                      # 3.6+
ldconfig -p | grep -E "libX11|libXtst"

# 缺的话
sudo apt install python3 libx11-6 libxtst6 xclip
```

---

## 2. 克隆并安装

```bash
git clone https://github.com/xiangshuijiao/deskflow-x11-fixes.git ~/deskflow-x11-fixes
cd ~/deskflow-x11-fixes
./install.sh --dry-run
./install.sh
```

---

## 3. 修正 XAUTHORITY 路径（如果不同）

```bash
echo $XAUTHORITY
```

如果不是 `/run/user/<uid>/gdm/Xauthority`，改两个单元文件：

```bash
sed -i "s|%t/gdm/Xauthority|$XAUTHORITY|" \
  ~/.config/systemd/user/deskflow-stuck-watch.service \
  ~/.config/systemd/user/deskflow-clipboard-png.service
systemctl --user daemon-reload
systemctl --user restart deskflow-stuck-watch deskflow-clipboard-png
```

---

## 4. 迁移 Deskflow 配置

### 4a. 从旧机器导出

```bash
# Flatpak 版
cp ~/.var/app/org.deskflow.deskflow/config/Deskflow/Deskflow.conf /tmp/Deskflow.conf.old

# 或 deb / AppImage 版
cp ~/.config/Deskflow/Deskflow.conf /tmp/Deskflow.conf.old
```

### 4b. 在新机器上合并

**不要直接覆盖** —— 里面的 `computerName`、`interface`、`remoteHost` 都是旧机器的值。

需要改的只有这几项：

```ini
[core]
computerName=<新机器的 hostname>
interface=<新机器的局域网 IP>
enableExitCommand=true
exitCommand=/home/<新用户名>/.local/bin/deskflow-unstick --quiet --tag exit-hook

[client]
remoteHost=<Windows 服务端的 IP>

[server]
clipboardSize=16          # 建议 16-32，不要超过 100
```

其余（`screens\*`、`[computer_*]` 的 modifier 映射等）可以照抄。

### 4c. 确认路径

```bash
# Flatpak
ls ~/.var/app/org.deskflow.deskflow/config/Deskflow/Deskflow.conf

# deb / AppImage
ls ~/.config/Deskflow/Deskflow.conf
```

---

## 5. 验证

```bash
# 输入通道
~/.local/bin/deskflow-input-doctor --check ; echo "rc=$?"     # 期望 0
~/.local/bin/deskflow-unstick --check      ; echo "rc=$?"     # 期望 0

# 服务
systemctl --user is-active deskflow-stuck-watch deskflow-clipboard-png deskflow-restart.timer

# 剪贴板桥接（先复制一张图，再跑）
xclip -o -selection clipboard -t TARGETS | grep image/png     # 期望有输出

# dfguard 是否注入成功（重启 Deskflow 后）
flatpak override --user --show org.deskflow.deskflow | grep LD_PRELOAD
tail -5 ~/.local/share/dfguard.log                            # 期望有 loaded / resolved
```

---

## 6. Windows 服务端

**不需要安装任何补丁脚本**——`dfguard` 是纯客户端方案，Windows 端保持
原版即可。

如果 Windows 端也要重装：

1. 下载 Deskflow **1.27.0** 或更新（1.26.0 有 4 个 modifier bug 未修）
2. 便携版解压后，`settings/Deskflow.conf` 存在即进入便携模式（与目录名无关）
3. 设置里：
   - 勾选「启用剪贴板共享」
   - 「限制为」设 **16–32MB**（不要 100MB+）
   - 勾选「不获取前台窗口焦点（仅限 Windows）」
4. 可选：跑 `windows/deskflow-server-diagnose.ps1 -Action Check` 体检

> `windows/deskflow-server-unstick.ps1` 已弃用，仅作参考保留。

---

## 7. 旧机器清理（可选）

```bash
cd ~/deskflow-x11-fixes
./install.sh --uninstall
rm -rf ~/deskflow-x11-fixes
```

日志保留在 `~/.local/share/deskflow-*`，确认不需要后再删。

---

## 常见迁移问题

| 现象 | 原因 | 处理 |
|---|---|---|
| 服务 `cannot open X display` | `XAUTHORITY` 路径不同 | 见第 3 步 |
| 剪贴板桥接不工作 | 新机器是 Wayland | 本方案不适用，Wayland 原生支持 PNG |
| `deskflow-input-doctor` 报 rc=4 | 连不上 X | 检查 `DISPLAY` 和 `XAUTHORITY` |
| Deskflow 连不上服务端 | `remoteHost` / `interface` 还是旧值 | 见第 4b 步 |
| 退出钩子不生效 | `exitCommand` 路径里的用户名没改 | 改成新机器的 `$HOME` |

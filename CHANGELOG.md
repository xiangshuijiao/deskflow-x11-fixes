# 变更记录

## 2026-12-22

### 新增：剪贴板 PNG 桥接

- `bin/deskflow-clipboard-png` — 修复 Windows → Ubuntu 图片粘贴失败
- `systemd/deskflow-clipboard-png.service`
- 纯 ctypes 原生 X11 实现，无 GTK 主循环依赖，支持 INCR 大图
- 原样透传 `image/bmp`，避免 24bpp→32bpp 膨胀顶过服务端上限

### 修复：看门狗误报

- `bin/deskflow-input-doctor` — `XGrabKeyboard` 探测改为连续重试 3 次
  - 原因：菜单弹出、拖放、截图工具、GTK 剪贴板操作都会短暂持有 active grab，
    单次探测极易误报 `code=2`（键盘被 grab），导致反复弹窗
- `bin/deskflow-stuck-watch` — 通知加 60 秒冷却，同一故障不连续弹窗
- `bin/deskflow-stuck-watch` — `FOCUS-BAD` 只对 `override_redirect=1` 的真 hider 报警
  - 原因：fcitx 等正常应用的 1×1 InputOnly 辅助窗口 `override_redirect=0`，
    焦点落在上面时按键仍会传播给父窗口，不应判为故障

### 改进：可移植性

- systemd 单元用 `%t` 代替硬编码的 `/run/user/1000`
- `install.sh` 支持 `--dry-run` / `--uninstall`，幂等可重复执行

---

## 2026-12-21

### 新增：输入通道体检

- `bin/deskflow-input-doctor` — 四类故障区分
  - A 修饰键卡住（rc=1）
  - B 键盘被 grab（rc=2）
  - C 焦点错位（rc=3）
  - 健康（rc=0）
  - 无法连 X（rc=4）
- `--fix` 对 A/C 做急救

### 新增：看门狗

- `bin/deskflow-stuck-watch` — 修饰键按住 ≥10s 且无鼠标操作 → 自动释放
- 集成 doctor：每 10s 体检，连续 3 次异常 → 自动 `--fix`
- 安全闸门：本机无输入活动时不动手（避免与 Deskflow 正常切屏抢焦点）
- 退避：短时间内反复修复时逐步拉长冷却

### 新增：应急释放

- `bin/deskflow-unstick` — 直接向 X server 发 key-release
- 参数 `--all` / `--check` / `--quiet` / `--tag`

### 新增：每日重启

- `bin/deskflow-restart` + `systemd/deskflow-restart.{service,timer}`
- 每天 04:00 重启 Deskflow，清理长期运行累积的错误

### 新增：Windows 服务端体检

- `windows/deskflow-server-diagnose.ps1`
- `-Action Check|Enable|Verbose|Report`

### 配置

- Deskflow 退出钩子：`enableExitCommand=true` + `exitCommand=.../deskflow-unstick --quiet --tag exit-hook`
  - 选 exit 而非 enter：enter 钩子会在"按住 Ctrl 跨屏"时打断操作

---

## 根因定位过程

| 日期 | 发现 |
|---|---|
| 12-21 | `KeyState::updateKeyState()` 把 X 残留按键写入 `m_keys` 但 `m_syntheticKeys` 保持 0；`fakeAllKeysUp()` 只释放 synthetic 键 → 解释"重启 client 无效" |
| 12-21 | `fakeKeyUp()` 在 `m_serverKeys[serverID]==0` 时静默返回 false 丢 key-up |
| 12-21 | X11 `clearStaleModifiers()` 空实现 |
| 12-21 | 用户报告"10s 释放未生效，依旧无法打字" → 发现是**另一个**故障：焦点被 Deskflow hider 污染 |
| 12-21 | 定位 `XWindowsComputer::leave()` 第 312-317 行保存焦点后交给 hider；`enter()` 第 234-237 行无条件恢复 |
| 12-21 | 确认 `Computer::leave()` 对 `!m_entered` 只 `LOG_WARN` 不 return → 允许二次 leave → `m_lastFocus` 被污染成 hider |
| 12-22 | 定位剪贴板问题：X11 只注册 `XWindowsClipboardBMPConverter`，只暴露 `image/bmp`；Electron 系应用只读 `image/png` |
| 12-22 | 发现看门狗 `INPUT-UNHEALTHY code=2` 是瞬时 grab 误报 |

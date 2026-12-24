# 变更记录

## 2026-12-24（dfguard：纯客户端根治）

### 新增：`dfguard` —— 不动 Windows 的根治方案

**背景**：用户明确要求"修复方案全部都在本机实现"。上一轮的
`windows/deskflow-server-unstick.ps1` 需要改动 Windows 并配计划任务，
不符合要求。

**方案**：`dfguard.so` 通过 `LD_PRELOAD` 注入 Deskflow 客户端进程，
拦截 `XTestFakeKeyEvent`（唯一按键注入点）和 `XNextEvent`（消息边界）。

**判据：批次边界，不是时间**

污染时 `KeyMap::keysForModifierState()` 为满足过期 mask，会在**同一批次**
内连续注入 `Ctrl-down` + `字母-down`（`KeyState::fakeKeys()` 无 sleep，
实测间隔 4–12µs）。真实 Ctrl+C 的 Ctrl-down 和 c-down 来自两条独立消息，
中间必然经过一次 `XNextEvent` 返回。

> 被 guard 的修饰键 down，若在下一次 `XNextEvent` 返回前就跟着非修饰键
> down，一定是 synthetic 的。

修饰键 down 先挂起：同批次出现非修饰键 down → 丢弃；同批次出现该修饰键
up → 丢弃这一对；批次结束 → 补发；挂起超 `DFGUARD_BATCH_US`（默认 100ms）
→ 补发。

**为什么不用时间阈值**：初版用 3000µs 阈值。实测批次内间隔只有 4–12µs，
余量很大，但真实 Ctrl+C 的两条消息若因网络抖动被合并处理，间隔可能小于
3ms，会误判。批次边界判据没有这个风险。

**实测验证**（真实 X server，`t4.c` 模拟 Deskflow 批次结构 + 阻塞式
`XNextEvent`）：

| 用例 | 无 guard | 有 guard |
|---|---|---|
| 污染 `Ctrl↓ f↓ f↑ Ctrl↑` 同批次 | `f` 带 `state=0x4` ❌ | `f` 带 `state=0x0` ✅ |
| 真实 Ctrl+C（跨批次） | `c` 带 `state=0x4` ✅ | `c` 带 `state=0x4` ✅ |
| 污染 `Ctrl↓ Ctrl↑` 同批次 | 一对多余事件 ❌ | 无事件 ✅ |
| 真实长按 Ctrl 连打 3 键 | 全部 `state=0x4` ✅ | 全部 `state=0x4` ✅ |

**实现要点**：

- 只依赖 libc/libdl；Xlib 入口用 `dlsym` 解析，可注入任意 Flatpak runtime
- `pthread_once` + `pthread_mutex` 保证线程安全（`XInitThreads()` 已调用）
- `XGetModifierMapping` 构建 keycode → modifier index 表，排除 Lock(Caps)
  和 Mod2(Num)（toggle 而非 held modifier），失败时用硬编码 fallback
- `__attribute__((constructor))` 加载时立即写日志，便于确认 preload 生效
- 两个符号在 `/app/bin/deskflow-core` 里都是 `U`（PLT 调用），已用
  `nm -D` 确认可拦截

**持久化**：

```bash
flatpak override --user \
  --env=LD_PRELOAD=$HOME/.local/lib/dfguard/dfguard.so \
  --env=DFGUARD_LOG=$HOME/.local/share/dfguard.log \
  org.deskflow.deskflow
```

**回滚**：`flatpak override --user --unset-env=LD_PRELOAD org.deskflow.deskflow`

### 变更：Windows 脚本降级为参考

`windows/deskflow-server-unstick.ps1` 原理正确（`MSWindowsHook.cpp:46`
的 `g_isPrimary` 恒为 TRUE，注入一定被处理），但需要改动 Windows。
已被 `dfguard` 取代，保留仅作参考。

### 变更：`install.sh` 增加 dfguard 编译与注入

自动 `make -C dfguard install` + `flatpak override --user --env=LD_PRELOAD=...`，
`--uninstall` 时自动 `--unset-env` 并删除 `~/.local/lib/dfguard`。

---

## 2026-12-23（补丁 2）

### 修复：`-Watch` 模式永远无法触发

**现象**：手动跑一次输出 `OK: 修饰键已重同步 (before: (none), after: (none))`，
即使故障正在发生，`before` 也永远是 `(none)`。

**根因**：脚本用 `GetAsyncKeyState(VK_CONTROL)` 判断"Ctrl 是否卡住"。
但 `GetAsyncKeyState` 读的是 **Windows 内核的真实键盘状态**，而这个故障
的根因是 **Deskflow 自己的影子状态**（`g_keyState` / `m_keys`）。
Ctrl 物理上早就松开了，所以它永远返回 up。

**修复**：`-Watch` 改为**空闲时无条件重同步**。

- 用 `GetLastInputInfo` 判断用户已空闲 `-IdleSeconds` 秒（默认 3）
- 重同步是幂等的、无副作用的（注入一对 down/up，Deskflow 立刻全量重同步），
  健康时跑也无害
- `before` / `after` 仍记录，但只作参考——它们反映内核状态，不是 Deskflow
  的影子状态

**手动执行仍然有效**：`Invoke-Resync` 注入的 Ctrl down 会触发
`keyboardGetState()` 里的 `GetAsyncKeyState()` 全量重同步，影子状态被纠正。
只是"检测"这一步做不到。

---

## 2026-12-23（补丁）

### 修复：`deskflow-server-unstick.ps1` 在 Windows PowerShell 5.1 下解析失败

**报错**：

```
所在位置 ...\deskflow-server-unstick.ps1:160 字符: 1
+ }
+ ~
表达式或语句中包含意外的标记"}"
赋值表达式无效。赋值运算符输入必须是能够接受赋值的对象
```

**根因**：文件没有 UTF-8 BOM。PowerShell 5.1 对无 BOM 文件按系统 ANSI
代码页解码（中文 Windows 是 GBK），中文注释变成乱码后破坏了语法解析，
解析器把 `$ModifierVKs = [ordered]@{` 之后的内容全部误判。

**同时修掉的 3 个兼容性缺陷**：

1. **PowerShell 值类型赋值陷阱** — `$input.u.ki.wVk = ...` 这类写法
   在 PowerShell 里是给**副本**赋值，原结构体不变，`SendInput` 会收到
   全零的 `INPUT`。已把全部 SendInput 逻辑移入 C#。
2. **`$input` 是 PowerShell 自动变量** — 已改名为 `$item`。
3. **`Add-Type -MemberDefinition` 不支持 `using` 指令** — 已把
   `System.Runtime.InteropServices.*` 全部写成完全限定名。

**另外**：交互式运行时不再调用 `exit`，否则会直接关掉用户的终端窗口。
计划任务 / 管道调用（stdin 被重定向）时才设置退出码。

**文件格式**：UTF-8 with BOM + CRLF。

---

## 2026-12-23

### 新增：Windows 服务端修饰键重同步（根治"每个字母都变成 Ctrl+字母"）

- `windows/deskflow-server-unstick.ps1` — 用 `SendInput` 注入 Ctrl down/up，
  强制 `MSWindowsHook::keyboardGetState()` 触发 `GetAsyncKeyState()` 全量重同步
- 支持 `-Watch` 常驻监控、`-Force` 跳过检测、`-Quiet` 静默
- 根因：`keyboardGetState()` 只在按键**按下**时全量重同步，抬起时只清当前键。
  Ctrl 的 key-up 一旦被吞（切电脑 / UAC / 锁屏 / RDP / 全屏游戏），
  `g_keyState[VK_CONTROL]` 永久残留 `0x80`，服务端下发的每个按键事件都带
  `KeyModifierControl`，客户端按 mask 主动按下 Ctrl

### 新增：`deskflow-unstick --force` 重同步模式

- 旧逻辑只发 key-up，实测**完全无效**：X 会丢弃冗余 key-up，
  应用永远收不到 KeyRelease
- 新逻辑发 down→up 序列，强制应用收到一对完整事件
- 默认跳过 Shift（`--force-all` 才包含），避免打断正在进行的选区
- 实测：旧逻辑应用收到 `[]`，新逻辑收到 `[Press, Release]` 并恢复正常

### 新增：`deskflow-input-doctor` E 类故障检测

- 第五类：X 层完全干净，但注入的按键事件仍带修饰位
- 用 XI2 抓包（`xinput test-xi2 --root`）读 `effective` 修饰位
- 退出码 `5`
- **opt-in**（`--probe-events`）：探测会往焦点窗口注入真实的 `f`，有副作用
- 注意：`xinput` 在管道下是块缓冲，必须 `stdbuf -oL`

### 新增：`deskflow-stuck-watch` 被动事件修饰位守护

- `EventModifierWatcher` 旁路监听 XI2，零副作用
- 连续 3 次"事件带修饰位但 X 层干净"→ 自动 `--force` 缓解
- 必须被动：主动探测会污染用户输入，且 `XGrabKeyboard` 挡不住 XTest 注入（已实测）

### 修复：剪贴板桥接拖死 Deskflow 事件循环

- `bin/deskflow-clipboard-png` 加指数退避（1s → 2s → 4s → 8s → 16s → 30s）
- 相同错误消息 10 秒内只记一次
- 原因：Deskflow 的 `XWindowsClipboard` 只有 0.25s 超时
  （`XWindowsClipboard.cpp:1222`，源码注释 `FIXME -- is this too short?`），
  桥接无退避重试导致每秒约 20 次失败、五分钟 7311 条日志，
  反复阻塞 Deskflow 事件循环，XTest 注入的按键因此丢失
- 本机无物理键盘，所有按键都靠 XTest 注入，事件循环一卡就"打不了字"

### 新增：`core/enterCommand` 自动重同步

- `docs/deskflow.conf.example` 增加 `enableEnterCommand` / `enterCommand`
- 每次鼠标进入本机自动跑 `deskflow-unstick --force`
- `Computer::enter()`（`Computer.cpp:132-160`）在 `enterSecondary()` 之后执行

---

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

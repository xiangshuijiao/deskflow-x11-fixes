#!/usr/bin/env bash
#
# install.sh — 一键部署 Deskflow X11 修复方案
#
# 用法：
#   ./install.sh              # 安装并启用全部服务
#   ./install.sh --dry-run    # 只打印将要做什么
#   ./install.sh --uninstall  # 卸载（保留日志）
#
# 幂等：可重复执行，已存在的文件会被覆盖，服务会被重启。
#
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="${HOME}/.local/bin"
UNIT_DIR="${HOME}/.config/systemd/user"
DATA_DIR="${HOME}/.local/share"
DFGUARD_DIR="${HOME}/.local/lib/dfguard"
FLATPAK_APP="org.deskflow.deskflow"

DRY_RUN=0
UNINSTALL=0
for arg in "$@"; do
    case "$arg" in
        --dry-run)   DRY_RUN=1 ;;
        --uninstall) UNINSTALL=1 ;;
        -h|--help)   sed -n '2,12p' "$0"; exit 0 ;;
        *) echo "未知参数: $arg" >&2; exit 2 ;;
    esac
done

run() {
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "  [dry-run] $*"
    else
        "$@"
    fi
}

say() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }

# ---------------------------------------------------------------- 卸载
if [ "$UNINSTALL" -eq 1 ]; then
    say "停止并禁用服务"
    for unit in deskflow-stuck-watch deskflow-clipboard-png; do
        run systemctl --user disable --now "${unit}.service" 2>/dev/null || true
    done
    run systemctl --user disable --now deskflow-restart.timer 2>/dev/null || true

    say "删除单元文件"
    for f in deskflow-stuck-watch.service deskflow-clipboard-png.service \
             deskflow-restart.service deskflow-restart.timer; do
        run rm -f "${UNIT_DIR}/${f}"
    done
    run systemctl --user daemon-reload

    say "删除脚本"
    for f in deskflow-unstick deskflow-stuck-watch deskflow-input-doctor \
             deskflow-clipboard-png deskflow-restart; do
        run rm -f "${BIN_DIR}/${f}"
    done

    say "移除 dfguard 注入"
    if command -v flatpak >/dev/null 2>&1; then
        for v in LD_PRELOAD DFGUARD_LOG DFGUARD_DEBUG DFGUARD_GUARD_MODS DFGUARD_BATCH_US; do
            run flatpak override --user --unset-env="$v" "${FLATPAK_APP}" 2>/dev/null || true
        done
        # flatpak 的 --unset-env 会留下空的 [Environment] 条目。若 override 里
        # 只剩我们这几个变量，直接 reset 掉，避免污染用户的 override 文件。
        if [ "$DRY_RUN" -eq 0 ]; then
            ov="${HOME}/.local/share/flatpak/overrides/${FLATPAK_APP}"
            if [ -f "$ov" ]; then
                leftover=$(grep -vE '^\s*$|^\[|^(LD_PRELOAD|DFGUARD_[A-Z_]+)=$|^unset-environment=(LD_PRELOAD|DFGUARD_[A-Z_]+)(;(LD_PRELOAD|DFGUARD_[A-Z_]+))*;?$' "$ov" || true)
                if [ -z "$leftover" ]; then
                    flatpak override --user --reset "${FLATPAK_APP}" 2>/dev/null || true
                    echo "  override 已完全重置（无其他自定义项）"
                else
                    echo "  override 保留了其他自定义项，未重置"
                fi
            fi
        fi
    fi
    run rm -rf "${DFGUARD_DIR}"

    say "完成（日志保留在 ${DATA_DIR}/deskflow-*）"
    exit 0
fi

# ---------------------------------------------------------------- 前置检查
say "检查环境"
if [ "${XDG_SESSION_TYPE:-}" != "x11" ] && [ "${XDG_SESSION_TYPE:-}" != "" ]; then
    echo "警告: 当前会话类型是 ${XDG_SESSION_TYPE}，本方案只适用于 X11。" >&2
    echo "      Wayland 下 Deskflow 走 PortalClipboard，不需要这些修复。" >&2
fi
if ! command -v python3 >/dev/null 2>&1; then
    echo "错误: 需要 python3" >&2
    exit 1
fi
if ! python3 -c "import ctypes.util; ctypes.util.find_library('X11')" >/dev/null 2>&1; then
    echo "错误: 找不到 libX11。请安装: sudo apt install libx11-6 libxtst6" >&2
    exit 1
fi
echo "  python3: $(python3 -V 2>&1)"
echo "  DISPLAY: ${DISPLAY:-<未设置>}"

# ---------------------------------------------------------------- 安装脚本
say "安装脚本到 ${BIN_DIR}"
run mkdir -p "$BIN_DIR"
for f in deskflow-unstick deskflow-stuck-watch deskflow-input-doctor \
         deskflow-clipboard-png deskflow-restart; do
    run install -m 755 "${REPO_DIR}/bin/${f}" "${BIN_DIR}/${f}"
    echo "  ${f}"
done

# ---------------------------------------------------------------- 编译 dfguard
say "编译 dfguard（纯客户端修饰键守卫）"
if ! command -v gcc >/dev/null 2>&1; then
    echo "  跳过: 找不到 gcc。请安装 build-essential 后重跑，或手动执行 make -C dfguard install" >&2
else
    run mkdir -p "${DFGUARD_DIR}"
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "  [dry-run] make -C ${REPO_DIR}/dfguard install"
    else
        make -C "${REPO_DIR}/dfguard" install LIBDIR="${DFGUARD_DIR}" 2>&1 | sed 's/^/  /'
    fi
fi

# ---------------------------------------------------------------- 注入 dfguard
say "把 dfguard 注入 Flatpak 版 Deskflow"
if ! command -v flatpak >/dev/null 2>&1; then
    echo "  跳过: 没有 flatpak。非 Flatpak 版请自行 export LD_PRELOAD=${DFGUARD_DIR}/dfguard.so" >&2
elif ! flatpak info "${FLATPAK_APP}" >/dev/null 2>&1; then
    echo "  跳过: 未安装 ${FLATPAK_APP}" >&2
else
    run flatpak override --user \
        --env=LD_PRELOAD="${DFGUARD_DIR}/dfguard.so" \
        --env=DFGUARD_LOG="${DATA_DIR}/dfguard.log" \
        "${FLATPAK_APP}"
    echo "  LD_PRELOAD=${DFGUARD_DIR}/dfguard.so"
    echo "  DFGUARD_LOG=${DATA_DIR}/dfguard.log"
    echo "  重启 Deskflow 后生效"
fi

# ---------------------------------------------------------------- 安装单元
say "安装 systemd 用户单元到 ${UNIT_DIR}"
run mkdir -p "$UNIT_DIR"
for f in deskflow-stuck-watch.service deskflow-clipboard-png.service \
         deskflow-restart.service deskflow-restart.timer; do
    run install -m 644 "${REPO_DIR}/systemd/${f}" "${UNIT_DIR}/${f}"
    echo "  ${f}"
done

# ---------------------------------------------------------------- 修正 XAUTHORITY
# 单元文件里默认用 %t/gdm/Xauthority（%t = /run/user/<uid>）。
# 若当前会话的 XAUTHORITY 不同，自动改写，避免服务起不来。
if [ -n "${XAUTHORITY:-}" ] && [ "${XAUTHORITY}" != "%t/gdm/Xauthority" ]; then
    case "${XAUTHORITY}" in
        /run/user/*)  # 可被 %t 表达，保持可移植
            want="%t/${XAUTHORITY#/run/user/$(id -u)/}" ;;
        *)
            want="${XAUTHORITY}" ;;
    esac
    if [ "$DRY_RUN" -eq 0 ]; then
        for f in deskflow-stuck-watch.service deskflow-clipboard-png.service; do
            sed -i "s|^Environment=XAUTHORITY=.*|Environment=XAUTHORITY=${want}|" \
                "${UNIT_DIR}/${f}"
        done
        echo "  XAUTHORITY 已设为 ${want}"
    else
        echo "  [dry-run] 将把 XAUTHORITY 设为 ${want}"
    fi
fi

# ---------------------------------------------------------------- 启用服务
say "启用并启动服务"
run systemctl --user daemon-reload
run systemctl --user enable --now deskflow-stuck-watch.service
run systemctl --user enable --now deskflow-clipboard-png.service
run systemctl --user enable --now deskflow-restart.timer

if [ "$DRY_RUN" -eq 0 ]; then
    sleep 2
    say "运行状态"
    systemctl --user is-active deskflow-stuck-watch.service deskflow-clipboard-png.service \
        | paste -d' ' - - | awk '{printf "  stuck-watch=%s clipboard-png=%s\n", $1, $2}'
    systemctl --user is-active deskflow-restart.timer | awk '{printf "  restart-timer=%s\n", $1}'
fi

# ---------------------------------------------------------------- 配置提示
say "还需要手动完成的两步"
cat <<EOF
  1) Deskflow 进入 / 退出钩子（兜底：重同步 / 释放修饰键）
     在 Deskflow GUI 里：编辑 → 首选项 → 高级
       勾选「启用进入命令」，命令填：
         ${BIN_DIR}/deskflow-unstick --force --quiet --tag enter-hook
       勾选「启用退出命令」，命令填：
         ${BIN_DIR}/deskflow-unstick --quiet --tag exit-hook
     或直接改配置文件（路径见 docs/deskflow.conf.example）：
       [core]
       enableEnterCommand=true
       enableExitCommand=true
       enterCommand=${BIN_DIR}/deskflow-unstick --force --quiet --tag enter-hook
       exitCommand=${BIN_DIR}/deskflow-unstick --quiet --tag exit-hook

  2) 服务端剪贴板上限
     不要设成 100MB 以上（上游 issue #10514：大图会让服务端停止接受连接）。
     建议 16–32MB。

  验证：
     ${BIN_DIR}/deskflow-input-doctor --check ; echo "rc=\$?"   # 期望 rc=0
     ${BIN_DIR}/deskflow-unstick --check      ; echo "rc=\$?"   # 期望 rc=0
     xclip -o -selection clipboard -t TARGETS                    # 图片时应有 image/png
     tail -f ${DATA_DIR}/dfguard.log                             # dfguard 决策日志
EOF

say "安装完成"

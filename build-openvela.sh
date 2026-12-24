#!/usr/bin/env bash
#
# build-openvela.sh — openvelaAgent (apps/frameworks/agent) 一键安装与编译脚本
#
# 依据文档:
#   - docs/zh-cn/quickstart/openvela_ubuntu_quick_start.md (openvela 环境搭建/源码下载/编译)
#   - apps/frameworks/agent/README.md                      (openvelaAgent 启用/编译/Linux 独立编译)
#
# 用法:
#   ./build-openvela.sh <命令>
#
# 命令:
#   all         下载源码 → 软链接 openvelaAgent → 编译固件 (完整流程)
#   download    安装依赖并下载 openvela 基础源码 (repo init + sync)
#   link        把 apps/frameworks/agent 指向 openvelaAgent 软链接 (改代码即时生效)
#   enable      自动写入/修正 openvelaAgent 所需板级配置 (幂等, 非交互)
#   menuconfig  打开 menuconfig 手动调整配置
#   build       编译 openvela 固件 (自动先执行 link + enable)
#   emulator    启动 Vela Emulator 运行编译产物
#   linux       Linux 独立编译 agent_main (无需完整 openvela 源码)
#   help        显示帮助
#
# 环境变量 (均有默认值):
#   OPENVELA_DIR       openvela 源码目录          (默认: <脚本所在目录>/openvela)
#   AGENT_SOURCE       openvelaAgent 源码目录     (默认: <脚本所在目录>/openvelaAgent)
#   OPENVELA_SOURCE    基础源码平台 github|gitee|gitcode (默认: github)
#   OPENVELA_PROTO     传输协议 ssh|https         (默认: https)
#   AGENT_CONFIG       板级配置名                 (默认: goldfish-arm64-v8a-ap)
#   AGENT_JOBS         编译并行数                 (默认: nproc)
#   AGENT_BUILD_TYPE   Linux 独立编译类型         (默认: Release)
#   AGENT_CMAKE_EXTRA  Linux 独立编译附加参数, 如
#                      "-DAGENT_MAIN_SANITIZE=ON"
#
# 示例:
#   ./build-openvela.sh all                                    # 完整流程
#   OPENVELA_SOURCE=gitee ./build-openvela.sh download         # 从 Gitee 拉基础源码
#   ./build-openvela.sh link                                   # 建立软链接 (build 会自动执行)
#   ./build-openvela.sh build                                  # 只编译
#   ./build-openvela.sh emulator                               # 跑模拟器
#   ./build-openvela.sh linux                                  # Linux 独立编译
#   AGENT_CMAKE_EXTRA="-DAGENT_MAIN_SANITIZE=ON" \
#       ./build-openvela.sh linux                              # 独立编译(开 ASan+UBSan)
#
# 说明:
#   openvelaAgent 不在 openvela 的 repo manifest 里, 由本脚本的 link 命令以
#   软链接方式放置到 apps/frameworks/agent。树内依赖 (apps/netutils/cjson、
#   apps/crypto/mbedtls) 由 manifest 管理, 板级 defconfig 需开启
#   CONFIG_AGENT_MAIN 及其依赖 (enable 命令自动追加)。
#

set -euo pipefail

# ── 全局配置 ─────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

OPENVELA_DIR="${OPENVELA_DIR:-${SCRIPT_DIR}/openvela}"
AGENT_SOURCE="${AGENT_SOURCE:-${SCRIPT_DIR}/openvelaAgent}"
AGENT_TARGET_DIR="${OPENVELA_DIR}/apps/frameworks/agent"

OPENVELA_SOURCE="${OPENVELA_SOURCE:-github}"
OPENVELA_PROTO="${OPENVELA_PROTO:-https}"
AGENT_CONFIG="${AGENT_CONFIG:-goldfish-arm64-v8a-ap}"
AGENT_JOBS="${AGENT_JOBS:-$(nproc 2>/dev/null || echo 4)}"
AGENT_BUILD_TYPE="${AGENT_BUILD_TYPE:-Release}"
AGENT_CMAKE_EXTRA="${AGENT_CMAKE_EXTRA:-}"

BOARD_CONFIG_PATH="vendor/openvela/boards/vela/configs/${AGENT_CONFIG}"

# openvelaAgent 需要的板级 Kconfig (enable 命令幂等写入 defconfig):
#   AGENT_MAIN 依赖 LLM_ROUTE 与 PROTO_ADAPTER_CLIENT/SERVER (Kconfig 不自动
#   拉齐依赖, 需显式打开); PROTO_ADAPTER_* 包在 if PROTO_ADAPTER 块内, 父开关
#   PROTO_ADAPTER 也要打开。SYSTEM_POPEN 供 run_shell 工具使用。
#   CJSON/MBEDTLS/OPENSSL_WRAPPER 在 goldfish 板级默认已开启。
#
#   MQ_MAXMSGSIZE   默认 32, 而 appfunction 服务用 4096 字节消息创建 mqueue,
#                   超限触发内核断言 (mq_msgqalloc.c:76) 杀死整个任务组。
#   WORKER_STACKSIZE 默认 8K, TLS 握手中 mbedTLS AES 密钥调度表 (~4KB 局部
#                   变量) 会写穿线程栈 (KASAN 报 aes_gen_tables 越界)。
#   SYSLOG_DEVPATH  指向控制台串口, agent 的错误日志 (LLM 401 等) 才能在
#                   模拟器串口上看到。
#
# 显式关闭的 Kconfig (模拟器场景):
#   DRIVERS_IEEE80211 / WIRELESS_WAPI  模拟器无 WiFi 硬件; 且开启时 netinit
#                   自动配网只管 wlan0, 导致 eth0 无人配置 (无 IP)。
#   RAMLOG_SYSLOG   ramlog 驱动会抢占注册 SYSLOG_DEVPATH 路径, 遮蔽真串口。
#   NETINIT_NETLOCAL 置 y 会跳过 netinit_net_bringup(), eth0 不自动拉起。
AGENT_CONFIG_SET=(
    "CONFIG_AGENT_MAIN=y"
    "CONFIG_LLM_ROUTE=y"
    "CONFIG_PROTO_ADAPTER=y"
    "CONFIG_PROTO_ADAPTER_CLIENT=y"
    "CONFIG_PROTO_ADAPTER_SERVER=y"
    "CONFIG_SYSTEM_POPEN=y"
    "CONFIG_MQ_MAXMSGSIZE=4096"
    "CONFIG_LLM_ROUTE_WORKER_STACKSIZE=32768"
    'CONFIG_SYSLOG_DEVPATH="/dev/console"'
)

AGENT_CONFIG_UNSET=(
    "CONFIG_DRIVERS_IEEE80211"
    "CONFIG_WIRELESS_WAPI"
    "CONFIG_WIRELESS_WAPI_CMDTOOL"
    "CONFIG_RAMLOG_SYSLOG"
    "CONFIG_NETINIT_NETLOCAL"
)

# ── 工具函数 ─────────────────────────────────────────────────────────────────

info()  { printf '\033[1;32m[agent]\033[0m %s\n' "$*"; }
warn()  { printf '\033[1;33m[agent]\033[0m %s\n' "$*" >&2; }
die()   { printf '\033[1;31m[agent 错误]\033[0m %s\n' "$*" >&2; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

# 有 sudo 用 sudo, 没有则要求已具 root 权限
as_root() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    elif have sudo; then
        sudo "$@"
    else
        die "需要 root 权限执行: $* (请配置 sudo 或以 root 运行)"
    fi
}

manifest_url() {
    case "${OPENVELA_SOURCE}:${OPENVELA_PROTO}" in
        github:ssh)   echo "ssh://git@github.com/open-vela/manifests.git" ;;
        github:https) echo "https://github.com/open-vela/manifests.git" ;;
        gitee:ssh)    echo "ssh://git@gitee.com/open-vela/manifests.git" ;;
        gitee:https)  echo "https://gitee.com/open-vela/manifests.git" ;;
        gitcode:ssh)  echo "ssh://git@gitcode.com/open-vela/manifests.git" ;;
        gitcode:https) echo "https://gitcode.com/open-vela/manifests.git" ;;
        *) die "无效的源码平台/协议: ${OPENVELA_SOURCE}/${OPENVELA_PROTO} \
(可选 OPENVELA_SOURCE=github|gitee|gitcode, OPENVELA_PROTO=ssh|https)" ;;
    esac
}

# ── 步骤 1: 依赖安装 (对应快速入门「步骤一」) ───────────────────────────────

install_deps() {
    info "检查并安装编译依赖 (git curl cmake python3 libc++abi-dev build-essential)..."
    local missing=()
    for pkg in git curl cmake python3 libc++abi-dev build-essential; do
        dpkg -s "$pkg" >/dev/null 2>&1 || missing+=("$pkg")
    done
    if [ ${#missing[@]} -gt 0 ]; then
        as_root apt update
        as_root apt install -y "${missing[@]}"
    else
        info "基础编译依赖已齐全"
    fi

    # Git LFS: 仓库含大文件, 未配置会导致文件损坏 (见快速入门说明)
    if ! have git-lfs; then
        info "安装 Git LFS..."
        curl -s https://packagecloud.io/install/repositories/github/git-lfs/script.deb.sh \
            | as_root bash
        as_root apt-get install -y git-lfs
    fi
    if ! git lfs install >/dev/null 2>&1; then
        die "git lfs install 失败, 请手动执行后重试"
    fi
    info "Git LFS 就绪"
}

install_repo_tool() {
    if have repo; then
        info "repo 工具已安装: $(command -v repo)"
        return
    fi
    info "安装 repo 工具..."
    local tmp; tmp="$(mktemp)"
    curl -sSL "https://storage.googleapis.com/git-repo-downloads/repo" > "$tmp"
    chmod +x "$tmp"
    if [ "$(id -u)" -eq 0 ] || have sudo; then
        as_root mv "$tmp" /usr/local/bin/repo
    else
        # 无 root 权限时装到用户目录
        mkdir -p "${HOME}/.local/bin"
        mv "$tmp" "${HOME}/.local/bin/repo"
        case ":${PATH}:" in
            *":${HOME}/.local/bin:"*) ;;
            *) warn "请将 ~/.local/bin 加入 PATH 后重试" ;;
        esac
    fi
    have repo || die "repo 安装后仍不可用, 请检查 PATH"
}

# ── 步骤 2: 下载基础源码 (对应快速入门「步骤二」) ───────────────────────────

cmd_download() {
    install_deps
    install_repo_tool

    if [ -d "${OPENVELA_DIR}/.repo" ]; then
        info "检测到已有 openvela 工作区: ${OPENVELA_DIR}, 跳过 repo init"
    else
        info "初始化 openvela 工作区: ${OPENVELA_DIR}"
        info "源码平台: ${OPENVELA_SOURCE} (${OPENVELA_PROTO})"
        mkdir -p "${OPENVELA_DIR}"
        (
            cd "${OPENVELA_DIR}"
            repo init -u "$(manifest_url)" -b dev -m openvela.xml \
                --repo-url=https://mirrors.tuna.tsinghua.edu.cn/git/git-repo/ \
                --git-lfs
        )
    fi

    info "同步源码 (repo sync, 首次耗时较长, 中断后可重复执行本命令续传)..."
    (
        cd "${OPENVELA_DIR}"
        repo sync -c -j"${AGENT_JOBS}"
    )
    info "基础源码同步完成 (openvelaAgent 不在 manifest 内, build 会自动软链接放置)"
}

# ── 步骤 3: 把 openvelaAgent 软链接进构建树 ─────────────────────────────────
# apps/frameworks/agent -> AGENT_SOURCE, 改源码即时生效, 无需拷贝同步;
# build 每次都会调用, 已是软链接时直接返回。

cmd_link() {
    [ -d "${AGENT_SOURCE}" ] || die "未找到 openvelaAgent 源码: ${AGENT_SOURCE} \
(请 clone openvelaAgent 仓库到该路径, 或用 AGENT_SOURCE 环境变量指定)"
    [ -d "${OPENVELA_DIR}/apps/frameworks" ] || die "openvela 源码树不完整: 未找到 \
${OPENVELA_DIR}/apps/frameworks (先执行 download)"

    if [ -L "${AGENT_TARGET_DIR}" ]; then
        info "已经是软链接: ${AGENT_TARGET_DIR} -> $(readlink "${AGENT_TARGET_DIR}")"
        return 0
    fi

    local src
    src="$(cd "${AGENT_SOURCE}" && pwd -P)"

    if [ -e "${AGENT_TARGET_DIR}" ]; then
        local bak="/tmp/frameworks-agent-backup.$(date +%Y%m%d%H%M%S)"
        info "备份原有同步目录: ${AGENT_TARGET_DIR} -> ${bak}"
        mv "${AGENT_TARGET_DIR}" "${bak}"
    fi

    ln -s "${src}" "${AGENT_TARGET_DIR}"
    info "已创建软链接: ${AGENT_TARGET_DIR} -> ${src}"

    # 软链接不会被 frameworks/.gitignore 的 /*/ 匹配, 写本地 exclude 隐藏,
    # 避免 repo status 把它当成未跟踪文件
    local exclude="${OPENVELA_DIR}/.repo/projects/frameworks.git/info/exclude"
    if mkdir -p "$(dirname "${exclude}")" 2>/dev/null; then
        grep -qxF "/agent" "${exclude}" 2>/dev/null || echo "/agent" >> "${exclude}"
    fi

    info "完成。之后修改 openvelaAgent 源码, 构建树立即生效 (无需再同步)"
}

# ── 步骤 4: 启用 Agent 配置 (对应 agent README「menuconfig 启用」, 非交互版) ─

cmd_enable() {
    [ -d "${OPENVELA_DIR}" ] || die "openvela 目录不存在: ${OPENVELA_DIR} (先执行 download)"
    local defconfig="${OPENVELA_DIR}/${BOARD_CONFIG_PATH}/defconfig"
    [ -f "$defconfig" ] || die "defconfig 不存在: ${defconfig} (检查 AGENT_CONFIG)"

    info "板级配置: ${AGENT_CONFIG}"
    local changed=0
    local line sym tmp

    # 过滤掉某符号的全部既有行 (=取值行 与 not-set 注释行)
    drop_sym_lines() {
        local sym="$1" file="$2"
        grep -v "^${sym}=" "$file" | grep -v "^# ${sym} is not set$" > "${file}.tmp" || true
        cat "${file}.tmp" > "$file"        # 原地覆写, 保留文件权限
        rm -f "${file}.tmp"
    }

    # 写入/修正取值: 目标行已存在则跳过, 否则清掉旧值后追加
    for line in "${AGENT_CONFIG_SET[@]}"; do
        sym="${line%%=*}"
        if grep -q "^${line}\$" "$defconfig"; then
            continue
        fi
        drop_sym_lines "$sym" "$defconfig"
        printf '%s\n' "$line" >> "$defconfig"
        info "已写入 ${line}"
        changed=1
    done

    # 显式关闭: 删除取值行并写入 not-set 行
    for sym in "${AGENT_CONFIG_UNSET[@]}"; do
        if grep -q "^# ${sym} is not set\$" "$defconfig" \
           && ! grep -q "^${sym}=" "$defconfig"; then
            continue
        fi
        drop_sym_lines "$sym" "$defconfig"
        printf '# %s is not set\n' "$sym" >> "$defconfig"
        info "已关闭 ${sym}"
        changed=1
    done

    if [ "$changed" -eq 0 ]; then
        info "板级配置已就绪 (defconfig 无需修改)"
    else
        info "defconfig 已更新, 重新编译后生效 (WS/MCP/A2A 等其余项走 Kconfig 默认值)"
    fi
}

# ── 编译 / 模拟器 (对应快速入门「步骤三/四」) ───────────────────────────────

cmd_menuconfig() {
    [ -d "${OPENVELA_DIR}" ] || die "openvela 目录不存在: ${OPENVELA_DIR}"
    cd "${OPENVELA_DIR}"
    ./build.sh "${BOARD_CONFIG_PATH}/" --cmake menuconfig
}

cmd_build() {
    [ -d "${OPENVELA_DIR}" ] || die "openvela 目录不存在: ${OPENVELA_DIR} (先执行 download)"
    cmd_link
    cmd_enable
    info "编译 openvela (${AGENT_CONFIG}, -j${AGENT_JOBS})..."
    (
        cd "${OPENVELA_DIR}"
        ./build.sh "${BOARD_CONFIG_PATH}/" --cmake -j"${AGENT_JOBS}"
    )
    info "编译完成, 产物: ${OPENVELA_DIR}/cmake_out/vela_${AGENT_CONFIG}/"
    info "运行模拟器: ${SCRIPT_DIR}/$(basename "$0") emulator"
}

cmd_emulator() {
    local out="${OPENVELA_DIR}/cmake_out/vela_${AGENT_CONFIG}"
    [ -d "$out" ] || die "编译产物不存在: ${out} (先执行 build)"
    info "启动 Vela Emulator..."
    (
        cd "${OPENVELA_DIR}"
        ./emulator.sh "cmake_out/vela_${AGENT_CONFIG}" -no-window
    )
}

# ── Linux 独立编译 (对应 agent README「Linux 构建」) ─────────────────────────

cmd_linux() {
    # 优先在源仓库构建, 避免构建产物混入构建树
    local pkg=""
    if [ -d "${AGENT_SOURCE}/agent_main" ]; then
        pkg="${AGENT_SOURCE}/agent_main"
    elif [ -d "${AGENT_TARGET_DIR}/agent_main" ]; then
        pkg="${AGENT_TARGET_DIR}/agent_main"
    else
        die "未找到 agent_main (查过 ${AGENT_SOURCE} 与 ${AGENT_TARGET_DIR})"
    fi

    # 在 openvela 树内时使用树内的 cJSON / mbedTLS 3.x 源码;
    # 树外构建请通过 AGENT_CMAKE_EXTRA 传入:
    #   -DAGENT_MAIN_CJSON_DIR=<含 cJSON.c 的目录>
    #   -DAGENT_MAIN_MBEDTLS_DIR=<mbedtls 源码目录>
    local extra=()
    if [ -f "${OPENVELA_DIR}/apps/netutils/cjson/cJSON/cJSON.c" ]; then
        extra+=("-DAGENT_MAIN_CJSON_DIR=${OPENVELA_DIR}/apps/netutils/cjson/cJSON")
        extra+=("-DAGENT_MAIN_MBEDTLS_DIR=${OPENVELA_DIR}/apps/crypto/mbedtls/mbedtls")
    fi

    info "Linux 独立编译: ${pkg}"
    (
        cd "$pkg"
        # shellcheck disable=SC2086
        cmake -B build-linux -DCMAKE_BUILD_TYPE="${AGENT_BUILD_TYPE}" \
            ${extra[@]+"${extra[@]}"} ${AGENT_CMAKE_EXTRA}
        cmake --build build-linux -j"${AGENT_JOBS}"
    )
    info "编译完成: ${pkg}/build-linux/agent_main"
    info "运行: AGENT_DEVICE_MOCK=1 ${pkg}/build-linux/agent_main  (无穿戴硬件时返回模拟数据)"
    info "控制台: router_set mimo <api_key> → router_model 0 mimo-v2.6-flash → ask hi"
}

# ── 入口 ─────────────────────────────────────────────────────────────────────

cmd_all() {
    cmd_download
    cmd_build
    info "全部完成! 启动模拟器: $(basename "$0") emulator"
}

cmd_help() {
    sed -n '3,52p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

case "${1:-help}" in
    all)        cmd_all ;;
    download)   cmd_download ;;
    link)       cmd_link ;;
    enable)     cmd_enable ;;
    menuconfig) cmd_menuconfig ;;
    build)      cmd_build ;;
    emulator)   cmd_emulator ;;
    linux)      cmd_linux ;;
    help|-h|--help) cmd_help ;;
    *)          die "未知命令: $1 (执行 $(basename "$0") help 查看用法)" ;;
esac

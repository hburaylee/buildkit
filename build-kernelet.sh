#!/usr/bin/env bash

# 构建/运行 kernelet（设计文档在 ./kernelet，内核树在 ./linux，均为本目录下的真实目录）
#
# linux/ 是原生 v6.12 树；构建时由 kernelet/prototype 的
# Makefile 自动给它打 carrier-hooks 补丁（幂等），endovisor.ko 则从
# kernelet/prototype/linux/endovisor 以树外模块方式编译。
#
#   ./build-kernelet.sh download     # 拉取源码: linux + kernelet; 已存在则跳过
#   ./build-kernelet.sh              # 全量构建: 内核+endovisor.ko、镜像、host 运行时 (缺源码时自动 download)
#   ./build-kernelet.sh kernel       # 只构建内核 (bzImage + endovisor.ko)
#   ./build-kernelet.sh image        # 只构建 kernelet 镜像 (KLET_KERNEL=hello 可换 probe/mem/...)
#   ./build-kernelet.sh runtime      # 只构建 host 运行时 (holder 等)
#   ./build-kernelet.sh run [test]   # QEMU 运行测试, 默认 hello; test 可为 probe/mem-func/pie/...
#
# 串口日志在 kernelet/prototype/.build/serial-<test>.log

cd $(dirname $0)

app="kernelet"

linux_repo="https://cnb.cool/rayylee/linux"
linux_branch="release-v6.12"
kernelet_repo="https://cnb.cool/rayylee/kernelet"
kernelet_branch="main"

do_download() {
    if [ ! -d linux ]; then
        echo ">>> clone linux (分支 $linux_branch)"
        git clone --depth 1 -b "$linux_branch" "$linux_repo" linux || exit 1
    else
        echo "--- linux/ 已存在, 跳过 clone"
    fi
    if [ ! -d kernelet ]; then
        echo ">>> clone kernelet (分支 $kernelet_branch)"
        git clone --depth 1 -b "$kernelet_branch" "$kernelet_repo" kernelet || exit 1
    else
        echo "--- kernelet/ 已存在, 跳过 clone"
    fi
}

# linux / kernelet 是本目录下的真实目录, 缺失时自动拉取
[ -d linux ] && [ -d kernelet ] || do_download
linux_dir="$(pwd)/linux"
proto_dir="$(pwd)/kernelet/prototype"
endovisor_ko="$proto_dir/linux/endovisor/endovisor.ko"
jobs=$(nproc)
klet_kernel="${KLET_KERNEL:-hello}"

echo ">>> build ${app}"

# 前置检查: 原生内核树 + prototype 的补丁与树外 endovisor 源码
[ -e "$linux_dir/Makefile" ] || {
    echo "[Err] $linux_dir 不是内核源码树" >&2; exit 1; }
[ -f "$proto_dir/linux/patches/0001-carrier-hooks.patch" ] || {
    echo "[Err] 缺少 $proto_dir/linux/patches/0001-carrier-hooks.patch" >&2; exit 1; }
[ -f "$proto_dir/linux/endovisor/Makefile" ] || {
    echo "[Err] 缺少 $proto_dir/linux/endovisor/ (树外 endovisor 模块源码)" >&2; exit 1; }

do_kernel() {
    # linux 目标自动完成: 打 carrier-hooks 补丁(幂等) -> tinyconfig+config.fragment
    # -> bzImage + modules + modules_prepare; LINUX_DIR 指向共享的 ./linux 树
    make -C "$proto_dir" linux LINUX_DIR="$linux_dir" JOBS=$jobs
    # endovisor.ko: 树外模块, 无需 CONFIG_ENDOVISOR
    make -C "$proto_dir" module DIR=linux/endovisor LINUX_DIR="$linux_dir" JOBS=$jobs
    ls -l "$linux_dir/arch/x86/boot/bzImage" "$endovisor_ko"
}

do_image() {
    # 首次需要网络下载 Rust 依赖 (make crates), 之后全部离线
    make -C "$proto_dir" image KLET_KERNEL=$klet_kernel
}

do_runtime() {
    make -C "$proto_dir" runtime
}

do_run() {
    local test="${1:-hello}"
    make -C "$proto_dir" "$test" LINUX_DIR="$linux_dir" ENDOVISOR_KO="$endovisor_ko" JOBS=$jobs
}

case "$1" in
    download) do_download ;;
    kernel)  do_kernel ;;
    image)   do_image ;;
    runtime) do_runtime ;;
    run)     shift; do_run "$@" ;;
    "")      do_kernel; do_image; do_runtime ;;
    *)       echo "usage: $0 [download|kernel|image|runtime|run [test]]" >&2; exit 1 ;;
esac

exit 0

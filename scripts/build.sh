#!/usr/bin/env bash
#
# 三星 Galaxy S10 国行 SM-G9730 (beyond1q / SM8150 骁龙855)
# 4.14 内核 + SukiSU-Nova 内核级 root 编译脚本
#
# 运行环境: Ubuntu 22.04 (GitHub Actions ubuntu-22.04)
# 用法:   bash scripts/build.sh
#
# 设计要点（不要随意改动，见 README.md 的“为什么”部分）:
#   1. 必须使用高通官方 Snapdragon LLVM 10.0.6 + NDK r16b binutils，
#      换新版 clang 会导致 RKP CFP 插桩与 TZ 校验不匹配 → 开机 BRK 崩溃。
#   2. CONFIG_RKP_CFP 保持开启，其插桩脚本 scripts/rkp_cfp/instrument.py
#      是 Python 2 代码（xrange / print 语句）。scripts/link-vmlinux.sh 里
#      用的是裸 `python` 命令，所以必须让 PATH 中的 `python` 指向 python2.7。
#   3. scripts/crypto/fips_crypto_integrity.py 是 python3 代码，但它靠 shebang
#      (#!/usr/bin/env python3) 直接执行，不读 PYTHON 变量，因此不受上面的
#      python2 shim 影响，无需额外处理。
#
set -euo pipefail

# ---------------------------------------------------------------------------
# 可调参数（环境变量覆盖）
# ---------------------------------------------------------------------------
KERNEL_REPO="${KERNEL_REPO:-https://github.com/fengkeqei/android_kernel_samsung_sm8150.git}"
KERNEL_BRANCH="${KERNEL_BRANCH:-main}"
DEFCONFIG="${DEFCONFIG:-beyond1qlte_usa_single_defconfig}"

# ---------------------------------------------------------------------------
# 构建模式：分两步验证，先把变量控制到最少
#   stock  = 纯净内核，只替换 Image，不碰 SukiSU / 不开 KPROBES
#            → 用来单独确认「这套源码+工具链+RKP 能否正常开机」
#   sukisu = 纯净内核验证通过后，再叠加 SukiSU-Nova（开启 KPROBES + CONFIG_KSU）
# ---------------------------------------------------------------------------
BUILD_MODE="${BUILD_MODE:-sukisu}"
case "$BUILD_MODE" in
  stock|sukisu) ;;
  *) echo "BUILD_MODE 只能是 stock 或 sukisu，收到: $BUILD_MODE" >&2; exit 2 ;;
esac

# 编译产物是否内建 KPM (KernelPatch 模块)。默认关闭：4.14 需额外回移 set_memory.h，
# 且 KPM 会影响稳定性。需要时在 workflow 里设 ENABLE_KPM=true。
ENABLE_KPM="${ENABLE_KPM:-false}"

# SukiSU 版本：tag 或 commit，留空 = 最新 tag
KSU_VERSION="${KSU_VERSION:-}"

# 内核版本号，setup_kernel 里填充，package_ak3 使用
KVER=""
# 最终刷机包路径，package_ak3 里填充，main 结尾打印
AK3_ZIP=""

# 工作目录
WORK="${WORK:-$PWD}"
TOOLCHAIN_DIR="$WORK/toolchain"
KERNEL_DIR="$WORK/kernel"
OUT_DIR="$WORK/out"
KSU_DIR="$WORK/KernelSU"

# ---------------------------------------------------------------------------
# 工具链来源（均已验证可下载）
# ---------------------------------------------------------------------------
# 高通 Snapdragon LLVM 10.0.6，仓库内路径: llvm-arm-toolchain-ship/10.0/
LLVM_REPO="https://github.com/GoRhanHee/aarch64-android-4.9_llvm-10.0.git"
LLVM_BRANCH="toolchain"
# NDK r16b 提供 aarch64-linux-android-4.9 binutils (binutils 2.27)
NDK_URL="https://dl.google.com/android/repository/android-ndk-r16b-linux-x86_64.zip"

log() { echo -e "\n\033[1;32m[+]\033[0m $*"; }
die() { echo -e "\n\033[1;31m[!]\033[0m $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 1. 依赖安装
# ---------------------------------------------------------------------------
install_deps() {
  log "安装编译依赖"
  export DEBIAN_FRONTEND=noninteractive
  sudo apt-get update -qq
  # python2 在 ubuntu 22.04 仍可装；libncurses5 是高通 clang 的运行库依赖
  # u-boot-tools 提供 mkimage/dumpimage，AnyKernel3 重打包 Android boot.img 必需
  # 注意：不要装 python-is-python3，它会把 python 指向 py3，与 RKP CFP 的 py2 需求冲突；
  #       下面的 PY2SHIM 会在 PATH 里把 python 映射到 python2.7。
  sudo apt-get install -y -qq \
    build-essential bc bison flex libssl-dev libelf-dev \
    libncurses5 zip unzip python2 \
    cpio rsync xxd zstd lz4 device-tree-compiler u-boot-tools \
    >/dev/null
  command -v python2.7 >/dev/null || die "python2.7 未安装成功"
  command -v mkimage >/dev/null   || die "mkimage 未安装（u-boot-tools）"
  command -v dumpimage >/dev/null || die "dumpimage 未安装（u-boot-tools）"
  python2.7 -c 'import sys; print("python2:", sys.version.split()[0])'
  python3 --version
}

# ---------------------------------------------------------------------------
# 2. 获取工具链
# ---------------------------------------------------------------------------
setup_toolchain() {
  mkdir -p "$TOOLCHAIN_DIR"

  # --- Snapdragon LLVM 10.0.6 ---
  if [ ! -x "$TOOLCHAIN_DIR/llvm-arm-toolchain-ship/10.0/bin/clang" ]; then
    log "克隆 Snapdragon LLVM 10.0.6 工具链 (约 340MB)"
    git clone --depth=1 --branch "$LLVM_BRANCH" "$LLVM_REPO" "$TOOLCHAIN_DIR/llvm-tc"
    # 仓库根下有 llvm-arm-toolchain-ship/10.0/ 与 gcc/linux-x86/aarch64
    mkdir -p "$TOOLCHAIN_DIR/llvm-arm-toolchain-ship"
    mv "$TOOLCHAIN_DIR/llvm-tc/llvm-arm-toolchain-ship/10.0" \
       "$TOOLCHAIN_DIR/llvm-arm-toolchain-ship/10.0"
    rm -rf "$TOOLCHAIN_DIR/llvm-tc"
  fi
  chmod +x "$TOOLCHAIN_DIR/llvm-arm-toolchain-ship/10.0/bin/"* 2>/dev/null || true
  "$TOOLCHAIN_DIR/llvm-arm-toolchain-ship/10.0/bin/clang" --version | head -n1 \
    || die "高通 clang 无法运行（检查 libncurses5）"

  # --- NDK r16b binutils ---
  if [ ! -x "$TOOLCHAIN_DIR/ndk-r16b/android-ndk-r16b/toolchains/aarch64-linux-android-4.9/prebuilt/linux-x86_64/bin/aarch64-linux-android-ld" ]; then
    log "下载 NDK r16b (约 813MB)"
    curl -fsSL -o "$TOOLCHAIN_DIR/ndk-r16b.zip" "$NDK_URL"
    mkdir -p "$TOOLCHAIN_DIR/ndk-r16b"
    unzip -q "$TOOLCHAIN_DIR/ndk-r16b.zip" -d "$TOOLCHAIN_DIR/ndk-r16b"
    rm -f "$TOOLCHAIN_DIR/ndk-r16b.zip"
  fi
  chmod +x "$TOOLCHAIN_DIR/ndk-r16b/android-ndk-r16b/toolchains/aarch64-linux-android-4.9/prebuilt/linux-x86_64/bin/"* 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# 3. 获取内核源码
# ---------------------------------------------------------------------------
setup_kernel() {
  if [ ! -d "$KERNEL_DIR/.git" ]; then
    log "克隆内核源码 $KERNEL_REPO ($KERNEL_BRANCH)"
    git clone --depth=1 --branch "$KERNEL_BRANCH" "$KERNEL_REPO" "$KERNEL_DIR"
  fi
  cd "$KERNEL_DIR"
  # 版本号取自 Makefile（4.14.357-openela）；KVER 是全局变量，package_ak3 要用
  KVER="$(awk '/^VERSION/{v=$3}/^PATCHLEVEL/{p=$3}/^SUBLEVEL/{s=$3}END{print v"."p"."s}' Makefile)"
  log "内核版本: $KVER  (defconfig: $DEFCONFIG)"
  # 4.14 基线是硬要求：Samsung TZ/RKP 只认 4.14.190 的布局
  case "$KVER" in
    4.14.*) ;;
    *) echo "::warning::内核版本 $KVER 不是 4.14.x，RKP 可能失败" ;;
  esac
}

# ---------------------------------------------------------------------------
# 4. 集成 SukiSU-Nova
# ---------------------------------------------------------------------------
setup_sukisu() {
  if [ "$BUILD_MODE" = "stock" ]; then
    log "BUILD_MODE=stock：跳过 SukiSU 集成（纯净内核验证用）"
    return 0
  fi
  log "集成 SukiSU-Nova 内核补丁"
  if [ ! -d "$KSU_DIR/.git" ]; then
    git clone https://github.com/SukiSU-Nova/SukiSU-Nova.git "$KSU_DIR"
  fi
  cd "$KSU_DIR"
  if [ -n "$KSU_VERSION" ]; then
    git fetch --tags --depth=1 origin "$KSU_VERSION" 2>/dev/null || git fetch --tags origin
    git checkout "$KSU_VERSION" || die "SukiSU 版本 $KSU_VERSION 不存在"
  else
    # 取最新 tag；取不到就留在默认分支
    LATEST_TAG="$(git describe --abbrev=0 --tags 2>/dev/null || true)"
    if [ -n "$LATEST_TAG" ]; then
      git checkout "$LATEST_TAG" || echo "::warning::切换到 $LATEST_TAG 失败，使用默认分支"
    else
      echo "::warning::未找到 SukiSU tag，使用默认分支"
    fi
  fi
  log "SukiSU 版本: $(git describe --tags --always 2>/dev/null) ($(git rev-parse --short HEAD))"

  # 官方 setup.sh 需要 GKI_ROOT 下有 drivers/，并会 git clone。
  # 这里复刻它的等效逻辑，但用已克隆好的 $KSU_DIR（避免它去 clone 自己的镜像源）。
  cd "$KERNEL_DIR"
  [ -d drivers ] || die "找不到 drivers/ 目录"

  # 先删后建，避免重复运行时在旧软链接内部再建一层
  rm -rf drivers/kernelsu
  ln -s "$KSU_DIR/kernel" drivers/kernelsu
  grep -q 'kernelsu' drivers/Makefile \
    || printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> drivers/Makefile
  grep -q 'drivers/kernelsu/Kconfig' drivers/Kconfig \
    || sed -i '/endmenu/i\source "drivers/kernelsu/Kconfig"' drivers/Kconfig

  grep -n 'kernelsu' drivers/Makefile drivers/Kconfig || true
  [ -f drivers/kernelsu/Kconfig ] || die "SukiSU 软链接失败"
}

# ---------------------------------------------------------------------------
# 5. 配置并编译
# ---------------------------------------------------------------------------
build_kernel() {
  cd "$KERNEL_DIR"
  rm -rf "$OUT_DIR"; mkdir -p "$OUT_DIR"

  local CLANG_BIN="$TOOLCHAIN_DIR/llvm-arm-toolchain-ship/10.0/bin"
  local NDK_BIN="$TOOLCHAIN_DIR/ndk-r16b/android-ndk-r16b/toolchains/aarch64-linux-android-4.9/prebuilt/linux-x86_64/bin"

  # python -> python2.7 的 shim（RKP CFP 插桩用）
  local PY2SHIM="$TOOLCHAIN_DIR/py2bin"
  mkdir -p "$PY2SHIM"
  ln -sfn "$(command -v python2.7)" "$PY2SHIM/python"

  export ARCH=arm64
  export CROSS_COMPILE="$NDK_BIN/aarch64-linux-android-"
  export REAL_CC="$CLANG_BIN/clang"
  export CFP_CC="$CLANG_BIN/clang"
  export CLANG_TRIPLE=aarch64-linux-gnu-
  # 不设 PYTHON：RKP CFP 用裸 `python`(经 PY2SHIM→python2.7)，
  # FIPS 脚本靠自己的 shebang 找 python3。设 PYTHON 反而可能干扰内核脚本。
  export LD_LIBRARY_PATH="$TOOLCHAIN_DIR/llvm-arm-toolchain-ship/10.0/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  export PATH="$PY2SHIM:$CLANG_BIN:$NDK_BIN:$PATH"
  export KBUILD_BUILD_USER=dpi
  export KBUILD_BUILD_HOST=21DN2A11
  export KBUILD_BUILD_VERSION=2

  local JOBS
  JOBS="$(nproc)"
  log "并行编译线程: $JOBS"

  local MK_ARGS=(
    -C "$KERNEL_DIR" -j"$JOBS" "O=$OUT_DIR" "ARCH=$ARCH"
    "CROSS_COMPILE=$CROSS_COMPILE" "REAL_CC=$REAL_CC" "CFP_CC=$CFP_CC"
    "CLANG_TRIPLE=$CLANG_TRIPLE"
    "KBUILD_BUILD_USER=$KBUILD_BUILD_USER"
    "KBUILD_BUILD_HOST=$KBUILD_BUILD_HOST"
    "KBUILD_BUILD_VERSION=$KBUILD_BUILD_VERSION"
    "DTC_EXT=$KERNEL_DIR/tools/dtc" "CONFIG_BUILD_ARM64_DT_OVERLAY=y"
    "GIT_BIN=false" "CURL_BIN=false"
  )

  log "生成 defconfig: $DEFCONFIG"
  make "${MK_ARGS[@]}" "$DEFCONFIG"

  if [ "$BUILD_MODE" = "sukisu" ]; then
    log "启用 CONFIG_KSU"
    # CONFIG_KSU depends on KPROBES && EXT4_FS。
    # KPROBES 是 `bool "Kprobes"` 且没有 default y → 默认关闭，
    # 若不一并开启，olddefconfig 会把 CONFIG_KSU 静默关掉（这是最容易踩的坑）。
    "$KERNEL_DIR/scripts/config" --file "$OUT_DIR/.config" \
      -e KPROBES \
      -e EXT4_FS \
      -e KSU
    if [ "$ENABLE_KPM" = "true" ]; then
      log "启用 CONFIG_KPM"
      "$KERNEL_DIR/scripts/config" --file "$OUT_DIR/.config" -e KPM
    fi
  else
    log "BUILD_MODE=stock：不启用 CONFIG_KSU，保持内核与官方配置一致"
  fi

  # 强制重新计算依赖，保证 Kconfig 变更生效
  make "${MK_ARGS[@]}" olddefconfig

  # 校验关键配置
  # 注意：不能用 `grep ... && echo || die` 的写法——grep 成功但 echo 失败时也会误判。
  # RKP / KALLSYMS 是「能开机」的基础，两种模式都必须成立。
  local REQUIRED="CONFIG_KALLSYMS CONFIG_KALLSYMS_ALL CONFIG_RKP_CFP CONFIG_RKP_KDP"
  if [ "$BUILD_MODE" = "sukisu" ]; then
    REQUIRED="$REQUIRED CONFIG_KSU CONFIG_KPROBES CONFIG_EXT4_FS"
  fi
  for c in $REQUIRED; do
    if grep -qE "^${c}=y" "$OUT_DIR/.config"; then
      echo "  ✓ ${c}=y"
    else
      die "配置校验失败: ${c} 未启用（RKP/KALLSYMS 缺失会导致无法开机或 root 不生效）"
    fi
  done

  # stock 模式下反向校验：确认真的没把 KSU 编进去，否则「纯净验证」就没有意义了
  if [ "$BUILD_MODE" = "stock" ]; then
    if grep -qE '^CONFIG_KSU=y' "$OUT_DIR/.config"; then
      die "stock 模式下 CONFIG_KSU 竟然为 y，纯净基线不可信"
    else
      echo "  ✓ CONFIG_KSU 未启用（符合 stock 预期）"
    fi
  fi

  if [ "$ENABLE_KPM" = "true" ] && [ "$BUILD_MODE" = "sukisu" ]; then
    if grep -qE '^CONFIG_KPM=y' "$OUT_DIR/.config"; then
      echo "  ✓ CONFIG_KPM=y"
    else
      echo "::warning::CONFIG_KPM 未能启用（4.14 可能缺少 set_memory.h 回移）"
    fi
  fi

  log "开始编译 Image"
  # set -o pipefail 已开启，`make | tee` 的退出码会正确反映 make 的失败。
  # 这里显式再判断一次，避免任何 shell 差异导致失败被吞。
  if ! make "${MK_ARGS[@]}" 2>&1 | tee "$WORK/build.log"; then
    log "编译失败，最后 80 行日志："
    tail -n 80 "$WORK/build.log" || true
    die "make 返回非零退出码"
  fi

  [ -f "$OUT_DIR/arch/arm64/boot/Image" ] || die "编译失败：未生成 Image"
  ls -l "$OUT_DIR/arch/arm64/boot/Image"
  log "编译完成"
}

# ---------------------------------------------------------------------------
# 6. 打包 AnyKernel3
# ---------------------------------------------------------------------------
package_ak3() {
  log "打包 AnyKernel3 刷机包"
  local AK3_DIR="$WORK/AnyKernel3"
  git clone --depth=1 https://github.com/osm0sis/AnyKernel3.git "$AK3_DIR"

  cd "$AK3_DIR"
  # 清掉示例设备配置和 git 元数据
  rm -rf .git .github modules patch ramdisk

  cp "$OUT_DIR/arch/arm64/boot/Image" "$AK3_DIR/Image"

  # --- anykernel.sh: 三星 S10 (G9730) 专用 ---
  # kernel.string 里带上模式，刷机时在 TWRP 屏幕上能一眼分辨是哪个包
  local KSTRING
  if [ "$BUILD_MODE" = "stock" ]; then
    KSTRING="S10-G9730 STOCK-BASELINE Kernel (${KVER}, RKP enabled, NO root)"
  else
    KSTRING="S10-G9730 SukiSU-Nova Kernel (${KVER}, RKP enabled)"
  fi
  cat > anykernel.sh <<EOF
### AnyKernel3 Ramdisk Mod Script
## 三星 Galaxy S10 国行 SM-G9730 (beyond1q) — BUILD_MODE=${BUILD_MODE}

properties() { '
kernel.string=${KSTRING}
do.devicecheck=0
do.modules=0
do.systemless=0
do.cleanup=1
do.cleanuponabort=0
device.name1=
device.name2=
device.name3=
device.name4=
device.name5=
supported.versions=
supported.patchlevels=
supported.vendorpatchlevels=
'; }

## boot 文件属性
boot_attributes() {
set_perm_recursive 0 0 755 644 \$RAMDISK/*;
set_perm_recursive 0 0 750 750 \$RAMDISK/init* \$RAMDISK/sbin;
}

BLOCK=/dev/block/bootdevice/by-name/boot;
IS_SLOT_DEVICE=0;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=0;

. tools/ak3-core.sh;

dump_boot;
write_boot;
EOF

  # 输出包名带模式、内核版本与日期，避免刷错
  local STAMP TAG
  STAMP="$(date +%Y%m%d)"
  if [ "$BUILD_MODE" = "stock" ]; then
    TAG="STOCK-BASELINE"
  else
    TAG="SukiSU-Nova"
  fi
  local ZIP_NAME="S10-G9730-${TAG}-${KVER}-${STAMP}.zip"
  zip -r -q "$WORK/$ZIP_NAME" . -x '*.git*' 'README.md'
  AK3_ZIP="$WORK/$ZIP_NAME"
  echo "AK3_ZIP=$AK3_ZIP" >> "${GITHUB_ENV:-/dev/null}" 2>/dev/null || true
  log "刷机包: $AK3_ZIP ($(du -h "$AK3_ZIP" | cut -f1))"
  if [ "$BUILD_MODE" = "stock" ]; then
    log "这是纯净基线包：用来验证能开机，刷入后不会有 root，属正常现象"
  fi
}

# ---------------------------------------------------------------------------
main() {
  log "构建模式: ${BUILD_MODE}  (stock=纯净基线验证 / sukisu=内建 root)"
  install_deps
  setup_toolchain
  setup_kernel
  setup_sukisu
  build_kernel
  package_ak3

  log "全部完成"
  echo "  内核版本 : $KVER"
  echo "  构建模式 : $BUILD_MODE"
  echo "  刷机包   : ${AK3_ZIP:-见上方日志}"
  if [ "$BUILD_MODE" = "stock" ]; then
    echo ""
    echo "  下一步：把上面这个 STOCK-BASELINE 包刷入手机，确认能正常开机。"
    echo "          开机成功后，再用 BUILD_MODE=sukisu 重跑一次，得到带 root 的包。"
  fi
}
main "$@"

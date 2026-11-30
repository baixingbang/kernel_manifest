#!/usr/bin/env bash
# FinaSU Built-In for realme Neo7 (RMX5060 / MT6989 / 6.1.157)
# 基于 hkunxin/neo7-kernel-sukisu 的构建基线，root 方案换成 FinaSU 内建。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${WORK:-$ROOT/work}"
SRC="$WORK/common"
OUT="$SRC/out"
DIST="$ROOT/dist"
JOBS="${JOBS:-$(nproc)}"

KERNEL_REPO="OnePlusOSS/android_kernel_oneplus_mt6989"
KERNEL_COMMIT="822beed40827f1e9a103bc06ab4714a670080b72"
EXPECTED_RELEASE="6.1.157-android14-11-o-g7335883bfebb"

CONFIG_IN="$ROOT/config/base_6.1.157.config"
FINASU_REF="${FINASU_REF:-v1.8.1}"

# 官方 FinaSU v1.8.1 release APK 的 size / sha256（管理器签名校验）
KSU_EXPECTED_SIZE="${KSU_EXPECTED_SIZE:-0x1bfe9b4}"
KSU_EXPECTED_HASH="${KSU_EXPECTED_HASH:-649a56039b61579dbf098c0257b519add992894e552b346aa917c8c57e3e0acb}"

log() { printf '\n\033[1;36m=== %s ===\033[0m\n' "$*"; }
die() { printf '\n\033[1;31m[FAIL] %s\033[0m\n' "$*" >&2; exit 1; }
dl() { local out="$1" url="$2"; [ -s "$out" ] && return 0; curl -fL --retry 4 --retry-delay 5 -o "$out.part" "$url" && mv -f "$out.part" "$out" || die "下载失败：$url"; }

# ---------------------------------------------------------------- 0. 工具链
setup_toolchain() {
  local tc="$WORK/tc"
  mkdir -p "$tc"
  if [ ! -x "$tc/clang/bin/clang" ]; then
    log "下载 Clang 20 r547379"
    dl "$tc/clang.zip" "https://github.com/cctv18/oneplus_sm8650_toolchain/releases/download/LLVM-Clang20-r547379/clang-r547379.zip"
    dl "$tc/build-tools.zip" "https://github.com/cctv18/oneplus_sm8650_toolchain/releases/download/LLVM-Clang20-r547379/build-tools.zip"
    mkdir -p "$tc/clang" && unzip -q -o "$tc/clang.zip" -d "$tc/clang"
    unzip -q -o "$tc/build-tools.zip" -d "$tc"
    local bin; bin="$(dirname "$(find "$tc/clang" -name clang -type f -perm -u+x | head -n1)")"
    ln -sfn "$bin" "$tc/clang/bin_real" 2>/dev/null || true
    echo "$bin" > "$tc/clang_dir"
  fi
  local CLANG_BIN; CLANG_BIN="$(cat "$tc/clang_dir")"
  [ -x "$CLANG_BIN/clang" ] || die "clang 解压失败"
  export PATH="$CLANG_BIN:$tc/build-tools/bin:$PATH"
  "$CLANG_BIN/clang" --version | head -n1
}

# ---------------------------------------------------------------- 1. 源码
fetch_source() {
  log "拉取内核源码 ${KERNEL_REPO}@${KERNEL_COMMIT:0:12}"
  if [ -f "$SRC/Makefile" ]; then echo "已存在，跳过"; return; fi
  mkdir -p "$WORK"
  local zip="$WORK/kernel-${KERNEL_COMMIT:0:12}.zip"
  dl "$zip" "https://github.com/${KERNEL_REPO}/archive/${KERNEL_COMMIT}.zip"
  echo "源码包：$(du -h "$zip" | cut -f1)"
  rm -rf "$WORK/.src"; mkdir -p "$WORK/.src"
  unzip -q "$zip" -d "$WORK/.src"
  mv "$(find "$WORK/.src" -maxdepth 1 -mindepth 1 -type d | head -n1)" "$SRC"
  rm -rf "$WORK/.src"
  echo "源码版本：$(grep -E '^(VERSION|PATCHLEVEL|SUBLEVEL) =' "$SRC/Makefile" | awk '{print $3}' | paste -sd.)"
}

# ---------------------------------------------------------------- 2. 配置
apply_config() {
  log "预处理源码树"
  python3 "$ROOT/scripts/prepare_tree.py" "$SRC"

  log "应用配置基线 $(basename "$CONFIG_IN")"
  cp "$CONFIG_IN" "$SRC/arch/arm64/configs/neo7_defconfig"
  make -C "$SRC" O="$OUT" ARCH=arm64 LLVM=1 neo7_defconfig >/dev/null

  log "钉死 UTS_RELEASE = $EXPECTED_RELEASE"
  "$SRC/scripts/config" --file "$OUT/.config" --set-str LOCALVERSION ""
  "$SRC/scripts/config" --file "$OUT/.config" --disable LOCALVERSION_AUTO
  cat > "$SRC/scripts/setlocalversion" <<'EOS'
#!/bin/sh
echo "${LOCALVERSION_FORCE#-}"
EOS
  chmod +x "$SRC/scripts/setlocalversion"
  export LOCALVERSION_FORCE="-${EXPECTED_RELEASE#6.1.157}"

  # 原厂指向 MTK 私有签名密钥，源码里没有 → 改回内核自生成密钥
  "$SRC/scripts/config" --file "$OUT/.config" --set-str MODULE_SIG_KEY "certs/signing_key.pem"

  make -C "$SRC" O="$OUT" ARCH=arm64 LLVM=1 olddefconfig >/dev/null
  for k in CONFIG_PREEMPT=y CONFIG_MODULE_UNLOAD=y CONFIG_MODVERSIONS=y CONFIG_ARM64=y; do
    grep -qx "$k" "$OUT/.config" || die "config 缺少 $k，vermagic 会不一致"
  done
  echo "kernel.release = $(cat "$OUT/include/config/kernel.release" 2>/dev/null || true)"
}

# ---------------------------------------------------------------- 3. FinaSU 内建
apply_finasu() {
  log "拉取 FinaSU 源码 $FINASU_REF"
  if [ ! -d "$WORK/FinaSU" ]; then
    git clone -q --depth=1 --branch "$FINASU_REF" https://github.com/LyraVoid/FinaSU.git "$WORK/FinaSU"
  fi
  ( cd "$WORK/FinaSU" && git describe --tags --always )

  log "接入内核树（drivers/kernelsu）"
  ( cd "$SRC" && sh "$WORK/FinaSU/kernel/setup.sh" --dir "$WORK/FinaSU" )
  [ -L "$SRC/drivers/kernelsu" ] || die "drivers/kernelsu 软链未建立"

  log "写入 CONFIG_KSU=y 并归一化"
  "$SRC/scripts/config" --file "$OUT/.config" --enable KSU
  make -C "$SRC" O="$OUT" ARCH=arm64 LLVM=1 olddefconfig >/dev/null
  grep -qx "CONFIG_KSU=y" "$OUT/.config" || die "CONFIG_KSU 未生效"
  for k in CONFIG_KPROBES=y CONFIG_KALLSYMS_ALL=y CONFIG_EXT4_FS=y CONFIG_HEADERS_INSTALL=y; do
    grep -qx "$k" "$OUT/.config" || die "缺少 $k（FinaSU 内建必需）"
  done
}

# ---------------------------------------------------------------- 4. 模块 CRC 放行
apply_crc_relax() {
  log "放行模块符号 CRC 校验（跨树编译必需）"
  ( cd "$SRC" && patch -p1 --forward --no-backup-if-mismatch \
      < "$ROOT/patches/disable_module_crc_check.patch" ) || true
  grep -q "But ignore" "$SRC/kernel/module/version.c" || die "CRC 放行补丁未生效"
  find "$SRC" -name '*.rej' -delete
}

# ---------------------------------------------------------------- 5. 编译
build_kernel() {
  log "编译 Image（-j$JOBS）"
  local t0; t0=$(date +%s)
  make -C "$SRC" O="$OUT" ARCH=arm64 LLVM=1 -j"$JOBS" \
    KCFLAGS="-Wno-error" \
    KSU_REQUIRE_PREINIT=1 \
    KSU_EXPECTED_SIZE="$KSU_EXPECTED_SIZE" \
    KSU_EXPECTED_HASH="$KSU_EXPECTED_HASH" \
    Image
  echo "编译耗时：$(( $(date +%s) - t0 )) 秒"
}

# ---------------------------------------------------------------- 6. 验收
verify() {
  log "验收"
  local rel; rel="$(cat "$OUT/include/config/kernel.release")"
  [ "$rel" = "$EXPECTED_RELEASE" ] || die "UTS_RELEASE 不符：$rel"
  echo "[OK] kernel.release = $rel"
  grep -aq "Linux version $EXPECTED_RELEASE" "$OUT/vmlinux" || die "vmlinux 版本串不符"
  strings -a "$OUT/vmlinux" | grep -q "kernelsu" || die "vmlinux 中没有 kernelsu 符号"
  echo "[OK] vmlinux 已内建 kernelsu"

  mkdir -p "$DIST"
  cp "$OUT/arch/arm64/boot/Image" "$DIST/Image"
  cp "$OUT/.config" "$DIST/config.used"
  cp "$OUT/vmlinux.symvers" "$DIST/vmlinux.symvers" 2>/dev/null || true
  cp "$OUT/System.map" "$DIST/System.map" 2>/dev/null || true
  echo "[OK] Image $(du -h "$DIST/Image" | cut -f1)"
}

setup_toolchain
fetch_source
apply_config
apply_finasu
apply_crc_relax
build_kernel
verify
log "构建完成：$DIST"

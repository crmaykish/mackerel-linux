#!/usr/bin/env bash
# Compile the appropriate busybox binary for the chosen Mackerel board
# .config files are in busybox_configs/
set -e

BOARD="${1:-30}"
BUSYBOX_VERSION=1.36.1
BUSYBOX_URL="https://busybox.net/downloads/busybox-${BUSYBOX_VERSION}.tar.bz2"
SCRIPT_DIR="$(dirname "$(readlink -f "$0")")"

case "$BOARD" in
    30) SYSTEM=m68k-mackerel-linux-musl     ; LINK=dynamic ; OUT="$SCRIPT_DIR/busybox" ;;
    10) SYSTEM=m68k-mackerel-uclinux-uclibc ; LINK=bflt    ; OUT="$SCRIPT_DIR/busybox_nommu" ;;
    08) SYSTEM=m68k-mackerel-uclinux-uclibc ; LINK=bflt    ; OUT="$SCRIPT_DIR/busybox_mackerel08" ;;
    f|F)  SYSTEM=m68k-mackerel-uclinux-uclibc ; LINK=bflt    ; OUT="$SCRIPT_DIR/busybox_mackerelf" ;;
    *)  echo "Usage: $0 [board]   (board: 30, 10, 08, or F; default 30)"; exit 1 ;;
esac

# The toolchain on PATH, or in crosstool-ng's default location
command -v "$SYSTEM-gcc" >/dev/null || export PATH="$PATH:$HOME/x-tools/$SYSTEM/bin"
command -v "$SYSTEM-gcc" >/dev/null || { echo "Error: $SYSTEM-gcc not found on PATH or in ~/x-tools/$SYSTEM/bin" >&2; exit 1; }
CROSS="$SYSTEM-"
DEFCONFIG="$SCRIPT_DIR/busybox_configs/mackerel${BOARD}_defconfig"
BASE="$SCRIPT_DIR/busybox_configs/mackerel-nommu-base.config"
FRAG="$SCRIPT_DIR/busybox_configs/mackerel${BOARD}.frag"
BUILD_DIR="$SCRIPT_DIR/.busybox-${BOARD}-build"

# NOMMU boards build from a shared base config + a per-board fragment
if [ -f "$BASE" ] && [ -f "$FRAG" ]; then
    USE_FRAGMENT=1
elif [ ! -f "$DEFCONFIG" ]; then
    echo "Error: no $FRAG (+ base) and no $DEFCONFIG"
    exit 1
fi

cleanup() { rm -rf "$BUILD_DIR"; }
trap cleanup EXIT

# Fetch (cached) and unpack — busybox.net is slow, so cache the tarball
CACHE_DIR="$SCRIPT_DIR/.busybox-dl"
TARBALL="busybox-${BUSYBOX_VERSION}.tar.bz2"
mkdir -p "$CACHE_DIR"
if ! bzip2 -t "$CACHE_DIR/$TARBALL" 2>/dev/null; then
    echo "Downloading BusyBox ${BUSYBOX_VERSION}..."
    wget -c -q --show-progress -O "$CACHE_DIR/$TARBALL" "$BUSYBOX_URL"
fi

echo "Preparing build directory..."
rm -rf "$BUILD_DIR"; mkdir -p "$BUILD_DIR"; cd "$BUILD_DIR"
cp "$CACHE_DIR/$TARBALL" .; tar xf "$TARBALL"; cd "busybox-${BUSYBOX_VERSION}"
patch -p1 < "$SCRIPT_DIR/busybox_patches/timeout-nommu.patch"

if [ "${USE_FRAGMENT:-0}" = 1 ]; then
    echo "Merging shared base + mackerel${BOARD}.frag..."
    # The kernel's own Kconfig fragment merger
    "$SCRIPT_DIR/scripts/kconfig/merge_config.sh" -m -Q -O . "$BASE" "$FRAG"
    make ARCH=m68k CROSS_COMPILE="$CROSS" oldconfig < /dev/null
else
    echo "Applying mackerel${BOARD}_defconfig..."
    cp "$DEFCONFIG" "configs/mackerel${BOARD}_defconfig"
    make ARCH=m68k CROSS_COMPILE="$CROSS" "mackerel${BOARD}_defconfig"
fi

if [ "$LINK" = "dynamic" ]; then
    echo "Building..."
    make ARCH=m68k CROSS_COMPILE="$CROSS" -j"$(nproc)"
    cp busybox "$OUT"
    "${CROSS}strip" "$OUT"
else
    echo "Building busybox_unstripped (cross-strip mishandles bFLT)..."
    make ARCH=m68k CROSS_COMPILE="$CROSS" -j"$(nproc)" busybox_unstripped
    file busybox_unstripped | grep -q "BFLT" || {
        echo "ERROR: busybox_unstripped is not bFLT!"; file busybox_unstripped; exit 1; }
    cp busybox_unstripped "$OUT"
    [ -f busybox_unstripped.gdb ] && cp busybox_unstripped.gdb "$OUT.gdb"
fi

# Save the applet link map next to the binary so build_rootfs.sh generates the
# rootfs symlinks from the actual compiled applet set
make ARCH=m68k CROSS_COMPILE="$CROSS" busybox.links >/dev/null
cp busybox.links "$OUT.links"

echo "Done: $OUT"
file "$OUT"
ls -lh "$OUT"
"${CROSS}size" "$OUT" 2>/dev/null || true

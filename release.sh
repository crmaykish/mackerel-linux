#!/usr/bin/env bash
#
# Builds a bootable Linux image for each of the four boards
#
# Artifacts:
#   mackerel-08-kernel-*.bin
#   mackerel-08-rom-*.bin
#   mackerel-08-sd-*.img.gz
#   mackerel-10-kernel-*.bin
#   mackerel-10-cf-*.img.gz
#   mackerel-30-kernel-*.bin
#   mackerel-30-cf-*.img.gz
#   mackerel-f-kernel-*.bin
#   mackerel-f-sd-*.img.gz
#   licenses/
#   sources/ (BusyBox and uClibc-ng source)

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FW="$REPO/../mackerel-68k/firmware" # the mackerel-68k repo, cloned next to this one

# Toolchains: on PATH, or in crosstool-ng's default location. The build scripts inherit this PATH.
for tc in m68k-mackerel-elf m68k-mackerel-uclinux-uclibc m68k-mackerel-linux-musl; do
    command -v "$tc-gcc" >/dev/null || export PATH="$PATH:$HOME/x-tools/$tc/bin"
    command -v "$tc-gcc" >/dev/null || { echo "ERROR: $tc-gcc not found on PATH or in ~/x-tools/$tc/bin" >&2; exit 1; }
done
# A toolchain's install directory (<prefix>/<tuple>), where crosstool-ng keeps its licences and config
tc_dir() { dirname "$(dirname "$(readlink -f "$(command -v "$1-gcc")")")"; }

# Version from the kernel, dated today; output always goes to dist/.
VERSION="$(make -C "$REPO" -s kernelversion 2>/dev/null)"
[ -z "$VERSION" ] && { echo "ERROR: could not read kernel version"; exit 1; }
STAMP="v$VERSION-$(date +%Y-%m-%d)"
STAGE="$REPO/dist/mackerel-linux-$STAMP"

# Releases must build from a committed kernel tree. With CONFIG_LOCALVERSION_AUTO=y the
# banner carries the HEAD commit (-g<hash>) plus a -dirty flag whenever any TRACKED file
# is modified (scripts/setlocalversion, -uno -- untracked files like this script are fine).
# Fail fast so no image ships as -dirty; the -g<hash> then pins the exact release commit.
DIRTY="$(git -C "$REPO" status -uno --porcelain 2>/dev/null)"
if [ -n "$DIRTY" ]; then
    echo "ERROR: kernel tree has uncommitted tracked changes; a release would boot -dirty." >&2
    echo "       Commit or stash these, then re-run:" >&2
    git -C "$REPO" status -uno --short >&2
    exit 1
fi
# The Mackerel-08 boot ROM includes the bootloader, built from the mackerel-68k tree.
FWREPO="$REPO/../mackerel-68k"
if [ ! -d "$FW" ]; then
    echo "ERROR: mackerel-68k not found at $FWREPO; clone it next to this repo." >&2
    exit 1
fi
DIRTY="$(git -C "$FWREPO" status -uno --porcelain 2>/dev/null)"
if [ -n "$DIRTY" ]; then
    echo "ERROR: mackerel-68k has uncommitted tracked changes; the Mackerel-08 ROM's bootloader" >&2
    echo "       would not match its commit. Commit or stash these, then re-run:" >&2
    git -C "$FWREPO" status -uno --short >&2
    exit 1
fi
KCOMMIT="$(git -C "$REPO" rev-parse --short=12 HEAD)"
FWCOMMIT="$(git -C "$FWREPO" rev-parse --short=12 HEAD)"

STAGED=0
FAILED=0
have() { echo "  [ok]   $1"; STAGED=$((STAGED + 1)); }
fail() { echo "  [FAIL] $*" >&2; FAILED=$((FAILED + 1)); }

# Copy a built artifact into staging (normalizing mode), or record a failure.
stage() {
    local src="$1" name="$2"
    if [ -f "$src" ] && install -m 0644 "$src" "$STAGE/$name"; then have "$name"; else fail "$name -- could not stage from $src"; fi
}

# busybox -> rootfs -> kernel for a board; leaves image.bin in the repo root.
#   $1 board id (08/10/30/f)
build_linux() {
    local board="$1" log="/tmp/rel_linux_$1.log"
    echo "  building mackerel-$board (busybox + rootfs + kernel)..."
    if ( cd "$REPO" && bash build_busybox.sh "$board" \
                    && bash build_rootfs.sh  "$board" \
                    && bash build_kernel.sh  "$board" ) >"$log" 2>&1; then
        return 0
    fi
    fail "mackerel-$board linux -- build failed (see $log)"
    return 1
}

# build_rootfs.sh 08 assembles rom08.bin from the sibling mack08 bootloader; build it first.
build_mack08_bootloader() {
    echo "  building mack08 bootloader (from mackerel-68k repo)..."
    if ( make -C "$FW" clean && make -C "$FW" BOARD=mack08 bootloader.bin ) >/tmp/rel_linux_08_bl.log 2>&1; then
        return 0
    fi
    fail "mackerel-08 rom -- mack08 bootloader build failed (see /tmp/rel_linux_08_bl.log)"
    return 1
}

# Full dd-able disk image: MBR + FAT16 boot (IMAGE.BIN), optionally + an ext4 root.
# Assembled rootless (mtools + mke2fs + sfdisk + dd). 1 MiB align, 16 MiB FAT16 boot.
#   $1 output artifact name
#   $2 ext4 root: a rootfs dir to populate it, "empty" for a blank ext4, or "none" (FAT only)
build_disk_image() {
    local outname="$1" root_spec="$2" img="$REPO/image.bin"
    local log="/tmp/rel_img_$(echo "$outname" | tr -c 'A-Za-z0-9' _).log"
    if ! command -v mcopy >/dev/null; then
        fail "$outname -- mtools (mcopy) not found on PATH"; return
    fi
    [ -f "$img" ] || { fail "$outname -- image.bin missing"; return; }
    case "$root_spec" in
        none|empty) ;;
        *) [ -d "$root_spec" ] || { fail "$outname -- rootfs $root_spec missing"; return; } ;;
    esac

    local boot_start=2048 boot_sect=32768            # 1 MiB align; 16 MiB FAT16 boot
    local root_start=$((boot_start + boot_sect)) root_mib=0
    case "$root_spec" in
        none)  ;;                                     # FAT only, no ext partition
        empty) root_mib=64 ;;                         # blank ext4 placeholder
        *)     local used; used=$(du -sm "$root_spec" | cut -f1)   # 2x content, floor 100 MiB
               root_mib=$(( used * 2 > 100 ? used * 2 : 100 )) ;;
    esac
    local root_sect=$((root_mib * 2048)) total_sect=$((root_start + root_mib * 2048))

    local work; work="$(mktemp -d /tmp/rel_img.XXXXXX)"
    local boot="$work/boot.img" root="$work/root.img" disk="$work/disk.img"
    local desc="16 MiB FAT16 boot"; [ "$root_mib" -gt 0 ] && desc="$desc + ${root_mib} MiB ext4 root"

    echo "  building $outname ($desc)..."
    {
        mkfs.fat -F 16 -n MACKBOOT -h "$boot_start" -C "$boot" $((boot_sect / 2)) &&
        mcopy -i "$boot" "$img" ::/IMAGE.BIN &&
        truncate -s $((total_sect * 512)) "$disk" &&
        if [ "$root_mib" -eq 0 ]; then
            printf 'label: dos\nstart=%d, size=%d, type=0e, bootable\n' \
                "$boot_start" "$boot_sect" | sfdisk -q "$disk" &&
            dd if="$boot" of="$disk" bs=512 seek="$boot_start" conv=notrunc status=none
        else
            case "$root_spec" in
                empty) mke2fs -q -F -t ext4 -L mackerel "$root" ${root_mib}M ;;
                *)     fakeroot sh -c "chown -R 0:0 '$root_spec' && mke2fs -q -F -t ext4 -L mackerel -d '$root_spec' '$root' ${root_mib}M" ;;
            esac &&
            printf 'label: dos\nstart=%d, size=%d, type=0e, bootable\nstart=%d, size=%d, type=83\n' \
                "$boot_start" "$boot_sect" "$root_start" "$root_sect" | sfdisk -q "$disk" &&
            dd if="$boot" of="$disk" bs=512 seek="$boot_start" conv=notrunc status=none &&
            dd if="$root" of="$disk" bs=512 seek="$root_start" conv=notrunc status=none
        fi &&
        gzip -f "$disk"
    } >"$log" 2>&1
    if [ -f "$disk.gz" ]; then stage "$disk.gz" "$outname"; else fail "$outname -- image assembly failed (see $log)"; fi
    rm -rf "$work"
}

# --- Build ------------------------------------------------------------------
echo "==> Mackerel-68k Linux release $STAMP -> $STAGE"
rm -rf "$STAGE"; mkdir -p "$STAGE"

echo "-- Mackerel-08 --"
if build_mack08_bootloader && build_linux 08; then
    stage "$REPO/image.bin" "mackerel-08-kernel-$STAMP.bin"
    stage "$REPO/rom08.bin" "mackerel-08-rom-$STAMP.bin"
    build_disk_image "mackerel-08-sd-$STAMP.img.gz" none    # no ext (mack08 Linux has none)
fi

echo "-- Mackerel-10 --"
if build_linux 10; then
    stage "$REPO/image.bin" "mackerel-10-kernel-$STAMP.bin"
    build_disk_image "mackerel-10-cf-$STAMP.img.gz" empty
fi

echo "-- Mackerel-30 --"
if build_linux 30; then
    stage "$REPO/image.bin" "mackerel-30-kernel-$STAMP.bin"
    build_disk_image "mackerel-30-cf-$STAMP.img.gz" "$REPO/rootfs_mackerel30"
fi

echo "-- Mackerel-F --"
if build_linux f; then
    stage "$REPO/image.bin" "mackerel-f-kernel-$STAMP.bin"
    build_disk_image "mackerel-f-sd-$STAMP.img.gz" empty
fi

# Versions: crosstool-NG saves each toolchain's config next to its licences
ctver() { bzcat "$(tc_dir "$1")/share/$1-ct-ng.config.bz2" 2>/dev/null | grep -m1 "^CT_$2_VERSION=" | cut -d'"' -f2; }
BLVER="$(grep -oE '#define VERSION "[^"]+"' "$FW/bootloader.c" | cut -d'"' -f2)"
BUSYBOX="$(grep -m1 -oE '^BUSYBOX_VERSION=[0-9.]+' "$REPO/build_busybox.sh" | cut -d= -f2)"
UCLIBC="$(ctver m68k-mackerel-uclinux-uclibc UCLIBC_NG)"
MUSL="$(ctver m68k-mackerel-linux-musl MUSL)"
GCC="$(ctver m68k-mackerel-uclinux-uclibc GCC)"
CTNG="$(bzcat "$(tc_dir m68k-mackerel-uclinux-uclibc)/share/m68k-mackerel-uclinux-uclibc-ct-ng.config.bz2" 2>/dev/null | grep -m1 '^CT_VERSION=' | cut -d'"' -f2)"
# A git build of crosstool-NG ("1.28.0.43_1193ab8") links to its commit, a release to its tag
case "$CTNG" in *_*) CTNG_REF="${CTNG##*_}" ;; *) CTNG_REF="crosstool-ng-$CTNG" ;; esac
if [ -z "$GCC" ] || [ -z "$CTNG" ]; then
    fail "GCC or crosstool-NG version unreadable -- the README links GCC's source by them"
fi

# Licence texts for everything the images contain. The toolchains' are installed by
# crosstool-ng under share/licenses.
echo "-- licences --"
mkdir -p "$STAGE/licenses"
stage "$REPO/COPYING"                                                  "licenses/linux-COPYING.txt"
stage "$REPO/LICENSES/preferred/GPL-2.0"                               "licenses/GPL-2.0.txt"
stage "$REPO/LICENSES/exceptions/Linux-syscall-note"                   "licenses/linux-syscall-note.txt"
stage "$(tc_dir m68k-mackerel-uclinux-uclibc)/share/licenses/uClibc-ng/COPYING.LIB" "licenses/uClibc-ng-LGPL-2.1.txt"
stage "$(tc_dir m68k-mackerel-linux-musl)/share/licenses/musl/COPYRIGHT"     "licenses/musl-COPYRIGHT.txt"
stage "$(tc_dir m68k-mackerel-uclinux-uclibc)/share/licenses/gcc/COPYING3"   "licenses/gcc-GPL-3.0.txt"
stage "$(tc_dir m68k-mackerel-uclinux-uclibc)/share/licenses/gcc/COPYING.RUNTIME" "licenses/gcc-runtime-library-exception.txt"
stage "$FWREPO/LICENSE"                                                "licenses/mackerel-68k-MIT.txt"
stage "$(tc_dir m68k-mackerel-elf)/share/licenses/newlib/COPYING.NEWLIB"     "licenses/newlib-COPYING.NEWLIB.txt"

# Source for the GPL/LGPL userspace in the images, which has to ship with the binaries:
# BusyBox plus our patches (build_busybox.sh caches its tarball) and uClibc-ng plus our patch.
# The uClibc-ng tarball is downloaded once into .release-dl/ and checked against its pinned
# checksum, taken from crosstool-NG's packages/uClibc-ng/<version>/chksum.
echo "-- sources --"
UCLIBC_PIN=1.0.54
UCLIBC_SHA256=d1ecf65cc2217dd4118a4dafc1abf27c585b5cb578f3bd7991fc640b79643ff2
mkdir -p "$STAGE/sources"
stage "$REPO/.busybox-dl/busybox-$BUSYBOX.tar.bz2" "sources/busybox-$BUSYBOX.tar.bz2"
for p in "$REPO"/busybox_patches/*.patch; do stage "$p" "sources/busybox-$(basename "$p")"; done
uclibc_source() {
    local tarball="uClibc-ng-$UCLIBC.tar.xz" dl="$REPO/.release-dl"
    if [ "$UCLIBC" != "$UCLIBC_PIN" ]; then
        fail "sources/$tarball -- the toolchain has uClibc-ng $UCLIBC, but UCLIBC_PIN is $UCLIBC_PIN; update UCLIBC_PIN and UCLIBC_SHA256"
        return
    fi
    mkdir -p "$dl"
    if ! echo "$UCLIBC_SHA256  $dl/$tarball" | sha256sum -c --status 2>/dev/null; then
        wget -q -O "$dl/$tarball" "https://downloads.uclibc-ng.org/releases/$UCLIBC/$tarball"
    fi
    if echo "$UCLIBC_SHA256  $dl/$tarball" | sha256sum -c --status 2>/dev/null; then
        stage "$dl/$tarball" "sources/$tarball"
    else
        fail "sources/$tarball -- download failed or checksum mismatch"
    fi
}
uclibc_source
for p in "$FWREPO"/tools/patches/uClibc-ng/*.patch; do stage "$p" "sources/$(basename "$p")"; done

if [ "$FAILED" -gt 0 ]; then
    echo
    echo "==================================================================="
    echo "  RELEASE ABORTED: $FAILED subtask(s) did not build cleanly."
    echo "  No release produced ($STAGED built artifact(s) discarded)."
    echo "  See the /tmp/rel_linux_*.log (and /tmp/rel_img_*.log) files."
    echo "==================================================================="
    rm -rf "$STAGE"
    exit 1
fi

# --- README + checksums (only reached on a fully clean build) ---------------
cat >"$STAGE/README.md" <<'EOF'
# Mackerel 68k Linux release (@STAMP@)

Prebuilt, bootable Linux images (mainline Linux @VERSION@) for the four
[Mackerel 68k](https://github.com/crmaykish/mackerel-68k) boards. The bootloader's
`boot` command loads `IMAGE.BIN` from the FAT partition of an SD/CF card into RAM and
runs it; any bootloader from v0.10.0 on boots these cards. The exception is Mackerel-F,
which needs bitstream v0.10.2 or later: the kernel assumes its 64.8 MHz clock, and the
console is garbled on older bitstreams. Mackerel-10 and Mackerel-F can also `netboot` the
kernel image over Ethernet (`tools/netboot_server.py` in mackerel-68k).

| Board | Kernel image | Root filesystem | Card image |
|-------|--------------|-----------------|------------|
| Mackerel-08 | `mackerel-08-kernel-@STAMP@.bin` | in the boot ROM (flash it, below) | `mackerel-08-sd-@STAMP@.img.gz` |
| Mackerel-10 | `mackerel-10-kernel-@STAMP@.bin` | XIP ROMfs (baked in) | `mackerel-10-cf-@STAMP@.img.gz` |
| Mackerel-30 | `mackerel-30-kernel-@STAMP@.bin` | on the CF card | `mackerel-30-cf-@STAMP@.img.gz` |
| Mackerel-F  | `mackerel-f-kernel-@STAMP@.bin`  | XIP ROMfs (baked in) | `mackerel-f-sd-@STAMP@.img.gz` |

## Fresh install — write the card image

The `*.img.gz` files are complete disk images (MBR + a FAT16 boot partition holding
`IMAGE.BIN`; -10/-30/-F also carry an ext4 partition). Decompress and `dd` one to a card,
then boot:

```sh
gunzip -c mackerel-30-cf-@STAMP@.img.gz | sudo dd of=/dev/sdX bs=4M conv=fsync
```

- **Mackerel-30** — the ext4 partition is the real root (`/`).
- **Mackerel-10 / -F** — the root is the baked-in ROMfs; the ext4 partition is **empty**
  (Mackerel-F mounts it at `/root`; grow it with `resize2fs` to fill the card).
- **Mackerel-08** — FAT only (no ext); the root filesystem lives in the boot ROM (below).

## Update the kernel only

On an already-written card, just replace the kernel — copy the board's
`*-kernel-@STAMP@.bin` onto the card's FAT (boot) partition, renamed `IMAGE.BIN`:

```sh
sudo mount /dev/sdX1 /mnt
sudo cp mackerel-30-kernel-@STAMP@.bin /mnt/IMAGE.BIN
sudo umount /mnt
```

`boot` picks it up on the next reset.

## Mackerel-08 — boot ROM

The `-08` root filesystem is in the boot ROM. Flash `mackerel-08-rom-@STAMP@.bin`
(bootloader v@BLVER@ + read-only ROMfs, 512 KB) once with `minipro` (`SST39SF040`):

```sh
minipro -p SST39SF040 -w mackerel-08-rom-@STAMP@.bin
```

## First boot

The console is the board's serial port at 115200 8N1 (on Mackerel-F, the Tang Nano's
USB serial, interface 1). Linux starts a root shell on it; there is no login.

Mackerel-10, -30 and -F bring up `eth0` with DHCP at boot, with a fixed MAC per board
type: `02:4d:4b:52:10:01`, `02:4d:4b:52:30:01` and `02:4d:4b:52:46:01`. Two boards of the
same type on one network will collide. Mackerel-10 and -F also run `telnetd`
and a small web server: open `http://<board address>/` in a browser.

Only Mackerel-F can reset itself: `reboot` there returns to the bootloader. Mackerel-08,
-10 and -30 have no software reset, so `reboot` stops the board and you power-cycle it
to restart. On Mackerel-30, run `sync` first so writes reach the CF card.

## Source and licences

| Component | Source | Licence | Licence files (`licenses/`) |
|-----------|--------|---------|-----------------------------|
| Linux with the Mackerel board support | [mackerel-linux](https://github.com/crmaykish/mackerel-linux) commit `@KCOMMIT@` (the `-g` suffix in `uname -r`) | GPL-2.0 with the Linux syscall note | `linux-COPYING.txt`, `GPL-2.0.txt`, `linux-syscall-note.txt` |
| BusyBox (the userspace on every board) | BusyBox @BUSYBOX@ (`sources/busybox-@BUSYBOX@.tar.bz2`) with the patch in `sources/`, and the configs in mackerel-linux `busybox_configs/` | GPL-2.0 | `GPL-2.0.txt` |
| uClibc-ng (C library linked into the 08/10/F programs) | uClibc-ng @UCLIBC@ (`sources/uClibc-ng-@UCLIBC@.tar.xz`) with the patch in `sources/`, from mackerel-68k `tools/patches/uClibc-ng/` | LGPL-2.1 | `uClibc-ng-LGPL-2.1.txt` |
| musl (Mackerel-30 C library, `/usr/lib/libc.so`) | musl @MUSL@ | MIT | `musl-COPYRIGHT.txt` |
| GCC runtime (libgcc; also `libgcc_s` and `libatomic` on Mackerel-30) | GCC @GCC@ ([gcc-@GCC@.tar.xz](https://ftp.gnu.org/gnu/gcc/gcc-@GCC@/gcc-@GCC@.tar.xz)) with crosstool-NG's patches ([`packages/gcc/@GCC@`](https://github.com/crosstool-ng/crosstool-ng/tree/@CTNG_REF@/packages/gcc/@GCC@)) and mackerel-68k `tools/patches/gcc/` | GPL-3.0 with the GCC Runtime Library Exception | `gcc-GPL-3.0.txt`, `gcc-runtime-library-exception.txt` |
| Bootloader in the Mackerel-08 boot ROM | [mackerel-68k](https://github.com/crmaykish/mackerel-68k) commit `@FWCOMMIT@`, linked with newlib | MIT; newlib's BSD-style licences | `mackerel-68k-MIT.txt`, `newlib-COPYING.NEWLIB.txt` |

The cross-toolchains are built with crosstool-NG @CTNG@ from the configs in mackerel-68k `tools/`.

## Verify

```sh
sha256sum -c SHA256SUMS
```
EOF
sed -i -e "s/@STAMP@/$STAMP/g" -e "s/@VERSION@/$VERSION/g" -e "s/@BLVER@/${BLVER:-unknown}/g" \
    -e "s/@KCOMMIT@/$KCOMMIT/g" -e "s/@FWCOMMIT@/$FWCOMMIT/g" -e "s/@BUSYBOX@/${BUSYBOX:-unknown}/g" \
    -e "s/@UCLIBC@/${UCLIBC:-unknown}/g" -e "s/@MUSL@/${MUSL:-unknown}/g" -e "s/@GCC@/$GCC/g" \
    -e "s/@CTNG@/$CTNG/g" -e "s/@CTNG_REF@/$CTNG_REF/g" \
    "$STAGE/README.md"

# GitHub release files have no folders, so list the sources by name only
( cd "$STAGE" && sha256sum *.bin *.img.gz sources/* | sed 's#  sources/#  #' > SHA256SUMS )

echo
echo "==================================================================="
echo "  Mackerel-68k Linux release $STAMP"
echo "  staging: $STAGE"
echo "  artifacts: $STAGED staged (all built cleanly)"
echo "==================================================================="

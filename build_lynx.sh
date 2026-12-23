#!/usr/bin/env bash
# Build the Lynx text web browser for the Mackerel-10
#
# Unmodified Lynx and ncurses, linked statically into one bFLT program for the NOMMU
# uClibc toolchain. HTTP only: these boards have no TLS library.
# Mackerel-10 only: Lynx needs about 1.5 MB of RAM in two large blocks, too much for the F.
set -e

SYSTEM=m68k-mackerel-uclinux-uclibc
NCURSES=ncurses-6.6
LYNX=lynx2.9.2    # 2.9.3 doesn't build: one function outgrew the 68000's 32 KB branches

SCRIPT_DIR="$(dirname "$(readlink -f "$0")")"
OUT="$SCRIPT_DIR/lynx_mackerel10"
CACHE_DIR="$SCRIPT_DIR/.lynx-dl"
BUILD_DIR="$SCRIPT_DIR/.lynx-build"

# The toolchain on PATH, or in crosstool-ng's default location
command -v "$SYSTEM-gcc" >/dev/null || export PATH="$PATH:$HOME/x-tools/$SYSTEM/bin"
command -v "$SYSTEM-gcc" >/dev/null || { echo "Error: $SYSTEM-gcc not found on PATH or in ~/x-tools/$SYSTEM/bin" >&2; exit 1; }

cleanup() { rm -rf "$BUILD_DIR"; }
trap cleanup EXIT
rm -rf "$BUILD_DIR"; mkdir -p "$BUILD_DIR" "$CACHE_DIR"

# Download a tarball (only once), check it and unpack it: fetch URL SHA256
fetch() {
    local file="$CACHE_DIR/$(basename "$1")"
    [ -f "$file" ] || wget -q --show-progress -O "$file" "$1"
    echo "$2  $file" | sha256sum -c || { rm "$file"; exit 1; }
    tar -xf "$file" -C "$BUILD_DIR"
}
fetch "https://invisible-island.net/archives/ncurses/$NCURSES.tar.gz" \
    355b4cbbed880b0381a04c46617b7656e362585d52e9cf84a67e2009b749ff11
fetch "https://invisible-island.net/archives/lynx/tarballs/$LYNX.tar.bz2" \
    7374b89936d991669e101f4e97f2c9592036e1e8cdaa7bafc259a77ab6fb07ce

export CC="$SYSTEM-gcc" AR="$SYSTEM-ar" RANLIB="$SYSTEM-ranlib"
export CFLAGS="-Os -msep-data -m68000"

echo "Building $NCURSES..."
cd "$BUILD_DIR/$NCURSES"
# The board has no terminfo database, so the usual terminal types are compiled in
LDFLAGS="-Wl,-elf2flt" ./configure --host="$SYSTEM" --prefix="$BUILD_DIR/stage" \
    --without-debug --without-ada --without-cxx-binding --disable-widec --disable-database \
    --with-fallbacks=vt100,vt102,ansi,linux,xterm,xterm-color,xterm-256color,screen
make -j"$(nproc)" libs
make install.libs install.includes

echo "Building $LYNX..."
cd "$BUILD_DIR/$LYNX"
# -elf2flt=-s65536: a 64 KB stack, because the default 4 KB is far too small
# -u,__umodsi3: keeps libgcc's divide routines together. Without it the link fails with
# "relocation truncated to fit: R_68K_PC16".
export LDFLAGS="-Wl,-elf2flt=-s65536 -Wl,-move-rodata -Wl,-u,__umodsi3"
# dired needs fork(), which NOMMU doesn't have. The rest are off to keep Lynx small:
# -msep-data code can only reach 8192 global symbols.
# NCURSES_CONFIG=none: use the ncurses built above, not the PC's own.
NCURSES_CONFIG=none ./configure --host="$SYSTEM" \
    --with-screen=ncurses --with-curses-dir="$BUILD_DIR/stage" \
    --disable-dired --disable-trace --disable-color-style --disable-news --disable-finger \
    --disable-prettysrc --disable-justify-elts --disable-bibp-urls --disable-cjk \
    --disable-locale-charset \
    --with-charsets=us-ascii,iso-8859-1,iso-8859-15,windows-1252,utf-8
make -j"$(nproc)"

echo "Assembling $OUT..."
rm -rf "$OUT"
install -D -m 755 src/lynx "$OUT/usr/libexec/lynx"
install -D -m 755 "$SCRIPT_DIR/lynx_configs/lynx.sh" "$OUT/usr/bin/lynx"
install -D -m 644 "$SCRIPT_DIR/lynx_configs/lynx.cfg" "$OUT/etc/lynx.cfg"
cp src/lynx.gdb "$OUT.gdb"    # for debugging

echo "Done: $OUT"

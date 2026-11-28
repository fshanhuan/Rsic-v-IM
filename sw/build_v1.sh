#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# =============================================================================
# sw/build_v1.sh -- build the v1 PS firmware (Cortex-A9, bare metal) in one shot
# -----------------------------------------------------------------------------
# Usage:
#   sw/build_v1.sh              # syntax check + compile + link + size (default)
#   sw/build_v1.sh syntax       # -fsyntax-only -Wall -Wextra only (no link)
#   sw/build_v1.sh host         # build & run the SCOPE_HOST_TEST selftest
#   sw/build_v1.sh clean        # remove sw/build/v1
#
# Environment overrides (do NOT hardcode the toolchain path):
#   ARM_GCC   path to arm-none-eabi-gcc     default D:/tools/arm-none-eabi/bin/arm-none-eabi-gcc.exe
#   HOST_CC   host C compiler for 'host'    default cc
#   FW_VER / BIT_TAG / XDC_VER              version triple baked into VER
#
# Output: sw/build/v1/scope_v1.{elf,bin,map}
#
# Works from WSL, MSYS/Git-Bash or any POSIX sh: every path passed to the
# (possibly Windows) toolchain is RELATIVE, so no path translation is needed.
# =============================================================================
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1

ARM_GCC=${ARM_GCC:-D:/tools/arm-none-eabi/bin/arm-none-eabi-gcc.exe}
HOST_CC=${HOST_CC:-cc}
FW_VER=${FW_VER:-0.1.0}
BIT_TAG=${BIT_TAG:-b0}
XDC_VER=${XDC_VER:-v1}

OUT=sw/build/v1
SRC=sw/ps/scope_v1.c
START=sw/ps/start_ps_sd.S
LD=sw/ps/link_ps_v1.ld
ELF=$OUT/scope_v1.elf
MAP=$OUT/scope_v1.map
BIN=$OUT/scope_v1.bin

# ---- flags: -Os + soft-float A9, freestanding, no libc, no malloc ----
CFLAGS="-std=c99 -Os -g \
-mcpu=cortex-a9 -marm -mfloat-abi=soft -mno-unaligned-access \
-ffreestanding -fno-builtin -fno-common -fno-stack-protector \
-ffunction-sections -fdata-sections \
-Wall -Wextra -Wshadow \
-Isw/ps -Isw/ps/port \
-DSCOPE_FW_VER=\"$FW_VER\" -DSCOPE_BIT_TAG=\"$BIT_TAG\" -DSCOPE_XDC_VER=\"$XDC_VER\""

LDFLAGS="-mcpu=cortex-a9 -marm -mfloat-abi=soft -nostdlib \
-Wl,--gc-sections -Wl,--print-memory-usage -Wl,-Map,$MAP -T $LD"

die() { echo "[v1] FAIL: $*" >&2; exit 1; }

need_gcc() {
    [ -x "$ARM_GCC" ] || command -v "$ARM_GCC" >/dev/null 2>&1 || \
        die "arm-none-eabi-gcc not found: $ARM_GCC (set ARM_GCC=... or install the xPack toolchain)"
}

# binutils live next to gcc
BINTOOLS=$(dirname "$ARM_GCC")
SIZE="$BINTOOLS/arm-none-eabi-size.exe"
OBJCOPY="$BINTOOLS/arm-none-eabi-objcopy.exe"
[ -x "$SIZE" ]    || SIZE="$BINTOOLS/arm-none-eabi-size"
[ -x "$OBJCOPY" ] || OBJCOPY="$BINTOOLS/arm-none-eabi-objcopy"

syntax_only() {
    need_gcc
    mkdir -p "$OUT" || die "mkdir $OUT"
    echo "[v1] syntax: $ARM_GCC -fsyntax-only (C99, -Wall -Wextra)"
    # shellcheck disable=SC2086
    "$ARM_GCC" $CFLAGS -fsyntax-only "$SRC" || die "syntax check"
    # The startup file is assembly: it only needs to assemble, not link.
    echo "[v1] asm   $START"
    "$ARM_GCC" -mcpu=cortex-a9 -marm -mfloat-abi=soft -c "$START" \
        -o "$OUT/start_ps_sd.o" || die "assemble $START"
    echo "[v1] syntax: OK (0 error)"
}

build() {
    need_gcc
    mkdir -p "$OUT" || die "mkdir $OUT"
    echo "[v1] cc    $SRC"
    # shellcheck disable=SC2086
    "$ARM_GCC" $CFLAGS -c "$SRC" -o "$OUT/scope_v1.o" || die "compile $SRC"
    echo "[v1] as    $START"
    "$ARM_GCC" -mcpu=cortex-a9 -marm -mfloat-abi=soft -c "$START" \
        -o "$OUT/start_ps_sd.o" || die "assemble $START"
    echo "[v1] link  $LD"
    # shellcheck disable=SC2086
    "$ARM_GCC" $LDFLAGS "$OUT/start_ps_sd.o" "$OUT/scope_v1.o" \
        -o "$ELF" -lgcc || die "link"
    "$OBJCOPY" -O binary "$ELF" "$BIN" || die "objcopy"
    echo "[v1] ---- arm-none-eabi-size ----"
    "$SIZE" "$ELF" || die "size"
    echo "[v1] ---- sections ----"
    "$SIZE" -A "$ELF" || true
    echo "[v1] OK: $ELF  ($(wc -c < "$BIN") B bin, map: $MAP)"
}

host_test() {
    command -v "$HOST_CC" >/dev/null 2>&1 || die "host compiler not found: $HOST_CC"
    mkdir -p "$OUT" || die "mkdir $OUT"
    echo "[v1] host selftest: $HOST_CC -DSCOPE_HOST_TEST"
    "$HOST_CC" -std=c99 -Wall -Wextra -DSCOPE_HOST_TEST -Isw/ps \
        "$SRC" -o "$OUT/scope_v1_host" || die "host build"
    "$OUT/scope_v1_host" || die "host selftest"
    echo "[v1] host selftest: PASS"
}

case "${1:-all}" in
    all|"")  syntax_only; build ;;
    syntax)  syntax_only ;;
    host)    host_test ;;
    clean)   rm -rf "$OUT"; echo "[v1] clean: $OUT removed" ;;
    *)       echo "usage: sw/build_v1.sh [all|syntax|host|clean]" >&2; exit 2 ;;
esac

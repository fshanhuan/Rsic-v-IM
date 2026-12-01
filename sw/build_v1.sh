#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# =============================================================================
# sw/build_v1.sh -- build the v1 PS firmware (Cortex-A9, bare metal) in one shot
# -----------------------------------------------------------------------------
# REQUIRES A POSIX SHELL (WSL / MSYS2 / Git-Bash).  This script is /bin/sh and
# `bash sw/build_v1.sh` is the intended invocation.  On a NATIVE Windows shell
# (cmd / PowerShell, no bash on PATH) use the PowerShell entry point instead:
#       powershell -NoProfile -File scripts\build_fw.ps1
# Both build the SAME firmware: scope_v1.c + estim.c + start_ps_sd.S + the same
# linker script, with the SAME -DSCOPE_FW_VER / -DSCOPE_BIT_TAG / -DSCOPE_XDC_VER
# triple injected (sw\ps\scope_v1.h accepts them as #ifndef overrides).
#
# It also needs a POSIX-NATIVE arm-none-eabi toolchain: from WSL that means e.g.
# `apt install gcc-arm-none-eabi`, from MSYS2/Git-Bash the Windows xPack .exe is
# fine.  The Windows .exe driven through WSL interoperability is NOT enough --
# gcc cannot spawn its own cc1 there ("cannot execute 'cc1'"), which is a
# limitation of the interop, not of this script.  `bash sw/build_v1.sh host`
# needs only a host C compiler and runs anywhere a POSIX shell does.
#
# Usage (from the repository root):
#   bash sw/build_v1.sh         # syntax check + compile + link + size (default)
#   bash sw/build_v1.sh syntax  # -fsyntax-only -Wall -Wextra only (no link)
#   bash sw/build_v1.sh host    # build & run the SCOPE_HOST_TEST selftest
#   bash sw/build_v1.sh clean   # remove sw/build/v1
#
# Environment overrides (do NOT hardcode the toolchain path):
#   ARM_GCC   path to arm-none-eabi-gcc     default D:/tools/arm-none-eabi/bin/arm-none-eabi-gcc.exe
#   HOST_CC   host C compiler for 'host'    default cc
#   FW_VER / BIT_TAG / XDC_VER              version triple baked into VER.
#             Defaults come from `git describe --tags --abbrev=0` (leading "v"
#             stripped); if git is unavailable or has no tag, 1.0.0 / core_w5ai
#             / v1.  scripts\build_fw.ps1 resolves them the same way, so both
#             entry points stamp an identical version triple.
#
# Output: sw/build/v1/scope_v1.{elf,bin,map}
#
# Works from WSL, MSYS/Git-Bash or any POSIX sh: every path passed to the
# (possibly Windows) toolchain is RELATIVE, so no path translation is needed.
# =============================================================================
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1

# --- version triple: env > git tag > built-in default (same rule as build_fw) --
# Try `git` from the POSIX environment first, then the MinGit that ships with the
# Windows toolchain (only reachable from an MSYS/Git-Bash shell; under WSL that
# path does not exist and is simply skipped).  A broken `git` on PATH must not
# force the default while a working one is available.
git_tag() {
    for g in git D:/tools/MinGit/cmd/git.exe; do
        command -v "$g" >/dev/null 2>&1 || continue
        t=$("$g" describe --tags --abbrev=0 2>/dev/null | sed 's/^v//')
        if [ -n "$t" ]; then
            echo "$t"
            return 0
        fi
    done
    return 1
}

FW_VER=${FW_VER:-$(git_tag)}
[ -n "$FW_VER" ]   || FW_VER=1.0.0
BIT_TAG=${BIT_TAG:-core_w5ai}
XDC_VER=${XDC_VER:-v1}

ARM_GCC=${ARM_GCC:-D:/tools/arm-none-eabi/bin/arm-none-eabi-gcc.exe}
HOST_CC=${HOST_CC:-cc}

OUT=sw/build/v1
SRC=sw/ps/scope_v1.c
# v2.6 (W2): the frequency estimators are a separate translation unit.  It MUST
# be compiled and linked, otherwise the link fails with four undefined
# references to est_* (scripts\build_fw.ps1 has always done this).
ESTIM=sw/ps/estim.c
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
        die "arm-none-eabi-gcc not found: $ARM_GCC (set ARM_GCC=... or install the xPack toolchain; on native Windows use scripts/build_fw.ps1)"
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
    "$ARM_GCC" $CFLAGS -fsyntax-only "$SRC" || die "syntax check $SRC"
    # shellcheck disable=SC2086
    "$ARM_GCC" $CFLAGS -fsyntax-only "$ESTIM" || die "syntax check $ESTIM"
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
    echo "[v1] cc    $ESTIM"
    # shellcheck disable=SC2086
    "$ARM_GCC" $CFLAGS -c "$ESTIM" -o "$OUT/estim.o" || die "compile $ESTIM"
    echo "[v1] as    $START"
    "$ARM_GCC" -mcpu=cortex-a9 -marm -mfloat-abi=soft -c "$START" \
        -o "$OUT/start_ps_sd.o" || die "assemble $START"
    echo "[v1] link  $LD"
    # shellcheck disable=SC2086
    "$ARM_GCC" $LDFLAGS "$OUT/start_ps_sd.o" "$OUT/scope_v1.o" "$OUT/estim.o" \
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
    # Same sources and the same version triple as the ARM build, so the host
    # selftest validates exactly the constants that go into the firmware.
    # -lm: the ETS waveform path calls sin/cos, which MSVC gets from its CRT but
    # a POSIX gcc/clang only links with libm (this branch is the POSIX one).
    # shellcheck disable=SC2086
    "$HOST_CC" -std=c99 -Wall -Wextra -DSCOPE_HOST_TEST -Isw/ps \
        -DSCOPE_FW_VER=\"$FW_VER\" -DSCOPE_BIT_TAG=\"$BIT_TAG\" \
        -DSCOPE_XDC_VER=\"$XDC_VER\" \
        "$SRC" "$ESTIM" -o "$OUT/scope_v1_host" -lm || die "host build"
    "$OUT/scope_v1_host" || die "host selftest"
    echo "[v1] host selftest: PASS"
}

case "${1:-all}" in
    all|"")  syntax_only; build ;;
    syntax)  syntax_only ;;
    host)    host_test ;;
    clean)   rm -rf "$OUT"; echo "[v1] clean: $OUT removed" ;;
    *)       echo "usage: bash sw/build_v1.sh [all|syntax|host|clean]" >&2; exit 2 ;;
esac

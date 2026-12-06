#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p sw/build
CFLAGS=(-march=rv32im_zicsr_zifencei -mabi=ilp32 -O2 -ffreestanding -fno-builtin -fno-common -mno-relax -msmall-data-limit=0)
riscv64-unknown-elf-gcc "${CFLAGS[@]}" -c scope_selftest.c -o sw/build/scope.o
riscv64-unknown-elf-gcc "${CFLAGS[@]}" -c sw/crt0.S -o sw/build/crt0.o
riscv64-unknown-elf-gcc "${CFLAGS[@]}" -nostdlib -Wl,--gc-sections -T sw/link.ld sw/build/crt0.o sw/build/scope.o -o sw/build/scope.elf -lgcc
riscv64-unknown-elf-size sw/build/scope.elf
riscv64-unknown-elf-objdump -d sw/build/scope.elf > sw/build/scope.dis
riscv64-unknown-elf-objcopy -O binary -j .text sw/build/scope.elf sw/build/text.bin
riscv64-unknown-elf-objcopy -O binary -j .rodata -j .data sw/build/scope.elf sw/build/data.bin
python3 tools/elf_to_mem.py

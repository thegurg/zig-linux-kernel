#!/usr/bin/env bash
# Rebuild the checked-in user ELF fixtures.
#
# The kernel embeds src/user/demo.elf, src/user/proc.elf, src/user/m21.elf, and
# src/user/m22.elf with @embedFile. Run this script after editing a .S, .ld, or
# the Zig userland source, then commit the regenerated ELF together with the
# source change.
#
# demo and proc are hand-written assembly fixtures; m21 and m22 are freestanding
# Zig programs and need the pinned Zig toolchain on PATH (or ZIG set explicitly).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/src/user"
ZIG="${ZIG:-zig}"

build() {
  local name="$1"
  local obj="$SRC/$name.o"
  local elf="$SRC/$name.elf"
  local ld="$SRC/$name.ld"

  as --64 -o "$obj" "$SRC/$name.S"
  ld -m elf_x86_64 -nostdlib --build-id=none -T "$ld" -o "$elf" "$obj"
  rm -f "$obj"
  chmod 644 "$elf"

  readelf -h "$elf" >/dev/null
  echo "==> src/user/$name.elf"
  readelf -l "$elf"
}

build_zig() {
  local name="$1"
  local obj="$SRC/$name.o"
  local elf="$SRC/$name.elf"
  local ld="$SRC/$name.ld"

  "$ZIG" build-obj \
    -target x86_64-freestanding -O ReleaseSmall \
    -fno-stack-check -fno-unwind-tables \
    --dep abi -Mroot="$SRC/$name.zig" \
    -target x86_64-freestanding -O ReleaseSmall -Mabi="$ROOT/src/user_abi.zig" \
    -femit-bin="$obj"
  as --64 -o "$SRC/$name-start.o" "$SRC/${name}_start.S"
  ld -m elf_x86_64 -nostdlib --build-id=none -T "$ld" -o "$elf" "$SRC/$name-start.o" "$obj"
  rm -f "$obj" "$SRC/$name-start.o"
  chmod 644 "$elf"

  readelf -h "$elf" >/dev/null
  echo "==> src/user/$name.elf"
  readelf -l "$elf"
}

build demo
build proc
build_zig m21
build_zig m22

# Building

**Purpose:** explain how to build zig-kernel, what the build produces, and how
the QEMU harness is configured.

**Implementation status:** the build and run flow is **IMPLEMENTED** for the
current UEFI/Limine target.

## Requirements

| Requirement | Notes |
| --- | --- |
| Zig 0.17.0 | Pinned in [`.zig-version`](../../.zig-version). The examples assume `~/.local/opt/toolchain/zig-x86_64-linux-0.17.0` is on `PATH`. |
| Python 3 | Generates the M18 FAT disk and initramfs tar and runs the M19 DNS stub; standard library only. |
| QEMU (`qemu-system-x86_64`) | Used for both interactive runs and automated tests. |
| OVMF | Default paths: `/usr/share/edk2/x64/OVMF_CODE.4m.fd` and `/usr/share/edk2/x64/OVMF_VARS.4m.fd`. |
| Linux host (x86_64) | Development is QEMU-first. No root or `sudo` is required. |
| Vendored Limine | [`third_party/limine/BOOTX64.EFI`](../../third_party/limine/BOOTX64.EFI) is checked in. |

`mtools`, `xorriso`, and `losetup` are not required. The harness builds an ESP
directory and exposes it to QEMU as a synthesized FAT drive through `vvfat`.

## Quick start

```bash
export PATH=~/.local/opt/toolchain/zig-x86_64-linux-0.17.0:$PATH
zig build        # build the normal kernel (default: ReleaseSafe)
zig build run    # boot the kernel in QEMU, serial on stdio
zig build test   # host tests + QEMU smoke, fault, and fallback-boot tests
```

The default optimization mode is `ReleaseSafe`. Override it with:

```bash
zig build -Doptimize=Debug
zig build -Doptimize=ReleaseFast
zig build -Doptimize=ReleaseSmall
```

## Build configuration

[`build.zig`](../../build.zig) defines the target and module:

| Setting | Value |
| --- | --- |
| Target | `x86_64`, OS `freestanding`, ABI `none` |
| Code model | `.kernel` |
| Red zone | disabled |
| Stack check | disabled |
| Stack protector | disabled |
| Unwind tables | `.none` |
| PIC | disabled |
| Frame pointer omission | disabled (`omit_frame_pointer = false`) |
| LLVM backend | always enabled (`exe.use_llvm = true`) |
| Entry point | `_start` |
| Linker script | [`linker.ld`](../../linker.ld) |
| Assembly | [`interrupts.S`](../../src/arch/x86_64/interrupts.S), [`smp_entry.S`](../../src/arch/x86_64/smp_entry.S) |

LLVM is required because the self-hosted x86_64 backend in Zig 0.17 ignores
custom linker scripts.

The build creates five executables from the same `src/main.zig` root, passing
different `build_options`:

| Artifact | `exit_after_boot` | `test_page_fault` | `force_pit` | `test_panic` | Use |
| --- | --- | --- | --- | --- | --- |
| `zig-kernel` | `false` | `false` | `false` | `false` | Installed normal kernel; `zig build run`. |
| `zig-kernel-selftest` | `true` | `false` | `false` | `false` | Smoke tests; `zig build test`. |
| `zig-kernel-fault-test` | `false` | `true` | `false` | `false` | Deliberate `#PF`; `zig build test`. |
| `zig-kernel-fallback` | `false` | `false` | `true` | `false` | Forces the PIT timer path and the tick clocksource; `zig build test`. |
| `zig-kernel-panic-test` | `false` | `false` | `false` | `true` | Deliberate `@panic`; verifies the stack walk and per-CPU dump; `zig build test`. |

`zig build test` runs:

1. the host-side unit tests rooted at
   [`src/test_root.zig`](../../src/test_root.zig);
2. `bash tools/run.sh <selftest> --test`;
3. `bash tools/run.sh <fault-test> --test-fault`;
4. `bash tools/run.sh <fallback> --test-boot`;
5. `bash tools/run.sh <panic-test> --test-panic`.

The QEMU steps are marked as side-effecting so the build system does not treat
them as cacheable pure commands.

## QEMU harness

[`tools/run.sh`](../../tools/run.sh) accepts five forms:

```bash
tools/run.sh <kernel.elf>                # interactive, serial on stdio
tools/run.sh <kernel.elf> --test         # headless smoke test, exit code = verdict
tools/run.sh <kernel.elf> --test-fault   # headless fault test, expects a handled #PF
tools/run.sh <kernel.elf> --test-boot    # headless boot test, expects the PIT fallback
tools/run.sh <kernel.elf> --test-panic   # headless panic test, expects a stack/per-CPU dump
```

### Default QEMU configuration

| Option | Value |
| --- | --- |
| Machine | `q35` |
| Acceleration | KVM with `-cpu host` when `/dev/kvm` is readable and writable; otherwise TCG with `-cpu max` |
| CPUs | `-smp 4` by default |
| Memory | 256 MiB |
| Firmware | OVMF code (read-only) and a writable copy of OVMF vars |
| ESP | `-drive format=raw,file=fat:rw:$ESP,if=none,id=esp` plus `virtio-blk-pci,disable-legacy=on` |
| Test disk | `virtio-blk-pci,drive=blk0,disable-modern=on` backed by the generated FAT16 image |
| Network | `-netdev user,id=net0` plus `virtio-net-pci,netdev=net0,disable-modern=on` |
| Boot order | `c` |
| Exit device | `isa-debug-exit,iobase=0xf4,iosize=0x04` |
| Other | `-no-reboot`, `-display none` |

The script copies `BOOTX64.EFI`, `boot/limine.conf` (to both
`EFI/BOOT/limine.conf` and the ESP root), and the requested kernel image (as
`zig-kernel`) into a temporary ESP. It copies OVMF vars so the firmware can
write to them.

### Environment overrides

| Variable | Effect |
| --- | --- |
| `ZIG_KERNEL_SMP=N` | Sets the QEMU CPU count. Default is 4. |
| `ZIG_KERNEL_NO_KVM=1` | Forces TCG even when KVM is available. |
| `LIMINE_BIN` | Overrides the vendored Limine directory. |
| `OVMF_CODE` | Overrides the OVMF code image path. |
| `OVMF_VARS_SRC` | Overrides the OVMF vars template path. |
| `ZIG_KERNEL_SERIAL` | Overrides the QEMU serial backend (default `stdio`; for example `unix:/tmp/zk.sock,server=on,wait=on`). |

## Exit codes

[`isa-debug-exit`](../../src/arch/x86_64/qemu.zig) reports
`(value << 1) | 1`:

| Kernel value | QEMU status | Meaning |
| --- | --- | --- |
| `0x10` (`EXIT_SUCCESS`) | 33 | Selftest passed. |
| `0x11` (`EXIT_FAILURE`) | 35 | Fatal exception, panic, or expected fault-test exit. |
| — | 124 | Harness timeout: 90 seconds for smoke/fault, 20 seconds for fallback boot. |

The harness also inspects the serial log. See [testing](testing.md) for the
exact assertions.

## Formatting and hygiene

The project uses:

```bash
zig fmt --check build.zig src tools
git diff --check
bash -n tools/run.sh
python3 -m py_compile tools/mkdisk.py tools/mkinitramfs.py tools/dns_stub.py tools/genfont.py
```

All were part of the M23 validation and passed. Running `zig fmt` on
`build.zig`, `src`, and `tools` keeps the Zig sources formatted; `git diff
--check` catches trailing whitespace and conflict markers.

The test images embed `src/user/demo.elf` (M16), `src/user/proc.elf` (M17),
`src/user/m21.elf` (M21), and `src/user/m22.elf` (M22 and M23 applets). The first
two are assembly fixtures; the Zig-built images use the pinned toolchain. All
four ELFs are checked in, so a normal build does not need binutils. After editing
a `.S`, `.ld`, or the Zig source, regenerate the fixtures with:

```bash
export PATH=~/.local/opt/toolchain/zig-x86_64-linux-0.17.0:$PATH
tools/build-user.sh
```

The script uses host `as` and `ld`, prints the resulting program headers, and
leaves all fixtures ready to commit with the source change.

## M18 storage fixtures

`tools/run.sh` generates two fixtures per run:

```bash
python3 tools/mkdisk.py /tmp/disk.img --init-elf src/user/proc.elf
python3 tools/mkinitramfs.py /tmp/initramfs.tar
```

The disk is a 4 MiB FAT16 volume with `HELLO.TXT`, `BIG.BIN`,
`SUB/NESTED.TXT`, and `INIT.ELF`. The tar contains `HELLO.TXT` and
`SUB/NESTED.TXT` and is passed to the kernel as a Limine module. Neither script
needs root, loop devices, `mtools`, `xorriso`, or `losetup`.

QEMU receives two virtio-blk devices. The ESP (the synthesized vvfat drive that
Limine boots from) is created with `disable-legacy=on`, so it appears as a
modern device and the kernel's legacy scan ignores it. The generated test disk
is created with `disable-modern=on`, so it keeps the legacy `0x1001` device ID
and an I/O BAR that the polling driver understands. The kernel writes one
scratch sector at the end of the generated image; the image is regenerated for
every run.

## M19 network fixtures

The network path uses QEMU user-mode networking:

```text
-netdev user,id=net0
-device virtio-net-pci,netdev=net0,disable-modern=on
```

The guest is statically configured as `10.0.2.15/24` with gateway `10.0.2.2`
and DNS `10.0.2.3`; these are QEMU's defaults. For the smoke test the harness
starts a deterministic DNS responder on the host:

```bash
python3 tools/dns_stub.py --port 5353
```

QEMU user networking maps the guest's `10.0.2.2` host alias to the host, so the
guest's query reaches the stub and the expected `93.184.216.34` answer is
parsed. The stub is started only for `--test`, not for interactive runs.

## Troubleshooting

### Missing tools or firmware

`tools/run.sh` checks the kernel image, `BOOTX64.EFI`, OVMF code, and OVMF vars
before doing any work. It prints `run.sh: missing <path>` and exits 1 if any are
absent. Override the OVMF paths if the host stores them elsewhere.

### KVM unavailable or unstable

If `/dev/kvm` is not readable and writable, the harness automatically uses TCG.
Force TCG with `ZIG_KERNEL_NO_KVM=1` to reproduce emulator-only behavior. On
some nested-KVM hosts, `ldmxcsr` has been observed to fault; the kernel leaves
`MXCSR` at its reset value rather than programming it.

KVM hides the invariant-TSC CPUID bit by default. When `/proc/cpuinfo`
advertises `nonstop_tsc`, `tools/run.sh` requests `-cpu host,+invtsc` so the TSC
clocksource is actually exercised. TCG does not support `invtsc`, so a TCG run
logs `source=ticks reason=non_invariant` and validates the fallback path.

### Exercising a non-default CPU count

[`tools/run.sh`](../../tools/run.sh) reads `ZIG_KERNEL_SMP` (default 4) and uses
the same value for QEMU's `-smp` argument and for the expected
`smp: cpus=<N>` smoke marker. For example:

```bash
ZIG_KERNEL_SMP=2 zig build test
ZIG_KERNEL_SMP=1 zig build test
```

Both were verified during the pre-M11 bugfix pass. `ZIG_KERNEL_SMP=1` exercises
the no-AP path; `2` through `8` exercise AP bring-up and the SMP stress test.

### Interactive run appears to hang

The normal kernel is designed to stay alive after boot and hand control to the
idle task (and the serial shell task), so `tools/run.sh` without a test mode does
not return on its own. Use `Ctrl-C` or the QEMU monitor to stop it. In selftest
mode, a 120-second timeout turns a hang into status 124; fault and panic modes
use 35 seconds; the fallback-boot mode expects the idle timeout and uses 20
seconds.

## Implementation status

| Feature | Status | Notes |
| --- | --- | --- |
| Reproducible Zig build | **IMPLEMENTED** | Pinned Zig version, vendored Limine. |
| Normal/selftest/fault/fallback/panic variants | **IMPLEMENTED** | Built from the same root. |
| UEFI QEMU harness without root | **IMPLEMENTED** | `vvfat` ESP; no mtools/xorriso/losetup. |
| KVM with TCG fallback | **IMPLEMENTED** | Selected from `/dev/kvm` access. |
| Dynamic smoke-test CPU assertion | **IMPLEMENTED** | Derived from `ZIG_KERNEL_SMP`; verified with 1, 2, and 4 CPUs. |
| Fallback-boot assertion | **IMPLEMENTED** | `force_pit` image must log the PIT timer and idle transition. |
| Panic-test assertion | **IMPLEMENTED** | Dedicated `test_panic` image must log the stack walk and per-CPU dump. |
| Embedded user fixtures | **IMPLEMENTED** | `src/user/demo.elf` and `src/user/proc.elf` are checked in and regenerated by `tools/build-user.sh`. |
| Generated storage fixtures | **IMPLEMENTED** | `tools/mkdisk.py` and `tools/mkinitramfs.py` build the FAT16 disk and ustar module with the Python standard library. |
| QEMU user-mode network | **IMPLEMENTED** | Legacy virtio-net device plus a deterministic host DNS stub for the smoke test. |
| BIOS image | **PLANNED** | Not produced. |

## Related documentation

- [Documentation index](../README.md)
- [Boot and early bring-up](../architecture/boot.md)
- [Testing](testing.md)
- [Technical debt](technical-debt.md)
- [Project README](../../README.md)

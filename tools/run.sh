#!/usr/bin/env bash
# Boot the kernel in QEMU through Limine (UEFI).
#
# Usage:
#   tools/run.sh <kernel.elf>                interactive, serial on stdio
#   tools/run.sh <kernel.elf> --test         headless smoke test, exit code = verdict
#   tools/run.sh <kernel.elf> --test-fault   headless fault test, expects a handled #PF
#   tools/run.sh <kernel.elf> --test-boot    headless boot test, checks the fallback timer
#   tools/run.sh <kernel.elf> --test-panic   headless panic test, expects a stack/per-CPU dump
#
# The ESP is exposed to QEMU as a synthesized FAT (vvfat) drive backed by a
# directory, so no root, loop devices, mtools or ISO tooling are required. M18
# adds a generated FAT16 disk on a second (legacy) virtio-blk device and a
# Limine-module initramfs tar; both are built with Python's standard library.

set -euo pipefail

KERNEL="${1:?usage: run.sh <kernel.elf> [--test|--test-fault|--test-boot|--test-panic]}"
MODE=run
case "${2:-}" in
  --test) MODE=smoke ;;
  --test-fault) MODE=fault ;;
  --test-boot) MODE=boot ;;
  --test-panic) MODE=panic ;;
  "") ;;
  *) echo "run.sh: unknown mode: ${2:-}" >&2; exit 2 ;;
esac

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SMP="${ZIG_KERNEL_SMP:-4}"
LIMINE_BIN="${LIMINE_BIN:-$ROOT/third_party/limine}"
OVMF_CODE="${OVMF_CODE:-/usr/share/edk2/x64/OVMF_CODE.4m.fd}"
OVMF_VARS_SRC="${OVMF_VARS_SRC:-/usr/share/edk2/x64/OVMF_VARS.4m.fd}"

# The cross-CPU time probe needs an AP. A single-CPU run logs an explicit skip
# marker instead of the skew/sleep line.
has_m15_cross_cpu() {
  if [ "$SMP" -le 1 ]; then
    grep -q "m15: cross-cpu skipped cpus=1" "$WORK/serial.log"
  else
    grep -q "m15: cross-cpu skew_ns=.* sleep_ns=.* tolerance_ns=" "$WORK/serial.log"
  fi
}

has_m20_nmi() {
  if [ "$SMP" -le 1 ]; then
    grep -q "m20: nmi skipped cpus=1" "$WORK/serial.log"
  else
    grep -qE "m20: nmi target=[0-9]+ count=[0-9]+ total=[0-9]+ rip=0x[0-9a-f]+ ticks=[0-9]+->[0-9]+" "$WORK/serial.log"
  fi
}

has_m20_migration() {
  if [ "$SMP" -le 1 ]; then
    grep -q "m20: migration skipped cpus=1" "$WORK/serial.log"
  else
    grep -qE "m20: migration workers=4 observed_cpus=[2-9] migrations=[1-9][0-9]* mask=0x[0-9a-f]+" "$WORK/serial.log"
  fi
}

missing=0
for f in "$KERNEL" "$LIMINE_BIN/BOOTX64.EFI" "$OVMF_CODE" "$OVMF_VARS_SRC" "$ROOT/src/user/proc.elf" "$ROOT/src/user/m21.elf" "$ROOT/src/user/m22.elf"; do
  if [ ! -e "$f" ]; then echo "run.sh: missing $f" >&2; missing=1; fi
done
[ $missing -eq 0 ] || exit 1

WORK="$(mktemp -d /tmp/zig-kernel.XXXXXX)"
DNS_STUB_PID=""
cleanup() {
  if [ -n "$DNS_STUB_PID" ]; then
    kill "$DNS_STUB_PID" 2>/dev/null || true
    wait "$DNS_STUB_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

ESP="$WORK/esp"
mkdir -p "$ESP/EFI/BOOT"
cp "$LIMINE_BIN/BOOTX64.EFI" "$ESP/EFI/BOOT/BOOTX64.EFI"
cp "$ROOT/boot/limine.conf" "$ESP/EFI/BOOT/limine.conf"
cp "$ROOT/boot/limine.conf" "$ESP/limine.conf"
cp "$KERNEL" "$ESP/zig-kernel"

# M18 fixtures: a FAT16 disk served by legacy virtio-blk and a Limine-module
# initramfs. Both are generated per run so no binary images live in the tree.
python3 "$ROOT/tools/mkdisk.py" "$WORK/disk.img" --init-elf "$ROOT/src/user/proc.elf"
python3 "$ROOT/tools/mkinitramfs.py" "$WORK/initramfs.tar"
cp "$WORK/initramfs.tar" "$ESP/initramfs.tar"

cp "$OVMF_VARS_SRC" "$WORK/OVMF_VARS.fd"
chmod u+w "$WORK/OVMF_VARS.fd"

ACCEL=(-accel tcg -cpu max)
if [ -r /dev/kvm ] && [ -w /dev/kvm ] && [ "${ZIG_KERNEL_NO_KVM:-0}" != "1" ]; then
  # KVM hides the invariant-TSC CPUID bit by default for migration safety. On a
  # host that advertises nonstop_tsc, expose it so the TSC clocksource path is
  # actually tested instead of only the tick fallback.
  if grep -qw nonstop_tsc /proc/cpuinfo 2>/dev/null; then
    ACCEL=(-accel kvm -cpu host,+invtsc)
  else
    ACCEL=(-accel kvm -cpu host)
  fi
fi

# The M19 smoke test sends a DNS query to the host alias through QEMU user
# networking. A fixed local responder makes the result deterministic even when
# the host has no resolver or internet access.
if [ "$MODE" = "smoke" ]; then
  python3 "$ROOT/tools/dns_stub.py" --port 5353 >"$WORK/dns-stub.log" 2>&1 &
  DNS_STUB_PID=$!
  sleep 0.3
fi

QEMU=(
  qemu-system-x86_64
  -machine q35
  "${ACCEL[@]}"
  -smp "$SMP"
  -m 256M
  -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE"
  -drive "if=pflash,format=raw,file=$WORK/OVMF_VARS.fd"
  -drive "format=raw,file=fat:rw:$ESP,if=none,id=esp"
  -device virtio-blk-pci,drive=esp,disable-legacy=on
  -drive "format=raw,file=$WORK/disk.img,if=none,id=blk0"
  -device virtio-blk-pci,drive=blk0,disable-modern=on
  -netdev user,id=net0
  -device virtio-net-pci,netdev=net0,disable-modern=on
  -boot order=c
  -device isa-debug-exit,iobase=0xf4,iosize=0x04
  -monitor none
  -no-reboot
  -display none
)

if [ "$MODE" != "run" ]; then
  TIMEOUT=120
  if [ "$MODE" = "boot" ] || [ "$MODE" = "panic" ]; then TIMEOUT=30; fi
  set +e
  timeout "$TIMEOUT" "${QEMU[@]}" -serial "file:$WORK/serial.log"
  status=$?
  set -e
  if [ -f "$WORK/serial.log" ]; then
    sed -e 's/\r$//' "$WORK/serial.log"
  fi

  if [ "$MODE" = "smoke" ]; then
    # isa-debug-exit reports (value << 1) | 1: 0x10 -> 33, 0x11 -> 35.
    case $status in
      33)
        if grep -q "returned from int3" "$WORK/serial.log" &&
           grep -q "M15 checks passed" "$WORK/serial.log" &&
           grep -q "m15: tsc supported=.* invariant=.* calibrated=.* hz=.* source=.*" "$WORK/serial.log" &&
           grep -q "m15: rate_ns=.* expected_ns=.* tolerance_ns=" "$WORK/serial.log" &&
           has_m15_cross_cpu &&
           grep -q "m15: deadlines pushes=.* pops=.*" "$WORK/serial.log" &&
           grep -q "m15: join joined=joined/42 already=already_finished/7 twice=invalid timeout=timeout retry=joined/9" "$WORK/serial.log" &&
           grep -q "m15: priority order=2,1,0" "$WORK/serial.log" &&
           grep -q "m15: fallback source=ticks monotonic=1" "$WORK/serial.log" &&
           grep -q "M16 checks passed" "$WORK/serial.log" &&
           grep -q "m16: user write ok" "$WORK/serial.log" &&
           grep -q "m16: user sleep ok" "$WORK/serial.log" &&
           grep -q "m16: user exit status=42" "$WORK/serial.log" &&
           grep -q "m16: user null fault status=-15" "$WORK/serial.log" &&
           grep -q "m16: isolation data a=161 b=178" "$WORK/serial.log" &&
           grep -q "m16: isolation extra holder=126 probe=-15" "$WORK/serial.log" &&
           grep -qE "m16: preemption counters=[0-9]+,[0-9]+ ticks=[0-9]+" "$WORK/serial.log" &&
           grep -q "m16: user badptr rejected" "$WORK/serial.log" &&
           grep -q "m16: user badptr status=0" "$WORK/serial.log" &&
           grep -q "m16: aspace created=9 destroyed=9" "$WORK/serial.log" &&
           grep -q "M17 checks passed" "$WORK/serial.log" &&
           grep -q "M18 checks passed" "$WORK/serial.log" &&
           grep -q "M19 checks passed" "$WORK/serial.log" &&
           grep -q "m19: pci devices=" "$WORK/serial.log" &&
           grep -q "m19: pci virtio-net bus=.* io=0x.* irq=" "$WORK/serial.log" &&
           grep -qE "m19: virtio-net mac=([0-9a-f]{2}:){5}[0-9a-f]{2} rxq=[0-9]+ txq=[0-9]+ io=0x[0-9a-f]+ ring_pages=[0-9]+/[0-9]+" "$WORK/serial.log" &&
           grep -q "m19: ipv4 address=10.0.2.15 gateway=10.0.2.2 dns=10.0.2.3" "$WORK/serial.log" &&
           grep -q "m19: arp gateway mac=" "$WORK/serial.log" &&
           grep -q "m19: icmp echo reply gateway=10.0.2.2" "$WORK/serial.log" &&
           grep -q "m19: icmp loopback reply=1" "$WORK/serial.log" &&
           grep -q "m19: udp loopback port=49160 bytes=21" "$WORK/serial.log" &&
           grep -q "m19: dns query name=example.com status=ok address=93.184.216.34" "$WORK/serial.log" &&
           grep -q "M20 checks passed" "$WORK/serial.log" &&
           grep -q "M21 checks passed" "$WORK/serial.log" &&
           grep -q "m21: user start" "$WORK/serial.log" &&
           grep -q "m21: user fd ok" "$WORK/serial.log" &&
           grep -q "m21: user stat ok" "$WORK/serial.log" &&
           grep -q "m21: user brk ok" "$WORK/serial.log" &&
           grep -q "m21: user mmap ok" "$WORK/serial.log" &&
           grep -q "m21: user checks passed" "$WORK/serial.log" &&
           grep -qE "m21: user status=0 reap=reaped pid=[0-9]+" "$WORK/serial.log" &&
           grep -q "M22 checks passed" "$WORK/serial.log" &&
           grep -q "m22: user start" "$WORK/serial.log" &&
           grep -q "m22: fs create ok" "$WORK/serial.log" &&
           grep -q "m22: fs write ok" "$WORK/serial.log" &&
           grep -q "m22: fs read ok" "$WORK/serial.log" &&
           grep -q "m22: fs stat ok" "$WORK/serial.log" &&
           grep -q "m22: fs append ok" "$WORK/serial.log" &&
           grep -q "m22: fs truncate ok" "$WORK/serial.log" &&
           grep -q "m22: fs readdir ok" "$WORK/serial.log" &&
           grep -q "m22: fs unlink ok" "$WORK/serial.log" &&
           grep -q "m22: fs rofs ok" "$WORK/serial.log" &&
           grep -q "m22: spawn cat ok" "$WORK/serial.log" &&
           grep -q "m22: spawn ls ok" "$WORK/serial.log" &&
           grep -q "m22: spawn ok" "$WORK/serial.log" &&
           grep -q "m22: checks passed" "$WORK/serial.log" &&
           grep -q "welcome to zig-kernel" "$WORK/serial.log" &&
           grep -q "ls: bin/" "$WORK/serial.log" &&
           grep -qE "m22: root mounts=3 applet_bytes=[0-9]+ status=0 reap=reaped pid=[0-9]+" "$WORK/serial.log" &&
           grep -q "M23 checks passed" "$WORK/serial.log" &&
           grep -q "m23: user start" "$WORK/serial.log" &&
           grep -q "m23: pipe roundtrip ok" "$WORK/serial.log" &&
           grep -q "m23: pipe eof ok" "$WORK/serial.log" &&
           grep -q "m23: pipe epipe ok" "$WORK/serial.log" &&
           grep -q "m23: dup2 redirect ok" "$WORK/serial.log" &&
           grep -q "m23: pipe blocking ok" "$WORK/serial.log" &&
           grep -q "m23: shell pipeline ok" "$WORK/serial.log" &&
           grep -q "m23: shell redirection ok" "$WORK/serial.log" &&
           grep -q "m23: checks passed" "$WORK/serial.log" &&
           grep -qE "m23: applet_bytes=[0-9]+ status=0 reap=reaped pid=[0-9]+ pipes=0" "$WORK/serial.log" &&
           grep -q "shell: help commands=8" "$WORK/serial.log" &&
           grep -q "shell: mem total_pages=" "$WORK/serial.log" &&
           grep -q "shell: cpus online=" "$WORK/serial.log" &&
           grep -q "shell: time source=" "$WORK/serial.log" &&
           grep -q "shell: pci devices=" "$WORK/serial.log" &&
           grep -q "shell: mounts count=" "$WORK/serial.log" &&
           grep -q "shell: net configured=1" "$WORK/serial.log" &&
           grep -q "shell: ps tasks=" "$WORK/serial.log" &&
           grep -q "shell: script done" "$WORK/serial.log" &&
           grep -q "m20: failure injection pmm=ok vmm=ok heap=ok" "$WORK/serial.log" &&
           has_m20_nmi &&
           has_m20_migration &&
           grep -qE "m20: stress workers=4 user=1 errors=0 tlb=[0-9]+ free_pages=[0-9]+->[0-9]+" "$WORK/serial.log" &&
           grep -q "m18: pci devices=" "$WORK/serial.log" &&
           grep -q "m18: pci virtio-blk bus=.* io=0x.* irq=" "$WORK/serial.log" &&
           grep -qE "m18: virtio-blk sectors=[0-9]+ queue=[0-9]+ io=0x[0-9a-f]+ ring_pages=[0-9]+" "$WORK/serial.log" &&
           grep -q "m18: sector read lba=0 signature=ok oem=ZIGKERNL" "$WORK/serial.log" &&
           grep -q "m18: sector write/read lba=.* bytes=512 ok" "$WORK/serial.log" &&
           grep -q "m18: fat type=fat16 clusters=.* root_cluster=0 cluster_bytes=512" "$WORK/serial.log" &&
           grep -q "m18: vfs fat read file=/fat/HELLO.TXT bytes=15" "$WORK/serial.log" &&
           grep -q "m18: vfs nested read file=/fat/SUB/NESTED.TXT bytes=20" "$WORK/serial.log" &&
           grep -q "m18: vfs cluster chain bytes=1300 ok" "$WORK/serial.log" &&
           grep -qE "m18: initramfs bytes=[0-9]+ file_bytes=21" "$WORK/serial.log" &&
           grep -q "m18: init from fat status=42 reap=reaped pid=.*" "$WORK/serial.log" &&
           grep -q "m17: proc argv=init,basic env=M18=1" "$WORK/serial.log" &&
           grep -q "m17: proc argv=m17proc,basic env=M17=1" "$WORK/serial.log" &&
           grep -qE "m17: argv status=42 pid=[0-9]+ gen=[0-9]+" "$WORK/serial.log" &&
           grep -q "m17: concurrent statuses=42,43" "$WORK/serial.log" &&
           grep -q "m17: wait timeout=timeout retry=exited/43" "$WORK/serial.log" &&
           grep -q "m17: generation advanced=1 stale=invalid" "$WORK/serial.log" &&
           grep -q "m17: nx fault status=-15 sibling=44" "$WORK/serial.log" &&
           grep -q "m17: guard fault status=-15 sibling=44" "$WORK/serial.log" &&
           grep -q "m17: bad loads rejected=4" "$WORK/serial.log" &&
           grep -qE "m17: reclaim aspaces created=[0-9]+ destroyed=[0-9]+ free_pages_match=1" "$WORK/serial.log" &&
           grep -qE "m17: process table slots=0 live=0 spawned=[0-9]+ reaped=[0-9]+" "$WORK/serial.log" &&
           grep -q "M14 checks passed" "$WORK/serial.log" &&
           grep -q "M13 checks passed" "$WORK/serial.log" &&
           grep -q "M12 checks passed" "$WORK/serial.log" &&
           grep -q "M11 checks passed" "$WORK/serial.log" &&
           grep -q "acpi: madt revision=.* cpus=.* ioapics=.* isos=" "$WORK/serial.log" &&
           grep -q "ioapic: id=.* version=.* entries=.* gsi_base=" "$WORK/serial.log" &&
           grep -q "acpi: madt cpus matched limine=" "$WORK/serial.log" &&
           grep -q "m14: irq0 gsi=.* polarity=.* trigger=.* overridden=" "$WORK/serial.log" &&
           grep -q "m14: ioapic ticks=" "$WORK/serial.log" &&
           grep -q "m14: cpu0 sleep ticks=" "$WORK/serial.log" &&
           grep -q "m14: cpu0 preempted=1" "$WORK/serial.log" &&
           grep -q "timer: source=lapic" "$WORK/serial.log" &&
           grep -q "timer: per-cpu ticks=.*sleepers=.*preempted=1" "$WORK/serial.log" &&
           grep -q "heap: concurrent allocs=.*errors=0" "$WORK/serial.log" &&
           grep -q "tlb: irq-off=1" "$WORK/serial.log" &&
           grep -q "concurrent shootdowns=" "$WORK/serial.log" &&
           grep -q "M9 checks passed" "$WORK/serial.log" &&
           grep -q "M8 checks passed" "$WORK/serial.log" &&
           grep -q "M7 checks passed" "$WORK/serial.log" &&
           grep -q "M6 checks passed" "$WORK/serial.log" &&
           grep -q "M5 checks passed" "$WORK/serial.log" &&
           grep -q "M4 checks passed" "$WORK/serial.log" &&
           grep -q "M3 checks passed" "$WORK/serial.log" &&
           grep -q "M2 checks passed" "$WORK/serial.log" &&
           grep -q "M1c checks passed" "$WORK/serial.log" &&
           grep -q "PMM checks passed" "$WORK/serial.log" &&
           grep -q "VMM checks passed" "$WORK/serial.log" &&
           grep -q "heap checks passed" "$WORK/serial.log" &&
           grep -q "timer checks passed" "$WORK/serial.log" &&
           grep -q "scheduler checks passed" "$WORK/serial.log" &&
           grep -q "lifecycle checks passed" "$WORK/serial.log" &&
           grep -q "sleep checks passed" "$WORK/serial.log" &&
           grep -q "block checks passed" "$WORK/serial.log" &&
           grep -q "waitq checks passed" "$WORK/serial.log" &&
           grep -q "timed checks passed" "$WORK/serial.log" &&
           grep -q "mutex checks passed" "$WORK/serial.log" &&
           grep -q "cond checks passed" "$WORK/serial.log" &&
           grep -q "fpu checks passed" "$WORK/serial.log" &&
           grep -q "smp: cpus=$SMP" "$WORK/serial.log" &&
           grep -q "cross-cpu wake=1" "$WORK/serial.log" &&
           grep -q "ap exception=1" "$WORK/serial.log" &&
           grep -q "nested locks=1" "$WORK/serial.log" &&
           grep -q "smp checks passed" "$WORK/serial.log"; then
          exit 0
        fi
        echo "run.sh: selftest exited successfully but the expected log is missing" >&2
        exit 1
        ;;
      35) echo "run.sh: kernel panic" >&2; exit 1 ;;
      124) echo "run.sh: timed out waiting for kernel" >&2; exit 1 ;;
      *) echo "run.sh: unexpected QEMU exit status $status" >&2; exit 1 ;;
    esac
  fi

  if [ "$MODE" = "boot" ]; then
    # The normal kernel idles after boot, so the timeout is expected. Assert
    # that boot reached the forced PIT fallback and handed control to idle.
    if grep -q "timer: source=pit" "$WORK/serial.log" &&
       grep -q "scheduler: boot task exiting to idle" "$WORK/serial.log"; then
      exit 0
    fi
    echo "run.sh: fallback boot did not reach the PIT timer path" >&2
    exit 1
  fi

  if [ "$MODE" = "panic" ]; then
    case $status in
      35)
        if grep -q "selftest: triggering panic diagnostics" "$WORK/serial.log" &&
           grep -q "\\[panic\\] M20 panic test" "$WORK/serial.log" &&
           grep -q "panic: current cpu=0" "$WORK/serial.log" &&
           grep -q "panic: per-cpu dump" "$WORK/serial.log" &&
           grep -qE "panic: cpu=0 lapic=[0-9]+ online=1 ticks=[0-9]+ task=[0-9]+ name=" "$WORK/serial.log" &&
           grep -q "panic: stack" "$WORK/serial.log" &&
           grep -qE "panic: frame=[0-9]+ rip=0x[0-9a-f]+" "$WORK/serial.log" &&
           grep -qE "panic: frames=[1-9][0-9]*" "$WORK/serial.log"; then
          exit 0
        fi
        echo "run.sh: panic test exited with 35 but the expected diagnostics are missing" >&2
        exit 1
        ;;
      124) echo "run.sh: timed out waiting for kernel" >&2; exit 1 ;;
      *) echo "run.sh: unexpected QEMU exit status $status for panic test" >&2; exit 1 ;;
    esac
  fi

  # Fault test: the kernel must catch #PF, report CR2 and exit through
  # isa-debug-exit with the failure code (35).
  case $status in
    35)
      if grep -q "vector 14: #PF" "$WORK/serial.log" &&
         grep -q "cr2=0x0" "$WORK/serial.log"; then
        exit 0
      fi
      echo "run.sh: fault test exited with 35 but the expected #PF log is missing" >&2
      exit 1
      ;;
    124) echo "run.sh: timed out waiting for kernel" >&2; exit 1 ;;
    *) echo "run.sh: unexpected QEMU exit status $status for fault test" >&2; exit 1 ;;
  esac
fi

exec "${QEMU[@]}" -serial "${ZIG_KERNEL_SERIAL:-stdio}"

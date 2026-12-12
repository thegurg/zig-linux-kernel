# Testing

**Purpose:** describe the host tests, the QEMU selftest, the fault test, the
fallback boot test, the panic test, the harness assertions, and the validation
recorded for M23.

**Implementation status:** the test flow is **IMPLEMENTED** and is the required
verification path for each milestone. Coverage gaps are documented below and in
[technical debt](technical-debt.md).

## Test layers

| Layer | Command | What it proves |
| --- | --- | --- |
| Host unit tests | part of `zig build test` | The host harness, Limine bindings, and the pure FAT/tar/VFS and network packet modules run. |
| QEMU selftest | `tools/run.sh <selftest> --test` | Boot, memory, interrupts, per-CPU scheduling, per-CPU timers, ACPI/IOAPIC delivery, synchronization, FPU, LAPIC/IPIs, concurrent allocation, TLB-shootdown, storage, networking, shell, panic diagnostics, NMI delivery, migration, failure injection, mixed stress, the writable RAM root, directory/write syscalls, `spawn`/`wait`, pipes, descriptor inheritance, and the userland work together. |
| QEMU fault test | `tools/run.sh <fault-test> --test-fault` | The `#PF` gate, `CR2` reporting, and fatal-exception exit path work. |
| QEMU fallback boot | `tools/run.sh <fallback> --test-boot` | A `force_pit` image reaches the legacy PIT timer path and the idle transition. |
| QEMU panic test | `tools/run.sh <panic-test> --test-panic` | The frame-pointer stack walk, per-CPU dump, and panic exit path work. |

`zig build test` runs all five. It builds the selftest, fault-test, fallback, and
panic-test images with the same optimization mode as the normal build (default
`ReleaseSafe`).

## Host unit tests

The host test root is [`src/test_root.zig`](../../src/test_root.zig):

```zig
const std = @import("std");

test {
    _ = @import("limine.zig");
    _ = @import("fs/block.zig");
    _ = @import("fs/fat.zig");
    _ = @import("fs/ramfs.zig");
    _ = @import("fs/tar.zig");
    _ = @import("fs/vfs.zig");
    _ = @import("net/arp.zig");
    _ = @import("net/checksum.zig");
    _ = @import("net/dns.zig");
    _ = @import("net/ethernet.zig");
    _ = @import("net/icmp.zig");
    _ = @import("net/ipv4.zig");
    _ = @import("net/udp.zig");
    _ = @import("pipe_ring.zig");
}

test "host test harness works" {
    try std.testing.expectEqual(@as(u32, 42), 40 + 2);
}
```

Importing a module from a test block pulls its `test` declarations into the same
test binary. Only pure, platform-independent modules may be imported there;
kernel subsystems are exercised through QEMU because they depend on x86_64 state
and devices. The host test run currently executes thirty tests: the harness and
Limine marker checks, four FAT16/FAT32 tests that build images in memory, two
tar tests, two VFS mount/offset tests, one RAM-filesystem path-normalization
test, three pipe-ring tests, and fifteen network tests covering Ethernet
framing, ARP, IPv4, ICMP, UDP, checksums, and DNS encoding and answer
decompression.

## QEMU selftest

The selftest image is built with `exit_after_boot = true`. After boot and SMP
initialization, `kmain` runs the checks in this order.

| Check | Log marker(s) | Behavior |
| --- | --- | --- |
| PMM | `PMM checks passed` | Allocates four pages; checks alignment, range, distinctness, free count, reuse, double-free rejection, misaligned free rejection, out-of-range free rejection, and zero-page rejection. |
| VMM | `VMM checks passed` | Verifies active paging, current PML4, kernel translation, framebuffer translation, HHDM write/read through a mapped page, map/unmap behavior, and misaligned/already-mapped rejection. |
| Heap | `heap checks passed` | Allocates aligned blocks, verifies non-overlap and contents, frees and reuses a block, uses the `std.mem.Allocator` adapter, rejects an oversized allocation, and checks final counters. |
| M1c | `M1c checks passed` | Summarizes the memory layer checks. |
| M2 timer/scheduler | `timer checks passed`, `scheduler checks passed`, `M2 checks passed` | Programs the PIT at 100 Hz, waits for at least 30 ticks while two workers yield/exit, and checks both counters and the finished count. |
| M3 lifecycle | `lifecycle checks passed`, `M3 checks passed` | Creates a third worker in a finished slot and verifies it runs. |
| M4 sleep | `sleep checks passed`, `M4 checks passed` | Sleeps for 5 ticks and checks the deadline elapsed and the worker ran. |
| M5 block/wake | `block checks passed`, `M5 checks passed` | Waits for the worker to block, wakes it explicitly, and checks it ran twice. |
| M6 wait queue | `waitq checks passed`, `M6 checks passed` | Waits for a worker to block on a `WaitQueue`, calls `wakeOne`, and checks it ran twice. |
| M7 timed wait | `timed checks passed`, `M7 checks passed` | Verifies the timeout path without a signal, then the signaled path before the deadline. |
| M8 mutex | `mutex checks passed` | Two workers serialize a critical section across a yield; checks value, completion count, and zero overlap. |
| M8 condition | `cond checks passed`, `M8 checks passed` | A waiter and signaller handshake through a condition variable and associated mutex. |
| M9 FPU | `fpu checks passed`, `M9 checks passed` | Two tasks keep distinct XMM0 patterns across a cooperative yield and interleave. |
| M11 SMP workers | `smp: cpus=<ZIG_KERNEL_SMP>`, `smp: cpus=..., aps=..., online=..., counter=..., expected=..., overlap=0` | Starts the APs, creates a pinned scheduler task per AP, runs the 100,000-iteration-per-CPU spinlock workload on every CPU, and checks online count, counter total, and zero overlap. |
| M11 cross-CPU wake | `smp: cross-cpu wake=1` | A task blocked on CPU 1 is woken from the BSP via a reschedule IPI and completes on CPU 1. |
| M11 AP exception/FPU | `smp: cross-cpu wake=1, ap exception=1, tlb=1, nested locks=1` | An AP task preserves XMM5 across `int3`; `int3` returns. |
| M11 TLB shootdown | `tlb: shootdowns=<n>` | Maps and unmaps a test page after APs are online and checks the shootdown counter increased. |
| M11 nested locks | `nested locks=1` | Nested `IrqSpinLock` guards disable interrupts while held and restore the outer state on release. |
| M11 result | `M11 checks passed` | The scheduler/SMP group completed. |
| M12 concurrent heap | `heap: concurrent allocs=<n>, errors=0` | Every CPU allocates, writes, verifies, and frees blocks concurrently. The count is 1,000 per online CPU (BSP included). |
| M12 IRQ-off TLB | `tlb: irq-off=1` | A CPU disables interrupts, the BSP unmaps a page, and the shootdown completes only after that CPU enables interrupts and services the pending IPI. |
| M12 concurrent TLB | `tlb: irq-off=1, concurrent shootdowns=<n>, errors=0` | Every AP maps and unmaps a private page concurrently; the reported count is the number of shootdowns issued with zero errors. |
| M13 AP sleep | `timer: per-cpu ticks=<n>, sleepers=<aps>, ...` | One sleeper per AP records its CPU's tick counter, sleeps for 3 ticks, and records the delta; the selftest requires the summed deltas to reach 3 ticks per AP, proving the AP LAPIC timer fires and wakes local deadlines. |
| M13 AP preemption | `preempted=1` | Two CPU-bound tasks pinned to CPU 1 each observe the other's counter while both are still running, which requires timer-driven preemption. |
| M13 result | `timer: per-cpu ticks=..., sleepers=..., preempted=1`, `M13 checks passed` | The per-CPU timer group completed with the expected sleeper count and preemption. |
| M14 ACPI/MADT | `acpi: madt revision=...`, `acpi: madt cpus matched limine=...` | ACPI is ready, the MADT CPU count matches Limine, and the BSP LAPIC ID is present. |
| M14 ISO route | `m14: irq0 gsi=..., polarity=..., trigger=..., overridden=...` | IRQ0 is resolved through the MADT ISO rather than a hardcoded GSI. |
| M14 IOAPIC readback | `ioapic: id=... version=... entries=... gsi_base=...`, `m14: ioapic entry low=... high=...` | The IOAPIC is mapped and the redirection entry has vector 242, the BSP destination, the ISO polarity/trigger, and no mask bit. |
| M14 IOAPIC delivery | `m14: ioapic ticks=5` | PIT IRQ0 routed through the IOAPIC reaches vector 242 and is acknowledged with a LAPIC EOI; the pin is then masked and checked. |
| M14 CPU 0 timer | `timer: source=lapic`, `m14: cpu0 sleep ticks=5`, `m14: cpu0 preempted=1` | CPU 0's LAPIC timer wakes a local sleeper and preempts two CPU-bound tasks. |
| M14 result | `M14 checks passed` | The ACPI/IOAPIC/CPU 0 timer group completed. |
| M18 PCI | `m18: pci devices=<n>`, `m18: pci virtio-blk bus=... slot=... fn=... io=0x... irq=...` | Legacy config-space enumeration finds the virtio-blk device and an I/O BAR. |
| M18 virtio-blk | `m18: virtio-blk sectors=8192 queue=... io=0x... ring_pages=...` | The legacy device reports the generated capacity, a valid queue, and a contiguous ring allocation. |
| M18 sector read | `m18: sector read lba=0 signature=ok oem=ZIGKERNL` | Sector 0 has the FAT boot signature and the generated OEM name. |
| M18 sector write | `m18: sector write/read lba=8191 bytes=512 ok` | A deterministic 512-byte pattern written to the final sector reads back identically. |
| M18 FAT | `m18: fat type=fat16 clusters=... root_cluster=0 cluster_bytes=512` | The BPB is parsed and the FAT16 geometry is accepted. |
| M18 VFS reads | `m18: vfs fat read file=/fat/HELLO.TXT bytes=15`, `m18: vfs nested read file=/fat/SUB/NESTED.TXT bytes=20`, `m18: vfs cluster chain bytes=1300 ok` | Single-cluster, subdirectory, and multi-cluster files resolve through the FAT mount under the writable root. |
| M18 initramfs | `m18: initramfs bytes=... file_bytes=21` | The Limine module is found, its tar checksum is valid, and the same path resolves through the `/initramfs` mount. |
| M18 init from FAT | `m17: proc argv=init,basic env=M18=1`, `m18: init from fat status=42 reap=reaped pid=...` | `INIT.ELF` is read from FAT, spawned, run, waited on, and reaped. |
| M18 result | `M18 checks passed` | The storage group completed with an empty process table. |
| M19 PCI | `m19: pci devices=<n>`, `m19: pci virtio-net bus=... slot=... fn=... io=0x... irq=...` | Legacy enumeration finds the virtio-net device and an I/O BAR. |
| M19 virtio-net | `m19: virtio-net mac=... rxq=256 txq=256 io=0x... ring_pages=3/3` | MAC negotiation succeeds and both queues have contiguous rings. |
| M19 config | `m19: ipv4 address=10.0.2.15 gateway=10.0.2.2 dns=10.0.2.3` | The static QEMU user-mode configuration is installed. |
| M19 ARP | `m19: arp gateway mac=...` | An ARP request for the gateway receives a reply. |
| M19 ICMP | `m19: icmp echo reply gateway=10.0.2.2`, `m19: icmp loopback reply=1` | Echo works through the NIC and through loopback. |
| M19 UDP | `m19: udp loopback port=49160 bytes=21` | A bound UDP socket receives the datagram sent to `127.0.0.1`. |
| M19 DNS | `m19: dns query name=example.com status=ok address=93.184.216.34` | A real UDP DNS query is sent through the NIC and the A answer is parsed. |
| M19 result | `M19 checks passed` | The network group completed. |
| M20 shell | `shell: help commands=8`, `shell: mem ...`, `shell: cpus ...`, `shell: time ...`, `shell: pci ...`, `shell: mounts ...`, `shell: net configured=1 ...`, `shell: ps tasks=...`, `shell: script done` | Every shell command runs through the scripted dispatcher and prints its expected line. |
| M20 failure injection | `m20: failure injection pmm=ok vmm=ok heap=ok ...` | PMM exhaustion, VMM map failure, and heap growth failure return errors, retry succeeds, and no page or mapped byte leaks. |
| M20 NMI | `m20: nmi target=... count=... total=... rip=0x... ticks=...->...` | An NMI delivered to another CPU increments the handler counter and the target keeps ticking. Single-CPU runs print `m20: nmi skipped cpus=1`. |
| M20 migration | `m20: migration workers=4 observed_cpus=... migrations=... mask=0x...` | Migratable tasks are stolen by idle CPUs, run on more than one CPU, and all complete. Single-CPU runs print `m20: migration skipped cpus=1`. |
| M20 stress | `m20: stress workers=4 user=1 errors=0 tlb=... free_pages=...->...` | Heap, map/unmap shootdowns, timers, sleeps, and user processes run together with no errors and no leaked pages. |
| M20 result | `M20 checks passed` | The robustness/observability group completed. |
| M21 user file descriptors | `m21: user start`, `m21: user fd ok` | The Zig userland program opens `/fat/HELLO.TXT`, checks its `fstat` size, reads and compares the contents, seeks and re-reads, closes it, observes `EBADF`, and verifies `ENOENT` for a missing path. |
| M21 user stat | `m21: user stat ok` | `stat("/fat/SUB/NESTED.TXT")` reports size 20 without an open descriptor. |
| M21 user brk | `m21: user brk ok` | `brk` grows by two pages; both pages read as zero and a written pattern reads back. |
| M21 user mmap | `m21: user mmap ok` | Anonymous private `mmap` returns a page-aligned address, the pages are zero-filled, and writes survive a read-back. |
| M21 result | `m21: user checks passed`, `m21: user status=0 reap=reaped pid=...`, `M21 checks passed` | The user program exits 0, is reaped, and leaves the process table empty. |
| M22 RAM root | `m22: user start`, `m22: fs create ok`, `m22: fs write ok`, `m22: fs read ok`, `m22: fs stat ok`, `m22: fs append ok`, `m22: fs truncate ok`, `m22: fs readdir ok`, `m22: fs unlink ok` | The user program creates, writes, reads, stats, appends to, truncates, lists, and unlinks files under `/tmp` on the writable root. |
| M22 read-only volume | `m22: fs rofs ok` | A write-mode open on `/fat` still returns `EROFS`. |
| M22 spawn | `m22: spawn cat ok`, `m22: spawn ls ok`, `m22: spawn ok` | `/bin/cat` and `/bin/ls` load from the RAM root through `spawn`, their output is checked, `wait` returns the status, and the processes are reaped. |
| M22 mount/userland | `m22: root mounts=3 applet_bytes=... status=0 reap=reaped pid=...` | Three mounts are present (`/`, `/fat`, `/initramfs`), the embedded applet is non-empty, and the final process is reaped cleanly. |
| M22 result | `selftest: M22 checks passed` | The writable root, userland install, applet spawn, and reap paths all ran. The interactive `welcome to zig-kernel` / `ls: bin/` lines come from the separate PTY harness, not this assertion list. |
| M23 pipe primitives | `m23: user start`, `m23: pipe roundtrip ok`, `m23: pipe eof ok`, `m23: pipe epipe ok` | A same-process pipe round trip works, the last writer's close produces EOF, and the last reader's close produces `EPIPE`. |
| M23 dup/dup2 | `m23: dup2 redirect ok` | `dup2` redirects stdout into a file, a saved `dup` restores the console, and the file content is verified. |
| M23 blocking transfer | `m23: pipe blocking ok` | 8 KiB is written through a pipe into a spawned `sh -c "cat > ..."`, forcing the writer to sleep and retry on a full pipe. |
| M23 shell grammar | `m23: shell pipeline ok`, `m23: shell redirection ok` | Pipelines with and without spaces around `\|`/`>`, output redirection, and input redirection on a pipeline's first stage all produce the expected files. |
| M23 cleanup | `m23: applet_bytes=... status=0 reap=reaped pid=... pipes=0` | The M23 process exits 0, is reaped, and every pipe has returned to the pool. |
| M23 result | `selftest: M23 checks passed` | Pipes, `dup`/`dup2`, spawn inheritance, and shell pipelines/redirection all ran. |
| `int3` | `returned from int3` | Triggers a breakpoint on the BSP and proves the handler resumes. |
| Success | `M23 checks passed` | Exits QEMU successfully after `int3` returns. |

The panic-test image additionally asserts `[panic] M20 panic test`,
`panic: per-cpu dump`, `panic: stack`, at least one
`panic: frame=<n> rip=0x...`, and `panic: frames=<n>`.

The selftest logs diagnostic lines such as:

```text
timer: 30 ticks at 100 Hz
scheduler: worker counters a=..., b=..., finished=2
lifecycle: worker-c=1, finished=3, elapsed=...
sleep: worker-sleep=1, finished=4, elapsed=...
block: worker-block=2, finished=5, elapsed=...
waitq: worker-wait=2, finished=6, elapsed=...
timed: timeout=... ticks, signaled=1, finished=8, elapsed=... ticks
mutex: value=2, done=2, overlap=0, finished=..., elapsed=... ticks
cond: ready=0, waiter=1, signaler=1, signals=1, finished=..., elapsed=... ticks
fpu: done=2, a_ok=1, b_ok=1, interleaved=1, finished=..., elapsed=... ticks
smp: 3 APs online for scheduler tests
smp: cpus=4, aps=3, online=3, counter=400000, expected=400000, overlap=0
tlb: shootdowns=1
smp: cross-cpu wake=1, ap exception=1, tlb=1, nested locks=1
heap: concurrent allocs=4000, errors=0
tlb: irq-off=1, concurrent shootdowns=150, errors=0
timer: LAPIC 625396 counts per tick
timer: per-cpu ticks=9, sleepers=3, preempted=1
acpi: madt revision=3 cpus=4/4 ioapics=1 isos=5 lapic=0xfee00000
ioapic: id=0 version=17 entries=24 gsi_base=0 address=0xfec00000
acpi: madt cpus matched limine=4, bsp_lapic_id=0
m14: irq0 gsi=2, polarity=active_high, trigger=edge, overridden=1
m14: ioapic entry low=0xf2 high=0x0
m14: ioapic ticks=5
timer: source=lapic
m14: cpu0 sleep ticks=5
m14: cpu0 preempted=1 a=2339567 b=1 ticks=3
```

The `preempt_a`/`preempt_b`/`preempt_ticks` and `m14` counter fields are
diagnostics only and are not asserted. Timing values vary by host and
acceleration mode; the assertions check conditions rather than exact tick counts
except where a minimum is required.

## QEMU fault test

The fault-test image is built with `test_page_fault = true`. After normal boot
and AP release, `kmain` deliberately executes a NULL read:

```zig
asm volatile (
    \\xor %%rax, %%rax
    \\movb (%%rax), %%al
    ::: .{ .rax = true, .memory = true });
```

The #PF handler must print:

```text
[exception] vector 14: #PF
  cr2=0x0
```

and the kernel exits through the failure path, producing QEMU status 35. The
harness accepts status 35 only if both the `vector 14: #PF` and `cr2=0x0` log
lines are present. In this image the APs are already in their scheduler idle
loops, so the fault path runs with active per-CPU scheduler state.

## Harness assertions

### Selftest mode

The harness requires QEMU status 33 and greps for all of these markers. The
expected SMP marker is generated from `ZIG_KERNEL_SMP` (default 4), so the
example below shows the default:

```text
returned from int3
M16 checks passed
M15 checks passed
M14 checks passed
M13 checks passed
M12 checks passed
M11 checks passed
m16: user write ok
m16: user sleep ok
m16: user exit status=42
m16: user null fault status=-15
m16: isolation data a=161 b=178
m16: isolation extra holder=126 probe=-15
m16: preemption counters=[0-9]+,[0-9]+ ticks=[0-9]+
m16: user badptr rejected
m16: user badptr status=0
m16: aspace created=9 destroyed=9
M17 checks passed
m17: proc argv=m17proc,basic env=M17=1
m17: argv status=42 pid=[0-9]+ gen=[0-9]+
m17: concurrent statuses=42,43
m17: wait timeout=timeout retry=exited/43
m17: generation advanced=1 stale=invalid
m17: nx fault status=-15 sibling=44
m17: guard fault status=-15 sibling=44
m17: bad loads rejected=4
m17: reclaim aspaces created=[0-9]+ destroyed=[0-9]+ free_pages_match=1
m17: process table slots=0 live=0 spawned=[0-9]+ reaped=[0-9]+
m15: tsc supported=.* invariant=.* calibrated=.* hz=.* source=.*
m15: rate_ns=.* expected_ns=.* tolerance_ns=
m15: cross-cpu skew_ns=.* sleep_ns=.* tolerance_ns=   (or "m15: cross-cpu skipped cpus=1")
m15: deadlines pushes=.* pops=.*
m15: join joined=joined/42 already=already_finished/7 twice=invalid timeout=timeout retry=joined/9
m15: priority order=2,1,0
m15: fallback source=ticks monotonic=1
acpi: madt revision=.* cpus=.* ioapics=.* isos=
ioapic: id=.* version=.* entries=.* gsi_base=
acpi: madt cpus matched limine=
m14: irq0 gsi=.* polarity=.* trigger=.* overridden=
m14: ioapic ticks=
m14: cpu0 sleep ticks=
m14: cpu0 preempted=1
timer: source=lapic
timer: per-cpu ticks=.*sleepers=.*preempted=1
heap: concurrent allocs=.*errors=0
tlb: irq-off=1
concurrent shootdowns=
M9 checks passed
M8 checks passed
M7 checks passed
M6 checks passed
M5 checks passed
M4 checks passed
M3 checks passed
M2 checks passed
M1c checks passed
PMM checks passed
VMM checks passed
heap checks passed
timer checks passed
scheduler checks passed
lifecycle checks passed
sleep checks passed
block checks passed
waitq checks passed
timed checks passed
mutex checks passed
cond checks passed
fpu checks passed
smp: cpus=4
cross-cpu wake=1
ap exception=1
nested locks=1
smp checks passed
m20: shell script begin
shell: help commands=8
shell: mem total_pages=[0-9]+
shell: cpus online=[0-9]+
shell: time source=.*
shell: pci devices=[0-9]+
shell: mounts count=[0-9]+
shell: net configured=1
shell: ps tasks=[0-9]+
shell: script done
m20: failure injection pmm=ok vmm=ok heap=ok
m20: nmi ...                     (or "m20: nmi skipped cpus=1")
m20: migration workers=4 observed_cpus=...   (or "m20: migration skipped cpus=1")
m20: stress workers=4 user=1 errors=0 tlb=... free_pages=...->...
M20 checks passed
```

The M20 NMI and migration assertions are conditional on `ZIG_KERNEL_SMP`.

If QEMU exits 33 but a marker is missing, the harness exits 1 with
`selftest exited successfully but the expected log is missing`.

### Fault-test mode

The harness requires QEMU status 35 and the `#PF`/`CR2` markers described above.
A status of 124 is reported as a timeout; any other status is unexpected.

### Fallback-boot mode

The fallback image is built with `force_pit = true`. The normal kernel idles
after boot, so the harness runs QEMU with a 20-second timeout and then accepts
the run only if the serial log contains both:

```text
timer: source=pit
scheduler: boot task exiting to idle
```

A missing marker, or any other failure before the timeout, exits 1.

### Panic-test mode

The panic image is built with `test_panic = true`. It walks a deliberate
`noinline` call chain into `@panic`. The harness requires QEMU status 35 and:

```text
selftest: triggering panic diagnostics
[panic] M20 panic test
panic: current cpu=0
panic: per-cpu dump
panic: cpu=0 lapic=... online=1 ticks=... task=... name=...
panic: stack
panic: frame=0 rip=0x...
panic: frames=<n>       (n >= 1)
```

A status of 124 is a timeout; any other status is unexpected.

### Exit-status handling

| Status | Selftest | Fault test | Fallback boot | Panic test |
| --- | --- | --- | --- | --- |
| 33 | Accepted only with all log markers. | Unexpected. | Unexpected. | Unexpected. |
| 35 | Reported as a kernel panic. | Accepted only with the #PF markers. | Reported as a kernel panic. | Accepted only with the panic markers. |
| 124 | Reported as a timeout. | Reported as a timeout. | Expected; accepted only with the fallback markers. | Reported as a timeout. |
| Other | Unexpected status. | Unexpected status. | Unexpected status. | Unexpected status. |

The selftest mode times out after 120 seconds; the fault and panic modes after
35 seconds; the fallback-boot mode after 20 seconds because the guest is
expected to stay idle.

## Recorded validation

### M23 validation

M23 validation ran the full matrix:

- `zig build` (default ReleaseSafe): passed;
- default KVM `zig build test` (`SMP=4`): passed;
- TCG `ZIG_KERNEL_NO_KVM=1 zig build test`: passed;
- `ZIG_KERNEL_SMP=2 zig build test`: passed;
- `ZIG_KERNEL_SMP=1 zig build test`: passed;
- `zig build -Doptimize=Debug test`: passed;
- an interactive serial PTY harness sent `cat /etc/motd | cat > /tmp/motd2`,
  `cat /tmp/motd2`, `ls / | cat`, `echo pipe|cat`, and
  `cat < /etc/motd | cat` to the normal-boot shell and found the expected
  output;
- `zig fmt --check build.zig src tools`, `git diff --check`,
  `bash -n tools/run.sh`, `bash -n tools/build-user.sh`, and the Python compile
  checks passed.

The automated `m23test` covers the same grammar through `sh -c`, so both the
ring-3 program path and the interactive console path are exercised.

The default KVM run reported:

```text
selftest: checking M23 pipes and descriptor inheritance
m23: user start
m23: pipe roundtrip ok
m23: pipe eof ok
m23: pipe epipe ok
m23: dup2 redirect ok
m23: pipe blocking ok
m23: shell pipeline ok
m23: shell redirection ok
m23: checks passed
m23: applet_bytes=19128 status=0 reap=reaped pid=1 pipes=0
selftest: M23 checks passed
```

The single-CPU run still prints the M20 skip markers
(`m20: nmi skipped cpus=1`, `m20: migration skipped cpus=1`) and passes the
M21-M23 userland checks, because the pipe and descriptor paths do not require
SMP.

### M22 validation

M22 validation ran the full matrix:

- `zig build` (default ReleaseSafe): passed;
- default KVM `zig build test` (`SMP=4`): passed;
- TCG `ZIG_KERNEL_NO_KVM=1 zig build test`: passed;
- `ZIG_KERNEL_SMP=2 zig build test`: passed;
- `ZIG_KERNEL_SMP=1 zig build test`: passed;
- `zig build -Doptimize=Debug test`: passed;
- an interactive serial harness sent `help`, `ls /`, `cat /etc/motd`,
  `echo hello zig`, and `exit` to the normal-boot shell and received the
  expected replies;
- `zig fmt --check build.zig src tools`, `git diff --check`,
  `bash -n tools/run.sh`, `bash -n tools/build-user.sh`, and the Python compile
  checks passed.

The default KVM run reported:

```text
selftest: checking M22 writable root and user shell
m22: user start
m22: sleep ok
m22: fs create ok
m22: fs write ok
m22: fs read ok
m22: fs stat ok
m22: fs append ok
m22: fs truncate ok
m22: fs readdir ok
m22: fs unlink ok
m22: fs rofs ok
m22: spawn cat ok
m22: spawn ls ok
m22: spawn ok
m22: checks passed
m22: root mounts=3 applet_bytes=13944 status=0 reap=reaped pid=1
selftest: M22 checks passed
```

The interactive harness observed the normal-boot userland:

```text
init: starting /bin/sh
sh: type 'help' for commands
$ help
commands: help echo exit ls cat
$ ls /
ls: fat/
ls: initramfs/
ls: bin/
ls: etc/
ls: tmp/
ls: README
$ cat /etc/motd
welcome to zig-kernel
$ echo hello zig
hello zig
$ exit
init: shell exited 0
```

The single-CPU run prints the M20 skip markers as before
(`m20: nmi skipped cpus=1`, `m20: migration skipped cpus=1`) and still passes
the M21/M22 userland checks, because the userland paths do not require SMP.

### M21 validation

M21 validation ran the full matrix:

- `zig build` (default ReleaseSafe): passed;
- default KVM `zig build test` (`SMP=4`): passed;
- TCG `ZIG_KERNEL_NO_KVM=1 zig build test`: passed;
- `ZIG_KERNEL_SMP=2 zig build test`: passed;
- `ZIG_KERNEL_SMP=1 zig build test`: passed;
- `zig build -Doptimize=Debug test`: passed;
- `zig fmt --check build.zig src tools`, `git diff --check`,
  `bash -n tools/run.sh`, `bash -n tools/build-user.sh`, and the Python compile
  checks passed.

The default KVM run reported:

```text
selftest: checking M21 file descriptors and user memory
m21: user start
m21: user fd ok
m21: user stat ok
m21: user brk ok
m21: user mmap ok
m21: user checks passed
m21: user status=0 reap=reaped pid=1
selftest: M21 checks passed
```

The single-CPU run prints the M20 skip markers as before
(`m20: nmi skipped cpus=1`, `m20: migration skipped cpus=1`) and still passes
the M21 userland checks, because M21 does not depend on SMP.

### M20 validation

M20 validation ran the full matrix:

- `zig build` (default ReleaseSafe): passed;
- default KVM `zig build test` (`SMP=4`): passed;
- TCG `ZIG_KERNEL_NO_KVM=1 zig build test`: passed;
- `ZIG_KERNEL_SMP=2 zig build test`: passed;
- `ZIG_KERNEL_SMP=1 zig build test`: passed;
- `zig build -Doptimize=Debug test`: passed;
- `zig fmt --check build.zig src tools`, `git diff --check`, `bash -n tools/run.sh`,
  and the Python compile checks passed.

The default KVM run reported:

```text
selftest: checking M20 robustness and observability
m20: shell script begin
shell: help commands=8
shell: mem total_pages=... free_pages=... used_pages=... heap_mapped=...
shell: cpus online=4 mask=0xf
shell: time source=tsc ns=... ticks=... hz=100 tsc_hz=... synced=4
shell: pci devices=8
shell: mounts count=2
shell: net configured=1 mac=52:54:00:12:34:56 ip=10.0.2.15 gateway=10.0.2.2 dns=10.0.2.3
shell: ps tasks=8
shell: script done
m20: failure injection pmm=ok vmm=ok heap=ok free_pages=... heap_mapped=65536->131072
m20: nmi target=1 count=1 total=1 rip=0xffffffff80048a32 ticks=106->107
m20: migration workers=4 observed_cpus=3 migrations=2 mask=0xb
m20: stress workers=4 user=1 errors=0 tlb=160 free_pages=49754->49754
selftest: M20 checks passed
```

The panic-test image reported:

```text
selftest: triggering panic diagnostics
[panic] M20 panic test
panic: current cpu=0
panic: per-cpu dump
panic: cpu=0 lapic=0 online=1 ticks=0 task=0 name=boot
panic: cpu=1 lapic=1 online=1 ticks=0 task=5 name=idle
panic: stack
panic: frame=0 rip=0xffffffff800163fc
...
panic: frames=5
```

### M19 validation

M19 validation ran the full matrix:

- `zig build` (default ReleaseSafe): passed;
- default KVM `zig build test` (`SMP=4`): passed;
- TCG `ZIG_KERNEL_NO_KVM=1 zig build test`: passed;
- `ZIG_KERNEL_SMP=2 zig build test`: passed;
- `ZIG_KERNEL_SMP=1 zig build test`: passed;
- `zig build -Doptimize=Debug test`: passed.

The default KVM run reported:

```text
selftest: checking M19 virtio-net and network stack
m19: pci devices=8
m19: pci virtio-net bus=0 slot=4 fn=0 io=0x60e0 irq=10
m19: virtio-net mac=52:54:00:12:34:56 rxq=256 txq=256 io=0x60e0 ring_pages=3/3
m19: ipv4 address=10.0.2.15 gateway=10.0.2.2 dns=10.0.2.3
m19: arp gateway mac=52:55:0a:00:02:02
m19: icmp echo reply gateway=10.0.2.2
m19: icmp loopback reply=1
m19: udp loopback port=49160 bytes=21
m19: dns query name=example.com status=ok address=93.184.216.34
selftest: M19 checks passed
```

QEMU now always receives `-netdev user,id=net0` and one legacy
`virtio-net-pci` device (`disable-modern=on`). For the smoke test the harness
also starts [`tools/dns_stub.py`](../../tools/dns_stub.py) on the host; QEMU user
networking carries the guest's query to the `10.0.2.2` host alias and the stub
answers with `93.184.216.34`. That keeps the DNS check independent of the host
resolver and internet access.

M19 host tests cover Ethernet framing, ARP request/reply round trips, IPv4
header checksums and subnet matching, ICMP checksums, UDP pseudo-header
checksums, DNS query encoding, compressed answer parsing, and rejection of
corrupt or truncated packets.

### M18 validation

M18 validation ran the full matrix:

- `zig build` (default ReleaseSafe): passed;
- default KVM `zig build test` (`SMP=4`): passed;
- TCG `ZIG_KERNEL_NO_KVM=1 zig build test`: passed;
- `ZIG_KERNEL_SMP=2 zig build test`: passed;
- `ZIG_KERNEL_SMP=1 zig build test`: passed;
- `zig build -Doptimize=Debug test`: passed.

The default KVM run reported:

```text
selftest: checking M18 PCI, virtio-blk and VFS
m18: pci devices=8
m18: pci virtio-blk bus=0 slot=3 fn=0 io=0x6000 irq=11
m18: virtio-blk sectors=8192 queue=256 io=0x6000 ring_pages=3
m18: sector read lba=0 signature=ok oem=ZIGKERNL
m18: sector write/read lba=8191 bytes=512 ok
m18: fat type=fat16 clusters=8123 root_cluster=0 cluster_bytes=512
m18: vfs fat read file=/HELLO.TXT bytes=15
m18: vfs nested read file=/SUB/NESTED.TXT bytes=20
m18: vfs cluster chain bytes=1300 ok
m18: initramfs bytes=10240 file_bytes=21
m17: proc argv=init,basic env=M18=1
m18: init from fat status=42 reap=reaped pid=1
selftest: M18 checks passed
```

The harness generates the disk and tar per run with `tools/mkdisk.py` and
`tools/mkinitramfs.py`, copies the tar into the ESP, and passes it through
`boot/limine.conf` as a Limine module. The ESP's own virtio-blk device is
created with `disable-legacy=on` so the driver's legacy scan selects the
generated test disk rather than the 504 MiB vvfat ESP. The TCG, `SMP=2`,
`SMP=1`, and Debug runs produced the same markers. `zig fmt --check build.zig
src` and `git diff --check` passed before the commit.

M18 host tests build FAT16 and FAT32 images in memory and cover mounting,
short-name and subdirectory lookup, multi-cluster reads at an offset, the boot
signature check, tar lookup and checksum rejection, and VFS longest-prefix
matching.

### M17 validation

M17 validation ran the full matrix:

- `zig build` (default ReleaseSafe): passed;
- default KVM `zig build test` (`SMP=4`): passed;
- TCG `ZIG_KERNEL_NO_KVM=1 zig build test`: passed;
- `ZIG_KERNEL_SMP=2 zig build test`: passed;
- `ZIG_KERNEL_SMP=1 zig build test`: passed;
- `zig build -Doptimize=Debug test`: passed.

The default KVM run reported:

```text
selftest: checking M17 ELF loading and process lifecycle
m17: proc argv=m17proc,basic env=M17=1
m17: argv status=42 pid=1 gen=2
m17: proc argv=m17proc,basic env=M17=1
m17: concurrent statuses=42,43
m17: wait timeout=timeout retry=exited/43
m17: generation advanced=1 stale=invalid
m17: proc nx attempt
m17: nx fault status=-15 sibling=44
m17: proc guard attempt
m17: guard fault status=-15 sibling=44
m17: bad loads rejected=4
m17: reclaim aspaces created=10 destroyed=10 free_pages_match=1
m17: process table slots=0 live=0 spawned=10 reaped=10
selftest: M17 checks passed
```

The TCG, `SMP=2`, `SMP=1`, and Debug runs produced the same markers. The process
tests run on CPU 0, so `SMP=1` exercises the same path without APs. The NX test
depends on `EFER.NXE` being enabled on the executing CPU; `SMP=2` and `SMP=4`
runs also exercise the AP-side `enableNx` call during bring-up, though the M17
processes themselves remain pinned to CPU 0.

The M17 assertions require all M11-M16 markers to remain present. The four
rejected loads are a 64-byte non-ELF image, a byte-swapped `EM_386` machine
field, a program header rewritten to overlap the text segment, and a 20,000-byte
argument that cannot fit in the four-page stack. `zig fmt --check build.zig src`
and `git diff --check` passed before the commit. The checked-in
`src/user/proc.elf` is generated by `tools/build-user.sh`.

### M16 validation

M16 validation ran the full matrix:

- `zig build` (default ReleaseSafe): passed;
- default KVM `zig build test` (`SMP=4`): passed;
- TCG `ZIG_KERNEL_NO_KVM=1 zig build test`: passed;
- `ZIG_KERNEL_SMP=2 zig build test`: passed;
- `ZIG_KERNEL_SMP=1 zig build test`: passed;
- `zig build -Doptimize=Debug test`: passed.

The default KVM run reported:

```text
selftest: checking M16 ring 3 and address spaces
m16: user write ok
m16: user sleep ok
m16: user exit status=42
m16: user null fault status=-15
m16: isolation data a=161 b=178
m16: isolation extra holder=126 probe=-15
m16: preemption counters=36074295,43085469 ticks=3
m16: user badptr rejected
m16: user badptr status=0
m16: aspace created=9 destroyed=9
selftest: M16 checks passed
selftest: exiting QEMU
```

The TCG, `SMP=2`, `SMP=1`, and Debug runs produced the same markers with
different preemption counters. The user tests are pinned to CPU 0, so
`SMP=1` exercises the same code path without APs. The fault test still reports
`vector 14: #PF` and `cr2=0x0`; the fallback image still reaches
`timer: source=pit` and the idle transition.

The M16 assertions also require all M11-M15 markers to remain present.
`zig fmt --check build.zig src` and `git diff --check` passed before the commit.
The checked-in `src/user/demo.elf` is generated by `tools/build-user.sh`; rerun
that script after editing `demo.S` or `demo.ld`.

### M15 validation

M15 validation ran the full matrix:

- `zig build` (default ReleaseSafe): passed;
- default KVM `zig build test` (`SMP=4`): passed;
- TCG `ZIG_KERNEL_NO_KVM=1 zig build test`: passed;
- `ZIG_KERNEL_SMP=2 zig build test`: passed;
- `ZIG_KERNEL_SMP=1 zig build test`: passed;
- `zig build -Doptimize=Debug test`: passed.

The KVM harness now selects `-cpu host,+invtsc` when the host advertises
`nonstop_tsc`, so the TSC clocksource is exercised instead of silently falling
back. The default run reported:

```text
time: tsc=1 invariant=1 calibrated=1 hz=2501183000 source=tsc reason=none
time: sync cpus=4 skew=133473 ns
m15: tsc supported=1 invariant=1 calibrated=1 hz=2501183000 source=tsc reason=none
m15: rate_ns=198760384 expected_ns=200000000 tolerance_ns=40000000
m15: sync cpus=4 skew=190817 ns
m15: cross-cpu skew_ns=48841 sleep_ns=49120356 tolerance_ns=50000000
m15: deadlines pushes=1 pops=1 sleep_ns=49930354 ticks=5
m15: join joined=joined/42 already=already_finished/7 twice=invalid timeout=timeout retry=joined/9
m15: priority order=2,1,0 count=3
m15: fallback source=ticks monotonic=1 sleep_ns=50000000
selftest: M15 checks passed
selftest: exiting QEMU
```

The TCG run reported `time: tsc=1 invariant=0 calibrated=0 hz=0 source=ticks
reason=non_invariant` and still passed every M15 check, proving the fallback
clocksource keeps the same API and monotonicity. With `ZIG_KERNEL_SMP=1` there
is no AP, so the cross-CPU probe logs `m15: cross-cpu skipped cpus=1`; the
harness accepts that marker in place of the skew/sleep line. The `force_pit`
image reported `time: tsc=1 invariant=1 calibrated=0 hz=0 source=ticks
reason=forced` and `timer: source=pit, 100 Hz, IRQ0 unmasked`; `--test-boot`
accepted the expected idle timeout.

The M15 assertions also require the M11-M14 markers to remain present.
`zig fmt --check build.zig src` and `git diff --check` passed before the commit.

The observed sync spread (roughly 50-200 microseconds under KVM) is the IPI
sampling spread, not a pure oscillator skew. The cross-CPU test tolerance is
50 ms, deliberately loose for emulated and loaded hosts.

### M14 validation

M14 validation ran the full matrix:

- `zig build` (default ReleaseSafe): passed;
- default KVM `zig build test` (`SMP=4`): passed;
- TCG `ZIG_KERNEL_NO_KVM=1 zig build test`: passed;
- `ZIG_KERNEL_SMP=2 zig build test`: passed;
- `ZIG_KERNEL_SMP=1 zig build test`: passed;
- `zig build -Doptimize=Debug test`: passed.

The default KVM run reported:

```text
smp: cpus=4, aps=3, online=3, counter=400000, expected=400000, overlap=0
tlb: shootdowns=1
smp: cross-cpu wake=1, ap exception=1, tlb=1, nested locks=1
selftest: M11 checks passed
heap: concurrent allocs=4000, errors=0
tlb: irq-off=1, concurrent shootdowns=150, errors=0
selftest: M12 checks passed
timer: per-cpu ticks=9, sleepers=3, preempted=1 (a=1, b=2082676, ticks=1)
selftest: M13 checks passed
acpi: madt revision=3 cpus=4/4 ioapics=1 isos=5 lapic=0xfee00000
ioapic: id=0 version=17 entries=24 gsi_base=0 address=0xfec00000
acpi: madt cpus matched limine=4, bsp_lapic_id=0
m14: irq0 gsi=2, polarity=active_high, trigger=edge, overridden=1
m14: ioapic entry low=0xf2 high=0x0
m14: ioapic ticks=5
timer: source=lapic
m14: cpu0 sleep ticks=5
m14: cpu0 preempted=1 a=2339567 b=1 ticks=3
selftest: M14 checks passed
selftest: exiting QEMU
```

The `force_pit` image booted through `timer: source=pit, 100 Hz, IRQ0 unmasked`
and `scheduler: boot task exiting to idle`; the `--test-boot` harness accepted
the 20-second idle timeout. With `ZIG_KERNEL_SMP=2`, one AP sleeper reported
ticks and the preemption test passed. With `ZIG_KERNEL_SMP=1`, the AP-only timer
part was skipped, while the M14 CPU 0 sleeper and preemption tests still ran.

`zig fmt --check build.zig src` and `git diff --check` were run before the M14
commit. Earlier M10-M13 validation remains in
[SMP](../architecture/smp.md#recorded-validation) and the roadmap.

## Coverage gaps

- There is no AP NMI test. AP `int3` and FPU-state preservation are covered.
- The M12 tests cover a target with interrupts disabled and several concurrent
  shootdowns, but not a CPU that never re-enables interrupts.
- M14 exercises ISA IRQ0 only. Other ISAs, level-triggered ISOs, multiple
  IOAPICs, and general PCI interrupt routing are not tested.
- There is no test that ACPI tables are rejected when a checksum or length is
  deliberately corrupted; validation paths are exercised only by the real
  firmware tables.
- There is no cross-CPU mutex/condition stress test; the cross-CPU wake test
  covers the wait-queue/IPI path.
- The concurrent heap test does not force PMM exhaustion or page-table
  allocation failure.
- M15 does not test a non-invariant TSC on a real host with a working TSC; the
  fallback is exercised by TCG and by the runtime source-switch hook.
- The TSC sync path has no test for a target that never acknowledges the IPI or
  for a host whose TSC offsets exceed the 50 ms timestamp tolerance.
- Join coverage is single-waiter only; there is no test for `detach` racing
  with `join`, nor for reusing a joined slot under contention.
- M17 exercises one three-segment `ET_EXEC` fixture. It verifies malformed
  images, an overlapping segment, a wrong machine, and an oversized argument,
  but does not cover every header field, a huge number of program headers,
  `p_memsz > p_filesz` with uninitialised BSS beyond the file data, PIE, or a
  dynamic loader.
- NX and guard-page faults are tested on CPU 0 only. There is no test that a
  user process runs on an AP after that AP enables NXE, and no test for stack
  growth on a guard-page fault (growth is not implemented).
- `spawn`/`wait`/`reap` are tested sequentially from one kernel task. There is
  no concurrent spawn/wait stress, no `wait` from two kernel tasks on one
  process, and no process-table exhaustion test.
- Failed loads are checked through four rejections and the address-space/free
  page counters; the test does not force PMM exhaustion partway through a
  multi-segment mapping.
- The user isolation test covers two address spaces at one virtual address; it
  does not sweep a range of addresses or stress address-space creation under
  PMM pressure.
- User syscalls are tested through the fixture only; there is no fuzzing of the
  syscall frame or of arbitrary user pointers beyond one unmapped and one
  non-canonical address.
- M23 tests one pipe pair at a time, a single 8 KiB blocking transfer, and one
  pipeline shape. It does not cover pipe-pool exhaustion, many concurrent
  pipes, wraparound with interleaved readers and writers, `dup2` onto a pipe
  end, `EPIPE` after a partial write, or a pipeline longer than four stages.
  There is no signal path to test `SIGPIPE` delivery.
- Debug builds are validated by running the same test flow with
  `-Doptimize=Debug`, but there is no separate debug-only test suite.
- M18 exercises one FAT16 image and one tar archive. It does not cover FAT32 on
  a real device, a fragmented file, a directory chain longer than one cluster,
  a corrupt FAT chain, an LFN that spans a sector boundary, a write to a real
  filesystem, or a volume whose BPB has an unusual sector/cluster size.
- The virtio-blk test covers one outstanding request and the polling path. It
  does not test queue exhaustion, a device timeout, reset recovery, MSI-X, or
  modern virtio. The write test uses one scratch sector at the end of the
  generated image.
- PCI enumeration is tested against QEMU's q35 device set. It does not cover
  ECAM, a bridge with a secondary bus, a 64-bit BAR above 4 GiB, or a device
  with a malformed capability list.
- The VFS is exercised only from the single boot task; there is no concurrent
  mount/open/read test and no mount-table exhaustion test.
- M19 exercises one legacy virtio-net device, one static address, and one
  transmit request at a time. It does not cover queue exhaustion, device reset,
  a malformed ring, an off-subnet route, a full ARP cache, ARP expiry, a full
  UDP socket table, an oversized datagram, IP fragmentation, TCP, DHCP, IPv6,
  or a DNS response with multiple questions or non-A records.
- ICMP coverage is echo only. There is no destination-unreachable or
  time-exceeded handling.
- The network stack is not exercised from ring 3 and has no socket syscalls.
- The M20 shell test drives `execute()` directly; it does not feed bytes through
  COM1, so line editing and echo are inspected by code review rather than
  automated input.
- Panic unwinding is checked on one deliberate frame-pointer chain. It does not
  cover a corrupted chain, an optimized-out frame, or a stack that crosses an
  unmapped page.
- The NMI test verifies delivery and return on one target CPU. It does not test
  nested NMIs, an NMI during a lock hold, or actual hang detection/reset.
- Migration is tested with four tasks and a short busy window. It does not cover
  long-running fairness, repeated migration of one task, or migration under a
  full task table.
- Failure injection covers PMM allocation, VMM mapping, and heap growth only.
- The stress test is bounded (40 iterations per worker) so it finishes under
  TCG; it is not a long soak or a fuzzer.

## Implementation status

| Feature | Status | Notes |
| --- | --- | --- |
| Host test harness | **IMPLEMENTED** | Harness, Limine marker, pure FAT/RAMFS/tar/VFS, pipe-ring, and network tests; thirty tests total. |
| QEMU selftest | **IMPLEMENTED** | Checks M1c-M23 behavior, AP scheduling, IPIs, per-CPU timers, ACPI/IOAPIC delivery, concurrent allocation, TLB hardening, timekeeping, join, priorities, ring 3, address-space isolation, user copies, general ELF loading, W^X/NX, argv/envp, process lifecycle, PCI/virtio-blk, RAMFS/FAT/VFS, initramfs, virtio-net, ARP/ICMP/UDP/DNS, shell, failure injection, NMI delivery, migration, mixed stress, file descriptors, `brk`/`mmap`, directory/write syscalls, `spawn`/`wait`, pipes, descriptor inheritance, shell pipelines, and `int3`. |
| QEMU fault test | **IMPLEMENTED** | Verifies #PF and CR2 with APs online. |
| QEMU fallback boot test | **IMPLEMENTED** | `force_pit` image reaches the PIT timer path and idle transition. |
| QEMU panic test | **IMPLEMENTED** | Verifies the frame-pointer stack walk, per-CPU dump, and panic exit. |
| Log-marker assertions | **IMPLEMENTED** | Marker list plus dynamic `smp: cpus=<N>` and M11-M23 test results. |
| Dynamic SMP assertion | **IMPLEMENTED** | Derived from `ZIG_KERNEL_SMP`; verified with 1, 2, and 4 CPUs. |
| AP exception/FPU test | **IMPLEMENTED** | `int3` on CPU 1 with XMM5 preservation. |
| TLB-shootdown test | **IMPLEMENTED** | Counter check, IRQ-off target, and concurrent shootdowns. |
| Nested lock test | **IMPLEMENTED** | Nested `IrqSpinLock` guards. |
| Cross-CPU wake test | **IMPLEMENTED** | BSP wakes a CPU 1 task. |
| Concurrent heap test | **IMPLEMENTED** | All CPUs allocate/write/verify/free concurrently. |
| AP timer / sleep test | **IMPLEMENTED** | One LAPIC-timer sleeper per AP; local deadline wakeup. |
| AP timer preemption test | **IMPLEMENTED** | Two CPU-bound CPU 1 tasks must observe each other. |
| ACPI/MADT/IOAPIC test | **IMPLEMENTED** | ISO-resolved IRQ0, redirection readback, end-to-end delivery, mask check. |
| CPU 0 LAPIC timer test | **IMPLEMENTED** | Local sleeper and two preempted CPU-bound tasks. |
| TSC detection/calibration test | **IMPLEMENTED** | Reports CPUID bits, rate, and source; checks the 200 ms rate window. |
| Cross-CPU time test | **IMPLEMENTED** | TSC sync, per-AP monotonic samples, barrier skew, and `sleepMs` on every AP. |
| Deadline-queue test | **IMPLEMENTED** | Push/pop counters and a timed sleep of at least five ticks. |
| Join test | **IMPLEMENTED** | Success/failure statuses, already-finished, repeated join, and timeout/retry. |
| Priority test | **IMPLEMENTED** | Three tasks must run high, normal, low. |
| Fallback clocksource test | **IMPLEMENTED** | Runtime switch to ticks, monotonicity, and a bounded sleep. |
| User syscall test | **IMPLEMENTED** | Serial write, getpid/yield/sleepMs, exit status 42. |
| User fault test | **IMPLEMENTED** | Ring-3 NULL dereference terminates only that task with `-15`. |
| Address-space isolation test | **IMPLEMENTED** | Two private data pages plus an extra-page probe across address spaces. |
| User pointer validation test | **IMPLEMENTED** | Unmapped and non-canonical pointers return `-EFAULT` without a panic. |
| User preemption test | **IMPLEMENTED** | Two busy ring-3 tasks advance under the LAPIC timer. |
| Address-space teardown test | **IMPLEMENTED** | Created and destroyed counters match at 9/9 for M16. |
| General ELF loader test | **IMPLEMENTED** | Validated `ET_EXEC` load; bad header, machine, overlap, and stack overflow rejected. |
| W^X/NX test | **IMPLEMENTED** | RW+NX data fetch faults with `-15`; only the offending process dies. |
| Stack guard-page test | **IMPLEMENTED** | Write to the unmapped page below the stack faults with `-15`. |
| argv/envp test | **IMPLEMENTED** | The fixture prints the received `argv`/`envp` and exits 42. |
| Process lifecycle test | **IMPLEMENTED** | Concurrent spawn/wait, timeout and retry, generations, reaping, and empty table. |
| Process reclaim test | **IMPLEMENTED** | Address-space and free-page counts match after the run. |
| Serial shell test | **IMPLEMENTED** | Scripted `execute()` calls cover all eight commands. |
| Panic diagnostics test | **IMPLEMENTED** | Dedicated image verifies the stack walk and per-CPU dump. |
| AP NMI test | **IMPLEMENTED** | LAPIC NMI to another CPU; counter observed and the target keeps ticking; skipped on one CPU. |
| Allocator failure-path test | **IMPLEMENTED** | PMM exhaustion, VMM map failure, and heap growth failure return errors without leaks. |
| Ready-task migration test | **IMPLEMENTED** | Four migratable tasks run on more than one CPU with no lost wakeup; skipped on one CPU. |
| Mixed stress test | **IMPLEMENTED** | Heap, map/unmap shootdowns, timers, sleeps, and user processes with balanced page counts. |

## Related documentation

- [Building](building.md)
- [Technical debt](technical-debt.md)
- [Roadmap](roadmap.md)
- [Scheduling](../architecture/scheduling.md)
- [Synchronization](../architecture/synchronization.md)
- [SMP bring-up](../architecture/smp.md)

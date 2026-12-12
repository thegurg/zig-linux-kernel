# Technical debt and known issues

**Purpose:** record correctness hazards, unsafe assumptions, and current
limitations that are visible in the source. This document describes the state
after M21; **RESOLVED** entries are kept so the audit trail and the remaining
work stay separate.

> **Status legend:** **OPEN** means the issue exists in the current source.
> **PARTIAL** means a feature exists but has a documented limitation.
> **DEFERRED** means the issue is intentionally out of scope for the current
> milestone and is tracked in the [roadmap](roadmap.md). **RESOLVED** means the
> issue was fixed in the pre-M11 bugfix pass or in M11 through M20.

## Critical

### 1. `IrqSpinLock` stored saved flags in the shared lock object

**Status: RESOLVED.** **Source:** [`src/sync.zig`](../../src/sync.zig).

The old implementation kept a single `flags: u64` field in the lock object, so
contending CPUs overwrote each other's saved `RFLAGS`, and nested acquisitions
had the same problem. `acquire` now returns a `Guard` value carrying the saved
flags on the caller's stack; `release` takes that guard by value. All
scheduler, VMM, PMM, console, and serial call sites use the guard form.

Guards must still be released on the same CPU and in LIFO order, and
`IrqSpinLock` remains non-reentrant.

### 2. Zig reordered the per-CPU state used by GS-relative assembly

**Status: RESOLVED.** **Sources:**
[`src/arch/x86_64/cpu.zig`](../../src/arch/x86_64/cpu.zig),
[`src/smp.zig`](../../src/smp.zig).

Zig's automatic struct layout reordered the fields of `cpu.PerCpu`, so
`%gs:8`/`%gs:12` did not read `index`/`lapic_id`. Every AP reported CPU index 0,
received no schedulable task, and the SMP test timed out. `PerCpu` is now an
`extern struct`, and compile-time `@offsetOf` checks enforce the offsets used by
assembly (`fpu_state` 0, `index` 8, `lapic_id` 12).

`ApContext`, whose first field is loaded by `smp_entry.S` before Zig runs, was
also changed to `extern struct` with an offset check for `stack_top`.

## High

### 3. The heap was not thread-safe

**Status: RESOLVED (M12).** **Source:**
[`src/memory/heap.zig`](../../src/memory/heap.zig).

The free list, break, and statistics are now protected by `heap_lock`, an
IRQ-safe spinlock acquired for every `alloc`, `free`, `stats`, and `init` call.
`grow` runs under the same lock, so the lock order is heap before
`vmm.table_lock` and `pmm.lock`. The M12 concurrent-heap test runs
allocate/write/verify/free loops on every CPU and reports zero errors.

The grow path deliberately does not unmap pages on failure: it returns the
mapped prefix to the free list and leaves the rest of that reserved range unused.
This avoids holding `heap_lock` across a TLB shootdown. The lost address space
is recorded as issue 16.

### 4. TLB shootdown had a bounded, best-effort wait

**Status: RESOLVED (M12).** **Sources:**
[`src/memory/vmm.zig`](../../src/memory/vmm.zig),
[`src/sched.zig`](../../src/sched.zig).

`unmapPage` clears the PTE, releases the page-table lock, and invokes
`sched.shootdownTlb`. The old implementation used one shared address and an
acknowledgement mask, serialized by a plain spinlock, and gave up after
50,000,000 `pause` iterations.

The replacement uses lock-free per-CPU mailboxes: each shooter owns a row of
`(address, sequence)` slots and each target acknowledges into its own column.
`shootdownTlb` publishes a unique sequence, sends IPI 241, and waits until every
target acknowledges that sequence. The IPI handler takes no locks, so a CPU that
is itself waiting for acknowledgements can still service a request from another
CPU. There is no timeout.

Callers must run `unmapPage` with interrupts enabled when other CPUs are online;
otherwise the waiting CPU cannot take their shootdown IPIs. The heap grow path
satisfies this by never unmapping while `heap_lock` is held. The M12 tests cover
a target with interrupts disabled and several CPUs shooting down concurrently.

### 5. The timer was BSP-only and APs were not preempted by a timer

**Status: RESOLVED (M14).** **Sources:**
[`src/sched.zig`](../../src/sched.zig),
[`src/arch/x86_64/lapic.zig`](../../src/arch/x86_64/lapic.zig),
[`src/arch/x86_64/pit.zig`](../../src/arch/x86_64/pit.zig),
[`src/acpi.zig`](../../src/acpi.zig),
[`src/arch/x86_64/ioapic.zig`](../../src/arch/x86_64/ioapic.zig).

Each CPU owns a `cpu_ticks` entry. M13 gave every AP a periodic LAPIC timer on
vector 242; M14 moved CPU 0 onto the same vector after calibrating the timer on
the BSP against a 50 ms PIT channel-2 reference. The shared `timerInterrupt` path
advances only the local counter, wakes only blocked tasks pinned to that CPU, and
can preempt the local task.

M14 also parses the ACPI MADT, resolves ISA IRQ0 through its Interrupt Source
Override, and drives an IOAPIC redirection entry. The PIT IRQ0/PIC path remains
the documented fallback and is exercised by the `force_pit` boot image. PIT
channel 2 remains a calibration-only reference and is never an interrupt source.
An IOAPIC-delivered fixed interrupt is acknowledged with a LAPIC EOI; the legacy
PIC path keeps its separate PIC EOI.

### 6. NMI support is limited to counters and delivery

**Status: PARTIAL.** **Sources:**
[`src/watchdog.zig`](../../src/watchdog.zig),
[`src/arch/x86_64/interrupts.S`](../../src/arch/x86_64/interrupts.S),
[`src/arch/x86_64/idt.zig`](../../src/arch/x86_64/idt.zig).

M20 adds a dedicated NMI gate on IST2, an atomic-only handler, and LAPIC NMI
delivery. The test sends an NMI to another CPU, observes the counter, and checks
that the target keeps ticking. The handler deliberately takes no ordinary locks,
allocates nothing, and does not read scheduler state, so it is safe when the
interrupted CPU holds a lock. It does not yet detect a stalled CPU, reset a
watchdog, or handle nested NMIs specially.

## Medium

### 7. Fixed resource limits

**Status: PARTIAL.** Current limits are deliberate but constrain later work:

- PMM manages at most 4 GiB of physical memory.
- The heap reserves exactly 64 MiB of virtual address space.
- The task table has 32 slots, including boot and one idle task per CPU.
- `max_cpus` is 8; larger MP responses are rejected.
- AP boot/task stacks are 16 KiB; the BSP kernel stack is 64 KiB; each #DF IST
  stack is 8 KiB and each NMI IST stack is 8 KiB.
- Wait queues hold at most `max_tasks` waiters.
- The VFS has eight mount slots and a 32-byte mount prefix; the virtio-blk
  driver allows one outstanding request and a 512-entry queue ceiling.

### 8. Migration is idle-path work stealing only

**Status: PARTIAL.** **Source:** [`src/sched.zig`](../../src/sched.zig).

Tasks still default to pinned at creation. `CreateOptions.migratable = true`
lets an idle CPU steal a ready task from another CPU, updating `task.cpu` under
`task_lock`; wakeups follow the current CPU. There is no periodic load metric, no
rebalancing of running tasks, and no migration of user address spaces. A busy CPU
that blocks a task goes to its idle task rather than immediately stealing, which
avoids draining the ready queue but adds up to one timer tick of steal latency.

### 9. Static, caller-owned task stacks

**Status: PARTIAL.** Tasks use stacks supplied to `sched.create`. There is no
guard page, automatic stack allocation, or stack-overflow detection. User tasks
add a fixed four-page user stack in the low half, also without a guard page, and
a 16 KiB caller-owned kernel stack for syscalls and interrupts.

### 10. Allocator concurrency is only lightly stressed

**Status: PARTIAL.** The M12 tests run concurrent heap allocations on every CPU
and concurrent per-AP map/unmap loops. They do not force PMM exhaustion or
page-table allocation failure. The VMM's `mapPage` can allocate a page-table page
from the PMM while holding `table_lock`, so the lock order is `table_lock` before
`pmm.lock`; this is documented and exercised, but not under memory pressure.

### 11. Test coverage gaps

**Status: PARTIAL.** **Sources:**
[`src/test_root.zig`](../../src/test_root.zig),
[`tools/run.sh`](../../tools/run.sh).

Covered in M11, M12, M13, M14, M15, M16, M17, M18, M19, and M20:

- AP scheduler workers, cross-CPU wake, AP `int3`/FPU state, TLB shootdown, and
  nested `IrqSpinLock` guards;
- concurrent heap allocation from every CPU;
- TLB shootdown to a CPU with interrupts disabled;
- several CPUs issuing TLB shootdowns concurrently;
- per-AP tick counters, local AP sleep wakeup, and timer-driven AP preemption;
- ACPI/MADT discovery, ISO-resolved IRQ0, IOAPIC redirection readback, end-to-end
  IOAPIC delivery with a LAPIC EOI, pin masking, and the CPU 0 LAPIC timer;
- invariant-TSC detection, PIT-based calibration, cross-CPU sync, monotonic
  samples on every AP, deadline heap push/pop, `sleepMs`, join outcomes,
  priority order, and the tick fallback;
- ring-3 syscalls, user faults, two address spaces at the same virtual address,
  user-pointer rejection, timer preemption of user tasks, and address-space
  teardown;
- general ELF loading, rejected malformed images, `argv`/`envp`, concurrent
  spawn/wait, wait timeout and retry, generation reuse, NX and guard-page
  faults, and leak-free process/address-space reclamation;
- legacy PCI enumeration, virtio-blk identification, FAT boot-sector reads,
  sector write/readback, FAT16 mounting, single-cluster/subdirectory/
  multi-cluster VFS reads, the Limine-module tar, and loading/running
  `INIT.ELF` from FAT;
- legacy virtio-net identification, MAC negotiation, both split queues, ARP
  resolution of the gateway, an ICMP echo reply, ICMP and UDP over loopback,
  and a DNS query/answer through the deterministic host stub;
- the scripted serial shell, panic stack walk and per-CPU dump, cross-CPU NMI
  delivery and return, opt-in ready-task migration, PMM/VMM/heap failure
  injection, and the mixed allocation/TLB/timer/user stress run;
- the `force_pit` fallback boot path and the dedicated panic-test image;
- the smoke assertion builds its expected `smp: cpus=<N>` string from
  `ZIG_KERNEL_SMP`, and checks the M11-M20 result markers.

Still open:

- the shell test calls `execute()` directly rather than feeding COM1 input;
- panic unwinding is tested on one frame-pointer chain only;
- no nested-NMI, NMI-under-lock, hang-detection, or watchdog-reset test;
- no long-running fairness or repeated-migration test;
- no test for migration under a full task table or with running tasks;
- failure injection covers only the three documented entry points;
- the stress run is bounded and not a long soak;
- no test for ISA IRQs other than IRQ0, level-triggered ISOs, multiple IOAPICs,
  or MSI/MSI-X;
- no corrupted-ACPI-table injection test;
- no cross-CPU mutex/condition stress test;
- no TSC-sync timeout or out-of-tolerance-offset test;
- no concurrent-joiner, `detach`-race, or joined-slot-reuse stress test;
- no FAT32-on-device, fragmented-file, corrupt-chain, long-LFN, FAT-write,
  unusual-BPB, or concurrent-VFS test;
- no virtio-blk timeout/reset/queue-exhaustion test and no MSI-X/modern-virtio
  test;
- no PCI bridge/secondary-bus, ECAM, or high-64-bit-BAR test;
- no virtio-net queue-exhaustion, reset-recovery, malformed-ring, full-ARP-cache,
  ARP-expiry, full-UDP-table, oversized-datagram, fragmentation, TCP, DHCP,
  IPv6, or multi-record DNS test;
- no off-subnet route test: the selftest only reaches the gateway and loopback.

### 12. ACPI/IOAPIC platform assumptions are narrow

**Status: PARTIAL.** **Sources:**
[`src/acpi.zig`](../../src/acpi.zig),
[`src/arch/x86_64/ioapic.zig`](../../src/arch/x86_64/ioapic.zig).

- ACPI discovery runs only on the BSP and assumes the tables remain valid in
  memory for the kernel lifetime.
- The MADT Local APIC Address Override is parsed and logged, but the LAPIC driver
  continues to derive its base from `IA32_APIC_BASE`. The MSR value is
  authoritative.
- `ioapic.init()` marks the 2 MiB HHDM chunk containing each IOAPIC window
  uncached. This assumes the window lies within a single mapped 2 MiB chunk and
  that `vmm.markUncached` succeeds; a failure skips that controller.
- IOAPIC programming is BSP-only at boot and has no lock. It is not yet called
  concurrently from other CPUs or from a general interrupt-routing API.
- Only ISA IRQ0 is exercised end-to-end. The resolution helper is generic, but
  other bus/IRQ combinations and level-triggered semantics are untested.
- MSI/MSI-X, PCI interrupt routing, and full AML/namespace evaluation are
  deferred to M18 or later.

## Low

### 13. Heap lacks `resize`/`remap`

**Status: DEFERRED.** [`src/memory/heap.zig`](../../src/memory/heap.zig) sets
`std.mem.Allocator.noResize` and `noRemap`, so callers fall back to
allocate-copy-free. There is no shrinking or in-place growth.

### 14. NX-bit policy covers the user half only

**Status: PARTIAL.** **Sources:**
[`src/memory/vmm.zig`](../../src/memory/vmm.zig),
[`src/arch/x86_64/cpu.zig`](../../src/arch/x86_64/cpu.zig).

`EFER.NXE` is enabled on every CPU and the general loader applies RX, RO+NX,
and RW+NX user leaves. The kernel image and HHDM are still mapped with the M1c
read-only/read-write policy and do not use NX, so a kernel data page remains
executable. Applying NX to kernel mappings would require auditing the linker
segments and every kernel mapping consumer.

### 15. User mode has no `exec`, threads, or process-creation syscalls

**Status: PARTIAL.** **Sources:**
[`src/process.zig`](../../src/process.zig),
[`src/user.zig`](../../src/user.zig),
[`src/syscall.zig`](../../src/syscall.zig),
[`src/fd.zig`](../../src/fd.zig).

M17 provides general `ET_EXEC` loading, W^X/NX, a guard page, `argv`/`envp`, a
process table, `spawn`/`wait`/`reap`, exit-status storage, and generation-tagged
handles. M21 adds a per-task file-descriptor table, `brk`, and anonymous `mmap`.
The remaining boundaries are:

- the loader supports only `ET_EXEC`; there is no PIE, dynamic linking,
  relocation, interpreter, or `exec` to replace a live image;
- `spawn`/`wait`/`reap` are kernel-side calls; ring 3 can create and wait for
  processes and can select descriptors to inherit, but there is no `fork` or
  `exec`;
- a process owns exactly one scheduler task, so there are no threads or shared
  address spaces;
- user processes are pinned to one CPU, so address-space teardown is local but
  migration is impossible;
- the process table has 16 slots and the scheduler table has 32, both fixed at
  compile time.

The syscall numbers and errors remain a project-local ABI, not a Linux
compatibility contract.

### 16. Partial heap growth leaks reserved virtual address space

**Status: PARTIAL.** **Source:**
[`src/memory/heap.zig`](../../src/memory/heap.zig).

If a grow fails partway through mapping, the mapped prefix is returned to the
free list but the rest of the reserved range is not reclaimed. The heap keeps a
separate mapped-byte counter so statistics remain accurate, but repeated
failures could exhaust the 64 MiB virtual reservation. Reclaiming the range
would require unmapping pages and a TLB shootdown while the heap lock is held,
which the allocator deliberately avoids.

## Timekeeping limitations (M15)

### 17. TSC selection depends on CPUID and one calibration pass

**Status: PARTIAL.** **Source:**
[`src/time.zig`](../../src/time.zig).

The TSC is used only when CPUID advertises both TSC support and the invariant
(non-stop) bit. Calibration runs once on the BSP with three 20 ms PIT-channel-2
samples and rejects a spread above 2%, a zero delta, or a rate outside
100 MHz-10 GHz. A platform whose TSC drifts after boot, whose PIT reference is
inaccurate, or whose CPUID lies about invariance is not re-checked. A rejected
or absent TSC silently falls back to ticks and records the reason in `info()`;
there is no runtime re-calibration or migration back to the TSC.

KVM hides the invariant-TSC bit by default for migration safety. The test harness
requests `+invtsc` when the host advertises `nonstop_tsc`; a host without that
CPU feature, or TCG, exercises only the tick fallback.

### 18. TSC sync skew is measured, not corrected iteratively

**Status: PARTIAL.** **Sources:**
[`src/time.zig`](../../src/time.zig),
[`src/arch/x86_64/idt.zig`](../../src/arch/x86_64/idt.zig).

`syncAll()` broadcasts one reference sample with IPI 243 and stores each CPU's
raw offset. The measured spread includes IPI delivery and sampling jitter; it is
reported but not used to refine offsets or compensate for oscillator drift. The
BSP waits up to 100,000,000 `pause` iterations for acknowledgements and returns
false on timeout, but callers may continue with unsynchronized clocks. No CPU is
periodically resynchronized after the initial pass. A CPU that never
acknowledges is not isolated or marked offline.

### 19. Sleep and join are tick-granular, and join has one waiter

**Status: PARTIAL.** **Source:** [`src/sched.zig`](../../src/sched.zig).

`sleepMs`/`sleepNs` round up to the 100 Hz scheduler tick, so the minimum sleep
is 10 ms and a wakeup can be up to one tick late. A timed `join` uses the same
deadline heap and inherits that granularity. Each task has one
`join_waiter_id`; a concurrent join returns `invalid`. A joinable task retains
its slot and `*Task` pointer until joined or detached, so unreaped tasks can
exhaust the 32-slot table. M17's process layer reaps through `sched.detach` but
`wait` polls rather than joining, so there is still no multi-waiter join, no
`join`-all, and no test for a `detach`/`join` race. Priority ageing prevents
starvation but is not strict priority scheduling and has no priority inheritance.

## User-mode limitations (M16-M17)

### 20. The general ELF loader supports only `ET_EXEC`

**Status: PARTIAL.** **Sources:**
[`src/user.zig`](../../src/user.zig),
[`src/user/proc.elf`](../../src/user/proc.elf),
[`tools/build-user.sh`](../../tools/build-user.sh).

`loadProcess` validates the ELF header, class, encoding, type, machine, header
and program-header bounds, every `PT_LOAD` segment, offset/virtual-address
congruence, segment alignment, overlapping segments, overlap with the reserved
stack region, W+X flags, and an executable entry point. It maps RX, RO+NX, and
RW+NX leaves and builds an `argc`/`argv`/`envp` stack. It is still `ET_EXEC`
only: PIE, dynamic linking, relocations, and an interpreter are rejected or
unsupported. The M16 fixture `demo.elf` and the M17 fixture `proc.elf` are both
checked in and regenerated by `tools/build-user.sh`.

### 21. User W^X and guard pages are fixed at load time

**Status: PARTIAL.** **Source:**
[`src/user.zig`](../../src/user.zig),
[`src/memory/vmm.zig`](../../src/memory/vmm.zig).

The loader applies RX/RO+NX/RW+NX and reserves one unmapped page below a
four-page stack. A guard-page fault terminates the process; there is no stack
growth, no `mprotect`, and no `mmap`. `EFER.NXE` is a hard boot requirement, so
a CPU without NX cannot run the kernel.

### 22. User address spaces are still pinned and torn down locally

**Status: PARTIAL.** **Sources:**
[`src/process.zig`](../../src/process.zig),
[`src/sched.zig`](../../src/sched.zig), [`src/memory/vmm.zig`](../../src/memory/vmm.zig).

A process is pinned to the CPU selected at `spawn`. The process layer never sets
`migratable`, so the address space cannot migrate. This is why teardown needs no
remote TLB shootdown: `finishTaskLocked` detaches the root and switches to the
kernel root under `task_lock`, then frees the low half after releasing the lock.
`process.reap` then detaches the finished task and frees its kernel stack. Any
future process migration must add an address-space ownership rule and a remote
shootdown before the old root is freed.

### 23. The syscall ABI is small and project-local

**Status: PARTIAL.** **Sources:**
[`src/syscall.zig`](../../src/syscall.zig), [`src/fd.zig`](../../src/fd.zig),
[`src/user_abi.zig`](../../src/user_abi.zig).

The ABI uses `RAX` for the number, `RDI/RSI/RDX/R10/R8/R9` for arguments, and
`RAX` for the result. M21 adds `open`, `read`, `write`, `close`, `fstat`,
`stat`, `lseek`, `brk`, and `mmap`; M22 adds `getdents`, `mkdir`, `unlink`,
`spawn`, and `wait`; M23 adds `pipe`, `dup`, and `dup2` plus a descriptor-mask
argument to `spawn`. `exit` still takes only the low 32 bits as a status,
`getpid` returns the scheduler task ID, and `wait` returns an exit status in the
same register as an error, so a negative child status cannot be distinguished
from a failure.

The interface is deliberately small: there is no `fork`, `exec`, signal,
`munmap`, `mprotect`, or file-backed `mmap`; and `write`/`read` bounce through a
256-byte kernel buffer. Console input is polled by sleeping in 10 ms steps
inside the read syscall rather than by an interrupt-driven TTY. File descriptors
live in a fixed 16-slot table, so a program cannot raise its limit. The numbers
and errors should be treated as a project-local ABI rather than a stable or
Linux-compatible system-call contract.

### 24. The storage stack is polling-only, read-only, and single-request

**Status: PARTIAL.** **Sources:**
[`src/drivers/virtio_blk.zig`](../../src/drivers/virtio_blk.zig),
[`src/fs/fat.zig`](../../src/fs/fat.zig),
[`src/fs/vfs.zig`](../../src/fs/vfs.zig).

The virtio-blk driver implements the legacy interface and polls the used ring;
it never enables or handles interrupts. MSI-X and the modern virtio capability
walk are not implemented, and a modern-only device produces `ModernOnly`
instead of a fallback. One request is outstanding at a time, each sector is
copied through a single bounce buffer, and there is no request queue or retry
policy beyond a bounded spin.

FAT is read-only. There is no create, delete, rename, truncate, or metadata
update; FAT12 is rejected; only 512-byte logical sectors are accepted; `..` is
rejected; and reads restart the cluster walk instead of caching the chain. The
VFS has no permissions or concurrent mount support, and the mount table is not
locked because mounts currently happen once during boot.

M22 adds a writable backend, [`src/fs/ramfs.zig`](../../src/fs/ramfs.zig), and
VFS create/write/truncate/unlink/readdir hooks. The RAM root is volatile,
flat, and bounded to 64 nodes, 128-byte paths, and 64 KiB per file; there is no
rename, persistence, or metadata update beyond size. FAT and tar remain
read-only, so `/fat` and `/initramfs` still return `EROFS` for writes. Directory
entries are explicit only in RAMFS; FAT and tar do not expose directory
streams of their own.

### 25. Networking is polling-only, static, and kernel-side

**Status: PARTIAL.** **Sources:**
[`src/drivers/virtio_net.zig`](../../src/drivers/virtio_net.zig),
[`src/net/net.zig`](../../src/net/net.zig),
[`src/network.zig`](../../src/network.zig).

The network stack is one legacy virtio-net device with two polled split
virtqueues. The receive path republishes completed buffers, but transmit allows
one outstanding request and copies every frame through a single static buffer.
MSI-X, modern virtio, checksum/segmentation offload, and mergeable receive
buffers are not implemented.

Configuration is static (`10.0.2.15/24`, gateway `10.0.2.2`, DNS `10.0.2.3`)
and there is no DHCP, IPv6, TCP, fragmentation/reassembly, dynamic routing,
retransmission, or congestion control. The ARP cache has eight non-ageing
entries; the UDP table has eight fixed slots with one pending datagram each;
and DNS supports a single A/IN question and one attempt.

The network stack has no ring-3 interface. `socket`/`send`/`recv` syscalls do
not exist yet, so user programs cannot use the network even though M21 provides
file descriptors for the VFS and console. The virtqueue layout arithmetic is
also duplicated between `virtio_blk.zig` and `virtio_net.zig`; a third legacy
virtio driver should factor it into one module.

### 26. Userland is a small multicall image with a volatile root

**Status: PARTIAL.** **Sources:**
[`src/user/m22.zig`](../../src/user/m22.zig),
[`src/user_abi.zig`](../../src/user_abi.zig),
[`src/fd.zig`](../../src/fd.zig).

The Zig userland is one multicall image that becomes `init`, `sh`, `ls`, `cat`,
`echo`, `m22test`, and `m23test` through `argv[0]`. It has no libc, no startup
runtime beyond the assembly shim, and no reusable syscall library. The
file-descriptor table is a fixed 16-slot array; `spawn` can clone selected
descriptors, but there is still no `fork`, `exec`, or signal interface. The
shell parses `|`, `<`, `>`, and `>>` over at most four stages and eight
arguments per stage, but has no quoting, variable expansion, `&&`/`||`, or
background `&`. It reads blocking console input, but the underlying UART read
polls in 10 ms sleeps rather than using an interrupt handler or line
discipline. The writable root is RAM-only, so user files and the installed
userland disappear on reboot.

User memory is limited to a growable `brk` window and anonymous private `mmap`.
There is no `munmap`, `mprotect`, file-backed mapping, demand paging, or
copy-on-write. Pages are allocated and zero-filled eagerly, so a large `brk` or
`mmap` request can fail from PMM exhaustion even if the program never touches
most of the range.

### 27. Pipes use a fixed pool, polling, and copied file offsets

**Status: PARTIAL.** **Sources:**
[`src/pipe.zig`](../../src/pipe.zig),
[`src/pipe_ring.zig`](../../src/pipe_ring.zig),
[`src/fd.zig`](../../src/fd.zig).

Pipes are a fixed pool of 16 objects with 4 KiB rings. There is no dynamic
growth, no per-pipe wait queue, and no `poll`/`select`: an empty or full pipe
returns `EAGAIN`, and the syscall layer retries in 10 ms sleeps. This bounds
latency and CPU use but is coarser than blocking on an event.

A pipe has no signal integration, so a write after the last reader closes
returns `EPIPE` instead of raising `SIGPIPE`; the shell relies on command exit
status rather than signal termination. `dup` copies a `vfs.File` by value, so
two descriptors for the same regular file have independent offsets, unlike
POSIX's shared file description. Pipe ends are the exception: they reference the
same pipe object and share its buffer and reference counts.

## Implementation status summary

| Area | Status | Notes |
| --- | --- | --- |
| `IrqSpinLock` correctness | **IMPLEMENTED** | Per-acquisition guard; verified by the full scheduler suite. |
| GS-relative per-CPU layout | **IMPLEMENTED** | `extern struct` plus compile-time offset checks. |
| SMP scheduling | **IMPLEMENTED** | Per-CPU current/idle state; pinned by default with opt-in ready-task migration. |
| Cross-CPU wakeups / IPIs | **IMPLEMENTED** | LAPIC/x2APIC, vectors 240/241/242/255. |
| AP exception/FPU safety | **IMPLEMENTED** | `%gs:0` per-CPU FXSAVE; AP `int3` test. |
| TLB shootdown | **IMPLEMENTED** | Lock-free mailboxes; waits for every acknowledgement. |
| Allocator thread safety | **IMPLEMENTED** | Heap, PMM, VMM, console, and serial use IRQ-safe locks. |
| AP setup ordering | **RESOLVED** | SSE and `CR0.WP` set in the assembly stub; global TLB flushed after `CR3`. |
| Per-CPU timer / ticks | **IMPLEMENTED** | LAPIC timer vector 242 on CPU 0 and APs; PIT IRQ0 fallback. |
| Monotonic time base | **IMPLEMENTED** | Invariant TSC or 100 Hz ticks; atomic maximum clamp. |
| Cross-CPU TSC sync | **PARTIAL** | One IPI pass and per-CPU offsets; measured skew, no drift correction. |
| Deadline queue | **IMPLEMENTED** | Per-CPU min-heap; finite deadlines only. |
| Join and priorities | **PARTIAL** | Single waiter; tick-granular timeout; priority ageing. |
| Ring 3 and address-space isolation | **IMPLEMENTED** | Private low half, shared high half, `int 0x80`, validated copies, teardown. |
| User image loading | **IMPLEMENTED** | Validated `ET_EXEC` loading; PIE/dynamic linking/`exec` remain unsupported. |
| User protection policy | **IMPLEMENTED** | NX enabled; RX/RO+NX/RW+NX user leaves and a stack guard page. |
| Process lifecycle | **IMPLEMENTED** | Process table, spawn/wait/reap, stored status, generation handles. |
| File descriptors | **IMPLEMENTED** | Per-task 16-slot table over the VFS, console, and pipes; open/read/write/close/fstat/stat/lseek, `dup`/`dup2`, and mask-based inheritance. |
| Pipes | **PARTIAL** | Refcounted 16-pipe pool with EOF/`EPIPE`; polling retries and no `SIGPIPE`. |
| User heap and anonymous mmap | **PARTIAL** | `brk` grows only; `mmap` is anonymous-private only; no `munmap`/`mprotect`. |
| Ring-3 process API | **PARTIAL** | File descriptors, pipes, `brk`, `mmap`, `spawn`, and `wait` exist; no `fork`/`exec`, signals, or job control. |
| Zig userland runtime | **PARTIAL** | One freestanding multicall image; no libc or reusable syscall library. |
| NX on kernel mappings | **DEFERRED** | User half only; kernel data pages remain executable. |
| Ready-task migration | **PARTIAL** | Idle-path work stealing for `migratable` tasks; no periodic balancing. |
| Panic diagnostics | **PARTIAL** | Frame-pointer walk and per-CPU dump; no DWARF/CFI unwinder. |
| NMI watchdog | **PARTIAL** | Delivery, IST2, atomic counters; no hang detection or reset. |
| Serial shell | **PARTIAL** | Eight read-only commands; no history, piping, or filesystem commands. |
| Failure injection | **PARTIAL** | Test-only hooks for PMM, VMM map, and heap growth. |
| ACPI/MADT discovery | **IMPLEMENTED** | Validated RSDP/XSDT/RSDT/MADT; BSP-only; narrow table coverage. |
| IOAPIC routing | **IMPLEMENTED** | Uncached MMIO, redirection read/write, mask/unmask, IRQ0 delivery test. |
| PCI enumeration | **IMPLEMENTED** | Legacy `0xCF8`/`0xCFC`, BAR decode, capability walk; ECAM is deferred. |
| virtio-blk polling | **IMPLEMENTED** | Legacy split queue, three-descriptor chain, sector read/write, bounded polling. |
| MSI/MSI-X and modern virtio | **DEFERRED** | Polling and the legacy interface are the M18/M19 path. |
| Block layer | **IMPLEMENTED** | Sector reads/writes with capacity checks. |
| FAT16/FAT32 | **IMPLEMENTED** | Read-only, short and VFAT long names, cluster chains; FAT12 deferred. |
| VFS | **PARTIAL** | Fixed mount table, longest-prefix matching, directory entries, and write/create/readdir hooks; no permissions or concurrent mount support. |
| Initramfs | **IMPLEMENTED** | Limine module plus ustar reader. |
| Writable RAM root | **PARTIAL** | Volatile, flat, 64 nodes, 64 KiB per file; no rename, persistence, or on-disk FAT writes. |
| virtio-net polling | **IMPLEMENTED** | Legacy RX/TX split queues, MAC negotiation, polling, single outstanding TX. |
| Ethernet/ARP/IPv4/ICMP/UDP | **IMPLEMENTED** | Checksums, gateway routing, loopback; no fragmentation or reassembly. |
| UDP sockets | **PARTIAL** | Eight fixed slots, one pending datagram each, kernel-side only. |
| DNS | **PARTIAL** | A/IN query and answer parsing; one attempt; deterministic test stub. |
| TCP, DHCP, IPv6, socket syscalls | **DEFERRED** | Planned after M21. |
| Test coverage | **PARTIAL** | M11-M23 tests added; gaps listed above. |
| Resource limits | **PARTIAL** | 4 GiB PMM, 64 MiB heap, 32 tasks, 16 processes, 8 CPUs. |

## Related documentation

- [Synchronization](../architecture/synchronization.md)
- [Scheduling](../architecture/scheduling.md)
- [SMP bring-up](../architecture/smp.md)
- [Memory management](../architecture/memory.md)
- [CPU and interrupts](../architecture/cpu-interrupts.md)
- [Testing](testing.md)
- [Roadmap](roadmap.md)

# Roadmap

**Purpose:** record planned work separately from implemented behavior. Nothing
in this document is implemented unless it is also described as implemented in
the architecture documents.

**Current status:** M0-M23 are complete and validated through the QEMU test
flow. Later work is recorded separately at the end of this document.

## Pre-M11 bugfix pass (complete)

The architecture audit findings were fixed before starting M11:

- `sync.IrqSpinLock` and `sync.IrqLock` return per-acquisition guards; the
  scheduler's `task_lock` call sites use the guard form.
- AP setup ordering: `smp_entry.S` enables SSE and sets `CR0.WP` before Zig
  code, then flushes global translations across the `CR3` switch.
- Diagnostics: the unconditional `M1c complete` line was removed, the timer
  message no longer claims interrupts are enabled early, and the AP `parked`
  message waits on an explicit `parked_count`.
- `src/test_root.zig` imports the Limine binding test, and `tools/run.sh`
  derives the expected CPU count from `ZIG_KERNEL_SMP`.
- `initialFrame` stores a return trampoline in the task's initial return slot so
  a returning entry exits through the scheduler instead of `ret`-ing into
  garbage.

Validation: default KVM, TCG, and Debug `zig build test` runs pass; the smoke
flow also passes with `ZIG_KERNEL_SMP=1` and `=2`. See
[testing](testing.md) for the recorded results.

## M11: per-CPU scheduling and SMP-aware wait queues (complete)

### Goal

Move scheduling from a single global BSP scheduler to per-CPU scheduler state,
allow APs to schedule tasks, and make blocking primitives work across CPUs. This
requires an interrupt mechanism that can wake another CPU, so LAPIC/IPI support
is part of the milestone.

### What landed

1. **Lock ordering** — the order is documented in
   [synchronization](../architecture/synchronization.md). The scheduler uses one
   global `task_lock`; the VMM and PMM use IRQ-safe allocator locks; console and
   serial lock messages. The heap lock and the lock-free TLB mailboxes arrived
   in M12.
2. **Per-CPU scheduler state** — every CPU has a `CpuState` (current task, idle
   task, scan cursor, pending sleep/wait requests), a private idle stack, and a
   `PerCpu` block installed through the GS base MSR. Tasks are pinned to a CPU
   at creation with `createOn`.
3. **AP scheduler entry** — APs leave Limine's park loop, install their per-CPU
   block, initialise the LAPIC, call `sched.initCpu`, and enter `enterScheduler`,
   which resumes the AP's idle frame. APs no longer halt permanently.
4. **LAPIC/IPI support** — xAPIC and x2APIC are detected from `IA32_APIC_BASE`.
   The kernel programs the spurious vector, reads LAPIC IDs, sends fixed IPIs to
   one CPU or all-but-self, and acknowledges interrupts with LAPIC EOI. Vector
   240 is the reschedule IPI, 241 the TLB IPI, and 255 the spurious gate.
5. **SMP-aware blocking primitives** — wait queues, mutexes, and condition
   variables enqueue and wake task IDs under `task_lock`; waking a task on
   another CPU sends a reschedule IPI. Mutex and condition waits pre-mark the
   current task blocked before releasing the scheduler lock, so a cross-CPU
   unlock cannot lose the wakeup.
6. **TLB shootdown** — `vmm.unmapPage` reports the unmapped address through a
   callback after releasing its page-table lock. The scheduler sends IPI 241 to
   every other online CPU and waits for acknowledgements.
7. **AP exception and FPU state** — `PerCpu.fpu_state` at offset 0 is reached
   through `%gs:0` from the interrupt entry stub and from `sched_resume`. The
   scheduler updates the per-CPU pointer when it switches tasks, so AP
   exceptions save and restore the interrupted AP task's state.
8. **Expanded tests** — the selftest now runs AP scheduler workers, a cross-CPU
   wakeup, an AP `int3`/FPU-preservation test, a TLB-shootdown test, and a
   nested `IrqSpinLock` guard test. The full flow passes under KVM, TCG,
   `-Doptimize=Debug`, and `ZIG_KERNEL_SMP=1/2/4`.

### Key bug found during M11 bring-up

Zig's automatic struct layout reordered the fields of `cpu.PerCpu`, so
`%gs:8`/`%gs:12` did not read `index`/`lapic_id`; every AP appeared to be CPU 0
and received no schedulable task. `PerCpu` is now an `extern struct` with
compile-time offset checks for `fpu_state`, `index`, and `lapic_id`.

### M11 acceptance criteria (met)

- APs run scheduler idle loops and can execute tasks.
- A task can be created on, and woken on, a CPU other than the BSP.
- Wait queues, mutexes, and condition variables preserve their signal/timeout
  semantics under cross-CPU wakeups.
- `IrqSpinLock` works under contention and nesting without corrupting
  interrupt state.
- TLB shootdown invalidates remote translations after `unmapPage`.
- AP exceptions use per-CPU FPU and scheduler state.
- The full test flow passes under KVM, TCG, and `-Doptimize=Debug`.

### M11 non-goals

- User mode, user address spaces, and system calls.
- A general driver framework or filesystem.
- Replacing the PIC/PIT entirely; IOAPIC routing and a CPU 0 LAPIC timer remain deferred.
- More than `max_cpus = 8` without changing the GDT/TSS layout.

## M12: allocator locking and TLB hardening (complete)

### Goal

Make the kernel heap safe for concurrent use and replace the bounded,
shared-state TLB shootdown with a protocol that cannot silently drop an
invalidation. Both changes must be verifiable under QEMU with active APs.

### What landed

1. **Heap lock** — `heap.alloc`, `free`, `stats`, and `init` take one IRQ-safe
   `heap_lock`. `growLocked` maps and zeroes new pages while holding it, so the
   lock order is `heap.lock` → `vmm.table_lock` → `pmm.lock`.
2. **Partial-growth policy** — a grow that fails partway returns the mapped
   prefix to the free list and leaves the reserved-but-unmapped tail unused. It
   never unmaps while holding `heap_lock`, so it never waits for a TLB shootdown
   with the lock held. `heap_mapped_bytes` keeps statistics accurate.
3. **Lock-free TLB mailboxes** — each shooter owns a row of `(address,
   sequence)` cells and each target acknowledges into its own column. The global
   sequence counter makes stale requests distinguishable. The IPI handler scans
   every shooter row, invalidates new sequences, and takes no locks.
4. **Unbounded acknowledgement wait** — `shootdownTlb` waits until every target
   acknowledges its sequence. A target with interrupts disabled keeps the
   request pending in its LAPIC until it enables interrupts. Callers must call
   `unmapPage` with interrupts enabled when other CPUs are online.
5. **M12 tests** — `runConcurrentHeapTest` runs allocate/write/verify/free loops
   on every CPU; `runIrqOffShootdownTest` shoots down to a CPU with interrupts
   disabled; `runConcurrentShootdownTest` has every AP map/unmap a private page
   concurrently. The selftest enables BSP interrupts for this phase while IRQ0
   stays masked.

### Validation

The full matrix passed: default KVM `zig build test` (`SMP=4`), TCG
(`ZIG_KERNEL_NO_KVM=1`), `ZIG_KERNEL_SMP=2`, `ZIG_KERNEL_SMP=1`, Debug
(`-Doptimize=Debug`), and `zig build`. The default run reported:

```text
heap: concurrent allocs=4000, errors=0
tlb: irq-off=1, concurrent shootdowns=150, errors=0
selftest: M12 checks passed
```

`SMP=2` reported 2,000 allocations and 50 shootdowns; `SMP=1` skipped the
AP-only tests and completed 1,000 BSP allocations. See
[testing](testing.md) for the full record.

### M12 non-goals

- Per-CPU heap arenas or size classes.
- Reclaiming the reserved tail left by a partial grow.
- A TLB-shootdown fast path based on PCID or generation counters.
- PMM exhaustion or page-table allocation-failure injection.

## M13: per-CPU timers and AP preemption (complete)

### Goal

Give application processors their own timer-driven ticks so their tasks are
preempted and their timed sleepers wake locally, without changing CPU 0's
existing PIT behavior.

### What landed

1. **Per-CPU tick counters** — the single global `tick_counter` was replaced by
   `cpu_ticks[max_cpus]`. Every CPU advances only its own counter.
2. **AP LAPIC timers** — each AP starts a periodic LAPIC timer on vector 242
   during bring-up. CPU 0 keeps the 100 Hz PIT on IRQ0, so existing BSP tests and
   boot behavior are unchanged.
3. **Calibration** — the BSP measures a masked one-shot LAPIC count against a
   50 ms PIT channel-2 reference and publishes the reload value before releasing
   the APs. The measurement does not need interrupts or IOAPIC/ACPI support.
4. **Local deadline handling** — a timer tick wakes only blocked tasks pinned to
   that CPU and compares deadlines against that CPU's counter. Cross-CPU wakeups
   still use the reschedule IPI.
5. **Timer dispatch** — `sched.timerInterrupt` is shared by PIT IRQ0 and LAPIC
   vector 242. The AP timer fires with interrupts enabled in the idle frame, and
   `timerInterrupt` may switch tasks like any other preemption point.
6. **M13 tests** — one sleeper per AP proves that each AP counter advances and
   `sched.sleep` wakes on that AP. Two CPU-bound tasks pinned to CPU 1 prove
   timer-driven preemption: each must observe the other's counter while both are
   still running.

### Validation

The full matrix passed: default KVM `zig build test` (`SMP=4`), TCG
(`ZIG_KERNEL_NO_KVM=1`), `ZIG_KERNEL_SMP=2`, `ZIG_KERNEL_SMP=1`, Debug
(`-Doptimize=Debug`), and `zig build`. The default run reported:

```text
timer: LAPIC 625396 counts per tick
timer: per-cpu ticks=9, sleepers=3, preempted=1
selftest: M13 checks passed
```

`SMP=2` reported one AP sleeper with three ticks of sleep; `SMP=1` skipped the
AP-only part and reported zero sleepers. The preemption test also passed on
repeated KVM runs and under TCG. See [testing](testing.md) for the full record.

### M13 non-goals

- Replacing the BSP PIT with a LAPIC timer on CPU 0.
- IOAPIC routing or ACPI MADT parsing.
- A per-CPU timer abstraction for drivers.
- AP NMI or watchdog support.

## M14: ACPI, IOAPIC, and uniform per-CPU timers (complete)

### Goal

Replace the legacy PIC/PIT boot timer assumption with an ACPI-described
platform and a LAPIC timer on every CPU. Preserve a PIC/PIT fallback so a
platform without usable ACPI still boots.

### What landed

1. **ACPI discovery** — [`src/limine.zig`](../../src/limine.zig) now issues the
   Limine RSDP request (base revision 3 returns a physical address), and
   [`src/acpi.zig`](../../src/acpi.zig) validates `RSDP -> XSDT` (or `RSDT`) ->
   `MADT` signatures, lengths, checksums, and physical ranges before reading
   through the HHDM.
2. **MADT data** — the parser records enabled local and x2APICs, I/O APICs, the
   LAPIC address override, and every Interrupt Source Override (ISO). `kmain`
   logs the revision and counts:
   `acpi: madt revision=3 cpus=4/4 ioapics=1 isos=5 lapic=0xfee00000`.
3. **ISA IRQ resolution** — `acpi.isaIrqRoute()` makes the ISO authoritative for
   bus-0 ISA IRQs; the identity mapping `GSI == IRQ` is used only when no ISO
   exists. On QEMU q35, IRQ0 resolves to GSI 2, active-high, edge-triggered, so
   the kernel does not hardcode GSI 2.
4. **IOAPIC driver** — [`src/arch/x86_64/ioapic.zig`](../../src/arch/x86_64/ioapic.zig)
   maps every MADT-described IOAPIC window through the HHDM, marks the covering
   chunk uncached, reads version/ID/entry count, masks every pin, and programs
   redirection entries with vector, destination APIC ID, polarity, trigger mode,
   and mask state. It can also mask/unmask and read back a pin.
5. **EOI rule** — an IOAPIC-delivered fixed interrupt is acknowledged with a
   Local APIC EOI only. The M14 delivery test routes ISA IRQ0 to vector 242, whose
   dispatcher sends a LAPIC EOI; the legacy PIC IRQ0 path keeps its separate PIC
   EOI.
6. **CPU 0 timer** — the BSP calibrates the LAPIC timer before releasing the APs.
   Normal boot starts a periodic LAPIC timer on vector 242 for CPU 0, so CPU 0 and
   every AP use the same timer mechanism. The PIT IRQ0 path remains the fallback.
7. **Calibration source** — PIT channel 2 stays a blocking millisecond reference
   for LAPIC calibration only. It is not programmed as an interrupt source.
8. **Fallback** — a failed ACPI/IOAPIC setup or LAPIC calibration is logged and
   leaves the PIC/PIT path available. A dedicated `force_pit` image exercises
   that path in `zig build test`.

### Scope

1. **ACPI discovery** — add a Limine RSDP request and parse `RSDP -> XSDT`
   (or `RSDT`) -> `MADT` with signature, length, and checksum validation.
2. **MADT data** — record enabled local APICs, I/O APICs, the LAPIC address
   override, and every Interrupt Source Override (ISO). Log the table version
   and counts.
3. **ISA IRQ resolution** — do not hardcode GSI 2 for PIT IRQ0. Resolve ISA
   IRQ0 through the MADT ISO and apply its polarity and trigger mode. Use GSI 0
   only when no ISO exists. The same helper must be usable for later ISA IRQs.
4. **IOAPIC driver** — map the IOAPIC MMIO window uncached, read its version
   and redirection-entry count, and program a redirection entry with vector,
   destination APIC ID, polarity, trigger mode, and mask state.
5. **EOI rule** — an IOAPIC-routed fixed interrupt is acknowledged with a Local
   APIC EOI. The IOAPIC has no EOI register; do not send a PIC EOI for an
   IOAPIC-delivered vector.
6. **CPU 0 timer** — calibrate the LAPIC timer on the BSP and start a periodic
   timer on vector 242. CPU 0 and every AP now use the same timer mechanism.
7. **Calibration source** — PIT channel 2 remains a blocking millisecond
   reference for LAPIC calibration only. It is not an interrupt source and must
   not be programmed as one.
8. **Fallback** — if ACPI/IOAPIC setup or LAPIC calibration fails, log the
   reason and keep the existing PIT IRQ0 path working.

### Tests

- Log and assert the MADT CPU/IOAPIC/ISO counts and the resolved `IRQ0 -> GSI`
  mapping, including the ISO polarity and trigger mode.
- Read back an IOAPIC redirection entry after programming it.
- End-to-end IOAPIC delivery test: stop the CPU 0 LAPIC timer, program PIT
  channel 0, route ISA IRQ0 through its resolved GSI to vector 242, observe
  counter ticks, then mask the redirection entry. The tick handler must send a
  Local APIC EOI.
- Start the CPU 0 LAPIC timer again and verify a CPU 0 sleeper and CPU 0
  preemption test.
- All M2-M13 tests continue to pass under KVM and TCG. The fallback path is
  exercised by a build/test option or by deliberately unavailable ACPI, not by
  weakening the default assertions.

### Validation

The full matrix passed: `zig build` (default ReleaseSafe), default KVM
`zig build test` (`SMP=4`), TCG (`ZIG_KERNEL_NO_KVM=1`), `ZIG_KERNEL_SMP=2`,
`ZIG_KERNEL_SMP=1`, and Debug (`-Doptimize=Debug`). The default run reported:

```text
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
```

The `force_pit` image booted through the fallback path and reported
`timer: source=pit, 100 Hz, IRQ0 unmasked`; `tools/run.sh --test-boot` asserts
it. `zig fmt --check src build.zig` and `git diff --check` also passed. See
[testing](testing.md) for the full record.

### Non-goals

- MSI/MSI-X and PCI interrupt routing.
- LAPIC timer replacement of the PIT calibration reference.
- Full AML parsing or ACPI namespace evaluation.

## M15: timekeeping and scheduler contracts (complete)

### Goal

Give the kernel a monotonic time base and scheduler APIs suitable for user
code, without yet adding process isolation.

### Scope

1. **Invariant TSC detection** — check CPUID for a non-stop invariant TSC and
   record whether the platform provides one.
2. **TSC calibration** — measure the TSC against the LAPIC/PIT reference and
   expose a nanosecond monotonic clock.
3. **Cross-CPU synchronization** — verify TSC values are comparable across
   CPUs and synchronize or correct them at AP bring-up.
4. **Monotonicity validation** — reject or clamp backward jumps and document
   the tolerated skew.
5. **Fallback clocksource** — if the TSC is missing, unstable, or
   non-invariant, fall back to a calibrated tick counter without changing the
   public time API.
6. **Deadline queue** — replace the full blocked-task scan with a deadline
   queue while keeping tick-based scheduling.
7. **Sleep and join** — add millisecond/nanosecond sleep helpers, task `join`
   with exit status and timeout, and priority levels with a documented
   starvation policy. Task migration remains planned for M20.

### Tests

- TSC presence and invariant-TSC CPUID bits are reported.
- The monotonic clock is nondecreasing and its rate matches the LAPIC/PIT
  reference within a stated tolerance on every CPU.
- Cross-CPU timestamps taken around a synchronization point agree within the
  documented tolerance.
- `sleepMs` wakes within bounds; join returns success, timeout, and
  already-exited statuses correctly; priority ordering is asserted.
- The fallback clocksource passes the same monotonicity and sleep tests.

### Implementation

[`src/time.zig`](../../src/time.zig) is the clocksource module. It detects the
TSC and invariant-TSC CPUID bits, calibrates a usable TSC with three 20 ms
PIT-channel-2 samples (median rate, 2% stability bound, 100 MHz-10 GHz range),
and exposes `nowNs()`, `info()`, and `msToTicks`/`nsToTicks`. `syncAll()` stamps
every online CPU through IPI 243 and stores a per-CPU offset to the BSP timeline;
`nowNs()` applies a global atomic maximum clamp so no caller sees a backward
step. When the TSC is forced off, missing, non-invariant, unstable, or out of
range, CPU 0's 100 Hz ticks drive the same API and `info()` reports the reason.

[`src/sched.zig`](../../src/sched.zig) replaces the full blocked-task scan with a
per-CPU binary min-heap of finite deadlines. `sleepMs`/`sleepNs` round a
duration up to ticks, `join` supports a stored exit status and a millisecond
timeout, and `Priority` (`low`/`normal`/`high`) adds a base score to a task's
waiting age. The starvation policy is explicit: low catches normal after 10
ticks and high after 20, so priorities bias latency but never starve. Join is
single-waiter per task; unreaped joinable slots are retained until `join` or
`detach`. Vectors 54 (join) and 243 (TSC sync) were added to the IDT and stub
tables.

Task migration and load balancing were deliberately left for M20.

### Recorded validation

`zig build test` passed with the normal selftest, the fault test, and the
fallback boot image. The KVM run exposed `+invtsc` and reported:

```text
time: tsc=1 invariant=1 calibrated=1 hz=2501183000 source=tsc reason=none
m15: tsc supported=1 invariant=1 calibrated=1 hz=2501183000 source=tsc reason=none
m15: rate_ns=198760384 expected_ns=200000000 tolerance_ns=40000000
m15: sync cpus=4 skew=190817 ns
m15: cross-cpu skew_ns=48841 sleep_ns=49120356 tolerance_ns=50000000
m15: deadlines pushes=1 pops=1 sleep_ns=49930354 ticks=5
m15: join joined=joined/42 already=already_finished/7 twice=invalid timeout=timeout retry=joined/9
m15: priority order=2,1,0 count=3
m15: fallback source=ticks monotonic=1 sleep_ns=50000000
selftest: M15 checks passed
```

The TCG run correctly reported `invariant=0` and
`source=ticks reason=non_invariant`, and passed the same checks. The `force_pit`
image additionally reported `time: tsc=1 invariant=1 calibrated=0 hz=0
source=ticks reason=forced` and `timer: source=pit, 100 Hz, IRQ0 unmasked`.
`zig fmt --check src build.zig` and `git diff --check` passed. See
[testing](testing.md) for the full matrix and limitations.

### Non-goals

- Task migration and load balancing; these remain in M20.
- Multiple concurrent joiners or a general process-reaping API; M17 owns the
  process lifecycle.
- Replacing the 100 Hz scheduler tick with high-resolution timers.
- TSC-deadline mode, per-CPU clocksource selection, or NTP-style rate
  correction.

## M16: ring 3, address spaces, and syscalls (complete)

### Goal

Establish the first isolation boundary: a user task with its own address space
and a minimal syscall path.

### Scope

1. **Address spaces** — one private low-half PML4 per task, with the kernel
   high half shared.
2. **Privilege transition** — ring-3 entry, a DPL3 syscall gate (`int 0x80`
   first), `swapgs`, per-CPU TSS `RSP0`, and a per-task kernel stack.
3. **User memory** — `copyFromUser`/`copyToUser` with range and canonical
   address validation.
4. **Syscalls** — `write`, `exit`, `yield`, `sleepMs`, and `getpid`.
5. **Minimal test-only loader** — load exactly one embedded ELF64 test
   program with `PT_LOAD` segments. This loader is deliberately minimal and is
   not the general process loader.
6. **CR3 switching** — switch address spaces on task switch and tear down the
   user half on exit.

### Tests

- User `write` reaches the serial console; `exit` returns a status.
- A user NULL fault kills only the offending task.
- Two user tasks cannot access each other's mappings.
- Timer preemption works while a user task is running.
- Invalid user pointers are rejected without a kernel panic.

### Non-goals

- General ELF validation, PIE, dynamic linking, `exec`, and `argv`.
- General process creation and reaping; these belong to M17.

### Results

All scope items are implemented:

- `vmm.zig` creates a private low-half PML4 that shares kernel entries
  `256..512`, maps user pages with the user bit at every level, translates and
  copies user ranges with canonical and per-page validation, switches `CR3`, and
  destroys the private half. Created/destroyed counters are exposed for tests.
- `gdt.zig` adds DPL3 user code (`0x18`) and data (`0x20`) selectors. The TSS
  descriptors move to `0x28 + cpu * 0x10`.
- `interrupts.S` executes `swapgs` on entry from ring 3 and before returning to
  a user frame; `idt.zig` installs a DPL3 gate for vector 128.
- `sched.zig` gives every task a PML4 and a kernel-stack top, creates ring-3
  tasks with an `iretq` frame, switches `CR3` and TSS `RSP0` on every task
  switch, and tears down the private low half without holding `task_lock` across
  `pmm.lock`.
- `syscall.zig` implements `write` (1), `exit` (2), `yield` (3), `sleepMs` (4),
  and `getpid` (5) over the saved-register frame. Errors are `-EBADF`, `-EFAULT`,
  and `-ENOSYS`.
- `user.zig` loads the single embedded ELF64 fixture through `PT_LOAD`, maps its
  segments at `0x400000`, and adds private data (`0x500000`), optional extra
  (`0x600000`), and four-page stack (`0x700000`..`0x704000`) pages.
  `src/user/demo.S` builds the fixture; `tools/build-user.sh` regenerates the
  checked-in `demo.elf`.

Validation ran the full matrix: default KVM, TCG, `SMP=2`, `SMP=1`, and Debug
all passed, and the default run logged:

```text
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
```

Limitations carried into M17: no NX/W^X, no guard page, no general ELF
validation, no `argv`, and no process creation/reaping. The loader is a test
fixture loader by design.

## M17: ELF64 loading and process lifecycle (complete)

### Goal

Turn the M16 test-only loader into a general process model.

### Scope

1. **ELF validation** — magic, class, machine, bounds, overlap, and supported
   `ET_EXEC` program headers.
2. **W^X and NX** — code RX, data and stack RW+NX, guard pages, and EFER.NXE.
3. **Initial stack** — `argc`, `argv`, `envp`, and alignment.
4. **Process API** — `spawn`, `wait`, `reap`, a process table, exit-status
   storage, and generation IDs so finished slots are not confused with live
   tasks.
5. **Teardown** — free user pages, destroy the PML4, issue TLB shootdowns, and
   safely reuse finished task slots.

### Tests

- Load and run an embedded ELF; spawn and reap two processes concurrently.
- Waiting returns the expected status; a timeout path is covered.
- An NX violation kills only the offending process.
- Failed loads are rejected without leaking pages or address spaces.
- Address spaces are reclaimed and reusable after reaping.

### Results

All scope items are implemented:

- `cpu.zig` detects NX through CPUID leaf `0x8000_0001` and sets `EFER.NXE`.
  `vmm.init` refuses to start without NX, and every AP enables NXE in `ap_main`
  before it can run a user task.
- `vmm.zig` adds `execute_disable` and the `user_rx` (readable/executable),
  `user_ro_nx`, and `user_rw_nx` leaf flags, plus `mapUserPageFlags` for an
  explicit user-leaf policy.
- `user.zig` validates ELF64 `ET_EXEC` `EM_X86_64` images before mapping:
  class, encoding, version, header size, program-header table bounds, segment
  bounds, page congruence, alignment, W+X rejection, segment overlap, stack
  overlap, and an entry point inside an executable segment. It maps RX code,
  RO+NX read-only data, and RW+NX writable data, then builds a SysV initial
  stack with `argc`, `argv`, a terminating NULL, `envp`, a terminating NULL,
  pushed strings, and 16-byte alignment. Every failure path destroys the partial
  address space.
- The user stack occupies four pages ending at `0x0000_0000_7fff_f000`; the page
  below it at `0x0000_0000_7fff_a000` is never mapped, so overflow faults.
- `process.zig` adds a 16-slot process table. `spawn` reserves a slot, allocates
  a 16 KiB kernel stack, loads the image, creates a joinable ring-3 task, and
  publishes a generation-tagged `Handle`. `wait` polls `sched.taskStatus` at
  tick granularity and stores the status until `reap`, which detaches the
  scheduler task and frees the kernel stack. A stale generation is `invalid`.
- `sched.taskStatus(id)` snapshots a task's state and exit status without
  consuming the scheduler's single join slot.
- `src/user/proc.S` and `src/user/proc.ld` build a three-segment `proc.elf`
  fixture; `tools/build-user.sh` regenerates it alongside `demo.elf`.

Validation ran the full matrix: default KVM, TCG, `SMP=2`, `SMP=1`, and Debug
all passed, and the default run logged:

```text
m17: proc argv=m17proc,basic env=M17=1
m17: argv status=42 pid=1 gen=2
m17: concurrent statuses=42,43
m17: wait timeout=timeout retry=exited/43
m17: generation advanced=1 stale=invalid
m17: nx fault status=-15 sibling=44
m17: guard fault status=-15 sibling=44
m17: bad loads rejected=4
m17: reclaim aspaces created=10 destroyed=10 free_pages_match=1
m17: process table slots=0 live=0 spawned=10 reaped=10
selftest: M17 checks passed
```

The loader is still `ET_EXEC`-only: no PIE, dynamic linking, `exec`, or
demand paging. The process API is kernel-side; the ring-3 syscall ABI is
unchanged. These limitations are recorded in
[technical debt](../development/technical-debt.md).

## M18: PCI, virtio-blk, and VFS/initramfs (complete)

### Goal

Read real storage through a virtio block device and expose files to the process
model.

### Scope

1. **PCI enumeration** — legacy config-space access (`0xCF8`/`0xCFC`) first;
   ECAM is optional and depends on MCFG.
2. **IOAPIC and MSI-X stay separate** — IOAPIC routing from M14 is not MSI-X.
   MSI-X requires its own PCI capability discovery, table mapping, vector
   allocation, and per-vector masking.
3. **virtio-blk, polling first** — feature negotiation, virtqueues, descriptor
   chains, and block completion by polling. This is the required path.
4. **MSI-X extension** — within M18 only after polling works, add MSI-X with
   its own capability and interrupt setup. Interrupt delivery must be tested
   independently of the polling path.
5. **Block layer and VFS** — 512-byte sector access, a sector-pattern test, a
   minimal VFS, and a read-only FAT16/FAT32 driver.
6. **Initramfs fallback** — Limine modules and a tar reader for tests and for
   systems without a block device.
7. **Disk image generation** — a Python script builds the test image; no
   `sudo`, `mtools`, `xorriso`, or `losetup`.

### Tests

- Enumerate PCI devices and identify virtio-blk.
- Read and write known sector patterns through the polling path.
- Mount the generated FAT image and read a known file.
- Load and run `init` from the filesystem.
- If MSI-X is implemented, verify its capability setup and interrupt
  completion separately; the polling tests must keep passing.
- Read a known file from the Limine-module initramfs.

### Results

The polling path, block layer, FAT16/FAT32 driver, VFS, and initramfs landed.
MSI-X was intentionally not implemented, so the required polling path stays the
only completion mechanism and the interrupt extension remains planned.

- [`src/drivers/pci.zig`](../../src/drivers/pci.zig) implements legacy
  `0xCF8`/`0xCFC` enumeration for buses 0-255, all slots, and every function of
  a multi-function device. It decodes I/O, 32-bit MMIO, and 64-bit MMIO BARs,
  walks the capability list, and enables the command bits a driver requests.
  Firmware-assigned BARs are used as-is; ECAM/MCFG is not implemented.
- [`src/drivers/virtio_blk.zig`](../../src/drivers/virtio_blk.zig) implements
  the legacy virtio 0.9.5 interface over BAR0: reset, feature negotiation with
  no optional bits, one split virtqueue, a three-descriptor request chain
  (header/data/status), a page-aligned bounce buffer, and used-ring polling with
  a bounded timeout. Reads and writes share the chain and differ only in the
  request type and the device-write flag. The queue lives in one physically
  contiguous allocation and the driver verifies its HHDM mapping before handing
  physical addresses to the device.
- [`src/fs/block.zig`](../../src/fs/block.zig) adds the sector interface with
  range validation and an optional write function.
- [`src/fs/fat.zig`](../../src/fs/fat.zig) mounts 512-byte-sector FAT16 and
  FAT32 volumes, resolves ASCII paths case-insensitively, decodes short and
  VFAT long names, follows cluster chains, and reads files at arbitrary offsets.
  FAT12 is rejected; the driver never writes and owns no mutable global state.
- [`src/fs/vfs.zig`](../../src/fs/vfs.zig) is a fixed eight-entry mount table
  with longest-prefix matching and stateless file reads. `/` is backed by FAT
  and `/initramfs` by the tar archive.
- [`src/limine.zig`](../../src/limine.zig) adds the Limine module request and
  file layout; [`src/initramfs.zig`](../../src/initramfs.zig) exposes the
  module; [`src/fs/tar.zig`](../../src/fs/tar.zig) reads ustar archives with
  checksum validation and prefix support.
- [`tools/mkdisk.py`](../../tools/mkdisk.py) generates a 4 MiB FAT16 image with
  `HELLO.TXT`, a multi-cluster `BIG.BIN`, `SUB/NESTED.TXT`, and a copy of
  `proc.elf` as `INIT.ELF`; [`tools/mkinitramfs.py`](../../tools/mkinitramfs.py)
  generates the module tar. Neither needs root or external filesystem tools.
- [`src/storage.zig`](../../src/storage.zig) is the shared bring-up path:
  enumerate PCI, initialize virtio-blk, mount FAT at `/`, and mount the Limine
  module at `/initramfs`. Normal boot calls it and logs a non-fatal summary;
  the selftest calls the same function and then exercises the direct FAT API,
  the VFS, the tar reader, and `process.spawn`/`wait`/`reap` with `INIT.ELF`.

Validation ran the full matrix: default KVM, TCG, `SMP=2`, `SMP=1`, and Debug
all passed. The default run logged:

```text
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

Limitations carried forward: polling only, no MSI-X, legacy virtio only, no
modern virtio capability walk, read-only FAT with no create/delete/rename,
FAT12 unsupported, no directory streams or permissions in the VFS, no
`open`/`read` syscalls, and one outstanding block request at a time. These are
recorded in [technical debt](../development/technical-debt.md) and in the
[storage architecture page](../architecture/storage.md).

## M19: virtio-net and network stack (complete)

### Goal

Add a small, testable network path.

### Scope

- virtio-net receive/transmit queues and completion handling.
- Ethernet framing, ARP, IPv4, ICMP echo, UDP, and loopback.
- A minimal socket-style API.
- A DNS query smoke test through QEMU user-mode networking.
- TCP and full DHCP are deferred unless the lower layers land cleanly.

### Tests

- Report the MAC address and configured IPv4 address.
- Answer ARP and receive an ICMP echo reply from the QEMU gateway.
- Exchange a UDP datagram and verify loopback.
- All earlier milestones remain green under KVM and TCG.

### Results

The network path landed with polling only and a static IPv4 configuration.
TCP, DHCP, MSI-X, modern virtio, and socket syscalls remain deferred.

- [`src/drivers/virtio_net.zig`](../../src/drivers/virtio_net.zig) implements
  the legacy virtio-net device (`0x1000`) over the I/O BAR. It negotiates only
  `VIRTIO_NET_F_MAC`, sets up receive queue 0 and transmit queue 1, keeps one
  physically contiguous ring per queue, and handles the legacy 10-byte
  virtio-net header. The receive ring holds sixteen 2 KiB buffers in one
  contiguous pool; a completed buffer is copied out and republished
  immediately. Transmit uses one static buffer and one outstanding request.
  Completion polling compares the device's used index with a driver-side count
  of consumed completions, so a completion that arrives before the driver
  polls is not lost.
- [`src/net/ethernet.zig`](../../src/net/ethernet.zig),
  [`arp.zig`](../../src/net/arp.zig), [`ipv4.zig`](../../src/net/ipv4.zig),
  [`icmp.zig`](../../src/net/icmp.zig), [`udp.zig`](../../src/net/udp.zig), and
  [`dns.zig`](../../src/net/dns.zig) are pure packet modules with host tests.
  IPv4 rejects fragments and bad header checksums; ICMP implements echo;
  UDP validates the pseudo-header checksum; DNS builds A/IN queries and walks
  compressed answers.
- [`src/net/net.zig`](../../src/net/net.zig) dispatches frames, keeps an
  eight-entry ARP cache, selects the gateway for off-subnet destinations,
  delivers loopback packets through the normal receive path, and exposes an
  eight-slot UDP socket table. `udpBind`/`udpRecv`/`udpUnbind` and
  `dnsQuery`/`dnsQueryTo` are the kernel-side API.
- [`src/network.zig`](../../src/network.zig) owns the fixed QEMU addresses:
  `10.0.2.15/24`, gateway `10.0.2.2`, DNS `10.0.2.3`.
- [`tools/dns_stub.py`](../../tools/dns_stub.py) answers `10.0.2.2:5353` with a
  fixed A record, so the DNS smoke test is deterministic and does not depend on
  the host resolver or internet access. QEMU user networking carries the query
  from the guest to the host alias.
- `tools/run.sh` replaces `-net none` with a user-mode netdev and a legacy
  virtio-net device (`disable-modern=on`), starts the DNS stub for the smoke
  test, and asserts the M19 markers.

Validation ran the full matrix: default KVM, TCG, `SMP=2`, `SMP=1`, and Debug
all passed. The default run logged:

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

Limitations carried forward: polling only, no MSI-X or modern virtio, one NIC,
one outstanding transmit, static configuration, no DHCP/TCP/IPv6, no
fragmentation or reassembly, no dynamic routing, a small non-ageing ARP cache,
one pending datagram per UDP socket, and no ring-3 socket syscalls. These are
recorded in [technical debt](../development/technical-debt.md) and in the
[network architecture page](../architecture/network.md).

## M20: robustness, SMP maturity, and observability (complete)

### Goal

Make the kernel diagnosable and hard to break under stress.

### Scope

1. **Serial shell** — `help`, `ps`, `mem`, `cpus`, `time`, `pci`, `mounts`, and
   `net`.
2. **Panic diagnostics** — stack unwinding and per-CPU state dumps.
3. **NMI watchdog** — the test must deliver an NMI to another CPU, not only to
   the initiating CPU. The NMI handler must be safe for NMI context: no
   ordinary locks, no dynamic allocation, no blocking, and no reliance on
   scheduler state.
4. **Migration and load balancing** — move ready tasks between CPUs while
   preserving affinity and wakeup correctness.
5. **Failure injection** — PMM exhaustion, VMM mapping failure, and heap growth
   failure; callers must return errors rather than panic.
6. **Stress** — a long-running combination of allocation, TLB shootdown,
   timers, and user processes.

### Tests

- Scripted shell commands produce expected output.
- A panic test produces a plausible stack and per-CPU dump.
- The NMI watchdog test sends an NMI to a different CPU, observes it in the
  handler, and verifies the target CPU continues afterwards.
- The NMI handler is audited and tested to take no ordinary locks and perform
  no allocation.
- Failure injection returns errors without panicking or leaking resources.
- Migration is observed on more than one CPU without lost wakeups.
- A sustained stress run passes under KVM and TCG.

### Results

M20 landed with all six pieces and a dedicated panic-test image.

- [`src/shell.zig`](../../src/shell.zig) implements the eight read-only commands.
  `execute()` is reusable from the selftest, while `taskEntry()` is the
  interactive COM1 task created on the normal boot path. `serial.tryReadByte()`
  adds non-blocking COM1 input; the shell sleeps instead of spinning when idle.
  `sched.taskCount`/`taskInfoAt` provide the `ps` snapshot, and `vfs.mountAt`
  provides the `mounts` view.
- [`src/diagnostics.zig`](../../src/diagnostics.zig) replaces the old one-line
  panic. It writes directly to COM1 without the console/serial locks, dumps a
  lock-free per-CPU snapshot, and walks the RBP chain with translation and
  canonical-address checks. The build keeps `-fno-omit-frame-pointer`.
- [`src/watchdog.zig`](../../src/watchdog.zig) records NMI counts and the
  interrupted RIP with atomics. `lapic.sendNmi` uses ICR delivery mode 4 in both
  xAPIC and x2APIC modes. The IDT installs vector 2 with IST2, backed by a
  per-CPU 8 KiB NMI stack in the TSS. `isr_dispatch` handles vector 2 before the
  generic exception path; the handler takes no ordinary locks, allocates
  nothing, does not block, and does not read scheduler state.
- [`src/sched.zig`](../../src/sched.zig) adds `Task.migratable` and
  `CreateOptions.migratable` (default `false`). An idle CPU steals one ready
  migratable task from another CPU under `task_lock`, updates `task.cpu`, and
  counts the migration. Wakeups follow the current CPU. A blocking CPU goes to
  idle instead of stealing immediately, so one CPU cannot drain the ready queue
  before the other idle CPUs tick.
- [`src/memory/pmm.zig`](../../src/memory/pmm.zig),
  [`src/memory/vmm.zig`](../../src/memory/vmm.zig), and
  [`src/memory/heap.zig`](../../src/memory/heap.zig) add one-shot
  `failNextAlloc`, `failNextMap`, and `failNextGrow` hooks plus
  `heap.growForTest`. The selftest verifies error propagation, retry, and no
  leaked pages or mapped bytes.
- The M20 stress test combines heap allocation, map/unmap with TLB shootdowns,
  clock reads, sleeps, and two user processes. Worker address ranges are
  pre-mapped so the measured PMM free-page count must return exactly to
  baseline.
- [`build.zig`](../../build.zig) adds the `test_panic` option and a fifth panic
  image; [`tools/run.sh`](../../tools/run.sh) adds `--test-panic` and the M20
  marker assertions.

Validation ran the full matrix: default KVM, TCG, `SMP=2`, `SMP=1`, and Debug
all passed. The default run logged:

```text
selftest: checking M20 robustness and observability
m20: shell script begin
commands: help ps mem cpus time pci mounts net
shell: help commands=8
shell: mem total_pages=49823 free_pages=49774 used_pages=49 heap_mapped=65536 ...
shell: cpus online=4 mask=0xf
shell: time source=tsc ns=... ticks=... hz=100 tsc_hz=... synced=4
shell: pci devices=8
shell: mounts count=2
shell: net configured=1 mac=52:54:00:12:34:56 ip=10.0.2.15 gateway=10.0.2.2 dns=10.0.2.3
shell: ps tasks=8
shell: script done
m20: failure injection pmm=ok vmm=ok heap=ok free_pages=49774 heap_mapped=65536->131072
m20: nmi target=1 count=1 total=1 rip=0xffffffff80048a32 ticks=106->107
m20: migration workers=4 observed_cpus=3 migrations=2 mask=0xb
m20: stress workers=4 user=1 errors=0 tlb=160 free_pages=49754->49754
selftest: M20 checks passed
```

The panic-test image logged:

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

Limitations carried forward: the shell is read-only and single-line; panic
unwinding relies on frame pointers and stops at the first suspicious frame; the
NMI watchdog records counters but does not reset a stuck CPU; migration is
idle-path work stealing with no periodic balancing or running-task migration;
failure injection covers three entry points; and the stress test is bounded
rather than a long soak. These are recorded in
[technical debt](../development/technical-debt.md) and in the
[diagnostics page](../architecture/diagnostics.md).

## M21: process-facing syscalls and Zig userland (complete)

### Goal

Turn the M16 test ABI into a small process-facing interface and prove it from a
real ring-3 program written in Zig.

### Scope

1. **Shared ABI** — one header for syscall numbers, flags, errors, `Stat`, and
   the user heap/mmap layout, imported by both the kernel and userland.
2. **File descriptors** — per-task table over the VFS and console, with
   `open`, `read`, `write`, `close`, `fstat`, `stat`, and `lseek`.
3. **User memory** — a growable `brk` heap and anonymous private `mmap`.
4. **Write contract** — optional VFS backend write path; read-only mounts must
   return `EROFS` rather than discard data.
5. **Zig userland** — a freestanding Zig test program linked at a fixed
   low-half address, embedded in the kernel, spawned through the M17 process
   model, and validated by a new selftest.

### Tests

- A ring-3 program opens and reads an existing FAT file, checks its size with
  `fstat`, seeks and re-reads, closes it, and observes `EBADF` afterwards.
- `stat` resolves a nested path without an open descriptor.
- `brk` grows by two pages; the new pages are zero-filled and writable.
- Anonymous `mmap` returns a page-aligned address above the mapping base, with
  zero-filled, writable pages.
- A write-mode `open` returns `EROFS`; a missing path returns `ENOENT`.
- The process exits 0, is reaped, and leaves the process table empty.
- The existing M0-M21 tests still pass.

### Results

M21 landed with a real Zig userland image rather than another assembly fixture.

- [`src/user_abi.zig`](../../src/user_abi.zig) defines syscalls 1-13, the
  `EBADSYS`/`ENOENT`/`EBADF`/`EROFS` family, `open`/`seek`/`prot`/`map` flags,
  the 16-byte `Stat`, `max_fds = 16`, and the 64 MiB heap and 512 MiB anonymous
  windows. It has no kernel imports.
- [`src/fd.zig`](../../src/fd.zig) adds a fixed 16-slot table stored directly in
  `sched.Task`. Descriptors 0-2 are console input/output; `open` uses the lowest
  free slot at or above 3. Each descriptor owns its offset. The table is reset
  in `finishTaskLocked`.
- [`src/syscall.zig`](../../src/syscall.zig) implements the dispatcher. User
  pointers are copied through the VMM in 256-byte chunks, `brk` maps zero-filled
  `RW+NX` pages, and `mmap` supports anonymous private mappings with optional
  `MAP_FIXED`. Write-mode `open` flags return `EROFS`.
- [`src/fs/vfs.zig`](../../src/fs/vfs.zig) adds an optional `write_fn` and a
  `File.writable()`/`File.write()` pair. FAT and tar leave the hook null.
- [`src/user/m21.zig`](../../src/user/m21.zig),
  [`src/user/m21_start.S`](../../src/user/m21_start.S), and
  [`src/user/m21.ld`](../../src/user/m21.ld) build the Zig fixture.
  [`tools/build-user.sh`](../../tools/build-user.sh) compiles it with
  `zig build-obj -target x86_64-freestanding`, passes `user_abi.zig` as a module,
  and links it with the host `as`/`ld`.
- [`src/main.zig`](../../src/main.zig) adds `selftestM21`, and
  [`tools/run.sh`](../../tools/run.sh) asserts the `m21:` markers.

The default KVM run logged:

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

Limitations carried forward: the VFS is still read-only, so `open` with any
write flag returns `EROFS`; there are no directory streams, permissions,
`fork`/`exec`, `munmap`, `mprotect`, file-backed `mmap`, console input, or
signals. The Zig program is a test image, not a libc. These are recorded in
[technical debt](../development/technical-debt.md) and in the
[userland page](../architecture/userland.md).

## M22: writable root and user shell (complete)

### Goal

Replace the read-only FAT root with a writable in-memory root, expose directory
and file-write syscalls, add user process creation and waiting, and hand the
serial console to a small Zig userland with an interactive shell.

### Scope

1. **Writable root** — a RAM filesystem at `/`; FAT remains a read-only volume
   at `/fat`, and the tar initramfs remains at `/initramfs`.
2. **Directory and write syscalls** — `getdents`, `mkdir`, `unlink`, and
   write-mode `open` with `O_CREAT`, `O_TRUNC`, and `O_APPEND`.
3. **Process control** — `spawn` from a VFS path plus `wait` with an optional
   timeout and reaping.
4. **Zig userland** — one freestanding multicall image installed as `init`,
   `sh`, `ls`, `cat`, and `m22test`, with `init` starting an interactive shell
   on normal boot.
5. **Console input** — a non-blocking UART read primitive that the syscall layer
   turns into a blocking read.

### Tests

- A ring-3 program creates, writes, reads, stats, appends to, truncates, lists,
  and unlinks files under `/tmp` on the writable root.
- A write to `/fat` still returns `EROFS`.
- The same program spawns `/bin/cat` and `/bin/ls` through `spawn`/`wait`, checks
  their output and exit status, and leaves the process table empty after reap.
- Normal boot loads `/bin/init`, which spawns `/bin/sh`; an interactive harness
  sends `help`, `ls /`, `cat /etc/motd`, and `echo hello zig` over the serial
  port and checks the replies.
- The existing M0-M21 tests still pass.

### Results

M22 landed with the same writable root used by both the selftest and normal
boot.

- [`src/fs/ramfs.zig`](../../src/fs/ramfs.zig) implements a flat, bounded RAM
  filesystem: 64 nodes, 128-byte paths, 63-byte names, and 64 KiB per file. It
  supports create, write, append, truncate, unlink, and `readdir`, with one
  IRQ-safe lock and heap-backed contents.
- [`src/fs/vfs.zig`](../../src/fs/vfs.zig) gained explicit directory entries and
  optional `write`, `create`, `unlink`, `truncate`, and `readdir` hooks, plus
  `File.write/truncate/readdir`, `create`, `mkdir`, `unlink`, and the
  `writable`/`creatable`/`removable` capability checks.
- [`src/storage.zig`](../../src/storage.zig) mounts RAMFS at `/`, creates the
  mount-point directories, installs the userland and `/etc/motd`/`/README`, then
  mounts the tar archive at `/initramfs` and FAT at `/fat`.
- [`src/user_abi.zig`](../../src/user_abi.zig) defines syscalls 14-18, the new
  error codes, the directory stat kind, `Dirent`, `max_args = 8`,
  `max_arg_len = 64`, and `max_spawn_image = 64 KiB`.
- [`src/fd.zig`](../../src/fd.zig) enforces access modes, rejects directory reads
  with `EISDIR`, and drains the UART non-blocking for fd 0.
- [`src/syscall.zig`](../../src/syscall.zig) implements `getdents`, `mkdir`,
  `unlink`, `spawn`, `wait`, write-mode `open`, directory-aware `stat`/`fstat`,
  and the blocking console read loop.
- [`src/user/m22.zig`](../../src/user/m22.zig) is the multicall userland;
  [`src/user/m22_start.S`](../../src/user/m22_start.S) and
  [`src/user/m22.ld`](../../src/user/m22.ld) provide its entry shim and layout.
- [`src/main.zig`](../../src/main.zig) adds `selftestM22` and starts
  `/bin/init` on normal boot with an in-kernel shell fallback.
- [`src/process.zig`](../../src/process.zig) changed `wait` to sleep between
  checks instead of busy-yielding. A busy yield inside the syscall runs with
  interrupts disabled and can keep the CPU from its idle task, starving the
  timer that must wake a blocked child.

The default KVM run logged:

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

The interactive serial harness additionally observed:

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

Limitations carried forward: the writable root is in memory and is lost on
reboot; it is flat and bounded; FAT remains read-only; there is no `fork`/`exec`,
`pipe`, signal, `munmap`, `mprotect`, or file-backed `mmap`; console input is
polled in 10 ms sleeps rather than interrupt-driven. These are recorded in
[technical debt](../development/technical-debt.md) and in the
[userland page](../architecture/userland.md).

## M23: pipes and descriptor inheritance (complete)

### Goal

Give the userland real pipes, `dup`/`dup2`, and descriptor inheritance across
`spawn`, so the shell can run pipelines and redirections instead of treating
every command as an isolated console program.

### Scope

1. **Pipes** — bounded, refcounted kernel pipe objects with EOF and `EPIPE`
   semantics, exposed through syscalls 19-21.
2. **Descriptor table** — pipe ends, reference-counted `close`/`closeAll`,
   `dup`/`dup2`, and a selective child-table export.
3. **Spawn inheritance** — a 16-bit mask in `r10`; zero keeps the old fresh-stdio
   behavior, while set bits clone the selected parent descriptors.
4. **Shell grammar** — `|`, `<`, `>`, and `>>`, with up to four stages and an
   `/bin/echo` applet so `echo` can participate in pipelines.
5. **Blocking I/O** — pipe reads and writes retry in 10 ms sleeps from the
   syscall layer, mirroring the existing console and `wait` pattern.

### Tests

- A ring-3 program performs a pipe round trip, observes EOF after the last
  writer closes, and observes `EPIPE` after the last reader closes.
- `dup2` redirects stdout to a file and a saved `dup` restores it.
- 8 KiB is pushed through a pipe into a spawned `sh -c "cat > ..."`, forcing the
  writer to block on a full pipe.
- The shell runs `cat /etc/motd | cat > ...`, `echo hi | cat > ...`, and
  `cat /etc/motd > ...`, and the files match.
- Host tests cover the ring's empty/full/wrap behavior.
- The existing M0-M22 tests still pass.

### Results

M23 keeps the single multicall image and adds no persistent state.

- [`src/pipe_ring.zig`](../../src/pipe_ring.zig) is a pure bounded ring: 4 KiB,
  wrap-aware, with short reads/writes and host tests.
- [`src/pipe.zig`](../../src/pipe.zig) owns a fixed pool of 16 pipes with an
  IRQ-safe lock, reader/writer reference counts, EOF, and `EPIPE`. It never
  sleeps; it returns `EAGAIN` and leaves scheduling to the syscall layer.
- [`src/fd.zig`](../../src/fd.zig) adds `pipe_read`/`pipe_write` slots,
  refcounted `close`/`closeAll`, `dup`, `dup2`, and `select`, which builds a child
  table from an inheritance mask and retains only the selected ends.
- [`src/syscall.zig`](../../src/syscall.zig) implements `pipe`, `dup`, `dup2`,
  the spawn mask, `ESPIPE`/`ENOTDIR`/pipe stat handling, and blocking pipe I/O.
  A pipe write completes the whole request instead of reporting a short transfer.
- [`src/user_abi.zig`](../../src/user_abi.zig) defines syscalls 19-21, `EPIPE`,
  `ESPIPE`, `stat_kind_pipe`, and `spawn_default_fds`.
- [`src/process.zig`](../../src/process.zig) and
  [`src/sched.zig`](../../src/sched.zig) thread the selected table into task
  creation and release it on failure and exit.
- [`src/user/m22.zig`](../../src/user/m22.zig) adds `pipe`/`dup`/`dup2` shims, a
  pipeline parser and executor, redirection save/restore, a stdin-capable `cat`,
  `/bin/echo`, and `m23test`.
- [`src/storage.zig`](../../src/storage.zig) installs `/bin/echo` and
  `/bin/m23test`; [`src/main.zig`](../../src/main.zig) adds `selftestM23`.
- [`tools/run.sh`](../../tools/run.sh) asserts the M23 markers, including that
  the pipe pool is empty after the test.

The default KVM run logged:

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

Limitations carried forward: there is still no `fork`/`exec`, no signals or job
control, no background `&`, and no `SIGPIPE`; pipes poll with a fixed 10 ms
sleep; the pool is fixed at 16 pipes; and `dup` copies a file offset instead of
sharing the file description. The shell has no quoting or variable expansion.
These are recorded in [technical debt](../development/technical-debt.md) and in
the [userland page](../architecture/userland.md).

## Later work

The following items remain deferred beyond M23. They are ordered by
dependency, not by priority.

| Item | Status | Notes |
| --- | --- | --- |
| Reclaim partial heap growth | **PLANNED** | A failed grow leaks the reserved-but-unmapped tail. |
| Physical memory above 4 GiB | **PLANNED** | PMM bitmap is sized for 4 GiB. |
| Heap `resize`/`remap` | **PLANNED** | Currently `noResize`/`noRemap`. |
| Per-CPU heap arenas | **PLANNED** | One global lock serializes all allocations. |
| PCID/generation TLB fast path | **PLANNED** | Shootdowns currently use global mailboxes. |
| More than 8 CPUs | **PLANNED** | `max_cpus = 8`; GDT/TSS layout must change. |
| Persistent writable storage | **PLANNED** | The M22 root is RAM-only; on-disk writes, rename, and fsync are not implemented. |
| Permissions and `chdir` | **PLANNED** | Directory streams exist, but there are no mode bits or current-directory state. |
| `fork`/`exec`, signals | **PLANNED** | `spawn` is the only process-creation path, and there is no job control or `SIGPIPE`. |
| Background jobs and job control | **PLANNED** | The shell runs pipelines in the foreground; `&` is not parsed. |
| Shared file descriptions for `dup` | **PLANNED** | `dup` copies `vfs.File` by value, so duplicates have independent offsets; pipes share correctly. |
| `munmap`, `mprotect`, file-backed `mmap` | **PLANNED** | Current `mmap` is anonymous-private only. |
| Interrupt-driven console TTY | **PLANNED** | Console input currently polls the UART in the syscall loop. |
| Linux ABI compatibility subset | **PLANNED** | Optional later path to run static musl/busybox binaries. |

## Milestone history

| Milestone | Status | Summary |
| --- | --- | --- |
| M0 | **IMPLEMENTED** | Higher-half Limine/UEFI boot, framebuffer + COM1 console, HHDM/memory-map reporting, SSE. |
| M1a | **IMPLEMENTED** | Kernel stack, GDT/TSS, IDT, exception dispatcher, PIC remap/mask. |
| M1b | **IMPLEMENTED** | Bitmap PMM with double-free protection. |
| M1c | **IMPLEMENTED** | 4-level paging, HHDM, 64 MiB kernel heap. |
| M2 | **IMPLEMENTED** | IRQ stubs, 100 Hz PIT, preemptive round-robin scheduler. |
| M3 | **IMPLEMENTED** | Cooperative yield/exit, idle task, slot reuse. |
| M4 | **IMPLEMENTED** | Sleep and interrupt-safe locking. |
| M5 | **IMPLEMENTED** | Block/wake with blocked-task counter. |
| M6 | **IMPLEMENTED** | Wait queues with stale-waiter pruning. |
| M7 | **IMPLEMENTED** | Timed waits with signal/timeout distinction. |
| M8 | **IMPLEMENTED** | Mutex with ownership transfer and condition variables. |
| M9 | **IMPLEMENTED** | FPU/SIMD context switching. |
| M10 | **IMPLEMENTED** | Limine MP bring-up, per-CPU stacks/TSS, atomic spinlocks, SMP stress test. |
| Pre-M11 | **IMPLEMENTED** | Interrupt-safe guards, AP setup ordering, accurate diagnostics, task return trampoline, host SMP/test harness fixes. |
| M11 | **IMPLEMENTED** | Per-CPU scheduling, LAPIC/x2APIC IPIs, SMP-aware blocking, TLB shootdown, AP exception/FPU state, expanded tests. |
| M12 | **IMPLEMENTED** | IRQ-safe heap lock, concurrent allocator stress, lock-free TLB mailboxes, IRQ-off and concurrent shootdown tests. |
| M13 | **IMPLEMENTED** | Per-CPU tick counters, AP LAPIC timers, local deadline wakeups, timer-driven AP preemption, calibration and tests. |
| M14 | **IMPLEMENTED** | ACPI/MADT discovery, ISO-based ISA IRQ resolution, IOAPIC driver, CPU 0 LAPIC timer, PIC/PIT fallback, IOAPIC delivery and fallback boot tests. |
| M15 | **IMPLEMENTED** | Invariant-TSC detection and calibration, cross-CPU sync, monotonic nanosecond clock, tick fallback, deadline queue, sleep helpers, join, priorities with ageing. |
| M16 | **IMPLEMENTED** | Ring 3, per-task low-half address spaces with shared kernel high half, `int 0x80` gate, `swapgs`, per-task kernel stacks/TSS `RSP0`, validated user copies, syscalls, CR3 switching, user-half teardown, minimal test-only ELF loader. |
| M17 | **IMPLEMENTED** | General `ET_EXEC` ELF64 validation, W^X/NX, `argc`/`argv`/`envp`, stack guard page, `spawn`/`wait`/`reap`, process table, generation handles, leak-free teardown. |
| M18 | **IMPLEMENTED** | Legacy PCI enumeration, virtio-blk polling, block layer, VFS, FAT16/FAT32, initramfs, generated fixtures. |
| M19 | **IMPLEMENTED** | Legacy virtio-net polling, Ethernet/ARP/IPv4/ICMP/UDP, loopback, fixed UDP sockets, DNS client and deterministic stub. |
| M20 | **IMPLEMENTED** | Serial shell, panic unwinding and per-CPU dump, cross-CPU NMI watchdog, opt-in ready-task migration, PMM/VMM/heap failure injection, mixed stress, panic-test image. |
| M21 | **IMPLEMENTED** | Per-task file descriptors over the VFS, `fstat`/`stat`/`lseek`, growable `brk`, anonymous `mmap`, shared ring-3 ABI, and a freestanding Zig userland fixture. |
| M22 | **IMPLEMENTED** | Writable RAM filesystem root, VFS write/create/mkdir/unlink/truncate/readdir, `getdents`/`spawn`/`wait`, blocking console input, a multicall Zig userland, and an interactive userland shell on normal boot. |
| M23 | **IMPLEMENTED** | Refcounted bounded pipes, `pipe`/`dup`/`dup2`, spawn descriptor-inheritance masks, `EPIPE`/EOF handling, and shell pipelines plus `<`/`>`/`>>` redirection. |

## Related documentation

- [Overview](../architecture/overview.md)
- [Scheduling](../architecture/scheduling.md)
- [Synchronization](../architecture/synchronization.md)
- [SMP bring-up](../architecture/smp.md)
- [Networking](../architecture/network.md)
- [Technical debt](technical-debt.md)
- [Testing](testing.md)
- [Building](building.md)

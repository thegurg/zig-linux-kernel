# Diagnostics and robustness

**Purpose:** describe the M20 observability and robustness features: the serial
shell, panic stack unwinding and per-CPU dumps, the cross-CPU NMI watchdog,
scheduler migration, and test-only failure injection.

**Implementation status:** M20 is **IMPLEMENTED** and exercised by the automated
QEMU smoke test and a dedicated panic-test image. The multi-CPU NMI, migration,
and stress checks skip cleanly when only one CPU is online.

## Serial shell

[`src/shell.zig`](../../src/shell.zig) provides a small line-oriented shell over
COM1. It is deliberately read-only and does not implement filesystem writes or
process control.

| Command | Output |
| --- | --- |
| `help` | Command list and `shell: help commands=8`. |
| `ps` | One line per allocated task slot: id, name, state, CPU, ticks, priority, user/idle/migratable flags. |
| `mem` | PMM total/free/used pages and heap mapped/free/allocated bytes. |
| `cpus` | Online count and mask, then one line per online CPU with LAPIC id, ticks, current task id, and name. |
| `time` | Clocksource, monotonic nanoseconds, tick count, tick rate, TSC frequency, and synchronized CPU count. |
| `pci` | Enumerated devices with bus/slot/function, vendor/device ids, class/subclass, and IRQ line. |
| `mounts` | VFS mount count and each prefix. |
| `net` | Configured flag, MAC, IPv4 address, gateway, and DNS server. |

The shell has two entry points:

- `execute(line)` is the command dispatcher. It is callable directly, which is
  what the M20 selftest uses for deterministic output without depending on host
  input timing.
- `taskEntry` is the interactive task created on the normal boot path. It polls
  COM1 with `serial.tryReadByte()`, echoes printable input, handles backspace,
  and executes complete lines. When no byte is waiting it calls
  `sched.sleepMs(10)` instead of spinning.

`serial.tryReadByte()` checks COM1 line-status bit 0 and reads the data register
only when a byte is ready; it never blocks.

Source: [`src/shell.zig`](../../src/shell.zig),
[`src/arch/x86_64/serial.zig`](../../src/arch/x86_64/serial.zig),
[`src/sched.zig`](../../src/sched.zig) (`taskCount`, `taskInfoAt`).

## Panic diagnostics

[`src/diagnostics.zig`](../../src/diagnostics.zig) replaces the old single-line
panic output. `kernelPanic` in [`src/main.zig`](../../src/main.zig) calls
`diagnostics.dump(message, return_address)` and then exits QEMU with the failure
status.

The dump path is intentionally best-effort and lock-free:

1. Writes the panic message and optional return address directly to COM1. It
   does **not** take the console or serial lock, because the interrupted CPU may
   already hold it.
2. Prints the current CPU index.
3. Prints a per-CPU snapshot for every online CPU and the current CPU: index,
   LAPIC id, online flag, tick count, current task id, and current task name.
   These read atomics and current-task pointers without taking `task_lock`.
4. Walks the RBP chain from the faulting frame. Each candidate frame is
   validated with `vmm.translate` before it is dereferenced, the saved RIP must
   be canonical, and the chain must move to a higher address. This bounds the
   walk and prevents a cycle or a bogus frame from hanging the panic path.
5. Prints the frame count.

The kernel is built with `-fno-omit-frame-pointer`, so the walk produces real
frames for ordinary calls. The panic test uses three `noinline` functions to make
the chain obvious. Stack walking is **PARTIAL** by nature: an optimized or
corrupted frame chain can stop early, and there is no DWARF/CFI unwinder yet.

The panic-test image (`test_panic`) is separate from the `#PF` fault-test image,
so adding diagnostics did not change the existing fault-test expectations.

Source: [`src/diagnostics.zig`](../../src/diagnostics.zig),
[`src/main.zig`](../../src/main.zig), [`src/memory/vmm.zig`](../../src/memory/vmm.zig).

## NMI watchdog

NMI is vector 2. The IDT installs it with IST2, and the GDT/TSS reserves a
per-CPU 8 KiB NMI stack. NMI can therefore run even when the interrupted stack is
exhausted or corrupt.

[`src/watchdog.zig`](../../src/watchdog.zig) implements the handler and the
sender:

- `nmiInterrupt(rip)` increments a per-CPU counter, stores the interrupted RIP,
  and increments a global counter. It uses only atomics.
- `sendTo(destination)` returns false when the LAPIC is not initialized, or sends
  an NMI through the LAPIC ICR (`delivery mode = NMI`).
- [`src/arch/x86_64/lapic.zig`](../../src/arch/x86_64/lapic.zig) supports both
  xAPIC and x2APIC NMI delivery.

Handler constraints are part of the design and are audited in the source:
**no ordinary locks, no allocation, no blocking, no scheduler dependency, and no
console output**. `isr_dispatch` special-cases vector 2 before the generic
exception path, calls `watchdog.nmiInterrupt`, and returns on the IST stack.

The M20 test sends an NMI to a different CPU, waits for the counter to change,
then verifies that the target's tick counter keeps advancing. This proves both
delivery and return.

Source: [`src/watchdog.zig`](../../src/watchdog.zig),
[`src/arch/x86_64/idt.zig`](../../src/arch/x86_64/idt.zig),
[`src/arch/x86_64/gdt.zig`](../../src/arch/x86_64/gdt.zig),
[`src/arch/x86_64/lapic.zig`](../../src/arch/x86_64/lapic.zig).

## Ready-task migration

Tasks still start pinned to the CPU chosen at creation. M20 adds an explicit
`migratable` flag:

- `sched.CreateOptions.migratable` defaults to `false`, so every earlier caller
  keeps the old pinned behavior.
- A migratable task starts on its requested CPU but may be stolen while it is
  **ready**.
- An idle CPU calls `stealReadyLocked` from its timer or reschedule path only
  when it has no local ready task. It picks the highest score (priority plus
  waiting age) among ready migratable tasks on other CPUs.
- The steal updates `task.cpu` under `task_lock` and records a migration. Wakeups
  use the task's current CPU, so a wake that races with the steal either targets
  the old CPU (a harmless reschedule) or the new one.
- A CPU that blocks a task switches to its idle task rather than immediately
  stealing, so one busy CPU cannot drain the ready queue before other idle CPUs
  get a turn.

The M20 test creates four migratable tasks on CPU 0 while the other CPUs are
idle, disables CPU 0 interrupts until the first steal is observed, then verifies
that the tasks ran on more than one CPU and that every task still completed (no
lost wakeup). The wait is bounded by a pause count rather than the tick clock,
because the tick clocksource does not advance while CPU 0 has interrupts
disabled; stopping at the first steal also leaves a task for CPU 0 on a two-CPU
system. Single-CPU runs print `m20: migration skipped cpus=1`.

Migration is **PARTIAL**: it is work-stealing on the idle path, not a full load
balancer. There is no periodic rebalancing, no per-CPU load metric, and no
migration of running tasks.

Source: [`src/sched.zig`](../../src/sched.zig), [`src/main.zig`](../../src/main.zig).

## Failure injection

M20 adds test-only hooks that make the next operation fail:

| Hook | Effect |
| --- | --- |
| `pmm.failNextAlloc()` | The next `allocPage` or `allocContiguous` returns null without touching the bitmaps. |
| `vmm.failNextMap()` | The next `mapPage*` returns false before allocating an intermediate table. |
| `heap.failNextGrow()` | The next heap `growLocked` returns false before reserving virtual space or mapping pages. |

The hooks are one-shot and only used by the selftest. The test verifies that:

- PMM free-page counts are unchanged by the injected failure and the next
  allocation succeeds.
- The failed VMM map does not consume a page; the retry succeeds, and unmap plus
  free works.
- The failed heap growth does not change mapped bytes; the retry grows the heap.

`heap.growForTest(bytes)` exposes the normal growth path to the test without
depending on the current free-list contents; the grown region enters the free
list exactly like a real growth.

Failure injection is **PLACEHOLDER-like test scaffolding**, not a production
fault-injection framework. It only covers the three documented entry points.

Source: [`src/memory/pmm.zig`](../../src/memory/pmm.zig),
[`src/memory/vmm.zig`](../../src/memory/vmm.zig),
[`src/memory/heap.zig`](../../src/memory/heap.zig).

## Sustained mixed stress

`selftestM20Stress` runs four kernel workers plus two user processes. Each worker
repeatedly:

- allocates, fills, and frees a small heap block;
- allocates a physical page, maps it at a per-worker virtual address, writes it,
  unmaps it (triggering a TLB shootdown), and frees the page;
- reads the monotonic clock and sleeps periodically.

The page tables for each worker's address are pre-mapped before the measurement,
so the measured free-page count must return exactly to baseline. The test
asserts zero worker errors, at least one TLB shootdown, successful user-process
exit status 42, and no leaked physical pages.

The workload is bounded so it completes under both KVM and TCG.

## Test markers

The smoke test asserts these M20 lines:

```text
m20: shell script begin
shell: help commands=8
shell: mem total_pages=...
shell: cpus online=...
shell: time source=...
shell: pci devices=...
shell: mounts count=...
shell: net configured=1 ...
shell: ps tasks=...
shell: script done
m20: failure injection pmm=ok vmm=ok heap=ok ...
m20: nmi target=... count=... total=... rip=0x... ticks=...->...
m20: migration workers=4 observed_cpus=... migrations=... mask=0x...
m20: stress workers=4 user=1 errors=0 tlb=... free_pages=...->...
M20 checks passed
```

On a single CPU the NMI and migration lines are replaced by the documented
`skipped cpus=1` lines. The panic-test image is checked separately for
`[panic] M20 panic test`, the per-CPU dump, and at least one stack frame.

## Limitations

- The shell is read-only, single-line, and has no history, piping, quoting, or
  filesystem commands.
- Panic unwinding relies on frame pointers and stops at the first suspicious
  frame; it is not a DWARF unwinder.
- The NMI watchdog records counters and RIP but does not yet detect a hang or
  reset a stuck CPU.
- Migration is idle-path work stealing only; tasks are not migrated while
  running and there is no periodic load balancing.
- Failure injection covers three entry points and is compiled into the selftest
  image rather than being a runtime debug facility.
- The stress test is bounded and deterministic; it is not a long-running soak
  test.

## Related documentation

- [Architecture overview](overview.md)
- [Scheduling](scheduling.md)
- [CPU and interrupts](cpu-interrupts.md)
- [SMP bring-up](smp.md)
- [Testing](../development/testing.md)
- [Technical debt](../development/technical-debt.md)

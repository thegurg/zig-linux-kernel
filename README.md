# zig-kernel

A from-scratch x86_64 kernel written in Zig, booted by [Limine](https://github.com/limine-bootloader/limine) under UEFI. Built for QEMU-first development with a single-command test flow.

## Status
- **M0 complete:** higher-half Limine/UEFI boot, framebuffer + COM1 console, HHDM and memory map reporting, SSE bring-up.
- **M1a complete:** own 64 KiB kernel stack, GDT/TSS (`RSP0` + 8 KiB #DF IST stack), 256-entry IDT, exception dispatcher for vectors 0-31, PIC remap/mask.
- **M1b complete:** bitmap physical page allocator built from the Limine memory map (4 GiB managed cap, zero page reserved, double-free protection).
- **M1c complete:** own 4-level page tables, higher-half kernel mapping, 4 GiB HHDM direct map, and a 64 MiB lazily-mapped kernel heap with `std.mem.Allocator` support.
- **M2 complete:** IRQ gates/stubs, 100 Hz PIT on IRQ0, full 15-GPR interrupt context save/restore, and a preemptive round-robin kernel task scheduler with per-task stacks.
- **M3 complete:** cooperative `yield`/`exit` software interrupts, an idle task that runs when no other task is ready, and reuse of finished task slots.
- **M4 complete:** timer-based blocking sleep (`sched.sleep`), deadline wakeups in the timer tick, and interrupt-safe lock guards (`sync.IrqLock`, `sync.IrqSpinLock`).
- **M5 complete:** explicit indefinite blocking (`sched.block`) and wakeup (`sched.wake`) with a blocked-task counter.
- **M6 complete:** `sched.WaitQueue` with `wait`, `wakeOne` and `wakeAll`, plus pruning of stale waiter entries.
- **M7 complete:** timed wait queues (`WaitQueue.waitTimeout`) that distinguish an explicit signal from a deadline timeout.
- **M8 complete:** blocking `sched.Mutex` with ownership transfer, plus `sched.Condition` with `wait`, `signal` and `broadcast`.
- **M9 complete:** FPU/SIMD context switching with per-task `FXSAVE`/`FXRSTOR` areas.
- **M10 complete:** Limine MP bring-up with per-CPU stacks/TSS, atomic spinlocks, and an SMP stress test.
- **Pre-M11 bugfix pass complete:** per-acquisition interrupt guards, AP SSE/`CR0.WP`/global-TLB setup ordering, accurate diagnostics, a task return trampoline, and a dynamic SMP test assertion.
- **M11 complete:** per-CPU scheduling with pinned tasks and per-CPU idle tasks, LAPIC/x2APIC IPIs, SMP-aware wait queues/mutex/condition variables, TLB shootdown, GS-based per-CPU FPU state on APs, and expanded QEMU tests.
- **M12 complete:** IRQ-safe heap locking with a concurrent allocator stress test, lock-free per-CPU TLB-shootdown mailboxes, and tests for interrupts-disabled targets and concurrent shootdowns.
- **M13 complete:** per-CPU tick counters, AP LAPIC timers calibrated against PIT channel 2, local deadline wakeups, and timer-driven AP preemption.
- **M14 complete:** ACPI RSDP/XSDT/RSDT/MADT parsing, ISO-resolved ISA IRQ0, an IOAPIC redirection driver, a CPU 0 LAPIC timer, a PIT fallback boot image, and IOAPIC delivery tests.
- **M15 complete:** invariant-TSC detection and PIT calibration, cross-CPU TSC synchronization, a monotonic nanosecond clock with a calibrated-tick fallback, a per-CPU deadline queue, `sleepMs`/`sleepNs`, join with exit status and timeout, and priority levels with an explicit anti-starvation policy.
- **M16 complete:** per-task low-half address spaces with a shared kernel high half, ring-3 entry, a DPL3 `int 0x80` gate, `swapgs`, per-task kernel stacks and TSS `RSP0`, validated `copyFromUser`/`copyToUser`, the `write`/`exit`/`yield`/`sleepMs`/`getpid` syscalls, CR3 switching, user-half teardown, and a minimal test-only ELF64 loader.
- **M17 complete:** a validated general `ET_EXEC` ELF64 loader, W^X mappings (RX code, RO+NX data, RW+NX stacks), EFER.NXE on every CPU, a SysV `argc`/`argv`/`envp` initial stack, an unmapped user stack guard page, and a process table with `spawn`/`wait`/`reap`, exit-status storage, and generation-tagged handles.
- **M18 complete:** legacy PCI enumeration, a legacy virtio-blk split-queue polling driver with sector reads and writes, a validated block interface, read-only FAT16/FAT32 with VFAT long names, a longest-prefix VFS, a Limine-module ustar initramfs, and generated FAT/tar test fixtures. `INIT.ELF` is loaded from FAT and run through the process model. MSI-X and modern virtio remain planned.
- **M19 complete:** a legacy virtio-net split-queue polling driver, Ethernet II, ARP resolution, IPv4 with checksums, ICMP echo, UDP, loopback, a fixed UDP socket table, and a DNS client. The smoke test resolves the QEMU gateway, pings it, exchanges UDP over loopback, and queries a deterministic host-side DNS stub through QEMU user networking. TCP, DHCP, MSI-X, and socket syscalls remain planned.
- **M20 complete:** a serial shell (`help`, `ps`, `mem`, `cpus`, `time`, `pci`, `mounts`, `net`), panic diagnostics with a frame-pointer stack walk and per-CPU dump, a lock-free NMI watchdog delivered through the LAPIC, idle-CPU migration of opt-in ready tasks, test-only failure injection for PMM exhaustion, VMM map failure, and heap growth failure, and a sustained mixed stress test. NMI delivery, migration, and stress checks are skipped cleanly on a single CPU.
- **M21 complete:** a process-facing syscall layer over the existing VFS: per-task file descriptors (`open`, `read`, `write`, `close`, `fstat`, `stat`, `lseek`), a growable `brk` heap, and anonymous private `mmap`. A checked-in freestanding Zig userland program exercises every path from ring 3, and the VFS reports `EROFS` for write-mode opens instead of dropping data.
- **M22 complete:** a writable in-memory filesystem at `/`, with FAT kept as a read-only volume at `/fat` and the tar initramfs at `/initramfs`. The VFS and syscall layer add directory streams (`getdents`), `mkdir`, `unlink`, write/truncate/append opens, and user `spawn`/`wait`. One multicall Zig image is installed as `/bin/init`, `/bin/sh`, `/bin/ls`, `/bin/cat`, and `/bin/m22test`; normal boot starts `init`, which launches an interactive serial shell.
- **M23 complete:** bounded refcounted pipes (`pipe`, `dup`, `dup2`), a `spawn` descriptor-inheritance mask, EOF and `EPIPE` semantics, and a shell that parses `|`, `<`, `>`, and `>>`. Pipeline stages inherit only the descriptors they need, and `/bin/echo` plus a stdin-capable `cat` make `cat /etc/motd | cat > /tmp/x` work. Signals, job control, and background `&` remain planned.
- **Next:** see the [roadmap](docs/development/roadmap.md) for deferred work.

## Requirements
- Zig 0.17.0 (pinned in `.zig-version`)
- QEMU (`qemu-system-x86_64`), OVMF (`/usr/share/edk2/x64/OVMF_CODE.4m.fd`)
- Python 3 (generates the M18 FAT disk and initramfs tar and runs the M19 DNS stub; standard library only)
- Linux host (x86_64). No root/sudo required for development.

## Quick start
```bash
export PATH=~/.local/opt/toolchain/zig-x86_64-linux-0.17.0:$PATH
zig build        # build kernel (default: ReleaseSafe)
zig build run    # boot in QEMU (serial on stdio)
zig build test   # host tests + QEMU smoke and fault tests
```

A normal boot ends at a userland prompt (`$`). The shell understands `help`,
`echo`, `exit`, `ls`, and `cat`; it also supports pipelines and `<`/`>`/`>>`
redirection, for example `cat /etc/motd | cat > /tmp/motd`. `init` restarts it
after `exit`.

Build options:
- `-Doptimize={debug,safe,fast,small}` (default: `safe`/`ReleaseSafe`)

`zig build test` builds five headless images and checks them with
`isa-debug-exit`:
- the selftest checks PMM allocation/free/reuse, page-table translation and
  map/unmap, heap allocation/alignment/coalescing, waits for 30 PIT ticks while
  two round-robin tasks yield and exit, creates a third task to verify
  finished-slot reuse, creates a sleeping task and checks that it wakes after
  its deadline, blocks a worker until the boot task wakes it explicitly, puts
  another worker on a wait queue and wakes it with `wakeOne`, verifies both the
  timeout and signaled paths of `WaitQueue.waitTimeout`, checks mutex exclusion
  across a yield and a condition-variable wait/signal handshake, checks that two
  tasks keep distinct `xmm0` patterns across a cooperative yield, then runs the
  M11 SMP checks: per-AP pinned tasks and a shared spinlock-protected counter
  that must reach `100000 * CPUs` with zero overlap, a cross-CPU wakeup via
  reschedule IPI, an AP `int3` with XMM5 preservation, a TLB shootdown after
  `unmapPage`, and nested `IrqSpinLock` guards; the M12 checks then allocate,
  write, verify, and free blocks on every CPU concurrently, shoot down to a CPU
  with interrupts disabled, and run concurrent per-AP map/unmap shootdowns; the
  M13 checks prove per-AP LAPIC timer wakeups and timer-driven preemption; the
  M14 checks parse the ACPI MADT, cross-check its CPU list with Limine, resolve
  ISA IRQ0 through its Interrupt Source Override, program and read back the
  IOAPIC redirection entry, observe IOAPIC delivery with a LAPIC EOI, mask the
  pin, then start CPU 0's LAPIC timer and verify a local sleeper and timer-driven
  preemption; the M15 checks detect and calibrate the TSC (or report why they
  fall back), sample the monotonic clock on every CPU around a barrier, verify
  cross-CPU agreement and per-AP `sleepMs`, exercise the deadline heap, join
  tasks with success/already-finished/timeout/retry outcomes, assert priority
  order, and switch to the tick clocksource for monotonicity and sleep checks; the
  M16 checks load and run the embedded ring-3 ELF fixture, observe its serial
  `write` and `sleepMs`, verify an exit status of 42, kill only the offending
  task on a user NULL fault, show that two address spaces map different physical
  pages at the same virtual address, reject an unmapped and a non-canonical user
  pointer without a kernel panic, prove timer preemption of two busy user tasks,
  and confirm that every created address space is destroyed; the M17 checks then
  validate the general ELF loader, `argc`/`argv`/`envp`, concurrent spawn/wait,
  wait timeouts and retries, generation-tagged handle reuse, NX and guard-page
  faults that kill only the faulting process, rejection of malformed or
  unsupported images, and leak-free address-space and process-table reclamation;
  the M18 checks then enumerate PCI, identify the legacy virtio-blk device, read
  the FAT boot sector, write and read back the final sector, mount the generated
  FAT16 image, read single-cluster, nested, and multi-cluster files through the
  VFS, read the Limine-module tar initramfs through a second mount, and load and
  run `INIT.ELF` from the filesystem with exit status 42; the M19 checks then
  bring up the legacy virtio-net device, resolve the QEMU gateway with ARP,
  receive an ICMP echo reply, verify ICMP and UDP over loopback, and parse a
  DNS answer from a deterministic host stub; the M20 checks then drive a fixed
  shell script, simulate PMM exhaustion, a VMM map failure, and a heap growth
  failure without panicking or leaking, deliver an NMI to another CPU and verify
  it keeps ticking, steal migratable tasks onto idle CPUs without losing
  wakeups, and run a sustained mix of heap allocation, map/unmap TLB shootdowns,
  timers, sleeps, and user processes; the M21 checks then load a freestanding Zig
  userland program and drive `open`/`read`/`lseek`/`fstat`/`stat`/`close` over the
  VFS, grow the heap with `brk`, map anonymous memory with `mmap`, verify that
  write-mode opens fail with `EROFS`, and confirm the process exits cleanly and
  is reaped; the M22 checks then mount the writable RAM root, create/write/read/
  stat/append/truncate/list/unlink a file under `/tmp`, confirm that `/fat` is
  still read-only, spawn `/bin/cat` and `/bin/ls` through the userland
  `spawn`/`wait` path, and reap the test process; it then triggers `int3` and
  must return from the handler (QEMU status 33);
- the fault test dereferences NULL and must report `#PF` with `CR2` before
  exiting through the failure path (QEMU status 35);
- the fallback image boots with `force_pit` and must log the PIT timer path and
  the idle transition before the harness accepts its expected idle timeout;
- the panic image walks a deliberate call chain into `@panic` and must print a
  multi-frame stack walk and a per-CPU dump before exiting through the failure
  path (QEMU status 35).

## Layout
```
boot/limine.conf   Limine menu/config
linker.ld          Higher-half layout, page-aligned PT_LOAD segments
src/
  arch/x86_64/     ports, serial, qemu exit, SSE, per-CPU state, GDT/TSS, IDT, PIC, PIT, LAPIC, IOAPIC
  arch/x86_64/cpu.zig       per-CPU GS-based state and SSE/FPU enablement
  arch/x86_64/lapic.zig     xAPIC/x2APIC detection, EOI, IPIs, and the LAPIC timer
  arch/x86_64/ioapic.zig    IOAPIC redirection entries, masking, and ISA IRQ routing
  arch/x86_64/interrupts.S  Exception/IRQ/IPI stubs, swapgs entry/exit, GPR and FPU save/restore
  arch/x86_64/smp_entry.S   AP entry: private stack, kernel CR3, ap_main
  acpi.zig         RSDP/XSDT/RSDT/MADT parsing and ISA IRQ resolution
  console.zig      framebuffer text console + serial mirroring
  font.zig         8x16 bitmap font
  limine.zig       Limine protocol bindings
  main.zig         _start, kmain, panic, boot sequence, M1c-M23 smoke tests
  diagnostics.zig  panic frame-pointer stack walk and per-CPU dump
  shell.zig        serial shell commands and scripted command dispatcher
  watchdog.zig     lock-free NMI watchdog counters and LAPIC NMI delivery
  memory/pmm.zig   bitmap physical page allocator from the Limine memory map
  memory/vmm.zig   4-level page tables, per-task address spaces, user copies, TLB shootdown
  memory/heap.zig  locked lazily mapped first-fit kernel heap + std.mem.Allocator
  process.zig      process table, spawn/wait/reap, exit status, generation handles
  fd.zig           per-task descriptor table over the VFS, console, and pipes
  pipe.zig         fixed refcounted pipe pool with EOF and EPIPE
  pipe_ring.zig    pure wrap-aware 4 KiB pipe ring
  user_abi.zig     shared ring-3 syscall numbers, flags, errors, Stat/Dirent layouts
  drivers/pci.zig  legacy PCI config space, enumeration, BAR decode, capabilities
  drivers/virtio_blk.zig  legacy virtio-blk split queue, polling, sector transfer
  drivers/virtio_net.zig  legacy virtio-net RX/TX queues, polling, MAC negotiation
  fs/block.zig     sector block-device interface
  fs/fat.zig       read-only FAT16/FAT32 with short and VFAT long names
  fs/vfs.zig       fixed mount table with longest-prefix matching and write/create/readdir hooks
  fs/ramfs.zig     writable in-memory root: files, directories, create/write/truncate/unlink/readdir
  fs/tar.zig       read-only ustar reader for the initramfs
  initramfs.zig    Limine-module discovery and archive slice
  storage.zig      shared RAMFS/virtio-blk/FAT/initramfs bring-up and status
  network.zig      shared PCI/virtio-net bring-up and static IPv4 configuration
  net/types.zig    MAC/IPv4 address helpers
  net/ethernet.zig Ethernet II framing
  net/arp.zig      ARP requests, replies, cache
  net/ipv4.zig     IPv4 headers and checksums
  net/icmp.zig     ICMP echo framing
  net/udp.zig      UDP framing and pseudo-header checksums
  net/dns.zig      DNS A query encoder and answer parser
  net/net.zig      dispatch, ARP cache, loopback, UDP sockets, DNS client
  sched.zig        per-CPU scheduler, priorities, deadline heaps, join, user tasks, wait queues, mutex/condition, IPIs, TLB shootdown
  syscall.zig      int 0x80 ABI, saved-register frame, syscall dispatcher
  time.zig         invariant-TSC detection/calibration, cross-CPU sync, monotonic clock, tick fallback
  user.zig         general ET_EXEC ELF64 loader, argv/envp stack, user layout
  user/demo.S      ring-3 M16 test program source
  user/demo.ld     fixed low-half linker script for the M16 test program
  user/demo.elf    checked-in M16 ELF fixture embedded with @embedFile
  user/proc.S      M17 process test program with separate RX/RO/RW segments
  user/proc.ld     multi-segment ELF layout for the M17 test program
  user/proc.elf    checked-in M17 process fixture embedded with @embedFile
  user/m21.zig     freestanding Zig userland syscall test program
  user/m21.ld      multi-segment ELF layout for the M21 Zig program
  user/m21_start.S M21 entry point and C-ABI-to-int-0x80 syscall shim
  user/m21.elf     checked-in M21 Zig fixture embedded with @embedFile
  user/m22.zig     multicall userland: init, sh, ls, cat, echo, and test applets
  user/m22.ld      multi-segment ELF layout for the M22 Zig program
  user/m22_start.S M22 entry point and C-ABI-to-int-0x80 syscall shim
  user/m22.elf     checked-in M22 Zig fixture embedded with @embedFile
  smp.zig          Limine MP bring-up, AP scheduler entry and M11-M13 SMP tests
  sync.zig         IRQ-safe and SMP-safe spinlocks, interrupt save/restore
tools/run.sh       Build ESP (vvfat), generate M18 fixtures, and launch QEMU
tools/build-user.sh Regenerate demo.elf, proc.elf, and the Zig m21.elf/m22.elf fixtures
tools/mkdisk.py    Generate the M18 FAT16 test disk (standard library only)
tools/mkinitramfs.py  Generate the M18 ustar initramfs module
tools/dns_stub.py     Deterministic M19 DNS responder for the smoke test
tools/genfont.py   Regenerate src/font.zig from a system font
third_party/limine/ Vendored Limine UEFI binary (BOOTX64.EFI)
docs/              Architecture and development documentation
```

## Documentation
Detailed documentation lives in [`docs/`](docs/README.md), split by subsystem
and workflow:

- [Architecture overview](docs/architecture/overview.md)
- [Boot and early bring-up](docs/architecture/boot.md)
- [Memory management](docs/architecture/memory.md)
- [CPU and interrupts](docs/architecture/cpu-interrupts.md)
- [Scheduling](docs/architecture/scheduling.md)
- [Synchronization](docs/architecture/synchronization.md)
- [SMP bring-up](docs/architecture/smp.md)
- [Storage, filesystems, and initramfs](docs/architecture/storage.md)
- [Networking](docs/architecture/network.md)
- [Diagnostics and robustness](docs/architecture/diagnostics.md)
- [Userland and syscalls](docs/architecture/userland.md)
- [Building](docs/development/building.md)
- [Testing](docs/development/testing.md)
- [Technical debt and known issues](docs/development/technical-debt.md)
- [Roadmap](docs/development/roadmap.md)

The detailed implementation notes that previously lived in this README are
maintained in those documents, with source references, implementation status,
test results, limitations, and planned work kept separate.

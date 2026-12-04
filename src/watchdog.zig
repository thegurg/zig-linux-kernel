//! NMI watchdog support.
//!
//! The M20 test sends an NMI from one CPU to another through the local APIC.
//! The handler is intentionally minimal: it records a per-CPU counter and the
//! interrupted RIP using atomics, then returns on the NMI IST stack. It takes
//! no ordinary locks, allocates nothing, never blocks, and does not read
//! scheduler state, so it is safe even when the interrupted CPU holds the task
//! lock or is in the middle of a context switch.

const cpu = @import("arch/x86_64/cpu.zig");
const lapic = @import("arch/x86_64/lapic.zig");

var counts: [cpu.max_cpus]u64 = @splat(0);
var last_rip: [cpu.max_cpus]u64 = @splat(0);
var total: u64 = 0;

/// Called from the NMI gate. Must remain lock-free and allocation-free.
pub fn nmiInterrupt(rip: u64) void {
    const index = cpu.currentIndex();
    if (index >= cpu.max_cpus) return;
    _ = @atomicRmw(u64, &counts[index], .Add, 1, .monotonic);
    @atomicStore(u64, &last_rip[index], rip, .monotonic);
    _ = @atomicRmw(u64, &total, .Add, 1, .monotonic);
}

pub fn countOn(index: u32) u64 {
    if (index >= cpu.max_cpus) return 0;
    return @atomicLoad(u64, &counts[index], .acquire);
}

pub fn lastRipOn(index: u32) u64 {
    if (index >= cpu.max_cpus) return 0;
    return @atomicLoad(u64, &last_rip[index], .acquire);
}

pub fn totalCount() u64 {
    return @atomicLoad(u64, &total, .acquire);
}

/// Deliver an NMI to one logical CPU. Returns false when the local APIC is not
/// initialized, which keeps the selftest from hanging on a machine without one.
pub fn sendTo(destination: u32) bool {
    if (!lapic.isInitialized()) return false;
    lapic.sendNmi(destination);
    return true;
}

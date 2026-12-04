//! Interrupt Descriptor Table, CPU exception handling and IRQ entry points.
//!
//! The 32 CPU exception stubs and 16 IRQ stubs live in `interrupts.S`. Each
//! stub normalises the frame (pushing a synthetic error code when the CPU does
//! not) and jumps to a common entry that saves registers, calls
//! `isr_dispatch`, and `iretq`s back. IRQ0 feeds the scheduler.

const std = @import("std");
const console = @import("../../console.zig");
const sched = @import("../../sched.zig");
const syscall = @import("../../syscall.zig");
const time = @import("../../time.zig");
const gdt = @import("gdt.zig");
const pic = @import("pic.zig");
const lapic = @import("lapic.zig");
const qemu = @import("qemu.zig");
const watchdog = @import("../../watchdog.zig");

const gate_count = 256;

var idt: [gate_count][16]u8 align(16) = @splat(@splat(0));

var idtr: [10]u8 align(8) = @splat(0);

/// Addresses of the 32 exception and 16 IRQ stubs, exported by
/// `interrupts.S` in .rodata.
extern const isr_stub_table: [32]u64;
extern const irq_stub_table: [16]u64;
extern const sched_stub_table: [7]u64;
extern const ipi_stub_table: [4]u64;
extern const timer_stub_table: [1]u64;
extern const syscall_stub_table: [1]u64;

/// Stack frame as laid out by the CPU plus the two values our stubs push.
/// In long mode the CPU pushes a full five-qword frame (RIP, CS, RFLAGS, RSP,
/// SS) even for same-privilege interrupts.
const Frame = extern struct {
    vector: u64,
    error_code: u64,
    rip: u64,
    cs: u64,
    rflags: u64,
    rsp: u64,
    ss: u64,
};

const names = [32][]const u8{
    "#DE divide error",
    "#DB debug",
    "NMI",
    "#BP breakpoint",
    "#OF overflow",
    "#BR bound range",
    "#UD invalid opcode",
    "#NM device not available",
    "#DF double fault",
    "coprocessor segment overrun",
    "#TS invalid TSS",
    "#NP segment not present",
    "#SS stack-segment fault",
    "#GP general protection fault",
    "#PF page fault",
    "reserved",
    "#MF x87 floating-point",
    "#AC alignment check",
    "#MC machine check",
    "#XM SIMD floating-point",
    "#VE virtualization",
    "#CP control protection",
    "reserved",
    "reserved",
    "reserved",
    "reserved",
    "reserved",
    "reserved",
    "#HV hypervisor injection",
    "#VC VMM communication",
    "#SX security",
    "reserved",
};

pub fn init() void {
    inline for (0..32) |vector| {
        // #DF uses IST1; NMI uses IST2 so a watchdog interrupt can still run
        // when the current stack is corrupt or exhausted.
        const ist: u8 = switch (vector) {
            2 => 2,
            8 => 1,
            else => 0,
        };
        setGate(vector, isr_stub_table[vector], ist);
    }
    inline for (0..16) |irq| {
        setGate(32 + irq, irq_stub_table[irq], 0);
    }
    inline for (0..7) |index| {
        setGate(@as(usize, sched.yield_vector) + index, sched_stub_table[index], 0);
    }

    setGate(sched.reschedule_vector, ipi_stub_table[0], 0);
    setGate(sched.tlb_vector, ipi_stub_table[1], 0);
    setGate(time.sync_vector, ipi_stub_table[2], 0);
    setGate(sched.timer_vector, timer_stub_table[0], 0);
    setGate(255, ipi_stub_table[3], 0); // LAPIC spurious
    setGateDpl(syscall.vector, syscall_stub_table[0], 0, 3); // ring-3 int 0x80

    idtr = @splat(0);
    std.mem.writeInt(u16, idtr[0..2], @sizeOf(@TypeOf(idt)) - 1, .little);
    std.mem.writeInt(u64, idtr[2..10], @intFromPtr(&idt), .little);

    load();
}

/// Load the shared IDT on the current CPU. The table itself is filled once by
/// the bootstrap processor; application processors only need `lidt`.
pub fn load() void {
    asm volatile ("lidt (%[idtr])"
        :
        : [idtr] "r" (&idtr),
        : .{ .memory = true });
}

fn setGate(vector: usize, handler: u64, ist: u8) void {
    setGateDpl(vector, handler, ist, 0);
}

fn setGateDpl(vector: usize, handler: u64, ist: u8, dpl: u8) void {
    const entry = &idt[vector];
    entry[0] = @truncate(handler);
    entry[1] = @truncate(handler >> 8);
    entry[2] = @truncate(gdt.kernel_code_selector);
    entry[3] = 0;
    entry[4] = ist & 0x7;
    entry[5] = 0x8e | ((dpl & 3) << 5); // present, DPL, 64-bit interrupt gate
    entry[6] = @truncate(handler >> 16);
    entry[7] = @truncate(handler >> 24);
    entry[8] = @truncate(handler >> 32);
    entry[9] = @truncate(handler >> 40);
    entry[10] = @truncate(handler >> 48);
    entry[11] = @truncate(handler >> 56);
    entry[12] = 0;
    entry[13] = 0;
    entry[14] = 0;
    entry[15] = 0;
}

export fn isr_dispatch(frame: *Frame, saved_rsp: u64) callconv(.c) u64 {
    const vector: u8 = @intCast(frame.vector & 0xff);

    if (vector == sched.reschedule_vector) {
        lapic.eoi();
        return sched.rescheduleInterrupt(saved_rsp);
    }
    if (vector == sched.tlb_vector) {
        lapic.eoi();
        sched.tlbInterrupt();
        return saved_rsp;
    }
    if (vector == time.sync_vector) {
        lapic.eoi();
        time.tscSyncInterrupt();
        return saved_rsp;
    }
    if (vector == sched.timer_vector) {
        lapic.eoi();
        return sched.timerInterrupt(saved_rsp);
    }
    if (vector == 255) {
        // LAPIC spurious interrupt: it must be ignored and needs no EOI.
        return saved_rsp;
    }
    if (vector == syscall.vector) return syscall.dispatch(saved_rsp);

    // NMI is non-maskable and may arrive while a lock is held. The handler only
    // touches atomics and returns on the IST2 stack; it must never allocate,
    // block, or take a normal lock.
    if (vector == 2) {
        watchdog.nmiInterrupt(frame.rip);
        return saved_rsp;
    }

    if (vector >= 32 and vector < 48) {
        const irq = vector - 32;
        pic.sendEoi(irq);
        lapic.eoi();
        if (irq == 0) return sched.timerInterrupt(saved_rsp);
        return saved_rsp;
    }
    if (vector == sched.yield_vector) return sched.yieldCurrent(saved_rsp);
    if (vector == sched.exit_vector) return sched.exitCurrent(saved_rsp);
    if (vector == sched.sleep_vector) return sched.sleepCurrent(saved_rsp);
    if (vector == sched.block_vector) return sched.blockCurrent(saved_rsp);
    if (vector == sched.wait_vector) return sched.waitQueueCurrent(saved_rsp);
    if (vector == sched.wait_timeout_vector) return sched.waitTimeoutCurrent(saved_rsp);
    if (vector == sched.join_vector) return sched.joinCurrent(saved_rsp);

    const from_user = (frame.cs & 3) == 3;

    console.print("\n[exception] vector {d}: {s}\n", .{
        frame.vector,
        if (vector < names.len) names[vector] else "unknown",
    });
    console.print("  error=0x{x} rip=0x{x} cs=0x{x} rflags=0x{x}\n", .{
        frame.error_code, frame.rip, frame.cs, frame.rflags,
    });
    if (from_user) {
        console.print("  rsp=0x{x} ss=0x{x}\n", .{ frame.rsp, frame.ss });
    }

    if (vector == 14) {
        const cr2 = asm volatile ("mov %%cr2, %[value]"
            : [value] "=r" (-> u64),
        );
        console.print("  cr2=0x{x}\n", .{cr2});
    }

    if (from_user) {
        console.print("  user fault: task={d}, terminating task\n", .{sched.currentId()});
        const status: i32 = -(@as(i32, @intCast(vector)) + 1);
        return sched.exitUserFault(saved_rsp, status);
    }

    if (vector == 3) {
        console.write("breakpoint handled, resuming\n");
        return saved_rsp;
    }

    console.write("fatal exception, halting\n");
    qemu.exit(qemu.EXIT_FAILURE);
}

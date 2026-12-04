//! Global Descriptor Table and 64-bit Task State Segments.
//!
//! Long mode barely uses segmentation, but a flat code/data GDT is still
//! required to reload the segment registers with our own descriptors, and each
//! CPU needs a TSS for its ring-0 stack pointer (RSP0) plus an IST stack for
//! faults that must not trust the current stack (notably #DF).
//!
//! The GDT has one null, kernel code/data and user code/data descriptors,
//! followed by a low/high TSS descriptor pair per CPU. CPU 0 is the bootstrap
//! processor, so its TSS selector is 0x28; CPU N uses selector
//! `0x28 + N * 0x10`.

const std = @import("std");

pub const max_cpus = 8;
pub const kernel_stack_size = 64 * 1024;
const double_fault_stack_size = 8 * 1024;
const nmi_stack_size = 8 * 1024;

/// Stack used by `_start` before `kmain` runs. Exported so the entry stub can
/// reference the symbol from inline assembly.
pub export var kernel_stack: [kernel_stack_size]u8 align(16) = undefined;
var double_fault_stacks: [max_cpus][double_fault_stack_size]u8 align(16) = undefined;
var nmi_stacks: [max_cpus][nmi_stack_size]u8 align(16) = undefined;

pub const kernel_code_selector: u16 = 0x08;
pub const kernel_data_selector: u16 = 0x10;
pub const user_code_selector: u16 = 0x18;
pub const user_data_selector: u16 = 0x20;
pub const first_tss_selector: u16 = 0x28;

/// Standard 64-bit TSS: exactly 104 bytes, with several fields at unaligned
/// offsets (RSP0 sits at byte 4), so it is built byte-wise instead of with an
/// `extern struct`.
const tss_size = 104;
const tss_rsp0_offset = 0x04;
const tss_ist1_offset = 0x24;
const tss_ist2_offset = 0x2c;
const tss_iomap_offset = 0x66;

const gdt_entry_count = 5 + 2 * max_cpus;

var tss: [max_cpus][tss_size]u8 align(16) = @splat(@splat(0));

var gdt: [gdt_entry_count]u64 align(16) = blk: {
    var entries: [gdt_entry_count]u64 = @splat(0);
    entries[0] = 0x0000000000000000; // null
    entries[1] = 0x00af9a000000ffff; // 64-bit kernel code: present, DPL0, code, L=1
    entries[2] = 0x00cf92000000ffff; // kernel data: present, DPL0, writable, D/B=1
    entries[3] = 0x00affa000000ffff; // 64-bit user code: present, DPL3, code, L=1
    entries[4] = 0x00cff2000000ffff; // user data: present, DPL3, writable, D/B=1
    break :blk entries;
};

var gdtr: [10]u8 align(8) = @splat(0);

pub fn kernelStackTop() u64 {
    return @intFromPtr(&kernel_stack) + kernel_stack_size;
}

fn doubleFaultStackTop(cpu: usize) u64 {
    return @intFromPtr(&double_fault_stacks[cpu]) + double_fault_stack_size;
}

fn nmiStackTop(cpu: usize) u64 {
    return @intFromPtr(&nmi_stacks[cpu]) + nmi_stack_size;
}

pub fn tssSelector(cpu: usize) u16 {
    return first_tss_selector + @as(u16, @intCast(cpu * 0x10));
}

pub fn init() void {
    inline for (0..max_cpus) |cpu| {
        tssWrite64(cpu, tss_rsp0_offset, kernelStackTop());
        tssWrite64(cpu, tss_ist1_offset, doubleFaultStackTop(cpu)); // IST1 for #DF
        tssWrite64(cpu, tss_ist2_offset, nmiStackTop(cpu)); // IST2 for NMI
        tssWrite16(cpu, tss_iomap_offset, 0xffff); // no I/O permission bitmap

        const base = @intFromPtr(&tss[cpu]);
        const limit: u32 = tss_size - 1;
        gdt[5 + 2 * cpu] = tssDescriptorLow(base, limit);
        gdt[6 + 2 * cpu] = base >> 32;
    }

    gdtr = @splat(0);
    std.mem.writeInt(u16, gdtr[0..2], @sizeOf(@TypeOf(gdt)) - 1, .little);
    std.mem.writeInt(u64, gdtr[2..10], @intFromPtr(&gdt), .little);

    load(0);
}

/// Give a CPU its own ring-0 stack in its TSS. Ring-0 interrupts use the
/// current RSP directly, but keeping RSP0 correct matters as soon as user mode
/// or per-CPU exception handling is added.
pub fn setKernelStack(cpu: usize, top: u64) void {
    if (cpu >= max_cpus) return;
    tssWrite64(cpu, tss_rsp0_offset, top);
}

/// Load the shared GDT and the selected CPU's TSS. Safe to call from an
/// application processor after it has switched to its own kernel stack.
pub fn load(cpu: usize) void {
    if (cpu >= max_cpus) return;

    // Load the GDT, reload CS through a far return, then reload the data
    // segment registers. The old SS stays cached and valid until then.
    asm volatile (
        \\lgdt (%[gdtr])
        \\pushq $0x08
        \\leaq 2f(%%rip), %%rax
        \\pushq %%rax
        \\lretq
        \\2:
        \\mov $0x10, %%ax
        \\mov %%ax, %%ss
        \\mov %%ax, %%ds
        \\mov %%ax, %%es
        \\mov %%ax, %%fs
        \\mov %%ax, %%gs
        :
        : [gdtr] "r" (&gdtr),
        : .{ .rax = true, .memory = true });

    asm volatile ("ltr %[selector]"
        :
        : [selector] "{ax}" (tssSelector(cpu)),
        : .{ .memory = true });
}

fn tssWrite64(cpu: usize, comptime offset: usize, value: u64) void {
    std.mem.writeInt(u64, tss[cpu][offset..][0..8], value, .little);
}

fn tssWrite16(cpu: usize, comptime offset: usize, value: u16) void {
    std.mem.writeInt(u16, tss[cpu][offset..][0..2], value, .little);
}

fn tssDescriptorLow(base: u64, limit: u32) u64 {
    return (@as(u64, limit) & 0xffff) |
        ((base & 0xffffff) << 16) |
        (@as(u64, 0x89) << 40) | // present, type = available 64-bit TSS
        ((@as(u64, limit >> 16) & 0xf) << 48) |
        (((base >> 24) & 0xff) << 56);
}

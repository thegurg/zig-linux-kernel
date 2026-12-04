//! Minimal serial shell for observability.
//!
//! The shell is deliberately small: one line buffer, a handful of read-only
//! commands, and no filesystem writes or process control. It runs as a normal
//! kernel task on COM1 during interactive boot, and the M20 selftest drives the
//! same `execute` path with a fixed script so the command output is asserted
//! deterministically without depending on host input timing.

const std = @import("std");
const console = @import("console.zig");
const serial = @import("arch/x86_64/serial.zig");
const cpu = @import("arch/x86_64/cpu.zig");
const sched = @import("sched.zig");
const pmm = @import("memory/pmm.zig");
const heap = @import("memory/heap.zig");
const time = @import("time.zig");
const pci = @import("drivers/pci.zig");
const vfs = @import("fs/vfs.zig");
const net = @import("net/net.zig");

pub const max_line = 128;

fn prompt() void {
    console.write("zig-kernel> ");
}

fn trimLine(line: []const u8) []const u8 {
    return std.mem.trim(u8, line, " \t\r\n");
}

pub fn execute(line: []const u8) void {
    const trimmed = trimLine(line);
    if (trimmed.len == 0) return;

    var tokens = std.mem.tokenizeScalar(u8, trimmed, ' ');
    const command = tokens.next() orelse return;

    if (std.mem.eql(u8, command, "help")) {
        console.write("commands: help ps mem cpus time pci mounts net\n");
        console.write("shell: help commands=8\n");
    } else if (std.mem.eql(u8, command, "ps")) {
        commandPs();
    } else if (std.mem.eql(u8, command, "mem")) {
        commandMem();
    } else if (std.mem.eql(u8, command, "cpus")) {
        commandCpus();
    } else if (std.mem.eql(u8, command, "time")) {
        commandTime();
    } else if (std.mem.eql(u8, command, "pci")) {
        commandPci();
    } else if (std.mem.eql(u8, command, "mounts")) {
        commandMounts();
    } else if (std.mem.eql(u8, command, "net")) {
        commandNet();
    } else {
        console.print("shell: unknown command={s}\n", .{command});
    }
}

fn commandPs() void {
    const count = sched.taskCount();
    console.print("shell: ps tasks={d}\n", .{count});
    var index: usize = 0;
    while (index < count) : (index += 1) {
        const info = sched.taskInfoAt(index) orelse continue;
        console.print("ps: slot={d} id={d} name={s} state={s} cpu={d} ticks={d} prio={s} user={d} idle={d} migratable={d}\n", .{
            index,
            info.id,
            info.name,
            @tagName(info.state),
            info.cpu,
            info.ticks,
            @tagName(info.priority),
            @intFromBool(info.is_user),
            @intFromBool(info.is_idle),
            @intFromBool(info.migratable),
        });
    }
}

fn commandMem() void {
    const physical = pmm.stats();
    const kernel_heap = heap.stats();
    console.print("shell: mem total_pages={d} free_pages={d} used_pages={d} heap_mapped={d} heap_free={d} heap_allocated={d}\n", .{
        physical.total_pages,
        physical.free_pages,
        physical.used_pages,
        kernel_heap.mapped_bytes,
        kernel_heap.free_bytes,
        kernel_heap.allocated_bytes,
    });
}

fn commandCpus() void {
    const mask = sched.onlineMask();
    console.print("shell: cpus online={d} mask=0x{x}\n", .{
        sched.onlineCount(),
        mask,
    });
    var index: u32 = 0;
    while (index < cpu.max_cpus) : (index += 1) {
        if ((mask & (@as(u64, 1) << @intCast(index))) == 0) continue;
        console.print("cpu: index={d} lapic={d} ticks={d} current={d} name={s}\n", .{
            index,
            cpu.per_cpu[index].lapic_id,
            sched.ticksOn(index),
            sched.panicCurrentId(index),
            sched.panicCurrentName(index),
        });
    }
}

fn commandTime() void {
    const info = time.info();
    console.print("shell: time source={s} ns={d} ticks={d} hz={d} tsc_hz={d} synced={d}\n", .{
        @tagName(info.source),
        time.nowNs(),
        time.tickCount(),
        time.tick_hz,
        info.tsc_hz,
        info.synced_cpus,
    });
}

fn commandPci() void {
    var count = pci.count();
    if (count == 0) count = pci.init();
    console.print("shell: pci devices={d}\n", .{count});
    var index: usize = 0;
    while (index < count) : (index += 1) {
        const device = pci.at(index) orelse continue;
        console.print("pci: bus={d} slot={d} fn={d} vendor=0x{x} device=0x{x} class=0x{x}/0x{x} irq={d}\n", .{
            device.bus,
            device.device,
            device.function,
            device.vendor_id,
            device.device_id,
            device.class_code,
            device.subclass,
            device.irq_line,
        });
    }
}

fn commandMounts() void {
    const count = vfs.count();
    console.print("shell: mounts count={d}\n", .{count});
    var index: usize = 0;
    while (index < count) : (index += 1) {
        const mount_entry = vfs.mountAt(index) orelse continue;
        console.print("mount: index={d} prefix={s}\n", .{ index, mount_entry.prefix });
    }
}

fn commandNet() void {
    if (!net.ready()) {
        console.write("shell: net configured=0\n");
        return;
    }
    const info = net.info();
    var mac_buffer: [18]u8 = undefined;
    var ip_buffer: [16]u8 = undefined;
    var gateway_buffer: [16]u8 = undefined;
    var dns_buffer: [16]u8 = undefined;
    console.print("shell: net configured=1 mac={s} ip={s} gateway={s} dns={s}\n", .{
        net.macString(&mac_buffer, info.mac),
        net.ipv4String(&ip_buffer, info.ip),
        net.ipv4String(&gateway_buffer, info.gateway),
        net.ipv4String(&dns_buffer, info.dns),
    });
}

/// Drive a fixed script through the same command dispatcher used by the
/// interactive shell. Used by the M20 selftest.
pub fn runScript(script: []const u8) void {
    var lines = std.mem.splitScalar(u8, script, '\n');
    while (lines.next()) |raw| {
        const line = trimLine(raw);
        if (line.len == 0) continue;
        console.print("shell> {s}\n", .{line});
        execute(line);
    }
    console.write("shell: script done\n");
}

/// Interactive shell task entry. Polls COM1, echoes input, and executes one
/// line at a time. Sleeping between empty polls keeps the task off the CPU.
pub fn taskEntry() callconv(.c) void {
    console.write("shell: COM1 ready, type 'help'\n");
    prompt();

    var line: [max_line]u8 = undefined;
    var length: usize = 0;
    while (true) {
        if (serial.tryReadByte()) |byte| {
            switch (byte) {
                '\r', '\n' => {
                    console.write("\n");
                    execute(line[0..length]);
                    length = 0;
                    prompt();
                },
                8, 127 => {
                    if (length > 0) {
                        length -= 1;
                        console.write("\x08 \x08");
                    }
                },
                else => {
                    if (byte >= 32 and byte < 127 and length < line.len) {
                        line[length] = byte;
                        length += 1;
                        const echo = [1]u8{byte};
                        console.write(&echo);
                    }
                },
            }
        } else {
            sched.sleepMs(10);
        }
    }
}

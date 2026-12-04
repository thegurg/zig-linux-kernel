//! Panic diagnostics.
//!
//! The panic path is best-effort by design. It writes directly to the UART
//! without taking the serial or console lock (the interrupted CPU may already
//! hold either), dumps lock-free per-CPU snapshots, and walks the frame-pointer
//! chain with translation checks before dereferencing each frame. Kernel stacks
//! are mapped in the shared high half of every address space, so the walk works
//! for both kernel and user faults.

const cpu = @import("arch/x86_64/cpu.zig");
const serial = @import("arch/x86_64/serial.zig");
const sched = @import("sched.zig");
const vmm = @import("memory/vmm.zig");

const max_frames = 32;
const canonical_base: u64 = 0xffff_8000_0000_0000;

fn write(bytes: []const u8) void {
    for (bytes) |byte| {
        if (byte == '\n') serial.writeByte('\r');
        serial.writeByte(byte);
    }
}

fn writeHex(value: u64) void {
    const digits = "0123456789abcdef";
    write("0x");
    var started = false;
    var shift: u6 = 60;
    while (true) {
        const nibble: u4 = @truncate(value >> shift);
        if (nibble != 0 or started or shift == 0) {
            started = true;
            serial.writeByte(digits[nibble]);
        }
        if (shift == 0) break;
        shift -= 4;
    }
}

fn writeDec(value: u64) void {
    var buffer: [20]u8 = undefined;
    var index = buffer.len;
    var remaining = value;
    if (remaining == 0) {
        serial.writeByte('0');
        return;
    }
    while (remaining != 0 and index > 0) {
        index -= 1;
        buffer[index] = @intCast('0' + (remaining % 10));
        remaining /= 10;
    }
    write(buffer[index..]);
}

fn writeFrame(index: usize, rip: u64) void {
    write("panic: frame=");
    writeDec(index);
    write(" rip=");
    writeHex(rip);
    write("\n");
}

fn readRbp() u64 {
    return asm volatile ("mov %%rbp, %[value]"
        : [value] "=r" (-> u64),
    );
}

/// Emit a panic report. `return_address` is the address supplied by Zig's
/// panic machinery when it is available.
pub fn dump(message: []const u8, return_address: ?usize) void {
    serial.init();

    write("\n[panic] ");
    write(message);
    if (return_address) |address| {
        write(" (return address ");
        writeHex(address);
        write(")");
    }
    write("\n");

    const me = cpu.currentIndex();
    write("panic: current cpu=");
    writeDec(me);
    write("\n");

    write("panic: per-cpu dump\n");
    var index: u32 = 0;
    while (index < cpu.max_cpus) : (index += 1) {
        const online = sched.panicCpuOnline(index);
        if (!online and index != me) continue;
        write("panic: cpu=");
        writeDec(index);
        write(" lapic=");
        writeDec(cpu.per_cpu[index].lapic_id);
        write(" online=");
        writeDec(@intFromBool(online));
        write(" ticks=");
        writeDec(sched.panicCpuTicks(index));
        write(" task=");
        writeDec(sched.panicCurrentId(index));
        write(" name=");
        write(sched.panicCurrentName(index));
        write("\n");
    }

    write("panic: stack\n");
    var frame_index: usize = 0;
    if (return_address) |address| {
        writeFrame(frame_index, address);
        frame_index += 1;
    }

    var rbp = readRbp();
    while (frame_index < max_frames and rbp >= canonical_base and (rbp & 0x7) == 0) {
        if (vmm.translate(rbp) == null or vmm.translate(rbp + 8) == null) break;
        const saved_rbp = @as(*const u64, @ptrFromInt(rbp)).*;
        const rip = @as(*const u64, @ptrFromInt(rbp + 8)).*;
        if (rip < canonical_base) break;

        writeFrame(frame_index, rip);
        frame_index += 1;

        // The chain must move toward higher addresses; a cycle or a bogus frame
        // would otherwise spin forever.
        if (saved_rbp <= rbp) break;
        rbp = saved_rbp;
    }

    write("panic: frames=");
    writeDec(frame_index);
    write("\n");
}

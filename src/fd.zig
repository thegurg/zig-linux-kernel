//! Per-task file descriptor table.
//!
//! The table is a fixed array stored directly in `sched.Task`, so opening a
//! file never allocates and closing the last descriptor is just a slot reset.
//! Descriptors 0-2 are the console; regular files carry a `vfs.File` value,
//! which also owns the read/write offset.
//!
//! This module is pure table logic. The syscall dispatcher validates user
//! pointers, resolves paths through the VFS, and owns all error reporting.

const abi = @import("user_abi.zig");
const console = @import("console.zig");
const serial = @import("arch/x86_64/serial.zig");
const vfs = @import("fs/vfs.zig");

pub const SlotKind = enum { unused, console_in, console_out, file };

fn readable(flags: u32) bool {
    const mode = flags & 3;
    return mode == abi.open_read_only or mode == abi.open_read_write;
}

fn writable(flags: u32) bool {
    const mode = flags & 3;
    return mode == abi.open_write_only or mode == abi.open_read_write;
}

pub const Slot = struct {
    kind: SlotKind = .unused,
    file: ?vfs.File = null,
    flags: u32 = 0,
};

pub const Table = struct {
    slots: [abi.max_fds]Slot = @splat(.{}),

    /// Standard input, output, and error on the console. User tasks start with
    /// this table; kernel tasks keep an empty one.
    pub fn initStdio() Table {
        var table = Table{};
        table.slots[abi.stdin] = .{ .kind = .console_in };
        table.slots[abi.stdout] = .{ .kind = .console_out };
        table.slots[abi.stderr] = .{ .kind = .console_out };
        return table;
    }

    /// Install an open VFS file in the lowest free descriptor at or above 3.
    pub fn openFile(self: *Table, file: vfs.File, flags: u32) ?u32 {
        var fd: u32 = 3;
        while (fd < abi.max_fds) : (fd += 1) {
            if (self.slots[fd].kind != .unused) continue;
            self.slots[fd] = .{ .kind = .file, .file = file, .flags = flags };
            return fd;
        }
        return null;
    }

    pub fn close(self: *Table, fd: u32) bool {
        const slot = self.get(fd) orelse return false;
        if (slot.kind == .unused) return false;
        slot.* = .{};
        return true;
    }

    pub fn closeAll(self: *Table) void {
        self.* = .{};
    }

    pub fn get(self: *Table, fd: u32) ?*Slot {
        if (fd >= abi.max_fds) return null;
        const slot = &self.slots[fd];
        if (slot.kind == .unused) return null;
        return slot;
    }

    /// Read up to `buffer.len` bytes. Returns a byte count or a negative ABI
    /// error. Console input is non-blocking: a zero return means no byte is
    /// available yet, and the syscall layer decides whether to sleep.
    pub fn read(self: *Table, fd: u32, buffer: []u8) i64 {
        const slot = self.get(fd) orelse return abi.error_badf;
        switch (slot.kind) {
            .file => {
                if (!readable(slot.flags)) return abi.error_badf;
                const file = if (slot.file) |*value| value else return abi.error_badf;
                if (file.entry.kind == .directory) return abi.error_isdir;
                return @intCast(file.read(buffer));
            },
            .console_in => {
                var consumed: usize = 0;
                while (consumed < buffer.len) : (consumed += 1) {
                    buffer[consumed] = serial.tryReadByte() orelse break;
                }
                return @intCast(consumed);
            },
            else => return abi.error_badf,
        }
    }

    /// Write from a kernel buffer. Returns a byte count or a negative ABI
    /// error. Read-only files report `EROFS`, and descriptors opened for
    /// reading report `EBADF`.
    pub fn write(self: *Table, fd: u32, buffer: []const u8) i64 {
        const slot = self.get(fd) orelse return abi.error_badf;
        switch (slot.kind) {
            .console_out => {
                console.write(buffer);
                return @intCast(buffer.len);
            },
            .file => {
                if (!writable(slot.flags)) return abi.error_badf;
                const file = if (slot.file) |*value| value else return abi.error_badf;
                if (!file.writable()) return abi.error_rofs;
                if (file.entry.kind == .directory) return abi.error_isdir;
                const bytes = file.write(buffer);
                if (bytes == 0 and buffer.len != 0) return abi.error_io;
                return @intCast(bytes);
            },
            else => return abi.error_badf,
        }
    }
};

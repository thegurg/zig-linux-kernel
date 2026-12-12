//! Per-task file descriptor table.
//!
//! The table is a fixed array stored directly in `sched.Task`, so opening a
//! file never allocates. Descriptors 0-2 are the console; regular files carry a
//! `vfs.File` value, which also owns the read/write offset. M23 adds pipe ends,
//! which reference a bounded kernel pipe instead of carrying state inline.
//!
//! Pipe references follow the descriptor: `dup`, `dup2`, and spawn inheritance
//! retain an end, while `close` and `closeAll` release it. `closeAll` runs from
//! `finishTaskLocked` with interrupts disabled, so releasing must not block.
//!
//! This module is pure table logic. The syscall dispatcher validates user
//! pointers, resolves paths through the VFS, and owns all error reporting.

const abi = @import("user_abi.zig");
const console = @import("console.zig");
const pipe_mod = @import("pipe.zig");
const serial = @import("arch/x86_64/serial.zig");
const vfs = @import("fs/vfs.zig");

pub const SlotKind = enum { unused, console_in, console_out, file, pipe_read, pipe_write };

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
    pipe: ?*pipe_mod.Pipe = null,
    flags: u32 = 0,
};

fn releaseSlot(slot: *Slot) void {
    switch (slot.kind) {
        .pipe_read => if (slot.pipe) |pipe| pipe_mod.release(pipe, .read),
        .pipe_write => if (slot.pipe) |pipe| pipe_mod.release(pipe, .write),
        else => {},
    }
}

fn copySlot(dst: *Slot, src: *const Slot) void {
    dst.* = src.*;
    switch (src.kind) {
        .pipe_read => if (src.pipe) |pipe| pipe_mod.retain(pipe, .read),
        .pipe_write => if (src.pipe) |pipe| pipe_mod.retain(pipe, .write),
        else => {},
    }
}

pub const Table = struct {
    slots: [abi.max_fds]Slot = @splat(.{}),

    /// Standard input, output, and error on the console. User tasks start with
    /// this table unless a spawn mask selects inherited descriptors.
    pub fn initStdio() Table {
        var table = Table{};
        table.slots[abi.stdin] = .{ .kind = .console_in };
        table.slots[abi.stdout] = .{ .kind = .console_out };
        table.slots[abi.stderr] = .{ .kind = .console_out };
        return table;
    }

    fn allocLowest(self: *Table) ?u32 {
        var fd: u32 = 0;
        while (fd < abi.max_fds) : (fd += 1) {
            if (self.slots[fd].kind == .unused) return fd;
        }
        return null;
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

    /// Install one end of a pipe in the lowest free descriptor. The caller owns
    /// the initial reference created by `pipe.create`.
    pub fn installPipe(self: *Table, pipe: *pipe_mod.Pipe, end: pipe_mod.End, flags: u32) ?u32 {
        const fd = self.allocLowest() orelse return null;
        self.slots[fd] = .{
            .kind = if (end == .read) .pipe_read else .pipe_write,
            .pipe = pipe,
            .flags = flags,
        };
        return fd;
    }

    pub fn close(self: *Table, fd: u32) bool {
        const slot = self.get(fd) orelse return false;
        releaseSlot(slot);
        slot.* = .{};
        return true;
    }

    pub fn closeAll(self: *Table) void {
        for (&self.slots) |*slot| releaseSlot(slot);
        self.* = .{};
    }

    pub fn get(self: *Table, fd: u32) ?*Slot {
        if (fd >= abi.max_fds) return null;
        const slot = &self.slots[fd];
        if (slot.kind == .unused) return null;
        return slot;
    }

    /// Duplicate `fd` into the lowest free descriptor.
    pub fn dup(self: *Table, fd: u32) i64 {
        const src = self.get(fd) orelse return abi.error_badf;
        const new_fd = self.allocLowest() orelse return abi.error_mfile;
        copySlot(&self.slots[new_fd], src);
        return new_fd;
    }

    /// Duplicate `old_fd` onto `new_fd`, closing whatever `new_fd` held.
    pub fn dup2(self: *Table, old_fd: u32, new_fd: u32) i64 {
        if (old_fd >= abi.max_fds or new_fd >= abi.max_fds) return abi.error_badf;
        const src = self.get(old_fd) orelse return abi.error_badf;
        if (old_fd == new_fd) return @intCast(new_fd);

        if (self.slots[new_fd].kind != .unused) releaseSlot(&self.slots[new_fd]);
        copySlot(&self.slots[new_fd], src);
        return @intCast(new_fd);
    }

    /// Build a child table from the selected descriptor bits. A zero mask means
    /// fresh console stdio, preserving the pre-M23 spawn behavior. Returns null
    /// for an out-of-range mask bit or a selected descriptor that is closed.
    pub fn select(self: *Table, mask: u64) ?Table {
        if (mask == abi.spawn_default_fds) return initStdio();
        if ((mask >> abi.max_fds) != 0) return null;

        var result = Table{};
        var fd: u32 = 0;
        while (fd < abi.max_fds) : (fd += 1) {
            if ((mask & (@as(u64, 1) << @intCast(fd))) == 0) continue;
            const src = self.get(fd) orelse {
                result.closeAll();
                return null;
            };
            copySlot(&result.slots[fd], src);
        }
        return result;
    }

    /// Read up to `buffer.len` bytes. Returns a byte count or a negative ABI
    /// error. Console input and pipes are non-blocking: zero means console
    /// input has no byte yet, while a pipe may return `EAGAIN`. The syscall
    /// layer decides whether to sleep and retry.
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
            .pipe_read => {
                const pipe = slot.pipe orelse return abi.error_badf;
                return pipe_mod.read(pipe, buffer);
            },
            else => return abi.error_badf,
        }
    }

    /// Write from a kernel buffer. Returns a byte count or a negative ABI
    /// error. Read-only files report `EROFS`, descriptors opened for reading
    /// report `EBADF`, and a pipe with no readers reports `EPIPE`.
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
            .pipe_write => {
                const pipe = slot.pipe orelse return abi.error_badf;
                return pipe_mod.write(pipe, buffer);
            },
            else => return abi.error_badf,
        }
    }
};

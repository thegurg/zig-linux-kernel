//! Ring-3 syscall ABI and dispatcher.
//!
//! User code enters through the DPL3 gate for `int 0x80`. `isr_common` has
//! already saved all general-purpose registers, so this module reads and writes
//! the saved frame directly. Arguments follow the Linux x86_64 convention:
//! RAX = syscall number, RDI/RSI/RDX/R10/R8/R9 = arguments, RAX = result.
//!
//! M21 turns the M16 test ABI into a small process-facing interface: file
//! descriptors over the VFS, `brk`, and anonymous `mmap`. All user pointers are
//! copied through the VMM, and all failures are returned as negative values
//! from `user_abi.zig`.

const std = @import("std");
const abi = @import("user_abi.zig");
const console = @import("console.zig");
const heap = @import("memory/heap.zig");
const pmm = @import("memory/pmm.zig");
const pipe_mod = @import("pipe.zig");
const process = @import("process.zig");
const sched = @import("sched.zig");
const vmm = @import("memory/vmm.zig");
const vfs = @import("fs/vfs.zig");

pub const vector: u8 = 128;

pub const sys_write = abi.sys_write;
pub const sys_exit = abi.sys_exit;
pub const sys_yield = abi.sys_yield;
pub const sys_sleep_ms = abi.sys_sleep_ms;
pub const sys_getpid = abi.sys_getpid;
pub const sys_open = abi.sys_open;
pub const sys_read = abi.sys_read;
pub const sys_close = abi.sys_close;
pub const sys_fstat = abi.sys_fstat;
pub const sys_lseek = abi.sys_lseek;
pub const sys_brk = abi.sys_brk;
pub const sys_mmap = abi.sys_mmap;
pub const sys_stat = abi.sys_stat;

pub const ebadsys = abi.error_badsys;
pub const ebadf = abi.error_badf;
pub const efault = abi.error_fault;
pub const enosys = abi.error_nosys;

/// Saved register frame produced by `isr_common`. Keep the order and offsets in
/// sync with src/arch/x86_64/interrupts.S.
pub const SavedRegisters = extern struct {
    r15: u64,
    r14: u64,
    r13: u64,
    r12: u64,
    r11: u64,
    r10: u64,
    r9: u64,
    r8: u64,
    rbp: u64,
    rdi: u64,
    rsi: u64,
    rdx: u64,
    rcx: u64,
    rbx: u64,
    rax: u64,
};

comptime {
    if (@sizeOf(SavedRegisters) != 120) @compileError("SavedRegisters must be 120 bytes");
    if (@offsetOf(SavedRegisters, "rdi") != 72) @compileError("SavedRegisters.rdi must be at offset 72");
    if (@offsetOf(SavedRegisters, "rsi") != 80) @compileError("SavedRegisters.rsi must be at offset 80");
    if (@offsetOf(SavedRegisters, "rdx") != 88) @compileError("SavedRegisters.rdx must be at offset 88");
    if (@offsetOf(SavedRegisters, "rax") != 112) @compileError("SavedRegisters.rax must be at offset 112");
}

/// Handle `int 0x80` and return the saved-register base to resume.
pub fn dispatch(saved_rsp: u64) u64 {
    const regs: *SavedRegisters = @ptrFromInt(saved_rsp);
    const number = regs.rax;

    switch (number) {
        abi.sys_write => regs.rax = @bitCast(handleWrite(regs)),
        abi.sys_exit => {
            const status: i32 = @bitCast(@as(u32, @truncate(regs.rdi)));
            return sched.exitUser(saved_rsp, status);
        },
        abi.sys_yield => {
            regs.rax = 0;
            return sched.yieldCurrent(saved_rsp);
        },
        abi.sys_sleep_ms => {
            regs.rax = 0;
            return sched.sleepMsCurrent(saved_rsp, regs.rdi);
        },
        abi.sys_getpid => regs.rax = sched.currentId(),
        abi.sys_open => regs.rax = @bitCast(handleOpen(regs)),
        abi.sys_read => regs.rax = @bitCast(handleRead(regs)),
        abi.sys_close => regs.rax = @bitCast(handleClose(regs)),
        abi.sys_fstat => regs.rax = @bitCast(handleFstat(regs)),
        abi.sys_lseek => regs.rax = @bitCast(handleLseek(regs)),
        abi.sys_brk => regs.rax = @bitCast(handleBrk(regs)),
        abi.sys_mmap => regs.rax = @bitCast(handleMmap(regs)),
        abi.sys_stat => regs.rax = @bitCast(handleStat(regs)),
        abi.sys_getdents => regs.rax = @bitCast(handleGetdents(regs)),
        abi.sys_mkdir => regs.rax = @bitCast(handleMkdir(regs)),
        abi.sys_unlink => regs.rax = @bitCast(handleUnlink(regs)),
        abi.sys_spawn => regs.rax = @bitCast(handleSpawn(regs)),
        abi.sys_wait => regs.rax = @bitCast(handleWait(regs)),
        abi.sys_pipe => regs.rax = @bitCast(handlePipe(regs)),
        abi.sys_dup => regs.rax = @bitCast(handleDup(regs)),
        abi.sys_dup2 => regs.rax = @bitCast(handleDup2(regs)),
        else => regs.rax = @bitCast(enosys),
    }
    return saved_rsp;
}

fn currentUserTask() ?*sched.Task {
    const task = sched.currentTask() orelse return null;
    if (!task.is_user) return null;
    return task;
}

fn handleWrite(regs: *SavedRegisters) i64 {
    const task = currentUserTask() orelse return abi.error_inval;
    if (regs.rdi >= abi.max_fds) return abi.error_badf;
    const fd: u32 = @intCast(regs.rdi);

    const count: usize = @intCast(regs.rdx);
    if (count == 0) return 0;

    const slot = task.fd_table.get(fd) orelse return abi.error_badf;
    const is_pipe = slot.kind == .pipe_write;

    var copied: usize = 0;
    var buffer: [256]u8 = undefined;
    while (copied < count) {
        const chunk = @min(buffer.len, count - copied);
        vmm.copyFromUser(buffer[0..chunk], regs.rsi +% @as(u64, @intCast(copied))) catch {
            return if (copied == 0) abi.error_fault else @intCast(copied);
        };
        const written = task.fd_table.write(fd, buffer[0..chunk]);
        if (written == abi.error_again and is_pipe) {
            // The pipe is full. Sleep so a reader can run; the caller is inside
            // a syscall with interrupts disabled, so a busy loop would starve
            // the timer that wakes us.
            sched.sleepMs(10);
            continue;
        }
        if (written < 0) return if (copied == 0) written else @intCast(copied);
        const bytes: usize = @intCast(written);
        copied += bytes;
        // A blocking pipe write completes the whole request, retrying after
        // short transfers. Regular files and the console keep their short-write
        // behavior instead of spinning on a backend that cannot take more.
        if (bytes == 0 or (bytes < chunk and !is_pipe)) break;
    }
    return @intCast(copied);
}

fn handleRead(regs: *SavedRegisters) i64 {
    const task = currentUserTask() orelse return abi.error_inval;
    if (regs.rdi >= abi.max_fds) return abi.error_badf;
    const fd: u32 = @intCast(regs.rdi);

    const count: usize = @intCast(regs.rdx);
    if (count == 0) return 0;

    const slot = task.fd_table.get(fd) orelse return abi.error_badf;
    const is_console = slot.kind == .console_in;
    const is_pipe = slot.kind == .pipe_read;

    var copied: usize = 0;
    var buffer: [256]u8 = undefined;
    while (copied < count) {
        const chunk = @min(buffer.len, count - copied);
        const got = task.fd_table.read(fd, buffer[0..chunk]);
        if (got == abi.error_again and is_pipe) {
            // Empty pipe with a live writer. Return a short read if some bytes
            // already arrived; otherwise sleep so the writer can run.
            if (copied != 0) break;
            sched.sleepMs(10);
            continue;
        }
        if (got < 0) return if (copied == 0) got else @intCast(copied);
        if (got == 0) {
            // Console input blocks: sleep for one tick and poll again. File
            // reads keep the usual short-read/EOF behaviour.
            if (is_console and copied == 0) {
                sched.sleepMs(10);
                continue;
            }
            break;
        }
        const bytes: usize = @intCast(got);
        vmm.copyToUser(regs.rsi +% @as(u64, @intCast(copied)), buffer[0..bytes]) catch {
            return if (copied == 0) abi.error_fault else @intCast(copied);
        };
        copied += bytes;
        if (bytes < chunk) break;
    }
    return @intCast(copied);
}

fn handleOpen(regs: *SavedRegisters) i64 {
    const task = currentUserTask() orelse return abi.error_inval;

    var path_buffer: [abi.max_path]u8 = undefined;
    const path = copyPath(regs.rdi, &path_buffer) catch |err| return switch (err) {
        error.Fault => abi.error_fault,
        error.TooLong => abi.error_nametoolong,
        error.Invalid => abi.error_inval,
    };

    const flags: u32 = @truncate(regs.rsi);
    const wants_write = (flags & (abi.open_write_only | abi.open_read_write | abi.open_truncate | abi.open_append)) != 0;
    const wants_create = (flags & abi.open_create) != 0;

    var file = vfs.open(path);
    if (file == null) {
        if (!wants_create) return abi.error_noent;
        if (!vfs.creatable(path)) return abi.error_rofs;
        file = vfs.create(path, .file) orelse return abi.error_noent;
    }

    var opened = file.?;
    if (wants_write) {
        if (opened.entry.kind == .directory) return abi.error_isdir;
        if (!opened.writable()) return abi.error_rofs;
        if ((flags & abi.open_truncate) != 0) {
            if (!opened.truncate()) return abi.error_rofs;
        }
        if ((flags & abi.open_append) != 0) opened.offset = opened.entry.size;
    }

    const fd = task.fd_table.openFile(opened, flags) orelse return abi.error_mfile;
    return @intCast(fd);
}

fn handleClose(regs: *SavedRegisters) i64 {
    const task = currentUserTask() orelse return abi.error_inval;
    if (regs.rdi >= abi.max_fds) return abi.error_badf;
    if (!task.fd_table.close(@intCast(regs.rdi))) return abi.error_badf;
    return 0;
}

fn handleFstat(regs: *SavedRegisters) i64 {
    const task = currentUserTask() orelse return abi.error_inval;
    if (regs.rdi >= abi.max_fds) return abi.error_badf;
    const slot = task.fd_table.get(@intCast(regs.rdi)) orelse return abi.error_badf;

    var stat = abi.Stat{ .size = 0, .kind = 0, .pad = 0 };
    switch (slot.kind) {
        .file => {
            const file = if (slot.file) |value| value else return abi.error_badf;
            stat.size = file.entry.size;
            stat.kind = if (file.entry.kind == .directory) abi.stat_kind_directory else abi.stat_kind_file;
        },
        .console_in, .console_out => stat.kind = abi.stat_kind_console,
        .pipe_read, .pipe_write => stat.kind = abi.stat_kind_pipe,
        .unused => return abi.error_badf,
    }

    vmm.copyToUser(regs.rsi, std.mem.asBytes(&stat)) catch return abi.error_fault;
    return 0;
}

fn handleStat(regs: *SavedRegisters) i64 {
    var path_buffer: [abi.max_path]u8 = undefined;
    const path = copyPath(regs.rdi, &path_buffer) catch |err| return switch (err) {
        error.Fault => abi.error_fault,
        error.TooLong => abi.error_nametoolong,
        error.Invalid => abi.error_inval,
    };

    const file = vfs.open(path) orelse return abi.error_noent;
    const stat = abi.Stat{
        .size = file.entry.size,
        .kind = if (file.entry.kind == .directory) abi.stat_kind_directory else abi.stat_kind_file,
        .pad = 0,
    };
    vmm.copyToUser(regs.rsi, std.mem.asBytes(&stat)) catch return abi.error_fault;
    return 0;
}

fn handleLseek(regs: *SavedRegisters) i64 {
    const task = currentUserTask() orelse return abi.error_inval;
    if (regs.rdi >= abi.max_fds) return abi.error_badf;
    const slot = task.fd_table.get(@intCast(regs.rdi)) orelse return abi.error_badf;
    if (slot.kind == .pipe_read or slot.kind == .pipe_write) return abi.error_spipe;
    const file = if (slot.file) |*value| value else return abi.error_inval;

    const offset: i64 = @bitCast(regs.rsi);
    const base: i64 = switch (@as(u32, @truncate(regs.rdx))) {
        abi.seek_set => 0,
        abi.seek_cur => @intCast(file.offset),
        abi.seek_end => @intCast(file.entry.size),
        else => return abi.error_inval,
    };

    const result = std.math.add(i64, base, offset) catch return abi.error_inval;
    if (result < 0) return abi.error_inval;
    file.offset = @intCast(result);
    return result;
}

fn handleGetdents(regs: *SavedRegisters) i64 {
    const task = currentUserTask() orelse return abi.error_inval;
    if (regs.rdi >= abi.max_fds) return abi.error_badf;
    const slot = task.fd_table.get(@intCast(regs.rdi)) orelse return abi.error_badf;
    if (slot.kind != .file) return abi.error_notdir;
    const file = if (slot.file) |*value| value else return abi.error_badf;

    const count: usize = @intCast(regs.rdx);
    if (count == 0) return 0;

    var written: usize = 0;
    var name_buffer: [64]u8 = undefined;
    while (true) {
        if (file.offset > 0xffff_ffff) break;
        const index: u32 = @intCast(file.offset);
        const dent = file.readdir(index, &name_buffer) orelse break;

        const header = abi.Dirent{
            .ino = @as(u64, index) + 1,
            .kind = if (dent.kind == .directory) abi.stat_kind_directory else abi.stat_kind_file,
            .name_len = @intCast(dent.name_len),
        };
        const record = header.size();
        if (written + record > count) {
            if (written == 0) return abi.error_inval;
            break;
        }

        vmm.copyToUser(regs.rsi +% @as(u64, @intCast(written)), std.mem.asBytes(&header)) catch {
            return if (written == 0) abi.error_fault else @intCast(written);
        };
        vmm.copyToUser(regs.rsi +% @as(u64, @intCast(written + @sizeOf(abi.Dirent))), name_buffer[0..dent.name_len]) catch {
            return if (written == 0) abi.error_fault else @intCast(written);
        };

        written += record;
        file.offset = @as(u64, index) + 1;
    }
    return @intCast(written);
}

fn handleMkdir(regs: *SavedRegisters) i64 {
    _ = currentUserTask() orelse return abi.error_inval;

    var path_buffer: [abi.max_path]u8 = undefined;
    const path = copyPath(regs.rdi, &path_buffer) catch |err| return switch (err) {
        error.Fault => abi.error_fault,
        error.TooLong => abi.error_nametoolong,
        error.Invalid => abi.error_inval,
    };

    if (vfs.exists(path)) return abi.error_exist;
    if (!vfs.creatable(path)) return abi.error_rofs;
    if (!vfs.mkdir(path)) return abi.error_noent;
    return 0;
}

fn handleUnlink(regs: *SavedRegisters) i64 {
    _ = currentUserTask() orelse return abi.error_inval;

    var path_buffer: [abi.max_path]u8 = undefined;
    const path = copyPath(regs.rdi, &path_buffer) catch |err| return switch (err) {
        error.Fault => abi.error_fault,
        error.TooLong => abi.error_nametoolong,
        error.Invalid => abi.error_inval,
    };

    const file = vfs.open(path) orelse return abi.error_noent;
    if (!vfs.removable(path)) return abi.error_rofs;
    if (!vfs.unlink(path)) {
        return if (file.entry.kind == .directory) abi.error_notempty else abi.error_io;
    }
    return 0;
}

fn handleSpawn(regs: *SavedRegisters) i64 {
    const task = currentUserTask() orelse return abi.error_inval;

    const mask = regs.r10;
    if (mask != 0 and (mask >> abi.max_fds) != 0) return abi.error_inval;

    var path_buffer: [abi.max_path]u8 = undefined;
    const path = copyPath(regs.rdi, &path_buffer) catch |err| return switch (err) {
        error.Fault => abi.error_fault,
        error.TooLong => abi.error_nametoolong,
        error.Invalid => abi.error_inval,
    };

    const argc: usize = @intCast(regs.rdx);
    if (argc == 0 or argc > abi.max_args) return abi.error_inval;

    var arg_storage: [abi.max_args][abi.max_arg_len]u8 = undefined;
    var argv: [abi.max_args][]const u8 = undefined;
    var index: usize = 0;
    while (index < argc) : (index += 1) {
        var raw_pointer: [8]u8 = undefined;
        vmm.copyFromUser(&raw_pointer, regs.rsi +% @as(u64, @intCast(index * 8))) catch return abi.error_fault;
        const pointer = std.mem.readInt(u64, &raw_pointer, .little);
        argv[index] = copyCString(pointer, &arg_storage[index]) catch |err| return switch (err) {
            error.Fault => abi.error_fault,
            error.TooLong => abi.error_2big,
            error.Invalid => abi.error_inval,
        };
    }

    const file = vfs.open(path) orelse return abi.error_noent;
    if (file.entry.kind == .directory) return abi.error_isdir;
    const size: usize = @intCast(file.entry.size);
    if (size == 0 or size > abi.max_spawn_image) return abi.error_2big;

    const image = heap.alloc(size, 16) orelse return abi.error_nomem;
    defer heap.free(image, size);

    var reader = file;
    if (reader.readAll(image[0..size]) == null) return abi.error_io;

    const handle = process.spawn(image[0..size], .{
        .name = "user",
        .argv = argv[0..argc],
        .inherit = .{ .table = &task.fd_table, .mask = mask },
    }) catch |err| return switch (err) {
        error.OutOfMemory => abi.error_nomem,
        error.TableFull, error.TaskCreationFailed => abi.error_again,
        error.NotInitialized => abi.error_nosys,
        error.InvalidInherit => abi.error_badf,
        else => abi.error_noexec,
    };

    return @bitCast(encodeHandle(handle));
}

fn handleWait(regs: *SavedRegisters) i64 {
    _ = currentUserTask() orelse return abi.error_inval;

    const handle = decodeHandle(regs.rdi) orelse return abi.error_child;
    const timeout: u64 = @min(regs.rsi, 60_000);
    const result = process.wait(handle, timeout);
    switch (result.outcome) {
        .exited => {
            const reaped = process.reap(handle);
            if (reaped.outcome != .reaped) return abi.error_child;
            return result.status;
        },
        .timeout => return abi.error_again,
        .invalid => return abi.error_child,
    }
}

fn handlePipe(regs: *SavedRegisters) i64 {
    const task = currentUserTask() orelse return abi.error_inval;
    const pipe = pipe_mod.create() orelse return abi.error_mfile;

    const read_fd = task.fd_table.installPipe(pipe, .read, abi.open_read_only) orelse {
        pipe_mod.release(pipe, .read);
        pipe_mod.release(pipe, .write);
        return abi.error_mfile;
    };
    const write_fd = task.fd_table.installPipe(pipe, .write, abi.open_write_only) orelse {
        _ = task.fd_table.close(read_fd);
        pipe_mod.release(pipe, .write);
        return abi.error_mfile;
    };

    const fds = [2]u32{ read_fd, write_fd };
    vmm.copyToUser(regs.rdi, std.mem.asBytes(&fds)) catch {
        _ = task.fd_table.close(read_fd);
        _ = task.fd_table.close(write_fd);
        return abi.error_fault;
    };
    return 0;
}

fn handleDup(regs: *SavedRegisters) i64 {
    const task = currentUserTask() orelse return abi.error_inval;
    if (regs.rdi >= abi.max_fds) return abi.error_badf;
    return task.fd_table.dup(@intCast(regs.rdi));
}

fn handleDup2(regs: *SavedRegisters) i64 {
    const task = currentUserTask() orelse return abi.error_inval;
    if (regs.rdi >= abi.max_fds or regs.rsi >= abi.max_fds) return abi.error_badf;
    return task.fd_table.dup2(@intCast(regs.rdi), @intCast(regs.rsi));
}

fn encodeHandle(handle: process.Handle) u64 {
    return (@as(u64, handle.generation) << 32) | handle.pid;
}

fn decodeHandle(raw: u64) ?process.Handle {
    const pid: u32 = @truncate(raw);
    const generation: u32 = @truncate(raw >> 32);
    if (pid == 0 or generation == 0) return null;
    return .{ .pid = pid, .generation = generation };
}

fn handleBrk(regs: *SavedRegisters) i64 {
    const task = currentUserTask() orelse return abi.error_inval;
    const requested = regs.rdi;
    if (requested == 0) return @intCast(task.brk_current);
    if (requested < task.brk_base or requested > task.brk_limit) return abi.error_nomem;

    const old_end = std.mem.alignForward(u64, task.brk_current, vmm.page_size);
    const new_end = std.mem.alignForward(u64, requested, vmm.page_size);
    if (new_end > old_end) {
        if (!mapRange(task, old_end, new_end, true)) return abi.error_nomem;
    }

    task.brk_current = requested;
    return @intCast(requested);
}

fn handleMmap(regs: *SavedRegisters) i64 {
    const task = currentUserTask() orelse return abi.error_inval;
    const requested_address = regs.rdi;
    const length = regs.rsi;
    if (length == 0) return abi.error_inval;

    const flags: u32 = @truncate(regs.r10);
    if ((flags & abi.map_anonymous) == 0) return abi.error_nosys;
    if ((flags & abi.map_private) == 0) return abi.error_inval;

    // Bound the request before aligning it so a huge user length cannot
    // overflow `alignForward` and panic the kernel.
    if (length > abi.mmap_size) return abi.error_nomem;

    const aligned_length = std.mem.alignForward(u64, length, vmm.page_size);
    if (aligned_length == 0 or aligned_length > abi.mmap_size) return abi.error_nomem;

    var base: u64 = undefined;
    if (requested_address == 0) {
        base = std.mem.alignForward(u64, task.mmap_current, vmm.page_size);
        const end = std.math.add(u64, base, aligned_length) catch return abi.error_nomem;
        if (base < task.mmap_current or end > task.mmap_limit) return abi.error_nomem;
        task.mmap_current = end;
    } else {
        if ((flags & abi.map_fixed) == 0) return abi.error_inval;
        if (requested_address % vmm.page_size != 0) return abi.error_inval;
        base = requested_address;
        const end = std.math.add(u64, base, aligned_length) catch return abi.error_inval;
        if (base < abi.mmap_base or end > task.mmap_limit) return abi.error_inval;
    }

    if (!mapRange(task, base, base + aligned_length, false)) {
        if (requested_address == 0) task.mmap_current = base;
        return abi.error_nomem;
    }
    return @intCast(base);
}

const PathError = error{ Fault, TooLong, Invalid };

fn copyPath(pointer: u64, buffer: *[abi.max_path]u8) PathError![]const u8 {
    return copyCString(pointer, buffer[0..]);
}

fn copyCString(pointer: u64, buffer: []u8) PathError![]const u8 {
    var index: usize = 0;
    while (index < buffer.len) : (index += 1) {
        var byte: [1]u8 = undefined;
        vmm.copyFromUser(&byte, pointer +% @as(u64, @intCast(index))) catch return error.Fault;
        if (byte[0] == 0) {
            if (index == 0) return error.Invalid;
            return buffer[0..index];
        }
        buffer[index] = byte[0];
    }
    return error.TooLong;
}

/// Map a zero-filled user range. `allow_existing` is used by `brk`, where the
/// page containing the old break may already be mapped; `mmap` requires every
/// page to be fresh so a collision fails instead of overwriting a mapping.
fn mapRange(task: *sched.Task, start: u64, end: u64, allow_existing: bool) bool {
    const first = std.mem.alignBackward(u64, start, vmm.page_size);
    const last = std.mem.alignForward(u64, end, vmm.page_size);

    if (!allow_existing) {
        var check = first;
        while (check < last) : (check += vmm.page_size) {
            if (vmm.translateIn(task.pml4_phys, check) != null) return false;
        }
    }

    var virt = first;
    while (virt < last) : (virt += vmm.page_size) {
        if (allow_existing and vmm.translateIn(task.pml4_phys, virt) != null) continue;

        const phys = pmm.allocPage() orelse {
            unmapRange(first, virt);
            return false;
        };
        const page: [*]u8 = @ptrFromInt(vmm.hhdmOffset() + phys);
        @memset(page[0..@intCast(vmm.page_size)], 0);

        if (!vmm.mapUserPageFlags(task.pml4_phys, virt, phys, vmm.user_rw_nx)) {
            _ = pmm.freePage(phys);
            unmapRange(first, virt);
            return false;
        }
    }
    return true;
}

fn unmapRange(start: u64, end: u64) void {
    var virt = start;
    while (virt < end) : (virt += vmm.page_size) {
        if (vmm.translateIn(vmm.currentPml4(), virt)) |phys| {
            if (vmm.unmapPage(virt)) _ = pmm.freePage(phys);
        }
    }
}

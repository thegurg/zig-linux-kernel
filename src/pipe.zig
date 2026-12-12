//! Bounded kernel pipes.
//!
//! A pipe is a ring buffer plus reader and writer reference counts. Descriptors
//! own the references: `dup`, `dup2`, and spawn inheritance retain an end, and
//! `close`/`closeAll` release it. The pipe returns to the fixed pool when both
//! counts reach zero.
//!
//! `read` and `write` never block. They return `EAGAIN` when the caller should
//! retry; the syscall layer sleeps between attempts so the other process can
//! run. `read` returns zero at EOF, and `write` returns `EPIPE` once the last
//! reader is gone. A pipe object cannot be freed while a task is blocked on it:
//! the blocked task still holds its own end reference.

const sync = @import("sync.zig");
const abi = @import("user_abi.zig");
const ring = @import("pipe_ring.zig");

pub const max_pipes = 16;
pub const capacity = ring.capacity;

pub const End = enum { read, write };

pub const Pipe = struct {
    lock: sync.IrqSpinLock = .{},
    ring: ring.Ring = .{},
    readers: u32 = 0,
    writers: u32 = 0,
    used: bool = false,
};

var pool: [max_pipes]Pipe = @splat(.{});
var pool_lock: sync.IrqSpinLock = .{};

pub fn init() void {
    const guard = pool_lock.acquire();
    defer guard.release();
    for (&pool) |*pipe| pipe.* = .{};
}

/// Allocate a pipe with one read end and one write end already referenced.
pub fn create() ?*Pipe {
    const guard = pool_lock.acquire();
    defer guard.release();
    for (&pool) |*pipe| {
        if (pipe.used) continue;
        pipe.used = true;
        pipe.readers = 1;
        pipe.writers = 1;
        pipe.ring.reset();
        return pipe;
    }
    return null;
}

/// Number of pipes currently allocated from the pool. Diagnostics only.
pub fn activeCount() usize {
    const guard = pool_lock.acquire();
    defer guard.release();
    var count: usize = 0;
    for (&pool) |*pipe| count += @intFromBool(pipe.used);
    return count;
}

/// Take an additional reference for a descriptor duplicate.
pub fn retain(pipe: *Pipe, end: End) void {
    const guard = pipe.lock.acquire();
    defer guard.release();
    switch (end) {
        .read => pipe.readers +%= 1,
        .write => pipe.writers +%= 1,
    }
}

/// Drop a descriptor reference. The last reference in both directions returns
/// the pipe to the pool.
pub fn release(pipe: *Pipe, end: End) void {
    // Pool before pipe: `create` takes only the pool lock, and every path that
    // takes both uses this order.
    const pool_guard = pool_lock.acquire();
    defer pool_guard.release();
    const guard = pipe.lock.acquire();
    defer guard.release();

    switch (end) {
        .read => pipe.readers -|= 1,
        .write => pipe.writers -|= 1,
    }
    if (pipe.readers == 0 and pipe.writers == 0) {
        // Keep the lock object intact: the guard below still releases it, and
        // another CPU may already be spinning on it.
        pipe.used = false;
        pipe.ring.reset();
    }
}

/// Read available bytes. Returns a byte count, zero at EOF, or `EAGAIN`.
pub fn read(pipe: *Pipe, buffer: []u8) i64 {
    const guard = pipe.lock.acquire();
    defer guard.release();
    if (buffer.len == 0) return 0;
    if (pipe.ring.used() > 0) return @intCast(pipe.ring.read(buffer));
    if (pipe.writers == 0) return 0;
    return abi.error_again;
}

/// Write available space. Returns a byte count, `EAGAIN`, or `EPIPE`.
pub fn write(pipe: *Pipe, buffer: []const u8) i64 {
    const guard = pipe.lock.acquire();
    defer guard.release();
    if (buffer.len == 0) return 0;
    if (pipe.readers == 0) return abi.error_pipe;
    if (pipe.ring.free() == 0) return abi.error_again;
    return @intCast(pipe.ring.write(buffer));
}

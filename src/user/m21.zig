//! M21 userland syscall test program.
//!
//! This is a freestanding Zig program linked at a fixed low-half address and
//! loaded by the kernel's ELF loader. It exercises the process-facing syscall
//! ABI added in M21: file descriptors over the VFS, `fstat`, `stat`, `lseek`,
//! `brk`, and anonymous `mmap`.
//!
//! The program prints one `m21: user ...` line per checked area and exits 0 on
//! success. Any failed check exits with a non-zero code so the kernel selftest
//! can assert the aggregate result.

const abi = @import("abi");

extern fn syscall(n: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64, a6: u64) u64;

fn sys(n: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64, a6: u64) i64 {
    return @bitCast(syscall(n, a1, a2, a3, a4, a5, a6));
}

fn writeAll(bytes: []const u8) void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const written = sys(
            abi.sys_write,
            abi.stdout,
            @intFromPtr(bytes.ptr + offset),
            bytes.len - offset,
            0,
            0,
            0,
        );
        if (written <= 0) return;
        offset += @intCast(written);
    }
}

fn print(comptime text: []const u8) void {
    writeAll(text);
}

fn open(path: [*:0]const u8, flags: u32) i64 {
    return sys(abi.sys_open, @intFromPtr(path), flags, 0, 0, 0, 0);
}

fn close(fd: u32) i64 {
    return sys(abi.sys_close, fd, 0, 0, 0, 0, 0);
}

fn read(fd: u32, buffer: []u8) i64 {
    return sys(abi.sys_read, fd, @intFromPtr(buffer.ptr), buffer.len, 0, 0, 0);
}

fn fstat(fd: u32, out: *abi.Stat) i64 {
    return sys(abi.sys_fstat, fd, @intFromPtr(out), 0, 0, 0, 0);
}

fn stat(path: [*:0]const u8, out: *abi.Stat) i64 {
    return sys(abi.sys_stat, @intFromPtr(path), @intFromPtr(out), 0, 0, 0, 0);
}

fn lseek(fd: u32, offset: i64, whence: u32) i64 {
    return sys(abi.sys_lseek, fd, @bitCast(offset), whence, 0, 0, 0);
}

fn brk(address: u64) i64 {
    return sys(abi.sys_brk, address, 0, 0, 0, 0, 0);
}

fn mmap(address: u64, length: u64, prot: u32, flags: u32) i64 {
    return sys(abi.sys_mmap, address, length, prot, flags, ~@as(u64, 0), 0);
}

fn fail(code: i32) noreturn {
    print("m21: user FAILED\n");
    _ = sys(abi.sys_exit, @bitCast(@as(i64, code)), 0, 0, 0, 0, 0);
    unreachable;
}

export fn main() i32 {
    const pid = sys(abi.sys_getpid, 0, 0, 0, 0, 0, 0);
    if (pid <= 0) fail(1);
    print("m21: user start\n");

    // File descriptor path: open, fstat, read, lseek, re-read, close.
    const fd = open("/fat/HELLO.TXT", abi.open_read_only);
    if (fd < 3) fail(2);

    var info: abi.Stat = undefined;
    if (fstat(@intCast(fd), &info) != 0) fail(3);
    if (info.kind != abi.stat_kind_file or info.size != 15) fail(4);

    var buffer: [32]u8 = undefined;
    const first = read(@intCast(fd), buffer[0..]);
    if (first != 15) fail(5);
    if (!equal(buffer[0..15], "hello from fat\n")) fail(6);

    if (lseek(@intCast(fd), 0, abi.seek_set) != 0) fail(7);
    const second = read(@intCast(fd), buffer[0..5]);
    if (second != 5 or !equal(buffer[0..5], "hello")) fail(8);

    if (close(@intCast(fd)) != 0) fail(9);
    if (read(@intCast(fd), buffer[0..]) != abi.error_badf) fail(10);
    if (open("/fat/NOPE.TXT", abi.open_read_only) != abi.error_noent) fail(11);
    print("m21: user fd ok\n");

    // Path-based stat, independent of an open descriptor.
    var nested: abi.Stat = undefined;
    if (stat("/fat/SUB/NESTED.TXT", &nested) != 0) fail(12);
    if (nested.kind != abi.stat_kind_file or nested.size != 20) fail(13);
    print("m21: user stat ok\n");

    // brk: grow the heap by two pages and check the pages are private and
    // zero-filled before we write to them.
    const base = brk(0);
    if (base != abi.heap_base) fail(14);
    const grown = brk(abi.heap_base + 2 * 4096);
    if (grown != abi.heap_base + 2 * 4096) fail(15);

    const heap: [*]u8 = @ptrFromInt(abi.heap_base);
    if (heap[0] != 0 or heap[8191] != 0) fail(16);
    var index: usize = 0;
    while (index < 8192) : (index += 1) heap[index] = @truncate(index * 3 + 1);
    index = 0;
    while (index < 8192) : (index += 1) {
        if (heap[index] != @as(u8, @truncate(index * 3 + 1))) fail(17);
    }
    print("m21: user brk ok\n");

    // Anonymous mmap: a fresh, page-aligned, writable window.
    const mapped = mmap(0, 8192, abi.prot_read | abi.prot_write, abi.map_private | abi.map_anonymous);
    if (mapped < 0 or @as(u64, @intCast(mapped)) < abi.mmap_base) fail(18);
    if (@as(u64, @intCast(mapped)) % 4096 != 0) fail(19);

    const anon: [*]u8 = @ptrFromInt(@as(u64, @intCast(mapped)));
    if (anon[0] != 0 or anon[8191] != 0) fail(20);
    anon[0] = 0x5a;
    anon[8191] = 0xa5;
    if (anon[0] != 0x5a or anon[8191] != 0xa5) fail(21);
    print("m21: user mmap ok\n");

    // The FAT volume is read-only: write-mode opens must be rejected instead of
    // silently dropping data.
    if (open("/fat/HELLO.TXT", abi.open_read_write) != abi.error_rofs) fail(22);

    print("m21: user checks passed\n");
    return 0;
}

fn equal(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var i: usize = 0;
    while (i < a.len) : (i += 1) {
        if (a[i] != b[i]) return false;
    }
    return true;
}

// Freestanding helpers: Zig may lower slice operations to these.
export fn memcpy(dst: [*]u8, src: [*]const u8, len: usize) [*]u8 {
    var i: usize = 0;
    while (i < len) : (i += 1) dst[i] = src[i];
    return dst;
}

export fn memset(dst: [*]u8, value: u8, len: usize) [*]u8 {
    var i: usize = 0;
    while (i < len) : (i += 1) dst[i] = value;
    return dst;
}

export fn memmove(dst: [*]u8, src: [*]const u8, len: usize) [*]u8 {
    if (@intFromPtr(dst) <= @intFromPtr(src)) {
        var i: usize = 0;
        while (i < len) : (i += 1) dst[i] = src[i];
    } else {
        var i: usize = len;
        while (i > 0) {
            i -= 1;
            dst[i] = src[i];
        }
    }
    return dst;
}

export fn memcmp(a: [*]const u8, b: [*]const u8, len: usize) i32 {
    var i: usize = 0;
    while (i < len) : (i += 1) {
        if (a[i] != b[i]) return @as(i32, a[i]) - @as(i32, b[i]);
    }
    return 0;
}

//! M22 multicall userland.
//!
//! One freestanding image is installed under several names in the writable RAM
//! root. `argv[0]` selects the applet:
//!
//!   init     start `/bin/sh` and restart it when it exits
//!   sh       line-oriented shell over the console; supports `sh -c COMMAND`
//!   ls       list a directory through `getdents`
//!   cat      copy a file to standard output
//!   m22test  kernel selftest for the writable VFS, directory streams, and
//!            userland process creation
//!
//! The program deliberately avoids a libc. It talks to the kernel through the
//! shared `user_abi.zig` module and prints one marker line per checked area.

const std = @import("std");
const abi = @import("abi");

extern fn syscall(n: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64, a6: u64) u64;

fn sys(n: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64, a6: u64) i64 {
    return @bitCast(syscall(n, a1, a2, a3, a4, a5, a6));
}

// ---------------------------------------------------------------------------
// Console and string helpers
// ---------------------------------------------------------------------------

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

fn print(text: []const u8) void {
    writeAll(text);
}

fn printChar(byte: u8) void {
    const one = [1]u8{byte};
    writeAll(&one);
}

fn printU(value: u64) void {
    if (value >= 10) printU(value / 10);
    printChar(@intCast('0' + value % 10));
}

fn printI(value: i64) void {
    if (value < 0) {
        printChar('-');
        const magnitude: u64 = @intCast(-(value + 1));
        printU(magnitude + 1);
    } else {
        printU(@intCast(value));
    }
}

fn cstr(pointer: [*:0]const u8) []const u8 {
    var len: usize = 0;
    while (pointer[len] != 0) : (len += 1) {}
    return pointer[0..len];
}

fn basename(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

fn copyBytes(dst: []u8, src: []const u8) void {
    const count = @min(dst.len, src.len);
    var index: usize = 0;
    while (index < count) : (index += 1) dst[index] = src[index];
}

fn equal(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var index: usize = 0;
    while (index < a.len) : (index += 1) {
        if (a[index] != b[index]) return false;
    }
    return true;
}

fn startsWithSlash(value: []const u8) bool {
    return value.len != 0 and value[0] == '/';
}

// ---------------------------------------------------------------------------
// Syscall wrappers
// ---------------------------------------------------------------------------

fn openZ(path: [*:0]const u8, flags: u32) i64 {
    return sys(abi.sys_open, @intFromPtr(path), flags, 0, 0, 0, 0);
}

fn close(fd: u32) i64 {
    return sys(abi.sys_close, fd, 0, 0, 0, 0, 0);
}

fn read(fd: u32, buffer: []u8) i64 {
    return sys(abi.sys_read, fd, @intFromPtr(buffer.ptr), buffer.len, 0, 0, 0);
}

fn write(fd: u32, buffer: []const u8) i64 {
    return sys(abi.sys_write, fd, @intFromPtr(buffer.ptr), buffer.len, 0, 0, 0);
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

fn getdents(fd: u32, buffer: []u8) i64 {
    return sys(abi.sys_getdents, fd, @intFromPtr(buffer.ptr), buffer.len, 0, 0, 0);
}

fn mkdir(path: [*:0]const u8) i64 {
    return sys(abi.sys_mkdir, @intFromPtr(path), 0, 0, 0, 0, 0);
}

fn unlink(path: [*:0]const u8) i64 {
    return sys(abi.sys_unlink, @intFromPtr(path), 0, 0, 0, 0, 0);
}

fn spawnProcess(path: [*:0]const u8, argv: []const [*:0]const u8) i64 {
    return sys(abi.sys_spawn, @intFromPtr(path), @intFromPtr(argv.ptr), argv.len, 0, 0, 0);
}

fn waitProcess(handle: i64, timeout_ms: u64) i64 {
    return sys(abi.sys_wait, @bitCast(handle), timeout_ms, 0, 0, 0, 0);
}

fn sleepMs(ms: u64) void {
    _ = sys(abi.sys_sleep_ms, ms, 0, 0, 0, 0, 0);
}

// ---------------------------------------------------------------------------
// Applet dispatch
// ---------------------------------------------------------------------------

export fn main(argc: i32, argv: [*]const [*:0]u8, envp: [*]const [*:0]u8) i32 {
    _ = envp;
    if (argc <= 0) return 127;

    const name = basename(cstr(argv[0]));
    if (equal(name, "init")) return initMain();
    if (equal(name, "sh")) return shMain(argc, argv);
    if (equal(name, "ls")) return lsMain(argc, argv);
    if (equal(name, "cat")) return catMain(argc, argv);
    if (equal(name, "m22test")) return testMain();

    print("m22: unknown applet ");
    print(name);
    print("\n");
    return 127;
}

// ---------------------------------------------------------------------------
// init
// ---------------------------------------------------------------------------

fn initMain() i32 {
    print("init: starting /bin/sh\n");
    const shell_argv = [_][*:0]const u8{"sh"};
    while (true) {
        const handle = spawnProcess("/bin/sh", &shell_argv);
        if (handle < 0) {
            print("init: spawn failed ");
            printI(handle);
            print("\n");
            return 1;
        }
        const status = waitProcess(handle, 0);
        print("init: shell exited ");
        printI(status);
        print("\n");
    }
}

// ---------------------------------------------------------------------------
// sh
// ---------------------------------------------------------------------------

const sh_max_line = 128;
var exit_requested = false;

fn shMain(argc: i32, argv: [*]const [*:0]u8) i32 {
    print("sh: type 'help' for commands\n");
    if (argc >= 3 and equal(cstr(argv[1]), "-c")) {
        const command = cstr(argv[2]);
        if (command.len + 1 > sh_max_line) return 2;
        var line: [sh_max_line]u8 = undefined;
        copyBytes(line[0..], command);
        line[command.len] = 0;
        exit_requested = false;
        return executeLine(line[0..command.len :0]);
    }

    var line: [sh_max_line]u8 = undefined;
    while (!exit_requested) {
        print("$ ");
        const length = readLine(line[0..]) orelse return 1;
        if (length != 0) _ = executeLine(line[0..length :0]);
    }
    return 0;
}

fn readLine(buffer: []u8) ?usize {
    var length: usize = 0;
    while (true) {
        var byte: [1]u8 = undefined;
        const got = read(abi.stdin, &byte);
        if (got < 0) return null;
        if (got == 0) continue;

        switch (byte[0]) {
            '\r', '\n' => {
                printChar('\n');
                if (length >= buffer.len) length = buffer.len - 1;
                buffer[length] = 0;
                return length;
            },
            8, 127 => {
                if (length > 0) {
                    length -= 1;
                    print("\x08 \x08");
                }
            },
            else => {
                if (byte[0] >= 32 and byte[0] < 127 and length + 1 < buffer.len) {
                    buffer[length] = byte[0];
                    length += 1;
                    printChar(byte[0]);
                }
            },
        }
    }
}

fn executeLine(line: [:0]u8) i32 {
    var argv: [abi.max_args][*:0]const u8 = undefined;
    var count: usize = 0;

    var index: usize = 0;
    while (index < line.len) {
        while (index < line.len and (line[index] == ' ' or line[index] == '\t')) : (index += 1) {
            line[index] = 0;
        }
        if (index >= line.len) break;
        if (count >= abi.max_args) break;

        argv[count] = line[index.. :0].ptr;
        count += 1;

        while (index < line.len and line[index] != ' ' and line[index] != '\t') : (index += 1) {}
        if (index < line.len) {
            line[index] = 0;
            index += 1;
        }
    }

    if (count == 0) return 0;
    const command = cstr(argv[0]);

    if (equal(command, "help")) {
        print("commands: help echo exit ls cat\n");
        return 0;
    }
    if (equal(command, "echo")) {
        var arg: usize = 1;
        while (arg < count) : (arg += 1) {
            if (arg > 1) printChar(' ');
            print(cstr(argv[arg]));
        }
        printChar('\n');
        return 0;
    }
    if (equal(command, "exit")) {
        exit_requested = true;
        return 0;
    }

    var path_buffer: [abi.max_path]u8 = undefined;
    const resolved = resolveCommand(command, &path_buffer) orelse {
        print("sh: command too long\n");
        return 2;
    };

    const handle = spawnProcess(resolved, argv[0..count]);
    if (handle < 0) {
        print("sh: ");
        print(command);
        print(": error ");
        printI(handle);
        print("\n");
        return 1;
    }

    const status = waitProcess(handle, 0);
    if (status != 0) {
        print("sh: ");
        print(command);
        print(": status ");
        printI(status);
        print("\n");
    }
    return @intCast(status);
}

fn resolveCommand(command: []const u8, out: *[abi.max_path]u8) ?[*:0]const u8 {
    var length: usize = 0;
    if (startsWithSlash(command)) {
        if (command.len + 1 > out.len) return null;
        copyBytes(out[0..], command);
        length = command.len;
    } else {
        const prefix = "/bin/";
        if (prefix.len + command.len + 1 > out.len) return null;
        copyBytes(out[0..], prefix);
        copyBytes(out[prefix.len..], command);
        length = prefix.len + command.len;
    }
    out[length] = 0;
    return out[0..length :0].ptr;
}

// ---------------------------------------------------------------------------
// ls
// ---------------------------------------------------------------------------

fn lsMain(argc: i32, argv: [*]const [*:0]u8) i32 {
    const path: [*:0]const u8 = if (argc >= 2) argv[1] else "/";

    const fd = openZ(path, abi.open_read_only);
    if (fd < 0) {
        print("ls: open ");
        print(cstr(path));
        print(": error ");
        printI(fd);
        print("\n");
        return 1;
    }

    var buffer: [512]u8 = undefined;
    while (true) {
        const bytes = getdents(@intCast(fd), &buffer);
        if (bytes < 0) {
            print("ls: getdents: error ");
            printI(bytes);
            print("\n");
            _ = close(@intCast(fd));
            return 1;
        }
        if (bytes == 0) break;

        const total: usize = @intCast(bytes);
        var cursor: usize = 0;
        while (cursor + @sizeOf(abi.Dirent) <= total) {
            var entry: abi.Dirent = undefined;
            @memcpy(std.mem.asBytes(&entry), buffer[cursor..][0..@sizeOf(abi.Dirent)]);
            const name_start = cursor + @sizeOf(abi.Dirent);
            const name_end = name_start + entry.name_len;
            if (name_end > total) break;

            print("ls: ");
            writeAll(buffer[name_start..name_end]);
            if (entry.kind == abi.stat_kind_directory) printChar('/');
            printChar('\n');

            const record = entry.size();
            if (record == 0) break;
            cursor += record;
        }
    }

    _ = close(@intCast(fd));
    return 0;
}

// ---------------------------------------------------------------------------
// cat
// ---------------------------------------------------------------------------

fn catMain(argc: i32, argv: [*]const [*:0]u8) i32 {
    if (argc < 2) {
        print("usage: cat PATH\n");
        return 1;
    }
    const path = argv[1];

    const fd = openZ(path, abi.open_read_only);
    if (fd < 0) {
        print("cat: open ");
        print(cstr(path));
        print(": error ");
        printI(fd);
        print("\n");
        return 1;
    }

    var buffer: [256]u8 = undefined;
    while (true) {
        const bytes = read(@intCast(fd), &buffer);
        if (bytes < 0) {
            print("cat: read: error ");
            printI(bytes);
            print("\n");
            _ = close(@intCast(fd));
            return 1;
        }
        if (bytes == 0) break;
        writeAll(buffer[0..@intCast(bytes)]);
    }

    _ = close(@intCast(fd));
    return 0;
}

// ---------------------------------------------------------------------------
// m22test
// ---------------------------------------------------------------------------

fn testMain() i32 {
    print("m22: user start\n");
    sleepMs(10);
    print("m22: sleep ok\n");

    const path = "/tmp/m22.txt";
    const payload = "m22 writable root\n";

    var fd = openZ(path, abi.open_create | abi.open_read_write | abi.open_truncate);
    if (fd < 3) testFail(10);
    print("m22: fs create ok\n");

    if (write(@intCast(fd), payload) != @as(i64, @intCast(payload.len))) testFail(11);
    print("m22: fs write ok\n");

    var info: abi.Stat = undefined;
    if (fstat(@intCast(fd), &info) != 0) testFail(12);
    if (info.kind != abi.stat_kind_file or info.size != payload.len) testFail(13);

    if (lseek(@intCast(fd), 0, abi.seek_set) != 0) testFail(14);
    var buffer: [64]u8 = undefined;
    const got = read(@intCast(fd), buffer[0..]);
    if (got != @as(i64, @intCast(payload.len))) testFail(15);
    if (!equal(buffer[0..payload.len], payload)) testFail(16);
    if (close(@intCast(fd)) != 0) testFail(17);
    print("m22: fs read ok\n");

    if (stat(path, &info) != 0) testFail(18);
    if (info.kind != abi.stat_kind_file or info.size != payload.len) testFail(19);
    print("m22: fs stat ok\n");

    fd = openZ(path, abi.open_write_only | abi.open_append);
    if (fd < 3) testFail(20);
    const tail = "tail\n";
    if (write(@intCast(fd), tail) != @as(i64, @intCast(tail.len))) testFail(21);
    if (fstat(@intCast(fd), &info) != 0) testFail(22);
    if (info.size != payload.len + tail.len) testFail(23);
    if (close(@intCast(fd)) != 0) testFail(24);
    print("m22: fs append ok\n");

    fd = openZ(path, abi.open_read_write | abi.open_truncate);
    if (fd < 3) testFail(25);
    if (fstat(@intCast(fd), &info) != 0) testFail(26);
    if (info.size != 0) testFail(27);
    if (close(@intCast(fd)) != 0) testFail(28);
    print("m22: fs truncate ok\n");

    if (!testReaddir()) testFail(29);
    print("m22: fs readdir ok\n");

    if (mkdir("/tmp/d22") != 0) testFail(30);
    if (mkdir("/tmp/d22") != abi.error_exist) testFail(31);
    if (unlink("/tmp/d22") != 0) testFail(32);
    if (unlink(path) != 0) testFail(33);
    if (openZ(path, abi.open_read_only) != abi.error_noent) testFail(34);
    print("m22: fs unlink ok\n");

    // The FAT volume is read-only. If it is mounted, write-mode opens and
    // creates must fail with EROFS rather than silently dropping data.
    if (stat("/fat/HELLO.TXT", &info) == 0) {
        if (openZ("/fat/HELLO.TXT", abi.open_read_write) != abi.error_rofs) testFail(35);
        if (openZ("/fat/NEW.TXT", abi.open_create | abi.open_write_only) != abi.error_rofs) testFail(36);
        print("m22: fs rofs ok\n");
    }

    const cat_argv = [_][*:0]const u8{ "cat", "/etc/motd" };
    const cat = spawnProcess("/bin/cat", &cat_argv);
    if (cat < 0) testFail(37);
    if (waitProcess(cat, 2000) != 0) testFail(38);
    print("m22: spawn cat ok\n");

    const ls_argv = [_][*:0]const u8{ "ls", "/" };
    const ls = spawnProcess("/bin/ls", &ls_argv);
    if (ls < 0) testFail(39);
    if (waitProcess(ls, 2000) != 0) testFail(40);
    print("m22: spawn ls ok\n");

    const sh_argv = [_][*:0]const u8{ "sh", "-c", "cat /etc/motd" };
    const shell = spawnProcess("/bin/sh", &sh_argv);
    if (shell < 0) testFail(41);
    if (waitProcess(shell, 2000) != 0) testFail(42);

    const missing_argv = [_][*:0]const u8{"missing"};
    if (spawnProcess("/bin/missing", &missing_argv) != abi.error_noent) testFail(43);
    print("m22: spawn ok\n");

    print("m22: checks passed\n");
    return 0;
}

fn testReaddir() bool {
    const fd = openZ("/", abi.open_read_only);
    if (fd < 3) return false;

    var buffer: [512]u8 = undefined;
    var saw_bin = false;
    var saw_fat = false;
    var saw_etc_dir = false;
    var rounds: usize = 0;

    while (rounds < 4) : (rounds += 1) {
        const bytes = getdents(@intCast(fd), &buffer);
        if (bytes < 0) {
            _ = close(@intCast(fd));
            return false;
        }
        if (bytes == 0) break;

        const total: usize = @intCast(bytes);
        var cursor: usize = 0;
        while (cursor + @sizeOf(abi.Dirent) <= total) {
            var entry: abi.Dirent = undefined;
            @memcpy(std.mem.asBytes(&entry), buffer[cursor..][0..@sizeOf(abi.Dirent)]);
            const name_start = cursor + @sizeOf(abi.Dirent);
            const name_end = name_start + entry.name_len;
            if (name_end > total) break;

            const name = buffer[name_start..name_end];
            if (equal(name, "bin") and entry.kind == abi.stat_kind_directory) saw_bin = true;
            if (equal(name, "fat") and entry.kind == abi.stat_kind_directory) saw_fat = true;
            if (equal(name, "etc") and entry.kind == abi.stat_kind_directory) saw_etc_dir = true;

            const record = entry.size();
            if (record == 0) break;
            cursor += record;
        }
    }

    _ = close(@intCast(fd));
    return saw_bin and saw_fat and saw_etc_dir;
}

fn testFail(code: i32) noreturn {
    print("m22: user FAILED code=");
    printI(code);
    print("\n");
    _ = sys(abi.sys_exit, @bitCast(@as(i64, code)), 0, 0, 0, 0, 0);
    unreachable;
}

// ---------------------------------------------------------------------------
// Freestanding helpers: Zig may lower slice operations to these.
// ---------------------------------------------------------------------------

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

export fn strlen(text: [*:0]const u8) usize {
    var len: usize = 0;
    while (text[len] != 0) : (len += 1) {}
    return len;
}

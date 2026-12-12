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

fn pipeOut(fds: *[2]u32) i64 {
    return sys(abi.sys_pipe, @intFromPtr(fds), 0, 0, 0, 0, 0);
}

fn dup(fd: u32) i64 {
    return sys(abi.sys_dup, fd, 0, 0, 0, 0, 0);
}

fn dup2(old_fd: u32, new_fd: u32) i64 {
    return sys(abi.sys_dup2, old_fd, new_fd, 0, 0, 0, 0);
}

fn spawnProcess(path: [*:0]const u8, argv: []const [*:0]const u8) i64 {
    return spawnProcessMasked(path, argv, abi.spawn_default_fds);
}

fn spawnProcessMasked(path: [*:0]const u8, argv: []const [*:0]const u8, mask: u64) i64 {
    return sys(abi.sys_spawn, @intFromPtr(path), @intFromPtr(argv.ptr), argv.len, mask, 0, 0);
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
    if (equal(name, "echo")) return echoMain(argc, argv);
    if (equal(name, "m22test")) return testMain();
    if (equal(name, "m23test")) return testM23Main();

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

const sh_max_line = 256;
const max_stages = 4;
var exit_requested = false;

const Stage = struct {
    argv: [abi.max_args][*:0]const u8 = undefined,
    argc: usize = 0,
    input: ?[*:0]const u8 = null,
    output: ?[*:0]const u8 = null,
    append: bool = false,
};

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

fn isWordBreak(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '|' or byte == '<' or byte == '>';
}

fn syntaxError(message: []const u8) i32 {
    print("sh: ");
    print(message);
    print("\n");
    return 2;
}

const TokenKind = enum { word, pipe, redirect_in, redirect_out, redirect_append };

const Token = struct {
    kind: TokenKind,
    text: [*:0]const u8 = undefined,
};

const max_tokens = 64;

/// Consume one `|`, `<`, `>`, or `>>` at `index`, NUL it in the line, append a
/// token, and advance the cursor.
fn emitPunctuation(line: [:0]u8, index: *usize, tokens: []Token, count: *usize) bool {
    if (count.* == tokens.len) return false;
    const byte = line[index.*];
    if (byte == '|') {
        line[index.*] = 0;
        index.* += 1;
        tokens[count.*] = .{ .kind = .pipe };
    } else if (byte == '<') {
        line[index.*] = 0;
        index.* += 1;
        tokens[count.*] = .{ .kind = .redirect_in };
    } else {
        const append = index.* + 1 < line.len and line[index.* + 1] == '>';
        line[index.*] = 0;
        index.* += 1;
        if (append) {
            line[index.*] = 0;
            index.* += 1;
        }
        tokens[count.*] = .{ .kind = if (append) .redirect_append else .redirect_out };
    }
    count.* += 1;
    return true;
}

/// Split the mutable line into NUL-terminated words and punctuation tokens.
/// Every separator is overwritten with a NUL, so each word is safe to pass to
/// the kernel as a C string. Punctuation terminates a word but is also emitted
/// as its own token, which keeps `a|b` and `a>b` unambiguous.
fn tokenize(line: [:0]u8, tokens: []Token) ?usize {
    var count: usize = 0;
    var index: usize = 0;

    while (index < line.len) {
        const byte = line[index];
        if (byte == ' ' or byte == '\t') {
            line[index] = 0;
            index += 1;
            continue;
        }
        if (byte == '|' or byte == '<' or byte == '>') {
            if (!emitPunctuation(line, &index, tokens, &count)) return null;
            continue;
        }

        const start = index;
        while (index < line.len and !isWordBreak(line[index])) : (index += 1) {}
        const end = index;
        if (end == line.len) {
            if (count == tokens.len) return null;
            tokens[count] = .{ .kind = .word, .text = line[start..end :0].ptr };
            count += 1;
            continue;
        }

        // Emit the word before its delimiter token, so `cat>file` becomes
        // [cat, redirect_out, file] rather than [redirect_out, cat, file].
        const delimiter = line[end];
        line[end] = 0;
        if (count == tokens.len) return null;
        tokens[count] = .{ .kind = .word, .text = line[start..end :0].ptr };
        count += 1;
        line[end] = delimiter;

        if (delimiter == ' ' or delimiter == '\t') {
            line[end] = 0;
            index = end + 1;
        } else if (!emitPunctuation(line, &index, tokens, &count)) {
            return null;
        }
    }
    return count;
}

fn pushStage(stages: *[max_stages]Stage, stage_count: *usize, current: *Stage) bool {
    if (current.argc == 0) return false;
    if (stage_count.* == max_stages) return false;
    stages[stage_count.*] = current.*;
    stage_count.* += 1;
    current.* = Stage{};
    return true;
}

fn executeLine(line: [:0]u8) i32 {
    var tokens: [max_tokens]Token = undefined;
    const token_count = tokenize(line, &tokens) orelse return syntaxError("command too complex");

    var stages: [max_stages]Stage = @splat(.{});
    var stage_count: usize = 0;
    var current = Stage{};
    var index: usize = 0;

    while (index < token_count) {
        const token = tokens[index];
        switch (token.kind) {
            .word => {
                if (current.argc >= abi.max_args) return syntaxError("too many arguments");
                current.argv[current.argc] = token.text;
                current.argc += 1;
            },
            .pipe => {
                if (!pushStage(&stages, &stage_count, &current)) return syntaxError("unexpected '|'");
            },
            .redirect_in => {
                index += 1;
                if (index >= token_count or tokens[index].kind != .word) return syntaxError("missing input path");
                if (current.input != null) return syntaxError("duplicate input redirection");
                current.input = tokens[index].text;
            },
            .redirect_out, .redirect_append => {
                index += 1;
                if (index >= token_count or tokens[index].kind != .word) return syntaxError("missing output path");
                if (current.output != null) return syntaxError("duplicate output redirection");
                current.output = tokens[index].text;
                current.append = token.kind == .redirect_append;
            },
        }
        index += 1;
    }

    if (current.argc != 0) {
        if (stage_count == max_stages) return syntaxError("too many pipeline stages");
        stages[stage_count] = current;
        stage_count += 1;
    } else if (stage_count != 0) {
        return syntaxError("unexpected end after '|'");
    }
    if (stage_count == 0) return 0;
    if (stage_count == 1) return executeSingle(&stages[0]);
    return executePipeline(stages[0..stage_count]);
}

fn isBuiltin(command: []const u8) bool {
    return equal(command, "help") or equal(command, "echo") or equal(command, "exit");
}

fn outputFlags(append: bool) u32 {
    return abi.open_write_only | abi.open_create | (if (append) abi.open_append else abi.open_truncate);
}

fn reportOpen(path: [*:0]const u8, error_code: i64) void {
    print("sh: ");
    print(cstr(path));
    print(": error ");
    printI(error_code);
    print("\n");
}

fn restoreRedirects(saved_in: i64, saved_out: i64) void {
    if (saved_in >= 0) {
        _ = dup2(@intCast(saved_in), abi.stdin);
        _ = close(@intCast(saved_in));
    }
    if (saved_out >= 0) {
        _ = dup2(@intCast(saved_out), abi.stdout);
        _ = close(@intCast(saved_out));
    }
}

fn runBuiltin(stage: *const Stage) i32 {
    const command = cstr(stage.argv[0]);
    if (equal(command, "help")) {
        print("commands: help echo exit ls cat\n");
        return 0;
    }
    if (equal(command, "echo")) {
        var arg: usize = 1;
        while (arg < stage.argc) : (arg += 1) {
            if (arg > 1) printChar(' ');
            print(cstr(stage.argv[arg]));
        }
        printChar('\n');
        return 0;
    }
    if (equal(command, "exit")) {
        exit_requested = true;
        return 0;
    }
    return 0;
}

fn runExternal(stage: *const Stage) i32 {
    const command = cstr(stage.argv[0]);
    var path_buffer: [abi.max_path]u8 = undefined;
    const resolved = resolveCommand(command, &path_buffer) orelse {
        print("sh: command too long\n");
        return 2;
    };

    const handle = spawnProcessMasked(resolved, stage.argv[0..stage.argc], 0b111);
    if (handle < 0) {
        print("sh: ");
        print(command);
        print(": error ");
        printI(handle);
        print("\n");
        return 1;
    }

    const status = waitProcess(handle, 0);
    if (status < 0) return 1;
    if (status != 0) {
        print("sh: ");
        print(command);
        print(": status ");
        printI(status);
        print("\n");
    }
    return @intCast(status);
}

fn executeSingle(stage: *const Stage) i32 {
    var saved_in: i64 = -1;
    var saved_out: i64 = -1;

    if (stage.input) |path| {
        const fd = openZ(path, abi.open_read_only);
        if (fd < 0) {
            reportOpen(path, fd);
            return 1;
        }
        saved_in = dup(abi.stdin);
        if (saved_in < 0 or dup2(@intCast(fd), abi.stdin) != abi.stdin) {
            _ = close(@intCast(fd));
            if (saved_in >= 0) _ = close(@intCast(saved_in));
            return 1;
        }
        _ = close(@intCast(fd));
    }

    if (stage.output) |path| {
        const fd = openZ(path, outputFlags(stage.append));
        if (fd < 0) {
            reportOpen(path, fd);
            restoreRedirects(saved_in, saved_out);
            return 1;
        }
        saved_out = dup(abi.stdout);
        if (saved_out < 0 or dup2(@intCast(fd), abi.stdout) != abi.stdout) {
            _ = close(@intCast(fd));
            restoreRedirects(saved_in, saved_out);
            return 1;
        }
        _ = close(@intCast(fd));
    }

    const status = if (isBuiltin(cstr(stage.argv[0]))) runBuiltin(stage) else runExternal(stage);
    restoreRedirects(saved_in, saved_out);
    return status;
}

fn executePipeline(stages: []const Stage) i32 {
    const saved_in = dup(abi.stdin);
    const saved_out = dup(abi.stdout);
    if (saved_in < 0 or saved_out < 0) {
        if (saved_in >= 0) _ = close(@intCast(saved_in));
        if (saved_out >= 0) _ = close(@intCast(saved_out));
        print("sh: cannot save standard descriptors\n");
        return 1;
    }

    var handles: [max_stages]i64 = @splat(-1);
    var spawned: usize = 0;
    var prev_read: i64 = -1;
    var status: i32 = 0;

    var i: usize = 0;
    while (i < stages.len) : (i += 1) {
        const stage = &stages[i];
        const last = i + 1 == stages.len;

        if (i > 0 and stage.input != null) {
            status = syntaxError("input redirection is only supported on the first stage");
            break;
        }
        if (!last and stage.output != null) {
            status = syntaxError("output redirection is only supported on the last stage");
            break;
        }

        var pipe_fds: [2]u32 = undefined;
        if (!last) {
            if (pipeOut(&pipe_fds) != 0) {
                print("sh: pipe failed\n");
                status = 1;
                break;
            }
        }

        var setup_ok = true;

        if (i == 0) {
            if (stage.input) |path| {
                const fd = openZ(path, abi.open_read_only);
                if (fd < 0) {
                    reportOpen(path, fd);
                    setup_ok = false;
                } else {
                    if (dup2(@intCast(fd), abi.stdin) != abi.stdin) setup_ok = false;
                    _ = close(@intCast(fd));
                }
            }
        } else {
            if (dup2(@intCast(prev_read), abi.stdin) != abi.stdin) setup_ok = false;
        }

        if (setup_ok) {
            if (!last) {
                if (dup2(pipe_fds[1], abi.stdout) != abi.stdout) setup_ok = false;
            } else if (stage.output) |path| {
                const fd = openZ(path, outputFlags(stage.append));
                if (fd < 0) {
                    reportOpen(path, fd);
                    setup_ok = false;
                } else {
                    if (dup2(@intCast(fd), abi.stdout) != abi.stdout) setup_ok = false;
                    _ = close(@intCast(fd));
                }
            }
        }

        if (setup_ok) {
            const command = cstr(stage.argv[0]);
            var path_buffer: [abi.max_path]u8 = undefined;
            var resolved: ?[*:0]const u8 = null;
            if (equal(command, "echo")) {
                resolved = "/bin/echo";
            } else if (isBuiltin(command)) {
                print("sh: ");
                print(command);
                print(": builtins cannot be used in a pipeline\n");
                status = 2;
            } else {
                resolved = resolveCommand(command, &path_buffer);
                if (resolved == null) {
                    print("sh: command too long\n");
                    status = 2;
                }
            }

            if (resolved) |path| {
                const handle = spawnProcessMasked(path, stage.argv[0..stage.argc], 0b111);
                if (handle < 0) {
                    print("sh: ");
                    print(command);
                    print(": error ");
                    printI(handle);
                    print("\n");
                    status = 1;
                } else {
                    handles[spawned] = handle;
                    spawned += 1;
                }
            }
        }

        _ = dup2(@intCast(saved_in), abi.stdin);
        _ = dup2(@intCast(saved_out), abi.stdout);
        if (!last) _ = close(pipe_fds[1]);
        if (i > 0 and prev_read >= 0) _ = close(@intCast(prev_read));

        if (!setup_ok) {
            if (!last) _ = close(pipe_fds[0]);
            status = 1;
            break;
        }
        prev_read = if (!last) @intCast(pipe_fds[0]) else -1;
        if (status != 0) break;
    }

    if (prev_read >= 0) _ = close(@intCast(prev_read));
    _ = dup2(@intCast(saved_in), abi.stdin);
    _ = dup2(@intCast(saved_out), abi.stdout);
    _ = close(@intCast(saved_in));
    _ = close(@intCast(saved_out));

    var index: usize = 0;
    while (index < spawned) : (index += 1) {
        const result = waitProcess(handles[index], 30_000);
        if (result != 0 and status == 0) status = if (result < 0) 1 else @intCast(result);
    }
    return status;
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
    // No path means standard input, which makes `... | cat` and `cat | cat`
    // work without a special shell path.
    if (argc < 2) return copyToStdout(abi.stdin);

    var status: i32 = 0;
    var index: i32 = 1;
    while (index < argc) : (index += 1) {
        const path = argv[@intCast(index)];
        const fd = openZ(path, abi.open_read_only);
        if (fd < 0) {
            print("cat: open ");
            print(cstr(path));
            print(": error ");
            printI(fd);
            print("\n");
            status = 1;
            continue;
        }
        if (copyToStdout(@intCast(fd)) != 0) status = 1;
        _ = close(@intCast(fd));
    }
    return status;
}

fn copyToStdout(fd: u32) i32 {
    var buffer: [256]u8 = undefined;
    while (true) {
        const bytes = read(fd, &buffer);
        if (bytes < 0) {
            print("cat: read: error ");
            printI(bytes);
            print("\n");
            return 1;
        }
        if (bytes == 0) return 0;
        writeAll(buffer[0..@intCast(bytes)]);
    }
}

// ---------------------------------------------------------------------------
// echo
// ---------------------------------------------------------------------------

fn echoMain(argc: i32, argv: [*]const [*:0]u8) i32 {
    var index: i32 = 1;
    while (index < argc) : (index += 1) {
        if (index > 1) printChar(' ');
        print(cstr(argv[@intCast(index)]));
    }
    printChar('\n');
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
// m23test
// ---------------------------------------------------------------------------

const m23_chunk = 128;
const m23_chunks = 64;
const m23_total = m23_chunk * m23_chunks;

fn testM23Main() i32 {
    print("m23: user start\n");

    if (!testPipeRoundTrip()) testM23Fail(10);
    print("m23: pipe roundtrip ok\n");

    if (!testPipeEof()) testM23Fail(11);
    print("m23: pipe eof ok\n");

    if (!testPipeEpipe()) testM23Fail(12);
    print("m23: pipe epipe ok\n");

    if (!testDup2Redirect()) testM23Fail(13);
    print("m23: dup2 redirect ok\n");

    if (!testPipeBlocking()) testM23Fail(14);
    print("m23: pipe blocking ok\n");

    if (!testShellPipeline()) testM23Fail(15);
    print("m23: shell pipeline ok\n");

    if (!testShellRedirection()) testM23Fail(16);
    print("m23: shell redirection ok\n");

    print("m23: checks passed\n");
    return 0;
}

fn testM23Fail(code: i32) noreturn {
    print("m23: user FAILED code=");
    printI(code);
    print("\n");
    _ = sys(abi.sys_exit, @bitCast(@as(i64, code)), 0, 0, 0, 0, 0);
    unreachable;
}

fn testPipeRoundTrip() bool {
    var fds: [2]u32 = undefined;
    if (pipeOut(&fds) != 0) return false;
    defer _ = close(fds[0]);
    defer _ = close(fds[1]);

    const payload = "pipe payload";
    if (write(fds[1], payload) != @as(i64, @intCast(payload.len))) return false;

    var buffer: [32]u8 = undefined;
    const got = read(fds[0], buffer[0..]);
    if (got != @as(i64, @intCast(payload.len))) return false;
    return equal(buffer[0..payload.len], payload);
}

fn testPipeEof() bool {
    var fds: [2]u32 = undefined;
    if (pipeOut(&fds) != 0) return false;
    if (close(fds[1]) != 0) {
        _ = close(fds[0]);
        return false;
    }
    var buffer: [8]u8 = undefined;
    const got = read(fds[0], buffer[0..]);
    _ = close(fds[0]);
    return got == 0;
}

fn testPipeEpipe() bool {
    var fds: [2]u32 = undefined;
    if (pipeOut(&fds) != 0) return false;
    if (close(fds[0]) != 0) {
        _ = close(fds[1]);
        return false;
    }
    const got = write(fds[1], "x");
    _ = close(fds[1]);
    return got == abi.error_pipe;
}

fn testDup2Redirect() bool {
    const path = "/tmp/m23dup.txt";
    const payload = "dup2 redirect\n";

    const saved = dup(abi.stdout);
    if (saved < 0) return false;

    const fd = openZ(path, abi.open_write_only | abi.open_create | abi.open_truncate);
    if (fd < 3) {
        _ = close(@intCast(saved));
        return false;
    }
    if (dup2(@intCast(fd), abi.stdout) != abi.stdout) {
        _ = close(@intCast(fd));
        _ = close(@intCast(saved));
        return false;
    }
    _ = close(@intCast(fd));

    writeAll(payload);

    if (dup2(@intCast(saved), abi.stdout) != abi.stdout) return false;
    _ = close(@intCast(saved));

    return fileEquals(path, payload);
}

fn testPipeBlocking() bool {
    const path = "/tmp/m23big.txt";

    var fds: [2]u32 = undefined;
    if (pipeOut(&fds) != 0) return false;

    const saved_in = dup(abi.stdin);
    if (saved_in < 0) {
        _ = close(fds[0]);
        _ = close(fds[1]);
        return false;
    }
    if (dup2(fds[0], abi.stdin) != abi.stdin) {
        _ = close(@intCast(saved_in));
        _ = close(fds[0]);
        _ = close(fds[1]);
        return false;
    }

    const sh_argv = [_][*:0]const u8{ "sh", "-c", "cat > /tmp/m23big.txt" };
    const handle = spawnProcessMasked("/bin/sh", &sh_argv, 0b011);

    // Restore the shell-side stdin and drop our copy of the read end, so the
    // child is the only reader. EOF still propagates when we close the writer.
    _ = dup2(@intCast(saved_in), abi.stdin);
    _ = close(@intCast(saved_in));
    _ = close(fds[0]);

    if (handle < 0) {
        _ = close(fds[1]);
        return false;
    }

    var chunk: [m23_chunk]u8 = undefined;
    fillPattern(&chunk);
    var written: usize = 0;
    while (written < m23_total) : (written += m23_chunk) {
        if (write(fds[1], &chunk) != @as(i64, @intCast(chunk.len))) {
            _ = close(fds[1]);
            return false;
        }
    }
    _ = close(fds[1]);

    if (waitProcess(handle, 10_000) != 0) return false;
    return fileHasPattern(path, m23_total);
}

fn fillPattern(buffer: []u8) void {
    for (buffer, 0..) |*byte, index| byte.* = 'a' + @as(u8, @intCast(index % 26));
}

fn fileHasPattern(path: [*:0]const u8, expected_len: usize) bool {
    const fd = openZ(path, abi.open_read_only);
    if (fd < 0) return false;

    var expected: [m23_chunk]u8 = undefined;
    fillPattern(&expected);
    var actual: [m23_chunk]u8 = undefined;
    var total: usize = 0;

    while (total < expected_len) {
        const got = read(@intCast(fd), &actual);
        if (got != @as(i64, @intCast(actual.len))) {
            _ = close(@intCast(fd));
            return false;
        }
        if (!equal(&actual, &expected)) {
            _ = close(@intCast(fd));
            return false;
        }
        total += actual.len;
    }
    if (read(@intCast(fd), &actual) != 0) {
        _ = close(@intCast(fd));
        return false;
    }
    _ = close(@intCast(fd));
    return true;
}

fn testShellPipeline() bool {
    const pipeline_argv = [_][*:0]const u8{ "sh", "-c", "cat /etc/motd | cat > /tmp/m23pipe.txt" };
    const handle = spawnProcessMasked("/bin/sh", &pipeline_argv, 0b111);
    if (handle < 0) return false;
    if (waitProcess(handle, 10_000) != 0) return false;
    if (!fileEquals("/tmp/m23pipe.txt", "welcome to zig-kernel\n")) return false;

    const echo_argv = [_][*:0]const u8{ "sh", "-c", "echo hi | cat > /tmp/m23echo.txt" };
    const echo = spawnProcessMasked("/bin/sh", &echo_argv, 0b111);
    if (echo < 0) return false;
    if (waitProcess(echo, 10_000) != 0) return false;
    if (!fileEquals("/tmp/m23echo.txt", "hi\n")) return false;

    // Metacharacters must delimit words even without surrounding spaces.
    const tight_argv = [_][*:0]const u8{ "sh", "-c", "echo tight|cat>/tmp/m23tight.txt" };
    const tight = spawnProcessMasked("/bin/sh", &tight_argv, 0b111);
    if (tight < 0) return false;
    if (waitProcess(tight, 10_000) != 0) return false;
    return fileEquals("/tmp/m23tight.txt", "tight\n");
}

fn testShellRedirection() bool {
    const argv = [_][*:0]const u8{ "sh", "-c", "cat /etc/motd > /tmp/m23redir.txt" };
    const handle = spawnProcessMasked("/bin/sh", &argv, 0b111);
    if (handle < 0) return false;
    if (waitProcess(handle, 10_000) != 0) return false;
    if (!fileEquals("/tmp/m23redir.txt", "welcome to zig-kernel\n")) return false;

    // Input redirection on a pipeline's first stage uses a separate setup path.
    const input_argv = [_][*:0]const u8{ "sh", "-c", "cat < /etc/motd | cat > /tmp/m23in.txt" };
    const input = spawnProcessMasked("/bin/sh", &input_argv, 0b111);
    if (input < 0) return false;
    if (waitProcess(input, 10_000) != 0) return false;
    return fileEquals("/tmp/m23in.txt", "welcome to zig-kernel\n");
}

fn fileEquals(path: [*:0]const u8, expected: []const u8) bool {
    const fd = openZ(path, abi.open_read_only);
    if (fd < 0) return false;

    var buffer: [512]u8 = undefined;
    if (expected.len > buffer.len) {
        _ = close(@intCast(fd));
        return false;
    }

    var total: usize = 0;
    while (total < expected.len) {
        const want = @min(buffer.len, expected.len - total);
        const got = read(@intCast(fd), buffer[total..][0..want]);
        if (got <= 0) {
            _ = close(@intCast(fd));
            return false;
        }
        total += @intCast(got);
    }

    var extra: [1]u8 = undefined;
    const trailing = read(@intCast(fd), &extra);
    _ = close(@intCast(fd));
    if (trailing != 0) return false;
    return equal(buffer[0..expected.len], expected);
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

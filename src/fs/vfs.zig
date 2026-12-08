//! Minimal mount table and file API used by the kernel's filesystem backends.
//!
//! A backend resolves paths relative to its mount point and exposes read,
//! optional write, create/unlink, truncate, and directory-iteration hooks.
//! Files are stateless apart from a caller-owned offset, so `open` does not
//! allocate and a `File` value can be copied freely.
//!
//! Mount matching uses the longest matching prefix, so `/` (the writable RAM
//! root), `/fat` (the read-only FAT volume), and `/initramfs` (a tar archive)
//! can coexist. This is intentionally not a POSIX VFS: there are no inodes,
//! permissions, link counts, or concurrent mount updates.

const std = @import("std");

pub const max_mounts = 8;
pub const max_prefix = 32;

pub const Kind = enum(u8) { file, directory };

pub const Entry = struct {
    /// Backend-private identity for the file or directory.
    token: u64,
    size: u64,
    kind: Kind = .file,
};

/// One directory entry returned by `readdir`. `name` is written by the backend
/// into the caller's buffer; `name_len` is the number of valid bytes.
pub const DirEntry = struct {
    name_len: usize,
    kind: Kind,
};

pub const Backend = struct {
    context: *anyopaque,
    open_fn: *const fn (context: *anyopaque, path: []const u8) ?Entry,
    read_fn: *const fn (context: *anyopaque, entry: Entry, offset: u64, buffer: []u8) usize,
    /// Optional write path. Read-only backends leave this null; the file
    /// descriptor layer reports `EROFS` instead of silently dropping data.
    write_fn: ?*const fn (context: *anyopaque, entry: Entry, offset: u64, buffer: []const u8) usize = null,
    /// Optional creation path. Backends that cannot create files leave this
    /// null; `vfs.create` then fails and the syscall layer reports `EROFS`.
    create_fn: ?*const fn (context: *anyopaque, path: []const u8, kind: Kind) ?Entry = null,
    /// Optional removal path. Directories must be empty before removal.
    unlink_fn: ?*const fn (context: *anyopaque, path: []const u8) bool = null,
    /// Optional truncate-to-zero path used by `O_TRUNC`.
    truncate_fn: ?*const fn (context: *anyopaque, entry: Entry) bool = null,
    /// Optional directory iteration. `index` starts at zero; the backend writes
    /// the next entry name into `name` and returns its length and kind.
    readdir_fn: ?*const fn (context: *anyopaque, entry: Entry, index: u32, name: []u8) ?DirEntry = null,
};

pub const File = struct {
    backend: *const Backend,
    entry: Entry,
    offset: u64 = 0,

    pub fn read(self: *File, buffer: []u8) usize {
        if (self.entry.kind == .directory) return 0;
        if (self.offset >= self.entry.size or buffer.len == 0) return 0;
        const wanted: usize = @intCast(@min(@as(u64, buffer.len), self.entry.size - self.offset));
        const bytes = self.backend.read_fn(self.backend.context, self.entry, self.offset, buffer[0..wanted]);
        self.offset += bytes;
        return bytes;
    }

    /// Read the whole file. Returns null when the buffer is too small or the
    /// backend produced a short read.
    pub fn readAll(self: *File, buffer: []u8) ?usize {
        if (@as(u64, buffer.len) < self.entry.size) return null;
        const bytes = self.read(buffer[0..@intCast(self.entry.size)]);
        if (@as(u64, bytes) != self.entry.size) return null;
        return bytes;
    }

    /// True when the backend provides a write path.
    pub fn writable(self: *const File) bool {
        return self.backend.write_fn != null;
    }

    /// Write at the current offset. Read-only backends return zero bytes; the
    /// caller checks `writable` first so it can report a precise error.
    pub fn write(self: *File, buffer: []const u8) usize {
        const write_fn = self.backend.write_fn orelse return 0;
        if (self.entry.kind == .directory or buffer.len == 0) return 0;
        const bytes = write_fn(self.backend.context, self.entry, self.offset, buffer);
        self.offset += bytes;
        if (self.offset > self.entry.size) self.entry.size = self.offset;
        return bytes;
    }

    pub fn isDirectory(self: *const File) bool {
        return self.entry.kind == .directory;
    }

    /// Reset the file size to zero when the backend supports it.
    pub fn truncate(self: *File) bool {
        const truncate_fn = self.backend.truncate_fn orelse return false;
        if (self.entry.kind == .directory) return false;
        if (!truncate_fn(self.backend.context, self.entry)) return false;
        self.entry.size = 0;
        self.offset = 0;
        return true;
    }

    /// Read the `index`-th directory entry into `name`.
    pub fn readdir(self: *const File, index: u32, name: []u8) ?DirEntry {
        if (self.entry.kind != .directory) return null;
        const readdir_fn = self.backend.readdir_fn orelse return null;
        return readdir_fn(self.backend.context, self.entry, index, name);
    }
};

const Mount = struct {
    prefix: [max_prefix]u8 = @splat(0),
    prefix_len: usize = 0,
    backend: Backend = undefined,
    used: bool = false,
};

var mounts: [max_mounts]Mount = @splat(.{});
var mount_count: usize = 0;

pub fn reset() void {
    mounts = @splat(.{});
    mount_count = 0;
}

/// Mount `backend` at `prefix` (for example `/` or `/initramfs`). The prefix is
/// copied, so the caller's slice need not outlive the mount. Returns false when
/// the prefix is invalid or the table is full.
pub fn mount(prefix: []const u8, backend: Backend) bool {
    if (mount_count >= max_mounts) return false;
    if (prefix.len == 0 or prefix[0] != '/' or prefix.len > max_prefix) return false;

    // Normalise trailing separators, keeping the root prefix as "/".
    var length = prefix.len;
    while (length > 1 and prefix[length - 1] == '/') length -= 1;
    if (length == 0) return false;

    var entry = Mount{ .backend = backend, .used = true, .prefix_len = length };
    @memcpy(entry.prefix[0..length], prefix[0..length]);
    mounts[mount_count] = entry;
    mount_count += 1;
    return true;
}

pub fn count() usize {
    return mount_count;
}

pub const MountInfo = struct {
    prefix: []const u8,
};

/// Read-only view of a mount entry for diagnostics. The prefix slice points at
/// the mount table and remains valid while the mount exists.
pub fn mountAt(index: usize) ?MountInfo {
    if (index >= mount_count) return null;
    const mount_entry = &mounts[index];
    return .{ .prefix = mount_entry.prefix[0..mount_entry.prefix_len] };
}

pub fn open(path: []const u8) ?File {
    const resolved = resolve(path) orelse return null;
    return resolved.file;
}

pub fn exists(path: []const u8) bool {
    return open(path) != null;
}

/// Create a file or directory through the mount's backend. Returns the new
/// file on success, or null when the path is invalid or the backend is
/// read-only.
pub fn create(path: []const u8, kind: Kind) ?File {
    const routed = route(path) orelse return null;
    const create_fn = routed.backend.create_fn orelse return null;
    const entry = create_fn(routed.backend.context, routed.relative, kind) orelse return null;
    return .{ .backend = routed.backend, .entry = entry };
}

pub fn mkdir(path: []const u8) bool {
    const routed = route(path) orelse return false;
    const create_fn = routed.backend.create_fn orelse return false;
    _ = create_fn(routed.backend.context, routed.relative, .directory) orelse return false;
    return true;
}

pub fn unlink(path: []const u8) bool {
    const routed = route(path) orelse return false;
    const unlink_fn = routed.backend.unlink_fn orelse return false;
    return unlink_fn(routed.backend.context, routed.relative);
}

/// True when the mount that owns `path` can store file data.
pub fn writable(path: []const u8) bool {
    const routed = route(path) orelse return false;
    return routed.backend.write_fn != null;
}

/// True when the mount that owns `path` can create files or directories.
pub fn creatable(path: []const u8) bool {
    const routed = route(path) orelse return false;
    return routed.backend.create_fn != null;
}

/// True when the mount that owns `path` can remove entries.
pub fn removable(path: []const u8) bool {
    const routed = route(path) orelse return false;
    return routed.backend.unlink_fn != null;
}

const Resolved = struct {
    file: File,
};

const Route = struct {
    backend: *const Backend,
    /// Path relative to the mount point, without a leading separator.
    relative: []const u8,
};

fn resolve(path: []const u8) ?Resolved {
    const routed = route(path) orelse return null;
    const entry = routed.backend.open_fn(routed.backend.context, routed.relative) orelse return null;
    return .{ .file = .{ .backend = routed.backend, .entry = entry } };
}

fn route(path: []const u8) ?Route {
    if (path.len == 0 or path[0] != '/') return null;

    var best: ?*Mount = null;
    var best_length: usize = 0;
    for (mounts[0..mount_count]) |*candidate| {
        if (!candidate.used) continue;
        const prefix = candidate.prefix[0..candidate.prefix_len];
        if (!prefixMatches(path, prefix)) continue;
        if (best == null or prefix.len > best_length) {
            best = candidate;
            best_length = prefix.len;
        }
    }

    const chosen = best orelse return null;
    const relative = std.mem.trimStart(u8, path[chosen.prefix_len..], "/");
    return .{ .backend = &chosen.backend, .relative = relative };
}

fn prefixMatches(path: []const u8, prefix: []const u8) bool {
    if (prefix.len == 1 and prefix[0] == '/') return true;
    if (path.len < prefix.len) return false;
    if (!std.mem.eql(u8, path[0..prefix.len], prefix)) return false;
    return path.len == prefix.len or path[prefix.len] == '/';
}

test "longest prefix wins and file offsets advance" {
    reset();
    defer reset();

    var root = FakeBackend{ .contents = "root-file" };
    var nested = FakeBackend{ .contents = "nested-file" };
    try std.testing.expect(mount("/", root.backend()));
    try std.testing.expect(mount("/initramfs", nested.backend()));

    var root_file = open("/HELLO.TXT").?;
    try std.testing.expectEqualStrings("HELLO.TXT", root.last_path);
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 9), root_file.read(&buffer));
    try std.testing.expectEqualStrings("root-file", buffer[0..9]);
    try std.testing.expectEqual(@as(usize, 0), root_file.read(&buffer));

    var nested_file = open("/initramfs/HELLO.TXT").?;
    try std.testing.expectEqualStrings("HELLO.TXT", nested.last_path);
    const read = nested_file.readAll(&buffer).?;
    try std.testing.expectEqualStrings("nested-file", buffer[0..read]);

    try std.testing.expect(open("/initramfs/missing") == null);
    try std.testing.expect(open("relative") == null);
}

test "mount rejects invalid prefixes" {
    reset();
    defer reset();
    var backend = FakeBackend{ .contents = "x" };
    try std.testing.expect(!mount("", backend.backend()));
    try std.testing.expect(!mount("root", backend.backend()));
    try std.testing.expect(mount("/", backend.backend()));
    try std.testing.expect(mount("/a", backend.backend()));
    try std.testing.expectEqual(@as(usize, 2), count());
}

const FakeBackend = struct {
    contents: []const u8,
    last_path: []const u8 = "",

    fn backend(self: *FakeBackend) Backend {
        return .{
            .context = @ptrCast(self),
            .open_fn = openImpl,
            .read_fn = readImpl,
        };
    }

    fn openImpl(context: *anyopaque, path: []const u8) ?Entry {
        const self: *FakeBackend = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, path, "HELLO.TXT")) return null;
        self.last_path = path;
        return .{ .token = 0, .size = self.contents.len };
    }

    fn readImpl(context: *anyopaque, entry: Entry, offset: u64, buffer: []u8) usize {
        _ = entry;
        const self: *FakeBackend = @ptrCast(@alignCast(context));
        if (offset >= self.contents.len) return 0;
        const start: usize = @intCast(offset);
        const bytes = @min(buffer.len, self.contents.len - start);
        @memcpy(buffer[0..bytes], self.contents[start..][0..bytes]);
        return bytes;
    }
};

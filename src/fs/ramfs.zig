//! Writable in-memory filesystem used as the M22 root.
//!
//! The filesystem is a flat table of canonical absolute paths. Directories are
//! explicit nodes, but a child's parent is derived from its path; there are no
//! inode blocks, link counts, or persistent metadata. File contents live in
//! heap-allocated buffers that grow on demand up to `max_file_size`.
//!
//! The table is protected by one IRQ-safe lock. Every operation is bounded:
//! `max_nodes` entries, `max_name` bytes per component, `max_path` bytes per
//! path, and `max_file_size` bytes per file. Allocation failures surface as a
//! short write or a failed create rather than a panic.

const std = @import("std");
const heap = @import("../memory/heap.zig");
const sync = @import("../sync.zig");
const vfs = @import("vfs.zig");

pub const max_nodes = 64;
pub const max_name = 63;
pub const max_path = 128;
pub const max_file_size = 64 * 1024;

const Node = struct {
    used: bool = false,
    kind: vfs.Kind = .file,
    path: [max_path]u8 = @splat(0),
    path_len: usize = 0,
    data: ?[*]u8 = null,
    size: u64 = 0,
    capacity: usize = 0,
};

var nodes: [max_nodes]Node = @splat(.{});
var lock: sync.IrqSpinLock = .{};
var initialized = false;

fn resetLocked() void {
    for (&nodes) |*node| {
        if (node.data) |data| heap.free(data, node.capacity);
        node.* = .{};
    }

    var root: *Node = &nodes[0];
    root.used = true;
    root.kind = .directory;
    root.path[0] = '/';
    root.path_len = 1;
}

/// Drop every node and recreate the root directory. Safe to call more than once.
pub fn reset() void {
    const guard = lock.acquire();
    defer guard.release();
    resetLocked();
    initialized = true;
}

/// Create a file from a complete byte slice. Intended for the kernel to install
/// the embedded userland binaries and small configuration files at boot.
pub fn install(path: []const u8, bytes: []const u8) bool {
    const guard = lock.acquire();
    defer guard.release();
    if (!initialized) {
        resetLocked();
        initialized = true;
    }

    var buffer: [max_path]u8 = undefined;
    const canonical = normalize(path, &buffer) orelse return false;
    const index = findLocked(canonical) orelse blk: {
        const created = createLocked(canonical, .file) orelse return false;
        break :blk @as(usize, @intCast(created.token));
    };

    const node = &nodes[index];
    if (node.kind != .file) return false;
    node.size = 0;
    return writeLocked(node, 0, bytes) == bytes.len;
}

pub fn backend() vfs.Backend {
    return .{
        .context = @ptrCast(&nodes),
        .open_fn = openImpl,
        .read_fn = readImpl,
        .write_fn = writeImpl,
        .create_fn = createImpl,
        .unlink_fn = unlinkImpl,
        .truncate_fn = truncateImpl,
        .readdir_fn = readdirImpl,
    };
}

fn openImpl(context: *anyopaque, path: []const u8) ?vfs.Entry {
    _ = context;
    const guard = lock.acquire();
    defer guard.release();
    if (!initialized) return null;

    var buffer: [max_path]u8 = undefined;
    const canonical = normalize(path, &buffer) orelse return null;
    const index = findLocked(canonical) orelse return null;
    const node = &nodes[index];
    return .{ .token = index, .size = node.size, .kind = node.kind };
}

fn readImpl(context: *anyopaque, entry: vfs.Entry, offset: u64, buffer: []u8) usize {
    _ = context;
    const guard = lock.acquire();
    defer guard.release();
    if (!initialized or entry.token >= nodes.len) return 0;

    const node = &nodes[@intCast(entry.token)];
    if (!node.used or node.kind != .file or node.data == null) return 0;
    if (offset >= node.size) return 0;

    const start: usize = @intCast(offset);
    const wanted: usize = @intCast(@min(@as(u64, buffer.len), node.size - offset));
    const data = node.data.?;
    @memcpy(buffer[0..wanted], data[start..][0..wanted]);
    return wanted;
}

fn writeImpl(context: *anyopaque, entry: vfs.Entry, offset: u64, buffer: []const u8) usize {
    _ = context;
    const guard = lock.acquire();
    defer guard.release();
    if (!initialized or entry.token >= nodes.len) return 0;

    const node = &nodes[@intCast(entry.token)];
    if (!node.used or node.kind != .file) return 0;
    return writeLocked(node, offset, buffer);
}

fn writeLocked(node: *Node, offset: u64, buffer: []const u8) usize {
    if (offset >= max_file_size or buffer.len == 0) return 0;
    const wanted: usize = @intCast(@min(@as(u64, buffer.len), max_file_size - offset));
    const start: usize = @intCast(offset);
    const end: usize = start + wanted;

    if (end > node.capacity) {
        var new_capacity = @max(node.capacity, 256);
        while (new_capacity < end) {
            new_capacity = @min(new_capacity * 2, max_file_size);
            if (new_capacity == end) break;
            if (new_capacity == max_file_size) break;
        }
        const fresh = heap.alloc(new_capacity, 8) orelse return 0;
        @memset(fresh[0..new_capacity], 0);
        if (node.data) |old| {
            const used: usize = @intCast(node.size);
            @memcpy(fresh[0..used], old[0..used]);
            heap.free(old, node.capacity);
        }
        node.data = fresh;
        node.capacity = new_capacity;
    }

    const data = node.data orelse return 0;
    if (offset > node.size) {
        const gap_start: usize = @intCast(node.size);
        @memset(data[gap_start..@intCast(offset)], 0);
    }
    @memcpy(data[start..end], buffer[0..wanted]);
    if (end > node.size) node.size = end;
    return wanted;
}

fn createImpl(context: *anyopaque, path: []const u8, kind: vfs.Kind) ?vfs.Entry {
    _ = context;
    const guard = lock.acquire();
    defer guard.release();
    if (!initialized) {
        resetLocked();
        initialized = true;
    }

    var buffer: [max_path]u8 = undefined;
    const canonical = normalize(path, &buffer) orelse return null;
    if (std.mem.eql(u8, canonical, "/")) return null;
    return createLocked(canonical, kind);
}

fn createLocked(canonical: []const u8, kind: vfs.Kind) ?vfs.Entry {
    if (findLocked(canonical) != null) return null;

    const parent = parentPath(canonical);
    const parent_index = findLocked(parent) orelse return null;
    if (nodes[parent_index].kind != .directory) return null;

    const name = baseName(canonical);
    if (name.len == 0 or name.len > max_name) return null;

    for (&nodes, 0..) |*node, index| {
        if (node.used) continue;
        node.* = .{};
        node.used = true;
        node.kind = kind;
        @memcpy(node.path[0..canonical.len], canonical);
        node.path_len = canonical.len;
        return .{ .token = index, .size = 0, .kind = kind };
    }
    return null;
}

fn unlinkImpl(context: *anyopaque, path: []const u8) bool {
    _ = context;
    const guard = lock.acquire();
    defer guard.release();
    if (!initialized) return false;

    var buffer: [max_path]u8 = undefined;
    const canonical = normalize(path, &buffer) orelse return false;
    if (std.mem.eql(u8, canonical, "/")) return false;

    const index = findLocked(canonical) orelse return false;
    if (nodes[index].kind == .directory) {
        for (&nodes) |*node| {
            if (!node.used) continue;
            const child_path = node.path[0..node.path_len];
            if (std.mem.eql(u8, child_path, canonical)) continue;
            if (std.mem.eql(u8, parentPath(child_path), canonical)) return false;
        }
    }

    if (nodes[index].data) |data| heap.free(data, nodes[index].capacity);
    nodes[index] = .{};
    return true;
}

fn truncateImpl(context: *anyopaque, entry: vfs.Entry) bool {
    _ = context;
    const guard = lock.acquire();
    defer guard.release();
    if (!initialized or entry.token >= nodes.len) return false;
    const node = &nodes[@intCast(entry.token)];
    if (!node.used or node.kind != .file) return false;
    node.size = 0;
    return true;
}

fn readdirImpl(context: *anyopaque, entry: vfs.Entry, index: u32, name: []u8) ?vfs.DirEntry {
    _ = context;
    const guard = lock.acquire();
    defer guard.release();
    if (!initialized or entry.token >= nodes.len) return null;

    const directory = &nodes[@intCast(entry.token)];
    if (!directory.used or directory.kind != .directory) return null;
    const dir_path = directory.path[0..directory.path_len];

    var seen: u32 = 0;
    for (&nodes) |*node| {
        if (!node.used) continue;
        const child_path = node.path[0..node.path_len];
        if (std.mem.eql(u8, child_path, dir_path)) continue;
        if (!std.mem.eql(u8, parentPath(child_path), dir_path)) continue;
        if (seen != index) {
            seen += 1;
            continue;
        }

        const child_name = baseName(child_path);
        if (child_name.len > name.len) return null;
        @memcpy(name[0..child_name.len], child_name);
        return .{ .name_len = child_name.len, .kind = node.kind };
    }
    return null;
}

fn findLocked(path: []const u8) ?usize {
    for (&nodes, 0..) |*node, index| {
        if (!node.used) continue;
        if (std.mem.eql(u8, node.path[0..node.path_len], path)) return index;
    }
    return null;
}

fn parentPath(path: []const u8) []const u8 {
    if (path.len <= 1) return "/";
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "/";
    if (slash == 0) return "/";
    return path[0..slash];
}

fn baseName(path: []const u8) []const u8 {
    if (path.len <= 1) return "";
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

/// Accept `""` or `/...` and produce one canonical absolute path. Empty
/// components, `.`/`..`, trailing slashes, and overlong paths are rejected.
fn normalize(path: []const u8, out: *[max_path]u8) ?[]const u8 {
    if (path.len == 0) {
        out[0] = '/';
        return out[0..1];
    }

    const relative = std.mem.trimStart(u8, path, "/");
    if (relative.len == 0) {
        out[0] = '/';
        return out[0..1];
    }
    if (relative[relative.len - 1] == '/') return null;
    if (relative.len + 1 > max_path) return null;

    var it = std.mem.splitScalar(u8, relative, '/');
    while (it.next()) |component| {
        if (component.len == 0 or component.len > max_name) return null;
        if (std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return null;
    }

    out[0] = '/';
    @memcpy(out[1 .. relative.len + 1], relative);
    return out[0 .. relative.len + 1];
}

test "normalize accepts root and rejects traversal" {
    var buffer: [max_path]u8 = undefined;
    try std.testing.expectEqualStrings("/", normalize("", &buffer).?);
    try std.testing.expectEqualStrings("/", normalize("/", &buffer).?);
    try std.testing.expectEqualStrings("/bin/ls", normalize("/bin/ls", &buffer).?);
    try std.testing.expectEqualStrings("/bin/ls", normalize("bin/ls", &buffer).?);
    try std.testing.expect(normalize("/bin//ls", &buffer) == null);
    try std.testing.expect(normalize("/bin/../etc", &buffer) == null);
    try std.testing.expect(normalize("/bin/", &buffer) == null);
}

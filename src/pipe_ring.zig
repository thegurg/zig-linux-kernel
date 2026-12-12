//! Bounded byte ring shared by pipes and host tests.
//!
//! The ring is pure data: no locks, no allocation, and no kernel imports. The
//! kernel pipe layer wraps it with an IRQ-safe lock and reader/writer counts.
//! `write` and `read` copy as much as fits and return the byte count, so a
//! caller can decide between short transfers and retry loops.

pub const capacity: usize = 4096;

pub const Ring = struct {
    buffer: [capacity]u8 = undefined,
    head: usize = 0,
    len: usize = 0,

    pub fn reset(self: *Ring) void {
        self.head = 0;
        self.len = 0;
    }

    pub fn used(self: *const Ring) usize {
        return self.len;
    }

    pub fn free(self: *const Ring) usize {
        return capacity - self.len;
    }

    /// Copy at most `bytes.len` bytes into the free space at the tail.
    pub fn write(self: *Ring, bytes: []const u8) usize {
        const count = @min(bytes.len, self.free());
        var index: usize = 0;
        while (index < count) : (index += 1) {
            self.buffer[(self.head + self.len + index) % capacity] = bytes[index];
        }
        self.len += count;
        return count;
    }

    /// Copy at most `out.len` bytes from the head and advance past them.
    pub fn read(self: *Ring, out: []u8) usize {
        const count = @min(out.len, self.len);
        var index: usize = 0;
        while (index < count) : (index += 1) {
            out[index] = self.buffer[(self.head + index) % capacity];
        }
        self.head = (self.head + count) % capacity;
        self.len -= count;
        return count;
    }
};

test "ring reports empty and full" {
    const std = @import("std");
    var ring = Ring{};
    try std.testing.expectEqual(@as(usize, 0), ring.used());
    try std.testing.expectEqual(capacity, ring.free());

    var byte: [1]u8 = .{0xaa};
    const fill = capacity;
    var index: usize = 0;
    while (index < fill) : (index += 1) {
        byte[0] = @intCast(index & 0xff);
        try std.testing.expectEqual(@as(usize, 1), ring.write(&byte));
    }
    try std.testing.expectEqual(capacity, ring.used());
    try std.testing.expectEqual(@as(usize, 0), ring.free());
    try std.testing.expectEqual(@as(usize, 0), ring.write("x"));

    var out: [capacity]u8 = undefined;
    var consumed: usize = 0;
    while (consumed < capacity) {
        const got = ring.read(out[consumed..]);
        try std.testing.expect(got > 0);
        consumed += got;
    }
    for (out, 0..) |value, position| {
        try std.testing.expectEqual(@as(u8, @intCast(position & 0xff)), value);
    }
}

test "ring preserves order across wrap" {
    const std = @import("std");
    var ring = Ring{};
    var input: [256]u8 = undefined;
    for (&input, 0..) |*value, index| value.* = @intCast(index & 0xff);

    try std.testing.expectEqual(@as(usize, 100), ring.write(input[0..100]));
    var out: [100]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 100), ring.read(&out));
    try std.testing.expectEqualSlices(u8, input[0..100], &out);

    // Fill past the old head so the ring wraps.
    try std.testing.expectEqual(@as(usize, 200), ring.write(input[0..200]));
    var wrapped: [200]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 200), ring.read(&wrapped));
    try std.testing.expectEqualSlices(u8, input[0..200], &wrapped);
}

test "ring zero-length operations are no-ops" {
    const std = @import("std");
    var ring = Ring{};
    try std.testing.expectEqual(@as(usize, 0), ring.write(""));
    var out: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), ring.read(&out));
    try std.testing.expectEqual(@as(usize, 0), ring.used());
}

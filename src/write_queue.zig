const std = @import("std");
const Queue = @This();

bytes: std.ArrayList(u8) = .empty,
offset: usize = 0,

pub fn deinit(q: *Queue, gpa: std.mem.Allocator) void {
    q.bytes.deinit(gpa);
}

pub fn unsent(q: *const Queue) []const u8 {
    return q.bytes.items[q.offset..];
}

pub fn append(q: *Queue, gpa: std.mem.Allocator, parts: []const []const u8, limit: usize) !void {
    const room = limit -| q.unsent().len;
    var len: usize = 0;
    for (parts) |part| {
        if (part.len > room - len) return error.QueueFull;
        len += part.len;
    }
    try q.bytes.ensureUnusedCapacity(gpa, len);
    for (parts) |part| q.bytes.appendSliceAssumeCapacity(part);
}

pub fn consume(q: *Queue, n: usize) void {
    q.offset += n;
    const rest = q.unsent();
    if (rest.len == 0) {
        q.bytes.clearRetainingCapacity();
    } else if (q.offset >= 4096 and q.offset >= rest.len) {
        q.bytes.replaceRangeAssumeCapacity(0, q.offset, &.{});
    } else return;
    q.offset = 0;
}

test "partial writes free queue space and preserve byte order across compaction and reuse" {
    var q: Queue = .{};
    const gpa = std.testing.allocator;
    defer q.deinit(gpa);
    try q.append(gpa, &.{ &@as([4096]u8, @splat('a')), "bc" }, 4098);
    q.consume(1);
    try q.append(gpa, &.{"d"}, 4098);
    q.consume(4095);
    try std.testing.expectEqualStrings("bcd", q.unsent());
    q.consume(3);
    try q.append(gpa, &.{"new"}, 4098);
    try std.testing.expectEqualStrings("new", q.unsent());
}

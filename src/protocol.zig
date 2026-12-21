//! Client-server messages. A frame is a little-endian u32 length, a u8 tag,
//! and a payload. The length counts the tag and the payload.
//!
//! The handshake is frozen across all protocol versions, so that any client
//! and any server can at least report a mismatch: the frame header, the
//! `hello` tag with `version: u16` as its first field, and the `detach` tag
//! with its reason payload, including `version_mismatch`. Everything else
//! may change with `version`.

const std = @import("std");

/// `protocol_skew` is nonzero only in the e2e step's skewed build.
pub const version: u16 = 5 + @import("build_options").protocol_skew;
/// Wyhash of `sample`'s encoding.
const encoding_hash: u64 = 0x3d309d2bead60eee;

/// A frame larger than this is a protocol error, not a big message.
pub const max_frame_len: u32 = 16 * 1024 * 1024;
pub const header_len = 5;

/// Values are never reused, so that an old peer cannot mistake a new
/// message for another one. 4 was `kill`.
pub const Tag = enum(u8) {
    hello = 1,
    resize = 2,
    detach = 3,
    list = 5,
    stats = 6,
    text = 7,
    reload_config = 8,
    panes = 9,
    send_text = 10,
    send_key = 11,
    capture = 12,
    new_workspace = 13,
    new_tab = 14,
    split = 15,
    kill_pane = 16,
    ok = 17,
    failure = 18,
    _,
};

/// How the reason of a server's detach for a hello of another version
/// starts. Frozen with the handshake.
pub const version_mismatch = "detached: version mismatch";

pub const Size = struct { cols: u16, rows: u16 };

/// Sent with the client's outer terminal attached as `SCM_RIGHTS`.
pub const Hello = struct { version: u16, size: Size, cwd: []const u8 };

pub const Send = struct { pane: u32, data: []const u8 };
pub const Create = struct {
    target: u32 = 0,
    focus: bool = false,
    down: bool = false,
    name: []const u8 = "",
    cwd: []const u8 = "",
    /// NUL-terminated arguments, including argv[0]. Empty starts a shell.
    argv: []const u8 = "",
};

pub const Request = union(enum) {
    panes,
    send_text: Send,
    send_key: Send,
    capture: struct { pane: u32, lines: u32 = 0 },
    new_workspace: Create,
    new_tab: Create,
    split: Create,
    kill_pane: u32,

    fn payloadLen(r: Request) usize {
        return switch (r) {
            .panes => 0,
            .send_text, .send_key => |v| 4 + v.data.len,
            .capture => 8,
            .new_workspace, .new_tab, .split => |v| 7 + v.name.len + v.cwd.len + v.argv.len,
            .kill_pane => 4,
        };
    }

    fn write(r: Request, w: *std.Io.Writer) !void {
        switch (r) {
            .panes => {},
            .send_text, .send_key => |v| {
                try w.writeInt(u32, v.pane, .little);
                try w.writeAll(v.data);
            },
            .capture => |v| {
                try w.writeInt(u32, v.pane, .little);
                try w.writeInt(u32, v.lines, .little);
            },
            .new_workspace, .new_tab, .split => |v| {
                try w.writeInt(u32, v.target, .little);
                try w.writeByte(@as(u8, @intFromBool(v.focus)) | (@as(u8, @intFromBool(v.down)) << 1));
                try w.writeAll(v.name);
                try w.writeByte(0);
                try w.writeAll(v.cwd);
                try w.writeByte(0);
                try w.writeAll(v.argv);
            },
            .kill_pane => |id| try w.writeInt(u32, id, .little),
        }
    }

    fn parsePayload(tag: Tag, b: []const u8) DecodeError!Request {
        if (tag == .panes) return if (b.len == 0) .panes else error.Malformed;
        if (b.len < 4) return error.Malformed;
        const id = std.mem.readInt(u32, b[0..4], .little);
        return switch (tag) {
            .send_text => .{ .send_text = .{ .pane = id, .data = b[4..] } },
            .send_key => .{ .send_key = .{ .pane = id, .data = b[4..] } },
            .capture => if (b.len == 8) .{ .capture = .{ .pane = id, .lines = std.mem.readInt(u32, b[4..8], .little) } } else error.Malformed,
            .kill_pane => if (b.len == 4) .{ .kill_pane = id } else error.Malformed,
            inline .new_workspace, .new_tab, .split => |kind| blk: {
                if (b.len < 7 or b[4] > 3 or (kind != .split and b[4] > 1)) return error.Malformed;
                var fields = std.mem.splitScalar(u8, b[5..], 0);
                const name = fields.first();
                const cwd = fields.next() orelse return error.Malformed;
                if (fields.index == null or (kind == .split and name.len != 0)) return error.Malformed;
                if (cwd.len != 0 and cwd[0] != '/') return error.Malformed;
                const argv = fields.rest();
                if (argv.len > 0 and (argv[0] == 0 or argv[argv.len - 1] != 0)) return error.Malformed;
                break :blk @unionInit(Request, @tagName(kind), .{
                    .target = id,
                    .focus = b[4] & 1 != 0,
                    .down = b[4] & 2 != 0,
                    .name = name,
                    .cwd = cwd,
                    .argv = argv,
                });
            },
            else => unreachable,
        };
    }
};

pub const FailureCode = enum(u8) { operational = 1, invalid = 2 };

pub const Message = union(enum) {
    hello: Hello,
    resize: Size,
    /// From the server: it has let go of the outer terminal, and why.
    /// From the client: asks the server to let go, for that reason.
    detach: []const u8,
    /// Asks for the session as text, answered with `text` and a close.
    list,
    /// Asks for the server's debug counters, answered like `list`.
    stats,
    reload_config,
    text: []const u8,
    control: struct { version: u16, request: Request },
    ok: []const u8,
    failure: struct { code: FailureCode, message: []const u8 },
};

pub fn encode(w: *std.Io.Writer, msg: Message) std.Io.Writer.Error!void {
    const payload_len: usize = switch (msg) {
        .hello => |h| 6 + h.cwd.len,
        .detach, .text, .ok => |b| b.len,
        .failure => |f| 1 + f.message.len,
        .control => |c| 2 + c.request.payloadLen(),
        .resize => 4,
        .list, .stats, .reload_config => 0,
    };
    try w.writeInt(u32, @intCast(1 + payload_len), .little);
    try w.writeByte(@backingInt(@as(Tag, switch (msg) {
        .hello => .hello,
        .resize => .resize,
        .detach => .detach,
        .list => .list,
        .stats => .stats,
        .reload_config => .reload_config,
        .text => .text,
        .ok => .ok,
        .failure => .failure,
        .control => |c| switch (c.request) {
            inline else => |_, tag| @field(Tag, @tagName(tag)),
        },
    })));
    switch (msg) {
        .hello => |h| {
            try w.writeInt(u16, h.version, .little);
            try writeSize(w, h.size);
            try w.writeAll(h.cwd);
        },
        .detach, .text, .ok => |b| try w.writeAll(b),
        .failure => |f| {
            try w.writeByte(@backingInt(f.code));
            try w.writeAll(f.message);
        },
        .control => |c| {
            try w.writeInt(u16, c.version, .little);
            try c.request.write(w);
        },
        .resize => |s| try writeSize(w, s),
        .list, .stats, .reload_config => {},
    }
}

pub fn append(gpa: std.mem.Allocator, list: *std.ArrayList(u8), msg: Message) std.mem.Allocator.Error!void {
    var aw: std.Io.Writer.Allocating = .fromArrayList(gpa, list);
    defer list.* = aw.toArrayList();
    encode(&aw.writer, msg) catch return error.OutOfMemory;
}

fn writeSize(w: *std.Io.Writer, s: Size) std.Io.Writer.Error!void {
    try w.writeInt(u16, s.cols, .little);
    try w.writeInt(u16, s.rows, .little);
}

pub const DecodeError = error{ FrameTooLarge, EmptyFrame, UnknownTag, Malformed };

/// Returns the total length of the frame at the start of `bytes`, or null
/// when its header is incomplete.
pub fn frameLen(bytes: []const u8) DecodeError!?usize {
    if (bytes.len < 4) return null;
    const len = std.mem.readInt(u32, bytes[0..4], .little);
    if (len == 0) return error.EmptyFrame;
    if (len > max_frame_len) return error.FrameTooLarge;
    return 4 + @as(usize, len);
}

/// Parses one complete frame. Payload slices point into `frame`.
pub fn parse(frame: []const u8) DecodeError!Message {
    const body = frame[4..];
    const payload = body[1..];
    const tag: Tag = @fromBackingInt(body[0]);
    return switch (tag) {
        .hello => blk: {
            if (payload.len < 6) return error.Malformed;
            break :blk .{ .hello = .{
                .version = std.mem.readInt(u16, payload[0..2], .little),
                .size = readSize(payload[2..6]),
                .cwd = payload[6..],
            } };
        },
        .resize => blk: {
            if (payload.len != 4) return error.Malformed;
            break :blk .{ .resize = readSize(payload[0..4]) };
        },
        .detach => .{ .detach = payload },
        .list => .list,
        .stats => .stats,
        .reload_config => .reload_config,
        .text => .{ .text = payload },
        .ok => .{ .ok = payload },
        .failure => if (payload.len < 2 or (payload[0] != 1 and payload[0] != 2)) error.Malformed else .{
            .failure = .{ .code = @fromBackingInt(payload[0]), .message = payload[1..] },
        },
        .panes, .send_text, .send_key, .capture, .new_workspace, .new_tab, .split, .kill_pane => if (payload.len < 2) error.Malformed else .{
            .control = .{ .version = std.mem.readInt(u16, payload[0..2], .little), .request = try Request.parsePayload(tag, payload[2..]) },
        },
        _ => error.UnknownTag,
    };
}

fn readSize(b: *const [4]u8) Size {
    return .{
        .cols = std.mem.readInt(u16, b[0..2], .little),
        .rows = std.mem.readInt(u16, b[2..4], .little),
    };
}

/// Reassembles frames from a byte stream that may split them anywhere.
pub const Decoder = struct {
    buf: std.ArrayList(u8) = .empty,
    start: usize = 0,

    pub fn deinit(self: *Decoder, gpa: std.mem.Allocator) void {
        self.buf.deinit(gpa);
    }

    /// Invalidates every message returned by `next` so far.
    pub fn feed(self: *Decoder, gpa: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error!void {
        if (self.start > 0) {
            const rest = self.buf.items[self.start..];
            std.mem.copyForwards(u8, self.buf.items[0..rest.len], rest);
            self.buf.items.len = rest.len;
            self.start = 0;
        }
        try self.buf.appendSlice(gpa, bytes);
    }

    pub fn next(self: *Decoder) DecodeError!?Message {
        const rest = self.buf.items[self.start..];
        const len = try frameLen(rest) orelse return null;
        if (rest.len < len) return null;
        self.start += len;
        return try parse(rest[0..len]);
    }
};

const testing = std.testing;

fn encodeAll(gpa: std.mem.Allocator, msgs: []const Message) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    for (msgs) |m| try append(gpa, &list, m);
    return list.toOwnedSlice(gpa);
}

fn expectMessage(expected: Message, actual: Message) !void {
    try testing.expectEqualDeep(expected, actual);
}

/// Literal versions pin the encoding independently of the running version.
const sample = [_]Message{
    .{ .hello = .{ .version = 0x0102, .size = .{ .cols = 80, .rows = 24 }, .cwd = "/home/u/src" } },
    .{ .resize = .{ .cols = 90, .rows = 30 } },
    .{ .detach = "attached elsewhere" },
    .list,
    .stats,
    .reload_config,
    .{ .text = "main\n  1 sh\n" },
    .{ .detach = "" },
    .{ .control = .{ .version = 5, .request = .panes } },
    .{ .control = .{ .version = 5, .request = .{ .send_text = .{ .pane = 7, .data = "a\x00b\n" } } } },
    .{ .control = .{ .version = 5, .request = .{ .send_key = .{ .pane = 7, .data = "ctrl+a" } } } },
    .{ .control = .{ .version = 5, .request = .{ .capture = .{ .pane = 7, .lines = 1025 } } } },
    .{ .control = .{ .version = 5, .request = .{ .new_workspace = .{ .name = "docs", .cwd = "/tmp" } } } },
    .{ .control = .{ .version = 5, .request = .{ .new_tab = .{ .target = 1, .argv = "echo\x00\x00" } } } },
    .{ .control = .{ .version = 5, .request = .{ .split = .{ .target = 3, .down = true, .focus = true } } } },
    .{ .control = .{ .version = 5, .request = .{ .kill_pane = 8 } } },
    .{ .ok = "" },
    .{ .ok = "9\n" },
    .{ .failure = .{ .code = .operational, .message = "PaneNotFound" } },
};

test "the sample has every message type" {
    inline for (@typeInfo(Request).@"union".field_names) |name| {
        for (sample) |m| {
            if (m == .control and std.mem.eql(u8, @tagName(m.control.request), name)) break;
        } else return error.RequestMissingFromSample;
    }
    inline for (@typeInfo(Message).@"union".field_names) |name| {
        for (sample) |m| {
            if (std.mem.eql(u8, @tagName(m), name)) break;
        } else {
            std.debug.print("add a {s} message to the sample\n", .{name});
            return error.MessageMissingFromSample;
        }
    }
}

test "the encoding matches the protocol version" {
    const bytes = try encodeAll(testing.allocator, &sample);
    defer testing.allocator.free(bytes);
    const hash = std.hash.Wyhash.hash(0, bytes);
    if (hash != encoding_hash) {
        std.debug.print("the message encoding changed: bump protocol.version (now {d}) and set encoding_hash to 0x{x:0>16}\n", .{ version, hash });
        return error.EncodingChangedWithoutVersionBump;
    }
}

test "every message survives a round trip fed one byte at a time" {
    const bytes = try encodeAll(testing.allocator, &sample);
    defer testing.allocator.free(bytes);
    var d: Decoder = .{};
    defer d.deinit(testing.allocator);
    var got: usize = 0;
    for (bytes) |b| {
        try d.feed(testing.allocator, &.{b});
        while (try d.next()) |m| : (got += 1) try expectMessage(sample[got], m);
    }
    try testing.expectEqual(sample.len, got);
}

test "several frames in one feed decode in order" {
    const bytes = try encodeAll(testing.allocator, &sample);
    defer testing.allocator.free(bytes);
    var d: Decoder = .{};
    defer d.deinit(testing.allocator);
    try d.feed(testing.allocator, bytes);
    for (sample) |want| try expectMessage(want, (try d.next()).?);
    try testing.expectEqual(null, try d.next());
}

test "wire format is length, tag, payload" {
    const bytes = try encodeAll(testing.allocator, &.{.{ .resize = .{ .cols = 0x0102, .rows = 3 } }});
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, &.{ 5, 0, 0, 0, @backingInt(Tag.resize), 2, 1, 3, 0 }, bytes);
}

test "oversized, empty, unknown, and short frames are errors" {
    try testing.expectError(error.FrameTooLarge, frameLen(&.{ 0xff, 0xff, 0xff, 0xff }));
    try testing.expectError(error.Malformed, parse(&.{ 2, 0, 0, 0, @backingInt(Tag.panes), 5 }));
    try testing.expectError(error.Malformed, parse(&.{ 3, 0, 0, 0, @backingInt(Tag.failure), 0, 'x' }));
    try testing.expectError(error.Malformed, Request.parsePayload(.capture, &.{ 1, 0, 0, 0 }));
    try testing.expectError(error.Malformed, Request.parsePayload(.split, &.{ 1, 0, 0, 0, 0, 0, 0, 'x' }));
    try testing.expectError(error.EmptyFrame, frameLen(&.{ 0, 0, 0, 0 }));
    try testing.expectError(error.UnknownTag, parse(&.{ 1, 0, 0, 0, 4 }));
    try testing.expectError(error.UnknownTag, parse(&.{ 1, 0, 0, 0, 99 }));
    try testing.expectError(error.Malformed, parse(&.{ 3, 0, 0, 0, @backingInt(Tag.resize), 1, 2 }));
    try testing.expectError(error.Malformed, parse(&.{ 2, 0, 0, 0, @backingInt(Tag.hello), 1 }));
}

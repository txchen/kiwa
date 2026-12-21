const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const paths = @import("paths.zig");
const cli = @import("cli.zig");
const client = @import("client.zig");
const server = @import("server.zig");
const config = @import("config.zig");
const prefix = @import("prefix.zig");
const sys = @import("sys.zig");

pub const std_options: std.Options = .{
    // ghostty-vt warns about every unknown sequence; keep server.log for real errors.
    .log_level = if (builtin.mode == .debug) .debug else .err,
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = (try init.minimal.args.toSlice(arena))[1..];
    const action = cli.parse(arena, args) catch |e| {
        const status: u8 = switch (e) {
            error.MissingTarget, error.NoCurrentDirectory, error.ReadFailed, error.OutOfMemory => 1,
            else => 2,
        };
        try sys.writeAll(2, try arena.print("kiwa: {t}; see kiwa --help\n", .{e}));
        return status;
    };
    if (action == .help) {
        try sys.writeAll(1, action.help);
        return 0;
    }
    if (action == .config) {
        const op = action.config;
        if (op == .guide) {
            try sys.writeAll(1, config.guide);
            return 0;
        }
        const name = try config.path(arena, init.environ_map);
        if (op == .path) {
            try sys.writeAll(1, name);
            try sys.writeAll(1, "\n");
            return 0;
        }
        var line: usize = 0;
        const cfg = config.load(init.gpa, init.io, name, &line) catch |e| {
            return fail(try arena.print("{s}:{d}: {t}\n", .{ name, line, e }));
        };
        if (op == .check) {
            try sys.writeAll(1, "Configuration valid (missing file uses built-in defaults).\n");
            return 0;
        }
        var list: prefix.HelpList = .{};
        list.build(&cfg.keys);
        for (list.rows[0..list.len]) |row| {
            try sys.writeAll(1, try arena.print("{s} = {s}\n", .{ row.keys, row.text }));
        }
        return 0;
    }

    if (action == .remote) return client.remote(init.gpa, init.environ_map, action.remote);
    if (action == .version) {
        try sys.writeAll(1, "kiwa " ++ build_options.version ++ " (ghostty " ++ build_options.ghostty_commit ++ ")\n");
        return 0;
    }
    const resolved = paths.resolve(arena, .fromMap(init.environ_map)) catch |e| switch (e) {
        error.NoHome => return fail("kiwa: set HOME or KIWA_STATE_DIR\n"),
        error.RelativePath => return fail("kiwa: HOME, KIWA_SOCKET, and KIWA_STATE_DIR must be absolute paths\n"),
        else => return e,
    };
    if (action == .control) return client.control(init.gpa, resolved, action.control) catch |e| {
        try sys.writeAll(2, try arena.print("kiwa: control request failed ({t}); check server version\n", .{e}));
        return 1;
    };
    if (action == .attach) {
        const name = try config.path(arena, init.environ_map);
        config.ensure(init.gpa, init.io, name) catch |e| return fail(try arena.print("kiwa: creating {s}: {t}\n", .{ name, e }));
        var line: usize = 0;
        _ = config.load(init.gpa, init.io, name, &line) catch |e| return fail(try arena.print("{s}:{d}: {t}\n", .{ name, line, e }));
        return client.attach(init.gpa, init.environ_map, resolved);
    }
    return switch (action) {
        .server => server.run(init.gpa, init.io, init.environ_map, resolved),
        .kill_server => client.killServer(resolved),
        .print => |message| client.print(init.gpa, resolved, message),
        else => unreachable,
    };
}

fn fail(message: []const u8) u8 {
    sys.writeAll(2, message) catch {};
    return 2;
}

test {
    _ = @import("cli.zig");
    _ = @import("config.zig");
    _ = @import("paths.zig");
    _ = @import("sys.zig");
    _ = @import("protocol.zig");
    _ = @import("client.zig");
    _ = @import("sgr.zig");
    _ = @import("input.zig");
    _ = @import("prefix.zig");
    _ = @import("encode.zig");
    _ = @import("frame.zig");
    _ = @import("chrome.zig");
    _ = @import("menu.zig");
    _ = @import("hit.zig");
    _ = @import("mouse.zig");
    _ = @import("diff.zig");
    _ = @import("out_buffer.zig");
    _ = @import("layout.zig");
    _ = @import("session.zig");
    _ = @import("pane.zig");
    _ = @import("agent.zig");
    _ = @import("copy.zig");
    _ = @import("text_field.zig");
    _ = @import("dialog.zig");
    _ = @import("names.zig");
    _ = @import("git.zig");
    _ = @import("persist.zig");
    _ = @import("session_file.zig");
}

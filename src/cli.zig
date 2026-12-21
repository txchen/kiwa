const std = @import("std");
const input = @import("input.zig");
const prefix = @import("prefix.zig");
const protocol = @import("protocol.zig");
const sys = @import("sys.zig");

const Command = enum { panes, @"send-text", @"send-key", capture, @"new-workspace", @"new-tab", split, @"kill-pane", ls, @"kill-server", @"reload-config", config };
const Args = []const [:0]const u8;

const common =
    \\Control commands use the running server, attached or detached; they never start one.
    \\KIWA_SOCKET selects its absolute socket path (also KIWA inside panes). Children
    \\get KIWA_PANE, KIWA_TAB and KIWA_WORKSPACE. Pass IDs explicitly; there is no
    \\implicit target. IDs are positive decimals valid only for this server lifetime.
    \\Exit: 0 success, 1 unavailable/mismatch/missing target/operation failed,
    \\2 invalid syntax, argument, key or configuration.
    \\
;

fn syntax(comptime cmd: Command) []const u8 {
    return switch (cmd) {
        .panes => "kiwa panes",
        .@"send-text" => "kiwa send-text PANE [--] TEXT\nkiwa send-text PANE --stdin",
        .@"send-key" => "kiwa send-key PANE KEY",
        .capture => "kiwa capture PANE [-n LINES]",
        .@"new-workspace" => "kiwa new-workspace [-n NAME] [-c DIR] [--focus] [-- COMMAND [ARG...]]",
        .@"new-tab" => "kiwa new-tab WORKSPACE [-n NAME] [-c DIR] [--focus] [-- COMMAND [ARG...]]",
        .split => "kiwa split PANE right|down [-c DIR] [--focus] [-- COMMAND [ARG...]]",
        .@"kill-pane" => "kiwa kill-pane PANE",
        .ls => "kiwa ls",
        .@"kill-server" => "kiwa kill-server",
        .@"reload-config" => "kiwa reload-config",
        .config => "kiwa config path|guide|check|bindings",
    };
}

const creation =
    \\Print only the new pane ID. Preserve focus and zoom unless --focus selects
    \\the new pane (also unzooms on split). -c DIR is relative to the caller or
    \\absolute. Start a shell, or after -- execute argv directly with server PATH
    \\and environment. For shell syntax use -- sh -c '...'.
    \\
;

fn detail(comptime cmd: Command) []const u8 {
    return switch (cmd) {
        .panes =>
        \\One NDJSON object per pane in workspace, tab and layout order:
        \\workspace_id, tab_id, pane_id: numbers; workspace, tab: display strings;
        \\active: boolean (in active workspace and tab); focused: boolean (session focus);
        \\cwd, program, app: string|null; OSC 7501 state: idle|working|done|blocked|err|null,
        \\kind: permission|question|auth|null. Unknown metadata is null.
        \\Examples: kiwa panes | jq 'select(.focused).pane_id'; ssh host kiwa panes
        \\
        ,
        .@"send-text" =>
        \\Paste one literal argument (use -- before option-like text) or all stdin,
        \\including trailing newlines. Limit 8 MiB. Empty input does nothing. Uses the
        \\pane's paste sanitization and bracketed paste mode. No Enter is appended;
        \\newlines can execute commands without bracketed paste. Silent on success.
        \\Example: kiwa send-text 3 'git status' && kiwa send-key 3 enter
        \\Remote: printf %s hello | ssh host kiwa send-text 3 --stdin
        \\
        ,
        .@"send-key" =>
        \\Send one key directly, bypassing Kiwa bindings. Silent on success. Optional
        \\ctrl+, alt+, shift+ (each once), then one printable ASCII character (uppercase
        \\implies shift; spell + as plus and space as space) or a lowercase key name:
        \\enter escape tab backspace insert delete home end page_up page_down
        \\arrow_left arrow_right arrow_up arrow_down f1..f25 caps_lock scroll_lock
        \\num_lock print_screen pause or numpad_ followed by 0..9, decimal, divide,
        \\multiply, subtract, add, enter, equal, separator, left, right, up, down,
        \\page_up, page_down, home, end, insert, delete or begin. Modifier keys use
        \\shift_, control_, alt_ or meta_ plus left or right. Encoding depends on pane
        \\keyboard mode; keys producing no bytes fail. Example: kiwa send-key 3 ctrl+c
        \\
        ,
        .capture =>
        \\Print the current viewport as plain UTF-8, trimming row padding. -n LINES
        \\takes the last positive number of physical rows including available scrollback
        \\instead, without scrolling. Output must fit one frame (<16 MiB).
        \\Example: ssh host kiwa capture 3 -n 100
        \\
        ,
        .@"new-workspace" => "Default directory: caller's cwd. -n fixes the workspace name.\n" ++ creation ++ "Example: kiwa new-workspace -n project -c ./project\n",
        .@"new-tab" => "Default directory: workspace root. -n fixes the tab name.\n" ++ creation ++ "Example: kiwa new-tab \"$KIWA_WORKSPACE\" -n logs -- tail -f app.log\n",
        .split => "Place a pane right of or below PANE. Default directory: PANE's cwd.\n" ++ creation ++ "Example: kiwa split \"$KIWA_PANE\" down --focus\n",
        .@"kill-pane" => "Hang up PANE without confirmation. Empty tabs and workspaces close; the last\npane stops the server. Silent on success. Example: kiwa kill-pane 3\n",
        .ls => "List workspaces and tabs for humans. Use kiwa panes for IDs. Example: ssh host kiwa ls\n",
        .@"kill-server" => "Stop the server and its programs. The next attach restores layout, not processes.\nExample: kiwa kill-server && kiwa\n",
        .@"reload-config" => "Apply the server's config without restarting panes. Scrollback limits apply to new panes.\nExample: kiwa config check && kiwa reload-config\n",
        .config => "Local only: print the file path, read the guide, validate the file (missing means\ndefaults), or list effective key bindings. Example: kiwa config check\n",
    };
}

const usage = blk: {
    var result: []const u8 = "kiwa                       Start or attach locally\nkiwa --remote HOST         Attach over SSH\nkiwa --version             Print Kiwa and Ghostty versions\nkiwa --help | kiwa COMMAND --help\n\n";
    for (std.enums.values(Command)) |cmd| result = result ++ syntax(cmd) ++ "\n";
    break :blk result ++ "\nDiscover IDs with kiwa panes (NDJSON); ls is for humans. Creation prints a\npane ID and keeps focus unless --focus is given. send-text uses the pane's\nbracketed paste mode without adding Enter. See kiwa send-key --help for keys.\nExample: ssh host kiwa panes; ssh host kiwa capture 3 -n 50\n\n" ++ common;
};

const ConfigOp = enum { path, guide, check, bindings };
pub const Action = union(enum) {
    help: []const u8,
    version,
    config: ConfigOp,
    remote: [:0]const u8,
    attach,
    server,
    kill_server,
    print: protocol.Message,
    control: protocol.Request,
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn help(arg: []const u8) bool {
    return eq(arg, "--help") or eq(arg, "-h");
}

fn positive(raw: []const u8) !u32 {
    for (raw) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidNumber;
    const n = std.fmt.parseInt(u32, raw, 10) catch return error.InvalidNumber;
    return if (n > 0) n else error.InvalidNumber;
}

fn target(args: Args) !u32 {
    if (args.len == 0 or args[0].len == 0) return error.MissingTarget;
    if (eq(args[0], "-n") or eq(args[0], "-c") or std.mem.startsWith(u8, args[0], "--")) return error.MissingTarget;
    return positive(args[0]);
}

pub fn parse(arena: std.mem.Allocator, args: Args) !Action {
    if (args.len == 0) return .attach;
    if (args.len == 1 and help(args[0])) return .{ .help = usage };
    const cmd = std.meta.stringToEnum(Command, args[0]) orelse {
        if (args.len == 2 and eq(args[0], "--remote")) {
            if (args[1].len == 0 or args[1][0] == '-') return error.InvalidDestination;
            return .{ .remote = args[1] };
        }
        if (args.len == 1) {
            if (eq(args[0], "--version")) return .version;
            if (eq(args[0], "__stats")) return .{ .print = .stats };
            if (eq(args[0], "__server")) return .server;
        }
        return error.InvalidCommand;
    };
    const rest = args[1..];
    if (rest.len == 1 and help(rest[0])) return .{ .help = switch (cmd) {
        inline else => |c| comptime syntax(c) ++ "\n\n" ++ detail(c) ++ "\n" ++ common,
    } };
    const request: protocol.Request = switch (cmd) {
        .ls => return if (rest.len == 0) .{ .print = .list } else error.InvalidArguments,
        .@"reload-config" => return if (rest.len == 0) .{ .print = .reload_config } else error.InvalidArguments,
        .@"kill-server" => return if (rest.len == 0) .kill_server else error.InvalidArguments,
        .config => {
            if (rest.len != 1) return error.InvalidArguments;
            return .{ .config = std.meta.stringToEnum(ConfigOp, rest[0]) orelse return error.InvalidArguments };
        },
        .panes => if (rest.len == 0) .panes else return error.InvalidArguments,
        .@"new-workspace", .@"new-tab", .split => try create(arena, cmd, rest),
        .@"kill-pane" => blk: {
            const pane = try target(rest);
            if (rest.len != 1) return error.InvalidArguments;
            break :blk .{ .kill_pane = pane };
        },
        .capture => blk: {
            const pane = try target(rest);
            const n = if (rest.len == 1) 0 else if (rest.len == 3 and eq(rest[1], "-n")) try positive(rest[2]) else return error.InvalidArguments;
            break :blk .{ .capture = .{ .pane = pane, .lines = n } };
        },
        .@"send-key" => blk: {
            const pane = try target(rest);
            if (rest.len != 2) return error.InvalidArguments;
            _ = try prefix.parseTrigger(rest[1]);
            break :blk .{ .send_key = .{ .pane = pane, .data = rest[1] } };
        },
        .@"send-text" => blk: {
            const pane = try target(rest);
            const data = if (rest.len == 3 and eq(rest[1], "--"))
                rest[2]
            else if (rest.len == 2 and eq(rest[1], "--stdin"))
                try stdin(arena)
            else if (rest.len == 2 and !std.mem.startsWith(u8, rest[1], "--"))
                rest[1]
            else
                return error.InvalidArguments;
            if (data.len > input.default_paste_limit) return error.PasteTooLarge;
            break :blk .{ .send_text = .{ .pane = pane, .data = data } };
        },
    };
    return .{ .control = request };
}

fn stdin(arena: std.mem.Allocator) ![]const u8 {
    var data: std.ArrayList(u8) = .empty;
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = sys.read(0, &buf) catch return error.ReadFailed;
        if (n == 0) return data.items;
        if (data.items.len + n > input.default_paste_limit) return error.PasteTooLarge;
        try data.appendSlice(arena, buf[0..n]);
    }
}

fn create(arena: std.mem.Allocator, cmd: Command, args: Args) !protocol.Request {
    var v: protocol.Create = .{};
    var i: usize = 0;
    if (cmd != .@"new-workspace") {
        v.target = try target(args);
        i += 1;
    }
    if (cmd == .split) {
        if (i == args.len) return error.InvalidDirection;
        v.down = eq(args[i], "down");
        if (!v.down and !eq(args[i], "right")) return error.InvalidDirection;
        i += 1;
    }
    while (i < args.len) : (i += 1) {
        const flag = args[i];
        if (eq(flag, "--")) {
            i += 1;
            if (i == args.len or args[i].len == 0) return error.MissingCommand;
            var argv: std.ArrayList(u8) = .empty;
            for (args[i..]) |arg| try argv.appendSlice(arena, arg[0 .. arg.len + 1]);
            v.argv = argv.items;
            break;
        } else if (eq(flag, "--focus") and !v.focus) {
            v.focus = true;
        } else {
            i += 1;
            if (i == args.len or args[i].len == 0) return error.InvalidArguments;
            if (eq(flag, "-n") and cmd != .split and v.name.len == 0) {
                if (!std.unicode.utf8ValidateSlice(args[i])) return error.InvalidName;
                v.name = args[i];
            } else if (eq(flag, "-c") and v.cwd.len == 0) {
                v.cwd = args[i];
            } else return error.InvalidArguments;
        }
    }
    if (v.cwd.len == 0 and cmd == .@"new-workspace") v.cwd = ".";
    if (v.cwd.len != 0) {
        var buf: [sys.PATH_MAX]u8 = undefined;
        const base = if (std.fs.path.isAbsolute(v.cwd)) "" else std.mem.sliceTo(std.c.getcwd(&buf, buf.len) orelse return error.NoCurrentDirectory, 0);
        v.cwd = try std.fs.path.resolve(arena, &.{ base, v.cwd });
    }
    return switch (cmd) {
        .@"new-workspace" => .{ .new_workspace = v },
        .@"new-tab" => .{ .new_tab = v },
        .split => .{ .split = v },
        else => unreachable,
    };
}

test "all commands have local help; IDs and options fail closed" {
    const t = std.testing;
    for (std.enums.values(Command)) |cmd| {
        const a = try parse(t.allocator, &.{ @tagName(cmd), "--help" });
        try t.expect(std.mem.startsWith(u8, a.help, "kiwa "));
    }
    try t.expectError(error.MissingTarget, parse(t.allocator, &.{"capture"}));
    try t.expectError(error.MissingTarget, parse(t.allocator, &.{ "capture", "-n", "1" }));
    try t.expectError(error.InvalidKey, parse(t.allocator, &.{ "send-key", "3", "ctrl+nope" }));
    for ([_][:0]const u8{ "0", "-1", "+1", "1_2", "4294967296" }) |n| {
        try t.expectError(error.InvalidNumber, parse(t.allocator, &.{ "capture", "3", "-n", n }));
        try t.expectError(error.InvalidNumber, parse(t.allocator, &.{ "kill-pane", n }));
    }
    try t.expectError(error.InvalidArguments, parse(t.allocator, &.{ "split", "3", "right", "-n", "x" }));
    try t.expectError(error.MissingCommand, parse(t.allocator, &.{ "new-tab", "1", "--" }));
}

test "creation normalizes -c relative to the CLI caller" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try std.process.currentPathAlloc(std.testing.io, a);
    const parent = (try parse(a, &.{ "new-workspace", "-c", ".." })).control.new_workspace;
    try std.testing.expectEqualStrings(std.fs.path.dirname(cwd) orelse "/", parent.cwd);
    const child = (try parse(a, &.{ "new-tab", "1", "-c", "./project/" })).control.new_tab;
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ cwd, "project" }), child.cwd);
}

test "option terminators preserve literal text and every exec argument" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = (try parse(arena.allocator(), &.{ "send-text", "3", "--", "--stdin" })).control.send_text;
    try std.testing.expectEqualStrings("--stdin", text.data);
    const v = (try parse(arena.allocator(), &.{ "new-tab", "4", "-c", ".", "--focus", "--", "echo", "", "--help", "a b" })).control.new_tab;
    try std.testing.expect(v.focus and v.target == 4 and std.fs.path.isAbsolute(v.cwd));
    try std.testing.expectEqualStrings("echo\x00\x00--help\x00a b\x00", v.argv);
}

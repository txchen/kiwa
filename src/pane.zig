const std = @import("std");
const vt = @import("ghostty-vt");
const sys = @import("sys.zig");
const protocol = @import("protocol.zig");
const input = @import("input.zig");
const encode = @import("encode.zig");
const frame = @import("frame.zig");
const PaneId = @import("layout.zig").PaneId;
const agent = @import("agent.zig");
const names = @import("names.zig");

const Handler = vt.TerminalStream.Handler;

pub const scrollback_lines = 50_000;

/// Bytes read from the PTY per wake before the loop serves other fds.
const read_budget = 256 * 1024;

/// The largest clipboard write forwarded to the outer terminal, in base64
/// bytes. It stays well under the client's output buffer, so one write
/// never forces a redraw.
pub const clipboard_limit = 512 * 1024;

pub const Pane = struct {
    copy: ?@import("copy.zig").State = null,
    gpa: std.mem.Allocator,
    id: PaneId,
    fd: sys.fd_t,
    pid: sys.pid_t,
    terminal: vt.Terminal,
    /// Persistent, so escape sequences split across reads still parse.
    stream: vt.TerminalStream,
    render: vt.RenderState = .empty,
    /// The rows of `render` when the client's frame last drew them.
    drawn_rows: frame.DrawnRows = .{},
    /// Input and terminal replies the PTY has not accepted yet.
    pending: @import("write_queue.zig") = .{},
    /// Reserve the closing bracket even if a later paste chunk is rejected.
    paste_open: bool = false,
    /// What the poller watches the PTY for. Null once the PTY hung up.
    events: ?sys.Interest = null,
    /// Set when output rang the bell; `drain` reports and clears it.
    rang: bool = false,
    /// A hash of the last OSC 7 report, to tell a new directory from a
    /// shell repeating the old one at every prompt.
    pwd_hash: u64 = 0,
    /// Set when an OSC 7 report named a new directory; `drain` reports and clears it.
    moved: bool = false,
    /// Whether the pane has been on screen. Output from a restored pane
    /// that was never viewed, such as its new shell's first prompt, does
    /// not mark its workspace.
    shown: bool = false,
    start_dir: []u8,
    /// The shell's process name, read at its first output, to tell it from
    /// a program that later replaced it with `exec`. Read then rather than
    /// taken from `$SHELL`, because a shell such as macOS's `/bin/sh` runs
    /// another one under its own name.
    shell_name: Comm = undefined,
    shell_name_len: ?usize = null,
    is_shell: bool,
    wrote: bool = false,
    /// The OSC 52 sequence for the program's last clipboard write, waiting
    /// to go to the outer terminal; empty when there is none.
    clipboard: std.ArrayList(u8) = .empty,
    /// The program's root OSC 7501 record; null when there is none.
    agent: ?agent.Agent = null,
    /// Set when `agent` changed what the sidebar shows; `drain` reports and clears it.
    agent_changed: bool = false,
    /// Rate-limits the check for an orphaned `agent`, which output marks.
    agent_check: names.Limiter = .{},

    pub const SpawnOptions = struct {
        id: PaneId,
        scrollback: u32 = scrollback_lines,
        size: protocol.Size,
        program: union(enum) {
            shell: [:0]const u8,
            argv: [:null]const ?[*:0]const u8,
        },
        path: []const u8,
        child_umask: std.c.mode_t,
        cwd: [:0]const u8,
        env: [:null]const ?[*:0]const u8,
    };

    pub fn spawn(gpa: std.mem.Allocator, io: std.Io, opts: SpawnOptions) !*Pane {
        const p = try gpa.create(Pane);
        errdefer gpa.destroy(p);
        p.* = .{
            .gpa = gpa,
            .id = opts.id,
            .fd = -1,
            .pid = -1,
            .is_shell = opts.program == .shell,
            .terminal = try .init(io, gpa, .{
                .cols = opts.size.cols,
                .rows = opts.size.rows,
                .max_scrollback_bytes = null,
                .max_scrollback_lines = opts.scrollback,
            }),
            .stream = undefined,
            .start_dir = &.{},
        };
        errdefer p.terminal.deinit(gpa);
        p.start_dir = try gpa.dupe(u8, opts.cwd);
        errdefer gpa.free(p.start_dir);

        var handler: Handler = .init(&p.terminal);
        handler.effects.write_pty = &writePty;
        handler.effects.device_attributes = &deviceAttributes;
        handler.effects.bell = &bell;
        handler.effects.clipboard_write = &clipboardWrite;
        handler.effects.pwd_changed = &pwdChanged;
        handler.effects.program_status = &programStatus;
        handler.effects.semantic_prompt = &semanticPrompt;
        p.stream = .init(.{ .allocator = gpa, .handler = handler });
        errdefer p.stream.deinit();

        const status = try sys.pipe();
        defer sys.close(status[0]);
        var master: c_int = -1;
        const ws: sys.Winsize = .{ .col = opts.size.cols, .row = opts.size.rows, .xpixel = 0, .ypixel = 0 };
        const pid = sys.forkpty(&master, null, null, &ws);
        if (pid < 0) {
            sys.close(status[1]);
            return error.ForkPtyFailed;
        }
        if (pid == 0) {
            sys.close(status[0]);
            sys.resetChildSignals();
            _ = sys.umask(opts.child_umask);
            if (std.c.chdir(opts.cwd) != 0) {
                sys.writeAll(status[1], "d") catch {};
            } else {
                switch (opts.program) {
                    .shell => |shell| {
                        _ = std.c.execve(shell, &.{ shell.ptr, null }, opts.env);
                        _ = std.c.execve("/bin/sh", &.{ "/bin/sh", null }, opts.env);
                    },
                    .argv => |argv| execCommand(argv, opts.env, opts.path),
                }
                sys.writeAll(status[1], "e") catch {};
            }
            sys._exit(127);
        }
        sys.close(status[1]);
        errdefer sys.close(master);
        // Successful exec closes the pipe, even for a program that immediately exits.
        var failure: [1]u8 = undefined;
        if (try sys.read(status[0], &failure) != 0)
            return if (failure[0] == 'd') error.ChangeDirectoryFailed else error.ExecFailed;
        p.fd = master;
        p.pid = pid;
        try sys.setCloexec(master, true);
        try sys.setNonblocking(master);
        return p;
    }

    // Search after chdir so relative PATH entries work. execvp can silently
    // invoke a shell for an executable without a recognized format.
    fn execCommand(argv: [:null]const ?[*:0]const u8, env: [:null]const ?[*:0]const u8, path: []const u8) void {
        const name = std.mem.sliceTo(argv[0].?, 0);
        if (std.mem.indexOfScalar(u8, name, '/') != null) {
            _ = std.c.execve(name, argv, env);
            return;
        }
        var dirs = std.mem.splitScalar(u8, path, ':');
        var buf: [sys.PATH_MAX]u8 = undefined;
        while (dirs.next()) |dir| {
            const file = std.mem.printSentinel(&buf, "{s}/{s}", .{ if (dir.len == 0) "." else dir, name }, 0) catch continue;
            switch (std.c.errno(std.c.execve(file, argv, env))) {
                .NOENT, .NOTDIR, .ACCES => continue,
                else => return,
            }
        }
    }

    pub fn destroy(self: *Pane) void {
        self.endCopy();
        sys.close(self.fd);
        self.pending.deinit(self.gpa);
        self.clipboard.deinit(self.gpa);
        self.render.deinit(self.gpa);
        self.drawn_rows.deinit(self.gpa);
        self.stream.deinit();
        self.terminal.deinit(self.gpa);
        self.gpa.free(self.start_dir);
        self.gpa.destroy(self);
    }

    pub const Drain = struct { bytes: usize, closed: bool, bell: bool, moved: bool, agent_changed: bool };

    /// Reads and parses PTY output up to the per-wake budget.
    pub fn drain(self: *Pane) Drain {
        var buf: [64 * 1024]u8 = undefined;
        var total: usize = 0;
        const closed = while (total < read_budget) {
            const n = sys.read(self.fd, &buf) catch |e| break e != error.WouldBlock;
            if (n == 0) break true;
            self.stream.nextSlice(buf[0..n]);
            total += n;
        } else false;
        if (total > 0 and !self.wrote) {
            self.wrote = true;
            if (self.is_shell) {
                if (sys.processName(self.pid, &self.shell_name)) |name| self.shell_name_len = name.len;
            }
        }
        defer {
            self.rang = false;
            self.moved = false;
            self.agent_changed = false;
        }
        return .{ .bytes = total, .closed = closed, .bell = self.rang, .moved = self.moved, .agent_changed = self.agent_changed };
    }

    fn setAgent(self: *Pane, next: ?agent.Agent) void {
        if (!agent.looksSame(self.agent, next)) self.agent_changed = true;
        self.agent = next;
    }

    /// Drops the record when the program that reported it has left the
    /// foreground. Returns whether it did.
    pub fn dropOrphanedAgent(self: *Pane) bool {
        const a = self.agent orelse return false;
        if (!a.orphaned(self.foregroundGroup())) return false;
        self.agent = null;
        return true;
    }

    /// The directory the shell last reported with OSC 7, or else the
    /// child's current directory, read once now. Null when neither is known.
    pub fn cwd(self: *const Pane, buf: *[sys.PATH_MAX]u8) ?[]const u8 {
        if (self.terminal.getPwd()) |url| if (pwdPath(url, buf)) |path| return path;
        return sys.processCwd(self.pid, buf) orelse if (!self.wrote) self.start_dir else null;
    }

    /// The PTY's foreground process group; null when it cannot be read.
    pub fn foregroundGroup(self: *const Pane) ?sys.pid_t {
        return sys.foregroundGroup(self.fd);
    }

    /// The command of the PTY's foreground process group, such as `vim`
    /// or the shell's own name. Null when it cannot be read.
    pub fn foreground(self: *const Pane, buf: *Comm) ?[]const u8 {
        return sys.processName(self.foregroundGroup() orelse return null, buf);
    }

    /// The command in the foreground when it is not the shell: what
    /// closing the pane would interrupt. Null when the shell is in front.
    pub fn busy(self: *const Pane, buf: *Comm) ?[]const u8 {
        if (!self.is_shell) return self.foreground(buf) orelse "a program";
        const pgrp = self.foregroundGroup() orelse return null;
        const name = sys.processName(pgrp, buf) orelse return if (pgrp == self.pid) null else "a program";
        if (pgrp == self.pid) {
            const shell = self.shell_name[0 .. self.shell_name_len orelse return null];
            if (isShell(name, shell)) return null;
        }
        return name;
    }

    /// Above the largest paste, so that one paste still goes through whole.
    pub const pending_limit = input.default_paste_limit + 1024 * 1024;

    /// Hangs up the child's process group.
    pub fn hangup(self: *const Pane) void {
        _ = std.c.kill(-self.pid, .HUP);
    }

    fn queueLimit(paste_open: bool) usize {
        return if (paste_open) pending_limit - input.paste_end.len else pending_limit;
    }

    pub fn write(self: *Pane, bytes: []const u8) !void {
        try self.pending.append(self.gpa, &.{bytes}, queueLimit(self.paste_open));
        try self.flushPending();
    }

    pub fn send(self: *Pane, ev: input.Event) !void {
        var buf: [128]u8 = undefined;
        var parts = try encode.event(&buf, &self.terminal, ev);
        if (ev == .key and parts[1].len == 0) return error.UnencodableKey;
        const open = if (ev == .paste)
            !ev.paste.last and (self.paste_open or parts[0].len != 0)
        else
            self.paste_open;
        if (ev == .paste and !ev.paste.first and ev.paste.last) {
            parts[2] = if (self.paste_open) input.paste_end else "";
        }
        try self.pending.append(self.gpa, &parts, queueLimit(open));
        self.paste_open = open;
        try self.flushPending();
    }

    pub fn cancelPaste(self: *Pane) !void {
        if (!self.paste_open) return;
        self.paste_open = false;
        try self.write(input.paste_end);
    }

    /// Whether the program enabled mouse reporting.
    pub fn tracksMouse(self: *const Pane) bool {
        return self.terminal.flags.mouse_event != .none;
    }

    /// Encodes a mouse report at pane-local cell (`x`, `y`) for the
    /// program's mouse modes and writes it without blocking.
    pub fn sendMouse(self: *Pane, ev: input.Mouse, x: i32, y: i32) !void {
        var buf: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try encode.mouse(&w, &self.terminal, ev, x, y);
        try self.write(w.buffered());
    }

    pub const Scrolled = struct { back: usize, history: usize };

    /// How far the viewport is scrolled back into a scrollback of `history`
    /// lines; null while it follows the live screen.
    pub fn scrolled(self: *Pane) ?Scrolled {
        const pages = &self.terminal.screens.active.pages;
        if (pages.viewport == .active) return null;
        const bar = pages.scrollbar();
        return .{ .back = bar.total - bar.offset - bar.len, .history = bar.total - bar.len };
    }

    /// Scrolls the viewport `lines` into the scrollback, or back toward
    /// the live screen when negative.
    pub fn scrollBack(self: *Pane, lines: isize) void {
        self.terminal.scrollViewport(.{ .delta = -lines });
    }

    /// Returns the viewport to the live screen. Returns whether it moved.
    pub fn followLive(self: *Pane) bool {
        if (self.terminal.screens.active.pages.viewport == .active) return false;
        self.terminal.scrollViewport(.bottom);
        return true;
    }

    /// Selects from viewport cell `from` to `to`, both inclusive. The
    /// screen tracks the ends, so the selection stays on its text while
    /// output arrives and the viewport scrolls.
    pub fn select(self: *Pane, from: vt.Coordinate, to: vt.Coordinate) !void {
        const screen = self.terminal.screens.active;
        const start = screen.pages.pin(.{ .viewport = from }) orelse return;
        const end = screen.pages.pin(.{ .viewport = to }) orelse return;
        try screen.select(.init(start, end, false));
    }

    /// Moves the selection's moving end to viewport cell `to`.
    pub fn extendSelection(self: *Pane, to: vt.Coordinate) !void {
        const screen = self.terminal.screens.active;
        const sel = screen.selection orelse return;
        const end = screen.pages.pin(.{ .viewport = to }) orelse return;
        try screen.select(.init(sel.start(), end, false));
    }

    /// Clears the selection on either screen. Returns whether there was one.
    pub fn clearSelection(self: *Pane) bool {
        var any = false;
        for ([_]vt.ScreenSet.Key{ .primary, .alternate }) |key| {
            const screen = self.terminal.screens.get(key) orelse continue;
            any = any or screen.selection != null;
            screen.clearSelection();
        }
        return any;
    }

    /// The selected text with soft wraps joined and trailing blanks
    /// trimmed. Null when nothing is selected.
    pub fn selectionText(self: *Pane, gpa: std.mem.Allocator) !?[:0]const u8 {
        const screen = self.terminal.screens.active;
        const sel = screen.selection orelse return null;
        return try screen.selectionString(gpa, .{ .sel = sel, .trim = true });
    }

    /// Zero selects the viewport. A positive count ends at the live bottom.
    pub fn capture(self: *const Pane, w: *std.Io.Writer, lines: u32) !void {
        const screen = self.terminal.screens.active;
        const pages = &screen.pages;
        const bottom = pages.getBottomRight(if (lines == 0) .viewport else .active).?;
        var row = if (lines == 0) pages.getTopLeft(.viewport) else bottom.up(lines - 1) orelse pages.getTopLeft(.screen);
        // Format physical rows directly: resolving a selection per row walks the page list.
        while (true) {
            var formatter: vt.formatter.PageFormatter = .init(row.node.page(), .{ .emit = .plain });
            formatter.start_y = row.y;
            formatter.end_y = row.y;
            try formatter.format(w);
            try w.writeByte('\n');
            if (w.end >= protocol.max_frame_len) return error.FrameTooLarge;
            if (row.node == bottom.node and row.y == bottom.y) break;
            row = row.down(1).?;
        }
    }

    pub fn endCopy(self: *Pane) void {
        if (self.copy) |*c| c.deinit(&self.terminal);
        self.copy = null;
    }

    pub fn flushPending(self: *Pane) !void {
        while (self.pending.unsent().len > 0) {
            const n = sys.write(self.fd, self.pending.unsent()) catch |e| switch (e) {
                error.WouldBlock => return,
                else => return e,
            };
            self.pending.consume(n);
        }
    }

    pub fn resize(self: *Pane, size: protocol.Size) !void {
        if (size.cols == self.terminal.cols and size.rows == self.terminal.rows) return;
        try self.stream.handler.resize(.{ .cols = size.cols, .rows = size.rows });
        try sys.setWinsize(self.fd, size.cols, size.rows);
    }
};

/// Holds a process's command name: at most 15 bytes on Linux and 32 on macOS.
pub const Comm = [64]u8;

/// The pane whose stream owns `h`. Panes are allocated with their own
/// alignment, which can exceed what the `stream` field alone guarantees.
fn paneOf(h: *Handler) *Pane {
    const stream: *vt.TerminalStream = @fieldParentPtr("handler", h);
    return @alignCast(@fieldParentPtr("stream", stream));
}

fn writePty(h: *Handler, data: []const u8) void {
    const p = paneOf(h);
    p.write(data) catch |e| std.log.err("pane reply dropped: {t}", .{e});
}

fn deviceAttributes(_: *Handler) vt.device_attributes.Attributes {
    return .{};
}

fn bell(h: *Handler) void {
    const p = paneOf(h);
    p.rang = true;
}

fn pwdChanged(h: *Handler) void {
    const p = paneOf(h);
    const hash = std.hash.Wyhash.hash(0, p.terminal.getPwd() orelse "");
    if (hash == p.pwd_hash) return;
    p.pwd_hash = hash;
    p.moved = true;
}

fn programStatus(h: *Handler, r: agent.Report) void {
    const p = paneOf(h);
    p.setAgent(agent.afterReport(p.agent, r, p.foregroundGroup()));
}

fn semanticPrompt(h: *Handler, event: Handler.SemanticPrompt) void {
    if (event.kind != .prompt_start) return;
    const p = paneOf(h);
    p.setAgent(agent.afterPrompt(p.agent));
}

/// Keeps the program's clipboard write as OSC 52 for the outer terminal.
/// Only text is forwarded; reads stay refused because no read effect is set.
fn clipboardWrite(h: *Handler, w: vt.clipboard.Write) void {
    const p = paneOf(h);
    // No contents clears the clipboard, which OSC 52 says with an empty payload.
    const data: []const u8 = if (w.contents.len == 0) "" else for (w.contents) |c| {
        if (vt.clipboard.isTextMime(c.mime)) break c.data;
    } else return w.reply(.unsupported);
    if (std.base64.standard.Encoder.calcSize(data.len) > clipboard_limit) {
        std.log.err("dropped a {d}-byte clipboard write; the limit is {d} bytes of base64", .{ data.len, clipboard_limit });
        return w.reply(.io_error);
    }
    const target: u8 = switch (w.location) {
        .selection => 's',
        .primary => 'p',
        else => 'c',
    };
    p.clipboard.clearRetainingCapacity();
    appendOsc52(p.gpa, &p.clipboard, target, data) catch {
        std.log.err("dropped a clipboard write: out of memory", .{});
        return w.reply(.io_error);
    };
    w.reply(.{ .success = .{} });
}

/// Appends an OSC 52 write of `data` to clipboard `target` (`c`, `s`, or `p`).
pub fn appendOsc52(gpa: std.mem.Allocator, out: *std.ArrayList(u8), target: u8, data: []const u8) !void {
    const b64 = std.base64.standard.Encoder;
    const head = [_]u8{ 0x1b, ']', '5', '2', ';', target, ';' };
    const tail = "\x1b\\";
    const len = b64.calcSize(data.len);
    try out.ensureUnusedCapacity(gpa, head.len + len + tail.len);
    out.appendSliceAssumeCapacity(&head);
    _ = b64.encode(out.unusedCapacitySlice()[0..len], data);
    out.items.len += len;
    out.appendSliceAssumeCapacity(tail);
}

/// Whether process name `name` is shell `shell`. The kernel may truncate
/// a process name, so a long one matches a prefix.
fn isShell(name: []const u8, shell: []const u8) bool {
    if (std.mem.eql(u8, name, shell)) return true;
    return name.len >= 15 and std.mem.startsWith(u8, shell, name);
}

test "a shell is known by its name, even truncated" {
    try std.testing.expect(isShell("zsh", "zsh"));
    try std.testing.expect(!isShell("vim", "zsh"));
    try std.testing.expect(isShell("a-very-long-she", "a-very-long-shell-name"));
}

/// The path in an OSC 7 report, `file://host/path` with percent escapes,
/// decoded into `buf`. A bare absolute path is taken as is.
fn pwdPath(url: []const u8, buf: []u8) ?[]const u8 {
    const path = if (std.mem.startsWith(u8, url, "file://")) blk: {
        const rest = url["file://".len..];
        break :blk rest[std.mem.indexOfScalar(u8, rest, '/') orelse return null ..];
    } else url;
    if (path.len == 0 or path[0] != '/') return null;
    var n: usize = 0;
    var i: usize = 0;
    while (i < path.len) : (n += 1) {
        if (n == buf.len) return null;
        if (path[i] == '%' and i + 2 < path.len) {
            if (std.fmt.parseInt(u8, path[i + 1 ..][0..2], 16)) |b| {
                // No real directory holds a NUL, and a saved one breaks restore.
                if (b == 0) return null;
                buf[n] = b;
                i += 3;
                continue;
            } else |_| {}
        }
        buf[n] = path[i];
        i += 1;
    }
    return buf[0..n];
}

fn testPane() !Pane {
    return .{
        .gpa = std.testing.allocator,
        .id = @fromBackingInt(1),
        .fd = -1,
        .pid = -1,
        .is_shell = true,
        .terminal = try .init(std.testing.io, std.testing.allocator, .{ .cols = 8, .rows = 2 }),
        .stream = undefined,
        .start_dir = &.{},
    };
}

test "a key with no encoding is rejected instead of silently succeeding" {
    var p = try testPane();
    defer p.terminal.deinit(p.gpa);
    try std.testing.expectError(error.UnencodableKey, p.send(.{ .key = .named(.shift_left, .{}) }));
}

test "a paste that fits only without its brackets is rejected as a whole" {
    var p = try testPane();
    defer p.terminal.deinit(p.gpa);
    defer p.pending.deinit(p.gpa);
    p.terminal.modes.set(.bracketed_paste, true);
    const before = Pane.pending_limit - 12;
    try p.pending.bytes.resize(p.gpa, before);
    var data = [_]u8{'x'};
    try std.testing.expectError(error.QueueFull, p.send(.{ .paste = .{ .data = &data } }));
    try std.testing.expectEqual(before, p.pending.unsent().len);
    try std.testing.expectError(error.QueueFull, p.write("more than twelve"));
    try p.pending.bytes.resize(p.gpa, Pane.pending_limit);
    try std.testing.expectError(error.QueueFull, p.send(.{ .paste = .{ .data = &data, .last = false } }));
}

test "a cancelled paste can always close its bracket after a rejected chunk" {
    var p = try testPane();
    defer p.terminal.deinit(p.gpa);
    defer p.pending.deinit(p.gpa);
    const pipe = try sys.pipe();
    defer for (pipe) |fd| sys.close(fd);
    p.fd = pipe[1];
    p.terminal.modes.set(.bracketed_paste, true);
    var data = [_]u8{'x'};
    try p.send(.{ .paste = .{ .data = &data, .last = false } });
    try p.pending.bytes.resize(p.gpa, Pane.pending_limit - input.paste_end.len);
    try std.testing.expectError(error.QueueFull, p.send(.{ .paste = .{ .data = &data, .first = false } }));
    try std.testing.expectError(error.QueueFull, p.write("x"));
    p.pending.consume(p.pending.unsent().len);
    try p.cancelPaste();
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[200~x\x1b[201~", buf[0..try sys.read(pipe[0], &buf)]);
}

test "capture reads live rows and history without disturbing copy mode or selection" {
    var p = try testPane();
    defer p.terminal.deinit(p.gpa);
    var stream = p.terminal.vtStream();
    defer stream.deinit();
    stream.nextSlice("old\r\nnew\r\nlive");
    p.scrollBack(1);
    p.copy = try .init(&p.terminal);
    defer p.endCopy();
    try p.select(.{ .x = 0, .y = 0 }, .{ .x = 2, .y = 0 });
    const cursor = p.copy.?.position(&p.terminal).?;
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try p.capture(&w, 0);
    try std.testing.expectEqualStrings("old\nnew\n", w.buffered());
    w.end = 0;
    try p.capture(&w, 1);
    try std.testing.expectEqualStrings("live\n", w.buffered());
    w.end = 0;
    try p.capture(&w, 10);
    try std.testing.expectEqualStrings("old\nnew\nlive\n", w.buffered());
    try std.testing.expectEqual(1, p.scrolled().?.back);
    try std.testing.expectEqual(cursor, p.copy.?.position(&p.terminal).?);
    const selected = (try p.selectionText(p.gpa)).?;
    defer p.gpa.free(selected);
    try std.testing.expectEqualStrings("old", selected);
}

test "capture keeps physical wraps and empty rows on the active screen" {
    var p = try testPane();
    defer p.terminal.deinit(p.gpa);
    var stream = p.terminal.vtStream();
    defer stream.deinit();
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    stream.nextSlice("abcdefghij  ");
    try p.capture(&w, 0);
    try std.testing.expectEqualStrings("abcdefgh\nij\n", w.buffered());
    stream.nextSlice("\x1b[?1049h\x1b[H界");
    w.end = 0;
    try p.capture(&w, 100);
    try std.testing.expectEqualStrings("界\n\n", w.buffered());
}

test "OSC 52 writes carry the target and base64 payload" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try appendOsc52(std.testing.allocator, &out, 'c', "hello");
    try std.testing.expectEqualStrings("\x1b]52;c;aGVsbG8=\x1b\\", out.items);
    out.clearRetainingCapacity();
    try appendOsc52(std.testing.allocator, &out, 'p', "");
    try std.testing.expectEqualStrings("\x1b]52;p;\x1b\\", out.items);
}

test "OSC 7 paths are taken from file URLs and percent-decoded" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/home/u/my dir", pwdPath("file://host/home/u/my%20dir", &buf).?);
    try std.testing.expectEqualStrings("/tmp", pwdPath("file:///tmp", &buf).?);
    try std.testing.expectEqualStrings("/a/%zz/%", pwdPath("/a/%zz/%", &buf).?);
    try std.testing.expectEqual(null, pwdPath("file://host", &buf));
    try std.testing.expectEqual(null, pwdPath("file://host/tmp%00x", &buf));
    try std.testing.expectEqual(null, pwdPath("kitty-shell-cwd://host/x", &buf));
    var tiny: [3]u8 = undefined;
    try std.testing.expectEqual(null, pwdPath("/abcd", &tiny));
}

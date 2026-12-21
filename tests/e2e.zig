//! End-to-end tests. Each case runs `kiwa` clients under PTYs this process
//! owns, models the outer terminal with ghostty-vt, and checks what a user
//! would see. Every case gets a private KIWA_SOCKET, KIWA_STATE_DIR, and HOME.

const std = @import("std");
const vt = @import("ghostty-vt");
const sys = @import("kiwa_sys");
const protocol = @import("kiwa_protocol");
const skewed_version = protocol.version + @import("skewed_build_options").protocol_skew;

const builtin = @import("builtin");
const libc = std.c;

const os = switch (builtin.target.os.tag) {
    .linux => @import("os/linux.zig"),
    .macos => @import("os/darwin.zig"),
    else => @compileError("the end-to-end tests run on Linux and macOS"),
};

/// One process, with its arguments and environment as NUL-terminated strings.
pub const Process = struct { pid: sys.pid_t, argv: []const u8, env: []const u8 };

/// What `sample` reads of a process's CPU use.
pub const Sample = struct { switches: u64, ticks: u64 };

extern "c" fn pause() c_int;

/// The shell prompt in every case's panes.
const prompt = "$ ";

const Ctx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    kiwa: [:0]const u8,
    /// A `kiwa` built with `skewed_version`.
    skewed: [:0]const u8,
    dir: []const u8,
    dir_z: [:0]const u8,
    socket: []const u8,
    env: std.process.Environ.PosixBlock,
    outers: std.ArrayList(*Outer) = .empty,

    fn attach(ctx: *Ctx) !*Outer {
        return ctx.attachWith(.{});
    }

    fn attachSized(ctx: *Ctx, cols: u16, rows: u16) !*Outer {
        return ctx.attachWith(.{ .cols = cols, .rows = rows });
    }

    fn attachWith(ctx: *Ctx, opts: Outer.Options) !*Outer {
        const o = try Outer.spawn(ctx, &.{ ctx.kiwa.ptr, null }, opts);
        try ctx.outers.append(ctx.gpa, o);
        return o;
    }

    /// Runs `kiwa <arg>` to completion without a terminal and returns its exit code.
    fn run(ctx: *Ctx, arg: [:0]const u8) !u8 {
        return ctx.runWith(arg, null);
    }

    fn runWith(ctx: *Ctx, arg: [:0]const u8, sub: ?[:0]const u8) !u8 {
        const argv = [_:null]?[*:0]const u8{ ctx.kiwa.ptr, arg.ptr, if (sub) |v| v.ptr else null, null };
        const pid = sys.fork();
        if (pid == 0) {
            const devnull = sys.open("/dev/null", .{ .ACCMODE = .RDWR }, 0) catch sys._exit(126);
            for ([_]i32{ 0, 1, 2 }) |fd| _ = libc.dup2(devnull, fd);
            _ = libc.execve(ctx.kiwa, &argv, ctx.env.slice);
            sys._exit(127);
        }
        return exitStatus(waitChild(pid));
    }

    /// Runs `kiwa <arg>` without a terminal and returns what it printed.
    fn output(ctx: *Ctx, arg: [:0]const u8) ![]u8 {
        return ctx.capture(&.{ ctx.kiwa.ptr, arg.ptr, null });
    }

    /// Runs a `/bin/sh` script in the case's directory and returns what it printed.
    fn sh(ctx: *Ctx, script: [:0]const u8) ![]u8 {
        return ctx.capture(&.{ "/bin/sh", "-c", script.ptr, null });
    }

    /// Runs `argv` in the case's directory without a terminal and returns
    /// what it printed. Fails unless it exits 0.
    fn capture(ctx: *Ctx, argv: [*:null]const ?[*:0]const u8) ![]u8 {
        const ran = try ctx.exec(argv, .stdout);
        errdefer ctx.gpa.free(ran.output);
        if (ran.code != 0) return error.CommandFailed;
        return ran.output;
    }

    const Ran = struct { code: u8, output: []u8 };

    /// Runs `argv` in the case's directory without a terminal and returns
    /// its exit code and what it printed on `streams`.
    fn exec(ctx: *Ctx, argv: [*:null]const ?[*:0]const u8, streams: enum { stdout, both }) !Ran {
        const pipe = try sys.pipe();
        const pid = sys.fork();
        if (pid == 0) {
            const devnull = sys.open("/dev/null", .{ .ACCMODE = .RDWR }, 0) catch sys._exit(126);
            _ = libc.dup2(devnull, 0);
            _ = libc.dup2(pipe[1], 1);
            _ = libc.dup2(if (streams == .both) pipe[1] else devnull, 2);
            _ = libc.chdir(ctx.dir_z);
            _ = libc.execve(argv[0].?, argv, ctx.env.slice);
            sys._exit(127);
        }
        sys.close(pipe[1]);
        defer sys.close(pipe[0]);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(ctx.gpa);
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = try sys.read(pipe[0], &buf);
            if (n == 0) break;
            try out.appendSlice(ctx.gpa, buf[0..n]);
        }
        return .{ .code = exitStatus(waitChild(pid)), .output = try out.toOwnedSlice(ctx.gpa) };
    }

    /// Waits until `kiwa ls` prints `want`.
    fn waitList(ctx: *Ctx, want: []const u8) !void {
        const deadline = now() + 5 * std.time.ns_per_s;
        while (true) {
            const got = try ctx.output("ls");
            defer ctx.gpa.free(got);
            if (std.mem.eql(u8, got, want)) return;
            if (now() > deadline) {
                std.debug.print("    kiwa ls printed:\n{s}    want:\n{s}", .{ got, want });
                return error.Timeout;
            }
            sleepMs(50);
        }
    }

    /// The pid of the server whose environment names this case's socket.
    fn serverPid(ctx: *Ctx) !?sys.pid_t {
        const want = try ctx.gpa.print("KIWA_SOCKET={s}\x00", .{ctx.socket});
        defer ctx.gpa.free(want);
        var procs: os.Processes = try .init(ctx.gpa, ctx.io);
        defer procs.deinit();
        var buf: [128 * 1024]u8 = undefined;
        while (try procs.next(&buf)) |p| {
            if (std.mem.indexOf(u8, p.argv, "__server") == null) continue;
            if (std.mem.indexOf(u8, p.env, want) != null) return p.pid;
        }
        return null;
    }

    fn waitServerGone(ctx: *Ctx, pid: sys.pid_t) !void {
        const deadline = now() + 3 * std.time.ns_per_s;
        while (now() < deadline) {
            if (os.exited(ctx.io, pid)) return;
            sleepMs(20);
        }
        return error.ServerStillRunning;
    }

    /// One counter from `kiwa __stats`.
    fn counter(ctx: *Ctx, name: []const u8) !u64 {
        const text = try ctx.output("__stats");
        defer ctx.gpa.free(text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
            if (std.mem.eql(u8, line[0..space], name)) return std.fmt.parseInt(u64, line[space + 1 ..], 10);
        }
        return error.NoSuchCounter;
    }

    fn socketExists(ctx: *Ctx) bool {
        _ = std.Io.Dir.cwd().statFile(ctx.io, ctx.socket, .{}) catch return false;
        return true;
    }
};

/// The modeled outer terminal. It answers queries through the client's
/// PTY like a real terminal, and encodes keys, pastes, and focus changes
/// from its current modes.
const Outer = struct {
    gpa: std.mem.Allocator,
    master: sys.fd_t,
    pid: sys.pid_t,
    term: vt.Terminal,
    stream: vt.TerminalStream,
    keyboard: Keyboard,
    margins: bool,
    eof: bool = false,
    hung_up: bool = false,
    status: ?u32 = null,
    capture: ?*std.ArrayList(u8) = null,
    /// What the client last wrote to the clipboard with OSC 52.
    clipboard: std.ArrayList(u8) = .empty,
    /// The PTY slave, held open only when `Options.keep_slave` asks for it.
    /// It shares its open file description with the client's stdin.
    slave: ?sys.fd_t = null,
    /// The slave's file status flags before the client ran.
    slave_flags: c_int = 0,

    const Keyboard = enum { kitty, legacy };

    const Options = struct {
        cols: u16 = 80,
        rows: u16 = 24,
        /// A legacy terminal ignores the kitty keyboard query.
        keyboard: Keyboard = .kitty,
        /// Without margins, the terminal does not know DECLRMM.
        margins: bool = true,
        /// Keeps the PTY slave open here. The client's exit then reaches
        /// the master as EOF only after `closeSlave`.
        keep_slave: bool = false,
        /// Whether the PTY is the client's controlling terminal, so that
        /// its hangup signals the client. Needs `keep_slave`.
        controlling: bool = true,
    };

    fn spawn(ctx: *Ctx, argv: [*:null]const ?[*:0]const u8, opts: Options) !*Outer {
        const o = try ctx.gpa.create(Outer);
        errdefer ctx.gpa.destroy(o);
        var master: c_int = -1;
        var slave: c_int = -1;
        var slave_flags: c_int = 0;
        const ws: sys.Winsize = .{ .col = opts.cols, .row = opts.rows, .xpixel = 0, .ypixel = 0 };
        const pid = if (opts.keep_slave) pid: {
            if (sys.openpty(&master, &slave, null, null, &ws) != 0) return error.OpenPtyFailed;
            try sys.setCloexec(master, true);
            try sys.setCloexec(slave, true);
            slave_flags = try statusFlags(slave);
            const pid = sys.fork();
            if (pid == 0) {
                _ = sys.setsid();
                if (opts.controlling) _ = sys.ioctl(slave, sys.TIOCSCTTY, 0);
                for ([_]i32{ 0, 1, 2 }) |fd| _ = libc.dup2(slave, fd);
                _ = libc.chdir(ctx.dir_z);
                _ = libc.execve(argv[0].?, argv, ctx.env.slice);
                sys._exit(127);
            }
            break :pid pid;
        } else sys.forkpty(&master, null, null, &ws);
        if (pid < 0) return error.ForkPtyFailed;
        if (pid == 0) {
            _ = libc.chdir(ctx.dir_z);
            _ = libc.execve(argv[0].?, argv, ctx.env.slice);
            sys._exit(127);
        }
        o.* = .{
            .gpa = ctx.gpa,
            .master = master,
            .pid = pid,
            .term = try .init(ctx.io, ctx.gpa, .{ .cols = opts.cols, .rows = opts.rows }),
            .stream = undefined,
            .keyboard = opts.keyboard,
            .margins = opts.margins,
            .slave = if (opts.keep_slave) slave else null,
            .slave_flags = slave_flags,
        };
        var handler: vt.TerminalStream.Handler = .init(&o.term);
        handler.effects.write_pty = &answer;
        handler.effects.device_attributes = &deviceAttributes;
        handler.effects.clipboard_write = &clipboardWrite;
        o.stream = .init(.{ .allocator = ctx.gpa, .handler = handler });
        try sys.setCloexec(master, true);
        return o;
    }

    fn answer(h: *vt.TerminalStream.Handler, data: []const u8) void {
        const stream: *vt.TerminalStream = @fieldParentPtr("handler", h);
        const o: *Outer = @fieldParentPtr("stream", stream);
        const kitty_flags = std.mem.startsWith(u8, data, "\x1b[?") and std.mem.endsWith(u8, data, "u");
        if (o.keyboard == .legacy and kitty_flags) return;
        const reply = if (!o.margins and std.mem.startsWith(u8, data, "\x1b[?69;")) "\x1b[?69;0$y" else data;
        sys.writeAll(o.master, reply) catch |e| std.debug.print("    outer reply failed: {t}\n", .{e});
    }

    fn deviceAttributes(_: *vt.TerminalStream.Handler) vt.device_attributes.Attributes {
        return .{};
    }

    fn clipboardWrite(h: *vt.TerminalStream.Handler, w: vt.clipboard.Write) void {
        const stream: *vt.TerminalStream = @fieldParentPtr("handler", h);
        const o: *Outer = @fieldParentPtr("stream", stream);
        o.clipboard.clearRetainingCapacity();
        for (w.contents) |c| o.clipboard.appendSlice(o.gpa, c.data) catch {};
    }

    /// Sends one SGR mouse report for zero-based cell (`x`, `y`).
    fn mouseReport(o: *Outer, code: u8, x: usize, y: usize, final: u8) !void {
        var buf: [32]u8 = undefined;
        try o.send(try std.mem.print(&buf, "\x1b[<{d};{d};{d}{c}", .{ code, x + 1, y + 1, final }));
    }

    fn click(o: *Outer, x: usize, y: usize) !void {
        try o.mouseReport(0, x, y, 'M');
        try o.mouseReport(0, x, y, 'm');
    }

    fn rightClick(o: *Outer, x: usize, y: usize) !void {
        try o.mouseReport(2, x, y, 'M');
        try o.mouseReport(2, x, y, 'm');
    }

    /// A left drag from one cell to another, as a terminal in button-event
    /// mode reports it: a press, one motion, and a release.
    fn drag(o: *Outer, from: [2]usize, to: [2]usize) !void {
        try o.mouseReport(0, from[0], from[1], 'M');
        try o.mouseReport(32, to[0], to[1], 'M');
        try o.mouseReport(0, to[0], to[1], 'm');
    }

    fn wheel(o: *Outer, up: bool, x: usize, y: usize) !void {
        try o.mouseReport(if (up) 64 else 65, x, y, 'M');
    }

    /// The kitty keyboard flags on the alternate screen, where Kiwa runs.
    fn kittyFlags(o: *Outer) u5 {
        const alt = o.term.screens.get(.alternate) orelse return 0;
        return alt.kitty_keyboard.current().int();
    }

    /// Waits until the server has pushed kitty flags, so that keys after
    /// this use the kitty encoding.
    fn waitKitty(o: *Outer) !void {
        const deadline = now() + 5 * std.time.ns_per_s;
        while (o.kittyFlags() == 0) {
            const left = deadline -| now();
            if (left == 0 or o.eof) return error.KittyFlagsNotPushed;
            if (try o.pollOnce(left)) _ = try o.readOnce();
        }
    }

    fn press(o: *Outer, ev: vt.input.KeyEvent) !void {
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        var opts: vt.input.KeyEncodeOptions = .fromTerminal(&o.term);
        // A terminal whose option key sends alt, as Kiwa's users configure it.
        opts.macos_option_as_alt = .true;
        try vt.input.encodeKey(&w, ev, opts);
        try o.send(w.buffered());
    }

    fn paste(o: *Outer, text: []const u8) !void {
        var buf: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try vt.input.encodePasteWriter(&w, text, .fromTerminal(&o.term));
        try o.send(w.buffered());
    }

    fn focus(o: *Outer, ev: vt.input.FocusEvent) !void {
        if (!o.term.modes.get(.focus_event)) return error.FocusReportingOff;
        var buf: [vt.input.max_focus_encode_size]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try vt.input.encodeFocus(&w, ev);
        try o.send(w.buffered());
    }

    fn destroy(o: *Outer) void {
        if (o.status == null) {
            _ = libc.kill(o.pid, .KILL);
            _ = waitChild(o.pid);
        }
        // The master first: on macOS, closing the last slave fd waits for
        // its unread output to drain, and nothing reads the master then.
        if (!o.hung_up) sys.close(o.master);
        o.closeSlave();
        o.clipboard.deinit(o.gpa);
        o.stream.deinit();
        o.term.deinit(o.gpa);
        o.gpa.destroy(o);
    }

    /// Closes the master, as a terminal emulator does when its window
    /// closes, which hangs up the slave.
    fn hangUp(o: *Outer) void {
        sys.close(o.master);
        o.closeSlave();
        o.hung_up = true;
        o.eof = true;
    }

    fn closeSlave(o: *Outer) void {
        if (o.slave) |fd| sys.close(fd);
        o.slave = null;
    }

    /// The file status flags of the client's stdin, which the harness's
    /// slave shares.
    fn slaveFlags(o: *const Outer) !c_int {
        return statusFlags(o.slave.?);
    }

    /// Feeds everything that arrives within `ms` into the outer model.
    /// Returns the number of bytes read.
    fn pump(o: *Outer, ms: u64) !usize {
        const deadline = now() + ms * std.time.ns_per_ms;
        var total: usize = 0;
        while (!o.eof) {
            const left = deadline -| now();
            if (left == 0) break;
            if (!try o.pollOnce(left)) continue;
            total += try o.readOnce();
        }
        return total;
    }

    fn pollOnce(o: *Outer, ns: u64) !bool {
        var pfd = [_]libc.pollfd{.{ .fd = o.master, .events = libc.POLL.IN, .revents = 0 }};
        const ms: i32 = @intCast(@max(1, ns / std.time.ns_per_ms));
        return try sys.check(libc.poll(&pfd, 1, ms)) > 0;
    }

    fn readOnce(o: *Outer) !usize {
        var buf: [64 * 1024]u8 = undefined;
        const n = sys.read(o.master, &buf) catch |e| switch (e) {
            // The slave side closed: the client exited.
            error.InputOutput => 0,
            else => return e,
        };
        if (n == 0) o.eof = true;
        if (o.capture) |c| try c.appendSlice(o.gpa, buf[0..n]);
        o.stream.nextSlice(buf[0..n]);
        return n;
    }

    fn screen(o: *Outer) ![]const u8 {
        return o.term.plainString(o.gpa);
    }

    /// Whether a row reads `line`, either whole or right of the sidebar.
    /// A row may also read `line` after the prompt: a shell without line
    /// editing, such as dash, prints its first prompt after the terminal
    /// has echoed input typed before the shell was ready, and the output
    /// then follows that late prompt.
    fn hasLine(o: *Outer, line: []const u8) !bool {
        var g: Grid = try .load(o);
        defer g.deinit();
        const sidebar = g.sidebarCols();
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(o.gpa);
        for (0..g.rs.rows) |y| for ([_]usize{ 0, sidebar }) |from| {
            const row = try g.rowText(&buf, y, from);
            if (std.mem.eql(u8, row, line)) return true;
            if (std.mem.startsWith(u8, row, prompt) and std.mem.eql(u8, row[prompt.len..], line)) return true;
        };
        return false;
    }

    fn contains(o: *Outer, needle: []const u8) !bool {
        const text = try o.screen();
        defer o.gpa.free(text);
        return std.mem.indexOf(u8, text, needle) != null;
    }

    fn waitLine(o: *Outer, line: []const u8) !void {
        return o.waitUntil(line, hasLine);
    }

    fn waitText(o: *Outer, needle: []const u8) !void {
        return o.waitUntil(needle, contains);
    }

    fn lacks(o: *Outer, needle: []const u8) !bool {
        return !try o.contains(needle);
    }

    fn waitGone(o: *Outer, needle: []const u8) !void {
        return o.waitUntil(needle, lacks);
    }

    fn waitUntil(o: *Outer, what: []const u8, comptime pred: fn (*Outer, []const u8) anyerror!bool) !void {
        return o.waitFor(what, what, pred);
    }

    /// Feeds output into the model until `pred(o, arg)` holds.
    fn waitFor(o: *Outer, what: []const u8, arg: anytype, comptime pred: fn (*Outer, @TypeOf(arg)) anyerror!bool) !void {
        const deadline = now() + 5 * std.time.ns_per_s;
        while (true) {
            if (try pred(o, arg)) return;
            const left = deadline -| now();
            if (left == 0 or o.eof) break;
            if (try o.pollOnce(left)) _ = try o.readOnce();
        }
        const text = try o.screen();
        defer o.gpa.free(text);
        std.debug.print("    timed out waiting for \"{s}\"; outer screen:\n{s}\n", .{ what, text });
        return error.Timeout;
    }

    fn send(o: *Outer, bytes: []const u8) !void {
        try sys.writeAll(o.master, bytes);
    }

    fn resize(o: *Outer, cols: u16, rows: u16) !void {
        try sys.setWinsize(o.master, cols, rows);
        try o.term.resize(o.gpa, .{ .cols = cols, .rows = rows });
    }

    /// Waits for the client to exit and returns its exit code.
    fn waitExit(o: *Outer) !u8 {
        const deadline = now() + 5 * std.time.ns_per_s;
        while (!o.eof and now() < deadline) {
            if (try o.pollOnce(deadline -| now())) _ = try o.readOnce();
        }
        while (now() < deadline) {
            var status: c_int = 0;
            if (libc.waitpid(o.pid, &status, libc.W.NOHANG) == o.pid) {
                o.status = @bitCast(status);
                if (!libc.W.IFEXITED(@bitCast(status))) return error.ClientKilledBySignal;
                return exitStatus(status);
            }
            sleepMs(10);
        }
        return error.ClientDidNotExit;
    }
};

const now = sys.monotonicNs;

fn sleepMs(ms: u64) void {
    const ts: libc.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    _ = libc.nanosleep(&ts, null);
}

/// Waits for a child and returns its wait status.
fn waitChild(pid: sys.pid_t) c_int {
    var status: c_int = 0;
    _ = libc.waitpid(pid, &status, 0);
    return status;
}

fn exitStatus(status: c_int) u8 {
    return libc.W.EXITSTATUS(@bitCast(status));
}

const Mods = vt.input.KeyMods;

fn named(k: vt.input.Key, mods: Mods) vt.input.KeyEvent {
    return .{ .key = k, .mods = mods };
}

/// An ASCII key as a US keyboard types it.
fn char(comptime c: u8, mods: Mods) vt.input.KeyEvent {
    const lower = comptime std.ascii.toLower(c);
    var ev: vt.input.KeyEvent = .{
        .key = comptime vt.input.Key.fromASCII(lower) orelse .unidentified,
        .mods = mods,
        .utf8 = &[_]u8{c},
        .unshifted_codepoint = lower,
    };
    if (c != lower) {
        ev.mods.shift = true;
        ev.consumed_mods.shift = true;
    }
    return ev;
}

const ctrl: Mods = .{ .ctrl = true };

/// The access mode and the flags `F_SETFL` changes. macOS also reports
/// kernel bookkeeping, such as `FWASWRITTEN` (0x10000) once anything wrote
/// through the open file description.
fn statusFlags(fd: sys.fd_t) !c_int {
    const settable: c_int = @bitCast(libc.O{ .NONBLOCK = true, .APPEND = true });
    const access_mode = 3;
    return try sys.getFlags(fd) & (settable | access_mode);
}

fn expect(ok: bool, what: []const u8) !void {
    if (!ok) {
        std.debug.print("    expected: {s}\n", .{what});
        return error.ExpectationFailed;
    }
}

fn attachedWithPrompt(ctx: *Ctx) !*Outer {
    const o = try ctx.attach();
    try o.waitLine("$");
    return o;
}

fn detachRestoresTerminal(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try expect(o.term.screens.active_key == .alternate, "the client uses the alternate screen");
    try expect(o.term.modes.get(.bracketed_paste), "bracketed paste is on");
    try expect(o.term.modes.get(.focus_event), "focus events are on");
    try expect(o.term.modes.get(.mouse_event_button) and o.term.modes.get(.mouse_format_sgr), "button-event mouse tracking with SGR coordinates is on");
    try expect(!o.term.modes.get(.mouse_event_any), "any-motion mouse tracking is off");
    try o.waitKitty();
    try expect(o.kittyFlags() == 1, "the server pushed the disambiguate flag");
    try o.press(char('b', ctrl));
    try o.press(char('q', .{}));
    try expect(try o.waitExit() == 0, "the client exits 0 after ctrl+b q");
    try expect(try o.hasLine("detached"), "the client prints \"detached\"");
    var t: sys.termios = undefined;
    _ = try sys.check(libc.tcgetattr(o.master, &t));
    try expect(t.lflag.ICANON and t.lflag.ECHO, "ICANON and ECHO are set again");
    try expect(t.oflag.OPOST and t.iflag.ICRNL, "OPOST and ICRNL are set again");
    try expect(o.term.screens.active_key == .primary, "the outer terminal is back on the primary screen");
    try expect(o.term.modes.get(.cursor_visible), "the cursor is visible");
    try expect(!o.term.modes.get(.synchronized_output), "synchronized output is off");
    try expect(o.kittyFlags() == 0, "the kitty flags are popped");
    try expect(!o.term.modes.get(.bracketed_paste), "bracketed paste is off");
    try expect(!o.term.modes.get(.focus_event), "focus events are off");
    try expect(!o.term.modes.get(.mouse_event_button) and !o.term.modes.get(.mouse_format_sgr), "mouse tracking is off");
}

fn detachKeepsFileStatusFlags(ctx: *Ctx) !void {
    const o = try ctx.attachWith(.{ .keep_slave = true });
    try o.waitLine("$");
    try o.waitKitty();
    try o.send("echo attached\r");
    try o.waitLine("attached");
    const during = try o.slaveFlags();
    if (during != o.slave_flags) std.debug.print("    flags before attach 0x{x}, while attached 0x{x}\n", .{ o.slave_flags, during });
    try expect(during == o.slave_flags, "while attached, the terminal's file status flags are unchanged");
    try o.send("\x02q");
    try o.waitLine("detached");
    const after = try o.slaveFlags();
    try expect(after & sys.nonblock_flag == 0, "O_NONBLOCK is off after detach");
    try expect(after == o.slave_flags, "after detach, the terminal's file status flags are as before attach");
    o.closeSlave();
    try expect(try o.waitExit() == 0, "the client exits 0");
}

fn terminalHangup(ctx: *Ctx, measure: bool) !void {
    // Not the client's controlling terminal, so no SIGHUP tells the client;
    // only the server's handle sees the hangup.
    const o = try ctx.attachWith(.{ .keep_slave = true, .controlling = false });
    try o.waitLine("$");
    try o.waitKitty();
    if (measure) _ = try o.pump(1200);
    o.hangUp();
    try expect(try o.waitExit() == 0, "the client exits 0 once the server detaches it");
    if (measure) {
        const pid = (try ctx.serverPid()) orelse return error.ServerNotFound;
        sleepMs(100);
        const before = try sample(ctx, pid);
        sleepMs(1000);
        const after = try sample(ctx, pid);
        try expect(after.switches - before.switches <= 2, "the server does not spin on the hung-up terminal");
    }
    const b = try attachedWithPrompt(ctx);
    try b.send("echo after hangup\r");
    try b.waitLine("after hangup");
}

fn terminalHangupDetaches(ctx: *Ctx) !void {
    try terminalHangup(ctx, false);
}

fn terminalHangupDoesNotSpin(ctx: *Ctx) !void {
    try terminalHangup(ctx, true);
}

fn legacyKeyboardGetsNoKittyFlags(ctx: *Ctx) !void {
    const o = try ctx.attachWith(.{ .keyboard = .legacy });
    try o.waitLine("$");
    _ = try o.pump(300);
    try expect(o.kittyFlags() == 0, "no kitty flags were pushed");
    try o.send("echo plain\r");
    try o.waitLine("plain");
    try o.send("\x02q");
    try expect(try o.waitExit() == 0, "the client exits 0 after ctrl+b q");
    try expect(!o.term.modes.get(.bracketed_paste), "bracketed paste is off");
    try expect(!o.term.modes.get(.focus_event), "focus events are off");
}

fn probeRepliesStayOutOfPanes(ctx: *Ctx) !void {
    const a = try ctx.attachWith(.{ .keyboard = .legacy, .margins = false });
    try a.waitLine("$");
    try a.send("cat -v\r");
    try a.waitLine("$ cat -v");
    const b = try ctx.attach();
    try b.waitKitty();
    try b.send("x\r");
    try b.waitLine("x");
    try expect(!try b.contains("[?"), "no probe reply reached the pane");
    try expect(try ctx.counter("outer_probes") == 2, "both terminal probes completed");
    try expect(try ctx.counter("kitty_probes") == 1, "only the second terminal supports kitty keys");
    try expect(try ctx.counter("margin_probes") == 1, "only the second terminal supports margins");
    try b.press(char('c', ctrl));
    try b.waitLine("$");
}

fn paneRunsWhileDetached(ctx: *Ctx) !void {
    const a = try attachedWithPrompt(ctx);
    try a.send("sleep 1; echo later\r");
    try a.waitText("echo later");
    try a.send("\x02q");
    try expect(try a.waitExit() == 0, "the first client detaches");
    sleepMs(2000);
    const b = try ctx.attach();
    try b.waitLine("later");
}

fn quietServer(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    // Past the prompt's last dynamic-name check, one interval after it.
    _ = try o.pump(1200);
    const pid = (try ctx.serverPid()) orelse return error.ServerNotFound;
    const before = try sample(ctx, pid);
    const bytes = try o.pump(10_000);
    const after = try sample(ctx, pid);
    const switches = after.switches - before.switches;
    std.debug.print("    quiet 10 s: server context switches={d}, cpu ticks={d}, outer bytes={d}\n", .{ switches, after.ticks - before.ticks, bytes });
    try expect(switches <= 2, "at most 2 server context switches in 10 s");
    try expect(bytes == 0, "no output reaches the outer terminal");
}

fn sample(ctx: *Ctx, pid: sys.pid_t) !Sample {
    return os.sample(ctx.io, pid);
}

fn statsCountRendersAndWakes(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    _ = try o.pump(300);
    const renders = try ctx.counter("renders");
    const wakes = try ctx.counter("wakes");
    try expect(renders > 0, "the first frame counts as a render");
    try o.send("echo hi\r");
    try o.waitLine("hi");
    _ = try o.pump(100);
    try expect(try ctx.counter("renders") > renders, "output that shows counts renders");
    try expect(try ctx.counter("wakes") > wakes, "input and output count wakes");
    try expect(try ctx.counter("clipboard_writes") == 0, "no clipboard writes happened");
}

fn resizeReachesPane(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.resize(90, 30);
    _ = try o.pump(300);
    const resized = comptime tabArea(90, 30);
    try o.send("tput cols; tput lines\r");
    try o.waitLine(decimal(resized.cols));
    try o.waitLine(decimal(resized.rows));
}

fn takeover(ctx: *Ctx) !void {
    const a = try attachedWithPrompt(ctx);
    const b = try attachedWithPrompt(ctx);
    try expect(try a.waitExit() == 0, "the first client exits 0");
    try expect(try a.hasLine("detached: attached elsewhere"), "the first client prints \"detached: attached elsewhere\"");
    try b.send("echo still here\r");
    try b.waitLine("still here");
}

fn killServer(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    const pid = (try ctx.serverPid()) orelse return error.ServerNotFound;
    try expect(try ctx.run("kill-server") == 0, "kill-server exits 0");
    try expect(try o.waitExit() == 0, "the attached client exits 0");
    try expect(try o.hasLine("server exited"), "the client prints \"server exited\"");
    try ctx.waitServerGone(pid);
    try expect(!ctx.socketExists(), "the socket path is removed");
    try expect(try ctx.run("kill-server") == 1, "a second kill-server finds no server");
}

fn killServerGivesUpOnAServerThatStays(ctx: *Ctx) !void {
    const ready = try sys.pipe();
    defer sys.close(ready[0]);
    const pid = sys.fork();
    if (pid == 0) {
        sys.blockSignals(&.{.TERM}) catch sys._exit(1);
        _ = sys.listenUnix(ctx.socket, 1) catch sys._exit(1);
        _ = sys.write(ready[1], "1") catch sys._exit(1);
        while (true) _ = pause();
    }
    defer {
        _ = libc.kill(pid, .KILL);
        _ = waitChild(pid);
    }
    sys.close(ready[1]);
    var byte: [1]u8 = undefined;
    try expect(try sys.read(ready[0], &byte) == 1, "the stubborn listener is up");
    const start = now();
    const ran = try ctx.exec(&.{ ctx.kiwa.ptr, "kill-server", null }, .both);
    defer ctx.gpa.free(ran.output);
    const waited = now() - start;
    std.debug.print("    kill-server printed: {s}", .{ran.output});
    try expect(ran.code == 1, "kill-server exits 1");
    try expect(waited >= 5 * std.time.ns_per_s and waited < 7 * std.time.ns_per_s, "kill-server waits 5 s, then gives up");
    const want = try ctx.gpa.print("kiwa: the server (pid {d}) did not exit within 5 s\n", .{pid});
    defer ctx.gpa.free(want);
    try expect(std.mem.eql(u8, ran.output, want), "kill-server reports the pid and the timeout");
}

fn colorsAndWideChars(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.send("clear; printf '\\033[31mred\\033[0m \\344\\270\\255|\\n'\r");
    try o.waitLine("red \u{4e2d}|");
    var rs: vt.RenderState = .empty;
    defer rs.deinit(ctx.gpa);
    try rs.update(ctx.gpa, &o.term);
    const x = area.x;
    const y = for (rs.row_data.items(.cells), 0..) |cells, y| {
        if (cells.items(.raw)[x].content.codepoint.data == 'r') break y;
    } else return error.RowNotFound;
    const cells = rs.row_data.items(.cells)[y];
    const raw = cells.items(.raw)[x..];
    try expect(raw[0].style_id != 0, "\"red\" has a style");
    const fg = cells.items(.style)[x].fg_color.value();
    try expect(fg == .palette and fg.palette == 1, "\"red\" is drawn in palette color 1");
    try expect(raw[3].style_id == 0, "the space after \"red\" has the default style");
    try expect(raw[4].content.codepoint.data == 0x4e2d and raw[4].wide == .wide, "\u{4e2d} is one wide cell");
    try expect(raw[5].wide == .spacer_tail, "\u{4e2d} covers two columns");
    try expect(raw[6].content.codepoint.data == '|', "the next character follows the wide one");
}

fn hyperlinksReachTheOuterTerminal(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.send("clear; printf '\\033]8;;https://kiwa.example/x\\033\\\\link\\033]8;;\\033\\\\\\n'\r");
    try o.waitLine("link");
    var rs: vt.RenderState = .empty;
    defer rs.deinit(ctx.gpa);
    try rs.update(ctx.gpa, &o.term);
    const x = area.x;
    const rows = rs.row_data.slice();
    const y = for (rows.items(.cells), 0..) |cells, y| {
        if (cells.items(.raw)[x].content.codepoint.data == 'l') break y;
    } else return error.RowNotFound;
    const pin = rows.items(.pin)[y];
    const page = pin.node.page();
    for (0..4) |i| {
        const cell = page.getRowAndCell(x + i, pin.y).cell;
        const id = page.lookupHyperlink(cell) orelse return expect(false, "every cell of \"link\" has a hyperlink");
        const uri = page.hyperlink_set.get(page.memory, id).uri.slice(page.memory);
        try expect(std.mem.eql(u8, uri, "https://kiwa.example/x"), "the hyperlink has the pane's URI");
    }
    try expect(!rows.items(.cells)[y].items(.raw)[x + 4].hyperlink, "the link ends after \"link\"");
}

fn loneEscLeavesInsertMode(ctx: *Ctx) !void {
    const o = try ctx.attachWith(.{ .keyboard = .legacy });
    try o.waitLine("$");
    try o.send("vim -u NONE -N -c 'set showmode' notes\r");
    try o.waitText("\"notes\" [New]");
    try o.send("iabc");
    try o.waitText("-- INSERT --");
    try o.send("\x1b");
    try o.waitGone("-- INSERT --");
    try o.send("x");
    try o.waitLine("ab");
    try o.send(":q!\r");
    try o.waitLine("$");
}

fn attachedAs(ctx: *Ctx, keyboard: Outer.Keyboard) !*Outer {
    const o = try ctx.attachWith(.{ .keyboard = keyboard });
    try o.waitLine("$");
    if (keyboard == .kitty) try o.waitKitty();
    return o;
}

fn typeText(o: *Outer, comptime text: []const u8) !void {
    inline for (text) |c| try o.press(char(c, .{}));
}

/// Leaves vim's insert mode and waits until vim shows it did.
fn vimEscape(o: *Outer) !void {
    try o.press(named(.escape, .{}));
    try o.waitGone("-- INSERT --");
}

fn vimEdits(ctx: *Ctx, keyboard: Outer.Keyboard) !void {
    const o = try attachedAs(ctx, keyboard);
    if (keyboard == .kitty) {
        try o.send("printf 'one\\ntwo\\nthree\\n' > f; seq 4 200 >> f; vim -u NONE -N -c 'set showmode' f\r");
        try o.waitText("\"f\" 200L");
        try o.send("G");
        try o.waitLine("200");
        try o.press(named(.home, ctrl));
        try o.waitLine("one");
    } else {
        try o.send("printf 'one\\ntwo\\nthree\\n' > f; vim -u NONE -N -c 'set showmode' f\r");
        try o.waitText("\"f\" 3L");
    }
    try o.press(named(.arrow_down, .{}));
    try o.press(named(.arrow_down, .{}));
    try o.press(named(.end, .{}));
    try typeText(o, "a!");
    try o.waitLine("three!");
    try vimEscape(o);
    try o.press(named(.arrow_up, .{}));
    try o.press(named(.home, .{}));
    try typeText(o, "i>");
    try o.waitLine(">two");
    try vimEscape(o);
    try o.press(named(.home, ctrl));
    try typeText(o, "x");
    try o.waitLine("ne");
    try typeText(o, ":wq");
    try o.press(named(.enter, .{}));
    try o.waitLine("$");
    try o.send("clear; head -3 f; echo back\r");
    try o.waitLine(">two");
    try o.waitLine("three!");
    try o.waitLine("ne");
    try o.waitLine("back");
}

fn vimEditsKitty(ctx: *Ctx) !void {
    return vimEdits(ctx, .kitty);
}

fn vimEditsLegacy(ctx: *Ctx) !void {
    return vimEdits(ctx, .legacy);
}

fn pasteIntoVimIsBracketed(ctx: *Ctx) !void {
    const o = try attachedAs(ctx, .kitty);
    try o.send("vim -u NONE -N -c 'set showmode' pasted\r");
    try o.waitText("\"pasted\" [New]");
    // In normal mode only a bracketed paste inserts text; unbracketed, it runs as commands.
    try o.paste("first line\nsecond line\n");
    try o.waitLine("first line");
    try o.waitLine("second line");
    try expect(!try o.contains("-- INSERT --"), "vim is back in normal mode after the paste");
    try o.send(":wq\r");
    try o.waitLine("$");
    try o.send("clear; od -c pasted | head -2\r");
    try o.waitText("f   i   r   s   t       l   i   n   e  \\n");
}

fn lessPages(o: *Outer) !void {
    try o.send("seq 1 200 > nums; less nums\r");
    try o.waitLine("21");
    try expect(!try o.hasLine("200"), "less shows only the first screen");
    try o.press(named(.page_down, .{}));
    try o.waitLine("42");
    try o.press(named(.arrow_down, .{}));
    try o.waitLine("43");
    try o.press(named(.end, .{}));
    try o.waitLine("200");
    try o.press(named(.home, .{}));
    try o.waitLine("1");
    try typeText(o, "q");
    try o.waitLine("$");
}

fn htopNavigates(o: *Outer) !void {
    try o.send("htop\r");
    try o.waitText("PID");
    try o.press(named(.arrow_down, .{}));
    try o.press(named(.f6, .{}));
    try o.waitText("Sort by");
    try o.press(named(.escape, .{}));
    try o.waitGone("Sort by");
    try o.press(named(.f2, .{}));
    try o.waitText("Display options");
    try o.press(named(.f10, .{}));
    try o.waitGone("Display options");
    try typeText(o, "q");
    try o.waitLine("$");
}

fn fzfSelects(o: *Outer) !void {
    try o.send("clear; seq 1 100 | fzf; echo \"picked=$?\"\r");
    try o.waitText("100/100");
    try typeText(o, "7");
    try o.press(named(.backspace, .{}));
    try typeText(o, "10");
    try o.waitText("2/100");
    try o.press(named(.arrow_up, .{}));
    try o.press(named(.enter, .{}));
    try o.waitLine("100");
    try o.waitLine("picked=0");
}

fn tuisWork(ctx: *Ctx, keyboard: Outer.Keyboard) !void {
    const o = try attachedAs(ctx, keyboard);
    try lessPages(o);
    try htopNavigates(o);
    try fzfSelects(o);
}

fn tuisWorkKitty(ctx: *Ctx) !void {
    return tuisWork(ctx, .kitty);
}

fn tuisWorkLegacy(ctx: *Ctx) !void {
    return tuisWork(ctx, .legacy);
}

const raw_reader =
    \\import os, tty
    \\tty.setraw(0)
    \\os.write(1, b"\x1b[>1uready\r\n")
    \\while True:
    \\    data = os.read(0, 64)
    \\    os.write(1, repr(data).encode() + b"\r\n")
    \\    if data == b"f":
    \\        os.write(1, b"\x1b[?1004h")
;

fn kittyPaneGetsKittyKeys(ctx: *Ctx, keyboard: Outer.Keyboard) !void {
    const script = try ctx.gpa.print("{s}/raw.py", .{ctx.dir});
    defer ctx.gpa.free(script);
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = script, .data = raw_reader });
    const o = try attachedAs(ctx, keyboard);
    try o.send("python3 raw.py\r");
    try o.waitLine("ready");
    try o.focus(.lost);
    try typeText(o, "x");
    try o.waitLine("b'x'");
    try expect(!try o.contains("[O"), "no focus change reached a pane that did not enable focus reporting");
    try o.press(named(.enter, .{ .shift = true }));
    try o.waitLine("b'\\x1b[13;2u'");
    try o.press(named(.enter, .{}));
    try o.waitLine("b'\\r'");
    try o.press(char('b', ctrl));
    try o.press(char('b', ctrl));
    try o.waitLine("b'\\x1b[98;5u'");
    try typeText(o, "f");
    try o.waitLine("b'f'");
    try o.focus(.gained);
    try o.waitLine("b'\\x1b[I'");
    try o.press(char('b', ctrl));
    try o.press(char('q', .{}));
    try expect(try o.waitExit() == 0, "the prefix still detaches");
}

fn kittyPaneGetsKittyKeysFromKitty(ctx: *Ctx) !void {
    return kittyPaneGetsKittyKeys(ctx, .kitty);
}

fn kittyPaneGetsKittyKeysFromLegacy(ctx: *Ctx) !void {
    return kittyPaneGetsKittyKeys(ctx, .legacy);
}

const restart_hint = "run kiwa kill-server to restart the server on this version; the layout is restored";

fn skewedClientIsToldToRestart(ctx: *Ctx) !void {
    const a = try attachedWithPrompt(ctx);
    // Wide enough that the hint does not wrap.
    const o = try Outer.spawn(ctx, &.{ ctx.skewed.ptr, null }, .{ .cols = 120 });
    try ctx.outers.append(ctx.gpa, o);
    try expect(try o.waitExit() == 1, "the skewed client exits 1");
    var buf: [64]u8 = undefined;
    const reason = try std.mem.print(&buf, "detached: version mismatch (server {d}, client {d})", .{ protocol.version, skewed_version });
    try expect(try o.hasLine(reason), "the skewed client prints the reason with both versions");
    try expect(try o.hasLine(restart_hint), "the skewed client prints the restart hint on its own line");
    var t: sys.termios = undefined;
    _ = try sys.check(libc.tcgetattr(o.master, &t));
    try expect(t.lflag.ICANON and t.lflag.ECHO, "ICANON and ECHO are set again");
    try expect(o.term.screens.active_key == .primary, "the outer terminal is back on the primary screen");
    try expect(!o.term.modes.get(.bracketed_paste), "bracketed paste is off");
    try expect(!o.term.modes.get(.mouse_event_button) and !o.term.modes.get(.mouse_format_sgr), "mouse tracking is off");
    try a.send("echo still attached\r");
    try a.waitLine("still attached");
}

fn skewedKillServerRestartsOntoThisVersion(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try prefixed(o, "v");
    try waitBoxes(o, &.{ left_half, right_half });
    const saved = try waitSaved(ctx, "\"split\"");
    ctx.gpa.free(saved.text);
    // So that only the save on SIGTERM can bring it back.
    const path = try statePath(ctx, "session.json");
    defer ctx.gpa.free(path);
    try std.Io.Dir.cwd().deleteFile(ctx.io, path);
    const pid = (try ctx.serverPid()) orelse return error.ServerNotFound;
    const ran = try ctx.exec(&.{ ctx.skewed.ptr, "kill-server", null }, .both);
    defer ctx.gpa.free(ran.output);
    try expect(ran.code == 0 and ran.output.len == 0, "the skewed kill-server exits 0 and prints nothing");
    const written = try Saved.read(ctx) orelse return error.SessionNotSaved;
    defer ctx.gpa.free(written.text);
    try expect(std.mem.indexOf(u8, written.text, "\"split\"") != null, "session.json holds the split when kill-server returns");
    try expect(try o.waitExit() == 0, "the attached client exits 0");
    try expect(try o.hasLine("server exited"), "the attached client prints \"server exited\"");
    try ctx.waitServerGone(pid);
    const b = try ctx.attach();
    try waitBoxes(b, &.{ left_half, right_half });
}

fn staleSocketIsReplaced(ctx: *Ctx) !void {
    sys.close(try sys.listenUnix(ctx.socket, 1));
    try expect(ctx.socketExists(), "a dead server's socket file exists");
    const o = try attachedWithPrompt(ctx);
    try o.send("echo fresh\r");
    try o.waitLine("fresh");
}

fn nonSocketIsKept(ctx: *Ctx) !void {
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = ctx.socket, .data = "precious" });
    const o = try ctx.attach();
    try expect(try o.waitExit() != 0, "the client fails");
    var buf: [16]u8 = undefined;
    const kept = try std.Io.Dir.cwd().readFile(ctx.io, ctx.socket, &buf);
    try expect(std.mem.eql(u8, kept, "precious"), "the file at the socket path is untouched");
}

fn signalRestoresTerminal(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    _ = libc.kill(o.pid, .TERM);
    try expect(try o.waitExit() == 0, "the client exits 0 on SIGTERM");
    var t: sys.termios = undefined;
    _ = try sys.check(libc.tcgetattr(o.master, &t));
    try expect(t.lflag.ICANON and t.lflag.ECHO, "ICANON and ECHO are set again");
    try expect(o.term.screens.active_key == .primary, "the outer terminal is back on the primary screen");
    try expect(!o.term.modes.get(.mouse_event_button) and !o.term.modes.get(.mouse_format_sgr), "mouse tracking is off");
    const b = try attachedWithPrompt(ctx);
    try b.send("echo survived\r");
    try b.waitLine("survived");
}

fn stalledClientRecovers(ctx: *Ctx) !void {
    // On a large screen, each line scrolls every row of the region, so even
    // diffed frames pass the 1 MiB limit quickly. The region keeps lines out
    // of the scrollback, which a Debug ghostty-vt makes slow to grow.
    // A 250x80 pane, beside the sidebar and between the tab and status rows.
    const o = try ctx.attachSized(276, 82);
    try o.waitLine("$");
    // The loop ends on a file, not on ctrl+c: under load, the shell
    // sometimes kept looping after a ctrl+c.
    // A counter, not $RANDOM, which dash lacks: identical lines would
    // scroll without changing a cell, and the frames would stay small.
    try o.send("a=$(printf 'abcdefghij%.0s' $(seq 24)); i=0; printf '\\033[1;79r\\033[79H'; " ++
        "while [ ! -e stop ]; do i=$((i+1)); printf '%s%s\\n' $i \"$a\"; sleep 0.01; done\r");
    _ = try o.pump(200);
    // Not reading stalls the client. How long the producer takes to fill
    // the buffer depends on the machine's load, so wait for the overflow.
    const deadline = now() + 60 * std.time.ns_per_s;
    while (try ctx.counter("outer_overflows") == 0) {
        if (now() > deadline) return error.NoOverflow;
        sleepMs(100);
    }
    _ = try o.pump(500);
    const stop = try ctx.gpa.print("{s}/stop", .{ctx.dir});
    defer ctx.gpa.free(stop);
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = stop, .data = "" });
    try o.send("printf '\\033[r'; clear; echo recovered\r");
    try o.waitLine("recovered");
    try expect(!try o.contains("abcdefghij"), "the redraw after the overflow left no stale rows");
}

fn spinnerCostsBytesPerFrame(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    // A non-interactive shell keeps `sleep` in its process group, so the
    // tab's dynamic name stays put and only the spinner draws.
    try o.send("sh -c 'while :; do for c in \"|\" / - \"\\\\\"; do printf \"\\r%s\" \"$c\"; sleep 0.016; done; done'\r");
    _ = try o.pump(800);
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(ctx.gpa);
    o.capture = &seen;
    const wakes = try ctx.counter("wakes");
    const bytes = try o.pump(2000);
    const frame_wakes = try ctx.counter("wakes") - wakes;
    o.capture = null;
    var frames: usize = 0;
    for (seen.items) |b| frames += @intFromBool(std.mem.indexOfScalar(u8, "|/-\\", b) != null);
    std.debug.print("    spinner 2 s: {d} frames, {d} outer bytes, {d} server wakes\n", .{ frames, bytes, frame_wakes });
    try expect(frames >= 40, "the spinner drew at least 40 frames in 2 s");
    try expect(bytes <= 4 * frames, "each spinner frame costs at most 4 outer bytes");
    // The pane's output wakes the server, which renders in the same wake.
    try expect(frame_wakes <= frames * 3 / 2, "a spinner frame costs about one server wake");
    try o.send("\x03");
}

fn scrollingCostsBytesPerLine(ctx: *Ctx, margins: bool) !void {
    const o = try ctx.attachWith(.{ .margins = margins });
    try o.waitLine("$");
    try o.send("clear; i=0; while [ $i -lt 40 ]; do i=$((i+1)); echo \"line $i scrolls by\"; sleep 0.05; done\r");
    try o.waitLine("line 1 scrolls by");
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(ctx.gpa);
    o.capture = &seen;
    try o.waitLine("line 40 scrolls by");
    o.capture = null;
    for (20..41) |i| {
        var buf: [32]u8 = undefined;
        try o.waitLine(try std.mem.print(&buf, "line {d} scrolls by", .{i}));
    }
    std.debug.print("    39 lines, margins {}: {d} outer bytes, {d} per line\n", .{ margins, seen.items.len, seen.items.len / 39 });
    try expect(std.mem.indexOf(u8, seen.items, "S\x1b[r") != null, "the outer terminal scrolled");
    try expect(seen.items.len <= 100 * 39, "each line costs at most 100 outer bytes");
}

fn scrollingCostsBytesPerLineWithMargins(ctx: *Ctx) !void {
    return scrollingCostsBytesPerLine(ctx, true);
}

fn scrollingCostsBytesPerLineWithoutMargins(ctx: *Ctx) !void {
    return scrollingCostsBytesPerLine(ctx, false);
}

const PaneInfo = struct {
    workspace_id: u32,
    workspace: []const u8,
    tab_id: u32,
    tab: []const u8,
    pane_id: u32,
    active: bool,
    focused: bool,
    cwd: ?[]const u8,
    program: ?[]const u8,
    state: ?[]const u8,
    kind: ?[]const u8,
    app: ?[]const u8,
};

fn paneList(ctx: *Ctx, arena: std.mem.Allocator) ![]PaneInfo {
    const data = try ctx.output("panes");
    defer ctx.gpa.free(data);
    var rows: std.ArrayList(PaneInfo) = .empty;
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| {
        try rows.append(arena, try std.json.parseFromSliceLeaky(PaneInfo, arena, line, .{ .allocate = .alloc_always }));
    }
    return rows.items;
}

fn paneArg(arena: std.mem.Allocator, id: u32) ![:0]const u8 {
    return std.fmt.allocPrintSentinel(arena, "{d}", .{id}, 0);
}

fn cliInput(ctx: *Ctx) !void {
    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const o = try attachedWithPrompt(ctx);
    try report(o, "state=blocked:kind=permission:app=worker");
    try o.waitText(" ! 1 worker");
    const rows = try paneList(ctx, a);
    try expect(rows.len == 1 and rows[0].focused and rows[0].active, "discover the focused pane");
    const p = rows[0];
    try expect(std.mem.eql(u8, p.state.?, "blocked") and std.mem.eql(u8, p.kind.?, "permission") and std.mem.eql(u8, p.app.?, "worker"), "the pane reports OSC 7501 status");
    const id = try paneArg(a, p.pane_id);
    const text = "test \"$KIWA_SOCKET\" = \"$KIWA\" && echo ids=$KIWA_WORKSPACE:$KIWA_TAB:$KIWA_PANE";
    const sent = try ctx.capture(&.{ ctx.kiwa, "send-text", id, text, null });
    defer ctx.gpa.free(sent);
    try expect(sent.len == 0, "send-text is silent");
    try o.waitText("ids=");
    const want = try a.print("ids={d}:{d}:{d}", .{ p.workspace_id, p.tab_id, p.pane_id });
    try expect(!try o.hasLine(want), "paste does not submit the line");
    const missing = try ctx.exec(&.{ ctx.kiwa, "send-key", "4294967295", "enter", null }, .both);
    defer ctx.gpa.free(missing.output);
    try expect(missing.code == 1 and try ctx.run("kill-pane") == 1, "unknown and omitted targets fail closed");
    const key = try ctx.capture(&.{ ctx.kiwa, "send-key", id, "enter", null });
    defer ctx.gpa.free(key);
    try expect(key.len == 0, "send-key is silent");
    try o.waitLine(want);
    try o.send("stty -echo; echo ready-for-stdin; cat\r");
    try o.waitLine("ready-for-stdin");
    const script = try std.fmt.allocPrintSentinel(a, "printf 'stdin-ok\\n' | \"$1\" send-text {s} --stdin", .{id}, 0);
    ctx.gpa.free(try ctx.capture(&.{ "/bin/sh", "-c", script, "sh", ctx.kiwa, null }));
    try o.waitLine("stdin-ok");
    const result = try ctx.capture(&.{ ctx.kiwa, "capture", id, "-n", "100", null });
    defer ctx.gpa.free(result);
    try expect(std.mem.indexOf(u8, result, want) != null and std.mem.indexOf(u8, result, "\nstdin-ok\n") != null, "capture includes pane output and stdin kept its newline");
}

fn cliDetached(ctx: *Ctx) !void {
    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const o = try attachedWithPrompt(ctx);
    try prefixed(o, "q");
    try expect(try o.waitExit() == 0, "detached before control");
    ctx.gpa.free(try ctx.sh("mkdir project"));
    const first = try ctx.capture(&.{ ctx.kiwa, "new-workspace", "-n", "background", "-c", "project", null });
    defer ctx.gpa.free(first);
    const initial = try paneList(ctx, a);
    try expect(initial.len == 2 and initial[0].focused and !initial[1].active, "new workspace stays in the background");
    const ws = initial[1];
    try expect(std.mem.eql(u8, first, try a.print("{d}\n", .{ws.pane_id})) and std.mem.eql(u8, ws.workspace, "background"), "workspace creation returns only its pane ID");
    const dir = try a.print("{s}/project", .{ctx.dir});
    try expect(std.mem.eql(u8, ws.cwd.?, dir), "relative -c uses the caller's directory");
    const tab = try ctx.capture(&.{ ctx.kiwa, "new-tab", try paneArg(a, ws.workspace_id), "-n", "task", "--", "cat", null });
    defer ctx.gpa.free(tab);
    const bg = try paneList(ctx, a);
    try expect(bg.len == 3 and bg[0].focused and !bg[2].active and std.mem.eql(u8, bg[2].tab, "task"), "new-tab targets the inactive workspace without switching to it");
    try expect(std.mem.eql(u8, tab, try a.print("{d}\n", .{bg[2].pane_id})) and std.mem.eql(u8, bg[2].cwd.?, dir), "new-tab inherits the workspace directory");
    const id = try paneArg(a, bg[2].pane_id);
    const split = try ctx.capture(&.{ ctx.kiwa, "split", id, "down", "-c", ".", "--focus", "--", "cat", null });
    defer ctx.gpa.free(split);
    const after = try paneList(ctx, a);
    try expect(after.len == 4 and !after[0].active and after[2].active and after[3].focused and after[2].tab_id == after[3].tab_id, "split --focus reveals both panes in the target tab");
    try expect(std.mem.eql(u8, split, try a.print("{d}\n", .{after[3].pane_id})) and std.mem.eql(u8, after[3].cwd.?, ctx.dir) and std.mem.eql(u8, after[3].program.?, "cat"), "split executes argv directly using server PATH and -c");
    const killed = try ctx.capture(&.{ ctx.kiwa, "kill-pane", id, null });
    defer ctx.gpa.free(killed);
    const remaining = try paneList(ctx, a);
    try expect(killed.len == 0 and remaining.len == 3 and remaining[2].focused, "silent kill collapses the layout and preserves focus");
}

fn cliFailures(ctx: *Ctx) !void {
    try expect(try ctx.run("panes") == 1 and !ctx.socketExists(), "discovery never starts a server");
    const o = try attachedWithPrompt(ctx);
    const server_pid = (try ctx.serverPid()).?;
    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const initial = (try paneList(ctx, a))[0];
    const id = try paneArg(a, initial.pane_id);
    const bad_dir = try ctx.exec(&.{ ctx.kiwa, "new-workspace", "-c", "missing", "--focus", null }, .both);
    defer ctx.gpa.free(bad_dir.output);
    try expect(bad_dir.code == 1, "failed chdir is reported");
    const bad_cmd = try ctx.exec(&.{ ctx.kiwa, "split", id, "right", "--focus", "--", "kiwa-no-such-program", null }, .both);
    defer ctx.gpa.free(bad_cmd.output);
    try expect(bad_cmd.code == 1, "failed exec is reported");
    const mismatch = try ctx.exec(&.{ ctx.skewed, "kill-pane", id, null }, .both);
    defer ctx.gpa.free(mismatch.output);
    try expect(mismatch.code == 1 and std.mem.indexOf(u8, mismatch.output, "version mismatch") != null, "a skewed control request cannot change the session");
    const rows = try paneList(ctx, a);
    try expect(rows.len == 1 and rows[0].pane_id == initial.pane_id and rows[0].focused, "failed creates rolled back");
    const final = try ctx.exec(&.{ ctx.kiwa, "kill-pane", id, null }, .both);
    defer ctx.gpa.free(final.output);
    try expect(final.code == 0 and final.output.len == 0, "final kill succeeds before server shutdown");
    try expect(try o.waitExit() == 0, "the attached client detaches");
    try ctx.waitServerGone(server_pid);
}

fn paneStartsWithClientDirAndEnv(ctx: *Ctx) !void {
    const mask = sys.umask(0o027);
    defer _ = sys.umask(mask);
    const o = try attachedWithPrompt(ctx);
    try o.send("pwd\r");
    try o.waitLine(ctx.dir);
    try o.send("clear; echo \"$TERM $COLORTERM ${TMUX-no-tmux} ${TMUX_PANE-no-pane}\"; echo \"$KIWA\"\r");
    try o.waitLine("xterm-256color truecolor no-tmux no-pane");
    try o.waitLine(ctx.socket);
    try o.send("umask\r");
    try o.waitLine("0027");
}

// The geometry model: where Kiwa puts the chrome and the panes, restated as
// plain arithmetic so that every expected box, pane size, and divider cell
// below derives from it. A change to a layout rule needs one edit here.
// It does not import src/layout.zig or src/chrome.zig, so a layout bug
// cannot confirm itself.
//
// - Chrome (chrome.zig `Geometry.sized`): the expanded sidebar is
//   `sidebar_cols` wide, its divider included, and `collapsed_sidebar_cols`
//   collapsed. The tab row is row `tab_row`. The tab area is the rest of
//   the screen, down to the last row.
// - Splits (layout.zig `divide`): a split gives its first box
//   ratio/`ratio_full` of the extent, rounded half up. A new split is even;
//   a resize step moves the ratio by `resize_step`; a drag stores the ratio
//   `ratioFor` the dragged size.
// - Compact panes (layout.zig `content`): a box's last column or row is the
//   divider it shares with the box after it, so a pane's content loses that
//   column or row unless the box reaches the tab area's edge. Content has
//   at least `min_pane_cols` columns.
// - Framed panes (layout.zig `resolveNode`): a frame fills its pane's
//   whole allocation, so neighbouring frames touch with no gutter, see
//   `framed`. Its content is one cell inside the border.
// - Divider drags (mouse.zig): the divider keeps its offset from the
//   pointer, see `dragAt`.
//
// A pane program sees its content's size: `tput cols` prints `cols`,
// `tput lines` prints `rows`, and `stty size` prints both, see `sttySize`.

/// A cell rectangle on the modeled outer screen.
const Box = struct {
    x: u16,
    y: u16,
    cols: u16,
    rows: u16,

    fn contains(b: Box, x: usize, y: usize) bool {
        return x >= b.x and x < b.x + b.cols and y >= b.y and y < b.y + b.rows;
    }

    /// The first column right of the box.
    fn right(b: Box) u16 {
        return b.x + b.cols;
    }

    /// The first row below the box.
    fn bottom(b: Box) u16 {
        return b.y + b.rows;
    }

    /// The box's last column: a compact pane's divider, or a frame's right border.
    fn lastCol(b: Box) u16 {
        return b.right() - 1;
    }

    /// The box's last row: a compact pane's divider, or a frame's bottom border.
    fn lastRow(b: Box) u16 {
        return b.bottom() - 1;
    }

    /// An even split into a left and a right box.
    fn splitRight(b: Box) [2]Box {
        return b.splitRightBy(even);
    }

    fn splitRightBy(b: Box, ratio: u16) [2]Box {
        return b.splitRightAt(b.x + share(b.cols, ratio));
    }

    /// A split whose right box starts at column `at`.
    fn splitRightAt(b: Box, at: u16) [2]Box {
        return .{
            .{ .x = b.x, .y = b.y, .cols = at - b.x, .rows = b.rows },
            .{ .x = at, .y = b.y, .cols = b.right() - at, .rows = b.rows },
        };
    }

    /// An even split into a top and a bottom box.
    fn splitDown(b: Box) [2]Box {
        return b.splitDownAt(b.y + share(b.rows, even));
    }

    /// A split whose bottom box starts at row `at`.
    fn splitDownAt(b: Box, at: u16) [2]Box {
        return .{
            .{ .x = b.x, .y = b.y, .cols = b.cols, .rows = at - b.y },
            .{ .x = b.x, .y = at, .cols = b.cols, .rows = b.bottom() - at },
        };
    }

    /// A compact pane's content inside the tab area `in`.
    fn content(b: Box, in: Box) Box {
        return .{
            .x = b.x,
            .y = b.y,
            .cols = b.cols - @intFromBool(b.right() < in.right()),
            .rows = b.rows - @intFromBool(b.bottom() < in.bottom()),
        };
    }

    /// The frame drawn for the pane laid out in `b`, inside the tab area
    /// `in`. A gutter rule would shrink `b` where it ends before `in` does.
    fn framed(b: Box, in: Box) Box {
        _ = in;
        return b;
    }

    /// A frame's content, inside its border.
    fn inner(b: Box) Box {
        return .{ .x = b.x + 1, .y = b.y + 1, .cols = b.cols - 2, .rows = b.rows - 2 };
    }

    /// What `stty size` prints in a pane whose content is `b`.
    fn sttySize(comptime b: Box) []const u8 {
        return std.fmt.comptimePrint("{d} {d}", .{ b.rows, b.cols });
    }
};

const sidebar_cols: u16 = 26;
const collapsed_sidebar_cols: u16 = 4;
const tab_row: u16 = 0;
const min_pane_cols: u16 = 2;
const ratio_full: u32 = 1000;
const even: u16 = 500;
const resize_step: u16 = 50;

/// The first box's share of `extent` cells at `ratio`.
fn share(extent: u16, ratio: u16) u16 {
    return @intCast((@as(u32, extent) * ratio + ratio_full / 2) / ratio_full);
}

/// The ratio a drag stores when it leaves the first box `a` of `extent` cells.
fn ratioFor(a: u16, extent: u16) u16 {
    return @intCast((@as(u32, a) * ratio_full - ratio_full / 2 + extent - 1) / extent);
}

/// Where a divider whose second box starts at `at` moves when a press at
/// `grab` drags to `to`: the press keeps its offset from the divider.
fn dragAt(at: u16, grab: u16, to: u16) u16 {
    return at + to - grab;
}

/// The tab area of a `cols` x `rows` outer terminal beside a `sidebar`-column sidebar.
fn tabAreaBeside(sidebar: u16, cols: u16, rows: u16) Box {
    return .{ .x = sidebar, .y = tab_row + 1, .cols = cols - sidebar, .rows = rows - tab_row - 1 };
}

/// The tab area beside the expanded sidebar.
fn tabArea(cols: u16, rows: u16) Box {
    return tabAreaBeside(sidebar_cols, cols, rows);
}

/// What `tput cols` or `tput lines` prints for `n` cells.
fn decimal(comptime n: u16) []const u8 {
    return std.fmt.comptimePrint("{d}", .{n});
}

/// The tab area of the default 80x24 outer terminal, and the boxes of its
/// usual splits: one split right, then the right pane split down.
const area = tabArea(80, 24);
const left_half = area.splitRight()[0];
const right_half = area.splitRight()[1];
const right_top = right_half.splitDown()[0];
const right_bottom = right_half.splitDown()[1];
const framed_left = left_half.framed(area);
const framed_right = right_half.framed(area);
const framed_top = right_top.framed(area);
const framed_bottom = right_bottom.framed(area);
/// Without left and right margins the mode bar keeps the bottom row, so
/// the same splits are one row shorter.
const plain_area = tabArea(80, 23);
const plain_framed = [_]Box{
    plain_area.splitRight()[0].framed(plain_area),
    plain_area.splitRight()[1].splitDown()[0].framed(plain_area),
    plain_area.splitRight()[1].splitDown()[1].framed(plain_area),
};
/// The tab row above the default tab area.
const tab_row_box: Box = .{ .x = area.x, .y = tab_row, .cols = area.cols, .rows = 1 };

/// The modeled outer screen's cells, read through a render state.
const Grid = struct {
    rs: vt.RenderState = .empty,
    gpa: std.mem.Allocator,

    fn load(o: *Outer) !Grid {
        var g: Grid = .{ .gpa = o.gpa };
        try g.rs.update(o.gpa, &o.term);
        return g;
    }

    fn deinit(g: *Grid) void {
        g.rs.deinit(g.gpa);
    }

    fn cp(g: *const Grid, x: usize, y: usize) u21 {
        const raw = g.rs.row_data.items(.cells)[y].items(.raw)[x];
        if (raw.content_tag != .codepoint and raw.content_tag != .codepoint_grapheme) return ' ';
        return if (raw.content.codepoint.data == 0) ' ' else raw.content.codepoint.data;
    }

    fn style(g: *const Grid, x: usize, y: usize) vt.Style {
        const cells = g.rs.row_data.items(.cells)[y];
        if (cells.items(.raw)[x].style_id == 0) return .{};
        return cells.items(.style)[x];
    }

    /// Whether the cell has a sidebar selection or the tab accent.
    fn highlighted(g: *const Grid, x: usize, y: usize) bool {
        const s = g.style(x, y);
        const bg = s.bg_color.value();
        const fore = s.fg_color.value();
        if (bg == .rgb) return bg.rgb.r == 50 and bg.rgb.g == 55 and bg.rgb.b == 76;
        return bg == .palette and bg.palette == 6 and fore == .palette and fore.palette == 0;
    }

    /// The width of Kiwa's sidebar, found by its divider on the top row; 0
    /// when the screen shows none.
    fn sidebarCols(g: *const Grid) usize {
        if (g.rs.rows == 0) return 0;
        for (1..g.rs.cols + 1) |w| {
            if (g.rs.cols >= w and g.cp(w - 1, 0) == 0x2502) return w;
        }
        return 0;
    }

    /// Row `y` from column `from` on as UTF-8, without trailing blanks.
    fn rowText(g: *const Grid, buf: *std.ArrayList(u8), y: usize, from: usize) ![]const u8 {
        buf.clearRetainingCapacity();
        const raws = g.rs.row_data.items(.cells)[y].items(.raw);
        for (from..g.rs.cols) |x| {
            if (raws[x].wide == .spacer_tail) continue;
            var utf8: [4]u8 = undefined;
            const n = try std.unicode.utf8Encode(g.cp(x, y), &utf8);
            try buf.appendSlice(g.gpa, utf8[0..n]);
        }
        return std.mem.trimEnd(u8, buf.items, " ");
    }

    fn fg(g: *const Grid, x: usize, y: usize) vt.Style.Color.Value {
        const cells = g.rs.row_data.items(.cells)[y];
        if (cells.items(.raw)[x].style_id == 0) return .none;
        return cells.items(.style)[x].fg_color.value();
    }

    /// Where ASCII `needle` starts inside `b`, top row first.
    fn findIn(g: *const Grid, needle: []const u8, b: Box) ?[2]usize {
        for (b.y..@min(b.y + b.rows, g.rs.rows)) |y| {
            var x: usize = b.x;
            while (x + needle.len <= @min(b.x + b.cols, g.rs.cols)) : (x += 1) {
                for (needle, 0..) |c, i| {
                    if (g.cp(x + i, y) != c) break;
                } else return .{ x, y };
            }
        }
        return null;
    }

    /// Whether the screen right of the sidebar has line-drawing characters.
    fn hasBoxChars(g: *const Grid) bool {
        for (0..g.rs.rows) |y| for (g.sidebarCols()..g.rs.cols) |x| switch (g.cp(x, y)) {
            0x2500...0x257f => return true,
            else => {},
        };
        return false;
    }
};

const TextIn = struct { text: []const u8, box: Box };

/// Whether `t.text` is on screen inside `t.box`.
fn textIn(o: *Outer, t: TextIn) !bool {
    var g: Grid = try .load(o);
    defer g.deinit();
    return g.findIn(t.text, t.box) != null;
}

fn waitTextIn(o: *Outer, text: []const u8, box: Box) !void {
    return o.waitFor(text, TextIn{ .text = text, .box = box }, textIn);
}

fn boxesDrawn(o: *Outer, boxes: []const Box) !bool {
    var g: Grid = try .load(o);
    defer g.deinit();
    var right: u16 = 0;
    var bottom: u16 = 0;
    for (boxes) |b| {
        right = @max(right, b.x + b.cols);
        bottom = @max(bottom, b.y + b.rows);
    }
    for (boxes) |b| {
        if (b.x + b.cols < right) for (b.y..b.y + b.rows) |y| {
            const cp = g.cp(b.x + b.cols - 1, y);
            if (cp != 0x2502 and cp != 0x253c) return false;
        };
        if (b.y + b.rows < bottom) for (b.x..b.x + b.cols) |x| {
            const cp = g.cp(x, b.y + b.rows - 1);
            if (cp != 0x2500 and cp != 0x253c) return false;
        };
    }
    return true;
}

fn waitBoxes(o: *Outer, boxes: []const Box) !void {
    return o.waitFor("pane borders", boxes, boxesDrawn);
}

fn noBorders(o: *Outer, _: void) !bool {
    var g: Grid = try .load(o);
    defer g.deinit();
    return !g.hasBoxChars();
}

fn waitNoBorders(o: *Outer) !void {
    return o.waitFor("no pane borders", {}, noBorders);
}

/// Whether focus is inside the first pane and an adjacent divider has the accent.
fn accentIs(o: *Outer, boxes: []const Box) !bool {
    var g: Grid = try .load(o);
    defer g.deinit();
    const cursor = o.term.screens.active.cursor;
    if (!boxes[0].contains(cursor.x, cursor.y)) return false;
    const b = boxes[0];
    var found = false;
    for (b.y..b.y + b.rows) |y| {
        for ([_]usize{ b.x -| 1, b.x + b.cols - 1 }) |x| {
            if (x < g.sidebarCols() or x >= g.rs.cols or g.cp(x, y) != 0x2502) continue;
            const fg = g.fg(x, y);
            if (fg == .palette and fg.palette == 6) found = true;
        }
    }
    for (b.x..b.x + b.cols) |x| {
        for ([_]usize{ b.y -| 1, b.y + b.rows - 1 }) |y| {
            if (y >= g.rs.rows or g.cp(x, y) != 0x2500) continue;
            const fg = g.fg(x, y);
            if (fg == .palette and fg.palette == 6) found = true;
        }
    }
    if (!found) return false;
    return true;
}

/// Waits until `boxes[0]` has focus and an accented shared divider.
fn waitAccent(o: *Outer, boxes: []const Box) !void {
    return o.waitFor("the accent border", boxes, accentIs);
}

/// Sends the prefix and then `keys`.
fn prefixed(o: *Outer, comptime keys: []const u8) !void {
    try o.send("\x02" ++ keys);
}

/// Moves the focused shell into a new `two` directory and waits until it is there.
fn cdTwo(o: *Outer) !void {
    try o.send("mkdir two && cd two && echo in-$(basename $PWD)\r");
    try o.waitLine("in-two");
}

fn caseName(ctx: *Ctx) []const u8 {
    return std.fs.path.basename(ctx.dir);
}

fn workspacesTabsAndSplits(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try prefixed(o, "v");
    try waitBoxes(o, &.{ left_half, right_half });
    try prefixed(o, "-");
    try waitBoxes(o, &.{ left_half, right_top, right_bottom });
    try waitAccent(o, &.{ right_bottom, left_half, right_top });

    try prefixed(o, "h");
    try waitAccent(o, &.{ left_half, right_top, right_bottom });
    try o.send("echo left$((10+1))\r");
    try waitTextIn(o, "left11", left_half);
    try prefixed(o, "l");
    try waitAccent(o, &.{ right_top, left_half, right_bottom });
    try o.send("echo top$((10+2))\r");
    try waitTextIn(o, "top12", right_top);
    try prefixed(o, "j");
    try waitAccent(o, &.{ right_bottom, left_half, right_top });
    try o.send("echo bottom$((10+3))\r");
    try waitTextIn(o, "bottom13", right_bottom);
    try prefixed(o, "k");
    try waitAccent(o, &.{ right_top, left_half, right_bottom });
    try o.send("\x02\x1b[B");
    try waitAccent(o, &.{ right_bottom, left_half, right_top });

    const name = caseName(ctx);
    try prefixed(o, "c");
    try waitNoBorders(o);
    try o.waitLine("$");
    try cdTwo(o);
    try createWorkspace(o);
    // Finish each shell's startup output before hiding the workspace.
    // Otherwise a late prompt legitimately marks it as having activity.
    try o.send("echo workspace$((20+1))\r");
    try o.waitLine("workspace21");
    try o.waitLine("$");
    try prefixed(o, "c");
    try o.send("echo tab$((20+2))\r");
    try o.waitLine("tab22");
    try o.waitLine("$");
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(ctx.gpa);
    try want.print(ctx.gpa, "1: {s}\n  1: ~, 3 panes\n  2: two, 1 pane (active)\n2: two (active)\n  1: two, 1 pane\n  2: two, 1 pane (active)\n", .{name});
    try ctx.waitList(want.items);

    try prefixed(o, "w1\r");
    try prefixed(o, "1");
    try waitBoxes(o, &.{ left_half, right_top, right_bottom });
    try waitTextIn(o, "left11", left_half);
    try waitTextIn(o, "top12", right_top);
    try waitTextIn(o, "bottom13", right_bottom);
    try waitAccent(o, &.{ right_bottom, left_half, right_top });

    try prefixed(o, "x");
    try waitBoxes(o, &.{ left_half, right_half });
    try waitAccent(o, &.{ right_half, left_half });
    try waitTextIn(o, "top12", right_half);
    try prefixed(o, "x");
    try waitNoBorders(o);
    try o.waitText("left11");
    try o.send("clear; tput cols; tput lines\r");
    try o.waitLine(decimal(area.cols));
    try o.waitLine(decimal(area.rows));
    want.clearRetainingCapacity();
    try want.print(ctx.gpa, "1: {s} (active)\n  1: ~, 1 pane (active)\n  2: two, 1 pane\n2: two\n  1: two, 1 pane\n  2: two, 1 pane (active)\n", .{name});
    try ctx.waitList(want.items);
}

fn movingATabReordersTheTabRow(ctx: *Ctx) !void {
    for ([_]Outer.Keyboard{ .kitty, .legacy }) |keyboard| {
        const o = try attachedAs(ctx, keyboard);
        const name = caseName(ctx);
        try prefixed(o, "c");
        try cdTwo(o);
        var want: std.ArrayList(u8) = .empty;
        defer want.deinit(ctx.gpa);
        try want.print(ctx.gpa, "1: {s} (active)\n  1: ~, 1 pane\n  2: two, 1 pane (active)\n", .{name});
        try ctx.waitList(want.items);
        try o.press(char('H', .{ .alt = true }));
        want.clearRetainingCapacity();
        try want.print(ctx.gpa, "1: {s} (active)\n  1: two, 1 pane (active)\n  2: ~, 1 pane\n", .{name});
        try ctx.waitList(want.items);
        try o.press(char('H', .{ .alt = true }));
        try o.press(char('L', .{ .alt = true }));
        want.clearRetainingCapacity();
        try want.print(ctx.gpa, "1: {s} (active)\n  1: ~, 1 pane\n  2: two, 1 pane (active)\n", .{name});
        try ctx.waitList(want.items);
        try expect(try ctx.run("kill-server") == 0, "the server stops between keyboards");
        _ = try o.waitExit();
        // So that the next keyboard starts from one fresh tab.
        for ([_][]const u8{ "two", "state/session.json" }) |sub| {
            const path = try std.fs.path.join(ctx.gpa, &.{ ctx.dir, sub });
            defer ctx.gpa.free(path);
            try std.Io.Dir.cwd().deleteTree(ctx.io, path);
        }
    }
}

fn zoomAndUnzoom(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try prefixed(o, "v");
    try waitBoxes(o, &.{ left_half, right_half });
    try o.send("clear; tput cols\r");
    try waitTextIn(o, decimal(right_half.content(area).cols), right_half);
    try prefixed(o, "z");
    try waitNoBorders(o);
    try o.send("clear; tput cols\r");
    try o.waitLine(decimal(area.cols));
    try prefixed(o, "z");
    try waitBoxes(o, &.{ left_half, right_half });
    try o.send("clear; tput cols\r");
    try waitTextIn(o, decimal(right_half.content(area).cols), right_half);
}

fn resizeModeMovesTheDivider(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try prefixed(o, "v");
    try waitBoxes(o, &.{ left_half, right_half });
    try prefixed(o, "rhh");
    // An unambiguous escape: a raw ESC followed at once by typing would read as alt+c.
    try o.waitKitty();
    try o.press(named(.escape, .{}));
    const resized_left, const resized_right = comptime area.splitRightBy(even - 2 * resize_step);
    try waitBoxes(o, &.{ resized_left, resized_right });
    try o.send("clear; tput cols\r");
    try waitTextIn(o, decimal(resized_right.content(area).cols), resized_right);
    try prefixed(o, "h");
    try o.send("clear; tput cols\r");
    try waitTextIn(o, decimal(resized_left.content(area).cols), resized_left);
}

fn exitCascadesToTheServer(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    const pid = (try ctx.serverPid()) orelse return error.ServerNotFound;
    try prefixed(o, "v");
    try prefixed(o, "c");
    try cdTwo(o);
    try createWorkspace(o);
    const name = caseName(ctx);
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(ctx.gpa);
    try want.print(ctx.gpa, "1: {s}\n  1: ~, 2 panes\n  2: two, 1 pane (active)\n2: two (active)\n  1: two, 1 pane (active)\n", .{name});
    try ctx.waitList(want.items);

    try o.send("exit\r");
    want.clearRetainingCapacity();
    try want.print(ctx.gpa, "1: {s} (active)\n  1: ~, 2 panes\n  2: two, 1 pane (active)\n", .{name});
    try ctx.waitList(want.items);
    try o.send("exit\r");
    want.clearRetainingCapacity();
    try want.print(ctx.gpa, "1: {s} (active)\n  1: ~, 2 panes (active)\n", .{name});
    try ctx.waitList(want.items);
    try waitBoxes(o, &.{ left_half, right_half });
    try o.send("exit\r");
    try waitNoBorders(o);
    try o.send("exit\r");
    try expect(try o.waitExit() == 0, "the client exits 0");
    try expect(try o.hasLine("exited"), "the client prints \"exited\"");
    try ctx.waitServerGone(pid);
    try expect(!ctx.socketExists(), "the socket path is removed");
}

fn workspaceDirectoriesCanChange(ctx: *Ctx) !void {
    const setup = try ctx.sh("mkdir repo-a repo-b; git -C repo-a init -b alpha; git -C repo-b init -b beta");
    defer ctx.gpa.free(setup);
    const o = try ctx.attachSized(120, 24);
    try o.waitLine("$");
    try o.waitKitty();
    try prefixed(o, "N");
    try o.waitText(" new workspace ");
    try o.press(named(.escape, .{}));
    try o.waitGone(" new workspace ");
    try listWith(ctx, "1: {s} (active)\n  1: ~, 1 pane (active)\n", .{caseName(ctx)});
    try prefixed(o, "N");
    try o.waitText(" new workspace ");
    try o.press(char('u', ctrl));
    try typeText(o, "missing-directory");
    try o.press(named(.enter, .{}));
    try o.waitText("Directory does not exist");
    try o.press(char('u', ctrl));
    try typeText(o, "~/repo-a");
    try o.press(named(.enter, .{}));
    try o.waitGone(" new workspace ");
    try o.waitText("alpha");
    const a = try ctx.gpa.print("{s}/repo-a", .{ctx.dir});
    defer ctx.gpa.free(a);
    const b = try ctx.gpa.print("{s}/repo-b", .{ctx.dir});
    defer ctx.gpa.free(b);
    try o.send("export KEPT=alive; clear; pwd\r");
    try o.waitLine(a);
    try o.rightClick(5, 2);
    try o.waitText("Change directory");
    try o.send("j\r");
    try o.waitText(" change directory ");
    try o.press(char('u', ctrl));
    try typeText(o, "../repo-b");
    try o.press(named(.enter, .{}));
    try o.waitGone(" change directory ");
    try o.waitText("beta");
    try o.waitText("2 repo-b");
    try o.send("clear; pwd; echo KEPT-$KEPT\r");
    try o.waitLine(a);
    try o.waitLine("KEPT-alive");
    try prefixed(o, "c");
    try o.waitText("2 repo-b");
    try o.send("pwd\r");
    try o.waitLine(b);
    try prefixed(o, "W");
    try renameTo(o, " rename workspace ", "Project");
    try prefixed(o, "C");
    try o.waitText(" change directory ");
    try o.press(char('u', ctrl));
    try o.paste(a);
    try o.press(named(.enter, .{}));
    try o.waitGone(" change directory ");
    try o.waitText("alpha");
    try o.waitText("2 Project");
    try expect(try ctx.run("kill-server") == 0, "saving directory changes");
    _ = try o.waitExit();
    const restored = try ctx.attachSized(120, 24);
    try restored.waitText("2 Project");
    try restored.waitText("alpha");
    try prefixed(restored, "c");
    try restored.send("pwd\r");
    try restored.waitLine(a);
}

fn createWorkspace(o: *Outer) !void {
    try prefixed(o, "N");
    try o.waitText(" new workspace ");
    try o.press(named(.enter, .{}));
    try o.waitGone(" new workspace ");
}

fn interactiveShellFallbacks(ctx: *Ctx) !void {
    const o = try Outer.spawn(ctx, &.{ "/usr/bin/env", "SHELL=/no-such-kiwa-shell", ctx.kiwa.ptr, null }, .{ .cols = 120 });
    defer o.destroy();
    try o.waitLine("$");
    try o.send("mkdir gone && cd gone && echo in-$(basename $PWD)\r");
    try o.waitLine("in-gone");
    ctx.gpa.free(try ctx.sh("rmdir gone"));
    try prefixed(o, "v");
    const left, const right = tabArea(120, 24).splitRight();
    try waitBoxes(o, &.{ left, right });
    try o.send("pwd\r");
    try waitTextIn(o, ctx.dir, right);
}

fn newPanesStartInTheFocusedDirectory(ctx: *Ctx) !void {
    // Wide enough for the case directory's path inside half a split.
    const o = try ctx.attachSized(120, 24);
    try o.waitLine("$");
    try o.send("mkdir sub && cd sub && echo in-$(basename $PWD)\r");
    try o.waitLine("in-sub");
    try prefixed(o, "v");
    const left, const right = tabArea(120, 24).splitRight();
    try waitBoxes(o, &.{ left, right });
    try o.send("clear; pwd\r");
    const sub = try ctx.gpa.print("{s}/sub", .{ctx.dir});
    defer ctx.gpa.free(sub);
    try waitTextIn(o, sub, right);
    // A reported OSC 7 directory wins over the shell's actual one.
    try o.send("clear; mkdir '../o d'; printf '\\033]7;file://localhost%s/o%%20d\\007' \"$(dirname \"$PWD\")\"\r");
    _ = try o.pump(200);
    try prefixed(o, "-");
    try o.send("pwd\r");
    const osc = try ctx.gpa.print("{s}/o d", .{ctx.dir});
    defer ctx.gpa.free(osc);
    try o.waitText(osc);
    try prefixed(o, "c");
    try waitNoBorders(o);
    try o.send("pwd\r");
    try o.waitLine(ctx.dir);
}

/// Whether a process runs with exactly this command line.
fn processRuns(ctx: *Ctx, cmdline: []const u8) !bool {
    var procs: os.Processes = try .init(ctx.gpa, ctx.io);
    defer procs.deinit();
    var buf: [128 * 1024]u8 = undefined;
    while (try procs.next(&buf)) |p| if (std.mem.eql(u8, p.argv, cmdline)) return true;
    return false;
}

/// Starts `sleep <unique number>` in the focused pane and waits until it runs.
/// Returns its command line for `processRuns`.
fn startSleep(ctx: *Ctx, o: *Outer) ![]u8 {
    const arg = 4_100_000 + @as(u32, @intCast(sys.getpid()));
    const cmdline = try ctx.gpa.print("sleep\x00{d}\x00", .{arg});
    errdefer ctx.gpa.free(cmdline);
    var cmd: [64]u8 = undefined;
    try o.send(try std.mem.print(&cmd, "sleep {d}\r", .{arg}));
    const deadline = now() + 5 * std.time.ns_per_s;
    while (!try processRuns(ctx, cmdline)) {
        if (now() > deadline) return error.SleepDidNotStart;
        sleepMs(20);
    }
    return cmdline;
}

fn closingARunningProgramAsks(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.waitKitty();
    const name = caseName(ctx);
    try prefixed(o, "v");
    try waitBoxes(o, &.{ left_half, right_half });
    const cmdline = try startSleep(ctx, o);
    defer ctx.gpa.free(cmdline);
    try prefixed(o, "x");
    try o.waitText("close pane? sleep is running");
    try expect(try o.contains("y close  n cancel"), "the dialog shows its keys");
    try waitCursorHidden(o);
    try o.send("n");
    try o.waitGone("close pane?");
    try waitBoxes(o, &.{ left_half, right_half });
    try prefixed(o, "x");
    try o.waitText("close pane?");
    try o.press(named(.escape, .{}));
    try o.waitGone("close pane?");
    try expect(try processRuns(ctx, cmdline), "n and esc keep the program running");
    try prefixed(o, "x");
    try o.waitText("close pane?");
    try o.send("y");
    try waitNoBorders(o);
    const closed = now() + 3 * std.time.ns_per_s;
    while (try processRuns(ctx, cmdline)) {
        if (now() > closed) return error.SleepSurvivedClose;
        sleepMs(20);
    }
    try o.send("echo still$((1+1))\r");
    try o.waitLine("still2");
    try listWith(ctx, "1: {s} (active)\n  1: ~, 1 pane (active)\n", .{name});

    // An idle shell closes without asking.
    try prefixed(o, "c");
    try o.waitText(" 2 ~ ");
    try prefixed(o, "x");
    try o.waitGone(" 2 ~ ");
    try expect(!try o.contains("close pane?"), "an idle shell closes without a dialog");

    try prefixed(o, "c");
    try o.waitText(" 2 ~ ");
    const in_tab = try startSleep(ctx, o);
    defer ctx.gpa.free(in_tab);
    try prefixed(o, "1");
    try o.waitLine("$");
    // The tab menu's Close asks about a program in a tab the user is not viewing.
    try o.rightClick(area.x + 7, tab_row);
    try o.waitText("New tab");
    try o.click(35, 3);
    try o.waitText("close tab? sleep is running");
    try o.send("y");
    try listWith(ctx, "1: {s} (active)\n  1: ~, 1 pane (active)\n", .{name});

    try createWorkspace(o);
    try waitHighlighted(o, 2);
    const in_workspace = try startSleep(ctx, o);
    defer ctx.gpa.free(in_workspace);
    try prefixed(o, "D");
    try o.waitText("close workspace? sleep is running");
    try o.click(1, 1);
    try o.waitGone("close workspace?");
    try listWith(ctx, "1: {s}\n  1: ~, 1 pane (active)\n2: {s} (active)\n  1: sleep · ~, 1 pane (active)\n", .{ name, name });
    try prefixed(o, "D");
    try o.waitText("close workspace? sleep is running");
    try o.send("y");
    try listWith(ctx, "1: {s} (active)\n  1: ~, 1 pane (active)\n", .{name});
}

fn tinyClientKeepsTheSplit(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try prefixed(o, "v");
    try prefixed(o, "-");
    try waitBoxes(o, &.{ left_half, right_top, right_bottom });
    for ([_][2]u16{ .{ 5, 3 }, .{ 2, 1 }, .{ 9, 2 } }) |size| {
        try o.resize(size[0], size[1]);
        _ = try o.pump(200);
    }
    try o.resize(80, 24);
    try waitBoxes(o, &.{ left_half, right_top, right_bottom });
    try o.send("clear; tput cols; tput lines\r");
    try waitTextIn(o, decimal(right_bottom.content(area).cols), right_bottom);
    try waitTextIn(o, decimal(right_bottom.content(area).rows), right_bottom);
}

/// The highest counter each producer `N:` shows on screen.
fn producerCounts(o: *Outer) ![10]u32 {
    var g: Grid = try .load(o);
    defer g.deinit();
    var best: [10]u32 = @splat(0);
    for (0..g.rs.rows) |y| for (0..g.rs.cols) |x| {
        const d = g.cp(x, y);
        if (d < '0' or d > '9' or x + 2 >= g.rs.cols or g.cp(x + 1, y) != ':') continue;
        if (x > 0 and g.cp(x - 1, y) != ' ' and g.cp(x - 1, y) != 0x2502) continue;
        var n: u32 = 0;
        var i = x + 2;
        while (i < g.rs.cols and g.cp(i, y) >= '0' and g.cp(i, y) <= '9') : (i += 1) n = n * 10 + (g.cp(i, y) - '0');
        if (i == x + 2) continue;
        best[d - '0'] = @max(best[d - '0'], n);
    };
    return best;
}

const Ahead = struct { base: [10]u32, by: u32, count: usize = 10 };

fn producersAhead(o: *Outer, a: Ahead) !bool {
    const now_counts = try producerCounts(o);
    for (now_counts[0..a.count], a.base[0..a.count]) |n, b| if (n < b + a.by) return false;
    return true;
}

fn hiddenProducers(ctx: *Ctx, count: usize, duration_ms: u32, advance: u32) !void {
    // A 240x64 tab area, beside the sidebar and under the tab row.
    const o = try ctx.attachSized(266, 65);
    try o.waitLine("$");
    try prefixed(o, "c");
    for (0..count) |i| {
        if (i > 0) try o.send(if (i % 2 == 1) "\x02v" else "\x02-");
        var cmd: [96]u8 = undefined;
        try o.send(try std.mem.print(&cmd, "clear; i=0; while :; do echo {d}:$i; i=$((i+1)); sleep 0.033; done\r", .{i}));
    }
    try o.waitFor("every producer", Ahead{ .base = @splat(0), .by = 5, .count = count }, producersAhead);
    // The loops' foreground flips between the shell and `sleep`; a fixed
    // name keeps that out of the tab row.
    try prefixed(o, "T");
    try o.waitText(" rename tab ");
    try o.press(char('u', ctrl));
    try o.send("producers");
    try o.press(named(.enter, .{}));
    try o.waitText(" 2 producers ");
    const before = try producerCounts(o);
    try prefixed(o, "1");
    try o.waitLine("$");
    const renders = try ctx.counter("renders");
    _ = try o.pump(300);
    const bytes = try o.pump(duration_ms);
    const hidden_renders = try ctx.counter("renders") - renders;
    std.debug.print("    {d} hidden producers, {d} ms: {d} outer bytes, {d} renders\n", .{ count, duration_ms, bytes, hidden_renders });
    try expect(bytes == 0, "hidden producers send no outer bytes");
    // The activity marker may still be drawn, once, after the switch.
    try expect(hidden_renders <= 1, "hidden producers cause at most one render");
    try prefixed(o, "2");
    try o.waitFor("the producers' latest output", Ahead{ .base = before, .by = advance, .count = count }, producersAhead);
}

fn hiddenProducersDrawNothing(ctx: *Ctx) !void {
    try hiddenProducers(ctx, 1, 300, 5);
}

fn tenHiddenProducersDrawNothing(ctx: *Ctx) !void {
    try hiddenProducers(ctx, 10, 3000, 50);
}

const Mark = struct { x: usize, y: usize, cp: u21 };

fn cellIs(o: *Outer, m: Mark) !bool {
    var g: Grid = try .load(o);
    defer g.deinit();
    return g.cp(m.x, m.y) == m.cp;
}

fn waitCell(o: *Outer, what: []const u8, x: usize, y: usize, cp: u21) !void {
    return o.waitFor(what, Mark{ .x = x, .y = y, .cp = cp }, cellIs);
}

fn sidebarIs(o: *Outer, cols: usize) !bool {
    var g: Grid = try .load(o);
    defer g.deinit();
    return g.sidebarCols() == cols;
}

fn waitSidebar(o: *Outer, cols: usize) !void {
    return o.waitFor(if (cols == 26) "the expanded sidebar" else "the collapsed sidebar", cols, sidebarIs);
}

/// Whether row `y` is highlighted across the expanded sidebar.
fn rowHighlighted(o: *Outer, y: usize) !bool {
    var g: Grid = try .load(o);
    defer g.deinit();
    return g.highlighted(0, y) and g.highlighted(24, y) and !g.highlighted(25, y);
}

fn waitHighlighted(o: *Outer, y: usize) !void {
    return o.waitFor("a highlighted workspace", y, rowHighlighted);
}

fn cursorAt(o: *Outer, at: [2]usize) !bool {
    var g: Grid = try .load(o);
    defer g.deinit();
    const vp = g.rs.cursor.viewport orelse return false;
    return vp.x == at[0] and vp.y == at[1] and o.term.modes.get(.cursor_visible);
}

fn waitCursor(o: *Outer, x: usize, y: usize) !void {
    return o.waitFor("the cursor", [2]usize{ x, y }, cursorAt);
}

fn cursorHidden(o: *Outer, _: void) !bool {
    return !o.term.modes.get(.cursor_visible);
}

fn waitCursorHidden(o: *Outer) !void {
    return o.waitFor("a hidden cursor", {}, cursorHidden);
}

fn hostname() []const u8 {
    const S = struct {
        var uts: libc.utsname = undefined;
    };
    _ = libc.uname(&S.uts);
    return std.mem.sliceTo(&S.uts.nodename, 0);
}

fn titleIs(o: *Outer, want: []const u8) !bool {
    return std.mem.eql(u8, o.term.getTitle() orelse "", want);
}

fn freshAttachShowsTheChrome(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    var g: Grid = try .load(o);
    defer g.deinit();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(ctx.gpa);
    try expect(std.mem.startsWith(u8, try g.rowText(&buf, 0, 0), " Workspaces "), "the sidebar header is on the top row");
    try expect(std.mem.startsWith(u8, try g.rowText(&buf, 1, 0), " 1 ws "), "workspace 1 is listed under the header");
    try expect(g.highlighted(0, 1) and g.highlighted(sidebar_cols - 2, 1), "workspace 1 is highlighted across the sidebar");
    const sidebar_body: Box = .{ .x = 0, .y = area.y, .cols = sidebar_cols - 1, .rows = area.rows };
    const controls = g.findIn("+ new", sidebar_body) orelse return error.MissingSidebarControl;
    const host = g.findIn("Host", sidebar_body) orelse return error.MissingSidebarDetails;
    try expect(controls[1] < host[1], "new is above the information section");
    try expect(g.cp(sidebar_cols - 2, controls[1]) == 0x00ab, "the collapse control sits before the divider");
    for (0..area.bottom()) |y| try expect(g.cp(sidebar_cols - 1, y) == 0x2502, "the divider runs down the sidebar's right edge");
    try expect(std.mem.eql(u8, try g.rowText(&buf, tab_row, area.x), " 1 ~  +"), "the tab row shows tab 1 and +");
    try expect(g.highlighted(area.x, tab_row) and g.highlighted(area.x + 4, tab_row) and !g.highlighted(area.x + 5, tab_row), "the active tab is highlighted");
    try expect(g.cp(area.x, area.y) == '$', "the prompt starts the tab area");
    try waitCursor(o, area.x + 2, area.y);
}

fn activityMarksOtherWorkspaces(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.send("sleep 1; echo out; sleep 1; printf '\\a'\r");
    try o.waitText("printf");
    try createWorkspace(o);
    try waitHighlighted(o, 2);
    const marker = sidebar_cols - 3;
    try waitCell(o, "the output marker on workspace 1", marker, 1, 0x2022);
    {
        var g: Grid = try .load(o);
        defer g.deinit();
        const fg = g.fg(marker, 1);
        try expect(fg == .palette and fg.palette == 3, "the marker is drawn in palette color 3");
        try expect(g.cp(marker, 2) == ' ', "the viewed workspace has no marker");
    }
    try waitCell(o, "the bell marker on workspace 1", marker, 1, '!');
    try prefixed(o, "w1\r");
    try waitHighlighted(o, 1);
    try waitCell(o, "no marker on the viewed workspace", marker, 1, ' ');
}

fn activityMarksUnseenTabs(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try prefixed(o, "T");
    try renameTo(o, " rename tab ", "worker");
    try o.send("sleep 2; echo tab-output; sleep 2; printf '\\a'\r");
    try o.waitText("printf");
    try prefixed(o, "c");
    try o.waitText(" 2 ~ ");
    try waitCell(o, "the output marker on tab 1", area.x + 10, tab_row, 0x2022);
    try waitTextIn(o, "worker !", tab_row_box);
    try createWorkspace(o);
    try prefixed(o, "w1\r");
    try waitTextIn(o, "worker !", tab_row_box);
    try prefixed(o, "1");
    try o.waitGone("worker !");
    try o.waitText("tab-output");
}

fn sidebarCollapsesAndExpands(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try prefixed(o, "b");
    try waitSidebar(o, collapsed_sidebar_cols);
    {
        var g: Grid = try .load(o);
        defer g.deinit();
        try expect(g.cp(1, 0) == '1' and g.highlighted(0, 0) and g.highlighted(2, 0), "workspace 1 is highlighted in the collapsed sidebar");
        try expect(g.cp(2, area.lastRow()) == 0x00bb, "the expand control is on the last row");
    }
    try o.send("clear; tput cols\r");
    try o.waitLine(decimal(tabAreaBeside(collapsed_sidebar_cols, 80, 24).cols));
    try prefixed(o, "b");
    try waitSidebar(o, sidebar_cols);
    try o.send("clear; tput cols\r");
    try o.waitLine(decimal(area.cols));
    try o.resize(50, 24);
    try waitSidebar(o, collapsed_sidebar_cols);
    try o.send("clear; tput cols\r");
    try o.waitLine(decimal(tabAreaBeside(collapsed_sidebar_cols, 50, 24).cols));
    try o.resize(100, 24);
    try waitSidebar(o, sidebar_cols);
    try o.send("clear; tput cols\r");
    try o.waitLine(decimal(tabArea(100, 24).cols));
}

fn navigateModeSwitchesWorkspaces(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.waitKitty();
    try createWorkspace(o);
    try waitHighlighted(o, 2);
    // The new shell's late prompt would otherwise mark the hidden workspace.
    try o.waitLine("$");
    try prefixed(o, "w1\r");
    try waitHighlighted(o, 1);
    const name = caseName(ctx);
    var first: std.ArrayList(u8) = .empty;
    defer first.deinit(ctx.gpa);
    try first.print(ctx.gpa, "1: {s} (active)\n  1: ~, 1 pane (active)\n2: {s}\n  1: ~, 1 pane (active)\n", .{ name, name });
    var second: std.ArrayList(u8) = .empty;
    defer second.deinit(ctx.gpa);
    try second.print(ctx.gpa, "1: {s}\n  1: ~, 1 pane (active)\n2: {s} (active)\n  1: ~, 1 pane (active)\n", .{ name, name });
    try ctx.waitList(first.items);

    try prefixed(o, "w");
    try o.waitText(" NAVIGATE ");
    try waitCell(o, "the navigate cursor on workspace 1", 0, 1, 0x25b6);
    try waitCursorHidden(o);
    try o.send("j");
    try waitCell(o, "the navigate cursor on workspace 2", 0, 2, 0x25b6);
    try o.press(named(.enter, .{}));
    try waitHighlighted(o, 2);
    try o.waitGone(" NAVIGATE ");
    try expect(!try o.contains("\u{25b6}"), "the navigate cursor is gone");
    try ctx.waitList(second.items);

    try prefixed(o, "w");
    try waitCell(o, "the navigate cursor on workspace 2", 0, 2, 0x25b6);
    try o.send("k");
    try waitCell(o, "the navigate cursor on workspace 1", 0, 1, 0x25b6);
    try o.press(named(.escape, .{}));
    try o.waitGone(" NAVIGATE ");
    try o.send("echo stayed\r");
    try o.waitLine("stayed");
    try ctx.waitList(second.items);
}

fn keyHelpOpensAndCloses(ctx: *Ctx) !void {
    // Tall and wide enough that the box leaves the first pane rows visible.
    const o = try ctx.attachSized(120, 40);
    try o.waitLine("$");
    try o.waitKitty();
    try o.send("sleep 1; echo under$((1+1))\r");
    try o.waitText("sleep 1");
    try prefixed(o, "?");
    try o.waitText("send ctrl+b to the pane");
    try waitCursorHidden(o);
    try expect(try o.contains("h j k l, arrows  focus the pane in that direction"), "the help lists the focus keys");
    try o.waitLine("under2");
    try expect(try o.contains("send ctrl+b to the pane"), "the help stays open while the pane updates");
    try o.press(named(.escape, .{}));
    try o.waitGone("send ctrl+b to the pane");
    try waitNoBorders(o);
    try o.send("echo after\r");
    try o.waitLine("after");
}

fn outerTitleNamesTheWorkspace(ctx: *Ctx) !void {
    const o = try ctx.attach();
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(ctx.gpa);
    o.capture = &seen;
    try o.waitLine("$");
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(ctx.gpa);
    try want.print(ctx.gpa, "{s}: {s}", .{ hostname(), caseName(ctx) });
    try o.waitFor("the outer title", want.items, titleIs);
    try prefixed(o, "c");
    try o.waitText(" 2 ~ ");
    _ = try o.pump(200);
    try expect(std.mem.count(u8, seen.items, "\x1b]2;") == 1, "an unchanged title is not sent again");
    try cdTwo(o);
    try createWorkspace(o);
    var two: std.ArrayList(u8) = .empty;
    defer two.deinit(ctx.gpa);
    try two.print(ctx.gpa, "{s}: two", .{hostname()});
    try o.waitFor("the new workspace's title", two.items, titleIs);
    try prefixed(o, "w1\r");
    try o.waitFor("the first workspace's title", want.items, titleIs);
    try prefixed(o, "q");
    try expect(try o.waitExit() == 0, "the client detaches");
    const save = std.mem.indexOf(u8, seen.items, "\x1b[22;2t") orelse return error.TitleNotSaved;
    const restore = std.mem.lastIndexOf(u8, seen.items, "\x1b[23;2t") orelse return error.TitleNotRestored;
    try expect(save < std.mem.indexOf(u8, seen.items, "\x1b]2;").?, "the title is saved before Kiwa sets one");
    try expect(restore > std.mem.lastIndexOf(u8, seen.items, "\x1b]2;").?, "the title is restored after the last one Kiwa set");
    // ghostty-vt parses CSI 22/23 t but keeps no title stack.
    std.debug.print("    the outer model's title after detach: \"{s}\"\n", .{o.term.getTitle() orelse ""});
}

fn cursorFollowsTheFocusedPane(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.send("clear\r");
    try waitCursor(o, area.x + 2, area.y);
    try prefixed(o, "v");
    try waitBoxes(o, &.{ left_half, right_half });
    try waitCursor(o, right_half.x + 2, right_half.y);
    try o.send("echo hi\r");
    try waitCursor(o, right_half.x + 2, right_half.y + 2);
    try prefixed(o, "h");
    try waitAccent(o, &.{ left_half, right_half });
    try waitCursor(o, left_half.x + 2, left_half.y);
}

fn listWith(ctx: *Ctx, comptime fmt: []const u8, args: anytype) !void {
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(ctx.gpa);
    try want.print(ctx.gpa, fmt, args);
    try ctx.waitList(want.items);
}

fn clicksSwitchWorkspacesAndTabs(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    const name = caseName(ctx);
    try clickSidebarText(o, "+ new", 0);
    try o.waitText(" new workspace ");
    try o.press(named(.enter, .{}));
    try o.waitGone(" new workspace ");
    try waitHighlighted(o, 2);
    // The new shell's late prompt would otherwise mark the hidden workspace.
    try o.waitLine("$");
    try listWith(ctx, "1: {s}\n  1: ~, 1 pane (active)\n2: {s} (active)\n  1: ~, 1 pane (active)\n", .{ name, name });
    try o.click(10, 1);
    try waitHighlighted(o, 1);
    try listWith(ctx, "1: {s} (active)\n  1: ~, 1 pane (active)\n2: {s}\n  1: ~, 1 pane (active)\n", .{ name, name });
    try o.waitLine("$");
    try o.click(area.x + 7, tab_row);
    try o.waitText(" 2 ~ ");
    try listWith(ctx, "1: {s} (active)\n  1: ~, 1 pane\n  2: ~, 1 pane (active)\n2: {s}\n  1: ~, 1 pane (active)\n", .{ name, name });
    try o.click(area.x + 2, tab_row);
    try listWith(ctx, "1: {s} (active)\n  1: ~, 1 pane (active)\n  2: ~, 1 pane\n2: {s}\n  1: ~, 1 pane (active)\n", .{ name, name });
    try clickSidebarText(o, "menu", 8);
    try waitSidebar(o, collapsed_sidebar_cols);
    try o.send("clear; tput cols\r");
    try o.waitLine(decimal(tabAreaBeside(collapsed_sidebar_cols, 80, 24).cols));
    try o.click(2, area.lastRow());
    try waitSidebar(o, sidebar_cols);
    try o.send("clear; tput cols\r");
    try o.waitLine(decimal(area.cols));
}

fn clickFocusesPanes(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try prefixed(o, "v");
    try waitBoxes(o, &.{ left_half, right_half });
    try waitAccent(o, &.{ right_half, left_half });
    try o.click(left_half.x + 5, left_half.y + 5);
    try waitAccent(o, &.{ left_half, right_half });
    try o.send("echo left$((1+1))\r");
    try waitTextIn(o, "left2", left_half);
    try o.click(right_half.x + 5, right_half.y + 5);
    try waitAccent(o, &.{ right_half, left_half });
    try o.send("echo right$((1+2))\r");
    try waitTextIn(o, "right3", right_half);
}

/// Asks for OSC 7501 support, then DA1, and prints both replies. A reply
/// ahead of DA1 means the terminal supports the protocol, as pi detects it.
const program_status_query =
    \\import os, termios, tty
    \\old = termios.tcgetattr(0)
    \\tty.setraw(0)
    \\os.write(1, b"\x1b]7501;?\x1b\\\x1b[c")
    \\data = b""
    \\while not data.endswith(b"c"):
    \\    data += os.read(0, 64)
    \\termios.tcsetattr(0, termios.TCSADRAIN, old)
    \\osc, _, rest = data.partition(b"\x1b\\")
    \\print("answered first", osc.startswith(b"\x1b]7501;") and rest.startswith(b"\x1b[?"))
    \\for pair in osc[len(b"\x1b]7501;"):].split(b":"):
    \\    print("pair", pair.decode())
;

/// Sends one OSC 7501 report from the pane's shell.
fn report(o: *Outer, comptime pairs: []const u8) !void {
    try o.send("printf '\\033]7501;" ++ pairs ++ "\\033\\\\'\r");
}

fn programStatusShowsInTheSidebar(ctx: *Ctx) !void {
    const script = try ctx.gpa.print("{s}/query.py", .{ctx.dir});
    defer ctx.gpa.free(script);
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = script, .data = program_status_query });
    const o = try attachedWithPrompt(ctx);
    try o.send("python3 query.py\r");
    // The reply comes before DA1's and lists what Kiwa accepts (revision 0.4).
    try o.waitLine("answered first True");
    try o.waitLine("pair ?");
    try o.waitLine("pair states=idle,working,done,blocked,error");
    try o.waitLine("pair kinds=permission,question,auth");
    try expect(!try o.contains("   · 1 "), "a query alone makes no record");

    try report(o, "state=working:app=pi");
    try o.waitText("   ● 1 pi");
    try report(o, "state=blocked:kind=question:app=pi");
    try o.waitText(" ? 1 pi");
    try report(o, "state=done:id=child");
    try o.send("echo child-sent\r");
    try o.waitLine("child-sent");
    try expect(try o.contains(" ? 1 pi"), "a child report leaves the root record alone");
    try report(o, "state=idle");
    try o.waitText(" · 1 ~");
    try report(o, "state=clear");
    try o.waitGone("   · 1 ~");

    try report(o, "state=working:app=pi");
    try o.waitText(" ● 1 pi");
    try o.send("printf '\\033]133;A\\033\\\\'\r");
    try o.waitGone("   ● 1 pi");
    try report(o, "state=done:app=pi");
    try o.waitText(" ✓ 1 pi");
    try o.send("printf '\\033]133;A\\033\\\\'; echo prompted\r");
    try o.waitLine("prompted");
    _ = try o.pump(100);
    try expect(try o.contains(" ✓ 1 pi"), "a new prompt keeps a done record");
}

fn clickingAnAgentShowsItsPane(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try createWorkspace(o);
    try waitHighlighted(o, 2);
    try o.waitLine("$");
    try prefixed(o, "v");
    try waitBoxes(o, &.{ left_half, right_half });
    try o.click(left_half.x + 5, left_half.y + 5);
    try waitAccent(o, &.{ left_half, right_half });
    try report(o, "state=blocked:kind=permission:app=pi");
    try o.waitText("   ! 1 pi");
    try o.click(right_half.x + 5, right_half.y + 5);
    try waitAccent(o, &.{ right_half, left_half });
    try prefixed(o, "w1\r");
    try waitHighlighted(o, 1);
    try clickSidebarText(o, "! 1 pi", 0);
    try waitHighlighted(o, 2);
    try waitAccent(o, &.{ left_half, right_half });
    try o.send("echo left$((1+1))\r");
    try waitTextIn(o, "left2", left_half);
}

fn navigatingToAnAgentShowsItsPane(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try createWorkspace(o);
    try waitHighlighted(o, 2);
    try o.waitLine("$");
    try prefixed(o, "v");
    try waitBoxes(o, &.{ left_half, right_half });
    try o.click(left_half.x + 5, left_half.y + 5);
    try waitAccent(o, &.{ left_half, right_half });
    try report(o, "state=blocked:kind=permission:app=pi");
    try o.waitText("   ! 1 pi");
    try o.click(right_half.x + 5, right_half.y + 5);
    try waitAccent(o, &.{ right_half, left_half });
    try prefixed(o, "w1\r");
    try waitHighlighted(o, 1);

    try prefixed(o, "w");
    try waitCell(o, "the navigate cursor on workspace 1", 0, 1, 0x25b6);
    try o.send("jj");
    try waitCell(o, "the navigate cursor on the agent row", 0, 3, 0x25b6);
    try o.send("j");
    _ = try o.pump(100);
    try waitCell(o, "the cursor stops at the last row", 0, 3, 0x25b6);
    try o.press(named(.enter, .{}));
    try o.waitGone(" NAVIGATE ");
    try waitHighlighted(o, 2);
    try waitAccent(o, &.{ left_half, right_half });
    try o.send("echo left$((1+1))\r");
    try waitTextIn(o, "left2", left_half);
}

fn writeAgentScript(ctx: *Ctx) !void {
    const script = try ctx.gpa.print("{s}/agent.sh", .{ctx.dir});
    defer ctx.gpa.free(script);
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = script, .data = "printf '\\033]7501;state=working:app=fake\\033\\\\'\nsleep 1\n" });
}

fn killedAgentLeavesNoRecord(ctx: *Ctx) !void {
    try writeAgentScript(ctx);
    const o = try attachedWithPrompt(ctx);
    try o.send("sh agent.sh\r");
    try o.waitText(" ● 1 fake");
    _ = try o.pump(300);
    try expect(try o.contains(" ● 1 fake"), "the record stays while its program is in front");
    try o.waitGone(" ● 1 fake");
}

fn quietAgentMakesNoWakes(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try report(o, "state=working:app=pi");
    try o.waitText(" ● 1 pi");
    // Past the report's last orphan and name checks, one interval after it.
    _ = try o.pump(1200);
    const pid = (try ctx.serverPid()) orelse return error.ServerNotFound;
    const before = try sample(ctx, pid);
    const bytes = try o.pump(5_000);
    const after = try sample(ctx, pid);
    const switches = after.switches - before.switches;
    std.debug.print("    quiet agent 5 s: server context switches={d}, outer bytes={d}\n", .{ switches, bytes });
    try expect(switches <= 2, "at most 2 server context switches in 5 s");
    try expect(bytes == 0, "no output reaches the outer terminal");
    try expect(try o.contains(" ● 1 pi"), "a quiet program keeps its record");
}

fn dragMovesTheBorder(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try prefixed(o, "v");
    try waitBoxes(o, &.{ left_half, right_half });
    try o.drag(.{ left_half.lastCol(), 10 }, .{ 42, 12 });
    const left, const right = comptime area.splitRightAt(dragAt(right_half.x, left_half.lastCol(), 42));
    try waitBoxes(o, &.{ left, right });
    try waitAccent(o, &.{ right, left });
    try o.send("clear; tput cols\r");
    try waitTextIn(o, decimal(right.content(area).cols), right);
    // A second drag on the shared divider stops at the minimum content size.
    try o.drag(.{ left.lastCol(), 3 }, .{ 2, 3 });
    const narrow, const wide = comptime area.splitRightAt(area.x + min_pane_cols + 1);
    try waitBoxes(o, &.{ narrow, wide });
    try o.send("clear; tput cols\r");
    try waitTextIn(o, decimal(wide.content(area).cols), wide);
    try prefixed(o, "h");
    try o.send("clear; tput cols\r");
    try waitTextIn(o, decimal(narrow.content(area).cols), narrow);
}

fn defaultShortcutsAndFooter(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.waitKitty();
    try expect(!try o.contains("ctrl+b ? help"), "normal mode has no persistent help hint");
    const bottom_row: Box = .{ .x = area.x, .y = area.lastRow(), .cols = area.cols, .rows = 1 };
    try o.send("clear; i=1; while [ $i -le 30 ]; do echo LINE-$i; i=$((i+1)); done; printf LAST-ROW\r");
    try waitTextIn(o, "LAST-ROW", bottom_row);
    try o.send("\x02");
    try o.waitText(" PREFIX ");
    {
        var g: Grid = try .load(o);
        defer g.deinit();
        try expect(g.findIn("1 ~", tab_row_box) != null, "prefix keeps the tab row visible");
        try expect(g.findIn("PREFIX", bottom_row) != null, "prefix help covers the bottom row");
        try expect(g.findIn("LAST-ROW", bottom_row) == null, "the help hides the pane's bottom row while it shows");
    }
    try o.send("\x1b");
    try waitTextIn(o, "LAST-ROW", bottom_row);
    try o.send("\x02");
    try o.waitText(" PREFIX ");
    try o.send("\\");
    try waitBoxes(o, &.{ left_half, right_half });
    try o.send("clear; echo RIGHT-$((20+2))\r");
    try waitTextIn(o, "RIGHT-22", right_half);
    try o.press(char('k', .{ .alt = true }));
    try waitAccent(o, &.{ left_half, right_half });
    try o.send("clear; echo LEFT-$((10+1))\r");
    try waitTextIn(o, "LEFT-11", left_half);
    try o.press(char('j', .{ .alt = true }));
    try waitAccent(o, &.{ right_half, left_half });
    try o.press(char('z', .{ .alt = true }));
    try waitNoBorders(o);
    try o.press(char('z', .{ .alt = true }));
    try waitBoxes(o, &.{ left_half, right_half });
    try o.press(char('o', .{ .alt = true }));
    try waitTextIn(o, "RIGHT-22", left_half);
    try waitTextIn(o, "LEFT-11", right_half);
    try waitAccent(o, &.{ left_half, right_half });
    try o.send("echo ROTATED-$((30+3))\r");
    try waitTextIn(o, "ROTATED-33", left_half);
    try prefixed(o, "c");
    try waitNoBorders(o);
    try o.press(char('h', .{ .alt = true }));
    try waitBoxes(o, &.{ left_half, right_half });
    try o.press(char('l', .{ .alt = true }));
    try waitNoBorders(o);
    try createWorkspace(o);
    try waitHighlighted(o, 2);
    try o.press(char('k', .{ .ctrl = true, .alt = true }));
    try waitHighlighted(o, 1);
    try o.press(char('j', .{ .ctrl = true, .alt = true }));
    try waitHighlighted(o, 2);
    try prefixed(o, "d");
    try expect(try o.waitExit() == 0, "prefix d detaches");
}

/// Find visible sidebar controls by label so layout changes do not break clicks.
fn clickSidebarText(o: *Outer, label: []const u8, offset: usize) !void {
    try o.waitText(label);
    var g: Grid = try .load(o);
    defer g.deinit();
    const at = g.findIn(label, .{ .x = 0, .y = 0, .cols = @intCast(g.sidebarCols() - 1), .rows = g.rs.rows }) orelse return error.MissingSidebarControl;
    try o.click(@intCast(at[0] + offset), @intCast(at[1]));
}

fn sidebarMenuAndDetails(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.waitText("Host");
    // Long hostnames wrap; the first line fits 23 terminal cells.
    const host = hostname();
    try o.waitText(host[0..@min(host.len, 23)]);
    try o.waitText("1 tab · 1 pane");
    try clickSidebarText(o, "~", 0);
    try o.waitText(" change directory ");
    try o.press(named(.escape, .{}));
    try clickSidebarText(o, "menu", 0);
    try o.waitText("Show keybindings");
    try o.press(named(.enter, .{}));
    try o.waitText("vsplit (left/right)");
    try o.press(named(.escape, .{}));
    const path = try ctx.gpa.print("{s}/.config/kiwa/config.toml", .{ctx.dir});
    defer ctx.gpa.free(path);
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = "[bindings]\n'prefix+g' = 'new_tab'\n" });
    try clickSidebarText(o, "menu", 0);
    try o.waitText("Reload config");
    try o.send("jj\r");
    try o.waitText("Configuration reloaded");
    try o.waitGone("Configuration reloaded");
    try prefixed(o, "g");
    try o.waitText("2 tabs · 2 panes");
    try clickSidebarText(o, "menu", 0);
    try o.waitText("Show keybindings");
    try o.press(named(.enter, .{}));
    try o.waitText("prefix+g");
    try o.press(named(.escape, .{}));
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = "invalid config\n" });
    try clickSidebarText(o, "menu", 0);
    try o.waitText("Reload config");
    try o.send("jj\r");
    try o.waitText("Reload config failed");
    try o.waitText("unchanged");
    try o.press(named(.enter, .{}));
    try prefixed(o, "g");
    try o.waitText("3 tabs · 3 panes");
    try o.send("export MENU_TOKEN=alive\r");
    try o.waitText("MENU_TOKEN");
    try clickSidebarText(o, "menu", 0);
    try o.waitText("Detach");
    try o.send("jjj\r");
    try expect(try o.waitExit() == 0, "menu detaches without stopping the session");
    // A fresh client validates the file before connecting to the existing server.
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = "" });
    const again = try ctx.attach();
    try again.waitText("MENU_TOKEN");
    try again.send("echo kept-$MENU_TOKEN\r");
    try again.waitLine("kept-alive");
}

/// Whether the cell at (`x`, `y`) has background color `r`, `g`, `b`.
const BgAt = struct { x: usize, y: usize, rgb: [3]u8 };

fn bgIs(o: *Outer, at: BgAt) !bool {
    var g: Grid = try .load(o);
    defer g.deinit();
    const bg = g.style(at.x, at.y).bg_color.value();
    return bg == .rgb and bg.rgb.r == at.rgb[0] and bg.rgb.g == at.rgb[1] and bg.rgb.b == at.rgb[2];
}

fn themePickerPreviewsAndSaves(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    const path = try ctx.gpa.print("{s}/.config/kiwa/config.toml", .{ctx.dir});
    defer ctx.gpa.free(path);
    // The tab row's empty right end shows the theme's panel color.
    const panel_x = area.right() - 1;
    const kiwa_panel = [3]u8{ 22, 24, 33 };
    const catppuccin_panel = [3]u8{ 24, 24, 37 };
    try o.waitFor("the default tab row", BgAt{ .x = panel_x, .y = tab_row, .rgb = kiwa_panel }, bgIs);
    try clickSidebarText(o, "menu", 0);
    try o.waitText("Theme");
    try o.send("j\r");
    try o.waitText(" theme ");
    try o.send("j");
    try o.waitFor("catppuccin previewed", BgAt{ .x = panel_x, .y = tab_row, .rgb = catppuccin_panel }, bgIs);
    try o.press(named(.escape, .{}));
    try o.waitFor("cancel restores the theme", BgAt{ .x = panel_x, .y = tab_row, .rgb = kiwa_panel }, bgIs);
    const untouched = try std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, .limited(65536));
    defer ctx.gpa.free(untouched);
    try expect(std.mem.indexOf(u8, untouched, "\ntheme = ") == null, "cancel writes nothing");
    try clickSidebarText(o, "menu", 0);
    try o.waitText("Theme");
    try o.send("j\r");
    try o.waitText(" theme ");
    try o.send("j\r");
    try o.waitFor("enter keeps catppuccin", BgAt{ .x = panel_x, .y = tab_row, .rgb = catppuccin_panel }, bgIs);
    const saved = try std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, .limited(65536));
    defer ctx.gpa.free(saved);
    try expect(std.mem.indexOf(u8, saved, "[ui]\ntheme = \"catppuccin\"\n") != null, "the theme is saved under [ui]");
    try expect(std.mem.indexOf(u8, saved, "Configuration reference") != null, "the rest of the file is kept");
    try expect(try ctx.run("kill-server") == 0, "the server stops");
    _ = try o.waitExit();
    const again = try ctx.attach();
    try again.waitLine("$");
    try again.waitFor("a restart keeps the saved theme", BgAt{ .x = panel_x, .y = tab_row, .rgb = catppuccin_panel }, bgIs);
}

fn configStartupAndRestore(ctx: *Ctx) !void {
    const dir = try ctx.gpa.print("{s}/.config/kiwa", .{ctx.dir});
    defer ctx.gpa.free(dir);
    try std.Io.Dir.cwd().createDirPath(ctx.io, dir);
    const path = try ctx.gpa.print("{s}/config.toml", .{dir});
    defer ctx.gpa.free(path);
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = "[keys]\nprefix = 'ctrl+a'\n[ui]\nsidebar_width = 30\n[terminal]\nscrollback_lines = 1000\n" });
    try expect(try ctx.runWith("config", "guide") == 0, "guide needs no server");
    try expect(try ctx.runWith("config", "path") == 0, "path needs no server");
    try expect(try ctx.run("reload-config") != 0, "reload does not create a server");
    const o = try attachedWithPrompt(ctx);
    try waitSidebar(o, 30);
    try o.drag(.{ 29, 10 }, .{ 37, 10 });
    try waitSidebar(o, 38);
    try expect(try ctx.run("kill-server") == 0, "stop saves the dragged width");
    _ = try o.waitExit();
    const restored = try attachedWithPrompt(ctx);
    try waitSidebar(restored, 30);
    try restored.send("\x01d");
    try expect(try restored.waitExit() == 0, "startup applies the custom prefix");
}

fn paneStyleConfig(ctx: *Ctx, text: []const u8) !void {
    const path = try ctx.gpa.print("{s}/.config/kiwa/config.toml", .{ctx.dir});
    defer ctx.gpa.free(path);
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = text });
}

const framed_config = "[ui]\npane_style = 'framed'\n";

fn framesDrawn(o: *Outer, boxes: []const Box) !bool {
    var g: Grid = try .load(o);
    defer g.deinit();
    for (boxes) |b| {
        const right = b.x + b.cols - 1;
        const bottom = b.y + b.rows - 1;
        if (g.cp(b.x, b.y) != 0x250c or g.cp(right, b.y) != 0x2510 or
            g.cp(b.x, bottom) != 0x2514 or g.cp(right, bottom) != 0x2518) return false;
        for (b.x + 1..right) |x| if (g.cp(x, b.y) != 0x2500 or g.cp(x, bottom) != 0x2500) return false;
        for (b.y + 1..bottom) |y| if (g.cp(b.x, y) != 0x2502 or g.cp(right, y) != 0x2502) return false;
    }
    for (1..g.rs.rows - 1) |y| for (g.sidebarCols()..g.rs.cols) |x| {
        for (boxes) |b| {
            if (b.contains(x, y)) break;
        } else {
            if (g.cp(x, y) != ' ' or g.style(x, y).bg_color.tag != .none) return false;
        }
    };
    return true;
}

fn waitFrames(o: *Outer, boxes: []const Box) !void {
    try o.waitFor("independent frames and neutral blank gutters", boxes, framesDrawn);
}

fn paneStyleLifecycle(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try prefixed(o, "v");
    try waitBoxes(o, &.{ left_half, right_half });
    try o.send("echo $$ > pane.pid; export PANE_TOKEN=kept; printf '\\033[41m\\033[2J\\033[H'; echo PAINT-$((40+2))\r");
    try o.waitText("PAINT-42");
    try prefixed(o, "f");
    try waitFrames(o, &.{ framed_left, framed_right });
    try o.send("printf '\\033[0m'; stty size; test \"$$\" = \"$(cat pane.pid)\" && echo ID-$PANE_TOKEN\r");
    try o.waitText(comptime framed_right.inner().sttySize());
    try o.waitText("ID-kept");
    try prefixed(o, "c");
    try waitNoBorders(o);
    try prefixed(o, "v");
    try waitFrames(o, &.{ framed_left, framed_right });
    try prefixed(o, "1");
    try o.waitText("ID-kept");
    try waitFrames(o, &.{ framed_left, framed_right });
    try paneStyleConfig(ctx, "[ui]\npane_style = 'compact'\n[bindings]\n'prefix+f' = 'invalid'\n");
    try expect(try ctx.run("reload-config") == 2, "invalid reload fails atomically");
    try waitFrames(o, &.{ framed_left, framed_right });
    try paneStyleConfig(ctx, "");
    try prefixed(o, "d");
    try expect(try o.waitExit() == 0, "detach succeeds");
    const again = try ctx.attach();
    try waitFrames(again, &.{ framed_left, framed_right });
    try expect(try ctx.run("reload-config") == 0, "omitted style restores compact");
    try waitBoxes(again, &.{ left_half, right_half });
    try paneStyleConfig(ctx, framed_config);
    try expect(try ctx.run("reload-config") == 0, "framed file overrides compact runtime");
    try waitFrames(again, &.{ framed_left, framed_right });
    try prefixed(again, "f");
    try waitBoxes(again, &.{ left_half, right_half });
    const pid = (try ctx.serverPid()).?;
    try expect(try ctx.run("kill-server") == 0, "isolated server stops");
    try ctx.waitServerGone(pid);
    _ = try again.waitExit();
    const restarted = try ctx.attach();
    try waitFrames(restarted, &.{ framed_left, framed_right });
    try restarted.send("echo NEW-${PANE_TOKEN-unset}\r");
    try restarted.waitText("NEW-unset");
}

fn paneStyleNestedDrag(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try paneStyleConfig(ctx, framed_config);
    try expect(try ctx.run("reload-config") == 0, "framed configuration reloads");
    try waitNoBorders(o);
    try prefixed(o, "v");
    try prefixed(o, "-");
    try waitFrames(o, &.{ framed_left, framed_top, framed_bottom });
    // The top frame's bottom border and both borders between the columns
    // grab dividers; `across` and `down` are a column and a row along them.
    const h_border = framed_top.lastRow();
    const v_border = framed_right.x;
    const left_border = framed_left.lastCol();
    const across = right_half.x + 12;
    const down = area.y + 4;
    try o.mouseReport(0, across, h_border, 'M');
    try o.mouseReport(32, across, 2, 'M');
    const raised = right_half.splitDownAt(dragAt(right_bottom.y, h_border, 2));
    try waitBoxes(o, &.{ left_half, raised[0], raised[1] });
    try o.mouseReport(32, across, h_border, 'M');
    try waitFrames(o, &.{ framed_left, framed_top, framed_bottom });
    try o.mouseReport(0, across, h_border, 'm');
    try o.mouseReport(0, v_border, down, 'M');
    try o.mouseReport(32, 77, down, 'M');
    const pushed = area.splitRightAt(dragAt(right_half.x, v_border, 77));
    const pushed_right = pushed[1].splitDown();
    try waitBoxes(o, &.{ pushed[0], pushed_right[0], pushed_right[1] });
    try o.mouseReport(32, v_border, down, 'M');
    try waitFrames(o, &.{ framed_left, framed_top, framed_bottom });
    try o.mouseReport(0, v_border, down, 'm');
    try o.mouseReport(0, left_border, down, 'M');
    try prefixed(o, "f");
    try waitBoxes(o, &.{ left_half, right_top, right_bottom });
    try o.mouseReport(32, across, down, 'M');
    try o.mouseReport(0, across, down, 'm');
    try o.send("echo STYLE-$((40+2))\r");
    try o.waitText("STYLE-42");
    try waitBoxes(o, &.{ left_half, right_top, right_bottom });
    try prefixed(o, "f");
    try waitFrames(o, &.{ framed_left, framed_top, framed_bottom });
    try o.mouseReport(0, left_border, down, 'M');
    try o.resize(100, 24);
    // Dragging the divider back to where it was stored the ratio for the
    // left half's columns, which need not be even.
    const wide_area = tabArea(100, 24);
    const wide = wide_area.splitRightBy(ratioFor(left_half.cols, area.cols));
    const wide_right = wide[1].splitDown();
    const wider = [_]Box{ wide[0].framed(wide_area), wide_right[0].framed(wide_area), wide_right[1].framed(wide_area) };
    try waitFrames(o, &wider);
    try o.mouseReport(32, 70, down, 'M');
    try o.mouseReport(0, 70, down, 'm');
    try o.send("echo SIZE-$((40+2))\r");
    try o.waitText("SIZE-42");
    try waitFrames(o, &wider);
    try o.resize(80, 24);
    try waitFrames(o, &.{ framed_left, framed_top, framed_bottom });
    try o.mouseReport(0, left_border, down, 'M');
    try prefixed(o, "c");
    try prefixed(o, "v");
    try waitFrames(o, &.{ framed_left, framed_right });
    try o.mouseReport(32, across, down, 'M');
    try o.mouseReport(0, across, down, 'm');
    try o.send("echo TAB-$((40+2))\r");
    try o.waitText("TAB-42");
    try waitFrames(o, &.{ framed_left, framed_right });
    try prefixed(o, "1");
    try waitFrames(o, &.{ framed_left, framed_top, framed_bottom });
    const lower = framed_bottom.y + 2;
    try o.click(framed_bottom.lastCol(), lower);
    try o.send("echo LOWER-$((40+2))\r");
    try waitTextIn(o, "LOWER-42", framed_bottom);
    var g: Grid = try .load(o);
    defer g.deinit();
    const focused = g.fg(framed_bottom.lastCol(), lower);
    try expect(focused == .palette and focused.palette == 6, "focused frame owns its accent");
    const neighbor = g.fg(framed_left.lastCol(), lower);
    try expect(neighbor == .palette and neighbor.palette == 8, "neighbor frame is not accented");
    try o.rightClick(left_border, down);
    try o.waitText("Close pane");
    try o.press(named(.escape, .{}));
    try waitFrames(o, &.{ framed_left, framed_top, framed_bottom });
    try o.mouseReport(0, left_border, down, 'M');
    try o.send("exit\r");
    try waitFrames(o, &.{ framed_left, framed_right });
    try o.mouseReport(32, across, down, 'M');
    try o.mouseReport(0, across, down, 'm');
    try o.send("echo EXIT-$((40+2))\r");
    try o.waitText("EXIT-42");
    try waitFrames(o, &.{ framed_left, framed_right });
}

fn paneStyleZoomMarker(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try prefixed(o, "v");
    try waitBoxes(o, &.{ left_half, right_half });
    try prefixed(o, "T");
    try o.waitText(" rename tab ");
    try o.send("\x15very-long-界界界-tab-title-that-must-be-truncated-at-the-edge\r");
    try o.waitGone(" rename tab ");
    try o.waitText("very-long-界");
    for (0..2) |_| {
        try prefixed(o, "z");
        try waitNoBorders(o);
        try o.waitText("[Z]");
        try prefixed(o, "f");
        try o.waitText("[Z]");
        try waitNoBorders(o);
        try prefixed(o, "z");
        try o.waitGone("[Z]");
    }
    try prefixed(o, "z");
    try o.waitText("[Z]");
    try prefixed(o, "-");
    try o.waitGone("[Z]");
}

fn paneStyleMouseCapture(ctx: *Ctx) !void {
    const script = try ctx.gpa.print("{s}/framed-mouse.py", .{ctx.dir});
    defer ctx.gpa.free(script);
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = script, .data =
        \\import os, tty
        \\tty.setraw(0)
        \\log = open('mouse-input', 'wb', buffering=0)
        \\os.write(1, b'\x1b[?1002h\x1b[?1006hready\r\n')
        \\while True:
        \\    data = os.read(0, 64)
        \\    log.write(data)
        \\    if b'!' in data: os.write(1, b'received-end\r\n')
    });
    const o = try attachedWithPrompt(ctx);
    try paneStyleConfig(ctx, framed_config);
    try expect(try ctx.run("reload-config") == 0, "framed configuration reloads");
    try prefixed(o, "v");
    try waitFrames(o, &.{ framed_left, framed_right });
    try o.send("clear; python3 framed-mouse.py\r");
    try o.waitText("ready");
    // A press at (3, 4) of the right pane's content, then a release and wheels
    // over the left frame's right border and this frame's left border.
    const content = framed_right.inner();
    const y = content.y + 3;
    const left_border = framed_left.lastCol();
    try o.mouseReport(0, content.x + 2, y, 'M');
    try o.mouseReport(32, left_border, y, 'M');
    try o.wheel(true, left_border, y);
    try o.mouseReport(0, left_border, y, 'm');
    try o.mouseReport(32, framed_right.x, y, 'M');
    try o.wheel(false, framed_right.x, y);
    try o.send("!");
    try o.waitText("received-end");
    const path = try ctx.gpa.print("{s}/mouse-input", .{ctx.dir});
    defer ctx.gpa.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, .limited(4096));
    defer ctx.gpa.free(bytes);
    try expect(std.mem.eql(u8, bytes, "\x1b[<0;3;4M\x1b[<0;1;4m!"), "only the content press and captured release reach the program");
    try o.rightClick(framed_right.lastCol(), y + 1);
    try o.waitText("Close pane");
    try o.press(named(.escape, .{}));
    try waitFrames(o, &.{ framed_left, framed_right });
}

fn paneStyleScroll(ctx: *Ctx, margins: bool) !void {
    const o = try ctx.attachWith(.{ .margins = margins });
    try o.waitLine("$");
    const boxes: []const Box = if (margins) &.{ framed_left, framed_top, framed_bottom } else &plain_framed;
    const bottom = boxes[2];
    try paneStyleConfig(ctx, framed_config);
    try expect(try ctx.run("reload-config") == 0, "framed configuration reloads");
    try prefixed(o, "v");
    try prefixed(o, "-");
    try waitFrames(o, boxes);
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(ctx.gpa);
    o.capture = &seen;
    defer o.capture = null;
    try o.send("python3 -c 'import time; [(print(\"scroll-%03d\" % i, flush=True), time.sleep(0.01)) for i in range(80)]'\r");
    try o.waitText("scroll-079");
    try waitFrames(o, boxes);
    try o.wheel(true, bottom.x + 7, bottom.y + 3);
    try o.waitGone("scroll-079");
    try waitFrames(o, boxes);
    try o.send("clear; echo SCROLL-$((40+2))\r");
    try o.waitText("SCROLL-42");
    try waitFrames(o, boxes);
    if (!margins) {
        try expect(std.mem.indexOf(u8, seen.items, "S\x1b[r") == null, "framed scrolling without margins emits no widened scroll-up commands");
        try expect(std.mem.indexOf(u8, seen.items, "T\x1b[r") == null, "framed scrolling without margins emits no widened scroll-down commands");
    }
}

fn paneStyleScrollMargins(ctx: *Ctx) !void {
    try paneStyleScroll(ctx, true);
}

fn paneStyleScrollNoMargins(ctx: *Ctx) !void {
    try paneStyleScroll(ctx, false);
}

fn paneStyleQuiet(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try paneStyleConfig(ctx, framed_config);
    try expect(try ctx.run("reload-config") == 0, "framed configuration reloads");
    try prefixed(o, "v");
    try waitFrames(o, &.{ framed_left, framed_right });
    _ = try o.pump(1500);
    const pid = (try ctx.serverPid()).?;
    const before = try sample(ctx, pid);
    const bytes = try o.pump(10_000);
    const after = try sample(ctx, pid);
    try expect(after.switches - before.switches <= 2, "framed idle has at most two context switches in ten seconds");
    try expect(bytes == 0, "framed idle writes no outer bytes");
}

fn configReloadPreservesPanes(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    const path = try ctx.gpa.print("{s}/.config/kiwa/config.toml", .{ctx.dir});
    defer ctx.gpa.free(path);
    const initial = try std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, .limited(65536));
    defer ctx.gpa.free(initial);
    try expect(std.mem.indexOf(u8, initial, "kiwa config guide") != null, "startup creates discoverable configuration");
    try o.send("export KIWA_TEST_TOKEN=alive; clear; echo READY-$((50+2))\r");
    try o.waitText("READY-52");
    const settings = "[keys]\nprefix = 'ctrl+a'\n[ui]\nsidebar_width = 34\n[bindings]\n'prefix+v' = 'new_tab'\n'prefix+c' = 'none'\n";
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = settings });
    try expect(try ctx.runWith("config", "check") == 0, "config check accepts valid settings");
    try expect(try ctx.runWith("config", "bindings") == 0, "effective bindings are available");
    try expect(try ctx.run("reload-config") == 0, "valid reload succeeds");
    try waitSidebar(o, 34);
    try o.send("clear; echo STILL-$KIWA_TEST_TOKEN\r");
    try o.waitText("STILL-alive");
    try o.send("\x01?");
    try o.waitText("prefix+v");
    try o.press(named(.escape, .{}));
    try o.waitGone("prefix+v");
    try o.send("\x01v");
    try o.waitText("2 ~");
    try waitNoBorders(o);
    // A valid first section must not apply if a later section is invalid.
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = "[ui]\nsidebar_width = 50\n[bindings]\n'alt+h' = 'typo'\n" });
    try expect(try ctx.runWith("config", "check") == 2, "config check rejects invalid settings");
    try expect(try ctx.run("reload-config") == 2, "invalid reload returns a failure");
    try waitSidebar(o, 34);
    try o.send("\x01p");
    try o.send("clear; echo KEPT-$KIWA_TEST_TOKEN\r");
    try o.waitText("KEPT-alive");
    // Reattaching never overwrites a user's configuration.
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = settings });
    try o.send("\x01d");
    try expect(try o.waitExit() == 0, "custom prefix detaches");
    const again = try ctx.attach();
    try again.waitText("KEPT-alive");
    const preserved = try std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, .limited(65536));
    defer ctx.gpa.free(preserved);
    try expect(std.mem.eql(u8, settings, preserved), "attach preserves existing config");
    // Removing settings restores defaults, without changing pane processes.
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = "" });
    try expect(try ctx.run("reload-config") == 0, "empty configuration restores defaults");
    try prefixed(again, "d");
    try expect(try again.waitExit() == 0, "default prefix restored");
}

fn keyboardCopyWritesClipboard(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.waitKitty();
    try o.send("clear; printf 'hello \\344\\270\\255\\346\\226\\207  \\n'\r");
    try o.waitLine("hello \u{4e2d}\u{6587}");
    try o.waitLine("$");
    try prefixed(o, "[");
    try o.waitText(" COPY ");
    try o.send("k0v");
    try o.press(char('e', ctrl));
    try o.send("y");
    try o.waitGone(" COPY ");
    const deadline = now() + 3 * std.time.ns_per_s;
    while (o.clipboard.items.len == 0 and now() < deadline) _ = try o.pump(50);
    try expect(std.mem.eql(u8, o.clipboard.items, "hello \u{4e2d}\u{6587}"), "keyboard copy writes Unicode text to the system clipboard");
    try prefixed(o, "\x0b");
    try o.waitText(" COPY ");
    try o.wheel(true, 40, 10);
    try waitCursor(o, area.x + 2, area.y);
    try o.paste("must-not-reach-shell");
    try o.press(named(.escape, .{}));
    try o.waitGone(" COPY ");
    try o.paste("echo pasted-$((3+4))");
    try o.send("\r");
    try o.waitLine("pasted-7");
}

fn sidebarDragPersists(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.drag(.{ 25, 10 }, .{ 37, 10 });
    try waitSidebar(o, 38);
    try o.send("clear; tput cols\r");
    try o.waitLine(decimal(tabAreaBeside(38, 80, 24).cols));
    try prefixed(o, "b");
    try waitSidebar(o, collapsed_sidebar_cols);
    try prefixed(o, "b");
    try waitSidebar(o, 38);
    try o.resize(50, 24);
    try waitSidebar(o, collapsed_sidebar_cols);
    try o.resize(80, 24);
    try waitSidebar(o, 38);
    const saved = try waitSaved(ctx, "\"sidebar_width\": 38");
    defer ctx.gpa.free(saved.text);
    try expect(try ctx.run("kill-server") == 0, "stopping saves the sidebar width");
    _ = try o.waitExit();
    const restored = try attachedWithPrompt(ctx);
    try waitSidebar(restored, 38);
}

fn horizontalSplitUsesOneRow(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try prefixed(o, "-");
    const top, const bottom = comptime area.splitDown();
    try waitBoxes(o, &.{ top, bottom });
    try o.send("clear; tput lines\r");
    try waitTextIn(o, decimal(bottom.content(area).rows), bottom);
    try o.press(char('k', .{ .alt = true }));
    try o.send("clear; tput lines\r");
    try waitTextIn(o, decimal(top.content(area).rows), top);
    var g: Grid = try .load(o);
    defer g.deinit();
    for (area.x..area.right()) |x| try expect(g.cp(x, top.lastRow()) == 0x2500, "one shared horizontal divider");
    try expect(g.cp(area.x, area.y) != 0x250c and g.cp(area.lastCol(), area.lastRow()) != 0x2518, "no outer pane borders");
}

fn wheelScrollsTheScrollback(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.send("clear; seq 1 200; sleep 1; seq 201 210\r");
    try o.waitLine("200");
    try expect(!try o.hasLine("178"), "line 178 is above the screen");
    try o.wheel(true, 40, 10);
    try o.waitText("[3/");
    try o.waitLine("178");
    try o.waitText("[13/");
    try expect(try o.hasLine("178"), "new output leaves the scrolled-back viewport where it was");
    try expect(!try o.hasLine("210"), "new output stays below the scrolled-back viewport");
    try o.wheel(false, 40, 10);
    try o.waitText("[10/");
    try o.send("x");
    try o.waitGone("[10/");
    try o.waitLine("$ x");
    try o.wheel(true, 40, 10);
    try o.waitText("[3/");
    for (0..2) |_| try o.wheel(false, 40, 10);
    try o.waitGone("[3/");
    try expect(!try o.contains("[0/"), "scrolling to the bottom removes the marker");
    try o.waitLine("$ x");
}

fn wheelScrollsLess(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.send("seq 1 200 > nums; less nums\r");
    try o.waitLine("21");
    try o.wheel(false, 40, 10);
    try o.waitLine("24");
    try expect(!try o.hasLine("3"), "less scrolled three lines");
    try o.wheel(true, 40, 10);
    try o.waitLine("3");
    try expect(!try o.contains("[3/"), "the alternate screen has no scroll marker");
    try o.send("q");
    try o.waitLine("$");
}

const mouse_reader =
    \\import os, tty
    \\tty.setraw(0)
    \\os.write(1, b"\x1b[?1002h\x1b[?1006hready\r\n")
    \\while True:
    \\    data = os.read(0, 64)
    \\    os.write(1, repr(data).encode() + b"\r\n")
;

fn mouseReachesTrackingPrograms(ctx: *Ctx) !void {
    const script = try ctx.gpa.print("{s}/mouse.py", .{ctx.dir});
    defer ctx.gpa.free(script);
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = script, .data = mouse_reader });
    const o = try attachedWithPrompt(ctx);
    try createWorkspace(o);
    try waitHighlighted(o, 2);
    try o.send("clear; python3 mouse.py\r");
    try o.waitLine("ready");
    // The program sees 1-based coordinates from the tab area's corner.
    try o.mouseReport(0, area.x + 14, area.y + 9, 'M');
    try o.waitLine("b'\\x1b[<0;15;10M'");
    try o.mouseReport(32, area.x + 16, area.y + 10, 'M');
    try o.waitLine("b'\\x1b[<32;17;11M'");
    try o.mouseReport(0, area.x + 16, area.y + 10, 'm');
    try o.waitLine("b'\\x1b[<0;17;11m'");
    try o.wheel(true, area.x + 4, area.y + 4);
    try o.waitLine("b'\\x1b[<64;5;5M'");
    try o.mouseReport(2, area.x + 5, area.y + 5, 'M');
    try o.waitLine("b'\\x1b[<2;6;6M'");
    try o.mouseReport(2, area.x + 5, area.y + 5, 'm');
    try o.waitLine("b'\\x1b[<2;6;6m'");
    try expect(!try o.contains("Split right"), "a right click in a tracking pane opens no menu");
    try o.click(10, 1);
    try waitHighlighted(o, 1);
    const name = caseName(ctx);
    try listWith(ctx, "1: {s} (active)\n  1: ~, 1 pane (active)\n2: {s}\n  1: {s} · ~, 1 pane (active)\n", .{ name, name, os.python_name });
    try o.click(10, 2);
    try waitHighlighted(o, 2);
    try o.send("z");
    try o.waitLine("b'z'");
    const text = try o.screen();
    defer ctx.gpa.free(text);
    try expect(std.mem.count(u8, text, "x1b[<0;") == 2, "the sidebar clicks did not reach the program");
}

fn reversed(o: *Outer, at: [2]usize) !bool {
    var g: Grid = try .load(o);
    defer g.deinit();
    return g.style(at[0], at[1]).flags.inverse;
}

fn notReversed(o: *Outer, at: [2]usize) !bool {
    return !try reversed(o, at);
}

fn dragSelectionCopies(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.send("clear; printf 'hello \\344\\270\\255\\346\\226\\207  \\n'\r");
    try o.waitLine("hello \u{4e2d}\u{6587}");
    const at = blk: {
        var g: Grid = try .load(o);
        defer g.deinit();
        break :blk g.findIn("hello", area) orelse return error.TextNotFound;
    };
    // Through the tail of the last wide character and past the line's end.
    try o.drag(at, .{ at[0] + 12, at[1] });
    try o.waitFor("the selection drawn in reverse video", [2]usize{ at[0] + 6, at[1] }, reversed);
    try expect(!try reversed(o, .{ at[0], at[1] + 1 }), "the next row is not selected");
    const deadline = now() + 5 * std.time.ns_per_s;
    while (o.clipboard.items.len == 0 and now() < deadline) _ = try o.pump(50);
    try expect(std.mem.eql(u8, o.clipboard.items, "hello \u{4e2d}\u{6587}"), "OSC 52 carries the selected text without trailing blanks");
    try o.send("echo more\r");
    try o.waitLine("more");
    try expect(try reversed(o, .{ at[0], at[1] }), "the selection survives new output");
    try o.click(at[0] + 2, at[1] + 4);
    try o.waitFor("the selection cleared by a click", [2]usize{ at[0], at[1] }, notReversed);
}

fn rightClickMenus(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    const name = caseName(ctx);
    try o.rightClick(40, 10);
    try o.waitText("Split right");
    try o.waitText("Zoom");
    try o.waitKitty();
    try o.press(named(.escape, .{}));
    try o.waitGone("Split right");
    try waitNoBorders(o);
    try listWith(ctx, "1: {s} (active)\n  1: ~, 1 pane (active)\n", .{name});

    try o.rightClick(40, 10);
    try o.waitText("Split right");
    try o.click(42, 12);
    try waitBoxes(o, &.{ left_half, right_half });
    try o.waitGone("Split right");

    try o.rightClick(left_half.lastCol(), 5);
    try o.waitText("Zoom");
    try o.rightClick(left_half.lastCol(), 5);
    try o.waitGone("Zoom");
    try o.rightClick(30, 20);
    try o.waitText("Zoom");
    try o.send("jjj\r");
    try waitNoBorders(o);
    try listWith(ctx, "1: {s} (active)\n  1: ~, 2 panes, zoomed (active)\n", .{name});
    try o.rightClick(30, 20);
    try o.waitText("Unzoom");
    try o.click(70, 3);
    try o.waitGone("Unzoom");

    try prefixed(o, "c");
    try o.waitText(" 2 ~ ");
    try o.rightClick(area.x + 2, tab_row);
    try o.waitText("New tab");
    try o.click(30, 3);
    try o.waitGone("New tab");
    try listWith(ctx, "1: {s} (active)\n  1: ~, 1 pane (active)\n", .{name});

    try o.rightClick(5, 1);
    try o.waitText("Close");
    try o.rightClick(5, 1);
    try o.waitGone("Close");
    try listWith(ctx, "1: {s} (active)\n  1: ~, 1 pane (active)\n", .{name});
}

/// Where the rename dialog's field starts in an 80x24 outer terminal.
const rename_field: [2]usize = .{ 33, 11 };

fn renameTabWithPrefix(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.waitKitty();
    const name = caseName(ctx);
    try prefixed(o, "T");
    try o.waitText(" rename tab ");
    try expect(try o.contains("enter save  esc cancel"), "the dialog shows its keys");
    try waitTextIn(o, "~", .{ .x = rename_field[0], .y = rename_field[1], .cols = 2, .rows = 1 });
    try waitCursor(o, rename_field[0] + 1, rename_field[1]);
    try o.press(char('u', ctrl));
    try typeText(o, "editor");
    try waitCursor(o, rename_field[0] + 6, rename_field[1]);
    try o.press(named(.enter, .{}));
    try o.waitGone(" rename tab ");
    try o.waitText(" 1 editor ");
    try listWith(ctx, "1: {s} (active)\n  1: editor, 1 pane (active)\n", .{name});
    try waitCursor(o, area.x + 2, area.y);
    try o.send("vim -u NONE -N\r");
    try o.waitText("~");
    _ = try o.pump(1200);
    try expect(try o.contains(" 1 editor "), "a fixed name stays while vim runs");
    // Renaming to empty shows the dynamic name at once.
    try prefixed(o, "T");
    try o.waitText(" rename tab ");
    try o.press(char('u', ctrl));
    try o.press(named(.enter, .{}));
    try o.waitText(" 1 vim ");
    try o.send(":q\r");
    try o.waitText(" 1 ~ ");
    try prefixed(o, "T");
    try o.waitText(" rename tab ");
    try o.press(char('u', ctrl));
    try typeText(o, "editor");
    try o.press(named(.enter, .{}));
    try o.waitText(" 1 editor ");

    try prefixed(o, "T");
    try o.waitText(" rename tab ");
    try typeText(o, "zzz");
    try o.press(named(.escape, .{}));
    try o.waitGone(" rename tab ");
    try prefixed(o, "T");
    try o.waitText(" rename tab ");
    // A click outside the dialog cancels it and does nothing else.
    try o.click(2, 23);
    try o.waitGone(" rename tab ");
    try listWith(ctx, "1: {s} (active)\n  1: editor, 1 pane (active)\n", .{name});

    try prefixed(o, "T");
    try o.waitText(" rename tab ");
    // A click inside is ignored.
    try o.click(rename_field[0], rename_field[1]);
    try o.press(char('u', ctrl));
    try o.press(named(.enter, .{}));
    try o.waitText(" 1 ~ ");
    try listWith(ctx, "1: {s} (active)\n  1: ~, 1 pane (active)\n", .{name});
}

fn renameWorkspaceFromItsMenu(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.waitKitty();
    try o.rightClick(5, 1);
    try o.waitText("Rename");
    try o.click(7, 2);
    try o.waitText(" rename workspace ");
    try o.press(char('u', ctrl));
    try o.send("\u{4e2d}\u{6587}");
    try o.paste("-ws\n");
    try o.press(named(.enter, .{}));
    try o.waitGone(" rename workspace ");
    try o.waitText(" 1 \u{4e2d}\u{6587}-ws");
    var title: std.ArrayList(u8) = .empty;
    defer title.deinit(ctx.gpa);
    try title.print(ctx.gpa, "{s}: \u{4e2d}\u{6587}-ws", .{hostname()});
    try o.waitFor("the renamed workspace's title", title.items, titleIs);
    try listWith(ctx, "1: \u{4e2d}\u{6587}-ws (active)\n  1: ~, 1 pane (active)\n", .{});

    try prefixed(o, "W");
    try o.waitText(" rename workspace ");
    // The wide name ends four columns after the field's start, with the cursor after it.
    try waitCursor(o, rename_field[0] + 7, rename_field[1]);
    try o.press(named(.backspace, .{}));
    try o.press(named(.backspace, .{}));
    try o.press(named(.backspace, .{}));
    try o.press(named(.backspace, .{}));
    try waitCursor(o, rename_field[0] + 2, rename_field[1]);
    try o.press(char('u', ctrl));
    try o.press(named(.enter, .{}));
    try listWith(ctx, "1: {s} (active)\n  1: ~, 1 pane (active)\n", .{caseName(ctx)});
}

fn dynamicNamesFollowTheForegroundCommand(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.waitText(" 1 ~ ");
    _ = try o.pump(700);
    try o.send("vim -u NONE -N\r");
    const start = now();
    try o.waitText(" 1 vim · ~ ");
    const took = (now() - start) / std.time.ns_per_ms;
    std.debug.print("    vim showed in the tab row after {d} ms\n", .{took});
    try expect(took <= 1000, "vim shows in the tab row within 1 s");
    try o.send(":q\r");
    try o.waitText(" 1 ~ ");
    // The name can change before the shell restores its prompt and input mode.
    try waitCursor(o, area.x + 2, area.y + 1);
    try o.send("mkdir src other; cd src\r");
    try o.waitText(" 1 src ");
    const running = try startSleep(ctx, o);
    defer ctx.gpa.free(running);
    try o.waitText(" 1 sleep · src ");
    try o.press(char('c', ctrl));
    try o.waitText(" 1 src ");
    try prefixed(o, "v");
    try waitBoxes(o, &.{ left_half, right_half });
    try o.send("cd ../other\r");
    try o.waitText(" 1 other ");
    try prefixed(o, "h");
    try o.waitText(" 1 src ");
    try prefixed(o, "l");
    try o.waitText(" 1 other ");
    try prefixed(o, "T");
    try renameTo(o, " rename tab ", "server");
    try o.send("cd ..\r");
    const fixed = try startSleep(ctx, o);
    defer ctx.gpa.free(fixed);
    _ = try o.pump(700);
    try expect(try o.contains(" 1 server "), "the manual name stays fixed while the foreground program runs");
    try o.press(char('c', ctrl));
    try o.send("echo FIXED-$((1+1))\r");
    try o.waitText("FIXED-2");
    try expect(try o.contains(" 1 server "), "manual names survive commands and directory changes");
    try prefixed(o, "T");
    try renameTo(o, " rename tab ", "");
    try o.waitText(" 1 ~ ");
    try o.send("printf '\\033]7;file://localhost/tmp/reported-dir\\007'\r");
    try o.waitText(" 1 reported-dir ");
}

fn quietTabsAreNotChecked(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try prefixed(o, "c");
    try o.waitText(" 2 ~ ");
    try o.waitLine("$");
    _ = try o.pump(1200);
    const before = try ctx.counter("name_checks");
    try expect(before > 0, "the new panes' prompts were checked");
    _ = try o.pump(3000);
    const after = try ctx.counter("name_checks");
    std.debug.print("    name checks: {d} before, {d} after 3 quiet s\n", .{ before, after });
    try expect(after == before, "quiet tabs trigger no name checks");
}

fn paneClipboardWritesReachTheOuterTerminal(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.send("printf '\\033]52;c;aGVsbG8=\\a'; echo sent\r");
    try o.waitLine("sent");
    const deadline = now() + 5 * std.time.ns_per_s;
    while (o.clipboard.items.len == 0 and now() < deadline) _ = try o.pump(50);
    try expect(std.mem.eql(u8, o.clipboard.items, "hello"), "the outer terminal got the pane's clipboard write");
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(ctx.gpa);
    o.capture = &seen;
    try o.send("printf '\\033]52;c;?\\a'; echo asked\r");
    try o.waitLine("asked");
    _ = try o.pump(200);
    try expect(std.mem.indexOf(u8, seen.items, "\x1b]52;") == null, "a clipboard read is not forwarded");
    o.capture = null;
    try o.send("printf '\\033]52;c;Ynll\\a'; exit\r");
    _ = try o.waitExit();
    try expect(std.mem.eql(u8, o.clipboard.items, "bye"), "the last clipboard write survives immediate exit");
}

const SidebarRow = struct { y: usize, text: []const u8 };

/// Whether sidebar row `r.y` reads `r.text`, without trailing blanks.
fn sidebarRowIs(o: *Outer, r: SidebarRow) !bool {
    var g: Grid = try .load(o);
    defer g.deinit();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(o.gpa);
    const row = try g.rowText(&buf, r.y, 0);
    const end = std.mem.indexOf(u8, row, "\u{2502}") orelse return false;
    return std.mem.eql(u8, std.mem.trimEnd(u8, row[0..end], " "), r.text);
}

fn waitSidebarRow(o: *Outer, y: usize, text: []const u8) !void {
    return o.waitFor(text, SidebarRow{ .y = y, .text = text }, sidebarRowIs);
}

fn branchLineFollowsHead(ctx: *Ctx) !void {
    ctx.gpa.free(try ctx.sh("git init -q -b main && git commit -q --allow-empty -m one"));
    const id = try ctx.sh("git rev-parse HEAD | cut -c1-7");
    defer ctx.gpa.free(id);
    const o = try attachedWithPrompt(ctx);
    try waitSidebarRow(o, 2, "   main");
    try o.send("git switch -q -c feature/x\r");
    const start = now();
    try waitSidebarRow(o, 2, "   feature/x");
    std.debug.print("    the branch line changed {d} ms after the switch was typed\n", .{(now() - start) / std.time.ns_per_ms});
    try o.send("git switch -q --detach\r");
    const detached = try ctx.gpa.print("   {s}", .{std.mem.trimEnd(u8, id, "\n")});
    defer ctx.gpa.free(detached);
    try waitSidebarRow(o, 2, detached);
}

fn branchLinesBelongToRepositoryWorkspaces(ctx: *Ctx) !void {
    ctx.gpa.free(try ctx.sh("mkdir -p repo/sub && cd repo && git init -q -b main"));
    const o = try attachedWithPrompt(ctx);
    try waitSidebarRow(o, 2, "");
    try o.send("cd repo/sub && echo in-sub\r");
    try o.waitLine("in-sub");
    try createWorkspace(o);
    try waitSidebarRow(o, 2, " 2 sub");
    try waitSidebarRow(o, 3, "   main");
    try o.waitLine("$");
    try o.send("cd .. && echo in-repo\r");
    try o.waitLine("in-repo");
    try createWorkspace(o);
    try waitSidebarRow(o, 4, " 3 repo");
    try waitSidebarRow(o, 5, "   main");
    // Workspace 2 still uses the watch that workspace 3 shared.
    try prefixed(o, "D");
    try waitSidebarRow(o, 4, "");
    try o.waitLine("$");
    try o.send("git switch -q -c next\r");
    try waitSidebarRow(o, 3, "   next");
}

fn quietRepository(ctx: *Ctx, measure: bool) !void {
    ctx.gpa.free(try ctx.sh("git init -q -b main"));
    const o = try attachedWithPrompt(ctx);
    try waitSidebarRow(o, 2, "   main");
    const reads = try ctx.counter("head_reads");
    try expect(reads == 1, "HEAD was read once, when the workspace was created");
    if (measure) {
        _ = try o.pump(1200);
        const pid = (try ctx.serverPid()) orelse return error.ServerNotFound;
        const before = try sample(ctx, pid);
        const bytes = try o.pump(3000);
        const after = try sample(ctx, pid);
        const switches = after.switches - before.switches;
        std.debug.print("    quiet 3 s in a repository: server context switches={d}, outer bytes={d}\n", .{ switches, bytes });
        try expect(switches <= 2, "at most 2 server context switches in 3 s");
        try expect(bytes == 0, "no output reaches the outer terminal");
    } else _ = try o.pump(1200);
    try expect(try ctx.counter("head_reads") == reads, "a quiet repository's HEAD is not read again");
    ctx.gpa.free(try ctx.sh("git switch -q -c outside"));
    try waitSidebarRow(o, 2, "   outside");
    try expect(try ctx.counter("head_reads") > reads, "a switch outside the pane reads HEAD again");
}

fn quietRepositoryReadsHeadOnlyAfterEvents(ctx: *Ctx) !void {
    try quietRepository(ctx, false);
}

fn quietRepositoryDoesNotSpin(ctx: *Ctx) !void {
    try quietRepository(ctx, true);
}

/// A file in this case's state directory.
fn statePath(ctx: *Ctx, comptime name: []const u8) ![]u8 {
    return ctx.gpa.print("{s}/state/" ++ name, .{ctx.dir});
}

/// What identifies one write of `session.json`: a rename gives it a new
/// inode, and every write a new mtime.
const Saved = struct {
    inode: std.Io.File.INode,
    mtime: std.Io.Timestamp,
    text: []u8,

    fn read(ctx: *Ctx) !?Saved {
        const path = try statePath(ctx, "session.json");
        defer ctx.gpa.free(path);
        const st = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch |e| switch (e) {
            error.FileNotFound => return null,
            else => return e,
        };
        const text = try std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, .limited(1024 * 1024));
        return .{ .inode = st.inode, .mtime = st.mtime, .text = text };
    }

    fn same(a: Saved, b: Saved) bool {
        return a.inode == b.inode and a.mtime.nanoseconds == b.mtime.nanoseconds and std.mem.eql(u8, a.text, b.text);
    }
};

/// Waits until `session.json` exists and holds `needle`.
fn waitSaved(ctx: *Ctx, needle: []const u8) !Saved {
    const deadline = now() + 5 * std.time.ns_per_s;
    while (true) {
        if (try Saved.read(ctx)) |saved| {
            if (std.mem.indexOf(u8, saved.text, needle) != null) return saved;
            ctx.gpa.free(saved.text);
        }
        if (now() > deadline) {
            std.debug.print("    session.json never held \"{s}\"\n", .{needle});
            return error.Timeout;
        }
        sleepMs(50);
    }
}

fn savedGone(ctx: *Ctx) !bool {
    const saved = try Saved.read(ctx) orelse return true;
    ctx.gpa.free(saved.text);
    return false;
}

/// The sidebar, the tab row, and every pane border cell with its color:
/// what a restore must bring back exactly. Pane contents are left out.
fn chromeAndBorders(o: *Outer) ![]u8 {
    var g: Grid = try .load(o);
    defer g.deinit();
    var out: std.Io.Writer.Allocating = .init(o.gpa);
    errdefer out.deinit();
    const w = &out.writer;
    const sidebar = g.sidebarCols();
    for (0..g.rs.rows) |y| {
        for (0..g.rs.cols) |x| {
            if (g.rs.row_data.items(.cells)[y].items(.raw)[x].wide == .spacer_tail) continue;
            const c = g.cp(x, y);
            if (x < sidebar or y == 0) {
                try w.print("{u}", .{c});
            } else if (c >= 0x2500 and c <= 0x257f) {
                const fg = g.fg(x, y);
                try w.print("[{d},{d} {u} {s}]", .{ x, y, c, if (fg == .palette and fg.palette == 6) "accent" else "plain" });
            }
        }
        try w.writeByte('\n');
    }
    return out.toOwnedSlice();
}

fn chromeIs(o: *Outer, want: []const u8) !bool {
    const got = try chromeAndBorders(o);
    defer o.gpa.free(got);
    return std.mem.eql(u8, got, want);
}

/// Types a name into an open rename dialog in place of its text and saves it.
fn renameTo(o: *Outer, comptime dialog: []const u8, comptime name: []const u8) !void {
    try o.waitText(dialog);
    try o.press(char('u', ctrl));
    try typeText(o, name);
    try o.press(named(.enter, .{}));
    try o.waitGone(dialog);
}

/// Runs `pwd` in the focused pane and waits for `dir` inside `box`.
fn pwdIn(ctx: *Ctx, o: *Outer, comptime sub: []const u8, box: Box) !void {
    try o.send("clear; pwd\r");
    const dir = try ctx.gpa.print("{s}" ++ sub, .{ctx.dir});
    defer ctx.gpa.free(dir);
    try waitTextIn(o, dir, box);
}

fn restoreRebuildsTheSession(ctx: *Ctx) !void {
    // Wide enough for each pane's directory to fit on one line.
    const o = try ctx.attachSized(160, 30);
    try o.waitLine("$");
    try o.waitKitty();
    try o.send("mkdir -p one/left one/top one/bottom two/x && cd one/left && echo in-$(basename $PWD)\r");
    try o.waitLine("in-left");
    const full = tabArea(160, 30);
    const halves = full.splitRight();
    const half = halves[1];
    try prefixed(o, "v");
    try waitBoxes(o, &halves);
    try o.send("cd ../top && echo in-$(basename $PWD)\r");
    try waitTextIn(o, "in-top", half);
    try prefixed(o, "-");
    try waitBoxes(o, &half.splitDown());
    try o.send("cd ../bottom && echo in-$(basename $PWD)\r");
    try o.waitText("in-bottom");
    try o.drag(.{ halves[0].lastCol(), 5 }, .{ 75, 5 });
    const left, const right = full.splitRightAt(dragAt(half.x, halves[0].lastCol(), 75));
    const top, const bottom = right.splitDown();
    try waitBoxes(o, &.{ left, top, bottom });
    try prefixed(o, "k");
    try waitAccent(o, &.{ top, left, bottom });
    try prefixed(o, "T");
    try renameTo(o, " rename tab ", "editor");
    try prefixed(o, "c");
    try o.waitText(" 2 ~ ");
    try o.send("cd two && echo in-$(basename $PWD)\r");
    try o.waitLine("in-two");
    try createWorkspace(o);
    try waitHighlighted(o, 2);
    try o.send("cd x && echo in-$(basename $PWD)\r");
    try o.waitLine("in-x");
    try prefixed(o, "W");
    try renameTo(o, " rename workspace ", "proj");
    try prefixed(o, "w1\r");
    try waitHighlighted(o, 1);
    try prefixed(o, "1");
    try waitBoxes(o, &.{ left, top, bottom });

    const name = caseName(ctx);
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(ctx.gpa);
    try list.print(ctx.gpa, "1: {s} (active)\n  1: editor, 3 panes (active)\n  2: two, 1 pane\n2: proj\n  1: x, 1 pane (active)\n", .{name});
    try ctx.waitList(list.items);
    _ = try o.pump(300);
    const before = try chromeAndBorders(o);
    defer ctx.gpa.free(before);

    const pid = (try ctx.serverPid()) orelse return error.ServerNotFound;
    try expect(try ctx.run("kill-server") == 0, "kill-server exits 0");
    try expect(try o.waitExit() == 0, "the client exits 0");
    try ctx.waitServerGone(pid);
    const saved = try waitSaved(ctx, "\"proj\"");
    defer ctx.gpa.free(saved.text);
    std.debug.print("    session.json:\n{s}", .{saved.text});

    const b = try ctx.attachSized(160, 30);
    try waitBoxes(b, &.{ left, top, bottom });
    try ctx.waitList(list.items);
    try b.waitFor("the same sidebar, tab row, and borders", @as([]const u8, before), chromeIs);
    try pwdIn(ctx, b, "/one/top", top);
    try prefixed(b, "h");
    try waitAccent(b, &.{ left, top, bottom });
    try pwdIn(ctx, b, "/one/left", left);
    try prefixed(b, "l");
    try prefixed(b, "j");
    try waitAccent(b, &.{ bottom, left, top });
    try pwdIn(ctx, b, "/one/bottom", bottom);
    try prefixed(b, "2");
    try waitNoBorders(b);
    try pwdIn(ctx, b, "/two", full);
    try prefixed(b, "w2\r");
    try waitHighlighted(b, 2);
    try pwdIn(ctx, b, "/two/x", full);
}

fn restoreFallsBackToTheWorkspaceRoot(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.send("mkdir gone && cd gone && echo in-$(basename $PWD)\r");
    try o.waitLine("in-gone");
    const pid = (try ctx.serverPid()) orelse return error.ServerNotFound;
    try expect(try ctx.run("kill-server") == 0, "kill-server exits 0");
    try ctx.waitServerGone(pid);
    const gone = try ctx.gpa.print("{s}/gone", .{ctx.dir});
    defer ctx.gpa.free(gone);
    const saved = try waitSaved(ctx, gone);
    ctx.gpa.free(saved.text);
    try std.Io.Dir.cwd().deleteDir(ctx.io, gone);
    const b = try attachedWithPrompt(ctx);
    try b.send("clear; pwd\r");
    try b.waitLine(ctx.dir);
}

fn restoredWorkspaceShowsItsBranch(ctx: *Ctx) !void {
    ctx.gpa.free(try ctx.sh("git init -q -b main && git commit -q --allow-empty -m one"));
    const o = try attachedWithPrompt(ctx);
    try waitSidebarRow(o, 2, "   main");
    const pid = (try ctx.serverPid()) orelse return error.ServerNotFound;
    try expect(try ctx.run("kill-server") == 0, "kill-server exits 0");
    try ctx.waitServerGone(pid);
    // Switched while no server runs, so only a fresh read of HEAD shows it.
    ctx.gpa.free(try ctx.sh("git switch -q -c restored"));
    const b = try attachedWithPrompt(ctx);
    try waitSidebarRow(b, 2, "   restored");
    ctx.gpa.free(try ctx.sh("git switch -q -c later"));
    try waitSidebarRow(b, 2, "   later");
}

fn typingDoesNotSave(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try prefixed(o, "v");
    try waitBoxes(o, &.{ left_half, right_half });
    const before = try waitSaved(ctx, "\"split\"");
    defer ctx.gpa.free(before.text);
    // Past the save deadline's second, so a late write would show.
    sleepMs(1200);
    const settled = (try Saved.read(ctx)).?;
    defer ctx.gpa.free(settled.text);
    try expect(settled.same(before), "nothing is written after the save the split armed");
    try o.send("for i in 1 2 3; do echo tick$i; sleep 1; done\r");
    try typeText(o, "echo typed ahead");
    try waitTextIn(o, "tick3", right_half);
    try o.send("\r");
    _ = try o.pump(1200);
    const after = (try Saved.read(ctx)).?;
    defer ctx.gpa.free(after.text);
    try expect(after.same(before), "3 s of typing and output leave session.json untouched");

    // A shell that reports its directory with OSC 7 saves its cd, but
    // repeating the same directory saves nothing.
    try o.send("clear; printf '\\033]7;file://localhost/tmp\\007'; echo reported\r");
    try waitTextIn(o, "reported", right_half);
    const moved = try waitSaved(ctx, "\"cwd\": \"/tmp\"");
    defer ctx.gpa.free(moved.text);
    try o.send("clear; printf '\\033]7;file://localhost/tmp\\007'; echo again\r");
    try waitTextIn(o, "again", right_half);
    sleepMs(1500);
    const repeated = (try Saved.read(ctx)).?;
    defer ctx.gpa.free(repeated.text);
    try expect(repeated.same(moved), "a repeated OSC 7 directory leaves session.json untouched");
}

fn closingTheLastWorkspaceRemovesTheSave(ctx: *Ctx) !void {
    const o = try attachedWithPrompt(ctx);
    try o.waitKitty();
    try prefixed(o, "W");
    try renameTo(o, " rename workspace ", "old");
    const saved = try waitSaved(ctx, "\"old\"");
    ctx.gpa.free(saved.text);
    try o.send("exit\r");
    try expect(try o.waitExit() == 0, "the client exits 0");
    try expect(try o.hasLine("exited"), "the client prints \"exited\"");
    try expect(try savedGone(ctx), "session.json is removed with the last workspace");
    const b = try attachedWithPrompt(ctx);
    try listWith(ctx, "1: {s} (active)\n  1: ~, 1 pane (active)\n", .{caseName(ctx)});
    try b.send("clear; pwd\r");
    try b.waitLine(ctx.dir);
}

fn failedRestoreKeepsSnapshot(ctx: *Ctx) !void {
    ctx.gpa.free(try ctx.sh(
        \\mkdir state
        \\{
        \\  printf '{"version":1,"active_workspace":0,"workspaces":[{"root":"/","active_tab":0,"tabs":['
        \\  tab='{"focused":0,"layout":{"pane":{}}}'
        \\  printf '%s' "$tab"
        \\  for i in $(seq 1 24); do printf ',%s' "$tab"; done
        \\  printf ']}]}'
        \\} >state/session.json
    ));
    const before = (try Saved.read(ctx)).?;
    defer ctx.gpa.free(before.text);
    // Enough descriptors to attach, but not to open every PTY.
    const o = try Outer.spawn(ctx, &.{ "/bin/sh", "-c", "ulimit -n 24; exec \"$1\"", "sh", ctx.kiwa.ptr, null }, .{});
    try ctx.outers.append(ctx.gpa, o);
    try expect(try o.waitExit() == 1, "a failed restore fails the attach");
    try expect(try o.hasLine("restore failed; saved session kept"), "restore failed during startup");
    const after = try Saved.read(ctx) orelse return error.SnapshotDeleted;
    defer ctx.gpa.free(after.text);
    try expect(before.same(after), "a failed restore left the original snapshot in place");
}

fn corruptSaveIsMovedAside(ctx: *Ctx) !void {
    const state = try statePath(ctx, "");
    defer ctx.gpa.free(state);
    try std.Io.Dir.cwd().createDirPath(ctx.io, state);
    const path = try statePath(ctx, "session.json");
    defer ctx.gpa.free(path);
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = "{\"version\": 1, \"workspaces\": [" });
    const o = try attachedWithPrompt(ctx);
    try listWith(ctx, "1: {s} (active)\n  1: ~, 1 pane (active)\n", .{caseName(ctx)});
    var dir = try std.Io.Dir.openDirAbsolute(ctx.io, state, .{ .iterate = true });
    defer dir.close(ctx.io);
    var it = dir.iterate();
    var bad: usize = 0;
    while (try it.next(ctx.io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "session.json.bad-")) continue;
        bad += 1;
        const moved = try dir.readFileAlloc(ctx.io, entry.name, ctx.gpa, .limited(1024));
        defer ctx.gpa.free(moved);
        try expect(std.mem.eql(u8, moved, "{\"version\": 1, \"workspaces\": ["), "the moved file keeps the corrupt contents");
    }
    try expect(bad == 1, "the corrupt file was moved to one session.json.bad-* file");
    const log = try statePath(ctx, "server.log");
    defer ctx.gpa.free(log);
    const text = try std.Io.Dir.cwd().readFileAlloc(ctx.io, log, ctx.gpa, .limited(1024 * 1024));
    defer ctx.gpa.free(text);
    try expect(std.mem.indexOf(u8, text, "session.json is not usable (MalformedJson)") != null, "the server logged why");
    const fresh = try waitSaved(ctx, "\"version\": 1");
    ctx.gpa.free(fresh.text);
    try o.send("echo fresh\r");
    try o.waitLine("fresh");
}

/// A fake `ssh` records its arguments. Its `-G` succeeds or fails like an
/// OpenSSH with or without `ObscureKeystrokeTiming` (9.5).
fn remoteExecsSsh(ctx: *Ctx) !void {
    const fake =
        \\mkdir -p new old
        \\printf '#!/bin/sh\necho "$*" >>args\n' >new/ssh
        \\printf '#!/bin/sh\n[ "$1" = -G ] && exit 255\necho "$*" >>args\n' >old/ssh
        \\chmod +x new/ssh old/ssh
    ;
    ctx.gpa.free(try ctx.sh(fake));
    const script = try std.fmt.allocPrintSentinel(ctx.gpa,
        \\PATH="$PWD/new:$PATH" {0s} --remote user@host && PATH="$PWD/old:$PATH" {0s} --remote old
        \\{0s} --remote -oProxyCommand=x; echo "dash $?"
        \\cat args
    , .{ctx.kiwa}, 0);
    defer ctx.gpa.free(script);
    const out = try ctx.sh(script);
    defer ctx.gpa.free(out);
    const lines = [_][]const u8{
        "dash 2",
        "-G -o ObscureKeystrokeTiming=no -- user@host",
        "-t -C -o ObscureKeystrokeTiming=no -- user@host sh -c 'command -v kiwa",
        "-t -C -- old sh -c 'command -v kiwa",
    };
    var rest: []const u8 = out;
    for (lines) |want| {
        const at = std.mem.indexOf(u8, rest, want) orelse {
            std.debug.print("    expected {s}\n    in {s}\n", .{ want, out });
            return error.ExpectationFailed;
        };
        rest = rest[at + want.len ..];
    }
}

/// `functional` cases check behavior and run in CI. `perf` cases measure
/// cost (wakes, context switches, outer bytes) or load the machine; their
/// results depend on it, so they run on demand with `zig build e2e-perf`.
pub const Kind = enum { functional, perf };

const cases = [_]struct { name: []const u8, run: *const fn (*Ctx) anyerror!void, kind: Kind = .functional }{
    .{ .name = "CLI control: discover, send and capture", .run = cliInput },
    .{ .name = "CLI control: detached creation, focus and kill", .run = cliDetached },
    .{ .name = "CLI control: rollback, version skew and final kill", .run = cliFailures },
    .{ .name = "ctrl+b q restores the outer terminal and pops the kitty flags", .run = detachRestoresTerminal },
    .{ .name = "detach leaves the outer terminal's file status flags as they were", .run = detachKeepsFileStatusFlags },
    .{ .name = "a hangup on the server's terminal handle detaches the client", .run = terminalHangupDetaches },
    .{ .name = "a hung-up terminal does not spin the server", .run = terminalHangupDoesNotSpin, .kind = .perf },
    .{ .name = "a terminal without the kitty protocol gets no kitty flags", .run = legacyKeyboardGetsNoKittyFlags },
    .{ .name = "probe replies never reach a pane", .run = probeRepliesStayOutOfPanes },
    .{ .name = "pane keeps running while detached", .run = paneRunsWhileDetached },
    .{ .name = "kiwa --remote runs ssh with a PTY, compression, and plain keystroke timing", .run = remoteExecsSsh },
    .{ .name = "quiet server makes no wakes", .run = quietServer, .kind = .perf },
    .{ .name = "kiwa __stats counts renders and wakes", .run = statsCountRendersAndWakes },
    .{ .name = "resize reaches the pane", .run = resizeReachesPane },
    .{ .name = "second client takes over", .run = takeover },
    .{ .name = "kill-server stops the server", .run = killServer },
    .{ .name = "kill-server gives up on a server that survives SIGTERM after 5 s", .run = killServerGivesUpOnAServerThatStays },
    .{ .name = "interactive shells recover from an invalid SHELL and a deleted split directory", .run = interactiveShellFallbacks },
    .{ .name = "the pane starts in the client's directory with Kiwa's environment", .run = paneStartsWithClientDirAndEnv },
    .{ .name = "colors and wide characters reach the outer terminal", .run = colorsAndWideChars },
    .{ .name = "hyperlinks reach the outer terminal", .run = hyperlinksReachTheOuterTerminal },
    .{ .name = "a lone esc reaches vim and leaves insert mode", .run = loneEscLeavesInsertMode },
    .{ .name = "vim navigates, edits, and quits (kitty outer)", .run = vimEditsKitty },
    .{ .name = "vim navigates, edits, and quits (legacy outer)", .run = vimEditsLegacy },
    .{ .name = "a multi-line paste into vim arrives bracketed", .run = pasteIntoVimIsBracketed },
    .{ .name = "less, htop, and fzf navigate and quit (kitty outer)", .run = tuisWorkKitty },
    .{ .name = "less, htop, and fzf navigate and quit (legacy outer)", .run = tuisWorkLegacy },
    .{ .name = "a kitty pane tells shift+enter from enter and focus reaches it (kitty outer)", .run = kittyPaneGetsKittyKeysFromKitty },
    .{ .name = "a kitty pane tells shift+enter from enter and focus reaches it (legacy outer)", .run = kittyPaneGetsKittyKeysFromLegacy },
    .{ .name = "a client of another protocol version is told to restart and leaves the terminal restored", .run = skewedClientIsToldToRestart },
    .{ .name = "kill-server of another protocol version stops the server, which saves, and kiwa restores the layout", .run = skewedKillServerRestartsOntoThisVersion },
    .{ .name = "a dead server's socket is replaced", .run = staleSocketIsReplaced },
    .{ .name = "a non-socket at the socket path is kept", .run = nonSocketIsKept },
    .{ .name = "SIGTERM restores the outer terminal", .run = signalRestoresTerminal },
    .{ .name = "a stalled client recovers after its buffer overflows", .run = stalledClientRecovers, .kind = .perf },
    .{ .name = "a one-cell spinner costs bytes per frame, not per screen", .run = spinnerCostsBytesPerFrame, .kind = .perf },
    .{ .name = "scrolling output costs bytes per line, not per screen (margins)", .run = scrollingCostsBytesPerLineWithMargins, .kind = .perf },
    .{ .name = "scrolling output costs bytes per line, not per screen (no margins)", .run = scrollingCostsBytesPerLineWithoutMargins, .kind = .perf },
    .{ .name = "workspaces, tabs, and a 3-pane split: focus, borders, and closes", .run = workspacesTabsAndSplits },
    .{ .name = "zoom fills the tab and unzoom restores the split", .run = zoomAndUnzoom },
    .{ .name = "resize mode moves the divider", .run = resizeModeMovesTheDivider },
    .{ .name = "exit cascades from panes to tabs, workspaces, and the server", .run = exitCascadesToTheServer },
    .{ .name = "workspace directories can be chosen, changed, and restored", .run = workspaceDirectoriesCanChange },
    .{ .name = "new panes start in the focused pane's directory", .run = newPanesStartInTheFocusedDirectory },
    .{ .name = "hidden producers draw nothing until their tab shows", .run = hiddenProducersDrawNothing },
    .{ .name = "ten hidden producers draw nothing for three seconds", .run = tenHiddenProducersDrawNothing, .kind = .perf },
    .{ .name = "a split survives a client shrunk below the minimum pane size", .run = tinyClientKeepsTheSplit },
    .{ .name = "closing a pane, tab, or workspace asks only while a program other than the shell runs", .run = closingARunningProgramAsks },
    .{ .name = "a fresh attach shows the sidebar, the tab row, and the prompt", .run = freshAttachShowsTheChrome },
    .{ .name = "output and bells mark unseen tabs until viewed", .run = activityMarksUnseenTabs },
    .{ .name = "output and bells mark other workspaces until viewed", .run = activityMarksOtherWorkspaces },
    .{ .name = "the sidebar collapses on prefix b and below 64 columns", .run = sidebarCollapsesAndExpands },
    .{ .name = "navigate mode switches workspaces on enter and not on esc", .run = navigateModeSwitchesWorkspaces },
    .{ .name = "key help opens over updating panes and closes on esc", .run = keyHelpOpensAndCloses },
    .{ .name = "the outer title names the workspace and is restored on detach", .run = outerTitleNamesTheWorkspace },
    .{ .name = "the outer cursor sits at the focused pane's cursor", .run = cursorFollowsTheFocusedPane },
    .{ .name = "clicks switch workspaces and tabs, add them, and toggle the sidebar", .run = clicksSwitchWorkspacesAndTabs },
    .{ .name = "a click focuses a pane", .run = clickFocusesPanes },
    .{ .name = "OSC 7501 reports answer the query and show in the sidebar", .run = programStatusShowsInTheSidebar },
    .{ .name = "clicking an agent row shows its workspace, tab, and pane", .run = clickingAnAgentShowsItsPane },
    .{ .name = "navigate mode steps onto an agent row and enter shows its pane", .run = navigatingToAnAgentShowsItsPane },
    .{ .name = "a program that exits without clear leaves no agent record", .run = killedAgentLeavesNoRecord },
    .{ .name = "a quiet pane with an agent record makes no wakes", .run = quietAgentMakesNoWakes, .kind = .perf },
    .{ .name = "sidebar menu reloads config, shows live bindings, and detaches", .run = sidebarMenuAndDetails },
    .{ .name = "default shortcuts and the bottom prefix bar", .run = defaultShortcutsAndFooter },
    .{ .name = "configuration startup overrides saved width and keeps the custom prefix", .run = configStartupAndRestore },
    .{ .name = "configuration reload validates atomically and preserves panes", .run = configReloadPreservesPanes },
    .{ .name = "pane style lifecycle preserves identity and resets only on valid reload or restart", .run = paneStyleLifecycle },
    .{ .name = "pane style nested drags cross fallback without losing capture", .run = paneStyleNestedDrag },
    .{ .name = "pane style zoom marker survives name truncation and style changes", .run = paneStyleZoomMarker },
    .{ .name = "pane style decorations block input but complete captured releases", .run = paneStyleMouseCapture },
    .{ .name = "pane style scrolling preserves frames and gutters with margins", .run = paneStyleScrollMargins },
    .{ .name = "pane style scrolling preserves frames and gutters without margins", .run = paneStyleScrollNoMargins },
    .{ .name = "pane style quiet server makes no wakes", .run = paneStyleQuiet, .kind = .perf },
    .{ .name = "keyboard copy writes Unicode to the clipboard", .run = keyboardCopyWritesClipboard },
    .{ .name = "sidebar dragging changes pane size and survives restart", .run = sidebarDragPersists },
    .{ .name = "horizontal splits use a single divider row", .run = horizontalSplitUsesOneRow },
    .{ .name = "dragging a border resizes both panes", .run = dragMovesTheBorder },
    .{ .name = "the wheel scrolls a shell pane's scrollback until typing returns", .run = wheelScrollsTheScrollback },
    .{ .name = "the wheel scrolls less on the alternate screen", .run = wheelScrollsLess },
    .{ .name = "a program that tracks the mouse gets pane-local reports; the sidebar still switches", .run = mouseReachesTrackingPrograms },
    .{ .name = "a drag selects text and copies it with OSC 52", .run = dragSelectionCopies },
    .{ .name = "right-click menus split, zoom, and close, and esc closes them", .run = rightClickMenus },
    .{ .name = "a pane's OSC 52 clipboard write reaches the outer terminal", .run = paneClipboardWritesReachTheOuterTerminal },
    .{ .name = "a dynamic tab name follows the foreground command", .run = dynamicNamesFollowTheForegroundCommand },
    .{ .name = "alt+shift+h and l move the tab and keep it active", .run = movingATabReordersTheTabRow },
    .{ .name = "the theme picker previews, cancels, and saves to the configuration file", .run = themePickerPreviewsAndSaves },
    .{ .name = "quiet tabs trigger no name checks", .run = quietTabsAreNotChecked },
    .{ .name = "prefix shift+t renames the tab, esc and an outside click cancel, and an empty name restores it", .run = renameTabWithPrefix },
    .{ .name = "a workspace is renamed from its menu, to a Chinese name and back", .run = renameWorkspaceFromItsMenu },
    .{ .name = "the branch line follows git switch and shows a detached commit's short id", .run = branchLineFollowsHead },
    .{ .name = "only workspaces in a repository get a branch line, and a shared watch outlives a closed workspace", .run = branchLinesBelongToRepositoryWorkspaces },
    .{ .name = "a quiet repository's HEAD is read only after an inotify event", .run = quietRepositoryReadsHeadOnlyAfterEvents },
    .{ .name = "a quiet repository does not spin the server", .run = quietRepositoryDoesNotSpin, .kind = .perf },
    .{ .name = "kill-server and kiwa restore the workspaces, tabs, names, layout, and directories", .run = restoreRebuildsTheSession },
    .{ .name = "a restored pane whose directory is gone starts in the workspace root", .run = restoreFallsBackToTheWorkspaceRoot },
    .{ .name = "a restored workspace in a repository shows its branch and follows switches", .run = restoredWorkspaceShowsItsBranch },
    .{ .name = "typing and output do not rewrite session.json; a new OSC 7 directory does", .run = typingDoesNotSave },
    .{ .name = "closing the last workspace removes session.json and the next kiwa starts fresh", .run = closingTheLastWorkspaceRemovesTheSave },
    .{ .name = "a failed restore keeps the original session.json", .run = failedRestoreKeepsSnapshot },
    .{ .name = "a corrupt session.json is moved aside and the server starts fresh", .run = corruptSaveIsMovedAside },
};

extern "c" fn alarm(seconds: c_uint) c_uint;

/// Ends the whole run when one case takes longer.
const case_timeout_s = 180;

var running_case: []const u8 = "";

fn onCaseTimeout(_: std.c.SIG) callconv(.c) void {
    std.debug.print("TIMEOUT {s}\n", .{running_case});
    sys._exit(1);
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    var args = init.minimal.args.iterate();
    _ = args.next();
    const kiwa_arg = args.next() orelse return error.MissingKiwaPath;
    const skewed_arg = args.next() orelse return error.MissingKiwaPath;
    var cwd_buf: [sys.PATH_MAX]u8 = undefined;
    const cwd = std.mem.sliceTo(libc.getcwd(&cwd_buf, cwd_buf.len) orelse return error.NoCwd, 0);
    const kiwa = try std.fs.path.joinZ(gpa, &.{ cwd, kiwa_arg });
    defer gpa.free(kiwa);
    const skewed = try std.fs.path.joinZ(gpa, &.{ cwd, skewed_arg });
    defer gpa.free(skewed);
    const kind_arg = args.next() orelse return error.MissingKind;
    const kind = std.meta.stringToEnum(Kind, kind_arg) orelse return error.UnknownKind;
    const filter = args.next();

    var on_alarm: libc.Sigaction = .{ .handler = .{ .handler = onCaseTimeout }, .mask = undefined, .flags = 0 };
    _ = libc.sigemptyset(&on_alarm.mask);
    _ = libc.sigaction(.ALRM, &on_alarm, null);
    const shell = try os.paneShell(gpa);
    defer {
        os.removePaneShell(shell);
        gpa.free(shell);
    }
    // Every case has its own socket, state, and directories, so functional
    // cases run in parallel. Perf cases measure the machine and run alone.
    const jobs: usize = if (kind == .perf) 1 else if (init.environ_map.get("KIWA_E2E_JOBS")) |v|
        @max(1, std.fmt.parseInt(usize, v, 10) catch 1)
    else
        std.Thread.getCpuCount() catch 1;
    var running: std.AutoHashMapUnmanaged(sys.pid_t, usize) = .empty;
    defer running.deinit(gpa);
    var tally: Tally = .{};
    for (cases, 0..) |case, i| {
        if (case.kind != kind) continue;
        if (filter) |f| if (std.mem.indexOf(u8, case.name, f) == null) continue;
        while (running.count() >= jobs) try reapCase(gpa, io, &running, &tally);
        const log = try caseLog(gpa, i);
        defer gpa.free(log);
        const pid = sys.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            const fd = sys.open(log, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600) catch sys._exit(2);
            _ = libc.dup2(fd, 1);
            _ = libc.dup2(fd, 2);
            // A hung case would otherwise hold CI until its job times out.
            running_case = case.name;
            _ = alarm(case_timeout_s);
            const ok = runCase(gpa, io, init.environ_map, kiwa, skewed, shell, i, case.run) catch |e| blk: {
                std.debug.print("    error: {t}\n", .{e});
                break :blk false;
            };
            sys._exit(if (ok) 0 else 1);
        }
        try running.put(gpa, pid, i);
    }
    while (running.count() > 0) try reapCase(gpa, io, &running, &tally);
    std.debug.print("{d} passed, {d} failed\n", .{ tally.passed, tally.failed });
    return if (tally.failed == 0) 0 else 1;
}

const Tally = struct { passed: usize = 0, failed: usize = 0 };

/// Where case `index` writes its output, so that parallel cases do not interleave.
fn caseLog(gpa: std.mem.Allocator, index: usize) ![:0]u8 {
    return std.fmt.allocPrintSentinel(gpa, "/tmp/kiwa-e2e-{d}-{d}.log", .{ sys.getpid(), index }, 0);
}

/// Waits for one running case, then prints its output and result.
fn reapCase(gpa: std.mem.Allocator, io: std.Io, running: *std.AutoHashMapUnmanaged(sys.pid_t, usize), tally: *Tally) !void {
    var status: c_int = 0;
    const pid = libc.waitpid(-1, &status, 0);
    if (pid < 0) return error.WaitFailed;
    const index = (running.fetchRemove(pid) orelse return).value;
    const log = try caseLog(gpa, index);
    defer gpa.free(log);
    if (std.Io.Dir.cwd().readFileAlloc(io, log, gpa, .limited(16 * 1024 * 1024))) |text| {
        defer gpa.free(text);
        std.debug.print("{s}", .{text});
    } else |_| {}
    std.Io.Dir.cwd().deleteFile(io, log) catch {};
    const ok = libc.W.IFEXITED(@bitCast(status)) and libc.W.EXITSTATUS(@bitCast(status)) == 0;
    std.debug.print("{s} {s}\n", .{ if (ok) "PASS" else "FAIL", cases[index].name });
    if (ok) tally.passed += 1 else tally.failed += 1;
}

fn runCase(gpa: std.mem.Allocator, io: std.Io, parent_env: *const std.process.Environ.Map, kiwa: [:0]const u8, skewed: [:0]const u8, shell: []const u8, index: usize, run: *const fn (*Ctx) anyerror!void) !bool {
    // A short, stable basename makes automatic tab names and hit coordinates deterministic.
    const made = try std.fmt.allocPrintSentinel(gpa, "/tmp/kiwa-e2e-{d}-{d}/ws", .{ sys.getpid(), index }, 0);
    defer gpa.free(made);
    try std.Io.Dir.cwd().createDirPath(io, made);
    defer std.Io.Dir.cwd().deleteTree(io, std.fs.path.dirname(made).?) catch {};
    // On macOS /tmp is a link to /private/tmp, the path that panes report.
    var real_buf: [sys.PATH_MAX]u8 = undefined;
    const real = libc.realpath(made, &real_buf) orelse return error.NoRealPath;
    const dir = try gpa.dupeSentinel(u8, std.mem.sliceTo(real, 0), 0);
    defer gpa.free(dir);

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", parent_env.get("PATH") orelse "/usr/bin:/bin");
    try env.put("HOME", dir);
    try env.put("USER", "test-user");
    try env.put("SHELL", shell);
    try env.put("PS1", prompt);
    try env.put("TERM", "xterm-256color");
    // Fake values that the server must strip from the pane's environment.
    const fake_tmux = try gpa.print("{s}/no-such-tmux,1,0", .{dir});
    defer gpa.free(fake_tmux);
    try env.put("TMUX", fake_tmux);
    try env.put("TMUX_PANE", "%0");
    const socket = try gpa.print("{s}/kiwa.sock", .{dir});
    defer gpa.free(socket);
    try env.put("KIWA_SOCKET", socket);
    const state = try gpa.print("{s}/state", .{dir});
    defer gpa.free(state);
    try env.put("KIWA_STATE_DIR", state);
    // Git in the case reads none of the user's configuration.
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_AUTHOR_NAME", "Kiwa Test");
    try env.put("GIT_AUTHOR_EMAIL", "test@kiwa.invalid");
    try env.put("GIT_COMMITTER_NAME", "Kiwa Test");
    try env.put("GIT_COMMITTER_EMAIL", "test@kiwa.invalid");

    var ctx: Ctx = .{
        .gpa = gpa,
        .io = io,
        .kiwa = kiwa,
        .skewed = skewed,
        .dir = dir,
        .dir_z = dir,
        .socket = socket,
        .env = try env.createPosixBlock(gpa, .{}),
    };
    defer {
        if (ctx.serverPid() catch null) |pid| {
            _ = ctx.run("kill-server") catch 0;
            ctx.waitServerGone(pid) catch {
                std.debug.print("    cleanup: kill-server failed; sending SIGKILL to {d}\n", .{pid});
                _ = libc.kill(pid, .KILL);
            };
        }
        for (ctx.outers.items) |o| o.destroy();
        ctx.outers.deinit(gpa);
        ctx.env.deinit(gpa);
    }
    run(&ctx) catch |e| {
        std.debug.print("    error: {t}\n", .{e});
        const log = try gpa.print("{s}/server.log", .{state});
        defer gpa.free(log);
        var buf: [4096]u8 = undefined;
        if (std.Io.Dir.cwd().readFile(io, log, &buf)) |text| {
            if (text.len > 0) std.debug.print("    server.log:\n{s}\n", .{text});
        } else |_| {}
        return false;
    };
    return true;
}

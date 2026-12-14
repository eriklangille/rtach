//! `clauntty` command: send commands to the Clauntty app from any shell.
//!
//! rtach runs as this command when invoked as `clauntty` (or by the older helper
//! names open-browser, forward-port and open-tab, which are symlinks to it).
//! Commands are lines written to a session's command FIFO; the master forwards them
//! to its Clauntty client. The FIFO is $RTACH_CMD_PIPE inside rtach sessions and the
//! machine's active session (see active.zig) everywhere else.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const sys = @import("sys.zig");
const active = @import("active.zig");
const inbox = @import("inbox.zig");
const pane_state = @import("pane_state.zig");
const ws = @import("ws.zig");
const review = @import("review.zig");

/// Names rtach answers to as this command
pub fn isCommandName(argv0: []const u8) bool {
    const name = std.fs.path.basename(argv0);
    for ([_][]const u8{ "clauntty", "open-browser", "forward-port", "open-tab" }) |known| {
        if (std.mem.eql(u8, name, known)) return true;
    }
    return false;
}

const usage =
    \\Usage: clauntty <command> [args]
    \\
    \\Send commands to the Clauntty app on your phone.
    \\
    \\Commands:
    \\  open <url>        Open a URL in the device's own browser, outside Clauntty
    \\                    (forwards localhost ports)
    \\  forward <port>    Forward a port to the phone (8000 or http://localhost:8000)
    \\  tab <port>[/path] Open a port in a Clauntty web tab, at a path if given
    \\                    (8000, 8000/admin or http://localhost:8000/admin?x=1);
    \\                    a page already open on the port goes to the path
    \\  show <file>...    Show images (png, jpg, gif, heic, webp) or videos (mp4, mov,
    \\                    m4v) in Clauntty; they wait on this machine until it connects
    \\  review <notes.json> [--repo DIR] [--base REF]
    \\                    Show a code change as a review in Clauntty, with the
    \\                    notes' priorities and comments; prints the user's
    \\                    comments when they send them
    \\  status            Show which session commands go to
    \\  ws <command>      Workspaces, tabs and split panes (clauntty ws for help)
    \\
    \\Commands go to the session Clauntty shows on this machine, so they arrive
    \\from panes it isn't showing too; with none, inside a Clauntty session, to
    \\that session.
    \\
;

pub fn main(allocator: std.mem.Allocator, io: std.Io, process_args: std.process.Args) u8 {
    var args = process_args.iterate();

    const argv0 = args.next() orelse "clauntty";
    const name = std.fs.path.basename(argv0);

    // Older helper names map onto subcommands
    const sub: []const u8 = if (std.mem.eql(u8, name, "open-browser"))
        "open"
    else if (std.mem.eql(u8, name, "forward-port"))
        "forward"
    else if (std.mem.eql(u8, name, "open-tab"))
        "tab"
    else
        args.next() orelse {
            writeOut(usage);
            return 2;
        };

    var rest: std.ArrayList([]const u8) = .empty;
    defer rest.deinit(allocator);
    while (args.next()) |arg| rest.append(allocator, arg) catch return fail("out of memory", .{});

    return run(allocator, io, sub, rest.items);
}

fn run(allocator: std.mem.Allocator, io: std.Io, sub: []const u8, args: []const []const u8) u8 {
    if (eql(sub, "-h") or eql(sub, "--help") or eql(sub, "help")) {
        writeOut(usage);
        return 0;
    }
    if (eql(sub, "status")) return status(io);

    // These go where `show` goes: the session the app shows first, so they arrive when
    // this pane isn't attached (the app lets idle panes go), else this session
    var pointer_buf: [std.fs.max_path_bytes]u8 = undefined;

    if (eql(sub, "open") or eql(sub, "browser")) {
        if (args.len != 1) return fail("usage: clauntty open <url>", .{});
        return sendLines(io, &.{.{ "browser", args[0] }}, appTarget(io, &pointer_buf));
    }

    if (eql(sub, "forward") or eql(sub, "tab")) {
        if (args.len != 1) return fail("usage: clauntty {s} <port>", .{sub});
        const port = parsePort(args[0]) orelse return fail("not a port: {s}", .{args[0]});
        const is_forward = eql(sub, "forward");
        const path = urlPath(args[0]);
        if (std.mem.indexOfAny(u8, path, "\r\n") != null) return fail("not a path: {s}", .{path});
        // A tab goes under the workspace of the pane that opened it, at the path if there
        // is one: `open;<port>;<pane>[;<path>]`
        var pane_buf: [std.fs.max_path_bytes]u8 = undefined;
        const value = if (is_forward)
            std.fmt.allocPrint(allocator, "{d}", .{port})
        else if (path.len > 0)
            std.fmt.allocPrint(allocator, "{d};{s};{s}", .{ port, paneId(io, &pane_buf), path })
        else
            std.fmt.allocPrint(allocator, "{d};{s}", .{ port, paneId(io, &pane_buf) });
        const line = value catch return fail("out of memory", .{});
        defer allocator.free(line);
        const code = sendLines(io, &.{.{ if (is_forward) "forward" else "open", line }}, appTarget(io, &pointer_buf));
        if (code == 0) {
            if (is_forward) printOut("Port {d} forwarded\n", .{port}) else printOut("Opened port {d}{s}\n", .{ port, path });
        }
        return code;
    }

    if (eql(sub, "show")) return show(allocator, io, args);
    if (eql(sub, "review")) return reviewCommand(allocator, io, args);
    if (eql(sub, "ws")) return ws.run(allocator, io, args);
    if (eql(sub, "agent-state")) return agentState(allocator, io, args);

    return fail("unknown command: {s} (see clauntty --help)", .{sub});
}

/// Leave each image in the inbox, then send `image;<id>;<path>` to the session. With
/// every image in the inbox, no reachable session isn't an error: the app picks them
/// up when it connects.
/// `clauntty agent-state [--agent codex|antigravity] working|blocked|done|idle|end`, run by an
/// agent's hooks (Claude Code's: see RtachDeployer.deployClaudeHook; Antigravity's,
/// `agy`: deployAntigravityHooks). Tells this session's master, which shows it in the
/// app; a hook's JSON on stdin can carry a "message", kept as the note. Quiet and always
/// exit 0: a failing hook would bother the agent. Outside an rtach session it does
/// nothing (Claude in a Herdr pane or another terminal), but for what Antigravity needs
/// printed (`antigravityOutput`).
///
/// Antigravity's hooks say less than Claude's, so its input decides some of it: `done`
/// from Stop is `working` while background commands still run (not `fullyIdle`); its
/// last prompt is the task. `title` is its title command, which runs whenever its state
/// changes: an approval showing is `blocked`, working again is `unblock` (the master
/// makes that `working` only if it was waiting on the user). A question has a hook of
/// its own (PreToolUse on ask_question: `blocked`).
fn agentState(allocator: std.mem.Allocator, io: std.Io, args_in: []const []const u8) u8 {
    var args = args_in;
    var agent: pane_state.Agent = .claude;
    if (args.len >= 2 and eql(args[0], "--agent")) {
        agent = std.meta.stringToEnum(pane_state.Agent, args[1]) orelse .none;
        args = args[2..];
    }
    if (args.len != 1 or agent == .none) return 0;
    var state = args[0];

    var input: []const u8 = "";
    var buf: [64 * 1024]u8 = undefined;
    if (!sys.isatty(posix.STDIN_FILENO)) {
        var len: usize = 0;
        while (len < buf.len) {
            const n = sys.read(posix.STDIN_FILENO, buf[len..]) catch break;
            if (n == 0) break;
            len += n;
        }
        input = buf[0..len];
        // PostToolUse can include a large tool result. Finish reading it so
        // Codex can write the whole event even though we only need the state.
        if (agent == .codex and len == buf.len) {
            var discard: [4096]u8 = undefined;
            while ((sys.read(posix.STDIN_FILENO, &discard) catch 0) != 0) {}
        }
    }
    if (agent == .antigravity) antigravityOutput(allocator, io, state, input);
    const inherited = envTarget();
    // A shared server may have no pipe, or a pipe inherited from its first
    // client. Never deliver another thread's task to that client.
    if (agent == .codex and (inherited == null or hasCodexTitle(io, inherited.?.fifo))) {
        routeCodex(allocator, io, state, input);
        return 0;
    }
    const target = inherited orelse return 0;

    var note: []const u8 = "";
    // UserPromptSubmit's prompt: the agent's task, for the app's title
    var prompt: ?[]const u8 = null;
    // The conversation's id (every hook has it), so the app can resume it in its chat view
    var session_id: ?[]const u8 = null;
    switch (agent) {
        .claude => {
            note = hookField(allocator, input, "message") orelse "";
            prompt = hookField(allocator, input, "prompt");
            session_id = hookField(allocator, input, "session_id");
        },
        .codex => {
            // UserPromptSubmit carries the task. A Codex session_id must never be
            // passed to the app's Claude chat launcher.
            if (eql(state, "working")) prompt = hookField(allocator, input, "prompt");
            if (eql(state, "blocked")) note = "Codex needs approval";
        },
        .antigravity => {
            if (eql(state, "title")) {
                // An approval showing; else working again after one (or after a question)
                if (hookBool(allocator, input, "tool_confirmation_pending") == true) {
                    state = "blocked";
                } else if (eql(hookField(allocator, input, "agent_state") orelse "", "working")) {
                    state = "unblock";
                } else return 0;
            } else {
                prompt = hookField(allocator, input, "lastUserInput");
                if (eql(state, "done") and hookBool(allocator, input, "fullyIdle") == false) state = "working";
            }
        },
        .none => return 0,
    }
    // Claude's "waiting for your input" reminder isn't a question for the user
    if (std.mem.indexOf(u8, note, "waiting for your input") != null) return 0;

    var line_buf: [1024]u8 = undefined;
    // The note can't break the line format
    var clean: [512]u8 = undefined;
    var n: usize = 0;
    for (note) |c| {
        if (n == clean.len) break;
        clean[n] = if (c == '\n' or c == ';') ' ' else c;
        n += 1;
    }
    // Claude's is the plain line, which older masters read too
    const line = (if (agent == .claude)
        std.fmt.bufPrint(&line_buf, "state;{s};{s}\n", .{ state, clean[0..n] })
    else
        std.fmt.bufPrint(&line_buf, "state;{s}:{s};{s}\n", .{ state, @tagName(agent), clean[0..n] })) catch return 0;
    const fd = openFifo(target.fifo) catch return 0;
    defer sys.close(fd);
    // The task and conversation first: the state line flushes the pane's state to the app
    if (session_id) |id| {
        var id_line: [pane_state.agent_session_max + 16]u8 = undefined;
        // Not a whole id (too long, a newline) is no id: the master checks the rest
        if (id.len <= pane_state.agent_session_max and std.mem.indexOfScalar(u8, id, '\n') == null) {
            const il = std.fmt.bufPrint(&id_line, "agent-session;{s}\n", .{id}) catch "";
            writeAllFd(io, fd, il) catch {};
        }
    }
    if (prompt) |p| {
        var task_buf: [pane_state.task_max]u8 = undefined;
        const task = pane_state.taskFromPrompt(p, &task_buf);
        if (task.len > 0) {
            var task_line: [pane_state.task_max + 8]u8 = undefined;
            const tl = std.fmt.bufPrint(&task_line, "task;{s}\n", .{task}) catch "";
            writeAllFd(io, fd, tl) catch {};
        }
    }
    writeAllFd(io, fd, line) catch {};
    return 0;
}

/// What Antigravity reads back from its hooks and title command: PreToolUse must
/// decide ("allow": on to its own rules, as with no hook), the title command's output
/// is the window's title, and the rest take JSON
fn antigravityOutput(allocator: std.mem.Allocator, io: std.Io, state: []const u8, input: []const u8) void {
    const out: []const u8 = if (eql(state, "title"))
        "Antigravity\n"
    else if (eql(hookField(allocator, input, "hookEventName") orelse "", "PreToolUse"))
        "{\"decision\":\"allow\"}\n"
    else
        "{}\n";
    writeAllFd(io, posix.STDOUT_FILENO, out) catch {};
}

// Read just the top-level session_id. A large tool result can extend beyond
// the retained part of stdin; it mustn't hide the preceding session_id.
fn codexSession(allocator: std.mem.Allocator, input: []const u8) ?[]const u8 {
    var scan = std.json.Scanner.initCompleteInput(allocator, input);
    defer scan.deinit();
    if ((scan.next() catch return null) != .object_begin) return null;
    while (true) {
        const key = scan.next() catch return null;
        if (key != .string) return null;
        if (eql(key.string, "session_id")) {
            const id = scan.next() catch return null;
            if (id != .string or id.string.len != 36 or pane_state.codexThread(id.string).len != 36) return null;
            return id.string;
        }
        scan.skipValue() catch return null;
    }
}

const CodexSnapshot = struct { fg: []const u8, title: []const u8 };

fn hasCodexTitle(io: std.Io, fifo: []const u8) bool {
    if (!std.mem.endsWith(u8, fifo, ".cmd")) return false;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}.state", .{fifo[0 .. fifo.len - 4]}) catch return false;
    var buf: [2048]u8 = undefined;
    const data = std.Io.Dir.cwd().readFile(io, path, &buf) catch return false;
    const snapshot = std.json.parseFromSlice(CodexSnapshot, std.heap.page_allocator, data, .{ .ignore_unknown_fields = true }) catch return false;
    defer snapshot.deinit();
    return pane_state.codexThread(snapshot.value.title).len > 0;
}

// Resolve a thread only when exactly one foreground Codex pane names it.
// The master checks the ID again, in case /resume raced the FIFO write.
fn codexPipe(io: std.Io, thread: []const u8, out: []u8) ?[]const u8 {
    const home = sys.getenv("HOME") orelse return null;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/.clauntty/sessions", .{home}) catch return null;
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    var found: ?[]const u8 = null;
    while (it.next(io) catch return null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".state")) continue;
        var buf: [2048]u8 = undefined;
        const data = dir.readFile(io, entry.name, &buf) catch continue;
        if (std.mem.indexOf(u8, data, thread[0..29]) == null) continue;
        const snapshot = std.json.parseFromSlice(CodexSnapshot, std.heap.page_allocator, data, .{ .ignore_unknown_fields = true }) catch continue;
        defer snapshot.deinit();
        if (!eql(snapshot.value.fg, "codex") or !pane_state.matchesCodexThread(snapshot.value.title, thread)) continue;
        if (found != null) return null;
        found = std.fmt.bufPrint(out, "{s}/{s}.cmd", .{ path, entry.name[0 .. entry.name.len - ".state".len] }) catch return null;
    }
    return found;
}

fn routeCodex(allocator: std.mem.Allocator, io: std.Io, state: []const u8, input: []const u8) void {
    const thread = codexSession(allocator, input) orelse return;
    const prompt = if (eql(state, "working")) hookField(allocator, input, "prompt") else null;
    var task_buf: [pane_state.task_max]u8 = undefined;
    const task = if (prompt) |p| pane_state.taskFromPrompt(p, &task_buf) else "";
    var path: [std.fs.max_path_bytes]u8 = undefined;
    // A prompt on the command line can arrive before the TUI's first title.
    var retries: usize = if (prompt != null) 10 else 0;
    const fifo = while (true) {
        if (codexPipe(io, thread, &path)) |fifo| break fifo;
        if (retries == 0) return;
        retries -= 1;
        io.sleep(.fromMilliseconds(50), .awake) catch return;
    };
    const stat = std.Io.Dir.cwd().statFile(io, fifo, .{ .follow_symlinks = false }) catch return;
    if (stat.kind != .named_pipe) return;
    const fd = openFifo(fifo) catch return;
    defer sys.close(fd);
    var buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "codex;{s};{s};{s}\n", .{ thread, state, task }) catch return;
    writeAllFd(io, fd, line) catch {};
}

/// A bool field of a hook's JSON input, nil if it isn't there
fn hookBool(allocator: std.mem.Allocator, input: []const u8, name: []const u8) ?bool {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, input, .{}) catch return null;
    const obj = switch (parsed) {
        .object => |o| o,
        else => return null,
    };
    return switch (obj.get(name) orelse return null) {
        .bool => |b| b,
        else => null,
    };
}

/// A string field of a hook's JSON input
fn hookField(allocator: std.mem.Allocator, input: []const u8, name: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, input, .{}) catch return null;
    const obj = switch (parsed) {
        .object => |o| o,
        else => return null,
    };
    return switch (obj.get(name) orelse return null) {
        .string => |m| m,
        else => null,
    };
}

fn show(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) u8 {
    if (args.len == 0) return fail("usage: clauntty show <image>...", .{});

    var paths: std.ArrayList([]const u8) = .empty;
    defer {
        for (paths.items) |path| allocator.free(path);
        paths.deinit(allocator);
    }
    for (args) |arg| {
        if (!isMediaPath(arg)) return fail("not an image (png, jpg, gif, heic, webp) or video (mp4, mov, m4v): {s}", .{arg});
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const real_len = std.Io.Dir.cwd().realPathFile(io, arg, &real_buf) catch |err|
            return fail("{s}: {s}", .{ arg, errorText(err) });
        if (std.mem.indexOfScalar(u8, real_buf[0..real_len], '\n') != null) return fail("path contains a newline: {s}", .{arg});
        const path = allocator.dupe(u8, real_buf[0..real_len]) catch return fail("out of memory", .{});
        paths.append(allocator, path) catch {
            allocator.free(path);
            return fail("out of memory", .{});
        };
    }

    var inbox_buf: [std.fs.max_path_bytes]u8 = undefined;
    const inbox_dir: ?[]const u8 = if (sys.getenv("HOME")) |home| inbox.dirPath(home, &inbox_buf) else null;
    const now_ms: i64 = @intCast(@divFloor(sys.realtimeNs(), std.time.ns_per_ms));
    if (inbox_dir) |dir| inbox.prune(io, dir, now_ms);
    var copies_buf: [std.fs.max_path_bytes]u8 = undefined;
    const copies_dir: ?[]const u8 = if (sys.getenv("HOME")) |home| inbox.copiesPath(home, &copies_buf) else null;
    if (copies_dir) |dir| inbox.pruneCopies(io, dir, now_ms);

    // The pane that sent it, so the app shows it in that pane's window
    var pane_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pane = paneId(io, &pane_buf);

    var lines: std.ArrayList([2][]const u8) = .empty;
    defer {
        for (lines.items) |line| allocator.free(line[1]);
        lines.deinit(allocator);
    }
    var queued: usize = 0;
    for (paths.items, 0..) |path, i| {
        var id_buf: [64]u8 = undefined;
        const id = inbox.makeId(&id_buf, now_ms, std.c.getpid(), i);
        // The app reads a copy: over SSH it may not be allowed to read the file itself
        // (a Mac's ~/Desktop). Without one (a sandbox that can't write it) it tries the
        // file.
        var copy_buf: [std.fs.max_path_bytes]u8 = undefined;
        const sent = if (copies_dir) |dir| inbox.copy(io, dir, id, path, &copy_buf) catch path else path;
        const in_inbox = if (inbox_dir) |dir| blk: {
            inbox.add(io, dir, id, sent, pane) catch break :blk false;
            break :blk true;
        } else false;
        if (in_inbox) queued += 1;
        // Without an entry (a sandbox may not let us write one) the app has nothing to
        // delete, so the plain path will do, unless there's a pane to name
        const value = if (in_inbox or pane.len > 0)
            std.fmt.allocPrint(allocator, "{s};{s};{s}", .{ id, pane, sent })
        else
            allocator.dupe(u8, sent);
        lines.append(allocator, .{ "image", value catch return fail("out of memory", .{}) }) catch return fail("out of memory", .{});
    }

    const plural = if (lines.items.len == 1) "" else "s";
    // The session the app shows first: the app is attached there even when this pane
    // is off screen
    var pointer_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target = appTarget(io, &pointer_buf);
    const reachable = if (target) |t| fifoOpen(t.fifo) else false;
    if (!reachable and queued == lines.items.len) {
        printOut("Queued {d} image{s} (shown when Clauntty connects)\n", .{ lines.items.len, plural });
        return 0;
    }
    const code = sendLines(io, lines.items, target);
    if (code == 0) printOut("Sent {d} image{s} to Clauntty\n", .{ lines.items.len, plural });
    return code;
}

/// Bundle the change for the app, send `review;<id>;<pane>` the way `show` sends images,
/// then wait for the user's comments. With no app listening the review waits on this
/// machine: the app looks for reviews when it connects.
fn reviewCommand(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var pane_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pane = paneId(io, &pane_buf);
    const made = review.make(arena, io, args, pane) orelse return 1;
    const plural = if (made.files == 1) "" else "s";

    var pointer_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target = appTarget(io, &pointer_buf);
    var value_buf: [160]u8 = undefined;
    const value = std.fmt.bufPrint(&value_buf, "{s};{s}", .{ made.id, pane }) catch unreachable;
    if (target != null and fifoOpen(target.?.fifo) and sendLines(io, &.{.{ "review", value }}, target) == 0) {
        printOut("Review of {d} file{s} sent to Clauntty; waiting for comments\n", .{ made.files, plural });
    } else {
        printOut("Review of {d} file{s} queued (shown when Clauntty connects); waiting for comments\n", .{ made.files, plural });
    }
    return review.wait(arena, io, made);
}

/// The pane this command runs for: the one showing the Codex thread that ran it, else
/// this session (`$RTACH_SESSION_ID`). Empty outside rtach, or if the ID doesn't fit in
/// a command.
fn paneId(io: std.Io, buf: []u8) []const u8 {
    const id = codexPane(io, buf) orelse sys.getenv("RTACH_SESSION_ID") orelse return "";
    if (id.len > 64 or std.mem.indexOfAny(u8, id, ";\n\t") != null) return "";
    return id;
}

/// A shared Codex server runs commands with no session of their own, or its first
/// client's, so go by the thread it names. Null when the environment is right as it is;
/// empty when it names a pane that shows another thread.
fn codexPane(io: std.Io, buf: []u8) ?[]const u8 {
    const thread = sys.getenv("CODEX_THREAD_ID") orelse return null;
    if (thread.len != 36 or pane_state.codexThread(thread).len != 36) return null;
    if (codexPipe(io, thread, buf)) |fifo| return sessionId(fifo);
    const inherited = envTarget() orelse return null;
    return if (hasCodexTitle(io, inherited.fifo)) "" else null;
}

// MARK: Target

const Target = struct {
    fifo: []const u8,
    /// From $RTACH_CMD_PIPE (this session) rather than the active pointer
    from_env: bool,
};

fn resolveTarget(io: std.Io, pointer_buf: []u8) ?Target {
    return envTarget() orelse activeTarget(io, pointer_buf);
}

/// Where commands for the app go: the session it shows on this machine, if its master
/// is there, else this session's pipe
fn appTarget(io: std.Io, pointer_buf: []u8) ?Target {
    if (activeTarget(io, pointer_buf)) |t| if (fifoOpen(t.fifo)) return t;
    return envTarget();
}

/// This session's pipe
fn envTarget() ?Target {
    const pipe = sys.getenv("RTACH_CMD_PIPE") orelse return null;
    return if (pipe.len > 0) .{ .fifo = pipe, .from_env = true } else null;
}

/// The pipe of the session Clauntty last had active on this machine
fn activeTarget(io: std.Io, pointer_buf: []u8) ?Target {
    const home = sys.getenv("HOME") orelse return null;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const pointer = std.fmt.bufPrint(&path_buf, "{s}/.clauntty/active", .{home}) catch return null;
    const fifo = active.read(io, pointer, pointer_buf) orelse return null;
    return .{ .fifo = fifo, .from_env = false };
}

/// The session the app shows on this machine (the active pointer), copied into `buf`
pub fn activeSessionId(io: std.Io, buf: []u8) ?[]const u8 {
    var pointer_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target = activeTarget(io, &pointer_buf) orelse return null;
    const id = sessionId(target.fifo);
    if (id.len == 0 or id.len > buf.len) return null;
    @memcpy(buf[0..id.len], id);
    return buf[0..id.len];
}

/// Tell the app something, quietly: nothing is printed when no app is listening.
/// Every device that has a session here hears it (each through the session it last
/// claimed: active.devicePath); a `workspace;<ws>/<pane>` to show a new pane is only
/// for the device in use, the others refresh. Without device pointers (older masters),
/// the session the app shows on this machine first (it may not be attached to this
/// one), then this session.
pub fn notify(io: std.Io, kind: []const u8, value: []const u8) void {
    const show_pane = std.mem.eql(u8, kind, "workspace") and value.len > 0;
    const reached = notifyDevices(io, kind, if (show_pane) "" else value);
    if (reached and !show_pane) return;
    var pointer_buf: [std.fs.max_path_bytes]u8 = undefined;
    const targets = [_]?Target{ activeTarget(io, &pointer_buf), envTarget() };
    for (targets) |maybe| {
        if (sendQuietly(io, maybe orelse continue, kind, value)) return;
    }
}

/// `@<device>;<kind>;<value>` to each device's session (~/.clauntty/devices), whose
/// master gives it to that device's client. Pointers to sessions that are gone are
/// removed. True if any device was reached.
fn notifyDevices(io: std.Io, kind: []const u8, value: []const u8) bool {
    const home = sys.getenv("HOME") orelse return false;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = std.fmt.bufPrint(&dir_buf, "{s}/.clauntty/devices", .{home}) catch return false;
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var reached = false;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file or entry.name.len != 32) continue;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir_path, entry.name }) catch continue;
        var fifo_buf: [std.fs.max_path_bytes]u8 = undefined;
        const fifo = active.read(io, path, &fifo_buf) orelse continue;
        var line_buf: [1024]u8 = undefined;
        const addressed = std.fmt.bufPrint(&line_buf, "@{s};{s}", .{ entry.name, kind }) catch continue;
        // Nobody reading: its session is gone
        const fd = openFifo(fifo) catch {
            active.clearIf(io, path, fifo);
            continue;
        };
        sys.close(fd);
        if (sendQuietly(io, .{ .fifo = fifo, .from_env = false }, addressed, value)) reached = true;
    }
    return reached;
}

/// Tell the session the app shows on this machine something. False if there's none, or
/// its master is gone.
pub fn notifyActive(io: std.Io, kind: []const u8, value: []const u8) bool {
    var pointer_buf: [std.fs.max_path_bytes]u8 = undefined;
    return sendQuietly(io, activeTarget(io, &pointer_buf) orelse return false, kind, value);
}

fn sendQuietly(io: std.Io, target: Target, kind: []const u8, value: []const u8) bool {
    var buf: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{s};{s}\n", .{ kind, value }) catch return false;
    const fd = openFifo(target.fifo) catch return false;
    defer sys.close(fd);
    writeAllFd(io, fd, text) catch return false;
    return true;
}

const no_target_msg = "no Clauntty session is active on this machine (open a Clauntty tab connected to it)";

/// Write `kind;value` lines to the target session's FIFO
fn sendLines(io: std.Io, lines: []const [2][]const u8, target_override: ?Target) u8 {
    var pointer_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target = target_override orelse resolveTarget(io, &pointer_buf) orelse return fail(no_target_msg, .{});

    const fd = openFifo(target.fifo) catch |err| {
        if (target.from_env) return fail("session command pipe unavailable ({s}): {s}", .{ errorText(err), target.fifo });
        return fail(no_target_msg, .{});
    };
    defer sys.close(fd);

    var buf: [8192]u8 = undefined;
    for (lines) |line| {
        const text = std.fmt.bufPrint(&buf, "{s};{s}\n", .{ line[0], line[1] }) catch return fail("argument too long", .{});
        writeAllFd(io, fd, text) catch |err| return fail("failed to send command: {s}", .{errorText(err)});
    }
    return 0;
}

/// Whether the FIFO has a reader (the session's master is running)
fn fifoOpen(path: []const u8) bool {
    const fd = openFifo(path) catch return false;
    sys.close(fd);
    return true;
}

/// Open a FIFO for writing without blocking. error.NoReader means the session's
/// master is gone.
fn openFifo(path: []const u8) !posix.fd_t {
    const path_z = try posix.toPosixPath(path);
    return sys.open(&path_z, .{ .ACCMODE = .WRONLY, .NONBLOCK = true }, 0);
}

fn writeAllFd(io: std.Io, fd: posix.fd_t, data: []const u8) !void {
    var written: usize = 0;
    var retries: usize = 0;
    while (written < data.len) {
        const n = sys.write(fd, data[written..]) catch |err| switch (err) {
            // Pipe momentarily full (the master reads it from its event loop)
            error.WouldBlock => {
                retries += 1;
                if (retries > 200) return err;
                try io.sleep(.fromMilliseconds(5), .awake);
                continue;
            },
            else => return err,
        };
        written += n;
    }
}

fn status(io: std.Io) u8 {
    var pointer_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target = appTarget(io, &pointer_buf) orelse {
        printOut("No active Clauntty session on this machine.\n", .{});
        return 1;
    };
    if (!fifoOpen(target.fifo)) {
        printOut("Session {s} is gone ({s}).\n", .{ sessionId(target.fifo), target.fifo });
        return 1;
    }
    printOut("Commands go to session {s} ({s}).\n", .{
        sessionId(target.fifo),
        if (target.from_env) "this session, $RTACH_CMD_PIPE" else "the one Clauntty shows",
    });
    return 0;
}

// MARK: Helpers

/// Session ID from a FIFO path (/.../sessions/<id>.cmd)
fn sessionId(fifo: []const u8) []const u8 {
    const base = std.fs.path.basename(fifo);
    return if (std.mem.endsWith(u8, base, ".cmd")) base[0 .. base.len - 4] else base;
}

/// Port from "8000", ":8000", "localhost:8000" or "http://localhost:8000/path"
pub fn parsePort(arg: []const u8) ?u16 {
    var rest = arg;
    if (std.mem.indexOf(u8, rest, "://")) |i| rest = rest[i + 3 ..];
    if (std.mem.indexOfAny(u8, rest, "/?#")) |i| rest = rest[0..i];
    if (std.mem.lastIndexOfScalar(u8, rest, ':')) |i| rest = rest[i + 1 ..];
    const port = std.fmt.parseInt(u16, rest, 10) catch return null;
    return if (port == 0) null else port;
}

/// What follows the port: `/app?x=1` from "8000/app?x=1" or "http://localhost:8000/app?x=1",
/// empty from "8000"
pub fn urlPath(arg: []const u8) []const u8 {
    var rest = arg;
    if (std.mem.indexOf(u8, rest, "://")) |i| rest = rest[i + 3 ..];
    const start = std.mem.indexOfAny(u8, rest, "/?#") orelse return "";
    return rest[start..];
}

/// What the app can show: images, and videos Apple's players play (not webm or mkv)
pub fn isMediaPath(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".heic", ".webp", ".mp4", ".mov", ".m4v" }) |known| {
        if (std.ascii.eqlIgnoreCase(ext, known)) return true;
    }
    return false;
}

fn errorText(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "not found",
        error.AccessDenied => "permission denied",
        error.NoReader => "no reader",
        else => @errorName(err),
    };
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn writeOut(text: []const u8) void {
    _ = sys.write(posix.STDOUT_FILENO, text) catch {};
}

fn printOut(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    writeOut(std.fmt.bufPrint(&buf, fmt, args) catch return);
}

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    var buf: [1024]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "clauntty: " ++ fmt ++ "\n", args) catch "clauntty: error\n";
    // Not in tests that expect a failure: `zig build test` shows a test's stderr as a
    // failed command, even when every test passes
    if (!builtin.is_test) _ = sys.write(posix.STDERR_FILENO, msg) catch {};
    return 1;
}

const testing = std.testing;
extern "c" fn mkfifo(path: [*:0]const u8, mode: posix.mode_t) c_int;

test "isCommandName" {
    try testing.expect(isCommandName("/home/u/.clauntty/bin/clauntty"));
    try testing.expect(isCommandName("open-browser"));
    try testing.expect(!isCommandName("/home/u/.clauntty/bin/rtach-2.9.0"));
}

test "parsePort" {
    try testing.expectEqual(@as(?u16, 8000), parsePort("8000"));
    try testing.expectEqual(@as(?u16, 8000), parsePort(":8000"));
    try testing.expectEqual(@as(?u16, 3000), parsePort("localhost:3000"));
    try testing.expectEqual(@as(?u16, 5173), parsePort("http://localhost:5173/app?x=1"));
    try testing.expectEqual(@as(?u16, 8080), parsePort("http://[::1]:8080"));
    try testing.expectEqual(@as(?u16, null), parsePort("http://localhost"));
    try testing.expectEqual(@as(?u16, null), parsePort("0"));
}

test "urlPath" {
    try testing.expectEqualStrings("", urlPath("8000"));
    try testing.expectEqualStrings("", urlPath("http://localhost:8000"));
    try testing.expectEqualStrings("/", urlPath("localhost:8000/"));
    try testing.expectEqualStrings("/studio/component/X?plain=1", urlPath("8000/studio/component/X?plain=1"));
    try testing.expectEqualStrings("/app?x=1#top", urlPath("http://localhost:5173/app?x=1#top"));
    try testing.expectEqualStrings("?x=1", urlPath(":8000?x=1"));
    try testing.expectEqualStrings("/x", urlPath("http://[::1]:8080/x"));
    try testing.expectEqual(@as(?u16, null), parsePort("70000"));
}

test "isMediaPath" {
    try testing.expect(isMediaPath("shot.png"));
    try testing.expect(isMediaPath("/tmp/Photo.JPEG"));
    try testing.expect(isMediaPath("demo.mp4"));
    try testing.expect(isMediaPath("Screen Recording.MOV"));
    try testing.expect(!isMediaPath("clip.webm"));
    try testing.expect(!isMediaPath("notes.txt"));
    try testing.expect(!isMediaPath("png"));
}

test "sendLines writes kind;value lines to the FIFO" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fifo = try std.fmt.bufPrintZ(&path_buf, "{s}/s.cmd", .{dir});

    try testing.expectEqual(@as(c_int, 0), mkfifo(fifo, 0o600));

    // No reader yet: sending fails rather than blocking
    try testing.expectEqual(@as(u8, 1), sendLines(io, &.{.{ "open", "1" }}, .{ .fifo = fifo, .from_env = true }));

    const reader = try sys.open(fifo, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, 0);
    defer sys.close(reader);

    try testing.expectEqual(@as(u8, 0), sendLines(io, &.{ .{ "image", "/a.png" }, .{ "image", "/b.png" } }, .{ .fifo = fifo, .from_env = true }));
    var buf: [64]u8 = undefined;
    const n = try posix.read(reader, &buf);
    try testing.expectEqualStrings("image;/a.png\nimage;/b.png\n", buf[0..n]);
}

//! What's happening in a session, for the app's pane titles, status and notifications:
//! the program in front, its directory, and an agent's state.
//!
//! The master probes the foreground process every second or so (`probe`). Agent state
//! comes from the agent's hooks (`clauntty agent-state`, a `state;` line on the
//! command pipe): Claude Code's, Codex's or Antigravity's (`agy`, its hooks and title command),
//! with the terminal title as a fallback for Claude Code and Codex. Its task is the
//! last prompt the user sent it (a `task;` line from the same hook). The master
//! writes it all to `<socket>.state` as one JSON line and sends the same line to the
//! app as `pane;<id>;<json>`.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

pub const Agent = enum {
    none,
    claude,
    codex,
    /// Antigravity's CLI, `agy`: no hook says when it ends, so it ends when `agy` leaves the
    /// foreground
    antigravity,

    /// Its foreground process, when it's in front
    pub fn program(self: Agent) []const u8 {
        return switch (self) {
            .none => "",
            .claude => "claude",
            .codex => "codex",
            .antigravity => "agy",
        };
    }

    /// What the app and notices call it
    pub fn label(self: Agent) []const u8 {
        return switch (self) {
            .none, .claude => "Claude",
            .codex => "Codex",
            .antigravity => "Antigravity",
        };
    }
};

pub const Status = enum {
    /// No agent in the session
    none,
    /// An agent waiting for a prompt
    idle,
    working,
    /// Waiting on the user (a permission prompt, a question)
    blocked,
    /// Finished its turn
    done,
};

pub const PaneState = struct {
    fg: [64]u8 = undefined,
    fg_len: usize = 0,
    cwd: [1024]u8 = undefined,
    cwd_len: usize = 0,
    agent: Agent = .none,
    status: Status = .none,
    note: [256]u8 = undefined,
    note_len: usize = 0,
    /// The last prompt sent to the agent, tidied (`taskFromPrompt`)
    task: [task_max]u8 = undefined,
    task_len: usize = 0,
    /// Set by a hook: then the title doesn't override the status
    from_hook: bool = false,
    /// Unix ms when the agent last went to done, 0 while it isn't: the app tells a finish
    /// the user hasn't seen from one they have, across its restarts
    done_at: i64 = 0,
    /// The agent's conversation (Claude Code's session id, from its hooks), so the app can
    /// resume it elsewhere: in its chat view, which runs `claude --resume` headless
    agent_session: [agent_session_max]u8 = undefined,
    agent_session_len: usize = 0,

    pub fn fgName(self: *const PaneState) []const u8 {
        return self.fg[0..self.fg_len];
    }

    pub fn cwdPath(self: *const PaneState) []const u8 {
        return self.cwd[0..self.cwd_len];
    }

    pub fn noteText(self: *const PaneState) []const u8 {
        return self.note[0..self.note_len];
    }

    pub fn taskText(self: *const PaneState) []const u8 {
        return self.task[0..self.task_len];
    }

    pub fn agentSession(self: *const PaneState) []const u8 {
        return self.agent_session[0..self.agent_session_len];
    }

    /// Record the agent's conversation id. Only an id's characters (letters, digits, '-',
    /// '_'), as it goes into a command the app types. True if it changed.
    pub fn setAgentSession(self: *PaneState, id: []const u8) bool {
        if (id.len > self.agent_session.len) return false;
        for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
        if (std.mem.eql(u8, self.agentSession(), id)) return false;
        @memcpy(self.agent_session[0..id.len], id);
        self.agent_session_len = id.len;
        return true;
    }

    /// An agent pane's name, as the app titles it: the conversation's name from Claude
    /// Code's title (after its spinner or "✳"), else the task, else the agent's name
    pub fn agentLabel(self: *const PaneState, title: []const u8) []const u8 {
        const fallback = if (self.task_len > 0) self.taskText() else self.agent.label();
        if (self.agent == .codex) return fallback;
        const view = std.unicode.Utf8View.init(title) catch return fallback;
        var it = view.iterator();
        const first = it.nextCodepoint() orelse return fallback;
        if (first < 0x2000) return fallback;
        const topic = std.mem.trim(u8, title[it.i..], " ");
        if (topic.len == 0 or std.mem.eql(u8, topic, "Claude Code")) return fallback;
        return topic;
    }

    /// Back as it was before a live upgrade (upgrade.zig): fields by name, unknown names
    /// leave the default
    pub fn restore(self: *PaneState, fg: []const u8, cwd: []const u8, agent: []const u8, status: []const u8, note: []const u8, task: []const u8, from_hook: bool, done_at: i64, agent_session: []const u8) void {
        _ = self.setForeground(fg, cwd);
        self.agent = std.meta.stringToEnum(Agent, agent) orelse .none;
        self.status = std.meta.stringToEnum(Status, status) orelse .none;
        const n = @min(note.len, self.note.len);
        @memcpy(self.note[0..n], note[0..n]);
        self.note_len = n;
        _ = self.setTask(task);
        self.from_hook = from_hook;
        // Live upgrades from before 2.42 may carry a misidentified spinner.
        if (!from_hook and self.agent == .claude and std.mem.eql(u8, fg, "codex")) self.agent = .codex;
        self.done_at = if (self.status == .done) done_at else 0;
        _ = self.setAgentSession(agent_session);
    }

    /// Record the agent's task. True if it changed.
    pub fn setTask(self: *PaneState, task: []const u8) bool {
        const n = @min(task.len, self.task.len);
        if (std.mem.eql(u8, self.taskText(), task[0..n])) return false;
        @memcpy(self.task[0..n], task[0..n]);
        self.task_len = n;
        return true;
    }

    /// Record the foreground process. True if anything changed.
    pub fn setForeground(self: *PaneState, fg_name: []const u8, cwd: []const u8) bool {
        // Claude Code under its version's name whose binary an update has since removed:
        // `programName` can't find where it ran from, but the hooks said it's Claude
        const fg = if (self.agent == .claude and looksLikeVersion(fg_name)) "claude" else fg_name;
        const fg_n = @min(fg.len, self.fg.len);
        const cwd_n = @min(cwd.len, self.cwd.len);
        if (std.mem.eql(u8, self.fgName(), fg[0..fg_n]) and std.mem.eql(u8, self.cwdPath(), cwd[0..cwd_n])) return false;
        @memcpy(self.fg[0..fg_n], fg[0..fg_n]);
        self.fg_len = fg_n;
        @memcpy(self.cwd[0..cwd_n], cwd[0..cwd_n]);
        self.cwd_len = cwd_n;
        // A spinner can arrive before the first foreground probe. Codex and Claude
        // use the same glyphs. Hooks take precedence once the user trusts them.
        if (!self.from_hook and self.agent == .claude and std.mem.eql(u8, fg, "codex")) self.agent = .codex;
        // Also clear Codex after a crash or an untrusted SessionEnd hook.
        if ((self.agent == .antigravity or self.agent == .codex) and !std.mem.eql(u8, self.fgName(), self.agent.program())) {
            self.agent = .none;
            self.status = .none;
            self.from_hook = false;
            self.task_len = 0;
            self.note_len = 0;
            self.done_at = 0;
            self.agent_session_len = 0;
        }
        return true;
    }

    /// Claude Code's hook: see `applyAgentHook`
    pub fn applyHook(self: *PaneState, status_name: []const u8, note: []const u8, now_ms: i64) bool {
        return self.applyAgentHook(.claude, status_name, note, now_ms);
    }

    /// A hook's `state;<status>[:<agent>];<note>` (status "end": the agent exited;
    /// "unblock": back to working if it was waiting on the user, else nothing, for
    /// Antigravity's title command, which says when an approval was answered), at
    /// `now_ms` (unix ms). True if anything changed.
    pub fn applyAgentHook(self: *PaneState, agent: Agent, status_name: []const u8, note: []const u8, now_ms: i64) bool {
        if (std.mem.eql(u8, status_name, "unblock")) {
            if (self.agent != agent or self.status != .blocked) return false;
            return self.applyAgentHook(agent, "working", "", now_ms);
        }
        const before = self.*;
        if (std.mem.eql(u8, status_name, "end")) {
            self.agent = .none;
            self.status = .none;
            self.from_hook = false;
            self.task_len = 0;
            self.agent_session_len = 0;
        } else {
            const status = std.meta.stringToEnum(Status, status_name) orelse return false;
            if (agent == .codex) self.agent_session_len = 0; // Only Claude sessions can resume in chat
            self.agent = agent;
            self.status = status;
            self.from_hook = true;
            // A new session (or /clear) starts idle, with nothing asked yet
            if (status == .idle) self.task_len = 0;
        }
        const n = @min(note.len, self.note.len);
        @memcpy(self.note[0..n], note[0..n]);
        self.note_len = if (self.status == .blocked) n else 0;
        // A repeated done is the same finish
        if (self.status != .done) {
            self.done_at = 0;
        } else if (before.status != .done) {
            self.done_at = now_ms;
        }
        return !std.meta.eql(before.agent, self.agent) or before.status != self.status or
            !std.mem.eql(u8, before.note[0..before.note_len], self.noteText()) or before.task_len != self.task_len or
            before.agent_session_len != self.agent_session_len;
    }

    /// Claude Code's title, when no hook reports: a spinner first means working, "✳"
    /// means waiting. True if anything changed.
    pub fn applyTitle(self: *PaneState, title: []const u8) bool {
        if (self.from_hook) return false;
        const status: ?Status = if (std.mem.startsWith(u8, title, "✳"))
            .idle
        else if (startsWithSpinner(title))
            .working
        else if (std.mem.eql(u8, self.fgName(), "codex") and codexThread(title).len > 0)
            .idle
        else
            null;
        const s = status orelse {
            if (self.agent == .none) return false;
            self.agent = .none;
            self.status = .none;
            self.done_at = 0;
            return true;
        };
        const agent: Agent = if (std.mem.eql(u8, self.fgName(), "codex")) .codex else .claude;
        if (self.agent == agent and self.status == s) return false;
        self.agent = agent;
        self.status = s;
        self.done_at = 0;
        return true;
    }

    /// One JSON line, for the .state file and the app. `rtach` is the master's version
    /// (`rtach upgrade` reads it).
    pub fn writeJson(self: *const PaneState, writer: *std.Io.Writer, title: []const u8, rtach: []const u8) !void {
        var jw: std.json.Stringify = .{ .writer = writer };
        try jw.beginObject();
        try jw.objectField("v");
        try jw.write(1);
        try jw.objectField("rtach");
        try jw.write(rtach);
        try jw.objectField("fg");
        try writeText(&jw, self.fgName());
        try jw.objectField("cwd");
        try writeText(&jw, self.cwdPath());
        try jw.objectField("title");
        try writeText(&jw, title);
        try jw.objectField("agent");
        try jw.write(@tagName(self.agent));
        try jw.objectField("state");
        try jw.write(@tagName(self.status));
        if (self.note_len > 0) {
            try jw.objectField("note");
            try writeText(&jw, self.noteText());
        }
        if (self.task_len > 0) {
            try jw.objectField("task");
            try writeText(&jw, self.taskText());
        }
        if (self.done_at != 0) {
            try jw.objectField("done_at");
            try jw.write(self.done_at);
        }
        if (self.agent_session_len > 0) {
            try jw.objectField("agent_session");
            try jw.write(self.agentSession());
        }
        // This master sends push notifications (2.18.0), so the app doesn't post its own
        try jw.objectField("pushes");
        try jw.write(true);
        try jw.endObject();
    }
};

/// Make `text` valid UTF-8 in place: a byte that doesn't start a whole, valid
/// character becomes '?'. Titles and paths are whatever bytes a program sent (a
/// title cut mid-character, a stray byte); written as they are, JSON writers emit
/// invalid UTF-8 as an array of numbers, and the app's decoder then rejected the
/// whole `ws list`, so none of the host's workspaces refreshed.
pub fn fixUtf8(text: []u8) []u8 {
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        const valid = n > 0 and i + n <= text.len and
            if (std.unicode.utf8Decode(text[i .. i + n])) |_| true else |_| false;
        if (valid) {
            i += n;
        } else {
            text[i] = '?';
            i += 1;
        }
    }
    return text;
}

/// Write `text` as a JSON string, made valid UTF-8 first (see fixUtf8)
fn writeText(jw: *std.json.Stringify, text: []const u8) !void {
    var buf: [4096]u8 = undefined;
    const n = @min(text.len, buf.len);
    @memcpy(buf[0..n], text[0..n]);
    try jw.write(fixUtf8(buf[0..n]));
}

/// The longest task kept (bytes)
pub const task_max = 120;

/// The longest agent conversation id kept (Claude Code's are UUIDs, 36)
pub const agent_session_max = 64;

/// A prompt as a task for a title: its first line with text, without the `[Image #1]` and
/// `[Pasted text #1 +20 lines]` placeholders Claude Code puts in, spaces collapsed,
/// cut to `task_max` bytes on a character boundary. Empty for a slash command
/// (`/clear`, `/compact`) or a message Claude Code sends in its own tags (a background
/// task finishing: `<task-notification>`), which aren't the user's task.
pub fn taskFromPrompt(prompt: []const u8, out: *[task_max]u8) []const u8 {
    var len: usize = 0;
    var pending_space = false;
    var i: usize = 0;
    var started = false;
    while (i < prompt.len) {
        const c = prompt[i];
        if (c == '[' and isPlaceholder(prompt[i + 1 ..])) {
            const close = std.mem.indexOfScalarPos(u8, prompt, i, ']') orelse prompt.len - 1;
            i = close + 1;
            pending_space = started;
            continue;
        }
        if (c == '\n' or c == '\r') {
            // The first line with text is the task
            if (started) break;
            i += 1;
            continue;
        }
        if (c == ' ' or c == '\t') {
            pending_space = started;
            i += 1;
            continue;
        }
        if (!started and c == '/') return out[0..0];
        if (!started and c == '<' and isAgentTag(prompt[i + 1 ..])) return out[0..0];
        // Whole characters only
        const char_len = std.unicode.utf8ByteSequenceLength(c) catch 1;
        const extra: usize = if (pending_space) 1 else 0;
        if (len + extra + char_len > out.len or i + char_len > prompt.len) break;
        if (pending_space) out[len] = ' ';
        len += extra;
        @memcpy(out[len .. len + char_len], prompt[i .. i + char_len]);
        len += char_len;
        i += char_len;
        started = true;
        pending_space = false;
    }
    return out[0..len];
}

fn isPlaceholder(rest: []const u8) bool {
    return std.mem.startsWith(u8, rest, "Image #") or std.mem.startsWith(u8, rest, "Pasted text");
}

/// The tags Claude Code wraps its own messages in, when they come in as a prompt
const agent_tags = [_][]const u8{
    "task-notification>",
    "command-name>",
    "command-message>",
    "local-command-stdout>",
    "local-command-caveat>",
    "bash-input>",
    "bash-stdout>",
    "system-reminder>",
};

fn isAgentTag(rest: []const u8) bool {
    for (agent_tags) |tag| {
        if (std.mem.startsWith(u8, rest, tag)) return true;
    }
    return false;
}

/// Codex's thread-id title item is a UUID, currently shortened to 29
/// characters plus "...". Only accept the first field after the spinner.
/// Never search the conversation name or prompt for something UUID-like.
pub fn codexThread(title: []const u8) []const u8 {
    const text = if (startsWithSpinner(title)) std.mem.trimStart(u8, title[3..], " ") else title;
    var fields = std.mem.splitSequence(u8, text, " | ");
    const first = fields.first();
    const id = if (first.len == 32 and std.mem.endsWith(u8, first, "...")) first[0..29] else if (first.len == 36) first else return "";
    for (id, 0..) |c, i| {
        switch (i) {
            8, 13, 18, 23 => if (c != '-') return "",
            else => if (!std.ascii.isHex(c)) return "",
        }
    }
    return id;
}

pub fn matchesCodexThread(title: []const u8, id: []const u8) bool {
    const key = codexThread(title);
    return key.len > 0 and id.len == 36 and codexThread(id).len == 36 and std.mem.startsWith(u8, id, key);
}

test "Codex thread title is a leading UUID or its displayed prefix" {
    const id = "01234567-89ab-7cde-8123-123456789abc";
    try testing.expect(matchesCodexThread("⠙ 01234567-89ab-7cde-8123-12345... | Fix tests | work", id));
    try testing.expect(matchesCodexThread(id, id));
    try testing.expect(!matchesCodexThread("another | " ++ id, id));
    try testing.expect(!matchesCodexThread("01234567...", id));
    try testing.expect(!matchesCodexThread("01234567-89ab-7cde-8123-12346...", id));
    try testing.expect(!matchesCodexThread(id, id ++ ";bad"));
}

/// Braille spinner (U+2800 block) or the half circles Claude Code also uses
fn startsWithSpinner(title: []const u8) bool {
    const view = std.unicode.Utf8View.init(title) catch return false;
    var it = view.iterator();
    const first = it.nextCodepoint() orelse return false;
    return (first >= 0x2800 and first <= 0x28FF) or (first >= 0x25D0 and first <= 0x25D3);
}

// MARK: Foreground process

extern "c" fn tcgetpgrp(fd: posix.fd_t) posix.pid_t;

pub const Foreground = struct { name: []const u8, cwd: []const u8 };

/// The foreground process of the terminal on `pty_master`: its name and directory
pub fn probe(pty_master: posix.fd_t, name_buf: []u8, cwd_buf: []u8) ?Foreground {
    const pgid = tcgetpgrp(pty_master);
    if (pgid <= 0) return null;
    var fg = switch (builtin.os.tag) {
        .macos => probeDarwin(pgid, name_buf, cwd_buf),
        .linux => probeLinux(pgid, name_buf, cwd_buf),
        else => null,
    } orelse return null;
    fg.name = programName(pgid, fg.name);
    return fg;
}

/// Claude Code's binary is named after its version (`~/.local/share/claude/versions/
/// 2.1.309`, what `claude` links to), so its process is "2.1.309": call it claude.
/// A script is named after itself on Linux, but on macOS it's its interpreter ("bash" for
/// /bin/sh): the app's chat launcher is called by its name there too, or the app takes its
/// pane for a shell and stops showing the chat.
fn programName(pid: posix.pid_t, name: []const u8) []const u8 {
    if (builtin.os.tag == .macos and isShell(name) and runsScript(pid, chat_launcher)) return chat_launcher;
    if (!looksLikeVersion(name)) return name;
    var buf: [4096]u8 = undefined;
    const path = exePath(pid, &buf) orelse return name;
    return if (std.mem.indexOf(u8, path, "/claude/versions/") != null) "claude" else name;
}

/// The app's chat launcher (`~/.clauntty/bin/clauntty-chat`, a sh script)
pub const chat_launcher = "clauntty-chat";

fn isShell(name: []const u8) bool {
    for ([_][]const u8{ "sh", "bash", "dash", "zsh" }) |shell| {
        if (std.mem.eql(u8, name, shell)) return true;
    }
    return false;
}

/// Whether the process is an interpreter running the script `script` (its argv[1]'s last
/// path component), from KERN_PROCARGS2: argc, the executable's path, padding, then argv
fn runsScript(pid: posix.pid_t, script: []const u8) bool {
    var buf: [4096]u8 align(4) = undefined;
    var size: usize = buf.len;
    var mib = [_]c_int{ 1, 49, pid }; // CTL_KERN, KERN_PROCARGS2
    if (std.c.sysctl(&mib, mib.len, &buf, &size, null, 0) != 0 or size < 4) return false;
    return argv1Is(buf[0..size], script);
}

fn argv1Is(args: []const u8, script: []const u8) bool {
    const argc = std.mem.readInt(i32, args[0..4], builtin.cpu.arch.endian());
    if (argc < 2) return false;
    var i: usize = 4;
    // The executable's path, then NULs up to argv[0]
    while (i < args.len and args[i] != 0) i += 1;
    while (i < args.len and args[i] == 0) i += 1;
    // argv[0]
    while (i < args.len and args[i] != 0) i += 1;
    i += 1;
    if (i >= args.len) return false;
    const end = std.mem.indexOfScalarPos(u8, args, i, 0) orelse args.len;
    const arg = args[i..end];
    const base = if (std.mem.lastIndexOfScalar(u8, arg, '/')) |slash| arg[slash + 1 ..] else arg;
    return std.mem.eql(u8, base, script);
}

test "argv1Is finds the script an interpreter runs" {
    const args = [_]u8{ 3, 0, 0, 0 } ++ "/bin/sh\x00\x00\x00/bin/sh\x00/Users/u/.clauntty/bin/clauntty-chat\x00--mode\x00".*;
    try testing.expect(argv1Is(&args, "clauntty-chat"));
    try testing.expect(!argv1Is(&args, "chat"));
    const shell = [_]u8{ 1, 0, 0, 0 } ++ "/bin/zsh\x00\x00-zsh\x00".*;
    try testing.expect(!argv1Is(&shell, "clauntty-chat"));
}

fn looksLikeVersion(name: []const u8) bool {
    if (name.len == 0 or !std.ascii.isDigit(name[0])) return false;
    for (name) |c| {
        if (!std.ascii.isDigit(c) and c != '.') return false;
    }
    return std.mem.indexOfScalar(u8, name, '.') != null;
}

/// The path of a process's executable
fn exePath(pid: posix.pid_t, buf: []u8) ?[]const u8 {
    switch (builtin.os.tag) {
        .macos => {
            const n = proc_pidpath(pid, buf.ptr, @intCast(buf.len));
            return if (n > 0) buf[0..@intCast(n)] else null;
        },
        .linux => {
            var path_buf: [64]u8 = undefined;
            const exe = std.fmt.bufPrintZ(&path_buf, "/proc/{d}/exe", .{pid}) catch return null;
            const n = std.c.readlink(exe, buf.ptr, buf.len);
            return if (n > 0) buf[0..@intCast(n)] else null;
        },
        else => return null,
    }
}

extern "c" fn proc_name(pid: c_int, buffer: [*]u8, size: u32) c_int;
extern "c" fn proc_pidpath(pid: c_int, buffer: [*]u8, size: u32) c_int;
extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: *anyopaque, size: c_int) c_int;

/// sys/proc_info.h: PROC_PIDVNODEPATHINFO gives a proc_vnodepathinfo, whose first
/// member is the cwd's vnode_info_path: a 152-byte vnode_info, then the path
const PROC_PIDVNODEPATHINFO = 9;
const vnode_info_size = 152;
const vnode_info_path_size = vnode_info_size + std.posix.PATH_MAX;

fn probeDarwin(pid: posix.pid_t, name_buf: []u8, cwd_buf: []u8) ?Foreground {
    const n = proc_name(pid, name_buf.ptr, @intCast(name_buf.len));
    if (n <= 0) return null;
    var info: [2 * vnode_info_path_size]u8 align(8) = undefined;
    const got = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, info.len);
    var cwd: []const u8 = "";
    if (got == info.len) {
        const path = info[vnode_info_size..vnode_info_path_size];
        const len = std.mem.indexOfScalar(u8, path, 0) orelse path.len;
        const m = @min(len, cwd_buf.len);
        @memcpy(cwd_buf[0..m], path[0..m]);
        cwd = cwd_buf[0..m];
    }
    return .{ .name = name_buf[0..@intCast(n)], .cwd = cwd };
}

fn probeLinux(pid: posix.pid_t, name_buf: []u8, cwd_buf: []u8) ?Foreground {
    var path_buf: [64]u8 = undefined;
    const comm_path = std.fmt.bufPrintZ(&path_buf, "/proc/{d}/comm", .{pid}) catch return null;
    const fd = std.c.open(comm_path, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    const n = std.c.read(fd, name_buf.ptr, name_buf.len);
    if (n <= 0) return null;
    const name = std.mem.trimEnd(u8, name_buf[0..@intCast(n)], "\n");
    const cwd_path = std.fmt.bufPrintZ(&path_buf, "/proc/{d}/cwd", .{pid}) catch return null;
    const len = std.c.readlink(cwd_path, cwd_buf.ptr, cwd_buf.len);
    return .{ .name = name, .cwd = if (len > 0) cwd_buf[0..@intCast(len)] else "" };
}

// MARK: Tests

const testing = std.testing;

test "a version for a name is claude once the pane is known to run Claude" {
    var s: PaneState = .{};
    _ = s.setForeground("2.1.305", "/tmp");
    try testing.expectEqualStrings("2.1.305", s.fgName());
    s.agent = .claude;
    try testing.expect(s.setForeground("2.1.305", "/tmp"));
    try testing.expectEqualStrings("claude", s.fgName());
    _ = s.setForeground("node", "/tmp");
    try testing.expectEqualStrings("node", s.fgName());
}

test "Codex spinner before and after probe, hooks take priority, exit clears state" {
    var s = PaneState{};
    _ = s.applyTitle("⠙ Working");
    _ = s.setForeground("codex", "/src");
    try testing.expectEqual(Agent.codex, s.agent);
    _ = s.applyTitle("Codex");
    _ = s.applyTitle("⠙ Working");
    try testing.expectEqual(Agent.codex, s.agent);
    try testing.expectEqualStrings("Codex", s.agentLabel("⠙ Working"));
    _ = s.setTask("fix tests");
    _ = s.applyAgentHook(.codex, "blocked", "approval", 0);
    try testing.expect(!s.applyTitle("⠙ Working"));
    try testing.expectEqual(Status.blocked, s.status);
    try testing.expectEqualStrings("fix tests", s.agentLabel("⠙ Working"));
    _ = s.setForeground("zsh", "/src");
    try testing.expectEqual(Agent.none, s.agent);
    try testing.expect(!s.from_hook);
    try testing.expectEqual(@as(usize, 0), s.task_len);
}

test "Antigravity's state, and its end when agy leaves the foreground" {
    var s = PaneState{};
    _ = s.setForeground("agy", "/src");
    try testing.expect(s.applyAgentHook(.antigravity, "working", "", 0));
    try testing.expectEqual(Agent.antigravity, s.agent);
    _ = s.setTask("fix the build");
    // An approval: blocked, then answered (the title command's "unblock")
    try testing.expect(s.applyAgentHook(.antigravity, "blocked", "", 0));
    try testing.expect(s.applyAgentHook(.antigravity, "unblock", "", 0));
    try testing.expectEqual(Status.working, s.status);
    // Not waiting: "unblock" does nothing
    try testing.expect(!s.applyAgentHook(.antigravity, "unblock", "", 0));
    try testing.expect(s.applyAgentHook(.antigravity, "done", "", 10));
    try testing.expectEqualStrings("fix the build", s.agentLabel("Antigravity"));
    // Running something of its own doesn't change the foreground; the shell back does
    try testing.expect(!s.setForeground("agy", "/src"));
    try testing.expect(s.setForeground("zsh", "/src"));
    try testing.expectEqual(Agent.none, s.agent);
    try testing.expectEqual(Status.none, s.status);
    try testing.expectEqual(@as(usize, 0), s.task_len);
}

test "Antigravity with no task is called Antigravity" {
    var s = PaneState{};
    _ = s.applyAgentHook(.antigravity, "idle", "", 0);
    try testing.expectEqualStrings("Antigravity", s.agentLabel("Antigravity"));
}

test "a version for a name is Claude Code's binary, maybe" {
    try testing.expect(looksLikeVersion("2.1.309"));
    try testing.expect(!looksLikeVersion("claude"));
    try testing.expect(!looksLikeVersion("node"));
    try testing.expect(!looksLikeVersion("2to3"));
    try testing.expect(!looksLikeVersion(""));
}

test "hooks set the status; the title only counts without them" {
    var s: PaneState = .{};
    try testing.expect(s.applyTitle("⠋ Fixing the login redirect"));
    try testing.expectEqual(Status.working, s.status);
    try testing.expect(s.applyTitle("✳ Fixing the login redirect"));
    try testing.expectEqual(Status.idle, s.status);

    try testing.expect(s.applyHook("blocked", "Claude needs your permission to use Bash", 0));
    try testing.expectEqual(Status.blocked, s.status);
    try testing.expectEqualStrings("Claude needs your permission to use Bash", s.noteText());
    try testing.expect(!s.applyTitle("⠋ Fixing"));
    try testing.expectEqual(Status.blocked, s.status);

    try testing.expect(s.applyHook("done", "", 0));
    try testing.expectEqual(@as(usize, 0), s.note_len);
    try testing.expect(!s.applyHook("done", "", 0));
    try testing.expect(s.applyHook("end", "", 0));
    try testing.expectEqual(Agent.none, s.agent);
}

test "the task is the last prompt; a new session clears it" {
    var s: PaneState = .{};
    _ = s.applyHook("working", "", 0);
    try testing.expect(s.setTask("Fix the login redirect"));
    try testing.expect(!s.setTask("Fix the login redirect"));
    _ = s.applyHook("done", "", 0);
    try testing.expectEqualStrings("Fix the login redirect", s.taskText());
    try testing.expect(s.applyHook("idle", "", 0));
    try testing.expectEqual(@as(usize, 0), s.task_len);
}

test "done_at is when the agent finished, kept while it stays done" {
    var s: PaneState = .{};
    _ = s.applyHook("working", "", 100);
    try testing.expectEqual(@as(i64, 0), s.done_at);
    _ = s.applyHook("done", "", 200);
    try testing.expectEqual(@as(i64, 200), s.done_at);
    try testing.expect(!s.applyHook("done", "", 300));
    try testing.expectEqual(@as(i64, 200), s.done_at);
    _ = s.applyHook("working", "", 400);
    try testing.expectEqual(@as(i64, 0), s.done_at);
    _ = s.applyHook("done", "", 500);
    try testing.expectEqual(@as(i64, 500), s.done_at);

    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.writeJson(&w, "✳ Fix it", "2.33.0");
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"done_at\":500") != null);

    // Back after an upgrade
    var r: PaneState = .{};
    r.restore("zsh", "/src", "claude", "done", "", "", true, 500, "");
    try testing.expectEqual(@as(i64, 500), r.done_at);
    r.restore("zsh", "/src", "claude", "working", "", "", true, 500, "");
    try testing.expectEqual(@as(i64, 0), r.done_at);

    _ = s.applyHook("end", "", 600);
    try testing.expectEqual(@as(i64, 0), s.done_at);
}

test "the agent's conversation: kept from its hooks, gone when it exits, back after an upgrade" {
    var s: PaneState = .{};
    _ = s.applyHook("idle", "", 0);
    try testing.expect(s.setAgentSession("7d3f2a9e-5b1c-4e8a-9f60-2c4d8e1b7a35"));
    try testing.expect(!s.setAgentSession("7d3f2a9e-5b1c-4e8a-9f60-2c4d8e1b7a35"));
    // Not an id: it goes into a command the app types
    try testing.expect(!s.setAgentSession("x; rm -rf ~"));
    try testing.expectEqualStrings("7d3f2a9e-5b1c-4e8a-9f60-2c4d8e1b7a35", s.agentSession());

    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.writeJson(&w, "", "2.40.0");
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"agent_session\":\"7d3f2a9e-5b1c-4e8a-9f60-2c4d8e1b7a35\"") != null);

    var r: PaneState = .{};
    r.restore("claude", "/src", "claude", "idle", "", "", true, 0, s.agentSession());
    try testing.expectEqualStrings(s.agentSession(), r.agentSession());

    try testing.expect(s.applyHook("end", "", 0));
    try testing.expectEqual(@as(usize, 0), s.agent_session_len);
}

test "prompts as tasks" {
    var buf: [task_max]u8 = undefined;
    try testing.expectEqualStrings("shouldnt it exist with a terminal pane?", taskFromPrompt("[Image #30] shouldnt it exist with a terminal pane?", &buf));
    try testing.expectEqualStrings("fix this", taskFromPrompt("\n  fix   this\nand more lines", &buf));
    try testing.expectEqualStrings("see and this", taskFromPrompt("see [Pasted text #1 +20 lines] and this", &buf));
    try testing.expectEqualStrings("", taskFromPrompt("/compact keep the plan", &buf));
    try testing.expectEqualStrings("", taskFromPrompt("[Image #1]", &buf));
    // A background task finishing isn't a prompt; a tag the user typed is
    try testing.expectEqualStrings("", taskFromPrompt("<task-notification>\n<task-id>b1</task-id>\n<status>completed</status>\n</task-notification>", &buf));
    try testing.expectEqualStrings("<div> is broken", taskFromPrompt("<div> is broken", &buf));
    // Cut on a character boundary
    const long = "é" ** 100;
    const cut = taskFromPrompt(long, &buf);
    try testing.expectEqual(@as(usize, task_max), cut.len);
    try testing.expect(std.unicode.utf8ValidateSlice(cut));
}

test "a plain title clears a title-detected agent" {
    var s: PaneState = .{};
    _ = s.applyTitle("✳ Claude Code");
    try testing.expect(s.applyTitle("~/src"));
    try testing.expectEqual(Agent.none, s.agent);
}

test "agent label" {
    var p: PaneState = .{};
    try std.testing.expectEqualStrings("Claude", p.agentLabel("✳ Claude Code"));
    _ = p.setTask("fix the build");
    try std.testing.expectEqualStrings("fix the build", p.agentLabel("✳ Claude Code"));
    try std.testing.expectEqualStrings("fix the build", p.agentLabel("zsh"));
    try std.testing.expectEqualStrings("Refactor login", p.agentLabel("⠂ Refactor login"));
}

test "json line" {
    var s: PaneState = .{};
    _ = s.setForeground("zsh", "/src/app");
    _ = s.applyHook("blocked", "needs \"you\"", 0);
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.writeJson(&w, "✳ Fix it", "2.19.0");
    try testing.expectEqualStrings(
        \\{"v":1,"rtach":"2.19.0","fg":"zsh","cwd":"/src/app","title":"✳ Fix it","agent":"claude","state":"blocked","note":"needs \"you\"","pushes":true}
    , w.buffered());
}

test "probe finds this test's foreground process" {
    // Needs a terminal; skipped when tests run without one
    if (std.c.isatty(0) != 1) return error.SkipZigTest;
    var name: [64]u8 = undefined;
    var cwd: [1024]u8 = undefined;
    const got = probe(0, &name, &cwd) orelse return error.SkipZigTest;
    try testing.expect(got.name.len > 0);
}

test "invalid UTF-8 becomes '?', valid text stays" {
    var cut = "\xe2\xa0 working".*;
    try testing.expectEqualStrings("?? working", fixUtf8(&cut));
    var ok = "\xe2\x9c\xb3 Fix it caf\xc3\xa9".*;
    try testing.expectEqualStrings("\xe2\x9c\xb3 Fix it caf\xc3\xa9", fixUtf8(&ok));
    var end = "tail \xf0\x9f".*;
    try testing.expectEqualStrings("tail ??", fixUtf8(&end));
    var stray = "a\xffb\xc0\xafc".*;
    try testing.expectEqualStrings("a?b??c", fixUtf8(&stray));
}

test "state JSON has strings for invalid titles" {
    var s: PaneState = .{};
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try s.writeJson(&w, "\xe2\xa0 working", "2.32.4");
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"title\":\"?? working\"") != null);
}

test "runsScript on a live process" {
    if (builtin.os.tag != .macos) return;
    try testing.expect(!runsScript(std.c.getpid(), "clauntty-chat"));
    // RTACH_TEST_CHAT_PID: a running chat launcher (by hand: start one, pass its pid)
    const pid_text = std.c.getenv("RTACH_TEST_CHAT_PID") orelse return;
    const pid = try std.fmt.parseInt(posix.pid_t, std.mem.span(pid_text), 10);
    var name_buf: [256]u8 = undefined;
    var cwd_buf: [1024]u8 = undefined;
    const fg = probeDarwin(pid, &name_buf, &cwd_buf) orelse return error.NoProcess;
    try testing.expectEqualStrings("clauntty-chat", programName(pid, fg.name));
}

const std = @import("std");
const testing = std.testing;

/// Removes terminal queries from PTY output before it is stored for replay.
///
/// Stored output is only ever replayed (attach, resume flush, redraw), so any query
/// in it (cursor position, device attributes, mode or color reports) is stale. A
/// client's terminal would answer it anyway and the answer lands in the program's
/// input: Codex showed "[6;1R[7;1R" in its prompt after a reconnect.
///
/// Streaming: a sequence split across reads is held until it completes. Queries
/// are short, so a sequence longer than `max_pending` is passed through untouched.
pub const QueryFilter = struct {
    pub const max_pending = 64;

    state: State = .ground,
    kind: Kind = .csi,
    pending: [max_pending]u8 = undefined,
    pending_len: usize = 0,

    const State = enum { ground, esc, seq, seq_esc, passthrough, passthrough_esc };
    const Kind = enum { csi, osc, dcs };

    const ESC = 0x1b;
    const BEL = 0x07;

    /// Filter `input` into `out` and return the filtered bytes.
    /// `out` must hold at least `input.len + max_pending` bytes.
    pub fn process(self: *QueryFilter, input: []const u8, out: []u8) []u8 {
        std.debug.assert(out.len >= input.len + max_pending);
        var n: usize = 0;
        for (input) |b| self.step(b, out, &n);
        return out[0..n];
    }

    fn step(self: *QueryFilter, b: u8, out: []u8, n: *usize) void {
        switch (self.state) {
            .ground => {
                if (b == ESC) {
                    self.start(b);
                } else {
                    emit(out, n, b);
                }
            },
            .esc => {
                const kind: ?Kind = switch (b) {
                    '[' => .csi,
                    ']' => .osc,
                    'P' => .dcs,
                    else => null,
                };
                if (kind) |k| {
                    self.kind = k;
                    self.hold(b);
                    self.state = .seq;
                } else {
                    // Not a sequence we filter: pass ESC through and reprocess b
                    self.flush(out, n);
                    self.step(b, out, n);
                }
            },
            .seq => switch (self.kind) {
                .csi => {
                    if (b == ESC or b == 0x18 or b == 0x1a) {
                        // Aborted by ESC/CAN/SUB
                        self.flush(out, n);
                        self.step(b, out, n);
                    } else if (b >= 0x40 and b <= 0x7e) {
                        self.hold(b);
                        self.finish(out, n);
                    } else {
                        self.holdOrPassthrough(b, out, n);
                    }
                },
                .osc, .dcs => {
                    if (b == BEL and self.kind == .osc) {
                        self.hold(b);
                        self.finish(out, n);
                    } else if (b == ESC) {
                        self.holdOrPassthrough(b, out, n);
                        if (self.state == .seq) self.state = .seq_esc;
                    } else {
                        self.holdOrPassthrough(b, out, n);
                    }
                },
            },
            .seq_esc => {
                if (b == '\\') {
                    self.hold(b);
                    self.finish(out, n);
                } else {
                    // ESC ended the string and starts something new: keep the string,
                    // then reprocess from that ESC
                    self.pending_len -= 1;
                    self.flush(out, n);
                    self.start(ESC);
                    self.step(b, out, n);
                }
            },
            .passthrough => {
                if (self.kind != .csi and b == ESC) {
                    // Keep the ESC until we know whether it starts another
                    // sequence, even when the next byte is in another read.
                    self.state = .passthrough_esc;
                    return;
                }
                emit(out, n, b);
                switch (self.kind) {
                    .csi => if (b >= 0x40 and b <= 0x7e) {
                        self.state = .ground;
                    },
                    .osc, .dcs => if (b == BEL and self.kind == .osc) {
                        self.state = .ground;
                    },
                }
            },
            .passthrough_esc => {
                if (b == '\\') {
                    emit(out, n, ESC);
                    emit(out, n, b);
                    self.state = .ground;
                } else {
                    self.start(ESC);
                    self.step(b, out, n);
                }
            },
        }
    }

    fn emit(out: []u8, n: *usize, b: u8) void {
        out[n.*] = b;
        n.* += 1;
    }

    fn start(self: *QueryFilter, b: u8) void {
        self.pending[0] = b;
        self.pending_len = 1;
        self.state = .esc;
    }

    fn hold(self: *QueryFilter, b: u8) void {
        self.pending[self.pending_len] = b;
        self.pending_len += 1;
    }

    fn holdOrPassthrough(self: *QueryFilter, b: u8, out: []u8, n: *usize) void {
        // Reserve the last byte for the terminator appended by finish's caller.
        if (self.pending_len < max_pending - 1) {
            self.hold(b);
            return;
        }
        // Too long to be a query: emit what we held and stream the rest
        self.flush(out, n);
        self.state = .passthrough;
        self.step(b, out, n);
    }

    fn flush(self: *QueryFilter, out: []u8, n: *usize) void {
        @memcpy(out[n.*..][0..self.pending_len], self.pending[0..self.pending_len]);
        n.* += self.pending_len;
        self.pending_len = 0;
        self.state = .ground;
    }

    fn finish(self: *QueryFilter, out: []u8, n: *usize) void {
        if (isQuery(self.kind, self.pending[0..self.pending_len])) {
            self.pending_len = 0;
            self.state = .ground;
        } else if (self.kind == .csi and setsReplyingMode(self.pending[0..self.pending_len])) {
            emitWithoutReplyingModes(self.pending[0..self.pending_len], out, n);
            self.pending_len = 0;
            self.state = .ground;
        } else {
            self.flush(out, n);
        }
    }

    /// Whether a complete sequence (starting with ESC) asks the terminal to reply
    fn isQuery(kind: Kind, seq: []const u8) bool {
        switch (kind) {
            .csi => {
                const body = seq[2..];
                const final = body[body.len - 1];
                const params = body[0 .. body.len - 1];
                const prefix: u8 = if (params.len > 0 and std.mem.indexOfScalar(u8, "?<=>", params[0]) != null) params[0] else 0;
                var has_dollar = false;
                var has_intermediate = false;
                for (params) |c| {
                    if (c >= 0x20 and c <= 0x2f) has_intermediate = true;
                    if (c == '$') has_dollar = true;
                }
                return switch (final) {
                    'n' => true, // DSR: cursor position, status
                    'c' => !has_intermediate, // DA1/DA2/DA3
                    'p' => has_dollar, // DECRQM
                    'u' => prefix == '?', // kitty keyboard flags
                    'q' => prefix == '>', // XTVERSION
                    't' => prefix == 0 and isReportingWindowOp(params),
                    else => false,
                };
            },
            .osc => {
                // OSC 4/10/11/12/52... with "?" asks for the current value
                const end: usize = if (seq[seq.len - 1] == BEL) seq.len - 1 else seq.len - 2;
                const payload = seq[2..end];
                return payload.len > 0 and payload[payload.len - 1] == '?';
            },
            .dcs => {
                const payload = seq[2..];
                return std.mem.startsWith(u8, payload, "$q") or // DECRQSS
                    std.mem.startsWith(u8, payload, "+q"); // XTGETTCAP
            },
        }
    }

    /// DEC modes Ghostty answers the moment they're set: 2048 (in-band size reports,
    /// `ESC [ 48 ; rows ; cols ; height ; width t`) and 2033 (visibility reports). A
    /// replay that sets one gets an answer typed into whatever runs now: after lazygit
    /// had exited, a reattach left "8;53;79;1802;1264t" at the shell's prompt. A program
    /// still running learns the size from the SIGWINCH an attach sends.
    const replying_modes = [_][]const u8{ "2048", "2033" };

    /// `ESC [ ? Pm h` setting one of `replying_modes`
    fn setsReplyingMode(seq: []const u8) bool {
        if (seq.len < 5 or seq[2] != '?' or seq[seq.len - 1] != 'h') return false;
        var it = std.mem.splitScalar(u8, seq[3 .. seq.len - 1], ';');
        while (it.next()) |p| if (isReplyingMode(p)) return true;
        return false;
    }

    fn isReplyingMode(param: []const u8) bool {
        for (replying_modes) |m| if (std.mem.eql(u8, param, m)) return true;
        return false;
    }

    /// The set without the replying modes (`ESC [ ? 1049 ; 2048 h` keeps 1049), or
    /// nothing if those were all it set
    fn emitWithoutReplyingModes(seq: []const u8, out: []u8, n: *usize) void {
        const begin = n.*;
        var it = std.mem.splitScalar(u8, seq[3 .. seq.len - 1], ';');
        var kept: usize = 0;
        while (it.next()) |p| {
            if (isReplyingMode(p)) continue;
            for (if (kept == 0) "\x1b[?" else ";") |b| emit(out, n, b);
            for (p) |b| emit(out, n, b);
            kept += 1;
        }
        if (kept > 0) emit(out, n, 'h') else n.* = begin;
    }

    /// XTWINOPS that report state (sizes, position, title)
    fn isReportingWindowOp(params: []const u8) bool {
        const end = std.mem.indexOfScalar(u8, params, ';') orelse params.len;
        const op = std.fmt.parseInt(u16, params[0..end], 10) catch return false;
        return switch (op) {
            11, 13, 14, 15, 16, 18, 19, 20, 21 => true,
            else => false,
        };
    }
};

/// Whether `input` (a client's input) is only its terminal answering: replies to the
/// queries above (cursor position, device attributes, modes, kitty flags, window
/// reports, OSC colors, DCS), and focus in/out. The master doesn't count these as the
/// client using the pane: two terminals showing a program that asks something after
/// each redraw handed its size back and forth, every answer taking it. Anything else,
/// including keys, mouse reports or a sequence cut short, counts.
pub fn onlyReplies(input: []const u8) bool {
    return onlyRepliesFocus(input, true);
}

/// Whether `input` is only answers to queries: `onlyReplies` without focus in/out,
/// which is the device's own news rather than an answer every terminal sends
pub fn onlyAnswers(input: []const u8) bool {
    return onlyRepliesFocus(input, false);
}

fn onlyRepliesFocus(input: []const u8, focus: bool) bool {
    const ESC = 0x1b;
    if (input.len == 0) return false;
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] != ESC or i + 1 >= input.len) return false;
        switch (input[i + 1]) {
            '[' => {
                var j = i + 2;
                while (j < input.len and input[j] >= 0x20 and input[j] <= 0x3f) j += 1;
                if (j >= input.len or input[j] < 0x40 or input[j] > 0x7e) return false;
                const params = input[i + 2 .. j];
                const prefix: u8 = if (params.len > 0 and std.mem.indexOfScalar(u8, "?<=>", params[0]) != null) params[0] else 0;
                const reply = switch (input[j]) {
                    'R' => prefix == 0 or prefix == '?', // cursor position
                    'c' => prefix == '?' or prefix == '>' or prefix == '=', // device attributes
                    'n' => prefix == 0 or prefix == '?', // status
                    'y' => std.mem.indexOfScalar(u8, params, '$') != null, // DECRPM
                    'u' => prefix == '?', // kitty keyboard flags
                    't' => prefix == 0 and params.len > 0, // window reports
                    'I', 'O' => focus and params.len == 0, // focus in/out
                    else => false,
                };
                if (!reply) return false;
                i = j + 1;
            },
            // OSC (colors), DCS (DECRQSS, XTGETTCAP, XTVERSION), APC: to BEL or ST
            ']', 'P', '_' => {
                var j = i + 2;
                while (true) : (j += 1) {
                    if (j >= input.len) return false;
                    if (input[j] == 0x07 and input[i + 1] == ']') break;
                    if (input[j] == ESC) {
                        if (j + 1 >= input.len or input[j + 1] != '\\') return false;
                        j += 1;
                        break;
                    }
                }
                i = j + 1;
            },
            else => return false,
        }
    }
    return true;
}

test "terminal replies don't count as using the pane" {
    try testing.expect(onlyReplies("\x1b[12;5R"));
    try testing.expect(onlyReplies("\x1b[?62;22c\x1b[>1;10;0c"));
    try testing.expect(onlyReplies("\x1b[0n\x1b[?2026;2$y\x1b[?5u\x1b[8;48;145t"));
    try testing.expect(onlyReplies("\x1b[I"));
    try testing.expect(onlyReplies("\x1b[O\x1b]11;rgb:2828/2c2c/3434\x07"));
    try testing.expect(onlyReplies("\x1b]10;rgb:ffff/ffff/ffff\x1b\\\x1bP>|ghostty 1.2\x1b\\"));
}

test "answers leave out focus in/out" {
    try testing.expect(onlyAnswers("\x1b[12;5R"));
    try testing.expect(onlyAnswers("\x1b[?62;22c\x1b]11;rgb:2828/2c2c/3434\x07"));
    try testing.expect(!onlyAnswers("\x1b[I"));
    try testing.expect(!onlyAnswers("\x1b[12;5R\x1b[O"));
    try testing.expect(!onlyAnswers("x"));
}

test "keys, mouse and text count as using the pane" {
    try testing.expect(!onlyReplies(""));
    try testing.expect(!onlyReplies("x"));
    try testing.expect(!onlyReplies("\x1b[12;5Rx"));
    try testing.expect(!onlyReplies("\x1b[A"));
    try testing.expect(!onlyReplies("\x1b[13;2u"));
    try testing.expect(!onlyReplies("\x1b[27;2;13~"));
    try testing.expect(!onlyReplies("\x1b[<0;10;5M"));
    try testing.expect(!onlyReplies("\x1b"));
    try testing.expect(!onlyReplies("\x1b[12;5"));
    try testing.expect(!onlyReplies("\x1b]11;rgb:0/0/0"));
}

fn filterAll(input: []const u8, buf: []u8) []u8 {
    var f: QueryFilter = .{};
    return f.process(input, buf);
}

test "drops cursor position and device attribute queries" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("ab", filterAll("a\x1b[6nb", &buf));
    try testing.expectEqualStrings("ab", filterAll("a\x1b[?6nb", &buf));
    try testing.expectEqualStrings("", filterAll("\x1b[c\x1b[>c\x1b[0c", &buf));
    try testing.expectEqualStrings("", filterAll("\x1b[?2026$p\x1b[?u\x1b[>q\x1b[18t", &buf));
}

test "drops OSC color queries and DCS requests" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("x", filterAll("\x1b]11;?\x07x", &buf));
    try testing.expectEqualStrings("x", filterAll("\x1b]10;?\x1b\\x", &buf));
    try testing.expectEqualStrings("x", filterAll("\x1bP$qm\x1b\\x", &buf));
    try testing.expectEqualStrings("x", filterAll("\x1bP+q544e\x1b\\x", &buf));
}

test "keeps ordinary sequences" {
    var buf: [256]u8 = undefined;
    const keep = "\x1b[1;31mred\x1b[0m\x1b[2J\x1b[?1049h\x1b[?25l\x1b]0;title\x07\x1b[2 q\x1b[>1u\x1b[22;0t\x1b(B\x1b7";
    try testing.expectEqualStrings(keep, filterAll(keep, &buf));
}

test "drops setting the modes Ghostty answers at once" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("ab", filterAll("a\x1b[?2048hb", &buf));
    try testing.expectEqualStrings("ab", filterAll("a\x1b[?2033hb", &buf));
    try testing.expectEqualStrings("\x1b[?1049h", filterAll("\x1b[?1049;2048h", &buf));
    try testing.expectEqualStrings("\x1b[?1049;25h", filterAll("\x1b[?2048;1049;2033;25h", &buf));
    // Resetting them, and modes that only look alike, stay
    const keep = "\x1b[?2048l\x1b[?20480h\x1b[?204h\x1b[2048h\x1b[?2031h";
    try testing.expectEqualStrings(keep, filterAll(keep, &buf));
}

test "handles sequences split across reads" {
    var f: QueryFilter = .{};
    var buf: [128]u8 = undefined;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for ([_][]const u8{ "a\x1b", "[", "6", "nb\x1b[3", "1mc\x1b]11", ";?", "\x1b", "\\d" }) |part| {
        try out.appendSlice(testing.allocator, f.process(part, &buf));
    }
    try testing.expectEqualStrings("ab\x1b[31mcd", out.items);
}

test "a terminal title filling the pending buffer leaves room for BEL or ST" {
    var buf: [256]u8 = undefined;
    const title = "\x1b]0;" ++ "t" ** 60;
    try testing.expectEqualStrings(title ++ "\x07", filterAll(title ++ "\x07", &buf));
    try testing.expectEqualStrings(title ++ "\x1b\\", filterAll(title ++ "\x1b\\", &buf));
    var f: QueryFilter = .{};
    try testing.expectEqualStrings(title, f.process(title ++ "\x1b", &buf));
    try testing.expectEqualStrings("ok", f.process("[6nok", &buf));
}

test "passes long strings through untouched" {
    var buf: [512]u8 = undefined;
    const long = "\x1b]52;c;" ++ "QUJD" ** 40 ++ "\x07after";
    try testing.expectEqualStrings(long, filterAll(long, &buf));
    const long_st = "\x1b]0;" ++ "t" ** 100 ++ "\x1b\\after\x1b[6n";
    try testing.expectEqualStrings("\x1b]0;" ++ "t" ** 100 ++ "\x1b\\after", filterAll(long_st, &buf));
}

test "ESC inside a string starts a new sequence" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("\x1b]0;t\x1b[1mx", filterAll("\x1b]0;t\x1b[1mx", &buf));
    try testing.expectEqualStrings("\x1b]0;tx", filterAll("\x1b]0;t\x1b[6nx", &buf));
}

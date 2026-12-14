//! Image inbox: ~/.clauntty/inbox/<id> holds the path of an image `clauntty show`
//! sent to the phone, and on a second line the pane that sent it (none outside rtach).
//!
//! The live `image;<id>;<path>` command can be lost while Clauntty is in the
//! background (no client attached, or a dead connection rtach hasn't noticed). The app
//! deletes an entry once it has shown the image and checks the inbox whenever it
//! connects, so an image waits on the machine until a phone picks it up.
//!
//! The entry names a copy of the file, in ~/.clauntty/shown/<id>/<name>, not the file
//! itself (2.44.0). The app reads it over SSH exec, and on a Mac a login over SSH can't
//! read ~/Desktop, ~/Documents or ~/Downloads (privacy protection) unless Remote Login
//! has full disk access, while the pane that ran `clauntty show` usually can. The app
//! deletes the copy with the entry; `prune` drops copies left behind.

const std = @import("std");
const builtin = @import("builtin");

/// Entries older than this are dropped by the CLI and skipped by the app
pub const max_age_ms: i64 = 6 * std.time.ms_per_hour;

/// Inbox directory for a home directory
pub fn dirPath(home: []const u8, buf: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/.clauntty/inbox", .{home}) catch null;
}

/// Directory of the copies `show` sends, for a home directory
pub fn copiesPath(home: []const u8, buf: []u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}/.clauntty/shown", .{home}) catch null;
}

extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: u32) c_int;

/// Copy `src` to `<copies>/<id>/<its name>` and return the copy's path, in `out`. On a
/// Mac it's a clone: instant, and no space taken until the original changes.
pub fn copy(io: std.Io, copies: []const u8, id: []const u8, src: []const u8, out: []u8) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, "{s}/{s}", .{ copies, id });
    try cwd.createDirPath(io, dir);
    errdefer cwd.deleteTree(io, dir) catch {};
    const dest = try std.fmt.bufPrint(out, "{s}/{s}", .{ dir, std.fs.path.basename(src) });

    if (comptime builtin.os.tag.isDarwin()) {
        var src_z: [std.fs.max_path_bytes + 1]u8 = undefined;
        var dest_z: [std.fs.max_path_bytes + 1]u8 = undefined;
        if (src.len < src_z.len and dest.len < dest_z.len) {
            @memcpy(src_z[0..src.len], src);
            src_z[src.len] = 0;
            @memcpy(dest_z[0..dest.len], dest);
            dest_z[dest.len] = 0;
            // Fails across volumes, or on a file system without clones: copy instead
            if (clonefile(src_z[0..src.len :0], dest_z[0..dest.len :0], 0) == 0) return dest;
        }
    }
    try cwd.copyFile(src, cwd, dest, io, .{});
    return dest;
}

/// Entry ID: `<unix ms>-<pid>-<index>`. Sorts by time and has no `;` or `/`.
pub fn makeId(buf: []u8, now_ms: i64, pid: i32, index: usize) []const u8 {
    return std.fmt.bufPrint(buf, "{d}-{d}-{d}", .{ now_ms, pid, index }) catch unreachable;
}

/// Creation time from an ID, or null if the name isn't one
pub fn idTime(id: []const u8) ?i64 {
    const end = std.mem.indexOfScalar(u8, id, '-') orelse return null;
    return std.fmt.parseInt(i64, id[0..end], 10) catch null;
}

/// Add an entry. Written to a hidden temp file and renamed so the app never reads a
/// partial path.
pub fn add(io: std.Io, dir: []const u8, id: []const u8, image_path: []const u8, pane: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);

    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&tmp_buf, "{s}/.{s}.tmp", .{ dir, id });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const entry_path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, id });

    var data_buf: [std.fs.max_path_bytes + 128]u8 = undefined;
    const data = if (pane.len == 0) image_path else try std.fmt.bufPrint(&data_buf, "{s}\n{s}", .{ image_path, pane });
    try cwd.writeFile(io, .{ .sub_path = tmp_path, .data = data, .flags = .{ .permissions = .fromMode(0o600) } });
    cwd.rename(tmp_path, cwd, entry_path, io) catch |err| {
        cwd.deleteFile(io, tmp_path) catch {};
        return err;
    };
}

/// Delete entries older than `max_age_ms`
pub fn prune(io: std.Io, dir_path: []const u8, now_ms: i64) void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    // Collect first: deleting while iterating can skip entries
    var stale_buf: [64][64]u8 = undefined;
    var stale_lens: [64]usize = undefined;
    var stale_count: usize = 0;

    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.kind != .file or entry.name.len == 0 or entry.name[0] == '.') continue;
        const created = idTime(entry.name) orelse continue;
        if (now_ms - created <= max_age_ms) continue;
        if (entry.name.len > stale_buf[0].len or stale_count == stale_buf.len) continue;
        @memcpy(stale_buf[stale_count][0..entry.name.len], entry.name);
        stale_lens[stale_count] = entry.name.len;
        stale_count += 1;
    }

    for (0..stale_count) |i| dir.deleteFile(io, stale_buf[i][0..stale_lens[i]]) catch {};
}

/// Delete copies older than `max_age_ms`: the app deletes a copy with its entry, so
/// these are ones it never showed, or an older app's
pub fn pruneCopies(io: std.Io, dir_path: []const u8, now_ms: i64) void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var stale_buf: [64][64]u8 = undefined;
    var stale_lens: [64]usize = undefined;
    var stale_count: usize = 0;

    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const created = idTime(entry.name) orelse continue;
        if (now_ms - created <= max_age_ms) continue;
        if (entry.name.len > stale_buf[0].len or stale_count == stale_buf.len) continue;
        @memcpy(stale_buf[stale_count][0..entry.name.len], entry.name);
        stale_lens[stale_count] = entry.name.len;
        stale_count += 1;
    }

    for (0..stale_count) |i| dir.deleteTree(io, stale_buf[i][0..stale_lens[i]]) catch {};
}

const testing = std.testing;

test "makeId and idTime" {
    var buf: [64]u8 = undefined;
    const id = makeId(&buf, 1760000000123, 4242, 1);
    try testing.expectEqualStrings("1760000000123-4242-1", id);
    try testing.expectEqual(@as(?i64, 1760000000123), idTime(id));
    try testing.expectEqual(@as(?i64, null), idTime("notes.txt"));
    try testing.expectEqual(@as(?i64, null), idTime("abc-1"));
}

test "add writes the path; prune drops old entries" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    var inbox_buf: [std.fs.max_path_bytes]u8 = undefined;
    const inbox = try std.fmt.bufPrint(&inbox_buf, "{s}/inbox", .{base});

    const now: i64 = 1760000000000;
    try add(io, inbox, "1760000000000-1-0", "/tmp/new.png", "");
    try add(io, inbox, "1750000000000-1-0", "/tmp/old.png", "");
    try add(io, inbox, "1760000000001-1-0", "/tmp/pane.png", "5E55A000-0000-4000-8000-000000000001");

    var buf: [64]u8 = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fresh = try std.fmt.bufPrint(&path_buf, "{s}/1760000000000-1-0", .{inbox});
    try testing.expectEqualStrings("/tmp/new.png", try std.Io.Dir.cwd().readFile(io, fresh, &buf));
    var pane_buf: [128]u8 = undefined;
    var pane_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const with_pane = try std.fmt.bufPrint(&pane_path_buf, "{s}/1760000000001-1-0", .{inbox});
    try testing.expectEqualStrings("/tmp/pane.png\n5E55A000-0000-4000-8000-000000000001", try std.Io.Dir.cwd().readFile(io, with_pane, &pane_buf));

    prune(io, inbox, now);

    try testing.expectEqualStrings("/tmp/new.png", try std.Io.Dir.cwd().readFile(io, fresh, &buf));
    const old = try std.fmt.bufPrint(&path_buf, "{s}/1750000000000-1-0", .{inbox});
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().readFile(io, old, &buf));
}

test "copy keeps the name; pruneCopies drops old copies" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    const cwd = std.Io.Dir.cwd();

    var src_buf: [std.fs.max_path_bytes]u8 = undefined;
    const src = try std.fmt.bufPrint(&src_buf, "{s}/Q3 budget's.mp4", .{base});
    try cwd.writeFile(io, .{ .sub_path = src, .data = "video bytes" });
    var copies_buf: [std.fs.max_path_bytes]u8 = undefined;
    const copies = try std.fmt.bufPrint(&copies_buf, "{s}/shown", .{base});

    var new_buf: [std.fs.max_path_bytes]u8 = undefined;
    const fresh = try copy(io, copies, "1760000000000-1-0", src, &new_buf);
    var want_buf: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{s}/1760000000000-1-0/Q3 budget's.mp4", .{copies}), fresh);
    var old_buf: [std.fs.max_path_bytes]u8 = undefined;
    const old = try copy(io, copies, "1750000000000-1-0", src, &old_buf);

    // A copy, not a link: changing the original leaves it as it was sent
    try cwd.writeFile(io, .{ .sub_path = src, .data = "changed" });
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("video bytes", try cwd.readFile(io, fresh, &buf));

    pruneCopies(io, copies, 1760000000000);
    try testing.expectEqualStrings("video bytes", try cwd.readFile(io, fresh, &buf));
    try testing.expectError(error.FileNotFound, cwd.readFile(io, old, &buf));

    // A missing file leaves no folder behind
    var gone_buf: [std.fs.max_path_bytes]u8 = undefined;
    const gone = try std.fmt.bufPrint(&gone_buf, "{s}/gone.png", .{base});
    try testing.expectError(error.FileNotFound, copy(io, copies, "1760000000001-1-0", gone, &new_buf));
    var left_buf: [std.fs.max_path_bytes]u8 = undefined;
    try testing.expectError(error.FileNotFound, cwd.openDir(io, try std.fmt.bufPrint(&left_buf, "{s}/1760000000001-1-0", .{copies}), .{}));
}

// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The contents of a directory, as a file manager shows them. Knows nothing
//! about terminals.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Entries shown of one directory; the rest are left out and said to be.
pub const max_entries = 100_000;

pub const Entry = struct {
    name: []const u8,
    /// What the name itself is.
    kind: Io.File.Kind,
    /// Whether it can be entered: a directory, or a link to one.
    is_dir: bool,
    size: u64,
    /// Seconds since 1970.
    modified: i64,
};

pub const Sort = enum { name, size, time };

pub const Listing = struct {
    entries: []Entry,
    /// There were more than `max_entries`.
    cut: bool = false,
};

pub const Options = struct { hidden: bool = false, sort: Sort = .name };

/// Read `path`. Directories come first. Everything is from `arena`.
pub fn read(arena: Allocator, io: Io, path: []const u8, o: Options) !Listing {
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var list: std.ArrayList(Entry) = .empty;
    var cut = false;
    var it = dir.iterate();
    while (try it.next(io)) |found| {
        if (!o.hidden and found.name[0] == '.') continue;
        if (list.items.len == max_entries) {
            cut = true;
            break;
        }
        var entry: Entry = .{
            .name = try arena.dupe(u8, found.name),
            .kind = found.kind,
            .is_dir = found.kind == .directory,
            .size = 0,
            .modified = 0,
        };
        // A name that vanished since it was listed is still shown.
        if (dir.statFile(io, found.name, .{ .follow_symlinks = false })) |stat| {
            entry.kind = stat.kind;
            entry.is_dir = stat.kind == .directory;
            entry.size = stat.size;
            entry.modified = stat.mtime.toSeconds();
        } else |_| {}
        if (entry.kind == .sym_link) {
            if (dir.statFile(io, found.name, .{})) |target| {
                entry.is_dir = target.kind == .directory;
                entry.size = target.size;
            } else |_| {}
        }
        try list.append(arena, entry);
    }
    std.mem.sort(Entry, list.items, o.sort, before);
    return .{ .entries = list.items, .cut = cut };
}

fn before(sort: Sort, a: Entry, b: Entry) bool {
    if (a.is_dir != b.is_dir) return a.is_dir;
    switch (sort) {
        // Largest and newest first.
        .size => if (a.size != b.size) return a.size > b.size,
        .time => if (a.modified != b.modified) return a.modified > b.modified,
        .name => {},
    }
    return switch (std.ascii.orderIgnoreCase(a.name, b.name)) {
        .lt => true,
        .gt => false,
        .eq => std.mem.lessThan(u8, a.name, b.name),
    };
}

/// "1.5K", "20M": at most five characters.
pub fn sizeText(buf: []u8, bytes: u64) []const u8 {
    if (bytes < 1024) return std.fmt.bufPrint(buf, "{d}", .{bytes}) catch "";
    var value: f64 = @floatFromInt(bytes);
    var unit: usize = 0;
    while (value >= 1023.5 and unit < 5) : (unit += 1) value /= 1024;
    const letter = "BKMGTP"[unit];
    return if (value < 9.95)
        std.fmt.bufPrint(buf, "{d:.1}{c}", .{ value, letter }) catch ""
    else
        std.fmt.bufPrint(buf, "{d:.0}{c}", .{ value, letter }) catch "";
}

test "directories first, hidden names on request, sorted" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b.txt", .data = "12345" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "A.txt", .data = "1" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".hidden", .data = "" });
    try tmp.dir.createDir(t.io, "zdir", .default_dir);
    try tmp.dir.symLink(t.io, "zdir", "link", .{});
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = buf[0..try tmp.dir.realPath(t.io, &buf)];
    const plain = try read(arena.allocator(), t.io, path, .{});
    try t.expectEqual(@as(usize, 4), plain.entries.len);
    try t.expectEqualStrings("link", plain.entries[0].name);
    try t.expect(plain.entries[0].is_dir and plain.entries[0].kind == .sym_link);
    try t.expectEqualStrings("zdir", plain.entries[1].name);
    try t.expectEqualStrings("A.txt", plain.entries[2].name);
    const all = try read(arena.allocator(), t.io, path, .{ .hidden = true, .sort = .size });
    try t.expectEqual(@as(usize, 5), all.entries.len);
    try t.expectEqualStrings("b.txt", all.entries[2].name);
    // Newest first.
    for ([_]struct { []const u8, i96 }{ .{ "A.txt", 1000 }, .{ "b.txt", 2000 } }) |f| {
        var file = try tmp.dir.openFile(t.io, f[0], .{ .mode = .read_write });
        defer file.close(t.io);
        try file.setTimestamps(t.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = f[1] * std.time.ns_per_s } } });
    }
    const newest = try read(arena.allocator(), t.io, path, .{ .sort = .time });
    // The newest is last by name, so the order is the time's, not the name's.
    try t.expectEqualStrings("b.txt", newest.entries[2].name);
    try t.expectEqualStrings("A.txt", newest.entries[3].name);
}

test "sizes" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("0", sizeText(&buf, 0));
    try std.testing.expectEqualStrings("1023", sizeText(&buf, 1023));
    try std.testing.expectEqualStrings("1.5K", sizeText(&buf, 1536));
    try std.testing.expectEqualStrings("20M", sizeText(&buf, 20 << 20));
    try std.testing.expectEqualStrings("1.0M", sizeText(&buf, (1 << 20) - 1));
}

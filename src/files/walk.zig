// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The files a viewer's operand stands for: a file is itself, a directory is
//! the files in it whose names match.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// Also look in subdirectories. One that cannot be read is passed over.
    recursive: bool = false,
    /// Which names in a directory count. A file named as the operand is taken
    /// whatever its name.
    matches: *const fn (name: []const u8) bool,
};

/// Append what `path` stands for to `out`, in the order the directory gives
/// them. Strings are from `arena`, the list grows with `gpa`.
pub fn collect(gpa: Allocator, io: Io, arena: Allocator, out: *std.ArrayList([]const u8), path: []const u8, o: Options) !void {
    const cwd = Io.Dir.cwd();
    const st = try cwd.statFile(io, path, .{});
    if (st.kind != .directory) return out.append(gpa, try arena.dupe(u8, path));
    var dir = try cwd.openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walkSelectively(gpa);
    defer walker.deinit();
    const prefix = std.mem.trimEnd(u8, path, "/");
    while (try walker.next(io)) |entry| switch (entry.kind) {
        .directory => if (o.recursive) walker.enter(io, entry) catch {},
        // A link counts when it leads to a file; links to folders are not
        // entered, so there are no loops.
        .file, .sym_link, .unknown => if (o.matches(entry.basename)) {
            if (entry.kind != .file) {
                const target = entry.dir.statFile(io, entry.basename, .{}) catch continue;
                if (target.kind != .file) continue;
            }
            try out.append(gpa, try std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, entry.path }));
        },
        else => {},
    };
}

test "a directory gives its matching files, a file gives itself" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "sub", .default_dir);
    for ([_][]const u8{ "a.x", "b.y", "sub/c.x" }) |name| try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "" });
    try tmp.dir.symLink(t.io, "b.y", "link.x", .{});
    try tmp.dir.symLink(t.io, "sub", "folder.x", .{});
    try tmp.dir.symLink(t.io, "nothing", "dangling.x", .{});
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const isX = struct {
        fn f(name: []const u8) bool {
            return std.mem.endsWith(u8, name, ".x");
        }
    }.f;
    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(t.allocator);
    try collect(t.allocator, t.io, a, &out, root, .{ .matches = &isX });
    // a.x and the link to a file; not those to a folder or to nothing.
    try t.expectEqual(@as(usize, 2), out.items.len);
    for (out.items) |item| try t.expect(std.mem.endsWith(u8, item, "/a.x") or std.mem.endsWith(u8, item, "/link.x"));
    out.clearRetainingCapacity();
    try collect(t.allocator, t.io, a, &out, root, .{ .matches = &isX, .recursive = true });
    try t.expectEqual(@as(usize, 3), out.items.len);
    out.clearRetainingCapacity();
    try collect(t.allocator, t.io, a, &out, try std.fmt.allocPrint(a, "{s}/b.y", .{root}), .{ .matches = &isX });
    try t.expectEqual(@as(usize, 1), out.items.len);
    try t.expectError(error.FileNotFound, collect(t.allocator, t.io, a, &out, "no/such/thing", .{ .matches = &isX }));
}

/// Whether `a` comes before `b` with runs of digits compared as numbers, so
/// that "2" comes before "10".
pub fn naturalLess(a: []const u8, b: []const u8) bool {
    return naturalOrder(a, b) == .lt;
}

pub fn naturalOrder(a: []const u8, b: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
            const x = digitsFrom(a, &i);
            const y = digitsFrom(b, &j);
            if (x.len != y.len) return std.math.order(x.len, y.len);
            const order = std.mem.order(u8, x, y);
            if (order != .eq) return order;
        } else {
            if (a[i] != b[j]) return std.math.order(a[i], b[j]);
            i += 1;
            j += 1;
        }
    }
    const left = std.math.order(a.len - i, b.len - j);
    // "01" and "1" are equal as numbers; the bytes settle it.
    return if (left != .eq) left else std.mem.order(u8, a, b);
}

/// The run of digits at `at`, without leading zeros; `at` moves past it.
fn digitsFrom(text: []const u8, at: *usize) []const u8 {
    while (at.* < text.len and text[at.*] == '0') at.* += 1;
    const start = at.*;
    while (at.* < text.len and std.ascii.isDigit(text[at.*])) at.* += 1;
    return text[start..at.*];
}

test "numbers in names sort as numbers" {
    const t = std.testing;
    try t.expect(naturalLess("2 - two", "10 - ten"));
    try t.expect(naturalLess("img9.png", "img10.png"));
    try t.expect(naturalLess("a", "a1"));
    try t.expect(naturalLess("a01", "a1"));
    try t.expect(!naturalLess("a1", "a01"));
    try t.expect(!naturalLess("b", "a2"));
}

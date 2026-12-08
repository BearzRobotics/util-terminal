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
        .file => if (o.matches(entry.basename)) {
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
    try t.expectEqual(@as(usize, 1), out.items.len);
    try t.expect(std.mem.endsWith(u8, out.items[0], "/a.x"));
    out.clearRetainingCapacity();
    try collect(t.allocator, t.io, a, &out, root, .{ .matches = &isX, .recursive = true });
    try t.expectEqual(@as(usize, 2), out.items.len);
    out.clearRetainingCapacity();
    try collect(t.allocator, t.io, a, &out, try std.fmt.allocPrint(a, "{s}/b.y", .{root}), .{ .matches = &isX });
    try t.expectEqual(@as(usize, 1), out.items.len);
    try t.expectError(error.FileNotFound, collect(t.allocator, t.io, a, &out, "no/such/thing", .{ .matches = &isX }));
}

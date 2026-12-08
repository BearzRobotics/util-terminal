// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! iTerm2 inline images (OSC 1337 File=). The data is an image file the
//! terminal decodes itself.

const std = @import("std");
const Io = std.Io;

pub const Size = struct { columns: ?u32 = null, rows: ?u32 = null };

/// Show `file` (PNG, JPEG or GIF) at the cursor. A side left out follows the
/// picture's proportions.
pub fn write(w: *Io.Writer, file: []const u8, size: Size) Io.Writer.Error!void {
    try w.print("\x1b]1337;File=inline=1;size={d};preserveAspectRatio=1", .{file.len});
    if (size.columns) |c| try w.print(";width={d}", .{c});
    if (size.rows) |r| try w.print(";height={d}", .{r});
    try w.writeByte(':');
    var rest = file;
    while (rest.len > 0) {
        const part = rest[0..@min(rest.len, 3 * 1024)];
        var buf: [4 * 1024]u8 = undefined;
        try w.writeAll(std.base64.standard.Encoder.encode(&buf, part));
        rest = rest[part.len..];
    }
    try w.writeByte('\x07');
}

test "the file goes whole, as base64" {
    const t = std.testing;
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try write(&out.writer, "abc", .{ .columns = 10 });
    try t.expectEqualStrings("\x1b]1337;File=inline=1;size=3;preserveAspectRatio=1;width=10:YWJj\x07", out.written());
}

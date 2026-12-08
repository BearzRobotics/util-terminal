// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Terminal colour themes: reading the files of Ghostty, Kitty and
//! Xresources, writing them again, and the sequences that set a terminal's
//! colours (xterm "Control Sequences", OSC 4, 10-19 and 104, 110-119).

const std = @import("std");
const Io = std.Io;

pub const Rgb = struct {
    r: u8,
    g: u8,
    b: u8,

    /// Brightness, 0 to 255.
    pub fn luma(c: Rgb) u32 {
        return (@as(u32, c.r) * 299 + @as(u32, c.g) * 587 + @as(u32, c.b) * 114) / 1000;
    }
};

/// The colours a theme can name besides the 16 numbered ones.
pub const Role = enum { foreground, background, cursor, cursor_text, selection_background, selection_foreground };

const roles = std.enums.values(Role);

pub const Theme = struct {
    palette: [16]?Rgb = @splat(null),
    named: std.EnumArray(Role, ?Rgb) = .initFill(null),

    pub fn get(t: Theme, role: Role) ?Rgb {
        return t.named.get(role);
    }

    /// Whether anything at all was read.
    pub fn empty(t: Theme) bool {
        for (t.palette) |c| if (c != null) return false;
        for (roles) |r| if (t.get(r) != null) return false;
        return true;
    }

    pub fn dark(t: Theme) bool {
        const bg = t.get(.background) orelse return true;
        return bg.luma() < 128;
    }
};

/// "#rgb", "#rrggbb", "rrggbb" or X's "rgb:rr/gg/bb".
pub fn parseColor(text: []const u8) ?Rgb {
    if (std.mem.startsWith(u8, text, "rgb:")) {
        var parts = std.mem.splitScalar(u8, text[4..], '/');
        var out: [3]u8 = undefined;
        for (&out) |*v| {
            const p = parts.next() orelse return null;
            if (p.len == 0 or p.len > 4) return null;
            const n = std.fmt.parseInt(u32, p, 16) catch return null;
            const max = (@as(u32, 1) << @intCast(4 * p.len)) - 1;
            v.* = @intCast(n * 255 / max);
        }
        if (parts.next() != null) return null;
        return .{ .r = out[0], .g = out[1], .b = out[2] };
    }
    const hex = if (std.mem.startsWith(u8, text, "#")) text[1..] else text;
    if (hex.len != 6 and !(hex.len == 3 and text[0] == '#')) return null;
    for (hex) |c| if (!std.ascii.isHex(c)) return null;
    const n = std.fmt.parseInt(u24, hex, 16) catch return null;
    if (hex.len == 3) return .{
        .r = @intCast((n >> 8) * 17),
        .g = @intCast((n >> 4 & 15) * 17),
        .b = @intCast((n & 15) * 17),
    };
    return .{ .r = @intCast(n >> 16), .g = @intCast(n >> 8 & 255), .b = @intCast(n & 255) };
}

/// The names each role goes by in the three kinds of file.
fn roleNamed(name: []const u8) ?Role {
    const table = [_]struct { []const u8, Role }{
        .{ "foreground", .foreground },
        .{ "background", .background },
        .{ "cursor", .cursor },
        .{ "cursor-color", .cursor },
        .{ "cursorColor", .cursor },
        .{ "cursor-text", .cursor_text },
        .{ "cursor_text_color", .cursor_text },
        .{ "selection-background", .selection_background },
        .{ "selection_background", .selection_background },
        .{ "highlightColor", .selection_background },
        .{ "selection-foreground", .selection_foreground },
        .{ "selection_foreground", .selection_foreground },
        .{ "highlightTextColor", .selection_foreground },
    };
    for (table) |e| if (std.mem.eql(u8, e[0], name)) return e[1];
    return null;
}

/// Read a theme. Lines that are not colour settings are passed over.
pub fn parse(text: []const u8) Theme {
    var t: Theme = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == '!') continue;
        const cut = std.mem.indexOfAny(u8, line, " \t=:") orelse continue;
        var key = line[0..cut];
        var value = std.mem.trim(u8, line[cut + 1 ..], " \t=:");
        // Xresources: "*.color0", "XTerm*background".
        if (std.mem.lastIndexOfAny(u8, key, "*.")) |at| key = key[at + 1 ..];
        // Ghostty: "palette = 0=#262427".
        var number: ?u32 = null;
        if (std.mem.eql(u8, key, "palette")) {
            const eq = std.mem.indexOfScalar(u8, value, '=') orelse continue;
            number = std.fmt.parseInt(u32, std.mem.trim(u8, value[0..eq], " \t"), 10) catch continue;
            value = std.mem.trim(u8, value[eq + 1 ..], " \t");
        } else if (std.mem.startsWith(u8, key, "color")) {
            number = std.fmt.parseInt(u32, key[5..], 10) catch null;
        }
        const color = parseColor(value) orelse continue;
        if (number) |n| {
            if (n < 16) t.palette[n] = color;
        } else if (roleNamed(key)) |role| t.named.set(role, color);
    }
    return t;
}

pub const Format = enum { ghostty, kitty, xresources };

fn writeHex(w: *Io.Writer, c: Rgb) Io.Writer.Error!void {
    try w.print("#{x:0>2}{x:0>2}{x:0>2}", .{ c.r, c.g, c.b });
}

pub fn write(w: *Io.Writer, t: Theme, format: Format) Io.Writer.Error!void {
    for (t.palette, 0..) |maybe, i| {
        const c = maybe orelse continue;
        switch (format) {
            .ghostty => try w.print("palette = {d}=", .{i}),
            .kitty => try w.print("color{d} ", .{i}),
            .xresources => try w.print("*.color{d}: ", .{i}),
        }
        try writeHex(w, c);
        try w.writeByte('\n');
    }
    for (roles) |role| {
        const c = t.get(role) orelse continue;
        switch (format) {
            .ghostty => try w.print("{s} = ", .{switch (role) {
                .foreground => "foreground",
                .background => "background",
                .cursor => "cursor-color",
                .cursor_text => "cursor-text",
                .selection_background => "selection-background",
                .selection_foreground => "selection-foreground",
            }}),
            .kitty => try w.print("{s} ", .{if (role == .cursor_text) "cursor_text_color" else @tagName(role)}),
            .xresources => try w.print("*.{s}: ", .{switch (role) {
                .foreground => "foreground",
                .background => "background",
                .cursor => "cursorColor",
                // xterm draws the text under the cursor in the background.
                .cursor_text => continue,
                .selection_background => "highlightColor",
                .selection_foreground => "highlightTextColor",
            }}),
        }
        try writeHex(w, c);
        try w.writeByte('\n');
    }
}

/// The OSC number that sets a role; the cursor's text has none.
fn osc(role: Role) ?u32 {
    return switch (role) {
        .foreground => 10,
        .background => 11,
        .cursor => 12,
        .selection_background => 17,
        .selection_foreground => 19,
        .cursor_text => null,
    };
}

/// Give the terminal these colours until they are reset.
pub fn apply(w: *Io.Writer, t: Theme) Io.Writer.Error!void {
    for (t.palette, 0..) |maybe, i| {
        const c = maybe orelse continue;
        try w.print("\x1b]4;{d};", .{i});
        try writeHex(w, c);
        try w.writeAll("\x1b\\");
    }
    for (roles) |role| {
        const c = t.get(role) orelse continue;
        try w.print("\x1b]{d};", .{osc(role) orelse continue});
        try writeHex(w, c);
        try w.writeAll("\x1b\\");
    }
}

/// Go back to the colours the terminal is configured with.
pub fn reset(w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll("\x1b]104\x1b\\");
    for (roles) |role| {
        try w.print("\x1b]{d}\x1b\\", .{100 + (osc(role) orelse continue)});
    }
}

test "colour forms" {
    const t = std.testing;
    try t.expectEqual(Rgb{ .r = 0x12, .g = 0xab, .b = 0xff }, parseColor("#12abFF").?);
    try t.expectEqual(Rgb{ .r = 255, .g = 0, .b = 0x88 }, parseColor("#f08").?);
    try t.expectEqual(Rgb{ .r = 255, .g = 0, .b = 0x12 }, parseColor("rgb:ffff/0/12").?);
    try t.expect(parseColor("red") == null);
    try t.expect(parseColor("add") == null);
    try t.expect(parseColor("#12345") == null);
    try t.expect(parseColor("rgb:1/2") == null);
}

test "the three kinds of file read the same, and are written back" {
    const ghostty = "palette = 1=#ff0000\nbackground = 101010\ncursor-color = #ffffff\n";
    const kitty = "# Theme\ncolor1 #ff0000\nbackground #101010\ncursor #ffffff\nfont_size 12\n";
    const x = "! comment\n*.color1: #ff0000\nXTerm*background: rgb:10/10/10\n*cursorColor: #ffffff\n";
    const want = parse(ghostty);
    try std.testing.expect(!want.empty() and want.dark());
    try std.testing.expectEqualDeep(want, parse(kitty));
    try std.testing.expectEqualDeep(want, parse(x));
    for (std.enums.values(Format)) |format| {
        var buf: [500]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        try write(&w, want, format);
        try std.testing.expectEqualDeep(want, parse(w.buffered()));
    }
}

test "setting and resetting" {
    var buf: [300]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try apply(&w, parse("color1 #ff0000\nbackground #000000\n"));
    try std.testing.expectEqualStrings("\x1b]4;1;#ff0000\x1b\\\x1b]11;#000000\x1b\\", w.buffered());
    w.end = 0;
    try reset(&w);
    try std.testing.expectEqualStrings("\x1b]104\x1b\\\x1b]110\x1b\\\x1b]111\x1b\\\x1b]112\x1b\\\x1b]117\x1b\\\x1b]119\x1b\\", w.buffered());
}

// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! A menu bar with drop-down menus, as in MS-DOS Edit: F10 or Alt and the
//! first letter opens one, arrows move, Enter or the underlined letter picks,
//! Escape closes; or click. The program supplies the menus and acts on the
//! action a choice returns.

const std = @import("std");
const input = @import("input.zig");
const Screen = @import("screen.zig").Screen;

pub fn Bar(comptime Action: type) type {
    return struct {
        const Self = @This();

        pub const Item = struct {
            label: []const u8,
            /// Shortcut shown at the right, for information.
            hint: []const u8 = "",
            action: Action,
        };
        pub const Menu = struct { title: []const u8, items: []const Item };

        menus: []const Menu,
        /// The open menu, if any.
        open: ?usize = null,
        item: usize = 0,

        pub const Result = union(enum) {
            /// Not for the menu: the program handles the key.
            ignored,
            consumed,
            chosen: Action,
        };

        fn titleX(self: *const Self, index: usize) usize {
            var x: usize = 1;
            for (self.menus[0..index]) |m| x += m.title.len + 2;
            return x;
        }

        fn dropWidth(self: *const Self, index: usize) usize {
            var w: usize = 0;
            for (self.menus[index].items) |it| w = @max(w, it.label.len + it.hint.len + 3);
            return w + 4;
        }

        /// Left edge of the drop-down, kept on the screen.
        fn dropX(self: *const Self, index: usize, cols: usize) usize {
            return @min(self.titleX(index), cols -| self.dropWidth(index));
        }

        fn show(self: *Self, index: usize) void {
            self.open = index;
            self.item = 0;
        }

        fn byLetter(self: *const Self, letter: u21) ?usize {
            if (letter > 127) return null;
            const l = std.ascii.toLower(@intCast(letter));
            for (self.menus, 0..) |m, i| if (std.ascii.toLower(m.title[0]) == l) return i;
            return null;
        }

        fn choose(self: *Self, index: usize) Result {
            const action = self.menus[self.open.?].items[index].action;
            self.open = null;
            return .{ .chosen = action };
        }

        pub fn handle(self: *Self, key: input.Key, cols: usize) Result {
            if (key == .mouse) return self.mouse(key.mouse, cols);
            const open = self.open orelse switch (key) {
                .f10 => {
                    self.show(0);
                    return .consumed;
                },
                .alt => |c| {
                    self.show(self.byLetter(c) orelse return .ignored);
                    return .consumed;
                },
                else => return .ignored,
            };
            const items = self.menus[open].items;
            switch (key) {
                .escape, .f10 => self.open = null,
                .left => self.show((open + self.menus.len - 1) % self.menus.len),
                .right => self.show((open + 1) % self.menus.len),
                .up => self.item = (self.item + items.len - 1) % items.len,
                .down => self.item = (self.item + 1) % items.len,
                .home => self.item = 0,
                .end => self.item = items.len - 1,
                .enter => return self.choose(self.item),
                .alt => |c| if (self.byLetter(c)) |i| self.show(i),
                .char => |c| if (c < 128) {
                    const l = std.ascii.toLower(@intCast(c));
                    for (items, 0..) |it, i| if (std.ascii.toLower(it.label[0]) == l) return self.choose(i);
                },
                else => {},
            }
            return .consumed;
        }

        fn mouse(self: *Self, m: input.Mouse, cols: usize) Result {
            if (m.kind != .press) return if (self.open != null) .consumed else .ignored;
            if (m.y == 0) {
                for (self.menus, 0..) |menu, i| {
                    const x = self.titleX(i);
                    if (m.x >= x and m.x < x + menu.title.len + 2) {
                        if (self.open == i) self.open = null else self.show(i);
                        return .consumed;
                    }
                }
            }
            const open = self.open orelse return .ignored;
            const x = self.dropX(open, cols);
            const items = self.menus[open].items;
            if (m.x > x and m.x + 1 < x + self.dropWidth(open) and m.y >= 2 and m.y - 2 < items.len) return self.choose(m.y - 2);
            // A click elsewhere closes the menu.
            self.open = null;
            return .consumed;
        }

        pub fn draw(self: *const Self, s: *Screen) void {
            s.fill(0, 0, s.cols, 1, ' ', .bar);
            for (self.menus, 0..) |m, i| {
                const x = self.titleX(i);
                const style: @TypeOf(s.cells[0].style) = if (self.open == i) .selected else .bar;
                s.fill(x, 0, m.title.len + 2, 1, ' ', style);
                _ = s.text(x + 1, 0, m.title.len, m.title, style, 0);
                if (self.open != i) s.put(x + 1, 0, m.title[0], .bar_key);
            }
            const open = self.open orelse return;
            const items = self.menus[open].items;
            const w = self.dropWidth(open);
            const x = self.dropX(open, s.cols);
            s.box(x, 1, w, items.len + 2, "", .bar);
            for (items, 0..) |it, i| {
                const style: @TypeOf(s.cells[0].style) = if (i == self.item) .selected else .bar;
                s.fill(x + 1, 2 + i, w -| 2, 1, ' ', style);
                _ = s.text(x + 2, 2 + i, w -| 4, it.label, style, 0);
                if (i != self.item) s.put(x + 2, 2 + i, it.label[0], .bar_key);
                if (it.hint.len > 0) _ = s.text(x + w -| (it.hint.len + 2), 2 + i, it.hint.len, it.hint, style, 0);
            }
        }
    };
}

const TestAction = enum { open, quit, find };
const TestBar = Bar(TestAction);
const test_menus = [_]TestBar.Menu{
    .{ .title = "File", .items = &.{ .{ .label = "Open", .action = .open }, .{ .label = "Exit", .action = .quit } } },
    .{ .title = "Search", .items = &.{.{ .label = "Find", .action = .find }} },
};

test "keyboard: open, move, wrap, choose and close" {
    const t = std.testing;
    var bar: TestBar = .{ .menus = &test_menus };
    try t.expectEqual(TestBar.Result.ignored, bar.handle(.down, 80));
    try t.expectEqual(TestBar.Result.consumed, bar.handle(.f10, 80));
    _ = bar.handle(.up, 80); // wraps to the last item
    try t.expectEqual(TestBar.Result{ .chosen = .quit }, bar.handle(.enter, 80));
    try t.expect(bar.open == null);
    _ = bar.handle(.{ .alt = 's' }, 80);
    try t.expectEqual(@as(?usize, 1), bar.open);
    _ = bar.handle(.right, 80);
    try t.expectEqual(TestBar.Result{ .chosen = .open }, bar.handle(.{ .char = 'o' }, 80));
    _ = bar.handle(.f10, 80);
    _ = bar.handle(.escape, 80);
    try t.expect(bar.open == null);
}

test "mouse: click a title, then an item; a click outside closes" {
    const t = std.testing;
    var bar: TestBar = .{ .menus = &test_menus };
    const click = struct {
        fn at(x: u16, y: u16) input.Key {
            return .{ .mouse = .{ .x = x, .y = y, .kind = .press } };
        }
    }.at;
    _ = bar.handle(click(2, 0), 80);
    try t.expectEqual(@as(?usize, 0), bar.open);
    try t.expectEqual(TestBar.Result{ .chosen = .quit }, bar.handle(click(3, 3), 80));
    _ = bar.handle(click(8, 0), 80);
    try t.expectEqual(@as(?usize, 1), bar.open);
    _ = bar.handle(click(60, 10), 80);
    try t.expect(bar.open == null);
    try t.expectEqual(TestBar.Result.ignored, bar.handle(click(60, 10), 80));
}

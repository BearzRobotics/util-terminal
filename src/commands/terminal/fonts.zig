// SPDX-License-Identifier: GPL-2.0-or-later
//! fonts: list installed fonts, say what is in one and show how it looks.
//! Thin frontend over `fonts/`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const json = core.json;
const root = @import("../../root.zig");
const sfnt = root.fonts.sfnt;
const sample = root.fonts.sample;
const renderer = root.protocol.renderer;
const size_mod = root.terminal.size;
const image = root.media.image;

const help_text =
    \\Usage: fonts [OPTION]... [list [WORD]...]
    \\       fonts [OPTION]... info FONT...
    \\       fonts [OPTION]... show FONT [TEXT]...
    \\List installed fonts, say what is in a font, and show how it looks. A FONT
    \\is a file, or words of a family and style name.
    \\
    \\list writes family, style and file, separated by tabs. info describes a
    \\font. show draws a sample, or each TEXT as a line, as a picture.
    \\
    \\  -m, --mono          list only monospaced fonts
    \\  -c, --char=CHAR     list only fonts that have CHAR (or U+XXXX); repeat
    \\                        for several
    \\  -d, --dir=DIR       look in DIR instead of the usual places (may repeat)
    \\  -j, --json[=lines]  list: a JSON array; info: an object a line
    \\  -s, --size=PX       show: pixels to the em (8-300, default 32)
    \\  -o, --output=FILE   show: write a PNG file instead
    \\  -f, --force         with -o, replace an existing file
    \\  -p, --protocol=NAME show: auto (default), kitty, iterm2, sixel or ansi
    \\  -t, --timeout=MS    wait at most MS milliseconds for the terminal
    \\                        (1-60000, default 500)
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Exit status: 0 done; 1 nothing found, or a font could not be read or
    \\drawn; 2 usage error; 4 terminal or output error; 5 the terminal lacks the
    \\protocol asked for.
    \\
    \\Examples:
    \\  fonts list --mono
    \\  fonts list -c U+2500 -c λ
    \\  fonts show "dejavu sans mono" "if (a != b) { return -> 0; }"
    \\
    \\See fonts(1) in the manual (man fonts).
    \\
;

const Action = enum { list, info, show };

const max_font_bytes = 64 << 20;
const max_wanted = 16;

const Options = struct {
    mono: bool = false,
    chars: [max_wanted]u21 = undefined,
    chars_len: usize = 0,
    json: ?root.pipeline.Json = null,
    size: u32 = 32,
    output: ?[]const u8 = null,
    force: bool = false,
    protocol: ?renderer.Backend = null,
    timeout_ms: i32 = 500,
};

/// A font found: its file, its place in a collection and what it says.
const Found = struct { path: []const u8, index: u32, face: sfnt.Face };

const File = struct {
    io: Io,
    handle: Io.File,

    fn readAt(context: *const anyopaque, offset: u64, buf: []u8) bool {
        const f: *const File = @ptrCast(@alignCast(context));
        const n = f.handle.readPositionalAll(f.io, buf, offset) catch return false;
        return n == buf.len;
    }
};

/// Add the fonts in one file; false if it holds none that can be read.
const Identity = struct { inode: Io.File.INode, size: u64, mtime_ns: i96 };

fn readFile(ctx: cli.Context, arena: Allocator, path: []const u8, coverage: bool, out: *std.ArrayList(Found), seen: ?*std.ArrayList(Identity)) !bool {
    const stat = Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return false;
    if (stat.kind != .file) return false;
    if (seen) |list| {
        const id: Identity = .{ .inode = stat.inode, .size = stat.size, .mtime_ns = stat.mtime.nanoseconds };
        for (list.items) |known| if (std.meta.eql(known, id)) return false;
        try list.append(arena, id);
    }
    var file: File = .{ .io = ctx.io, .handle = Io.Dir.cwd().openFile(ctx.io, path, .{}) catch return false };
    defer file.handle.close(ctx.io);
    const source: sfnt.Source = .{ .context = &file, .readAt = File.readAt };
    var offsets: [64]u32 = undefined;
    const faces = sfnt.faceOffsets(source, &offsets) catch return false;
    var any = false;
    for (faces, 0..) |base, i| {
        const face = sfnt.read(arena, source, base, .{ .coverage = coverage }) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => continue,
        };
        try out.append(arena, .{ .path = path, .index = @intCast(i), .face = face });
        any = true;
    }
    return any;
}

fn isFontName(name: []const u8) bool {
    for ([_][]const u8{ ".ttf", ".otf", ".ttc", ".otc" }) |ext| {
        if (std.ascii.endsWithIgnoreCase(name, ext)) return true;
    }
    return false;
}

fn scan(ctx: cli.Context, arena: Allocator, dirs: []const []const u8, coverage: bool) ![]Found {
    var out: std.ArrayList(Found) = .empty;
    var all: std.ArrayList([]const u8) = .empty;
    try all.appendSlice(arena, dirs);
    if (all.items.len == 0) {
        if (cli.getenv(ctx, "XDG_DATA_HOME")) |d| {
            try all.append(arena, try std.fmt.allocPrint(arena, "{s}/fonts", .{d}));
        } else if (cli.getenv(ctx, "HOME")) |home| {
            try all.append(arena, try std.fmt.allocPrint(arena, "{s}/.local/share/fonts", .{home}));
        }
        if (cli.getenv(ctx, "HOME")) |home| try all.append(arena, try std.fmt.allocPrint(arena, "{s}/.fonts", .{home}));
        try all.append(arena, "/usr/local/share/fonts");
        try all.append(arena, "/usr/share/fonts");
    }
    // The files already read, by what they are: a link to a font is not another.
    var seen: std.ArrayList(Identity) = .empty;
    for (all.items) |path| {
        var dir = Io.Dir.cwd().openDir(ctx.io, path, .{ .iterate = true }) catch continue;
        defer dir.close(ctx.io);
        var walker = try dir.walkSelectively(arena);
        defer walker.deinit();
        // A folder that cannot be read is passed over, not the rest of the tree.
        var failures: usize = 0;
        while (true) {
            const entry = (walker.next(ctx.io) catch {
                failures += 1;
                if (failures > 10_000) break;
                continue;
            }) orelse break;
            if (entry.kind == .directory) {
                walker.enter(ctx.io, entry) catch {};
                continue;
            }
            if (!isFontName(entry.basename)) continue;
            const full = try std.fs.path.join(arena, &.{ path, entry.path });
            _ = try readFile(ctx, arena, full, coverage, &out, &seen);
        }
    }
    std.mem.sort(Found, out.items, {}, struct {
        fn less(_: void, a: Found, b: Found) bool {
            return switch (std.ascii.orderIgnoreCase(a.face.family, b.face.family)) {
                .lt => true,
                .gt => false,
                .eq => if (a.face.weight != b.face.weight) a.face.weight < b.face.weight else std.mem.lessThan(u8, a.face.style, b.face.style),
            };
        }
    }.less);
    return out.items;
}

/// Whether each word is part of the family or the style.
fn named(face: sfnt.Face, words: []const []const u8) bool {
    for (words) |word| {
        var it = std.mem.tokenizeScalar(u8, word, ' ');
        while (it.next()) |w| {
            if (std.ascii.findIgnoreCase(face.family, w) == null and std.ascii.findIgnoreCase(face.style, w) == null) return false;
        }
    }
    return true;
}

/// The font `name` means: a file, else the plainest installed font whose
/// names hold its words.
fn resolve(ctx: cli.Context, arena: Allocator, installed: *?[]Found, dirs: []const []const u8, name: []const u8) !?Found {
    var direct: std.ArrayList(Found) = .empty;
    const kept = try arena.dupe(u8, name);
    if (try readFile(ctx, arena, kept, true, &direct, null)) return direct.items[0];
    if (installed.* == null) installed.* = try scan(ctx, arena, dirs, true);
    var best: ?Found = null;
    var best_score: u32 = std.math.maxInt(u32);
    for (installed.*.?) |f| {
        if (!named(f.face, &.{name})) continue;
        // An exact family, then upright, normal weight and short names.
        var score: u32 = @intCast(@min(f.face.family.len, 200));
        if (!std.ascii.startsWithIgnoreCase(name, f.face.family)) score += 10_000;
        if (f.face.italic) score += 2000;
        const weight: u32 = if (f.face.weight == 0) 400 else f.face.weight;
        score += @max(weight, 400) - @min(weight, 400);
        if (score < best_score) {
            best = f;
            best_score = score;
        }
    }
    return best;
}

fn codePoint(text: []const u8) ?u21 {
    if (text.len > 2 and std.ascii.toUpper(text[0]) == 'U' and text[1] == '+') {
        return std.fmt.parseInt(u21, text[2..], 16) catch null;
    }
    const n = std.unicode.utf8ByteSequenceLength(if (text.len > 0) text[0] else return null) catch return null;
    if (n != text.len) return null;
    return std.unicode.utf8Decode(text) catch null;
}

pub fn main(ctx: cli.Context) u8 {
    var arena_state: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var o: Options = .{};
    var dirs: std.ArrayList([]const u8) = .empty;

    var p = getopt.Parser.init(ctx, "hmc:d:js:o:fp:t:", &.{
        .{ .name = "mono", .id = 'm' },
        .{ .name = "char", .arg = .required, .id = 'c' },
        .{ .name = "dir", .arg = .required, .id = 'd' },
        .{ .name = "json", .arg = .optional, .id = 'j' },
        .{ .name = "size", .arg = .required, .id = 's' },
        .{ .name = "output", .arg = .required, .id = 'o' },
        .{ .name = "force", .id = 'f' },
        .{ .name = "protocol", .arg = .required, .id = 'p' },
        .{ .name = "timeout", .arg = .required, .id = 't' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |opt| switch (opt.id) {
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 4,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "fonts (util-terminal) " ++ root.version ++ "\n")) 0 else 4,
            'm' => o.mono = true,
            'c' => {
                const code = codePoint(opt.arg.?) orelse {
                    getopt.usageError(ctx, "not one character: '{s}'", .{opt.arg.?});
                    return 2;
                };
                if (o.chars_len == max_wanted) {
                    getopt.usageError(ctx, "too many --char options", .{});
                    return 2;
                }
                o.chars[o.chars_len] = code;
                o.chars_len += 1;
            },
            'd' => dirs.append(arena, opt.arg.?) catch return 4,
            'j' => o.json = root.pipeline.jsonValue(ctx, opt.arg) orelse return 2,
            's' => {
                o.size = std.fmt.parseInt(u32, opt.arg.?, 10) catch 0;
                if (o.size < 8 or o.size > 300) {
                    getopt.usageError(ctx, "invalid size: '{s}'", .{opt.arg.?});
                    return 2;
                }
            },
            'o' => o.output = opt.arg.?,
            'f' => o.force = true,
            'p' => o.protocol = if (std.mem.eql(u8, opt.arg.?, "auto")) null else std.meta.stringToEnum(renderer.Backend, opt.arg.?) orelse {
                getopt.usageError(ctx, "invalid protocol: '{s}'", .{opt.arg.?});
                return 2;
            },
            't' => {
                o.timeout_ms = std.fmt.parseInt(i32, opt.arg.?, 10) catch 0;
                if (o.timeout_ms < 1 or o.timeout_ms > 60000) {
                    getopt.usageError(ctx, "invalid timeout: '{s}'", .{opt.arg.?});
                    return 2;
                }
            },
            else => unreachable,
        },
    };
    var operands: []const []const u8 = p.operands.items;
    var action: Action = .list;
    if (operands.len > 0) {
        action = std.meta.stringToEnum(Action, operands[0]) orelse {
            getopt.usageError(ctx, "unknown action '{s}' (use list, info or show)", .{operands[0]});
            return 2;
        };
        operands = operands[1..];
    }
    if (action != .list and operands.len == 0) {
        getopt.usageError(ctx, "name a font", .{});
        return 2;
    }

    var buf: [8192]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    const w = &out.interface;
    var installed: ?[]Found = null;
    switch (action) {
        .list => {
            const found = scan(ctx, arena, dirs.items, o.chars_len > 0 or o.json != null) catch return 4;
            var any = false;
            root.pipeline.begin(w, o.json) catch return 4;
            next: for (found) |f| {
                if (o.mono and !f.face.monospace) continue;
                if (!named(f.face, operands)) continue;
                for (o.chars[0..o.chars_len]) |c| if (!f.face.has(c)) continue :next;
                if (o.json != null) {
                    root.pipeline.separate(w, o.json, !any) catch return 4;
                    writeJson(w, f) catch return 4;
                    root.pipeline.finish(w, o.json) catch return 4;
                } else writeLine(w, f) catch return 4;
                any = true;
            }
            root.pipeline.end(w, o.json) catch return 4;
            w.flush() catch return 4;
            if (!any) safe_text.warn(ctx, "no fonts found", .{});
            return if (any) 0 else 1;
        },
        .info => {
            var status: u8 = 0;
            var table: ?root.unicode.names.Table = if (o.json != null) null else root.unicode.names.Table.load(ctx.gpa) catch null;
            defer if (table) |*t| t.deinit();
            for (operands, 0..) |name, i| {
                const f = (resolve(ctx, arena, &installed, dirs.items, name) catch return 4) orelse {
                    safe_text.warn(ctx, "{s}: no such font, or not a font file", .{name});
                    status = 1;
                    continue;
                };
                // One object a line, as for any report on each operand.
                if (o.json != null) {
                    writeJson(w, f) catch return 4;
                    w.writeByte('\n') catch return 4;
                } else {
                    if (i > 0) w.writeByte('\n') catch return 4;
                    writeInfo(w, f, if (table) |*t| t else null) catch return 4;
                }
            }
            w.flush() catch return 4;
            return status;
        },
        .show => {
            const f = (resolve(ctx, arena, &installed, dirs.items, operands[0]) catch return 4) orelse {
                safe_text.warn(ctx, "{s}: no such font, or not a font file", .{operands[0]});
                return 1;
            };
            return show(ctx, arena, f, operands[1..], o, w);
        },
    }
}

/// A path as it may be written to a terminal or a line of output.
fn writeName(w: *Io.Writer, name: []const u8) Io.Writer.Error!void {
    try safe_text.write(w, name, .mark);
}

fn writeLine(w: *Io.Writer, f: Found) Io.Writer.Error!void {
    try w.print("{s}\t{s}\t", .{ f.face.family, f.face.style });
    try writeName(w, f.path);
    try w.writeByte('\n');
}

fn writeJson(w: *Io.Writer, f: Found) Io.Writer.Error!void {
    const face = f.face;
    try w.writeAll("{\"file\":");
    try json.writeString(w, f.path);
    try w.writeByte(',');
    try root.pipeline.writePath(w, f.path);
    try w.print(",\"index\":{d}", .{f.index});
    inline for (.{ "family", "style", "full_name", "postscript_name", "version", "copyright", "license" }) |field| {
        try w.writeAll(",\"" ++ field ++ "\":");
        try json.writeString(w, @field(face, field));
    }
    try w.print(",\"outlines\":\"{s}\",\"glyphs\":{d},\"units_per_em\":{d},\"weight\":{d},\"italic\":{},\"monospace\":{},\"characters\":{d},\"ranges\":[", .{
        if (face.cff) "cff" else "truetype", face.glyphs, face.units_per_em, face.weight, face.italic, face.monospace, face.covered(),
    });
    for (face.coverage, 0..) |r, i| try w.print("{s}[{d},{d}]", .{ if (i > 0) "," else "", r.first, r.last });
    try w.writeAll("]}");
}

fn writeInfo(w: *Io.Writer, f: Found, table: ?*const root.unicode.names.Table) Io.Writer.Error!void {
    const face = f.face;
    try w.writeAll("file:         ");
    try writeName(w, f.path);
    try w.writeByte('\n');
    if (f.index > 0) try w.print("face:         {d}\n", .{f.index});
    const texts = [_][2][]const u8{
        .{ "family:       ", face.family },
        .{ "style:        ", face.style },
        .{ "full name:    ", face.full_name },
        .{ "PostScript:   ", face.postscript_name },
        .{ "version:      ", face.version },
        .{ "copyright:    ", face.copyright },
        .{ "license:      ", face.license },
    };
    // Some fonts carry their whole licence; --json gives it all.
    for (texts) |t| if (t[1].len > 0) {
        var cut = @min(t[1].len, 240);
        while (cut < t[1].len and cut > 0 and t[1][cut] & 0xC0 == 0x80) cut -= 1;
        try w.print("{s}{s}{s}\n", .{ t[0], t[1][0..cut], if (cut < t[1].len) "..." else "" });
    };
    try w.print("outlines:     {s}\n", .{if (face.cff) "CFF (PostScript)" else "TrueType"});
    try w.print("glyphs:       {d}\nunits per em: {d}\n", .{ face.glyphs, face.units_per_em });
    if (face.weight > 0) try w.print("weight:       {d}\n", .{face.weight});
    try w.print("italic:       {s}\nmonospaced:   {s}\n", .{ if (face.italic) "yes" else "no", if (face.monospace) "yes" else "no" });
    try w.print("characters:   {d}\n", .{face.covered()});
    const t = table orelse return;
    for (t.blocks) |b| {
        var n: usize = 0;
        for (face.coverage) |r| {
            const first = @max(r.first, b.first);
            const last = @min(r.last, b.last);
            if (first <= last) n += @as(usize, last - first) + 1;
        }
        if (n > 0) try w.print("block:        {s} ({d} of {d})\n", .{ b.name, n, @as(usize, b.last - b.first) + 1 });
    }
}

const latin_sample = [_][]const u8{
    "ABCDEFGHIJKLMNOPQRSTUVWXYZ",
    "abcdefghijklmnopqrstuvwxyz",
    "0123456789 .,:;!? ()[]{} 'q' \"q\" -+*/=<>",
    "The quick brown fox jumps over the lazy dog.",
    "0O 1lI| {[()]} -> != <= >= #@&%$",
};

/// Lines for a font without the Latin letters: its own first characters.
fn ownSample(arena: Allocator, face: sfnt.Face) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var line: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    outer: for (face.coverage) |r| {
        var code: u32 = @max(r.first, 0xA1);
        while (code <= r.last) : (code += 1) {
            var bytes: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(@intCast(code), &bytes) catch continue;
            try line.appendSlice(arena, bytes[0..len]);
            n += 1;
            if (n % 24 == 0) {
                try lines.append(arena, line.items);
                line = .empty;
                if (lines.items.len == 5) break :outer;
            }
        }
    }
    if (line.items.len > 0) try lines.append(arena, line.items);
    return lines.items;
}

fn show(ctx: cli.Context, arena: Allocator, f: Found, texts: []const []const u8, o: Options, w: *Io.Writer) u8 {
    if (f.index > 0) {
        safe_text.warn(ctx, "only the first font of a collection can be drawn", .{});
        return 1;
    }
    var lines: []const []const u8 = texts;
    if (lines.len == 0) {
        lines = if (f.face.has('A') and f.face.has('a')) &latin_sample else ownSample(arena, f.face) catch return 4;
    } else for (lines) |line| if (!std.unicode.utf8ValidateSlice(line)) {
        getopt.usageError(ctx, "text is not valid UTF-8", .{});
        return 2;
    };
    if (lines.len == 0) {
        safe_text.warn(ctx, "the font has no characters to show", .{});
        return 1;
    }

    // Find out what the terminal can do before spending time on the picture.
    const hints = root.terminal.capabilities.Hints.fromEnv(ctx, cli.getenv);
    var backend: renderer.Backend = .ansi;
    if (o.output == null) {
        if (!(Io.File.stdout().isTty(ctx.io) catch false) and o.protocol == null) {
            safe_text.warn(ctx, "standard output is not a terminal; use -o FILE to save the picture", .{});
            return 4;
        }
        const detected = root.terminal.detect.detect(ctx.io, hints, .{ .idle_timeout_ms = o.timeout_ms }) catch |e| switch (e) {
            error.Interrupted => return 130,
            else => {
                safe_text.warn(ctx, "cannot open the controlling terminal (/dev/tty)", .{});
                return 4;
            },
        };
        switch (renderer.select(&detected, o.protocol)) {
            .backend => |b| backend = b,
            .unavailable => {
                safe_text.warn(ctx, "the terminal lacks the protocol asked for", .{});
                return 5;
            },
        }
        if (backend == .kitty and hints.multiplexer != .none) backend = .ansi;
    }

    const data = Io.Dir.cwd().readFileAlloc(ctx.io, f.path, arena, .limited(max_font_bytes)) catch {
        safe_text.warn(ctx, "{s}: cannot be read, or is over 64 MiB", .{f.path});
        return 1;
    };
    const picture = sample.draw(ctx.gpa, data, lines, o.size) catch |e| {
        switch (e) {
            error.Unsupported => safe_text.warn(ctx, "{s}: the font has no outlines that can be drawn", .{f.path}),
            error.BadFont => safe_text.warn(ctx, "{s}: the font cannot be drawn", .{f.path}),
            error.OutOfMemory => safe_text.warn(ctx, "out of memory", .{}),
        }
        return 1;
    };
    defer picture.deinit(ctx.gpa);

    if (o.output) |path| {
        const png = image.png_write.encode(ctx.gpa, picture.rgba, picture.width, picture.height, &.{}, true) catch return 4;
        defer ctx.gpa.free(png);
        const file = Io.Dir.cwd().createFile(ctx.io, path, .{ .exclusive = !o.force }) catch |e| {
            if (e == error.PathAlreadyExists) safe_text.warn(ctx, "{s}: exists (use --force to replace it)", .{path}) else safe_text.warn(ctx, "{s}: cannot be written", .{path});
            return 4;
        };
        defer file.close(ctx.io);
        file.writeStreamingAll(ctx.io, png) catch {
            safe_text.warn(ctx, "{s}: cannot be written", .{path});
            return 4;
        };
        return 0;
    }

    const term = size_mod.query(Io.File.stdout()) orelse size_mod.Size{ .cols = 80, .rows = 24, .cell_width = size_mod.default_cell_width, .cell_height = size_mod.default_cell_height, .cell_known = false };
    // As wide as the picture is, but no wider than the terminal.
    var columns: u32 = @max(1, std.math.divCeil(u32, picture.width, term.cell_width) catch 1);
    columns = @min(columns, term.cols);
    // A sample squeezed into character cells is unreadable at fewer.
    if (backend == .ansi) columns = term.cols;
    renderer.render(w, backend, .{ .rgba = .{ .width = picture.width, .height = picture.height, .data = picture.rgba } }, .{
        .columns = columns,
        .gpa = ctx.gpa,
        .cell_width = term.cell_width,
        .cell_height = term.cell_height,
        .colors = renderer.colorsFor(hints),
    }) catch return 4;
    w.writeAll("\n") catch return 4;
    w.flush() catch return 4;
    return 0;
}

test "one character or a code point" {
    try std.testing.expectEqual(@as(?u21, 'é'), codePoint("é"));
    try std.testing.expectEqual(@as(?u21, 0x2192), codePoint("U+2192"));
    try std.testing.expectEqual(@as(?u21, null), codePoint("ab"));
    try std.testing.expectEqual(@as(?u21, null), codePoint(""));
}

test "names hold every word" {
    const face: sfnt.Face = .{ .family = "DejaVu Sans Mono", .style = "Bold" };
    try std.testing.expect(named(face, &.{ "mono bold", "dejavu" }));
    try std.testing.expect(!named(face, &.{"serif"}));
}

test "help text names every option" {
    inline for (.{ "--mono", "--char", "--dir", "--json", "--size", "--output", "--force", "--protocol", "--timeout" }) |opt| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, opt) != null);
    }
}

test "file names in lists are cleaned like everywhere else" {
    try safe_text.expectHostileCleaned(struct {
        fn f(in: []const u8, out: []u8) []const u8 {
            var w = Io.Writer.fixed(out);
            writeName(&w, in) catch unreachable;
            return w.buffered();
        }
    }.f);
}

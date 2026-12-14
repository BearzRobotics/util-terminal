// SPDX-License-Identifier: GPL-2.0-or-later
//! ithumb: make thumbnails of images in the freedesktop.org thumbnail cache,
//! where file managers and other programs find (and reuse) them.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const job = @import("../convert_job.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const image = root.media.image;
const thumb = image.thumb;

const help_text =
    \\Usage: ithumb [OPTION]... FILE...
    \\Make a thumbnail of each image in the shared thumbnail cache
    \\($XDG_CACHE_HOME/thumbnails, as file managers keep it) and print its
    \\path. A thumbnail that is already there and current is not made again.
    \\
    \\  -s, --size=NAME     normal (128 px), large (256), x-large (512) or
    \\                        xx-large (1024); default large
    \\  -f, --force         remake a current thumbnail; replace --output
    \\  -o, --output=FILE   write one thumbnail to FILE instead of the cache
    \\                        (a plain PNG, longest side from --size or --pixels)
    \\  -p, --pixels=N      with --output: the longest side in pixels (16-4096)
    \\  -j, --json[=lines]  write one JSON array with an object per file
    \\      --json-in       take the files from JSON records on standard input
    \\  -h, --help          display this help and exit
    \\      --version       output version information and exit
    \\
    \\Exit status: 0 every thumbnail is there; 1 a file could not be read, is
    \\not an image or could not be written; 2 usage error; 4 the cache folder
    \\cannot be used or output failed.
    \\
    \\Examples:
    \\  ithumb photos/*.jpg
    \\  ithumb --size=normal --force holiday.png
    \\  ithumb -o small.png -p 200 big.png
    \\
    \\See ithumb(1) in the manual (man ithumb).
    \\
;

const Outcome = enum { made, current, failed };

pub fn main(ctx: cli.Context) u8 {
    var size: thumb.Size = .large;
    var force = false;
    var output: ?[]const u8 = null;
    var pixels: ?u32 = null;
    var as_json: ?root.pipeline.Json = null;
    var json_in = false;
    var p = getopt.Parser.init(ctx, "hs:fo:p:j", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "size", .arg = .required, .id = 's' },
        .{ .name = "force", .id = 'f' },
        .{ .name = "output", .arg = .required, .id = 'o' },
        .{ .name = "pixels", .arg = .required, .id = 'p' },
        .{ .name = "json", .arg = .optional, .id = 'j' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 4,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "ithumb (util-terminal) " ++ root.version ++ "\n")) 0 else 4,
            's' => size = thumb.Size.parse(o.arg.?) orelse {
                getopt.usageError(ctx, "invalid size: '{s}' (normal, large, x-large, xx-large)", .{o.arg.?});
                return 2;
            },
            'f' => force = true,
            'o' => output = o.arg.?,
            'p' => {
                const n = std.fmt.parseInt(u32, o.arg.?, 10) catch 0;
                if (n < 16 or n > 4096) {
                    getopt.usageError(ctx, "invalid pixel count: '{s}'", .{o.arg.?});
                    return 2;
                }
                pixels = n;
            },
            'j' => as_json = root.pipeline.jsonValue(ctx, o.arg) orelse return 2,
            else => unreachable,
        },
    };
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    const operands = switch (root.pipeline.operands(ctx, named.allocator(), p.operands.items, json_in, .{ .changes_files = true })) {
        .files => |list| list,
        .exit => |code| return code,
    };
    if (operands.len == 0) {
        getopt.usageError(ctx, "missing file operand", .{});
        return 2;
    }
    if (output != null and operands.len != 1) {
        getopt.usageError(ctx, "--output takes exactly one file", .{});
        return 2;
    }
    if (pixels != null and output == null) {
        getopt.usageError(ctx, "--pixels needs --output", .{});
        return 2;
    }

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var cache: []const u8 = "";
    if (output == null) {
        const base = thumb.cacheDir(&dir_buf, cli.getenv(ctx, "XDG_CACHE_HOME"), cli.getenv(ctx, "HOME")) orelse {
            safe_text.warn(ctx, "no thumbnail folder: set HOME or XDG_CACHE_HOME to an absolute path", .{});
            return 4;
        };
        var sub_buf: [std.fs.max_path_bytes]u8 = undefined;
        cache = std.fmt.bufPrint(&sub_buf, "{s}/{s}", .{ base, size.dir() }) catch return 4;
        _ = Io.Dir.cwd().createDirPathStatus(ctx.io, cache, .fromMode(0o700)) catch |e| {
            safe_text.warn(ctx, "{s}: cannot make the thumbnail folder ({s})", .{ cache, @errorName(e) });
            return 4;
        };
        // The slice points into sub_buf, which dies with this block: keep a copy.
        const keep = ctx.gpa.dupe(u8, cache) catch return 4;
        cache = keep;
    }
    defer if (output == null) ctx.gpa.free(cache);

    var buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
    const w = &out.interface;
    root.pipeline.begin(w, as_json) catch return 4;
    var failed = false;
    var wrote: usize = 0;
    for (operands) |path| {
        var result_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        var result_path: []const u8 = "";
        const res = makeOne(ctx, path, cache, size, force, output, pixels, &result_path_buf, &result_path);
        if (res == .failed) failed = true;
        if (as_json != null) {
            root.pipeline.separate(w, as_json, wrote == 0) catch return 4;
            w.writeAll("{\"file\": ") catch return 4;
            core.json.writeString(w, path) catch return 4;
            w.writeAll(", ") catch return 4;
            root.pipeline.writePath(w, path) catch return 4;
            w.print(", \"result\": \"{s}\"", .{@tagName(res)}) catch return 4;
            if (res != .failed) {
                w.writeAll(", \"thumbnail\": ") catch return 4;
                core.json.writeString(w, result_path) catch return 4;
            }
            w.writeAll("}") catch return 4;
            root.pipeline.finish(w, as_json) catch return 4;
        } else if (res != .failed) {
            safe_text.writeLine(w, result_path, safe_text.stdoutIsTerminal(ctx)) catch return 4;
        }
        wrote += 1;
    }
    root.pipeline.end(w, as_json) catch return 4;
    w.flush() catch return 4;
    return if (failed) 1 else 0;
}

fn makeOne(ctx: cli.Context, path: []const u8, cache: []const u8, size: thumb.Size, force: bool, output: ?[]const u8, pixels: ?u32, result_buf: []u8, result: *[]const u8) Outcome {
    const cwd = Io.Dir.cwd();
    const st = cwd.statFile(ctx.io, path, .{}) catch |e| {
        safe_text.warn(ctx, "{s}: {s}", .{ path, if (e == error.FileNotFound) "no such file" else @errorName(e) });
        return .failed;
    };
    if (st.kind != .file) {
        safe_text.warn(ctx, "{s}: not a regular file", .{path});
        return .failed;
    }
    const mtime = st.mtime.toSeconds();

    var uri: []u8 = &.{};
    defer ctx.gpa.free(uri);
    var dest: []const u8 = undefined;
    if (output) |o| {
        if (job.namedNotPng(o)) {
            safe_text.warn(ctx, "{s}: the thumbnail is a PNG; name it .png", .{o});
            return .failed;
        }
        if (!job.mayWrite(ctx, .{}, path, o, force)) return .failed;
        dest = o;
    } else {
        const abs = cwd.realPathFileAlloc(ctx.io, path, ctx.gpa) catch |e| {
            safe_text.warn(ctx, "{s}: {s}", .{ path, @errorName(e) });
            return .failed;
        };
        defer ctx.gpa.free(abs);
        uri = thumb.fileUri(ctx.gpa, abs) catch {
            safe_text.warn(ctx, "out of memory", .{});
            return .failed;
        };
        const name = thumb.fileName(uri);
        dest = std.fmt.bufPrint(result_buf, "{s}/{s}", .{ cache, name }) catch {
            safe_text.warn(ctx, "{s}: thumbnail path too long", .{path});
            return .failed;
        };
        result.* = dest;
        if (!force) {
            if (cwd.readFileAlloc(ctx.io, dest, ctx.gpa, .limited(16 * 1024 * 1024))) |existing| {
                defer ctx.gpa.free(existing);
                if (thumb.isCurrent(existing[0..@min(existing.len, 64 * 1024)], mtime)) return .current;
            } else |_| {}
        }
    }
    if (output != null) result.* = dest;

    const loaded = image.load.fromFile(ctx.gpa, ctx.io, path) catch |e| {
        safe_text.warn(ctx, "{s}: {s}", .{ path, image.load.describe(e) });
        return .failed;
    };
    defer loaded.pixels.deinit(ctx.gpa);
    const sw: u32 = @intCast(loaded.pixels.width);
    const sh: u32 = @intCast(loaded.pixels.height);
    const longest = pixels orelse size.pixels();
    const target = image.scale.fit(sw, sh, longest, longest);
    var small: ?[]u8 = null;
    defer if (small) |b| ctx.gpa.free(b);
    var px: []const u8 = loaded.pixels.rgba;
    if (target.width < sw or target.height < sh) {
        small = image.scale.shrink(ctx.gpa, px, sw, sh, target.width, target.height) catch {
            safe_text.warn(ctx, "{s}: out of memory", .{path});
            return .failed;
        };
        px = small.?;
    }
    var mtime_text: [24]u8 = undefined;
    var size_text: [24]u8 = undefined;
    const mt = std.fmt.bufPrint(&mtime_text, "{d}", .{mtime}) catch unreachable;
    const sz = std.fmt.bufPrint(&size_text, "{d}", .{st.size}) catch unreachable;
    var w_text: [16]u8 = undefined;
    var h_text: [16]u8 = undefined;
    const wt = std.fmt.bufPrint(&w_text, "{d}", .{sw}) catch unreachable;
    const ht = std.fmt.bufPrint(&h_text, "{d}", .{sh}) catch unreachable;
    const text = [_]image.png_write.Text{
        .{ .key = "Thumb::URI", .value = uri },
        .{ .key = "Thumb::MTime", .value = mt },
        .{ .key = "Thumb::Size", .value = sz },
        .{ .key = "Thumb::Image::Width", .value = wt },
        .{ .key = "Thumb::Image::Height", .value = ht },
        .{ .key = "Software", .value = "util-terminal ithumb" },
    };
    const png = image.png_write.encode(ctx.gpa, px, target.width, target.height, if (output == null) &text else &.{}, image.png_write.isOpaque(px)) catch {
        safe_text.warn(ctx, "{s}: cannot make the thumbnail", .{path});
        return .failed;
    };
    defer ctx.gpa.free(png);

    // Written under another name and renamed, so a reader never sees half a file.
    var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer arena.deinit();
    // A thumbnail in the cache is private (Thumbnail Managing Standard, 6.1
    // Permissions: files 600, directories 700), whatever the folder's mode
    // and the umask; one written with --output is an ordinary file.
    const permissions: Io.File.Permissions = if (output == null) .fromMode(0o600) else .default_file;
    job.writeBeside(ctx.io, arena.allocator(), dest, png, true, permissions) catch |e| {
        safe_text.warn(ctx, "{s}: cannot write ({s})", .{ dest, @errorName(e) });
        return .failed;
    };
    return .made;
}

test "help names every option" {
    inline for (.{ "--size", "--force", "--output", "--pixels", "--json" }) |o| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, o) != null);
    }
}

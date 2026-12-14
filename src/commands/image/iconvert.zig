// SPDX-License-Identifier: GPL-2.0-or-later
//! iconvert: write images in another format. The originals are never changed.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const image = root.media.image;
const convert = image.convert;
const job = @import("../convert_job.zig");

const help_text =
    \\Usage: iconvert [OPTION]... FILE...
    \\Write each image in another format. The originals are never changed.
    \\
    \\  -t, --to=FORMAT        png, jpg, webp, gif, bmp, tiff, qoi or ppm
    \\                           (default: by the name given with --output,
    \\                           else png)
    \\  -o, --output=FILE      write to FILE (one input only)
    \\  -d, --output-dir=DIR   write into DIR
    \\  -q, --quality=N        1-100 for jpg and webp (default 90)
    \\  -L, --lossless         webp without loss
    \\  -b, --background=HEX   colour put behind see-through parts for jpg, bmp
    \\                           and ppm (default ffffff)
    \\  -f, --force            replace files that exist
    \\      --json-in          files from JSON records on stdin
    \\  -h, --help             display this help and exit
    \\      --version          output version information and exit
    \\
    \\Without --output, the result is the input's name with the new extension,
    \\and its name is printed. Reads the formats iinfo does. PNG needs nothing
    \\else; the other formats need ffmpeg. Turned photos are made upright, and
    \\metadata (camera, place, date) is not copied. An animation gives its
    \\first picture.
    \\
    \\Exit status: 0 success; 1 something could not be converted; 2 usage error;
    \\3 ffmpeg is missing; 130 interrupted.
    \\
    \\Examples:
    \\  iconvert -t jpg -q 80 *.png
    \\  iconvert -o photo.webp photo.tiff
    \\  iconvert -t jpg -b 000000 -d out logo.png
    \\
    \\See iconvert(1) in the manual (man iconvert).
    \\
;

const Settings = struct {
    options: convert.Options = .{ .format = .png },
    background: [3]u8 = .{ 255, 255, 255 },
    force: bool = false,
};

pub fn main(ctx: cli.Context) u8 {
    var s: Settings = .{};
    var format: ?convert.Format = null;
    var quality: ?u8 = null;
    var output: ?[]const u8 = null;
    var directory: ?[]const u8 = null;

    var json_in = false;
    var p = getopt.Parser.init(ctx, "ht:o:d:q:Lb:f", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "to", .arg = .required, .id = 't' },
        .{ .name = "output", .arg = .required, .id = 'o' },
        .{ .name = "output-dir", .arg = .required, .id = 'd' },
        .{ .name = "quality", .arg = .required, .id = 'q' },
        .{ .name = "lossless", .id = 'L' },
        .{ .name = "background", .arg = .required, .id = 'b' },
        .{ .name = "force", .id = 'f' },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 1,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "iconvert (util-terminal) " ++ root.version ++ "\n")) 0 else 1,
            't' => format = convert.Format.fromExtension(o.arg.?) orelse {
                getopt.usageError(ctx, "invalid format: '{s}' (use png, jpg, webp, gif, bmp, tiff, qoi or ppm)", .{o.arg.?});
                return 2;
            },
            'o' => output = o.arg.?,
            'd' => directory = o.arg.?,
            'q' => {
                const n = std.fmt.parseInt(u8, o.arg.?, 10) catch 0;
                if (n < 1 or n > 100) {
                    getopt.usageError(ctx, "invalid quality: '{s}'", .{o.arg.?});
                    return 2;
                }
                quality = n;
            },
            'L' => s.options.lossless = true,
            'b' => s.background = convert.parseColour(o.arg.?) orelse {
                getopt.usageError(ctx, "invalid colour: '{s}' (use six hexadecimal digits)", .{o.arg.?});
                return 2;
            },
            'f' => s.force = true,
            else => unreachable,
        },
    };
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    const inputs = switch (root.pipeline.operands(ctx, named.allocator(), p.operands.items, json_in, .{ .changes_files = true })) {
        .files => |list| list,
        .exit => |code| return code,
    };
    if (inputs.len == 0) {
        getopt.usageError(ctx, "missing file operand", .{});
        return 2;
    }
    if (output != null and (inputs.len > 1 or directory != null)) {
        getopt.usageError(ctx, "--output takes one input and no --output-dir", .{});
        return 2;
    }
    // Neither end is a stream here, and a file called "-" helps no one.
    var stream = std.mem.eql(u8, output orelse "", "-");
    for (inputs) |in| stream = stream or std.mem.eql(u8, in, "-");
    if (stream) {
        getopt.usageError(ctx, "'-' is not supported: name the files", .{});
        return 2;
    }
    if (format == null) {
        format = .png;
        if (output) |name| {
            const ext = std.fs.path.extension(name);
            format = convert.Format.fromExtension(if (ext.len > 1) ext[1..] else "") orelse {
                getopt.usageError(ctx, "cannot tell the format from '{s}'; say it with --to", .{name});
                return 2;
            };
        }
    }
    s.options.format = format.?;
    if (quality) |q| {
        if (!format.?.hasQuality()) {
            getopt.usageError(ctx, "--quality is for jpg and webp", .{});
            return 2;
        }
        s.options.quality = q;
    }
    if (s.options.lossless and format.? != .webp) {
        getopt.usageError(ctx, "--lossless is for webp", .{});
        return 2;
    }

    job.catchInterrupt();
    var status: u8 = 0;
    // A result may not be one of the inputs, or one result another.
    var claims: job.Claims = .init(ctx, inputs);
    defer claims.deinit(ctx);
    for (inputs) |input| {
        var arena_state: std.heap.ArenaAllocator = .init(ctx.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const target = output orelse (job.outputName(arena, input, directory, @tagName(format.?)) catch return 1);
        const rc = one(ctx, arena, &claims, input, target, s, output == null) catch 1;
        if (rc == 3 or rc == 130) return rc;
        status = @max(status, rc);
        if (job.wasInterrupted()) return 130;
    }
    return status;
}

fn one(ctx: cli.Context, arena: Allocator, claims: *job.Claims, input: []const u8, target: []const u8, s: Settings, announce: bool) !u8 {
    if (!job.mayWrite(ctx, claims.*, input, target, s.force)) return 1;
    const loaded = image.load.fromFile(ctx.gpa, ctx.io, input) catch |e| {
        safe_text.warn(ctx, "{s}: {s}", .{ input, image.load.describe(e) });
        return 1;
    };
    defer loaded.pixels.deinit(ctx.gpa);
    const px = loaded.pixels;
    const format = s.options.format;
    if (format.flattens()) convert.flatten(px.rgba, s.background);
    const partial = try job.partialName(arena, target, @tagName(format));

    if (format == .png) {
        const png = image.png_write.encode(ctx.gpa, px.rgba, @intCast(px.width), @intCast(px.height), &.{}, image.png_write.isOpaque(px.rgba)) catch {
            safe_text.warn(ctx, "{s}: cannot encode the result", .{input});
            return 1;
        };
        defer ctx.gpa.free(png);
        Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = partial, .data = png, .flags = .{ .exclusive = true } }) catch {
            safe_text.warn(ctx, "{s}: cannot be written", .{target});
            return 1;
        };
    } else {
        const url = try std.fmt.allocPrint(arena, "file:{s}", .{partial});
        const args = try convert.argv(arena, url, px.width, px.height, s.options);
        switch (job.ffmpeg(ctx, .{ .argv = args, .input = input, .feed = px.rgba })) {
            .done => {},
            .failed => {
                job.discard(ctx.io, partial);
                safe_text.warn(ctx, "{s}: could not be converted", .{input});
                return 1;
            },
            .no_ffmpeg => return 3,
            .interrupted => {
                job.discard(ctx.io, partial);
                return 130;
            },
        }
    }
    if (!job.publish(ctx, partial, target, s.force)) return 1;
    claims.wrote(ctx, target);
    if (announce) {
        var buf: [1024]u8 = undefined;
        var out = Io.File.stdout().writerStreaming(ctx.io, &buf);
        try safe_text.writeLine(&out.interface, target, safe_text.stdoutIsTerminal(ctx));
        try out.interface.flush();
    }
    return 0;
}

test "help text names every option" {
    inline for (.{ "--to", "--output", "--output-dir", "--quality", "--lossless", "--background", "--force" }) |opt| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, opt) != null);
    }
}

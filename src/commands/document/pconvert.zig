// SPDX-License-Identifier: GPL-2.0-or-later
//! pconvert: PDF pages to text or PNG files, and images to a PDF. Frontend
//! over `media/document`. Never replaces a file unless told to.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const job = @import("../convert_job.zig");
const getopt = core.getopt;
const pdf = @import("pdf");
const root = @import("../../root.zig");
const document = root.media.document;
const image = root.media.image;
const input = document.input;
const raster = document.raster;

const help_text =
    \\Usage: pconvert [OPTION]... FILE...
    \\Convert PDF files to text or to PNG pictures, or images to a PDF.
    \\FILE '-' reads standard input.
    \\
    \\  -t, --to=FORMAT       text, png or pdf (default: by the name given with
    \\                          --output, else text)
    \\  -o, --output=FILE     write to FILE; '-' is standard output
    \\  -d, --output-dir=DIR  png: write the pictures into DIR
    \\  -p, --pages=RANGE     text, png: only these pages: N, N-M, N- or -M
    \\  -r, --dpi=N           png, pdf: pixels to the inch (10-1200, default 150)
    \\  -f, --force           replace files that exist
    \\      --password=PW     password of encrypted files (visible to other
    \\                          users in the process list)
    \\      --password-file=F read the password from the first line of F
    \\      --json-in         files from JSON records on stdin
    \\  -h, --help            display this help and exit
    \\      --version         output version information and exit
    \\
    \\text  goes to standard output unless --output is given; each page ends with
    \\      a form feed (on a terminal, a blank line separates pages).
    \\png   one file a page, NAME-PAGE.png next to NAME.pdf, and the names are
    \\      printed. --output names the file when there is only one page. A page
    \\      is at most 12 megapixels.
    \\pdf   one page for each image, in the order given; needs --output. JPEG
    \\      files are stored as they are. If an image cannot be used, nothing is
    \\      written.
    \\
    \\Exit status: 0 success; 1 something could not be read, converted or
    \\written; 2 usage error; 4 output error.
    \\
    \\Examples:
    \\  pconvert manual.pdf > manual.txt
    \\  pconvert -t png -p1 -d covers book.pdf
    \\  pconvert -o scans.pdf page1.jpg page2.jpg
    \\
    \\See pconvert(1) in the manual (man pconvert).
    \\
;

const Format = enum { text, png, pdf };

/// The format a name given with --output asks for.
fn formatFor(path: []const u8) ?Format {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".txt")) return .text;
    if (std.ascii.eqlIgnoreCase(ext, ".png")) return .png;
    if (std.ascii.eqlIgnoreCase(ext, ".pdf")) return .pdf;
    return null;
}

/// NAME-PAGE.png, the page number padded to the width of the page count.
fn pngName(gpa: std.mem.Allocator, path: []const u8, dir: ?[]const u8, page: usize, pages: usize) ![]u8 {
    const stdin = std.mem.eql(u8, path, "-");
    const stem = if (stdin) "page" else std.fs.path.stem(path);
    const in = dir orelse if (stdin) "." else std.fs.path.dirname(path) orelse ".";
    var digits: usize = 1;
    var n = pages;
    while (n >= 10) : (n /= 10) digits += 1;
    const trimmed = std.mem.trimEnd(u8, in, "/");
    return std.fmt.allocPrint(gpa, "{s}/{s}-{d:0>[3]}.png", .{ trimmed, stem, page, digits });
}

/// A file being written, or standard output. The bytes go to a new file of
/// its own beside `path` (created exclusively, so no link is followed and no
/// file is touched), which is renamed onto `path` when the sink is closed
/// without trouble: an old file is kept whole if the new one cannot be
/// finished, and a link at `path` is replaced, not written through.
const Sink = struct {
    file: Io.File,
    path: []const u8,
    /// The unfinished file; empty for standard output. Owned.
    partial: []const u8 = "",
    force: bool = false,
    /// Set when a write failed: the unfinished file is then removed.
    failed: bool = false,

    /// Null after a diagnostic. `claims` holds the inputs and what has been
    /// written already in this run, none of which may be replaced, --force
    /// or not.
    fn open(ctx: cli.Context, claims: job.Claims, path: []const u8, force: bool) ?Sink {
        if (std.mem.eql(u8, path, "-")) return .{ .file = Io.File.stdout(), .path = path };
        if (!claims.mayWrite(ctx, path)) return null;
        if (!force) {
            // A link, even a dangling one, is something that exists.
            if (Io.Dir.cwd().statFile(ctx.io, path, .{ .follow_symlinks = false })) |_| {
                safe_text.warn(ctx, "{s}: exists (use --force to replace it)", .{path});
                return null;
            } else |_| {}
        }
        const partial = job.partialName(ctx.gpa, path, "tmp") catch return null;
        const file = Io.Dir.cwd().createFile(ctx.io, partial, .{ .exclusive = true }) catch |e| {
            safe_text.warn(ctx, "{s}: cannot write ({s})", .{ path, @errorName(e) });
            ctx.gpa.free(partial);
            return null;
        };
        return .{ .file = file, .path = path, .partial = partial, .force = force };
    }

    /// Finish the file: give it its name, or remove it after a failure.
    /// Whether it is in place.
    fn close(s: Sink, ctx: cli.Context, claims: *job.Claims) bool {
        if (s.partial.len == 0) return true;
        defer ctx.gpa.free(s.partial);
        s.file.close(ctx.io);
        if (s.failed) {
            job.discard(ctx.io, s.partial);
            return false;
        }
        if (!job.publish(ctx, s.partial, s.path, s.force)) return false;
        claims.wrote(ctx, s.path);
        return true;
    }
};

fn write(ctx: cli.Context, claims: *job.Claims, path: []const u8, force: bool, data: []const u8) bool {
    var sink = Sink.open(ctx, claims.*, path, force) orelse return false;
    sink.file.writeStreamingAll(ctx.io, data) catch |e| {
        safe_text.warn(ctx, "{s}: cannot write ({s})", .{ path, @errorName(e) });
        sink.failed = true;
    };
    return sink.close(ctx, claims);
}

const Options = struct {
    to: Format,
    output: ?[]const u8,
    dir: ?[]const u8,
    range: document.search.Range,
    dpi: u32,
    force: bool,
    password: []const u8,
};

/// The page count and, if asked, the text; null after a diagnostic.
fn open(ctx: cli.Context, o: Options, path: []const u8, bytes: []const u8, text: bool, form_feed: bool, trouble: *bool) ?document.print.Result {
    if (!text and document.book.looksLike(bytes)) {
        safe_text.warn(ctx, "{s}: books can only be converted to text", .{path});
        trouble.* = true;
        return null;
    }
    const got = document.print.run(ctx.gpa, .{
        .books = text,
        .bytes = bytes,
        .password = o.password,
        .range = o.range,
        .text = text,
        .form_feed = form_feed,
    }) catch {
        safe_text.warn(ctx, "{s}: out of memory", .{path});
        trouble.* = true;
        return null;
    };
    if (!input.succeeded(ctx, path, got.status)) {
        got.deinit(ctx.gpa);
        trouble.* = true;
        return null;
    }
    if (got.status.exited == document.print.page_failed) {
        safe_text.warn(ctx, "{s}: some pages could not be read", .{path});
        trouble.* = true;
    }
    if (o.range.first > got.pages) {
        safe_text.warn(ctx, "{s}: no page {d} (the document has {d})", .{ path, o.range.first, got.pages });
        got.deinit(ctx.gpa);
        trouble.* = true;
        return null;
    }
    return got;
}

fn toText(ctx: cli.Context, o: Options, files: []const []const u8) u8 {
    const dest = o.output orelse "-";
    const form_feed = !std.mem.eql(u8, dest, "-") or !(Io.File.stdout().isTty(ctx.io) catch false);
    var claims: job.Claims = .init(ctx, files);
    defer claims.deinit(ctx);
    var sink: ?Sink = null;
    var trouble = false;
    var printed = false;
    for (files) |path| {
        const bytes = input.read(ctx, path) orelse {
            trouble = true;
            continue;
        };
        defer ctx.gpa.free(bytes);
        const got = open(ctx, o, path, bytes, true, form_feed, &trouble) orelse continue;
        defer got.deinit(ctx.gpa);
        // Not opened before there is something to put in it.
        if (sink == null) sink = Sink.open(ctx, claims, dest, o.force) orelse return 1;
        if (printed and !form_feed) sink.?.file.writeStreamingAll(ctx.io, "\n") catch {
            sink.?.failed = true;
            _ = sink.?.close(ctx, &claims);
            return 4;
        };
        sink.?.file.writeStreamingAll(ctx.io, got.text) catch {
            sink.?.failed = true;
            _ = sink.?.close(ctx, &claims);
            return 4;
        };
        printed = true;
    }
    // The unfinished file is given its name, also when some input had
    // trouble; after a failed write it was removed above.
    if (sink) |*sk| {
        if (!sk.close(ctx, &claims)) trouble = true;
    }
    return @intFromBool(trouble);
}

fn toPng(ctx: cli.Context, o: Options, files: []const []const u8) u8 {
    const gpa = ctx.gpa;
    var fonts: std.heap.ArenaAllocator = .init(gpa);
    defer fonts.deinit();
    raster.loadFonts(ctx.io, fonts.allocator());
    // The inputs and the pictures written so far: two inputs of one name in
    // different folders must not replace each other's pages under --force.
    var claims: job.Claims = .init(ctx, files);
    defer claims.deinit(ctx);
    var trouble = false;
    for (files) |path| {
        const bytes = input.read(ctx, path) orelse {
            trouble = true;
            continue;
        };
        defer gpa.free(bytes);
        const got = open(ctx, o, path, bytes, false, false, &trouble) orelse continue;
        defer got.deinit(gpa);
        const end = @min(o.range.last, got.pages);
        if (o.output != null and end != o.range.first) {
            safe_text.warn(ctx, "{s}: --output takes one page; choose it with --pages", .{path});
            return 2;
        }
        var n = o.range.first;
        while (n <= end) : (n += 1) {
            const page = (raster.page(gpa, bytes, o.password, n - 1, .{ .dpi = o.dpi }) catch null) orelse {
                safe_text.warn(ctx, "{s}: page {d} could not be drawn", .{ path, n });
                trouble = true;
                continue;
            };
            defer page.deinit(gpa);
            // Within a row and a column of the limit: it was held to it.
            if (@as(usize, page.width + 1) * (page.height + 1) > raster.max_pixels)
                safe_text.warn(ctx, "{s}: page {d} is drawn at 12 megapixels, less than {d} dpi", .{ path, n, o.dpi });
            const png = image.png_write.encode(gpa, page.rgba, page.width, page.height, &.{}, true) catch {
                safe_text.warn(ctx, "{s}: page {d}: out of memory", .{ path, n });
                trouble = true;
                continue;
            };
            defer gpa.free(png);
            const name = if (o.output) |out| gpa.dupe(u8, out) else pngName(gpa, path, o.dir, n, got.pages);
            const dest = name catch return 1;
            defer gpa.free(dest);
            if (!write(ctx, &claims, dest, o.force, png)) {
                trouble = true;
                continue;
            }
            if (!std.mem.eql(u8, dest, "-")) {
                if (!cli.writeStdout(ctx.io, dest) or !cli.writeStdout(ctx.io, "\n")) return 4;
            }
        }
    }
    return @intFromBool(trouble);
}

fn toPdf(ctx: cli.Context, o: Options, files: []const []const u8) u8 {
    const gpa = ctx.gpa;
    var builder = pdf.compose.Builder.init(gpa, .{});
    defer builder.deinit();
    var trouble = false;
    for (files) |path| {
        const data = input.read(ctx, path) orelse {
            trouble = true;
            continue;
        };
        defer gpa.free(data);
        if (data.len > image.load.max_file_bytes) {
            safe_text.warn(ctx, "{s}: {s}", .{ path, image.load.describe(error.FileTooBig) });
            trouble = true;
            continue;
        }
        document.from_images.addPage(gpa, &builder, data, o.dpi) catch |e| {
            safe_text.warn(ctx, "{s}: {s}", .{ path, document.from_images.describe(e) });
            trouble = true;
        };
    }
    if (trouble) return 1;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    builder.write(&out.writer) catch |e| {
        safe_text.warn(ctx, "cannot make the document ({s})", .{@errorName(e)});
        return 1;
    };
    var claims: job.Claims = .init(ctx, files);
    defer claims.deinit(ctx);
    return if (write(ctx, &claims, o.output.?, o.force, out.written())) 0 else 1;
}

pub fn main(ctx: cli.Context) u8 {
    var to: ?Format = null;
    var output: ?[]const u8 = null;
    var dir: ?[]const u8 = null;
    var range: document.search.Range = .{};
    var ranged = false;
    var dpi: ?u32 = null;
    var force = false;
    var password: input.Password = .{};

    var json_in = false;
    var p = getopt.Parser.init(ctx, "ht:o:d:p:r:f", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "to", .arg = .required, .id = 't' },
        .{ .name = "output", .arg = .required, .id = 'o' },
        .{ .name = "output-dir", .arg = .required, .id = 'd' },
        .{ .name = "pages", .arg = .required, .id = 'p' },
        .{ .name = "dpi", .arg = .required, .id = 'r' },
        .{ .name = "force", .id = 'f' },
        .{ .name = "password", .arg = .required, .id = 1100 },
        .{ .name = "password-file", .arg = .required, .id = 1101 },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id, 'h' => return if (cli.writeStdout(ctx.io, help_text)) 0 else 4,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "pconvert (util-terminal) " ++ root.version ++ "\n")) 0 else 4,
            't' => to = std.meta.stringToEnum(Format, o.arg.?) orelse {
                getopt.usageError(ctx, "invalid format: '{s}' (use text, png or pdf)", .{o.arg.?});
                return 2;
            },
            'o' => output = o.arg.?,
            'd' => dir = o.arg.?,
            'p' => {
                range = document.search.Range.parse(o.arg.?) orelse {
                    getopt.usageError(ctx, "invalid page range: '{s}'", .{o.arg.?});
                    return 2;
                };
                ranged = true;
            },
            'r' => {
                const n = std.fmt.parseInt(u32, o.arg.?, 10) catch 0;
                if (n < 10 or n > 1200) {
                    getopt.usageError(ctx, "invalid dpi: '{s}'", .{o.arg.?});
                    return 2;
                }
                dpi = n;
            },
            'f' => force = true,
            1100 => password.text = o.arg.?,
            1101 => if (!password.fromFile(ctx, o.arg.?)) return 2,
            else => unreachable,
        },
    };
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    const files = switch (root.pipeline.operands(ctx, named.allocator(), p.operands.items, json_in, .{ .changes_files = true })) {
        .files => |list| list,
        .exit => |code| return code,
    };
    if (files.len == 0) {
        getopt.usageError(ctx, "missing file operand", .{});
        return 2;
    }
    const format = to orelse if (output) |out| formatFor(out) orelse .text else .text;
    const wrong: ?[]const u8 = if (dir != null and format != .png)
        "--output-dir is only for png"
    else if (dir != null and output != null)
        "--output and --output-dir exclude each other"
    else if (format == .pdf and output == null)
        "making a PDF needs --output"
    else if (format == .pdf and ranged)
        "--pages is not for pdf"
    else if (format == .text and dpi != null)
        "--dpi is not for text"
    else if (format == .png and output != null and files.len != 1)
        "--output takes one file when making png"
    else
        null;
    if (wrong) |why| {
        getopt.usageError(ctx, "{s}", .{why});
        return 2;
    }
    if (format != .text and std.mem.eql(u8, output orelse "", "-") and (Io.File.stdout().isTty(ctx.io) catch false)) {
        getopt.usageError(ctx, "not writing {s} data to a terminal", .{@tagName(format)});
        return 2;
    }

    const options: Options = .{
        .to = format,
        .output = output,
        .dir = dir,
        .range = range,
        .dpi = dpi orelse 150,
        .force = force,
        .password = password.get(),
    };
    return switch (options.to) {
        .text => toText(ctx, options, files),
        .png => toPng(ctx, options, files),
        .pdf => toPdf(ctx, options, files),
    };
}

test "help names every option" {
    inline for (.{ "--to", "--output", "--output-dir", "--pages", "--dpi", "--force", "--password-file" }) |o| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, o) != null);
    }
}

test "format follows the output name" {
    const t = std.testing;
    try t.expectEqual(Format.pdf, formatFor("a/b.PDF").?);
    try t.expectEqual(Format.png, formatFor("x.png").?);
    try t.expect(formatFor("-") == null);
}

test "picture names are padded to the page count" {
    const t = std.testing;
    const a = try pngName(t.allocator, "docs/book.pdf", null, 7, 120);
    defer t.allocator.free(a);
    try t.expectEqualStrings("docs/book-007.png", a);
    const b = try pngName(t.allocator, "-", "out/", 2, 3);
    defer t.allocator.free(b);
    try t.expectEqualStrings("out/page-2.png", b);
}

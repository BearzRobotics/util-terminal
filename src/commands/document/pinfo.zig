// SPDX-License-Identifier: GPL-2.0-or-later
//! pinfo: what a PDF says about itself. Frontend over `media/document`.

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const info = root.media.document.info;
const isolate = root.media.document.isolate;
const input = root.media.document.input;

const help_text =
    \\Usage: pinfo [OPTION]... FILE...
    \\Show what PDF files say about themselves: pages, sizes, title, author,
    \\dates, encryption, bookmarks, attachments, form fields and signatures.
    \\For an EPUB book: title, authors, language, publisher and chapters.
    \\Signatures are only counted, never verified. FILE '-' is standard input.
    \\
    \\  -a, --all                 list all the metadata: every Info key of a PDF
    \\                              (custom ones too) and its XMP; an EPUB's fields
    \\  -j, --json[=lines]        write a JSON array, one object per file
    \\      --password=PW         password of an encrypted file (visible to other
    \\                              users in the process list)
    \\      --password-file=F     read the password from the first line of F
    \\      --json-in             files from JSON records on stdin
    \\  -h, --help                display this help and exit
    \\      --version             output version information and exit
    \\
    \\Each file is parsed in a separate process (Linux). pdf-zig's security has
    \\not been independently reviewed.
    \\
    \\Exit status: 0 success; 1 a file could not be read; 2 usage error; 4
    \\output error.
    \\
    \\Examples:
    \\  pinfo report.pdf
    \\  pinfo -j *.pdf
    \\
    \\See pinfo(1) in the manual (man pinfo).
    \\
;

const Job = struct { path: []const u8, bytes: []const u8, password: []const u8, json: bool, all: bool = false };

/// Runs in the child.
fn work(job: Job, arena: std.mem.Allocator, w: *Io.Writer) u8 {
    const book = root.media.document.book;
    const entries: ?[]const root.media.meta.Entry = if (job.all) (root.media.document.meta.collect(arena, job.bytes, job.password) catch |e| return input.code(e)) else null;
    if (book.looksLike(job.bytes)) {
        const got = book.info(arena, job.bytes) catch |e| return input.code(e);
        (if (job.json) book.writeInfoJsonWith(w, job.path, got, entries) else book.writeInfo(w, job.path, got)) catch return input.out_of_memory;
        if (entries) |m| if (!job.json) root.media.meta.writeText(w, m, "  ") catch return input.out_of_memory;
        return 0;
    }
    const got = info.read(arena, job.bytes, job.password) catch |e| return input.code(e);
    (if (job.json) info.writeJsonWith(w, job.path, got, entries) else info.writeTextWith(w, job.path, got, entries)) catch return input.out_of_memory;
    return 0;
}

pub fn main(ctx: cli.Context) u8 {
    var as_json: ?root.pipeline.Json = null;
    var password: input.Password = .{};
    var json_in = false;
    var all = false;
    var p = getopt.Parser.init(ctx, "hja", &.{
        .{ .name = "all", .id = 'a' },
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "json", .arg = .optional, .id = 'j' },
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
            getopt.version_id => return if (cli.writeStdout(ctx.io, "pinfo (util-terminal) " ++ root.version ++ "\n")) 0 else 4,
            'a' => all = true,
            'j' => as_json = root.pipeline.jsonValue(ctx, o.arg) orelse return 2,
            1100 => password.text = o.arg.?,
            1101 => if (!password.fromFile(ctx, o.arg.?)) return 2,
            else => unreachable,
        },
    };
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    const files = switch (root.pipeline.operands(ctx, named.allocator(), p.operands.items, json_in, .{})) {
        .files => |list| list,
        .exit => |code| return code,
    };
    if (files.len == 0) {
        getopt.usageError(ctx, "missing file operand", .{});
        return 2;
    }
    var status: u8 = 0;
    var written: usize = 0;
    if (as_json == .array and !cli.writeStdout(ctx.io, "[")) return 4;
    for (files) |path| {
        const bytes = input.read(ctx, path) orelse {
            status = 1;
            continue;
        };
        defer ctx.gpa.free(bytes);
        const r = isolate.run(ctx.gpa, Job{ .path = path, .bytes = bytes, .password = password.get(), .json = as_json != null, .all = all }, work) catch {
            safe_text.warn(ctx, "out of memory", .{});
            return 1;
        };
        defer ctx.gpa.free(r.output);
        if (!input.succeeded(ctx, path, r.status)) {
            status = 1;
            continue;
        }
        const separator: []const u8 = if (written == 0) "" else if (as_json == .array) "," else if (as_json == .lines) "" else "\n";
        if (!cli.writeStdout(ctx.io, separator) or !cli.writeStdout(ctx.io, r.output)) return 4;
        if (as_json == .lines and !cli.writeStdout(ctx.io, "\n")) return 4;
        written += 1;
    }
    if (as_json == .array and !cli.writeStdout(ctx.io, "]\n")) return 4;
    return status;
}

test "help names every option" {
    inline for (.{ "--json", "--password=", "--password-file" }) |o| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, o) != null);
    }
}

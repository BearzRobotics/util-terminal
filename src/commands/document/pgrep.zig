// SPDX-License-Identifier: GPL-2.0-or-later
//! pgrep: search the text of PDF files. Frontend over `media/document`.
//! (procps has a `pgrep` that searches processes; see -Dprogram-prefix.)

const std = @import("std");
const Io = std.Io;
const core = @import("util_core");
const cli = core.cli;
const safe_text = @import("../../safe_text.zig");
const getopt = core.getopt;
const root = @import("../../root.zig");
const search = root.media.document.search;
const isolate = root.media.document.isolate;
const input = root.media.document.input;
const safe = root.media.document.text;

const help_text =
    \\Usage: pgrep [OPTION]... PATTERN FILE|DIRECTORY...
    \\Print the lines of PDF files that match PATTERN, each after its page
    \\number. Lines are lines of the page's text in reading order, so a phrase
    \\broken over two lines is not found. In an EPUB book the number is the
    \\chapter's, a line is a paragraph, and the JSON label is its title.
    \\
    \\  -E, --extended-regexp     PATTERN is an extended regular expression
    \\  -F, --fixed-strings       PATTERN is plain text
    \\                              (default: a basic regular expression)
    \\  -i, --ignore-case         ignore case (ASCII only with -F)
    \\  -v, --invert-match        the lines that do not match
    \\  -c, --count               print only the number of matching lines
    \\  -l, --files-with-matches  print only the names of files that match
    \\  -q, --quiet               print nothing; the status says
    \\  -H, --with-filename       name the file on every line (the default with
    \\  -h, --no-filename           several files or a directory)
    \\  -p, --pages=RANGE         only these pages: N, N-M, N- or -M
    \\  -r, --recursive           search the .pdf and .epub files below
    \\      --meta=KEY[=TEXT]     only files with some metadata entry named KEY
    \\                              (ignoring case; * stands for any characters;
    \\                              group:KEY names the group: info, xmp, epub) and,
    \\                              with TEXT, a value that holds TEXT; --meta=KEY
    \\                              needs only the key and --meta==TEXT any key;
    \\                              repeat for more (pinfo --all lists them)
    \\      --meta-text=TEXT      only files with some metadata value holding TEXT
    \\  -j, --json[=lines]        write a JSON array of
    \\                              {"path","page","label","line","text",
    \\                              "start","end"}
    \\      --password=PW         password of encrypted files (visible to other
    \\                              users in the process list)
    \\      --password-file=F     read the password from the first line of F
    \\      --json-in             files from JSON records on stdin
    \\      --help                display this help and exit
    \\      --version             output version information and exit
    \\
    \\Exit status: 0 a line matched; 1 none did; 2 usage error or a file or
    \\page could not be read; 4 output error.
    \\
    \\Examples:
    \\  pgrep -i 'annual report' report.pdf
    \\  pgrep -rl -E 'invoice [0-9]+' ~/Documents
    \\  pgrep -p 1-3 -F 'Abstract' paper.pdf
    \\
    \\See pgrep(1) in the manual (man pgrep).
    \\
;

const Mode = enum { lines, count, names, quiet };

const Job = struct {
    path: []const u8,
    bytes: []const u8,
    password: []const u8,
    pattern: *const search.Pattern,
    range: search.Range,
    invert: bool,
    mode: Mode,
    json: bool,
    /// One record a line instead of an array.
    json_lines: bool = false,
    name: bool,
    /// `--meta` and `--meta-text`: a file must meet each before it is searched.
    queries: []const root.media.meta.Query = &.{},
};

/// Child exit codes beside those of `input`.
const matched: u8 = 0;
const none: u8 = 1;
const page_failed: u8 = 2;
const matched_page_failed: u8 = 3;

const Sink = struct {
    job: Job,
    w: *Io.Writer,
    count: usize = 0,
    failed: bool = false,

    pub fn match(s: *Sink, m: search.Match) bool {
        s.count += 1;
        if (s.job.mode == .names or s.job.mode == .quiet) return false;
        if (s.job.mode == .lines) s.write(m) catch {
            s.failed = true;
            return false;
        };
        return true;
    }

    fn write(s: *Sink, m: search.Match) Io.Writer.Error!void {
        const w = s.w;
        if (s.job.json) {
            if (!s.job.json_lines and s.count > 1) try w.writeByte(',');
            try w.writeByte('{');
            try root.pipeline.writePath(w, s.job.path);
            try w.print(",\"page\":{d},\"label\":", .{m.page});
            try core.json.writeString(w, m.label);
            try w.print(",\"line\":{d},\"text\":", .{m.line});
            try core.json.writeString(w, m.text);
            try w.print(",\"start\":{d},\"end\":{d}}}", .{ m.start, m.end });
            if (s.job.json_lines) try w.writeByte('\n');
            return;
        }
        if (s.job.name) {
            try safe.writeSafe(w, s.job.path);
            try w.writeByte(':');
        }
        try w.print("{d}:", .{m.page});
        try safe.writeSafe(w, m.text);
        try w.writeByte('\n');
    }
};

/// Runs in the child.
fn work(job: Job, arena: std.mem.Allocator, w: *Io.Writer) u8 {
    if (job.queries.len > 0) {
        const entries = root.media.document.meta.collect(arena, job.bytes, job.password) catch |e| return input.code(e);
        if (!root.media.meta.matchesAll(entries, job.queries)) return none;
    }
    var sink: Sink = .{ .job = job, .w = w };
    const report = search.search(arena, job.bytes, job.password, job.pattern, job.range, job.invert, &sink) catch |e| return input.code(e);
    if (sink.failed) return input.out_of_memory;
    switch (job.mode) {
        .names => if (sink.count > 0) {
            safe.writeSafe(w, job.path) catch return input.out_of_memory;
            w.writeByte('\n') catch return input.out_of_memory;
        },
        .count => {
            if (job.name) {
                safe.writeSafe(w, job.path) catch return input.out_of_memory;
                w.writeByte(':') catch return input.out_of_memory;
            }
            w.print("{d}\n", .{sink.count}) catch return input.out_of_memory;
        },
        .lines, .quiet => {},
    }
    if (report.failed_pages > 0) return if (sink.count > 0) matched_page_failed else page_failed;
    return if (sink.count > 0) matched else none;
}

const Run = struct {
    ctx: cli.Context,
    job: Job,
    any: bool = false,
    trouble: bool = false,
    output_failed: bool = false,
    json_written: bool = false,

    fn file(r: *Run, path: []const u8) void {
        const bytes = input.read(r.ctx, path) orelse {
            r.trouble = true;
            return;
        };
        defer r.ctx.gpa.free(bytes);
        var job = r.job;
        job.path = path;
        job.bytes = bytes;
        const res = isolate.run(r.ctx.gpa, job, work) catch {
            safe_text.warn(r.ctx, "{s}: out of memory", .{path});
            r.trouble = true;
            return;
        };
        defer r.ctx.gpa.free(res.output);
        if (!input.succeeded(r.ctx, path, res.status)) {
            r.trouble = true;
            return;
        }
        const c = res.status.exited;
        if (c == matched or c == matched_page_failed) r.any = true;
        if (c == page_failed or c == matched_page_failed) {
            safe_text.warn(r.ctx, "{s}: some pages could not be read", .{path});
            r.trouble = true;
        }
        if (res.output.len == 0) return;
        if (job.json and !job.json_lines and job.mode == .lines) {
            if (r.json_written and !cli.writeStdout(r.ctx.io, ",")) r.output_failed = true;
            r.json_written = true;
        }
        if (!cli.writeStdout(r.ctx.io, res.output)) r.output_failed = true;
    }

    fn directory(r: *Run, path: []const u8) void {
        const names = pdfNames(r.ctx, path, &r.trouble) catch {
            safe_text.warn(r.ctx, "{s}: cannot list the directory", .{path});
            r.trouble = true;
            return;
        };
        defer {
            for (names) |n| r.ctx.gpa.free(n);
            r.ctx.gpa.free(names);
        }
        for (names) |n| {
            if (r.output_failed or (r.job.mode == .quiet and r.any)) return;
            r.file(n);
        }
    }
};

/// The .pdf and .epub files below `path`, sorted. Links are not followed.
/// A folder below that cannot be read is named and passed over, with `trouble` set.
fn pdfNames(ctx: cli.Context, path: []const u8, trouble: *bool) ![][]u8 {
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |n| ctx.gpa.free(n);
        names.deinit(ctx.gpa);
    }
    var dir = try Io.Dir.cwd().openDir(ctx.io, path, .{ .iterate = true });
    defer dir.close(ctx.io);
    var walker = try dir.walkSelectively(ctx.gpa);
    defer walker.deinit();
    const prefix = std.mem.trimEnd(u8, path, "/");
    while (try walker.next(ctx.io)) |entry| {
        if (entry.kind == .directory) {
            walker.enter(ctx.io, entry) catch {
                safe_text.warn(ctx, "{s}/{s}: cannot list the directory", .{ prefix, entry.path });
                trouble.* = true;
            };
            continue;
        }
        if (entry.kind != .file) continue;
        if (!std.ascii.endsWithIgnoreCase(entry.basename, ".pdf") and !std.ascii.endsWithIgnoreCase(entry.basename, ".epub")) continue;
        const full = try std.fmt.allocPrint(ctx.gpa, "{s}/{s}", .{ prefix, entry.path });
        errdefer ctx.gpa.free(full);
        try names.append(ctx.gpa, full);
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return names.toOwnedSlice(ctx.gpa);
}

pub fn main(ctx: cli.Context) u8 {
    var syntax: search.Syntax = .basic;
    var ignore_case = false;
    var invert = false;
    var mode: Mode = .lines;
    var recursive = false;
    var json = false;
    var json_lines = false;
    var with_name: ?bool = null;
    var range: search.Range = .{};
    var password: input.Password = .{};
    var json_in = false;
    var queries: [16]root.media.meta.Query = undefined;
    var n_queries: usize = 0;
    var p = getopt.Parser.init(ctx, "EFivclqHhp:rj", &.{
        .{ .name = "json-in", .id = root.pipeline.json_in_id },
        .{ .name = "extended-regexp", .id = 'E' },
        .{ .name = "fixed-strings", .id = 'F' },
        .{ .name = "ignore-case", .id = 'i' },
        .{ .name = "invert-match", .id = 'v' },
        .{ .name = "count", .id = 'c' },
        .{ .name = "files-with-matches", .id = 'l' },
        .{ .name = "quiet", .id = 'q' },
        .{ .name = "with-filename", .id = 'H' },
        .{ .name = "no-filename", .id = 'h' },
        .{ .name = "pages", .arg = .required, .id = 'p' },
        .{ .name = "recursive", .id = 'r' },
        .{ .name = "json", .arg = .optional, .id = 'j' },
        .{ .name = "password", .arg = .required, .id = 1100 },
        .{ .name = "password-file", .arg = .required, .id = 1101 },
        .{ .name = "meta", .arg = .required, .id = 1102 },
        .{ .name = "meta-text", .arg = .required, .id = 1103 },
    });
    defer p.deinit();
    while (true) switch (p.next()) {
        .done => break,
        .bad => return 2,
        .opt => |o| switch (o.id) {
            root.pipeline.json_in_id => json_in = true,
            getopt.help_id => return if (cli.writeStdout(ctx.io, help_text)) 0 else 4,
            getopt.version_id => return if (cli.writeStdout(ctx.io, "pgrep (util-terminal) " ++ root.version ++ "\n")) 0 else 4,
            'E' => syntax = .extended,
            'F' => syntax = .fixed,
            'i' => ignore_case = true,
            'v' => invert = true,
            'c' => mode = .count,
            'l' => mode = .names,
            'q' => mode = .quiet,
            'H' => with_name = true,
            'h' => with_name = false,
            'p' => range = search.Range.parse(o.arg.?) orelse {
                getopt.usageError(ctx, "invalid page range: '{s}'", .{o.arg.?});
                return 2;
            },
            'r' => recursive = true,
            'j' => {
                const format = root.pipeline.jsonValue(ctx, o.arg) orelse return 2;
                json = true;
                json_lines = format == .lines;
            },
            1100 => password.text = o.arg.?,
            1101 => if (!password.fromFile(ctx, o.arg.?)) return 2,
            1102, 1103 => {
                const q: root.media.meta.Query = if (o.id == 1102)
                    root.media.meta.parseQuery(o.arg.?) orelse {
                        getopt.usageError(ctx, "--meta needs KEY, KEY=TEXT or =TEXT", .{});
                        return 2;
                    }
                else if (o.arg.?.len == 0) {
                    getopt.usageError(ctx, "--meta-text needs some text", .{});
                    return 2;
                } else .{ .value = o.arg.? };
                if (n_queries == queries.len) {
                    getopt.usageError(ctx, "at most {d} --meta terms", .{queries.len});
                    return 2;
                }
                queries[n_queries] = q;
                n_queries += 1;
            },
            else => unreachable,
        },
    };
    var named: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer named.deinit();
    var operands: []const []const u8 = p.operands.items;
    // With --json-in the one operand is the pattern.
    if (json_in and operands.len > 0) {
        const files = switch (root.pipeline.operands(ctx, named.allocator(), operands[1..], true, .{ .nothing = 1 })) {
            .files => |list| list,
            .exit => |code| return code,
        };
        operands = std.mem.concat(named.allocator(), []const u8, &.{ operands[0..1], files }) catch return 4;
    }
    if (operands.len < 2) {
        getopt.usageError(ctx, "missing {s} operand", .{if (operands.len == 0) "PATTERN" else "FILE"});
        return 2;
    }
    if (json and mode != .lines) {
        getopt.usageError(ctx, "--json cannot be combined with -c, -l or -q", .{});
        return 2;
    }
    var pattern = search.Pattern.init(ctx.gpa, operands[0], syntax, ignore_case) catch |e| {
        if (e == error.BadPattern) safe_text.warn(ctx, "invalid pattern: '{s}'", .{operands[0]}) else safe_text.warn(ctx, "out of memory", .{});
        return 2;
    };
    defer pattern.deinit(ctx.gpa);

    var run: Run = .{ .ctx = ctx, .job = .{
        .path = "",
        .bytes = "",
        .password = password.get(),
        .pattern = &pattern,
        .range = range,
        .invert = invert,
        .mode = mode,
        .json = json,
        .json_lines = json_lines,
        .name = with_name orelse (operands.len > 2 or recursive),
        .queries = queries[0..n_queries],
    } };
    if (json and !json_lines and !cli.writeStdout(ctx.io, "[")) return 4;
    for (operands[1..]) |path| {
        if (run.output_failed or (mode == .quiet and run.any)) break;
        const is_dir = !std.mem.eql(u8, path, "-") and
            if (Io.Dir.cwd().statFile(ctx.io, path, .{})) |st| st.kind == .directory else |_| false;
        if (!is_dir) {
            run.file(path);
        } else if (recursive) {
            run.directory(path);
        } else {
            safe_text.warn(ctx, "{s}: is a directory (use -r)", .{path});
            run.trouble = true;
        }
    }
    if (json and !json_lines and !cli.writeStdout(ctx.io, "]\n")) return 4;
    if (run.output_failed) return 4;
    // As grep: with -q a match wins over trouble elsewhere.
    if (mode == .quiet and run.any) return 0;
    if (run.trouble) return 2;
    return if (run.any) 0 else 1;
}

test "help names every option" {
    inline for (.{ "--extended-regexp", "--fixed-strings", "--ignore-case", "--invert-match", "--count", "--files-with-matches", "--quiet", "--with-filename", "--no-filename", "--pages", "--recursive", "--json", "--password-file", "--meta", "--meta-text" }) |o| {
        try std.testing.expect(std.mem.indexOf(u8, help_text, o) != null);
    }
}

// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Finding the things in terminal output that one wants to take elsewhere:
//! URLs, paths, hashes and the like. Also the labels they are picked by.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum { url, email, ip, path, hash, number, word, line };

pub const Kinds = std.EnumSet(Kind);

pub const default_kinds = Kinds.initMany(&.{ .url, .email, .ip, .path, .hash });

/// A place in one line, in bytes.
pub const Span = struct { start: usize, end: usize, kind: Kind };

/// Add the spans of `line` that are of a wanted kind, left to right.
pub fn find(gpa: Allocator, line: []const u8, kinds: Kinds, out: *std.ArrayList(Span)) Allocator.Error!void {
    if (kinds.contains(.line)) {
        const start = line.len - std.mem.trimStart(u8, line, " \t").len;
        const end = std.mem.trimEnd(u8, line, " \t").len;
        if (end > start) try out.append(gpa, .{ .start = start, .end = end, .kind = .line });
        return;
    }
    var i: usize = 0;
    while (i < line.len) {
        if (separates(line, i)) |n| {
            i += n;
            continue;
        }
        var end = i + 1;
        while (end < line.len and separates(line, end) == null) end += 1;
        if (classify(line[i..end], kinds)) |s| try out.append(gpa, .{ .start = i + s.start, .end = i + s.end, .kind = s.kind });
        i = end;
    }
}

/// The length of a separator at `i`: spaces, quotes, angle brackets, pipes
/// and the box-drawing characters that programs frame text with.
fn separates(line: []const u8, i: usize) ?usize {
    switch (line[i]) {
        ' ', '\t', '"', '\'', '`', '<', '>', '|' => return 1,
        // U+2500..U+259F are E2 94..96 xx.
        0xE2 => if (i + 2 < line.len and line[i + 1] >= 0x94 and line[i + 1] <= 0x96) return 3,
        else => {},
    }
    return null;
}

/// What one run of text without separators holds, if anything wanted.
fn classify(token: []const u8, kinds: Kinds) ?Span {
    var s: usize = 0;
    var e: usize = token.len;
    // Punctuation round about is the sentence's, not the thing's; a closing
    // bracket stays if its opening one is inside.
    while (s < e and std.mem.indexOfScalar(u8, "([{,;=", token[s]) != null) s += 1;
    e = trimEnd(token, s, e);
    if (e <= s) return null;
    if (kinds.contains(.word)) return .{ .start = s, .end = e, .kind = .word };

    if (urlStart(token[s..e])) |at| {
        const from = s + at;
        var to = e;
        // "**URL**" and "_URL_": the marks before it come after it too.
        var m = from;
        while (m > s and (token[m - 1] == '*' or token[m - 1] == '_') and to > from and token[to - 1] == token[m - 1]) {
            m -= 1;
            to -= 1;
        }
        // Brackets are judged by those inside the URL alone, so that the ")"
        // closing "[text](URL)" is left out.
        to = trimEnd(token, from, to);
        return if (kinds.contains(.url)) .{ .start = from, .end = to, .kind = .url } else null;
    }
    // "key=value": the value is what is wanted.
    if (std.mem.indexOfScalar(u8, token[s..e], '=')) |at| s += at + 1;
    // "1::" ends in what the sentence's punctuation would be taken for.
    if (std.mem.endsWith(u8, token[s..], "::") and isAddress(token[s..])) {
        return if (kinds.contains(.ip)) .{ .start = s, .end = token.len, .kind = .ip } else null;
    }
    // "sha256:HEX": the digest is what is wanted.
    if (std.mem.indexOfScalar(u8, token[s..e], ':')) |at| {
        const name = token[s .. s + at];
        if (name.len > 0 and name.len <= 12 and isAlnum(name) and isHash(token[s + at + 1 .. e])) s += at + 1;
    }
    const t = token[s..e];
    if (t.len == 0) return null;
    const kind: Kind = if (isEmail(t))
        .email
    else if (isAddress(t))
        .ip
    else if (isHash(t))
        .hash
    else if (isNumber(t))
        .number
    else if (isPath(t))
        .path
    else
        return null;
    return if (kinds.contains(kind)) .{ .start = s, .end = e, .kind = kind } else null;
}

/// Where `token[from..to]` ends without the punctuation that belongs to the
/// sentence; a closing bracket stays if its opening one is inside.
fn trimEnd(token: []const u8, from: usize, to: usize) usize {
    var e = to;
    // Counted once, then kept up as characters are given up: a long run of
    // closing brackets is not quadratic.
    const opened = [3]usize{ std.mem.count(u8, token[from..to], "("), std.mem.count(u8, token[from..to], "["), std.mem.count(u8, token[from..to], "{") };
    var closed = [3]usize{ std.mem.count(u8, token[from..to], ")"), std.mem.count(u8, token[from..to], "]"), std.mem.count(u8, token[from..to], "}") };
    while (e > from) {
        const c = token[e - 1];
        const kind: ?usize = switch (c) {
            ')' => 0,
            ']' => 1,
            '}' => 2,
            else => null,
        };
        const unmatched = if (kind) |k| opened[k] < closed[k] else std.mem.indexOfScalar(u8, ".,;:!?=", c) != null;
        if (!unmatched) break;
        if (kind) |k| closed[k] -= 1;
        e -= 1;
    }
    return e;
}

fn urlStart(t: []const u8) ?usize {
    if (std.mem.indexOf(u8, t, "://")) |at| {
        var start = at;
        while (start > 0 and (std.ascii.isAlphanumeric(t[start - 1]) or t[start - 1] == '+' or t[start - 1] == '-' or t[start - 1] == '.')) start -= 1;
        if (start < at and at + 3 < t.len) return start;
    }
    if (std.mem.startsWith(u8, t, "www.") and t.len > 6) return 0;
    if (std.mem.startsWith(u8, t, "mailto:") and t.len > 7) return 0;
    return null;
}

fn isEmail(t: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, t, '@') orelse return false;
    if (at == 0) return false;
    const domain = t[at + 1 ..];
    const dot = std.mem.lastIndexOfScalar(u8, domain, '.') orelse return false;
    if (dot == 0 or domain.len - dot < 3) return false;
    for (domain) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') return false;
    for (t[0..at]) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._%+-", c) == null) return false;
    return true;
}

/// IPv4, with a port or prefix length if there is one; IPv6 in full or with "::".
fn isAddress(t: []const u8) bool {
    var four = t;
    if (std.mem.indexOfAny(u8, t, ":/")) |at| {
        const rest = t[at + 1 ..];
        if (rest.len > 0 and isDigits(rest)) four = t[0..at];
    }
    var parts = std.mem.splitScalar(u8, four, '.');
    var n: usize = 0;
    while (parts.next()) |p| : (n += 1) {
        if (p.len == 0 or p.len > 3 or !isDigits(p)) break;
        if ((std.fmt.parseInt(u16, p, 10) catch 256) > 255) break;
    } else if (n == 4) return true;

    // An address on a link says which: "fe80::1%eth0".
    var v6 = t;
    if (std.mem.indexOfScalar(u8, t, '%')) |at| {
        if (at == 0 or at + 1 == t.len or !isAlnum(t[at + 1 ..])) return false;
        v6 = t[0..at];
    }
    const colons = std.mem.count(u8, v6, ":");
    const shortened = std.mem.indexOf(u8, v6, "::") != null;
    if (colons < 2 or (!shortened and colons != 7)) return false;
    var digits: usize = 0;
    for (v6) |c| {
        if (std.ascii.isHex(c)) digits += 1 else if (c != ':') return false;
    }
    // "::1" is the loopback; "::" alone is nothing.
    return digits >= (if (shortened) @as(usize, 1) else 2);
}

fn isDigits(t: []const u8) bool {
    for (t) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// A hash as git and the checksum tools write them.
fn isHash(t: []const u8) bool {
    // A range of commits: "a..b", "a...b".
    if (std.mem.indexOf(u8, t, "..")) |at| {
        const rest = std.mem.trimStart(u8, t[at + 2 ..], ".");
        if (t[at + 2 ..].len - rest.len > 1) return false;
        return isHash(t[0..at]) and isHash(rest);
    }
    if (t.len < 7 or t.len > 128) return false;
    var digit = false;
    var letter = false;
    for (t) |c| switch (c) {
        '0'...'9' => digit = true,
        'a'...'f' => letter = true,
        else => return false,
    };
    return digit and letter;
}

fn isAlnum(t: []const u8) bool {
    for (t) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    return true;
}

fn isNumber(t: []const u8) bool {
    return t.len >= 4 and isDigits(t);
}

fn isPath(t: []const u8) bool {
    // A compiler's "file:line:column".
    var name = t;
    var located = false;
    while (std.mem.lastIndexOfScalar(u8, name, ':')) |at| {
        if (at + 1 == name.len or !isDigits(name[at + 1 ..])) break;
        name = name[0..at];
        located = true;
    }
    var letters = false;
    for (name) |c| {
        if (std.ascii.isAlphabetic(c) or c >= 0x80) letters = true;
    }
    for ([_][]const u8{ "/", "./", "../", "~/" }) |lead| {
        if (std.mem.startsWith(u8, name, lead) and name.len > lead.len) return letters;
    }
    if (!letters) return false;
    const base = std.fs.path.basename(name);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.');
    const extension = if (dot) |d| d > 0 and d + 1 < base.len and base.len - d <= 9 else false;
    // Without a leading "/" or "./", ask for more than "and/or".
    const slashes = std.mem.count(u8, name, "/");
    if (slashes >= 2) return true;
    if (slashes == 1) return extension or located or std.mem.endsWith(u8, name, "/");
    return located and extension;
}

/// The letters labels are made of, those under the fingers first.
const alphabet = "asdfjklghqwertyuiopzxcvbnm";

pub const max_labels = alphabet.len * alphabet.len;

/// The label of item `index` of `count`: one letter when they all fit, else
/// two, so that no label begins another.
pub fn label(index: usize, count: usize, buf: *[2]u8) []const u8 {
    if (count <= alphabet.len) {
        buf[0] = alphabet[index];
        return buf[0..1];
    }
    buf[0] = alphabet[index / alphabet.len];
    buf[1] = alphabet[index % alphabet.len];
    return buf[0..2];
}

/// `line` without escape sequences and control characters, tabs opened out,
/// and anything that is not UTF-8 replaced.
pub fn clean(gpa: Allocator, line: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
    var i: usize = 0;
    var column: usize = 0;
    while (i < line.len) {
        const c = line[i];
        if (c == 0x1b) {
            i += escapeLength(line[i..]);
            continue;
        }
        if (c == '\t') {
            const n = 8 - column % 8;
            try out.appendNTimes(gpa, ' ', n);
            column += n;
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(c) catch 0;
        const code: ?u21 = if (n == 0 or i + n > line.len) null else std.unicode.utf8Decode(line[i..][0..n]) catch null;
        if (code) |cp| {
            if (cp >= 0x20 and !(cp >= 0x7f and cp < 0xa0)) {
                try out.appendSlice(gpa, line[i..][0..n]);
                column += 1;
            }
            i += n;
        } else {
            try out.append(gpa, '?');
            column += 1;
            i += 1;
        }
    }
}

/// Bytes of the escape sequence `s` starts with.
fn escapeLength(s: []const u8) usize {
    if (s.len < 2) return s.len;
    var i: usize = 2;
    switch (s[1]) {
        '[' => {
            while (i < s.len and (s[i] < 0x40 or s[i] > 0x7e)) i += 1;
            return @min(i + 1, s.len);
        },
        // OSC, DCS, APC and the like end at BEL or ESC \.
        ']', 'P', '_', '^', 'X' => {
            while (i < s.len) : (i += 1) {
                if (s[i] == 0x07) return i + 1;
                if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '\\') return i + 2;
            }
            return s.len;
        },
        '(', ')' => return @min(3, s.len),
        else => return 2,
    }
}

fn expectFound(line: []const u8, kinds: Kinds, wanted: []const []const u8) !void {
    const t = std.testing;
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(t.allocator);
    try find(t.allocator, line, kinds, &spans);
    try t.expectEqual(wanted.len, spans.items.len);
    for (spans.items, wanted) |s, w| try t.expectEqualStrings(w, line[s.start..s.end]);
}

test "what is found" {
    try expectFound("see https://example.org/a_(b)?q=1, or (www.example.org).", default_kinds, &.{ "https://example.org/a_(b)?q=1", "www.example.org" });
    try expectFound("href=https://x.test/ <a@b.example>", default_kinds, &.{ "https://x.test/", "a@b.example" });
    try expectFound("src/main.zig:12:5: error and/or /etc/hosts ./run --out=~/x", default_kinds, &.{ "src/main.zig:12:5", "/etc/hosts", "./run", "~/x" });
    try expectFound("commit 6434cf8 at 10.0.0.1:8080 and fe80::1 on 12:34:56", default_kinds, &.{ "6434cf8", "10.0.0.1:8080", "fe80::1" });
    try expectFound("deadbeef 1234567 999.1.1.1 // a / b", default_kinds, &.{});
    try expectFound("│ build.zig:3 │", default_kinds, &.{"build.zig:3"});
}

test "loopback, zones, prefixed digests and ranges" {
    try expectFound("::1 and 1:: and fe80::1%eth0", default_kinds, &.{ "::1", "1::", "fe80::1%eth0" });
    try expectFound("a1b2c3d..e4f5a6b x", default_kinds, &.{"a1b2c3d..e4f5a6b"});
    try expectFound("sha256:9f86d081884c7d659a2feaa0c55ad015", default_kinds, &.{"9f86d081884c7d659a2feaa0c55ad015"});
}

test "a long run of closing brackets is trimmed in one pass" {
    const t = std.testing;
    var line: [200_000]u8 = undefined;
    line[0] = 'x';
    @memset(line[1..], ')');
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(t.allocator);
    try find(t.allocator, &line, default_kinds, &spans);
}

test "kinds that are asked for" {
    try expectFound("pid 12345 in /proc", Kinds.initOne(.number), &.{"12345"});
    try expectFound("  two words  ", Kinds.initOne(.line), &.{"two words"});
    try expectFound("(two words)", Kinds.initOne(.word), &.{ "two", "words" });
}

test "labels do not begin one another" {
    var a: [2]u8 = undefined;
    try std.testing.expectEqualStrings("s", label(1, 26, &a));
    try std.testing.expectEqualStrings("as", label(1, 27, &a));
    try std.testing.expectEqualStrings("sa", label(26, 27, &a));
}

test "escape sequences are removed" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try clean(std.testing.allocator, "\x1b[1;34mdir\x1b[0m\ta\x1b]8;;file:///x\x1b\\link\x1b]8;;\x07\r\u{9b}\xff", &out);
    try std.testing.expectEqualStrings("dir     alink?", out.items);
}

test "a URL in Markdown is taken without the marks round it" {
    const t = std.testing;
    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(t.allocator);
    for ([_][2][]const u8{
        .{ "[t](http://y.example/b)", "http://y.example/b" },
        .{ "**https://bold.example/**", "https://bold.example/" },
        .{ "(see https://w.example/a_(b)).", "https://w.example/a_(b)" },
    }) |case| {
        out.clearRetainingCapacity();
        try find(t.allocator, case[0], default_kinds, &out);
        const got = out.items[out.items.len - 1];
        try t.expectEqualStrings(case[1], case[0][got.start..got.end]);
    }
}

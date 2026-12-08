// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Kitty graphics protocol: only the support query for now. Transmission,
//! placement and deletion arrive in Phase 2 (ai/SPEC.md §12).
//!
//! The query transmits a 1x1 RGB pixel with action `q`, which asks the
//! terminal to decode it and answer without displaying anything. A reply of
//! `OK` therefore shows that the terminal can parse and decode a graphics
//! command, which is stronger than merely advertising the protocol.

const std = @import("std");
const esc = @import("../common/escape.zig");
const reply = @import("../common/reply.zig");
const passthrough = @import("../common/passthrough.zig");

/// Image id used by the probe; the reply echoes it so it can be matched.
pub const query_id: u32 = 31;

/// `ESC _ G i=31,s=1,v=1,a=q,t=d,f=24;AAAA ESC \`
/// (`AAAA` is base64 for three zero bytes: one black RGB pixel).
pub const query_request = esc.APC ++ "Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA" ++ esc.ST;

pub const QueryResult = enum { ok, failed };

/// Any reply to a graphics command: `ESC _ G i=ID[,p=PLACEMENT] ; MESSAGE ESC \\`.
/// The message is `OK` or an error such as `ENOENT:...`.
pub const Reply = struct {
    id: ?u32,
    placement: ?u32,
    ok: bool,
    /// Text after the `;`, borrowed from the input.
    message: []const u8,
};

/// Parse the APC body of a graphics reply; null if it is not one.
pub fn parseReply(apc_body: []const u8) ?Reply {
    if (apc_body.len == 0 or apc_body[0] != 'G') return null;
    const semi = std.mem.indexOfScalar(u8, apc_body, ';') orelse return null;
    var r: Reply = .{ .id = null, .placement = null, .ok = false, .message = apc_body[semi + 1 ..] };
    var it = std.mem.splitScalar(u8, apc_body[1..semi], ',');
    while (it.next()) |kv| {
        if (std.mem.startsWith(u8, kv, "i=")) r.id = std.fmt.parseInt(u32, kv[2..], 10) catch return null;
        if (std.mem.startsWith(u8, kv, "p=")) r.placement = std.fmt.parseInt(u32, kv[2..], 10) catch return null;
    }
    r.ok = std.mem.eql(u8, r.message, "OK");
    return r;
}

/// Interpret an APC body such as `Gi=31;OK`. Returns null when the body is
/// not a graphics reply to our query.
pub fn parseQueryReply(apc_body: []const u8) ?QueryResult {
    return parseQueryReplyFor(apc_body, query_id);
}

/// As `parseQueryReply`, for a query sent with image id `want`.
pub fn parseQueryReplyFor(apc_body: []const u8, want: u32) ?QueryResult {
    if (apc_body.len == 0 or apc_body[0] != 'G') return null;
    const semi = std.mem.indexOfScalar(u8, apc_body, ';') orelse return null;
    const control = apc_body[1..semi];
    const message = apc_body[semi + 1 ..];

    var id_ok = false;
    var it = std.mem.splitScalar(u8, control, ',');
    while (it.next()) |kv| {
        if (std.mem.startsWith(u8, kv, "i=")) {
            const id = std.fmt.parseInt(u32, kv[2..], 10) catch return null;
            id_ok = id == want;
        }
    }
    if (!id_ok) return null;
    return if (std.mem.eql(u8, message, "OK")) .ok else .failed;
}

test "query request bytes" {
    try std.testing.expectEqualStrings("\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\", query_request);
}

test "query replies" {
    const t = std.testing;
    try t.expectEqual(QueryResult.ok, parseQueryReply("Gi=31;OK").?);
    try t.expectEqual(QueryResult.failed, parseQueryReply("Gi=31;ENOENT:bad").?);
    try t.expect(parseQueryReply("Gi=7;OK") == null); // someone else's id
    try t.expect(parseQueryReply("Xi=31;OK") == null);
    try t.expect(parseQueryReply("Gi=31") == null);
}

// ---------------------------------------------------------------------------
// Transmission, placement and deletion.
// Upstream: https://sw.kovidgoyal.net/kitty/graphics-protocol/ (read 2026-12-05):
// "Transferring pixel data" (chunking: base64, at most 4096 bytes per chunk,
// every chunk but the last a multiple of 4, `m=1` on all but the last,
// only m and q on later chunks), "Controlling displayed image layout"
// (c, r, C, z), "Deleting images" (a=d), "Suppressing responses" (q).
// ---------------------------------------------------------------------------

const Io = std.Io;

/// Largest base64 payload per escape code.
pub const max_chunk = 4096;
/// Raw bytes per chunk: 3 bytes become 4 characters, so 3072 -> 4096.
const raw_per_chunk = max_chunk / 4 * 3;

pub const Format = enum(u8) {
    rgb = 24,
    rgba = 32,
    png = 100,
};

/// What a transmission asks the terminal to do (`a=`).
pub const Action = enum(u8) {
    /// Transmit and display at the cursor.
    transmit_display = 'T',
    /// Transmit and keep the image for later placement; nothing is shown.
    transmit = 't',
    /// Decode and report, without storing or showing anything.
    query = 'q',
};

/// Where the terminal gets the data from (`t=`).
pub const Medium = enum {
    /// Inside the escape codes.
    direct,
    /// A shared memory object; the data given is its name.
    shared_memory,
};

pub const Transmit = struct {
    format: Format,
    action: Action = .transmit_display,
    /// Pixel dimensions, required for `rgb` and `rgba`, ignored for `png`
    /// (the terminal reads them from the PNG data).
    width: u32 = 0,
    height: u32 = 0,
    /// Display area in terminal cells; the terminal scales to fit and keeps the
    /// aspect ratio if only one is given. Null: natural size.
    columns: ?u32 = null,
    rows: ?u32 = null,
    /// Image id, to delete or replace the image later. Null: anonymous.
    id: ?u32 = null,
    /// Leave the cursor where it was instead of moving it past the image.
    keep_cursor: bool = false,
    /// Ask the terminal not to reply (`q=2`: suppress failures and successes).
    /// A command-line tool that does not read replies must set this, or the
    /// replies land in the shell's input.
    quiet: bool = true,
    /// Have the terminal report failures (`q=1`) instead of staying silent.
    /// Needs `id`: a terminal only replies about an image that has one. The
    /// caller must read (or discard) the reply.
    report_errors: bool = false,
    medium: Medium = .direct,
    /// The data (or the object it names) is a zlib stream (`o=z`). Not for
    /// PNG, which would also need the `S` key.
    zlib: bool = false,
    /// The data is RGBA pixels to be sent as RGB: every fourth byte is left
    /// out while encoding. Needs `format` `.rgb`, direct, uncompressed.
    drop_alpha: bool = false,
    /// Wrap every command for a multiplexer.
    passthrough: passthrough.Mode = .none,
};

pub const WriteError = Io.Writer.Error || error{InvalidTransmit};

/// Transmit `data` (and by default display it at the cursor, `a=T`), in chunks.
pub fn writeImage(w: *Io.Writer, data: []const u8, t: Transmit) WriteError!void {
    if (data.len == 0) return error.InvalidTransmit;
    if (t.format != .png and (t.width == 0 or t.height == 0)) return error.InvalidTransmit;
    if (t.report_errors and t.id == null) return error.InvalidTransmit;
    const q: []const u8 = if (t.report_errors) ",q=1" else if (t.quiet) ",q=2" else "";
    if ((t.columns orelse 1) == 0 or (t.rows orelse 1) == 0) return error.InvalidTransmit;
    if (t.zlib and t.format == .png) return error.InvalidTransmit;
    if (t.drop_alpha and (t.format != .rgb or t.medium != .direct or t.zlib or data.len % 4 != 0)) return error.InvalidTransmit;
    // Input bytes consumed per chunk: 4096 bytes of RGBA hold 3072 of RGB.
    const per_chunk: usize = if (t.drop_alpha) raw_per_chunk / 3 * 4 else raw_per_chunk;
    var rgb: [raw_per_chunk]u8 = undefined;

    var rest = data;
    var first = true;
    var b64: [max_chunk]u8 = undefined;
    // One escape sequence is built at a time so it can be wrapped as a unit.
    var seq_buf: [max_chunk + 128]u8 = undefined;
    while (rest.len > 0) {
        const n = @min(rest.len, per_chunk);
        const last = n == rest.len;
        const part = if (t.drop_alpha) packRgb(&rgb, rest[0..n]) else rest[0..n];
        const encoded = std.base64.standard.Encoder.encode(&b64, part);

        var sw = Io.Writer.fixed(&seq_buf);
        sw.writeAll(esc.APC ++ "G") catch unreachable;
        if (first) {
            sw.print("a={c},f={d}", .{ @backingInt(t.action), @backingInt(t.format) }) catch unreachable;
            if (t.format != .png) sw.print(",s={d},v={d}", .{ t.width, t.height }) catch unreachable;
            if (t.medium == .shared_memory) sw.writeAll(",t=s") catch unreachable;
            if (t.zlib) sw.writeAll(",o=z") catch unreachable;
            if (t.columns) |c| sw.print(",c={d}", .{c}) catch unreachable;
            if (t.rows) |r| sw.print(",r={d}", .{r}) catch unreachable;
            if (t.id) |id| sw.print(",i={d}", .{id}) catch unreachable;
            if (t.keep_cursor) sw.writeAll(",C=1") catch unreachable;
            sw.writeAll(q) catch unreachable;
            sw.print(",m={d}", .{@as(u8, if (last) 0 else 1)}) catch unreachable;
        } else {
            sw.print("m={d}", .{@as(u8, if (last) 0 else 1)}) catch unreachable;
            sw.writeAll(q) catch unreachable;
        }
        sw.writeAll(";") catch unreachable;
        sw.writeAll(encoded) catch unreachable;
        sw.writeAll(esc.ST) catch unreachable;
        try passthrough.write(w, t.passthrough, sw.buffered());

        rest = rest[n..];
        first = false;
    }
}

/// Copy the RGB part of RGBA pixels into `out`, which holds three quarters
/// as many bytes; returns what was written.
pub fn packRgb(out: []u8, rgba: []const u8) []u8 {
    var o: usize = 0;
    var i: usize = 0;
    while (i + 4 <= rgba.len) : (i += 4) {
        out[o..][0..3].* = rgba[i..][0..3].*;
        o += 3;
    }
    return out[0..o];
}

pub const Crop = struct { x: u32, y: u32, width: u32, height: u32 };

/// A `z` that puts a picture under text and coloured cell backgrounds.
pub const under_background: i32 = std.math.minInt(i32) / 2 - 1;

pub const Placement = struct {
    /// Placement id, to address this placement later. Null: anonymous.
    placement_id: ?u32 = null,
    columns: ?u32 = null,
    rows: ?u32 = null,
    /// Source rectangle in pixels; the rest of the image is not shown.
    crop: ?Crop = null,
    /// Stacking order (`z=`). Below `under_background` the picture also lies
    /// under cells that have a background colour of their own.
    z: ?i32 = null,
    keep_cursor: bool = true,
    /// Ask the terminal not to reply.
    quiet: bool = true,
};

/// Place a previously transmitted image at the cursor (`a=p`).
pub fn writePlace(w: *Io.Writer, id: u32, p: Placement, mode: passthrough.Mode) Io.Writer.Error!void {
    var buf: [192]u8 = undefined;
    var sw = Io.Writer.fixed(&buf);
    sw.print(esc.APC ++ "Ga=p,i={d}", .{id}) catch unreachable;
    if (p.placement_id) |pid| sw.print(",p={d}", .{pid}) catch unreachable;
    if (p.columns) |c| sw.print(",c={d}", .{c}) catch unreachable;
    if (p.rows) |r| sw.print(",r={d}", .{r}) catch unreachable;
    if (p.crop) |c| sw.print(",x={d},y={d},w={d},h={d}", .{ c.x, c.y, c.width, c.height }) catch unreachable;
    if (p.z) |z| sw.print(",z={d}", .{z}) catch unreachable;
    if (p.keep_cursor) sw.writeAll(",C=1") catch unreachable;
    if (p.quiet) sw.writeAll(",q=2") catch unreachable;
    sw.writeAll(esc.ST) catch unreachable;
    try passthrough.write(w, mode, sw.buffered());
}

/// Delete every placement visible on screen and free the image data (`a=d,d=A`).
pub fn writeDeleteAll(w: *Io.Writer, quiet: bool, mode: passthrough.Mode) Io.Writer.Error!void {
    const seq = if (quiet) esc.APC ++ "Ga=d,d=A,q=2" ++ esc.ST else esc.APC ++ "Ga=d,d=A" ++ esc.ST;
    try passthrough.write(w, mode, seq);
}

/// Delete the image with `id` and free its data (`a=d,d=I,i=ID`).
pub fn writeDeleteImage(w: *Io.Writer, id: u32, quiet: bool, mode: passthrough.Mode) Io.Writer.Error!void {
    var buf: [64]u8 = undefined;
    var sw = Io.Writer.fixed(&buf);
    sw.print(esc.APC ++ "Ga=d,d=I,i={d}", .{id}) catch unreachable;
    if (quiet) sw.writeAll(",q=2") catch unreachable;
    sw.writeAll(esc.ST) catch unreachable;
    try passthrough.write(w, mode, sw.buffered());
}

test "small PNG goes out in one chunk" {
    const t = std.testing;
    var aw: Io.Writer.Allocating = .init(t.allocator);
    defer aw.deinit();
    try writeImage(&aw.writer, "abc", .{ .format = .png, .columns = 40 });
    try t.expectEqualStrings("\x1b_Ga=T,f=100,c=40,q=2,m=0;YWJj\x1b\\", aw.written());
}

test "large payload is chunked per the protocol and round-trips" {
    const t = std.testing;
    const data = try t.allocator.alloc(u8, 10_000);
    defer t.allocator.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i * 31);

    var aw: Io.Writer.Allocating = .init(t.allocator);
    defer aw.deinit();
    try writeImage(&aw.writer, data, .{ .format = .png, .quiet = false });

    var decoded: std.ArrayList(u8) = .empty;
    defer decoded.deinit(t.allocator);
    var s = reply.Scanner.init(aw.written());
    var count: usize = 0;
    var saw_last = false;
    while (s.next()) |item| {
        const body = item.apc;
        try t.expect(!saw_last); // nothing after the m=0 chunk
        const semi = std.mem.indexOfScalar(u8, body, ';').?;
        const control = body[1..semi];
        const payload = body[semi + 1 ..];
        try t.expect(payload.len <= max_chunk);
        const last = std.mem.endsWith(u8, control, "m=0");
        if (!last) {
            try t.expect(std.mem.endsWith(u8, control, "m=1"));
            try t.expect(payload.len % 4 == 0);
        }
        if (count == 0) {
            try t.expect(std.mem.startsWith(u8, control, "a=T,f=100"));
        } else {
            try t.expect(std.mem.eql(u8, control, "m=1") or std.mem.eql(u8, control, "m=0")); // only m (and q)
        }
        const old = decoded.items.len;
        const size = try std.base64.standard.Decoder.calcSizeForSlice(payload);
        try decoded.resize(t.allocator, old + size);
        try std.base64.standard.Decoder.decode(decoded.items[old..], payload);
        saw_last = last;
        count += 1;
    }
    try t.expectEqual(@as(usize, 4), count); // ceil(10000 / 3072)
    try t.expect(saw_last);
    try t.expectEqualSlices(u8, data, decoded.items);
}

test "raw pixels need dimensions; options are validated" {
    const t = std.testing;
    var aw: Io.Writer.Allocating = .init(t.allocator);
    defer aw.deinit();
    try t.expectError(error.InvalidTransmit, writeImage(&aw.writer, "x", .{ .format = .rgba }));
    try t.expectError(error.InvalidTransmit, writeImage(&aw.writer, "", .{ .format = .png }));
    try t.expectError(error.InvalidTransmit, writeImage(&aw.writer, "x", .{ .format = .png, .columns = 0 }));
    try writeImage(&aw.writer, "xyz", .{ .format = .rgb, .width = 1, .height = 1, .id = 7, .keep_cursor = true });
    try t.expectEqualStrings("\x1b_Ga=T,f=24,s=1,v=1,i=7,C=1,q=2,m=0;eHl6\x1b\\", aw.written());
}

test "drop_alpha sends the same bytes as packing first" {
    const t = std.testing;
    var px: [3000 * 4]u8 = undefined; // three chunks
    for (&px, 0..) |*b, i| b.* = @truncate(i * 13);
    var rgb: [3000 * 3]u8 = undefined;
    _ = packRgb(&rgb, &px);
    var a: Io.Writer.Allocating = .init(t.allocator);
    defer a.deinit();
    var b: Io.Writer.Allocating = .init(t.allocator);
    defer b.deinit();
    try writeImage(&a.writer, &px, .{ .format = .rgb, .width = 3000, .height = 1, .drop_alpha = true });
    try writeImage(&b.writer, &rgb, .{ .format = .rgb, .width = 3000, .height = 1 });
    try t.expectEqualStrings(b.written(), a.written());
}

test "shared memory and zlib keys" {
    const t = std.testing;
    var aw: Io.Writer.Allocating = .init(t.allocator);
    defer aw.deinit();
    try writeImage(&aw.writer, "/ab", .{ .format = .rgb, .width = 1, .height = 1, .medium = .shared_memory });
    try writeImage(&aw.writer, "abc", .{ .format = .rgba, .width = 1, .height = 1, .zlib = true });
    try t.expectEqualStrings("\x1b_Ga=T,f=24,s=1,v=1,t=s,q=2,m=0;L2Fi\x1b\\\x1b_Ga=T,f=32,s=1,v=1,o=z,q=2,m=0;YWJj\x1b\\", aw.written());
    try t.expectError(error.InvalidTransmit, writeImage(&aw.writer, "abc", .{ .format = .png, .zlib = true }));
}

test "delete commands" {
    const t = std.testing;
    var aw: Io.Writer.Allocating = .init(t.allocator);
    defer aw.deinit();
    try writeDeleteAll(&aw.writer, true, .none);
    try writeDeleteImage(&aw.writer, 5, false, .none);
    try t.expectEqualStrings("\x1b_Ga=d,d=A,q=2\x1b\\\x1b_Ga=d,d=I,i=5\x1b\\", aw.written());
}

test "tmux passthrough wraps each chunk separately and keeps the payload intact" {
    const t = std.testing;
    const data = try t.allocator.alloc(u8, 7000);
    defer t.allocator.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i * 7);
    var aw: Io.Writer.Allocating = .init(t.allocator);
    defer aw.deinit();
    try writeImage(&aw.writer, data, .{ .format = .png, .passthrough = .tmux });

    // Undo the wrapping: split on the envelope, halve the doubled ESCs, and
    // the result must be exactly what the unwrapped encoder produces.
    var plain: Io.Writer.Allocating = .init(t.allocator);
    defer plain.deinit();
    try writeImage(&plain.writer, data, .{ .format = .png });

    var unwrapped: std.ArrayList(u8) = .empty;
    defer unwrapped.deinit(t.allocator);
    var rest = aw.written();
    var envelopes: usize = 0;
    while (rest.len > 0) {
        try t.expect(std.mem.startsWith(u8, rest, "\x1bPtmux;"));
        // The envelope ends at the last "ESC \" that is not part of a doubled pair.
        var i: usize = 7;
        var close: usize = rest.len;
        while (i < rest.len) : (i += 1) {
            if (rest[i] == 0x1b) {
                if (rest[i + 1] == 0x1b) {
                    try unwrapped.append(t.allocator, 0x1b);
                    i += 1;
                } else {
                    try t.expectEqual(@as(u8, '\\'), rest[i + 1]);
                    close = i + 2;
                    break;
                }
            } else try unwrapped.append(t.allocator, rest[i]);
        }
        envelopes += 1;
        rest = rest[close..];
    }
    try t.expectEqual(@as(usize, 3), envelopes); // ceil(7000 / 3072)
    try t.expectEqualSlices(u8, plain.written(), unwrapped.items);
}

test "reply parsing" {
    const t = std.testing;
    const ok = parseReply("Gi=41,p=2;OK").?;
    try t.expectEqual(@as(?u32, 41), ok.id);
    try t.expectEqual(@as(?u32, 2), ok.placement);
    try t.expect(ok.ok);
    const bad = parseReply("Gi=41;ENOENT:no such image").?;
    try t.expect(!bad.ok);
    try t.expectEqualStrings("ENOENT:no such image", bad.message);
    try t.expect(parseReply("Xi=1;OK") == null);
    try t.expect(parseReply("Gi=abc;OK") == null);
    try t.expect(parseReply("Gi=1") == null);
}

test "transmit-only and query actions, and placement" {
    const t = std.testing;
    var aw: Io.Writer.Allocating = .init(t.allocator);
    defer aw.deinit();
    try writeImage(&aw.writer, "abc", .{ .format = .png, .action = .transmit, .id = 41, .quiet = false });
    try writeImage(&aw.writer, "abc", .{ .format = .png, .action = .query, .id = 42, .quiet = false });
    try writePlace(&aw.writer, 41, .{ .placement_id = 2, .columns = 4, .rows = 2, .crop = .{ .x = 1, .y = 2, .width = 3, .height = 4 }, .quiet = false }, .none);
    try t.expectEqualStrings(
        "\x1b_Ga=t,f=100,i=41,m=0;YWJj\x1b\\" ++
            "\x1b_Ga=q,f=100,i=42,m=0;YWJj\x1b\\" ++
            "\x1b_Ga=p,i=41,p=2,c=4,r=2,x=1,y=2,w=3,h=4,C=1\x1b\\",
        aw.written(),
    );
}

// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Public library surface of util-terminal (the `util_terminal` module).
//!
//! Applications import this module and call it directly; nothing here spawns
//! the command-line utilities. Consumers add the dependency in build.zig.zon
//! and `exe.root_module.addImport("util_terminal", dep.module("util_terminal"))`.

/// Terminal protocol encoders and reply parsers (ai/SPEC.md §6).
pub const protocol = struct {
    pub const clipboard = @import("protocol/clipboard.zig");
    pub const escape = @import("kitty").escape;
    pub const reply = @import("kitty").reply;
    pub const queries = @import("protocol/csi/queries.zig");
    pub const kitty_graphics = @import("kitty").graphics;
    pub const renderer = @import("protocol/graphics/renderer.zig");
    pub const passthrough = @import("kitty").passthrough;
};

/// Terminal sessions and capability detection (ai/SPEC.md §7).
pub const terminal = struct {
    pub const capabilities = @import("terminal/capabilities.zig");
    pub const probe = @import("terminal/detection/probe.zig");
    pub const detect = @import("terminal/detection/detect.zig");
    pub const session = @import("terminal/session.zig");
    /// Functional checks: make the terminal do the work and read its reply.
    pub const verify = struct {
        pub const kitty_graphics = @import("terminal/verify/kitty_graphics.zig");
        pub const visual = @import("terminal/verify/visual.zig");
        pub const bench = @import("terminal/verify/bench.zig");
        pub const screen = @import("terminal/verify/screen.zig");
        pub const style = @import("terminal/verify/style.zig");
        pub const input = @import("terminal/verify/input.zig");
    };
    /// Terminal size and fitting pictures into it.
    pub const size = @import("terminal/size.zig");
    pub const picture_id = @import("terminal/picture_id.zig");
    pub const transfer = @import("terminal/transfer.zig");
    /// Refuse to continue when a required protocol is unavailable.
    pub const require = @import("terminal/require.zig");
};

/// Media decoding and inspection, independent of any terminal protocol.
pub const hints = struct {
    pub const find = @import("hints/find.zig");
};

pub const themes = struct {
    pub const theme = @import("themes/theme.zig");
};

pub const fonts = struct {
    pub const sfnt = @import("fonts/sfnt.zig");
    pub const sample = @import("fonts/sample.zig");
};

pub const unicode = struct {
    pub const names = @import("unicode/names.zig");
};

/// Pieces of full-screen interfaces.
pub const tui = struct {
    pub const input = @import("tui/input.zig");
    pub const screen = @import("tui/screen.zig");
    pub const menu = @import("tui/menu.zig");
    pub const flow = @import("tui/flow.zig");
};

pub const pipeline = @import("pipeline.zig");

pub const files = struct {
    pub const listing = @import("files/listing.zig");
    pub const walk = @import("files/walk.zig");
    pub const ops = @import("files/ops.zig");
    pub const trash = @import("files/trash.zig");
    pub const preview = @import("files/preview.zig");
    pub const actions = @import("files/actions.zig");
};

pub const media = struct {
    pub const stop = @import("media/stop.zig");
    pub const meta = @import("media/meta.zig");
    pub const document = struct {
        pub const book = @import("media/document/book.zig");
        pub const book_pages = @import("media/document/book_pages.zig");
        pub const isolate = @import("media/document/isolate.zig");
        pub const input = @import("media/document/input.zig");
        pub const info = @import("media/document/info.zig");
        pub const meta = @import("media/document/meta.zig");
        pub const search = @import("media/document/search.zig");
        pub const pages = @import("media/document/pages.zig");
        pub const print = @import("media/document/print.zig");
        pub const marks = @import("media/document/marks.zig");
        pub const notes = @import("media/document/notes.zig");
        pub const words = @import("media/document/words.zig");
        pub const from_images = @import("media/document/from_images.zig");
        pub const raster = @import("media/document/raster.zig");
        pub const text = @import("media/document/text.zig");
    };
    pub const audio = struct {
        pub const info = @import("media/audio/info.zig");
        pub const meta = @import("media/audio/meta.zig");
        pub const filter = @import("media/audio/filter.zig");
        pub const ua = @import("media/audio/ua.zig");
        pub const decode = @import("media/audio/decode.zig");
        pub const cover = @import("media/audio/cover.zig");
        pub const wave = @import("media/audio/wave.zig");
        pub const spectrum = @import("media/audio/spectrum.zig");
        pub const convert = @import("media/audio/convert.zig");
    };
    pub const video = struct {
        pub const convert = @import("media/video/convert.zig");
        pub const probe = @import("media/video/probe.zig");
        pub const frames = @import("media/video/frames.zig");
        pub const filter = @import("media/video/filter.zig");
        pub const play = @import("media/video/play.zig");
        pub const browse = @import("media/video/browse.zig");
    };
    pub const image = struct {
        pub const format = @import("media/image/format.zig");
        pub const png_write = @import("media/image/png_write.zig");
        pub const thumb = @import("media/image/thumb.zig");
        pub const load = @import("media/image/load.zig");
        pub const decode = @import("media/image/decode.zig");
        pub const info = @import("media/image/info.zig");
        pub const filter = @import("media/image/filter.zig");
        pub const exif = @import("media/image/exif.zig");
        pub const meta = @import("media/image/meta.zig");
        pub const report = @import("media/image/report.zig");
        pub const orient = @import("media/image/orient.zig");
        pub const contact_sheet = @import("media/image/contact_sheet.zig");
        pub const scale = @import("media/image/scale.zig");
        pub const phash = @import("media/image/phash.zig");
        pub const convert = @import("media/image/convert.zig");
    };
};

/// Version of the library and executables.
pub const version = "0.1.0-rc.2";

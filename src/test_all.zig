// SPDX-License-Identifier: GPL-2.0-or-later
//! Test root: every file with unit tests must be reachable from here.

test {
    _ = @import("root.zig");
    _ = @import("protocol/common/reply.zig");
    _ = @import("protocol/common/passthrough.zig");
    _ = @import("protocol/csi/queries.zig");
    _ = @import("protocol/graphics/kitty.zig");
    _ = @import("terminal/capabilities.zig");
    _ = @import("terminal/detection/probe.zig");
    _ = @import("media/image/format.zig");
    _ = @import("media/image/decode.zig");
    _ = @import("media/audio/info.zig");
    _ = @import("media/audio/filter.zig");
    _ = @import("media/video/probe.zig");
    _ = @import("media/video/frames.zig");
    _ = @import("media/video/filter.zig");
    _ = @import("media/video/play.zig");
    _ = @import("commands/audio/ainfo.zig");
    _ = @import("commands/audio/aplay.zig");
    _ = @import("media/audio/decode.zig");
    _ = @import("commands/audio/agrep.zig");
    _ = @import("commands/video/vinfo.zig");
    _ = @import("commands/video/vplay.zig");
    _ = @import("commands/video/vthumb.zig");
    _ = @import("commands/video/vgrep.zig");
    _ = @import("media/image/info.zig");
    _ = @import("media/image/filter.zig");
    _ = @import("media/image/exif.zig");
    _ = @import("media/image/report.zig");
    _ = @import("media/image/scale.zig");
    _ = @import("media/image/contact_sheet.zig");
    _ = @import("media/image/orient.zig");
    _ = @import("media/image/phash.zig");
    _ = @import("commands/image/igrep.zig");
    _ = @import("commands/image/iinfo.zig");
    _ = @import("protocol/graphics/renderer.zig");
    _ = @import("terminal/require.zig");
    _ = @import("terminal/size.zig");
    _ = @import("commands/image/icat.zig");
    _ = @import("commands/terminal/detect.zig");
    _ = @import("commands/terminal/test.zig");
    _ = @import("terminal/verify/kitty_graphics.zig");
    _ = @import("terminal/verify/visual.zig");
    _ = @import("terminal/verify/bench.zig");
    _ = @import("terminal/verify/screen.zig");
}

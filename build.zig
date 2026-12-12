// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! util-terminal build script. See ai/SPEC.md §3 for the packaging modes.
//!
//! Options:
//!   -Dcommands=a,b,c   build only these commands (default: all)
//!   -Dmode=standalone|multicall|all
//!                      what to install (default: all)
//!   -Dman=bool         install the manual pages (default: on)
//!   -Dprogram-prefix=P put P before the names of the standalone executables,
//!                      their manual pages and descriptions (default: none;
//!                      `t` avoids clashes with other programs)
//!   -Dstrip=bool       strip debug info (default: on unless Debug)
//!
//! Outputs (zig-out/bin):
//!   [P]<command>    one executable per selected command (-Dmode=standalone, all)
//!   util-terminal   multicall binary (-Dmode=multicall, all)
//!
//! Library module for dependants: dep.module("util_terminal").

const std = @import("std");
const commands = @import("src/command_names.zig");

const Mode = enum { standalone, multicall, all };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug info from executables (default: on unless Debug)") orelse (optimize != .debug);
    const mode = b.option(Mode, "mode", "What to build: standalone, multicall or all (default)") orelse .all;
    const install_man = b.option(bool, "man", "Install the manual pages as share/man/man1/NAME.1.md (default: on)") orelse true;
    const prefix = b.option([]const u8, "program-prefix", "Put this before the program names, e.g. t (default: none)") orelse "";
    for (prefix) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') @panic("-Dprogram-prefix: letters, digits, - and _ only");
    const selected = selectCommands(b);

    const core_mod = b.dependency("util_core", .{ .target = target, .optimize = optimize }).module("util_core");
    const pdfrender = b.dependency("pdfrender", .{ .target = target, .optimize = optimize, .ebook = true });
    const ebook_mod = b.dependency("ebook", .{ .target = target, .optimize = optimize }).module("ebook");
    const zigimg_mod = pdfrender.module("zigimg");
    const pdf_mod = b.dependency("pdf", .{ .target = target, .optimize = optimize }).module("pdf");
    const kitty_mod = b.dependency("kitty", .{ .target = target, .optimize = optimize }).module("kitty");
    const imports = b.allocator.dupe(std.Build.Module.Import, &.{
        .{ .name = "kitty", .module = kitty_mod },
        .{ .name = "util_core", .module = core_mod },
        .{ .name = "zigimg", .module = zigimg_mod },
        .{ .name = "pdf", .module = pdf_mod },
        .{ .name = "ebook", .module = ebook_mod },
        .{ .name = "ebookrender", .module = pdfrender.module("ebookrender") },
        .{ .name = "pdfrender", .module = pdfrender.module("pdfrender") },
        .{ .name = "canvas", .module = pdfrender.module("canvas") },
        .{ .name = "truetype", .module = pdfrender.module("truetype") },
        .{ .name = "imgcodec", .module = pdfrender.module("imgcodec") },
        .{ .name = "unicode_names", .module = b.createModule(.{ .root_source_file = b.path("third_party/unicode/names.tsv.gz") }) },
    }) catch @panic("OOM");

    // The audio C code (decoders and output), built once and linked into every executable.
    const ua_lib = b.addLibrary(.{
        .name = "ua",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    ua_lib.root_module.addIncludePath(b.path("third_party/audio"));
    ua_lib.root_module.addIncludePath(b.path("third_party/miniaudio"));
    // -fno-sanitize=undefined: the vendored libraries rely on conversions Zig's
    // C compiler would trap in Debug builds.
    ua_lib.root_module.addCSourceFiles(.{
        .root = b.path("third_party"),
        .files = &.{ "audio/ua_dec.c", "audio/ua_out.c", "miniaudio/miniaudio.c" },
        .flags = &.{ "-O2", "-fno-sanitize=undefined" },
    });
    ua_lib.root_module.linkSystemLibrary("m", .{});

    const lib = b.addModule("util_terminal", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    // What a dependant needs to link the audio C code and `localtime_r`.
    lib.linkLibrary(ua_lib);
    lib.link_libc = true;
    lib.addImport("util_core", core_mod);
    lib.addImport("kitty", kitty_mod);
    lib.addImport("zigimg", zigimg_mod);
    lib.addImport("pdf", pdf_mod);
    lib.addImport("ebook", ebook_mod);
    lib.addImport("ebookrender", pdfrender.module("ebookrender"));
    lib.addImport("pdfrender", pdfrender.module("pdfrender"));
    lib.addImport("canvas", pdfrender.module("canvas"));
    lib.addImport("truetype", pdfrender.module("truetype"));
    lib.addImport("imgcodec", pdfrender.module("imgcodec"));
    lib.addAnonymousImport("unicode_names", .{ .root_source_file = b.path("third_party/unicode/names.tsv.gz") });

    // Individual executables.
    if (mode != .multicall) for (selected) |name| {
        const opts = b.addOptions();
        opts.addOption([]const u8, "command", name);
        opts.addOption([]const u8, "program_prefix", prefix);
        const exe = b.addExecutable(.{
            .name = b.fmt("{s}{s}", .{ prefix, name }),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/exe.zig"),
                .target = target,
                .optimize = optimize,
                .strip = strip,
                .imports = imports,
            }),
        });
        exe.root_module.addOptions("build_options", opts);
        exe.root_module.linkLibrary(ua_lib);
        b.installArtifact(exe);
    };

    // Multicall executable.
    if (mode != .standalone) {
        const opts = b.addOptions();
        opts.addOption([]const []const u8, "commands", selected);
        opts.addOption([]const u8, "program_prefix", prefix);
        const exe = b.addExecutable(.{
            .name = "util-terminal",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/multicall.zig"),
                .target = target,
                .optimize = optimize,
                .strip = strip,
                .imports = imports,
            }),
        });
        exe.root_module.addOptions("build_options", opts);
        exe.root_module.linkLibrary(ua_lib);
        b.installArtifact(exe);
    }

    // How a shell asks these for JSON (docs/decisions/0011-json-pipeline.md).
    const described = [_][]const u8{ "aconvert", "agrep", "ainfo", "aplay", "athumb", "aview", "awave", "fonts", "icat", "iconvert", "igrep", "iinfo", "iresize", "ithumb", "iview", "pcat", "pconvert", "pgrep", "pinfo", "pview", "unicode", "vconvert", "vgrep", "vinfo", "vplay", "vthumb", "vview" };
    for (selected) |name| {
        for (described) |d| {
            if (!std.mem.eql(u8, d, name)) continue;
            const source = b.fmt("data/structured/{s}.json", .{name});
            var file = b.path(source);
            // A description names its program, which the prefix changes (the
            // prefix is checked above, so it is plain text to sed).
            if (prefix.len > 0) {
                const rename = b.addSystemCommand(&.{ "sed", b.fmt("s/\"command\": \"/&{s}/", .{prefix}) });
                rename.addFileArg(file);
                file = rename.captureStdOut(.{});
            }
            b.getInstallStep().dependOn(&b.addInstallFileWithDir(file, .{ .custom = "share/structured" }, b.fmt("{s}{s}.json", .{ prefix, name })).step);
        }
    }

    // Manual pages (Markdown, following docs/manpages/template.md).
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("NOTICE"), .{ .custom = "share/doc/util-terminal" }, "NOTICE").step);

    if (install_man) {
        for (selected) |name| {
            const src = b.fmt("docs/manpages/{s}.md", .{name});
            const dest = b.fmt("{s}{s}.1.md", .{ prefix, name });
            b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path(src), .{ .custom = "share/man/man1" }, dest).step);
        }
        if (mode != .standalone) {
            b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("docs/manpages/util-terminal.md"), .{ .custom = "share/man/man1" }, "util-terminal.1.md").step);
        }
    }

    // Unit tests: everything reachable from the library root, plus the commands.
    const test_step = b.step("test", "Run Zig unit tests");
    const test_filter = b.option([]const u8, "test-filter", "Run only the tests whose name contains this");
    const lib_tests = b.addTest(.{
        .filters = if (test_filter) |f| &.{f} else &.{},
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test_all.zig"),
            .target = target,
            .optimize = optimize,
            .imports = imports,
        }),
    });
    lib_tests.root_module.linkLibrary(ua_lib);
    test_step.dependOn(&b.addRunArtifact(lib_tests).step);

    // The sample files in testdata/ read as expected by the installed tools.
    const data_step = b.step("check-testdata", "Run the info tools over testdata/ (needs the commands installed)");
    const check = b.addSystemCommand(&.{ "sh", "testdata/check.sh" });
    // Where --prefix put them, not a fixed zig-out that may be stale.
    check.addDirectoryArg(.{ .relative = .{ .base = .install_bin } });
    check.addArg(prefix);
    check.step.dependOn(b.getInstallStep());
    data_step.dependOn(&check.step);
}

fn selectCommands(b: *std.Build) []const []const u8 {
    const requested = b.option([]const u8, "commands", "Comma-separated commands to build (default: all)") orelse
        return &commands.all;

    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, requested, ',');
    while (it.next()) |name| {
        const known = for (commands.all) |k| {
            if (std.mem.eql(u8, k, name)) break true;
        } else false;
        if (!known) std.debug.panic("unknown command '{s}' in -Dcommands", .{name});
        list.append(b.allocator, name) catch @panic("OOM");
    }
    return list.items;
}

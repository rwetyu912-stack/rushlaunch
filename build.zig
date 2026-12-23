const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const cflags_raw = b.run(&.{
        "pkg-config", "--cflags-only-I",
        "wayland-client", "xkbcommon", "cairo", "pangocairo", "librsvg-2.0",
    });
    var cflags = std.mem.tokenizeAny(u8, cflags_raw, " \t\r\n");
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    tc.addIncludePath(b.path("protocol"));
    while (cflags.next()) |flag| {
        if (std.mem.startsWith(u8, flag, "-I")) tc.addIncludePath(.{ .cwd_relative = flag[2..] });
    }
    const c_mod = tc.createModule();

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "c", .module = c_mod }},
    });
    mod.addIncludePath(b.path("protocol"));
    mod.addCSourceFile(.{
        .file = b.path("protocol/wlr-layer-shell-protocol.c"),
        .flags = &.{"-std=c11"},
    });
    mod.addCSourceFile(.{
        .file = b.path("protocol/xdg-shell-protocol.c"),
        .flags = &.{"-std=c11"},
    });
    mod.linkSystemLibrary("wayland-client", .{});
    mod.linkSystemLibrary("xkbcommon", .{});
    mod.linkSystemLibrary("cairo", .{});
    mod.linkSystemLibrary("pangocairo-1.0", .{});
    mod.linkSystemLibrary("librsvg-2.0", .{});
    mod.linkSystemLibrary("m", .{});
    mod.link_libc = true;

    const exe = b.addExecutable(.{
        .name = "rushlaunch",
        .root_module = mod,
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run rushlaunch");
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}

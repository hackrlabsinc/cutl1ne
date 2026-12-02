const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // SDL3 locations are forwarded to ChezUI, which owns the SDL backend.
    const chezui = b.dependency("chezui", .{
        .target = target,
        .optimize = optimize,
        .@"sdl-include" = b.option([]const u8, "sdl-include", "SDL3 include directory"),
        .@"sdl-lib" = b.option([]const u8, "sdl-lib", "SDL3 library directory"),
        .@"ttf-prefix" = b.option([]const u8, "ttf-prefix", "SDL3_ttf installation prefix"),
    });
    const app = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    app.addImport("chezui", chezui.module("chezui"));
    app.addImport("chezui-sdl", chezui.module("chezui-sdl"));
    app.addImport("chezui-atspi", chezui.module("chezui-atspi"));

    const exe = b.addExecutable(.{ .name = "cutl1ne", .root_module = app });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Open cutl1ne").dependOn(&run.step);

    const tests = b.addRunArtifact(b.addTest(.{ .root_module = app }));
    b.step("test", "Run the editor's tests").dependOn(&tests.step);
}

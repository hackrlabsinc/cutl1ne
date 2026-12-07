const std = @import("std");
const zon = @import("build.zig.zon");

/// Luau's release, from the tag in its download URL.
const luau_version = blk: {
    const url = zon.dependencies.luau.url;
    const start = std.mem.indexOf(u8, url, "tags/").? + "tags/".len;
    break :blk url[start..std.mem.indexOf(u8, url, ".tar.gz").?];
};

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
    // FFmpeg reads media through a small C shim; see src/media/decode.h.
    app.addCSourceFile(.{ .file = b.path("src/media/decode.c") });
    app.addCSourceFile(.{ .file = b.path("src/media/stream.c") });
    app.addIncludePath(b.path("src/media"));
    // SVG pictures draw through nanosvg; see src/media/vector.h.
    const nanosvg = b.dependency("nanosvg", .{});
    app.addCSourceFile(.{ .file = b.path("src/media/vector.c") });
    app.addIncludePath(nanosvg.path("src"));
    for ([_][]const u8{ "libavformat", "libavcodec", "libavutil", "libswscale", "libswresample", "libavfilter" }) |library| app.linkSystemLibrary(library, .{ .use_pkg_config = .force });
    app.link_libc = true;
    // Versions shown in Settings, under About.
    const info = b.addOptions();
    info.addOption([]const u8, "version", zon.version);
    info.addOption([]const u8, "luau_version", luau_version);
    app.addOptions("build_info", info);

    // Luau runs project files. Only the VM, compiler, and parser are built; type
    // checking happens in editors through luau-lsp.
    const luau = b.dependency("luau", .{});
    const luau_lib = b.addLibrary(.{ .name = "luau", .linkage = .static, .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libcpp = true }) });
    for ([_][]const u8{ "VM/include", "Compiler/include", "Ast/include", "Common/include", "Bytecode/include" }) |dir| luau_lib.root_module.addIncludePath(luau.path(dir));
    luau_lib.root_module.addIncludePath(luau.path("VM/src"));
    luau_lib.root_module.addCSourceFiles(.{ .root = luau.path(""), .files = &luau_sources, .flags = &luau_flags });
    app.linkLibrary(luau_lib);
    const luau_api = b.addTranslateC(.{ .root_source_file = b.path("src/project/luau.h"), .target = target, .optimize = optimize });
    luau_api.addIncludePath(luau.path("VM/include"));
    luau_api.addIncludePath(luau.path("Compiler/include"));
    luau_api.defineCMacro("LUA_USE_LONGJMP", "1");
    app.addImport("luau", luau_api.createModule());
    // Locates project fields with Luau's parser, for edits made from the editor.
    luau_lib.root_module.addCSourceFile(.{ .file = b.path("src/project/locate.cpp"), .flags = &luau_flags });
    const locate_api = b.addTranslateC(.{ .root_source_file = b.path("src/project/locate.h"), .target = target, .optimize = optimize });
    app.addImport("locate", locate_api.createModule());

    const exe = b.addExecutable(.{ .name = "cutl1ne", .root_module = app });
    b.installArtifact(exe);
    // Lets Linux file managers open .c1 projects with cutl1ne.
    if (target.result.os.tag == .linux) {
        b.installFile("data/cutl1ne.desktop", "share/applications/cutl1ne.desktop");
        b.installFile("data/cutl1ne-project.xml", "share/mime/packages/cutl1ne-project.xml");
    }
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Open cutl1ne").dependOn(&run.step);

    const tests = b.addRunArtifact(b.addTest(.{ .root_module = app }));
    b.step("test", "Run the editor's tests").dependOn(&tests.step);
}

const luau_flags = [_][]const u8{
    "-std=c++17",
    "-DLUA_API=extern \"C\"",
    "-DLUACODE_API=extern \"C\"",
    // Errors unwind with longjmp, which is safe across the Zig frames that call Luau.
    "-DLUA_USE_LONGJMP=1",
};

const luau_sources = [_][]const u8{
    "VM/src/lapi.cpp",                  "VM/src/laux.cpp",                  "VM/src/lbaselib.cpp",        "VM/src/lbitlib.cpp",
    "VM/src/lbuffer.cpp",               "VM/src/lbuflib.cpp",               "VM/src/lbuiltins.cpp",       "VM/src/lclass.cpp",
    "VM/src/lclasslib.cpp",             "VM/src/lcorolib.cpp",              "VM/src/ldblib.cpp",          "VM/src/ldebug.cpp",
    "VM/src/ldo.cpp",                   "VM/src/lfunc.cpp",                 "VM/src/lgc.cpp",             "VM/src/lgcdebug.cpp",
    "VM/src/linit.cpp",                 "VM/src/lintlib.cpp",               "VM/src/lmathlib.cpp",        "VM/src/lmem.cpp",
    "VM/src/lnumprint.cpp",             "VM/src/lobject.cpp",               "VM/src/loslib.cpp",          "VM/src/lperf.cpp",
    "VM/src/lstate.cpp",                "VM/src/lstring.cpp",               "VM/src/lstrlib.cpp",         "VM/src/ltable.cpp",
    "VM/src/ltablib.cpp",               "VM/src/ltm.cpp",                   "VM/src/ludata.cpp",          "VM/src/lutf8lib.cpp",
    "VM/src/lveclib.cpp",               "VM/src/lvector.cpp",               "VM/src/lvmexecute.cpp",      "VM/src/lvmload.cpp",
    "VM/src/lvmutils.cpp",              "Compiler/src/BuiltinFolding.cpp",  "Compiler/src/Builtins.cpp",  "Compiler/src/Compiler.cpp",
    "Compiler/src/ConstantFolding.cpp", "Compiler/src/CostModel.cpp",       "Compiler/src/lcode.cpp",     "Compiler/src/TableShape.cpp",
    "Compiler/src/Types.cpp",           "Compiler/src/ValueTracking.cpp",   "Ast/src/Allocator.cpp",      "Ast/src/Ast.cpp",
    "Ast/src/Confusables.cpp",          "Ast/src/Cst.cpp",                  "Ast/src/Lexer.cpp",          "Ast/src/Location.cpp",
    "Ast/src/Parser.cpp",               "Bytecode/src/BytecodeBuilder.cpp", "Common/src/StringUtils.cpp", "Common/src/TimeTrace.cpp",
    "Common/src/BytecodeWire.cpp",      "Ast/src/PrettyPrinter.cpp",
};

const builtin = @import("builtin");
const std = @import("std");

const EmacsIncludeSource = union(enum) {
    include_dir: []const u8,
    source_dir: []const u8,
    vendored,
};

var io: std.Io.Threaded = .init_single_threaded;

const required_zig = std.SemanticVersion{ .major = 0, .minor = 17, .patch = 0 };
comptime {
    const found = builtin.zig_version;
    if (found.major != required_zig.major or found.minor != required_zig.minor or
        found.order(required_zig) == .lt)
        @compileError("emacs-util-mods dyn-loader requires Zig 0.17.x, found " ++ builtin.zig_version_string);
}

pub fn build(b: *std.Build) void {
    const default_target: std.Target.Query = switch (builtin.os.tag) {
        .windows => .{
            .cpu_arch = builtin.cpu.arch,
            .os_tag = .windows,
            .abi = .gnu,
        },
        else => .{},
    };
    const target = b.standardTargetOptions(.{
        .default_target = default_target,
    });
    const optimize = b.standardOptimizeOption(.{});
    const target_os = target.result.os.tag;
    const strip_binaries = shouldStripBinaries(optimize, target_os);
    const emacs_include = resolveEmacsIncludePath(b, target_os);

    const emacs_headers = b.addWriteFiles();
    const emacs_h = emacs_headers.add(
        "emacs.h",
        "#define _POSIX_C_SOURCE 199309L\n#include <emacs-module.h>\n",
    );
    const translate_emacs = b.addTranslateC(.{
        .root_source_file = emacs_h,
        .target = target,
        .optimize = optimize,
    });
    translate_emacs.addIncludePath(emacs_include);
    const emacs_c = translate_emacs.createModule();

    const platform_c: std.Build.Module.Import = switch (target_os) {
        .windows => platform: {
            const platform_headers = b.addWriteFiles();
            const translate_windows = b.addTranslateC(.{
                .root_source_file = platform_headers.add(
                    "windows.h",
                    "#include <windows.h>\n",
                ),
                .target = target,
                .optimize = optimize,
            });
            break :platform .{
                .name = "windows_c",
                .module = translate_windows.createModule(),
            };
        },
        else => platform: {
            const platform_headers = b.addWriteFiles();
            const translate_posix = b.addTranslateC(.{
                .root_source_file = platform_headers.add(
                    "posix.h",
                    "#include <dlfcn.h>\n",
                ),
                .target = target,
                .optimize = optimize,
            });
            break :platform .{
                .name = "posix_c",
                .module = translate_posix.createModule(),
            };
        },
    };

    const emacs_mod = b.createModule(.{
        .root_source_file = b.path("../shared/emacs.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip_binaries,
        .link_libc = true,
        .imports = &.{
            .{ .name = "emacs_c", .module = emacs_c },
        },
    });
    emacs_mod.addIncludePath(emacs_include);

    const loader_mod = b.createModule(.{
        .root_source_file = b.path("module.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip_binaries,
        .link_libc = true,
        .imports = &.{
            .{ .name = "emacs", .module = emacs_mod },
            platform_c,
        },
    });
    addLoaderIncludes(loader_mod, emacs_include);

    const loader_lib = b.addLibrary(.{
        .name = "dyn-loader-module",
        .linkage = .dynamic,
        .root_module = loader_mod,
    });
    if (optimize != .debug) {
        loader_lib.link_gc_sections = true;
        loader_lib.link_function_sections = true;
        loader_lib.dead_strip_dylibs = true;
    }
    addLoaderRuntimeLibraries(b, loader_lib, target.result);
    b.installArtifact(loader_lib);
    const copy_loader = b.addInstallFile(
        loader_lib.getEmittedBin(),
        loaderModuleOutputName(target_os),
    );
    b.getInstallStep().dependOn(&copy_loader.step);

    const loader_check_mod = b.createModule(.{
        .root_source_file = b.path("module.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "emacs", .module = emacs_mod },
            platform_c,
        },
    });
    addLoaderIncludes(loader_check_mod, emacs_include);
    const loader_check_obj = b.addObject(.{
        .name = "dyn-loader-module-check",
        .root_module = loader_check_mod,
    });

    const check = b.step("check", "Check that dyn-loader compiles");
    check.dependOn(&loader_check_obj.step);

    const loader_test_mod = b.createModule(.{
        .root_source_file = b.path("module.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "emacs", .module = emacs_mod },
            platform_c,
        },
    });
    addLoaderIncludes(loader_test_mod, emacs_include);
    const loader_tests = b.addTest(.{
        .root_module = loader_test_mod,
    });
    addLoaderRuntimeLibraries(b, loader_tests, target.result);

    const run_loader_tests = b.addRunArtifact(loader_tests);
    const test_step = b.step("test", "Run dyn-loader Zig unit tests");
    test_step.dependOn(&run_loader_tests.step);
}

fn addLoaderIncludes(mod: *std.Build.Module, emacs_include: std.Build.LazyPath) void {
    mod.addIncludePath(emacs_include);
}

fn resolveEmacsIncludePath(b: *std.Build, target_os: std.Target.Os.Tag) std.Build.LazyPath {
    _ = target_os;
    return switch (resolveEmacsIncludeSource(
        b.graph.environ_map.get("EMACS_INCLUDE_DIR"),
        b.graph.environ_map.get("EMACS_SOURCE_DIR"),
    )) {
        .include_dir => |dir| .{ .cwd_relative = dir },
        .source_dir => |dir| blk: {
            const generated = b.addWriteFiles();
            const header = generateEmacsModuleHeader(b.allocator, dir) catch |err|
                std.debug.panic("failed to generate emacs-module.h from {s}: {s}", .{
                    dir,
                    @errorName(err),
                });
            _ = generated.add("emacs-module.h", header);
            break :blk generated.getDirectory();
        },
        .vendored => b.path("../../include"),
    };
}

fn resolveEmacsIncludeSource(
    emacs_include_dir: ?[]const u8,
    emacs_source_dir: ?[]const u8,
) EmacsIncludeSource {
    if (emacs_include_dir) |dir| return .{ .include_dir = dir };
    if (emacs_source_dir) |dir| return .{ .source_dir = dir };
    return .vendored;
}

fn generateEmacsModuleHeader(allocator: std.mem.Allocator, source_dir: []const u8) ![]u8 {
    const src_dir = try std.fs.path.join(allocator, &.{ source_dir, "src" });
    defer allocator.free(src_dir);

    const template_path = try std.fs.path.join(allocator, &.{ src_dir, "emacs-module.in.h" });
    defer allocator.free(template_path);

    var header = try readFileAllocAbsolute(allocator, template_path);
    errdefer allocator.free(header);

    const major_version = try detectEmacsModuleVersion(allocator, src_dir);
    const version_text = try std.fmt.allocPrint(allocator, "{d}", .{major_version});
    defer allocator.free(version_text);

    header = try replaceOwned(allocator, header, "@emacs_major_version@", version_text);

    var version: usize = 25;
    while (version <= major_version) : (version += 1) {
        const fragment_name = try std.fmt.allocPrint(allocator, "module-env-{d}.h", .{version});
        defer allocator.free(fragment_name);
        const fragment_path = try std.fs.path.join(allocator, &.{ src_dir, fragment_name });
        defer allocator.free(fragment_path);
        const fragment = try readFileAllocAbsolute(allocator, fragment_path);
        defer allocator.free(fragment);

        const placeholder = try std.fmt.allocPrint(allocator, "@module_env_snippet_{d}@", .{version});
        defer allocator.free(placeholder);

        header = try replaceOwned(allocator, header, placeholder, fragment);
    }

    return header;
}

fn detectEmacsModuleVersion(allocator: std.mem.Allocator, src_dir: []const u8) !usize {
    var max_version: usize = 0;
    var version: usize = 25;
    while (version < 80) : (version += 1) {
        const fragment_name = try std.fmt.allocPrint(allocator, "module-env-{d}.h", .{version});
        defer allocator.free(fragment_name);
        const fragment_path = try std.fs.path.join(allocator, &.{ src_dir, fragment_name });
        defer allocator.free(fragment_path);

        if (pathExistsAbsolute(fragment_path)) {
            max_version = version;
        }
    }

    if (max_version == 0) return error.EmacsModuleFragmentsNotFound;
    return max_version;
}

fn replaceOwned(
    allocator: std.mem.Allocator,
    text: []u8,
    needle: []const u8,
    replacement: []const u8,
) ![]u8 {
    const replaced = try std.mem.replaceOwned(u8, allocator, text, needle, replacement);
    allocator.free(text);
    return replaced;
}

fn readFileAllocAbsolute(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const file = try std.Io.Dir.openFileAbsolute(io.io(), path, .{});
    defer file.close(io.io());
    var reader = file.reader(io.io(), &.{});
    return reader.interface.allocRemaining(allocator, .unlimited);
}

fn pathExistsAbsolute(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io.io(), path, .{}) catch return false;
    return true;
}

fn addLoaderRuntimeLibraries(
    _: *std.Build,
    step: *std.Build.Step.Compile,
    resolved_target: std.Target,
) void {
    switch (resolved_target.os.tag) {
        .windows => step.root_module.linkSystemLibrary("kernel32", .{}),
        .linux, .freebsd, .netbsd, .openbsd, .dragonfly => step.root_module.linkSystemLibrary("dl", .{}),
        else => {},
    }
}

fn loaderModuleOutputName(target_os: std.Target.Os.Tag) []const u8 {
    return switch (target_os) {
        .macos => "bin/dyn-loader-module.dylib",
        .windows => "bin/dyn-loader-module.dll",
        else => "bin/dyn-loader-module.so",
    };
}

fn shouldStripBinaries(optimize: std.builtin.Optimize, target_os: std.Target.Os.Tag) bool {
    return optimize != .debug and target_os != .windows;
}

test "emacs include resolution prefers include dir override" {
    const source = resolveEmacsIncludeSource("fixtures/headers", "fixtures/emacs-source");
    try std.testing.expect(source == .include_dir);
    try std.testing.expectEqualStrings("fixtures/headers", source.include_dir);
}

test "emacs include resolution prefers source dir over vendored header" {
    const source = resolveEmacsIncludeSource(null, "fixtures/emacs-source");
    try std.testing.expect(source == .source_dir);
    try std.testing.expectEqualStrings("fixtures/emacs-source", source.source_dir);
}

test "emacs include resolution falls back to vendored header" {
    const source = resolveEmacsIncludeSource(null, null);
    try std.testing.expect(source == .vendored);
}

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(
        std.lang.Optimize,
        "optimize",
        "Optimization mode (default: fast)",
    ) orelse .fast;

    // The two bundles' Info.plists, written from here rather than shipped as files:
    // each holds the identifier the grants are keyed to, which belongs next to the
    // bundle layout it describes.
    const plists = b.addWriteFiles();

    const exe = b.addExecutable(.{
        .name = "kxdesk",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    wire(b, exe.root_module, target, optimize);

    // The root helper behind `kxdesk shadow`: it embeds the arm64e Dock stub and
    // injects it through debugserver. Built as a separate binary so the CLI and
    // its test root do not carry the injection code.
    const stub_blob = shadowStub(b);
    const shadow_helper_exe = b.addExecutable(.{
        .name = "kxdesk-shadow-helper",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/shadow_helper.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    shadow_helper_exe.root_module.addIncludePath(b.path("src"));
    shadow_helper_exe.root_module.addCSourceFile(.{
        .file = b.path("src/shadow_helper.c"),
        .flags = &.{ "-Wall", "-Wextra", "-Wno-unused-parameter" },
    });
    shadow_helper_exe.root_module.addCSourceFile(.{
        .file = b.path("src/shadow_rsp.c"),
        .flags = &.{ "-Wall", "-Wextra", "-Wno-unused-parameter" },
    });
    shadow_helper_exe.root_module.addCSourceFile(.{
        .file = stub_blob,
        .flags = &.{},
    });
    shadow_helper_exe.root_module.linkFramework("CoreFoundation", .{});
    shadow_helper_exe.root_module.linkFramework("Security", .{});
    shadow_helper_exe.root_module.linkFramework("SystemConfiguration", .{});
    b.installArtifact(shadow_helper_exe);

    // `kxdesk version` reports the version the binary was built from, so it is
    // read out of the manifest here and injected as a build option.
    const options = b.addOptions();
    options.addOption([]const u8, "version", manifestVersion(b));
    exe.root_module.addOptions("build_options", options);

    b.installArtifact(exe);

    app(b, "kxdesk", exe, plists.add("kxdesk.plist",
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\    <key>CFBundleIdentifier</key>
        \\    <string>org.kdressler.kxdesk</string>
        \\    <key>CFBundleName</key>
        \\    <string>kxdesk</string>
        \\    <key>CFBundleExecutable</key>
        \\    <string>kxdesk</string>
        \\    <key>CFBundlePackageType</key>
        \\    <string>APPL</string>
        \\    <key>LSMinimumSystemVersion</key>
        \\    <string>13.0</string>
        \\    <!-- An agent: no Dock icon, no menu bar, no window. -->
        \\    <key>LSUIElement</key>
        \\    <true/>
        \\    <key>CFBundleIconFile</key>
        \\    <string>kxdesk</string>
        \\</dict>
        \\</plist>
        \\
    ), b.path("assets/kxdesk.icns"));

    const t = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    wire(b, t.root_module, target, optimize);

    const run = b.addRunArtifact(t);
    b.step("test", "Run unit tests").dependOn(&run.step);
}

/// Everything a kxdesk module is built against: SQLite and the platform seam.
fn wire(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) void {
    const sqlite = b.addTranslateC(.{
        .root_source_file = b.path("vendor/sqlite.h"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("sqlite", sqlite.createModule());
    mod.linkSystemLibrary("sqlite3", .{});

    mod.addIncludePath(b.path("vendor"));
    mod.addIncludePath(b.path("src"));
    mod.addCSourceFile(.{
        .file = b.path("src/platform.m"),
        .flags = &.{ "-fobjc-arc", "-Wall", "-Wextra", "-Wno-unused-parameter" },
    });
    mod.linkFramework("CoreFoundation", .{});
    mod.linkFramework("SystemConfiguration", .{});
}

/// The arm64e blob mapped into Dock by `kxdesk-shadow-helper`, emitted as a C
/// byte array the helper's C source can embed.
fn shadowStub(b: *std.Build) std.Build.LazyPath {
    const compile = b.addSystemCommand(&.{
        "/usr/bin/xcrun",            "clang",
        "-arch",                     "arm64e",
        "-mmacosx-version-min=13.0", "-O2",
        "-fno-stack-protector",      "-fno-stack-check",
        "-fno-builtin",              "-nostdlib",
        "-Wl,-e,_shadow_entry",
    });
    compile.addFileArg(b.path("src/shadow_stub.c"));
    compile.addArg("-o");
    const stub = compile.addOutputFileArg("shadow_stub");
    compile.addArg("-lSystem");

    const xxd = b.addSystemCommand(&.{ "/usr/bin/xxd", "-i", "-n", "kx_shadow_stub" });
    xxd.addFileArg(stub);
    return xxd.addOutputFileArg("shadow_stub_blob.c");
}

/// Stage the `.app` bundle around a plain executable and sign it with the
/// machine's stable identity.
fn app(
    b: *std.Build,
    name: []const u8,
    exe: *std.Build.Step.Compile,
    info: std.Build.LazyPath,
    icon: ?std.Build.LazyPath,
) void {
    const directory = b.graph.path(.install_prefix, b.fmt("{s}.app", .{name}));
    const contents = directory.path(b, "Contents");
    const macos = contents.path(b, "MacOS");

    const stage = b.addSystemCommand(&.{"mkdir"});
    stage.addArg("-p");
    stage.addFileArg(macos);

    const copy = b.addSystemCommand(&.{"cp"});
    copy.addFileArg(exe.getEmittedBin());
    copy.addFileArg(macos.path(b, exe.name));
    copy.step.dependOn(&stage.step);

    const install_info = b.addSystemCommand(&.{"cp"});
    install_info.addFileArg(info);
    install_info.addFileArg(contents.path(b, "Info.plist"));
    install_info.step.dependOn(&copy.step);

    var last: *std.Build.Step = &install_info.step;
    if (icon) |file| {
        const resources = b.addSystemCommand(&.{"mkdir"});
        resources.addArg("-p");
        resources.addFileArg(contents.path(b, "Resources"));
        resources.step.dependOn(&install_info.step);

        const install_icon = b.addSystemCommand(&.{"cp"});
        install_icon.addFileArg(file);
        install_icon.addFileArg(contents.path(b, "Resources").path(b, b.fmt("{s}.icns", .{name})));
        install_icon.step.dependOn(&resources.step);
        last = &install_icon.step;
    }

    const sign = b.addSystemCommand(&.{"bash"});
    sign.addFileArg(b.path("sign.sh"));
    sign.addFileArg(directory);
    sign.step.dependOn(last);

    b.getInstallStep().dependOn(&sign.step);
}

/// The version build.zig.zon declares.
fn manifestVersion(b: *std.Build) []const u8 {
    const Manifest = struct { version: []const u8 };

    const path = b.root.joinStringZ(b.allocator, "build.zig.zon") catch
        @panic("build.zig.zon path could not be resolved");
    const source = std.Io.Dir.cwd().readFileAllocOptions(
        b.graph.io,
        path,
        b.allocator,
        .unlimited,
        .of(u8),
        0,
    ) catch @panic("build.zig.zon could not be read");

    var arena_state: std.heap.ArenaAllocator = .init(b.allocator);
    defer arena_state.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const manifest = std.zon.parse.fromSlice(Manifest, .{
        .gpa = b.allocator,
        .arena = arena_state.allocator(),
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch @panic("build.zig.zon does not declare a version");

    return b.allocator.dupe(u8, manifest.version) catch @panic("out of memory");
}

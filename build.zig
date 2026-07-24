const std = @import("std");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});

    // ─── NDK sysroot ──────────────────────────────────────────────────────
    // Resolve in order: -Dndk > $ANDROID_NDK_HOME > error
    // -Dndk should point to the sysroot (contains usr/include, usr/lib).
    // $ANDROID_NDK_HOME should point to the NDK root — we derive sysroot from it.
    const ndk_sysroot = blk: {
        // 1. Explicit -Dndk option (must be sysroot path)
        if (b.option([]const u8, "ndk", "Android NDK sysroot path")) |s| break :blk s;

        // 2. $ANDROID_NDK_HOME → derive sysroot
        if (b.graph.environ_map.get("ANDROID_NDK_HOME")) |ndk_home| {
            const host_os = @import("builtin").os.tag;
            const host_tag = switch (host_os) {
                .macos => "darwin-x86_64",
                .linux => "linux-x86_64",
                .windows => "windows-x86_64",
                else => break :blk "",
            };
            break :blk b.pathJoin(&.{
                ndk_home,
                "toolchains/llvm/prebuilt",
                host_tag,
                "sysroot",
            });
        }

        break :blk "";
    };

    const api = b.option([]const u8, "api", "Android API level") orelse "29";

    if (ndk_sysroot.len == 0) {
        std.debug.print("ERROR: NDK not found.\n", .{});
        std.debug.print("Set $ANDROID_NDK_HOME or pass -Dndk=<sysroot>\n", .{});
        std.debug.print("  zig build -Dndk=/path/to/sysroot\n", .{});
        std.debug.print("  export ANDROID_NDK_HOME=/path/to/ndk && zig build\n", .{});
        return;
    }

    // ─── Zygisk bindings module (shared by both ABIs) ─────────────────────
    const zygisk_mod = b.addModule("zygisk", .{
        .root_source_file = b.path("zygisk.zig"),
    });

    // ─── Build both ABIs ──────────────────────────────────────────────────
    // Zygisk requires zygisk/<abi>.so for each supported ABI.
    buildAbi(b, makeAbiConfig("arm64-v8a", .aarch64, "aarch64-linux-android", ndk_sysroot, api, optimize, zygisk_mod));
    buildAbi(b, makeAbiConfig("armeabi-v7a", .arm, "arm-linux-androideabi", ndk_sysroot, api, optimize, zygisk_mod));

    // ─── module.prop ──────────────────────────────────────────────────────
    b.installFile("module.prop", "module.prop");

    // ─── zip step: package Magisk module ──────────────────────────────────
    const zip_cmd = b.addSystemCommand(&.{
        "zip", "-r", "zigysk_example.zip", "module.prop", "zygisk/",
    });
    zip_cmd.setCwd(b.path("zig-out"));
    zip_cmd.step.dependOn(b.getInstallStep());

    const zip_step = b.step("zip", "Package Magisk module zip");
    zip_step.dependOn(&zip_cmd.step);
}

const AbiConfig = struct {
    name: []const u8,
    arch: std.Target.Cpu.Arch,
    triple: []const u8,
    ndk: []const u8,
    api: []const u8,
    optimize: std.builtin.OptimizeMode,
    zygisk_mod: *std.Build.Module,
};

fn makeAbiConfig(
    name: []const u8,
    arch: std.Target.Cpu.Arch,
    triple: []const u8,
    ndk: []const u8,
    api: []const u8,
    optimize: std.builtin.OptimizeMode,
    zygisk_mod: *std.Build.Module,
) AbiConfig {
    return .{
        .name = name,
        .arch = arch,
        .triple = triple,
        .ndk = ndk,
        .api = api,
        .optimize = optimize,
        .zygisk_mod = zygisk_mod,
    };
}

fn buildAbi(b: *std.Build, cfg: AbiConfig) void {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = cfg.arch,
        .os_tag = .linux,
        .abi = .android,
    });

    // Generate libc.txt — tells Zig where Android Bionic headers and libs are.
    const libc_txt = b.fmt(
        \\include_dir={s}/usr/include
        \\sys_include_dir={s}/usr/include/{s}
        \\crt_dir={s}/usr/lib/{s}/{s}
        \\msvc_lib_dir=
        \\kernel32_lib_dir=
        \\gcc_dir=
        \\
    , .{ cfg.ndk, cfg.ndk, cfg.triple, cfg.ndk, cfg.triple, cfg.api });

    const libc_file = b.addWriteFiles();
    const libc_lazy = libc_file.add(b.fmt("libc-{s}.txt", .{cfg.name}), libc_txt);

    const lib = b.addLibrary(.{
        .name = b.fmt("module-{s}", .{cfg.name}),
        .root_module = b.createModule(.{
            .root_source_file = b.path("example/example.zig"),
            .target = target,
            .optimize = cfg.optimize,
        }),
        .linkage = .dynamic,
    });

    lib.root_module.addImport("zygisk", cfg.zygisk_mod);
    lib.setLibCFile(libc_lazy);
    lib.root_module.link_libc = true;

    // NDK library path — for linkSystemLibrary("log") to find liblog.so
    const lib_dir = b.pathJoin(&.{ cfg.ndk, "usr/lib", cfg.triple, cfg.api });
    lib.root_module.addLibraryPath(.{ .cwd_relative = lib_dir });
    lib.root_module.linkSystemLibrary("log", .{});

    // Install as zygisk/<abi>.so (Zygisk expects exact filename, no lib prefix)
    const install = b.addInstallFile(lib.getEmittedBin(), b.fmt("zygisk/{s}.so", .{cfg.name}));
    install.step.dependOn(&lib.step);
    b.getInstallStep().dependOn(&install.step);
}

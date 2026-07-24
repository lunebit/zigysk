// example.zig — Test module for zigysk bindings.
//
// Verifies every Zygisk API method + JNI helpers + Log.
// Check: adb logcat -s ZigyskTest

const std = @import("std");
const zygisk = @import("zygisk");

/// Companion process handler — runs in a root daemon.
fn companion(fd: c_int) void {
    _ = fd;
    zygisk.Log.info("companion: handler called", .{});
}

const Module = struct {
    /// Called when module is loaded into a process (before any specialize).
    pub fn onLoad(api: *zygisk.Api, env: *zygisk.JNIEnv) void {
        zygisk.Log.setTag("ZigyskTest");

        // getModuleDir
        zygisk.Log.info("getModuleDir: {d}", .{api.getModuleDir()});

        // getFlags
        zygisk.Log.info("getFlags: denylist={} root={}", .{
            api.isOnDenyList(),
            api.isGrantedRoot(),
        });

        // getJavaVM
        zygisk.Log.info("getJavaVM: {}", .{zygisk.getJavaVM(env) != null});
    }

    /// Called before app specialization (zygote privilege, no sandbox).
    pub fn preAppSpecialize(api: *zygisk.Api, args: *zygisk.AppSpecializeArgs) void {
        const env = zygisk.getEnv();
        const allocator = std.heap.c_allocator;

        // getUtf8String — read package name
        const nice_jstr: zygisk.JString = args.nice_name.*;
        if (zygisk.getUtf8String(env, nice_jstr, allocator)) |result| {
            if (result) |name| {
                defer allocator.free(name);
                zygisk.Log.info("preApp: {s} uid={d}", .{ name, args.uid.* });
            }
        } else |_| {}

        // exemptFd
        zygisk.Log.info("exemptFd: {}", .{api.exemptFd(-1)});

        // connectCompanion (close fd after check)
        const companion_fd = api.connectCompanion();
        zygisk.Log.info("connectCompanion: {d}", .{companion_fd});
        if (companion_fd >= 0) {
            _ = std.os.linux.close(@intCast(companion_fd));
        }
    }

    /// Called after app specialization (app sandbox active).
    pub fn postAppSpecialize(api: *zygisk.Api, args: *zygisk.AppSpecializeArgs) void {
        _ = api;
        _ = args;
        zygisk.Log.info("postApp: OK", .{});
    }

    /// Called before system_server specialization (zygote privilege).
    /// Note: logcat may not be available yet.
    pub fn preServerSpecialize(api: *zygisk.Api, args: *zygisk.ServerSpecializeArgs) void {
        _ = api;
        _ = args;
        zygisk.Log.info("preServer: OK", .{});
    }

    /// Called after system_server specialization (system_server privilege).
    pub fn postServerSpecialize(api: *zygisk.Api, args: *zygisk.ServerSpecializeArgs) void {
        _ = api;
        _ = args;
        zygisk.Log.info("postServer: OK", .{});
    }
};

comptime {
    zygisk.register(Module);
    zygisk.registerCompanion(companion);
}

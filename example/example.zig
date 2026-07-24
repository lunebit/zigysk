// example.zig — Test module for zigysk bindings.
//
// Verifies every Zygisk API method + JNI helpers.
// Check: adb logcat -s ZigyskTest

const std = @import("std");
const zygisk = @import("zygisk");

// Android logcat (linked via liblog in build.zig)
extern fn __android_log_print(prio: c_int, tag: [*:0]const u8, fmt: [*:0]const u8, ...) c_int;

const LOGI: c_int = 4; // ANDROID_LOG_INFO
const TAG: [*:0]const u8 = "ZigyskTest";

/// Companion process handler — runs in a root daemon.
/// Receives a socket fd for IPC with the module in app processes.
fn companion(fd: c_int) void {
    _ = fd;
    _ = __android_log_print(LOGI, TAG, "companion: handler called");
}

const Module = struct {
    /// Called when module is loaded into a process (before any specialize).
    pub fn onLoad(api: *zygisk.Api, env: *zygisk.JNIEnv) void {
        // getModuleDir — fd to module directory (only valid in pre-specialize)
        _ = __android_log_print(LOGI, TAG, "getModuleDir: %d", api.getModuleDir());

        // getFlags — process state
        _ = __android_log_print(LOGI, TAG, "getFlags: denylist=%d root=%d",
            @as(c_int, if (api.isOnDenyList()) 1 else 0),
            @as(c_int, if (api.isGrantedRoot()) 1 else 0));

        // getJavaVM — extract JavaVM from JNIEnv
        _ = __android_log_print(LOGI, TAG, "getJavaVM: %d",
            @as(c_int, if (zygisk.getJavaVM(env) != null) 1 else 0));
    }

    /// Called before app specialization (zygote privilege, no sandbox).
    pub fn preAppSpecialize(api: *zygisk.Api, args: *zygisk.AppSpecializeArgs) void {
        const env = zygisk.getEnv();
        const allocator = std.heap.c_allocator;

        // getUtf8String — read package name from args.nice_name (jstring)
        // nice_name is *JString (pointer to JNI string handle), deref to get JString
        const nice_jstr: zygisk.JString = args.nice_name.*;
        if (zygisk.getUtf8String(env, nice_jstr, allocator)) |result| {
            if (result) |name| {
                defer allocator.free(name); // free the allocated copy
                // name is [:0]u8 — safe to pass as %s to C functions
                _ = __android_log_print(LOGI, TAG, "preApp: %s uid=%d",
                    name.ptr, args.uid.*);
            }
        } else |_| {
            // getUtf8String failed — JNI not available or string is null
        }

        // exemptFd — test with -1 (no-op, returns true)
        _ = __android_log_print(LOGI, TAG, "exemptFd: %d",
            @as(c_int, if (api.exemptFd(-1)) 1 else 0));

        // connectCompanion — returns socket fd to root daemon, or -1
        // Must close the fd after use to avoid leak.
        const companion_fd = api.connectCompanion();
        _ = __android_log_print(LOGI, TAG, "connectCompanion: %d", companion_fd);
        if (companion_fd >= 0) {
            _ = std.os.linux.close(@intCast(companion_fd));
        }
    }

    /// Called after app specialization (app sandbox active).
    pub fn postAppSpecialize(api: *zygisk.Api, args: *zygisk.AppSpecializeArgs) void {
        _ = api;
        _ = args;
        _ = __android_log_print(LOGI, TAG, "postApp: OK");
    }

    /// Called before system_server specialization (zygote privilege).
    /// Note: logcat may not be available yet — this log may not appear.
    pub fn preServerSpecialize(api: *zygisk.Api, args: *zygisk.ServerSpecializeArgs) void {
        _ = api;
        _ = args;
        _ = __android_log_print(LOGI, TAG, "preServer: OK");
    }

    /// Called after system_server specialization (system_server privilege).
    pub fn postServerSpecialize(api: *zygisk.Api, args: *zygisk.ServerSpecializeArgs) void {
        _ = api;
        _ = args;
        _ = __android_log_print(LOGI, TAG, "postServer: OK");
    }
};

// Generate zygisk_module_entry and zygisk_companion_entry exports.
comptime {
    zygisk.register(Module);
    zygisk.registerCompanion(companion);
}

// zygisk.zig — Zygisk API bindings for Zig (API version 4).
//
// Pure Zig implementation of the Zygisk module API.
// No C++ dependency — everything compiled with `zig build`.
//
// Usage:
//   const zygisk = @import("zygisk");
//
//   const MyModule = struct {
//       pub fn onLoad(api: *zygisk.Api, env: *zygisk.JNIEnv) void { ... }
//       pub fn preAppSpecialize(api: *zygisk.Api, args: *zygisk.AppSpecializeArgs) void { ... }
//   };
//
//   comptime {
//       zygisk.register(MyModule);
//   }

const std = @import("std");

/// Zygisk API version (matches ZYGISK_API_VERSION in zygisk.hpp).
pub const API_VERSION: c_long = 4;

// ─── JNI types ───────────────────────────────────────────────────────────────
//
// Zygisk passes C++ JNIEnv* = _JNIEnv* (a struct wrapping a function table).
// We use opaque types because @cImport("jni.h") gives C-mode JNIEnv which is
// a DIFFERENT ABI: C JNIEnv IS the function table pointer directly, while
// C++ JNIEnv is a struct CONTAINING the function table pointer.
//
// Layout: _JNIEnv { const JNINativeInterface* functions; ... }
// Access: env → first 8 bytes → function table → table[index](env, args)

/// Opaque JNIEnv handle (C++ _JNIEnv*).
/// Pass to JNI helpers (getUtf8String, findClass, etc.).
pub const JNIEnv = opaque {};

/// Opaque JavaVM handle. Obtain via getJavaVM() or getJavaVM_global().
pub const JavaVM = opaque {};

/// JNI handle types — opaque pointers, nullable.
pub const JString = ?*anyopaque;
pub const JClass = ?*anyopaque;
pub const JObject = ?*anyopaque;
pub const JThrowable = ?*anyopaque;
pub const JIntArray = ?*anyopaque;
pub const JObjectArray = ?*anyopaque;
pub const JMethodID = ?*anyopaque;
pub const JFieldID = ?*anyopaque;

/// JNI primitive types.
pub const jint = i32;
pub const jlong = i64;
pub const jboolean = u8;

/// Matches C JNINativeMethod struct. Used by hookJniNativeMethods.
pub const JNINativeMethod = extern struct {
    name: [*:0]const u8,
    signature: [*:0]const u8,
    fn_ptr: ?*anyopaque,
};

// ─── Logging ─────────────────────────────────────────────────────────────────
// Zero-allocation logging via stack buffer + __android_log_print.
// Format string is checked at compile time (comptime fmt).

extern fn __android_log_print(prio: c_int, tag: [*:0]const u8, fmt: [*:0]const u8, ...) c_int;

/// Log priority levels (matches Android LOG_* constants).
pub const LogPriority = struct {
    pub const unknown: c_int = 0;
    pub const @"default": c_int = 1;
    pub const verbose: c_int = 2;
    pub const debug: c_int = 3;
    pub const info: c_int = 4;
    pub const warn: c_int = 5;
    pub const @"error": c_int = 6;
    pub const fatal: c_int = 7;
};

/// Logging API. Zero heap allocation — uses a 256-byte stack buffer.
/// Format strings are comptime-checked by std.fmt.
pub const Log = struct {
    /// Global tag for all log messages. Change in onLoad via setTag().
    var tag: [*:0]const u8 = "ZygiskModule";

    /// Set the logcat tag for this module.
    pub fn setTag(new_tag: [*:0]const u8) void {
        tag = new_tag;
    }

    /// Info level (I).
    pub fn info(comptime fmt: []const u8, args: anytype) void {
        format(LogPriority.info, fmt, args);
    }

    /// Warning level (W).
    pub fn warn(comptime fmt: []const u8, args: anytype) void {
        format(LogPriority.warn, fmt, args);
    }

    /// Error level (E).
    pub fn err(comptime fmt: []const u8, args: anytype) void {
        format(LogPriority.@"error", fmt, args);
    }

    /// Debug level (D).
    pub fn debug(comptime fmt: []const u8, args: anytype) void {
        format(LogPriority.debug, fmt, args);
    }

    /// Format and send to logcat. Uses stack buffer, never allocates.
    fn format(prio: c_int, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrintSentinel(&buf, fmt, args, 0) catch {
            // Message too long for 256 bytes — log truncation notice.
            _ = __android_log_print(prio, tag, "(message truncated, %d bytes max)", @as(c_int, 256));
            return;
        };
        _ = __android_log_print(prio, tag, "%s", msg.ptr);
    }
};

// ─── Zygisk enums ────────────────────────────────────────────────────────────

/// Module options for Api.setOption(). Only call in pre[XXX]Specialize.
pub const Option = enum(c_int) {
    /// Force Magisk denylist unmount for this process.
    force_denylist_unmount = 0,
    /// dlclose this module after post[XXX]Specialize.
    /// WARNING: do NOT use if you hooked any functions in the process.
    dlclose_module_library = 1,
};

/// Bit masks for Api.getFlags() return value.
pub const Flags = struct {
    pub const granted_root: u32 = 1 << 0;
    pub const on_denylist: u32 = 1 << 1;
};

// ─── ABI structs (must match zygisk.hpp layout exactly) ──────────────────────

/// Function table passed from Zygisk to module via zygisk_module_entry.
/// Fields may be null on older Zygisk versions — always check before calling.
pub const ApiTable = extern struct {
    impl: ?*anyopaque,
    registerModule: *const fn (*ApiTable, *ModuleAbi) callconv(.c) bool,
    hookJniNativeMethods: ?*const fn (*JNIEnv, [*:0]const u8, [*]JNINativeMethod, c_int) callconv(.c) void,
    pltHookRegister: ?*const fn (u64, u64, [*:0]const u8, ?*anyopaque, ?*?*anyopaque) callconv(.c) void,
    exemptFd: ?*const fn (c_int) callconv(.c) bool,
    pltHookCommit: ?*const fn () callconv(.c) bool,
    connectCompanion: ?*const fn (?*anyopaque) callconv(.c) c_int,
    setOption: ?*const fn (?*anyopaque, c_int) callconv(.c) void,
    getModuleDir: ?*const fn (?*anyopaque) callconv(.c) c_int,
    getFlags: ?*const fn (?*anyopaque) callconv(.c) u32,
};

/// Module ABI — callbacks registered with Zygisk.
/// impl must be non-null (Zygisk skips callbacks if impl is null).
pub const ModuleAbi = extern struct {
    api_version: c_long = API_VERSION,
    impl: ?*anyopaque = null,
    preAppSpecialize: *const fn (?*anyopaque, *AppSpecializeArgs) callconv(.c) void,
    postAppSpecialize: *const fn (?*anyopaque, *const AppSpecializeArgs) callconv(.c) void,
    preServerSpecialize: *const fn (?*anyopaque, *ServerSpecializeArgs) callconv(.c) void,
    postServerSpecialize: *const fn (?*anyopaque, *const ServerSpecializeArgs) callconv(.c) void,
};

/// App process specialization arguments.
/// Passed to preAppSpecialize/postAppSpecialize.
/// All fields are pointers (C++ references = ABI pointers).
/// Access values via `args.field.*` (deref the pointer).
pub const AppSpecializeArgs = extern struct {
    // Required (always present, non-null pointers)
    uid: *jint,
    gid: *jint,
    gids: *JIntArray,
    runtime_flags: *jint,
    rlimits: *JObjectArray,
    mount_external: *jint,
    se_info: *JString,
    nice_name: *JString,
    instruction_set: *JString,
    app_data_dir: *JString,
    // Optional (may be null — check before deref)
    fds_to_ignore: ?*JIntArray = null,
    is_child_zygote: ?*jboolean = null,
    is_top_app: ?*jboolean = null,
    pkg_data_info_list: ?*JObjectArray = null,
    whitelisted_data_info_list: ?*JObjectArray = null,
    mount_data_dirs: ?*jboolean = null,
    mount_storage_dirs: ?*jboolean = null,
};

/// system_server specialization arguments.
pub const ServerSpecializeArgs = extern struct {
    uid: *jint,
    gid: *jint,
    gids: *JIntArray,
    runtime_flags: *jint,
    permitted_capabilities: *jlong,
    effective_capabilities: *jlong,
};

// ─── Api — Zygisk API handle ─────────────────────────────────────────────────
// All methods check for null function pointers (older Zygisk may not have them).

pub const Api = struct {
    table: *ApiTable,

    /// Connect to root companion process. Returns socket fd or -1.
    /// Only works in pre[XXX]Specialize (zygote privilege).
    pub fn connectCompanion(self: *Api) c_int {
        if (self.table.connectCompanion) |f| return f(self.table.impl);
        return -1;
    }

    /// Get module directory fd. Only works in pre[XXX]Specialize.
    /// Returns -1 on error.
    pub fn getModuleDir(self: *Api) c_int {
        if (self.table.getModuleDir) |f| return f(self.table.impl);
        return -1;
    }

    /// Set module option. Only in pre[XXX]Specialize.
    pub fn setOption(self: *Api, opt: Option) void {
        if (self.table.setOption) |f| f(self.table.impl, @intFromEnum(opt));
    }

    /// Get process state flags (denylist, granted root).
    pub fn getFlags(self: *Api) u32 {
        if (self.table.getFlags) |f| return f(self.table.impl);
        return 0;
    }

    /// Check if current process is on Magisk denylist.
    pub fn isOnDenyList(self: *Api) bool {
        return (self.getFlags() & Flags.on_denylist) != 0;
    }

    /// Check if current process has granted root.
    pub fn isGrantedRoot(self: *Api) bool {
        return (self.getFlags() & Flags.granted_root) != 0;
    }

    /// Exempt a file descriptor from being closed during specialization.
    /// Only meaningful in preAppSpecialize. Returns false if fd will be closed.
    pub fn exemptFd(self: *Api, fd: c_int) bool {
        if (self.table.exemptFd) |f| return f(fd);
        return true;
    }

    /// Hook JNI native methods for a class. Replaces registered native methods
    /// with your own. Original function pointer saved in each method's fn_ptr.
    /// If a method is not found, its fn_ptr is set to null.
    pub fn hookJniNativeMethods(self: *Api, env: *JNIEnv, class_name: [*:0]const u8, methods: [*]JNINativeMethod, num: c_int) void {
        if (self.table.hookJniNativeMethods) |f| f(env, class_name, methods, num);
    }

    /// Register a PLT hook for a function in a loaded ELF.
    /// dev+inode uniquely identify the ELF (from /proc/self/maps).
    /// Original function pointer saved to old_func if non-null.
    /// Call pltHookCommit() to apply all registered hooks.
    pub fn pltHookRegister(self: *Api, dev: u64, inode: u64, symbol: [*:0]const u8, new_func: ?*anyopaque, old_func: ?*?*anyopaque) void {
        if (self.table.pltHookRegister) |f| f(dev, inode, symbol, new_func, old_func);
    }

    /// Commit all PLT hooks registered via pltHookRegister.
    pub fn pltHookCommit(self: *Api) bool {
        if (self.table.pltHookCommit) |f| return f();
        return false;
    }
};

// ─── JNI helpers ────────────────────────────────────────────────────────────
//
// All helpers access the JNI function table by stable index (JNI spec).
// _JNIEnv (C++ ABI) first field is the function table pointer.
// Each helper checks if the function pointer is non-null before calling.

const FnPtr = ?*anyopaque;

/// Extract JNI function table from C++ JNIEnv*.
/// _JNIEnv layout: { const JNINativeInterface* functions; ... }
fn jniTable(env: *JNIEnv) [*]const FnPtr {
    // env points to _JNIEnv. Its first field is the function table pointer.
    const env_struct: *const FnPtr = @ptrCast(@alignCast(env));
    const table_ptr = env_struct.* orelse @panic("JNIEnv: function table is null");
    return @ptrCast(@alignCast(table_ptr));
}

/// Read a jstring as a null-terminated allocated byte slice.
/// Caller MUST free the result with `allocator.free(result)`.
/// Returns null if str is null.
/// Returns error.JniNotAvailable if function table entry is null.
/// Returns error.JniGetStringFailed if JNI call returns null.
pub fn getUtf8String(env: *JNIEnv, str: JString, allocator: std.mem.Allocator) !?[:0]u8 {
    if (str == null) return null;
    const table = jniTable(env);

    // GetStringUTFChars — JNI index 169
    const get_chars_ptr = table[169] orelse return error.JniNotAvailable;
    const GetStringUTFChars: *const fn (*JNIEnv, JString, ?*u8) callconv(.c) [*c]const u8 =
        @ptrCast(@alignCast(get_chars_ptr));
    const cstr = GetStringUTFChars(env, str, null);
    if (cstr == null) return error.JniGetStringFailed;
    const cstr_ptr: [*:0]const u8 = @ptrCast(cstr);

    // Release the JNI string copy regardless of whether dupeZ succeeds or fails.
    // If we don't call Release, the JNI implementation may leak memory.
    defer {
        if (table[170]) |release_ptr| {
            const Release: *const fn (*JNIEnv, JString, [*c]const u8) callconv(.c) void =
                @ptrCast(@alignCast(release_ptr));
            Release(env, str, cstr_ptr);
        }
    }

    // dupeZ copies the string AND appends a null terminator.
    // This makes the result safe to pass to C functions expecting [*:0]const u8.
    return try allocator.dupeZ(u8, std.mem.span(cstr_ptr));
}

/// FindClass — JNI index 6. Returns null if class not found.
/// Note: may set a pending Java exception. Check with exceptionCheck().
pub fn findClass(env: *JNIEnv, name: [*:0]const u8) ?JClass {
    const table = jniTable(env);
    const f = table[6] orelse return null;
    const FindClass: *const fn (*JNIEnv, [*:0]const u8) callconv(.c) JClass =
        @ptrCast(@alignCast(f));
    return FindClass(env, name);
}

/// GetMethodID — JNI index 33. Returns null if method not found.
pub fn getMethodID(env: *JNIEnv, clazz: JClass, name: [*:0]const u8, sig: [*:0]const u8) ?JMethodID {
    const table = jniTable(env);
    const f = table[33] orelse return null;
    const GetMethodID: *const fn (*JNIEnv, JClass, [*:0]const u8, [*:0]const u8) callconv(.c) JMethodID =
        @ptrCast(@alignCast(f));
    return GetMethodID(env, clazz, name, sig);
}

/// GetStaticMethodID — JNI index 113. Returns null if method not found.
pub fn getStaticMethodID(env: *JNIEnv, clazz: JClass, name: [*:0]const u8, sig: [*:0]const u8) ?JMethodID {
    const table = jniTable(env);
    const f = table[113] orelse return null;
    const F: *const fn (*JNIEnv, JClass, [*:0]const u8, [*:0]const u8) callconv(.c) JMethodID =
        @ptrCast(@alignCast(f));
    return F(env, clazz, name, sig);
}

/// NewGlobalRef — JNI index 21. Creates a global reference to obj.
/// Global refs survive across JNI calls and threads. Must be freed with
/// deleteGlobalRef. Returns null if obj is null.
pub fn newGlobalRef(env: *JNIEnv, obj: JObject) JObject {
    const table = jniTable(env);
    const f = table[21] orelse return null;
    const F: *const fn (*JNIEnv, JObject) callconv(.c) JObject = @ptrCast(@alignCast(f));
    return F(env, obj);
}

/// DeleteGlobalRef — JNI index 22. Frees a global reference.
/// Do NOT call with null or an already-deleted ref (undefined behavior).
pub fn deleteGlobalRef(env: *JNIEnv, obj: JObject) void {
    const table = jniTable(env);
    if (table[22]) |f| {
        const F: *const fn (*JNIEnv, JObject) callconv(.c) void = @ptrCast(@alignCast(f));
        F(env, obj);
    }
}

/// ExceptionCheck — JNI index 228. Returns true if a Java exception is pending.
pub fn exceptionCheck(env: *JNIEnv) bool {
    const table = jniTable(env);
    if (table[228]) |f| {
        const F: *const fn (*JNIEnv) callconv(.c) jboolean = @ptrCast(@alignCast(f));
        return F(env) != 0;
    }
    return false;
}

/// ExceptionClear — JNI index 17. Clears a pending Java exception.
pub fn exceptionClear(env: *JNIEnv) void {
    const table = jniTable(env);
    if (table[17]) |f| {
        const F: *const fn (*JNIEnv) callconv(.c) void = @ptrCast(@alignCast(f));
        F(env);
    }
}

/// ThrowNew — JNI index 14. Throws a new exception of the given class.
/// Returns 0 on success, negative on failure.
pub fn throwNew(env: *JNIEnv, clazz: JClass, msg: [*:0]const u8) c_int {
    const table = jniTable(env);
    if (table[14]) |f| {
        const F: *const fn (*JNIEnv, JClass, [*:0]const u8) callconv(.c) c_int = @ptrCast(@alignCast(f));
        return F(env, clazz, msg);
    }
    return -1;
}

/// NewStringUTF — JNI index 167. Creates a jstring from a C string.
/// Returns null on failure. The result is a local reference — delete or
/// let it go out of scope.
pub fn newStringUTF(env: *JNIEnv, str: [*:0]const u8) ?JString {
    const table = jniTable(env);
    if (table[167]) |f| {
        const F: *const fn (*JNIEnv, [*:0]const u8) callconv(.c) JString = @ptrCast(@alignCast(f));
        return F(env, str);
    }
    return null;
}

/// GetJavaVM — JNI index 219. Extracts JavaVM from JNIEnv.
/// Returns null if GetJavaVM fails or is unavailable.
pub fn getJavaVM(env: *JNIEnv) ?*JavaVM {
    const table = jniTable(env);
    if (table[219]) |f| {
        const F: *const fn (*JNIEnv, ?*?*JavaVM) callconv(.c) c_int = @ptrCast(@alignCast(f));
        var vm: ?*JavaVM = null;
        // GetJavaVM returns JNI_OK (0) on success
        if (F(env, &vm) == 0) return vm;
    }
    return null;
}

// ─── Global state ────────────────────────────────────────────────────────────
// Set once during zygisk_module_entry (before any callback).
// Safe because Zygisk guarantees entry() is called before pre/post callbacks.

/// Zygisk API handle. Access via getApi().
var g_api: Api = undefined;

/// Saved JNIEnv. Access via getEnv().
var g_env: *JNIEnv = undefined;

/// Saved JavaVM. Access via getJavaVM_global(). May be null if GetJavaVM failed.
var g_vm: ?*JavaVM = null;

/// Get the Zygisk API handle.
pub fn getApi() *Api {
    return &g_api;
}

/// Get the saved JNIEnv (valid in all callbacks after onLoad).
pub fn getEnv() *JNIEnv {
    return g_env;
}

/// Get the saved JavaVM (for AttachCurrentThread in background threads).
pub fn getJavaVM_global() ?*JavaVM {
    return g_vm;
}

// ─── Module registration ────────────────────────────────────────────────────

/// Register a module struct with Zygisk. Call in `comptime { ... }` block.
///
/// Module is a struct type that may declare any subset of these callbacks:
///   pub fn onLoad(api: *Api, env: *JNIEnv) void
///   pub fn preAppSpecialize(api: *Api, args: *AppSpecializeArgs) void
///   pub fn postAppSpecialize(api: *Api, args: *AppSpecializeArgs) void
///   pub fn preServerSpecialize(api: *Api, args: *ServerSpecializeArgs) void
///   pub fn postServerSpecialize(api: *Api, args: *ServerSpecializeArgs) void
///
/// All callbacks are optional — declare only what you need.
/// Missing callbacks are silently skipped (comptime @hasDecl check).
pub fn register(comptime Module: type) void {
    const Gen = struct {
        // Zygisk requires impl != null to call callbacks.
        // We use a dummy address — it's passed back as first arg to our
        // callbacks but we ignore it (Zygisk passes ModuleBase* in C++).
        var dummy_impl: u8 = 0;

        var abi: ModuleAbi = .{
            .api_version = API_VERSION,
            .impl = @ptrCast(&dummy_impl),
            .preAppSpecialize = preAppCb,
            .postAppSpecialize = postAppCb,
            .preServerSpecialize = preServerCb,
            .postServerSpecialize = postServerCb,
        };

        fn preAppCb(_: ?*anyopaque, args: *AppSpecializeArgs) callconv(.c) void {
            if (@hasDecl(Module, "preAppSpecialize")) {
                Module.preAppSpecialize(&g_api, args);
            }
        }

        fn postAppCb(_: ?*anyopaque, args: *const AppSpecializeArgs) callconv(.c) void {
            if (@hasDecl(Module, "postAppSpecialize")) {
                // @constCast: Zygisk passes const args in post-callbacks.
                // Modifying args in post-callbacks has no effect on specialization.
                Module.postAppSpecialize(&g_api, @constCast(args));
            }
        }

        fn preServerCb(_: ?*anyopaque, args: *ServerSpecializeArgs) callconv(.c) void {
            if (@hasDecl(Module, "preServerSpecialize")) {
                Module.preServerSpecialize(&g_api, args);
            }
        }

        fn postServerCb(_: ?*anyopaque, args: *const ServerSpecializeArgs) callconv(.c) void {
            if (@hasDecl(Module, "postServerSpecialize")) {
                Module.postServerSpecialize(&g_api, @constCast(args));
            }
        }

        // Entry point — Zygisk calls this when loading the module .so.
        fn entry(table: *ApiTable, env: *JNIEnv) callconv(.c) void {
            g_api = .{ .table = table };
            g_env = env;

            // Save JavaVM early — needed for background thread JNI access.
            g_vm = getJavaVM(env);

            // Register our ABI with Zygisk. If this fails, Zygisk won't
            // call any of our callbacks.
            if (!table.registerModule(table, &abi)) return;

            // Call user's onLoad if declared.
            if (@hasDecl(Module, "onLoad")) {
                Module.onLoad(&g_api, env);
            }
        }
    };

    @export(&Gen.entry, .{ .name = "zygisk_module_entry", .linkage = .strong });
}

/// Register a companion process handler. Call in `comptime { ... }` block.
/// The handler runs in a root daemon process and receives a socket fd
/// for IPC with the module in app processes.
pub fn registerCompanion(comptime handler: fn (c_int) void) void {
    const Gen = struct {
        fn entry(client: c_int) callconv(.c) void {
            handler(client);
        }
    };
    @export(&Gen.entry, .{ .name = "zygisk_companion_entry", .linkage = .strong });
}

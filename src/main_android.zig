//! Android 入口：NativeActivity → 起一个应用线程跑现有的 `main.main`。
//!
//! 做法：`ANativeActivity_onCreate` 里注册回调；窗口（ANativeWindow）与输入队列
//! （AInputQueue）就绪后置位并用信号量唤醒应用线程；应用线程构造一个最小的
//! `std.process.Init`（gpa / io / 空 argv），然后进入与桌面完全相同的 `main.main`。
//!
//! 注意：这里不碰 UI 逻辑——UI、渲染、音频全部复用桌面实现，只换了窗口层。

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c/android_activity.zig");
const window = @import("window.zig");

/// 全局：NativeActivity 回调与应用线程之间的交接点
var g_activity: ?*c.ANativeActivity = null;
var g_app: ?*window.Window = null;
var g_started: bool = false;

fn runAppThread() void {
    std.debug.print("[android] window ready {d}x{d}\n", .{ g_app.?.width, g_app.?.height });

    var threaded = std.Io.Threaded.init(std.heap.c_allocator, .{});
    const io = threaded.io();

    const arena_p = std.heap.c_allocator.create(std.heap.ArenaAllocator) catch return;
    arena_p.* = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    const env_p = std.heap.c_allocator.create(std.process.Environ.Map) catch return;
    env_p.* = std.process.Environ.Map.init(std.heap.c_allocator);
    const init: std.process.Init = .{
        .minimal = .{ .environ = .empty, .args = .{ .vector = &.{} } },
        .arena = arena_p,
        .gpa = std.heap.c_allocator,
        .io = io,
        .environ_map = env_p,
        .preopens = .empty,
    };

    const code = main_mod.main(init) catch |e| blk: {
        std.debug.print("[android] main error: {s}\n", .{@errorName(e)});
        logE("main-error");
        break :blk @as(u8, 1);
    };
    std.debug.print("[android] main returned {d}\n", .{code});
}

const main_mod = @import("main.zig");

extern fn __android_log_print(prio: c_int, tag: [*:0]const u8, fmt: [*:0]const u8, ...) c_int;
fn logE(msg: [*:0]const u8) void {
    _ = __android_log_print(6, "Sawdust", "%s", msg);
}

// ── 屏幕密度：走 NDK 的 AConfiguration ──
//
// 以前是 Java 层 `MainActivity.onCreate` 把 densityDpi 写进 data/density.txt，
// native 再读回来。加那层只是为了顺带拦返回键；返回键现在已经在 `pollEvents`
// 里统一标成"已处理"（`AInputQueue_finishEvent(q, e, 1)`），系统不会再 finish
// 掉 Activity —— Java 层整个可以不要了。
//
// `c/android_activity.zig` 是从 activity.h 生成的，不含 configuration.h 那几个
// 函数；它们一共四个、签名多年没动，就直接手写 extern，不为这点东西重跑
// translate-c（重跑会把整份绑定一起搅一遍）。
const AConfiguration = opaque {};
extern fn AConfiguration_new() ?*AConfiguration;
extern fn AConfiguration_delete(config: ?*AConfiguration) void;
extern fn AConfiguration_fromAssetManager(out: ?*AConfiguration, am: ?*c.AAssetManager) void;
extern fn AConfiguration_getDensity(config: ?*AConfiguration) i32;

/// 读屏幕密度（dpi）。拿不到就返回 0，上层退回默认画布。
fn readDensityDpi(act: *c.ANativeActivity) i32 {
    const am = act.assetManager orelse return 0;
    const cfg = AConfiguration_new() orelse return 0;
    defer AConfiguration_delete(cfg);
    AConfiguration_fromAssetManager(cfg, am);
    return AConfiguration_getDensity(cfg);
}

// ── NativeActivity 回调 ──

fn onNativeWindowCreated(activity: ?*c.ANativeActivity, w: ?*c.ANativeWindow) callconv(.c) void {
    _ = activity;
    const app = g_app orelse return;
    app.attachWindow(w);
    if (!g_started) {
        g_started = true;
        const t = std.Thread.spawn(.{ .stack_size = 4 * 1024 * 1024 }, runAppThread, .{}) catch {
            return;
        };
        t.detach();
    }
}

fn onNativeWindowResized(activity: ?*c.ANativeActivity, w: ?*c.ANativeWindow) callconv(.c) void {
    _ = activity;
    _ = g_app orelse return;
    if (w) |win| {
        const pw = c.ANativeWindow_getWidth(win);
        const ph = c.ANativeWindow_getHeight(win);
        if (pw > 0 and ph > 0) {
            // 尺寸变了要重设缓冲格式（否则 surface 仍按旧尺寸分配 → 拉伸/黑边）
            _ = c.ANativeWindow_setBuffersGeometry(win, pw, ph, 1);
            // 更新全局物理尺寸并置"画布待重算"标志；**由主循环那个 Window 实例**
            // 在下一帧 pollEvents 里按新尺寸重排画布（这里能摸到的 g_app 不是
            // 在画的那个实例，直接调它的 refreshCanvasSize 是白算）。
            // 分屏 / 折叠屏展开 / 平板窗口化 / 分辨率切换都会触发这里。
            @import("window_android.zig").setWindowSize(@intCast(pw), @intCast(ph));
        }
    }
}

fn onNativeWindowDestroyed(activity: ?*c.ANativeActivity, w: ?*c.ANativeWindow) callconv(.c) void {
    _ = activity;
    _ = w;
    if (g_app) |app| app.attachWindow(null);
}

fn onInputQueueCreated(activity: ?*c.ANativeActivity, q: ?*c.AInputQueue) callconv(.c) void {
    _ = activity;
    if (g_app) |app| app.attachQueue(q);
}

fn onInputQueueDestroyed(activity: ?*c.ANativeActivity, q: ?*c.AInputQueue) callconv(.c) void {
    _ = activity;
    _ = q;
    if (g_app) |app| app.attachQueue(null);
}

fn onPause(activity: ?*c.ANativeActivity) callconv(.c) void {
    _ = activity;
    @import("window_android.zig").setPaused(true);
}

fn onResume(activity: ?*c.ANativeActivity) callconv(.c) void {
    _ = activity;
    @import("window_android.zig").setPaused(false);
}

fn onDestroy(activity: ?*c.ANativeActivity) callconv(.c) void {
    _ = activity;
    // 主循环读的是全局退出标志（g_app 和主线程用的是两个 Window 实例）
    @import("window_android.zig").requestQuitFlag();
}

export fn ANativeActivity_onCreate(activity: ?*c.ANativeActivity, saved_state: ?*anyopaque, saved_size: usize) void {
    if (activity) |a| {
        const aa = @import("android_assets.zig");
        aa.setManager(a.assetManager);
        if (a.internalDataPath != null) aa.setDataDir(std.mem.span(a.internalDataPath));
    }
    _ = saved_state;
    _ = saved_size;
    const act = activity orelse return;
    g_activity = act;
    @import("window_android.zig").setActivity(act);
    // 密度必须在 app.init 之前落地：画布高度换算要用它
    const density_dpi = readDensityDpi(act);
    if (density_dpi > 0) @import("window_android.zig").setDensity(density_dpi);

    const app = std.heap.c_allocator.create(window.Window) catch return;
    app.* = .{};
    app.init(std.heap.c_allocator, "Sawdust", 1280, 760) catch {
        logE("init-failed");
        return;
    };
    g_app = app;

    if (act.callbacks) |cb_raw| {
        const cb = &cb_raw[0];
        cb.onNativeWindowCreated = onNativeWindowCreated;
        cb.onNativeWindowResized = onNativeWindowResized;
        cb.onNativeWindowDestroyed = onNativeWindowDestroyed;
        cb.onInputQueueCreated = onInputQueueCreated;
        cb.onInputQueueDestroyed = onInputQueueDestroyed;
        cb.onPause = onPause;
        cb.onResume = onResume;
        cb.onDestroy = onDestroy;
    }
}

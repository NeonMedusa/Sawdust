//! Android 平台用到的 NDK native API 声明（手写最小集，不含 bionic libc 头声明）。
//!
//! 来源：Android NDK r27c（AOSP，Apache-2.0）头文件中本程序实际用到的声明：
//!   - android/native_activity.h：ANativeActivity / ANativeActivityCallbacks / ANativeActivity_finish
//!   - android/native_window.h：ANativeWindow / ANativeWindow_Buffer / ANativeWindow_*
//!   - android/input.h：AInputEvent / AInputQueue / AKeyEvent_* / AMotionEvent_* / AMOTION_*
//!   - android/keycodes.h：AKEYCODE_*
//!   - android/configuration.h：AConfiguration_*
//!   - android/asset_manager.h：AAssetManager（AConfiguration_fromAssetManager 用）
//! 结构布局、函数签名与常量数值与上述头文件一致；升级 NDK 时按上面列出的头核对即可。
//! 这些头文件均为 Apache-2.0，许可登记见仓库 THIRD_PARTY.md（Android NDK 一节）。

pub const ANativeActivity = extern struct {
    callbacks: ?*ANativeActivityCallbacks = null,
    vm: ?*anyopaque = null,
    env: ?*anyopaque = null,
    clazz: ?*anyopaque = null,
    internalDataPath: [*c]const u8 = null,
    externalDataPath: [*c]const u8 = null,
    sdkVersion: i32 = 0,
    instance: ?*anyopaque = null,
    assetManager: ?*AAssetManager = null,
    obbPath: [*c]const u8 = null,
};

pub const ANativeActivityCallbacks = extern struct {
    onStart: ?*const fn (activity: ?*ANativeActivity) callconv(.c) void = null,
    onResume: ?*const fn (activity: ?*ANativeActivity) callconv(.c) void = null,
    onSaveInstanceState: ?*const fn (activity: ?*ANativeActivity, outSize: [*c]usize) callconv(.c) ?*anyopaque = null,
    onPause: ?*const fn (activity: ?*ANativeActivity) callconv(.c) void = null,
    onStop: ?*const fn (activity: ?*ANativeActivity) callconv(.c) void = null,
    onDestroy: ?*const fn (activity: ?*ANativeActivity) callconv(.c) void = null,
    onWindowFocusChanged: ?*const fn (activity: ?*ANativeActivity, hasFocus: c_int) callconv(.c) void = null,
    onNativeWindowCreated: ?*const fn (activity: ?*ANativeActivity, window: ?*ANativeWindow) callconv(.c) void = null,
    onNativeWindowResized: ?*const fn (activity: ?*ANativeActivity, window: ?*ANativeWindow) callconv(.c) void = null,
    onNativeWindowRedrawNeeded: ?*const fn (activity: ?*ANativeActivity, window: ?*ANativeWindow) callconv(.c) void = null,
    onNativeWindowDestroyed: ?*const fn (activity: ?*ANativeActivity, window: ?*ANativeWindow) callconv(.c) void = null,
    onInputQueueCreated: ?*const fn (activity: ?*ANativeActivity, queue: ?*AInputQueue) callconv(.c) void = null,
    onInputQueueDestroyed: ?*const fn (activity: ?*ANativeActivity, queue: ?*AInputQueue) callconv(.c) void = null,
    onContentRectChanged: ?*const fn (activity: ?*ANativeActivity, rect: [*c]const ARect) callconv(.c) void = null,
    onConfigurationChanged: ?*const fn (activity: ?*ANativeActivity) callconv(.c) void = null,
    onLowMemory: ?*const fn (activity: ?*ANativeActivity) callconv(.c) void = null,
};

pub const ARect = extern struct {
    left: i32 = 0,
    top: i32 = 0,
    right: i32 = 0,
    bottom: i32 = 0,
};

pub const ANativeWindow = opaque {};
pub const AInputEvent = opaque {};
pub const AInputQueue = opaque {};
pub const AAssetManager = opaque {};
pub const AConfiguration = opaque {};

pub const ANativeWindow_Buffer = extern struct {
    width: i32 = 0,
    height: i32 = 0,
    stride: i32 = 0,
    format: i32 = 0,
    bits: ?*anyopaque = null,
    reserved: [6]u32 = @import("std").mem.zeroes([6]u32),
};

// ── android/native_activity.h ──
pub extern fn ANativeActivity_finish(activity: ?*ANativeActivity) void;

// ── android/native_window.h ──
pub extern fn ANativeWindow_getWidth(window: ?*ANativeWindow) i32;
pub extern fn ANativeWindow_getHeight(window: ?*ANativeWindow) i32;
pub extern fn ANativeWindow_setBuffersGeometry(window: ?*ANativeWindow, width: i32, height: i32, format: i32) i32;
pub extern fn ANativeWindow_lock(window: ?*ANativeWindow, outBuffer: [*c]ANativeWindow_Buffer, inOutDirtyBounds: [*c]ARect) i32;
pub extern fn ANativeWindow_unlockAndPost(window: ?*ANativeWindow) i32;

// ── android/input.h ──
pub const AINPUT_EVENT_TYPE_KEY: i32 = 1;
pub const AINPUT_EVENT_TYPE_MOTION: i32 = 2;

pub const AMOTION_EVENT_ACTION_DOWN: i32 = 0;
pub const AMOTION_EVENT_ACTION_UP: i32 = 1;
pub const AMOTION_EVENT_ACTION_MOVE: i32 = 2;
pub const AMOTION_EVENT_ACTION_CANCEL: i32 = 3;

pub extern fn AInputEvent_getType(event: ?*const AInputEvent) i32;
pub extern fn AInputQueue_hasEvents(queue: ?*AInputQueue) i32;
pub extern fn AInputQueue_getEvent(queue: ?*AInputQueue, outEvent: [*c]?*AInputEvent) i32;
pub extern fn AInputQueue_preDispatchEvent(queue: ?*AInputQueue, event: ?*AInputEvent) i32;
pub extern fn AInputQueue_finishEvent(queue: ?*AInputQueue, event: ?*AInputEvent, handled: c_int) void;
pub extern fn AKeyEvent_getAction(key_event: ?*const AInputEvent) i32;
pub extern fn AKeyEvent_getKeyCode(key_event: ?*const AInputEvent) i32;
pub extern fn AMotionEvent_getAction(motion_event: ?*const AInputEvent) i32;
pub extern fn AMotionEvent_getPointerCount(motion_event: ?*const AInputEvent) usize;
pub extern fn AMotionEvent_getX(motion_event: ?*const AInputEvent, pointer_index: usize) f32;
pub extern fn AMotionEvent_getY(motion_event: ?*const AInputEvent, pointer_index: usize) f32;

// ── android/keycodes.h ──
pub const AKEYCODE_BACK: i32 = 4;
pub const AKEYCODE_0: i32 = 7;
pub const AKEYCODE_9: i32 = 16;
pub const AKEYCODE_DPAD_UP: i32 = 19;
pub const AKEYCODE_DPAD_DOWN: i32 = 20;
pub const AKEYCODE_DPAD_LEFT: i32 = 21;
pub const AKEYCODE_DPAD_RIGHT: i32 = 22;
pub const AKEYCODE_VOLUME_UP: i32 = 24;
pub const AKEYCODE_VOLUME_DOWN: i32 = 25;
pub const AKEYCODE_A: i32 = 29;
pub const AKEYCODE_Z: i32 = 54;
pub const AKEYCODE_COMMA: i32 = 55;
pub const AKEYCODE_PERIOD: i32 = 56;
pub const AKEYCODE_ALT_LEFT: i32 = 57;
pub const AKEYCODE_ALT_RIGHT: i32 = 58;
pub const AKEYCODE_SHIFT_LEFT: i32 = 59;
pub const AKEYCODE_SHIFT_RIGHT: i32 = 60;
pub const AKEYCODE_TAB: i32 = 61;
pub const AKEYCODE_SPACE: i32 = 62;
pub const AKEYCODE_ENTER: i32 = 66;
pub const AKEYCODE_DEL: i32 = 67;
pub const AKEYCODE_GRAVE: i32 = 68;
pub const AKEYCODE_MINUS: i32 = 69;
pub const AKEYCODE_EQUALS: i32 = 70;
pub const AKEYCODE_LEFT_BRACKET: i32 = 71;
pub const AKEYCODE_RIGHT_BRACKET: i32 = 72;
pub const AKEYCODE_BACKSLASH: i32 = 73;
pub const AKEYCODE_SEMICOLON: i32 = 74;
pub const AKEYCODE_APOSTROPHE: i32 = 75;
pub const AKEYCODE_SLASH: i32 = 76;
pub const AKEYCODE_ESCAPE: i32 = 111;
pub const AKEYCODE_FORWARD_DEL: i32 = 112;
pub const AKEYCODE_CTRL_LEFT: i32 = 113;
pub const AKEYCODE_CTRL_RIGHT: i32 = 114;

// ── android/configuration.h ──
pub extern fn AConfiguration_new() ?*AConfiguration;
pub extern fn AConfiguration_delete(config: ?*AConfiguration) void;
pub extern fn AConfiguration_fromAssetManager(out: ?*AConfiguration, am: ?*AAssetManager) void;
pub extern fn AConfiguration_getDensity(config: ?*AConfiguration) i32;

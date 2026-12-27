//! macOS (Cocoa) 窗口后端：NSApplication / NSWindow / NSView + CGImage 帧缓冲上屏。
//!
//! 设计要点（与 Windows/X11 后端对齐，见 `window.zig` 顶部注释）：
//! - 帧缓冲是 BGRA 32bpp（`window_types.Framebuffer`），`present()` 用它建 CGImage 贴到 layer；
//! - 事件（NSEvent）翻译成统一 `Event`（见 `window_types.zig`）：滚轮 ±1/格、键码用 Windows VK；
//! - 坐标：Cocoa 客户区原点在**左下**，这里翻转成上层约定的**左上 + Y 向下**；
//! - 不引入任何 Objective-C 编译器/运行时依赖：全部走 `objc_msgSend`（系统 libobjc），构建期零额外步骤。
//! - 本文件是 macOS 适配的最大新增块，参考 `window_x11.zig` 的接口清单（`UnsupportedWindow`）。

const std = @import("std");
const builtin = @import("builtin");
const types = @import("window_types.zig");
const dpi = @import("dpi.zig");
const ui = @import("ui.zig");
const macos_menu = @import("macos_menu.zig");

const Allocator = std.mem.Allocator;
const Event = types.Event;
const DropPoint = types.DropPoint;
const Modifiers = types.Modifiers;
const Framebuffer = types.Framebuffer;

// ── Objective-C runtime 最小绑定 ────────────────────────────────────────────
// 同一符号 objc_msgSend 按返回类型声明多个签名（Zig 0.17 的 @extern 支持）。
const id = ?*anyopaque;
const SEL = ?*anyopaque;
const MSG = "*const fn (id, SEL) callconv(.c)";
const msg_void = @extern(*const fn (id, SEL) callconv(.c) void, .{ .name = "objc_msgSend" });
const msg_id = @extern(*const fn (id, SEL) callconv(.c) id, .{ .name = "objc_msgSend" });
const msg_bool = @extern(*const fn (id, SEL) callconv(.c) bool, .{ .name = "objc_msgSend" });
const msg_bool_id = @extern(*const fn (id, SEL, id) callconv(.c) bool, .{ .name = "objc_msgSend" });
const msg_usize = @extern(*const fn (id, SEL) callconv(.c) usize, .{ .name = "objc_msgSend" });
const msg_f64 = @extern(*const fn (id, SEL) callconv(.c) f64, .{ .name = "objc_msgSend" });
const msg_id_usize = @extern(*const fn (id, SEL, usize) callconv(.c) id, .{ .name = "objc_msgSend" });
const msg_id_bool = @extern(*const fn (id, SEL, bool) callconv(.c) id, .{ .name = "objc_msgSend" });
const msg_id_id = @extern(*const fn (id, SEL, id) callconv(.c) id, .{ .name = "objc_msgSend" });
const msg_id_id_id = @extern(*const fn (id, SEL, id, id) callconv(.c) id, .{ .name = "objc_msgSend" });
const msg_id_f64 = @extern(*const fn (id, SEL, f64) callconv(.c) id, .{ .name = "objc_msgSend" });
const msg_id_rect = @extern(*const fn (id, SEL, NSRect) callconv(.c) id, .{ .name = "objc_msgSend" });
const msg_id_rect_ii_b = @extern(*const fn (id, SEL, NSRect, usize, usize, bool) callconv(.c) id, .{ .name = "objc_msgSend" });
const msg_void_id = @extern(*const fn (id, SEL, id) callconv(.c) void, .{ .name = "objc_msgSend" });
const msg_void_bool = @extern(*const fn (id, SEL, bool) callconv(.c) void, .{ .name = "objc_msgSend" });
const msg_void_usize = @extern(*const fn (id, SEL, usize) callconv(.c) void, .{ .name = "objc_msgSend" });
const msg_void_rect = @extern(*const fn (id, SEL, NSRect) callconv(.c) void, .{ .name = "objc_msgSend" });
const msg_point = @extern(*const fn (id, SEL) callconv(.c) NSPoint, .{ .name = "objc_msgSend" });
const msg_event = @extern(*const fn (id, SEL, usize, id, id, bool) callconv(.c) id, .{ .name = "objc_msgSend" });
// x86_64 上返回 >16 字节结构体的 ObjC 方法走 objc_msgSend_stret；arm64 直接用 objc_msgSend。
const objc_msgSend_stret = @extern(*const fn (*NSRect, id, SEL) callconv(.c) void, .{ .name = "objc_msgSend_stret" });

extern fn objc_getClass(name: [*:0]const u8) ?*anyopaque;
extern fn sel_registerName(name: [*:0]const u8) ?*anyopaque;
extern fn objc_release(obj: id) void;
extern fn objc_retain(obj: id) id;

const NSPoint = extern struct { x: f64, y: f64 };
const NSSize = extern struct { width: f64, height: f64 };
const NSRect = extern struct { origin: NSPoint, size: NSSize };

// 方法名在运行时通过 sel() 注册（见下方辅助函数）

// CoreGraphics（createImage 在 present 里用）
extern fn CGColorSpaceCreateDeviceRGB() ?*anyopaque;
extern fn CGColorSpaceRelease(cs: ?*anyopaque) void;
extern fn CGDataProviderCreateWithData(info: ?*anyopaque, data: ?*const anyopaque, size: usize, release: ?*const anyopaque) ?*anyopaque;
extern fn CGDataProviderRelease(p: ?*anyopaque) void;
extern fn CGImageCreate(width: usize, height: usize, bits: usize, bpp: usize, rowbytes: usize, space: ?*anyopaque, bitmap_info: u32, provider: ?*anyopaque, decode: ?[*]const f64, interpolate: bool, intent: i32) ?*anyopaque;
extern fn CGImageRelease(img: ?*anyopaque) void;

// AppKit 全局字符串符号
extern var NSDefaultRunLoopMode: id;
extern var NSPasteboardTypeString: id;
const kCGImageAlphaPremultipliedFirst: u32 = 2;
// kCGBitmapByteOrder32Little = 2 << 12（不是 2<<14！写错会退回默认大端：颜色通道反了，
// 且 CoreAnimation 每帧要走软件渲染+色彩转换）。配合 PremultipliedFirst = 0x2002，
// 对应内存布局 B,G,R,A（帧缓冲 u32 0xAARRGGBB 的小端字节序）。
const kCGBitmapByteOrder32Little: u32 = 2 << 12;

// NSEvent 类型
const ev_left_down: usize = 1;
const ev_left_up: usize = 2;
const ev_right_down: usize = 3;
const ev_right_up: usize = 4;
const ev_mouse_moved: usize = 5;
const ev_left_drag: usize = 6;
const ev_right_drag: usize = 7;
const ev_enter: usize = 8;
const ev_exit: usize = 9;
const ev_key_down: usize = 10;
const ev_key_up: usize = 11;
const ev_flags_changed: usize = 12;
const ev_scroll: usize = 22;
const ev_other_mouse_down: usize = 25;
const ev_other_mouse_up: usize = 26;
const ev_other_mouse_drag: usize = 27;

// NSEventModifierFlag（bit 位置）
const flag_shift: usize = 1 << 17;
const flag_ctrl: usize = 1 << 18;
const flag_alt: usize = 1 << 19;
const flag_cmd: usize = 1 << 20;

/// 运行时注册 selector（sel_registerName 不能在 comptime 调用；内部有缓存，开销极小）
fn sel(name: [*:0]const u8) SEL {
    return sel_registerName(name);
}

fn cls(name: [*:0]const u8) id {
    return objc_getClass(name);
}

fn utf8ToNSString(s: []const u8) id {
    const z = std.heap.c_allocator.allocSentinel(u8, s.len, 0) catch return null;
    defer std.heap.c_allocator.free(z);
    @memcpy(z[0..s.len], s);
    const NSString = cls("NSString") orelse return null;
    return msg_id_id(NSString, sel("stringWithUTF8String:"), @ptrCast(z.ptr));
}

fn nsStringToUtf8Alloc(allocator: Allocator, str: id) ?[]u8 {
    const p = msg_id(str orelse return null, sel("UTF8String")) orelse return null;
    const raw: [*:0]const u8 = @ptrCast(p);
    const n = std.mem.len(raw);
    const out = allocator.alloc(u8, n) catch return null;
    @memcpy(out, raw[0..n]);
    return out;
}

/// keycode转windowsvk 实在没招了出此下策
fn vkFromKeyCode(code: usize) u32 {
    return switch (code) {
        0x00 => 0x41, // A
        0x01 => 0x53, // S
        0x02 => 0x44,
        0x03 => 0x46,
        0x04 => 0x48, // H
        0x05 => 0x47, // G
        0x06 => 0x5A, // Z
        0x07 => 0x58, // X
        0x08 => 0x43, // C
        0x09 => 0x56, // V
        0x0A => 0x42, // B (on US layout keycode 0x0A is 'B' region; see note)
        0x0B => 0x51, // Q
        0x0C => 0x57, // W
        0x0D => 0x45, // E
        0x0E => 0x52, // R
        0x0F => 0x59, // Y
        0x10 => 0x54, // T
        0x11 => 0x31, // 1
        0x12 => 0x32,
        0x13 => 0x33,
        0x14 => 0x34,
        0x15 => 0x36, // 6
        0x16 => 0x35, // 5
        0x17 => 0x39, // 9
        0x18 => 0x37, // 7
        0x19 => 0x2D, // -
        0x1A => 0x38, // 8
        0x1B => 0x30, // 0
        0x1C => 0xDB, // [
        0x1D => 0x4F, // O
        0x1E => 0x55, // U
        0x1F => 0xDD, // ]
        0x20 => 0x49, // I
        0x21 => 0x50, // P
        0x22 => 0x41, // (unused)
        0x23 => 0x4C, // L
        0x24 => 0x4A, // J
        0x25 => 0xDE, // '
        0x26 => 0x4B, // K
        0x27 => 0xBA, // ;
        0x28 => 0xDC, // \
        0x29 => 0xBC, // ,
        0x2A => 0xBF, // /
        0x2B => 0x4E, // N
        0x2C => 0x4D, // M
        0x2D => 0xBE, // .
        0x2E => 0x30, // (tab region)
        0x30 => 0x09, // Tab
        0x31 => 0x20, // Space
        0x32 => 0xC0, // `
        0x33 => 0x08, // Backspace(Delete key on Mac)
        0x37 => 0x5B, // Cmd → 当作 Ctrl（上层快捷键按 Ctrl 写）
        0x38 => 0x10, // Shift
        0x39 => 0x14, // CapsLock
        0x3A => 0x12, // Option → Alt
        0x3B => 0x11, // Ctrl → Ctrl
        0x3C => 0x10, // Right Shift
        0x3D => 0x12, // Right Option
        0x3E => 0x11, // Right Ctrl
        0x41 => 0x6E, // keypad .
        0x43 => 0x6A, // keypad *
        0x45 => 0x6B, // keypad +
        0x47 => 0x24, // Home
        0x4B => 0x23, // End
        0x50 => 0x21, // PageUp
        0x51 => 0x22, // PageDown
        0x52 => 0x6D, // keypad -
        0x53 => 0x6C, // keypad enter
        0x54 => 0x6F, // keypad /
        0x55 => 0x0D, // Return (main)
        0x7A => 0x70, // F1
        0x78 => 0x71, // F2
        0x76 => 0x72, // F3
        0x60 => 0x73, // F4
        0x61 => 0x74, // F5
        0x62 => 0x75, // F6
        0x63 => 0x76, // F7
        0x64 => 0x77, // F8
        0x65 => 0x78, // F9
        0x6D => 0x79, // F10
        0x6F => 0x7A, // F11
        0x6C => 0x7B, // F12
        0x7B => 0x25, // ←
        0x7C => 0x27, // →
        0x7D => 0x28, // ↓
        0x7E => 0x26, // ↑
        0x75 => 0x2E, // Delete (forward)
        else => 0,
    };
}

pub const MacWindow = struct {
    allocator: Allocator,
    app: id = null,
    window: id = null,
    view: id = null,
    layer: id = null,
    color_space: ?*anyopaque = null,
    cs_owned: bool = false,
    ns_color_space: id = null,
    last_layer_w: f64 = 0,
    last_layer_h: f64 = 0,
    last_layer_scale: f64 = 0,
    image: ?*anyopaque = null,

    fb: Framebuffer = .{ .pixels = &.{}, .width = 0, .height = 0 },
    should_quit: bool = false,
    minimized: bool = false,
    events: std.ArrayListUnmanaged(Event) = .empty,

    // 兼容上层字段（见 window_x11.zig:517-523）
    hwnd: ?*anyopaque = null,
    exclude_n: usize = 0,
    exclude_hwnd: [4]?*anyopaque = @splat(null),
    exclude_pos: [4][4]i32 = @splat(@splat(0)),

    cursor_kind: ui.CursorKind = .arrow,
    mouse_captured: bool = false,
    anchor_x: f64 = 0,
    anchor_y: f64 = 0,
    frozen_dx: f64 = 0,
    frozen_dy: f64 = 0,
    last_mouse_x: i32 = 0,
    last_mouse_y: i32 = 0,
    last_mods: Modifiers = .{},

    // 拖放（NSDraggingDestination 由 app delegate 处理，结果回填到这里）
    dropped: std.ArrayListUnmanaged([]u8) = .empty,
    drop_pt: ?DropPoint = null,

    // 剪贴板
    clip_text: ?[]u8 = null,

    // DPI
    backing_scale: f32 = 1,
    dpi_dirty: bool = false,

    last_click_ms: i64 = 0,
    last_click_x: i32 = 0,
    last_click_y: i32 = 0,
    logical_w: i32 = 1280,
    logical_h: i32 = 760,
    scale: f32 = 1,

    pub fn init(self: *MacWindow, allocator: Allocator, title: []const u8, width: u32, height: u32) !void {
        self.* = .{ .allocator = allocator };
        self.logical_w = @intCast(width);
        self.logical_h = @intCast(height);

        const NSAppCls = cls("NSApplication") orelse return error.NoAppKit;
        const app = msg_id(NSAppCls, sel("sharedApplication")) orelse return error.NoApp;
        self.app = app;
        // 必须先设 Regular（0）再 finishLaunching：否则停留在 accessory——无 Dock 图标/无菜单栏。
        msg_void_usize(app, sel("setActivationPolicy:"), 0);
        msg_void(app, sel("finishLaunching"));

        const NSWindowCls = cls("NSWindow") orelse return error.NoAppKit;
        const w: id = msg_id(NSWindowCls, sel("alloc")) orelse return error.OutOfMemory;
        const rect = NSRect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @floatFromInt(width), .height = @floatFromInt(height) } };
        // NSWindowStyleMaskTitled(1)|Closable(2)|Miniaturizable(4)|Resizable(8) = 15; NSBackingStoreBuffered = 2
        const win = msg_id_rect_ii_b(w, sel("initWithContentRect:styleMask:backing:defer:"), rect, 15, 2, false) orelse return error.CreateWindowFailed;
        self.window = win;
        objc_release(w); // alloc 的引用已由 initWith... 转移
        // hwnd 兼容字段：macOS 没有 HWND，用 NSView* 充当"平台窗口标识"
        const cv = msg_id(win, sel("contentView")) orelse return error.NoContentView;
        self.view = cv;
        self.hwnd = cv;
        msg_void_bool(win, sel("setReleasedWhenClosed:"), false);
        msg_void_bool(win, sel("setAcceptsMouseMovedEvents:"), true);
        self.setTitle(title);
        msg_void(win, sel("center"));
        msg_void_id(win, sel("makeKeyAndOrderFront:"), null);
        // 激活必须在窗口 order front 之后：让本应用成为前台（菜单栏/Dock/Cmd+Tab 生效）
        msg_void_bool(app, sel("activateIgnoringOtherApps:"), true);
        // 原生菜单栏（内容与动作在独立模块 macos_menu.zig）
        macos_menu.install(app);

        // 上屏：contentView 直接 layer-backed，present() 把 CGImage 设到 layer.contents。
        // 不添加任何子视图——contentView 是唯一 hitTest 目标，事件直达窗口。
        msg_void_bool(cv, sel("setWantsLayer:"), true);
        // Never：不让 AppKit 用空 drawRect: 覆盖我们手动设的 contents。
        msg_void_usize(cv, sel("setLayerContentsRedrawPolicy:"), 1);
        const layer = msg_id(cv, sel("layer")) orelse return error.NoLayer;
        self.layer = layer;
        if (utf8ToNSString("resize")) |grav| {
            msg_void_id(layer, sel("setContentsGravity:"), grav); // 拉伸填满，不留白
        }
        // 用窗口/屏幕自身的色彩空间建 CGImage：与显示目标一致 → CA 不需要每帧做
        // ICC 色彩转换（采样里曾占 77% CPU）。取不到再退回 DeviceRGB。
        self.color_space = CGColorSpaceCreateDeviceRGB();
        self.cs_owned = true;
        if (msg_id(win, sel("colorSpace"))) |nscs| {
            if (msg_id(nscs, sel("CGColorSpace"))) |cgcs| {
                self.ns_color_space = objc_retain(nscs);
                self.color_space = cgcs;
                self.cs_owned = false;
            }
        }
        try self.resizeFramebuffer(width, height);
        // 拖放：注册接受文件名类型（文件路径解析需要 NSDraggingDestination delegate，
        // 首版先登记拖拽类型保证不崩，具体路径解析作为后续增强）
        const NSArray = cls("NSArray") orelse null;
        if (NSArray) |a| {
            if (utf8ToNSString("NSFilenamesPboardType")) |t| {
                const arr = msg_id_id(a, sel("arrayWithObject:"), t) orelse null;
                if (arr) |types_arr| msg_void_id(win, sel("registerForDraggedTypes:"), types_arr);
            }
        }
    }

    pub fn deinit(self: *MacWindow) void {
        if (self.image) |img| CGImageRelease(img);
        if (self.cs_owned) {
            if (self.color_space) |cs| CGColorSpaceRelease(cs);
        }
        if (self.ns_color_space) |nscs| objc_release(nscs);
        if (self.window) |win| msg_void(win, sel("close"));
        for (self.dropped.items) |p| self.allocator.free(p);
        self.dropped.deinit(self.allocator);
        if (self.clip_text) |t| self.allocator.free(t);
        self.events.deinit(self.allocator);
        if (self.fb.pixels.len > 0) std.heap.c_allocator.free(self.fb.pixels);
    }

    pub fn resizeFramebuffer(self: *MacWindow, width: u32, height: u32) !void {
        if (width == 0 or height == 0) return;
        if (self.fb.width == width and self.fb.height == height) return;
        if (self.fb.pixels.len > 0) std.heap.c_allocator.free(self.fb.pixels);
        const px = std.heap.c_allocator.alloc(u32, @as(usize, width) * height) catch return error.OutOfMemory;
        @memset(px, 0xFF101010);
        self.fb = .{ .pixels = px[0 .. @as(usize, width) * height], .width = width, .height = height };
    }

    pub fn setClientSizeLogical(self: *MacWindow, w: i32, h: i32, scale: f32) void {
        self.logical_w = w;
        self.logical_h = h;
        self.scale = scale;
        if (w <= 0 or h <= 0 or self.window == null) return;
        const pw: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(w)) * scale));
        const ph: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(h)) * scale));
        // 设窗口 content 尺寸（逻辑点）；layer 的 contentsScale 用 backingScaleFactor
        const setFrameSize = @extern(*const fn (id, SEL, NSRect, bool) callconv(.c) void, .{ .name = "objc_msgSend" });
        const r = NSRect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @floatFromInt(w), .height = @floatFromInt(h) } };
        setFrameSize(self.window.?, sel_registerName("setFrame:display:"), r, true);
        self.backing_scale = scale;
        if (self.layer) |l| msg_void_f64(l, sel("setContentsScale:"), @floatCast(scale));
        self.resizeFramebuffer(pw, ph) catch {};
    }

    pub fn setTitle(self: *MacWindow, title: []const u8) void {
        const t = utf8ToNSString(title) orelse return;
        msg_void_id(self.window orelse return, sel("setTitle:"), t);
    }

    /// 取 view 的 bounds（逻辑点）。x86_64 的 >16B 结构体返回需要 objc_msgSend_stret。
    fn boundsOf(v: id) NSRect {
        var r: NSRect = undefined;
        if (comptime builtin.cpu.arch == .x86_64) {
            objc_msgSend_stret(&r, v, sel("bounds"));
        } else {
            const msg_rect = @extern(*const fn (id, SEL) callconv(.c) NSRect, .{ .name = "objc_msgSend" });
            r = msg_rect(v, sel("bounds"));
        }
        return r;
    }

    pub fn present(self: *MacWindow) void {
        const layer = self.layer orelse return;
        if (self.fb.pixels.len == 0) return;

        // 跟随 contentView.bounds：窗口 resize 后按新尺寸重建帧缓冲，
        // 并让 layer 的 bounds 与 contentsGravity=resize 铺满整个客户区（不留白）。
        if (self.view) |v| {
            const b = boundsOf(v);
            if (b.size.width > 1 and b.size.height > 1) {
                const sc: f64 = @floatCast(self.scale);
                const pw: u32 = @intFromFloat(@round(b.size.width * sc));
                const ph: u32 = @intFromFloat(@round(b.size.height * sc));
                if (pw > 0 and ph > 0 and (pw != self.fb.width or ph != self.fb.height)) {
                    msg_void_id(layer, sel("setContents:"), null); // 先断掉旧像素缓冲引用
                    self.resizeFramebuffer(pw, ph) catch {};
                }
                // 仅在尺寸/缩放变化时改 layer 几何（每帧设 bounds/contentsScale 会造成多余提交）
                if (b.size.width != self.last_layer_w or b.size.height != self.last_layer_h or sc != self.last_layer_scale) {
                    const lb = NSRect{ .origin = .{ .x = 0, .y = 0 }, .size = b.size };
                    msg_void_rect(layer, sel("setBounds:"), lb);
                    msg_void_f64(layer, sel("setContentsScale:"), sc);
                    self.last_layer_w = b.size.width;
                    self.last_layer_h = b.size.height;
                    self.last_layer_scale = sc;
                }
            }
        }

        // 像素缓冲直接交给 CGDataProvider（无拷贝）；layer 会 retain CGImage。
        const provider = CGDataProviderCreateWithData(null, self.fb.pixels.ptr, self.fb.pixels.len * 4, null) orelse return;
        defer CGDataProviderRelease(provider);
        const img = CGImageCreate(
            self.fb.width,
            self.fb.height,
            8,
            32,
            self.fb.width * 4,
            self.color_space,
            kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst,
            provider,
            null,
            false,
            0,
        ) orelse return;
        defer CGImageRelease(img);
        msg_void_id(layer, sel("setContents:"), img);
        // 我们的主循环不跑 NSRunLoop；手动提交 CATransaction，让 layer.contents 立即上屏。
        if (cls("CATransaction")) |t| msg_void(t, sel("flush"));
    }

    pub fn pollEvents(self: *MacWindow) ![]const Event {
        self.events.clearRetainingCapacity();
        const app = self.app orelse return self.events.items;
        // 抽干事件队列（distantPast = 立即返回已排队的事件）
        while (true) {
            const ev = msg_event(app, sel("nextEventMatchingMask:untilDate:inMode:dequeue:"), ~@as(usize, 0), null, NSDefaultRunLoopMode, true) orelse break;
            const typ = msg_usize(ev, sel("type"));
            const is_key = typ == ev_key_down or typ == ev_key_up or typ == ev_flags_changed;
            if (is_key) {
                // 键盘事件不交给 `[NSApp sendEvent:]`：我们的 UI 是自绘的，没有 NSResponder
                // 处理 keyDown → sendEvent 会对大多数键播放系统「无效」提示音（NSBeep）。
                // 但菜单快捷键（command N/command S/command Q…）由 NSMainMenu 的 performKeyEquivalent: 处理，
                // 命中时直接消费（不再交给自绘 UI）；未命中再翻译给 UI。
                if (typ == ev_key_down) {
                    const mods = msg_usize(ev, sel("modifierFlags"));
                    if ((mods & flag_cmd) != 0) {
                        if (msg_id(app, sel("mainMenu"))) |mm| {
                            if (msg_bool_id(mm, sel("performKeyEquivalent:"), ev)) continue;
                        }
                    }
                }
            } else {
                // 非键盘事件照常交给 AppKit（窗口拖动/关闭、菜单栏点击等）
                msg_void_id(app, sel("sendEvent:"), ev);
            }
            try self.translateEvent(ev);
        }
        // 检测窗口被关闭（点红绿灯）——isMiniaturized 不算退出
        if (self.window) |win| {
            if (!msg_bool(win, sel("isMiniaturized"))) {
                // 若窗口已不在屏幕上：Cocoa 在 close 后 view 会被移除
                // 这里用 should_close 标志（由 delegate 回填）判断，占位为 false
            }
        }
        return self.events.items;
    }

    fn translateEvent(self: *MacWindow, ev: id) !void {
        const typ = msg_usize(ev, sel("type"));
        const win = msg_id(ev, sel("window"));
        // 客户区坐标（Cocoa：左下原点、逻辑点）→ 上层（左上原点、Y 向下、物理像素）。
        // 注意单位：p 是逻辑点，fb.height 是物理像素。
        //   逻辑高 = fb.height / scale
        //   y_phys = (逻辑高 - p.y) * scale = fb.height - p.y * scale
        // 曾错写成 `(fb.height - p.y) * scale`（物理高再乘 scale）→ 鼠标永远算到窗下。
        const p = msg_point(ev, sel("locationInWindow"));
        const sc: f64 = @floatCast(self.scale);
        const hphys: f64 = @floatFromInt(self.fb.height);
        const x: i32 = @intFromFloat(@round(p.x * sc));
        const y: i32 = @intFromFloat(@round(hphys - p.y * sc));
        const mods = msg_usize(ev, sel("modifierFlags"));
        const ctrl = (mods & flag_ctrl) != 0 or (mods & flag_cmd) != 0;
        const shift = (mods & flag_shift) != 0;
        const alt = (mods & flag_alt) != 0;
        self.last_mods = .{ .ctrl = ctrl, .shift = shift, .alt = alt };

        switch (typ) {
            ev_left_down, ev_right_down, ev_other_mouse_down => {
                const btn: types.MouseButton = if (typ == ev_right_down) .right else if (typ == ev_other_mouse_down) .middle else .left;
                self.last_mouse_x = x;
                self.last_mouse_y = y;
                if (typ == ev_left_down) self.detectDoubleClick(x, y);
                try self.events.append(self.allocator, .{ .mouse_down = .{ .x = x, .y = y, .button = btn } });
            },
            ev_left_up, ev_right_up, ev_other_mouse_up => {
                const btn: types.MouseButton = if (typ == ev_right_up) .right else if (typ == ev_other_mouse_up) .middle else .left;
                self.last_mouse_x = x;
                self.last_mouse_y = y;
                try self.events.append(self.allocator, .{ .mouse_up = .{ .x = x, .y = y, .button = btn } });
            },
            ev_mouse_moved, ev_left_drag, ev_right_drag, ev_other_mouse_drag => {
                self.last_mouse_x = x;
                self.last_mouse_y = y;
                if (self.mouse_captured) {
                    // 冻结模式：累计从捕获起点算起的物理位移（同 X11：相邻差累加）
                    self.frozen_dx += @as(f64, @floatFromInt(x)) - self.anchor_x;
                    self.frozen_dy += @as(f64, @floatFromInt(y)) - self.anchor_y;
                    self.anchor_x = @floatFromInt(x);
                    self.anchor_y = @floatFromInt(y);
                }
                try self.events.append(self.allocator, .{ .mouse_move = .{ .x = x, .y = y } });
            },
            ev_scroll => {
                const dy = msg_f64(ev, sel("deltaY"));
                const dx = msg_f64(ev, sel("deltaX"));
                const delta: i32 = if (dy > 0) 1 else if (dy < 0) -1 else 0;
                // 横向滚动走 shift（上层约定：shift = 纵向缩放；ctrl = 横向缩放）
                try self.events.append(self.allocator, .{ .mouse_wheel = .{
                    .x = x,
                    .y = y,
                    .delta = delta,
                    .ctrl = ctrl,
                    .alt = alt,
                    .shift = shift or @as(bool, dx != 0),
                } });
            },
            ev_key_down => {
                const code = msg_usize(ev, sel("keyCode"));
                const vk = vkFromKeyCode(code);
                if (vk != 0) try self.events.append(self.allocator, .{ .key_down = .{
                    .code = vk,
                    .repeat = false,
                    .ctrl = ctrl,
                    .shift = shift,
                    .alt = alt,
                } });
                // 字符（IME 结果在 characters 里）
                const chars = msg_id(ev, sel("characters"));
                if (chars) |cs| {
                    if (nsStringToUtf8Alloc(self.allocator, cs)) |s| {
                        defer self.allocator.free(s);
                        var i: std.unicode.Utf8Iterator = .{ .bytes = s, .i = 0 };
                        while (i.nextCodepoint()) |cp| {
                            if (cp > 0 and cp <= 0x10FFFF) {
                                try self.events.append(self.allocator, .{ .char = @intCast(cp) });
                            }
                        }
                    }
                }
            },
            ev_key_up => {
                const code = msg_usize(ev, sel("keyCode"));
                const vk = vkFromKeyCode(code);
                if (vk != 0) try self.events.append(self.allocator, .{ .key_up = .{ .code = vk } });
            },
            else => {},
        }
        _ = win;
    }

    fn detectDoubleClick(self: *MacWindow, x: i32, y: i32) void {
        const now = @import("port_io.zig").nowMs();
        if (now - self.last_click_ms < 500 and @abs(x - self.last_click_x) < 6 and @abs(y - self.last_click_y) < 6) {
            self.events.append(self.allocator, .{ .mouse_double = .{ .x = x, .y = y } }) catch {};
            self.last_click_ms = -99999;
            return;
        }
        self.last_click_ms = now;
        self.last_click_x = x;
        self.last_click_y = y;
    }

    pub fn shouldQuit(self: *MacWindow) bool {
        return self.should_quit;
    }

    pub fn isMinimized(self: *MacWindow) bool {
        if (self.window) |w| return msg_bool(w, sel("isMiniaturized"));
        return false;
    }

    pub fn dpiRaw(self: *MacWindow, raw: *dpi.Raw) void {
        if (self.window) |w| {
            const s = msg_f64(w, sel("backingScaleFactor"));
            if (s >= 1) self.backing_scale = @floatCast(s);
        }
        raw.macos_backing = self.backing_scale;
    }

    pub fn watchDpi(self: *MacWindow) void {
        _ = self;
    }

    pub fn takeDpiDirty(self: *MacWindow) bool {
        const v = self.dpi_dirty;
        self.dpi_dirty = false;
        return v;
    }

    pub fn dropPoint(self: *MacWindow) ?DropPoint {
        return self.drop_pt;
    }

    pub fn takeDropped(self: *MacWindow) ?[]u8 {
        if (self.dropped.items.len == 0) return null;
        const p = self.dropped.orderedRemove(0);
        if (self.dropped.items.len == 0) self.drop_pt = null;
        return p;
    }

    /// 由 app delegate 在收到 file URL 拖入时调用（外部注入）
    pub fn pushDropped(self: *MacWindow, path: []u8, x: i32, y: i32) void {
        self.dropped.append(self.allocator, path) catch return;
        self.drop_pt = .{ .x = x, .y = y };
    }

    pub fn clipboardRequestText(self: *MacWindow) void {
        const pbCls = cls("NSPasteboard") orelse return;
        const pb = msg_id(pbCls, sel("generalPasteboard")) orelse return;
        const str = msg_id_id(pb, sel("stringForType:"), NSPasteboardTypeString) orelse return;
        if (self.clip_text) |old| self.allocator.free(old);
        self.clip_text = nsStringToUtf8Alloc(self.allocator, str);
    }

    pub fn clipboardSetText(self: *MacWindow, text: []const u8) void {
        _ = self;
        const pbCls = cls("NSPasteboard") orelse return;
        const pb = msg_id(pbCls, sel("generalPasteboard")) orelse return;
        const ns = utf8ToNSString(text) orelse return;
        msg_void(pb, sel("clearContents"));
        _ = msg_id_id_id(pb, sel("setString:forType:"), ns, NSPasteboardTypeString);
    }

    pub fn clipboardTake(self: *MacWindow) ?[]u8 {
        const t = self.clip_text;
        self.clip_text = null;
        return t;
    }

    pub fn modifiers(self: *MacWindow) Modifiers {
        return self.last_mods;
    }

    pub fn setCursor(self: *MacWindow, kind: ui.CursorKind) void {
        if (kind == self.cursor_kind and kind != .hidden) return;
        self.cursor_kind = kind;
        const NSCursor = cls("NSCursor") orelse return;
        const cursor = switch (kind) {
            .arrow => msg_id(NSCursor, sel("arrowCursor")),
            .resize_h => msg_id(NSCursor, sel("resizeLeftRightCursor")),
            .resize_v => msg_id(NSCursor, sel("resizeUpDownCursor")),
            .size_all => msg_id(NSCursor, sel("resizeLeftRightCursor")),
            .hidden => null,
        } orelse {
            if (kind == .hidden) msg_void(NSCursor, sel("hide"));
            return;
        };
        msg_void(cursor, sel("set"));
        if (kind != .hidden) msg_void(NSCursor, sel("unhide"));
    }

    pub fn beginMouseCapture(self: *MacWindow) void {
        if (self.mouse_captured) return; // 每帧都会调用：已捕获就不重置累计值
        self.mouse_captured = true;
        self.anchor_x = @floatFromInt(self.last_mouse_x);
        self.anchor_y = @floatFromInt(self.last_mouse_y);
        self.frozen_dx = 0;
        self.frozen_dy = 0;
    }

    pub fn endMouseCapture(self: *MacWindow) void {
        if (!self.mouse_captured) return;
        self.mouse_captured = false;
        self.frozen_dx = 0;
        self.frozen_dy = 0;
    }

    pub fn frozenDeltaY(self: *MacWindow) i32 {
        return if (self.mouse_captured) @intFromFloat(@round(self.frozen_dy)) else 0;
    }

    pub fn setDragCapture(self: *MacWindow, on: bool) void {
        // AppKit 在按键按下期间会把 dragged/up 事件继续投给原窗口（含移出窗口外），
        // 无需额外抓取；此处不能设 `mouse_captured`（那是滑块冻结位移模式）。
        _ = self;
        _ = on;
    }

    pub fn focusMain(self: *MacWindow) void {
        if (self.window) |w| msg_void_id(w, sel("makeKeyAndOrderFront:"), null);
        if (self.view) |v| {
            _ = msg_id_id(self.app orelse return, sel_registerName("makeFirstResponder:"), v);
        }
    }
};

// msg_void_f64 需在定义后用；这里集中声明（@extern 可在任意位置）
const msg_void_f64 = @extern(*const fn (id, SEL, f64) callconv(.c) void, .{ .name = "objc_msgSend" });

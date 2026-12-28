//! Android 窗口后端（NativeActivity + ANativeWindow 软帧缓冲 + AInputQueue）。
//!
//! 与 Win32 / X11 后端**职责一一对应**，把「窗口 + 消息 + 帧缓冲呈现」这一层换掉，
//! 上层（main.zig / ui.zig / render.zig）零改动。
//!
//! 设计：
//! - 帧缓冲由本层用 c_allocator 分配 `w*h*4`（BGRA，与 Win32 DIB 同布局），
//!   每帧 `present()` 时 `ANativeWindow_lock` → 逐行 memcpy → `unlockAndPost`；
//! - 输入来自 AInputQueue：单指 = 移动/左键，长按 = 右键，双指捏合 = 滚轮（ctrl），
//!   物理键/软键盘 = 按键（翻成 **Windows VK 码**，与另外两个后端对齐）；
//! - 没有剪贴板 / 拖放 / 窗口标题 / 光标（移动端语义不适用，全部为空实现）。
//!
//! 未做（下一步）：软键盘的 IME 文本上屏（需要 JNI 调 InputMethodManager）、
//! 剪贴板（JNI）、多指手势的惯性滚动。

const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui.zig");
const types = @import("window_types.zig");
const dpi = @import("dpi.zig");
const c = @import("c/android_activity.zig");

const Event = types.Event;
const Modifiers = types.Modifiers;
const Framebuffer = types.Framebuffer;
const MouseButton = types.MouseButton;

/// 长按判定（毫秒）：按住超过它且没有明显位移 → 右键
const DRAG_SLOP: f32 = 22;
const LONG_PRESS_MS: i64 = 480;
/// 长按期间允许的抖动（像素）
const LONG_PRESS_SLOP: f32 = 24;

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

/// 模块级共享：main() 里会再 `Window.init` 一次（全新实例），必须让它接上同一个原生窗口
var g_native: ?*c.ANativeWindow = null;
/// 保护 g_native 与 present 的窗口锁：系统销毁 surface 的回调与渲染线程并发，
/// 不加锁会在“切后台再立刻切回”时锁到已释放的 ANativeWindow → 闪退。
/// （Zig 0.17 的 std.Thread 已经没有 Mutex，这里用一个自旋锁，临界区很短）
var g_surface_busy = std.atomic.Value(bool).init(false);
/// 应用是否在后台（onPause/onResume 置位）：后台时**停止呈现并立刻落盘**，
/// 否则系统随时会杀进程，回来就是"白干一场"。
var g_paused = std.atomic.Value(bool).init(false);

/// NativeActivity 指针（onCreate 里交进来）：要"真正退出"只能靠它 finish
/// 屏幕密度（dpi，onCreate 时用 NDK 的 AConfiguration 从 AssetManager 读出来）：
/// 用来把画布单位换算成固定物理尺寸，手机/平板才都顺眼。
var g_density: i32 = 0;
pub fn setDensity(d: i32) void {
    g_density = d;
}

var g_activity: ?*c.ANativeActivity = null;
pub fn setActivity(a: ?*c.ANativeActivity) void {
    g_activity = a;
}
/// 结束 Activity（返回键确认退出 / 文件→退出 走这里）
pub fn requestFinish() void {
    if (g_activity) |a| c.ANativeActivity_finish(a);
}
/// Activity 被系统销毁（onDestroy）→ 通知主循环收尾退出
var g_quit = std.atomic.Value(bool).init(false);
pub fn requestQuitFlag() void {
    g_quit.store(true, .monotonic);
}
/// 主循环看这个：Activity 已经没了 → 直接跳出主循环收尾（不走「逐层返回」那套）
pub fn hardQuitRequested() bool {
    return g_quit.load(.monotonic);
}

pub fn setPaused(p: bool) void {
    g_paused.store(p, .monotonic);
}
pub fn isPaused() bool {
    return g_paused.load(.monotonic);
}
fn surfaceLock() void {
    while (g_surface_busy.swap(true, .acquire)) {
        std.atomic.spinLoopHint();
    }
}
fn surfaceUnlock() void {
    g_surface_busy.store(false, .release);
}
/// 输入队列锁：系统在切后台时销毁 AInputQueue，渲染线程可能正卡在
/// `AInputQueue_getEvent` 里 —— 不加锁就是"切回来闪退一次"的元凶。
var g_queue_busy = std.atomic.Value(bool).init(false);
fn queueLock() void {
    while (g_queue_busy.swap(true, .acquire)) std.atomic.spinLoopHint();
}
fn queueUnlock() void {
    g_queue_busy.store(false, .release);
}

/// 长按是否合成右键：钢琴窗里长按有别的用途（且容易把状态卡住），
/// 主循环每帧按当前视图打开/关闭。
pub var long_press_right = std.atomic.Value(bool).init(true);
pub fn setLongPressRight(b: bool) void {
    long_press_right.store(b, .monotonic);
}

var g_queue: ?*c.AInputQueue = null;
var g_w: u32 = 0;
var g_h: u32 = 0;
/// 窗口物理尺寸变了（onNativeWindowResized）：主循环那个 Window 实例下一帧自己重算画布
var g_canvas_dirty = std.atomic.Value(bool).init(false);

/// 由 NativeActivity 回调（onNativeWindowResized）调用：更新物理尺寸并标记画布待重算。
/// 回调里拿到的是 `g_app`，真正绘制的是主线程那个实例——所以尺寸放全局、由
/// 主循环在 pollEvents 里消费，直接调 `g_app.refreshCanvasSize()` 是白算。
pub fn setWindowSize(w: u32, h: u32) void {
    surfaceLock();
    g_w = w;
    g_h = h;
    surfaceUnlock();
    g_canvas_dirty.store(true, .release);
}

pub const AndroidWindow = struct {
    mouse_captured: bool = false,
    /// 轻点的"抬起"推迟到下一帧：桌面 UI 的推子/下拉框判定"按下"与"抬起"
    /// 必须在**不同帧**（同一帧里 down+up 会被当成"没按下"→ 滑块永远拖不动）
    pending_up: bool = false,
    pending_up_x: i32 = 0,
    pending_up_y: i32 = 0,
    exclude_n: usize = 0,
    exclude_pos: [8][4]i32 = @splat(@splat(0)),
    exclude_hwnd: [8]?*anyopaque = @splat(null),
    allocator: Allocator = undefined,

    /// NativeActivity 交给我们的窗口（onNativeWindowCreated 里设；销毁时清）
    native: ?*c.ANativeWindow = null,
    /// 输入队列（onInputQueueCreated 里设）
    queue: ?*c.AInputQueue = null,

    width: u32 = 0,
    height: u32 = 0,
    /// 逻辑尺寸缩放（1.0 = 物理像素即逻辑像素）
    logical_scale: f32 = 2.5,

    /// 与桌面后端保持一致的兼容字段（上层拿它当“本平台窗口标识”；安卓无 HWND，填原生窗口指针）
    hwnd: ?*anyopaque = null,

    fb: Framebuffer = .{ .pixels = &.{}, .width = 0, .height = 0 },
    events: std.ArrayListUnmanaged(Event) = .empty,
    should_quit: bool = false,

    // ── 触摸状态（单指为主，双指=捏合缩放） ──
    down: bool = false,
    down_x: f32 = 0,
    down_y: f32 = 0,
    last_x: f32 = 0,
    last_y: f32 = 0,
    down_ms: i64 = 0,
    long_fired: bool = false,
    /// 触屏功能键：把组合键注入事件流（下一帧由 pollEvents 交给上层）
    pending_keys: std.ArrayListUnmanaged(struct { code: u32, ctrl: bool, shift: bool }) = .empty,
    /// 已越过拖动阈值并发出左键按下
    dragging: bool = false,
    /// 当前这次按下被判定成右键（抬起时要发 right up）
    right_mode: bool = false,
    prev_pinch: f32 = 0,
    /// 双指捏合进行中：剩下的那根手指在全部抬起前一律忽略，
    /// 否则捏合松手会被当成轻点（误触）或在原按下点触发一次拖动
    pinch_active: bool = false,

    // ── 双击 ──
    last_tap_ms: i64 = 0,
    last_tap_x: f32 = 0,
    last_tap_y: f32 = 0,

    /// 修饰键（软键盘/外接键盘的 ctrl/shift/alt）
    mods: Modifiers = .{},

    pub fn init(self: *AndroidWindow, allocator: Allocator, title: []const u8, width: u32, height: u32) !void {
        _ = title;
        // NativeActivity 已经先把窗口交给我们了：新实例要继承同一个原生窗口
        if (g_native != null) {
            self.* = .{ .allocator = allocator };
            self.native = g_native;
            self.queue = g_queue;
            self.hwnd = @ptrCast(g_native.?);
            // 画布：高度用设计高度 760，宽度按屏幕宽高比算 → 缩放后正好铺满
            const hh: u32 = 560;
            var ww: u32 = hh;
            if (g_h > 0 and g_w > 0) ww = @intCast(@as(u64, hh) * g_w / g_h);
            if (ww < 800) ww = 800;
            try self.resizeFramebuffer(ww, hh);
            return;
        }
        self.* = .{ .allocator = allocator };
        try self.resizeFramebuffer(width, height);
    }

    pub fn deinit(self: *AndroidWindow) void {
        if (self.fb.pixels.len != 0) self.allocator.free(self.fb.pixels);
        self.events.deinit(self.allocator);
        self.fb = .{ .pixels = &.{}, .width = 0, .height = 0 };
        self.* = undefined;
    }

    /// 由 NativeActivity 回调调用：窗口就绪
    pub fn attachWindow(self: *AndroidWindow, w: ?*c.ANativeWindow) void {
        surfaceLock();
        defer surfaceUnlock();
        self.native = w;
        g_native = w;
        self.hwnd = if (w) |win| @ptrCast(win) else null;
        if (w) |win| {
            const pw = c.ANativeWindow_getWidth(win);
            const ph = c.ANativeWindow_getHeight(win);
            if (pw > 0 and ph > 0) {
                if (g_w != @as(u32, @intCast(pw)) or g_h != @as(u32, @intCast(ph))) g_canvas_dirty.store(true, .release);
                g_w = @intCast(pw);
                g_h = @intCast(ph);
                _ = c.ANativeWindow_setBuffersGeometry(win, pw, ph, 1); // 1 = RGBA_8888
            }
        }
    }

    /// 启动自检：整屏刷一个纯色，确认原生窗口与呈现链路是通的
    pub fn paintTest(self: *AndroidWindow, color: u32) void {
        if (self.fb.pixels.len == 0) return;
        @memset(self.fb.pixels, color);
        self.present();
    }

    pub fn attachQueue(self: *AndroidWindow, q: ?*c.AInputQueue) void {
        queueLock();
        defer queueUnlock();
        self.queue = q;
        g_queue = q;
    }

    pub fn resizeFramebuffer(self: *AndroidWindow, width: u32, height: u32) !void {
        if (width == 0 or height == 0) return;
        if (self.fb.width == width and self.fb.height == height) return;
        const n = @as(usize, width) * @as(usize, height);
        const buf = try self.allocator.alloc(u32, n);
        if (self.fb.pixels.len != 0) self.allocator.free(self.fb.pixels);
        self.fb = .{ .pixels = buf, .width = width, .height = height };
        self.width = width;
        self.height = height;
        self.events.append(self.allocator, .{ .resize = .{ .width = width, .height = height } }) catch {};
    }

    /// 把帧缓冲推到屏幕上（BGRA → RGBX_8888，逐行拷贝，处理 stride）
    pub fn present(self: *AndroidWindow) void {
        surfaceLock();
        defer surfaceUnlock();
        // **必须读全局 g_native，不能读 self.native**：main.zig 里的 `win` 是
        // 主线程重新 init 出来的**第二个实例**，回调只更新 `g_app`（`g_native`）。
        // 切后台 surface 销毁重建后，self.native 还是旧的已释放指针 → 锁到悬垂
        // ANativeWindow（切回前台闪退/黑屏）。g_native 由 attachWindow 统一维护。
        const win = g_native orelse return;
        if (self.fb.width == 0) return;
        var buf: c.ANativeWindow_Buffer = std.mem.zeroes(c.ANativeWindow_Buffer);
        if (c.ANativeWindow_lock(win, &buf, null) != 0) return;
        defer _ = c.ANativeWindow_unlockAndPost(win);

        const bits = buf.bits orelse return;
        const dst_row_u32 = @as(usize, @intCast(buf.stride));
        const dst: [*]u32 = @ptrCast(@alignCast(bits));
        const w: usize = @intCast(buf.width);
        const h: usize = @intCast(buf.height);
        if (w == self.fb.width and h == self.fb.height) {
            var y: usize = 0;
            while (y < h) : (y += 1) {
                const src = self.fb.pixels[y * self.fb.width ..][0..w];
                @memcpy(dst[y * dst_row_u32 ..][0..w], src);
            }
            return;
        }
        // 等比缩放 + 居中黑边（不拉伸，避免圆形旋钮变椭圆）
        const fw = self.fb.width;
        const fh = self.fb.height;
        const sw: f32 = @as(f32, @floatFromInt(w)) / @as(f32, @floatFromInt(fw));
        const sh: f32 = @as(f32, @floatFromInt(h)) / @as(f32, @floatFromInt(fh));
        const sc: f32 = @min(sw, sh);
        const dw: usize = @intFromFloat(@as(f32, @floatFromInt(fw)) * sc);
        const dh: usize = @intFromFloat(@as(f32, @floatFromInt(fh)) * sc);
        const ox: usize = (w - @min(dw, w)) / 2;
        const oy: usize = (h - @min(dh, h)) / 2;
        const inv = 1.0 / sc;
        var yy: usize = 0;
        while (yy < h) : (yy += 1) {
            const drow = dst[yy * dst_row_u32 ..];
            if (yy < oy or yy >= oy + dh) {
                @memset(drow[0..w], 0xFF000000);
                continue;
            }
            const syf = @as(f32, @floatFromInt(yy - oy)) * inv;
            var syu: usize = @intFromFloat(syf);
            if (syu >= fh) syu = fh - 1;
            const srow = self.fb.pixels[syu * fw ..];
            if (ox > 0) @memset(drow[0..ox], 0xFF000000);
            var xx: usize = 0;
            while (xx < @min(dw, w - ox)) : (xx += 1) {
                var sxu: usize = @intFromFloat(@as(f32, @floatFromInt(xx)) * inv);
                if (sxu >= fw) sxu = fw - 1;
                drow[ox + xx] = srow[sxu];
            }
            if (ox + dw < w) @memset(drow[ox + dw .. w], 0xFF000000);
        }
    }

    pub fn injectKey(self: *AndroidWindow, code: u32, ctrl: bool, shift: bool) void {
        self.pending_keys.append(self.allocator, .{ .code = code, .ctrl = ctrl, .shift = shift }) catch {};
    }

    pub fn pollEvents(self: *AndroidWindow) ![]const Event {
        self.events.clearRetainingCapacity();
        // 分屏/折叠屏/分辨率变化：物理尺寸变了 → 按新尺寸重算命理画布
        if (g_canvas_dirty.swap(false, .acq_rel)) self.refreshCanvasSize();
        for (self.pending_keys.items) |k| {
            try self.events.append(self.allocator, .{ .key_down = .{ .code = k.code, .repeat = false, .ctrl = k.ctrl, .shift = k.shift, .alt = false } });
            try self.events.append(self.allocator, .{ .key_up = .{ .code = k.code } });
        }
        self.pending_keys.clearRetainingCapacity();

        // 上一帧轻点留下的"抬起"：现在才发（保证按下至少占一帧）
        if (self.pending_up) {
            self.pending_up = false;
            try self.events.append(self.allocator, .{ .mouse_up = .{ .x = self.pending_up_x, .y = self.pending_up_y, .button = .left } });
        }

        // 长按转右键：按下超时且没怎么动（钢琴窗里关掉，见 long_press_right）
        if (self.down and !self.long_fired and !self.dragging and !self.right_mode and
            long_press_right.load(.monotonic))
        {
            const now = nowMs();
            const moved = @abs(self.last_x - self.down_x) + @abs(self.last_y - self.down_y);
            if (now - self.down_ms >= LONG_PRESS_MS and moved < LONG_PRESS_SLOP) {
                self.long_fired = true;
                self.right_mode = true;
                const lc = self.toCv(self.down_x, self.down_y);
                // 右键：按下 → 抬起（菜单在按下时弹出，抬起收尾，避免"按住不放菜单不关"）
                try self.events.append(self.allocator, .{ .mouse_down = .{ .x = lc[0], .y = lc[1], .button = .right, .touch_long = true } });
                try self.events.append(self.allocator, .{ .mouse_up = .{ .x = lc[0], .y = lc[1], .button = .right } });
            }
        }

        queueLock();
        defer queueUnlock();
        // 同 present：读全局 g_queue（attachQueue 维护），主循环那个实例自己的
        // `self.queue` 在输入队列销毁重建后是悬垂指针。
        const q = g_queue orelse return self.events.items;
        while (c.AInputQueue_hasEvents(q) != 0) {
            var ev: ?*c.AInputEvent = null;
            if (c.AInputQueue_getEvent(q, &ev) < 0) break;
            const e = ev orelse break;
            // 音量键：**不消费**（handled = 0）→ 交回系统，按侧键调的是
            // 系统媒体音量（和别的 App 一致）。以前统一标成"已处理"，
            // 系统就不再响应，用户按了等于没按。
            if (c.AInputEvent_getType(e) == c.AINPUT_EVENT_TYPE_KEY) {
                const kc = c.AKeyEvent_getKeyCode(e);
                if (kc == c.AKEYCODE_VOLUME_UP or kc == c.AKEYCODE_VOLUME_DOWN) {
                    c.AInputQueue_finishEvent(q, e, 0);
                    continue;
                }
            }
            _ = c.AInputQueue_preDispatchEvent(q, e);
            self.handleEvent(e) catch {};
            c.AInputQueue_finishEvent(q, e, 1);
        }
        return self.events.items;
    }

    fn handleEvent(self: *AndroidWindow, e: *c.AInputEvent) !void {
        const kind = c.AInputEvent_getType(e);
        switch (kind) {
            c.AINPUT_EVENT_TYPE_MOTION => try self.handleMotion(e),
            c.AINPUT_EVENT_TYPE_KEY => try self.handleKey(e),
            else => {},
        }
    }

    /// 物理触摸坐标 → 画布逻辑坐标（含等比缩放与居中偏移）
    fn toCv(self: *const AndroidWindow, x: f32, y: f32) [2]i32 {
        const fw: f32 = @floatFromInt(if (self.fb.width > 0) self.fb.width else 1);
        const fh: f32 = @floatFromInt(if (self.fb.height > 0) self.fb.height else 1);
        if (g_w == 0 or g_h == 0) return .{ @intFromFloat(x), @intFromFloat(y) };
        const sw = @as(f32, @floatFromInt(g_w)) / fw;
        const sh = @as(f32, @floatFromInt(g_h)) / fh;
        const sc = @min(sw, sh);
        const ox = (@as(f32, @floatFromInt(g_w)) - fw * sc) / 2.0;
        const oy = (@as(f32, @floatFromInt(g_h)) - fh * sc) / 2.0;
        return .{ @intFromFloat((x - ox) / sc), @intFromFloat((y - oy) / sc) };
    }

    fn handleMotion(self: *AndroidWindow, e: *c.AInputEvent) !void {
        const action_raw = c.AMotionEvent_getAction(e);
        const action: i32 = action_raw & 0xFF;
        const count = c.AMotionEvent_getPointerCount(e);

        if (count >= 2) {
            // 双指：只看前两指的距离变化 → 滚轮（带 ctrl = 横向缩放语义）
            // 进入捏合前，第一根手指可能已经越过拖动阈值（左键按下已发给上层）——
            // 先补一个抬起把左键松开，否则上层以为鼠标一直按着（滑块粘手/拖拽卡死）。
            if (self.dragging) {
                const lc = self.toCv(self.last_x, self.last_y);
                try self.events.append(self.allocator, .{ .mouse_up = .{ .x = lc[0], .y = lc[1], .button = .left } });
            }
            self.down = false;
            self.dragging = false;
            self.right_mode = false;
            self.long_fired = false;
            self.pinch_active = true;
            const x0 = c.AMotionEvent_getX(e, 0);
            const y0 = c.AMotionEvent_getY(e, 0);
            const x1 = c.AMotionEvent_getX(e, 1);
            const y1 = c.AMotionEvent_getY(e, 1);
            const d = std.math.hypot(x1 - x0, y1 - y0);
            // 只有 MOVE 才吐滚轮：POINTER_DOWN / POINTER_UP 那一下两指坐标会突变
            if (action == c.AMOTION_EVENT_ACTION_MOVE and self.prev_pinch > 0) {
                const diff = d - self.prev_pinch;
                if (@abs(diff) > 6) {
                    const dir: i32 = if (diff > 0) 1 else -1;
                    const cw = self.toCv((x0 + x1) / 2, (y0 + y1) / 2);
                    try self.events.append(self.allocator, .{ .mouse_wheel = .{
                        .x = cw[0],
                        .y = cw[1],
                        .delta = dir,
                        .ctrl = true,
                        .shift = false,
                        .alt = false,
                    } });
                }
            }
            self.prev_pinch = d;
            return;
        }
        self.prev_pinch = 0;
        // 捏合结束后剩下的那根手指：等它完全抬起前不发任何事件，
        // 否则捏合松手会被当成轻点（误触按钮）或在最初按下的位置触发一次拖动
        if (self.pinch_active) {
            if (action == c.AMOTION_EVENT_ACTION_UP or action == c.AMOTION_EVENT_ACTION_CANCEL) {
                self.pinch_active = false;
                self.down = false;
                self.dragging = false;
                self.right_mode = false;
                self.long_fired = false;
            }
            return;
        }

        const x = c.AMotionEvent_getX(e, 0);
        const y = c.AMotionEvent_getY(e, 0);
        const cv = self.toCv(x, y);
        const ix: i32 = cv[0];
        const iy: i32 = cv[1];

        switch (action) {
            c.AMOTION_EVENT_ACTION_DOWN => {
                if (self.pending_up) {
                    self.pending_up = false;
                    try self.events.append(self.allocator, .{ .mouse_up = .{ .x = self.pending_up_x, .y = self.pending_up_y, .button = .left } });
                }
                self.down = true;
                self.down_x = x;
                self.down_y = y;
                self.last_x = x;
                self.last_y = y;
                self.down_ms = nowMs();
                self.long_fired = false;
                self.right_mode = false;
                self.dragging = false;
                try self.events.append(self.allocator, .{ .mouse_move = .{ .x = ix, .y = iy } });

                // 双击（300ms 内、位移小）
                const now = self.down_ms;
                const near = @abs(x - self.last_tap_x) < 40 and @abs(y - self.last_tap_y) < 40;
                if (now - self.last_tap_ms < 300 and near) {
                    try self.events.append(self.allocator, .{ .mouse_double = .{ .x = ix, .y = iy } });
                }
                self.last_tap_ms = now;
                self.last_tap_x = x;
                self.last_tap_y = y;
            },
            c.AMOTION_EVENT_ACTION_MOVE => {
                if (!self.long_fired and !self.right_mode) {
                    const mv = @abs(x - self.down_x) + @abs(y - self.down_y);
                    if (!self.dragging and mv > DRAG_SLOP) {
                        self.dragging = true;
                        const dc = self.toCv(self.down_x, self.down_y);
                        try self.events.append(self.allocator, .{ .mouse_down = .{ .x = dc[0], .y = dc[1], .button = .left } });
                    }
                }
                self.last_x = x;
                self.last_y = y;
                try self.events.append(self.allocator, .{ .mouse_move = .{ .x = ix, .y = iy } });
            },
            c.AMOTION_EVENT_ACTION_UP, c.AMOTION_EVENT_ACTION_CANCEL => {
                // ACTION_CANCEL = 系统把手势收走了（切后台/来电/系统边缘手势）：
                // 只负责把已经按下的左键松开，**不能**合成一次轻点（会把取消误当点击）。
                const cancelled = (action == c.AMOTION_EVENT_ACTION_CANCEL);
                try self.events.append(self.allocator, .{ .mouse_move = .{ .x = ix, .y = iy } });
                if (self.right_mode) {
                    // 右键按下/抬起已在长按判定里发过，这里不再重发
                } else if (self.dragging) {
                    try self.events.append(self.allocator, .{ .mouse_up = .{ .x = ix, .y = iy, .button = .left } });
                } else if (self.down and !cancelled) {
                    // 轻点：**这一帧只按、抬起下一帧补发**（滑块/下拉框要靠"按下"
                    // 至少存在一帧才能认出拖动；同帧 down+up = 白点）。
                    try self.events.append(self.allocator, .{ .mouse_down = .{ .x = ix, .y = iy, .button = .left } });
                    self.pending_up = true;
                    self.pending_up_x = ix;
                    self.pending_up_y = iy;
                }
                self.down = false;
                self.dragging = false;
                self.right_mode = false;
                self.long_fired = false;
            },
            else => {},
        }
    }

    fn handleKey(self: *AndroidWindow, e: *c.AInputEvent) !void {
        const action = c.AKeyEvent_getAction(e); // 0 = down, 1 = up
        const code = c.AKeyEvent_getKeyCode(e);
        const vk = androidKeyToVk(code) orelse {
            // 返回键 = 退出
            if (code == c.AKEYCODE_BACK and action == 0) self.should_quit = true;
            return;
        };
        if (vk == 0x11) self.mods.ctrl = action == 0;
        if (vk == 0x10) self.mods.shift = action == 0;
        if (vk == 0x12) self.mods.alt = action == 0;
        if (action == 0) {
            try self.events.append(self.allocator, .{ .key_down = .{ .code = vk, .repeat = false, .ctrl = self.mods.ctrl, .shift = self.mods.shift, .alt = self.mods.alt } });
        } else {
            try self.events.append(self.allocator, .{ .key_up = .{ .code = vk } });
        }
    }

    // ── 与桌面后端对齐的空实现（移动端语义不适用） ──

    pub fn clipboardRequestText(self: *AndroidWindow) void {
        _ = self;
    }
    pub fn clipboardSetText(self: *AndroidWindow, text: []const u8) void {
        _ = self;
        _ = text;
    }
    pub fn clipboardTake(self: *AndroidWindow) ?[]u8 {
        _ = self;
        return null;
    }
    pub fn dropPoint(self: *AndroidWindow) ?types.DropPoint {
        _ = self;
        return null;
    }
    pub fn takeDropped(self: *AndroidWindow) ?[]u8 {
        _ = self;
        return null;
    }
    pub fn setTitle(self: *AndroidWindow, title: []const u8) void {
        _ = self;
        _ = title;
    }
    pub fn setCursor(self: *AndroidWindow, kind: ui.CursorKind) void {
        _ = self;
        _ = kind;
    }
    pub fn focusMain(self: *AndroidWindow) void {
        _ = self;
    }
    pub fn beginMouseCapture(self: *AndroidWindow) void {
        _ = self;
    }
    pub fn endMouseCapture(self: *AndroidWindow) void {
        _ = self;
    }
    pub fn setDragCapture(self: *AndroidWindow, on: bool) void {
        _ = self;
        _ = on;
    }
    pub fn frozenDeltaY(self: *AndroidWindow) i32 {
        _ = self;
        return 0;
    }
    pub fn isMinimized(self: *const AndroidWindow) bool {
        _ = self;
        return false;
    }
    pub fn watchDpi(self: *AndroidWindow) void {
        _ = self;
    }
    pub fn takeDpiDirty(self: *AndroidWindow) bool {
        _ = self;
        return false;
    }

    /// 安卓没有“桌面 DPI 协议”，直接给一个人工档位：
    /// 320 dpi ≈ 2.0×，手机上 1080 宽 ⇒ 540 逻辑像素，控件才点得准。
    pub fn dpiRaw(self: *const AndroidWindow, raw: *dpi.Raw) void {
        _ = self;
        raw.windows_dpi = 96.0; // 100%：逻辑画布 1280×760，呈现时缩放到物理屏
    }

    /// 逻辑尺寸 → 物理像素（按窗口实际尺寸夹住）
    ///
    /// **平板适配的关键**：画布高度不再写死 560，而是"按物理毫米反推"——
    /// 让 1 个画布单位在任何设备上都是同一块物理大小（约 0.11mm）。
    /// 手机 1080px / 440dpi → 562（和原来一致，手感不变）；
    /// 平板 1280px / 240dpi → 约 1220（控件同尺寸，多出来的高度全给轨道/播放列表）。
    pub fn setClientSizeLogical(self: *AndroidWindow, w: i32, h: i32, scale: f32) void {
        _ = h;
        self.logical_scale = if (scale > 0) scale else 1.0;
        var hh: u32 = 560;
        if (g_density > 0 and g_h > 0) {
            const v: i64 = @divTrunc(@as(i64, @intCast(g_h)) * 229, @as(i64, g_density));
            hh = @intCast(std.math.clamp(v, 480, 1180));
        }
        var ww: u32 = @intCast(@max(w, 1));
        if (g_h > 0 and g_w > 0) ww = @intCast(@as(u64, hh) * g_w / g_h);
        self.resizeFramebuffer(ww, hh) catch {};
    }

    /// 只按**当前物理尺寸 + 密度**重算画布，**不动** UI 缩放档位。
    /// 给 `onNativeWindowResized` 用（分屏/折叠屏/分辨率变化，此时缩放档没变）。
    pub fn refreshCanvasSize(self: *AndroidWindow) void {
        var hh: u32 = 560;
        if (g_density > 0 and g_h > 0) {
            const v: i64 = @divTrunc(@as(i64, @intCast(g_h)) * 229, @as(i64, g_density));
            hh = @intCast(std.math.clamp(v, 480, 1180));
        }
        var ww: u32 = @intCast(@max(g_w, 1));
        if (g_h > 0 and g_w > 0) ww = @intCast(@as(u64, hh) * g_w / g_h);
        if (ww == 0 or hh == 0) return;
        self.resizeFramebuffer(ww, hh) catch {};
    }

    pub fn modifiers(self: *AndroidWindow) Modifiers {
        return self.mods;
    }

    pub fn shouldQuit(self: *AndroidWindow) bool {
        return self.should_quit;
    }
};

/// Android keycode → Windows 虚拟键码（上层 UI 只认 VK）
fn androidKeyToVk(code: i32) ?u32 {
    if (code >= c.AKEYCODE_A and code <= c.AKEYCODE_Z) {
        return @as(u32, @intCast(0x41 + (code - c.AKEYCODE_A)));
    }
    if (code >= c.AKEYCODE_0 and code <= c.AKEYCODE_9) {
        return @as(u32, @intCast(0x30 + (code - c.AKEYCODE_0)));
    }
    return switch (code) {
        c.AKEYCODE_SPACE => 0x20,
        c.AKEYCODE_ENTER => 0x0D,
        c.AKEYCODE_DEL => 0x08,
        c.AKEYCODE_FORWARD_DEL => 0x2E,
        c.AKEYCODE_ESCAPE => 0x1B,
        c.AKEYCODE_TAB => 0x09,
        c.AKEYCODE_DPAD_LEFT => 0x25,
        c.AKEYCODE_DPAD_UP => 0x26,
        c.AKEYCODE_DPAD_RIGHT => 0x27,
        c.AKEYCODE_DPAD_DOWN => 0x28,
        c.AKEYCODE_CTRL_LEFT, c.AKEYCODE_CTRL_RIGHT => 0x11,
        c.AKEYCODE_SHIFT_LEFT, c.AKEYCODE_SHIFT_RIGHT => 0x10,
        c.AKEYCODE_ALT_LEFT, c.AKEYCODE_ALT_RIGHT => 0x12,
        c.AKEYCODE_MINUS => 0xBD,
        c.AKEYCODE_EQUALS => 0xBB,
        c.AKEYCODE_LEFT_BRACKET => 0xDB,
        c.AKEYCODE_RIGHT_BRACKET => 0xDD,
        c.AKEYCODE_BACKSLASH => 0xDC,
        c.AKEYCODE_SEMICOLON => 0xBA,
        c.AKEYCODE_APOSTROPHE => 0xDE,
        c.AKEYCODE_COMMA => 0xBC,
        c.AKEYCODE_PERIOD => 0xBE,
        c.AKEYCODE_SLASH => 0xBF,
        c.AKEYCODE_GRAVE => 0xC0,
        else => null,
    };
}

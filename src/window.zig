//! 窗口层：平台分派（Windows = Win32 直调；Linux = X11）。
//!
//! 设计要点：
//! - 只负责「窗口 + 消息 + 帧缓冲呈现」，不含任何 UI 逻辑；
//! - 帧缓冲用平台提供的**可直接写的内存**（Win32: `CreateDIBSection`；X11: `XCreateImage`
//!   指向我们用 c_allocator 分配的缓冲）——软件光栅化的基础；
//! - 每帧流程：UI 往 framebuffer 写像素 → `present()` 推到窗口；
//! - 输入事件（鼠标/键盘）转成统一的 `Event`（见 `window_types.zig`），由上层（UI 层）消费。
//! - 键码统一用 **Windows 虚拟键码**，所以两个后端的翻译职责必须对齐。

const std = @import("std");
const builtin = @import("builtin");
const win_cc = @import("win_abi.zig").win_cc;
const types = @import("window_types.zig");

pub const Window = if (builtin.os.tag == .windows)
    WindowsWindow
else if (builtin.abi.isAndroid())
    @import("window_android.zig").AndroidWindow
else if (builtin.os.tag == .linux)
    @import("window_x11.zig").X11Window
else if (builtin.os.tag == .macos)
    @import("window_macos.zig").MacWindow
else
    UnsupportedWindow;

/// 统一输入事件（跨平台抽象；定义在 `window_types.zig`）
pub const Event = types.Event;
pub const MouseButton = types.MouseButton;
/// 修饰键状态（每帧由 main 从窗口读取；框选/批量操作用）
pub const Modifiers = types.Modifiers;
/// 拖放落点（客户区坐标；外部拖放期间“鼠标位置”是陈的，必须用它）
pub const DropPoint = types.DropPoint;
/// 帧缓冲：BGRA 像素（与 Win32 的 32 位 DIB 格式一致，可直接 blit）
pub const Framebuffer = types.Framebuffer;

// ── Windows 实现 ──

const WindowsWindow = struct {
    const win = std.os.windows;

    hwnd: ?*anyopaque = null,
    hdc_window: ?*anyopaque = null, // 窗口 DC（GetDC）
    /// 原生子窗口（插件编辑器）：present 回写时按**其当前可见区域**排除
    /// （`GetWindowRgn`——已含 `SetWindowRgn` 的遮挡裁切）。
    /// 排除“全矩形”会把弹窗/菜单盖在插件上的部分也挖掉（实测“对话框盖不住 VST UI”）；
    /// 排除“可见区域”则：没被裁时=整矩形（防闪烁），被裁时被裁部分照常回写（正常覆盖）。
    exclude_n: usize = 0,
    exclude_hwnd: [4]?*anyopaque = @splat(null),
    /// 每项的 x/y/w/h（主窗 client 坐标；GetWindowRgn 取不到时回退整矩形）
    exclude_pos: [4][4]i32 = undefined,
    hdc_mem: ?*anyopaque = null, // 内存 DC
    hbitmap: ?*anyopaque = null,
    old_bitmap: ?*anyopaque = null,
    fb: Framebuffer = .{ .pixels = &.{}, .width = 0, .height = 0 },
    allocator: std.mem.Allocator,
    should_quit: bool = false,
    /// 待消费的拖入文件路径（UTF-8；WM_DROPFILES 收集，App 帧初取走）
    dropped: std.ArrayListUnmanaged([]u8) = .empty,
    /// **DPI 实时变化**：`WM_DPICHANGED` 置位；`takeDpiDirty()` 取一次就清零
    dpi_dirty: bool = false,
    /// `WM_DPICHANGED` 报上来的新 DPI（0 = 未收到，用 `GetDpiForWindow` 现查）
    dpi_now: f32 = 0,
    /// 本次拖放的落点（`DragQueryPoint`；null = 无）
    drop_pt: ?DropPoint = null,
    /// 当前系统光标（避免重复设置）
    cursor_kind: @import("ui.zig").CursorKind = .arrow,
    /// 当前光标句柄（WM_SETCURSOR 时重设，防止系统改回默认）
    cursor_handle: ?*anyopaque = null,
    /// 空白光标（隐藏用；懒创建一次）
    blank_cursor: ?*anyopaque = null,
    /// 鼠标冻结（□ 缩放拖动）：位移累积、光标锚定不动
    mouse_captured: bool = false,
    /// 普通拖动捕获中（滚动条/片段/音符）
    drag_captured: bool = false,
    anchor_client: POINT = .{ .x = 0, .y = 0 },
    anchor_screen: POINT = .{ .x = 0, .y = 0 },
    frozen_dx: i32 = 0,
    frozen_dy: i32 = 0,
    /// 最近一次鼠标位置（客户区；冻结锚点用）
    last_mouse: POINT = .{ .x = 0, .y = 0 },
    /// 事件队列（主循环每帧排空）
    events: std.ArrayListUnmanaged(Event) = .empty,

    /// 初始化（**必须**在稳定的内存地址上调用：`var win: WindowsWindow = undefined; try win.init(...)`）。
    /// 注意：不能用"返回值 + 局部变量取址"的写法——WndProc 里保存的 `&self` 在
    /// 返回值拷贝后会变成悬垂指针（会段错误）。
    pub fn init(self: *WindowsWindow, allocator: std.mem.Allocator, title: []const u8, width: u32, height: u32) !void {
        self.* = WindowsWindow{ .allocator = allocator };

        // 提升系统计时器精度到 1ms（**必须**：默认粒度 ≈ 15.6ms，
        // `Io.sleep(8ms)` 实测睡成 ~15.6ms、`sleep(16ms)` 睡成 ~26ms——
        // 帧率被腰斩，表现为“UI 不流畅/操作滞后”。实测数据见 docs/pitfalls.md）
        _ = timeBeginPeriod(1);

        // DPI 感知（避免系统缩放导致模糊）
        _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);

        const hinstance = GetModuleHandleW(null);

        var wc: WNDCLASSEXW = std.mem.zeroes(WNDCLASSEXW);
        wc.cbSize = @sizeOf(WNDCLASSEXW);
        wc.style = CS_HREDRAW | CS_VREDRAW | CS_OWNDC | CS_DBLCLKS;
        wc.lpfnWndProc = wndProc;
        wc.hInstance = hinstance;
        // 窗口标题栏/任务栏图标：资源 id=1（由 `src/assets/Sawdust.rc` 编进 exe）；
        // LoadImageW 取大/小两档，失败时保持 null（退回系统默认图标）。
        const icon_id: ?*const anyopaque = @ptrFromInt(1);
        wc.hIcon = LoadImageW(hinstance, icon_id, IMAGE_ICON, 0, 0, LR_DEFAULTSIZE | LR_SHARED);
        wc.hIconSm = LoadImageW(hinstance, icon_id, IMAGE_ICON, 16, 16, LR_SHARED);
        wc.hCursor = LoadCursorW(null, IDC_ARROW);
        wc.lpszClassName = class_name;
        if (RegisterClassExW(&wc) == 0) return error.RegisterClassFailed;

        // 用 UTF-16 标题（支持中文）
        var title_buf: [256]u16 = undefined;
        const title_len = std.unicode.utf8ToUtf16Le(title_buf[0 .. title_buf.len - 1], title) catch 0;
        title_buf[title_len] = 0;

        // 计算窗口尺寸（客户区 = 请求的宽高）
        var rect = RECT{ .left = 0, .top = 0, .right = @intCast(width), .bottom = @intCast(height) };
        _ = AdjustWindowRectEx(&rect, WS_OVERLAPPEDWINDOW, 0, 0);

        self.hwnd = CreateWindowExW(
            0,
            class_name,
            @ptrCast(&title_buf),
            WS_OVERLAPPEDWINDOW | WS_VISIBLE | WS_CLIPCHILDREN,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            rect.right - rect.left,
            rect.bottom - rect.top,
            null,
            null,
            hinstance,
            null,
        ) orelse return error.CreateWindowFailed;

        // 关联 self（WndProc 里取回）
        _ = SetWindowLongPtrW(@ptrCast(self.hwnd), GWLP_USERDATA, @bitCast(@intFromPtr(self)));

        // 初始光标句柄（WM_SETCURSOR 用）
        self.cursor_handle = LoadCursorW(null, IDC_ARROW);

        self.hdc_window = GetDC(@ptrCast(self.hwnd));
        if (self.hdc_window == null) return error.GetDCFailed;
        self.hdc_mem = CreateCompatibleDC(@ptrCast(self.hdc_window));
        if (self.hdc_mem == null) return error.CreateDCFailed;

        // 接受系统文件拖入（WM_DROPFILES）
        DragAcceptFiles(self.hwnd, 1);

        try self.resizeFramebuffer(width, height);
    }

    /// 本次拖放落点（客户区）——**只读**：由 `takeDropped()` 在队列取空时清空
    /// 请求剪贴板文本（Windows 同步读取；OpenClipboard 失败 → 无动作）
    pub fn clipboardRequestText(self: *WindowsWindow) void {
        _ = self;
    }

    /// 写入剪贴板（UTF-8 → UTF-16 + CF_UNICODETEXT）
    pub fn clipboardSetText(self: *WindowsWindow, text: []const u8) void {
        const w = std.unicode.utf8ToUtf16LeAllocZ(self.allocator, text) catch return;
        defer self.allocator.free(w);
        if (OpenClipboard(null) == 0) return;
        defer _ = CloseClipboard();
        _ = EmptyClipboard();
        const bytes = (w.len + 1) * @sizeOf(u16);
        const h = GlobalAlloc(0x0002, bytes) orelse return; // GMEM_MOVEABLE
        const p = GlobalLock(h) orelse {
            _ = GlobalFree(h);
            return;
        };
        const dst: [*]u8 = @ptrCast(p);
        @memcpy(dst[0..bytes], std.mem.sliceAsBytes(w[0 .. w.len + 1]));
        _ = GlobalUnlock(h);
        _ = SetClipboardData(13, h); // 13 = CF_UNICODETEXT
    }
    /// 取剪贴板文本（UTF-8；null = 没有）。返回的串由调用方 free
    pub fn clipboardTake(self: *WindowsWindow) ?[]u8 {
        if (OpenClipboard(null) == 0) return null;
        defer _ = CloseClipboard();
        const h = GetClipboardData(13) orelse return null; // 13 = CF_UNICODETEXT
        const p = GlobalLock(h) orelse return null;
        defer _ = GlobalUnlock(h);
        const w: [*:0]const u16 = @ptrCast(@alignCast(p));
        const len = std.mem.len(w);
        return std.unicode.utf16LeToUtf8Alloc(self.allocator, w[0..len]) catch null;
    }

    pub fn dropPoint(self: *WindowsWindow) ?DropPoint {
        return self.drop_pt;
    }

    /// 把 Windows 系统 DPI 填进检测输入（其余字段由 `dpi.fillEnv` 补）
    pub fn dpiRaw(self: *const WindowsWindow, raw: *@import("dpi.zig").Raw) void {
        // `WM_DPICHANGED` 报过就用它（比再查一次准，而且不依赖窗口句柄有效）
        if (self.dpi_now >= 48.0) {
            raw.windows_dpi = self.dpi_now;
            return;
        }
        const hwnd = self.hwnd orelse return;
        const d = GetDpiForWindow(hwnd);
        if (d >= 48 and d <= 960) raw.windows_dpi = @floatFromInt(d);
    }

    /// Windows：`WM_DPICHANGED` 里置位（换显示器 / 改系统缩放 / 改分辨率都会触发）
    pub fn takeDpiDirty(self: *WindowsWindow) bool {
        const d = self.dpi_dirty;
        self.dpi_dirty = false;
        return d;
    }

    /// Windows：无需额外订阅（系统会主动发 `WM_DPICHANGED`）
    pub fn watchDpi(self: *WindowsWindow) void {
        _ = self;
    }

    /// 按**逻辑尺寸**设客户端大小（物理 = 逻辑 × scale）：开机按 DPI 把初始窗口调成 1280×760 逻辑。
    /// 再大不超出屏幕（4K@200% 下 2560×1520 还行，但 1080p+125% 就别开出屏）。
    pub fn setClientSizeLogical(self: *WindowsWindow, w: i32, h: i32, scale: f32) void {
        const hwnd = self.hwnd orelse return;
        var pw: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(w)) * scale));
        var ph: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(h)) * scale));
        const sw = GetSystemMetrics(0); // SM_CXSCREEN
        const sh = GetSystemMetrics(1); // SM_CYSCREEN
        if (sw > 200) pw = @min(pw, sw - 80);
        if (sh > 200) ph = @min(ph, sh - 120);
        _ = SetWindowPos(hwnd, null, 0, 0, pw, ph, 0x0002 | 0x0004); // SWP_NOMOVE | SWP_NOZORDER
    }

    pub fn takeDropped(self: *WindowsWindow) ?[]u8 {
        if (self.dropped.items.len == 0) return null;
        const p = self.dropped.orderedRemove(0);
        if (self.dropped.items.len == 0) self.drop_pt = null;
        return p;
    }

    pub fn deinit(self: *WindowsWindow) void {
        for (self.dropped.items) |p| self.allocator.free(p);
        self.dropped.deinit(self.allocator);
        // 恢复系统计时器精度（与 init 的 timeBeginPeriod(1) 配对）
        _ = timeEndPeriod(1);
        if (self.hbitmap) |hb| {
            if (self.hdc_mem) |dc| {
                if (self.old_bitmap) |ob| _ = SelectObject(@ptrCast(dc), @ptrCast(ob));
            }
            _ = DeleteObject(@ptrCast(hb));
        }
        if (self.hdc_mem) |dc| _ = DeleteDC(@ptrCast(dc));
        if (self.hdc_window) |dc| _ = ReleaseDC(@ptrCast(self.hwnd), @ptrCast(dc));
        if (self.hwnd) |h| _ = DestroyWindow(@ptrCast(h));
        if (self.blank_cursor) |c| _ = DestroyCursor(@ptrCast(c));
        _ = UnregisterClassW(class_name, null);
        // 注意：fb.pixels 指向 **GDI 的 DIB 内存**（CreateDIBSection 分配），
        // 由 DeleteObject(hbitmap) 释放——绝不能用 allocator.free（那是非法释放，会段错误）。
        self.events.deinit(self.allocator);
    }

    /// 重建帧缓冲（窗口尺寸变化时）
    pub fn resizeFramebuffer(self: *WindowsWindow, width: u32, height: u32) !void {
        if (width == 0 or height == 0) return; // 最小化
        if (self.fb.width == width and self.fb.height == height) return;

        if (self.hbitmap) |hb| {
            if (self.old_bitmap) |ob| _ = SelectObject(@ptrCast(self.hdc_mem.?), @ptrCast(ob));
            _ = DeleteObject(@ptrCast(hb));
            self.hbitmap = null;
        }

        const bmi = BITMAPINFO{
            .bmiHeader = .{
                .biSize = @sizeOf(BITMAPINFOHEADER),
                .biWidth = @intCast(width),
                .biHeight = -@as(i32, @intCast(height)), // 负值 = 自上而下
                .biPlanes = 1,
                .biBitCount = 32,
                .biCompression = BI_RGB,
            },
            .bmiColors = .{.{ .rgbBlue = 0, .rgbGreen = 0, .rgbRed = 0, .rgbReserved = 0 }},
        };

        var bits: ?*anyopaque = null;
        const hbmp = CreateDIBSection(
            @ptrCast(self.hdc_window),
            &bmi,
            DIB_RGB_COLORS,
            &bits,
            null,
            0,
        ) orelse return error.CreateDIBFailed;

        self.hbitmap = hbmp;
        self.old_bitmap = SelectObject(@ptrCast(self.hdc_mem.?), @ptrCast(hbmp));

        // 让 framebuffer 指向 DIB 内存（零拷贝：写像素即写窗口位图）
        const px: [*]u32 = @ptrCast(@alignCast(bits.?));
        self.fb.pixels = px[0 .. width * height];
        self.fb.width = width;
        self.fb.height = height;
    }

    /// 设置窗口标题（脏标记 `*` 用）
    pub fn setTitle(self: *WindowsWindow, title: []const u8) void {
        if (self.hwnd == null) return;
        // UTF-8 → UTF-16（栈缓冲，标题不会太长）
        var buf: [512]u16 = undefined;
        const need = std.unicode.calcUtf16LeLen(title) catch return;
        if (need >= buf.len) return;
        _ = std.unicode.utf8ToUtf16Le(buf[0..need], title) catch return;
        buf[need] = 0;
        _ = SetWindowTextW(@ptrCast(self.hwnd), @ptrCast(&buf));
    }

    /// 切换系统光标（UI 每帧按需调用；仅在变化时真正切换，避免每帧刷 Win32）
    pub fn setCursor(self: *WindowsWindow, kind: @import("ui.zig").CursorKind) void {
        if (self.cursor_kind == kind) return;
        self.cursor_kind = kind;
        const hcur: ?*anyopaque = switch (kind) {
            .arrow => LoadCursorW(null, IDC_ARROW),
            .resize_h => LoadCursorW(null, IDC_SIZEWE),
            .resize_v => LoadCursorW(null, IDC_SIZENS),
            .size_all => LoadCursorW(null, IDC_SIZEALL),
            .hidden => self.blankCursor(),
        };
        if (hcur) |h| {
            self.cursor_handle = h;
            _ = SetClassLongPtrW(@ptrCast(self.hwnd), GCLP_HCURSOR, @bitCast(@intFromPtr(h)));
            // 立即生效：向窗口发 WM_SETCURSOR 由系统重取类光标
            _ = SetCursor(@ptrCast(h));
        }
    }

    /// 当前修饰键状态（Ctrl/Shift/Alt；每帧由 main 读取——
    /// 键盘事件里只带按下瞬间的状态，而框选等手势需要“当前”状态）
    pub fn modifiers(self: *WindowsWindow) Modifiers {
        _ = self;
        const ctrl = (@as(u16, @bitCast(GetKeyState(VK_CONTROL))) & 0x8000) != 0;
        const shift = (@as(u16, @bitCast(GetKeyState(VK_SHIFT))) & 0x8000) != 0;
        const alt = (@as(u16, @bitCast(GetKeyState(VK_MENU))) & 0x8000) != 0;
        return .{ .ctrl = ctrl, .shift = shift, .alt = alt };
    }

    /// 空白光标（1×1 全透明；懒创建一次）
    fn blankCursor(self: *WindowsWindow) ?*anyopaque {
        if (self.blank_cursor) |c| return c;
        const and_mask = [_]u8{0xFF}; // AND=1 & XOR=0 → 保留屏幕 = 全透明
        const xor_mask = [_]u8{0x00};
        const c = CreateCursor(GetModuleHandleW(null), 0, 0, 1, 1, @ptrCast(&and_mask), @ptrCast(&xor_mask));
        self.blank_cursor = c;
        return c;
    }

    /// 开始鼠标冻结（□ 缩放拖动）：锚定当前位置，位移累积到 frozen_dx/dy。
    /// 已冻结时无操作——主循环可每帧调用。
    pub fn beginMouseCapture(self: *WindowsWindow) void {
        if (self.mouse_captured) return;
        self.anchor_client = self.last_mouse;
        var pt = self.anchor_client;
        _ = ClientToScreen(@ptrCast(self.hwnd), &pt);
        self.anchor_screen = pt;
        self.frozen_dx = 0;
        self.frozen_dy = 0;
        self.mouse_captured = true;
        // 捕获鼠标：快速拖出窗口也照常收事件（否则光标一旦出窗就冻结失效）
        _ = SetCapture(@ptrCast(self.hwnd));
    }

    /// **把键盘焦点抢回主窗口**（焦点本来就在时不做系统调用）——文本输入框刚打开时用。
    /// 实现在 `grabFocusOnClick`（那里写清了为什么必须手动抢）。
    pub fn focusMain(self: *WindowsWindow) void {
        grabFocusOnClick(self.hwnd);
    }

    /// 结束鼠标冻结（未冻结时无操作）
    pub fn endMouseCapture(self: *WindowsWindow) void {
        if (!self.mouse_captured) return;
        self.mouse_captured = false;
        _ = ReleaseCapture();
    }

    /// 冻结期间的累积垂直位移（未冻结时恒为 0）
    pub fn frozenDeltaY(self: *WindowsWindow) i32 {
        return if (self.mouse_captured) self.frozen_dy else 0;
    }

    /// 普通拖动期间捕获鼠标（滚动条/片段/音符等）：
    /// 拖出窗口后仍能收到鼠标事件（**尤其是松开**）——否则拖动状态卡死，
    /// 鼠标移回时误触发拖动分支（表现为“松手后回弹/跳变”）。
    pub fn setDragCapture(self: *WindowsWindow, on: bool) void {
        if (self.drag_captured == on) return;
        self.drag_captured = on;
        if (on) {
            _ = SetCapture(@ptrCast(self.hwnd));
        } else {
            _ = ReleaseCapture();
        }
    }

    /// 把帧缓冲推到窗口。排除项（原生子窗口，如插件编辑器）按**当前可见区域**
    /// 从回写中裁掉——子窗口像素由系统维护，软渲染回写会盖掉它（GDI 插件高频闪烁，实测）；
    /// 而被 `SetWindowRgn` 裁掉（被弹窗/菜单遮挡）的部分必须照常回写，否则
    /// 盖在插件上的弹窗会在该区域“破洞”（实测“对话框盖不住 VST UI”）。
    /// 窗口是否处于**最小化**状态（`IsIconic`，一次廉价 API 调用）。
    /// 最小化期间主循环跳过整个绘制/呈现并按闲置帧率运转（见 `main.zig` 的
    /// `animating`/跳绘门控）——音频与帧末逻辑照常。
    pub fn isMinimized(self: *const WindowsWindow) bool {
        if (self.hwnd) |h| return IsIconic(h) != 0;
        return false;
    }

    /// 窗口 DC 是长生命周期 OWNDC，裁剪区不随子窗口变动自动刷新——
    /// 故显式 `SelectClipRgn` 每帧构造的区域（无排除时走全屏快路径）。
    pub fn present(self: *WindowsWindow) void {
        if (self.fb.width == 0 or self.fb.height == 0) return;
        const pw: i32 = @intCast(self.fb.width);
        const ph: i32 = @intCast(self.fb.height);
        const hdc: *anyopaque = @ptrCast(self.hdc_window.?);
        if (self.exclude_n == 0) {
            _ = BitBlt(hdc, 0, 0, pw, ph, @ptrCast(self.hdc_mem.?), 0, 0, SRCCOPY);
            return;
        }
        const full = CreateRectRgn(0, 0, pw, ph) orelse return;
        defer _ = DeleteObject(full);
        for (0..self.exclude_n) |i| {
            const rc = self.exclude_pos[i];
            var cut = false;
            if (self.exclude_hwnd[i]) |hwnd| {
                const hr = CreateRectRgn(0, 0, 0, 0);
                if (hr) |h| {
                    // 1..=3（NULL/SIMPLE/COMPLEX）= 成功；0 = 未设区域——回退整矩形
                    if (GetWindowRgn(hwnd, h) != 0) {
                        _ = OffsetRgn(h, rc[0], rc[1]);
                        _ = CombineRgn(full, full, h, RGN_DIFF);
                        cut = true;
                    }
                    _ = DeleteObject(h);
                }
            }
            if (!cut) {
                const r2 = CreateRectRgn(rc[0], rc[1], rc[0] + rc[2], rc[1] + rc[3]) orelse continue;
                _ = CombineRgn(full, full, r2, RGN_DIFF);
                _ = DeleteObject(r2);
            }
        }
        _ = SelectClipRgn(hdc, full);
        _ = BitBlt(hdc, 0, 0, pw, ph, @ptrCast(self.hdc_mem.?), 0, 0, SRCCOPY);
        _ = SelectClipRgn(hdc, null); // 恢复默认（下帧无排除时全画）
    }

    /// 排空消息队列，把系统消息转成统一事件
    pub fn pollEvents(self: *WindowsWindow) ![]const Event {
        self.events.clearRetainingCapacity();
        var msg: MSG = undefined;
        while (PeekMessageW(&msg, null, 0, 0, PM_REMOVE) != 0) {
            _ = TranslateMessage(&msg);
            _ = DispatchMessageW(&msg);
        }
        return self.events.items;
    }

    pub fn shouldQuit(self: *WindowsWindow) bool {
        return self.should_quit;
    }

    fn pushEvent(self: *WindowsWindow, ev: Event) void {
        self.events.append(self.allocator, ev) catch {};
    }

    const class_name: [:0]const u16 = std.unicode.utf8ToUtf16LeStringLiteral("SawdustWindow");

    /// 从 32 位打包坐标取低 16 位（有符号）
    fn lowWordSigned(v: u32) i32 {
        const w: u16 = @truncate(v);
        return @as(i16, @bitCast(w));
    }
    /// 取高 16 位（有符号）
    fn highWordSigned(v: u32) i32 {
        const w: u16 = @truncate(v >> 16);
        return @as(i16, @bitCast(w));
    }

    /// **把键盘焦点抢回主窗口**（鼠标点主窗口 / 文本输入框刚打开，两个入口都走这里）。
    ///
    /// 为什么必须手动作：主窗口是自绘的，鼠标按下消息被我们吃掉（return 0，不走 DefWindowProc），
    /// 而 `DefWindowProc(WM_LBUTTONDOWN)` 正是系统“点窗口 = 拿焦点”的实现；
    /// 更关键：**主窗口已经是活动窗口时，再点它自己的客户区不会触发激活**，
    /// 于是焦点可以永远留在**嵌入式插件编辑器**（`WS_CHILD`）身上——
    /// 表现为“开着 VST 界面时 Ctrl+C/V 完全没反应”（按键全进了插件窗口），
    /// 以及“插件开着时输入框打不了字”（系统还会“嘟”一声）。见 docs/pitfalls.md「插件窗口抢键盘焦点」。
    ///
    /// 注：点在**插件编辑器上**时这条根本不会跑到（那是另一个 HWND 的消息）——
    /// 所以插件里的输入框/快捷键照旧正常。
    fn grabFocusOnClick(hwnd: ?*anyopaque) void {
        if (hwnd == null) return;
        if (GetFocus() == hwnd) return; // 常态：焦点本来就在主窗口上 → 不做系统调用
        _ = SetFocus(hwnd);
    }

    fn wndProc(hwnd: ?*anyopaque, msg: u32, wparam: usize, lparam: isize) callconv(win_cc) isize {
        const userdata = GetWindowLongPtrW(@ptrCast(hwnd), GWLP_USERDATA);
        const self: ?*WindowsWindow = if (userdata != 0) @ptrFromInt(@as(usize, @intCast(userdata))) else null;

        switch (msg) {
            WM_DROPFILES => {
                // 系统文件拖入：收集路径（UTF-16 → UTF-8），App 帧初消费
                if (self) |s| {
                    const hdrop: ?*anyopaque = @ptrFromInt(wparam);
                    // 落点：**不能用当前鼠标位置**（拖放期间由源程序抓指针，我们收不到 WM_MOUSEMOVE）
                    var dpt = POINT{ .x = 0, .y = 0 };
                    if (DragQueryPoint(hdrop, &dpt) != 0) s.drop_pt = .{ .x = dpt.x, .y = dpt.y };
                    const n = DragQueryFileW(hdrop, 0xFFFFFFFF, null, 0);
                    var i: u32 = 0;
                    while (i < n) : (i += 1) {
                        var wbuf: [1024]u16 = undefined;
                        const got = DragQueryFileW(hdrop, i, &wbuf, wbuf.len);
                        if (got == 0 or got >= wbuf.len) continue;
                        const wlen: usize = @intCast(got);
                        var u8buf: [4096]u8 = undefined;
                        const u8len = std.unicode.utf16LeToUtf8(&u8buf, wbuf[0..wlen]) catch continue;
                        const dup = s.allocator.dupe(u8, u8buf[0..u8len]) catch continue;
                        s.dropped.append(s.allocator, dup) catch {
                            s.allocator.free(dup);
                        };
                    }
                    DragFinish(hdrop);
                }
                return 0;
            },
            WM_CLOSE => {
                if (self) |s| s.should_quit = true;
                return 0;
            },
            WM_DESTROY => {
                if (self) |s| s.should_quit = true;
                return 0;
            },
            WM_SIZE => {
                if (self) |s| {
                    const w: u32 = @intCast(lparam & 0xffff);
                    const h: u32 = @intCast((lparam >> 16) & 0xffff);
                    s.resizeFramebuffer(w, h) catch {};
                    s.pushEvent(.{ .resize = .{ .width = w, .height = h } });
                }
                return 0;
            },
            WM_SETCURSOR => {
                // 客户区：按当前光标句柄重设（防止系统在移动时改回类光标默认值）
                if (self) |s| {
                    if ((wparam & 0xffff) == 1) { // HTCLIENT
                        if (s.cursor_handle) |h| {
                            _ = SetCursor(@ptrCast(h));
                            return 1;
                        }
                    }
                }
                return DefWindowProcW(@ptrCast(hwnd), msg, wparam, lparam);
            },
            WM_MOUSEMOVE => {
                if (self) |s| {
                    const lp: u32 = @bitCast(@as(i32, @truncate(lparam)));
                    const x = lowWordSigned(lp);
                    const y = highWordSigned(lp);
                    s.last_mouse = .{ .x = x, .y = y };
                    if (s.mouse_captured) {
                        // 冻结模式：超出死区才累积位移并拉回锚点（光标隐藏、位置不动）
                        const dx = x - s.anchor_client.x;
                        const dy = y - s.anchor_client.y;
                        if (dx > mouse_deadzone or dx < -mouse_deadzone or dy > mouse_deadzone or dy < -mouse_deadzone) {
                            s.frozen_dx += dx;
                            s.frozen_dy += dy;
                            _ = SetCursorPos(s.anchor_screen.x, s.anchor_screen.y);
                        }
                    } else {
                        s.pushEvent(.{ .mouse_move = .{ .x = x, .y = y } });
                    }
                }
                return 0;
            },
            WM_LBUTTONDOWN, WM_RBUTTONDOWN, WM_MBUTTONDOWN => {
                grabFocusOnClick(hwnd);
                if (self) |s| {
                    const button: MouseButton = switch (msg) {
                        WM_LBUTTONDOWN => .left,
                        WM_RBUTTONDOWN => .right,
                        else => .middle,
                    };
                    const lp: u32 = @bitCast(@as(i32, @truncate(lparam)));
                    const x = lowWordSigned(lp);
                    const y = highWordSigned(lp);
                    s.last_mouse = .{ .x = x, .y = y };
                    s.pushEvent(.{ .mouse_down = .{ .x = x, .y = y, .button = button } });
                }
                return 0;
            },
            WM_LBUTTONDBLCLK => {
                grabFocusOnClick(hwnd); // 双击的第二下收不到 WM_LBUTTONDOWN，焦点同样要抢
                if (self) |s| {
                    const lp: u32 = @bitCast(@as(i32, @truncate(lparam)));
                    const x = lowWordSigned(lp);
                    const y = highWordSigned(lp);
                    s.last_mouse = .{ .x = x, .y = y };
                    // 双击 = 第二次按下（系统在此情况下**不再发** WM_LBUTTONDOWN）——
                    // 必须同时发一条 mouse_down，否则“快速连点”的第二下被吞
                    // （实测 bug：琴键连点不发声；任何“每下都要响应”的交互同理）
                    s.pushEvent(.{ .mouse_down = .{ .x = x, .y = y, .button = .left } });
                    s.pushEvent(.{ .mouse_double = .{ .x = x, .y = y } });
                }
                return 0;
            },
            WM_LBUTTONUP, WM_RBUTTONUP, WM_MBUTTONUP => {
                if (self) |s| {
                    const button: MouseButton = switch (msg) {
                        WM_LBUTTONUP => .left,
                        WM_RBUTTONUP => .right,
                        else => .middle,
                    };
                    const lp: u32 = @bitCast(@as(i32, @truncate(lparam)));
                    s.pushEvent(.{ .mouse_up = .{ .x = lowWordSigned(lp), .y = highWordSigned(lp), .button = button } });
                }
                return 0;
            },
            WM_MOUSEWHEEL => {
                if (self) |s| {
                    const delta: i32 = @intCast(@as(i16, @bitCast(@as(u16, @truncate(wparam >> 16)))));
                    // wparam 低位是键状态标志：MK_CONTROL = 0x0008。
                    // **Alt 没有对应的 MK_ 标志**（0x0020 是 MK_XBUTTON1！）——
                    // 必须用 GetKeyState(VK_MENU)（实测 bug：用 wparam 位判断
                    // Alt 永远为 false，alt+滚轮完全无效）。
                    const ctrl = (wparam & 0x0008) != 0;
                    const shift = (wparam & 0x0004) != 0; // MK_SHIFT
                    const alt = (@as(u16, @bitCast(GetKeyState(VK_MENU))) & 0x8000) != 0;
                    // 屏幕坐标 → 客户区坐标
                    const lp: u32 = @bitCast(@as(i32, @truncate(lparam)));
                    var pt = POINT{ .x = lowWordSigned(lp), .y = highWordSigned(lp) };
                    _ = ScreenToClient(@ptrCast(hwnd), &pt);
                    s.pushEvent(.{ .mouse_wheel = .{ .x = pt.x, .y = pt.y, .delta = @divTrunc(delta, 120), .ctrl = ctrl, .alt = alt, .shift = shift } });
                }
                return 0;
            },
            WM_KEYDOWN, WM_SYSKEYDOWN => {
                if (self) |s| {
                    const repeat = (lparam & (1 << 30)) != 0;
                    // Ctrl / Shift 状态（快捷键如 Ctrl+S / Ctrl+Shift+S）
                    // 注：返回 i16，0x8000 需经 u16 位转换判断
                    const ctrl = (@as(u16, @bitCast(GetKeyState(VK_CONTROL))) & 0x8000) != 0;
                    const shift = (@as(u16, @bitCast(GetKeyState(VK_SHIFT))) & 0x8000) != 0;
                    const alt = (@as(u16, @bitCast(GetKeyState(VK_MENU))) & 0x8000) != 0;
                    s.pushEvent(.{ .key_down = .{ .code = @intCast(wparam), .repeat = repeat, .ctrl = ctrl, .shift = shift, .alt = alt } });
                }
                return 0;
            },
            WM_SYSCOMMAND => {
                // 系统菜单（含 Alt+F4 / 关闭）：转成关闭请求
                if ((wparam & 0xFFF0) == SC_CLOSE) {
                    if (self) |s| s.should_quit = true;
                    return 0;
                }
            },
            WM_KEYUP, WM_SYSKEYUP => {
                if (self) |s| s.pushEvent(.{ .key_up = .{ .code = @intCast(wparam) } });
                return 0;
            },
            WM_CHAR => {
                if (self) |s| {
                    const ch: u21 = @intCast(wparam & 0xffff);
                    // 过滤控制字符（保留退格/回车等由 key_down 处理）
                    // 127 = DEL（控制字符但 >= 32，单独排除）
                    if (ch >= 32 and ch != 127) {
                        // **过滤代理对**（0xD800-0xDFFF）：emoji 等 BMP 外字符
                        // 以两个 WM_CHAR 到达（高位 + 低位）——本项目只接收
                        // 一般文本（中文/字母/数字/常用标点），丢弃这两半即可。
                        // 注：IME 上屏字符就是经 WM_CHAR 到达的（Unicode 窗口下
                        // WM_IME_CHAR == WM_CHAR），无需处理 WM_IME_COMPOSITION/
                        // GCS_RESULTSTR——组合过程由系统 IME 自己显示。
                        if (ch < 0xD800 or ch > 0xDFFF) s.pushEvent(.{ .char = ch });
                    }
                }
                return 0;
            },
            WM_ERASEBKGND => return 1, // 我们自己画，避免闪烁
            WM_DPICHANGED => {
                // wParam 低 16 位 = 新 DPI；lParam = 系统建议的新窗口矩形（物理像素）
                // 换显示器 / 改系统缩放 / 改分辨率都会到这里 → 置位，主循环（自动模式下）重算缩放
                if (self) |s| {
                    const nd: u32 = @intCast(wparam & 0xFFFF);
                    if (nd >= 48 and nd <= 960) {
                        s.dpi_now = @floatFromInt(nd);
                        s.dpi_dirty = true;
                    }
                    // 按建议矩形调整（保持**逻辑**尺寸不变；Windows 对 per-monitor aware 窗口的标准做法）
                    if (lparam != 0) {
                        const r: *const RECT = @ptrFromInt(@as(usize, @intCast(lparam)));
                        _ = SetWindowPos(hwnd, null, r.left, r.top, r.right - r.left, r.bottom - r.top, 0x0004 | 0x0010); // SWP_NOZORDER | SWP_NOACTIVATE
                    }
                }
                return 0;
            },
            else => {},
        }
        return DefWindowProcW(@ptrCast(hwnd), msg, wparam, lparam);
    }
};

// ── Win32 类型与常量（手写声明，避免依赖 zigwin32）──

const WNDCLASSEXW = extern struct {
    cbSize: u32,
    style: u32,
    lpfnWndProc: *const fn (?*anyopaque, u32, usize, isize) callconv(win_cc) isize,
    cbClsExtra: i32 = 0,
    cbWndExtra: i32 = 0,
    hInstance: ?*anyopaque,
    hIcon: ?*anyopaque = null,
    hCursor: ?*anyopaque,
    hbrBackground: ?*anyopaque = null,
    lpszMenuName: ?[*:0]const u16 = null,
    lpszClassName: [*:0]const u16,
    hIconSm: ?*anyopaque = null,
};

const RECT = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
const POINT = extern struct { x: i32, y: i32 };
const MSG = extern struct {
    hwnd: ?*anyopaque,
    message: u32,
    wParam: usize,
    lParam: isize,
    time: u32,
    pt: POINT,
    lPrivate: u32 = 0,
};

const BITMAPINFOHEADER = extern struct {
    biSize: u32,
    biWidth: i32,
    biHeight: i32,
    biPlanes: u16,
    biBitCount: u16,
    biCompression: u32,
    biSizeImage: u32 = 0,
    biXPelsPerMeter: i32 = 0,
    biYPelsPerMeter: i32 = 0,
    biClrUsed: u32 = 0,
    biClrImportant: u32 = 0,
};

const RGBQUAD = extern struct { rgbBlue: u8, rgbGreen: u8, rgbRed: u8, rgbReserved: u8 };

const BITMAPINFO = extern struct {
    bmiHeader: BITMAPINFOHEADER,
    bmiColors: [1]RGBQUAD,
};

const CS_HREDRAW: u32 = 0x0002;
const CS_VREDRAW: u32 = 0x0001;
const CS_OWNDC: u32 = 0x0020;
const CS_DBLCLKS: u32 = 0x0008;
const WS_OVERLAPPEDWINDOW: u32 = 0x00CF0000;
const WS_VISIBLE: u32 = 0x10000000;
const WS_CLIPCHILDREN: u32 = 0x02000000;
const CW_USEDEFAULT: i32 = @bitCast(@as(u32, 0x80000000));
const IDC_ARROW: ?*anyopaque = @ptrFromInt(32512);
const IDC_SIZEWE: ?*anyopaque = @ptrFromInt(32644);
const IDC_SIZENS: ?*anyopaque = @ptrFromInt(32645);
/// 十字箭头（四向；音符可横竖拖动时用）
const IDC_SIZEALL: ?*anyopaque = @ptrFromInt(32646);
/// 鼠标冻结死区（像素；超出才累积位移并拉回锚点）。
/// 值越小缩放越细腻；2 兼顾“过滤硬件微抖”与“细粒度累积”。
const mouse_deadzone: i32 = 2;
const GCLP_HCURSOR: i32 = -12;
const VK_CONTROL: i32 = 0x11;
const VK_SHIFT: i32 = 0x10;
const VK_MENU: i32 = 0x12; // Alt
const GWLP_USERDATA: i32 = -21;
const PM_REMOVE: u32 = 0x0001;
const WM_CLOSE: u32 = 0x0010;
const WM_DESTROY: u32 = 0x0002;
const WM_SIZE: u32 = 0x0005;
const WM_SETCURSOR: u32 = 0x0020;
const WM_MOUSEMOVE: u32 = 0x0200;
const WM_DROPFILES: u32 = 0x0233;
const WM_LBUTTONDOWN: u32 = 0x0201;
const WM_LBUTTONUP: u32 = 0x0202;
const WM_LBUTTONDBLCLK: u32 = 0x0203;
const WM_RBUTTONDOWN: u32 = 0x0204;
const WM_RBUTTONUP: u32 = 0x0205;
const WM_MBUTTONDOWN: u32 = 0x0207;
const WM_MBUTTONUP: u32 = 0x0208;
const WM_MOUSEWHEEL: u32 = 0x020A;
const WM_KEYDOWN: u32 = 0x0100;
const WM_KEYUP: u32 = 0x0101;
const WM_CHAR: u32 = 0x0102;
const WM_SYSKEYDOWN: u32 = 0x0104;
const WM_SYSKEYUP: u32 = 0x0105;
const WM_ERASEBKGND: u32 = 0x0014;
const WM_DPICHANGED: u32 = 0x02E0;
const WM_SYSCOMMAND: u32 = 0x0112;
const SC_CLOSE: usize = 0xF060;
const DIB_RGB_COLORS: u32 = 0;
const BI_RGB: u32 = 0;
const SRCCOPY: u32 = 0x00CC0020;
const DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2: ?*anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -4))));

extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(win_cc) ?*anyopaque;
extern "shell32" fn DragAcceptFiles(hwnd: ?*anyopaque, accept: i32) callconv(win_cc) void;
extern "shell32" fn DragQueryFileW(hdrop: ?*anyopaque, ifile: u32, lpsz: ?[*]u16, cch: u32) callconv(win_cc) u32;
extern "shell32" fn DragFinish(hdrop: ?*anyopaque) callconv(win_cc) void;
extern "shell32" fn DragQueryPoint(hdrop: ?*anyopaque, pt: *POINT) callconv(win_cc) i32;
extern "user32" fn OpenClipboard(hwnd: ?*anyopaque) callconv(win_cc) i32;
extern "user32" fn CloseClipboard() callconv(win_cc) i32;
extern "user32" fn GetClipboardData(format: u32) callconv(win_cc) ?*anyopaque;
extern "kernel32" fn GlobalLock(h: ?*anyopaque) callconv(win_cc) ?*anyopaque;
extern "kernel32" fn GlobalUnlock(h: ?*anyopaque) callconv(win_cc) i32;
extern "kernel32" fn GlobalAlloc(flags: u32, bytes: usize) callconv(win_cc) ?*anyopaque;
extern "kernel32" fn GlobalFree(h: ?*anyopaque) callconv(win_cc) ?*anyopaque;
extern "user32" fn EmptyClipboard() callconv(win_cc) i32;
extern "user32" fn SetClipboardData(format: u32, mem: ?*anyopaque) callconv(win_cc) ?*anyopaque;
extern "shell32" fn ShellExecuteA(?*anyopaque, [*:0]const u8, [*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, i32) callconv(win_cc) ?*anyopaque;
extern "user32" fn RegisterClassExW(*const WNDCLASSEXW) callconv(win_cc) u16;
extern "user32" fn UnregisterClassW([*:0]const u16, ?*anyopaque) callconv(win_cc) i32;
extern "user32" fn CreateWindowExW(u32, [*:0]const u16, [*:0]const u16, u32, i32, i32, i32, i32, ?*anyopaque, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(win_cc) ?*anyopaque;
extern "user32" fn DestroyWindow(*anyopaque) callconv(win_cc) i32;
extern "user32" fn DefWindowProcW(*anyopaque, u32, usize, isize) callconv(win_cc) isize;
extern "user32" fn GetDC(?*anyopaque) callconv(win_cc) ?*anyopaque;
extern "user32" fn ReleaseDC(?*anyopaque, *anyopaque) callconv(win_cc) i32;
extern "user32" fn PeekMessageW(*MSG, ?*anyopaque, u32, u32, u32) callconv(win_cc) i32;
extern "user32" fn TranslateMessage(*const MSG) callconv(win_cc) i32;
extern "user32" fn DispatchMessageW(*const MSG) callconv(win_cc) isize;
extern "user32" fn AdjustWindowRectEx(*RECT, u32, i32, u32) callconv(win_cc) i32;
extern "user32" fn LoadCursorW(?*anyopaque, ?*anyopaque) callconv(win_cc) ?*anyopaque;
extern "user32" fn LoadImageW(hInst: ?*anyopaque, name: ?*const anyopaque, typ: u32, cx: i32, cy: i32, fuLoad: u32) callconv(win_cc) ?*anyopaque;
const IMAGE_ICON: u32 = 1;
const LR_DEFAULTSIZE: u32 = 0x00000040;
const LR_SHARED: u32 = 0x00008000;
extern "user32" fn SetCursor(?*anyopaque) callconv(win_cc) ?*anyopaque;
extern "user32" fn SetClassLongPtrW(*anyopaque, i32, isize) callconv(win_cc) isize;
extern "user32" fn SetWindowLongPtrW(*anyopaque, i32, isize) callconv(win_cc) isize;
extern "user32" fn GetWindowLongPtrW(*anyopaque, i32) callconv(win_cc) isize;
extern "user32" fn SetWindowTextW(?*anyopaque, [*:0]const u16) callconv(win_cc) i32;
extern "user32" fn ScreenToClient(*anyopaque, *POINT) callconv(win_cc) i32;
extern "user32" fn GetKeyState(i32) callconv(win_cc) i16;
extern "user32" fn ClientToScreen(?*anyopaque, *POINT) callconv(win_cc) i32;
extern "user32" fn SetCursorPos(i32, i32) callconv(win_cc) i32;
extern "user32" fn CreateCursor(?*anyopaque, i32, i32, i32, i32, *const anyopaque, *const anyopaque) ?*anyopaque;
extern "user32" fn DestroyCursor(*anyopaque) callconv(win_cc) i32;
extern "user32" fn SetCapture(*anyopaque) callconv(win_cc) ?*anyopaque;
extern "user32" fn ReleaseCapture() callconv(win_cc) i32;
extern "user32" fn SetFocus(hwnd: ?*anyopaque) callconv(win_cc) ?*anyopaque;
/// 当前线程的键盘焦点窗口（焦点在别的线程/进程时返回 null → 当作“不在主窗口”）
extern "user32" fn GetFocus() callconv(win_cc) ?*anyopaque;
extern "user32" fn SetProcessDpiAwarenessContext(?*anyopaque) callconv(win_cc) i32;
/// DPI 查询：`GetDpiForWindow`（Win10 1607+）—— Win32 把"系统 DLL 里存在"的导出全部声明为 extern，
/// 老系统上调用会失败，但**运行时只会在有窗口的 Win10+ 上被调用**；取到 0 → 退回 1.0。
extern "user32" fn GetDpiForWindow(hwnd: ?*anyopaque) callconv(win_cc) u32;
extern "user32" fn SetWindowPos(hwnd: ?*anyopaque, after: ?*anyopaque, x: i32, y: i32, cx: i32, cy: i32, flags: u32) callconv(win_cc) i32;
// winmm：提升系统计时器精度（默认 15.6ms 粒度会把 sleep(8ms) 拉成 ~15.6ms）
extern "winmm" fn timeBeginPeriod(uPeriod: u32) callconv(win_cc) u32;
extern "winmm" fn timeEndPeriod(uPeriod: u32) callconv(win_cc) u32;
extern "user32" fn GetSystemMetrics(i32) callconv(win_cc) i32;
extern "gdi32" fn CreateCompatibleDC(?*anyopaque) callconv(win_cc) ?*anyopaque;
extern "gdi32" fn DeleteDC(*anyopaque) callconv(win_cc) i32;
extern "gdi32" fn CreateDIBSection(?*anyopaque, *const BITMAPINFO, u32, *?*anyopaque, ?*anyopaque, u32) callconv(win_cc) ?*anyopaque;
extern "gdi32" fn SelectObject(*anyopaque, *anyopaque) callconv(win_cc) ?*anyopaque;
extern "gdi32" fn DeleteObject(*anyopaque) callconv(win_cc) i32;
extern "gdi32" fn BitBlt(*anyopaque, i32, i32, i32, i32, *anyopaque, i32, i32, u32) callconv(win_cc) i32;
extern "gdi32" fn CreateRectRgn(i32, i32, i32, i32) callconv(win_cc) ?*anyopaque;
extern "gdi32" fn CombineRgn(?*anyopaque, ?*anyopaque, ?*anyopaque, i32) callconv(win_cc) i32;
extern "gdi32" fn SelectClipRgn(?*anyopaque, ?*anyopaque) callconv(win_cc) i32;
extern "gdi32" fn OffsetRgn(?*anyopaque, i32, i32) callconv(win_cc) i32;
extern "user32" fn GetWindowRgn(?*anyopaque, ?*anyopaque) callconv(win_cc) i32;
extern "user32" fn IsIconic(hwnd: ?*anyopaque) callconv(win_cc) i32;

/// `CombineRgn` 模式：第一个区域减去第二个
const RGN_DIFF: i32 = 4;

// ── 非 Windows 占位（编译期隔离；移植时替换本文件）──

/// 用系统默认浏览器打开 URL（帮助页「项目仓库」链接；ASCII 地址用 A 版即可）。
/// 非 Windows：与 `Window` 同策略的编译期占位（移植时换 `xdg-open` / `open`）。
pub fn openExternalUrl(url: [:0]const u8) void {
    if (builtin.os.tag == .windows) {
        _ = ShellExecuteA(null, "open", url, null, null, 1); // 1 = SW_SHOWNORMAL
        return;
    }
    // Linux/macOS：后续用 `xdg-open` / `open`（需 io，而本函数签名不带 io；
    // 只影响帮助页的“项目仓库”链接，先静默不做事）。
}

const UnsupportedWindow = struct {
    pub fn isMinimized(self: *const UnsupportedWindow) bool {
        _ = self;
        return false;
    }

    pub fn dpiRaw(self: *const UnsupportedWindow, raw: *@import("dpi.zig").Raw) void {
        _ = self;
        _ = raw;
    }

    pub fn takeDpiDirty(self: *UnsupportedWindow) bool {
        _ = self;
        return false;
    }

    pub fn watchDpi(self: *UnsupportedWindow) void {
        _ = self;
    }

    pub fn init(self: *UnsupportedWindow, allocator: std.mem.Allocator, title: []const u8, width: u32, height: u32) !void {
        _ = self;
        _ = allocator;
        _ = title;
        _ = width;
        _ = height;
        @compileError("窗口层尚未移植到该平台：请实现对应后端（Linux: src/window_x11.zig；macOS: Cocoa）");
    }
    pub fn dropPoint(self: *UnsupportedWindow) ?DropPoint {
        _ = self;
        return null;
    }

    pub fn takeDropped(self: *UnsupportedWindow) ?[]u8 {
        _ = self;
        return null;
    }
    pub fn deinit(self: *UnsupportedWindow) void {
        _ = self;
    }
    pub fn present(self: *UnsupportedWindow) void {
        _ = self;
    }
    pub fn setCursor(self: *UnsupportedWindow, kind: @import("ui.zig").CursorKind) void {
        _ = self;
        _ = kind;
    }
    pub fn beginMouseCapture(self: *UnsupportedWindow) void {
        _ = self;
    }
    pub fn focusMain(self: *UnsupportedWindow) void {
        _ = self;
    }
    pub fn endMouseCapture(self: *UnsupportedWindow) void {
        _ = self;
    }
    pub fn frozenDeltaY(self: *UnsupportedWindow) i32 {
        _ = self;
        return 0;
    }
    pub fn modifiers(self: *UnsupportedWindow) Modifiers {
        _ = self;
        return .{};
    }
    pub fn setDragCapture(self: *UnsupportedWindow, on: bool) void {
        _ = self;
        _ = on;
    }
    pub fn setTitle(self: *UnsupportedWindow, title: []const u8) void {
        _ = self;
        _ = title;
    }
    pub fn pollEvents(self: *UnsupportedWindow) ![]const Event {
        _ = self;
        return &.{};
    }
    pub fn shouldQuit(self: *UnsupportedWindow) bool {
        _ = self;
        return true;
    }
};

test {
    // 平台后端的测试要显式拉进测试图（`Window` 里那个 comptime 分支不算）
    if (builtin.os.tag == .linux) _ = @import("window_x11.zig");
}

test "framebuffer: fill 写入所有像素" {
    var buf: [4]u32 = undefined;
    var fb = Framebuffer{ .pixels = &buf, .width = 2, .height = 2 };
    fb.fill(0xFF00FF00);
    for (buf) |px| try std.testing.expectEqual(@as(u32, 0xFF00FF00), px);
}

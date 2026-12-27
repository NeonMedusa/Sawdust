//! VST3 编辑器后端的 **macOS 占位实现**。
//!
//! 首版 macOS 适配的目标是先让宿主跑起来：插件加载 / 参数 / 状态 / 音频处理都可用，
//! 但**插件原生 UI 暂不承载**（需要 NSView 容器 + kPlatformTypeNSView + Cocoa 事件泵，
//! 属于后续增强）。本模块提供与 `vst_editor_x11.zig` 相同的接口形状，全部为安全空操作，
//! 让 `vst_host.zig` 的公共代码无需分叉即可编译、链接、运行。
//!
//! 真正启用 UI 时，按 `docs/plugin-hosting.md` + `AGENTS.md` 补一份完整实现并替换本文件。

pub const Pos = struct { x: i32, y: i32 };

pub fn display() ?*anyopaque {
    return null;
}

pub fn handleOf(win: *anyopaque) *anyopaque {
    return win;
}

/// 首版不创建容器窗口 → 返回 null，宿主据此判定插件 UI 不可用（走 `.failed` 路径）。
pub fn create(parent: ?*anyopaque, title: [:0]const u8, w: i32, h: i32) ?*anyopaque {
    _ = parent;
    _ = title;
    _ = w;
    _ = h;
    return null;
}

pub fn show(handle: *anyopaque) void {
    _ = handle;
}

pub fn move(handle: *anyopaque, x: i32, y: i32, w: i32, h: i32) void {
    _ = handle;
    _ = x;
    _ = y;
    _ = w;
    _ = h;
}

pub fn lastPos() ?Pos {
    return null;
}

pub fn hide(handle: *anyopaque) void {
    _ = handle;
}

pub fn destroy(handle: *anyopaque) void {
    _ = handle;
}

pub fn takeUserClosed() ?*anyopaque {
    return null;
}

pub fn ensureXEmbed(container: *anyopaque) void {
    _ = container;
}

pub fn pump() usize {
    return 0;
}

pub fn flush() void {}

//! macOS 原生文件对话框：NSOpenPanel / NSSavePanel。
//!
//! 仅由 `filedialog.zig` 在 macOS 上调用；调用发生在主线程（主循环帧末 `handlePick`）。
//! 与 Windows 实现一样是**同步 `runModal`**（弹框期间主循环暂停 → 序列器前瞻会耗尽；
//! 根治见 `docs/file-dialogs.md` §3 的异步方案，这里先满足原生界面需求）。
//!
//! 过滤器格式沿用 `filedialog.zig` 的「描述\0通配\0…」约定；这里只取第一组通配
//! （如 `*.wav;*.flac` → `["wav","flac"]`）转给 `setAllowedFileTypes:`。

const std = @import("std");

const id = ?*anyopaque;
const SEL = ?*anyopaque;

const msg_void = @extern(*const fn (id, SEL) callconv(.c) void, .{ .name = "objc_msgSend" });
const msg_id = @extern(*const fn (id, SEL) callconv(.c) id, .{ .name = "objc_msgSend" });
const msg_id_id = @extern(*const fn (id, SEL, id) callconv(.c) id, .{ .name = "objc_msgSend" });
const msg_isize = @extern(*const fn (id, SEL) callconv(.c) isize, .{ .name = "objc_msgSend" });
const msg_void_id = @extern(*const fn (id, SEL, id) callconv(.c) void, .{ .name = "objc_msgSend" });
const msg_void_bool = @extern(*const fn (id, SEL, bool) callconv(.c) void, .{ .name = "objc_msgSend" });

extern fn objc_getClass(name: [*:0]const u8) id;
extern fn sel_registerName(name: [*:0]const u8) SEL;

fn sel(name: [*:0]const u8) SEL {
    return sel_registerName(name);
}

fn cls(name: [*:0]const u8) id {
    return objc_getClass(name);
}

fn nsStr(s: []const u8) id {
    const z = std.heap.c_allocator.allocSentinel(u8, s.len, 0) catch return null;
    defer std.heap.c_allocator.free(z);
    @memcpy(z[0..s.len], s);
    const c = cls("NSString") orelse return null;
    const obj = msg_id(c, sel("alloc")) orelse return null;
    return msg_id_id(obj, sel("initWithUTF8String:"), @ptrCast(z.ptr));
}

/// 创建局部 autorelease pool（NSOpenPanel/NSSavePanel 的类方法返回 autoreleased 对象）
fn newPool() id {
    const c = cls("NSAutoreleasePool") orelse return null;
    const obj = msg_id(c, sel("alloc")) orelse return null;
    return msg_id(obj, sel("init"));
}

fn drainPool(pool: id) void {
    if (pool) |p| msg_void(p, sel("drain"));
}

/// 把「描述\0*.ext;*.ext2\0…」的第一组通配映射到 `setAllowedFileTypes:`
fn applyFilter(panel: id, filter: []const u8) void {
    if (filter.len == 0) return;
    var it = std.mem.splitScalar(u8, filter, 0);
    _ = it.next(); // 描述段
    const pattern = it.next() orelse return;
    if (pattern.len == 0) return;

    var arr: id = null;
    var pats = std.mem.splitScalar(u8, pattern, ';');
    while (pats.next()) |pat| {
        if (pat.len < 3 or !std.mem.startsWith(u8, pat, "*.")) continue;
        const ext = pat[2..];
        if (ext.len == 0 or std.mem.eql(u8, ext, "*")) continue; // *.* = 不限
        if (arr == null) {
            const c = cls("NSMutableArray") orelse return;
            const obj = msg_id(c, sel("alloc")) orelse return;
            arr = msg_id(obj, sel("init")) orelse return;
        }
        if (arr) |a| {
            if (nsStr(ext)) |es| msg_void_id(a, sel("addObject:"), es);
        }
    }
    if (arr) |a| msg_void_id(panel, sel("setAllowedFileTypes:"), a);
}

fn setTitle(panel: id, title: []const u8) void {
    if (title.len == 0) return;
    if (nsStr(title)) |t| msg_void_id(panel, sel("setTitle:"), t);
}

/// runModal 成功 → 从 `panel.URL.path` 拷出 UTF-8；取消/失败 → null。
fn runAndGetPath(allocator: std.mem.Allocator, panel: id) !?[]u8 {
    // NSModalResponseOK = NSFileHandlingPanelOKButton = 1；Cancel = 0
    if (msg_isize(panel, sel("runModal")) != 1) return null;
    const url = msg_id(panel, sel("URL")) orelse return null;
    const p = msg_id(url, sel("path")) orelse return null;
    const raw = msg_id(p, sel("UTF8String")) orelse return null;
    const cstr: [*:0]const u8 = @ptrCast(raw);
    const n = std.mem.len(cstr);
    const out = try allocator.alloc(u8, n);
    @memcpy(out, cstr[0..n]);
    return out;
}

/// 打开文件（NSOpenPanel）
pub fn open(allocator: std.mem.Allocator, title: []const u8, filter: []const u8) !?[]u8 {
    const pool = newPool();
    defer drainPool(pool);
    const c = cls("NSOpenPanel") orelse return null;
    const panel = msg_id(c, sel("openPanel")) orelse return null;
    setTitle(panel, title);
    msg_void_bool(panel, sel("setCanChooseFiles:"), true);
    msg_void_bool(panel, sel("setCanChooseDirectories:"), false);
    msg_void_bool(panel, sel("setAllowsMultipleSelection:"), false);
    applyFilter(panel, filter);
    return runAndGetPath(allocator, panel);
}

/// 保存文件（NSSavePanel）：`default_name` 写入文件名输入框
pub fn save(allocator: std.mem.Allocator, title: []const u8, default_name: []const u8, filter: []const u8) !?[]u8 {
    const pool = newPool();
    defer drainPool(pool);
    const c = cls("NSSavePanel") orelse return null;
    const panel = msg_id(c, sel("savePanel")) orelse return null;
    setTitle(panel, title);
    msg_void_bool(panel, sel("setCanCreateDirectories:"), true);
    if (default_name.len > 0) {
        if (nsStr(default_name)) |n| msg_void_id(panel, sel("setNameFieldStringValue:"), n);
    }
    applyFilter(panel, filter);
    return runAndGetPath(allocator, panel);
}

/// 选目录（NSOpenPanel，canChooseDirectories）
pub fn openFolder(allocator: std.mem.Allocator, title: []const u8) !?[]u8 {
    const pool = newPool();
    defer drainPool(pool);
    const c = cls("NSOpenPanel") orelse return null;
    const panel = msg_id(c, sel("openPanel")) orelse return null;
    setTitle(panel, title);
    msg_void_bool(panel, sel("setCanChooseFiles:"), false);
    msg_void_bool(panel, sel("setCanChooseDirectories:"), true);
    msg_void_bool(panel, sel("setAllowsMultipleSelection:"), false);
    return runAndGetPath(allocator, panel);
}

//! macOS 原生菜单栏（NSMenu / NSMenuItem）——独立于窗口后端。
//!
//! 由 `window_macos.zig` 的 `MacWindow.init` 在窗口 show/activate 后调用 `install(app)`；
//! 菜单动作通过 `setSink` 注入的回调交回上层（main.zig），只设置 `pending_file_action`
//! 之类的状态，由主循环在帧末执行真正的文件/导出操作。
//!
//! 注意：
//! - `NSMenuItem.target` 不 retain 目标对象 → 动态创建的 target 保存在模块全局 `g_target`；
//! - 菜单追踪/快捷键由现有的 `pollEvents → performKeyEquivalent: / sendEvent:` 处理，不需要 `[NSApp run]`；
//! - 系统菜单的快捷键用 command （Command），不是项目内自绘 UI 用的 Ctrl；
//! - 顶栏原「文件 / 选项 / 帮助 / 插件」四项迁移到此处：文件菜单、应用菜单的「设置…」（打开 Sawdust 自带设置页）、
//!   「帮助」的快捷键/关于、「工具」下的「所有插件」。

const std = @import("std");

const id = ?*anyopaque;
const SEL = ?*anyopaque;

// ── Objective-C runtime / AppKit 消息发送 ──────────────────────────────────
const msg_void = @extern(*const fn (id, SEL) callconv(.c) void, .{ .name = "objc_msgSend" });
const msg_id = @extern(*const fn (id, SEL) callconv(.c) id, .{ .name = "objc_msgSend" });
const msg_id_id = @extern(*const fn (id, SEL, id) callconv(.c) id, .{ .name = "objc_msgSend" });
const msg_item_ctor = @extern(*const fn (id, SEL, id, SEL, id) callconv(.c) id, .{ .name = "objc_msgSend" });
const msg_void_id = @extern(*const fn (id, SEL, id) callconv(.c) void, .{ .name = "objc_msgSend" });
const msg_void_id_id = @extern(*const fn (id, SEL, id, id) callconv(.c) void, .{ .name = "objc_msgSend" });
const msg_void_usize = @extern(*const fn (id, SEL, usize) callconv(.c) void, .{ .name = "objc_msgSend" });
const msg_void_bool = @extern(*const fn (id, SEL, bool) callconv(.c) void, .{ .name = "objc_msgSend" });

extern fn objc_getClass(name: [*:0]const u8) id;
extern fn sel_registerName(name: [*:0]const u8) SEL;
extern fn objc_allocateClassPair(superclass: id, name: [*:0]const u8, extra: usize) id;
extern fn class_addMethod(c: id, name_: SEL, imp: *const anyopaque, types: [*:0]const u8) bool;
extern fn objc_registerClassPair(c: id) void;

// NSEventModifierFlags（菜单 keyEquivalent 用）
const cmd_mask: usize = 1 << 20;
const shift_mask: usize = 1 << 17;
const opt_mask: usize = 1 << 19;

/// 原生菜单动作（上层在 main.zig 里映射成 `app.pending_file_action`）
pub const MenuAction = enum(u32) {
    new_project,
    open_project,
    save_project,
    save_as_project,
    import_midi,
    export_midi,
    export_audio,
    /// 应用偏好设置（command ,）——打开 Sawdust 自带设置页
    preferences,
    /// 工具 → 所有插件（打开插件管理窗口）
    tools_all_plugins,
    /// 帮助 → 快捷键
    help_shortcuts,
    /// 帮助 → 关于
    help_about,
};

pub const MenuSink = *const fn (ctx: ?*anyopaque, action: MenuAction) void;

var g_ctx: ?*anyopaque = null;
var g_sink: ?MenuSink = null;
var g_target: id = null;
var g_installed: bool = false;

/// 设置菜单动作回调（由 main.zig 在进入主循环前调用）
pub fn setSink(ctx: ?*anyopaque, sink: MenuSink) void {
    g_ctx = ctx;
    g_sink = sink;
}

fn fire(action: MenuAction) void {
    if (g_sink) |s| s(g_ctx, action);
}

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

// ── 动态 ObjC target（接收菜单动作）───────────────────────────────────────
fn onMenuNew(_: id, _: SEL, _: id) callconv(.c) void {
    fire(.new_project);
}
fn onMenuOpen(_: id, _: SEL, _: id) callconv(.c) void {
    fire(.open_project);
}
fn onMenuSave(_: id, _: SEL, _: id) callconv(.c) void {
    fire(.save_project);
}
fn onMenuSaveAs(_: id, _: SEL, _: id) callconv(.c) void {
    fire(.save_as_project);
}
fn onMenuImportMidi(_: id, _: SEL, _: id) callconv(.c) void {
    fire(.import_midi);
}
fn onMenuExportMidi(_: id, _: SEL, _: id) callconv(.c) void {
    fire(.export_midi);
}
fn onMenuExportAudio(_: id, _: SEL, _: id) callconv(.c) void {
    fire(.export_audio);
}
fn onMenuPreferences(_: id, _: SEL, _: id) callconv(.c) void {
    fire(.preferences);
}
fn onMenuAllPlugins(_: id, _: SEL, _: id) callconv(.c) void {
    fire(.tools_all_plugins);
}
fn onMenuHelpShortcuts(_: id, _: SEL, _: id) callconv(.c) void {
    fire(.help_shortcuts);
}
fn onMenuHelpAbout(_: id, _: SEL, _: id) callconv(.c) void {
    fire(.help_about);
}

fn makeTarget() id {
    const ns_object = cls("NSObject") orelse return null;
    if (cls("SawdustMenuTarget") == null) {
        const c = objc_allocateClassPair(ns_object, "SawdustMenuTarget", 0) orelse return null;
        // 类型编码：v=void，@=self，:=SEL，@=sender
        _ = class_addMethod(c, sel("menuNew:"), @ptrCast(&onMenuNew), "v@:@");
        _ = class_addMethod(c, sel("menuOpen:"), @ptrCast(&onMenuOpen), "v@:@");
        _ = class_addMethod(c, sel("menuSave:"), @ptrCast(&onMenuSave), "v@:@");
        _ = class_addMethod(c, sel("menuSaveAs:"), @ptrCast(&onMenuSaveAs), "v@:@");
        _ = class_addMethod(c, sel("menuImportMidi:"), @ptrCast(&onMenuImportMidi), "v@:@");
        _ = class_addMethod(c, sel("menuExportMidi:"), @ptrCast(&onMenuExportMidi), "v@:@");
        _ = class_addMethod(c, sel("menuExportAudio:"), @ptrCast(&onMenuExportAudio), "v@:@");
        _ = class_addMethod(c, sel("menuPreferences:"), @ptrCast(&onMenuPreferences), "v@:@");
        _ = class_addMethod(c, sel("menuAllPlugins:"), @ptrCast(&onMenuAllPlugins), "v@:@");
        _ = class_addMethod(c, sel("menuHelpShortcuts:"), @ptrCast(&onMenuHelpShortcuts), "v@:@");
        _ = class_addMethod(c, sel("menuHelpAbout:"), @ptrCast(&onMenuHelpAbout), "v@:@");
        objc_registerClassPair(c);
    }
    const c = cls("SawdustMenuTarget") orelse return null;
    return msg_id(c, sel("new")) orelse null;
}

// ── 菜单构造辅助 ──────────────────────────────────────────────────────────
fn newMenu(title: []const u8) id {
    const c = cls("NSMenu") orelse return null;
    const obj = msg_id(c, sel("alloc")) orelse return null;
    const title_str = nsStr(title) orelse return null;
    const m = msg_id_id(obj, sel("initWithTitle:"), title_str) orelse return null;
    // 默认按 target/action 自动启用；我们的自绘动作函数不是标准 NSMenuItemValidation，
    // 关掉自动判定，所有条目保持默认启用（与自绘菜单一致）。
    msg_void_bool(m, sel("setAutoenablesItems:"), false);
    return m;
}

fn newItem(title: []const u8, action: SEL, key: []const u8) id {
    const c = cls("NSMenuItem") orelse return null;
    const obj = msg_id(c, sel("alloc")) orelse return null;
    const title_str = nsStr(title) orelse return null;
    const key_str = nsStr(key) orelse return null;
    return msg_item_ctor(obj, sel("initWithTitle:action:keyEquivalent:"), title_str, action, key_str);
}

fn addItem(menu: id, item: id) void {
    msg_void_id(menu, sel("addItem:"), item);
}

fn addSeparator(menu: id) void {
    const c = cls("NSMenuItem") orelse return;
    const sep = msg_id(c, sel("separatorItem")) orelse return;
    addItem(menu, sep);
}

fn addSubmenu(parent_menu: id, parent_item: id, child_menu: id) void {
    msg_void_id_id(parent_menu, sel("setSubmenu:forItem:"), child_menu, parent_item);
}

/// 标准动作（target 留 null，走响应链由 NSApp/窗口处理）
fn stdItem(title: []const u8, action: [*:0]const u8, key: []const u8) id {
    const item = newItem(title, sel(action), key) orelse return null;
    if (key.len != 0) msg_void_usize(item, sel("setKeyEquivalentModifierMask:"), cmd_mask);
    return item;
}

/// 自定义动作：绑定到动态 target
fn actionItem(title: []const u8, action: [*:0]const u8, key: []const u8, mods: usize) id {
    const item = newItem(title, sel(action), key) orelse return null;
    if (g_target) |t| msg_void_id(item, sel("setTarget:"), t);
    if (key.len != 0) msg_void_usize(item, sel("setKeyEquivalentModifierMask:"), mods);
    return item;
}

/// 安装主菜单（在 MacWindow.init 里窗口 show+activate 之后调用一次）
pub fn install(app: id) void {
    if (app == null or g_installed) return;
    g_installed = true;
    g_target = makeTarget();

    const main = newMenu("") orelse return;

    // ── 应用菜单（第一项；菜单栏上自动显示 CFBundleName = Sawdust）──
    // 「关于」移入「帮助」菜单，这里不再重复；「设置…」= 打开 Sawdust 自带设置页（command ,）。
    const app_item = newItem("Sawdust", null, "") orelse return;
    addItem(main, app_item);
    const app_menu = newMenu("Sawdust") orelse return;
    if (actionItem("设置…", "menuPreferences:", ",", cmd_mask)) |it| addItem(app_menu, it);
    addSeparator(app_menu);
    if (stdItem("隐藏 Sawdust", "hide:", "h")) |it| addItem(app_menu, it);
    if (newItem("隐藏其他", sel("hideOtherApplications:"), "h")) |it| {
        msg_void_usize(it, sel("setKeyEquivalentModifierMask:"), cmd_mask | opt_mask);
        addItem(app_menu, it);
    }
    addSeparator(app_menu);
    if (stdItem("退出 Sawdust", "terminate:", "q")) |it| addItem(app_menu, it);
    addSubmenu(main, app_item, app_menu);

    // ── 文件（对应应用内顶栏原「文件」下拉）──
    const file_item = newItem("文件", null, "") orelse return;
    addItem(main, file_item);
    const file_menu = newMenu("文件") orelse return;
    if (actionItem("新建（空）", "menuNew:", "n", cmd_mask)) |it| addItem(file_menu, it);
    if (actionItem("打开…", "menuOpen:", "o", cmd_mask)) |it| addItem(file_menu, it);
    if (actionItem("保存", "menuSave:", "s", cmd_mask)) |it| addItem(file_menu, it);
    if (actionItem("另存为…", "menuSaveAs:", "s", cmd_mask | shift_mask)) |it| addItem(file_menu, it);
    addSeparator(file_menu);
    if (actionItem("导入 MIDI…", "menuImportMidi:", "", 0)) |it| addItem(file_menu, it);
    if (actionItem("导出 MIDI…", "menuExportMidi:", "", 0)) |it| addItem(file_menu, it);
    if (actionItem("导出音频…", "menuExportAudio:", "", 0)) |it| addItem(file_menu, it);
    addSubmenu(main, file_item, file_menu);

    // ── 工具（原顶栏「插件」按钮迁移至此的「所有插件」）──
    const tools_item = newItem("工具", null, "") orelse return;
    addItem(main, tools_item);
    const tools_menu = newMenu("工具") orelse return;
    if (actionItem("所有插件", "menuAllPlugins:", "", 0)) |it| addItem(tools_menu, it);
    addSubmenu(main, tools_item, tools_menu);

    // ── 窗口 ──
    const win_item = newItem("窗口", null, "") orelse return;
    addItem(main, win_item);
    const win_menu = newMenu("窗口") orelse return;
    if (stdItem("关闭窗口", "performClose:", "w")) |it| addItem(win_menu, it);
    if (stdItem("最小化", "performMiniaturize:", "m")) |it| addItem(win_menu, it);
    if (stdItem("缩放", "performZoom:", "")) |it| addItem(win_menu, it);
    addSubmenu(main, win_item, win_menu);

    // ── 帮助（原顶栏「帮助 ▾」的快捷键 / 关于）──
    const help_item = newItem("帮助", null, "") orelse return;
    addItem(main, help_item);
    const help_menu = newMenu("帮助") orelse return;
    if (actionItem("快捷键", "menuHelpShortcuts:", "", 0)) |it| addItem(help_menu, it);
    if (actionItem("关于 Sawdust", "menuHelpAbout:", "", 0)) |it| addItem(help_menu, it);
    addSubmenu(main, help_item, help_menu);

    msg_void_id(app.?, sel("setMainMenu:"), main);
}

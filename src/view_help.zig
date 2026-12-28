//! 帮助窗口：两页共用同一个浮窗（工具栏「帮助 ▾」下拉 / macOS 系统菜单栏「帮助」里选）——
//! `.shortcuts` 基本操作速查、`.about` 关于（许可与第三方组件）。
//! 快捷键文案以**实际键位**为准——改动快捷键时记得同步这里；macOS 显示层自动把
//! Ctrl / Alt / Shift 换成 command  / option  / shift （见 `keyLabel`）。

const std = @import("std");
const Ui = @import("ui.zig").Ui;
const app_mod = @import("app.zig");
const App = app_mod.App;
const util = @import("view_util.zig");
const window_mod = @import("window.zig");
const builtin = @import("builtin");

const title_h: i32 = 22;
const min_w: i32 = 360;
// 可滚动 + 可拉伸 → 允许缩得很小（缩放很大时逻辑屏幕也会很小）
const min_h: i32 = 180;
/// 「关于」页的最小高度：**一屏装下不滚**（与默认高度一致——用户拍板 250）
const about_min_h: i32 = 250;
const row_h: i32 = 21;
/// 键位列宽（说明列从 `key_w` 之后开始）
const key_w: i32 = 170;

/// 外链：显示文本（紧凑）/ 实际打开地址（带协议，ShellExecute 更稳）
const repo_display = "github.com/NeonMedusa/Sawdust";
const repo_open: [:0]const u8 = "https://github.com/NeonMedusa/Sawdust";
const miniaudio_open: [:0]const u8 = "https://github.com/mackron/miniaudio";
const stb_open: [:0]const u8 = "https://github.com/nothings/stb";
const zig_vst3_open: [:0]const u8 = "https://github.com/NeonMedusa/zig-vst3";
const vst3sdk_open: [:0]const u8 = "https://github.com/steinbergmedia/vst3sdk";

/// 快捷键页的表格行（节标题 / 键位 + 说明）
const Row = struct { sec: bool, key: []const u8, desc: []const u8 };
const rows = [_]Row{
    .{ .sec = true, .key = "常用", .desc = "" },
    .{ .sec = false, .key = "空格", .desc = "播放 / 暂停" },
    .{ .sec = false, .key = "Ctrl + Z", .desc = "撤销" },
    .{ .sec = false, .key = "Ctrl + Alt + Z", .desc = "重做" },
    .{ .sec = false, .key = "Ctrl + S / Ctrl + O", .desc = "保存 / 打开工程" },

    .{ .sec = true, .key = "选择与编辑", .desc = "" },
    .{ .sec = false, .key = "Ctrl + 左键拖动", .desc = "框选音符 / 片段" },
    .{ .sec = false, .key = "Ctrl + Shift + 左键拖动", .desc = "追加到选区" },
    .{ .sec = false, .key = "Ctrl + Shift + 右键拖动", .desc = "从选区中剔除" },
    .{ .sec = false, .key = "Ctrl + A", .desc = "全选" },
    .{ .sec = false, .key = "Delete", .desc = "删除选中内容" },
    .{ .sec = false, .key = "Ctrl + B", .desc = "克隆选中内容" },
    .{ .sec = false, .key = "Ctrl + C / Ctrl + V", .desc = "复制 / 粘贴到鼠标位置" },
    .{ .sec = false, .key = "Ctrl + X", .desc = "剪切选中内容" },
    .{ .sec = false, .key = "Ctrl + M", .desc = "静音 / 取消静音选中音符或片段" },
    .{ .sec = false, .key = "Ctrl + Q", .desc = "量化选中音符 / 片段（两端上当前网格）" },
    .{ .sec = false, .key = "Ctrl + ↑ / ↓", .desc = "音符上 / 下移动八度；片段上 / 下移动一轨" },
    .{ .sec = false, .key = "Shift + ↑ / ↓", .desc = "音符上 / 下移动半音；片段上 / 下移动一轨" },
    .{ .sec = false, .key = "Ctrl / Shift + ← / →", .desc = "音符或片段左 / 右移动一小节（Ctrl）/ 网格（Shift）" },
    .{ .sec = false, .key = "Alt + 拖动", .desc = "按 1 步（最细网格）拖动 / 拉伸 / 放置音符与片段" },

    .{ .sec = true, .key = "视图", .desc = "" },
    .{ .sec = false, .key = "Ctrl + 滚轮", .desc = "横向缩放" },
    .{ .sec = false, .key = "Shift + 滚轮", .desc = "纵向缩放" },
    .{ .sec = false, .key = "Ctrl + 单击横向滚动条", .desc = "跳转到点击位置" },
};

/// 关于页的**第三方库**表：名称 / 许可 / 版权（版权行 = 许可要求随分发携带的那段）。
/// 本程序自己的许可放在顶部“开源协议”行里（不占表）。
// android_only：只在安卓包里随 APK 分发的组件（桌面构建不存在这些声明，不列）。
const AboutItem = struct { name: []const u8, license: []const u8, copyright: []const u8, url: [:0]const u8, android_only: bool = false };
const about_items = [_]AboutItem{
    .{ .name = "miniaudio", .license = "Public Domain/MIT", .copyright = "Copyright (c) 2026 David Reid", .url = miniaudio_open },
    .{ .name = "stb", .license = "Public Domain/MIT", .copyright = "Copyright (c) 2017 Sean Barrett", .url = stb_open },
    .{ .name = "zig-vst3", .license = "MIT", .copyright = "Copyright (c) 2026 Josh Burgess", .url = zig_vst3_open },
    .{ .name = "vst3sdk", .license = "MIT", .copyright = "Copyright (c) 2026 Steinberg Media Technologies GmbH", .url = vst3sdk_open },
    // 安卓端涉及的声明（只在安卓端列；许可原文在仓库 LICENSES/）
    .{ .name = "Android NDK", .license = "Apache-2.0", .copyright = "Copyright (C) 2005-2024 The Android Open Source Project", .url = "https://developer.android.com/ndk", .android_only = true },
};

/// 顶部那几行的标签（与组件表共用同一列宽 → 上下对齐）
const about_header_labels = [_][]const u8{ "项目仓库", "软件版本", "开源协议" };

/// 返回 true = 鼠标被窗口消费
pub fn draw(ui: *Ui, app: *App, w: i32, h: i32) bool {
    const hw = &app.help_win;
    if (!hw.open) return false;
    // 「关于」页：最小宽度 = **三列都在一行里的自然宽**（vst3sdk 那行不换行、不裁字），
    // 但**不得超过屏幕宽**——大缩放下逻辑屏幕很小，否则窗口会宽出屏幕、右边永远看不到
    const min_w_here: i32 = if (hw.page == .about)
        @min(aboutNaturalWidth(ui), @max(min_w, w - 20))
    else
        min_w;
    const min_h_here: i32 = if (hw.page == .about) about_min_h else min_h;
    util.clampWindow(w, h, &hw.x, &hw.y, &hw.w, &hw.h, min_w_here, min_h_here); // 与机架/混音台共用
    const x = hw.x;
    const y = hw.y;
    const ww = hw.w;
    const hh = hw.h;

    // ── 窗口外壳（共享 `util.windowChrome`；关闭时本窗口无额外清理）──
    const title = switch (hw.page) {
        .shortcuts => "帮助 — 快捷键",
        .about => "关于 Sawdust",
    };
    if (util.windowChrome(ui, 9500, 9501, title, title_h, 24, &hw.x, &hw.y, &hw.w, &hw.h, &hw.grab_dx, &hw.grab_dy, &hw.resize_w0, &hw.resize_h0, &hw.resize_mx, &hw.resize_my, true)) {
        hw.open = false;
        return true;
    }

    // 内容：**可滚动**（标题栏固定，内容区裁剪 + 滚轮；两页共用这套外壳）
    const content_top = y + title_h + 1;
    const content_vis: i32 = hh - title_h - 1;
    const max_scroll: i32 = @max(0, hw.content_h - content_vis);
    if (util.hitUI(ui, x + 1, content_top, ww - 2, content_vis)) {
        hw.scroll = std.math.clamp(hw.scroll - ui.wheel * 28, 0, max_scroll);
    }
    hw.scroll = std.math.clamp(hw.scroll, 0, max_scroll);
    const saved_clip = ui.renderer.pushClip(x + 1, content_top, ww - 2, content_vis);
    var yy = content_top + 10 - hw.scroll;
    yy = switch (hw.page) {
        .shortcuts => drawShortcuts(ui, x, yy, ww),
        .about => drawAbout(ui, x, yy, ww),
    };
    ui.renderer.popClip(saved_clip);
    // 内容总高：与 scroll 无关（yy 已被 scroll 偏移过，加回来才不变）
    hw.content_h = (yy - content_top) + hw.scroll + 12;

    return util.inRect(ui.mouse_x, ui.mouse_y, x, y, ww, hh);
}

/// macOS 上把快捷键文案里的 Ctrl / Alt / Shift 换成 Mac 键位符号（command  / option  / shift ）。
/// macOS 窗口后端把 Cmd 映射成上层 ctrl、Option 映射成上层 alt，所以文案与实际键位一致；
/// 仅改显示、不改按键行为。每个替换都变短（"Ctrl" 4→"command " 3、"Alt" 3→"option " 3、
/// "Shift" 5→"shift " 3），输出字节数不会超过输入，`out.len >= s.len` 即可安全写入。
fn keyLabel(s: []const u8, out: []u8) []const u8 {
    if (comptime builtin.os.tag != .macos) return s;
    std.debug.assert(out.len >= s.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (std.mem.startsWith(u8, s[i..], "Ctrl")) {
            @memcpy(out[n..][0.."command ".len], "command ");
            n += "command ".len;
            i += "Ctrl".len;
        } else if (std.mem.startsWith(u8, s[i..], "Alt")) {
            @memcpy(out[n..][0.."option ".len], "option ");
            n += "option ".len;
            i += "Alt".len;
        } else if (std.mem.startsWith(u8, s[i..], "Shift")) {
            @memcpy(out[n..][0.."shift ".len], "shift ");
            n += "shift ".len;
            i += "Shift".len;
        } else {
            out[n] = s[i];
            n += 1;
            i += 1;
        }
    }
    return out[0..n];
}

/// 快捷键页：两列（键位 / 说明），节标题用强调色。返回布局后的 `yy`
fn drawShortcuts(ui: *Ui, x: i32, yy_in: i32, ww: i32) i32 {
    var yy = yy_in;
    var key_buf: [256]u8 = undefined;
    var desc_buf: [256]u8 = undefined;
    for (&rows) |r| {
        if (r.sec) {
            yy += 6;
            ui.label(r.key, x + 12, yy, ui.theme.accent);
            yy += row_h + 1;
            ui.renderer.hline(x + 12, yy - 5, ww - 24, ui.theme.panel_border);
            continue;
        }
        ui.label(keyLabel(r.key, &key_buf), x + 20, yy, ui.theme.text);
        ui.label(keyLabel(r.desc, &desc_buf), x + 20 + key_w, yy, ui.theme.text_dim);
        yy += row_h;
    }
    return yy;
}

test "view_help: 快捷键文案按平台映射（macOS = command /option /shift ，其余原样）" {
    var kbuf: [256]u8 = undefined;
    var dbuf: [256]u8 = undefined;
    const key = "Ctrl + Alt + Z";
    const desc = "音符或片段左 / 右移动一小节（Ctrl）/ 网格（Shift）";
    const got_key = keyLabel(key, &kbuf);
    const got_desc = keyLabel(desc, &dbuf);
    if (comptime builtin.os.tag == .macos) {
        try std.testing.expectEqualStrings("command  + option  + Z", got_key);
        try std.testing.expect(std.mem.indexOf(u8, got_desc, "（command ）") != null);
        try std.testing.expect(std.mem.indexOf(u8, got_desc, "（shift ）") != null);
    } else {
        try std.testing.expectEqualStrings(key, got_key);
        try std.testing.expectEqualStrings(desc, got_desc);
    }
}

/// 「关于」表的列宽：按整块实测最大值（名字与协议挨得近，不用固定魔法数）
const AboutCols = struct { name: i32, lic: i32, copy: i32 };
fn aboutCols(ui: *Ui) AboutCols {
    var c = AboutCols{ .name = 0, .lic = 0, .copy = 0 };
    for (&about_items) |it| {
        if (it.android_only and comptime !builtin.abi.isAndroid()) continue;
        c.name = @max(c.name, @as(i32, @intFromFloat(ui.font.measure(it.name))));
        c.lic = @max(c.lic, @as(i32, @intFromFloat(ui.font.measure(it.license))));
        c.copy = @max(c.copy, @as(i32, @intFromFloat(ui.font.measure(it.copyright))));
    }
    // 顶部标签列也要塞得下（否则“开源协议”会顶到许可列）
    for (about_header_labels) |lb| {
        c.name = @max(c.name, @as(i32, @intFromFloat(ui.font.measure(lb))));
    }
    return c;
}

/// 「关于」页的最小窗口宽：左 20 + 名称列 + 16 + 许可列 + 16 + 版权列 + **右 20**
/// （右边多留几个像素：最长那行贴边看着挤）
fn aboutNaturalWidth(ui: *Ui) i32 {
    const c = aboutCols(ui);
    return 20 + c.name + 16 + c.lic + 16 + c.copy + 20;
}

/// 关于页：顶部四行（自由软件声明 / 软件版本 / 开源协议 / 项目仓库）+ “第三方库”三列表。
/// 列宽**固定**（整块实测最大值）——窗口最小宽已保证最长那行放得下，**不做自动换行**。
fn drawAbout(ui: *Ui, x: i32, yy_in: i32, ww: i32) i32 {
    var yy = yy_in;
    const cols = aboutCols(ui);
    const label_w = cols.name + 16;
    const lic_x = x + 20 + label_w;
    const note_x = lic_x + cols.lic + 16;

    // ① 一句话说明
    ui.label("Sawdust是完全免费开源的自由软件", x + 20, yy, ui.theme.text);
    yy += row_h;

    // ② 软件版本
    ui.label("软件版本", x + 20, yy, ui.theme.text);
    ui.label(app_mod.app_version, x + 20 + label_w, yy, ui.theme.text_dim);
    yy += row_h;

    // ③ 开源协议（本程序自身的许可 + 版权）
    ui.label("开源协议", x + 20, yy, ui.theme.text);
    ui.label("Apache-2.0", lic_x, yy, ui.theme.text_dim);
    ui.label("Copyright (c) 2026 NeonMedusa and contributors", note_x, yy, ui.theme.text_dim);
    yy += row_h;

    // ④ 项目仓库（可点；用户拍板放在开源协议下面）
    {
        const hovered = util.hitUI(ui, x + 16, yy - 2, ww - 32, row_h);
        ui.label("项目仓库", x + 20, yy, if (hovered) ui.theme.accent else ui.theme.text);
        ui.label(repo_display, x + 20 + label_w, yy, if (hovered) ui.theme.accent else ui.theme.text_dim);
        if (hovered and ui.mouse_pressed) window_mod.openExternalUrl(repo_open);
        yy += row_h + 6;
    }

    // ⑤ 第三方库（与上面同一套列宽）
    ui.renderer.hline(x + 12, yy - 3, ww - 24, ui.theme.panel_border);
    yy += 6;
    ui.label("第三方库：", x + 20, yy, ui.theme.text);
    yy += row_h;
    for (&about_items) |it| {
        if (it.android_only and comptime !builtin.abi.isAndroid()) continue;
        // **整行悬停变强调色**（三段一起），点击开对应仓库
        const hovered = util.hitUI(ui, x + 16, yy - 2, ww - 32, row_h);
        const col = if (hovered) ui.theme.accent else ui.theme.text_dim;
        ui.label(it.name, x + 20, yy, if (hovered) ui.theme.accent else ui.theme.text);
        ui.label(it.license, lic_x, yy, col);
        ui.label(it.copyright, note_x, yy, col);
        if (hovered and ui.mouse_pressed) window_mod.openExternalUrl(it.url);
        yy += row_h;
    }
    return yy;
}

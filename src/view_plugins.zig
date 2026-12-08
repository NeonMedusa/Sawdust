//! 插件管理窗口：扫描文件夹 / 单文件清单 + 手动扫描 + 结果列表。
//!
//! 数据：`app.plugin_cfg`（`plugins.json`）/ `app.plugin_cache`（`plugins_cache.json`）
//! ——见 `plugin_db.zig`；扫描 worker 由 main 驱动（本模块只置 pending 标志，
//! 不直接碰 io / 进程）。UI 与行为约定见 `tmp/changes-notes.md`「插件管理器」。

const std = @import("std");
const Ui = @import("ui.zig").Ui;
const app_mod = @import("app.zig");
const App = app_mod.App;
const util = @import("view_util.zig");
const plugin_db = @import("plugin_db.zig");

const title_h: i32 = 22;
const min_w: i32 = 500;
const min_h: i32 = 340;
const row_h: i32 = 20;
const list_row_h: i32 = 18;
const tag_w: i32 = 80; // 结果行角色标签列宽

/// 扫描路径的**显示形态**：落在应用目录下 → 把 **exe 目录**前缀换成 `~`。
/// 例：`<exe>/data/vst3` → `~/data/vst3`（用户自己挑的普通目录原样返回）。
/// 只在两边都是绝对路径时替换（便携模式 `data/` 是相对路径 → 原样显示，不抄写）。
pub fn displayScanPath(app: *const App, path: []const u8, out: []u8) []const u8 {
    const dr = app.dataRoot();
    if (dr.len == 0 or path.len == 0) return path;
    if (!std.fs.path.isAbsolute(dr) or !std.fs.path.isAbsolute(path)) return path;
    const parent = std.fs.path.dirname(dr) orelse return path;
    if (parent.len == 0) return path;
    // 前缀相等（Windows 路径忽略大小写）+ 后一个字符是分隔符
    if (path.len <= parent.len) return path;
    if (!std.ascii.eqlIgnoreCase(path[0..parent.len], parent)) return path;
    if (path[parent.len] != '/' and path[parent.len] != '\\') return path;
    return std.fmt.bufPrint(out, "~{s}", .{path[parent.len..]}) catch path;
}

/// 相对时间文本（buf 由调用方提供）
fn agoText(ts: i64, buf: []u8) []const u8 {
    if (ts <= 0) return "从未扫描";
    const now: i64 = plugin_db.unixTime();
    const d: i64 = if (now > ts) now - ts else 0;
    if (d < 60) return std.fmt.bufPrint(buf, "{d} 秒前", .{d}) catch "";
    if (d < 3600) return std.fmt.bufPrint(buf, "{d} 分钟前", .{@divTrunc(d, 60)}) catch "";
    if (d < 86400) return std.fmt.bufPrint(buf, "{d} 小时前", .{@divTrunc(d, 3600)}) catch "";
    return std.fmt.bufPrint(buf, "{d} 天前", .{@divTrunc(d, 86400)}) catch "";
}

/// 返回 true = 鼠标被窗口消费（同 view_help/view_rack 惯例）
pub fn draw(ui: *Ui, app: *App, w: i32, h: i32) bool {
    const pm = &app.plugin_mgr;
    if (!pm.open) return false;
    pm.w = std.math.clamp(pm.w, min_w, @max(min_w, w - 20));
    pm.h = std.math.clamp(pm.h, min_h, @max(min_h, h - 20));
    pm.x = std.math.clamp(pm.x, 0, @max(0, w - pm.w));
    pm.y = std.math.clamp(pm.y, 0, @max(0, h - pm.h));
    const x = pm.x;
    const y = pm.y;
    const ww = pm.w;
    const hh = pm.h;

    // ── 窗口外壳（共享 `util.windowChrome`；本窗口不可缩放）──
    var rs_w0: i32 = 0; // 缩放快照占位（本窗口不可缩放，只是传参）
    var rs_h0: i32 = 0;
    var rs_mx: i32 = 0;
    var rs_my: i32 = 0;
    if (util.windowChrome(ui, 9700, 0, "插件管理", title_h, 24, &pm.x, &pm.y, &pm.w, &pm.h, &pm.grab_dx, &pm.grab_dy, &rs_w0, &rs_h0, &rs_mx, &rs_my, false)) {
        pm.open = false;
        return true;
    }

    var yy = y + title_h + 8;
    const left = x + 10;
    const right = x + ww - 12;
    const cw = @max(64, right - left);

    const cfg = if (app.plugin_cfg) |*c| c else {
        ui.label("（数据目录不可用——请检查启动目录）", left, yy, ui.theme.danger);
        return util.inRect(ui.mouse_x, ui.mouse_y, x, y, ww, hh);
    };

    // ── 扫描文件夹（**同一套目录也用于 .sf2 音色库**）──
    ui.label("扫描文件夹（VST插件 + SF2音色库）", left, yy, ui.theme.accent);
    yy += 18;
    {
        var fi: usize = 0;
        while (fi < cfg.folders.items.len) : (fi += 1) {
            const f = &cfg.folders.items[fi];
            const ry = yy + @as(i32, @intCast(fi)) * row_h;
            // 启用开关（小方块；关闭 = 灰——暂不扫该目录）
            const sw: i32 = 13;
            const sw_y = ry + @divTrunc(row_h - sw, 2);
            const sw_hov = util.hitUI(ui, left, sw_y, sw, sw);
            ui.renderer.fillRect(left, sw_y, sw, sw, if (f.enabled) ui.theme.accent else ui.theme.slider_track);
            ui.renderer.strokeRect(left, sw_y, sw, sw, ui.theme.panel_border);
            if (sw_hov and ui.mouse_pressed) {
                f.enabled = !f.enabled;
                app.plugin_cfg_dirty = true;
            }
            // 删除按钮
            const del_w: i32 = 18;
            const del_x = right - del_w;
            const path_x = left + sw + 8;
            const del_hov = util.hitUI(ui, del_x, ry + 1, del_w, row_h - 2);
            ui.renderer.fillRect(del_x, ry + 1, del_w, row_h - 2, if (del_hov) ui.theme.danger else ui.theme.slider_track);
            ui.label("×", del_x + 5, ry + 3, ui.theme.text);
            if (del_hov and ui.mouse_pressed) {
                _ = cfg.removeFolder(f.path);
                app.plugin_cfg_dirty = true;
                break; // 列表已变：本帧停止画后续行（防悬垂）
            }
            var disp_buf: [1024]u8 = undefined;
            ui.labelClipped(displayScanPath(app, f.path, &disp_buf), path_x, ry + 3, @max(8, del_x - path_x - 6), if (f.enabled) ui.theme.text else ui.theme.text_dim);
        }
        yy += @as(i32, @intCast(cfg.folders.items.len)) * row_h;
    }
    {
        const bw: i32 = 122;
        const bh: i32 = 22;
        const hov = util.hitUI(ui, left, yy + 2, bw, bh);
        ui.renderer.fillRect(left, yy + 2, bw, bh, if (hov) ui.theme.item_hover else ui.theme.slider_track);
        ui.renderer.strokeRect(left, yy + 2, bw, bh, ui.theme.panel_border);
        ui.label("+ 添加文件夹…", left + 10, yy + 8, ui.theme.text);
        if (hov and ui.mouse_pressed) app.pending_plugin_folder_pick = true;
        yy += 28;
    }

    // ── 单文件条目 ──
    ui.label("单文件", left, yy, ui.theme.accent);
    yy += 18;
    {
        var si: usize = 0;
        while (si < cfg.files.items.len) : (si += 1) {
            const p = cfg.files.items[si];
            const ry = yy + @as(i32, @intCast(si)) * row_h;
            const del_w: i32 = 18;
            const del_x = right - del_w;
            const del_hov = util.hitUI(ui, del_x, ry + 1, del_w, row_h - 2);
            ui.renderer.fillRect(del_x, ry + 1, del_w, row_h - 2, if (del_hov) ui.theme.danger else ui.theme.slider_track);
            ui.label("×", del_x + 5, ry + 3, ui.theme.text);
            if (del_hov and ui.mouse_pressed) {
                _ = cfg.removeFile(p);
                app.plugin_cfg_dirty = true;
                break;
            }
            var disp_buf2: [1024]u8 = undefined;
            ui.labelClipped(displayScanPath(app, p, &disp_buf2), left, ry + 3, @max(8, del_x - left - 6), ui.theme.text);
        }
        yy += @as(i32, @intCast(cfg.files.items.len)) * row_h;
    }
    {
        const bw: i32 = 122;
        const bh: i32 = 22;
        const hov = util.hitUI(ui, left, yy + 2, bw, bh);
        ui.renderer.fillRect(left, yy + 2, bw, bh, if (hov) ui.theme.item_hover else ui.theme.slider_track);
        ui.renderer.strokeRect(left, yy + 2, bw, bh, ui.theme.panel_border);
        ui.label("+ 添加文件…", left + 10, yy + 8, ui.theme.text);
        if (hov and ui.mouse_pressed) app.pending_plugin_file_pick = true;
        yy += 30;
    }

    // ── 扫描控制 + 状态 ──
    {
        const bh: i32 = 24;
        const bw: i32 = 104;
        const hov = util.hitUI(ui, left, yy, bw, bh);
        const scanning = pm.scanning or app.sf2_scan != null;
        ui.renderer.fillRect(left, yy, bw, bh, if (hov) ui.theme.item_hover else ui.theme.slider_track);
        ui.renderer.strokeRect(left, yy, bw, bh, ui.theme.panel_border);
        ui.label(if (scanning) "取消扫描" else "开始扫描", left + 22, yy + 5, if (scanning) ui.theme.danger else ui.theme.text);
        if (hov and ui.mouse_pressed) {
            if (scanning) {
                app.pending_scan_cancel = true;
            } else {
                app.pending_scan_start = true;
            }
        }

        var sb: [512]u8 = undefined;
        var rb: [64]u8 = undefined;
        if (scanning) {
            const done = pm.scan_ok + pm.scan_err;
            var sf2_note: []const u8 = "";
            var fb: [64]u8 = undefined;
            if (app.sf2_scan) |*sc| {
                sf2_note = std.fmt.bufPrint(&fb, " · 音色库 {d}/{d}", .{ sc.done(), sc.total() }) catch "";
            }
            const total_t = if (pm.scanning and pm.scan_total > 0)
                (std.fmt.bufPrint(&sb, "扫描中… 插件 {d}/{d}{s}", .{ done, pm.scan_total, sf2_note }) catch "")
            else
                (std.fmt.bufPrint(&sb, "扫描中…{s}", .{sf2_note}) catch "");
            ui.labelClipped(total_t, left + bw + 10, yy + 6, cw - bw - 12, ui.theme.text);
            if (pm.scan_current_len > 0) {
                var cb: [288]u8 = undefined;
                const cur = std.fmt.bufPrint(&cb, "当前：{s}", .{std.fs.path.basename(pm.scan_current_buf[0..pm.scan_current_len])}) catch "";
                ui.labelClipped(cur, left + bw + 10, yy + 22, cw - bw - 12, ui.theme.text_dim);
            }
        } else if (app.plugin_cache != null or app.sf2_lib != null) {
            var fb: [160]u8 = undefined;
            const sf2_note = if (app.sf2_lib) |*lib|
                (std.fmt.bufPrint(&fb, " · 音色库 {d} 本", .{lib.okCount()}) catch "")
            else
                "";
            if (app.plugin_cache) |*cache| {
                const ago = agoText(cache.scanned_at, &rb);
                const s = std.fmt.bufPrint(&sb, "上次扫描：{s} · 插件 {d} 可用 · {d} 失败{s}", .{
                    ago,
                    cache.okCount(),
                    cache.errCount(),
                    sf2_note,
                }) catch "";
                ui.labelClipped(s, left + bw + 10, yy + 6, cw - bw - 12, if (cache.completed) ui.theme.text_dim else ui.theme.danger);
            } else {
                const s = std.fmt.bufPrint(&sb, "上次扫描{s}", .{sf2_note}) catch "";
                ui.labelClipped(s, left + bw + 10, yy + 6, cw - bw - 12, ui.theme.text_dim);
            }
        } else {
            ui.label("尚未扫描（需要手动点「开始扫描」）", left + bw + 10, yy + 6, ui.theme.text_dim);
        }
        yy += bh + (if (pm.scanning and pm.scan_current_len > 0) @as(i32, 20) else 4);
    }
    // 崩溃提示行（上次扫描被某个插件带崩 → 它不在结果里）
    if (app.plugin_cache) |*cache| {
        if (!pm.scanning) {
            if (cache.crashed_after) |cpath| {
                var cb: [600]u8 = undefined;
                const s = std.fmt.bufPrint(&cb, "上次扫描：{s} 使扫描进程崩溃——已跳过该插件", .{cpath}) catch "";
                ui.labelClipped(s, left, yy, cw, ui.theme.danger);
                yy += 16;
            }
        }
    }

    // ── 结果列表 ──
    ui.label("扫描结果", left, yy, ui.theme.accent);
    {
        // “隐藏失败项”开关（右键侧小按钮）
        const bw: i32 = 96;
        const bh: i32 = 18;
        const bx = right - bw;
        const hov = util.hitUI(ui, bx, yy - 2, bw, bh);
        ui.renderer.fillRect(bx, yy - 2, bw, bh, if (hov) ui.theme.item_hover else ui.theme.slider_track);
        ui.renderer.strokeRect(bx, yy - 2, bw, bh, ui.theme.panel_border);
        ui.label(if (pm.hide_ignored) "显示失败项" else "隐藏失败项", bx + 8, yy + 2, ui.theme.text);
        if (hov and ui.mouse_pressed) pm.hide_ignored = !pm.hide_ignored;
    }
    yy += 18;
    const list_top = yy;
    const list_h = @max(20, y + hh - 8 - list_top);
    const cache = if (app.plugin_cache) |*c| c else {
        ui.label("（尚无结果——点「开始扫描」）", left, list_top + 2, ui.theme.text_dim);
        return util.inRect(ui.mouse_x, ui.mouse_y, x, y, ww, hh);
    };

    const n_ok = cache.okCount();
    const n_err = cache.errCount();
    // 音色库行（可无：没扫描过 / 一本也没扫到）
    const fonts: []const @import("soundfont_db.zig").Font = app.sf2LibFonts();
    var n_fonts: usize = 0;
    var n_fonts_err: usize = 0;
    for (fonts) |f| {
        if (f.ok) n_fonts += 1 else n_fonts_err += 1;
    }
    const show_font_err = !pm.hide_ignored;
    // 插件在前、音色库在后（**不分段标题**：`[乐器]/[效果]/[音色库]` 前缀已足够区分）
    const n_rows: usize = n_ok + (if (pm.hide_ignored) 0 else n_err) + n_fonts +
        (if (show_font_err) n_fonts_err else 0);
    const content_h: i32 = @as(i32, @intCast(n_rows)) * list_row_h;
    if (util.hitUI(ui, left, list_top, cw, list_h)) {
        pm.scroll = std.math.clamp(pm.scroll - util.scrollDelta(ui), 0, @max(0, content_h - list_h));
    }
    pm.scroll = std.math.clamp(pm.scroll, 0, @max(0, content_h - list_h));

    if (n_ok + n_err + n_fonts + n_fonts_err == 0) {
        ui.label(if (cache.scanned_at == 0) "（尚无结果——点「开始扫描」）" else "（没有条目）", left, list_top + 2, ui.theme.text_dim);
    } else {
        const saved = ui.renderer.pushClip(left, list_top, cw - 4, list_h);
        defer ui.renderer.popClip(saved);
        var row: i32 = 0;
        // ok 条目在前（worker 已按路径排序），失败条目按开关追加在后
        for (cache.entries) |*e| {
            if (!e.ok) continue;
            drawResultRow(ui, e, left, list_top + row * list_row_h - pm.scroll, cw, list_top, list_h);
            row += 1;
        }
        if (!pm.hide_ignored) {
            for (cache.entries) |*e| {
                if (e.ok) continue;
                drawResultRow(ui, e, left, list_top + row * list_row_h - pm.scroll, cw, list_top, list_h);
                row += 1;
            }
        }
        // 音色库行（接在插件行后面，用 `[音色库]` 前缀区分）
        for (fonts) |f| {
            if (!f.ok) continue;
            drawFontRow(ui, &f, left, list_top + row * list_row_h - pm.scroll, cw, list_top, list_h);
            row += 1;
        }
        if (show_font_err) {
            for (fonts) |f| {
                if (f.ok) continue;
                drawFontRow(ui, &f, left, list_top + row * list_row_h - pm.scroll, cw, list_top, list_h);
                row += 1;
            }
        }
        if (content_h > list_h) {
            _ = ui.scrollbarV(8010, right - 5, list_top, 4, list_h, &pm.scroll, content_h, list_h);
        }
    }

    return util.inRect(ui.mouse_x, ui.mouse_y, x, y, ww, hh);
}

/// 音色库行：`[音色库] 库名 — 128 音色 · 24-bit 44.1k · 412 MB · 文件名`
fn drawFontRow(ui: *Ui, f: *const @import("soundfont_db.zig").Font, x: i32, ry: i32, w: i32, list_top: i32, list_h: i32) void {
    if (ry + list_row_h <= list_top or ry >= list_top + list_h) return; // 视口剔除
    const y = ry + 2;
    if (!f.ok) {
        ui.label("[失败]", x, y, ui.theme.danger);
        ui.labelClipped(std.fs.path.basename(f.path), x + tag_w, y, @max(20, w - tag_w), ui.theme.text_dim);
        ui.labelClipped(f.err, x + tag_w + 200, y, @max(20, w - tag_w - 208), ui.theme.text_dim);
        return;
    }
    ui.label("[音色库]", x, y, ui.theme.accent);
    ui.labelClipped(f.name, x + tag_w, y, 170, ui.theme.text);
    var info: [96]u8 = undefined;
    const depth: []const u8 = if (f.has_sm24) "24-bit" else "16-bit";
    const mb: f64 = @as(f64, @floatFromInt(f.size)) / (1024.0 * 1024.0);
    const sr_k: f32 = @as(f32, @floatFromInt(if (f.sample_rate > 0) f.sample_rate else 44100)) / 1000.0;
    const s = std.fmt.bufPrint(&info, "{d} 音色 · {s} {d:.1}k · {d:.0} MB", .{
        f.programs.len,
        depth,
        sr_k,
        mb,
    }) catch "";
    ui.labelClipped(s, x + tag_w + 176, y, 200, ui.theme.text_dim);
    ui.labelClipped(std.fs.path.basename(f.path), x + tag_w + 382, y, @max(20, w - tag_w - 390), ui.theme.text_dim);
}

/// 结果行：`[乐器] 名称 — 厂商 · 文件`（失败行：`[失败] 文件 — 错误`，暗色）
fn drawResultRow(ui: *Ui, e: *const plugin_db.Entry, x: i32, ry: i32, w: i32, list_top: i32, list_h: i32) void {
    if (ry + list_row_h <= list_top or ry >= list_top + list_h) return; // 视口剔除
    const y = ry + 2;
    if (e.ok) {
        const tag: []const u8 = if (e.roleHasInstrument() and e.roleHasEffect())
            "[乐器+效果]"
        else if (e.roleHasInstrument())
            "[乐器]"
        else if (e.roleHasEffect())
            "[效果]"
        else
            "[未知]";
        ui.label(tag, x, y, ui.theme.accent);
        ui.labelClipped(e.name, x + tag_w, y, 170, ui.theme.text);
        ui.labelClipped(e.vendor, x + tag_w + 176, y, 130, ui.theme.text_dim);
        ui.labelClipped(std.fs.path.basename(e.path), x + tag_w + 312, y, @max(20, w - tag_w - 320), ui.theme.text_dim);
    } else {
        ui.label("[失败]", x, y, ui.theme.danger);
        ui.labelClipped(std.fs.path.basename(e.path), x + tag_w, y, 200, ui.theme.text_dim);
        ui.labelClipped(e.err, x + tag_w + 206, y, @max(20, w - tag_w - 214), ui.theme.danger);
    }
}

test "view_plugins: 扫描路径显示——应用目录（`<exe>/data`）缩写为 `~/data/...`" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.deinitAll();
    const sep = std.fs.path.sep;
    const exe_dir: []const u8 = if (@import("builtin").os.tag == .windows) "C:\\Apps\\Sawdust" else "/opt/sawdust";
    var data_buf: [256]u8 = undefined;
    const data_dir = try std.fmt.bufPrint(&data_buf, "{s}{c}data", .{ exe_dir, sep });
    app.setDataRoot(data_dir);

    var out: [512]u8 = undefined;
    // ① 应用目录下的目录 → `~/data/...`
    var in_buf: [256]u8 = undefined;
    const inner = try std.fmt.bufPrint(&in_buf, "{s}{c}vst3", .{ data_dir, sep });
    var want_buf: [256]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "~{c}data{c}vst3", .{ sep, sep });
    try std.testing.expectEqualStrings(want, displayScanPath(&app, inner, &out));
    // ② 普通目录 → 原样
    try std.testing.expectEqualStrings("D:\\VST3", displayScanPath(&app, "D:\\VST3", &out));
    // ③ **同级但不同目录**（`...\Sawdust2\vst3`，前缀字符相同）→ 原样（必须是整段分量相等）
    var near_buf: [256]u8 = undefined;
    const near = try std.fmt.bufPrint(&near_buf, "{s}2{c}vst3", .{ exe_dir, sep });
    try std.testing.expectEqualStrings(near, displayScanPath(&app, near, &out));
    // ③b 而 **exe 目录下的任意子目录**（不只是 data/）都属于“应用内” → 缩写
    var sub_buf: [256]u8 = undefined;
    const sub = try std.fmt.bufPrint(&sub_buf, "{s}{c}myplug", .{ exe_dir, sep });
    var sub_want_buf: [256]u8 = undefined;
    const sub_want = try std.fmt.bufPrint(&sub_want_buf, "~{c}myplug", .{sep});
    try std.testing.expectEqualStrings(sub_want, displayScanPath(&app, sub, &out));
    // ④ 便携模式（`data_root` 是相对 `data`）→ 不缩写（不能抄写）
    app.setDataRoot("data");
    try std.testing.expectEqualStrings(inner, displayScanPath(&app, inner, &out));
}

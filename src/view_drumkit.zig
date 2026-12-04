//! 鼓组编辑器（浮动窗口）：左音高列表 + 右垫详情（`docs/drumkit.md` §7）。
//!
//! - 左：GM 35-81 全列表 **∪ 所有已映射音高**（合并升序；自定义音高也能编辑）；
//!   未映射行暗色、已映射行左缘强调条 + 右端 ●；点击选中。
//! - 右：垫名（点击就地改名；空 = GM/音名默认）+ [试听]（按住响、松开停）；
//!   层列表：来源名 / 增益（上下拖动）/ [编辑]（层窗口：减法=参数面板 /
//!   VST3=插件界面）/ [×]；
//!   底部 [＋ 添加乐器]（统一预设面板：减法/VST3，不列鼓组）。
//!
//! 数据改动全部经 App 的鼓组 API（退役/历史语义在那边统一处理）；
//! 预设文件 IO 走 `pending_preset` 在 main 帧末执行（本模块不碰 io）。

const std = @import("std");
const Ui = @import("ui.zig").Ui;
const App = @import("app.zig").App;
const PresetSaveSource = @import("app.zig").PresetSaveSource;
const model = @import("model.zig");
const util = @import("view_util.zig");
const audio = @import("audio.zig");

const win_title_h: i32 = 22;
const win_min_w: i32 = 560;
const win_min_h: i32 = 320;
const left_w: i32 = 190; // 左列表宽
const row_h: i32 = 20; // 左列表行高
const layer_row_h: i32 = 26; // 层行高
const btn_h: i32 = 24; // 底部按钮高

/// 返回 true = 鼠标被窗口消费
pub fn draw(ui: *Ui, app: *App, w: i32, h: i32) bool {
    const dw = &app.drumkit_win;
    if (!dw.open) return false;

    // 约束在屏幕内
    dw.w = std.math.clamp(dw.w, win_min_w, @max(win_min_w, w - 20));
    dw.h = std.math.clamp(dw.h, win_min_h, @max(win_min_h, h - 20));
    dw.x = std.math.clamp(dw.x, 0, @max(0, w - dw.w));
    dw.y = std.math.clamp(dw.y, 0, @max(0, h - dw.h));

    const kit = app.drumKitWindowKit() orelse {
        // 乐器被删 / 变成非鼓组 → 自动关闭（与合成器窗口同一习惯）
        if (dw.audition_pitch) |ap| app.auditionOffInst(dw.instrument, ap);
        dw.open = false;
        dw.audition_pitch = null;
        return true;
    };
    const inst_idx = dw.instrument;
    const inst = &app.instruments.items[@intCast(inst_idx)];

    const x = dw.x;
    const y = dw.y;
    const ww = dw.w;
    const hh = dw.h;
    const body_y = y + win_title_h;

    // 选中音高钳制（选择被外部改动/存档恢复后可能越界）
    if (dw.sel_pitch < 0 or dw.sel_pitch > 127) dw.sel_pitch = 36;
    const sel: u8 = @intCast(dw.sel_pitch);

    // 标题文本（动态：鼓组 — 乐器名；外壳画标题栏与文字）
    var tbuf: [96]u8 = undefined;
    const title = std.fmt.bufPrint(&tbuf, "鼓组 — {s}", .{inst.name}) catch "鼓组";
    // 标题栏右侧还有一块“层 x/y”文字（在动作条左侧）——**先算它的宽**，
    // 并入标题裁剪的保留区，标题文本就不会被它盖住（只会被提前中略）。
    var cb: [24]u8 = undefined;
    const cnt = std.fmt.bufPrint(&cb, "层 {d}/{d}", .{ kit.totalLayers(), audio.kit_max_layers }) catch "";
    const chip_reserve: i32 = @as(i32, @intFromFloat(ui.font.measure(cnt))) + 8;

    // ── 窗口外壳（共享 `util.windowChrome`；右侧动作条宽度/折叠由 `util.planChrome` 算）──
    const plan = util.planChrome(ui, dw.x, dw.y, dw.w, win_title_h, title, .{ .auto = false });
    if (util.windowChrome(ui, 7060, 7061, title, win_title_h, plan.reserve + chip_reserve, &dw.x, &dw.y, &dw.w, &dw.h, &dw.grab_dx, &dw.grab_dy, &dw.resize_w0, &dw.resize_h0, &dw.resize_mx, &dw.resize_my, true)) {
        dw.open = false;
        app.chrome_menu = null;
        if (dw.audition_pitch) |ap| {
            app.auditionOffInst(inst_idx, ap);
            dw.audition_pitch = null;
        }
        return true;
    }

    // 标题栏右侧：层数概览 + 动作条（[预设 ▾] [保存为…]，窄面板折叠成 `▾`）
    var opened_now: ?util.Rect = null; // 本帧刚点开 `▾`（菜单要跳过“点外部关闭”）
    {
        // 层数概览在动作条**左侧**（它的宽度已并入 `chip_reserve`，标题不会被盖住）
        ui.label(cnt, x + ww - plan.reserve - chip_reserve, y + 4, ui.theme.text_dim);

        var clicked: ?struct { act: util.ChromeAct, r: util.Rect } = null;
        for (plan.btns[0..plan.n]) |b| {
            const active = b.act == .preset and app.preset_browser.open;
            if (util.chromeButton(ui, b, active)) clicked = .{ .act = b.act, .r = b.r };
        }
        if (plan.arrow) |r| {
            const menu_open = if (app.chrome_menu) |cm| cm.panel == .drumkit else false;
            if (util.chromeArrowButton(ui, r, menu_open)) {
                if (menu_open) {
                    app.chrome_menu = null;
                } else {
                    app.chrome_menu = .{ .panel = .drumkit, .x = r.x, .y = r.y + r.h };
                    opened_now = r;
                }
                ui.active_id = 0; // 防误触发标题拖动
            } else if (menu_open) {
                app.chrome_menu.?.x = r.x; // 跟着面板走（菜单不掉队）
                app.chrome_menu.?.y = r.y + r.h;
            }
        }
        if (clicked) |c| {
            runChromeAction(app, inst_idx, c.act, c.r);
            ui.active_id = 0; // 防误触发标题拖动（同一位置按下）
        }
    }

    const body_h = hh - win_title_h;

    // ── 左：音高列表 ────────────────────────────────────────────
    const lx = x + 4;
    const ly = body_y + 4;
    const lh = body_h - 8;
    ui.renderer.fillRect(lx, ly, left_w, lh, ui.theme.bg);
    ui.renderer.vline(lx + left_w, ly, lh, ui.theme.panel_border);
    {
        // 行集合 = GM 范围 ∪ 已映射音高（升序；自定义音高也能在此编辑）
        var pitches: [128]i32 = undefined;
        var np: usize = 0;
        var p: i32 = 0;
        while (p < 128) : (p += 1) {
            if ((p >= 35 and p <= 81) or kit.find(@intCast(p)) != null) {
                pitches[np] = p;
                np += 1;
            }
        }
        const content_h: i32 = @intCast(np * @as(usize, @intCast(row_h)));
        const scroll_max = @max(0, content_h - lh);
        // 滚动条占位：有滚动条时行命中/绘制都让出 6px（否则点滚动条会同时选中下面的行）
        const row_w: i32 = left_w - (if (scroll_max > 0) @as(i32, 6) else 0);
        if (util.hitUI(ui, lx, ly, left_w, lh)) {
            dw.scroll = std.math.clamp(dw.scroll - util.scrollDelta(ui), 0, scroll_max);
        }
        dw.scroll = std.math.clamp(dw.scroll, 0, scroll_max);

        const saved = ui.renderer.pushClip(lx, ly, row_w, lh);
        defer ui.renderer.popClip(saved);
        for (pitches[0..np], 0..) |pp, i| {
            const ry = ly + @as(i32, @intCast(i)) * row_h - dw.scroll;
            if (ry + row_h < ly or ry > ly + lh) continue;
            const mapped = kit.isMapped(@intCast(pp)); // 有层才算已映射（空垫不亮）
            const selected = dw.sel_pitch == pp;
            const hovered = util.hitUI(ui, lx, ry, row_w, row_h);
            if (selected or hovered) {
                ui.renderer.fillRect(lx, ry, left_w, row_h, if (selected) ui.theme.item_selected else ui.theme.item_hover);
            }
            if (mapped) ui.renderer.fillRect(lx, ry, 2, row_h - 1, ui.theme.accent);
            var pb: [16]u8 = undefined;
            const pt = std.fmt.bufPrint(&pb, "{d}", .{pp}) catch "";
            ui.labelCentered(pt, lx + 8, ry, row_h, ui.theme.text_dim);
            // 注：`pnb` 必须在外层声明——放在 if 块内会让返回的切片出块即悬空
            var nb: [64]u8 = undefined;
            var pnb: [8]u8 = undefined;
            var lbl = model.drumKeyLabel(&nb, kit, pp);
            if (lbl.len == 0) lbl = model.pitchName(&pnb, pp);
            var eb: [128]u8 = undefined;
            const shown = util.middleEllipsis(ui, &eb, lbl, left_w - 52);
            if (shown.len > 0) {
                ui.labelCentered(shown, lx + 30, ry, row_h, if (mapped) ui.theme.text else ui.theme.text_dim);
            }
            if (mapped) ui.renderer.fillRect(lx + left_w - 14, ry + @divTrunc(row_h - 6, 2), 6, 6, ui.theme.accent);
            if (hovered and ui.mouse_pressed and !selected) {
                dw.sel_pitch = pp;
                dw.layer_scroll = 0;
            }
            // 注：点击整行**不再试听**（用户反馈：多数时候只是想切换到别的垫）；
            // 需要试听时用右侧“试听”按钮。
        }
        _ = ui.scrollbarV(Ui.idOf("drum_pad_list", 0), lx + left_w - 5, ly, 5, lh, &dw.scroll, content_h, lh);
    }

    // ── 右：垫详情 ──────────────────────────────────────────────
    const rx = lx + left_w + 10;
    const rw = @max(120, x + ww - 6 - rx);
    var ry2 = body_y + 8;

    const pad: ?*model.DrumPad = kit.find(sel);

    // 抬头：垫 音高 · 显示名
    {
        var hb: [96]u8 = undefined;
        var nb: [64]u8 = undefined;
        const disp = model.drumKeyLabel(&nb, kit, dw.sel_pitch);
        const head = std.fmt.bufPrint(&hb, "垫 {d} · {s}", .{ dw.sel_pitch, disp }) catch "";
        ui.label(head, rx, ry2, ui.theme.text);
        ry2 += 22;
    }

    // 名称字段 + 试听
    {
        const fld_h: i32 = 20;
        ui.label("名称", rx, ry2 + 2, ui.theme.text_dim);
        const fld_x = rx + 40;
        const fld_w: i32 = 180;
        const fld_hovered = util.hitUI(ui, fld_x, ry2, fld_w, fld_h);
        ui.renderer.fillRect(fld_x, ry2, fld_w, fld_h, ui.theme.bg);
        ui.renderer.strokeRect(fld_x, ry2, fld_w, fld_h, if (fld_hovered) ui.theme.accent else ui.theme.panel_border);
        const pad_name: []const u8 = if (pad) |pp| pp.name else "";
        if (pad_name.len > 0) {
            ui.labelClipped(pad_name, fld_x + 5, ry2 + 2, fld_w - 10, ui.theme.text);
        } else {
            ui.label("（默认：用 GM/音名）", fld_x + 5, ry2 + 2, ui.theme.key_label);
        }
        if (fld_hovered and ui.mouse_pressed) {
            // 就地改名（复用文本输入基建：支持中文 IME；空名 = 清除）
            app.beginRenameKitPad(inst_idx, sel, fld_x, ry2);
        }

        // 试听（按住响、松开/移出停）
        const ab_x = fld_x + fld_w + 10;
        const ab_w: i32 = 56;
        const held = dw.audition_pitch != null and dw.audition_pitch.? == dw.sel_pitch;
        const ab_hovered = util.hitUI(ui, ab_x, ry2, ab_w, fld_h);
        ui.renderer.fillRect(ab_x, ry2, ab_w, fld_h, if (held) ui.theme.accent else if (ab_hovered) ui.theme.item_hover else ui.theme.slider_track);
        ui.renderer.strokeRect(ab_x, ry2, ab_w, fld_h, ui.theme.panel_border);
        const at: i32 = @intFromFloat(ui.font.measure("试听"));
        ui.labelCentered("试听", ab_x + @divTrunc(ab_w - at, 2), ry2, fld_h, ui.theme.text);
        if (ab_hovered and ui.mouse_pressed) {
            // 先释旧音（换音高试听时不漏 off）
            if (dw.audition_pitch) |ap| app.auditionOffInst(inst_idx, ap);
            dw.audition_pitch = dw.sel_pitch;
            app.auditionOnInst(inst_idx, dw.sel_pitch);
        }
        // 按住期间：松开或移出按钮 → 释音（与琴键试听同一手感）
        if (dw.audition_pitch) |ap| {
            if (!ui.mouse_down or !ab_hovered) {
                app.auditionOffInst(inst_idx, ap);
                dw.audition_pitch = null;
            }
        }

        ry2 += fld_h + 14;
    }

    // 层列表
    {
        ui.label("层", rx, ry2, ui.theme.text_dim);
        ry2 += 20;

        const list_h = @max(30, body_y + body_h - 8 - btn_h - 12 - ry2);
        // 可变切片（增益拖动要写回）；空切片用 `&.{}` 强转
        const layers: []model.DrumLayer = if (pad) |pp| pp.layers.items else &.{};
        const content_lh: i32 = @intCast(layers.len * @as(usize, @intCast(layer_row_h)));
        const lscroll_max = @max(0, content_lh - list_h);
        if (util.hitUI(ui, rx, ry2, rw, list_h)) {
            dw.layer_scroll = std.math.clamp(dw.layer_scroll - util.scrollDelta(ui), 0, lscroll_max);
        }
        dw.layer_scroll = std.math.clamp(dw.layer_scroll, 0, lscroll_max);

        // 行操作延后执行（循环内删除层会让下标失效）
        var edit_req: ?usize = null;
        var del_req: ?usize = null;
        {
            const saved = ui.renderer.pushClip(rx, ry2, rw, list_h);
            defer ui.renderer.popClip(saved);
            if (layers.len == 0) {
                ui.labelClipped("（无层）用下方按钮添加；上方点「试听」暂无声", rx + 4, ry2 + 6, rw - 12, ui.theme.text_dim);
            }
            const inst_uid = app.instruments.items[@intCast(dw.instrument)].uid;
            for (layers, 0..) |*layer, li| {
                const rry = ry2 + @as(i32, @intCast(li)) * layer_row_h - dw.layer_scroll;
                if (rry + layer_row_h < ry2 or rry > ry2 + list_h) continue;
                const row_hovered = util.hitUI(ui, rx, rry, rw, layer_row_h - 2);
                if (row_hovered) ui.renderer.fillRect(rx, rry, rw, layer_row_h - 2, ui.theme.item_hover);

                // 序号 + 「插件 · 预设名」（层 = 乐器槽）
                var ib: [16]u8 = undefined;
                const it = std.fmt.bufPrint(&ib, "{d}", .{li + 1}) catch "";
                ui.labelCentered(it, rx + 4, rry, layer_row_h - 2, ui.theme.text_dim);
                // **异步导入中**：层行必须**带文件名**——否则多行都是“导入中 42%”，
                // 用户根本分不出哪一层在加载（旧文案：`采样器 · 导入中 42%`）。
                const pdisp = if (layer.kind == .vst3) layer.source_preset else presetDisplayName(layer.source_preset);
                const imp_pct: i32 = if (layer.importing)
                    @intFromFloat(100.0 * (app.kitLayerImportProgress(inst_uid, layer.uid) orelse 0.0))
                else
                    0;
                var lb: [320]u8 = undefined;
                const full = layerLabel(&lb, layer.kind.displayName(), pdisp, layer.importing, layer.load_failed, imp_pct);
                var eb: [320]u8 = undefined;
                const shown = util.middleEllipsis(ui, &eb, full, @max(40, rw - 216));
                if (shown.len > 0) {
                    const col = if (layer.load_failed)
                        ui.theme.danger
                    else if (layer.importing or pdisp.len == 0)
                        ui.theme.text_dim
                    else
                        ui.theme.text;
                    ui.labelClipped(shown, rx + 24, rry + 3, @max(40, rw - 216), col);
                }

                // **双击层行**（名称区；排除右侧增益/编辑/×）→ 打开该层乐器面板
                // ——与机架“双击乐器名”同一习惯（`[编辑]` 按钮仍保留）
                if (util.hitUI(ui, rx, rry, @max(40, rw - 192), layer_row_h - 2) and ui.mouse_double) edit_req = li;

                // 增益（上下拖动；松手时 coalesce 提交）
                const gx = rx + rw - 158;
                ui.labelCentered("增益", gx - 34, rry, layer_row_h - 2, ui.theme.text_dim);
                var pct: i32 = Ui.roundF(std.math.clamp(layer.gain, 0, 1) * 100);
                if (ui.dragNumberEx(7300 + @as(u64, li), gx, rry + 2, 54, layer_row_h - 6, &pct, 0, 100, 3, 0, fmtPercent)) {
                    layer.gain = std.math.clamp(@as(f32, @floatFromInt(pct)) / 100.0, 0, 1);
                    app.history_pending = "调整层增益"; // 松手时 coalesce
                }

                // [编辑]：转交合成器窗口编辑该层参数
                const eb_x = rx + rw - 94;
                const eb_hovered = util.hitUI(ui, eb_x, rry + 2, 46, layer_row_h - 6);
                ui.renderer.fillRect(eb_x, rry + 2, 46, layer_row_h - 6, if (eb_hovered) ui.theme.accent else ui.theme.slider_track);
                ui.renderer.strokeRect(eb_x, rry + 2, 46, layer_row_h - 6, ui.theme.panel_border);
                ui.labelCentered("编辑", eb_x, rry + 2, layer_row_h - 6, ui.theme.text);
                if (eb_hovered and ui.mouse_pressed) edit_req = li;

                // [×]：删除该层
                const db_x = rx + rw - 42;
                const db_hovered = util.hitUI(ui, db_x, rry + 2, 34, layer_row_h - 6);
                ui.renderer.fillRect(db_x, rry + 2, 34, layer_row_h - 6, if (db_hovered) ui.theme.danger else ui.theme.slider_track);
                ui.renderer.strokeRect(db_x, rry + 2, 34, layer_row_h - 6, ui.theme.panel_border);
                ui.labelCentered("×", db_x, rry + 2, layer_row_h - 6, ui.theme.text);
                if (db_hovered and ui.mouse_pressed) del_req = li;
            }
            _ = ui.scrollbarV(Ui.idOf("drum_layer_list", 0), rx + rw - 5, ry2, 5, list_h, &dw.layer_scroll, content_lh, list_h);
        }

        if (edit_req) |li| {
            // 层窗口：减法 = 参数面板；VST3 = 插件界面；采样器 = 波形窗口
            const is_sampler = if (li < layers.len) layers[li].kind == .sampler else false;
            if (is_sampler) {
                app.openWaveForLayer(inst_idx, sel, li);
            } else {
                app.synth_win.target = .{ .kit_layer_replace = .{
                    .instrument = inst_idx,
                    .pitch = sel,
                    .layer = li,
                } };
                app.synth_win.open = true;
                app.bringToFront(&app.synth_win.z);
            }
        }
        if (del_req) |li| {
            if (app.kitLayerRemove(inst_idx, sel, li)) {
                app.commitHistory("删除层");
                dw.layer_scroll = 0;
            }
        }
    }

    // ── 底部：[＋ 添加乐器] → **预设面板**（任意插件；选中即在本垫加一层）──
    {
        const by2 = body_y + body_h - 8 - btn_h;
        const bw: i32 = 140;
        const hovered = util.hitUI(ui, rx, by2, bw, btn_h);
        ui.renderer.fillRect(rx, by2, bw, btn_h, if (hovered) ui.theme.item_hover else ui.theme.slider_track);
        ui.renderer.strokeRect(rx, by2, bw, btn_h, ui.theme.panel_border);
        const tw: i32 = @intFromFloat(ui.font.measure("+ 添加乐器"));
        ui.labelCentered("+ 添加乐器", rx + @divTrunc(bw - tw, 2), by2, btn_h, ui.theme.text);
        if (hovered and ui.mouse_pressed) {
            app.openPresetBrowser(.{ .create_kit_layer = .{ .instrument = inst_idx, .pitch = sel } });
        }
    }

    // ── 底部（第二个）：[＋ 采样] → 文件对话框（wav/flac/mp3/ogg）──
    {
        const by2 = body_y + body_h - 8 - btn_h;
        const bw: i32 = 110;
        const bx = rx + 148;
        if (bx + bw < rx + rw - 8) {
            const hovered = util.hitUI(ui, bx, by2, bw, btn_h);
            ui.renderer.fillRect(bx, by2, bw, btn_h, if (hovered) ui.theme.item_hover else ui.theme.slider_track);
            ui.renderer.strokeRect(bx, by2, bw, btn_h, ui.theme.panel_border);
            const tw: i32 = @intFromFloat(ui.font.measure("+ 采样"));
            ui.labelCentered("+ 采样", bx + @divTrunc(bw - tw, 2), by2, btn_h, ui.theme.text);
            if (hovered and ui.mouse_pressed) {
                app.pending_load_sample = .{ .instrument = inst_idx, .pitch = sel, .layer = null };
            }
        }
    }

    // 折叠菜单（`▾`）——内容之后画（盖住面板正文）；`menuPanel` 会登记 overlay 矩形。
    drawChromeMenu(ui, app, plan.acts[0..plan.n], plan.arrow != null, opened_now);

    return util.inRect(ui.mouse_x, ui.mouse_y, x, y, ww, hh);
}

/// 标题栏动作的实际行为（**按钮与折叠菜单共用**）。`r` = 触发控件的矩形。
fn runChromeAction(app: *App, inst_idx: i32, act: util.ChromeAct, r: util.Rect) void {
    switch (act) {
        // 鼓组面板没有“自动化”（层级的自动化入口在合成器窗口里）
        .auto => {},
        .preset => {
            if (app.preset_browser.open) {
                app.preset_browser.open = false;
            } else {
                app.openPresetBrowser(.{ .replace = .{ .instrument = inst_idx } });
            }
        },
        .save => {
            const save_src = PresetSaveSource{ .kit = inst_idx };
            app.beginRenamePreset(r.x - 60, r.y + r.h + 2, save_src, app.presetPrefillName(save_src));
            app.preset_browser.open = false;
        },
    }
}

/// 画折叠菜单（仅当 `▾` 处于折叠态且菜单属于本面板）。
/// `opened_by` = 本帧刚点开 `▾` 时的按钮矩形——**必须**传下去，
/// 否则菜单会在打开那一帧被“点外部关闭”立刻关掉（实测 bug）。
fn drawChromeMenu(ui: *Ui, app: *App, acts: []const util.ChromeAct, collapsed: bool, opened_by: ?util.Rect) void {
    if (!collapsed) {
        // 面板变宽→又摆得下按钮了：清掉可能残留的菜单状态
        if (app.chrome_menu) |cm| {
            if (cm.panel == .drumkit) app.chrome_menu = null;
        }
        return;
    }
    const cm = if (app.chrome_menu) |*c| (if (c.panel == .drumkit) c else null) else null;
    const p = cm orelse return;
    var open = true;
    const bounds = util.Rect{ .x = 0, .y = 0, .w = ui.renderer.logicalWidth(), .h = ui.renderer.logicalHeight() };
    const picked = util.chromeMenuPanel(ui, &p.x, &p.y, &open, acts, bounds, opened_by);
    if (open) return;
    if (picked) |act| runChromeAction(app, app.drumkit_win.instrument, act, .{ .x = p.x + 40, .y = p.y, .w = 0, .h = 0 });
    app.chrome_menu = null;
}

/// 来源预设名 `分类/名字` → 显示名（取 `/` 后部分；无前缀则原样）
fn presetDisplayName(src: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, src, '/')) |i| return src[i + 1 ..];
    return src;
}

/// 层行左栏文字（纯函数；返回值指向 `buf`，长度不足 → 退化成最短形式）。
///
/// 三种状态都**带上名字**——多行同状态时用户靠名字区分：
/// - 导入中 → `加载中 42% · kick.wav`（进度在前、名字在后，不遮掉关键信息）
/// - 失败   → `采样缺失 · kick.wav`
/// - 正常   → `采样器 · kick.wav`
fn layerLabel(buf: []u8, kind: []const u8, name: []const u8, importing: bool, failed: bool, pct: i32) []const u8 {
    if (importing) {
        return if (name.len > 0)
            (std.fmt.bufPrint(buf, "加载中 {d}% · {s}", .{ pct, name }) catch "加载中…")
        else
            (std.fmt.bufPrint(buf, "加载中 {d}%", .{pct}) catch "加载中…");
    }
    if (failed) {
        return if (name.len > 0)
            (std.fmt.bufPrint(buf, "采样缺失 · {s}", .{name}) catch "采样缺失")
        else
            "采样缺失";
    }
    return if (name.len > 0)
        (std.fmt.bufPrint(buf, "{s} · {s}", .{ kind, name }) catch name)
    else
        (std.fmt.bufPrint(buf, "{s} · （默认音色）", .{kind}) catch "（默认音色）");
}

test "view_drumkit: 层行文字——**导入中也显示文件名**（回归：只有“采样器 · 导入中 42%”）" {
    var buf: [320]u8 = undefined;
    try std.testing.expectEqualStrings("加载中 42% · kick.wav", layerLabel(&buf, "采样器", "kick.wav", true, false, 42));
    // 名字未知（罕见：纯探针失败前的瞬时态）→ 至少给出进度
    try std.testing.expectEqualStrings("加载中 0%", layerLabel(&buf, "采样器", "", true, false, 0));
    try std.testing.expectEqualStrings("采样缺失 · snare.wav", layerLabel(&buf, "采样器", "snare.wav", false, true, 0));
    try std.testing.expectEqualStrings("采样器 · kick.wav", layerLabel(&buf, "采样器", "kick.wav", false, false, 0));
    try std.testing.expectEqualStrings("减法合成器 · （默认音色）", layerLabel(&buf, "减法合成器", "", false, false, 0));
    // 超长名字：仍完整占入缓冲（显示层再 `middleEllipsis`，不在这里截）
    var long: [204]u8 = @splat('a');
    @memcpy(long[200..], ".wav");
    const got = layerLabel(&buf, "采样器", &long, true, false, 100);
    try std.testing.expect(std.mem.endsWith(u8, got, ".wav"));
    try std.testing.expectEqual(@as(usize, "加载中 100% · ".len + 204), got.len);
}

/// 百分比格式（增益单元格用）
fn fmtPercent(v: i32, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d}%", .{v}) catch "";
}

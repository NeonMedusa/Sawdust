//! 鼓组编辑器**正文**（2026-12 已并入共用乐器窗 `synth_win`；窗口壳由 `view_synth` 负责）：
//! 左音高列表 + 右垫详情（`docs/drumkit.md` §7）。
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
const PadMissing = @import("app.zig").PadMissing;
const padMissingState = @import("app.zig").padMissingState;
const model = @import("model.zig");
const util = @import("view_util.zig");
const audio = @import("audio.zig");

const left_w: i32 = 190; // 左列表宽
const row_h: i32 = 20; // 左列表行高
const layer_row_h: i32 = 26; // 层行高
const btn_h: i32 = 24; // 底部按钮高

/// 鼓组编辑器**正文**（窗口外壳/标题栏/动作条由 `view_synth` 负责——2026-12 已合并）。
/// 调用方保证：`app.kitEditTarget()` 非空、`inst_idx` 就是那套鼓；`x/body_y` 是正文左上角。
pub fn drawBody(ui: *Ui, app: *App, inst_idx: i32, x: i32, body_y: i32, w: i32, h: i32) void {
    const kit = app.kitEditTarget() orelse return;
    const inst = &app.instruments.items[@intCast(inst_idx)];
    const ke = &app.kit_edit;
    const ww = w;
    const body_h = h;
    // 选中音高钳制（外部改动/存档恢复后可能越界）
    if (ke.sel_pitch < 0 or ke.sel_pitch > 127) ke.sel_pitch = 36;
    const sel: u8 = @intCast(ke.sel_pitch);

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
            ke.scroll = std.math.clamp(ke.scroll - util.scrollDelta(ui), 0, scroll_max);
        }
        ke.scroll = std.math.clamp(ke.scroll, 0, scroll_max);

        const saved = ui.renderer.pushClip(lx, ly, row_w, lh);
        defer ui.renderer.popClip(saved);
        for (pitches[0..np], 0..) |pp, i| {
            const ry = ly + @as(i32, @intCast(i)) * row_h - ke.scroll;
            if (ry + row_h < ly or ry > ly + lh) continue;
            const mapped = kit.isMapped(@intCast(pp)); // 有层才算已映射（空垫不亮）
            const selected = ke.sel_pitch == pp;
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
                // 采样缺失警告：完全缺 = 红（这个垫不会出声）；部分缺 = 黄（还有其它层在响）
                const pad_ptr: ?*const model.DrumPad = kit.find(@intCast(pp));
                const miss: PadMissing = if (pad_ptr) |pd2| padMissingState(pd2) else .none;
                const col = switch (miss) {
                    .full => ui.theme.danger,
                    .partial => ui.theme.warning,
                    .none => if (mapped) ui.theme.text else ui.theme.text_dim,
                };
                ui.labelCentered(shown, lx + 30, ry, row_h, col);
            }
            if (mapped) ui.renderer.fillRect(lx + left_w - 14, ry + @divTrunc(row_h - 6, 2), 6, 6, ui.theme.accent);
            if (hovered and ui.mouse_pressed and !selected) {
                ke.sel_pitch = pp;
                ke.layer_scroll = 0;
            }
            // 注：点击整行**不再试听**（用户反馈：多数时候只是想切换到别的垫）；
            // 需要试听时用右侧“试听”按钮。
        }
        _ = ui.scrollbarV(Ui.idOf("drum_pad_list", 0), lx + left_w - 5, ly, 5, lh, &ke.scroll, content_h, lh);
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
        const disp = model.drumKeyLabel(&nb, kit, ke.sel_pitch);
        const head = std.fmt.bufPrint(&hb, "垫 {d} · {s}", .{ ke.sel_pitch, disp }) catch "";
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
        const held = ke.audition_pitch != null and ke.audition_pitch.? == ke.sel_pitch;
        const ab_hovered = util.hitUI(ui, ab_x, ry2, ab_w, fld_h);
        ui.renderer.fillRect(ab_x, ry2, ab_w, fld_h, if (held) ui.theme.accent else if (ab_hovered) ui.theme.item_hover else ui.theme.slider_track);
        ui.renderer.strokeRect(ab_x, ry2, ab_w, fld_h, ui.theme.panel_border);
        const at: i32 = @intFromFloat(ui.font.measure("试听"));
        ui.labelCentered("试听", ab_x + @divTrunc(ab_w - at, 2), ry2, fld_h, ui.theme.text);
        if (ab_hovered and ui.mouse_pressed) {
            // 先释旧音（换音高试听时不漏 off）
            if (ke.audition_pitch) |ap| app.auditionOffInst(inst_idx, ap);
            ke.audition_pitch = ke.sel_pitch;
            app.auditionOnInst(inst_idx, ke.sel_pitch);
        }
        // 按住期间：松开或移出按钮 → 释音（与琴键试听同一手感）
        if (ke.audition_pitch) |ap| {
            if (!ui.mouse_down or !ab_hovered) {
                app.auditionOffInst(inst_idx, ap);
                ke.audition_pitch = null;
            }
        }

        ry2 += fld_h + 14;
    }

    // 层列表
    {
        // 表头：`层 48/128`（槽位用量）+ 本鼓组的**缺失提示**（居中、可点）
        var cb: [32]u8 = undefined;
        const cnt = std.fmt.bufPrint(&cb, "层 {d}/{d}", .{ kit.totalLayers(), audio.kit_max_layers }) catch "层";
        ui.label(cnt, rx, ry2, ui.theme.text_dim);
        // 表头右侧（“层”字右边整片空白）：本鼓组的**缺失采样提示**，点击开重定位面板。
        // 不用 ⚠ 之类符号（字体里没有 → 画成空心方块，已有先例）。
        const n_miss = app.kitMissingLayers(inst_idx);
        if (n_miss > 0) {
            var mb: [64]u8 = undefined;
            const msg = std.fmt.bufPrint(&mb, "{d} 个采样缺失 · 点击扫描", .{n_miss}) catch "采样缺失";
            // **居中醒目**（右对齐太靠边，容易看成表头装饰）；宽度给 4px 余量防最后字被截
            const mw: i32 = @intFromFloat(ui.font.measure(msg));
            const mx = rx + @divTrunc(rw - mw, 2);
            const hov = util.hitUI(ui, mx - 4, ry2 - 2, mw + 8, 18);
            ui.labelClipped(msg, mx, ry2, mw + 4, if (hov) ui.theme.text else ui.theme.warning);
            if (hov and ui.mouse_pressed) app.openMediaRelocate(.{ .kits = app.instruments.items[@intCast(inst_idx)].uid });
        }
        ry2 += 20;

        const list_h = @max(30, body_y + body_h - 8 - btn_h - 12 - ry2);
        // 可变切片（增益拖动要写回）；空切片用 `&.{}` 强转
        const layers: []model.DrumLayer = if (pad) |pp| pp.layers.items else &.{};
        const content_lh: i32 = @intCast(layers.len * @as(usize, @intCast(layer_row_h)));
        const lscroll_max = @max(0, content_lh - list_h);
        if (util.hitUI(ui, rx, ry2, rw, list_h)) {
            ke.layer_scroll = std.math.clamp(ke.layer_scroll - util.scrollDelta(ui), 0, lscroll_max);
        }
        ke.layer_scroll = std.math.clamp(ke.layer_scroll, 0, lscroll_max);

        // 行操作延后执行（循环内删除层会让下标失效）
        var edit_req: ?usize = null;
        var del_req: ?usize = null;
        {
            const saved = ui.renderer.pushClip(rx, ry2, rw, list_h);
            defer ui.renderer.popClip(saved);
            if (layers.len == 0) {
                ui.labelClipped("（无层）用下方按钮添加；上方点「试听」暂无声", rx + 4, ry2 + 6, rw - 12, ui.theme.text_dim);
            }
            const inst_uid = inst.uid;
            for (layers, 0..) |*layer, li| {
                const rry = ry2 + @as(i32, @intCast(li)) * layer_row_h - ke.layer_scroll;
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
                // **单击采样层行**：波形窗开着就切到这一层（同乐器面板“单击换内容”）。
                // 双击那一帧也会先走到这里（幂等：目标一样，只是再置顶一次）。
                if (util.hitUI(ui, rx, rry, @max(40, rw - 192), layer_row_h - 2) and ui.mouse_pressed and
                    app.wave_win.open and layer.kind == .sampler)
                {
                    app.openWaveForLayer(inst_idx, sel, li);
                }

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
            _ = ui.scrollbarV(Ui.idOf("drum_layer_list", 0), rx + rw - 5, ry2, 5, list_h, &ke.layer_scroll, content_lh, list_h);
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
                ke.layer_scroll = 0;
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

    // 折叠菜单、“层 x/y”概览等外壳件都在 `view_synth` 里（本函数只画正文）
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

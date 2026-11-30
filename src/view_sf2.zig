//! **SF2 乐器面板正文**（由 `view_synth` 在乐器 kind == .sf2 时调用；标题栏/动作条共用
//! 那里的一套）。布局：
//!
//! ```text
//! [音色库: <路径>] [浏览…] [重新定位…（仅失败时）]
//! [搜索音色…                                     ]
//! [加载失败/未选库 提示行（条件性）]
//! ┌ Name 三角       Patch   Bank ┐  ← 表头（点列换排序，再点升降序）
//! │ Grand Piano         0      0 │ 右：该 program 详情
//! └─────────────────────────────┘
//! 底部：音量 / 声像 / 音高 / 行程（四个旋钮；与机架旋钮同款：自动化着色 + 拖拽接管 + 右键菜单）
//! ```
//!
//! 交互约定（`docs/sf2.md`）：
//! - **一个乐器 = 一个 program**：单击列表行 = 切换（并试听一个 C4）；
//! - **搜索框**（复用自动化参数表同款）：空格分词、全命中 AND、大小写不敏感；
//!   还能直接搜 `128`、`0:40` 这种 bank/program 数字；
//! - **表头排序**（同文件夹管理器）：Name / Patch / Bank 三列，点列换排序，
//!   再点切升降序；**默认 Bank 升序**（bank0 的 0..127 接着 bank1）；
//! - **切 program 保留** 音量/声像/音高/行程；
//! - **打击乐 bank（≥128）自动切键盘列到“鼓组”**（在 `App.sf2SetProgram` 里）；
//! - 加载失败 → 红字提示 + 自动重试；「重新定位…」重新选库。

const std = @import("std");
const Ui = @import("ui.zig").Ui;
const app_mod = @import("app.zig");
const App = app_mod.App;
const util = @import("view_util.zig");
const sf2_mod = @import("sf2.zig");
const model = @import("model.zig");
const view_lane = @import("view_lane.zig");

const row_h: i32 = 16;
const header_h: i32 = 16;
const list_w_min: i32 = 150;

/// 列间距常量（表头与行**共用**，否则标签与数字对不齐）：
/// - `col_pad_r`：列右边距；`col_gap`：列间空白；`col_arrow`：箭头位（**恒预留**）
const col_pad_r: i32 = 8;
const col_gap: i32 = 12;
const col_arrow: i32 = 3 + util.menu_arrow_w;

/// 数字/标签的**右对齐基准**（= 列右边界 − 右边距 − 箭头位）
inline fn colTextRight(cx: i32, cw: i32) i32 {
    return cx + cw - col_pad_r - col_arrow;
}

/// 列宽：标签实测宽 + 右边距 + **箭头位（不论当前排不排序都预留**）
fn colWidthFor(ui: *Ui, label: []const u8) i32 {
    return @as(i32, @intFromFloat(@ceil(ui.font.measure(label)))) + col_pad_r + col_arrow;
}

/// 表头数字列（Patch / Bank）：右对齐标签 + 升/降序箭头，整格可点
fn drawSortHeaderCell(ui: *Ui, app: *App, key: sf2_mod.SortKey, label: []const u8, cx: i32, y: i32, cw: i32, cur: sf2_mod.Sort) void {
    const hov = util.hitUI(ui, cx, y, cw, header_h - 1);
    if (hov) ui.renderer.fillRect(cx, y, cw, header_h - 1, ui.theme.item_hover);
    const on = cur.key == key;
    const col = if (on) ui.theme.text else ui.theme.text_dim;
    const tw: i32 = @intFromFloat(ui.font.measure(label));
    const right = colTextRight(cx, cw);
    ui.label(label, right - tw, y + 1, col);
    if (on) util.sortArrow(ui, right + 3, y + 4, !cur.desc, ui.theme.text);
    if (hov and ui.mouse_pressed) app.sf2ClickSortHeader(key);
}

/// 面板正文（`x/y/w/h` = 面板内容区，标题栏已被 `view_synth` 画掉）
pub fn drawBody(ui: *Ui, app: *App, idx: usize, x: i32, y0: i32, ww: i32, hh: i32) void {
    if (idx >= app.instruments.items.len) return;
    // 下拉菜单 / 旋钮右键菜单展开时：正文控件本帧一律不响应（菜单在 `drawLibraryMenu` /
    // `drawKnobMenu` 里最后画，只有它们看得到真实按下——否则点菜单条目会同时选中它复盖的音色行）
    const prev_pressed = ui.mouse_pressed;
    if (app.sf2_lib_menu or app.sf2_knob_ctx != 0) ui.mouse_pressed = false;
    defer ui.mouse_pressed = prev_pressed;

    const inst = &app.instruments.items[idx];
    const x0 = x + 8;
    const w_in = @max(80, ww - 16);
    var yy = y0 + 6;

    // ── 第 1 行：库名（可点击 = 下拉菜单）+ 浏览/重定位 ──
    {
        const btn_w: i32 = 62;
        const btn_h: i32 = 18;
        const btn_x2 = x0 + w_in - btn_w;
        const btn_x1 = btn_x2 - 4 - btn_w;
        ui.label("音色库", x0, yy + 2, ui.theme.text_dim);
        const label_x = x0 + 48;
        const label_w = @max(20, btn_x1 - 6 - label_x);
        const path_txt: []const u8 = if (inst.sf2Path().len > 0) std.fs.path.basename(inst.sf2Path()) else "（未选择）";

        // 已扫描到的库数量（>0 才能下拉；只有 1 本也允许——方便确认/切回）
        var n_fonts: usize = 0;
        for (app.sf2LibFonts()) |f| {
            if (f.ok) n_fonts += 1;
        }
        // 锚矩形存给 `drawLibraryMenu`（避免两处各算一遍布局）
        app.sf2_lib_menu_anchor = .{ label_x, yy, label_w, btn_h };
        if (n_fonts > 0) {
            const h = util.hitUI(ui, label_x, yy, label_w, btn_h);
            ui.renderer.fillRect(label_x, yy, label_w, btn_h, if (h) ui.theme.item_hover else ui.theme.slider_track);
            ui.renderer.strokeRect(label_x, yy, label_w, btn_h, ui.theme.panel_border);
            // 自绘 ▾（字体缺该字形 → 用采样块画）
            util.menuArrow(ui, label_x + label_w - 11, yy + 7, ui.theme.text);
            ui.labelClipped(path_txt, label_x + 4, yy + 2, @max(10, label_w - 18), if (inst.sf2Path().len > 0) ui.theme.text else ui.theme.text_dim);
            if (h and ui.mouse_pressed) {
                app.sf2_lib_menu = true;
                app.sf2_lib_menu_just = true;
            }
        } else {
            ui.labelClipped(path_txt, label_x, yy + 2, label_w, if (inst.sf2Path().len > 0) ui.theme.text else ui.theme.text_dim);
        }

        // [浏览…]
        const h1 = util.hitUI(ui, btn_x1, yy, btn_w, btn_h);
        ui.renderer.fillRect(btn_x1, yy, btn_w, btn_h, if (h1) ui.theme.item_hover else ui.theme.slider_track);
        ui.renderer.strokeRect(btn_x1, yy, btn_w, btn_h, ui.theme.panel_border);
        ui.label("浏览…", btn_x1 + 12, yy + 2, ui.theme.text);
        if (h1 and ui.mouse_pressed) app.pending_sf2_pick = idx;

        // [重新定位…]（仅失败时）
        if (inst.load_failed) {
            const h2 = util.hitUI(ui, btn_x2, yy, btn_w, btn_h);
            ui.renderer.fillRect(btn_x2, yy, btn_w, btn_h, if (h2) ui.theme.item_hover else ui.theme.slider_track);
            ui.renderer.strokeRect(btn_x2, yy, btn_w, btn_h, ui.theme.panel_border);
            ui.label("重新定位…", btn_x2 + 4, yy + 2, ui.theme.text);
            if (h2 and ui.mouse_pressed) app.pending_sf2_pick = idx;
        }
        yy += btn_h + 4;
    }

    // ── 第 2 行：搜索框（左） + 排序三钮（右：Bank / Patch / Name） ──
    {
        // 输入框文字 → 过滤串（编辑中每帧实时同步；过滤即时生效）
        if (app.text_input.active and app.text_input.target == .sf2_search) {
            const ti = &app.text_input;
            const n = @min(ti.len, app.sf2_browser.filter_buf.len);
            @memcpy(app.sf2_browser.filter_buf[0..n], ti.buf[0..n]);
            app.sf2_browser.filter_len = n;
        }
        const sb_h: i32 = 18;
        const search_w = w_in;
        // 搜索框：文字已每帧同步（见 `beginSf2Search`）——编辑中 overlay 会盖在同位置
        const editing = app.text_input.active and app.text_input.target == .sf2_search;
        const q = app.sf2SearchQuery();
        const sh = util.hitUI(ui, x0, yy, search_w, sb_h);
        ui.renderer.fillRect(x0, yy, search_w, sb_h, if (sh) ui.theme.item_hover else ui.theme.slider_track);
        ui.renderer.strokeRect(x0, yy, search_w, sb_h, ui.theme.panel_border);
        if (!editing) {
            if (q.len > 0) {
                ui.labelClipped(q, x0 + 4, yy + 2, search_w - 8, ui.theme.text);
            } else {
                ui.label("搜索音色…（名字 / bank / program 号）", x0 + 4, yy + 2, ui.theme.text_dim);
            }
        }
        if (sh and ui.mouse_pressed) app.beginSf2Search(x0, yy, search_w);
        yy += sb_h + 4;
    }

    // ── 提示行（条件） ──
    if (inst.sf2_bank_ptr == null) {
        const msg: []const u8 = if (inst.load_failed)
            "加载失败（文件缺失 / 不是有效的 SF2 / 24-bit 暂不支持）——会自动重试"
        else if (inst.sf2Path().len == 0)
            "点「浏览…」选择一个 .sf2 音色库（一个乐器 = 一个音色）"
        else
            "正在加载…";
        ui.labelClipped(msg, x0, yy, w_in, if (inst.load_failed) ui.theme.danger else ui.theme.text_dim);
        yy += 18;
    }

    // ── 底部旋钮区（固定高度） ──
    const knob_area_h: i32 = 64;
    const list_top = yy;
    const list_h = @max(row_h + 2 * header_h, y0 + hh - 6 - knob_area_h - list_top);

    const bank = inst.sf2_bank_ptr;
    const list_w: i32 = @max(list_w_min, @divTrunc(w_in * 55, 100));

    // 列几何：名字（左）+ Patch（右对齐）+ Bank（右对齐）。
    // **按字体实测宽**算列宽（写死 32px 时 “Patch” 有 5 个字符 → 标签与 Bank 列叠在一起，实测反馈）。
    // 右侧额外留 10px 给滚动条（有滚动条时不能盖住 Bank 数字）。
    const scroll_gutter: i32 = 10;
    const patch_w = colWidthFor(ui, "Patch");
    const bank_w = colWidthFor(ui, "Bank");
    const bank_cx = x0 + list_w - scroll_gutter - bank_w;
    const patch_cx = bank_cx - col_gap - patch_w;
    const name_w = @max(20, patch_cx - (x0 + 5) - 4);
    const rows_top = list_top + header_h; // 表头固定，行在其下滚

    // ── 音色列表 ──
    {
        ui.renderer.fillRect(x0, list_top, list_w, list_h, ui.theme.bg);
        ui.renderer.strokeRect(x0, list_top, list_w, list_h, ui.theme.panel_border);
        if (bank) |b| {
            const order = app.sf2OrderIndex(b);
            const viewport_h = @max(row_h, list_h - header_h - 1);
            const content_h: i32 = @as(i32, @intCast(order.len)) * row_h;

            // 换库/换 preset 后滚到选中行（只在需要时动滚动条）
            if (inst.sf2_scroll_sel) {
                inst.sf2_scroll_sel = false;
                if (b.findProgram(inst.sf2_bank, inst.sf2_program)) |spi| {
                    for (order, 0..) |pi, oi| {
                        if (pi != spi) continue;
                        const ry: i32 = @as(i32, @intCast(oi)) * row_h;
                        if (ry < inst.sf2_list_scroll or ry + row_h > inst.sf2_list_scroll + viewport_h) {
                            inst.sf2_list_scroll = @max(0, ry - @divTrunc(viewport_h, 2) + row_h);
                        }
                        break;
                    }
                }
            }

            // ── 表头（三列；点列换排序，再点切升降序——同文件夹管理器）──
            {
                const hdr_y = list_top + 1;
                ui.renderer.fillRect(x0 + 1, hdr_y, list_w - 2, header_h - 1, ui.theme.slider_track);
                const cur = app.sf2_browser.sort;
                // 名字列（点区 = 名字列宽；标题左对齐）
                const name_cell_w = @max(20, patch_cx - (x0 + 1) - 2);
                const hn = util.hitUI(ui, x0 + 1, hdr_y, name_cell_w, header_h - 1);
                if (hn and ui.mouse_pressed) app.sf2ClickSortHeader(.name);
                ui.label("Name", x0 + 5, hdr_y + 1, if (cur.key == .name) ui.theme.text else ui.theme.text_dim);
                if (cur.key == .name) util.sortArrow(ui, x0 + 5 + @as(i32, @intFromFloat(ui.font.measure("Name"))) + 3, hdr_y + 4, !cur.desc, ui.theme.text);
                // Patch / Bank 列（数字右对齐）
                drawSortHeaderCell(ui, app, .patch, "Patch", patch_cx, hdr_y, patch_w, cur);
                drawSortHeaderCell(ui, app, .bank, "Bank", bank_cx, hdr_y, bank_w, cur);
                ui.renderer.hline(x0 + 1, list_top + header_h, list_w - 2, ui.theme.panel_border);
            }

            if (util.hitUI(ui, x0, rows_top, list_w, list_h - header_h)) {
                inst.sf2_list_scroll = std.math.clamp(inst.sf2_list_scroll - ui.wheel * row_h * 3, 0, @max(0, content_h - viewport_h));
            }
            inst.sf2_list_scroll = std.math.clamp(inst.sf2_list_scroll, 0, @max(0, content_h - viewport_h));
            const saved = ui.renderer.pushClip(x0 + 1, rows_top, list_w - 2, list_h - header_h - 1);
            defer ui.renderer.popClip(saved);
            for (order, 0..) |pi, oi| {
                if (pi >= b.programs.len) continue;
                const p = b.programs[pi];
                const ry = rows_top + @as(i32, @intCast(oi)) * row_h - inst.sf2_list_scroll;
                if (ry + row_h < rows_top or ry > list_top + list_h - 1) continue;
                const sel = p.bank == inst.sf2_bank and p.preset == inst.sf2_program;
                const hov = util.hitUI(ui, x0 + 1, ry, list_w - 7, row_h);
                if (sel) ui.renderer.fillRect(x0 + 1, ry, list_w - 2, row_h, ui.theme.accent);
                if (hov and !sel and ui.mouse_pressed) {
                    // 单击 = 切换 program（历史可撤销）+ 立刻试听 C4
                    if (app.sf2SetProgram(idx, p.bank, p.preset)) {
                        if (app.sf2_audition) |a| app.auditionOffInst(@intCast(a.inst), a.pitch);
                        app.sf2_audition = .{ .inst = idx, .pitch = 60 };
                        app.auditionOnInst(@intCast(idx), 60);
                    }
                }
                const fg = if (sel) ui.theme.bg else ui.theme.text;
                ui.labelClipped(p.name, x0 + 5, ry + 1, name_w, fg);
                var nb: [12]u8 = undefined;
                const pt = std.fmt.bufPrint(&nb, "{d}", .{p.preset}) catch "";
                ui.label(pt, colTextRight(patch_cx, patch_w) - @as(i32, @intFromFloat(ui.font.measure(pt))), ry + 1, fg);
                var bb: [12]u8 = undefined;
                const bt = std.fmt.bufPrint(&bb, "{d}", .{p.bank}) catch "";
                ui.label(bt, colTextRight(bank_cx, bank_w) - @as(i32, @intFromFloat(ui.font.measure(bt))), ry + 1, fg);
            }
            if (order.len == 0 and b.programs.len > 0) {
                ui.label("（无匹配音色）", x0 + 6, rows_top + 3, ui.theme.text_dim);
            }
            // 试听释放统一在 main（`App.sf2_audition` + 松手/切乐器/关窗）——面板不再管
            if (content_h > viewport_h) {
                _ = ui.scrollbarV(Ui.idOf("sf2_panel_list", 0), x0 + list_w - 5, rows_top, 4, viewport_h, &inst.sf2_list_scroll, content_h, viewport_h);
            }
        } else {
            ui.label("（尚未加载音色库）", x0 + 6, list_top + 4, ui.theme.text_dim);
        }
    }

    // ── 右侧：当前 program 详情 ──
    {
        const rx = x0 + list_w + 8;
        const rw = @max(20, x0 + w_in - rx);
        var ry = list_top + 2;
        if (bank) |b| {
            if (b.findProgram(inst.sf2_bank, inst.sf2_program)) |pi| {
                const p = b.programs[pi];
                ui.labelClipped(p.name, rx, ry, rw, ui.theme.text);
                ry += 16;
                var lb: [96]u8 = undefined;
                ui.labelClipped(std.fmt.bufPrint(&lb, "Bank {d} · Program {d}", .{ p.bank, p.preset }) catch "", rx, ry, rw, ui.theme.text_dim);
                ry += 14;
                // 统计：zone 数、采样总数、循环层数、键范围
                var n_frames: u64 = 0;
                var n_loop: usize = 0;
                var k_lo: u8 = 127;
                var k_hi: u8 = 0;
                var rel_max: f32 = 0;
                for (p.zones) |z| {
                    n_frames += z.end - z.start + 1;
                    if (z.modes != 0) n_loop += 1;
                    k_lo = @min(k_lo, z.key_lo);
                    k_hi = @max(k_hi, z.key_hi);
                    rel_max = @max(rel_max, z.env_release);
                }
                ui.labelClipped(std.fmt.bufPrint(&lb, "区域 {d} · 采样 {d} 帧", .{ p.zones.len, n_frames }) catch "", rx, ry, rw, ui.theme.text_dim);
                ry += 14;
                ui.labelClipped(std.fmt.bufPrint(&lb, "键 {d}–{d} · 循环区 {d}", .{ k_lo, k_hi, n_loop }) catch "", rx, ry, rw, ui.theme.text_dim);
                ry += 14;
                ui.labelClipped(std.fmt.bufPrint(&lb, "最长释放约 {d} 秒", .{@as(i32, @intFromFloat(rel_max * 100.0))}) catch "", rx, ry, rw, ui.theme.text_dim);
                ry += 14;
                if (p.bank >= 128) {
                    ui.labelClipped("打击乐 bank：键盘列已切到「鼓组」", rx, ry, rw, ui.theme.text_dim);
                    ry += 14;
                }
            }
            var nb: [64]u8 = undefined;
            const n_all = b.programs.len;
            const n_shown = app.sf2OrderIndex(b).len;
            if (n_shown == n_all) {
                ui.labelClipped(std.fmt.bufPrint(&nb, "本库共 {d} 个音色", .{n_all}) catch "", rx, ry, rw, ui.theme.text_dim);
            } else {
                ui.labelClipped(std.fmt.bufPrint(&nb, "匹配 {d} / 共 {d} 个音色", .{ n_shown, n_all }) catch "", rx, ry, rw, ui.theme.text_dim);
            }
        } else {
            ui.label("（未加载）", rx, list_top + 2, ui.theme.text_dim);
        }
    }
}

/// 底部三个旋钮：**音量 / 声像 / 音高**——与通道机架里的旋钮**同一套语义**：
/// - 显示值 = 基准 + 自动化曲线贡献（`autoValueFor`）；
/// - **绿 = 曲线在驱动**、**橙 = 本场被手动接管**（`ui.knobAutoState` + `isAutoActive/Takeover`）；
/// - 拖动 = **touch 回写**（`dragWriteback`，写回的是旋钮显示值本身，避免起手跳变）；
/// - 右键 → 恢复默认值 / 输入值… / 自动化…（菜单在 `drawKnobMenu`，面板最后画）。
/// 三者都是宿主级调节：字体内部的包络/滤波/释音完全按 SF2 规范，不提供非标准旋钮。
pub fn drawKnobs(ui: *Ui, app: *App, idx: usize, x: i32, y: i32, ww: i32) void {
    if (idx >= app.instruments.items.len) return;
    // 下拉菜单 / 旋钮右键菜单展开时：旋钮**照画但不响应**（否则点菜单条目会顺手拧到旋钮）
    const prev_pressed = ui.mouse_pressed;
    if (app.sf2_lib_menu or app.sf2_knob_ctx != 0) ui.mouse_pressed = false;
    defer ui.mouse_pressed = prev_pressed;

    const inst = &app.instruments.items[idx];
    const n: i32 = 4;
    const kw = @divTrunc(@max(80, ww - 16), n);
    const size: i32 = 30;
    const names = [_][]const u8{ "音量", "声像", "音高", "行程" };
    const step: f32 = @floatFromInt(app.playback.cursorStep(true));
    const br_max = model.bend_range_max;
    const bend_range = app.bendRangeOf(idx);
    // `Ui.idOf` 的序号要**编译期常量** → 用 `inline for` 展开（4 个旋钮，零成本）
    inline for (names, 0..) |nm, k| {
        const kx = x + 8 + @as(i32, @intCast(k)) * kw + @divTrunc(kw - size, 2);
        const ky = y + 4;
        const cid = Ui.idOf("sf2_knob", k);
        const tgt = view_lane.Target{
            .kind = switch (k) {
                0 => .inst_vol,
                1 => .inst_pan,
                2 => .pitch_bend,
                else => .inst_bend_range,
            },
            .uid = inst.uid,
        };
        const base: f32 = switch (k) {
            0 => inst.volume,
            1 => inst.pan,
            2 => inst.pitch,
            else => inst.bend_range / br_max, // 归一化基准（0..1）
        };
        // 显示值 = 基准 + 曲线贡献（拖手中 = 静态值）
        var v = app.autoValueFor(tgt, step, base);
        const active = app.isAutoActive(tgt);
        const takeover = app.isAutoTakeover(tgt);
        const tint: ?@import("render.zig").Color = if (active) ui.theme.auto_active else if (takeover) ui.theme.auto_takeover else null;
        var changed = false;
        if (k == 3) {
            // **行程**：整数步进，**满行程 = 拖 `Ui.knob_drag_px`(128) px**（与旁边三个旋钮同一灵敏度），值始终 0..127
            var semi = v * br_max;
            if (ui.knobStepped(cid, &semi, kx, ky, size, br_max, tint)) {
                v = semi / br_max;
                changed = true;
            }
        } else {
            if (ui.knobAutoState(cid, &v, kx, ky, size, active, takeover)) changed = true;
        }
        if (changed) {
            const wv = app.dragWriteback(tgt, v);
            switch (k) {
                0 => inst.volume = wv,
                1 => inst.pan = wv,
                2 => inst.pitch = wv,
                else => inst.bend_range = @round(wv * br_max),
            }
            app.history_pending = switch (k) {
                0 => "调整乐器音量",
                1 => "调整乐器声像",
                2 => "调整乐器音高",
                else => "调整弯音行程",
            };
        }
        // 右键 → 菜单（记下是哪个旋钮；菜单本体在面板最后画）
        if (util.hitUI(ui, kx, ky, size, size) and ui.mouse_right_pressed) {
            app.sf2_knob_ctx = @intCast(k + 1);
            app.sf2_knob_ctx_inst = idx;
            app.sf2_knob_ctx_x = ui.mouse_x;
            app.sf2_knob_ctx_y = ui.mouse_y;
            app.sf2_lib_menu = false; // 互斥
        }

        ui.label(nm, kx + @divTrunc(size, 2) - @as(i32, @intFromFloat(ui.font.measure(nm) / 2.0)), ky + size + 2, ui.theme.text_dim);
        var vb: [24]u8 = undefined;
        // 读数用**显示值**（曲线驱动时跟着真实值走；拖手中就是拖到的值）
        const vt: []const u8 = switch (k) {
            0 => view_lane.formatValue(.db, v, &vb),
            1 => view_lane.formatValue(.pan, v, &vb),
            2 => view_lane.formatSemitone(v, bend_range, &vb),
            else => view_lane.formatValue(.semitone_range, v, &vb),
        };
        const vw: i32 = @intFromFloat(ui.font.measure(vt));
        ui.label(vt, kx + @divTrunc(size, 2) - @divTrunc(vw, 2), ky + size + 14, ui.theme.text_dim);
    }
}

/// 旋钮右键菜单（**面板最后画**，盖在列表/旋钮之上）：恢复默认值 / 输入值… / 自动化…
/// （全项目右键菜单统一这个上下顺序，同通道机架）
pub fn drawKnobMenu(ui: *Ui, app: *App, idx: usize) void {
    if (app.sf2_knob_ctx == 0) return;
    if (idx >= app.instruments.items.len or app.sf2_knob_ctx_inst != idx) {
        app.sf2_knob_ctx = 0;
        return;
    }
    const inst = &app.instruments.items[idx];
    const which: u8 = app.sf2_knob_ctx; // 1 音量 / 2 声像 / 3 音高 / 4 行程
    const items = [_][]const u8{ "恢复默认值", "输入值…", "自动化…" };
    const mw: i32 = 140;
    var mx = app.sf2_knob_ctx_x; // 固定位置（打开时快照，不跟鼠标跑）
    var my = app.sf2_knob_ctx_y;
    var open = true;
    const bounds: util.Rect = .{ .x = 0, .y = 0, .w = ui.renderer.logicalWidth(), .h = ui.renderer.logicalHeight() };
    const clicked = util.menuPanel(ui, &mx, &my, &open, false, .{ .cursor = {} }, bounds, &items, mw, null);
    if (clicked) |k| {
        const range = app.bendRangeOf(idx);
        if (k == 0) {
            switch (which) {
                1 => if (inst.volume != 0.75) {
                    inst.volume = 0.75; // 0 dB（推子位置 0.75 = unity）
                    app.commitHistory("恢复乐器音量");
                },
                2 => if (inst.pan != 0.5) {
                    inst.pan = 0.5;
                    app.commitHistory("恢复乐器声像");
                },
                3 => if (inst.pitch != 0.5) {
                    inst.pitch = 0.5;
                    app.commitHistory("恢复乐器音高");
                },
                else => if (inst.bend_range != model.bend_range_default) {
                    inst.bend_range = model.bend_range_default;
                    app.commitHistory("恢复弯音行程");
                },
            }
        } else if (k == 1) {
            var vb: [24]u8 = undefined;
            switch (which) {
                1 => app.beginEditInstVol(idx, view_lane.formatValue(.db, inst.volume, &vb), mx + 4, my + 4, mw - 8),
                2 => app.beginEditInstPan(idx, view_lane.formatValue(.pan, inst.pan, &vb), mx + 4, my + 4, mw - 8),
                3 => app.beginEditInstPitch(idx, view_lane.formatSemitone(inst.pitch, range, &vb), mx + 4, my + 4, mw - 8),
                else => {
                    // 预填读数与表格行/合成器面板同一口径（整数不带小数，有小数才显小数）
                    app.beginEditInstBendRange(idx, view_lane.formatValue(.semitone_range, inst.bend_range / model.bend_range_max, &vb), mx + 4, my + 4, mw - 8);
                },
            }
        } else {
            const tgt = view_lane.Target{
                .kind = switch (which) {
                    1 => .inst_vol,
                    2 => .inst_pan,
                    3 => .pitch_bend,
                    else => .inst_bend_range,
                },
                .uid = inst.uid,
            };
            app.openAutoWin(tgt);
        }
        app.sf2_knob_ctx = 0;
    } else if (!open) {
        app.sf2_knob_ctx = 0; // 点外部关闭（`menuPanel` 已判定）
    }
}

/// **音色库下拉菜单**（列出所有已扫描的 `.sf2`，点一个就换库）。
/// 由 `view_synth` 在**画完正文 + 旋钮之后**调用——必须最后画（盖在列表/旋钮之上），
/// 这就是它不放在 `drawBody` 里的原因；展开期间正文与旋钮会自行忽略按下。
pub fn drawLibraryMenu(ui: *Ui, app: *App, idx: usize, x: i32, y0: i32, ww: i32, hh: i32) void {
    const just = app.sf2_lib_menu_just;
    app.sf2_lib_menu_just = false;
    if (!app.sf2_lib_menu) return;
    if (idx >= app.instruments.items.len) {
        app.sf2_lib_menu = false;
        return;
    }

    // 菜单条目 = 所有可用的库名（栈上缓冲；库一般不会超过这个数）
    var names: [128][]const u8 = undefined;
    var paths: [128][]const u8 = undefined;
    var n: usize = 0;
    for (app.sf2LibFonts()) |*f| {
        if (!f.ok) continue;
        if (n >= names.len) break;
        names[n] = if (f.name.len > 0) f.name else std.fs.path.basename(f.path);
        paths[n] = f.path;
        n += 1;
    }
    if (n == 0) {
        app.sf2_lib_menu = false;
        return;
    }

    // 宽度按最长库名实测（钳到面板内宽），高度由条目数决定
    var iw: i32 = 140;
    for (names[0..n]) |nm| iw = @max(iw, @as(i32, @intFromFloat(ui.font.measure(nm))) + 24);
    const w_in = @max(80, ww - 16);
    iw = @min(iw, @max(80, w_in));

    const a = app.sf2_lib_menu_anchor;
    var mx: i32 = a[0];
    var my: i32 = a[1];
    var open = true;
    const clicked = util.menuPanel(
        ui,
        &mx,
        &my,
        &open,
        just,
        .{ .button = .{ .x = a[0], .y = a[1], .w = a[2], .h = a[3] } },
        .{ .x = x, .y = y0, .w = ww, .h = hh },
        names[0..n],
        iw,
        null,
    );

    if (clicked) |ci| {
        if (ci < n) switchSf2Library(app, idx, paths[ci]);
    }
    if (!open) app.sf2_lib_menu = false;
}

/// 换音色库：`(bank, program)` 在新库里有就保留，否则退回新库的第一个音色
fn switchSf2Library(app: *App, idx: usize, path: []const u8) void {
    if (idx >= app.instruments.items.len) return;
    const inst = &app.instruments.items[idx];
    if (std.mem.eql(u8, inst.sf2Path(), path)) return; // 点回自己：什么都不做

    var bank = inst.sf2_bank;
    var prog = inst.sf2_program;
    if (app.sf2LibFind(path)) |f| {
        if (f.findProgram(bank, prog) == null) {
            if (f.programs.len > 0) {
                bank = f.programs[0].bank;
                prog = f.programs[0].preset;
            } else {
                bank = 0;
                prog = 0;
            }
        }
    }
    app.sf2Detach(idx); // 换库：旧引用/播放表释放（帧末会按新路径重新加载）
    inst.setSf2Path(path);
    inst.sf2_bank = bank;
    inst.sf2_program = prog;
    inst.sf2_scroll_sel = true;
    app.commitHistory("更换音色库");
    var tb: [160]u8 = undefined;
    const nm = std.fmt.bufPrint(&tb, "已切换音色库：{s}", .{std.fs.path.basename(path)}) catch "已切换音色库";
    app.setToast(nm);
}

//! 媒体重定位面板（浮窗）：列出"找不到文件"的音频样式 / 鼓组采样层。
//!
//! 设计（用户拍板）：
//! - **两个入口同一个面板**：样式栏音频页的「扫描缺失文件」→ 全部；鼓组层表头的
//!   「N 个采样缺失 · 点击扫描」→ 只看该鼓组（`filter_kit`）。
//! - **绝不静默改写**：扫描/指定都只是"建议"，按 `[应用]` 才写入，并且只提交
//!   **一条历史**（`重新定位媒体`，可撤销）。
//! - 匹配 = **五条线索的 AND 子集**（指纹 / 名称 / 尺寸 / 时长 / 后缀）：候选必须
//!   **同时满足所有勾上的条件**；默认勾「名称 + 后缀」。勾选一变就**纯查表重算**
//!   （不重扫），所以用户能当"松紧旋钮"拧：看结果 → 发现漏 → 取消勾一条 → 立刻变多。
//! - 行里永远写清**依据**（命中了哪几条）和**没命中的原因**（差在哪、该取消勾哪条）。
//!
//! 窗口外壳与其他浮窗共用 `view_util.windowChrome`（拖动/缩放/关闭）。

const std = @import("std");
const r_mod = @import("render.zig");
const view_util = @import("view_util.zig");
const Ui = @import("ui.zig").Ui;
const App = @import("app.zig").App;
const MediaFilter = @import("app.zig").MediaFilter;
const MediaRelocate = @import("app.zig").MediaRelocate;

const util = view_util;

/// 面板动作（文件对话框/选目录必须由 `main` 做——它拿着窗口句柄）
pub const Action = union(enum) {
    close,
    /// 请求选一个文件夹来扫描
    scan,
    /// 停掉正在跑的扫描（保留已扫出的表）
    stop_scan,
    /// 请求为第 i 行挑一个文件
    pick: usize,
    /// 应用所有已定位的行
    apply,
};

const title_h: i32 = 22;
const row_h: i32 = 46;
const footer_h: i32 = 30;

/// 返回 null = 本帧无事；返回的动作由 `main` 执行
pub fn draw(ui: *Ui, app: *App, scr_w: i32, scr_h: i32) ?Action {
    const mw = &app.media_win;
    if (!mw.open) return null;
    util.clampWindow(scr_w, scr_h, &mw.x, &mw.y, &mw.w, &mw.h, 520, 260);

    // **取值必须在 `windowChrome` 之前**（与调音台/机架一致）：
    // `windowChrome` 拖动时把 x/y 写成“鼠标 − 抓取偏移”的**未钳制值**，钳制靠下一帧的
    // `clampWindow`。如果先拖完再取值，内容会用未钳制坐标画，而外壳用钳制前的 px/py →
    // 窗口贴边停住后，**里面的内容还在跟着鼠标跑**（实测 bug）。
    const x = mw.x;
    const y = mw.y;
    const ww = mw.w;
    const hh = mw.h;

    var tb: [128]u8 = undefined;
    const miss = app.mediaMissing();
    const title = switch (mw.filter) {
        .styles => std.fmt.bufPrint(&tb, "媒体重定位 — {d} 个音频样式缺失", .{mw.rows.items.len}) catch "媒体重定位",
        .kits => std.fmt.bufPrint(&tb, "媒体重定位 — {d} 个采样层缺失", .{mw.rows.items.len}) catch "媒体重定位",
        .all => std.fmt.bufPrint(&tb, "媒体重定位 — {d} 个文件缺失（影响 {d} 处）", .{ miss.files, miss.style_refs + miss.layer_refs }) catch "媒体重定位",
    };

    // 外壳：点关闭 → 返回 close（调用方负责 stopMediaScan + open=false）
    // id 号段：**9930/9931**（面板本体拖动/缩放）+ 9932.. 行内按钮。
    // ⚠ 不能用 98xx：嵌入式 VST3 面板用 `9800 + slot`（最大到 9927），撞车会拖着东西一起动。
    if (util.windowChrome(ui, 9930, 9931, title, title_h, 28, &mw.x, &mw.y, &mw.w, &mw.h, &mw.grab_dx, &mw.grab_dy, &mw.resize_w0, &mw.resize_h0, &mw.resize_mx, &mw.resize_my, true)) {
        return .close;
    }
    // 置顶不在这里做：统一由 `main.raiseTopmostUnderCursor`（`ui.mouse_pressed` 闸门）在**点击**时提升
    // 光标下最上层那一个。之前这里写的是 `if (hitUI(...)) bringToFront(...)` ——
    // 那是**悬停**就置顶（鼠标扫过去面板就跳上来），与其它窗口（点击才置顶）不一致。

    var act: ?Action = null;
    const rx = x + 8;
    const rw = ww - 16;
    var yy = y + title_h + 6;

    // ── 顶部第一行：过滤 [全部][音频样式][鼓组] + [扫描文件夹…] / [停止] ──
    {
        const chips = [_]struct { f: MediaFilter, label: []const u8 }{
            .{ .f = .all, .label = "全部" },
            .{ .f = .styles, .label = "音频样式" },
            .{ .f = .{ .kits = null }, .label = "鼓组" },
        };
        var cx = rx;
        for (chips) |c| {
            const tw: i32 = @intFromFloat(ui.font.measure(c.label));
            const cw2 = tw + 18;
            if (ui.buttonSt(9950, c.label, cx, yy - 2, cw2, 20, .{ .active = app.mediaFilterIs(c.f) })) {
                app.setMediaFilter(c.f);
            }
            cx += cw2 + 4;
        }
        const bw: i32 = 120;
        const bx = rx + rw - bw;
        // 按钮左边那块空位：
        // - 还没扫过 → **黄字**提示（“这里该点”）；
        // - 扫过 → 显示扫描的文件夹路径（中段省略，保住盘符和目录尾巴）
        {
            const avail = @max(0, bx - 10 - cx);
            if (mw.scan_root.len > 0) {
                var pb: [1024]u8 = undefined;
                const shown = std.fmt.bufPrint(&pb, "已扫：{s}", .{mw.scan_root}) catch mw.scan_root;
                labelRightMiddle(ui, shown, bx - 10, yy + 1, avail, ui.theme.text_dim);
            } else {
                labelRightMiddle(ui, "尚未扫描 · 点右侧扫描 ->", bx - 10, yy + 1, avail, ui.theme.warning);
            }
        }
        if (mw.scanning) {
            if (ui.buttonText(9932, "停止", bx, yy - 2, bw, 20, true, ui.theme.warning)) act = .stop_scan;
        } else {
            if (ui.buttonText(9932, "扫描文件夹…", bx, yy - 2, bw, 20, true, null)) act = .scan;
        }
        yy += 26;
    }

    // ── 顶部第二行：**匹配条件**（5 条线索，AND 语义；勾选变了立刻重算）──
    {
        var cbx = rx;
        for (std.enums.values(MediaRelocate.Cue)) |cue| {
            const on = mw.rule.get(cue);
            const label = MediaRelocate.cueLabel(cue);
            const tw: i32 = @intFromFloat(ui.font.measure(label));
            const cbw = tw + 24;
            const box: i32 = 12;
            const hov = util.hitUI(ui, cbx, yy - 2, cbw, 18);
            ui.renderer.fillRect(cbx, yy + 1, box, box, if (on) ui.theme.accent else r_mod.rgb(98, 101, 106));
            ui.renderer.strokeRect(cbx, yy + 1, box, box, if (hov) ui.theme.accent else ui.theme.panel_border);
            ui.labelClipped(label, cbx + box + 5, yy, cbw - box - 5, if (on) ui.theme.text else ui.theme.text_dim);
            if (hov and ui.mouse_pressed) app.setMediaRule(cue, !on);
            cbx += cbw + 6;
        }
        yy += 22;

        // 提示：勾得太少 / 只勾弱线索 / 本工程存档缺字段
        var hb: [256]u8 = undefined;
        var hint: []const u8 = "";
        var hint_col = ui.theme.text_dim;
        if (mw.rule.mask() == 0) {
            hint = "至少勾一条条件，否则不会匹配（建议「名称」+「后缀」）";
            hint_col = ui.theme.danger;
        } else if (mw.rule.tooWeak()) {
            hint = "只靠「时长 / 后缀」筛不出东西：建议再勾「名称」或「尺寸」";
            hint_col = ui.theme.warning;
        } else {
            // 行侧缺字段的统计（旧存档没有尺寸/时长/指纹）
            var n_missing: usize = 0;
            for (mw.rows.items) |*r| {
                if (r.missingCues(mw.rule) != 0) n_missing += 1;
            }
            if (n_missing > 0) {
                hint = std.fmt.bufPrint(&hb, "本工程有 {d} 个文件缺勾选条件的信息（旧存档），它们会匹配不到；取消对应勾选即可", .{n_missing}) catch "";
                hint_col = ui.theme.warning;
            }
        }
        if (hint.len > 0) ui.labelClipped(hint, rx, yy, rw, hint_col);
        yy += 16;
    }

    // ── 状态行：扫描进度 / 上次扫描结果 ──
    {
        var sb: [200]u8 = undefined;
        const n_files = app.mediaFilesCount();
        const status = if (mw.scanning)
            (switch (app.mediaStage()) {
                .listing => std.fmt.bufPrint(&sb, "正在扫描目录… 已看 {d} 个文件夹 / 收 {d} 个文件", .{ app.mediaDirsCount(), n_files }) catch "正在扫描…",
                .probe => std.fmt.bufPrint(&sb, "正在读时长 {d}/{d}…", .{ app.mediaCursorCount(), n_files }) catch "正在读时长…",
                .hash => std.fmt.bufPrint(&sb, "正在算指纹 {d}/{d}…", .{ app.mediaCursorCount(), n_files }) catch "正在算指纹…",
                .idle => "扫描完成",
            })
        else if (n_files > 0)
            (if (app.mediaSkippedCount() > 0)
                (std.fmt.bufPrint(&sb, "候选 {d} 个（超出上限跳过 {d} 个）· 勾选变化不用重扫", .{ n_files, app.mediaSkippedCount() }) catch "")
            else
                (std.fmt.bufPrint(&sb, "候选 {d} 个 · 勾选变化不用重扫", .{n_files}) catch ""))
        else
            ""; // 没扫过：提示已经写在顶部黄字那行了，这里不重复
        ui.labelClipped(status, rx, yy, rw, ui.theme.text_dim);
        yy += 18;
    }

    // ── 中间：行列表（可滚；**只画当前过滤下可见的行**）──
    const list_y = yy;
    const list_h = @max(row_h, hh - (list_y - y) - footer_h - 8);
    var n_visible: usize = 0;
    var n_ready: usize = 0;
    for (mw.rows.items) |*r| {
        if (!app.mediaRowVisible(r)) continue;
        n_visible += 1;
        if (r.cand != null) n_ready += 1;
    }
    {
        const saved = ui.renderer.pushClip(rx - 2, list_y, rw + 4, list_h);
        defer ui.renderer.popClip(saved);
        const content_h: i32 = @intCast(n_visible * @as(usize, @intCast(row_h)));
        if (util.hitUI(ui, rx, list_y, rw, list_h)) {
            mw.scroll = std.math.clamp(mw.scroll - util.scrollDelta(ui), 0, @max(0, content_h - list_h));
        }
        var vis: usize = 0;
        var ry = list_y - mw.scroll;
        for (mw.rows.items, 0..) |*row, i| {
            if (!app.mediaRowVisible(row)) continue;
            const ry0 = ry;
            ry += row_h;
            const vseq = vis;
            vis += 1;
            if (ry0 + row_h < list_y or ry0 > list_y + list_h) continue;
            // 行背景（斑马纹便于读长路径）
            if (vseq % 2 == 1) ui.renderer.fillRect(rx - 2, ry0, rw + 4, row_h - 2, ui.theme.item_hover);

            // 第一行：文件名 + 引用数（未定位 → 名字也变灰：整行看着就是“还没搞定”）
            var nb: [200]u8 = undefined;
            const nm = std.fmt.bufPrint(&nb, "{s}   （样式 {d} / 层 {d}）", .{ row.name, row.style_refs, row.layer_refs }) catch row.name;
            ui.labelClipped(nm, rx, ry0 + 2, rw - 90, if (row.cand == null) ui.theme.text_dim else ui.theme.text);

            // 右上：多候选提示
            if (row.cand_n > 1) {
                var cb: [48]u8 = undefined;
                const ct = std.fmt.bufPrint(&cb, "候选 {d} 个", .{row.cand_n}) catch "";
                ui.labelClipped(ct, rx + rw - 150, ry0 + 2, 90, ui.theme.warning);
            }

            // 第二行：状态/依据（左）+ [选择…]（右）
            const pick_w: i32 = 54;
            const pick_x = rx + rw - pick_w;
            var stb: [400]u8 = undefined;
            var st_txt: []const u8 = "";
            var col: r_mod.Color = ui.theme.danger;
            switch (row.basis) {
                .manual => {
                    st_txt = std.fmt.bufPrint(&stb, "已指定 → {s}", .{row.cand orelse ""}) catch "已指定";
                    col = ui.theme.text;
                },
                .match => {
                    var hb: [96]u8 = undefined;
                    const hit_txt = cueText(&hb, row.hit);
                    st_txt = std.fmt.bufPrint(&stb, "{s} → {s}", .{ hit_txt, row.cand orelse "" }) catch hit_txt;
                    col = switch (MediaRelocate.matchStrength(row.hit)) {
                        .strong => ui.theme.text,
                        .medium => ui.theme.warning,
                        .weak => ui.theme.danger,
                    };
                },
                .none => {
                    st_txt = std.fmt.bufPrint(&stb, "未定位 → {s}", .{row.old_path}) catch "未定位";
                    col = ui.theme.danger;
                },
            }
            ui.labelMiddle(st_txt, rx + 8, ry0 + 17, rw - pick_w - 16, col);

            // 第三行：未定位 → 差在哪（红/黄）；已定位 → 静默
            if (row.basis == .none) {
                const m = row.miss orelse (if (app.mediaFilesCount() == 0) "还没扫描文件夹（或逐行手动指定）" else "没有符合当前条件的候选");
                const mcol = if (app.mediaFilesCount() == 0) ui.theme.text_dim else ui.theme.warning;
                ui.labelMiddle(m, rx + 8, ry0 + 30, rw - pick_w - 16, mcol);
            }

            // 行内按钮的 id 目前不参与身份（`buttonText` 预留）；统一用 9933，
            // 不用 `9933 + i`——行数能到几百，会把号段拖进别人的地盘
            if (ui.buttonText(9933, "选择…", pick_x, ry0 + 8, pick_w, row_h - 16, true, null)) act = .{ .pick = i };
        }
        if (n_visible == 0) {
            util.labelCenteredIn(ui, if (mw.rows.items.len == 0) "没有缺失的音频文件" else "当前过滤下没有缺失文件", rx, list_y, rw, list_h, ui.theme.text_dim);
        }
    }

    // ── 底部：应用 / 关闭 ──
    {
        const by = y + hh - footer_h + 2;
        var ab: [96]u8 = undefined;
        const apply_txt = if (n_ready > 0)
            (std.fmt.bufPrint(&ab, "应用（{d} 项）", .{n_ready}) catch "应用")
        else
            "应用";
        const aw: i32 = 110;
        const ax = rx + rw - aw - 74;
        if (ui.buttonText(9934, apply_txt, ax, by, aw, footer_h - 8, n_ready > 0, if (n_ready == 0) ui.theme.text_dim else null)) act = .apply;

        const cw: i32 = 70;
        const cx = rx + rw - cw;
        if (ui.buttonText(9935, "关闭", cx, by, cw, footer_h - 8, true, null)) act = .close;
    }
    return act;
}

/// 右对齐的**中段省略**文本（顶部“已扫：<路径>”/黄字提示用）
fn labelRightMiddle(ui: *Ui, text: []const u8, right: i32, y: i32, max_w: i32, color: r_mod.Color) void {
    if (max_w <= 0) return;
    var buf: [1024]u8 = undefined;
    const shown = ui.ellipsisMiddle(text, max_w, &buf);
    if (shown.len == 0) return;
    const w: i32 = @intFromFloat(ui.font.measure(shown));
    ui.font.draw(ui.renderer, shown, @floatFromInt(right - w), @floatFromInt(y + @as(i32, @intFromFloat(ui.font.ascentL()))), color);
}

/// 命中位集 → `同名·同后缀·同尺寸`（面板文案）
fn cueText(buf: []u8, bits: u8) []const u8 {
    var n: usize = 0;
    for (std.enums.values(MediaRelocate.Cue)) |cue| {
        if (bits & MediaRelocate.cueBit(cue) == 0) continue;
        const sep: []const u8 = if (n == 0) "" else "·";
        const p = std.fmt.bufPrint(buf[n..], "{s}{s}", .{ sep, cueLabelForText(cue) }) catch break;
        n += p.len;
    }
    return buf[0..n];
}

fn cueLabelForText(cue: MediaRelocate.Cue) []const u8 {
    return switch (cue) {
        .fp => "指纹一致",
        .name => "同名",
        .size => "同尺寸",
        .dur => "同时长",
        .ext => "同后缀",
    };
}

test "view_missing: 名称键忽略大小写与扩展名（媒体重定位比较的就是它）" {
    const app_mod = @import("app.zig");
    const a = std.testing.allocator;
    const Case = struct {
        raw: []const u8,
        key: []const u8,
        ext: []const u8,
    };
    for ([_]Case{
        .{ .raw = "Kick.WAV", .key = "kick", .ext = "wav" },
        .{ .raw = "HI-HAT.flac", .key = "hi-hat", .ext = "flac" },
        .{ .raw = "a.b.flac", .key = "a.b", .ext = "flac" }, // 只去最后一个点
        .{ .raw = "noext", .key = "noext", .ext = "" },
        .{ .raw = ".hidden", .key = ".hidden", .ext = "" }, // 开头的点不算后缀
        .{ .raw = "trailing.", .key = "trailing", .ext = "" },
    }) |c| {
        const k = app_mod.lowerBaseName(a, c.raw) orelse return error.OutOfMemory;
        defer a.free(k.buf);
        try std.testing.expectEqualStrings(c.key, k.buf[0..k.key_len]);
        const ext = if (k.key_len >= k.buf.len) "" else k.buf[k.key_len + 1 ..];
        try std.testing.expectEqualStrings(c.ext, ext);
    }
}

test "view_missing: 线索文案与可信度分级" {
    const B = MediaRelocate;
    var nb: [96]u8 = undefined;
    try std.testing.expectEqualStrings("同名·同后缀", cueText(&nb, B.cueBit(.name) | B.cueBit(.ext))); // 强：带指纹 / 名称 + ≥2 条
    try std.testing.expectEqual(B.Strength.strong, B.matchStrength(B.cueBit(.fp)));
    try std.testing.expectEqual(B.Strength.strong, B.matchStrength(B.cueBit(.name) | B.cueBit(.size) | B.cueBit(.dur)));
    // 中：名称 + 1 条；尺寸 + 1 条
    try std.testing.expectEqual(B.Strength.medium, B.matchStrength(B.cueBit(.name) | B.cueBit(.ext)));
    try std.testing.expectEqual(B.Strength.medium, B.matchStrength(B.cueBit(.size) | B.cueBit(.dur)));
    // 弱：单条 / 只靠弱线索
    try std.testing.expectEqual(B.Strength.weak, B.matchStrength(B.cueBit(.name)));
    try std.testing.expectEqual(B.Strength.weak, B.matchStrength(B.cueBit(.dur) | B.cueBit(.ext)));
}

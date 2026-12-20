//! 视图共享工具：命中检测、滚轮增量、常量。
//!
//! 这些是所有视图（播放列表/钢琴卷帘/机架/面板）都要用的东西，
//! 单独成模块避免视图之间互相 import。

const std = @import("std");
const Ui = @import("ui.zig").Ui;
const Theme = @import("ui.zig").Theme;
const r_mod = @import("render.zig");
pub const Rect = @import("ui.zig").Rect;
const model = @import("model.zig");
const App = @import("app.zig").App;
const vst_host = (if (@import("builtin").os.tag == .linux and @import("builtin").abi.isAndroid()) @import("vst_stub.zig") else @import("vst_host.zig"));

// ── 布局常量 ──
pub const toolbar_h: i32 = 40; // 顶部工具栏高度
pub const status_h: i32 = 26; // 底部状态栏高度
pub const splitter_w: i32 = 4; // 分隔条宽度（视觉厚度；命中区另外外扩，见 ui.splitter_pad）
pub const min_pane_w: i32 = 100; // 每栏最小宽度
pub const title_h: i32 = 24; // 面板标题栏高度

/// **浮动窗口钳制**（通道机架 / 混音台 / 帮助 / 自动化 四处共用）：
/// 尺寸夹到 `[min, 屏幕-20]`，位置夹到屏幕内 —— 每帧调一次，主窗口缩小后自动归位。
pub fn clampWindow(scr_w: i32, scr_h: i32, x: *i32, y: *i32, w: *i32, h: *i32, min_w: i32, min_h: i32) void {
    w.* = std.math.clamp(w.*, min_w, @max(min_w, scr_w - 20));
    h.* = std.math.clamp(h.*, min_h, @max(min_h, scr_h - 20));
    x.* = std.math.clamp(x.*, 0, @max(0, scr_w - w.*));
    y.* = std.math.clamp(y.*, 0, @max(0, scr_h - h.*));
}

/// 浮动窗口标题栏的**关闭按钮**（全项目统一）：右缘 22px 处、`20 × (标题高−4)`、
/// 悬停变红（`danger`），字形用 `×`（U+00D7）——不是 ASCII  `x`。
/// 返回 true = 本帧被点击（**调用方负责关闭窗口**，因为各窗口的收尾动作不同）。
/// 坐标参数是**窗口矩形 + 标题栏高**（各窗口标题高不同：`util.title_h` / `win_title_h` / `rack_title_h`）。
/// **插件 UI 开关按钮**（Linux「独立顶层窗口」模式）：乐器面板 / 效果器面板**共用**。
/// 返回占用的高度（0 = 不画：插件无界面 / 编辑器未创建）。
/// 开关状态就是 `app.vst_editor_owner`（用户用插件窗口自己的 × 关掉时，main 每帧会把
/// owner 清空 → 按钮文字自然同步）。
/// **Linux 上这是开独立窗口的唯一入口**（双击乐器/切目标不再自动弹窗）；
/// `(160,120)` 只是**首次打开**的默认落点，之后沿用用户摆的位置（`Plugin.win_x/win_y`）。
pub fn pluginUiToggle(ui: *Ui, app: *App, pl: *vst_host.Plugin, id: u64, x: i32, y: i32, w: i32) i32 {
    if (pl.view == null or pl.editor_no_ui) return 0;
    const is_open = app.vst_editor_owner == pl;
    const label: []const u8 = if (is_open) "关闭插件 UI（独立窗口）" else "打开插件 UI（独立窗口）";
    if (ui.button(id, label, x, y, w, 24)) {
        if (is_open) {
            pl.hideEditor(); // 软关闭：只隐藏（view 留着，重开秒显）
            app.vst_editor_owner = null;
        } else {
            pl.showEditorAt(160, 120); // 只对“没摆过的窗口”生效，见 `Plugin.showEditorAt`
            app.vst_editor_owner = pl;
        }
    }
    return 30;
}

pub fn titleCloseButton(ui: *Ui, x: i32, y: i32, w: i32, title_h_: i32) bool {
    const bw: i32 = 20;
    const bh: i32 = title_h_ - 4;
    const bx: i32 = x + w - 22;
    const by: i32 = y + 2;
    const hovered = hitUI(ui, bx, by, bw, bh);
    ui.renderer.fillRect(bx, by, bw, bh, if (hovered) ui.theme.danger else ui.theme.panel);
    const tw: i32 = @intFromFloat(ui.font.measure("×"));
    ui.labelCentered("×", bx + @divTrunc(bw - tw, 2), by, bh, ui.theme.text);
    return hovered and ui.mouse_pressed;
}

/// 浮动窗口**外壳**（阴影 + 背景 + 边框 + 标题栏 + 关闭按钮 + 标题拖动 +
/// 右下角缩放柄）：机架/混音台/合成器/鼓组/效果器/帮助/设置/波形/插件/自动化
/// 等浮动窗口共用——以前各写一份（~50 行 × 10 处），拖动/关帧序各踩一遍坑。
///
/// **调用方状态约定**（传指针进来；各窗口字段名保持一致，不改布局）：
/// `x/y/w/h` 窗口矩形 + `grab_dx/grab_dy` 拖动抓取偏移 +
/// `resize_w0/resize_h0/resize_mx/resize_my` 缩放起点快照（按下时存，全程用它换算——
/// 见 `docs/pitfalls.md`《拖动换算必须用按下时快照》）。
///
/// - `drag_id` / `grip_id`：拖动与缩放的 active_id——**两者都显式传**（不搞
///   `id+1` 约定：设置窗的缩放柄就是 9541 而 9521 被 toggle2 占着，隐式约定必撞）。
///   **必须查 `ui.zig` 的号段表取本窗口专属段**——撞车 = 串窗口（历史事故多发区）；
/// - `title_right_pad`：标题**文本**的右侧保留宽度（关闭键 + 标题栏内的控件；
///   只影响文本裁剪，**不再影响拖动命中**）；
/// - `resizable`：false = 不画缩放柄、不响应缩放（拖动照常；w/h 指针仍要传，占位即可）；
/// - 返回 `true` = **点了关闭**——调用方做自己的清理（关菜单/停预览…）、置
///   `open = false` 并从 draw 返回；本函数不做任何清理（各窗口的收尾语义不同）。
///
/// 位置钳制（`clampWindow`）由调用方在**帧首**做（缩放/拖动写回的极值由它兜底）。
pub fn windowChrome(
    ui: *Ui,
    drag_id: u64,
    grip_id: u64,
    title: []const u8,
    title_h_: i32,
    title_right_pad: i32,
    x: *i32,
    y: *i32,
    w: *i32,
    h: *i32,
    grab_dx: *i32,
    grab_dy: *i32,
    resize_w0: *i32,
    resize_h0: *i32,
    resize_mx: *i32,
    resize_my: *i32,
    resizable: bool,
) bool {
    const px = x.*;
    const py = y.*;
    const pw = w.*;
    const ph = h.*;
    // 阴影 + 背景 + 边框（亮蓝描边，全项目统一）
    ui.renderer.fillRect(px + 3, py + 3, pw, ph, r_mod.rgb(10, 11, 13));
    ui.renderer.fillRect(px, py, pw, ph, ui.theme.panel);
    ui.renderer.strokeRect(px, py, pw, ph, ui.theme.accent);
    // 标题栏
    ui.renderer.fillRect(px + 1, py + 1, pw - 2, title_h_ - 1, ui.theme.toolbar);
    // 标题用**中段省略**（`labelMiddle`）：动态标题（乐器/参数名）超长时保留两头，
    // 不会溢出到右侧按钮区（原各窗口用裸 `label`，长名会压到关闭按钮上）
    ui.labelMiddle(title, px + 8, py + 4, @max(0, pw - 8 - title_right_pad), ui.theme.text);
    // 关闭按钮（右上角 ×；全项目统一件）
    if (titleCloseButton(ui, px, py, pw, title_h_)) return true;
    // 标题拖动（存抓取偏移，避免拿起来就跳）
    // 命中区 = **整条标题栏减去关闭键**（`drag_pad`），而**不是** `title_right_pad`：
    // 后者是给标题文本留的宽度；右侧的按钮/▾ 按下时自己会 `ui.active_id = 0` 取消拖动
    // （各面板都这么写），所以不需要把它们排他。
    // 历史坑：按 `title_right_pad`(=160/216) 排他 → 按钮放不下时那段就变成
    // “既没按钮也不能拖”的**死区**（实测：窄插件面板的标题栏右半截拖不动）。
    const drag_pad: i32 = 26; // ✕（20 + 右边距 2）+ 4px 间隙
    if (hitUI(ui, px, py, @max(0, pw - drag_pad), title_h_) and ui.mouse_pressed) {
        ui.active_id = drag_id;
        grab_dx.* = ui.mouse_x - px;
        grab_dy.* = ui.mouse_y - py;
    }
    if (ui.active_id == drag_id) {
        if (!ui.mouse_down) {
            ui.active_id = 0;
        } else {
            x.* = ui.mouse_x - grab_dx.*;
            y.* = ui.mouse_y - grab_dy.*;
        }
    }
    // 右下角缩放柄（三角形区；快照式换算）
    if (resizable) {
        const grip = 14;
        const grip_hovered = hitUI(ui, px + pw - grip, py + ph - grip, grip, grip);
        if (grip_hovered) ui.cursor = .resize_h;
        if (grip_hovered and ui.mouse_pressed) {
            ui.active_id = grip_id;
            resize_w0.* = pw;
            resize_h0.* = ph;
            resize_mx.* = ui.mouse_x;
            resize_my.* = ui.mouse_y;
        }
        if (ui.active_id == grip_id) {
            if (!ui.mouse_down) {
                ui.active_id = 0;
            } else {
                w.* = resize_w0.* + (ui.mouse_x - resize_mx.*);
                h.* = resize_h0.* + (ui.mouse_y - resize_my.*);
            }
        }
        ui.renderer.line(px + pw - 10, py + ph - 2, px + pw - 2, py + ph - 10, ui.theme.panel_border);
        ui.renderer.line(px + pw - 6, py + ph - 2, px + pw - 2, py + ph - 6, ui.theme.panel_border);
    }
    return false;
}

// ── 面板标题栏右侧的**动作条**（乐器 / 效果 / 鼓组三个面板共用）──
//
// 三个面板原本各自写死一套“按钮宽度 + 右侧保留宽度 + 放不下就不画”的阈值
// （`58/62` + `160/216/170` + `x+180/200/150`），**三份数字全部漂移**，而且那个阈值
// 苛刻得多（乐器面板要 `ww > 398` 才画按钮，实际只需要 ~190），窄面板（如 SFLT ≈130px）
// 就完全不画 → 用户既看不到入口、右侧 160px 还成了“既没按钮也不能拖”的死区。
//
// 现在的规矩（唯一实现）：
//  1. 宽度**字体实测**（标签宽 + 内边距 + 间隙），不再写死；
//  2. 放得下三个 → 逐个按（从左到右 `自动化 / 预设 / 保存为…`）；
//     放不下 → **只留一个 `▾`**（紧贴 ✕ 左边），点开同一组动作的菜单；
//  3. **`▾` 永远显示**，宁可盖掉左边的标题文本（标题本来就会中略）。

/// 标题栏动作（顺序 = 从左到右；也是折叠菜单的项序）
pub const ChromeAct = enum { auto, preset, save };

/// 哪些动作可用（乐器：全开；鼓组：无 auto；内置效果器：无 auto）
pub const ChromeEnable = struct { auto: bool = false, preset: bool = true, save: bool = true };

/// 一个动作按钮的矩形
pub const ChromeBtn = struct { act: ChromeAct, r: Rect };

/// 动作条布局（**由 `planChrome` 算，不要自己写坐标**）
pub const ChromePlan = struct {
    /// 展开时的按钮（按 `ChromeAct` 声明顺序，仅含启用的）
    btns: [3]ChromeBtn = undefined,
    n: usize = 0,
    /// 折叠时的 `▾`（展开 = null）
    arrow: ?Rect = null,
    /// 标题文本右侧要保留的宽度（传给 `windowChrome` 的 `title_right_pad`）
    reserve: i32 = chrome_close_area,
    /// 折叠态下菜单的项（与 `btns` 无关；按 `ChromeAct` 顺序，仅含启用的）
    acts: [3]ChromeAct = undefined,
};

const chrome_gap: i32 = 6;
const chrome_btn_h: i32 = 6; // 上下留白（按钮高 = 标题栏高 - 此值）
const chrome_arrow_w: i32 = 24;
const chrome_close_area: i32 = 26; // ✕（20 + 右边距 2）+ 4px 间隙
/// 标题文本至少想留多少（再挤下去就只剩“拖动把手”了）：折叠判据用
const chrome_title_min: i32 = 40;

/// 单个动作按钮的宽度（字体实测）：标签 + 内边距（`预设` 还要加自绘下拉箭头）
fn chromeBtnWidth(ui: *Ui, act: ChromeAct) i32 {
    return switch (act) {
        .auto => @as(i32, @intFromFloat(@ceil(ui.font.measure("自动化")))) + 22,
        .preset => @as(i32, @intFromFloat(@ceil(ui.font.measure("预设")))) + 4 + menu_arrow_w + 16,
        .save => @as(i32, @intFromFloat(@ceil(ui.font.measure("保存为…")))) + 15,
    };
}

/// 动作条布局（**唯一**决定“三个按钮还是 ▾”的地方）：只负责测量，几何全交给 `planChromeGeom`。
pub fn planChrome(ui: *Ui, x: i32, y: i32, ww: i32, ttl_h: i32, title: []const u8, en: ChromeEnable) ChromePlan {
    const widths = ChromeWidths{
        .auto = if (en.auto) chromeBtnWidth(ui, .auto) else null,
        .preset = if (en.preset) chromeBtnWidth(ui, .preset) else null,
        .save = if (en.save) chromeBtnWidth(ui, .save) else null,
    };
    return planChromeGeom(x, y, ww, ttl_h, @intFromFloat(@ceil(ui.font.measure(title))), widths);
}

/// 各动作按钮的实测宽（null = 该动作不启用）
pub const ChromeWidths = struct { auto: ?i32 = null, preset: ?i32 = null, save: ?i32 = null };

/// **纯几何**（无字体依赖 → 可单测）：`ww ≥ 关闭区 + 按钮条 + 标题想占的宽`
/// 就展开成三个按钮，否则折叠成一个 `▾`。“标题想占的宽”封顶为 `chrome_title_min`
/// （标题可以让位给按钮，但至少给它 40px 的余地：那也是**可拖动把手**的最小宽度）。
pub fn planChromeGeom(x: i32, y: i32, ww: i32, ttl_h: i32, title_w: i32, widths: ChromeWidths) ChromePlan {
    var plan = ChromePlan{};
    const bh = ttl_h - chrome_btn_h;
    const by = y + 3;

    // 1) 收集启用的动作 + 总宽
    var strip: i32 = 0;
    for ([_]ChromeAct{ .auto, .preset, .save }) |act| {
        const w = switch (act) {
            .auto => widths.auto,
            .preset => widths.preset,
            .save => widths.save,
        } orelse continue;
        plan.acts[plan.n] = act;
        plan.n += 1;
        strip += w;
    }
    if (plan.n > 1) strip += chrome_gap * @as(i32, @intCast(plan.n - 1));

    // 2) 放得下吗？
    const title_need = @min(title_w + 16, chrome_title_min);
    const fits = plan.n > 0 and ww >= chrome_close_area + strip + title_need;

    if (fits) {
        // 3a) 展开：从右往左排（右对齐，不依赖前面几张按钮的累计宽）
        var rx = x + ww - chrome_close_area;
        var i: usize = plan.n;
        while (i > 0) {
            i -= 1;
            const w = switch (plan.acts[i]) {
                .auto => widths.auto.?,
                .preset => widths.preset.?,
                .save => widths.save.?,
            };
            rx -= w;
            plan.btns[i] = .{ .act = plan.acts[i], .r = .{ .x = rx, .y = by, .w = w, .h = bh } };
            rx -= chrome_gap;
        }
        plan.reserve = x + ww - plan.btns[0].r.x;
    } else if (plan.n > 0) {
        // 3b) 折叠：▾ 紧贴 ✕ 左侧，**永远画**（宁可盖住标题）
        plan.arrow = .{ .x = x + ww - chrome_close_area - chrome_arrow_w, .y = by, .w = chrome_arrow_w, .h = bh };
        plan.reserve = chrome_close_area + chrome_arrow_w + 2;
    }
    return plan;
}

test "view_util: 面板标题栏动作条——宽了摆三个按钮，窄了折叠成 ▾" {
    // 模拟字体实测得到的宽度（≈ 现状：自动化 58 / 预设 58 / 保存为 62）
    const ws = ChromeWidths{ .auto = 58, .preset = 58, .save = 62 };
    const strip = 58 + 58 + 62 + 6 * 2; // 间隙 6 × 2
    // 刚好放得下（关闭区 26 + 按钮条 + 标题 40）；标题很长也不会多要（封顶 40）
    const just = chrome_close_area + strip + chrome_title_min;
    {
        const p = planChromeGeom(10, 10, just, 22, 400, ws);
        try std.testing.expectEqual(@as(usize, 3), p.n);
        try std.testing.expect(p.arrow == null);
        try std.testing.expectEqual(chrome_close_area + strip, p.reserve);
        // 右对齐：最后一个按钮的右缘紧贴关闭区
        try std.testing.expectEqual(@as(i32, 10 + just - chrome_close_area), p.btns[2].r.x + p.btns[2].r.w);
        // 从左到右 = auto / preset / save，互不重叠（留着 gap）
        try std.testing.expectEqual(@as(i32, 6), p.btns[1].r.x - (p.btns[0].r.x + p.btns[0].r.w));
        try std.testing.expectEqual(ChromeAct.auto, p.btns[0].act);
        try std.testing.expectEqual(ChromeAct.save, p.btns[2].act);
    }
    // 差 1px → 折叠；`▾` 紧贴关闭区左侧，reserve 变小
    {
        const p = planChromeGeom(10, 10, just - 1, 22, 400, ws);
        try std.testing.expectEqual(@as(usize, 3), p.n); // 动作清单仍在（菜单要用）
        try std.testing.expect(p.arrow != null);
        try std.testing.expectEqual(@as(i32, 10 + just - 1 - chrome_close_area - chrome_arrow_w), p.arrow.?.x);
        try std.testing.expectEqual(chrome_close_area + chrome_arrow_w + 2, p.reserve);
    }
    // 标题很短（“FX”→ 16+16=32 < 40）→ 门槛降低 8px：标题宽也算进去，但不超封顶
    {
        const need_short = chrome_close_area + strip + 32;
        try std.testing.expect(planChromeGeom(0, 0, need_short, 22, 16, ws).arrow == null);
        try std.testing.expect(planChromeGeom(0, 0, need_short - 1, 22, 16, ws).arrow != null);
    }
    // 只启用两个动作（鼓组：无自动化）→ 需要的宽度变小
    {
        const two = ChromeWidths{ .preset = 58, .save = 62 };
        const need2 = chrome_close_area + 58 + 62 + 6 + chrome_title_min;
        const p = planChromeGeom(0, 0, need2, 22, 100, two);
        try std.testing.expectEqual(@as(usize, 2), p.n);
        try std.testing.expect(p.arrow == null);
        try std.testing.expect(need2 < just); // 确实比三个按钮省地方
        try std.testing.expect(planChromeGeom(0, 0, need2 - 1, 22, 100, two).arrow != null);
    }
    // 全部禁用（空效果槽）→ 两者都不画，只给关闭键留位
    {
        const p = planChromeGeom(0, 0, 500, 22, 100, .{});
        try std.testing.expectEqual(@as(usize, 0), p.n);
        try std.testing.expect(p.arrow == null);
        try std.testing.expectEqual(chrome_close_area, p.reserve);
    }
}

/// 画一个动作按钮（统一样式：`预设` 带自绘下拉箭头）。返回 true = 本帧被点击。
/// `active` = 强制高亮（预设面板已打开 / 菜单展开）。
pub fn chromeButton(ui: *Ui, b: ChromeBtn, active: bool) bool {
    const hov = hitUI(ui, b.r.x, b.r.y, b.r.w, b.r.h);
    ui.renderer.fillRect(b.r.x, b.r.y, b.r.w, b.r.h, if (active) ui.theme.accent else if (hov) ui.theme.item_hover else ui.theme.slider_track);
    ui.renderer.strokeRect(b.r.x, b.r.y, b.r.w, b.r.h, ui.theme.panel_border);
    switch (b.act) {
        .auto => ui.label("自动化", b.r.x + 5, b.r.y + 2, ui.theme.text),
        .save => ui.label("保存为…", b.r.x + 4, b.r.y + 2, ui.theme.text),
        .preset => {
            // “预设” + 自绘下拉箭头（字体缺 `▾`；居中成组）
            const tw: i32 = @intFromFloat(ui.font.measure("预设"));
            const gap: i32 = 4;
            const total = tw + gap + menu_arrow_w;
            const tx = b.r.x + @divTrunc(b.r.w - total, 2);
            ui.label("预设", tx, b.r.y + 2, ui.theme.text);
            menuArrow(ui, tx + tw + gap, b.r.y + @divTrunc(b.r.h - menu_arrow_h, 2), ui.theme.text);
        },
    }
    return hov and ui.mouse_pressed;
}

/// 画折叠态的 `▾` 按钮（只有一个三角）。返回 true = 本帧被点击。
pub fn chromeArrowButton(ui: *Ui, r: Rect, active: bool) bool {
    const hov = hitUI(ui, r.x, r.y, r.w, r.h);
    ui.renderer.fillRect(r.x, r.y, r.w, r.h, if (active) ui.theme.accent else if (hov) ui.theme.item_hover else ui.theme.slider_track);
    ui.renderer.strokeRect(r.x, r.y, r.w, r.h, ui.theme.panel_border);
    menuArrow(
        ui,
        r.x + @divTrunc(r.w - menu_arrow_w, 2),
        r.y + @divTrunc(r.h - menu_arrow_h, 2),
        ui.theme.text,
    );
    return hov and ui.mouse_pressed;
}

/// 折叠菜单里的项名（与按钮同文案；菜单宽度按最长一项实测）
pub fn chromeActionLabel(act: ChromeAct) []const u8 {
    return switch (act) {
        .auto => "自动化",
        .preset => "预设…",
        .save => "保存为…",
    };
}

/// 折叠菜单（`▾` 展开的那组动作）——返回被选中的动作（null = 未选）。
/// 宽度按项名**实测**。
/// - `opened_by` != null：**刚打开的那一帧**（传 `▾` 的矩形）→ 用 `.button` 锚定位到它下方，
///   并把 `just_opened = true` 传下去。
///   ⚠️ **必须这么传**：`▾` 是左键打开的，而 `menuPanel` 的“点外部关闭”用的也是同一个
///   `ui.mouse_pressed` → 不传 `just_opened` 的话，打开那一帧鼠标还压在 `▾` 上（不在菜单里），
///   菜单会被判成“点了外面”→ **弹出后立刻消失**（实测 bug）。
/// - 否则（后续帧）：按调用方存好的 `x/y` 画（每帧钳到 `bounds` 内；调用方每帧会按 `▾`
///   位置重写 `x/y`，所以面板拖动时菜单会跟着走）。
pub fn chromeMenuPanel(ui: *Ui, x: *i32, y: *i32, open: *bool, acts: []const ChromeAct, bounds: Rect, opened_by: ?Rect) ?ChromeAct {
    var labels: [3][]const u8 = undefined;
    var maxw: f32 = 0;
    for (acts, 0..) |a, i| {
        labels[i] = chromeActionLabel(a);
        maxw = @max(maxw, ui.font.measure(labels[i]));
    }
    const w: i32 = @as(i32, @intFromFloat(@ceil(maxw))) + 28;
    if (opened_by) |b| {
        const hit = menuPanel(ui, x, y, open, true, .{ .button = .{ .x = b.x, .y = b.y, .w = b.w, .h = b.h } }, bounds, labels[0..acts.len], w, null);
        return if (hit) |i| acts[i] else null;
    }
    const h: i32 = @as(i32, @intCast(acts.len)) * menu_item_h + 4;
    x.* = std.math.clamp(x.*, bounds.x, @max(bounds.x, bounds.x + bounds.w - w));
    y.* = std.math.clamp(y.*, bounds.y, @max(bounds.y, bounds.y + bounds.h - h));
    const hit = menuPanel(ui, x, y, open, false, .{ .snapshot = {} }, bounds, labels[0..acts.len], w, null);
    return if (hit) |i| acts[i] else null;
}

/// 视图切换按钮（标题栏**最右侧**）：播放列表 ⇄ 钢琴卷帘。
/// `x` = 面板右缘；按钮右对齐。返回 true = 本帧被点击（调用方执行切换）。
/// 图标用**自绘双向箭头**（不依赖字体字形——`⇄` 在常见 UI 字体里缺失）。
pub fn viewSwitchButton(ui: *Ui, x: i32, y: i32, bar_h: i32) bool {
    const bw: i32 = bar_h - 8;
    const btn_x = x - bw - 4; // 右对齐
    const btn_y = y + 4;
    const hovered = ui.hitRect(btn_x, btn_y, bw, bw);
    ui.renderer.fillRect(btn_x, btn_y, bw, bw, if (hovered) ui.theme.item_hover else ui.theme.toolbar);
    // 双向箭头（上下两根带箭头的短横线；箭头头用斜线画）：
    // 上行 → 右箭头；下行 → 左箭头
    const col = ui.theme.text;
    const cx = btn_x + @divTrunc(bw, 2);
    const cy = btn_y + @divTrunc(bw, 2);
    const half: i32 = 5;
    const gap: i32 = 3;
    const ah: i32 = 3; // 箭头头张开幅度
    // 上行（y = cy-gap）：主体 + 右箭头头（向右张开的两条斜线）
    ui.renderer.hline(cx - half, cy - gap, half * 2, col);
    ui.renderer.line(cx + half, cy - gap, cx + half - ah, cy - gap - ah, col);
    ui.renderer.line(cx + half, cy - gap, cx + half - ah, cy - gap + ah, col);
    // 下行（y = cy+gap）：主体 + 左箭头头
    ui.renderer.hline(cx - half, cy + gap, half * 2, col);
    ui.renderer.line(cx - half, cy + gap, cx - half + ah, cy + gap - ah, col);
    ui.renderer.line(cx - half, cy + gap, cx - half + ah, cy + gap + ah, col);
    return hovered and ui.mouse_pressed;
}

// ── 钢琴卷帘常量 ──
/// **每全音符的内容像素宽**（视觉尺度基准）。
/// 旧时代是 `96 × 5 = 480`，U 改到 3840 后**不能再按“每步几 px”写**——
/// 那样一小节会变成 19200 px（一屏只看得到 1/40 小节）。
/// 所有几何从这里派生：屏上步宽 = `pianoStepPx() × zoom`。
pub const piano_whole_note_px: i32 = 480;

/// 每步的内容像素宽（**浮点**：U=3840 → 0.125 px/步）
pub inline fn pianoStepPx() f32 {
    return @as(f32, @floatFromInt(piano_whole_note_px)) / @as(f32, @floatFromInt(model.units_per_whole));
}

/// 一小节的**整数**像素宽（无舍入误差）：`spb` = 该拍号下每小节步数。
/// 旧写法 `spb * 5` 在 U=3840 下会溢出视觉尺度（一小节 19200 px）；
/// 拍号分母是 2 的幂 → `spb × 480 / U` 必为整数。
pub inline fn barPx(spb: i32) i32 {
    return @divTrunc(spb * piano_whole_note_px, model.units_per_whole);
}

pub const piano_header_w: i32 = 90; // 琴键列宽（与播放列表轨道列对齐）

// ── 网格分级（密度门槛，单位 = **屏幕像素**；值越大 → 同一缩放下网格越稀）──
// 三条层（细 → 粗）：网格（当前档位） → 拍线 → 小节线。
// **层级关系（铁律）**：每一层只能比上一层**更细**；减半到越过上一层的步长时
// **不画**（那条线归上一层负责）——避免“两套小节线各画各的”。
//
// **三个线层各有自己的阈值**（用户拍板）：`Settings.grid_min_px_snap / _beat / _bar`，默认均 18px。
// 每层语义都是“最小的屏幕间距”：值越小 → 同一缩放下该层越密。
// **三层互不约束**（谁比谁稀都合法）：“网格比拍线还稀”= 网格平时不画、放大后才出现，
// 这是一个真实需求（只在挑战大结构时看网格）。反序也**不会**画出两套小节线——
// 安全由 `drawTimelineGrid` 的层级钳制保证：细层减半后 ≥ 上层步长就直接不画。
// 只做**范围**钳制（`clampGridThresh`，1..64），只在载入 settings.json 时跑一次
// （设置页的数字框本身已被 1..64 限住）。
// 刻度尺**数字**的间距是**固定常量** `ruler_label_min_px = 36`（原来是 40）：
// **只管数字怎么画，不影响任何线的绘制**；小节线阈值 > 36 时数字就与线同密。
/// 可调范围（设置页三层数字框）：1 = 最密（会糊、可能掉帧的极端值），64 = 很稀
pub const grid_min_px_min: f32 = 1.0;
pub const grid_min_px_max: f32 = 64.0;

/// 三层阈值的**范围**钳制（每层各自 1..64；**不检查顺序**）。
/// 排序自由（见上面的注释）：把细层调得比粗层还稀 → 该层在多数缩放下不画，
/// 放大到“一个最小步长 ≥ 它”时才出现；手改 settings.json 也一样生效。
pub fn clampGridThresh(snap: *f32, beat: *f32, bar: *f32) void {
    snap.* = std.math.clamp(snap.*, grid_min_px_min, grid_min_px_max);
    beat.* = std.math.clamp(beat.*, grid_min_px_min, grid_min_px_max);
    bar.* = std.math.clamp(bar.*, grid_min_px_min, grid_min_px_max);
}
pub const piano_key_h_min: i32 = 6; // 音高行高范围（□ 缩放）
pub const piano_key_h_max: i32 = 40;

// ── 播放列表常量 ──
pub const track_h_min: i32 = 16; // 轨道行高范围（□ 缩放）
pub const track_h_max: i32 = 120;

/// 巨图阈值（小节数/轨道数）：达到后**拖动滑块不再允许出图**（只允许往回）；
/// 滚轮不受此限（用户口径：滚轮任何时候都可出图）
pub const overhang_map_limit: i32 = 10_000;

/// 小节线的梯子（单位 = **小节**）：**2 的幂**（1/2/4/8/16/32…，乐句感），
/// 直到 `档位 × 小节屏幕宽 ≥ min_px`（传入的是**小节线层**自己的阈值）。
/// 这是**权威层**——其他层不得到它这一级。
pub fn barLineEveryBars(bar_ws: f32, min_px: f32) i32 {
    var step: i32 = 1;
    while (@as(f32, @floatFromInt(step)) * bar_ws < min_px and step < (1 << 24)) step *= 2;
    return step;
}

/// 刻度尺**数字**的最小间距（**固定 36px**，不随网格阈值变；原来固定 40）。
/// 它**只影响数字怎么画**，不参与任何线的绘制；数字梯子不得密于此。
pub const ruler_label_min_px: f32 = 36.0;

/// 小节号（刻度尺数字）的梯子（单位 = **小节**）：从小节线梯子再乘 2 的幂，
/// 直到 `步长 × 小节屏幕宽 ≥ ruler_label_min_px`。
/// **必为线梯子的整数倍** → 数字只会出现在有小节线的位置上。
/// 号码按 `(bar − 1) % 步长 == 0` 切点渲染（锚定第 1 小节）。
pub fn barLabelEveryBars(bar_ws: f32, min_px: f32) i32 {
    var step: i32 = barLineEveryBars(bar_ws, min_px);
    while (@as(f32, @floatFromInt(step)) * bar_ws < ruler_label_min_px and step < (1 << 24)) step *= 2;
    return step;
}

test "view_util: 三层阈值只有范围钳制（1..64），**顺序自由**" {
    // 合法序 → 原封不动
    {
        var s: f32 = 6;
        var b: f32 = 12;
        var bar: f32 = 40;
        clampGridThresh(&s, &b, &bar);
        try std.testing.expectEqual(@as(f32, 6), s);
        try std.testing.expectEqual(@as(f32, 12), b);
        try std.testing.expectEqual(@as(f32, 40), bar);
    }
    // **反序也合法**（用户想要“网格比拍线还稀”就让他这么干；渲染层不会重线）
    {
        var s: f32 = 40;
        var b: f32 = 8;
        var bar: f32 = 8;
        clampGridThresh(&s, &b, &bar);
        try std.testing.expectEqual(@as(f32, 40), s);
        try std.testing.expectEqual(@as(f32, 8), b);
        try std.testing.expectEqual(@as(f32, 8), bar);
    }
    // 越界（手改 JSON 的 0 / 999）→ 各自拉回 1..64（互不影响）
    {
        var s: f32 = 0;
        var b: f32 = 999;
        var bar: f32 = -3;
        clampGridThresh(&s, &b, &bar);
        try std.testing.expectEqual(grid_min_px_min, s);
        try std.testing.expectEqual(grid_min_px_max, b);
        try std.testing.expectEqual(grid_min_px_min, bar);
    }
    // 任意输入 × 1000 组随机值 → 每层都在范围内（没有跨层约束）
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rnd = prng.random();
    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        var s = rnd.float(f32) * 80.0 - 8.0;
        var b = rnd.float(f32) * 80.0 - 8.0;
        var bar = rnd.float(f32) * 80.0 - 8.0;
        clampGridThresh(&s, &b, &bar);
        for ([_]f32{ s, b, bar }) |v| {
            try std.testing.expect(v >= grid_min_px_min and v <= grid_min_px_max);
        }
    }
}

test "view_util: 小节线/数字梯子的关系（数字 = 线梯子的整数倍）" {
    // **不写死具体档位**（`min_px` 是用户可调的设置，默认 18），这里断言的是**规则**：
    // 1. 线/数字梯子都是 2 的幂；
    // 2. 数字是线的整数倍（每个数字下面都有线）；
    // 3. 梯子刚好够宽：`步长 × 小节宽 ≥ 阈值`，且（除最细 1）再稀一半就不够。
    // 对**整个可调范围**（1..64）都成立（用户能拖到任何值，这条铁律不能破）。
    const widths = [_]f32{ 200, 50, 30, 20, 10, 5, 3, 2, 1, 0.5 };
    var g: f32 = grid_min_px_min;
    while (g <= grid_min_px_max + 0.001) : (g += 1.0) {
        for (widths) |w| {
            const line = barLineEveryBars(w, g);
            const label = barLabelEveryBars(w, g);
            try std.testing.expect(@mod(label, line) == 0);
            try std.testing.expect(label >= line);
            try std.testing.expect(std.math.isPowerOfTwo(@as(u32, @intCast(line))));
            try std.testing.expect(std.math.isPowerOfTwo(@as(u32, @intCast(label))));
            try std.testing.expect(@as(f32, @floatFromInt(line)) * w >= g);
            if (line > 1) try std.testing.expect(@as(f32, @floatFromInt(@divTrunc(line, 2))) * w < g);
            try std.testing.expect(@as(f32, @floatFromInt(label)) * w >= ruler_label_min_px);
        }
    }
    // 小节足够宽（192px）→ 线=1、数字=1（36px 门槛也够）
    try std.testing.expectEqual(@as(i32, 1), barLineEveryBars(192.0, 18.0));
    try std.testing.expectEqual(@as(i32, 1), barLabelEveryBars(192.0, 18.0));
    // 数字间距是**固定常量**（不再随阈值变）：36px
    try std.testing.expectApproxEqAbs(@as(f32, 36.0), ruler_label_min_px, 0.001);
}

/// 垂直缩放的“缩到底”有效下限（□ 拖拽 / Shift+滚轮共用）：不允许缩过
/// “所有行刚好填满视口”的行高——向上取整保证 `行数*行高 ≥ 视口`：不露缝隙、
/// 滚动条不消失（向下取整会让内容比视口矮，实测）。行太少（连 `row_max` 都
/// 填不满）→ 公式不适用，退回 `row_min`（自由缩放）；行很多（填满所需行高
/// 低于 `row_min`）→ 退回固定的最小显示高度。
pub fn zoomOutFloor(row_min: i32, row_max: i32, view_h: i32, rows: usize) i32 {
    if (rows == 0) return row_min;
    const n: i32 = @intCast(rows);
    if (view_h <= 0) return row_min;
    const need = @divTrunc(view_h + n - 1, n); // 向上取整
    if (need > row_max) return row_min;
    return @max(row_min, need);
}

test "view_util: 垂直缩放下限——向上取整保证“行总高 ≥ 视口”（不露缝、滚动条不消失）" {
    // 5 行、视口 500：need=ceil(500/5)=100
    try std.testing.expectEqual(@as(i32, 100), zoomOutFloor(16, 120, 500, 5));
    // 实测形态：620/32=19.375 → 20（向下截取曾让内容矮于视口 → 露缝、滑块消失）
    try std.testing.expectEqual(@as(i32, 20), zoomOutFloor(16, 120, 620, 32));
    // 100 行：need=5 低于固定下限 → 退回 16
    try std.testing.expectEqual(@as(i32, 16), zoomOutFloor(16, 120, 500, 100));
    // 3 行：need=167 超过上限 → 公式不适用 → 退回 16
    try std.testing.expectEqual(@as(i32, 16), zoomOutFloor(16, 120, 500, 3));
    // 正好等于上限时也采用（临界处不掉回）
    try std.testing.expectEqual(@as(i32, 120), zoomOutFloor(16, 120, 480, 4));
    // 0 行 / 视口无效：防御性退回下限
    try std.testing.expectEqual(@as(i32, 16), zoomOutFloor(16, 120, 500, 0));
    try std.testing.expectEqual(@as(i32, 16), zoomOutFloor(16, 120, 0, 8));
    // 不变式扫描：公式适用（need ≤ row_max）时，行总高恒 ≥ 视口
    var rows: usize = 1;
    while (rows <= 200) : (rows += 1) {
        const view: i32 = 620;
        const n: i32 = @intCast(rows);
        const need = @divTrunc(view + n - 1, n);
        if (need > 120) continue;
        const floor_h = zoomOutFloor(16, 120, view, rows);
        try std.testing.expect(n * floor_h >= view);
    }
}

// ── 通道机架（浮动窗口）常量 ──
pub const rack_title_h: i32 = 22; // 标题栏高
pub const rack_row_h: i32 = 30; // 每行高
pub const rack_mute_w: i32 = 20; // 静音开关尺寸
pub const rack_knob_size: i32 = 20; // 旋钮尺寸
pub const rack_mix_w: i32 = 26; // 混音通道列宽
pub const rack_name_w: i32 = 150; // 名称列宽
pub const rack_add_h: i32 = 24; // 添加按钮高
pub const menu_item_h: i32 = 20; // 下拉菜单项高
/// 单次调用用的临时行高（0=用默认）。触屏轨道菜单靠它放成拇指可点，
/// 又不会把其它长菜单顶出屏幕。
pub var menu_item_override: i32 = 0;

// ── 下拉菜单（“按钮 → 菜单”的共享实现）──
//
// 动机：机架“+ 添加乐器”与调音台“+ 效果器”是同一套交互（按钮 → 下拉选类型），
// 却各写一份 → 两边各踩一次同样的坑（同帧关闭、菜单追随鼠标）。
// 共享实现 = 一次修对、以后不再各踩一遍。
//
// 为保持分层（app ↛ view_util），这里不定义状态结构体：
// 调用方在**自己的状态**里放四个字段（open/just_opened/x/y），传指针进来。

/// 菜单锚定方式
pub const MenuAnchor = union(enum) {
    /// 锚到按钮下方（下方放不下 → 向上展开）
    button: struct { x: i32, y: i32, w: i32, h: i32 },
    /// 跟随鼠标（位置在**开启那一帧快照后固定**——否则菜单会跟着鼠标跑，
    /// “钓竿上的胡萝卜”，永远点不到）
    cursor: void,
    /// **位置已由调用方快照**（打开帧写进 `mx`/`my`，可能还带每帧钳制）：
    /// 不重算位置，只享受“开启帧不判定点击”的保护（左键打开的菜单必需——
    /// 打开它的那次 mouse_pressed 还压在菜单项上）。
    snapshot: void,
};

/// 帧首调用：清零“刚打开”标记（必须逐帧做，否则“点外部关闭”永久失效）
pub fn menuFrameBegin(just_opened: *bool) void {
    just_opened.* = false;
}

/// 下拉菜单的按钮：点击切换开/关；**开启那一帧**置 `just_opened`（供 menuPanel）。
pub fn menuButton(ui: *Ui, label: []const u8, x: i32, y: i32, w: i32, h: i32, open: *bool, just_opened: *bool) void {
    const hovered = hitUI(ui, x, y, w, h);
    ui.renderer.fillRect(x, y, w, h, if (hovered) ui.theme.item_hover else ui.theme.slider_track);
    ui.renderer.strokeRect(x, y, w, h, ui.theme.panel_border);
    const tw: i32 = @intFromFloat(ui.font.measure(label));
    ui.label(label, x + @divTrunc(w - tw, 2), y + @divTrunc(h - 10, 2), ui.theme.text);
    if (hovered and ui.mouse_pressed) {
        open.* = !open.*;
        if (open.*) just_opened.* = true; // 只在“开启”那一帧标记
    }
}

/// 菜单面板：位置快照（仅开启帧）、hover、点击、“点外部关闭”（跳过开启帧）。
/// - `mx`/`my`：菜单坐标状态（开启帧快照后固定）
/// - `open`：菜单开关（点外部/点条目时置 false）
/// - `bounds`：所在窗口矩形（越界翻转/钳制）
/// - `enabled`：条目可用性（null = 全可用；禁用项变暗且不可点）
/// 返回被点击的条目下标（null = 无）。
pub fn menuPanel(
    ui: *Ui,
    mx: *i32,
    my: *i32,
    open: *bool,
    just_opened: bool,
    anchor: MenuAnchor,
    bounds: Rect,
    items: []const []const u8,
    item_w: i32,
    enabled: ?[]const bool,
) ?usize {
    const row_h: i32 = if (menu_item_override > 0) menu_item_override else menu_item_h;
    const count: i32 = @intCast(items.len);
    const mh: i32 = count * row_h + 4;
    if (just_opened) {
        switch (anchor) {
            .button => |b| {
                mx.* = b.x;
                my.* = b.y + b.h;
                // 下方放不下 → 向上展开
                if (my.* + mh > bounds.y + bounds.h) my.* = @max(bounds.y, b.y - mh);
            },
            .cursor => {
                mx.* = ui.mouse_x;
                my.* = ui.mouse_y + 6;
                if (my.* + mh > bounds.y + bounds.h) my.* = @max(bounds.y, ui.mouse_y - mh - 6);
            },
            // 快照锚：位置已由调用方存好（含每帧钳制）——这里什么都不改
            .snapshot => {},
        }
        // 右/下越界兜底
        mx.* = std.math.clamp(mx.*, bounds.x, @max(bounds.x, bounds.x + bounds.w - item_w));
        my.* = std.math.clamp(my.*, bounds.y, @max(bounds.y, bounds.y + bounds.h - mh));
    }

    const pmx = mx.*;
    const pmy = my.*;
    ui.renderer.fillRect(pmx, pmy, item_w, mh, ui.theme.panel);
    ui.renderer.strokeRect(pmx, pmy, item_w, mh, ui.theme.accent);
    ui.noteOverlayRect(pmx, pmy, item_w, mh); // 遮挡插件子窗口（菜单/弹层专用表）

    var clicked: ?usize = null;
    var inside_any = false;
    for (items, 0..) |item, i| {
        const iy = pmy + 2 + @as(i32, @intCast(i)) * row_h;
        const ih = inRect(ui.mouse_x, ui.mouse_y, pmx + 1, iy, item_w - 2, row_h);
        const ok = enabled == null or (i < enabled.?.len and enabled.?[i]);
        if (ih) {
            inside_any = true;
            if (ok) ui.renderer.fillRect(pmx + 1, iy, item_w - 2, row_h, ui.theme.item_hover);
        }
        ui.labelClipped(item, pmx + 8, iy + 2, item_w - 16, if (!ok) ui.theme.text_dim else if (ih) ui.theme.accent else ui.theme.text);
        // **开启帧不判定条目点击**：左键打开的菜单，打开那次 mouse_pressed 还压在
        // 菜单项上（右键打开的菜单天然无此帧——mouse_pressed 是左键专用位）
        if (ih and ok and ui.mouse_pressed and !just_opened) clicked = i;
    }
    // 点外部关闭（**跳过“刚打开”那一帧**：同帧点击会立刻把它关掉，
    // 实测 bug：菜单闪一下消失）
    if (ui.mouse_pressed and !inside_any and !just_opened and clicked == null) {
        open.* = false;
    }
    if (clicked != null) open.* = false;
    return clicked;
}
pub const rack_min_w: i32 = 360;
pub const rack_min_h: i32 = 120;

/// Ctrl+滑轮横向缩放的每格系数（>1；约 6 格翻倍，手感平滑）
pub const wheel_zoom_factor: f32 = 1.12;

/// 横向缩放的**上限**（Ctrl+滚轮 / 滚动条右缘）：1.0 = 一步 1 像素，
/// 10 = 一步 10 像素（时间轴、钢琴窗共用）。
pub const zoom_max: f32 = 10.0;

/// 动态缩放下限的**饱和值**（内容极短时，防止下限被抬到荒谬值）。
/// 必须 < `zoom_max`：否则极小工程会把可缩放区间卡成一格。
pub const zoom_min_cap: f32 = 8.0;

/// 直接坐标命中（不受 ui.input_blocked 影响；弹窗/浮动窗口用）
pub fn inRect(mx: i32, my: i32, x: i32, y: i32, w: i32, h: i32) bool {
    return mx >= x and mx < x + w and my >= y and my < y + h;
}

/// **自绘勾选标记**（对勾）：菜单勾选项用。
/// 为什么不直接用 `✔`(U+2714)：很多字体没有这个字形 → 渲染成方块/乱码（用户实测）。
/// 画法 = 两段斜线采样成 2×2 小方块（10px 尺寸下比 1px 线清楚）。
pub fn drawCheckMark(ui: *Ui, x: i32, y: i32, size: i32, color: r_mod.Color) void {
    const s: f32 = @floatFromInt(@max(6, size));
    const x0: f32 = @floatFromInt(x);
    const y0: f32 = @floatFromInt(y);
    // 归一化坐标下的三段点：左上 → 下中 → 右上
    strokeSeg(ui, x0, y0, s, 0.10, 0.55, 0.40, 0.85, color);
    strokeSeg(ui, x0, y0, s, 0.40, 0.85, 0.95, 0.15, color);
}

/// `drawCheckMark` 的一段（归一化坐标 → 每 ~1px 采样一个 2×2 方块）
fn strokeSeg(ui: *Ui, ox: f32, oy: f32, size: f32, ax: f32, ay: f32, bx: f32, by: f32, color: r_mod.Color) void {
    const dx = (bx - ax) * size;
    const dy = (by - ay) * size;
    const steps: i32 = @intFromFloat(@max(1.0, @ceil(@abs(dx) + @abs(dy))));
    var i: i32 = 0;
    while (i <= steps) : (i += 1) {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
        const px: i32 = @intFromFloat(ox + (ax + (bx - ax) * t) * size);
        const py: i32 = @intFromFloat(oy + (ay + (by - ay) * t) * size);
        ui.renderer.fillRect(px, py, 2, 2, color);
    }
}

/// 直接坐标命中 + 尊重 input_blocked（浮动窗口内部控件用：
/// 当菜单展开（模态）时，窗口自身的其它控件也要让位）
pub fn hitUI(ui: *Ui, x: i32, y: i32, w: i32, h: i32) bool {
    return !ui.input_blocked and inRect(ui.mouse_x, ui.mouse_y, x, y, w, h);
}

/// 在矩形内**水平 + 垂直**居中画文本（`Ui.labelCentered` 只管垂直）；
/// 文本比矩形宽时退化为裁剪 + 省略号。
pub fn labelCenteredIn(ui: *Ui, text: []const u8, x: i32, y: i32, w: i32, h: i32, color: r_mod.Color) void {
    const tw: i32 = @intFromFloat(ui.font.measure(text));
    if (tw <= w) {
        ui.labelCentered(text, x + @divTrunc(w - tw, 2), y, h, color);
    } else {
        ui.labelClipped(text, x + 2, y + @divTrunc(h - @as(i32, @intFromFloat(ui.font.lineHeight())), 2), w - 4, color);
    }
}

// ── 时间轴网格（播放列表与钢琴卷帘共用）──

/// 通用时间轴网格绘制（播放列表/钢琴卷帘共用）。
///
/// **分层**（各自独立判断是否太密，绘制顺序 = **细 → 粗**，后画覆盖先画）：
/// 1. 网格层：当前量化档位（`snap_steps`；最暗、1px）；
/// 2. 拍线（`beat_steps`；亮一档、1px）；
/// 3. 小节线（`steps_per_bar`；最亮、常显）。
/// 当前三层都是 1px，纯靠明暗区分；若想加回粗线，把 `drawLayer` 的
/// `thick` 参数（第 3 层现在是 1）改成 2 即可。
///
/// **为什么不“网格线遇拍/小节位置就跳过”**：那样当拍线层因太密被隐藏时，
/// 拍位置上的网格线也没人画——会出现“洞”。覆盖式顺序则天然正确：
/// 哪层画了就以哪层为准，哪层隐藏也不留空缺。
///
/// - `scroll_x`/`zoom`：与各自视图一致的内容坐标与缩放；
/// - `step_w`：一步的**内容像素宽**（**浮点**——如播放列表 80/96≈0.833，
///   整数会被截断为 0 导致网格与内容错位）；
/// - `steps_per_bar`/`beat_steps`：U=96 下的每小节/拍步数；
/// - `snap_steps`：量化/吸附网格的格子大小（步；1 = 1/96 最细档——照常显示，受密度门槛约束）；
/// - `g_snap` / `g_beat` / `g_bar`：三层的**最小屏上间距**（设置项「网格最小间距」，默认均 18px；
///   低于它就把该层减半再画，见 `effectiveEvery`）；**顺序自由**（反序 = 细层平时不画）；
/// - 自动裁剪到 [clip_x, clip_x+clip_w]（网格不会画到琴键列/轨道名列上）。
pub fn drawTimelineGrid(
    ren: *r_mod.Renderer,
    theme: *const Theme,
    clip_x: i32,
    clip_w: i32,
    y: i32,
    h: i32,
    lane_x: i32,
    scroll_x: i32,
    zoom: f32,
    step_w: f32,
    steps_per_bar: i32,
    beat_steps: i32,
    snap_steps: i32,
    g_snap: f32,
    g_beat: f32,
    g_bar: f32,
) void {
    if (steps_per_bar <= 0 or step_w <= 0) return;
    const view_w = clip_w;
    const step_ws: f32 = step_w * zoom; // 屏幕上的步宽
    const scroll_s: f32 = @as(f32, @floatFromInt(scroll_x)) * zoom;
    // 已滚过的步数（**内容**单位：内容滚动量 / 内容步宽——两者同为内容坐标）
    const scroll_steps: i32 = @intFromFloat(@as(f32, @floatFromInt(scroll_x)) / step_w);

    const saved = ren.pushClip(clip_x, y, clip_w, h);
    defer ren.popClip(saved);

    // 画某一层：`every` = 每几步一条线（<=0 = 不画）；
    // `min_px` = 密度门槛；`thick`/`col` = 线宽与颜色。
    //
    // **分级显示（密度减半）**：屏上间距 < `min_px` 时**不是整层跳过**，而是
    // `every *= 2` 直到能看清（每 2/4/8… 条画一条）→ 任何缩放下都有一层可读的网格，
    // 不会“要么全无、要么突然全部冒出来”，也不会糊成实心白墙
    // （1/3840、1/1920 这类超密集档位因此永远不会被**完整**画出来）。
    const drawLayer = struct {
        fn f(
            r: *r_mod.Renderer,
            clip_x_: i32,
            view_w_: i32,
            lane_x_: i32,
            scroll_s_: f32,
            scroll_steps_: i32,
            step_ws_: f32,
            y_: i32,
            h_: i32,
            every: i32,
            min_px: f32,
            /// 上层（更粗）的步长：减半后 ≥ 它就不画（层级钳制）
            limit_steps: i32,
            thick: i32,
            col: r_mod.Color,
        ) void {
            if (every <= 0 or step_ws_ <= 0) return;
            const e: i32 = effectiveEvery(every, step_ws_, min_px);
            const ws: f32 = step_ws_ * @as(f32, @floatFromInt(e));
            // **层级钳制**：减半后已到达/超过上一层（更粗）的步长 → 不画。
            // 否则细层会在“小节位置”上画出一套**另一条梯子**的线（实测：
            // 缩小时网格减半到 4 小节、小节线在 5 小节 → 两层小节线各画各的）。
            if (limit_steps > 0 and e >= limit_steps) return;
            if (ws < min_px) return;
            var k: i32 = @divFloor(@max(0, scroll_steps_), e) + 1;
            while (true) : (k += 1) {
                const gx = lane_x_ + @as(i32, @intFromFloat(@as(f32, @floatFromInt(k)) * ws - scroll_s_));
                if (gx > clip_x_ + view_w_) break;
                if (gx >= clip_x_ - thick + 1) r.fillRect(gx, y_, thick, h_, col);
            }
        }
    }.f;

    // ── 层级：网格（细） → 拍线 → 小节线（粗，权威层）──
    // 小节线：**2 的幂 × 小节**（`barLineEveryBars`）——乐句感，也是其他层不得越过的上限。
    const bar_ws_screen: f32 = step_ws * @as(f32, @floatFromInt(steps_per_bar));
    const bar_steps: i32 = @max(1, barLineEveryBars(bar_ws_screen, g_bar) * steps_per_bar);
    // 1) 网格层（= 当前量化档位；最暗、1px）：不得越过拍线层
    // 2) 拍线（亮一档）：不得越过小节层
    var beat_limit: i32 = bar_steps;
    // 先算拍线的**有效**步长（用于钳制网格层）——与 `drawLayer` 内部同一条减半规则
    {
        const e = effectiveEvery(@max(1, beat_steps), step_ws, g_beat);
        if (e < bar_steps) beat_limit = e;
    }
    drawLayer(ren, clip_x, view_w, lane_x, scroll_s, scroll_steps, step_ws, y, h, snap_steps, g_snap, beat_limit, 1, theme.grid_snap);
    drawLayer(ren, clip_x, view_w, lane_x, scroll_s, scroll_steps, step_ws, y, h, beat_steps, g_beat, bar_steps, 1, theme.grid_beat);
    // 3) 小节线（最亮、权威层）：不参与减半（梯子已经是 2 的幂 × 小节）
    drawLayer(ren, clip_x, view_w, lane_x, scroll_s, scroll_steps, step_ws, y, h, bar_steps, 0.0, 0, 1, theme.grid_bar);
}

/// 网格选择器按钮文本（"网格 1/4"；`buf` 由调用方提供——栈上格式化）。
/// 注：**不再拼 `▾`**——字体缺该码点（U+25BE）会显示为空心方块豆腐块；
/// 下拉箭头由 `menuArrow` 自绘（见下）。
pub fn snapLabel(buf: []u8, snap: i32) []const u8 {
    const idx = std.math.clamp(snap, 0, @as(i32, @intCast(model.snap_denoms.len - 1)));
    return std.fmt.bufPrint(buf, "网格 1/{d}", .{model.snap_denoms[@intCast(idx)]}) catch "网格";
}

// ── 自绘下拉箭头（替代字体缺字的 `▾`）──

/// 箭头尺寸（宽 × 高；实心向下小三角）
pub const menu_arrow_w: i32 = 7;
pub const menu_arrow_h: i32 = 4;

/// 下拉小三角（自绘）。字体缺 `▾`（U+25BE）——直接拼进文本会渲染成
/// 空心方块（实测；长期存在的观感问题）。所有“下拉”UI 统一用它：
/// `(x, y)` = 三角包围盒**左上角**（行宽 7/5/3/1，逐行收窄）。
pub fn menuArrow(ui: *Ui, x: i32, y: i32, color: u32) void {
    var i: i32 = 0;
    while (i < menu_arrow_h) : (i += 1) {
        const w = menu_arrow_w - i * 2;
        if (w <= 0) break;
        ui.renderer.fillRect(x + i, y + i, w, 1, color);
    }
}

/// 排序箭头（`asc = true` 上三角 = 升序；false 下三角 = 降序）。
/// 与 `menuArrow` 同理自绘（字体缺 `▲`/`▼`，拼文本会变方块）。
pub fn sortArrow(ui: *Ui, x: i32, y: i32, asc: bool, color: u32) void {
    var i: i32 = 0;
    while (i < menu_arrow_h) : (i += 1) {
        const w = menu_arrow_w - i * 2;
        if (w <= 0) break;
        const yy = if (asc) y + (menu_arrow_h - 1 - i) else y + i;
        ui.renderer.fillRect(x + i, yy, w, 1, color);
    }
}

// ── 文件名式**中略**（省略中间、保留两边）──

/// 屏幕位移 → **内容像素**位移（中键拖动 1:1 用）：
/// `scroll_x` 系的滚动量存的是内容像素（屏幕 = 内容 × zoom），
/// 所以屏幕上移 1px = 内容上 1/zoom。不换算时拖动比例会差 zoom 倍
/// （实测 bug：缩放到非 1 后中键拖动“不跟手”）。
/// 注：内容像素是整数——高倍缩放（zoom 大）下水平拖动会有
/// ⌈zoom⌉ 像素级颗粒；zoom=1 时严格 1:1。
pub fn screenToContentPx(dx: i32, zoom: f32) i32 {
    // 旧下限 0.01 是“zoom 下限 0.01 时代”的遗留（缩放系统早已改到 1e-9，
    // 见 `Ui.zoomAnchoredScrollX` 注释）——深缩放（zoom<0.01）下这里会把换算
    // 比例冻结在 1/0.01：中键拖动“内容跟不上鼠标”（实测：上千小节视野）。
    // 口径统一为 1e-9；结果钳到滚动帽（1<<30）防 @intFromFloat 越界。
    const z = @max(1e-9, zoom);
    const v = @round(@as(f32, @floatFromInt(dx)) / z);
    const cap: f32 = @floatFromInt(@as(i32, 1 << 30));
    return @intFromFloat(std.math.clamp(v, -cap, cap));
}

/// 中略拆分结果：保留头部 `head` 码点 + 省略号 + 尾部 `tail` 码点
pub const EllipsisSplit = struct { head: usize, tail: usize };

/// 中略拆分纯逻辑：`widths` = 每个码点宽度、`ellipsis_w` = 省略号宽度、
/// `max_px` = 可用宽度。
/// - 全文放得下 → `{ .head = n, .tail = 0 }`（不省略的记号）；
/// - 否则在“两端保留、中间省略”下选**保留最多**的拆分（头略多：
///   `Acous…Drum` 风格）；
/// - 连最小形式（1 码点 + … + 1 码点）都放不下 → null（调用方不画）。
pub fn ellipsisSplit(widths: []const f32, ellipsis_w: f32, max_px: f32) ?EllipsisSplit {
    const n = widths.len;
    if (n == 0) return null;
    var total: f32 = 0;
    for (widths) |w| total += w;
    if (total <= max_px) return .{ .head = n, .tail = 0 };
    if (n < 2) return null;
    var k: usize = n - 1;
    while (k >= 2) : (k -= 1) {
        const head = (k + 1) / 2;
        const tail = k - head;
        var hw: f32 = 0;
        for (widths[0..head]) |w| hw += w;
        var tw: f32 = 0;
        for (widths[n - tail ..]) |w| tw += w;
        if (hw + ellipsis_w + tw <= max_px) return .{ .head = head, .tail = tail };
    }
    return null;
}

/// 文本超宽时**中略**（`docs/drumkit.md` §6）：写进 `buf` 返回切片（需
/// 容纳全文 + 省略号）；放得下原文时**直接返回 `text`**（不拷贝、不用 buf）；
/// 连最小形式都放不下 → 返回空（不画）。
pub fn middleEllipsis(ui: *Ui, buf: []u8, text: []const u8, max_px: i32) []const u8 {
    if (text.len == 0 or max_px <= 0) return "";
    if (ui.font.measure(text) <= @as(f32, @floatFromInt(max_px))) return text;

    // 码点边界与宽度（最多 128 码点——键列标签都是短文本；超出则截断看待）
    var offs: [129]usize = undefined;
    var wid: [128]f32 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and n < 128) {
        const cl = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const j = @min(i + cl, text.len);
        const cp = std.unicode.utf8Decode(text[i..j]) catch 0xFFFD;
        offs[n] = i;
        wid[n] = ui.font.advanceLogical(cp);
        n += 1;
        i = j;
    }
    offs[n] = text.len;
    const sp = ellipsisSplit(wid[0..n], ui.font.measure("…"), @as(f32, @floatFromInt(max_px))) orelse return "";
    if (sp.tail == 0) return text[0..offs[sp.head]]; // 放得下（与上面等价的兼底）
    const hb = offs[sp.head];
    const ts = offs[n - sp.tail];
    const tb = text.len - ts;
    if (hb + 3 + tb > buf.len) return "";
    @memcpy(buf[0..hb], text[0..hb]);
    @memcpy(buf[hb..][0..3], "…");
    @memcpy(buf[hb + 3 ..][0..tb], text[ts..]);
    return buf[0 .. hb + 3 + tb];
}

/// 标题栏选择器按钮宽度（文本宽 + 左右内边距 + **自绘箭头**空间；
/// 供调用方定位相邻控件/可见性判断）。
/// 注：文本宽**向上取整 +1**——`labelClipped` 内部是 f32 比较，
/// 袪截断（intFromFloat）会让最后一字形差零点几像素被判越界丢掉
/// （实测 bug：“网格 1/8”只显示到 “网格 1/”）。
pub fn titleSelectorButtonWidth(ui: *Ui, label: []const u8) i32 {
    const tw = titleSelectorTextW(ui, label);
    return tw + 8 + 5 + menu_arrow_w + 6;
}

/// 选择器按钮文本宽（向上取整 +1 的安全余量；见 `titleSelectorButtonWidth` 注释）
fn titleSelectorTextW(ui: *Ui, label: []const u8) i32 {
    return @as(i32, @intFromFloat(@ceil(ui.font.measure(label)))) + 1;
}

/// 标题栏下拉选择器——按钮（网格/乐器共用：交互与视觉一致）。
/// `label`：按钮文本（由调用方生成）；`open`：展开状态（点击切换）。
/// 返回 true = 本帧点击了按钮（调用方用于屏蔽同帧交互 / 互斥关闭另一选单）。
/// **下拉内容由 `titleSelectorMenu` 绘制（在全部内容之后 → 最上层）**。
pub fn titleSelectorButton(ui: *Ui, btn_x: i32, y: i32, bar_h: i32, label: []const u8, open: *bool) bool {
    const btn_h: i32 = bar_h - 8;
    const btn_y = y + 4;
    const bw = titleSelectorButtonWidth(ui, label);
    const tw = titleSelectorTextW(ui, label);
    const hovered = ui.hitRect(btn_x, btn_y, bw, btn_h);
    ui.renderer.fillRect(btn_x, btn_y, bw, btn_h, if (open.*) ui.theme.accent else if (hovered) ui.theme.item_hover else ui.theme.toolbar);
    ui.labelClipped(label, btn_x + 8, btn_y, tw, ui.theme.text);
    // 自绘下拉箭头（字体缺 `▾`；见 menuArrow 注释）
    menuArrow(ui, btn_x + 8 + tw + 5, btn_y + @divTrunc(btn_h - menu_arrow_h, 2), ui.theme.text_dim);
    if (hovered and ui.mouse_pressed) open.* = !open.*;
    return hovered and ui.mouse_pressed;
}

/// 吸附网格选择器按钮（= `titleSelectorButton` + 网格档位文本）
pub fn snapSelectorButton(ui: *Ui, btn_x: i32, y: i32, bar_h: i32, snap: *i32, open: *bool) bool {
    var buf: [24]u8 = undefined;
    return titleSelectorButton(ui, btn_x, y, bar_h, snapLabel(&buf, snap.*), open);
}

/// 标题栏下拉选择器——菜单（在**全部内容之后**调用 → 绘制在最上层）。
/// `items`：条目文本（空列表显示占位提示）；`selected`：选中下标（点击条目写入）；
/// `min_w`：最小宽度（如网格 96、乐器 170）；实际宽度还会按最长条目放宽；
/// `skip_close`：本帧刚点击了按钮（用于打开菜单）——**跳过“点外部关闭”判断**，
/// 否则同帧的点击会立刻把菜单关掉（实测 bug：菜单闪一下消失）。
/// 返回 true = 本帧点击了列表（调用方用它屏蔽同帧的其它交互）。
pub fn titleSelectorMenu(
    ui: *Ui,
    btn_x: i32,
    below_y: i32,
    items: []const []const u8,
    selected: *i32,
    open: *bool,
    skip_close: bool,
    min_w: i32,
) bool {
    if (!open.*) return false;
    var mw = min_w;
    for (items) |it| mw = @max(mw, titleSelectorButtonWidth(ui, it));
    const n: i32 = @intCast(items.len);
    const mh: i32 = @max(1, n) * menu_item_h + 4;
    const mx = btn_x;
    const my = below_y;
    ui.renderer.fillRect(mx, my, mw, mh, ui.theme.panel);
    ui.renderer.strokeRect(mx, my, mw, mh, ui.theme.accent);
    ui.noteOverlayRect(mx, my, mw, mh); // 遮挡插件子窗口（标题栏下拉）
    if (n == 0) ui.label("（空）", mx + 10, my + 4, ui.theme.text_dim);
    var consumed = false;
    for (items, 0..) |it, ii| {
        const iy = my + 2 + @as(i32, @intCast(ii)) * menu_item_h;
        const ih = inRect(ui.mouse_x, ui.mouse_y, mx + 1, iy, mw - 2, menu_item_h);
        if (ih) ui.renderer.fillRect(mx + 1, iy, mw - 2, menu_item_h, ui.theme.item_hover);
        const sel = selected.* == @as(i32, @intCast(ii));
        ui.labelClipped(it, mx + 10, iy + 2, mw - 20, if (sel) ui.theme.accent else ui.theme.text);
        if (ih) consumed = true;
        if (ih and ui.mouse_pressed) {
            selected.* = @intCast(ii);
            open.* = false;
        }
    }
    // 点外部关闭（跳过“刚点按钮打开菜单”那一帧）
    if (!skip_close and ui.mouse_pressed and !inRect(ui.mouse_x, ui.mouse_y, mx, my, mw, mh)) {
        open.* = false;
    }
    return consumed;
}

/// 吸附网格下拉：**按族分列**（二等分 / 三连音 / 五连音 / 其他），
/// 每列 = 族标题 + 该族的 ×2 阶梯。
/// 不分列的话 29 档 × 20px ≈ 660px，在小窗口上会超出屏幕（而这是最常开的下拉）。
pub fn snapSelectorMenu(ui: *Ui, btn_x: i32, below_y: i32, snap: *i32, open: *bool, skip_close: bool) bool {
    if (!open.*) return false;
    var bufs: [model.snap_denoms.len][16]u8 = undefined;
    var items: [model.snap_denoms.len][]const u8 = undefined;
    for (model.snap_denoms, 0..) |d, i| {
        items[i] = std.fmt.bufPrint(&bufs[i], "1/{d}", .{d}) catch "";
    }

    // 每列宽：族标题与该族最宽条目取大（+ 左右内边距）
    const groups = model.snap_groups;
    var col_w: [groups.len]i32 = undefined;
    var rows_max: i32 = 0;
    for (groups, 0..) |gr, gi| {
        var w = titleSelectorButtonWidth(ui, gr.title);
        for (items[gr.start .. gr.start + gr.len]) |it| w = @max(w, titleSelectorButtonWidth(ui, it));
        col_w[gi] = w + 18;
        rows_max = @max(rows_max, @as(i32, @intCast(gr.len)));
    }
    var mw: i32 = 2;
    for (col_w) |w| mw += w;
    const mh: i32 = (rows_max + 1) * menu_item_h + 4; // +1 = 族标题行

    // 位置：默认贴按钮下方；靠右/靠下时夹回窗口内（分列菜单更宽，必须夹）
    const win_w = ui.renderer.logicalWidth();
    const win_h = ui.renderer.logicalHeight();
    const mx: i32 = std.math.clamp(btn_x, 2, @max(2, win_w - mw - 2));
    const my: i32 = std.math.clamp(below_y, 2, @max(2, win_h - mh - 2));

    ui.renderer.fillRect(mx, my, mw, mh, ui.theme.panel);
    ui.renderer.strokeRect(mx, my, mw, mh, ui.theme.accent);
    ui.noteOverlayRect(mx, my, mw, mh); // 遮挡插件子窗口

    var consumed = false;
    var cx: i32 = mx + 1;
    for (groups, 0..) |gr, gi| {
        if (gi > 0) ui.renderer.fillRect(cx - 1, my + 3, 1, mh - 6, ui.theme.accent); // 列分隔线
        // 族标题（暗色、不可点）
        ui.labelClipped(gr.title, cx + 8, my + 4, col_w[gi] - 12, ui.theme.text_dim);
        for (items[gr.start .. gr.start + gr.len], 0..) |it, k| {
            const iy = my + 2 + (1 + @as(i32, @intCast(k))) * menu_item_h;
            const idx: i32 = @intCast(gr.start + k);
            const ih = inRect(ui.mouse_x, ui.mouse_y, cx, iy, col_w[gi] - 2, menu_item_h);
            if (ih) ui.renderer.fillRect(cx, iy, col_w[gi] - 2, menu_item_h, ui.theme.item_hover);
            const sel = snap.* == idx;
            ui.labelClipped(it, cx + 8, iy + 2, col_w[gi] - 12, if (sel) ui.theme.accent else ui.theme.text);
            if (ih) consumed = true;
            if (ih and ui.mouse_pressed) {
                snap.* = idx;
                open.* = false;
            }
        }
        cx += col_w[gi];
    }
    // 点外部关闭（跳过“刚点按钮打开菜单”那一帧）
    if (!skip_close and ui.mouse_pressed and !inRect(ui.mouse_x, ui.mouse_y, mx, my, mw, mh)) {
        open.* = false;
    }
    return consumed;
}

/// 滚轮增量 → 像素（30px/格；全局列表与时间轴共用同一速度）
pub fn scrollDelta(ui: *Ui) i32 {
    return ui.wheel * 30;
}

/// — 视角跟随（播放列表 / 钢琴卷帘共用）—
/// 游标在**内容区（网格区）**中的目标位置比例（0 = 内容区左缘、1 = 内容区右缘）。
/// 口径已确认：用户看的是**网格区**。演化：1/3 → 0.25 → 0.15 → 0.20 → **0.25**
/// （0.25 由用户最终拍板：不强求设计落地后，比例与实际观感吻合）。
pub const follow_anchor_frac: f32 = 0.25;

/// 跟随目标：让游标（内容像素 `cur_px`）停在**距内容区左缘 `off_screen` 屏幕像素**处
/// （`off_screen` 由调用方按 `follow_anchor_frac × 内容区宽` 换算，可为负 → 自动贴左）；
/// 再夹在内容跨度内（装得下 → 贴左）。`view_w`/`zoom` 用于跨度上界。纯函数（单测）。
pub fn followTargetScrollX(cur_px: f32, view_w: i32, zoom: f32, off_screen: f32, content_span: i32) i32 {
    const z = @max(1e-9, zoom); // 0.01 为旧下限遗留（同 `screenToContentPx`：深缩放跟随错位）
    const raw = cur_px - off_screen / z;
    const vcw = @as(f32, @floatFromInt(view_w)) / z;
    const max_s: f32 = @max(0, @as(f32, @floatFromInt(content_span)) - vcw);
    return @intFromFloat(std.math.clamp(raw, 0, max_s));
}

/// f32 指数补间一步（帧率无关）：`tau_s` = 时间常数（秒）。`k = 1-exp(-dt/τ)`，
/// 恒不过目标、单调逼近。用于缩放补间 / 跟随滑动等一切“平滑过渡”。
pub fn glideF32(cur: f32, target: f32, dt_ns: i64, tau_s: f32) f32 {
    if (dt_ns <= 0) return cur;
    const dt: f32 = @as(f32, @floatFromInt(dt_ns)) / 1e9;
    const k: f32 = 1.0 - @exp(-dt / @max(0.001, tau_s));
    return cur + (target - cur) * k;
}

/// 跟随滑动（i32 版；τ≈0.06s）：滚动像素的指数补间。纯函数（单测）。
pub fn followGlide(cur: i32, target: i32, dt_ns: i64) i32 {
    return glideI32(cur, target, dt_ns, 0.06);
}

/// i32 指数补间（通用 τ；纵向滚动/行高等整数量的平滑过渡）。
/// **最小步长 1px**：帧长较小时指数步长 < 1px，取整后会“原地不动”（实测 bug：
/// shift+滚轮行高 ±2/档 → 单档永远不动、需连滚几档才走）。保证向目标至少走 1，
/// 既不僵死也不过冲（差 1px 时正好走到目标）。
pub fn glideI32(cur: i32, target: i32, dt_ns: i64, tau_s: f32) i32 {
    if (dt_ns <= 0 or cur == target) return cur;
    var n = @as(i32, @intFromFloat(glideF32(@floatFromInt(cur), @floatFromInt(target), dt_ns, tau_s)));
    if (n == cur) n = if (target > cur) cur + 1 else cur - 1;
    return n;
}

test "跟随目标滚动位置（游标停距内容区左缘 off_screen 处；夹在跨度内）" {
    try std.testing.expectEqual(@as(i32, 0), followTargetScrollX(50, 300, 1.0, 75, 100_000)); // 左端贴 0
    try std.testing.expectEqual(@as(i32, 925), followTargetScrollX(1000, 300, 1.0, 75, 100_000)); // 1000 - 75
    try std.testing.expectEqual(@as(i32, 99_700), followTargetScrollX(99_900, 300, 1.0, 75, 100_000)); // 右端夹住
    try std.testing.expectEqual(@as(i32, 0), followTargetScrollX(10_000, 300, 1.0, 75, 200)); // 装得下 → 贴左
    try std.testing.expectEqual(@as(i32, 350), followTargetScrollX(400, 300, 2.0, 100, 100_000)); // zoom=2：100 屏幕px = 50 内容px
    try std.testing.expectEqual(@as(i32, 1040), followTargetScrollX(1000, 300, 1.0, -40, 100_000)); // 左栏过宽 → off 为负
}

test "跟随滑动（指数逼近、不越目标）" {
    const a = followGlide(0, 100, 16_666_667);
    try std.testing.expect(a > 0 and a < 100);
    try std.testing.expectEqual(@as(i32, 100), followGlide(0, 100, 10_000_000_000)); // 极大 dt：直接到位
    const b = followGlide(200, 100, 16_666_667);
    try std.testing.expect(b < 200 and b >= 100); // 反向同理，不低于目标
    try std.testing.expectEqual(@as(i32, 42), followGlide(42, 42, 16_666_667)); // 已到 → 不动
}

test "glideF32：指数补间（单调逼近、不过目标、已到不动）" {
    const a = glideF32(0, 1, 8_333_333, 0.08);
    try std.testing.expect(a > 0 and a < 1);
    try std.testing.expectEqual(@as(f32, 1), glideF32(1, 1, 8_333_333, 0.08)); // 已到：不动
    const b = glideF32(2, 1, 8_333_333, 0.08);
    try std.testing.expect(b >= 1 and b < 2); // 反向：不低于目标
}

test "glideI32：整数补间（任意 τ；已到不动、单调逼近、最小步长 1px）" {
    try std.testing.expectEqual(@as(i32, 10), glideI32(10, 10, 8_333_333, 0.03));
    const a = glideI32(0, 100, 8_333_333, 0.03);
    try std.testing.expect(a > 0 and a < 100);
    // 亚像素步长 → 最小步长 1（行高 ±2 档单档滚动的实测死区）
    try std.testing.expectEqual(@as(i32, 1), glideI32(0, 2, 8_333_333, 0.03));
    try std.testing.expectEqual(@as(i32, -1), glideI32(0, -2, 8_333_333, 0.03));
    try std.testing.expectEqual(@as(i32, 1), glideI32(0, 1, 8_333_333, 0.03)); // 差 1 → 正好到目标，不超
}

/// 播放游标（倒三角 + 贯穿内容区的竖线）。
/// `x`：游标位置（屏幕像素）；`ruler_y`/`ruler_h`：标尺行；`bottom_y`：竖线底端。
/// 三角**矮小**（高 ≈ 标尺行一半、宽 11px）——与竖线是否相接不重要。
pub fn drawCursor(ui: *Ui, x: i32, ruler_y: i32, ruler_h: i32, bottom_y: i32, playing: bool) void {
    const col = if (playing) ui.theme.cursor_play else ui.theme.cursor_idle;
    // 竖线（贯穿内容区，先画在线下）
    if (bottom_y > ruler_y) ui.renderer.vline(x, ruler_y + ruler_h, bottom_y - ruler_y - ruler_h, col);
    // 倒三角（标尺行内，矮小）：宽 14px、高 = 标尺行一半（最小 5px）
    const tri_w: i32 = 14;
    const tri_h: i32 = @max(5, @divTrunc(ruler_h, 2));
    var i: i32 = 0;
    while (i < tri_h) : (i += 1) {
        // 线性收敛：i=0 最宽，i=tri_h-1 收为 1px（尖端）
        const half = @divTrunc(tri_w * (tri_h - 1 - i), tri_h * 2);
        ui.renderer.fillRect(x - half, ruler_y + i, half * 2 + 1, 1, col);
    }
}

// ── 测试 ──

/// 测试辅助：网格绘制到干净画布。
/// **合成刻度**（小节 96 步 / 拍 24 步）是故意的：这些用例验证的是
/// “按**像素间距**决定是否跳层”的绘制规则（与真实 U 无关），
/// 用合成刻度才能保持 96px 一小节的像素断言稳定。
/// 门槛取设置的默认值（18px）：用例断言的是**规则**，不依赖具体数值。
const grid_test_min_px: f32 = 18.0;

fn gridTestRow(fb: *r_mod.Framebuffer, theme: *const Theme, snap_steps: i32, step_w: f32, zoom: f32) void {
    gridTestRow3(fb, theme, snap_steps, step_w, zoom, grid_test_min_px, grid_test_min_px, grid_test_min_px);
}

/// 同上，但三层的阈值可分开给（验证“反序”组合也安全：不会画出两套小节线）。
fn gridTestRow3(fb: *r_mod.Framebuffer, theme: *const Theme, snap_steps: i32, step_w: f32, zoom: f32, g_snap: f32, g_beat: f32, g_bar: f32) void {
    var ren = r_mod.Renderer.init(fb);
    @memset(fb.pixels, theme.bg);
    drawTimelineGrid(&ren, theme, 0, @intCast(fb.width), 0, @intCast(fb.height), 0, 0, zoom, step_w, 96, 24, snap_steps, g_snap, g_beat, g_bar);
}

/// 某层在该缩放下**实际生效的步长**（按 `min_px` 门槛减半）。
/// **是 `drawLayer` 里那条减半循环的唯一真源**：`drawLayer` 内部与"拍线有效步长"
/// （用于网格层的层级钳制）都调它，避免两处循环各自漂移。
fn effectiveEvery(every: i32, step_px: f32, min_px: f32) i32 {
    var e: i32 = every;
    while (min_px > 0 and step_px * @as(f32, @floatFromInt(e)) < min_px and e < (1 << 20)) e *= 2;
    return e;
}

test "网格：只画所选档位（不再常显步线）；拍线/小节线常显" {
    var buf: [200 * 4]u32 = undefined;
    var fb = r_mod.Framebuffer{ .pixels = &buf, .width = 200, .height = 4 };
    const theme = Theme{};

    // 每步 1px：网格（1 步）必然过密 → 按门槛**密度减半**（不是整层消失）。
    gridTestRow(&fb, &theme, 1, 1.0, 1.0);
    const e_snap = effectiveEvery(1, 1.0, grid_test_min_px);
    const e_beat = effectiveEvery(24, 1.0, grid_test_min_px);
    try std.testing.expect(e_snap > 1); // 1px 间距必然被减半
    try std.testing.expectEqual(theme.bg, buf[1]); // 最细档不再逐步常显
    try std.testing.expectEqual(theme.grid_beat, buf[@intCast(e_beat)]); // 拍线按门槛变稀但仍在
    try std.testing.expectEqual(theme.grid_bar, buf[96]); // 小节线（数字每 1 小节）

    // 放到很大（每步 100px）：网格层不再被减半 → 逐步都画
    gridTestRow(&fb, &theme, 1, 1.0, 100.0);
    try std.testing.expectEqual(@as(i32, 1), effectiveEvery(1, 100.0, grid_test_min_px));
    try std.testing.expectEqual(theme.grid_snap, buf[100]); // step 1 → x=100
}

test "网格：与拍/小节线重合时显示粗层（覆盖式，无洞）" {
    var buf: [512 * 4]u32 = undefined;
    var fb = r_mod.Framebuffer{ .pixels = &buf, .width = 512, .height = 4 };
    const theme = Theme{};

    // 每步 4px：网格 1/4（24 步）与拍线完全重合 → 拍线覆盖网格
    gridTestRow(&fb, &theme, 24, 1.0, 4.0);
    try std.testing.expectEqual(@as(i32, 24), effectiveEvery(24, 4.0, grid_test_min_px));
    try std.testing.expectEqual(theme.grid_beat, buf[96]); // step 24 → x=96：拍线覆盖网格
    try std.testing.expectEqual(theme.grid_bar, buf[384]); // step 96 → x=384：小节线覆盖
    try std.testing.expectEqual(theme.bg, buf[48]); // step 12：既非网格也非拍

    // 网格 1/8（12 步）：非拍位置也有网格线（且不与拍线打架）
    gridTestRow(&fb, &theme, 12, 1.0, 4.0);
    try std.testing.expectEqual(@as(i32, 12), effectiveEvery(12, 4.0, grid_test_min_px));
    try std.testing.expectEqual(theme.grid_snap, buf[48]); // step 12：网格点（非拍）
    try std.testing.expectEqual(theme.grid_beat, buf[96]); // step 24：拍线覆盖
}

test "网格：**反序**组合（网格比拍线还稀）不会画出两套线——网格平时不画、放大后出现" {
    var buf: [200 * 4]u32 = undefined;
    var fb = r_mod.Framebuffer{ .pixels = &buf, .width = 200, .height = 4 };
    const theme = Theme{};

    // 每步 1px，网格阈值 40px、拍线/小节 1px（“只要细网格、别的都要密”不可能共存的那个极端）
    // → 网格减半到 64 步（64px ≥ 40），已超过拍线有效步长 24 → **整层不画**（不会在 24 的倍数以外另画梯子）
    gridTestRow3(&fb, &theme, 1, 1.0, 1.0, 40.0, 1.0, 1.0);
    try std.testing.expectEqual(@as(i32, 64), effectiveEvery(1, 1.0, 40.0));
    try std.testing.expectEqual(theme.bg, buf[64]); // 本来会画网格的位置：现在空着
    try std.testing.expectEqual(theme.grid_beat, buf[24]); // 拍线正常
    try std.testing.expectEqual(theme.grid_bar, buf[96]); // 小节线正常

    // 同样阈值，放大到每步 60px：一个最小步长就 ≥ 40 → 网格层**又出现了**
    gridTestRow3(&fb, &theme, 1, 1.0, 60.0, 40.0, 1.0, 1.0);
    try std.testing.expectEqual(theme.grid_snap, buf[60]);

    // 另一组反序：拍线比小节稀 → 拍线层不画（该位置只剩更细的网格线）
    gridTestRow3(&fb, &theme, 1, 1.0, 1.0, 1.0, 40.0, 1.0);
    try std.testing.expectEqual(theme.grid_snap, buf[24]); // 拍线被跳过，只剩网格线
    try std.testing.expectEqual(theme.grid_bar, buf[96]); // 小节线照旧
}

test "网格：过密时**密度减半**（不是整层消失，也不画成实心墙）" {
    var buf: [400 * 4]u32 = undefined;
    var fb = r_mod.Framebuffer{ .pixels = &buf, .width = 400, .height = 4 };
    const theme = Theme{};

    // 每步 1px、网格 5 步 → 必然过密 → 减半到 e 步（e 由门槛推导，不写死）
    gridTestRow(&fb, &theme, 5, 1.0, 1.0);
    const e = effectiveEvery(5, 1.0, grid_test_min_px);
    try std.testing.expect(e > 5);
    try std.testing.expect(@as(f32, @floatFromInt(e)) >= grid_test_min_px); // 减到能看清为止
    // **层级钳制**：减半后已到/超过拍线层的步长 → 网格层**整层不画**（有意的规则）。
    // 门槛变了之后两层可能正好撑到一起，此时没有网格线可查。
    const e_beat = effectiveEvery(24, 1.0, grid_test_min_px);
    if (e < e_beat) try std.testing.expectEqual(theme.grid_snap, buf[@intCast(e)]); // 留下的线
    try std.testing.expectEqual(theme.bg, buf[5]); // 被减掉的那条
}

test "中略：放得下不省略、超宽省略中间保留两边、太窄返回 null" {
    const w: [10]f32 = @splat(10); // 10 个码点、每个宽 10
    const ell: f32 = 12;

    // 放得下 → 不省略（记号：head = n、tail = 0）
    try std.testing.expectEqual(EllipsisSplit{ .head = 10, .tail = 0 }, ellipsisSplit(&w, ell, 150).?);

    // 宽 60：k=4 → 20+12+20=52≤60；k=5 → 30+12+20=62>60 → 取 k=4（头 2 尾 2）
    try std.testing.expectEqual(EllipsisSplit{ .head = 2, .tail = 2 }, ellipsisSplit(&w, ell, 60).?);
    // 头略多（与 `Acous…Drum` 风格一致）：20 码点、宽 102 时取 k=9 → head 5 / tail 4
    const w20: [20]f32 = @splat(10); // 全文 200 > 102
    try std.testing.expectEqual(EllipsisSplit{ .head = 5, .tail = 4 }, ellipsisSplit(&w20, ell, 102).?);

    // 四舍五入边界：恰好等于可用宽 → 算放得下（≤）
    try std.testing.expectEqual(EllipsisSplit{ .head = 2, .tail = 1 }, ellipsisSplit(&w, ell, 42).?);

    // 连最小形式（1+…+1 = 32）都放不下 → null（不画）
    try std.testing.expect(ellipsisSplit(&w, ell, 31) == null);
    // 单码点文本 + 放不下 → null（无“中间”可省）
    try std.testing.expect(ellipsisSplit(w[0..1], ell, 5) == null);
    try std.testing.expect(ellipsisSplit(&[_]f32{}, ell, 100) == null);
}

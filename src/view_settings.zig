//! 设置窗口（工具栏「选项」打开）：启动行为 / 帧率 / 网格密度 / 界面缩放 / 字体 / 音频。
//! 变更先落在 `SettingsDraft`（草案），点底栏「应用」才生效并置 `settings_dirty`，
//! 由 main 帧末落盘到数据目录 `settings.json`。

const std = @import("std");
const r_mod = @import("render.zig");
const Ui = @import("ui.zig").Ui;
const Rect = @import("ui.zig").Rect;
const app_mod = @import("app.zig");
const App = app_mod.App;
const util = @import("view_util.zig");
const font_info = @import("font_info.zig");
const audio_pref = @import("audio_pref.zig");
const audio_sink = @import("audio_sink.zig");
const persist = @import("persist.zig");

/// 设置项的**默认值**的 i32 形态（唯一来源 = `persist.grid_min_px_default`；
/// 控件是整数拖拽，这里转一次，不另写一份字面量）
const grid_min_px_default_i32: i32 = @intFromFloat(persist.grid_min_px_default);

const title_h: i32 = 22;
// 允许窗口缩得很小：内容区本来就能滚动，**底部“应用/取消”必须永远可见**
// （缩放调很大时逻辑屏幕很小，以前写 560 → 窗口比屏幕还高，按钮就跑出屏幕了）
const min_w: i32 = 300;
const min_h: i32 = 240;

/// 音频段小节标题：左侧 3px 强调竖条 + 主标题（正文色）+ 灰色说明（超宽自动省略）。
fn audioHead(ui: *Ui, x: i32, y: i32, max_w: i32, title: []const u8, hint: []const u8) void {
    ui.renderer.fillRect(x, y + 3, 3, 11, ui.theme.accent);
    const tw: i32 = @intFromFloat(ui.font.measure(title));
    ui.label(title, x + 9, y, ui.theme.text);
    if (hint.len > 0) ui.labelClipped(hint, x + 9 + tw + 8, y, max_w - 9 - tw - 8, ui.theme.text_dim);
}

/// 小胶囊角标（底色 + 文字，行高 16）：返回占用宽度。用于「系统默认」「使用中」「共享」等状态。
fn pill(ui: *Ui, x: i32, y: i32, text: []const u8, bg: r_mod.Color, fg: r_mod.Color) i32 {
    const tw: i32 = @intFromFloat(ui.font.measure(text));
    const w = tw + 12;
    ui.renderer.fillRect(x, y, w, 16, bg);
    ui.label(text, x + 6, y + 1, fg);
    return w;
}

/// 返回 true = 鼠标被窗口消费
pub fn draw(ui: *Ui, app: *App, w: i32, h: i32) bool {
    const sw = &app.settings_win;
    if (!sw.open) return false;
    util.menuFrameBegin(&sw.audio_backend_menu_just);
    const raw_mouse_pressed = ui.mouse_pressed;
    sw.w = std.math.clamp(sw.w, min_w, @max(min_w, w - 20));
    sw.h = std.math.clamp(sw.h, min_h, @max(min_h, h - 20));
    sw.x = std.math.clamp(sw.x, 0, @max(0, w - sw.w));
    sw.y = std.math.clamp(sw.y, 0, @max(0, h - sw.h));
    const x = sw.x;
    const y = sw.y;
    const ww = sw.w;
    const hh = sw.h;

    // ── 窗口外壳（共享 `util.windowChrome`；缩放柄 id = 9541——9521 被 toggle2 占着）──
    // 关闭 → 等同“取消”（丢弃待应用改动）
    if (util.windowChrome(ui, 9520, 9541, "设置", title_h, 24, &sw.x, &sw.y, &sw.w, &sw.h, &sw.grab_dx, &sw.grab_dy, &sw.resize_w0, &sw.resize_h0, &sw.resize_mx, &sw.resize_my, true)) {
        sw.open = false;
        app.settings_draft = null;
        return true;
    }

    // 打开时建一份**待应用副本**：所有控件只改它，点“应用”才真正生效。
    // 为什么要草案：UI 缩放如果边拖边生效，缩放变了滑块又跟着变，手感糊成一团（实测）。
    // 网格间距的“生效值 ↔ 控件值”换算只写一遍（草案初始化 + “应用”可点判断都用它）。
    const app_grid: [3]i32 = .{
        @intFromFloat(@round(app.grid_min_px_snap)),
        @intFromFloat(@round(app.grid_min_px_beat)),
        @intFromFloat(@round(app.grid_min_px_bar)),
    };
    if (app.settings_draft == null) {
        sw.ctx_grid = null; // 刚打开：清掉上次可能残留的右键菜单
        sw.audio_backend_menu_open = false;
        sw.audio_backend_menu_just = false;
        app.settings_draft = .{
            .open_last = app.settings_open_last,
            .fps = app.fps_limit,
            .fps_idle = app.fps_idle,
            .grid_min_px_snap = app_grid[0],
            .grid_min_px_beat = app_grid[1],
            .grid_min_px_bar = app_grid[2],
            .ui_scale_auto = app.ui_scale_auto,
            .ui_scale = if (app.ui_scale_auto) app.ui_scale_detected else app.ui_scale,
            .audio_backend = audio_pref.current.backend,
            .audio_exclusive = audio_pref.current.exclusive,
            .audio_buffer_frames = audio_pref.current.buffer_frames,
            .monitor_buffer_ms = app.monitor_buffer_ms,
        };
        app.settings_draft.?.setAudioDevice(audio_pref.current.deviceName());
    }
    const d = &app.settings_draft.?;
    // 下拉/其它弹层已打开时，先屏蔽内容与底栏控件，等最后把真实鼠标记还给菜单面板。
    if (sw.audio_backend_menu_open) ui.mouse_pressed = false;
    // “应用”是否可点：草案与当前生效值有差异才有意义（未改动 → 置灰）
    const dirty = d.open_last != app.settings_open_last or
        d.fps != app.fps_limit or
        d.fps_idle != app.fps_idle or
        d.grid_min_px_snap != app_grid[0] or
        d.grid_min_px_beat != app_grid[1] or
        d.grid_min_px_bar != app_grid[2] or
        d.ui_scale_auto != app.ui_scale_auto or
        (!d.ui_scale_auto and @abs(d.ui_scale - app.ui_scale) > 0.001) or
        d.audio_backend != audio_pref.current.backend or
        !std.mem.eql(u8, d.audioDevice(), audio_pref.current.deviceName()) or
        d.audio_exclusive != audio_pref.current.exclusive or
        d.audio_buffer_frames != audio_pref.current.buffer_frames or
        d.monitor_buffer_ms != app.monitor_buffer_ms;

    // ── 内容区（可滚动；底部按钮条不随之滚动）──
    // 页面总高写死在这里：加/删段时同步调（不然滚不到底）。
    const foot_h: i32 = 34;
    const content_top = y + title_h + 1;
    const content_vis: i32 = hh - title_h - 1 - foot_h;
    const total_h: i32 = sw.content_h;
    const max_scroll: i32 = @max(0, total_h - content_vis);
    if (util.hitUI(ui, x + 1, content_top, ww - 2, content_vis)) {
        // 鼠标在**输出设备列表**里**且该列表真能滚**时 → 只滚那一栏；
        // 列表内容装得下时不抢滚轮（否则明明没东西可滚却把整页锁死，用户实测不爽）。
        const in_dev = sw.device_scrollable and util.hitUI(ui, sw.device_rect[0], sw.device_rect[1], sw.device_rect[2], sw.device_rect[3]);
        if (!in_dev) sw.scroll = std.math.clamp(sw.scroll - ui.wheel * 28, 0, max_scroll);
    }
    sw.scroll = std.math.clamp(sw.scroll, 0, max_scroll);
    const saved_clip = ui.renderer.pushClip(x + 1, content_top, ww - 2, content_vis);

    // **防空点穿透**：指针不在内容区（在标题栏/底栏/窗口外）时，把这一帧的鼠标坐标
    // 挪到屏外——否则滚上去的条目虽然被裁剪得看不见，**命中判定仍然有效**，
    // 点标题栏会连带点到它（实测 bug）。拖窗口/拖缩放柄中（9520/9541）也要屏蔽。
    const pointer_in_content = util.hitUI(ui, x + 1, content_top, ww - 2, content_vis);
    const chrome_active = ui.active_id == 9520 or ui.active_id == 9541;
    const saved_mx = ui.mouse_x;
    const saved_my = ui.mouse_y;
    if (!pointer_in_content and (ui.active_id == 0 or chrome_active)) {
        ui.mouse_x = -100000;
        ui.mouse_y = -100000;
    }

    // ── 启动程序时 ──
    var yy = content_top + 12 - sw.scroll;
    ui.label("启动程序时", x + 14, yy, ui.theme.text_dim);
    if (ui.toggle2(9521, "打开上次工程", "新建空工程", d.open_last, x + 14, yy + 16, 280, 24)) {
        d.open_last = !d.open_last;
    }
    yy += 56;

    // ── 帧率（忙时上限 / 闲置）──
    // 两个推子并排：左 = 忙时（播放/拖拽/动画期间的上限），右 = 完全无事+最小化时的档位。
    // 数字本身在推子里显示（“推子 120”），右侧只补一个单位词“fps”——
    // 再重复一遍数字（旧版“推子120 120fps”）是冗余。
    // **闲置 ≤ 最高**：闲置推子的上限就是最高推子的当前值；最高往下拖时闲置跟着
    // 削峰（不削会出现“闲置比忙时还快”的怪状态），最高往上调时闲置不跟着动。
    ui.label("最高帧率", x + 14, yy, ui.theme.text_dim);
    var fps = d.fps;
    if (ui.dragNumber(9522, x + 14, yy + 16, 64, 22, &fps, 30, 360, Ui.drag_px_per_unit)) {
        d.fps = fps;
        if (d.fps_idle > d.fps) d.fps_idle = d.fps; // 闲置随最高削峰（上调不跟随）
    }
    ui.label("fps", x + 82, yy + 20, ui.theme.text);
    ui.label("闲置帧率", x + 160, yy, ui.theme.text_dim);
    var fps_idle = d.fps_idle;
    if (ui.dragNumber(9523, x + 160, yy + 16, 64, 22, &fps_idle, 30, d.fps, Ui.drag_px_per_unit)) {
        d.fps_idle = fps_idle;
    }
    ui.label("fps", x + 228, yy + 20, ui.theme.text);
    ui.label("（完全无事或最小化时降到闲置档，任何操作立即回满速）", x + 14, yy + 44, ui.theme.text_dim);
    yy += 68;

    // ── 网格（时间轴网格的最小屏上间距 × 三层）──
    // 三层各有自己的阈值（网格 / 拍线 / 小节，由细到粗），默认均 18px，**互不约束**。
    // 排序自由：“网格比拍线还稀”= 网格平时不画、放大后才出现（真实需求）——
    // 不会因此画出两套线（`drawTimelineGrid` 的层级钳制保证）；只有 1..64 范围钳制。
    // 刻度尺数字间距是**固定常量**（不影响任何线）。
    // 垂直布局（固定 68px）：标题行 / 三个数字框 / 一行条件提示。
    // “右键恢复默认”写进**标题行**（不占额外高度）；条件提示与下一段之间留 10px。
    var ttl: [96]u8 = undefined;
    const title_t = std.fmt.bufPrint(&ttl, "网格最小间距（右键恢复默认 {d}）", .{grid_min_px_default_i32}) catch "网格最小间距";
    ui.label(title_t, x + 14, yy, ui.theme.text_dim);
    {
        const gx = x + 14;
        const gy = yy + 16;
        // 三个“标签 + 数字框”横排。宽度**按字体实测**（换字体/换语言都不会顶到隔壁），
        // 框宽 32 够放 2 位数（文字居中）；整行 < 最小窗宽 300。
        const box_w: i32 = 32;
        const gap: i32 = 6;
        var name_w: f32 = 0;
        var ii: u2 = 0;
        while (ii < 3) : (ii += 1) name_w = @max(name_w, ui.font.measure(grid_layer_name(ii)));
        const item_w: i32 = @as(i32, @intFromFloat(name_w)) + gap + box_w + 10;
        const lo: i32 = @intFromFloat(util.grid_min_px_min);
        const hi: i32 = @intFromFloat(util.grid_min_px_max);
        ii = 0;
        while (ii < 3) : (ii += 1) {
            const ix = gx + @as(i32, ii) * item_w;
            const bx = ix + @as(i32, @intFromFloat(name_w)) + gap;
            const num: *i32 = switch (ii) {
                0 => &d.grid_min_px_snap,
                1 => &d.grid_min_px_beat,
                else => &d.grid_min_px_bar,
            };
            ui.label(grid_layer_name(ii), ix, gy + 4, ui.theme.text_dim);
            var v = num.*;
            if (ui.dragNumber(9531 + @as(u32, ii), bx, gy, box_w, 22, &v, lo, hi, Ui.drag_px_per_unit)) {
                num.* = v; // 各层独立（不连带其他层）
            }
            // 右键 → 「恢复默认值」（与机架/调音台同一套 `menuPanel`）
            if (util.hitUI(ui, bx, gy, box_w, 22) and ui.mouse_right_pressed) {
                sw.ctx_grid = .{ .x = ui.mouse_x, .y = ui.mouse_y, .layer = ii };
            }
        }
        // 单位画在最后一行框后
        ui.label("px", gx + 3 * item_w, gy + 4, ui.theme.text);
        // 条件提示（优先级：<3px 的极端 > 反序说明）：不禁止任何组合，只解释“为什么看不到”
        const low = @min(d.grid_min_px_snap, @min(d.grid_min_px_beat, d.grid_min_px_bar));
        if (low < 3) {
            ui.label("低于 3px 的层会糊成一片，且可能掉帧", gx, gy + 26, ui.theme.auto_takeover);
        } else if (d.grid_min_px_snap > d.grid_min_px_beat) {
            ui.label("网格比拍线稀：网格平时不画，放大才出现", gx, gy + 26, ui.theme.text_dim);
        } else if (d.grid_min_px_beat > d.grid_min_px_bar) {
            ui.label("拍线比小节稀：拍线平时不画，放大才出现", gx, gy + 26, ui.theme.text_dim);
        }
    }
    yy += 68;

    // ── 界面缩放（DPI）──
    // 上层是“自动”，下面是 5% 档位滑块（75% – 400%）。手拖滑块 = 自动取消。
    ui.label("界面缩放", x + 14, yy, ui.theme.text_dim);
    {
        if (ui.toggleSquare(d.ui_scale_auto, x + 14, yy + 18, 16)) {
            d.ui_scale_auto = !d.ui_scale_auto;
            if (d.ui_scale_auto) d.ui_scale = app.ui_scale_detected; // 勾上 = 跟随检测值
        }
        const auto_txt = if (d.ui_scale_auto) "自动（每次启动重新检测）" else "手动（用下面的倍率）";
        ui.label(auto_txt, x + 36, yy + 18, ui.theme.text);

        // 检测到的值 + 人话依据（即使不是自动模式也显示：方便用户“一键采用”）
        var db2: [160]u8 = undefined;
        const det = app.uiScaleDetail();
        const src = app.ui_scale_src.label();
        const hint = if (det.len > 0)
            std.fmt.bufPrint(&db2, "检测到 {d:.0}%（{s}：{s}）", .{ app.ui_scale_detected * 100.0, src, det }) catch ""
        else if (app.ui_scale_src == .settings)
            std.fmt.bufPrint(&db2, "使用设置中的固定值 {d:.0}%", .{app.ui_scale * 100.0}) catch ""
        else
            std.fmt.bufPrint(&db2, "未检测到缩放设置（{s}）", .{src}) catch "";
        ui.label(hint, x + 14, yy + 42, ui.theme.text_dim);

        // 5% 步进滑块：0..1 映射到 75%..400%（65 格）
        // **只改草案**：点“应用”才真正改缩放（否则拖一下就凭缩放重排，手感很差）。
        var t: f32 = (d.ui_scale - 0.75) / (4.0 - 0.75);
        if (ui.slider(9530, &t, x + 14, yy + 62, ww - 28, 20)) {
            const pct: i32 = 75 + @as(i32, @intFromFloat(@round(t * 65.0))) * 5;
            d.ui_scale = @as(f32, @floatFromInt(pct)) / 100.0;
            d.ui_scale_auto = false; // 手拖 = 改成固定值
        }
        // 刻度：100/125/150/200/300（只标个位置，不参与交互）
        for ([_]i32{ 100, 125, 150, 200, 300 }) |pct| {
            const tx = x + 14 + @as(i32, @intFromFloat((@as(f32, @floatFromInt(pct)) / 100.0 - 0.75) / (4.0 - 0.75) * @as(f32, @floatFromInt(ww - 28))));
            ui.renderer.vline(tx, yy + 84, 3, ui.theme.panel_border);
            var tb: [8]u8 = undefined;
            ui.label(std.fmt.bufPrint(&tb, "{d}", .{pct}) catch "", tx - 8, yy + 88, ui.theme.text_dim);
        }
        var vb: [40]u8 = undefined;
        const shown_pct = if (d.ui_scale_auto) app.ui_scale_detected * 100.0 else d.ui_scale * 100.0;
        ui.label(std.fmt.bufPrint(&vb, "{d:.0}%{s}", .{ shown_pct, if (d.ui_scale_auto) "（自动）" else "（待应用）" }) catch "", x + 14, yy + 104, ui.theme.text);
    }
    yy += 136;

    // ── 字体（当前实际生效的文件 + 自选）──
    ui.label("字体（当前生效）", x + 14, yy, ui.theme.text_dim);
    ui.label(font_info.active(), x + 14, yy + 16, ui.theme.text);
    if (ui.button(9525, "选择字体文件…", x + 14, yy + 36, 120, 22)) {
        app.requestPick(.{ .kind = .open, .use_ = .font_file, .title = "选择字体文件", .filter = "字体 (*.ttf;*.ttc;*.otf)|*.ttf;*.ttc;*.otf" });
    }
    if (ui.button(9526, "恢复自动", x + 140, yy + 36, 80, 22)) {
        app.setFontPath("");
        font_info.reload_requested = true;
    }
    if (ui.button(9527, "重新加载", x + 226, yy + 36, 80, 22)) {
        font_info.reload_requested = true; // 主循环帧首重跑查找（装完新字体不用重启）
    }
    ui.label("预览：中文 ABC 123 ♪ ⏵ 文件.saw", x + 14, yy + 64, ui.theme.text);
    ui.label("自动顺序：设置里的字体 → fontconfig → 系统字体名单", x + 14, yy + 82, ui.theme.text_dim);
    ui.label("→ data/fonts/ → 任意系统字体。", x + 14, yy + 96, ui.theme.text_dim);
    yy += 118;

    // ── 音频输出（改完重启生效）──
    audioHead(ui, x + 14, yy, ww - 28, "音频后端", "重启生效");
    {
        const dd_h: i32 = 24;
        const dd_x = x + 14;
        const dd_y = yy + 16;
        const dd_w: i32 = @min(@max(140, ww - 28), 260);
        sw.audio_backend_menu_anchor = .{ dd_x, dd_y, dd_w, dd_h };
        const hov = util.hitUI(ui, dd_x, dd_y, dd_w, dd_h);
        ui.renderer.fillRect(dd_x, dd_y, dd_w, dd_h, if (hov) ui.theme.item_hover else ui.theme.slider_track);
        ui.renderer.strokeRect(dd_x, dd_y, dd_w, dd_h, ui.theme.panel_border);
        var be_buf: [96]u8 = undefined;
        const be_base = audio_pref.displayLabel(d.audio_backend);
        const be_actual = app.engine.activeBackendName();
        const be_label: []const u8 = if (d.audio_backend == .auto and be_actual.len > 0)
            std.fmt.bufPrint(&be_buf, "自动（当前：{s}）", .{be_actual}) catch be_base
        else if (d.audio_backend != .auto and !app.engine.backendAvailable(d.audio_backend))
            std.fmt.bufPrint(&be_buf, "{s}（不可用）", .{be_base}) catch be_base
        else
            be_base;
        ui.labelClipped(be_label, dd_x + 8, dd_y + 5, dd_w - 28, ui.theme.text);
        util.menuArrow(ui, dd_x + dd_w - 14, dd_y + 7, ui.theme.text);
        if (hov and ui.mouse_pressed) {
            sw.audio_backend_menu_open = !sw.audio_backend_menu_open;
            if (sw.audio_backend_menu_open) {
                sw.audio_backend_menu_just = true;
                sw.audio_backend_menu_x = dd_x;
                sw.audio_backend_menu_y = dd_y + dd_h;
            }
        }
    }
    yy += 52;

    // ── 输出设备：当前后端的播放设备列表（含“系统默认”）──
    // 设备切换**立即生效**（同一后端内）；只有切换后端才需要重启
    audioHead(ui, x + 14, yy, ww - 28, "输出设备", "立即生效 · 切换时声音会中断一瞬");
    const list_x = x + 14;
    const list_y = yy + 16;
    const list_w = ww - 28;
    const list_h: i32 = 104;
    const row_h: i32 = 22;
    const devices = app.engine.playbackDevices();
    const content_h: i32 = @intCast((devices.len + 1) * @as(usize, @intCast(row_h)));
    const max_dev_scroll = @max(0, content_h - list_h);
    const device_scrollable = max_dev_scroll > 0; // 装得下就**不**接管滚轮（让整页滚）
    sw.audio_device_scroll = std.math.clamp(sw.audio_device_scroll, 0, max_dev_scroll);
    if (device_scrollable and util.hitUI(ui, list_x, list_y, list_w, list_h)) {
        sw.audio_device_scroll = std.math.clamp(sw.audio_device_scroll - ui.wheel * row_h, 0, max_dev_scroll);
    }
    ui.renderer.fillRect(list_x, list_y, list_w, list_h, ui.theme.bg);
    ui.renderer.strokeRect(list_x, list_y, list_w, list_h, ui.theme.panel_border);
    const has_scroll = content_h > list_h;
    const sb_w: i32 = if (has_scroll) 6 else 0;
    {
        const saved = ui.renderer.pushClip(list_x + 1, list_y + 1, list_w - 2 - sb_w, list_h - 2);
        defer ui.renderer.popClip(saved);
        // 实际在用的那一行（来自引擎真实状态，不是草案）：activeDevice() 空 = 系统默认
        const active_name = app.engine.activeDevice();
        const out_info = app.engine.outputInfo();
        var row: usize = 0;
        while (row < devices.len + 1) : (row += 1) {
            const ry = list_y + @as(i32, @intCast(row)) * row_h - sw.audio_device_scroll;
            if (ry + row_h <= list_y or ry >= list_y + list_h) continue;
            const dev = if (row == 0) null else devices[row - 1];
            const device_name: []const u8 = if (dev) |dv| dv.label() else "系统默认（由后端决定）";
            const selected = std.mem.eql(u8, d.audioDevice(), if (dev == null) "" else device_name);
            const hovered = util.hitUI(ui, list_x + 1, ry, list_w - 2 - sb_w, row_h);
            const bg = if (selected) ui.theme.accent else if (hovered) ui.theme.item_hover else ui.theme.bg;
            ui.renderer.fillRect(list_x + 1, ry, list_w - 2 - sb_w, row_h, bg);
            const main_col: r_mod.Color = if (selected) r_mod.rgb(240, 244, 250) else ui.theme.text;
            const dim_col: r_mod.Color = if (selected) r_mod.rgba(240, 244, 250, 200) else ui.theme.text_dim;
            // 右侧胶囊：真正在用的设备及模式（独占失败回退后只显示「使用中」）
            var text_r: i32 = list_x + list_w - 10 - sb_w;
            const is_active = out_info.sample_rate > 0 and
                (if (dev) |dv| std.mem.eql(u8, active_name, dv.label()) else active_name.len == 0);
            if (is_active) {
                const badge: []const u8 = if (out_info.exclusive) "使用中 · 独占" else "使用中";
                const badge_w: i32 = @as(i32, @intFromFloat(ui.font.measure(badge))) + 12;
                const badge_x = text_r - badge_w;
                _ = pill(ui, badge_x, ry + 3, badge, if (selected) r_mod.rgb(240, 244, 250) else r_mod.rgba(90, 170, 255, 48), if (selected) r_mod.rgb(32, 92, 160) else ui.theme.accent);
                text_r = badge_x - 8;
            }
            // 左起：设备名（主色）→「系统默认」胶囊 → 能力摘要（灰）；放不下时截断
            const text_l = list_x + 10;
            var cx: i32 = text_l;
            const name_w: i32 = @intFromFloat(ui.font.measure(device_name));
            if (cx + name_w <= text_r) {
                ui.label(device_name, cx, ry + 4, main_col);
                cx += name_w + 8;
            } else {
                ui.labelClipped(device_name, cx, ry + 4, @max(0, text_r - cx), main_col);
                cx = text_r;
            }
            if (dev) |dv| {
                if (dv.is_default and cx < text_r) {
                    const tag = "系统默认";
                    const tag_w: i32 = @as(i32, @intFromFloat(ui.font.measure(tag))) + 12;
                    if (cx + tag_w <= text_r) {
                        _ = pill(ui, cx, ry + 3, tag, if (selected) r_mod.rgba(240, 244, 250, 52) else r_mod.rgba(255, 255, 255, 18), dim_col);
                        cx += tag_w + 8;
                    }
                }
                var caps_buf: [48]u8 = undefined;
                const caps = dv.capsText(&caps_buf);
                if (caps.len > 0 and cx + 28 < text_r) {
                    ui.labelClipped(caps, cx, ry + 4, text_r - cx, dim_col);
                }
            }
            if (hovered and ui.mouse_pressed) d.setAudioDevice(if (dev == null) "" else device_name);
        }
    }
    if (has_scroll) _ = ui.scrollbarV(9529, list_x + list_w - sb_w, list_y, sb_w, list_h, &sw.audio_device_scroll, content_h, list_h);
    // 记住列表矩形 + 能不能滚（供下一帧的滚轮分流）
    sw.device_rect = .{ list_x, list_y, list_w, list_h };
    sw.device_scrollable = device_scrollable;
    // 下一行从**列表底部**算起（原写法 `yy += list_h + 8` 漏了标题行那 16px，
    // “当前：…”会压在列表最下面一行上）
    yy = list_y + list_h + 8;

    // 底部：只有后端**已生效**才说“重启后生效”（草案未提交时什么也不写）
    if (audio_pref.saved) {
        var cb: [384]u8 = undefined;
        const actual = app.engine.activeBackendName();
        if (actual.len > 0) {
            ui.label(std.fmt.bufPrint(&cb, "已保存，后端切换重启后生效（当前实际：{s}）", .{actual}) catch "已保存，后端切换重启后生效", x + 14, yy, ui.theme.text);
        } else {
            ui.label("已保存，后端切换重启后生效", x + 14, yy, ui.theme.text);
        }
    } else {
        var cb: [384]u8 = undefined;
        const selection = audio_pref.shown();
        const device = if (selection.deviceName().len == 0) "系统默认" else selection.deviceName();
        const actual = app.engine.activeBackendName();
        if (app.engine.backendFallback() and selection.backend != .auto and actual.len > 0) {
            ui.label(std.fmt.bufPrint(&cb, "请求 {s} 不可用，已回退自动 · 实际：{s} · {s}", .{ audio_pref.displayLabel(selection.backend), actual, device }) catch "", x + 14, yy, ui.theme.auto_takeover);
        } else if (selection.backend == .auto and actual.len > 0) {
            ui.label(std.fmt.bufPrint(&cb, "当前：自动（实际：{s}） · {s}", .{ actual, device }) catch "", x + 14, yy, ui.theme.text_dim);
        } else {
            ui.label(std.fmt.bufPrint(&cb, "当前：{s} · {s}", .{ audio_pref.displayLabel(selection.backend), device }) catch "", x + 14, yy, ui.theme.text_dim);
        }
    }
    yy += 16;

    // ── 延迟与缓冲（WASAPI 独占 / 每周期帧数 / 监听 FIFO；同后端内立即生效——改完点“应用”重开设备）──
    // 独占只对 WASAPI 有意义且只作用于输出；失败由引擎自动回退共享。
    audioHead(ui, x + 14, yy + 4, ww - 28, "延迟与缓冲", "立即生效 · 重开设备时声音会中断一瞬");
    yy += 22;
    if (audio_pref.backendIsWasapi(d.audio_backend)) {
        if (ui.toggleSquare(d.audio_exclusive, x + 14, yy + 2, 16)) d.audio_exclusive = !d.audio_exclusive;
        ui.label("独占模式（WASAPI）", x + 36, yy + 1, if (d.audio_exclusive) ui.theme.accent else ui.theme.text);
        const ew: i32 = @intFromFloat(ui.font.measure("独占模式（WASAPI）"));
        ui.labelClipped("声卡只给 Sawdust 用，其他程序会静音", x + 36 + ew + 8, yy + 1, x + ww - 14 - (x + 36 + ew + 8), ui.theme.text_dim);
        ui.label("独占失败自动回退共享（不会没声音）", x + 36, yy + 16, ui.theme.text_dim);
        yy += 36;
    }
    {
        const actual_kind = app.engine.activeBackendKind();
        const effective_kind: audio_pref.Backend = if (d.audio_backend == .auto or app.engine.backendFallback()) (actual_kind orelse .auto) else d.audio_backend;
        const can_buffer = audio_pref.supportsBufferFrames(d.audio_backend) and audio_pref.supportsBufferFrames(effective_kind);
        if (can_buffer) {
            // 每周期帧数：对数滑块 32..2048（低端 32/40/100 也能精确到帧；低端更容易爆音）
            ui.labelClipped("每周期帧数（对数滑块 32–2048；越短延迟越低，也越容易爆音）", x + 14, yy, ww - 28 - 62, ui.theme.text_dim);
            const def_w: i32 = 54;
            if (ui.buttonEx(9552, "默认", x + ww - 14 - def_w, yy - 3, def_w, 20, d.audio_buffer_frames == 0)) {
                d.audio_buffer_frames = 0;
            }
            yy += 18;
            const sr_show: u32 = if (app.engine.sample_rate != 0) app.engine.sample_rate else 48000;
            const cur_frames: u32 = if (d.audio_buffer_frames == 0)
                audio_pref.buffer_min
            else
                std.math.clamp(d.audio_buffer_frames, audio_pref.buffer_min, audio_pref.buffer_max);
            var t: f32 = audio_pref.bufferFramesToT(cur_frames);
            if (ui.slider(9551, &t, x + 14, yy, ww - 28, 20)) {
                d.audio_buffer_frames = audio_pref.bufferTToFrames(t);
            }
            // 对数刻度上的 2 的幂刻线（32..2048）
            {
                var k: u5 = 5;
                while (k <= 11) : (k += 1) {
                    const f: u32 = @as(u32, 1) << k;
                    const tt = audio_pref.bufferFramesToT(f);
                    const tx = x + 14 + @as(i32, @intFromFloat(tt * @as(f32, @floatFromInt(ww - 28))));
                    ui.renderer.vline(tx, yy + 20, 3, ui.theme.panel_border);
                }
            }
            var vb: [128]u8 = undefined;
            const tag = if (d.audio_buffer_frames != audio_pref.current.buffer_frames) "（待应用）" else "";
            if (d.audio_buffer_frames == 0) {
                ui.label(std.fmt.bufPrint(&vb, "默认（由设备/后端决定）{s}", .{tag}) catch "", x + 14, yy + 27, ui.theme.text);
            } else {
                const ms = @as(f32, @floatFromInt(d.audio_buffer_frames)) / @as(f32, @floatFromInt(sr_show)) * 1000.0;
                ui.label(std.fmt.bufPrint(&vb, "{d} 帧 ≈ {d:.2} ms @ {d} Hz{s}", .{ d.audio_buffer_frames, ms, sr_show, tag }) catch "", x + 14, yy + 27, ui.theme.text);
            }
            yy += 50;
        } else {
            // JACK：周期由服务端 buffer size 决定，miniaudio 的 JACK 后端会忽略客户端请求
            ui.label("每周期帧数由 JACK 服务端决定（应用内不可调）", x + 14, yy, ui.theme.text_dim);
            yy += 18;
            const info = app.engine.outputInfo();
            var jb: [128]u8 = undefined;
            if (info.sample_rate > 0 and info.period_frames > 0) {
                const ms = audio_sink.bufferLatencyMs(info.bufferFrames(), info.sample_rate);
                ui.label(std.fmt.bufPrint(&jb, "当前 JACK 周期：{d} 帧 ≈ {d:.2} ms @ {d} Hz", .{ info.period_frames, ms, info.sample_rate }) catch "", x + 14, yy, ui.theme.text);
            } else {
                ui.label("（设备未运行，当前周期不可用）", x + 14, yy, ui.theme.text_dim);
            }
            yy += 24;
        }
    }
    // 监听 FIFO 预填目标（1..100 ms）：只影响实时监听（录音干声/导出不受影响）；热更新立即生效
    {
        const def_w: i32 = 54;
        ui.labelClipped("监听缓冲（越小延迟越低，太小可能断续/爆音）", x + 14, yy, ww - 28 - 62, ui.theme.text_dim);
        if (ui.buttonEx(9553, "默认", x + ww - 14 - def_w, yy - 3, def_w, 20, d.monitor_buffer_ms == audio_pref.monitor_buffer_default_ms)) {
            d.monitor_buffer_ms = audio_pref.monitor_buffer_default_ms;
        }
    }
    yy += 18;
    var monitor_extra_y: i32 = 0;
    {
        const lo: u32 = audio_pref.monitor_buffer_min_ms;
        const hi: u32 = audio_pref.monitor_buffer_max_ms;
        const cur: u32 = std.math.clamp(d.monitor_buffer_ms, lo, hi);
        var t: f32 = @as(f32, @floatFromInt(cur - lo)) / @as(f32, @floatFromInt(hi - lo));
        if (ui.slider(9545, &t, x + 14, yy, ww - 28, 20)) {
            const ms: u32 = lo + @as(u32, @intFromFloat(@round(t * @as(f32, @floatFromInt(hi - lo)))));
            d.monitor_buffer_ms = std.math.clamp(ms, lo, hi);
        }
        for ([_]u32{ 1, 25, 50, 75, 100 }) |ms| {
            if (ms < lo or ms > hi) continue;
            const tx = x + 14 + @as(i32, @intFromFloat((@as(f32, @floatFromInt(ms - lo)) / @as(f32, @floatFromInt(hi - lo))) * @as(f32, @floatFromInt(ww - 28))));
            ui.renderer.vline(tx, yy + 20, 3, ui.theme.panel_border);
        }
        const sr_show: u32 = if (app.engine.sample_rate != 0) app.engine.sample_rate else 48000;
        const frames_show: u32 = @max(1, @as(u32, @intCast((@as(u64, sr_show) * cur) / 1000)));
        var vb: [96]u8 = undefined;
        const tag = if (d.monitor_buffer_ms != app.monitor_buffer_ms) "（待应用）" else "";
        ui.label(std.fmt.bufPrint(&vb, "{d} ms{s} ≈ {d} 帧 @ {d} Hz", .{ cur, tag, frames_show, sr_show }) catch "", x + 14, yy + 27, ui.theme.text);

        // 每周期比监听缓冲还大时：MonitorFifo 整块吞吐要求至少容纳一个周期，
        // 运行时会自动抬到周期帧数（这里提前告知，避免用户误以为还是请求的低延迟）。
        var guard_frames: u32 = app.engine.monitorPeriodFrames();
        const draft_effective: audio_pref.Backend = if (d.audio_backend == .auto)
            (app.engine.activeBackendKind() orelse .auto)
        else
            d.audio_backend;
        if (audio_pref.supportsBufferFrames(draft_effective) and d.audio_buffer_frames > 0) {
            guard_frames = @max(guard_frames, d.audio_buffer_frames);
        }
        if (guard_frames > frames_show) {
            const eff_ms = @as(f32, @floatFromInt(guard_frames)) / @as(f32, @floatFromInt(sr_show)) * 1000.0;
            var wb: [160]u8 = undefined;
            ui.labelClipped(std.fmt.bufPrint(&wb, "监听缓冲小于每周期 {d} 帧：实际自动按周期 {d:.1} ms 监听，防断续", .{ guard_frames, eff_ms }) catch "", x + 14, yy + 45, ww - 28, ui.theme.auto_takeover);
            monitor_extra_y = 16;
        }
    }
    yy += 50 + monitor_extra_y;
    {
        // 当前设备实际运行值（来自 sink.info()：周期帧数 × 周期数 = 设备缓冲）
        const info = app.engine.outputInfo();
        if (info.sample_rate > 0 and info.period_frames > 0) {
            const ms = audio_sink.bufferLatencyMs(info.bufferFrames(), info.sample_rate);
            var ax: i32 = x + 14;
            ui.label("实际", ax, yy, ui.theme.text_dim);
            ax += @as(i32, @intFromFloat(ui.font.measure("实际"))) + 6;
            ax += pill(ui, ax, yy, if (info.exclusive) "独占" else "共享", if (info.exclusive) r_mod.rgba(96, 210, 140, 46) else r_mod.rgba(90, 170, 255, 46), if (info.exclusive) ui.theme.auto_active else ui.theme.accent) + 8;
            var ab: [128]u8 = undefined;
            const seg1 = std.fmt.bufPrint(&ab, "{d} 帧/周期 × {d} 周期 = {d} 帧", .{ info.period_frames, info.periods, info.bufferFrames() }) catch "";
            ui.label(seg1, ax, yy, ui.theme.text);
            ax += @as(i32, @intFromFloat(ui.font.measure(seg1)));
            var mb: [48]u8 = undefined;
            const seg2 = std.fmt.bufPrint(&mb, " ≈ {d:.2} ms", .{ms}) catch "";
            ui.label(seg2, ax, yy, ui.theme.accent);
            ax += @as(i32, @intFromFloat(ui.font.measure(seg2)));
            var sb: [32]u8 = undefined;
            const seg3 = std.fmt.bufPrint(&sb, " @ {d} Hz", .{info.sample_rate}) catch "";
            ui.label(seg3, ax, yy, ui.theme.text_dim);
            yy += 16;
            var noted_shared = false;
            if (audio_pref.current.buffer_frames > 0 and info.period_frames != audio_pref.current.buffer_frames) {
                ui.label("实际周期与请求不同（设备/后端自行对齐；共享模式可能受系统/引擎周期限制）", x + 14, yy, ui.theme.text_dim);
                yy += 16;
                noted_shared = true;
            }
            if (!info.exclusive and audio_pref.backendIsWasapi(d.audio_backend) and !noted_shared) {
                ui.label("WASAPI 共享模式：实际周期可能被系统混音器对齐", x + 14, yy, ui.theme.text_dim);
                yy += 16;
            }
        } else {
            ui.label("音频设备未运行（实际延迟不可用）", x + 14, yy, ui.theme.text_dim);
            yy += 16;
        }
        if (app.engine.exclusiveFallback() != .none and audio_pref.backendIsWasapi(audio_pref.shown().backend)) {
            var fb: [200]u8 = undefined;
            ui.label(std.fmt.bufPrint(&fb, "独占不可用（{s}）→ 已回退共享", .{app.engine.exclusiveFallbackText()}) catch "", x + 14, yy, ui.theme.auto_takeover);
            yy += 16;
        }
    }
    // 一键复位音频段的全部选择（只改草案，点“应用”生效）
    if (ui.button(9544, "恢复默认音频设置", x + 14, yy + 2, 140, 22)) {
        d.audio_backend = .auto;
        d.setAudioDevice("");
        d.audio_exclusive = false;
        d.audio_buffer_frames = 0;
        d.monitor_buffer_ms = audio_pref.monitor_buffer_default_ms;
        app.setToast("已恢复默认音频设置（点“应用”生效）");
    }
    const reset_hint: []const u8 = if (audio_pref.supportsExclusive(.auto))
        "后端自动 · 系统默认设备 · 独占关 · 缓冲/监听默认"
    else
        "后端自动 · 系统默认设备 · 缓冲/监听默认";
    ui.label(reset_hint, x + 162, yy + 6, ui.theme.text_dim);
    yy += 30;

    // 回写内容总高：**必须与 scroll 无关**（yy 已经被 scroll 偏移过，加回来才不变），
    // 否则：滚到底 → content_h 变小 → 滚动上限变少 → 又被夹回去 → “自动回退两行”跳一下。
    // 末尾只留 ~8px 氧：值太大会出现“滚到底还多一行空白”（用户实测反馈）。
    sw.content_h = (yy - content_top) + sw.scroll + 8;

    // ── 内容区结束（恢复裁剪 + 恢复鼠标坐标）+ 底部按钮条（不随内容滚动）──
    ui.renderer.popClip(saved_clip);
    ui.mouse_x = saved_mx;
    ui.mouse_y = saved_my;
    const foot_y = y + hh - foot_h + 5;
    ui.renderer.fillRect(x + 1, y + hh - foot_h, ww - 2, foot_h - 1, ui.theme.toolbar);
    ui.label("改动需点“应用”才生效", x + 14, foot_y + 5, ui.theme.text_dim);
    if (dirty and ui.button(9538, "应用", x + ww - 172, foot_y, 76, 24)) {
        // 提交草案：缩放走 applyUiScale（立即生效 + 15 s 后不确认就回滚），其余直接写
        // 闲置随最高削峰（UI 已联动；这里兜底手改 settings.json 之类的来源）
        const open_last = d.open_last;
        const fps_want = std.math.clamp(d.fps, 30, 360);
        const fps_idle_want = std.math.clamp(d.fps_idle, 30, fps_want);
        const auto_want = d.ui_scale_auto;
        const scale_want = if (auto_want) app.ui_scale_detected else d.ui_scale;
        const be_want = d.audio_backend;
        const dev_want = d.audioDevice();
        const excl_want = if (audio_pref.supportsExclusive(be_want)) d.audio_exclusive else false;
        const buf_want = d.audio_buffer_frames;
        const monitor_want = std.math.clamp(d.monitor_buffer_ms, audio_pref.monitor_buffer_min_ms, audio_pref.monitor_buffer_max_ms);
        // 音频：后端变了 = 重启生效；同一后端内改设备 / 独占 / 缓冲帧数 = 引擎立即重开（由 main 帧末执行）。
        // 注：必须在清空草案**之前**把 `d` 里的值用完（`request*` 自己会拷贝，不会悬垂）。
        if (be_want != audio_pref.current.backend) {
            audio_pref.requestBackend(be_want);
            if (dev_want.len > 0) audio_pref.requestDevice(dev_want);
            audio_pref.requestExclusive(excl_want);
            audio_pref.requestBufferFrames(buf_want);
        } else if (!std.mem.eql(u8, dev_want, audio_pref.current.deviceName()) or
            excl_want != audio_pref.current.exclusive or
            buf_want != audio_pref.current.buffer_frames)
        {
            audio_pref.requestDevice(dev_want);
            audio_pref.requestExclusive(excl_want);
            audio_pref.requestBufferFrames(buf_want);
        }
        app.settings_open_last = open_last;
        app.fps_limit = fps_want;
        app.fps_idle = fps_idle_want;
        // 网格三层：控件已保证 1..64（拖拽自带范围、右键复位回默认值），这里直接类型转换
        app.grid_min_px_snap = @floatFromInt(d.grid_min_px_snap);
        app.grid_min_px_beat = @floatFromInt(d.grid_min_px_beat);
        app.grid_min_px_bar = @floatFromInt(d.grid_min_px_bar);
        app.ui_scale_auto = auto_want;
        app.setMonitorBufferMs(monitor_want);
        app.settings_dirty = true;
        app.settings_draft = null; // 下一帧按生效值重建 → “应用”自动变灰
        app.applyUiScale(scale_want, true); // 立即生效 + 15 s 内不确认就回滚（**不关窗**）
        return true;
    } else if (!dirty) {
        // 未改动 → 置灰（不响应点击）
        const bw: i32 = 76;
        ui.renderer.fillRect(x + ww - 172, foot_y, bw, 24, ui.theme.panel);
        ui.renderer.strokeRect(x + ww - 172, foot_y, bw, 24, ui.theme.panel_border);
        const tw: i32 = @intFromFloat(ui.font.measure("应用"));
        ui.labelCentered("应用", x + ww - 172 + @divTrunc(bw - tw, 2), foot_y, 24, ui.theme.text_dim);
    }
    if (ui.button(9539, "取消", x + ww - 90, foot_y, 76, 24)) {
        // 丢弃草案（已在预览中的缩放也回滚）
        if (app.scale_confirm != null) app.revertUiScale();
        app.settings_draft = null;
        sw.open = false;
        return true;
    }

    // 恢复真实鼠标记（菜单面板/右键菜单要用）
    ui.mouse_pressed = raw_mouse_pressed;

    // 音频后端下拉菜单（最后画，盖在内容/底栏之上；点外部收起）
    if (sw.audio_backend_menu_open) {
        var labels: [8][]const u8 = undefined;
        var enabled: [8]bool = undefined;
        var lbl_bufs: [8][96]u8 = undefined;
        var nl: usize = 0;
        const actual_name = app.engine.activeBackendName();
        for (audio_pref.options) |opt| {
            if (opt == .auto) {
                labels[nl] = if (actual_name.len > 0)
                    std.fmt.bufPrint(&lbl_bufs[nl], "自动（当前：{s}）", .{actual_name}) catch audio_pref.displayLabel(opt)
                else
                    audio_pref.displayLabel(opt);
                enabled[nl] = true;
            } else if (!app.engine.backendAvailable(opt)) {
                labels[nl] = std.fmt.bufPrint(&lbl_bufs[nl], "{s}（不可用）", .{audio_pref.displayLabel(opt)}) catch audio_pref.displayLabel(opt);
                enabled[nl] = false;
            } else {
                labels[nl] = audio_pref.displayLabel(opt);
                enabled[nl] = true;
            }
            nl += 1;
        }
        var mx = sw.audio_backend_menu_x;
        var my = sw.audio_backend_menu_y;
        var open = true;
        var menu_w: i32 = 160;
        for (labels[0..nl]) |lb| {
            menu_w = @max(menu_w, @as(i32, @intFromFloat(ui.font.measure(lb))) + 24);
        }
        const an = sw.audio_backend_menu_anchor;
        const bounds: Rect = .{ .x = 0, .y = 0, .w = ui.renderer.logicalWidth(), .h = ui.renderer.logicalHeight() };
        const hit = util.menuPanel(
            ui,
            &mx,
            &my,
            &open,
            sw.audio_backend_menu_just,
            .{ .button = .{ .x = an[0], .y = an[1], .w = an[2], .h = an[3] } },
            bounds,
            labels[0..nl],
            menu_w,
            enabled[0..nl],
        );
        sw.audio_backend_menu_x = mx;
        sw.audio_backend_menu_y = my;
        sw.audio_backend_menu_open = open;
        sw.audio_backend_menu_just = false;
        if (hit) |idx| {
            if (idx < nl) {
                const opt = audio_pref.options[idx];
                if (d.audio_backend != opt) {
                    d.audio_backend = opt;
                    d.setAudioDevice("");
                    if (!audio_pref.supportsExclusive(opt)) d.audio_exclusive = false;
                }
            }
        }
    }

    // 网格最小间距的右键菜单（恢复默认值）——画在内容/底栏之上，点外部收起
    if (sw.ctx_grid) |p0| {
        var mx = p0.x;
        var my = p0.y;
        var open = true;
        const items = [_][]const u8{"恢复默认值"};
        const bounds: Rect = .{ .x = 0, .y = 0, .w = ui.renderer.logicalWidth(), .h = ui.renderer.logicalHeight() };
        const hit = util.menuPanel(ui, &mx, &my, &open, false, .{ .cursor = {} }, bounds, &items, 120, null);
        if (hit != null) {
            // **只改草案**（点“应用”才生效）；各层独立，不需要再钳制什么
            switch (p0.layer) {
                0 => d.grid_min_px_snap = grid_min_px_default_i32,
                1 => d.grid_min_px_beat = grid_min_px_default_i32,
                else => d.grid_min_px_bar = grid_min_px_default_i32,
            }
            app.setToast("已恢复默认（点“应用”生效）");
        }
        if (hit != null or !open) sw.ctx_grid = null;
    }

    return util.inRect(ui.mouse_x, ui.mouse_y, x, y, ww, hh);
}

/// 层的显示名（细 → 粗；两字以内 → 三个数字框能并排）
fn grid_layer_name(i: u2) []const u8 {
    return switch (i) {
        0 => "网格",
        1 => "拍线",
        else => "小节",
    };
}

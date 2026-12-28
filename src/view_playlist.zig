//! 播放列表视图：时间轴 + 轨道行 + 片段编辑。

const std = @import("std");
const r_mod = @import("render.zig");
const Ui = @import("ui.zig").Ui;
const App = @import("app.zig").App;
const model = @import("model.zig");
const note_preview = @import("note_preview.zig");
const util = @import("view_util.zig");
const view_lane = @import("view_lane.zig");
const MarqueeMode = @import("app.zig").MarqueeMode;
const marqueeSelected = @import("app.zig").marqueeSelected;

/// 片段在轨道内容区的绘制矩形（x / 宽；屏幕像素，含 zoom 换算）。
/// **边缘与格子对齐**（不缩进）；起点/终点各自取整 → 并排片段严格相接、无 1px 缝。
/// 层序比较（用户拍板规则）：左端点升序；相同 → 数组序（越后越上层）。
fn clipLayerLess(clips: []const model.Clip, a: usize, b: usize) bool {
    if (clips[a].start != clips[b].start) return clips[a].start < clips[b].start;
    return a < b;
}

/// 片段命中容差（像素）：与钢琴卷帘的 `note_hit_tol_px` 同值、同思路
/// （1 步的小片段在低缩放下只有 1px，鼠标根本“站”不上去）。
const clip_hit_tol_px: i32 = 4;

/// 边缘热区在**片段体内**那侧的宽度（像素）；窄片段不用这个值，见 `clipHitMode`。
const clip_edge_px: i32 = 8;

/// `step_px`：一步的**内容像素宽**（浮点；U=96 下每步很小）。
pub fn clipXW(c: model.Clip, lane_x: i32, step_px: f32, scroll_x: i32, zoom: f32) struct { x: i32, w: i32 } {
    const x0: f32 = (@as(f32, @floatFromInt(c.start)) * step_px - @as(f32, @floatFromInt(scroll_x))) * zoom;
    const x1: f32 = (@as(f32, @floatFromInt(c.start + c.len)) * step_px - @as(f32, @floatFromInt(scroll_x))) * zoom;
    const px0 = lane_x + @as(i32, @intFromFloat(@round(x0)));
    const px1 = lane_x + @as(i32, @intFromFloat(@round(x1)));
    return .{ .x = px0, .w = @max(1, px1 - px0) };
}

/// 片段命中**分区**（左缘拉伸 / 移动 / 右缘拉伸）——与钢琴卷帘的 `noteHitMode` **同一套规则**：
///
/// - **常规宽度**（本体 ≥ `3 × clip_edge_px` = 24px）：左右各 8px 边缘热区，中间全是移动；
/// - **窄片段**（< 24px）：两道 8px 热区会重叠 → 把**命中窗口**（本体 ± 容差）**三等分**，
///   左 ⅓ = 拉左缘（改 `offset`/`trim_start`，内容头跟着折开）、中 ⅓ = 移动、右 ⅓ = 拉右缘。
fn clipHitMode(rx: i32, rw: i32, mouse_x: i32) model.ClipHitMode {
    const w = @max(1, rw);
    if (w >= 3 * clip_edge_px) {
        if (mouse_x <= rx + clip_edge_px) return .left;
        if (mouse_x >= rx + w - clip_edge_px) return .right;
        return .body;
    }
    const lo = rx - clip_hit_tol_px;
    const span = w + 2 * clip_hit_tol_px;
    const edge = @max(1, @divTrunc(span, 3));
    if (mouse_x < lo + edge) return .left;
    if (mouse_x >= lo + span - edge) return .right;
    return .body;
}

/// 鼠标处的**片段命中**（像素邻近）。返回片段下标（调用方不能再按 `(track,step)` 反查）。
///
/// 1. 鼠标**确实**落在某个片段所占的步上 → 走老的 `topmostClipAt`（叠放取顶层），
///    **既有手感与“连点轮换”零变化**；
/// 2. 否则退到像素容差：本体矩形（至少 1px）± `clip_hit_tol_px` 内取**中心最近**者，
///    等距取更上层（`clipLayerLess`）——这样 1px 宽的小片段也能 hover / 按下 / 拉边。
fn clipAtMousePx(
    app: *const App,
    mx: i32,
    step_i: i32,
    track: i32,
    lane_x: i32,
    step_px: f32,
    scroll_x: i32,
    zoom: f32,
) ?usize {
    if (model.topmostClipAt(app.clips.items, track, step_i)) |ci| return ci;
    const mxf: f32 = @floatFromInt(mx);
    var best: ?usize = null;
    var best_d: f32 = std.math.floatMax(f32);
    for (app.clips.items, 0..) |c, i| {
        if (c.track != track) continue;
        const rect = clipXW(c, lane_x, step_px, scroll_x, zoom);
        const lo: f32 = @as(f32, @floatFromInt(rect.x - clip_hit_tol_px));
        const hi: f32 = @as(f32, @floatFromInt(rect.x + rect.w - 1 + clip_hit_tol_px));
        if (mxf < lo or mxf > hi) continue;
        const d: f32 = @abs(mxf - (@as(f32, @floatFromInt(rect.x)) + @as(f32, @floatFromInt(rect.w)) * 0.5));
        if (d < best_d or (d == best_d and (best == null or clipLayerLess(app.clips.items, best.?, i)))) {
            best_d = d;
            best = i;
        }
    }
    return best;
}

/// 步 → 屏幕像素 x（**绝对**坐标：与 `clipXW` 的取整规则完全一致）
pub fn stepToPx(step: i32, lane_x: i32, step_px: f32, scroll_x: i32, zoom: f32) i32 {
    const xf: f32 = (@as(f32, @floatFromInt(step)) * step_px - @as(f32, @floatFromInt(scroll_x))) * zoom;
    return lane_x + @as(i32, @intFromFloat(@round(xf)));
}

/// 片段内**音符预览**一行的像素区间（与片段矩形相交后才返回）。
///
/// `tl_step` / `tl_len` 是**时间轴**步（= `clip.start + (note.step - clip.offset)`）。
///
/// 关键：x 必须用**绝对步**换算（`stepToPx`），**不能用** `clip_x + trunc(s*clip_w/len)`。
/// 后者用的是取整后的片段宽度，而 `clipXW` 里两条边各自 `round()`：U=3840 之后
/// 每步像素（`step_px * zoom`）不再总是整数 → `clip_w/len` 带 ±0.5px 误差，且随左端
/// 位置正负摆动 → **拖左右边缘时音符预览整体抖 ±1px**（实测反馈）。
/// 绝对换算后音符位置不包含 `clip_x`/`clip_w`，拖边缘时纹丝不动。
pub fn previewNoteSpan(tl_step: i32, tl_len: i32, clip_x: i32, clip_w: i32, lane_x: i32, step_px: f32, scroll_x: i32, zoom: f32) ?struct { x: i32, w: i32 } {
    const xs = stepToPx(tl_step, lane_x, step_px, scroll_x, zoom);
    const xe = stepToPx(tl_step + tl_len, lane_x, step_px, scroll_x, zoom);
    var w = xe - xs;
    if (w < 1) w = 1; // 极短音符缩到 0 像素时仍留一点火苗
    const x0 = @max(xs, clip_x);
    const x1 = @min(xs + w, clip_x + clip_w);
    if (x1 <= x0) return null;
    return .{ .x = x0, .w = x1 - x0 };
}

/// 样式配色（minimap / 片段色块）：按序号在色相上分布，保证相邻样式颜色可区分。
/// 静音视觉（浅灰）：轨道名与片段整体变灰
/// 片段自身静音（Ctrl+M）的灰
pub const muted_gray: r_mod.Color = r_mod.rgb(150, 150, 154);
/// **轨道静音**：比片段静音更暗（让用户一眼分辨"是自己静音了"还是"轨道静音了"）
pub const muted_gray_track: r_mod.Color = r_mod.rgb(92, 92, 96);

/// 曲线**重命名输入框的宽度**：行头列只有 90px（~6 个字），而名字存 32 字节
/// （10 汉字 ≈ 150px）→ 框窄了就会横向滚动，拖选时“看到的末尾”与映射对不上。
/// 输入框浮在最上层，本来就可以比列宽——直接给够。
const rename_box_w: i32 = 200;

pub fn patternColor(pattern: i32) r_mod.Color {
    const palette = [_]r_mod.Color{
        r_mod.rgb(90, 170, 255), // 蓝
        r_mod.rgb(120, 210, 150), // 绿
        r_mod.rgb(230, 170, 90), // 橙
        r_mod.rgb(200, 120, 210), // 紫
        r_mod.rgb(230, 120, 130), // 红
        r_mod.rgb(120, 200, 230), // 青
    };
    const idx: usize = @intCast(@mod(pattern, @as(i32, @intCast(palette.len))));
    return palette[idx];
}

/// 轨道右键菜单（重命名 / 在下方插入 / 删除）——主循环调用（同样式菜单模式）。
pub fn drawTrackCtxMenu(ui: *Ui, app: *App) void {
    const idx = app.panels.ctx_track orelse return;
    if (idx >= @as(usize, @intCast(app.playlist.view_rows))) {
        app.panels.ctx_track = null; // 目标已不存在（撤销等）→ 关闭
        return;
    }
    const items = [_][]const u8{ "重命名", "上移", "下移", "清空轨道", "删除轨道" };
    const menu_w: i32 = 150;
    var mx = app.panels.ctx_trk_x; // 固定位置（打开时快照，不跟鼠标跑）
    var my = app.panels.ctx_trk_y;
    var open = true;
    const bounds: @import("ui.zig").Rect = .{ .x = 0, .y = 0, .w = ui.renderer.logicalWidth(), .h = ui.renderer.logicalHeight() };
    // 触屏：轨道菜单行高放到 44（默认 20 太细，拇指点不准，也更容易误触相邻项）
    util.menu_item_override = if (@import("builtin").abi.isAndroid()) 44 else 0;
    const clicked = util.menuPanel(ui, &mx, &my, &open, false, .{ .cursor = {} }, bounds, &items, menu_w, null);
    util.menu_item_override = 0;
    if (clicked) |ci| {
        switch (ci) {
            0 => app.beginRenameTrack(idx, mx + 6, my + 4),
            1 => {
                // 上移：与相邻行整体交换（默认名随位置，自定义名随行）
                if (idx > 0) {
                    app.swapTrackRows(idx, idx - 1);
                    app.commitHistory("上移轨道");
                } else {
                    app.setToast("已在最上一条");
                }
            },
            2 => {
                app.swapTrackRows(idx, idx + 1);
                app.commitHistory("下移轨道");
            },
            3 => {
                if (app.trackUsage(idx) == 0) {
                    app.setToast("该轨道已是空的");
                } else {
                    // 非空：弹确认框（清空片段 + 撤销兜底；行与名字保留）
                    app.modal = .track_clear;
                    app.struct_del_req = .{ .track = idx };
                }
            },
            4 => {
                // 安卓触屏：即使空轨道也一律弹确认框（以前空轨道"点了就删"，
                // 长按菜单正好压在手指下面，抬手/轻点就把轨道删了）。
                // 桌面保持上游原样：空行直接删（下方整体上移）。
                if (@import("builtin").abi.isAndroid() or app.trackUsage(idx) != 0) {
                    app.modal = .track_delete;
                    app.struct_del_req = .{ .track_row = idx };
                } else {
                    app.removeTrackRow(idx);
                    app.commitHistory("删除轨道");
                }
            },
            else => {},
        }
        app.panels.ctx_track = null;
    } else if (!open) {
        // 点菜单外 → 关闭（`menuPanel` 已判定）
        app.panels.ctx_track = null;
    }
}

/// 播放列表落点（拖入文件用）：屏幕坐标 → (轨道行, **吸附后**的步)。
/// 不在轨道内容区 → null（标题/标尺/滚动条/轨道名列都算"不响应"）。
pub fn hitAt(app: *const App, px: i32, py: i32) ?struct { track: i32, step: i32 } {
    const g = app.playlist.geom;
    if (g.track_h <= 0) return null;
    if (px < g.lane_x or px >= g.lane_x + g.view_w) return null;
    if (py < g.tracks_y or py >= g.tracks_y + g.tracks_h) return null;
    const track = @divFloor(py - g.tracks_y + app.playlist.scroll, g.track_h);
    if (track < 0) return null;
    const step_px: f32 = util.pianoStepPx();
    const mouse_cx: f32 = @as(f32, @floatFromInt(app.playlist.scroll_x)) + @as(f32, @floatFromInt(px - g.lane_x)) / app.playlist.zoom;
    const step_i: i32 = @max(0, @as(i32, @intFromFloat(mouse_cx / step_px)));
    const snap_steps: i32 = model.snapSteps(app.playlist.snap);
    return .{ .track = track, .step = @max(0, model.snapRound(step_i, snap_steps)) };
}

pub fn draw(ui: *Ui, app: *App, x: i32, y: i32, w: i32, h: i32) void {
    // 标题：`播放列表 (Playlist) — 工程名`（与钢琴卷帘的「钢琴卷帘 — 样式 N」同格式）；
    // 新工程未命名 / 非法路径时不带后缀；脏标记 `*` 附在工程名后。
    var title_buf: [192]u8 = undefined;
    const title: []const u8 = blk: {
        const name = app.projectName() orelse break :blk "播放列表 (Playlist)";
        if (app.dirty) {
            break :blk std.fmt.bufPrint(&title_buf, "播放列表 (Playlist) — {s}*", .{name}) catch "播放列表 (Playlist)";
        }
        break :blk std.fmt.bufPrint(&title_buf, "播放列表 (Playlist) — {s}", .{name}) catch "播放列表 (Playlist)";
    };
    ui.panelTitled(x, y, w, h, title);

    // 吸附网格选择器（标题栏内，**紧挨标题文字**；与钢琴卷帘**独立**）
    const snap_menu_was_open = app.playlist.snap_menu_open;
    const title_w: i32 = @intFromFloat(ui.font.measure(title));
    const snap_btn_x: i32 = x + 6 + title_w + 12;
    var snap_clicked = false;
    if (snap_btn_x + 40 < x + w - 24) {
        snap_clicked = util.snapSelectorButton(ui, snap_btn_x, y, util.title_h, &app.playlist.snap, &app.playlist.snap_menu_open);
    }

    // 视图切换按钮（标题栏最右）：⇄ 打开钢琴卷帘（当前样式）
    if (util.viewSwitchButton(ui, x + w - 6, y, util.title_h)) {
        app.openPiano(app.sel.pattern);
    }

    // 菜单展开时的点击只归菜单：屏蔽本帧其它交互（标尺/轨道区）——
    // 必须在**任何交互处理之前**算（实测 bug：点选单条目穿透命中小节标尺，
    // 游标跳到鼠标位置）。
    const menu_click = (snap_menu_was_open or snap_clicked) and ui.mouse_pressed;

    const header_w: i32 = util.piano_header_w; // 轨道名列宽（**与钢琴窗琴键列同宽**，用户约定）
    const ruler_h: i32 = 20; // 标尺行高 = 滚动条厚度（横条高 = 纵条宽）
    const list_y = y + util.title_h;
    const list_h_full = h - util.title_h;
    // ── **自动化面板**（`docs/automation.md` §九）：与钢琴窗一致的**上下真分隔** ──
    // 先在总高度里扣出面板高度，再让 `list_h` 用剩余部分——
    // 这样标尺/轨道/横纵滚动条（含其命中区域）**全部**自动不进入面板带，
    // 不再是“盖在上面”（那样会点击穿透、滚动条滑进面板里）。
    // 上限与钢琴窗**同一个基准**：都按「轨道/音符内容区（扣掉两行标尺）」的一半来算。
    // 面板自己含一行目标切换按钮（hdr_h），所以要把这 20px 加回上限，
    // 否则用户会看到“播放列表的编辑区能拉得更高”（多出来的正好是按钮行高，实测）。
    // （按钮行高 20 已含在面板内部；上限不再额外加它）
    // **与钢琴窗走同一份布局数学**（`view_lane.layoutPanel`），高度也共用 `app.auto_panel_h`
    const lay = view_lane.layoutPanel(list_y + ruler_h * 2, list_y + list_h_full, 4, app.auto_panel_h, 60);
    const auto_h: i32 = lay.panel_h;
    // 分隔条：**与钢琴窗完全同款**——只让出自身厚度，只画这一条（不加“带子”底色）。
    // 悬停/按下都严格限制在本体内（`ui.splitterH` 已改成不外扩）→ 不会误放片段。
    // 粗细取 6px：4px 的横线视觉上明显比 4px 的竖线细，6px 才看起来等宽。
    const splitter_h: i32 = 4;
    const list_h = @max(1, list_h_full - auto_h - splitter_h);

    const main_x = x + 1;
    const main_w = w - 2 - ruler_h; // 主区宽（右侧留出滚动条列）
    const sb_x = x + w - 1 - ruler_h; // 滚动条列：□ 缺口 + 纵向滚动条
    const hsb_y = list_y; // 横向滚动条行
    const ruler_y = list_y + ruler_h; // 标尺行（右端为 □ 缺口：自然留空）
    const tracks_y = list_y + ruler_h * 2;
    const tracks_h = list_h - ruler_h * 2;

    // ── **分隔条先处理**（在一切内容之前）：认领这次按下并吃掉它，
    //    否则面板里的“点空白放片段 / 拖柱条改力度”会先吃到这一下（实测）。
    {
        const split_y0 = view_lane.layoutPanel(list_y + ruler_h * 2, list_y + list_h_full, 4, app.auto_panel_h, 60).split_y;
        _ = ui.splitterH(Ui.idOf("playlist_auto_splitter", 0), &app.auto_panel_h, split_y0, main_x, @max(1, x + w - main_x), splitter_h, 60, view_lane.layoutPanel(list_y + ruler_h * 2, list_y + list_h_full, 4, app.auto_panel_h, 60).max_h);
        app.auto_panel_h = view_lane.layoutPanel(list_y + ruler_h * 2, list_y + list_h_full, 4, app.auto_panel_h, 60).panel_h;
    }
    const lane_x = main_x + header_w;
    const view_w = @max(1, main_w - header_w); // 轨道内容可视宽度
    // 时间轴尺寸（与钢琴卷帘统一）：步 = `model.units_per_whole` 单位；
    // 像素尺度由**全音符像素**（`piano_whole_note_px`）派生 → 一小节宽随拍号变化。
    const spb: i32 = app.steps_per_bar;
    const step_px: f32 = util.pianoStepPx();
    const bar_w: i32 = util.barPx(spb); // 一小节的像素宽（未含 zoom）

    // ── 时间轴长度与缩放下限（**同一个值**，否则会出现“滑块有行程但拖不动”）──
    // 时间轴 = 内容右缘（保底 4 小节）+ 右侧 3 小节留白。
    // 缩放下限 = 视图恰好容纳整个时间轴 → 缩到底时滑块**满宽**（无假行程）。
    var max_end: i32 = 0; // 最右片段的结束步
    for (app.clips.items) |c| {
        max_end = @max(max_end, c.start + c.len);
    }
    const bars_right = @max(4, @divTrunc(max_end + spb - 1, spb)); // 向上取整到小节
    const timeline_w: i32 = (bars_right + 3) * bar_w;
    const min_content: i32 = @max(timeline_w, 1); // 滚动条时间轴下限
    const content_span: i32 = timeline_w; // 缩放拉回限制（同值）
    const dyn_zoom_min: f32 = @min(util.zoom_min_cap, @as(f32, @floatFromInt(view_w)) / @as(f32, @floatFromInt(timeline_w)));

    // 横向时间轴滚动条（minimap 语义：拖主体=平移、拖端点继续拖=延长/回缩、拖边缘=缩放）
    {
        // minimap：所有片段按位置/长度映射（颜色区分样式）；**纵向 = 轨道位置**
        // （与钢琴卷帘 minimap 同一套值域映射：保底范围 + 中点居中，
        //  这样只用了少数几轨时也能看出轨道的层次）
        var mini_buf: [256]Ui.MiniBlock = undefined;
        var nmini: usize = 0;
        var min_track: i32 = 127;
        var max_track: i32 = 0;
        for (app.clips.items) |c| {
            min_track = @min(min_track, c.track);
            max_track = @max(max_track, c.track);
        }
        const track_range = model.rangeMap(min_track, max_track, 8); // 保底 8 轨高
        for (app.clips.items) |c| {
            if (nmini >= mini_buf.len) break;
            mini_buf[nmini] = .{
                // 步 → 内容像素（与时间轴同一尺度：step_px）
                .pos = @as(i32, @intFromFloat(@as(f32, @floatFromInt(c.start)) * step_px)),
                .len = @as(i32, @intFromFloat(@as(f32, @floatFromInt(c.len)) * step_px)),
                .kind = .note,
                // 纵向 = 轨道位置：**不反向**——播放列表是 track 0 在最上
                .y = track_range.yOf(c.track),
                .color = patternColor(c.pattern),
            };
            nmini += 1;
        }
        // 防误触：滑块外的单击 / 滚动条上的滚轮 = 移动"一个当前网格"（Ctrl+单击才是直接定位）
        // 注：步进像素不可为 0（最细网格 1 步 = 0.125 px）→ 兜底 4px
        ui.scrollbar_nudge = @max(4, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(model.snapSteps(app.playlist.snap))) * util.pianoStepPx()))));
        ui.scrollbar_target = &app.playlist.scroll_x_target; // 步进走补间（拖动仍直接写 scroll_x）
        _ = ui.scrollbarTimelineEx(8, x + 1, hsb_y, w - 2, ruler_h, &app.playlist.scroll_x, min_content, &app.playlist.zoom, view_w, dyn_zoom_min, util.zoom_max, bars_right < util.overhang_map_limit, .{ .blocks = mini_buf[0..nmini] });
    }
    ui.renderer.hline(x + 1, ruler_y, w - 2, ui.theme.panel_border);

    // 横向缩放：内容坐标 → 屏幕坐标（本帧最终值；缩放块之后捕获）
    const zoom: f32 = app.playlist.zoom;
    const bar_ws: f32 = @as(f32, @floatFromInt(bar_w)) * zoom; // 屏幕上的小节宽
    const scroll_s: f32 = @as(f32, @floatFromInt(app.playlist.scroll_x)) * zoom; // 屏幕上的滚动量

    // 鼠标 x → 全局步（**吸附到当前网格**；标尺/循环拖动共用——
    // 必须在任何使用点之前定义）
    const pl_snap: i32 = model.snapSteps(app.playlist.snap);
    const playlistMouseStepSnap = struct {
        fn f(mx: i32, lx: i32, scroll_x: i32, zm: f32, step_px_v: f32, snap: i32) i32 {
            const px: f32 = @as(f32, @floatFromInt(scroll_x)) + @as(f32, @floatFromInt(mx - lx)) / zm;
            const raw: i32 = @max(0, @as(i32, @intFromFloat(px / step_px_v)));
            return @max(0, model.snapRound(raw, snap));
        }
    }.f;

    // 小节标尺（随横向滚动与缩放；只画在轨道内容区上方）
    ui.renderer.fillRect(main_x, ruler_y, main_w, ruler_h, ui.theme.toolbar);
    {
        const saved = ui.renderer.pushClip(lane_x, ruler_y, view_w, ruler_h);
        defer ui.renderer.popClip(saved);
        var bar: i32 = @divFloor(app.playlist.scroll_x, bar_w) + 1;
        // 小节数字**分级渲染**（标签太密→按 2 的幂抽稀：1/2/4/8…）
        // 分级阈值跟小节线走（数字永远长在小节线上）
        const label_step: i32 = util.barLabelEveryBars(bar_ws, app.grid_min_px_bar);
        while (true) : (bar += 1) {
            const bx = lane_x + @as(i32, @intFromFloat(@as(f32, @floatFromInt(bar - 1)) * bar_ws - scroll_s));
            if (bx > main_x + main_w) break;
            if (@mod(bar - 1, label_step) != 0) continue;
            // 只画数字标记（小节线在内容区已有，标尺行保持干净）。
            // 若将来想加回刻度线，在此处加：
            //   ui.renderer.fillRect(bx, ruler_y, 1, ruler_h, ui.theme.grid_bar);
            var buf: [8]u8 = undefined;
            const t = std.fmt.bufPrint(&buf, "{d}", .{bar}) catch "";
            ui.label(t, bx + 3, ruler_y + 1, ui.theme.text_dim);
        }
        // 循环区域（标尺行部分；轨道区部分在轨道行之后叠加）。
        // 本视图时间轴**始终是全局步**，所以直接看 `loop_song`（不看当前模式）；
        // 拖动中优先显示实时预览（首次设置区域也能看到预览）
        {
            var lo: i32 = 0;
            var hi: i32 = 0;
            var show = false;
            if (app.playback.loop_drag_from) |df| {
                // **按当前网格步进**（与松手时一致）
                const cur_step = playlistMouseStepSnap(ui.mouse_x, lane_x, app.playlist.scroll_x, zoom, step_px, pl_snap);
                lo = @min(df, cur_step);
                hi = @max(df, cur_step);
                show = hi > lo;
            } else if (app.playback.loop_song) |lr_in| {
                lo = lr_in[0];
                hi = lr_in[1];
                show = hi > lo;
            }
            if (show) {
                const x0 = lane_x + @as(i32, @intFromFloat(@as(f32, @floatFromInt(lo)) * step_px * zoom - scroll_s));
                const x1 = lane_x + @as(i32, @intFromFloat(@as(f32, @floatFromInt(hi)) * step_px * zoom - scroll_s));
                const tint = (@as(u32, 40) << 24) | (ui.theme.note_selected & 0x00FFFFFF);
                ui.renderer.fillRect(x0, ruler_y, x1 - x0, ruler_h, tint);
                ui.renderer.vline(x0, ruler_y, ruler_h, ui.theme.note_selected);
                ui.renderer.vline(x1, ruler_y, ruler_h, ui.theme.note_selected);
            }
        }
    }

    ui.renderer.vline(sb_x, ruler_y, ruler_h, ui.theme.panel_border); // □ 缺口左边界
    ui.renderer.vline(lane_x, ruler_y, ruler_h, ui.theme.panel_border); // 轨道名列分界（标尺行）
    ui.renderer.hline(x + 1, tracks_y, w - 2, ui.theme.panel_border);

    // 地图行数（**推导跨度**：max(最短行程 128, 内容下缘 + 1 + 3 行留白)；与横向“保底 4 小节 + 3 留白”对称）。
    // 滚动条/滚轮/缩放以它为准；**悬空**（滚动越出地图）只影响滚动位置，不改地图。
    const map_rows: i32 = app.trackCount();

    // 缩放下限 = 视图恰好容纳整个行轴（与横向 `dyn_zoom_min` 同构）：缩到底时行轴恰好
    // 填满视口——不露白、无假行程；只当“刹车”不反向顶大。
    const zoom_min_h: i32 = @min(util.zoomOutFloor(util.track_h_min, util.track_h_max, tracks_h, @intCast(map_rows)), app.playlist.track_h);

    // □ 缺口：按住上下拖 = 轨道行高缩放（方块本身固定不动；视口中心内容保持不动）
    // 悬空状态下缩放：只按新地图重钳下界、**悬空量保留**（不把视口拽回地图）
    {
        const old_h = app.playlist.track_h;
        if (ui.zoomSquare(12, sb_x, ruler_y, ruler_h, &app.playlist.track_h, zoom_min_h, util.track_h_max, 2) and app.playlist.track_h != old_h) {
            const old_content: i32 = map_rows * old_h;
            const content_h_new: i32 = map_rows * app.playlist.track_h;
            const over: i32 = @max(0, app.playlist.scroll - @max(0, old_content - tracks_h));
            const anchored = Ui.zoomAnchoredScroll(app.playlist.scroll, tracks_h, old_h, app.playlist.track_h, content_h_new);
            app.playlist.scroll = anchored + over;
        }
    }

    // 行高必须在 □ 缩放块**之后**捕获：否则本帧会用「旧行高 + 新滚动偏移」绘制，
    // 每步缩放都会跳一帧（实测明显上下跳变），下一帧才恢复。
    const track_h: i32 = app.playlist.track_h;

    // 几何写回（拖入文件的落点换算用；与绘制同一套坐标）
    app.playlist.geom = .{ .lane_x = lane_x, .tracks_y = tracks_y, .view_w = view_w, .tracks_h = tracks_h, .track_h = track_h };
    // 可见行数（“行轴无限延伸”的可视化）：行照常铺到视口底——**悬空时视口下方的行
    // 也是真行**（可放置 → 地图立即扩张）。右键菜单/重命名的边界守卫读 `view_rows` 快照。
    const rows_draw: i32 = @max(map_rows, @divTrunc(app.playlist.scroll + tracks_h + track_h - 1, @max(1, track_h)));
    app.playlist.view_rows = rows_draw;

    // 样式音域统计（**内容不变就不重算**：`notes_ver` 门控）：片段预览的纵向映射用
    // （避免片段循环里重复扫全量音符）。
    // **按实际样式数**复用 App 缓冲（原为 `[max_patterns]` 栈数组——上限放到十亿级后
    // 不能预分配；成本完全按真实用量）。
    const pat_stat = app.ensurePatStats(app.pattern_items.items.len);
    if (app.pat_stats_ver != app.notes_ver or app.pat_stats_len != pat_stat.len) {
        app.pat_stats_ver = app.notes_ver;
        app.pat_stats_len = pat_stat.len;
        for (pat_stat) |*s| s.* = .{};
        for (app.notes.items) |n| {
            if (n.pattern < 0) continue;
            const pi: usize = @intCast(n.pattern);
            if (pi >= pat_stat.len) continue;
            pat_stat[pi].has_notes = true;
            pat_stat[pi].min_pitch = @min(pat_stat[pi].min_pitch, n.pitch);
            pat_stat[pi].max_pitch = @max(pat_stat[pi].max_pitch, n.pitch);
        }
    }

    // 轨道行（裁剪：滚动时不画出边界）
    {
        const saved = ui.renderer.pushClip(main_x, tracks_y, main_w, tracks_h);
        defer ui.renderer.popClip(saved);

        // 跳过不可能可见的行（行轴无上限，滚动很远时避免从 0 逐行空转）
        var i: usize = @intCast(@max(0, @divTrunc(app.playlist.scroll, @max(1, track_h))));
        var ty = tracks_y - app.playlist.scroll + @as(i32, @intCast(i)) * track_h;
        while (i < @as(usize, @intCast(rows_draw))) : (i += 1) {
            if (ty + track_h > tracks_y and ty < tracks_y + tracks_h) {
                const selected = app.sel.track == @as(i32, @intCast(i));
                // **命中框夹到可见轨道区**：行可能只露出一半（下半被自动化面板盖住）
                // ——绘制已由 pushClip 裁过，但 `listItem/toggleSquare` 的命中框是全行高：
                // 不夹的话“点自动化行头列”会穿透选中轨道头（实测 bug）。
                const vy0 = @max(ty, tracks_y);
                const vy1 = @min(ty + track_h, tracks_y + tracks_h);
                const in_row = vy1 > vy0 and ui.hitRect(main_x, vy0, header_w, vy1 - vy0);
                // 轨道名（左列；底色加深与内容区区分）
                // 注：Ctrl 按下时不响应（让位给“按行框选”——起点在轨道名列的手势）
                const muted = app.trackMuted(i);
                // 静音方形开关（名字右侧；开=绿/关=灰）——点它切换，不点名字
                const btn_sz: i32 = @min(track_h - 2, @max(12, @as(i32, @intFromFloat(ui.font.lineHeight()))));
                const btn_x: i32 = main_x + header_w - btn_sz - 4;
                const btn_y: i32 = ty + @divTrunc(track_h - btn_sz, 2);
                const over_mute = in_row and util.inRect(ui.mouse_x, ui.mouse_y, btn_x, btn_y, btn_sz, btn_sz);
                // 只用来画（返回值不再信：命中由 `in_row` 决定）
                _ = ui.listItem(3000 + i, app.trackName(i), main_x, ty, header_w, track_h, selected, i % 2 == 1, ui.theme.bg, if (muted) muted_gray else null);
                if (in_row and !over_mute and !ui.mods_ctrl and ui.mouse_pressed) {
                    app.sel.track = @intCast(i);
                }
                // 静音方块：**每帧都画**——它是常显状态（蓝=发声/灰=静音），不是 hover 提示。
                // `toggleSquare` 里同时“画 + 判点击”，所以**绝不能**塞进 `and` 的短路里：
                // 曾经写成 `if (in_row and ui.toggleSquare(...))` → 鼠标不在该行就不画 →
                // 开关变成“鼠标悬停才出现”（实测回归）。
                const mute_clicked = ui.toggleSquare(!muted, btn_x, btn_y, btn_sz);
                if (in_row and mute_clicked) {
                    app.setTrackMuted(i, !muted);
                    app.commitHistory(if (!muted) "静音轨道" else "取消静音轨道");
                }
                // 右键轨道头 → 重命名/清空菜单（位置快照；与样式右键同一模式）
                // Ctrl+Shift+右键 是“框选剔除”（也允许从轨道名列起手）→ 不弹菜单
                if (in_row and ui.mouse_right_pressed and !(ui.mods_ctrl and ui.mods_shift) and
                    util.inRect(ui.mouse_x, ui.mouse_y, main_x, ty, header_w, track_h))
                {
                    app.panels.ctx_track = i;
                    // 触屏：菜单挪到手指右侧（否则第一项就压在指尖下，误触即中）
                    if (comptime @import("builtin").abi.isAndroid()) {
                        app.panels.ctx_trk_x = main_x + header_w + 12;
                        app.panels.ctx_trk_y = ui.mouse_y - 8;
                    } else {
                        app.panels.ctx_trk_x = ui.mouse_x;
                        app.panels.ctx_trk_y = ui.mouse_y;
                    }
                }
                // 轨道内容区（背景 + 网格）
                const lane_bg = if (i % 2 == 1) ui.theme.item_alt else ui.theme.panel;
                ui.renderer.fillRect(lane_x, ty, view_w, track_h, lane_bg);
                // 网格线（与钢琴卷帘共用 `util.drawTimelineGrid`：网格层（= 当前量化档位）/
                // 拍线/小节线，各自按密度门槛独立显隐；U=96 对齐）
                util.drawTimelineGrid(
                    &ui.renderer,
                    &ui.theme,
                    lane_x,
                    view_w,
                    ty,
                    track_h,
                    lane_x,
                    app.playlist.scroll_x,
                    zoom,
                    @as(f32, @floatFromInt(bar_w)) / @as(f32, @floatFromInt(spb)), // 步宽（浮点：80/96≈0.833）
                    spb,
                    model.stepsPerBeat(app.time_den),
                    model.snapSteps(app.playlist.snap), // 播放列表**独立**的吸附档位
                    app.grid_min_px_snap, // 三层的最小屏上间距（设置项）
                    app.grid_min_px_beat,
                    app.grid_min_px_bar,
                );
                // 行分隔线：必须在片段**之前**绘制——
                // 否则它（画在 ty+track_h-1）会盖住片段底边的亮色描边（只有上/左/右亮、下不亮）。
                ui.renderer.hline(main_x, ty + track_h - 1, main_w, ui.theme.panel_border);
                // 已放置的样式片段（裁剪到轨道内容区——左滚时不会盖住轨道名列）
                {
                    const saved_clips = ui.renderer.pushClip(lane_x, ty, view_w, track_h);
                    defer ui.renderer.popClip(saved_clips);
                    const row_muted = app.trackMuted(i);
                    // 层级（用户拍板）：按左端点升序绘制（越靠右越上层）；左端相同 → 数组序。
                    // 暂存下标表排序（片段数小；表跨帧复用，见 `PlaylistState.draw_order`）。
                    app.playlist.draw_order.clearRetainingCapacity();
                    for (app.clips.items, 0..) |c0, ci0| {
                        // 拖动/拉伸预览优先：预览可能改了轨道，要归到**目标行**绘制
                        const eff = app.previewClipAt(ci0) orelse c0;
                        if (eff.track == @as(i32, @intCast(i))) {
                            app.playlist.draw_order.append(app.allocator, ci0) catch {};
                        }
                    }
                    std.mem.sort(usize, app.playlist.draw_order.items, app.clips.items, clipLayerLess);
                    for (app.playlist.draw_order.items) |ci| {
                        const clip = app.previewClipAt(ci) orelse app.clips.items[ci];
                        const rect = clipXW(clip, lane_x, step_px, app.playlist.scroll_x, zoom);
                        const clip_x = rect.x;
                        const clip_w = rect.w;
                        if (clip_x + clip_w < lane_x or clip_x > lane_x + view_w) continue;
                        // 录制中的临时片段（红框 + 时长；不画“音频缺失”）
                        const is_rec = app.isRecordingClip(ci);
                        const base = if (is_rec)
                            ui.theme.record
                        else if (row_muted)
                            muted_gray_track
                        else if (clip.muted)
                            muted_gray
                        else
                            patternColor(clip.pattern); // 轨道静音=更暗的灰；片段静音=灰；**录制中=录音红**
                        // 静音片段内的**前景**（音符缩略图 / 波形 / 名字）：
                        // 未选中用深灰（“看就知道不响”，用户认可）；
                        // **选中时提亮一档**——否则“深灰底 + 橙色叠加”下几乎看不见（实测反馈）。
                        const inner_col = if (row_muted and clip.selected) muted_gray else base; // 只有轨道静音需要提亮
                        const wave_col = if (row_muted or clip.muted) inner_col else ui.theme.waveform;
                        const text_col = if (row_muted or clip.muted) inner_col else ui.theme.text;
                        // 底色 = 样式色（32% 不透明）+ 描边 = 样式色全亮；
                        // 选中片段：额外叠加橙色高亮（框选/批量操作的视觉反馈）
                        //
                        // **细线特例（≤2px——即描边会被跳过的宽度）**：整条用亮色画，
                        // “线本身就是边框”（用户拍板 A 方案）；选中的细线用主题的
                        // 选中橙亮色（`theme.note_selected`，缩小时选中态不丢）。
                        const thin = clip_w <= 2;
                        if (thin) {
                            const line_color = if (clip.selected) ui.theme.note_selected else base;
                            ui.renderer.fillRect(clip_x, ty, @max(1, clip_w), track_h, line_color);
                        } else {
                            const fill = (@as(u32, 80) << 24) | (base & 0x00FFFFFF);
                            ui.renderer.fillRect(clip_x, ty, clip_w, track_h, fill);
                            if (clip.selected) {
                                // 只有**轨道静音**（整体很暗）才换暗橙——深灰底 + 亮橙会混成“橙灰”；
                                // **片段自身静音**（底是中灰 150，叠加后仍然耐看）保持原来的亮橙 24%。
                                const sel_color = if (row_muted) r_mod.rgb(150, 96, 28) else ui.theme.note_selected;
                                const sel_alpha: u32 = if (row_muted) 90 else 60;
                                const sel_fill = (sel_alpha << 24) | (sel_color & 0x00FFFFFF);
                                ui.renderer.fillRect(clip_x, ty, clip_w, track_h, sel_fill);
                            }
                        }

                        // 片段左上角名称区高度（放不下就不占位；阈值放宽到 30px——
                        // 实测反馈：“片段缩短后名字过早消失”）
                        const label_h: i32 = if (clip_w >= 30 and track_h >= 26) 13 else 0;
                        // 音频片段：画波形（替代音符预览；预览走 trim 区间）
                        if (clip.isAudio()) {
                            if (!thin) {
                                if (is_rec) {
                                    // 录音中：红框 + 已录时长（**不碰**音频缺失/导入进度分支）
                                    ui.renderer.strokeRect(clip_x, ty, clip_w, track_h, ui.theme.record);
                                    if (clip_w >= 40) {
                                        const sr_f: f32 = @floatFromInt(@max(app.params.sample_rate, 1));
                                        const secs: f32 = @as(f32, @floatFromInt(app.recordedFrames())) / sr_f;
                                        var rbuf: [48]u8 = undefined;
                                        const rtxt = std.fmt.bufPrint(&rbuf, "● 录音 {d:.1}s", .{secs}) catch "● 录音";
                                        const ly = if (label_h > 0) ty + 4 else ty + 3;
                                        ui.labelClipped(rtxt, clip_x + 6, ly, clip_w - 12, ui.theme.record);
                                    }
                                } else if (app.audioStyleAsset(@intCast(clip.audio_style))) |asset| {
                                    const total: i32 = @intCast(asset.data.frame_count);
                                    if (total > 0 and asset.peaks.len > 0) {
                                        // **原生尺度**（不压缩）：clip = 整段音频的切片——
                                        // 每像素 = (1/step_px) 步 × 每步帧数；超出音频即空
                                        const ts: i64 = clip.trim_start;
                                        const fps_f: f64 = @floatFromInt(app.framesPerStep());
                                        const mid = ty + @divTrunc(track_h, 2);
                                        const half: f32 = @as(f32, @floatFromInt(track_h)) * 0.4;
                                        const peak_frames: i32 = @intCast(@max(@as(u32, 1), asset.peak_frames));
                                        var px: i32 = 0;
                                        while (px < clip_w) : (px += 1) {
                                            const pxps: f64 = @as(f64, step_px) * @as(f64, zoom);
                                            const spd_f: f64 = std.math.clamp(@as(f64, app.audioStyleSpeed(clip)), 0.25, 4.0);
                                            // 引擎帧域 → 原生帧域（ratio = 原生/引擎；峰值桶按原生帧）
                                            const fr_i: i64 = @as(i64, @intFromFloat((@as(f64, @floatFromInt(ts)) + @as(f64, @floatFromInt(px)) / @max(1e-6, pxps) * fps_f * spd_f) * @as(f64, asset.data.ratio)));
                                            if (fr_i >= total) break;
                                            const fr: i32 = @intCast(fr_i);
                                            const bi: usize = @min(asset.peaks.len - 1, @as(usize, @intCast(@divTrunc(fr, peak_frames))));
                                            const pk = asset.peaks[bi];
                                            const y0: i32 = mid - @as(i32, @intFromFloat(pk.max * half));
                                            const y1: i32 = mid - @as(i32, @intFromFloat(pk.min * half));
                                            ui.renderer.vline(clip_x + px, y0, @max(1, y1 - y0), wave_col);
                                        }
                                        // 名称：与音符片段**同一位置/风格**（无底色标签——用户拍板）
                                        if (label_h > 0) {
                                            const sidx: usize = @intCast(clip.audio_style);
                                            if (sidx < app.audio_styles.items.len) {
                                                ui.labelClipped(app.audio_styles.items[sidx].name, clip_x + 6, ty + 4, clip_w - 12, text_col);
                                            }
                                        }
                                    }
                                } else {
                                    // 异步导入中（P2）：斜纹占位 + 百分比；真·缺失才写“音频缺失”
                                    if (app.styleImportProgress(@intCast(clip.audio_style))) |p| {
                                        var sx: i32 = 0;
                                        // 斜纹（45°；间距 6px，直接画竖段近似）
                                        while (sx < clip_w) : (sx += 6) {
                                            ui.renderer.vline(clip_x + sx, ty + 2, @max(1, track_h - 4), ui.theme.panel_border);
                                        }
                                        const pct: i32 = @intFromFloat(@round(p * 100.0));
                                        var pbuf: [16]u8 = undefined;
                                        const ptxt = std.fmt.bufPrint(&pbuf, "载入 {d}%", .{pct}) catch "载入";
                                        if (label_h > 0) {
                                            ui.labelClipped(ptxt, clip_x + 6, ty + 4, clip_w - 12, ui.theme.text_dim);
                                        } else if (clip_w >= 40) {
                                            ui.labelClipped(ptxt, clip_x + 3, ty + 3, clip_w - 6, ui.theme.text_dim);
                                        }
                                    } else {
                                        ui.labelClipped("（音频缺失）", clip_x + 4, ty + 3, clip_w - 8, ui.theme.danger);
                                    }
                                }
                            }
                            continue;
                        }

                        // ── 片段内音符预览（minimap 风格）──
                        // 只画“片段可见窗口”（offset..offset+len）内的音符；
                        // 纵向用该样式的音域映射（与三处 minimap 同一规则）
                        // 横向不用内缩矩形——直接与片段矩形求交（见 `previewNoteSpan`）
                        const inner_y = ty + 2 + label_h;
                        const inner_h = @max(2, track_h - 4 - label_h);
                        {
                            const pi: usize = @intCast(@max(0, clip.pattern));
                            // 细线（≤2px）跳过预览：亮点不可见，且省一遍全量音符扫描
                            if (!thin and clip.pattern >= 0 and pi < pat_stat.len and pat_stat[pi].has_notes) {
                                const range = model.rangeMap(pat_stat[pi].min_pitch, pat_stat[pi].max_pitch, 12);
                                const win_lo = clip.offset;
                                const win_steps: i32 = @max(1, clip.len);
                                // 画**全部**乐器、全部音符（**不做“画满 N 个就停”的截断**）。
                                // 实测 bug：旧版有 `drawn >= 64` 截断——多乐器共用一个大样式时，
                                // 数组顺序靠前的那个乐器往往就占满 64 个名额（实测工程：样式 3578 个
                                // 音符，前 64 个全属同一个乐器）——预览看起来“只显示单个乐器的音符”。
                                // 性能：走**共用桶索引**（`note_preview.forEachInWindow`）——
                                // 旧实现每个片段都 `for (app.notes.items)` 全量扫（O(片段数 × N)），
                                // 现在只遍历覆盖“片段可见窗口”的几个时间桶。
                                {
                                    const Ctx = struct {
                                        clip: model.Clip,
                                        clip_x: i32,
                                        clip_w: i32,
                                        lane_x: i32,
                                        step_px: f32,
                                        scroll_x: i32,
                                        zoom: f32,
                                        win_lo: i32,
                                        win_steps: i32,
                                        inner_y: i32,
                                        inner_h: i32,
                                        inner_col: r_mod.Color,
                                        range: model.RangeMap,
                                        ui: *Ui,
                                    };
                                    const ctx = Ctx{
                                        .clip = clip,
                                        .clip_x = clip_x,
                                        .clip_w = clip_w,
                                        .lane_x = lane_x,
                                        .step_px = step_px,
                                        .scroll_x = app.playlist.scroll_x,
                                        .zoom = zoom,
                                        .win_lo = win_lo,
                                        .win_steps = win_steps,
                                        .inner_y = inner_y,
                                        .inner_h = inner_h,
                                        .inner_col = inner_col,
                                        .range = range,
                                        .ui = ui,
                                    };
                                    note_preview.forEachInWindow(app, clip.pattern, null, win_lo, win_lo + win_steps, ctx, struct {
                                        fn cb(c: Ctx, a: *const App, ni: usize) void {
                                            const n = a.notes.items[ni];
                                            const rel = n.step - c.win_lo;
                                            if (rel >= c.win_steps or rel + n.len <= 0) return; // 不在可见窗口
                                            const span = previewNoteSpan(c.clip.start + rel, n.len, c.clip_x, c.clip_w, c.lane_x, c.step_px, c.scroll_x, c.zoom) orelse return;
                                            const y_norm = c.range.yOf(n.pitch);
                                            const ny = c.inner_y + c.inner_h - 2 - @as(i32, @intFromFloat(y_norm * @as(f32, @floatFromInt(c.inner_h - 2))));
                                            c.ui.renderer.fillRect(span.x, ny, span.w, 2, c.inner_col);
                                        }
                                    }.cb);
                                }
                            }
                        }

                        // 描边只在“不会被填充满”时才画（与钢琴卷帘音符同一规则）：
                        // 极窄的片段描边会把填充完全包成灰色。
                        if (clip_w > 2) ui.renderer.strokeRect(clip_x, ty, clip_w, track_h, base);
                        if (clip.selected and clip_w > 2) ui.renderer.strokeRect(clip_x, ty, clip_w, track_h, ui.theme.note_selected);
                        // **锚片段高亮：SONG 与 PAT 都画**——它回答“切到 PAT 后游标会以
                        // 哪个片段为参照”（游标在它里面 → 保位；不在 → 回样式开头）。
                        // 只在 PAT 画的话，用户切模式前无从预判（用户提出）。
                        // 规则：锚 = “该样式最近点/双击的片段”（无快照 → 该样式最左）；
                        // 颜色用近白（`theme.text`）、且内缩 1px，原因两个：
                        // 1) `theme.accent` 与样式1 的片段色是**同一个蓝**（`patternColor(0)`）
                        //    → 画在蓝片段上等于没画（用户反馈：“和本来就是蓝色的片段叠
                        //    在一起根本看不出来”）；
                        // 2) 它原先与选中环**同一个矩形**且后画 → 把橙色选中环整个盖掉，
                        //    于是“选中”在 PAT 模式里没有任何可见反馈。
                        // 现在：外圈橙 = 选中，内圈白 = 锚，两个同时可见。
                        // SONG 模式只在**用户真的点过/双击过片段**（有锚快照）时才画——
                        // 否则它只是“该样式最左片段”的默认落点，启动时就凭空多一圈没来由的白环。
                        // （PAT 模式总是画：那里的默认落点就是真实映射目标。）
                        const draw_anchor = !app.sel.song_mode or app.piano.origin != null;
                        if (draw_anchor and !thin and clip.pattern == app.sel.pattern) {
                            if (app.patOriginClip()) |o| {
                                if (o.track == clip.track and o.start == clip.start and o.len == clip.len and o.offset == clip.offset) {
                                    ui.renderer.strokeRect(clip_x + 1, ty + 1, clip_w - 2, track_h - 2, ui.theme.text);
                                }
                            }
                        }
                        if (label_h > 0) {
                            var buf: [24]u8 = undefined;
                            // 显示**样式名**（可重命名）；名字缺失/索引无效时回退“样式 N”
                            const pname: []const u8 = if (clip.pattern >= 0 and @as(usize, @intCast(clip.pattern)) < app.pattern_items.items.len)
                                app.pattern_items.items[@intCast(clip.pattern)]
                            else
                                "";
                            const label_text = if (pname.len > 0) pname else std.fmt.bufPrint(&buf, "样式 {d}", .{clip.pattern + 1}) catch "";
                            ui.labelClipped(label_text, clip_x + 6, ty + 4, clip_w - 12, text_col);
                        }
                    }
                }
            }
            ty += track_h;
            if (ty > tracks_y + tracks_h) break;
        }

        // 循环区域背景（半透明橙黄 = 选中音符同款色；叠在片段之上——
        // 只做背景提示，不遮挡内容交互）。
        // **单独裁剪到轨道内容区**：外层裁剪含轨道名列（main_x 起），
        // 不收紧的话区域会盖到轨道头上（实测 bug）。
        // 同上：直接看 `loop_song`（本视图时间轴始终是全局步）
        {
            const saved_loop2 = ui.renderer.pushClip(lane_x, tracks_y, view_w, tracks_h);
            defer ui.renderer.popClip(saved_loop2);
            var lo: i32 = 0;
            var hi: i32 = 0;
            var show = false;
            if (app.playback.loop_drag_from) |df| {
                // **按当前网格步进**（与松手时一致）
                const cur_step = playlistMouseStepSnap(ui.mouse_x, lane_x, app.playlist.scroll_x, zoom, step_px, pl_snap);
                lo = @min(df, cur_step);
                hi = @max(df, cur_step);
                show = hi > lo;
            } else if (app.playback.loop_song) |lr_in| {
                lo = lr_in[0];
                hi = lr_in[1];
                show = hi > lo;
            }
            if (show) {
                const x0 = lane_x + @as(i32, @intFromFloat(@as(f32, @floatFromInt(lo)) * step_px * zoom - scroll_s));
                const x1 = lane_x + @as(i32, @intFromFloat(@as(f32, @floatFromInt(hi)) * step_px * zoom - scroll_s));
                const tint = (@as(u32, 40) << 24) | (ui.theme.note_selected & 0x00FFFFFF);
                ui.renderer.fillRect(x0, tracks_y, x1 - x0, tracks_h, tint);
                ui.renderer.vline(x0, tracks_y, tracks_h, ui.theme.note_selected);
                ui.renderer.vline(x1, tracks_y, tracks_h, ui.theme.note_selected);
            }
        }

        // 框选矩形（半透明填充 + 描边；画在片段之上；裁剪到轨道内容区）。
        // **剔除框选用偏红色**：一眼看出这次是“减”而不是“加”
        if (app.playlist.marquee_active) {
            const mx0 = @min(app.playlist.marquee_x0, ui.mouse_x);
            const mx1 = @max(app.playlist.marquee_x0, ui.mouse_x);
            const my0 = @min(app.playlist.marquee_y0, ui.mouse_y);
            const my1 = @max(app.playlist.marquee_y0, ui.mouse_y);
            const band: r_mod.Color = if (app.playlist.marquee_mode == .sub) r_mod.rgb(230, 96, 84) else ui.theme.accent;
            const fill = (@as(u32, 40) << 24) | (band & 0x00FFFFFF);
            if (app.playlist.row_marquee) {
                // 按行框选：**横跨整个内容区**的行带（轨道行范围；当前行 = 鼠标所在行）
                const cur_track: i32 = @divFloor(ui.mouse_y - tracks_y + app.playlist.scroll, track_h);
                const t0 = @min(app.playlist.row_marquee_track0, cur_track);
                const t1 = @max(app.playlist.row_marquee_track0, cur_track);
                const ry0 = tracks_y + t0 * track_h - app.playlist.scroll;
                const rh = (t1 - t0 + 1) * track_h;
                ui.renderer.fillRect(lane_x, ry0, view_w, rh, fill);
                ui.renderer.strokeRect(lane_x, ry0, view_w, rh, band);
            } else {
                ui.renderer.fillRect(mx0, my0, mx1 - mx0, my1 - my0, fill);
                ui.renderer.strokeRect(mx0, my0, mx1 - mx0, my1 - my0, band);
            }
        }
    }

    // 轨道名列与内容区的分界线
    ui.renderer.vline(lane_x, tracks_y, tracks_h, ui.theme.panel_border);

    // **必须在轨道行之后绘制**：否则竖线会被轨道行背景盖住（实测 bug）。
    {
        // 裁剪到「标尺行 + 轨道区」：左滚时游标 x 会变负，不裁剪会画到轨道名列/左侧面板上
        const saved_cursor = ui.renderer.pushClip(lane_x, ruler_y, view_w, ruler_h + tracks_h);
        defer ui.renderer.popClip(saved_cursor);

        // **唯一游标**：PAT 且无锚（样式没有任何片段实例）时，游标在“没有歌曲
        // 位置的 PAT 里”——播放列表不画幽灵游标（否则它凭空停在第一小节）
        const ghost = !app.sel.song_mode and app.patOriginClip() == null;
        if (!ghost) {
            // **平滑小数步**（渲染帧线性滑动；音频缓冲量化被吸收——实测“游标还是抖”的终解）
            const bar_frac: f32 = app.cursorDisplay(true) / @as(f32, @floatFromInt(spb));
            const cx = lane_x + @as(i32, @intFromFloat(bar_frac * bar_ws - scroll_s));
            util.drawCursor(ui, cx, ruler_y, ruler_h, tracks_y + tracks_h, app.playing);
        }

        // 交互（仅标尺行）：按下 → 直接设置位置并进入拖动；拖动中跟随鼠标
        // （`menu_click` 门控：点选单条目的那一帧不得穿透到标尺）
        const in_ruler = !menu_click and ui.hitRect(lane_x, ruler_y, view_w, ruler_h);
        // Ctrl+标尺：拖动 = 设循环区域；单击（未拖动）= 取消循环
        // （全局步；点播放列表标尺会切 SONG——见下方跳转分支）；
        // 鼠标→步**吸附到当前网格**
        if (in_ruler and ui.mouse_pressed and ui.mods_ctrl) {
            const step = playlistMouseStepSnap(ui.mouse_x, lane_x, app.playlist.scroll_x, zoom, step_px, pl_snap);
            app.sel.song_mode = true; // 循环区域存 SONG 槽（与下方坐标系一致）
            app.playback.loop_drag_from = step;
            app.playback.loop_drag_press_x = ui.mouse_x;
            app.playback.loop_drag_moved = false;
            ui.active_id = 7501; // 循环标尺手势（播放列表版）
        }
        if (ui.active_id == 7501) {
            if (!ui.mouse_down) {
                if (app.playback.loop_drag_moved) {
                    if (app.playback.loop_drag_from) |df| {
                        const step = playlistMouseStepSnap(ui.mouse_x, lane_x, app.playlist.scroll_x, zoom, step_px, pl_snap);
                        const lo = @min(df, step);
                        const hi = @max(df, step);
                        app.sel.song_mode = true;
                        app.setLoopRegion(lo, hi);
                        app.selectNotesInRegionSong(lo, hi); // 选中被拖过区域的音符（全局映射）
                        app.selectClipsInRegionSong(lo, hi); // **片段同理**（与钢琴窗对齐）
                    }
                } else {
                    app.clearLoopRegion(); // 单击未拖动 = 取消循环
                    app.clearNoteSelection(); // 一并取消音符选区
                    app.clearClipSelection(); // 片段选区同理（与钢琴窗对齐）
                }
                app.playback.loop_drag_from = null;
                app.playback.loop_drag_moved = false;
                ui.active_id = 0;
            } else {
                if (@abs(ui.mouse_x - app.playback.loop_drag_press_x) > 3) {
                    app.playback.loop_drag_moved = true;
                }
                // 拖动中**实时高亮**：区域内的音符/片段每帧重算选中
                // （同框选“框内 = 选中”；不必等松手）
                if (app.playback.loop_drag_moved) {
                    if (app.playback.loop_drag_from) |df| {
                        const cur = playlistMouseStepSnap(ui.mouse_x, lane_x, app.playlist.scroll_x, zoom, step_px, pl_snap);
                        app.selectNotesInRegionSong(@min(df, cur), @max(df, cur));
                        app.selectClipsInRegionSong(@min(df, cur), @max(df, cur));
                    }
                }
            }
        } else if (in_ruler and ui.mouse_pressed) {
            ui.active_id = 7000;
        }
        if (ui.active_id == 7000) {
            if (!ui.mouse_down) {
                ui.active_id = 0;
            } else {
                // 鼠标 → 全局步（**吸附到当前网格**；范围 ≥ 0）
                const step = playlistMouseStepSnap(ui.mouse_x, lane_x, app.playlist.scroll_x, zoom, step_px, pl_snap);
                // **点播放列表标尺 = 自动切 SONG**（本视图编辑的是全曲时间线；
                // 符合直觉：在播放列表里定游标 → 就是要听全曲）。
                // 切换后下面的 jumpPlaybackCursorDrag 会按 SONG 语义跳转。
                app.sel.song_mode = true;
                // 跳转（**去重**：按住期间只在目标步变化/按下帧才跳——
                // 否则每帧 reset → 音符每帧重触发“响两下”，实测 bug）
                app.jumpPlaybackCursorDrag(step, ui.mouse_pressed);
            }
        }
    }

    // ── 鼠标交互（轨道内容区）──
    // 左键空位：放置样式；左键片段：拖动移动；片段右缘：拉伸长度；右键片段：删除
    // （`menu_click` 门控已在函数顶部提前计算——标尺/轨道区都用它）
    // **面板带（分割条 + 自动化面板）整块不属于轨道区**：显式排除，
    // 不再依赖“tracks_h 已经减过 auto_h”这种间接保证（实测：点面板会落到轨道行上）。
    const panel_top: i32 = list_y + list_h;
    const in_panel = ui.mouse_y >= panel_top;
    const in_lane = !menu_click and !in_panel and ui.hitRect(lane_x, tracks_y, view_w, tracks_h);
    const track_i = @divFloor(ui.mouse_y - tracks_y + app.playlist.scroll, track_h);
    // 鼠标 → 内容坐标（除以 zoom）→ **全局步**（U=96）
    const mouse_cx: f32 = @as(f32, @floatFromInt(app.playlist.scroll_x)) + @as(f32, @floatFromInt(ui.mouse_x - lane_x)) / zoom;
    const step_i: i32 = @max(0, @as(i32, @intFromFloat(mouse_cx / step_px)));
    // **拖动位移（步）**：用**鼠标像素位移**算，而不是“内容步相减”——
    // 横向滚动有补间（`scroll_x` 每帧滑向 target）、Ctrl+滚轮还能改 `zoom`：
    // 此时鼠标不动 `step_i` 也会变，位移会冒假初值（实测：“抓右端往左拖，片段先拉长再缩”）。
    const px_per_step: f32 = step_px * zoom;
    const drag_steps: i32 = if (px_per_step <= 0)
        0
    else
        @intFromFloat(@round(@as(f32, @floatFromInt(ui.mouse_x - app.playlist.drag_down_x)) / px_per_step));
    // 量化/吸附格（步）——**片段移动/拉伸/放置**对齐到它；
    // 按住 **Alt** = **1 步**（最细网格，1/96 小节）——单选/选区批量/放置即拖拽均生效。
    // （只影响编辑，不影响网格绘制——否则一按 Alt 网格就变密，视觉炸开）
    const snap_steps: i32 = if (ui.mods_alt) 1 else model.snapSteps(app.playlist.snap);
    const snap_step: i32 = @max(0, model.snapRound(step_i, snap_steps));
    const valid_track = track_i >= 0 and track_i < rows_draw;

    // ── 框选（Ctrl+左键拖 = 替换；Ctrl+Shift+左键拖 = 追加；**Ctrl+Shift+右键拖 = 剔除**）——片段──
    // **按行框选**：起点在**轨道名列**时切换成“整行选择”（垂直拖选轨道行、水平不限）
    // Ctrl+Shift+**单击片段** = 切换选中（未选中 → 加入；已选中 → 剔除）——
    // 本次左键按下不再启动框选（与钢琴卷帘同语义）。
    var toggle_consumed = false;
    if (ui.mods_ctrl and ui.mods_shift and ui.mouse_pressed and ui.active_id == 0 and in_lane and valid_track) {
        if (model.topmostClipAt(app.clips.items, track_i, step_i)) |ci| {
            app.clips.items[ci].selected = !app.clips.items[ci].selected;
            toggle_consumed = true;
        }
    }
    const in_header = ui.hitRect(main_x, tracks_y, header_w, tracks_h);
    // 两个按钮、三种模式 → 共用下面一套启动代码
    var mq_start: ?MarqueeMode = null;
    var mq_right = false;
    if (ui.mods_ctrl and ui.mods_shift and ui.mouse_right_pressed and ui.active_id == 0 and (in_lane or in_header)) {
        // **镜像操作**：Ctrl+Shift+右键拖 = 从选区里剔除
        mq_start = .sub;
        mq_right = true;
    } else if (ui.mods_ctrl and ui.mouse_pressed and ui.active_id == 0 and !toggle_consumed) {
        if (in_lane or in_header) mq_start = if (ui.mods_shift) .add else .replace;
    }
    if (mq_start) |mode| {
        app.playlist.marquee_active = true;
        app.playlist.marquee_mode = mode;
        app.playlist.marquee_right = mq_right;
        app.playlist.marquee_x0 = ui.mouse_x;
        app.playlist.marquee_y0 = ui.mouse_y;
        app.playlist.row_marquee = in_header;
        app.playlist.row_marquee_track0 = track_i;
        ui.active_id = 7400; // 片段框选手势
        if (mode == .replace) {
            app.clearClipSelection();
        } else {
            // 追加/剔除：拍快照（每帧用“快照 ∪/− 框内”重建 → 框缩回时自动回退）
            app.allocator.free(app.playlist.marquee_snap);
            app.playlist.marquee_snap = app.allocator.alloc(bool, app.clips.items.len) catch &.{};
            for (app.clips.items, 0..) |cc, kk| {
                if (kk < app.playlist.marquee_snap.len) app.playlist.marquee_snap[kk] = cc.selected;
            }
        }
    }
    // 松手判定用**发起框选的那个键**（剔除框选跑在右键上）；松手这一帧还要再应用一次
    const mq_btn_down = if (app.playlist.marquee_right) ui.mouse_right_down else ui.mouse_down;
    var marquee_release = false;
    if (ui.active_id == 7400 and !mq_btn_down) {
        ui.active_id = 0;
        marquee_release = true;
    }
    if (app.playlist.marquee_active) {
        const mx0 = @min(app.playlist.marquee_x0, ui.mouse_x);
        const mx1 = @max(app.playlist.marquee_x0, ui.mouse_x);
        const my0 = @min(app.playlist.marquee_y0, ui.mouse_y);
        const my1 = @max(app.playlist.marquee_y0, ui.mouse_y);
        const snap = app.playlist.marquee_snap;
        for (app.clips.items, 0..) |*c, ci| {
            const was = if (ci < snap.len) snap[ci] else false;
            var in_box = false;
            if (app.playlist.row_marquee) {
                // 按行：轨道在起始/当前行之间 → 命中（**水平不限**）
                const t0 = @min(app.playlist.row_marquee_track0, track_i);
                const t1 = @max(app.playlist.row_marquee_track0, track_i);
                in_box = c.track >= t0 and c.track <= t1;
            } else {
                const rect = clipXW(c.*, lane_x, step_px, app.playlist.scroll_x, zoom);
                const cy = tracks_y + @as(i32, @intCast(c.track)) * track_h - app.playlist.scroll;
                in_box = rect.x + rect.w >= mx0 and rect.x <= mx1 and cy + track_h >= my0 and cy <= my1;
            }
            c.selected = marqueeSelected(app.playlist.marquee_mode, was, in_box);
        }
    }
    if (marquee_release) {
        app.playlist.marquee_active = false;
        app.playlist.marquee_right = false;
        app.playlist.row_marquee = false;
        app.allocator.free(app.playlist.marquee_snap);
        app.playlist.marquee_snap = &.{};
    }

    // 命中：鼠标下的片段 + 命中模式（左缘 / 中部 / 右缘，见 `clipHitMode`）
    // 注：框选手势期间不命中（框选优先）
    var clip_hit: ?struct { index: usize, mode: model.ClipHitMode } = null;
    // 拖动/拉伸进行中不重新命中（模型位置未变，会让另一个片段"假悬停"）
    const drag_busy = app.playlist.drag_clip != null or app.playlist.resize_clip != null or
        app.playlist.drag_batch or app.playlist.batch_trim;
    if (in_lane and valid_track and !app.playlist.marquee_active and !ui.mods_ctrl and !drag_busy) {
        // **像素邻近命中**（见 `clipAtMousePx`）：落在片段所占的步上仍走叠放取顶层（零变化），
        // 偏出一点（±4px 容差）也算命中——1px 宽的小片段因此也能 hover / 按下 / 拉边。
        if (clipAtMousePx(app, ui.mouse_x, step_i, track_i, lane_x, step_px, app.playlist.scroll_x, zoom)) |ci| {
            const c = app.clips.items[ci];
            const rect = clipXW(c, lane_x, step_px, app.playlist.scroll_x, zoom);
            clip_hit = .{ .index = ci, .mode = clipHitMode(rect.x, rect.w, ui.mouse_x) };
        }
    }

    // 双击片段：打开钢琴卷帘（编辑该样式）。
    // 用**第一次按下时命中**的片段（`prev_click_clip`）——点击会触发叠放轮换，
    // 第二次按下时命中的可能已经换人（用户双击的意图是第一次那个）。
    if (ui.mouse_double) {
        // **必须当前双击点命中片段**才打开（实测 bug：双击播放按钮打开了钢琴窗——
        // `prev_click_clip` 残留 + 此前无命中门槛，双击任意位置都会开“上次点的片段”）。
        // `prev_click_clip` 只用于消解“叠放轮换换人”的歧义（第一次按下的那个）。
        if (clip_hit) |hit| {
            var dbl: ?usize = app.playlist.prev_click_clip;
            if (dbl) |di| {
                if (di >= app.clips.items.len) dbl = null; // 已被删除 → 退回当前命中
            }
            const di = dbl orelse hit.index;
            const c = app.clips.items[di];
            if (c.isAudio()) {
                app.openWaveForClip(di); // 音频片段 → 波形窗口
            } else {
                app.openPianoFromClip(c); // 记录锚片段（PAT ⇄ SONG 位置映射，规则 1）
            }
            return;
        }
    }

    // 光标：
    // - 拖动中：边缘拉伸 → ↔（左右箭头）；移动/批量 → 十字箭头
    // - 悬停：边缘 → ↔；**主体（可拖动）→ 十字箭头**（与边缘 hover 同一层次感）
    if (app.playlist.batch_trim or app.playlist.resize_clip != null) {
        ui.cursor = .resize_h;
    } else if (app.playlist.drag_clip != null or app.playlist.drag_batch) {
        ui.cursor = .size_all;
    } else if (clip_hit) |hit| {
        ui.cursor = if (hit.mode == .body) .size_all else .resize_h;
    }

    // 右键：**起点在片段上 → 只删这一个**（之后拖到哪都不再处理）；
    // **起点在空白网格 → 按住拖动 = 擦除划过的一切**（划过即删；与旧行为相同）
    // **点在空白处**（没命中片段）→ 取消选区（与左键点空白的语义一致）
    // **Ctrl+Shift+右键** 不是擦除：那是“框选剔除”（见上面框选段）→ 整段跳过
    const mq_sub = ui.mods_ctrl and ui.mods_shift;
    if (!mq_sub and ui.mouse_right_pressed and !ui.mouse_right_long and ui.hitRect(main_x, tracks_y, main_w, tracks_h)) {
        if (clip_hit) |ch| {
            app.playlist.erase_drag = false; // 起点有内容：拖动不再擦
            // 用**命中片段自己的 (轨道, 左端步)** 去套叠放擦除——像素命中只负责“指向哪个片段”，
            // 叠放语义仍由 `eraseClipsAt` 提供（与钢琴卷帘的音符擦除同一套写法）。
            const hc = app.clips.items[ch.index];
            if (app.eraseClipsAt(hc.track, hc.start, .topmost) > 0) {
                app.playlist.drag_clip = null;
                app.playlist.resize_clip = null;
                app.history_pending = "擦除片段";
            }
            clip_hit = null; // 下标已失效，后续不要再用
        } else if (!ui.mods_ctrl) {
            app.clearClipSelection();
            app.playlist.erase_drag = true;
        }
    }
    if (app.playlist.erase_drag) {
        if (!ui.mouse_right_down) {
            app.playlist.erase_drag = false;
        } else if (in_lane and valid_track and !app.playlist.marquee_active and !ui.mods_ctrl and !drag_busy) {
            // 拖动擦除：鼠标碰到的片段**全部**删（叠放也一起）
            if (app.eraseClipsAt(track_i, step_i, .all) > 0) {
                app.playlist.drag_clip = null;
                app.playlist.resize_clip = null;
                // 历史：右键擦除（含拖动划过多个）→ 松开右键时 coalesce 提交一次
                app.history_pending = "擦除片段";
            }
        }
    }

    // 左键按下：选中 / 开始拖动或拉伸 / 空位放置
    // 注：Ctrl 按下（框选手势）时不放置/拖动——否则框选启动当帧会先放一个片段
    if (ui.mouse_pressed and in_lane and !ui.mods_ctrl and valid_track) {
        app.sel.track = track_i;
        if (clip_hit) |hit0| {
            // 叠放轮换（用户拍板）：点中即沉到**同左端点组的最底层**——
            // 原来的第二层顶上来，连点即轮换；随后的拖动/拉伸仍作用于它
            // （索引用沉降后的新值；`prev_click_clip` 供双击打开用）。
            const hit = .{ .index = app.sinkClipToTieBottom(hit0.index), .mode = hit0.mode };
            app.playlist.prev_click_clip = hit.index;
            const c = app.clips.items[hit.index];
            // **PAT：点片段把游标带进它**（在“在里面则保持、否则落到片段开头”）——
            // 必须在改锚/样式**之前**调（“本来在不在窗口里”得用旧锚推算）。
            // SONG 模式 / 音频片段由本函数内部跳过。
            app.patCursorIntoClip(c);
            app.sel.pattern = c.pattern;
            // **单击也更新锚片段**（以前只有双击更新）：锚环现在在 SONG 模式也画，
            // 若点击不更新，刚点的片段在旁边、白圈却留在“该样式最左的片段”上——
            // 那圈白环就成了谎。语义统一为“**最近点/双击的片段就是 PAT 的锚**”，
            // 双击只是额外把钢琴卷帘打开。
            // （音频片段不参与 PAT ⇄ SONG 映射，不设）
            if (!c.isAudio()) app.piano.origin = c;
            // 拉伸基准（**按下时快照**）：原起点/原长/按下步——增量式拉伸的锚
            app.playlist.resize_orig_start = c.start;
            app.playlist.resize_orig_len = c.len;
            app.playlist.resize_orig_trim = c.trim_start;
            app.playlist.rebase.reset(snap_steps);
            // 拖动死区：先记录按下位置；超过阈值才真正编辑（防单击吸附）
            app.playlist.drag_armed = false;
            app.playlist.drag_down_x = ui.mouse_x;
            app.playlist.drag_down_y = ui.mouse_y;
            // 命中**已选中的片段** + 选区 ≥ 2：
            // - 中部 → 批量拖动；边缘 → 批量拉伸（全组同步，与音符一致）
            const batch_sel = c.selected and app.selectedClipCount() >= 2;
            if (batch_sel and hit.mode == .body) {
                app.beginClipBatchSnap();
                app.beginDragSnaps(null); // 批量移动：记下所有选中片段的旧位置
                app.playlist.drag_batch = true;
                app.playlist.batch_down_track = track_i;
                app.playlist.rebase.reset(snap_steps);
                app.history_pending = "批量移动片段"; // 松手时 coalesce 提交
                app.rememberClipForPlace(c); // 点过就算“最后一个片段”
            } else if (batch_sel) {
                app.beginClipBatchSnap();
                app.beginDragSnaps(null); // 批量拉伸：同上
                app.playlist.batch_trim = true;
                app.playlist.resize_left = hit.mode == .left;
                app.history_pending = "批量拉伸片段";
                app.rememberClipForPlace(c); // 拉过的片段 → 当 last-clip
            } else {
                // 单选语义：点未选中片段 → 清除旧选区（只操作当前这个）
                if (!c.selected) app.clearClipSelection();
                app.rememberClipForPlace(c); // last-clip 记忆（同钢琴窗 last_note_*）
                app.history_pending = switch (hit.mode) {
                    .body => "移动片段",
                    .left, .right => "拉伸片段",
                };
                switch (hit.mode) {
                    .left => {
                        app.playlist.resize_clip = hit.index;
                        app.beginDragSnaps(hit.index);
                        app.playlist.resize_left = true;
                    },
                    .right => {
                        app.playlist.resize_clip = hit.index;
                        app.beginDragSnaps(hit.index);
                        app.playlist.resize_left = false;
                    },
                    .body => {
                        app.playlist.drag_clip = hit.index;
                        app.beginDragSnaps(hit.index);
                        app.playlist.rebase.reset(snap_steps);
                    },
                }
            }
        } else {
            app.clearClipSelection();
            app.playlist.prev_click_clip = null;
            // 选中了音频样式（♪ 行，且当前在音频页）→ 放置**音频片段**
            if (app.panels.patterns_tab_audio and app.audio_style_sel >= 0 and @as(usize, @intCast(app.audio_style_sel)) < app.audio_styles.items.len) {
                const ast = app.audio_styles.items[@intCast(app.audio_style_sel)];
                // 异步导入中资产还没挂上 → 用文件头的引擎帧数（长度一样是对的）
                const frames: i32 = if (app.audioStyleAsset(@intCast(app.audio_style_sel))) |d|
                    @intCast(d.data.engFrames())
                else
                    @intCast(@min(ast.frames_hint, std.math.maxInt(i32)));
                const fps: i32 = @intCast(@max(1, app.framesPerStep()));
                const alen: i32 = @max(1, @divTrunc(frames, fps));
                app.addClip(.{ .track = track_i, .start = snap_step, .len = alen, .pattern = 0, .audio_style = @intCast(app.audio_style_sel), .trim_start = 0 });
                app.commitHistory("放置音频片段"); // 原子操作：立即提交
            } else {
                // 放置样式片段：长度/标志看 last-clip 记忆（点过/拉过片段就有），
                // 否则 = 内容长度（向上取整到小节）+ 未拉过（现状行为）
                const d = app.clipPlaceDefaults(app.sel.pattern);
                app.addClip(.{ .track = track_i, .start = snap_step, .len = d.len, .pattern = app.sel.pattern, .edges_trimmed = d.trimmed });
                // 刚放的片段成为新的 last-clip（连放同样长度）
                app.rememberClipForPlace(app.clips.items[app.clips.items.len - 1]);
                app.commitHistory("放置片段"); // 原子操作：立即提交
            }
        }
    }

    // 拖动 / 拉伸更新（鼠标可移出区域；位置 clamp 到有效范围）
    if (ui.mouse_down) {
        // ── 批量拖动（选区 ≥ 2）──
        if (app.playlist.drag_batch) {
            if (!app.playlist.drag_armed) {
                const dx = ui.mouse_x - app.playlist.drag_down_x;
                const dy = ui.mouse_y - app.playlist.drag_down_y;
                if (dx * dx + dy * dy >= 3 * 3) app.playlist.drag_armed = true;
            }
            if (app.playlist.drag_armed) {
                const d_raw = app.playlist.rebase.applied(drag_steps, snap_steps);
                const d_trk_raw = track_i - app.playlist.batch_down_track;
                // **组级钳制**（与松手提交同源）：最左片段撞轨道头时全组一起停，保持相对位置
                // （与音符批量拖动的设计一致）。纵向只钳上界 0——行轴向下无限延伸。
                // 旧写法把**未钳制**的原始位移存进预览，而绘制时逐片段 `@max(0, …)` → 压扁成一堆。
                const d = app.clampClipBatchDelta(d_raw, d_trk_raw);
                // **钳住时重锚**：撞到轨道头后继续拖的超额行程必须丢掉（否则松 Alt 会跳）
                if (d.step != d_raw) app.playlist.rebase.settle(drag_steps, snap_steps, d_raw, d.step);
                // **只更新预览**，松手才真正移动（拖动期间调度器看到的仍是旧位置）
                app.playlist.preview_batch_step = d.step;
                app.playlist.preview_batch_track = d.track;
                // 锚环跟着**按下的那个**片段走（否则拖动中白环闪掉、或留在原地）
                if (app.playlist.prev_click_clip) |pi| {
                    if (app.previewClipAt(pi)) |pv| {
                        if (!pv.isAudio()) app.piano.origin = pv;
                    }
                }
            }
        }
        // ── 批量拉伸（选区 ≥ 2 边缘拖动；全组同步，与音符一致）──
        if (app.playlist.batch_trim) {
            if (!app.playlist.drag_armed) {
                const dx = ui.mouse_x - app.playlist.drag_down_x;
                const dy = ui.mouse_y - app.playlist.drag_down_y;
                if (dx * dx + dy * dy >= 3 * 3) app.playlist.drag_armed = true;
            }
            if (app.playlist.drag_armed) {
                // 累计位移（网格重锚：拖动中按住/松开 Alt 不跳）
                const raw = if (app.playlist.resize_left)
                    -drag_steps // 左缘：左移为正（加长）
                else
                    drag_steps; // 右缘：右移为正（加长）
                const delta = app.playlist.rebase.applied(raw, snap_steps);
                const applied = app.applyClipBatchTrim(delta, snap_steps, ui.mods_alt, app.playlist.resize_left);
                // **钳住时重锚**：丢弃超额行程（否则松 Alt 后会跳一段）
                app.playlist.rebase.settle(raw, snap_steps, delta, applied);
                _ = app.syncDragSnaps(); // 播放中改时间 → 旧实例释音 + 重扫
            }
        }
        // 死区：位移超过 3px 才真正开始编辑（防单击片段被吸附）
        if (app.playlist.drag_clip != null or app.playlist.resize_clip != null) {
            if (!app.playlist.drag_armed) {
                const dx = ui.mouse_x - app.playlist.drag_down_x;
                const dy = ui.mouse_y - app.playlist.drag_down_y;
                if (dx * dx + dy * dy >= 3 * 3) app.playlist.drag_armed = true;
            }
        }
        if (app.playlist.drag_armed) {
            if (app.playlist.drag_clip) |ci| {
                if (ci < app.clips.items.len) {
                    const c = app.clips.items[ci];
                    // **增量式**（与批量拖动完全一致）：网格 = **每次位移的步长**，
                    // 起点 = 原起点 + 量化后的位移 → 片段相对网格的偏移被保留。
                    // （旧写法把“结果位置”直接喂给 snapRound → 绝对值吸附：
                    //  起点不在网格上的片段一拖就被“传送”到网格线，实测 bug）
                    const d_step = app.playlist.rebase.applied(drag_steps, snap_steps);
                    const want = c.start + d_step;
                    const new_start = @max(0, want);
                    // **钳住时重锚**（同上）
                    if (new_start != want) app.playlist.rebase.settle(drag_steps, snap_steps, d_step, new_start - c.start);
                    // 轨道：向上到 0 为止；**向下不限**（行轴无限延伸，放下去地图就长）
                    const new_track = @max(0, track_i);
                    // **只写预览**：拖动期间不动模型（音频零干扰，松手一次性提交）
                    var pc = c;
                    pc.start = new_start;
                    pc.track = new_track;
                    app.playlist.preview_idx = ci;
                    app.playlist.preview_clip = pc;
                    // 锚环跟着预览走（拖动中也不丢；松手提交后锚已就位）
                    if (!pc.isAudio()) app.piano.origin = pc;
                }
            }
            if (app.playlist.resize_clip) |ci| {
                if (ci < app.clips.items.len) {
                    const c = app.clips.items[ci];
                    // 当前预览值（片段是预览式，模型未变）——拉伸判据的锚点
                    const cur = if (app.playlist.preview_idx == ci) (app.playlist.preview_clip orelse c) else c;
                    // 拉伸下限：**判据跟 Alt 走，锚在当前长度**——
                    // 不按 Alt：整格剥；按 Alt：自由到 1 步。
                    const min_len: i32 = model.trimFloorLen(cur.len, snap_steps, ui.mods_alt);
                    // 左缘能往外拉多少：**到“硬边界”为止，不按网格取整**——
                    // 边界 = 时间轴 0 与**内容开头**（样式片段看 `offset`，音频看 trim 头）的最小值。
                    // 为什么不能取整：取整后如果剩余空隙不足一格，就永远拉不到“片段开头”
                    // （用户实测：想要不按 Alt 也能拉出完整的头）。
                    // 量化仍按网格走（位移是格），超额时由这个上限**截停在边界上**。
                    const head_room: i32 = if (c.isAudio())
                        @intCast(@divTrunc(@as(i64, cur.trim_start), @as(i64, @intCast(app.framesPerStep()))))
                    else
                        cur.offset;
                    const room: i32 = @max(0, @min(cur.start, head_room));
                    if (app.playlist.resize_left) {
                        // 左缘：右端固定；长度增量式（鼠标左移 = 拉长）
                        const right = app.playlist.resize_orig_start + app.playlist.resize_orig_len;
                        const delta = app.playlist.rebase.applied(-drag_steps, snap_steps); // 左移为正（拉长）
                        const want = app.playlist.resize_orig_len + delta;
                        const len_cap = @min(right, cur.len + room);
                        const len = @min(@max(min_len, want), len_cap);
                        // **钳住时重锚**：丢弃超额行程（否则松 Alt 后会跳一段）
                        if (len != want) app.playlist.rebase.settle(-drag_steps, snap_steps, delta, len - app.playlist.resize_orig_len);
                        if (c.isAudio()) {
                            // 音频片段：**整个音频的一个切片**（用户拍板）——
                            // 左缘拖动 = 采样内起点（入点）；到音频开头即不能再往左
                            // （len 增长受 trim_start 余量限制；波形不压缩、被裁）
                            var alen = @max(min_len, want);
                            const fps: i64 = @intCast(app.framesPerStep());
                            const head_steps: i32 = @intCast(@divTrunc(@as(i64, app.playlist.resize_orig_trim), fps));
                            const max_len = app.playlist.resize_orig_len + head_steps;
                            if (alen > max_len) alen = max_len;
                            alen = @min(alen, len_cap);
                            if (alen != want) app.playlist.rebase.settle(-drag_steps, snap_steps, delta, alen - app.playlist.resize_orig_len);
                            const new_start = right - alen;
                            const dsteps: i64 = @as(i64, new_start) - @as(i64, app.playlist.resize_orig_start);
                            const nts = std.math.clamp(@as(i64, app.playlist.resize_orig_trim) + dsteps * fps, 0, @max(0, @as(i64, if (app.clipAudioData(c)) |d| @as(i32, @intCast(d.engFrames())) else 1) - 1));
                            // **无条件写预览**（即使等于原值）——否则“拖回原值”那一帧不写，
                            // 屏幕/`cur` 会停在上一帧的值上 → “拉一格不动、拉两格跳两格”。
                            {
                                var pc = c;
                                pc.trim_start = @intCast(nts);
                                pc.start = new_start;
                                pc.len = alen;
                                pc.trim_len = 0; // 切片模型：长度即裁切，不用 trim_len
                                app.playlist.preview_idx = ci;
                                app.playlist.preview_clip = pc;
                            }
                        } else if (model.clipTrimLeft(c, right - len, min_len)) |nc_in| {
                            // 叠放实验：不再拦截重叠
                            var nc = nc_in;
                            nc.markLenEdited(); // 拉了左端点 → 长度不再是派生的
                            if (nc.len != want) app.playlist.rebase.settle(-drag_steps, snap_steps, delta, nc.len - app.playlist.resize_orig_len);
                            // **无条件写预览**：拖回“原值”那一帧也要写，否则画面停在上一帧（拉不动/跳两格）
                            app.playlist.preview_idx = ci;
                            app.playlist.preview_clip = nc;
                            app.piano.origin = nc; // 锚环跟着左缘拉伸
                        }
                    } else {
                        // 右缘：长度 = **原长 + 累计位移**（网格只决定每帧增量）
                        // 叠放实验：不再限“同轨下一片段之前”，也不再拦截重叠
                        const delta = app.playlist.rebase.applied(drag_steps, snap_steps);
                        const want = app.playlist.resize_orig_len + delta;
                        const new_len = @max(min_len, want);
                        // **钳住时重锚**（同上）
                        if (new_len != want) app.playlist.rebase.settle(drag_steps, snap_steps, delta, new_len - app.playlist.resize_orig_len);
                        // **无条件写预览**（拖回原值那一帧也要写）——否则画面/`cur` 会停在上一帧
                        {
                            var pc = c;
                            pc.len = new_len;
                            pc.markLenEdited(); // 用户拉了端点 → 长度不再是派生的
                            app.playlist.preview_idx = ci;
                            app.playlist.preview_clip = pc;
                            app.piano.origin = pc; // 锚环跟着右缘拉伸
                        }
                    }
                }
            }

            // 批量拉伸仍是**实时应用**（逐片段增量式改长，预览成本高）→ 每帧同步音频
            _ = app.syncDragSnaps();
        }
    } else {
        // **松手才应用**：提交拖动/拉伸预览（位置/长度/轨道）→ 旧实例释音 + 重扫。
        // 拉过端点的片段成为新的 last-clip（长度/标志都取**提交后**的）。
        const resized: ?usize = app.playlist.resize_clip;
        app.commitDragPreview();
        app.playlist.drag_clip = null;
        app.playlist.resize_clip = null;
        if (resized) |ci| {
            if (ci < app.clips.items.len) app.rememberClipForPlace(app.clips.items[ci]);
        }
        app.endDragSnaps();
        app.playlist.drag_armed = false; // 下次按下重新评估死区
        app.playlist.drag_batch = false;
        app.playlist.batch_trim = false;
    }

    // 纵向滚动：滚轮（主区）+ 右侧纵向滚动条
    // 中键拖动中：屏蔽滚轮（含 Ctrl/Shift 缩放）——缩放会让锚定比例失准、
    // 拖动跟随抽动（用户约定：拖动期间只平移，不缩放）
    // 网格区**和**纵向滚动条上都响应滚轮（鼠标停在滚动条上滚不动不符合直觉）
    // **Ctrl+滚轮（横向缩放）的范围要把自动化面板也算进来**（与钢琴窗对齐：
    // 钢琴窗的命中区是 `lane_h + splitter_h + editor_h`）。其余修饰键保持原范围，
    // 以免面板里的滚轮被播放列表抢走。
    const over_tracks = ui.hitRect(main_x, tracks_y, main_w, tracks_h);
    const over_with_panel = ui.hitRect(main_x, tracks_y, main_w, tracks_h + splitter_h + auto_h);
    const wheel_area = if (ui.wheel_ctrl) over_with_panel else over_tracks;
    if (!app.playlist.nav_active and (wheel_area or ui.hitRect(sb_x, tracks_y, ruler_h, tracks_h))) {
        if (ui.wheel_ctrl) {
            // Ctrl+滚轮：横向缩放——**只更新补间目标**（滚轮离散，逐帧平滑逼近；
            // 补间块在本段之后；锚定用事件时的鼠标偏移，补间每一步都锚定）
            // 注：拉回**无条件执行**（不只在 zoom 变化时）——
            // 否则“已缩到下限 + 视口停在右侧空白”时下滚会无事发生。
            app.playlist.zoom_anchor_off = ui.mouse_x - lane_x;
            var tgt = app.playlist.zoom_target;
            // 反向输入先抵消未完成的补间：否则“回滚一格”会先继续朝旧方向动一点（实测手感 bug）
            if ((ui.wheel > 0 and tgt < app.playlist.zoom) or (ui.wheel < 0 and tgt > app.playlist.zoom)) tgt = app.playlist.zoom;
            // 下限取 min(动态下限，当前)：内容缩短（动态下限被动抬高）时
            // 不得把视口突然放大——只拦“继续缩小”。
            app.playlist.zoom_target = std.math.clamp(tgt * std.math.pow(f32, util.wheel_zoom_factor, @as(f32, @floatFromInt(ui.wheel))), @min(dyn_zoom_min, tgt), util.zoom_max);
            // 缩小/已到下限：把视口右缘拉回内容跨度内（全装得下 → 贴左）——悬空量保留
            const vcw: i32 = @max(1, @as(i32, @intFromFloat(@as(f32, @floatFromInt(view_w)) / app.playlist.zoom)));
            const over: i32 = @max(0, app.playlist.scroll_x - @max(0, content_span - vcw));
            app.playlist.scroll_x = Ui.clampScrollToSpan(app.playlist.scroll_x, vcw, content_span) + over;
        } else if (ui.wheel_shift) {
            // Shift+滚轮：**纵向缩放**（轨道行高）——只设补间目标（补间块在本段之后）
            app.playlist.track_h_anchor_off = ui.mouse_y - tracks_y;
            var tgt = app.playlist.track_h_target;
            // 反向输入先抵消未完成的补间（同横向缩放；实测手感 bug）
            if ((ui.wheel > 0 and tgt < app.playlist.track_h) or (ui.wheel < 0 and tgt > app.playlist.track_h)) tgt = app.playlist.track_h;
            app.playlist.track_h_target = std.math.clamp(tgt + ui.wheel * 2, zoom_min_h, util.track_h_max);
        } else {
            // 裸滚轮：纵向滚动——只设补间目标（滚轮离散 → 逐帧平滑）
            // 滚轮上限 = 防溢出帽——**用户拍板：垂直滚轮也可以滚到地图外**（与拖动一致）；
            // 悬空状态不再限制滚轮下滚（旧“不得加深”规则已废）
            app.playlist.scroll_target = std.math.clamp(app.playlist.scroll_target - util.scrollDelta(ui), 0, 1 << 30);
        }
    }

    // ── 横向缩放的**补间动画**（滚轮是离散事件，直接跳变生硬；用户要求平滑）──
    // 目标由 Ctrl+滚轮设置；他处改变 zoom（滚动条拖边缘、载入工程）→ 采纳为目标不补间。
    // 每步 zoomAnchoredScrollX 锚定“事件时鼠标下的内容”——补间期间内容不漂。
    {
        const pl = &app.playlist;
        if (pl.zoom_anim_last < 0.0 or pl.zoom != pl.zoom_anim_last) pl.zoom_target = pl.zoom;
        if (pl.zoom != pl.zoom_target) {
            const z_new = if (@abs(pl.zoom_target - pl.zoom) <= pl.zoom_target * 0.002)
                pl.zoom_target
            else
                util.glideF32(pl.zoom, pl.zoom_target, app.frame_dt_ns, 0.03); // τ=0.03s（用户实测手感）
            if (z_new > 0 and z_new != pl.zoom) {
                const vcw_now: i32 = @max(1, @as(i32, @intFromFloat(@as(f32, @floatFromInt(view_w)) / pl.zoom)));
                const over: i32 = @max(0, pl.scroll_x - @max(0, content_span - vcw_now)); // 悬空量保留
                pl.scroll_x = Ui.zoomAnchoredScrollX(pl.scroll_x, view_w, pl.zoom_anchor_off, pl.zoom, z_new, content_span, content_span, over);
                pl.zoom = z_new;
            }
        }
        pl.zoom_anim_last = pl.zoom;
    }

    // ── 横向滚动补间（滚动条单击/滚轮只写目标；拖动/载入直接改实体 → 采纳为目标不补间）──
    {
        const pl = &app.playlist;
        if (pl.scroll_x_anim_last != pl.scroll_x) pl.scroll_x_target = pl.scroll_x;
        if (pl.scroll_x != pl.scroll_x_target) {
            const cur: f32 = @floatFromInt(pl.scroll_x);
            const tgt: f32 = @floatFromInt(pl.scroll_x_target);
            const nx: i32 = if (@abs(tgt - cur) <= 1.0) pl.scroll_x_target else @intFromFloat(util.glideF32(cur, tgt, app.frame_dt_ns, 0.06));
            pl.scroll_x = @max(0, nx);
        }
        pl.scroll_x_anim_last = pl.scroll_x;
    }

    // ── 纵向补间（Shift+滚轮 = 轨道行高；裸滚轮 = 纵向滚动；τ=0.03 同横向）──
    // 外部改动（拖纵向滚动条写 `scroll`）→ 采纳为即时目标不补间；行高补间期间
    // 其锚定写入的 `scroll` 也会被采纳，两个补间不会互相拉锯。
    {
        const pl = &app.playlist;
        // 行高
        if (pl.track_h_anim_last < 0 or pl.track_h != pl.track_h_anim_last) pl.track_h_target = pl.track_h;
        if (pl.track_h != pl.track_h_target) {
            const h_new = if (@abs(pl.track_h_target - pl.track_h) <= 1)
                pl.track_h_target
            else
                util.glideI32(pl.track_h, pl.track_h_target, app.frame_dt_ns, 0.03);
            if (h_new > 0 and h_new != pl.track_h) {
                const content_new: i32 = map_rows * h_new;
                const old_map_max: i32 = @max(0, map_rows * pl.track_h - tracks_h);
                const over: i32 = @max(0, pl.scroll - old_map_max); // 悬空量保留（不拽回地图）
                pl.scroll = Ui.zoomAnchoredScrollY(pl.scroll, tracks_h, pl.track_h_anchor_off, pl.track_h, h_new, content_new) + over;
                pl.track_h = h_new;
            }
        }
        pl.track_h_anim_last = pl.track_h;
        // 纵向滚动
        if (pl.scroll_anim_last < 0 or pl.scroll != pl.scroll_anim_last) pl.scroll_target = pl.scroll;
        // 滚轮上限 = 防溢出帽（垂直滚轮可出图——同拖动）
        pl.scroll_target = std.math.clamp(pl.scroll_target, 0, 1 << 30);
        if (pl.scroll != pl.scroll_target) {
            const s_new = if (@abs(pl.scroll_target - pl.scroll) <= 1)
                pl.scroll_target
            else
                util.glideI32(pl.scroll, pl.scroll_target, app.frame_dt_ns, 0.03);
            pl.scroll = std.math.clamp(s_new, 0, 1 << 30);
        }
        pl.scroll_anim_last = pl.scroll;
    }

    // ── 中键拖动：平移视口（抓画布：内容跟手；标尺/轨道区均可起手）──
    {
        const pl = &app.playlist;
        // 自动化曲线区也算起手区（与轨迹区共用 `scroll_x`/`zoom`）；在那里起手只平移时间轴
        const in_tracks = util.hitUI(ui, lane_x, ruler_y, view_w, tracks_y + tracks_h - ruler_y);
        const in_auto = auto_h >= 48 and util.hitUI(ui, main_x, lay.panel_y, @max(1, x + w - main_x), auto_h);
        if (!pl.nav_active and ui.mouse_middle_pressed and (in_tracks or in_auto)) {
            pl.nav_active = true;
            pl.nav_mx = ui.mouse_x;
            pl.nav_my = ui.mouse_y;
            pl.nav_scroll_x0 = pl.scroll_x;
            pl.nav_scroll_y0 = pl.scroll;
            pl.nav_h_only = in_auto and !in_tracks; // 曲线区里不能拿纵向去滚轨道
        }
        if (pl.nav_active) {
            if (!ui.mouse_middle_down) {
                pl.nav_active = false;
            } else {
                // 从**原点**重算（拖出范围后回拖立即响应，不会积累死区）。
                // 纵向：**悬空出口**——不设地图上限（内部防溢出帽同滚动条控件），拖出/拖回自由。
                // 横向：同理无界（新设计：中键可把视口整个拖出地图）
                // 屏幕位移 → 内容像素（/zoom）——“鼠标移 1px、内容移 1px”的 1:1
                const dx_c = util.screenToContentPx(ui.mouse_x - pl.nav_mx, pl.zoom);
                pl.scroll_x = std.math.clamp(pl.nav_scroll_x0 - dx_c, 0, 1 << 30);
                if (!pl.nav_h_only) pl.scroll = std.math.clamp(pl.nav_scroll_y0 - (ui.mouse_y - pl.nav_my), 0, 1 << 30);
            }
        }
    }
    // ── 视角跟随播放游标（工具栏开关；**主动操作优先**）──
    // 中键平移 / 拖滚动条（id=8）按住期间暂停，松手**当帧**恢复跟随（纯即时——
    // 曾经的宽限/桥接等“等待”逻辑已按用户实测结论删除）。
    // 恢复后 → 指数滑动跟到游标（τ≈0.06s；锚点= `util.follow_anchor_frac`，**网格区左 15%**）。
    // 软锚定：行程有余量 → 锚定；余量耗尽（近曲末/缩得小）→ 自然放开。
    {
        const pl = &app.playlist;
        const nav = pl.nav_active or ui.active_id == 8;
        // 幽灵游标（PAT 无锚）不跟随：否则视角会追着第一小节的幻影跑
        const ghost = !app.sel.song_mode and app.patOriginClip() == null;
        if (pl.follow_playhead and app.playing and !nav and !ghost) {
            const cur_px: f32 = app.cursorDisplay(true) * util.pianoStepPx(); // 平滑小数步（同游标绘制）
            // 锚点口径 = **内容区（网格区）**（用户确认以网格区为准）
            const off_screen: f32 = util.follow_anchor_frac * @as(f32, @floatFromInt(view_w));
            const vcw_f: f32 = @as(f32, @floatFromInt(view_w)) / pl.zoom;
            const vcw_i: i32 = @max(1, @as(i32, @intFromFloat(vcw_f)));
            // **软锚定**（用户拍板）：行程有余量 → 锚点；余量耗尽 → 就势放开
            // （scroll 钳在行程端，游标从锚点处自然向右漂移——在钳制发生的瞬间
            // 游标恰好位于锚点，所以过渡是连续的、不跳变）。
            // 行程 = 时间轴（全曲 + 3 小节留白）——旧“手动延长”已随新设计废除。
            const follow_span: i32 = content_span;
            const target = util.followTargetScrollX(cur_px, view_w, pl.zoom, off_screen, follow_span);
            pl.scroll_x = Ui.clampScrollToSpan(util.followGlide(pl.scroll_x, target, app.frame_dt_ns), vcw_i, follow_span);
        }
    }

    // 纵向 minimap（与横向同一套 MiniBlock，轴换 90°）：每个片段 = 其所在行的一小条；
    // 条在滑块列内的**横向**位置 = 该片段在曲长里的时间位置（同横向里“轨道位置”的角色）
    var mini_vbuf: [256]Ui.MiniBlock = undefined;
    var nmini_v: usize = 0;
    {
        const tden: f32 = @floatFromInt(@max(1, max_end));
        for (app.clips.items) |c| {
            if (nmini_v >= mini_vbuf.len) break;
            if (c.track < 0) continue;
            const pos64: i64 = @as(i64, c.track) * track_h; // 防御：越界轨道跳过（i32 溢出）
            if (pos64 > std.math.maxInt(i32)) continue;
            mini_vbuf[nmini_v] = .{
                .pos = @intCast(pos64),
                .len = track_h,
                .kind = .note,
                .y = std.math.clamp(@as(f32, @floatFromInt(c.start)) / tden, 0, 1),
                .color = patternColor(c.pattern),
            };
            nmini_v += 1;
        }
    }
    _ = ui.scrollbarVExt(9, sb_x, tracks_y, ruler_h, tracks_h, &app.playlist.scroll, map_rows * track_h, tracks_h, map_rows < util.overhang_map_limit, mini_vbuf[0..nmini_v]);

    // ── 编辑快捷键执行（框选/批量；本视图处理片段相关）──
    // Del：删除选中片段；Ctrl+A：全选片段；Ctrl+B：铺瓷砖克隆（选区转移到克隆体）；
    // Ctrl+C/V：片段剪贴板（粘贴到**鼠标位置**：步 + 轨道）。
    if (app.pending_edit_op) |op| {
        switch (op) {
            .delete_selected => {
                const n = app.deleteSelectedClips();
                if (n > 0) {
                    app.setToastWith("已删除 {d} 个片段", .{n});
                    app.commitHistory("删除片段");
                }
            },
            .toggle_mute => {
                // 收集选中的片段 → App 统一处理（释音 + 两个方向的重扫门控）
                var scope = std.ArrayListUnmanaged(usize).empty;
                defer scope.deinit(app.allocator);
                for (app.clips.items, 0..) |c, ci| {
                    if (!c.selected) continue;
                    scope.append(app.allocator, ci) catch {};
                }
                const n = app.toggleClipMute(scope.items);
                if (n > 0) {
                    app.setToastWith("已切换 {d} 个片段的静音", .{n});
                    app.commitHistory("片段静音");
                }
            },
            .select_all => {
                const n = app.selectAllClips();
                if (n > 0) app.setToastWith("已全选 {d} 个片段", .{n});
            },
            .clone_right => {
                const n = app.cloneSelectedClipsRight();
                if (n > 0) {
                    app.setToastWith("已克隆 {d} 个片段（选区已移至克隆体）", .{n});
                    app.commitHistory("克隆片段");
                }
            },
            .copy => {
                const n = app.copySelectedClips();
                if (n > 0) app.setToastWith("已复制 {d} 个片段", .{n});
            },
            .cut => {
                // 剪切 = 先复制到剪贴板，再删除选区
                const n = app.copySelectedClips();
                if (n > 0) {
                    _ = app.deleteSelectedClips();
                    app.setToastWith("已剪切 {d} 个片段", .{n});
                    app.commitHistory("剪切片段");
                }
            },
            .paste => {
                // 粘贴到**鼠标位置**（步吸附网格；**轨道原样恢复**，行轴向下无限延伸）
                const n = app.pasteClips(snap_step);
                if (n > 0) {
                    app.setToastWith("已粘贴 {d} 个片段", .{n});
                    app.commitHistory("粘贴片段");
                }
            },
            .quantize => {
                // **绝对量化**：先整块搬左端上网格、再对齐右端（`offset`/`trim_start` 不动）
                // （见 `model.quantizeClipSpan` / `App.quantizeSelectedClips`）。
                if (app.selectedClipCount() == 0) {
                    app.setToast("先用 Ctrl+拖框选要量化的片段");
                } else {
                    // 播放中：先记下旧窗口（改完要释掉不再命中的实例，口径同拖动）
                    app.beginDragSnaps(null);
                    const n = app.quantizeSelectedClips(snap_steps);
                    const rescanned = app.syncDragSnaps();
                    var qb: [24]u8 = undefined;
                    if (n == 0) {
                        app.playlist.drag_snaps.clearRetainingCapacity();
                        app.setToastWith("选区已在网格上（{s}）", .{util.snapLabel(&qb, app.playlist.snap)});
                    } else {
                        if (rescanned) app.skip_next_edit_rescan = true;
                        app.setToastWith("已量化 {d} 个片段（{s}）", .{ n, util.snapLabel(&qb, app.playlist.snap) });
                        app.commitHistory("量化片段");
                    }
                }
            },
        }
        app.pending_edit_op = null;
    }

    // ── 键盘移动选中片段（Shift/Ctrl+方向键；main 登记，钳制在 App 侧）──
    // Shift（细移）：部分钳制（同拖动：最左/最上撞墙 → 全组停在墙边，保持相对间距）；
    // Ctrl（粗移）：**全有或全无**（不把对齐到小节的片段推成半小节）。
    // 连按合并为一条历史（同音符：`touchGesture` 静默 0.6 s 后钉值）。
    if (app.pending_clip_move) |mv| {
        app.pending_clip_move = null;
        if (app.selectedClipCount() > 0) {
            // 播放中：先记旧窗口（同片段拖动/量化的口径）
            app.beginDragSnaps(null);
            const changed = if (mv.exact)
                app.nudgeSelectedClipsExact(mv.d_step, mv.d_pitch)
            else
                app.nudgeSelectedClips(mv.d_step, mv.d_pitch);
            if (changed) {
                if (app.syncDragSnaps()) app.skip_next_edit_rescan = true; // 旧实例释音 + 重扫
                app.touchGesture("移动片段");
            } else {
                app.playlist.drag_snaps.clearRetainingCapacity();
            }
        }
    }

    // ── **自动化面板（v0 原型）**：与钢琴窗底部**同一套布局**（`docs/automation.md` §九）──
    // 横向只覆盖**播放列表主区**（行头列 + 剪辑区），不压左侧样式栏/右侧历史栏；
    // 行头列位置放**目标切换按钮**（对应钢琴窗的 力度/声像 toggle2）。
    if (auto_h >= 48) {
        // ⚠ **浮窗穿透修复**：机架/合成器/调音台盖在自动化面板上时，面板内部的命中检测
        // 走的是“直接坐标”（`view_lane.draw` / `util.inRect`），**不认** `ui.input_blocked`
        // → 以前“点浮窗 = 同时点到下面的曲线”（实测）。这里在画/处理这块之前临时清掉
        // 鼠标按下状态，画完再恢复（只影响本块，不影响其它视图）。
        const saved_press = ui.mouse_pressed;
        const saved_down = ui.mouse_down;
        if (ui.input_blocked) {
            ui.mouse_pressed = false;
            ui.mouse_down = false;
        }
        defer {
            ui.mouse_pressed = saved_press;
            ui.mouse_down = saved_down;
        }
        const ay = lay.panel_y;
        const panel_w = @max(1, x + w - lane_x); // 自动化区没有滚动条 → 铺到窗口右沿

        // ── **共用外壳**（底色/顶线/分隔线/竖向网格/播放游标）——与钢琴窗编辑区同一份代码 ──
        const cur_steps: f32 = app.cursorDisplay(true);
        const ghost = !app.sel.song_mode and app.patOriginClip() == null;
        view_lane.drawShell(ui, .{
            .x = main_x,
            .y = ay,
            .w = @max(1, x + w - main_x),
            .h = auto_h,
            .lane_x = lane_x,
            .step_w = util.pianoStepPx(),
            .zoom = app.playlist.zoom,
            .scroll_x = app.playlist.scroll_x,
            .bar_steps = app.steps_per_bar,
            .beat_steps = @max(1, @divTrunc(app.steps_per_bar, 4)),
            .snap_steps = model.snapSteps(app.playlist.snap),
            .g_snap = app.grid_min_px_snap,
            .g_beat = app.grid_min_px_beat,
            .g_bar = app.grid_min_px_bar,
            .cursor_step = if (ghost) null else cur_steps,
            .playing = app.playing,
        });

        // 横向值参考线：与钢琴窗**同一个函数**（1/8 等分；中线只画一次、正好在 50%）
        view_lane.drawValueGrid(ui, .{ .x = lane_x, .y = ay, .w = panel_w, .h = auto_h }, auto_h >= 64);

        // 行头列顶部两行：单位按钮 + 当前点数值（与钢琴窗同一份代码）
        const cur_lane = app.autoCurve() orelse return;
        const hh = view_lane.drawValueHeader(ui, cur_lane, main_x, ay, util.piano_header_w);
        if (hh.unit_changed) app.commitHistory("切换曲线显示单位");
        if (hh.value_clicked) {
            if (cur_lane.sel_idx) |si| {
                var vb: [24]u8 = undefined;
                const pre = view_lane.formatValue(cur_lane.display_unit, cur_lane.points.items[si].value, &vb);
                app.beginEditAutomationValue(-1, si, pre, hh.rect.x, hh.rect.y, hh.rect.w);
            }
        }
        // ── 行头列：**曲线列表**（显示曲线名）──
        // 左键 = 选中编辑；双击 = 重命名；右键 = 菜单（重命名 / 删除曲线）
        {
            const n = @min(app.auto_curves.items.len, 32);
            var names: [32][24]u8 = undefined;
            var shown: [32][]const u8 = undefined;
            var entries: [32]view_lane.ListEntry = undefined;
            for (0..n) |k| {
                const lc = &app.auto_curves.items[k];
                shown[k] = lc.name(&names[k]);
                entries[k] = .{ .text = shown[k], .active = app.auto_sel == lc.id, .dimmed = app.bindingCountOfCurve(lc.id) == 0 };
            }
            if (n == 0) {
                entries[0] = .{ .text = "（点下方轨道右键 → 自动化…）", .active = false };
            }
            const list = if (n == 0) entries[0..1] else entries[0..n];
            const lh = view_lane.drawList(ui, main_x, ay, auto_h, util.piano_header_w, 40, &app.auto_list_scroll, list);
            if (n > 0) {
                if (lh.index) |hi| {
                    if (hi < n) app.auto_sel = app.auto_curves.items[hi].id;
                }
                if (lh.dbl) |hi| {
                    if (hi < n) {
                        const cid = app.auto_curves.items[hi].id;
                        app.beginRenameAutoCurve(cid, main_x + 4, ay + 44 + 18, rename_box_w);
                    }
                }
                // 右键 → **菜单**（不是直接删）；菜单本体在 `drawCurveMenu`（main 在所有面板之后调）
                if (lh.right) |hi| {
                    if (hi < n) {
                        app.curve_menu = .{
                            .open = true,
                            .just_opened = true,
                            .x = ui.mouse_x,
                            .y = ui.mouse_y,
                            .curve_id = app.auto_curves.items[hi].id,
                            .rename_x = main_x + 4,
                            .rename_y = ay + 44 + 18,
                        };
                    }
                }
            }
        }

        // 值轨本体（内容层）：与剪辑区同一横坐标映射。
        const draw_lane = app.autoCurve() orelse return;
        const er = view_lane.draw(ui, draw_lane, lane_x, ay, panel_w, auto_h, util.pianoStepPx(), app.steps_per_bar, app.playlist.scroll_x, app.playlist.zoom, app.allocator);
        // **曲线编辑进历史（S5）**：不同动作不同提示（而不是笼统一句“编辑曲线”）；
        // 原子操作立即提交，拖动类用 `history_pending` 合并到松手。
        const er_label: []const u8 = switch (er.kind) {
            .add_point => "添加自动化点",
            .delete_point => "删除自动化点",
            .move_point => "移动自动化点",
            .curve_handle => "调整自动化曲率",
            .reset_curve => "曲率复位",
            .none => "编辑自动化曲线",
        };
        if (er.atomic) {
            app.commitHistory(er_label);
        } else if (er.changed) {
            app.history_pending = er_label;
        }
        // **空曲线引导**（曲线还没有任何点 → 告诉用户怎么开始；加点后自然消失）
        if (draw_lane.points.items.len == 0) drawEmptyCurveHint(ui, lane_x, ay, @max(1, x + w - lane_x), auto_h);
    }
    // 吸附网格下拉（在**全部内容之后** → 绘制在最上层）
    if (app.playlist.snap_menu_open and snap_btn_x + 40 < x + w - 24) {
        _ = util.snapSelectorMenu(ui, snap_btn_x, y + util.title_h, &app.playlist.snap, &app.playlist.snap_menu_open, snap_clicked);
    }
}

/// **空曲线引导**：当前编辑的曲线一个点都没有时，在内容区居中画两行提示——
/// 告诉用户“从哪里开始”（右键旋钮/推子 → 自动化…）+“这里就能画”（双击加第一个点）。
/// 加点后 `points.len > 0` → 自动消失（不需要任何额外状态）。
/// 文字必须经得住推敲：
/// - 第一行给入口（右键菜单路径），否则新人不知道去哪建曲线；
/// - 第二行给当前面板的直接动作（双击 = 加点，见 `view_lane.draw`）。
fn drawEmptyCurveHint(ui: *Ui, x: i32, y: i32, w: i32, h: i32) void {
    if (h < 56 or w < 180) return; // 面板太矮/太窄就不塞字了（会被截成二维码）
    const l1 = "右键旋钮或推子 →「自动化…」新建或链接曲线";
    const l2 = "双击这里添加点，右键删除点";
    const w1: i32 = @intFromFloat(ui.font.measure(l1));
    const w2: i32 = @intFromFloat(ui.font.measure(l2));
    const lh: i32 = @intFromFloat(ui.font.lineHeight());
    const cy = y + @divTrunc(h, 2) - lh;
    // 行太长（窄面板）→ 能缩就缩（labelClipped 会末尾截断），不硬挤到行头列里
    const max_w = w - 16;
    ui.labelClipped(l1, x + @divTrunc(@max(0, w - @min(w1, max_w)), 2), cy, max_w, ui.theme.text);
    ui.labelClipped(l2, x + @divTrunc(@max(0, w - @min(w2, max_w)), 2), cy + lh + 6, max_w, ui.theme.text_dim);
}

/// **曲线行右键菜单**（重命名 / 管理已链接项 / 删除曲线）。
///
/// 必须在 `drawApp` **之后**由 main 调（与其他右键菜单同一模式）：
/// 1. 面板内的值轨是**后画**的，菜单若画在面板里就会被曲线盖住（实测）；
/// 2. `curve_menu.open` 已计入 `menuIsOpen()` → 展开期间整层被模态遮住，
///    不会“点菜单的同时又点到下面的曲线/轨道行”；
/// 3. 菜单画在层外 → `input_blocked == false`，自己才点得到。
pub fn drawCurveMenu(ui: *Ui, app: *App) void {
    if (!app.curve_menu.open) return;
    const cm = &app.curve_menu;
    const items = [_][]const u8{ "重命名", "管理已链接项", "删除曲线" };
    // 没链接任何参数时置灰（“管理空列表”无意义）
    const en = [_]bool{ true, app.bindingCountOfCurve(cm.curve_id) > 0, true };
    const bounds: @import("ui.zig").Rect = .{ .x = 0, .y = 0, .w = ui.renderer.logicalWidth(), .h = ui.renderer.logicalHeight() };
    if (util.menuPanel(ui, &cm.x, &cm.y, &cm.open, cm.just_opened, .{ .cursor = {} }, bounds, &items, 128, &en)) |ci| {
        const cid = cm.curve_id;
        switch (ci) {
            0 => app.beginRenameAutoCurve(cid, cm.rename_x, cm.rename_y, rename_box_w),
            1 => app.openCurveLinksWin(cid), // 同一条曲线驱动哪些参数（自动化窗口的曲线视角）
            else => {
                if (app.bindingCountOfCurve(cid) > 1) {
                    app.struct_del_req = .{ .auto_curve = cid };
                    app.modal = .delete_auto_curve;
                    app.modal_choice = null;
                } else if (app.removeAutoCurve(cid)) {
                    app.setToast("已删除曲线");
                    app.commitHistory("删除自动化曲线");
                }
            },
        }
    }
    // 菜单展开期间禁掉插件编辑器（遮挡登记已在 `util.menuPanel` 内统一处理）
    cm.just_opened = false;
}

test "playlist: hitAt——落点换算（轨道行/吸附/缩放/滚动；区域外 null）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.playlist.geom = .{ .lane_x = 100, .tracks_y = 50, .view_w = 400, .tracks_h = 300, .track_h = 24 };
    app.playlist.zoom = 1.0;
    app.playlist.scroll = 0;
    app.playlist.scroll_x = 0;
    app.playlist.snap = model.snapIndex(3840); // 1/3840 → snapSteps = 1（不吸附，便于精确断言）
    const pxs: f32 = util.pianoStepPx(); // 每步内容像素（U=3840 → 0.125）

    // 轨道行：第 2 行（0 起）→ py = 50 + 24*2 + 10
    const off200: i32 = @intFromFloat(@round(200.0 * pxs)); // 200 步
    const h = hitAt(&app, 100 + off200, 50 + 24 * 2 + 10).?;
    try std.testing.expectEqual(@as(i32, 2), h.track);
    try std.testing.expectEqual(@as(i32, 200), h.step);

    // 纵向滚动：滚过 1 行 → 同一个 py 命中第 3 行
    app.playlist.scroll = 24;
    try std.testing.expectEqual(@as(i32, 3), hitAt(&app, 100, 50 + 24 * 2 + 10).?.track);
    app.playlist.scroll = 0;

    // 横向滚动 + 缩放：scroll_x = 1600 步的内容像素、zoom=2 →
    // 屏幕 25px = 内容 12.5px = 100 步 → 1600 + 100 = 1700
    app.playlist.scroll_x = @intFromFloat(@round(1600.0 * pxs));
    app.playlist.zoom = 2.0;
    try std.testing.expectEqual(@as(i32, 1700), hitAt(&app, 100 + 25, 60).?.step);
    app.playlist.zoom = 1.0;
    app.playlist.scroll_x = 0;

    // 吸附：1/4（起 U/4 步）→ 屏幕 125px（zoom 1）= 1000 步 → 吸到 U/4
    app.playlist.snap = 2;
    try std.testing.expectEqual(@divTrunc(model.units_per_whole, 4), hitAt(&app, 100 + 125, 60).?.step);
    app.playlist.snap = 0;

    // 区域外：轨道名列 / 标题 / 下方空白
    try std.testing.expect(hitAt(&app, 90, 60) == null); // lane_x 左侧
    try std.testing.expect(hitAt(&app, 120, 40) == null); // tracks_y 上方
    try std.testing.expect(hitAt(&app, 120, 50 + 300 + 1) == null); // tracks_h 下方
    try std.testing.expect(hitAt(&app, 100 + 400, 60) == null); // view_w 右侧
}

test "playlist: 命中容差 + 三区——1px 小片段也能 hover / 分段拉边 / 拖动" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();

    // 手工几何：1 步 = 1px、zoom 1、无滚动 → rect.x = start、rect.w = len（好算）
    const lane_x: i32 = 0;
    const step_px: f32 = 1.0;
    const scroll_x: i32 = 0;
    const zoom: f32 = 1.0;
    app.clips.append(alloc, .{ .track = 0, .start = 100, .len = 1, .pattern = 0 }) catch {};
    app.clips.append(alloc, .{ .track = 1, .start = 100, .len = 1, .pattern = 0 }) catch {}; // 另一轨（应永不命中）

    // 本身就是 1px：rect = { x = 100, w = 1 }
    const r = clipXW(app.clips.items[0], lane_x, step_px, scroll_x, zoom);
    try std.testing.expectEqual(@as(i32, 100), r.x);
    try std.testing.expectEqual(@as(i32, 1), r.w);

    // **落在片段步上**：走老的 `topmostClipAt`（零行为变化）
    try std.testing.expectEqual(@as(?usize, 0), clipAtMousePx(&app, 100, 100, 0, lane_x, step_px, scroll_x, zoom));
    // **偏出 ±4px 也算命中**（旧实现这里是 miss）
    try std.testing.expectEqual(@as(?usize, 0), clipAtMousePx(&app, 96, 96, 0, lane_x, step_px, scroll_x, zoom));
    try std.testing.expectEqual(@as(?usize, 0), clipAtMousePx(&app, 104, 104, 0, lane_x, step_px, scroll_x, zoom));
    // 超过容差 → miss（window = [96, 104]）
    try std.testing.expect(clipAtMousePx(&app, 95, 95, 0, lane_x, step_px, scroll_x, zoom) == null);
    try std.testing.expect(clipAtMousePx(&app, 105, 105, 0, lane_x, step_px, scroll_x, zoom) == null);
    // 别的轨道上的同位置片段不会抢命中
    try std.testing.expectEqual(@as(?usize, 0), clipAtMousePx(&app, 103, 103, 0, lane_x, step_px, scroll_x, zoom));

    // 叠放：同一位置两个片段 → 容差区内等距 → 取**更上层**（数组序更大）
    app.clips.append(alloc, .{ .track = 0, .start = 100, .len = 1, .pattern = 0 }) catch {};
    try std.testing.expectEqual(@as(?usize, 2), clipAtMousePx(&app, 104, 104, 0, lane_x, step_px, scroll_x, zoom));
    // 落在步上仍取顶层（与旧规则一致）
    try std.testing.expectEqual(@as(?usize, 2), clipAtMousePx(&app, 100, 100, 0, lane_x, step_px, scroll_x, zoom));

    // 三区（1px 宽）：命中窗口 9px → 左 3 / 中 3 / 右 3
    try std.testing.expectEqual(model.ClipHitMode.left, clipHitMode(r.x, r.w, 96));
    try std.testing.expectEqual(model.ClipHitMode.left, clipHitMode(r.x, r.w, 98));
    try std.testing.expectEqual(model.ClipHitMode.body, clipHitMode(r.x, r.w, 99));
    try std.testing.expectEqual(model.ClipHitMode.body, clipHitMode(r.x, r.w, 100));
    try std.testing.expectEqual(model.ClipHitMode.body, clipHitMode(r.x, r.w, 101));
    try std.testing.expectEqual(model.ClipHitMode.right, clipHitMode(r.x, r.w, 102));
    try std.testing.expectEqual(model.ClipHitMode.right, clipHitMode(r.x, r.w, 104));

    // 常规宽度（≥ 24px）：左右各 8px，中间移动
    try std.testing.expectEqual(model.ClipHitMode.left, clipHitMode(100, 48, 108));
    try std.testing.expectEqual(model.ClipHitMode.body, clipHitMode(100, 48, 109));
    try std.testing.expectEqual(model.ClipHitMode.body, clipHitMode(100, 48, 139));
    try std.testing.expectEqual(model.ClipHitMode.right, clipHitMode(100, 48, 140));

    // **穷举 1..64px**：三区都在，且只能按“左 → 中 → 右”出现（不交叉）
    var w: i32 = 1;
    while (w <= 64) : (w += 1) {
        var seen: u3 = 0;
        var prev: u3 = 0;
        var x: i32 = 100 - clip_hit_tol_px;
        while (x <= 100 + w + clip_hit_tol_px) : (x += 1) {
            const ord: u3 = switch (clipHitMode(100, w, x)) {
                .left => 1,
                .body => 2,
                .right => 4,
            };
            try std.testing.expect(ord >= prev);
            seen |= ord;
            prev = ord;
        }
        try std.testing.expectEqual(@as(u3, 7), seen);
    }
}

test "playlist: 片段内音符预览——拖左右边缘时逐像素不抖（绝对步换算）" {
    // 历史 bug：预览 x 用过 `clip_x + trunc(s*clip_w/len)`，而 `clipXW` 两条边各自
    // `round()`；U=3840 后每步像素不再总是整数 → 宽度带 ±0.5px 误差随左端位置搜动
    // → 拖边缘时整片音符预览抖 ±1px（实测反馈）。
    //
    // 参数自检：第一组 `0.3 px/步` 是**旧写法必抖档**（实测 41 个拖动位置里出现 2~5 种 x），
    // 用这组才能保证这个测试真能拦住回退。
    const step_px: f32 = util.pianoStepPx(); // U=3840 → 0.125 px/步
    const scroll_x: i32 = 0;
    const configs = [_]struct { lane_x: i32, zoom: f32, start: i32, len: i32, notes: []const i32 }{
        .{ .lane_x = 200, .zoom = 2.4, .start = 400, .len = 160, .notes = &.{ 0, 40, 100 } }, // 0.3 px/步（旧写法必抖）
        .{ .lane_x = 200, .zoom = 20.0, .start = 3840, .len = 960, .notes = &.{ 0, 100, 480, 900 } }, // 2.5 px/步
    };

    inline for (configs) |cfg| {
        const note_len: i32 = 40;
        for (cfg.notes) |nstep| {
            const tl: i32 = cfg.start + nstep; // 时间轴步（窗口从 0 起 → 无偏移）
            const r0 = clipXW(.{ .track = 0, .start = cfg.start, .len = cfg.len, .pattern = 0, .offset = 0 }, cfg.lane_x, step_px, scroll_x, cfg.zoom);
            const base = previewNoteSpan(tl, note_len, r0.x, r0.w, cfg.lane_x, step_px, scroll_x, cfg.zoom);
            try std.testing.expect(base != null); // 防“两边都是 null → 空过”
            // 左缘往外拖 d 步：start-d / len+d / offset-d（内容在时间轴上不动）
            for (1..41) |di| {
                const d: i32 = @intCast(di);
                const rl = clipXW(.{ .track = 0, .start = cfg.start - d, .len = cfg.len + d, .pattern = 0, .offset = -d }, cfg.lane_x, step_px, scroll_x, cfg.zoom);
                try std.testing.expectEqual(base, previewNoteSpan(tl, note_len, rl.x, rl.w, cfg.lane_x, step_px, scroll_x, cfg.zoom));
            }
            // 右缘往外拖 d 步：len+d（内容不动）
            for (1..41) |di| {
                const d: i32 = @intCast(di);
                const rr = clipXW(.{ .track = 0, .start = cfg.start, .len = cfg.len + d, .pattern = 0, .offset = 0 }, cfg.lane_x, step_px, scroll_x, cfg.zoom);
                try std.testing.expectEqual(base, previewNoteSpan(tl, note_len, rr.x, rr.w, cfg.lane_x, step_px, scroll_x, cfg.zoom));
            }
        }
    }

    // 撑出右端的音符：拖右缘只能“逐步露出来”，**左端不得飘**（旧写法会飘）
    {
        const cfg = configs[1];
        const note_len: i32 = 120;
        const r0 = clipXW(.{ .track = 0, .start = cfg.start, .len = cfg.len, .pattern = 0, .offset = 0 }, cfg.lane_x, step_px, scroll_x, cfg.zoom);
        const base = previewNoteSpan(cfg.start + 955, note_len, r0.x, r0.w, cfg.lane_x, step_px, scroll_x, cfg.zoom).?;
        for (1..61) |di| {
            const d: i32 = @intCast(di);
            const rr = clipXW(.{ .track = 0, .start = cfg.start, .len = cfg.len + d, .pattern = 0, .offset = 0 }, cfg.lane_x, step_px, scroll_x, cfg.zoom);
            const sr = previewNoteSpan(cfg.start + 955, note_len, rr.x, rr.w, cfg.lane_x, step_px, scroll_x, cfg.zoom).?;
            try std.testing.expectEqual(base.x, sr.x); // 左端不动
            try std.testing.expect(sr.w >= base.w); // 只会变宽（露出来）
        }
    }

    // 裁切：音符起点在片段左边缘之外 → 从 clip_x 起画（不超出片段）
    const rc = clipXW(.{ .track = 0, .start = 3840, .len = 960, .pattern = 0, .offset = 0 }, 200, step_px, scroll_x, 20.0);
    const clamped = previewNoteSpan(3640, 400, rc.x, rc.w, 200, step_px, scroll_x, 20.0).?;
    try std.testing.expectEqual(rc.x, clamped.x);
    try std.testing.expect(clamped.x + clamped.w <= rc.x + rc.w);
    // 完全在片段之外 → null（不画）
    try std.testing.expect(previewNoteSpan(3440, 300, rc.x, rc.w, 200, step_px, scroll_x, 20.0) == null);
    try std.testing.expect(previewNoteSpan(4800, 100, rc.x, rc.w, 200, step_px, scroll_x, 20.0) == null);
}

//! 力度/声像编辑轨（钢琴卷帘底部；见 `docs/note-lane.md`）。
//!
//! - 单轨 + 模式切换（力度 / 声像），轨道头 = `toggle2` 双段按钮；
//! - 横坐标与音符区**同一映射**（`lane_x + step*step_ws − scroll_s`）；
//! - 每音符一根柱条：力度从底向上、声像从中线双向（上 = 右、下 = 左）；
//!   末端 = 白色正方形（值标记；全部方块置顶、不被任何柱体遮挡）；
//! - 拖编辑区（起点任意）= 绝对画笔（跟鼠标 y + 横扫刷过路径上的柱条）；
//!   有选区时只刷选中的柱条；**编辑区不改选区**（选区只由钢琴窗建立）；
//! - Alt+滚轮 = 调力度/声像（有选区 → 全部选中整体增减；否则最近柱条末端）；
//! - 双击重置默认；右键不响应（防误删）；
//! - 拖动中不逐帧重扫调度（防事件风暴）；松手由调用方提交历史
//!   （`commitHistory` → `rescanForEdit`，正在响的音符改值下次触发生效）；
//! - **Alt+滚轮走手势合并**（`touchGesture`：起手提交 + 静置钉值）——
//!   每一滚（含续接）即时重扫调度（修“不及时生效”）。

const std = @import("std");
const r_mod = @import("render.zig");
const model = @import("model.zig");
const note_preview = @import("note_preview.zig");
const app_mod = @import("app.zig");
const Ui = @import("ui.zig").Ui;
const util = @import("view_util.zig");
const view_lane = @import("view_lane.zig");

const App = app_mod.App;
const NoteLaneMode = app_mod.NoteLaneMode;

/// 编辑轨最小高度（像素）——再矮就放不下柱条 + 轨道头文字
pub const min_h: i32 = 44;
/// 编辑轨最大高度占内容区的比例（35%）
pub const max_frac: f32 = 0.35;
/// 柱条纵向内缩（上下各留白；值域映射的可用高度 = lane_h − 2*inset）
const inset: i32 = 0; // 值轴**不内缩**（0 → 底边、1 → 顶边；与 `view_lane.yOf` 同一映射）
/// 柱条宽度范围
const bar_w_min: i32 = 4;
const bar_w_max: i32 = 8;

// ── 值 ↔ 像素映射（纯函数，可单测）──

/// 力度 → 柱条高度（像素；`avail` = 可用高度）。1..127 映射到 1..avail。
pub fn velBarH(vel: f32, avail: i32) i32 {
    const v = std.math.clamp(vel, 1.0, 127.0);
    const h: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(avail)) * v / 127.0));
    return @max(1, h);
}

/// 鼠标 y → 力度（`top`/`avail` = 柱条区顶部与高度；向上 = 增大）
pub fn velFromY(mouse_y: i32, top: i32, avail: i32) f32 {
    const from_bottom = top + avail - mouse_y; // 距底高度
    const v = @as(f32, @floatFromInt(from_bottom)) * 127.0 / @as(f32, @floatFromInt(@max(1, avail)));
    return std.math.clamp(@round(v), 1.0, 127.0);
}

/// 声像 → 柱条高度（中线起，双向；返回相对中线的像素偏移，正 = 向上 = 右）
/// 声像域：**0..1**（0.5 = 居中）——全项目只有这一个声像域。
pub fn panBarH(pan: f32, avail: i32) i32 {
    const p = std.math.clamp(pan, 0.0, 1.0);
    const half: f32 = @floatFromInt(@divTrunc(avail, 2));
    return @intFromFloat(@round((p - 0.5) * 2.0 * half));
}

/// 鼠标 y → 声像（中线 `mid_y`；上 = 右）。中线 ±1 像素吸附回 0.5（好居中）。
pub fn panFromY(mouse_y: i32, mid_y: i32, avail: i32) f32 {
    const dy: i32 = mid_y - mouse_y; // 上为正
    if (@abs(dy) <= 1) return 0.5; // 中线吸附
    const half: f32 = @floatFromInt(@max(1, @divTrunc(avail, 2)));
    return std.math.clamp(0.5 + @as(f32, @floatFromInt(dy)) / (2.0 * half), 0.0, 1.0);
}

/// 读音符的当前模式值（力度 1..127 / 声像 0..1）
fn noteValue(nt: model.Note, mode: NoteLaneMode) f32 {
    return if (mode == .velocity) @floatFromInt(nt.velocity) else nt.pan;
}

/// 写音符的当前模式值（钳制；力度落整数格）
fn setNoteValue(nt: *model.Note, mode: NoteLaneMode, v: f32) void {
    if (mode == .velocity) {
        nt.velocity = @intFromFloat(std.math.clamp(@round(v), 1.0, 127.0));
    } else {
        nt.pan = std.math.clamp(v, 0.0, 1.0);
    }
}

/// 绘制 + 交互（由 `view_pianoroll.draw` 在音符区之后调用）。
/// 返回 true = 本帧有改动（调用方据此 coalesce 提交历史）。
/// - `lane_x`/`step_ws`/`scroll_s`/`scroll_x`/`zoom`：与音符区**同一帧**的坐标映射
///   （`scroll_s` 屏幕像素 / `scroll_x` 内容像素——由调用方传帧首快照，本函数内含网格绘制）；
/// - `y`/`h`：编辑轨矩形（不含分割条）；`head_w`：轨道头宽（= 琴键列宽）。
pub fn draw(
    ui: *Ui,
    app: *App,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    lane_x: i32,
    step_ws: f32,
    scroll_s: f32,
    scroll_x: i32,
    zoom: f32,
    pattern: i32,
    snap_steps: i32,
) bool {
    const head_x = x;
    const track_x = lane_x;
    const track_w = @max(1, x + w - lane_x);
    // ── **共用外壳**：底色 / 顶线 / 行头列分隔线 / 竖向网格 —— 与播放列表自动化区**同一份代码** ──
    //（横向值参考线仍各自画：它依赖本模式的值→像素映射，见下方 8/32 刻度）
    // 播放游标位置（**与卷帘/标尺同一映射**）：SONG 模式映射到当前片段局部，不在片段内不画
    const cur_vis = blk: {
        if (!app.sel.song_mode) break :blk @as(?f32, app.cursorDisplay(false));
        const c = app.patOriginClip() orelse break :blk null;
        if (model.clipSongToLocal(c, app.playback.song_step) == null) break :blk null;
        break :blk app.cursorDisplay(true) - @as(f32, @floatFromInt(c.start)) + @as(f32, @floatFromInt(c.offset));
    };
    view_lane.drawShell(ui, .{
        .x = x,
        .y = y,
        .w = w,
        .h = h,
        .lane_x = lane_x,
        .step_w = step_ws / @max(0.0001, zoom), // 内容步宽（drawShell 内部再乘 zoom）
        .zoom = zoom,
        .scroll_x = scroll_x,
        .bar_steps = app.steps_per_bar,
        .beat_steps = model.stepsPerBeat(app.time_den),
        .snap_steps = snap_steps,
        .g_snap = app.grid_min_px_snap,
        .g_beat = app.grid_min_px_beat,
        .g_bar = app.grid_min_px_bar,
        .cursor_step = cur_vis,
        .playing = app.playing,
    });

    // ── 行头列：**共用 lane 列表**（per-note 项 + 样式作用域的 MIDI CC 项）──
    // ── 行头列：**音符级**两种视图（力度 / 声像）──
    // 用户拍板：钢琴窗**只做音符级**控制；BPM / 通道 / 乐器音量声像等连续曲线全部归播放列表
    // 的自动化区（工程作用域），所以这里不再有 MIDI CC lane，也没有 envelope 曲线视图。
    var mode_changed = false;
    {
        const items = [_]struct { text: []const u8, mode: app_mod.NoteLaneMode }{
            .{ .text = "音符力度", .mode = .velocity },
            .{ .text = "音符声像", .mode = .pan },
        };
        var entries: [items.len]view_lane.ListEntry = undefined;
        for (items, 0..) |it, i| {
            entries[i] = .{ .text = it.text, .active = app.piano.lane_mode == it.mode };
        }
        if (view_lane.drawList(ui, head_x, y, h, util.piano_header_w, 22, &app.piano.lane_scroll, &entries).index) |hit| {
            const m = items[hit].mode;
            if (app.piano.lane_mode != m) {
                app.piano.lane_mode = m;
                mode_changed = true;
            }
        }
    }

    // 柱条区
    const top = y + inset;
    const avail = @max(8, h - inset * 2);
    const bar_w = std.math.clamp(@as(i32, @intFromFloat(step_ws * 4)), bar_w_min, bar_w_max);

    // 当前模式（**在 toggle2 之后读**——点击切换本帧就生效）
    const mode = app.piano.lane_mode;
    // 窗外暗化（同钢琴窗设计）：SONG 模式 + 锚窗口 → 窗外柱条/网格暗化；
    // PAT/无锚不暗化。内容画完后盖 scrim（半跨界柱条自动被切段）。
    const dim_x: ?[2]i32 = blk: {
        if (!app.sel.song_mode) break :blk null;
        const o = app.patOriginClip() orelse break :blk null;
        if (o.len <= 0) break :blk null;
        break :blk .{ barX(o.offset, track_x, step_ws, scroll_s), barX(o.offset + o.len, track_x, step_ws, scroll_s) };
    };
    const in_track = ui.hitRect(track_x, y, track_w, h);

    // ── Alt+滚轮：调力度/声像 ──
    // 有选区 → 全部选中整体增减；否则 → **柱条末端**距鼠标最近的一个。
    // 必须**在绘制之前**处理（本帧柱条就用新值画，不滞后一帧）。
    // 历史：走 `touchGesture`（**起手提交 + 静置钉值** → 一次连续滚轮 = 一条历史）。
    // 不许改为“返回给调用方置 `history_pending`”：那套是“松手提交一次”的拖动语义，
    // 而滚轮时鼠标没按着 → 帧末立即提交，每个刻度一条 = 刷屏（实测 bug）。
    if (ui.wheel != 0 and ui.wheel_alt and in_track) {
        const near = nearestNoteInLane(app, ui.mouse_x, ui.mouse_y, track_x, step_ws, scroll_s, pattern, bar_w, top, avail, mode);
        if (altWheelAdjust(app, mode, ui.wheel, near)) {
            app.touchGesture(if (mode == .velocity) "调整力度" else "调整声像");
        }
        ui.wheel = 0; // 消费（防下层钢琴窗再滚一次）
    }

    // ── 悬停读数（先算，供轨道头显示）──
    var hover_idx: ?usize = null;
    {
        const mi = hitNoteIndex(app, ui.mouse_x, ui.mouse_y, track_x, y, h, step_ws, scroll_s, pattern, bar_w);
        if (mi) |idx| hover_idx = idx;
    }

    // 轨道头第二行：读数（拖动中优先 → 本轨悬停 → **钢琴窗悬停** → “—”）；声像模式显示方向标签
    // 悬停列（整列提亮用；与“改值按列”同一语义）
    const hover_step: ?i32 = blk: {
        if (hover_idx) |idx| break :blk app.notes.items[idx].step;
        // 鼠标在钢琴窗音符上（不在本轨）：也点亮它那根柱条
        if (app.piano.hover_note) |idx| {
            if (idx < app.notes.items.len) break :blk app.notes.items[idx].step;
        }
        break :blk null;
    };
    {
        var buf: [32]u8 = undefined;
        const text: []const u8 = blk: {
            if (ui.active_id == 7001 and app.piano.lane_drag_dirty) {
                break :blk readoutText(&buf, mode, valueFromY(mode, ui.mouse_y, top, avail));
            }
            if (hover_idx) |idx| {
                break :blk readoutText(&buf, mode, noteValue(app.notes.items[idx], mode));
            }
            // **钢琴窗 hover 的音符**：鼠标在音符区指着哪颗，行头就显示它此刻的力度/声像
            if (app.piano.hover_note) |idx| {
                if (idx < app.notes.items.len) {
                    break :blk readoutText(&buf, mode, noteValue(app.notes.items[idx], mode));
                }
            }
            break :blk "—";
        };
        // 读数固定行在列表**上方**（`drawList` 的 `top_row` = 22 就是给它留的位置）：
        // y+5 起画（字体行高 ~13）→ 到 y+18 结束，不会压到第一行项（y+26 起）。
        // 旧版写的 `y + 22` 直接和“音符力度”那一行叠在一起（实测重叠）。
        ui.labelClipped(text, head_x + 2, y + 5, util.piano_header_w - 4, ui.theme.text_dim);
    }
    {
        // 横向参考线：与包络视图**同一个函数**（1/8 等分；中线只画一次）
        view_lane.drawValueGrid(ui, .{ .x = track_x, .y = top, .w = track_w, .h = avail }, avail >= 64);
        // 声像模式：两端提示 R（上）/ L（下）
        if (mode == .pan) {
            ui.label("R", x + w - 14, top, ui.theme.text_dim);
            ui.label("L", x + w - 14, top + avail - 12, ui.theme.text_dim);
        }
    }

    // ── 柱条绘制：柱体（长→短、未选中→选中）+ 末端白方块（全部置顶）──
    // 叠放规则（后画的盖住先画的）：
    //   ① 柱体：未选中组（长 → 短）→ 选中组（长 → 短）——选中高亮竖线完整可见
    //   ② 末端白方块：**全部柱体之后**统一画（长 → 短）——任何方块
    //      都不被其他音符的竖条遮住（否则选中柱会盖住比它低的方块）
    {
        const saved = ui.renderer.pushClip(track_x, y, track_w, h);
        defer ui.renderer.popClip(saved);
        // 幽灵柱条（**同样式、其它乐器**；灰——只读参考、无交互；画在真实柱条之前）：
        // 与钢琴卷帘的幽灵音符同一约定（同样式其它乐器、不参与命中/拖动）。
        // 力度/声像两种模式共用值域坐标——幽灵与真实柱同几何，仅颜色区分。
        // 可见步域窗口（柱条绘制/收集都只在这个范围里找候选）
        const lane_win_lo: i32 = @as(i32, @intFromFloat(@floor(scroll_s / step_ws))) - 1;
        const lane_win_hi: i32 = @as(i32, @intFromFloat(@ceil((scroll_s + @as(f32, @floatFromInt(track_w))) / step_ws))) + 1;
        {
            const GC = struct {
                ui: *Ui,
                track_x: i32,
                track_w: i32,
                step_ws: f32,
                scroll_s: f32,
                bar_w: i32,
                mode: NoteLaneMode,
                top: i32,
                avail: i32,
                sel_inst: i32,
            };
            const gc = GC{
                .ui = ui,
                .track_x = track_x,
                .track_w = track_w,
                .step_ws = step_ws,
                .scroll_s = scroll_s,
                .bar_w = bar_w,
                .mode = mode,
                .top = top,
                .avail = avail,
                .sel_inst = app.sel.instrument,
            };
            note_preview.forEachInWindow(app, pattern, null, lane_win_lo, lane_win_hi, gc, struct {
                fn cb(c: GC, a: *const App, ni: usize) void {
                    const nt = a.notes.items[ni];
                    if (nt.instrument == c.sel_inst) return;
                    const bx = barX(nt.step, c.track_x, c.step_ws, c.scroll_s);
                    if (bx + c.bar_w < c.track_x or bx > c.track_x + c.track_w) return;
                    const v = noteValue(nt, c.mode);
                    const tip_y: i32 = if (c.mode == .velocity)
                        c.top + c.avail - velBarH(v, c.avail)
                    else
                        c.top + @divTrunc(c.avail, 2) - panBarH(v, c.avail);
                    const baseline: i32 = if (c.mode == .velocity)
                        c.top + c.avail
                    else
                        c.top + @divTrunc(c.avail, 2);
                    const lo = @min(tip_y, baseline);
                    const hi = @max(tip_y, baseline);
                    c.ui.renderer.fillRect(bx, lo, c.bar_w, @max(1, hi - lo + 1), c.ui.theme.ghost_note);
                    // 幽灵音符也给一个末端方块（**与本乐器同尺寸**、颜色偏暗的灰）：
                    // 目的 = 能看出**其它乐器**的力度/声像，而不是一条条叠在一起的白条（用户要求）。
                    const gdot: i32 = @max(c.bar_w, @divTrunc(c.bar_w * 3, 2));
                    const gcol = r_mod.rgb(150, 150, 150);
                    c.ui.renderer.fillRect(bx + @divTrunc(c.bar_w - gdot, 2), tip_y - @divTrunc(gdot, 2), gdot, gdot, gcol);
                }
            }.cb);
        }
        // 收集可见柱条（当前样式 + 乐器；x 在视野内），按柱高降序排序
        const LaneBar = struct { idx: usize, len_px: i32, selected: bool };
        var bars: [1024]LaneBar = undefined;
        var n: usize = 0;
        const CollCtx = struct {
            bars: *[1024]LaneBar,
            n: *usize,
            track_x: i32,
            track_w: i32,
            step_ws: f32,
            scroll_s: f32,
            bar_w: i32,
            mode: NoteLaneMode,
            avail: i32,
        };
        const cctx = CollCtx{
            .bars = &bars,
            .n = &n,
            .track_x = track_x,
            .track_w = track_w,
            .step_ws = step_ws,
            .scroll_s = scroll_s,
            .bar_w = bar_w,
            .mode = mode,
            .avail = avail,
        };
        note_preview.forEachInWindow(app, pattern, app.sel.instrument, lane_win_lo, lane_win_hi, cctx, struct {
            fn cb(c: CollCtx, a: *const App, ni: usize) void {
                const nt = a.notes.items[ni];
                const bx = barX(nt.step, c.track_x, c.step_ws, c.scroll_s);
                if (bx + c.bar_w < c.track_x or bx > c.track_x + c.track_w) return;
                if (c.n.* >= c.bars.len) return;
                const v = noteValue(nt, c.mode);
                const len_px: i32 = if (c.mode == .velocity) velBarH(v, c.avail) else @intCast(@abs(panBarH(v, c.avail)));
                c.bars[c.n.*] = .{ .idx = ni, .len_px = len_px, .selected = nt.selected };
                c.n.* += 1;
            }
        }.cb);
        std.mem.sort(LaneBar, bars[0..n], {}, struct {
            fn less(_: void, a: LaneBar, b: LaneBar) bool {
                return a.len_px > b.len_px; // 降序：长的先画、短的叠在上
            }
        }.less);
        const white = r_mod.rgb(240, 250, 244);
        // 末端方块边长：比柱宽大 1.5 倍（**以原方块中心为锚点**放大：横竖各偏移 (dot-bar_w)/2）
        const dot: i32 = @max(bar_w, @divTrunc(bar_w * 3, 2));
        // ① 柱体：未选中组 → 选中组
        for ([_]bool{ false, true }) |want_selected| {
            for (bars[0..n]) |b| {
                if (b.selected != want_selected) continue;
                const nt = app.notes.items[b.idx];
                const v = noteValue(nt, mode);
                // 悬停列**提亮**（比白描边简单：不做额外 pass、也不会盖住任何东西）
                const hovered_col = hover_step != null and nt.step == hover_step.?;
                const base = if (nt.selected) ui.theme.note_selected else ui.theme.waveform;
                const col = if (hovered_col) brighten(base) else base;
                const bx = barX(nt.step, track_x, step_ws, scroll_s);
                const tip_y: i32 = if (mode == .velocity)
                    top + avail - velBarH(v, avail)
                else
                    top + @divTrunc(avail, 2) - panBarH(v, avail);
                const baseline: i32 = if (mode == .velocity)
                    top + avail // 力度：柱从轨道底向上
                else
                    top + @divTrunc(avail, 2); // 声像：从中线双向
                const lo = @min(tip_y, baseline);
                const hi = @max(tip_y, baseline);
                ui.renderer.fillRect(bx, lo, bar_w, @max(1, hi - lo + 1), col);
            }
        }
        // ② 末端白方块：全部置顶（长 → 短，短柱方块最终可见）
        for (bars[0..n]) |b| {
            const nt = app.notes.items[b.idx];
            const v = noteValue(nt, mode);
            const bx = barX(nt.step, track_x, step_ws, scroll_s);
            const tip_y: i32 = if (mode == .velocity)
                top + avail - velBarH(v, avail)
            else
                top + @divTrunc(avail, 2) - panBarH(v, avail);
            // 选中的音符用**更深的橙黄**（同 `theme.note_selected` 色系），未选中仍近白
            // 悬停列：方块也跟着提亮（与柱体同一套 `brighten`）
            const dbase = if (b.selected) r_mod.rgb(228, 150, 40) else white;
            const dcol = if (hover_step != null and nt.step == hover_step.?) brighten(dbase) else dbase;
            ui.renderer.fillRect(bx + @divTrunc(bar_w - dot, 2), tip_y - @divTrunc(dot, 2), dot, dot, dcol);
        }
        // 窗外暗化（见顶部 `dim_x`）：内容之后盖 scrim；右缘分界线 1px
        if (dim_x) |dx| {
            const scrim: u32 = (@as(u32, 120) << 24) | 0x000000;
            if (dx[0] > track_x) ui.renderer.fillRect(track_x, y, @min(dx[0], track_x + track_w) - track_x, h, scrim);
            if (dx[1] < track_x + track_w) {
                const s0 = @max(dx[1], track_x);
                ui.renderer.fillRect(s0, y, track_x + track_w - s0, h, scrim);
            }
            if (dx[1] >= track_x and dx[1] <= track_x + track_w) ui.renderer.vline(dx[1], y, h, ui.theme.text_dim);
        }
    }

    // ── 交互 ──
    var changed = false;
    const mi = hitNoteIndex(app, ui.mouse_x, ui.mouse_y, track_x, y, h, step_ws, scroll_s, pattern, bar_w);

    // 按下：决定拖动模式（画笔 / 双击重置）
    // **编辑区不改选区**（实测设计：力度/声像编辑不应反过来改音符选区——
    // 选区只能由钢琴窗本身建立/取消）：单击柱条/空白都只启动画笔。
    // **起点不必在柱条上**：编辑区任意位置按下都能启动画笔拖动（横扫
    // 刷过路径上的音符）——只在柱条上才能起拖会让“从空列开始画曲线”失效。
    // 画笔范围 = **按下瞬间**的选区状态（有选中 → 只编辑选中的；否则自由刷）。
    if (ui.mouse_pressed and in_track) {
        app.piano.lane_paint_selected_only = anyNoteSelected(app, pattern);
        if (mi) |idx| {
            if (ui.mouse_double) {
                // 双击：重置默认值（立即提交历史）
                setNoteValue(&app.notes.items[idx], mode, if (mode == .velocity) model.default_velocity else model.default_pan);
                // 该音符成为“上一个”参考（新音符放置沿用其 长度/力度/声像）
                app.piano.rememberNote(app.notes.items[idx]);
                app.piano.lane_drag_dirty = true;
                changed = true;
            } else {
                app.piano.lane_drag_dirty = false;
                app.piano.lane_last_x = ui.mouse_x;
                app.piano.lane_last_val = valueFromY(mode, ui.mouse_y, top, avail);
                ui.active_id = 7001;
            }
        } else {
            // 空处按下：启动画笔（横扫起点任意；选区存在时仍只编辑选中的）
            app.piano.lane_drag_dirty = false;
            app.piano.lane_last_x = ui.mouse_x;
            app.piano.lane_last_val = valueFromY(mode, ui.mouse_y, top, avail);
            ui.active_id = 7001;
        }
    }

    // 拖动中：绝对画笔（柱条跟鼠标 y 定值；横扫按 x 序**插值补齐**中间列）
    // 注：拖动中**不要求**鼠标在轨内（拖到顶/出界仍继续——
    // `valueFromY` 自行钳制值域，标准拖拽手感）
    if (ui.active_id == 7001 and ui.mouse_down) {
        const target = valueFromY(mode, ui.mouse_y, top, avail);
        // 采样 x 钳到轨内（拖出界时不刷到滚出视野的不可见音符）。
        const last_x = app.piano.lane_last_x;
        const x0 = std.math.clamp(@min(last_x, ui.mouse_x), track_x, track_x + track_w - 1);
        const x1 = std.math.clamp(@max(last_x, ui.mouse_x), track_x, track_x + track_w - 1);
        var sx = x0;
        while (sx <= x1) : (sx += @max(1, bar_w)) {
            if (paintAt(app, sx, target, track_x, step_ws, scroll_s, pattern, bar_w, mode, app.piano.lane_paint_selected_only)) changed = true;
        }
        const mx = std.math.clamp(ui.mouse_x, track_x, track_x + track_w - 1);
        if (paintAt(app, mx, target, track_x, step_ws, scroll_s, pattern, bar_w, mode, app.piano.lane_paint_selected_only)) changed = true;
        app.piano.lane_last_x = ui.mouse_x;
        if (changed) {
            app.piano.lane_drag_dirty = true;
            // 刚画笔编辑的值成为“上一个”参考（与“长度跟随”同一交互逻辑；
            // 新音符放置沿用其 长度/力度/声像）
            switch (mode) {
                .velocity => app.piano.last_note_velocity = @intFromFloat(@round(target)),
                .pan => app.piano.last_note_pan = target,
            }
        }
    }

    // 松手：清拖动状态（历史由调用方经 `history_pending` coalesce 提交）
    if (ui.active_id == 7001 and !ui.mouse_down) {
        ui.active_id = 0;
        app.piano.lane_last_x = -1;
        app.piano.lane_paint_selected_only = false;
        app.piano.lane_drag_dirty = false;
    }

    if (mode_changed) {
        // 模式切换：清拖动残留
        ui.active_id = 0;
        app.piano.lane_last_x = -1;
        app.piano.lane_drag_dirty = false;
    }
    // **只返回拖动/画笔改动**：滚轮改值已经走 `touchGesture`（起手提交 + 静置钉值），
    // 不能再让调用方置 `history_pending`（那是“松手提交一次”的拖动语义；
    // 鼠标没按着 → 帧末立刻提交 → 每个滚轮刻度一条历史 = 刷屏，实测 bug）。
    return changed;
}

/// 声像读数（**0..1，两位小数**；0.50 = 居中）
fn panLabel(buf: []u8, pan: f32) []const u8 {
    return std.fmt.bufPrint(buf, "声像 {d:.2}", .{std.math.clamp(pan, 0.0, 1.0)}) catch "";
}

/// 行头读数文本（**拖动中 / 本轨悬停 / 钢琴窗悬停共用一份格式**）：
/// 力度整数无小数、声像两位小数带方向域（0..1）。
pub fn readoutText(buf: []u8, mode: NoteLaneMode, v: f32) []const u8 {
    return if (mode == .velocity)
        std.fmt.bufPrint(buf, "力度 {d}", .{v}) catch ""
    else
        panLabel(buf, v);
}

/// 柱条左缘屏幕 x（与音符区同一映射）
fn barX(step: i32, lane_x: i32, step_ws: f32, scroll_s: f32) i32 {
    return lane_x + @as(i32, @intFromFloat(@as(f32, @floatFromInt(step)) * step_ws - scroll_s));
}

/// 命中柱条：返回音符下标（按 x 覆盖范围 + y 在轨道内；优先最近的 x）
/// 力度/声像编辑区的命中半宽（≈1.5cm @96dpi；**与缩放无关**）。
/// 命中与画笔（`hitNoteIndex` / `paintAt`）必须用同一个值——否则会出现
/// “hover 能选中、点击/拖动却改不到”的不一致（实测 bug）。
const lane_hit_tol: i32 = 30;

/// 颜色提亮（悬停用）：各通道向 255 靠拢 30%，保留色相
fn brighten(c: r_mod.Color) r_mod.Color {
    const r: u32 = (c & 0xFF) * 13 / 10;
    const g: u32 = ((c >> 8) & 0xFF) * 13 / 10;
    const b: u32 = ((c >> 16) & 0xFF) * 13 / 10;
    const rc: u32 = @min(255, r);
    const gc: u32 = @min(255, g);
    const bc: u32 = @min(255, b);
    return (c & 0xFF000000) | (bc << 16) | (gc << 8) | rc;
}

fn hitNoteIndex(
    app: *App,
    mouse_x: i32,
    mouse_y: i32,
    track_x: i32,
    y: i32,
    h: i32,
    step_ws: f32,
    scroll_s: f32,
    pattern: i32,
    bar_w: i32,
) ?usize {
    if (mouse_y < y or mouse_y > y + h) return null;
    if (step_ws <= 0) return null;
    var best: ?usize = null;
    var best_dx: i32 = std.math.maxInt(i32);
    // 命中半宽见 `lane_hit_tol`（≈1.5cm；与缩放无关）。
    // 区间重叠时由下面的 `dx < best_dx` 取“离鼠标最近的那一列”。
    // **只扫鼠标所在（±1）的时间桶**（与钢琴窗 `noteAtMousePx` 同一套索引，随
    // `notes_ver` 失效；以前是每帧全量扫 `notes`）。桶远比命中容差宽，±1 足够。
    app.ensureNoteIndex(pattern);
    const ix = &app.note_index;
    const nb: usize = ix.starts.items.len - 1;
    if (nb == 0) return null;
    const mx_f: f32 = @as(f32, @floatFromInt(mouse_x - track_x));
    const step_at: i32 = @intFromFloat(@floor((mx_f + scroll_s) / step_ws));
    const b_at: i32 = @divFloor(step_at, @import("app.zig").bucket_units);
    var bb: i32 = @max(0, b_at - 1);
    const b_end: i32 = @min(b_at + 1, @as(i32, @intCast(nb)) - 1);
    while (bb <= b_end) : (bb += 1) {
        const b: usize = @intCast(bb);
        const lo_i: usize = ix.starts.items[b];
        const hi_i: usize = ix.starts.items[b + 1];
        for (ix.items.items[lo_i..hi_i]) |ni| {
            const i: usize = ni;
            if (i >= app.notes.items.len) continue; // 防御：索引过期也只漏扫，不越界
            const nt = app.notes.items[i];
            if (nt.pattern != pattern or nt.instrument != app.sel.instrument) continue;
            const bx = barX(nt.step, track_x, step_ws, scroll_s);
            if (mouse_x >= bx - lane_hit_tol and mouse_x < bx + bar_w + lane_hit_tol) {
                const dx: i32 = @intCast(@abs(mouse_x - (bx + @divTrunc(bar_w, 2))));
                var take = dx < best_dx;
                if (!take and dx == best_dx) {
                    if (best) |b2| {
                        // 同距（叠放柱条同 x）：层级规则——左端更右 / 数组序更大者在上
                        //（(step, 下标) 是全序，桶迭代顺序不影响结果）
                        const bn = app.notes.items[b2];
                        if (nt.step > bn.step or (nt.step == bn.step and i > b2)) take = true;
                    }
                }
                if (take) {
                    best_dx = dx;
                    best = i;
                }
            }
        }
    }
    return best;
}

/// 鼠标 y → 当前模式的值（力度 1..127 / 声像 0..1）
fn valueFromY(mode: NoteLaneMode, mouse_y: i32, top: i32, avail: i32) f32 {
    return if (mode == .velocity)
        velFromY(mouse_y, top, avail)
    else
        panFromY(mouse_y, top + @divTrunc(avail, 2), avail);
}

/// 绝对画笔（单点）：把 `mouse_x` 覆盖的柱条刷成 `target`。
/// 返回 true = 有音符被改动。
/// 当前样式 + 乐器下是否有选中的音符（画笔范围判定用）
fn anyNoteSelected(app: *App, pattern: i32) bool {
    for (app.notes.items) |o| {
        if (o.selected and o.pattern == pattern and o.instrument == app.sel.instrument) return true;
    }
    return false;
}

/// 绝对画笔（单点）：把 `mouse_x` 覆盖的柱条刷成 `target`。
/// `selected_only`（按下瞬间判定，见 `draw`）：true = 只编辑选中的柱条；
/// false = 自由刷（画曲线就靠它）。
/// 返回 true = 有音符被改动。
fn paintAt(
    app: *App,
    mouse_x: i32,
    target: f32,
    track_x: i32,
    step_ws: f32,
    scroll_s: f32,
    pattern: i32,
    bar_w: i32,
    mode: NoteLaneMode,
    selected_only: bool,
) bool {
    if (step_ws <= 0) return false;
    // 与 `hitNoteIndex` 同一套**时间桶索引**（±1 桶找列；列 = 音符起点，与长度无关）
    app.ensureNoteIndex(pattern);
    const ix = &app.note_index;
    const nb: usize = ix.starts.items.len - 1;
    // ① 先找**离鼠标最近的那一列**（1cm 内可能有多列，一次只动一列）
    var best_step: ?i32 = null;
    var best_dx: i32 = std.math.maxInt(i32);
    if (nb > 0) {
        const mx_f: f32 = @as(f32, @floatFromInt(mouse_x - track_x));
        const step_at: i32 = @intFromFloat(@floor((mx_f + scroll_s) / step_ws));
        const b_at: i32 = @divFloor(step_at, @import("app.zig").bucket_units);
        var bb: i32 = @max(0, b_at - 1);
        const b_end: i32 = @min(b_at + 1, @as(i32, @intCast(nb)) - 1);
        while (bb <= b_end) : (bb += 1) {
            const b: usize = @intCast(bb);
            const lo_i: usize = ix.starts.items[b];
            const hi_i: usize = ix.starts.items[b + 1];
            for (ix.items.items[lo_i..hi_i]) |ni| {
                const i: usize = ni;
                if (i >= app.notes.items.len) continue; // 防御：索引过期也只漏扫，不越界
                const nt = &app.notes.items[i];
                if (nt.pattern != pattern or nt.instrument != app.sel.instrument) continue;
                if (selected_only and !nt.selected) continue;
                const bx = barX(nt.step, track_x, step_ws, scroll_s);
                if (mouse_x < bx - lane_hit_tol or mouse_x >= bx + bar_w + lane_hit_tol) continue;
                const dx: i32 = @intCast(@abs(mouse_x - (bx + @divTrunc(bar_w, 2))));
                if (dx < best_dx) {
                    best_dx = dx;
                    best_step = nt.step;
                }
            }
        }
    }
    const step = best_step orelse return false;
    // ② 该列上的**所有音符**（同 step，可能多个音高）都改成目标值（原设计：一列一起改）
    //    同一步的音符全在**同一个桶**里 → 只扫那一桶。
    var changed = false;
    if (nb > 0) {
        const b_i: i32 = @min(@max(0, @divFloor(step, @import("app.zig").bucket_units)), @as(i32, @intCast(nb)) - 1);
        const b: usize = @intCast(b_i);
        const lo_i: usize = ix.starts.items[b];
        const hi_i: usize = ix.starts.items[b + 1];
        for (ix.items.items[lo_i..hi_i]) |ni| {
            const i: usize = ni;
            if (i >= app.notes.items.len) continue; // 防御：索引过期也只漏扫，不越界
            const nt = &app.notes.items[i];
            if (nt.pattern != pattern or nt.instrument != app.sel.instrument) continue;
            if (selected_only and !nt.selected) continue;
            if (nt.step != step) continue;
            if (noteValue(nt.*, mode) == target) continue; // 已是目标值
            setNoteValue(nt, mode, target);
            changed = true;
        }
    }
    return changed;
}

/// 滚轮微调步长（每格滚轮改变的值：力度 4、声像 0.02）
pub const wheel_step: i32 = 4;

/// 单步增减 + 跨默认值吸附（B 方案；选区/单音符两分支共用）。
/// 吸附仅对**细调**生效（|dv| ≤ 8 = 最多 2 格滚轮）——大跨度快滚是粗操作，
/// 不该被默认值"磁住"（否则猛滚会被拦在半路；既有测试的 +100 格钳到 127 不变）。
fn steppedValue(mode: NoteLaneMode, old: f32, dv: f32) f32 {
    var v = old + dv;
    if (@abs(dv) <= 8.0 * stepUnit(mode)) {
        const def: f32 = if (mode == .velocity) @floatFromInt(model.default_velocity) else model.default_pan;
        if ((old < def and v >= def) or (old > def and v <= def)) v = def;
    }
    return v;
}

/// 一个"值单位"对应的量：力度 = 1，声像 = 1/127（让滚轮/吸附逻辑两种模式共用）。
fn stepUnit(mode: NoteLaneMode) f32 {
    return if (mode == .velocity) 1.0 else 1.0 / 127.0;
}

/// Alt+滚轮：调整力度/声像。规则：
/// - 有**选中**音符 → 全部选中的音符整体增减（轮廓基本保持，跨默认值吸附）；
/// - 否则 → 只调**距离鼠标最近**的一个音符（同样吸附）。
/// `nearest` 由调用方算好（钢琴窗/编辑轨的“最近”标准不同——见
/// `nearestNoteInPiano` / `nearestNoteInLane`）。
/// 返回 true = 有改动（调用方用 `touchGesture` 记 coalesce 历史）。
pub fn altWheelAdjust(app: *App, mode: NoteLaneMode, delta_steps: i32, nearest: ?usize) bool {
    // 一格滚轮 = 力度 4 / 声像 4/127 ≈ 0.0315
    const dv = @as(f32, @floatFromInt(delta_steps * wheel_step)) * stepUnit(mode);
    if (dv == 0) return false;
    // 有选中 → 整体调整
    var any_selected = false;
    for (app.notes.items) |o| {
        if (o.selected) {
            any_selected = true;
            break;
        }
    }
    if (any_selected) {
        // 选区：整体增减（轮廓基本保持）——**同样吸附默认值**（用户实测：有选中时
        // 滚到底再滚回必须也能精确落回 100/64；跨过瞬间多音符可能 1 格参差，
        // 随即恢复同相——一致性优先）。
        for (app.notes.items) |*o| {
            if (!o.selected) continue;
            setNoteValue(o, mode, steppedValue(mode, noteValue(o.*, mode), dv));
        }
        app.touchNotes(); // 力度/声像也是调度内容：不标脏 → 播放跟不上（实测 bug）
        return true;
    }
    if (nearest) |idx| {
        const o = &app.notes.items[idx];
        setNoteValue(o, mode, steppedValue(mode, noteValue(o.*, mode), dv));
        app.touchNotes(); // 同上
        return true;
    }
    return false;
}

/// 钢琴窗：距鼠标最近的音符（距离 = 到音符**矩形**的曼哈顿距离，
/// 鼠标在矩形内则距离 0）。O(n) 扫描——工程音符数千级，单次滚轮事件
/// 完全可接受（只在 alt+滚轮时调用，不是每帧）。
pub fn nearestNoteInPiano(
    app: *App,
    mouse_x: i32,
    mouse_y: i32,
    lane_x: i32,
    lane_y: i32,
    step_ws: f32,
    scroll_s: f32,
    key_h: i32,
    scroll_y: i32,
    pattern: i32,
) ?usize {
    var best: ?usize = null;
    var best_d: i64 = std.math.maxInt(i64);
    for (app.notes.items, 0..) |nt, i| {
        if (nt.pattern != pattern or nt.instrument != app.sel.instrument) continue;
        const nx = lane_x + @as(i32, @intFromFloat(@as(f32, @floatFromInt(nt.step)) * step_ws - scroll_s));
        const ny = lane_y + (127 - nt.pitch) * key_h - scroll_y;
        const nw = @max(1, @as(i32, @intFromFloat(@as(f32, @floatFromInt(nt.len)) * step_ws)));
        const nh = key_h - 1;
        // 到矩形的距离（点在矩形内 → 0）
        const dx: i64 = if (mouse_x < nx) nx - mouse_x else if (mouse_x >= nx + nw) mouse_x - (nx + nw) else 0;
        const dy: i64 = if (mouse_y < ny) ny - mouse_y else if (mouse_y >= ny + nh) mouse_y - (ny + nh) else 0;
        const d = dx * dx + dy * dy;
        if (d < best_d) {
            best_d = d;
            best = i;
        }
    }
    return best;
}

/// 编辑轨：距鼠标最近的**柱条末端**（距离 = 到末端点的欧氏距离平方）。
/// “末端” = 力度模式的柱条顶 / 声像模式的柱条端（按偏移方向）。
pub fn nearestNoteInLane(
    app: *App,
    mouse_x: i32,
    mouse_y: i32,
    track_x: i32,
    step_ws: f32,
    scroll_s: f32,
    pattern: i32,
    bar_w: i32,
    top: i32,
    avail: i32,
    mode: NoteLaneMode,
) ?usize {
    var best: ?usize = null;
    var best_d: i64 = std.math.maxInt(i64);
    for (app.notes.items, 0..) |nt, i| {
        if (nt.pattern != pattern or nt.instrument != app.sel.instrument) continue;
        const bx = barX(nt.step, track_x, step_ws, scroll_s);
        const cx = bx + @divTrunc(bar_w, 2);
        const v = noteValue(nt, mode);
        const tip_y = if (mode == .velocity)
            top + avail - velBarH(v, avail)
        else
            top + @divTrunc(avail, 2) - panBarH(v, avail);
        const dx: i64 = mouse_x - cx;
        const dy: i64 = mouse_y - tip_y;
        const d = dx * dx + dy * dy;
        if (d < best_d) {
            best_d = d;
            best = i;
        }
    }
    return best;
}

// ── 测试 ──

test "note lane: 力度映射往返与钳制" {
    const avail: i32 = 100;
    // 1 → 1px（最小可见）；127 → 满高
    try std.testing.expectEqual(@as(i32, 1), velBarH(1, avail));
    try std.testing.expectEqual(@as(i32, 100), velBarH(127, avail));
    try std.testing.expectEqual(@as(i32, 0), velBarH(0, avail) - 1); // 0 钳到 1
    try std.testing.expectEqual(@as(i32, 100), velBarH(999, avail));
    // y 往返：底部 → 1；顶部 → 127
    const top: i32 = 10;
    try std.testing.expectEqual(@as(i32, 1), velFromY(top + avail, top, avail));
    try std.testing.expectEqual(@as(i32, 127), velFromY(top, top, avail));
    try std.testing.expectEqual(@as(i32, 64), velFromY(top + @divTrunc(avail, 2), top, avail));
}

test "note lane: 声像映射往返、中线吸附与方向（上 = 右）" {
    const avail: i32 = 100;
    const mid: i32 = 50;
    // 0.5 = 0 偏移；1.0 = +50（向上）；0.0 = −50
    try std.testing.expectEqual(@as(i32, 0), panBarH(0.5, avail));
    try std.testing.expectEqual(@as(i32, 50), panBarH(1.0, avail));
    try std.testing.expectEqual(@as(i32, -50), panBarH(0.0, avail));
    // 上 = 右：中线上方 → pan > 0.5
    try std.testing.expect(panFromY(mid - 20, mid, avail) > 0.5);
    try std.testing.expect(panFromY(mid + 20, mid, avail) < 0.5);
    // 中线 ±1 像素吸附回 0.5（好居中）
    try std.testing.expectEqual(@as(f32, 0.5), panFromY(mid - 1, mid, avail));
    try std.testing.expectEqual(@as(f32, 0.5), panFromY(mid + 1, mid, avail));
    // 两端钳制
    try std.testing.expectEqual(@as(f32, 1.0), panFromY(mid - 999, mid, avail));
    try std.testing.expectEqual(@as(f32, 0.0), panFromY(mid + 999, mid, avail));
    // 往返：y 偏移 → 声像 → 柱高 ≈ 原偏移（容差 1px）
    const p = panFromY(mid - 20, mid, avail);
    try std.testing.expect(@abs(panBarH(p, avail) - 20) <= 1);
}

test "note lane: 值读写（钳制）" {
    var nt = model.Note{ .step = 0, .len = 1, .pitch = 60, .pattern = 0 };
    setNoteValue(&nt, .velocity, 0);
    try std.testing.expectEqual(@as(i32, 1), nt.velocity); // 力度 0 不允许
    setNoteValue(&nt, .velocity, 999);
    try std.testing.expectEqual(@as(i32, 127), nt.velocity);
    // 声像：**0..1**（0.5 = 居中），越界钳制
    setNoteValue(&nt, .pan, -5);
    try std.testing.expectEqual(@as(f32, 0.0), nt.pan);
    setNoteValue(&nt, .pan, 300);
    try std.testing.expectEqual(@as(f32, 1.0), nt.pan);
    setNoteValue(&nt, .pan, 0.42);
    try std.testing.expectEqual(@as(f32, 0.42), nt.pan);
    // 模式隔离：改声像不动力度
    try std.testing.expectEqual(@as(i32, 127), nt.velocity);
}

test "note lane: Alt+滚轮——有选区整体增减 / 无选区只调最近" {
    const allocator = std.testing.allocator;
    var app = App{ .allocator = allocator };
    defer app.clips.deinit(allocator);
    defer app.notes.deinit(allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(4);

    // 三个音符：力度均 100
    app.addNote(.{ .step = 0, .len = 4, .pitch = 60, .pattern = 0 });
    app.addNote(.{ .step = 8, .len = 4, .pitch = 64, .pattern = 0 });
    app.addNote(.{ .step = 16, .len = 4, .pitch = 67, .pattern = 0 });

    // 无选区：只调最近（index 1）；滚 +1 → +4
    try std.testing.expect(altWheelAdjust(&app, .velocity, 1, 1));
    try std.testing.expectEqual(@as(i32, 100), app.notes.items[0].velocity);
    try std.testing.expectEqual(@as(i32, 104), app.notes.items[1].velocity);
    try std.testing.expectEqual(@as(i32, 100), app.notes.items[2].velocity);

    // 无选区 + 无最近 → 无改动
    try std.testing.expect(!altWheelAdjust(&app, .velocity, 1, null));

    // 有选区：整体增减（轮廓保持）——选 0 与 2，滚 −2 → −8
    app.notes.items[0].selected = true;
    app.notes.items[2].selected = true;
    try std.testing.expect(altWheelAdjust(&app, .velocity, -2, 1));
    try std.testing.expectEqual(@as(i32, 92), app.notes.items[0].velocity);
    try std.testing.expectEqual(@as(i32, 104), app.notes.items[1].velocity); // 未选中不动
    try std.testing.expectEqual(@as(i32, 92), app.notes.items[2].velocity);

    // 声像模式（同一函数）：整体 +2 格（每格 4/127）
    try std.testing.expect(altWheelAdjust(&app, .pan, 2, null));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5) + 8.0 / 127.0, app.notes.items[0].pan, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), app.notes.items[1].pan, 1e-6); // 未选中
    try std.testing.expectApproxEqAbs(@as(f32, 0.5) + 8.0 / 127.0, app.notes.items[2].pan, 1e-6);

    // 钳制：整体滚到边界不越界
    try std.testing.expect(altWheelAdjust(&app, .velocity, 100, null));
    try std.testing.expectEqual(@as(i32, 127), app.notes.items[0].velocity);
    try std.testing.expect(altWheelAdjust(&app, .pan, -100, null));
    try std.testing.expectEqual(@as(f32, 0.0), app.notes.items[0].pan);
}

test "note lane: Alt+滚轮吸附默认值——滚到底再滚回精确落回（步长 4 不整除也能回）" {
    const allocator = std.testing.allocator;
    var app = App{ .allocator = allocator };
    defer app.clips.deinit(allocator);
    defer app.notes.deinit(allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(4);
    app.addNote(.{ .step = 0, .len = 4, .pitch = 60, .pattern = 0 }); // 力度 100 / 声像 64

    // 上滚到底（钳 127）→ 下滚回来：精确落回 100（跨过时吸附）
    var guard: usize = 0;
    while (app.notes.items[0].velocity < 127 and guard < 200) : (guard += 1) {
        _ = altWheelAdjust(&app, .velocity, 1, 0);
    }
    try std.testing.expectEqual(@as(i32, 127), app.notes.items[0].velocity);
    guard = 0;
    while (app.notes.items[0].velocity > 100 and guard < 200) : (guard += 1) {
        _ = altWheelAdjust(&app, .velocity, -1, 0);
    }
    try std.testing.expectEqual(@as(i32, 100), app.notes.items[0].velocity);

    // 下滚到底（钳 1）→ 上滚回来：同样精确落回
    guard = 0;
    while (app.notes.items[0].velocity > 1 and guard < 200) : (guard += 1) {
        _ = altWheelAdjust(&app, .velocity, -1, 0);
    }
    try std.testing.expectEqual(@as(i32, 1), app.notes.items[0].velocity);
    guard = 0;
    while (app.notes.items[0].velocity < 100 and guard < 200) : (guard += 1) {
        _ = altWheelAdjust(&app, .velocity, 1, 0);
    }
    try std.testing.expectEqual(@as(i32, 100), app.notes.items[0].velocity);

    // 声像同样受益（默认 0.5；滚到底再滚回必须精确落回 0.5）
    guard = 0;
    while (app.notes.items[0].pan < 1.0 and guard < 400) : (guard += 1) {
        _ = altWheelAdjust(&app, .pan, 1, 0);
    }
    try std.testing.expectEqual(@as(f32, 1.0), app.notes.items[0].pan);
    guard = 0;
    while (app.notes.items[0].pan > 0.5 and guard < 400) : (guard += 1) {
        _ = altWheelAdjust(&app, .pan, -1, 0);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), app.notes.items[0].pan, 1e-6);
    // **有选中（单音符选区）也要能滚回默认**——用户实测 bug：此前选区分支不吸附，
    // 点选音符后滚到底再滚回永远落在 99/103（无吸附格点）。
    app.notes.items[0].selected = true;
    guard = 0;
    while (app.notes.items[0].velocity < 127 and guard < 200) : (guard += 1) {
        _ = altWheelAdjust(&app, .velocity, 1, null);
    }
    guard = 0;
    while (app.notes.items[0].velocity > 100 and guard < 200) : (guard += 1) {
        _ = altWheelAdjust(&app, .velocity, -1, null);
    }
    try std.testing.expectEqual(@as(i32, 100), app.notes.items[0].velocity);
    app.notes.items[0].selected = false;
}

test "note lane: 行头读数文本——力度整数 / 声像两位小数（拖动/本轨悬停/钢琴窗悬停共用）" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("力度 104", readoutText(&buf, .velocity, 104));
    try std.testing.expectEqualStrings("力度 1", readoutText(&buf, .velocity, 1));
    try std.testing.expectEqualStrings("声像 0.50", readoutText(&buf, .pan, 0.5));
    // 声像钳到 0..1（拖动出界也不显示 1.20）
    try std.testing.expectEqualStrings("声像 1.00", readoutText(&buf, .pan, 1.2));
    try std.testing.expectEqualStrings("声像 0.00", readoutText(&buf, .pan, -0.5));
}

test "note lane: 最近音符判定——钢琴窗（矩形距离）/ 编辑轨（柱条末端距离）" {
    const allocator = std.testing.allocator;
    var app = App{ .allocator = allocator };
    defer app.clips.deinit(allocator);
    defer app.notes.deinit(allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(4);

    // 音符 A：步 0、音高 60；音符 B：步 32、音高 72
    app.addNote(.{ .step = 0, .len = 8, .pitch = 60, .pattern = 0 });
    app.addNote(.{ .step = 32, .len = 8, .pitch = 72, .pattern = 0 });

    // 钢琴窗：鼠标在 A 矩形内（步 2、音高 60）→ 选 A
    const step_ws: f32 = 8.0; // 8px/步
    const key_h: i32 = 10;
    const lane_x: i32 = 100;
    const lane_y: i32 = 50;
    const a_y = lane_y + (127 - 60) * key_h; // A 行顶 y
    const near_a = nearestNoteInPiano(&app, 120, a_y + 3, lane_x, lane_y, step_ws, 0, key_h, 0, 0);
    try std.testing.expectEqual(@as(?usize, 0), near_a);
    // B 附近（步 34 → x = 100+272；音高 72）
    const b_y = lane_y + (127 - 72) * key_h;
    const near_b = nearestNoteInPiano(&app, 380, b_y + 3, lane_x, lane_y, step_ws, 0, key_h, 0, 0);
    try std.testing.expectEqual(@as(?usize, 1), near_b);

    // 编辑轨：力度 A=100（末端高）/ B=40（末端低）
    app.notes.items[0].velocity = 100;
    app.notes.items[1].velocity = 40;
    const track_x: i32 = 100;
    const top: i32 = 0;
    const avail: i32 = 200;
    const bar_w: i32 = 6;
    // 鼠标在底部（y=190）：B 的末端（vel 40 → 高 63 → 末端 y≈137）比 A（高 157 → y≈43）更近
    const bx_b = track_x + @as(i32, @intFromFloat(32 * step_ws)) + @divTrunc(bar_w, 2);
    const near_lane = nearestNoteInLane(&app, bx_b, 190, track_x, step_ws, 0, 0, bar_w, top, avail, .velocity);
    try std.testing.expectEqual(@as(?usize, 1), near_lane);
    // 鼠标在顶部（y=40）：A 的末端（y≈43）更近
    const near_lane2 = nearestNoteInLane(&app, track_x + 2, 40, track_x, step_ws, 0, 0, bar_w, top, avail, .velocity);
    try std.testing.expectEqual(@as(?usize, 0), near_lane2);
}

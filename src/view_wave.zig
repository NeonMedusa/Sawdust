//! 波形窗口（音频片段 / 鼓组采样器层共用，见 `docs/audio-files.md` §7）：
//! 波形 + 采样起点/终点手柄 + 试听（播放/暂停/游标）+ 增益旋钮 + 通道推子。
//! 试听 = **局部预览**（不动主播放游标；走目标各自通道——用户拍板 2026-10）。

const std = @import("std");
const Ui = @import("ui.zig").Ui;
const app_mod = @import("app.zig");
const App = app_mod.App;
const util = @import("view_util.zig");

const title_h: i32 = 22;
const ctl_h: i32 = 34; // 顶部控制行
/// 控制行内的控件高度：**与工具栏 transport（36×26）对齐**（用户要求“画风统一”）
const btn_h: i32 = 26;
const btn_w: i32 = 36;
const min_w: i32 = 640;
const min_h: i32 = 150;

// 控件 id（**专属号段 9940-9949**）：
// - 98xx 被嵌入式 VST3 面板占（`view_synth` 用 `9800 + slot`，最大 9927）；
// - 9600 是敲击测速窗、9700/9701 是插件管理器与导出窗、9930+ 是媒体重定位面板。
// 撞车的后果实测过：“拖着两个窗一起动”。
const id_win_drag: u64 = 9940;
const id_loop: u64 = 9941;
const id_play: u64 = 9942;
const id_stop: u64 = 9943;
const id_knob_gain: u64 = 9944;
const id_knob_speed: u64 = 9945;
const id_channel: u64 = 9946;
const id_action: u64 = 9947;

/// 目标解析：返回（资产 idx、trim 指针、增益、通道、名称）
const Target = struct {
    asset: i32,
    trim_start: *i32,
    trim_len: *i32,
    gain: *f32,
    /// 播放速度（1 = 原速；0.5..2.0 旋钮）
    speed: *f32,
    channel: i32,
    channel_editable: bool,
    name: []const u8,
    /// 目标最终指向的**音频样式下标**（片段/样式目标有；采样器层没有）
    style_ref: ?usize = null,
    /// 采样器层：可换采样（片段无此项）
    layer_ref: ?app_mod.WaveLayerRef = null,
    /// **异步导入中**的进度（null = 不在导入）：采样层/样式/片段均可能遇到——
    /// 以前只区分“有资产 / 没资产”，异步化后“没资产”还可能是“正在解码”，不能报“缺失”。
    import_progress: ?f32 = null,
};

/// 缺失时该开哪一个过滤：采样器层 → 本鼓组；样式/片段 → 音频样式
fn missingFilter(app: *App, layer_ref: ?app_mod.WaveLayerRef) app_mod.MediaFilter {
    if (layer_ref) |lr| {
        if (lr.instrument >= 0 and lr.instrument < @as(i32, @intCast(app.instruments.items.len))) {
            return .{ .kits = app.instruments.items[@intCast(lr.instrument)].uid };
        }
        return .{ .kits = null };
    }
    return .styles;
}

fn resolveTarget(app: *App) ?Target {
    const ww = &app.wave_win;
    if (ww.clip) |ci| {
        if (ci >= app.clips.items.len) return null;
        const c = &app.clips.items[ci];
        if (!c.isAudio()) return null;
        if (c.audio_style < 0 or c.audio_style >= @as(i32, @intCast(app.audio_styles.items.len))) return null;
        const st = &app.audio_styles.items[@intCast(c.audio_style)];
        if (st.asset < 0) {
            return .{
                .asset = -1,
                .import_progress = app.styleImportProgress(@intCast(c.audio_style)),
                .trim_start = &c.trim_start,
                .trim_len = &c.trim_len,
                .gain = &st.gain,
                .speed = &st.speed,
                .channel = st.channel,
                .channel_editable = true,
                .name = st.name,
                .style_ref = @intCast(c.audio_style),
            };
        }
        return .{
            .asset = st.asset,
            .trim_start = &c.trim_start,
            .trim_len = &c.trim_len,
            .gain = &st.gain,
            .speed = &st.speed,
            .channel = st.channel,
            .channel_editable = true,
            .name = st.name,
            .style_ref = @intCast(c.audio_style),
        };
    }
    if (ww.layer) |ref| {
        const ly = app.kitLayerPtr(ref.instrument, ref.pitch, ref.layer) orelse return null;
        if (ly.kind != .sampler) return null;
        const inst_uid: u32 = if (ref.instrument >= 0 and ref.instrument < @as(i32, @intCast(app.instruments.items.len)))
            app.instruments.items[@intCast(ref.instrument)].uid
        else
            0;
        return .{
            .asset = ly.asset_idx,
            .import_progress = if (ly.importing) app.kitLayerImportProgress(inst_uid, ly.uid) else null,
            .trim_start = &ly.trim_start,
            .trim_len = &ly.trim_len,
            .gain = &ly.gain,
            .speed = &ly.speed,
            .channel = if (ref.instrument >= 0 and ref.instrument < @as(i32, @intCast(app.instruments.items.len)))
                app.instruments.items[@intCast(ref.instrument)].mixer
            else
                0,
            .channel_editable = false,
            .name = ly.source_preset,
            .layer_ref = ref,
        };
    }
    if (ww.style) |si| {
        if (si >= app.audio_styles.items.len) return null;
        const st = &app.audio_styles.items[si];
        return .{
            .asset = st.asset,
            .import_progress = if (st.asset < 0) app.styleImportProgress(si) else null,
            .trim_start = &app.wave_trim_dummy[0],
            .trim_len = &app.wave_trim_dummy[1],
            .gain = &st.gain,
            .speed = &st.speed,
            .channel = st.channel,
            .channel_editable = true,
            .name = st.name,
            .style_ref = si,
        };
    }
    return null;
}

/// 返回 true = 鼠标被窗口消费
pub fn draw(ui: *Ui, app: *App, w: i32, h: i32) bool {
    const ww = &app.wave_win;
    if (!ww.open) return false;
    const tgt = resolveTarget(app) orelse {
        ww.open = false;
        return false;
    };
    ww.w = std.math.clamp(ww.w, min_w, @max(min_w, w - 20));
    ww.h = std.math.clamp(ww.h, min_h, @max(min_h, h - 20));
    ww.x = std.math.clamp(ww.x, 0, @max(0, w - ww.w));
    ww.y = std.math.clamp(ww.y, 0, @max(0, h - ww.h));
    const x = ww.x;
    const y = ww.y;
    const ww_w = ww.w;
    const ww_h = ww.h;

    // ── 窗口外壳（共享 `util.windowChrome`；本窗口不可缩放、标题动态）──
    var tbuf: [192]u8 = undefined;
    const kind_label: []const u8 = if (tgt.layer_ref != null) "采样器层" else if (app.wave_win.style != null) "音频样式" else "音频片段";
    const title = std.fmt.bufPrint(&tbuf, "{s} — {s}", .{ kind_label, tgt.name }) catch "音频";
    var rs_w0: i32 = 0; // 缩放快照占位（本窗口不可缩放，只是传参）
    var rs_h0: i32 = 0;
    var rs_mx: i32 = 0;
    var rs_my: i32 = 0;
    if (util.windowChrome(ui, id_win_drag, 0, title, title_h, 24, &ww.x, &ww.y, &ww.w, &ww.h, &ww.grab_dx, &ww.grab_dy, &rs_w0, &rs_h0, &rs_mx, &rs_my, false)) {
        app.previewStop();
        ww.open = false;
        return true;
    }
    // 拖动后即时钳制（原实现就在拖动分支里钳；外壳只做纯赋值）
    ww.x = std.math.clamp(ww.x, 0, @max(0, w - ww.w));
    ww.y = std.math.clamp(ww.y, 0, @max(0, h - ww.h));

    // ── 控制行：[循环][▶/⏸][■] / 增益 / 速度 / 通道 / [换采样…] ──
    // 尺寸全部对齐工具栏 transport：图标按钮 36×26、文本按钮高 26、旋钮 26×26。
    // 右侧控件用**固定宽度**（标签/数值宽度预先量）→ 旋钮不会随着数值宽度跳位。
    const ctl_y = y + title_h + 4;
    {
        const asset = if (tgt.asset >= 0 and tgt.asset < @as(i32, @intCast(app.audio_assets.items.len)))
            app.audio_assets.items[@intCast(tgt.asset)]
        else
            null;
        const playing_this = app.preview.playing and app.preview.asset == tgt.asset and asset != null;
        const row_y = ctl_y + @divTrunc(ctl_h - btn_h, 2) - 2;
        var gx = x + 8;

        // [循环]：**全目标可用**（用户拍板：以前只给采样器层开是错的）；
        // 打开态 = 强调色底（与 transport 图标按钮同一套配色，`ui.buttonSt` 统一实现）
        {
            const tw: i32 = @intFromFloat(ui.font.measure("循环"));
            const lw = tw + 16;
            if (ui.buttonSt(id_loop, "循环", gx, row_y, lw, btn_h, .{ .active = app.preview.loop })) {
                // 走 App 的入口：UI 态 + **推给音频线程**（播放中也要立刻生效）
                app.setPreviewLoop(!app.preview.loop);
            }
            gx += lw + 6;
        }
        // [▶/⏸ 播放/暂停] + [■ 停止]——与工具栏同一尺寸/图标
        {
            const play_x = gx;
            if (ui.iconButton(id_play, if (playing_this) .pause else .play, play_x, row_y, btn_w, btn_h, playing_this, ui.theme.accent)) {
                if (asset) |a| {
                    if (playing_this) {
                        app.previewPause(); // 暂停：保留暂停点（再按从该处继续）
                    } else {
                        // 游标/trim 都是**引擎帧域**（原生帧只影响取样的 ratio）
                        const total_e: i32 = @intCast(a.data.engFrames());
                        var start: i32 = 0;
                        var plen: i32 = 0;
                        if (tgt.layer_ref != null) {
                            // 采样器层：**只试听 trim 区间**（默认全选）
                            const ts2: i32 = std.math.clamp(tgt.trim_start.*, 0, @max(0, total_e - 1));
                            const te2: i32 = if (tgt.trim_len.* > 0) @min(total_e, ts2 + tgt.trim_len.*) else total_e;
                            start = ts2;
                            if (app.preview.asset == tgt.asset and app.preview.pos >= ts2 and app.preview.pos < te2) start = app.preview.pos;
                            plen = te2 - ts2;
                        } else if (app.preview.asset == tgt.asset and app.preview.pos > 0 and app.preview.pos < total_e) {
                            start = app.preview.pos;
                        }
                        app.previewStartEx(tgt.asset, start, plen, tgt.channel, tgt.gain.*, tgt.speed.*);
                    }
                } else {
                    app.setToast("音频未加载——文件缺失或格式不支持（可点波形区的「点此扫描并重新定位…」）");
                }
            }
            if (ui.iconButton(id_stop, .stop, play_x + btn_w + 6, row_y, btn_w, btn_h, false, ui.theme.accent)) {
                // 停止 → 游标回**左端点**（采样器层）/ 素材开头（样式·片段）
                var cp: i32 = 0;
                if (tgt.layer_ref != null) {
                    if (asset) |a| cp = std.math.clamp(tgt.trim_start.*, 0, @max(0, @as(i32, @intCast(a.data.engFrames())) - 1));
                }
                app.previewStopAt(cp);
            }
            gx = play_x + btn_w * 2 + 6 + 14;
        }

        // 增益（旋钮 + 居中在**固定窄格**里的 dB 读数——格子不宽，否则与下一组隔得太开）
        {
            ui.labelCentered("增益", gx, row_y, btn_h, ui.theme.text_dim);
            gx += @as(i32, @intFromFloat(ui.font.measure("增益"))) + 4;
            var gv: f32 = std.math.clamp(tgt.gain.*, 0.0, 2.0) * 0.5; // 0..2（1.0 = 无增益 = 旋钮正中）
            if (ui.knob(id_knob_gain, &gv, gx, row_y, btn_h)) {
                tgt.gain.* = gv * 2.0;
                app.history_pending = if (tgt.layer_ref != null) "调整层增益" else "调整音频增益";
            }
            gx += btn_h + 4;
            var gd: [16]u8 = undefined;
            const gdt = std.fmt.bufPrint(&gd, "{d} dB", .{@as(i32, @intFromFloat(@round(20.0 * std.math.log10(@max(0.0001, tgt.gain.*)))))}) catch "";
            util.labelCenteredIn(ui, gdt, gx, row_y, 46, btn_h, ui.theme.text_dim);
            gx += 46 + 10;
        }
        // 速度（百分比，50%..200%；v1 = 变速变调）
        {
            ui.labelCentered("速度", gx, row_y, btn_h, ui.theme.text_dim);
            gx += @as(i32, @intFromFloat(ui.font.measure("速度"))) + 4;
            var kv: f32 = std.math.clamp(@log2(std.math.clamp(tgt.speed.*, 0.5, 2.0) / 0.5) / 2.0, 0.0, 1.0); // 对数：100% 在旋钮正中
            if (ui.knob(id_knob_speed, &kv, gx, row_y, btn_h)) {
                tgt.speed.* = 0.5 * std.math.pow(f32, 4.0, kv); // 50%..200% 对数映射
                app.history_pending = if (tgt.layer_ref != null) "调整采样速度" else "调整音频速度";
            }
            gx += btn_h + 4;
            var vb: [8]u8 = undefined;
            const vt = std.fmt.bufPrint(&vb, "{d}%", .{Ui.roundF(tgt.speed.* * 100.0)}) catch "";
            util.labelCenteredIn(ui, vt, gx, row_y, 34, btn_h, ui.theme.text_dim);
            gx += 34 + 10;
        }

        // 通道（音频片段/音频样式 = 样式级；采样器层跟随鼓组乐器 → **不画通道框**）
        if (tgt.channel_editable) {
            var cval: i32 = std.math.clamp(tgt.channel, 0, 65535);
            const n_ch: i32 = @max(1, @as(i32, @intCast(app.mixer_channels_state.items.len)));
            ui.labelCentered("通道", gx, row_y, btn_h, ui.theme.text_dim);
            gx += @as(i32, @intFromFloat(ui.font.measure("通道"))) + 4;
            // 手感与机架通道推子对齐：**40px/通道**、上拖增大（`Ui.zoomStep` 同一套）。
            // （旧实现用 24px/通道 → 太快；而且只写片段目标，选样式时写了也看不见→“推不动”）
            if (ui.dragNumber(id_channel, gx, row_y, 52, btn_h, &cval, 0, n_ch - 1, 40)) {
                if (tgt.style_ref) |si| {
                    if (si < app.audio_styles.items.len) app.audio_styles.items[si].channel = cval;
                }
                app.history_pending = "调整音频通道";
            }
            gx += 52 + 10;
        }

        // [换采样…]（采样器层）/ [换文件…]（音频样式·片段）：
        // **右对齐贴边、永远可见**——文件缺失时用户可能正是要从这里换掉它。
        if (tgt.layer_ref) |ref| {
            if (ui.buttonText(id_action, "换采样…", x + ww_w - 8 - 78, row_y, 78, btn_h, true, null)) {
                app.pending_load_sample = .{ .instrument = ref.instrument, .pitch = ref.pitch, .layer = ref.layer };
            }
        } else if (tgt.style_ref) |si| {
            if (ui.buttonText(id_action, "换文件…", x + ww_w - 8 - 78, row_y, 78, btn_h, true, null)) app.requestStyleFileReplace(si);
        }
    }

    // ── 波形区：峰值 + trim 端点拖柄（仅采样器层）+ 试听游标 ──
    {
        const wave_x = x + 8;
        const wave_y = y + title_h + ctl_h + 12;
        const wave_w = ww_w - 16;
        const wave_h = ww_h - (title_h + ctl_h + 12) - 10;
        ui.renderer.fillRect(wave_x, wave_y, wave_w, wave_h, ui.theme.bg);
        ui.renderer.strokeRect(wave_x, wave_y, wave_w, wave_h, ui.theme.panel_border);
        const is_layer = tgt.layer_ref != null;
        const asset: ?*app_mod.AudioAsset = if (tgt.asset >= 0 and tgt.asset < @as(i32, @intCast(app.audio_assets.items.len)))
            app.audio_assets.items[@intCast(tgt.asset)]
        else
            null;
        if (asset == null) {
            if (tgt.import_progress) |p| {
                var pb: [64]u8 = undefined;
                const msg = std.fmt.bufPrint(&pb, "正在导入音频… {d}%", .{@as(i32, @intFromFloat(p * 100.0))}) catch "正在导入音频…";
                ui.labelCentered(msg, wave_x, wave_y, wave_h, ui.theme.text_dim);
            } else {
                // 缺失（不是“正在导入”）：除了报错，还给一条**就地入口**——
                // 文件可能只是换了位置/换了盘（用户拍板：光说“未加载”等于让人自己去找）。
                const mid_y = wave_y + @divTrunc(wave_h, 3) - 4;
                ui.labelCentered("（音频未加载——文件缺失或格式不支持）", wave_x, mid_y, 16, ui.theme.danger);
                const hint = "点此扫描并重新定位…";
                const tw: i32 = @intFromFloat(ui.font.measure(hint));
                const hx = wave_x + @divTrunc(wave_w - tw, 2);
                const hy = mid_y + 20;
                const hov = util.hitUI(ui, hx - 6, hy - 3, tw + 12, 18);
                ui.labelCentered(hint, hx, hy, 14, if (hov) ui.theme.accent else ui.theme.warning);
                if (hov and ui.mouse_pressed) app.openMediaRelocate(missingFilter(app, tgt.layer_ref));
            }
        } else {
            const total: i32 = @intCast(asset.?.data.frame_count);
            // 游标/定位用**引擎帧域**（trim/pos 的单位）；绘图用原生帧域
            const total_eng: i32 = @intCast(asset.?.data.engFrames());
            const mid = wave_y + @divTrunc(wave_h, 2);
            const half: f32 = @as(f32, @floatFromInt(wave_h)) * 0.5;
            // 波形（按 trim 区间取峰值）
            const np: usize = asset.?.peaks.len;
            if (np > 0) {
                var px2: i32 = 0;
                while (px2 < wave_w) : (px2 += 1) {
                    const fr = @as(i32, @intFromFloat(@as(f32, @floatFromInt(total)) * @as(f32, @floatFromInt(px2)) / @as(f32, @floatFromInt(@max(1, wave_w)))));
                    const bi: usize = @min(np - 1, @as(usize, @intCast(@divTrunc(fr, @as(i32, @intCast(@max(@as(u32, 1), asset.?.peak_frames)))))));
                    const pk = asset.?.peaks[bi];
                    const y0: i32 = mid - @as(i32, @intFromFloat(pk.max * half));
                    const y1: i32 = mid - @as(i32, @intFromFloat(pk.min * half));
                    ui.renderer.vline(wave_x + px2, y0, @max(1, y1 - y0), ui.theme.waveform);
                }
            }
            // （音频**样式/片段**的裁剪在播放列表里拖片段左右端点，与音符片段一致；
            //   只有**采样器层**没有片段可拖 → 在波形上直接给左右端点抓手。用户拍板：
            //   默认全选，拖左右端点调起点/终点；手感类似横向滑块的左右端点）
            const ts_now: i32 = std.math.clamp(tgt.trim_start.*, 0, total_eng - 1);
            const tl_now: i32 = tgt.trim_len.*;
            const te_now: i32 = if (tl_now > 0)
                @min(total_eng, ts_now + tl_now)
            else
                total_eng;
            const px_of = struct {
                fn f(t: i32, total_frames: i32, wx: i32, ww2: i32) i32 {
                    return wx + @as(i32, @intFromFloat(@as(f32, @floatFromInt(t)) / @as(f32, @floatFromInt(@max(1, total_frames))) * @as(f32, @floatFromInt(ww2))));
                }
            }.f;
            if (is_layer) {
                const lx: i32 = px_of(ts_now, total_eng, wave_x, wave_w);
                const rx: i32 = px_of(te_now, total_eng, wave_x, wave_w);
                // 左右外侧变暗（选中区间保持原亮度）+ 区间边线
                if (lx > wave_x) ui.renderer.fillRect(wave_x, wave_y, lx - wave_x, wave_h, 0x66000000);
                if (rx < wave_x + wave_w) ui.renderer.fillRect(rx, wave_y, wave_x + wave_w - rx, wave_h, 0x66000000);
                ui.renderer.fillRect(lx, wave_y, 2, wave_h, ui.theme.accent);
                ui.renderer.fillRect(rx - 2, wave_y, 2, wave_h, ui.theme.accent);
                // 抓手：命中带比线宽宽（±8px，好抓）；悬停/拖动时 ↔ 光标 + 加亮
                const grip_l_hover = util.hitUI(ui, lx - 8, wave_y, 20, wave_h);
                const grip_r_hover = util.hitUI(ui, rx - 8, wave_y, 20, wave_h);
                const dragging = ww.trim_drag_side != 0;
                if (grip_l_hover or grip_r_hover or dragging) ui.cursor = .resize_h;
                const l_hot = grip_l_hover or ww.trim_drag_side == 1;
                const r_hot = grip_r_hover or ww.trim_drag_side == 2;
                // 抓手块（上下各一个小方块，像滑块端点的齿）
                ui.renderer.fillRect(lx - 3, wave_y + 1, 8, 6, if (l_hot) ui.theme.text else ui.theme.accent);
                ui.renderer.fillRect(lx - 3, wave_y + wave_h - 7, 8, 6, if (l_hot) ui.theme.text else ui.theme.accent);
                ui.renderer.fillRect(rx - 5, wave_y + 1, 8, 6, if (r_hot) ui.theme.text else ui.theme.accent);
                ui.renderer.fillRect(rx - 5, wave_y + wave_h - 7, 8, 6, if (r_hot) ui.theme.text else ui.theme.accent);
                if (ui.mouse_pressed) {
                    if (grip_l_hover) {
                        ui.active_id = 9720; // ⚠️ 不能与旋钮 id 撞：9702 = 采样速度旋钮
                        ww.trim_drag_side = 1;
                    } else if (grip_r_hover) {
                        ui.active_id = 9720;
                        ww.trim_drag_side = 2;
                    }
                }
                // 拖动：**边侧必须存在窗口状态里**（每帧局部变量只有按下那帧生效 → 拖不动）
                if (ww.trim_drag_side != 0) {
                    if (!ui.mouse_down) {
                        ww.trim_drag_side = 0;
                        if (ui.active_id == 9720) ui.active_id = 0;
                    } else if (ui.active_id == 9720) {
                        const rel: f32 = @as(f32, @floatFromInt(ui.mouse_x - wave_x)) / @as(f32, @floatFromInt(@max(1, wave_w)));
                        const f: i32 = std.math.clamp(@as(i32, @intFromFloat(rel * @as(f32, @floatFromInt(total_eng)))), 0, total_eng);
                        if (ww.trim_drag_side == 1) {
                            const new_start = @min(f, te_now - 1);
                            tgt.trim_start.* = new_start;
                            tgt.trim_len.* = te_now - new_start;
                        } else {
                            const new_end = @max(f, ts_now + 1);
                            tgt.trim_len.* = new_end - ts_now;
                        }
                        app.history_pending = "调整采样范围";
                    }
                }
                // 起点/终点/长度数值（ms；trim 变了就地刷新）
                const sr_f: f32 = @floatFromInt(@max(1, app.params.sample_rate));
                var nb2: [112]u8 = undefined;
                const ts_draw = std.math.clamp(tgt.trim_start.*, 0, total_eng - 1);
                const te_draw = if (tgt.trim_len.* > 0) @min(total_eng, ts_draw + tgt.trim_len.*) else total_eng;
                const info = std.fmt.bufPrint(&nb2, "起点 {d:.3}s · 终点 {d:.3}s · 长 {d:.3}s", .{
                    @as(f32, @floatFromInt(ts_draw)) / sr_f,
                    @as(f32, @floatFromInt(te_draw)) / sr_f,
                    @as(f32, @floatFromInt(te_draw - ts_draw)) / sr_f,
                }) catch "";
                // 循环区**跟随拖动**：正在循环试听时，把 trim 改动同步回音频线程
                // （否则拖完右端点还要再按 ▶ 才生效）
                if (app.preview.playing and app.preview.asset == tgt.asset) {
                    app.params.preview_start.store(ts_draw, .monotonic);
                    app.params.preview_len.store(te_draw - ts_draw, .monotonic);
                }
                ui.label(info, wave_x + 4, wave_y + wave_h - 14, ui.theme.text_dim);
            }
            // 点击/拖动波形 = 设置试听游标（**仅非层目标**：采样器层没有片段可裁、采样往往很短，
            // 鼠标设游标反而会和端点抓手抢操作；层的游标只由 ▶ 试听推动并在 trim 区间内循环）
            if (!is_layer and util.hitUI(ui, wave_x, wave_y, wave_w, wave_h) and ui.mouse_down) {
                const relc: f32 = @as(f32, @floatFromInt(ui.mouse_x - wave_x)) / @as(f32, @floatFromInt(@max(1, wave_w)));
                const npos: i32 = std.math.clamp(@as(i32, @intFromFloat(relc * @as(f32, @floatFromInt(total_eng)))), 0, total_eng - 1);
                app.preview.seeking = true;
                app.preview.asset = tgt.asset;
                app.preview.pos = npos;
            }
            if (app.preview.seeking and !ui.mouse_down) {
                // 松手：播放中 → 一次性跳到新位置继续（单次不连续，听感只是一下）；
                // 暂停中 → 游标即下次 ▶ 的起点（不动音频线程）
                app.preview.seeking = false;
                if (app.preview.playing) app.params.preview_pos.store(app.preview.pos, .monotonic);
            }
            // 试听游标（本资产在播时；完整波形坐标）
            if (app.preview.asset == tgt.asset and app.preview.pos >= 0) {
                const rel2: f32 = @as(f32, @floatFromInt(app.preview.pos)) / @as(f32, @floatFromInt(total_eng));
                const cx = wave_x + @as(i32, @intFromFloat(rel2 * @as(f32, @floatFromInt(wave_w))));
                if (cx >= wave_x and cx < wave_x + wave_w) {
                    ui.renderer.vline(cx, wave_y, wave_h, if (app.preview.playing) ui.theme.note_selected else 0xFFFFFFFF);
                }
            }
        }
    }

    return util.inRect(ui.mouse_x, ui.mouse_y, x, y, ww_w, ww_h);
}

test "view_wave: 缺失提示“点此扫描”的跳转过滤——采样器层看本鼓组，样式/片段看音频样式" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(app_mod.default_mixer_channels);
    const kit = app.addDrumkit("鼓组");
    const uid = app.instruments.items[@intCast(kit)].uid;
    // 采样器层 → 本鼓组（带 uid：面板标题会写“采样层缺失”并按本套鼓看）
    const f = missingFilter(&app, .{ .instrument = @intCast(kit), .pitch = 36, .layer = 0 });
    try std.testing.expectEqual(@as(?u32, uid), f.kits);
    // 乐器下标越界（防御）→ 全部鼓组
    const f2 = missingFilter(&app, .{ .instrument = 999, .pitch = 36, .layer = 0 });
    try std.testing.expectEqual(@as(?u32, null), f2.kits);
    // 样式 / 片段 → 音频样式
    try std.testing.expect(missingFilter(&app, null) == .styles);
}

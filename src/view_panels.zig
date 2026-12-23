//! 左右列表面板（操作历史 / 样式）+ 状态栏。

const std = @import("std");
const Ui = @import("ui.zig").Ui;
const App = @import("app.zig").App;
const model = @import("model.zig");
const util = @import("view_util.zig");

pub fn drawHistory(ui: *Ui, app: *App, x: i32, y: i32, w: i32, h: i32) void {
    ui.panelTitled(x, y, w, h, "操作历史");

    const item_h: i32 = @as(i32, @intFromFloat(ui.font.lineHeight())) + 8;
    const list_y = y + util.title_h;
    const list_h = h - util.title_h;
    const n: usize = app.history.items.len;
    // 滚动条占位：有滚动条时行命中/绘制都让出 7px（否则点滚动条会同时选中下面的行）
    const hist_content_h: i32 = @intCast(n * @as(usize, @intCast(item_h)));
    const sb_w: i32 = if (hist_content_h > list_h) 7 else 0;

    // 裁剪（列表滚动时不画出边界）
    {
        const saved_clip = ui.renderer.pushClip(x + 1, list_y, w - 2, list_h);
        defer ui.renderer.popClip(saved_clip);

        var i: usize = 0;
        var iy = list_y - app.panels.history_scroll;
        while (i < n) : (i += 1) {
            if (iy + item_h > list_y and iy < list_y + list_h) {
                const is_current = i == app.history_current;
                const is_saved = i == app.history_saved_index;
                // 条目文本：`<序号>. <操作名>`（保存点加 `*` 前缀；当前条目高亮）
                var buf: [96]u8 = undefined;
                const label = std.fmt.bufPrint(&buf, "{s}{d}. {s}", .{
                    if (is_saved) "*" else "",
                    i + 1,
                    app.history.items[i].label,
                }) catch app.history.items[i].label;
                if (ui.listItem(1000 + i, label, x + 1, iy, w - 2 - sb_w, item_h, is_current, i % 2 == 1, null, null)) {
                    // 点击条目 = 跳转到该状态（等价于连续撤销/重做）
                    if (app.jumpHistory(i)) {
                        app.setToastWith("历史：{s}", .{app.historyLabel()});
                    }
                }
            }
            iy += item_h;
            if (iy > list_y + list_h) break;
        }

        // 滚动（滚轮）
        const content_h: i32 = hist_content_h;
        if (ui.hitRect(x, list_y, w, list_h)) {
            app.panels.history_scroll = std.math.clamp(app.panels.history_scroll - util.scrollDelta(ui), 0, @max(0, content_h - list_h));
        }
        _ = ui.scrollbarV(Ui.idOf("history_list", 0), x + w - 6, list_y, 5, list_h, &app.panels.history_scroll, content_h, list_h);
    }

    // 自动跟随：**当前条目变化时**滚到它（新操作/撤销后立即可见）。
    // 注：不能每帧跟随——否则用户手动滚动查看时会被强制拉回。
    if (n > 0 and app.history_current != app.panels.history_follow) {
        app.panels.history_follow = app.history_current;
        const cur_y: i32 = @as(i32, @intCast(app.history_current)) * item_h;
        if (cur_y < app.panels.history_scroll) {
            app.panels.history_scroll = cur_y;
        } else if (cur_y + item_h > app.panels.history_scroll + list_h) {
            app.panels.history_scroll = cur_y + item_h - list_h;
        }
    }
}

pub fn drawPatterns(ui: *Ui, app: *App, x: i32, y: i32, w: i32, h: i32) void {
    // 页签直接占满标题行（用户拍板：去掉“样式 (Patterns)”文字，音符|音频一左一右各半）
    ui.panelTitled(x, y, w, h, "");
    {
        const tab_h = util.title_h - 2;
        const tw = @divTrunc(w - 4, 2);
        if (ui.listItem(3100, "音符", x + 2, y + 1, tw, tab_h, !app.panels.patterns_tab_audio, false, null, null)) app.panels.patterns_tab_audio = false;
        if (ui.listItem(3101, "音频", x + 2 + tw, y + 1, w - 4 - tw, tab_h, app.panels.patterns_tab_audio, false, null, null)) {
            app.panels.patterns_tab_audio = true;
            // 首次切到音频页且没有任何选中 → 自动选第一个（否则“放置”无目标）
            if (app.audio_style_sel < 0 and app.audio_styles.items.len > 0) app.audio_style_sel = 0;
        }
    }
    const audio_tab = app.panels.patterns_tab_audio;

    const item_h: i32 = @as(i32, @intFromFloat(ui.font.lineHeight())) + 10;
    const list_y = y + util.title_h;
    // 底部按钮行（下/左/右贴边；高度 = 一行）——**两个页都预留**：
    // 音频页以前 `add_row_h = 0`，导致底部提示文字压在最后一行样式上（实测叠字）
    const add_row_h: i32 = item_h;
    const list_h = h - util.title_h - add_row_h;
    const add_btn_y = y + h - 1 - item_h;
    const pat_count: usize = app.pattern_items.items.len;
    const n_items: usize = if (audio_tab) app.audio_styles.items.len else pat_count;
    const scroll: *i32 = if (audio_tab) &app.panels.audio_scroll else &app.panels.pattern_scroll;
    // 滚动条占位（有滚动条时行让出 7px；否则点滚动条会同时选中行）
    const pat_content_h: i32 = @intCast(n_items * @as(usize, @intCast(item_h)));
    const sb_w: i32 = if (pat_content_h > list_h) 7 else 0;

    // 列表 + 滚动条：**作用域块内** pushClip/popClip——
    // defer 是函数级作用域，若挂到函数末尾会把“添加样式”按钮也裁掉（实测 bug：按钮不可见，
    // 且命中判定不受裁剪影响 → 隐形可点）。参照 view_rack.zig 的写法。
    {
        const saved_clip = ui.renderer.pushClip(x + 1, list_y, w - 2, list_h);
        defer ui.renderer.popClip(saved_clip);

        // 底部按钮行会压住列表底部半截行的**不可见部分**；而命中判定不看
        // 裁剪 → 点按钮会同时命中那半截行（穿透：点添加却选中了被压住的样式，实测）。
        // 鼠标在按钮行内时，列表行的动作一律不响应（listItem 照画）。
        const in_add_row = util.inRect(ui.mouse_x, ui.mouse_y, x + 1, add_btn_y, w - 2, item_h);

        var i: usize = 0;
        var iy = list_y - scroll.*;
        while (i < n_items) : (i += 1) {
            if (iy + item_h > list_y and iy < list_y + list_h) {
                if (audio_tab) {
                    // 音频样式行（只读展示——推子/波形走采样器窗口）——与音符样式行**同一 listItem 观感**
                    // （不加符号前缀：字体里没有，会渲染成空心方块）
                    const ast = app.audio_styles.items[i];
                    const asel = app.audio_style_sel == @as(i32, @intCast(i));
                    var ab: [128]u8 = undefined;
                    const txt = std.fmt.bufPrint(&ab, "{s}", .{ast.name}) catch ast.name;
                    {
                        const prev_my = ui.mouse_y;
                        if (in_add_row) ui.mouse_y = -100000;
                        defer ui.mouse_y = prev_my;
                        if (ui.listItem(3000 + i, txt, x + 1, iy, w - 2 - sb_w, item_h, asel, false, null, if (app.audioStyleMissing(i)) ui.theme.danger else null) and !in_add_row) {
                            app.audio_style_sel = @intCast(i); // 单击选中待放置
                            // 波形窗开着 → **单击即切内容**（与乐器面板“跟随选择”同一习惯；
                            // 双击仍然是“打开/置顶”）
                            if (app.wave_win.open) app.openWaveForStyle(i);
                        }
                        if (util.hitUI(ui, x + 1, iy, w - 2 - sb_w, item_h) and ui.mouse_double and !in_add_row) app.openWaveForStyle(i);
                        // 右键 → 重命名/删除菜单（与音符样式同款）
                        if (util.hitUI(ui, x + 1, iy, w - 2 - sb_w, item_h) and ui.mouse_right_pressed and !in_add_row) {
                            app.panels.ctx_audio_style = i;
                            app.panels.ctx_aud_x = ui.mouse_x;
                            app.panels.ctx_aud_y = ui.mouse_y;
                        }
                    }
                    iy += item_h;
                    continue;
                }
                // 音符样式行：选中高亮只看 `sel.pattern`（与音频样式互不干扰）
                // 底栏按钮盖住的半截行：hover/点击一起抑制——`listItem` 的高亮
                // 来自它自己的命中判定（不看渲染裁剪），只挡动作会“hover 穿透”（实测）；
                // 临时把鼠标 y 挪出屏内最省事。
                const selected = app.sel.pattern == @as(i32, @intCast(i));
                {
                    const prev_my = ui.mouse_y;
                    if (in_add_row) ui.mouse_y = -100000;
                    defer ui.mouse_y = prev_my;
                    if (ui.listItem(2000 + i, app.pattern_items.items[i], x + 1, iy, w - 2 - sb_w, item_h, selected, i % 2 == 1, null, null) and !in_add_row) {
                        app.sel.pattern = @intCast(i);
                        // 显式选样式 → 下次“放置片段”用内容长度（而不是 last-clip 的长度）
                        app.pickPatternForPlace();
                        // 钢琴卷帘开着时，点击样式 = 切换编辑对象（与“点片段→选样式”闭环）
                        // 换样式 = 规则 2 v2：锚 = 离游标最近（窗随游标）；点同一样式不动锚
                        if (app.piano.pattern) |pp| {
                            const pi: i32 = @intCast(i);
                            if (pp != pi) {
                                app.piano.pattern = pi;
                                app.piano.origin = app.nearestAnchorForPattern(pi);
                            }
                        }
                    }
                }
                // 双击样式 → 打开钢琴卷帘（按钮行内不响应）
                if (!in_add_row and ui.mouse_double and ui.hitRect(x + 1, iy, w - 2 - sb_w, item_h)) {
                    app.sel.pattern = @intCast(i);
                    app.pickPatternForPlace(); // 同上：显式选样式
                    // 锚：换样式 → 离游标最近；同一样式 → 保留（openPiano 内部）
                    app.openPiano(@intCast(i));
                }
                // 右键样式 → 重命名/删除菜单（位置快照；与机架右键同一模式）
                if (!in_add_row and ui.mouse_right_pressed and ui.hitRect(x + 1, iy, w - 2 - sb_w, item_h)) {
                    app.panels.ctx_pattern = i;
                    app.panels.ctx_pat_x = ui.mouse_x;
                    app.panels.ctx_pat_y = ui.mouse_y;
                }
            }
            iy += item_h;
            if (iy > list_y + list_h) break;
        }

        const content_h: i32 = pat_content_h;
        if (ui.hitRect(x, list_y, w, list_h)) {
            scroll.* = std.math.clamp(scroll.* - util.scrollDelta(ui), 0, @max(0, content_h - list_h));
        }
        _ = ui.scrollbarV(Ui.idOf("pattern_list", 0), x + w - 6, list_y, 5, list_h, scroll, content_h, list_h);
    }

    // 底部：音频页 = “扫描缺失文件”（无缺失时置灰不可点，文案回到拖放提示）；
    //             音符页 = “＋ 添加样式”
    // 观感与 `ui.button`（“添加样式”）完全一致：panel 底色 / hover 亮一档 / 按下 accent
    if (audio_tab) {
        const miss = app.mediaMissing();
        const has = miss.files > 0;
        var tb: [64]u8 = undefined;
        const txt = if (has)
            (std.fmt.bufPrint(&tb, "{d} 个音频缺失 · 点击扫描", .{miss.files}) catch "扫描缺失文件")
        else
            "将音频文件拖放到此";
        if (ui.buttonText(2101, txt, x + 1, add_btn_y, w - 2, item_h, has, if (has) ui.theme.warning else ui.theme.text_dim)) {
            app.openMediaRelocate(.styles);
        }
    } else if (pat_count < model.max_patterns) {
        if (ui.button(2100, "＋ 添加样式", x + 1, add_btn_y, w - 2, item_h)) {
            const ni = app.addPattern();
            if (ni >= 0) {
                app.sel.pattern = ni;
                if (app.piano.pattern != null) app.piano.pattern = ni;
                // **新建并选中 = 显式选样式**：下次放置片段用“内容长度 + 未拉过”，
                // 而不是 last-clip 记忆（用户拍板，与点样式栏行同一语义）
                app.pickPatternForPlace();
                app.commitHistory("添加样式"); // 原子操作：立即提交
            }
        }
    } else {
        ui.label("样式已达上限", x + 8, add_btn_y + 4, ui.theme.text_dim);
    }
}

pub fn drawStatusBar(ui: *Ui, app: *App, w: i32, h: i32) void {
    const y = h - util.status_h;
    ui.renderer.fillRect(0, y, w, util.status_h, ui.theme.toolbar);
    ui.renderer.hline(0, y, w, ui.theme.panel_border);

    var buf: [160]u8 = undefined;
    const db: f32 = if (app.out_peak > 0.000001) 20.0 * std.math.log10(app.out_peak) else -60.0;
    const left = std.fmt.bufPrint(&buf, "{s} · 样式 {d} · 轨道 {d} · {s} · 峰 {d:.1} dB", .{
        if (app.sel.song_mode) "SONG" else "PAT",
        app.sel.pattern + 1,
        app.sel.track + 1,
        if (app.playing) "播放中" else "已停止",
        db,
    }) catch "";
    ui.label(left, 8, y + 4, if (app.out_over_hold > 0) ui.theme.danger else ui.theme.text_dim);
    // 采集状态（录音链路可见性）：常显“设备实际送来多久 + 丢了多久”，
    // 两个数分开报——“采”用 `capture_seen`（设备真值，环满也照走），
    // “丢”只在环满/写不下时出现（Step 4 落盘线程就位后应该恒为 0）。
    if (app.engine.captureActive()) {
        var cbuf: [160]u8 = undefined;
        var dbuf: [48]u8 = undefined;
        const sr: f32 = @floatFromInt(@max(app.params.sample_rate, 1));
        const seen_s: f32 = @as(f32, @floatFromInt(app.params.capture_seen.load(.monotonic))) / sr;
        const drop = app.params.capture_dropped.load(.monotonic);
        const drop_s: f32 = @as(f32, @floatFromInt(drop)) / sr;
        const n_dev = app.engine.captureActiveCount();
        const dev_txt: []const u8 = if (n_dev > 1)
            std.fmt.bufPrint(&dbuf, "{d} 台设备", .{n_dev}) catch "多设备"
        else
            app.engine.captureDeviceName();
        const ctxt = if (drop > 0)
            std.fmt.bufPrint(&cbuf, "输入 {s} · 采 {d:.1}s · 丢 {d:.1}s", .{ dev_txt, seen_s, drop_s }) catch ""
        else
            std.fmt.bufPrint(&cbuf, "输入 {s} · 采 {d:.1}s", .{ dev_txt, seen_s }) catch "";
        const left_w: i32 = @intFromFloat(ui.font.measure(left));
        ui.label(ctxt, 8 + left_w + 18, y + 4, if (drop > 0) ui.theme.danger else ui.theme.accent);
    }
    // 右边常显区（toast / 快捷键提示）的起点：分段宽度用它，避免两处各写一遍魔法数
    const right_x = w - 620;
    // 后台音频解码进度（打开工程后陆续就位；**不阻塞任何操作**）
    const loading_n = app.audioLoadPending();
    if (loading_n > 0) {
        var lbuf: [64]u8 = undefined;
        // 不带省略号（用户拍板：后面跟着的就是“正在干什么”，省略号反而像没说完）
        const ltxt = std.fmt.bufPrint(&lbuf, "后台载入音频 ({d})", .{loading_n}) catch "";
        // **紧跟左边那串状态**（不再写死 360：左边短的时候空一大片）
        const left_w: i32 = @intFromFloat(ui.font.measure(left));
        const load_x = 8 + left_w + 18;
        ui.label(ltxt, load_x, y + 4, ui.theme.accent);
        // **正在解哪个文件**（用户反馈“卡在某个数字不动”时要能直接看出是哪个）：
        // 中段省略保文件名；右侧与常显快捷键提示之间**至少留 28px**——
        // 预留到底会跟提示连成一条长线（用户实测反馈）。
        const lw: i32 = @intFromFloat(ui.font.measure(ltxt));
        const path_x = load_x + lw + 14;
        const path_w = @max(0, right_x - 28 - path_x);
        if (path_w > 60) {
            if (app.audioLoadingPath()) |p| {
                ui.labelMiddle(p, path_x, y + 4, path_w, ui.theme.text_dim);
            } else {
                ui.label("（排队中）", path_x, y + 4, ui.theme.text_dim);
            }
        }
    }
    if (app.toast) |t| {
        ui.label(t, right_x, y + 4, ui.theme.accent);
    } else {
        // 常显快捷键提示（钢琴卷帘/播放列表同一串——两边文案一样，不必分叉）
        ui.label("左键放置/拖动 · Ctrl+拖 框选 · Del 删除 · Ctrl+A 全选 · Ctrl+B 克隆 · Ctrl+C/V · Ctrl+Z 撤销", right_x, y + 4, ui.theme.text_dim);
    }
}

/// 样式右键菜单（重命名/删除）。
///
/// 在**所有浮动窗口之后**绘制（main 末尾、与文件菜单同一位置约定——
/// 否则会被浮动窗口盖住）；`App.menuIsOpen()` 已计入 `panels.ctx_pattern`
/// → 展开时有全屏模态层屏蔽下层交互。
/// 音频样式右键菜单（重命名/删除）。与 `drawPatternCtxMenu` 同一绘制/命中约定：
/// 在**所有浮动窗口之后**绘制（main 末尾）。
pub fn drawAudioStyleCtxMenu(ui: *Ui, app: *App) void {
    const idx = app.panels.ctx_audio_style orelse return;
    if (idx >= app.audio_styles.items.len) {
        app.panels.ctx_audio_style = null; // 目标已不存在（撤销/删除）→ 关闭
        return;
    }
    const items = [_][]const u8{ "重命名", "删除样式" };
    const menu_w: i32 = 130;
    var mx = app.panels.ctx_aud_x; // 固定位置（打开时快照，不跟鼠标跑）
    var my = app.panels.ctx_aud_y;
    var open = true;
    const bounds: @import("ui.zig").Rect = .{ .x = 0, .y = 0, .w = ui.renderer.logicalWidth(), .h = ui.renderer.logicalHeight() };
    const clicked = util.menuPanel(ui, &mx, &my, &open, false, .{ .cursor = {} }, bounds, &items, menu_w, null);
    if (clicked) |ci| {
        switch (ci) {
            0 => {
                app.beginRenameAudioStyle(idx, mx + 6, my + 4); // 复用文本输入基建（中文 IME）
                app.panels.ctx_audio_style = null;
            },
            1 => {
                if (app.removeAudioStyle(idx)) |dropped| {
                    if (dropped > 0) {
                        app.setToastWith("已删除音频样式（连带 {d} 个片段）", .{dropped});
                    } else {
                        app.setToast("已删除音频样式");
                    }
                    app.commitHistory("删除音频样式");
                }
                app.panels.ctx_audio_style = null;
            },
            else => {},
        }
        return;
    }
    // 点菜单外 → 关闭（`menuPanel` 已判定）
    if (!open) {
        app.panels.ctx_audio_style = null;
    }
}
pub fn drawPatternCtxMenu(ui: *Ui, app: *App) void {
    const idx = app.panels.ctx_pattern orelse return;
    if (idx >= app.pattern_items.items.len) {
        app.panels.ctx_pattern = null; // 目标已不存在（撤销/删除）→ 关闭
        return;
    }
    const items = [_][]const u8{ "克隆", "导出 MIDI…", "重命名", "删除样式" };
    const menu_w: i32 = 150;
    var mx = app.panels.ctx_pat_x; // 固定位置（打开时快照，不跟鼠标跑）
    var my = app.panels.ctx_pat_y;
    var open = true;
    const bounds: @import("ui.zig").Rect = .{ .x = 0, .y = 0, .w = ui.renderer.logicalWidth(), .h = ui.renderer.logicalHeight() };
    const clicked = util.menuPanel(ui, &mx, &my, &open, false, .{ .cursor = {} }, bounds, &items, menu_w, null);
    if (clicked) |ci| {
        switch (ci) {
            0 => {
                // 克隆：复制样式及其音符（**不自动切换**；可 Ctrl+Z 撤销）
                const ni = app.clonePattern(idx);
                if (ni >= 0) {
                    app.commitHistory("克隆样式");
                    app.setToastWith("已克隆样式 → {s}", .{app.pattern_items.items[@intCast(ni)]});
                } else {
                    app.setToast("克隆样式失败（数量上限）");
                }
                app.panels.ctx_pattern = null;
            },
            1 => {
                // 导出该样式的 MIDI（只导出本样式的音符；同样过滤空乐器）
                // 文件名：`<工程名> - <样式名>.mid`（未保存的工程用 `song`）
                const S = struct {
                    var buf: [300]u8 = undefined;
                };
                const pname = app.pattern_items.items[idx];
                const stem: []const u8 = blk: {
                    if (app.project_path) |p| {
                        const base = std.fs.path.basename(p);
                        const s = if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| base[0..dot] else base;
                        if (s.len > 0) break :blk s[0..@min(s.len, 180)];
                    }
                    break :blk "song";
                };
                const dflt = std.fmt.bufPrint(&S.buf, "{s} - {s}.mid", .{ stem, pname[0..@min(pname.len, 100)] }) catch "song.mid";
                app.requestPick(.{
                    .kind = .save,
                    .use_ = .{ .export_midi = .{ .pattern = @intCast(idx) } },
                    .title = "导出样式 MIDI",
                    .filter = "MIDI 文件 (*.mid;*.midi)\x00*.mid;*.midi\x00所有文件 (*.*)\x00*.*\x00",
                    .default_name = dflt,
                });
                app.panels.ctx_pattern = null;
            },
            2 => {
                // 重命名：输入框弹在菜单位置（复用文本输入基建——支持中文 IME）
                app.beginRenamePattern(idx, mx + 6, my + 4);
                app.panels.ctx_pattern = null;
            },
            3 => {
                if (app.pattern_items.items.len <= 1) {
                    app.setToast("至少保留一个样式");
                } else if (app.patternUsage(idx).notes == 0 and app.patternUsage(idx).clips == 0) {
                    // 空样式：直接删
                    if (app.removePattern(idx)) app.commitHistory("删除样式");
                } else {
                    // 非空：弹确认框（删除 + 撤销兜底）
                    app.modal = .pattern_delete;
                    app.struct_del_req = .{ .pattern = idx };
                }
                app.panels.ctx_pattern = null;
            },
            else => {},
        }
    } else if (!open) {
        // 点菜单外 → 关闭（`menuPanel` 已判定）
        app.panels.ctx_pattern = null;
    }
}

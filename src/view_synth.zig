//! 减法合成器编辑器（浮动窗口）：
//! 4 振荡器（**一行一个**：开关/波形/音量/合奏数量/合奏散布）+
//! ADSR 四旋钮（带时间/电平数值）+ 高/低通滤波。
//!
//! 编辑的是**窗口绑定乐器**的合成器参数（每乐器独立，堆分配、地址稳定）。
//!
//! 合奏概念（调研自 Serum/JP-8000）：每振荡器可叠 N 个副本，
//! `unison` = 副本**总数**（1-16；1 = 单发声源），`unison_detune` = 音高散布 0-100%
//! （0% = 副本同音高只靠相位/立体声加厚；实用档 lead ≈ 20%、
//! supersaw ≈ 50%）。数值控件与 BPM 同款（上下拖动、光标冻结）。

const std = @import("std");
const builtin = @import("builtin");
const Ui = @import("ui.zig").Ui;
const App = @import("app.zig").App;
const PresetSaveSource = @import("app.zig").PresetSaveSource;
const PresetTarget = @import("app.zig").PresetTarget;
const app_mod = @import("app.zig");
const synth = @import("synth.zig");
const model = @import("model.zig");
const util = @import("view_util.zig");
const vst_host = (if (@import("builtin").os.tag == .linux and @import("builtin").abi.isAndroid()) @import("vst_stub.zig") else @import("vst_host.zig"));
const view_vst_auto = @import("view_vst_auto.zig");
const view_sf2 = @import("view_sf2.zig");
const view_drumkit = @import("view_drumkit.zig");
const PluginSlotRef = @import("app.zig").PluginSlotRef;

const win_title_h: i32 = 22;
// 振荡器行高（一行一个：容纳旋钮 34 + 上下余量）
const osc_row_h: i32 = 40;
const knob_size: i32 = 34;
// 最小宽度需容纳振荡器一行：开关 + 序号 + 波形 + 旋钮 + 合奏/散布/功率
// （估算：开关 22 + 序号 ≈ 40 + 波形 64 + 旋钮 34 + 三组“标签+数值”≈ 250 + 边距）
const win_min_w: i32 = 500;

/// **正文实际需要的高度**（与 `draw` 里的 `ry` 推进**同一串常数**——
/// 以前手拍 200 算错了（漏了 ADSR 的 `knob_size+40` 与 4 个振荡器行），
/// 结果“滤波器那一行悬在面板外面”。改这段布局就必须同步这里。
const body_need_h: i32 = 6 + // 顶部余量
    18 + // 「振荡器」标题
    osc_row_h * @as(i32, @intCast(synth.osc_count)) + // 4 行振荡器
    4 + 6 + 18 + // 分隔线 + 「ADSR」标题
    (knob_size + 40) + // ADSR 旋钮 + 字母 + 数值
    4 + 6 + 18 + // 分隔线 + 「滤波器」标题
    (knob_size - 6); // 滤波器行（旋钮上提 6px 画）

const win_min_h: i32 = win_title_h + body_need_h + 6; // 标题栏 + 正文 + 底部余量 (= 370)

/// 返回 true = 鼠标被窗口消费
pub fn draw(ui: *Ui, app: *App, w: i32, h: i32) bool {
    const sw = &app.synth_win;
    if (!sw.open) {
        // 面板关了：SF2 的下拉/旋钮菜单一并收起（否则残留的展开状态会一直吃输入）
        app.sf2_lib_menu = false;
        app.sf2_knob_ctx = 0;
        return false;
    }

    // **目标跟随选择**（`.instrument` = “当前选择”的同义词；`.kit_layer_replace` 是固定绑定）。
    // 放在最前面：后面所有 `target_is_*` 都基于同一份目标（以前在钳制之后才跟 → 同一帧里
    // 尺寸判定和正文分派看的可能不是同一个目标）。
    switch (sw.target) {
        .instrument => sw.target = .{ .instrument = app.sel.instrument },
        else => {},
    }

    // 约束在屏幕内（VST3 嵌入：尺寸固定=插件尺寸，松约束；其余：常规最小尺寸）
    var vst3_pl: ?*vst_host.Plugin = null;
    switch (sw.target) {
        .instrument => |ii| {
            if (ii >= 0 and ii < @as(i32, @intCast(app.instruments.items.len))) {
                const inst = &app.instruments.items[@intCast(ii)];
                if (inst.kind == .vst3) vst3_pl = inst.plugin;
            }
        },
        .kit_layer_replace => |ref| {
            if (app.kitLayerPtr(ref.instrument, ref.pitch, ref.layer)) |ly| {
                if (ly.kind == .vst3) vst3_pl = ly.plugin;
            }
        },
    }
    const embedded = vst3_pl != null and vst3_pl.?.view != null;
    const expect_ui = vst3_pl != null and !vst3_pl.?.editor_no_ui;
    // 当前目标是 VST3 吗（预设库分类 / 自动化入口 / 标题栏按钮都用它）
    const target_is_vst3 = vst3_pl != null or switch (sw.target) {
        .instrument => |ii| (ii >= 0 and ii < @as(i32, @intCast(app.instruments.items.len)) and app.instruments.items[@intCast(ii)].kind == .vst3),
        .kit_layer_replace => |ref| blk: {
            const ly = app.kitLayerPtr(ref.instrument, ref.pitch, ref.layer) orelse break :blk false;
            break :blk ly.kind == .vst3;
        },
    };
    // 当前目标是 SF2 吗（SF2 没有预设保存 → 标题栏不显示预设/保存按钮）
    const target_is_sf2 = switch (sw.target) {
        .instrument => |ii| (ii >= 0 and ii < @as(i32, @intCast(app.instruments.items.len)) and app.instruments.items[@intCast(ii)].kind == .sf2),
        .kit_layer_replace => false,
    };
    // 当前目标是**鼓组**吗（2026-12 合并：鼓组编辑器就是本窗口的一种正文）
    const target_is_kit = switch (sw.target) {
        .instrument => |ii| (ii >= 0 and ii < @as(i32, @intCast(app.instruments.items.len)) and app.instruments.items[@intCast(ii)].kind == .drumkit),
        .kit_layer_replace => false,
    };
    const min_w: i32 = if (expect_ui) 80 else if (target_is_kit) app_mod.kit_edit_min_w else win_min_w;
    const min_h: i32 = if (expect_ui) 80 else if (target_is_kit) app_mod.kit_edit_min_h else win_min_h;
    sw.w = std.math.clamp(sw.w, min_w, @max(min_w, w - 20));
    sw.h = std.math.clamp(sw.h, min_h, @max(min_h, h - 20));
    sw.x = std.math.clamp(sw.x, 0, @max(0, w - sw.w));
    sw.y = std.math.clamp(sw.y, 0, @max(0, h - sw.h));

    const x = sw.x;
    const y = sw.y;
    const ww = sw.w;
    const hh = sw.h;
    const body_y = y + win_title_h;
    // ── 目标解析 ──
    // 鼓组**没有“本体合成器参数”**（`resolvePresetTarget` 对它恒为 null）——
    // 不能走“目标无效就关窗”那条分支，否则鼓组编辑器根本打不开（实测：合并后鼓组窗一闪就没）。
    const p_opt: ?*synth.SynthParams = if (target_is_kit) null else (app.resolvePresetTarget(sw.target) orelse {
        sw.open = false;
        return true;
    });
    // 标题文本（动态：乐器/层名；外壳负责画标题栏与文字）
    // （右侧控件区的宽度由 `plan.reserve` 传入，标题不够位置就自动中略——
    //   控件区不再排除拖动命中：按钮自己按下时会 `ui.active_id = 0`）
    var tbuf: [192]u8 = undefined;
    const title: []const u8 = switch (sw.target) {
        .instrument => |ii| blk: {
            const inst_ptr: ?*const model.Instrument = if (ii >= 0 and ii < @as(i32, @intCast(app.instruments.items.len)))
                &app.instruments.items[@intCast(ii)]
            else
                null;
            const iname: []const u8 = if (inst_ptr) |it| it.name else "（无乐器）";
            const kind_label: []const u8 = blk_k: {
                if (inst_ptr) |it| {
                    break :blk_k switch (it.kind) {
                        .vst3 => "VST3 乐器",
                        .sf2 => "SF2 乐器",
                        .drumkit => "鼓组",
                        .synth => "减法合成器",
                    };
                }
                break :blk_k "减法合成器";
            };
            break :blk std.fmt.bufPrint(&tbuf, "{s} — {s}", .{ kind_label, iname }) catch "乐器";
        },
        .kit_layer_replace => |ref| blk: {
            const iname: []const u8 = if (ref.instrument >= 0 and ref.instrument < @as(i32, @intCast(app.instruments.items.len)))
                app.instruments.items[@intCast(ref.instrument)].name
            else
                "（无乐器）";
            var nb: [48]u8 = undefined;
            const kit: ?*const model.DrumKit = if (ref.instrument >= 0 and ref.instrument < @as(i32, @intCast(app.instruments.items.len)))
                app.instruments.items[@intCast(ref.instrument)].kit
            else
                null;
            const pname = model.drumKeyLabel(&nb, kit, ref.pitch);
            const is_vst3_layer = blk2: {
                if (app.kitLayerPtr(ref.instrument, ref.pitch, ref.layer)) |ly| break :blk2 ly.kind == .vst3;
                break :blk2 false;
            };
            const kind_label: []const u8 = if (is_vst3_layer) "VST3 乐器" else "减法合成器";
            break :blk std.fmt.bufPrint(&tbuf, "{s} — {s} · {s} 层{d}", .{ kind_label, iname, pname, ref.layer + 1 }) catch "层";
        },
    };

    // 标题栏动作条：[自动化] [预设 ▾] [保存为…]——窄面板自动折叠成 `▾`（`util.planChrome`）
    // 减法/VST3 乐器都有预设库——VST3 分类 = 插件 CID（`vst3_<cid>`）；
    // 见 main 的 loadVst3Preset/saveVst3Preset。
    // `自动化`：**乐器（含内置合成器/鼓组层）**（§11.47 A）——乐器级入口不需要插件
    // （无插件时窗口里只画 MIDI 段）；鼓组层依旧只在它是 VST3 层时出现。
    // **唯一的隐藏条件 = 面板正文已经嵌了参数表**（Linux 的 VST 乐器/鼓组层）。
    const show_auto_btn = blk_auto: {
        const body_embedded = builtin.os.tag == .linux and target_is_vst3;
        // 鼓组（乐器本体）：自动化入口在鼓组层那一级，标题栏不摆（与旧鼓组窗一致）
        if (target_is_kit) break :blk_auto false;
        break :blk_auto !body_embedded and switch (sw.target) {
            .instrument => true,
            .kit_layer_replace => target_is_vst3,
        };
    };
    const plan = util.planChrome(ui, sw.x, sw.y, sw.w, win_title_h, title, .{
        .auto = show_auto_btn,
        // SF2 乐器**没有预设保存**（面板只有音量/声像/音高，且随工程存档）→ 不显示预设/保存
        .preset = !target_is_sf2,
        .save = !target_is_sf2,
    });

    // ── 窗口外壳（共享 `util.windowChrome`；右侧动作条的宽度/折叠由
    //    `util.planChrome` 算——VST3 嵌入时面板尺寸跟随插件，不提供手动缩放）──
    if (util.windowChrome(ui, 5000, 5001, title, win_title_h, plan.reserve, &sw.x, &sw.y, &sw.w, &sw.h, &sw.grab_dx, &sw.grab_dy, &sw.resize_w0, &sw.resize_h0, &sw.resize_mx, &sw.resize_my, !embedded)) {
        sw.open = false;
        app.chrome_menu = null;
        return true;
    }
    // 拖出主窗口时**当场钳制**（顶部 clamp 下帧才生效——期间子窗口会跟着
    // 鼠标跑出面板/主窗口，用户实测“插件 UI 跑出去”；外壳只做纯赋值）
    sw.x = std.math.clamp(sw.x, 0, @max(0, w - ww));
    sw.y = std.math.clamp(sw.y, 0, @max(0, h - hh));

    // 动作按钮 / 折叠 `▾`
    var opened_now: ?util.Rect = null; // 本帧刚点开 `▾`（传给菜单：它要跳过“点外部关闭”）
    {
        var clicked: ?struct { act: util.ChromeAct, r: util.Rect } = null;
        for (plan.btns[0..plan.n]) |b| {
            const active = b.act == .preset and app.preset_browser.open;
            if (util.chromeButton(ui, b, active)) clicked = .{ .act = b.act, .r = b.r };
        }
        if (plan.arrow) |r| {
            const menu_open = if (app.chrome_menu) |cm| cm.panel == .synth else false;
            if (util.chromeArrowButton(ui, r, menu_open)) {
                // 菜单砸在按钮下方；已经开着再点 = 收起
                if (menu_open) {
                    app.chrome_menu = null;
                } else {
                    app.chrome_menu = .{ .panel = .synth, .x = r.x, .y = r.y + r.h };
                    opened_now = r;
                }
                ui.active_id = 0; // 防误触发标题拖动
            } else if (menu_open) {
                app.chrome_menu.?.x = r.x; // 跟着面板走（菜单不掉队）
                app.chrome_menu.?.y = r.y + r.h;
            }
        }
        if (clicked) |c| {
            runChromeAction(app, sw.target, c.act, c.r);
            ui.active_id = 0; // 防误触发标题拖动（同一位置按下）
        }
    }

    // 点窗口即置顶由 main.drawApp 统一处理（只提升最上层那个）：
    // 标题栏按钮“刚打开子窗口”的置顶已在上面直接 `bringToFront`（z 更大 → 仍在上面）。

    // ── 鼓组：正文 = 垫名表 + 垫详情（原独立窗口已并入；标题栏/动作条/缩放都是本窗口的）──
    if (target_is_kit) {
        view_drumkit.drawBody(ui, app, sw.target.instrument, x, y + win_title_h, ww, hh - win_title_h);
        drawChromeMenu(ui, app, sw.target, plan.acts[0..plan.n], plan.arrow != null, opened_now);
        return util.inRect(ui.mouse_x, ui.mouse_y, x, y, ww, hh);
    }
    // 到这里的都不是鼓组 → `p_opt` 必然非空
    const p = p_opt.?;

    // ── SF2 乐器：音色库 + program 列表 + 四个旋钮（须在振荡器/ADSR 之前分流）──
    // SF2 只作为乐器本体（鼓组层暂不支持，见 `docs/sf2.md`）。
    if (sw.target == .instrument) {
        const ii = sw.target.instrument;
        if (ii >= 0 and ii < @as(i32, @intCast(app.instruments.items.len)) and
            app.instruments.items[@intCast(ii)].kind == .sf2)
        {
            const idx: usize = @intCast(ii);
            view_sf2.drawBody(ui, app, idx, x, y + win_title_h, ww, hh - win_title_h);
            const knob_h: i32 = 64;
            view_sf2.drawKnobs(ui, app, idx, x, y + hh - knob_h - 2, ww);
            // 菜单**最后画**（盖在列表/旋钮之上；否则会被它们遮住）
            view_sf2.drawLibraryMenu(ui, app, idx, x, y + win_title_h, ww, hh - win_title_h);
            view_sf2.drawKnobMenu(ui, app, idx);
            drawChromeMenu(ui, app, sw.target, plan.acts[0..plan.n], plan.arrow != null, opened_now);
            return util.inRect(ui.mouse_x, ui.mouse_y, x, y, ww, hh);
        }
    }

    // ── VST3 乐器：插件界面嵌入（子窗口）或兜底参数列表（须在振荡器/ADSR 之前分流）──
    if (target_is_vst3) {
        switch (sw.target) {
            .instrument => |ii| {
                if (ii >= 0 and ii < @as(i32, @intCast(app.instruments.items.len))) {
                    const inst = &app.instruments.items[@intCast(ii)];
                    drawVst3Body(ui, app, inst.plugin, inst.name, inst.pluginPath(), inst.load_failed, .{ .kind = .instrument, .a = @intCast(@min(ii, std.math.maxInt(u16))) }, 9600, x, y, ww, hh);
                }
            },
            .kit_layer_replace => |ref| {
                if (app.kitLayerPtr(ref.instrument, ref.pitch, ref.layer)) |ly| {
                    const disp: []const u8 = if (ly.source_preset.len > 0) ly.source_preset else "VST3 乐器层";
                    const slot: u16 = if (app.kitLayerSlot(@intCast(@max(0, ref.instrument)), ref.pitch, ref.layer)) |s| @intCast(@min(s, std.math.maxInt(u16))) else 0;
                    drawVst3Body(ui, app, ly.plugin, disp, ly.pluginPath(), ly.load_failed, .{ .kind = .kit_layer, .a = @intCast(@max(0, ref.instrument)), .b = slot }, 9800 + @as(u64, slot), x, y, ww, hh);
                }
            },
        }
        // 折叠菜单（见 draw 末尾的 `drawChromeMenu`；VST3 分支提前 return，所以两处都调）
        drawChromeMenu(ui, app, sw.target, plan.acts[0..plan.n], plan.arrow != null, opened_now);
        return util.inRect(ui.mouse_x, ui.mouse_y, x, y, ww, hh);
    }

    // ── 振荡器区（一行一个）──
    // 一行一个让每个振荡器的合奏控件有完整行宽（2×2 网格放不下两个数值控件）
    var ry = body_y + 6;
    ui.label("振荡器", x + 10, ry, ui.theme.text_dim);
    ry += 18;
    {
        for (0..synth.osc_count) |oi| {
            drawOscRow(ui, app, p, oi, x + 10, ry + @as(i32, @intCast(oi)) * osc_row_h, ww - 20);
        }
        ry += osc_row_h * @as(i32, @intCast(synth.osc_count));
    }

    // ── ADSR 区 ──
    ry += 4;
    ui.renderer.hline(x + 8, ry, ww - 16, ui.theme.panel_border);
    ry += 6;
    ui.label("ADSR", x + 10, ry, ui.theme.text_dim);
    ry += 18;
    {
        const labels = [_][]const u8{ "A", "D", "S", "R" };
        const knobs = [_]*std.atomic.Value(f32){ &p.attack, &p.decay, &p.sustain, &p.release };
        const kw = @divTrunc(ww - 40, 4);
        for (labels, 0..) |lb, ki| {
            const kx = x + 20 + @as(i32, @intCast(ki)) * kw;
            const ky = ry + 4;
            var v = knobs[ki].load(.monotonic);
            if (ui.knob(5100 + @as(u64, ki), &v, kx + @divTrunc(kw - knob_size, 2), ky, knob_size)) {
                knobs[ki].store(v, .monotonic);
                app.history_pending = "调整 ADSR"; // 松手时 coalesce 提交
            }
            ui.label(lb, kx + @divTrunc(kw, 2) - 4, ky + knob_size + 2, ui.theme.text_dim);
            // 数值：A/D/R = 时间（秒；`mapTime` 1ms-2s 指数映射），S = 电平百分比
            var vb: [16]u8 = undefined;
            const vt: []const u8 = if (ki == 2)
                std.fmt.bufPrint(&vb, "{d:.0}%", .{v * 100}) catch ""
            else
                fmtSeconds(&vb, synth.mapTime(v));
            const vw: i32 = @intFromFloat(ui.font.measure(vt));
            ui.label(vt, kx + @divTrunc(kw - vw, 2), ky + knob_size + 14, ui.theme.text_dim);
        }
    }
    ry += knob_size + 40; // 旋钮 + 字母 + 数值行（V+40 给数值留位）

    // ── 滤波器区（高通 / 低通）──
    ry += 4;
    ui.renderer.hline(x + 8, ry, ww - 16, ui.theme.panel_border);
    ry += 6;
    ui.label("滤波器", x + 10, ry, ui.theme.text_dim);
    ry += 18;
    {
        const names = [_][]const u8{ "高通 HPF", "低通 LPF" };
        const filters = [_]*synth.FilterParams{ &p.hpf, &p.lpf };
        const fw = @divTrunc(ww - 40, 2);
        for (names, 0..) |nm, fi| {
            const fx = x + 20 + @as(i32, @intCast(fi)) * fw;
            const on = filters[fi].enabled.load(.monotonic);
            // 开关按钮
            const btn_w: i32 = 84;
            const btn_h: i32 = 22;
            const hovered = util.hitUI(ui, fx, ry, btn_w, btn_h);
            ui.renderer.fillRect(fx, ry, btn_w, btn_h, if (on) ui.theme.accent else if (hovered) ui.theme.item_hover else ui.theme.slider_track);
            ui.renderer.strokeRect(fx, ry, btn_w, btn_h, ui.theme.panel_border);
            ui.labelClipped(nm, fx + 8, ry + 3, btn_w - 12, ui.theme.text);
            if (hovered and ui.mouse_pressed) {
                filters[fi].enabled.store(!on, .monotonic);
                app.commitHistory("切换滤波器"); // 开关：原子提交
            }

            // 截止频率旋钮
            const kx = fx + btn_w + 16;
            var cv = filters[fi].cutoff.load(.monotonic);
            if (ui.knob(5200 + @as(u64, fi), &cv, kx, ry - 6, knob_size)) {
                filters[fi].cutoff.store(cv, .monotonic);
                app.history_pending = "调整滤波截止"; // 松手时 coalesce
            }
            var hz_buf: [16]u8 = undefined;
            const hz = synth.cutoffHz(cv);
            const hz_t = if (hz >= 1000)
                std.fmt.bufPrint(&hz_buf, "{d:.1}k", .{hz / 1000.0}) catch ""
            else
                std.fmt.bufPrint(&hz_buf, "{d:.0}Hz", .{hz}) catch "";
            ui.label(hz_t, kx + knob_size + 6, ry + 6, ui.theme.text_dim);
        }
    }

    // ── 弯音行程：**面板不再放控件**（读数值会撞出面板边界，且它是“乐器级”参数而非音色参数；
    // 入口统一在标题栏的「自动化…」→「乐器参数 · 弯音行程」）──

    // 折叠菜单（`▾`）——必须在内容**之后**画（盖住面板正文）。
    // `menuPanel` 会把矩形登记进 `ui.overlay_rects` → 插件子窗口被裁掉/禁用 → 点击不穿透。
    // （VST3 分支在 185 行提前 return，所以两处都要调）
    drawChromeMenu(ui, app, sw.target, plan.acts[0..plan.n], plan.arrow != null, opened_now);

    return util.inRect(ui.mouse_x, ui.mouse_y, x, y, ww, hh);
}

/// 标题栏动作的实际行为（**按钮与折叠菜单共用**，避免两套实现漂移）。
/// `r` = 触发控件的矩形（“保存为…”的输入框锚在它左下）。
fn runChromeAction(app: *App, target: PresetTarget, act: util.ChromeAct, r: util.Rect) void {
    switch (act) {
        .auto => switch (target) {
            .instrument => |ii| {
                // §11.47 A：乐器级入口（内置合成器也能开，窗口里只有 MIDI 段）
                const iidx: usize = @intCast(@max(0, ii));
                if (iidx < app.instruments.items.len) {
                    app.openAutoWinForInstrument(app.instruments.items[iidx].uid);
                } else {
                    app.openVstAutoWin(.{ .kind = .instrument, .a = @intCast(iidx) });
                }
            },
            .kit_layer_replace => |kr| {
                if (app.kitLayerSlot(@intCast(@max(0, kr.instrument)), kr.pitch, kr.layer)) |slot| {
                    app.openVstAutoWin(.{
                        .kind = .kit_layer,
                        .a = @intCast(@max(0, kr.instrument)),
                        .b = @intCast(@min(slot, std.math.maxInt(u16))),
                    });
                }
            },
        },
        .preset => {
            if (app.preset_browser.open) {
                app.preset_browser.open = false;
            } else {
                app.openPresetBrowser(.{ .replace = target }); // 同插件限定
            }
        },
        .save => {
            // 鼓组：存的是**整组套鼓**（`PresetSaveSource.kit`）；其余是面板参数
            const save_src = switch (target) {
                .instrument => |ii| blk: {
                    const is_kit = ii >= 0 and ii < @as(i32, @intCast(app.instruments.items.len)) and
                        app.instruments.items[@intCast(ii)].kind == .drumkit;
                    break :blk if (is_kit) PresetSaveSource{ .kit = ii } else PresetSaveSource{ .params = target };
                },
                .kit_layer_replace => PresetSaveSource{ .params = target },
            };
            app.beginRenamePreset(r.x - 60, r.y + r.h + 2, save_src, app.presetPrefillName(save_src));
            app.preset_browser.open = false;
        },
    }
}

/// 画折叠菜单（仅当 `▾` 处于折叠态且菜单属于本面板）。
/// `opened_by` = 本帧刚点开 `▾` 时的按钮矩形（发给 `chromeMenuPanel`：
/// **必须**传下去，否则菜单会在打开那一帧被“点外部关闭”立刻关掉——实测 bug）。
fn drawChromeMenu(ui: *Ui, app: *App, target: PresetTarget, acts: []const util.ChromeAct, collapsed: bool, opened_by: ?util.Rect) void {
    if (!collapsed) {
        // 面板变宽→又摆得下三个按钮了：清掉可能残留的菜单状态（否则它会“隐形地开着”）
        if (app.chrome_menu) |cm| {
            if (cm.panel == .synth) app.chrome_menu = null;
        }
        return;
    }
    const cm = if (app.chrome_menu) |*c| (if (c.panel == .synth) c else null) else null;
    const p = cm orelse return;
    var open = true;
    const bounds = util.Rect{ .x = 0, .y = 0, .w = ui.renderer.logicalWidth(), .h = ui.renderer.logicalHeight() };
    const picked = util.chromeMenuPanel(ui, &p.x, &p.y, &open, acts, bounds, opened_by);
    if (open) return;
    if (picked) |act| runChromeAction(app, target, act, .{ .x = p.x + 40, .y = p.y, .w = 0, .h = 0 });
    app.chrome_menu = null;
}

/// 时间→秒的紧凑显示（单位固定为秒；< 1s 两位/三位小数保证可读）
fn fmtSeconds(buf: []u8, sec: f32) []const u8 {
    if (sec >= 10.0) return std.fmt.bufPrint(buf, "{d:.1}s", .{sec}) catch "";
    if (sec >= 1.0) return std.fmt.bufPrint(buf, "{d:.2}s", .{sec}) catch "";
    if (sec >= 0.1) return std.fmt.bufPrint(buf, "{d:.2}s", .{sec}) catch "";
    return std.fmt.bufPrint(buf, "{d:.3}s", .{sec}) catch "";
}

/// 百分比格式（合奏散布的数值控件用）
fn fmtPercent(v: i32, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d}%", .{v}) catch "";
}

/// 振荡器行（一行一个）：开关 / 序号 / 波形按钮 / 音量旋钮 /
/// 合奏数量（0-16）/ 合奏散布（0-100%）——两个数值控件与 BPM 同款
/// （上下拖动、光标冻结隐藏）
/// VST3 乐器/鼓组层的插件体（**两平台同一套**）：
/// - Windows：编辑器嵌在正文（原生子窗口覆盖）→ 不画软层；
/// - Linux：编辑器是独立顶层窗口 → `[打开/关闭插件 UI]` 开关 + 参数表嵌正文；
/// - 无界面插件（两平台）：只有参数表。
/// 参数表 = `view_vst_auto.drawBody(.synth_panel)`（搜索 / 已链接 / 最近改动 / 全部参数，
/// 乐器级还会自动带出 MIDI 段）——**不再有第二份“简易参数表”实现**。
fn drawVst3Body(
    ui: *Ui,
    app: *App,
    pl_opt: ?*vst_host.Plugin,
    display_name: []const u8,
    path: []const u8,
    load_failed: bool,
    ref: PluginSlotRef,
    id_base: u64,
    x: i32,
    y: i32,
    ww: i32,
    hh: i32,
) void {
    const pl = pl_opt orelse {
        ui.labelClipped(display_name, x + 10, y + win_title_h + 10, ww - 20, ui.theme.text);
        ui.labelClipped(path, x + 10, y + win_title_h + 34, ww - 20, ui.theme.text_dim);
        if (load_failed) {
            ui.label("（插件加载失败，请前往插件管理器重新扫描，或更换其他乐器/音色库）", x + 10, y + win_title_h + 58, ui.theme.danger);
        } else {
            ui.label("（插件未加载）", x + 10, y + win_title_h + 58, ui.theme.text_dim);
        }
        return;
    };
    // Windows：编辑器嵌在正文里 → 软层什么都不画（参数表走标题栏 `自动化` 浮窗）
    if (comptime builtin.os.tag != .linux) {
        if (pl.view != null) return;
    }
    var yy = y + win_title_h + 8;
    // Linux：独立窗口的 UI 开关（无界面插件返回 0）——两平台同一个控件实现
    yy += util.pluginUiToggle(ui, app, pl, id_base + 9001, x + 10, yy, ww - 20);
    {
        var b: [96]u8 = undefined;
        ui.labelClipped(display_name, x + 10, yy, ww - 20, ui.theme.text);
        const sub = std.fmt.bufPrint(&b, "{s} · 延迟 {d} 样本", .{ std.fs.path.basename(path), pl.latency }) catch path;
        ui.labelClipped(sub, x + 10, yy + 18, ww - 20, ui.theme.text_dim);
        yy += 40;
        ui.renderer.hline(x + 8, yy, ww - 16, ui.theme.panel_border);
        yy += 6;
    }
    view_vst_auto.drawBody(ui, app, ref, x + 4, yy, ww - 8, y + hh - yy, .synth_panel);
}

fn drawOscRow(ui: *Ui, app: *App, p: *synth.SynthParams, oi: usize, x: i32, y: i32, w: i32) void {
    _ = w;
    const op = &p.osc[oi];
    const on = op.enabled.load(.monotonic);
    const cy = y + @divTrunc(osc_row_h, 2); // 行垂直中心

    // 开关（方块按钮）
    const sw_sz: i32 = 22;
    const sw_y = cy - @divTrunc(sw_sz, 2);
    const sw_hovered = util.hitUI(ui, x, sw_y, sw_sz, sw_sz);
    ui.renderer.fillRect(x, sw_y, sw_sz, sw_sz, if (on) ui.theme.accent else if (sw_hovered) ui.theme.item_hover else ui.theme.slider_track);
    ui.renderer.strokeRect(x, sw_y, sw_sz, sw_sz, ui.theme.panel_border);
    if (sw_hovered and ui.mouse_pressed) {
        op.enabled.store(!on, .monotonic);
        app.commitHistory("切换振荡器"); // 开关：原子提交
    }

    // 序号
    var nb: [8]u8 = undefined;
    const nt = std.fmt.bufPrint(&nb, "OSC{d}", .{oi + 1}) catch "OSC";
    ui.label(nt, x + sw_sz + 8, cy - 5, if (on) ui.theme.text else ui.theme.text_dim);

    // 波形按钮（点击切换下一个）
    const wf = @as(synth.Waveform, @fromBackingInt(@intCast(op.waveform.load(.monotonic) % synth.waveform_count)));
    const btn_x = x + sw_sz + 58;
    const btn_w: i32 = 64;
    const btn_h: i32 = 22;
    const btn_y = cy - @divTrunc(btn_h, 2);
    const btn_hovered = util.hitUI(ui, btn_x, btn_y, btn_w, btn_h);
    ui.renderer.fillRect(btn_x, btn_y, btn_w, btn_h, if (btn_hovered) ui.theme.item_hover else ui.theme.slider_track);
    ui.renderer.strokeRect(btn_x, btn_y, btn_w, btn_h, ui.theme.panel_border);
    ui.labelClipped(wf.name(), btn_x + 8, btn_y + 3, btn_w - 12, ui.theme.text);
    if (btn_hovered and ui.mouse_pressed) {
        op.waveform.store(@backingInt(wf.next()), .monotonic);
        app.commitHistory("切换波形"); // 按钮：原子提交
    }

    // 音量旋钮
    var v = op.volume.load(.monotonic);
    const kx = btn_x + btn_w + 14;
    if (ui.knob(5300 + @as(u64, oi), &v, kx, cy - @divTrunc(knob_size, 2), knob_size)) {
        op.volume.store(v, .monotonic);
        app.history_pending = "调整振荡器音量"; // 松手时 coalesce
    }

    // 合奏副本数（1-16；1 = 无合奏——最少一个发声源）——BPM 式上下拖动
    // **注意 id 步长 3**（每行三个控件：合奏/散布/功率）——步长写 2 会让
    // 本行功率与下一行合奏撞 id（dragNumber 的 active_id 串场，实测 bug）
    const uni_lx = kx + knob_size + 18;
    ui.label("合奏", uni_lx, cy - 5, ui.theme.text_dim);
    {
        var uni: i32 = @intCast(std.math.clamp(op.unison.load(.monotonic), 1, @as(u32, synth.max_unison)));
        if (ui.dragNumber(5400 + @as(u64, oi) * 3, uni_lx + 36, cy - 11, 34, 22, &uni, 1, @as(i32, @intCast(synth.max_unison)), 6)) {
            op.unison.store(@intCast(uni), .monotonic);
            app.history_pending = "调整合奏数量"; // 松手时 coalesce
        }
    }

    // 合奏散布（0-100%；拖动值即百分比——存 f32 0-1）——BPM 式上下拖动
    const det_lx = uni_lx + 36 + 34 + 14;
    ui.label("散布", det_lx, cy - 5, ui.theme.text_dim);
    {
        var pct: i32 = Ui.roundF(op.unison_detune.load(.monotonic) * 100.0);
        if (ui.dragNumberEx(5401 + @as(u64, oi) * 3, det_lx + 36, cy - 11, 50, 22, &pct, 0, 100, 3, 0, fmtPercent)) {
            op.unison_detune.store(std.math.clamp(@as(f32, @floatFromInt(pct)) / 100.0, 0, 1), .monotonic);
            app.history_pending = "调整合奏散布"; // 松手时 coalesce
        }
    }

    // 散布功率（-5..5；0 = 线性；非 0 → 副本间距指数扭曲）——BPM 式上下拖动
    // （与常见合成器的 “Unison Detune Power” 同义；存 f32）
    // 注：取整必须用 `Ui.roundF`——负值用 `+0.5` 截断会读回 +1（实测 bug）
    const pow_lx = det_lx + 36 + 50 + 14;
    ui.label("功率", pow_lx, cy - 5, ui.theme.text_dim);
    {
        var pw: i32 = Ui.roundF(op.detune_power.load(.monotonic));
        if (ui.dragNumber(5402 + @as(u64, oi) * 3, pow_lx + 36, cy - 11, 30, 22, &pw, -5, 5, 24)) {
            op.detune_power.store(@floatFromInt(pw), .monotonic);
            app.history_pending = "调整散布功率"; // 松手时 coalesce
        }
    }
}

test "view_synth: 正文高度必须装得下（滤波器行不能悬在面板外）" {
    // 回归：收紧高度时手拍“正文 200”算错（漏了 ADSR 的 knob_size+40，而且 osc_count 是 4 不是 3）
    // → 滤波器那一行画到了面板外面。这里按 `draw` 里 `ry` 的真实推进重算一遍。
    const ry_end: i32 = 6 +
        18 +
        osc_row_h * @as(i32, @intCast(synth.osc_count)) +
        4 + 6 + 18 +
        (knob_size + 40) +
        4 + 6 + 18 +
        (knob_size - 6);
    try std.testing.expectEqual(body_need_h, ry_end); // 两处不许漂移
    try std.testing.expect(body_need_h > 300); // 量级自检（当前 342）
    try std.testing.expectEqual(win_title_h + body_need_h + 6, win_min_h);
    // **默认窗口高度**必须装得下正文（`SynthWindow.h` 在 app.zig，同样按这个算式定的）
    const default_h: i32 = 380;
    try std.testing.expect(default_h - win_title_h >= body_need_h);
    try std.testing.expect(win_min_h <= default_h);
}

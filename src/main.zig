//! Sawdust — Simple Audio Workstation in Zig.
//!
//! 主入口：窗口 + 主循环 + 工具栏 + 布局组装（三栏 + 浮动窗口）。
//! - 数据模型与纯逻辑：`model.zig`（可单测）
//! - 应用状态：`app.zig`
//! - 视图：`view_playlist.zig` / `view_pianoroll.zig` / `view_rack.zig` / `view_panels.zig`
//! - 控件库：`ui.zig`；渲染：`render.zig`；窗口：`window.zig`；音频：`audio.zig`

const std = @import("std");
const window = @import("window.zig");
const r_mod = @import("render.zig");
const Font = @import("font.zig").Font;
const Ui = @import("ui.zig").Ui;
const App = @import("app.zig").App;
const PresetTarget = @import("app.zig").PresetTarget;
const PresetIntent = @import("app.zig").PresetIntent;
const PresetChoice = @import("app.zig").PresetChoice;
const PresetSaveSource = @import("app.zig").PresetSaveSource;
const MoveReq = @import("app.zig").MoveReq;
const QuitChoice = @import("app.zig").QuitChoice;
const synth = @import("synth.zig");
const sequencer = @import("sequencer.zig");
const model = @import("model.zig");
const persist = @import("persist.zig");
const dpi = @import("dpi.zig");
const midi = @import("midi.zig");
const filedialog = @import("filedialog.zig");
const util = @import("view_util.zig");
const view_playlist = @import("view_playlist.zig");
const view_pianoroll = @import("view_pianoroll.zig");
const view_rack = @import("view_rack.zig");
const view_synth = @import("view_synth.zig");
const view_mixer = @import("view_mixer.zig");
const view_effect = @import("view_effect.zig");
const view_panels = @import("view_panels.zig");
const view_presets = @import("view_presets.zig");
const view_help = @import("view_help.zig");
const view_tap = @import("view_tap.zig");
const view_auto_win = @import("view_auto_win.zig");
const view_vst_auto = @import("view_vst_auto.zig");
const view_wave = @import("view_wave.zig");
const view_missing = @import("view_missing.zig");
const view_settings = @import("view_settings.zig");
const macos_menu = if (builtin.os.tag == .macos) @import("macos_menu.zig") else struct {};
const font_info = @import("font_info.zig");
const audio_pref = @import("audio_pref.zig");
const view_plugins = @import("view_plugins.zig");
const plugin_db = @import("plugin_db.zig");
const soundfont_db = @import("soundfont_db.zig");
const vst_scan_mod = if (@import("builtin").abi.isAndroid()) @import("vst_stub.zig") else @import("vst_scan.zig");
const app_mod = @import("app.zig");
const fx = @import("effects.zig");
const vst_host = (if (@import("builtin").abi.isAndroid()) @import("vst_stub.zig") else @import("vst_host.zig"));
const eq = @import("eq.zig");
const audio = @import("audio.zig");
const audio_export = @import("audio_export.zig");
const vstscan = @import("vstscan.zig"); // 插件扫描工具（同二进制自举入口 `--vst-scan`）
const crash = @import("crash.zig"); // 崩溃日志（GUI 子系统下 panic 看不见）
const port_io = @import("port_io.zig");
const file_picker = @import("file_picker.zig"); // 内置文件选择器（B 方案，不阻塞主循环）
const folder_pick = @import("folder_pick.zig"); // Windows 选目录（异步：STA 线程 + 每帧轮询）
const text_edit = @import("text_edit.zig"); // 文本编辑公共部分（选择器 / 重命名输入框共用）
const builtin = @import("builtin");
const win_cc = @import("win_abi.zig").win_cc;

// ⚠️ 临时脚手架：Linux 实验构建下把 Win32 符号补成空实现（VST/扫描/子进程仍未移植）。
// 细节与"真正的修法"见 `port_win_shims.zig` 顶部注释；VST 移植（P3）时删掉本块。
comptime {
    if (builtin.os.tag != .windows) _ = @import("port_win_shims.zig");
}

/// 自定义 panic：消息追加进 `sawdust-crash.log`，再走默认处理器
pub const panic = std.debug.FullPanic(crash.panicFn);

/// 程序入口（GUI）。`--vst-scan` 是隐藏的插件扫描 CLI（同二进制自举）。
pub fn main(init: std.process.Init) !u8 {
    const allocator = init.gpa;
    const io = init.io;

    // 隐藏 CLI 模式（**同二进制自举**）：`Sawdust.exe --vst-scan …` = 原 vstscan 工具。
    // 插件扫描据此以独立进程运行**自身**（坏插件崩溃隔离在子进程；主程序零污染）。
    // 必须在任何 GUI/音频初始化**之前**——否则 worker 进程会拉起窗口。
    if (hasScanArg(init)) return vstscan.cliMain(init);

    vstscan.attachParentConsole(); // 从终端启动时接回父控制台（panic/日志可见）
    // 调度诊断（`--sched-log` / `--sched-log=2`）：不开则音频线程零开销
    audio.sched_log_level = schedLogLevelArg(init);

    // 内置文件选择器（B 方案）：非 null = 模态选择器开着（主循环照常跑）
    var picker: ?file_picker.Picker = null;
    defer if (picker) |*pk| pk.deinit();

    // Windows 选目录（异步：专用 STA 线程 + 每帧轮询；见 src/folder_pick.zig）
    var folder_pending: ?FolderPickInFlight = null;
    defer if (folder_pending) |*pf| pf.job.destroy();

    var win: window.Window = undefined;
    try win.init(allocator, "Sawdust — Simple Audio Workstation", 1280, 760);
    defer win.deinit();

    // **设置必须最早读**：UI 缩放固定值 / 字体路径 / 音频输出都在 `settings.json` 里，
    // 而它们都得在**加载字体**和**初始化音频引擎**之前就位。数据根只是路径探测
    // （`<exe>/data`），不需要 App 实例。
    var edir_buf: [1024]u8 = undefined;
    const exe_dir = exeDir(allocator, io, &edir_buf);
    var root_buf: [512]u8 = undefined;
    const data_root: []const u8 = blk: {
        if (comptime @import("builtin").abi.isAndroid()) {
            const ad = @import("android_data.zig");
            if (ad.dataDir().len > 0) break :blk ad.dataDir();
        }
        break :blk preset_mod.resolveDataRoot(io, exe_dir, &root_buf) orelse "";
    };

    var settings_parsed: ?std.json.Parsed(persist.Settings) = null;
    defer if (settings_parsed) |*sp| sp.deinit();
    settings_parsed = loadSettingsRaw(allocator, io, data_root);
    const st: persist.Settings = if (settings_parsed) |*sp| sp.value else .{};

    // **UI 缩放**：勾了“自动”就按平台阶梯检测（`src/dpi.zig`），否则用设置里的固定值。
    // 桌面改缩放时**实时跟随**（仅自动模式）：窗口后端把属性变化置标记，主循环重算。
    var dpi_raw = dpi.Raw{};
    dpi.fillEnv(&dpi_raw);
    win.dpiRaw(&dpi_raw);
    win.watchDpi();
    var dpi_res = if (st.ui_scale_auto) dpi.fromRaw(dpi_raw) else dpi.Result{
        .scale = std.math.clamp(st.ui_scale, dpi.min_scale, dpi.max_scale),
        .source = .settings,
    };
    // 字体按缩放后字号加载（字形位图一次到位，避免位图放大发糊）
    var font = loadFont(allocator, io, dpi_res.scale, st.font_path) catch |e| {
        std.debug.print("字体加载失败（{s}）\n", .{@errorName(e)});
        return 1;
    };
    defer font.deinit();
    // **大字号字体**（超大读数：敲击测速的 BPM 数字）——加载失败就退回普通字号
    var font_big: ?Font = makeBigFont(allocator, io, dpi_res.scale);
    defer if (font_big) |*fb| fb.deinit();
    // 初始窗口按**逻辑尺寸** 1280×760 重新落地（物理尺寸由后端按 scale 换算，并夹到屏幕内）：
    // 建窗前还不知道真实 DPI，所以先开一个“物理 1280×760”，拿到 scale 后再校正。
    // 安卓：屏幕密度由 `main_android.zig` 在 onCreate 里用 AConfiguration 直接读，
    // 走到这儿已经 setDensity 过了，不再经 data/density.txt 中转。
    win.setClientSizeLogical(1280, 760, dpi_res.scale);

    var app = App{ .allocator = allocator, .sf2_cache = .{ .allocator = allocator } };
    app.attachIo(io); // 0.17：异步导入的 worker 用 futex 等活，需要进程 Io
    app.initQueues(); // 队列缓冲清零（`Ring.buf` 用 `undefined` 默认值省 .rodata 体积）
    app.initAudioCapacity() catch {}; // 音频容量数组（池化：乐器/通道/效果槽动态容量）
    app.main_hwnd = win.hwnd;
    app.scheduler.muted = &app.track_muted; // 静音轨道集合挂载（SONG 调度时过滤）
    defer app.clips.deinit(allocator);
    defer app.notes.deinit(allocator);
    defer app.deinitAll();
    // 钢琴窗 minimap 的位图缓存是**文件级**的（全项目只有一个钢琴窗）→ 退出时手动释放
    defer view_pianoroll.deinitCaches(allocator);
    app.resetPatterns(1); // 空工程基线：只有样式 1（不再铺 6 个演示样式）；轨道行跨度自动推导
    app.resetMixerChannels(@import("app.zig").default_mixer_channels); // 默认调音台通道（主通道 + 通道#1）
    // 数据目录已在启动最前面解析（设置文件在那里）；这里装填 + 首次扫描
    {
        app.setDataRoot(data_root);
        app.pending_preset = .scan;
    }
    // 插件管理数据（配置 + 缓存；**只读加载，从不自动扫描**）
    if (pluginDataRoot(&app)) |pdr| {
        app.plugin_cfg = plugin_db.Config.load(io, allocator, pdr);
        app.plugin_cache = plugin_db.Cache.load(io, allocator, pdr);
        // 音色库（.sf2）：只加载元数据缓存（扫描配置复用插件管理器那份）。
        // ⚠ 缓存文件不存在时也要给一个**空缓存**——否则首次扫描的结果无处可写（踩过）。
        app.sf2_lib = soundfont_db.Cache.load(io, allocator, pdr) orelse
            soundfont_db.Cache{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }
    defer app.deinitPluginDb();
    defer app.deinitSf2Lib();
    // 隐藏开关 `--check-save=<路径>`：**只验旧存档能不能读**（不弹窗口）——
    // 打旧工程时先跑它，能立刻看到版本/读档结果/出错位置，不用在 UI 里试。
    {
        var cbuf: [1024]u8 = undefined;
        if (cliValue(init, "--check-save=", &cbuf)) |p| return checkSaveCli(init, p);
    }
    // 隐藏开关 `--scan-plugins`：启动后立刻跑一次插件扫描（无需点 UI；用于修缓存/自动化验证）
    if (hasCliArg(init, "--scan-plugins")) {
        app.plugin_mgr.open = true;
        app.pending_scan_start = true;
    }
    loadSettings(&app, st); // fps / 打开上次工程 / UI 缩放状态 / 字体路径
    // **命令行里的工程路径**（文件关联双击 / “打开方式” / 拖到 exe 上）：
    // 必须写在 `loadSettings` **之后**（把 `open_last` 的待打开项**盖掉**）——
    // 否则双击 A.saw 会打开“上次那个工程”，一保存就写错档。
    // 首帧 dirty=false → 直接开、不弹确认；旧版存档照旧走“备份并升级”。
    {
        var pbuf: [4096]u8 = undefined;
        if (projectPathArg(init, &pbuf)) |p| app.setPendingOpen(p);
    }
    // 实际生效值：自动 = 检测值；固定 = settings 里的 ui_scale（字体已按它加载过）
    app.ui_scale = dpi_res.scale;
    app.setDetectedScale(dpi_res);
    // 初始片段（空基线）：样式 1 放在 Track 1 的最左边（长度 = 样式有效长度）
    app.addClip(.{
        .track = 0,
        .start = 0,
        .len = app.patternEffectiveLen(0),
        .pattern = 0,
    });
    // 初始乐器：1 个减法合成器（**必须在 engine.init 之前**——
    // 音频回调启动后会解引用参数/队列指针）
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态"); // 空基线 = 历史基线（脏标记由历史派生）

    // 安卓：上次进程被杀前留下的自动保存 → **在空基线之后**启动即恢复（并标脏，
    // 提醒还没正式保存）。早于基线建好就恢复的话，后面那句「初始片段 + 减法合成器现场」
    // 会把刚恢复的工程又盖上一层（看似"回来变成新界面"）。
    if (comptime @import("builtin").abi.isAndroid()) {
        if (std.fmt.allocPrint(allocator, "{s}/autosave.saw", .{data_root})) |ap| {
            defer allocator.free(ap);
            var has = false;
            if (std.Io.Dir.cwd().statFile(io, ap, .{})) |stt| {
                if (stt.size > 256) has = true;
            } else |_| {}
            if (has) {
                loadProjectFromPath(&app, io, ap);
                // 只有真的读进来了（project_path 被设上）才算恢复成功；
                // 存档损坏时上面会弹提示并保持空基线，不能假装恢复成功。
                if (app.project_path != null) {
                    // 恢复出来的是「没正式保存过的工程」：清掉路径，点「保存」才会弹
                    // 另存对话框——否则 project_path 指向 autosave.saw，一保存就写回
                    // 内部自动存档里，用户以为存好了其实哪儿都没有。
                    app.clearProjectPath();
                    app.dirty = true;
                    app.setToast("已恢复上次未保存的工程（记得另存）");
                    // 自动存档比「上次打开的工程」更新：别让 pending_open 再把它盖掉
                    app.clearPendingOpen();
                }
            }
        } else |_| {}
    }

    // 安卓：界面状态（面板开关/在哪一页）也一并恢复——否则"切回来"像换了个界面
    if (comptime @import("builtin").abi.isAndroid()) {
        if (std.fmt.allocPrint(allocator, "{s}/ui_state.txt", .{data_root})) |up| {
            defer allocator.free(up);
            if (std.Io.Dir.cwd().readFileAlloc(io, up, allocator, .unlimited)) |txt| {
                defer allocator.free(txt);
                var it = std.mem.splitScalar(u8, txt, '\n');
                while (it.next()) |ln| {
                    if (std.mem.startsWith(u8, ln, "step=")) {
                        app.step_seq_open = ln.len > 5 and ln[5] == '1';
                    } else if (std.mem.startsWith(u8, ln, "piano=")) {
                        const v = std.fmt.parseInt(i32, ln[6..], 10) catch -1;
                        if (v >= 0 and v < app.patternCount()) {
                            if (v != 0 or app.piano.pattern == null) app.openPiano(v);
                        }
                    } else if (std.mem.startsWith(u8, ln, "rack=")) {
                        app.rack.open = ln.len > 5 and ln[5] == '1';
                    } else if (std.mem.startsWith(u8, ln, "mixer=")) {
                        app.mixer_win.open = ln.len > 6 and ln[6] == '1';
                    }
                }
            } else |_| {}
        } else |_| {}
    }
    app.params.events = &app.events;

    audio_pref.fromSettings(st.audio_backend, st.audio_device, st.audio_exclusive, st.audio_buffer_frames); // 音频后端/设备/独占/缓冲（来自 settings.json）
    var audio_err: ?[]const u8 = null;
    app.engine.init(&app.params, allocator) catch |e| {
        audio_err = @errorName(e);
        std.debug.print("音频初始化失败（{s}）：UI 仍可运行\n", .{@errorName(e)});
    };
    // 安卓：把音频自检结果直接显示出来（手机上没法看终端，没声音时要能立刻定位）
    if (comptime @import("builtin").abi.isAndroid()) {
        if (audio_err) |en| {
            app.setToastWith("音频没打开（{s}）：能编辑但没声音", .{en});
        } else {
            app.setToastWith("音频就绪：{d} Hz，点播放试一下", .{app.engine.sample_rate});
        }
    }
    defer app.engine.deinit();
    app.engine.params = &app.params;

    var ui_input = InputState{};
    var ui = Ui.init(r_mod.Renderer.init(&win.fb), &font);
    ui.touch_mode = comptime builtin.abi.isAndroid();
    ui.font_big = if (font_big) |*fb| fb else null;

    // 帧率两档（均设置页可调，见 `App.fps_limit` / `App.fps_idle`）：
    //   · 忙时上限：默认 120fps（帧预算 = 1e9 / fps），播放/拖拽/动画期间生效；
    //   · 闲置档：默认 30fps，完全无事或**最小化**时生效（并跳过整个绘制/呈现）。
    // 历史：原为固定 `sleep(16ms)`（名义 60fps），但 Windows 默认计时器
    // 粒度 ≈ 15.6ms → 实测 sleep(16ms) 睡成 ~26ms，加上渲染耗时实际仅
    // ~30 多帧，表现为“UI 不流畅/操作滞后”。修法：
    //   ① window.init 里 timeBeginPeriod(1) 提高计时器精度；
    //   ② 改为**帧预算**：睡到“帧开始 + 预算”截止，而非固定睡眠
    //      （固定睡眠会与渲染耗时叠加，帧率随内容复杂度浮动）。

    // 帧间隔基准（上一帧起点）——dt = 两次循环起点之差（**含上一帧的绘制与
    // 帧预算睡眠**；旧实现测“绘制前”，亚毫秒被夹成 1ms 下限 → 一切按 dt 的
    // 动画/倒计时慢 ~8 倍：跟随滑动滞后、宽限倒计时超长（实测根因））
    var prev_frame_start_ns: i64 = 0;
    var autosave_acc_ns: i64 = 0;
    // 本次切后台是否已经落过盘：后台循环每 120ms 转一圈，不拦的话会把
    // 整个工程反复序列化+写文件（一直写到切回来为止）
    var paused_saved = false;
    var last_back_ns: i64 = -1_000_000_000_000; // 上次返回键时间（去抖）
    // 启动动画（仅安卓）：图标淡入 → 停留 → 渐隐（约 2.6 秒，结束就再不管了）
    // 桌面端初始即 done，不播启动动画（桌面保持上游原样）。
    var splash_start_ns: i64 = 0;
    var splash_done = comptime !builtin.abi.isAndroid();
    // 最近一次收到系统输入事件的时间戳（自适应空转帧率用）
    var last_input_ns: i64 = 0;
    // 上一帧是否在文本输入（用于检测“刚打开输入框”这个边沿）
    var prev_text_input_active: bool = false;
    // 步进音序器（安卓触屏，学 FLM 的通道机架大格子）
    var step_bar: i32 = 0; // 音序器当前小节页（0 起）
    var step_scroll: i32 = 0; // 音序器纵向滚动（像素）
    var step_drag_y: i32 = 0; // 名字列拖动滚动的上一帧 y（0 = 没在拖）

    // macOS 原生菜单栏动作：文件类复用帧末 `pending_file_action`；
    // 偏好设置打开 Sawdust 自带设置页（与 Windows/Linux 一致）；工具/帮助直接操作 UI 状态。
    if (comptime builtin.os.tag == .macos) {
        const SysMenu = struct {
            fn onMenu(ctx: ?*anyopaque, act: macos_menu.MenuAction) void {
                const a: *App = @ptrCast(@alignCast(ctx.?));
                switch (act) {
                    .new_project => a.pending_file_action = .new,
                    .open_project => a.pending_file_action = .open,
                    .save_project => a.pending_file_action = .save,
                    .save_as_project => a.pending_file_action = .save_as,
                    .import_midi => a.pending_file_action = .import_midi,
                    .export_midi => a.pending_file_action = .export_midi,
                    .export_audio => a.pending_file_action = .export_wav,
                    .preferences => {
                        a.settings_win.open = true;
                        // 打开设置页时重新枚举播放设备：运行中新插/拔的设备立刻反映到列表
                        a.engine.refreshPlaybackDevices();
                        a.bringToFront(&a.settings_win.z);
                    },
                    .tools_all_plugins => {
                        a.plugin_mgr.open = true;
                        a.bringToFront(&a.plugin_mgr.z);
                    },
                    .help_shortcuts => a.openHelp(.shortcuts),
                    .help_about => a.openHelp(.about),
                }
            }
        };
        macos_menu.setSink(@ptrCast(&app), SysMenu.onMenu);
    }

    while (true) {
        // ── 安卓后台：**最前面就拦住** ──
        // 后台时 surface 可能已经销毁，继续往下走会先画一帧再写屏 →
        // 正是"切后台再立刻点回来就闪退"的根因。先把工程/界面落盘，然后纯睡眠。
        if (comptime builtin.abi.isAndroid()) {
            if (@import("window_android.zig").isPaused()) {
                // 只在刚切到后台时落一次盘，之后单纯睡眠
                if (!paused_saved) {
                    paused_saved = true;
                    if (app.export_wav == null) {
                        if (std.fmt.allocPrint(allocator, "{s}/autosave.saw", .{data_root})) |ap| {
                            defer allocator.free(ap);
                            if (app.exportProject()) |proj| {
                                defer app.freeProject(proj);
                                if (persist.toBinary(allocator, proj)) |bytes| {
                                    defer allocator.free(bytes);
                                    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ap, .data = bytes }) catch {};
                                } else |_| {}
                            } else |_| {}
                        } else |_| {}
                        saveUiState(allocator, io, data_root, &app);
                    }
                }
                std.Io.sleep(io, .fromNanoseconds(120 * std.time.ns_per_ms), .awake) catch {};
                prev_frame_start_ns = @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
                continue;
            }
            paused_saved = false;
            // Activity 已被系统销毁（onDestroy）→ 收尾退出，别在后台空转
            if (@import("window_android.zig").hardQuitRequested()) break;
        }
        // ── 自适应空转帧率 ──
        // 完全无事时把上限降到**闲置帧率**（可设；忙时主成本是全量重绘 + 全屏回写，
        // 降速 ≈ 按比例省电）；任何输入/动画帧立即回满速（输入到达的那一帧照常渲染，
        // 下一帧起恢复；唤醒滞后 = 1/闲置帧率，30fps 时 ≈33ms 无感）。
        // **这是“降速”不是“停画”**：即使下面漏判了某个动画，它仍以闲置帧率在走——
        // 最坏观感是动画变糙，绝无“画面停住”的冻结态，所以判定宁可多算“忙”。
        // 新增动画/进度类状态时往 `animating` 里加。
        // （横向滚动补间落地时记得把 `scroll_x_target` 也加进来。）
        // **最小化**：按闲置档转 + 整个绘制/呈现跳过（见下面 `if (!minimized)`），
        // 播放/导出/帧末逻辑照常；恢复时下一帧全量重画。
        const minimized = win.isMinimized();
        if (modal_guard_frames > 0) modal_guard_frames -= 1;
        const frame_start_ns: i64 = @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
        const input_recent = (frame_start_ns - last_input_ns) < 300_000_000; // 交互余量
        const animating = input_recent or app.playing or app.preview.playing or
            ui.mouse_down or ui.mouse_right_down or ui.mouse_middle_down or
            ui.active_id != 0 or ui.mouse_capture or
            app.text_input.active or app.toast != null or app.scale_confirm != null or
            app.export_wav != null or app.import_mgr.busy() or app.plugin_mgr.scanning or
            app.tap_win.open or
            app.playlist.zoom != app.playlist.zoom_target or
            app.playlist.scroll != app.playlist.scroll_target or
            app.piano.zoom != app.piano.zoom_target or
            app.piano.scroll != app.piano.scroll_target or
            (builtin.abi.isAndroid() and !splash_done);
        // 帧率上限：忙时取设置值（30..360），无事/最小化取闲置档。
        // 闲置 ≤ 忙时上限（削峰：UI 已联动，这里兜底运行期任何来源）
        const user_fps: i64 = std.math.clamp(app.fps_limit, 30, 360);
        const idle_fps: i64 = std.math.clamp(app.fps_idle, 30, user_fps);
        const frame_budget_ns: i64 = @divTrunc(1_000_000_000, if (animating and !minimized) user_fps else idle_fps);
        defer {
            // 5) 帧预算：睡完本帧剩余时间（渲染耗时已扣掉）
            const now_ns: i64 = @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
            const remain_ns = frame_budget_ns - (now_ns - frame_start_ns);
            if (remain_ns > 0) {
                std.Io.sleep(io, .fromNanoseconds(remain_ns), .awake) catch {};
            }
        }
        // 帧间隔（帧率无关动画/倒计时用）：**完整帧间隔**（上一帧的绘制+睡眠都计入）
        const frame_dt_raw: i64 = if (prev_frame_start_ns == 0) frame_budget_ns else frame_start_ns - prev_frame_start_ns;
        prev_frame_start_ns = frame_start_ns;
        app.frame_dt_ns = std.math.clamp(frame_dt_raw, 1_000_000, 100_000_000);
        app.tickToast(app.frame_dt_ns); // 状态栏提示递减（按实际流逝）
        app.tickCursorSmooth(); // 游标平滑（渲染帧推进；音频缓冲量化不显——实测“游标还是抖”的根因）
        schedLogTick(&app, io); // 调度诊断（仅 SAWDUST_SCHED_LOG 时生效；每秒一行汇总）

        // ── UI 缩放：**每帧从 App 取**（改它就是立即生效）——
        // 从今以后的 `scale` 都是本帧值，旧代码一行不用改。
        const scale: f32 = app.ui_scale;
        // 字形图集按新缩放重建（唯一需要重建的东西：位图是按 16×scale 光栅化的）
        if (app.font_dirty) {
            app.font_dirty = false;
            if (loadFont(allocator, io, scale, app.fontPath())) |nf| {
                font.deinit();
                font = nf;
                ui.font = &font;
                // 大字号字体同步重建（同文件、4× 字号）
                if (font_big) |*fb| fb.deinit();
                font_big = makeBigFont(allocator, io, scale);
                ui.font_big = if (font_big) |*fb| fb else null;
            } else |e| {
                app.setToastWith("重建字体失败（{s}）", .{@errorName(e)});
            }
        }
        // 缩放确认倒计时：超时 → 自动回到改之前的倍率
        if (app.tickScaleConfirm(app.frame_dt_ns)) app.setToast("已恢复原来的界面缩放");
        // **桌面改缩放实时跟随**（仅“自动”模式）：X11/Wayland-X 属性变了 → 重新检测
        if (app.ui_scale_auto and win.takeDpiDirty()) {
            var raw2 = dpi.Raw{};
            dpi.fillEnv(&raw2);
            win.dpiRaw(&raw2);
            dpi_res = dpi.fromRaw(raw2);
            app.setDetectedScale(dpi_res);
            // 外部（桌面）的明确意图 → 直接应用，不弹确认条
            app.applyUiScale(dpi_res.scale, false);
        }

        // ── 脏确认流程（自绘模态；**不用系统 MessageBox**——
        // 系统弹窗会把鼠标吸到默认按钮上，实测体验差）──
        // 两种场景共用：① 退出程序；② 打开其他工程（都会丢失未保存修改）
        if (win.shouldQuit()) {
            win.should_quit = false;
            // 一次按返回可能送来多条事件（系统按键 + 手势余波）：600ms 内只认第一条，
            // 否则第一条弹出确认框、第二条立刻把它关掉 —— 就是"一直闪那几帧"。
            const now_ns: i64 = @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
            if (now_ns - last_back_ns < 600 * std.time.ns_per_ms) continue;
            last_back_ns = now_ns;
            // 安卓返回键 = **逐层返回**，不是"立刻退出"（以前一按就回桌面，像闪退）：
            // 模态框 → 音序器面板 → 钢琴窗 → 插件/乐器/调音台窗口 → 最后才是退出确认。
            if (app.modal == .dirty_confirm) {
                // 保存确认框**必须自己选**：返回键一律不理（否则一直在"闪一下就没"）。
                // 只有点「保存 / 不保存 / 取消」才会走。
            } else if (app.modal != null) {
                app.modal = null;
                app.modal_choice = null;
                app.dirty_flow = .none;
                app.dirty_intent = null;
            } else if (app.step_seq_open) {
                app.step_seq_open = false;
            } else if (app.piano.pattern != null) {
                app.closePiano();
            } else if (app.rack.open or app.mixer_win.open) {
                if (app.mixer_win.open) app.mixer_win.open = false else app.rack.open = false;
            } else {
                // 最后一层：退出。MainActivity 已经把系统返回键拦住（不再 finish），
                // 所以这里的确认框能稳稳停住——它是**程序自己**画的。
                if (!app.dirty) {
                    if (comptime builtin.abi.isAndroid()) {
                        clearAutosave(&app); // 正常退出：自动存档不留，免得下次启动"复活"
                        @import("window_android.zig").requestFinish();
                    }
                    break;
                }
                app.dirty_flow = .confirming;
                app.dirty_intent = .quit;
                app.modal = .dirty_confirm;
                app.modal_choice = null;
                modal_guard_frames = 30; // ≈0.5 秒内不吃点击
            }
        }
        switch (app.dirty_flow) {
            .none => {},
            .confirming => {
                // 等用户选择（鼠标在模态框中 / Enter / Esc）
                if (app.modal_choice) |choice| {
                    app.modal = null;
                    app.modal_choice = null;
                    switch (choice) {
                        .save => {
                            // 先保存，保存完成后再执行目标动作（见 save_then 分支）
                            app.pending_file_action = .save;
                            app.dirty_flow = .save_then;
                        },
                        .discard => {
                            // 不保存：直接执行目标动作（退出 / 打开）
                            app.dirty_flow = .none;
                            if (app.dirty_intent == .quit) {
                                if (comptime builtin.abi.isAndroid()) {
                                    clearAutosave(&app); // 用户明确选了「不保存」：别在下次启动又恢复出来
                                    @import("window_android.zig").requestFinish();
                                }
                                break;
                            }
                        },
                        .cancel => {
                            // 取消：放弃目标动作（清掉待打开的工程 / 待新建意图）
                            app.dirty_flow = .none;
                            app.clearPendingOpen();
                            app.dirty_intent = null;
                        },
                    }
                }
            },
            .save_then => {
                // 保存已完成（pending 为空）：成功 → 继续目标动作；失败/取消 → 放弃
                if (app.pending_file_action == null) {
                    app.dirty_flow = .none;
                    if (!app.dirty) {
                        // 保存成功 → 执行目标动作
                        if (app.dirty_intent == .quit) {
                            if (comptime builtin.abi.isAndroid()) @import("window_android.zig").requestFinish();
                            break;
                        }
                        // 执行目标动作：打开走帧末（需路径/对话框）；新建直接执行
                        // （脏已由本流程处理，不能再走带确认的帧末 `.new` 入口）
                        if (app.dirty_intent == .new) {
                            newProject(&app);
                        } else {
                            app.pending_file_action = .open;
                        }
                        app.dirty_intent = null;
                    } else {
                        // 保存失败 / 用户在保存对话框里取消 → 放弃目标动作
                        // （等同确认框里的“取消”：**也要清掉意图**——否则 206 区会
                        // 拿残留的 `.new` 意图直接执行新建，实测 bug：取消保存却新建了）
                        app.clearPendingOpen();
                        app.dirty_intent = null;
                    }
                }
            },
        }
        // 预设覆写/删除确认（独立于脏确认流程；Enter = 确认、Esc = 取消）
        if (app.modal == .preset_overwrite or app.modal == .preset_delete) {
            if (app.modal_choice) |choice| {
                const was_overwrite = app.modal == .preset_overwrite;
                app.modal = null;
                app.modal_choice = null;
                if (choice == .save) { // 确认 → 重排对应动作
                    if (was_overwrite) {
                        if (app.overwrite_req) |req| {
                            app.pending_preset = .{ .save = .{
                                .source = req.source,
                                .name_buf = req.name,
                                .name_len = req.name_len,
                                .overwrite = true,
                            } };
                        }
                    } else {
                        if (app.delete_req) |req| {
                            app.pending_preset = .{ .delete = .{
                                .cat = req.cat,
                                .name_buf = req.name,
                                .name_len = req.name_len,
                            } };
                        }
                    }
                }
                app.overwrite_req = null;
                app.delete_req = null;
            }
        }
        // 旧档升级确认（v1–v3 → v5；Enter = 确认、Esc = 取消）
        if (app.modal == .save_upgrade) {
            if (app.modal_choice) |choice| {
                app.modal = null;
                app.modal_choice = null;
                if (choice == .save) {
                    performUpgrade(&app, io);
                } else {
                    app.clearPendingUpgrade(); // 否 = 不打开（原文件保持不动）
                }
            }
        }
        // “存档无法打开”提示（只有「确定」；Enter/Esc/点击均可关闭）
        if (app.modal == .notice) {
            if (app.modal_choice != null) {
                app.modal = null;
                app.modal_choice = null;
                app.clearNotice();
            }
        }
        // 样式/轨道清空确认（非空删除/清空；Enter = 确认、Esc = 取消）
        if (app.modal == .pattern_delete or app.modal == .track_clear or app.modal == .track_delete or app.modal == .delete_auto_curve) {
            if (app.modal_choice) |choice| {
                app.modal = null;
                app.modal_choice = null;
                if (choice == .save) { // 确认删除
                    if (app.struct_del_req) |req| {
                        switch (req) {
                            .pattern => |pi| {
                                if (app.removePattern(pi)) app.commitHistory("删除样式");
                            },
                            .track => |ti| {
                                if (app.clearTrackData(ti) > 0) {
                                    app.commitHistory("清空轨道");
                                }
                            },
                            .track_row => |ti| {
                                app.removeTrackRow(ti);
                                app.commitHistory("删除轨道");
                            },
                            .auto_curve => |cid| {
                                if (app.removeAutoCurve(cid)) {
                                    app.setToast("已删除曲线");
                                    app.commitHistory("删除自动化曲线");
                                }
                            },
                        }
                    }
                }
                app.struct_del_req = null;
            }
        }

        // 脏确认已结束（且意图为打开）：执行待定的打开
        if (app.dirty_flow == .none and app.pending_open_path != null and app.pending_file_action == null) {
            app.pending_file_action = .open;
            app.dirty_intent = null;
        }
        // 脏确认已结束（且意图为新建）：直接执行——**不再走 `.new` 帧末分支**
        // （那里带脏检查；discard 后仍脏，会二次弹窗死循环）
        if (app.dirty_flow == .none and app.dirty_intent == .new and app.pending_file_action == null) {
            newProject(&app);
            app.dirty_intent = null;
        }

        ui_input.mouse_pressed = false;
        ui_input.mouse_released = false;
        ui_input.mouse_right_pressed = false;
        ui_input.mouse_right_long = false;
        ui_input.mouse_middle_pressed = false;
        ui_input.mouse_double = false;
        ui_input.wheel = 0;
        ui_input.wheel_ctrl = false;
        ui_input.wheel_alt = false;
        ui_input.wheel_shift = false;

        // 1) 输入
        // 选择器 / 重命名输入框：剪贴板数据到了就自动粘贴
        // （X11 异步：请求与数据分两帧，不泵就得按两次 Ctrl+V）
        if (picker) |*pk0| {
            if (pk0.pending_paste) {
                if (win.clipboardTake()) |txt| {
                    defer app.allocator.free(txt);
                    pk0.editInsertSlice(txt);
                    pk0.pending_paste = false;
                }
            }
        } else if (app.text_input.pending_paste) {
            if (win.clipboardTake()) |txt| {
                defer app.allocator.free(txt);
                app.textInputInsertSlice(txt);
                app.text_input.pending_paste = false;
            }
        }

        // 安卓：钢琴窗里**不做长按转右键**（长按会把琴键/擦除状态卡住，用户反馈
        // "长按一下就按不下去了"）；播放列表/音序器仍保留长按菜单。
        if (comptime builtin.abi.isAndroid()) {
            @import("window_android.zig").setLongPressRight(app.step_seq_open or app.piano.pattern == null);
        }
        const events = try win.pollEvents();
        // 有系统事件 = 刚发生过交互（鼠标/键盘/滚轮/缩放）→ 记时间戳，
        // 下一帧起恢复满速（`animating` 的 `input_recent` 余量内保持）。
        if (events.len > 0) last_input_ns = frame_start_ns;
        // 修饰键（每帧读“当前”状态——框选手势需要实时状态，
        // 而键盘事件里只有按下瞬间的状态）
        {
            const m = win.modifiers();
            ui_input.mods_ctrl = m.ctrl;
            ui_input.mods_shift = m.shift;
            ui_input.mods_alt = m.alt;
        }
        for (events) |ev| {
            // 启动动画期间**丢弃指针事件**：界面在动画后面已经画好了，
            // 这时点屏幕会在"看不见"的地方改东西（误删片段/误触按钮）。
            // 键盘照常（返回键不能失灵，否则卡在动画里出不去）。
            if (comptime builtin.abi.isAndroid()) {
                if (!splash_done) switch (ev) {
                    .mouse_down, .mouse_up, .mouse_move, .mouse_double, .mouse_wheel => continue,
                    else => {},
                };
            }
            // 内置选择器开着：模态吞输入——但**鼠标/滚轮状态必须照常喂给 UI**（否则选择器
            // 收不到点击，实测就是"点了没反应"）；键盘只放行 Esc/Enter。
            // 渲染与音频线程照常 → 界面不冻结、音乐不断（B 方案的核心目的）。
            if (picker) |*pk| {
                switch (ev) {
                    .mouse_move => |m| {
                        ui_input.mouse_x = m.x;
                        ui_input.mouse_y = m.y;
                    },
                    .mouse_double => |m| {
                        ui_input.mouse_double = true;
                        ui_input.mouse_x = m.x;
                        ui_input.mouse_y = m.y;
                    },
                    .mouse_down => |m| {
                        ui_input.mouse_x = m.x;
                        ui_input.mouse_y = m.y;
                        switch (m.button) {
                            .left => {
                                ui_input.mouse_down = true;
                                ui_input.mouse_pressed = true;
                            },
                            .right => {
                                ui_input.mouse_right_down = true;
                                ui_input.mouse_right_pressed = true;
                                ui_input.mouse_right_long = m.touch_long;
                            },
                            .middle => {
                                ui_input.mouse_middle_down = true;
                                ui_input.mouse_middle_pressed = true;
                            },
                        }
                    },
                    .mouse_up => |m| {
                        switch (m.button) {
                            .left => {
                                ui_input.mouse_down = false;
                                ui_input.mouse_released = true;
                            },
                            .right => ui_input.mouse_right_down = false,
                            .middle => ui_input.mouse_middle_down = false,
                        }
                    },
                    .mouse_wheel => |m| {
                        ui_input.wheel += m.delta;
                        ui_input.wheel_ctrl = m.ctrl;
                        ui_input.wheel_alt = m.alt;
                        ui_input.wheel_shift = m.shift;
                        ui_input.mouse_x = m.x;
                        ui_input.mouse_y = m.y;
                    },
                    .key_down => |k| {
                        // 编辑态：把按键喂给选择器的文本编辑器；否则只认 Esc/Enter
                        if (pk.isEditing()) {
                            switch (k.code) {
                                0x1B => pk.want_cancel = true, // Esc = 退出编辑（不生效）
                                0x0D => pk.want_accept = true, // Enter = 提交（路径跳转/确定文件名）
                                0x08 => pk.editBackspace(),
                                0x2E => pk.editDelete(),
                                0x25 => pk.editMoveCursor(-1, k.shift),
                                0x27 => pk.editMoveCursor(1, k.shift),
                                0x24 => pk.editHome(k.shift),
                                0x23 => pk.editEndPos(k.shift),
                                0x56 => { // Ctrl+V 粘贴（X11 是异步：第一次请求，下一帧再按取结果）
                                    if (k.ctrl) {
                                        if (win.clipboardTake()) |txt| {
                                            defer app.allocator.free(txt);
                                            pk.editInsertSlice(txt);
                                        } else {
                                            win.clipboardRequestText();
                                            pk.pending_paste = true; // 数据下一帧到达 → 自动粘贴
                                        }
                                    }
                                },
                                0x43 => { // Ctrl+C 复制（无选区时复制整个字段）
                                    if (k.ctrl) {
                                        if (pk.editSelectionText()) |sel_txt| {
                                            win.clipboardSetText(sel_txt);
                                        }
                                    }
                                },
                                0x58 => { // Ctrl+X 剪切
                                    if (k.ctrl) {
                                        if (pk.editSelectionText()) |sel_txt| {
                                            win.clipboardSetText(sel_txt);
                                            pk.editClearSelection();
                                        }
                                    }
                                },
                                0x41 => { // Ctrl+A 全选
                                    if (k.ctrl) pk.editSelectAll();
                                },
                                else => {},
                            }
                        } else {
                            if (k.code == 0x1B) pk.want_cancel = true;
                            if (k.code == 0x0D) pk.want_accept = true;
                        }
                    },
                    .char => |cp| pk.editInsert(cp),
                    .quit => pk.want_cancel = true,
                    else => {},
                }
                continue;
            }

            switch (ev) {
                .quit => {},
                .mouse_move => |m| {
                    ui_input.mouse_x = m.x;
                    ui_input.mouse_y = m.y;
                },
                .mouse_double => |m| {
                    ui_input.mouse_double = true;
                    ui_input.mouse_x = m.x;
                    ui_input.mouse_y = m.y;
                },
                .mouse_down => |m| {
                    ui_input.mouse_x = m.x;
                    ui_input.mouse_y = m.y;
                    switch (m.button) {
                        .left => {
                            ui_input.mouse_down = true;
                            ui_input.mouse_pressed = true;
                        },
                        .right => {
                            ui_input.mouse_right_down = true;
                            ui_input.mouse_right_pressed = true;
                            // 触屏长按合成的右键：下游靠这个标记跳过"右键擦除/删除"
                            // 这类破坏性动作（否则长按一下就把片段/音符删了）
                            ui_input.mouse_right_long = m.touch_long;
                        },
                        .middle => {
                            ui_input.mouse_middle_down = true;
                            ui_input.mouse_middle_pressed = true;
                        },
                    }
                },
                .mouse_up => |m| {
                    switch (m.button) {
                        .left => {
                            ui_input.mouse_down = false;
                            ui_input.mouse_released = true;
                        },
                        .right => ui_input.mouse_right_down = false,
                        .middle => ui_input.mouse_middle_down = false,
                    }
                },
                .mouse_wheel => |m| {
                    ui_input.wheel += m.delta;
                    ui_input.wheel_ctrl = m.ctrl;
                    ui_input.wheel_alt = m.alt;
                    ui_input.wheel_shift = m.shift;
                    ui_input.mouse_x = m.x;
                    ui_input.mouse_y = m.y;
                },
                .key_down => |k| {
                    // 导出进行中：Esc = 取消导出；其余键盘吞掉（模态）
                    if (app.export_wav != null) {
                        if (k.code == 0x1B) app.exportWavCancel();
                        continue;
                    }
                    if (app.export_options_win.open) {
                        if (k.code == 0x1B) app.export_options_win.open = false;
                        continue;
                    }
                    // **缩放确认条**：Enter/空格 = 保持，Esc = 恢复（不依赖鼠标——
                    // 缩错了按钮可能不在可视区，但键盘永远能操作）。
                    if (app.scale_confirm != null) {
                        switch (k.code) {
                            0x0D, 0x20 => app.keepUiScale(),
                            0x1B => app.revertUiScale(),
                            else => {},
                        }
                        continue;
                    }
                    // 模态确认框优先捕获键盘
                    if (app.modal != null) {
                        switch (k.code) {
                            0x0D => app.modal_choice = .save, // Enter = 保存
                            0x1B => app.modal_choice = .cancel, // Esc = 取消
                            else => {},
                        }
                        continue;
                    }
                    // 文本输入（重命名）激活：键盘优先路由（吞掉其余按键，
                    // 防误触快捷键——如输入时的 S 不能变成 Ctrl+S）
                    if (app.text_input.active) {
                        switch (k.code) {
                            0x0D => app.textInputCommit(), // Enter = 提交
                            0x1B => app.textInputCancel(), // Esc = 取消
                            0x08 => app.textInputBackspace(), // Backspace
                            0x2E => app.textInputDelete(), // Del = 删光标后
                            0x25 => app.textInputMoveCursor(-1, k.shift), // ←
                            0x27 => app.textInputMoveCursor(1, k.shift), // →
                            0x24 => app.textInputMoveCursor(-2, k.shift), // Home
                            0x23 => app.textInputMoveCursor(2, k.shift), // End
                            'C', 'c' => {
                                if (k.ctrl) {
                                    if (app.textInputSelectionText()) |sel_txt| win.clipboardSetText(sel_txt);
                                }
                            },
                            'X', 'x' => {
                                if (k.ctrl) {
                                    if (app.textInputSelectionText()) |sel_txt| win.clipboardSetText(sel_txt);
                                    app.textInputCut();
                                }
                            },
                            'V', 'v' => {
                                if (k.ctrl) {
                                    // X11 异步：先请求，数据到了由每帧泵插入
                                    if (win.clipboardTake()) |txt| {
                                        defer app.allocator.free(txt);
                                        app.textInputInsertSlice(txt);
                                    } else {
                                        win.clipboardRequestText();
                                        app.text_input.pending_paste = true;
                                    }
                                }
                            },
                            else => {
                                // Ctrl+A：全选
                                if (k.ctrl and (k.code == 'A' or k.code == 'a')) app.textInputSelectAll();
                            },
                        }
                        continue;
                    }
                    if (k.code == 0x1B) { // Esc：关闭菜单 / 返回播放列表（**不退出程序**）
                        if (app.chrome_menu != null) {
                            app.chrome_menu = null; // 面板标题栏的折叠菜单（最轻的弹层，先收它）
                        } else if (app.file_menu_open) {
                            app.file_menu_open = false;
                        } else if (app.help_menu_open) {
                            app.help_menu_open = false;
                        } else if (app.help_win.open) {
                            app.help_win.open = false;
                        } else if (app.settings_win.open) {
                            app.settings_win.open = false;
                        } else if (app.tap_win.open) {
                            app.tap_win.open = false;
                            app.tapTempoEnd(); // 关窗 = 会话终点（有改动 → 提交一条历史）
                        } else if (app.preset_browser.open) {
                            app.preset_browser.open = false; // 预设浏览器
                        } else if (app.panels.ctx_pattern != null) {
                            app.panels.ctx_pattern = null; // 样式右键菜单
                        } else if (app.piano.pattern != null) {
                            app.closePiano();
                            if (ui.active_id == 6000) ui.active_id = 0; // 释放琴键试听拖动标记
                        }
                        // 退出请用窗口关闭按钮（X / Alt+F4）
                    }
                    if (k.code == 0x20) { // Space：播放/暂停（从游标处开始，基于音频时钟）
                        app.togglePlayback();
                    }
                    // Ctrl+S：保存（无路径则弹对话框）；Ctrl+Shift+S：另存为；Ctrl+O：打开。
                    // 注：只登记动作，不在事件迭代中弹对话框——事件数组可能被
                    // 对话框泵入的消息 realloc，迭代中的 slice 会悬空（实测崩溃：
                    // “switch on corrupt value”）。帧末统一执行。
                    if (k.ctrl and (k.code == 'S' or k.code == 's')) {
                        app.pending_file_action = if (k.shift) .save_as else .save;
                    }
                    if (k.ctrl and (k.code == 'O' or k.code == 'o')) app.pending_file_action = .open;
                    // ── 编辑快捷键（框选/批量操作；只登记，由当前视图按上下文执行）──
                    // Del（VK_DELETE = 0x2E）：删除选中
                    if (k.code == 0x2E) app.pending_edit_op = .delete_selected;
                    // Shift+方向键：移动选中音符（上下半音 / 左右当前网格）；
                    // Ctrl+方向键：八度 / 一小节；两者同按 → Ctrl 优先。
                    // 钢琴窗有当前样式 → 移动**音符**；否则为播放列表 → 移动**选中片段**
                    // 上下一律 = 1 轨（轨道没有“八度”这种粗粒度），钳制在 App 侧：
                    // 音符 `moveSelectedNotes`/`nudgeSelectedNotesExact`，
                    // 片段 `moveSelectedClips`/`nudgeSelectedClipsExact`（组级，保持相对间距）。
                    if ((k.ctrl or k.shift) and
                        (k.code == 0x25 or k.code == 0x26 or k.code == 0x27 or k.code == 0x28))
                    {
                        const big = k.ctrl;
                        if (app.piano.pattern != null) {
                            var mv = app.pending_move orelse MoveReq{};
                            const grid: i32 = @max(1, model.snapSteps(app.piano.snap));
                            mv.exact = mv.exact or big; // Ctrl 粗移 = 全有或全无（见 App.nudgeSelectedNotesExact）
                            switch (k.code) {
                                0x26 => mv.d_pitch += if (big) 12 else 1,
                                0x28 => mv.d_pitch -= if (big) 12 else 1,
                                0x25 => mv.d_step -= if (big) app.steps_per_bar else grid,
                                0x27 => mv.d_step += if (big) app.steps_per_bar else grid,
                                else => {},
                            }
                            app.pending_move = mv;
                        } else {
                            // 片段（播放列表）：↑/↓ = 一轨（**↑ 是上一轨 = track 减小**，见 `clipArrowMove`）
                            const one = App.clipArrowMove(@intCast(k.code), big, @max(1, model.snapSteps(app.playlist.snap)), app.steps_per_bar);
                            var mv = app.pending_clip_move orelse MoveReq{};
                            mv.d_step += one.d_step;
                            mv.d_pitch += one.d_pitch;
                            mv.exact = mv.exact or one.exact;
                            app.pending_clip_move = mv;
                        }
                    }
                    if (k.ctrl and (k.code == 'B' or k.code == 'b')) app.pending_edit_op = .clone_right;
                    if (k.ctrl and (k.code == 'C' or k.code == 'c')) app.pending_edit_op = .copy;
                    if (k.ctrl and (k.code == 'X' or k.code == 'x')) app.pending_edit_op = .cut;
                    if (k.ctrl and (k.code == 'V' or k.code == 'v')) app.pending_edit_op = .paste;
                    if (k.ctrl and (k.code == 'A' or k.code == 'a')) app.pending_edit_op = .select_all;
                    if (k.ctrl and (k.code == 'M' or k.code == 'm')) app.pending_edit_op = .toggle_mute;
                    // Ctrl+Q：绝对量化（钢琴窗 → 选中音符；播放列表 → 选中片段）
                    if (k.ctrl and (k.code == 'Q' or k.code == 'q')) app.pending_edit_op = .quantize;
                    // ── 撤销/重做 ──
                    // Ctrl+Z 撤销；Ctrl+Alt+Z（或 Ctrl+Shift+Z）重做
                    if (k.ctrl and (k.code == 'Z' or k.code == 'z')) {
                        if (k.alt or k.shift) {
                            if (app.redo()) app.setToastWith("重做：{s}", .{app.historyLabel()});
                        } else {
                            // 提示用**被撤销的操作名**——undo 之前先读当前状态标签
                            // （undo 后 history_current 已指向到达的状态）
                            const undone: []const u8 = app.historyLabel();
                            if (app.undo()) app.setToastWith("撤销：{s}", .{undone});
                        }
                    }
                },
                .resize => {},
                .char => |cp| {
                    // 文本输入（重命名）：字符追加（含中文 IME 上屏——字符经
                    // WM_CHAR 到达；emoji 等代理对已在 window.zig 过滤）
                    if (app.text_input.active) app.textInputAppend(cp);
                },
                else => {},
            }
        }

        // 2) 绘制
        // 文本输入（重命名）：输入期间鼠标也归输入框独占（下层控件收不到）：
        // - 点在框外：提交（吞掉该次点击）
        // - 点在框内：定位光标；按住拖动 = 框选（光标跟随鼠标，可拖出框外）
        if (app.text_input.active) {
            const ti = &app.text_input;
            // 框内 x → 字节偏移（带着水平滚动偏移）——按下与拖动共用一个换算
            const idx_at = struct {
                fn f(u: *Ui, t: *const @TypeOf(app.text_input), mx_l: i32) usize {
                    const local: f32 = @floatFromInt(mx_l - (t.x + 4) + t.view_off);
                    return u.textIndexAtX(t.text(), local);
                }
            }.f;
            const mx_l = i2l(ui_input.mouse_x, scale);
            const my_l = i2l(ui_input.mouse_y, scale);
            const in_box = mx_l >= ti.x and mx_l < ti.x + ti.w and
                my_l >= ti.y and my_l < ti.y + text_input_h;
            if (ui_input.mouse_pressed) {
                if (!in_box) {
                    app.textInputCommit();
                    ui_input.mouse_down = false; // 防拖动启动
                } else {
                    // 框内按下：定位光标（锚点=击点）；按住拖动才是框选
                    app.textInputPointerDown(idx_at(&ui, ti, mx_l));
                }
                ui_input.mouse_pressed = false;
                ui_input.mouse_double = false;
            } else if (ti.drag_active) {
                if (ui_input.mouse_down) {
                    app.textInputPointerMove(idx_at(&ui, ti, mx_l));
                } else {
                    app.textInputPointerUp();
                }
            }
            // 右键：同样吞掉（不让下层弹右键菜单，也不取消输入）；中键同理
            ui_input.mouse_right_pressed = false;
            ui_input.mouse_middle_pressed = false;
        }
        // 同步乐器指针/增益到音频线程（成本极低；删除乐器后自动变 null）
        for (0..app.params.instruments_cap) |i| {
            const has = i < app.instruments.items.len;
            const inst: ?*const model.Instrument = if (has) &app.instruments.items[i] else null;
            const sp: ?*synth.SynthParams = if (has) app.instruments.items[i].synth else null;
            app.params.synth_ptrs[i].store(sp, .monotonic);
            const g: f32 = if (has)
                (if (app.instruments.items[i].muted) 0.0 else app.instruments.items[i].volume)
            else
                0.0;
            app.params.instrument_gain[i].store(g, .monotonic);
            // 乐器声像（0-1）；空槽位 → 0.5（居中，防旧值残留）
            app.params.instrument_pan[i].store(if (has) app.instruments.items[i].pan else 0.5, .monotonic);
            // 乐器弯音位置（0..1；0.5 = 不弯）——音高自动化的静态基线
            app.params.instrument_pitch[i].store(if (has) app.instruments.items[i].pitch else 0.5, .monotonic);
            app.params.instrument_bend_range[i].store(
                if (has) std.math.clamp(app.instruments.items[i].bend_range, 0.0, model.bend_range_max) else model.bend_range_default,
                .monotonic,
            );
            // 混音通道路由（`mixer` 已是 0 起；**按实际通道数**钳制——
            // 否则通道数减少后旧值会指向不存在的通道，实测 bug）
            const n_ch: u32 = @intCast(app.mixer_channels_state.items.len);
            const ch: u32 = if (has and n_ch > 0)
                @intCast(std.math.clamp(app.instruments.items[i].mixer, 0, @as(i32, @intCast(n_ch)) - 1))
            else
                0;
            app.params.instrument_channel[i].store(ch, .monotonic);
            // MIDI 通道（-1 = 无）：VSTi 事件按它写进 `channel`（多通道插件必需）
            app.params.instrument_midi_channel[i].store(if (inst) |it| it.midi_channel else -1, .monotonic);
            // **弯音参数解析**（UI 线程；通道变化 / 还没查到 → 节流重试）：VST3 的 pitch bend = 参数，
            // `IMidiMapping(kPitchBend)` 给出参数 id；查不到 → 0（不支持，车道保留但不驱动）。
            if (inst) |it| {
                if (it.kind == .vst3) {
                    if (it.plugin) |pl| {
                        const ch_now: u8 = @intCast(std.math.clamp(@max(it.midi_channel, 0), 0, 15));
                        pl.maybeQueryPitchParam(ch_now);
                    }
                }
            }
            // 乐器类型 + 鼓组层槽位（kind 边沿会在音频侧触发全释音）
            app.params.instrument_kind[i].store(if (inst) |it| @backingInt(it.kind) else 0, .monotonic);
            // SF2：播放表指针（表由 App 在换库/换 program 时重建）
            app.params.instrument_sf2_table[i].store(if (inst) |it| it.sf2_table else null, .monotonic);
            // VST3 乐器实例（kind == 2；帧末 syncInstrumentPlugins 惰性加载/发布）
            app.params.instrument_plugin[i].store(if (inst) |it| it.plugin else null, .monotonic);
            // 鼓组池惰性分配 / 清理挂起（池随乐器生存；删除/装载由帧末回收）
            if (inst) |it| {
                if (it.kit != null) {
                    app.ensureKitPool(i);
                    app.ensureKitSampler(i);
                    // 含 VST3 层才分配（纯合成器鼓组不白占内存）——
                    // **加载路径必须也调**：只在 `kitLayerAddVst3` 里调的话，
                    // 从工程打开后 `engine.kit_vsti[i]` 为 null → 音频侧整层跳过 → 完全无声（实测 bug）。
                    var has_vst3 = false;
                    for (it.kit.?.pads.items) |*pad| {
                        for (pad.layers.items) |*ly| {
                            if (ly.kind == .vst3) {
                                has_vst3 = true;
                                break;
                            }
                        }
                        if (has_vst3) break;
                    }
                    if (has_vst3) app.ensureKitVsti(i);
                } else if (app.engine.kit_chunks.len > i and app.engine.kit_chunks[i].load(.monotonic) != null) {
                    app.kit_gc_pending = true; // 不再是鼓组 → 帧末释放其池
                }
            }
            // 鼓组：把各垫的层**展平**到 16 个槽位（垫按音高升序；槽位顺序 = 扫过垫再扫层）。
            // 槽位音高 = 垫音高（音频侧 on 事件按音高分发，多槽位同音高 = 多层叠加）
            var slot: usize = 0;
            if (inst) |it| {
                if (it.kit) |kit| {
                    outer: for (kit.pads.items) |pad| {
                        for (pad.layers.items) |ly| {
                            if (slot >= audio.kit_max_layers) break :outer;
                            app.params.kit_layer_pitch[i][slot].store(pad.pitch, .monotonic);
                            app.params.kit_layer_gain[i][slot].store(ly.gain, .monotonic);
                            app.params.kit_layer_params[i][slot].store(ly.params, .monotonic);
                            // VST3 层：实例指针**先于** kind 发布（音频侧 kind==2 时指针
                            // 必然已是新值——避免“新 kind + 旧退役实例”窗口）
                            app.params.kit_layer_plugin[i][slot].store(if (ly.kind == .vst3) ly.plugin else null, .monotonic);
                            // 采样器层：采样数据指针/trim（同样指针先于 kind）
                            app.params.kit_layer_asset[i][slot].store(if (ly.kind == .sampler) app.kitLayerAssetData(&ly) else null, .monotonic);
                            app.params.kit_layer_trim_start[i][slot].store(ly.trim_start, .monotonic);
                            app.params.kit_layer_trim_len[i][slot].store(ly.trim_len, .monotonic);
                            app.params.kit_layer_speed[i][slot].store(ly.speed, .monotonic);
                            app.params.kit_layer_kind[i][slot].store(@backingInt(ly.kind), .monotonic);
                            slot += 1;
                        }
                    }
                }
            }
            // 清掉多余旧槽位（层数减少时防旧指针/旧音高残留；同样指针先清、kind 后清）
            while (slot < audio.kit_max_layers) : (slot += 1) {
                app.params.kit_layer_plugin[i][slot].store(null, .monotonic);
                app.params.kit_layer_asset[i][slot].store(null, .monotonic);
                app.params.kit_layer_trim_start[i][slot].store(0, .monotonic);
                app.params.kit_layer_trim_len[i][slot].store(0, .monotonic);
                app.params.kit_layer_speed[i][slot].store(1.0, .monotonic);
                app.params.kit_layer_kind[i][slot].store(0, .monotonic);
                app.params.kit_layer_pitch[i][slot].store(0, .monotonic);
                app.params.kit_layer_params[i][slot].store(null, .monotonic);
            }
            app.params.kit_layer_count[i].store(@intCast(slot), .monotonic);
        }

        // **自动化必须在静态同步之后“立刻”写入**：静态同步每帧会把 `instrument_gain`
        // 写回推子的值；若自动化延后到帧末再写，两者在同一帧内交替存在 →
        // 音频线程随机读到“推子值”或“自动化值”（实测：同一场景一次全正常、一次半静音）。
        app.publishAutoLane();

        // 同步调音台通道参数（增益/声像/静音/效果链）到音频线程
        // （发布顺序（链长最后写）硬约束在 `App.publishChannelParams` 里，回归测试共用）
        const n_mixer: usize = @min(app.mixer_channels_state.items.len, app.params.channels_cap);
        app.params.channel_count.store(@intCast(n_mixer), .monotonic);
        for (0..n_mixer) |ci| app.publishChannelParams(ci);

        // 播放推进 + 序列器调度：**由音频采样时钟驱动**（frames_played），不由渲染驱动。
        // 每步 = 1 / (每拍步数) 拍；每拍步数 = U / 分母（拍号可变）。
        // **导出期间冻结 UI 传输**（离线渲染独占引擎：tick/循环回跳/lookahead 会 gen++
        // 清 stash 并释放声部 → 导出中途静音，实测 bug）
        if (app.playing and app.export_wav == null) {
            // **步位置：直接读音频侧的积分器**（`play_step`）。
            // 不能用“锚点等式”（start_step + (帧 − start_frame)/step_frames）：
            // BPM 一变，那个公式会拿**新速率**重算历史 → 游标跳一大截（实测：BPM 曲线渐快时
            // 提前触发循环回跳、暂停后游标往右蹿）。音频侧是按块积分推进的，它才是真相。
            const acc = app.params.play_step.load(.monotonic);
            const cur: i32 = if (acc > 0)
                @intFromFloat(@floor(acc))
            else blk: {
                // 兜底（刚起播、积分器还没发过值）：老公式
                const frames = app.params.frames_played.load(.monotonic);
                const bpm: f64 = @max(model.bpm_min, @as(f64, std.math.clamp(app.bpm, model.bpm_min, model.bpm_max)));
                const spb_per_beat: f64 = @floatFromInt(@max(1, model.stepsPerBeat(app.time_den)));
                const step_frames: f64 = @max(1.0, @as(f64, @floatFromInt(app.params.sample_rate)) * 60.0 / (bpm * spb_per_beat));
                const elapsed_frames: u64 = frames -| app.playback.start_frame;
                const es: i32 = std.math.cast(i32, @as(u64, @intFromFloat(@as(f64, @floatFromInt(elapsed_frames)) / step_frames))) orelse std.math.maxInt(i32);
                break :blk app.playback.start_step + es;
            };
            if (app.sel.song_mode) {
                app.playback.song_step = cur;
            } else {
                app.playback.piano_step = cur;
            }

            // 循环回跳（循环区域 / 内容末尾自动循环）——
            // 必须在推进后、调度前检查：回跳会重置传输基准并重扫调度窗口。
            app.tickPlaybackLoop();

            // **A4**：前瞻推送已删除——音频线程直接从快照取事件（见 docs/scheduler-protocol.md §11）
        }
        // 同步发声音高缓存（音频线程回传的位掩码 → 当前乐器的音高集合）
        {
            const si: usize = @intCast(std.math.clamp(app.sel.instrument, 0, @as(i32, @intCast(app.params.instruments_cap)) - 1));
            app.sounding.set(app.params.sounding_lo[si].load(.monotonic), app.params.sounding_hi[si].load(.monotonic));
        }

        // 同步 BPM / 每拍步数 到音频线程（序列器换算步→帧用）
        app.applyTempoAutomation(app.frame_dt_ns); // BPM 自动化（有绑定才生效）
        // **UI 游标步位置**（停止态下音频侧用它做自动化/渲染的步参考）
        app.params.ui_cursor_step.store(@floatFromInt(app.playback.cursorStep(true)), .monotonic);
        app.params.ui_cursor_valid.store(true, .monotonic);
        app.params.bpm.store(std.math.clamp(app.bpm, model.bpm_min, model.bpm_max), .monotonic);
        app.params.time_num.store(app.time_num, .monotonic);
        app.params.time_den.store(app.time_den, .monotonic);
        app.params.steps_per_beat.store(@intCast(model.stepsPerBeat(app.time_den)), .monotonic);
        // 节拍器开关（settings.json 持久；UI 每帧同步 → 音频线程只读）
        app.params.metronome.store(app.metronome_on and app.export_wav == null, .monotonic);

        ui.renderer = r_mod.Renderer.init(&win.fb);
        ui.renderer.scale = scale; // **DPI 缩放**：所有图元在 renderer 内部乘 scale
        ui.frame_n +%= 1; // 立即式 UI：本帧序号（Debug 撞车检测按帧重置）
        // **文本输入框打开时的 hover 独占**：点击已在上面被输入框吞掉，但 hover / 光标
        // 仍会穿到下层（实测：框后面元素仍弹 hover）。
        // 只把**给 UI 的每帧副本**换成屏外坐标；`ui_input` 是跨帧持存的，
        // 改它会导致下一帧仍拿到 -100000（鼠标不动就没有 move 事件来覆盖）——
        // 详见 `docs/pitfalls.md`《不要为了隔离 hover 而改写跨帧持存的输入状态》。
        const ui_mx: i32 = if (app.text_input.active) -100000 else ui_input.mouse_x;
        const ui_my: i32 = if (app.text_input.active) -100000 else ui_input.mouse_y;
        ui.mouse_x = i2l(ui_mx, scale);
        ui.mouse_y = i2l(ui_my, scale);
        ui.mouse_down = ui_input.mouse_down;
        ui.mouse_pressed = ui_input.mouse_pressed;
        ui.mouse_released = ui_input.mouse_released;
        ui.mouse_right_pressed = ui_input.mouse_right_pressed;
        ui.mouse_right_long = ui_input.mouse_right_long;
        // 步进音序器全屏面板打开 → 下层本帧不吃点击（否则点格子会把下面的片段也选中）
        if (comptime @import("builtin").abi.isAndroid()) {
            if (app.step_seq_open) ui.input_blocked = true;
        }
        ui.mouse_right_down = ui_input.mouse_right_down;
        ui.mouse_middle_pressed = ui_input.mouse_middle_pressed;
        ui.mouse_middle_down = ui_input.mouse_middle_down;
        ui.mouse_double = ui_input.mouse_double;
        ui.wheel = ui_input.wheel;
        // 手势钉值钩子：本帧有鼠标按下 → 可能是新操作起手（拖动/点击）——先钉住
        // 进行中的手势（滚轮/插件侧），保证历史因果顺序
        if (ui_input.mouse_pressed or ui_input.mouse_right_pressed) app.pinPendingGesture();
        ui.wheel_ctrl = ui_input.wheel_ctrl;
        ui.wheel_alt = ui_input.wheel_alt;
        ui.wheel_shift = ui_input.wheel_shift;
        ui.mods_ctrl = ui_input.mods_ctrl;
        ui.mods_shift = ui_input.mods_shift;
        ui.mods_alt = ui_input.mods_alt;

        // 内置选择器开着：**背景 UI 看不到输入**（否则点击会穿透到播放列表放片段），
        // 但选择器自己要能点 → 先把输入暂存，画到选择器时再恢复。
        var modal_input: @TypeOf(ui_input) = undefined;
        if (picker != null) {
            modal_input = ui_input;
            ui.mouse_down = false;
            ui.mouse_pressed = false;
            ui.mouse_released = false;
            ui.mouse_right_pressed = false;
            ui.mouse_right_down = false;
            ui.mouse_middle_pressed = false;
            ui.mouse_middle_down = false;
            ui.mouse_double = false;
            ui.wheel = 0;
        }

        // **文本输入开始时，把键盘焦点抢回主窗口**。
        // 嵌入式插件编辑器（Win：`WS_CHILD` 子窗口）在显示时会 `SetFocus(自己)`，
        // 之后 WM_KEYDOWN/WM_CHAR 全进了插件窗口 → 我们的输入框打不了字，
        // 系统还会发“无效按键”的蜂鸣声（实测：换 Vital 后点搜索框/重命名输入不了）。
        // Linux 同理：插件 UI 是独立顶层窗口，需要 XSetInputFocus 抢回来。
        if (app.text_input.active and !prev_text_input_active) win.focusMain();
        prev_text_input_active = app.text_input.active;

        // □ 缩放拖动：鼠标冻结（光标隐藏 + 锚定不动，位移经 frozen_dy 传入）
        // **防御**：捕获必须伴随“按住”。控件清理遗漏（实测：id 撞车导致 `active_id` 被别的
        // 控件抢清、`mouse_capture` 永远清不掉）会让光标**永久隐藏**。
        // ⚠ **兑底必须在帧末**（见下面 `ui.endFrame()` 前）：若在帧首就清掉，
        // 松手那一帧 `frozenDeltaY()` 已返回 0 → 拖拽控件把“总位移=0”再算一遍
        // → 值被拉回按下时的起点（实测：“拖完松手就回退”，所有拖拽行都中招）。
        if (ui.mouse_capture) {
            win.beginMouseCapture();
            ui.cursor = .hidden;
        } else {
            win.endMouseCapture();
        }
        ui.frozen_dy = i2l(win.frozenDeltaY(), scale);

        ui.beginFrame();
        // **最小化：跳过整个绘制**（帧缓冲保持最后一帧内容；恢复时首帧全量重画，
        // X11 另有 Expose→present 兜底）。`endFrame` 照常跑——输入边沿每帧被清理，
        // 不会把最小化期间收不到的点击攒到恢复后重放。
        if (!minimized) {
            drawApp(&ui, &app, ui.renderer.logicalWidth(), ui.renderer.logicalHeight(), frame_start_ns);
            // 文件菜单：在 UI 之后、endFrame **之前**（endFrame 会清 mouse_pressed——
            // 放在之后则菜单永远收不到点击，实测“点菜单没反应”）
            // macOS：这两套自绘下拉已迁至系统菜单栏，不参与绘制/命中
            if (comptime builtin.os.tag != .macos) {
                if (app.file_menu_open) drawFileMenu(&ui, &app);
                if (app.help_menu_open) drawHelpMenu(&ui, &app);
            }
            // 样式右键菜单：同上（浮动窗口之后，否则会被盖住）
            if (app.panels.ctx_pattern != null) view_panels.drawPatternCtxMenu(&ui, &app);
            if (app.panels.ctx_audio_style != null) view_panels.drawAudioStyleCtxMenu(&ui, &app);
            // 轨道右键菜单（最外层同上——在浮动窗口之后）
            if (app.panels.ctx_track != null) view_playlist.drawTrackCtxMenu(&ui, &app);
            // BPM 右键菜单（同上：必须在工具栏/视图/窗口之后才不会被盖住）
            if (app.panels.ctx_bpm) drawBpmCtxMenu(&ui, &app);
            // VST 参数行内 `自动化` 菜单（同上：超过窗口层的话会被窗口层自己的屏蔽卡住）
            if (app.vst_auto.menu_open) view_vst_auto.drawMenu(&ui, &app);
            // 播放列表曲线行右键菜单（同上：面板内的值轨是后画的，画在面板里会被曲线盖住）
            if (app.curve_menu.open) view_playlist.drawCurveMenu(&ui, &app);
            // 预设浏览器（模态；同上——浮动窗口之后）
            if (app.preset_browser.open) view_presets.draw(&ui, &app, ui.renderer.logicalWidth(), ui.renderer.logicalHeight());
            // 模态确认框（最上层；自绘——避开系统 MessageBox 把鼠标吸到默认按钮）
            if (app.modal != null) {
                // 注：裁切覆盖矩形由各对话框**按自身矩形**登记（不是全屏）——全屏裁掉会让
                // 插件 UI 在弹窗期间“消失”（用户实测反馈）；只按对话框裁，插件保持可见，
                // 输入由 `setEditorEnabled` 闸门拦截（禁用窗点击归父窗口）。
                drawModal(&ui, &app);
            }
            // 导出格式面板（模态；文件选择前先选格式与质量）
            if (app.export_options_win.open) drawExportOptionsDialog(&ui, &app, io);
            // 缩放确认条（立即生效后的 15 s 后悔窗口；浮在最上层，键盘 Enter/Esc 也能用）
            if (app.scale_confirm != null) drawScaleConfirm(&ui, &app);
            // 导出进度窗（模态；置于最上层——导出期间其余元素均不可操作）
            if (app.export_wav != null) drawExportDialog(&ui, &app, io);
            // 文本输入框（最顶层——跨窗口/菜单，重命名乐器/通道用）
            if (app.text_input.active) {
                const ti = &app.text_input;
                if (ti.caret_epoch == 0) ti.caret_epoch = text_edit.nowMs(); // 刚激活 → 从"亮"开始
                ui.noteOverlayRect(ti.x, ti.y, ti.w, text_input_h); // 遮挡插件子窗口
                ui.renderer.fillRect(ti.x + 2, ti.y + 2, ti.w, text_input_h, r_mod.rgb(12, 13, 16)); // 阴影
                ui.textFieldInput(ti.text(), ti.cursor, ti.selection(), ti.drag_active, &ti.view_off, ti.caret_epoch, ti.x, ti.y, ti.w, text_input_h);
            }
            // 内置文件选择器（模态，绘于最上层）——先画它，再统一 present
            if (picker) |*pk| {
                // 恢复本帧输入给选择器（背景在 drawApp 期间看到的是“空输入”）
                // ⚠ 必须和帧首一样做物理→逻辑坐标换算：`ui_input.mouse_*` 是物理像素，
                // 而选择器用 renderer.logicalWidth/Height + 逻辑坐标；漏换算在 UI 缩放
                // 1.1 等非 100% 下会把 hover/点击落到偏下（甚至偏右）的条目。
                ui.mouse_x = i2l(modal_input.mouse_x, scale);
                ui.mouse_y = i2l(modal_input.mouse_y, scale);
                ui.mouse_down = modal_input.mouse_down;
                ui.mouse_pressed = modal_input.mouse_pressed;
                ui.mouse_released = modal_input.mouse_released;
                ui.mouse_right_pressed = modal_input.mouse_right_pressed;
                ui.mouse_right_down = modal_input.mouse_right_down;
                ui.mouse_middle_pressed = modal_input.mouse_middle_pressed;
                ui.mouse_middle_down = modal_input.mouse_middle_down;
                ui.mouse_double = modal_input.mouse_double;
                ui.wheel = modal_input.wheel;
                switch (file_picker.draw(&ui, pk, ui.renderer.logicalWidth(), ui.renderer.logicalHeight())) {
                    .pending => {},
                    .cancelled => {
                        if (filedialog.supported()) app.setToast(pk.cancel_text);
                        pk.deinit();
                        picker = null;
                    },
                    .chosen => |path| {
                        const use_ = pk.use_;
                        pk.deinit();
                        picker = null;
                        dispatchPick(&app, io, use_, path);
                        app.allocator.free(path);
                    },
                }
            }
            // 触屏底部区：**只有一排功能键**（视图切换已挪到顶部工具栏，不再重复占位置）
            if (comptime builtin.abi.isAndroid()) {
                const bar_h: i32 = 46;
                const scr_w: i32 = @intCast(win.fb.width);
                const func_y: i32 = @as(i32, @intCast(win.fb.height)) - util.status_h - bar_h - 4;

                // ── 步进音序器面板：整块盖住主体（打开时下层不接收点击）──
                if (app.step_seq_open) {
                    const prev_blocked = ui.input_blocked;
                    ui.input_blocked = false; // 本面板自己的控件要能点（下层已在帧首屏蔽）
                    const body_top: i32 = util.toolbar_h;
                    const body_bh: i32 = @max(60, func_y - 6 - body_top);
                    const hdr_h: i32 = 42;
                    ui.renderer.fillRect(0, body_top, scr_w, body_bh, ui.theme.panel);
                    ui.renderer.hline(0, body_top, scr_w, ui.theme.panel_border);
                    // 顶栏：小节翻页 + 加乐器（传输键在顶部工具栏，不在这里重复）
                    const hby: i32 = body_top + 5;
                    const hbh: i32 = 32;
                    // 传输控制**不在这里重复**：顶部工具栏已有播放/停止，这里只放音序器独有的
                    if (ui.button(9203, "上一小节", 8, hby, 96, hbh)) step_bar = @max(0, step_bar - 1);
                    if (ui.button(9204, "下一小节", 110, hby, 96, hbh)) step_bar += 1;
                    var lbl: [64]u8 = undefined;
                    const bar_txt = std.fmt.bufPrint(&lbl, "第 {d} 小节", .{step_bar + 1}) catch "小节";
                    ui.label(bar_txt, 216, hby + 11, ui.theme.text_dim);
                    if (ui.button(9205, "加乐器", scr_w - 100, hby, 92, hbh)) app.openPresetBrowser(.create_instrument);
                    ui.renderer.hline(0, body_top + hdr_h, scr_w, ui.theme.panel_border);

                    const name_w: i32 = 128;
                    const row_h: i32 = 46;
                    const pad_gap: i32 = 3;
                    const ctrl_w: i32 = 104; // 右侧静音/音量列
                    const grid_x: i32 = name_w + 6;
                    const grid_right: i32 = scr_w - ctrl_w - 6;
                    const cell_w: i32 = @max(12, @divTrunc(grid_right - grid_x, 16));
                    const list_top: i32 = body_top + hdr_h + 2;
                    const list_bottom: i32 = body_top + body_bh;
                    const view_h: i32 = @max(40, list_bottom - list_top);

                    // 行数（鼓组 = 每个垫一行）
                    var total_rows: i32 = 0;
                    for (app.instruments.items) |inst2| total_rows += if (inst2.kind == .drumkit) 6 else 1;
                    const content_h: i32 = total_rows * row_h;
                    const max_scroll: i32 = @max(0, content_h - view_h);
                    // 纵向滚动：在左侧名字列上按住上下拖（格子区留给打击，不抢手势）
                    if (util.hitUI(&ui, 0, list_top, name_w - 4, view_h)) {
                        if (ui.mouse_pressed) step_drag_y = ui.mouse_y;
                        if (ui.mouse_down and step_drag_y != 0) {
                            step_scroll = std.math.clamp(step_scroll - (ui.mouse_y - step_drag_y), 0, max_scroll);
                            step_drag_y = ui.mouse_y;
                        }
                    }
                    if (!ui.mouse_down) step_drag_y = 0;
                    if (ui.wheel != 0 and util.hitUI(&ui, 0, list_top, scr_w, view_h)) {
                        step_scroll = std.math.clamp(step_scroll - ui.wheel * 28, 0, max_scroll);
                    }
                    step_scroll = std.math.clamp(step_scroll, 0, max_scroll);

                    const pat: i32 = app.sel.pattern;
                    const step_u: i32 = @divTrunc(model.units_per_whole, 16);
                    const dot_cols = [_]r_mod.Color{
                        r_mod.rgb(90, 170, 255),  r_mod.rgb(120, 210, 150), r_mod.rgb(230, 170, 90),
                        r_mod.rgb(200, 120, 210), r_mod.rgb(230, 120, 130), r_mod.rgb(120, 200, 230),
                    };
                    const saved_clip = ui.renderer.pushClip(0, list_top, scr_w, view_h);
                    var ry2: i32 = list_top - step_scroll;
                    var ii: usize = 0;
                    while (ii < app.instruments.items.len) : (ii += 1) {
                        const inst = &app.instruments.items[ii];
                        const dot: r_mod.Color = dot_cols[ii % dot_cols.len];
                        const is_kit = inst.kind == .drumkit;
                        const first_pitch: i32 = if (is_kit) 36 else 60;
                        const last_pitch: i32 = if (is_kit) 41 else 60;
                        var pitch: i32 = first_pitch;
                        while (pitch <= last_pitch) : (pitch += 1) {
                            if (ry2 > list_bottom) break;
                            if (ry2 + row_h <= list_top) {
                                // 整行都在视口上方（滚过去了）：只推进 y，不画也不吃点击
                                ry2 += row_h;
                                continue;
                            }
                            if (true) {
                                var nm_buf: [48]u8 = undefined;
                                var nm: []const u8 = inst.name;
                                if (is_kit) {
                                    const pad_nm = model.drumKeyLabel(&nm_buf, inst.kit, pitch);
                                    nm = if (pad_nm.len > 0) pad_nm else inst.name;
                                } else if (inst.kind == .sf2) {
                                    if (inst.load_failed) {
                                        nm = "载入失败";
                                    } else if (inst.sf2_loading) {
                                        nm = std.fmt.bufPrint(&nm_buf, "{s}…", .{inst.name[0..@min(inst.name.len, 20)]}) catch inst.name;
                                    }
                                }
                                ui.renderer.fillRect(8, ry2 + 16, 10, 10, dot);
                                ui.label(@as([]const u8, nm), 24, ry2 + 14, if (is_kit) ui.theme.text_dim else ui.theme.text);
                                // 触屏：点名字列 = 打开这个乐器的编辑器（换音色入口，
                                // 与通道机架"点名字"同一个动作，一个动作一个实现）
                                if (!is_kit and util.hitUI(&ui, 0, ry2 + 2, name_w - 4, row_h - 4)) {
                                    if (ui.mouse_pressed) app.openInstrumentEditor(ii);
                                }
                                var k: usize = 0;
                                while (k < 16) : (k += 1) {
                                    const px2: i32 = grid_x + @as(i32, @intCast(k)) * cell_w;
                                    const py2: i32 = ry2 + 2;
                                    const cw2: i32 = cell_w - pad_gap;
                                    const step: i32 = (step_bar * 16 + @as(i32, @intCast(k))) * step_u;
                                    const note_i = model.topmostNoteAt(app.notes.items, pat, @intCast(ii), pitch, step);
                                    const on = note_i != null;
                                    const beat: bool = (@mod(k, 4) == 0);
                                    const bg = if (on) dot else if (beat) ui.theme.slider_track else ui.theme.item_alt;
                                    ui.renderer.fillRect(px2, py2, cw2, row_h - 4, bg);
                                    ui.renderer.strokeRect(px2, py2, cw2, row_h - 4, ui.theme.panel_border);
                                    const hit_pad = util.hitUI(&ui, px2, py2, cw2, row_h - 4);
                                    if (hit_pad and ui.mouse_pressed) {
                                        if (on) {
                                            _ = app.eraseNotesAt(pat, @intCast(ii), pitch, step, .topmost);
                                            app.commitHistory("步进：删音符");
                                        } else {
                                            if (is_kit) _ = app.kitPadEnsure(@intCast(ii), @intCast(pitch));
                                            app.addNote(.{ .step = step, .len = step_u, .pitch = pitch, .pattern = pat, .instrument = @intCast(ii), .velocity = 100, .pan = 0.5 });
                                            app.auditionOnInst(@intCast(ii), pitch);
                                            app.commitHistory("步进：加音符");
                                        }
                                    }
                                    // 长按已有音符 → 力度循环 100 → 127 → 40 → 70（手机上调力度只能这么来）
                                    if (hit_pad and ui.mouse_right_long) {
                                        if (note_i) |ni| {
                                            const n = &app.notes.items[ni];
                                            n.velocity = switch (n.velocity) {
                                                100 => 127,
                                                127 => 40,
                                                40 => 70,
                                                else => 100,
                                            };
                                            app.commitHistory("步进：改力度");
                                            app.setToastWith("力度 {d}", .{n.velocity});
                                            app.auditionOnInst(@intCast(ii), pitch);
                                        }
                                    }
                                }
                                // 行右侧：静音 + 音量（FLM 通道机架那排开关）
                                const mute_x: i32 = scr_w - 96;
                                const mute_y: i32 = ry2 + 8;
                                if (util.hitUI(&ui, mute_x, mute_y, 30, 30)) {
                                    ui.renderer.fillRect(mute_x, mute_y, 30, 30, if (inst.muted) ui.theme.danger else ui.theme.item_alt);
                                    if (ui.mouse_pressed) {
                                        inst.muted = !inst.muted;
                                        app.commitHistory(if (inst.muted) "静音乐器" else "取消静音乐器");
                                    }
                                } else {
                                    ui.renderer.fillRect(mute_x, mute_y, 30, 30, if (inst.muted) ui.theme.danger else ui.theme.item_alt);
                                }
                                ui.renderer.strokeRect(mute_x, mute_y, 30, 30, ui.theme.panel_border);
                                const vol_x: i32 = scr_w - 60;
                                const vol_y: i32 = ry2 + 17;
                                ui.renderer.fillRect(vol_x, vol_y, 52, 12, ui.theme.slider_track);
                                const vw2: i32 = @intFromFloat(@max(0, @min(1, inst.volume)) * 52);
                                ui.renderer.fillRect(vol_x, vol_y, vw2, 12, dot);
                                const vol_id: u64 = 9400 + @as(u64, ii);
                                if (util.hitUI(&ui, vol_x, vol_y - 6, 52, 24) and ui.mouse_pressed) ui.active_id = vol_id;
                                if (ui.active_id == vol_id and ui.mouse_down) {
                                    const t: f32 = std.math.clamp(@as(f32, @floatFromInt(ui.mouse_x - vol_x)) / 52.0, 0, 1);
                                    inst.volume = t;
                                }
                                if (ui.active_id == vol_id and !ui.mouse_down) {
                                    ui.active_id = 0;
                                    app.commitHistory("乐器音量");
                                }
                            }
                            ry2 += row_h;
                        }
                    }
                    ui.renderer.popClip(saved_clip);
                    // 滚动提示条：内容超一屏时右缘画一条细轨
                    if (max_scroll > 0) {
                        const track_h: i32 = view_h - 8;
                        const thumb_h: i32 = @max(24, @divTrunc(track_h * view_h, content_h));
                        const thumb_y: i32 = list_top + 4 + @divTrunc((track_h - thumb_h) * step_scroll, max_scroll);
                        ui.renderer.fillRect(scr_w - 4, list_top + 4, 3, track_h, ui.theme.slider_track);
                        ui.renderer.fillRect(scr_w - 4, thumb_y, 3, thumb_h, ui.theme.accent);
                    }
                    ui.input_blocked = prev_blocked;
                }
            }
            // 触屏功能键：底部一条大按钮（键盘快捷键在手机上按不出来，这里给等效入口）
            if (comptime builtin.abi.isAndroid()) {
                const bh2: i32 = 46;
                const by2: i32 = @as(i32, @intCast(win.fb.height)) - util.status_h - bh2 - 4;
                const labels = [_][]const u8{ "撤销", "重做", "删除", "复制", "粘贴", "全选" };
                const keys = [_]u32{ 0x5A, 0x5A, 0x2E, 0x43, 0x56, 0x41 };
                const ctrls = [_]bool{ true, true, false, true, true, true };
                const shifts = [_]bool{ false, true, false, false, false, false };
                var bi: usize = 0;
                const bw2: i32 = @divTrunc(@as(i32, @intCast(win.fb.width)) - 12, 6) - 4;
                while (bi < 6) : (bi += 1) {
                    const bx2: i32 = 6 + @as(i32, @intCast(bi)) * (bw2 + 4);
                    if (ui.button(9001 + @as(u64, bi), labels[bi], bx2, by2, bw2, bh2)) {
                        win.injectKey(keys[bi], ctrls[bi], shifts[bi]);
                    }
                }
            }
        } // if (!minimized)：绘制块结束
        ui.endFrame();
        // **帧末兑底**：没按着却还挂着捕获 → 清掉（下一帧 `endMouseCapture()` 会恢复光标）。
        // 放在**绘图之后**：松手那一帧控件仍能拿到完整的 `frozen_dy`（见帧首注释）。
        if (!ui.mouse_down) ui.mouse_capture = false;

        // 普通拖动（滚动条/片段/音符/分隔条）捕获鼠标：拖出窗口后仍能收到松开事件
        // （否则拖动状态卡死，鼠标移回时误触发拖动分支 → 回弹/跳变）。
        // 文本框框选（拖出框/窗口）同理由此受益。
        // 冻结模式由 begin/endMouseCapture 自行管理，此处不碰。
        if (!ui.mouse_capture) win.setDragCapture(ui.active_id != 0 or app.text_input.drag_active);

        // 冻结中的光标：强制隐藏（控件可能在绘制时请求了别的形状）
        if (win.mouse_captured) ui.cursor = .hidden;

        // 3) 光标形状（UI 在绘制时按需请求）
        win.setCursor(ui.cursor);

        // 4) 呈现（原生子窗口＝插件编辑器：按**其当前可见区域**裁掉回写——
        //    未遮挡=整矩形跳过（防闪烁）；被弹窗/窗口遮挡的（已 SetWindowRgn 裁掉）
        //    部分照常回写（保证盖在插件上的窗口/弹窗正常覆盖，不破洞）。
        // **最小化时跳过**：窗口不可见，BitBlt 纯属白烧（恢复时 Expose / 首帧重画兜底）。
        // 启动动画（仅安卓）：整屏铺黑 → 图标居中 → 末段渐隐，露出后面已经画好的界面
        if (comptime builtin.abi.isAndroid()) {
            if (!splash_done) {
                if (splash_start_ns == 0) splash_start_ns = frame_start_ns;
                const el = frame_start_ns - splash_start_ns;
                const ms: i64 = std.time.ns_per_ms;
                if (el >= 2600 * ms) {
                    splash_done = true;
                } else {
                    const fbw: i32 = @intCast(ui.renderer.fb.width);
                    const fbh: i32 = @intCast(ui.renderer.fb.height);
                    ui.renderer.fillRect(0, 0, fbw, fbh, 0xFF000000);
                    const f_in: f32 = @min(1.0, @as(f32, @floatFromInt(el)) / @as(f32, @floatFromInt(420 * ms)));
                    const f_out: f32 = if (el > 1700 * ms)
                        1.0 - @as(f32, @floatFromInt(el - 1700 * ms)) / @as(f32, @floatFromInt(900 * ms))
                    else
                        1.0;
                    const op_f: f32 = std.math.clamp(f_in * f_out, 0, 1);
                    const op: u8 = @intFromFloat(op_f * 255.0);
                    const side: i32 = @divTrunc(fbh * 46, 100);
                    const lx: i32 = @divTrunc(fbw - side, 2);
                    const ly: i32 = @divTrunc(fbh - side, 2);
                    ui.renderer.blitRGBA(@embedFile("assets/Sawdust-Icon-128.rgba"), 128, 128, lx, ly, side, side, op);
                    // 下方一行小字：名字 + 版本（淡入淡出同图标）
                    const ty = ly + side + @divTrunc(fbh, 28);
                    if (op > 12) {
                        const label = "Sawdust · " ++ app_version_short;
                        const tw: i32 = @intFromFloat(ui.font.measure(label));
                        ui.labelCentered(label, @divTrunc(fbw - tw, 2), ty, 20, (@as(u32, op) << 24) | 0x0099AACC);
                    }
                }
            }
        }
        if (!minimized) {
            collectEditorPresents(&app, &win);
            win.present();
        }
        // 安卓：**前后台**。切到后台系统随时会杀进程 → 立刻落盘并停帧，回来再从
        // data/autosave.saw 恢复（以前在后台继续渲染，还会撞上已销毁的 surface）。
        if (comptime builtin.abi.isAndroid()) {
            if (@import("window_android.zig").isPaused()) {
                if (!paused_saved) {
                    paused_saved = true;
                    if (app.dirty and app.export_wav == null) {
                        if (std.fmt.allocPrint(allocator, "{s}/autosave.saw", .{data_root})) |ap| {
                            defer allocator.free(ap);
                            if (app.exportProject()) |proj| {
                                defer app.freeProject(proj);
                                if (persist.toBinary(allocator, proj)) |bytes| {
                                    defer allocator.free(bytes);
                                    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ap, .data = bytes }) catch {};
                                } else |_| {}
                            } else |_| {}
                        } else |_| {}
                    }
                    saveUiState(allocator, io, data_root, &app);
                }
                std.Io.sleep(io, .fromNanoseconds(120 * std.time.ns_per_ms), .awake) catch {};
                continue;
            }
        }
        // 安卓：**自动保存兜底**。切后台 20~30 秒系统就可能杀掉进程，回来等于重置。
        // 计时**只在手松开之后**才走：拖动时 `dirty` 一真是常态，固定周期会在拖的那几秒里
        // 反复全量序列化（工程一大就容易一阵一阵掉帧）→ 松手后静置 2 秒再落盘。
        // 一直按着不松的极端情况不靠这里兜底，`onPause` 会强制落一次。
        if (comptime builtin.abi.isAndroid()) {
            if (ui_input.mouse_down or ui_input.mouse_right_down) {
                autosave_acc_ns = 0;
            } else {
                autosave_acc_ns += app.frame_dt_ns;
            }
            if (autosave_acc_ns >= 2 * std.time.ns_per_s) {
                autosave_acc_ns = 0;
                if (app.dirty and app.export_wav == null) {
                    if (std.fmt.allocPrint(allocator, "{s}/autosave.saw", .{data_root})) |ap| {
                        defer allocator.free(ap);
                        if (app.exportProject()) |proj| {
                            defer app.freeProject(proj);
                            if (persist.toBinary(allocator, proj)) |bytes| {
                                defer allocator.free(bytes);
                                std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ap, .data = bytes }) catch {};
                            } else |_| {}
                        } else |_| {}
                    } else |_| {}
                }
                saveUiState(allocator, io, data_root, &app);
            }
        }
        // 4.1) 历史提交（拖动类操作 **coalesce**：鼠标松开才提交一次——
        // 一次拖动 = 一条历史，而不是每帧一条；左右键都算）
        // 注：滚轮/插件侧改动走“起手提交 + 静置钉值”手势（`touchGesture`）。
        if (app.history_pending) |label| {
            if (!ui_input.mouse_down and !ui_input.mouse_right_down) {
                app.pinPendingGesture(); // 新提交起手：先钉住进行中的手势
                app.commitHistory(label);
                app.history_pending = null;
            }
        }
        app.pollGestureHistory();
        app.pollClipAutoGrow(); // 端点未拉过的片段随音符自动加长（帧末一趟）
        app.pollRecording(); // 录音中：临时片段跟着已录帧数拉长
        app.pollCaptureDevice(); // 采集设备跟随当前录音/监听需求（会重建设备 → 只能帧末做）
        app.pollCapacityReclaim();
        app.pollSnapshotRebuild(); // pull 模型：内容指纹门控的快照重建/发布

        // 容量自动回收（删除/装载后滞回缩容；无声时几乎零开销）

        // 4.1z) 文件对话框：推进待处理的"选文件"请求（B 方案；内部目前仍是外部对话框）
        handlePick(&app, &win, io, &picker, &folder_pending);

        // 4.2) 帧末执行待定的文件操作（对话框在此弹出——不在事件迭代/绘制中，
        // 避免 pushEvent realloc 使迭代中的 events slice 悬空）
        if (app.pending_file_action) |act| {
            app.pending_file_action = null;
            ui.active_id = 0; // 对话框会抢走鼠标：清掉拖动状态
            win.setDragCapture(false);
            switch (act) {
                .new => newProjectWithConfirm(&app), // 新建（空）：脏 → 先走确认
                .open => {
                    // 已有待定路径（脏确认后继续打开）→ 直接加载；
                    // 否则弹对话框选文件
                    if (app.pending_open_path) |p| {
                        defer app.clearPendingOpen();
                        loadProjectFromPath(&app, io, p);
                    } else {
                        openProjectWithDialog(&app, &win, io);
                    }
                },
                .save => saveProject(&app, &win, io, false),
                .save_as => saveProject(&app, &win, io, true),
                .import_midi => importMidiWithDialog(&app, &win, io),
                .export_midi => exportMidiWithDialog(&app, &win, io),
                .export_wav => {
                    // 打开导出面板就**停播**：用户选格式/目录的那段时间里，
                    // 尾音自然衰减完 → 开始渲染时引擎已安静，导出的文件头不会带播放中的残响。
                    if (app.playing) app.stopPlayback();
                    app.export_options_win.open = true;
                    app.export_options_win.probe_req = true; // 打开面板时重新探测 FFmpeg
                },
            }
        }

        // 4.2b) 导出进度推进（分块；完成后自动收尾——见 `App.exportWavFrame`）
        if (app.export_wav != null) app.exportWavFrame(io);

        // 4.3) 预设库操作（文件 IO——同上帧末；App 无 io）
        if (app.pending_preset) |act| {
            app.pending_preset = null;
            switch (act) {
                .scan => scanPresets(&app, io),
                .load => |l| loadPreset(&app, io, l.intent, l.cat, l.choice),
                .save => |s| savePreset(&app, io, s.source, s.name_buf[0..s.name_len], s.overwrite),
                .rename => |r| renamePreset(&app, io, r.cat, r.old_buf[0..r.old_len], r.new_buf[0..r.new_len]),
                .delete => |d| deletePreset(&app, io, d.cat, d.name_buf[0..d.name_len]),
            }
        }

        // 4.4) 设置落盘（脏 → 写 settings.json；IO 在帧末）
        // 4.25) 音频输出偏好落盘（**设备变更立即生效**；后端变更仍需重启）
        if (audio_pref.pending) |pb| {
            if (pb.backend != audio_pref.current.backend) {
                // 换后端 = 重建 ma_context：仍按“重启后生效”
                audio_pref.pending = null;
                audio_pref.current = pb;
                app.settings_dirty = true; // 音频后端/设备现在也存在 settings.json 里
                audio_pref.saved = true;
            } else if (app.export_wav != null) {
                // 导出期间设备被独占停用：保留 pending，导出结束后再切
            } else {
                audio_pref.pending = null;
                if (app.engine.switchPlaybackDevice(pb.deviceName(), pb.exclusive, pb.buffer_frames)) |_| {
                    audio_pref.current = pb;
                    app.settings_dirty = true; // 同上：设置统一落 settings.json
                    audio_pref.saved = false; // 已立即生效，不再显示“重启后生效”
                    const dev_label: []const u8 = if (pb.deviceName().len == 0) "系统默认" else pb.deviceName();
                    if (pb.exclusive and app.engine.exclusiveFallback() != .none) {
                        // 独占没成，但共享模式已接管（不会没声音）——说清原因
                        app.setToastWith("已应用输出设置：{s}（独占不可用：{s}，已回退共享）", .{ dev_label, app.engine.exclusiveFallbackText() });
                    } else {
                        app.setToastWith("已切换输出设备：{s}", .{dev_label});
                    }
                } else |e| {
                    // 引擎已回滚到原设备；不落盘、不改 current（UI 仍显示实际在用的设备）
                    audio_pref.saved = false;
                    app.setToastWith("切换输出设备失败：{s}（仍在使用当前设备）", .{@errorName(e)});
                }
            }
        }

        // 4.3) 字体重载'（设置页点“重新加载字体”；装完新字体不必重启）
        if (font_info.reload_requested) {
            font_info.reload_requested = false;
            // 先加载新的，成功后再换（失败就继续用旧的，不让 UI 变空）
            if (loadFont(allocator, io, scale, app.fontPath())) |nf| {
                font.deinit();
                font = nf;
                ui.font = &font;
                if (font_big) |*fb| fb.deinit();
                font_big = makeBigFont(allocator, io, scale);
                ui.font_big = if (font_big) |*fb| fb else null;
            } else |_| {}
        }

        if (app.settings_dirty) {
            app.settings_dirty = false;
            saveSettings(&app, io);
        }

        // 4.4b) （已移除：加插件走预设面板；浏览文件走插件管理单文件条目）
        // 4.4b3) 插件管理：文件夹/文件选择 + 扫描管理（帧末；io 在此可用）
        if (app.pending_plugin_folder_pick) {
            app.pending_plugin_folder_pick = false;
            pickPluginFolder(&app, &win);
        }
        if (app.pending_plugin_file_pick) {
            app.pending_plugin_file_pick = false;
            pickPluginFile(&app, &win);
        }
        // 音色库（.sf2）：**复用同一套文件夹/单文件配置**——不用单独的添加入口；
        // 只要在管理器里加文件夹/文件，扫描就会顺带把 `.sf2` 收进来。
        pumpSf2Scan(&app, io);
        if (app.pending_scan_start) {
            app.pending_scan_start = false;
            startPluginScan(&app, io);
        }
        if (app.pending_scan_cancel) {
            app.pending_scan_cancel = false;
            cancelPluginScan(&app);
            cancelSf2Scan(&app);
        }
        if (app.pending_relocate_instrument) |ri| {
            app.pending_relocate_instrument = null;
            relocateInstrumentDialog(&app, &win, ri);
        }
        // 系统拖入的音频文件 → 建样式 + 放到播放列表（游标处；同起点自动错开）
        // 系统拖入的文件 → 按落点分区处理（播放列表=放片段 / 样式栏=只建样式 / 其他=忽略）
        // 落点用**拖放协议给的坐标**（`win.dropPoint()`）：外部拖放期间指针被源程序抓住，
        // 我们收不到 mousemove，`ui.mouse_x/y` 是**旧的**（实测：片段落在离松手处很远的地方）。
        {
            const dp = win.dropPoint();
            // 拖放坐标是**物理像素** → 转成逻辑像素再参与命中
            const dp_lx: ?i32 = if (dp) |p| i2l(p.x, scale) else null;
            const dp_ly: ?i32 = if (dp) |p| i2l(p.y, scale) else null;
            handleDroppedFiles(&app, &win, dp_lx orelse ui.mouse_x, dp_ly orelse ui.mouse_y, ui.renderer.logicalWidth(), ui.renderer.logicalHeight());
        }
        if (app.pending_load_sample) |pls| {
            app.pending_load_sample = null;
            loadSampleDialog(&app, &win, pls.instrument, pls.pitch, pls.layer);
        }
        // SF2：面板「浏览…」→ 选音色库文件
        if (app.pending_sf2_pick) |si| {
            app.pending_sf2_pick = null;
            pickSf2File(&app, si);
        }
        if (app.pending_relocate_effect) |re| {
            app.pending_relocate_effect = null;
            relocateEffectDialog(&app, &win, re.ch, re.slot);
        }
        pollPluginScan(&app, io);
        // 插件配置落盘（管理器改动；同 4.4 设置落盘模式）
        if (app.plugin_cfg_dirty) {
            app.plugin_cfg_dirty = false;
            if (pluginDataRoot(&app)) |pdr| {
                if (app.plugin_cfg) |*cfg| cfg.save(io, pdr) catch app.setToast("插件配置保存失败");
            }
        }
        // 音色库配置落盘（已并入插件配置，无需单独存）
        // 音色库列表变了 → 重建预设库（左栏的"音色库行"）
        if (app.sf2_lib_dirty) {
            app.sf2_lib_dirty = false;
            scanPresets(&app, io);
        }
        // 4.4c) VST3 插件槽同步：退役实例回收 + 惰性加载（导入/撤销恢复后）
        syncPluginSlots(&app);
        // 4.4d) VST3 乐器实例同步（惰性加载 + 编辑器编辑轮询）
        syncInstrumentPlugins(&app);
        // 4.4d-2) SF2 乐器：惰性加载/重试 + 退役播放表回收
        syncSf2Instruments(&app, io);
        // 4.4d-3) SF2 面板不再有“预听”（删掉了写死 C4 的试听，避免误触）
        app.syncKitLayerPlugins();
        app.pollImports(); // P2：收尾已完成的异步导入（必须在 rebuildAudioTable 之前）
        app.stepMediaScan(6); // 媒体重定位面板的扇扫作业（每帧最多 6ms，不卡 UI）
        app.rebuildAudioTable();
        app.pollPreview();
        app.pollOutMeter();
        // 设备看门狗：意外停下（导出恢复失败等）→ 每帧尝试重启；正常时仅一次状态判断
        if (app.engine.initialized and app.export_wav == null and app.engine.deviceState() != 2) {
            app.engine.resumeDevice();
        }
        // 4.4e) VST3 插件界面嵌入同步（面板 → 子窗口；遮挡→隐藏；见函数注释）
        syncPluginEditors(&app, &ui, ui.renderer.logicalWidth(), ui.renderer.logicalHeight());
        // X11：把插件编辑器窗口的事件抽干（Windows 由系统消息泵处理，这里是空操作）
        _ = vst_host.pumpEditorEvents();

        // 4.5) 同步窗口标题（脏标记 `*` + 工程名；仅在变化时刷 Win32）
        const cur_name = app.projectName();
        const name_changed = blk: {
            const a = app.title_applied_name orelse break :blk (cur_name != null);
            const b = cur_name orelse break :blk true;
            break :blk !std.mem.eql(u8, a, b);
        };
        if (app.title_applied_dirty != app.dirty or name_changed) {
            app.title_applied_dirty = app.dirty;
            if (app.title_applied_name) |old| app.allocator.free(old);
            app.title_applied_name = if (cur_name) |n| (app.allocator.dupe(u8, n) catch null) else null;

            var title_buf: [192]u8 = undefined;
            const base = "Sawdust — Simple Audio Workstation";
            const title = if (cur_name) |n|
                (std.fmt.bufPrint(&title_buf, "Sawdust — {s}", .{n}) catch base)
            else
                base;
            var with_dirty: [208]u8 = undefined;
            const final_title = if (app.dirty)
                (std.fmt.bufPrint(&with_dirty, "* {s}", .{title}) catch title)
            else
                title;
            win.setTitle(final_title);
        }

        // （帧预算睡眠已移到循环首的 `defer`——睡眠时长需减去本帧渲染耗时，
        // 固定尾部睡眠会与渲染耗时叠加，帧率随内容复杂度浮动）
    }
    // 退出清理：扫描 worker 还在跑 → 杀（防孤儿进程；主进程退出不管子进程）
    killScanWorker(&app.plugin_mgr, 3);
    // 扫描队列/累积 JSONL 是堆分配 → 退出前显式释放（否则 Debug 的 SafeAllocator 会报泄漏）
    clearScanQueue(&app);
    // Linux：直接 `_exit`（不跑 atexit / 全局析构）。理由：插件模块常驻（我们不 dlclose），
    // 其后台线程在进程析构期间会踩到已释放内存 → 退出时 segfault。进程整体消失即可。
    if (comptime builtin.os.tag != .windows) std.c.exit(0);
    return 0;
}

/// 文本输入框高度（重命名用；固定值）
const text_input_h: i32 = 22;

// ── 数据目录与预设库（文件 IO 集中区）──

const preset_mod = @import("preset.zig");

extern "kernel32" fn GetModuleFileNameW(hModule: ?*anyopaque, lpFilename: [*]u16, nSize: u32) callconv(win_cc) u32;

/// 可执行文件所在目录（UTF-8 写入 `buf`；失败返回 ""）。
/// 用于定位便携数据目录 `<exe>/data`（见 `preset.resolveDataRoot`）。
fn exeDir(allocator: std.mem.Allocator, io: std.Io, buf: []u8) []const u8 {
    // **非 Windows**：Linux 读 `/proc/self/exe`；macOS 用 `executablePath`（后者在
    // macOS 上走 `_NSGetExecutablePath`）。否则返回 "."，导致 `<exe>/data`、`<exe>/fonts`
    // 退化成 CWD 相对——「单 exe 便携」就失效了。
    if (comptime builtin.os.tag == .macos) {
        const n = std.process.executablePath(io, buf) catch return ".";
        const dir = std.fs.path.dirname(buf[0..n]) orelse return ".";
        return dir;
    } else if (comptime builtin.os.tag != .windows) {
        const n = std.Io.Dir.readLinkAbsolute(io, "/proc/self/exe", buf) catch return ".";
        const dir = std.fs.path.dirname(buf[0..n]) orelse return ".";
        return dir;
    }
    var wbuf: [1024]u16 = undefined;
    const n = GetModuleFileNameW(null, &wbuf, wbuf.len);
    if (n == 0 or n >= wbuf.len) return "";
    const utf8 = std.unicode.utf16LeToUtf8Alloc(allocator, wbuf[0..n]) catch return "";
    defer allocator.free(utf8);
    const dir = std.fs.path.dirname(utf8) orelse return "";
    const m = @min(dir.len, buf.len);
    @memcpy(buf[0..m], dir[0..m]);
    return buf[0..m];
}

/// 首个参数是否为 `--vst-scan`（同二进制自举入口判定；**GUI 初始化之前**调用）。
fn hasScanArg(init: std.process.Init) bool {
    var it = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch return false;
    defer it.deinit();
    _ = it.skip(); // argv0
    const a = it.next() orelse return false;
    return std.mem.eql(u8, a, "--vst-scan");
}

/// 是否带某个 CLI 开关（隐藏用法，主要用于"无交互地跑一次动作"，例如 `--scan-plugins`）
fn hasCliArg(init: std.process.Init, name: []const u8) bool {
    var it = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch return false;
    defer it.deinit();
    _ = it.skip(); // argv0
    while (it.next()) |a| {
        if (std.mem.eql(u8, a, name)) return true;
    }
    return false;
}

/// `--key=value` 形式的隐藏开关；值**拷进调用方缓冲**（不匹配 → null）。
/// ⚠ 必须拷贝：`std.process.Args.Iterator` 在 Windows 上返回的是它内部缓冲的切片，
/// `deinit` 后就悬空（实测：直接返回切片 → 路径变成一串 'U' → FileNotFound）。
fn cliValue(init: std.process.Init, prefix: []const u8, buf: []u8) ?[]const u8 {
    var it = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch return null;
    defer it.deinit();
    _ = it.skip(); // argv0
    while (it.next()) |a| {
        if (a.len > prefix.len and std.mem.startsWith(u8, a, prefix)) {
            const v = a[prefix.len..];
            const n = @min(v.len, buf.len);
            @memcpy(buf[0..n], v[0..n]);
            return buf[0..n];
        }
    }
    return null;
}

/// 从参数列表里挑**第一个位置参数**（不以 `-` 开头）= 启动时要打开的工程文件。
/// 纯函数（仅太长的路径返回 null），便于单测；`projectPathArg` 包一层真 argv 迭代器。
fn pickPositionalArg(args: []const []const u8, buf: []u8) ?[]const u8 {
    for (args) |a| {
        if (a.len == 0 or a[0] == '-') continue; // 空串 / 开关：跳过
        if (a.len > buf.len) return null; // 超长路径：宁可不打开，也不截断成错路径
        @memcpy(buf[0..a.len], a);
        return buf[0..a.len];
    }
    return null;
}

/// 启动时的工程路径参数（argv0 已由调用方跳过）：
/// Windows 文件关联（`"<exe>" "%1"`）、“打开方式”、把 `.saw` 拖到 exe 图标上、
/// 终端里 `Sawdust.exe 某工程.saw` —— 全都长成“argv 里一个裸路径”这个样子。
/// 值拷进 `buf`（理由同 `cliValue`）。
fn projectPathArg(init: std.process.Init, buf: []u8) ?[]const u8 {
    var it = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch return null;
    defer it.deinit();
    _ = it.skip(); // argv0
    var rest: [64][]const u8 = undefined;
    var n: usize = 0;
    while (n < rest.len) : (n += 1) {
        rest[n] = it.next() orelse break;
    }
    return pickPositionalArg(rest[0..n], buf);
}

/// `--check-save=<路径>`：读一遍存档，打印版本/内容概况/错误定位；退出码 0 = 能读能升级。
/// 只验**数据层**（`persist.fromBinary` + 重写成当前版本），不建 App、不碰音频设备。
/// 用途：拿到旧工程先跑一下，比在 UI 里“弹窗 → 确认 → 报错”快得多。
fn checkSaveCli(init: std.process.Init, path: []const u8) !u8 {
    const a = std.heap.page_allocator;
    const data = std.Io.Dir.cwd().readFileAlloc(init.io, path, a, .unlimited) catch |e| {
        std.debug.print("✗ 读取失败（{s}）：{s}\n", .{ path, @errorName(e) });
        return 1;
    };
    defer a.free(data);
    const ver = persist.probeVersion(a, data) orelse {
        std.debug.print("✗ 不是二进制 .saw（旧 JSON 工程？）\n", .{});
        return 1;
    };
    std.debug.print("{s}\n  版本 v{d}（当前 v{d}）  文件 {d} 字节\n", .{ path, ver, persist.binary_version, data.len });
    persist.setTraceErrors(true); // 出错时打印“哪个结构/字段/偏移”
    var parsed = persist.fromBinary(a, data) catch |e| {
        std.debug.print("✗ 读档失败：{s}  {s}\n", .{ @errorName(e), persist.parseErrorHint(e) });
        return 1;
    };
    defer parsed.deinit();
    const p = parsed.value;
    std.debug.print("✓ 读档 OK：bpm={d:.1} 样式={d} 音符={d} 片段={d} 乐器={d} 通道={d} 曲线={d} 绑定={d}\n", .{
        p.bpm,             p.pattern_count, p.notes.len,      p.clips.len,
        p.instruments.len, p.mixer.len,     p.auto_lanes.len, p.auto_bindings.len,
    });
    for (p.instruments, 0..) |ins, i| {
        std.debug.print("  [{d}] kind={d} '{s}' preset='{s}' sf2='{s}' {d}:{d} bend={d:.2}\n", .{
            i, ins.kind, ins.name, ins.preset_name, ins.sf2_path, ins.sf2_bank, ins.sf2_program, ins.bend_range,
        });
    }
    if (ver < persist.binary_version) {
        const re = persist.toBinary(a, p) catch |e| {
            std.debug.print("✗ 升级重写失败：{s}\n", .{@errorName(e)});
            return 1;
        };
        defer a.free(re);
        std.debug.print("✓ 可升级到 v{d}：重写 {d} 字节\n", .{ persist.binary_version, re.len });
    }
    return 0;
}

/// 调度诊断档位（`--sched-log` = 1，`--sched-log=2` = 逐条明细）。
/// 比环境变量更好用：照着命令行就能复现，不用记变量名/不用改全局环境。
fn schedLogLevelArg(init: std.process.Init) u8 {
    var it = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch return 0;
    defer it.deinit();
    _ = it.skip(); // argv0
    while (it.next()) |a| {
        if (std.mem.eql(u8, a, "--sched-log")) return 1;
        if (std.mem.startsWith(u8, a, "--sched-log=")) {
            const v = a["--sched-log=".len..];
            if (v.len > 0 and v[0] == '2') return 2;
            if (v.len > 0 and (v[0] == '0' or v[0] == 'o')) return 0; // =off
            return 1;
        }
        if (std.mem.eql(u8, a, "--log")) return 1;
    }
    return 0;
}

/// 可执行文件**完整路径**（UTF-8 写入 `buf`；失败返回 ""）。
/// 扫描 worker 用同二进制自举（`--vst-scan`）——需把自身路径传给 CreateProcessW。
fn selfExePath(allocator: std.mem.Allocator, buf: []u8) []const u8 {
    if (comptime builtin.os.tag != .windows) {
        // Linux：UTF-8 路径，无需 UTF-16 转换（allocator 用不上）
        const n = std.process.executablePath(port_io.blocking(), buf) catch return "";
        return buf[0..n];
    }
    var wbuf: [1024]u16 = undefined;
    const n = GetModuleFileNameW(null, &wbuf, wbuf.len);
    if (n == 0 or n >= wbuf.len) return "";
    const utf8 = std.unicode.utf16LeToUtf8Alloc(allocator, wbuf[0..n]) catch return "";
    defer allocator.free(utf8);
    const m = @min(utf8.len, buf.len);
    @memcpy(buf[0..m], utf8[0..m]);
    return buf[0..m];
}

/// 结束扫描 worker：Windows = `TerminateProcess`，Linux = `SIGKILL`
/// 备份当前工程文件（`<path>.bak-<unix秒>`）；没有工程路径或读失败 → null
fn killScanWorker(pm: *@import("app.zig").PluginMgrWindow, code: u32) void {
    if (comptime builtin.os.tag == .windows) {
        if (pm.scan_handle) |h| _ = TerminateProcess(h, code);
    } else {
        if (pm.scan_child) |*ch| {
            if (ch.id) |pid| std.posix.kill(@intCast(pid), std.posix.SIG.KILL) catch {};
        }
    }
}

/// 扫描 worker 是否已退出；是 → 返回退出码
fn scanWorkerExitCode(pm: *@import("app.zig").PluginMgrWindow) ?u32 {
    if (comptime builtin.os.tag == .windows) {
        if (pm.scan_handle) |h| {
            var code: u32 = 0;
            if (GetExitCodeProcess(h, &code) != 0 and code != still_active) return code;
        }
        return null;
    }
    if (pm.scan_child) |*ch| {
        const id = ch.id orelse return null;
        const pid: i32 = @intCast(id);
        var status: i32 = 0;
        // 非阻塞回收：0 = 还在跑；== pid = 已退出。
        // 用 std.c.waitpid（跨平台：Linux/macOS/BSD 都有），不用 std.os.linux 硬编码。
        const r = std.c.waitpid(pid, &status, std.c.W.NOHANG);
        if (r < 0) ch.id = null; // ECHILD 等错误：别留着可能已被复用的 pid 给 kill
        if (r != pid) return null;
        ch.id = null; // 已回收：`wait`/`kill` 不能再调
        const st: u32 = @bitCast(status);
        const exited_normally = (st & 0x7f) == 0;
        return if (exited_normally) (st >> 8) & 0xff else 128 + (st & 0x7f);
    }
    return null;
}

/// 扫描预设库（启动/保存后；损坏分类/文件静默跳过——见 preset.scan）
fn scanPresets(app: *App, io: std.Io) void {
    const root = app.dataRoot();
    if (root.len == 0) return; // 未设置数据目录：预设功能禁用
    var buf: [512]u8 = undefined;
    preset_mod.ensureSkeleton(io, root, &buf); // 首次运行建骨架（已存在无害）
    app.preset_lib.deinit(app.allocator);
    app.preset_lib = preset_mod.scan(io, app.allocator, root) catch .{};
    appendVst3Categories(app); // 扫描缓存里的 VST3 乐器 → 合成分类
    app.appendSf2LibraryCategories(); // 已扫描的音色库 → 每本一行（`sf2:<路径>`）
    // 浏览器分类索引钳制（库变化后可能越界）
    const n_cat = app.preset_lib.categories.items.len;
    if (n_cat == 0) {
        app.preset_browser.cat = 0;
    } else if (app.preset_browser.cat >= n_cat) {
        app.preset_browser.cat = n_cat - 1;
    }
}

/// 把扫描缓存中的 VST3 **乐器**合成进预设库（每插件一个分类 `vst3_<cid>`；
/// 与真实目录同名时跳过——真实目录已由常规扫描带出预设列表）。
fn appendVst3Categories(app: *App) void {
    const cache = if (app.plugin_cache) |*c| c else return;
    for (cache.entries) |*e| {
        // 乐器**与效果**都要（效果面板 M5 起也要选 VST3 效果——曾只收乐器，TDR Nova 类纯效果插件被濾掉）
        if (!e.ok or (!e.roleHasInstrument() and !e.roleHasEffect())) continue;
        // 分类身份 = **主 CID**（乐器类优先，否则首个效果类）——与 `canonicalCategoryCid`
        // 同一规则；loadPlugin 选类也是“首个匹配角色”，三者对齐。
        var primary: ?[]const u8 = null;
        for (e.classes) |cl| {
            if (std.mem.eql(u8, cl.kind, "instrument") and cl.cid.len == 32) {
                primary = cl.cid;
                break;
            }
        }
        if (primary == null) {
            for (e.classes) |cl| {
                if (std.mem.eql(u8, cl.kind, "effect") and cl.cid.len == 32) {
                    primary = cl.cid;
                    break;
                }
            }
        }
        const cid = primary orelse continue;
        var idb: [48]u8 = undefined;
        const id = preset_mod.vst3CategoryId(cid, &idb);
        if (id.len == 0) continue;
        if (app.preset_lib.findCategory(id) != null) continue;
        const name = app.allocator.dupe(u8, id) catch continue;
        app.preset_lib.categories.append(app.allocator, .{ .name = name }) catch {
            app.allocator.free(name);
            continue;
        };
    }
}

/// 预设面板选中回调（文件 IO 在这里）：按**意图**分派。
/// **面板已统一**：任何入口都可点任意已实装插件——跨插件 = 顺带换插件
/// （乐器本体）；层仅减法。全部动作可撤销（commitHistory）。
fn loadPreset(app: *App, io: std.Io, intent: PresetIntent, cat: usize, choice: PresetChoice) void {
    const cats = app.preset_lib.categories.items;
    if (cat >= cats.len) return;
    const c = &cats[cat];
    const plugin = c.name;
    // SF2 家族（通用行 `sf2` 或库行 `sf2:<路径>`）：直接建/换乐器（选音色 = 一次点击）
    if (preset_mod.isSf2Category(plugin)) {
        applySf2Choice(app, intent, cat, choice);
        return;
    }
    // VST3 乐器分类：独立流程（路径解析/状态应用/新建或切换）
    if (preset_mod.vst3CidFromCategory(plugin) != null) {
        loadVst3Preset(app, io, intent, cat, choice);
        return;
    }
    // 内建效果器分类（`fx_*`）：单效果预设（创建/替换效果槽）
    if (app_mod.fxKindFromCategory(plugin) != null) {
        loadFxPreset(app, io, intent, cat, choice);
        return;
    }
    if (!app.presetCategorySelectable(intent, plugin)) {
        // 防御（UI 已拦）：按原因提示
        if (std.mem.eql(u8, plugin, preset_mod.plugin_drumkit)) {
            app.setToast("鼓组里不能再嵌鼓组");
        } else {
            app.setToast("该插件的引擎尚未实装");
        }
        return;
    }

    switch (choice) {
        .default => switch (intent) {
            .replace => |t| switch (t) {
                .instrument => |ii| applyInstrumentChoice(app, ii, plugin, null, ""),
                .kit_layer_replace => |ref| applyLayerChoice(app, ref, null, ""),
            },
            .change_instrument => |ii| applyInstrumentChoice(app, ii, plugin, null, ""),
            .create_instrument => createInstrumentChoice(app, plugin, null, ""),
            .create_kit_layer => |ref| addLayerChoice(app, ref, null, ""),
            .create_effect, .replace_effect => app.setToast("请选效果器分类（fx_* / VST3 效果）"),
        },
        .sf2_program => app.setToast("该分类不支持音色条目"), // 非 SF2 分类不会发这个选择
        .preset => |idx| {
            if (idx >= c.presets.items.len) return;
            // 内置分类：层只接受减法（鼓组禁自嵌套；VST3 分类走上方独立流程）
            const is_layer_ctx = switch (intent) {
                .create_kit_layer => true,
                .replace => |t| switch (t) {
                    .kit_layer_replace => true,
                    .instrument => false,
                },
                else => false,
            };
            if (is_layer_ctx and !std.mem.eql(u8, plugin, preset_mod.plugin_subtractive)) {
                app.setToast("鼓组里不能再嵌鼓组");
                return;
            }
            const preset_name = c.presets.items[idx];
            const parsed = preset_mod.load(io, app.allocator, app.dataRoot(), c.dir, preset_name, plugin) catch |e| {
                app.setToastWith("加载预设失败：{s}", .{@errorName(e)});
                return;
            };
            defer parsed.deinit();
            // 来源字符串 `分类/名字`（鼓组层展示用）
            var sbuf: [preset_mod.max_name_len * 2 + 4]u8 = undefined;
            const src = std.fmt.bufPrint(&sbuf, "{s}/{s}", .{ c.name, preset_name }) catch preset_name;

            switch (intent) {
                .replace => |t| switch (t) {
                    .instrument => |ii| applyInstrumentChoice(app, ii, plugin, &parsed.value, preset_name),
                    .kit_layer_replace => |ref| applyLayerChoice(app, ref, &parsed.value.synth, src),
                },
                .change_instrument => |ii| applyInstrumentChoice(app, ii, plugin, &parsed.value, preset_name),
                .create_instrument => createInstrumentChoice(app, plugin, &parsed.value, preset_name),
                .create_kit_layer => |ref| addLayerChoice(app, ref, &parsed.value.synth, src),
                .create_effect, .replace_effect => app.setToast("请选效果器分类（fx_* / VST3 效果）"),
            }
        },
    }
}

/// SF2：按预设面板的选择**建/换**一个乐器。
/// - 通用行（分类 `sf2`，`.default`）→ 未选库的 SF2 乐器（面板里点「浏览…」选文件）；
/// - 库行（分类 `sf2:<路径>`）→ 加载库里的音色（`.default` = 第一个音色，
///   `.sf2_program = i` = 第 i 个）；乐器名自动命名成 `音色名（库名）`。
/// SF2 **没有"保存预设"**（面板只有音量/声像/音高，且随工程存档）。
fn applySf2Choice(app: *App, intent: PresetIntent, cat: usize, choice: PresetChoice) void {
    const cats = app.preset_lib.categories.items;
    if (cat >= cats.len) return;
    const c = &cats[cat];
    // 鼓组层不支持 SF2（v1：SF2 只作为乐器）
    switch (intent) {
        .create_kit_layer => {
            app.setToast("SF2 暂不支持作为鼓组层");
            return;
        },
        .replace => |t| switch (t) {
            .kit_layer_replace => {
                app.setToast("SF2 暂不支持作为鼓组层");
                return;
            },
            else => {},
        },
        else => {},
    }

    // 库行 → 找到缓存里的那本库 + 选中的音色
    const font_path: ?[]const u8 = c.sf2_font;
    var bank: u16 = 0;
    var program: u16 = 0;
    var program_name: []const u8 = "";
    var font_name: []const u8 = "";
    if (font_path) |fp| {
        const fnt = app.sf2LibFind(fp) orelse {
            app.setToast("音色库已不在列表里——请在插件管理中重新扫描");
            return;
        };
        const idx: usize = switch (choice) {
            .default, .preset => 0,
            .sf2_program => |i| i,
        };
        if (idx >= fnt.programs.len) return;
        const p = fnt.programs[idx];
        bank = p.bank;
        program = p.preset;
        program_name = p.name;
        font_name = fnt.name;
    }

    // 建新 or 应用到现有乐器
    var target_idx: i32 = -1;
    switch (intent) {
        .create_instrument => target_idx = app.addInstrumentSf2(),
        .replace => |t| switch (t) {
            .instrument => |ii| target_idx = ii,
            else => return,
        },
        .change_instrument => |ii| target_idx = ii,
        else => return,
    }
    if (target_idx < 0 or target_idx >= @as(i32, @intCast(app.instruments.items.len))) return;
    const ti: usize = @intCast(target_idx);
    // 换/建：先切成 SF2（旧类型内容由 changeInstrumentKind 负责释放）
    if (app.instruments.items[ti].kind != .sf2) _ = app.changeInstrumentKind(ti, .sf2, false);
    const inst = &app.instruments.items[ti];

    if (font_path) |fp| {
        var rbuf: [640]u8 = undefined;
        const resolved = app.resolveAudioPath(fp, &rbuf) orelse fp;
        if (!std.mem.eql(u8, inst.sf2Path(), resolved)) {
            app.sf2Detach(ti);
            inst.setSf2Path(resolved);
        }
        inst.sf2_bank = bank;
        inst.sf2_program = program;
        // ⚠ **同一本库换音色也必须重建播放表**：路径没变 → 不走 detach → 以前不重建，
        // 结果面板显示新音色而音频还在用旧表（“UI 变了但声音不变”，实测 bug）。
        // 库还没挂上（正在后台加载 / 首次加载）→ 不用管，`sf2Attach` 会按 bank/program 建表。
        if (inst.sf2_bank_ptr) |bp| {
            if (bp.findProgram(bank, program) != null) {
                app.sf2RebuildTable(ti);
            } else {
                // 已挂的库与扫描缓存里的元数据不一致（文件被换过）→ 卸掉，帧末按路径重载
                app.sf2Detach(ti);
            }
        }
        // 乐器名：未命名过 → 跟着音色自动叫 `音色名（库名）`（新建与换音色都一样，用户拍板）；
        // 用户亲手改过名（`name_custom`）→ **一律不碰**。与其它引擎共用同一入口。
        app.autoNameAfterPresetChange(ti);
    }
    app.commitHistory(if (font_path != null) "加载音色" else "添加 SF2 乐器");
}

/// VST3 乐器分类的预设加载/新建（路径解析：扫描缓存 CID → dll → 活实例 →
/// 预设 last_path；状态解码后：同插件直恢复/换插件存 pending 帧末应用）。
fn loadVst3Preset(app: *App, io: std.Io, intent: PresetIntent, cat: usize, choice: PresetChoice) void {
    const cats = app.preset_lib.categories.items;
    if (cat >= cats.len) return;
    const c = &cats[cat];
    const id = c.name;
    const cid = preset_mod.vst3CidFromCategory(id) orelse return;

    // 读预设文件（.preset 时；校验 CID 一致）
    var file_buf: ?std.json.Parsed(preset_mod.File) = null;
    defer if (file_buf) |*p| p.deinit();
    switch (choice) {
        .sf2_program => app.setToast("该分类不支持音色条目"),
        .default => {},
        .preset => |idx| {
            if (idx >= c.presets.items.len) return;
            const preset_name = c.presets.items[idx];
            const parsed = preset_mod.load(io, app.allocator, app.dataRoot(), c.dir, preset_name, id) catch |e| {
                app.setToastWith("加载预设失败：{s}", .{@errorName(e)});
                return;
            };
            file_buf = parsed;
            // 身份校验已由 `preset_mod.load` 的 `plugin` 字段比对完成（CID 内嵌于分类 id）
        },
    }
    const file: ?*const preset_mod.File = if (file_buf) |*p| &p.value else null;
    const is_default = switch (choice) {
        .default => true,
        .preset, .sf2_program => false,
    };
    const patch_name: []const u8 = switch (choice) {
        .default => "（默认音色）",
        .preset => |idx| c.presets.items[idx],
        .sf2_program => "（默认音色）",
    };
    const label = app.presetCategoryLabel(id);

    // 路径解析：扫描缓存（CID → dll）→ 活实例 → 预设 last_path
    var path: []const u8 = app.vst3CategoryPath(id) orelse "";
    if (path.len == 0) {
        if (file) |f| {
            if (f.last_path.len > 0) path = f.last_path;
        }
    }
    // 状态解码（调用方释放；移交 pending 时置 null）
    var comp: ?[]u8 = null;
    var ctrl: ?[]u8 = null;
    if (file) |f| {
        comp = app.decodeStateB64(f.vst3_state);
        ctrl = app.decodeStateB64(f.vst3_state_ctrl);
    }
    defer if (comp) |b| app.allocator.free(b);
    defer if (ctrl) |b| app.allocator.free(b);
    const has_state = comp != null or ctrl != null;

    const target_ii: ?i32 = switch (intent) {
        .create_instrument => null,
        .change_instrument => |i| i,
        .replace => |t| switch (t) {
            .instrument => |i| i,
            .kit_layer_replace => null, // 鼓组层：下方专用分支
        },
        .create_kit_layer => null, // 鼓组层：下方专用分支
        .create_effect, .replace_effect => null, // 走下方效果分支
    };

    // ── 鼓组层意图（create_kit_layer / replace.kit_layer_replace）：VST3 乐器层 ──
    // 层 = 乐器槽（`docs/drumkit.md` §7）：创建/换插件与乐器同惯例；实例帧末
    // 惰性加载（`syncKitLayerPlugins`）。层无插件界面（v1）。
    switch (intent) {
        .create_kit_layer => |ref| {
            if (path.len == 0) {
                app.setToast("插件未安装/未扫描到——请在插件管理里扫描或添加文件");
                return;
            }
            var sbuf2: [preset_mod.max_name_len + 96]u8 = undefined;
            const src = if (is_default) label else (std.fmt.bufPrint(&sbuf2, "{s}/{s}", .{ label, patch_name }) catch label);
            if (!app.kitLayerAddVst3(ref.instrument, ref.pitch, path, src)) {
                app.setToastWith("添加失败（层数已满：槽位 {d}）", .{audio.kit_max_layers});
                return;
            }
            if (has_state) {
                // 新层（无实例）→ 状态入 pending，帧末加载后应用（一条历史捕获两者）
                const kit = app.instruments.items[@intCast(ref.instrument)].kit.?;
                if (kit.find(ref.pitch)) |pad| {
                    if (pad.layers.items.len > 0) {
                        const ly = &pad.layers.items[pad.layers.items.len - 1];
                        ly.clearPendingState(app.allocator);
                        ly.pending_state = comp;
                        ly.pending_state_ctrl = ctrl;
                        comp = null;
                        ctrl = null; // 所有权移交（defer 不再释放）
                    }
                }
            }
            app.commitHistory(if (is_default) "添加乐器" else "添加乐器（预设）");
            openKitLayerWindow(app, ref.instrument, ref.pitch); // 顺势展示插件界面（加载后出现）
            app.setToastWith("已添加 VST3 乐器层：{s}（{s}）", .{ label, patch_name });
            return;
        },
        .replace => |t| switch (t) {
            .kit_layer_replace => |ref| {
                const ly = app.kitLayerPtr(ref.instrument, ref.pitch, ref.layer) orelse {
                    app.setToast("目标层已不存在");
                    return;
                };
                const same = blk: {
                    if (ly.kind == .vst3) {
                        if (ly.plugin) |pl| break :blk app.pluginInstanceMatchesCategory(pl, cid);
                    }
                    break :blk false;
                };
                if (same) {
                    if (has_state) {
                        ly.plugin.?.restoreState(comp orelse &.{}, ctrl orelse &.{});
                        // 同乐器路径：恢复后全 128 panic（防幽灵声部永挂）
                        if (app.kitLayerSlot(@intCast(ref.instrument), ref.pitch, ref.layer)) |slot| {
                            app.params.kit_layer_panic[@intCast(ref.instrument)][slot].store(true, .release);
                        }
                        _ = app.kitLayerSetSource(ref.instrument, ref.pitch, ref.layer, patch_name);
                        app.commitHistory("加载预设");
                        app.setToastWith("已加载插件预设：{s}", .{patch_name});
                    } else {
                        app.setToast("（默认音色在新建层或换插件时生效）");
                    }
                    return;
                }
                if (path.len == 0) {
                    app.setToast("插件未安装/未扫描到——请在插件管理里扫描或添加文件");
                    return;
                }
                // 换插件：旧实例退役（帧末按新路径惰性加载）；状态入 pending
                if (ly.plugin) |pl| {
                    ly.plugin = null;
                    app.retirePlugin(pl);
                }
                ly.clearPendingState(app.allocator);
                ly.kind = .vst3;
                ly.setPluginPath(path);
                if (has_state) {
                    ly.pending_state = comp;
                    ly.pending_state_ctrl = ctrl;
                    comp = null;
                    ctrl = null;
                }
                _ = app.kitLayerSetSource(ref.instrument, ref.pitch, ref.layer, if (is_default) "" else patch_name);
                app.commitHistory(if (is_default) "更换层乐器" else "更换层乐器并载入预设");
                app.setToastWith("已切换层乐器：{s}（{s}）", .{ label, patch_name });
                return;
            },
            .instrument => {},
        },
        else => {},
    }

    // ── 效果器意图（create_effect / replace_effect）──
    if (intent == .create_effect or intent == .replace_effect) {
        if (path.len == 0) {
            app.setToast("插件未安装/未扫描到——请在插件管理里扫描或添加文件");
            return;
        }
        if (intent == .replace_effect) {
            const r = intent.replace_effect;
            if (r.ch >= app.mixer_channels_state.items.len) return;
            const chain = &app.mixer_channels_state.items[r.ch].effects;
            if (r.slot >= chain.items.len) return;
            const es = &chain.items[r.slot];
            const same_plugin = blk: {
                if (es.kind == .plugin) {
                    if (es.plugin) |pl| {
                        break :blk app.pluginInstanceMatchesCategory(pl, cid);
                    }
                }
                break :blk false;
            };
            if (same_plugin) {
                if (has_state) {
                    es.plugin.?.restoreState(comp orelse &.{}, ctrl orelse &.{});
                    // 记账（置脏 + 提交）：干净槽不置脏会被判“无变化”而静默丢弃条目
                    app.notePluginStateReplaced(.{ .kind = .fx, .a = @intCast(r.ch), .b = @intCast(r.slot) }, "加载预设");
                    app.setToastWith("已加载插件预设：{s}", .{patch_name});
                } else {
                    app.setToast("（默认音色在新建插件时生效）");
                }
                return;
            }
            // 换成该插件（内置/其它插件 → 此插件）：旧实例退役、状态入 pending
            if (es.plugin) |pl| {
                es.plugin = null;
                app.retirePlugin(pl);
            }
            es.clearPendingState(app.allocator);
            es.setPluginPath(path);
            es.kind = .plugin;
            if (has_state) {
                es.pending_state = comp;
                es.pending_state_ctrl = ctrl;
                comp = null;
                ctrl = null;
            }
            app.mixer_win.panel = .{ .ch = r.ch, .slot = r.slot };
            app.commitHistory("更换效果器");
            app.setToastWith("已更换效果器插件：{s}（{s}）", .{ label, patch_name });
            return;
        }
        // create_effect：通道末尾新建插件槽
        const ch = intent.create_effect;
        const slot = app.addEffect(ch, .plugin) orelse {
            app.setToast("无法添加效果器（数量达上限）");
            return;
        };
        const es = &app.mixer_channels_state.items[ch].effects.items[slot];
        es.setPluginPath(path);
        if (has_state) {
            es.pending_state = comp;
            es.pending_state_ctrl = ctrl;
            comp = null;
            ctrl = null;
        }
        app.mixer_win.panel = .{ .ch = ch, .slot = slot };
        app.bringToFront(&app.effect_win.z);
        app.commitHistory(if (is_default) "添加效果器" else "添加效果器（预设）");
        app.setToastWith("已添加效果器插件：{s}（{s}）", .{ label, patch_name });
        return;
    }

    if (target_ii == null) {
        // 新建
        if (path.len == 0) {
            app.setToast("插件未安装/未扫描到——请在插件管理里扫描或添加文件");
            return;
        }
        const ni = app.addInstrumentVst3(path);
        if (ni < 0) {
            app.setToast("无法添加乐器（数量达上限）");
            return;
        }
        _ = app.setInstrumentPresetName(@intCast(ni), if (is_default) "" else patch_name);
        app.autoNameAfterPresetChange(@intCast(ni)); // `预设名（插件名）` / 纯插件名
        if (has_state) {
            const inst = &app.instruments.items[@intCast(ni)];
            inst.clearPendingState(app.allocator);
            inst.pending_state = comp;
            inst.pending_state_ctrl = ctrl;
            comp = null;
            ctrl = null; // 所有权移交（defer 不再释放）
        }
        // 新增 + 命名/关联名一条历史（`addInstrumentVst3` 内部已提交一次“添加”，
        // 这里把名字/预设关联一起带进快照——否则撤销重做会丢名字）
        app.commitHistory(if (is_default) "添加乐器" else "添加乐器（预设）");
        app.setInstrument(@intCast(ni));
        app.setToastWith("已添加 VST3 乐器：{s}（{s}）", .{ label, patch_name });
        return;
    }

    // 应用到已有乐器（更换乐器 / 替换音色）
    const ii = target_ii.?;
    if (ii < 0 or ii >= @as(i32, @intCast(app.instruments.items.len))) return;
    const same_plugin = blk: {
        const inst = &app.instruments.items[@intCast(ii)];
        if (inst.kind == .vst3) {
            if (inst.plugin) |pl| {
                break :blk app.pluginInstanceMatchesCategory(pl, cid);
            }
        }
        break :blk false;
    };
    if (same_plugin) {
        if (has_state) {
            const pl = app.instruments.items[@intCast(ii)].plugin.?;
            pl.restoreState(comp orelse &.{}, ctrl orelse &.{});
            // 同 syncInstrumentPlugins：恢复后全 128 panic（防幽灵声部永挂）
            app.params.instrument_panic[@intCast(ii)].store(true, .release);
            _ = app.setInstrumentPresetName(@intCast(ii), patch_name);
            app.autoNameAfterPresetChange(@intCast(ii)); // 未命名过 → `预设名（插件名）`
            // 记账（置脏 + 提交）：否则新条目会复用旧 blob（携带过期插件状态）
            app.notePluginStateReplaced(.{ .kind = .instrument, .a = @intCast(ii) }, "加载预设");
            app.setToastWith("已加载插件预设：{s}", .{patch_name});
        } else {
            app.setToast("（默认音色在新建 VST3 乐器或换插件时生效）");
        }
        return;
    }
    if (path.len == 0) {
        app.setToast("插件未安装/未扫描到——请在插件管理里扫描或添加文件");
        return;
    }
    app.applyVst3Instrument(ii, path);
    if (has_state) {
        const inst = &app.instruments.items[@intCast(ii)];
        inst.pending_state = comp;
        inst.pending_state_ctrl = ctrl;
        comp = null;
        ctrl = null;
    }
    _ = app.setInstrumentPresetName(@intCast(ii), if (is_default) "" else patch_name);
    app.autoNameAfterPresetChange(@intCast(ii)); // 预设名（插件名）/ 纯插件名
    app.commitHistory(if (is_default) "更换乐器" else "更换乐器并载入预设");
    if (is_default) {
        app.setToastWith("已切到插件：{s}", .{label});
    } else {
        app.setToastWith("已切到插件并载入预设：{s}（{s}）", .{ label, patch_name });
    }
}

/// 内建效果器分类（`fx_*`）的预设：创建效果槽或替换指定效果槽。
/// 载荷 = kind/mix/p/bands（`preset.File.effect`）。
fn loadFxPreset(app: *App, io: std.Io, intent: PresetIntent, cat: usize, choice: PresetChoice) void {
    const cats = app.preset_lib.categories.items;
    if (cat >= cats.len) return;
    const c = &cats[cat];
    const id = c.name;
    const kind = app_mod.fxKindFromCategory(id) orelse return;
    const is_default = switch (choice) {
        .default => true,
        .preset, .sf2_program => false,
    };
    const patch_name: []const u8 = switch (choice) {
        .default => "",
        .preset => |idx| c.presets.items[idx],
        .sf2_program => "",
    };

    var file_buf: ?std.json.Parsed(preset_mod.File) = null;
    defer if (file_buf) |*p| p.deinit();
    switch (choice) {
        .sf2_program => {},
        .default => {},
        .preset => |idx| {
            if (idx >= c.presets.items.len) return;
            const parsed = preset_mod.load(io, app.allocator, app.dataRoot(), c.dir, c.presets.items[idx], id) catch |e| {
                app.setToastWith("加载预设失败：{s}", .{@errorName(e)});
                return;
            };
            file_buf = parsed;
        },
    }
    const file: ?*const preset_mod.File = if (file_buf) |*p| &p.value else null;

    switch (intent) {
        .create_effect => |ch| {
            const slot = app.addEffect(ch, kind) orelse {
                app.setToast("无法添加效果器（数量达上限）");
                return;
            };
            const es = &app.mixer_channels_state.items[ch].effects.items[slot];
            applyFxParams(es, file);
            app.mixer_win.panel = .{ .ch = ch, .slot = slot };
            app.bringToFront(&app.effect_win.z);
            app.commitHistory(if (is_default) "添加效果器" else "添加效果器（预设）");
            app.setToastWith("已添加效果器：{s}", .{kind.displayName()});
        },
        .replace_effect => |r| {
            if (r.ch >= app.mixer_channels_state.items.len) return;
            const chain = &app.mixer_channels_state.items[r.ch].effects;
            if (r.slot >= chain.items.len) return;
            const es = &chain.items[r.slot];
            const kind_changed = es.kind != kind;
            if (kind_changed) {
                // 从插件换到内置：旧实例退役、路径/状态清空
                if (es.plugin) |pl| {
                    es.plugin = null;
                    app.retirePlugin(pl);
                }
                es.plugin_path_len = 0;
                es.clearPendingState(app.allocator);
                // DSP 状态盒：kind 变了 → 立即退役/清指针（帧末同步会建新的）
                if (es.fx_state) |box| {
                    app.retireFxState(box);
                    es.fx_state = null;
                    app.params.fx_ptrs[r.ch][r.slot].store(null, .monotonic);
                }
                es.kind = kind;
            }
            applyFxParams(es, file);
            app.mixer_win.panel = .{ .ch = r.ch, .slot = r.slot };
            const label: []const u8 = if (kind_changed)
                "更换效果器"
            else if (is_default)
                "重置效果"
            else
                "加载预设";
            app.commitHistory(label);
            if (kind_changed) {
                app.setToastWith("已更换效果器：{s}", .{kind.displayName()});
            } else if (is_default) {
                app.setToast("已重置为默认参数（可撤销）");
            } else {
                app.setToastWith("已加载预设：{s}", .{patch_name});
            }
        },
        else => {},
    }
}

/// 把效果器预设载荷（或类型默认值）写进效果槽（bands 按槽长截断）
fn applyFxParams(es: *app_mod.EffectSlot, file: ?*const preset_mod.File) void {
    if (file) |f| {
        const se = &f.effect;
        es.enabled = se.enabled;
        es.mix = se.mix;
        es.p = se.p;
        const n = @min(se.bands.len, es.bands.len);
        for (se.bands[0..n], 0..) |b, i| es.bands[i] = .{ .freq = b.freq, .gain_db = b.gain_db, .q = b.q };
    } else {
        es.enabled = true;
        es.mix = fx.defaultMix(@backingInt(es.kind));
        if (es.kind != .eq) es.p = fx.defaultParams(@backingInt(es.kind));
        if (es.kind == .eq) es.bands = (app_mod.EffectSlot{}).bands;
    }
}

/// 应用到**乐器本体**（「预设 ▾」/右键更换共用）：跨插件先换类型，
/// 再载音色/套鼓（或默认）——**一条历史**；名字/音量/声像/路由保留。
fn applyInstrumentChoice(app: *App, ii: i32, plugin: []const u8, file: ?*const preset_mod.File, patch_name: []const u8) void {
    if (ii < 0 or ii >= @as(i32, @intCast(app.instruments.items.len))) return;
    const is_kit = std.mem.eql(u8, plugin, preset_mod.plugin_drumkit);
    const kind: model.InstrumentKind = if (is_kit) .drumkit else .synth;
    const kind_changed = app.changeInstrumentKind(@intCast(ii), kind, false);
    if (is_kit) {
        if (file) |f| {
            _ = app.loadKitInto(@intCast(ii), &f.kit);
            _ = app.setInstrumentPresetName(@intCast(ii), patch_name); // 关联名（保存预填用；提交前进快照）
            app.autoNameAfterPresetChange(@intCast(ii)); // 未命名过 → `预设名（鼓组）`
            app.commitHistory(if (kind_changed) "更换乐器" else "加载预设");
            if (kind_changed) {
                app.setToastWith("已更换为鼓组并载入套鼓：{s}", .{patch_name});
            } else {
                app.setToastWith("已加载套鼓：{s}", .{patch_name});
            }
        } else if (kind_changed) {
            _ = app.setInstrumentPresetName(@intCast(ii), "");
            app.autoNameAfterPresetChange(@intCast(ii)); // 无预设名 → 纯类型名
            app.commitHistory("更换乐器");
            app.setToast("已换为鼓组（空套鼓，可撤销）");
        } else {
            // 已是鼓组：默认伪预设 = 重置为空套鼓（与减法的“重置音色”对称）
            const empty = persist.SavedDrumKit{};
            _ = app.loadKitInto(@intCast(ii), &empty);
            _ = app.setInstrumentPresetName(@intCast(ii), "");
            app.autoNameAfterPresetChange(@intCast(ii));
            app.commitHistory("重置音色");
            app.setToast("已重置为空套鼓（可撤销）");
        }
        return;
    }
    // 减法：应用音色（文件）或默认基准
    const inst = &app.instruments.items[@intCast(ii)];
    if (file) |f| {
        persist.importSynth(&f.synth, inst.synth);
        _ = app.setInstrumentPresetName(@intCast(ii), patch_name);
    } else {
        const d = persist.defaultSavedSynth();
        persist.importSynth(&d, inst.synth);
        _ = app.setInstrumentPresetName(@intCast(ii), "");
    }
    app.autoNameAfterPresetChange(@intCast(ii)); // `预设名（减法合成器）` / 纯类型名
    if (file != null) {
        app.commitHistory(if (kind_changed) "更换乐器" else "加载预设");
        if (kind_changed) {
            app.setToastWith("已更换乐器并载入预设：{s}", .{patch_name});
        } else {
            app.setToastWith("已加载预设：{s}", .{patch_name});
        }
    } else {
        app.commitHistory(if (kind_changed) "更换乐器" else "重置音色");
        app.setToast(if (kind_changed) "已换为减法合成器（默认音色）" else "已重置为默认音色");
    }
}

/// 新建乐器（机架「＋ 添加乐器」）
fn createInstrumentChoice(app: *App, plugin: []const u8, file: ?*const preset_mod.File, patch_name: []const u8) void {
    if (std.mem.eql(u8, plugin, preset_mod.plugin_drumkit)) {
        const ni = app.addDrumkit("鼓组");
        if (ni >= 0) {
            if (file) |f| {
                _ = app.loadKitInto(@intCast(ni), &f.kit);
                _ = app.setInstrumentPresetName(@intCast(ni), patch_name);
            }
            app.autoNameAfterPresetChange(@intCast(ni));
        }
        app.commitHistory("添加乐器");
        if (file != null) {
            app.setToastWith("已添加鼓组：{s}", .{patch_name});
        } else {
            app.setToast("已添加鼓组（空套鼓）");
        }
        return;
    }
    const ni = app.addInstrument("减法合成器");
    if (ni >= 0) {
        if (file) |f| {
            persist.importSynth(&f.synth, app.instruments.items[@intCast(ni)].synth);
            _ = app.setInstrumentPresetName(@intCast(ni), patch_name);
        }
        app.autoNameAfterPresetChange(@intCast(ni));
    }
    app.commitHistory("添加乐器");
    if (file != null) {
        app.setToastWith("已添加乐器：{s}", .{patch_name});
    } else {
        app.setToast("已添加乐器（默认音色）");
    }
}

/// 鼓垫**加一个乐器**（层 = 乐器槽）
fn addLayerChoice(app: *App, ref: PresetIntent.KitPadRef, patch: ?*const persist.SavedSynth, src: []const u8) void {
    if (!app.kitLayerAdd(ref.instrument, ref.pitch, patch, src)) {
        app.setToastWith("添加失败（层数已满：槽位 {d} / 减法层 {d}）", .{ audio.kit_max_layers, audio.kit_max_synth_layers });
        return;
    }
    app.commitHistory("添加乐器");
    openKitLayerWindow(app, ref.instrument, ref.pitch);
    app.setToast("已添加乐器 — 在窗口里点「预设」换音色");
}

/// 应用到**已有鼓组层**（层窗口「预设 ▾」）：换音色/默认 + 更新来源名
fn applyLayerChoice(app: *App, ref: PresetTarget.KitLayerRef, patch: ?*const persist.SavedSynth, src: []const u8) void {
    const lp = app.kitLayerParams(ref.instrument, ref.pitch, ref.layer) orelse {
        app.setToast("目标层已不存在");
        return;
    };
    // 目标层若为 VST3 → 换回减法（插件退役；防“显示减法预设但仍响插件”）
    app.kitLayerClearVst3(ref.instrument, ref.pitch, ref.layer);
    if (patch) |p| {
        persist.importSynth(p, lp);
    } else {
        const d = persist.defaultSavedSynth();
        persist.importSynth(&d, lp);
    }
    _ = app.kitLayerSetSource(ref.instrument, ref.pitch, ref.layer, src); // 默认（src=""）= 清来源
    app.commitHistory(if (patch != null) "加载预设" else "重置音色");
    if (patch != null) {
        app.setToast("已加载预设到该层");
    } else {
        app.setToast("已重置该层为默认音色");
    }
}

/// 打开刚添加的鼓组层乐器窗口（用户顺势点「预设 ▾」）
fn openKitLayerWindow(app: *App, inst_idx: i32, pitch: u8) void {
    if (inst_idx < 0 or inst_idx >= @as(i32, @intCast(app.instruments.items.len))) return;
    const kit = app.instruments.items[@intCast(inst_idx)].kit orelse return;
    const pad = kit.find(pitch) orelse return;
    if (pad.layers.items.len == 0) return;
    app.synth_win.target = .{ .kit_layer_replace = .{
        .instrument = inst_idx,
        .pitch = pitch,
        .layer = pad.layers.items.len - 1,
    } };
    app.synth_win.open = true;
    app.bringToFront(&app.synth_win.z);
}

/// 保存目标当前参数为新预设（名字清洗/重名/原子写在 `preset.save` 内）；
/// 鼓组层：保存后记住来源预设名（展示用）
/// 保存预设（参数槽 / 整组套鼓）；名字清洗/重名/原子写在 `preset.save*` 内。
/// 重名且非覆写 → 弹“是否覆写”确认（`setOverwritePrompt`，确认后重排本函数）。
fn savePreset(app: *App, io: std.Io, source: PresetSaveSource, raw_name: []const u8, overwrite: bool) void {
    const root = app.dataRoot();
    if (root.len == 0) {
        app.setToast("数据目录不可用，无法保存预设");
        return;
    }
    // 清洗后的名字（重名提示/关联名更新都以它为准）
    var nb: [preset_mod.max_name_len]u8 = undefined;
    const clean = preset_mod.sanitizeName(raw_name, &nb);
    if (clean.len == 0) {
        app.setToast("保存预设失败：预设名为空或非法");
        return;
    }
    switch (source) {
        .params => |target| {
            // VST3 乐器 → 独立保存流程（状态快照 + 身份字段；分类 `vst3_<cid>`）
            const vst3_target: ?PresetTarget = switch (target) {
                .instrument => |i| blk: {
                    if (i >= 0 and i < @as(i32, @intCast(app.instruments.items.len)) and
                        app.instruments.items[@intCast(i)].kind == .vst3) break :blk target;
                    break :blk null;
                },
                .kit_layer_replace => |ref| blk: {
                    const ly = app.kitLayerPtr(ref.instrument, ref.pitch, ref.layer) orelse break :blk null;
                    break :blk if (ly.kind == .vst3) target else null;
                },
            };
            if (vst3_target) |t| {
                saveVst3Preset(app, io, root, t, clean, overwrite);
                return;
            }
            // SF2 乐器：**不支持保存预设**（面板只有音量/声像/音高，且随工程存档）
            switch (target) {
                .instrument => |i| {
                    if (i >= 0 and i < @as(i32, @intCast(app.instruments.items.len)) and
                        app.instruments.items[@intCast(i)].kind == .sf2)
                    {
                        app.setToast("SF2 乐器不存预设——选音色请用预设面板里的音色库列表");
                        return;
                    }
                },
                else => {},
            }
            const params = app.resolvePresetTarget(target) orelse {
                app.setToast("保存目标已不存在");
                return;
            };
            const plugin = app.presetTargetPlugin(target);
            const file = preset_mod.File{ .plugin = plugin, .synth = persist.exportSynth(params) };
            var dir_buf: [200]u8 = undefined;
            const dir = app.presetDirForCategory(plugin, "", &dir_buf);
            preset_mod.saveFile(io, app.allocator, root, dir, clean, file, overwrite) catch |e| {
                if (e == error.AlreadyExists and !overwrite) {
                    app.setOverwritePrompt(source, clean);
                    return;
                }
                saveFailed(app, e);
                return;
            };
            // 关联名更新：乐器 → `preset_name`；鼓组层 → `source_preset`（展示用）
            switch (target) {
                .instrument => |i| {
                    if (i >= 0 and i < @as(i32, @intCast(app.instruments.items.len))) {
                        _ = app.setInstrumentPresetName(@intCast(i), clean);
                    }
                },
                .kit_layer_replace => |ref| {
                    var sbuf: [preset_mod.max_name_len * 2 + 4]u8 = undefined;
                    const src = std.fmt.bufPrint(&sbuf, "{s}/{s}", .{ plugin, clean }) catch clean;
                    if (app.kitLayerSetSource(ref.instrument, ref.pitch, ref.layer, src)) {
                        app.commitHistory("保存预设");
                    }
                },
            }
        },
        .kit => |ii| {
            if (ii < 0 or ii >= @as(i32, @intCast(app.instruments.items.len))) return;
            if (app.instruments.items[@intCast(ii)].kit == null) {
                app.setToast("该乐器没有鼓组数据");
                return;
            }
            // 深拷贝快照（自包含：层内嵌合成器参数）→ 写盘后释放
            const snapshot = app.exportKitForSave(@intCast(ii)) orelse {
                app.setToast("导出套鼓失败（内存不足？）");
                return;
            };
            defer app.freeSavedKit(&snapshot, false);
            const file = preset_mod.File{ .plugin = preset_mod.plugin_drumkit, .kit = snapshot };
            preset_mod.saveFile(io, app.allocator, root, preset_mod.plugin_drumkit, clean, file, overwrite) catch |e| {
                if (e == error.AlreadyExists and !overwrite) {
                    app.setOverwritePrompt(source, clean);
                    return;
                }
                saveFailed(app, e);
                return;
            };
            _ = app.setInstrumentPresetName(@intCast(ii), clean);
        },
        .effect => |r| {
            if (r.ch >= app.mixer_channels_state.items.len) {
                app.setToast("保存目标已不存在");
                return;
            }
            const chain = &app.mixer_channels_state.items[r.ch].effects;
            if (r.slot >= chain.items.len) {
                app.setToast("保存目标已不存在");
                return;
            }
            const es = &chain.items[r.slot];
            if (es.kind == .plugin) {
                saveVst3EffectPreset(app, io, root, es, r, clean, overwrite);
            } else {
                const id = es.kind.presetCategoryId() orelse {
                    app.setToast("该效果器不支持保存预设");
                    return;
                };
                // bands 深拷贝（saveFile 只读；写盘后释放）
                const bands = app.allocator.alloc(persist.SavedEqBand, es.bands.len) catch {
                    saveFailed(app, error.OutOfMemory);
                    return;
                };
                defer app.allocator.free(bands);
                for (es.bands, 0..) |b, i| bands[i] = .{ .freq = b.freq, .gain_db = b.gain_db, .q = b.q };
                const file = preset_mod.File{
                    .version = 2,
                    .plugin = id,
                    .effect = .{
                        .kind = @backingInt(es.kind),
                        .enabled = es.enabled,
                        .mix = es.mix,
                        .bands = bands,
                        .p = es.p,
                    },
                };
                var dir_buf: [200]u8 = undefined;
                const dir = app.presetDirForCategory(id, "", &dir_buf);
                preset_mod.saveFile(io, app.allocator, root, dir, clean, file, overwrite) catch |e| {
                    if (e == error.AlreadyExists and !overwrite) {
                        app.setOverwritePrompt(.{ .effect = r }, clean);
                        return;
                    }
                    saveFailed(app, e);
                    return;
                };
            }
        },
    }
    if (overwrite) {
        app.setToastWith("已覆写预设：{s}（其它已加载它的乐器不受影响）", .{clean});
    } else {
        app.setToastWith("已保存预设：{s}", .{clean});
    }
    scanPresets(app, io); // 立即出现在面板列表里
}

/// VST3 效果器预设保存：与乐器版同构（CID **从活实例实时取**；状态 base64 组件+控制器）。
/// 只管写盘/重名；成功 toast 与重扫由 savePreset 共享尾部统一做。
fn saveVst3EffectPreset(app: *App, io: std.Io, root: []const u8, es: *app_mod.EffectSlot, ref: app_mod.EffectRef, clean: []const u8, overwrite: bool) void {
    const pl = es.plugin orelse {
        app.setToast("插件未加载，无法保存预设（稍候重试或检查插件路径）");
        return;
    };
    var hb: [32]u8 = undefined;
    var canon: [32]u8 = undefined;
    const cid_hex = app.canonicalCategoryCid(pl.cidHex(&hb), &canon); // 主 CID（双角色对齐）
    var idb: [48]u8 = undefined;
    const id = preset_mod.vst3CategoryId(cid_hex, &idb);
    if (id.len == 0) {
        app.setToast("无法保存预设：插件 CID 无效");
        return;
    }
    var dir_buf3: [200]u8 = undefined;
    const dir = app.presetDirForCategory(id, pl.name(), &dir_buf3);
    const comp_b64 = app.captureEffectStateB64(es, true) orelse {
        app.setToast("捕获插件状态失败");
        return;
    };
    defer if (comp_b64.len > 0) app.allocator.free(comp_b64);
    const ctrl_b64 = app.captureEffectStateB64(es, false) orelse {
        app.setToast("捕获插件状态失败");
        return;
    };
    defer if (ctrl_b64.len > 0) app.allocator.free(ctrl_b64);
    const file = preset_mod.File{
        .version = 2,
        .plugin = id,
        .name = pl.name(),
        .vendor = pl.vendor(),
        .last_path = es.pluginPath(),
        .vst3_state = comp_b64,
        .vst3_state_ctrl = ctrl_b64,
    };
    preset_mod.saveFile(io, app.allocator, root, dir, clean, file, overwrite) catch |e| {
        if (e == error.AlreadyExists and !overwrite) {
            app.setOverwritePrompt(.{ .effect = ref }, clean);
            return;
        }
        saveFailed(app, e);
        return;
    };
}

/// VST3 乐器预设保存：`plugin = vst3_<cid>`（CID **从活实例实时取**，不依赖
/// 扫描缓存——未扫描过的插件也能存）；状态 base64（组件+控制器）入档。
/// 首次保存自动创建分类目录；与内置流程共用重名/覆写/关联名逻辑。
fn saveVst3Preset(app: *App, io: std.Io, root: []const u8, target: PresetTarget, clean: []const u8, overwrite: bool) void {
    // 解析目标：插件实例 + 路径（乐器本体 / 鼓组 VST3 层）
    const pl: *vst_host.Plugin = switch (target) {
        .instrument => |ii| blk: {
            if (ii < 0 or ii >= @as(i32, @intCast(app.instruments.items.len))) return;
            break :blk app.instruments.items[@intCast(ii)].plugin orelse {
                app.setToast("插件未加载，无法保存预设（稍候重试或检查插件路径）");
                return;
            };
        },
        .kit_layer_replace => |ref| blk: {
            const ly = app.kitLayerPtr(ref.instrument, ref.pitch, ref.layer) orelse return;
            break :blk ly.plugin orelse {
                app.setToast("插件未加载，无法保存预设（稍候重试或检查插件路径）");
                return;
            };
        },
    };
    const path: []const u8 = switch (target) {
        .instrument => |ii| app.instruments.items[@intCast(ii)].pluginPath(),
        .kit_layer_replace => |ref| (app.kitLayerPtr(ref.instrument, ref.pitch, ref.layer) orelse return).pluginPath(),
    };
    var hb: [32]u8 = undefined;
    var canon: [32]u8 = undefined;
    const cid_hex = app.canonicalCategoryCid(pl.cidHex(&hb), &canon); // 主 CID（双角色对齐）
    var idb: [48]u8 = undefined;
    const id = preset_mod.vst3CategoryId(cid_hex, &idb);
    if (id.len == 0) {
        app.setToast("无法保存预设：插件 CID 无效");
        return;
    }
    var dir_buf2: [200]u8 = undefined;
    const dir = app.presetDirForCategory(id, pl.name(), &dir_buf2);
    const st = switch (target) {
        .instrument => |ii| app.captureVst3StateB64(ii),
        .kit_layer_replace => |ref| app.captureLayerVst3StateB64(ref),
    } orelse {
        app.setToast("捕获插件状态失败");
        return;
    };
    defer {
        if (st.comp.len > 0) app.allocator.free(st.comp);
        if (st.ctrl.len > 0) app.allocator.free(st.ctrl);
    }
    const file = preset_mod.File{
        .version = 2,
        .plugin = id,
        .name = pl.name(),
        .vendor = pl.vendor(),
        .last_path = path,
        .vst3_state = st.comp,
        .vst3_state_ctrl = st.ctrl,
    };
    preset_mod.saveFile(io, app.allocator, root, dir, clean, file, overwrite) catch |e| {
        if (e == error.AlreadyExists and !overwrite) {
            app.setOverwritePrompt(.{ .params = target }, clean);
            return;
        }
        saveFailed(app, e);
        return;
    };
    // 名称落点：乐器 → 关联预设名；鼓组层 → 来源名（展示用）+ 一条历史
    switch (target) {
        .instrument => |ii| {
            _ = app.setInstrumentPresetName(@intCast(ii), clean);
        },
        .kit_layer_replace => |ref| {
            var sbuf: [preset_mod.max_name_len * 2 + 4]u8 = undefined;
            const src = std.fmt.bufPrint(&sbuf, "{s}/{s}", .{ id, clean }) catch clean;
            if (app.kitLayerSetSource(ref.instrument, ref.pitch, ref.layer, src)) {
                app.commitHistory("保存预设");
            }
        },
    }
    if (overwrite) {
        app.setToastWith("已覆写预设：{s}", .{clean});
    } else {
        app.setToastWith("已保存预设：{s}", .{clean});
    }
    scanPresets(app, io); // 新分类/条目立即出现在面板里
}

/// 重命名预设文件（重名/空名 → toast；成功后重扫）
fn renamePreset(app: *App, io: std.Io, cat: usize, old_name: []const u8, raw_new: []const u8) void {
    const cats = app.preset_lib.categories.items;
    if (cat >= cats.len) return;
    const dir = cats[cat].dir;
    preset_mod.rename(io, app.dataRoot(), dir, old_name, raw_new) catch |e| {
        const msg = switch (e) {
            error.InvalidName => "新名为空或非法",
            error.AlreadyExists => "同名预设已存在",
            else => "重命名失败",
        };
        app.setToastWith("重命名预设失败：{s}", .{msg});
        return;
    };
    var nb: [preset_mod.max_name_len]u8 = undefined;
    const clean = preset_mod.sanitizeName(raw_new, &nb);
    app.setToastWith("已重命名预设：{s}", .{clean});
    scanPresets(app, io);
}

/// 删除预设文件（确认后的执行路径；成功后重扫）
fn deletePreset(app: *App, io: std.Io, cat: usize, name: []const u8) void {
    const cats = app.preset_lib.categories.items;
    if (cat >= cats.len) return;
    const dir = cats[cat].dir;
    preset_mod.remove(io, app.dataRoot(), dir, name) catch {
        app.setToast("删除预设失败");
        return;
    };
    app.setToastWith("已删除预设：{s}", .{name});
    scanPresets(app, io);
}

/// 保存失败的统一提示文案
fn saveFailed(app: *App, e: anyerror) void {
    const msg = switch (e) {
        error.InvalidName => "预设名为空或非法",
        error.AlreadyExists => "同名预设已存在",
        else => "写入失败",
    };
    app.setToastWith("保存预设失败：{s}", .{msg});
}

const InputState = struct {
    mouse_x: i32 = 0,
    mouse_y: i32 = 0,
    mouse_down: bool = false,
    mouse_pressed: bool = false,
    mouse_released: bool = false,
    mouse_right_pressed: bool = false,
    /// 右键按下来自触屏长按（禁掉擦除类操作）
    mouse_right_long: bool = false,
    mouse_right_down: bool = false,
    mouse_middle_pressed: bool = false,
    mouse_middle_down: bool = false,
    mouse_double: bool = false,
    wheel: i32 = 0,
    wheel_ctrl: bool = false,
    wheel_alt: bool = false,
    wheel_shift: bool = false,
    mods_ctrl: bool = false,
    mods_shift: bool = false,
    mods_alt: bool = false,
};

// ── 主界面组装 ──

/// 浮动窗口条目：`zp` 指向窗口自己的 `z` 字段（提升后无需回写副本）
const WinEntry = struct { zp: *i32, draw: app_mod.WinKind };

/// 浮动窗口的**屏幕矩形**（“点击置顶”的最上层判定 / 层声明 / 裁切记录共用同一张表）
fn winRectOf(app: *App, kind: app_mod.WinKind, scr_w: i32, scr_h: i32) @import("ui.zig").Rect {
    return switch (kind) {
        .rack => .{ .x = app.rack.x, .y = app.rack.y, .w = app.rack.w, .h = app.rack.h },
        .synth => .{ .x = app.synth_win.x, .y = app.synth_win.y, .w = app.synth_win.w, .h = app.synth_win.h },
        .mixer => .{ .x = app.mixer_win.x, .y = app.mixer_win.y, .w = app.mixer_win.w, .h = app.mixer_win.h },
        .effect => .{ .x = app.effect_win.x, .y = app.effect_win.y, .w = app.effect_win.w, .h = app.effect_win.h },
        .help => .{ .x = app.help_win.x, .y = app.help_win.y, .w = app.help_win.w, .h = app.help_win.h },
        .settings => .{ .x = app.settings_win.x, .y = app.settings_win.y, .w = app.settings_win.w, .h = app.settings_win.h },
        .plugin_mgr => .{ .x = app.plugin_mgr.x, .y = app.plugin_mgr.y, .w = app.plugin_mgr.w, .h = app.plugin_mgr.h },
        .tap => .{ .x = app.tap_win.x, .y = app.tap_win.y, .w = app.tap_win.w, .h = app.tap_win.h },
        .media => .{ .x = app.media_win.x, .y = app.media_win.y, .w = app.media_win.w, .h = app.media_win.h },
        .wave => .{ .x = app.wave_win.x, .y = app.wave_win.y, .w = app.wave_win.w, .h = app.wave_win.h },
        .auto => blk: {
            // 常量尺寸 + 同一套锤钳制（与 `view_auto_win.draw` 一致，否则点击/置顶与画面错位）
            const va = @import("view_auto_win.zig");
            var r = @import("ui.zig").Rect{ .x = app.auto_win.x, .y = app.auto_win.y, .w = va.W, .h = va.H };
            util.clampWindow(scr_w, scr_h, &r.x, &r.y, &r.w, &r.h, va.min_w, va.min_h);
            break :blk r;
        },
        .vst_auto => blk: {
            const vv = @import("view_vst_auto.zig");
            var r = @import("ui.zig").Rect{ .x = app.vst_auto.x, .y = app.vst_auto.y, .w = vv.W, .h = vv.heightFor(app) };
            util.clampWindow(scr_w, scr_h, &r.x, &r.y, &r.w, &r.h, vv.min_w, vv.min_h);
            break :blk r;
        },
    };
}

/// 按 `z` **升序**原地排序（插入排序；元素 ≤ 10，**稳定** → 同 z 保持列表顺序）
fn sortWinEntries(items: []WinEntry) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const key = items[i];
        var j: usize = i;
        while (j > 0 and items[j - 1].zp.* > key.zp.*) : (j -= 1) items[j] = items[j - 1];
        items[j] = key;
    }
}

/// 某浮动窗口此刻是否显示 + 它的 z（`null` = 没显示）。
/// 与 `winRectOf` 共用同一张窗口表（拖放落点判定 / 遮挡判断用）。
fn winOpenZ(app: *App, kind: app_mod.WinKind) ?i32 {
    return switch (kind) {
        .rack => if (app.rack.open) app.rack.z else null,
        .synth => if (app.synth_win.open) app.synth_win.z else null,
        .mixer => if (app.mixer_win.open) app.mixer_win.z else null,
        .effect => if (app.mixer_win.panel != null) app.effect_win.z else null,
        .help => if (app.help_win.open) app.help_win.z else null,
        .settings => if (app.settings_win.open) app.settings_win.z else null,
        .plugin_mgr => if (app.plugin_mgr.open) app.plugin_mgr.z else null,
        .auto => if (app.auto_win.open) app.auto_win.z else null,
        .vst_auto => if (app.vst_auto.open) app.vst_auto.z else null,
        .tap => if (app.tap_win.open) app.tap_win.z else null,
        .media => if (app.media_win.open) app.media_win.z else null,
        .wave => if (app.wave_win.open) app.wave_win.z else null,
    };
}

/// 该点上**最靠前的浮动窗口**是不是 `kind`（**拖放落点判定**用）。
///
/// 为什么要判最靠前：窗口是浮动的，鼓组编辑器经常盖在播放列表上——拖进去应该算
/// “给鼓垫加采样”；反过来如果它被别的窗口压着（看不见），就不能默默吃掉拖放
/// （用户看到的是上层窗口，“拖到看不见的窗口上没反应”比“没命中”更难理解）。
/// 波形窗固定盖在所有浮动窗之上（不进 z 序）→ 光标在它里面时也不算。
fn winIsTopAt(app: *App, kind: app_mod.WinKind, px: i32, py: i32, scr_w: i32, scr_h: i32) bool {
    const my_z = winOpenZ(app, kind) orelse return false;
    const me = winRectOf(app, kind, scr_w, scr_h);
    if (!util.inRect(px, py, me.x, me.y, me.w, me.h)) return false;
    for ([_]app_mod.WinKind{ .rack, .synth, .mixer, .effect, .help, .settings, .plugin_mgr, .auto, .vst_auto, .tap, .media, .wave }) |k| {
        if (k == kind) continue;
        const z = winOpenZ(app, k) orelse continue;
        if (z < my_z) continue; // 在下面：不可能挡住
        const r = winRectOf(app, k, scr_w, scr_h);
        if (util.inRect(px, py, r.x, r.y, r.w, r.h)) return false;
    }
    return true;
}

/// **点击置顶**：一次点击只提升**光标下最上层**的那一个窗口（`items` 需按 z 升序）。
///
/// 以前是各窗口在自己的 draw 里判 `inRect(鼠标) && mouse_pressed` 就置顶 →
/// 一次点击会给“光标下的**所有**窗口”依次发号（按 z 升序），而**不在光标下**的窗口
/// （包括原先最前面那个）不会提升 → 被提升过的整体压下去。实测表现：
/// “点一个窗口，它后方的窗口跑到第二层，原来最前面的掉到最底”。
/// 现在只提升最上层那个 → 其余窗口的相对层次**完全不变**（标准桌面行为）。
///
/// 波形窗固定盖在所有浮动窗之上（不进 z 序）→ 光标在它里面时归它。
/// 模态期间（确认框 / 导出）不动作（返回 null）——同 `bringToFront` 的守卫。
fn raiseTopmostUnderCursor(app: *App, items: []const WinEntry, mouse_x: i32, mouse_y: i32, scr_w: i32, scr_h: i32) ?*i32 {
    if (app.modal != null or app.export_wav != null or app.export_options_win.open) return null;
    var hit: ?*i32 = null;
    for (items) |win| { // 升序遍历 → 最后一个命中 = 最上层
        const r = winRectOf(app, win.draw, scr_w, scr_h);
        if (util.inRect(mouse_x, mouse_y, r.x, r.y, r.w, r.h)) hit = win.zp;
    }
    if (hit) |zp| app.bringToFront(zp);
    return hit;
}

/// 置顶浮层的层优先级：目前**没有窗口在用它**（波形窗与媒体面板都已进 `wins` z 序）。
/// 保留一条说明：若将来真要“永远在最上面”，`declare` 与 `beginLayerNoClip` 必须同 prio。
/// （单测不需要它——纯常量加法没有可回归的东西）
fn drawApp(ui: *Ui, app: *App, w: i32, h: i32, frame_ns: i64) void {
    app.layout.initIfNeeded(w);

    // **手动接管结束**：鼠标松开 → 拖动结束，自动化重新接管（见 `App.beginAutoDrag`）
    if (!ui.mouse_down) app.clearAutoDrag();

    // ── 层声明（帧首）──
    // 立即式 UI 里“绘制顺序 = 事件处理顺序”；层系统把“谁接收鼠标”
    // 从手写组合逻辑变成**声明式**：各层声明矩形，beginLayer 自动判定是否被上层屏蔽。
    //
    // **浮动窗口按 z 排序**（点谁谁置顶）：每个窗口持有自己的 z，
    // 按 z 升序声明层 + 绘制（后声明/后绘制 = 在上）。
    // 注：早期版本给窗口写死 prio（合成器/调音台都是 2）——而 `ui.declare`
    // 对**同 prio 是覆盖**，后声明的把先声明的层顶掉 → 被顶那层点击穿透（实测 bug）。
    const rack_open = app.rack.open;
    const synth_open = app.synth_win.open;
    const mixer_open = app.mixer_win.open; // 效果器面板（依赖调音台的 panel 选择；通道/槽位有效才显示）
    const effect_open = app.mixer_win.panel != null;
    // 频谱目标（EQ 背景 = **该效果器的输入信号**）：每帧发布（关窗 → -1：
    // 音频线程停止捕获，省 CPU）。见 audio.captureSpectrum。
    // 注：只有 **EQ** 面板画频谱背景——其它效果器面板不发目标（不白算 FFT）
    if (app.mixer_win.panel) |p| {
        const is_eq = p.ch < app.mixer_channels_state.items.len and
            p.slot < app.mixer_channels_state.items[p.ch].effects.items.len and
            app.mixer_channels_state.items[p.ch].effects.items[p.slot].kind == .eq;
        if (is_eq) {
            const ch_cap = @max(1, app.params.channels_cap);
            app.params.spec_target_ch.store(@intCast(@min(p.ch, ch_cap - 1)), .monotonic);
            app.params.spec_target_slot.store(@intCast(@min(p.slot, @as(i32, @intCast(app.params.slots_cap)) - 1)), .monotonic);
        } else {
            app.params.spec_target_ch.store(-1, .monotonic);
        }
    } else {
        app.params.spec_target_ch.store(-1, .monotonic);
    }
    // 机架的下拉/右键菜单、文件菜单 = 模态层（全屏屏蔽）。
    // 注：钢琴卷帘的两个标题栏选单**不在此列**——它们保持轻量语义，
    // 这样两个选单可以单击直接互切（进模态层会让选择器按钮自身被屏蔽）。
    // **组合集中在 `App.menuIsOpen`**（漏项会导致点击穿透下层——
    // 实测 bug：文件→保存穿透点到左栏“操作历史”）。
    const menu_open = app.menuIsOpen();

    // 浮动窗口列表（按 z 升序 = 从下到上）；排序用插入排序（元素很少）
    var wins: [14]WinEntry = undefined;
    var nwin: usize = 0;
    if (rack_open) {
        wins[nwin] = .{ .zp = &app.rack.z, .draw = .rack };
        nwin += 1;
    }
    if (synth_open) {
        wins[nwin] = .{ .zp = &app.synth_win.z, .draw = .synth };
        nwin += 1;
    }
    if (mixer_open) {
        wins[nwin] = .{ .zp = &app.mixer_win.z, .draw = .mixer };
        nwin += 1;
    }
    if (effect_open) {
        wins[nwin] = .{ .zp = &app.effect_win.z, .draw = .effect };
        nwin += 1;
    }
    if (app.help_win.open) {
        wins[nwin] = .{ .zp = &app.help_win.z, .draw = .help };
        nwin += 1;
    }
    if (app.settings_win.open) {
        wins[nwin] = .{ .zp = &app.settings_win.z, .draw = .settings };
        nwin += 1;
    }
    if (app.plugin_mgr.open) {
        wins[nwin] = .{ .zp = &app.plugin_mgr.z, .draw = .plugin_mgr };
        nwin += 1;
    }
    if (app.auto_win.open) {
        wins[nwin] = .{ .zp = &app.auto_win.z, .draw = .auto };
        nwin += 1;
    }
    if (app.vst_auto.open) {
        wins[nwin] = .{ .zp = &app.vst_auto.z, .draw = .vst_auto };
        nwin += 1;
    }
    if (app.tap_win.open) {
        wins[nwin] = .{ .zp = &app.tap_win.z, .draw = .tap };
        nwin += 1;
    }
    // 媒体重定位面板：和其他窗口同一套 z 序（点谁谁置顶，不再永远盖在最上面）
    if (app.media_win.open) {
        wins[nwin] = .{ .zp = &app.media_win.z, .draw = .media };
        nwin += 1;
    }
    // 波形窗：同样进 z 序（以前固定置顶，用户实测“盖住其他窗口”不可接受）
    if (app.wave_win.open) {
        wins[nwin] = .{ .zp = &app.wave_win.z, .draw = .wave };
        nwin += 1;
    }
    sortWinEntries(wins[0..nwin]);

    // ── 点击置顶：一次点击只提升光标下最上层的那个窗口（见 raiseTopmostUnderCursor）──
    if (ui.mouse_pressed and !menu_open) {
        if (raiseTopmostUnderCursor(app, wins[0..nwin], ui.mouse_x, ui.mouse_y, w, h) != null) {
            sortWinEntries(wins[0..nwin]); // 提升后立即重排：本帧的层/绘制就用新序（不闪一帧）
        }
    }

    ui.resetLayers();
    _ = ui.declare(.{ .prio = 0, .rect = .{ .x = 0, .y = 0, .w = w, .h = h } }); // 主界面
    // 模态确认框（最高优先级，全屏屏蔽）：存在时所有低层不响应鼠标
    if (app.modal != null) {
        _ = ui.declare(.{ .prio = 1000, .rect = .{ .x = 0, .y = 0, .w = w, .h = h }, .modal = true });
    }
    // 导出进度窗（模态：导出期间屏蔽一切；与确认框同优先级——两者不会同时出现）
    if (app.export_wav != null) {
        _ = ui.declare(.{ .prio = 1000, .rect = .{ .x = 0, .y = 0, .w = w, .h = h }, .modal = true });
    }
    // 导出格式面板与导出进度窗同为全屏模态（两者由流程保证不会重叠）。
    if (app.export_options_win.open) {
        _ = ui.declare(.{ .prio = 1000, .rect = .{ .x = 0, .y = 0, .w = w, .h = h }, .modal = true });
    }
    // 浮动窗口：prio = 窗口 z（+1 避开主界面 0）；按 z 升序声明（同层上覆盖下）
    // 注：prio 用 1 + idx（idx = 排序后的位次）而非窗口 z 值——declare 对
    // 同 prio 是覆盖且要求 prio 互不相同；位次天然互异且与排序一致。
    for (wins[0..nwin], 0..) |win, wi| {
        _ = ui.declare(.{ .prio = 1 + @as(i32, @intCast(wi)), .rect = winRectOf(app, win.draw, w, h) });
    }
    if (menu_open) {
        // 任何菜单展开 = 最上模态层（全屏屏蔽）
        _ = ui.declare(.{ .prio = 900, .rect = .{ .x = 0, .y = 0, .w = w, .h = h }, .modal = true });
    }
    // 波形窗已改成普通浮窗（进 `wins`），这里不再需要单独 declare。
    // 主界面（prio 0）
    _ = ui.beginLayer(0);

    drawToolbar(ui, app, w);

    // 三栏区域（工具栏与状态栏之间）
    const body_y = util.toolbar_h;
    const body_h = h - util.toolbar_h - util.status_h;
    if (body_h <= 0) return;

    // 限制左右栏宽度（保证最小宽度）
    const total = w;
    app.layout.left_w = std.math.clamp(app.layout.left_w, util.min_pane_w, @max(util.min_pane_w, total - app.layout.mid_w - util.min_pane_w - util.splitter_w * 2));
    app.layout.mid_w = std.math.clamp(app.layout.mid_w, util.min_pane_w, @max(util.min_pane_w, total - app.layout.left_w - util.min_pane_w - util.splitter_w * 2));

    // ── **分隔条先处理**（顺序很重要）：认领按下 + `input_blocked` 屏蔽本帧其它控件，
    //    然后再画/处理面板内容。否则面板先跑 → 同一次按下会被“历史/样式条目”吃掉（实测）。
    //    分割条与面板矩形不重叠，所以先画线、后画面板不影响观感。
    _ = ui.splitterV(1, &app.layout.left_w, app.layout.left_w, body_y, body_h, util.splitter_w, util.min_pane_w, @max(util.min_pane_w, total - app.layout.mid_w - util.min_pane_w - util.splitter_w * 2));
    app.layout.left_w = std.math.clamp(app.layout.left_w, util.min_pane_w, @max(util.min_pane_w, total - app.layout.mid_w - util.min_pane_w - util.splitter_w * 2));
    const mid_x = app.layout.left_w + util.splitter_w;
    const sp2_x = mid_x + app.layout.mid_w;
    _ = ui.splitterV(2, &app.layout.mid_w, sp2_x, body_y, body_h, util.splitter_w, util.min_pane_w, @max(util.min_pane_w, total - app.layout.left_w - util.min_pane_w - util.splitter_w * 2));
    app.layout.mid_w = std.math.clamp(app.layout.mid_w, util.min_pane_w, @max(util.min_pane_w, total - app.layout.left_w - util.min_pane_w - util.splitter_w * 2));

    // 左栏：操作历史
    view_panels.drawHistory(ui, app, 0, body_y, app.layout.left_w, body_h);
    // 中栏：样式
    view_panels.drawPatterns(ui, app, mid_x, body_y, app.layout.mid_w, body_h);

    // 右栏：播放列表 / 钢琴卷帘（互斥；用更新后的宽度）
    const right_x2 = app.layout.left_w + util.splitter_w + app.layout.mid_w + util.splitter_w;
    const right_w2 = @max(util.min_pane_w, w - right_x2);
    if (app.piano.pattern != null) {
        view_pianoroll.draw(ui, app, right_x2, body_y, right_w2, body_h);
    } else {
        view_playlist.draw(ui, app, right_x2, body_y, right_w2, body_h);
    }
    // 面板矩形写回（拖入文件的区域命中用；与上面绘制同一套坐标）
    app.layout.body_y = body_y;
    app.layout.body_h = body_h;
    app.layout.patterns_x = mid_x;
    app.layout.patterns_w = app.layout.mid_w;
    app.layout.playlist_x = right_x2;
    app.layout.playlist_w = right_w2;
    {}

    // 状态栏
    view_panels.drawStatusBar(ui, app, w, h);
    ui.endLayer(); // 主界面层结束（浮动窗口之前）

    // 浮动窗口：按 z 升序绘制（后画 = 在上；与层声明同一顺序）
    var media_act: ?view_missing.Action = null;
    for (wins[0..nwin], 0..) |win, wi| {
        _ = ui.beginLayerNoClip(1 + @as(i32, @intCast(wi)));
        switch (win.draw) {
            .rack => _ = view_rack.draw(ui, app, w, h, menu_open),
            .synth => _ = view_synth.draw(ui, app, w, h),
            .mixer => _ = view_mixer.draw(ui, app, w, h),
            .effect => _ = view_effect.draw(ui, app, w, h),
            .help => _ = view_help.draw(ui, app, w, h),
            .settings => _ = view_settings.draw(ui, app, w, h),
            .plugin_mgr => _ = view_plugins.draw(ui, app, w, h),
            .auto => view_auto_win.draw(ui, app),
            .vst_auto => view_vst_auto.draw(ui, app),
            .tap => _ = view_tap.draw(ui, app, w, h, frame_ns),
            .media => media_act = view_missing.draw(ui, app, w, h),
            .wave => _ = view_wave.draw(ui, app, w, h),
        }
        ui.endLayer();
    }
    // 媒体面板的动作（文件/目录对话框要主循环才能弹）
    if (media_act) |a| switch (a) {
        .close => {
            app.stopMediaScan();
            app.media_win.open = false;
        },
        .scan => app.requestMediaScan(),
        .stop_scan => app.stopMediaScan(),
        .pick => |row| app.requestMediaPick(row),
        .apply => {
            const n = app.applyMediaRelocate();
            if (n > 0) app.setToastWith("已重新定位 {d} 处引用", .{n});
        },
    };

    // 记录本帧浮动窗口的绘制顺序与最终矩形（插件子窗口区域裁切用；与绘制严格同序）。
    // 注：在绘制之后读取——各窗口的 x/y/w/h 已 clamp/更新为最终值。
    app.win_draw_n = 0;
    for (wins[0..nwin]) |win| {
        if (app.win_draw_n >= app.win_draw_info.len) break;
        const r2 = winRectOf(app, win.draw, w, h);
        app.win_draw_info[app.win_draw_n] = .{ .kind = win.draw, .x = r2.x, .y = r2.y, .w = r2.w, .h = r2.h };
        app.win_draw_n += 1;
    }
}

/// **BPM 右键菜单**（输入值… / 自动化…）——必须由主循环在**所有视图/窗口之后**调用，
/// 否则会被播放列表/钢琴窗/拍号控件盖住（实测）。走共享 `util.menuPanel`。
pub fn drawBpmCtxMenu(ui: *Ui, app: *App) void {
    // 动态标签：**勾选标记自绘**（`✔` 字形在多数字体里缺失 → 乱码）。
    // **只有节拍器这一行**在勾上时前面留空位画勾（三个空格 ≈ 10.8 px），其它行不留空位。
    var items_buf: [4][]const u8 = undefined;
    var n: usize = 0;
    const input_i = n;
    items_buf[n] = "输入值…";
    n += 1;
    const tap_i = n;
    items_buf[n] = "敲击测速…";
    n += 1;
    const metro_i = n;
    // 勾选槽 = **三个半角空格**（实测本字体空格 3.59 px @scale1 → 10.76 px，刚好容下 10px 的对勾）
    items_buf[n] = if (app.metronome_on) "   节拍器" else "节拍器";
    n += 1;
    items_buf[n] = "自动化…";
    n += 1;
    const items: []const []const u8 = items_buf[0..n];
    const mw: i32 = 124;
    var mx = app.panels.ctx_bpm_x; // 固定位置（打开时快照，不跟鼠标跑）
    var my = app.panels.ctx_bpm_y;
    var open = app.panels.ctx_bpm;
    const bounds: @import("ui.zig").Rect = .{ .x = 0, .y = 0, .w = ui.renderer.logicalWidth(), .h = ui.renderer.logicalHeight() };
    const hit = util.menuPanel(ui, &mx, &my, &open, false, .{ .cursor = {} }, bounds, items, mw, null);
    // **自绘勾选**（菜单还开着时画在“节拍器”行的左侧勾选槽里）
    if (open and app.metronome_on) {
        const iy = my + 2 + @as(i32, @intCast(metro_i)) * util.menu_item_h;
        util.drawCheckMark(ui, mx + 5, iy + @divTrunc(util.menu_item_h - 10, 2), 10, ui.theme.accent);
    }
    if (hit) |ii| {
        // 按**下标**分派（index 稳定；列表长度只随“锁定中”变化，而那项的下标已存好）
        if (ii == input_i) {
            app.beginInputBpm(mx + 4, my + 6);
        } else if (ii == tap_i) {
            app.tap_win.open = true;
            app.bringToFront(&app.tap_win.z);
        } else if (ii == metro_i) {
            app.metronome_on = !app.metronome_on;
            app.settings_dirty = true;
            app.setToast(if (app.metronome_on) "节拍器开" else "节拍器关");
        } else {
            app.openAutoWin(.{ .kind = .tempo });
        }
        app.panels.ctx_bpm = false;
    } else if (!open) {
        // 点菜单外 → 关闭（`menuPanel` 已判定）
        app.panels.ctx_bpm = false;
    }
}

fn drawToolbar(ui: *Ui, app: *App, w: i32) void {
    ui.renderer.fillRect(0, 0, w, util.toolbar_h, ui.theme.toolbar);
    ui.renderer.hline(0, util.toolbar_h - 1, w, ui.theme.panel_border);

    var x: i32 = 8;
    const by: i32 = if (@import("builtin").abi.isAndroid()) 4 else 7;
    const bh: i32 = if (@import("builtin").abi.isAndroid()) 32 else 26;
    // ── 右侧固定区（音量推子 + 标签）──
    // 工具栏是一整行，窄画布上中途的 BPM/拍号/时间会一路往右挤，
    // 最后被右对齐的音量推子压住（右上角"糊成一团"就是这么来的）。
    // 先把右边这块宽度**扣出来**，左边放不下就不再画。
    const vol_w: i32 = if (@import("builtin").abi.isAndroid()) 120 else 120;
    const vol_h: i32 = if (@import("builtin").abi.isAndroid()) 30 else 20;
    const reserve_r: i32 = vol_w + 44 + 20;
    // “文件”按钮位置（菜单展开时用于判断点击是否在按钮上）
    var file_menu_x: i32 = 8;
    var file_menu_w: i32 = 140;

    // 菜单：“文件”带下拉（打开/保存/另存为）；“乐器”开关通道机架
    // 注：下拉项的**动作**由 main 循环处理（需要 window/io）；本函数只置状态
    // 帧首：清“刚打开”标记（文件菜单；与机架下拉同一模式——必须逐帧做，
    // 否则“点按钮关闭”失效，且用 `ui.button` 的点击会被模态层屏蔽）
    util.menuFrameBegin(&app.file_menu_just_opened);
    util.menuFrameBegin(&app.help_menu_just_opened);
    const menus = [_][]const u8{ "文件", "选项", "乐器", "混音台" };
    // 工具栏顺序（用户拍板）：文件 选项 帮助 插件 乐器 混音台——
    // 菜单数组维持原下标（`i` 参与动作分派），按**绘制序列**遍历：
    // 255 = 帮助（**带下拉：快捷键 / 关于**）、254 = 插件按钮（插在菜单之间的非菜单项）
    // macOS：前四项迁至系统菜单栏（文件 / 设置… / 帮助 / 工具→所有插件），
    // 顶栏只保留「乐器」「混音台」，后续控件随 x 自然左移填补空位。
    const seq: []const usize = if (comptime builtin.os.tag == .macos)
        &.{ 2, 3 }
    else
        &.{ 0, 1, 255, 254, 2, 3 };
    for (seq) |si| {
        if (si == 255) {
            // “帮助 ▾”下拉菜单（快捷键 / 关于）——与“文件”同一套展开/关闭逻辑
            const hw2: i32 = @as(i32, @intFromFloat(ui.font.measure("帮助"))) + 16;
            const active = app.help_menu_open or app.help_win.open;
            if (active) {
                if (ui.buttonEx(110, "帮助", x, by, hw2, bh, true)) {
                    app.help_menu_open = false;
                    app.help_win.open = false; // 再点按钮 = 全收起（菜单 + 窗口）
                }
            } else if (ui.button(110, "帮助", x, by, hw2, bh)) {
                app.help_menu_open = true;
                app.help_menu_just_opened = true; // 同文件菜单：打开那一下不立即关
            }
            app.help_menu_x = x;
            app.help_menu_w = @max(hw2 + 76, 132);
            x += hw2 + 2;
            continue;
        }
        if (si == 254) {
            // “插件”按钮（插件管理窗口；单击切换可见性，同“帮助”）
            const pw2: i32 = @as(i32, @intFromFloat(ui.font.measure("插件"))) + 16;
            if (app.plugin_mgr.open) {
                if (ui.buttonEx(111, "插件", x, by, pw2, bh, true)) app.plugin_mgr.open = false;
            } else if (ui.button(111, "插件", x, by, pw2, bh)) {
                app.plugin_mgr.open = true;
                app.bringToFront(&app.plugin_mgr.z); // 刚打开：置顶
            }
            x += pw2 + 2;
            continue;
        }
        const i: usize = si;
        const m = menus[i];
        const mw: i32 = @as(i32, @intFromFloat(ui.font.measure(m))) + 16;
        const active = (i == 2 and app.rack.open) or (i == 0 and app.file_menu_open) or (i == 3 and app.mixer_win.open) or (i == 1 and app.settings_win.open);
        if (active) {
            if (ui.buttonEx(100 + @as(u64, i), m, x, by, mw, bh, true)) {
                if (i == 2) {
                    app.rack.open = false;
                } else if (i == 0) {
                    app.file_menu_open = false;
                } else if (i == 3) {
                    app.mixer_win.open = false;
                } else if (i == 1) {
                    app.settings_win.open = false;
                }
            }
        } else if (ui.button(100 + @as(u64, i), m, x, by, mw, bh)) {
            if (i == 2) {
                app.rack.open = true;
                app.bringToFront(&app.rack.z); // 刚打开：置顶（否则可能被别的窗口盖住）
            } else if (i == 1) {
                app.settings_win.open = true;
                // 打开设置页时重新枚举播放设备：运行中新插/拔的设备立刻反映到列表
                app.engine.refreshPlaybackDevices();
                // 同时重新探测各音频后端可用性（JACK/Pulse 服务可能运行中变化）
                app.engine.refreshBackendAvailability();
                app.bringToFront(&app.settings_win.z);
            } else if (i == 0) {
                app.file_menu_open = !app.file_menu_open;
                // 刚打开：供 drawFileMenu 区分“打开那一下”（不立即关）
                if (app.file_menu_open) app.file_menu_just_opened = true;
            } else if (i == 3) {
                app.mixer_win.open = !app.mixer_win.open;
                // 刚打开：置顶（同上；关闭时不动 z）
                if (app.mixer_win.open) app.bringToFront(&app.mixer_win.z);
            }
        }
        if (i == 0) {
            file_menu_x = x;
            file_menu_w = @max(mw + 70, 140);
        }
        x += mw + 2;
    }
    app.file_menu_x = file_menu_x;
    app.file_menu_w = file_menu_w;

    // 视图切换：播放列表 / 钢琴卷帘（两段式，像 SONG/PAT）
    {
        const piano_open = app.piano.pattern != null;
        if (ui.toggle2(160, "播放列表", "钢琴卷帘", !piano_open, x, by, 150, bh)) {
            if (piano_open) {
                // → 播放列表（同时释音，防卡音）
                app.closePiano();
                if (ui.active_id == 6000) ui.active_id = 0;
            } else {
                // → 钢琴卷帘（编辑当前选中的样式）
                app.openPiano(app.sel.pattern);
            }
        }
        x += 158;
        // 安卓：**音序器**入口放顶端（底部那条标签栏已删——和这里的视图切换重复了）
        if (comptime @import("builtin").abi.isAndroid()) {
            if (ui.buttonEx(161, "音序器", x, by, 76, bh, app.step_seq_open)) {
                app.step_seq_open = !app.step_seq_open;
            }
            x += 80;
        }
    }

    // 分隔
    x += 6;
    ui.renderer.vline(x, 6, util.toolbar_h - 12, ui.theme.panel_border);
    x += 10;

    // SONG / PAT 切换（播放全曲 or 当前样式）——**保位切换**（与状态栏按钮同一
    // 路径 `switchSongModePreserving`：按锚片段映射换算、原地换坐标；
    // 旧版直接翻模式 → 跳到另一模式“冻结的旧位置”（实测“两个模式各自记位置”））
    if (ui.toggle2(150, "SONG", "PAT", app.sel.song_mode, x, by, 92, bh)) {
        app.switchSongModePreserving();
    }
    x += 100;

    // 分隔
    ui.renderer.vline(x - 6, 6, util.toolbar_h - 12, ui.theme.panel_border);

    // 传输控制（图标**自绘**：中文字体常缺几何符号字形（▶ U+25B6 等），
    // 缺字时退回 .notdef 方块——实测“播放按钮变竖长方形”；
    // 像素级画形状则任何字体下外观一致）
    // 「跟随播放游标」开关（播放按钮**左侧**、同尺寸 36×26）：开 = 播放中视角
    // 平滑滑到游标（动画过渡，不跳切）；中键平移/拖滚动条/滚轮等**主动操作优先**，
    // 停手且仍在播放 → 继续跟上（实现见 `view_playlist` 尾部跟随块）
    if (ui.iconButton(199, .follow, x, by, 36, bh, app.playlist.follow_playhead, ui.theme.accent)) {
        app.playlist.follow_playhead = !app.playlist.follow_playhead;
    }
    x += 40;
    if (ui.iconButton(200, if (app.playing) .pause else .play, x, by, 36, bh, app.playing, ui.theme.accent)) {
        app.togglePlayback();
    }
    x += 40;
    if (ui.iconButton(201, .stop, x, by, 36, bh, false, ui.theme.accent)) {
        // 停止：停声 + 作废调度事件 + 游标归位到第一小节
        app.stopPlayback();
        if (app.sel.song_mode) {
            app.playback.song_step = 0;
        } else {
            app.playback.piano_step = 0;
        }
        app.playback.start_step = 0;
        app.params.start_step.store(0, .monotonic);
    }
    x += 40;
    // 录制总开关：只切换全局录音开关；通道是否需要参与由各通道 [R] 决定——
    // 播放中直接起录（从此刻的播放头开始），没有打开的通道/设备打不开才拒绝。
    if (ui.iconButton(202, .record, x, by, 36, bh, app.record_armed, ui.theme.record)) {
        // 关掉 = **停录但继续播放**（手动收工不该打断演奏）；
        // 开：**播放中直接起录**（从此刻的播放头开始），没有打开的通道/设备打不开才拒绝。
        if (app.record_armed) {
            app.record_armed = false;
            _ = app.recordOnTransportBreak();
        } else if (app.armedRecordChannelCount() == 0) {
            app.setToast("没有通道打开录音开关（先在混音台选「输入源」并点亮 [R]）");
        } else if (app.recordReadyChannelCount() == 0) {
            app.setToast("没有可用的录音通道（先选输入源并确认设备可用）");
        } else {
            app.record_armed = true;
            // 播放中点亮 → **立刻开录**（起点 = 当前播放头；不必先停再放）
            if (app.playing) app.recordOnTransportStart();
        }
    }
    x += 46;

    // 中间这组（BPM / 拍号 / 时间）只在**还有空间**时画：窄屏放不下就整体让位，
    // 绝不叠到右侧音量推子上。
    const mid_room = w - reserve_r - x;
    const compact_mid = mid_room < 200; // 空间紧：只留 BPM 数字，拍号/时间让位
    // BPM（按住上下拖：上滑增加 / 下滑减小；拖动时光标隐藏并冻结）
    // 灵敏度：8px/单位（再降一半——拖 8px 变 1 BPM）
    // 高度/位置与前面的菜单、SONG/PAT、传输按钮**同排对齐**（by/bh）
    if (!compact_mid) {
        ui.labelCentered("BPM", x, by, bh, ui.theme.text_dim);
        x += @as(i32, @intFromFloat(ui.font.measure("BPM"))) + 8;
    }
    {
        // 显示口径：跟随中 = 曲线值 + 绿字（touch：拖动期间临时接管 → **橙字**）；
        // 无曲线 = 文档值 + 普通色。
        const tempo_auto = app.isAutoActive(.{ .kind = .tempo });
        // **拖动期间以文档值为基准**（它逐帧被 `setDocBpmManual` 写回 → 控件的
        // 单帧增量能跨帧累积）。曾以曲线值为基准：`shown` 每帧从 `app.bpm` 重取，
        // 增量式拖动每帧都被拉回“曲线值 + 单帧增量”——**推子完全推不动**（实测）。
        // 松手后显示回到曲线值（touch 语义：曲线拥有显示），toast 讲明写去了哪里。
        const bpm_dragging = ui.active_id == 350;
        var shown: f32 = if (tempo_auto and !bpm_dragging) app.bpm else app.bpm_doc;
        const shown_before = shown;
        // **与以前同样的手感**：拖 8px = 1 BPM，且**只改整数位**
        // （小数由右键「输入值…」键入，如 `120.555`；推到边界时小数清零）
        // 数字在被曲线驱动时**变绿**（与其它控件的 auto_active 绿同语义）。
        // 拖动中且被曲线驱动 → 橙（“现在听你的”）；否则跟曲线 = 绿。
        const num_color: ?r_mod.Color = if (tempo_auto) ui.theme.auto_active else if (app.isAutoTakeover(.{ .kind = .tempo })) ui.theme.auto_takeover else null;
        // **touch：拖 BPM 期间临时接管**（与推子/旋钮同一套 `auto_drag_target` 机制）——
        // 否则曲线每帧把 `bpm` 写回曲线值 → 拖动只有数字在动、声音不跟（用户实测的“老问题”）。
        // 松手后 main 帧首的 `clearAutoDrag` 把它交还给曲线。
        if (bpm_dragging) app.beginAutoDrag(.{ .kind = .tempo });
        const edited = ui.dragNumberBpm(350, x, by, 56, bh, &shown, model.bpm_min, model.bpm_max, Ui.drag_px_per_unit, num_color, null);
        if (edited and shown != shown_before) {
            app.setDocBpmManual(shown); // 拖动中立即生效；松手回曲线，文档值 = 恢复值
            app.history_pending = "调整 BPM"; // 松手时 coalesce 提交
        }
        // **右键 → 菜单（输入值… / 自动化…）**——不再直接开自动化窗口。
        // 菜单本体由主循环收尾处的 `drawBpmCtxMenu` 统一绘制/命中（在所有视图之后，
        // 不会被播放列表/钢琴窗盖住；这里只置状态）。
        if (util.hitUI(ui, x, by, 56, bh) and ui.mouse_right_pressed) {
            app.panels.ctx_bpm = true;
            app.panels.ctx_bpm_x = ui.mouse_x;
            app.panels.ctx_bpm_y = ui.mouse_y;
        }
        x += 62;
    }

    // 拍号（分子/分母都可推；分母为 2 的幂：指数式推子——拖 1 单位 = 翻倍）
    // 灵敏度：分子 12px/单位（范围 1..32）、分母 12px/档（指数 0..4）
    if (!compact_mid) {
        const num_w: i32 = 30;
        const den_w: i32 = 30;
        const changed_num = ui.dragNumber(351, x, by, num_w, bh, &app.time_num, 1, 32, 12);
        ui.labelCentered("/", x + num_w + 5, by, bh, ui.theme.text_dim);
        // 指数模式：拖动值 = log2(分母)（1..4 → 2/4/8/16）；不会因吸附写回而振荡
        const changed_den = ui.dragNumberEx(352, x + num_w + 15, by, den_w, bh, &app.time_den, 0, 4, 12, 1, null);
        if (changed_num or changed_den) {
            app.steps_per_bar = model.stepsPerBarFor(app.time_num, app.time_den);
            app.history_pending = "调整拍号"; // 松手时 coalesce 提交
            // 拍号变更 → 内容解释变了：播放中重置调度与传输
            if (app.playing) app.jumpPlaybackCursor(app.playback.cursorStep(app.sel.song_mode));
        }
        x += num_w + den_w + 24;
    }

    // 时间显示（桌面：占位读数；安卓不画——和音量推子抢位置毫无价值）
    if (!compact_mid and !@import("builtin").abi.isAndroid()) ui.labelCentered("00:00:00", x, by, bh, ui.theme.text_dim);

    // 右侧：主音量推子（触屏加高到 30：20 高的细条手指点不准）
    const vol_x = w - vol_w - 16;
    const vol_y = by + @divTrunc(bh - vol_h, 2);
    ui.labelCentered("音量", vol_x - 44, by, bh, ui.theme.text_dim);
    if (ui.slider(300, &app.volume, vol_x, vol_y, vol_w, vol_h)) {
        app.params.volume.store(app.volume, .monotonic);
    }
    // **导出期间不得用 UI 的 app.playing 覆盖**（导出用 params.playing 单独驱动离线渲染；
    // 旧实现每帧把 false 写回去 → 导出只剩开头几声，实测 bug）
    if (app.export_wav == null) app.params.playing.store(app.playing, .monotonic);
}

// ── 保存 / 加载 ──

/// 绘制并处理“文件”下拉菜单（在 UI 之后调用 = 视觉最上层）。
/// 用**直接坐标**判定命中（不受 UI 层屏蔽影响）。
/// 绘制并处理“文件”下拉菜单（在 `endFrame` **之前**调用：需要未清的 mouse_pressed）。
/// 命中项只登记 `pending_file_action`（真正的对话框在帧末执行——见主循环）。
fn drawFileMenu(ui: *Ui, app: *App) void {
    const items = [_]struct { label: []const u8, shortcut: []const u8 }{
        .{ .label = "新建（空）", .shortcut = "" },
        .{ .label = "打开...", .shortcut = "Ctrl+O" },
        .{ .label = "保存", .shortcut = "Ctrl+S" },
        .{ .label = "另存为...", .shortcut = "Ctrl+Shift+S" },
        .{ .label = "导入 MIDI...", .shortcut = "" },
        .{ .label = "导出 MIDI...", .shortcut = "" },
        .{ .label = "导出音频...", .shortcut = "" },
    };
    const item_h: i32 = 22;
    const menu_x = app.file_menu_x;
    const menu_w = app.file_menu_w;
    const menu_y = util.toolbar_h;
    const menu_h: i32 = @intCast(items.len * @as(usize, @intCast(item_h)) + 4);

    ui.renderer.fillRect(menu_x, menu_y, menu_w, menu_h, ui.theme.panel);
    ui.renderer.strokeRect(menu_x, menu_y, menu_w, menu_h, ui.theme.accent);
    ui.noteOverlayRect(menu_x, menu_y, menu_w, menu_h); // 遮挡插件子窗口

    var activated: ?usize = null;
    for (items, 0..) |it, ii| {
        const iy = menu_y + 2 + @as(i32, @intCast(ii)) * item_h;
        const hovered = util.inRect(ui.mouse_x, ui.mouse_y, menu_x + 1, iy, menu_w - 2, item_h);
        if (hovered) {
            ui.renderer.fillRect(menu_x + 1, iy, menu_w - 2, item_h, ui.theme.item_hover);
            ui.cursor = .arrow;
        }
        ui.label(it.label, menu_x + 8, iy + 3, ui.theme.text);
        if (it.shortcut.len > 0) {
            const sw: i32 = @intFromFloat(ui.font.measure(it.shortcut));
            ui.label(it.shortcut, menu_x + menu_w - sw - 8, iy + 3, ui.theme.text_dim);
        }
        if (hovered and ui.mouse_pressed) activated = ii;
    }

    // 点击外部关闭：落在“文件”按钮上时——
    // - 若是**打开菜单的那一帧**（just_opened）：那是打开动作本身（按钮已 toggle），
    //   不关（否则“开了又关”）；
    // - 否则：菜单展开后按钮被模态层屏蔽（`ui.button` 收不到点击），
    //   必须由这里响应“再点按钮 = 关闭”——否则只能靠 Esc/点别处。
    if (ui.mouse_pressed and !util.inRect(ui.mouse_x, ui.mouse_y, menu_x, menu_y, menu_w, menu_h)) {
        const on_button = util.inRect(ui.mouse_x, ui.mouse_y, menu_x, 7, menu_w, 26);
        if (!on_button or !app.file_menu_just_opened) app.file_menu_open = false;
    }

    if (activated) |ai| {
        app.file_menu_open = false;
        app.pending_file_action = switch (ai) {
            0 => .new,
            1 => .open,
            2 => .save,
            3 => .save_as,
            4 => .import_midi,
            5 => .export_midi,
            6 => .export_wav,
            else => null,
        };
    }
}

/// 「帮助 ▾」下拉菜单（快捷键 / 关于）——结构与 `drawFileMenu` 完全一致：
/// 本函数只置状态（打开窗口），不弹对话框。
fn drawHelpMenu(ui: *Ui, app: *App) void {
    const items = [_]struct { label: []const u8, page: app_mod.HelpPage }{
        .{ .label = "快捷键", .page = .shortcuts },
        .{ .label = "关于", .page = .about },
    };
    const item_h: i32 = 22;
    const menu_x = app.help_menu_x;
    const menu_w = app.help_menu_w;
    const menu_y = util.toolbar_h;
    const menu_h: i32 = @intCast(items.len * @as(usize, @intCast(item_h)) + 4);

    ui.renderer.fillRect(menu_x, menu_y, menu_w, menu_h, ui.theme.panel);
    ui.renderer.strokeRect(menu_x, menu_y, menu_w, menu_h, ui.theme.accent);
    ui.noteOverlayRect(menu_x, menu_y, menu_w, menu_h); // 遮挡插件子窗口

    var activated: ?app_mod.HelpPage = null;
    for (items, 0..) |it, ii| {
        const iy = menu_y + 2 + @as(i32, @intCast(ii)) * item_h;
        const hovered = util.inRect(ui.mouse_x, ui.mouse_y, menu_x + 1, iy, menu_w - 2, item_h);
        if (hovered) {
            ui.renderer.fillRect(menu_x + 1, iy, menu_w - 2, item_h, ui.theme.item_hover);
            ui.cursor = .arrow;
        }
        // 当前页加个对勾提示（“这是你正在看的那一页”）
        const cur = app.help_win.open and app.help_win.page == it.page;
        if (cur) util.drawCheckMark(ui, menu_x + 6, iy + 6, 10, ui.theme.accent);
        ui.label(it.label, menu_x + 22, iy + 3, if (cur) ui.theme.accent else ui.theme.text);
        if (hovered and ui.mouse_pressed) activated = it.page;
    }

    // 点击外部关闭（同一套规则：打开菜单那一帧不关）
    if (ui.mouse_pressed and !util.inRect(ui.mouse_x, ui.mouse_y, menu_x, menu_y, menu_w, menu_h)) {
        const on_button = util.inRect(ui.mouse_x, ui.mouse_y, menu_x, 7, menu_w, 26);
        if (!on_button or !app.help_menu_just_opened) app.help_menu_open = false;
    }

    if (activated) |page| {
        app.help_menu_open = false;
        app.openHelp(page);
    }
}

/// 保存工程（**命令**，B 方案）：有路径且非“另存为” → 直接存；否则**登记对话框请求**。
/// 弹框期间主循环照常跑（界面不冻结、调度前瞻不断）。
/// - `force_dialog` = true（另存为）：总是弹对话框选路径；
/// - 用户在对话框中取消 → 不保存（不是错误）；成功后清脏标记并刷新标题。
fn saveProject(app: *App, win: *window.Window, io: std.Io, force_dialog: bool) void {
    _ = win;
    if (!force_dialog) {
        if (app.project_path) |p| {
            saveProjectToPath(app, io, p);
            return;
        }
    }
    const default_name = if (force_dialog)
        (if (app.project_path) |p| std.fs.path.basename(p) else persist.default_file_name)
    else
        persist.default_file_name;
    app.requestPick(.{
        .kind = .save,
        .use_ = .{ .project_save = .{ .force_dialog = force_dialog } },
        .title = "保存工程",
        .filter = filedialog.project_filter,
        .default_name = default_name,
    });
}

/// 保存工程到指定路径（对话框结果 / 快路径共用）
fn saveProjectToPath(app: *App, io: std.Io, path: []const u8) void {
    // 导出 → 序列化（**v5 二进制默认**）→ 写文件 → 释放
    // 基准目录 = 目标工程目录（音频相对路径按它导出）
    app.setBaseDirFromPath(path);
    const project = app.exportProject() catch |e| {
        app.setToastWith("保存失败：导出失败（{s}）", .{@errorName(e)});
        return;
    };
    defer app.freeProject(project);

    const bytes = persist.toBinary(app.allocator, project) catch |e| {
        app.setToastWith("保存失败：序列化失败（{s}）", .{@errorName(e)});
        return;
    };
    defer app.allocator.free(bytes);

    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes }) catch |e| {
        app.setToastWith("保存失败：写入失败（{s}）", .{@errorName(e)});
        return;
    };

    // 记住路径（首次保存 / 另存为后）——**安全设置**：
    // 普通保存时 path 正指向旧的 project_path，先 free 再读会 use-after-free
    app.setProjectPath(path);
    app.markSaved();
    clearAutosave(app);
    // **不要再用 `path`**：普通保存时它正指向 `project_path` 的旧内存，
    // `setProjectPath` 已把它 free 掉 → 在这里解引用就是 use-after-free（实测崩在 toast 格式化）。
    if (app.project_path) |saved| app.setToastWith("已保存：{s}", .{saved});
}

/// 弹对话框选文件并加载（替换当前工程）。取消/失败不影响当前工程。
/// **脏检查**：当前工程有未保存修改时，先弹自绘确认框（保存/不保存/取消），
/// 用户确认后才真正替换（避免无提示丢修改——实测漏洞）。
/// 打开工程（**命令**）：登记对话框请求；脏检查在拿到路径后做（见 `openProjectAtPath`）。
fn openProjectWithDialog(app: *App, win: *window.Window, io: std.Io) void {
    _ = win;
    _ = io;
    app.requestPick(.{
        .kind = .open,
        .use_ = .project_open,
        .title = "打开工程",
        .filter = filedialog.project_filter,
    });
}

/// 打开指定路径的工程（对话框结果）：脏 → 先走确认框；否则直接载入。
fn openProjectAtPath(app: *App, io: std.Io, path: []const u8) void {
    // 脏 → 先确认（确认框文案与退出场景共用）
    if (app.dirty) {
        app.setPendingOpen(path);
        app.dirty_flow = .confirming;
        app.dirty_intent = .open;
        app.modal = .dirty_confirm;
        app.modal_choice = null;
        return;
    }

    loadProjectFromPath(app, io, path);
}

/// 新建（空）工程（文件菜单入口）：**脏则先弹确认**（与“打开...”同一套流程，
/// 保存/丢弃/取消三态）——确认后由状态机直接执行 `newProject`。
fn newProjectWithConfirm(app: *App) void {
    if (app.dirty) {
        app.dirty_flow = .confirming;
        app.dirty_intent = .new;
        app.modal = .dirty_confirm;
        app.modal_choice = null;
        return;
    }
    newProject(app);
}

/// 新建（空）工程（已确认 / 无需确认时）：重置为默认内容（1 样式 + Track 1
/// 最左 1 片段 + 1 个减法合成器）并清路径（标题回到“未命名”）。
fn newProject(app: *App) void {
    app.resetToDefaultProject(); // 内部：停播 + 重建 + resetHistory("新建") + markSaved
    app.clearProjectPath();
    clearAutosave(app); // 安卓：新建 = 旧工程的自动存档作废
    app.setToast("已新建空工程");
}

/// 设置文件路径（数据根下 `settings.json`）；无数据根/分配失败 → null。
/// 返回的路径归调用方释放。
fn settingsPath(app: *const App) ?[]u8 {
    if (app.data_root_len == 0) return null;
    return std.fs.path.join(app.allocator, &.{ app.data_root_buf[0..app.data_root_len], "settings.json" }) catch null;
}

/// VST3 乐器实例同步（每帧帧末）：
/// 1) 有路径、无实例 → 惰性加载（工程加载/撤销恢复/新建后的场景）；
/// 2) 编辑器内参数编辑 → 标脏 + 手势（与效果器一致）。
// ── 调度诊断日志（`SAWDUST_SCHED_LOG`）────────────────────────────────
// 历史问题：作废事件曾经**逐条**打印，一次重扫会作废整个 lookahead 窗口 →
// 刷屏上千行，把真正有用的信息全淹了。现在改为：
//   1 档（=1）：每秒**一行汇总**（丢弃数增量 + 当前编辑代）；
//   2 档（=2 或 v）：另加逐条明细（排障用，会刷屏）。
// 汇总同时**追加写** `<cwd>/sawdust-sched.log`（超过 256KB 时只保留后半），
// 这样不接 stderr 也能事后复盘。
var sched_log_enabled: ?bool = null;
var sched_log_accum_ns: i64 = 0;
var sched_log_prev_obsolete: u64 = 0;
var sched_log_prev_stash: u64 = 0;
var sched_log_prev_vsti: u64 = 0;
var sched_log_prev_ring: u64 = 0;
/// 挂音检测：每乐器“正在发声的音高集合”若连续 N 秒不变且非空 → 打印（VSTi/鼓组也适用）
var sched_log_prev_lo: [32]u64 = @splat(0);
var sched_log_prev_hi: [32]u64 = @splat(0);
var sched_log_streak: [32]u8 = @splat(0);
/// 每个（乐器, 音高）当前这轮“持续发声”的起点步；-1 = 没在响
var sched_log_pitch_since: [32][128]i32 = @splat(@splat(-1));

fn schedLogEnabled() bool {
    return audio.schedLogOn(); // CLI `--sched-log` 优先，兼容旧的 `SAWDUST_SCHED_LOG`
}

fn schedLogTick(app: *App, io: std.Io) void {
    if (!schedLogEnabled()) return;
    sched_log_accum_ns += app.frame_dt_ns;
    if (sched_log_accum_ns < 1_000_000_000) return;
    sched_log_accum_ns = 0;

    // **A4**：`dbg_drop_obsolete/stash/vsti` 这套“丢事件”统计只对已退役的 push 模型有意义，
    // 现在事件来源唯一（快照），保留 `dbg_drop_stash` 作为“stash 满”告警即可。
    const stash = app.params.dbg_drop_stash.load(.monotonic);
    const d_stash = stash - sched_log_prev_stash;
    sched_log_prev_stash = stash;

    // 挂音排查关键指标：**最老声部的年龄**（步）。正常音符最多几十步；
    // 几百步 = 有 off 没送到（挂音）。声部数比预期多 = 双实例。
    const voices = app.params.dbg_voices.load(.monotonic);
    const max_age = app.params.dbg_max_age.load(.monotonic);
    const age_p = app.params.dbg_max_age_pitch.load(.monotonic);
    const age_i = app.params.dbg_max_age_inst.load(.monotonic);
    const off_hit = app.params.dbg_off_hit.load(.monotonic);
    const off_miss = app.params.dbg_off_miss.load(.monotonic);
    const retrig = app.params.dbg_retrig.load(.monotonic);

    const local_off = app.params.dbg_local_off.load(.monotonic);
    const ov_now = app.params.dbg_overrun_now.load(.monotonic);
    const ov_peak = app.params.dbg_overrun_peak.load(.monotonic);
    const ov_late = app.params.dbg_late_max.load(.monotonic);
    const stash_n = app.params.dbg_stash_n.load(.monotonic);

    // 挂音检测（覆盖 VSTi / 鼓组 / 内置 synth：用音频线程回传的“正在发声音高位图”）：
    // **逐音高**记录它从哪一步开始一直没被释放——即使别的音符进进出出也能抓到。
    {
        const cap = @min(@as(usize, 32), @as(usize, app.params.instruments_cap));
        const cur_step = app.playback.cursorStep(app.sel.song_mode);
        const limit = app.steps_per_bar * 4; // 超过 4 小节还没释 = 挂音
        var i: usize = 0;
        while (i < cap) : (i += 1) {
            const lo = app.params.sounding_lo[i].load(.monotonic);
            const hi = app.params.sounding_hi[i].load(.monotonic);
            var p: u8 = 0;
            while (p < 128) : (p += 1) {
                const on = if (p < 64)
                    (lo >> @intCast(p)) & 1 != 0
                else
                    (hi >> @intCast(p - 64)) & 1 != 0;
                if (!on) {
                    sched_log_pitch_since[i][p] = -1;
                    continue;
                }
                const since = sched_log_pitch_since[i][p];
                if (since < 0) {
                    sched_log_pitch_since[i][p] = cur_step;
                } else if (cur_step - since > limit) {
                    std.debug.print("[sched] 疑似挂音: 乐器={d} 音高={d} 已持续={d}步（起点={d}）\n", .{ i, p, cur_step - since, since });
                    // 报过一次就重置计时，避免每秒刷屏
                    sched_log_pitch_since[i][p] = cur_step;
                }
            }
        }
    }

    // **A4**：调度现在只有一条路径（快照），旧 push 模型的“作废/队列/编辑代”指标已删。
    var line_buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "[sched] 1s: 声部={d} 最老={d}步(p{d} i{d}) | off 命中={d} 落空={d} 重触发={d} | 积压 stash={d} 满增={d} | 本地off={d} 超时={d}/{d} 迟到={d}步 | 步={d} | lane 斜坡={d} 绑定溢出={d} | inst0_g={d:.3} synth0_sm={d:.3} seg_g={d:.3} seg_kind={d} seg_n={d} seg_ptr={x} ui_ptr={x}\n", .{
        voices,                                           max_age,                                        age_p,                                                                                      age_i,                                      off_hit,
        off_miss,                                         retrig,                                         stash_n,                                                                                    d_stash,                                    local_off,
        ov_now,                                           ov_peak,                                        ov_late,                                                                                    app.playback.cursorStep(app.sel.song_mode), app.params.dbg_lane_ramps.swap(0, .monotonic),
        app.params.dbg_lane_overflow.swap(0, .monotonic), app.params.instrument_gain[0].load(.monotonic), if (app.engine.synths.len > 0) app.engine.synths[0].smoothed_master else @as(f32, -1),      app.params.dbg_seg_g.load(.monotonic),      app.params.dbg_seg_kind.load(.monotonic),
        app.params.dbg_seg_render.swap(0, .monotonic),    app.params.dbg_seg_ptr.load(.monotonic),        if (app.params.instrument_gain.len > 0) @intFromPtr(&app.params.instrument_gain[0]) else 0,
    }) catch return;
    std.debug.print("{s}", .{line});

    // **A2 影子对拍**：队列侧 vs 快照侧的“本块事件数”不一致计数（健康状态应恒为 0）
    var sb: [224]u8 = undefined;
    const shadow_line = std.fmt.bufPrint(&sb, "[shadow] 1s: 路径={s} 块={d} 不一致 on={d} off={d} 溢出={d} 跳过={d} 实例={d}\n", .{
        if (app.params.snapshot_ptr.load(.acquire) != 0) "快照" else "队列",
        app.params.dbg_shadow_blocks.load(.monotonic),
        app.params.dbg_shadow_mismatch_on.load(.monotonic),
        app.params.dbg_shadow_mismatch_off.load(.monotonic),
        app.params.dbg_shadow_overflow.load(.monotonic),
        app.params.dbg_shadow_skipped.load(.monotonic),
        app.snap_insts,
    }) catch "";
    std.debug.print("{s}", .{shadow_line});
    // 如果有不一致，把**最近一次的明细**也写进日志（否则只能靠控制台）
    var detbuf: [200]u8 = undefined;
    const det_n = app.params.shadow_det_n.load(.monotonic);
    const det_line = if (det_n > 0)
        std.fmt.bufPrint(&detbuf, "[shadow] 最近不一致: step[{d},{d}) 队列 on={d} off={d} / 快照 on={d} off={d}（共 {d} 次）\n", .{
            app.params.shadow_det_s0.load(.monotonic),
            app.params.shadow_det_s1.load(.monotonic),
            app.params.shadow_det_qon.load(.monotonic),
            app.params.shadow_det_qoff.load(.monotonic),
            app.params.shadow_det_kon.load(.monotonic),
            app.params.shadow_det_koff.load(.monotonic),
            det_n,
        }) catch ""
    else
        "";
    if (det_line.len > 0) std.debug.print("{s}", .{det_line});
    app.params.dbg_shadow_blocks.store(0, .monotonic);
    app.params.dbg_shadow_mismatch_on.store(0, .monotonic);
    app.params.dbg_shadow_mismatch_off.store(0, .monotonic);
    app.params.dbg_shadow_overflow.store(0, .monotonic);
    app.params.dbg_shadow_skipped.store(0, .monotonic);
    app.params.shadow_det_n.store(0, .monotonic);
    app.sched_cost_ahead.reset();
    app.sched_cost_rescan.reset();

    // 取走音频线程记下的**长音/挂音**记录（“哪个音高响了多久”），一起写进日志：
    // 事后排序就能定位超长音符出现的前后到底发生了什么。
    const ln = app.params.dbg_long_n.load(.acquire);
    var recs_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer recs_buf.deinit(app.allocator);
    if (ln > 0) {
        const rn = @min(ln, app.params.dbg_long.len);
        for (app.params.dbg_long[0..rn]) |r| {
            var rbuf: [200]u8 = undefined;
            const rl = std.fmt.bufPrint(&rbuf, "[long] inst={d} kind={d} pitch={d} start={d} len={d} hung={d} off_seen={d} on={d} off={d} pend={d} pend_ahead={d}\n", .{ r.inst, r.kind, r.pitch, r.start, r.len, r.hung, r.off_seen, r.on_cnt, r.off_cnt, r.pend, r.pend_ahead }) catch continue;
            std.debug.print("{s}", .{rl});
            recs_buf.appendSlice(app.allocator, rl) catch {};
        }
        app.params.dbg_long_n.store(0, .release);
    }

    // 追加写文件（读-并-写；调试模式，1Hz，代价可接受）
    // 路径与其它数据一致：**<exe 目录>/data/logs/**（不跟随 CWD——否则从终端启动会
    // 在任意工作目录里撒日志文件）。目录不存在则自动创建。
    var dir_buf: [1024]u8 = undefined;
    const dir = exeDir(app.allocator, io, &dir_buf);
    var logs_buf: [1200]u8 = undefined;
    const logs_dir = std.fmt.bufPrint(&logs_buf, "{s}/data/logs", .{dir}) catch return;
    std.Io.Dir.cwd().createDirPath(io, logs_dir) catch {};
    const path = std.fmt.allocPrint(app.allocator, "{s}/sched.log", .{logs_dir}) catch return;
    defer app.allocator.free(path);
    const old: []u8 = std.Io.Dir.cwd().readFileAlloc(io, path, app.allocator, .limited(256 * 1024)) catch &[_]u8{};
    defer if (old.len > 0) app.allocator.free(old);
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(app.allocator);
    if (old.len > 128 * 1024) {
        buf.appendSlice(app.allocator, old[old.len / 2 ..]) catch return; // 只保留后半
    } else {
        buf.appendSlice(app.allocator, old) catch return;
    }
    buf.appendSlice(app.allocator, line) catch return;
    if (shadow_line.len > 0) buf.appendSlice(app.allocator, shadow_line) catch return;
    if (det_line.len > 0) buf.appendSlice(app.allocator, det_line) catch return;
    buf.appendSlice(app.allocator, recs_buf.items) catch return;
    // App 侧攒下的诊断行（[mute]/[rescan] 等）一并写盘
    if (app.sched_log_pending.items.len > 0) {
        buf.appendSlice(app.allocator, app.sched_log_pending.items) catch {};
        app.sched_log_pending.clearRetainingCapacity();
    }
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = buf.items }) catch {};
}
/// VST3 乐器插件同步（每帧帧末）：惰性加载 + 待恢复音色应用 + GUI 编辑轮询。
/// 加载失败：**保留路径** + 置 `load_failed`（机架标红）。
/// **不再自动重试**（与 SF2 对齐）：重试机会 = 插件管理器扫描完成（路径复活/CID 重定位）或重新选插件。
/// 文件恢复后自动加载并应用 pending 音色（不丢参数）。
/// 注：失败/正常卸载都**不 FreeLibrary**（插件 DLL 常驻——卸载后插件后台线程会执行已卸载代码，实测崩）。
fn syncInstrumentPlugins(app: *App) void {
    const sr: f64 = @floatFromInt(@max(1, app.params.sample_rate));
    for (app.instruments.items, 0..) |*inst, ii| {
        if (inst.kind != .vst3) continue;
        if (inst.plugin == null) {
            if (inst.pluginPath().len == 0) continue;
            // **不再自动重试**（与 SF2 对齐）：失败即停手；路径复活/扫描完成后由
            // `reboundFailedPluginSlots` 清标或改路径，再由这里下一帧接手。
            if (inst.load_failed) continue;
            const pz = app.allocator.dupeSentinel(u8, inst.pluginPath(), 0) catch continue;
            defer app.allocator.free(pz);
            inst.plugin = vst_host.loadPlugin(app.allocator, pz, sr, 4096, .instrument) catch |e| {
                inst.load_failed = true;
                app.setToastWith("乐器插件“{s}”加载失败：{s}（请在插件管理器扫描一次，或重新选择插件）", .{ std.fs.path.basename(inst.pluginPath()), @errorName(e) });
                continue;
            };
            // **CID 校验**（v13：路径可能来自锚点 → 必须确认是同一个插件）
            if (!app.pluginIdentityOk("乐器插件", inst.pluginPath(), inst.pluginCid(), inst.plugin.?)) {
                if (inst.plugin) |pl| {
                    inst.plugin = null;
                    app.retirePlugin(pl);
                }
                inst.load_failed = true; // 保持存档 CID：交给扫描/重定位
                continue;
            }
            // （路径变化/恢复由 `reboundFailedPluginSlots` 处理）
            // 回填类 CID（身份：重绑定自愈/存档）
            _ = inst.plugin.?.cidHex(&inst.plugin_cid);
            inst.plugin_cid_len = 32;
            // 捕获复用：新载实例状态未知 → 登记脏（下次历史捕获现取）
            app.markSlotStateDirty(.{ .kind = .instrument, .a = @intCast(ii) });
            app.setToastWith("已加载乐器插件：{s}", .{inst.plugin.?.name()});
            // 占位名 → 插件真名（首次加载；用户/重载过的名字不动）
            app.renamePlaceholderInstrument(ii, inst.plugin.?.name());
        }
        const pl = inst.plugin orelse continue;
        const iref = app_mod.PluginSlotRef{ .kind = .instrument, .a = @intCast(ii) };
        // 参数缓存一次建齐（撤销“参数回放”的旧值依据；restoreState 内置重建）
        if (!pl.param_cache_valid) pl.refreshParamCache();
        // 待恢复音色（工程加载/撤销恢复后首次就绪时应用一次；幂等）
        if (inst.pending_state != null or inst.pending_state_ctrl != null) {
            pl.restoreState(inst.pending_state orelse &.{}, inst.pending_state_ctrl orelse &.{});
            inst.clearPendingState(app.allocator);
            // **防挂音 panic**：恢复可能唤醒快照里仍在发声的声部（不在活跃位图）——
            // 下一段全 128 音高补 off（实测 bug：播放中调 Vital 参数后撤销 → 永挂）
            app.params.instrument_panic[ii].store(true, .release);
            // 恢复完成 = 该槽按“已采纳”处理：插件恢复后的 getState 回声字节常与存档
            // 不同（Vital 实测），若留着脏标 → 下次提交出现幽灵历史/脏标（v4 工程实症）
            app.markSlotStateClean(iref);
        }
        // 插件 GUI 内编辑 → 参数增量记录 + 手势（起手提交 + 静置钉值）
        app.drainSlotEditorEdits(iref, pl);
        if (pl.takeDirtyNotice()) app.notePluginStructural(iref);
    }
}

/// 鼓组 VST3 层的实例惰性加载/状态应用（每帧帧末；同 `syncInstrumentPlugins` 惯例）。
/// 层数量少，不做乐器级的参数缓存/编辑器增量（v1：层无插件界面）。
/// VST3 插件界面嵌入同步（每帧帧末，**决策见 `tmp/vst-ui-embed-plan.md`**）：
/// - 乐器面板（.instrument 目标）/ 效果面板（插件槽）打开 → 把插件编辑器**子窗口**
///   挂进面板内容区（面板尺寸固定 = 插件尺寸 + 自绘 chrome）；
/// - 归属对不上的编辑器（面板关闭/切目标/插件被换的残留）→ 关闭；
/// - 遮挡：其它浮动窗口（Z 高且矩形相交）或菜单/弹层（`ui` 登记的遮罩矩形）→ 隐藏。
const vst_panel_title_h: i32 = 22;
/// 效果面板嵌插件编辑器时的**金属框高度** = 只有标题栏。
/// （曾为 `22 + 34`：那时面板内还有一行“启用/干湿”——那行已删，
/// 旁通与干湿归调音台效果链行，见 `view_mixer.drawEffectRow`）
const vst_fx_chrome_h: i32 = 22;

fn rectsOverlap(ax: i32, ay: i32, aw: i32, ah: i32, bx: i32, by: i32, bw: i32, bh: i32) bool {
    return ax < bx + bw and bx < ax + aw and ay < by + bh and by < ay + ah;
}

/// 收集“绘制在指定面板之后（= 在其上）的窗口/弹层”中与插件内容区相交的矩形
/// （主窗口 client 坐标；`setEditorClip` 区域裁切用）。与绘制**同源**（`win_draw_info`）。
/// 上限 24 = 窗口 ≤12 + 遮罩 ≤16，不会溢出。
fn collectEditorCovers(app: *App, ui: *const Ui, panel: app_mod.WinKind, cx: i32, cy: i32, cw: i32, ch: i32, out: []vst_host.EditClipRect) usize {
    // `cx/cy/cw/ch` 是**物理像素**（子窗口坐标），`win_draw_info` / `overlay_rects` 是逻辑像素
    const sc = ui.renderer.scale;
    var n: usize = 0;
    var start: usize = app.win_draw_n; // 未找到自身（理论不会）：只减弹层（安全侧）
    for (app.win_draw_info[0..app.win_draw_n], 0..) |wnd, wi| {
        if (wnd.kind == panel) {
            start = wi + 1;
            break;
        }
    }
    for (app.win_draw_info[start..app.win_draw_n]) |wnd| {
        if (n >= out.len) break;
        if (intersectRect(ppx(wnd.x, sc), ppx(wnd.y, sc), ppx(wnd.w, sc), ppx(wnd.h, sc), cx, cy, cw, ch)) |r| {
            out[n] = r;
            n += 1;
        }
    }
    for (ui.overlay_rects[0..ui.overlay_n]) |r0| {
        if (n >= out.len) break;
        if (intersectRect(ppx(r0.x, sc), ppx(r0.y, sc), ppx(r0.w, sc), ppx(r0.h, sc), cx, cy, cw, ch)) |r| {
            out[n] = r;
            n += 1;
        }
    }
    return n;
}

/// 两矩形的相交矩形（分离/贴边 → null）
fn intersectRect(ax: i32, ay: i32, aw: i32, ah: i32, bx: i32, by: i32, bw: i32, bh: i32) ?vst_host.EditClipRect {
    const x0 = @max(ax, bx);
    const y0 = @max(ay, by);
    const x1 = @min(ax + aw, bx + bw);
    const y1 = @min(ay + ah, by + bh);
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// 打开编辑器（带失败退避）：失败后 ~2 秒内不再重试（防每帧骚扰插件）
fn ensureEditor(app: *App, pl: *vst_host.Plugin) void {
    if (pl.editor_fail_wait > 0) pl.editor_fail_wait -= 1;
    if (pl.view == null and !pl.editor_no_ui and pl.editor_fail_wait == 0) {
        // Linux：**独立顶层窗口**（parent = null）。不嵌进主窗口 → 不存在"插件盖住自绘 UI"，
        // 因此不需要任何裁切/镜像（那套会在拖动时闪）。
        // Linux/macOS：**独立顶层窗口**（parent = null）。不嵌进主窗口 → 不存在"插件盖住自绘 UI"。
        const parent: ?*anyopaque = if (comptime builtin.os.tag == .windows) app.main_hwnd else null;
        if (pl.openEditor(parent) == .failed) pl.editor_fail_wait = 120;
    }
}

/// 收集当前打开的插件编辑器子窗口（句柄 + 主窗 client 坐标位置）——`window.present`
/// 按**其当前可见区域**（`GetWindowRgn`——已含 `setEditorClip` 的遮挡裁切）从回写中排除。
/// 归属判定与 `syncPluginEditors` 同源；同一时刻最多 2 个（乐器面板 + 效果面板各一）。
fn collectEditorPresents(app: *App, win: *window.Window) void {
    win.exclude_n = 0;
    if (app.synth_win.open) {
        switch (app.synth_win.target) {
            .instrument => |ii| {
                if (ii >= 0 and ii < app.instruments.items.len) {
                    const inst = &app.instruments.items[@intCast(ii)];
                    if (inst.kind == .vst3) {
                        if (inst.plugin) |pl| {
                            if (pl.editorPresentInfo()) |info| {
                                win.exclude_hwnd[win.exclude_n] = info.hwnd;
                                win.exclude_pos[win.exclude_n] = .{ info.x, info.y, info.w, info.h };
                                win.exclude_n += 1;
                            }
                        }
                    }
                }
            },
            .kit_layer_replace => |ref| {
                if (app.kitLayerPtr(ref.instrument, ref.pitch, ref.layer)) |ly| {
                    if (ly.kind == .vst3) {
                        if (ly.plugin) |pl| {
                            if (pl.editorPresentInfo()) |info| {
                                win.exclude_hwnd[win.exclude_n] = info.hwnd;
                                win.exclude_pos[win.exclude_n] = .{ info.x, info.y, info.w, info.h };
                                win.exclude_n += 1;
                            }
                        }
                    }
                }
            },
        }
    }
    if (app.mixer_win.panel) |panel| {
        if (panel.ch < app.mixer_channels_state.items.len) {
            const mc = &app.mixer_channels_state.items[panel.ch];
            if (panel.slot < mc.effects.items.len) {
                const es = &mc.effects.items[panel.slot];
                if (es.kind == .plugin) {
                    if (es.plugin) |pl| {
                        if (pl.editorPresentInfo()) |info| {
                            win.exclude_hwnd[win.exclude_n] = info.hwnd;
                            win.exclude_pos[win.exclude_n] = .{ info.x, info.y, info.w, info.h };
                            win.exclude_n += 1;
                        }
                    }
                }
            }
        }
    }
}

/// 插件编辑器是**子窗口**（坐标/尺寸为物理像素），面板 chrome 是自绘的**逻辑像素**：
/// 这里做双向换算 + 保险钳制 + 遮挡裁切 + 输入闸门。
/// （乐器面板 / 效果面板共用；`wnd` 只需有 `x/y/w/h` 字段，`chrome_h` = 面板顶部控制行高）
fn syncEmbeddedEditor(
    app: *App,
    ui: *Ui,
    pl: *vst_host.Plugin,
    wnd: anytype,
    chrome_h: i32,
    panel: app_mod.WinKind,
    fw: i32,
    fh: i32,
) void {
    const sc = ui.renderer.scale;
    const ew_l = lpx(pl.editor_w, sc); // 插件物理尺寸 → 位置所佔的逻辑尺寸
    const eh_l = lpx(pl.editor_h, sc);
    wnd.w = ew_l + 2;
    wnd.h = eh_l + chrome_h + 1;
    // 保险钳制：拖拽途中面板 x/y 可能瞬时未钳制（顶部 clamp 下帧才生效）——
    // 子窗口绝不能比面板 chrome 更早跑出去（实测“插件 UI 跑出去”）
    const cx_l = std.math.clamp(wnd.x + 1, 0, @max(0, fw - ew_l - 1));
    const cy_l = std.math.clamp(wnd.y + chrome_h, 0, @max(0, fh - eh_l - 1));
    // 子窗口坐标回到物理像素
    const cx = ppx(cx_l, sc);
    const cy = ppx(cy_l, sc);
    pl.syncEditorRect(cx, cy);
    // 区域裁切（见 `setEditorClip`）：减去所有画在面板之上的窗口/弹层矩形
    var covers: [24]vst_host.EditClipRect = undefined;
    const nc = collectEditorCovers(app, ui, panel, cx, cy, pl.editor_w, pl.editor_h, &covers);
    pl.setEditorClip(covers[0..nc]);
    // 输入闸门：模态框/菜单展开期间禁用子窗口（点击不落到插件上）
    pl.setEditorEnabled(app.modal == null and ui.overlay_n == 0);
}

/// 拆除某插件的编辑器（**面板关闭 / 切目标 / 清残留** 的唯一入口）。
/// 顺手清掉 `vst_editor_owner`（它持裸指针，插件实例随时可能退役）。
fn destroyEditorOf(app: *App, pl: *vst_host.Plugin) void {
    if (app.vst_editor_owner == pl) app.vst_editor_owner = null;
    pl.destroyEditor();
}

fn syncPluginEditors(app: *App, ui: *Ui, fw: i32, fh: i32) void {
    // 用户用窗口自己的关闭按钮关掉了插件 UI → 清掉 owner（否则按钮状态会滞后）
    if (vst_host.Plugin.takeUserClosedEditor()) |h| {
        if (app.vst_editor_owner) |o| {
            if (o.editorHandle() == h) {
                o.markEditorHidden();
                app.vst_editor_owner = null;
            }
        }
    }
    // 期望挂载：乐器面板（.instrument 目标 + VST3）/ 效果面板（插件槽）
    var instr_pl: ?*vst_host.Plugin = null;
    if (app.synth_win.open) {
        switch (app.synth_win.target) {
            .instrument => |ii| {
                if (ii >= 0 and ii < app.instruments.items.len) {
                    const inst = &app.instruments.items[@intCast(ii)];
                    if (inst.kind == .vst3) instr_pl = inst.plugin;
                }
            },
            .kit_layer_replace => |ref| {
                // 鼓组 VST3 层：同槽位面板托管插件界面
                if (app.kitLayerPtr(ref.instrument, ref.pitch, ref.layer)) |ly| {
                    if (ly.kind == .vst3) instr_pl = ly.plugin;
                }
            },
        }
    }
    var fx_pl: ?*vst_host.Plugin = null;
    if (app.mixer_win.panel) |panel| {
        if (panel.ch < app.mixer_channels_state.items.len) {
            const mc = &app.mixer_channels_state.items[panel.ch];
            if (panel.slot < mc.effects.items.len) {
                const es = &mc.effects.items[panel.slot];
                if (es.kind == .plugin) fx_pl = es.plugin;
            }
        }
    }

    // 1) 归属对不上的编辑器：**真拆除**（面板关闭/切目标/插件被换的残留）——
    //    与 Windows 一致：不养“隐藏的编辑器”（它占内存 + 插件 GUI 线程常驻烧 CPU）。
    for (app.instruments.items) |*inst| {
        if (inst.plugin) |pl| {
            if (pl.view != null and pl != instr_pl and pl != fx_pl) destroyEditorOf(app, pl);
        }
        if (inst.kit) |kit| {
            for (kit.pads.items) |*pad| {
                for (pad.layers.items) |*ly| {
                    if (ly.kind != .vst3) continue;
                    if (ly.plugin) |pl| {
                        if (pl.view != null and pl != instr_pl and pl != fx_pl) destroyEditorOf(app, pl);
                    }
                }
            }
        }
    }
    for (app.mixer_channels_state.items) |*mc| {
        for (mc.effects.items) |*es| {
            if (es.kind == .plugin) {
                if (es.plugin) |pl| {
                    if (pl.view != null and pl != instr_pl and pl != fx_pl) destroyEditorOf(app, pl);
                }
            }
        }
    }

    // 2) 乐器面板：Linux「独立窗口」模式**不自动弹窗**（窗口只能由面板顶部的
    //    「打开插件 UI（独立窗口）」按钮开，位置/大小沿用上次，见 `Plugin.win_x/win_y`）；
    //    这里只提前建好编辑器（按钮需要 `view != null` 才显示）并与模态抢输入。
    if (instr_pl) |pl| {
        ensureEditor(app, pl);
        if (comptime builtin.os.tag != .windows) {
            pl.setEditorEnabled(app.modal == null and ui.overlay_n == 0);
        } else if (pl.view != null) {
            syncEmbeddedEditor(app, ui, pl, &app.synth_win, vst_panel_title_h, .synth, fw, fh);
        }
    }

    // 3) 效果面板（保留顶部控制行：启用开关）
    if (fx_pl) |pl| {
        ensureEditor(app, pl);
        if (comptime builtin.os.tag != .windows) {
            pl.setEditorEnabled(app.modal == null and ui.overlay_n == 0);
        } else if (pl.view != null) {
            syncEmbeddedEditor(app, ui, pl, &app.effect_win, vst_fx_chrome_h, .effect, fw, fh);
        }
    }
}

/// VST3 插件槽同步（每帧帧末）：
/// 1) 退役实例倒计时释放（见 App.retirePlugin）；
/// 2) 有路径、无实例的槽 → 惰性加载（导入存档/撤销恢复后的场景）；
/// 3) 实例就绪后应用 `pending_state`（工程加载恢复的参数/状态）；
/// 4) 轮询插件 GUI 内的参数编辑（→ 标脏）与 restart 请求（延迟变化）。
fn syncPluginSlots(app: *App) void {
    app.reapRetiredPlugins();
    app.reapRetiredFx();
    const sr: f64 = @floatFromInt(@max(1, app.params.sample_rate));
    for (app.mixer_channels_state.items, 0..) |*mc, ci| {
        for (mc.effects.items, 0..) |*es, si| {
            if (es.kind != .plugin) continue;
            if (es.plugin == null) {
                if (es.pluginPath().len == 0) continue;
                // **不再自动重试**（与 SF2 对齐）
                if (es.load_failed) continue;
                const pz = app.allocator.dupeSentinel(u8, es.pluginPath(), 0) catch continue;
                defer app.allocator.free(pz);
                es.plugin = vst_host.loadEffect(app.allocator, pz, sr, 4096) catch |e| {
                    es.load_failed = true;
                    app.setToastWith("插件“{s}”加载失败：{s}（请在插件管理器扫描一次，或重新选择插件）", .{ std.fs.path.basename(es.pluginPath()), @errorName(e) });
                    continue;
                };
                // **CID 校验**（v13：路径可能来自锚点 → 必须确认是同一个插件）
                if (!app.pluginIdentityOk("插件", es.pluginPath(), es.pluginCid(), es.plugin.?)) {
                    if (es.plugin) |pl| {
                        es.plugin = null;
                        app.retirePlugin(pl);
                    }
                    es.load_failed = true; // 保持存档 CID
                    continue;
                }
                // （路径变化/恢复由 `reboundFailedPluginSlots` 处理）
                // 回填类 CID（身份：重绑定自愈/存档）
                _ = es.plugin.?.cidHex(&es.plugin_cid);
                es.plugin_cid_len = 32;
                // 捕获复用：新载实例状态未知 → 登记脏
                app.markSlotStateDirty(.{ .kind = .fx, .a = @intCast(ci), .b = @intCast(si) });
            }
            const pl = es.plugin orelse continue;
            const fref = app_mod.PluginSlotRef{ .kind = .fx, .a = @intCast(ci), .b = @intCast(si) };
            // 参数缓存一次建齐（撤销“参数回放”的旧值依据；restoreState 内置重建）
            if (!pl.param_cache_valid) pl.refreshParamCache();
            // 待恢复状态（工程加载/撤销恢复后首次就绪时应用一次）
            if (es.pending_state != null or es.pending_state_ctrl != null) {
                pl.restoreState(
                    if (es.pending_state) |b| b else &.{},
                    if (es.pending_state_ctrl) |b| b else &.{},
                );
                es.clearPendingState(app.allocator);
                // 恢复完成 = 按“已采纳”处理（同乐器侧：插件回声字节不算编辑）
                app.markSlotStateClean(fref);
            }
            // 插件 GUI 内的编辑 → 参数增量记录 + 手势（起手提交 + 静置钉值）
            app.drainSlotEditorEdits(fref, pl);
            // restart 请求：延迟变化 → 重读；结构/参数变化 → 结构信号（宽限期内忽略——
            // 加载/状态恢复/开窗后插件通常会补发一轮）
            const flags = pl.takeRestartFlags();
            if (flags != 0) {
                if (flags & vst_host.kLatencyChanged != 0) pl.refreshLatency();
                if (pl.restart_grace == 0 and (flags & vst_host.kDirtyRestartFlags) != 0) {
                    app.notePluginStructural(fref);
                }
            }
            if (pl.restart_grace > 0) pl.restart_grace -= 1;
            // 状态哈希监视（编辑器打开期间每 ~60 帧）：捕捉无任何通知的结构改动
            // （实测：GuitarD 改单块连线既不 setDirty 也不 restart）
            if (pl.editorOpen()) {
                pl.hash_tick +%= 1;
                if (pl.hash_tick >= 60) {
                    pl.hash_tick = 0;
                    if (pl.sampleStateHash(app.allocator)) |h| {
                        if (pl.hash_armed) {
                            if (h != pl.last_state_hash) {
                                pl.last_state_hash = h;
                                app.notePluginStructural(fref);
                            }
                        } else {
                            pl.last_state_hash = h; // 首次采样：播种（不标脏）
                            pl.hash_armed = true;
                        }
                    }
                }
            } else if (pl.hash_armed) {
                pl.hash_armed = false; // 关编辑器：复位，下次打开重新播种
            }
            // 插件声明“文档已脏”（IComponentHandler2::setDirty）→ 结构信号
            if (pl.takeDirtyNotice()) app.notePluginStructural(fref);
            // 插件请求打开编辑器（帧末：UI 线程）
            if (pl.takeOpenEditorRequest()) app.openPanelForPlugin(pl);
        }
    }
    // 编辑器关闭 → 手势结束（把最终值钉住）
    var open_now: usize = 0;
    for (app.mixer_channels_state.items) |*mc| {
        for (mc.effects.items) |*es| {
            if (es.plugin) |pl| {
                if (pl.editorOpen()) open_now += 1;
            }
        }
    }
    if (open_now < app.editors_open_prev) app.pinPendingGesture();
    app.editors_open_prev = open_now;
}

// ── 插件管理：文件夹/文件选择 + 扫描 worker（进程）──
//
// 扫描 = 独立 worker 进程（**自身 exe** `--vst-scan --jsonl`，同二进制自举）：
// 坏插件崩的是它，主进程零污染；
// 进度/崩溃定位靠 JSONL（孤立 `start` 行）——协议见 `vst_scan.zig`。
// 进程走 Win32 直调（`CREATE_NO_WINDOW` 不闪控制台；不依赖 std.process 形态）。

/// 数据目录（空 = 未解析——插件管理功能禁用）
fn pluginDataRoot(app: *const App) ?[]const u8 {
    if (app.data_root_len == 0) return null;
    return app.data_root_buf[0..app.data_root_len];
}

/// 「+ 添加文件夹…」：文件夹选择框 → 存入配置（去重）
/// 「+ 添加文件夹…」（**命令**）：登记文件夹选择请求
fn pickPluginFolder(app: *App, win: *window.Window) void {
    _ = win;
    if (pluginDataRoot(app) == null) {
        app.setToast("数据目录不可用");
        return;
    }
    app.requestPick(.{ .kind = .folder, .use_ = .plugin_folder, .title = "选择 VST3 插件文件夹" });
}

/// 把选到的文件夹加入插件扫描配置
fn addPluginFolderPath(app: *App, path: []const u8) void {
    const cfg = if (app.plugin_cfg) |*c| c else return;
    const added = cfg.addFolder(path) catch false;
    if (added) {
        app.plugin_cfg_dirty = true;
        app.setToastWith("已添加扫描文件夹：{s}", .{path});
    } else {
        app.setToast("该文件夹已在列表中");
    }
}

/// 「+ 添加文件…」：单文件条目（兜底：不在任何扫描文件夹里的插件）
/// 「+ 添加文件…」（**命令**）：登记文件选择请求
fn pickPluginFile(app: *App, win: *window.Window) void {
    _ = win;
    if (pluginDataRoot(app) == null) {
        app.setToast("数据目录不可用");
        return;
    }
    app.requestPick(.{ .kind = .open, .use_ = .plugin_file, .title = "选择插件或音色库文件", .filter = filedialog.plugin_or_sf2_filter });
}

/// 把选到的插件文件加入扫描配置
fn addPluginFilePath(app: *App, path: []const u8) void {
    const cfg = if (app.plugin_cfg) |*c| c else return;
    const added = cfg.addFile(path) catch false;
    if (added) {
        app.plugin_cfg_dirty = true;
        // `.sf2` 是可增量解析的资源 → 立刻排队扫描（VST3 仍需手动点「开始扫描」）
        if (std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".sf2")) {
            app.setToastWith("已添加音色库：{s}（正在扫描…）", .{std.fs.path.basename(path)});
            startSf2Scan(app);
        } else {
            app.setToastWith("已添加插件文件（重新扫描后出现在结果中）：{s}", .{std.fs.path.basename(path)});
        }
    } else {
        app.setToast("该文件已在列表中");
    }
}

/// 手动重新定位（右键「重新定位插件…」→ 帧末弹框；pending 状态保留）
/// 建音频样式（**不建片段**）。失败 → toast + null
/// P2：异步（只读文件头，立刻返回；解码在 worker 线程）
fn createAudioStyle(app: *App, path: []const u8) ?i32 {
    return app.audioStyleAddAsync(path, "") orelse {
        app.setToast("无法加载音频（格式不支持/文件过大/读取失败）");
        return null;
    };
}

// ─────────────────────────────────────────────────────────────────────
// 文件对话框（B 方案）：调用点只"登记请求"，这里逐帧推进 + 派发结果。
// 主循环不阻塞 → 界面不冻结、序列器调度前瞻不被耗干（音乐不会十秒后停）。
//
// **当前决策**（详见 docs/file-dialogs.md「决策记录」）：
// - Linux：**一律内置自绘选择器**（不看桌面装没装 kdialog/zenity）；
//   `filedialog.zig` 里的 kdialog/zenity 适配代码已停用保留（`linux_external_enabled = false`）；
// - Windows：**继续用系统对话框**（原生观感）。它是同步调用 → 阻塞 UI 线程 →
//   "弹框约十秒后音乐停"在 Windows 上**仍然存在**，作为**独立问题**跟踪：
//   根治方案（工作线程跑系统对话框 + 每帧轮询）见 docs/file-dialogs.md §3。
// ─────────────────────────────────────────────────────────────────────

/// 正在进行的「选目录」作业（Windows；异步：STA 线程 + 每帧轮询）
const FolderPickInFlight = struct {
    job: folder_pick.Job,
    use_: app_mod.PickUse,
};

/// 每帧调用（帧末）。
/// Linux：内置自绘选择器，主循环不阻塞。
/// Windows：`open/save` 走系统对话框（**同步**，已知问题见 docs/file-dialogs.md §13）；
/// **选目录走 `folder_pick`（异步：专用 STA 线程 + 每帧轮询）**——
/// 同步版在 MTA 的 UI 线程上会**死锁**（实测：点「＋添加文件夹…」→ 程序未响应，连框都不出）。
fn handlePick(
    app: *App,
    win: *window.Window,
    io: std.Io,
    picker: *?file_picker.Picker,
    pending: *?FolderPickInFlight,
) void {
    if (picker.* != null) return; // 选择器开着：由绘制阶段推进

    // 选目录作业还在跑 → 轮询（非阻塞；对话框自己在 STA 线程上跟手）
    if (pending.*) |*pf| {
        switch (pf.job.poll()) {
            .pending => return,
            .finished => |maybe_path| {
                pf.job.destroy();
                const use_ = pf.use_;
                pending.* = null;
                if (maybe_path) |path| {
                    defer app.allocator.free(path);
                    dispatchPick(app, io, use_, path);
                } else {
                    app.setToast(app_mod.cancelTextFor(use_));
                }
                return;
            },
        }
    }

    const req = app.takePick() orelse return;

    // Linux 用内置自绘选择器（系统 kdialog/zenity 已停用）。
    if (comptime builtin.os.tag == .linux) {
        picker.* = file_picker.begin(app.allocator, req) catch {
            app.setToast("无法打开文件选择器");
            return;
        };
        return;
    }

    // **选目录**：
    // - macOS：原生 NSOpenPanel（同步 runModal）
    // - Windows：异步 folder_pick（专用 STA 线程 + 每帧轮询，避免 MTA 死锁）
    if (req.kind == .folder) {
        if (comptime builtin.os.tag == .macos) {
            const picked_dir = filedialog.openFolder(app.allocator, req.title) catch null;
            const dir = picked_dir orelse {
                app.setToast(req.cancelText());
                return;
            };
            defer app.allocator.free(dir);
            dispatchPick(app, io, req.use_, dir);
        } else if (folder_pick.Job.start(app.allocator, win.hwnd, req.title)) |job| {
            pending.* = .{ .job = job, .use_ = req.use_ };
        } else app.setToast("无法打开文件夹选择框");
        return;
    }

    // open / save：系统对话框（macOS = NSOpenPanel/NSSavePanel，Windows = comdlg32）。
    // ⚠️ 同步调用 → 阻塞 UI（已知问题，见 docs/file-dialogs.md §13）
    const picked: ?[]u8 = switch (req.kind) {
        .open => filedialog.open(app.allocator, win.hwnd, req.title, req.filter) catch null,
        .save => filedialog.save(app.allocator, win.hwnd, req.title, req.default_name, req.filter) catch null,
        .folder => unreachable, // 上面已分流
    };
    const path = picked orelse {
        if (filedialog.supported()) app.setToast(req.cancelText());
        if (!filedialog.supported()) {
            switch (req.use_) {
                .project_save => saveProjectToPath(app, io, persist.default_file_name),
                else => {},
            }
        }
        return;
    };
    defer app.allocator.free(path);
    dispatchPick(app, io, req.use_, path);
}

/// 拿到路径后按用途执行（原 12 个 handler 的"后半段"都收敛到这里）
fn dispatchPick(app: *App, io: std.Io, use_: app_mod.PickUse, path: []const u8) void {
    switch (use_) {
        .project_save => saveProjectToPath(app, io, path),
        .project_open => openProjectAtPath(app, io, path),
        .import_midi => importMidiFromPath(app, io, path),
        .export_midi => |em| exportMidiCommon(app, io, path, em.pattern),
        .export_wav => exportWavToPath(app, io, path),
        .plugin_folder => addPluginFolderPath(app, path),
        .plugin_file => addPluginFilePath(app, path),
        .load_sample => |u| applySamplePath(app, u.instrument, u.pitch, u.layer, path),
        .sf2_file => |u| applySf2Path(app, u.index, path),
        .relocate_instrument => |u| app.relocateInstrument(@intCast(u.index), path),
        .relocate_effect => |u| app.relocateEffect(u.ch, u.slot, path),
        .relocate_media => |u| app.setMediaCandidate(u.row, path),
        .replace_audio_style => |u| app.replaceAudioStyleFile(u.style, path),
        .media_scan => app.startMediaScan(path),
        .font_file => app.setFontPath(path), // 换字体：帧首重建字形图集（不用重启）
    }
}

/// SF2：帧末驱动加载（缓存命中→立即挂；否则**投给后台线程**，UI 不卡）。
/// 读盘/解析在 `sf2_loader.Job` 的 worker 里做；这里只做 stat + 缓存查找（毫秒级）。
fn syncSf2Instruments(app: *App, io: std.Io) void {
    app.pollSf2Load();
    app.pollSf2Retired();
    if (app.sf2_job != null) return; // 正在加载：不投新任务（一次一本）
    const idx = app.sf2NextWantingLoad() orelse return;
    loadSf2Bank(app, io, idx);
}

/// 缓存命中 → 同步挂上；未命中 → 投后台任务（本帧就返回，UI 继续跑）
fn loadSf2Bank(app: *App, io: std.Io, idx: usize) void {
    if (idx >= app.instruments.items.len) return;
    const stored = app.instruments.items[idx].sf2Path();
    if (stored.len == 0) return;
    var rbuf: [640]u8 = undefined;
    const abs = app.resolveAudioPath(stored, &rbuf) orelse stored;

    // 缓存键 = 路径 + 大小 + 修改时间（文件被替换 → 重新解析）
    const stat = std.Io.Dir.cwd().statFile(io, abs, .{}) catch {
        // 文件不见了/被移走：**先试自愈**（在已扫描的库里找同一本字体，改写路径后下一帧重试）
        if (app.sf2TryRebind(idx)) return;
        app.sf2Fail(idx);
        return;
    };
    var kb: [640]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "{s}|{d}|{d}", .{ abs, stat.size, stat.mtime.nanoseconds }) catch {
        app.sf2Fail(idx);
        return;
    };
    if (app.sf2_cache.ref(key)) |bank| {
        app.sf2Attach(idx, bank, key);
        return;
    }
    // 未命中：丢给后台线程（几百 MB 的读盘 + 解析不能卡 UI）
    _ = app.sf2StartLoad(idx, io, abs, key);
}

/// 系统拖入文件的分发（**只有两片区域**）：
/// - **播放列表网格内** → 建样式 + 在落点（吸附网格）放片段；多文件依次放到下面的轨道
/// - **网格外（任意位置）** → 只建样式
/// 两片都：切到样式栏「音频」页 + 选中本次最后导入的样式；导出期间一律不接。
/// 批量导入为音频样式（**不建片段**）；返回成功条数。
/// 两片区域共用：不管落在哪，都会切到样式栏「音频」页并选中最后导入的那条。
fn dropAsStyles(app: *App, paths: []const []u8) usize {
    var created: usize = 0;
    var last: ?i32 = null;
    for (paths) |p| {
        if (createAudioStyle(app, p)) |s| {
            created += 1;
            last = s;
        }
    }
    if (created == 0) return 0;
    app.panels.patterns_tab_audio = true; // 自动切到音频页
    if (last) |s| app.audio_style_sel = s; // 选中本次最后导入的样式
    app.commitHistory("拖入音频样式");
    return created;
}
/// 扩展名是不是**导入**支持的音频（与「+ 采样」对话框的过滤器同一份列表）。
///
/// ⚠ 与**导出**格式表不同：导入只依赖 miniaudio 的解码器——wav/flac/mp3 内置，
/// ogg-vorbis 靠我们 vendored 的 `libs/stb/stb_vorbis.c`（miniaudio 只在
/// `STB_VORBIS_INCLUDE_STB_VORBIS_H` 定义时才编进 Vorbis 后端），
/// **opus 仍不支持**（要 libopus），所以不在表里。
/// 鼓组落点先筛一遭：`kitLayerAddSampler` 对解不了的文件**也会加一个 `load_failed` 层**，
/// 拖个 .sf2/.mid 进去会留下一个坏层。
fn isAudioPath(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    for ([_][]const u8{ ".wav", ".flac", ".mp3", ".ogg" }) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    }
    return false;
}

fn handleDroppedFiles(app: *App, win: *window.Window, px: i32, py: i32, scr_w: i32, scr_h: i32) void {
    var paths: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (paths.items) |p| app.allocator.free(p);
        paths.deinit(app.allocator);
    }
    while (win.takeDropped()) |p| paths.append(app.allocator, p) catch app.allocator.free(p);
    if (paths.items.len == 0) return;
    if (app.export_wav != null) return; // 导出期间不接编辑
    // **三片**：鼓组编辑器窗口内（→ 该垫 `+ 采样` 快捷方式）/ 播放列表网格内
    // （→ 样式 + 片段）/ 其它（→ 只建样式）。最后一片不再“静默丢弃”
    // （实测：松手偏一点就毫无反应，而文件管理器已显示“复制成功”，很容易误会）。
    // 顺序重要：鼓组窗口是**浮在**播放列表上的，先判它（且要求它是该点上最靠前的窗口）。
    if (winIsTopAt(app, .synth, px, py, scr_w, scr_h) and app.kitEditTarget() != null) {
        const ke = &app.kit_edit;
        if (ke.sel_pitch < 0) {
            app.setToast("先在左侧选一个垫，再把音频拖进来");
            return;
        }
        const pitch: u8 = @intCast(std.math.clamp(ke.sel_pitch, 0, 127));
        var added: usize = 0;
        for (paths.items) |p| {
            if (!isAudioPath(p)) continue;
            if (app.kitLayerAddSampler(ke.instrument, pitch, p)) added += 1;
        }
        if (added > 0) {
            app.commitHistory("拖入采样层");
            app.setToastWith("已向垫 {d} 添加 {d} 个采样层", .{ pitch, added });
        } else {
            app.setToastWith("添加失败（非音频文件 / 层数已满：槽位 {d} / 采样读不出来）", .{audio.kit_max_layers});
        }
        return;
    }
    const hit = view_playlist.hitAt(app, px, py) orelse {
        const n = dropAsStyles(app, paths.items);
        if (n > 0) app.setToastWith("已导入 {d} 个音频样式（拖到播放列表网格内可直接放片段）", .{n});
        return;
    };
    var track = hit.track;
    var created: usize = 0;
    var last_style: ?i32 = null;
    app.clearClipSelection(); // 新放入的片段成为选区（用户拍板：选择跟随）
    for (paths.items) |p| {
        const st = createAudioStyle(app, p) orelse continue;
        last_style = st;
        if (app.audioClipAdd(st, track, hit.step)) |ci| {
            if (ci < app.clips.items.len) app.clips.items[ci].selected = true;
        }
        created += 1;
        track += 1; // 多文件：依次放到下面的轨道（用户拍板）
    }
    if (created == 0) return;
    app.sel.track = hit.track; // 选择跟随：当前轨道 = 落点轨道
    // 样式面板自动切到「音频」页，并选中本次最后导入的样式
    app.panels.patterns_tab_audio = true;
    if (last_style) |s| app.audio_style_sel = s;
    app.commitHistory("拖入音频片段");
    app.setToastWith("已在 Track {d} · 第 {d} 步放入 {d} 个音频片段", .{ hit.track + 1, hit.step, created });
}

/// 鼓垫采样：加载/更换（layer = null → 新增采样器层）
/// 鼓垫采样：选文件（**命令**）；`layer = null` → 新增采样器层
fn loadSampleDialog(app: *App, win: *window.Window, instrument: i32, pitch: u8, layer: ?usize) void {
    _ = win;
    app.requestPick(.{
        .kind = .open,
        .use_ = .{ .load_sample = .{ .instrument = instrument, .pitch = pitch, .layer = layer } },
        .title = "加载采样音频",
        .filter = filedialog.audio_filter,
    });
}

/// SF2 乐器面板「浏览…」：选音色库文件
fn pickSf2File(app: *App, index: usize) void {
    if (index >= app.instruments.items.len) return;
    app.requestPick(.{
        .kind = .open,
        .use_ = .{ .sf2_file = .{ .index = index } },
        .title = "选择 SF2 音色库",
        .filter = filedialog.sf2_filter,
        .start_dir = app.instruments.items[index].sf2Path(),
    });
}

/// 选到音色库文件：写入路径 → 提交历史 → 帧末惰性加载（`syncSf2Instruments`）
fn applySf2Path(app: *App, index: usize, path: []const u8) void {
    if (index >= app.instruments.items.len) return;
    const inst = &app.instruments.items[index];
    if (inst.kind != .sf2) return;
    app.sf2Detach(index); // 换库：旧引用/表释放
    inst.setSf2Path(path);
    inst.sf2_bank = 0;
    inst.sf2_program = 0;
    // 未扫描过的手选库：顺手登记进缓存（左栏立刻出现这一行）
    rememberSf2Font(app, path);
    app.commitHistory("选择 SF2 音色库");
}

/// 把选到的采样装到鼓垫（换采样 / 新增层）
/// 注：两者现在都是**异步**的（采样解码在 worker 上）——返回 true 只代表“已接受，导入中”。
fn applySamplePath(app: *App, instrument: i32, pitch: u8, layer: ?usize, path: []const u8) void {
    if (layer) |li| {
        if (app.kitSamplerSetSample(instrument, pitch, li, path)) {
            app.commitHistory("更换采样");
            app.setToast("正在导入采样…（完成后自动生效）");
        } else {
            app.setToast("采样加载失败（格式不支持/文件过大）");
        }
    } else {
        if (app.kitLayerAddSampler(instrument, pitch, path)) {
            app.commitHistory("添加采样层");
            app.setToast("已添加采样层（后台导入中）— 层行 [编辑] 打开采样器窗口");
        } else {
            app.setToastWith("添加失败（层数已满：槽位 {d} / 采样读不出来）", .{audio.kit_max_layers});
        }
    }
}

fn relocateInstrumentDialog(app: *App, win: *window.Window, ii: usize) void {
    _ = win;
    // SF2 乐器：选音色库（.sf2）；VST3：选插件（.vst3）
    const is_sf2 = ii < app.instruments.items.len and app.instruments.items[ii].kind == .sf2;
    app.requestPick(if (is_sf2)
        .{ .kind = .open, .use_ = .{ .sf2_file = .{ .index = ii } }, .title = "重新定位 SF2 音色库", .filter = filedialog.sf2_filter }
    else
        .{ .kind = .open, .use_ = .{ .relocate_instrument = .{ .index = ii } }, .title = "重新定位 VST3 乐器插件", .filter = filedialog.vst3_filter });
}

fn relocateEffectDialog(app: *App, win: *window.Window, ch: usize, slot: usize) void {
    _ = win;
    app.requestPick(.{ .kind = .open, .use_ = .{ .relocate_effect = .{ .ch = ch, .slot = slot } }, .title = "重新定位 VST3 效果器插件", .filter = filedialog.vst3_filter });
}

const scan_no_window: u32 = 0x0800_0000;
const still_active: u32 = 259; // STILL_ACTIVE
/// 看门狗：约 15s（@120fps）无新进度 → 杬掉 worker（防被外部弹框卡死）
const scan_watchdog_frames: u32 = 1800;

const STARTUPINFOW = extern struct {
    cb: u32 = 0,
    lpReserved: ?[*:0]u16 = null,
    lpDesktop: ?[*:0]u16 = null,
    lpTitle: ?[*:0]u16 = null,
    dwX: u32 = 0,
    dwY: u32 = 0,
    dwXSize: u32 = 0,
    dwYSize: u32 = 0,
    dwXCountChars: u32 = 0,
    dwYCountChars: u32 = 0,
    dwFillAttribute: u32 = 0,
    dwFlags: u32 = 0,
    wShowWindow: u16 = 0,
    cbReserved2: u16 = 0,
    lpReserved2: ?[*]u8 = null,
    hStdInput: ?*anyopaque = null,
    hStdOutput: ?*anyopaque = null,
    hStdError: ?*anyopaque = null,
};
const PROCESS_INFORMATION = extern struct {
    hProcess: ?*anyopaque = null,
    hThread: ?*anyopaque = null,
    dwProcessId: u32 = 0,
    dwThreadId: u32 = 0,
};
extern "kernel32" fn CreateProcessW(
    lpApplicationName: ?[*:0]const u16,
    lpCommandLine: ?[*:0]u16,
    lpProcessAttributes: ?*anyopaque,
    lpThreadAttributes: ?*anyopaque,
    bInheritHandles: i32,
    dwCreationFlags: u32,
    lpEnvironment: ?*anyopaque,
    lpCurrentDirectory: ?[*:0]const u16,
    lpStartupInfo: *STARTUPINFOW,
    lpProcessInformation: *PROCESS_INFORMATION,
) callconv(win_cc) i32;
extern "kernel32" fn GetExitCodeProcess(*anyopaque, *u32) callconv(win_cc) i32;
extern "kernel32" fn TerminateProcess(*anyopaque, u32) callconv(win_cc) i32;
extern "kernel32" fn CloseHandle(*anyopaque) callconv(win_cc) i32;

fn appendUtf16(list: *std.ArrayListUnmanaged(u16), alloc: std.mem.Allocator, s: []const u8) !void {
    if (s.len == 0) return;
    const need = try std.unicode.calcUtf16LeLen(s);
    const old = list.items.len;
    try list.resize(alloc, old + need);
    _ = try std.unicode.utf8ToUtf16Le(list.items[old..], s);
}

fn appendUtf16Quoted(list: *std.ArrayListUnmanaged(u16), alloc: std.mem.Allocator, s: []const u8) !void {
    try list.append(alloc, '"');
    try appendUtf16(list, alloc, s);
    try list.append(alloc, '"');
}

/// 「开始扫描」：spawn **自身 exe**（`Sawdust.exe --vst-scan --jsonl <数据目录>/scan_tmp.jsonl <根...>`）。
/// 根 = 启用的文件夹 + 单文件；路径全部加引号（Program Files 含空格）。
fn startPluginScan(app: *App, io: std.Io) void {
    const pm = &app.plugin_mgr;
    if (pm.scanning) return;
    // 音色库（.sf2）：同一套文件夹/单文件，**顺带**扫（增量、不阻塞 UI）
    startSf2Scan(app);
    const cfg = if (app.plugin_cfg) |*c| c else return;

    var roots: std.ArrayListUnmanaged([]const u8) = .empty;
    defer roots.deinit(app.allocator);
    for (cfg.folders.items) |f| {
        if (f.enabled and f.path.len > 0) roots.append(app.allocator, f.path) catch {};
    }
    for (cfg.files.items) |p| {
        if (p.len > 0) roots.append(app.allocator, p) catch {};
    }
    // 清掉上一轮残留（含容量），避免重复扫描越占越多（空目录分支也要能安全收尾）
    clearScanQueue(app);
    if (roots.items.len == 0) {
        pm.scan_next = 0;
        pm.scan_crashes = 0;
        pm.scan_discard = false;
        pm.scan_out_len = 0;
        finishPluginScan(app, io, 0); // 仍收尾：剔除旧缓存里已消失的条目
        app.setToast("没有可扫描的文件夹/文件——请先添加");
        return;
    }

    // **先发现候选**（纯目录遍历，不加载任何插件），再**逐个模块**起 worker。
    // 为什么一个模块一个进程：坏插件（实测 AIDA-X 在 getFactoryInfo 里崩）会把 worker 打死；
    // 一进程扫全部时，它后面的插件全扫不到、前面的结果也会被覆盖 → 用户看到"插件全没了"。
    {
        var cands: std.ArrayListUnmanaged(vst_scan_mod.Candidate) = .empty;
        defer vst_scan_mod.freeCandidates(app.allocator, &cands);
        for (roots.items) |r| vst_scan_mod.discover(io, app.allocator, r, &cands) catch {};
        for (cands.items) |c| {
            // 存**包根**（c.path）而不是模块（c.dll）：缓存里的 path 是"插件身份"的一部分，
            // 自愈的"包名兜底"要靠它（曾经存 dll → path 变成 xxx.so → 兜底永远不匹配）。
            const dup = app.allocator.dupe(u8, c.path) catch continue;
            pm.scan_mods.append(app.allocator, dup) catch app.allocator.free(dup);
        }
    }
    if (pm.scan_mods.items.len == 0) {
        // 没扫到 .vst3 不算错：音色库可能已经开扫了（结果列表照样会出 [音色库] 行）。
        // 但**仍要走一遍扫描收尾**：与旧缓存合并后调用 `dropMissingFiles`，剔除磁盘上
        // 已不存在的旧条目（典型：data 目录从 Windows 拷到 Linux，旧缓存里的 C:\ 路径
        // 永远扫不到也永远不消失）。空结果时走 `finishPluginScan` 同样会保存缓存并刷新预设分类。
        pm.scan_next = 0;
        pm.scan_crashes = 0;
        pm.scan_discard = false;
        pm.scan_out_len = 0;
        finishPluginScan(app, io, 0);
        return;
    }
    pm.scan_next = 0;
    pm.scan_json.clearRetainingCapacity();
    pm.scan_crashes = 0;
    pm.scan_discard = false;
    app.setToastWith("插件扫描开始（{d} 个模块）…（可手动取消）", .{pm.scan_mods.items.len});
    spawnNextScanWorker(app, io);
}

// ───────────── 音色库（.sf2）：增量扫描 / 应用 ─────────────
//
// 设计（用户拍板，`docs/sf2.md` §9）：**扫描发现复用插件管理器的那一套**——
// 同一个"扫描文件夹"列表、同一个「开始扫描」按钮、同一份结果列表（加 `[音色库]` 标签）。
// 音色库只额外需要一份**元数据缓存**（`soundfonts_cache.json`），配置不用另开。
// 解析走 `sf2.parseMeta`（只读 RIFF 头 + INFO + sdta 子块头 + pdta），分帧增量做。

/// 开始一轮音色库扫描：**只做目录发现**（纯遍历，很快），解析交给 `pumpSf2Scan` 分帧做。
fn startSf2Scan(app: *App) void {
    if (app.sf2_scan != null) return; // 已在扫
    const cfg = if (app.plugin_cfg) |*c| c else return; // 与 VST3 共用文件夹/单文件
    var scan = soundfont_db.Scan{ .prev = if (app.sf2_lib) |*c| c else null };
    soundfont_db.discoverAll(app.io orelse return, app.allocator, cfg.folders.items, cfg.files.items, &scan.queue);
    if (scan.queue.items.len == 0) {
        scan.deinit(app.allocator);
        // ⚠ **空结果也必须落盘**：以前这里直接 return，于是“把字体文件删光后再扫描”
        // 永远不会走收尾逻辑（`setFonts`/`dropMissing`/`save`）——旧条目会变成**幽灵库**，
        // 一直留在缓存和结果列表里，直到下次扫到新文件才被覆盖（实测）。
        const io = app.io orelse return;
        if (app.sf2_lib) |*lib| {
            lib.setFonts(&[_]soundfont_db.Font{});
            lib.scanned_at = plugin_db.unixTime();
            _ = lib.dropMissing(io);
            if (pluginDataRoot(app)) |pdr| lib.save(io, pdr) catch {};
            app.sf2_lib_dirty = true;
        }
        // 扫到了新文件 → 对失败目标各试一次（替代以前的定时重试）
        if (app.sf2RetryFailed(io) > 0) app.setToast("已根据扫描结果重新定位音色库");
        app.setToast("音色库扫描完成：0 本（扫描文件夹里没有 .sf2）");
        return; // 没扫到不算错误（管理器里可能只关心插件）
    }
    app.sf2_scan = scan;
}

/// 帧末推进音色库扫描（每帧 2 本；扫完 → 存缓存 + 刷新预设库分类）
fn pumpSf2Scan(app: *App, io: std.Io) void {
    const s = if (app.sf2_scan) |*sp| sp else return;
    const more = s.step(io, app.allocator, 2);
    if (more) return;
    // 收尾：结果进缓存（深拷）→ 剔掉消失的文件 → 落盘 → 刷新左栏分类
    if (app.sf2_lib) |*lib| {
        lib.setFonts(s.fonts.items);
        lib.scanned_at = plugin_db.unixTime();
        const n_ok = lib.okCount();
        const n_err = lib.errCount();
        _ = lib.dropMissing(io);
        if (pluginDataRoot(app)) |pdr| lib.save(io, pdr) catch {};
        app.sf2_lib_dirty = true;
        if (n_ok + n_err > 0) {
            app.setToastWith("音色库扫描完成：{d} 本可用{s}", .{
                n_ok,
                if (n_err > 0) "（部分文件读不了，见结果列表）" else "",
            });
        }
        // ⚠ **必须在 setFonts 之后**：自愈要在**新**的扫描结果里找指纹。
        // （以前只写在“扫描队列为空”那个分支里 → 扫出了新文件反而不自愈，实测 bug）
        if (app.sf2RetryFailed(io) > 0) app.setToast("已根据扫描结果重新定位音色库");
    }
    s.deinit(app.allocator);
    app.sf2_scan = null;
}

/// 取消音色库扫描（丢弃本轮结果，与 VST3 的"取消"一致）
fn cancelSf2Scan(app: *App) void {
    if (app.sf2_scan) |*s| s.deinit(app.allocator);
    app.sf2_scan = null;
}

/// 面板「浏览…」选到的库没扫描过 → 顺手补一条进缓存，左栏立刻出现这一行
fn rememberSf2Font(app: *App, path: []const u8) void {
    if (app.sf2LibFind(path) != null) return;
    const lib = if (app.sf2_lib) |*c| c else return;
    const f = soundfont_db.loadFontMeta(app.io orelse return, app.allocator, path) catch return;
    var list: [1]soundfont_db.Font = .{f};
    defer soundfont_db.freeFont(app.allocator, &list[0]);
    const old = lib.fonts;
    const merged = app.allocator.alloc(soundfont_db.Font, old.len + 1) catch return;
    defer app.allocator.free(merged);
    @memcpy(merged[0..old.len], old);
    merged[old.len] = list[0];
    lib.setFonts(merged);
    app.sf2_lib_dirty = true;
}
/// 清掉扫描队列（收尾/取消时）
fn clearScanQueue(app: *App) void {
    const pm = &app.plugin_mgr;
    for (pm.scan_mods.items) |m| app.allocator.free(m);
    // **deinit 而不是 clearRetainingCapacity**：后者会长期占着峰值容量
    // （`scan_json` 累积整批 JSONL，扫完还攥着几 MB 不放 —— 实测泄漏报告就是这么来的）
    pm.scan_mods.deinit(app.allocator);
    pm.scan_mods = .empty;
    pm.scan_json.deinit(app.allocator);
    pm.scan_json = .empty;
    pm.scan_next = 0;
    pm.scan_crashes = 0;
}

/// JSON 字符串内部的转义（只处理 `"` 与 `\\`，路径足够）
fn appendJsonInner(list: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, text: []const u8) void {
    for (text) |ch| switch (ch) {
        '"' => list.appendSlice(a, "\\\"") catch {},
        '\\' => list.appendSlice(a, "\\\\") catch {},
        else => list.append(a, ch) catch {},
    };
}

/// 起**下一个模块**的扫描 worker；队列跑完 → 收尾。
fn spawnNextScanWorker(app: *App, io: std.Io) void {
    const pm = &app.plugin_mgr;
    if (pm.scan_next >= pm.scan_mods.items.len) {
        finishPluginScan(app, io, 0);
        return;
    }
    const root = pluginDataRoot(app) orelse {
        pm.scanning = false;
        return;
    };
    var exe_buf: [1200]u8 = undefined;
    const exe_path = selfExePath(app.allocator, &exe_buf);
    if (exe_path.len == 0) {
        app.setToast("无法定位程序路径");
        pm.scanning = false;
        return;
    }
    var out_buf: [640]u8 = undefined;
    const out_path = std.fmt.bufPrint(&out_buf, "{s}/scan_tmp.jsonl", .{root}) catch {
        pm.scanning = false;
        return;
    };
    std.Io.Dir.cwd().createDirPath(io, root) catch {};
    std.Io.Dir.cwd().deleteFile(io, out_path) catch {};
    const mod = pm.scan_mods.items[pm.scan_next];

    if (comptime builtin.os.tag != .windows) {
        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(app.allocator);
        argv.append(app.allocator, exe_path) catch return;
        argv.append(app.allocator, "--vst-scan") catch return;
        argv.append(app.allocator, "--jsonl") catch return;
        argv.append(app.allocator, out_path) catch return;
        argv.append(app.allocator, mod) catch return;
        const child = std.process.spawn(port_io.blocking(), .{
            .argv = argv.items,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .create_no_window = true,
        }) catch {
            app.setToast("无法启动扫描进程（自身 exe 自举失败）");
            pm.scanning = false;
            return;
        };
        pm.scan_child = child;
    } else {
        var cmd: std.ArrayListUnmanaged(u16) = .empty;
        defer cmd.deinit(app.allocator);
        appendUtf16Quoted(&cmd, app.allocator, exe_path) catch return;
        appendUtf16(&cmd, app.allocator, " --vst-scan --jsonl ") catch return;
        appendUtf16Quoted(&cmd, app.allocator, out_path) catch return;
        appendUtf16(&cmd, app.allocator, " ") catch return;
        appendUtf16Quoted(&cmd, app.allocator, mod) catch return;
        const cmd_z = cmd.toOwnedSliceSentinel(app.allocator, 0) catch return;
        defer app.allocator.free(cmd_z);
        var si = STARTUPINFOW{ .cb = @sizeOf(STARTUPINFOW) };
        var pi = PROCESS_INFORMATION{};
        if (CreateProcessW(null, cmd_z.ptr, null, null, 0, scan_no_window, null, null, &si, &pi) == 0) {
            app.setToast("无法启动扫描进程（自身 exe 自举失败）");
            pm.scanning = false;
            return;
        }
        if (pi.hThread) |h| _ = CloseHandle(h);
        pm.scan_handle = pi.hProcess;
    }

    pm.scanning = true;
    pm.scan_ok = 0;
    pm.scan_err = 0;
    pm.scan_total = 1;
    pm.scan_current_len = 0;
    pm.scan_frame = 0;
    pm.scan_idle = 0;
    const n = @min(out_path.len, pm.scan_out_buf.len);
    @memcpy(pm.scan_out_buf[0..n], out_path[0..n]);
    pm.scan_out_len = n;
}

/// 「取消扫描」：置丢弃标记 + 杀 worker（收尾在 `pollPluginScan`——统一出口）
fn cancelPluginScan(app: *App) void {
    const pm = &app.plugin_mgr;
    if (!pm.scanning) return;
    pm.scan_discard = true; // 用户取消：保留旧缓存，不落部分结果
    killScanWorker(pm, 1);
    app.setToast("扫描已取消");
}

/// 每帧帧末：读进度（每 8 帧）+ 看门狗 + 退出检测
fn pollPluginScan(app: *App, io: std.Io) void {
    const pm = &app.plugin_mgr;
    if (!pm.scanning) return;
    pm.scan_frame +%= 1;
    if (pm.scan_frame % 8 == 0) {
        const path = pm.scan_out_buf[0..pm.scan_out_len];
        if (std.Io.Dir.cwd().readFileAlloc(io, path, app.allocator, .limited(64 * 1024 * 1024))) |data| {
            defer app.allocator.free(data);
            if (updateScanProgress(pm, data)) pm.scan_idle = 0 else pm.scan_idle +%= 8;
        } else |_| {
            pm.scan_idle +%= 8;
        }
    }
    if (pm.scan_idle > scan_watchdog_frames) {
        pm.scan_idle = 0;
        killScanWorker(pm, 2);
        app.setToast("扫描进程长时间无响应，已强行结束（保留部分结果）");
    }
    if (scanWorkerExitCode(pm)) |code| {
        finishPluginScan(app, io, code);
    }
}

test "main: 扫描 worker 的非阻塞回收机制（spawn + waitpid(NOHANG) + 退出码）" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = port_io.blocking();

    // 与 `startPluginScan` 完全同款：忽略 stdio 起子进程，然后每帧非阻塞回收
    const child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exit 7" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    var ch = child;
    const pid: i32 = @intCast(ch.id.?);

    var status: i32 = 0;
    var spins: usize = 0;
    while (true) : (spins += 1) {
        const r = std.os.linux.waitpid(pid, &status, std.os.linux.W.NOHANG);
        if (r == @as(usize, @bitCast(@as(isize, pid)))) break;
        if (spins > 3000) return error.Timeout;
        std.Io.sleep(io, .fromNanoseconds(2 * std.time.ns_per_ms), .awake) catch {}; // 模拟"每帧轮询"
    }
    ch.id = null;

    const st: u32 = @bitCast(status);
    try std.testing.expectEqual(@as(u32, 0), st & 0x7f); // 正常退出
    try std.testing.expectEqual(@as(u32, 7), (st >> 8) & 0xff); // 退出码原样带回
}

/// 从 JSONL 文本重数进度（oi/err/总数/当前路径）；返回是否有变化（看门狗用）
fn updateScanProgress(pm: *@import("app.zig").PluginMgrWindow, data: []const u8) bool {
    var ok: usize = 0;
    var err: usize = 0;
    var total: usize = 0;
    var last_start: []const u8 = "";
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "{\"t\":\"begin\"")) {
            if (std.mem.indexOf(u8, line, "\"n\":")) |i| {
                const rest = line[i + 4 ..];
                const end = std.mem.indexOfAny(u8, rest, "},") orelse rest.len;
                total = std.fmt.parseInt(usize, std.mem.trim(u8, rest[0..end], " "), 10) catch 0;
            }
        } else if (std.mem.startsWith(u8, line, "{\"t\":\"start\"")) {
            if (std.mem.indexOf(u8, line, "\"path\":\"")) |i| {
                const rest = line[i + 8 ..];
                const end = std.mem.indexOfScalar(u8, rest, '"') orelse rest.len;
                last_start = rest[0..end];
            }
        } else if (std.mem.startsWith(u8, line, "{\"t\":\"ok\"")) {
            ok += 1;
        } else if (std.mem.startsWith(u8, line, "{\"t\":\"err\"")) {
            err += 1;
        }
    }
    var changed = pm.scan_ok != ok or pm.scan_err != err or pm.scan_total != total;
    pm.scan_ok = ok;
    pm.scan_err = err;
    pm.scan_total = total;
    // 当前路径：轻量还原 JSON 转义（`\\` → `\`、`\"` → `"`）供显示
    if (last_start.len > 0) {
        var tmp: [260]u8 = undefined;
        var n: usize = 0;
        var j: usize = 0;
        while (j < last_start.len and n < tmp.len) : (j += 1) {
            if (last_start[j] == '\\' and j + 1 < last_start.len and
                (last_start[j + 1] == '\\' or last_start[j + 1] == '"'))
            {
                tmp[n] = last_start[j + 1];
                n += 1;
                j += 1;
                continue;
            }
            tmp[n] = last_start[j];
            n += 1;
        }
        if (!std.mem.eql(u8, tmp[0..n], pm.scan_current_buf[0..pm.scan_current_len])) changed = true;
        @memcpy(pm.scan_current_buf[0..n], tmp[0..n]);
        pm.scan_current_len = n;
    }
    return changed;
}

/// 扫描收尾：句柄回收 → 解析 JSONL → 存缓存并换入 → toast。
/// 用户取消（`scan_discard`）→ 只清进度文件，保留旧缓存；崩溃/看门狗杀 →
/// 保留部分结果（孤立 start → `crashed_after` 在管理器里红字提示）。
fn finishPluginScan(app: *App, io: std.Io, exit_code: u32) void {
    const pm = &app.plugin_mgr;
    if (comptime builtin.os.tag == .windows) {
        if (pm.scan_handle) |h| {
            _ = CloseHandle(h);
            pm.scan_handle = null;
        }
    } else {
        if (pm.scan_child) |*ch| ch.id = null; // 已 waitpid 回收，只清标记
        pm.scan_child = null;
    }
    pm.scanning = false;
    pm.scan_current_len = 0;
    const path = pm.scan_out_buf[0..pm.scan_out_len];

    // 取消：整次扫描作废（保留旧缓存）
    if (pm.scan_discard) {
        pm.scan_discard = false;
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
        clearScanQueue(app);
        return;
    }

    const cur_mod: []const u8 = if (pm.scan_next < pm.scan_mods.items.len) pm.scan_mods.items[pm.scan_next] else "";

    // 把**本次 worker** 的 ok/err 行并入累积缓冲；没有结果行 = 崩在这个模块上
    var got_result = false;
    if (std.Io.Dir.cwd().readFileAlloc(io, path, app.allocator, .limited(16 * 1024 * 1024))) |data| {
        defer app.allocator.free(data);
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            if (std.mem.startsWith(u8, line, "{\"t\":\"ok\"") or std.mem.startsWith(u8, line, "{\"t\":\"err\"")) {
                got_result = true;
                pm.scan_json.appendSlice(app.allocator, line) catch {};
                pm.scan_json.append(app.allocator, '\n') catch {};
            }
        }
    } else |_| {}
    if (!got_result and cur_mod.len > 0) {
        // 崩溃：补一条 err（让管理器里显示"失败"而不是凭空消失）
        pm.scan_crashes += 1;
        var line: std.ArrayListUnmanaged(u8) = .empty;
        defer line.deinit(app.allocator);
        line.appendSlice(app.allocator, "{\"t\":\"err\",\"path\":\"") catch {};
        appendJsonInner(&line, app.allocator, cur_mod);
        line.appendSlice(app.allocator, "\",\"dll\":\"") catch {};
        appendJsonInner(&line, app.allocator, cur_mod);
        line.appendSlice(app.allocator, "\",\"error\":\"WorkerCrashed\"}\n") catch {};
        pm.scan_json.appendSlice(app.allocator, line.items) catch {};
    }
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
    pm.scan_next += 1;

    // 还有模块 → 继续下一个（崩溃不影响后续）
    if (pm.scan_next < pm.scan_mods.items.len) {
        spawnNextScanWorker(app, io);
        return;
    }

    // ── 全部跑完：解析累积结果 → 与旧缓存合并 → 存盘 ──
    const root = pluginDataRoot(app) orelse {
        clearScanQueue(app);
        return;
    };
    var c = plugin_db.Cache.parseJsonl(app.allocator, pm.scan_json.items);
    c.scanned_at = plugin_db.unixTime();
    c.completed = true;
    if (app.plugin_cache) |*old| c.mergeMissingFrom(old);
    // 已从磁盘消失（挪走/删掉）的条目直接剔掉——否则列表里会长期挂“[未知]”幽灵行
    const dropped = c.dropMissingFiles(io);
    c.save(io, root) catch app.setToast("扫描缓存保存失败");
    if (app.plugin_cache) |*old| old.deinit();
    app.plugin_cache = c;
    scanPresets(app, io); // 缓存变化 → 合成 VST3 分类立即进预设面板
    const cache = &app.plugin_cache.?;
    if (pm.scan_crashes > 0) {
        app.setToastWith("扫描完成：可用 {d} · 失败 {d}（{d} 个插件使扫描进程崩溃，已跳过）", .{
            cache.okCount(), cache.errCount(), pm.scan_crashes,
        });
    } else if (dropped > 0) {
        app.setToastWith("扫描完成：可用 {d} · 失败 {d}（清理了 {d} 个已消失的条目）", .{ cache.okCount(), cache.errCount(), dropped });
    } else {
        app.setToastWith("扫描完成：可用 {d} · 失败 {d}", .{ cache.okCount(), cache.errCount() });
    }
    clearScanQueue(app);
    // 重绑定自愈：失败槽按记录的 CID 匹配到扫描到的新路径（只碰失败槽；同路径不动）
    const healed = app.reboundFailedPluginSlots(io);
    if (healed > 0) app.setToastWith("已自动重新定位 {d} 个失败插件（扫描找到新路径）", .{healed});
    _ = exit_code;
}

/// 读设置文件（缺失/损坏 → null = 全默认）。**必须在字体/音频初始化之前调用**。
fn loadSettingsRaw(allocator: std.mem.Allocator, io: std.Io, data_root: []const u8) ?std.json.Parsed(persist.Settings) {
    if (data_root.len == 0) return null;
    var pb: [1024]u8 = undefined;
    const spath = std.fmt.bufPrint(&pb, "{s}/settings.json", .{data_root}) catch return null;
    const data = std.Io.Dir.cwd().readFileAlloc(io, spath, allocator, .unlimited) catch return null;
    defer allocator.free(data);
    return persist.settingsFromJson(allocator, data) catch null;
}

/// 把设置装填进 App（启动时一次）。“启动打开上次工程”走既有
/// `pending_open_path` 机制（首帧末自动执行；启动时 dirty=false 无确认弹窗）。
fn loadSettings(app: *App, st: persist.Settings) void {
    app.settings_open_last = st.open_last;
    app.fps_limit = std.math.clamp(st.fps, 30, 360);
    // 闲置随最高削峰（正常来源走设置页联动；这里兜底手改 settings.json 的情况）
    app.fps_idle = std.math.clamp(st.fps_idle, 30, app.fps_limit);
    app.setMonitorBufferMs(audio_pref.sanitizeMonitorMs(st.monitor_buffer_ms));
    app.ui_scale_auto = st.ui_scale_auto;
    app.ui_scale = std.math.clamp(st.ui_scale, dpi.min_scale, dpi.max_scale);
    app.setFontPath(st.font_path);
    app.font_dirty = false; // 启动时字体已按设置加载过，不必重建
    app.metronome_on = st.metronome;
    // 网格最小间距（手改 settings.json 超范围 → 钳回 1..64；**不检查顺序**，反序是合法的）
    app.grid_min_px_snap = st.grid_min_px_snap;
    app.grid_min_px_beat = st.grid_min_px_beat;
    app.grid_min_px_bar = st.grid_min_px_bar;
    util.clampGridThresh(&app.grid_min_px_snap, &app.grid_min_px_beat, &app.grid_min_px_bar);
    if (st.open_last and st.last_project.len > 0) app.setPendingOpen(st.last_project);
}

test "main: SF2 音色库行——扫出的库成为左栏分类，点音色一步建乐器并命名" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(@import("app.zig").default_mixer_channels);

    // 假缓存：一本库、两个音色（与真实扫描产物同形）
    {
        var lib = soundfont_db.Cache{ .arena = std.heap.ArenaAllocator.init(alloc) };
        const progs_tmp = try alloc.alloc(soundfont_db.Program, 2);
        defer alloc.free(progs_tmp);
        progs_tmp[0] = .{ .bank = 0, .preset = 0, .name = try alloc.dupe(u8, "Grand Piano") };
        defer alloc.free(progs_tmp[0].name);
        progs_tmp[1] = .{ .bank = 0, .preset = 40, .name = try alloc.dupe(u8, "Violin") };
        defer alloc.free(progs_tmp[1].name);
        const fonts_tmp = try alloc.alloc(soundfont_db.Font, 1);
        defer alloc.free(fonts_tmp);
        fonts_tmp[0] = .{ .path = try alloc.dupe(u8, "/sf2/Timbres.sf2"), .name = try alloc.dupe(u8, "Timbres"), .programs = progs_tmp };
        defer alloc.free(fonts_tmp[0].path);
        defer alloc.free(fonts_tmp[0].name);
        lib.setFonts(fonts_tmp); // 深拷进 lib 自己的 arena
        app.sf2_lib = lib; // 所有权移交给 App
    }

    // 库行进左栏（分类 id = `sf2:<路径>`，label = 库名）
    app.appendSf2LibraryCategories();
    var cat: ?usize = null;
    for (app.preset_lib.categories.items, 0..) |c, i| {
        if (c.sf2_font != null) {
            cat = i;
            try std.testing.expectEqualStrings("Timbres", app.presetCategoryLabel(c.name));
            try std.testing.expect(app.presetCategoryRelevant(.create_instrument, c.name));
            try std.testing.expect(app.presetCategorySelectable(.create_instrument, c.name));
            try std.testing.expect(!app.presetCategoryRelevant(.{ .create_effect = 0 }, c.name));
        }
    }
    const ci = cat orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("/sf2/Timbres.sf2", app.preset_lib.categories.items[ci].sf2_font.?);

    // 单击第二个音色 → 建乐器并加载（bank 0 / program 40），名字 = `音色名（库名）`
    const before = app.instruments.items.len;
    applySf2Choice(&app, .create_instrument, ci, .{ .sf2_program = 1 });
    try std.testing.expectEqual(before + 1, app.instruments.items.len);
    const inst = &app.instruments.items[app.instruments.items.len - 1];
    try std.testing.expectEqual(@import("model.zig").InstrumentKind.sf2, inst.kind);
    try std.testing.expectEqualStrings("/sf2/Timbres.sf2", inst.sf2Path());
    try std.testing.expectEqual(@as(u16, 0), inst.sf2_bank);
    try std.testing.expectEqual(@as(u16, 40), inst.sf2_program);
    try std.testing.expect(std.mem.indexOf(u8, inst.name, "Violin") != null);
    try std.testing.expect(std.mem.indexOf(u8, inst.name, "Timbres") != null);
}

test "main: 设置装载——闲置帧率钳回最高值；网格三层只钳范围、反序照用" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.deinitAll();
    // 手改 settings.json 出现 闲置(90) > 最高(60)：装载时钳回 60
    loadSettings(&app, .{ .fps = 60, .fps_idle = 90 });
    try std.testing.expectEqual(@as(i32, 60), app.fps_limit);
    try std.testing.expectEqual(@as(i32, 60), app.fps_idle);
    // 最高往上调不带动闲置（30 保持 30）
    loadSettings(&app, .{ .fps = 240, .fps_idle = 30 });
    try std.testing.expectEqual(@as(i32, 240), app.fps_limit);
    try std.testing.expectEqual(@as(i32, 30), app.fps_idle);

    // 网格三层：**反序也尊重**（用户手改 settings.json 写 40/8/8 就让它生效，不被“纠正”）；
    // 只钳范围（0 / 999 → 1 / 64）
    loadSettings(&app, .{ .grid_min_px_snap = 40, .grid_min_px_beat = 8, .grid_min_px_bar = 8 });
    try std.testing.expectEqual(@as(f32, 40), app.grid_min_px_snap);
    try std.testing.expectEqual(@as(f32, 8), app.grid_min_px_beat);
    try std.testing.expectEqual(@as(f32, 8), app.grid_min_px_bar);
    loadSettings(&app, .{ .grid_min_px_snap = 0, .grid_min_px_beat = 999, .grid_min_px_bar = 12 });
    try std.testing.expectEqual(util.grid_min_px_min, app.grid_min_px_snap);
    try std.testing.expectEqual(util.grid_min_px_max, app.grid_min_px_beat);
    try std.testing.expectEqual(@as(f32, 12), app.grid_min_px_bar);
}

/// 写入设置（静默失败；下一步变更会重试）。
/// **所有用户可见设置都在这里**（含音频后端/设备 — 早期在 `audio.txt`）。
fn saveSettings(app: *App, io: std.Io) void {
    const spath = settingsPath(app) orelse return;
    defer app.allocator.free(spath);
    const json = persist.settingsToJson(app.allocator, .{
        .open_last = app.settings_open_last,
        .fps = app.fps_limit,
        .fps_idle = app.fps_idle,
        .last_project = app.project_path orelse "",
        .ui_scale_auto = app.ui_scale_auto,
        .ui_scale = app.ui_scale,
        .audio_backend = audio_pref.backendToInt(audio_pref.current.backend),
        .audio_device = audio_pref.current.deviceName(),
        .audio_exclusive = audio_pref.current.exclusive,
        .audio_buffer_frames = @intCast(audio_pref.current.buffer_frames),
        .monitor_buffer_ms = @intCast(app.monitor_buffer_ms),
        .font_path = app.fontPath(),
        .metronome = app.metronome_on,
        .grid_min_px_snap = app.grid_min_px_snap,
        .grid_min_px_beat = app.grid_min_px_beat,
        .grid_min_px_bar = app.grid_min_px_bar,
    }) catch return;
    defer app.allocator.free(json);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = spath, .data = json }) catch return;
}

/// 备份名：`x.saw` → `x.bak.saw`（已存在 → `x.bak2.saw`…；无 `.saw` 后缀则追加 `.bak.saw`）
fn uniqueBackupPath(io: std.Io, path: []const u8, buf: []u8) ?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    const base = if (std.mem.endsWith(u8, path, ".saw")) path[0 .. path.len - 4] else path;
    var n: usize = 1;
    while (n < 1000) : (n += 1) {
        const cand = if (n == 1)
            std.fmt.bufPrint(buf, "{s}.bak.saw", .{base}) catch return null
        else
            std.fmt.bufPrint(buf, "{s}.bak{d}.saw", .{ base, n }) catch return null;
        if (cwd.access(io, cand, .{})) |_| {
            continue; // 已存在 → 下一个序号
        } else |_| {
            return cand; // 不存在 → 可用
        }
    }
    return null;
}

/// 执行旧档升级（弹窗确认后）：读 → 内存迁移（parseAuto 链）→ import →
/// 写 `.tmp` → 原件重命名 `.bak.saw`（碰撞加序号）→ `.tmp` 回原路径。
/// 危险窗口 = 两次相邻重命名之间；任一步失败 → 保留原件、清理 tmp、**弹窗**报错。
fn performUpgrade(app: *App, io: std.Io) void {
    const path = app.pending_upgrade_path orelse return;
    const cwd = std.Io.Dir.cwd();

    const data = cwd.readFileAlloc(io, path, app.allocator, .unlimited) catch |e| {
        app.setNotice("升级失败：读取文件失败（{s}）。\n原文件未改动。", .{@errorName(e)});
        app.clearPendingUpgrade();
        return;
    };
    defer app.allocator.free(data);

    var parsed = persist.parseAuto(app.allocator, data) catch |e| {
        app.setNotice("升级失败：存档无法解析（{s}）。\n原文件未改动。", .{persist.parseErrorHint(e)});
        app.clearPendingUpgrade();
        return;
    };
    defer parsed.deinit();

    app.importProject(parsed.value);

    const project = app.exportProject() catch |e| {
        app.setNotice("升级失败：导出工程失败（{s}）。\n原文件未改动。", .{@errorName(e)});
        app.clearPendingUpgrade();
        return;
    };
    defer app.freeProject(project);
    const bytes = persist.toBinary(app.allocator, project) catch |e| {
        app.setNotice("升级失败：序列化失败（{s}）。\n原文件未改动。", .{@errorName(e)});
        app.clearPendingUpgrade();
        return;
    };
    defer app.allocator.free(bytes);

    // 1) 写 .tmp（同目录）
    var tmp_buf: [1080]u8 = undefined;
    const tmp_path = std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{path}) catch {
        app.setNotice("升级失败：路径过长。\n请把工程移到更短的路径下重试。", .{});
        app.clearPendingUpgrade();
        return;
    };
    cwd.writeFile(io, .{ .sub_path = tmp_path, .data = bytes }) catch |e| {
        app.setNotice("升级失败：写入临时文件失败（{s}）。\n原文件未改动（可能是目录不可写/磁盘满）。", .{@errorName(e)});
        app.clearPendingUpgrade();
        return;
    };
    // 2) 原件 → 备份名（重命名，不复制——危险窗口最小）
    var bak_buf: [1100]u8 = undefined;
    const bak = uniqueBackupPath(io, path, &bak_buf) orelse {
        cwd.deleteFile(io, tmp_path) catch {};
        app.setNotice("升级失败：无法确定备份文件名。\n原文件未改动。", .{});
        app.clearPendingUpgrade();
        return;
    };
    cwd.rename(path, cwd, bak, io) catch |e| {
        cwd.deleteFile(io, tmp_path) catch {};
        app.setNotice("升级失败：备份重命名失败（{s}）。\n原文件未改动。", .{@errorName(e)});
        app.clearPendingUpgrade();
        return;
    };
    // 3) .tmp → 原路径
    cwd.rename(tmp_path, cwd, path, io) catch |e| {
        // 尝试回滚（备份改回原名）；回滚失败则原文件仍在备份名下，不丢数据
        cwd.rename(bak, cwd, path, io) catch {};
        app.setNotice("升级失败：替换失败（{s}）。\n已尝试回滚；若原路径没了，看同目录的 .bak.saw。", .{@errorName(e)});
        app.clearPendingUpgrade();
        return;
    };

    app.setProjectPath(path);
    app.resetHistory("打开工程（已升级）");
    app.markSaved();
    app.setToastWith("已升级为 v{d} 并备份到 {s}", .{ persist.binary_version, bak });
    app.clearPendingUpgrade();
}

/// 安卓：把"界面长什么样"（哪些面板开着、在哪一页）写进 data/ui_state.txt。
/// 进程被杀后重启时先恢复工程、再套这层界面状态，用户才感觉"还是原来那屏"。
/// 内容跟上一次落盘的一样就直接跳过——每 2 秒调一次，白白写 flash 没必要。
var ui_state_prev: [96]u8 = @splat(0);
var ui_state_prev_len: usize = 0;

/// 安卓：删掉那份「防系统杀进程」的自动存档（`<data_root>/autosave.saw`）。
/// 正式存盘 / 打开了别的工程 / 新建 / 主动退出之后它都过期了——留着的话
/// 下次启动会拿旧快照把新状态盖掉，还误报「已恢复上次未保存的工程」。
fn clearAutosave(app: *App) void {
    if (comptime !builtin.abi.isAndroid()) return;
    const io = app.io orelse return;
    const root = app.dataRoot();
    if (root.len == 0) return;
    if (std.fmt.allocPrint(app.allocator, "{s}/autosave.saw", .{root})) |ap| {
        defer app.allocator.free(ap);
        std.Io.Dir.cwd().deleteFile(io, ap) catch {};
    } else |_| {}
}

fn saveUiState(allocator: std.mem.Allocator, io: std.Io, data_root: []const u8, app: *App) void {
    const up = std.fmt.allocPrint(allocator, "{s}/ui_state.txt", .{data_root}) catch return;
    defer allocator.free(up);
    var ubuf: [96]u8 = undefined;
    const txt = std.fmt.bufPrint(&ubuf, "step={d}\npiano={d}\nrack={d}\nmixer={d}\n", .{
        @intFromBool(app.step_seq_open),
        app.piano.pattern orelse -1,
        @intFromBool(app.rack.open),
        @intFromBool(app.mixer_win.open),
    }) catch return;
    if (txt.len == ui_state_prev_len and std.mem.eql(u8, txt, ui_state_prev[0..txt.len])) return;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = up, .data = txt }) catch return;
    @memcpy(ui_state_prev[0..txt.len], txt);
    ui_state_prev_len = txt.len;
}

/// 从指定路径加载并替换当前工程（失败时保留当前工程不变）
fn loadProjectFromPath(app: *App, io: std.Io, path: []const u8) void {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, app.allocator, .unlimited) catch |e| {
        app.setNotice("读取文件失败（{s}）。\n文件可能被占用、或路径已失效。", .{@errorName(e)});
        return;
    };
    defer app.allocator.free(data);

    // **只认二进制存档**（工程 JSON 通道已于 v9 删除）：
    // - 不是 SAWD magic → 旧 JSON 工程/随便一个文件 → **弹窗**说清楚怎么办；
    // - 版本 > 当前 → 拒绝（请换新版 Sawdust）；
    // - 版本 < 当前 → “备份并升级”弹窗（能兼容读 + 读入时 ×40，但保存后旧版打不开）。
    if (!std.mem.eql(u8, data[0..@min(data.len, persist.binary_magic.len)], persist.binary_magic)) {
        // 旧 JSON 工程（v1–v5）：读取通道已删，只能请用户拿旧版程序转一次
        if (persist.probeLegacyJsonVersion(app.allocator, data)) |jver| {
            app.setNotice(
                "存档版本过旧（旧版 JSON v{d}），本版已不支持打开。\n" ++
                    "请用旧版程序（V16–V18）打开并「另存为」.saw，\n再用本版打开。",
                .{jver},
            );
            return;
        }
        app.setNotice("这不是 Sawdust 工程文件。\n需要二进制 .saw 存档（旧版 JSON 工程需用 V16–V18 转换）。", .{});
        return;
    }
    if (persist.probeVersion(app.allocator, data)) |ver| {
        if (ver > persist.binary_version) {
            app.setNotice("存档版本过新（v{d}），本版打不开。\n请使用更新的 Sawdust。", .{ver});
            return;
        }
        if (ver < persist.binary_version) {
            app.setPendingUpgrade(path, ver);
            app.modal = .save_upgrade;
            app.modal_choice = null;
            return; // 等弹窗确认（performUpgrade）；取消 = 不打开
        }
    } else {
        app.setNotice("存档被截断（只有文件头），无法打开。\n文件可能拷贝/下载不完整。", .{});
        return;
    }

    const parsed = persist.parseAuto(app.allocator, data) catch |e| {
        app.setNotice("存档无法解析：{s}", .{persist.parseErrorHint(e)});
        return;
    };
    // 注意：**不再 defer parsed.deinit()** —— `beginProjectLoad` 接管所有权
    // （分帧加载，任务结束时释放）

    // 基准目录 = 工程目录（相对音频路径解析用）
    app.setBaseDirFromPath(path);
    // **异步加载**：只读文件头 + 入队，解码交给后台 worker（UI 线程全程不阻塞）
    app.beginProjectLoadAsync(parsed, path);
    // 安卓：打开了别的工程（或就是刚恢复的那份自动存档）→ 旧的自动存档作废
    clearAutosave(app);
}

/// MIDI 过滤器（描述\0通配\0…；与 project_filter 同格式）
pub const midi_filter = "MIDI 文件 (*.mid;*.midi)\x00*.mid;*.midi\x00所有文件 (*.*)\x00*.*\x00";

/// 导入 MIDI：选文件 → 解析 → 每个用到的通道建一个乐器 + 音符进新样式。
/// 导入**不替换**当前工程（追加）；有脏修改时提示先保存？——不拦截：
/// 导入是增量操作，不会丢数据。
fn importMidiWithDialog(app: *App, win: *window.Window, io: std.Io) void {
    _ = win;
    _ = io;
    app.requestPick(.{ .kind = .open, .use_ = .import_midi, .title = "导入 MIDI", .filter = midi_filter });
}

/// 导入 MIDI 的实际执行（对话框结果）
fn importMidiFromPath(app: *App, io: std.Io, path: []const u8) void {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, app.allocator, .unlimited) catch |e| {
        app.setToastWith("导入失败：读取失败（{s}）", .{@errorName(e)});
        return;
    };
    defer app.allocator.free(data);

    var parsed = midi.parse(app.allocator, data) catch |e| {
        app.setToastWith("导入失败：解析失败（{s}）", .{@errorName(e)});
        return;
    };
    defer parsed.deinit(app.allocator);

    // 新样式名 = **MIDI 文件名（去后缀）**，过长先截（按 UTF-8 边界，不切半个字）
    const base = std.fs.path.basename(path);
    const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| base[0..dot] else base;
    var name_buf: [64]u8 = undefined;
    const pat_name: []const u8 = blk: {
        if (stem.len <= name_buf.len) break :blk stem;
        var n: usize = name_buf.len;
        while (n > 0 and (stem[n] & 0xC0) == 0x80) n -= 1; // 退到码点边界
        @memcpy(name_buf[0..n], stem[0..n]);
        break :blk name_buf[0..n];
    };

    const r = app.importMidiNamed(&parsed, pat_name) catch |e| {
        if (e == error.EmptyMidi) {
            app.setToast("这个 MIDI 里没有任何音符");
        } else {
            app.setToastWith("导入失败：{s}", .{@errorName(e)});
        }
        return;
    };
    app.commitHistory("导入 MIDI"); // 一次性提交（导入是原子操作）

    const pat_label: []const u8 = app.pattern_items.items[@intCast(r.pattern)];
    if (r.skipped > 0) {
        app.setToastWith("已导入 {d} 个音符（{d} 个乐器，跳过 {d}）；样式「{s}」", .{ r.notes, r.instruments, r.skipped, pat_label });
    } else {
        app.setToastWith("已导入 {d} 个音符（{d} 个乐器）；样式「{s}」", .{ r.notes, r.instruments, pat_label });
    }
}

/// 导出 MIDI：全部片段按全局时间展开 → 写出文件。
fn exportMidiWithDialog(app: *App, win: *window.Window, io: std.Io) void {
    _ = win;
    _ = io;
    // 默认文件名：<工程名>.mid（未保存过的新工程 → song.mid）
    const S = struct {
        var buf: [300]u8 = undefined;
    };
    const default_name = blk: {
        if (app.project_path) |p| {
            const base = std.fs.path.basename(p);
            const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |i| base[0..i] else base;
            if (stem.len > 0 and stem.len < 290) break :blk std.fmt.bufPrint(&S.buf, "{s}.mid", .{stem}) catch "song.mid";
        }
        break :blk "song.mid";
    };
    app.requestPick(.{ .kind = .save, .use_ = .{ .export_midi = .{ .pattern = -1 } }, .title = "导出 MIDI", .filter = midi_filter, .default_name = default_name });
}

/// 导出 MIDI 的实际执行（对话框结果）
fn exportMidiToPath(app: *App, io: std.Io, path: []const u8) void {
    exportMidiCommon(app, io, path, -1); // -1 = 全部样式
}

/// MIDI 导出主体：`pattern` < 0 = 全部样式；否则只导出该样式。
/// 每 16 个**用到的**乐器一组、一组一个文件；只有一组时不加后缀。
fn exportMidiCommon(app: *App, io: std.Io, path: []const u8, pattern: i32) void {
    const rows = app.exportMidiUsedSlots(app.allocator, pattern) catch |e| {
        app.setToastWith("导出失败：收集乐器失败（{s}）", .{@errorName(e)});
        return;
    };
    defer app.allocator.free(rows);
    if (rows.len == 0) {
        app.setToast("没有可导出的音符（该范围内没有用到任何乐器）");
        return;
    }
    const groups = App.midiGroupCountFor(rows.len);
    var total: usize = 0;
    var written: usize = 0;
    var g: usize = 0;
    while (g < groups) : (g += 1) {
        const notes = app.exportMidiNotesForGroup(app.allocator, rows, g, pattern) catch |e| {
            app.setToastWith("导出失败：收集音符失败（{s}）", .{@errorName(e)});
            return;
        };
        defer app.allocator.free(notes);
        if (notes.len == 0) continue; // 空组不落盘
        // 轨道元信息：轨名（FF 03）= 乐器名、乐器名（FF 04）= 音源、音色号（仅 SF2）。
        // 不写的话，导出→导入只剩“MIDI 轨 N”（导入正是拿 FF 03 当乐器名）。
        var meta: App.MidiTrackMeta = .{};
        app.exportMidiMetaForGroup(rows, g, &meta);
        const bytes = midi.write(app.allocator, .{
            .bpm = app.bpm_doc, // MIDI 文件头写**文档 BPM**（tempo 自动化不写入）
            .time_num = @intCast(std.math.clamp(app.time_num, 1, 255)),
            .time_den = @intCast(std.math.clamp(app.time_den, 1, 64)),
            .notes = notes,
            .channel_pan = app.exportChannelPansForGroup(rows, g), // 通道声像 = 乐器声像
            .track_names = meta.names,
            .instrument_names = meta.instruments,
            .programs = meta.programs,
        }) catch |e| {
            app.setToastWith("导出失败：生成失败（{s}）", .{@errorName(e)});
            return;
        };
        defer app.allocator.free(bytes);

        // 文件名：单组 → 原样；多组 → “<名> - 1-16.mid”“<名> - 17-32.mid”…
        var pbuf: [1024]u8 = undefined;
        const out_path = if (groups <= 1)
            path
        else blk: {
            const dir = std.fs.path.dirname(path) orelse "";
            const base = std.fs.path.basename(path);
            const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| base[0..dot] else base;
            const ext = if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| base[dot..] else ".mid";
            const lo = g * 16 + 1;
            const hi = @min(rows.len, (g + 1) * 16);
            break :blk std.fmt.bufPrint(&pbuf, "{s}{s}{s} - {d}-{d}{s}", .{ dir, if (dir.len > 0) "/" else "", stem, lo, hi, ext }) catch path;
        };
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = bytes }) catch |e| {
            app.setToastWith("导出失败：写入失败（{s}）", .{@errorName(e)});
            return;
        };
        total += notes.len;
        written += 1;
    }
    if (written > 1) {
        app.setToastWith("已导出 {d} 个音符（{d} 个乐器），分 {d} 个文件：{s}", .{ total, rows.len, written, path });
    } else {
        app.setToastWith("已导出 {d} 个音符（{d} 个乐器）：{s}", .{ total, rows.len, path });
    }
}

/// 打开音频导出的保存框。格式与质量已在前一层面板选定，这里只选位置和文件名。
fn requestAudioExportPick(app: *App) void {
    const format = app.export_options_win.options.format;
    // 默认文件名：<工程名>.<格式>（缓冲是栈上的，所以复制到静态缓冲里保存）
    const S = struct {
        var buf: [300]u8 = undefined;
        var title_buf: [96]u8 = undefined;
    };
    const default_name = blk: {
        if (app.project_path) |p| {
            const base = std.fs.path.basename(p);
            const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |i| base[0..i] else base;
            if (stem.len > 0 and stem.len < 290) break :blk std.fmt.bufPrint(&S.buf, "{s}{s}", .{ stem, format.extension() }) catch "Sawdust.wav";
        }
        break :blk std.fmt.bufPrint(&S.buf, "Sawdust{s}", .{format.extension()}) catch "Sawdust.wav";
    };
    const title = std.fmt.bufPrint(&S.title_buf, "导出音频（{s}）", .{format.label()}) catch "导出音频";
    app.requestPick(.{ .kind = .save, .use_ = .export_wav, .title = title, .filter = filedialog.audio_filter, .default_name = default_name });
}

/// 开始导出（对话框结果）；格式与质量取自刚才的导出面板。
fn exportWavToPath(app: *App, io: std.Io, path: []const u8) void {
    const options = app.export_options_win.options;
    const target = audio_export.targetPath(app.allocator, path, options.format) catch |e| {
        app.setToastWith("导出失败：{s}", .{@errorName(e)});
        return;
    };
    defer app.allocator.free(target);
    app.exportAudioBegin(io, target, options) catch |e| {
        app.setToastWith("导出失败：{s}", .{@errorName(e)});
        return;
    };
}

/// 导出设置窗（格式 + 码率/压缩级）。保存框只负责路径，避免“靠扩展名猜格式”。
/// 需要编码器的格式（MP3/FLAC/OGG）依赖系统 FFmpeg：**没探测到就置灰**，
/// 并把当前选择回退到 WAV（不让用户走到最后一步才发现失败）。
fn drawExportOptionsDialog(ui: *Ui, app: *App, io: std.Io) void {
    const ww: i32 = 530;
    const hh: i32 = 222;
    const win_w = @as(i32, @intCast(ui.renderer.fb.width));
    const win_h = @as(i32, @intCast(ui.renderer.fb.height));
    const x = @divTrunc(win_w - ww, 2);
    const y = @divTrunc(win_h - hh, 3);
    const state = &app.export_options_win;
    // FFmpeg 探测：**只在打开面板 / 用户点置灰按钮时真跑**（53ms 热 / 171ms 冷）；
    // 其余帧走缓存。这样运行期装了 ffmpeg 也能立刻用（不必重启）。
    if (state.probe_req) {
        state.probe_req = false;
        _ = audio_export.refreshFfmpeg(app.allocator, io);
    }
    const ffmpeg_ok = audio_export.ffmpegAvailable(app.allocator, io);
    if (!ffmpeg_ok and state.options.format.needsEncoder()) state.options.format = .wav;

    ui.renderer.fillRect(0, 0, win_w, win_h, (@as(u32, 110) << 24) | 0x000000);
    ui.noteOverlayRect(x, y, ww, hh);
    ui.renderer.fillRect(x + 4, y + 4, ww, hh, r_mod.rgb(10, 11, 13));
    ui.renderer.fillRect(x, y, ww, hh, ui.theme.panel);
    ui.renderer.strokeRect(x, y, ww, hh, ui.theme.accent);
    ui.label("导出音频", x + 12, y + 7, ui.theme.text);

    ui.label("格式", x + 14, y + 36, ui.theme.text_dim);
    const formats = [_]audio_export.Format{ .wav, .mp3, .flac, .ogg, .opus };
    const fw: i32 = 100;
    for (formats, 0..) |format, i| {
        const bx = x + 14 + @as(i32, @intCast(i)) * fw;
        const selected = state.options.format == format;
        // 需要 FFmpeg 但没探测到 → 置灰且不可点
        const disabled = format.needsEncoder() and !ffmpeg_ok;
        const hovered = !disabled and util.hitUI(ui, bx, y + 52, fw - 4, 24);
        ui.renderer.fillRect(bx, y + 52, fw - 4, 24, if (selected and !disabled) ui.theme.accent else if (hovered) ui.theme.item_hover else ui.theme.slider_track);
        ui.renderer.strokeRect(bx, y + 52, fw - 4, 24, ui.theme.panel_border);
        const text = switch (format) {
            .wav => "WAV",
            .mp3 => "MP3",
            .flac => "FLAC",
            .ogg => "OGG",
            .opus => "Opus",
        };
        const tw: i32 = @intFromFloat(ui.font.measure(text));
        const txt_col = if (disabled) ui.theme.text_dim else if (selected) r_mod.rgb(240, 244, 250) else ui.theme.text;
        ui.label(text, bx + @divTrunc(fw - 4 - tw, 2), y + 59, txt_col);
        if (hovered and ui.mouse_pressed) state.options.format = format;
        // 点“置灰”的按钮 = 重新探测一次（用户刚装完 ffmpeg 时最自然的动作）
        if (disabled and util.hitUI(ui, bx, y + 52, fw - 4, 24) and ui.mouse_pressed) state.probe_req = true;
    }
    if (!ffmpeg_ok) {
        // 重新探测一次就能刷新的情况（典型：scoop/winget 装到已在 PATH 上的目录）；
        // 但 PATH 本身是**启动时快照**——若装到了新目录，仍需重启软件。
        ui.label("未检测到 FFmpeg：MP3 / FLAC / OGG / Opus 已禁用（点它们或重开本面板可重新检测）", x + 14, y + 152, ui.theme.text_dim);
        ui.label("若 ffmpeg 装在新的 PATH 目录，需重启软件后才生效", x + 14, y + 170, ui.theme.text_dim);
    }

    const format = state.options.format;
    if (format == .wav) {
        ui.label("无压缩 PCM，24-bit 立体声；不需要 FFmpeg。", x + 14, y + 94, ui.theme.text_dim);
    } else if (format == .flac) {
        ui.label("压缩等级（0 快 / 12 小；音质始终无损）", x + 14, y + 94, ui.theme.text_dim);
        const levels = [_]u8{ 0, 5, 8, 12 };
        for (levels, 0..) |level, i| {
            var buf: [8]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}", .{level}) catch "";
            const bx = x + 14 + @as(i32, @intCast(i)) * 58;
            const selected = state.options.flac_compression == level;
            const hovered = util.hitUI(ui, bx, y + 112, 52, 24);
            ui.renderer.fillRect(bx, y + 112, 52, 24, if (selected) ui.theme.accent else if (hovered) ui.theme.item_hover else ui.theme.slider_track);
            ui.renderer.strokeRect(bx, y + 112, 52, 24, ui.theme.panel_border);
            ui.label(text, bx + 20, y + 119, if (selected) r_mod.rgb(240, 244, 250) else ui.theme.text);
            if (hovered and ui.mouse_pressed) state.options.flac_compression = level;
        }
    } else {
        ui.label("码率（kbps）", x + 14, y + 94, ui.theme.text_dim);
        const bitrates = [_]u16{ 128, 192, 256, 320 };
        for (bitrates, 0..) |bitrate, i| {
            var buf: [16]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}", .{bitrate}) catch "";
            const bx = x + 14 + @as(i32, @intCast(i)) * 64;
            const selected = state.options.bitrate_kbps == bitrate;
            const hovered = util.hitUI(ui, bx, y + 112, 58, 24);
            ui.renderer.fillRect(bx, y + 112, 58, 24, if (selected) ui.theme.accent else if (hovered) ui.theme.item_hover else ui.theme.slider_track);
            ui.renderer.strokeRect(bx, y + 112, 58, 24, ui.theme.panel_border);
            ui.label(text, bx + 12, y + 119, if (selected) r_mod.rgb(240, 244, 250) else ui.theme.text);
            if (hovered and ui.mouse_pressed) state.options.bitrate_kbps = bitrate;
        }
        ui.label("压缩格式需要系统已安装 FFmpeg。", x + 14, y + 146, ui.theme.text_dim);
    }

    if (ui.button(9810, "取消", x + 210, y + hh - 38, 82, 26)) state.open = false;
    if (ui.button(9811, "选择位置并导出", x + 300, y + hh - 38, 146, 26)) {
        state.open = false;
        requestAudioExportPick(app);
    }
}

/// 导出进度窗（模态；绘于最上层）。进度条 + 取消按钮；标题可拖动（位置记忆在
/// `app.export_win`）。完成/取消后状态机清理 `export_wav` → 本窗自动消失。
fn drawExportDialog(ui: *Ui, app: *App, io: std.Io) void {
    const ww: i32 = 430;
    const hh: i32 = 118;
    const win_w = ui.renderer.logicalWidth();
    const win_h = ui.renderer.logicalHeight();
    const ew = &app.export_win;
    if (ew.x == -100000) { // 首帧：居中偏上
        ew.x = @divTrunc(win_w - ww, 2);
        ew.y = @divTrunc(win_h - hh, 3);
    }
    ew.x = std.math.clamp(ew.x, 0, @max(0, win_w - ww));
    ew.y = std.math.clamp(ew.y, 0, @max(0, win_h - hh));
    const x = ew.x;
    const y = ew.y;

    // 半透明遮罩（同模态确认框；提示其余元素不可操作）
    ui.renderer.fillRect(0, 0, win_w, win_h, (@as(u32, 110) << 24) | 0x000000);
    ui.noteOverlayRect(x, y, ww + 4, hh + 4); // 裁切插件子窗口（仅本窗范围，含阴影）

    ui.renderer.fillRect(x + 4, y + 4, ww, hh, r_mod.rgb(10, 11, 13)); // 阴影
    ui.renderer.fillRect(x, y, ww, hh, ui.theme.panel);
    ui.renderer.strokeRect(x, y, ww, hh, ui.theme.accent);

    // 标题（拖动区）
    const title_bar_h: i32 = 22;
    const exporting = app.export_wav orelse return;
    var title_buf: [80]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "导出音频（{s}）", .{exporting.options.format.label()}) catch "导出音频";
    ui.label(title, x + 10, y + 5, ui.theme.text);
    if (util.hitUI(ui, x, y, ww, title_bar_h) and ui.mouse_pressed) {
        ui.active_id = 9800; // 导出窗标题拖动（**与插件管理器的 9700 错开**——撞车会拖着两窗一起动，实测）
        ew.grab_dx = ui.mouse_x - x;
        ew.grab_dy = ui.mouse_y - y;
    }
    if (ui.active_id == 9800) {
        if (!ui.mouse_down) {
            ui.active_id = 0;
        } else {
            ew.x = ui.mouse_x - ew.grab_dx;
            ew.y = ui.mouse_y - ew.grab_dy;
        }
    }

    const st = if (app.export_wav) |*e| e else return;

    // 进度条
    const frac: f32 = if (st.total_frames > 0)
        @min(1.0, @as(f32, @floatFromInt(st.done)) / @as(f32, @floatFromInt(st.total_frames)))
    else
        1.0;
    const bar_x = x + 14;
    const bar_w = ww - 28;
    const bar_y = y + 32;
    const bar_h: i32 = 14;
    ui.renderer.fillRect(bar_x, bar_y, bar_w, bar_h, r_mod.rgb(28, 30, 34));
    ui.renderer.fillRect(bar_x, bar_y, @as(i32, @intFromFloat(frac * @as(f32, @floatFromInt(bar_w)))), bar_h, ui.theme.accent);
    ui.renderer.strokeRect(bar_x, bar_y, bar_w, bar_h, ui.theme.panel_border);

    // 百分比 + 秒数 + 实时倍速/剩余估算（t0 起算）
    const sr_f: f32 = @floatFromInt(app.params.sample_rate);
    const done_s: f32 = @as(f32, @floatFromInt(st.done)) / sr_f;
    const total_s: f32 = @as(f32, @floatFromInt(st.total_frames)) / sr_f;
    const now_ns: i64 = @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
    const elapsed_s: f32 = std.math.clamp(@as(f32, @floatFromInt(now_ns - st.t0_ns)) / 1e9, 0.001, 1e9);
    const rate: f32 = if (elapsed_s > 0.5) done_s / elapsed_s else 0.0; // 倍速（×实时）
    const eta_s: f32 = if (rate > 0.01) (total_s - done_s) / rate else 0.0;
    var buf: [128]u8 = undefined;
    const txt = if (rate > 0.01)
        std.fmt.bufPrint(&buf, "{d:.0}% · 已 {d:.0} / {d:.0} 秒 · {d:.1}× · 剩 ~{d:.0} 秒", .{ frac * 100.0, done_s, total_s, rate, @max(0.0, eta_s) }) catch "..."
    else
        std.fmt.bufPrint(&buf, "{d:.0}% · 已 {d:.0} / {d:.0} 秒", .{ frac * 100.0, done_s, total_s }) catch "...";
    const tw: i32 = @intFromFloat(ui.font.measure(txt));
    ui.label(txt, x + @divTrunc(ww - tw, 2), bar_y + bar_h + 5, ui.theme.text_dim);

    // 取消
    const btn_w: i32 = 96;
    const btn_h: i32 = 26;
    if (ui.button(9701, "取消导出", x + @divTrunc(ww - btn_w, 2), y + hh - btn_h - 10, btn_w, btn_h)) {
        app.exportWavCancel();
    }
}

// ── 模态确认框（自绘）──

/// 绘制退出确认框并处理鼠标点击（在 `endFrame` 前调用）。
/// 用户选择写入 `app.modal_choice`，由主循环的退出流程消费。
/// 不用系统 MessageBox：系统弹窗会把鼠标吸到默认按钮上（实测体验差，
/// 且受系统设置 `SnapToDefaultButton` 影响）。
/// **缩放确认条**：改完缩放后浮在窗口顶部，15 s 内不点“保持”就自动恢复。
/// 只用当前字体/缩放绘制，但宽度取 `min(逻辑宽-20, 520)` 并**顶部居中**，
/// 所以哪怕缩到 400% 也不会跑到屏幕外（字大了只是条子变高）。
fn drawScaleConfirm(ui: *Ui, app: *App) void {
    const c = app.scale_confirm orelse return;
    const sw = ui.renderer.logicalWidth();
    const bar_w: i32 = @min(sw - 20, 520);
    const bar_h: i32 = 56;
    const bx = @divTrunc(sw - bar_w, 2);
    const by: i32 = 12;
    ui.renderer.fillRect(bx + 2, by + 2, bar_w, bar_h, r_mod.rgb(10, 11, 13));
    ui.renderer.fillRect(bx, by, bar_w, bar_h, ui.theme.panel);
    ui.renderer.strokeRect(bx, by, bar_w, bar_h, ui.theme.accent);
    var lb: [128]u8 = undefined;
    const line = std.fmt.bufPrint(&lb, "界面缩放已改为 {d:.0}%（原 {d:.0}%）——看起来正常吗？", .{
        app.ui_scale * 100.0, c.prev * 100.0,
    }) catch "界面缩放已改变";
    ui.label(line, bx + 10, by + 8, ui.theme.text);
    const secs = @divTrunc(@max(c.remain_ms, 0) + 999, 1000);
    var sb: [48]u8 = undefined;
    ui.label(std.fmt.bufPrint(&sb, "{d} 秒后自动恢复（Esc = 立即恢复）", .{secs}) catch "", bx + 10, by + 30, ui.theme.text_dim);
    if (ui.button(9560, "保持", bx + bar_w - 172, by + 16, 76, 24)) app.keepUiScale();
    if (ui.button(9561, "恢复", bx + bar_w - 90, by + 16, 76, 24)) app.revertUiScale();
}

/// 模态确认框分发（自绘；避开系统 MessageBox 把鼠标吸到默认按钮）
fn drawModal(ui: *Ui, app: *App) void {
    const kind = app.modal orelse return;
    const w = ui.renderer.logicalWidth();
    const h = ui.renderer.logicalHeight();

    // 半透明遮罩（提亮对比）
    ui.renderer.fillRect(0, 0, w, h, (@as(u32, 110) << 24) | 0x000000);

    switch (kind) {
        .dirty_confirm => drawDirtyConfirm(ui, app, w, h),
        .preset_overwrite => drawPresetOverwrite(ui, app, w, h),
        .preset_delete => drawPresetDelete(ui, app, w, h),
        .pattern_delete => drawDeleteConfirm(ui, app, w, h),
        .track_clear => drawDeleteConfirm(ui, app, w, h),
        .delete_auto_curve => drawDeleteConfirm(ui, app, w, h),
        .track_delete => drawDeleteConfirm(ui, app, w, h),
        .save_upgrade => drawUpgradeConfirm(ui, app, w, h),
        .notice => drawNotice(ui, app, w, h),
    }
}

// ── 模态对话框的公共外框（居中 + 阴影 + 底/边框 + 遮罩登记）──

const DialogBox = struct { dx: i32, dy: i32, w: i32, h: i32 };

fn dialogChrome(ui: *Ui, dx: i32, dy: i32, dlg_w: i32, dlg_h: i32) void {
    ui.noteOverlayRect(dx, dy, dlg_w + 4, dlg_h + 4); // 裁切插件子窗口（含阴影；仅对话框范围）
    ui.renderer.fillRect(dx + 4, dy + 4, dlg_w, dlg_h, r_mod.rgb(12, 13, 16)); // 阴影
    ui.renderer.fillRect(dx, dy, dlg_w, dlg_h, ui.theme.panel);
    ui.renderer.strokeRect(dx, dy, dlg_w, dlg_h, ui.theme.accent);
}

/// **两行文案的确认框**（几乎所有模态框就这一个形态）：量文字 → 居中定尺寸 → 外框 → 写两行
/// （第一行亮、第二行暗）。`btn_count`/`btn_w` 保证底部按钮排放得下。
fn drawDialog2(ui: *Ui, screen_w: i32, screen_h: i32, line1: []const u8, line2: []const u8, btn_count: i32, btn_w: i32) DialogBox {
    const tw1: i32 = @intFromFloat(ui.font.measure(line1));
    const tw2: i32 = @intFromFloat(ui.font.measure(line2));
    const gap: i32 = 10;
    const android = @import("builtin").abi.isAndroid();
    const ebw: i32 = if (android) 130 else btn_w; // 与 drawModalButtons 的实际按钮宽一致
    const dlg_w = @max(@max(tw1, tw2) + 48, ebw * btn_count + gap * (btn_count - 1) + 32);
    const dlg_h: i32 = if (android) 180 else 110;
    const dx = @divTrunc(screen_w - dlg_w, 2);
    const dy = @divTrunc(screen_h - dlg_h, 2);
    dialogChrome(ui, dx, dy, dlg_w, dlg_h);
    ui.label(line1, dx + @divTrunc(dlg_w - tw1, 2), dy + (if (android) 44 else 18), ui.theme.text);
    ui.label(line2, dx + @divTrunc(dlg_w - tw2, 2), dy + (if (android) 76 else 40), ui.theme.text_dim);
    return .{ .dx = dx, .dy = dy, .w = dlg_w, .h = dlg_h };
}

/// “无法打开工程”提示正文（多行 `\n`；标题 + 正文 + 一个「确定」）。
fn drawNotice(ui: *Ui, app: *App, w: i32, h: i32) void {
    const text = app.notice_text orelse "";
    const title = "无法打开工程";
    // 按 '\n' 分行（最多 4 行；超过部分丢弃）
    var lines: [4][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |ln| {
        if (n == lines.len) break;
        lines[n] = ln;
        n += 1;
    }
    var text_w: i32 = @intFromFloat(ui.font.measure(title));
    for (lines[0..n]) |ln| text_w = @max(text_w, @as(i32, @intFromFloat(ui.font.measure(ln))));
    const btn_w: i32 = 84;
    const max_w: i32 = w - 32;
    const dlg_w = @min(@max(text_w + 48, btn_w + 64), max_w); // 再长的文案也不超出屏幕
    // **高度预算**：上边距 38（标题）+ 每行 22 + 间隔 16 + 按钮 26 + 下边距 16
    // （旧写法 `60 + n*22` 太小 → 按钮压在正文上，实测：无法打开工程时「确定」盖住提示）
    const dlg_h: i32 = 96 + @as(i32, @intCast(@max(n, 1))) * 22;
    const dx = @divTrunc(w - dlg_w, 2);
    const dy = @divTrunc(h - dlg_h, 2);
    dialogChrome(ui, dx, dy, dlg_w, dlg_h);

    const tw_title: i32 = @intFromFloat(ui.font.measure(title));
    ui.label(title, dx + @divTrunc(dlg_w - tw_title, 2), dy + 14, ui.theme.accent);
    var y: i32 = dy + 38;
    for (lines[0..n]) |ln| {
        const tw: i32 = @intFromFloat(ui.font.measure(ln));
        if (tw + 32 <= dlg_w) {
            ui.label(ln, dx + @divTrunc(dlg_w - tw, 2), y, ui.theme.text);
        } else {
            ui.labelClipped(ln, dx + 16, y, dlg_w - 32, ui.theme.text); // 超长行：左对齐裁切
        }
        y += 22;
    }

    const labels = [_][]const u8{"确定"};
    const choices = [_]QuitChoice{.cancel};
    drawModalButtons(ui, app, dx, dy, dlg_w, dlg_h, &labels, &choices, 0, 0);
}

/// 旧版存档升级确认框（备份并升级 / 取消）——③ 迁移流程（v1–v3 → v5 二进制）
fn drawUpgradeConfirm(ui: *Ui, app: *App, w: i32, h: i32) void {
    var l1: [96]u8 = undefined;
    const line1 = std.fmt.bufPrint(&l1, "这是旧版存档（v{d}），升级为最新格式？", .{app.pending_upgrade_version}) catch "这是旧版存档，升级？";
    const b = drawDialog2(ui, w, h, line1, "会先备份原文件为 .bak.saw，然后原地升级。", 2, 96);
    const labels = [_][]const u8{ "备份并升级", "取消" };
    const choices = [_]QuitChoice{ .save, .cancel };
    drawModalButtons(ui, app, b.dx, b.dy, b.w, b.h, &labels, &choices, 0, 0);
}

/// 脏确认框（保存/不保存/取消）——退出或打开其它工程前
fn drawDirtyConfirm(ui: *Ui, app: *App, w: i32, h: i32) void {
    // 文案随场景变化（退出 vs 打开其他工程）
    const line2 = switch (app.dirty_intent orelse .quit) {
        .open => "是否保存后再打开其他工程？",
        .new => "是否保存后再新建空工程？",
        .quit => "是否保存后再退出？",
    };
    const b = drawDialog2(ui, w, h, "当前工程有未保存的修改。", line2, 3, 84);
    const labels = [_][]const u8{ "保存", "不保存", "取消" };
    const choices = [_]QuitChoice{ .save, .discard, .cancel };
    drawModalButtons(ui, app, b.dx, b.dy, b.w, b.h, &labels, &choices, 0, 0);
}

/// 预设覆写确认框（覆写/取消）：预填名 + 回车直达；确认后重排保存（overwrite）
fn drawPresetOverwrite(ui: *Ui, app: *App, w: i32, h: i32) void {
    const req = app.overwrite_req orelse return;
    var l1: [preset_mod.max_name_len + 32]u8 = undefined;
    const line1 = std.fmt.bufPrint(&l1, "预设「{s}」已存在。", .{req.name[0..req.name_len]}) catch "预设已存在。";
    const b = drawDialog2(ui, w, h, line1, "覆写后其它已加载它的乐器不受影响（需手动重新加载）。", 2, 84);
    const labels = [_][]const u8{ "覆写", "取消" }; // 覆写 = 主按钮（.save）
    const choices = [_]QuitChoice{ .save, .cancel };
    drawModalButtons(ui, app, b.dx, b.dy, b.w, b.h, &labels, &choices, 0, 0);
}

/// 预设删除确认框（删除/取消）：破坏性主按钮用红色；确认后重排删除。
/// 文案说明副本语义：已加载它的乐器不受影响。
fn drawPresetDelete(ui: *Ui, app: *App, w: i32, h: i32) void {
    const req = app.delete_req orelse return;
    var l1: [preset_mod.max_name_len + 32]u8 = undefined;
    const line1 = std.fmt.bufPrint(&l1, "删除预设「{s}」？", .{req.name[0..req.name_len]}) catch "删除预设？";
    const b = drawDialog2(ui, w, h, line1, "已加载它的乐器不受影响；文件删除后不可恢复。", 2, 84);
    const labels = [_][]const u8{ "删除", "取消" };
    const choices = [_]QuitChoice{ .save, .cancel };
    drawModalButtons(ui, app, b.dx, b.dy, b.w, b.h, &labels, &choices, 0, 1); // 删除为主（红色）
}

/// 删除/清空确认（非空样式 / 轨道 / 自动化曲线）——确认后由主循环的选择消费点执行。
fn drawDeleteConfirm(ui: *Ui, app: *App, w: i32, h: i32) void {
    const req = app.struct_del_req orelse return;
    // 撤销提示按平台区分：安卓底部有「撤销」功能键；桌面只有 Ctrl+Z
    const undo_hint: []const u8 = if (comptime builtin.abi.isAndroid()) "可用底部「撤销」恢复" else "可 Ctrl+Z 撤销";
    var l1: [128]u8 = undefined;
    var l2: [160]u8 = undefined;
    var line1: []const u8 = "删除？";
    var line2: []const u8 = if (comptime builtin.abi.isAndroid()) "此操作可用底部「撤销」恢复。" else "此操作可 Ctrl+Z 撤销。";
    switch (req) {
        .pattern => |pi| {
            const name = if (pi < app.pattern_items.items.len) app.pattern_items.items[pi] else "?";
            line1 = std.fmt.bufPrint(&l1, "删除样式「{s}」？", .{name[0..@min(name.len, 24)]}) catch "删除样式？";
            const usage = app.patternUsage(pi);
            line2 = std.fmt.bufPrint(&l2, "该样式含 {d} 个音符、被 {d} 个片段引用；删除将一并移除（{s}）。", .{ usage.notes, usage.clips, undo_hint }) catch "删除将一并移除内容。";
        },
        .track => |ti| {
            const name = app.trackName(ti);
            line1 = std.fmt.bufPrint(&l1, "清空轨道「{s}」？", .{name[0..@min(name.len, 24)]}) catch "清空轨道？";
            line2 = std.fmt.bufPrint(&l2, "该轨道上有 {d} 个片段；清空将移除这些片段（行与名字保留，{s}）。", .{ app.trackUsage(ti), undo_hint }) catch "清空将移除这些片段。";
        },
        .auto_curve => |cid| {
            var nb: [24]u8 = undefined;
            const nm = if (app.curveIndexById(cid)) |ii| app.auto_curves.items[ii].name(&nb) else "?";
            line1 = std.fmt.bufPrint(&l1, "删除曲线「{s}」？", .{nm[0..@min(nm.len, 24)]}) catch "删除曲线？";
            line2 = std.fmt.bufPrint(&l2, "这条曲线被 {d} 个参数链接；删除后这些链接一并移除（曲线数据无法恢复）。", .{app.bindingCountOfCurve(cid)}) catch "删除后链接一并移除。";
        },
        .track_row => |ti| {
            const name = app.trackName(ti);
            line1 = std.fmt.bufPrint(&l1, "删除轨道「{s}」？", .{name[0..@min(name.len, 24)]}) catch "删除轨道？";
            line2 = std.fmt.bufPrint(&l2, "该轨道上有 {d} 个片段；删除将一并移除，下方轨道整体上移（{s}）。", .{ app.trackUsage(ti), undo_hint }) catch "删除将一并移除内容。";
        },
    }
    const b = drawDialog2(ui, w, h, line1, line2, 2, 84);
    const labels = [_][]const u8{ "删除", "取消" };
    const choices = [_]QuitChoice{ .save, .cancel };
    drawModalButtons(ui, app, b.dx, b.dy, b.w, b.h, &labels, &choices, 0, 1); // 删除为主（红色）
}

/// 启动动画里显示的"名字 · 版本"。
/// **版本只从 `app.zig` 的 `app_version` 里取**（它形如 `V38（安卓触屏版）`），
/// 截到第一个全角括号之前 —— 以前这里另写一份字面量，每版都要记得改两处，必忘。
const app_version_short: []const u8 = blk: {
    const full = @import("app.zig").app_version;
    if (std.mem.indexOf(u8, full, "（")) |cut| break :blk full[0..cut];
    break :blk full;
};

/// 模态框刚弹出时的"点击冷却"帧数：返回键/手势余波会把弹窗按钮点掉，
/// 表现就是"确认框只闪一两帧就没了"。
var modal_guard_frames: u32 = 0;

fn drawModalButtons(
    ui: *Ui,
    app: *App,
    dx: i32,
    dy: i32,
    dlg_w: i32,
    dlg_h: i32,
    labels: []const []const u8,
    choices: []const QuitChoice,
    primary: usize,
    danger: u1,
) void {
    // 手机：按钮放大到拇指能按（对话确认的"删除/取消"以前只有 26px 高，太容易点错）
    const android = @import("builtin").abi.isAndroid();
    const btn_w: i32 = if (android) 130 else 84;
    const btn_h: i32 = if (android) 48 else 26;
    const gap: i32 = if (android) 16 else 10;
    const total_w = btn_w * @as(i32, @intCast(labels.len)) + gap * (@as(i32, @intCast(labels.len)) - 1);
    const bx0 = dx + @divTrunc(dlg_w - total_w, 2);
    const by = dy + dlg_h - btn_h - 16;
    for (labels, 0..) |label, bi| {
        const bx = bx0 + @as(i32, @intCast(bi)) * (btn_w + gap);
        const hovered = util.inRect(ui.mouse_x, ui.mouse_y, bx, by, btn_w, btn_h);
        const is_primary = (bi == primary); // 主按钮（默认动作）
        const main_col = if (danger == 1) ui.theme.danger else ui.theme.accent;
        const bg = if (hovered)
            (if (is_primary) (if (danger == 1) r_mod.rgb(190, 80, 80) else r_mod.rgb(70, 130, 200)) else ui.theme.item_hover)
        else if (is_primary)
            main_col
        else
            ui.theme.slider_track;
        ui.renderer.fillRect(bx, by, btn_w, btn_h, bg);
        ui.renderer.strokeRect(bx, by, btn_w, btn_h, ui.theme.panel_border);
        const tw: i32 = @intFromFloat(ui.font.measure(label));
        ui.labelCentered(label, bx + @divTrunc(btn_w - tw, 2), by, btn_h, ui.theme.text);
        if (hovered and ui.mouse_pressed and modal_guard_frames == 0) app.modal_choice = choices[bi];
    }
}

// ── 字体 ──

/// 环境变量取值的便捷包装（`WINDIR` / `HOME`）
fn envValue(name: [*:0]const u8) ?[]const u8 {
    const v = std.c.getenv(name) orelse return null;
    return std.mem.span(v);
}

/// 问 fontconfig：用户配置的 sans-serif 实际落到哪个文件（非 Linux 返回 null）
/// 用 `std.c.system` 而不是 spawn+管道：只是一次性读一行，同步最省事
fn probeFontconfig(io: std.Io, exe_dir: []const u8, out: []u8) ?[]const u8 {
    if (comptime builtin.os.tag != .linux) return null;
    var pbuf: [1024]u8 = undefined;
    const probe = std.fmt.bufPrint(&pbuf, "{s}/data/.fc_probe", .{exe_dir}) catch return null;
    var cbuf: [1200]u8 = undefined;
    const cmd = std.fmt.bufPrintZ(
        &cbuf,
        "fc-match -f '%{{file}}' sans-serif > '{s}' 2>/dev/null",
        .{probe},
    ) catch return null;
    if (std.c.system(cmd.ptr) != 0) return null;
    const data = std.Io.Dir.cwd().readFileAlloc(io, probe, std.heap.page_allocator, 4096) catch return null;
    defer std.heap.page_allocator.free(data);
    std.Io.Dir.cwd().deleteFile(io, probe) catch {}; // 探针文件用完即删（不留在 data/ 里）
    const t = std.mem.trim(u8, data, " \t\r\n");
    if (t.len == 0 or t.len >= out.len) return null;
    @memcpy(out[0..t.len], t);
    return out[0..t.len];
}

/// **字体物理像素高**（= 16 × UI 缩放；仅 `loadFont` 入口写入）
var font_px: f32 = 16;

/// **大字号字体**（超大读数用）：与当前字体同一文件、**4× 字号**，同样带 `px_scale`。
/// 失败 → null（调用方退回普通字号，不能因为大字号加载失败就不给用）。
/// **大字号字体**（超大读数用）：与当前字体同一文件、**4× 字号**，同样带 `px_scale`。
/// 失败 → null（调用方退回普通字号，不能因为大字号加载失败就不给用）。
/// 字号自己算（不依赖 `font_px` 全局）：调用点不必关心先后顺序。
fn makeBigFont(allocator: std.mem.Allocator, io: std.Io, scale: f32) ?Font {
    const path = font_info.active();
    if (path.len == 0) return null;
    const s = std.math.clamp(scale, dpi.min_scale, dpi.max_scale);
    var f = Font.initFromFile(allocator, io, path, font_base_px * font_big_mul * s) catch return null;
    f.px_scale = s;
    return f;
}

/// 基础字号（逻辑像素；普通字号 = 16 × UI 缩放，大字号 = 再 × 4）
const font_base_px: f32 = 16.0;
/// 大字号倍率（普通 16 → 64 逻辑像素）
const font_big_mul: f32 = 4.0;

/// 记录实际生效的字体并加载（统一出口，顺带把路径报给设置页）
fn useFont(allocator: std.mem.Allocator, io: std.Io, p: []const u8) !Font {
    const f = try Font.initFromFile(allocator, io, p, font_px);
    font_info.setActive(p);
    return f;
}

fn isFontFileName(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".ttf") or
        std.mem.endsWith(u8, name, ".ttc") or
        std.mem.endsWith(u8, name, ".otf");
}

/// 在 `dir_path` 里找第一个字体文件（最多下潜 `depth` 层）；找到就把完整路径写进 `out`
fn findFontInDir(io: std.Io, dir_path: []const u8, depth: u8, out: []u8) ?[]const u8 {
    var d = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return null;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (isFontFileName(e.name)) {
            return std.fmt.bufPrint(out, "{s}/{s}", .{ dir_path, e.name }) catch null;
        }
        if (depth > 0 and e.kind == .directory) {
            var sub: [1024]u8 = undefined;
            const sub_path = std.fmt.bufPrint(&sub, "{s}/{s}", .{ dir_path, e.name }) catch continue;
            if (findFontInDir(io, sub_path, depth - 1, out)) |p| return p;
        }
    }
    return null;
}

/// 物理像素 → 逻辑像素（四舍五入；scale==1 时恒等）
inline fn i2l(v: i32, scale: f32) i32 {
    if (scale == 1.0) return v;
    return @intFromFloat(@round(@as(f32, @floatFromInt(v)) / scale));
}

/// 逻辑像素 → 物理像素（四舍五入；scale==1 时恒等）
inline fn ppx(v: i32, scale: f32) i32 {
    if (scale == 1.0) return v;
    return @intFromFloat(@round(@as(f32, @floatFromInt(v)) * scale));
}

/// 物理像素量 → 逻辑像素量（尺寸，至少 1）
inline fn lpx(v: i32, scale: f32) i32 {
    if (scale == 1.0) return v;
    return @max(1, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(v)) / scale))));
}

/// 按 **UI 缩放**加载字体（基准 16px **逻辑**）：字形位图直接按 `16*scale` 光栅化，
/// 比“小字号绘制后整体放大”清晰得多；同时把 `px_scale` 写进去，
/// 让 `measure/lineHeight` 等度量除回逻辑像素。
/// **所有字体加载都必须走这里**（包括设置页的热重载）——
/// 否则字形是物理尺寸、度量却按逻辑算 → 缩放后文字排版全错位。
fn loadFont(allocator: std.mem.Allocator, io: std.Io, scale: f32, preferred: []const u8) !Font {
    const s = std.math.clamp(scale, dpi.min_scale, dpi.max_scale);
    font_px = font_base_px * s;
    var f = try loadFontRaw(allocator, io, preferred);
    f.px_scale = s;
    return f;
}

/// 字体解析顺序（见 `docs/linux.md` §1.1）：
/// 0 `settings.json` 的 `font_path`（用户在设置页自选）→ 1 fontconfig（尊重用户配置）→ 2 系统名单
/// → 3 `<exe>/data/fonts/` → 4 任意一种系统字体 → 报错
fn loadFontRaw(allocator: std.mem.Allocator, io: std.Io, preferred: []const u8) !Font {
    // 安卓：设置页自选字体 → 系统自带的中文字体（API 26 起 Noto Sans CJK 是标配）。
    if (comptime builtin.abi.isAndroid()) {
        if (preferred.len > 0) {
            if (useFont(allocator, io, preferred)) |f| return f else |_| {}
        }
        const android_sys_fonts = [_][]const u8{
            "/system/fonts/NotoSansCJK-Regular.ttc",
            "/system/fonts/NotoSansCJKsc-Regular.otf",
            "/system/fonts/NotoSansSC-Regular.otf",
            "/system/fonts/DroidSansChinese.ttf",
            "/system/fonts/DroidSansFallback.ttf",
        };
        for (android_sys_fonts) |p| {
            if (useFont(allocator, io, p)) |f| return f else |_| {}
        }
        return error.FontNotFound;
    }
    var ebuf: [1024]u8 = undefined;
    const exe_dir = exeDir(allocator, io, &ebuf);

    // 0) 设置页自选（空 = 不指定）
    if (preferred.len > 0) {
        if (useFont(allocator, io, preferred)) |f| return f else |_| {}
    }

    // 1) 系统已装字体：Windows 优先微软雅黑；macOS 优先苹方/冬青黑体（都含中文）；
    //    Linux 优先文泉驿微米黑/Noto CJK
    if (comptime builtin.os.tag == .windows) {
        const names = [_][]const u8{ "msyh.ttc", "msyhbd.ttc", "segoeui.ttf", "tahoma.ttf", "arial.ttf" };
        if (envValue("WINDIR")) |windir| {
            for (names) |n| {
                var p1: [1024]u8 = undefined;
                const p = std.fmt.bufPrint(&p1, "{s}\\Fonts\\{s}", .{ windir, n }) catch continue;
                if (std.Io.Dir.cwd().access(io, p, .{})) |_| {
                    return useFont(allocator, io, p);
                } else |_| {}
            }
        }
    } else if (comptime builtin.os.tag == .macos) {
        // macOS 系统字体（绝对路径；含中文字形，UI 里中文标签才不会缺字）
        const names = [_][]const u8{
            "/System/Library/Fonts/PingFang.ttc",
            "/System/Library/Fonts/Hiragino Sans GB.ttc",
            "/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
            "/System/Library/Fonts/Helvetica.ttc",
            "/System/Library/Fonts/Supplemental/Arial.ttf",
        };
        for (names) |p| {
            if (std.Io.Dir.cwd().access(io, p, .{})) |_| {
                return useFont(allocator, io, p);
            } else |_| {}
        }
    } else {
        const abs = [_][]const u8{
            "/system/fonts/NotoSansCJK-Regular.ttc",
            "/system/fonts/NotoSansCJKsc-Regular.otf",
            "/system/fonts/NotoSansSC-Regular.otf",
            "/system/fonts/DroidSansChinese.ttf",
            "/system/fonts/DroidSansFallback.ttf",
            "/usr/share/fonts/wenquanyi/wqy-microhei/wqy-microhei.ttc",
            "/usr/share/fonts/wqy-microhei/wqy-microhei.ttc",
            "/usr/share/fonts/TTF/wqy-microhei.ttc",
            "/usr/share/fonts/truetype/wqy/wqy-microhei.ttc",
            "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
            "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
            "/usr/share/fonts/truetype/noto/NotoSansCJK-Regular.ttc",
            "/usr/share/fonts/adobe-source-han-sans/SourceHanSansSC-Regular.otf",
            "/usr/share/fonts/opentype/source-han-sans/SourceHanSansSC-Regular.otf",
            "/usr/share/fonts/TTF/DroidSansFallbackFull.ttf",
            "/usr/share/fonts/truetype/droid/DroidSansFallbackFull.ttf",
            "/usr/share/fonts/wqy-zenhei/wqy-zenhei.ttc",
            "/usr/share/fonts/TTF/DejaVuSans.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
            "/usr/share/fonts/liberation/LiberationSans-Regular.ttf",
            "/usr/share/fonts/TTF/LiberationSans-Regular.ttf",
            "/usr/share/fonts/Adwaita/AdwaitaSans-Regular.ttf",
        };
        // 安卓：逐个数不出来就扫目录（MIUI/ColorOS 字体名各有各的叫法）
        if (comptime @import("builtin").abi.isAndroid()) {
            if (std.Io.Dir.openDirAbsolute(io, "/system/fonts", .{ .iterate = true })) |dir_v| {
                var dir = dir_v;
                defer dir.close(io);
                var it = dir.iterate();
                while (it.next(io) catch null) |ent| {
                    const nm = ent.name;
                    const is_font = std.mem.endsWith(u8, nm, ".ttf") or std.mem.endsWith(u8, nm, ".ttc") or std.mem.endsWith(u8, nm, ".otf");
                    if (!is_font) continue;
                    const looks_cjk = std.mem.indexOf(u8, nm, "CJK") != null or
                        std.mem.indexOf(u8, nm, "Chinese") != null or
                        std.mem.indexOf(u8, nm, "DroidSansFallback") != null or
                        std.mem.indexOf(u8, nm, "MiSans") != null or
                        std.mem.indexOf(u8, nm, "MiLan") != null or
                        std.mem.indexOf(u8, nm, "Han") != null or
                        std.mem.indexOf(u8, nm, "SC") != null;
                    if (!looks_cjk) continue;
                    var pbuf2: [512]u8 = undefined;
                    const full = std.fmt.bufPrint(&pbuf2, "/system/fonts/{s}", .{nm}) catch continue;
                    if (useFont(allocator, io, full)) |f| return f else |_| {}
                }
            } else |_| {}
        }
        for (abs) |p| {
            if (std.Io.Dir.cwd().access(io, p, .{})) |_| {
                return useFont(allocator, io, p);
            } else |_| {}
        }
        // 用户自己装的字体（`~/.local/share/fonts` / `~/.fonts`）：只试同名文件
        const rel = [_][]const u8{
            ".local/share/fonts/wqy-microhei.ttc",
            ".local/share/fonts/NotoSansCJK-Regular.ttc",
            ".local/share/fonts/SourceHanSansSC-Regular.otf",
            ".fonts/wqy-microhei.ttc",
        };
        if (envValue("HOME")) |home| {
            for (rel) |r| {
                var p1: [1024]u8 = undefined;
                const p = std.fmt.bufPrint(&p1, "{s}/{s}", .{ home, r }) catch continue;
                if (std.Io.Dir.cwd().access(io, p, .{})) |_| {
                    return useFont(allocator, io, p);
                } else |_| {}
            }
        }
    }

    // 2) `<exe目录>/fonts/` 里第一个字体（单 exe 便携用法：把字体丢进这里）
    {
        var dbuf: [1024]u8 = undefined;
        const dir = std.fmt.bufPrint(&dbuf, "{s}/data/fonts", .{exe_dir}) catch "data/fonts";
        var fbuf: [1024]u8 = undefined;
        if (findFontInDir(io, dir, 1, &fbuf)) |p| {
            return useFont(allocator, io, p);
        }
    }

    // 3) 任意一种系统字体（只求“能跑起来”）
    {
        var fbuf: [1024]u8 = undefined;
        if (comptime builtin.os.tag == .windows) {
            if (envValue("WINDIR")) |windir| {
                var dbuf: [1024]u8 = undefined;
                const dir = std.fmt.bufPrint(&dbuf, "{s}\\Fonts", .{windir}) catch "";
                if (dir.len > 0) {
                    if (findFontInDir(io, dir, 0, &fbuf)) |p| {
                        return useFont(allocator, io, p);
                    }
                }
            }
        } else if (comptime builtin.os.tag == .macos) {
            const roots = [_][]const u8{
                "/System/Library/Fonts",
                "/System/Library/Fonts/Supplemental",
                "/Library/Fonts",
            };
            for (roots) |r| {
                if (findFontInDir(io, r, 1, &fbuf)) |p| {
                    return useFont(allocator, io, p);
                }
            }
            if (envValue("HOME")) |home| {
                var dbuf: [1024]u8 = undefined;
                const dir = std.fmt.bufPrint(&dbuf, "{s}/Library/Fonts", .{home}) catch "";
                if (dir.len > 0) {
                    if (findFontInDir(io, dir, 1, &fbuf)) |p| {
                        return useFont(allocator, io, p);
                    }
                }
            }
        } else {
            const roots = [_][]const u8{ "/usr/share/fonts", "/usr/local/share/fonts" };
            for (roots) |r| {
                if (findFontInDir(io, r, 2, &fbuf)) |p| {
                    return useFont(allocator, io, p);
                }
            }
            if (envValue("HOME")) |home| {
                const rel = [_][]const u8{ ".local/share/fonts", ".fonts" };
                for (rel) |r| {
                    var dbuf: [1024]u8 = undefined;
                    const dir = std.fmt.bufPrint(&dbuf, "{s}/{s}", .{ home, r }) catch continue;
                    if (findFontInDir(io, dir, 2, &fbuf)) |p| {
                        return useFont(allocator, io, p);
                    }
                }
            }
        }
    }

    std.debug.print(
        \\未找到任何可用字体。请任选一种解决：
        \\  · 安装系统字体：Arch `sudo pacman -S wqy-microhei`
        \\                  Debian `sudo apt install fonts-wqy-microhei fonts-noto-cjk`
        \\  · 或把任意 .ttf/.ttc/.otf 放进 {s}/data/fonts/
        \\  · 或在 {s}/data/font.txt 里写一行字体路径
        \\
    , .{ exe_dir, exe_dir });
    return error.FontNotFound;
}

test {
    _ = @import("window.zig");
    _ = @import("render.zig");
    _ = @import("font.zig");
    _ = @import("audio.zig");
    _ = @import("synth.zig");
    _ = @import("model.zig");
    _ = @import("persist.zig");
    _ = @import("preset.zig");
    _ = @import("midi.zig");
    _ = @import("app.zig");
    _ = @import("view_util.zig");
    _ = @import("view_playlist.zig");
    _ = @import("view_pianoroll.zig");
    _ = @import("view_note_lane.zig");
    _ = @import("view_rack.zig");
    _ = @import("view_synth.zig");
    _ = @import("view_mixer.zig");
    _ = @import("view_panels.zig");
    _ = @import("view_drumkit.zig");
    _ = @import("view_help.zig");
    _ = @import("vst_scan.zig");
    _ = @import("sched_stress.zig");
    _ = @import("snapshot.zig"); // A1：Pull 快照与 gatherRange 的逐事件对拍
    _ = @import("plugin_db.zig");
    _ = @import("sf2.zig");
    _ = @import("folder_pick.zig"); // Windows 选目录作业（异步 STA 线程）
    _ = @import("ui_test.zig");
    _ = @import("view_missing.zig");
    _ = @import("view_wave.zig");
    _ = @import("note_preview.zig"); // 跨桶长音的遍历去重（重合提亮的前提）
    _ = @import("view_plugins.zig"); // 扫描路径显示形态（`~/data` 缩写）
    _ = @import("timefmt.zig"); // 录音文件名用的本地时间戳/净化
    _ = @import("record.zig"); // 录音落盘（WAV 写入线程）
    _ = @import("audio_sink.zig"); // 设备输出抽象层（AudioSink 接口契约）
    _ = @import("monitor_fifo.zig"); // 跨线程监听缓冲（SPSC/预填/水位）
}
test "main: 编辑器遮挡矩形相交判定（插件子窗口隐藏用）" {
    try std.testing.expect(rectsOverlap(0, 0, 10, 10, 5, 5, 10, 10));
    try std.testing.expect(rectsOverlap(5, 5, 10, 10, 0, 0, 10, 10));
    try std.testing.expect(!rectsOverlap(0, 0, 10, 10, 10, 10, 10, 10)); // 边贴边不算
    try std.testing.expect(!rectsOverlap(0, 0, 10, 10, 20, 20, 5, 5));
}
test "main: 相交矩形计算（插件子窗口裁切覆盖集用）" {
    const r = intersectRect(0, 0, 10, 10, 5, 5, 10, 10) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i32, 5), r.x);
    try std.testing.expectEqual(@as(i32, 5), r.y);
    try std.testing.expectEqual(@as(i32, 5), r.w);
    try std.testing.expectEqual(@as(i32, 5), r.h);
    try std.testing.expect(intersectRect(0, 0, 10, 10, 10, 10, 10, 10) == null); // 贴边不算
    try std.testing.expect(intersectRect(0, 0, 10, 10, 20, 20, 5, 5) == null);
    const r2 = intersectRect(0, 0, 10, 10, 2, 2, 100, 100) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i32, 8), r2.w);
    try std.testing.expectEqual(@as(i32, 8), r2.h);
}

test "main: 旧版二进制 v5 → performUpgrade 备份并改写为当前版本" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.dir.close(io);
    const dirp = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(dirp);
    const path = try std.fmt.allocPrint(alloc, "{s}/old.saw", .{dirp});
    defer alloc.free(path);

    // 写一个 v5 旧布局档（片段里带 v5 之后新增的音频字段——升级后应取默认）
    {
        const clips = [_]persist.SavedClip{.{ .track = 1, .start = 4, .len = 8, .pattern = 0, .audio_style = 9, .trim_start = 5 }};
        const proj = persist.Project{ .clips = @constCast(&clips), .pattern_count = 2 };
        const bytes = try persist.toBinaryLegacyV5(alloc, proj);
        defer alloc.free(bytes);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
    }

    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(@import("app.zig").default_mixer_channels);
    app.setPendingUpgrade(path, 5);
    performUpgrade(&app, io);

    // 1) 原路径现在必须是当前版本
    const after = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited);
    defer alloc.free(after);
    try std.testing.expect(after.len > 5);
    try std.testing.expectEqual(@as(u8, persist.binary_version), after[4]);
    // 2) 备份存在且仍是旧版本字节
    var bak_buf: [1100]u8 = undefined;
    const bak = uniqueBackupPath(io, path, &bak_buf).?;
    // uniqueBackupPath 现在会给出下一个可用名（原备份已存在）→ 直接读 .bak.saw
    _ = bak;
    const bak_path = try std.fmt.allocPrint(alloc, "{s}/old.bak.saw", .{dirp});
    defer alloc.free(bak_path);
    const bak_bytes = try std.Io.Dir.cwd().readFileAlloc(io, bak_path, alloc, .unlimited);
    defer alloc.free(bak_bytes);
    try std.testing.expectEqual(@as(u8, 5), bak_bytes[4]);
    // 3) 内容完整：片段数量/轨道/起点保留（v5 = 旧单位 → 读入时已 ×40）
    const sc = @import("model.zig").unit_migration_scale;
    try std.testing.expectEqual(@as(usize, 1), app.clips.items.len);
    try std.testing.expectEqual(@as(i32, 1), app.clips.items[0].track);
    try std.testing.expectEqual(@as(i32, 4 * sc), app.clips.items[0].start);
    try std.testing.expectEqual(@as(i32, 8 * sc), app.clips.items[0].len);
    // 4) 升级后是“已保存”状态，且待升级标记已清
    try std.testing.expect(app.pending_upgrade_path == null);
    try std.testing.expect(!app.dirty);
}

test "main: 打不开的存档 → 弹窗（不是 Toast）：旧 JSON / 非工程 / 版本过新 / 升级失败" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.dir.close(io);
    const dirp = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(dirp);
    const json_path = try std.fmt.allocPrint(alloc, "{s}/legacy.saw", .{dirp});
    defer alloc.free(json_path);
    const junk_path = try std.fmt.allocPrint(alloc, "{s}/junk.saw", .{dirp});
    defer alloc.free(junk_path);
    const new_path = try std.fmt.allocPrint(alloc, "{s}/future.saw", .{dirp});
    defer alloc.free(new_path);
    const bad_path = try std.fmt.allocPrint(alloc, "{s}/broken5.saw", .{dirp});
    defer alloc.free(bad_path);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = json_path, .data = "{\"version\":3,\"bpm\":112,\"clips\":[],\"notes\":[]}" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = junk_path, .data = "hello" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = new_path, .data = "SAWD\x63" }); // 版本 99
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = bad_path, .data = "SAWD\x05\xff\xff" }); // v5 但载荷损坏

    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();

    // ① 旧版 JSON 工程 → 弹窗 + “用旧版程序转存”指引（不再只靠 Toast）
    loadProjectFromPath(&app, io, json_path);
    try std.testing.expectEqual(app_mod.ModalKind.notice, app.modal.?);
    try std.testing.expect(app.notice_text != null);
    try std.testing.expect(std.mem.indexOf(u8, app.notice_text.?, "旧版 JSON v3") != null);
    try std.testing.expect(std.mem.indexOf(u8, app.notice_text.?, "V16") != null);
    // 再设一次 → 旧正文释放（泄漏由 testing allocator 抳）
    loadProjectFromPath(&app, io, junk_path);
    try std.testing.expectEqual(app_mod.ModalKind.notice, app.modal.?);
    try std.testing.expect(std.mem.indexOf(u8, app.notice_text.?, "不是 Sawdust 工程文件") != null);

    // ② 版本过新 → 弹窗
    loadProjectFromPath(&app, io, new_path);
    try std.testing.expectEqual(app_mod.ModalKind.notice, app.modal.?);
    try std.testing.expect(std.mem.indexOf(u8, app.notice_text.?, "版本过新（v99）") != null);

    // ③ 关掉弹窗 → 正文释放、modal 清空
    app.modal = null;
    app.modal_choice = null;
    app.clearNotice();
    try std.testing.expect(app.notice_text == null);

    // ④ 升级失败（载荷损坏）→ 弹窗，且原文件未动
    app.setPendingUpgrade(bad_path, 5);
    performUpgrade(&app, io);
    try std.testing.expectEqual(app_mod.ModalKind.notice, app.modal.?);
    try std.testing.expect(std.mem.indexOf(u8, app.notice_text.?, "升级失败") != null);
    const still = try std.Io.Dir.cwd().readFileAlloc(io, bad_path, alloc, .unlimited);
    defer alloc.free(still);
    try std.testing.expectEqualStrings("SAWD\x05\xff\xff", still); // 原件保留
}

test "main: 命令行位置参数 = 要打开的工程（文件关联双击 / 拖到 exe 上）" {
    var buf: [64]u8 = undefined;
    // 典型形态：开关在前、路径在后；路径带空格也要原样拿到
    try std.testing.expectEqualStrings("C:\\Music\\我的 工程.saw", pickPositionalArg(&.{
        "--sched-log",
        "C:\\Music\\我的 工程.saw",
    }, &buf).?);
    // 只有开关 / 空串 → 无路径（退回“打开上次工程”的默认行为）
    try std.testing.expect(pickPositionalArg(&.{ "--sched-log=2", "--scan-plugins" }, &buf) == null);
    try std.testing.expect(pickPositionalArg(&.{}, &buf) == null);
    try std.testing.expect(pickPositionalArg(&.{""}, &buf) == null);
    // 第一个位置参数就赢（后面的不管）
    try std.testing.expectEqualStrings("a.saw", pickPositionalArg(&.{ "--x", "a.saw", "b.saw" }, &buf).?);
    // 超长路径：宁可不打开也不截断成错路径
    var tiny: [4]u8 = undefined;
    try std.testing.expect(pickPositionalArg(&.{"toolong.saw"}, &tiny) == null);
}

test "main: 点击窗口只提升最上层——其余窗口层次不变（回归：后方窗口不得被抬到第二层）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();

    // 三层窗口（均打开）：A=机架在前、B=合成器居中、C=帮助窗在后
    app.rack = .{ .open = true, .x = 0, .y = 0, .w = 200, .h = 200, .z = 30 };
    app.synth_win = .{ .open = true, .x = 100, .y = 100, .w = 200, .h = 200, .z = 20 };
    app.help_win = .{ .open = true, .x = 150, .y = 150, .w = 200, .h = 200, .z = 10 };
    // 升序列表（与 drawApp 里的列表同序）
    var items: [3]WinEntry = .{
        .{ .zp = &app.help_win.z, .draw = .help },
        .{ .zp = &app.synth_win.z, .draw = .synth },
        .{ .zp = &app.rack.z, .draw = .rack },
    };
    sortWinEntries(items[0..]);

    // ① 点 (250,250)：命中 B 和 C，**不命中 A**（以前的实现会把 B/C 都提升→ A 掉到最底）
    const raised = raiseTopmostUnderCursor(&app, items[0..], 250, 250, 2000, 1200);
    try std.testing.expect(raised == &app.synth_win.z); // 只提升最上层的 B
    try std.testing.expect(app.synth_win.z > app.rack.z);
    try std.testing.expect(app.synth_win.z > app.help_win.z);
    try std.testing.expectEqual(@as(i32, 30), app.rack.z); // A 没动
    try std.testing.expectEqual(@as(i32, 10), app.help_win.z); // C 没动（关键：不得被抬到第二层）

    // ② 点 (50,50)：只命中 A → A 置顶
    const r2 = raiseTopmostUnderCursor(&app, items[0..], 50, 50, 2000, 1200);
    try std.testing.expect(r2 == &app.rack.z);
    try std.testing.expect(app.rack.z > app.synth_win.z);

    // ③ 点 A∩B 重叠区 (150,150)：A 在上 → 只有 A 提升，B 不动
    const z_b = app.synth_win.z;
    const r3 = raiseTopmostUnderCursor(&app, items[0..], 150, 150, 2000, 1200);
    try std.testing.expect(r3 == &app.rack.z);
    try std.testing.expectEqual(z_b, app.synth_win.z);

    // ④ 空白处（无窗口）→ 不提升
    try std.testing.expect(raiseTopmostUnderCursor(&app, items[0..], 3000, 3000, 2000, 1200) == null);

    // ⑤ 模态期间不动作（同 bringToFront 守卫）
    app.modal = .notice;
    const z_before = app.help_win.z;
    try std.testing.expect(raiseTopmostUnderCursor(&app, items[0..], 250, 250, 2000, 1200) == null);
    try std.testing.expectEqual(z_before, app.help_win.z);
    app.modal = null;
}

test "main: 拖放只有两片——播放列表网格内 vs 网格外" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    // 用播放列表**画过一帧后的几何**来判落点（与真实绘制同一套坐标）
    app.playlist.geom = .{ .lane_x = 300, .tracks_y = 120, .view_w = 600, .tracks_h = 400, .track_h = 40 };
    // 网格内 → 有落点（→ 建样式 + 放片段）
    try std.testing.expect(view_playlist.hitAt(&app, 400, 200) != null);
    // 网格外（左侧面板/时间尺/状态栏）→ 无落点（→ 只建样式）
    try std.testing.expect(view_playlist.hitAt(&app, 200, 200) == null);
    try std.testing.expect(view_playlist.hitAt(&app, 400, 50) == null);
    try std.testing.expect(view_playlist.hitAt(&app, 400, 600) == null);
    // 没有几何（未绘制/布局未初始化）→ 一律无落点
    app.playlist.geom = .{};
    try std.testing.expect(view_playlist.hitAt(&app, 400, 200) == null);
}

test "main: 拖放落点——鼓组编辑器只有在它是该点最上层窗口时才算命中" {
    // 回归：编辑器窗口是**浮在**播放列表上的；拖音频文件进去应该等价于该垫的 `+ 采样`，
    // 但被别的窗口压着时（看不见）就不能默默吃掉拖放——用户看到的是上层窗口。
    // 2026-12：鼓组编辑器已并入共用乐器窗（`.synth` 显示鼓组正文）。
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(@import("app.zig").default_mixer_channels);

    // 造一套鼓并打开它的编辑器（= synth_win 显示鼓组）
    const kit = app.addDrumkit("鼓组");
    try std.testing.expect(app.kitLayerAdd(kit, 36, null, ""));
    app.synth_win = .{ .open = true, .x = 100, .y = 100, .w = 400, .h = 300, .z = 50 };
    app.synth_win.target = .{ .instrument = kit };
    try std.testing.expect(app.kitEditTarget() != null);

    // ① 只有编辑器窗 → 内部命中、外部不命中
    try std.testing.expect(winIsTopAt(&app, .synth, 200, 200, 2000, 1200));
    try std.testing.expect(!winIsTopAt(&app, .synth, 600, 600, 2000, 1200));
    // ② 窗口一关 → 不命中；且“已经不是鼓组编辑器”了
    app.synth_win.open = false;
    try std.testing.expect(!winIsTopAt(&app, .synth, 200, 200, 2000, 1200));
    try std.testing.expect(app.kitEditTarget() == null);
    app.synth_win.open = true;
    // ③ 被 z 更高的窗口（调音台）压住重叠区 → 不算命中（下层不吃拖放）
    app.mixer_win = .{ .open = true, .x = 150, .y = 150, .w = 200, .h = 200, .z = 60 };
    try std.testing.expect(!winIsTopAt(&app, .synth, 200, 200, 2000, 1200)); // 重叠区
    try std.testing.expect(winIsTopAt(&app, .synth, 110, 110, 2000, 1200)); // 未重叠区仍命中
    // ④ 自己 z 更高 → 重叠区也算命中（就是“看得见的那一个”）
    app.synth_win.z = 70;
    try std.testing.expect(winIsTopAt(&app, .synth, 200, 200, 2000, 1200));
    // ⑤ z 更低（在后面）且不重叠的窗口不影响命中；波形窗也进 z 序
    app.mixer_win.z = 10;
    try std.testing.expect(winIsTopAt(&app, .synth, 200, 200, 2000, 1200));
    app.wave_win = .{ .open = true, .x = 180, .y = 180, .w = 100, .h = 100, .z = 40 };
    try std.testing.expect(winIsTopAt(&app, .synth, 200, 200, 2000, 1200)); // 在下面
    app.wave_win.z = 80;
    try std.testing.expect(!winIsTopAt(&app, .synth, 200, 200, 2000, 1200)); // 压在上面 → 吃不到拖放
    app.wave_win.open = false;
    try std.testing.expect(winIsTopAt(&app, .synth, 200, 200, 2000, 1200));
}

test "main: 大字号字体 = 普通字号的 4×（逻辑度量一致，不串 px_scale）" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var f = loadFont(alloc, io, 1.0, "") catch return error.SkipZigTest;
    defer f.deinit();
    var fb = makeBigFont(alloc, io, 1.0) orelse return error.SkipZigTest;
    defer fb.deinit();
    // 行高/字宽大致 4×（光栅化按 64 逻辑像素；度量已除回逻辑像素）
    try std.testing.expectApproxEqAbs(f.lineHeight() * 4.0, fb.lineHeight(), 2.0);
    try std.testing.expectApproxEqAbs(f.measure("120") * 4.0, fb.measure("120"), 6.0);
    // 字号翻倍后仍然能装进敲击测速的按钮（300 宽窗口 − 24 边 → 276）
    try std.testing.expect(fb.measure("999") < 276.0);
    // **菜单勾选槽**：BPM 菜单里“节拍器”被勾上时标签前缀**三个空格**。
    // 文字起点 = 菜单 x + 8，对勾占 x+5..x+15 → 三个空格只需至少 ~7px 的宽度；
    // 不依赖特定系统字体（Windows 微软雅黑 ≈10.8px，Linux Noto CJK 更窄但仍安全）。
    try std.testing.expect(f.measure("   ") >= 7.0);
    try std.testing.expect(f.measure("节拍器") + 16.0 + 12.0 < 140.0); // 菜单宽 140 里装得下（勾选槽 + 文字）
}

fn testSf2LibSetup(app: *App, alloc: std.mem.Allocator) !usize {
    // 假扫描缓存：一本库、两个音色（与真实扫描产物同形）
    var lib = soundfont_db.Cache{ .arena = std.heap.ArenaAllocator.init(alloc) };
    const progs_tmp = try alloc.alloc(soundfont_db.Program, 2);
    defer alloc.free(progs_tmp);
    progs_tmp[0] = .{ .bank = 0, .preset = 0, .name = try alloc.dupe(u8, "Grand Piano") };
    defer alloc.free(progs_tmp[0].name);
    progs_tmp[1] = .{ .bank = 0, .preset = 40, .name = try alloc.dupe(u8, "Violin") };
    defer alloc.free(progs_tmp[1].name);
    const fonts_tmp = try alloc.alloc(soundfont_db.Font, 1);
    defer alloc.free(fonts_tmp);
    fonts_tmp[0] = .{ .path = try alloc.dupe(u8, "/sf2/Lib.sf2"), .name = try alloc.dupe(u8, "Lib"), .programs = progs_tmp };
    defer alloc.free(fonts_tmp[0].path);
    defer alloc.free(fonts_tmp[0].name);
    lib.setFonts(fonts_tmp); // 深拷进 lib 自己的 arena
    app.sf2_lib = lib; // 所有权移交给 App
    app.appendSf2LibraryCategories();
    var ci: usize = 0;
    for (app.preset_lib.categories.items, 0..) |c, i| {
        if (c.sf2_font != null) ci = i;
    }
    return ci;
}

test "main: SF2 同一本库换音色——必须重建播放表（UI 变声音不变 的回归）" {
    // 实测 bug：右键 SF2 乐器→更换乐器→选**同一本书**的另一个音色：
    // 面板显示变了，但音频还在用旧播放表（路径相同 → 不走 detach → 以前没人重建表）。
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc, .sf2_cache = .{ .allocator = alloc } };
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(@import("app.zig").default_mixer_channels);
    const ci = try testSf2LibSetup(&app, alloc);

    // 建乐器（program 0），再把一本真 Bank 挂上（模拟"已经加载完成"）
    applySf2Choice(&app, .create_instrument, ci, .{ .sf2_program = 0 });
    const ti = app.instruments.items.len - 1;
    const fixture = try @import("sf2.zig").testFixture(alloc);
    defer alloc.free(fixture);
    var parsed = try @import("sf2.zig").parse(alloc, fixture);
    // fixture 只有一个 program；测试需要“同一本库里有两个音色” → 在 arena 里再塞一条 (0,40)
    {
        const aa = parsed.arena.allocator();
        const two = try aa.alloc(@import("sf2.zig").Program, 2);
        two[0] = parsed.programs[0];
        var p2 = parsed.programs[0];
        p2.preset = 40;
        p2.name = try aa.dupe(u8, "Violin");
        two[1] = p2;
        parsed.programs = two;
    }
    const box = try alloc.create(@import("sf2.zig").Bank);
    box.* = parsed;
    parsed = undefined;
    const bank_ref = try app.sf2_cache.keep("k|1|1", box);
    app.sf2Attach(ti, bank_ref, "k|1|1");
    const table_before = app.instruments.items[ti].sf2_table orelse return error.TestUnexpectedResult;

    // 换成同一本书的另一个音色（走「更换乐器」这条路）
    applySf2Choice(&app, .{ .change_instrument = @intCast(ti) }, ci, .{ .sf2_program = 1 });
    try std.testing.expectEqual(@as(u16, 40), app.instruments.items[ti].sf2_program);
    const table_after = app.instruments.items[ti].sf2_table orelse return error.TestUnexpectedResult;
    try std.testing.expect(table_after != table_before); // **必须是新表**
}

test "main: SF2 命名策略——未命名过跟音色自动改；命名过不动；清空回车恢复" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(@import("app.zig").default_mixer_channels);
    const ci = try testSf2LibSetup(&app, alloc);

    // 新建 → 自动命名
    applySf2Choice(&app, .create_instrument, ci, .{ .sf2_program = 0 });
    const ti = app.instruments.items.len - 1;
    try std.testing.expect(std.mem.indexOf(u8, app.instruments.items[ti].name, "Grand Piano") != null);

    // ① 没被用户命名过 → 「更换乐器」换音色时**自动名跟着变**（用户拍板：跟到改名为止）
    applySf2Choice(&app, .{ .change_instrument = @intCast(ti) }, ci, .{ .sf2_program = 1 });
    try std.testing.expect(std.mem.indexOf(u8, app.instruments.items[ti].name, "Violin") != null);

    // ② 用户改名后 → 换音色**不许**动名字
    _ = app.renameInstrumentByUser(ti, "我的钢琴");
    try std.testing.expect(app.instruments.items[ti].name_custom);
    applySf2Choice(&app, .{ .change_instrument = @intCast(ti) }, ci, .{ .sf2_program = 0 });
    try std.testing.expectEqualStrings("我的钢琴", app.instruments.items[ti].name);
    try std.testing.expectEqual(@as(u16, 0), app.instruments.items[ti].sf2_program);

    // ③ 清空回车恢复自动命名 → 名字回到当前音色
    try std.testing.expect(app.restoreAutoInstrumentName(ti));
    try std.testing.expect(!app.instruments.items[ti].name_custom);
    try std.testing.expect(std.mem.indexOf(u8, app.instruments.items[ti].name, "Grand Piano") != null);
}

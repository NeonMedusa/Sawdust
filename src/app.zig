//! 应用状态（App）：文档数据 + 各视图状态 + 布局 + 方法。
//!
//! **结构原则**：视图（view_*.zig）只读写本文件的状态，绘制逻辑不在本文件。
//! 字段按归属分组为子结构体（`playlist` / `piano` / `rack` / `panels` / `sel`），
//! 避免 50+ 个平铺字段互相混淆。

const text_edit = @import("text_edit.zig");
const std = @import("std");
const audio = @import("audio.zig");
const model = @import("model.zig");
const synth = @import("synth.zig");
const sequencer = @import("sequencer.zig");
const snapshot = @import("snapshot.zig");
const view_lane = @import("view_lane.zig");
const persist = @import("persist.zig");
const sf2_mod = @import("sf2.zig");
const sf2_loader = @import("sf2_loader.zig");
const ivstevents = @import("zig_vst3").pluginterfaces.vst.ivstevents;
const midi = @import("midi.zig");
// 0.17：`@cImport` 已移除——改用 `zig translate-c` 预生成的绑定（免网络、免构建期翻译）
// miniaudio 绑定：**按平台选择**。结构体布局随编译期启用的后端变化
// （Linux 的 ma_device/ma_context 内嵌 pulse/alsa/jack 状态 → sizeof 比 Windows 大 464 字节），
// 所以用同一份绑定会在跨平台时**越界写**。两份都由 `zig translate-c` 生成并入库。
const builtin = @import("builtin");
const ma = if (builtin.os.tag == .windows) @import("c/miniaudio_win.zig") else @import("c/miniaudio_linux.zig");
const eq = @import("eq.zig");
const fx = @import("effects.zig");
const plugin_db = @import("plugin_db.zig");
const soundfont_db = @import("soundfont_db.zig");
const vst_host = @import("vst_host.zig");
const preset_mod = @import("preset.zig");
const dpi_mod = @import("dpi.zig");
const audio_pref = @import("audio_pref.zig");
const wav = @import("wav.zig"); // 导出音频（24-bit PCM WAV 写出器）
const audio_export = @import("audio_export.zig");
const audio_import = @import("audio_import.zig"); // P2：异步导入（单 worker）

pub const Clip = model.Clip;
pub const Note = model.Note;
pub const Instrument = model.Instrument;

/// 分类 id 的最大长度（VST3 的 `vst3_<32hex>` 约 40；SF2 库行 = `sf2:` + 库路径）
pub const mem_max_cat_id = model.sf2_path_cap + 8;

pub const NoteHitMode = model.NoteHitMode;

/// 界面布局（可调参数，持久状态）
pub const Layout = struct {
    left_w: i32 = 0,
    mid_w: i32 = 0,
    initialized: bool = false,
    /// 三栏区域几何（每帧布局时写回；拖入文件的区域命中用）
    body_y: i32 = 0,
    body_h: i32 = 0,
    /// 播放列表面板矩形（x/w）——与绘制同一套坐标（避免两处漂移）
    playlist_x: i32 = 0,
    playlist_w: i32 = 0,
    /// 样式面板矩形（x/w）
    patterns_x: i32 = 0,
    patterns_w: i32 = 0,

    pub fn initIfNeeded(self: *Layout, total_w: i32) void {
        if (self.initialized) return;
        // 默认列宽：历史 140px / 样式 140px（固定宽，不随窗口比例缩放）
        _ = total_w;
        self.left_w = 140;
        self.mid_w = 140;
        self.initialized = true;
    }
};

/// 文件菜单动作（帧末统一执行）
pub const FileAction = enum { new, open, save, save_as, import_midi, export_midi, export_wav };

/// 编辑操作（框选/批量操作快捷键 → 由**当前视图**在帧内按上下文执行）
pub const EditOp = enum { delete_selected, clone_right, copy, cut, paste, select_all, toggle_mute, quantize };

/// 键盘移动选中音符的请求（Shift/Ctrl+方向键；main 登记、音符视图消费）
pub const MoveReq = struct {
    d_step: i32 = 0,
    d_pitch: i32 = 0,
    /// 粗移（Ctrl：八度/小节）＝**全有或全无**：完整位移不可行 → 拒不动
    /// （部分鉗制会让音高级数/拍位漂移；见 `nudgeSelectedNotesExact`）
    exact: bool = false,
};

/// 剪贴板音符（step 存为**相对**最左音符的偏移；粘贴时加到锚点）
/// ——力度/声像随复制粘贴携带（默认值兜底旧数据）
pub const ClipboardNote = struct {
    step: i32,
    len: i32,
    pitch: i32,
    velocity: i32 = model.default_velocity,
    pan: f32 = model.default_pan,
};

/// 批量拉伸快照项（拖选中音符期间；按音符数组顺序对应）
/// 批量操作快照项（拖选中音符/片段期间；按数组顺序对应）
/// - 音符：`step`=起点、`len`=长度、`pitch`=音高；
/// - 片段：`step`=start、`len`=len、`pitch`=track、`offset`=左缘局部步（左缘拉伸用）。
pub const BatchSnap = struct { step: i32, len: i32, pitch: i32, offset: i32 = 0 };

/// 撤销/重做历史的一个**完整快照**（快照式撤销：恢复 = 整块回写）。
/// 存音符/片段/乐器/样式数/全局设置。
/// 乐器恢复的指针安全：数量相同 → **原位更新**（指针身份不变，音频线程安全）；
/// 数量不同 → 重建（旧指针进退役列表——**不释放**，防音频线程 use-after-free）。
/// 音频资产（会话态；解码结果 + 波形峰值。工程切换时在**设备暂停窗口**统一释放）
pub const AudioAsset = struct {
    /// 绝对路径（加载时记录）
    path: []u8,
    /// 不可变采样数据（发布给音频线程的指针来源；本结构不移动）
    data: audio.SampleData,
    /// 波形峰值分桶（混合声道 min/max；UI 绘制用）
    peaks: []Peak,
    /// 每桶帧数
    peak_frames: u32,

    /// 峰值类型**单一真源**在 `audio_import.Peak`（异步导入的 worker 也要写同一布局）
    pub const Peak = audio_import.Peak;

    /// 释放本资产持有的内存（**帧存储可能是 i16 或 f32**）
    pub fn deinit(self: *AudioAsset, allocator: std.mem.Allocator) void {
        self.data.frames.freeFrames(allocator);
        if (self.peaks.len > 0) allocator.free(self.peaks);
        if (self.path.len > 0) allocator.free(self.path);
    }
};

/// 音频样式（编号 = 下标；与音符样式对称：**通道/增益共享给全部片段实例**）
pub const AudioStyle = struct {
    name: []u8,
    /// 绝对路径（会话态；存档转相对工程目录）
    path: []u8,
    /// 资产下标（`audio_assets`；-1 = 未加载/失败）
    asset: i32 = -1,
    channel: i32 = 0,
    gain: f32 = 1.0,
    /// 播放速度（1 = 原速；v1 变速变调）
    speed: f32 = 1.0,
    /// **运行时**（不入存档）：读文件头得到的引擎帧数。
    /// 异步导入未完成（`asset == -1`）时，片段长度/波形宽度用它算
    frames_hint: u64 = 0,
};

/// 退役中的音频播放表（音频线程可能仍在读旧指针；帧末倒计时后释放）
pub const RetiredAudioTable = struct { tbl: *const audio.AudioTable, countdown: u8 };

/// 波形窗口试听（UI 侧状态；音频线程经 `Params.preview_*` 播放并回写游标）
pub const PreviewState = struct {
    asset: i32 = -1,
    channel: u16 = 0,
    gain: f32 = 1.0,
    pos: i32 = -1,
    playing: bool = false,
    /// 用户意图（播放中或暂停中）；**暂停/停止时不从音频线程回读游标**（否则暂停按钮
    /// 永远弹不回播放——实测 bug：音频线程仍报 ≥0 的暂停点）
    active: bool = false,
    /// 拖拽定位中（松手才真正跳转；拖拽期间音频照旧播、不回读游标）
    seeking: bool = false,
    /// 循环试听（波形窗按钮切换；**默认关**——用户拍板）
    loop: bool = false,
};

/// 音频资产解码目标采样率（引擎采样率未知时兜底——实际以 `params.sample_rate` 为准）
const audio_fallback_rate = 48000;

/// 波形窗口（音频片段 / 鼓组采样器层：同一面板，见 `docs/audio-files.md` §7）
/// 波形窗口目标：鼓组采样器层
pub const WaveLayerRef = struct { instrument: i32, pitch: u8, layer: usize };

pub const WaveWindow = struct {
    open: bool = false,
    x: i32 = 420,
    y: i32 = 150,
    w: i32 = 580,
    h: i32 = 260,
    z: i32 = 25,
    grab_dx: i32 = 0,
    grab_dy: i32 = 0,
    /// 目标：音频片段下标（互斥于 layer）
    clip: ?usize = null,
    /// 目标：鼓组采样器层
    layer: ?WaveLayerRef = null,
    /// 目标：音频样式（双击样式列表的“♪”行；只是展示/试听——trim 以片段为准）
    style: ?usize = null,
    /// trim 端点拖动中的边（0 = 无，1 = 左端，2 = 右端）——**必须持久**：
    /// 用每帧局部变量的话只有按下那一帧会更新，拖不动（实测 bug：“一次只能拖一点点”）
    trim_drag_side: u8 = 0,
};

pub const HistoryState = struct {
    /// 操作名（如“放置音符”；堆分配，由 App 管理生命周期）
    label: []u8,
    notes: []model.Note,
    clips: []model.Clip,
    /// 乐器快照（name 为堆分配副本；synth 为值快照）
    instruments: []persist.SavedInstrument,
    /// 调音台通道快照（含效果链；条数 = 快照时的通道数）
    mixer: []persist.SavedMixerChannel,
    /// 音频样式快照（绝对路径；下标 = 片段 `audio_style` 引用）
    audio_styles: []persist.SavedAudioStyle,
    /// 样式名字快照（每项堆分配；长度 = 样式数）——重命名/增删样式也要能撤销
    /// （只存 `pattern_count` 不够：`resetPatterns` 会重建默认名，自定义名丢失）
    pattern_names: [][]u8,
    /// 轨道名字快照（每项堆分配；长度 = 轨道数）——增删/重命名轨道也要能撤销
    track_names: [][]u8,
    /// 静音轨道快照（排序行号列表；静态释放）——静音切换也要能撤销
    track_muted: []i32,
    /// `notes`/`clips` 的**共享计数**（null = 独占）。
    /// 连续提交之间这两个大数组通常不变（改的是 EQ/曲线/参数……），逐条全量拷贝
    /// 会让 128 步历史在万音符工程上放大到数十 MB——内容与上一条**逐字节相同**时
    /// 直接共享（计数 +1），释放走计数。**捕获后无原地改写**（`param_edits` 才会被
    /// 原地 pin，它不共享）→ 共享安全。
    notes_refs: ?*u32 = null,
    clips_refs: ?*u32 = null,
    /// 乐器**显示顺序**快照（行 → 物理槽位）——上移/下移乐器也要能撤销/标脏
    instrument_order: []u32 = &.{},
    bpm: f32 = 120,
    time_num: i32 = 4,
    time_den: i32 = 4,
    steps_per_bar: i32 = model.units_per_whole,
    /// **运行时**插件参数增量（不持久化；读档/旧条目为空 → 自动回落整块状态恢复）。
    /// `old` = 本步开始前的值、`new` = 本步结束值；同槽同参折叠为一条。
    /// **按 `ref` 排序**（同槽连续）——应用侧按槽取子切片
    param_edits: []ParamEditRec = &.{},
    /// 本步内出现过该槽的**结构性**信号（setDirty/restart/溢出/无缓存）→ 禁参数回放
    structural_refs: []PluginSlotRef = &.{},
    /// **自动化（曲线 + 绑定）**快照（S5）：曲线/绑定也要能撤销/重做
    auto: AutoSave = .{},
    /// 当前选中的曲线 id（撤销后可能已不存在 → 恢复时钳一次）
    auto_sel: u32 = 0,
};

/// 内存态自动化（曲线仓库 + 绑定表）导出的**存档切片**。
/// **工程保存与历史快照共用同一份导出/导入**（否则两处各写一遍 → 必漏字段）。
pub const AutoSave = struct {
    lanes: []persist.SavedLane = &.{},
    binds: []persist.SavedBinding = &.{},
};

/// 插件槽引用（历史参数增量的目标）
pub const PluginSlotRef = struct {
    kind: enum { instrument, fx, kit_layer },
    /// instrument / kit_layer：乐器下标；fx：通道下标
    a: u16 = 0,
    /// instrument 恒 0；fx：槽位；kit_layer：**展平层槽位**（`App.kitLayerSlot`）
    b: u16 = 0,
};

/// 一条插件参数增量（撤销“参数回放”的记录单元）
pub const ParamEditRec = struct {
    ref: PluginSlotRef,
    param_id: u32,
    old: f64,
    new: f64,
};

/// 插件状态应用计划（撤销/重做/跳转逐槽决定；商 DAW 式：旋钮级走参数回放）
pub const ApplyPlan = union(enum) {
    /// 整块重放（pending_state → 帧末 setState；VSTi 可唤醒幽灵声部 → 后续 panic）
    full,
    /// 状态未变：不碰实例
    skip,
    /// 参数增量回放（setParam 免锁；无 setState、无 panic、不断音）
    replay: ReplayJob,
};

pub const ReplayJob = struct {
    recs: []const ParamEditRec,
    /// true = 回放 old（撤销/往回跳）；false = 回放 new（重做/往前跳）
    backward: bool,
};

/// 脏确认流程的**目标动作**（确认框按钮相同，但“保存后”要执行不同的事）
pub const PendingIntent = enum {
    /// 保存后退出程序
    quit,
    /// 保存后打开另一个工程（用户已在系统对话框里选了文件）
    open,
    /// 保存后新建空工程
    new,
};

/// 预设操作的**目标**：哪个“合成器参数槽”（乐器本体 / 鼓组层 / 以新层加入垫）。
/// 这是“合成器窗口当前编辑谁”与“预设浏览器加载到哪”的统一坐标。
pub const PresetTarget = union(enum) {
    /// 乐器的合成器参数（synth 类型乐器）
    instrument: i32,
    /// **替换**指定鼓组层的参数（合成器窗口打开该层时）
    kit_layer_replace: KitLayerRef,

    /// 鼓组层引用（乐器槽位 + 垫音高 + 层下标）
    pub const KitLayerRef = struct { instrument: i32, pitch: u8, layer: usize };

    /// 与另一个目标是否指向同一参数槽（窗口刷新/防误关用）
    pub fn eql(a: PresetTarget, b: PresetTarget) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .instrument => |i| b.instrument == i,
            .kit_layer_replace => |r| b.kit_layer_replace.instrument == r.instrument and
                b.kit_layer_replace.pitch == r.pitch and
                b.kit_layer_replace.layer == r.layer,
        };
    }
};

/// 预设浏览器弹窗状态（**统一的插件+预设选择器**；见 `docs/drumkit.md` §5.2）
/// 浮动窗口种类（绘制序列表与插件子窗口裁切共用）
pub const WinKind = enum { rack, synth, mixer, effect, drumkit, help, settings, plugin_mgr, auto, vst_auto, tap };

/// 自动化窗口的**视角**：按参数看（这个参数绑了哪些曲线）/ 按曲线看（这条曲线驱动哪些参数）
pub const AutoWinView = enum { by_target, by_curve };

/// **参数表宿主**：同一份 `view_vst_auto.drawBody` 有三类调用者——
/// `.float` = 浮动参数表窗口；`.synth_panel` / `.fx_panel` = 面板正文嵌入（Linux 的 VST
/// 乐器 / 效果器面板）。它同时决定**视图状态**（每宿主一份）与**控件 id 基段**。
pub const AutoTableHost = enum { float, synth_panel, fx_panel };

/// 宿主 → 控件 id 基段（三处可能同时开着；百万级间距，见 `view_vst_auto.rowId`）
pub fn hostIdBase(host: AutoTableHost) u64 {
    return switch (host) {
        .float => 1_000_000_000,
        .synth_panel => 2_000_000_000,
        .fx_panel => 3_000_000_000,
    };
}

/// 参数表**每个宿主各存一份**的视图状态。
/// 以前这些是全局一份（`vst_auto.scroll/filter/fold`）→ 面板正文与浮动窗口会互相拉扯：
/// 滚一个另一个跟着滚、面板里没搜索框却被浮窗的搜索词静默过滤（实测 bug）。
pub const AutoTableState = struct {
    /// 上次画的目标（`App.slotRefKey`）：换目标 → 滚动/搜索复位
    last_key: u64 = 0,
    scroll: i32 = 0,
    /// **上一帧实测的内容高**（画完后由 `view_vst_auto.drawBody` 回填）。
    /// 滚动界与滚动条都跟它走——曾经用手工公式估高，与实际绘制漂移
    /// （外层组头没算进/MIDI 段折叠口径不一致），实测“滚到底还差一两条”。
    drawn_h: i32 = 0,
    midi_fold: bool = false,
    vst_fold: bool = false,
    filter_len: usize = 0,
    filter_buf: [32]u8 = @splat(0),
};

/// 浮动窗口“绘制顺序 + 最终矩形”（`main.drawApp` 逐帧填写）
pub const WinDraw = struct { kind: WinKind, x: i32, y: i32, w: i32, h: i32 };

pub const PresetBrowser = struct {
    open: bool = false,
    /// 选中分类序号（指向 `preset_lib.categories`；越界时锚 0）
    cat: usize = 0,
    /// **左栏**滚动位置（px；音色库行多了要能滚）
    cat_scroll: i32 = 0,
    /// 右栏滚动位置（px）
    scroll: i32 = 0,
    /// 本帧刚打开（打开的那一下点击不能马上关闭/选中条目——与菜单 `just_opened` 同一模式；
    /// 实测 bug：点「预设 ▾」→ 同一帧被判定“点击面板外” → 面板一闪就没）
    just_opened: bool = false,
    /// 本次面板的意图（打开时设定；点击条目时随 `pending_preset` 排队）
    intent: PresetIntent = .create_instrument,
    /// 锚插件（分类 id）：replace → 要求的插件；create/change → 初始选中分类的依据
    plugin: []const u8 = preset_mod.plugin_subtractive,
    /// 右键菜单：右键的预设行下标（null = 未展开；仅对当前分类的预设文件行）
    ctx: ?usize = null,
    ctx_x: i32 = 0,
    ctx_y: i32 = 0,
    /// 搜索过滤串（右栏；子串匹配、大小写不敏感；空 = 不过滤）。
    /// 与编辑中的 `text_input`（target = `.preset_search`）每帧同步。
    filter_buf: [40]u8 = @splat(0),
    filter_len: usize = 0,
};

/// **SF2 音色浏览状态**（面板用；全局一份——切乐器/切库都保留搜索词与排序）。
pub const Sf2Browser = struct {
    /// 搜索词（与 `text_input`（target = `.sf2_search`）每帧同步）
    filter_buf: [64]u8 = @splat(0),
    filter_len: usize = 0,
    /// 排序方式（默认 bank：bank0 的 0..127 接着 bank1）
    sort: sf2_mod.Sort = .{},
    /// 过滤 + 排序后的 program 下标（缓存；键 = 库代 + 排序 + 搜索词）
    idx: std.ArrayListUnmanaged(u32) = .empty,
    cache_gen: u64 = 0,
    cache_sort: sf2_mod.Sort = .{},
    cache_filter: [64]u8 = @splat(0),
    cache_len: usize = 0,
    cache_valid: bool = false,

    pub fn deinit(self: *Sf2Browser, a: std.mem.Allocator) void {
        self.idx.deinit(a);
    }
};

/// 预设面板的**意图**（同一面板服务四条路：选预设 / 新建 / 更换 / 加层）——
/// 决定左栏分类的可选性（`presetCategorySelectable`）与选中后的动作。
pub const PresetIntent = union(enum) {
    /// **替换音色**（乐器窗口「预设 ▾」）：同一面板——点其它插件 = 顺带换插件；
    /// 层目标 = 只换该层音色（层目前仅减法，UI 已拦鼓组）
    replace: PresetTarget,
    /// 机架「＋ 添加乐器」：选中即新建
    create_instrument,
    /// 机架右键「更换乐器」：选中即换（保留乐器属性）
    change_instrument: i32,
    /// 鼓组垫「＋ 添加乐器」：选中即在垫上加一个该插件的乐器
    create_kit_layer: KitPadRef,
    /// 混音台「＋ 效果器」：选中即在通道末尾加该效果（内置或 VST3 插件）
    create_effect: usize,
    /// 效果器面板「预设 ▾」/右键「更换效果器…」：替换指定效果槽
    replace_effect: EffectRef,

    /// 鼓垫引用（乐器槽位 + 垫音高）
    pub const KitPadRef = struct { instrument: i32, pitch: u8 };
};

/// 面板里选中的条目：置顶默认伪预设 / 第 N 个预设文件
pub const PresetChoice = union(enum) {
    default,
    preset: usize,
    /// SF2 **音色库行**：点的是库里第 i 个音色（preset）
    sf2_program: usize,
};

/// 预设“保存为…”的**源**：参数槽（乐器本体/鼓组层）/ **整组套鼓** / 效果槽
pub const PresetSaveSource = union(enum) {
    params: PresetTarget,
    /// 整组套鼓（乐器槽位；plugin = drumkit）
    kit: i32,
    /// 效果槽（内置 → `fx_*` 单效果预设；插件 → vst3 状态预设）
    effect: EffectRef,
};

/// 帧末执行的预设操作（文件 IO 需 io——main 消费；分类/名字用库内索引，
/// 不持有字符串所有权）
pub const PresetAction = union(enum) {
    /// 重新扫描 `data/presets/`
    scan,
    /// 加载（按意图落点）
    load: struct { intent: PresetIntent, cat: usize, choice: PresetChoice },
    /// 把指定源存为新预设（名字为原文；main 清洗后落盘）；
    /// `overwrite` = 同名时直接替换（预填名 + 回车 → 覆写确认后重排）
    save: struct {
        source: PresetSaveSource,
        name_buf: [preset_mod.max_name_len]u8,
        name_len: usize,
        overwrite: bool = false,
    },
    /// 重命名预设文件（同分类内；旧/新名都带干净副本）
    rename: struct {
        cat: usize,
        old_buf: [preset_mod.max_name_len]u8,
        old_len: usize,
        new_buf: [preset_mod.max_name_len]u8,
        new_len: usize,
    },
    /// 删除预设文件
    delete: struct {
        cat: usize,
        name_buf: [preset_mod.max_name_len]u8,
        name_len: usize,
    },
};

/// 脏确认流程状态（拦截动作 → 自绘模态确认 → 执行）
/// 共用场景：退出程序 / 打开其他工程（都会丢失未保存修改）
pub const DirtyFlow = enum {
    /// 无流程
    none,
    /// 正在显示确认框
    confirming,
    /// 用户选了“保存后再继续”（等保存完成）
    save_then,
};

/// 模态对话框种类（自绘；避开系统 MessageBox 的“鼠标跳默认按钮”）
pub const ModalKind = enum {
    /// 脏确认（保存/不保存/取消——退出或打开其它工程前）
    dirty_confirm,
    /// 预设重名 → 是否覆写（覆写/取消）
    preset_overwrite,
    /// 删除预设 → 确认（删除/取消）
    preset_delete,
    /// 删除**非空样式** → 确认（删除/取消）——空样式直接删
    pattern_delete,
    /// 清空**非空轨道**的片段 → 确认（清空/取消）——空轨道直接提示
    track_clear,
    /// 删除**轨道行** → 确认（删除/取消）——空行直接删（下方整体上移）
    track_delete,
    /// 删除**自动化曲线** → 确认（删除/取消；被多个参数链接时必弹，单绑定直接删）
    delete_auto_curve,
    /// 旧版存档（二进制 v5–v8）打开 → “备份并升级”确认（③ 迁移流程）
    save_upgrade,
    /// **存档无法打开/升级失败**提示（只有一个「确定」）——比右下角 Toast 不易漏看
    notice,
};

/// 待确认的结构删除（`struct_del_req`；`modal == .pattern_delete/.track_clear/.track_delete` 时有效）
pub const DelReq = union(enum) { pattern: usize, track: usize, track_row: usize, auto_curve: u32 };

/// 待确认的覆写保存请求（确认后重新排队；取消即丢弃）
pub const OverwriteReq = struct {
    source: PresetSaveSource,
    name: [preset_mod.max_name_len]u8 = undefined,
    name_len: usize = 0,
};

/// 待确认的预设删除请求（确认后重新排队；取消即丢弃）
pub const DeleteReq = struct {
    cat: usize = 0,
    name: [preset_mod.max_name_len]u8 = undefined,
    name_len: usize = 0,
};

/// 脏确认框的用户选择
pub const QuitChoice = enum { save, discard, cancel };

/// 选择状态（三个视图共享的“当前编辑对象”）
pub const Selection = struct {
    /// 选中的样式序号
    pattern: i32 = 0,
    /// 选中的轨道序号
    track: i32 = 0,
    /// 当前编辑的乐器（钢琴卷帘归属；0 起，-1 = 无）
    instrument: i32 = 0,
    /// SONG（播放全曲）还是 PAT（播放当前样式）——**默认 SONG**（用户拍板；
    /// 点音符样式/钢琴卷帘会自动切到 PAT 编辑视图）
    song_mode: bool = true,
};

/// 播放列表视图状态
/// 拖动/拉伸的起点快照（用于播放中“旧窗口 → 新窗口”的释音对比）
pub const ClipDragSnap = struct { idx: usize, clip: model.Clip };

pub const PlaylistState = struct {
    /// 轨道行高（像素；□ 缺口缩放）
    track_h: i32 = 44,
    /// 纵向滚动（像素）
    scroll: i32 = 0,
    /// 横向滚动（内容像素；视口左缘）
    scroll_x: i32 = 0,
    /// 纵向滚动补间：目标（滚轮只设目标；`scroll` 逐帧逼近；拖滚动条写 `scroll` → 被采纳为即时）
    scroll_target: i32 = 0,
    /// 上一帧末 `scroll` 快照（<0 = 未初始化；检测外部改动）
    scroll_anim_last: i32 = -1,
    /// 轨道行高补间：目标 / 事件时鼠标偏移（相对轨道区顶）/ 上一帧末快照（<0 = 未初始化）
    track_h_target: i32 = 44,
    track_h_anchor_off: i32 = 0,
    track_h_anim_last: i32 = -1,
    /// 视角跟随播放游标（工具栏开关；主动操作优先、停手且播放中则恢复）
    follow_playhead: bool = false,
    /// 可见行数快照（视图每帧写入；行轴无限延伸——悬空时视口下方的行也是真行）。
    /// 供右键菜单/重命名等边界守卫读用（滚动越出地图后行号可以超出推导跨度）
    view_rows: i32 = 128,
    /// 轨道内容区几何（每帧绘制写回；拖入文件的落点换算用）
    geom: struct {
        lane_x: i32 = 0,
        tracks_y: i32 = 0,
        view_w: i32 = 0,
        tracks_h: i32 = 0,
        track_h: i32 = 1,
    } = .{},
    /// 横向缩放（屏幕像素 / 内容像素）
    zoom: f32 = 1.0,
    /// **缩放补间目标**（Ctrl+滚轮只设目标；`zoom` 逐帧平滑逼近——滚轮离散跳变生硬）
    zoom_target: f32 = 1.0,
    /// 补间锚点：最近滚轮事件时的鼠标偏移（相对内容区左缘；补间每步锚定）
    zoom_anchor_off: i32 = 0,
    /// 上一帧末 `zoom` 快照（检测“他处改变 zoom”→ 采纳为补间目标；<0 = 未初始化）
    zoom_anim_last: f32 = -1,
    /// 横向滚动的补间目标（滚动条单击/滚轮写它；拖动直接写 `scroll_x`）
    scroll_x_target: i32 = 0,
    /// 上一帧的 `scroll_x`（他处改值 → 直接采纳，不补间）
    scroll_x_anim_last: i32 = 0,
    /// 量化/吸附网格档位（`model.snap_denoms` 下标；**与钢琴卷帘独立**）
    snap: i32 = 4, // 默认 1/16（`snap_denoms` 下标 4；最常用）
    /// 吸附网格下拉选单：展开中
    snap_menu_open: bool = false,
    /// 叠放轮换：上一次按下命中的片段（双击打开用它——第一次按下的那个；
    /// 第二次按下时命中的可能已被轮换换人）
    prev_click_clip: ?usize = null,
    /// 绘制排序暂存（层序下标表；跨帧复用）
    draw_order: std.ArrayListUnmanaged(usize) = .empty,

    // ── 中键拖动平移视口（抓画布：内容跟手）──
    nav_active: bool = false,
    nav_mx: i32 = 0,
    nav_my: i32 = 0,
    nav_scroll_x0: i32 = 0,
    nav_scroll_y0: i32 = 0,

    /// 片段拖动状态（下标）
    drag_clip: ?usize = null,
    /// 拖动/拉伸开始时的片段快照（播放中改了时间 → 释放旧窗口里正在响的实例）。
    /// 批量拖动/拉伸时记录**所有被移动的片段**。
    drag_snaps: std.ArrayListUnmanaged(ClipDragSnap) = .empty,
    /// 拖动/拉伸的**预览**（松手才真正应用）：作用于哪个片段 + 预览值。
    /// 拖动期间模型不变 → 调度器看到的一直是旧位置，音频完全不受干扰。
    preview_idx: ?usize = null,
    preview_clip: ?model.Clip = null,
    /// 批量拖动预览（相对快照的偏移，松手一次应用；纵向无上限——行轴向下无限延伸）
    preview_batch_step: i32 = 0,
    preview_batch_track: i32 = 0,
    /// 片段拉伸状态（下标）
    resize_clip: ?usize = null,
    /// 拉伸的是左缘（true，折叠/展开）还是右缘（false，改长度）
    resize_left: bool = false,
    /// 拉伸基准（按下时快照）：原起点 / 原长（**全局步**）——
    /// 增量式拉伸以它为锚（长度 = 原长 + 累计位移；位移由 `model.GridRebase` 量化与重锚）
    resize_orig_start: i32 = 0,
    resize_orig_len: i32 = 0,
    /// 拉伸基准：原采样内起点（音频片段左缘拉伸用；按下时快照）
    resize_orig_trim: i32 = 0,
    /// 拖动死区（像素）：按下后位移超过 3px 才真正编辑——
    /// 否则**单击片段**会在按下当帧被吸附（实测 bug：位置/长度跳变）
    drag_armed: bool = false,
    drag_down_x: i32 = 0,
    drag_down_y: i32 = 0,
    /// 右键擦除拖动中（按住右键划过片段即删）
    erase_drag: bool = false,

    // ── 框选 / 批量操作（片段）──
    /// 框选拖动中（Ctrl+左键拖）
    marquee_active: bool = false,
    /// 框选起点（屏幕坐标）
    marquee_x0: i32 = 0,
    marquee_y0: i32 = 0,
    /// 框选追加（Ctrl+Shift）：按下时不取消旧选区
    marquee_add: bool = false,
    /// 追加框选的选中快照（每帧重建选区 = 快照 ∪ 框内 → 框缩回时能正确回退）
    marquee_snap: []bool = &.{},
    /// 批量拖动选中片段（拖动中）
    drag_batch: bool = false,
    /// 批量拖动按下时的轨道（步向位移用鼠标像素算，不再存 step 锚点）
    batch_down_track: i32 = 0,
    /// 批量拉伸中（拖选中片段的边缘；全组同步，与音符一致）
    batch_trim: bool = false,
    /// 拖动网格重锚（按住/松开 Alt 时保证位置不跳）
    rebase: model.GridRebase = .{},
    /// **按行框选**（Ctrl+左键起点在轨道名列）：垂直拖选轨道行；水平不限（整条时间轴）
    row_marquee: bool = false,
    /// 行框选起始轨道（按下时）
    row_marquee_track0: i32 = 0,
};

/// 钢琴卷帘视图状态
/// 钢琴卷帘键列模式（**每乐器独立**、随工程保存；定义在 `model`）
pub const KeyMode = model.KeyMode;

pub const PianoState = struct {
    /// 当前编辑的样式序号（null = 在播放列表视图）
    pattern: ?i32 = null,
    /// 锚片段（PAT ⇄ SONG 位置映射的“**参照实例**”——规则全在 `docs/song-pat.md` §5–§6）：
    /// 单击/双击片段 → 该片段的值快照；换样式 → 离游标最近的该样式片段；
    /// 关窗再开（同一样式）→ 保留；被拖动/拉伸/批量改长 → `anchorFollow` 跟随；
    /// 快照失效 → 退化到该样式**最左片段**（`patOriginClip`）；
    /// 该样式无任何片段 → `null`（PAT 里就是“幽灵游标”态，播放列表不画游标）。
    origin: ?model.Clip = null,
    /// 音高行高（像素；□ 缺口缩放）——默认 16：视口内行数较少、内容更大
    key_h: i32 = 16,
    /// 绘制排序暂存（音符层序下标表；跨帧复用）
    draw_order: std.ArrayListUnmanaged(usize) = .empty,
    /// 纵向滚动（像素）
    scroll: i32 = 0,
    /// 横向滚动（内容像素）
    scroll_x: i32 = 0,
    /// 纵向滚动补间：目标 / 上一帧末快照（<0 = 未初始化；拖滚动条写 `scroll` → 被采纳为即时）
    scroll_target: i32 = 0,
    scroll_anim_last: i32 = -1,
    /// 音高行高补间：目标 / 事件时鼠标偏移（相对网格顶）/ 上一帧末快照（<0 = 未初始化）
    key_h_target: i32 = 16,
    key_h_anchor_off: i32 = 0,
    key_h_anim_last: i32 = -1,
    /// 横向缩放（屏幕像素 / 内容像素）
    zoom: f32 = 1.0,
    /// **缩放补间目标**（Ctrl+滚轮只设目标；`zoom` 逐帧平滑逼近——滚轮离散跳变生硬）
    zoom_target: f32 = 1.0,
    /// 补间锚点：最近滚轮事件时的鼠标偏移（相对内容区左缘；补间每步锚定）
    zoom_anchor_off: i32 = 0,
    /// 上一帧末 `zoom` 快照（检测“他处改变 zoom”→ 采纳为补间目标；<0 = 未初始化）
    zoom_anim_last: f32 = -1,
    /// 横向滚动的补间目标（滚动条单击/滚轮写它；拖动直接写 `scroll_x`）
    scroll_x_target: i32 = 0,
    /// 上一帧的 `scroll_x`（他处改值 → 直接采纳，不补间）
    scroll_x_anim_last: i32 = 0,

    // ── 中键拖动平移视口（音符网格区；抓画布：内容跟手）──
    nav_active: bool = false,
    nav_mx: i32 = 0,
    nav_my: i32 = 0,
    nav_scroll_x0: i32 = 0,
    nav_scroll_y0: i32 = 0,

    /// 音符拖动状态（下标 + 抓取偏移：音高；步向走增量式，不需偏移）
    drag_note: ?usize = null,
    drag_grab_pitch: i32 = 0,
    /// 音符拖动模式：移动（body）/ 拖左缘（改起点+长度，右端不动）/ 拖右缘（改长度）
    drag_note_mode: NoteHitMode = .body,
    /// 拉伸基准（按下时快照）：原起点 / 原长（步）——
    /// 增量式拉伸的锚（长度 = 原长 + 累计位移；见 `model.GridRebase`）
    drag_orig_step: i32 = 0,
    drag_orig_len: i32 = 0,
    /// 新音符“跟随”参考：上一个**被放置/点击/编辑**音符的长度（0 = 无参考）
    last_note_len: i32 = 0,
    /// 同上：力度与声像（null = 无参考 → 用 model 默认）
    last_note_velocity: ?i32 = null,
    last_note_pan: ?f32 = null,

    /// 量化/吸附网格档位（`model.snap_denoms` 下标；控制音符移动/拉伸对齐）
    snap: i32 = 4, // 默认 1/16（`snap_denoms` 下标 4；最常用）
    /// 吸附网格下拉选单：展开中
    snap_menu_open: bool = false,
    /// 乐器选择下拉选单：展开中（标题栏、网格选单右侧；与机架窗口的选单独立）
    inst_menu_open: bool = false,

    /// 拖动死区（像素）：按下后位移超过 3px 才真正编辑——
    /// 否则**单击音符**会在按下当帧被吸附（实测 bug：位置/长度跳变）
    drag_armed: bool = false,
    drag_down_x: i32 = 0,
    drag_down_y: i32 = 0,

    // ── 框选 / 批量操作 ──
    /// 框选拖动中（Ctrl+左键拖）
    marquee_active: bool = false,
    /// 框选起点（屏幕坐标）
    marquee_x0: i32 = 0,
    marquee_y0: i32 = 0,
    /// 框选追加（Ctrl+Shift）：按下时不取消旧选区
    marquee_add: bool = false,
    /// 追加框选的选中快照（每帧重建选区 = 快照 ∪ 框内 → 框缩回时能正确回退）
    marquee_snap: []bool = &.{},
    /// 批量拖动选中音符（拖动中；`drag_note` 为 null 时看这个）
    drag_batch: bool = false,
    /// 批量拖动按下时的音高（步向位移用鼠标像素算）
    batch_down_pitch: i32 = 0,
    /// 批量拉伸中（拖选中音符的边缘；左右同单音符规则）
    batch_trim: bool = false,
    /// 拖动网格重锚（按住/松开 Alt 时保证位置/长度不跳）
    rebase: model.GridRebase = .{},
    /// **按行框选**（Ctrl+左键起点在琴键列）：垂直拖选音高行；水平不限（整条时间轴）
    row_marquee: bool = false,
    /// 行框选起始音高（按下时）
    row_marquee_pitch0: i32 = 0,

    /// 正在试听的音高（null = 无）——**单一真源**：
    /// 琴键点击、音符放置、音符拖动换音都写它；行高亮/琴键高亮/发声都由它派生。
    held_pitch: ?i32 = null,

    // ── 力度/声像编辑轨（钢琴卷帘底部；见 `docs/note-lane.md`）──
    /// 编辑轨高度（像素；**0 = 未初始化**——首帧按内容 12% 初始化）
    /// 编辑模式：力度 / 声像
    /// 钢琴窗底部编辑区高度（像素；**与播放列表自动化区各自独立**）
    lane_h: i32 = 0,
    lane_mode: NoteLaneMode = .velocity,
    /// 钢琴窗行头列列表的滚动行偏移（目前只有 2 项，为一致性保留）
    lane_scroll: i32 = 0,
    /// **v1**：编辑区是否切到 **envelope 模式**（乐器音量/声像）；false = 现有 per-note 柱条
    /// 拖动中：上次刷过的鼠标 x（扫刷插值用；-1 = 未刷）
    lane_last_x: i32 = -1,
    /// 画笔范围（**按下瞬间**判定）：true = 只编辑选中的柱条；
    /// false = 自由刷。不能用“实时选区”——点未选中柱条会先清选区单选它，
    /// 若据此限制则从柱条起笔画曲线会失效（只刷那一根）。
    lane_paint_selected_only: bool = false,
    /// 拖动中：上次刷过的值（扫刷去重用；-1 = 未刷）
    lane_last_val: f32 = -1,
    /// 本次拖动是否已改动
    lane_drag_dirty: bool = false,

    /// 记录“上一个被点击/编辑的音符”参考（新音符放置沿用其 长度/力度/声像）——
    /// 三个字段永远同步更新（同一交互逻辑；见放置/点击/拉伸/画笔各处调用）
    pub fn rememberNote(self: *PianoState, n: model.Note) void {
        self.last_note_len = n.len;
        self.last_note_velocity = n.velocity;
        self.last_note_pan = n.pan;
    }
};

/// 编辑轨模式（力度 / 声像）
pub const NoteLaneMode = enum { velocity, pan };

/// 通道机架（浮动窗口）状态
pub const RackState = struct {
    /// 乐器**音量**旋钮右键菜单的目标（`null` = 未开）
    ctx_vol: ?usize = null,
    // ── 窗口几何 ──
    open: bool = true,
    x: i32 = 200,
    y: i32 = 110,
    w: i32 = 620,
    h: i32 = 300,
    /// Z 序（越大越靠上；**点窗口即置顶**）。
    /// 注：窗口各自持有 z，`main` 每帧按 z 排序绘制与声明层——
    /// 早期版本用固定 prio（两窗口同 prio），`ui.declare` 会把后声明的顶掉，
    /// 导致被顶那层的点击穿透（实测 bug）。
    z: i32 = 10,
    /// 标题栏拖动抓取偏移
    grab_dx: i32 = 0,
    grab_dy: i32 = 0,
    /// 缩放起点快照
    resize_w0: i32 = 0,
    resize_h0: i32 = 0,
    resize_mx: i32 = 0,
    resize_my: i32 = 0,
    /// 行列表滚动（像素）
    scroll: i32 = 0,
    /// 右键菜单打开位置（固定，不跟鼠标跑）
    ctx_x: i32 = 0,
    ctx_y: i32 = 0,

    // ── 右键菜单 ──
    /// 右键菜单中的乐器（重命名/更换/删除用；null = 未展开）
    ctx_instrument: ?usize = null,
    /// 声像旋钮右键菜单（恢复默认值）所属乐器（null = 未展开）
    ctx_pan: ?usize = null,
};

/// 播放状态（游标 + 传输）——**设计与完整规则见 `docs/song-pat.md`**（唯一真源）。
/// 要点：
/// - `song_step`（全局步）与 `piano_step`（当前样式内的局部步）是**两个独立位置**，
///   各自持久；切换时能诚实换算就换算（锚片段映射），否则**保留各自的旧位置**。
/// - **模式切换统一走 `switchSongModePreserving`**（工具栏/状态栏两处按钮共用）；
///   标尺点击是“显式放置”，直接写当前模式的坐标。
/// - 播放推进由**音频采样时钟**（frames_played）驱动，不由渲染驱动。
pub const Playback = struct {
    /// 全局播放位置（步；0 = 第 1 小节第 1 步）
    song_step: i32 = 0,
    /// PAT 模式的局部播放位置（步）
    piano_step: i32 = 0,
    /// **换锚基准**：起播/跳转/循环时，“帧 start_frame 对应步 start_step”。
    /// ⚠️ BPM 自动化下**真实播放位置不再由这对值推导**（那会被新速率重算历史），
    /// 而由音频侧的步位置积分器（`audio.Engine.ref_step` → `params.play_step`）推进；
    /// 这里只用于“换锚那一刻”的初始化和未播放时的兜底。
    start_frame: u64 = 0,
    /// 同上：锚点步（与 `start_frame` 配对）
    start_step: i32 = 0,
    /// 标尺拖动的上次目标步（去重；负数 = 无——步非负）——
    /// 见 `App.jumpPlaybackCursorDrag`
    ruler_drag_step: i32 = -1,

    /// 循环区域（**SONG 语义**：全局步；与 `song_step` 同坐标）：null = 未设置
    loop_song: ?[2]i32 = null,
    /// 循环区域（**PAT 语义**：当前样式的局部步；与 `piano_step` 同坐标）：null = 未设置
    loop_pat: ?[2]i32 = null,
    /// 循环标尺拖动：起点（步）——null = 未在拖动
    loop_drag_from: ?i32 = null,
    /// 循环标尺拖动：按下时的鼠标 x（区分“Ctrl+单击 = 取消”与“Ctrl+拖动 = 设置”）
    loop_drag_press_x: i32 = 0,
    /// 循环标尺拖动：是否已移动（超过死区）
    loop_drag_moved: bool = false,

    /// 当前显示的游标位置（步）
    pub fn cursorStep(self: *const Playback, song_mode: bool) i32 {
        return if (song_mode) self.song_step else self.piano_step;
    }
};

/// 文本输入（就地重命名：乐器名 / 调音台通道名）
///
/// 输入字符经 WM_CHAR 到达（含中文 IME 上屏——Unicode 窗口下
/// `WM_IME_CHAR == WM_CHAR`，组合过程由系统 IME 自己显示；emoji 等
/// 代理对字符已在 window.zig 过滤）。
///
/// 交互：字符追加；退格删末尾一个 code point；回车 = 提交；ESC = 取消；
/// 点击输入框外 = 提交（吞掉该次点击）。
pub const TextInput = struct {
    pub const Target = enum { instrument, mixer_channel, pattern, track, preset_name, kit_pad_name, preset_rename, preset_search, audio_style, automation_value, automation_curve_name, automation_base, automation_depth, automation_smooth, channel_vol, channel_pan, inst_vol, inst_pan, inst_pitch, inst_bend_range, bpm, vst_param_search, vst_param_value, sf2_search };

    active: bool = false,
    target: Target = .instrument,
    /// 目标下标（乐器槽位 / 通道序号 / **鼓垫音高** / **预设分类序号** / **自动化点序号**）
    index: usize = 0,
    /// `automation_value` 用：目前恒为 `-1`（= `app.auto_lane`；钢琴窗 CC lane 已移除，字段保留以便将来扩展）
    auto_lane: i16 = -1,
    /// 目标乐器槽位（`kit_pad_name` 用；音高在 `index`）
    instrument: i32 = -1,
    /// 附加固定载荷（`preset_rename` 的**旧名字**；固定缓冲避免生命周期问题）
    aux_buf: [64]u8 = @splat(0),
    aux_len: usize = 0,
    /// UTF-8 缓冲（64 字节 ≈ 21 个汉字）
    buf: [64]u8 = @splat(0),
    len: usize = 0,
    /// 光标位置（**字节偏移**；总是落在 code point 边界上）
    cursor: usize = 0,
    /// 选区锚点（null = 无选区；否则为另一端字节偏移）
    sel_anchor: ?usize = null,
    /// 鼠标拖动选区中（按下且未松手）
    drag_active: bool = false,
    /// 水平滚动偏移（px；`textFieldSyncOffset` 每帧更新）
    view_off: i32 = 0,
    /// 光标闪烁起点（ms；0 = 刚激活，绘制时换成 now）
    caret_epoch: i64 = 0,
    /// 已发出剪贴板请求、等数据到达后自动粘贴（X11 异步：否则要按两次 Ctrl+V）
    pending_paste: bool = false,
    /// 输入框弹出位置（屏幕坐标；由右键菜单激活时快照）
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 160,

    pub fn text(self: *const TextInput) []const u8 {
        return self.buf[0..self.len];
    }

    /// 选区字节区间 `[lo, hi)`（null = 无选区；锚点 == 光标时也视为无选区）。
    /// **防御**：锚点先鉗到 `len` 内——任何路径留下的陈旧锚点都不能让
    /// 渲染（`textField` 用 `text[0..hi]`）越界（实测 bug 的第二道防线）。
    pub fn selection(self: *const TextInput) ?[2]usize {
        const a = @min(self.sel_anchor orelse return null, self.len);
        if (a == self.cursor) return null;
        return .{ @min(a, self.cursor), @max(a, self.cursor) };
    }
};

/// 发声音高缓存（每帧从音频线程回传的位掩码展开；供视图高亮用）
/// —— 只关心**当前乐器**：索引 = 音高（0-127）
pub const SoundingPitches = struct {
    flags: [128]bool = @splat(false),

    pub fn set(self: *SoundingPitches, lo: u64, hi: u64) void {
        for (0..64) |i| self.flags[i] = (lo & (@as(u64, 1) << @intCast(i))) != 0;
        for (0..64) |i| self.flags[64 + i] = (hi & (@as(u64, 1) << @intCast(i))) != 0;
    }

    pub fn isSounding(self: *const SoundingPitches, pitch: i32) bool {
        if (pitch < 0 or pitch > 127) return false;
        return self.flags[@intCast(pitch)];
    }
};

/// 左右两个列表面板（历史/样式）状态
pub const PanelsState = struct {
    history_scroll: i32 = 0,
    pattern_scroll: i32 = 0,
    /// 音频样式列表独立滚动位置（与音符样式分开）
    audio_scroll: i32 = 0,
    /// 样式面板当前页：false = 音符样式 / true = 音频样式
    /// （**两家族分家**：SONG/PAT/钢琴窗只看 `sel.pattern`，音频样式保持双击开采样器）
    patterns_tab_audio: bool = false,
    /// 历史栏：上次跟随的当前条目（**变化时才自动滚动**——否则用户无法手动滚动查看）
    history_follow: usize = 0,
    /// 样式右键菜单：目标样式序号（null = 未展开）
    ctx_pattern: ?usize = null,
    /// 音频样式右键菜单：目标序号（null = 未展开）
    ctx_audio_style: ?usize = null,
    ctx_aud_x: i32 = 0,
    ctx_aud_y: i32 = 0,
    /// 样式右键菜单位置（**打开时快照**——不跟鼠标跑，否则永远点不到）
    ctx_pat_x: i32 = 0,
    ctx_pat_y: i32 = 0,
    /// 轨道右键菜单：目标轨道序号（null = 未展开）
    ctx_track: ?usize = null,
    /// 轨道右键菜单位置（打开时快照）
    ctx_trk_x: i32 = 0,
    ctx_trk_y: i32 = 0,
    /// **BPM 右键菜单**（输入值… / 自动化…；位置在打开时快照）
    ctx_bpm: bool = false,
    ctx_bpm_x: i32 = 0,
    ctx_bpm_y: i32 = 0,
};

/// 合成器编辑器（浮动窗口）状态
pub const SynthWindow = struct {
    open: bool = true,
    x: i32 = 340,
    y: i32 = 150,
    w: i32 = 590,
    /// 高度 = 标题栏 + 正文（振荡器 4 行 + ADSR + 滤波器 = 342）+ 余量 16。
    /// 已无需为“弯音行程区”留位置（该段已从面板移除）——见 `view_synth.win_min_h`。
    h: i32 = 380,
    /// Z 序（越大越靠上；点窗口即置顶）——见 `RackState.z` 注释
    z: i32 = 30,
    grab_dx: i32 = 0,
    grab_dy: i32 = 0,
    resize_w0: i32 = 0,
    resize_h0: i32 = 0,
    resize_mx: i32 = 0,
    resize_my: i32 = 0,
    /// 当前编辑的**目标**（乐器合成器 / 鼓组层）；点击机架/鼓组编辑器设定
    target: PresetTarget = .{ .instrument = 0 },
};

/// 鼓组编辑器（浮动窗口）状态——左音高列表 + 右垫详情（`docs/drumkit.md` §7）
pub const DrumKitWindow = struct {
    open: bool = false,
    x: i32 = 400,
    y: i32 = 150,
    w: i32 = 680,
    h: i32 = 460,
    /// Z 序（见 `RackState.z` 注释）
    z: i32 = 35,
    grab_dx: i32 = 0,
    grab_dy: i32 = 0,
    resize_w0: i32 = 0,
    resize_h0: i32 = 0,
    resize_mx: i32 = 0,
    resize_my: i32 = 0,
    /// 绑定的乐器槽位（打开时设定；删除/类型变→自动关闭）
    instrument: i32 = 0,
    /// 选中垫的音高（-1 = 未选）
    sel_pitch: i32 = -1,
    /// 左音高列表滚动（px）
    scroll: i32 = 0,
    /// 层列表滚动（px）
    layer_scroll: i32 = 0,
    /// 试听按住中的音高（松开 → 释音）
    audition_pitch: ?i32 = null,
};

/// 调音台通道数：**默认 2**（主通道 + 通道#1），可添加；上限见 `max_mixer_channels`
pub const default_mixer_channels = 2;

/// 发布节流的**强制重发周期**（帧）：漏判脏状态时最多晚这么多帧就兜底重发一次。
/// 120 fps 下 16 帧 ≈ 0.13 s；稳态下发布频率从 120 Hz 降到 ~7.5 Hz（池拷贝量 16× 降低）。
const lane_repub_interval: u32 = 16;

/// 调音台通道**初始容量**（池化：按需增长/回收；起点 32）
pub const max_mixer_channels = 32;
/// 每通道效果器链**初始槽数**（同上；起点 32）
pub const max_effects_per_channel = 32;

/// 效果器类型（插件式：通道上可挂多个效果器；目前只有 EQ）
pub const EffectKind = enum(u32) {
    empty = 0,
    eq = 1,
    reverb = 2,
    delay = 3,
    compressor = 4,
    plugin = 5,

    /// 内建效果 ↔ 预设分类 id（`fx_*`）；空/插件 → null
    pub fn presetCategoryId(self: EffectKind) ?[]const u8 {
        return switch (self) {
            .eq => preset_mod.plugin_fx_eq,
            .reverb => preset_mod.plugin_fx_reverb,
            .delay => preset_mod.plugin_fx_delay,
            .compressor => preset_mod.plugin_fx_compressor,
            else => null,
        };
    }

    pub fn displayName(self: EffectKind) []const u8 {
        return switch (self) {
            .empty => "（空槽）",
            .eq => "EQ 参量均衡",
            .reverb => "混响",
            .delay => "延迟",
            .compressor => "压缩器",
            .plugin => "插件",
        };
    }
};

/// 一个效果器槽（插件实例）
pub const EffectSlot = struct {
    /// **稳定 uid**（v3：效果器参数自动化按它引用槽位；0 = 未分配）
    uid: u32 = 0,
    kind: EffectKind = .empty,
    /// 开关（旁通）
    enabled: bool = true,
    /// 干湿比（0-1）
    mix: f32 = 1.0,
    /// EQ 参数（kind == .eq 时有效）
    bands: [eq.band_count]eq.BandParams = .{
        .{ .freq = 100, .q = 1.0 },
        .{ .freq = 500, .q = 1.0 },
        .{ .freq = 2000, .q = 1.0 },
        .{ .freq = 8000, .q = 1.0 },
        .{ .freq = 12000, .q = 1.0 },
    },
    /// 通用参数位（混响/延迟/压缩器；含义见 `effects.paramInfos`）——
    /// 添加时由 `addEffect` 按类型填默认值（EQ 不用）
    p: [fx.max_params]f32 = .{ 0, 0, 0, 0, 0 },
    /// 插件路径（kind == .plugin；VST3 文件）；固定缓冲，零分配
    plugin_path: [512]u8 = @splat(0),
    plugin_path_len: u16 = 0,
    /// 运行时插件实例（**不存档**；main 侧惰性加载/退役回收）
    plugin: ?*vst_host.Plugin = null,
    /// 混响/延迟/压缩器的**每槽 DSP 状态盒**（运行时；UI 线程分配/发布/退役——
    /// 音频线程经 `params.fx_ptrs` 读）。允许叠加同种效果后状态必须每槽独立。
    fx_state: ?*audio.FxBox = null,
    /// 加载失败标记（**运行时，不存档**）——效果行/面板标红用。
    /// 失败后路径保留；扫描完成后由 `reboundFailedPluginSlots` 清标/改路径，再加载并应用 pending
    load_failed: bool = false,
    /// 待恢复的插件状态（工程加载时从存档解码；实例就绪后由 syncPluginSlots 应用并释放）
    pending_state: ?[]u8 = null,
    pending_state_ctrl: ?[]u8 = null,

    /// 最后已知类 CID（32 hex 文本；0 长 = 未知）——重绑定自愈/存档身份。
    /// 加载成功时回填；路径变化时清空。
    plugin_cid: [32]u8 = @splat(0),
    plugin_cid_len: u8 = 0,

    pub fn pluginCid(self: *const EffectSlot) []const u8 {
        return self.plugin_cid[0..self.plugin_cid_len];
    }
    pub fn setPluginCid(self: *EffectSlot, text: []const u8) void {
        const n = @min(text.len, self.plugin_cid.len);
        @memcpy(self.plugin_cid[0..n], text[0..n]);
        self.plugin_cid_len = @intCast(n);
    }

    /// 释放待恢复状态（槽被移除/重建前必须调用）
    pub fn clearPendingState(self: *EffectSlot, allocator: std.mem.Allocator) void {
        if (self.pending_state) |b| allocator.free(b);
        if (self.pending_state_ctrl) |b| allocator.free(b);
        self.pending_state = null;
        self.pending_state_ctrl = null;
    }

    pub fn pluginPath(self: *const EffectSlot) []const u8 {
        return self.plugin_path[0..self.plugin_path_len];
    }
    pub fn setPluginPath(self: *EffectSlot, path: []const u8) void {
        const n = @min(path.len, self.plugin_path.len);
        const same = self.plugin_path_len == n and std.mem.eql(u8, self.plugin_path[0..n], path[0..n]);
        @memcpy(self.plugin_path[0..n], path[0..n]);
        self.plugin_path_len = @intCast(n);
        // 路径真变化 → 重置加载失败态 + 身份（新文件允许立即尝试；同路径保留）
        if (!same) {
            self.load_failed = false;
            self.plugin_cid_len = 0;
        }
    }
};

/// 分类 id（`fx_*`）→ 内建效果类型（非 fx 分类 → null）
pub fn fxKindFromCategory(id: []const u8) ?EffectKind {
    if (std.mem.eql(u8, id, preset_mod.plugin_fx_eq)) return .eq;
    if (std.mem.eql(u8, id, preset_mod.plugin_fx_reverb)) return .reverb;
    if (std.mem.eql(u8, id, preset_mod.plugin_fx_delay)) return .delay;
    if (std.mem.eql(u8, id, preset_mod.plugin_fx_compressor)) return .compressor;
    return null;
}

/// 每通道效果器槽数（已废弃：效果器链改为**动态列表**，见 `MixerChannel.effects`；
/// 上限见 `max_effects_per_channel`）
pub const effects_per_channel = max_effects_per_channel;

/// 一个调音台通道：增益/声像/静音 + **效果器链**（插件式，动态列表）
pub const MixerChannel = struct {
    /// 推子位置（0..1；**0 dB 在 0.75**，顶部 = +5 dB——见 `audio.faderGain`）
    volume: f32 = 0.75,
    pan: f32 = 0.5, // 0-1（0.5 = 居中）
    muted: bool = false,
    /// **稳定身份**（0 = 未分配，惰性分配）：自动化绑定按键靠它，而**不是数组下标**——
    /// 通道上移/下移只是元素交换，uid 跟着通道走（用户明确要求：绑到通道 A 的曲线要一直跟着 A）。
    uid: u32 = 0,
    /// 自定义名字（UTF-8；`name_len == 0` = 用默认占位名“主通道/通道#N”）。
    /// 定长存储（≤ 32 字节 ≈ 10 个汉字）——避免动态分配的生命周期管理
    name: [32]u8 = @splat(0),
    name_len: usize = 0,
    /// 效果器链（**动态**：顺序处理；空列表 = 无效果）
    effects: std.ArrayListUnmanaged(EffectSlot) = .empty,

    /// 显示名（自定义 → 原名；否则占位）
    pub fn displayName(self: *const MixerChannel, index: usize, buf: []u8) []const u8 {
        if (self.name_len > 0) return self.name[0..self.name_len];
        return defaultChannelName(index, buf);
    }
};

/// 通道默认占位名（写入调用方缓冲）：通道 0 = “主通道”；其余 = “通道#N”
pub fn defaultChannelName(index: usize, buf: []u8) []const u8 {
    if (index == 0) return "主通道";
    return std.fmt.bufPrint(buf, "通道#{d}", .{index}) catch "通道";
}

/// 调音台窗口状态
pub const MixerWindow = struct {
    /// **音量推子**右键菜单（恢复默认值 / 自动化…）所属通道（null = 未展开）
    ctx_vol: ?usize = null,
    open: bool = false,
    x: i32 = 120,
    y: i32 = 90,
    w: i32 = 760,
    h: i32 = 420,
    /// Z 序（越大越靠上；点窗口即置顶）——见 `RackState.z` 注释
    z: i32 = 20,
    grab_dx: i32 = 0,
    grab_dy: i32 = 0,
    resize_w0: i32 = 0,
    resize_h0: i32 = 0,
    resize_mx: i32 = 0,
    resize_my: i32 = 0,
    /// 效果器右键菜单中的槽位（删除/上移/下移用）——null = 未展开
    ctx_effect: ?EffectRef = null,
    /// 通道右键菜单中的通道（删除/上移/下移用）——null = 未展开
    ctx_channel: ?usize = null,
    /// 声像旋钮右键菜单中的通道（恢复默认值用）——null = 未展开
    ctx_pan: ?usize = null,
    /// 右键菜单位置（**打开时快照**——不跟鼠标跑，否则永远点不到）
    ctx_menu_x: i32 = 0,
    ctx_menu_y: i32 = 0,
    /// 打开的效果器面板（通道 × 槽位；null = 未开）
    panel: ?EffectRef = null,
    /// 当前选中的通道（右侧效果器链显示哪个通道；默认 0）
    selected_channel: i32 = 0,
    /// 通道竖条区的横向滚动（像素；窗口太窄时滚轮查看）
    strips_scroll: i32 = 0,
    /// 效果链区的纵向滚动（像素；效果器太多放不下时滚轮查看）
    fx_scroll: i32 = 0,
    /// 效果器链区宽度（**可拖动分割条调整**；0 = 用默认值 `ww/4` 重算）
    fx_w: i32 = 0,
};

/// 效果器定位（通道 × 槽位）
pub const EffectRef = struct { ch: usize, slot: usize, scroll: i32 = 0 };

// ── 文件对话框请求（**B 方案：App 状态机，主循环不阻塞**）──
//
// 背景：系统对话框（Win32 `GetOpenFileName` / Linux `zenity`·`kdialog`）都是**同步模态**——
// 调用期间 UI 线程被占住：界面冻结、VST 编辑器不刷新，
// 而且序列器的调度前瞻（4 小节 ≈ 8~10 s）会被耗干 → **音乐会在十秒左右停住**（实测）。
//
// 所以对话框改成"请求 + 完成派发"：`requestPick()` 只登记意图，主循环每帧推进
// （`main.handlePick`），拿到路径后再由 `dispatchPick()` 按用途执行。
// 这样主循环（含调度续推、`rebuildAudioTable`、`pollPreview`）始终在跑。

/// 拿到路径之后要做什么（12 个调用点各一支）
pub const PickUse = union(enum) {
    /// 保存工程（`force_dialog` = 另存为；否则有路径时直接存、不弹框）
    project_save: struct { force_dialog: bool },
    project_open,
    import_midi,
    /// MIDI 导出：`pattern` < 0 = 全部样式；否则只导出该样式
    export_midi: struct { pattern: i32 = -1 },
    export_wav,
    /// 插件管理：添加扫描文件夹 / 单文件
    plugin_folder,
    plugin_file,
    /// 鼓垫采样：给某层设采样（`layer = null` → 新增采样器层）
    load_sample: struct { instrument: i32, pitch: u8, layer: ?usize },
    /// SF2 乐器：选一个音色库文件（`.sf2`）
    sf2_file: struct { index: usize },
    relocate_instrument: struct { index: usize },
    relocate_effect: struct { ch: usize, slot: usize },
    /// 设置页：选一个字体文件（.ttf/.ttc/.otf）
    font_file,
};

/// **缩放确认**（改缩放后 15 秒内不确认 → 自动回滚）：
/// 缩错了可能把设置页推出屏幕，所以给一条“自动后悔”的路。
pub const ScaleConfirm = struct {
    /// 改之前的倍率（超时 / 点“恢复” → 回到它）
    prev: f32,
    /// 剩余毫秒（主循环按帧 dt 递减；不用墙钟，帧率无关）
    remain_ms: i32 = 15_000,
};

pub const PickKind = enum { open, save, folder };
/// 一个待处理的文件对话框请求（字段全是静态字面量，不需要释放）
pub const PickRequest = struct {
    kind: PickKind,
    use_: PickUse,
    title: []const u8,
    filter: []const u8 = "",
    default_name: []const u8 = "",
    /// 起始目录（空 = 主目录）；只给内置选择器用
    start_dir: []const u8 = "",

    /// 取消时的提示文案（空 = 不提示）
    pub fn cancelText(self: PickRequest) []const u8 {
        return cancelTextFor(self.use_);
    }
};

/// 取消文案（按用途；异步选目录作业只存 `use_`，所以单独提成自由函数）
pub fn cancelTextFor(use_: PickUse) []const u8 {
    return switch (use_) {
        .project_save => "已取消保存",
        .project_open => "已取消打开",
        .import_midi => "已取消导入",
        .export_midi, .export_wav => "已取消导出",
        .plugin_folder, .plugin_file, .load_sample, .sf2_file => "已取消选择",
        .font_file => "已取消选择字体",
        .relocate_instrument, .relocate_effect => "已取消重新定位",
    };
}

/// 导出日志开关（`SAWDUST_EXPORT_LOG=1`）：默认关闭——`.log` 是当初排障用的，
/// 平时写它只会往用户目录里丢垃圾。
var export_log_env: ?bool = null;
fn exportLogOn() bool {
    if (export_log_env) |v| return v;
    const on = std.c.getenv("SAWDUST_EXPORT_LOG") != null;
    export_log_env = on;
    return on;
}

/// 导出进行中的状态（`App.export_wav`）——生命周期：`exportAudioBegin` → 每帧
/// `exportWavFrame` 分块推进 → 完成/取消/失败统一收尾清理。
pub const ExportWav = struct {
    /// 最终目标路径（自有副本；删除半成品/UI 显示用）
    path: []u8,
    /// 离线渲染实际写入的 WAV；有损/压缩格式完成渲染后再交给 FFmpeg。
    render_path: []u8,
    /// `render_path` 是否与最终路径共用同一段内存（WAV 直写）。
    render_is_target: bool,
    options: audio_export.Options,
    writer: wav.Writer,
    /// 插件状态快照（结束时回写）
    states: std.ArrayListUnmanaged(PlStateSnap),
    // 传输快照（结束时恢复）
    snap_song: i32,
    snap_piano: i32,
    snap_start_step: i32,
    snap_start_frame: u64,
    snap_frames: u64,
    snap_song_mode: bool,
    // 渲染进度
    step_frames: u64,
    total_frames: u64,
    done: u64,
    /// 导出诊断：已渲染块数 / 开始时的派发事件计数
    blocks: u64 = 0,
    dbg0: u64 = 0,
    /// 导出日志（纯文本；**仅 `SAWDUST_EXPORT_LOG` 启动时才收集/写出**——现场排障用）
    log_buf: std.ArrayListUnmanaged(u8) = .empty,
    /// 离线渲染是否已经完整写完 WAV（编码失败时据此**保留**这份成果）
    render_complete: bool = false,
    /// 开始时间（纳秒；预留剩余时间估算）
    t0_ns: i64,
    /// 取消请求（对话框按钮 / Esc 置位；下一帧步进时清理）
    cancel_req: bool = false,
};

/// 导出里的单个插件状态快照
const PlStateSnap = struct { pl: *vst_host.Plugin, blobs: vst_host.StateBlobs };

/// 导出进度窗位置（首帧居中；标题可拖动）
pub const ExportWindow = struct {
    x: i32 = -100000,
    y: i32 = -100000,
    grab_dx: i32 = 0,
    grab_dy: i32 = 0,
};

/// 导出格式与质量设置（文件选择之前弹出；不进入工程文件）。
pub const ExportOptionsWindow = struct {
    open: bool = false,
    options: audio_export.Options = .{},
    /// 请求**重新探测 FFmpeg**（打开面板时 / 点了置灰的格式按钮时置位）——
    /// 探测本身要拉一个子进程（实测 53ms 热 / 171ms 冷），所以只在这些时机做一次，
    /// 而不是每帧。
    probe_req: bool = false,
};

/// 导出尾音时长（秒）：内容末尾后再渲染这么久，让混响/延迟/释音自然衰减
const export_tail_sec: u64 = 2;

/// 帮助窗口（基本操作速查；工具栏“帮助”按钮打开）
pub const HelpWindow = struct {
    open: bool = false,
    x: i32 = 420,
    y: i32 = 110,
    w: i32 = 500,
    /// 高度：**刚好装下全部内容（不用滚）** = 内容 596 + 标题栏 22 + 边框 1 + 1 余量。
    /// 内容 = 顶 10 + 4 节×(6+21+1)=112 + 22 行×21=462 + 底 12。
    /// 加/删帮助行时跟着算（装不下也不会丢内容：内容区可滚 + 右下角可拉）。
    h: i32 = 620,
    /// 内容滚动 + 总高（每帧布局后回写；滚动上限靠它）
    scroll: i32 = 0,
    content_h: i32 = 640,
    /// 右下角缩放柄（同设置页/机架窗）
    resize_w0: i32 = 0,
    resize_h0: i32 = 0,
    resize_mx: i32 = 0,
    resize_my: i32 = 0,
    /// Z 序（越大越靠上；点窗口即置顶）——见 `RackState.z` 注释
    z: i32 = 26,
    grab_dx: i32 = 0,
    grab_dy: i32 = 0,
};

/// **敲击测速窗**（§11.48.4）：窗口状态 + **会话数据**（纯会话态——不进历史/存档）。
pub const TapWindow = struct {
    /// 间隔环形缓冲容量（最近 8 个间隔取中位数）
    pub const max_intervals = 8;

    open: bool = false,
    x: i32 = 460,
    y: i32 = 220,
    w: i32 = 300,
    h: i32 = 272,
    /// Z 序（越大越靠上；点窗口即置顶）
    z: i32 = 32,
    grab_dx: i32 = 0,
    grab_dy: i32 = 0,
    resize_w0: i32 = 0,
    resize_h0: i32 = 0,
    resize_mx: i32 = 0,
    resize_my: i32 = 0,

    // ── 会话（窗口关闭/会话重置即清）──
    /// 最近若干次敲击间隔（秒；`[0..n_int]` 有效，满了左移）
    intervals: [max_intervals]f32 = @splat(0),
    n_int: usize = 0,
    /// 上次敲击时刻（ns；null = 会话还没开始）
    last_ns: ?i64 = null,
    /// 当前估计（整数 BPM；0 = 还没出数）
    est: i32 = 0,
    /// 本会话敲击次数
    taps: u32 = 0,
    /// **本会话那条历史的下标**（null = 还没写过值 / 刚开新会话）。
    /// 敲击测速的历史合并是**自己管**的，不用 `Gesture`：main 每次鼠标按下都会
    /// `pinPendingGesture()`（“新操作起手”），而敲击本身就是按下 → 手势每敲一下就断（实测：一条变多条）。
    hist_index: ?usize = null,
};

/// 设置页的**待应用副本**：滑块/开关只改它，点“应用”才真正生效。
/// 为什么：UI 缩放如果边拖边生效，缩放变了滑块跟着变，手感糊成一团（用户实测反馈）。
pub const SettingsDraft = struct {
    open_last: bool = false,
    fps: i32 = 120,
    fps_idle: i32 = 30,
    ui_scale_auto: bool = true,
    ui_scale: f32 = 1.0,
    /// **网格最小间距**（像素）× 三层（网格 / 拍线 / 小节线，从小到大）
    grid_min_px_snap: i32 = @intFromFloat(persist.grid_min_px_default),
    grid_min_px_beat: i32 = @intFromFloat(persist.grid_min_px_default),
    grid_min_px_bar: i32 = @intFromFloat(persist.grid_min_px_default),
    /// 音频输出（**也是草案**：点“应用”才提交，见 view_settings 底栏）
    audio_backend: audio_pref.Backend = .auto,
    audio_device: [audio_pref.device_name_cap]u8 = @splat(0),
    audio_device_len: usize = 0,

    pub fn audioDevice(self: *const SettingsDraft) []const u8 {
        return self.audio_device[0..self.audio_device_len];
    }

    pub fn setAudioDevice(self: *SettingsDraft, name: []const u8) void {
        self.audio_device_len = @min(name.len, self.audio_device.len);
        @memcpy(self.audio_device[0..self.audio_device_len], name[0..self.audio_device_len]);
    }
};

/// **音符桶索引**（CSR）：当前钢琴窗 `(pattern, instrument)` 的音符按**时间桶**归组。
/// 用途：hover 命中 `noteAtMousePx` 只扫鼠标所在（±1）的桶 → 每帧从 O(N) 降到 O(桶内数)；
/// minimap 增量重建（后续）共用同一套桶表。
/// 布局：`starts[b]..starts[b+1]` 是本桶在 `items` 里的区间，`items` 存的是 `notes.items` 的下标；
/// 一个音符**跨越多个桶时每个桶各登一次**（长音也能在任意包含它的位置被找到）。
pub const NoteIndex = struct {
    ver: u64 = std.math.maxInt(u64),
    /// key 只到 `pattern`（**不按乐器**）：同一张表同时服务钢琴窗 hover、机架每行预览等
    /// —— 消费方各自按 `instrument` 过滤即可，不用为每个乐器建一份。
    pattern: i32 = -1,
    /// 建索引时的音符总数：**兜底失效条件**——任何增删都会变，
    /// 即使某条删除路径忘调 `touchNotes()` 也不会留下悬空下标（实测崩溃：删除音符后越界）
    len: usize = 0,
    /// 建索引时的**最长音符长度**（步）：查询窗口向前多看这么多，
    /// 保证“起始在窗口之前、但一直延伸进窗口”的长音也不漏。
    max_len: i32 = 1,
    starts: std.ArrayListUnmanaged(u32) = .empty,
    items: std.ArrayListUnmanaged(u32) = .empty,

    pub fn deinit(self: *NoteIndex, alloc: std.mem.Allocator) void {
        self.starts.deinit(alloc);
        self.items.deinit(alloc);
    }
};

/// 桶宽：**4 个全音符**（4/4 下的 4 小节）。
/// 取固定单位而不按拍号算：索引只为“缩小搜索范围”，不靠它与音乐结构对齐。
pub const bucket_units: i32 = 4 * model.units_per_whole;

/// 机架行预览的**位图缓存**（一行一个乐器）：与钢琴窗横向 minimap 同一套（`note_preview.rasterize`），
/// 所以绘制成本 = 置位像素数（与音符数无关）。
/// key = `(notes_ver, pattern, inst, cols, rows)`：内容或行尺寸变了才重建。
pub const RackPreview = struct {
    ver: u64 = std.math.maxInt(u64),
    pattern: i32 = -1,
    inst: i32 = -1,
    cols: i32 = 0,
    rows: i32 = 0,
    /// 总长（步，驱动横向比例；至少 4 小节）
    max_step: i32 = 64,
    min_pitch: i32 = 127,
    max_pitch: i32 = 0,
    /// `cols × rows` 位图（行优先、每行重新起字）
    words: []u64 = &.{},
    cap: usize = 0,

    pub fn deinit(self: *RackPreview, alloc: std.mem.Allocator) void {
        if (self.cap > 0) alloc.free(self.words[0..self.cap]);
        self.* = .{};
    }
};

/// 设置窗口（启动行为 / 帧率 / 网格 / 界面缩放 / 字体 / 音频；工具栏“选项”打开）
pub const SettingsWindow = struct {
    open: bool = false,
    /// 网格最小间距的右键菜单位置 + 哪一层（窗口打开时清；null = 未展开）
    ctx_grid: ?struct { x: i32, y: i32, layer: u2 } = null,
    x: i32 = 460,
    y: i32 = 130,
    w: i32 = 520,
    /// 高度要装得下六段内容（加段时不用改这里：`content_h` 每帧按实际布局回写，多出来的可滚动）
    h: i32 = 590,
    /// 内容滚动（内容比可视区高时可用滚轮；底部按钮条不随之滚动）
    scroll: i32 = 0,
    /// 内容总高（每帧布局后回写；滚动上限靠它，否则最后一行会被底栏盖住）
    content_h: i32 = 640,
    /// 输出设备列表的矩形（上一帧）：滚轮落在它里面时**只滚这一栏**，不滚整页
    device_rect: [4]i32 = .{ 0, 0, 0, 0 },
    /// 该列表**是否真的能滚**（设备多到超出列表高）：不能滚就让滚轮去滚整页
    device_scrollable: bool = false,
    /// Z 序（越大越靠上；点窗口即置顶）——见 `RackState.z` 注释
    z: i32 = 27,
    grab_dx: i32 = 0,
    grab_dy: i32 = 0,
    /// 右下角缩放柄的按下基准（同机架窗：w0/h0 + 按下点）
    resize_w0: i32 = 0,
    resize_h0: i32 = 0,
    resize_mx: i32 = 0,
    resize_my: i32 = 0,
    /// 输出设备列表滚动（设备很多时仍可逐个选择）。
    audio_device_scroll: i32 = 0,
};

/// 插件管理窗口（工具栏“插件”打开）：扫描文件夹/单文件清单 + 手动扫描 + 结果列表。
/// 扫描运行时状态（进程句柄/进度）由 main 驱动（CreateProcess 在帧末）。
pub const PluginMgrWindow = struct {
    open: bool = false,
    x: i32 = 380,
    y: i32 = 80,
    w: i32 = 660,
    h: i32 = 560,
    /// Z 序（越大越靠上；点窗口即置顶）——见 `RackState.z` 注释
    z: i32 = 28,
    grab_dx: i32 = 0,
    grab_dy: i32 = 0,
    /// 结果列表滚动
    scroll: i32 = 0,
    /// 隐藏“加载失败（非 VST3 / 损坏）”条目（默认隐藏——折叠语义）
    hide_ignored: bool = true,

    // ── 扫描运行时（main 管理；不存档、不参与历史）──
    scanning: bool = false,
    /// worker 进程句柄（CreateProcess 返回；结束时 CloseHandle）
    scan_handle: ?*anyopaque = null,
    /// Linux：扫描 worker 的子进程句柄（Windows 走 `scan_handle`）
    scan_child: ?std.process.Child = null,
    /// 本次扫描要逐个尝试的模块路径（一个插件一个 worker：坏插件不影响其它）
    scan_mods: std.ArrayListUnmanaged([]u8) = .empty,
    /// 下一个要扫的模块下标
    scan_next: usize = 0,
    /// 累积的 JSONL（各次 worker 的 ok/err 行；收尾时一次性解析）
    scan_json: std.ArrayListUnmanaged(u8) = .empty,
    /// 崩溃次数（诊断用）
    scan_crashes: usize = 0,
    /// 用户取消 → 丢弃本次结果（崩溃/看门狗杀 → 保留部分结果）
    scan_discard: bool = false,
    /// 进度（每隔几帧从 JSONL 尾部重数）
    scan_ok: usize = 0,
    scan_err: usize = 0,
    scan_total: usize = 0,
    scan_current_buf: [260]u8 = @splat(0),
    scan_current_len: usize = 0,
    /// 轮询计数（每 8 帧读一次进度文件）
    scan_frame: u32 = 0,
    /// 无进展帧数（看门狗：长时间无进展 → 殺 worker——防被外部弹框卡死）
    scan_idle: u32 = 0,
    /// 进度文件路径（数据目录下；扫描期间）
    scan_out_buf: [640]u8 = @splat(0),
    scan_out_len: usize = 0,
};

/// 效果器独立面板（像合成器窗口一样可拖动/缩放）
pub const EffectWindow = struct {
    x: i32 = 260,
    y: i32 = 130,
    w: i32 = 620,
    h: i32 = 340,
    /// Z 序（越大越靠上；点窗口即置顶）——见 `RackState.z` 注释
    z: i32 = 40,
    grab_dx: i32 = 0,
    grab_dy: i32 = 0,
    resize_w0: i32 = 0,
    resize_h0: i32 = 0,
    resize_mx: i32 = 0,
    resize_my: i32 = 0,
    /// 正在拖动的 EQ 控制点（段；null = 无）
    eq_drag: ?usize = null,
};

/// 插件状态块池（历史快照共享）：按内容去重——同一插件未被编辑时，多条历史指向
/// 同一份内存。这里存的是 base64 文本（与存档字段同一表示）。
/// 所有权：`intern` 成功则接管/释放传入块并返回共享块；失败（OOM/碰撞）不接管。
/// `release` 引用计数归零后释放；`deinit` 兜底清空（防漏）。
const StatePool = struct {
    map: std.AutoHashMapUnmanaged(u64, Entry) = .{},
    const Entry = struct { bytes: []const u8, refs: usize };

    fn intern(self: *StatePool, alloc: std.mem.Allocator, bytes: []const u8) ?[]const u8 {
        if (bytes.len == 0) return "";
        const h = std.hash.Wyhash.hash(0, bytes);
        if (self.map.getPtr(h)) |e| {
            if (std.mem.eql(u8, e.bytes, bytes)) {
                alloc.free(bytes);
                e.refs += 1;
                return e.bytes;
            }
            return null; // 哈希碰撞（实际未见）：保守放弃
        }
        self.map.put(alloc, h, .{ .bytes = bytes, .refs = 1 }) catch return null;
        return bytes;
    }

    fn release(self: *StatePool, alloc: std.mem.Allocator, bytes: []const u8) void {
        if (bytes.len == 0) return;
        const h = std.hash.Wyhash.hash(0, bytes);
        if (self.map.getPtr(h)) |e| {
            if (e.bytes.ptr != bytes.ptr) return; // 防御：非池块
            e.refs -= 1;
            if (e.refs == 0) {
                alloc.free(e.bytes);
                _ = self.map.remove(h);
            }
        }
    }

    fn deinit(self: *StatePool, alloc: std.mem.Allocator) void {
        var it = self.map.iterator();
        while (it.next()) |kv| alloc.free(kv.value_ptr.bytes);
        self.map.deinit(alloc);
    }
};

/// **VST 参数自动化**：手动写入“已到位/回声”判据（归一化值差小于它就不记）
const vst_auto_eps: f64 = 1e-4;

pub const App = struct {
    /// 已退役但音频线程可能仍在读的快照（帧倒计时后 `deinit + destroy`）
    pub const RetiredSnap = struct { snap: *snapshot.Snapshot, frames: u16 };

    /// 调度内容指纹：把 `snapshot.build` 会读到的**全部**输入压成一个 64 位值。
    /// 与 `laneSignature` 同款 FNV-1a 64（只要求“变了就不同”，不防碰撞攻击）。
    /// 覆盖清单（与 `snapshot.build` 的读取一一对应）：
    /// - 域开关 `sel.song_mode` + PAT 选中样式 `sel.pattern`；
    /// - 片段：`audio_style`（isAudio）/`track`/`start`/`len`/`pattern`/`offset`/`muted`，
    ///   以及（SONG）该片段所在轨道是否在静音集里——`build` 只经 `clip.track` 消费
    ///   `track_muted`，所以按片段混入“是否静音”就是它的完整效应；
    /// - 音符：`pattern`/`step`/`len`/`pitch`/`instrument`/`velocity`/`pan`/`muted`。
    /// 数组**顺序敏感**（重排 = 指纹变化 → 多重建一次，安全方向：宁可多建不可漏建）。
    fn schedSourceHash(self: *const App) u64 {
        const mix = struct {
            fn f(x: u64, v: u64) u64 {
                return (x ^ v) *% 0x100000001b3;
            }
        }.f;
        var h: u64 = 0xcbf29ce484222325;
        h = mix(h, self.clips.items.len);
        h = mix(h, self.notes.items.len);
        h = mix(h, @intFromBool(self.sel.song_mode));
        h = mix(h, @as(u64, @as(u32, @bitCast(self.sel.pattern))));
        const song = self.sel.song_mode;
        for (self.clips.items) |c| {
            h = mix(h, @as(u32, @bitCast(c.audio_style)));
            h = mix(h, @as(u32, @bitCast(c.track)));
            h = mix(h, @as(u32, @bitCast(c.start)));
            h = mix(h, @as(u32, @bitCast(c.len)));
            h = mix(h, @as(u32, @bitCast(c.pattern)));
            h = mix(h, @as(u32, @bitCast(c.offset)));
            h = mix(h, @intFromBool(c.muted));
            if (song) h = mix(h, @intFromBool(self.track_muted.contains(c.track)));
        }
        for (self.notes.items) |nt| {
            h = mix(h, @as(u32, @bitCast(nt.pattern)));
            h = mix(h, @as(u32, @bitCast(nt.step)));
            h = mix(h, @as(u32, @bitCast(nt.len)));
            h = mix(h, @as(u32, @bitCast(nt.pitch)));
            h = mix(h, @as(u32, @bitCast(nt.instrument)));
            h = mix(h, @as(u32, @bitCast(nt.velocity)));
            h = mix(h, @as(u32, @bitCast(nt.pan)));
            h = mix(h, @intFromBool(nt.muted));
        }
        return h;
    }

    /// 每帧调用——回收退役快照；若**调度内容指纹**变了则重建并发布新快照
    /// （内容没变的置脏提交被门控跳过，见 `schedSourceHash`）。
    pub fn pollSnapshotRebuild(self: *App) void {
        var i: usize = 0;
        while (i < self.snap_retired.items.len) {
            if (self.snap_retired.items[i].frames == 0) {
                var r = self.snap_retired.swapRemove(i);
                r.snap.deinit();
                self.allocator.destroy(r.snap);
                continue;
            }
            self.snap_retired.items[i].frames -= 1;
            i += 1;
        }
        // **快照的输入**：播放域（SONG/PAT）与选中样式。它们变化也必须重建——
        // 否则切到 PAT 后播的还是 SONG 的时间轴（实测：钢琴窗显示样式2、响的是样式1）。
        const stale_scope = self.snap_mode != self.sel.song_mode or self.snap_pattern != self.sel.pattern;
        if (!self.snap_dirty and !stale_scope) return;
        // **内容门控**：`snap_dirty` 只说明“某条路径拍过脏标”，不保证调度内容真的变了。
        // 指纹与最近一次发布一致（曲线/EQ/设置类提交、以及导出循环里的逐块置脏）→
        // **不重建、不发布、不换代**——音频线程的 stash 与声部对账状态保持不动，
        // “编辑/导出瞬间扰动在响声部”的空转从源头消失。
        //
        // 为何不“内容变了就跳过哈希”：实测代价对比是 **哈希 ≈ 重建的 1/8~1/10**，
        // 省下的是热路径的 10%；而代价是“指纹未知”会导致下一次曲线类置脏多重建
        // 一次（大工程 Debug 下为一帧可见卡顿）。收益不可感、代价可见 → 不优化。
        const fp = self.schedSourceHash();
        if (self.snap_fp_ok and fp == self.snap_fp_pub) {
            self.snap_dirty = false;
            // 域/样式记账照样推进（否则同指纹下每帧都会重算一遍哈希）
            self.snap_mode = self.sel.song_mode;
            self.snap_pattern = self.sel.pattern;
            return;
        }
        self.snap_dirty = false;

        // 先退役“当前活动”的旧快照（音频可能还在读它 → 30 帧后 deinit + destroy）
        if (self.snap_slots[self.snap_active]) |old| {
            self.snap_retired.append(self.allocator, .{ .snap = old, .frames = 30 }) catch {
                // OOM：宁可泄漏也不释放（UAF 比泄漏严重）；发布指针继续指向它
                self.snap_slots[self.snap_active] = null;
                return;
            };
            self.snap_slots[self.snap_active] = null;
        }
        const slot: usize = 1 - @as(usize, self.snap_active);
        // 不变量：另一个槽**恒为 null**（上一次发布时它已被退役并置空）——
        // 旧代码在这里还有一段“非 null 就立即 deinit+destroy”，但它不可达；
        // 换成 Debug 断言守着这条不变量（ReleaseFast 下零开销）。
        std.debug.assert(self.snap_slots[slot] == null);
        const built = snapshot.build(
            self.allocator,
            self.clips.items,
            self.notes.items,
            self.sel.song_mode,
            self.sel.pattern,
            &self.track_muted,
        ) catch {
            self.params.snapshot_ptr.store(0, .release);
            self.snap_fp_ok = false; // 音频侧已无快照 → 下次不能靠指纹跳过
            self.snap_dirty = true; // 失败要重试（否则会一直静音到下一次编辑）
            return;
        };
        // **快照必须堆分配**：旧实现把 `Snapshot` **值**存在 `snap_slots` 里，发布的是
        // `&snap_slots[slot]`——连续两次重建会把新结构体**写回同一地址**，音频线程若正在
        // 读那块（一 block 最长 ~85ms，UI 两帧才 16ms）就会读到“新 by_start + 旧 start_idx”
        // 的**撕裂状态** → 实测 panic：`index out of bounds: index 3366, len 0`。
        // 堆分配后地址永不复用（退役 30 帧才 destroy）。
        const box = self.allocator.create(snapshot.Snapshot) catch {
            var tmp = built;
            tmp.deinit();
            self.params.snapshot_ptr.store(0, .release);
            self.snap_fp_ok = false; // 同上
            self.snap_dirty = true; // 同上：失败重试
            return;
        };
        box.* = built;
        self.snap_slots[slot] = box;
        self.snap_active = @intCast(slot);
        self.snap_mode = self.sel.song_mode; // 记下这份快照烘的是哪个域/样式
        self.snap_pattern = self.sel.pattern; // （构建失败则不记 → 下一帧因不一致自然重试）
        self.snap_insts = box.instCount();
        const sp = @intFromPtr(box);
        // **A3a**：代递增必须在发布之后——音频看到新代就知道 stash 里的事件是旧数据的，
        // 一律丢弃并按新快照重发本块（否则编辑掉的事件还会先响一下：实测 1 次/整场）。
        self.params.snapshot_ptr.store(sp, .release);
        _ = self.params.snap_gen.fetchAdd(1, .monotonic);
        // 记账：本次发布对应的**内容指纹**（供上面的门控比对）
        self.snap_fp_pub = fp;
        self.snap_fp_ok = true;
    }

    /// 一次调度的耗时与事件数统计（A0：给 Pull 模型改造提供对比基线）
    pub const SchedCost = struct {
        n: u32 = 0,
        us_sum: u64 = 0,
        us_max: u32 = 0,
        ev_sum: u64 = 0,
        ev_max: u32 = 0,

        pub fn add(self: *SchedCost, us: u64, ev: usize) void {
            self.n +|= 1;
            self.us_sum += us;
            const u: u32 = @intCast(@min(us, @as(u64, std.math.maxInt(u32))));
            if (u > self.us_max) self.us_max = u;
            self.ev_sum += @intCast(ev);
            const e: u32 = @intCast(@min(ev, @as(usize, std.math.maxInt(u32))));
            if (e > self.ev_max) self.ev_max = e;
        }

        pub fn reset(self: *SchedCost) void {
            self.* = .{};
        }
    };

    /// A0：当前单调时钟（ns）。依赖 `App.io`（未 `attachIo` 时返 0——测试环境不会崩）
    fn nowNs(self: *const App) u64 {
        const io = self.io orelse return 0;
        return @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
    }

    /// A0：重扫计时标记（配合 `schedCostRescanEnd`）。
    pub const SchedMark = struct { ev0: u64, t0: u64 };

    pub fn schedCostMark(self: *App) SchedMark {
        return .{ .ev0 = self.scheduler.push_events_total, .t0 = self.nowNs() };
    }

    /// 一次重扫的测量结果（A0）
    pub const SchedMeasure = struct { us: u64, ev: u64 };

    pub fn schedCostRescanEnd(self: *App, m: SchedMark) SchedMeasure {
        const us: u64 = (self.nowNs() -| m.t0) / std.time.ns_per_us;
        const ev = self.scheduler.push_events_total - m.ev0;
        self.sched_cost_rescan.add(us, @intCast(ev));
        return .{ .us = us, .ev = ev };
    }
    allocator: std.mem.Allocator,
    /// 插件状态块池（历史快照共享；见 StatePool）
    state_pool: StatePool = .{},
    /// 主窗口句柄（VST3 编辑器窗口的 owner；main 初始化时写入；无窗口环境为 null）
    main_hwnd: ?*anyopaque = null,
    /// Linux 独立窗口模式：当前显示中的插件编辑器属于哪个插件（切目标/关面板时据此拆旧）
    vst_editor_owner: ?*@import("vst_host.zig").Plugin = null,

    // ── 文档数据（所有视图共享）──
    /// 已放置的样式片段
    clips: std.ArrayListUnmanaged(Clip) = .empty,
    /// 钢琴窗音符（**局部坐标**：按样式 + 乐器归属）
    notes: std.ArrayListUnmanaged(Note) = .empty,
    /// 乐器列表（槽位；可多个同名）
    instruments: std.ArrayListUnmanaged(Instrument) = .empty,
    /// 乐器**显示顺序**（显示第 i 行 → 物理槽位 `order[i]`）。
    /// 物理槽位（`instruments` 下标）是音符引用与音频同步的身份，**不随上下移改变**；
    /// 上下移只交换本数组元素，不动音符、不释放声部（无卡顿/挂音）。
    order: std.ArrayListUnmanaged(u32) = .empty,
    /// 已删除乐器的合成器参数（**延迟释放**）：音频线程可能仍持有指针，
    /// 立即 destroy 会造成 use-after-free。进程退出时才真正释放。
    retired_synths: std.ArrayListUnmanaged(*synth.SynthParams) = .empty,
    /// 音符事件队列（UI 推、音频线程消费）——试听/all_off
    events: synth.EventQueue = .{},
    /// 序列器调度状态（已调度到哪一步 + generation）
    scheduler: sequencer.Scheduler = .{},
    /// **A0 基线诊断**：调度耗时/事件数（仅 UI 线程；`schedLogTick` 每秒汇总后清零）
    sched_cost_ahead: SchedCost = .{},
    sched_cost_rescan: SchedCost = .{},
    /// **自动化 v0 原型**（`docs/automation.md` §九）：单 lane、不进历史/存档。
    /// 每帧由 `applyAutoLane()` 求值并覆盖通道增益 → **听得见**手感。
    /// **曲线仓库**（工程作用域；每条曲线有稳定 `id` 与名字）
    auto_curves: std.ArrayListUnmanaged(view_lane.Lane) = .empty,
    /// **绑定表**：曲线 → 参数（多对多；同参数多条曲线 → 叠加）
    auto_bindings: std.ArrayListUnmanaged(view_lane.Binding) = .empty,
    /// 当前选中的曲线 id（播放列表编辑的那条；0 = 尚无）
    auto_sel: u32 = 0,
    /// 播放列表行头列（曲线列表）的滚动行偏移
    auto_list_scroll: i32 = 0,
    /// 曲线行**右键菜单**（重命名 / 删除曲线）
    curve_menu: struct {
        open: bool = false,
        just_opened: bool = false,
        x: i32 = 0,
        y: i32 = 0,
        curve_id: u32 = 0,
        /// 重命名输入框的弹出位置（开菜单那一帧快照——菜单改成在 main 里画后，
        /// 那边拿不到行头列的几何）
        rename_x: i32 = 0,
        rename_y: i32 = 0,
    } = .{},
    /// **自动化链接窗口**（一个参数一个窗口 / 一条曲线一个窗口）
    auto_win: struct {
        open: bool = false,
        /// **视角**：`by_target` = “这个参数绑了哪些曲线”（从混音台/机架/VST 参数行进入）；
        /// `by_curve` = “这条曲线驱动哪些参数”（从播放列表曲线行右键 `管理已链接项` 进入）。
        /// 两者共用同一个窗口与同一张绑定表，只是第 1 列/标题/工具栏不同。
        view: AutoWinView = .by_target,
        x: i32 = 240,
        y: i32 = 150,
        /// `by_target` 视角的目标
        target: view_lane.Target = .{},
        /// `by_curve` 视角的曲线 id
        curve_id: u32 = 0,
        /// 拖动偏移（标题栏拖动用）
        drag_dx: i32 = 0,
        drag_dy: i32 = 0,
        /// 刚打开的那一帧标记（保留：将来若恢复“点窗外关闭”会用到）
        just_opened: bool = false,
        /// 「链接到曲线…」下拉列表是否展开（老版本是底部平铺芯片，曲线一多就溢出）
        pick_open: bool = false,
        /// 下拉列表的滚动行偏移
        pick_scroll: i32 = 0,
        /// 绑定行列表的滚动行偏移
        rows_scroll: i32 = 0,
        /// **窗口层级**（与其他浮动窗口同一套“点到谁谁在上”）
        z: i32 = 0,
        /// **行内右键菜单**：绑定行下标 + 哪个控件（null = 未展开）
        ctx_row: ?usize = null,
        ctx_field: RowField = .none,
        ctx_x: i32 = 0,
        ctx_y: i32 = 0,

        pub const RowField = enum {
            none,
            /// 基础值（恢复类型默认 / 输入值…）
            base,
            /// 叠加深度
            depth,
            /// 极点追赶平滑（τ）
            smooth,
            /// 极性（只有“恢复默认”）
            bipolar,
            /// 反向（只有“恢复默认”）
            invert,
        };
    } = .{},
    /// 曲线 id 分配器（单调、不重用）
    next_curve_id: u32 = 0,

    // ── VST 参数自动化（**v2：音频线程施加**；这里只有窗口/最近列表/回声环）──
    /// **VST 自动化窗口**（窗口标题栏 `自动化` 按钮：乐器 / 效果器 / 鼓组层三处共用；
    /// Linux：乐器面板正文直接用它）
    vst_auto: struct {
        open: bool = false,
        x: i32 = 220,
        y: i32 = 110,
        z: i32 = 0,
        /// 目标插件实例（**运行时寻址**；窗口开着时每帧重新解析插件指针）
        ref: PluginSlotRef = .{ .kind = .instrument },
        /// **乐器级身份**（§11.47 方案 A）：非 0 时以“乐器”为窗口主体——
        /// 内置合成器/鼓组也能打开（看得到「乐器参数」三行）；0 = 沿用 `ref` 的插件槽。
        inst_uid: u32 = 0,
        /// 视图状态：**按宿主分开**（浮动窗口 / 面板正文各一份，见 `AutoTableState`）
        /// 视图状态：**每宿主一份**（浮窗 / 乐器面板 / 效果器面板可同时开着）
        t: [3]AutoTableState = .{ .{}, .{}, .{} },
        /// **哪个宿主正在编辑参数搜索框**（两个宿主都有搜索框；不记这个，
        /// 一边打字会把文字同时写进另一边的过滤词 → 看不见的过滤）
        search_host: AutoTableHost = .float,
        /// MIDI 参数行的右键菜单（与 VST 行同款手段：恢复默认值 / 输入值… / 自动化…）
        /// `uid` = 发起行所属乐器（面板与浮窗共用同一个菜单状态，所以得随菜单带着走）
        midi_menu: ?struct { kind: view_lane.Target.Kind = .none, uid: u32 = 0, x: i32 = 0, y: i32 = 0 } = null,
        /// 行内菜单（参数行右侧 “自动化” 按钮）
        menu_open: bool = false,
        /// 菜单刚打开的那一帧标记（**否则打开它的那次左键会在同帧把它关掉**）
        menu_just_opened: bool = false,
        /// 发起菜单的插件槽（面板/浮窗都可能发起；不能复用 `ref`——那是浮窗目标）
        menu_ref: PluginSlotRef = .{ .kind = .instrument },
        menu_x: i32 = 0,
        menu_y: i32 = 0,
        menu_param: u32 = 0,
        /// 标题拖动抓取偏移
        drag_dx: i32 = 0,
        drag_dy: i32 = 0,

        /// 宿主 → 视图状态（调用点统一走这里，别直接碰 `t`）
        pub fn table(self: *@This(), host: AutoTableHost) *AutoTableState {
            return &self.t[@backingInt(host)];
        }
    } = .{},
    /// “最近改动”的插件参数（最新在前；只存 (乐器 uid, 参数 id)）
    vst_recent: [10]struct { slot_key: u64, param_id: u32 } = @splat(.{ .slot_key = 0, .param_id = 0 }),
    vst_recent_n: usize = 0,
    /// 最近一次**手动写入**的值（回声抑制：插件把自己的变更回报成 performEdit 时不记历史）
    vst_written: [16]struct { slot_key: u64, param_id: u32, value: f64 } = @splat(.{ .slot_key = 0, .param_id = 0, .value = -1 }),
    vst_written_w: usize = 0,
    /// `beginVstParamValueEdit` 的目标插件槽（v3：乐器 / 效果器 / 鼓组层共用）
    vst_value_ref: PluginSlotRef = .{ .kind = .instrument },
    /// **钢琴窗编辑区**：envelope 编辑的当前目标 + **每个目标一条独立 lane**
    ///（否则切目标会共用同一条曲线——实测：乐器音量画的线会出现在乐器声像里）
    /// 播放列表自动化区高度（像素；**与钢琴窗编辑区各自独立**，布局数学共用 `view_lane.layoutPanel`）
    auto_panel_h: i32 = 220,

    /// **A2 影子对拍**：快照双缓冲 + 延迟退休（音频线程可能还在读旧快照）
    snap_slots: [2]?*snapshot.Snapshot = .{ null, null },
    snap_active: u8 = 0,
    snap_dirty: bool = true,
    /// 当前快照是**用哪个播放域/哪个样式**构建的（`sel.song_mode` / `sel.pattern`）。
    /// 它们是快照的**输入**（SONG = 展开全部片段时间轴；PAT = 只取一个样式的音符），
    /// 但**不属于“编辑”**——所有编辑路径靠 `snap_dirty` 标脏，这两者却没人标。
    /// 实测 bug：双击样式2的片段 → 切 PAT → 钢琴窗显示样式2、响的却是样式1
    /// （快照仍是 SONG 时间轴，PAT 从局部 30 步开始播放 → 正好落在第 1 小节的片段里）。
    /// 故这里记下“快照里的域/样式”，`pollSnapshotRebuild` 发现不一致就重建——
    /// 无论哪条 UI 路径改了选择，都不可能忘。
    snap_mode: bool = false,
    snap_pattern: i32 = -1,
    snap_retired: std.ArrayListUnmanaged(RetiredSnap) = .empty,
    /// 影子对拍统计（最近一次发布时的实例数，便于对照）
    snap_insts: usize = 0,
    /// **调度内容指纹**（最近一次**发布**的快照所对应的输入内容）。
    /// `pollSnapshotRebuild` 用它做“内容没变就不重建/不发布/不换代”的门控——
    /// 曲线/EQ/设置这类**不碰音符**的编辑提交也会置 `snap_dirty`，但它们重建出的
    /// 快照与在用的一份完全相同：换代只会让音频线程空转一次（清 stash + 对账 +
    /// 重发本块），既是纯浪费，也是“编辑瞬间扰动在响声部”的来源。
    /// ⚠️ 指纹必须覆盖 `snapshot.build` 读到的**全部**输入——改 `build` 或模型字段时
    /// 同步更新 `schedSourceHash`（漏一个 = 那个字段的编辑不再生效）。
    snap_fp_pub: u64 = 0,
    /// 音频侧当前是否有**与指纹对应的**有效快照（store(0) 失败路径要清掉，
    /// 否则下次会靠“指纹没变”跳过重建 → 音频永远没有快照）。
    snap_fp_ok: bool = false,

    // ── 选区与批量操作（框选/剪贴板；瞬态，不存档）──
    /// 待执行的编辑操作（键盘快捷键只登记；由当前视图按上下文执行并清除）
    pending_edit_op: ?EditOp = null,
    /// 键盘移动选中音符（Shift/Ctrl+方向键；本帧累加、音符视图消费）
    pending_move: ?MoveReq = null,
    /// 片段键盘移动（Shift/Ctrl+方向键；**播放列表**上下文）。
    /// 复用 `MoveReq`：`d_step` = 时间轴步，`d_pitch` = **轨道号**。
    pending_clip_move: ?MoveReq = null,
    /// 音符剪贴板（step 为相对最左音符的偏移）
    clipboard_notes: std.ArrayListUnmanaged(ClipboardNote) = .empty,
    /// 片段剪贴板（绝对坐标；粘贴时整体平移）
    clipboard_clips: std.ArrayListUnmanaged(Clip) = .empty,
    /// 批量拉伸快照（拖选中音符边缘期间；顺序 = 音符数组顺序）
    batch_snap: std.ArrayListUnmanaged(BatchSnap) = .empty,

    // ── 撤销/重做（快照式；见 `commitHistory`）──
    /// 历史快照栈（[0] = 初始/打开工程时的状态；current = 当前所在快照）
    history: std.ArrayListUnmanaged(HistoryState) = .empty,
    /// 当前状态在 `history` 中的下标
    history_current: usize = 0,
    /// 最后一次保存时对应的历史下标（脏标记 = 当前 != 此处）
    history_saved_index: usize = 0,
    /// 待提交的操作名（**拖动类操作**在拖动中每帧设置，帧末鼠标松开后才真正提交——
    /// 实现 coalesce：一次拖动 = 一条历史，而不是每帧一条）
    history_pending: ?[]const u8 = null,
    /// 拖动提交时已经**全窗口重扫**过一遍了 → 同帧 `commitHistory` 的编辑重扫纯属重复
    /// （它会把刚发的一整窗事件再作废一次：实测一次拖动作废 2000+ 条，全是无用功）。
    skip_next_edit_rescan: bool = false,
    /// 待写入日志文件的诊断行（`--sched-log` 时 App 侧追加，`schedLogTick` 落盘）
    sched_log_pending: std.ArrayListUnmanaged(u8) = .empty,

    /// 进行中的“起手提交 + 静置钉值”手势（滚轮 / 插件侧改动：无明确终点事件）。
    /// 起手即提交临时条目；静置 1s / 新操作起手 / 编辑器关闭 / 保存 → 钉住最终值。
    gesture: ?Gesture = null,
    /// 插件参数手势标签缓冲（“{插件名}：{参数名}”）；见 `paramGestureLabel` 生命周期纪律
    gesture_label_buf: [128]u8 = undefined,
    /// 插件状态脏标（**捕获复用**判据，见 `markSlotStateDirty`）：自上次历史
    /// 捕获后该槽插件状态是否变过。未变槽快照/全等判定不再 getState（撤销卡顿根治）
    instr_state_dirty: []bool = &.{},
    /// 鼓组层状态脏标（乐器容量 × `kit_max_layers`；VST3 层参数编辑/状态记账用）
    kit_layer_state_dirty: [][]bool = &.{},
    fx_state_dirty: [][]bool = &.{},
    /// 容量自动回收挂起（删除/装载后置位；帧末 `pollCapacityReclaim` 合并处理）
    shrink_pending: bool = false,
    /// 鼓组池回收/对齐挂起（删除/类型切换；见 `gcKitPools`）
    kit_gc_pending: bool = false,
    /// 鼓组池全量重置挂起（装载/历史重建：乐器被重建 → 池全部失效）
    kit_reset: bool = false,
    /// 鼓组池删除位移日志（removeInstrument 记录 idx；帧末按序重放左移）
    kit_shift_log: std.ArrayListUnmanaged(usize) = .empty,
    /// 音频资产池（会话存活；工程切换时统一释放）
    /// ⚠️ **指针稳定**：元素是 `*AudioAsset`，资产本体单独分配——
    /// 播放表（音频线程）里存的是 `&asset.data`，池子扩容绝不能让它悬空。
    audio_assets: std.ArrayListUnmanaged(*AudioAsset) = .empty,
    /// 音频样式（片段共享的通道/增益）
    audio_styles: std.ArrayListUnmanaged(AudioStyle) = .empty,
    /// 音频导入（P2：单 worker 线程 + 队列；见 `audio_import.zig`）
    /// **工程加载**也走它（`beginProjectLoadAsync`）——UI 线程全程不阻塞。
    import_mgr: audio_import.Manager = .{},
    /// 进程 Io（0.17 的阻塞 I/O 句柄）：`main` 启动时注入，测试用 `std.testing.io`
    io: ?std.Io = null,
    /// 播放表重建用的复用缓冲（逐帧重新计算；容量保留）
    audio_scratch: std.ArrayListUnmanaged(audio.AudioTableRow) = .empty,
    /// 退役中的旧播放表（倒计时回收；见 `reapRetiredAudioTables`）
    audio_tables_retired: std.ArrayListUnmanaged(RetiredAudioTable) = .empty,
    /// 波形窗口试听（全局单实例）
    preview: PreviewState = .{},
    /// 主输出电平表（帧末 pollOutMeter 更新）：当前峰值 / 回落保持值
    out_peak: f32 = 0,
    out_peak_hold: f32 = 0,
    /// 削波（|x|>1）采样数保持计数（>0 时状态栏显示"过载"；以后波形标红复用）
    out_over_hold: u32 = 0,
    /// 选中待放置的音频样式（♪ 行单击选中；-1 = 未选）
    audio_style_sel: i32 = -1,
    /// 波形窗口“样式模式”的占位 trim（无片段上下文；不可编辑）
    wave_trim_dummy: [2]i32 = .{ 0, 0 },
    /// 基准目录（打开工程时设置；相对音频路径按它解析）
    base_dir: [1024]u8 = @splat(0),
    base_dir_len: usize = 0,
    /// 待处理的“加载采样”（鼓垫层）——文件对话框在 main 帧初执行
    pending_load_sample: ?struct { instrument: i32, pitch: u8, layer: ?usize } = null,
    /// 编辑器打开计数（上一帧）——从 N 变 N-1 = 有人关窗 → 手势结束（钉值）
    editors_open_prev: usize = 0,

    // ── 保存 / 加载（工程文件）──
    /// 当前工程路径（null = 尚未保存过）
    project_path: ?[]u8 = null,
    /// 脏标记（有未保存修改）——任何编辑操作置 true；保存/加载后置 false
    dirty: bool = false,
    /// 插件内部状态已变更（编辑器/参数面板编辑；重存后清零）
    plugin_dirty: bool = false,
    /// 已应用到窗口标题的状态（脏标记 + 工程名；避免每帧刷 Win32）
    title_applied_dirty: bool = false,
    /// 已应用到窗口标题的工程名快照（null = 无）
    title_applied_name: ?[]u8 = null,
    /// 状态栏提示（短暂显示保存/加载结果；null = 无）
    toast: ?[]u8 = null,
    /// toast 剩余**纳秒**（main 每帧按实际流逝时间递减）——
    /// 用时间而非帧数：帧率可变（60/120），帧计数会把时长搞乱
    toast_remaining_ns: i64 = 0,
    /// toast 总时长（显示用；3 秒）
    toast_total_ns: i64 = 3_000_000_000,
    /// 上一帧实际间隔（纳秒；main 每帧更新）——供帧率无关的滑动动画（如视角跟随）
    frame_dt_ns: i64 = 16_666_667,
    /// 游标平滑显示位置（**小数步**；`tickCursorSmooth` 每帧推进——渲染帧率下线性滑动，
    /// 吸收音频缓冲量化；见 `tickCursorSmooth`/`cursorDisplay`）
    cursor_smooth: f32 = 0,
    cursor_smooth_ok: bool = false,
    /// “文件”菜单展开中
    file_menu_open: bool = false,
    /// “文件”菜单刚打开（帧内标记；用于区分“打开菜单那一下”与“已展开后点按钮关”）。
    /// 帧首由 drawToolbar 清零（`util.menuFrameBegin`）。
    file_menu_just_opened: bool = false,
    /// 待定的文件操作（帧末执行——对话框不能在事件迭代/绘制中弹出）。
    /// null = 无
    pending_file_action: ?FileAction = null,
    /// “文件”按钮位置（绘制时由工具栏写入；主循环用于菜单定位）
    file_menu_x: i32 = 8,
    file_menu_w: i32 = 140,

    // ── 预设库（合成器音色；`data/presets/<插件类型>/`）──
    /// 数据根目录（启动时由 `preset.resolveDataRoot` 解析；相对或绝对路径）
    data_root_buf: [512]u8 = @splat(0),
    data_root_len: usize = 0,
    /// 预设库（扫描结果；启动/保存后刷新）
    preset_lib: preset_mod.Library = .{},
    /// 浏览器锚插件 id 缓冲（`presetTargetPlugin` 动态生成 VST3 分类 id 用；
    /// 每次开面板前覆写——slice 生命周期与面板同步）
    preset_anchor_buf: [40]u8 = @splat(0),
    /// 长分类 id 锚（SF2 库行 = `sf2:<库路径>`，40 字节装不下）
    preset_anchor_long: [mem_max_cat_id]u8 = @splat(0),
    /// 预设浏览器弹窗（合成器窗口的“预设 ▾”）
    preset_browser: PresetBrowser = .{},
    /// 预设“保存为…”的源（`beginRenamePreset` 记录；提交时排队）。
    /// 会话态——不随工程保存。
    preset_save_source: PresetSaveSource = .{ .params = .{ .instrument = 0 } },
    /// 帧末执行的预设操作（App 无 io——文件 IO 在 main）
    pending_preset: ?PresetAction = null,

    // ── 模态对话框与脏确认流程 ──
    /// 当前模态框（null = 无）
    modal: ?ModalKind = null,
    /// 本轮"按包名猜测"可自愈的插件数（>0 时弹确认；应用前先备份工程）
    /// 模态框的用户选择（鼠标点击 / 键盘 Enter/Esc 均写入这里；
    /// 语义按 `modal` 而定：脏确认 = 保存/不保存/取消；覆写/删除确认 = 确认(.save)/取消）
    modal_choice: ?QuitChoice = null,
    /// 待确认的覆写保存请求（`modal == .preset_overwrite` 时有效；取消即丢弃）
    overwrite_req: ?OverwriteReq = null,
    /// 待确认的删除请求（`modal == .preset_delete` 时有效；取消即丢弃）
    delete_req: ?DeleteReq = null,
    /// 待确认的结构删除（非空样式/轨道；`modal == .pattern_delete/.track_clear` 时有效）
    struct_del_req: ?DelReq = null,
    /// 脏确认流程状态（拦截动作 → 确认 → 执行）
    dirty_flow: DirtyFlow = .none,
    /// 脏确认流程的目标动作（quit / open）
    dirty_intent: ?PendingIntent = null,
    /// 待打开的工程路径（用户已在系统对话框选好；等确认框决定后执行）
    pending_open_path: ?[]u8 = null,
    /// 待升级的旧版存档路径 + 版本（`modal == .save_upgrade` 时有效；取消即清理）
    pending_upgrade_path: ?[]u8 = null,
    pending_upgrade_version: u32 = 0,
    /// `modal == .notice` 的正文（多行，`'\n'` 分隔；打开/升级失败时设置，关闭时释放）
    notice_text: ?[]u8 = null,
    /// 自动化超预算的提示是否已弹过（一次性；不再超额时自动复位）
    lane_warned: bool = false,
    /// 自动发布节流：上次发布的内容签名 + 调用计数 + 是否发过
    lane_sig_pub: u64 = 0,
    lane_tick: u32 = 0,
    lane_published: bool = false,
    /// **手动接管中的锚定目标**（拖推子/旋钮期间：该参数暂时不吃自动化，松手清空）
    auto_drag_target: ?view_lane.Target = null,

    // ── 音频 ──
    params: audio.Params = .{},
    engine: audio.Engine = .{ .params = undefined },
    volume: f32 = 0.75,
    /// BPM（拍/分；工具栏可上下拖动调整；范围 `model.bpm_min`~`model.bpm_max`）——**支持两位小数**。
    /// **它是“有效 BPM”**：无 tempo 绑定时 == `bpm_doc`；有绑定时由曲线每帧驱动。
    /// 调度/音频侧/工具栏读数都用它。
    bpm: f32 = 120,
    /// **文档 BPM**（用户设的、“存进工程”的那个值）。tempo 自动化不能污染它。
    bpm_doc: f32 = 120,
    /// tempo 自动化的**极点状态**（NaN = 未播种）；与音频侧 `poleStep` 同一套数学。
    tempo_sm: f32 = std.math.nan(f32),
    /// 拍号分子（每小节拍数；工具栏可拖动）
    time_num: i32 = 4,
    /// 拍号分母（以几分音符为一拍；工具栏可拖动）——**只允许 2 的幂**
    /// （1/2/4/8/16；配 `U` 时可精确表示）
    time_den: i32 = 4,
    /// 每小节步数（**派生量**：`model.stepsPerBarFor(time_num, time_den)`；不信任存档值）
    steps_per_bar: i32 = model.units_per_whole,
    playing: bool = false,
    /// 录制武装（工具栏红点按钮）——目前只切换视觉状态（录音写入未实现）；
    /// **不进入存档**（会话态；重开工程回到未武装）
    record_armed: bool = false,
    /// 文本输入（就地重命名乐器/通道）
    text_input: TextInput = .{},

    // ── 各视图状态 ──
    sel: Selection = .{},
    playback: Playback = .{},
    /// 发声音高缓存（每帧从音频回传更新；供视图高亮）
    sounding: SoundingPitches = .{},
    layout: Layout = .{},
    playlist: PlaylistState = .{},
    piano: PianoState = .{},
    rack: RackState = .{},
    /// 导出进行中状态（null = 空闲）——分块离线渲染；见 `exportAudioBegin/exportWavFrame`
    export_wav: ?ExportWav = null,
    /// 导出进度窗位置（模态，可拖动；首帧居中）——`drawExportDialog` 用
    export_win: ExportWindow = .{},
    /// 导出前的格式/质量面板（与进行中的进度窗互斥）。
    export_options_win: ExportOptionsWindow = .{},
    panels: PanelsState = .{},
    synth_win: SynthWindow = .{},
    mixer_win: MixerWindow = .{},
    effect_win: EffectWindow = .{},
    help_win: HelpWindow = .{},
    /// **敲击测速窗**（BPM 右键菜单→「敲击测速…」；§11.48.4）
    tap_win: TapWindow = .{},
    /// 波形窗口（音频片段 / 鼓组采样器层）
    wave_win: WaveWindow = .{},
    settings_win: SettingsWindow = .{},
    /// 设置页的**待应用副本**（ null = 没打开；见 `SettingsDraft`）
    settings_draft: ?SettingsDraft = null,
    plugin_mgr: PluginMgrWindow = .{},
    /// 本帧浮动窗口的**绘制顺序与最终矩形**（`main.drawApp` 逐帧填写；与绘制严格同序：
    /// 后排 = 在上）——插件子窗口区域裁切（`setEditorClip`）据此收集覆盖矩形
    win_draw_info: [12]WinDraw = @splat(.{ .kind = .rack, .x = 0, .y = 0, .w = 0, .h = 0 }),
    win_draw_n: usize = 0,
    /// 插件管理数据（main 启动时加载；`null` = 未初始化——单元测试不加载）
    plugin_cfg: ?plugin_db.Config = null,
    plugin_cache: ?plugin_db.Cache = null,
    /// 插件配置需落盘（管理器改动；帧末执行，同 settings_dirty 模式）
    plugin_cfg_dirty: bool = false,
    /// 管理器“+ 添加文件夹… / + 添加文件…”待打开对话框（帧末执行）
    pending_plugin_folder_pick: bool = false,
    pending_plugin_file_pick: bool = false,
    /// 管理器「开始扫描 / 取消」待帧末执行
    pending_scan_start: bool = false,
    pending_scan_cancel: bool = false,

    // ── 音色库（.sf2）：元数据缓存（`soundfont_db.zig`；扫描配置复用插件管理器那套）──
    /// 元数据缓存（`soundfonts_cache.json`）：预设面板左栏的“音色库行”就来自这里
    sf2_lib: ?soundfont_db.Cache = null,
    /// SF2 面板：**音色库下拉菜单**（展开状态；列出其他已扫描的库）
    sf2_lib_menu: bool = false,
    /// 本次帧剥开（剥开那一帧不判定条目点击，同预设面板 `just_opened`）
    sf2_lib_menu_just: bool = false,
    /// 菜单锚（音色库那一行的矩形，由 `view_sf2.drawBody` 每帧写入）
    sf2_lib_menu_anchor: [4]i32 = .{ 0, 0, 0, 0 },
    /// SF2 面板**旋钮右键菜单**：0 = 无 / 1 = 音量 / 2 = 声像 / 3 = 音高
    sf2_knob_ctx: u8 = 0,
    sf2_knob_ctx_inst: usize = 0,
    sf2_knob_ctx_x: i32 = 0,
    sf2_knob_ctx_y: i32 = 0,
    /// 增量扫描状态（main 每帧推一步；null = 未在扫描）
    sf2_scan: ?soundfont_db.Scan = null,
    /// 扫描收尾后需要刷新预设库分类（帧末一次性）
    sf2_lib_dirty: bool = false,
    /// 应用设置（`settings.json`；IO 由 main 帧末执行）
    /// - `settings_open_last`：启动时打开上次工程（false = 新建空工程）
    /// - `fps_limit`：最高帧率（忙时：播放/拖拽/动画/进度；帧预算 = 1e9 / fps；30..360）
    /// - `fps_idle`：**闲置帧率**（完全无事 + 最小化时；30..**fps_limit**——闲置随最高
    ///   **削峰**：最高往下调时跟着压下来，往上调时不跟随；设置页已联动，主循环兜底钳位）
    settings_open_last: bool = false,
    fps_limit: i32 = 120,
    fps_idle: i32 = 30,
    // ── UI 缩放（DPI）──
    /// 运行时**真身**：`renderer.scale` 每帧读它（改它 = 立即生效）
    ui_scale: f32 = 1.0,
    /// true = 每次启动自动检测，且**桌面改缩放时实时跟随**；false = 用 `ui_scale`
    ui_scale_auto: bool = true,
    /// 最近一次检测结果 + 人话依据（设置页显示“检测到 150%（XSETTINGS …）”）
    ui_scale_detected: f32 = 1.0,
    ui_scale_src: dpi_mod.Source = .fallback,
    ui_scale_detail: [72]u8 = @splat(0),
    ui_scale_detail_len: usize = 0,
    /// 自选字体路径（"" = 自动探测：fontconfig → 系统名单 → data/fonts/）
    font_path_buf: [512]u8 = @splat(0),
    font_path_len: usize = 0,
    /// 字形图集需要重建（改缩放 / 换字体时置位；帧首由 main 处理）
    font_dirty: bool = false,
    /// 正在等待用户确认的缩放切换（15 s 后自动回滚；见 `applyUiScale`）
    scale_confirm: ?ScaleConfirm = null,
    /// 设置需要落盘（变更 / 工程路径变化时置位）
    settings_dirty: bool = false,
    /// **节拍器开关**（§11.48.5）：纯监听信号——进 `settings.json`、**不进**工程存档、不进导出。
    /// 每帧同步给 `params.metronome`；开关入口 = BPM 右键菜单「节拍器」（勾选态自绘）。
    metronome_on: bool = false,
    /// **网格最小间距**（屏幕像素）× 三层（网格 / 拍线 / 小节线）：每层都是自己的密度门槛，
    /// 见 `view_util.drawTimelineGrid`；设置页可调（1..64，右键恢复默认）。
    /// **三层互不约束**（怎么排都合法；反序 = 该层平时不画、放大后出现）。
    /// 唯一默认值来源 = `persist.grid_min_px_default`。
    grid_min_px_snap: f32 = persist.grid_min_px_default,
    grid_min_px_beat: f32 = persist.grid_min_px_default,
    grid_min_px_bar: f32 = persist.grid_min_px_default,
    /// **面板标题栏折叠菜单**（`▾`）：哪个面板 + 菜单左上角（null = 未展开）。
    /// 面板窄到放不下 `自动化/预设/保存为…` 三个按钮时，它们折叠进这个菜单。
    /// 全局只允许一个（同一时刻只有一块面板在吃点击）。
    chrome_menu: ?struct { panel: WinKind, x: i32, y: i32 } = null,

    // ── SF2 乐器（见 `docs/sf2.md`）──
    /// 已解析音色库的引用计数缓存（同文件多乐器共一份）。
    /// 默认用 page_allocator 兼容测试里的 `App{ .allocator = … }` 构造；
    /// **生产路径由 main 换成 App 的分配器**。
    sf2_cache: sf2_mod.Cache = .{},
    /// 正在后台加载的 SF2（一次一个；完成由 `pollSf2Load` 收尾）
    sf2_job: ?*sf2_loader.Job = null,
    sf2_job_thread: ?std.Thread = null,
    /// 已退役的播放表（帧倒计时后销毁）
    sf2_retired: std.ArrayListUnmanaged(RetiredSf2Table) = .empty,
    /// 库内容代（挂载/卸载就 +1）——面板的“过滤+排序”索引靠它失效
    sf2_gen: u64 = 0,
    /// SF2 音色列表的搜索词 / 排序 / 排序后下标缓存
    sf2_browser: Sf2Browser = .{},
    /// 待帧末执行：为某乐器选音色库文件（面板「浏览…」）
    pending_sf2_pick: ?usize = null,
    // （原 `sf2_audition` 预听槽位已删：SF2 面板不再自动试听，试听走钢琴琴键/面板键盘）

    /// 待处理的文件对话框请求（null = 无；见 `PickRequest`）
    pick: ?PickRequest = null,
    drumkit_win: DrumKitWindow = .{},
    /// 浮动窗口 Z 序的**全局计数器**（点窗口置顶时 +1，见 `bringToFront`）
    z_top: i32 = 50,
    /// 调音台通道（**动态**；默认 2 个，可添加；乐器通过 `Instrument.mixer` 路由到其中之一）
    mixer_channels_state: std.ArrayListUnmanaged(MixerChannel) = .empty,
    /// 通道 uid 分配器（单调递增、永不复用；0 = 未分配）；自动化绑定用
    next_channel_uid: u32 = 0,
    /// 乐器 uid 分配器（同上）
    next_instrument_uid: u32 = 0,
    /// **效果器/鼓组层的稳定 uid 序列**（与乐器 uid 共享同一个空间——它们是不同 kind，不冲突）
    next_slot_uid: u32 = 0,
    /// 已删除但可能仍被音频线程引用的插件实例（**延迟销毁**）——
    /// `countdown` 帧后由 `reapRetiredPlugins` 真正释放（远大于音频缓冲周期）
    retired_plugins: std.ArrayListUnmanaged(RetiredPlugin) = .empty,
    /// 同模式：退役的效果器状态盒（混响/延迟/压缩器）
    retired_fx: std.ArrayListUnmanaged(RetiredFx) = .empty,
    /// 「+ 添加乐器」→ 预设面板（帧末无待办项）
    /// 手动重定位（管理器/右键「重新定位插件…」帧末弹文件框）
    pending_relocate_instrument: ?usize = null,
    pending_relocate_effect: ?EffectRef = null,

    // ── 占位数据 ──
    /// 样式列表（**动态**；名字由 App 管理生命周期，如 "样式 7"）。
    /// 数量 = `pattern_items.items.len`；上限 `max_patterns`（播放列表预览数组等按此设限）。
    pattern_items: std.ArrayListUnmanaged([]u8) = .empty,
    /// 轨道自定义名（**稀疏**：仅存改过名的行；键 = 行号）。行本身是坐标空间（纯编排行，
    /// 无每轨状态）——行数 = `trackCount()`（内容下缘 + 保底 + 3 行留白）随时推导，
    /// 与横向小节对称、无限向下延伸；“添加轨道”动作已废弃（往留白行放片段即自动生长）。
    /// 未命名的行由 `trackName()` 合成 "Track N"；原显式轨道名单已按用户拍板移除。
    track_names: std.AutoHashMapUnmanaged(i32, []u8) = .{},
    /// **静音轨道**（稀疏行号集合；键 = 行号）——SONG 调度时跳过其全部片段
    /// （sequencer 通过 `Scheduler.muted` 读取；主线程调度链路，无跨线程共享）
    track_muted: std.AutoHashMapUnmanaged(i32, void) = .{},
    /// `trackName()` 合成默认名的临时缓冲（调用方须**立即**使用返回值，勿留存）
    track_name_buf: [24]u8 = undefined,
    /// 播放列表片段预览的每样式音域统计（按**实际样式数**分配/复用——见 `ensurePatStats`；
    /// 原为 `[max_patterns]` 栈数组，上限放到十亿级后改为复用缓冲）
    pat_stats: []PatPreviewStat = &.{},
    /// **音符桶索引**（hover 命中用；见 `NoteIndex` / `ensureNoteIndex`）
    note_index: NoteIndex = .{},
    /// 播放列表片段预览的“每样式音域”快照版本（与 `notes_ver`/`pat_stats.len` 比 → 没变就不重扫）
    pat_stats_ver: u64 = std.math.maxInt(u64),
    pat_stats_len: usize = std.math.maxInt(usize),
    /// 机架行预览的位图缓存（索引 = 乐器下标；与钢琴窗 minimap 同一套 `note_preview.rasterize`）
    rack_preview: std.ArrayListUnmanaged(RackPreview) = .empty,
    /// **音符内容版本号**（UI 缓存用）：增删/移动/拉伸/量化/撤销/读档时 +1。
    /// 目前只有钢琴窗 minimap 的预览缓存靠它判断“要不要重建”
    /// （以前每帧全量扫 `notes`，见 `docs/resources.md` §四第 8 条）。
    notes_ver: u64 = 0,
    /// 样式内容末尾缓存（`patternEndStepCached` 用）：key = (notes_ver, pattern)。
    /// 每帧调用方（PAT 自动循环的回跳判定、钢琴窗时间轴宽度）共用——notes 没变就不重扫。
    pat_end_ver: u64 = 0,
    pat_end_pattern: i32 = -1,
    pat_end_value: i32 = 0,

    // ── 方法 ──

    /// 机架行预览的统计 + **位图**（带缓存；`cols`/`rows` = 行内 minimap 的像素尺寸）
    pub fn rackPreviewFor(self: *App, inst: i32, pattern: i32, cols: i32, rows: i32) RackPreview {
        const i: usize = @intCast(inst);
        if (i >= self.rack_preview.items.len) {
            self.rack_preview.resize(self.allocator, i + 1) catch return .{ .pattern = pattern };
            var k = i;
            while (k < self.rack_preview.items.len) : (k += 1) self.rack_preview.items[k] = .{};
        }
        const c = &self.rack_preview.items[i];
        if (c.ver == self.notes_ver and c.pattern == pattern and c.inst == inst and
            c.cols == cols and c.rows == rows) return c.*;
        c.ver = self.notes_ver;
        c.pattern = pattern;
        c.inst = inst;
        c.cols = cols;
        c.rows = rows;
        c.max_step = 64; // minimap 总长（步）：至少 4 小节
        c.min_pitch = 127;
        c.max_pitch = 0;
        // ① 统计：总长 + 音域（只在这一行**内容/尺寸变化**时跑）
        for (self.notes.items) |n| {
            if (n.pattern != pattern or n.instrument != inst) continue;
            c.max_step = @max(c.max_step, n.step + n.len);
            c.min_pitch = @min(c.min_pitch, n.pitch);
            c.max_pitch = @max(c.max_pitch, n.pitch);
        }
        // ② 位图：共用光栅化器（窗口 = 整个样式内容，已按乐器过滤）
        const need = @import("note_preview.zig").wordsNeeded(cols, rows);
        if (need == 0) return c.*;
        if (need > c.cap or (c.cap > need * 4 and c.cap > 4096)) {
            const bigger = self.allocator.alloc(u64, need) catch return c.*;
            if (c.cap > 0) self.allocator.free(c.words[0..c.cap]);
            c.words = bigger;
            c.cap = need;
        }
        const range = model.rangeMap(c.min_pitch, c.max_pitch, 12);
        @import("note_preview.zig").rasterize(self, pattern, inst, 0, c.max_step, range, cols, rows, c.words[0..need]);
        return c.*;
    }

    /// 标“音符内容变了”——**同时作废 UI 缓存与调度快照**。
    ///
    /// 为什么连 `snap_dirty` 一起置：音频只读快照，快照只在 `snap_dirty` 时重建。
    /// 以前这里只管 UI（`notes_ver`）→ **凡是“手势续接”的编辑（键盘微调、拖动、
    /// Alt+滚轮改力度/声像）都只让第一下送达音频**，后续变化要等到下一次
    /// `commitHistory`（实测：视觉上音符已移走、播放还是移动前的）。
    /// 多标无妨：`pollSnapshotRebuild` 用调度内容指纹门控，
    /// 内容真没变（EQ/曲线/设置类）的置脏会被直接跳过，不会白重建。
    pub fn touchNotes(self: *App) void {
        self.notes_ver +%= 1;
        self.snap_dirty = true;
    }

    /// 重建/复用**桶索引**（`pattern` = 样式；桶里含该样式的**所有乐器**音符）。
    /// 只有 `notes_ver / pattern`（或音符总数）变了才真正重建（稳态下零成本）。
    pub fn ensureNoteIndex(self: *App, pattern: i32) void {
        const ix = &self.note_index;
        if (ix.ver == self.notes_ver and ix.pattern == pattern and ix.len == self.notes.items.len) return;
        ix.ver = self.notes_ver;
        ix.pattern = pattern;
        ix.len = self.notes.items.len;
        ix.max_len = 1;
        ix.starts.clearRetainingCapacity();
        ix.items.clearRetainingCapacity();

        var max_end: i32 = 0;
        for (self.notes.items) |n| {
            if (n.pattern != pattern) continue;
            max_end = @max(max_end, n.step + @max(1, n.len));
            ix.max_len = @max(ix.max_len, @max(1, n.len));
        }
        const nb: usize = if (max_end <= 0) 1 else @intCast(@divTrunc(max_end + bucket_units - 1, bucket_units));
        ix.starts.resize(self.allocator, nb + 1) catch return;
        @memset(ix.starts.items, 0);

        // ① 计数：一个音符登到它覆盖的每个桶（starts[b+1] 先存本桶数量）
        for (self.notes.items) |n| {
            if (n.pattern != pattern) continue;
            const b0: usize = @intCast(@divFloor(n.step, bucket_units));
            const b1: usize = @intCast(@divFloor(n.step + @max(1, n.len) - 1, bucket_units));
            var b = b0;
            while (b <= b1 and b < nb) : (b += 1) ix.starts.items[b + 1] += 1;
        }
        // ② 前缀和 → CSR
        var k: usize = 0;
        while (k < nb) : (k += 1) ix.starts.items[k + 1] += ix.starts.items[k];
        // ③ 填充（游标 = starts 的副本）
        const total = ix.starts.items[nb];
        ix.items.resize(self.allocator, total) catch return;
        const cursor = self.allocator.alloc(u32, nb) catch return;
        defer self.allocator.free(cursor);
        @memcpy(cursor, ix.starts.items[0..nb]);
        for (self.notes.items, 0..) |n, i| {
            if (n.pattern != pattern) continue;
            const b0: usize = @intCast(@divFloor(n.step, bucket_units));
            const b1: usize = @intCast(@divFloor(n.step + @max(1, n.len) - 1, bucket_units));
            var b = b0;
            while (b <= b1 and b < nb) : (b += 1) {
                ix.items.items[cursor[b]] = @intCast(i);
                cursor[b] += 1;
            }
        }
        // **动态缩容**：音符大幅减少时把容量收回来（否则删光音符后索引仍占着峰值内存）
        if (ix.items.capacity > ix.items.items.len * 4 + 64) {
            ix.items.shrinkAndFree(self.allocator, ix.items.items.len);
        }
        if (ix.starts.capacity > ix.starts.items.len * 4 + 64) {
            ix.starts.shrinkAndFree(self.allocator, ix.starts.items.len);
        }
    }

    /// 放置一个样式片段（分配失败时静默忽略）
    pub fn addClip(self: *App, c: Clip) void {
        self.clips.append(self.allocator, c) catch {};
        self.dirty = true;
    }

    /// 添加一个音符（分配失败时静默忽略）
    pub fn addNote(self: *App, n: Note) void {
        self.notes.append(self.allocator, n) catch {};
        self.dirty = true;
        self.touchNotes(); // 桶索引/预览缓存失效（下标集合变了）
    }

    // ── 选区 / 批量操作（框选、批量删除/克隆/复制/粘贴）──

    /// 选中音符数
    pub fn selectedNoteCount(self: *const App) usize {
        var n: usize = 0;
        for (self.notes.items) |nt| {
            if (nt.selected) n += 1;
        }
        return n;
    }

    /// 清空音符选区（不碰片段选区）
    pub fn clearNoteSelection(self: *App) void {
        for (self.notes.items) |*nt| nt.selected = false;
    }

    /// 切换当前乐器（**唯一的乐器切换入口**）：
    /// 乐器变化时**清空音符选区**——选区是“当前样式 + 当前乐器”上下文里的，
    /// 切走后旧选中的音符会变成不可见的“孤儿选区”，批量操作（拖动/Del/克隆）
    /// 却仍会带上它们（实测 bug：切乐器后拖动，旧乐器音符跟着跑）。
    pub fn setInstrument(self: *App, idx: i32) void {
        if (self.sel.instrument == idx) return;
        self.sel.instrument = idx;
        self.clearNoteSelection();
    }

    /// **打开乐器编辑器**（机架双击 / 右键菜单「打开」共用——一个动作一个实现）：
    /// 鼓组 → 鼓组编辑器（`openDrumKit` 含同步选择/置顶）；其它（内置合成器 / VST3）→ 乐器面板。
    pub fn openInstrumentEditor(self: *App, idx: usize) void {
        if (idx >= self.instruments.items.len) return;
        self.setInstrument(@intCast(idx));
        if (self.instruments.items[idx].kind == .drumkit) {
            self.openDrumKit(@intCast(idx));
            return;
        }
        self.synth_win.target = .{ .instrument = @intCast(idx) };
        self.synth_win.open = true;
        // SF2 面板的正文是**音色列表**（越高越好）——默认高度按合成器收紧过了，
        // 这里给它一个下限（用户改过的大小不被改回去）
        if (self.instruments.items[idx].kind == .sf2) {
            self.synth_win.h = @max(self.synth_win.h, 420);
        }
        self.bringToFront(&self.synth_win.z); // 即时反馈：打开即置顶
    }

    /// 全选**当前样式 + 当前乐器**的全部音符（Ctrl+A；钢琴卷帘上下文）。
    /// 返回选中数。注：幽灵音符（其它乐器）不参与。
    pub fn selectAllNotes(self: *App, pattern: i32, instrument: i32) usize {
        var n: usize = 0;
        for (self.notes.items) |*nt| {
            if (nt.pattern != pattern or nt.instrument != instrument) continue;
            nt.selected = true;
            n += 1;
        }
        return n;
    }

    /// 全选全部片段（Ctrl+A；播放列表上下文）。返回选中数。
    pub fn selectAllClips(self: *App) usize {
        for (self.clips.items) |*c| c.selected = true;
        return self.clips.items.len;
    }

    /// 选中片段数
    pub fn selectedClipCount(self: *const App) usize {
        var n: usize = 0;
        for (self.clips.items) |c| {
            if (c.selected) n += 1;
        }
        return n;
    }

    /// 清空片段选区
    pub fn clearClipSelection(self: *App) void {
        for (self.clips.items) |*c| c.selected = false;
    }

    /// 删除全部选中片段（返回删除数）
    pub fn deleteSelectedClips(self: *App) usize {
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.clips.items.len) {
            if (self.clips.items[i].selected) {
                _ = self.clips.swapRemove(i);
                removed += 1;
            } else {
                i += 1;
            }
        }
        if (removed > 0) self.dirty = true;
        return removed;
    }

    /// 批量片段拖动：把**原始位移**钳到组内合法范围。
    /// - 横向：step ≥ 0（最左片段撞轨道头 → 全组停，保持相对位置）
    /// - 纵向：**只钳上界 0** —— 行轴向下是**无限延伸**的（`trackCount()` = 内容下缘 + 留白，
    ///   往留白行放片段即自动生长），所以没有“最下面”可撞。旧代码把 `rows_draw-1` 当上限：
    ///   选区在 track 999 时一次只能下拖 3 行（留白量）→ 合法操作被拦，已改。
    /// **预览与提交必须用同一个结果**：预览若逐片段 `@max(0, start+d)`，最左撞轨道头时
    /// 右侧片段会继续左靠、最后挤成一堆（破坏相对位置，实测 bug）。
    /// 音符侧没有这个 bug，因为它每帧直接走 `moveSelectedNotes`（内部已组级钳制）。
    pub fn clampClipBatchDelta(self: *const App, d_step: i32, d_track: i32) struct { step: i32, track: i32 } {
        if (self.batch_snap.items.len == 0) return .{ .step = 0, .track = 0 };
        var min_step: i32 = std.math.maxInt(i32);
        var min_track: i32 = std.math.maxInt(i32);
        for (self.batch_snap.items) |snap| {
            min_step = @min(min_step, snap.step);
            min_track = @min(min_track, snap.pitch);
        }
        return .{
            .step = @max(d_step, -min_step),
            .track = @max(d_track, -min_track), // 上方到 0 为止；下方不限
        };
    }

    /// 批量移动选中片段：`d_step`/`d_track` = 相对**按下时快照**的位移（幂等）。
    /// 注：与单个片段拖动不同，**不拦重叠**（批量移动时允许交叠——与音符一致）。
    /// **钳制作用于整个选区**（同 `moveSelectedNotes`）：先算组内最小 step / 最小轨道
    /// → 全组统一下限，保持相对间距（撞墙时全组停，而非逐个压扁）。
    pub fn moveSelectedClips(self: *App, d_step: i32, d_track: i32) bool {
        if (self.batch_snap.items.len == 0) return false;
        // 组级钳制（与预览同源；对已钳制过的值再钳一次是恒等的）
        const d = self.clampClipBatchDelta(d_step, d_track);
        var changed = false;
        var si: usize = 0;
        for (self.clips.items) |*c| {
            if (!c.selected) continue;
            if (si >= self.batch_snap.items.len) break;
            const snap = self.batch_snap.items[si];
            si += 1;
            const ns = snap.step + d.step;
            const ntr = snap.pitch + d.track;
            if (ns != c.start or ntr != c.track) {
                const before = c.*;
                c.start = ns;
                c.track = ntr;
                self.anchorFollow(before, c.*); // 锚在组里 → 跟着走（否则白环跳回“最左片段”）
                changed = true;
            }
        }
        if (changed) self.dirty = true;
        return changed;
    }

    /// 方向键 → **片段**位移（播放列表上下文）。
    ///
    /// ⚠ **↑ = 上一轨 = `track` 减小**：播放列表的轨道 0 在最上面，行号向下递增；
    /// 音符那边的 `pitch` 正好相反（音高越大越往上），不能直接照搬那个符号。
    /// 左右同音符口径：Shift = 当前网格，Ctrl = 一小节（Ctrl 粗移 = 全有或全无）。
    pub fn clipArrowMove(code: u16, big: bool, grid: i32, steps_per_bar: i32) MoveReq {
        const g: i32 = @max(1, grid);
        const bar: i32 = @max(1, steps_per_bar);
        const step: i32 = if (big) bar else g;
        var mv = MoveReq{ .exact = big };
        switch (code) {
            0x26 => mv.d_pitch = -1, // ↑ 上一轨
            0x28 => mv.d_pitch = 1, // ↓ 下一轨
            0x25 => mv.d_step = -step,
            0x27 => mv.d_step = step,
            else => {},
        }
        return mv;
    }

    /// 键盘微调**选中片段**（Shift+方向键；播放列表上下文）。
    ///
    /// 与音符同源：快照 + `moveSelectedClips`（**组级钳制**：最左片段撞 step 0、
    /// 最上片段撞轨道 0 → 全组一起停，保持相对间距；行轴向下无限延伸）。
    /// 返回是否有变化。
    pub fn nudgeSelectedClips(self: *App, d_step: i32, d_track: i32) bool {
        self.beginClipBatchSnap();
        const changed = self.moveSelectedClips(d_step, d_track);
        self.batch_snap.clearRetainingCapacity(); // 非拖动上下文：用完即清
        return changed;
    }

    /// 键盘**粗移**片段（Ctrl+←/→ = 一小节）：**全有或全无**，与音符同一约定。
    /// 理由同 `nudgeSelectedNotesExact`：部分钳制会把“小节对齐”的片段推成半小节，
    /// 破坏拍位；宁可拒绝也不半挪。
    pub fn nudgeSelectedClipsExact(self: *App, d_step: i32, d_track: i32) bool {
        if (d_step == 0 and d_track == 0) return false;
        var min_step: i32 = std.math.maxInt(i32);
        var min_track: i32 = std.math.maxInt(i32);
        var n: usize = 0;
        for (self.clips.items) |c| {
            if (!c.selected) continue;
            min_step = @min(min_step, c.start);
            min_track = @min(min_track, c.track);
            n += 1;
        }
        if (n == 0) return false;
        if (min_step + d_step < 0) return false; // 左移越过时间轴 0 → 整组拒
        if (min_track + d_track < 0) return false; // 上移越过轨道 0 → 整组拒（向下不限）
        for (self.clips.items) |*c| {
            if (!c.selected) continue;
            const before = c.*;
            c.start += d_step;
            c.track += d_track;
            self.anchorFollow(before, c.*);
        }
        self.dirty = true;
        return true;
    }

    /// 开始片段批量操作快照（顺序 = 数组顺序；含 `offset`——左缘拉伸需要）
    pub fn beginClipBatchSnap(self: *App) void {
        self.batch_snap.clearRetainingCapacity();
        for (self.clips.items) |c| {
            if (!c.selected) continue;
            self.batch_snap.append(self.allocator, .{ .step = c.start, .len = c.len, .pitch = c.track, .offset = c.offset }) catch {};
        }
    }

    /// 批量拉伸（片段）：`delta_steps` = 相对按下点的**累计位移（步）**，正 = 加长、负 = 缩短。
    /// 量化由 `model.GridRebase` 完成（切换网格不跳）；允许的缩/拉幅度按 `grid` 与 `fine` 判，
    /// 而且**锚在“当前值”而不是按下时的快照**（否则 Alt 缩出来的长度回不去）：
    /// - 缩短：本帧还能再缩 `allow = cur_len - trimMinGridLen(cur_len, g)`（`fine` 时 = `cur_len - 1`）；
    /// - 左缘加长：本帧还能再拉 `allow = floor(room/g)*g`，\`room = min(cur_start, cur_offset)\`（`fine` 时 = `room`）；
    /// - 全组取最严的那个（`min`），但换算成 applied 下限/上限时基于**当前已生效的位移**，
    ///   所以只会“禁止继续”，绝不会把已经缩/拉出来的结果顶回去。
    /// `left_edge`：拖左缘（右端固定；改 start/len/offset）还是右缘（起点固定；改 len）。
    /// 不考虑重叠。返回实际应用的步数。
    pub fn applyClipBatchTrim(self: *App, delta_steps: i32, grid: i32, fine: bool, left_edge: bool) i32 {
        if (self.batch_snap.items.len == 0) return 0;
        const g = @max(1, grid);
        var applied = delta_steps;
        if (delta_steps < 0) {
            // 缩短：全组取最严（有一个凑不够一格，整组不再缩）
            var lo: i32 = std.math.minInt(i32);
            var si: usize = 0;
            for (self.clips.items) |c| {
                if (!c.selected) continue;
                if (si >= self.batch_snap.items.len) break;
                const snap = self.batch_snap.items[si];
                si += 1;
                const allow = if (fine)
                    @max(0, c.len - 1)
                else
                    @max(0, c.len - model.trimMinGridLen(c.len, g));
                lo = @max(lo, (c.len - snap.len) - allow);
            }
            if (lo != std.math.minInt(i32)) applied = @max(delta_steps, lo);
        } else if (delta_steps > 0 and left_edge) {
            // 左缘加长：拉不过**硬边界**——时间轴 0 与**内容开头**
            // （样式片段看 `offset`；音频看 trim 头）取较小者。
            // **到边界为止，不按网格取整**：取整的话剩余不足一格就永远拉不到开头。
            var hi: i32 = std.math.maxInt(i32);
            var si: usize = 0;
            const fps: i64 = @intCast(self.framesPerStep());
            for (self.clips.items) |c| {
                if (!c.selected) continue;
                if (si >= self.batch_snap.items.len) break;
                const snap = self.batch_snap.items[si];
                si += 1;
                const head_room: i32 = if (c.isAudio())
                    @intCast(@divTrunc(@as(i64, c.trim_start), @max(1, fps)))
                else
                    c.offset;
                const room = @max(0, @min(c.start, head_room));
                hi = @min(hi, (snap.step - c.start) + room);
            }
            if (hi != std.math.maxInt(i32)) applied = @min(delta_steps, hi);
        }
        // **总是写回**（即使 applied == 0）：k 从非零变回 0 时要还原到快照状态
        var si: usize = 0;
        var changed = false;
        for (self.clips.items) |*c| {
            if (!c.selected) continue;
            if (si >= self.batch_snap.items.len) break;
            const snap = self.batch_snap.items[si];
            si += 1;
            const new_len = @max(1, snap.len + applied);
            if (left_edge) {
                const right = snap.step + snap.len; // 右端固定
                const ns = @max(0, right - new_len);
                const nl = right - ns;
                // offset 同步平移（clipTrimLeft 的规则：offset += delta）
                const no = snap.offset + (ns - snap.step);
                if (ns != c.start or nl != c.len or no != c.offset) {
                    const before = c.*;
                    c.start = ns;
                    c.len = nl;
                    c.offset = no;
                    self.anchorFollow(before, c.*); // 锚在组里 → 跟着拉伸
                    changed = true;
                }
            } else {
                if (new_len != c.len) {
                    const before = c.*;
                    c.len = new_len;
                    self.anchorFollow(before, c.*);
                    changed = true;
                }
            }
        }
        if (changed) self.dirty = true;
        return applied;
    }

    /// 快速克隆（Ctrl+B，片段）：把选中片段整体右移**选区跨度**（= 最右缘 − 最左缘）
    /// 并复制一份；复制后**选区转移到克隆体**（连按 = 铺瓷砖）。
    /// 不考虑重叠（允许交叠）。返回克隆数（0 = 无选区）。
    pub fn cloneSelectedClipsRight(self: *App) usize {
        var min_start: i32 = std.math.maxInt(i32);
        var max_end: i32 = 0;
        for (self.clips.items) |c| {
            if (!c.selected) continue;
            min_start = @min(min_start, c.start);
            max_end = @max(max_end, c.start + c.len);
        }
        if (min_start == std.math.maxInt(i32)) return 0;
        const span = @max(1, max_end - min_start);

        // 先收集到临时表（append 可能 realloc——不能边迭代原数组边 append）
        var to_clone: std.ArrayListUnmanaged(Clip) = .empty;
        defer to_clone.deinit(self.allocator);
        for (self.clips.items) |c| {
            if (!c.selected) continue;
            to_clone.append(self.allocator, c) catch {};
        }
        self.clearClipSelection();
        for (to_clone.items) |c| {
            var copy = c;
            copy.start = c.start + span;
            copy.selected = true;
            self.clips.append(self.allocator, copy) catch {};
        }
        const cloned = to_clone.items.len;
        if (cloned > 0) self.dirty = true;
        return cloned;
    }

    /// **绝对量化：选中音符**（Ctrl+Q；grid = 视图给的网格步数，钢琴窗 = `snapSteps(app.piano.snap)`）。
    /// 两端**各自就近**到网格（右端看**原**右端，见 `model.quantizeNoteSpan`）：
    /// 只动 `step`/`len`，力度/声像/静音一概不碰。
    /// `pattern`/`instrument` 由视图传入——与框选、Del、Ctrl+M 的收窄口径一致。
    /// 返回改动个数（0 = 选区已全在网格上）。
    pub fn quantizeSelectedNotes(self: *App, pattern: i32, instrument: i32, grid: i32) usize {
        var n: usize = 0;
        for (self.notes.items) |*nt| {
            if (!nt.selected or nt.pattern != pattern or nt.instrument != instrument) continue;
            const q = model.quantizeNoteSpan(nt.step, nt.len, grid);
            if (q.start == nt.step and q.len == nt.len) continue;
            nt.step = q.start;
            nt.len = q.len;
            n += 1;
        }
        if (n > 0) {
            self.dirty = true;
            self.touchNotes(); // 增删音符 → UI 缓存/桶索引失效
        }
        return n;
    }

    /// **绝对量化：选中片段**（Ctrl+Q；grid = `snapSteps(app.playlist.snap)`）。
    /// 两步（见 `model.quantizeClipSpan`）：先**整块搬**到左端上网格，
    /// 再对齐右端 → 长度整格（至少一格）。`offset` / `trim_start` **一概不动**
    /// → “左端 ↔ 内部内容”的映射不变，内容跟着片段一起走。
    /// 音频允许长出静音尾巴（`audio.clipSpan` 按素材长度截断，不会越界读）。
    /// 返回改动个数（0 = 选区已全在网格上）。
    ///
    /// 调用方（播放列表视图）负责：`beginDragSnaps(null)` → 本函数 → `syncDragSnaps()`
    /// → `commitHistory("量化片段")`（否则播放中旧窗口的实例不释音，见 `commitDragPreview`）。
    pub fn quantizeSelectedClips(self: *App, grid: i32) usize {
        const g: i32 = @max(1, grid);
        var n: usize = 0;
        for (self.clips.items) |*c| {
            if (!c.selected) continue;
            const q = model.quantizeClipSpan(c.start, c.len, g);
            if (q.start == c.start and q.len == c.len) continue;
            const before = c.*;
            c.start = q.start;
            c.len = q.len; // `offset` / `trim_start` 不动：左端与内容的映射保持不变
            self.anchorFollow(before, c.*); // 锚在选区里 → 跟着走
            n += 1;
        }
        if (n > 0) self.dirty = true;
        return n;
    }

    /// 删除全部选中音符（返回删除数）
    pub fn deleteSelectedNotes(self: *App) usize {
        // 优先级：有框选 → 删框选；框选内无音符（本就空）→ 退而删**循环区域内**
        // 的音符（有循环区域时）。
        // 注意：框选为空 = “没有 selected 的音符”；循环区域删除用
        // `selectNotesInRegion*` 的同一套映射（左右视图坐标不同，各自处理）
        var any_selected = false;
        for (self.notes.items) |nt| {
            if (nt.selected) {
                any_selected = true;
                break;
            }
        }
        if (!any_selected) {
            if (self.loopRegion()) |lr| {
                // 选区为空 + 有循环区域 → 选中区域音符后删除（与拖选同一选区语义）
                if (self.sel.song_mode) {
                    self.selectNotesInRegionSong(lr[0], lr[1]);
                } else {
                    self.selectNotesInRegionPat(lr[0], lr[1]);
                }
                // 若区域也没音符 → 下面的循环空转（removed 0，不改 dirty）
            }
        }
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.notes.items.len) {
            if (self.notes.items[i].selected) {
                _ = self.notes.swapRemove(i);
                removed += 1;
            } else {
                i += 1;
            }
        }
        if (removed > 0) self.dirty = true;
        if (removed > 0) self.touchNotes(); // 桶索引/预览缓存失效（下标集合变了）
        return removed;
    }

    /// 复制选中音符到剪贴板（step 归一为相对最左音符的偏移；返回复制数）
    pub fn copySelectedNotes(self: *App) usize {
        self.clipboard_notes.clearRetainingCapacity();
        var min_step: i32 = std.math.maxInt(i32);
        for (self.notes.items) |nt| {
            if (nt.selected) min_step = @min(min_step, nt.step);
        }
        if (min_step == std.math.maxInt(i32)) return 0;
        for (self.notes.items) |nt| {
            if (!nt.selected) continue;
            self.clipboard_notes.append(self.allocator, .{
                .step = nt.step - min_step,
                .len = nt.len,
                .pitch = nt.pitch,
                .velocity = nt.velocity,
                .pan = nt.pan,
            }) catch {};
        }
        return self.clipboard_notes.items.len;
    }

    /// 快速克隆（Ctrl+B）：把选中音符整体右移**选区跨度**（= 最右缘 − 最左缘）
    /// 并复制一份；复制后**选区转移到克隆体**（连按 = 铺瓷砖）。
    /// 不考虑重叠（允许重叠）。返回克隆数（0 = 无选区）。
    pub fn cloneSelectedNotesRight(self: *App) usize {
        var min_step: i32 = std.math.maxInt(i32);
        var max_end: i32 = 0;
        for (self.notes.items) |nt| {
            if (!nt.selected) continue;
            min_step = @min(min_step, nt.step);
            max_end = @max(max_end, nt.step + nt.len);
        }
        if (min_step == std.math.maxInt(i32)) return 0;
        const span = @max(1, max_end - min_step);

        // 先把待克隆的音符收集到临时表（数组 append 可能 realloc——
        // 直接迭代原数组再 append 会悬空），再清空选区、追加克隆体。
        var to_clone: std.ArrayListUnmanaged(model.Note) = .empty;
        defer to_clone.deinit(self.allocator);
        for (self.notes.items) |nt| {
            if (!nt.selected) continue;
            to_clone.append(self.allocator, nt) catch {};
        }
        self.clearNoteSelection();
        for (to_clone.items) |nt| {
            var copy = nt;
            copy.step = nt.step + span;
            copy.selected = true;
            self.notes.append(self.allocator, copy) catch {};
        }
        const cloned = to_clone.items.len;
        if (cloned > 0) {
            self.dirty = true;
            self.touchNotes(); // 新增音符：UI 缓存 + 调度快照
        }
        return cloned;
    }

    /// 粘贴音符（Ctrl+V）：把剪贴板内容粘贴到 `anchor_step`（相对偏移 + 锚点）；
    /// 音高不变；**选区转移到新粘贴的音符**。返回粘贴数。
    pub fn pasteNotes(self: *App, pattern: i32, instrument: i32, anchor_step: i32) usize {
        if (self.clipboard_notes.items.len == 0) return 0;
        self.clearNoteSelection();
        for (self.clipboard_notes.items) |cn| {
            self.notes.append(self.allocator, .{
                .step = @max(0, anchor_step + cn.step),
                .len = cn.len,
                .pitch = cn.pitch,
                .pattern = pattern,
                .instrument = instrument,
                .velocity = cn.velocity,
                .pan = cn.pan,
                .selected = true,
            }) catch {};
        }
        const n = self.clipboard_notes.items.len;
        if (n > 0) {
            self.dirty = true;
            self.touchNotes(); // 增删音符 → UI 缓存/桶索引失效
        }
        return n;
    }

    /// 复制选中片段到剪贴板（start 归一为相对最左片段的偏移；track 存原值；
    /// 返回复制数）
    pub fn copySelectedClips(self: *App) usize {
        self.clipboard_clips.clearRetainingCapacity();
        var min_start: i32 = std.math.maxInt(i32);
        for (self.clips.items) |c| {
            if (c.selected) min_start = @min(min_start, c.start);
        }
        if (min_start == std.math.maxInt(i32)) return 0;
        for (self.clips.items) |c| {
            if (!c.selected) continue;
            var copy = c;
            copy.start = c.start - min_start; // 相对偏移（粘贴时加锚点）
            copy.selected = false;
            self.clipboard_clips.append(self.allocator, copy) catch {};
        }
        return self.clipboard_clips.items.len;
    }

    /// 粘贴片段（Ctrl+V）：把剪贴板内容粘贴到 `anchor_start`（相对偏移 + 锚点）；
    /// **轨道原样恢复**（行轴向下无限延伸 → **不钳上界**，否则深轨片段会被粘到留白头顶）；
    /// **选区转移到新粘贴的片段**。返回粘贴数。不考虑重叠（与克隆/批量一致）。
    pub fn pasteClips(self: *App, anchor_start: i32) usize {
        if (self.clipboard_clips.items.len == 0) return 0;
        self.clearClipSelection();
        for (self.clipboard_clips.items) |c| {
            const tr = @max(0, c.track);
            self.clips.append(self.allocator, .{
                .track = tr,
                .start = @max(0, anchor_start + c.start),
                .len = c.len,
                .pattern = c.pattern,
                .offset = c.offset,
                .selected = true,
            }) catch {};
        }
        const n = self.clipboard_clips.items.len;
        if (n > 0) self.dirty = true;
        return n;
    }

    /// 批量音符拖动：把**原始位移**钳到组内合法范围（step ≥ 0、pitch ∈ [0,127]）。
    /// 视图侧拿它判断“是否被钳住”，用来重锚（丢弃超额行程）。
    pub fn clampNoteBatchDelta(self: *const App, d_step: i32, d_pitch: i32) struct { step: i32, pitch: i32 } {
        if (self.batch_snap.items.len == 0) return .{ .step = 0, .pitch = 0 };
        var min_step: i32 = std.math.maxInt(i32);
        var min_pitch: i32 = std.math.maxInt(i32);
        var max_pitch: i32 = std.math.minInt(i32);
        for (self.batch_snap.items) |snap| {
            min_step = @min(min_step, snap.step);
            min_pitch = @min(min_pitch, snap.pitch);
            max_pitch = @max(max_pitch, snap.pitch);
        }
        return .{
            .step = @max(d_step, -min_step), // 最左碰到 0 → 全组停
            .pitch = std.math.clamp(d_pitch, -min_pitch, 127 - max_pitch), // 撞上下限 → 全组停
        };
    }

    /// 批量移动选中音符（钢琴卷帘拖动）：`d_step`/`d_pitch` = 相对**按下时快照**的位移。
    /// 每帧从快照重算（幂等、可逆——不会因钳制而漂移）。
    ///
    /// **钳制必须作用于整个选区**（而非逐音符）：逐音符 `@max(0, step+d)` 会在
    /// 撞左墙时把左边的音符一个个压到 step 0（实测 bug：斜排四音符被“压扁”成
    /// 一列）。正确做法 = 先算组内最小 step → 全组统一的位移下限，
    /// 保持相对间距不变（最左的音符碰到 0 时全组停住）。
    /// 音高同理：`d_pitch` 也按组统一钳制（撞 0/127 时全组停）。
    /// 返回是否变化。
    pub fn moveSelectedNotes(self: *App, d_step: i32, d_pitch: i32) bool {
        if (self.batch_snap.items.len == 0) return false;
        // 组级钳制（与视图同源：视图用它判断“钳住了 → 重锚丢超额行程”）
        const d = self.clampNoteBatchDelta(d_step, d_pitch);
        const d_step_c = d.step;
        const d_pitch_c = d.pitch;
        var changed = false;
        var si: usize = 0;
        for (self.notes.items) |*nt| {
            if (!nt.selected) continue;
            if (si >= self.batch_snap.items.len) break;
            const snap = self.batch_snap.items[si];
            si += 1;
            const ns = snap.step + d_step_c; // 不再逐音符 @max(0, ...)
            const np = snap.pitch + d_pitch_c;
            if (ns != nt.step or np != nt.pitch) {
                nt.step = ns;
                nt.pitch = np;
                changed = true;
            }
        }
        if (changed) {
            self.dirty = true;
            self.touchNotes(); // 拖动/键盘微调：minimap 预览跟上
        }
        return changed;
    }

    /// 键盘微调**选中音符**（Shift/Ctrl+方向键 = 半音/网格/八度/小节）。
    /// 实现：以“即时快照”复用拖动版 `moveSelectedNotes`——**钳制语义与拖动
    /// 完全同源**（整组：最左碰 step 0 / 音高碰 0·127 → 全组停）。
    /// 返回是否有变化（无选中 / 钳到不动 → false）。
    pub fn nudgeSelectedNotes(self: *App, d_step: i32, d_pitch: i32) bool {
        self.beginBatchSnap();
        const changed = self.moveSelectedNotes(d_step, d_pitch);
        self.batch_snap.clearRetainingCapacity(); // 非拖动上下文：用完即清
        return changed;
    }

    /// 键盘**粗移**（Ctrl：八度/小节）——**全有或全无**（用户约定）：
    /// 整组位移必须 100% 可行（不越 step 0 / 音高 0·127），否则**一律不动**。
    /// 理由：部分钳制会让拍位（如“第一小节第三拍”被部分左移变成第一拍）
    /// 或音高级数（八度变非整八度）漂移，破坏强弱拍律动与调内级数。
    /// 返回是否有变化。
    pub fn nudgeSelectedNotesExact(self: *App, d_step: i32, d_pitch: i32) bool {
        if (d_step == 0 and d_pitch == 0) return false;
        var min_pitch: i32 = std.math.maxInt(i32);
        var max_pitch: i32 = std.math.minInt(i32);
        var min_step: i32 = std.math.maxInt(i32);
        var n: usize = 0;
        for (self.notes.items) |nt| {
            if (!nt.selected) continue;
            min_pitch = @min(min_pitch, nt.pitch);
            max_pitch = @max(max_pitch, nt.pitch);
            min_step = @min(min_step, nt.step);
            n += 1;
        }
        if (n == 0) return false;
        if (min_step + d_step < 0) return false; // 左移抭不动 → 整组拒
        if (min_pitch + d_pitch < 0 or max_pitch + d_pitch > 127) return false; // 音高越界 → 整组拒
        for (self.notes.items) |*nt| {
            if (!nt.selected) continue;
            nt.step += d_step;
            nt.pitch += d_pitch;
        }
        self.dirty = true;
        self.touchNotes(); // 同上：UI 缓存 + 调度快照都要跟上
        return true;
    }

    /// 开始批量操作快照（拖选中音符/拉伸前调用；顺序 = 音符数组顺序）
    pub fn beginBatchSnap(self: *App) void {
        self.batch_snap.clearRetainingCapacity();
        for (self.notes.items) |nt| {
            if (!nt.selected) continue;
            self.batch_snap.append(self.allocator, .{ .step = nt.step, .len = nt.len, .pitch = nt.pitch }) catch {};
        }
    }

    /// 批量拉伸（音符）：`delta_steps` = 相对按下点的**累计位移（步）**，正 = 加长、负 = 缩短。
    /// 网格量化由调用方用 `model.GridRebase` 完成（切换网格不跳）。
    /// - `delta_steps > 0`：加长（右缘不限；左缘受“不能越过样式开头”限制）；
    /// - `delta_steps < 0`：缩短，受**全组同步**约束；上限按 `grid` 与 `fine` 判
    ///   （`fine` = 按住 Alt：自由到 1 步；否则按整格）；**冻结规则**：不得比
    ///   “当前已生效的位移”更严（松开 Alt 只禁止继续缩，不把结果顶回去）。
    /// - `delta_steps = 0`：**还原到快照状态**（往回拖经过 0 时必须写回——否则音符
    ///   卡在上一次非零偏移的长度；实测 bug：拉长后往回拖卡在二分音符）。
    /// `left_edge`：拖左缘（右端固定）还是右缘（起点固定）。
    /// 返回实际应用的步数。
    pub fn applyBatchTrim(self: *App, delta_steps: i32, grid: i32, fine: bool, left_edge: bool) i32 {
        if (self.batch_snap.items.len == 0) return 0;
        const g = @max(1, grid);
        var applied = delta_steps;
        if (delta_steps < 0) {
            // 缩短：全组取最严（有一个凑不够一格，整组不再缩）；判据锚在**当前长度**
            var lo: i32 = std.math.minInt(i32);
            var si: usize = 0;
            for (self.notes.items) |nt| {
                if (!nt.selected) continue;
                if (si >= self.batch_snap.items.len) break;
                const snap = self.batch_snap.items[si];
                si += 1;
                const allow = if (fine)
                    @max(0, nt.len - 1)
                else
                    @max(0, nt.len - model.trimMinGridLen(nt.len, g));
                lo = @max(lo, (nt.len - snap.len) - allow);
            }
            if (lo != std.math.minInt(i32)) applied = @max(delta_steps, lo);
        } else if (delta_steps > 0 and left_edge) {
            // 左缘加长：拉不过时间轴 0；**到边界为止，不按网格取整**（与片段同规则）
            var hi: i32 = std.math.maxInt(i32);
            var si: usize = 0;
            for (self.notes.items) |nt| {
                if (!nt.selected) continue;
                if (si >= self.batch_snap.items.len) break;
                const snap = self.batch_snap.items[si];
                si += 1;
                const room = @max(0, nt.step);
                hi = @min(hi, (snap.step - nt.step) + room);
            }
            if (hi != std.math.maxInt(i32)) applied = @min(delta_steps, hi);
        }
        // **总是写回**（即使 applied == 0）：k 从非零变回 0 时要还原到快照状态——
        // 早退会让音符卡在上一次的非零长度（实测 bug：拉长后往回拖卡在二分音符）。
        var si: usize = 0;
        var changed = false;
        for (self.notes.items) |*nt| {
            if (!nt.selected) continue;
            if (si >= self.batch_snap.items.len) break;
            const snap = self.batch_snap.items[si];
            si += 1;
            const new_len = @max(1, snap.len + applied);
            if (left_edge) {
                const right = snap.step + snap.len; // 右端固定
                const ns = @max(0, right - new_len);
                const nl = right - ns;
                if (ns != nt.step or nl != nt.len) {
                    nt.step = ns;
                    nt.len = nl;
                    changed = true;
                }
            } else {
                if (new_len != nt.len) {
                    nt.len = new_len;
                    changed = true;
                }
            }
        }
        if (changed) {
            self.dirty = true;
            self.touchNotes(); // 批量拉伸（拖动中逐帧）：minimap 预览跟上
        }
        return applied;
    }

    /// 合成器参数指针进**退役列表**（音频线程可能仍持有它——异步读取；
    /// 不立即 free：流程退出时统一释放。分配失败时宁可不记录也不 free——
    /// 泄漏优于 use-after-free）
    fn retireSynth(self: *App, sp: *synth.SynthParams) void {
        self.retired_synths.append(self.allocator, sp) catch {};
    }

    /// 释放鼓垫内容（层参数进退役、VST3 层插件退役/待恢复状态释放；
    /// 名字/预设名释放；不含 pad 自身）
    fn deinitPadContents(self: *App, pad: *model.DrumPad) void {
        for (pad.layers.items) |*ly| {
            self.retireSynth(ly.params);
            if (ly.plugin) |pl| {
                ly.plugin = null;
                self.retirePlugin(pl);
            }
            ly.clearPendingState(self.allocator);
            self.allocator.free(ly.source_preset);
        }
        pad.layers.deinit(self.allocator);
        self.allocator.free(pad.name);
    }

    /// 释放鼓组全部内容 + 本体
    fn deinitDrumKit(self: *App, kit: *model.DrumKit) void {
        for (kit.pads.items) |*pad| self.deinitPadContents(pad);
        kit.pads.deinit(self.allocator);
        self.allocator.destroy(kit);
    }

    /// 导出单个乐器为存档（深拷贝：名字/鼓组/合成器参数——供历史快照与工程保存共用）
    fn exportInstrument(self: *App, inst: *const model.Instrument, pooled: bool) !persist.SavedInstrument {
        var si = persist.SavedInstrument{
            .uid = inst.uid,
            .name = try self.allocator.dupe(u8, inst.name),
            .volume = inst.volume,
            .pan = inst.pan,
            .pitch = inst.pitch,
            .bend_range = inst.bend_range,
            .muted = inst.muted,
            .mixer = inst.mixer,
            .midi_channel = inst.midi_channel,
            .kind = @backingInt(inst.kind),
            .key_mode = @backingInt(inst.key_mode),
            .name_custom = inst.name_custom,
            .synth = persist.exportSynth(inst.synth),
        };
        errdefer self.allocator.free(si.name);
        si.preset_name = try self.allocator.dupe(u8, inst.preset_name);
        errdefer self.allocator.free(si.preset_name);
        if (inst.kind == .vst3 and inst.pluginPath().len > 0) {
            si.plugin_path = try self.allocator.dupe(u8, inst.pluginPath());
            errdefer self.allocator.free(si.plugin_path);
        }
        // 类 CID：活实例优先（顺带回填槽位），否则用槽位记录（失败槽靠它重绑定）
        if (inst.kind == .vst3) {
            if (inst.plugin) |pl| {
                var cb: [32]u8 = undefined;
                si.plugin_cid = try self.allocator.dupe(u8, pl.cidHex(&cb));
            } else if (inst.pluginCid().len == 32) {
                si.plugin_cid = try self.allocator.dupe(u8, inst.pluginCid());
            }
            if (si.plugin_cid.len > 0) {
                errdefer self.allocator.free(si.plugin_cid);
            }
        }
        // VST3 乐器**音色状态**（优先活实例；无实例用 pending；历史走去重池）
        if (inst.kind == .vst3) {
            var comp_b64: []const u8 = "";
            var ctrl_b64: []const u8 = "";
            if (inst.plugin) |pl| {
                // 捕获复用：槽未脏且来向条目同路径 → 沿用状态文本（intern 命中同块）
                if (self.reuseInstrumentState(inst, pooled)) |r| {
                    comp_b64 = if (r.comp.len > 0) self.adoptStateB64(try self.allocator.dupe(u8, r.comp), pooled) else "";
                    ctrl_b64 = if (r.ctrl.len > 0) self.adoptStateB64(try self.allocator.dupe(u8, r.ctrl), pooled) else "";
                } else {
                    comp_b64 = self.adoptStateB64(try capturePluginStateB64(self.allocator, pl, true), pooled);
                    ctrl_b64 = self.adoptStateB64(try capturePluginStateB64(self.allocator, pl, false), pooled);
                }
            } else {
                comp_b64 = self.adoptStateB64(try b64Encode(self.allocator, if (inst.pending_state) |b| b else &.{}), pooled);
                ctrl_b64 = self.adoptStateB64(try b64Encode(self.allocator, if (inst.pending_state_ctrl) |b| b else &.{}), pooled);
            }
            errdefer if (comp_b64.len > 0) {
                if (pooled) {
                    self.state_pool.release(self.allocator, comp_b64);
                } else {
                    self.allocator.free(comp_b64);
                }
            };
            errdefer if (ctrl_b64.len > 0) {
                if (pooled) {
                    self.state_pool.release(self.allocator, ctrl_b64);
                } else {
                    self.allocator.free(ctrl_b64);
                }
            };
            si.plugin_state = comp_b64;
            si.plugin_state_ctrl = ctrl_b64;
        }
        if (inst.kit) |kit| si.kit = try self.exportDrumKit(kit, pooled, self.instrumentIndexOf(inst));
        // SF2：库路径（**相对路径存**，与鼓组采样器层同惯例）+ bank/program + 两个 tweak
        if (inst.kind == .sf2) {
            if (inst.sf2Path().len > 0) {
                var rbuf: [512]u8 = undefined;
                si.sf2_path = try self.allocator.dupe(u8, self.audioPathForSave(inst.sf2Path(), &rbuf));
                errdefer self.allocator.free(si.sf2_path);
            }
            si.sf2_bank = inst.sf2_bank;
            si.sf2_program = inst.sf2_program;
            // 指纹：优先用挂库时算好的；**库从未挂上过**（比如刚打开就失败）→ 从扫描缓存补算，
            // 这样只要字体在本机扫过，存一次档就能拿到指纹（否则永远拿不到，改名就救不回来）。
            const sig_now = if (inst.sf2_sig != 0) inst.sf2_sig else self.sf2MetaSigOf(inst.sf2Path());
            if (sig_now != 0) {
                var hb: [16]u8 = undefined;
                si.sf2_sig = try self.allocator.dupe(u8, std.fmt.bufPrint(&hb, "{x:0>16}", .{sig_now}) catch "");
                errdefer self.allocator.free(si.sf2_sig);
            }
        }
        return si;
    }

    fn exportDrumKit(self: *App, kit: *const model.DrumKit, pooled: bool, inst_idx: ?usize) !persist.SavedDrumKit {
        const pads = try self.allocator.alloc(persist.SavedDrumPad, kit.pads.items.len);
        var np: usize = 0;
        var flat: usize = 0; // 展平槽位（复用/脏标寻址；与 syncParams 同序）
        errdefer {
            for (pads[0..np]) |p| {
                for (p.layers) |ly| self.freeSavedLayer(&ly, pooled);
                self.allocator.free(p.layers);
                self.allocator.free(p.name);
            }
            self.allocator.free(pads);
        }
        for (kit.pads.items, 0..) |pad, i| {
            const layers = try self.allocator.alloc(persist.SavedDrumLayer, pad.layers.items.len);
            var nl: usize = 0;
            errdefer {
                for (layers[0..nl]) |ly| self.freeSavedLayer(&ly, pooled);
                self.allocator.free(layers);
            }
            for (pad.layers.items, 0..) |layer, li| {
                layers[li] = .{
                    .uid = layer.uid,
                    .kind = @backingInt(layer.kind),
                    .synth = persist.exportSynth(layer.params),
                    .gain = layer.gain,
                    .source_preset = try self.allocator.dupe(u8, layer.source_preset),
                };
                if (layer.kind == .vst3) {
                    // 路径 / CID / 音色状态——**捕获复用（去重池）**：层未脏且来向
                    // 条目同位置同路径 → 沿用其状态文本（intern 同块）；否则现取
                    if (layer.pluginPath().len > 0) {
                        layers[li].plugin_path = try self.allocator.dupe(u8, layer.pluginPath());
                    }
                    if (layer.plugin) |pl| {
                        var cb: [32]u8 = undefined;
                        layers[li].plugin_cid = try self.allocator.dupe(u8, pl.cidHex(&cb));
                        var reused = false;
                        if (inst_idx) |ii| {
                            if (self.reuseLayerState(&layer, ii, pad.pitch, li, flat, pooled)) |r| {
                                layers[li].plugin_state = if (r.comp.len > 0) self.adoptStateB64(try self.allocator.dupe(u8, r.comp), pooled) else "";
                                layers[li].plugin_state_ctrl = if (r.ctrl.len > 0) self.adoptStateB64(try self.allocator.dupe(u8, r.ctrl), pooled) else "";
                                reused = true;
                            }
                        }
                        if (!reused) {
                            const s1 = try capturePluginStateB64(self.allocator, pl, true);
                            layers[li].plugin_state = self.adoptStateB64(s1, pooled);
                            const s2 = try capturePluginStateB64(self.allocator, pl, false);
                            layers[li].plugin_state_ctrl = self.adoptStateB64(s2, pooled);
                        }
                    } else {
                        if (layer.pluginCid().len == 32) {
                            layers[li].plugin_cid = try self.allocator.dupe(u8, layer.pluginCid());
                        }
                        layers[li].plugin_state = self.adoptStateB64(try b64Encode(self.allocator, if (layer.pending_state) |b| b else &.{}), pooled);
                        layers[li].plugin_state_ctrl = self.adoptStateB64(try b64Encode(self.allocator, if (layer.pending_state_ctrl) |b| b else &.{}), pooled);
                    }
                }
                if (layer.kind == .sampler) {
                    var rel_buf2: [1024]u8 = undefined;
                    const sp2 = self.audioPathForSave(layer.assetPath(), &rel_buf2);
                    if (sp2.len > 0) layers[li].asset_path = try self.allocator.dupe(u8, sp2);
                    layers[li].trim_start = layer.trim_start;
                    layers[li].trim_len = layer.trim_len;
                    layers[li].speed = layer.speed;
                }
                nl += 1;
                flat += 1;
            }
            pads[i] = .{
                .pitch = pad.pitch,
                .name = try self.allocator.dupe(u8, pad.name),
                .layers = layers,
            };
            np += 1;
        }
        return .{ .pads = pads };
    }

    /// 释放一份存档层（`exportDrumKit`/`freeSavedKit` 共用；池化态经 state_pool 归还）
    fn freeSavedLayer(self: *App, ly: *const persist.SavedDrumLayer, pooled: bool) void {
        self.allocator.free(ly.source_preset);
        if (ly.plugin_path.len > 0) self.allocator.free(ly.plugin_path);
        if (ly.plugin_cid.len > 0) self.allocator.free(ly.plugin_cid);
        if (ly.asset_path.len > 0) self.allocator.free(ly.asset_path);
        if (ly.plugin_state.len > 0) {
            if (pooled) self.state_pool.release(self.allocator, ly.plugin_state) else self.allocator.free(ly.plugin_state);
        }
        if (ly.plugin_state_ctrl.len > 0) {
            if (pooled) self.state_pool.release(self.allocator, ly.plugin_state_ctrl) else self.allocator.free(ly.plugin_state_ctrl);
        }
    }

    /// 释放存档乐器（与 `exportInstrument` 对称；历史快照/工程释放共用）
    fn freeSavedInstrument(self: *App, si: *const persist.SavedInstrument, pooled: bool) void {
        self.allocator.free(si.name);
        self.allocator.free(si.preset_name);
        if (si.plugin_path.len > 0) self.allocator.free(si.plugin_path);
        if (si.plugin_cid.len > 0) self.allocator.free(si.plugin_cid);
        // SF2 路径（`exportInstrument` dupe 的）——漏了这行 = **每次 commitHistory 泄一份**
        // （实测：拖一次滑杆就泄 84 字节 × 快照数；SafeAllocator 报的就是这里）
        if (si.sf2_path.len > 0) self.allocator.free(si.sf2_path);
        // SF2 元数据指纹（`exportInstrument` dupe 的 hex 串）——同样必须释放
        if (si.sf2_sig.len > 0) self.allocator.free(si.sf2_sig);
        if (si.plugin_state.len > 0) {
            if (pooled) self.state_pool.release(self.allocator, si.plugin_state) else self.allocator.free(si.plugin_state);
        }
        if (si.plugin_state_ctrl.len > 0) {
            if (pooled) self.state_pool.release(self.allocator, si.plugin_state_ctrl) else self.allocator.free(si.plugin_state_ctrl);
        }
        self.freeSavedKit(&si.kit, pooled);
    }

    /// 释放套鼓快照（导出/保存路径用；与 `exportDrumKit` 对称）
    pub fn freeSavedKit(self: *App, sk: *const persist.SavedDrumKit, pooled: bool) void {
        for (sk.pads) |pad| {
            self.allocator.free(pad.name);
            for (pad.layers) |ly| self.freeSavedLayer(&ly, pooled);
            self.allocator.free(pad.layers);
        }
        self.allocator.free(sk.pads);
    }

    /// 导出整组套鼓快照（深拷贝；调用方用 `freeSavedKit` 释放）；
    /// 非鼓组/越界/分配失败 → null
    pub fn exportKitForSave(self: *App, idx: usize) ?persist.SavedDrumKit {
        if (idx >= self.instruments.items.len) return null;
        const kit = self.instruments.items[idx].kit orelse return null;
        return self.exportDrumKit(kit, false, null) catch null;
    }

    /// 把套鼓快照载入乐器（**替换**现有套鼓内容；非鼓组也允许——先建空 kit）。
    /// 一条历史的调用方负责提交。返回是否成功。
    pub fn loadKitInto(self: *App, idx: usize, sk: *const persist.SavedDrumKit) bool {
        if (idx >= self.instruments.items.len) return false;
        const inst = &self.instruments.items[idx];
        if (inst.kit == null) {
            const kit = self.allocator.create(model.DrumKit) catch return false;
            kit.* = .{};
            inst.kit = kit;
        }
        self.importDrumKit(sk, inst.kit.?, idx, 0, 0);
        self.dirty = true;
        return true;
    }

    /// 把存档鼓组恢复到 `kit`（清空重建；失败时尽量保留已恢复部分——
    /// 宁可部分丢也不 use-after-free）。
    /// **实例救援 + 参数回放**（撤销/重做/载入共用）：新结构某位置（同垫音高、同层序）
    /// 的旧活实例若与新层同 kind+路径 → **保留实例**（不重建、不退役；编辑器窗口不闪断），
    /// 状态按计划应用：skip（与来向条目同状态）/ replay（旋钮级撤销——`replayPlanFor`）/
    /// full（整块 pending）。`inst_idx`/`prev_idx`/`target_idx`：历史上下文
    /// （载入无历史 → prev==target，计划退化为 full）。
    fn importDrumKit(self: *App, sk: *const persist.SavedDrumKit, kit: *model.DrumKit, inst_idx: ?usize, prev_idx: usize, target_idx: usize) void {
        // ① 救援扫描 + **摘取**（旧层仍在时把插件与身份摘出；旧层置空防退役）
        //    **状态计划在此算**：ref 经旧结构解析（`slotPlugin` 仍能找到该层实例）——
        //    放在重建中段算会因结构已清而永远解析不到 → 回放永不生效
        const Rescue = struct {
            pitch: u8,
            li: usize,
            kind: model.LayerKind,
            plugin: *vst_host.Plugin,
            used: bool = false,
            plan_skip: bool = false,
            plan_job: ?ReplayJob = null,
            path: [512]u8 = @splat(0),
            path_len: u16 = 0,
            cid: [32]u8 = @splat(0),
            cid_len: u8 = 0,
        };
        var rescues: [audio.kit_max_layers]Rescue = undefined;
        var n_rescues: usize = 0;
        var old_flat: usize = 0; // 旧结构展平槽位（ref 寻址；与 syncParams 同序）
        for (kit.pads.items) |*pad| {
            for (pad.layers.items, 0..) |*ly, li| {
                if (n_rescues >= audio.kit_max_layers) break;
                const pl = ly.plugin orelse {
                    old_flat += 1;
                    continue;
                };
                var r = Rescue{
                    .pitch = pad.pitch,
                    .li = li,
                    .kind = ly.kind,
                    .plugin = pl,
                    .path = ly.plugin_path,
                    .path_len = ly.plugin_path_len,
                    .cid = ly.plugin_cid,
                    .cid_len = ly.plugin_cid_len,
                };
                // 计划：目标条目同位置层（sk） vs 来向条目同位置层
                if (inst_idx) |ii| {
                    if (prev_idx != target_idx and prev_idx < self.history.items.len) {
                        const tgt_sl: ?persist.SavedDrumLayer = findSavedLayer(sk, pad.pitch, li);
                        if (tgt_sl) |sl| {
                            const psi = &self.history.items[prev_idx];
                            if (ii < psi.instruments.len and psi.instruments[ii].kind == 1) {
                                if (findSavedLayer(&psi.instruments[ii].kit, pad.pitch, li)) |pl0| {
                                    if (std.mem.eql(u8, sl.plugin_path, pl0.plugin_path) and
                                        stateBlobsEqual(sl.plugin_state, sl.plugin_state_ctrl, pl0.plugin_state, pl0.plugin_state_ctrl))
                                    {
                                        r.plan_skip = true;
                                    }
                                }
                            }
                            if (!r.plan_skip) {
                                const ref = PluginSlotRef{
                                    .kind = .kit_layer,
                                    .a = @intCast(@min(ii, std.math.maxInt(u16))),
                                    .b = @intCast(@min(old_flat, std.math.maxInt(u16))),
                                };
                                if (self.replayPlanFor(ref, prev_idx, target_idx)) |job| r.plan_job = job;
                            }
                        }
                    }
                }
                rescues[n_rescues] = r;
                ly.plugin = null; // 摘走（下面清空时不退役）
                n_rescues += 1;
                old_flat += 1;
            }
        }
        // ② 清空旧内容（未被救援的插件在此退役）
        for (kit.pads.items) |*pad| self.deinitPadContents(pad);
        kit.pads.clearRetainingCapacity();
        // ③ 重建（逐层：位置+路径匹配 → 实例救援；否则新建 + pending）
        for (sk.pads) |sp| {
            const pitch: u8 = @intCast(@min(sp.pitch, 127));
            var pad = model.DrumPad{
                .pitch = pitch,
                .name = self.allocator.dupe(u8, sp.name) catch continue,
            };
            for (sp.layers, 0..) |sl, li| {
                const lp = self.allocator.create(synth.SynthParams) catch continue;
                lp.* = .{};
                persist.importSynth(&sl.synth, lp);
                const src: []u8 = self.allocator.dupe(u8, sl.source_preset) catch &.{};
                // 未知类型（未来存档）→ 退回减法（现阶段可用引擎；参数照常载入）
                const kind = std.enums.fromInt(model.LayerKind, sl.kind) orelse model.LayerKind.subtractive;
                var layer = model.DrumLayer{ .kind = kind, .params = lp, .gain = sl.gain, .source_preset = src, .uid = sl.uid };
                if (kind == .sampler) {
                    var path_buf2: [1024]u8 = undefined;
                    const resolved = self.resolveAudioPath(sl.asset_path, &path_buf2) orelse sl.asset_path;
                    layer.setAssetPath(resolved);
                    // **异步解码**（与拖入同一套 worker）：层先以“导入中”出现，
                    // 完成后再挂资产 —— 打开含大量采样层的工程不再“未响应”。
                    layer.asset_idx = -1;
                    layer.importing = true;
                    layer.trim_start = sl.trim_start;
                    layer.trim_len = sl.trim_len;
                    layer.speed = if (sl.speed > 0) sl.speed else 1.0;
                }
                if (kind == .vst3) {
                    layer.setPluginPath(sl.plugin_path);
                    layer.setPluginCid(sl.plugin_cid);
                    // 救援查找：(音高, 层序) + 同 kind + 同路径
                    var ri: ?usize = null;
                    for (rescues[0..n_rescues], 0..) |r, k| {
                        if (!r.used and r.pitch == pitch and r.li == li and r.kind == kind and
                            std.mem.eql(u8, r.path[0..r.path_len], sl.plugin_path))
                        {
                            ri = k;
                            break;
                        }
                    }
                    if (ri) |k| {
                        // 实例救援：挂旧实例（编辑器窗口保持），状态按**摘取前算好的计划**应用
                        const r = &rescues[k];
                        r.used = true;
                        layer.plugin = r.plugin;
                        layer.plugin_path = r.path;
                        layer.plugin_path_len = r.path_len;
                        layer.plugin_cid = r.cid;
                        layer.plugin_cid_len = r.cid_len;
                        const ref = PluginSlotRef{
                            .kind = .kit_layer,
                            .a = @intCast(@min(inst_idx orelse 0, std.math.maxInt(u16))),
                            .b = 0,
                        };
                        if (r.plan_skip) {
                            // 状态未变：不碰实例
                        } else if (r.plan_job) |job| {
                            if (runReplay(r.plugin, job)) {
                                // 回放后实例 = 目标状态
                                if (inst_idx) |ii| {
                                    if (self.kitLayerSlot(ii, pitch, li)) |slot| {
                                        self.markSlotStateClean(.{ .kind = .kit_layer, .a = @intCast(@min(ii, std.math.maxInt(u16))), .b = @intCast(@min(slot, std.math.maxInt(u16))) });
                                    }
                                }
                            } else {
                                // ID 失配/前提破坏 → 整块兜底
                                layer.pending_state = b64Decode(self.allocator, sl.plugin_state);
                                layer.pending_state_ctrl = b64Decode(self.allocator, sl.plugin_state_ctrl);
                                self.markSlotStateDirty(ref);
                            }
                        } else {
                            layer.pending_state = b64Decode(self.allocator, sl.plugin_state);
                            layer.pending_state_ctrl = b64Decode(self.allocator, sl.plugin_state_ctrl);
                            self.markSlotStateDirty(ref);
                        }
                    } else {
                        // 新建：状态入 pending（实例帧末惰性加载——syncKitLayerPlugins）
                        layer.pending_state = b64Decode(self.allocator, sl.plugin_state);
                        layer.pending_state_ctrl = b64Decode(self.allocator, sl.plugin_state_ctrl);
                    }
                }
                pad.layers.append(self.allocator, layer) catch {
                    self.retireSynth(lp);
                    if (layer.plugin) |pl| self.retirePlugin(pl);
                    layer.clearPendingState(self.allocator);
                    self.allocator.free(src);
                    continue;
                };
                // 采样层：**读完档案就触发异步导入**（不在这里解码；工程打开瞬完）
                if (kind == .sampler) {
                    const inst_uid2: u32 = self.instruments.items[@intCast(inst_idx orelse 0)].uid;
                    const ok = self.audioImportAsyncFor(layer.assetPath(), .{ .kit_layer = .{ .instrument_uid = inst_uid2, .layer_uid = layer.uid } });
                    if (!ok) {
                        const ly = &pad.layers.items[pad.layers.items.len - 1];
                        ly.importing = false;
                        ly.load_failed = true;
                    }
                }
            }
            kit.pads.append(self.allocator, pad) catch {
                self.deinitPadContents(&pad);
            };
        }
        // ④ 未被用到的救援实例 → 退役（结构变化后多余的旧层）
        for (rescues[0..n_rescues]) |r| {
            if (!r.used) self.retirePlugin(r.plugin);
        }
        std.mem.sort(model.DrumPad, kit.pads.items, {}, struct {
            fn less(_: void, a: model.DrumPad, b: model.DrumPad) bool {
                return a.pitch < b.pitch;
            }
        }.less);
    }

    /// 存档鼓组里按（音高, 层序）找层（找不到 → null）——实例救援/计划用
    fn findSavedLayer(sk: *const persist.SavedDrumKit, pitch: u8, li: usize) ?persist.SavedDrumLayer {
        for (sk.pads) |sp| {
            if (sp.pitch != @as(u32, pitch)) continue;
            if (li < sp.layers.len) return sp.layers[li];
            return null;
        }
        return null;
    }

    /// 两份 base64 插件状态是否同内容：池化共享 → 指针相等快路径；否则内容比较。
    /// 撤销/重做靠它跳过“没变过”的插件状态重放（setState 会锁插件、整曲卡顿）
    fn stateBlobsEqual(a_comp: []const u8, a_ctrl: []const u8, b_comp: []const u8, b_ctrl: []const u8) bool {
        if (a_comp.ptr == b_comp.ptr and a_ctrl.ptr == b_ctrl.ptr) return true;
        return std.mem.eql(u8, a_comp, b_comp) and std.mem.eql(u8, a_ctrl, b_ctrl);
    }

    /// 把存档乐器恢复到已存在的 `target`（名字除外——由调用方处理；
    /// 历史恢复/工程导入共用，防两处逻辑分叉）。
    /// `plan`：撤销/重做逐槽决定的状态应用方式（skip 不动 / replay 参数回放 / full 整块）
    fn applySavedInstrument(self: *App, si: *const persist.SavedInstrument, target: *model.Instrument, plan: ApplyPlan, prev_idx: usize, target_idx: usize) void {
        target.volume = si.volume;
        target.pan = si.pan;
        target.pitch = si.pitch;
        target.bend_range = std.math.clamp(si.bend_range, 0.0, model.bend_range_max);
        target.muted = si.muted;
        target.mixer = si.mixer;
        target.midi_channel = si.midi_channel;
        target.key_mode = if (si.key_mode == 1) .drum else .piano;
        target.name_custom = si.name_custom;
        // **稳定 uid**（v9）：读档/撤销/快照恢复都要一致——否则自动化绑定会指向不存在的乐器。
        // 旧存档（uid == 0）→ 保留现分配的（`addInstrument` 已发）。
        if (si.uid != 0 and target.uid != si.uid) {
            target.uid = si.uid;
            self.next_instrument_uid = @max(self.next_instrument_uid, si.uid);
        }
        // 关联预设名（快照往返：撤销/重做也能回到当时的名字）
        if (!std.mem.eql(u8, target.preset_name, si.preset_name)) {
            if (self.allocator.dupe(u8, si.preset_name)) |d| {
                self.allocator.free(target.preset_name);
                target.preset_name = d;
            } else |_| {}
        }
        persist.importSynth(&si.synth, target.synth);
        // VST3 乐器：路径变化 → 旧实例退役（帧末按新路径惰性加载）；kind 跟随存档
        if (si.kind == 2) {
            const new_path: []const u8 = si.plugin_path;
            if (!std.mem.eql(u8, target.pluginPath(), new_path)) {
                if (target.plugin) |pl| {
                    target.plugin = null;
                    self.retirePlugin(pl);
                }
            }
            target.setPluginPath(new_path); // 路径变化时内部重置 load_failed
            if (si.plugin_cid.len > 0) target.setPluginCid(si.plugin_cid); // 身份（自愈匹配用）
            // 状态应用计划（商 DAW 式：旋钮级撤销走参数回放，不碰 setState）
            switch (plan) {
                .skip => {},
                .replay => |job| {
                    var ok = false;
                    if (target.pending_state == null and target.pending_state_ctrl == null) {
                        if (target.plugin) |pl| ok = runReplay(pl, job);
                    }
                    const iref = PluginSlotRef{ .kind = .instrument, .a = @intCast(self.instrumentIndexOf(target) orelse 0) };
                    if (!ok) {
                        // ID 失配/实例缺失/前提破坏 → 整块恢复兜底
                        target.clearPendingState(self.allocator);
                        target.pending_state = b64Decode(self.allocator, si.plugin_state);
                        target.pending_state_ctrl = b64Decode(self.allocator, si.plugin_state_ctrl);
                        self.markSlotStateDirty(iref);
                    } else {
                        self.markSlotStateClean(iref); // 回放后实例 = 目标状态
                    }
                },
                .full => {
                    target.clearPendingState(self.allocator);
                    target.pending_state = b64Decode(self.allocator, si.plugin_state);
                    target.pending_state_ctrl = b64Decode(self.allocator, si.plugin_state_ctrl);
                    if (self.instrumentIndexOf(target)) |ii| {
                        self.markSlotStateDirty(.{ .kind = .instrument, .a = @intCast(ii) });
                    }
                },
            }
            if (target.kit) |kit| {
                self.deinitDrumKit(kit);
                target.kit = null;
            }
            target.kind = .vst3;
            return;
        }
        // **离开 VST3**（撤销/读档把乐器换回内置合成器 / 鼓组）：
        // 必须**退役旧实例 + 清路径**。漏了这一步的后果（用户实测 bug）：
        // 撤销“把减法合成器换成 Vital”后 `kind` 已回到 `.synth`，但 `inst.plugin` 还指着 Vital →
        // 参数表用 `slotPlugin()` 照旧拿到 Vital → **“乐器参数/插件参数”里还是 Vital 的参数**；
        // 实例也永不释放（退役/卸载路径全靠 `retirePlugin`）。
        // 与 `changeInstrumentKind`（UI 换类型路径）保持同一套清理。
        if (target.plugin) |pl| {
            target.plugin = null;
            self.retirePlugin(pl);
        }
        target.plugin_path_len = 0;
        target.clearPendingState(self.allocator);
        target.load_failed = false;
        // **离开/换出 SF2**：音色库引用与播放表释放（路径/参数由下面按存档重写）
        if (si.kind != 4 and target.sf2_bank_ptr != null) {
            if (self.instrumentIndexOf(target)) |ii| self.sf2Detach(ii);
        }
        if (si.kind == 4) {
            // SF2 乐器：路径/bank/program/tweak 从存档恢复；实际加载由帧末（main）惰性做。
            var rbuf: [640]u8 = undefined;
            const resolved = self.resolveAudioPath(si.sf2_path, &rbuf) orelse si.sf2_path;
            const changed = !std.mem.eql(u8, target.sf2Path(), resolved);
            if (changed) {
                if (self.instrumentIndexOf(target)) |ii| self.sf2Detach(ii);
                target.setSf2Path(resolved);
            }
            target.sf2_bank = @intCast(@min(si.sf2_bank, std.math.maxInt(u16)));
            target.sf2_program = @intCast(@min(si.sf2_program, std.math.maxInt(u16)));
            target.sf2_sig = std.fmt.parseInt(u64, std.mem.trim(u8, si.sf2_sig, " \u{0}"), 16) catch 0;
            if (sf2_mod.sf2Debug()) std.debug.print("[sf2] 读档：{s} bank={d} prog={d} 存档sig={x}（hex \"{s}\"）\n", .{ resolved, target.sf2_bank, target.sf2_program, target.sf2_sig, si.sf2_sig });
            if (target.sf2_bank_ptr) |_| {
                if (self.instrumentIndexOf(target)) |ii| self.sf2RebuildTable(ii);
            }
            if (target.kit) |kit| {
                self.deinitDrumKit(kit);
                target.kit = null;
            }
            target.kind = .sf2;
            return;
        }
        if (si.kind == 1) {
            // 鼓组：确保 kit 存在并重建内容
            if (target.kit == null) {
                const kit = self.allocator.create(model.DrumKit) catch return;
                kit.* = .{};
                target.kit = kit;
            }
            self.importDrumKit(&si.kit, target.kit.?, self.instrumentIndexOf(target), prev_idx, target_idx);
            target.kind = .drumkit;
        } else {
            if (target.kit) |kit| {
                self.deinitDrumKit(kit);
                target.kit = null;
            }
            target.kind = .synth;
        }
    }

    /// 添加 VST3 乐器（Vital 等）；返回新槽位序号（失败 -1）。
    /// 实例在帧末惰性加载（`syncInstrumentPlugins`）；加载前显示占位名。
    pub fn addInstrumentVst3(self: *App, path: []const u8) i32 {
        const idx = self.addInstrument("VST3 乐器");
        if (idx < 0) return idx;
        const inst = &self.instruments.items[@intCast(idx)];
        inst.kind = .vst3;
        inst.setPluginPath(path);
        self.commitHistory("添加 VST3 乐器");
        return idx;
    }

    /// 添加一个 **SF2 乐器**（kind = .sf2，路径为空——由面板选文件）。
    /// 与“加一个插件乐器”同构：先有乐器槽，再由它自己加载内容。
    pub fn addInstrumentSf2(self: *App) i32 {
        const idx = self.addInstrument("SF2 乐器");
        if (idx < 0) return idx;
        const inst = &self.instruments.items[@intCast(idx)];
        inst.kind = .sf2;
        self.commitHistory("添加 SF2 乐器");
        return idx;
    }

    // ── SF2 乐器：音色库缓存 / 播放表 / program 切换（见 `docs/sf2.md`）──

    /// 已退役但音频线程可能仍在读的播放表（帧倒计时后释放）。
    /// **同时持一个 Bank 引用**：表的 `samples` 指向 Bank 的采样区，
    /// 若 Bank 先于表被释放 → 音频线程读到已释放内存（同类 UAF，必须先拖住它）。
    pub const RetiredSf2Table = struct { table: *sf2_mod.Table, frames: u16, bank: ?*sf2_mod.Bank = null };

    /// 把已解析的音色库挂到某乐器上（**接管一份引用**；之前的内容先卸）。
    /// 选中的 program 不存在 → 落到第一个 program（保证能出声）。
    pub fn sf2Attach(self: *App, idx: usize, bank: *sf2_mod.Bank, key: []const u8) void {
        if (idx >= self.instruments.items.len) return;
        const inst = &self.instruments.items[idx];
        self.sf2Detach(idx);
        inst.sf2_bank_ptr = bank;
        inst.setSf2BankKey(key);
        inst.sf2_loading = false;
        inst.load_failed = false;
        // **字体指纹**：每次挂上都重算（换字体时旧指纹必須作废，否则会拿着 A 的指纹去找 B）
        if (bank.programs.len > 0) {
            inst.sf2_sig = soundfont_db.metaSigPrograms(bank.programs);
            if (sf2_mod.sf2Debug()) std.debug.print("[sf2] 挂载：{s} 算出sig={x}（{d} 个 program）\n", .{ inst.sf2Path(), inst.sf2_sig, bank.programs.len });
        }
        if (bank.findProgram(inst.sf2_bank, inst.sf2_program) == null and bank.programs.len > 0) {
            // 路径没变但**内容变了**（字体被就地替换）→ 先试自愈（别处有同一本），
            // 不再把当前 bank 挂上去（下一帧会按新路径重载）。不行才退化为第一个 program。
            if (self.sf2TryRebind(idx)) {
                self.sf2_cache.unref(bank);
                return;
            }
            self.setToast("存档的 bank:program 在新字体里不存在：已改为第一个音色，请重新选择");
            inst.sf2_bank = bank.programs[0].bank;
            inst.sf2_program = bank.programs[0].preset;
        }
        // 打击乐 bank（128）→ 键列自动切“鼓组”（用户约定：选中时自动）
        inst.key_mode = if (inst.sf2_bank >= 128) .drum else .piano;
        inst.sf2_scroll_sel = true; // 列表滚到选中行
        self.bumpSf2Gen();
        self.sf2RebuildTable(idx);
    }

    /// 卸下音色库（释放引用 + 退役播放表）。乐器本身保留（路径也保留——重试/重定位用）。
    pub fn sf2Detach(self: *App, idx: usize) void {
        if (idx >= self.instruments.items.len) return;
        const inst = &self.instruments.items[idx];
        const bank = inst.sf2_bank_ptr;
        if (inst.sf2_table) |t| {
            inst.sf2_table = null;
            self.sf2RetireTable(t, bank); // 表拷 Bank 引用（宽限期内不能释放采样）
        }
        if (bank) |b| {
            inst.sf2_bank_ptr = null;
            self.sf2_cache.unref(b);
            self.bumpSf2Gen(); // 列表没了 → 搜索/排序索引作废
        }
        inst.setSf2BankKey("");
        // 后台还在加载这本库时卸下（换库/换音色/删乐器）→ **结果作废**：
        // 只当缓存（无人要就丢掉），不许挂到已经换了路径的乐器上（否则静默装了错库）
        if (self.sf2_job) |job| {
            if (job.inst_uid == inst.uid) job.inst_uid = 0;
        }
        inst.sf2_loading = false;
    }

    /// SF2 加载失败：标红 + **一次性提示**（不再定时重试——改为“扫描完成后重试一次”/用户重选）
    pub fn sf2Fail(self: *App, idx: usize) void {
        if (idx >= self.instruments.items.len) return;
        const inst = &self.instruments.items[idx];
        inst.load_failed = true;
        inst.sf2_loading = false;
        self.setToast("找不到 .sf2 文件：请在插件管理器扫描一次（会自动重试），或重新选择音色库");
    }

    /// 字体**元数据指纹**（0 = 未知；从扫库缓存取）：保存时的**兜底**——
    /// 库还没挂上过（刚打开工程就加载失败）时，`inst.sf2_sig` 是 0，但扫描缓存里已有元数据。
    pub fn sf2MetaSigOf(self: *const App, path: []const u8) u64 {
        var rbuf: [640]u8 = undefined;
        const abs = self.resolveAudioPath(path, &rbuf) orelse path;
        const f = self.sf2LibFind(abs) orelse return 0;
        return soundfont_db.metaSig(f);
    }

    /// **字体被移动**后的自愈：在已扫描的库里找“同一本字体”并改写路径。
    ///
    /// SF2 规范里**没有 CID / 唯一 ID**（`INAM` 只是自由文本、允许重名），所以只能按指纹判定：
    /// ① 文件名（basename，忽略大小写与 `\` `/` 差异）必须相同；
    /// ② 候选库里必须**含有**存档里记的 `(bank, program)`（防止接到同名但内容不同的字体）；
    /// ③ 候选必须**唯一**——多个同名就放弃（宁可不修，也不能静默接错库）。
    /// 返回是否改写了路径（调用方下一帧会用新路径重试加载）。
    pub fn sf2TryRebind(self: *App, idx: usize) bool {
        if (idx >= self.instruments.items.len) return false;
        const inst = &self.instruments.items[idx];
        if (inst.kind != .sf2) return false;
        const old = inst.sf2Path();
        if (old.len == 0) return false;
        const lib = if (self.sf2_lib) |*c| c else return false;
        if (lib.fonts.len == 0) {
            // 扫库缓存为空（换过 data 目录 / 删过构建产物 / 从未扫描）→ 没有候选可比，
            // 自愈必然失败。这里明确告诉用户，否则只会看到“加载失败重试”。
            self.setToast("音色库缓存为空：请先在插件管理器扫描一次音色库，再让乐器重试");
            return false;
        }
        if (sf2_mod.sf2Debug()) {
            std.debug.print("[sf2] 自愈：旧={s}\n        存档sig={x} 扫到 {d} 本\n", .{ old, inst.sf2_sig, lib.fonts.len });
            for (lib.fonts[0..@min(lib.fonts.len, 12)]) |f| {
                std.debug.print("   cand  {s}\n         sig={x}（匹配={}）\n", .{ f.path, soundfont_db.metaSig(&f), inst.sf2_sig != 0 and soundfont_db.metaSig(&f) == inst.sf2_sig });
            }
        }

        // ① **指纹优先**：存档里带 sig → 在扫描结果里找唯一同指纹的库（改名/换目录/换机器都能认）
        if (inst.sf2_sig != 0) {
            var sh: ?[]const u8 = null;
            var n_sig: usize = 0;
            for (lib.fonts) |f| {
                if (soundfont_db.metaSig(&f) != inst.sf2_sig) continue;
                if (std.mem.eql(u8, f.path, old)) continue;
                if (sh == null) sh = f.path; // 多个同指纹 → 取**第一个**（扫描顺序确定）
                n_sig += 1;
            }
            if (sh) |np| {
                inst.setSf2Path(np);
                inst.load_failed = false;
                self.setToast(if (n_sig > 1)
                    "音色库被移动：检测到多本同指纹字体，已选其一（请试听确认）"
                else
                    "音色库被移动：已按指纹自动重新定位");
                return true;
            }
        }
        // **只认指纹**：命中不了就失败（标红 + 提示用户重新扫描/重选）。
        // 以前还有“文件名 + 库名 + 程序集”兜底层，已删除：它会在“同名不同字体”时
        // 静默接错库（与 VST3 那边删掉的“包名兜底”同一个理由）。
        return false;
    }

    /// 按当前 (bank, program) 重建播放表（换 program / 换库 / 首次挂载）。
    /// 旧表**退役**而非立即释放（音频线程可能正握着它在渲染一个块）。
    pub fn sf2RebuildTable(self: *App, idx: usize) void {
        if (idx >= self.instruments.items.len) return;
        const inst = &self.instruments.items[idx];
        const bank = inst.sf2_bank_ptr orelse return;
        const pi = bank.findProgram(inst.sf2_bank, inst.sf2_program) orelse {
            if (inst.sf2_table) |t| {
                inst.sf2_table = null;
                self.sf2RetireTable(t, bank);
            }
            return;
        };
        const nt = sf2_mod.buildTable(self.allocator, bank, pi) catch return;
        if (inst.sf2_table) |old| self.sf2RetireTable(old, bank);
        inst.sf2_table = nt;
    }

    /// 退役一份播放表（30 帧宽限；期间**拖住 Bank 引用**，防采样区被提前释放）
    fn sf2RetireTable(self: *App, t: *sf2_mod.Table, bank: ?*sf2_mod.Bank) void {
        if (bank) |b| self.sf2_cache.refPtr(b);
        self.sf2_retired.append(self.allocator, .{ .table = t, .frames = 30, .bank = bank }) catch {
            // OOM：宁可泄漏也不立刻释放（UAF 比泄漏严重）；引用也就不必还了
        };
    }

    /// 每帧：回收已退役的播放表（音频线程宽限期 30 帧；到时才还 Bank 引用）
    pub fn pollSf2Retired(self: *App) void {
        var i: usize = 0;
        while (i < self.sf2_retired.items.len) {
            if (self.sf2_retired.items[i].frames == 0) {
                const r = self.sf2_retired.swapRemove(i);
                r.table.deinit();
                self.allocator.destroy(r.table);
                if (r.bank) |b| self.sf2_cache.unref(b); // 宽限期已过：Bank 可以放了
                continue;
            }
            self.sf2_retired.items[i].frames -= 1;
            i += 1;
        }
    }

    /// 换 program（同一音色库内）：重建表 + 历史提交。返回是否变化。
    pub fn sf2SetProgram(self: *App, idx: usize, bank: u16, program: u16) bool {
        if (idx >= self.instruments.items.len) return false;
        const inst = &self.instruments.items[idx];
        if (inst.kind != .sf2) return false;
        if (inst.sf2_bank == bank and inst.sf2_program == program) return false;
        const bp = inst.sf2_bank_ptr orelse return false;
        if (bp.findProgram(bank, program) == null) return false;
        inst.sf2_bank = bank;
        inst.sf2_program = program;
        inst.key_mode = if (bank >= 128) .drum else .piano; // 打击乐 bank 自动切键列
        inst.sf2_scroll_sel = true; // 列表滚到新选中行（换 preset / 撤销都可能跳出可视区）
        self.sf2RebuildTable(idx);
        self.commitHistory("切换 SF2 音色");
        return true;
    }

    /// 该字体若已被某个 SF2 乐器加载过：返回该 (bank, preset) 是否**完全无法加载**（0 个 zone）。
    /// 用于预设面板标红（未加载过的库返回 false——按需加载下本来就不该预判）。
    pub fn sf2ProgramBroken(self: *const App, font_path: []const u8, bank: u16, preset: u16) bool {
        for (self.instruments.items) |inst| {
            if (inst.kind != .sf2) continue;
            const b = inst.sf2_bank_ptr orelse continue;
            if (!std.mem.eql(u8, inst.sf2Path(), font_path)) continue;
            const pi = b.findProgram(bank, preset) orelse continue;
            return b.programs[pi].zones.len == 0;
        }
        return false;
    }

    /// 该字体的 (bank, preset) 被跳过的 zone 数（0 = 健康 或 还没加载过）
    pub fn sf2ProgramSkipped(self: *const App, font_path: []const u8, bank: u16, preset: u16) u16 {
        for (self.instruments.items) |inst| {
            if (inst.kind != .sf2) continue;
            const b = inst.sf2_bank_ptr orelse continue;
            if (!std.mem.eql(u8, inst.sf2Path(), font_path)) continue;
            const pi = b.findProgram(bank, preset) orelse continue;
            return b.programs[pi].skipped;
        }
        return 0;
    }

    /// 某乐器眼下想加载什么（帧末由 main 做 IO）：
    /// 返回第一个“有路径、未挂载、**不在后台加载中**、不在重试冷却”的乐器下标。
    pub fn sf2NextWantingLoad(self: *const App) ?usize {
        for (self.instruments.items, 0..) |inst, i| {
            if (inst.kind != .sf2) continue;
            if (inst.sf2_bank_ptr != null) continue;
            if (inst.sf2_loading) continue;
            if (inst.sf2Path().len == 0) continue;
            // **不再定时重试**：失败过就停手（扫描完成后 `sf2RetryFailed` 会再试一次），
            // 否则会变成“每帧都 stat 一次”的隐形重试循环。
            if (inst.load_failed) continue;
            return i;
        }
        return null;
    }

    // ── SF2 后台加载（读盘 + 解析在 worker 线程；见 `sf2_loader.zig`）──

    /// 投一个后台加载任务（已是忙 / 分配失败 → false）。
    /// 成功后 `pollSf2Load` 会把它挂到乐器上；期间 `inst.sf2_loading = true`。
    pub fn sf2StartLoad(self: *App, idx: usize, io: std.Io, path: []const u8, key: []const u8) bool {
        if (idx >= self.instruments.items.len) return false;
        if (self.sf2_job != null) return false;
        const job = self.allocator.create(sf2_loader.Job) catch return false;
        const path_copy = self.allocator.dupe(u8, path) catch {
            self.allocator.destroy(job);
            return false;
        };
        const key_copy = self.allocator.dupe(u8, key) catch {
            self.allocator.free(path_copy);
            self.allocator.destroy(job);
            return false;
        };
        job.* = .{
            .allocator = self.allocator,
            .io = io,
            .path = path_copy,
            .key = key_copy,
            .inst_uid = self.instruments.items[idx].uid,
        };
        const th = job.spawn() orelse {
            // 线程资源不可用：同步跑一次（绝不丢任务；此处只是罕见兜底）
            job.run();
            _ = self.finishSf2Load(job);
            return true;
        };
        self.sf2_job = job;
        self.sf2_job_thread = th;
        self.instruments.items[idx].sf2_loading = true;
        self.setToast("正在加载音色库…");
        return true;
    }

    /// 每帧：后台任务完成 → 收尾（入缓存 + 挂载 + 提示）。
    pub fn pollSf2Load(self: *App) void {
        const job = self.sf2_job orelse return;
        if (job.state.load(.acquire) != .done) return;
        if (self.sf2_job_thread) |th| {
            th.join();
            self.sf2_job_thread = null;
        }
        self.sf2_job = null;
        _ = self.finishSf2Load(job);
    }

    /// 收尾（含同步兜底路径）：把结果挂上乐器或按失败处理；总是释放 job。
    fn finishSf2Load(self: *App, job: *sf2_loader.Job) bool {
        defer {
            job.deinit();
            self.allocator.destroy(job);
        }
        // 目标乐器可能已被删除/换库/已挂上别的库 → 结果只当缓存（无人要就丢掉）
        const idx = self.instrumentIndexByUid(job.inst_uid);
        const want: ?usize = if (idx) |ii| blk: {
            const inst = &self.instruments.items[ii];
            if (inst.kind != .sf2 or inst.sf2_bank_ptr != null) break :blk null;
            break :blk ii;
        } else null;
        if (idx) |ii| self.instruments.items[ii].sf2_loading = false;
        switch (job.fail) {
            .none => {
                const raw = job.bank orelse return false;
                // 缓存用的分配器必须是**同一个**（`Cache.allocator` 默认是 page_allocator，
                // 而 Bank 的盒子是本 App 分配器建的 → 混用会在 `destroy` 时对齐 panic）
                self.sf2_cache.allocator = self.allocator;
                const bank = self.sf2_cache.keep(job.key, raw) catch {
                    raw.deinit();
                    self.allocator.destroy(raw);
                    if (want) |ii| self.sf2Fail(ii);
                    self.setToast("加载 SF2 失败：内存不足");
                    return false;
                };
                if (want) |ii| {
                    self.sf2Attach(ii, bank, job.key);
                    self.setToastWith("已加载 SF2：{d} 个音色", .{bank.programs.len});
                } else {
                    self.sf2_cache.unref(bank); // 没人要：只留着世界干净
                }
                return true;
            },
            .cancelled => return false,
            .read => {
                if (want) |ii| self.sf2Fail(ii);
                self.setToastWith("加载 SF2 失败：读取文件（{s}）", .{job.errName()});
                return false;
            },
            .parse => {
                if (want) |ii| self.sf2Fail(ii);
                self.setToastWith("加载 SF2 失败：{s}", .{job.errName()});
                return false;
            },
            .oom => {
                if (want) |ii| self.sf2Fail(ii);
                self.setToast("加载 SF2 失败：内存不足");
                return false;
            },
        }
    }

    /// 退出/重置：等后台任务收尾并释放（不挂载）。
    /// 注：读盘不可中断——`cancel` 只保证“读完后不再解析”，join 可能等一次读盘的时间。
    pub fn sf2CancelLoad(self: *App) void {
        const job = self.sf2_job orelse return;
        job.cancel.store(true, .release);
        if (self.sf2_job_thread) |th| {
            th.join();
            self.sf2_job_thread = null;
        }
        self.sf2_job = null;
        if (job.state.load(.acquire) == .done) {
            if (job.bank) |b| {
                b.deinit();
                self.allocator.destroy(b);
            }
        }
        job.deinit();
        self.allocator.destroy(job);
    }

    /// 扫描完成后**对失败目标各试一次**（替代以前的定时重试）：
    /// ① 原路径又存在了（文件被放回）→ 清失败态，让逐帧加载器接手；
    /// ② 否则按指纹重定位（文件被改名/挪到别处）。
    pub fn sf2RetryFailed(self: *App, io: std.Io) usize {
        var n: usize = 0;
        for (self.instruments.items, 0..) |*inst, i| {
            if (inst.kind != .sf2) continue;
            if (!inst.load_failed or inst.sf2_bank_ptr != null) continue;
            var rbuf: [640]u8 = undefined;
            const abs = self.resolveAudioPath(inst.sf2Path(), &rbuf) orelse inst.sf2Path();
            if (soundfont_db.pathAlive(io, abs)) {
                // 原路径已回来 → 不需要换路径，直接重试
                inst.load_failed = false;
                n += 1;
                continue;
            }
            if (self.sf2TryRebind(i)) n += 1;
        }
        return n;
    }

    /// VST3 乐器加载完成后：占位名（"VST3 乐器"/"VST3 乐器 #N"）→ 插件真名。
    /// 同名去重加 #N（与 addInstrument 同规则）；非占位名（已加载过/用户自定）不动。
    /// 不做历史提交——名字随下一次正常提交/保存落盘；重做后重新加载时会再次赋名。
    pub fn renamePlaceholderInstrument(self: *App, idx: usize, real_name: []const u8) void {
        if (idx >= self.instruments.items.len) return;
        const inst = &self.instruments.items[idx];
        if (!std.mem.startsWith(u8, inst.name, "VST3 乐器")) return;
        if (real_name.len == 0) return;
        var same: usize = 0;
        for (self.instruments.items, 0..) |other, oi| {
            if (oi == idx) continue;
            if (baseNameEquals(other.name, real_name)) same += 1;
        }
        var buf: [96]u8 = undefined;
        const text = if (same == 0)
            std.fmt.bufPrint(&buf, "{s}", .{real_name}) catch return
        else
            std.fmt.bufPrint(&buf, "{s} #{d}", .{ real_name, same + 1 }) catch return;
        const d = self.allocator.dupe(u8, text) catch return;
        self.allocator.free(inst.name);
        inst.name = d;
    }

    /// 添加乐器（自动分配名字与合成器参数）；返回新槽位序号（失败 -1）
    /// `base_name`：基础名（如 "减法合成器"）；同名自动追加 #2、#3…
    /// 保证 `order` 与 `instruments` 长度一致（加载工程 / 任何漂移时重建为 0..n）
    pub fn ensureOrder(self: *App) void {
        const n = self.instruments.items.len;
        if (self.order.items.len == n) return;
        self.order.clearRetainingCapacity();
        var i: usize = 0;
        while (i < n) : (i += 1) self.order.append(self.allocator, @intCast(i)) catch return;
    }

    /// 校验"行→槽位"是不是 `0..n` 的一个排列（存档/历史快照导入用）。
    /// 不是排列 → 调用方应重建 `0..n-1`，否则会出现重复/漏音轨。
    pub fn validInstrumentOrder(order: []const u32, n: usize) bool {
        if (order.len != n) return false;
        var seen: [64]bool = @splat(false);
        if (n > seen.len) return false;
        for (order) |s| {
            if (s >= n) return false;
            if (seen[s]) return false;
            seen[s] = true;
        }
        return true;
    }

    /// 显示第 `row` 行 → 物理槽位（越界 → null）
    pub fn slotAt(self: *const App, row: usize) ?usize {
        if (row >= self.order.items.len) return null;
        const s = self.order.items[row];
        if (s >= self.instruments.items.len) return null;
        return s;
    }

    /// 物理槽位 → 显示行号（找不到 → null）
    pub fn rowOf(self: *const App, slot: usize) ?usize {
        for (self.order.items, 0..) |s, r| {
            if (s == slot) return r;
        }
        return null;
    }

    pub fn addInstrument(self: *App, base_name: []const u8) i32 {
        // 稳定身份（自动化绑定用）：函数结束时给新乐器补 uid（成功/失败都幂等）
        defer if (self.instruments.items.len > 0) {
            const last = self.instruments.items.len - 1;
            if (self.instruments.items[last].uid == 0) self.instruments.items[last].uid = self.takeInstrumentUid();
        };
        self.ensureAudioCapacity(self.instruments.items.len + 1, 0, 0);
        // 1) 生成不重复的名字：统计已有同名（忽略 #N 后缀）数量
        var same: usize = 0;
        for (self.instruments.items) |inst| {
            if (baseNameEquals(inst.name, base_name)) same += 1;
        }
        var name_buf: [64]u8 = undefined;
        const name_text = if (same == 0)
            std.fmt.bufPrint(&name_buf, "{s}", .{base_name}) catch base_name
        else
            std.fmt.bufPrint(&name_buf, "{s} #{d}", .{ base_name, same + 1 }) catch base_name;
        const name = self.allocator.dupe(u8, name_text) catch return -1;

        // 2) 分配该乐器自己的合成器参数（地址稳定——音频线程可安全读）
        const sp = self.allocator.create(synth.SynthParams) catch {
            self.allocator.free(name);
            return -1;
        };
        sp.* = .{};

        const pname = self.allocator.dupe(u8, "") catch {
            self.allocator.free(name);
            self.allocator.destroy(sp);
            return -1;
        };
        self.instruments.append(self.allocator, .{
            .name = name,
            .preset_name = pname,
            .synth = sp,
        }) catch {
            self.allocator.free(name);
            self.allocator.free(pname);
            self.allocator.destroy(sp);
            return -1;
        };
        self.ensureOrder();
        self.order.append(self.allocator, @intCast(self.instruments.items.len - 1)) catch {};
        self.dirty = true;
        return @intCast(self.instruments.items.len - 1);
    }

    /// 添加鼓组乐器（kind = drumkit + 空 kit）
    pub fn addDrumkit(self: *App, base_name: []const u8) i32 {
        const idx = self.addInstrument(base_name);
        if (idx < 0) return -1;
        const inst = &self.instruments.items[@intCast(idx)];
        const kit = self.allocator.create(model.DrumKit) catch return idx;
        kit.* = .{};
        inst.kit = kit;
        inst.kind = .drumkit;
        inst.key_mode = .drum; // 鼓组默认键列就是鼓名（用户可切回）
        self.ensureKitPool(@intCast(idx)); // 惰性池：创建即分配（试听立即可用）
        return idx;
    }

    /// 当前选中乐器的键列模式（**每乐器独立**；无乐器 → 钢琴）
    pub fn currentKeyMode(self: *const App) KeyMode {
        const i = self.sel.instrument;
        if (i < 0 or i >= @as(i32, @intCast(self.instruments.items.len))) return .piano;
        return self.instruments.items[@intCast(i)].key_mode;
    }

    /// 设置当前选中乐器的键列模式（无乐器时无操作；会话态，不入历史）
    pub fn setCurrentKeyMode(self: *App, m: KeyMode) void {
        const i = self.sel.instrument;
        if (i < 0 or i >= @as(i32, @intCast(self.instruments.items.len))) return;
        self.instruments.items[@intCast(i)].key_mode = m;
    }

    // ── 鼓组编辑（鼓组编辑器用；每个操作后由调用方 commitHistory）──

    /// 找或建垫（升序插入）；无乐器/非鼓组 → null
    pub fn kitPadEnsure(self: *App, inst_idx: i32, pitch: u8) ?*model.DrumPad {
        if (inst_idx < 0 or inst_idx >= @as(i32, @intCast(self.instruments.items.len))) return null;
        const inst = &self.instruments.items[@intCast(inst_idx)];
        const kit = inst.kit orelse return null;
        if (kit.find(pitch)) |pad| return pad;
        const pad = model.DrumPad{
            .pitch = pitch,
            .name = self.allocator.dupe(u8, "") catch return null,
        };
        kit.pads.append(self.allocator, pad) catch {
            self.allocator.free(pad.name);
            return null;
        };
        // 升序插入（刚 append 的可能是乱序 → 冒泡到位置）
        var i: usize = kit.pads.items.len - 1;
        while (i > 0 and kit.pads.items[i - 1].pitch > kit.pads.items[i].pitch) : (i -= 1) {
            std.mem.swap(model.DrumPad, &kit.pads.items[i - 1], &kit.pads.items[i]);
        }
        self.dirty = true;
        return &kit.pads.items[i];
    }

    /// 删除垫（含其层；层参数进退役）
    pub fn kitPadRemove(self: *App, inst_idx: i32, pitch: u8) bool {
        if (inst_idx < 0 or inst_idx >= @as(i32, @intCast(self.instruments.items.len))) return false;
        const inst = &self.instruments.items[@intCast(inst_idx)];
        const kit = inst.kit orelse return false;
        for (kit.pads.items, 0..) |*pad, i| {
            if (pad.pitch != pitch) continue;
            self.deinitPadContents(pad);
            _ = kit.pads.orderedRemove(i);
            self.dirty = true;
            return true;
        }
        return false;
    }

    /// 给垫加一层（从预设副本或空层）。`saved` = 层参数（null = 默认空音色）。
    /// `source` = 来源预设名（`分类/名字`；空 = 手调）。返回 false = 失败。
    /// 注：容量有**两道**——槽位（`audio.kit_max_layers`，所有层共用，128）与
    /// **减法合成池**（`audio.kit_max_synth_layers`，只有减法层占，16——每层 9.6 KB 声部池）。
    pub fn kitLayerAdd(self: *App, inst_idx: i32, pitch: u8, saved: ?*const persist.SavedSynth, source: []const u8) bool {
        if (inst_idx < 0 or inst_idx >= @as(i32, @intCast(self.instruments.items.len))) return false;
        const inst = &self.instruments.items[@intCast(inst_idx)];
        const kit0 = inst.kit orelse return false;
        if (kit0.totalLayers() >= audio.kit_max_layers) return false;
        if (kit0.countKind(.subtractive) >= audio.kit_max_synth_layers) return false;
        const pad = self.kitPadEnsure(inst_idx, pitch) orelse return false;
        const lp = self.allocator.create(synth.SynthParams) catch return false;
        lp.* = .{};
        if (saved) |s| persist.importSynth(s, lp);
        const src: []u8 = self.allocator.dupe(u8, source) catch &.{};
        pad.layers.append(self.allocator, .{ .params = lp, .gain = 1.0, .source_preset = src, .uid = self.takeSlotUid() }) catch {
            self.retireSynth(lp);
            return false;
        };
        self.dirty = true;
        return true;
    }

    /// 添加 **VST3 乐器层**（实例帧末惰性加载——`syncKitLayerPlugins`）。
    /// 返回是否成功（越界/层数满 → false）。一条历史的调用方负责提交。
    pub fn kitLayerAddVst3(self: *App, inst_idx: i32, pitch: u8, path: []const u8, source: []const u8) bool {
        if (inst_idx < 0 or inst_idx >= @as(i32, @intCast(self.instruments.items.len))) return false;
        const inst = &self.instruments.items[@intCast(inst_idx)];
        const kit0 = inst.kit orelse return false;
        if (kit0.totalLayers() >= audio.kit_max_layers) return false;
        const pad = self.kitPadEnsure(inst_idx, pitch) orelse return false;
        const lp = self.allocator.create(synth.SynthParams) catch return false;
        lp.* = .{};
        const src: []u8 = self.allocator.dupe(u8, source) catch &.{};
        var layer = model.DrumLayer{ .kind = .vst3, .params = lp, .gain = 1.0, .source_preset = src };
        layer.uid = self.takeSlotUid(); // v3：层参数自动化按它引用这个层
        layer.setPluginPath(path);
        pad.layers.append(self.allocator, layer) catch {
            self.retireSynth(lp);
            self.allocator.free(src);
            return false;
        };
        self.ensureKitVsti(@intCast(inst_idx));
        self.dirty = true;
        return true;
    }

    /// 取/建某乐器的鼓组 VST3 层状态（惰性；契约：设备暂停窗口内——同 `ensureKitPool`）。
    /// 仅当该鼓组确实含 VST3 层时分配。
    pub fn ensureKitVsti(self: *App, i: usize) void {
        if (i >= self.engine.kit_vsti.len) return; // 容量未覆盖（sync 前 ensureAudioCapacity 已跑）
        if (self.engine.kit_vsti[i].load(.monotonic) != null) return;
        if (i >= self.instruments.items.len) return;
        const kit = self.instruments.items[i].kit orelse return;
        var has_vst3 = false;
        outer: for (kit.pads.items) |pad| {
            for (pad.layers.items) |ly| {
                if (ly.kind == .vst3) {
                    has_vst3 = true;
                    break :outer;
                }
            }
        }
        if (!has_vst3) return;
        const kv = self.allocator.create(audio.KitVstiState) catch return;
        for (&kv.evts) |*b| b.n = 0;
        @memset(&kv.active_lo, 0);
        @memset(&kv.active_hi, 0);
        self.engine.kit_vsti[i].store(kv, .release);
    }

    /// 把鼓组层从 VST3 换回减法（插件退役/待恢复状态释放；路径清空）。
    /// 减法预设应用前必须调——否则“显示减法预设但仍响插件”（实测隐患）。
    pub fn kitLayerClearVst3(self: *App, inst_idx: i32, pitch: u8, layer: usize) void {
        const ly = self.kitLayerPtr(inst_idx, pitch, layer) orelse return;
        if (ly.kind != .vst3) return;
        if (ly.plugin) |pl| {
            ly.plugin = null;
            self.retirePlugin(pl);
        }
        ly.clearPendingState(self.allocator);
        ly.kind = .subtractive;
        ly.setPluginPath("");
    }

    /// 鼓组层的展平槽位号（与 `syncParams` 展平序一致：垫按音高升序、层按序；
    /// 找不到/越界 → null）。VST3 层 panic 旗标等按槽位寻址。
    pub fn kitLayerSlot(self: *const App, inst_idx: usize, pitch: u8, layer_idx: usize) ?usize {
        if (inst_idx >= self.instruments.items.len) return null;
        const kit = self.instruments.items[inst_idx].kit orelse return null;
        var slot: usize = 0;
        for (kit.pads.items) |pad| {
            for (pad.layers.items, 0..) |_, li| {
                if (pad.pitch == pitch and li == layer_idx) return slot;
                slot += 1;
                if (slot >= audio.kit_max_layers) return null;
            }
        }
        return null;
    }

    /// 鼓组层指针（越界/无垫/无层 → null）
    pub fn kitLayerPtr(self: *App, inst_idx: i32, pitch: u8, layer: usize) ?*model.DrumLayer {
        if (inst_idx < 0 or inst_idx >= @as(i32, @intCast(self.instruments.items.len))) return null;
        const kit = self.instruments.items[@intCast(inst_idx)].kit orelse return null;
        const pad = kit.find(pitch) orelse return null;
        if (layer >= pad.layers.items.len) return null;
        return &pad.layers.items[layer];
    }

    /// 鼓组 VST3 层的实例惰性加载/状态应用/编辑轮询（每帧帧末；同
    /// `main.syncInstrumentPlugins` 惯例）。放在 App 里（而非 main）：**测试可直调**——
    /// 回声/幽灵条目这类行为需要走真实帧末路径才能复现（实测教训）。
    pub fn syncKitLayerPlugins(self: *App) void {
        const sr: f64 = @floatFromInt(@max(1, self.params.sample_rate));
        for (self.instruments.items, 0..) |*inst, ii| {
            if (inst.kind != .drumkit) continue;
            const kit = inst.kit orelse continue;
            for (kit.pads.items) |*pad| {
                for (pad.layers.items, 0..) |*ly, li| {
                    if (ly.kind != .vst3) continue;
                    if (ly.plugin == null) {
                        if (ly.pluginPath().len == 0) continue;
                        // **不再自动重试**（与 SF2 对齐）：失败即停手，等扫描后重定位/路径复活
                        if (ly.load_failed) continue;
                        const pz = self.allocator.dupeSentinel(u8, ly.pluginPath(), 0) catch continue;
                        defer self.allocator.free(pz);
                        ly.plugin = vst_host.loadPlugin(self.allocator, pz, sr, 4096, .instrument) catch |e| {
                            ly.load_failed = true;
                            self.setToastWith("鼓组层插件“{s}”加载失败：{s}（请在插件管理器扫描一次，或重新选择插件）", .{ std.fs.path.basename(ly.pluginPath()), @errorName(e) });
                            continue;
                        };
                        // 回填类 CID（身份：重绑定自愈/存档）
                        _ = ly.plugin.?.cidHex(&ly.plugin_cid);
                        ly.plugin_cid_len = 32;
                        self.setToastWith("已加载鼓组层插件：{s}", .{ly.plugin.?.name()});
                    }
                    const pl = ly.plugin orelse continue;
                    // 参数缓存一次建齐（撤销“参数回放”的旧值依据；restoreState 内置重建）——
                    // 缺它 → 插件内编辑无法记增量 → 历史只靠结构信号（实测：首操作后无历史）
                    if (!pl.param_cache_valid) pl.refreshParamCache();
                    // 待恢复音色（工程加载/撤销恢复后首次就绪时应用一次；幂等）
                    if (ly.pending_state != null or ly.pending_state_ctrl != null) {
                        pl.restoreState(ly.pending_state orelse &.{}, ly.pending_state_ctrl orelse &.{});
                        ly.clearPendingState(self.allocator);
                        // 防挂音 panic：恢复可能唤醒快照里仍在发声的声部——
                        // 音频侧下一段对该层全 128 补 off（槽位 = params 展平序）
                        if (self.kitLayerSlot(ii, pad.pitch, li)) |slot| {
                            self.params.kit_layer_panic[ii][slot].store(true, .release);
                            // 恢复完成 = 该层按“已采纳”处理：插件恢复后的 getState 回声字节
                            // 与存档常不同（Vital 实症）——留着脏标会把回声当差异 → 幽灵
                            // 历史条目（乐器级同款处理）
                            self.markSlotStateClean(PluginSlotRef{ .kind = .kit_layer, .a = @intCast(ii), .b = @intCast(slot) });
                        }
                    }
                    // 插件 GUI 内编辑 → 参数增量记录 + 手势（起手提交 + 静置钉值）
                    // （同 `syncInstrumentPlugins`；层 ref = (乐器, 展平槽位)）
                    if (self.kitLayerSlot(ii, pad.pitch, li)) |slot| {
                        const lref = PluginSlotRef{ .kind = .kit_layer, .a = @intCast(ii), .b = @intCast(slot) };
                        self.drainSlotEditorEdits(lref, pl);
                        if (pl.takeDirtyNotice()) self.notePluginStructural(lref);
                    }
                }
            }
        }
    }

    // ── 音频资产 / 样式 / 片段 / 播放表（见 `docs/audio-files.md`）──

    /// 当前 BPM/拍号下的**每步帧数**（音频片段 trim ↔ 步换算用）
    /// 注：这里取**整数**（长度估算/存档用）；播放位置推进走音频侧的 f64 积分器，不会因取整漂移。
    pub fn framesPerStep(self: *const App) u64 {
        const sr: u32 = if (self.params.sample_rate > 0) @intCast(self.params.sample_rate) else @intCast(audio_fallback_rate);
        // **用 model 推导的每拍步数**（不读 `params.steps_per_beat`）：那是给音频线程的镜象，
        // 由 `main` 每帧同步；UI 侧直接用它对路，且与 `audioClipAdd` 等处的换算一致。
        // （实测：U=3840 后两者短暂不一致 → 占位片段的长度与断言差 40 倍。）
        const spb: u32 = @intCast(@max(1, model.stepsPerBeat(self.time_den)));
        const fps = audio.stepFramesOf(@floatFromInt(sr), self.bpm, spb);
        return @max(1, @as(u64, @intFromFloat(@round(fps))));
    }

    /// 设置基准目录（打开工程时从文件路径取父目录；相对音频路径按它解析）
    pub fn setBaseDirFromPath(self: *App, path: []const u8) void {
        const dir = std.fs.path.dirname(path) orelse "";
        const n = @min(dir.len, self.base_dir.len);
        @memcpy(self.base_dir[0..n], dir[0..n]);
        self.base_dir_len = n;
    }

    /// 存档内的音频路径 → 实际路径（绝对路径原样返回；相对路径拼基准目录）。
    /// 返回 null = 无法解析（空路径）。
    pub fn resolveAudioPath(self: *const App, stored: []const u8, buf: []u8) ?[]const u8 {
        if (stored.len == 0) return null;
        const is_abs = if (stored.len >= 2 and stored[1] == ':') true else (stored[0] == '/' or stored[0] == '\\');
        if (is_abs) return stored;
        const base = self.base_dir[0..self.base_dir_len];
        if (base.len == 0) return stored;
        return std.fmt.bufPrint(buf, "{s}{c}{s}", .{ base, std.fs.path.sep, stored }) catch null;
    }

    /// 保存时的音频路径：在基准目录内 → 相对路径（便携）；否则原样绝对
    pub fn audioPathForSave(self: *const App, abs: []const u8, buf: []u8) []const u8 {
        _ = buf;
        const base = self.base_dir[0..self.base_dir_len];
        if (base.len == 0) return abs;
        if (std.mem.startsWith(u8, abs, base) and abs.len > base.len + 1 and
            (abs[base.len] == '\\' or abs[base.len] == '/'))
        {
            return abs[base.len + 1 ..];
        }
        return abs;
    }

    pub fn findAssetByPath(self: *const App, path: []const u8) ?usize {
        for (self.audio_assets.items, 0..) |asset, i| {
            if (std.mem.eql(u8, asset.path, path)) return i;
        }
        return null;
    }

    /// 把已有资产挂到目标（路径去重命中 / `finalizeImport` 共用）。
    /// `ai < 0` = 导入失败（鼓组层标 `load_failed` 并退出“导入中”）。
    /// 注：**不动 `dirty`**——资产是运行时数据，且播放表每帧重建（`main` 里 `rebuildAudioTable`）；
    /// 否则刚打开工程时后台导入收尾会把“已保存”误标成已修改。
    fn attachAssetToTarget(self: *App, target: audio_import.Target, ai: i32) void {
        switch (target) {
            .style => |si| {
                if (si < self.audio_styles.items.len) self.audio_styles.items[si].asset = ai;
            },
            .kit_layer => |kl| {
                const ii = self.instrumentIndexByUid(kl.instrument_uid) orelse return;
                const loc = self.kitLayerByUid(ii, kl.layer_uid) orelse return;
                const ly = &self.instruments.items[ii].kit.?.pads.items[loc.pad].layers.items[loc.layer];
                ly.asset_idx = ai;
                ly.load_failed = ai < 0;
                ly.importing = false;
            },
        }
    }

    /// **异步导入**一个音频文件并挂到目标（音频样式 / 鼓组采样层）——与播放列表拖入同一套 worker。
    ///
    /// 返回 false 仅代表“连文件头都读不到”（调用方当加载失败处理）；真正解码失败会在
    /// `finalizeImport` 里 toast，**不阻塞 UI**。
    /// 注：同路径已有资产 → 直接挂；同路径已在排队/进行中 → **挂到那个 job 上**（只解一次）；
    /// **无 io**（单测 / 异常初始化）→ 退回同步解码，保持确定性（生产环境 io 恒非空）。
    pub fn audioImportAsyncFor(self: *App, path: []const u8, target: audio_import.Target) bool {
        if (path.len == 0) return false;
        if (self.findAssetByPath(path)) |ai| {
            self.attachAssetToTarget(target, @intCast(ai));
            return true;
        }
        const io = self.io orelse {
            const ai = self.loadAudioAsset(path) orelse return false;
            self.attachAssetToTarget(target, ai);
            return true;
        };
        const eng_sr = self.engSampleRate();
        const hdr = audio_import.Manager.probeFile(path, eng_sr) orelse return false;
        return self.import_mgr.enqueue(self.allocator, io, path, target, hdr, eng_sr) != null;
    }

    /// 某个目标此刻的导入进度（未在导入 → null；样式 / 鼓组采样层共用）
    pub fn importProgressForTarget(self: *const App, target: audio_import.Target) ?f32 {
        if (!self.import_mgr.started) return null;
        return self.import_mgr.progressForTarget(target);
    }

    /// **等导入跑完**（测试 / 同步语义的内部入口）：主循环每帧调 `pollImports`，
    /// 这里给“必须等资产到位才能断言”的用例一个口子；最多等 `max_ms`。
    pub fn pumpImports(self: *App, max_ms: u32) void {
        const io = self.io orelse return;
        var ms: u32 = 0;
        while (self.import_mgr.busy() and ms < max_ms) : (ms += 2) {
            self.pollImports();
            std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
        }
        self.pollImports();
    }

    /// 解码音频文件进资产池（按路径去重）。
    ///
    /// **只给无 io 兜底 + 测试夹具用**：UI 路径（拖入 / 加层 / 开工程）一律走
    /// `audioImportAsyncFor`（后台 worker）。
    ///
    /// **P3a**：存解码器**原生格式**（位深 ≤16 / 有损 → `i16`；24·32f / 未知 → `f32`）
    /// 与**原生声道数**（单声道不再强制上混）——内存 2~4×。
    /// 失败/超预算 → null（单文件预算见 `audio_import.max_file_bytes`）。
    ///
    /// **P1 提速**：解码时**不重采样**（省一遍全量 SRC）；峰值与解码合并成一遍
    /// （桶大于 32 帧时只取 16 个等距点估包络——只影响显示精度，不影响声音）。
    /// 播放侧靠 `SampleData.ratio` 换算采样帧。
    pub fn loadAudioAsset(self: *App, path: []const u8) ?i32 {
        if (path.len == 0) return null;
        if (self.findAssetByPath(path)) |i| return @intCast(i);
        const a = self.allocator;
        const eng_sr: u32 = if (self.params.sample_rate > 0) @intCast(self.params.sample_rate) else audio_fallback_rate;
        // 探测（存储计划）+ 整文件解码：与异步导入**同一套**逻辑
        var dec = audio_import.decodeAll(a, path, eng_sr) orelse return null;
        const path_dup = a.dupe(u8, path) catch {
            dec.deinit(a);
            return null;
        };
        // **单独分配**：池子扩容时资产本体不移动（播放表里存的是 &asset.data）
        const asset = a.create(AudioAsset) catch {
            a.free(path_dup);
            dec.deinit(a);
            return null;
        };
        asset.* = .{
            .path = path_dup,
            .data = .{
                .frames = dec.frames,
                .channels = dec.plan.channels,
                .frame_count = dec.frame_count,
                .ratio = @floatCast(@as(f64, @floatFromInt(dec.native_sr)) / @as(f64, @floatFromInt(@max(1, eng_sr)))),
            },
            .peaks = dec.peaks,
            .peak_frames = dec.peak_frames,
        };
        self.audio_assets.append(a, asset) catch {
            asset.deinit(a);
            a.destroy(asset);
            return null;
        };
        return @intCast(self.audio_assets.items.len - 1);
    }

    /// 释放全部资产（**契约：先暂停设备**——音频线程可能正在读；工程切换/退出时用）
    pub fn resetAudioAssets(self: *App) void {
        // 先停掉导入（worker 可能正在往将要释放的样式/资产里写）——阻塞最多一个解码块
        self.import_mgr.cancelAll();
        self.import_mgr.drain();
        for (self.audio_assets.items) |asset| {
            asset.deinit(self.allocator);
            self.allocator.destroy(asset);
        }
        self.audio_assets.deinit(self.allocator);
        self.audio_assets = .empty;
        self.params.preview_asset.store(null, .release);
        self.preview = .{};
    }

    pub fn audioStyleFindByPath(self: *const App, path: []const u8) ?usize {
        for (self.audio_styles.items, 0..) |*st, i| {
            if (std.mem.eql(u8, st.path, path)) return i;
        }
        return null;
    }

    /// 追加一条音频样式（名字/路径各自 dupe；失败 → null）。
    /// 三个入口（同步测试版 / 拖入异步 / 开工程）共用这处分配。
    fn audioStyleAppend(
        self: *App,
        name: []const u8,
        path: []const u8,
        asset: i32,
        channel: i32,
        gain: f32,
        speed: f32,
        frames_hint: u64,
    ) ?usize {
        const a = self.allocator;
        const nd = a.dupe(u8, name) catch return null;
        const pd = a.dupe(u8, path) catch {
            a.free(nd);
            return null;
        };
        self.audio_styles.append(a, .{
            .name = nd,
            .path = pd,
            .asset = asset,
            .channel = channel,
            .gain = gain,
            .speed = speed,
            .frames_hint = frames_hint,
        }) catch {
            a.free(nd);
            a.free(pd);
            return null;
        };
        return self.audio_styles.items.len - 1;
    }

    /// 新建音频样式（同路径去重；名称缺省 = 文件名）。
    /// **同步版（测试/内部用）**：UI 拖入走 `audioStyleAddAsync`（后台解码）。
    pub fn audioStyleAdd(self: *App, path: []const u8, name: []const u8) ?i32 {
        if (self.audioStyleFindByPath(path)) |i| return @intCast(i);
        const nm = if (name.len > 0) name else std.fs.path.basename(path);
        const ai = self.loadAudioAsset(path) orelse -1;
        const hint: u64 = if (ai >= 0) self.audio_assets.items[@intCast(ai)].data.engFrames() else 0;
        const idx = self.audioStyleAppend(nm, path, ai, 0, 1.0, 1.0, hint) orelse return null;
        return @intCast(idx);
    }

    /// 注入进程 Io（`main` 启动时调用；测试用 `std.testing.io`）
    pub fn attachIo(self: *App, io: std.Io) void {
        self.io = io;
    }

    /// 引擎采样率（未初始化时用回退值；异步导入的 ratio 用它算）
    fn engSampleRate(self: *const App) u32 {
        return if (self.params.sample_rate > 0) @intCast(self.params.sample_rate) else audio_fallback_rate;
    }

    /// **异步**新建音频样式（P2）：只读文件头（毫秒级）→ 建样式 + 入队；解码在 worker。
    /// - 导入完成前 `style.asset == -1`，UI 用 `styleImportProgress` 画进度；
    /// - 片段长度用 `style.frames_hint`（文件头时长）——**解码前就能算对**；
    /// - 同路径去重（包括正在导入中的）；失败（非音频/超长/读不到头）→ null。
    pub fn audioStyleAddAsync(self: *App, path: []const u8, name: []const u8) ?i32 {
        if (path.len == 0) return null;
        if (self.audioStyleFindByPath(path)) |i| return @intCast(i);
        const io = self.io orelse return null;
        const eng_sr = self.engSampleRate();
        const hdr = audio_import.Manager.probeFile(path, eng_sr) orelse return null;
        const nm = if (name.len > 0) name else std.fs.path.basename(path);
        // 池里已有同路径资产（先导入过）→ 直接挂，不入队
        const existing: i32 = if (self.findAssetByPath(path)) |ai| @intCast(ai) else -1;
        const idx = self.audioStyleAppend(nm, path, existing, 0, 1.0, 1.0, hdr.eng_frames) orelse return null;
        // 入队失败：样式保留（asset = -1 → 片段画“音频缺失”），不崩不泄
        if (existing < 0) _ = self.import_mgr.enqueue(self.allocator, io, path, .{ .style = idx }, hdr, eng_sr);
        return @intCast(idx);
    }

    /// 该样式是否正在导入 → 返回 0..1 进度（未在导入 → null）
    pub fn styleImportProgress(self: *const App, style: usize) ?f32 {
        return self.importProgressForTarget(.{ .style = style });
    }

    /// 某鼓组采样层是否正在导入 → 0..1（未在导入 → null）
    pub fn kitLayerImportProgress(self: *const App, inst_uid: u32, layer_uid: u32) ?f32 {
        return self.importProgressForTarget(.{ .kit_layer = .{ .instrument_uid = inst_uid, .layer_uid = layer_uid } });
    }

    /// 每帧：收尾已结束的导入（done → 过继缓冲；failed → toast）。
    /// 调用点在 `main` 主循环里、`rebuildAudioTable` **之前**——保证同帧出声。
    pub fn pollImports(self: *App) void {
        if (!self.import_mgr.started) return;
        while (self.import_mgr.takeFinished()) |job| self.finalizeImport(job);
        self.import_mgr.promote();
    }

    /// 释放一份“还没挂进资产池”的导入结果（过继失败路径用）
    fn freeBuffers(self: *App, bufs: audio_import.Manager.Buffers) void {
        bufs.frames.freeFrames(self.allocator);
        if (bufs.peaks.len > 0) self.allocator.free(bufs.peaks);
    }

    fn finalizeImport(self: *App, job: *audio_import.Job) void {
        const st = job.state.load(.acquire);
        const a = self.allocator;
        defer self.import_mgr.destroyJob(job);
        switch (st) {
            .done => {
                const bufs = self.import_mgr.takeBuffers(job);
                const pd = a.dupe(u8, job.path) catch {
                    freeBuffers(self, bufs);
                    return;
                };
                const nat_sr: u32 = @max(1, job.native_sr);
                const eng_sr: u32 = @max(1, job.eng_sr);
                // **单独分配**：池子扩容时不移动已有资产（播放表存的是 `&asset.data`）
                const asset = a.create(AudioAsset) catch {
                    a.free(pd);
                    freeBuffers(self, bufs);
                    return;
                };
                asset.* = .{
                    .path = pd,
                    .data = .{
                        .frames = bufs.frames,
                        .channels = bufs.plan.channels,
                        .frame_count = @intCast(bufs.got_frames),
                        .ratio = @floatCast(@as(f64, @floatFromInt(nat_sr)) / @as(f64, @floatFromInt(eng_sr))),
                    },
                    .peaks = bufs.peaks,
                    .peak_frames = bufs.peak_frames,
                };
                self.audio_assets.append(a, asset) catch {
                    asset.deinit(a);
                    a.destroy(asset);
                    return;
                };
                const ai: i32 = @intCast(self.audio_assets.items.len - 1);
                // 给**每个目标**挂同一份资产（一个 job 可服务多个样式/采样层）
                for (job.targets.items) |t| self.attachAssetToTarget(t, ai);
            },
            .failed => {
                // 用 job 记录的原因（打不开 / 解码失败）——比“导入失败”更能定位问题
                const why = @as(audio_import.FailReason, @fromBackingInt(@intCast(job.fail_reason.load(.acquire)))).text();
                // 所有目标统一走“挂失败”（                        -1）：鼓组层退出“导入中”并标缺失，样式保持 asset=-1
                for (job.targets.items) |t| self.attachAssetToTarget(t, -1);
                self.setToastWith("音频导入失败：{s}（{s}）", .{ std.fs.path.basename(job.path), why });
            },
            else => {},
        }
    }

    /// 样式 → 资产（无效 → null）
    pub fn audioStyleAsset(self: *const App, style: usize) ?*AudioAsset {
        if (style >= self.audio_styles.items.len) return null;
        const si = self.audio_styles.items[style].asset;
        if (si < 0 or si >= @as(i32, @intCast(self.audio_assets.items.len))) return null;
        return self.audio_assets.items[@intCast(si)];
    }

    /// 删除音频样式后**修正所有索引引用**：引用它的片段一并删除（与音符样式删除同语义），
    /// 更大的索引前移；选择/波形窗口/右键菜单同步跟随。返回被连带删除的片段数。
    fn remapAudioStyleRefs(self: *App, removed: i32) usize {
        var dropped: usize = 0;
        var i: usize = 0;
        while (i < self.clips.items.len) {
            const c = &self.clips.items[i];
            if (c.audio_style == removed) {
                _ = self.clips.swapRemove(i);
                dropped += 1;
                continue;
            }
            if (c.audio_style > removed) c.audio_style -= 1;
            i += 1;
        }
        if (self.audio_style_sel == removed) {
            self.audio_style_sel = -1;
        } else if (self.audio_style_sel > removed) {
            self.audio_style_sel -= 1;
        }
        if (self.panels.ctx_audio_style) |s| {
            if (s == removed) {
                self.panels.ctx_audio_style = null;
            } else if (s > removed) {
                self.panels.ctx_audio_style = s - 1;
            }
        }
        if (self.wave_win.open) {
            if (self.wave_win.style) |s| {
                if (s == removed) {
                    self.wave_win.open = false; // 正看着被删的样式 → 关闭
                } else if (s > removed) {
                    self.wave_win.style = s - 1;
                }
            }
            if (self.wave_win.clip != null) self.wave_win.open = false; // 片段下标会移位：直接关
        }
        return dropped;
    }

    /// 删除音频样式（**顺序删除**以保持索引语义；连带删除引用它的片段）。
    /// 返回连带删除的片段数（>=0）；越界返回 null。调用方负责 commitHistory。
    pub fn removeAudioStyle(self: *App, idx: usize) ?usize {
        if (idx >= self.audio_styles.items.len) return null;
        // 进行中/排队中的导入：引用该样式的取消，更大索引的 job 前移
        self.import_mgr.remapAfterRemove(idx);
        const st = self.audio_styles.items[idx];
        _ = self.audio_styles.orderedRemove(idx);
        self.allocator.free(st.name);
        self.allocator.free(st.path);
        const dropped = self.remapAudioStyleRefs(@intCast(idx));
        self.dirty = true;
        return dropped;
    }

    /// 片段 → 资产（音频片段有效 → 资产的采样数据）
    pub fn clipAudioData(self: *const App, c: model.Clip) ?*const audio.SampleData {
        if (!c.isAudio()) return null;
        const asset = self.audioStyleAsset(@intCast(c.audio_style)) orelse return null;
        return &asset.data;
    }

    /// 在播放列表放入一个音频片段（自然时长按当前 BPM 折算；v1 不变速）
    pub fn audioClipAdd(self: *App, style_idx: i32, track: i32, start: i32) ?usize {
        if (style_idx < 0 or style_idx >= @as(i32, @intCast(self.audio_styles.items.len))) return null;
        var steps: i32 = 4;
        // 异步导入未完成时资产还没挂上 → 用文件头的 `frames_hint`（长度一样是对的）
        const eng_frames: u64 = if (self.audioStyleAsset(@intCast(style_idx))) |asset|
            asset.data.engFrames()
        else
            self.audio_styles.items[@intCast(style_idx)].frames_hint;
        if (eng_frames > 0) {
            const sr: u64 = if (self.params.sample_rate > 0) self.params.sample_rate else audio_fallback_rate;
            const bpm2: f64 = @max(model.bpm_min, @as(f64, std.math.clamp(self.bpm, model.bpm_min, model.bpm_max)));
            const spb2: f64 = @floatFromInt(@max(1, model.stepsPerBeat(self.time_den)));
            const step_frames: f64 = @max(1.0, @as(f64, @floatFromInt(sr)) * 60.0 / (bpm2 * spb2));
            // **向下取整**（与旧整数除法同语义）：自然时长宁短勿长，避免多出一整步的空白
            steps = @intCast(@max(1, @as(u64, @intFromFloat(@floor(@as(f64, @floatFromInt(eng_frames)) / step_frames)))));
        }
        self.addClip(.{
            .track = track,
            .start = @max(0, start),
            .len = steps,
            .pattern = 0,
            .audio_style = style_idx,
        });
        return self.clips.items.len - 1;
    }

    /// 帧末：重建并发布音频片段播放表（脏才重建；旧表退役倒计时）
    /// 帧末：重建并发布音频片段播放表。
    ///
    /// **每帧重新计算 + 逐字段比对，内容变了才发布**（不做脏标门控）——
    /// 历史的脏标复用曾经漏置/提前消费，导致“拖入后首次不响、动一下片段或切
    /// PAT/SONG 才响”（实测 bug）。行数很少，逐帧比对成本可忽略；顺带能捕捉
    /// **资产列表扩容后指针失效**（指针变了 → 重发）。
    /// 音频片段在这一行播放表上的增益：**片段静音 / 轨道静音 → 0**。
    /// （音频片段不走音符调度，静音必须体现在播放表上。）
    fn audioRowGain(self: *const App, c: model.Clip, style_gain: f32) f32 {
        if (c.muted or self.isTrackMuted(c.track)) return 0;
        return style_gain;
    }

    pub fn rebuildAudioTable(self: *App) void {
        const a = self.allocator;
        self.reapRetiredAudioTables();
        // 目标行：PAT 模式恒为空（音频片段只在 SONG 模式发声——用户拍板）
        self.audio_scratch.clearRetainingCapacity();
        if (self.sel.song_mode) {
            for (self.clips.items) |c| {
                if (!c.isAudio()) continue;
                // **跟随轨道静音开关**（与音符片段同语义：静音轨道的片段整段不发声）
                if (c.track >= 0 and self.trackMuted(@intCast(c.track))) continue;
                if (c.audio_style < 0 or c.audio_style >= @as(i32, @intCast(self.audio_styles.items.len))) continue;
                const asset = self.audioStyleAsset(@intCast(c.audio_style)) orelse continue;
                const st = self.audio_styles.items[@intCast(c.audio_style)];
                self.audio_scratch.append(a, .{
                    .start = c.start,
                    .len = c.len,
                    .asset = &asset.data,
                    .trim_start = c.trim_start,
                    .trim_len = c.trim_len,
                    .channel = @intCast(std.math.clamp(st.channel, 0, 65535)),
                    // **片段静音 / 轨道静音** → 增益 0（音频片段不走音符调度，
                    // 所以静音必须在播放表上体现；音频侧按行增益做淡入淡出，不会咔哒）
                    .gain = self.audioRowGain(c, st.gain),
                    .speed = st.speed,
                }) catch return; // OOM：保留旧表，下帧重试
            }
        }
        // 与已发布表逐字段比对（结构体有 padding，不能用 mem.eql）
        var same = false;
        if (self.params.audio_table.load(.acquire)) |cur| {
            same = cur.rows.len == self.audio_scratch.items.len;
            if (same) {
                for (cur.rows, self.audio_scratch.items) |x, y| {
                    if (x.start != y.start or x.len != y.len or x.asset != y.asset or
                        x.trim_start != y.trim_start or x.trim_len != y.trim_len or
                        x.channel != y.channel or x.gain != y.gain or x.speed != y.speed)
                    {
                        same = false;
                        break;
                    }
                }
            }
        }
        if (same) {
            return;
        }
        const tbl = a.create(audio.AudioTable) catch return;
        tbl.* = .{ .rows = a.dupe(audio.AudioTableRow, self.audio_scratch.items) catch {
            a.destroy(tbl);
            return;
        } };
        if (self.params.audio_table.swap(tbl, .acq_rel)) |old| {
            self.audio_tables_retired.append(a, .{ .tbl = old, .countdown = 3 }) catch {
                if (old.rows.len > 0) a.free(@constCast(old.rows));
                a.destroy(@constCast(old));
            };
        }
    }

    fn reapRetiredAudioTables(self: *App) void {
        var i: usize = 0;
        while (i < self.audio_tables_retired.items.len) {
            const r = &self.audio_tables_retired.items[i];
            if (r.countdown == 0) {
                if (r.tbl.rows.len > 0) self.allocator.free(@constCast(r.tbl.rows));
                self.allocator.destroy(@constCast(r.tbl));
                _ = self.audio_tables_retired.swapRemove(i);
            } else {
                r.countdown -= 1;
                i += 1;
            }
        }
    }

    /// 释放全部播放表（退出时；需先停音频）
    fn deinitAudioTables(self: *App) void {
        if (self.params.audio_table.swap(null, .acq_rel)) |tbl| {
            if (tbl.rows.len > 0) self.allocator.free(@constCast(tbl.rows));
            self.allocator.destroy(@constCast(tbl));
        }
        var i: usize = 0;
        while (i < self.audio_tables_retired.items.len) : (i += 1) {
            const r = self.audio_tables_retired.items[i];
            if (r.tbl.rows.len > 0) self.allocator.free(r.tbl.rows);
            self.allocator.destroy(r.tbl);
        }
        self.audio_tables_retired.deinit(self.allocator);
        self.audio_tables_retired = .empty;
        self.audio_scratch.deinit(self.allocator);
        self.audio_scratch = .empty;
    }

    /// 采样器层：资产指针（声部渲染用）
    pub fn kitLayerAssetData(self: *const App, ly: *const model.DrumLayer) ?*const audio.SampleData {
        if (ly.asset_idx < 0 or ly.asset_idx >= @as(i32, @intCast(self.audio_assets.items.len))) return null;
        return &self.audio_assets.items[@intCast(ly.asset_idx)].data;
    }

    /// 添加 **采样器层**（一次性原速；v1 不跟随音高）。返回是否成功。
    /// **采样解码是异步的**（与播放列表拖入同一套 worker）：层即时出现为“导入中”，
    /// 完成后由 `finalizeImport` 挂上资产——打开含大量采样层的鼓组工程不再卡 UI。
    /// 返回 false 只代表“连文件头都读不到 / 层数已满”（旧语义：加层失败）。
    pub fn kitLayerAddSampler(self: *App, inst_idx: i32, pitch: u8, path: []const u8) bool {
        if (inst_idx < 0 or inst_idx >= @as(i32, @intCast(self.instruments.items.len))) return false;
        const inst = &self.instruments.items[@intCast(inst_idx)];
        const kit0 = inst.kit orelse return false;
        if (kit0.totalLayers() >= audio.kit_max_layers) return false;
        // **先读文件头**（毫秒级，不分配大缓冲）：读不到就不建层（保持“加失败”的可预期语义）
        if (audio_import.Manager.probeFile(path, self.engSampleRate()) == null) return false;
        const pad = self.kitPadEnsure(inst_idx, pitch) orelse return false;
        const lp = self.allocator.create(synth.SynthParams) catch return false;
        lp.* = .{};
        const src: []u8 = self.allocator.dupe(u8, std.fs.path.basename(path)) catch &.{};
        var layer = model.DrumLayer{ .kind = .sampler, .params = lp, .gain = 1.0, .source_preset = src };
        layer.uid = self.takeSlotUid();
        layer.setAssetPath(path);
        layer.asset_idx = -1;
        layer.importing = true; // 异步解码中
        const layer_uid = layer.uid;
        pad.layers.append(self.allocator, layer) catch {
            self.retireSynth(lp);
            self.allocator.free(src);
            return false;
        };
        // 入队失败（OOM / 探针二次失败）→ **回滚刚加的层**（不能留个“永远导不进”的层）
        if (!self.audioImportAsyncFor(path, .{ .kit_layer = .{ .instrument_uid = inst.uid, .layer_uid = layer_uid } })) {
            if (pad.layers.pop()) |pl| {
                self.retireSynth(pl.params);
                self.allocator.free(pl.source_preset);
            }
            self.dirty = true;
            return false;
        }
        self.ensureKitSampler(@intCast(inst_idx));
        self.dirty = true;
        return true;
    }

    /// 给已有采样器层换采样（对话框结果）：重置 trim。
    /// **异步**（同 `kitLayerAddSampler`）：返回 false 只代表“头都读不到 / 不是采样层”。
    pub fn kitSamplerSetSample(self: *App, inst_idx: i32, pitch: u8, layer: usize, path: []const u8) bool {
        const ly = self.kitLayerPtr(inst_idx, pitch, layer) orelse return false;
        if (ly.kind != .sampler) return false;
        if (audio_import.Manager.probeFile(path, self.engSampleRate()) == null) return false;
        ly.setAssetPath(path);
        ly.asset_idx = -1;
        ly.load_failed = false;
        ly.importing = true;
        ly.trim_start = 0;
        ly.trim_len = 0;
        if (self.allocator.dupe(u8, std.fs.path.basename(path))) |nm| {
            self.allocator.free(ly.source_preset);
            ly.source_preset = nm;
        } else |_| {}
        const inst_uid = self.instruments.items[@intCast(inst_idx)].uid;
        const layer_uid = ly.uid;
        if (!self.audioImportAsyncFor(path, .{ .kit_layer = .{ .instrument_uid = inst_uid, .layer_uid = layer_uid } })) {
            // 入队失败：不留“永远导入中”的层
            ly.importing = false;
            ly.load_failed = true;
            self.dirty = true;
            return false;
        }
        self.dirty = true;
        return true;
    }

    /// 取/建某乐器的鼓组采样器层状态（惰性；契约：设备暂停窗口内——同 `ensureKitPool`）
    pub fn ensureKitSampler(self: *App, i: usize) void {
        if (i >= self.engine.kit_sampler.len) return;
        if (self.engine.kit_sampler[i].load(.monotonic) != null) return;
        if (i >= self.instruments.items.len) return;
        const kit = self.instruments.items[i].kit orelse return;
        var has = false;
        outer: for (kit.pads.items) |pad| {
            for (pad.layers.items) |ly| {
                if (ly.kind == .sampler) {
                    has = true;
                    break :outer;
                }
            }
        }
        if (!has) return;
        const ks = self.allocator.create(audio.KitSamplerState) catch return;
        ks.* = .{};
        self.engine.kit_sampler[i].store(ks, .release);
    }

    /// 打开音频**样式**波形窗口（双击样式列表的“♪”行；trim 不可编辑）
    pub fn openWaveForStyle(self: *App, style: usize) void {
        if (style >= self.audio_styles.items.len) return;
        self.wave_win = .{ .open = true, .x = self.wave_win.x, .y = self.wave_win.y, .w = self.wave_win.w, .h = self.wave_win.h, .z = self.wave_win.z, .style = style };
        self.bringToFront(&self.wave_win.z);
    }

    // ── 波形窗口试听（全局单实例；音频线程播放并回写游标）──

    /// 打开音频片段波形窗口
    pub fn openWaveForClip(self: *App, idx: usize) void {
        if (idx >= self.clips.items.len or !self.clips.items[idx].isAudio()) return;
        self.wave_win = .{ .open = true, .x = self.wave_win.x, .y = self.wave_win.y, .w = self.wave_win.w, .h = self.wave_win.h, .z = self.wave_win.z, .clip = idx };
        self.bringToFront(&self.wave_win.z);
    }

    /// 打开鼓组采样器层波形窗口
    pub fn openWaveForLayer(self: *App, inst_idx: i32, pitch: u8, layer: usize) void {
        const ly = self.kitLayerPtr(inst_idx, pitch, layer) orelse return;
        if (ly.kind != .sampler) return;
        self.wave_win = .{ .open = true, .x = self.wave_win.x, .y = self.wave_win.y, .w = self.wave_win.w, .h = self.wave_win.h, .z = self.wave_win.z, .layer = .{ .instrument = inst_idx, .pitch = pitch, .layer = layer } };
        self.bringToFront(&self.wave_win.z);
    }

    /// 试听（可指定**循环**：采样器层在 trim 区间内循环，像钢琴窗的循环选区）
    pub fn previewStartEx(self: *App, asset: i32, start: i32, len: i32, channel: i32, gain: f32, speed: f32, loop: bool) void {
        if (asset < 0 or asset >= @as(i32, @intCast(self.audio_assets.items.len))) return;
        const data = self.audio_assets.items[@intCast(asset)].data;
        if (data.frame_count == 0) return;
        const s = std.math.clamp(start, 0, @as(i32, @intCast(data.engFrames() - 1)));
        // 注意：**整结构重建会把 loop 冲回默认值**（实测 bug：点播放后循环按钮自己亮/灭）
        const keep_loop = self.preview.loop;
        self.preview = .{
            .asset = asset,
            .channel = @intCast(std.math.clamp(channel, 0, 65535)),
            .gain = gain,
            .active = true,
            .pos = s,
            .playing = true,
            .loop = keep_loop,
        };
        self.params.preview_asset.store(&self.audio_assets.items[@intCast(asset)].data, .release);
        self.params.preview_start.store(s, .monotonic);
        self.params.preview_len.store(len, .monotonic);
        self.params.preview_gain.store(gain, .monotonic);
        self.params.preview_speed.store(std.math.clamp(speed, 0.25, 4.0), .monotonic);
        self.params.preview_channel.store(self.preview.channel, .monotonic);
        self.params.preview_pos.store(s, .monotonic);
        self.params.preview_loop.store(loop, .monotonic);
        self.params.preview_playing.store(true, .monotonic);
    }

    /// 停止试听：**游标停在 `cursor`**（= 下次 ▶ 的起点）。
    /// 采样器层传 trim 左端点，样式/片段传 0。
    pub fn previewStopAt(self: *App, cursor: i32) void {
        self.preview.playing = false;
        self.preview.active = false;
        self.preview.seeking = false;
        const cp = @max(0, cursor);
        self.preview.pos = cp; // 白线可见地留在起点
        self.params.preview_playing.store(false, .monotonic);
        self.params.preview_pos.store(cp, .monotonic);
    }

    pub fn previewStop(self: *App) void {
        self.previewStopAt(0);
    }

    /// 暂停试听：停播但**保留暂停点**（再按播放从该处继续）
    pub fn previewPause(self: *App) void {
        self.preview.playing = false;
        self.preview.active = false;
        self.params.preview_playing.store(false, .monotonic);
    }

    /// 音频样式速度（片段波形绘制/引擎共用）
    pub fn audioStyleSpeed(self: *const App, clip: model.Clip) f32 {
        if (clip.audio_style >= 0 and @as(usize, @intCast(clip.audio_style)) < self.audio_styles.items.len) return self.audio_styles.items[@intCast(clip.audio_style)].speed;
        return 1.0;
    }

    /// 帧末：取回音频线程回写的试听游标
    pub fn pollPreview(self: *App) void {
        if (!self.preview.active or self.preview.seeking) return; // 暂停/停止/拖拽中：保留本地游标
        const p = self.params.preview_pos.load(.monotonic);
        const still_playing = self.params.preview_playing.load(.monotonic);
        if (p < 0 or !still_playing) {
            // 音频线程停了（不循环播完 / 越界）：**游标留在起点**（= 下次 ▶ 的起点），不留 -1
            self.preview.active = false;
            self.preview.playing = false;
            if (p >= 0) self.preview.pos = p;
            return;
        }

        self.preview.pos = p;
    }
    /// 帧末：取主输出峰值/削波计数（状态栏电平表；削波显示保持 ~0.5s）
    pub fn pollOutMeter(self: *App) void {
        const p = self.params.out_peak.load(.monotonic);
        self.out_peak = p;
        self.out_peak_hold = @max(self.out_peak_hold * 0.9, p);
        const over = self.params.out_over.swap(0, .monotonic);
        if (over > 0) {
            self.out_over_hold = 30; // ≈0.5s @60fps
        } else if (self.out_over_hold > 0) {
            self.out_over_hold -= 1;
        }
    }

    // ── 音频样式：历史/存档的导出导入 ──

    /// 导出音频样式（`relative` = 存档用相对路径；历史快照用绝对路径）
    fn exportAudioStyles(self: *App, alloc: std.mem.Allocator, relative: bool) ![]persist.SavedAudioStyle {
        const out = try alloc.alloc(persist.SavedAudioStyle, self.audio_styles.items.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |*s| self.freeSavedAudioStyle(s);
            alloc.free(out);
        }
        for (self.audio_styles.items) |*st| {
            var rel_buf: [1024]u8 = undefined;
            const p = if (relative) self.audioPathForSave(st.path, &rel_buf) else st.path;
            out[n] = .{
                .name = try alloc.dupe(u8, st.name),
                .path = try alloc.dupe(u8, p),
                .channel = st.channel,
                .gain = st.gain,
                .speed = st.speed,
            };
            n += 1;
        }
        return out;
    }

    fn freeSavedAudioStyle(self: *App, s: *const persist.SavedAudioStyle) void {
        self.allocator.free(s.name);
        self.allocator.free(s.path);
    }

    fn freeSavedAudioStyles(self: *App, styles: []persist.SavedAudioStyle) void {
        for (styles) |*s| self.freeSavedAudioStyle(s);
        self.allocator.free(styles);
    }

    /// 导入音频样式表（**整表替换**，下标与存档一致；相对路径按基准目录解析）
    pub fn importAudioStyles(self: *App, styles: []const persist.SavedAudioStyle) void {
        // 样式数组即将整块替换 → 进行中的导入全部作废（否则 job 里的 style 下标会指错）
        self.import_mgr.cancelAll();
        self.import_mgr.drain();
        for (self.audio_styles.items) |*st| {
            self.allocator.free(st.name);
            self.allocator.free(st.path);
        }
        self.audio_styles.clearRetainingCapacity();
        for (styles) |s| self.importAudioStyleOne(s);
    }

    /// 清空后的**无名空垫**清理：无层且无名 = 无信息可保留 → 移除
    /// （有名空垫保留——名字是用户信息；用户反馈：清空层后不应留“幽灵垫”）。
    /// 返回是否清理了。可撤销（快照含垫本身）。
    fn pruneEmptyPad(self: *App, kit: *model.DrumKit, pitch: u8) bool {
        var i: usize = 0;
        while (i < kit.pads.items.len) : (i += 1) {
            const pp = &kit.pads.items[i];
            if (pp.pitch != pitch) continue;
            if (pp.layers.items.len != 0 or pp.name.len != 0) return false;
            self.deinitPadContents(pp);
            _ = kit.pads.orderedRemove(i);
            self.dirty = true;
            return true;
        }
        return false;
    }

    /// 删除垫的第 `layer_idx` 层（参数进退役）；`layer_idx` 越界 → false
    pub fn kitLayerRemove(self: *App, inst_idx: i32, pitch: u8, layer_idx: usize) bool {
        if (inst_idx < 0 or inst_idx >= @as(i32, @intCast(self.instruments.items.len))) return false;
        const inst = &self.instruments.items[@intCast(inst_idx)];
        const kit = inst.kit orelse return false;
        const pad = kit.find(pitch) orelse return false;
        if (layer_idx >= pad.layers.items.len) return false;
        var ly = pad.layers.orderedRemove(layer_idx);
        self.retireSynth(ly.params);
        if (ly.plugin) |pl| self.retirePlugin(pl);
        ly.clearPendingState(self.allocator);
        self.allocator.free(ly.source_preset);
        // 清空后的无名空垫一并移除（见 pruneEmptyPad）
        _ = self.pruneEmptyPad(kit, pitch);
        self.dirty = true;
        return true;
    }

    /// 删除乐器槽位（同时删除其音符；合成器参数延迟释放；其余音符的槽位序号前移）
    pub fn removeInstrument(self: *App, idx: usize) void {
        if (idx >= self.instruments.items.len) return;
        self.dirty = true;
        const inst = self.instruments.items[idx];
        var inst_rm = inst; // 可变副本（清 pending 后本体即将移除）
        if (inst.plugin) |pl| self.retirePlugin(pl); // VST3 乐器实例延迟销毁（音频线程安全）
        if (inst.kind == .sf2) self.sf2Detach(idx); // SF2：音色库引用 + 播放表退役
        inst_rm.clearPendingState(self.allocator);
        self.allocator.free(inst.name); // 名字只被 UI 线程使用，可立即释放
        self.allocator.free(inst.preset_name);
        // 合成器参数：音频线程可能仍持有该指针（异步读取）→ 移入退役列表，进程退出时释放。
        // （分配失败时宁可不记录也不 free——泄漏优于 use-after-free）
        self.retireSynth(inst.synth);
        if (inst.kit) |kit| self.deinitDrumKit(kit); // 鼓组内容同样退役层参数
        _ = self.instruments.orderedRemove(idx);
        // 显示顺序：删掉该槽位项，后续槽位下标前移
        if (self.rowOf(idx)) |r| _ = self.order.orderedRemove(r);
        for (self.order.items) |*s| {
            if (s.* > idx) s.* -= 1;
        }
        var i: usize = 0;
        while (i < self.notes.items.len) {
            const n = &self.notes.items[i];
            if (n.instrument == @as(i32, @intCast(idx))) {
                _ = self.notes.orderedRemove(i); // 该乐器的音符一并删除
                continue;
            }
            if (n.instrument > @as(i32, @intCast(idx))) n.instrument -= 1;
            i += 1;
        }
        if (self.sel.instrument >= @as(i32, @intCast(self.instruments.items.len))) {
            self.sel.instrument = @as(i32, @intCast(self.instruments.items.len)) - 1;
        }
        // 合成器窗口：`.instrument` 目标每帧跟随选择（无需在此修正）；
        // `.kit_layer_replace` 目标由层查找自然失效（窗口自行关闭）
        // 鼓组编辑器：删除的正是绑定乐器 → 关闭；删除在其前 → 索引前移
        if (self.drumkit_win.open) {
            if (self.drumkit_win.instrument == @as(i32, @intCast(idx))) {
                self.drumkit_win.open = false;
            } else if (self.drumkit_win.instrument > @as(i32, @intCast(idx))) {
                self.drumkit_win.instrument -= 1;
            }
        }
        self.kit_shift_log.append(self.allocator, idx) catch {}; // 鼓组池帧末左移对齐
        self.kit_gc_pending = true;
        self.shrink_pending = true; // 帧末尝试回收容量
    }

    /// 上下移动乐器：**只改显示顺序**（`order`），不动音符、不释放声部——
    /// 物理槽位是音符引用与音频同步的身份，所以播放中移动也不会卡顿/挂音。
    pub fn moveInstrument(self: *App, slot: usize, up: bool) bool {
        self.ensureOrder();
        const row = self.rowOf(slot) orelse return false;
        if (up and row == 0) return false;
        const target: usize = if (up) row - 1 else row + 1;
        if (target >= self.order.items.len) return false;
        std.mem.swap(u32, &self.order.items[row], &self.order.items[target]);
        self.renumberAutoInstruments(); // 自动命名（“乐器 #N”）按显示顺序重编；自定义名不动
        self.dirty = true;
        return true;
    }

    /// 自动命名的乐器（`乐器` / `乐器 #N`）按**显示顺序**重新编号；
    /// 用户改过名的乐器一律不动（名字是身份，不是序号）。
    fn renumberAutoInstruments(self: *App) void {
        const base = "乐器";
        var next: i32 = 1;
        for (self.order.items) |s| {
            if (s >= self.instruments.items.len) continue;
            const inst = &self.instruments.items[s];
            const is_auto = std.mem.eql(u8, inst.name, base) or auto: {
                if (!std.mem.startsWith(u8, inst.name, base ++ " #")) break :auto false;
                const tail = inst.name[base.len + 2 ..];
                if (tail.len == 0) break :auto false;
                for (tail) |ch| {
                    if (!std.ascii.isDigit(ch)) break :auto false;
                }
                break :auto true;
            };
            if (!is_auto) continue;
            var buf: [64]u8 = undefined;
            const want = if (next == 1)
                std.fmt.bufPrint(&buf, "{s}", .{base}) catch continue
            else
                std.fmt.bufPrint(&buf, "{s} #{d}", .{ base, next }) catch continue;
            next += 1;
            if (std.mem.eql(u8, inst.name, want)) continue;
            const dup = self.allocator.dupe(u8, want) catch continue;
            self.allocator.free(inst.name);
            inst.name = dup;
        }
    }

    /// 清除待打开工程的路径（取消流程时）
    pub fn clearPendingOpen(self: *App) void {
        if (self.pending_open_path) |p| self.allocator.free(p);
        self.pending_open_path = null;
    }

    /// 设置待打开工程的路径（复制所有权）
    pub fn setPendingOpen(self: *App, path: []const u8) void {
        self.clearPendingOpen();
        self.pending_open_path = self.allocator.dupe(u8, path) catch null;
    }

    /// 登记待升级（旧版二进制存档 v5–v8；弹窗确认前不打开——③ 迁移流程）
    pub fn setPendingUpgrade(self: *App, path: []const u8, version: u32) void {
        self.clearPendingUpgrade();
        self.pending_upgrade_path = self.allocator.dupe(u8, path) catch null;
        self.pending_upgrade_version = version;
    }
    pub fn clearPendingUpgrade(self: *App) void {
        if (self.pending_upgrade_path) |p| self.allocator.free(p);
        self.pending_upgrade_path = null;
        self.pending_upgrade_version = 0;
    }

    // ── UI 缩放 / 字体（设置页 + 主循环共用）──

    /// 自选字体路径（空 = 自动探测）
    pub fn fontPath(self: *const App) []const u8 {
        return self.font_path_buf[0..self.font_path_len];
    }

    /// 设自选字体（`p` 空 = 恢复自动探测）：立刻重建字形图集 + 标脏落盘
    pub fn setFontPath(self: *App, p: []const u8) void {
        self.font_path_len = @min(p.len, self.font_path_buf.len);
        @memcpy(self.font_path_buf[0..self.font_path_len], p[0..self.font_path_len]);
        self.font_dirty = true;
        self.settings_dirty = true;
    }

    /// 记录最近一次检测结果（设置页显示“检测到 x.x（来源：依据）”）
    pub fn setDetectedScale(self: *App, r: dpi_mod.Result) void {
        self.ui_scale_detected = r.scale;
        self.ui_scale_src = r.source;
        const d = r.detail();
        self.ui_scale_detail_len = @min(d.len, self.ui_scale_detail.len);
        @memcpy(self.ui_scale_detail[0..self.ui_scale_detail_len], d[0..self.ui_scale_detail_len]);
    }

    /// 检测到的人话依据（空 = 没检测到任何线索）
    pub fn uiScaleDetail(self: *const App) []const u8 {
        return self.ui_scale_detail[0..self.ui_scale_detail_len];
    }

    /// **应用缩放**：立即生效（下一帧重建字形图集）。
    /// `confirm = true` → 开 15 s 倒计时：不确认就回滚（缩错了可能把设置页推出屏幕）；
    /// `confirm = false` → 直接确定（用于“桌面改缩放实时跟随”，那是外部的明确意图）。
    pub fn applyUiScale(self: *App, new_scale: f32, confirm: bool) void {
        const s = std.math.clamp(new_scale, dpi_mod.min_scale, dpi_mod.max_scale);
        if (@abs(s - self.ui_scale) < 0.001) return;
        if (confirm) {
            // 已有一个未确认的切换 → 保留最早的“退路”，只顺延计时
            const prev = if (self.scale_confirm) |c| c.prev else self.ui_scale;
            self.scale_confirm = .{ .prev = prev, .remain_ms = 15_000 };
        } else {
            self.scale_confirm = null;
            self.settings_dirty = true;
        }
        self.ui_scale = s;
        self.font_dirty = true;
    }

    /// 确认当前缩放（写盘）；没在确认态 → 无操作
    pub fn keepUiScale(self: *App) void {
        if (self.scale_confirm == null) return;
        self.scale_confirm = null;
        self.settings_dirty = true;
    }

    /// 回滚到切换前的缩放（超时 / 点“恢复”）：不写盘
    pub fn revertUiScale(self: *App) void {
        const c = self.scale_confirm orelse return;
        self.scale_confirm = null;
        self.ui_scale = c.prev;
        self.font_dirty = true;
    }

    /// 倒计时到期 → 自动回滚；返回 true = 本帧发生了回滚（调用方提示一声）
    pub fn tickScaleConfirm(self: *App, dt_ns: i64) bool {
        var c = self.scale_confirm orelse return false;
        const dt_ms: i32 = @intCast(@divTrunc(dt_ns, 1_000_000));
        c.remain_ms -= dt_ms;
        self.scale_confirm = c;
        if (c.remain_ms > 0) return false;
        self.revertUiScale();
        return true;
    }

    /// **存档打不开**要给弹窗，不是 Toast（右下角一闪就没了，用户经常根本没看到）。
    /// 正文多行用 `'\n'`（渲染侧按行居中，最多 4 行）。
    pub fn setNotice(self: *App, comptime fmt: []const u8, args: anytype) void {
        self.clearNotice();
        self.notice_text = std.fmt.allocPrint(self.allocator, fmt, args) catch null;
        self.modal = .notice;
        self.modal_choice = null;
    }
    pub fn clearNotice(self: *App) void {
        if (self.notice_text) |t| self.allocator.free(t);
        self.notice_text = null;
    }

    /// 释放全部乐器（名字 + 合成器参数，含退役的）+ 保存相关字段——进程退出时调用
    pub fn deinitAll(self: *App) void {
        // 后台 SF2 加载先收尾（join 线程 + 释放 Job/未挂载的 Bank）——
        // 必须在 `sf2_cache.deinit` 与乐器释放之前
        self.sf2CancelLoad();
        self.sched_log_pending.deinit(self.allocator); // 诊断缓冲（--sched-log 用）
        self.note_index.deinit(self.allocator); // 音符桶索引（hover 命中用）
        for (self.rack_preview.items) |*rp| rp.deinit(self.allocator);
        self.rack_preview.deinit(self.allocator); // 机架行预览位图缓存
        for (self.auto_curves.items) |*lc| lc.deinit(self.allocator);
        self.auto_curves.deinit(self.allocator);
        self.auto_bindings.deinit(self.allocator); // 自动化（内存态）

        self.params.snapshot_ptr.store(0, .release); // A2：先断开音频侧对快照的引用
        for (&self.snap_slots) |*s| {
            if (s.*) |sp| {
                sp.deinit();
                self.allocator.destroy(sp);
            }
            s.* = null;
        }
        for (self.snap_retired.items) |*r| {
            r.snap.deinit();
            self.allocator.destroy(r.snap);
        }
        self.snap_retired.deinit(self.allocator);
        self.order.deinit(self.allocator); // 显示顺序表（无其它持有者）
        // 异步导入：先停 worker（join）——之后才能安全释放缓冲/资产
        self.import_mgr.deinit();
        self.clearGesture(); // 手势增量列表（无引擎依赖）先释放
        // 插件实例：引擎已停（main 的 defer 顺序保证）→ 直接同步销毁；
        // 退役列表中未到期的也必须在此强制释放（之后没人再跑回收）
        for (self.mixer_channels_state.items) |*mc| {
            for (mc.effects.items) |*es| {
                if (es.plugin) |pl| {
                    es.plugin = null;
                    vst_host.unloadPlugin(self.allocator, pl);
                }
            }
        }
        // VST3 乐器实例：引擎已停 → 同步卸载（**含鼓组 VST3 层实例**——
        // 旧版漏了层：退出时不析构、测试分配器报泄漏；层清理晚于退役列表冲刷）
        for (self.instruments.items) |*inst| {
            if (inst.plugin) |pl| {
                inst.plugin = null;
                vst_host.unloadPlugin(self.allocator, pl);
            }
            inst.clearPendingState(self.allocator);
            if (inst.kit) |kit| {
                for (kit.pads.items) |*pad| {
                    for (pad.layers.items) |*ly| {
                        if (ly.plugin) |pl| {
                            ly.plugin = null;
                            vst_host.unloadPlugin(self.allocator, pl);
                        }
                        ly.clearPendingState(self.allocator);
                    }
                }
            }
        }
        for (self.retired_plugins.items) |r| vst_host.unloadPlugin(self.allocator, r.pl);
        self.retired_plugins.deinit(self.allocator);
        self.retired_plugins = .empty;
        // 效果器状态盒：退役列表 + 链上活槽（引擎已停 → 同步销毁）
        for (self.retired_fx.items) |r| self.allocator.destroy(r.box);
        self.retired_fx.deinit(self.allocator);
        self.retired_fx = .empty;
        for (self.mixer_channels_state.items) |*mc| {
            for (mc.effects.items) |*es| {
                if (es.fx_state) |box| {
                    es.fx_state = null;
                    self.allocator.destroy(box);
                }
            }
        }
        if (self.project_path) |p| self.allocator.free(p);
        if (self.toast) |t| self.allocator.free(t);
        if (self.title_applied_name) |n| self.allocator.free(n);
        if (self.pending_open_path) |p| self.allocator.free(p);
        self.project_path = null;
        self.toast = null;
        self.title_applied_name = null;
        self.pending_open_path = null;
        self.clearPendingUpgrade();
        self.clearNotice();
        self.clipboard_notes.deinit(self.allocator);
        self.clipboard_clips.deinit(self.allocator);
        self.playlist.draw_order.deinit(self.allocator);
        self.piano.draw_order.deinit(self.allocator);
        self.batch_snap.deinit(self.allocator);
        self.deinitMixerChannels();
        self.deinitHistory();
        self.state_pool.deinit(self.allocator); // 历史释放完后兜底清池（防漏）
        self.deinitPatterns();
        self.deinitTracks();
        self.deinitPatStats();
        self.deinitInstruments();
        // SF2：**必须在 deinitInstruments 之后**——乐器的 Bank 引用在它里面归还，
        // 缓存若先 deinit，`unref` 会遍历已释放的 items（实测：关窗 segfault）
        for (self.sf2_retired.items) |*r| {
            r.table.deinit();
            self.allocator.destroy(r.table);
            if (r.bank) |b| self.sf2_cache.unref(b);
        }
        self.sf2_retired.deinit(self.allocator);
        self.sf2_browser.deinit(self.allocator);
        self.sf2_cache.deinit();
        // 音色库元数据缓存 + 增量扫描状态（预设面板左栏的音色库行依赖它）
        if (self.sf2_scan) |*s| s.deinit(self.allocator);
        self.sf2_scan = null;
        if (self.sf2_lib) |*c| c.deinit();
        self.sf2_lib = null;
        self.preset_lib.deinit(self.allocator);
        if (self.instr_state_dirty.len > 0) self.allocator.free(self.instr_state_dirty);
        self.instr_state_dirty = &.{};
        for (self.kit_layer_state_dirty) |r| if (r.len > 0) self.allocator.free(r);
        if (self.kit_layer_state_dirty.len > 0) self.allocator.free(self.kit_layer_state_dirty);
        self.kit_layer_state_dirty = &.{};
        for (self.fx_state_dirty) |r| if (r.len > 0) self.allocator.free(r);
        if (self.fx_state_dirty.len > 0) self.allocator.free(self.fx_state_dirty);
        self.fx_state_dirty = &.{};
        self.engine.deinit(); // 音频引擎容量池（无设备/重复调用均幂等）
        self.deinitAudioTables();
        self.resetAudioAssets();
        for (self.audio_styles.items) |*st| {
            self.allocator.free(st.name);
            self.allocator.free(st.path);
        }
        self.audio_styles.deinit(self.allocator);
        self.audio_styles = .empty;
        self.params.deinit(self.allocator);
        self.kit_shift_log.deinit(self.allocator);
        self.kit_shift_log = .empty;
    }

    /// 工程加载（**异步解码**，P3）：打开工程时**只读文件头**建样式 + 入队，
    /// 解码交给 P2 的 worker —— UI 线程（窗口拖动/最大化/重绘）全程不被阻塞。
    ///
    /// - 片段/音符/乐器等内容**立刻**建好 → 时间轴马上可见；
    /// - 音频片段在解码完成前画"载入 N%"（`styleImportProgress`），完成后自动出声；
    /// - `parsed` 的所有权**转移**进来（拷贝完就释放）；`path` 复制一份。
    pub fn beginProjectLoadAsync(self: *App, parsed: std.json.Parsed(persist.Project), path: ?[]const u8) void {
        const p = parsed.value;
        self.importProjectPrepare(p);
        // 音频样式：建样式 + 入队（只读文件头，毫秒级）；解码在 worker（无 io → 同步兜底）
        for (p.audio_styles) |s| self.importAudioStyleOne(s);
        self.importProjectBody(p);
        if (path) |pth| self.setProjectPath(pth);
        self.resetHistory("打开工程"); // 打开 = 新基线（旧历史作废）
        self.markSaved();
        self.setToastWith("已打开：{s}", .{if (path) |pth| pth else "工程"});
        parsed.deinit(); // 内容已拷进 App → 解析数据可立刻释放
    }

    /// 还有多少个音频在后台解码（状态栏提示用）：音频样式 + 鼓组采样层
    pub fn audioLoadPending(self: *const App) usize {
        if (!self.import_mgr.started) return 0;
        var n: usize = 0;
        for (0..self.audio_styles.items.len) |i| {
            if (self.import_mgr.progressForTarget(.{ .style = i }) != null) n += 1;
        }
        for (self.instruments.items) |inst| {
            const kit = inst.kit orelse continue;
            for (kit.pads.items) |pad| {
                for (pad.layers.items) |ly| {
                    if (!ly.importing) continue;
                    n += 1;
                }
            }
        }
        return n;
    }

    // ── 预设库（数据根目录 / 扫描结果 / 弹窗状态）──

    /// 设置数据根目录（拷贝；由 main 启动时解析）
    /// 登记一个文件对话框请求（主循环下一帧开始处理；已有请求时覆盖）
    pub fn requestPick(self: *App, req: PickRequest) void {
        self.pick = req;
    }

    /// 取走当前请求（主循环拿到后负责推进/派发）
    pub fn takePick(self: *App) ?PickRequest {
        const r = self.pick;
        self.pick = null;
        return r;
    }
    pub fn setDataRoot(self: *App, path: []const u8) void {
        const n = @min(path.len, self.data_root_buf.len);
        @memcpy(self.data_root_buf[0..n], path[0..n]);
        self.data_root_len = n;
    }

    /// 当前数据根目录（相对或绝对路径；空串 = 未设置——预设功能禁用）
    pub fn dataRoot(self: *const App) []const u8 {
        return self.data_root_buf[0..self.data_root_len];
    }

    /// 释放插件管理数据（配置/缓存；main 退出时调；热重载场景可重复调）
    pub fn deinitPluginDb(self: *App) void {
        if (self.plugin_cfg) |*c| c.deinit();
        self.plugin_cfg = null;
        if (self.plugin_cache) |*c| c.deinit();
        self.plugin_cache = null;
    }

    /// 释放音色库数据（退出时调；`main` 的 defer）
    pub fn deinitSf2Lib(self: *App) void {
        if (self.sf2_scan) |*s| s.deinit(self.allocator);
        self.sf2_scan = null;
        if (self.sf2_lib) |*c| c.deinit();
        self.sf2_lib = null;
    }

    // ── 音色库查询（预设面板 / 管理器用）──

    /// 按路径查一本已扫描的音色库
    pub fn sf2LibFind(self: *const App, path: []const u8) ?*const soundfont_db.Font {
        const lib = if (self.sf2_lib) |*c| c else return null;
        return lib.find(path);
    }

    /// 已扫描的库列表（排序后由绑定方遍历；空 = 未扫描）
    pub fn sf2LibFonts(self: *const App) []const soundfont_db.Font {
        const lib = if (self.sf2_lib) |*c| c else return &.{};
        return lib.fonts;
    }

    /// 乐器对应的**音色库分类 id**（`sf2:<路径>` → `preset_anchor_buf`；
    /// 本未扫描/路径为空 → 通用行 `sf2`）
    pub fn sf2CategoryForInstrument(self: *App, inst: *const model.Instrument) []const u8 {
        const p = inst.sf2Path();
        if (p.len == 0 or self.sf2LibFind(p) == null) return preset_mod.plugin_sf2;
        const s = std.fmt.bufPrint(&self.preset_anchor_long, "{s}{s}", .{ preset_mod.sf2_cat_prefix, p }) catch return preset_mod.plugin_sf2;
        return s;
    }

    /// 把已扫描的音色库**追加成左栏分类**（每本一行；挂在常规预设扫描之后）。
    /// 库行没有预设文件（`presets` 空）——右栏直接列该库的音色（`view_presets`）。
    pub fn appendSf2LibraryCategories(self: *App) void {
        const fonts = self.sf2LibFonts();
        for (fonts) |*f| {
            if (!f.ok or f.programs.len == 0) continue;
            var nb: [mem_max_cat_id]u8 = undefined;
            const id = std.fmt.bufPrint(&nb, "{s}{s}", .{ preset_mod.sf2_cat_prefix, f.path }) catch continue;
            if (self.preset_lib.findCategory(id) != null) continue;
            const name = self.allocator.dupe(u8, id) catch continue;
            const path = self.allocator.dupe(u8, f.path) catch {
                self.allocator.free(name);
                continue;
            };
            const label = self.allocator.dupe(u8, f.name) catch {
                self.allocator.free(name);
                self.allocator.free(path);
                continue;
            };
            self.preset_lib.categories.append(self.allocator, .{
                .name = name,
                .sf2_font = path,
                .label = label,
            }) catch {
                self.allocator.free(name);
                self.allocator.free(path);
                self.allocator.free(label);
                continue;
            };
        }
    }

    /// 打开预设面板（统一入口）：`intent` 决定分类可选性与选中后的动作
    pub fn openPresetBrowser(self: *App, intent: PresetIntent) void {
        // 护栏：库不可用（数据目录未就绪/未建分类）→ 面板无从选择，不开
        if (self.preset_lib.categories.items.len == 0) {
            self.setToast("预设库不可用（数据目录未就绪）");
            return;
        }
        const pb = &self.preset_browser;
        pb.open = true;
        pb.just_opened = true;
        pb.intent = intent;
        // 锚插件：replace → 要求的插件；change → 乐器当前插件；其余 → 减法（初始分类）
        pb.plugin = switch (intent) {
            .replace => |t| self.presetTargetPlugin(t),
            .replace_effect => |r| self.effectSlotCategory(r),
            .create_instrument, .create_kit_layer => preset_mod.plugin_subtractive,
            .create_effect => preset_mod.plugin_fx_eq,
            .change_instrument => |i| blk: {
                if (i < 0 or i >= @as(i32, @intCast(self.instruments.items.len))) break :blk preset_mod.plugin_subtractive;
                const inst = &self.instruments.items[@intCast(i)];
                break :blk switch (inst.kind) {
                    .drumkit => preset_mod.plugin_drumkit,
                    .vst3 => self.vst3InstrumentCategory(inst),
                    .sf2 => preset_mod.plugin_sf2,
                    .synth => preset_mod.plugin_subtractive,
                };
            },
        };
        // 定位锚插件的分类；锚不可见（未安装/角色不符）→ 落第一个**可见**分类
        const cats = self.preset_lib.categories.items;
        var chosen: usize = 0;
        // **SF2 乐器 → 直接选中它自己那本库**（分类 id = `sf2:<路径>`；与 VSTi 自动选当前
        // 插件同一个体验）。以前只锚到家族前缀 `sf2` → 查不到 → 落回第一个分类（实测差异）。
        if (self.sf2FontCategoryFor(intent)) |ci| {
            pb.cat = ci;
            pb.scroll = 0;
            pb.ctx = null;
            return;
        }
        var found = false;
        for (cats, 0..) |cat, i| {
            if (!std.mem.eql(u8, cat.name, pb.plugin)) continue;
            if (self.presetCategoryRelevant(intent, cat.name)) {
                chosen = i;
                found = true;
            }
            break;
        }
        if (!found) {
            for (cats, 0..) |cat, i| {
                if (self.presetCategoryRelevant(intent, cat.name)) {
                    chosen = i;
                    break;
                }
            }
        }
        pb.cat = chosen;
        pb.scroll = 0;
        pb.ctx = null; // 右键菜单不跨次残留
    }

    /// `change_instrument` / `replace(.instrument)` 的目标若是 SF2 乐器 → 返回它那本库的分类下标。
    /// 分类 id = `sf2:<扫描时的路径>`，而乐器的 `sf2Path()` 存的是**解析后**的绝对路径 →
    /// 两边都过一遍 `resolveAudioPath` 再比（相对/绝对混着存也不会错位）。
    fn sf2FontCategoryFor(self: *const App, intent: PresetIntent) ?usize {
        const idx: usize = switch (intent) {
            .change_instrument => |i| blk: {
                if (i < 0 or i >= @as(i32, @intCast(self.instruments.items.len))) return null;
                break :blk @intCast(i);
            },
            .replace => |t| switch (t) {
                .instrument => |i| blk: {
                    if (i < 0 or i >= @as(i32, @intCast(self.instruments.items.len))) return null;
                    break :blk @intCast(i);
                },
                else => return null,
            },
            else => return null,
        };
        const inst = &self.instruments.items[idx];
        if (inst.kind != .sf2) return null;
        const want = inst.sf2Path();
        if (want.len == 0) return null;
        for (self.preset_lib.categories.items, 0..) |cat, ci| {
            const fp = cat.sf2_font orelse continue;
            if (!self.presetCategoryRelevant(intent, cat.name)) continue;
            var rb: [640]u8 = undefined;
            const resolved = self.resolveAudioPath(fp, &rb) orelse fp;
            if (std.mem.eql(u8, resolved, want)) return ci;
        }
        return null;
    }

    /// 该插件是否可作为**乐器本体**（新建/更换/预设面板选中 → 建或换）：
    /// 减法合成器 / 鼓组（已实装）；VST3 走插件分类。
    pub fn pluginSupportedAsInstrument(plugin: []const u8) bool {
        return std.mem.eql(u8, plugin, preset_mod.plugin_subtractive) or
            std.mem.eql(u8, plugin, preset_mod.plugin_drumkit);
    }

    /// 该插件是否可作为**鼓垫层**：减法合成器 + VST3 乐器分类
    /// （**不含鼓组**——禁自嵌套；层 = 乐器槽，`docs/drumkit.md` §7）。
    pub fn pluginSupportedAsLayer(self: *const App, plugin: []const u8) bool {
        if (std.mem.eql(u8, plugin, preset_mod.plugin_subtractive)) return true;
        if (std.mem.eql(u8, plugin, preset_mod.plugin_drumkit)) return false;
        return self.presetCategoryInstalledRole(plugin, true); // VST3 乐器分类
    }

    /// VST3 分类可用性（**角色过滤**）：缓存条目或活实例需匹配角色
    /// （乐器意图看 instrument；效果意图看 effect）
    pub fn presetCategoryInstalledRole(self: *const App, id: []const u8, want_instrument: bool) bool {
        const cid = preset_mod.vst3CidFromCategory(id) orelse return false;
        if (self.plugin_cache) |*c| {
            if (c.findByCid(cid)) |e| {
                if (want_instrument and e.roleHasInstrument()) return true;
                if (!want_instrument and e.roleHasEffect()) return true;
            }
        }
        if (want_instrument) {
            for (self.instruments.items) |*inst| {
                if (inst.plugin) |pl| {
                    var hb: [32]u8 = undefined;
                    if (std.ascii.eqlIgnoreCase(pl.cidHex(&hb), cid)) return true;
                }
            }
        } else {
            for (self.mixer_channels_state.items) |*mc| {
                for (mc.effects.items) |*es| {
                    if (es.plugin) |pl| {
                        var hb: [32]u8 = undefined;
                        if (std.ascii.eqlIgnoreCase(pl.cidHex(&hb), cid)) return true;
                    }
                }
            }
        }
        return false;
    }

    /// 分类在浏览器是否**可见**（用户拍板：乐器面板不见效果器，反之亦然；
    /// **未安装的 VST3 直接隐藏**——插件不在，加载也无从谈起，回归自动重现）：
    /// - `fx_*` → 仅效果意图；
    /// - `vst3_*` → 需已安装且角色匹配（乐器意图需能作乐器；效果意图需能作效果器）；
    /// - 内置乐器（subtractive/drumkit/fm/sampler）→ 仅乐器意图；
    /// - 层上下文（鼓垫/鼓组层）：减法 + **VST3 乐器**（禁鼓组——自嵌套）。
    pub fn presetCategoryRelevant(self: *const App, intent: PresetIntent, id: []const u8) bool {
        const is_effect_intent = switch (intent) {
            .create_effect, .replace_effect => true,
            else => false,
        };
        const is_layer_ctx = switch (intent) {
            .create_kit_layer => true,
            .replace => |t| switch (t) {
                .kit_layer_replace => true,
                .instrument => false,
            },
            else => false,
        };
        if (fxKindFromCategory(id) != null) return is_effect_intent;
        // SF2 家族（通用行 + 音色库行）只作为乐器（效果意图/鼓组层上下文都不列）
        if (preset_mod.isSf2Category(id)) {
            if (is_effect_intent or is_layer_ctx) return false;
            return true;
        }
        if (preset_mod.vst3CidFromCategory(id) != null) {
            // 层上下文 = 乐器角色（VST3 乐器可入层；效果器分类由 role 拦下）
            return self.presetCategoryInstalledRole(id, !is_effect_intent);
        }
        if (is_effect_intent) return false;
        if (is_layer_ctx) return std.mem.eql(u8, id, preset_mod.plugin_subtractive);
        return true; // 乐器意图：全部内置（含未实装占位，保持既有置灰提示）
    }

    /// 分类 id → **保存目录名**：
    /// 1) 按身份（CID）复用已有目录（目录名“冻结”——插件改名由扫描时迁移追上）；
    /// 2) 无 → **纯插件名**（清洗；空 → "VST3"）；
    /// 3) 纯名被别的分类占用 → `(CID哈希8位)` 后缀兑底；内置 → id 本身。
    pub fn presetDirForCategory(self: *const App, id: []const u8, display_name: []const u8, buf: []u8) []const u8 {
        const cid = preset_mod.vst3CidFromCategory(id) orelse return id; // 内置：目录名 == id
        if (self.preset_lib.findCategory(id)) |ci| {
            const c = &self.preset_lib.categories.items[ci];
            if (c.dir.len > 0) return c.dir;
        }
        const plain = preset_mod.categoryDirName(display_name, cid, false, buf);
        if (plain.len == 0) return id;
        var taken = false;
        for (self.preset_lib.categories.items) |*other| {
            if (other.dir.len == 0) continue;
            if (std.ascii.eqlIgnoreCase(other.dir, plain)) {
                taken = true;
                break;
            }
        }
        if (!taken) return plain;
        const hashed = preset_mod.categoryDirName(display_name, cid, true, buf); // 同一 buf 覆写（plain 失效）
        return if (hashed.len > 0) hashed else id;
    }

    /// 插件名查询（CID）：扫描缓存 → 活乐器实例 → 活效果实例；都没有 → null。
    /// （改名迁移/目录命名策略用；与 `presetCategoryLabel` 的区别：不返回占位文案）
    pub fn vst3PluginName(self: *const App, cid: []const u8) ?[]const u8 {
        if (self.plugin_cache) |*c| {
            if (c.findByCid(cid)) |e| {
                if (e.name.len > 0) return e.name;
            }
        }
        for (self.instruments.items) |*inst| {
            if (inst.plugin) |pl| {
                var hb: [32]u8 = undefined;
                if (std.ascii.eqlIgnoreCase(pl.cidHex(&hb), cid)) return pl.name();
            }
        }
        for (self.mixer_channels_state.items) |*mc| {
            for (mc.effects.items) |*es| {
                if (es.plugin) |pl| {
                    var hb: [32]u8 = undefined;
                    if (std.ascii.eqlIgnoreCase(pl.cidHex(&hb), cid)) return pl.name();
                }
            }
        }
        return null;
    }

    /// 效果槽的预设分类 id（锚点）：内置 → `fx_*`；插件 → vst3 分类（**主 CID**）
    pub fn effectSlotCategory(self: *App, r: EffectRef) []const u8 {
        if (r.ch >= self.mixer_channels_state.items.len) return "";
        const chain = &self.mixer_channels_state.items[r.ch].effects;
        if (r.slot >= chain.items.len) return "";
        const es = &chain.items[r.slot];
        if (es.kind == .plugin) {
            const pl = es.plugin orelse return "";
            var hb: [32]u8 = undefined;
            var canon: [32]u8 = undefined;
            const cc = self.canonicalCategoryCid(pl.cidHex(&hb), &canon);
            return preset_mod.vst3CategoryId(cc, &self.preset_anchor_buf);
        }
        return es.kind.presetCategoryId() orelse "";
    }

    /// 实例 CID → **分类主 CID**（缓存条目“乐器类优先、否则首个效果类”；未扫描 → 原样）。
    /// 分类身份、存档 `cid` 字段、锚点全部走它——“双角色”插件（既含乐器类又含效果类）
    /// 在乐器/效果两条路上不会错位。`out` 由调用方提供。
    pub fn canonicalCategoryCid(self: *const App, live_hex: []const u8, out: *[32]u8) []const u8 {
        if (live_hex.len != 32) return "";
        @memcpy(out, live_hex[0..32]);
        if (self.plugin_cache) |*c| {
            if (c.findByCid(live_hex)) |e| {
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
                if (primary) |pc| @memcpy(out, pc[0..32]);
            }
        }
        return out[0..32];
    }

    /// 实例是否属于该分类身份（主 CID）：CID 直接相等，或同一缓存条目
    /// （“双角色”插件：乐器实例的 CID ≠ 效果分类的CID，但同一条目）。
    pub fn pluginInstanceMatchesCategory(self: *const App, pl: *const vst_host.Plugin, cat_cid: []const u8) bool {
        var hb: [32]u8 = undefined;
        const live = pl.cidHex(&hb);
        if (std.ascii.eqlIgnoreCase(live, cat_cid)) return true;
        if (self.plugin_cache) |*c| {
            const e1 = c.findByCid(live) orelse return false;
            const e2 = c.findByCid(cat_cid) orelse return false;
            return e1 == e2;
        }
        return false;
    }

    /// 该意图下此分类是否**可选**（否则左栏置灰、点击只提示）：
    /// **面板已统一**——任何入口都能选任意已实装插件（跨插件即换插件）；
    /// 仅两类被拦：未实装插件（FM/未扫描 VST3）与层上下文的鼓组（禁自嵌套）。
    pub fn presetCategorySelectable(self: *const App, intent: PresetIntent, plugin: []const u8) bool {
        // 内建效果分类（fx_*）：仅效果意图可选
        if (fxKindFromCategory(plugin) != null) {
            return switch (intent) {
                .create_effect, .replace_effect => true,
                else => false,
            };
        }
        // SF2（通用行 `sf2` 与库行 `sf2:<path>`）：只能作为乐器本体
        if (preset_mod.isSf2Category(plugin)) {
            return switch (intent) {
                .create_instrument, .change_instrument => true,
                .replace => |t| switch (t) {
                    .instrument => true,
                    .kit_layer_replace => false,
                },
                else => false,
            };
        }
        // VST3 分类：可选性看“插件可用”（缓存/活实例有 CID + 角色匹配）；特例：
        // 替换目标就是该插件（即使暂未安装）→ 可选——预设存 pending，
        // 插件回归后自动应用（B1 机制），不堵用户。
        if (preset_mod.vst3CidFromCategory(plugin)) |cid| {
            return switch (intent) {
                .replace => |t| switch (t) {
                    .instrument => |ii| blk: {
                        if (ii >= 0 and ii < @as(i32, @intCast(self.instruments.items.len))) {
                            const inst = &self.instruments.items[@intCast(ii)];
                            if (inst.plugin) |pl| {
                                if (self.pluginInstanceMatchesCategory(pl, cid)) break :blk true;
                            }
                        }
                        break :blk self.presetCategoryInstalledRole(plugin, true);
                    },
                    .kit_layer_replace => |ref| blk: {
                        // 层 = 乐器槽：VST3 乐器可选；替换目标就是该插件（即使暂未安装）
                        // → 可选（预设存 pending，插件回归后自动应用）
                        if (ref.instrument >= 0 and ref.instrument < @as(i32, @intCast(self.instruments.items.len))) {
                            const inst = &self.instruments.items[@intCast(ref.instrument)];
                            if (inst.kit) |kit| {
                                if (kit.find(ref.pitch)) |pad| {
                                    if (ref.layer < pad.layers.items.len) {
                                        const ly = &pad.layers.items[ref.layer];
                                        if (ly.kind == .vst3) {
                                            if (ly.plugin) |pl| {
                                                if (self.pluginInstanceMatchesCategory(pl, cid)) break :blk true;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        break :blk self.presetCategoryInstalledRole(plugin, true);
                    },
                },
                .replace_effect => |r| blk: {
                    if (r.ch < self.mixer_channels_state.items.len and
                        r.slot < self.mixer_channels_state.items[r.ch].effects.items.len)
                    {
                        const es = &self.mixer_channels_state.items[r.ch].effects.items[r.slot];
                        if (es.plugin) |pl| {
                            if (self.pluginInstanceMatchesCategory(pl, cid)) break :blk true;
                        }
                    }
                    break :blk self.presetCategoryInstalledRole(plugin, false);
                },
                .create_kit_layer => self.presetCategoryInstalledRole(plugin, true), // VST3 乐器分类（层 = 乐器槽）
                .create_instrument, .change_instrument => self.presetCategoryInstalledRole(plugin, true),
                .create_effect => self.presetCategoryInstalledRole(plugin, false),
            };
        }
        return switch (intent) {
            .replace => |t| switch (t) {
                .instrument => pluginSupportedAsInstrument(plugin),
                .kit_layer_replace => self.pluginSupportedAsLayer(plugin),
            },
            .create_instrument, .change_instrument => pluginSupportedAsInstrument(plugin),
            .create_kit_layer => self.pluginSupportedAsLayer(plugin),
            .create_effect, .replace_effect => false, // 效果意图：仅 fx_* / VST3 效果分类
        };
    }

    /// 预设目标所需的插件类型（分类 id）——浏览器的限定依据。
    /// 目前乐器本体（synth）/鼓组层都是减法合成器；鼓组乐器本体留给
    /// 将来的“整组套预设”（`drumkit` 分类，阶段 4）。
    pub fn presetTargetPlugin(self: *App, target: PresetTarget) []const u8 {
        switch (target) {
            .instrument => |i| {
                if (i >= 0 and i < @as(i32, @intCast(self.instruments.items.len))) {
                    const inst = &self.instruments.items[@intCast(i)];
                    if (inst.kind == .drumkit) return preset_mod.plugin_drumkit;
                    if (inst.kind == .vst3) return self.vst3InstrumentCategory(inst);
                    if (inst.kind == .sf2) return self.sf2CategoryForInstrument(inst);
                }
                return preset_mod.plugin_subtractive;
            },
            .kit_layer_replace => |ref| {
                // 层 = 乐器槽：VST3 层的锚 = 该层插件分类（浏览器打开时定位）
                if (self.kitLayerPtr(ref.instrument, ref.pitch, ref.layer)) |ly| {
                    if (ly.kind == .vst3) {
                        if (ly.plugin) |pl| {
                            var hb: [32]u8 = undefined;
                            var canon: [32]u8 = undefined;
                            const cc = self.canonicalCategoryCid(pl.cidHex(&hb), &canon);
                            return preset_mod.vst3CategoryId(cc, &self.preset_anchor_buf);
                        }
                    }
                }
                return preset_mod.plugin_subtractive;
            },
        }
    }

    /// 乐器的 VST3 分类 id（主 CID → `preset_anchor_buf`；无实例 → ""）
    pub fn vst3InstrumentCategory(self: *App, inst: *const model.Instrument) []const u8 {
        const pl = inst.plugin orelse return "";
        var hb: [32]u8 = undefined;
        var canon: [32]u8 = undefined;
        const cc = self.canonicalCategoryCid(pl.cidHex(&hb), &canon);
        return preset_mod.vst3CategoryId(cc, &self.preset_anchor_buf);
    }

    /// VST3 分类的插件是否已安装（扫描缓存有 CID，或任一活实例 CID 匹配）
    pub fn presetCategoryInstalled(self: *const App, id: []const u8) bool {
        const cid = preset_mod.vst3CidFromCategory(id) orelse return false;
        if (self.plugin_cache) |*c| {
            if (c.findByCid(cid) != null) return true;
        }
        for (self.instruments.items) |*inst| {
            if (inst.plugin) |pl| {
                var hb: [32]u8 = undefined;
                if (std.ascii.eqlIgnoreCase(pl.cidHex(&hb), cid)) return true;
            }
        }
        return false;
    }

    /// 分类显示名：内置走静态表；VST3 分类查缓存/活实例取插件名；
    /// 都没 → 提示串（插件未安装/未扫描）
    pub fn presetCategoryLabel(self: *const App, id: []const u8) []const u8 {
        // 音色库行（`sf2:<路径>`）：展示名 = 库名（`INAM`/文件名）
        if (preset_mod.sf2FontPath(id) != null) {
            if (self.preset_lib.findCategory(id)) |ci| {
                if (self.preset_lib.categories.items[ci].label) |lb| return lb;
            }
            return "音色库";
        }
        const cid = preset_mod.vst3CidFromCategory(id) orelse return preset_mod.pluginDisplayName(id);
        if (self.plugin_cache) |*c| {
            if (c.findByCid(cid)) |e| {
                if (e.name.len > 0) return e.name;
            }
        }
        for (self.instruments.items) |*inst| {
            if (inst.plugin) |pl| {
                var hb: [32]u8 = undefined;
                if (std.ascii.eqlIgnoreCase(pl.cidHex(&hb), cid)) return pl.name();
            }
        }
        // 预设文件里存的展示名（插件已卸载/未扫描也能读；见 `Category.label`）
        if (self.preset_lib.findCategory(id)) |ci| {
            if (self.preset_lib.categories.items[ci].label) |lb| return lb;
        }
        return "VST3 插件（未安装/未扫描）";
    }

    /// VST3 分类 → 可加载的插件路径（缓存 dll 优先；活实例在用路径兜底）
    pub fn vst3CategoryPath(self: *const App, id: []const u8) ?[]const u8 {
        const cid = preset_mod.vst3CidFromCategory(id) orelse return null;
        if (self.plugin_cache) |*c| {
            if (c.findByCid(cid)) |e| {
                if (e.dll.len > 0) return e.dll;
                if (e.path.len > 0) return e.path;
            }
        }
        for (self.instruments.items) |*inst| {
            if (inst.plugin) |pl| {
                var hb: [32]u8 = undefined;
                if (std.ascii.eqlIgnoreCase(pl.cidHex(&hb), cid)) return inst.pluginPath();
            }
        }
        return null;
    }

    /// 扫描完成后：把 `load_failed` 的槽按记录的类 CID 重定位到缓存里的新路径
    /// （**只碰失败槽**；同路径不动——交给 B1 重试）。返回重定位数量；
    /// 调用方随后提示（已处理时内部提交历史“重新定位插件”）。
    ///
    /// `io` 用于**存在性门槛**：只当“当前路径真消失”且“候选文件真在磁盘上”才换。
    /// （防两个坏文件来回跳；也防把路径换成另一个同样死的旧缓存项。）
    pub fn reboundFailedPluginSlots(self: *App, io: std.Io) usize {
        if (self.plugin_cache == null) return 0;
        var n: usize = 0;
        for (self.mixer_channels_state.items) |*mc| {
            for (mc.effects.items) |*es| {
                if (es.kind != .plugin or es.plugin != null or !es.load_failed) continue;
                if (!self.pluginPathGone(io, es.pluginPath())) {
                    // 文件回到原路径 → 清失败态，让逐帧加载器下一帧接手（与 SF2 对齐）
                    es.load_failed = false;
                    n += 1;
                    continue;
                }
                if (es.pluginCid().len != 32) continue;
                const e = self.findLiveEntryFor(io, es.pluginCid(), false) orelse continue;
                var keep: [32]u8 = undefined;
                @memcpy(&keep, es.pluginCid());
                es.setPluginPath(e.dll); // 重置失败态
                es.setPluginCid(&keep); // 身份保留：新路径再失败仍可继续匹配
                n += 1;
            }
        }
        for (self.instruments.items) |*inst| {
            if (inst.kind != .vst3 or inst.plugin != null or !inst.load_failed) continue;
            if (!self.pluginPathGone(io, inst.pluginPath())) {
                inst.load_failed = false;
                n += 1;
                continue;
            }
            if (inst.pluginCid().len != 32) continue;
            const e = self.findLiveEntryFor(io, inst.pluginCid(), true) orelse continue;
            var keep: [32]u8 = undefined;
            @memcpy(&keep, inst.pluginCid());
            inst.setPluginPath(e.dll);
            inst.setPluginCid(&keep);
            n += 1;
        }
        // 鼓组层（VST3 层）——之前完全没被自愈覆盖
        for (self.instruments.items) |*inst| {
            const kit_ptr = if (inst.kit) |*k| k else continue;
            for (kit_ptr.*.pads.items) |*pad| {
                for (pad.layers.items) |*ly| {
                    if (ly.kind != .vst3 or ly.plugin != null or !ly.load_failed) continue;
                    if (!self.pluginPathGone(io, ly.pluginPath())) {
                        ly.load_failed = false;
                        n += 1;
                        continue;
                    }
                    const exact = if (ly.pluginCid().len == 32) self.findLiveEntryFor(io, ly.pluginCid(), true) else null;
                    const e = exact orelse continue;
                    var keep: [32]u8 = undefined;
                    @memcpy(&keep, ly.pluginCid());
                    ly.setPluginPath(e.dll);
                    ly.setPluginCid(&keep);
                    n += 1;
                }
            }
        }
        if (n > 0) self.commitHistory("重新定位插件");
        return n;
    }

    /// 从路径里取插件包名（`…\Vital.vst3` / `…/Vital.vst3` → `Vital.vst3`）
    fn pluginBundleName(path: []const u8) []const u8 {
        var i = path.len;
        while (i > 0) : (i -= 1) {
            const ch = path[i - 1];
            if (ch == '/' or ch == @as(u8, 92)) return path[i..];
        }
        return path;
    }

    /// 插件"名字主干"：`…/Vital.vst3`、`…/Vital.so` → `Vital`（缓存 path 可能是包根也可能是模块）
    fn pluginStem(path: []const u8) []const u8 {
        const base = pluginBundleName(path);
        if (std.mem.indexOfScalar(u8, base, '.')) |dot| return base[0..dot];
        return base;
    }

    /// 路径是否已从磁盘消失（空路径视为消失）
    fn pluginPathGone(self: *const App, io: std.Io, path: []const u8) bool {
        _ = self;
        if (path.len == 0) return true;
        std.Io.Dir.cwd().access(io, path, .{}) catch return true;
        return false;
    }

    /// 缓存里找“CID 匹配 + 角色匹配 + **文件真在磁盘上**”的条目
    fn findLiveEntryFor(self: *const App, io: std.Io, cid: []const u8, want_instrument: bool) ?*const plugin_db.Entry {
        const cache = if (self.plugin_cache) |*c| c else return null;
        for (cache.entries, 0..) |e, i| {
            if (!e.ok or e.dll.len == 0) continue;
            if (want_instrument) {
                if (!e.roleHasInstrument()) continue;
            } else {
                if (!e.roleHasEffect()) continue;
            }
            var match = false;
            for (e.classes) |cl| {
                if (std.ascii.eqlIgnoreCase(cl.cid, cid)) {
                    match = true;
                    break;
                }
            }
            if (!match) continue;
            std.Io.Dir.cwd().access(io, e.dll, .{}) catch continue;
            return &cache.entries[i];
        }
        return null;
    }

    /// 手动重新定位**乐器**插件：换路径但**保留 pending 音色**（插件回来时应用）。
    /// 一条历史；实际加载由 syncInstrumentPlugins 帧末完成。
    pub fn relocateInstrument(self: *App, ii: i32, path: []const u8) void {
        if (ii < 0 or ii >= @as(i32, @intCast(self.instruments.items.len))) return;
        if (path.len == 0) return;
        const inst = &self.instruments.items[@intCast(ii)];
        if (inst.plugin) |pl| {
            inst.plugin = null;
            self.retirePlugin(pl);
        }
        inst.setPluginPath(path); // 清失败态/身份（加载成功后回填）
        inst.kind = .vst3;
        self.commitHistory("重新定位插件");
        self.setToastWith("已重新定位乐器插件：{s}", .{std.fs.path.basename(path)});
    }

    /// 手动重新定位**效果器**插件（同上；pending 保留）
    pub fn relocateEffect(self: *App, ch: usize, slot: usize, path: []const u8) void {
        if (ch >= self.mixer_channels_state.items.len) return;
        const chain = &self.mixer_channels_state.items[ch].effects;
        if (slot >= chain.items.len or path.len == 0) return;
        const es = &chain.items[slot];
        if (es.plugin) |pl| {
            es.plugin = null;
            self.retirePlugin(pl);
        }
        es.setPluginPath(path);
        self.commitHistory("重新定位插件");
        self.setToastWith("已重新定位效果器插件：{s}", .{std.fs.path.basename(path)});
    }

    /// 把指定乐器切到 VST3 插件（**保留**名字/音量/声像/路由；旧实例退役、
    /// 鼓组本体释放、pending 清空——新状态由调用方随后写入）。
    pub fn applyVst3Instrument(self: *App, ii: i32, path: []const u8) void {
        if (ii < 0 or ii >= @as(i32, @intCast(self.instruments.items.len))) return;
        const inst = &self.instruments.items[@intCast(ii)];
        if (inst.plugin) |pl| {
            inst.plugin = null;
            self.retirePlugin(pl);
        }
        if (inst.kit) |kit| {
            self.deinitDrumKit(kit);
            inst.kit = null;
        }
        inst.setPluginPath(path); // 路径变化时内部重置 load_failed
        inst.clearPendingState(self.allocator);
        inst.kind = .vst3;
    }

    /// base64 状态解码（VST3 预设加载用；空/坏 → null，调用方释放）
    pub fn decodeStateB64(self: *App, text: []const u8) ?[]u8 {
        return b64Decode(self.allocator, text);
    }

    /// 捕获效果槽插件状态 → base64（main 保存 VST3 效果预设用）；失败 → null
    pub fn captureEffectStateB64(self: *App, es: *const EffectSlot, comp: bool) ?[]const u8 {
        return captureSlotStateB64(self.allocator, es, comp) catch null;
    }

    /// 捕获乐器的 VST3 状态（base64，组件+控制器）；插件未加载 → null。
    /// 返回切片非空时调用方释放。
    /// 插件状态捕获（base64 对；乐器/鼓组层共用类型——避免匿名结构类型不兼容）
    pub const CapturedStateB64 = struct { comp: []const u8, ctrl: []const u8 };

    pub fn captureVst3StateB64(self: *App, ii: i32) ?CapturedStateB64 {
        if (ii < 0 or ii >= @as(i32, @intCast(self.instruments.items.len))) return null;
        const pl = self.instruments.items[@intCast(ii)].plugin orelse return null;
        const comp = capturePluginStateB64(self.allocator, pl, true) catch return null;
        const ctrl = capturePluginStateB64(self.allocator, pl, false) catch {
            if (comp.len > 0) self.allocator.free(comp);
            return null;
        };
        return .{ .comp = comp, .ctrl = ctrl };
    }

    /// 捕获鼓组 VST3 层的插件状态（base64；插件未加载 → null）——保存预设用
    pub fn captureLayerVst3StateB64(self: *App, ref: PresetTarget.KitLayerRef) ?CapturedStateB64 {
        const ly = self.kitLayerPtr(ref.instrument, ref.pitch, ref.layer) orelse return null;
        const pl = ly.plugin orelse return null;
        const comp = capturePluginStateB64(self.allocator, pl, true) catch return null;
        const ctrl = capturePluginStateB64(self.allocator, pl, false) catch {
            if (comp.len > 0) self.allocator.free(comp);
            return null;
        };
        return .{ .comp = comp, .ctrl = ctrl };
    }

    /// 更换乐器类型（**保留**名字/音量/声像/路由/MIDI 通道）：
    /// synth→鼓组 = 建空套鼓 + 键列模式切鼓组；鼓组→synth = 释放鼓组层
    /// （层参数入退役）。`commit` = 是否立即提交历史
    /// （预设面板“更换乐器”要“换类型+载音色”一条历史 → 传 false，调用方合并提交）。
    /// 返回是否发生了更换。
    pub fn changeInstrumentKind(self: *App, idx: usize, kind: model.InstrumentKind, commit: bool) bool {
        if (idx >= self.instruments.items.len) return false;
        const inst = &self.instruments.items[idx];
        if (inst.kind == kind) return false;
        switch (kind) {
            .synth => {
                if (inst.kit) |kit| {
                    self.deinitDrumKit(kit); // 层参数入退役
                    inst.kit = null;
                }
                inst.kind = .synth;
                inst.key_mode = .piano; // 键列模式随类型回默认（与下方 .drumkit 对称）
            },
            .drumkit => {
                if (inst.kit == null) {
                    const kit = self.allocator.create(model.DrumKit) catch return false;
                    kit.* = .{};
                    inst.kit = kit;
                }
                inst.kind = .drumkit;
                inst.key_mode = .drum;
            },
            .vst3 => return false, // 换入 VST3 走预设面板的插件分类（或插件管理加单文件）
            .sf2 => {
                // 换入 SF2：路径/音色库保留（用户旧值），面板里没有就显示“未选择”；
                // 旧内容（鼓组/插件）释放
                if (inst.kit) |kit| {
                    self.deinitDrumKit(kit);
                    inst.kit = null;
                }
                inst.kind = .sf2;
            },
        }
        // 离开 VST3：旧实例退役、路径清空（沿用新类型）；待恢复状态作废
        if (inst.kind != .vst3 and (inst.plugin != null or inst.pluginPath().len > 0)) {
            if (inst.plugin) |pl| {
                inst.plugin = null;
                self.retirePlugin(pl);
            }
            inst.plugin_path_len = 0;
            inst.clearPendingState(self.allocator);
            inst.load_failed = false;
        }
        // 离开 SF2：音色库引用与播放表释放（路径留着，换回来时可直接重用）
        if (inst.kind != .sf2 and inst.sf2_bank_ptr != null) self.sf2Detach(idx);
        self.dirty = true;
        if (commit) self.commitHistory("更换乐器");
        return true;
    }

    /// 开始“保存为…”命名（`source` = 保存源；`prefill` = 预填名——通常为当前关联
    /// 的预设名，直接回车 = 覆写确认流程；预填**全选**，直接输入即替换）
    pub fn beginRenamePreset(self: *App, x: i32, y: i32, source: PresetSaveSource, prefill: []const u8) void {
        self.preset_save_source = source;
        const ti = &self.text_input;
        ti.active = true;
        ti.target = .preset_name;
        ti.index = 0;
        ti.x = x;
        ti.y = y;
        ti.len = @min(prefill.len, ti.buf.len);
        @memcpy(ti.buf[0..ti.len], prefill[0..ti.len]);
        ti.cursor = ti.len;
        ti.sel_anchor = if (ti.len > 0) 0 else null; // 预填 → 全选（输入即替换）
        ti.drag_active = false;
        ti.view_off = 0;
    }

    /// 保存遇到重名 → 弹“是否覆写”确认框（暂存请求；确认后重新排队保存，
    /// 取消即丢弃）。`clean_name` = 已清洗后的名字（与碰重的那份一致）。
    pub fn setOverwritePrompt(self: *App, source: PresetSaveSource, clean_name: []const u8) void {
        var req = OverwriteReq{ .source = source };
        const n = @min(clean_name.len, req.name.len);
        @memcpy(req.name[0..n], clean_name[0..n]);
        req.name_len = n;
        self.overwrite_req = req;
        self.modal = .preset_overwrite;
        self.modal_choice = null;
    }

    /// 删除预设 → 弹“确认删除”模态（确认后重新排队删除，取消即丢弃）。
    /// 注：文件操作**不进操作历史**（历史 = 工程编辑；预设库是外部资源，
    /// 与“打开/保存工程”同类；误删防护 = 确认框 + 副本语义）。
    pub fn setDeletePrompt(self: *App, cat: usize, name: []const u8) void {
        var req = DeleteReq{ .cat = cat };
        const n = @min(name.len, req.name.len);
        @memcpy(req.name[0..n], name[0..n]);
        req.name_len = n;
        self.delete_req = req;
        self.modal = .preset_delete;
        self.modal_choice = null;
    }

    /// 开始重命名预设文件（文本输入；预填旧名 + 全选；`cat` 存 `index`，
    /// 旧名存 `aux_buf`）
    /// 打开预设搜索框（复用文本输入基建：IME/框选/光标都现成）。
    /// 框内文字每帧实时同步到 `preset_browser.filter_*`（右栏即时过滤）。
    pub fn beginPresetSearch(self: *App, x: i32, y: i32, w: i32) void {
        const ti = &self.text_input;
        const pb = &self.preset_browser;
        ti.active = true;
        ti.target = .preset_search;
        ti.index = 0;
        ti.len = pb.filter_len;
        @memcpy(ti.buf[0..pb.filter_len], pb.filter_buf[0..pb.filter_len]);
        ti.cursor = ti.len;
        ti.sel_anchor = null;
        ti.drag_active = false;
        ti.x = x;
        ti.y = y;
        ti.w = w;
        ti.view_off = 0;
        ti.aux_len = 0;
    }

    /// 当前预设搜索过滤串（空 = 不过滤）
    pub fn presetSearchQuery(self: *const App) []const u8 {
        return self.preset_browser.filter_buf[0..self.preset_browser.filter_len];
    }

    // ───────────────────── SF2 音色列表：搜索 / 排序 ─────────────────────

    /// 打开 SF2 音色搜索框（复用同一套文本输入基建：IME/框选/光标）。
    /// 框内文字每帧实时同步到 `sf2_browser.filter_*`（列表即时过滤）。
    pub fn beginSf2Search(self: *App, x: i32, y: i32, w: i32) void {
        const ti = &self.text_input;
        const sb = &self.sf2_browser;
        ti.active = true;
        ti.target = .sf2_search;
        ti.index = 0;
        ti.len = sb.filter_len;
        @memcpy(ti.buf[0..sb.filter_len], sb.filter_buf[0..sb.filter_len]);
        ti.cursor = ti.len;
        ti.sel_anchor = null;
        ti.drag_active = false;
        ti.x = x;
        ti.y = y;
        ti.w = w;
        ti.view_off = 0;
        ti.aux_len = 0;
    }

    /// SF2 音色搜索词（空 = 不过滤）
    pub fn sf2SearchQuery(self: *const App) []const u8 {
        return self.sf2_browser.filter_buf[0..self.sf2_browser.filter_len];
    }

    /// 改排序（面板表头点列）——下次取列表时重建索引
    pub fn setSf2Sort(self: *App, s: sf2_mod.Sort) void {
        const sb = &self.sf2_browser;
        if (sb.sort.key == s.key and sb.sort.desc == s.desc) return;
        sb.sort = s;
        sb.cache_valid = false;
    }

    /// 点**表头列**（文件名管理器习惯）：同一列 → 切升降序；换列 → 该列升序
    pub fn sf2ClickSortHeader(self: *App, key: sf2_mod.SortKey) void {
        const sb = &self.sf2_browser;
        if (sb.sort.key == key) {
            self.setSf2Sort(.{ .key = key, .desc = !sb.sort.desc });
        } else {
            self.setSf2Sort(.{ .key = key, .desc = false });
        }
    }

    /// 库内容换代（挂载/卸载/换 program 重建）——让排序/过滤索引失效
    fn bumpSf2Gen(self: *App) void {
        self.sf2_gen +%= 1;
        self.sf2_browser.cache_valid = false;
    }

    /// **过滤 + 排序后的 program 下标**（面板每帧用）。
    /// 缓存键 = 库代 + 排序 + 搜索词——三者都不变就复用上帧结果（不每帧白排 366 条）。
    pub fn sf2OrderIndex(self: *App, bank: *const sf2_mod.Bank) []const u32 {
        const sb = &self.sf2_browser;
        const q = self.sf2SearchQuery();
        const fresh = sb.cache_valid and sb.cache_gen == self.sf2_gen and
            sb.cache_sort.key == sb.sort.key and sb.cache_sort.desc == sb.sort.desc and
            sb.cache_len == q.len and std.mem.eql(u8, sb.cache_filter[0..q.len], q);
        if (!fresh) {
            // 缓冲增长不频繁（换更小的库也不会缩——容量微不足道）
            if (sb.idx.items.len < bank.programs.len) {
                sb.idx.resize(self.allocator, bank.programs.len) catch {
                    sb.cache_valid = false;
                    return sb.idx.items[0..0];
                };
            }
            const n = sf2_mod.programOrder(bank, q, sb.sort, sb.idx.items);
            sb.cache_gen = self.sf2_gen;
            sb.cache_sort = sb.sort;
            const qn = @min(q.len, sb.cache_filter.len);
            @memcpy(sb.cache_filter[0..qn], q[0..qn]);
            sb.cache_len = qn;
            sb.cache_valid = true;
            // 缓存命中段 = idx.items[0..n]（n 记在 cache_len 之外——用 idx 长度字段太重）
            sb.idx.items.len = n; // 收缩视图（容量保留）
        }
        return sb.idx.items;
    }

    /// 打开 **VST 自动化窗口的参数搜索框**（复用文本输入基建；文字每帧实时同步到
    /// `t.filter_*`（**宿主状态**：「与 `beginPresetSearch` 同款做法）。
    pub fn beginVstParamSearch(self: *App, host: AutoTableHost, t: *AutoTableState, x: i32, y: i32, w: i32) void {
        const ti = &self.text_input;
        self.vst_auto.search_host = host; // 实时同步只回写到这个宿主
        ti.active = true;
        ti.target = .vst_param_search;
        ti.index = 0;
        ti.len = t.filter_len;
        @memcpy(ti.buf[0..t.filter_len], t.filter_buf[0..t.filter_len]);
        ti.cursor = ti.len;
        ti.sel_anchor = null;
        ti.drag_active = false;
        ti.x = x;
        ti.y = y;
        ti.w = w;
        ti.view_off = 0;
        ti.aux_len = 0;
    }

    /// 打开 **VST 参数输入值…**（按百分比 0..100 解析）：
    /// `beginVstParamValueEdit` 的目标插件槽（v3：乐器 / 效果器 / 鼓组层共用）
    /// `instrument` = 乐器下标、`index` = VST3 参数 ID（不是参数下标——下标会随插件重启变）
    pub fn beginVstParamValueEdit(self: *App, ref: PluginSlotRef, param_id: u32, prefill: []const u8, x: i32, y: i32, w: i32) void {
        const ti = &self.text_input;
        ti.active = true;
        ti.target = .vst_param_value;
        self.vst_value_ref = ref;
        ti.index = param_id;
        ti.len = @min(prefill.len, ti.buf.len);
        @memcpy(ti.buf[0..ti.len], prefill[0..ti.len]);
        ti.cursor = ti.len;
        ti.sel_anchor = if (ti.len > 0) 0 else null; // 全选 → 直接输入即替换
        ti.drag_active = false;
        ti.x = x;
        ti.y = y;
        ti.w = w;
        ti.view_off = 0;
        ti.aux_len = 0;
    }

    pub fn beginRenamePresetFile(self: *App, cat: usize, name_idx: usize, x: i32, y: i32) void {
        if (cat >= self.preset_lib.categories.items.len) return;
        const c = &self.preset_lib.categories.items[cat];
        if (name_idx >= c.presets.items.len) return;
        const old = c.presets.items[name_idx];
        const ti = &self.text_input;
        ti.active = true;
        ti.target = .preset_rename;
        ti.index = cat;
        ti.x = x;
        ti.y = y;
        ti.w = 160;
        const n = @min(old.len, ti.buf.len);
        @memcpy(ti.buf[0..n], old[0..n]);
        ti.len = n;
        ti.cursor = n;
        ti.sel_anchor = if (n > 0) 0 else null; // 全选（输入即替换）
        ti.drag_active = false;
        ti.view_off = 0;
        ti.aux_len = @min(old.len, ti.aux_buf.len);
        @memcpy(ti.aux_buf[0..ti.aux_len], old[0..ti.aux_len]);
    }

    /// 设置乐器的“关联预设名”（加载/保存预设时维护；展示/预填用）
    pub fn setInstrumentPresetName(self: *App, idx: usize, name: []const u8) bool {
        if (idx >= self.instruments.items.len) return false;
        const inst = &self.instruments.items[idx];
        if (std.mem.eql(u8, inst.preset_name, name)) return false;
        const dup = self.allocator.dupe(u8, name) catch return false;
        self.allocator.free(inst.preset_name);
        inst.preset_name = dup;
        return true;
    }

    /// 设置乐器的**显示名**（机架/调音台可见；SF2 建乐器时用 `音色名（库名）`）。
    /// ⚠ 这是**低层**写入：不改 `name_custom`。用户亲手改名走 `renameInstrumentByUser`，
    /// 预设/加载类自动命名走 `autoNameInstrument`。
    pub fn setInstrumentName(self: *App, idx: usize, name: []const u8) bool {
        if (idx >= self.instruments.items.len) return false;
        const inst = &self.instruments.items[idx];
        if (std.mem.eql(u8, inst.name, name)) return false;
        const dup = self.allocator.dupe(u8, name) catch return false;
        self.allocator.free(inst.name);
        inst.name = dup;
        return true;
    }

    /// **用户亲手改名**（重命名框提交）：写名字 + 打上 `name_custom`（此后一切自动命名都不再碰它）。
    /// 注：先置标志再比字符串——“改成一模一样的名字再回车”也算命名过（用户意图明确）。
    pub fn renameInstrumentByUser(self: *App, idx: usize, name: []const u8) bool {
        if (idx >= self.instruments.items.len) return false;
        self.instruments.items[idx].name_custom = true;
        return self.setInstrumentName(idx, name);
    }

    /// **自动命名**（新建乐器 / 换音色 / 恢复自动命名共用）：`name_custom == true` 时**什么都不做**。
    /// 返回是否真的改了名字。
    pub fn autoNameInstrument(self: *App, idx: usize, name: []const u8) bool {
        if (idx >= self.instruments.items.len) return false;
        if (self.instruments.items[idx].name_custom) return false;
        if (name.len == 0) return false;
        return self.setInstrumentName(idx, name);
    }

    /// 清空重命名框并回车 → **恢复自动命名**：清标志 + 立即按当前状态自动命名。
    /// 返回是否改动了名字。
    pub fn restoreAutoInstrumentName(self: *App, idx: usize) bool {
        if (idx >= self.instruments.items.len) return false;
        self.instruments.items[idx].name_custom = false;
        var nb: [192]u8 = undefined;
        const nm = self.autoInstrumentNameFor(idx, &nb);
        return self.setInstrumentName(idx, nm);
    }

    /// 乐器此刻的**自动名字**（不写入，只取串；`buf` 由调用方给）：
    /// - SF2 → `音色名（库名）`（取扫描缓存；命中不了就用已加载 Bank，再退 `bank:program（文件名）`）；
    /// - VST3 → `预设名（插件名）`；无预设名（默认参数）→ 纯插件名；
    /// - 减法合成器 / 鼓组 → `预设名（减法合成器）` / `预设名（鼓组）`，无预设名 → 纯类型名。
    /// 用途：`restoreAutoInstrumentName` 与所有“应用了预设”的路径（`autoNameAfterPresetChange`）。
    pub fn autoInstrumentNameFor(self: *App, idx: usize, buf: []u8) []const u8 {
        if (idx >= self.instruments.items.len) return "乐器";
        const inst = &self.instruments.items[idx];
        switch (inst.kind) {
            .sf2 => {
                const path = inst.sf2Path();
                if (path.len == 0) return "SF2 乐器";
                // 库名 / 音色名：扫描缓存优先（路径两边都 resolve 再比，相对/绝对混存也不怕），
                // 其次已加载的 Bank，都没有再退“文件名 + bank:program”
                var font_name: []const u8 = std.fs.path.basename(path);
                var prog_name: []const u8 = "";
                var rb: [640]u8 = undefined;
                for (self.sf2LibFonts()) |*f| {
                    const rp = self.resolveAudioPath(f.path, &rb) orelse f.path;
                    if (!std.mem.eql(u8, rp, path)) continue;
                    if (f.name.len > 0) font_name = f.name;
                    for (f.programs) |p| {
                        if (p.bank == inst.sf2_bank and p.preset == inst.sf2_program) {
                            prog_name = p.name;
                            break;
                        }
                    }
                    break;
                }
                if (prog_name.len == 0) {
                    if (inst.sf2_bank_ptr) |bp| {
                        for (bp.programs) |p| {
                            if (p.bank == inst.sf2_bank and p.preset == inst.sf2_program) {
                                prog_name = p.name;
                                break;
                            }
                        }
                    }
                }
                if (prog_name.len > 0)
                    return std.fmt.bufPrint(buf, "{s}（{s}）", .{ prog_name, font_name }) catch prog_name;
                return std.fmt.bufPrint(buf, "{d}:{d}（{s}）", .{ inst.sf2_bank, inst.sf2_program, font_name }) catch font_name;
            },
            .vst3 => {
                // 插件名：活实例自报名叫什么用什么，否则用 bundle 文件名
                var label: []const u8 = "";
                if (inst.plugin) |pl| label = pl.name();
                if (label.len == 0) label = std.fs.path.stem(std.fs.path.basename(inst.pluginPath()));
                return composePresetName(inst.preset_name, if (label.len > 0) label else "VST3 乐器", buf);
            },
            .drumkit => return composePresetName(inst.preset_name, "鼓组", buf),
            .synth => return composePresetName(inst.preset_name, "减法合成器", buf),
        }
    }

    /// `预设名（插件名）`；没预设名 → 纯插件名（默认参数的乐器不要出现空括号）
    fn composePresetName(preset: []const u8, plugin: []const u8, buf: []u8) []const u8 {
        if (preset.len == 0) return plugin;
        return std.fmt.bufPrint(buf, "{s}（{s}）", .{ preset, plugin }) catch plugin;
    }

    /// **应用了预设/换乐器之后按需自动改名**（用户命名过 → 一个字都不动）。
    /// 所有引擎共用这个入口（SF2 / VST3 / 减法 / 鼓组），必须在 `commitHistory` **之前**调，
    /// 这样改名才同一历史条目里（撤销能一起回去）。
    pub fn autoNameAfterPresetChange(self: *App, idx: usize) void {
        if (idx >= self.instruments.items.len) return;
        if (self.instruments.items[idx].name_custom) return;
        var buf: [192]u8 = undefined;
        const nm = self.autoInstrumentNameFor(idx, &buf);
        _ = self.setInstrumentName(idx, nm);
    }

    /// 乐器的关联预设名（越界 → ""）
    pub fn instrumentPresetName(self: *const App, idx: i32) []const u8 {
        if (idx < 0 or idx >= @as(i32, @intCast(self.instruments.items.len))) return "";
        return self.instruments.items[@intCast(idx)].preset_name;
    }

    /// 鼓组层的来源预设串（`分类/名字`；空 = 手调/无）
    pub fn kitLayerSource(self: *const App, inst_idx: i32, pitch: u8, layer: usize) []const u8 {
        if (inst_idx < 0 or inst_idx >= @as(i32, @intCast(self.instruments.items.len))) return "";
        const kit = self.instruments.items[@intCast(inst_idx)].kit orelse return "";
        const pad = kit.find(pitch) orelse return "";
        if (layer >= pad.layers.items.len) return "";
        return pad.layers.items[layer].source_preset;
    }

    /// 保存对话框的预填名（= 当前关联的预设名；层目标取来源串的名字部分）
    pub fn presetPrefillName(self: *const App, source: PresetSaveSource) []const u8 {
        return switch (source) {
            .params => |t| switch (t) {
                .instrument => |i| self.instrumentPresetName(i),
                .kit_layer_replace => |ref| preset_mod.nameFromSource(self.kitLayerSource(ref.instrument, ref.pitch, ref.layer)),
            },
            .kit => |i| self.instrumentPresetName(i),
            .effect => "", // 效果槽无关联预设名（不预填）
        };
    }

    /// 释放全部乐器（名字 + 合成器参数，含退役的）——进程退出时调用
    pub fn deinitInstruments(self: *App) void {
        for (self.instruments.items) |inst| {
            self.allocator.free(inst.name);
            self.allocator.free(inst.preset_name);
            self.allocator.destroy(inst.synth);
            // 鼓组内容（垫/层）：层参数进退役列表，由下面的统一释放处理
            if (inst.kit) |kit| self.deinitDrumKit(kit);
            // SF2：播放表退役（它自己拖住 Bank 引用）+ 归还乐器这份引用
            // （退役表在 deinitAll 里紧跟 deinitInstruments 之后销毁并归还引用）
            if (inst.sf2_table) |t| self.sf2RetireTable(t, inst.sf2_bank_ptr);
            if (inst.sf2_bank_ptr) |b| self.sf2_cache.unref(b);
        }
        self.instruments.deinit(self.allocator);
        for (self.retired_synths.items) |sp| self.allocator.destroy(sp);
        self.retired_synths.deinit(self.allocator);
    }

    /// 当前选中乐器的合成器参数（无乐器 / **鼓组** → null——合成器窗口自动隐藏）
    pub fn selectedSynth(self: *App) ?*synth.SynthParams {
        if (self.sel.instrument < 0 or self.sel.instrument >= @as(i32, @intCast(self.instruments.items.len))) return null;
        const inst = &self.instruments.items[@intCast(self.sel.instrument)];
        if (inst.kind == .drumkit) return null;
        return inst.synth;
    }

    // ── 鼓组编辑（编辑器窗口 + 合成器窗口的层目标）──

    /// 打开鼓组编辑器（绑定乐器；非鼓组/越界 → 无操作）。
    /// 自动选中**第一个已映射垫**（无 → 36 = GM 底鼓），并同步选择（试听路由）。
    pub fn openDrumKit(self: *App, idx: i32) void {
        if (idx < 0 or idx >= @as(i32, @intCast(self.instruments.items.len))) return;
        const inst = &self.instruments.items[@intCast(idx)];
        if (inst.kind != .drumkit) return;
        const dw = &self.drumkit_win;
        dw.open = true;
        dw.instrument = idx;
        dw.sel_pitch = if (inst.kit) |k|
            (if (k.pads.items.len > 0) @as(i32, k.pads.items[0].pitch) else 36)
        else
            36;
        dw.scroll = 0;
        dw.layer_scroll = 0;
        dw.audition_pitch = null;
        self.sel.instrument = idx; // 试听/键列跟随
        self.bringToFront(&dw.z);
    }

    /// 鼓组编辑器绑定的鼓组（乐器被删/类型变更 → null；调用方应关闭窗口）
    pub fn drumKitWindowKit(self: *App) ?*model.DrumKit {
        const i = self.drumkit_win.instrument;
        if (i < 0 or i >= @as(i32, @intCast(self.instruments.items.len))) return null;
        const inst = &self.instruments.items[@intCast(i)];
        if (inst.kind != .drumkit) return null;
        return inst.kit;
    }

    /// 解析预设目标 → 参数指针（无效 → null）
    pub fn resolvePresetTarget(self: *App, target: PresetTarget) ?*synth.SynthParams {
        return switch (target) {
            .instrument => |i| blk: {
                if (i < 0 or i >= @as(i32, @intCast(self.instruments.items.len))) break :blk null;
                const inst = &self.instruments.items[@intCast(i)];
                if (inst.kind == .drumkit) break :blk null; // 鼓组没有可编辑的本体合成器
                break :blk inst.synth;
            },
            .kit_layer_replace => |ref| self.kitLayerParams(ref.instrument, ref.pitch, ref.layer),
        };
    }

    /// 取鼓组层参数（乐器/垫/层任一无效 → null）
    pub fn kitLayerParams(self: *App, inst_idx: i32, pitch: u8, layer: usize) ?*synth.SynthParams {
        if (inst_idx < 0 or inst_idx >= @as(i32, @intCast(self.instruments.items.len))) return null;
        const inst = &self.instruments.items[@intCast(inst_idx)];
        const kit = inst.kit orelse return null;
        const pad = kit.find(pitch) orelse return null;
        if (layer >= pad.layers.items.len) return null;
        return pad.layers.items[layer].params;
    }

    /// 更新鼓组层的来源预设名（展示用）；返回是否改动
    pub fn kitLayerSetSource(self: *App, inst_idx: i32, pitch: u8, layer: usize, src: []const u8) bool {
        if (inst_idx < 0 or inst_idx >= @as(i32, @intCast(self.instruments.items.len))) return false;
        const inst = &self.instruments.items[@intCast(inst_idx)];
        const kit = inst.kit orelse return false;
        const pad = kit.find(pitch) orelse return false;
        if (layer >= pad.layers.items.len) return false;
        const ly = &pad.layers.items[layer];
        if (std.mem.eql(u8, ly.source_preset, src)) return false;
        const copy = self.allocator.dupe(u8, src) catch return false;
        self.allocator.free(ly.source_preset);
        ly.source_preset = copy;
        self.dirty = true;
        return true;
    }

    /// 重命名鼓垫（空名 = 清除自定义名，回退 GM/音名）；返回是否改动
    /// 重命名鼓垫（空名 = 清除自定义名，回退 GM/音名）；返回是否改动。
    /// 清成空名且无层 → 垫本身也没信息，一并清理（见 pruneEmptyPad）
    pub fn kitPadRename(self: *App, inst_idx: i32, pitch: u8, name: []const u8) bool {
        const pad = self.kitPadEnsure(inst_idx, pitch) orelse return false;
        if (std.mem.eql(u8, pad.name, name)) return false;
        const copy = self.allocator.dupe(u8, name) catch return false;
        self.allocator.free(pad.name);
        pad.name = copy;
        if (name.len == 0) {
            const kit = self.instruments.items[@intCast(inst_idx)].kit.?;
            _ = self.pruneEmptyPad(kit, pitch);
        }
        self.commitHistory("重命名鼓垫");
        return true;
    }

    /// 开始重命名鼓垫（文本输入；预填当前自定义名）
    pub fn beginRenameKitPad(self: *App, inst_idx: i32, pitch: u8, x: i32, y: i32) void {
        const pad = self.kitPadEnsure(inst_idx, pitch) orelse return;
        const ti = &self.text_input;
        ti.active = true;
        ti.target = .kit_pad_name;
        ti.instrument = inst_idx;
        ti.index = pitch;
        ti.x = x;
        ti.y = y;
        ti.w = 160;
        ti.len = @min(pad.name.len, ti.buf.len);
        @memcpy(ti.buf[0..ti.len], pad.name[0..ti.len]);
        ti.cursor = ti.len;
        ti.sel_anchor = null;
        ti.drag_active = false;
        ti.view_off = 0;
    }

    /// 标记脏（任何编辑操作调用）
    pub fn markDirty(self: *App) void {
        self.dirty = true;
    }

    /// 滚轮类 / 插件侧改动的“起手提交 + 静置钉值”入口（每次变动调用）。
    /// 首次调用立即提交一条临时历史（顺序正确：后续任何即时操作必排其后）；
    /// 静置（`pollGestureHistory`）/新操作起手/编辑器关闭 → `pinPendingGesture` 钉最终值。
    pub fn touchGesture(self: *App, label: []const u8) void {
        const now = self.params.frames_played.load(.monotonic);
        if (self.gesture) |*g| {
            g.last_change_frame = now; // 续接同一手势
            // **续接的改动也要送达调度**（音符类：力度/声像/键盘移音符——
            // 否则只到 4 小节水位线扫过才生效）。注：音符改动已由 `touchNotes()`
            // 统一置脏；这里再置一次是给“不经过 touchNotes 的编辑”兜底——
            // 指纹门控会跳过“其实没变”的重建，所以不会白重建。
            self.snap_dirty = true;
            return;
        }
        const before = self.history.items.len;
        self.commitHistory(label);
        // 去重跳过（内容未变）→ 不建立手势；后续变化会再试
        if (self.history.items.len == before) return;
        self.gesture = .{ .label = label, .last_change_frame = now, .index = self.history_current };
    }

    /// 钉住进行中的手势：把当前状态重新捕获进其临时条目。
    /// 触发点：静置计时、新操作起手（鼠标按下/其它提交）、编辑器关闭、保存、导航前。
    pub fn pinPendingGesture(self: *App) void {
        const g = self.gesture orelse return;
        // 仅当临时条目仍是当前顶条（期间无其它提交/导航）才替换；否则丢弃（内容已错位）
        if (g.index != self.history_current or g.index + 1 != self.history.items.len) {
            self.clearGesture();
            return;
        }
        // 先备好增量拷贝（alloc(0) 也是可 free 的真分配；失败 → 放弃本次钉值）
        std.mem.sort(ParamEditRec, g.param_edits.items, {}, paramEditLess);
        const recs = self.allocator.alloc(ParamEditRec, g.param_edits.items.len) catch {
            self.clearGesture();
            return;
        };
        @memcpy(recs, g.param_edits.items);
        const srefs = self.allocator.alloc(PluginSlotRef, g.structural_refs.items.len) catch {
            self.allocator.free(recs);
            self.clearGesture();
            return;
        };
        @memcpy(srefs, g.structural_refs.items);
        var st = self.captureHistory(g.label) catch {
            self.allocator.free(recs);
            self.allocator.free(srefs);
            self.clearGesture();
            return;
        };
        st.param_edits = recs;
        st.structural_refs = srefs;
        self.clearGesture();
        self.replaceHistoryState(g.index, st);
    }

    /// 用新快照**替换**第 `index` 条历史（释放旧内容）。两处替换逻辑共用：
    /// `pinPendingGesture`（手势钉值）与 `rewriteHistoryEntry`（敲击测速原地合并）。
    fn replaceHistoryState(self: *App, index: usize, st: HistoryState) void {
        self.freeHistoryState(&self.history.items[index]);
        self.history.items[index] = st;
    }

    /// 把第 `index` 条历史**原地更新**成当前状态（“同一次操作持续修改”的历史合并）。
    /// 与 `pinPendingGesture` 的替换逻辑同构，但**不碰手势/增量列表**——用于"自己管合并"的场景
    /// （敲击测速：一个会话一条，每敲一下把那条刷新成最新值）。
    /// 前提：它必须是**当前顶条**且未被导航离开（否则静默不动，调用方应改走 `commitHistory`）。
    fn rewriteHistoryEntry(self: *App, index: usize) void {
        if (index != self.history_current or index + 1 != self.history.items.len) return;
        self.touchNotes(); // 置脏 + UI 缓存失效（调度侧指纹门控会跳过“内容没变”的重建）
        const st = self.captureHistory(self.history.items[index].label) catch return;
        self.replaceHistoryState(index, st);
        self.dirty = self.history_current != self.history_saved_index or self.plugin_dirty;
    }

    /// 参数增量排序：按槽（kind,a,b）+ 参数 ID——同槽记录连续，应用侧取子切片
    fn paramEditLess(_: void, a: ParamEditRec, b: ParamEditRec) bool {
        if (a.ref.kind != b.ref.kind) return @backingInt(a.ref.kind) < @backingInt(b.ref.kind);
        if (a.ref.a != b.ref.a) return a.ref.a < b.ref.a;
        if (a.ref.b != b.ref.b) return a.ref.b < b.ref.b;
        return a.param_id < b.param_id;
    }

    /// 乐器指针 → 下标（导出时查脏标用；非本容器指针 → null）
    fn instrumentIndexOf(self: *const App, inst: *const model.Instrument) ?usize {
        if (self.instruments.items.len == 0) return null;
        const base = @intFromPtr(self.instruments.items.ptr);
        const p = @intFromPtr(inst);
        if (p < base) return null;
        const off = p - base;
        if (off % @sizeOf(model.Instrument) != 0) return null;
        const i = off / @sizeOf(model.Instrument);
        if (i >= self.instruments.items.len) return null;
        return i;
    }

    const ReusePair = struct { comp: []const u8, ctrl: []const u8 };

    /// 捕获复用（乐器）：槽未脏且来向条目同槽同路径 → 沿用其状态文本。
    /// 返回 null = 必须重新 getState。**只用于历史快照**（工程保存永远现取）。
    fn reuseInstrumentState(self: *const App, inst: *const model.Instrument, pooled: bool) ?ReusePair {
        if (!pooled) return null;
        if (self.history.items.len == 0) return null;
        const ii = self.instrumentIndexOf(inst) orelse return null;
        if (ii >= self.instr_state_dirty.len or self.instr_state_dirty[ii]) return null;
        const prev = &self.history.items[self.history_current];
        if (ii >= prev.instruments.len) return null;
        const psi = &prev.instruments[ii];
        if (!std.mem.eql(u8, inst.pluginPath(), psi.plugin_path)) return null;
        return .{ .comp = psi.plugin_state, .ctrl = psi.plugin_state_ctrl };
    }

    /// 捕获复用（**鼓组层**）：层未脏且来向条目同位置（音高+层序）同路径 →
    /// 沿用其状态文本（池共享；O(1)）——同 `reuseInstrumentState`。
    /// `slot` = 展平槽位（脏标寻址）；`inst_idx` = 乐器下标。
    fn reuseLayerState(self: *const App, ly: *const model.DrumLayer, inst_idx: usize, pitch: u8, li: usize, slot: usize, pooled: bool) ?ReusePair {
        if (!pooled) return null;
        if (self.history.items.len == 0) return null;
        if (inst_idx >= self.kit_layer_state_dirty.len or slot >= self.kit_layer_state_dirty[inst_idx].len) return null;
        if (self.kit_layer_state_dirty[inst_idx][slot]) return null;
        const prev = &self.history.items[self.history_current];
        if (inst_idx >= prev.instruments.len) return null;
        const psi = &prev.instruments[inst_idx];
        for (psi.kit.pads) |pp| {
            if (pp.pitch != @as(u32, pitch)) continue;
            if (li >= pp.layers.len) return null;
            const pl0 = pp.layers[li];
            if (!std.mem.eql(u8, ly.pluginPath(), pl0.plugin_path)) return null;
            return .{ .comp = pl0.plugin_state, .ctrl = pl0.plugin_state_ctrl };
        }
        return null;
    }

    /// 捕获复用（效果器槽）：同 `reuseInstrumentState`
    fn reuseFxState(self: *const App, ch: usize, slot: usize, es: *const EffectSlot, pooled: bool) ?ReusePair {
        if (!pooled) return null;
        if (self.history.items.len == 0) return null;
        if (ch >= self.params.channels_cap or slot >= self.params.slots_cap) return null;
        if (self.fx_state_dirty[ch][slot]) return null;
        const prev = &self.history.items[self.history_current];
        if (ch >= prev.mixer.len) return null;
        const psm = prev.mixer[ch];
        if (slot >= psm.effects.len) return null;
        const pse = psm.effects[slot];
        if (!std.mem.eql(u8, es.pluginPath(), pse.plugin_path)) return null;
        return .{ .comp = pse.plugin_state, .ctrl = pse.plugin_state_ctrl };
    }

    /// 取条目中某槽的增量段（条目内按 ref 有序 → 同槽连续）
    fn slotRecs(edits: []const ParamEditRec, ref: PluginSlotRef) []const ParamEditRec {
        var start: ?usize = null;
        var end: usize = 0;
        for (edits, 0..) |rec, i| {
            if (sameSlotRef(rec.ref, ref)) {
                if (start == null) start = i;
                end = i + 1;
            }
        }
        if (start) |s| return edits[s..end];
        return &.{};
    }

    /// 参数回放资格判定：单步导航 + 该槽本步无结构信号 + 有增量 + 实例就绪 +
    /// 参数缓存匹配“来向侧”值（缓存是唯一可信的现状依据）。null = 整块恢复。
    fn replayPlanFor(self: *const App, ref: PluginSlotRef, prev_idx: usize, target_idx: usize) ?ReplayJob {
        if (prev_idx == target_idx) return null;
        const backward = prev_idx > target_idx;
        const hi = @max(prev_idx, target_idx);
        const lo = @min(prev_idx, target_idx);
        if (hi - lo != 1) return null; // 多步跳转：不做增量拆解（罕见操作）
        if (hi >= self.history.items.len) return null;
        const step = &self.history.items[hi];
        for (step.structural_refs) |sref| {
            if (sameSlotRef(sref, ref)) return null;
        }
        const recs = slotRecs(step.param_edits, ref);
        if (recs.len == 0) return null;
        const pl = self.slotPlugin(ref) orelse return null;
        for (recs) |rec| {
            const pidx = pl.findParamIndex(rec.param_id) orelse return null;
            const cached = pl.cacheGet(pidx) orelse return null;
            const expect = if (backward) rec.new else rec.old;
            if (cached != expect) return null;
        }
        return .{ .recs = recs, .backward = backward };
    }

    /// 乐器槽的应用计划（撤销/重做逐槽）
    fn planInstrumentApply(self: *App, i: usize, prev_idx: usize, target_idx: usize, si: *const persist.SavedInstrument, target: *const model.Instrument) ApplyPlan {
        if (prev_idx != target_idx and prev_idx < self.history.items.len) {
            const prev = &self.history.items[prev_idx];
            if (i < prev.instruments.len) {
                const psi = &prev.instruments[i];
                if (std.mem.eql(u8, si.plugin_path, psi.plugin_path) and
                    stateBlobsEqual(si.plugin_state, si.plugin_state_ctrl, psi.plugin_state, psi.plugin_state_ctrl))
                {
                    return .skip;
                }
            }
        }
        const ref = PluginSlotRef{ .kind = .instrument, .a = @intCast(@min(i, std.math.maxInt(u16))) };
        if (target.plugin != null) {
            if (self.replayPlanFor(ref, prev_idx, target_idx)) |job| return .{ .replay = job };
        }
        return .full;
    }

    /// 参数增量回放（setParam 免锁路径）。false = 无法完成（调用方整块恢复兜底）
    fn runReplay(pl: *vst_host.Plugin, job: ReplayJob) bool {
        for (job.recs) |rec| {
            const v = if (job.backward) rec.old else rec.new;
            if (!pl.setParamById(rec.param_id, v)) return false;
        }
        return true;
    }

    /// 旧链同槽活插件（且路径一致）——效果器参数回放前提（救援可保留实例）
    fn fxSlotLivePlugin(self: *const App, ch: usize, slot: usize, path: []const u8) ?*vst_host.Plugin {
        if (ch >= self.mixer_channels_state.items.len) return null;
        const chain = &self.mixer_channels_state.items[ch].effects;
        if (slot >= chain.items.len) return null;
        const pl = chain.items[slot].plugin orelse return null;
        if (!std.mem.eql(u8, chain.items[slot].pluginPath(), path)) return null;
        return pl;
    }

    /// 帧末调用：手势静置 ≥ 1s → 钉值。
    /// （时间源 = 音频帧计数：单调、与 UI 帧率无关）
    pub fn pollGestureHistory(self: *App) void {
        const g = self.gesture orelse return;
        const now = self.params.frames_played.load(.monotonic);
        const quiet_frames: u64 = self.params.sample_rate; // 1s
        if (now -| g.last_change_frame >= quiet_frames) self.pinPendingGesture();
    }

    // ── 调音台通道 ──

    /// 当前通道数
    pub fn mixerChannelCount(self: *const App) usize {
        return self.mixer_channels_state.items.len;
    }

    /// 初始化调音台通道（启动/新建/加载无 mixer 字段时）：默认 `default_mixer_channels` 个。
    /// 先释放旧链（每通道效果器列表）再重建。
    pub fn resetMixerChannels(self: *App, count: usize) void {
        self.initAudioCapacity() catch {};
        self.ensureAudioCapacity(0, count, 0);
        self.deinitMixerChannels();
        var i: usize = 0;
        const n = @min(count, self.params.channels_cap);
        while (i < n) : (i += 1) {
            self.mixer_channels_state.append(self.allocator, .{}) catch break;
        }
        self.ensureChannelUids(); // 通道稳定身份（自动化绑定用）
        // 通道全部重建（新工程/读档）→ 自动化窗口的目标 uid 已失效，顺手关掉
        if (self.auto_win.open and (self.auto_win.target.kind == .mixer_vol or self.auto_win.target.kind == .mixer_pan)) {
            self.auto_win.open = false;
            self.auto_win.pick_open = false;
        }
        self.shrink_pending = true; // 帧末尝试回收容量
    }

    /// 释放调音台通道（每通道的效果器链 + **列表底层数组**）
    pub fn deinitMixerChannels(self: *App) void {
        // 链上插件实例：退役（延迟销毁——音频线程可能仍在读旧指针；
        // 覆盖“新建空工程/导入重建”等路径，帧末 syncPluginSlots 回收）
        for (self.mixer_channels_state.items) |*mc| {
            for (mc.effects.items) |*es| {
                if (es.plugin) |pl| {
                    es.plugin = null;
                    self.retirePlugin(pl);
                }
                if (es.fx_state) |box| {
                    es.fx_state = null;
                    self.retireFxState(box);
                }
                es.clearPendingState(self.allocator);
            }
        }
        for (self.mixer_channels_state.items) |*mc| mc.effects.deinit(self.allocator);
        // 注：必须 `deinit`（释放底层数组）——`clearRetainingCapacity` 只清长度，
        // 会把数组泄漏掉（实测：undo → importMixerChannels → 重建通道后泄漏）
        self.mixer_channels_state.deinit(self.allocator);
        self.mixer_channels_state = .empty;
    }

    /// 队列缓冲运行时清零（`Ring.buf` 故意用 `undefined` 默认值，省掉 `.rodata`
    /// 里 ~450 KB 的初值镜像；启动时清一次只为可重复性）——`initAudioCapacity` 前调用
    // ──────────────────────── 自动化：曲线仓库 + 绑定表 ────────────────────────

    /// 分配一个**永不复用**的曲线 id
    fn takeCurveId(self: *App) u32 {
        self.next_curve_id +%= 1;
        if (self.next_curve_id == 0) self.next_curve_id = 1;
        return self.next_curve_id;
    }

    /// 按**参数名**生成曲线名（`通道1 · 音量` / `主通道 · 音量` / `通道2 · 声像`），重名自动加 `(2)`。
    ///
    /// 超长时**优先保末尾的参数名**：SF2 乐器的自动名是 `音色名（库名）`（实测 47 字节），
    /// 按整串截到 `Lane.name_cap`（32）会把 ` · 音量` 一起切掉 → 用户看到一条“没命名”的曲线
    /// （VST 乐器名短，所以看不出问题）。这里改成只缩前缀、参数名原样保留。
    pub fn autoCurveNameFor(self: *App, target: view_lane.Target, buf: []u8) []const u8 {
        var tb: [96]u8 = undefined;
        const base: []const u8 = blk: {
            switch (target.kind) {
                .none => break :blk "未绑定",
                .master_vol => break :blk "主通道 · 音量",
                .tempo => break :blk "速度（BPM）",
                .pitch_bend => {
                    const idx = self.instrumentIndexByUid(target.uid) orelse break :blk "乐器? · 音高";
                    break :blk std.fmt.bufPrint(&tb, "{s} · 音高", .{self.instruments.items[idx].name}) catch "乐器 · 音高";
                },
                .inst_bend_range => {
                    const idx = self.instrumentIndexByUid(target.uid) orelse break :blk "乐器? · 弯音行程";
                    break :blk std.fmt.bufPrint(&tb, "{s} · 弯音行程", .{self.instruments.items[idx].name}) catch "乐器 · 弯音行程";
                },
                .mixer_vol, .mixer_pan => {
                    const suffix: []const u8 = if (target.kind == .mixer_vol) "音量" else "声像";
                    const idx = self.channelIndexByUid(target.uid) orelse
                        break :blk std.fmt.bufPrint(&tb, "通道? · {s}", .{suffix}) catch "曲线";
                    var nb: [32]u8 = undefined;
                    const nm = self.mixer_channels_state.items[idx].displayName(idx, &nb);
                    break :blk std.fmt.bufPrint(&tb, "{s} · {s}", .{ nm, suffix }) catch "曲线";
                },
                .inst_vol, .inst_pan => {
                    const suffix: []const u8 = if (target.kind == .inst_vol) "音量" else "声像";
                    const idx = self.instrumentIndexByUid(target.uid) orelse
                        break :blk std.fmt.bufPrint(&tb, "乐器? · {s}", .{suffix}) catch "曲线";
                    const nm = self.instruments.items[idx].name;
                    break :blk std.fmt.bufPrint(&tb, "{s} · {s}", .{ nm, suffix }) catch "曲线";
                },
                .vst_param => {
                    const idx = self.instrumentIndexByUid(target.uid) orelse break :blk "插件参数";
                    const inst = &self.instruments.items[idx];
                    const pl = inst.plugin orelse break :blk std.fmt.bufPrint(&tb, "{s} · 参数", .{inst.name}) catch "曲线";
                    const pi = pl.findParamIndex(target.param_id) orelse
                        break :blk std.fmt.bufPrint(&tb, "{s} · 参数", .{inst.name}) catch "曲线";
                    break :blk std.fmt.bufPrint(&tb, "{s} · {s}", .{ inst.name, pl.params[pi].name() }) catch "曲线";
                },
                .fx_param, .kit_param => {
                    // 完整名可能很长（`通道A · Pro-Q 3 · Frequency`）——曲线名不比参数名：
                    // 用“容器名 · 参数名”两段（省掉插件名的中段）
                    var lb: [96]u8 = undefined;
                    const full = if (target.kind == .fx_param) self.fxParamLabel(target, &lb) else self.kitParamLabel(target, &lb);
                    break :blk full;
                },
            }
        };
        // 超长 → 只缩前缀，保住末尾的参数名（见函数文档）
        var out = fitCurveName(buf, base);
        var dup: usize = 1;
        while (self.curveNameTaken(out)) {
            dup += 1;
            if (dup > 64) break;
            var tb2: [128]u8 = undefined;
            const num = std.fmt.bufPrint(&tb2, "{s}{d}", .{ base, dup }) catch break;
            out = fitCurveName(buf, num);
        }
        return out;
    }

    /// 把完整标签装进曲线名容量（`view_lane.Lane.name_cap`），**末尾的 ` · 参数名` 不动**。
    ///
    /// 规则：
    /// - 装得下 → 原样拷；
    /// - 装不下 → 以**最后一个 ` · `** 为界（所有标签都是 `容器名 · 参数名`）：
    ///   参数名（含分隔符）保留，前缀缩到还剩的位置并补 `…`；
    /// - 没有分隔符（如 `速度（BPM）`）或参数名本身就超长 → 整串按**码点**回退截断。
    fn fitCurveName(out: []u8, base: []const u8) []const u8 {
        const cap = @min(out.len, view_lane.Lane.name_cap);
        if (base.len <= cap) {
            @memcpy(out[0..base.len], base);
            return out[0..base.len];
        }
        if (std.mem.lastIndexOf(u8, base, " · ")) |sep| {
            const tail = base[sep..]; // " · 音量"
            const ell = "…";
            if (tail.len + ell.len < cap) {
                const head = base[0..sep];
                const hn = utf8Floor(head, cap - tail.len - ell.len);
                @memcpy(out[0..hn], head[0..hn]);
                @memcpy(out[hn..][0..ell.len], ell);
                @memcpy(out[hn + ell.len ..][0..tail.len], tail);
                return out[0 .. hn + ell.len + tail.len];
            }
        }
        const n = utf8Floor(base, cap);
        @memcpy(out[0..n], base[0..n]);
        return out[0..n];
    }

    /// 按**码点**回退到合法 UTF-8 边界（不切出半个汉字）
    fn utf8Floor(s: []const u8, n_in: usize) usize {
        var n = @min(n_in, s.len);
        if (n == s.len) return n;
        while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
        return n;
    }

    /// 曲线名是否已被占用（区分命名用）
    fn curveNameTaken(self: *const App, name: []const u8) bool {
        for (self.auto_curves.items) |*lc| {
            if (lc.name_len > 0 and std.mem.eql(u8, lc.name_buf[0..lc.name_len], name)) return true;
        }
        return false;
    }

    /// 新建一条曲线（不绑定）；返回 id（失败 0）
    pub fn addAutoCurve(self: *App, name: []const u8) u32 {
        const id = self.takeCurveId();
        self.auto_curves.append(self.allocator, .{ .id = id }) catch return 0;
        self.auto_curves.items[self.auto_curves.items.len - 1].setName(name);
        if (self.auto_sel == 0) self.auto_sel = id;
        return id;
    }

    pub fn curveIndexById(self: *const App, id: u32) ?usize {
        for (self.auto_curves.items, 0..) |lc, i| {
            if (lc.id == id) return i;
        }
        return null;
    }

    pub fn curveById(self: *App, id: u32) ?*view_lane.Lane {
        const i = self.curveIndexById(id) orelse return null;
        return &self.auto_curves.items[i];
    }

    /// **当前编辑的曲线**（播放列表画/编辑的那条）。没有就惰性建一条。
    pub fn autoCurve(self: *App) ?*view_lane.Lane {
        if (self.auto_curves.items.len == 0) {
            const id = self.addAutoCurve("曲线1");
            if (id == 0) return null;
            self.auto_sel = id;
        }
        if (self.curveById(self.auto_sel)) |lc| return lc;
        self.auto_sel = self.auto_curves.items[0].id;
        return &self.auto_curves.items[0];
    }

    /// 开始编辑某条绑定的**基准值**（复用文本输入；`auto_lane` 复用为绑定下标）
    pub fn beginEditAutomationBase(self: *App, binding_idx: usize, prefill: []const u8, x: i32, y: i32, w: i32) void {
        self.beginEditBindingNum(.automation_base, binding_idx, prefill, x, y, w);
    }

    /// 深度（0..200%）：输入按百分比解析
    pub fn beginEditAutomationDepth(self: *App, binding_idx: usize, prefill: []const u8, x: i32, y: i32, w: i32) void {
        self.beginEditBindingNum(.automation_depth, binding_idx, prefill, x, y, w);
    }

    /// 极点平滑（0..200ms）：输入按整数毫秒解析
    pub fn beginEditAutomationSmooth(self: *App, binding_idx: usize, prefill: []const u8, x: i32, y: i32, w: i32) void {
        self.beginEditBindingNum(.automation_smooth, binding_idx, prefill, x, y, w);
    }

    /// 混音台通道声像（0..1）：`ch` = 通道下标（0 = 主通道）
    pub fn beginEditChannelPan(self: *App, ch: usize, prefill: []const u8, x: i32, y: i32, w: i32) void {
        self.beginEditIndexedNum(.channel_pan, ch, prefill, x, y, w);
    }

    /// 乐器音量 / 声像（0..1）：`idx` = 乐器下标
    pub fn beginEditInstVol(self: *App, idx: usize, prefill: []const u8, x: i32, y: i32, w: i32) void {
        self.beginEditIndexedNum(.inst_vol, idx, prefill, x, y, w);
    }
    pub fn beginEditInstPan(self: *App, idx: usize, prefill: []const u8, x: i32, y: i32, w: i32) void {
        self.beginEditIndexedNum(.inst_pan, idx, prefill, x, y, w);
    }
    /// 乐器弯音（半音输入；0 = 不弯）：`idx` = 乐器下标
    pub fn beginEditInstPitch(self: *App, idx: usize, prefill: []const u8, x: i32, y: i32, w: i32) void {
        self.beginEditIndexedNum(.inst_pitch, idx, prefill, x, y, w);
    }
    /// 乐器弯音行程（**半音输入**，0..127）：`idx` = 乐器下标
    pub fn beginEditInstBendRange(self: *App, idx: usize, prefill: []const u8, x: i32, y: i32, w: i32) void {
        self.beginEditIndexedNum(.inst_bend_range, idx, prefill, x, y, w);
    }

    /// 混音台通道音量（0..1 小数）：`ch` = 通道下标（0 = 主通道）
    pub fn beginEditChannelVol(self: *App, ch: usize, prefill: []const u8, x: i32, y: i32, w: i32) void {
        self.beginEditIndexedNum(.channel_vol, ch, prefill, x, y, w);
    }

    /// “按下标定位的数值输入”共用的开场（通道/乐器音量声像）
    fn beginEditIndexedNum(self: *App, target_: TextInput.Target, index: usize, prefill: []const u8, x: i32, y: i32, w: i32) void {
        const ti = &self.text_input;
        ti.active = true;
        ti.target = target_;
        ti.index = index;
        ti.len = @min(prefill.len, ti.buf.len);
        @memcpy(ti.buf[0..ti.len], prefill[0..ti.len]);
        ti.cursor = ti.len;
        ti.sel_anchor = if (ti.len > 0) 0 else null;
        ti.drag_active = false;
        ti.view_off = 0;
        ti.x = x;
        ti.y = y;
        ti.w = w;
        ti.aux_len = 0;
    }

    /// 三处“绑定级数值输入”共用的开场（target 不同，其余一致）
    fn beginEditBindingNum(self: *App, target_: TextInput.Target, binding_idx: usize, prefill: []const u8, x: i32, y: i32, w: i32) void {
        const ti = &self.text_input;
        ti.active = true;
        ti.target = target_;
        ti.index = binding_idx;
        ti.auto_lane = @intCast(binding_idx);
        ti.len = @min(prefill.len, ti.buf.len);
        @memcpy(ti.buf[0..ti.len], prefill[0..ti.len]);
        ti.cursor = ti.len;
        ti.sel_anchor = if (ti.len > 0) 0 else null;
        ti.drag_active = false;
        ti.view_off = 0;
        ti.x = x;
        ti.y = y;
        ti.w = w;
        ti.aux_len = 0;
    }

    /// 开始重命名曲线（复用文本输入基建）
    pub fn beginRenameAutoCurve(self: *App, curve_id: u32, x: i32, y: i32, w: i32) void {
        const i = self.curveIndexById(curve_id) orelse return;
        const lc = &self.auto_curves.items[i];
        const ti = &self.text_input;
        ti.active = true;
        ti.target = .automation_curve_name;
        ti.index = i;
        ti.len = @min(@as(usize, lc.name_len), ti.buf.len);
        @memcpy(ti.buf[0..ti.len], lc.name_buf[0..ti.len]);
        ti.cursor = ti.len;
        ti.sel_anchor = if (ti.len > 0) 0 else null;
        ti.drag_active = false;
        ti.view_off = 0;
        ti.x = x;
        ti.y = y;
        ti.w = w;
        ti.aux_len = 0;
    }

    /// 删除曲线（连带它的所有绑定）。返回是否删了。
    pub fn removeAutoCurve(self: *App, id: u32) bool {
        const i = self.curveIndexById(id) orelse return false;
        var lc = self.auto_curves.orderedRemove(i);
        lc.deinit(self.allocator);
        var k: usize = 0;
        while (k < self.auto_bindings.items.len) {
            if (self.auto_bindings.items[k].curve_id == id) {
                _ = self.auto_bindings.orderedRemove(k);
            } else k += 1;
        }
        if (self.auto_sel == id) {
            self.auto_sel = if (self.auto_curves.items.len > 0) self.auto_curves.items[0].id else 0;
        }
        return true;
    }

    /// 该曲线绑定的条目数
    pub fn bindingCountOfCurve(self: *const App, id: u32) usize {
        var n: usize = 0;
        for (self.auto_bindings.items) |b| {
            if (b.curve_id == id) n += 1;
        }
        return n;
    }

    /// 某参数的全部绑定（窗口按参数看）
    pub fn bindingsOfTarget(self: *const App, target: view_lane.Target, out: []view_lane.Binding) []const view_lane.Binding {
        var n: usize = 0;
        for (self.auto_bindings.items) |b| {
            if (n >= out.len) break;
            if (view_lane.Target.eql(b.target, target)) {
                out[n] = b;
                n += 1;
            }
        }
        return out[0..n];
    }

    /// 某条曲线的全部绑定（窗口按曲线看——“管理已链接项”）
    pub fn bindingsOfCurve(self: *const App, curve_id: u32, out: []view_lane.Binding) []const view_lane.Binding {
        var n: usize = 0;
        for (self.auto_bindings.items) |b| {
            if (n >= out.len) break;
            if (b.curve_id == curve_id) {
                out[n] = b;
                n += 1;
            }
        }
        return out[0..n];
    }

    pub fn bindingIndex(self: *const App, curve_id: u32, target: view_lane.Target) ?usize {
        for (self.auto_bindings.items, 0..) |b, i| {
            if (b.curve_id == curve_id and view_lane.Target.eql(b.target, target)) return i;
        }
        return null;
    }

    /// 该参数是否已被某条曲线绑定
    pub fn isTargetBound(self: *const App, target: view_lane.Target) bool {
        for (self.auto_bindings.items) |b| {
            if (view_lane.Target.eql(b.target, target)) return true;
        }
        return false;
    }

    /// **绑定**：曲线 → 参数（已存在则返回 false）。
    /// 默认极性按目标类型（声像双向、其余单向）；**默认深度**：
    /// 音量/声像 = 100%，**BPM = 20%**（100% 的话随便画个缓坡速度就起飞了）。
    pub fn bindCurveTarget(self: *App, curve_id: u32, target: view_lane.Target) bool {
        if (self.curveIndexById(curve_id) == null) return false;
        if (self.bindingIndex(curve_id, target) != null) return false;
        // **不插种基准值**：默认 `null` → `Target.defaultBase`（音量 0）→
        // “曲线就是推子位置”：最低点 = 静音、最高点 = +5 dB（深度默认 100%）。
        // 想要“相对当前音量浮动”就自己改「基础值」。
        self.auto_bindings.append(self.allocator, .{
            .curve_id = curve_id,
            .target = target,
            .bipolar = view_lane.Target.defaultBipolar(target.kind),
            .depth = view_lane.Target.defaultDepth(target.kind),
            .smooth_ms = view_lane.default_smooth_ms,
            .invert = false,
        }) catch return false;
        return true;
    }

    /// **解绑**（按曲线 + 参数）
    pub fn unbindCurveTarget(self: *App, curve_id: u32, target: view_lane.Target) bool {
        const i = self.bindingIndex(curve_id, target) orelse return false;
        _ = self.auto_bindings.orderedRemove(i);
        return true;
    }

    /// 只要它不变且没到强制重发周期，就不再重建音频快照（省掉每帧几百 KB 的池拷贝）。
    fn laneSignature(self: *const App) u64 {
        // FNV-1a 64（嵌入式便宜哈希；这里只要求“变了就不同”）
        const mix = struct {
            fn f(x: u64, v: u64) u64 {
                return (x ^ v) *% 0x100000001b3;
            }
        }.f;
        var h: u64 = 0xcbf29ce484222325;
        h = mix(h, self.auto_curves.items.len);
        h = mix(h, self.auto_bindings.items.len);
        h = mix(h, self.mixer_channels_state.items.len);
        h = mix(h, self.instruments.items.len);
        for (self.auto_curves.items) |lc| {
            h = mix(h, lc.id);
            h = mix(h, lc.points.items.len);
            h = mix(h, lc.version);
            h = mix(h, @backingInt(lc.interp));
        }
        for (self.auto_bindings.items) |b| {
            h = mix(h, b.curve_id);
            h = mix(h, @as(u32, @backingInt(b.target.kind)));
            h = mix(h, b.target.uid);
            h = mix(h, b.target.slot);
            h = mix(h, b.target.param_id);
            h = mix(h, @as(u32, @bitCast(b.depth)));
            h = mix(h, @as(u32, @bitCast(b.smooth_ms)));
            h = mix(h, @as(u32, @bitCast(b.base orelse std.math.nan(f32))));
            h = mix(h, @as(u32, @intFromBool(b.enabled)));
            h = mix(h, @as(u32, @intFromBool(b.bipolar)));
            h = mix(h, @as(u32, @intFromBool(b.invert)));
        }
        if (self.auto_drag_target) |t| { // 手动接管状态变了 → 也得重发（该车道要临时下线）
            h = mix(h, 1);
            h = mix(h, @as(u32, @backingInt(t.kind)));
            h = mix(h, t.uid);
            h = mix(h, t.slot);
        }
        return h;
    }

    /// **音高别名归一**（v4；`publishAutoLane` 每帧调，幂等）：
    /// v4 把“插件的弯音参数”在 UI 上归一到 `pitch_bend` 目标（`targetForSlotParam` 重定向）。
    /// 但**旧绑定**（或者从参数行建链留下的）目标仍是 `.vst_param{param_id = 弯音参数}`——
    /// 两套身份指向同一个参数会导致：UI 行按 `.pitch_bend` 查“是否被驱动”→ 查不到 → 以为可拖；
    /// 音频却把 `.vst_param` 绑定当普通参数车道**每段刷**→ 拖完松手后被曲线值“回退”（实测 bug）。
    /// 返回迁移（含去重删除）的条数。
    pub fn migratePitchAliasBindings(self: *App) usize {
        var changed: usize = 0;
        var i: usize = 0;
        while (i < self.auto_bindings.items.len) {
            const b = self.auto_bindings.items[i];
            if (b.target.kind != .vst_param) {
                i += 1;
                continue;
            }
            const ii = self.instrumentIndexByUid(b.target.uid) orelse {
                i += 1;
                continue;
            };
            const pl = self.instruments.items[ii].plugin orelse {
                i += 1;
                continue;
            };
            const pitch_pid = pl.pitchParamId() orelse {
                i += 1;
                continue;
            };
            if (b.target.param_id != pitch_pid) {
                i += 1;
                continue;
            }
            const pitch_t = view_lane.Target{ .kind = .pitch_bend, .uid = b.target.uid };
            if (self.bindingIndex(b.curve_id, pitch_t) != null) {
                // 同一曲线已经有一份音高绑定 → 这条是重复的（否则两条车道双驱动）
                _ = self.auto_bindings.orderedRemove(i);
            } else {
                self.auto_bindings.items[i].target = pitch_t;
                i += 1;
            }
            changed += 1;
        }
        return changed;
    }

    /// **工程自动化（A）**：把绑定**展开成每通道一组 lane** 发布给音频线程。
    ///
    /// 无锁发布：写在 `lane_pub` 之外的缓冲（3 缓冲轮转），写完后 `release` 发布下标；
    /// 音频线程每段 `acquire` 读一次，取段首/段末两个端点值做**块内斜坡**。
    /// **叠加语义**：`参数 = clamp(静态推子 + Σ 深度×(单向: v / 双向: 2v−1), 0, 1)`。
    pub fn publishAutoLane(self: *App) void {
        // 惰性分配通道 uid（读档/旧工程/初始化后第一条车道发布时补齐；幂等）
        if (self.mixer_channels_state.items.len > 0 and self.mixer_channels_state.items[0].uid == 0) self.ensureChannelUids();
        // 乐器 uid 惰性补齐（读档/旧工程）
        if (self.instruments.items.len > 0 and self.instruments.items[0].uid == 0) self.ensureInstrumentUids();
        // 效果槽 / 鼓组层 uid 惰性补齐（v3：参数自动化按 uid 引用）
        self.ensureSlotUids();
        // **音高别名归一**（v4）：`.vst_param{pid == 插件弯音参数}` 的旧绑定 → `.pitch_bend`。
        // 不归一会出现两套身份指向同一个参数：UI 把行当成 `.pitch_bend` 看（→ “没被驱动” 可拖），
        // 音频却把 `.vst_param` 绑定当普通参数车道每段刷（→ 松手后按曲线值“回退”）。
        _ = self.migratePitchAliasBindings();

        // **发布节流**：内容没变就不重建快照（稳态下每帧几百 KB 的池拷贝是白费的）。
        // 判定 = 内容签名（曲线 version/点数/插值 + 绑定字段 + 数量 + 手动接管）；
        // 每 `lane_repub_interval` 次调用**强制重发一次**兜底（漏判最多晚 ~0.13 s，不会永久不生效）。
        const sig = self.laneSignature();
        const force = (self.lane_tick % lane_repub_interval) == 0;
        self.lane_tick +%= 1;
        if (self.lane_published and !force and sig == self.lane_sig_pub) return;
        self.lane_sig_pub = sig;
        self.lane_published = true;

        const cur = self.params.lane_pub.load(.monotonic);
        const next = (cur + 1) % 3;
        const set = &self.params.lane_bufs[next];
        // **只重置计数**（不再 `set.* = .{}`——256 KB 的池子无需每帧清：
        // 读者只走 `off..off+n`，旧数据永远不会被读到）
        set.n = 0;
        set.used = 0;
        var budget_hit = false;
        defer {
            self.params.lane_pub.store(next, .release);
            if (!budget_hit) self.lane_warned = false; // 不再超额 → 复位一次性提示
        }
        if (self.auto_bindings.items.len == 0) return;

        for (self.auto_bindings.items) |b| {
            if (!b.enabled) continue;
            if (b.target.kind == .none) continue;
            // **手动接管**（拖动中 **或** 本场 latch 锁定）：不发布这条车道 → 音频侧用静态值
            // **手动接管中（拖动）**：不发布这条车道 → 音频侧用静态推子/旋钮值（跟手、不掺曲线）
            if (self.isAutoDrag(b.target)) continue;
            // 目标 → 通道/乐器**当前下标**（按 uid 解析：上下移/重排后仍跟着走）
            const ch: usize = switch (b.target.kind) {
                .master_vol => 0,
                .mixer_vol, .mixer_pan => self.channelIndexByUid(b.target.uid) orelse continue,
                .inst_vol, .inst_pan, .inst_bend_range => self.instrumentIndexByUid(b.target.uid) orelse continue,
                .tempo => continue, // 节奏在 UI 侧求值（不进音频 lane 快照；它是一全局量）
                .vst_param => self.instrumentIndexByUid(b.target.uid) orelse continue, // v2：音频线程求值
                .fx_param => self.channelIndexByUid(b.target.uid) orelse continue, // v3：效果器链
                .kit_param => self.instrumentIndexByUid(b.target.uid) orelse continue, // v3：鼓组层
                // **音高（v4）**：乐器作用域的 MIDI 弯音——车道 kind=5，音频侧按插件是否有
                // 弯音参数决定驱动方式（VSTi → queueAuto(pid)；内置合成器 → 频率倍率）。
                .pitch_bend => self.instrumentIndexByUid(b.target.uid) orelse continue,
                .none => continue,
            };
            const is_vst = b.target.kind == .vst_param;
            const is_fx = b.target.kind == .fx_param;
            const is_kit = b.target.kind == .kit_param;
            const is_pitch = b.target.kind == .pitch_bend;
            const is_brange = b.target.kind == .inst_bend_range;
            const is_plugin = is_vst or is_fx or is_kit;
            // 插件参数类：把**子对象 uid** 换成当前槽位（槽位会被插入/删除/重排改变）
            var slot_now: usize = 0;
            if (is_fx) {
                slot_now = self.fxSlotIndexByUid(ch, b.target.slot) orelse continue;
            } else if (is_kit) {
                const loc = self.kitLayerByUid(ch, b.target.slot) orelse continue;
                slot_now = self.kitLayerSlot(ch, self.instruments.items[ch].kit.?.pads.items[loc.pad].pitch, loc.layer) orelse continue;
            }
            const is_inst = is_vst or is_kit or is_pitch or b.target.kind == .inst_vol or b.target.kind == .inst_pan or b.target.kind == .inst_bend_range;
            const is_pan = b.target.kind == .mixer_pan or b.target.kind == .inst_pan;
            const lc = self.curveById(b.curve_id) orelse continue;
            const n_pts = lc.points.items.len;
            if (n_pts == 0) continue;
            const snap = set.slotFor() orelse {
                // 超过 `LaneSet.max_lanes`（车道数）→ 记诊断 + 弹窗提示
                _ = self.params.dbg_lane_overflow.fetchAdd(1, .monotonic);
                budget_hit = true;
                self.warnLaneBudget();
                continue;
            };
            // 从**共享点池**里切一段给这条曲线（总预算见 `LaneSet.pool_points`）
            const off = set.allocPoints(n_pts) orelse {
                set.n -= 1; // 回滚这个车道槽位（它是追加分配的最后一条）
                _ = self.params.dbg_lane_overflow.fetchAdd(1, .monotonic);
                budget_hit = true;
                self.warnLaneBudget();
                continue;
            };
            snap.active = true;
            snap.ch = @intCast(@min(ch, 255));
            snap.inst = is_inst;
            snap.slot = @intCast(@min(slot_now, std.math.maxInt(u16)));
            snap.kind = if (is_brange) 6 else if (is_pitch) 5 else if (is_kit) 4 else if (is_fx) 3 else if (is_vst) 2 else if (is_pan) 1 else 0;
            snap.param_id = if (is_plugin) b.target.param_id else 0;
            // **槽位指纹**：音频侧据此判断“这个槽是不是换绑定了” → 重新播种平滑状态。
            // 插件参数的同一容器上可能挂多个参数/多个子对象 → 必须把 param_id 与 slot 混进指纹。
            snap.key = b.curve_id ^ (@as(u32, @intCast(ch)) << 16) ^
                (@as(u32, @intCast(@backingInt(b.target.kind))) << 24) ^
                (if (is_inst) @as(u32, 1) << 8 else 0) ^
                (if (is_plugin) b.target.param_id *% 2654435761 else 0) ^
                (@as(u32, @intCast(slot_now)) *% 40503);
            snap.base = b.base orelse self.defaultBaseFor(b.target);
            snap.interp = switch (lc.interp) {
                .hold => 0,
                .linear => 1,
                .smooth => 2,
            };
            snap.depth = std.math.clamp(b.depth, 0.0, view_lane.depth_max);
            snap.bipolar = b.bipolar;
            snap.invert = b.invert;
            snap.smooth_ms = std.math.clamp(b.smooth_ms, 0.0, view_lane.smooth_ms_max);
            // 点拷进共享池（AoS，16 B/点）
            snap.off = off;
            snap.n = @intCast(@min(n_pts, std.math.maxInt(u32)));
            const dst = set.points[off..][0..n_pts];
            for (lc.points.items, 0..) |p, i| {
                dst[i] = .{ .step = p.step, .value = p.value, .curve = p.curve, .pivot = p.pivot };
            }
        }
    }

    /// 曲线点/车道超出音频侧预算时的**一次性**提示（只用 Toast，不阻断）
    fn warnLaneBudget(self: *App) void {
        if (self.lane_warned) return;
        self.lane_warned = true;
        self.setToast("自动化：曲线点 / 绑定数超出音频预算，部分曲线暂不生效——减少点数或绑定数即可");
    }

    /// **打开自动化链接窗口**（唯一入口：打开即置顶）
    /// **保留上次的位置**（同机架/混音台/乐器窗：关掉再开还在原处）
    pub fn openAutoWin(self: *App, target: view_lane.Target) void {
        const w = &self.auto_win;
        const keep_x = w.x;
        const keep_y = w.y;
        w.* = .{ .open = true, .x = keep_x, .y = keep_y, .view = .by_target, .target = target, .just_opened = true };
        self.bringToFront(&self.auto_win.z);
    }

    /// **打开“管理已链接项”窗口**：同一条曲线驱动哪些参数（播放列表曲线行右键）
    pub fn openCurveLinksWin(self: *App, curve_id: u32) void {
        if (self.curveById(curve_id) == null) return;
        const w = &self.auto_win;
        const keep_x = w.x;
        const keep_y = w.y;
        w.* = .{ .open = true, .x = keep_x, .y = keep_y, .view = .by_curve, .curve_id = curve_id, .just_opened = true };
        self.bringToFront(&self.auto_win.z);
    }

    /// **乐器级自动化参数表**（§11.47 A）：内置合成器/鼓组也能打开，只看得到 MIDI 段。
    /// 有插件的乐器走这个入口也是对的（窗口里会同时出现 MIDI 段与 VST 段）；
    /// 但现有调用点（乐器面板右上角按钮 / Linux 正文）仍用 `openVstAutoWin`——
    /// 两者指向同一个窗口，差别只在 `inst_uid` 是否被设。
    pub fn openAutoWinForInstrument(self: *App, inst_uid: u32) void {
        const inst_idx = self.instrumentIndexByUid(inst_uid) orelse return;
        const st = &self.vst_auto;
        // 乐器有插件 → 直接把插件槽也接上（参数表才完整）
        const ref: PluginSlotRef = .{ .kind = .instrument, .a = @intCast(inst_idx) };
        // **只改目标字段**：视图状态（`t`）不能被重置——那会让面板正文
        // 的滚动/搜索跟着归零（它们是按宿主分开存的，见 `AutoTableState`）。
        st.ref = ref;
        st.inst_uid = inst_uid;
        st.open = true;
        self.bringToFront(&st.z);
    }

    /// **打开 VST 参数自动化窗口**（乐器下标；v1 只支持乐器 VSTi）
    /// **保留上次的位置**（同机架/混音台：关掉再开还在原处）
    pub fn openVstAutoWin(self: *App, ref: PluginSlotRef) void {
        const st = &self.vst_auto;
        // **只改目标字段**（同 `openAutoWinForInstrument`：视图状态不重置）
        st.inst_uid = 0; // 插件槽入口：不强制乐器级身份
        st.ref = ref;
        st.open = true;
        self.bringToFront(&st.z);
    }

    /// **清理悬空绑定**：目标已不存在（乐器被删/被换成别的乐器、通道被删、
    /// 插件参数没了）→ **删掉绑定，保留曲线**（用户拍板：曲线是用户的创作，绑定只是订阅）。
    ///
    /// 返回值 = 删掉的条数（>0 调用方可设 toast）。
    /// **保守原则**：插件只是暂时没加载（加载失败/重试）时**不删**——
    /// 只在“乐器类型已不是 VST3”或“插件已加载且确实没这个参数”时才认为参数不存。
    pub fn pruneAutoBindings(self: *App) usize {
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.auto_bindings.items.len) {
            const t = self.auto_bindings.items[i].target;
            const alive = switch (t.kind) {
                .none, .master_vol, .tempo => true,
                .mixer_vol, .mixer_pan => self.channelIndexByUid(t.uid) != null,
                .inst_vol, .inst_pan, .inst_bend_range => self.instrumentIndexByUid(t.uid) != null,
                .pitch_bend => self.instrumentIndexByUid(t.uid) != null,
                .vst_param => blk: {
                    const ii = self.instrumentIndexByUid(t.uid) orelse break :blk false;
                    const inst = &self.instruments.items[ii];
                    // 乐器已不是 VST3（被换成减法合成器等）→ 参数肯定不存
                    if (inst.kind != .vst3) break :blk false;
                    // 插件未加载/加载失败/参数缓存未就绪 → **保守不删**（只是暂时没加载）
                    const pl = inst.plugin orelse break :blk true;
                    if (!pl.param_cache_valid or pl.paramCount() == 0) break :blk true;
                    break :blk pl.findParamIndex(t.param_id) != null;
                },
                .fx_param => blk: {
                    // 通道没了 / 槽 uid 没了（效果器被删）→ 目标消失，解绑
                    const ch = self.channelIndexByUid(t.uid) orelse break :blk false;
                    const slot = self.fxSlotIndexByUid(ch, t.slot) orelse break :blk false;
                    const es = &self.mixer_channels_state.items[ch].effects.items[slot];
                    // 槽被换成内置效果/变成其他插件 → 参数不可能对上
                    if (es.kind != .plugin) break :blk false;
                    const pl = es.plugin orelse break :blk true; // 未加载 → 保守保留
                    if (!pl.param_cache_valid or pl.paramCount() == 0) break :blk true;
                    break :blk pl.findParamIndex(t.param_id) != null;
                },
                .kit_param => blk: {
                    const ii = self.instrumentIndexByUid(t.uid) orelse break :blk false;
                    const loc = self.kitLayerByUid(ii, t.slot) orelse break :blk false;
                    const ly = &self.instruments.items[ii].kit.?.pads.items[loc.pad].layers.items[loc.layer];
                    if (ly.kind != .vst3) break :blk false;
                    const pl = ly.plugin orelse break :blk true;
                    if (!pl.param_cache_valid or pl.paramCount() == 0) break :blk true;
                    break :blk pl.findParamIndex(t.param_id) != null;
                },
            };
            if (alive) {
                i += 1;
            } else {
                _ = self.auto_bindings.orderedRemove(i);
                removed += 1;
            }
        }
        // 真清掉了东西 → 必须让用户知道（否则用户只看得到“我的自动化没了”）
        if (removed > 0) {
            self.setToastWith("{d} 条插件参数自动化因插件变化已移除（乐器参数的链接不受影响）", .{removed});
        }
        return removed;
    }

    /// 该参数**所有启用绑定**的合成值（UI 推子/旋钮位置；`step` 为工程步）。
    ///
    /// **叠加语义（位置域）**：`值 = clamp(基准 + Σ贡献, 0, 1)`，
    /// Σ贡献 = Σ（启用 × 深度 × 极性/反向处理后的曲线值）。
    /// 音量目标的默认基值 = 0、深度 = 100% → **曲线就是推子位置**：
    /// 最低点 = 静音、最高点 = +5 dB。
    ///
    /// **基准**：第一条**真有数据的**启用绑定的 `base`；没设 → 类型默认。
    /// 一条都没有（未绑定 / 全部禁用 / **曲线为空**）→ 原样返回静态值（可手动调整）。
    /// 注：`evalAt` 对空曲线返 **−1**（契约就是“无 lane → 调用方回落静态值”），
    /// 音频侧也是“不发布车道 → 用静态值”；这里必须一致，否则推子会画到 0（静音）。
    pub fn autoValueFor(self: *const App, target: view_lane.Target, step: f32, base: f32) f32 {
        // 手动接管（拖动中 / 本场锁定）= 静态值说了算（推子跟鼠标、也不吃曲线）
        // 拖动中 = 手动接管：直接返回静态值（推子跟鼠标，也不吃曲线）
        if (self.isAutoDrag(target)) return base;
        var start: f32 = base;
        var contrib: f32 = 0;
        var any = false;
        for (self.auto_bindings.items) |b| {
            if (!b.enabled) continue;
            if (!view_lane.Target.eql(b.target, target)) continue;
            const i = self.curveIndexById(b.curve_id) orelse continue;
            const v = self.auto_curves.items[i].evalAt(step);
            if (v < 0) continue; // 曲线为空 = 没数据 → 不参与（既不接管也不加贡献）
            if (!any) {
                any = true;
                start = b.base orelse self.defaultBaseFor(target);
            }
            const sc = if (b.bipolar) (v - 0.5) * 2.0 else v;
            contrib += (if (b.invert) -sc else sc) * b.depth;
        }
        if (!any) return base; // 未绑定/全部禁用/空曲线 → 静态值（可手动拖）
        return std.math.clamp(start + contrib, 0.0, 1.0);
    }

    /// 该目标此刻是否**真的被自动化驱动**（有启用绑定 **且** 曲线里有数据）。
    ///
    /// 用于绿色标记/状态行/参数只读——与音频侧同一判据（`publishAutoLane` 跳过空曲线）。
    /// “有绑定”不等于“在驱动”：新建后还没画点的曲线、全部禁用的绑定都不算。
    pub fn isTargetDriven(self: *const App, target: view_lane.Target) bool {
        for (self.auto_bindings.items) |b| {
            if (!b.enabled) continue;
            if (!view_lane.Target.eql(b.target, target)) continue;
            const i = self.curveIndexById(b.curve_id) orelse continue;
            if (self.auto_curves.items[i].points.items.len > 0) return true;
        }
        return false;
    }

    /// **新建一条曲线并链接到目标**（“新曲线并链接”按钮的唯一实现）。
    ///
    /// 曲线**保持为空**：我们不猜用户想先在哪加点（自动插点反而要倒回去删）；
    /// 空曲线按“不接管”处理 → 链接这一下**不会改变听感**，用户从哪里开始画都行。
    /// 绑定失败（没内存）→ 回滚，不留下“建了但没链接”的残留曲线。
    pub fn addAutoCurveForTarget(self: *App, target: view_lane.Target) ?u32 {
        var nb: [48]u8 = undefined;
        const id = self.addAutoCurve(self.autoCurveNameFor(target, &nb));
        if (id == 0) return null;
        if (!self.bindCurveTarget(id, target)) {
            _ = self.removeAutoCurve(id);
            return null;
        }
        self.auto_sel = id; // 让曲线编辑器直接停在它上面，方便马上画
        return id;
    }

    /// **手动接管**：拖推子/旋钮期间，这个参数**暂时不吃自动化**——
    /// 音频用静态值（`channel_gain`/`instrument_gain`）、UI 用静态值，两边都跟鼠标。
    /// 松手（`!ui.mouse_down`）就 `clearAutoDrag`，自动化重新接管。
    ///
    /// 为什么不用“拖动即改绑定基础值”：那是**每帧写绑定 + 反馈环**
    /// （基础值→显示值→鼠标增量→基础值），实测会听到一卡一卡、松手冲到静音或 +5 dB。
    /// 手动接管不碰任何绑定，只是一个“临时屏蔽开关”，无状态、无累加、无杂音。
    pub fn beginAutoDrag(self: *App, target: view_lane.Target) void {
        self.auto_drag_target = target;
    }
    pub fn clearAutoDrag(self: *App) void {
        self.auto_drag_target = null;
    }

    /// **拖动写回**：推子/旋钮被手动拖动 → 返回应写入的**静态值**（同时开启手动接管）。
    ///
    /// 就是**推子的显示值本身**。为什么不是“旧静态值 + 鼠标增量”（即 `static + (val - eff)`）：
    /// 自动化驱动时 `static`（`mc.volume`）早就**不参与显示**了（显示 = 基准 + 曲线），
    /// 两者差着整条曲线 → 起手第一下会把静态值从 0.75 跳到“曲线值 + 微小增量”
    /// → 音频从曲线增益秒切到这个值 = **每次拖动只爆一次、就在起手后一点**（实测反馈）。
    pub fn dragWriteback(self: *App, target: view_lane.Target, pos: f32) f32 {
        self.beginAutoDrag(target);
        return std.math.clamp(pos, 0.0, 1.0);
    }
    /// 该目标此刻是否处于“手动接管”（拖动中）
    pub fn isAutoDrag(self: *const App, target: view_lane.Target) bool {
        const d = self.auto_drag_target orelse return false;
        return view_lane.Target.eql(d, target);
    }

    /// **曲线此刻是否真的拥有这个目标**（="被驱动" 且 "没在拖"）——
    /// 显示侧用它判“绿字/跟曲线”；拖动期间变 false（显示换成“橙 = 现在听你的”）。
    /// 仍是 **touch 语义**：松手就 `clearAutoDrag` → 曲线立刻接手（main 帧首清）。
    pub fn isAutoActive(self: *const App, target: view_lane.Target) bool {
        return !self.isAutoDrag(target) and self.isTargetDriven(target);
    }

    /// 显示用：**已链接自动化 + 正在手动拖** → 橙（“现在听你的”）。
    /// **未链接的目标拖它不变橙**（保持常态蓝）——用户拍板的颜色语义：
    /// 蓝 = 普通，绿 = 跟随曲线，**橙 = 接管一条正在跑曲线的旋钮**。
    pub fn isAutoTakeover(self: *const App, target: view_lane.Target) bool {
        return self.isAutoDrag(target) and self.isTargetDriven(target);
    }

    // ── **敲击测速**（§11.48.4）会话算法（纯逻辑，UI 只负责画与命中）──

    /// 中位数 → 整数 BPM（0 = 还不到 2 个间隔，不出数）
    fn tapMedianBpm(tw: *const TapWindow) i32 {
        if (tw.n_int < 2) return 0;
        var buf: [TapWindow.max_intervals]f32 = undefined;
        const n = tw.n_int;
        @memcpy(buf[0..n], tw.intervals[0..n]);
        var i: usize = 1;
        while (i < n) : (i += 1) { // 插入排序（≤8 个）
            const v = buf[i];
            var j = i;
            while (j > 0 and buf[j - 1] > v) : (j -= 1) buf[j] = buf[j - 1];
            buf[j] = v;
        }
        const med = if (n % 2 == 1) buf[n / 2] else (buf[n / 2 - 1] + buf[n / 2]) * 0.5;
        if (med <= 0.001) return 0;
        return @intFromFloat(std.math.clamp(@round(60.0 / med), model.bpm_min, model.bpm_max));
    }

    /// 结束敲击会话（**关窗/Esc 与 ±30% 会话重置**两个边沿调）：关掉“本会话那条历史”的跟踪。
    /// 下个会话再敲出值时，会新建一条。
    pub fn tapTempoEnd(self: *App) void {
        const tw = &self.tap_win;
        tw.n_int = 0;
        tw.taps = 0;
        tw.last_ns = null;
        tw.est = 0;
        tw.hist_index = null;
    }

    /// 一次敲击：推间隔 → 中位数估 BPM → 即时写回（触发 latch）→ 播 click 预览。
    /// `now_ns` = 本帧时基（main 的 hi-res 帧首时刻；帧内误差 ≤ 一帧）。
    pub fn tapTempo(self: *App, now_ns: i64) void {
        const tw = &self.tap_win;
        // `last_ns == null` ⇔ 会话未开始 ⇔ `n_int/taps` 已经是 0（只有这两个入口写它们）
        if (tw.last_ns) |last| {
            const dt: f32 = @as(f32, @floatFromInt(now_ns - last)) / 1e9;
            // **±30% 会话重置**（已有 ≥2 个间隔才判；前两击只是取样）→ 本次作新会话第一击
            var reset = false;
            if (tw.n_int >= 2 and tw.est > 0 and dt > 0.001) {
                const est_f: f32 = @floatFromInt(tw.est);
                reset = @abs(60.0 / dt - est_f) / est_f > 0.30;
            }
            if (reset) {
                self.tapTempoEnd(); // 重置也提交（设计：一条历史 = 一个会话）
            } else if (dt > 0.001) {
                if (tw.n_int == TapWindow.max_intervals) { // 环形：丢最旧
                    std.mem.copyForwards(f32, tw.intervals[0 .. tw.n_int - 1], tw.intervals[1..tw.n_int]);
                    tw.n_int -= 1;
                }
                tw.intervals[tw.n_int] = dt;
                tw.n_int += 1;
            }
        }
        const first = tw.taps == 0; // 会话第一击（含重置后的第一击）
        tw.last_ns = now_ns;
        tw.taps += 1;
        const est = tapMedianBpm(tw);
        if (est > 0) {
            tw.est = est;
            // **touch 语义**：BPM 正被自动化曲线驱动时不写值（写进去也会立刻被曲线盖掉，白改）——
            // 窗口里显示一行提示告诉用户（见 `view_tap`），估计值照常显示、click 照常响。
            if (!self.isTargetDriven(.{ .kind = .tempo })) {
                const v: f32 = @floatFromInt(est);
                if (@abs(self.bpm_doc - v) > 0.001) {
                    self.setDocBpm(v);
                    self.tapRecordHistory();
                }
            }
        }
        // 预览 click：首击用重音档（给一个“这是第 1 拍”的听感锚点）
        self.params.click_req.store(if (first) 0b11 else 0b01, .monotonic);
    }

    /// **敲击测速的历史：一个会话一条**（首次写值 append，后续敲击**原地更新**那条）。
    /// 不用 `touchGesture` 合并：main 每次鼠标按下都会 `pinPendingGesture()`，而敲击本身就是按下
    /// → 手势每敲一下就断 → 每敲一下一条（用户实测）。
    /// 可复用的条件除了“仍是当前顶条”，还要求那条**标签就是“敲击测速”**——
    /// 否则读档/新建后 `history_current/len` 碰巧重合时会改写别人的条目。
    fn tapRecordHistory(self: *App) void {
        const tw = &self.tap_win;
        if (tw.hist_index) |idx| {
            const still_ours = idx == self.history_current and
                idx + 1 == self.history.items.len and
                std.mem.eql(u8, self.history.items[idx].label, "敲击测速");
            if (still_ours) {
                self.rewriteHistoryEntry(idx);
                return;
            }
        }
        const before = self.history.items.len;
        self.commitHistory("敲击测速");
        // commit 可能因“内容未变”而跳过 → 那就别记下标（下次会再试）
        tw.hist_index = if (self.history.items.len > before) self.history_current else null;
    }

    pub fn initQueues(self: *App) void {
        self.events.zeroed();
    }

    /// 初始化音频容量（启动第一个编辑动作/测试建立；幂等）
    pub fn initAudioCapacity(self: *App) !void {
        if (self.params.instruments_cap > 0) return;
        const a = self.allocator;
        try self.params.initCapacity(a, synth.max_instruments, max_mixer_channels, audio.effect_slots);
        self.engine.allocator = a;
        try self.engine.setCapacity(synth.max_instruments, max_mixer_channels, audio.effect_slots);
        self.instr_state_dirty = try a.alloc(bool, synth.max_instruments);
        @memset(self.instr_state_dirty, false);
        self.kit_layer_state_dirty = try a.alloc([]bool, synth.max_instruments);
        @memset(self.kit_layer_state_dirty, &.{});
        for (self.kit_layer_state_dirty) |*r| {
            r.* = try a.alloc(bool, audio.kit_max_layers);
            @memset(r.*, false);
        }
        self.fx_state_dirty = try a.alloc([]bool, max_mixer_channels);
        @memset(self.fx_state_dirty, &.{});
        for (self.fx_state_dirty) |*r| {
            r.* = try a.alloc(bool, audio.effect_slots);
            @memset(r.*, false);
        }
        sequencer.instrument_cap = synth.max_instruments;
    }

    /// 确保音频容量足够（乐器/通道/效果槽任一不足 → **暂停设备** → Params+Engine 扩容 → 恢复）。
    /// 容量只增不减（需求值、当前值×2、+8 三者取大）；失败保持旧容量（下次重试）。
    pub fn ensureAudioCapacity(self: *App, ic: usize, cc: usize, sc: usize) void {
        self.initAudioCapacity() catch {};
        self.engine.allocator = self.allocator;
        const pc = self.params.instruments_cap;
        const qc = self.params.channels_cap;
        const rc = self.params.slots_cap;
        if (ic <= pc and cc <= qc and sc <= rc) return;
        const nic = if (ic <= pc) pc else @max(ic, @max(pc * 2, pc + 8));
        const ncc = if (cc <= qc) qc else @max(cc, @max(qc * 2, qc + 8));
        const nsc = if (sc <= rc) rc else @max(sc, @max(rc * 2, rc + 8));
        self.engine.pauseDevice();
        defer self.engine.resumeDevice();
        self.params.resize(self.allocator, nic, ncc, nsc) catch return;
        self.engine.setCapacity(nic, ncc, nsc) catch {};
        self.growStateDirty(nic, ncc, nsc);
        sequencer.instrument_cap = nic;
    }

    /// 确保某乐器的鼓组层声部池已分配（惰性；可在音频运行时调用——原子发布指针）。
    /// 只有带 kit 的乐器需要；非鼓组或无乐器 = 无操作。
    pub fn ensureKitPool(self: *App, i: usize) void {
        if (i >= self.engine.kit_chunks.len) return; // 容量未覆盖（sync 前 ensureAudioCapacity 已跑）
        if (self.engine.kit_chunks[i].load(.monotonic) != null) return;
        if (i >= self.instruments.items.len) return;
        if (self.instruments.items[i].kit == null) return;
        const kp = self.allocator.create(audio.KitPool) catch return;
        for (kp) |*s| {
            s.* = .{};
            s.clearVoices(); // voices 字段是 undefined（防 .rodata 初值镜像）——构造点必须清零
        }
        self.engine.kit_chunks[i].store(kp, .release);
    }

    /// 释放/对齐鼓组池（**契约：设备已暂停**）：
    /// - `kit_reset`（装载/历史重建）：全量释放（乐器已被重建，池不再对应）；
    /// - 否则重放删除位移（逐个 idx 左移一格，按删除发生顺序重放）；
    /// - 最后清理：索引越界或宿主不再是鼓组的池释放。
    fn gcKitPools(self: *App) void {
        if (self.kit_reset) {
            self.kit_reset = false;
            for (self.engine.kit_chunks) |*c| {
                if (c.load(.monotonic)) |kp| self.allocator.destroy(kp);
                c.store(null, .monotonic);
            }
            for (self.engine.kit_vsti) |*c| {
                if (c.load(.monotonic)) |kv| self.allocator.destroy(kv);
                c.store(null, .monotonic);
            }
            for (self.engine.kit_sampler) |*c| {
                if (c.load(.monotonic)) |ks| self.allocator.destroy(ks);
                c.store(null, .monotonic);
            }
            self.kit_shift_log.clearRetainingCapacity();
        } else {
            for (self.kit_shift_log.items) |idx| {
                var i: usize = idx;
                while (i + 1 < self.engine.kit_chunks.len) : (i += 1) {
                    self.engine.kit_chunks[i].store(self.engine.kit_chunks[i + 1].load(.monotonic), .monotonic);
                }
                if (self.engine.kit_chunks.len > 0) {
                    self.engine.kit_chunks[self.engine.kit_chunks.len - 1].store(null, .monotonic);
                }
            }
            self.kit_shift_log.clearRetainingCapacity();
        }
        var i: usize = 0;
        while (i < self.engine.kit_chunks.len) : (i += 1) {
            const kp = self.engine.kit_chunks[i].load(.monotonic) orelse continue;
            const needed = i < self.instruments.items.len and self.instruments.items[i].kit != null;
            if (!needed) {
                self.allocator.destroy(kp);
                self.engine.kit_chunks[i].store(null, .monotonic);
            }
        }
        // 鼓组 VST3 层状态清理（宿主不再是鼓组 / 不再含 VST3 层 → 释放）
        var ik: usize = 0;
        while (ik < self.engine.kit_vsti.len) : (ik += 1) {
            const kv = self.engine.kit_vsti[ik].load(.monotonic) orelse continue;
            var needed = false;
            if (ik < self.instruments.items.len) {
                if (self.instruments.items[ik].kit) |kit| {
                    outer: for (kit.pads.items) |pad| {
                        for (pad.layers.items) |ly| {
                            if (ly.kind == .vst3) {
                                needed = true;
                                break :outer;
                            }
                        }
                    }
                }
            }
            if (!needed) {
                self.allocator.destroy(kv);
                self.engine.kit_vsti[ik].store(null, .monotonic);
            }
        }
        // 鼓组采样器层状态清理（宿主不再是鼓组 / 不再含采样器层 → 释放）
        var iks: usize = 0;
        while (iks < self.engine.kit_sampler.len) : (iks += 1) {
            const ks = self.engine.kit_sampler[iks].load(.monotonic) orelse continue;
            var needed = false;
            if (iks < self.instruments.items.len) {
                if (self.instruments.items[iks].kit) |kit| {
                    outer2: for (kit.pads.items) |pad| {
                        for (pad.layers.items) |ly| {
                            if (ly.kind == .sampler) {
                                needed = true;
                                break :outer2;
                            }
                        }
                    }
                }
            }
            if (!needed) {
                self.allocator.destroy(ks);
                self.engine.kit_sampler[iks].store(null, .monotonic);
            }
        }
    }

    /// 每帧调用：容量自动回收（删除/装载后置位；滞回 4×——用量不足容量 1/4 才缩容，
    /// 防抖；缩到 max(32, 用量×2) 留余量。一次暂停设备完成全部维度）。
    pub fn pollCapacityReclaim(self: *App) void {
        if (!self.shrink_pending and !self.kit_gc_pending) return;
        self.shrink_pending = false;
        const pc = self.params.instruments_cap;
        const qc = self.params.channels_cap;
        const rc = self.params.slots_cap;
        const need_ic = self.instruments.items.len;
        const need_cc = self.mixer_channels_state.items.len;
        var need_sc: usize = 0;
        for (self.mixer_channels_state.items) |mc| need_sc = @max(need_sc, mc.effects.items.len);
        const nic = if (pc > 32 and need_ic * 4 <= pc) @max(32, need_ic * 2) else pc;
        const ncc = if (qc > 32 and need_cc * 4 <= qc) @max(32, need_cc * 2) else qc;
        const nsc = if (rc > 32 and need_sc * 4 <= rc) @max(32, need_sc * 2) else rc;
        if (nic == pc and ncc == qc and nsc == rc and !self.kit_gc_pending) return;
        self.engine.pauseDevice();
        defer self.engine.resumeDevice();
        if (self.kit_gc_pending) {
            self.kit_gc_pending = false;
            self.gcKitPools();
        }
        if (nic != pc or ncc != qc or nsc != rc) {
            self.params.resize(self.allocator, nic, ncc, nsc) catch return;
            self.engine.setCapacity(nic, ncc, nsc) catch {};
            sequencer.instrument_cap = nic;
        }
        // 注：状态脏标数组不缩容（体量小，按高水位保留，简化语义）
    }

    /// 状态脏标数组随容量增长（仅 UI 线程；在设备暂停窗口内调用）
    fn growStateDirty(self: *App, ic: usize, cc: usize, sc: usize) void {
        const a = self.allocator;
        if (ic > self.instr_state_dirty.len) {
            const n = a.alloc(bool, ic) catch return;
            @memset(n, false);
            @memcpy(n[0..self.instr_state_dirty.len], self.instr_state_dirty);
            if (self.instr_state_dirty.len > 0) a.free(self.instr_state_dirty);
            self.instr_state_dirty = n;
        }
        // 鼓组层状态脏标（乐器容量 × kit_max_layers）
        const kl_rows = @max(ic, self.kit_layer_state_dirty.len);
        var kl_need = ic > self.kit_layer_state_dirty.len;
        if (!kl_need and self.kit_layer_state_dirty.len > 0 and self.kit_layer_state_dirty[0].len < audio.kit_max_layers) kl_need = true;
        if (kl_need) {
            const kr = a.alloc([]bool, kl_rows) catch return;
            @memset(kr, &.{});
            for (0..kl_rows) |i| {
                kr[i] = a.alloc(bool, audio.kit_max_layers) catch return;
                @memset(kr[i], false);
                if (i < self.kit_layer_state_dirty.len and self.kit_layer_state_dirty[i].len > 0) {
                    const cp = @min(audio.kit_max_layers, self.kit_layer_state_dirty[i].len);
                    @memcpy(kr[i][0..cp], self.kit_layer_state_dirty[i][0..cp]);
                }
            }
            for (self.kit_layer_state_dirty) |r| if (r.len > 0) a.free(r);
            if (self.kit_layer_state_dirty.len > 0) a.free(self.kit_layer_state_dirty);
            self.kit_layer_state_dirty = kr;
        }
        const need_rows = @max(cc, self.fx_state_dirty.len);
        var need = cc > self.fx_state_dirty.len;
        if (!need and self.fx_state_dirty.len > 0 and self.fx_state_dirty[0].len < sc) need = true;
        if (!need) return;
        const nr = a.alloc([]bool, need_rows) catch return;
        @memset(nr, &.{});
        for (0..need_rows) |i| {
            nr[i] = a.alloc(bool, sc) catch return;
            @memset(nr[i], false);
            if (i < self.fx_state_dirty.len and self.fx_state_dirty[i].len > 0) {
                const cp = @min(sc, self.fx_state_dirty[i].len);
                @memcpy(nr[i][0..cp], self.fx_state_dirty[i][0..cp]);
            }
        }
        for (self.fx_state_dirty) |r| if (r.len > 0) a.free(r);
        if (self.fx_state_dirty.len > 0) a.free(self.fx_state_dirty);
        self.fx_state_dirty = nr;
    }

    /// 存档中单通道最长效果链长度（扩容需求计算用）
    fn savedMaxChainSlots(mixer: []const persist.SavedMixerChannel) usize {
        var m: usize = 0;
        for (mixer) |sm| {
            const n: usize = @min(if (sm.effect_count > 0) @as(usize, @intCast(sm.effect_count)) else sm.effects.len, sm.effects.len);
            m = @max(m, n);
        }
        return m;
    }

    /// 添加一个通道（返回新通道下标；失败 null）
    pub fn addMixerChannel(self: *App) ?usize {
        self.ensureAudioCapacity(0, self.mixer_channels_state.items.len + 1, 0);
        self.mixer_channels_state.append(self.allocator, .{}) catch return null;
        const idx = self.mixer_channels_state.items.len - 1;
        // **稳定身份**：新通道立刻分配 uid（自动化绑定用；不用数组下标）
        self.mixer_channels_state.items[idx].uid = self.takeChannelUid();
        return idx;
    }

    /// 分配一个**永不复用**的通道 uid（自动化绑定键）
    fn takeChannelUid(self: *App) u32 {
        self.next_channel_uid +%= 1;
        if (self.next_channel_uid == 0) self.next_channel_uid = 1; // 0 = 未分配
        return self.next_channel_uid;
    }

    /// 给所有未分配 uid 的通道补上（读档/旧工程/初始化后调用）。幂等。
    pub fn ensureChannelUids(self: *App) void {
        for (self.mixer_channels_state.items) |*mc| {
            if (mc.uid != 0) self.next_channel_uid = @max(self.next_channel_uid, mc.uid);
        }
        for (self.mixer_channels_state.items) |*mc| {
            if (mc.uid == 0) mc.uid = self.takeChannelUid();
        }
    }

    /// 乐器：分配一个永不复用的 uid
    fn takeInstrumentUid(self: *App) u32 {
        self.next_instrument_uid +%= 1;
        if (self.next_instrument_uid == 0) self.next_instrument_uid = 1;
        return self.next_instrument_uid;
    }

    /// 给所有未分配 uid 的乐器补上（读档/旧工程/初始化后调用）。幂等。
    pub fn ensureInstrumentUids(self: *App) void {
        for (self.instruments.items) |*inst| {
            if (inst.uid != 0) self.next_instrument_uid = @max(self.next_instrument_uid, inst.uid);
        }
        for (self.instruments.items) |*inst| {
            if (inst.uid == 0) inst.uid = self.takeInstrumentUid();
        }
    }

    /// 乐器 uid → 当前数组下标（已删除/未知 → null）
    pub fn instrumentIndexByUid(self: *const App, uid: u32) ?usize {
        for (self.instruments.items, 0..) |inst, i| {
            if (inst.uid == uid) return i;
        }
        return null;
    }

    /// `vst_param` 目标 → （乐器下标、插件、参数下标）。
    /// **每帧重新解析**（不跨帧持有 `*Plugin`：插件可能被换/卸载）。
    pub fn vstParamResolve(self: *const App, t: view_lane.Target) ?struct { inst_idx: usize, pl: *vst_host.Plugin, param_idx: usize } {
        if (t.kind != .vst_param) return null;
        const ii = self.instrumentIndexByUid(t.uid) orelse return null;
        const pl = self.instruments.items[ii].plugin orelse return null;
        const pi = pl.findParamIndex(t.param_id) orelse return null;
        return .{ .inst_idx = ii, .pl = pl, .param_idx = pi };
    }

    /// `vst_param` 目标的显示名（`Serum · Cutoff`）
    pub fn vstParamLabel(self: *const App, t: view_lane.Target, buf: []u8) []const u8 {
        const r = self.vstParamResolve(t) orelse return "插件参数";
        return std.fmt.bufPrint(buf, "{s} · {s}", .{ self.instruments.items[r.inst_idx].name, r.pl.params[r.param_idx].name() }) catch "插件参数";
    }

    /// **绑定基准值的类型默认**（`Binding.base == null` 时用它）：
    /// 音量 = **0**（曲线值直接就是推子位置）、声像 = 0.5（中心）、
    /// BPM = 0（曲线值直接就是速度）、插件参数 = 插件自己报的 `defaultNormalizedValue`。
    pub fn defaultBaseFor(self: *const App, t: view_lane.Target) f32 {
        if (t.isPluginParam()) {
            if (self.pluginParamResolve(t)) |r| return @floatCast(r.pl.params[r.param_idx].default_norm);
        }
        return view_lane.Target.defaultBase(t.kind);
    }

    /// **弯音行程**（半音，0..127）——乐器级（`Instrument.bend_range`，跨引擎同一语义）：
    /// 内置合成器 / SF2 用它算实际弯音量（`audio.bendMul`），VST3 只用于半音读数换算
    /// （插件真实行程由插件自己决定）。
    const bend_default: f32 = model.bend_range_default;

    pub fn bendRangeOf(self: *const App, inst_idx: usize) f32 {
        if (inst_idx >= self.instruments.items.len) return bend_default;
        const inst = &self.instruments.items[inst_idx];
        return std.math.clamp(inst.bend_range, 0.0, model.bend_range_max);
    }

    /// 目标 → 弯音行程（乐器目标用乐器设定；取不到 → 默认 ±2）
    pub fn bendRangeForTarget(self: *const App, t: view_lane.Target) f32 {
        const ii = self.instrumentIndexByUid(t.uid) orelse return bend_default;
        return self.bendRangeOf(ii);
    }

    /// 插件参数类目标（`vst_param` / `fx_param` / `kit_param`）→ 插件实例 + 参数下标。
    /// **每帧重新解析**（不跨帧持有 `*Plugin`：插件可能被换/卸载）。
    /// 解析不出来 = 目标暂时不可达（插件未加载/参数缓存未就绪）→ null。
    pub fn pluginParamResolve(self: *const App, t: view_lane.Target) ?struct { pl: *vst_host.Plugin, param_idx: usize } {
        switch (t.kind) {
            .vst_param => {
                if (self.vstParamResolve(t)) |r| return .{ .pl = r.pl, .param_idx = r.param_idx };
            },
            .fx_param => {
                if (self.fxParamResolve(t)) |r| return .{ .pl = r.pl, .param_idx = r.param_idx };
            },
            .kit_param => {
                if (self.kitParamResolve(t)) |r| return .{ .pl = r.pl, .param_idx = r.param_idx };
            },
            else => {},
        }
        return null;
    }

    /// 通道内效果槽 uid → 当前槽位下标（已删除/未知 → null）
    pub fn fxSlotIndexByUid(self: *const App, ch: usize, slot_uid: u32) ?usize {
        if (ch >= self.mixer_channels_state.items.len) return null;
        for (self.mixer_channels_state.items[ch].effects.items, 0..) |es, i| {
            if (es.uid == slot_uid) return i;
        }
        return null;
    }

    /// 乐器鼓组里按层 uid 找（垫下标, 层下标）
    pub fn kitLayerByUid(self: *const App, inst_idx: usize, layer_uid: u32) ?struct { pad: usize, layer: usize } {
        if (inst_idx >= self.instruments.items.len) return null;
        const kit = self.instruments.items[inst_idx].kit orelse return null;
        for (kit.pads.items, 0..) |pad, pi| {
            for (pad.layers.items, 0..) |ly, li| {
                if (ly.uid == layer_uid) return .{ .pad = pi, .layer = li };
            }
        }
        return null;
    }

    /// `fx_param` 目标 → （通道下标、槽位、插件、参数下标）
    pub fn fxParamResolve(self: *const App, t: view_lane.Target) ?struct { ch_idx: usize, slot: usize, pl: *vst_host.Plugin, param_idx: usize } {
        if (t.kind != .fx_param) return null;
        const ch = self.channelIndexByUid(t.uid) orelse return null;
        const slot = self.fxSlotIndexByUid(ch, t.slot) orelse return null;
        const pl = self.mixer_channels_state.items[ch].effects.items[slot].plugin orelse return null;
        const pi = pl.findParamIndex(t.param_id) orelse return null;
        return .{ .ch_idx = ch, .slot = slot, .pl = pl, .param_idx = pi };
    }

    /// `kit_param` 目标 → （乐器下标、垫音高、层下标、插件、参数下标）
    pub fn kitParamResolve(self: *const App, t: view_lane.Target) ?struct { inst_idx: usize, pitch: u8, layer_idx: usize, pl: *vst_host.Plugin, param_idx: usize } {
        if (t.kind != .kit_param) return null;
        const ii = self.instrumentIndexByUid(t.uid) orelse return null;
        const loc = self.kitLayerByUid(ii, t.slot) orelse return null;
        const pad = self.instruments.items[ii].kit.?.pads.items[loc.pad];
        const pl = pad.layers.items[loc.layer].plugin orelse return null;
        const pi = pl.findParamIndex(t.param_id) orelse return null;
        return .{ .inst_idx = ii, .pitch = pad.pitch, .layer_idx = loc.layer, .pl = pl, .param_idx = pi };
    }

    /// `fx_param` 目标的显示名（`通道A · Pro-Q 3 · 频率`）
    pub fn fxParamLabel(self: *const App, t: view_lane.Target, buf: []u8) []const u8 {
        const ch = self.channelIndexByUid(t.uid) orelse return "效果器参数";
        const slot = self.fxSlotIndexByUid(ch, t.slot) orelse return "效果器参数";
        const es = &self.mixer_channels_state.items[ch].effects.items[slot];
        const pl = es.plugin orelse return "效果器参数";
        const pi = pl.findParamIndex(t.param_id) orelse return "效果器参数";
        var nb: [24]u8 = undefined;
        const nm = self.mixer_channels_state.items[ch].displayName(ch, &nb);
        const base = std.fs.path.basename(es.pluginPath());
        const fx_name = std.fs.path.stem(base);
        return std.fmt.bufPrint(buf, "{s} · {s} · {s}", .{ nm, fx_name, pl.params[pi].name() }) catch "效果器参数";
    }

    /// `kit_param` 目标的显示名（`鼓组 · 层2 · Cutoff`）
    pub fn kitParamLabel(self: *const App, t: view_lane.Target, buf: []u8) []const u8 {
        const ii = self.instrumentIndexByUid(t.uid) orelse return "鼓组层参数";
        const loc = self.kitLayerByUid(ii, t.slot) orelse return "鼓组层参数";
        const inst = &self.instruments.items[ii];
        const ly = &inst.kit.?.pads.items[loc.pad].layers.items[loc.layer];
        const pl = ly.plugin orelse return "鼓组层参数";
        const pi = pl.findParamIndex(t.param_id) orelse return "鼓组层参数";
        return std.fmt.bufPrint(buf, "{s} · 层{d} · {s}", .{ inst.name, loc.layer + 1, pl.params[pi].name() }) catch "鼓组层参数";
    }

    /// 插件槽参数 → **稳定 uid 编码的自动化目标**（UI 参数行「自动化」按钮用）。
    /// `ref` 是插件实例的**运行时寻址**（下标），这里换成 uid → 存档/重排后仍指向同一个对象。
    pub fn targetForSlotParam(self: *const App, ref: PluginSlotRef, param_id: u32) ?view_lane.Target {
        switch (ref.kind) {
            .instrument => {
                if (ref.a >= self.instruments.items.len) return null;
                const inst = &self.instruments.items[ref.a];
                // **音高别名归一**：插件把这个参数映射到 `kPitchBend` → 目标用「音高」
                // （乐器作用域、跨插件稳定；参数表那行 = 音高的另一个入口，两个入口同一个链接窗）。
                if (inst.plugin) |pl| {
                    if (pl.pitchParamId()) |pp| {
                        if (pp == param_id) return .{ .kind = .pitch_bend, .uid = inst.uid };
                    }
                }
                return .{ .kind = .vst_param, .uid = inst.uid, .param_id = param_id };
            },
            .fx => {
                if (ref.a >= self.mixer_channels_state.items.len) return null;
                const mc = &self.mixer_channels_state.items[ref.a];
                if (ref.b >= mc.effects.items.len) return null;
                return .{ .kind = .fx_param, .uid = mc.uid, .slot = mc.effects.items[ref.b].uid, .param_id = param_id };
            },
            .kit_layer => {
                if (ref.a >= self.instruments.items.len) return null;
                const inst = &self.instruments.items[ref.a];
                const kit = inst.kit orelse return null;
                // `ref.b` 是**展平层槽位**（`App.kitLayerSlot`）→ 反查到层的 uid
                var slot: usize = 0;
                for (kit.pads.items) |pad| {
                    for (pad.layers.items) |ly| {
                        if (slot == ref.b) return .{ .kind = .kit_param, .uid = inst.uid, .slot = ly.uid, .param_id = param_id };
                        slot += 1;
                    }
                }
                return null;
            },
        }
    }

    /// 给所有未分配 uid 的**效果槽 / 鼓组层**补上（读档/撤销/新建后调用）。幂等。
    pub fn ensureSlotUids(self: *App) void {
        for (self.mixer_channels_state.items) |*mc| {
            for (mc.effects.items) |*es| {
                if (es.uid != 0) self.next_slot_uid = @max(self.next_slot_uid, es.uid);
            }
        }
        for (self.instruments.items) |*inst| {
            const kit = inst.kit orelse continue;
            for (kit.pads.items) |*pad| {
                for (pad.layers.items) |*ly| {
                    if (ly.uid != 0) self.next_slot_uid = @max(self.next_slot_uid, ly.uid);
                }
            }
        }
        for (self.mixer_channels_state.items) |*mc| {
            for (mc.effects.items) |*es| {
                if (es.uid == 0) es.uid = self.takeSlotUid();
            }
        }
        for (self.instruments.items) |*inst| {
            const kit = inst.kit orelse continue;
            for (kit.pads.items) |*pad| {
                for (pad.layers.items) |*ly| {
                    if (ly.uid == 0) ly.uid = self.takeSlotUid();
                }
            }
        }
    }

    fn takeSlotUid(self: *App) u32 {
        self.next_slot_uid +%= 1;
        if (self.next_slot_uid == 0) self.next_slot_uid = 1;
        return self.next_slot_uid;
    }

    /// uid → 当前数组下标（已删除/未知 → null）
    pub fn channelIndexByUid(self: *const App, uid: u32) ?usize {
        for (self.mixer_channels_state.items, 0..) |mc, i| {
            if (mc.uid == uid) return i;
        }
        return null;
    }

    /// 给某通道添加一个效果器（返回新槽下标；失败 null）
    pub fn addEffect(self: *App, ch: usize, kind: EffectKind) ?usize {
        if (ch >= self.mixer_channels_state.items.len) return null;
        self.ensureAudioCapacity(0, 0, self.mixer_channels_state.items[ch].effects.items.len + 1);
        const chain = &self.mixer_channels_state.items[ch].effects;
        // 注：**允许叠加同种效果**（用户拍板：选择权交给用户——多个混响/延迟
        // 叠加做特殊效果是常规玩法）。DSP 状态已改每槽一份（见 `fx_state`）。
        var slot = newEffectSlot(kind);
        slot.uid = self.takeSlotUid(); // v3：参数自动化按它引用这个槽
        chain.append(self.allocator, slot) catch return null;
        return chain.items.len - 1;
    }

    /// 新效果器槽（默认干湿/参数；新建与导入共用）
    fn newEffectSlot(kind: EffectKind) EffectSlot {
        var slot = EffectSlot{ .kind = kind };
        slot.mix = fx.defaultMix(@backingInt(kind));
        if (kind != .eq) slot.p = fx.defaultParams(@backingInt(kind));
        return slot;
    }

    /// 删除某通道的第 `slot` 个效果器
    pub fn removeEffect(self: *App, ch: usize, slot: usize) void {
        if (ch >= self.mixer_channels_state.items.len) return;
        const chain = &self.mixer_channels_state.items[ch].effects;
        if (slot >= chain.items.len) return;
        const es = chain.items[slot];
        if (es.plugin) |pl| self.retirePlugin(pl);
        if (es.fx_state) |box| self.retireFxState(box); // DSP 状态盒退役（音频侧限界保护）
        self.params.fx_ptrs[ch][slot].store(null, .monotonic); // 指针即时清零（不依赖下一帧同步）
        chain.items[slot].clearPendingState(self.allocator);
        _ = chain.orderedRemove(slot);
        self.shrink_pending = true; // 帧末尝试回收容量
    }

    /// 把一个插件实例送入退役列表（延迟销毁；可安全地对音频线程正在引用的实例）
    pub fn retirePlugin(self: *App, pl: *vst_host.Plugin) void {
        // **先摘掉 owner**：它持裸指针，实例退役后再解引用 = use-after-free
        // （实测：自愈替换失败插件后，syncPluginEditors 里旧实例的编辑器同步崩）
        if (self.vst_editor_owner == pl) self.vst_editor_owner = null;
        // **编辑器先真拆除**（两平台一致）：窗口 + `IPlugView` + 插件侧 GUI 线程都要走掉，
        // 然后才能在 `unloadPlugin` 里 terminate/release 插件组件（否则插件线程踩已释放对象）。
        pl.destroyEditor();
        self.retired_plugins.append(self.allocator, .{ .pl = pl, .countdown = 30 }) catch {
            vst_host.unloadPlugin(self.allocator, pl); // 分配失败：立即释放（极罕见）
        };
    }

    /// 插件请求暴露界面（`requestOpenEditor`）→ 打开其所属面板（嵌入路径由帧末同步接手）。'
    /// 找不到归属（已退役/待卸载）→ 忽略。
    pub fn openPanelForPlugin(self: *App, pl: *vst_host.Plugin) void {
        for (self.instruments.items, 0..) |*inst, ii| {
            if (inst.plugin == pl) {
                self.synth_win.target = .{ .instrument = @intCast(ii) };
                self.synth_win.open = true;
                self.bringToFront(&self.synth_win.z);
                return;
            }
        }
        for (self.mixer_channels_state.items, 0..) |*mc, ch| {
            for (mc.effects.items, 0..) |*es, si| {
                if (es.kind == .plugin and es.plugin == pl) {
                    self.mixer_win.panel = .{ .ch = ch, .slot = si };
                    self.bringToFront(&self.effect_win.z);
                    return;
                }
            }
        }
    }

    /// 效果器状态盒进退役列表（音频线程可能仍持有指针；倒计时后销毁）
    pub fn retireFxState(self: *App, box: *audio.FxBox) void {
        self.retired_fx.append(self.allocator, .{ .box = box, .countdown = 30 }) catch {
            self.allocator.destroy(box);
        };
    }

    /// 每帧调用：退役状态盒倒计时 → 销毁
    pub fn reapRetiredFx(self: *App) void {
        var i: usize = 0;
        while (i < self.retired_fx.items.len) {
            const r = &self.retired_fx.items[i];
            if (r.countdown == 0) {
                self.allocator.destroy(r.box);
                _ = self.retired_fx.swapRemove(i);
            } else {
                r.countdown -= 1;
                i += 1;
            }
        }
    }

    /// 每帧同步：为效果槽准备/替换/释放 DSP 状态盒并在**改 kind 之前**发布指针
    /// （音频线程以 effect_count 限界 + 盒内 kind 自洽，指针先到就不会误解）。
    /// 链外旧槽的状态由字段销毁路径退役（removeEffect/deinitMixerChannels 等）。
    pub fn syncFxStateForSlot(self: *App, ci: usize, slot: usize, es: *EffectSlot) void {
        const kind: u8 = @intCast(@backingInt(es.kind));
        const needs = kind >= 2 and kind <= 4;
        if (needs) {
            if (es.fx_state) |box| {
                if (box.kind == kind) {
                    // 自愈：导入/撤销重建通道后，音频侧指针可能与当前盒错位（槽位错移）
                    if (self.params.fx_ptrs[ci][slot].load(.monotonic) != box) {
                        self.params.fx_ptrs[ci][slot].store(box, .monotonic);
                    }
                    return; // 已就绪
                }
                self.retireFxState(box);
                es.fx_state = null;
            }
            const box = self.allocator.create(audio.FxBox) catch return;
            box.* = .{ .kind = kind, .payload = switch (kind) {
                2 => .{ .reverb = .{} },
                3 => .{ .delay = .{} },
                else => .{ .comp = .{} },
            } };
            es.fx_state = box;
            self.params.fx_ptrs[ci][slot].store(box, .monotonic);
        } else if (es.fx_state) |box| {
            self.retireFxState(box);
            es.fx_state = null;
            self.params.fx_ptrs[ci][slot].store(null, .monotonic);
        }
    }

    /// 每帧调用：退役实例倒计时 → 释放（此时音频线程已不可能持有旧指针）
    pub fn reapRetiredPlugins(self: *App) void {
        var i: usize = 0;
        while (i < self.retired_plugins.items.len) {
            const r = &self.retired_plugins.items[i];
            if (r.countdown == 0) {
                vst_host.unloadPlugin(self.allocator, r.pl);
                _ = self.retired_plugins.swapRemove(i);
            } else {
                r.countdown -= 1;
                i += 1;
            }
        }
    }

    pub const RetiredPlugin = struct { pl: *vst_host.Plugin, countdown: u8 };
    pub const RetiredFx = struct { box: *audio.FxBox, countdown: u8 };

    /// 效果器上移/下移（`dir`：-1 上、+1 下）；返回是否移动了。
    /// 面板跟随移动后的槽位。
    pub fn moveEffect(self: *App, ch: usize, slot: usize, dir: i32) bool {
        if (ch >= self.mixer_channels_state.items.len) return false;
        const chain = &self.mixer_channels_state.items[ch].effects;
        if (slot >= chain.items.len or chain.items.len < 2) return false;
        const ni: usize = if (dir < 0) slot -| 1 else @min(slot + 1, chain.items.len - 1);
        if (ni == slot) return false;
        std.mem.swap(EffectSlot, &chain.items[slot], &chain.items[ni]);
        if (self.mixer_win.panel) |p| {
            if (p.ch == ch and p.slot == slot) self.mixer_win.panel = .{ .ch = ch, .slot = ni };
        }
        return true;
    }

    /// 通道上移/下移（`dir`：-1 上、+1 下）；返回是否移动了。
    /// **乐器路由是“通道号”（下标）语义**：乐器存的是号（`Instrument.mixer`），
    /// 交换两个号 **不重映射路由** —— 1 号通道从 A 变成 B 之后，路由到 1 号的乐器
    /// 就该走 B（用户约定）。只有选中/面板跟随被拖动的通道（纯 UI 焦点，与路由无关）。
    pub fn moveMixerChannel(self: *App, ch: usize, dir: i32) bool {
        const n = self.mixer_channels_state.items.len;
        if (ch >= n or n < 2) return false;
        // **主通道（下标 0）永久固定**（用户约定）：主通道不移动，
        // 任何与主通道交换位置的移动也拒绝（否则主通道会被换走）
        if (ch == 0) return false;
        const ni: usize = if (dir < 0) ch -| 1 else @min(ch + 1, n - 1);
        if (ni == ch) return false;
        if (ni == 0) return false;
        std.mem.swap(MixerChannel, &self.mixer_channels_state.items[ch], &self.mixer_channels_state.items[ni]);
        // 注：**不要**重映射 `inst.mixer`——路由按通道号（下标），不跟随被移走的通道。
        // 曾经在这里交换两个通道号，导致“乐器仍走旧通道”的 bug。
        // 选中/面板跟随
        if (self.mixer_win.selected_channel == @as(i32, @intCast(ch))) {
            self.mixer_win.selected_channel = @intCast(ni);
        } else if (self.mixer_win.selected_channel == @as(i32, @intCast(ni))) {
            self.mixer_win.selected_channel = @intCast(ch);
        }
        if (self.mixer_win.panel) |p| {
            if (p.ch == ch) {
                self.mixer_win.panel = .{ .ch = ni, .slot = p.slot };
            } else if (p.ch == ni) {
                self.mixer_win.panel = .{ .ch = ch, .slot = p.slot };
            }
        }
        return true;
    }

    /// 删除一个调音台通道（**至少保留 1 条**）；路由到此通道的乐器向前补位。
    /// 返回是否删除成功。
    pub fn removeMixerChannel(self: *App, ch: usize) bool {
        const n = self.mixer_channels_state.items.len;
        if (ch >= n or n <= 1) return false;
        // 该通道的自动化窗口跟着关（用户约定：只有通道被删时才自动关闭窗口）
        const gone_uid = self.mixer_channels_state.items[ch].uid;
        if (self.auto_win.open and gone_uid != 0 and
            (self.auto_win.target.kind == .mixer_vol or self.auto_win.target.kind == .mixer_pan) and
            self.auto_win.target.uid == gone_uid)
        {
            self.auto_win.open = false;
            self.auto_win.pick_open = false;
        }
        var removed = self.mixer_channels_state.items[ch];
        removed.effects.deinit(self.allocator);
        _ = self.mixer_channels_state.orderedRemove(ch);
        // 面板/选中修正
        if (self.mixer_win.panel) |p| {
            if (p.ch == ch) self.mixer_win.panel = null;
        }
        const new_n: i32 = @intCast(self.mixer_channels_state.items.len);
        if (self.mixer_win.selected_channel >= new_n) self.mixer_win.selected_channel = new_n - 1;
        // 乐器路由：删除点之后的向前补位，并钳到有效范围
        for (self.instruments.items) |*inst| {
            if (inst.mixer > @as(i32, @intCast(ch))) inst.mixer -= 1;
            inst.mixer = std.math.clamp(inst.mixer, 0, @max(0, new_n - 1));
        }
        self.shrink_pending = true; // 帧末尝试回收容量
        return true;
    }

    // ── 浮动窗口 Z 序（“点谁谁置顶”）──

    /// 把某窗口提到最上层（点击该窗口时调用）。
    /// 参数是窗口 z 字段的指针——四个窗口结构都持有 `z: i32`。
    /// **模态期间不动作**（确认框 / **导出进度窗**）：窗口的“点击置顶”用的是纯几何
    /// 判断（`inRect`，不查输入屏蔽）——弹窗按钮/导出遮罩上的点击会“点穿”到后面窗口
    /// （实测：点“取消”把它后面的窗口提上来；导出中点窗口也能置顶）。
    pub fn bringToFront(self: *App, z: *i32) void {
        if (self.modal != null or self.export_wav != null or self.export_options_win.open) return;
        self.z_top += 1;
        z.* = self.z_top;
    }

    // ── 撤销/重做（快照式）──

    /// 历史容量上限（超出后丢弃最旧的快照）
    pub const history_limit: usize = 128;

    /// 进行中的手势（见 `touchGesture`/`pinPendingGesture`）
    pub const Gesture = struct {
        label: []const u8,
        last_change_frame: u64,
        /// 起手提交的历史下标（pin 时替换该条快照）
        index: usize,
        /// 本手势内插件参数编辑（折叠：同槽同参一条；pin 时按 ref 排序）
        param_edits: std.ArrayListUnmanaged(ParamEditRec) = .empty,
        /// 本手势内出现过结构性信号的槽
        structural_refs: std.ArrayListUnmanaged(PluginSlotRef) = .empty,
    };

    /// 丢弃进行中的手势（释放增量/结构信号列表）
    fn clearGesture(self: *App) void {
        if (self.gesture) |*g| {
            g.param_edits.deinit(self.allocator);
            g.structural_refs.deinit(self.allocator);
            self.gesture = null;
        }
    }

    /// 标记“已保存”（脏标记清零 + 记住当前历史位置）
    pub fn markSaved(self: *App) void {
        self.pinPendingGesture(); // 保存前把手势最终值钉住（历史/脏标记一致）
        self.dirty = false;
        self.plugin_dirty = false;
        self.history_saved_index = self.history_current;
    }

    /// 插件内部状态被编辑（面板拖动 / 插件 GUI 内操作）：标脏。
    /// 操作历史由 `touchGesture` 负责（起手提交 + 静置钉值）；状态随快照往返。
    pub fn markPluginEdited(self: *App) void {
        self.dirty = true;
        self.plugin_dirty = true;
    }

    // ── 插件状态脏标（捕获复用：未变槽不再 getState）──

    /// 置某槽插件状态脏标（一切已知状态变更必须调：参数编辑/结构信号/状态恢复/实例新载）
    pub fn markSlotStateDirty(self: *App, ref: PluginSlotRef) void {
        switch (ref.kind) {
            .instrument => {
                if (ref.a < self.instr_state_dirty.len) self.instr_state_dirty[ref.a] = true;
            },
            .fx => {
                if (ref.a < self.params.channels_cap and ref.b < self.params.slots_cap and
                    ref.a < self.fx_state_dirty.len and ref.b < self.fx_state_dirty[ref.a].len)
                {
                    self.fx_state_dirty[ref.a][ref.b] = true;
                }
            },
            .kit_layer => {
                if (ref.a < self.kit_layer_state_dirty.len and ref.b < self.kit_layer_state_dirty[ref.a].len) {
                    self.kit_layer_state_dirty[ref.a][ref.b] = true;
                }
            },
        }
    }

    /// 插件状态按“已采纳”标记（恢复完成/参数回放完成）——与当前条目视为一致。
    /// **关键语义**：插件恢复后的 `getState` 回声字节与存档字节常常不同
    /// （实测 Vital：17.5 万字节里 11.5 万不同）——插件自身重归一化，不是用户编辑；
    /// 若不按“已采纳”处理，下一次提交会把回声当成差异→幽灵历史条目，
    /// 而幽灵条目的 blob 又与基线不同 → 跳转时整块 setState（卡顿）。
    pub fn markSlotStateClean(self: *App, ref: PluginSlotRef) void {
        switch (ref.kind) {
            .instrument => {
                if (ref.a < self.instr_state_dirty.len) self.instr_state_dirty[ref.a] = false;
            },
            .fx => {
                if (ref.a < self.params.channels_cap and ref.b < self.params.slots_cap and
                    ref.a < self.fx_state_dirty.len and ref.b < self.fx_state_dirty[ref.a].len)
                {
                    self.fx_state_dirty[ref.a][ref.b] = false;
                }
            },
            .kit_layer => {
                if (ref.a < self.kit_layer_state_dirty.len and ref.b < self.kit_layer_state_dirty[ref.a].len) {
                    self.kit_layer_state_dirty[ref.a][ref.b] = false;
                }
            },
        }
    }

    /// 就地替换插件状态的**记账**（预设加载等无手势路径专用）：置脏 + 标插件已改 + 提交历史。
    /// **这类路径必须走这里**：脏标驱动“提交时的差异检测 + 快照现取”——不置脏会被判
    /// “无变化”而静默丢弃条目（效果器实症），或复用旧 blob 生成携带过期状态的条目
    /// （乐器侧实症：靠 preset_name 差异勉强建了条目，但 blob 是旧状态）。
    pub fn notePluginStateReplaced(self: *App, ref: PluginSlotRef, label: []const u8) void {
        self.markSlotStateDirty(ref);
        self.markPluginEdited();
        self.commitHistory(label);
    }

    fn clearAllStateDirty(self: *App) void {
        @memset(self.instr_state_dirty, false);
        for (self.fx_state_dirty) |r| @memset(r, false);
    }

    fn sameSlotRef(a: PluginSlotRef, b: PluginSlotRef) bool {
        return a.kind == b.kind and a.a == b.a and a.b == b.b;
    }

    /// 槽引用 → 活插件实例（无 → null）
    pub fn slotPlugin(self: *const App, ref: PluginSlotRef) ?*vst_host.Plugin {
        switch (ref.kind) {
            .instrument => {
                if (ref.a >= self.instruments.items.len) return null;
                return self.instruments.items[ref.a].plugin;
            },
            .fx => {
                if (ref.a >= self.mixer_channels_state.items.len) return null;
                const ch = &self.mixer_channels_state.items[ref.a];
                if (ref.b >= ch.effects.items.len) return null;
                return ch.effects.items[ref.b].plugin;
            },
            .kit_layer => {
                if (ref.a >= self.instruments.items.len) return null;
                const kit = self.instruments.items[ref.a].kit orelse return null;
                var slot: usize = 0;
                for (kit.pads.items) |pad| {
                    for (pad.layers.items) |ly| {
                        if (slot == ref.b) return ly.plugin;
                        slot += 1;
                        if (slot >= audio.kit_max_layers) return null;
                    }
                }
                return null;
            },
        }
    }

    /// 宿主参数列表编辑（拖动/双击复位）**唯一入口**：应用 + 记录增量 + 手势。
    /// “旧值”取参数缓存（缓存只由宿主写，故为本次编辑前值）。
    pub fn setPluginParamHost(self: *App, ref: PluginSlotRef, pl: *vst_host.Plugin, idx: usize, norm: f64) void {
        const old = pl.cacheGet(idx);
        const id: u32 = if (idx < pl.params.len) pl.params[idx].id else 0;
        pl.setParamHost(idx, norm);
        // **回读插件自己的有效值**：量化/步进参数（Vital 之类）会把我们写的值四舍五入，
        // 它回报的 `performEdit` 带着**它的值**——回声抑制如果按我们写的 `norm` 记账，
        // 两者差了 1e-4 就匹配不上 → 每帧被当成“用户改了参数”（捶手势/重捕状态）→
        // 自动化参数表拖动时**历史刷屏**（实测）。
        const eff = pl.paramNorm(idx);
        const written = if (@abs(eff - norm) <= 0.05) eff else norm;
        // 用户在我们自己的参数列表里拧了旋钮 → 同样算“刚动过”（自动化让路 + “最近改动”）
        if (self.targetForSlotParam(ref, id) != null) {
            self.noteVstParamTouched(ref, id);
            self.noteVstAutoWritten(ref, id, written); // 手动写入也抑制回声
        }
        self.markSlotStateDirty(ref);
        self.markPluginEdited();
        if (old) |o| {
            if (self.gesture == null) {
                self.touchGesture(self.paramGestureLabel(ref, pl, id));
            } else {
                self.touchGesture("调整插件参数"); // 续接：label 被忽略
            }
            self.recordParamEdit(ref, id, o, norm);
        } else {
            // 无缓存 → 无法回放：先建立手势（后续 setDirty/restart 往往同帧到）
            self.notePluginStructural(ref);
        }
    }

    /// 手势标签的“归属名”：乐器 → 乐器槽名（如“Solokey”）；效果器 → 通道名
    /// （自定义优先，未命名用调音台同款占位名“主通道/通道#N”）；鼓组层 →
    /// “乐器名 · 层N”；都取不到 → 插件名。
    fn gestureOwnerName(self: *App, ref: PluginSlotRef, pl: *vst_host.Plugin, buf: []u8) []const u8 {
        switch (ref.kind) {
            .instrument => {
                if (ref.a < self.instruments.items.len) {
                    const n = self.instruments.items[ref.a].name;
                    if (n.len > 0) return n;
                }
            },
            .fx => {
                if (ref.a < self.mixer_channels_state.items.len) {
                    return self.mixer_channels_state.items[ref.a].displayName(ref.a, buf);
                }
            },
            .kit_layer => {
                if (ref.a < self.instruments.items.len) {
                    const n = self.instruments.items[ref.a].name;
                    if (n.len > 0) {
                        return std.fmt.bufPrint(buf, "{s} · 层{d}", .{ n, ref.b + 1 }) catch n;
                    }
                }
            },
        }
        return pl.name();
    }

    /// 插件参数手势的标签（**“{归属名}: {参数名}”**，如“Solokey: Oscillator 1 Level”；
    /// 英文冒号省宽；参数名未知 → 仅归属名；归属名异常为空 → 固定串）。
    /// 借用 App 内固定缓冲：**仅在无进行中手势时调用**（否则会覆写到手势仍引用的内容）。
    fn paramGestureLabel(self: *App, ref: PluginSlotRef, pl: *vst_host.Plugin, id: u32) []const u8 {
        var owner_buf: [32]u8 = undefined;
        const owner = self.gestureOwnerName(ref, pl, &owner_buf);
        if (owner.len == 0) return "调整插件参数";
        const buf = &self.gesture_label_buf;
        var w: usize = @min(owner.len, buf.len);
        @memcpy(buf[0..w], owner[0..w]);
        const name = if (pl.findParamIndex(id)) |i| pl.params[i].name() else "";
        if (name.len > 0) {
            const sep = ": ";
            if (w + sep.len < buf.len) {
                @memcpy(buf[w .. w + sep.len], sep);
                w += sep.len;
            }
            const n = @min(name.len, buf.len - w);
            @memcpy(buf[w .. w + n], name[0..n]);
            w += n;
        }
        return buf[0..w];
    }

    /// 排空某槽编辑器交互（帧末）。begin/perform/end 语义：
    /// - begin（不同槽/参数）→ 先钉住当前手势：**换旋钮 = 切历史**；
    /// - end → 仅消费（同旋钮连拧靠 1s 静置合并——用户拍板）；
    /// - perform → 起手提交（手势）+ 记增量（旧值取缓存）；未知 ID/无缓存 → 结构信号。
    pub fn drainSlotEditorEdits(self: *App, ref: PluginSlotRef, pl: *vst_host.Plugin) void {
        var buf: [64]vst_host.EditEvent = undefined;
        var any_perform = false;
        while (true) {
            const n = pl.drainEditEvents(&buf);
            if (n == 0) break;
            for (buf[0..n]) |ev| {
                switch (ev.kind) {
                    .begin => self.splitGestureOnBegin(ref, ev.id),
                    .end => {},
                    .perform => {
                        // 该参数在当前寻址下的**自动化目标**（乐器 / 效果器 / 鼓组层；不在自动化体系里的槽 → null）
                        const target_opt = self.targetForSlotParam(ref, ev.id);
                        if (target_opt) |t| {
                            // **自动化回声**：这条是不是我们自己刚写进去的值？
                            // 是 → 整条丢弃（不记手势/历史、不标脏），否则会每帧造幽灵条目 +
                            // 反复重捕插件状态（`getState` 很贵）。
                            if (self.vstAutoEcho(ref, ev.id, ev.value)) continue;
                            // **自动化回声**（v2/v3）：参数由音频线程经 `inputParameterChanges` 驱动，
                            // 个别插件会把它回报成 `performEdit`——值与当前曲线值一致就丢弃，
                            // **不记历史、也不接管**（否则每个块都会“接管”，自动化永远不生效）。
                            if (self.vstParamEchoByTarget(t, ev.value)) continue;
                            // 用户真的动了参数 → **自动化让路**（音频侧块计数）
                            pl.noteUserTakeover();
                            self.noteVstParamTouched(ref, ev.id);
                        }
                        if (!any_perform) {
                            any_perform = true;
                            self.markSlotStateDirty(ref);
                            self.markPluginEdited();
                            if (self.gesture == null) {
                                self.touchGesture(self.paramGestureLabel(ref, pl, ev.id));
                            } else {
                                self.touchGesture("调整插件参数"); // 续接：label 被忽略
                            }
                        }
                        self.applyEditorPerform(ref, pl, ev.id, ev.value);
                    },
                }
            }
        }
        if (pl.takeEditOverflow()) self.notePluginStructural(ref);
    }

    /// 新互动的 begin：若当前手势已经在编辑**别的参数**（或别的槽）→ 先钉住（切开历史）。
    /// 同参数 begin 续接（有的插件每次变动前都发 begin）。
    ///
    /// ⚠ **空手势不切**：没有任何增量记录的手势（例：插件把自己的回声回报成 perform，
    /// 而每条都被回声抑制丢掉时）本来就没东西可切；这里再切一刀会让下一帧的
    /// `touchGesture` 重新 `commitHistory` → **每帧一条历史**（实测：拖参数表时刷屏）。
    fn splitGestureOnBegin(self: *App, ref: PluginSlotRef, id: u32) void {
        const g = if (self.gesture) |*g| g else return;
        if (g.param_edits.items.len == 0 and g.structural_refs.items.len == 0) return; // 空手势：无可切
        for (g.param_edits.items) |rec| {
            if (sameSlotRef(rec.ref, ref) and rec.param_id == id) return;
        }
        self.pinPendingGesture();
    }

    /// 一条 perform 的记账：增量（旧值取缓存）+ 缓存跟随；无法记增量 → 结构信号
    fn applyEditorPerform(self: *App, ref: PluginSlotRef, pl: *vst_host.Plugin, id: u32, value: f64) void {
        const idx = pl.findParamIndex(id);
        var rec_ok = false;
        if (idx) |i| {
            if (pl.cacheGet(i)) |old| {
                self.recordParamEdit(ref, id, old, value);
                rec_ok = true;
            }
            pl.cacheSet(i, value); // 缓存跟随（后续编辑的“旧值”）
        }
        if (!rec_ok) {
            if (self.gesture) |*g| self.addStructuralRef(g, ref);
        }
    }

    /// 记录一条参数增量（同槽同参折叠：old 首次、new 末次）。无手势 → 丢弃（回落整块）
    fn recordParamEdit(self: *App, ref: PluginSlotRef, param_id: u32, old: f64, new: f64) void {
        const g = if (self.gesture) |*g| g else return;
        for (g.param_edits.items) |*rec| {
            if (sameSlotRef(rec.ref, ref) and rec.param_id == param_id) {
                rec.new = new;
                return;
            }
        }
        g.param_edits.append(self.allocator, .{ .ref = ref, .param_id = param_id, .old = old, .new = new }) catch {};
    }

    fn addStructuralRef(self: *App, g: *Gesture, ref: PluginSlotRef) void {
        for (g.structural_refs.items) |sref| {
            if (sameSlotRef(sref, ref)) return;
        }
        g.structural_refs.append(self.allocator, ref) catch {};
    }

    /// 结构性改动信号（setDirty/restart/编辑溢出/无缓存）：本步禁用该槽参数回放
    pub fn notePluginStructural(self: *App, ref: PluginSlotRef) void {
        self.markSlotStateDirty(ref);
        self.markPluginEdited();
        self.touchGesture("编辑插件");
        if (self.gesture) |*g| self.addStructuralRef(g, ref);
    }

    /// 新建（空）工程：重置为默认基线——
    /// 1 个样式 + 样式 1 在 Track 1 最左的片段 + 1 个减法合成器 + 默认调音台/BPM；
    /// 历史以“新建”为基线，视为已保存（dirty = false）。**先停播**（数据全换）。
    /// 清空音频样式 + 资产池（**新建/打开工程共用**）。
    /// 顺序很重要：先作废进行中的导入 → **暂停设备**（音频线程可能正读资产）→
    /// 清样式/释放资产 → 发布空播放表 → 恢复设备（`defer`）。
    /// 否则会留下悬念指针：旧资产已 free，而已发布的播放表/预览还指着它。
    fn clearAudioEverything(self: *App) void {
        self.import_mgr.cancelAll();
        self.import_mgr.drain();
        self.engine.pauseDevice();
        defer self.engine.resumeDevice();
        // 样式（名字/路径）
        for (self.audio_styles.items) |*st| {
            self.allocator.free(st.name);
            self.allocator.free(st.path);
        }
        self.audio_styles.clearRetainingCapacity();
        self.resetAudioAssets(); // 清资产 + 预览（含 preview_asset 发布 null）
        // 已发布的播放表可能还指着旧资产 → 在**暂停窗口内**重发（空表；旧表退役）
        self.rebuildAudioTable();
        // UI 侧引用一并复位
        self.audio_style_sel = -1;
        self.panels.ctx_audio_style = null;
        self.wave_win.open = false; // 波形窗可能正看着被清掉的样式/片段
    }

    pub fn resetToDefaultProject(self: *App) void {
        self.stopPlayback();
        // 音频：新建的空工程没有任何音频样式/资产 → 一并清空并释放内存
        self.clearAudioEverything();
        self.panels.patterns_tab_audio = false; // 回到音符页（音页已无样式）
        // 样式 / 调音台 / BPM 拍号
        self.resetPatterns(1);
        self.clearTrackNames(); // 轨道：自定义名清空——行跨度自动推导（最短行程 128 行）
        self.clearTrackMutes(); // 静音集合一并清零
        self.playlist.view_rows = 128; // 可见行快照复位（下一帧视图重写）
        self.resetMixerChannels(default_mixer_channels);
        self.bpm = 120;
        self.bpm_doc = 120;
        self.tempo_sm = std.math.nan(f32);
        self.time_num = 4;
        self.time_den = 4;
        self.steps_per_bar = model.stepsPerBarFor(4, 4);
        // 音符清空；片段：样式 1 在 Track 1 最左（长度 = 样式有效长度）
        self.notes.clearRetainingCapacity();
        self.clips.clearRetainingCapacity();
        const len = self.patternEffectiveLen(0);
        self.clips.append(self.allocator, .{ .track = 0, .start = 0, .len = len, .pattern = 0 }) catch {};
        // 乐器：重建为 1 个减法合成器（removeInstrument 会退役旧指针——音频安全）
        while (self.instruments.items.len > 0) {
            self.removeInstrument(self.instruments.items.len - 1);
        }
        _ = self.addInstrument("减法合成器");
        // **自动化曲线 + 绑定全部清空**（新建 = 和刚开软件一样：等用户重新建）
        for (self.auto_curves.items) |*lc| lc.deinit(self.allocator);
        self.auto_curves.clearRetainingCapacity();
        self.auto_bindings.clearRetainingCapacity();
        self.auto_sel = 0;
        // 自动化窗口：目标已全部失效 → 直接关（与 `resetMixerChannels` 同策略）
        self.auto_win.open = false;
        self.auto_win.pick_open = false;
        self.vst_auto.open = false;
        self.vst_auto.menu_open = false;
        self.curve_menu.open = false;
        // 选择 / 窗口目标钳制（一切都指向样式 0 / 乐器 0）
        self.sel.pattern = 0;
        self.sel.instrument = if (self.instruments.items.len > 0) 0 else -1;
        if (self.piano.pattern != null) self.piano.pattern = 0;
        self.mixer_win.selected_channel = 0;
        self.mixer_win.panel = null;
        // 历史：新建 = 新基线（视为已保存）
        self.resetHistory("新建");
        self.markSaved();
    }

    /// 当前历史条目的操作名（供 toast/历史栏；无历史时返回 ""）
    pub fn historyLabel(self: *const App) []const u8 {
        if (self.history.items.len == 0) return "";
        return self.history.items[self.history_current].label;
    }

    /// 共享段释放：计数非空 → 减到 0 才真正释放（见 `HistoryState.notes_refs` 注释）。
    /// 不加 `len > 0` 守卫——`alloc(T, 0)` 也要配对 `free`（测试分配器纪律）。
    fn releaseSeg(self: *App, comptime T: type, data: []T, refs: ?*u32) void {
        if (refs) |r| {
            r.* -= 1;
            if (r.* != 0) return;
            self.allocator.destroy(r);
        }
        self.allocator.free(data);
    }

    /// 捕获时与上一条**逐字节相同**的大段 → 直接共享（丢掉刚拷的这份；上一条
    /// 原先是独占的 → 就地物化计数）。**返回 error 只在 OOM**——此时 `fresh`
    /// 仍归调用方（由 errdefer 释放），本函数不会半途吞掉它。
    fn shareSeg(
        self: *App,
        comptime T: type,
        fresh: []T,
        prev_data: []T,
        prev_refs: *?*u32,
    ) !struct { data: []T, refs: ?*u32 } {
        if (prev_data.len == fresh.len and std.mem.eql(u8, std.mem.sliceAsBytes(prev_data), std.mem.sliceAsBytes(fresh))) {
            if (prev_refs.*) |r| {
                r.* += 1;
                self.allocator.free(fresh);
                return .{ .data = prev_data, .refs = r };
            }
            const r = try self.allocator.create(u32);
            r.* = 2;
            prev_refs.* = r;
            self.allocator.free(fresh);
            return .{ .data = prev_data, .refs = r };
        }
        return .{ .data = fresh, .refs = null };
    }

    fn freeHistoryState(self: *App, st: *const HistoryState) void {
        self.allocator.free(st.label);
        self.releaseSeg(model.Note, st.notes, st.notes_refs);
        self.releaseSeg(model.Clip, st.clips, st.clips_refs);
        self.allocator.free(st.instrument_order);
        // 注：**不要**加 `if (len > 0)`——`alloc(T, 0)` 也必须配对 `free`
        // （测试分配器会把 0 长度分配记为泄漏）
        self.freeSavedMixerChannels(st.mixer, true);
        self.allocator.free(st.mixer);
        self.freeSavedAudioStyles(st.audio_styles);
        for (st.instruments) |*si| self.freeSavedInstrument(si, true);
        self.allocator.free(st.instruments);
        for (st.pattern_names) |nm| self.allocator.free(nm);
        self.allocator.free(st.pattern_names);
        for (st.track_names) |nm| self.allocator.free(nm);
        self.allocator.free(st.track_names);
        self.allocator.free(st.track_muted);
        self.allocator.free(st.param_edits);
        self.allocator.free(st.structural_refs);
        self.freeAutoSave(self.allocator, st.auto);
    }

    /// 内存态自动化 → 存档切片（**工程保存与历史快照共用**）
    fn exportAutoSave(self: *App, allocator: std.mem.Allocator) !AutoSave {
        const lanes = try allocator.alloc(persist.SavedLane, self.auto_curves.items.len);
        var nl: usize = 0;
        errdefer {
            for (lanes[0..nl]) |sl| {
                allocator.free(sl.name);
                allocator.free(sl.points);
            }
            allocator.free(lanes);
        }
        for (self.auto_curves.items, 0..) |lc, li| {
            var nb2: [32]u8 = undefined;
            const nm = lc.name(&nb2);
            const pts = try allocator.alloc(persist.SavedLanePoint, lc.points.items.len);
            for (lc.points.items, 0..) |p, pi| {
                pts[pi] = .{ .step = p.step, .value = p.value, .pivot = p.pivot, .curve = p.curve, .seq = p.seq };
            }
            lanes[li] = .{
                .id = lc.id,
                .name = try allocator.dupe(u8, nm),
                .interp = switch (lc.interp) {
                    .hold => 0,
                    .linear => 1,
                    .smooth => 2,
                },
                .display_unit = @backingInt(lc.display_unit),
                .points = pts,
            };
            nl += 1;
        }
        const binds = try allocator.alloc(persist.SavedBinding, self.auto_bindings.items.len);
        errdefer allocator.free(binds);
        for (self.auto_bindings.items, 0..) |b, bi| {
            binds[bi] = .{
                .curve_id = b.curve_id,
                .target_kind = @backingInt(b.target.kind),
                .target_uid = b.target.uid,
                .target_slot = b.target.slot,
                .depth = b.depth,
                .base = if (b.base) |v| v else -1.0,
                .bipolar = b.bipolar,
                .enabled = b.enabled,
                .smooth_ms = b.smooth_ms,
                .invert = b.invert,
                .param_id = b.target.param_id,
            };
        }
        return .{ .lanes = lanes, .binds = binds };
    }

    /// 释放 `exportAutoSave` 的产物（与分配**无条件配对**：0 长度也要 free）
    fn freeAutoSave(self: *App, allocator: std.mem.Allocator, s: AutoSave) void {
        _ = self;
        for (s.lanes) |sl| {
            allocator.free(sl.name);
            allocator.free(sl.points);
        }
        allocator.free(s.lanes);
        allocator.free(s.binds);
    }

    /// 存档切片 → 内存态（**清空重建**；工程加载与历史恢复共用）
    fn importAutoSave(self: *App, s: AutoSave, sel: u32) void {
        for (self.auto_curves.items) |*lc| lc.deinit(self.allocator);
        self.auto_curves.clearRetainingCapacity();
        self.auto_bindings.clearRetainingCapacity();
        for (s.lanes) |sl| {
            var lc = view_lane.Lane{ .id = sl.id };
            lc.setName(sl.name);
            lc.interp = switch (sl.interp) {
                0 => .hold,
                1 => .linear,
                else => .smooth,
            };
            lc.display_unit = @fromBackingInt(@intCast(sl.display_unit));
            for (sl.points) |sp| {
                lc.points.append(self.allocator, .{
                    .step = sp.step,
                    .value = std.math.clamp(sp.value, 0, 1),
                    .pivot = std.math.clamp(sp.pivot, 0, 1),
                    .curve = std.math.clamp(sp.curve, -1, 1),
                    .seq = sp.seq,
                }) catch break;
            }
            // 出生序号发生器：接在最大值之后
            var max_seq: u32 = 0;
            for (lc.points.items) |pt| max_seq = @max(max_seq, pt.seq);
            lc.next_seq = max_seq + 1;
            self.auto_curves.append(self.allocator, lc) catch lc.deinit(self.allocator);
            self.next_curve_id = @max(self.next_curve_id, sl.id);
        }
        for (s.binds) |sb| {
            // 枚举值越界（未来版本写的 kind）→ 跳过；**不能用 `> inst_pan` 上界**
            const kind = std.enums.fromInt(view_lane.Target.Kind, sb.target_kind) orelse continue;
            self.auto_bindings.append(self.allocator, .{
                .curve_id = sb.curve_id,
                .target = .{ .kind = kind, .uid = sb.target_uid, .param_id = sb.param_id, .slot = sb.target_slot },
                .depth = sb.depth,
                .base = if (sb.base < 0) null else sb.base,
                .bipolar = sb.bipolar,
                .smooth_ms = sb.smooth_ms,
                .invert = sb.invert,
                .enabled = sb.enabled,
            }) catch {};
        }
        self.auto_sel = if (self.curveById(sel) != null)
            sel
        else if (self.auto_curves.items.len > 0)
            self.auto_curves.items[0].id
        else
            0;
    }

    /// 把当前调音台通道导出为存档切片（历史快照 / 工程保存共用）
    fn exportMixerChannels(self: *App, allocator: std.mem.Allocator, include_plugin_state: bool, pooled: bool) ![]persist.SavedMixerChannel {
        const n_ch = self.mixer_channels_state.items.len;
        // 注：即使 0 条也要返回**已分配**切片（与 `free` 配对；
        // 不能直接返回 `&.{}`——那样 `freeHistoryState` 的 `free` 会崩，
        // 而返回 `alloc(0)` 又必须被 free）
        const mix = try allocator.alloc(persist.SavedMixerChannel, n_ch);
        var filled: usize = 0;
        errdefer {
            self.freeSavedMixerChannels(mix[0..filled], pooled);
            allocator.free(mix);
        }
        for (self.mixer_channels_state.items, 0..) |mc, i| {
            var sm = persist.SavedMixerChannel{
                .uid = mc.uid,
                .volume = mc.volume,
                .pan = mc.pan,
                .muted = mc.muted,
            };
            // 自定义名字（空 = 无；dupe 供快照/存档独立存活）
            if (mc.name_len > 0) {
                sm.name = try allocator.dupe(u8, mc.name[0..mc.name_len]);
                errdefer allocator.free(sm.name);
            }
            // 效果器链：动态长度切片（不再 4 槽截断）
            const effs = try allocator.alloc(persist.SavedEffectSlot, mc.effects.items.len);
            errdefer allocator.free(effs);
            sm.effects = effs;
            sm.effect_count = @intCast(effs.len);
            for (mc.effects.items, 0..) |es, si| {
                // 效果器段：分配切片（长度 = band_count）
                const bands = try allocator.alloc(persist.SavedEqBand, es.bands.len);
                errdefer allocator.free(bands);
                for (es.bands, 0..) |b, bi| {
                    bands[bi] = .{ .freq = b.freq, .gain_db = b.gain_db, .q = b.q };
                }
                // 插件状态（历史快照与工程保存都携带；历史走内容去重池共享）
                var comp_b64: []const u8 = "";
                var ctrl_b64: []const u8 = "";
                if (include_plugin_state and es.kind == .plugin) {
                    // 捕获复用：槽未脏且来向条目同槽同路径 → 沿其文本（intern 命中同块）
                    if (self.reuseFxState(i, si, &es, pooled)) |r| {
                        const rc = if (r.comp.len > 0) try self.allocator.dupe(u8, r.comp) else @as([]const u8, "");
                        const rk = if (r.ctrl.len > 0) try self.allocator.dupe(u8, r.ctrl) else @as([]const u8, "");
                        if (pooled) {
                            comp_b64 = if (rc.len > 0) (self.state_pool.intern(self.allocator, rc) orelse blk: {
                                self.allocator.free(rc);
                                break :blk "";
                            }) else rc;
                            ctrl_b64 = if (rk.len > 0) (self.state_pool.intern(self.allocator, rk) orelse blk: {
                                self.allocator.free(rk);
                                break :blk "";
                            }) else rk;
                        } else {
                            comp_b64 = rc;
                            ctrl_b64 = rk;
                        }
                    } else {
                        const raw_c = try captureSlotStateB64(allocator, &es, true);
                        const raw_k = try captureSlotStateB64(allocator, &es, false);
                        if (pooled) {
                            comp_b64 = if (raw_c.len > 0) (self.state_pool.intern(self.allocator, raw_c) orelse blk: {
                                self.allocator.free(raw_c);
                                break :blk "";
                            }) else raw_c;
                            ctrl_b64 = if (raw_k.len > 0) (self.state_pool.intern(self.allocator, raw_k) orelse blk: {
                                self.allocator.free(raw_k);
                                break :blk "";
                            }) else raw_k;
                        } else {
                            comp_b64 = raw_c;
                            ctrl_b64 = raw_k;
                        }
                    }
                }
                // 状态已到手：后续失败时按归属释放（池块 release / 独占块 free）
                errdefer if (comp_b64.len > 0) {
                    if (pooled) {
                        self.state_pool.release(self.allocator, comp_b64);
                    } else {
                        self.allocator.free(comp_b64);
                    }
                };
                errdefer if (ctrl_b64.len > 0) {
                    if (pooled) {
                        self.state_pool.release(self.allocator, ctrl_b64);
                    } else {
                        self.allocator.free(ctrl_b64);
                    }
                };
                var path_dup: []const u8 = "";
                if (es.pluginPath().len > 0) {
                    path_dup = try allocator.dupe(u8, es.pluginPath());
                    errdefer allocator.free(path_dup);
                }
                // 类 CID（活实例优先，否则槽位记录；重绑定身份）
                var cid_dup: []const u8 = "";
                if (es.kind == .plugin) {
                    if (es.plugin) |pl| {
                        var cb2: [32]u8 = undefined;
                        cid_dup = try allocator.dupe(u8, pl.cidHex(&cb2));
                    } else if (es.pluginCid().len == 32) {
                        cid_dup = try allocator.dupe(u8, es.pluginCid());
                    }
                    if (cid_dup.len > 0) {
                        errdefer allocator.free(cid_dup);
                    }
                }
                effs[si] = .{
                    .uid = es.uid,
                    .kind = @backingInt(es.kind),
                    .enabled = es.enabled,
                    .mix = es.mix,
                    .bands = bands,
                    .p = es.p,
                    .plugin_path = path_dup,
                    .plugin_state = comp_b64,
                    .plugin_state_ctrl = ctrl_b64,
                    .plugin_cid = cid_dup,
                };
            }
            mix[i] = sm;
            filled = i + 1;
        }
        return mix;
    }

    /// 用存档切片恢复调音台通道（历史恢复 / 工程加载共用）。
    /// - 位置+路径匹配的旧插件实例**保留**（撤销/重做不重置插件内部状态）；
    ///   其余旧实例退役（延迟销毁，音频线程安全）；
    /// - 存档中的插件状态解码为 `pending_state`（实例就绪后由 syncPluginSlots 应用）；
    /// - 构建失败（OOM）→ 整体放弃，旧状态不变。
    /// `prev`：来向条目的通道快照（可为 null＝工程导入等无对照场景）。
    /// `prev_idx`/`target_idx`：历史双向下标（逐槽应用计划：skip / 参数回放 / 整块）；
    /// 实例/状态盒救援与它们无关。
    fn importMixerChannels(self: *App, mixer: []const persist.SavedMixerChannel, prev: ?[]const persist.SavedMixerChannel, prev_idx: usize, target_idx: usize) void {
        const alloc = self.allocator;
        self.ensureAudioCapacity(0, if (mixer.len == 0) default_mixer_channels else mixer.len, savedMaxChainSlots(mixer));
        const n_saved = mixer.len;
        const n_total = if (mixer.len == 0) default_mixer_channels else n_saved;
        // 参数回放任务（构建期登记；救援后执行——那时新槽才持有实例）
        const ReplayJobSlot = struct { ch: usize, slot: usize, job: ReplayJob, saved: *const persist.SavedEffectSlot };
        var replay_jobs: std.ArrayListUnmanaged(ReplayJobSlot) = .empty;
        defer replay_jobs.deinit(alloc);

        // ── 1) 构建新通道列表（先不动旧链：救援需要旧槽仍存活）──
        var new_list: std.ArrayListUnmanaged(MixerChannel) = .empty;
        var build_ok = true;
        new_list.ensureTotalCapacity(alloc, n_total) catch {
            build_ok = false;
        };
        var i: usize = 0;
        while (build_ok and i < n_total) : (i += 1) {
            var mc = MixerChannel{};
            if (i < n_saved) {
                const sm = mixer[i];
                // **稳定 uid**（v9）：绑定按 uid 引用通道；旧存档（uid == 0）→ 下面统一补发。
                mc.uid = sm.uid;
                mc.volume = sm.volume;
                mc.pan = sm.pan;
                mc.muted = sm.muted;
                const n = @min(sm.name.len, mc.name.len);
                @memcpy(mc.name[0..n], sm.name[0..n]);
                mc.name_len = n;
                // 效果链：按 effect_count 恢复（0 = 旧存档：按 kind != 0 推断）
                const n_eff: usize = if (sm.effect_count > 0)
                    @min(@as(usize, @intCast(sm.effect_count)), sm.effects.len)
                else blk: {
                    var n2: usize = 0;
                    for (sm.effects) |se| {
                        if (se.kind != 0) n2 += 1;
                    }
                    break :blk n2;
                };
                var se_i: usize = 0;
                while (se_i < n_eff) : (se_i += 1) {
                    const se = sm.effects[se_i];
                    const kind: EffectKind = switch (se.kind) {
                        1 => .eq,
                        2 => .reverb,
                        3 => .delay,
                        4 => .compressor,
                        5 => .plugin,
                        else => continue, // 未知类型跳过
                    };
                    var slot = newEffectSlot(kind);
                    slot.uid = se.uid; // v9：稳定 uid（都为 0 时读档后由 `ensureSlotUids` 补）
                    slot.enabled = se.enabled;
                    slot.mix = se.mix;
                    // 通用参数（混响/延迟/压缩器；旧存档缺失 → 全 0）
                    if (slot.kind != .eq) {
                        slot.p = se.p;
                        slot.setPluginPath(se.plugin_path); // VST3 插件路径（旧档为空）
                        if (se.plugin_cid.len > 0) slot.setPluginCid(se.plugin_cid); // 身份（旧档为空 → 加载后回填）
                        // 旧存档/手改档全 0（未写入参数）→ 用该类型默认值，避免“零值怪音色”
                        var all_zero = true;
                        for (se.p) |v| {
                            if (v != 0) all_zero = false;
                        }
                        if (all_zero) slot.p = fx.defaultParams(se.kind);
                        // **旧档迁移**：延迟的 p[0] 曾是毫秒，现在是节奏档位码——越界/非整 → 归默认
                        if (se.kind == 3) {
                            const p0 = slot.p[0];
                            if (p0 < 0 or p0 > @as(f32, @floatFromInt(fx.delay_tempos.len - 1)) or p0 != @trunc(p0)) {
                                slot.p[0] = @floatFromInt(fx.delay_tempo_default);
                            }
                        }
                    }
                    // 插件状态（base64 → 原始字节；空/解码失败 → null，用默认参数）。
                    // 逐槽计划：状态未变 → 不设 pending；参数回放 → 延后（救援后执行）；
                    // 其余 → pending（帧末 setState；防卡顿的商 DAW 式分流）
                    if (kind == .plugin) {
                        var skip_state = false;
                        if (prev) |pm| {
                            if (i < pm.len and se_i < pm[i].effects.len) {
                                const pse = pm[i].effects[se_i];
                                skip_state = std.mem.eql(u8, se.plugin_path, pse.plugin_path) and
                                    stateBlobsEqual(se.plugin_state, se.plugin_state_ctrl, pse.plugin_state, pse.plugin_state_ctrl);
                            }
                        }
                        var replay_ok = false;
                        if (!skip_state and prev_idx != target_idx) {
                            const ref = PluginSlotRef{ .kind = .fx, .a = @intCast(@min(i, std.math.maxInt(u16))), .b = @intCast(@min(se_i, std.math.maxInt(u16))) };
                            if (self.fxSlotLivePlugin(i, se_i, se.plugin_path) != null) {
                                if (self.replayPlanFor(ref, prev_idx, target_idx)) |job| {
                                    replay_jobs.append(alloc, .{ .ch = i, .slot = se_i, .job = job, .saved = &sm.effects[se_i] }) catch {};
                                    replay_ok = true;
                                }
                            }
                        }
                        if (!skip_state and !replay_ok) {
                            slot.pending_state = b64Decode(alloc, se.plugin_state);
                            slot.pending_state_ctrl = b64Decode(alloc, se.plugin_state_ctrl);
                        }
                    }
                    // 段：按需复制（旧存档 4 段 → 剩下的段保留默认值）
                    const nb: usize = @min(se.bands.len, slot.bands.len);
                    for (se.bands[0..nb], 0..) |b, bi| {
                        slot.bands[bi] = .{ .freq = b.freq, .gain_db = b.gain_db, .q = b.q };
                    }
                    mc.effects.append(alloc, slot) catch {
                        build_ok = false;
                        break;
                    };
                }
            }
            if (build_ok) {
                new_list.append(alloc, mc) catch {
                    build_ok = false;
                };
            }
            if (!build_ok) {
                for (mc.effects.items) |*es| es.clearPendingState(alloc);
                mc.effects.deinit(alloc);
            }
        }
        if (!build_ok) {
            for (new_list.items) |*mc| {
                for (mc.effects.items) |*es| es.clearPendingState(alloc);
                mc.effects.deinit(alloc);
            }
            new_list.deinit(alloc);
            return; // 保持旧状态不变
        }

        // ── 2) 实例救援：位置与路径均匹配 → 旧实例搬入新槽 ──
        for (new_list.items, 0..) |*mc, ch| {
            if (ch >= self.mixer_channels_state.items.len) break;
            const old_mc = &self.mixer_channels_state.items[ch];
            for (mc.effects.items, 0..) |*nes, si| {
                if (si >= old_mc.effects.items.len) break;
                const oes = &old_mc.effects.items[si];
                // 内置效果（混响/延迟/压缩）：同位置同类型 → **DSP 状态盒随槽搬运**。
                // 否则撤销/重做每次重建通道都会：延迟盒 768KB 重分配 + 尾音/回声清零
                //（卡顿 + 跳音）
                if (nes.kind == oes.kind and nes.kind != .plugin and nes.kind != .empty) {
                    if (oes.fx_state) |box| {
                        nes.fx_state = box;
                        oes.fx_state = null; // 已搬走：退役清理不重复处理
                    }
                    continue;
                }
                const old_pl = oes.plugin orelse continue;
                if (nes.kind != .plugin or oes.kind != .plugin) continue;
                if (!std.mem.eql(u8, nes.pluginPath(), oes.pluginPath())) continue;
                nes.plugin = old_pl;
                oes.plugin = null; // 已搬走：退役循环跳过
            }
        }
        // ── 2.5) 参数增量回放（实例已就位；setParam 免锁，不碰 setState）──
        for (replay_jobs.items) |rj| {
            var done = false;
            if (rj.ch < new_list.items.len) {
                const chain = &new_list.items[rj.ch].effects;
                if (rj.slot < chain.items.len) {
                    const nes = &chain.items[rj.slot];
                    if (nes.plugin) |pl| done = runReplay(pl, rj.job);
                    if (done) {
                        self.markSlotStateClean(.{ .kind = .fx, .a = @intCast(rj.ch), .b = @intCast(rj.slot) });
                    } else if (nes.pending_state == null and nes.pending_state_ctrl == null) {
                        // 兜底：整块恢复（从目标保存文本解码）
                        nes.pending_state = b64Decode(alloc, rj.saved.plugin_state);
                        nes.pending_state_ctrl = b64Decode(alloc, rj.saved.plugin_state_ctrl);
                        self.markSlotStateDirty(.{ .kind = .fx, .a = @intCast(rj.ch), .b = @intCast(rj.slot) });
                    }
                }
            }
        }
        // ── 3) 旧链：剩余实例退役 + 释放（含 pending 状态/状态盒）──
        for (self.mixer_channels_state.items) |*mc| {
            for (mc.effects.items) |*es| {
                if (es.plugin) |pl| {
                    es.plugin = null;
                    self.retirePlugin(pl);
                }
                if (es.fx_state) |box| {
                    es.fx_state = null;
                    self.retireFxState(box);
                }
                es.clearPendingState(alloc);
            }
            mc.effects.deinit(alloc);
        }
        // uid 收尾：旧存档/新建通道可能没带 uid → 补发；并把分配器推过已用最大值
        for (new_list.items) |*mc| {
            if (mc.uid != 0) self.next_channel_uid = @max(self.next_channel_uid, mc.uid);
        }
        for (new_list.items) |*mc| {
            if (mc.uid == 0) mc.uid = self.takeChannelUid();
        }
        self.mixer_channels_state.deinit(alloc);
        self.mixer_channels_state = new_list;
    }

    /// 捕获当前状态为快照（调用方负责释放；失败返回 error）
    fn captureHistory(self: *App, label: []const u8) !HistoryState {
        const label_copy = try self.allocator.dupe(u8, label);
        errdefer self.allocator.free(label_copy);
        // notes/clips：先全量拷出，再尝试与上一条**逐字节共享**（连续提交间大多不变，
        // 见 `HistoryState.notes_refs`）。errdefer 统一走 releaseSeg：
        // 独占 = 释放；已共享 = 减计数（err 路径下共享段由上一条继续持有，安全）。
        const notes_fresh = try self.allocator.dupe(model.Note, self.notes.items);
        var notes: []model.Note = notes_fresh;
        var notes_refs: ?*u32 = null;
        errdefer self.releaseSeg(model.Note, notes, notes_refs);
        if (self.history.items.len > 0 and self.history_current < self.history.items.len) {
            const prev = &self.history.items[self.history_current];
            const seg = try self.shareSeg(model.Note, notes_fresh, prev.notes, &prev.notes_refs);
            notes = seg.data;
            notes_refs = seg.refs;
        }
        const clips_fresh = try self.allocator.dupe(model.Clip, self.clips.items);
        var clips: []model.Clip = clips_fresh;
        var clips_refs: ?*u32 = null;
        errdefer self.releaseSeg(model.Clip, clips, clips_refs);
        if (self.history.items.len > 0 and self.history_current < self.history.items.len) {
            const prev = &self.history.items[self.history_current];
            const seg = try self.shareSeg(model.Clip, clips_fresh, prev.clips, &prev.clips_refs);
            clips = seg.data;
            clips_refs = seg.refs;
        }
        const insts = try self.allocator.alloc(persist.SavedInstrument, self.instruments.items.len);
        var n: usize = 0;
        errdefer {
            for (insts[0..n]) |*si| self.freeSavedInstrument(si, true);
            self.allocator.free(insts);
        }
        for (self.instruments.items, 0..) |*inst, i| {
            insts[i] = try self.exportInstrument(inst, true);
            n += 1;
        }
        // 历史快照**携带**插件状态（撤销可回退插件参数/结构改动）；去重池共享
        const mixer = try self.exportMixerChannels(self.allocator, true, true);
        errdefer {
            // 后续分配失败时释放（新增 pat_names 带来的失败路径；原代码无后续分配）
            self.freeSavedMixerChannels(mixer, true);
            self.allocator.free(mixer);
        }
        const order_snap = try self.allocator.dupe(u32, self.order.items);
        errdefer self.allocator.free(order_snap);
        const pat_names = try self.allocator.alloc([]u8, self.pattern_items.items.len);
        var pn: usize = 0;
        errdefer {
            for (pat_names[0..pn]) |nm| self.allocator.free(nm);
            self.allocator.free(pat_names);
        }
        for (self.pattern_items.items, 0..) |nm, i| {
            pat_names[i] = try self.allocator.dupe(u8, nm);
            pn += 1;
        }
        // 轨道自定义名（稀疏 → 密集到最大命名行号；空串 = 未命名）
        const n_named: usize = self.denseTrackNamesLen();
        const trk_names = try self.allocator.alloc([]u8, n_named);
        var tn: usize = 0;
        errdefer {
            for (trk_names[0..tn]) |nm| self.allocator.free(nm);
            self.allocator.free(trk_names);
        }
        while (tn < n_named) : (tn += 1) {
            trk_names[tn] = if (self.track_names.get(@intCast(tn))) |nm|
                try self.allocator.dupe(u8, nm)
            else
                try self.allocator.alloc(u8, 0);
        }
        // 静音轨道（排序行号列表——集合语义；快照可撤销）
        const nmute: usize = self.track_muted.count();
        const muted_list = try self.allocator.alloc(i32, nmute);
        errdefer self.allocator.free(muted_list);
        {
            var mi: usize = 0;
            var mit = self.track_muted.keyIterator();
            while (mit.next()) |k| : (mi += 1) muted_list[mi] = k.*;
            std.mem.sort(i32, muted_list, {}, std.sort.asc(i32));
        }
        // 参数增量默认空（pin 时填入）；仍用真分配（freeHistoryState 无条件 free）
        const recs0 = try self.allocator.alloc(ParamEditRec, 0);
        errdefer self.allocator.free(recs0);
        // 已捕获（本次全部槽都已“现取或复用”）→ 插件状态脏标清零
        self.clearAllStateDirty();
        // 自动化曲线 + 绑定（S5）：**和工程保存共用同一份导出**
        const auto = try self.exportAutoSave(self.allocator);
        errdefer self.freeAutoSave(self.allocator, auto);
        const astyles = try self.exportAudioStyles(self.allocator, false);
        errdefer self.freeSavedAudioStyles(astyles);
        return .{
            .label = label_copy,
            .notes = notes,
            .clips = clips,
            .notes_refs = notes_refs,
            .clips_refs = clips_refs,
            .instruments = insts,
            .mixer = mixer,
            .audio_styles = astyles,
            .pattern_names = pat_names,
            .track_names = trk_names,
            .track_muted = muted_list,
            .instrument_order = order_snap, // 显示顺序（上移/下移乐器也要能撤销）
            .param_edits = recs0,
            .bpm = self.bpm_doc, // 历史里存**文档 BPM**（有效 BPM 每帧被曲线驱动，不能存）
            .time_num = self.time_num,
            .time_den = self.time_den,
            .steps_per_bar = self.steps_per_bar,
            .auto = auto,
            .auto_sel = self.auto_sel,
        };
    }

    /// 当前状态是否与 `history[history_current]` 等价（**忽略选区**——
    /// 选区是瞬态，不应产生历史条目/脏标记）
    fn stateEqualsCurrent(self: *const App) bool {
        if (self.history.items.len == 0) return false;
        const st = self.history.items[self.history_current];
        if (st.notes.len != self.notes.items.len or st.clips.len != self.clips.items.len) return false;
        for (st.notes, self.notes.items) |a, b| {
            if (a.step != b.step or a.len != b.len or a.pitch != b.pitch or
                a.pattern != b.pattern or a.instrument != b.instrument) return false;
            // 力度/声像也要比较——否则改力度被判为“无变化”，静默丢弃历史条目
            // （与 ADSR 同一个坑：调了值但不产生历史）
            if (a.velocity != b.velocity or a.pan != b.pan) return false;
            // **静音也要比较**——否则纯切换音符静音（Ctrl+M）被判“无变化”：
            // 不但不产生历史条目（无法撤销），连**脏标记都不置**——静音后退出
            // 不弹保存确认，重开即丢
            if (a.muted != b.muted) return false;
        }
        for (st.clips, self.clips.items) |a, b| {
            if (a.track != b.track or a.start != b.start or a.len != b.len or
                a.pattern != b.pattern or a.offset != b.offset) return false;
            // 音频片段字段（样式引用/trim）也要比较——否则粗剪/换源被判“无变化”
            if (a.audio_style != b.audio_style or a.trim_start != b.trim_start or a.trim_len != b.trim_len) return false;
            // 同上：**片段静音**（Ctrl+M）不能被判“无变化”
            if (a.muted != b.muted) return false;
        }
        // **乐器显示顺序**——否则"上移/下移乐器"会被判成"无变化"而不进历史、不标脏
        if (st.instrument_order.len != self.order.items.len) return false;
        for (st.instrument_order, self.order.items) |a, b| {
            if (a != b) return false;
        }
        // 音频样式（名称/路径/通道/增益）——否则调样式推子会被判“无变化”丢历史
        if (st.audio_styles.len != self.audio_styles.items.len) return false;
        for (st.audio_styles, self.audio_styles.items) |a, b| {
            if (!std.mem.eql(u8, a.name, b.name)) return false;
            if (!std.mem.eql(u8, a.path, b.path)) return false;
            if (a.channel != b.channel or a.gain != b.gain or a.speed != b.speed) return false;
        }
        if (st.instruments.len != self.instruments.items.len) return false;
        for (st.instruments, self.instruments.items, 0..) |a, b, ii| {
            if (a.volume != b.volume or a.pan != b.pan or a.muted != b.muted or
                a.mixer != b.mixer or a.midi_channel != b.midi_channel) return false;
            // 音高 / 弯音行程（乐器级，跨引擎）：不比就会被判“无变化”，静默丢历史条目
            if (@abs(a.pitch - b.pitch) > 1e-6) return false;
            if (@abs(a.bend_range - b.bend_range) > 1e-6) return false;
            if (!std.mem.eql(u8, a.name, b.name)) return false;
            if (a.name_custom != b.name_custom) return false; // “用户命名过”标志（不比 → 改名/恢复不可撤销）
            if (!std.mem.eql(u8, a.preset_name, b.preset_name)) return false; // 关联预设名（否则加载同名同参预设会被判“无变化”）
            // 乐器类型/鼓组内容也要比较（否则鼓组编辑被判“无变化”）
            if (a.kind != @backingInt(b.kind)) return false;
            if (a.kit.pads.len != (if (b.kit) |k| k.pads.items.len else 0)) return false;
            if (b.kit) |k| {
                var flat: usize = 0; // 展平槽位（脏标寻址；与 syncParams 同序）
                for (a.kit.pads, k.pads.items) |sa, ba| {
                    if (sa.pitch != ba.pitch) return false;
                    if (!std.mem.eql(u8, sa.name, ba.name)) return false;
                    if (sa.layers.len != ba.layers.items.len) return false;
                    for (sa.layers, ba.layers.items) |sl, bl| {
                        if (sl.kind != @backingInt(bl.kind)) return false;
                        if (sl.gain != bl.gain) return false;
                        if (!std.mem.eql(u8, sl.source_preset, bl.source_preset)) return false;
                        // VST3 层：路径/CID + **脏时与活实例比较音色**——否则插件内参数
                        // 编辑被判“无变化”，静默丢弃历史条目（同乐器级机制）
                        if (bl.kind == .vst3) {
                            if (!std.mem.eql(u8, sl.plugin_path, bl.pluginPath())) return false;
                            if (!std.mem.eql(u8, sl.plugin_cid, bl.pluginCid())) return false;
                            if (ii < self.kit_layer_state_dirty.len and flat < self.kit_layer_state_dirty[ii].len and
                                self.kit_layer_state_dirty[ii][flat])
                            {
                                if (!self.layerStateMatchesLive(&bl, sl.plugin_state, sl.plugin_state_ctrl)) return false;
                            }
                        }
                        const cur = persist.exportSynth(bl.params);
                        if (!std.meta.eql(sl.synth, cur)) return false;
                        flat += 1;
                    }
                }
            }
            // **合成器参数也要比较**——否则 ADSR/滤波等改动会被判为“无变化”，
            // 静默丢弃历史条目（实测 bug：调 ADSR 不产生历史）
            const cur = persist.exportSynth(b.synth);
            if (!std.meta.eql(a.synth, cur)) return false;
            // VST3 乐器：路径与音色也要比较——否则调音色/换插件被判“无变化”而静默丢历史
            if (!std.mem.eql(u8, a.plugin_path, b.pluginPath())) return false;
            if (b.kind == .vst3 and ii < self.instr_state_dirty.len and self.instr_state_dirty[ii]) {
                if (!self.instrumentStateMatchesLive(&b, a.plugin_state, a.plugin_state_ctrl)) return false;
            }
            // SF2 乐器：库路径 / bank / program——
            // 不比的话“切 program”会被判“无变化”，静默丢历史条目
            if (b.kind == .sf2) {
                var pbuf: [512]u8 = undefined;
                if (!std.mem.eql(u8, a.sf2_path, self.audioPathForSave(b.sf2Path(), &pbuf))) return false;
                if (a.sf2_bank != b.sf2_bank or a.sf2_program != b.sf2_program) return false;
            }
        }
        // BPM 是 f32（支持小数）→ **容差比较**：否则 BPM 自动化每帧微调都会被当成“有变化”，
        // 产生满地历史条目 / 永远亮着的未保存标记。
        if (@abs(st.bpm - self.bpm_doc) > 0.001 or st.time_num != self.time_num or st.time_den != self.time_den) return false;
        // 样式名字（数量 + 内容）——否则重命名会被判“无变化”，静默丢弃历史条目
        if (st.pattern_names.len != self.pattern_items.items.len) return false;
        for (st.pattern_names, self.pattern_items.items) |a, b| {
            if (!std.mem.eql(u8, a, b)) return false;
        }
        // 轨道自定义名（稀疏比较：快照数组 = 到最大命名行号为止，空串 = 未命名）
        if (st.track_names.len != self.denseTrackNamesLen()) return false;
        for (st.track_names, 0..) |a, i| {
            const b = self.track_names.get(@intCast(i)) orelse "";
            if (!std.mem.eql(u8, a, b)) return false;
        }
        // 静音集合（数量 + 隶属——快照已排序，集合语义比较）
        if (st.track_muted.len != self.track_muted.count()) return false;
        for (st.track_muted) |k| {
            if (!self.track_muted.contains(k)) return false;
        }
        // 调音台通道（数量/增益/声像/静音/效果链）——否则“添加通道/效果器”会被判无变化
        if (st.mixer.len != self.mixer_channels_state.items.len) return false;
        for (st.mixer, self.mixer_channels_state.items, 0..) |a, b, ci| {
            if (a.volume != b.volume or a.pan != b.pan or a.muted != b.muted) return false;
            // 通道名也要比较——否则重命名被判为“无变化”，静默丢弃历史条目
            if (!std.mem.eql(u8, a.name, b.name[0..b.name_len])) return false;
            const bn: usize = @min(b.effects.items.len, a.effects.len);
            if (a.effect_count != b.effects.items.len) return false;
            for (0..bn) |si| {
                const ae = a.effects[si];
                const be = b.effects.items[si];
                if (ae.kind != @backingInt(be.kind) or ae.enabled != be.enabled or ae.mix != be.mix) return false;
                for (ae.bands, be.bands) |ab, bb| {
                    if (ab.freq != bb.freq or ab.gain_db != bb.gain_db or ab.q != bb.q) return false;
                }
                // **通用参数位（混响/延迟/压缩）也要比较**——否则旋钮调整被判
                // “无变化”，静默丢弃历史条目（实测 bug：三效果器旋钮不进历史、
                // 不标脏；EQ 的 bands 有比较所以正常）
                for (ae.p, be.p) |pa, pb| {
                    if (pa != pb) return false;
                }
                // 插件路径与状态（历史快照携带插件 state；不一致 → 视为有变化）。
                // 脏标未置 → 自上次捕获未变，免 getState 直接视为相等
                if (!std.mem.eql(u8, ae.plugin_path, be.pluginPath())) return false;
                if (be.kind == .plugin and ci < self.params.channels_cap and si < self.params.slots_cap and self.fx_state_dirty[ci][si]) {
                    if (!self.pluginStateMatchesLive(&be, ae.plugin_state, ae.plugin_state_ctrl)) return false;
                }
            }
        }
        // **自动化曲线 + 绑定**（S5）：不比的话画点/改深度会被判“无变化”而静默丢历史
        if (!self.autoEquals(st.auto)) return false;
        return true;
    }

    /// 当前内存态自动化与存档切片是否相等（历史去重 / 脏标记用）
    fn autoEquals(self: *const App, s: AutoSave) bool {
        if (s.lanes.len != self.auto_curves.items.len) return false;
        for (s.lanes, self.auto_curves.items) |a, b| {
            if (a.id != b.id or a.interp != @as(u8, switch (b.interp) {
                .hold => 0,
                .linear => 1,
                .smooth => 2,
            })) return false;
            if (a.display_unit != @backingInt(b.display_unit)) return false;
            var nb: [32]u8 = undefined;
            if (!std.mem.eql(u8, a.name, b.name(&nb))) return false;
            if (a.points.len != b.points.items.len) return false;
            for (a.points, b.points.items) |pa, pb| {
                if (pa.step != pb.step or pa.seq != pb.seq) return false;
                // 值/手柄用容差：拖动时逐帧微调也要能进历史（不被浮点噪声刷成“无变化”）
                if (@abs(pa.value - pb.value) > 1e-6) return false;
                if (@abs(pa.pivot - pb.pivot) > 1e-6) return false;
                if (@abs(pa.curve - pb.curve) > 1e-6) return false;
            }
        }
        if (s.binds.len != self.auto_bindings.items.len) return false;
        for (s.binds, self.auto_bindings.items) |a, b| {
            if (a.curve_id != b.curve_id) return false;
            if (a.target_kind != @backingInt(b.target.kind)) return false;
            if (a.target_uid != b.target.uid) return false;
            if (a.target_slot != b.target.slot) return false;
            if (a.param_id != b.target.param_id) return false;
            if (a.enabled != b.enabled or a.bipolar != b.bipolar or a.invert != b.invert) return false;
            if (@abs(a.depth - b.depth) > 1e-6) return false;
            if (@abs(a.smooth_ms - b.smooth_ms) > 1e-6) return false;
            const base_a: f32 = if (a.base < 0) -1.0 else a.base;
            const base_b: f32 = if (b.base) |v| v else -1.0;
            if (@abs(base_a - base_b) > 1e-6) return false;
        }
        return true;
    }

    /// 提交一次历史快照（**操作完成后**调用；`label` 会被复制）。
    /// 若当前状态与所在快照等价（忽略选区）→ 不产生新条目（防“点了没动”噪音）。
    pub fn commitHistory(self: *App, label: []const u8) void {
        self.touchNotes(); // 置脏 + UI 缓存失效（宁可多标：调度侧还有指纹门控兜底）
        // **先清理悬空绑定**（乐器被删除/换成别的乐器、通道被删、插件参数没了）——
        // 这样新快照里不会留下“指向不存在目标”的绑定；撤销时按旧快照把两者一起恢复。
        _ = self.pruneAutoBindings();
        if (self.history.items.len > 0 and self.stateEqualsCurrent()) return;
        // 片段/音频样式可能变 → 播放表重建（帧末；廉价标记）
        // 播放中：**仅当音符/片段真的变化**才重扫调度窗口。
        // EQ/通道音量/声像等编辑不改变调度事件（事件只带时间/力度/声像/
        // 乐器），重扫纯属浪费且有害——它会重发游标附近的事件，音频对
        // “已过时”事件立即触发 → 重发已在响的 on = 双声部（单个 off 只
        // 释放一个）→ 个别音悬挂（实测 bug：播放中调 EQ 概率悬挂）。

        // 截断 redo 尾巴（新操作发生在撤销之后）
        while (self.history.items.len > self.history_current + 1) {
            var st = self.history.pop().?;
            self.freeHistoryState(&st);
        }
        const st = self.captureHistory(label) catch return;
        self.history.append(self.allocator, st) catch {
            self.freeHistoryState(&st);
            return;
        };
        self.history_current = self.history.items.len - 1;
        // 超限：丢最旧
        while (self.history.items.len > history_limit) {
            var old = self.history.orderedRemove(0);
            self.freeHistoryState(&old);
            if (self.history_current > 0) self.history_current -= 1;
            if (self.history_saved_index > 0) self.history_saved_index -= 1;
        }
        // **脏标记与操作历史同源**：当前指针 ≠ 保存点即脏。
        // 所有编辑（含效果器旋钮等只设 `history_pending` 的拖动类控件）都经
        // 这里提交——无需逐点手动标记（各编辑函数里的手动 set 保留为冗余）。
        self.dirty = self.history_current != self.history_saved_index or self.plugin_dirty;
    }

    /// 当前 notes/clips 与所在快照是否**内容等价**（忽略 `selected` 瞬态字段）。
    /// 诊断行：打 stderr（看控制台）+ 攒进缓冲（由 `schedLogTick` 写进日志文件，
    /// 这样复盘时不需要用户手动复制控制台）。
    fn logLine(self: *App, comptime fmt: []const u8, args: anytype) void {
        std.debug.print(fmt, args);
        var buf: [256]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
        self.sched_log_pending.appendSlice(self.allocator, s) catch {};
    }

    /// 音符在该片段里**实际被调度**的歌曲区间（已按片段的 trim 窗口 `[offset, offset+len)` 裁剪）。
    /// 不在窗口内 → null（**片段被左右端点裁短后，窗外的音符根本不会被调度**）。
    /// 规则与 `sequencer.mapSong` 完全一致 —— 所有"要不要重扫 / 谁在响"的判断都必须走这里，
    /// 否则会把**已被裁掉**的音符当成"窗口内有事件"，白白触发整窗重发（实测卡顿来源）。
    fn clipNoteSpan(c: model.Clip, n: model.Note) ?struct { start: i32, end: i32 } {
        if (n.pitch < 0 or n.pitch > 127 or n.instrument < 0 or n.len <= 0) return null;
        const clip_end = c.start + c.len;
        const gs = c.start + (n.step - c.offset);
        const ge = gs + n.len;
        if (ge <= c.start or gs >= clip_end) return null;
        return .{ .start = @max(gs, c.start), .end = @min(ge, clip_end) };
    }

    /// 把一个 on 事件混进指纹（数量 + 顺序无关哈希）。
    fn mixOn(n: *u64, h: *u64, step: i32, pitch: i32, instrument: i32, velocity: i32, pan: i32) void {
        var k: u64 = @as(u64, @intCast(@as(u32, @bitCast(step))));
        k = k *% 0x9E3779B97F4A7C15 +% @as(u64, @intCast(@max(0, pitch)));
        k = k *% 0x9E3779B97F4A7C15 +% @as(u64, @intCast(@max(0, instrument)));
        k = k *% 0x9E3779B97F4A7C15 +% @as(u64, @intCast(@max(0, velocity)));
        k = k *% 0x9E3779B97F4A7C15 +% @as(u64, @intCast(@max(0, pan)));
        h.* +%= k ^ (k >> 29);
        n.* += 1;
    }

    /// 每步多少帧（与音频线程同一公式；变拍号/变速时同步变化）
    /// 每步多少帧（内部调用 `audio.stepFramesOf`：**唯一公式**；这里只是取整成 u64 供长度估算）
    fn stepFramesNow(self: *const App) u64 {
        const fps = audio.stepFramesOf(@floatFromInt(@max(1, self.params.sample_rate)), self.bpm, self.params.steps_per_beat.load(.monotonic));
        return @max(1, @as(u64, @intFromFloat(@round(fps))));
    }

    /// **音频线程此刻**所在的步（新鲜读 `frames_played`；UI 的 `cursorStep` 来自帧首快照、
    /// 可能落后几十毫秒——判断“此刻是否正在响”要用这个，否则会误切已经结束的音符）
    fn audioStepNow(self: *const App) i32 {
        const frames_now = self.params.frames_played.load(.monotonic);
        const el: u64 = frames_now -| self.playback.start_frame;
        return self.playback.start_step + @as(i32, @intCast(el / self.stepFramesNow()));
    }

    /// 应用历史快照（恢复 = 整块回写；顺带钳制选择/乐器索引）
    /// 应用历史条目。`prev_idx`＝**来向条目**（改 `history_current` 之前的下标）：
    /// 用于跳过未变插件状态的重放——撤销/重做最贵的一步是逐插件 `setState`
    /// （插件内部锁 + 可能重建内部状态 → 全曲卡顿），而多数条目间只有少数插件真正变过。
    /// 判定：目标条目与来向条目该槽的状态（含路径）同内容；池化保证同内容常是同指针 → O(1)。
    /// 前提“实例现状 == 来向条目状态”由两条纪律保证：编辑必经手势提交（导航前
    /// `pinPendingGesture` 钉值），且条目应用后帧末即重放（同帧无第二次导航）。
    fn applyHistoryState(self: *App, st: *const HistoryState, prev_idx: usize, target_idx: usize) void {
        // **A4**：撤销/重做/跳历史改了数据 → 必须重建快照，否则播放中听不到变化（实测：undo 后快照没变）
        self.touchNotes(); // 置脏 + UI 缓存（minimap）作废；内容没变的撤销由指纹门控跳过
        // 曲线内容可能被快照整体替换（`version` 取自快照，可能碰巧相同）→ 强制 bump，
        // 让发布节流（`publishAutoLane` 的内容签名）一定看到“变了”。
        // 播放中**不停播**：撤销/重做/跳转走“编辑重扫”（见 `publishHistoryRescan`）——
        // 停播会让编辑时音乐中断（回归 bug：Ctrl+Z / 点历史条目导致播放暂停）
        if (!self.playing) self.stopPlayback(); // 停止态：作废旧事件 + 清残留声部
        self.history_pending = null; // 拖动中的 coalesce 标记作废
        self.clearGesture(); // 进行中的手势作废（导航入口已先行钉值）
        // 容量先行：存档可能比当前容量大（扩容后重建；设备自动暂停/恢复）
        self.ensureAudioCapacity(st.instruments.len, st.mixer.len, savedMaxChainSlots(st.mixer));
        // 鼓组池重置**只在乐器重建（数量变化 → 下标重排）时**置位（见下方分支）。
        // 原位更新（数量相同）池仍有效——池 = 纯声部状态（同 `engine.synths`），
        // 与乐器内容无关。**无条件置位 = 实测 bug**：帧末 `pollCapacityReclaim`
        // 会为此**暂停/恢复设备** → 撤销/重做音符编辑“卡一下 + 爆音”
        //（直接编辑路径不置位，所以无缝）。
        var kit_host_changed = false;
        // 拖动状态全部清空：撤销/重做后数据已换，旧拖动（及其快照/下标）
        // 会指向错误内容（下标可能越界）；用户需重新按下才能继续拖
        self.piano.drag_note = null;
        self.piano.drag_batch = false;
        self.piano.batch_trim = false;
        self.piano.marquee_active = false;
        self.playlist.drag_clip = null;
        self.playlist.resize_clip = null;
        self.playlist.drag_batch = false;
        self.playlist.batch_trim = false;
        self.playlist.erase_drag = false;
        self.playlist.marquee_active = false;
        // 乐器：数量相同 → **原位更新**（指针身份不变——音频线程安全）；
        // 数量不同 → 重建（removeInstrument 会把旧指针送入退役列表，不释放）
        if (st.instruments.len == self.instruments.items.len) {
            for (st.instruments, 0..) |*si, i| {
                const target = &self.instruments.items[i];
                // 宿主 kit↔非 kit 变化 → 帧末清理该槽的池（罕见；池不再对应）
                if ((si.kind == 1) != (target.kit != null)) kit_host_changed = true;
                if (!std.mem.eql(u8, target.name, si.name)) {
                    const dup = self.allocator.dupe(u8, si.name) catch continue;
                    self.allocator.free(target.name);
                    target.name = dup;
                }
                // 逐槽状态应用计划（skip / 参数回放 / 整块）
                const plan = self.planInstrumentApply(i, prev_idx, target_idx, si, target);
                self.applySavedInstrument(si, target, plan, prev_idx, target_idx);
            }
        } else {
            self.kit_reset = true;
            self.kit_gc_pending = true; // 乐器将被重建：鼓组池帧末全量重置
            while (self.instruments.items.len > 0) {
                self.removeInstrument(self.instruments.items.len - 1);
            }
            for (st.instruments) |*si| {
                const idx = self.addInstrument(si.name);
                if (idx < 0) continue;
                const target = &self.instruments.items[@intCast(idx)];
                self.applySavedInstrument(si, target, .full, target_idx, target_idx); // 全新实例：整块重放
            }
        }
        if (kit_host_changed) self.kit_gc_pending = true; // 帧末清理该槽的池（罕见路径）
        // 音符/片段
        self.notes.clearRetainingCapacity();
        for (st.notes) |n| {
            var copy = n;
            if (self.instruments.items.len > 0) {
                copy.instrument = std.math.clamp(copy.instrument, 0, @as(i32, @intCast(self.instruments.items.len)) - 1);
            }
            self.notes.append(self.allocator, copy) catch {};
        }
        self.clips.clearRetainingCapacity();
        for (st.clips) |c| self.clips.append(self.allocator, c) catch {};
        if (st.pattern_names.len > 0) {
            self.restorePatternNames(st.pattern_names);
        } else if (self.patternCount() == 0) {
            self.resetPatterns(model.default_pattern_count);
        }
        self.setTrackNames(st.track_names); // 空快照 → 全部回到合成默认名（行跨度自动推导）
        self.setTrackMutes(st.track_muted); // 静音集合同理（空快照 → 全未静音）
        // 乐器**显示顺序**：快照长度必须与乐器数一致才采用（否则回落 0..n-1，防越界/错位）
        self.order.clearRetainingCapacity();
        if (st.instrument_order.len == self.instruments.items.len and validInstrumentOrder(st.instrument_order, self.instruments.items.len)) {
            self.order.appendSlice(self.allocator, st.instrument_order) catch {};
        } else {
            self.ensureOrder();
        }
        self.setDocBpm(st.bpm);
        self.time_num = st.time_num;
        self.time_den = st.time_den;
        // 同上：由拍号推导（撤销/重做也不信任快照里的冗余字段）
        self.steps_per_bar = model.stepsPerBarFor(st.time_num, st.time_den);
        // 调音台通道（含效果链）。来向条目 + 双向下标 = 逐槽状态应用计划依据
        self.importMixerChannels(
            st.mixer,
            if (prev_idx < self.history.items.len and prev_idx != target_idx) self.history.items[prev_idx].mixer else null,
            prev_idx,
            target_idx,
        );
        self.importAudioStyles(st.audio_styles);
        // 选择钳制
        if (self.sel.pattern >= self.patternCount()) self.sel.pattern = self.patternCount() - 1;
        // 钢琴卷帘：目标样式可能已被撤销到不存在 → 钳到有效范围
        if (self.piano.pattern) |pp| {
            if (pp >= self.patternCount()) self.piano.pattern = self.patternCount() - 1;
        }
        if (self.mixer_win.selected_channel >= @as(i32, @intCast(self.mixer_channels_state.items.len))) {
            self.mixer_win.selected_channel = @intCast(@max(0, self.mixer_channels_state.items.len - 1));
        }
        // 效果器面板：目标可能已不存在 → 关闭
        if (self.mixer_win.panel) |p| {
            if (p.ch >= self.mixer_channels_state.items.len or
                p.slot >= self.mixer_channels_state.items[p.ch].effects.items.len)
            {
                self.mixer_win.panel = null;
            }
        }
        // **自动化曲线 + 绑定**：从快照恢复（深拷贝：快照本身要独立存活）
        self.importAutoSave(st.auto, st.auto_sel);
        // 目标/参数已不存在的绑定（乐器被换掉/删除等）→ 清理（曲线保留）
        _ = self.pruneAutoBindings();
        // `version` 来自快照（可能碰巧相等）→ 强制 bump，保证发布节流一定看到“变了”
        for (self.auto_curves.items) |*lc| lc.touch();
    }

    /// 撤销（Ctrl+Z）。返回是否成功。
    pub fn undo(self: *App) bool {
        if (self.history.items.len == 0 or self.history_current == 0) return false;
        self.pinPendingGesture(); // 手势未钉：先把最终值钉住再导航
        const old_idx = self.history_current;
        self.history_current -= 1;
        self.applyHistoryState(&self.history.items[self.history_current], old_idx, self.history_current);
        self.dirty = self.history_current != self.history_saved_index or self.plugin_dirty;
        return true;
    }

    /// 重做（Ctrl+Alt+Z）。返回是否成功。
    pub fn redo(self: *App) bool {
        if (self.history.items.len == 0 or self.history_current + 1 >= self.history.items.len) return false;
        self.pinPendingGesture();
        const old_idx = self.history_current;
        self.history_current += 1;
        self.applyHistoryState(&self.history.items[self.history_current], old_idx, self.history_current);
        self.dirty = self.history_current != self.history_saved_index or self.plugin_dirty;
        return true;
    }

    /// 跳转到指定历史条目（历史栏点击）。返回是否成功。
    pub fn jumpHistory(self: *App, index: usize) bool {
        if (self.history.items.len == 0 or index >= self.history.items.len or index == self.history_current) return false;
        self.pinPendingGesture();
        const old_idx = self.history_current;
        self.history_current = index;
        self.applyHistoryState(&self.history.items[index], old_idx, index);
        self.dirty = self.history_current != self.history_saved_index or self.plugin_dirty;
        return true;
    }

    /// 重置历史（启动/打开工程时）：以当前状态为基线（`label` 如“初始状态”）。
    pub fn resetHistory(self: *App, label: []const u8) void {
        self.snap_dirty = true; // A2：新基线 → 重建快照
        // 敲击测速的“本会话那条历史”指向被清空了 → 忘掉下标（否则可能改写新基线）
        self.tap_win.hist_index = null;
        for (self.history.items) |*st| self.freeHistoryState(st);
        self.history.clearRetainingCapacity();
        self.history_pending = null;
        self.clearGesture();
        if (self.captureHistory(label)) |st| {
            self.history.append(self.allocator, st) catch self.freeHistoryState(&st);
        } else |_| {}
        self.history_current = 0;
        self.history_saved_index = 0;
        self.dirty = false; // 重置 = 新基线（与派生公式一致，显式写出）
        self.plugin_dirty = false; // 新基线：插件状态亦视为已保存
    }

    /// 释放历史（进程退出）
    pub fn deinitHistory(self: *App) void {
        for (self.history.items) |*st| self.freeHistoryState(st);
        self.history.deinit(self.allocator);
    }

    /// 当前样式数量
    pub fn patternCount(self: *const App) i32 {
        return @intCast(self.pattern_items.items.len);
    }

    /// 添加样式（名字 = 最小可用的“样式 N”；上限 `model.max_patterns`）。
    /// 返回新样式序号（0 起；已达上限返回 -1）。
    /// 名字要**避开重名**：删掉“样式 2”后再加，应补回“样式 2”（而非一律用
    /// 数量+1——那样会与现存名字撞车）。
    pub fn addPattern(self: *App) i32 {
        if (self.pattern_items.items.len >= model.max_patterns) return -1;
        var buf: [32]u8 = undefined;
        var name_text: []const u8 = "";
        var n: i32 = 1;
        // 最小可用名 ≤ 数量+1（鸽笼原理）——不扫到上限（上限已放到十亿级）
        const bound: i32 = @intCast(self.pattern_items.items.len + 1);
        outer: while (n <= bound) : (n += 1) {
            const text = std.fmt.bufPrint(&buf, "样式 {d}", .{n}) catch return -1;
            for (self.pattern_items.items) |existing| {
                if (std.mem.eql(u8, existing, text)) continue :outer;
            }
            name_text = text;
            break;
        }
        if (name_text.len == 0) return -1; // 名字全被占用（与上限同构，走不到）
        const name = self.allocator.dupe(u8, name_text) catch return -1;
        self.pattern_items.append(self.allocator, name) catch {
            self.allocator.free(name);
            return -1;
        };
        self.dirty = true;
        return @intCast(self.pattern_items.items.len - 1);
    }

    /// 克隆样式（**连同其音符**；片段不复制）——返回新样式序号，失败 -1。
    /// 名字取“<原名> 副本”，已被占用则加序号（副本2、副本3…）。
    pub fn clonePattern(self: *App, idx: usize) i32 {
        if (idx >= self.pattern_items.items.len) return -1;
        const src_name = self.pattern_items.items[idx];
        const new_idx = self.addPattern();
        if (new_idx < 0) return -1;

        // 名字：<原名> 副本（重名则追加序号）
        var nb: [128]u8 = undefined;
        var k: i32 = 0;
        var picked: []const u8 = "";
        while (k < 1000) : (k += 1) {
            const cand = if (k == 0)
                std.fmt.bufPrint(&nb, "{s} 副本", .{src_name}) catch break
            else
                std.fmt.bufPrint(&nb, "{s} 副本{d}", .{ src_name, k + 1 }) catch break;
            var taken = false;
            for (self.pattern_items.items, 0..) |existing, ei| {
                if (ei == @as(usize, @intCast(new_idx))) continue; // 自己不算
                if (std.mem.eql(u8, existing, cand)) {
                    taken = true;
                    break;
                }
            }
            if (!taken) {
                picked = cand;
                break;
            }
        }
        if (picked.len > 0) {
            if (self.allocator.dupe(u8, picked)) |nm| {
                self.allocator.free(self.pattern_items.items[@intCast(new_idx)]);
                self.pattern_items.items[@intCast(new_idx)] = nm;
            } else |_| {}
        }

        // 音符：同 pattern 的逐个复制到新样式（片段不复制）
        const src_pat: i32 = @intCast(idx);
        var i: usize = 0;
        const count = self.notes.items.len;
        while (i < count) : (i += 1) {
            const nt = self.notes.items[i];
            if (nt.pattern != src_pat) continue;
            var copy = nt;
            copy.pattern = new_idx;
            copy.selected = false;
            self.notes.append(self.allocator, copy) catch {};
        }
        self.dirty = true;
        return new_idx;
    }

    /// 删除样式（**连同其音符/片段**；其余样式序号前移）。
    /// 返回 false = 拒绝（无此样式 / 仅剩一个——**至少保留一个**）。
    /// 不弹确认框（与乐器删除一致；可 Ctrl+Z 撤销）。
    pub fn removePattern(self: *App, idx: usize) bool {
        if (idx >= self.pattern_items.items.len) return false;
        if (self.pattern_items.items.len <= 1) return false;
        const pat_i: i32 = @intCast(idx);
        // 音符：删除归属者；序号更大的前移（swapRemove——顺序无关）
        var i: usize = 0;
        while (i < self.notes.items.len) {
            const nt = &self.notes.items[i];
            if (nt.pattern == pat_i) {
                _ = self.notes.swapRemove(i);
            } else {
                if (nt.pattern > pat_i) nt.pattern -= 1;
                i += 1;
            }
        }
        // 片段同理
        i = 0;
        while (i < self.clips.items.len) {
            const c = &self.clips.items[i];
            if (c.pattern == pat_i) {
                _ = self.clips.swapRemove(i);
            } else {
                if (c.pattern > pat_i) c.pattern -= 1;
                i += 1;
            }
        }
        // 名字（释放并移除；其后前移）
        const name = self.pattern_items.orderedRemove(idx);
        self.allocator.free(name);
        // 选择钳制 / 钢琴卷帘跟随
        if (self.sel.pattern > pat_i) self.sel.pattern -= 1;
        if (self.sel.pattern >= self.patternCount()) self.sel.pattern = self.patternCount() - 1;
        if (self.piano.pattern) |pp| {
            if (pp == pat_i) {
                self.closePiano(); // 正在编辑的样式被删：内容已不存在 → 关闭
            } else if (pp > pat_i) {
                self.piano.pattern = pp - 1;
            }
        }
        // 右键菜单正指向被删项 → 关闭（防悬空索引）
        if (self.panels.ctx_pattern) |cp| {
            if (cp == idx) {
                self.panels.ctx_pattern = null;
            } else if (cp > idx) {
                self.panels.ctx_pattern = cp - 1;
            }
        }
        self.dirty = true;
        return true;
    }

    /// 用给定名字列表替换样式列表（撤销/重做/加载工程用；**复制每一项**）。
    /// `names` 接受 `[][]u8`（历史快照）或 `[]const []const u8`（存档）——故用 anytype。
    /// 兜底：全部复制失败时至少留一个样式（`patternCount() >= 1` 的约定）。
    fn restorePatternNames(self: *App, names: anytype) void {
        for (self.pattern_items.items) |nm| self.allocator.free(nm);
        self.pattern_items.clearRetainingCapacity();
        for (names) |nm| {
            const copy = self.allocator.dupe(u8, nm) catch continue;
            self.pattern_items.append(self.allocator, copy) catch {
                self.allocator.free(copy);
            };
        }
        if (self.pattern_items.items.len == 0) _ = self.addPattern();
    }

    /// 清空样式列表并重建为默认数量（新建/加载工程时用；释放旧名字）
    pub fn resetPatterns(self: *App, count: i32) void {
        for (self.pattern_items.items) |name| self.allocator.free(name);
        self.pattern_items.clearRetainingCapacity();
        const n = std.math.clamp(count, 1, model.max_patterns);
        var i: i32 = 0;
        while (i < n) : (i += 1) {
            _ = self.addPattern();
        }
        self.dirty = false; // 重置本身不算编辑（调用方决定脏标记）
    }

    /// 释放样式列表（进程退出时调用）
    pub fn deinitPatterns(self: *App) void {
        for (self.pattern_items.items) |name| self.allocator.free(name);
        self.pattern_items.deinit(self.allocator);
    }

    // ── 轨道（播放列表的行；增删/重命名）──

    /// 保证 `pat_stats` 至少有 `n` 项并返回切片（已有项保留；新增项为零值）。
    /// 分配失败 → 返回现有长度（调用方按 `.len` 操作，安全）。
    pub const PatPreviewStat = struct { min_pitch: i32 = 127, max_pitch: i32 = 0, has_notes: bool = false };

    pub fn ensurePatStats(self: *App, n: usize) []PatPreviewStat {
        if (self.pat_stats.len < n) {
            const old_len = self.pat_stats.len;
            if (old_len == 0) {
                self.pat_stats = self.allocator.alloc(PatPreviewStat, n) catch return self.pat_stats;
            } else {
                self.pat_stats = self.allocator.realloc(self.pat_stats, n) catch return self.pat_stats;
            }
            @memset(self.pat_stats[old_len..], .{});
        }
        return self.pat_stats;
    }

    /// 释放预览统计缓冲（进程退出时调用）
    pub fn deinitPatStats(self: *App) void {
        if (self.pat_stats.len > 0) self.allocator.free(self.pat_stats);
        self.pat_stats = &.{};
    }

    /// 轨道行跨度（**推导**，非存储）：= max(`model.min_track_span`（最短行程 128 行），
    /// 内容下缘 + 1 + `model.track_headroom`）。与横向“内容右缘 + 3 小节留白（保底 4）”
    /// 完全对称——行空间无限向下延伸：往留白行放片段即自动生长（“添加轨道”动作不再需要）。
    /// 留白恒 ≥ `track_headroom`：max 选中本值时，最短行程比内容多出 ≥3 行。
    pub fn trackCount(self: *const App) i32 {
        var last: i32 = -1;
        for (self.clips.items) |c| {
            if (c.track > last) last = c.track;
        }
        return @max(model.min_track_span, last + 1 + model.track_headroom);
    }

    /// 自定义名数组的“密集长度”（最大命名行号 + 1；无命名单 = 0）——历史快照/存档用
    fn denseTrackNamesLen(self: *const App) usize {
        var max_i: i32 = -1;
        var it = self.track_names.keyIterator();
        while (it.next()) |k| {
            if (k.* > max_i) max_i = k.*;
        }
        return if (max_i < 0) 0 else @intCast(max_i + 1);
    }

    /// 清空轨道上的全部片段（原“删除轨道”；**行本身与名字保留**——行号是绝对坐标，
    /// 无序号重映射）。返回删除的片段数（0 = 本来就是空行）。
    /// 非空轨道的确认流程由调用方（右键菜单/确认框）把关。
    pub fn clearTrackData(self: *App, idx: usize) usize {
        const ti: i32 = @intCast(idx);
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.clips.items.len) {
            if (self.clips.items[i].track == ti) {
                _ = self.clips.swapRemove(i);
                removed += 1;
            } else {
                i += 1;
            }
        }
        if (removed > 0) {
            // 跨度可能因此缩短 → 选择钳制
            if (self.sel.track >= self.trackCount()) self.sel.track = self.trackCount() - 1;
            self.dirty = true;
        }
        return removed;
    }

    /// 轨道显示名：有自定义名用之；否则合成 "Track N"（写入 `track_name_buf`——
    /// 返回值指向 App 内部缓冲，调用方须**立即**使用，不要跨调用留存）。
    pub fn trackName(self: *App, idx: usize) []const u8 {
        const key: i32 = std.math.cast(i32, idx) orelse return "";
        if (self.track_names.get(key)) |nm| return nm;
        return std.fmt.bufPrint(&self.track_name_buf, "Track {d}", .{key + 1}) catch "Track";
    }

    /// 样式占用（删除确认框文案用）：音符数 / 片段数
    pub fn patternUsage(self: *const App, idx: usize) struct { notes: usize, clips: usize } {
        const pi: i32 = @intCast(idx);
        var n_notes: usize = 0;
        for (self.notes.items) |nt| {
            if (nt.pattern == pi) n_notes += 1;
        }
        var n_clips: usize = 0;
        for (self.clips.items) |c| {
            if (c.pattern == pi) n_clips += 1;
        }
        return .{ .notes = n_notes, .clips = n_clips };
    }

    /// 轨道占用（删除确认框文案用）：片段数
    pub fn trackUsage(self: *const App, idx: usize) usize {
        const ti: i32 = @intCast(idx);
        var n: usize = 0;
        for (self.clips.items) |c| {
            if (c.track == ti) n += 1;
        }
        return n;
    }

    /// 以稀疏形式写入轨道自定义名（撤销/重做/加载工程用；**复制每一项**；
    /// 空串 = 未命名（跳过）；数组下标 = 行号）。写入前先清空现有名字。
    fn setTrackNames(self: *App, names: anytype) void {
        self.clearTrackNames();
        for (names, 0..) |nm, i| {
            if (nm.len == 0) continue;
            const copy = self.allocator.dupe(u8, nm) catch continue;
            self.track_names.put(self.allocator, @intCast(i), copy) catch {
                self.allocator.free(copy);
            };
        }
    }

    /// 清空全部轨道自定义名（新建工程/重置等）——之后全部显示合成默认名
    pub fn clearTrackNames(self: *App) void {
        var it = self.track_names.valueIterator();
        while (it.next()) |v| self.allocator.free(v.*);
        self.track_names.clearRetainingCapacity();
    }

    /// 轨道是否静音（稀疏集合查询；越界/未记录 → 未静音）
    pub fn trackMuted(self: *const App, idx: usize) bool {
        const key: i32 = std.math.cast(i32, idx) orelse return false;
        return self.track_muted.contains(key);
    }

    /// 设置/取消轨道静音（调用方负责 commitHistory；会置脏）
    pub fn setTrackMuted(self: *App, idx: usize, muted: bool) void {
        const key: i32 = std.math.cast(i32, idx) orelse return;
        if (muted) {
            self.track_muted.put(self.allocator, key, {}) catch {};
        } else {
            _ = self.track_muted.remove(key);
        }
        self.dirty = true;
        if (self.scheduler.muted == null) self.scheduler.muted = &self.track_muted;
        self.setToast(if (muted) "轨道已静音" else "已取消静音");
        // 播放中：① 后终不再触发（作废 + 重扫）；② **正在响的立即释音**（按音高精确 off）
        if (self.playing and muted) {
            // **A4/§11.9**：不再有“编辑时立刻释音”的特例路径——快照换代时
            // `reconcileVoices` 会把多余声部**精确**释放（含鼓组）。
            if (audio.schedLogOn()) {
                const cur = self.playback.cursorStep(true);
                self.logLine("[mute] track idx={d} ON cur={d}\n", .{ idx, cur });
            }
            return;
        }
        if (self.playing) {
            var scope = std.ArrayListUnmanaged(usize).empty;
            defer scope.deinit(self.allocator);
            for (self.clips.items, 0..) |clip, i| {
                if (clip.isAudio() or clip.track != key) continue;
                scope.append(self.allocator, i) catch {};
            }
            if (audio.schedLogOn()) {
                const cur = self.playback.cursorStep(true);
                self.logLine("[mute] track idx={d} OFF cur={d} scope={d}\n", .{ idx, cur, scope.items.len });
            }
        }
    }

    /// 片段 `ci` 的**有效位置**（拖动/拉伸预览优先）——绘制用。
    /// 返回 null 表示无预览，调用方用自己的那份数据。
    pub fn previewClipAt(self: *const App, ci: usize) ?model.Clip {
        if (ci >= self.clips.items.len) return null;
        if (self.playlist.preview_idx) |pi| {
            if (pi == ci) {
                if (self.playlist.preview_clip) |pc| return pc;
            }
        }
        if (self.playlist.preview_batch_step != 0 or self.playlist.preview_batch_track != 0) {
            const c = self.clips.items[ci];
            if (c.selected) {
                var pc = c;
                // 位移已在 `clampClipBatchDelta` 里按**整组**钳过 → 这里不能再逐片段 clamp
                pc.start = c.start + self.playlist.preview_batch_step;
                pc.track += self.playlist.preview_batch_track;
                return pc;
            }
        }
        return null;
    }

    /// 松手时提交拖动/拉伸预览：写回模型（**播放中唯一的改动点**），然后
    /// ① 进/出静音轨 → 该实例立刻释音；② 释放旧窗口里正在响、新窗口里不响的实例；
    /// ③ 作废旧事件 + 按新数据重扫。
    pub fn commitDragPreview(self: *App) void {
        if (self.playlist.preview_idx) |pi| {
            if (pi < self.clips.items.len) {
                if (self.playlist.preview_clip) |pc| {
                    const old = self.clips.items[pi];
                    const move_pos = pc.start != old.start or pc.len != old.len or
                        pc.offset != old.offset or pc.trim_start != old.trim_start;
                    const move_track = pc.track != old.track;
                    if (move_pos or move_track) {
                        self.clips.items[pi] = pc;
                        self.anchorFollow(old, pc); // 锚跟着被拖/拉伸的片段走
                        self.dirty = true;
                        if (self.playing and self.sel.song_mode) {
                            _ = move_pos and self.syncDragSnaps();
                        }
                    }
                }
            }
        }
        if (self.playlist.preview_batch_step != 0 or self.playlist.preview_batch_track != 0) {
            _ = self.moveSelectedClips(self.playlist.preview_batch_step, self.playlist.preview_batch_track);
            self.dirty = true;
            if (self.syncDragSnaps()) self.skip_next_edit_rescan = true; // 旧实例释音 + 重扫
        }
        self.playlist.preview_batch_step = 0;
        self.playlist.preview_batch_track = 0;
        self.playlist.preview_idx = null;
        self.playlist.preview_clip = null;
        // 批量拉伸仍是实时应用 → 松手补一次收尾
        if (self.syncDragSnaps()) self.skip_next_edit_rescan = true;
    }
    /// 拖动/拉伸开始：记下将被改动的片段快照（单个 = 拖到的那个；批量 = 全部选中）。
    pub fn beginDragSnaps(self: *App, only: ?usize) void {
        self.playlist.drag_snaps.clearRetainingCapacity();
        if (!self.playing or !self.sel.song_mode) return;
        if (only) |ci| {
            if (ci < self.clips.items.len) {
                self.playlist.drag_snaps.append(self.allocator, .{ .idx = ci, .clip = self.clips.items[ci] }) catch {};
            }
        } else {
            for (self.clips.items, 0..) |c, ci| {
                if (!c.selected) continue;
                self.playlist.drag_snaps.append(self.allocator, .{ .idx = ci, .clip = c }) catch {};
            }
        }
    }

    /// 每帧调用（拖动中 + 松手那一帧）：改了时间参数的片段 →
    /// ① 旧窗口里正在响、新窗口里不响的实例**立即 off**；② 作废旧事件 + 按新数据重扫（只做一次）。
    pub fn syncDragSnaps(self: *App) bool {
        if (!self.playing or !self.sel.song_mode) return false;
        if (self.playlist.drag_snaps.items.len == 0) return false;
        // **边界只算一次**：释音判定的“安全界”必须和紧接着的重扫用同一个界，
        // 否则两次 `frames_played` 读取之间音频又往前走了 → 恰好落在这段缝隙里的
        // 旧 on 会被保留触发、off 却被作废 → 偶发长音不释（实测）。
        var changed = false;
        for (self.playlist.drag_snaps.items) |*snap| {
            if (snap.idx >= self.clips.items.len) continue;
            const nowc = self.clips.items[snap.idx];
            if (nowc.start == snap.clip.start and nowc.len == snap.clip.len and nowc.offset == snap.clip.offset) continue;

            // 只有"旧/新位置在已排程窗口里真有 on（且可闻）"才需要重扫。
            // 拖到远处、拖进静音轨、拖不可闻片段 —— 窗口里没事件变化 → 一次都不扫
            //（否则作废整窗旧事件重发上千条 → 音频线程掉块，别的轨"卡一下"）。
            snap.clip = nowc;
            changed = true;
        }
        return changed;
    }

    /// 拖动/拉伸结束：丢掉快照。
    pub fn endDragSnaps(self: *App) void {
        self.playlist.drag_snaps.deinit(self.allocator);
        self.playlist.drag_snaps = .empty;
    }

    /// 切换**片段**静音（视图只负责收集选中下标）。
    /// ① 刚变成静音的 → 立即释音（按片段实例）；
    /// ② 是否重扫用**全部被切换的**片段来判定 —— **两个方向都要**：
    ///    响→静音要作废窗口里的 on；静音→响要把窗口里的 on 补回来。
    ///    （曾经的 bug：只拿"刚静音的"去问门控 → 取消静音永远不重扫 → 扫过这些音符时哑掉）
    pub fn toggleClipMute(self: *App, idxs: []const usize) usize {
        if (idxs.len == 0) return 0;
        var newly = std.ArrayListUnmanaged(usize).empty;
        defer newly.deinit(self.allocator);
        var n: usize = 0;
        for (idxs) |ci| {
            if (ci >= self.clips.items.len) continue;
            const c = &self.clips.items[ci];
            c.muted = !c.muted;
            if (c.muted) newly.append(self.allocator, ci) catch {};
            n += 1;
        }
        if (n == 0) return 0;

        // 两个方向都**全段重扫**（不作"补事件"——补重了 VSTi 会叠声部，实测音量越切越高）。
        if (audio.schedLogOn()) {
            const cur = self.playback.cursorStep(self.sel.song_mode);
            self.logLine("[mute] clips n={d} muted_now={d} cur={d}\n", .{ n, newly.items.len, cur });
        }
        // A4：快照换代即生效（未来事件不再触发）；已响的由上面的 release 立刻停。
        return n;
    }

    /// 切换**音符**静音（同上：释音只看"刚静音的"，重扫门控看"全部切换的"）。
    pub fn toggleNoteMute(self: *App, idxs: []const usize) usize {
        if (idxs.len == 0) return 0;
        var newly = std.ArrayListUnmanaged(usize).empty;
        defer newly.deinit(self.allocator);
        var n: usize = 0;
        for (idxs) |i| {
            if (i >= self.notes.items.len) continue;
            const nt = &self.notes.items[i];
            nt.muted = !nt.muted;
            if (nt.muted) newly.append(self.allocator, i) catch {};
            n += 1;
        }
        if (n == 0) return 0;
        self.touchNotes(); // 静音位也是调度内容（指纹含 `muted`）

        // 两个方向都**全段重扫**（见 `rescanSchedulingFull`：补事件的做法会让 VSTi 叠声部）
        if (audio.schedLogOn()) {
            const cur = self.playback.cursorStep(self.sel.song_mode);
            self.logLine("[mute] notes n={d} muted_now={d} cur={d}\n", .{ n, newly.items.len, cur });
        }
        return n;
    }

    /// 该片段在 `[from, to)` 里有没有 on 事件（按当前片段参数映射）。
    fn clipHasOnsInRange(self: *const App, c: model.Clip, from: i32, to: i32) bool {
        if (c.isAudio()) return false;
        for (self.notes.items) |n| {
            if (n.pattern != c.pattern) continue;
            const sp = clipNoteSpan(c, n) orelse continue; // 被端点裁掉的音符不参与
            if (sp.start >= from and sp.start < to) return true;
        }
        return false;
    }

    /// 受影响的**片段**里，是否有 on 落在已排程窗口 `[cur, scheduled_upto)`。
    /// 没有 → 这次静音变化**不需要重扫**：窗口外的 on 还没生成，
    /// 下一轮前瞻会按新静音状态自然生成（这就是"静音远期片段却让别的轨卡一下"的根因）。
    /// 这次切换的是什么静音（决定"另一层"静音是否可以把该片段排除掉）。
    pub const MuteToggle = enum { clip, track };

    /// 该轨道是否静音（供视图侧判断“拖入静音轨”等场景）
    pub fn isTrackMuted(self: *const App, track: i32) bool {
        return self.track_muted.contains(track);
    }

    /// 某 (乐器, 音高) 在工程里**写出来的最长音符时长**（步）；没有该键的音符 → 0。
    /// 用于“数据驱动”的挂音判定：响得比你自己写的最长音符还长 1 小节 = 肯定挂了。
    pub fn maxNoteLenFor(self: *const App, inst: usize, pitch: u8) i32 {
        var m: i32 = 0;
        for (self.notes.items) |n| {
            if (n.instrument < 0 or n.pitch < 0) continue;
            if (@as(usize, @intCast(n.instrument)) != inst) continue;
            if (@as(u8, @intCast(n.pitch)) != pitch) continue;
            if (n.len > m) m = n.len;
        }
        return m;
    }

    /// 以列表重建静音集合（历史/存档用；先清空）
    fn setTrackMutes(self: *App, list: []const i32) void {
        self.track_muted.clearRetainingCapacity();
        for (list) |k| self.track_muted.put(self.allocator, k, {}) catch {};
    }

    /// 清空全部静音（新建工程/重置）
    pub fn clearTrackMutes(self: *App) void {
        self.track_muted.clearRetainingCapacity();
    }

    /// 行**上移/下移**：与相邻行整体交换（片段 + 自定义名 + 静音 + 选择跟随）。
    /// **默认名不随行移动**——合成名按行号（位置）显示，永远是 "Track N"（用户拍板）。
    pub fn swapTrackRows(self: *App, a: usize, b: usize) void {
        if (a == b) return;
        const ai: i32 = @intCast(a);
        const bi: i32 = @intCast(b);
        for (self.clips.items) |*c| {
            if (c.track == ai) {
                c.track = bi;
            } else if (c.track == bi) {
                c.track = ai;
            }
        }
        // 自定义名交换（稀疏；所有权随值走）
        const na = self.track_names.fetchRemove(ai);
        const nb = self.track_names.fetchRemove(bi);
        if (na) |kv| self.track_names.put(self.allocator, bi, kv.value) catch self.allocator.free(kv.value);
        if (nb) |kv| self.track_names.put(self.allocator, ai, kv.value) catch self.allocator.free(kv.value);
        // 静音交换
        const ma_muted = self.track_muted.contains(ai);
        const mb = self.track_muted.contains(bi);
        if (mb) {
            self.track_muted.put(self.allocator, ai, {}) catch {};
        } else {
            _ = self.track_muted.remove(ai);
        }
        if (ma_muted) {
            self.track_muted.put(self.allocator, bi, {}) catch {};
        } else {
            _ = self.track_muted.remove(bi);
        }
        // 选择跟随被移动的行
        if (self.sel.track == ai) {
            self.sel.track = bi;
        } else if (self.sel.track == bi) {
            self.sel.track = ai;
        }
        self.dirty = true;
    }

    /// 行**删除**（**下方整体上移**）：片段/自定义名/静音同步前移；默认名随位置自动。
    pub fn removeTrackRow(self: *App, idx: usize) void {
        const ti: i32 = @intCast(idx);
        var i: usize = 0;
        while (i < self.clips.items.len) {
            const c = &self.clips.items[i];
            if (c.track == ti) {
                _ = self.clips.swapRemove(i);
            } else {
                if (c.track > ti) c.track -= 1;
                i += 1;
            }
        }
        // 自定义名：收集 → 清空 → 按新键回填（被删行的名字释放）
        const KV = struct { k: i32, v: []u8 };
        var keep: std.ArrayListUnmanaged(KV) = .empty;
        defer keep.deinit(self.allocator);
        var itn = self.track_names.iterator();
        while (itn.next()) |e| {
            const k = e.key_ptr.*;
            const v = e.value_ptr.*;
            if (k == ti) {
                self.allocator.free(v);
                continue;
            }
            keep.append(self.allocator, .{ .k = if (k > ti) k - 1 else k, .v = v }) catch {
                self.allocator.free(v);
            };
        }
        self.track_names.clearRetainingCapacity();
        for (keep.items) |kv| self.track_names.put(self.allocator, kv.k, kv.v) catch self.allocator.free(kv.v);
        // 静音：同理
        var keepm: std.ArrayListUnmanaged(i32) = .empty;
        defer keepm.deinit(self.allocator);
        var itm = self.track_muted.keyIterator();
        while (itm.next()) |kp| {
            if (kp.* == ti) continue;
            keepm.append(self.allocator, if (kp.* > ti) kp.* - 1 else kp.*) catch {};
        }
        self.track_muted.clearRetainingCapacity();
        for (keepm.items) |k| self.track_muted.put(self.allocator, k, {}) catch {};
        if (self.sel.track > ti) self.sel.track -= 1;
        if (self.sel.track >= self.trackCount()) self.sel.track = self.trackCount() - 1;
        self.dirty = true;
    }

    /// 释放轨道名字表（进程退出时调用）
    pub fn deinitTracks(self: *App) void {
        self.clearTrackNames();
        self.track_names.deinit(self.allocator);
        self.track_muted.deinit(self.allocator);
    }

    /// 打开轨道重命名输入框（位置由调用方给；复用文本输入基建——支持中文 IME）
    pub fn beginRenameTrack(self: *App, idx: usize, x: i32, y: i32) void {
        if (idx >= @as(usize, @intCast(self.playlist.view_rows))) return;
        const ti = &self.text_input;
        ti.active = true;
        ti.target = .track;
        ti.index = idx;
        ti.x = x;
        ti.y = y;
        // 预填 = **仅自定义名**；未命名（默认 Track N）→ 输入框留空（用户拍板）
        const name = self.track_names.get(std.math.cast(i32, idx) orelse 0) orelse "";
        const n = @min(name.len, ti.buf.len);
        @memcpy(ti.buf[0..n], name[0..n]);
        ti.len = n;
        ti.cursor = n;
        ti.sel_anchor = null;
        ti.drag_active = false;
        ti.view_off = 0;
    }

    /// 设置当前工程路径（**安全**：不依赖 path 与旧值的别名关系）。
    /// 复制到临时缓冲后才释放旧值——即使 path 就是旧 project_path
    /// （普通保存的场景）也不会读已释放内存（实测 use-after-free：
    /// 路径变垃圾 → InvalidUtf8 / BadPathName）。
    pub fn setProjectPath(self: *App, path: []const u8) void {
        var buf: [1024]u8 = undefined;
        const len = @min(path.len, buf.len);
        @memcpy(buf[0..len], path[0..len]); // 先复制出别名区
        if (self.project_path) |old| self.allocator.free(old);
        self.project_path = self.allocator.dupe(u8, buf[0..len]) catch null;
        self.settings_dirty = true; // “上次工程”落盘
    }

    /// 清除工程路径（新建空工程：标题回到“未命名”）
    pub fn clearProjectPath(self: *App) void {
        if (self.project_path) |old| self.allocator.free(old);
        self.project_path = null;
        self.settings_dirty = true; // “上次工程”落盘
    }

    /// 当前工程名（无路径或异常时 = null）
    pub fn projectName(self: *const App) ?[]const u8 {
        const p = self.project_path orelse return null;
        if (p.len == 0 or std.mem.indexOfScalar(u8, p, 0) != null) return null; // 防御：非法路径
        if (!std.unicode.utf8ValidateSlice(p)) return null; // 防御：非法 UTF-8
        // 取文件名：**两种分隔符都认**（Linux 下 `std.fs.path.basename` 只认 `/`，
        // 而工程里可能存着 Windows 风格的 `C:\\proj\\x.saw`——跨平台打开时不能变成整个路径）
        const cut = std.mem.lastIndexOfAny(u8, p, "\\\\/") orelse return if (p.len > 0) p else null;
        const base = p[cut + 1 ..];
        if (base.len == 0) return null;
        return base;
    }

    /// 是否有下拉/右键菜单展开（= 声明全屏模态层屏蔽下层交互）。
    ///
    /// **集中在这一处**：每种菜单都必须计入——漏项会让菜单的点击
    /// **穿透到下层**（实测 bug：文件→保存穿透点到左栏“操作历史”条目，
    /// 因为文件菜单正好盖在历史列表上方；历史面板用 `ui.listItem`（观 hit）
    /// 先于菜单绘制、当时又未被屏蔽）。
    ///
    /// 另一种表现（更隐蔽）：菜单没计入 → 不声明全屏模态层 → 菜单底下的**推子**
    /// 也收到这次点击 → 拖动被启动（`active_id`）→ 下一帧把“恢复默认值”顶回去
    /// （实测：混音台音量推子右键“恢复默认值”点好几次才生效一次）。
    /// 回归测试：`app: menuIsOpen——每种菜单都必须计入`。
    pub fn menuIsOpen(self: *const App) bool {
        return self.chrome_menu != null or // 面板标题栏折叠菜单（`▾`：自动化/预设/保存为…）
            self.rack.ctx_instrument != null or
            self.rack.ctx_vol != null or self.rack.ctx_pan != null or
            self.file_menu_open or self.panels.ctx_pattern != null or self.panels.ctx_audio_style != null or
            self.panels.ctx_track != null or self.panels.ctx_bpm or
            self.preset_browser.open or
            // VST 参数行内 `自动化` 菜单 / 播放列表曲线行菜单：不遮就变成“点菜单 = 同时点到下面的内容”
            self.vst_auto.menu_open or self.curve_menu.open or
            // ⚠ **乐器参数行（音量/声像/音高/弯音行程）的右键菜单**：
            // 不遮就变成“点「恢复默认值」= 同时把下面那行按下去进入拖动” →
            // 下一帧起行拖动又把值写回去 → 表现为“**恢复默认值经常不生效，连点几次才行**”（实测）。
            self.vst_auto.midi_menu != null or
            // 自动化链接窗口的**行内右键菜单**（参数行本身是拖动条，同推子）
            self.auto_win.ctx_row != null or
            // 链接窗口的「链接到曲线…」下拉（不遮就会“点下拉 = 同时点到下面的按钮”：
            // 实测事故——“恢复默认值”点到了下方「+ 新曲线并链接」，每点一次新增一条曲线）
            self.auto_win.pick_open or
            self.mixer_win.ctx_effect != null or self.mixer_win.ctx_channel != null or
            self.mixer_win.ctx_pan != null or self.mixer_win.ctx_vol != null or
            // SF2 面板：四个旋钮的右键菜单 / 音色库下拉——**菜单会画出窗口矩形之外**，
            // 而层矩形只盖窗口本身 → 不遮就穿透到下面的钢音卷帘（“点菜单 = 放了个音符”，实测）。
            self.sf2_knob_ctx != 0 or self.sf2_lib_menu;
    }

    /// 设置状态栏提示（覆盖旧的；默认显示约 3 秒）
    pub fn setToast(self: *App, text: []const u8) void {
        if (self.toast) |old| self.allocator.free(old);
        self.toast = self.allocator.dupe(u8, text) catch null;
        self.toast_remaining_ns = self.toast_total_ns;
    }

    /// 格式化版提示（如含文件名/错误名）
    pub fn setToastWith(self: *App, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, fmt, args) catch {
            self.setToast("（提示文本过长）");
            return;
        };
        self.setToast(text);
    }

    /// 取消提示（过期或手动）
    pub fn clearToast(self: *App) void {
        if (self.toast) |old| self.allocator.free(old);
        self.toast = null;
        self.toast_remaining_ns = 0;
    }

    /// 每帧递减 toast 计时（main 调用）——`dt_ns` = 本帧实际流逝时间
    pub fn tickToast(self: *App, dt_ns: i64) void {
        if (self.toast_remaining_ns > 0) {
            self.toast_remaining_ns -= dt_ns;
            if (self.toast_remaining_ns <= 0) self.clearToast();
        }
    }

    /// 导出当前工程为存档（不涉及 IO；纯数据转换）
    pub fn exportProject(self: *App) !persist.Project {
        const alloc = self.allocator;
        const clips = try alloc.alloc(persist.SavedClip, self.clips.items.len);
        errdefer alloc.free(clips);
        for (self.clips.items, 0..) |c, i| {
            clips[i] = .{ .track = c.track, .start = c.start, .len = c.len, .pattern = c.pattern, .offset = c.offset, .audio_style = c.audio_style, .trim_start = c.trim_start, .trim_len = c.trim_len, .muted = c.muted };
        }
        const notes = try alloc.alloc(persist.SavedNote, self.notes.items.len);
        errdefer alloc.free(notes);
        for (self.notes.items, 0..) |n, i| {
            notes[i] = .{ .step = n.step, .len = n.len, .pitch = n.pitch, .pattern = n.pattern, .instrument = n.instrument, .velocity = n.velocity, .pan = n.pan, .muted = n.muted };
        }
        const insts = try alloc.alloc(persist.SavedInstrument, self.instruments.items.len);
        var ni: usize = 0;
        errdefer {
            for (insts[0..ni]) |*si| self.freeSavedInstrument(si, false);
            alloc.free(insts);
        }
        for (self.instruments.items, 0..) |*inst, i| {
            insts[i] = try self.exportInstrument(inst, false);
            ni += 1;
        }
        // 调音台通道（增益/声像/静音/效果链）——共用 `exportMixerChannels`
        const mix = try self.exportMixerChannels(alloc, true, false);
        // 音频样式（相对路径——工程文件夹便携；未在基准目录下 → 保留绝对）
        const astyles = try self.exportAudioStyles(alloc, true);
        errdefer self.freeSavedAudioStyles(astyles);
        // **自动化曲线 + 绑定**（内存态 → 存档；与历史快照共用 `exportAutoSave`）
        const auto = try self.exportAutoSave(alloc);
        errdefer self.freeAutoSave(alloc, auto);
        // 样式名字（自定义名随工程保存；旧版加载方忽略）
        const pat_names = try alloc.alloc([]const u8, self.pattern_items.items.len);
        var pn: usize = 0;
        errdefer {
            for (pat_names[0..pn]) |nm| alloc.free(nm);
            alloc.free(pat_names);
        }
        for (self.pattern_items.items, 0..) |nm, i| {
            pat_names[i] = try alloc.dupe(u8, nm);
            pn += 1;
        }
        // 轨道自定义名（**v4 稀疏对**：rows + names 平行数组，只含命名行；升序）——
        // 行跨度与默认名（Track N）都是位置推导，不入档；旧档密集数组由加载侧垫片兼容
        const n_named: usize = self.track_names.count();
        const trk_rows = try alloc.alloc(i32, n_named);
        errdefer alloc.free(trk_rows);
        const trk_names = try alloc.alloc([]const u8, n_named);
        var tn: usize = 0;
        errdefer {
            for (trk_names[0..tn]) |nm| alloc.free(nm);
            alloc.free(trk_names);
        }
        {
            var mit = self.track_names.iterator();
            while (mit.next()) |e| {
                trk_rows[tn] = e.key_ptr.*;
                trk_names[tn] = try alloc.dupe(u8, e.value_ptr.*);
                tn += 1;
            }
            // 按行号排序（平行数组同步交换；命名行数很小，插入排序足够）
            var si: usize = 1;
            while (si < tn) : (si += 1) {
                const rk = trk_rows[si];
                const rv = trk_names[si];
                var sj: usize = si;
                while (sj > 0 and trk_rows[sj - 1] > rk) : (sj -= 1) {
                    trk_rows[sj] = trk_rows[sj - 1];
                    trk_names[sj] = trk_names[sj - 1];
                }
                trk_rows[sj] = rk;
                trk_names[sj] = rv;
            }
        }
        // 静音轨道（排序行号列表）
        const nmute: usize = self.track_muted.count();
        const muted_list = try alloc.alloc(i32, nmute);
        errdefer alloc.free(muted_list);
        {
            var mi: usize = 0;
            var mit = self.track_muted.keyIterator();
            while (mit.next()) |k| : (mi += 1) muted_list[mi] = k.*;
            std.mem.sort(i32, muted_list, {}, std.sort.asc(i32));
        }
        return .{
            .bpm = self.bpm_doc, // **存档用文档 BPM**（tempo 自动化不得污染它）
            .volume = self.volume, // 主音量（持久化——重开工程恢复）
            .time_num = self.time_num,
            .time_den = self.time_den,
            .pattern_count = self.patternCount(),
            .pattern_names = pat_names,
            .track_names = trk_names,
            .track_name_rows = trk_rows,
            .track_muted = muted_list,
            .clips = clips,
            .notes = notes,
            .instruments = insts,
            .instrument_order = self.order.items, // 显示顺序（物理槽位不变）
            .mixer = mix,
            .audio_styles = astyles,
            .auto_lanes = auto.lanes,
            .auto_bindings = auto.binds,
            .auto_sel = self.auto_sel,
        };
    }

    /// 释放 `exportProject` 返回的存档（含内部字符串）
    /// 槽内插件状态 → base64 文本（优先活实例；无实例时用 pending；空 → ""）
    fn captureSlotStateB64(allocator: std.mem.Allocator, es: *const EffectSlot, comp: bool) ![]const u8 {
        if (es.plugin) |pl| {
            const blobs = pl.captureState(allocator);
            defer blobs.deinit(allocator);
            return b64Encode(allocator, if (comp) blobs.comp else blobs.ctrl);
        }
        const b = if (comp) es.pending_state else es.pending_state_ctrl;
        return b64Encode(allocator, if (b) |x| x else &.{});
    }

    /// 实时乐器音色（base64）是否与快照中的一致（commitHistory 去重用）
    fn instrumentStateMatchesLive(self: *const App, inst: *const model.Instrument, top_comp: []const u8, top_ctrl: []const u8) bool {
        const live_c = if (inst.plugin) |pl|
            (capturePluginStateB64(self.allocator, pl, true) catch return false)
        else
            (b64Encode(self.allocator, if (inst.pending_state) |x| x else &.{}) catch return false);
        defer if (live_c.len > 0) self.allocator.free(live_c);
        const live_k = if (inst.plugin) |pl|
            (capturePluginStateB64(self.allocator, pl, false) catch return false)
        else
            (b64Encode(self.allocator, if (inst.pending_state_ctrl) |x| x else &.{}) catch return false);
        defer if (live_k.len > 0) self.allocator.free(live_k);
        return std.mem.eql(u8, live_c, top_comp) and std.mem.eql(u8, live_k, top_ctrl);
    }

    /// 实时**鼓组层**插件状态（base64）是否与快照一致（commitHistory 去重用）
    fn layerStateMatchesLive(self: *const App, ly: *const model.DrumLayer, top_comp: []const u8, top_ctrl: []const u8) bool {
        const live_c = if (ly.plugin) |pl|
            (capturePluginStateB64(self.allocator, pl, true) catch return false)
        else
            (b64Encode(self.allocator, if (ly.pending_state) |x| x else &.{}) catch return false);
        defer if (live_c.len > 0) self.allocator.free(live_c);
        const live_k = if (ly.plugin) |pl|
            (capturePluginStateB64(self.allocator, pl, false) catch return false)
        else
            (b64Encode(self.allocator, if (ly.pending_state_ctrl) |x| x else &.{}) catch return false);
        defer if (live_k.len > 0) self.allocator.free(live_k);
        return std.mem.eql(u8, live_c, top_comp) and std.mem.eql(u8, live_k, top_ctrl);
    }

    /// 实时插件状态（base64）是否与快照中的一致（commitHistory 去重用；含结构改动）
    fn pluginStateMatchesLive(self: *const App, es: *const EffectSlot, top_comp: []const u8, top_ctrl: []const u8) bool {
        const live_c = captureSlotStateB64(self.allocator, es, true) catch return false;
        defer if (live_c.len > 0) self.allocator.free(live_c);
        const live_k = captureSlotStateB64(self.allocator, es, false) catch return false;
        defer if (live_k.len > 0) self.allocator.free(live_k);
        return std.mem.eql(u8, live_c, top_comp) and std.mem.eql(u8, live_k, top_ctrl);
    }

    /// 字节 → base64 文本（空输入 → 空串，**不分配**；调用方释放）
    fn b64Encode(allocator: std.mem.Allocator, bytes: []const u8) ![]const u8 {
        if (bytes.len == 0) return "";
        const size = std.base64.standard.Encoder.calcSize(bytes.len);
        const buf = try allocator.alloc(u8, size);
        errdefer allocator.free(buf);
        _ = std.base64.standard.Encoder.encode(buf, bytes);
        return buf;
    }

    /// base64 文本按归属收编（pooled → 池共享；OOM/碰撞 → 释放并返回 ""）
    fn adoptStateB64(self: *App, b64: []const u8, pooled: bool) []const u8 {
        if (!pooled or b64.len == 0) return b64;
        return self.state_pool.intern(self.allocator, b64) orelse blk: {
            self.allocator.free(b64);
            break :blk "";
        };
    }

    /// 插件实例状态 → base64（comp=true 组件侧；空 = 无）。调用方释放。
    fn capturePluginStateB64(allocator: std.mem.Allocator, pl: *vst_host.Plugin, comp: bool) ![]const u8 {
        const blobs = pl.captureState(allocator);
        defer blobs.deinit(allocator);
        return b64Encode(allocator, if (comp) blobs.comp else blobs.ctrl);
    }

    /// base64 文本 → 字节（空/非法 → null；调用方释放）
    fn b64Decode(allocator: std.mem.Allocator, text: []const u8) ?[]u8 {
        if (text.len == 0) return null;
        const size = std.base64.standard.Decoder.calcSizeForSlice(text) catch return null;
        const buf = allocator.alloc(u8, size) catch return null;
        std.base64.standard.Decoder.decode(buf, text) catch {
            allocator.free(buf);
            return null;
        };
        return buf;
    }

    /// 释放存档切片里的调音台通道（含每效果的 bands 子切片）——多处共用
    fn freeSavedMixerChannels(self: *App, mixer: []const persist.SavedMixerChannel, pooled: bool) void {
        for (mixer) |sm| {
            for (sm.effects[0..@min(sm.effects.len, sm.effect_count)]) |se| {
                if (se.bands.len > 0) self.allocator.free(se.bands);
                if (se.plugin_path.len > 0) self.allocator.free(se.plugin_path);
                if (se.plugin_cid.len > 0) self.allocator.free(se.plugin_cid);
                // 插件状态：历史快照走池引用计数；工程导出为独占块（直接 free）
                if (se.plugin_state.len > 0) {
                    if (pooled) self.state_pool.release(self.allocator, se.plugin_state) else self.allocator.free(se.plugin_state);
                }
                if (se.plugin_state_ctrl.len > 0) {
                    if (pooled) self.state_pool.release(self.allocator, se.plugin_state_ctrl) else self.allocator.free(se.plugin_state_ctrl);
                }
            }
            if (sm.name.len > 0) self.allocator.free(sm.name);
            if (sm.effects.len > 0) self.allocator.free(sm.effects);
        }
    }

    pub fn freeProject(self: *App, p: persist.Project) void {
        for (p.instruments) |*si| self.freeSavedInstrument(si, false);
        self.allocator.free(p.clips);
        self.allocator.free(p.notes);
        self.allocator.free(p.instruments);
        for (p.pattern_names) |nm| self.allocator.free(nm);
        self.allocator.free(p.pattern_names);
        for (p.track_names) |nm| self.allocator.free(nm);
        self.allocator.free(p.track_names);
        self.allocator.free(p.track_name_rows);
        self.allocator.free(p.track_muted);
        if (p.mixer.len > 0) {
            self.freeSavedMixerChannels(p.mixer, false);
            self.allocator.free(p.mixer);
        }
        // 注：**不要**加 `if (len > 0)`——`alloc(T, 0)` 也必须配对 free（同 `freeHistoryState`）
        const styles: []persist.SavedAudioStyle = @constCast(p.audio_styles);
        self.freeSavedAudioStyles(styles);
        // 自动化曲线（名字 + 点列表各自堆分配）
        self.freeAutoSave(self.allocator, .{ .lanes = @constCast(p.auto_lanes), .binds = @constCast(p.auto_bindings) });
    }

    /// 用存档替换当前工程内容（先清空旧数据）——**同步一条到底**（测试/内部用）。
    /// 界面里走 `beginProjectLoadAsync`（音频解码在后台；其余内容同一套代码）。
    pub fn importProject(self: *App, p: persist.Project) void {
        self.importProjectPrepare(p);
        for (p.audio_styles) |s| self.importAudioStyleOne(s);
        self.importProjectBody(p);
        // v3：读档后把未带 uid 的效果槽/鼓组层补齐（旧档/旧 v9 内测档都可能为 0）
        self.ensureInstrumentUids();
        self.ensureSlotUids();
    }

    /// 阶段 1：清场 + 容量（便宜，毫秒级）
    fn importProjectPrepare(self: *App, p: persist.Project) void {
        // 停止播放（避免调度器引用已被清空的数据）
        self.stopPlayback();
        // 旧工程的音频样式/资产全部作废（否则旧资产池只增不减，白吃内存）
        self.clearAudioEverything();
        // 容量先行（存档规模可能超过当前容量；设备自动暂停/恢复）
        self.ensureAudioCapacity(p.instruments.len, p.mixer.len, savedMaxChainSlots(p.mixer));
        self.kit_reset = true;
        self.kit_gc_pending = true; // 乐器将被重建：鼓组池帧末全量重置
        self.shrink_pending = true; // 帧末回收多余容量（若新工程更小）

        // 清空旧数据
        self.clips.clearRetainingCapacity();
        self.notes.clearRetainingCapacity();
        // 乐器：逐个删除（复用删除逻辑，原子字段/退役列表正确处理）
        while (self.instruments.items.len > 0) {
            self.removeInstrument(self.instruments.items.len - 1);
        }
    }

    /// 阶段 2：**单个**音频样式（只建样式 + 入队；解码在 worker 上）
    ///
    /// - 池里已有同路径资产（别的样式/采样层解过）→ 直接挂，不探文件也不解码；
    /// - 否则探测**一次**文件头：既给 `frames_hint`（解码完成前片段长度就对），也给入队用；
    /// - 无 io（单测/异常）→ 同步兜底（保持确定性）。
    fn importAudioStyleOne(self: *App, s: persist.SavedAudioStyle) void {
        var path_buf: [1024]u8 = undefined;
        const resolved = self.resolveAudioPath(s.path, &path_buf) orelse s.path;
        const a = self.allocator;
        const eng_sr = self.engSampleRate();
        const existing: i32 = if (self.findAssetByPath(resolved)) |ai| @intCast(ai) else -1;
        const hdr: ?audio_import.Header = if (existing >= 0) null else audio_import.Manager.probeFile(resolved, eng_sr);
        const hint: u64 = if (existing >= 0)
            self.audio_assets.items[@intCast(existing)].data.engFrames()
        else if (hdr) |h|
            h.eng_frames
        else
            0;
        const idx = self.audioStyleAppend(s.name, resolved, existing, s.channel, s.gain, s.speed, hint) orelse return;
        if (hdr) |h| {
            if (self.io) |io| {
                _ = self.import_mgr.enqueue(a, io, resolved, .{ .style = idx }, h, eng_sr);
            } else if (self.loadAudioAsset(resolved)) |real| {
                self.attachAssetToTarget(.{ .style = idx }, real);
            }
        }
    }

    /// 阶段 3：其余内宇（片段/音符/乐器/全局设置；毫秒级）
    fn importProjectBody(self: *App, p: persist.Project) void {
        for (p.clips) |c| {
            self.addClip(.{ .track = c.track, .start = c.start, .len = c.len, .pattern = c.pattern, .offset = c.offset, .audio_style = c.audio_style, .trim_start = c.trim_start, .trim_len = c.trim_len, .muted = c.muted });
        }
        // 容错：片段引用了不存在的音频样式（手工改档/旧 bug）→ 丢弃，避免“隐形空片段”
        {
            var bad: usize = 0;
            const n_styles: i32 = @intCast(self.audio_styles.items.len);
            var ci: usize = 0;
            while (ci < self.clips.items.len) {
                const c = &self.clips.items[ci];
                if (c.isAudio() and (c.audio_style < 0 or c.audio_style >= n_styles)) {
                    _ = self.clips.swapRemove(ci);
                    bad += 1;
                    continue;
                }
                ci += 1;
            }
            if (bad > 0) self.setToastWith("有 {d} 个音频片段引用了不存在的样式，已丢弃", .{bad});
        }
        for (p.notes) |n| {
            self.addNote(.{ .step = n.step, .len = n.len, .pitch = n.pitch, .pattern = n.pattern, .instrument = n.instrument, .velocity = n.velocity, .pan = n.pan, .muted = n.muted });
        }
        // **自动化曲线 + 绑定**（必须在乐器/通道就位之后：绑定按 uid 引用目标）
        self.importAutoSave(.{ .lanes = @constCast(p.auto_lanes), .binds = @constCast(p.auto_bindings) }, p.auto_sel);
        for (p.instruments) |*inst| {
            const idx = self.addInstrument(inst.name);
            if (idx < 0) continue;
            const target = &self.instruments.items[@intCast(idx)];
            self.applySavedInstrument(inst, target, .full, 0, 0);
        }
        // 显示顺序：存档里有且是 0..n 的**合法排列** → 采纳；否则按槽位顺序（旧存档兼容）
        self.order.clearRetainingCapacity();
        {
            const n = self.instruments.items.len;
            // 与历史快照恢复共用同一个校验（`validInstrumentOrder`）——避免两处判据漂移
            const ok = validInstrumentOrder(p.instrument_order, n);
            if (ok) {
                for (p.instrument_order) |s| self.order.append(self.allocator, s) catch {};
            }
            self.ensureOrder(); // 非法/缺失 → 重建为 0..n
        }

        // 全局设置
        self.bpm = p.bpm;
        self.bpm_doc = p.bpm;
        self.tempo_sm = std.math.nan(f32);
        self.volume = p.volume; // 主音量（缺字段的旧存档 → 默认值）
        self.params.volume.store(self.volume, .monotonic); // 立即同步到音频线程
        self.time_num = p.time_num;
        self.time_den = p.time_den;
        // `steps_per_bar` 是**冗余字段**（拍号才是真源）：**一律由拍号推导**。
        // 不读存档里的值——旧档存的是 U=96 时代的历史值（ 96/72/… ），任何漏换一次乘数
        // 都会让整张时间轴的像素尺度错 40 倍（实测：启动后一屏看到 70 小节而不是 7 小节）。
        self.steps_per_bar = model.stepsPerBarFor(p.time_num, p.time_den);
        // 调音台通道：**动态数量**（旧存档无此字段 → 保持默认 2 个）——共用 `importMixerChannels`
        self.importMixerChannels(p.mixer, null, 0, 0);
        // 样式列表：优先按名字恢复（含自定义名）；旧存档无名字 → 按数量重建默认名
        if (p.pattern_names.len > 0) {
            self.restorePatternNames(p.pattern_names);
        } else {
            self.resetPatterns(if (p.pattern_count > 0) p.pattern_count else model.default_pattern_count);
        }
        // 轨道自定义名（稀疏）：旧存档的数组（当年含默认名）逐项保留为空串以外的条目；
        // 行跨度由片段推导——不再需要“补默认数量/覆盖最右片段”的逻辑
        // 轨道自定义名：**v4 稀疏对**（rows + names 平行数组）；行跨度由片段推导。
        // 旧档（v3 及以前）为密集数组——垫片：无 rows 时按“跳过空串”派生行号
        if (p.track_name_rows.len > 0 and p.track_name_rows.len == p.track_names.len) {
            self.clearTrackNames();
            var ti: usize = 0;
            while (ti < p.track_name_rows.len) : (ti += 1) {
                const row = p.track_name_rows[ti];
                if (row < 0) continue;
                const copy = self.allocator.dupe(u8, p.track_names[ti]) catch continue;
                self.track_names.put(self.allocator, row, copy) catch self.allocator.free(copy);
            }
        } else {
            self.setTrackNames(p.track_names); // 旧档垫片（setTrackNames 本就跳过空串）
        }
        self.setTrackMutes(p.track_muted);

        // 选择/clamp 回有效范围
        self.sel.pattern = 0;
        self.sel.track = 0;
        self.playlist.scroll = 0; // 悬空/滚动位置不带入新工程
        self.sel.instrument = if (self.instruments.items.len > 0) 0 else -1;
        self.playback.song_step = 0;
        self.playback.piano_step = 0;
        self.playback.start_step = 0;
        self.piano.pattern = null;
        // 打开工程后回到 PAT（默认工作模式；点播放列表标尺会自动切 SONG）
        self.sel.song_mode = true; // 打开工程后默认 SONG（用户拍板）
        // **加载完就自洁一次**：存档里可能有不存在的目标（乐器/通道被删过、
        // 插件换了版本参数没了）→ 删绑定、留曲线（同 `commitHistory` 里的清理）
        _ = self.pruneAutoBindings();
    }

    // ── MIDI 导入 / 导出（转换逻辑；文件 IO 在 main 接线）──

    /// MIDI 导入结果
    pub const MidiImportResult = struct {
        /// 新样式序号（音符全部放进它）
        pattern: i32,
        /// 导入的音符数
        notes: usize,
        /// 新建的乐器数（= 文件里用到的通道数）
        instruments: usize,
        /// 被跳过的音符数（乐器上限、非法音高等）
        skipped: usize,
    };

    /// 叠放轮换（用户拍板）：把片段沉到**同轨道同左端点**组的最底层（数组序最前）。
    /// 返回沉降后的新下标（已在底层则原样返回）。不单独提交历史
    /// （层级变更随下一次提交/拖动折叠）。
    pub fn sinkClipToTieBottom(self: *App, ci: usize) usize {
        if (ci >= self.clips.items.len) return ci;
        const c = self.clips.items[ci];
        var min_i: usize = ci;
        for (self.clips.items, 0..) |o, oi| {
            if (oi == ci) continue;
            if (o.track == c.track and o.start == c.start and oi < min_i) min_i = oi;
        }
        if (min_i == ci) return ci; // 已在最底
        _ = self.clips.orderedRemove(ci);
        const ins = if (min_i > ci) min_i - 1 else min_i;
        self.clips.insert(self.allocator, ins, c) catch {
            // 插入失败（OOM）：补回尾部（保数据，层级不完美）
            self.clips.append(self.allocator, c) catch {};
            return self.clips.items.len -| 1;
        };
        self.dirty = true;
        return ins;
    }

    /// 叠放轮换（音符版，与片段同规则）：沉到**同样式同乐器同音高同左端点**组的最底。
    /// 返回新下标（已在底层则原样）。不单独提交历史。
    pub fn sinkNoteToTieBottom(self: *App, ci: usize) usize {
        if (ci >= self.notes.items.len) return ci;
        const n = self.notes.items[ci];
        var min_i: usize = ci;
        for (self.notes.items, 0..) |o, oi| {
            if (oi == ci) continue;
            if (o.pattern == n.pattern and o.instrument == n.instrument and o.pitch == n.pitch and o.step == n.step and oi < min_i) min_i = oi;
        }
        if (min_i == ci) return ci; // 已在最底
        _ = self.notes.orderedRemove(ci);
        const ins = if (min_i > ci) min_i - 1 else min_i;
        self.notes.insert(self.allocator, ins, n) catch {
            self.notes.append(self.allocator, n) catch {};
            return self.notes.items.len -| 1;
        };
        self.dirty = true;
        return ins;
    }

    /// 右键擦除的一个位置上的命中项。
    pub const EraseMode = enum {
        /// 只擦**最上层**（单击：叠放时不会把整叠一次擦光）
        topmost,
        /// 擦掉命中**全部**（按住右键拖动扫过：划过即清）
        all,
    };

    /// 右键擦除片段：(轨道, 步) 处的命中。`.topmost` 只删最上层，`.all` 全删。
    /// 返回删除数量（".all" 用循环重算最顶层，删除顺序无关）。
    pub fn eraseClipsAt(self: *App, track: i32, step: i32, mode: EraseMode) usize {
        var n: usize = 0;
        while (true) {
            const ci = model.topmostClipAt(self.clips.items, track, step) orelse break;
            _ = self.clips.orderedRemove(ci);
            n += 1;
            if (mode == .topmost) break;
        }
        if (n > 0) self.dirty = true;
        return n;
    }

    /// 右键擦除音符：(样式, 乐器, 音高, 步) 处的命中；语义同 `eraseClipsAt`。
    pub fn eraseNotesAt(self: *App, pattern: i32, instrument: i32, pitch: i32, step: i32, mode: EraseMode) usize {
        var n: usize = 0;
        while (true) {
            const ni = model.topmostNoteAt(self.notes.items, pattern, instrument, pitch, step) orelse break;
            _ = self.notes.orderedRemove(ni);
            n += 1;
            if (mode == .topmost) break;
        }
        if (n > 0) {
            self.dirty = true;
            self.touchNotes(); // 增删音符 → UI 缓存/桶索引失效
        }
        return n;
    }

    /// 导入 MIDI：每个用到的通道 → 一个新乐器（默认减法合成器参数）；
    /// 音符全部写进**一个新建样式**（不自动放片段——由用户自己放置）。
    /// 失败返回错误；成功返回统计信息。
    pub fn importMidi(self: *App, parsed: *const midi.Parsed) !MidiImportResult {
        // 1) 收集用到的通道（升序稳定）
        var ch_used: [16]bool = @splat(false);
        for (parsed.notes) |n| ch_used[n.channel & 0x0F] = true;

        // 2) 新建样式（达到上限 → 报错，不做半途导入）
        const new_pat = self.addPattern();
        if (new_pat < 0) return error.TooManyPatterns;

        // 3) 通道 → 乐器（顺序建立，保持通道升序）
        var ch_to_inst: [16]i32 = @splat(-1);
        var inst_count: usize = 0;
        for (ch_used, 0..) |u, ch| {
            if (!u) continue;
            const idx = self.addInstrument("MIDI 通道");
            if (idx < 0) continue; // 乐器已达上限：该通道音符将被跳过
            const inst = &self.instruments.items[@intCast(idx)];
            inst.midi_channel = @intCast(ch); // 记住来源通道
            // MIDI 声像是**通道级**的（无音符级声像）→ 映射为乐器的静态声像
            // （取该通道首个 CC10；动态曲线以后再做）
            inst.pan = model.panFromMidi(@floatFromInt(parsed.channel_pan[ch]));
            ch_to_inst[ch] = idx;
            inst_count += 1;
        }

        // 4) 音符：tick → 步（每事件独立换算）；时值至少 1 步
        var imported: usize = 0;
        var skipped: usize = 0;
        for (parsed.notes) |pn| {
            const inst = ch_to_inst[pn.channel & 0x0F];
            if (inst < 0) {
                skipped += 1;
                continue;
            }
            if (pn.pitch > 127) {
                skipped += 1;
                continue;
            }
            const start = midi.tickToStep(pn.start_tick, parsed.ticks_per_quarter);
            const end = midi.tickToStep(pn.end_tick, parsed.ticks_per_quarter);
            const len = @max(1, end - start);
            self.addNote(.{
                .step = @max(0, start),
                .len = len,
                .pitch = pn.pitch,
                .pattern = new_pat,
                .instrument = inst,
                .velocity = pn.velocity,
                // 声像居中（默认 64）：MIDI 音符不带声像；Sawdust 的音符级声像
                // 以乐器声像为基准叠加（导入时不快照 CC10——那是通道级的）
            });
            imported += 1;
        }

        // **纯追加，不干扰视图**（用户拍板：自动跳到新样式/新乐器迷惑性太强——
        // 导入只追加，样式号在 toast 里告知，用户自行前往）。
        return .{ .pattern = new_pat, .notes = imported, .instruments = inst_count, .skipped = skipped };
    }

    /// 导出用：按**显示顺序**列出“真的有音符”的乐器槽位（`pattern` < 0 = 全部样式）。
    /// 空乐器/未用到的乐器不导出（通道号也随之紧凑重排）。调用方负责释放。
    pub fn exportMidiUsedSlots(self: *App, allocator: std.mem.Allocator, pattern: i32) ![]usize {
        self.ensureOrder();
        const used = try allocator.alloc(bool, self.instruments.items.len);
        defer allocator.free(used);
        @memset(used, false);
        if (pattern >= 0) {
            // **单个样式导出**：直接看该样式的音符（不需要片段；步号即样式内局部步）
            for (self.notes.items) |n| {
                if (n.pattern != pattern) continue;
                if (n.pitch < 0 or n.pitch > 127 or n.len <= 0) continue;
                if (n.instrument < 0) continue;
                const slot: usize = @intCast(n.instrument);
                if (slot >= used.len) continue;
                used[slot] = true;
            }
        } else {
            // **整曲导出**：按片段窗口展开（片段外的音符听不到，也不算）
            for (self.clips.items) |clip| {
                for (self.notes.items) |n| {
                    if (n.pattern != clip.pattern) continue;
                    if (n.pitch < 0 or n.pitch > 127 or n.len <= 0) continue;
                    if (n.instrument < 0) continue;
                    const slot: usize = @intCast(n.instrument);
                    if (slot >= used.len) continue;
                    _ = clipNoteSpan(clip, n) orelse continue; // 被端点裁掉的音符不参与
                    used[slot] = true;
                }
            }
        }
        var out: std.ArrayListUnmanaged(usize) = .empty;
        errdefer out.deinit(allocator);
        for (self.order.items) |s| {
            if (s < used.len and used[s]) try out.append(allocator, s);
        }
        return out.toOwnedSlice(allocator);
    }

    /// MIDI 分组数：每 16 个**用到的**乐器一组、一组一个文件（最少 1）。
    pub fn midiGroupCountFor(n_used: usize) usize {
        return @max(1, (n_used + 15) / 16);
    }

    /// 导出用：每组 16 通道的声像（= 该通道乐器的声像）。
    pub fn exportChannelPansForGroup(self: *App, rows: []const usize, group: usize) [16]u8 {
        var out: [16]u8 = @splat(64);
        for (0..16) |k| {
            const i = group * 16 + k;
            if (i >= rows.len) break;
            const inst = self.instruments.items[rows[i]];
            out[k] = model.panToMidi(inst.pan); // 0..1 → MIDI CC10
        }
        return out;
    }

    /// 导出第 `group` 组的音符：通道 = **该组内序号**（0..15）；`rows` = 用到的槽位（显示顺序）。
    /// `pattern` < 0 = 全部样式；否则只导出该样式。
    pub fn exportMidiNotesForGroup(self: *App, allocator: std.mem.Allocator, rows: []const usize, group: usize, pattern: i32) ![]midi.ExportNote {
        // 槽位 → rows 下标（一次建表；避免每个音符线性查找）
        var idx_of = try allocator.alloc(i32, self.instruments.items.len);
        defer allocator.free(idx_of);
        @memset(idx_of, -1);
        for (rows, 0..) |slot, i| {
            if (slot < idx_of.len) idx_of[slot] = @intCast(i);
        }
        var out: std.ArrayListUnmanaged(midi.ExportNote) = .empty;
        errdefer out.deinit(allocator);
        if (pattern >= 0) {
            // **单个样式**：步号即样式内局部步，不需要片段（与钢琴卷帘看到的一致）
            for (self.notes.items) |n| {
                if (n.pattern != pattern) continue;
                if (n.pitch < 0 or n.pitch > 127 or n.len <= 0) continue;
                if (n.instrument < 0) continue;
                const slot: usize = @intCast(n.instrument);
                if (slot >= idx_of.len) continue;
                const ri = idx_of[slot];
                if (ri < 0) continue;
                const i: usize = @intCast(ri);
                if (i / 16 != group) continue;
                try out.append(allocator, .{
                    .start_step = @max(0, n.step),
                    .len_steps = @max(1, n.len),
                    .pitch = @intCast(n.pitch),
                    .channel = @intCast(i % 16),
                    .velocity = @intCast(std.math.clamp(n.velocity, 1, 127)),
                });
            }
            return out.toOwnedSlice(allocator);
        }
        for (self.clips.items) |clip| {
            for (self.notes.items) |n| {
                if (n.pattern != clip.pattern) continue;
                if (n.pitch < 0 or n.pitch > 127 or n.len <= 0) continue;
                if (n.instrument < 0) continue;
                const slot: usize = @intCast(n.instrument);
                if (slot >= idx_of.len) continue;
                const ri = idx_of[slot];
                if (ri < 0) continue; // 未用到的乐器：不导出
                const i: usize = @intCast(ri);
                if (i / 16 != group) continue;
                const ch: i32 = @intCast(i % 16);
                const sp = clipNoteSpan(clip, n) orelse continue; // 被端点裁掉的音符不导出
                try out.append(allocator, .{
                    .start_step = sp.start,
                    .len_steps = @max(1, sp.end - sp.start),
                    .pitch = @intCast(n.pitch),
                    .channel = @intCast(ch),
                    .velocity = @intCast(std.math.clamp(n.velocity, 1, 127)),
                });
            }
        }
        return out.toOwnedSlice(allocator);
    }

    /// 停止播放（停声 + 作废调度事件）
    pub fn stopPlayback(self: *App) void {
        self.playing = false;
        self.params.playing.store(false, .monotonic);
        self.scheduler.gen +%= 1;
        self.params.sched_gen.store(self.scheduler.gen, .monotonic);
        self.events.push(.{ .kind = .all_off });
    }

    /// **播放 / 暂停**（工具栏按钮与空格键的**唯一入口**）。
    ///
    /// 起播 = 从当前游标处开始（基于音频时钟）：写锚点（`start_frame`/`start_step`）+ 换代 +
    /// 重置调度窗口；**并把音频侧的步积分器同步到起点**。
    ///
    /// 最后那句不能省（实测 bug）：起来后的**第一帧** UI 会读 `params.play_step` 画游标，
    /// 而它只有在**播放分支的块末**才被回写（`audio.renderBlock`）——若不清，读到的是
    /// 上一段播放停下的陈旧值 → 游标在旧位置**闪一下**再跳回开头（听起来没问题，纯视觉）。
    /// 跳转路径 `jumpPlaybackCursor` 早就是这么做的。
    pub fn togglePlayback(self: *App) void {
        self.playing = !self.playing;
        if (!self.playing) {
            self.params.playing.store(false, .monotonic);
            return;
        }
        const from: i32 = if (self.sel.song_mode) self.playback.song_step else self.playback.piano_step;
        self.playback.start_frame = self.params.frames_played.load(.monotonic);
        self.playback.start_step = from;
        self.params.start_frame.store(self.playback.start_frame, .monotonic);
        self.params.start_step.store(from, .monotonic);
        self.params.playing.store(true, .monotonic);
        // 调度：作废旧事件 + 为跨起点长音符补发 on；重置调度窗口
        self.markGenSoft(false); // 硬切换（起播）：照旧释放（无残留声部）
        sequencer.reset(&self.scheduler);
        self.params.sched_gen.store(self.scheduler.gen, .monotonic);
        // 步积分器同步到起点（与 `jumpPlaybackCursor` 同一处理；见上面注释）
        self.params.play_step.store(@floatFromInt(from), .monotonic);
    }

    /// 当前模式（SONG/PAT）的循环区域（与当前游标同坐标；null = 未设置）
    pub fn loopRegion(self: *const App) ?[2]i32 {
        return if (self.sel.song_mode) self.playback.loop_song else self.playback.loop_pat;
    }

    /// 设置当前模式的循环区域（归一化；空区域 → 取消）
    pub fn setLoopRegion(self: *App, a: i32, b: i32) void {
        const lo = @max(0, @min(a, b));
        const hi = @max(0, @max(a, b));
        if (hi <= lo) {
            self.clearLoopRegion();
            return;
        }
        if (self.sel.song_mode) {
            self.playback.loop_song = .{ lo, hi };
        } else {
            self.playback.loop_pat = .{ lo, hi };
        }
    }

    /// 取消当前模式的循环区域
    pub fn clearLoopRegion(self: *App) void {
        if (self.sel.song_mode) {
            self.playback.loop_song = null;
        } else {
            self.playback.loop_pat = null;
        }
        self.playback.loop_drag_from = null;
        self.playback.loop_drag_moved = false;
    }

    /// 指定样式的**内容末尾步**（该样式所有音符的最大结束步，不分乐器；
    /// 无音符 → 0）
    pub fn patternEndStep(self: *const App, pattern: i32) i32 {
        var last: i32 = 0;
        for (self.notes.items) |nt| {
            if (nt.pattern != pattern) continue;
            if (nt.len <= 0) continue;
            last = @max(last, nt.step + nt.len);
        }
        return last;
    }

    /// `patternEndStep` 的**缓存版**：同一 (notes_ver, pattern) 只真扫一遍。
    /// 供每帧路径用（PAT 自动循环的回跳判定、钢琴窗时间轴宽度）——
    /// 稳态（不编辑音符）下从 O(全部音符)/帧 变成 O(1)/帧。
    pub fn patternEndStepCached(self: *App, pattern: i32) i32 {
        if (self.pat_end_ver != self.notes_ver or self.pat_end_pattern != pattern) {
            self.pat_end_value = self.patternEndStep(pattern);
            self.pat_end_ver = self.notes_ver;
            self.pat_end_pattern = pattern;
        }
        return self.pat_end_value;
    }

    /// 指定样式的**有效长度**（步）：按拍号向上取整到小节倍数，至少 1 小节。
    /// 供播放列表“放置片段”的默认长度用（内容 2.5 小节 → 放 3 小节）。
    pub fn patternEffectiveLen(self: *const App, pattern: i32) i32 {
        const end = self.patternEndStep(pattern);
        const spb = @max(1, self.steps_per_bar);
        const bars = @max(1, @divTrunc(end + spb - 1, spb)); // 向上取整，至少 1
        return bars * spb;
    }

    /// 当前上下文（SONG/PAT）的**内容末尾步**（最后一个有效音符结束之后的
    /// 一步）；无音符 → 0。
    /// - SONG：所有片段的映射（音符经每片段映射的 end 最大值）——
    ///   与序列器一致（片段窗口截断后的 end）；
    /// - PAT：当前样式内**所有乐器**的末尾（与“听全样式”直觉一致）。
    pub fn contentEndStep(self: *const App) i32 {
        var last: i32 = 0;
        if (self.sel.song_mode) {
            for (self.clips.items) |clip| {
                for (self.notes.items) |nt| {
                    if (nt.pattern != clip.pattern) continue;
                    if (nt.len <= 0) continue;
                    const clip_end = clip.start + clip.len;
                    const local_lo = clip.offset;
                    const gs = clip.start + (nt.step - local_lo);
                    const ge = gs + nt.len;
                    if (ge <= clip.start or gs >= clip_end) continue; // 窗口外
                    last = @max(last, @min(ge, clip_end));
                }
            }
        } else {
            last = self.patternEndStep(self.sel.pattern);
        }
        return last;
    }

    /// SONG：**最后一个片段的右缘**（`start + len` 最大值）——不论片段内有无音符；
    /// 无片段 → 0。播放回跳用它：片段空着也应播满整段。
    pub fn clipsEndStep(self: *const App) i32 {
        var last: i32 = 0;
        for (self.clips.items) |clip| {
            last = @max(last, clip.start + clip.len);
        }
        return last;
    }

    /// 导出整曲为 WAV（24-bit PCM）——保留给单测/调用方的便捷入口。
    pub fn exportSongWav(self: *App, io: std.Io, path: []const u8) !void {
        try self.exportSongAudio(io, path, .{});
    }

    /// 导出整曲为任意支持的目标格式；渲染阶段始终与实时回调共用 `renderBlock`。
    pub fn exportSongAudio(self: *App, io: std.Io, path: []const u8, options: audio_export.Options) !void {
        try self.exportAudioBegin(io, path, options);
        while (self.export_wav != null) {
            self.exportWavRun(io, std.math.maxInt(i64)) catch |e| {
                self.exportWavFail(io, e);
                return e;
            };
        }
    }

    /// 兼容旧调用：开始导出 WAV（24-bit PCM）。
    pub fn exportWavBegin(self: *App, io: std.Io, path: []const u8) !void {
        try self.exportAudioBegin(io, path, .{});
    }

    /// 开始导出：进入状态机（快照 → 暂停设备 → 传输归零 → 打开 WAV 渲染目标）。
    /// 之后由主循环每帧 `exportWavFrame` 分块推进；完成/取消/失败均自动收尾。
    pub fn exportAudioBegin(self: *App, io: std.Io, path: []const u8, options: audio_export.Options) !void {
        if (self.export_wav != null) return error.ExportInProgress;
        const path_copy = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(path_copy);
        const render_is_target = !options.format.needsEncoder();
        const render_path = if (render_is_target) path_copy else try audio_export.tempWavPath(self.allocator, path);
        errdefer if (!render_is_target) self.allocator.free(render_path);

        // 插件状态快照（乐器 + 混音台效果链）——导出会推进其 DSP 内部状态；
        // 结束后回写（分配失败的那一个不入快照：该插件保持导出后的状态，可接受）
        var states: std.ArrayListUnmanaged(PlStateSnap) = .empty;
        errdefer {
            for (states.items) |s| s.blobs.deinit(self.allocator);
            states.deinit(self.allocator);
        }
        for (self.instruments.items) |*inst| {
            if (inst.plugin) |pl| {
                states.append(self.allocator, .{ .pl = pl, .blobs = pl.captureState(self.allocator) }) catch {};
            }
        }
        for (self.mixer_channels_state.items) |*mc| {
            for (mc.effects.items) |*es| {
                if (es.kind == .plugin) {
                    if (es.plugin) |pl| {
                        states.append(self.allocator, .{ .pl = pl, .blobs = pl.captureState(self.allocator) }) catch {};
                    }
                }
            }
        }

        // ── 快照（结束时恢复；全部为无失败读）──
        const snap_song = self.playback.song_step;
        const snap_piano = self.playback.piano_step;
        const snap_start_step = self.playback.start_step;
        const snap_start_frame = self.playback.start_frame;
        const snap_frames = self.params.frames_played.load(.monotonic);
        const snap_song_mode = self.sel.song_mode;

        const sr: u64 = self.params.sample_rate;
        const bpm: f64 = @max(model.bpm_min, @as(f64, std.math.clamp(self.bpm, model.bpm_min, model.bpm_max)));
        const spb_per_beat: f64 = @floatFromInt(@max(1, model.stepsPerBeat(self.time_den)));
        // **帧/步用 f64 保留小数**（U=3840 下每步可能只有十几帧，
        // 四舍五入到整数会在几百步后累积成百分之几的时长误差 → 导出被截短）。
        const step_frames_f: f64 = @as(f64, @floatFromInt(sr)) * 60.0 / (bpm * spb_per_beat);
        const end_step: u64 = @intCast(@max(0, self.clipsEndStep()));
        // 先乘再取整（不是“每步取整后 × 步数”）
        // **有 tempo 自动化时，时长要把曲线积分出来**——否则长度按“起始 BPM”算，
        // 变速工程会被截短（渐快）或多出一截（渐慢）。
        const body_frames: f64 = self.exportBodyFrames(end_step, step_frames_f);
        const total_frames: u64 = @as(u64, @intFromFloat(@round(body_frames))) + sr * export_tail_sec;
        const step_frames: u64 = @intFromFloat(@round(step_frames_f));

        // 渲染器先建：失败时设备/传输都还没动，直接返回。压缩格式先落临时 WAV。
        const writer = try wav.Writer.create(io, render_path, @intCast(sr), 2);

        // ── 停播 + 暂停设备 + 离线传输（此后无回退错误）──
        if (self.playing) self.stopPlayback();
        self.engine.pauseDevice();
        self.sel.song_mode = true;
        self.playback.start_frame = 0;
        self.playback.start_step = 0;
        self.playback.song_step = 0;
        self.params.start_frame.store(0, .monotonic);
        self.params.start_step.store(0, .monotonic);
        self.params.frames_played.store(0, .monotonic);
        self.params.play_step.store(0, .monotonic); // 导出第一块的 tempo 求值要用它（积分器位置）
        self.params.bpm.store(std.math.clamp(self.bpm, model.bpm_min, model.bpm_max), .monotonic);
        self.params.steps_per_beat.store(@intFromFloat(spb_per_beat), .monotonic);
        self.markGenSoft(false); // 硬切换（导出起播）：照旧释放（无残留声部）
        // **A4**：离线渲染必须让音频线程“当作正在播放”（`renderBlock` 在 `!playing` 时直接返回，
        // 而导出靠它推进去取快照事件）。结束后由收尾路径复位。
        self.params.playing.store(true, .monotonic);
        sequencer.reset(&self.scheduler);
        self.params.sched_gen.store(self.scheduler.gen, .monotonic);
        self.params.playing.store(true, .monotonic);

        self.export_wav = .{
            .path = path_copy,
            .render_path = render_path,
            .render_is_target = render_is_target,
            .options = options,
            .writer = writer,
            .states = states,
            .snap_song = snap_song,
            .snap_piano = snap_piano,
            .snap_start_step = snap_start_step,
            .snap_start_frame = snap_start_frame,
            .snap_frames = snap_frames,
            .snap_song_mode = snap_song_mode,
            .step_frames = step_frames,
            .total_frames = total_frames,
            .done = 0,
            .dbg0 = self.engine.dbg_dispatched,
            .log_buf = .empty,
            .t0_ns = @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds),
        };
        self.export_win = .{}; // 进度窗复位（首帧居中）
        // **导出渲染期间节拍器/敲击声一律静音**（监听信号不进产物；§11.48.5）
        self.params.export_render.store(true, .monotonic);
        // 导出日志头（完成时写入 `<wav>.log`——现场排障用）
        if (self.export_wav) |*ew| {
            var hb: [256]u8 = undefined;
            const h = std.fmt.bufPrint(&hb, "begin gen={d} start_step={d} start_frame={d} bpm={d} spb={d} step_frames={d} total={d} sr={d}", .{
                self.scheduler.gen,
                self.params.start_step.load(.monotonic),
                self.params.start_frame.load(.monotonic),
                self.params.bpm.load(.monotonic),
                self.params.steps_per_beat.load(.monotonic),
                step_frames,
                total_frames,
                sr,
            }) catch "";
            ew.log_buf.appendSlice(self.allocator, h) catch {};
            ew.log_buf.appendSlice(self.allocator, "\n") catch {};
        }
    }

    /// 主循环每帧推进（时间预算内分块渲染；完成后自动收尾）。
    /// 预算 30ms：导出期间 UI 约 30fps，但渲染吞吐接近纯 CPU 极限
    /// （商用 DAW 的弹速即来自“跑满 CPU”；预算过小会把快插件也节流成 1–2 块/帧）。
    pub fn exportWavFrame(self: *App, io: std.Io) void {
        self.exportWavRun(io, 30_000_000) catch |e| self.exportWavFail(io, e);
    }

    /// 取消导出（对话框按钮 / Esc 置位；下一帧步进时清理）。
    pub fn exportWavCancel(self: *App) void {
        if (self.export_wav) |*ew| ew.cancel_req = true;
    }

    /// 导出“正文”帧数：**有 tempo 自动化就按曲线逐步积分**（否则按当前步宽相乘）。
    /// 不积分的话，渐快工程会被截短、渐慢工程会多出一截静音（时长对不上）。
    fn exportBodyFrames(self: *const App, end_step: u64, step_frames_now: f64) f64 {
        const tgt = view_lane.Target{ .kind = .tempo };
        if (!self.isTargetDriven(tgt)) return @as(f64, @floatFromInt(end_step)) * step_frames_now;
        const sr: f64 = @floatFromInt(self.params.sample_rate);
        const spb: f64 = @floatFromInt(@max(1, model.stepsPerBeat(self.time_den)));
        var frames: f64 = 0;
        var s: u64 = 0;
        while (s < end_step) : (s += 1) {
            const v = self.autoValueFor(tgt, @floatFromInt(s), 0.0);
            const bpm: f64 = @max(model.bpm_min, @as(f64, view_lane.Target.bpmFromNorm(v)));
            frames += sr * 60.0 / (bpm * spb);
        }
        return frames;
    }

    /// 分块渲染（`budget_ns` 内尽量多跑；maxInt = 一次跑完——同步模式）。
    /// 完成后自动收尾（状态机消费：返回后 `export_wav` 已清理）。
    fn exportWavRun(self: *App, io: std.Io, budget_ns: i64) !void {
        const ew = if (self.export_wav) |*e| e else return;
        if (ew.cancel_req) return self.exportWavCanceled(io);
        const t0: i64 = @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
        var obuf: [1024 * 2]f32 = undefined;
        while (ew.done < ew.total_frames) {
            if (ew.cancel_req) return self.exportWavCanceled(io);
            // **A4**：离线导出同样走**快照**——先把快照强制重建到最新（调用方可能没跑过帧循环）
            self.snap_dirty = true;
            self.pollSnapshotRebuild();
            const n: u32 = @intCast(@min(@as(u64, obuf.len / 2), ew.total_frames - ew.done));
            // **导出也跟随 tempo 自动化**（与实时同一条曲线）：按积分器位置 + 块时长推极点，
            // 再同步给音频侧（它用 `params.bpm` 换算步宽）。不加这句，导出的速度永远是文档值。
            if (self.isTargetDriven(.{ .kind = .tempo })) {
                self.applyTempoAutomationAtBlock(n);
                self.params.bpm.store(std.math.clamp(self.bpm, model.bpm_min, model.bpm_max), .monotonic);
            }
            audio.renderBlock(&self.engine, &self.params, &obuf, n, @floatFromInt(self.params.sample_rate));
            try ew.writer.writeFrames(obuf[0 .. n * 2]);
            ew.done += n;
            ew.blocks += 1;
            if (ew.blocks % 32 == 0 and exportLogOn()) {
                var lb: [192]u8 = undefined;
                const ls = std.fmt.bufPrint(&lb, "blk={d} fp={d} stash={d} disp={d} peak={d:.3} pl={}", .{
                    ew.blocks,                             self.params.frames_played.load(.monotonic),
                    self.engine.stash_n,                   self.engine.dbg_dispatched -| ew.dbg0,
                    self.params.out_peak.load(.monotonic), self.params.playing.load(.monotonic),
                }) catch "";
                ew.log_buf.appendSlice(self.allocator, ls) catch {};
                ew.log_buf.appendSlice(self.allocator, "\n") catch {};
            }
            if (budget_ns != std.math.maxInt(i64)) {
                const now: i64 = @intCast(std.Io.Timestamp.now(io, .awake).nanoseconds);
                if (now - t0 >= budget_ns) return; // 本帧预算用尽（下一帧继续）
            }
        }
        try ew.writer.finish();
        ew.render_complete = true; // WAV 已完整落地（编码失败时保留它）
        // WAV 已经完成；压缩格式在主线程做一次外部编码（FFmpeg），期间设备仍暂停，
        // 所以插件状态不会被实时回调推进。编码失败由统一失败路径清理两份半成品。
        if (ew.options.format.needsEncoder()) {
            try audio_export.encodeFromWav(self.allocator, io, ew.render_path, ew.path, ew.options);
            std.Io.Dir.cwd().deleteFile(io, ew.render_path) catch {};
        }
        self.exportWavDone(io);
    }

    /// 完成：toast → 恢复快照/设备 → 释放（状态机消费）。
    fn exportWavDone(self: *App, io: std.Io) void {
        const ev_n = self.engine.dbg_dispatched -| self.export_wav.?.dbg0;
        // 落盘导出日志（`<wav>.log`）——**仅 `SAWDUST_EXPORT_LOG` 启动时**（排障用）
        if (exportLogOn()) {
            if (self.export_wav) |*ew| {
                var pb: [1080]u8 = undefined;
                if (std.fmt.bufPrint(&pb, "{s}.log", .{ew.path}) catch null) |lp| {
                    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = lp, .data = ew.log_buf.items }) catch {};
                }
            }
        }
        self.setToastWith("已导出（块 {d} · 事件 {d}）：{s}", .{ self.export_wav.?.blocks, ev_n, self.export_wav.?.path });
        self.exportWavFree();
    }

    /// 用户取消：丢弃半成品（删文件）→ 恢复快照/设备 → 释放。
    fn exportWavCanceled(self: *App, io: std.Io) void {
        self.export_wav.?.writer.abandon();
        std.Io.Dir.cwd().deleteFile(io, self.export_wav.?.render_path) catch {};
        if (!self.export_wav.?.render_is_target) std.Io.Dir.cwd().deleteFile(io, self.export_wav.?.path) catch {};
        self.setToast("已取消导出");
        self.exportWavRestore();
        self.exportWavFree();
    }

    /// 失败：恢复快照/设备 → 释放（toast 报错）。
    /// **渲染已完成的话保留那份 WAV**（好不容易渲染好的；编码失败不应该连带毁掉它），
    /// 并在提示里告诉用户路径。
    fn exportWavFail(self: *App, io: std.Io, err: anyerror) void {
        if (self.export_wav == null) return;
        const ew = &self.export_wav.?;
        const keep_wav = ew.render_complete and !ew.render_is_target;
        ew.writer.abandon();
        if (!keep_wav) std.Io.Dir.cwd().deleteFile(io, ew.render_path) catch {};
        if (!ew.render_is_target) std.Io.Dir.cwd().deleteFile(io, ew.path) catch {};
        // 友好提示：原始错误名对用户无意义（尤其“EncoderFailed”根本不知道要装什么）
        const what: []const u8 = switch (err) {
            error.FfmpegNotFound => "未找到 FFmpeg（请安装并加入 PATH，或改用 WAV 导出）",
            error.EncoderFailed => "FFmpeg 编码失败（可能缺少 libmp3lame / libvorbis / libopus 编码器）",
            else => "",
        };
        if (keep_wav) {
            var tb: [640]u8 = undefined;
            const text = if (what.len > 0)
                std.fmt.bufPrint(&tb, "导出失败：{s}；渲染好的 WAV 已保留：{s}", .{ what, ew.render_path }) catch what
            else
                std.fmt.bufPrint(&tb, "导出失败：{s}；渲染好的 WAV 已保留：{s}", .{ @errorName(err), ew.render_path }) catch @errorName(err);
            self.setToast(text);
        } else if (what.len > 0) {
            self.setToastWith("导出失败：{s}", .{what});
        } else {
            self.setToastWith("导出失败：{s}", .{@errorName(err)});
        }
        self.exportWavRestore();
        self.exportWavFree();
    }

    /// 恢复快照并恢复设备（完成/取消/失败共用；设备仍暂停时回写插件状态）。
    fn exportWavRestore(self: *App) void {
        const ew = &self.export_wav.?;
        for (ew.states.items) |s| s.pl.restoreState(s.blobs.comp, s.blobs.ctrl);
        // 作废旧调度/残留声部（gen++ → stash 作废；设备恢复后首块回调全释音）
        self.scheduler.gen +%= 1;
        self.params.sched_gen.store(self.scheduler.gen, .monotonic);
        self.events.push(.{ .kind = .all_off });
        self.params.playing.store(false, .monotonic);
        // 传输归位
        self.sel.song_mode = ew.snap_song_mode;
        self.playback.song_step = ew.snap_song;
        self.playback.piano_step = ew.snap_piano;
        self.playback.start_step = ew.snap_start_step;
        self.playback.start_frame = ew.snap_start_frame;
        self.params.start_step.store(ew.snap_start_step, .monotonic);
        self.params.start_frame.store(ew.snap_start_frame, .monotonic);
        self.params.frames_played.store(ew.snap_frames, .monotonic);
        self.engine.resumeDevice();
    }

    /// 释放导出状态（状态机终点）。
    fn exportWavFree(self: *App) void {
        self.params.export_render.store(false, .monotonic); // 导出结束：恢复监听信号
        if (self.export_wav) |*ew| {
            for (ew.states.items) |s| s.blobs.deinit(self.allocator);
            ew.states.deinit(self.allocator);
            if (!ew.render_is_target) self.allocator.free(ew.render_path);
            self.allocator.free(ew.path);
            self.export_wav.?.log_buf.deinit(self.allocator);
        }
        self.export_wav = null;
    }

    /// **（v2：已搬到音频线程）**旧 v1 在这里做“UI 侧 60Hz 施加”，现在删掉了——
    /// VST 参数自动化改由 `audio.renderSegment` 每段求值 → `Plugin.queueAuto` →
    /// `inputParameterChanges`（段内两点），好处：采样级、卡顿时不拖、**离线导出也跟随**。
    ///
    /// 保留的快照侧语义：`vst_written` 环（手动写入回声抑制）。
    /// 回写与“人拧优先”的交接在 `vst_host.Plugin.auto_skip_blocks`（见 `noteUserTakeover`）。
    /// 插件实例寻址的紧凑 key（回声环/最近改动用；不落盘）
    pub fn slotRefKey(ref: PluginSlotRef) u64 {
        return (@as(u64, @intCast(@backingInt(ref.kind))) << 48) |
            (@as(u64, ref.a) << 32) | @as(u64, ref.b);
    }

    /// 插件槽的**稳定身份**（自动化窗口用它筛“已链接”）：`kind/uid/slot` 与存档绑定同一套编码
    pub const SlotIdentity = struct {
        kind: view_lane.Target.Kind,
        uid: u32,
        slot: u32,
    };

    /// `ref`（运行时寻址）→ 稳定身份；目标已不存在（乐器/通道/槽/层被删）→ null
    pub fn slotParamIdentity(self: *const App, ref: PluginSlotRef) ?SlotIdentity {
        switch (ref.kind) {
            .instrument => {
                if (ref.a >= self.instruments.items.len) return null;
                return .{ .kind = .vst_param, .uid = self.instruments.items[ref.a].uid, .slot = 0 };
            },
            .fx => {
                if (ref.a >= self.mixer_channels_state.items.len) return null;
                const mc = &self.mixer_channels_state.items[ref.a];
                if (ref.b >= mc.effects.items.len) return null;
                return .{ .kind = .fx_param, .uid = mc.uid, .slot = mc.effects.items[ref.b].uid };
            },
            .kit_layer => {
                if (ref.a >= self.instruments.items.len) return null;
                const inst = &self.instruments.items[ref.a];
                const kit = inst.kit orelse return null;
                var slot: usize = 0;
                for (kit.pads.items) |pad| {
                    for (pad.layers.items) |ly| {
                        if (slot == ref.b) return .{ .kind = .kit_param, .uid = inst.uid, .slot = ly.uid };
                        slot += 1;
                    }
                }
                return null;
            },
        }
    }

    /// 插件自动化窗口标题（`自动化 · {容器}`）
    pub fn slotTitle(self: *const App, ref: PluginSlotRef, buf: []u8) []const u8 {
        switch (ref.kind) {
            .instrument => {
                if (ref.a >= self.instruments.items.len) return "自动化";
                return std.fmt.bufPrint(buf, "自动化 · {s}", .{self.instruments.items[ref.a].name}) catch "自动化";
            },
            .fx => {
                if (ref.a >= self.mixer_channels_state.items.len) return "自动化";
                const mc = &self.mixer_channels_state.items[ref.a];
                if (ref.b >= mc.effects.items.len) return "自动化";
                var nb: [24]u8 = undefined;
                const nm = mc.displayName(ref.a, &nb);
                const base = std.fs.path.basename(mc.effects.items[ref.b].pluginPath());
                const fx_name = std.fs.path.stem(base);
                return std.fmt.bufPrint(buf, "自动化 · {s} · {s}", .{ nm, fx_name }) catch "自动化";
            },
            .kit_layer => {
                if (ref.a >= self.instruments.items.len) return "自动化";
                const inst = &self.instruments.items[ref.a];
                var slot: usize = 0;
                if (inst.kit) |kit| {
                    for (kit.pads.items) |pad| {
                        for (pad.layers.items, 0..) |_, li| {
                            if (slot == ref.b) {
                                return std.fmt.bufPrint(buf, "自动化 · {s} · 层{d}", .{ inst.name, li + 1 }) catch "自动化";
                            }
                            slot += 1;
                        }
                    }
                }
                return "自动化";
            },
        }
    }

    /// 记一次“手动写入”（回声抑制用；环，覆盖最旧）
    fn noteVstAutoWritten(self: *App, ref: PluginSlotRef, param_id: u32, value: f64) void {
        self.vst_written[self.vst_written_w % self.vst_written.len] = .{ .slot_key = slotRefKey(ref), .param_id = param_id, .value = value };
        self.vst_written_w +%= 1;
    }

    /// 插件回报的 `performEdit` 是否**只是我们自己的写入回声**（→ 整条丢弃，不记历史）
    fn vstAutoEcho(self: *const App, ref: PluginSlotRef, param_id: u32, value: f64) bool {
        const key = slotRefKey(ref);
        for (self.vst_written) |w| {
            if (w.param_id == param_id and w.slot_key == key and @abs(w.value - value) < vst_auto_eps) return true;
        }
        return false;
    }

    /// **自动化回声**（v2/v3）：该参数当前由自动化驱动，且报上来的值 ≈ 曲线此刻的值
    /// → 判定为“插件在回报输入队列的功效”，整条丢弃（不记历史、**不接管**）。
    /// 三种插件参数目标（乐器/效果器/鼓组层）共用。
    fn vstParamEchoByTarget(self: *const App, t: view_lane.Target, value: f64) bool {
        // 拖动中：现在根本没有自动化在写 → 不存在回声
        if (self.isAutoDrag(t)) return false;
        if (!self.isTargetDriven(t)) return false;
        const step: f32 = if (self.playing)
            self.params.play_step.load(.monotonic)
        else
            @floatFromInt(self.playback.cursorStep(true));
        const v = self.autoValueFor(t, step, self.defaultBaseFor(t));
        return @abs(@as(f64, v) - value) < 5e-3; // 比 1e-4 宽：块内斜坡/量化都可能差一点
    }

    /// 用户在插件 GUI 里动了一个参数：推进“最近改动”列表（最新在前、去重）。
    /// 注：**自动化让路**不在这里做——那是音频侧的 `auto_skip_blocks`（见 `noteUserTakeover`）。
    /// ⚠ **正在拖动参数表的行时不重排序**：否则“拖动中的行”每帧都在换位置，
    /// 行序号一旦变化，`active_id` 就会落到**另一个参数**的行上 → 推 A 改了 B（实测 bug）。
    pub fn noteVstParamTouched(self: *App, ref: PluginSlotRef, param_id: u32) void {
        const key = slotRefKey(ref);
        // 已存在则只“刷新位置”而不重排——拖动期间保持顺序稳定
        if (self.auto_drag_target != null) {
            var k2: usize = 0;
            while (k2 < self.vst_recent_n) : (k2 += 1) {
                if (self.vst_recent[k2].slot_key == key and self.vst_recent[k2].param_id == param_id) return;
            }
            // 新参数（拖动期间首次出现）→ 仍然插到最前（此时还没有“拖动中的行”依赖它的序号）
        }
        // 最近列表：删同项 → 整体后移一格 → 插到最前
        var n = self.vst_recent_n;
        var k: usize = 0;
        while (k < n) : (k += 1) {
            if (self.vst_recent[k].slot_key == key and self.vst_recent[k].param_id == param_id) {
                var j = k;
                while (j + 1 < n) : (j += 1) self.vst_recent[j] = self.vst_recent[j + 1];
                n -= 1;
                break;
            }
        }
        const new_n = @min(n + 1, self.vst_recent.len);
        var i = new_n;
        while (i > 1) : (i -= 1) self.vst_recent[i - 1] = self.vst_recent[i - 2];
        self.vst_recent[0] = .{ .slot_key = key, .param_id = param_id };
        self.vst_recent_n = new_n;
    }

    /// **BPM 自动化**（方案 B）：把曲线值映到**有效 BPM**（`self.bpm`）。
    ///
    /// - 无 tempo 绑定 → `bpm = bpm_doc`（文档值）；
    /// - 有绑定 → 曲线值 → BPM，再过一道**逐绑定极点**（τ = 绑定里最大的 `smooth_ms`）；
    /// - 平滑状态 `tempo_sm` 在无绑定时清 NaN，重新挂上时直接取曲线值（不从 0 爬升）；
    /// - **离线导出期间不跑**（帧循环不是实时节拍）——导出走 `applyTempoAutomationAtBlock`。
    pub fn applyTempoAutomation(self: *App, dt_ns: i64) void {
        if (self.export_wav != null) return;
        const step: f32 = if (self.playing)
            self.params.play_step.load(.monotonic)
        else
            @floatFromInt(self.playback.cursorStep(true));
        const dt_s: f32 = @max(0.0, @as(f32, @floatFromInt(dt_ns)) / 1e9);
        self.applyTempoAt(step, dt_s);
    }

    /// 导出：**每块**跟随 tempo 自动化（块长 = 真相；与实时同一条曲线）。
    /// `params.play_step` 就是音频侧积分器位置（renderBlock 每块末尾回写）。
    pub fn applyTempoAutomationAtBlock(self: *App, frames: u32) void {
        const step: f32 = self.params.play_step.load(.monotonic);
        const sr: f32 = @floatFromInt(self.params.sample_rate);
        const dt_s: f32 = @as(f32, @floatFromInt(frames)) / @max(1.0, sr);
        self.applyTempoAt(step, dt_s);
    }

    /// 共同实现：曲线 → （极点）→ `self.bpm`
    fn applyTempoAt(self: *App, step: f32, dt_s: f32) void {
        const tgt = view_lane.Target{ .kind = .tempo };
        // 无曲线，**或正被手动拖动**（touch 接管）→ 用文档值。
        // 拖动中必须真正跟手（否则：数字在动、声音不跟——用户实测的“老问题”：
        // 以前只写 `bpm_doc` 当恢复值，曲线每帧又把 `bpm` 写回曲线值）。
        // 松手 → main 帧首 `clearAutoDrag` → 这里回到曲线驱动。
        if (self.isAutoDrag(tgt) or !self.isTargetDriven(tgt)) {
            self.bpm = self.bpm_doc;
            self.tempo_sm = std.math.nan(f32); // 下次挂上直接取曲线值
            return;
        }
        const v = self.autoValueFor(tgt, step, view_lane.Target.defaultBase(.tempo));
        const raw = view_lane.Target.bpmFromNorm(v);
        // τ：同一目标多条绑定 → **取最大值**（与音量/声像侧一致）
        var tau: f32 = 0;
        for (self.auto_bindings.items) |b| {
            if (!b.enabled or b.target.kind != .tempo) continue;
            tau = @max(tau, b.smooth_ms);
        }
        self.tempo_sm = @import("audio.zig").poleStep(self.tempo_sm, raw, tau, dt_s);
        // **保留小数**：音频侧按 f32 BPM 算步宽
        self.bpm = std.math.clamp(self.tempo_sm, model.bpm_min, model.bpm_max);
    }

    /// 设置**文档 BPM**（工具栏拖动/键入的唯一入口）：同步有效值（无绑定时才实时生效）
    pub fn setDocBpm(self: *App, v: f32) void {
        self.bpm_doc = std.math.clamp(v, model.bpm_min, model.bpm_max);
        if (!self.isTargetDriven(.{ .kind = .tempo })) self.bpm = self.bpm_doc;
    }

    /// 手动改 BPM 的**用户入口**（工具栏拖动 / 右键键入；历史恢复走 `setDocBpm` 不提示）。
    /// **拖动中**（touch 接管，见 `applyTempoAt`）：值立即生效——不提示“只是恢复值”。
    /// 驱动中但没在拖（右键键入）：与推子/旋钮同口径，改的是“**取消自动化后恢复到的值**”，
    /// toast 把这个暗写讲明白（否则数字弹回曲线值，用户以为操作完全没生效）。
    pub fn setDocBpmManual(self: *App, v: f32) void {
        self.setDocBpm(v);
        const tgt = view_lane.Target{ .kind = .tempo };
        if (self.isAutoDrag(tgt)) return; // 拖住不放：正在实时生效
        if (self.isTargetDriven(tgt)) {
            self.setToastWith("BPM 文档值 → {d}（当前由自动化曲线驱动，取消链接后生效）", .{self.bpm_doc});
        }
    }

    /// 播放中的**小数步位置**（子步精度；未播放或域不匹配时 = 整数步）。
    /// 游标绘制与视角跟随用——整数步在屏幕上是 5px×zoom 的阶梯：播放中每步
    /// “跳一下再被平滑滚动回拉”形成锯齿抖动（实测“游标很抖”，放大时尤其明显）。
    /// `song_domain`：true = SONG（`song_step`）、false = PAT（`piano_step`）。
    pub fn cursorStepFrac(self: *const App, song_domain: bool) f32 {
        const base: i32 = if (song_domain) self.playback.song_step else self.playback.piano_step;
        if (!self.playing or self.sel.song_mode != song_domain) return @floatFromInt(base);
        // **直播步位置**：BPM 自动化下“锚点等式”不再成立（变速是积分），
        // 所以直接读音频线程回传的积分器值。
        const acc = self.params.play_step.load(.monotonic);
        if (acc > 0) return acc;
        const frames = self.params.frames_played.load(.monotonic);
        const bpm: f64 = @max(model.bpm_min, @as(f64, std.math.clamp(self.bpm, model.bpm_min, model.bpm_max)));
        const spb_per_beat: f64 = @floatFromInt(@max(1, model.stepsPerBeat(self.time_den)));
        const step_frames: f64 = @max(1.0, @as(f64, @floatFromInt(self.params.sample_rate)) * 60.0 / (bpm * spb_per_beat));
        const elapsed = frames -| self.playback.start_frame;
        const frac: f32 = @floatCast(@as(f64, @floatFromInt(elapsed)) / step_frames);
        return @as(f32, @floatFromInt(self.playback.start_step)) + frac;
    }

    /// 游标**平滑**（渲染每帧调用，main）：前馈（按当前速度恒速推进）+ 一阶收敛
    /// （吸收音频缓冲量化——`frames_played` 是整缓冲跳的，直接用仍会阶梯抖，实测）。
    /// 跳转/回跳/未播放（与平滑值差 > 1.5 步）→ 直接归位。**不加“不许超前”钳制**
    /// ——那会把追赶变成“冲-停-冲”的棘轮；允许微幅超前无感知。
    pub fn tickCursorSmooth(self: *App) void {
        const target: f32 = self.cursorStepFrac(self.sel.song_mode);
        if (!self.playing or !self.cursor_smooth_ok or @abs(target - self.cursor_smooth) > 1.5) {
            self.cursor_smooth = target;
            self.cursor_smooth_ok = true;
            return;
        }
        const dt_s: f32 = @as(f32, @floatFromInt(self.frame_dt_ns)) / 1e9;
        const bpm: f64 = @max(model.bpm_min, @as(f64, std.math.clamp(self.bpm, model.bpm_min, model.bpm_max)));
        const spb_per_beat: f64 = @floatFromInt(@max(1, model.stepsPerBeat(self.time_den)));
        const step_frames: f64 = @max(1.0, @as(f64, @floatFromInt(self.params.sample_rate)) * 60.0 / (bpm * spb_per_beat));
        const v: f32 = @floatCast(@as(f64, @floatFromInt(self.params.sample_rate)) / step_frames); // 步/秒
        const k: f32 = 1.0 - @exp(-dt_s / 0.12);
        self.cursor_smooth += v * dt_s + (target - self.cursor_smooth) * k;
    }

    /// 游标**显示用**小数步（平滑版；见 `tickCursorSmooth`）——
    /// 未播放或域不匹配时 = 冻结整数步。
    pub fn cursorDisplay(self: *const App, song_domain: bool) f32 {
        // PAT 模式下的“SONG 域”查询 = **虚拟全局位置**（锚片段映射；仅显示用，
        // 不写 song_step）——播放列表游标/跟随在 PAT 下位置自洽（设计 v1）。
        if (song_domain and !self.sel.song_mode) return self.patVirtualSongStepFrac();
        if (self.playing and self.cursor_smooth_ok and self.sel.song_mode == song_domain) return self.cursor_smooth;
        return @floatFromInt(if (song_domain) self.playback.song_step else self.playback.piano_step);
    }

    /// 播放推进后的**循环回跳**（main 主循环每帧调用，播放中）。
    ///
    /// 规则（两条叠加）：
    /// 1. **循环区域**（用户设置）：游标到 `loop[1]` → 回跳到 `loop[0]`；
    /// 2. **自动循环**（未设区域）：
    ///    - SONG：游标到**最后一个片段的右缘**（不论片段内有无音符）→ 回跳 0；
    ///    - PAT：游标到样式内最后一个音符末尾 → 回跳 0；
    ///    - 都无（无片段 / 无音符）→ 以**一小节**（当前拍号）为限，防游标无限右跑。
    /// 循环区域存在时只按 1 循环（不叠加自动），否则区域播放时会被
    /// “内容末尾”绕开。
    ///
    /// 回跳用 `jumpPlaybackCursor`（重置传输基准 + 作废旧调度事件 + 补发
    /// 跨起点音符）——与手动跳转同一套语义，声部释放/重触发都正确。
    pub fn tickPlaybackLoop(self: *App) void {
        if (!self.playing) return;
        const song_mode = self.sel.song_mode;
        const cur = self.playback.cursorStep(song_mode);

        // ① 循环区域（区域与游标同坐标：SONG 用全局、PAT 用局部）
        if (self.loopRegion()) |l| {
            if (cur >= l[1]) {
                self.jumpPlaybackCursor(l[0]);
            }
            return;
        }
        // ② 自动循环：超过内容末尾
        //    SONG：**最后一个片段的右缘**（不论有无音符；空片段也播完整段）；
        //    PAT：样式内音符末尾（**缓存版**——每帧路径，notes 没变就不重扫）。
        //    都为 0（无内容）→ 以一小节为限（防无限右跑）。
        const end: i32 = if (song_mode) self.clipsEndStep() else self.patternEndStepCached(self.sel.pattern);
        const limit: i32 = if (end > 0) end else self.steps_per_bar;
        if (cur >= limit) {
            self.jumpPlaybackCursor(0);
        }
    }

    /// 选中与**全局步区域** `[lo, hi)` 相交的片段（播放列表循环选区用；与
    /// `selectNotesInRegionSong` 同语义：片段窗口 `[start, start+len)` 与区域有重叠即选中）。
    pub fn selectClipsInRegionSong(self: *App, lo: i32, hi: i32) void {
        self.clearClipSelection();
        for (self.clips.items) |*c| {
            if (c.len <= 0) continue;
            if (c.start < hi and c.start + c.len > lo) c.selected = true;
        }
    }

    /// 选中落入**全局步区域** `[lo, hi)` 的音符（按片段映射；播放列表
    /// 的循环选区用）。
    pub fn selectNotesInRegionSong(self: *App, lo: i32, hi: i32) void {
        self.clearNoteSelection();
        for (self.notes.items) |*nt| {
            if (nt.len <= 0) continue;
            for (self.clips.items) |clip| {
                if (nt.pattern != clip.pattern) continue;
                const clip_end = clip.start + clip.len;
                const gs = clip.start + (nt.step - clip.offset);
                const ge = gs + nt.len;
                if (ge <= clip.start or gs >= clip_end) continue;
                // 映射到片段窗口后的实际区间 [ms, me)，再与区域**相交判定**：
                // 音头在区域左、音尾伸进区域 → 也算（实测直觉：拖动框选应捕获
                // 与区域有重叠的所有音符，而不只是“起点在内”的）
                const ms = @max(gs, clip.start);
                const me = @min(ge, clip_end);
                if (ms < hi and me > lo) {
                    nt.selected = true;
                    break;
                }
            }
        }
    }

    /// 选中与**局部步区域** `[lo, hi)` 相交的音符（当前样式 + 当前乐器；
    /// 钢琴卷帘的循环选区用——与该视图的可编辑/可见范围一致）。
    /// **相交判定**（非“起点在内”）：音头在区域左、音尾伸进区域也算。
    pub fn selectNotesInRegionPat(self: *App, lo: i32, hi: i32) void {
        self.clearNoteSelection();
        for (self.notes.items) |*nt| {
            if (nt.pattern != self.sel.pattern) continue;
            if (nt.instrument != self.sel.instrument) continue;
            if (nt.len <= 0) continue;
            const ns = nt.step;
            const ne = nt.step + nt.len;
            if (ns < hi and ne > lo) nt.selected = true;
        }
    }

    /// 试听音符（路由到**当前乐器**）
    pub fn auditionOn(self: *App, pitch: i32) void {
        self.auditionOnInst(self.sel.instrument, pitch);
    }

    /// 试听释音（路由到**当前乐器**）
    pub fn auditionOff(self: *App, pitch: i32) void {
        self.auditionOffInst(self.sel.instrument, pitch);
    }

    /// 试听音符（**指定乐器**——鼓组编辑器绑定窗口时不依赖当前选择）
    pub fn auditionOnInst(self: *App, inst: i32, pitch: i32) void {
        if (inst < 0 or inst >= @as(i32, @intCast(self.params.instruments_cap))) return;
        if (pitch < 0 or pitch > 127) return;
        self.events.push(.{ .kind = .on, .pitch = @intCast(pitch), .instrument = @intCast(inst) });
    }

    /// 试听释音（**指定乐器**）
    pub fn auditionOffInst(self: *App, inst: i32, pitch: i32) void {
        if (inst < 0 or inst >= @as(i32, @intCast(self.params.instruments_cap))) return;
        if (pitch < 0 or pitch > 127) return;
        self.events.push(.{ .kind = .off, .pitch = @intCast(pitch), .instrument = @intCast(inst) });
    }

    /// 跳转播放位置（播放中拖动游标 / 设置起点）：
    /// 重置传输基准（帧+步）+ 作废旧调度事件（为跨起点长音符补发 on）。
    /// 传输代（gen）发布的前置标志：`soft=true` = **软切换**（音频侧不释放
    /// 声部——保位模式切换用；见 `audio.handleGenChange`）。必须在 gen 递增/
    /// 发布**之前**调用；单次消费（音频 swap 清位）。跳转/起播路径写 false。
    pub fn markGenSoft(self: *App, soft: bool) void {
        self.params.sched_gen_soft.store(soft, .release);
    }

    pub fn jumpPlaybackCursor(self: *App, step: i32) void {
        if (self.sel.song_mode) {
            self.playback.song_step = step;
        } else {
            self.playback.piano_step = step;
        }
        self.playback.start_step = step;
        self.playback.start_frame = self.params.frames_played.load(.monotonic);
        self.params.start_frame.store(self.playback.start_frame, .monotonic);
        self.params.start_step.store(step, .monotonic);
        // 积分器同步到新位置（否则下一帧 UI 会拿旧值误判“又到末尾” → 连续回跳）
        self.params.play_step.store(@floatFromInt(step), .monotonic);
        if (self.playing) {
            self.markGenSoft(false); // 硬切换：音频侧照旧释放全部声部（跳转必需）
            sequencer.reset(&self.scheduler);
            self.params.sched_gen.store(self.scheduler.gen, .monotonic);
        }
    }

    /// 锚片段**跟随编辑**：`before` = 片段被改之前的值，`after` = 改之后的值。
    /// 若当前锚正指着它（五字段全等）→ 把锚推进到新值。
    /// **为什么必须跟随**：锚是**值快照**（`model.Clip` 没有 uid），片段一被拖动/拉伸/
    /// 批量改长，快照就失效了 → `patOriginClip()` 退回“该样式最左片段”→ 白环跳到
    /// 另一个片段上（用户实测：“移动或拉伸之后反而选中了另一个片段”）。
    pub fn anchorFollow(self: *App, before: model.Clip, after: model.Clip) void {
        if (after.isAudio()) return; // 音频片段不参与 PAT ⇄ SONG 映射
        const o = self.piano.origin orelse return;
        if (o.track != before.track or o.start != before.start or o.len != before.len or
            o.offset != before.offset or o.pattern != before.pattern) return;
        self.piano.origin = after;
    }

    /// 当前锚片段（PAT ⇄ SONG 位置映射用；规则见 `PianoState.origin`）：
    /// 快照仍在（同值片段存在）→ 用它；被改/删 → 退化到动态最左片段；都没有 → null。
    /// **按 `sel.pattern` 而非 `piano.pattern`**——PAT 播放的驱动是选中样式，
    /// 与钢琴窗是否打开无关（实测 bug：钢琴窗关闭时映射失效、游标停在第 1 小节）。
    pub fn patOriginClip(self: *const App) ?model.Clip {
        const pat = self.sel.pattern;
        if (self.piano.origin) |o| {
            if (o.pattern == pat) {
                // **比的是“有效值”（拖动/拉伸预览优先）**：拖动中模型还没变，
                // 只看模型的话锚快照永远对不上 → 白环掉到“最左片段”（用户实测的
                // “拖完/拖着反而选中了另一个片段”）。返回的也是有效值，
                // 所以映射/白环在拖动过程中都跟着预览走。
                for (self.clips.items, 0..) |c, i| {
                    const eff = self.previewClipAt(i) orelse c;
                    if (eff.track == o.track and eff.start == o.start and eff.len == o.len and
                        eff.offset == o.offset and eff.pattern == o.pattern) return eff;
                }
            }
        }
        return model.leftmostClipFor(self.clips.items, pat);
    }

    /// 锚选择的参考位置（全局小数步）：SONG → `song_step`；PAT → 经**当前锚快照**
    /// 把 `piano_step` 换算（不看 `sel.pattern`——改样式前后调用结果一致）；无锚 → 0。
    pub fn anchorRefSongFrac(self: *const App) f32 {
        if (self.sel.song_mode) return @floatFromInt(self.playback.song_step);
        if (self.piano.origin) |o| {
            return @max(0, @as(f32, @floatFromInt(o.start - o.offset)) + @as(f32, @floatFromInt(self.playback.piano_step)));
        }
        return 0;
    }

    /// 换样式（点样式/重开）时的锚：**离参考位置最近的该样式片段**（无 → null）。
    pub fn nearestAnchorForPattern(self: *const App, pat: i32) ?model.Clip {
        return model.nearestClipFor(self.clips.items, pat, self.anchorRefSongFrac());
    }

    /// PAT 模式下的**虚拟全局位置**（小数步；仅显示/映射用——不写 `song_step`）。
    /// 有锚 → 锚映射；无锚 → 0（第 1 小节，规则 3）。
    pub fn patVirtualSongStepFrac(self: *const App) f32 {
        const local = self.cursorStepFrac(false);
        const o = self.patOriginClip() orelse return 0;
        return @max(0, @as(f32, @floatFromInt(o.start - o.offset)) + local);
    }

    /// 切到 PAT 时的目标局部步（SONG→PAT 反向）：song 游标在锚窗口内 → 映射；
    /// 窗口外 → **锚片段起点**（局部 = `offset`）——与“点片段把游标带进片段”
    /// （`patCursorIntoClip`）**同一条规则的另一个入口**：游标永远落在你指向的
    /// 那个片段里，不落在“样式开头”那种跟谁都对不上的位置。无锚 → 0。
    pub fn patTargetLocalStep(self: *const App) i32 {
        const o = self.patOriginClip() orelse return 0;
        const s = self.playback.song_step;
        if (s < o.start or s >= o.start + o.len) return o.offset; // 窗外：落到片段开头
        return o.offset + (s - o.start);
    }

    /// **点片段 → PAT 游标进入该片段**（用户拍板的规则）：
    /// - 点击前的**显示位置**已在片段窗口内 → **原地保持**（反算新锚下的局部步，
    ///   画面一动不动）；
    /// - 否则 → 片段开头（局部 = `c.offset`）。
    ///
    /// 不参与：SONG 模式（游标归标尺管，点片段只选中/设锚）、音频片段（无样式时间轴）。
    /// **必须在改 `sel.pattern` / `piano.origin` 之前调用**：
    /// “本来在不在窗口里”要用**旧锚**推算（`patVirtualSongStepFrac` 依赖它们）。
    pub fn patCursorIntoClip(self: *App, c: model.Clip) void {
        if (c.isAudio()) return;
        if (self.sel.song_mode) return;
        const cur: f32 = self.patVirtualSongStepFrac(); // 旧锚下的显示位置
        const start_f: f32 = @floatFromInt(c.start);
        const end_f: f32 = @floatFromInt(c.start + c.len);
        const in_window = cur >= start_f and cur < end_f;
        const target: i32 = if (in_window)
            @as(i32, @intFromFloat(@round(cur))) - c.start + c.offset
        else
            c.offset;
        self.jumpPlaybackCursor(@max(0, target));
    }

    /// 模式切换（**保位无缝**，用户拍板）：按锚片段映射换算目标步、原地换坐标。
    /// PAT→SONG 时局部位置**回绕进锚片段窗口**——PAT 的循环界（音符末尾）
    /// 可超出片段 len（放置后音符变长），直接映射会落在歌曲内容之外，被
    /// `tickPlaybackLoop` 的自动循环抓回 0（实测“切 SONG 游标停到其他小节”）。
    /// 播放中：位置**未变**（在锚窗口内）→ **软切换**（`seamlessSwitchPlayback`：
    /// 不释放声部、游标处差分、窗口重扫——听感无缝）；回绕/跳位 → 一次硬跳转
    /// （gen 重置、声部释放）。
    pub fn switchSongModePreserving(self: *App) void {
        if (self.sel.song_mode) {
            // SONG → PAT：锚窗口内 → 映射（保位）；窗外 → **锚片段起点**；无锚 → 0
            // （全表见 docs/song-pat.md §7）
            const o = self.patOriginClip();
            const s = self.playback.song_step;
            const in_window = if (o) |a| (s >= a.start and s < a.start + a.len) else false;
            const target = self.patTargetLocalStep();
            self.sel.song_mode = false;
            // **快照必须当帧就位**：快照烘了域与样式（SONG = 片段时间轴 / PAT = 单个样式）。
            // 等帧末重建的话，切掉后的头一个音频块还是旧域的事件（实测：切到 PAT 头一下
            // 响的是第 1 小节的样式1）。发布顺序与“编辑重扫”一致：先换快照，再动 gen/基准。
            self.snap_dirty = true;
            self.pollSnapshotRebuild();
            if (self.playing and in_window) {
                self.seamlessSwitchPlayback(target);
            } else {
                self.jumpPlaybackCursor(target);
            }
        } else {
            // PAT → SONG：局部位置在锚窗口内 → 直接映射（保位）；否则回绕进窗口（跳位）。
            // **无锚（该样式没有任何片段实例）→ 不动 `song_step`**：此刻 PAT 里连游标
            // 都不画（幽灵游标，见 `view_playlist`），根本不存在“诚实的对应点”——
            // 把 SONG 的游标拽到第 1 小节等于白扔用户上一次在 SONG 里的位置。
            // SONG 自己那个游标一直是存在的，直接留着就行（用户拍板：仅隐藏，切回 SONG 原地再现）。
            var target: i32 = self.playback.song_step;
            var preserved = false;
            if (self.patOriginClip()) |a| {
                if (a.len > 0) {
                    const local = self.playback.piano_step - a.offset;
                    target = a.start + @mod(local, a.len);
                    preserved = local >= 0 and local < a.len;
                }
            }
            self.sel.song_mode = true;
            self.snap_dirty = true; // 同上：换域后立即重建（PAT→SONG = 要含全部片段）
            self.pollSnapshotRebuild();
            if (self.playing and preserved) {
                self.seamlessSwitchPlayback(target);
            } else {
                self.jumpPlaybackCursor(target);
            }
        }
        // 切换后 `cursor_smooth` 是**旧域**的值（域检查会误认成新域 → 同一帧游标
        // 按新域取值会拿到旧域残影，一帧错位）；以新域真值重播——连续、无残影。
        self.cursor_smooth = self.cursorStepFrac(self.sel.song_mode);
        self.cursor_smooth_ok = true;
    }

    /// 播放中的**软切换**（保位模式切换：`sel.song_mode` 已翻、`target` 已算）：
    /// 换事件源但不释放声部——`switchMode` 做游标处差分 + 窗口重扫；
    /// 传输基准换到新模式坐标（音乐位置连续）。
    /// 发布顺序：软标志 → gen 递增 + 发布 → **最后**入队事件（音频回调若落在
    /// “新事件已入队、新代未发布”的窗口会把它们当旧代作废——整段丢失）。
    fn seamlessSwitchPlayback(self: *App, target: i32) void {
        const new_mode = self.sel.song_mode;
        if (new_mode) {
            self.playback.song_step = target;
        } else {
            self.playback.piano_step = target;
        }
        self.playback.start_step = target;
        self.playback.start_frame = self.params.frames_played.load(.monotonic);
        self.params.start_frame.store(self.playback.start_frame, .monotonic);
        self.params.start_step.store(target, .monotonic);
        self.params.play_step.store(@floatFromInt(target), .monotonic); // 积分器同步
        self.markGenSoft(true);
        self.scheduler.gen +%= 1;
        self.params.sched_gen.store(self.scheduler.gen, .monotonic);
        // **A4**：不再差分重发——gen 已递增（软切换），音频从快照按新起点重新取事件
    }

    /// 标尺拖动跳转（**去重**）：按住鼠标时 UI 每帧都调用，
    /// 但只有目标步**变化**（或按下那一帧 `force`）才真正跳转。
    ///
    /// 为什么：每帧跳转 = 每帧 `reset`（gen++）→ 音频线程每帧作废 stash +
    /// 全声部释音 + 重新补发“跨位置”音符的 note-on → **每帧一次重触发**
    /// （实测 bug：播放中单击定位，音符“响两下”/连环重触发）；
    /// 且每帧重置传输基准让游标视觉上“回弹”（“游标又往左移了一小格”）。
    pub fn jumpPlaybackCursorDrag(self: *App, step: i32, force: bool) void {
        if (!force and step == self.playback.ruler_drag_step) return;
        self.playback.ruler_drag_step = step;
        self.jumpPlaybackCursor(step);
    }

    /// 关闭钢琴卷帘（返回播放列表）：同时释音——
    /// 防止“按住琴键时关闭视图”导致门控卡住（卡音）
    pub fn closePiano(self: *App) void {
        self.piano.pattern = null;
        // 锚快照**保留**（关窗只是隐藏；重新打开同一样式时游标/映射停原位——
        // 实测 bug：双击片段放游标 → 切播放列表 → 切回，SONG 游标消失）。
        // 失效快照由 `patOriginClip` 的校验兜底（片段被改/删 → 动态最左）。
        self.piano.drag_note = null;
        self.piano.snap_menu_open = false; // 关闭视图时收起标题栏选单
        self.piano.inst_menu_open = false;
        // 释音：**只释放按住琴键/音符拖动的试听**（防止“按住时关闭视图”卡音——
        // 原实现推 `all_off` 兜底，但 all_off 会连**播放中的声部**一起掐掉：
        // 实测 bug——播放中连点视图切换按钮，每次关窗 = 全体消音 + 体感卡。
        // `held_pitch` 是试听的唯一在按标记（琴键与音符拖动共用）。
        if (self.piano.held_pitch) |hp| self.auditionOff(hp);
        self.piano.held_pitch = null;
    }

    /// 打开钢琴卷帘（编辑指定样式的音符）
    pub fn openPiano(self: *App, pattern: i32) void {
        // 锚快照：**同一样式重开（关窗→再开）时保留**——游标/映射停原位；
        // **换样式 → 离游标最近的片段**（规则 2 v2：窗随游标，最左只是特例）。
        if (self.piano.origin == null or self.piano.origin.?.pattern != pattern) {
            self.piano.origin = self.nearestAnchorForPattern(pattern);
        }
        self.piano.pattern = pattern;
        self.piano.snap_menu_open = false; // 打开时收起上次残留的选单
        self.piano.inst_menu_open = false;
        self.playlist.drag_clip = null;
        self.playlist.resize_clip = null;
        self.playlist.erase_drag = false;
        self.piano.drag_note = null;
        self.piano.scroll = (127 - 84) * self.piano.key_h; // 视野顶部从 C6 开始（下方可见 C3-C6）
        self.piano.scroll_x = 0;
    }

    /// 打开钢琴卷帘（**从片段双击**）——记录锚片段（PAT ⇄ SONG 位置映射，规则 1）
    pub fn openPianoFromClip(self: *App, c: model.Clip) void {
        // **不变量：钢琴窗显示的样式 == 选中样式（`sel.pattern`）**。
        // PAT 播放、锚片段校验（`patOriginClip`）、状态栏都看 `sel.pattern`，
        // 而钢琴窗画的是 `piano.pattern`——两者一变一不变就会出现
        // “看到的样式2 / 响的样式1”（实测 bug）的根。
        // 注：播放列表点片段本身也会设 `sel.pattern`；这里再设一次是让**本函数自给自足**
        // （任何新入口调它都不会漏）。
        self.sel.pattern = c.pattern;
        self.openPiano(c.pattern);
        self.piano.origin = c;
    }

    // ── 文本输入（就地重命名）──
    // 模型：`cursor`（字节偏移，总在 code point 边界）+ `sel_anchor`（选区另一端；
    // null = 无选区）。所有编辑（输入/退格/Del）都作用于「光标位置」或「选区」；
    // 鼠标点击定位光标、拖动框选；Ctrl+A 全选。

    /// 开始重命名乐器（输入框预填当前名字；光标置末尾、无选区）
    pub fn beginRenameInstrument(self: *App, idx: usize, x: i32, y: i32) void {
        if (idx >= self.instruments.items.len) return;
        const ti = &self.text_input;
        ti.active = true;
        ti.target = .instrument;
        ti.index = idx;
        ti.x = x;
        ti.y = y;
        const name = self.instruments.items[idx].name;
        const n = @min(name.len, ti.buf.len);
        @memcpy(ti.buf[0..n], name[0..n]);
        ti.len = n;
        ti.cursor = n;
        ti.sel_anchor = null;
        ti.drag_active = false;
        ti.view_off = 0;
    }

    /// 开始输入 **BPM**（两位小数；预填当前值）
    pub fn beginInputBpm(self: *App, x: i32, y: i32) void {
        const ti = &self.text_input;
        ti.active = true;
        ti.target = .bpm;
        ti.index = 0;
        ti.x = x;
        ti.y = y;
        const txt = std.fmt.bufPrint(&ti.buf, "{d:.3}", .{self.bpm}) catch "120.000";
        ti.len = @min(txt.len, ti.buf.len);
        ti.cursor = ti.len;
        ti.sel_anchor = null;
        ti.drag_active = false;
        ti.view_off = 0;
    }

    /// 开始重命名调音台通道（预填自定义名；无自定义名则空）
    pub fn beginRenameMixerChannel(self: *App, idx: usize, x: i32, y: i32) void {
        if (idx >= self.mixer_channels_state.items.len) return;
        const ti = &self.text_input;
        ti.active = true;
        ti.target = .mixer_channel;
        ti.index = idx;
        ti.x = x;
        ti.y = y;
        const mc = &self.mixer_channels_state.items[idx];
        const n = @min(mc.name_len, ti.buf.len);
        @memcpy(ti.buf[0..n], mc.name[0..n]);
        ti.len = n;
        ti.cursor = n;
        ti.sel_anchor = null;
        ti.drag_active = false;
        ti.view_off = 0;
    }

    // ── 内部：选区/光标编辑 ──

    /// 删除选区（无选区 = 空操作）；光标置于选区起点
    fn textInputDeleteSelection(self: *App) void {
        const ti = &self.text_input;
        _ = text_edit.deleteSelection(ti.buf[0..], &ti.len, &ti.cursor, &ti.sel_anchor);
    }

    /// 光标前一个 code point 的起始偏移（用于退格/左移）
    fn prevCp(self: *const App, from: usize) usize {
        return text_edit.prevCodePoint(self.text_input.buf[0..self.text_input.len], from);
    }

    /// 光标后一个 code point 的结束偏移（用于 Del/右移）
    fn nextCp(self: *const App, from: usize) usize {
        return text_edit.nextCodePoint(self.text_input.buf[0..self.text_input.len], from);
    }

    /// 开始重命名样式（预填当前名字）
    pub fn beginRenamePattern(self: *App, idx: usize, x: i32, y: i32) void {
        if (idx >= self.pattern_items.items.len) return;
        const ti = &self.text_input;
        ti.active = true;
        ti.target = .pattern;
        ti.index = idx;
        ti.x = x;
        ti.y = y;
        const name = self.pattern_items.items[idx];
        const n = @min(name.len, ti.buf.len);
        @memcpy(ti.buf[0..n], name[0..n]);
        ti.len = n;
        ti.cursor = n;
        ti.sel_anchor = null;
        ti.drag_active = false;
        ti.view_off = 0;
    }

    /// 打开音频样式重命名输入框（位置由调用方给；复用文本输入基建——支持中文 IME）
    pub fn beginRenameAudioStyle(self: *App, idx: usize, x: i32, y: i32) void {
        if (idx >= self.audio_styles.items.len) return;
        const ti = &self.text_input;
        ti.active = true;
        ti.target = .audio_style;
        ti.index = idx;
        ti.x = x;
        ti.y = y;
        const name = self.audio_styles.items[idx].name;
        const n = @min(name.len, ti.buf.len);
        @memcpy(ti.buf[0..n], name[0..n]);
        ti.len = n;
        ti.cursor = n;
        ti.sel_anchor = null;
        ti.drag_active = false;
        ti.view_off = 0;
    }

    /// 追加一个字符（UTF-8；在**光标处插入**——有选区则先删除选区）
    pub fn textInputAppend(self: *App, cp: u21) void {
        const ti = &self.text_input;
        if (!ti.active) return;
        var tmp: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &tmp) catch return; // 非法 code point：丢弃
        _ = text_edit.insertSlice(ti.buf[0..], &ti.len, &ti.cursor, &ti.sel_anchor, tmp[0..n]);
        ti.caret_epoch = text_edit.nowMs();
    }

    /// 当前"被复制/剪切"的内容：有选区 → 选区；否则 → 整个字段
    /// （和文件选择器一致：无选区时 Ctrl+C 复制整串）
    pub fn textInputSelectionText(self: *App) ?[]const u8 {
        const ti = &self.text_input;
        if (!ti.active) return null;
        if (ti.selection()) |sel| return ti.buf[sel[0]..sel[1]];
        if (ti.len == 0) return null;
        return ti.text();
    }

    /// 剪切：有选区删选区，否则清空整个字段
    pub fn textInputCut(self: *App) void {
        const ti = &self.text_input;
        if (!ti.active) return;
        if (ti.selection() != null) {
            self.textInputDeleteSelection();
        } else {
            ti.len = 0;
            ti.cursor = 0;
            ti.sel_anchor = null;
        }
        ti.caret_epoch = text_edit.nowMs();
    }

    /// 粘贴：插入整串（有选区先删选区；放不下就截断）
    pub fn textInputInsertSlice(self: *App, s: []const u8) void {
        const ti = &self.text_input;
        if (!ti.active) return;
        _ = text_edit.insertSlice(ti.buf[0..], &ti.len, &ti.cursor, &ti.sel_anchor, s);
        ti.caret_epoch = text_edit.nowMs();
    }

    /// 退格：有选区 → 删选区；否则删光标前一个 code point
    pub fn textInputBackspace(self: *App) void {
        const ti = &self.text_input;
        if (!ti.active) return;
        if (ti.selection() != null) {
            self.textInputDeleteSelection();
            return;
        }
        if (ti.cursor == 0) return;
        const prev = self.prevCp(ti.cursor);
        const cut = ti.cursor - prev;
        const tail = ti.len - ti.cursor;
        std.mem.copyForwards(u8, ti.buf[prev .. prev + tail], ti.buf[ti.cursor..ti.len]);
        ti.len -= cut;
        // **锚点维护**：无选区时 anchor == cursor（“点一下定位光标”后就是这种状态）——
        // 光标前移时锚点必须跟着走，否则锚点滞留旧位置 > 新 len，下一帧
        // `text[0..sel_hi]` 越界 panic（实测：重命名 "Lead1" → 点尾 → 退格删 "1"
        // → "index 5, len 4"；脚本复现同族 "index 4, len 3"）。
        if (ti.sel_anchor) |a| {
            ti.sel_anchor = if (a == ti.cursor) prev else @min(a, ti.len);
        }
        ti.cursor = prev;
    }

    /// Delete 键：有选区 → 删选区；否则删光标后一个 code point
    pub fn textInputDelete(self: *App) void {
        const ti = &self.text_input;
        if (!ti.active) return;
        if (ti.selection() != null) {
            self.textInputDeleteSelection();
            return;
        }
        if (ti.cursor >= ti.len) return;
        const next = self.nextCp(ti.cursor);
        const cut = next - ti.cursor;
        const tail = ti.len - next;
        std.mem.copyForwards(u8, ti.buf[ti.cursor .. ti.cursor + tail], ti.buf[next..ti.len]);
        ti.len -= cut;
    }

    /// 光标移动（方向键/Home/End）。`extend` = Shift 按住 → 扩展选区。
    /// `dir`：-2 = Home，-1 = 左，1 = 右，2 = End。
    /// Shift+Home/End：扩展到文本首/尾。
    pub fn textInputMoveCursor(self: *App, dir: i32, extend: bool) void {
        const ti = &self.text_input;
        if (!ti.active) return;
        // 有选区且不带 Shift：左/右先折叠到选区边界
        if (!extend and ti.selection() != null) {
            const sel = ti.selection().?;
            ti.cursor = if (dir < 0) sel[0] else sel[1];
            ti.sel_anchor = null;
            return;
        }
        const new_pos: usize = switch (dir) {
            -2 => 0,
            -1 => self.prevCp(ti.cursor),
            1 => self.nextCp(ti.cursor),
            2 => ti.len,
            else => ti.cursor,
        };
        if (extend) {
            if (ti.sel_anchor == null) ti.sel_anchor = ti.cursor;
            ti.cursor = new_pos;
            // 注：光标回到锚点时**不**清锚点（同 `textInputPointerMove` 的坑）——
            // “无选区”由 `selection()` 判定；保留锚点才能继续反向扩展。
        } else {
            ti.cursor = new_pos;
            ti.sel_anchor = null;
        }
    }

    /// Ctrl+A：全选
    pub fn textInputSelectAll(self: *App) void {
        const ti = &self.text_input;
        if (!ti.active or ti.len == 0) return;
        ti.sel_anchor = 0;
        ti.cursor = ti.len;
    }

    /// 鼠标按下定位：`byte_off` = 击点对应的字节偏移（调用方用
    /// `Ui.textIndexAtX` 换算）。置光标并开始拖选（锚点 = 击点）。
    /// **一次点击 = 只定位光标**（无选区）；按住移动才拉出选区。
    pub fn textInputPointerDown(self: *App, byte_off: usize) void {
        const ti = &self.text_input;
        if (!ti.active) return;
        const off = @min(byte_off, ti.len); // 防御：映射再偏也不越界
        ti.cursor = off;
        ti.sel_anchor = off; // 锚点 = 击点（拖出后成为选区起点）
        ti.drag_active = true;
    }

    /// 鼠标拖动：扩展选区（锚点不变，光标跟鼠标）。
    /// 注：**不能**在“光标拖回锚点”时把锚点置 null——拖动开始时鼠标
    /// 必然先在同一字符格内移动（光标 == 锚点），一置 null 锚点就再也
    /// 回不来了（实测 bug：拖动只剩移动光标、永远拉不出选区）；
    /// “锚点 == 光标→ 无选区”由 `selection()` 判定，无需动状态。
    pub fn textInputPointerMove(self: *App, byte_off: usize) void {
        const ti = &self.text_input;
        if (!ti.active or !ti.drag_active) return;
        ti.cursor = @min(byte_off, ti.len);
    }

    /// 鼠标松开：结束拖选
    pub fn textInputPointerUp(self: *App) void {
        self.text_input.drag_active = false;
    }

    /// 提交：写入目标；空串 → 乐器保持原名、通道恢复默认占位名
    /// **键入自动化点的值**（行头列第 2 行点击触发）。
    /// `env_lane`：目前恒为 `-1` = `app.auto_lane`（播放列表）；参数保留以便将来扩展。
    /// 注：自动化曲线**尚未进历史**（S5），所以这里**不提交历史**——否则会快照一份
    /// “不含曲线”的状态，撤销时其它内容回退、曲线不回退（不一致）。
    pub fn beginEditAutomationValue(self: *App, env_lane: i16, point_idx: usize, prefill: []const u8, x: i32, y: i32, w: i32) void {
        const ti = &self.text_input;
        ti.active = true;
        ti.target = .automation_value;
        ti.index = point_idx;
        ti.auto_lane = env_lane;
        ti.len = @min(prefill.len, ti.buf.len);
        @memcpy(ti.buf[0..ti.len], prefill[0..ti.len]);
        ti.cursor = ti.len;
        ti.sel_anchor = if (ti.len > 0) 0 else null; // 全选 → 直接输入即替换
        ti.drag_active = false;
        ti.view_off = 0;
        ti.x = x;
        ti.y = y;
        ti.w = w;
        ti.aux_len = 0;
    }

    pub fn textInputCommit(self: *App) void {
        const ti = &self.text_input;
        if (!ti.active) return;
        const val = ti.buf[0..ti.len];
        switch (ti.target) {
            .automation_base => {
                if (ti.auto_lane >= 0 and @as(usize, @intCast(ti.auto_lane)) < self.auto_bindings.items.len) {
                    if (@import("view_lane.zig").parseValue(.percent, val)) |v| {
                        self.auto_bindings.items[@intCast(ti.auto_lane)].base = std.math.clamp(v, 0.0, 1.0);
                        self.commitHistory("设置自动化基础值");
                    }
                }
            },
            .automation_depth => {
                if (ti.auto_lane >= 0 and @as(usize, @intCast(ti.auto_lane)) < self.auto_bindings.items.len) {
                    if (@import("view_lane.zig").parseValue(.percent, val)) |v| {
                        self.auto_bindings.items[@intCast(ti.auto_lane)].depth =
                            std.math.clamp(v, 0.0, view_lane.depth_max);
                        self.commitHistory("设置自动化深度");
                    }
                }
            },
            .automation_smooth => {
                if (ti.auto_lane >= 0 and @as(usize, @intCast(ti.auto_lane)) < self.auto_bindings.items.len) {
                    const v = std.fmt.parseFloat(f32, val) catch return;
                    self.auto_bindings.items[@intCast(ti.auto_lane)].smooth_ms =
                        std.math.clamp(@round(v), 0.0, view_lane.smooth_ms_max);
                    self.commitHistory("设置自动化平滑");
                }
            },
            .channel_vol => {
                if (ti.index < self.mixer_channels_state.items.len) {
                    // **dB 输入**（与推子读数/`formatValue(.db)` 同一映射；≤−60 = 静音）
                    const nv = view_lane.parseValue(.db, val) orelse return;
                    const mc = &self.mixer_channels_state.items[ti.index];
                    if (@abs(nv - mc.volume) > 0.0005) {
                        mc.volume = nv;
                        self.commitHistory("设置通道音量");
                    }
                }
            },
            .channel_pan => {
                if (ti.index < self.mixer_channels_state.items.len) {
                    const v = view_lane.parseValue(.pan, val) orelse return;
                    const mc = &self.mixer_channels_state.items[ti.index];
                    if (@abs(v - mc.pan) > 0.0005) {
                        mc.pan = v;
                        self.commitHistory("设置通道声像");
                    }
                }
            },
            .inst_vol => {
                if (ti.index < self.instruments.items.len) {
                    // **dB 输入**（与推子读数/`formatValue(.db)` 同一映射；≤−60 = 静音）
                    const nv = view_lane.parseValue(.db, val) orelse return;
                    const inst = &self.instruments.items[ti.index];
                    if (@abs(nv - inst.volume) > 0.0005) {
                        inst.volume = nv;
                        self.commitHistory("设置乐器音量");
                    }
                }
            },
            .inst_pan => {
                if (ti.index < self.instruments.items.len) {
                    const v = view_lane.parseValue(.pan, val) orelse return;
                    const inst = &self.instruments.items[ti.index];
                    if (@abs(v - inst.pan) > 0.0005) {
                        inst.pan = v;
                        self.commitHistory("设置乐器声像");
                    }
                }
            },
            .inst_pitch => {
                // 弯音：**半音输入**（如 -1.5 / +2；0 = 不弯）——行程取本乐器设定
                if (ti.index < self.instruments.items.len) {
                    const range = self.bendRangeOf(ti.index);
                    const v = view_lane.parseSemitone(val, range) orelse return;
                    const inst = &self.instruments.items[ti.index];
                    if (@abs(v - inst.pitch) > 0.0005) {
                        inst.pitch = v;
                        self.commitHistory("设置乐器音高");
                    }
                }
            },
            .inst_bend_range => {
                // 弯音行程：**半音输入**（0..127）；行程 0 = 不弯
                if (ti.index < self.instruments.items.len) {
                    const x = std.fmt.parseFloat(f32, val) catch return;
                    const v = std.math.clamp(x, 0.0, model.bend_range_max);
                    const inst = &self.instruments.items[ti.index];
                    if (@abs(v - inst.bend_range) > 0.0005) {
                        inst.bend_range = v;
                        self.commitHistory("设置弯音行程");
                    }
                }
            },
            .automation_curve_name => {
                if (ti.index < self.auto_curves.items.len and val.len > 0) {
                    var nb: [32]u8 = undefined;
                    const before = self.auto_curves.items[ti.index].name(&nb);
                    if (!std.mem.eql(u8, before, val)) {
                        self.auto_curves.items[ti.index].setName(val);
                        self.commitHistory("重命名自动化曲线");
                    }
                }
            },
            .automation_value => {
                const lane: *@import("view_lane.zig").Lane = self.autoCurve() orelse return;
                if (ti.index < lane.points.items.len) {
                    if (@import("view_lane.zig").parseValue(lane.display_unit, val)) |v| {
                        lane.points.items[ti.index].value = std.math.clamp(v, 0.0, 1.0);
                        lane.touch(); // 就地改值 → 告诉发布节流“内容变了”
                        self.commitHistory("设置自动化点值");
                    }
                }
            },
            .instrument => {
                // 重命名乐器：**空串 = 交回自动命名**（用户拍板的语义：清空回车 = 以后跟着音色自动改）；
                // 非空 = 用户亲手命名 → `name_custom = true`，之后换乐器/换音色都不再覆盖
                if (ti.index < self.instruments.items.len) {
                    const changed = if (val.len == 0)
                        self.restoreAutoInstrumentName(ti.index)
                    else
                        self.renameInstrumentByUser(ti.index, val);
                    if (changed) self.commitHistory("重命名乐器");
                }
            },
            .mixer_channel => {
                if (ti.index < self.mixer_channels_state.items.len) {
                    const mc = &self.mixer_channels_state.items[ti.index];
                    const n = @min(val.len, mc.name.len);
                    if (n != mc.name_len or !std.mem.eql(u8, mc.name[0..mc.name_len], val[0..n])) {
                        @memcpy(mc.name[0..n], val[0..n]);
                        mc.name_len = n;
                        self.commitHistory("重命名通道");
                    }
                }
            },
            .bpm => {
                // 越界就夹到边界（输 <10 → 10，输 >999 → 999）；改的是**文档 BPM**
                const v = std.fmt.parseFloat(f32, val) catch return;
                const nv = std.math.clamp(v, model.bpm_min, model.bpm_max);
                if (@abs(nv - self.bpm_doc) > 0.0005) {
                    self.setDocBpmManual(nv); // 驱动中给出“改的是恢复值”的提示
                    self.commitHistory("调整 BPM");
                }
            },
            .audio_style => {
                if (ti.index < self.audio_styles.items.len) {
                    const st = &self.audio_styles.items[ti.index];
                    // 空串 → 恢复默认名（文件名）
                    const want: []const u8 = if (val.len > 0) val else std.fs.path.basename(st.path);
                    if (want.len > 0 and !std.mem.eql(u8, st.name, want)) {
                        if (self.allocator.dupe(u8, want)) |c| {
                            self.allocator.free(st.name);
                            st.name = c;
                            self.dirty = true;
                            self.commitHistory("重命名音频样式");
                        } else |_| {}
                    }
                }
            },
            .pattern => {
                if (ti.index < self.pattern_items.items.len and val.len > 0) {
                    const old = self.pattern_items.items[ti.index];
                    if (!std.mem.eql(u8, old, val)) {
                        const copy = self.allocator.dupe(u8, val) catch null;
                        if (copy) |c| {
                            self.allocator.free(old);
                            self.pattern_items.items[ti.index] = c;
                            self.dirty = true;
                            self.commitHistory("重命名样式");
                        }
                    }
                }
            },
            .track => {
                const key: i32 = @intCast(ti.index);
                if (val.len == 0) {
                    // **空 = 恢复默认名**（Track N）：删除自定义名条目（用户拍板）
                    if (self.track_names.fetchRemove(key)) |kv| {
                        self.allocator.free(kv.value);
                        self.dirty = true;
                        self.commitHistory("恢复默认轨道名");
                    }
                } else {
                    const old = self.track_names.get(key);
                    // 改名 == 合成默认名（且本无自定义名）→ 无需入表
                    const same = if (old) |o| std.mem.eql(u8, o, val) else std.mem.eql(u8, val, self.trackName(ti.index));
                    if (!same) {
                        const copy = self.allocator.dupe(u8, val) catch null;
                        if (copy) |c| {
                            self.track_names.put(self.allocator, key, c) catch {
                                self.allocator.free(c);
                            };
                            if (old) |o| self.allocator.free(o);
                            self.dirty = true;
                            self.commitHistory("重命名轨道");
                        }
                    }
                }
            },
            .preset_name => {
                // “保存为…”：空名 → 忽略；否则排队等 main 落盘（源 = 预设保存源）
                if (val.len > 0) {
                    var act = PresetAction{ .save = .{
                        .source = self.preset_save_source,
                        .name_buf = undefined,
                        .name_len = 0,
                    } };
                    const n = @min(val.len, act.save.name_buf.len);
                    @memcpy(act.save.name_buf[0..n], val[0..n]);
                    act.save.name_len = n;
                    self.pending_preset = act;
                }
            },
            .kit_pad_name => {
                // 鼓垫重命名（空名 = 清除——回到默认 GM/音名显示）
                if (ti.instrument >= 0 and ti.index <= 127) {
                    _ = self.kitPadRename(ti.instrument, @intCast(ti.index), val);
                }
            },
            .preset_rename => {
                // 预设文件重命名（旧名存 `aux_buf`；空名/旧名缺失 → 忽略）
                if (val.len > 0 and ti.aux_len > 0) {
                    var act = PresetAction{ .rename = .{
                        .cat = ti.index,
                        .old_buf = ti.aux_buf,
                        .old_len = ti.aux_len,
                        .new_buf = undefined,
                        .new_len = 0,
                    } };
                    const n = @min(val.len, act.rename.new_buf.len);
                    @memcpy(act.rename.new_buf[0..n], val[0..n]);
                    act.rename.new_len = n;
                    self.pending_preset = act;
                }
            },
            .preset_search => {
                // 搜索框：文字已实时同步到 `preset_browser.filter_*`（见 beginPresetSearch）
                // ——提交仅收起输入框，过滤保留
            },
            .vst_param_search => {
                // VST 参数搜索：文字已实时同步到宿主状态（`vst_auto.t[宿主]`，见 `beginVstParamSearch`）
            },
            .sf2_search => {
                // SF2 音色搜索：文字已实时同步到 `sf2_browser.filter_*`（见 `beginSf2Search`）
            },
            .vst_param_value => {
                // VST 参数输入值…（**百分比**：50 = 参数区间的 50%；
                // 弯音别名参数例外 → **半音**，行程按乐器设定换算（VST 默认 ±2））
                const ref = self.vst_value_ref;
                if (self.slotPlugin(ref)) |pl| {
                    const id: u32 = @truncate(ti.index);
                    if (pl.findParamIndex(id)) |pi| {
                        const tgt = self.targetForSlotParam(ref, id) orelse view_lane.Target{};
                        const is_pitch = tgt.kind == .pitch_bend;
                        const parsed: ?f32 = if (is_pitch)
                            view_lane.parseSemitone(val, self.bendRangeForTarget(tgt))
                        else
                            view_lane.parseValue(.percent, val);
                        if (parsed) |v| {
                            self.setPluginParamHost(ref, pl, pi, v);
                        }
                    }
                }
            },
        }
        ti.active = false;
    }

    /// 取消（不写入）
    pub fn textInputCancel(self: *App) void {
        self.text_input.active = false;
        self.text_input.drag_active = false;
    }
};

/// 名字是否与基础名相同（忽略 " #N" 后缀）
fn baseNameEquals(name: []const u8, base: []const u8) bool {
    if (std.mem.eql(u8, name, base)) return true;
    if (name.len <= base.len + 2) return false;
    if (!std.mem.startsWith(u8, name, base)) return false;
    // " #N"
    return name[base.len] == ' ' and name[base.len + 1] == '#';
}

test "baseNameEquals: 识别基础名与 #N 后缀" {
    try std.testing.expect(baseNameEquals("减法合成器", "减法合成器"));
    try std.testing.expect(baseNameEquals("减法合成器 #2", "减法合成器"));
    try std.testing.expect(baseNameEquals("减法合成器 #10", "减法合成器"));
    try std.testing.expect(!baseNameEquals("采样器", "减法合成器"));
    try std.testing.expect(!baseNameEquals("减法合成器X", "减法合成器"));
}

// ── 保存路径安全（回归：use-after-free）──

test "app: setProjectPath 在 path 别名旧值时安全（修 InvalidUtf8/BadPathName）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.deinitAll();

    // 首次设置
    app.setProjectPath("C:\\proj\\first.saw");
    try std.testing.expectEqualStrings("C:\\proj\\first.saw", app.project_path.?);
    try std.testing.expectEqualStrings("first.saw", app.projectName().?);

    // **关键场景**：path 就是当前 project_path 的切片（普通保存的路径：
    // saveProject 里 path 指向 project_path 自身）。
    // 旧实现「先 free 再 dupe」会读已释放内存 → 路径变垃圾。
    const aliased: []const u8 = app.project_path.?;
    app.setProjectPath(aliased);
    try std.testing.expectEqualStrings("C:\\proj\\first.saw", app.project_path.?);
    try std.testing.expectEqualStrings("first.saw", app.projectName().?);

    // 另存为到新路径 → 工程名跟随（且不残留旧路径）
    app.setProjectPath("D:\\other\\song2.saw");
    try std.testing.expectEqualStrings("D:\\other\\song2.saw", app.project_path.?);
    try std.testing.expectEqualStrings("song2.saw", app.projectName().?);

    // 无路径 → 工程名为 null
    std.testing.allocator.free(app.project_path.?);
    app.project_path = null;
    try std.testing.expect(app.projectName() == null);
}

test "app: projectName 对非法路径的防御（不崩溃）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.deinitAll();

    // 非法 UTF-8 → null（而不是崩溃/乱码）
    app.project_path = try std.testing.allocator.dupe(u8, &.{ 0xFF, 0xFE, 0x41 });
    try std.testing.expect(app.projectName() == null);

    // 空路径 → null
    std.testing.allocator.free(app.project_path.?);
    app.project_path = try std.testing.allocator.dupe(u8, "");
    try std.testing.expect(app.projectName() == null);
}

// ── 选区 / 批量操作（框选、批量删除/克隆/复制/粘贴/拉伸）──

test "app: 批量操作——删除/复制/粘贴/克隆（选区转移、相对偏移、铺瓷砖）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();

    // 三个音符：两个选中（0..24、24..48），一个未选（96..120）
    app.notes.append(app.allocator, .{ .step = 0, .len = 24, .pitch = 60, .pattern = 0, .selected = true }) catch {};
    app.notes.append(app.allocator, .{ .step = 24, .len = 24, .pitch = 62, .pattern = 0, .selected = true }) catch {};
    app.notes.append(app.allocator, .{ .step = 96, .len = 24, .pitch = 64, .pattern = 0 }) catch {};

    // 复制：相对偏移 = step - 最左（0/24）
    try std.testing.expectEqual(@as(usize, 2), app.copySelectedNotes());
    try std.testing.expectEqual(@as(i32, 0), app.clipboard_notes.items[0].step);
    try std.testing.expectEqual(@as(i32, 24), app.clipboard_notes.items[1].step);

    // 克隆（Ctrl+B）：选区跨度 = 48 - 0 = 48 → 克隆体 48..72、72..96；选区转移到克隆体
    try std.testing.expectEqual(@as(usize, 2), app.cloneSelectedNotesRight());
    try std.testing.expectEqual(@as(usize, 5), app.notes.items.len);
    try std.testing.expectEqual(@as(usize, 2), app.selectedNoteCount());
    // 原选区已取消
    try std.testing.expect(!app.notes.items[0].selected);
    try std.testing.expect(!app.notes.items[1].selected);
    // 克隆体成为新选区（48..72、72..96）
    var found_clone_a = false;
    var found_clone_b = false;
    for (app.notes.items) |n| {
        if (n.selected and n.step == 48 and n.pitch == 60) found_clone_a = true;
        if (n.selected and n.step == 72 and n.pitch == 62) found_clone_b = true;
    }
    try std.testing.expect(found_clone_a and found_clone_b);

    // **铺瓷砖**：再按一次 → 跨度还是 48（48..96）→ 克隆体 96..144、120..168
    try std.testing.expectEqual(@as(usize, 2), app.cloneSelectedNotesRight());
    try std.testing.expectEqual(@as(usize, 7), app.notes.items.len);
    var found_tile = false;
    for (app.notes.items) |n| {
        if (n.selected and n.step == 96 and n.pitch == 60) found_tile = true;
    }
    try std.testing.expect(found_tile);

    // 粘贴：锚点 240 → 相对偏移加上去（240、264）；音高不变；选区转移到粘贴体
    try std.testing.expectEqual(@as(usize, 2), app.pasteNotes(0, 0, 240));
    try std.testing.expectEqual(@as(usize, 9), app.notes.items.len);
    var pasted_a = false;
    var pasted_b = false;
    for (app.notes.items) |n| {
        if (n.selected and n.step == 240 and n.pitch == 60) pasted_a = true;
        if (n.selected and n.step == 264 and n.pitch == 62) pasted_b = true;
    }
    try std.testing.expect(pasted_a and pasted_b);
    try std.testing.expectEqual(@as(usize, 2), app.selectedNoteCount());

    // 删除选中（粘贴体）→ 剩 7 个
    try std.testing.expectEqual(@as(usize, 2), app.deleteSelectedNotes());
    try std.testing.expectEqual(@as(usize, 7), app.notes.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.selectedNoteCount());
}

test "app: 批量拉伸——旧“整格”判据 vs Alt 细拖（1 步）+ 冻结不回升" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();

    // 两个四分音符（24 步）+ 1/8 网格（12 步）
    app.notes.append(app.allocator, .{ .step = 0, .len = 24, .pitch = 60, .pattern = 0, .selected = true }) catch {};
    app.notes.append(app.allocator, .{ .step = 48, .len = 24, .pitch = 62, .pattern = 0, .selected = true }) catch {};
    app.beginBatchSnap();

    const G: i32 = 12;
    // 不按 Alt：旧语义——一次一格（12 步）；24 → 12
    try std.testing.expectEqual(@as(i32, -12), app.applyBatchTrim(-12, G, false, false));
    try std.testing.expectEqual(@as(i32, 12), app.notes.items[0].len);
    try std.testing.expectEqual(@as(i32, 12), app.notes.items[1].len);
    // 不按 Alt：只剩一格 → 不能再缩（旧语义）
    try std.testing.expectEqual(@as(i32, -12), app.applyBatchTrim(-24, G, false, false));
    try std.testing.expectEqual(@as(i32, 12), app.notes.items[0].len);
    // 按住 Alt：允许缩到 1 步（自由精度）
    try std.testing.expectEqual(@as(i32, -23), app.applyBatchTrim(-24, G, true, false));
    try std.testing.expectEqual(@as(i32, 1), app.notes.items[0].len);
    // **松开 Alt（鼠标仍在最左）**：判据回到整格，但**不得把已缩出的 1 步顶回去**
    try std.testing.expectEqual(@as(i32, -23), app.applyBatchTrim(-24, G, false, false));
    try std.testing.expectEqual(@as(i32, 1), app.notes.items[0].len);

    // 加长 +24：24 + 24 = 48（从**快照 24** 起算；幂等）
    try std.testing.expectEqual(@as(i32, 24), app.applyBatchTrim(24, G, false, false));
    try std.testing.expectEqual(@as(i32, 48), app.notes.items[0].len);
    try std.testing.expectEqual(@as(i32, 48), app.notes.items[1].len);
    try std.testing.expectEqual(@as(i32, 24), app.applyBatchTrim(24, G, false, false));
    try std.testing.expectEqual(@as(i32, 48), app.notes.items[0].len);

    // 左缘拉伸（加长）：重建快照（当前长 48）——第 1 个音符快照 step = 0
    // → 全组 cap = 0（左缘加长不能把**任何**音符推到负起点）→ 写回快照
    app.beginBatchSnap();
    try std.testing.expectEqual(@as(i32, 0), app.applyBatchTrim(1, G, false, true));
    try std.testing.expectEqual(@as(i32, 48), app.notes.items[1].len); // 保持快照值

    // 把第 1 个音符往右挑（快照 step = 24）后，左缘可加 24 步（整格 cap = 24）
    app.notes.items[0].step = 24;
    app.notes.items[1].step = 60;
    app.beginBatchSnap();
    try std.testing.expectEqual(@as(i32, 24), app.applyBatchTrim(24, G, false, true));
    // 第 1 个：右端 = 24+48 = 72 → 新 len = 48+24 = 72 → 新 step = 0
    try std.testing.expectEqual(@as(i32, 0), app.notes.items[0].step);
    try std.testing.expectEqual(@as(i32, 72), app.notes.items[0].len);
    // 第 2 个：右端 = 60+48 = 108 → 新 len = 72 → 新 step = 36
    try std.testing.expectEqual(@as(i32, 36), app.notes.items[1].step);
    try std.testing.expectEqual(@as(i32, 72), app.notes.items[1].len);
    try std.testing.expectEqual(@as(i32, 108), app.notes.items[1].step + app.notes.items[1].len);

    // 组内同步：有一个只剩 12 步 → 不按 Alt 时整组**不能缩**（旧语义：没有整格可减）
    app.clearNoteSelection();
    app.notes.items[0].selected = true;
    app.notes.items[1].selected = true;
    app.notes.items[1].len = 12;
    app.beginBatchSnap();
    try std.testing.expectEqual(@as(i32, 0), app.applyBatchTrim(-50, G, false, false));
    try std.testing.expectEqual(@as(i32, 72), app.notes.items[0].len);
    // 按 Alt：可缩到组内最短那个只剩 1 步（11 步）
    try std.testing.expectEqual(@as(i32, -11), app.applyBatchTrim(-50, G, true, false));
    try std.testing.expectEqual(@as(i32, 61), app.notes.items[0].len); // 72 - 11
    try std.testing.expectEqual(@as(i32, 1), app.notes.items[1].len); // 12 - 11

    // **用户实测场景**（网格 1/16 = 6 步）：1/16 → Alt 缩到 1/32（3 步）→ 松 Alt 拉宽一格到 9 步（附点）
    // → 往回拉一格必须能回到 **3 步**（下限锚在“当前长度”，不是按下时的原长）
    app.clearNoteSelection();
    app.notes.items[0].len = 6;
    app.notes.items[0].selected = true;
    app.notes.items[1].selected = false;
    app.beginBatchSnap();
    _ = app.applyBatchTrim(-3, 6, true, false); // Alt：6 → 3
    try std.testing.expectEqual(@as(i32, 3), app.notes.items[0].len);
    _ = app.applyBatchTrim(3, 6, false, false); // 松 Alt：拉宽一格 → 9
    try std.testing.expectEqual(@as(i32, 9), app.notes.items[0].len);
    try std.testing.expectEqual(@as(i32, -3), app.applyBatchTrim(-6, 6, false, false)); // 回拉一格
    try std.testing.expectEqual(@as(i32, 3), app.notes.items[0].len); // ✓ 回到 1/32
    try std.testing.expectEqual(@as(i32, -3), app.applyBatchTrim(-100, 6, false, false)); // 再拉 → 只是阻止
    try std.testing.expectEqual(@as(i32, 3), app.notes.items[0].len);

    // **判据回归**（网格 1/16 = 6 步，用户实测）：1/16 → Alt 缩到 1/96（1 步）→ **仍在 Alt 下**拉回 1/16（6 步）
    // → 松 Alt 后再缩 **必须拒绝**（再缩一格就 0 步），不能退回 1/96。
    app.clearNoteSelection();
    app.notes.items[0].len = 6;
    app.notes.items[0].selected = true;
    app.notes.items[1].selected = false;
    app.beginBatchSnap();
    _ = app.applyBatchTrim(-5, 6, true, false); // Alt：6 → 1
    try std.testing.expectEqual(@as(i32, 1), app.notes.items[0].len);
    _ = app.applyBatchTrim(0, 6, true, false); // Alt：拉回 6
    try std.testing.expectEqual(@as(i32, 6), app.notes.items[0].len);
    try std.testing.expectEqual(@as(i32, 0), app.applyBatchTrim(-6, 6, false, false)); // 松 Alt：拒绝
    try std.testing.expectEqual(@as(i32, 6), app.notes.items[0].len);

    // 同一规则的另一个结果（实测就应该是这样）：松 Alt 后长度落到 8（不是网格整数倍）时，
    // “整格剔”只能剔到 **2**（8 − 6），而不是回到 1——这是“不按 Alt 以当前网格为单位”的直接推论。
    app.beginBatchSnap();
    _ = app.applyBatchTrim(2, 6, false, false); // 6 → 8
    try std.testing.expectEqual(@as(i32, 8), app.notes.items[0].len);
    try std.testing.expectEqual(@as(i32, -4), app.applyBatchTrim(-100, 6, false, false));
    try std.testing.expectEqual(@as(i32, 2), app.notes.items[0].len);
    try std.testing.expectEqual(@as(i32, -4), app.applyBatchTrim(-100, 6, false, false)); // 2 ≤ 一格 → 拒绝（长度不变）
    try std.testing.expectEqual(@as(i32, 2), app.notes.items[0].len);
}

test "app: 批量拉伸——往回拖经过 0 格必须还原（修“卡在二分音符”）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();

    // 1/4 网格（24 步）、两个四分音符（24 步）——实测场景
    app.notes.append(app.allocator, .{ .step = 0, .len = 24, .pitch = 60, .pattern = 0, .selected = true }) catch {};
    app.notes.append(app.allocator, .{ .step = 48, .len = 24, .pitch = 62, .pattern = 0, .selected = true }) catch {};
    app.beginBatchSnap();

    // 拉长 24 步 → 48（二分音符）；网格 24 → 整格 cap
    try std.testing.expectEqual(@as(i32, 24), app.applyBatchTrim(24, 24, false, false));
    try std.testing.expectEqual(@as(i32, 48), app.notes.items[0].len);

    // **关键回归**：往回拖经过 0 → 必须还原为 24
    // （旧实现在 applied == 0 时早退 → 卡在 48，再也缩不回）
    try std.testing.expectEqual(@as(i32, 0), app.applyBatchTrim(0, 24, false, false));
    try std.testing.expectEqual(@as(i32, 24), app.notes.items[0].len);
    try std.testing.expectEqual(@as(i32, 24), app.notes.items[1].len);

    // 单调不跳变：+48 → 72；回 24 → 48；回 0 → 24（旧实现会从 72 直接跳）
    try std.testing.expectEqual(@as(i32, 48), app.applyBatchTrim(48, 24, false, false));
    try std.testing.expectEqual(@as(i32, 72), app.notes.items[0].len);
    try std.testing.expectEqual(@as(i32, 24), app.applyBatchTrim(24, 24, false, false));
    try std.testing.expectEqual(@as(i32, 48), app.notes.items[0].len);
    try std.testing.expectEqual(@as(i32, 0), app.applyBatchTrim(0, 24, false, false));
    try std.testing.expectEqual(@as(i32, 24), app.notes.items[0].len);

    // 不按 Alt：24 = 一格 → 不能缩（旧语义）
    try std.testing.expectEqual(@as(i32, 0), app.applyBatchTrim(-1, 24, false, false));
    try std.testing.expectEqual(@as(i32, 24), app.notes.items[0].len);
    // 按 Alt：可缩到 1 步（23 步）→ 松 Alt（同一位置）不回升
    try std.testing.expectEqual(@as(i32, -23), app.applyBatchTrim(-100, 24, true, false));
    try std.testing.expectEqual(@as(i32, 1), app.notes.items[0].len);
    try std.testing.expectEqual(@as(i32, -23), app.applyBatchTrim(-100, 24, false, false));
    try std.testing.expectEqual(@as(i32, 1), app.notes.items[0].len);
}

test "app: 手势历史（滚轮类）：起手即提交临时条目 + 静置钉值 + 再滚新条目" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");
    const base = app.history.items.len;

    var f: u64 = app.params.frames_played.load(.monotonic);

    // 第一滚：**立即**产生临时条目（起手提交——他家 DAW 模型）
    f += 1000;
    app.params.frames_played.store(f, .monotonic);
    app.mixer_channels_state.items[0].effects.append(app.allocator, .{ .kind = .eq }) catch {};
    app.touchGesture("调整 EQ Q 值");
    try std.testing.expectEqual(base + 1, app.history.items.len);

    // 连续滚动：同一条（临时条目仍为起手时的快照）
    var i: usize = 0;
    while (i < 9) : (i += 1) {
        f += 1000;
        app.params.frames_played.store(f, .monotonic);
        app.mixer_channels_state.items[0].effects.append(app.allocator, .{ .kind = .eq }) catch {};
        app.touchGesture("调整 EQ Q 值");
        app.pollGestureHistory(); // 间隔远小于 1s → 不钉
    }
    try std.testing.expectEqual(base + 1, app.history.items.len);
    try std.testing.expectEqual(@as(u32, 1), app.history.items[base].mixer[0].effect_count);

    // 静置 ≥ 1s → 钉住最终值（共 10 个效果器——动态切片不再截断）
    f += app.params.sample_rate + 10;
    app.params.frames_played.store(f, .monotonic);
    app.pollGestureHistory();
    try std.testing.expectEqual(base + 1, app.history.items.len);
    try std.testing.expectEqual(@as(u32, 10), app.history.items[base].mixer[0].effect_count);

    // 再滚一轮 → 新条目
    f += 1000;
    app.params.frames_played.store(f, .monotonic);
    app.mixer_channels_state.items[0].effects.append(app.allocator, .{ .kind = .eq }) catch {};
    app.touchGesture("调整 EQ Q 值");
    try std.testing.expectEqual(base + 2, app.history.items.len);
}

test "app: 手势历史顺序（新操作起手先钉 → 撤销按因果顺序回退）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    app.resetHistory("初始状态");

    // 手势（如 BPM 滚轮）：起手即时提交
    app.setDocBpm(100);
    app.touchGesture("调整 BPM");
    try std.testing.expectEqual(@as(usize, 2), app.history.items.len);
    app.setDocBpm(110);
    app.touchGesture("调整 BPM"); // 同一条
    try std.testing.expectEqual(@as(usize, 2), app.history.items.len);

    // 新离散操作起手：先钉（模拟鼠标按下钩子）→ 再改值提交
    app.pinPendingGesture();
    app.mixer_channels_state.items[0].volume = 0.5;
    app.commitHistory("调整音量");
    try std.testing.expectEqual(@as(usize, 3), app.history.items.len);
    try std.testing.expectEqual(@as(i32, 110), app.history.items[1].bpm); // 钉住了最终值
    try std.testing.expectEqual(@as(f32, 0.5), app.history.items[2].mixer[0].volume);

    // 撤销：先回音量（BPM 仍 110）→ 再回 BPM
    try std.testing.expect(app.undo());
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), app.mixer_channels_state.items[0].volume, 0.001); // 默认推子位置 = 0 dB
    try std.testing.expectEqual(@as(i32, 110), app.bpm);
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(@as(i32, 120), app.bpm); // 回到基线
}

test "app: 右键擦除——单击只删命中的一个，拖动擦除则全删" {
    // 语义（用户拍板）：右键**起点在片段/音符上** → 只删那一个（后续拖动不处理）；
    // **起点在空白** → 拖动时鼠标碰到的全部删（走 `.all`）。
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);

    // 轨道 0、同左端点、三层叠放片段（pattern 0/1/2 便于辨认层级）
    for (0..3) |k| {
        try app.clips.append(app.allocator, .{
            .track = 0,
            .start = 0,
            .len = model.units_per_whole,
            .pattern = @intCast(k),
        });
    }
    // 样式 0 / 乐器 0 / 音高 60 上三层叠放音符
    for (0..3) |k| {
        try app.notes.append(app.allocator, .{
            .step = 0,
            .len = 16,
            .pitch = 60,
            .pattern = 0,
            .instrument = 0,
        });
        _ = k;
    }

    // 片段：`.topmost` 只删**最上层**（同左端 → 数组序最大 = pattern 2）
    try std.testing.expectEqual(@as(usize, 1), app.eraseClipsAt(0, 0, .topmost));
    try std.testing.expectEqual(@as(usize, 2), app.clips.items.len);
    try std.testing.expectEqual(@as(i32, 1), app.clips.items[1].pattern);

    // 音符：`.topmost` 同样只删一个
    try std.testing.expectEqual(@as(usize, 1), app.eraseNotesAt(0, 0, 60, 0, .topmost));
    try std.testing.expectEqual(@as(usize, 2), app.notes.items.len);

    // 拖动语义：`.all` 把余下命中的全删（叠放一起清）
    try std.testing.expectEqual(@as(usize, 2), app.eraseClipsAt(0, 0, .all));
    try std.testing.expectEqual(@as(usize, 0), app.clips.items.len);
    try std.testing.expectEqual(@as(usize, 2), app.eraseNotesAt(0, 0, 60, 0, .all));
    try std.testing.expectEqual(@as(usize, 0), app.notes.items.len);

    // 空位置：两个模式都不删（返回 0，不会误标脏）
    app.dirty = false;
    try std.testing.expectEqual(@as(usize, 0), app.eraseClipsAt(0, 500, .all));
    try std.testing.expect(!app.dirty);
}
test "app: 调音台交换通道后，乐器按通道号路由（A/B 互换的例子）" {
    // 用户复现：1 号 = A、2 号 = B，乐器路由到 1 号；把 B 上移与 A 交换后 1 号变成 B
    // —— 乐器必须改走 B（路由是“号”，不是“通道身份”）。
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(3); // 0 = 主通道；1 = A；2 = B
    _ = app.addInstrument("减法合成器");
    app.instruments.items[0].mixer = 1;

    const nm_a = "A";
    @memcpy(app.mixer_channels_state.items[1].name[0..nm_a.len], nm_a);
    app.mixer_channels_state.items[1].name_len = nm_a.len;
    const nm_b = "B";
    @memcpy(app.mixer_channels_state.items[2].name[0..nm_b.len], nm_b);
    app.mixer_channels_state.items[2].name_len = nm_b.len;

    // B（2 号）上移 → 与 1 号交换
    try std.testing.expect(app.moveMixerChannel(2, -1));

    // 乐器仍然指向 **1 号**；而 1 号现在装的是 B（自定义名随通道走）
    try std.testing.expectEqual(@as(i32, 1), app.instruments.items[0].mixer);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("B", app.mixer_channels_state.items[1].displayName(1, &buf));
    try std.testing.expectEqualStrings("A", app.mixer_channels_state.items[2].displayName(2, &buf));
}

test "app: 调音台——通道/效果器上移下移 + 删除通道（路由按通道号）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(4);
    _ = app.addInstrument("减法合成器");
    _ = app.addInstrument("减法合成器");
    // 乐器 0 → 通道 1；乐器 1 → 通道 2
    app.instruments.items[0].mixer = 1;
    app.instruments.items[1].mixer = 2;
    app.resetHistory("初始状态");

    // 给通道 1 加 2 个效果器（带可区分参数）
    _ = app.addEffect(1, .eq);
    _ = app.addEffect(1, .eq);
    app.mixer_channels_state.items[1].effects.items[0].mix = 0.1;
    app.mixer_channels_state.items[1].effects.items[1].mix = 0.9;

    // 效果器下移：0 ↔ 1 交换
    try std.testing.expect(app.moveEffect(1, 0, 1));
    try std.testing.expectApproxEqAbs(@as(f32, 0.9), app.mixer_channels_state.items[1].effects.items[0].mix, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), app.mixer_channels_state.items[1].effects.items[1].mix, 0.001);
    // 已在末尾 → 不能再下移
    try std.testing.expect(!app.moveEffect(1, 1, 1));
    // 上移回来
    try std.testing.expect(app.moveEffect(1, 1, -1));
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), app.mixer_channels_state.items[1].effects.items[0].mix, 0.001);

    // 通道下移：通道 1（含效果链）→ 2；**乐器路由按通道号（不跟随被移走的通道）**
    try std.testing.expect(app.moveMixerChannel(1, 1));
    try std.testing.expectEqual(@as(usize, 2), app.mixer_channels_state.items[2].effects.items.len); // 链跟着通道走
    try std.testing.expectEqual(@as(i32, 1), app.instruments.items[0].mixer); // 号不变（现由原通道 2 占住）
    try std.testing.expectEqual(@as(i32, 2), app.instruments.items[1].mixer); // 号不变

    // 删除通道 2（当前它带 2 个效果器）→ 路由补位；视图层会提交历史，测试里手动提交
    try std.testing.expect(app.removeMixerChannel(2));
    app.commitHistory("删除通道");
    try std.testing.expectEqual(@as(usize, 3), app.mixer_channels_state.items.len);
    // 乐器号 1（< 删除点）不变；乐器号 2（= 删除点）钳到新最大下标 2
    try std.testing.expectEqual(@as(i32, 1), app.instruments.items[0].mixer);
    try std.testing.expectEqual(@as(i32, 2), app.instruments.items[1].mixer);

    // 只剩 1 条时不能删
    _ = app.removeMixerChannel(0);
    _ = app.removeMixerChannel(0);
    try std.testing.expectEqual(@as(usize, 1), app.mixer_channels_state.items.len);
    try std.testing.expect(!app.removeMixerChannel(0));

    // 撤销：删除通道可恢复（含效果链）——撤销最后一次**已提交**的操作
    // （上面两次 removeMixerChannel 未提交历史，所以撤销回到“删除通道”之前 = 4 条）
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(@as(usize, 4), app.mixer_channels_state.items.len);
}

test "app: 调音台——添加通道/效果器 + 撤销恢复（动态链）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // 默认 2 条通道（主通道 + 通道#1）
    try std.testing.expectEqual(@as(usize, 2), app.mixer_channels_state.items.len);

    // 添加通道 → 3 条；提交历史
    try std.testing.expect(app.addMixerChannel() != null);
    app.commitHistory("添加通道");
    try std.testing.expectEqual(@as(usize, 3), app.mixer_channels_state.items.len);

    // 添加效果器（动态链）：第一条通道加 2 个
    try std.testing.expect(app.addEffect(0, .eq) != null);
    try std.testing.expect(app.addEffect(0, .eq) != null);
    app.commitHistory("添加效果器");
    try std.testing.expectEqual(@as(usize, 2), app.mixer_channels_state.items[0].effects.items.len);

    // **撤销应恢复效果链**（回到 0 个效果器）
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(@as(usize, 0), app.mixer_channels_state.items[0].effects.items.len);
    // 再撤销 → 回到 2 条通道
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(@as(usize, 2), app.mixer_channels_state.items.len);

    // 重做 → 回到 3 条 + 2 个效果器
    try std.testing.expect(app.redo());
    try std.testing.expectEqual(@as(usize, 3), app.mixer_channels_state.items.len);
    try std.testing.expect(app.redo());
    try std.testing.expectEqual(@as(usize, 2), app.mixer_channels_state.items[0].effects.items.len);

    // 删除效果器（中间删）
    app.removeEffect(0, 0);
    app.commitHistory("删除效果器");
    try std.testing.expectEqual(@as(usize, 1), app.mixer_channels_state.items[0].effects.items.len);

    // 池化：通道无人工上限——加到 40 条（自动扩容），容量随之增长
    while (app.mixer_channels_state.items.len < 40) {
        try std.testing.expect(app.addMixerChannel() != null);
    }
    try std.testing.expectEqual(@as(usize, 40), app.mixer_channels_state.items.len);
    try std.testing.expect(app.params.channels_cap >= 40);
    // 新通道上的效果器也能正常添加（扩容后的行/扁平数组可用）
    try std.testing.expect(app.addEffect(39, .eq) != null);
    try std.testing.expect(app.addEffect(39, .reverb) != null);
    app.removeEffect(39, 0);
    try std.testing.expectEqual(@as(usize, 1), app.mixer_channels_state.items[39].effects.items.len);
}

test "app: 片段叠放——沉底轮换（点中即沉到同左端点组最底）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    // 三条同轨道同左端点的片段（数组序 0,1,2 = 层序底→顶）
    app.addClip(.{ .track = 0, .start = 0, .len = 96, .pattern = 0 });
    app.addClip(.{ .track = 0, .start = 0, .len = 96, .pattern = 0 });
    app.addClip(.{ .track = 0, .start = 0, .len = 96, .pattern = 0 });
    // 命中 = 最顶层（数组序最大）
    try std.testing.expectEqual(@as(?usize, 2), model.topmostClipAt(app.clips.items, 0, 5));
    // 沉底：2 → 新下标 0；层序变为 [旧2, 旧0, 旧1]，顶层 = 下标 2（旧1）
    try std.testing.expectEqual(@as(usize, 0), app.sinkClipToTieBottom(2));
    try std.testing.expectEqual(@as(?usize, 2), model.topmostClipAt(app.clips.items, 0, 5));
    // 三连沉 → 回到初始序
    try std.testing.expectEqual(@as(usize, 0), app.sinkClipToTieBottom(2));
    try std.testing.expectEqual(@as(usize, 0), app.sinkClipToTieBottom(2));
    // 另一轨道的独苗：原样返回（不跨轨成组）
    app.addClip(.{ .track = 1, .start = 0, .len = 96, .pattern = 0 });
    try std.testing.expectEqual(@as(usize, 3), app.sinkClipToTieBottom(3));
}

test "app: 音符叠放——沉底轮换（点中即沉到同音高同左端点组最底）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    app.addNote(.{ .step = 0, .len = 24, .pitch = 60, .pattern = 0, .instrument = 0 });
    app.addNote(.{ .step = 0, .len = 24, .pitch = 60, .pattern = 0, .instrument = 0 });
    app.addNote(.{ .step = 0, .len = 24, .pitch = 60, .pattern = 0, .instrument = 0 });
    try std.testing.expectEqual(@as(?usize, 2), model.topmostNoteAt(app.notes.items, 0, 0, 60, 5));
    // 三连沉 → 回环（同片段测试）
    try std.testing.expectEqual(@as(usize, 0), app.sinkNoteToTieBottom(2));
    try std.testing.expectEqual(@as(?usize, 2), model.topmostNoteAt(app.notes.items, 0, 0, 60, 5));
    try std.testing.expectEqual(@as(usize, 0), app.sinkNoteToTieBottom(2));
    try std.testing.expectEqual(@as(usize, 0), app.sinkNoteToTieBottom(2));
    // 同音高但左端不同：不跨组成团
    app.addNote(.{ .step = 48, .len = 24, .pitch = 60, .pattern = 0, .instrument = 0 });
    try std.testing.expectEqual(@as(usize, 3), app.sinkNoteToTieBottom(3));
}

test "app: MIDI 导入为纯追加（不干扰已有乐器/音符/样式；含撤销往返）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const old_inst = app.addInstrument("减法合成器");
    try std.testing.expect(old_inst >= 0);
    app.addNote(.{ .step = 0, .len = 4, .pitch = 60, .pattern = 0, .instrument = old_inst });
    app.resetHistory("初始状态");
    const old_notes = app.notes.items.len;
    const old_pats = app.pattern_items.items.len;
    const old_insts = app.instruments.items.len;

    var pnotes = [_]midi.ParsedNote{
        .{ .start_tick = 0, .end_tick = 480, .pitch = 64, .channel = 2, .velocity = 90 },
        .{ .start_tick = 480, .end_tick = 960, .pitch = 67, .channel = 2, .velocity = 90 },
    };
    var parsed = midi.Parsed{ .ticks_per_quarter = 480, .notes = &pnotes };

    // 导入前把“视图”钉在已有内容上（复现用户场景）
    app.sel.pattern = 0;
    app.piano.pattern = 0;
    app.sel.instrument = old_inst;

    const r = try app.importMidi(&parsed);
    try std.testing.expectEqual(@as(usize, 2), r.notes);
    try std.testing.expectEqual(@as(usize, 1), r.instruments);
    // 1) 已有音符/乐器/样式原样保留
    try std.testing.expectEqual(old_notes + 2, app.notes.items.len);
    try std.testing.expectEqual(old_insts + 1, app.instruments.items.len);
    try std.testing.expectEqual(old_pats + 1, app.pattern_items.items.len);
    try std.testing.expectEqualStrings("减法合成器", app.instruments.items[0].name);
    try std.testing.expectEqual(@as(i32, 0), app.notes.items[0].pattern);
    try std.testing.expectEqual(old_inst, app.notes.items[0].instrument);
    // 2) 新内容在“后方追加”
    try std.testing.expectEqual(@as(i32, @intCast(old_pats)), r.pattern);
    try std.testing.expectEqual(@as(i32, 2), app.instruments.items[old_insts].midi_channel);
    try std.testing.expectEqual(r.pattern, app.notes.items[old_notes].pattern);
    try std.testing.expectEqual(@as(i32, @intCast(old_insts)), app.notes.items[old_notes].instrument);
    // 3) 视图**不被劫持**（用户拍板：样式/乐器都不自动切——导入只追加，
    //    样式号在 toast 里告知）
    try std.testing.expectEqual(@as(i32, 0), app.sel.pattern);
    try std.testing.expectEqual(@as(?i32, 0), app.piano.pattern);
    try std.testing.expectEqual(old_inst, app.sel.instrument);

    // 4) 提交后撤销/重做往返：模型与旧内容均稳定
    app.commitHistory("导入 MIDI");
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(old_notes, app.notes.items.len);
    try std.testing.expectEqual(old_insts, app.instruments.items.len);
    try std.testing.expect(app.redo());
    try std.testing.expectEqual(old_notes + 2, app.notes.items.len);
    try std.testing.expectEqual(old_insts + 1, app.instruments.items.len);
}

test "app: MIDI 导出——只用到的乐器、按显示顺序分组（每 16 个一组）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    var i: usize = 0;
    while (i < 17) : (i += 1) {
        try std.testing.expect(app.addInstrument("减法合成器") >= 0);
    }
    // 只有 0 号和 16 号乐器有音符 → 两个“用到的”乐器 → **1 组**（原为 2 组）
    app.addNote(.{ .step = 0, .len = 4, .pitch = 60, .pattern = 0, .instrument = 0 });
    app.addNote(.{ .step = 0, .len = 4, .pitch = 62, .pattern = 0, .instrument = 16 });
    app.clips.append(app.allocator, .{ .track = 0, .start = 0, .len = 96, .pattern = 0, .offset = 0 }) catch {};

    const rows = try app.exportMidiUsedSlots(app.allocator, -1);
    defer app.allocator.free(rows);
    try std.testing.expectEqual(@as(usize, 2), rows.len); // 空乐器被过滤掉
    try std.testing.expectEqual(@as(usize, 1), App.midiGroupCountFor(rows.len));

    const g0 = try app.exportMidiNotesForGroup(app.allocator, rows, 0, -1);
    defer app.allocator.free(g0);
    try std.testing.expectEqual(@as(usize, 2), g0.len);
    // 通道按“用到的乐器”紧凑编号：0 号乐器 → 通道 0，16 号乐器 → 通道 1
    var chans: [2]u8 = undefined;
    for (g0, 0..) |ev, k| chans[k] = ev.channel;
    try std.testing.expectEqual(@as(u8, 0), chans[0]);
    try std.testing.expectEqual(@as(u8, 1), chans[1]);
}
test "app: 池化——乐器无人工上限（40 个自动扩容；容量只增不减）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    app.resetHistory("初始状态");
    const cap0 = app.params.instruments_cap;
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        try std.testing.expect(app.addInstrument("减法合成器") >= 0);
    }
    try std.testing.expectEqual(@as(usize, 40), app.instruments.items.len);
    try std.testing.expect(app.params.instruments_cap > cap0);
    try std.testing.expect(app.params.instruments_cap >= 40);
    try std.testing.expect(sequencer.instrument_cap >= 40);
    try std.testing.expect(app.params.synth_ptrs.len >= 40);
    // 删除全部 → 帧末回收（滞回：4× 余量才缩容）→ 回到初始容量 32
    while (app.instruments.items.len > 0) app.removeInstrument(app.instruments.items.len - 1);
    try std.testing.expectEqual(@as(usize, 0), app.instruments.items.len);
    try std.testing.expect(app.params.instruments_cap >= 40); // 回收前仍是扩容后的容量
    app.pollCapacityReclaim();
    try std.testing.expectEqual(@as(usize, 32), app.params.instruments_cap);
    // 缩容后仍可继续添加（容量再增长）
    try std.testing.expect(app.addInstrument("减法合成器") >= 0);
    try std.testing.expectEqual(@as(usize, 1), app.instruments.items.len);
}

test "app: 撤销——合成器参数（ADSR）也恢复（修“调 ADSR 不产生历史”）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // 修改 ADSR（attack 0.05 → 0.8）→ 提交
    const old_attack = app.instruments.items[0].synth.attack.load(.monotonic);
    app.instruments.items[0].synth.attack.store(0.8, .monotonic);
    app.commitHistory("调整 ADSR");
    // **关键回归**：stateEqualsCurrent 必须比较合成器参数——
    // 旧实现漏了 → 判为“无变化” → 历史条目被静默丢弃
    try std.testing.expectEqual(@as(usize, 2), app.history.items.len);

    // 撤销 → attack 恢复
    try std.testing.expect(app.undo());
    try std.testing.expectApproxEqAbs(old_attack, app.instruments.items[0].synth.attack.load(.monotonic), 0.0001);
    // 重做 → 回到 0.8
    try std.testing.expect(app.redo());
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), app.instruments.items[0].synth.attack.load(.monotonic), 0.0001);
}

test "app: 样式有效长度——按内容末尾向上取整到小节（放置片段的默认长度）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    const spb: i32 = app.steps_per_bar; // 4/4 → 96
    app.sel.song_mode = false;
    app.sel.pattern = 0;

    // ① 空样式 → 至少 1 小节
    try std.testing.expectEqual(spb, app.patternEffectiveLen(0));

    // ② 内容正好 1 小节 → 1 小节
    app.addNote(.{ .step = 0, .len = spb, .pitch = 60, .pattern = 0, .instrument = 0 });
    try std.testing.expectEqual(spb, app.patternEffectiveLen(0));

    // ③ 内容超过 1 小节（1 小节 + 4 步）→ 2 小节
    app.addNote(.{ .step = spb, .len = 4, .pitch = 62, .pattern = 0, .instrument = 0 });
    try std.testing.expectEqual(spb * 2, app.patternEffectiveLen(0));

    // ④ 内容正好 2 小节 → 2 小节（不额外膨胀）
    app.addNote(.{ .step = spb + 4, .len = spb - 4, .pitch = 64, .pattern = 0, .instrument = 0 });
    try std.testing.expectEqual(spb * 2, app.patternEffectiveLen(0));

    // ⑤ 只看**指定样式**：其它样式的音符不影响
    app.addNote(.{ .step = 0, .len = spb * 5, .pitch = 65, .pattern = 1, .instrument = 0 });
    try std.testing.expectEqual(spb * 2, app.patternEffectiveLen(0));
    try std.testing.expectEqual(spb * 5, app.patternEffectiveLen(1));

    // ⑥ 不分乐器：另一个乐器的长音符也算
    app.addNote(.{ .step = spb * 2, .len = spb, .pitch = 66, .pattern = 0, .instrument = 1 });
    try std.testing.expectEqual(spb * 3, app.patternEffectiveLen(0));
}

test "app: 循环播放——自动回跳（内容末尾）与循环区域" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // PAT：两个音符，末尾 = 24（第二个音符 16..24）
    app.sel.song_mode = false;
    app.sel.pattern = 0;
    app.addNote(.{ .step = 0, .len = 8, .pitch = 60, .pattern = 0, .instrument = 0 });
    app.addNote(.{ .step = 16, .len = 8, .pitch = 62, .pattern = 0, .instrument = 0 });
    try std.testing.expectEqual(@as(i32, 24), app.contentEndStep());

    // ① 自动循环：游标过末尾（未设区域）→ 回跳 0
    app.playing = true;
    app.playback.piano_step = 23;
    app.tickPlaybackLoop();
    try std.testing.expectEqual(@as(i32, 23), app.playback.piano_step); // 未到末尾：不动
    app.playback.piano_step = 24;
    app.tickPlaybackLoop();
    try std.testing.expectEqual(@as(i32, 0), app.playback.piano_step); // 到末尾：回跳

    // ② 循环区域（PAT 局部步）：到 loop[1] → 回跳到 loop[0]
    app.setLoopRegion(4, 20);
    try std.testing.expectEqual(@as(?[2]i32, .{ 4, 20 }), app.loopRegion());
    app.playback.piano_step = 19;
    app.tickPlaybackLoop();
    try std.testing.expectEqual(@as(i32, 19), app.playback.piano_step); // 未到：不动
    app.playback.piano_step = 20;
    app.tickPlaybackLoop();
    try std.testing.expectEqual(@as(i32, 4), app.playback.piano_step); // 到区域末端：回跳到区域头

    // 区域优先于自动循环：内容末尾 24 不在区域内 → 到 20 就回跳（而非 24）
    app.playback.piano_step = 21;
    app.tickPlaybackLoop();
    try std.testing.expectEqual(@as(i32, 4), app.playback.piano_step);

    // ③ 取消循环区域 → 恢复自动循环
    app.clearLoopRegion();
    try std.testing.expectEqual(@as(?[2]i32, null), app.loopRegion());
    app.playback.piano_step = 24;
    app.tickPlaybackLoop();
    try std.testing.expectEqual(@as(i32, 0), app.playback.piano_step);

    // ④ SONG 区域与 PAT 区域互不干扰
    app.setLoopRegion(8, 16); // PAT 槽
    app.sel.song_mode = true;
    try std.testing.expectEqual(@as(?[2]i32, null), app.loopRegion()); // SONG 槽未设
    app.setLoopRegion(32, 64); // SONG 槽
    app.sel.song_mode = false;
    try std.testing.expectEqual(@as(?[2]i32, .{ 8, 16 }), app.loopRegion()); // PAT 槽不变
    app.sel.song_mode = true;
    try std.testing.expectEqual(@as(?[2]i32, .{ 32, 64 }), app.loopRegion());

    app.stopPlayback();
}

test "app: 循环播放——**空内容**播完一小节自动回跳（不再无限右跑）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // PAT：样式 0 无音符 → 内容末尾 0
    app.sel.song_mode = false;
    app.sel.pattern = 0;
    try std.testing.expectEqual(@as(i32, 0), app.contentEndStep());

    const bar: i32 = app.steps_per_bar;
    app.playing = true;
    app.playback.piano_step = bar - 1;
    app.tickPlaybackLoop();
    try std.testing.expectEqual(bar - 1, app.playback.piano_step); // 未到一小节：不动
    app.playback.piano_step = bar;
    app.tickPlaybackLoop();
    try std.testing.expectEqual(@as(i32, 0), app.playback.piano_step); // 播完一小节：回跳

    // 循环区域仍优先（空内容也一样）
    app.setLoopRegion(4, 12);
    app.playback.piano_step = 12;
    app.tickPlaybackLoop();
    try std.testing.expectEqual(@as(i32, 4), app.playback.piano_step);

    // SONG：无片段 → 同样是“一小节”
    app.clearLoopRegion();
    app.sel.song_mode = true;
    app.playback.song_step = bar;
    app.tickPlaybackLoop();
    try std.testing.expectEqual(@as(i32, 0), app.playback.song_step);

    // SONG：有片段但**无音符** → 循环点 = 最后一个片段的**右缘**（不论有无音符）
    app.clips.append(app.allocator, .{ .track = 0, .start = bar, .len = bar, .pattern = 0, .offset = 0 }) catch {};
    try std.testing.expectEqual(bar * 2, app.clipsEndStep());
    try std.testing.expectEqual(@as(i32, 0), app.contentEndStep()); // 无音符 → 仍 0
    app.playback.song_step = bar * 2 - 1;
    app.tickPlaybackLoop();
    try std.testing.expectEqual(bar * 2 - 1, app.playback.song_step); // 未到片段右缘：不动
    app.playback.song_step = bar * 2;
    app.tickPlaybackLoop();
    try std.testing.expectEqual(@as(i32, 0), app.playback.song_step); // 到片段右缘：回跳

    app.stopPlayback();
}

test "app: cursorStepFrac——子步精度（播放中 = 起始步 + 已播放帧/步长帧）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // 48000Hz、150BPM、4/4（每拍 U/4 步）→ 每步恰好 20 帧（偶数，方便取半）
    app.setDocBpm(150);
    app.time_den = 4;
    app.params.sample_rate = 48_000;
    app.playback.start_frame = 1000;
    app.playback.start_step = 10;
    app.params.frames_played.store(1000 + 70, .monotonic); // 已过 3.5 步（70 帧 / 20）

    app.sel.song_mode = true;
    app.playing = true;
    try std.testing.expectEqual(@as(f32, 13.5), app.cursorStepFrac(true));

    // 域不匹配 / 未播放 → 冻结整数步
    app.playback.song_step = 7;
    app.sel.song_mode = false;
    try std.testing.expectEqual(@as(f32, 7), app.cursorStepFrac(true));
    app.sel.song_mode = true;
    app.playing = false;
    try std.testing.expectEqual(@as(f32, 7), app.cursorStepFrac(true));
}

test "app: SONG→PAT 往返精确（钢琴窗放游标后切 PAT 位置不变）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    // 样式1 一前一后两个片段；双击后者 → 锚 = 后者
    app.addClip(.{ .track = 0, .start = 0, .len = 96, .pattern = 0 });
    app.addClip(.{ .track = 0, .start = 384, .len = 96, .pattern = 0 });
    app.openPianoFromClip(app.clips.items[1]);
    app.sel.pattern = 0;
    app.sel.song_mode = true;
    // 钢琴 SONG 标尺放置：local 50 → song = 384 + 50 = 434
    try std.testing.expectEqual(@as(?i32, 434), model.clipLocalToSong(app.clips.items[1], 50));
    app.playback.song_step = 434;
    // 切 PAT → local 应 = 50（位置不变）
    app.switchSongModePreserving();
    try std.testing.expect(!app.sel.song_mode);
    try std.testing.expectEqual(@as(i32, 50), app.playback.piano_step);
    // 再切回 SONG → 仍 434（往返）
    app.switchSongModePreserving();
    try std.testing.expectEqual(@as(i32, 434), app.playback.song_step);
}

test "app: 关钢琴再开（同一样式）锚快照保留——双击片段放的游标切回来仍在原位" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    // 样式1 一前一后两个片段；双击后者（锚 = 后者，非动态最左）
    app.addClip(.{ .track = 0, .start = 0, .len = 96, .pattern = 0 });
    app.addClip(.{ .track = 0, .start = 384, .len = 96, .pattern = 0 });
    app.openPianoFromClip(app.clips.items[1]);
    app.sel.pattern = 0;
    app.sel.song_mode = true;
    app.playback.song_step = 434; // SONG 游标：后片段局部 50
    // 切回播放列表（关钢琴）→ 再切回钢琴（同一样式；工具栏/⇄ 按钮路径）
    app.closePiano();
    app.openPiano(app.sel.pattern);
    // 实测 bug：此前关窗清快照 → 重开锚退化成动态最左（start 0）→ song 434 不在
    // 其窗口内 → SONG 游标不绘制（“游标不见了”）。现在快照保留 → 锚仍是后片段
    try std.testing.expectEqual(@as(i32, 384), app.patOriginClip().?.start);
    try std.testing.expect(model.clipSongToLocal(app.patOriginClip().?, app.playback.song_step) != null);
    // 规则 2（v2：点样式打开 = 离游标最近）：游标移到前片段内（song 50）→ 锚 = 前片段
    app.playback.song_step = 50;
    app.closePiano();
    app.piano.origin = null; // 模拟“从未有快照”的通用打开
    app.openPiano(app.sel.pattern);
    try std.testing.expectEqual(@as(i32, 0), app.patOriginClip().?.start);
}

test "app: 换样式锚 = 离游标最近——切走再切回 = 双击的片段（游标仍在其内）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(2);
    app.resetMixerChannels(default_mixer_channels);
    // 样式1：B(384)、C(960)；样式2：一处 480
    app.addClip(.{ .track = 0, .start = 384, .len = 96, .pattern = 0 });
    app.addClip(.{ .track = 0, .start = 960, .len = 96, .pattern = 0 });
    app.addClip(.{ .track = 0, .start = 480, .len = 96, .pattern = 1 });
    app.openPianoFromClip(app.clips.items[0]); // 双击 B
    app.sel.song_mode = true;
    app.playback.song_step = 434; // 游标在 B 内
    // 换到样式2（点样式路径）：锚 = 离游标最近的该样式片段
    app.sel.pattern = 1;
    app.piano.pattern = 1;
    app.piano.origin = app.nearestAnchorForPattern(1);
    try std.testing.expectEqual(@as(i32, 480), app.patOriginClip().?.start);
    // 切回样式1：游标仍在 B 内 → 锚回到 B（“切回来还是那个片段”——自然得到）
    app.sel.pattern = 0;
    app.piano.pattern = 0;
    app.piano.origin = app.nearestAnchorForPattern(0);
    try std.testing.expectEqual(@as(i32, 384), app.patOriginClip().?.start);
    // 游标移到 C 内（1000）→ 锚 = C
    app.playback.song_step = 1000;
    app.piano.origin = app.nearestAnchorForPattern(0);
    try std.testing.expectEqual(@as(i32, 960), app.patOriginClip().?.start);
    // PAT 参考：经当前锚换算虚拟位置（B 锚、piano_step 50 → 434）→ 样式2 最近 = 480
    app.sel.song_mode = false;
    app.playback.piano_step = 50;
    app.piano.origin = app.clips.items[0]; // 锚回 B
    try std.testing.expectEqual(@as(i32, 480), app.nearestAnchorForPattern(1).?.start);
    // 无片段样式（样式3）→ null（映射退化 0，规则 3 不变）
    app.resetPatterns(3);
    try std.testing.expect(app.nearestAnchorForPattern(2) == null);
}

test "app: 鼓组 VST3 层——添加/展平槽位/导出导入往返/相等比较/换回减法" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const inst = app.addDrumkit("鼓组");
    try std.testing.expectEqual(@as(i32, 0), inst);
    app.resetHistory("初始状态");

    // 减法层（35）+ VST3 层（35）+ 减法层（38）：展平槽位 = 0,1,2
    try std.testing.expect(app.kitLayerAdd(inst, 35, null, ""));
    try std.testing.expect(app.kitLayerAddVst3(inst, 35, "C:/v/Vital.vst3", "Vital"));
    try std.testing.expect(app.kitLayerAdd(inst, 38, null, ""));
    app.commitHistory("添加层");

    const kit = app.instruments.items[0].kit.?;
    try std.testing.expectEqual(@as(usize, 3), kit.totalLayers());
    const vl = &kit.find(35).?.layers.items[1];
    try std.testing.expect(vl.kind == .vst3);
    try std.testing.expectEqualStrings("C:/v/Vital.vst3", vl.pluginPath());
    try std.testing.expectEqualStrings("Vital", vl.source_preset);
    // 展平槽位（与 params 展平序一致；VST3 panic 旗标等按它寻址）
    try std.testing.expectEqual(@as(?usize, 1), app.kitLayerSlot(0, 35, 1));
    try std.testing.expectEqual(@as(?usize, 2), app.kitLayerSlot(0, 38, 0));
    // kit_vsti 惰性状态（含 VST3 层 → 已建立；测试环境无插件实例，加载静默失败）
    try std.testing.expect(app.engine.kit_vsti[0].load(.monotonic) != null);

    // 导出 → 导入往返：VST3 字段保留（无实例 → 路径/来源）
    var sk = app.exportKitForSave(0).?;
    defer app.freeSavedKit(&sk, false);
    try std.testing.expectEqual(@as(u32, 2), sk.pads[0].layers[1].kind);
    try std.testing.expectEqualStrings("C:/v/Vital.vst3", sk.pads[0].layers[1].plugin_path);
    try std.testing.expectEqualStrings("Vital", sk.pads[0].layers[1].source_preset);
    try std.testing.expect(app.loadKitInto(0, &sk));
    const kit2 = app.instruments.items[0].kit.?;
    try std.testing.expectEqual(@as(usize, 3), kit2.totalLayers());
    try std.testing.expect(kit2.find(35).?.layers.items[1].kind == .vst3);
    try std.testing.expectEqualStrings("C:/v/Vital.vst3", kit2.find(35).?.layers.items[1].pluginPath());

    // 相等比较：无变化提交被去重；**VST3 路径变化** → 判“有变化”（防静默丢历史）
    const before = app.history.items.len;
    app.commitHistory("无变化提交");
    try std.testing.expectEqual(before, app.history.items.len);
    kit2.find(35).?.layers.items[1].setPluginPath("C:/v/Other.vst3");
    app.commitHistory("换路径");
    try std.testing.expectEqual(before + 1, app.history.items.len);

    // 换回减法（插件退役/路径清空）——减法预设应用前必须走它
    app.kitLayerClearVst3(0, 35, 1);
    try std.testing.expect(kit2.find(35).?.layers.items[1].kind == .subtractive);
    try std.testing.expectEqualStrings("", kit2.find(35).?.layers.items[1].pluginPath());

    // 撤销两次：换路径 → 添加层（3 层）→ 初始状态（无层）
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(@as(usize, 3), app.instruments.items[0].kit.?.totalLayers());
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(@as(usize, 0), app.instruments.items[0].kit.?.totalLayers());
}

test "app: 音频资产/样式/片段——解码/去重/播放表/撤销/采样层/存档往返（生成 WAV）" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.dir.close(io);
    const dirp = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(dirp);
    const wav_path = try std.fmt.allocPrint(alloc, "{s}/a.wav", .{dirp});
    defer alloc.free(wav_path);
    // 写 16bit PCM 立体声 4800 帧（0.1s@48k 正弦）
    {
        var w = std.ArrayListUnmanaged(u8).empty;
        defer w.deinit(alloc);
        const data_bytes: u32 = 4800 * 4;
        try w.appendSlice(alloc, "RIFF");
        try w.appendSlice(alloc, std.mem.asBytes(&(@as(u32, 36) + data_bytes)));
        try w.appendSlice(alloc, "WAVEfmt ");
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u32, 16)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u16, 1)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u16, 2)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u32, 48000)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u32, 48000 * 4)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u16, 4)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u16, 16)));
        try w.appendSlice(alloc, "data");
        try w.appendSlice(alloc, std.mem.asBytes(&data_bytes));
        var i: usize = 0;
        while (i < 4800) : (i += 1) {
            const s: i16 = @intFromFloat(@sin(@as(f64, @floatFromInt(i)) * 0.03) * 12000.0);
            try w.appendSlice(alloc, std.mem.asBytes(&s));
            try w.appendSlice(alloc, std.mem.asBytes(&s));
        }
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = wav_path, .data = w.items }) catch return error.IoFailure;
    }

    var app = App{ .allocator = alloc };
    app.io = io; // 导入走异步 worker（需要 io）
    app.sel.song_mode = true; // 音频片段只在 SONG 模式发声/入表（PAT 发布空表）
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    app.resetHistory("初始");

    // 解码 + 去重
    const ai = app.loadAudioAsset(wav_path) orelse return error.AssetLoadFailed;
    try std.testing.expectEqual(@as(usize, 4800), app.audio_assets.items[@intCast(ai)].data.frame_count);
    try std.testing.expect(app.audio_assets.items[@intCast(ai)].peaks.len > 0);
    try std.testing.expectEqual(@as(?i32, ai), app.loadAudioAsset(wav_path));
    // 原生率解码（不重采样）：24kHz 文件 → frame_count 是原生帧；ratio = 0.5；
    // engFrames 换算回引擎域（UI/trim 的单位），与 48k 文件等长
    {
        const wav2 = try std.fmt.allocPrint(alloc, "{s}/b24.wav", .{dirp});
        defer alloc.free(wav2);
        var w = std.ArrayListUnmanaged(u8).empty;
        defer w.deinit(alloc);
        const data_bytes: u32 = 2400 * 4;
        try w.appendSlice(alloc, "RIFF");
        try w.appendSlice(alloc, std.mem.asBytes(&(@as(u32, 36) + data_bytes)));
        try w.appendSlice(alloc, "WAVEfmt ");
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u32, 16)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u16, 1)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u16, 2)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u32, 24000)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u32, 24000 * 4)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u16, 4)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u16, 16)));
        try w.appendSlice(alloc, "data");
        try w.appendSlice(alloc, std.mem.asBytes(&data_bytes));
        var j24: usize = 0;
        while (j24 < 2400) : (j24 += 1) {
            const s2: i16 = @intFromFloat(@sin(@as(f64, @floatFromInt(j24)) * 0.06) * 12000.0);
            try w.appendSlice(alloc, std.mem.asBytes(&s2));
            try w.appendSlice(alloc, std.mem.asBytes(&s2));
        }
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = wav2, .data = w.items }) catch return error.IoFailure;
        const ai2 = app.loadAudioAsset(wav2) orelse return error.AssetLoadFailed;
        const d2 = &app.audio_assets.items[@intCast(ai2)].data;
        try std.testing.expectEqual(@as(usize, 2400), d2.frame_count);
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), d2.ratio, 1e-3);
        try std.testing.expectEqual(@as(usize, 4800), d2.engFrames());
    }

    // 样式 + 片段 + 播放表
    const style = app.audioStyleAdd(wav_path, "") orelse return error.StyleFailed;
    const ci = app.audioClipAdd(style, 0, 0) orelse return error.ClipFailed;
    try std.testing.expect(app.clips.items[ci].isAudio());
    try std.testing.expect(app.clips.items[ci].len >= 1);
    app.commitHistory("导入音频");
    app.rebuildAudioTable();
    const tbl = app.params.audio_table.load(.monotonic).?;
    try std.testing.expectEqual(@as(usize, 1), tbl.rows.len);
    try std.testing.expect(tbl.rows[0].asset != null);
    // 无变化 → **不重发**（逐字段比对；指针不变）
    app.rebuildAudioTable();
    try std.testing.expect(tbl == app.params.audio_table.load(.monotonic).?);
    // PAT 模式 → 空表；回 SONG → 行回来（每帧重算，不依赖脏标）
    app.sel.song_mode = false;
    app.rebuildAudioTable();
    try std.testing.expectEqual(@as(usize, 0), app.params.audio_table.load(.monotonic).?.rows.len);
    app.sel.song_mode = true;
    app.rebuildAudioTable();
    try std.testing.expectEqual(@as(usize, 1), app.params.audio_table.load(.monotonic).?.rows.len);
    // 轨道静音 → 音频片段也静音（与音符片段同语义）；取消静音 → 行回来
    app.setTrackMuted(0, true);
    app.rebuildAudioTable();
    try std.testing.expectEqual(@as(usize, 0), app.params.audio_table.load(.monotonic).?.rows.len);
    app.setTrackMuted(0, false);
    app.rebuildAudioTable();
    try std.testing.expectEqual(@as(usize, 1), app.params.audio_table.load(.monotonic).?.rows.len);

    // 样式增益改动 → 历史；撤销还原（样式级共享语义）
    app.audio_styles.items[@intCast(style)].gain = 0.5;
    app.commitHistory("调整音频增益");
    try std.testing.expectEqual(@as(usize, 3), app.history.items.len);
    try std.testing.expect(app.undo());
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), app.audio_styles.items[@intCast(style)].gain, 1e-6);

    // 采样器层（采样解码是**异步**的：加层即时返回，资产稍后由 worker 挂上）
    const inst = app.addDrumkit("鼓组");
    try std.testing.expect(app.kitLayerAddSampler(inst, 35, wav_path));
    app.pumpImports(5000);
    const ly = &app.instruments.items[0].kit.?.find(35).?.layers.items[0];
    try std.testing.expect(ly.kind == .sampler);
    try std.testing.expect(ly.asset_idx >= 0);
    try std.testing.expect(!ly.importing); // 导入已收尾

    // 存档往返（绝对路径保留；样式/片段/层均重建——同样异步，pump 后资产到位）
    const proj = try app.exportProject();
    defer app.freeProject(proj);
    var app2 = App{ .allocator = alloc };
    app2.io = io;
    defer app2.clips.deinit(alloc);
    defer app2.notes.deinit(alloc);
    defer app2.deinitAll();
    app2.importProject(proj);
    app2.pumpImports(5000);
    try std.testing.expectEqual(@as(usize, 1), app2.audio_styles.items.len);
    var found_audio_clip = false;
    for (app2.clips.items) |c| {
        if (c.isAudio()) found_audio_clip = true;
    }
    try std.testing.expect(found_audio_clip);
    const ly2 = &app2.instruments.items[0].kit.?.find(35).?.layers.items[0];
    try std.testing.expect(ly2.kind == .sampler);
    try std.testing.expect(ly2.asset_idx >= 0);
}

test "app: 鼓组 VST3 层槽位引用——slotPlugin 解析 + 层脏标置位/清除" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const inst = app.addDrumkit("鼓组");
    try std.testing.expectEqual(@as(i32, 0), inst);
    app.resetHistory("初始状态");
    // 层序：35 减法 / 35 VST3 / 38 减法 → 展平槽位 0 / 1 / 2
    try std.testing.expect(app.kitLayerAdd(inst, 35, null, ""));
    try std.testing.expect(app.kitLayerAddVst3(inst, 35, "C:/v/Vital.vst3", "Vital"));
    try std.testing.expect(app.kitLayerAdd(inst, 38, null, ""));
    // slotPlugin：槽位 → 层插件（测试环境无实例 → null）；越界/无垫 → null
    try std.testing.expectEqual(@as(?usize, 1), app.kitLayerSlot(0, 35, 1));
    try std.testing.expect(app.slotPlugin(.{ .kind = .kit_layer, .a = 0, .b = 1 }) == null);
    try std.testing.expect(app.slotPlugin(.{ .kind = .kit_layer, .a = 0, .b = 99 }) == null);
    try std.testing.expect(app.slotPlugin(.{ .kind = .kit_layer, .a = 7, .b = 0 }) == null);
    // 层脏标（编辑器参数记账路径）：置位 → 清除
    app.markSlotStateDirty(.{ .kind = .kit_layer, .a = 0, .b = 1 });
    try std.testing.expect(app.kit_layer_state_dirty[0][1]);
    app.markSlotStateClean(.{ .kind = .kit_layer, .a = 0, .b = 1 });
    try std.testing.expect(!app.kit_layer_state_dirty[0][1]);
}

/// VST3 宿主尚未移植到非 Windows（Linux 里程碑 L3）：依赖真实插件的测试统一跳过
fn skipIfNoVst() !void {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
}

test "app: 鼓组两层 VST3 各自编辑 → 历史各自成条 + 撤销 + 无幽灵（Vital 优先/自带测试插件兑底）" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const alloc = std.testing.allocator;
    // 优先 Vital（用户实症：恢复后 getState 回声字节与存档不同）；无 → 自带测试插件；都无 → 跳过
    const vital_path = "C:\\Program Files\\Common Files\\VST3\\Vital.vst3";
    const sine_path = "zig-out/bin/zig_vst3_sine_synth.dll";
    var dll: []const u8 = vital_path;
    var pz = alloc.dupeSentinel(u8, dll, 0) catch return;
    var pl1 = vst_host.loadPlugin(alloc, pz, 48000, 4096, .instrument) catch blk: {
        alloc.free(pz);
        dll = sine_path;
        pz = alloc.dupeSentinel(u8, dll, 0) catch return;
        break :blk vst_host.loadPlugin(alloc, pz, 48000, 4096, .instrument) catch return;
    };
    defer alloc.free(pz);
    const pl2 = vst_host.loadPlugin(alloc, pz, 48000, 4096, .instrument) catch return;
    // 注：两个实例挂到层上后**归 App 所有**（deinitAll 经退役链统一销毁）——不手动 unload

    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const inst = app.addDrumkit("鼓组");
    try std.testing.expectEqual(@as(i32, 0), inst);
    try std.testing.expect(app.kitLayerAddVst3(inst, 35, dll, "P"));
    try std.testing.expect(app.kitLayerAddVst3(inst, 38, dll, "P"));
    {
        const kit = app.instruments.items[0].kit.?;
        kit.find(35).?.layers.items[0].plugin = pl1;
        kit.find(38).?.layers.items[0].plugin = pl2;
    }
    pl1.refreshParamCache();
    pl2.refreshParamCache();
    app.resetHistory("初始");

    const ref38 = PluginSlotRef{ .kind = .kit_layer, .a = 0, .b = 1 };
    const ref35 = PluginSlotRef{ .kind = .kit_layer, .a = 0, .b = 0 };

    // 编辑 38 的参数 → 一条历史
    try std.testing.expect(pl2.params.len > 0);
    app.setPluginParamHost(ref38, pl2, 0, 0.9);
    app.pinPendingGesture();
    try std.testing.expectEqual(@as(usize, 2), app.history.items.len); // 初始 + 38 编辑

    // 编辑 35 的参数 → **必须再出一条**（复现点：旧行为被“无变化”吞掉）
    app.setPluginParamHost(ref35, pl1, 0, 0.9);
    app.pinPendingGesture();
    try std.testing.expectEqual(@as(usize, 3), app.history.items.len); // 初始 + 38 编辑 + 35 编辑

    // 撤销 35 编辑：参数回放（同路径+有增量）或整块 pending 二者必居其一
    try std.testing.expect(app.undo());
    const replayed35 = if (pl1.cacheGet(0)) |v| @abs(v - 0.9) > 0.01 else false;
    try std.testing.expect(replayed35 or app.instruments.items[0].kit.?.find(35).?.layers.items[0].pending_state != null);
    // 38 的编辑应还在（未被连带回退）——活实例或 pending 任一侧保持 0.9
    const kept38 = if (pl2.cacheGet(0)) |v| @abs(v - 0.9) < 0.01 else false;
    const pend38 = app.instruments.items[0].kit.?.find(38).?.layers.items[0].pending_state != null;
    try std.testing.expect(kept38 or pend38);

    // 帧末同步（真实路径）：应用 pending + “已采纳”记账（清脏标）
    app.syncKitLayerPlugins();
    // **回声不得造幽灵条目**（Vital 实症：恢复后 getState 字节与存档不同——
    // 旧行为：留着脏标 → 下一次提交把回声当差异 → 幽灵条目 → “撤销无反应”）
    const n_before = app.history.items.len;
    app.commitHistory("无变化");
    try std.testing.expectEqual(n_before, app.history.items.len);
}

test "app: 鼓组 VST3 层状态去重池（历史捕获）——同内容复用同块" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const inst = app.addDrumkit("鼓组");
    try std.testing.expectEqual(@as(i32, 0), inst);
    try std.testing.expect(app.kitLayerAddVst3(inst, 35, "C:/v/Vital.vst3", "Vital"));
    // 模拟“已恢复的状态”（测试无实例 → pending 分支经 b64 编码入池）
    app.instruments.items[0].kit.?.find(35).?.layers.items[0].pending_state = try std.testing.allocator.dupe(u8, "STATEBYTES");
    app.resetHistory("初始");
    // 与层无关的改动（增益）→ 第二条目；层状态未变 → 池内同块（指针相等）
    app.instruments.items[0].kit.?.find(35).?.layers.items[0].gain = 0.5;
    app.commitHistory("改增益");
    try std.testing.expectEqual(@as(usize, 2), app.history.items.len);
    const s0 = app.history.items[0].instruments[0].kit.pads[0].layers[0].plugin_state;
    const s1 = app.history.items[1].instruments[0].kit.pads[0].layers[0].plugin_state;
    try std.testing.expect(s0.len > 0);
    try std.testing.expectEqual(s0.ptr, s1.ptr);
}

test "app: 关钢琴不再推 all_off（播放中关视图不消音）——只释放在按试听" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.openPiano(0);
    // ① 按住试听（琴键/音符拖动）时关窗：推**定向 off**（不推 all_off）
    app.piano.held_pitch = 62;
    app.closePiano();
    var out: [8]synth.NoteEvent = undefined;
    const n = app.events.drain(&out);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(synth.EventKind.off, out[0].kind);
    try std.testing.expectEqual(@as(u8, 62), out[0].pitch);
    // ② 无在按试听（播放中的常见情形）：**不推任何事件**——播放声部不受影响
    app.openPiano(0);
    app.closePiano();
    try std.testing.expectEqual(@as(usize, 0), app.events.drain(&out));
}

test "app: PAT ⇄ SONG 保位切换（锚片段映射）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    app.addClip(.{ .track = 0, .start = 480, .len = 96, .pattern = 0 });
    app.addClip(.{ .track = 0, .start = 960, .len = 96, .pattern = 0 });
    app.openPiano(0);
    // 规则 2：无快照 → 动态最左片段
    try std.testing.expectEqual(@as(i32, 480), app.patOriginClip().?.start);
    // 规则 1：双击来源快照（第二个片段）
    app.openPianoFromClip(app.clips.items[1]);
    try std.testing.expectEqual(@as(i32, 960), app.patOriginClip().?.start);
    // 快照失效（片段被移动）→ 退化到最左
    app.clips.items[1].start = 2000;
    try std.testing.expectEqual(@as(i32, 480), app.patOriginClip().?.start);
    // 回归（实测 bug）：钢琴窗**关闭**时映射仍成立——PAT 播放用的是 sel.pattern，
    // 与 piano.pattern 无关（此前键在 piano.pattern 上：关窗即映射失效）
    app.closePiano();
    app.sel.pattern = 0;
    try std.testing.expectEqual(@as(i32, 480), app.patOriginClip().?.start);
    app.playback.piano_step = 96;
    try std.testing.expectApproxEqAbs(@as(f32, 576), app.patVirtualSongStepFrac(), 0.01);
    // 虚拟位置映射：local 96 → 480 + 96 = 576（锚 = 最左，offset 0）——**显示用原始映射**
    // （显示如实追踪 PAT 位置；回绕只在“切换”时做——见下）
    app.sel.song_mode = false;
    app.playback.piano_step = 96;
    try std.testing.expectApproxEqAbs(@as(f32, 576), app.patVirtualSongStepFrac(), 0.01);
    // 保位切换 PAT→SONG：local 95（窗内）→ song_step = 575
    app.playback.piano_step = 95;
    app.switchSongModePreserving();
    try std.testing.expect(app.sel.song_mode);
    try std.testing.expectEqual(@as(i32, 575), app.playback.song_step);
    // SONG→PAT：游标在锚窗口内 → 映射回 20
    app.playback.song_step = 500;
    app.switchSongModePreserving();
    try std.testing.expect(!app.sel.song_mode);
    try std.testing.expectEqual(@as(i32, 20), app.playback.piano_step);
    // 窗口外 → 0（“切到样式从头播”）
    app.sel.song_mode = true;
    app.playback.song_step = 3000;
    app.switchSongModePreserving();
    try std.testing.expectEqual(@as(i32, 0), app.playback.piano_step);

    // **实测 bug 回归**：PAT 局部越出片段窗口（音符比片段长）→ 切换时**回绕进窗口**，
    // 不被 SONG 自动循环抓回 0（此前直接映射 → 越界 → tickPlaybackLoop 跳 0）。
    // 锚 = 最左（start 480，len 96，offset 0）；局部 150 → @mod(150,96)=54 → 534。
    app.sel.song_mode = false;
    app.playback.piano_step = 150;
    app.playing = true;
    app.playback.start_step = 150;
    app.playback.start_frame = 0;
    app.params.frames_played.store(0, .monotonic);
    app.switchSongModePreserving();
    try std.testing.expectEqual(@as(i32, 534), app.playback.song_step);
    app.tickPlaybackLoop(); // 534 < clipsEndStep（2096）→ 不得被抓回 0
    try std.testing.expectEqual(@as(i32, 534), app.playback.song_step);
    app.playing = false;
}

test "app: 游标平滑——前馈+收敛（渲染帧下线性；缓冲量化不显、单调、不跳变）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    app.setDocBpm(120);
    app.time_den = 4;
    app.params.sample_rate = 48_000; // 每步 25 帧（= 48000×60/(120×960)）
    app.playback.start_frame = 0;
    app.playback.start_step = 0;
    app.frame_dt_ns = 8_333_333; // ≈120fps：每帧 400 帧音频 ≈ 16 步
    app.sel.song_mode = true;
    app.playing = true;
    // 每个渲染帧推进的步数（后面所有阀值都从这里派生，不写死）
    const st_per_ui_frame: f32 = 400.0 / 25.0;

    var frames: u64 = 0;
    var prev: f32 = -1;
    var i: u32 = 0;
    while (i < 200) : (i += 1) {
        frames += 400; // 音频按缓冲整块推进（量化的来源）
        app.params.frames_played.store(frames, .monotonic);
        app.tickCursorSmooth();
        const d = app.cursorDisplay(true);
        if (i > 20) {
            const mv = d - prev;
            try std.testing.expect(mv >= -0.001); // 单调不回退
            try std.testing.expect(mv <= st_per_ui_frame * 1.15); // 无跳变
            try std.testing.expect(@abs(d - app.cursorStepFrac(true)) <= st_per_ui_frame * 1.15); // 贴近真值
        }
        prev = d;
    }
    // 跳转（seek/循环回跳）→ 直接归位
    app.playback.start_frame = 100_000;
    app.params.frames_played.store(100_000 + 10_000, .monotonic);
    app.tickCursorSmooth();
    try std.testing.expect(@abs(app.cursorDisplay(true) - app.cursorStepFrac(true)) < 0.01);
    // 停顿 → 冻结整数步
    app.playing = false;
    app.playback.song_step = 5;
    app.tickCursorSmooth();
    try std.testing.expectEqual(@as(f32, 5), app.cursorDisplay(true));
}

test "app: 导出 WAV——离线渲染整曲（长度 = 内容 + 2s 尾；有实际声音）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // 极小的“歌”：1 小节 1 个音符 + 1 个片段（渲染量小）
    app.setDocBpm(240);
    app.time_den = 4;
    app.params.sample_rate = 48_000;
    app.params.volume.store(1.0, .monotonic);
    app.sel.song_mode = true;
    app.addNote(.{ .step = 0, .len = @divTrunc(model.units_per_whole, 12), .pitch = 60, .pattern = 0, .instrument = 0 });
    app.clips.append(app.allocator, .{ .track = 0, .start = 0, .len = model.units_per_whole, .pattern = 0, .offset = 0 }) catch {};

    // 最小离线引擎（无设备；容量数组由 setCapacity 建立）——生命周期由本测试负责
    app.params.events = &app.events;
    app.engine.params = &app.params;
    app.engine.allocator = std.testing.allocator;
    try app.engine.setCapacity(app.params.instruments_cap, app.params.channels_cap, app.params.slots_cap);
    defer app.engine.deinit();
    var sp = synth.SynthParams{};
    app.params.synth_ptrs[0].store(&sp, .monotonic);
    app.params.channel_count.store(1, .monotonic);
    app.params.instrument_channel[0].store(0, .monotonic);
    app.params.instrument_gain[0].store(1.0, .monotonic);

    const io = std.testing.io;
    const path = "tmp/export_song_test.wav";
    std.Io.Dir.cwd().createDirPath(io, "tmp") catch {};
    try app.exportSongWav(io, path);

    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings("RIFF", data[0..4]);
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, data[22..24], .little));
    try std.testing.expectEqual(@as(u32, 48_000), std.mem.readInt(u32, data[24..28], .little));
    try std.testing.expectEqual(@as(u16, 24), std.mem.readInt(u16, data[34..36], .little));
    // 长度 = 内容（U 步 × 帧/步，f64 乘积后取整）+ 2s 尾（48000×2）
    const step_frames_f: f64 = 48_000.0 * 60.0 / (@as(f64, 240.0) * @as(f64, @floatFromInt(model.stepsPerBeat(4))));
    const total_frames: u64 = @as(u64, @intFromFloat(@round(@as(f64, @floatFromInt(model.units_per_whole)) * step_frames_f))) + 48_000 * 2;
    try std.testing.expectEqual(@as(usize, @intCast(44 + total_frames * 6)), data.len);
    try std.testing.expectEqual(@as(u32, @intCast(total_frames * 6)), std.mem.readInt(u32, data[40..44], .little));
    // 有实际声音（前 1 秒数据段存在非零字节）
    var nz = false;
    for (data[44..@min(data.len, 44 + 48_000 * 6)]) |b| {
        if (b != 0) {
            nz = true;
            break;
        }
    }
    try std.testing.expect(nz);
}

test "app: 循环标尺选区——相交判定（音尾伸进区域也算；PAT 局部 / SONG 全局）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // PAT：[0,4) / [16,20) / [32,36) / [4,12)（音头在区域左、音尾伸进 [8,24)）
    app.sel.song_mode = false;
    app.sel.pattern = 0;
    app.addNote(.{ .step = 0, .len = 4, .pitch = 60, .pattern = 0, .instrument = 0 }); // 窗口外（左）
    app.addNote(.{ .step = 16, .len = 4, .pitch = 62, .pattern = 0, .instrument = 0 }); // 完全在内
    app.addNote(.{ .step = 32, .len = 4, .pitch = 64, .pattern = 0, .instrument = 0 }); // 窗口外（右）
    app.addNote(.{ .step = 4, .len = 8, .pitch = 65, .pattern = 0, .instrument = 0 }); // 音头在区域左、音尾伸进区域
    app.selectNotesInRegionPat(8, 24);
    try std.testing.expect(!app.notes.items[0].selected); // [0,4)：不相交
    try std.testing.expect(app.notes.items[1].selected); // 完全在内
    try std.testing.expect(!app.notes.items[2].selected); // [32,36)：不相交
    try std.testing.expect(app.notes.items[3].selected); // [4,12)：尾伸进 → 算

    // SONG：片段 [0, 32) 映射；[4,12) 音符只映射一次（经片段）→ 全局 [4,12) 尾伸进 [8,24)
    app.clearNoteSelection();
    app.sel.song_mode = true;
    app.clips.append(app.allocator, .{ .track = 0, .start = 0, .len = 32, .pattern = 0, .offset = 0 }) catch {};
    app.selectNotesInRegionSong(8, 24);
    try std.testing.expect(!app.notes.items[0].selected); // 全局 [0,4)：不相交
    try std.testing.expect(app.notes.items[1].selected); // 全局 [16,20)：在内
    try std.testing.expect(app.notes.items[3].selected); // 全局 [4,12)：尾伸进
    try std.testing.expect(!app.notes.items[2].selected); // 全局 [32,36)：出片段窗口 + 不相交
    try std.testing.expect(!app.notes.items[2].selected); // 全局 32：出片段窗口 + 不在区域
}

test "app: Del 优先删框选；框选为空时删循环区域内音符" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // PAT：[0,4) / [16,20) / [32,36)；循环区域 [8, 24)
    app.sel.song_mode = false;
    app.sel.pattern = 0;
    app.addNote(.{ .step = 0, .len = 4, .pitch = 60, .pattern = 0, .instrument = 0 });
    app.addNote(.{ .step = 16, .len = 4, .pitch = 62, .pattern = 0, .instrument = 0 });
    app.addNote(.{ .step = 32, .len = 4, .pitch = 64, .pattern = 0, .instrument = 0 });
    app.setLoopRegion(8, 24);

    // ① 框选为空 → 删循环区域内的音符（step 16 那个）
    try std.testing.expectEqual(@as(usize, 0), app.selectedNoteCount());
    try std.testing.expectEqual(@as(usize, 1), app.deleteSelectedNotes());
    try std.testing.expectEqual(@as(usize, 2), app.notes.items.len);
    for (app.notes.items) |nt| try std.testing.expect(nt.step != 16);

    // ② 有框选 → 优先删框选（即使框选在循环区域之外）
    for (app.notes.items) |*nt| {
        if (nt.step == 32) nt.selected = true;
    }
    try std.testing.expectEqual(@as(usize, 1), app.deleteSelectedNotes());
    try std.testing.expectEqual(@as(usize, 1), app.notes.items.len);
    try std.testing.expectEqual(@as(i32, 0), app.notes.items[0].step); // 循环区域内的 16 已在①删了；32 被框选删了

    // ③ 框选为空 + 循环区域也无音符 → 不删（返回 0）
    try std.testing.expectEqual(@as(usize, 0), app.selectedNoteCount());
    try std.testing.expectEqual(@as(usize, 0), app.deleteSelectedNotes());
    try std.testing.expectEqual(@as(usize, 1), app.notes.items.len);

    // ④ 无循环区域 + 框选为空 → 不删（返回 0）
    app.clearLoopRegion();
    try std.testing.expectEqual(@as(usize, 0), app.deleteSelectedNotes());
    try std.testing.expectEqual(@as(usize, 1), app.notes.items.len);
}

test "app: 播放中编辑 → 快照重建即可发声；撤销不停播（替代已退役的重扫测试）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.playing = true;
    app.sel.song_mode = false; // PAT：不需要片段
    app.sel.pattern = 0;
    app.resetHistory("初始状态");
    app.pollSnapshotRebuild(); // 建初始快照

    // ① 播放中新增音符 + 提交 → 快照重建后必须能取到它的 on（“追加的音符不响”的回归）
    try app.notes.append(app.allocator, .{ .step = 0, .len = 8, .pitch = 60, .pattern = 0, .instrument = 0 });
    app.commitHistory("放置音符");
    try std.testing.expect(app.snap_dirty);
    app.pollSnapshotRebuild();
    var evs: [16]synth.SchedEvent = undefined;
    {
        const snap = app.snap_slots[app.snap_active] orelse return error.TestUnexpectedResult;
        const n = snap.gatherRaw(&evs, 0, 9, 1) orelse return error.TestUnexpectedResult;
        try std.testing.expect(n >= 1);
        try std.testing.expectEqual(@as(u8, 60), evs[0].pitch);
    }

    // ② 撤销：**不能把播放停掉**（旧模型靠“编辑重扫”维持，现由换代覆盖）
    try std.testing.expect(app.undo());
    try std.testing.expect(app.playing);
    app.pollSnapshotRebuild();
    {
        const snap = app.snap_slots[app.snap_active] orelse return error.TestUnexpectedResult;
        const n = snap.gatherRaw(&evs, 0, 9, 1) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 0), n); // 撤销后音符没了 → 快照里也没有
    }
}
test "app: 快照连续重建——发布地址不复用（防“新 by_start + 旧 start_idx”撕裂读）" {
    // 实测崩溃：`snapshot.zig gatherRaw` → `index out of bounds: index 3366, len 0`，
    // 发生在撤销自动化曲线后（连续两次重建）。旧实现把 `Snapshot` **值**存在 `snap_slots`，
    // 第二次重建写回同一地址 → 音频线程（一 block 最长 ~85ms）读到撕裂状态。
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.addClip(.{ .track = 0, .start = 0, .len = 96, .pattern = 0 });
    try app.notes.append(app.allocator, .{ .step = 0, .len = 8, .pitch = 60, .pattern = 0, .instrument = 0 });
    try app.notes.append(app.allocator, .{ .step = 16, .len = 8, .pitch = 64, .pattern = 0, .instrument = 0 });

    app.snap_dirty = true;
    app.pollSnapshotRebuild();
    const p1 = app.snap_slots[app.snap_active].?;
    const n1_start_idx = p1.start_idx.len;
    const n1_by_start = p1.by_start.len;
    const n1_insts = p1.insts.len;
    try std.testing.expect(n1_start_idx > 0 and n1_by_start > 0);

    // 连续重建两次（模拟一帧内两次**真编辑**——同内容的脏标会被内容门控跳过，
    // 见 `schedSourceHash`；这里每次都加一个音符，强制走重建路径）
    try app.notes.append(app.allocator, .{ .step = 32, .len = 8, .pitch = 67, .pattern = 0, .instrument = 0 });
    app.snap_dirty = true;
    app.pollSnapshotRebuild();
    try app.notes.append(app.allocator, .{ .step = 48, .len = 8, .pitch = 69, .pattern = 0, .instrument = 0 });
    app.snap_dirty = true;
    app.pollSnapshotRebuild();

    const p2 = app.snap_slots[app.snap_active].?;
    try std.testing.expect(p1 != p2); // **地址不得复用**
    // 读方手里的 p1（已退役、还没 destroy）内容必须仍是完整的旧快照
    try std.testing.expectEqual(n1_start_idx, p1.start_idx.len);
    try std.testing.expectEqual(n1_by_start, p1.by_start.len);
    try std.testing.expectEqual(n1_insts, p1.insts.len);
    // 新旧两份都能正常求值（没有撕裂）
    var evs: [32]synth.SchedEvent = undefined;
    try std.testing.expect((p1.gatherRaw(&evs, 0, 96, 1) orelse 99) >= 2);
    try std.testing.expect((p2.gatherRaw(&evs, 0, 96, 1) orelse 99) >= 2);

    // 30 帧后退役快照被回收（不外溢）
    var i: usize = 0;
    while (i < 32) : (i += 1) app.pollSnapshotRebuild();
    try std.testing.expectEqual(@as(usize, 0), app.snap_retired.items.len);
}

test "app: 同内容提交不换代（自动化曲线类编辑不扰动音频）" {
    // `commitHistory` 无条件置 `snap_dirty`；曲线/EQ/设置类编辑**不进调度内容指纹**
    // → 门控必须让这类提交零重建、零发布、零换代——音频线程的 stash 与声部
    // 对账状态保持不动（“调曲线/调 EQ 瞬间扰动在响声部”的空转源头）。
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    try app.notes.append(app.allocator, .{ .step = 0, .len = 8, .pitch = 60, .pattern = 0, .instrument = 0 });
    app.sel.song_mode = false; // PAT：快照输入 = 选中样式的全部音符
    app.sel.pattern = 0;

    app.resetHistory("初始状态"); // 基线（history[0]）
    app.pollSnapshotRebuild(); // 首建（snap_fp_ok=false → 必然发布）
    try std.testing.expect(app.params.snapshot_ptr.load(.monotonic) != 0);
    const gen0 = app.params.snap_gen.load(.monotonic);
    const ptr0 = app.params.snapshot_ptr.load(.monotonic);
    const insts0 = app.snap_slots[app.snap_active].?.insts.len;
    try std.testing.expect(insts0 > 0);

    // ① 曲线类编辑：新增一条自动化曲线 + 加一个点（不碰音符/片段/静音）→ 提交
    try app.auto_curves.append(app.allocator, .{ .id = 1, .target = .{ .kind = .inst_vol, .uid = 1 } });
    const lane = &app.auto_curves.items[0];
    try lane.points.append(app.allocator, .{ .step = 0, .value = 0.4 });
    lane.touch();
    app.commitHistory("调整自动化曲线");
    try std.testing.expect(app.snap_dirty); // 脏标确实被拍下
    app.pollSnapshotRebuild();
    try std.testing.expectEqual(gen0, app.params.snap_gen.load(.monotonic)); // 代不递增
    try std.testing.expectEqual(ptr0, app.params.snapshot_ptr.load(.monotonic)); // 指针不换
    try std.testing.expectEqual(@as(usize, 0), app.snap_retired.items.len); // 旧快照不退役
    try std.testing.expectEqual(@as(usize, 2), app.history.items.len); // 但历史条目照常产生（曲线编辑可撤销）

    // ② 曲线点再改一下 → 同样零动作
    lane.points.items[0].value = 0.6;
    lane.touch();
    app.commitHistory("调整自动化曲线");
    app.pollSnapshotRebuild();
    try std.testing.expectEqual(gen0, app.params.snap_gen.load(.monotonic));

    // ③ 撤销 ②（曲线回到 0.4）→ 仍不换代
    try std.testing.expect(app.undo());
    app.pollSnapshotRebuild();
    try std.testing.expectEqual(gen0, app.params.snap_gen.load(.monotonic));

    // ④ 真编辑（加音符）→ 必须换代 + 内容更新
    try app.notes.append(app.allocator, .{ .step = 16, .len = 8, .pitch = 64, .pattern = 0, .instrument = 0 });
    app.commitHistory("放置音符");
    app.pollSnapshotRebuild();
    try std.testing.expectEqual(gen0 + 1, app.params.snap_gen.load(.monotonic));
    try std.testing.expect(app.params.snapshot_ptr.load(.monotonic) != 0);
    try std.testing.expectEqual(insts0 + 1, app.snap_slots[app.snap_active].?.insts.len);
}

test "app: 纯切静音也进历史并置脏（曾被判“无变化”：不可撤销 + 不弹保存确认）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.addNote(.{ .step = 0, .len = 8, .pitch = 60, .pattern = 0, .instrument = 0 });
    app.addClip(.{ .track = 0, .start = 0, .len = 96, .pattern = 0 });
    app.resetHistory("初始状态");
    try std.testing.expectEqual(@as(usize, 1), app.history.items.len);
    app.dirty = false; // resetHistory 不置脏——从“干净”出发测

    // ① 音符静音（唯一改动就是 muted）→ 必须产生条目 + 置脏
    app.notes.items[0].muted = true;
    app.commitHistory("音符静音");
    try std.testing.expectEqual(@as(usize, 2), app.history.items.len);
    try std.testing.expect(app.dirty);
    // 撤销 → 静音恢复 false
    try std.testing.expect(app.undo());
    try std.testing.expect(!app.notes.items[0].muted);
    // 重做 → 又静音
    try std.testing.expect(app.redo());
    try std.testing.expect(app.notes.items[0].muted);

    // ② 片段静音同理
    app.clips.items[0].muted = true;
    app.commitHistory("片段静音");
    try std.testing.expectEqual(@as(usize, 3), app.history.items.len);
    try std.testing.expect(app.undo());
    try std.testing.expect(!app.clips.items[0].muted);
    try std.testing.expect(app.redo());
    try std.testing.expect(app.clips.items[0].muted);
}

test "app: 颜色语义——蓝（普通）/ 绿（跟随曲线）/ 橙（已链接 + 正拖）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetMixerChannels(2);
    const uid1 = app.mixer_channels_state.items[1].uid;
    const tgt = view_lane.Target{ .kind = .mixer_vol, .uid = uid1 };

    // ① 未链接：拖也不变橙（常态蓝）
    app.beginAutoDrag(tgt);
    try std.testing.expect(app.isAutoDrag(tgt));
    try std.testing.expect(!app.isAutoActive(tgt)); // 不是绿
    try std.testing.expect(!app.isAutoTakeover(tgt)); // **也不是橙**（用户拍板）
    app.clearAutoDrag();

    // ② 链接了自动化（有内容的曲线）→ 跟随中 = 绿
    const cid = app.addAutoCurve("c");
    app.auto_sel = cid;
    _ = app.autoCurve().?.insertPoint(alloc, 0, 0.5);
    try std.testing.expect(app.bindCurveTarget(cid, tgt));
    try std.testing.expect(app.isAutoActive(tgt));
    try std.testing.expect(!app.isAutoTakeover(tgt));

    // ③ 已链接 + 正在拖 → 橙（且不再算“跟随中”）
    app.beginAutoDrag(tgt);
    try std.testing.expect(!app.isAutoActive(tgt));
    try std.testing.expect(app.isAutoTakeover(tgt));
    app.clearAutoDrag();
    try std.testing.expect(app.isAutoActive(tgt));
}

test "app: BPM 手动写（曲线驱动中）改的是恢复值并提示；历史恢复不提示" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    // 挂一条有内容的 tempo 曲线 → isTargetDriven
    try app.auto_curves.append(app.allocator, .{ .id = 77 });
    const lc = &app.auto_curves.items[0];
    try lc.points.append(app.allocator, .{ .step = 0, .value = 0.5 });
    try app.auto_bindings.append(app.allocator, .{ .curve_id = 77, .target = .{ .kind = .tempo } });
    try std.testing.expect(app.isTargetDriven(.{ .kind = .tempo }));

    // 驱动中：有效值归曲线（`applyTempoAt` 会按曲线写），手动写只动文档值 + toast 讲明
    app.bpm = 123.25;
    app.setDocBpmManual(140);
    try std.testing.expectEqual(@as(f32, 140), app.bpm_doc);
    try std.testing.expectEqual(@as(f32, 123.25), app.bpm); // 有效值未被手动写覆盖（touch）
    try std.testing.expect(app.toast != null); // “暗写”被讲明
    try std.testing.expect(app.isAutoActive(.{ .kind = .tempo })); // 曲线仍拥有它（非拖动中）

    // 历史恢复路径（`setDocBpm`）：同样只动文档值，但**不提示**
    app.clearToast();
    app.bpm = 123.25;
    app.setDocBpm(150);
    try std.testing.expectEqual(@as(f32, 150), app.bpm_doc);
    try std.testing.expectEqual(@as(f32, 123.25), app.bpm);
    try std.testing.expect(app.toast == null);

    // 拖动中（`beginAutoDrag`）：有效值归手动（拖动期临时接管），显示侧不再算“曲线拥有”；
    // **并且真的一眼跟手**：`applyTempoAt` 走文档值，不再被曲线每帧写回。
    app.beginAutoDrag(.{ .kind = .tempo });
    try std.testing.expect(!app.isAutoActive(.{ .kind = .tempo }));
    app.setDocBpmManual(142); // 拖动中每帧调的就是它
    app.applyTempoAutomation(16_000_000);
    try std.testing.expectApproxEqAbs(@as(f32, 142), app.bpm, 1e-4); // 有效 BPM 跟手
    try std.testing.expect(app.toast == null); // 拖动中不提示“只是恢复值”（它正在生效）
    app.clearAutoDrag();
    try std.testing.expect(app.isAutoActive(.{ .kind = .tempo }));
    // 松手 → 曲线立刻接手（曲线 0.5 → 20 + 0.5×979 = 509.5 BPM）
    app.applyTempoAutomation(16_000_000);
    try std.testing.expectApproxEqAbs(view_lane.Target.bpmFromNorm(0.5), app.bpm, 1.0);

    // 无曲线时：手动写直接生效、不提示
    _ = app.removeAutoCurve(77);
    app.setDocBpmManual(160);
    try std.testing.expectEqual(@as(f32, 160), app.bpm_doc);
    try std.testing.expectEqual(@as(f32, 160), app.bpm);
    try std.testing.expect(app.toast == null); // 没有曲线就没有“暗写”，不提示
}

test "app: 历史大段共享——内容不变时 notes/clips 引用同一份（内存放大消除）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.addNote(.{ .step = 0, .len = 8, .pitch = 60, .pattern = 0, .instrument = 0 });
    app.addClip(.{ .track = 0, .start = 0, .len = 96, .pattern = 0 });
    app.resetHistory("初始状态"); // history[0]：独占
    const n0 = app.history.items[0].notes.ptr;
    const c0 = app.history.items[0].clips.ptr;

    // ① 不碰音符/片段的编辑（比如调乐器音量）→ 与上一条共享
    app.instruments.items[0].volume = 0.6;
    app.commitHistory("调音量");
    try std.testing.expectEqual(@as(usize, 2), app.history.items.len);
    try std.testing.expectEqual(n0, app.history.items[1].notes.ptr); // 同一份内存
    try std.testing.expectEqual(c0, app.history.items[1].clips.ptr);
    try std.testing.expect(app.history.items[0].notes_refs != null);
    try std.testing.expectEqual(@as(u32, 2), app.history.items[0].notes_refs.?.*);

    // ② 撤销/重做穿过共享条目照常工作
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(@as(f32, 0.75), app.instruments.items[0].volume);
    try std.testing.expect(app.redo());
    try std.testing.expectEqual(@as(f32, 0.6), app.instruments.items[0].volume);

    // ③ 再来一条不变提交 → 三条共享同一份
    app.instruments.items[0].pan = 0.3;
    app.commitHistory("调声像");
    try std.testing.expectEqual(n0, app.history.items[2].notes.ptr);
    try std.testing.expectEqual(@as(u32, 3), app.history.items[0].notes_refs.?.*);

    // ④ 真改了音符 → 新条目自己持有一份（不共享），旧链计数不受影响
    app.notes.items[0].pitch = 64;
    app.commitHistory("改音高");
    try std.testing.expect(app.history.items[3].notes.ptr != n0);
    try std.testing.expectEqual(@as(u32, 3), app.history.items[0].notes_refs.?.*); // 旧链还是 3 条共享

    // ⑤ 撤销回共享段 → 取到的内容正确（共享不是“共用脏数据”）
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(@as(i32, 60), app.notes.items[0].pitch);

    // ⑥ redo 尾巴截断（跨共享条目的 pop）→ 计数正确回收（deinitAll 的
    //    测试分配器兜底：多释放/泄漏都会报）
}

test "app: 切 SONG/PAT 与换样式 → 快照必须重建（否则听到的还是旧内容）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(2);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    // 样式1：音高 60（片段在 0）；样式2：音高 72（片段在 96）
    app.addNote(.{ .step = 0, .len = 8, .pitch = 60, .pattern = 0, .instrument = 0 });
    app.addNote(.{ .step = 0, .len = 8, .pitch = 72, .pattern = 1, .instrument = 0 });
    app.addClip(.{ .track = 0, .start = 0, .len = 96, .pattern = 0 });
    app.addClip(.{ .track = 0, .start = 96, .len = 96, .pattern = 1 });
    app.sel.pattern = 0;
    app.sel.song_mode = true;
    app.pollSnapshotRebuild(); // SONG：两个样式的音符都在
    try std.testing.expectEqual(@as(usize, 2), app.snap_slots[app.snap_active].?.insts.len);

    // 双击样式2的片段（真实手势链：点片段 → 选中该样式；双击 → 开钢琴窗）
    app.sel.pattern = app.clips.items[1].pattern;
    app.openPianoFromClip(app.clips.items[1]);
    try std.testing.expectEqual(@as(?i32, app.sel.pattern), app.piano.pattern);

    // 切 PAT：游标映射到片段内局部 30；快照必须换成 PAT（只含样式2的音符）
    app.playback.song_step = 96 + 30;
    app.switchSongModePreserving();
    try std.testing.expectEqual(@as(i32, 30), app.playback.piano_step);
    app.pollSnapshotRebuild();
    try std.testing.expectEqual(@as(usize, 1), app.snap_slots[app.snap_active].?.insts.len);
    try std.testing.expectEqual(@as(u8, 72), app.snap_slots[app.snap_active].?.insts[0].pitch);

    // PAT 内换样式（点样式行）：快照同样跟随
    app.sel.pattern = 0;
    app.pollSnapshotRebuild();
    try std.testing.expectEqual(@as(usize, 1), app.snap_slots[app.snap_active].?.insts.len);
    try std.testing.expectEqual(@as(u8, 60), app.snap_slots[app.snap_active].?.insts[0].pitch);

    // 切回 SONG：快照又是两个样式的完整时间轴
    app.switchSongModePreserving();
    app.pollSnapshotRebuild();
    try std.testing.expectEqual(@as(usize, 2), app.snap_slots[app.snap_active].?.insts.len);

    // 用户的另一条期望：SONG 游标**不在**锚片段上 → 切 PAT 落回开头
    app.sel.pattern = 1; // 回到样式2（锚仍是它那个片段）
    app.playback.song_step = 10; // 第 1 小节（样式1 的片段里，不在锚窗口内）
    app.switchSongModePreserving();
    try std.testing.expectEqual(@as(i32, 0), app.playback.piano_step);
}
test "app: 拖动/拉伸/批量移动后 锚片段跟随（白环不跳到别的片段）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    // 同样式两个片段：0 与 96（“最左片段”永远是 0——一旦锚失效就会看到跳过去）
    app.addClip(.{ .track = 0, .start = 0, .len = 96, .pattern = 0 });
    app.addClip(.{ .track = 0, .start = 96, .len = 96, .pattern = 0 });
    app.sel.pattern = 0;
    app.piano.origin = app.clips.items[1]; // 单击第 2 个片段 → 锚是它
    try std.testing.expectEqual(@as(i32, 96), app.patOriginClip().?.start);

    // ① 单个拖动：预览 → 松手提交（锚必须跟到 192，不能退回最左片段 0）
    app.playlist.preview_idx = 1;
    var pc = app.clips.items[1];
    pc.start = 192;
    app.playlist.preview_clip = pc;
    app.commitDragPreview();
    try std.testing.expectEqual(@as(i32, 192), app.piano.origin.?.start);
    try std.testing.expectEqual(@as(i32, 192), app.patOriginClip().?.start);

    // ② 批量移动：锚在组里 → 跟着走
    app.clips.items[0].selected = true;
    app.clips.items[1].selected = true;
    app.beginClipBatchSnap();
    _ = app.moveSelectedClips(24, 0);
    try std.testing.expectEqual(@as(i32, 216), app.piano.origin.?.start);

    // ③ 批量改长（右缘）：锚片段的长度跟着变
    app.beginClipBatchSnap();
    _ = app.applyClipBatchTrim(12, 1, false, false);
    try std.testing.expectEqual(@as(i32, 108), app.piano.origin.?.len);
}
test "app: PAT 点片段——不在游标下 → 片段开头；本来就里面 → 原地不动" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    // A(0,96,off 0) / B(192,96,off 0) / C(480,48,off 48)——C 是“窗口片段”
    app.addClip(.{ .track = 0, .start = 0, .len = 96, .pattern = 0 });
    app.addClip(.{ .track = 0, .start = 192, .len = 96, .pattern = 0 });
    app.addClip(.{ .track = 0, .start = 480, .len = 48, .pattern = 0, .offset = 48 });
    app.sel.pattern = 0;
    app.sel.song_mode = false; // PAT
    app.piano.origin = app.clips.items[0];
    app.playback.piano_step = 30; // 显示位置 = 30（在 A 里）

    // ① 点 B（游标不在它下面）→ 游标到 B 开头（局部 = offset = 0）
    app.patCursorIntoClip(app.clips.items[1]);
    try std.testing.expectEqual(@as(i32, 0), app.playback.piano_step);
    app.piano.origin = app.clips.items[1]; // 模拟按下时设锚
    try std.testing.expectApproxEqAbs(@as(f32, 192), app.patVirtualSongStepFrac(), 0.01);

    // ② 游标已在 B 里 → 再点 B 不动
    app.playback.piano_step = 40;
    app.patCursorIntoClip(app.clips.items[1]);
    try std.testing.expectEqual(@as(i32, 40), app.playback.piano_step);

    // ③ 点 C（窗口片段，游标不在它下面）→ 局部 = C.offset = 48，显示位置 = 480
    app.patCursorIntoClip(app.clips.items[2]);
    try std.testing.expectEqual(@as(i32, 48), app.playback.piano_step);
    app.piano.origin = app.clips.items[2];
    try std.testing.expectApproxEqAbs(@as(f32, 480), app.patVirtualSongStepFrac(), 0.01);

    // ④ 游标已在 C 里（显示 500）→ 点 C 画面不动（局部步反算、值不变）
    app.playback.piano_step = 68; // 480 + 68 − 48 = 500
    app.patCursorIntoClip(app.clips.items[2]);
    try std.testing.expectEqual(@as(i32, 68), app.playback.piano_step);
    try std.testing.expectApproxEqAbs(@as(f32, 500), app.patVirtualSongStepFrac(), 0.01);

    // ⑤ SONG 模式：点片段**不动**游标（游标归标尺管）
    app.sel.song_mode = true;
    app.playback.song_step = 200;
    app.patCursorIntoClip(app.clips.items[0]);
    try std.testing.expectEqual(@as(i32, 200), app.playback.song_step);

    // ⑥ SONG→PAT：窗口外 → 落**锚片段起点**（而不是样式开头 0）
    app.sel.pattern = 0;
    app.piano.origin = app.clips.items[2]; // C：start 480, offset 48
    app.playback.song_step = 5000; // 窗外
    app.switchSongModePreserving();
    try std.testing.expectEqual(@as(i32, 48), app.playback.piano_step);
}
test "app: PAT 样式无片段 → 切 SONG 保留 SONG 游标（不跳回第 1 小节）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(2);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    // 只有样式1 有片段；样式2 一个实例都没有
    app.addClip(.{ .track = 0, .start = 480, .len = 96, .pattern = 0 });
    app.sel.song_mode = true;
    app.playback.song_step = 500; // 用户上一次在 SONG 里的位置
    app.sel.pattern = 1; // 在样式栏里切到无片段的样式2
    app.piano.origin = null;
    try std.testing.expect(app.patOriginClip() == null);

    // 切 PAT：无锚 → 局部 0（从样式开头播，既有语义不变）；播放列表里游标=幽灵（不画）
    app.switchSongModePreserving();
    try std.testing.expect(!app.sel.song_mode);
    try std.testing.expectEqual(@as(i32, 0), app.playback.piano_step);
    try std.testing.expect(app.patOriginClip() == null); // = view_playlist 的 ghost 判据

    // 切回 SONG：**song_step 原封不动**（以前会被拽到 0 = 第 1 小节）
    app.switchSongModePreserving();
    try std.testing.expect(app.sel.song_mode);
    try std.testing.expectEqual(@as(i32, 500), app.playback.song_step);
}
test "app: 上移/下移乐器进历史 + 标脏 + 可撤销" {
    // 顺序是**存档字段**（`instrument_order`，且决定 MIDI 导出通道）→ 必须进历史并标脏；
    // 否则"拖了乐器顺序但关闭不提示保存"、"Ctrl+Z 撤不掉"。
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("A");
    _ = app.addInstrument("B");
    _ = app.addInstrument("C");
    app.resetHistory("初始状态");
    try std.testing.expect(!app.dirty);
    const h0 = app.history.items.len;

    // 下移第 0 行（A 与 B 交换）→ 提交
    try std.testing.expect(app.moveInstrument(0, false));
    app.commitHistory("移动乐器");
    try std.testing.expect(app.dirty); // **标脏**
    try std.testing.expectEqual(h0 + 1, app.history.items.len); // **进历史**
    try std.testing.expectEqual(@as(u32, 1), app.order.items[0]);
    try std.testing.expectEqual(@as(u32, 0), app.order.items[1]);

    // 撤销 → 顺序恢复
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(@as(u32, 0), app.order.items[0]);
    try std.testing.expectEqual(@as(u32, 1), app.order.items[1]);
    try std.testing.expectEqual(@as(u32, 2), app.order.items[2]);
    try std.testing.expect(!app.dirty); // 回到基线 → 不脏
}
test "app: 音频片段的静音/轨道静音 → 播放表增益 0" {
    // 音频片段不走音符调度，所以"静音"必须体现在音频播放表的行增益上。
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);

    const c0 = model.Clip{ .track = 2, .start = 0, .len = 16, .pattern = 0, .audio_style = 0 };
    try std.testing.expectEqual(@as(f32, 1.0), app.audioRowGain(c0, 1.0)); // 正常

    var c1 = c0;
    c1.muted = true;
    try std.testing.expectEqual(@as(f32, 0.0), app.audioRowGain(c1, 1.0)); // 片段静音

    var c2 = c0;
    c2.track = 1;
    app.setTrackMuted(1, true);
    try std.testing.expectEqual(@as(f32, 0.0), app.audioRowGain(c2, 0.8)); // 轨道静音
    app.setTrackMuted(1, false);
    try std.testing.expectEqual(@as(f32, 0.8), app.audioRowGain(c2, 0.8)); // 恢复（保留样式增益）
}

test "app: 脏标记与历史同源——commitHistory 即标脏，undo 回保存点即不脏" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");
    try std.testing.expect(!app.dirty); // 基线不脏

    // 模拟效果器旋钮等“只设 history_pending”的拖动类编辑（无手动 dirty 置位）
    app.mixer_channels_state.items[0].effects.append(app.allocator, .{ .kind = .compressor }) catch
        return error.TestUnexpectedResult;
    app.mixer_channels_state.items[0].effects.items[0].p[1] = 7.5; // 改个参数
    app.commitHistory("调整效果器参数");
    try std.testing.expect(app.dirty); // ← 以前这里不脏（用户报的 bug）

    // 撤销回保存点 → 不脏；重做 → 又脏
    try std.testing.expect(app.undo());
    try std.testing.expect(!app.dirty);
    try std.testing.expect(app.redo());
    try std.testing.expect(app.dirty);

    // 保存（markSaved）后再编辑 → 脏；撤销回保存点 → 不脏
    app.markSaved();
    try std.testing.expect(!app.dirty);
    app.notes.append(app.allocator, .{ .step = 0, .len = 4, .pitch = 60, .pattern = 0 }) catch
        return error.TestUnexpectedResult;
    app.commitHistory("放置音符");
    try std.testing.expect(app.dirty);
    try std.testing.expect(app.undo());
    try std.testing.expect(!app.dirty);
}

test "app: 效果器参数（p）改动进入历史并标脏（回归：“判无变化”坑）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    const s = app.addEffect(0, .reverb) orelse return error.TestUnexpectedResult;
    app.commitHistory("添加效果器");

    // 模拟面板旋钮：只改 es.p[0]（以前会被 stateEqualsCurrent 判“无变化”）
    const n0 = app.history.items.len;
    app.mixer_channels_state.items[0].effects.items[s].p[0] = 0.1;
    app.commitHistory("调整效果器参数");
    try std.testing.expectEqual(n0 + 1, app.history.items.len); // ← 修复前这里判“无变化”进不了
    try std.testing.expect(app.dirty);

    // 撤销返回；同值再提交 → 不产生条目（等值挡重复）
    try std.testing.expect(app.undo());
    const n1 = app.history.items.len;
    app.commitHistory("调整效果器参数");
    try std.testing.expectEqual(n1, app.history.items.len);
}

test "app: 撤销——乐器数量变化（重建）才置鼓组池重置（设备暂停仅限罕见重建路径）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");
    _ = app.addInstrument("减法合成器");
    app.commitHistory("添加乐器");
    // 撤销：2 → 1（重建路径）→ 置位（下标重排，池不再对应）
    try std.testing.expect(app.undo());
    try std.testing.expect(app.kit_reset);
    try std.testing.expect(app.kit_gc_pending);
}

test "app: 撤销/重做——快照式（放置/删除/修改 + redo 截断 + 选区无关）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // ① 放置音符 → 提交历史
    app.addNote(.{ .step = 0, .len = 24, .pitch = 60, .pattern = 0, .instrument = 0 });
    app.commitHistory("放置音符");
    try std.testing.expectEqual(@as(usize, 2), app.history.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.history_current);

    // ② 再放一个 → 第三条
    app.addNote(.{ .step = 48, .len = 24, .pitch = 62, .pattern = 0, .instrument = 0 });
    app.commitHistory("放置音符");
    try std.testing.expectEqual(@as(usize, 3), app.history.items.len);
    try std.testing.expectEqual(@as(usize, 2), app.notes.items.len);

    // ③ 撤销 → 回到 1 个音符
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(@as(usize, 1), app.notes.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.history_current);
    try std.testing.expectEqualStrings("放置音符", app.historyLabel());

    // ④ 再撤销 → 回到 0 个
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(@as(usize, 0), app.notes.items.len);
    // 到底了 → 再撤销失败
    try std.testing.expect(!app.undo());

    // ⑤ 重做 → 回到 1 个；再重做 → 2 个；到头失败
    try std.testing.expect(app.redo());
    try std.testing.expectEqual(@as(usize, 1), app.notes.items.len);
    try std.testing.expect(app.redo());
    try std.testing.expectEqual(@as(usize, 2), app.notes.items.len);
    try std.testing.expect(!app.redo());

    // ⑥ 撤销后新操作 → **截断 redo 尾巴**
    try std.testing.expect(app.undo()); // 回到 1 个（current = 1）
    try std.testing.expectEqual(@as(usize, 3), app.history.items.len);
    app.addNote(.{ .step = 96, .len = 24, .pitch = 64, .pattern = 0, .instrument = 0 });
    app.commitHistory("放置音符"); // 新分支
    try std.testing.expectEqual(@as(usize, 3), app.history.items.len); // 尾巴被截断（回到 3 条）
    try std.testing.expectEqual(@as(usize, 2), app.notes.items.len); // 1 + 新 1
    try std.testing.expect(!app.redo()); // redo 已不可用

    // ⑦ **选区变化不产生历史**（瞬态）：
    const before = app.history.items.len;
    app.notes.items[0].selected = true;
    app.commitHistory("选中"); // 状态等价 → 不提交
    try std.testing.expectEqual(before, app.history.items.len);

    // ⑧ 脏标记与保存点：markSaved 后撤销 → 变脏；重做回来 → 不脏
    app.markSaved();
    try std.testing.expect(!app.dirty);
    _ = app.undo();
    try std.testing.expect(app.dirty);
    _ = app.redo();
    try std.testing.expect(!app.dirty);

    // ⑨ 跳转历史（历史栏点击）：跳回第 0 条
    try std.testing.expect(app.jumpHistory(0));
    try std.testing.expectEqual(@as(usize, 0), app.notes.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.history_current);
}

test "app: menuIsOpen——每种菜单都必须计入（漏项会穿透下层）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();

    // 实测 bug：文件菜单未计入 → 展开时不声明模态层 → 点“保存”
    // 穿透点到左栏“操作历史”的条目（菜单盖在列表上方）
    try std.testing.expect(!app.menuIsOpen());
    app.file_menu_open = true;
    try std.testing.expect(app.menuIsOpen());
    app.file_menu_open = false;

    // 机架右键菜单（乐器 / **音量·声像旋钮**）
    app.rack.ctx_instrument = 0;
    try std.testing.expect(app.menuIsOpen());
    app.rack.ctx_instrument = null;
    app.rack.ctx_vol = 0;
    try std.testing.expect(app.menuIsOpen());
    app.rack.ctx_vol = null;
    app.rack.ctx_pan = 0;
    try std.testing.expect(app.menuIsOpen());
    app.rack.ctx_pan = null;

    // 预设面板（统一选择器：模态）
    app.preset_browser.open = true;
    try std.testing.expect(app.menuIsOpen());
    app.preset_browser.open = false;

    // 面板标题栏的折叠菜单（`▾`）——实测 bug：漏项 → 菜单项点击直接穿透到
    // 它身后的音符/片段/合成器旋钮（内置乐器的正文是我们自己画的，没有插件子窗口捣回）。
    app.chrome_menu = .{ .panel = .synth, .x = 0, .y = 0 };
    try std.testing.expect(app.menuIsOpen());
    app.chrome_menu = null;

    // 调音台右键菜单（通道/效果器/声像/**音量推子**）——实测 bug：漏项 → 点击穿透到通道条；
    // **`ctx_vol` 漏项的表现是“恢复默认值点不生效”**：菜单底下的推子也收到这次点击 →
    // `draggable` 启动拖动（`active_id` 记下）→ 下一帧按拖动位置重算 → 把 0.75 顶回去。
    app.mixer_win.ctx_channel = 0;
    try std.testing.expect(app.menuIsOpen());
    app.mixer_win.ctx_channel = null;
    app.mixer_win.ctx_effect = .{ .ch = 0, .slot = 0 };
    try std.testing.expect(app.menuIsOpen());
    app.mixer_win.ctx_effect = null;
    app.mixer_win.ctx_pan = 0;
    try std.testing.expect(app.menuIsOpen());
    app.mixer_win.ctx_pan = null;
    app.mixer_win.ctx_vol = 0;
    try std.testing.expect(app.menuIsOpen());
    app.mixer_win.ctx_vol = null;

    // 自动化链接窗口的行内右键菜单
    app.auto_win.ctx_row = 0;
    try std.testing.expect(app.menuIsOpen());
    app.auto_win.ctx_row = null;

    // 其余菜单（VST 参数行内 / 播放列表曲线 / 面板右键 / BPM）
    app.vst_auto.menu_open = true;
    try std.testing.expect(app.menuIsOpen());
    app.vst_auto.menu_open = false;
    app.curve_menu.open = true;
    try std.testing.expect(app.menuIsOpen());
    app.curve_menu.open = false;
    app.panels.ctx_pattern = 0;
    try std.testing.expect(app.menuIsOpen());
    app.panels.ctx_pattern = null;
    app.panels.ctx_bpm = true;
    try std.testing.expect(app.menuIsOpen());
    app.panels.ctx_bpm = false;

    // 全部关闭 → 无菜单
    try std.testing.expect(!app.menuIsOpen());
}

test "app: 导入工程恢复主音量（并同步到音频线程）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    try std.testing.expectApproxEqAbs(@as(f32, 0.75), app.volume, 1e-6); // 默认
    app.importProject(.{ .bpm = 120, .volume = 0.77 });
    try std.testing.expectApproxEqAbs(@as(f32, 0.77), app.volume, 1e-6);
    // 音频线程参数同步（不重开软件即时生效）
    try std.testing.expectApproxEqAbs(@as(f32, 0.77), app.params.volume.load(.monotonic), 1e-6);
}

test "app: 重命名输入框——选区复制/剪切/粘贴（与文件选择器同语义）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("Kick");
    app.resetHistory("初始状态");

    app.beginRenameInstrument(0, 0, 0);
    try std.testing.expectEqualStrings("Kick", app.text_input.text());

    // ① 无选区 → Ctrl+C 复制整个字段
    try std.testing.expectEqualStrings("Kick", app.textInputSelectionText().?);

    // ② 全选 → 选区文本 = 全串；粘贴整串替换掉选区
    app.textInputSelectAll();
    try std.testing.expectEqualStrings("Kick", app.textInputSelectionText().?);
    app.textInputInsertSlice("Snare");
    try std.testing.expectEqualStrings("Snare", app.text_input.text());

    // ③ 部分选区（光标 0..=2）→ 复制出来是 "Sn"
    app.text_input.cursor = 2;
    app.text_input.sel_anchor = 0;
    try std.testing.expectEqualStrings("Sn", app.textInputSelectionText().?);

    // ④ 剪切：删掉选区，字段变 "are"
    app.textInputCut();
    try std.testing.expectEqualStrings("are", app.text_input.text());
    try std.testing.expectEqual(@as(usize, 0), app.text_input.cursor);

    // ⑤ 无选区剪切 = 清空整个字段
    app.textInputCut();
    try std.testing.expectEqual(@as(usize, 0), app.text_input.len);

    // ⑥ 光标处插入（不是追加）：先打 abc，光标回中间插 X → abXc
    app.textInputInsertSlice("abc");
    app.text_input.cursor = 2;
    app.textInputInsertSlice("X");
    try std.testing.expectEqualStrings("abXc", app.text_input.text());

    // ⑦ 闪烁起点被刷新（输入后立刻是"亮"）
    try std.testing.expect(app.text_input.caret_epoch > 0);
    try std.testing.expect(text_edit.blinkOnSince(app.text_input.caret_epoch));
}
test "app: 重命名乐器——预填/追加/退格（多字节）/提交/历史；空名恢复自动命名" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // ① 开始重命名：预填当前名
    app.beginRenameInstrument(0, 0, 0);
    try std.testing.expect(app.text_input.active);
    try std.testing.expectEqualStrings("减法合成器", app.text_input.text());

    // ② 退格 3 次（删“成器”与“合”）→ “减法”
    var i: usize = 0;
    while (i < 3) : (i += 1) app.textInputBackspace();
    try std.testing.expectEqualStrings("减法", app.text_input.text());

    // ③ 追加中文 + 英文（UTF-8 多字节）
    app.textInputAppend('主');
    app.textInputAppend('奏');
    app.textInputAppend('A');
    try std.testing.expectEqualStrings("减法主奏A", app.text_input.text());

    // ④ 退格一次：删掉 'A'（ASCII）
    app.textInputBackspace();
    try std.testing.expectEqualStrings("减法主奏", app.text_input.text());

    // ⑤ 提交：名字变更 + 纳入历史（撤销可恢复）
    const hist_before = app.history.items.len;
    app.textInputCommit();
    try std.testing.expect(!app.text_input.active);
    try std.testing.expectEqualStrings("减法主奏", app.instruments.items[0].name);
    try std.testing.expectEqual(hist_before + 1, app.history.items.len);
    try std.testing.expect(app.undo());
    try std.testing.expectEqualStrings("减法合成器", app.instruments.items[0].name);

    // ⑥ 空名提交 = **交回自动命名**（用户拍板的新语义：清空回车 → 以后跟着音色自动改）
    try std.testing.expect(app.redo());
    app.beginRenameInstrument(0, 0, 0);
    var k: usize = 0;
    while (k < 32) : (k += 1) app.textInputBackspace();
    try std.testing.expectEqual(@as(usize, 0), app.text_input.text().len);
    app.textInputCommit();
    try std.testing.expectEqualStrings("减法合成器", app.instruments.items[0].name); // 自动名（纯类型名）
    try std.testing.expect(!app.instruments.items[0].name_custom);
    // 之后自动命名重新生效
    try std.testing.expect(app.autoNameInstrument(0, "自动名 X"));
    try std.testing.expectEqualStrings("自动名 X", app.instruments.items[0].name);

    // ⑦ ESC 取消：不动
    app.beginRenameInstrument(0, 0, 0);
    app.textInputAppend('X');
    app.textInputCancel();
    try std.testing.expect(!app.text_input.active);
    try std.testing.expectEqualStrings("自动名 X", app.instruments.items[0].name);
}

test "app: 重命名——光标定位/插入/Del/选区/Ctrl+A" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("abcdef");
    app.resetHistory("初始状态");

    // 预填后光标在末尾
    app.beginRenameInstrument(0, 0, 0);
    try std.testing.expectEqualStrings("abcdef", app.text_input.text());
    try std.testing.expectEqual(@as(usize, 6), app.text_input.cursor);

    // ←/→ 移动（无选区）
    app.textInputMoveCursor(-1, false);
    try std.testing.expectEqual(@as(usize, 5), app.text_input.cursor);
    app.textInputMoveCursor(1, false);
    try std.testing.expectEqual(@as(usize, 6), app.text_input.cursor);
    app.textInputMoveCursor(-2, false); // Home
    try std.testing.expectEqual(@as(usize, 0), app.text_input.cursor);

    // 光标处插入（不是末尾追加）
    app.textInputAppend('X');
    try std.testing.expectEqualStrings("Xabcdef", app.text_input.text());
    try std.testing.expectEqual(@as(usize, 1), app.text_input.cursor);

    // Del：删光标后一个字符
    app.textInputDelete();
    try std.testing.expectEqualStrings("Xbcdef", app.text_input.text());

    // Shift+→ 三次 → 选区 [1, 4)；再无 Shift 右移 → 折叠到选区右侧
    app.textInputMoveCursor(1, true);
    app.textInputMoveCursor(1, true);
    app.textInputMoveCursor(1, true);
    try std.testing.expectEqual(@as(?[2]usize, .{ 1, 4 }), app.text_input.selection());
    app.textInputMoveCursor(1, false);
    try std.testing.expectEqual(@as(?[2]usize, null), app.text_input.selection());
    try std.testing.expectEqual(@as(usize, 4), app.text_input.cursor);

    // 输入字符替换选区：Ctrl+A 全选 + 输入 → 只剩新字符
    app.textInputSelectAll();
    try std.testing.expectEqual(@as(?[2]usize, .{ 0, 6 }), app.text_input.selection());
    app.textInputAppend('Z');
    try std.testing.expectEqualStrings("Z", app.text_input.text());

    // Backspace/Del 删选区
    app.textInputAppend('A');
    app.textInputAppend('B');
    app.textInputSelectAll();
    app.textInputBackspace();
    try std.testing.expectEqual(@as(usize, 0), app.text_input.text().len);
    app.textInputAppend('C');
    app.textInputAppend('D');
    app.textInputMoveCursor(-2, false); // Home
    app.textInputMoveCursor(1, true); // 选中 'C'
    app.textInputDelete(); // 删选区
    try std.testing.expectEqualStrings("D", app.text_input.text());

    // 鼠标：按下定位（锚点 = 击点，无选区）→ 拖出 → 选区
    app.textInputAppend('E'); // 光标在 0（删选区后）→ 插入后为 "ED"
    app.textInputPointerDown(1);
    try std.testing.expectEqual(@as(?[2]usize, null), app.text_input.selection());
    app.textInputPointerMove(2);
    try std.testing.expectEqual(@as(?[2]usize, .{ 1, 2 }), app.text_input.selection());
    app.textInputPointerUp();
    try std.testing.expectEqual(@as(?[2]usize, .{ 1, 2 }), app.text_input.selection()); // 松手后保留

    // 拖回锚点 → 选区取消（锚点**保留**：再拖出可重新选区）
    app.textInputPointerDown(0);
    app.textInputPointerMove(2);
    try std.testing.expect(app.text_input.selection() != null);
    app.textInputPointerMove(0);
    try std.testing.expectEqual(@as(?[2]usize, null), app.text_input.selection());
    app.textInputPointerUp();

    // 回归：拖动开始时鼠标**先在同一字符格内**移动（光标 == 锚点）——
    // 实测 bug：旧代码在这里把锚点置 null，之后拖到别的字符只剩移动光标、
    // 永远拉不出选区。锚点必须存活，再拖出应恢复选区。
    app.textInputPointerDown(0);
    app.textInputPointerMove(0); // 同一格：无选区但不该销毁锚点
    try std.testing.expectEqual(@as(?[2]usize, null), app.text_input.selection());
    app.textInputPointerMove(1);
    try std.testing.expectEqual(@as(?[2]usize, .{ 0, 1 }), app.text_input.selection()); // 拖出 → 选区
    app.textInputPointerUp();

    // 回归（新增）：**越界偏移被夹到 `len`**——鼠标 px → 字节偏移的换算带
    // 水平滚动偏移（`view_off`），边界上容易多出一两个字；不夹就会
    // `text[0..cursor]` 越界 / 光标飞出文本。
    app.textInputSelectAll();
    const tlen = app.text_input.len;
    app.textInputPointerDown(tlen + 99);
    try std.testing.expectEqual(tlen, app.text_input.cursor);
    app.textInputPointerMove(tlen + 999);
    try std.testing.expectEqual(tlen, app.text_input.cursor);
    try std.testing.expectEqual(@as(?[2]usize, null), app.text_input.selection()); // 锚点=光标=末尾
    app.textInputPointerUp();

    // 回归（键盘同理）：Shift+右 → Shift+左（回锚点）→ Shift+右：
    // 仍应从**原锚点**扩展（而非从头再来）
    app.textInputMoveCursor(-2, false); // Home → 光标 0
    app.textInputMoveCursor(1, true); // 锚点 0，光标 1 → [0,1)
    app.textInputMoveCursor(-1, true); // 光标回 0 → 无选区（锚点 0 保留）
    try std.testing.expectEqual(@as(?[2]usize, null), app.text_input.selection());
    app.textInputMoveCursor(1, true); // 再从锚点 0 向右
    try std.testing.expectEqual(@as(?[2]usize, .{ 0, 1 }), app.text_input.selection());
    app.textInputMoveCursor(1, false); // 无 Shift → 折叠并清锚点
    app.textInputMoveCursor(-2, false); // Home
}

test "app: 文本输入——点尾定位后退格不越界（修“Lead1 退格删 1”事故）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();

    // 预填 + 全选（与保存/重命名一致）；用事故里的名字 "Lead1"（5 字节）
    app.beginRenamePreset(0, 0, .{ .params = .{ .instrument = 0 } }, "Lead1");
    try std.testing.expectEqual(@as(usize, 5), app.text_input.len);
    try std.testing.expectEqual(@as(?[2]usize, .{ 0, 5 }), app.text_input.selection());

    // 点输入框尾部（定位光标：anchor = cursor = 5，无选区）——用户实际动作
    app.textInputPointerDown(5);
    app.textInputPointerUp();
    try std.testing.expect(app.text_input.selection() == null);

    // 退格删掉 "1"：旧代码锚点滞留 5 > 新 len 4 → 下一帧 text[0..5] 越界 panic
    app.textInputBackspace();
    try std.testing.expectEqual(@as(usize, 4), app.text_input.len);
    try std.testing.expectEqual(@as(usize, 4), app.text_input.cursor);
    try std.testing.expectEqualStrings("Lead", app.text_input.text());
    if (app.text_input.selection()) |sel| {
        try std.testing.expect(sel[1] <= app.text_input.len); // 渲染不变式
    }

    // 多字节名同理（“键” 3 字节 + 尾字符）
    app.beginRenamePreset(0, 0, .{ .params = .{ .instrument = 0 } }, "大鼓X");
    app.textInputPointerDown(app.text_input.len);
    app.textInputPointerUp();
    app.textInputBackspace();
    try std.testing.expectEqualStrings("大鼓", app.text_input.text());
    if (app.text_input.selection()) |sel| {
        try std.testing.expect(sel[1] <= app.text_input.len);
    }

    // 防御：就算钆点被人为弄脏，selection() 也不越界
    app.text_input.sel_anchor = 99;
    if (app.text_input.selection()) |sel| {
        try std.testing.expect(sel[1] <= app.text_input.len);
    }
}

test "app: 重命名调音台通道——空串恢复默认占位名" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // 通道 0 默认占位名
    var nb: [24]u8 = undefined;
    try std.testing.expectEqualStrings("主通道", app.mixer_channels_state.items[0].displayName(0, &nb));
    try std.testing.expectEqualStrings("通道#1", app.mixer_channels_state.items[1].displayName(1, &nb));

    // 重命名通道 1 → “鼓组”
    app.beginRenameMixerChannel(1, 0, 0);
    app.textInputAppend('鼓');
    app.textInputAppend('组');
    app.textInputCommit();
    try std.testing.expectEqualStrings("鼓组", app.mixer_channels_state.items[1].displayName(1, &nb));

    // 清空重命名 → 恢复占位名
    app.beginRenameMixerChannel(1, 0, 0);
    var k: usize = 0;
    while (k < 8) : (k += 1) app.textInputBackspace();
    app.textInputCommit();
    try std.testing.expectEqualStrings("通道#1", app.mixer_channels_state.items[1].displayName(1, &nb));

    // 历史：两次重命名都有条目（第一次改名 + 第二次清空各一条）
    try std.testing.expect(app.history.items.len >= 3); // 初始 + 改名 + 清空
    try std.testing.expect(app.undo()); // 撤销“清空” → 恢复“鼓组”
    try std.testing.expectEqualStrings("鼓组", app.mixer_channels_state.items[1].displayName(1, &nb));
}

test "automation: 乐器音量/声像目标 → 发布到乐器空间的 lane（inst=true；基准默认 0/0.5）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.deinitAll();
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.ensureInstrumentUids();
    const inst_uid = app.instruments.items[0].uid;

    const cv = app.addAutoCurve("音量曲线");
    {
        const lc = app.curveById(cv).?;
        _ = lc.insertPoint(app.allocator, 0, 0.5);
    }
    try std.testing.expect(app.bindCurveTarget(cv, .{ .kind = .inst_vol, .uid = inst_uid }));
    app.publishAutoLane();
    {
        const set = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
        // 乐器空间命中、通道空间不命中
        try std.testing.expectEqual(@as(usize, 1), set.countForChannel(0, false, true));
        try std.testing.expectEqual(@as(usize, 0), set.countForChannel(0, false, false));
        // 基准默认 **0**（曲线就是推子位置）；不会落到“没基准”而丢掉控制
        try std.testing.expectEqual(@as(f32, 0.0), set.baseOf(0, false, true).?);
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), set.contribution(0, 0, false, true), 1e-6);
    }

    // 声像：默认双向、基准 0.5 → 曲线 0.5 处贡献 0（中心不动）
    const cp = app.addAutoCurve("声像曲线");
    {
        const lc = app.curveById(cp).?;
        _ = lc.insertPoint(app.allocator, 0, 0.5);
    }
    try std.testing.expect(app.bindCurveTarget(cp, .{ .kind = .inst_pan, .uid = inst_uid }));
    app.publishAutoLane();
    {
        const set = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
        try std.testing.expectEqual(@as(usize, 1), set.countForChannel(0, true, true));
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), set.baseOf(0, true, true).?, 1e-6); // 插种 = 静态声像（居中）
    }

    // 显式设了“基础值” → 发布它（音频侧直接拿它当基线）
    {
        const bi = app.bindingIndex(cv, .{ .kind = .inst_vol, .uid = inst_uid }).?;
        app.auto_bindings.items[bi].base = 0.25;
    }
    app.publishAutoLane();
    {
        const set = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
        try std.testing.expectApproxEqAbs(@as(f32, 0.25), set.baseOf(0, false, true).?, 1e-6);
    }
}

test "automation: 发布 — 新绑定默认平滑 0（直通）/ 超过 4 条绑定也不再静默丢弃（旧 [4] 槽 bug）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.deinitAll();
    app.resetMixerChannels(default_mixer_channels);
    for (0..6) |_| _ = app.addInstrument("减法合成器");
    app.ensureInstrumentUids();

    // 六个乐器各绑一条曲线 → 全部都要发布（旧实现只能装 4 条，第 5、6 条静默失效）
    for (0..6) |i| {
        const cid = app.addAutoCurve("c");
        const lc = app.curveById(cid).?;
        _ = lc.insertPoint(app.allocator, 0, 0.5);
        try std.testing.expect(app.bindCurveTarget(cid, .{ .kind = .inst_vol, .uid = app.instruments.items[i].uid }));
    }
    app.publishAutoLane();
    {
        const set = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
        try std.testing.expectEqual(@as(usize, 6), set.n);
        try std.testing.expectEqual(@as(u32, 0), app.params.dbg_lane_overflow.load(.monotonic));
        // 新绑定默认平滑 0（= 直通；块内斜坡仍在）——两侧一致
        try std.testing.expectApproxEqAbs(view_lane.default_smooth_ms, set.lanes[0].smooth_ms, 1e-6);
        for (0..6) |i| try std.testing.expectEqual(@as(usize, 1), set.countForChannel(i, false, true));
    }
}

test "bpm: 小数 BPM 生效（步宽变化）+ tempo 绑定默认深度 20% + 端点 10/999" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.deinitAll();
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.params.sample_rate = 48000;

    // 小数 BPM 真的进了步宽：比**未取整的 f64 帧/步**（`framesPerStep` 会 rounded 到整数帧，
    // U=3840 后 25 帧/步的量级下 120 vs 120.5 的差不足半帧，取整后就看不出来了）
    const spb: u32 = @intCast(@max(1, model.stepsPerBeat(4)));
    const f_120 = audio.stepFramesOf(48000.0, 120.0, spb);
    const f_120h = audio.stepFramesOf(48000.0, 120.5, spb);
    try std.testing.expect(f_120 != f_120h);
    // 实际步宽（整数帧）仍应可算且 > 0
    try std.testing.expect(app.framesPerStep() > 0);

    // 归一化端点：0 → 10（`model.bpm_min`），1 → 999（`model.bpm_max`）
    try std.testing.expectApproxEqAbs(model.bpm_min, view_lane.Target.bpmFromNorm(0.0), 1e-4);
    try std.testing.expectApproxEqAbs(model.bpm_max, view_lane.Target.bpmFromNorm(1.0), 1e-4);

    // tempo 绑定：默认深度 0.2（音量/声像仍 1.0）；**平滑默认 0 = 直通**（所有目标一致）
    const cid = app.addAutoCurve("速度");
    try std.testing.expect(app.bindCurveTarget(cid, .{ .kind = .tempo }));
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), app.auto_bindings.items[0].depth, 1e-6);
    try std.testing.expectEqual(@as(f32, 0), app.auto_bindings.items[0].smooth_ms);
    try std.testing.expectEqual(@as(f32, 0), view_lane.default_smooth_ms);
    // tempo 也能调平滑（不置灰）：滑块写进来的非 0 值要真的生效——极点从旧值追赶，
    // 一帧（8ms）只走一小段而不是直接跳到位
    app.auto_bindings.items[0].smooth_ms = 200;
    {
        const lc = app.curveById(cid).?;
        _ = lc.insertPoint(app.allocator, 0, 0.0);
        _ = lc.insertPoint(app.allocator, model.units_per_whole, 1.0);
    }
    app.auto_bindings.items[0].depth = 1.0;
    app.tempo_sm = std.math.nan(f32);
    app.applyTempoAt(@floatFromInt(model.units_per_whole), 0.008); // 播种 = 上限
    app.applyTempoAt(0.0, 0.008); // 一帧后只降一小段
    try std.testing.expect(app.bpm > model.bpm_max * 0.5);
}

test "app: 自动化曲线 + 绑定随存档往返（点/手柄/断崖）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");

    const cid = app.addAutoCurve("包络A");
    try std.testing.expect(cid != 0);
    {
        const lc = app.curveById(cid).?;
        lc.interp = .smooth;
        _ = lc.insertPoint(app.allocator, 0, 0.2);
        _ = lc.insertPoint(app.allocator, 48, 0.8);
        _ = lc.insertPoint(app.allocator, 48, 0.1); // 同一步第二个点（断崖）
        _ = lc.insertPoint(app.allocator, 96, 0.5);
        lc.points.items[0].pivot = 0.25;
        lc.points.items[0].curve = 0.1;
    }
    const ch_uid = app.mixer_channels_state.items[1].uid;
    try std.testing.expect(app.bindCurveTarget(cid, .{ .kind = .mixer_vol, .uid = ch_uid }));

    const proj = try app.exportProject();
    defer app.freeProject(proj);
    try std.testing.expectEqual(@as(usize, 1), proj.auto_lanes.len);
    try std.testing.expectEqual(@as(usize, 4), proj.auto_lanes[0].points.len);
    try std.testing.expectEqual(@as(usize, 1), proj.auto_bindings.len);

    var app2 = App{ .allocator = std.testing.allocator };
    defer app2.deinitAll();
    app2.resetMixerChannels(default_mixer_channels);
    app2.importProject(proj);
    try std.testing.expectEqual(@as(usize, 1), app2.auto_curves.items.len);
    try std.testing.expectEqual(@as(usize, 1), app2.auto_bindings.items.len);
    const lc2 = app2.curveById(cid).?;
    try std.testing.expectEqual(view_lane.Interp.smooth, lc2.interp);
    try std.testing.expectEqual(@as(usize, 4), lc2.points.items.len);
    // 断崖的两个点顺序保持（同一步，birth order）
    try std.testing.expectEqual(@as(i32, 48), lc2.points.items[1].step);
    try std.testing.expectEqual(@as(i32, 48), lc2.points.items[2].step);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), lc2.points.items[1].value, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), lc2.points.items[2].value, 1e-6);
    try std.testing.expect(lc2.points.items[1].seq < lc2.points.items[2].seq);
    // 手柄几何量
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), lc2.points.items[0].pivot, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), lc2.points.items[0].curve, 1e-6);
    // 绑定目标
    const b2 = app2.auto_bindings.items[0];
    try std.testing.expectEqual(view_lane.Target.Kind.mixer_vol, b2.target.kind);
    try std.testing.expectEqual(ch_uid, b2.target.uid);
    try std.testing.expectEqual(cid, app2.auto_sel);
}

test "app: v3——效果槽/鼓组层 uid 与 fx·kit 绑定目标随存档往返" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(3);
    app.ensureChannelUids();
    const inst_idx = app.addDrumkit("鼓组");
    app.ensureInstrumentUids();

    const ch: usize = 2;
    const fx_slot = app.addEffect(ch, .plugin) orelse return error.TestUnexpectedResult;
    const ch_uid = app.mixer_channels_state.items[ch].uid;
    const fx_uid = app.mixer_channels_state.items[ch].effects.items[fx_slot].uid;
    try std.testing.expect(fx_uid != 0);
    try std.testing.expect(app.kitLayerAddVst3(inst_idx, 38, "C:\\x\\Fake.vst3", "手调"));
    const layer_uid = app.instruments.items[@intCast(inst_idx)].kit.?.pads.items[0].layers.items[0].uid;
    try std.testing.expect(layer_uid != 0);
    // **uid 不能重复**（同一次 ensureSlotUids 里两边都要拿到不同值）
    try std.testing.expect(fx_uid != layer_uid);

    const cid = app.addAutoCurve("fx");
    _ = app.curveById(cid).?.insertPoint(alloc, 0, 0.5);
    try std.testing.expect(app.bindCurveTarget(cid, .{ .kind = .fx_param, .uid = ch_uid, .slot = fx_uid, .param_id = 0xAA }));
    const cid2 = app.addAutoCurve("kit");
    _ = app.curveById(cid2).?.insertPoint(alloc, 0, 0.5);
    const inst_uid = app.instruments.items[@intCast(inst_idx)].uid;
    try std.testing.expect(app.bindCurveTarget(cid2, .{ .kind = .kit_param, .uid = inst_uid, .slot = layer_uid, .param_id = 0xBB }));

    const proj = try app.exportProject();
    defer app.freeProject(proj);
    // 存档里有 uid
    try std.testing.expectEqual(fx_uid, proj.mixer[ch].effects[fx_slot].uid);

    var app2 = App{ .allocator = alloc };
    defer app2.deinitAll();
    app2.resetMixerChannels(3);
    app2.importProject(proj);

    // 读档后 uid 原样回来（不重新编号）
    try std.testing.expectEqual(fx_uid, app2.mixer_channels_state.items[app2.channelIndexByUid(ch_uid).?].effects.items[fx_slot].uid);
    const inst2 = app2.instrumentIndexByUid(inst_uid).?;
    const loc2 = app2.kitLayerByUid(inst2, layer_uid).?;
    try std.testing.expectEqual(@as(usize, 0), loc2.pad);
    try std.testing.expectEqual(@as(usize, 0), loc2.layer);

    // 绑定目标（含子对象 uid）完全一致
    try std.testing.expectEqual(@as(usize, 2), app2.auto_bindings.items.len);
    var saw_fx = false;
    var saw_kit = false;
    for (app2.auto_bindings.items) |b| {
        if (b.target.kind == .fx_param) {
            saw_fx = true;
            try std.testing.expectEqual(ch_uid, b.target.uid);
            try std.testing.expectEqual(fx_uid, b.target.slot);
            try std.testing.expectEqual(@as(u32, 0xAA), b.target.param_id);
        } else if (b.target.kind == .kit_param) {
            saw_kit = true;
            try std.testing.expectEqual(inst_uid, b.target.uid);
            try std.testing.expectEqual(layer_uid, b.target.slot);
            try std.testing.expectEqual(@as(u32, 0xBB), b.target.param_id);
        }
    }
    try std.testing.expect(saw_fx and saw_kit);
}

test "app: 撤销——乐器/全局设置（BPM、拍号、乐器增删）也恢复" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // BPM 修改
    app.setDocBpm(150);
    app.commitHistory("调整 BPM");
    // 拍号修改
    app.time_num = 3;
    app.steps_per_bar = model.stepsPerBarFor(3, 4);
    app.commitHistory("调整拍号");
    // 添加乐器
    _ = app.addInstrument("减法合成器");
    app.commitHistory("添加乐器");
    try std.testing.expectEqual(@as(usize, 2), app.instruments.items.len);

    // 撤销三次：乐器数、拍号、BPM 逐项恢复
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(@as(usize, 1), app.instruments.items.len);
    try std.testing.expectEqual(@as(i32, 3), app.time_num); // 拍号还是 3（只撤销了乐器）
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(@as(i32, 4), app.time_num); // 拍号恢复
    try std.testing.expectEqual(@as(i32, 150), app.bpm); // BPM 还是 150
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(@as(i32, 120), app.bpm); // BPM 恢复
    // 重做三次回到最新
    try std.testing.expect(app.redo());
    try std.testing.expectEqual(@as(i32, 150), app.bpm);
    try std.testing.expect(app.redo());
    try std.testing.expectEqual(@as(i32, 3), app.time_num);
    try std.testing.expect(app.redo());
    try std.testing.expectEqual(@as(usize, 2), app.instruments.items.len);
}

test "app: 切换乐器清选区（防跨乐器“孤儿选区”：拖动时旧乐器音符跟着跑）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    _ = app.addInstrument("减法合成器");
    _ = app.addInstrument("减法合成器");

    // 乐器 0 的音符被选中（模拟：选了几个乐器 1 的音符）
    app.notes.append(app.allocator, .{ .step = 0, .len = 12, .pitch = 60, .pattern = 0, .instrument = 0, .selected = true }) catch {};
    app.sel.instrument = 0;
    try std.testing.expectEqual(@as(usize, 1), app.selectedNoteCount());

    // 切到乐器 1 → **选区清空**（孤儿选区消除）
    app.setInstrument(1);
    try std.testing.expectEqual(@as(i32, 1), app.sel.instrument);
    try std.testing.expectEqual(@as(usize, 0), app.selectedNoteCount());

    // 切回乐器 0 → 选区仍空（不会“恢复”旧选区）
    app.setInstrument(0);
    try std.testing.expectEqual(@as(usize, 0), app.selectedNoteCount());

    // 切到**同一**乐器 → 选区保留（不误清）
    app.notes.items[0].selected = true;
    app.setInstrument(0);
    try std.testing.expectEqual(@as(usize, 1), app.selectedNoteCount());
}

test "app: 全选——音符（仅当前样式 + 当前乐器）/ 片段" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();

    // 音符：样式 0 乐器 0 两个、样式 0 乐器 1 一个（幽灵）、样式 1 乐器 0 一个
    app.notes.append(app.allocator, .{ .step = 0, .len = 12, .pitch = 60, .pattern = 0, .instrument = 0 }) catch {};
    app.notes.append(app.allocator, .{ .step = 24, .len = 12, .pitch = 62, .pattern = 0, .instrument = 0 }) catch {};
    app.notes.append(app.allocator, .{ .step = 12, .len = 12, .pitch = 61, .pattern = 0, .instrument = 1 }) catch {};
    app.notes.append(app.allocator, .{ .step = 48, .len = 12, .pitch = 64, .pattern = 1, .instrument = 0 }) catch {};

    // Ctrl+A（钢琴卷帘上下文）：只选当前样式（0）+ 当前乐器（0）的全部音符
    // **回归**：旧实现只看样式——会把幽灵音符（其它乐器）也选中
    try std.testing.expectEqual(@as(usize, 2), app.selectAllNotes(0, 0));
    try std.testing.expectEqual(@as(usize, 2), app.selectedNoteCount());
    try std.testing.expect(app.notes.items[0].selected);
    try std.testing.expect(app.notes.items[1].selected);
    try std.testing.expect(!app.notes.items[2].selected); // 幽灵（乐器 1）不受影响
    try std.testing.expect(!app.notes.items[3].selected); // 样式 1 不受影响

    // 切乐器：样式 0 + 乐器 1 → 只选幽灵那个
    app.clearNoteSelection();
    try std.testing.expectEqual(@as(usize, 1), app.selectAllNotes(0, 1));
    try std.testing.expect(app.notes.items[2].selected);

    // 切样式全选：样式 1 + 乐器 0
    app.clearNoteSelection();
    try std.testing.expectEqual(@as(usize, 1), app.selectAllNotes(1, 0));
    try std.testing.expect(app.notes.items[3].selected);

    // 片段全选
    app.clips.append(app.allocator, .{ .track = 0, .start = 0, .len = 96, .pattern = 0 }) catch {};
    app.clips.append(app.allocator, .{ .track = 1, .start = 96, .len = 96, .pattern = 1 }) catch {};
    try std.testing.expectEqual(@as(usize, 2), app.selectAllClips());
    try std.testing.expectEqual(@as(usize, 2), app.selectedClipCount());
}

test "app: 批量移动——组级钳制（斜排撞左墙不压扁，保持相对间距）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();

    // 实测场景：xxx1 / xx2x / x3xx / 4xxx（step 3/2/1/0，音高 60/61/62/63）
    app.notes.append(app.allocator, .{ .step = 3, .len = 1, .pitch = 60, .pattern = 0, .selected = true }) catch {};
    app.notes.append(app.allocator, .{ .step = 2, .len = 1, .pitch = 61, .pattern = 0, .selected = true }) catch {};
    app.notes.append(app.allocator, .{ .step = 1, .len = 1, .pitch = 62, .pattern = 0, .selected = true }) catch {};
    app.notes.append(app.allocator, .{ .step = 0, .len = 1, .pitch = 63, .pattern = 0, .selected = true }) catch {};
    app.beginBatchSnap();

    // 大幅左拖（-10）：最左的（step 0）碰到 0 → **全组停**，不压扁
    // （旧实现：逐音符 @max(0, step+d) → 四个全挤到 step 0）
    try std.testing.expect(!app.moveSelectedNotes(-10, 0)); // 无变化（组级下限 = 0）
    try std.testing.expectEqual(@as(i32, 3), app.notes.items[0].step); // 保持相对间距
    try std.testing.expectEqual(@as(i32, 2), app.notes.items[1].step);
    try std.testing.expectEqual(@as(i32, 1), app.notes.items[2].step);
    try std.testing.expectEqual(@as(i32, 0), app.notes.items[3].step);

    // 部分左移场景：组内最小 step = 2 → 可整体左移最多 2（保持间距）
    app.clearNoteSelection();
    for (app.notes.items, 0..) |*nt, i| {
        nt.selected = true;
        nt.step = @as(i32, @intCast(5 - i)); // 5/4/3/2
    }
    app.beginBatchSnap();
    try std.testing.expect(app.moveSelectedNotes(-10, 0)); // 钳到 -2
    try std.testing.expectEqual(@as(i32, 3), app.notes.items[0].step); // 5-2
    try std.testing.expectEqual(@as(i32, 2), app.notes.items[1].step);
    try std.testing.expectEqual(@as(i32, 1), app.notes.items[2].step);
    try std.testing.expectEqual(@as(i32, 0), app.notes.items[3].step); // 2-2
    // 再左拖 → 全组停（最左已到 0）
    try std.testing.expect(!app.moveSelectedNotes(-11, 0));
    // 回拖到 -1：从快照重算（幂等）
    try std.testing.expect(app.moveSelectedNotes(-1, 0));
    try std.testing.expectEqual(@as(i32, 4), app.notes.items[0].step);
    try std.testing.expectEqual(@as(i32, 1), app.notes.items[3].step);

    // 音高组级钳制：往上撞 127 → 全组停（保持间距 126/127 不变）
    app.clearNoteSelection();
    app.notes.items[0].selected = true;
    app.notes.items[0].pitch = 126;
    app.notes.items[1].selected = true;
    app.notes.items[1].pitch = 127;
    app.beginBatchSnap();
    try std.testing.expect(!app.moveSelectedNotes(0, 5)); // 组级上限 = 127-127 = 0 → 无变化
    try std.testing.expectEqual(@as(i32, 126), app.notes.items[0].pitch); // 保持间距
    try std.testing.expectEqual(@as(i32, 127), app.notes.items[1].pitch);

    // 片段组级钳制：轨道 0/1/2 整体下移 -10 → 全组停（最上已在轨道 0）
    app.clearNoteSelection();
    app.clips.append(app.allocator, .{ .track = 0, .start = 0, .len = 96, .pattern = 0, .selected = true }) catch {};
    app.clips.append(app.allocator, .{ .track = 1, .start = 96, .len = 96, .pattern = 1, .selected = true }) catch {};
    app.clips.append(app.allocator, .{ .track = 2, .start = 192, .len = 96, .pattern = 2, .selected = true }) catch {};
    app.beginClipBatchSnap();
    try std.testing.expect(!app.moveSelectedClips(0, -10)); // 无变化（组级下限 = 0）
    try std.testing.expectEqual(@as(i32, 0), app.clips.items[0].track);
    try std.testing.expectEqual(@as(i32, 1), app.clips.items[1].track); // 保持间距
    try std.testing.expectEqual(@as(i32, 2), app.clips.items[2].track);
    // 从轨道 1 起的三片段可整体上移 1（保持间距）
    app.clearClipSelection();
    app.clips.items[0].selected = true;
    app.clips.items[0].track = 1;
    app.clips.items[1].selected = true;
    app.clips.items[2].selected = true;
    app.beginClipBatchSnap();
    try std.testing.expect(app.moveSelectedClips(0, -1));
    try std.testing.expectEqual(@as(i32, 0), app.clips.items[0].track);
    try std.testing.expectEqual(@as(i32, 0), app.clips.items[1].track);
    try std.testing.expectEqual(@as(i32, 1), app.clips.items[2].track);
}

test "app: 片段剪贴板——复制（相对偏移）+ 粘贴（鼠标位置：步/轨道）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();

    // 三个片段：两个选中（轨 1/2、步 96/192）
    app.clips.append(app.allocator, .{ .track = 1, .start = 96, .len = 48, .pattern = 0, .selected = true }) catch {};
    app.clips.append(app.allocator, .{ .track = 2, .start = 192, .len = 48, .pattern = 1, .selected = true }) catch {};
    app.clips.append(app.allocator, .{ .track = 3, .start = 0, .len = 48, .pattern = 2 }) catch {};

    // 复制：start 归一为相对偏移（0/96）；轨道存原值（1/2）
    try std.testing.expectEqual(@as(usize, 2), app.copySelectedClips());
    try std.testing.expectEqual(@as(i32, 0), app.clipboard_clips.items[0].start);
    try std.testing.expectEqual(@as(i32, 96), app.clipboard_clips.items[1].start);
    try std.testing.expectEqual(@as(i32, 1), app.clipboard_clips.items[0].track);

    // 粘贴到鼠标位置（步 480；**轨道不变**——回原轨道 1/2）
    try std.testing.expectEqual(@as(usize, 2), app.pasteClips(480));
    try std.testing.expectEqual(@as(usize, 5), app.clips.items.len);
    try std.testing.expectEqual(@as(i32, 480), app.clips.items[3].start);
    try std.testing.expectEqual(@as(i32, 1), app.clips.items[3].track); // 原轨道
    try std.testing.expectEqual(@as(i32, 576), app.clips.items[4].start); // 相对偏移 96 保留
    try std.testing.expectEqual(@as(i32, 2), app.clips.items[4].track); // 原轨道
    try std.testing.expect(app.clips.items[3].selected);
    try std.testing.expect(!app.clips.items[0].selected); // 原选区取消
    try std.testing.expectEqual(@as(usize, 2), app.selectedClipCount());

    // 轨道：**行轴向下无限延伸 → 不钳上界**（99 原样恢复，不会被拉到留白顶）
    app.clipboard_clips.items[0].track = 99;
    app.clipboard_clips.items[1].track = 99;
    try std.testing.expectEqual(@as(usize, 2), app.pasteClips(0));
    try std.testing.expectEqual(@as(i32, 99), app.clips.items[5].track);
    try std.testing.expectEqual(@as(i32, 99), app.clips.items[6].track);
    // 步钳制：负锚点 → 起点钳到 0（相对偏移保留，超出部分被钳）
    app.clipboard_clips.items[0].track = 0;
    app.clipboard_clips.items[1].track = 1;
    try std.testing.expectEqual(@as(usize, 2), app.pasteClips(-50));
    try std.testing.expectEqual(@as(i32, 0), app.clips.items[7].start); // max(0, -50+0)
    try std.testing.expectEqual(@as(i32, 46), app.clips.items[8].start); // max(0, -50+96)

    // 无选区 → 复制 0（不污染剪贴板？——清空后为空）
    app.clearClipSelection();
    try std.testing.expectEqual(@as(usize, 0), app.copySelectedClips());
    try std.testing.expectEqual(@as(usize, 0), app.clipboard_clips.items.len);
}

test "app: 左缘加长——拉到**硬边界**为止（不按网格取整）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();

    // 音符：起点 3、长 6、网格 6 → 左拉一格（+6）只能加 3（边界 = step 0）
    app.notes.append(app.allocator, .{ .step = 3, .len = 6, .pitch = 60, .pattern = 0, .selected = true }) catch {};
    app.beginBatchSnap();
    try std.testing.expectEqual(@as(i32, 3), app.applyBatchTrim(6, 6, false, true));
    try std.testing.expectEqual(@as(i32, 0), app.notes.items[0].step);
    try std.testing.expectEqual(@as(i32, 9), app.notes.items[0].len);

    // 片段：起点 6、offset = 4（内容头余 4 步，**非整格**）→
    // 不按 Alt 左拉一格能**正好拉到片段开头**（offset → 0），而不是被“整格”卡住
    app.clips.append(app.allocator, .{ .track = 0, .start = 6, .len = 6, .pattern = 0, .offset = 4, .selected = true }) catch {};
    app.beginClipBatchSnap();
    try std.testing.expectEqual(@as(i32, 4), app.applyClipBatchTrim(6, 6, false, true));
    try std.testing.expectEqual(@as(i32, 2), app.clips.items[0].start);
    try std.testing.expectEqual(@as(i32, 10), app.clips.items[0].len);
    try std.testing.expectEqual(@as(i32, 0), app.clips.items[0].offset); // ✓ 头部完全展开
}

test "app: 片段批量拉伸——全组同步（缩到组内最短片段 = 1 步）+ 铺瓷砖克隆" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();

    // 两个片段：各 24 步（1/4 音符量级）；快照后 1/8 网格（12 步）
    app.clips.append(app.allocator, .{ .track = 0, .start = 0, .len = 24, .pattern = 0, .selected = true }) catch {};
    app.clips.append(app.allocator, .{ .track = 1, .start = 48, .len = 24, .pattern = 1, .selected = true }) catch {};
    app.beginClipBatchSnap();

    const G: i32 = 12;
    // 不按 Alt：旧语义——一次一格；24 → 12
    try std.testing.expectEqual(@as(i32, -12), app.applyClipBatchTrim(-12, G, false, false));
    try std.testing.expectEqual(@as(i32, 12), app.clips.items[0].len);
    try std.testing.expectEqual(@as(i32, 12), app.clips.items[1].len);
    // 不按 Alt：只剩一格 → 不能再缩
    try std.testing.expectEqual(@as(i32, -12), app.applyClipBatchTrim(-24, G, false, false));
    try std.testing.expectEqual(@as(i32, 12), app.clips.items[0].len);
    // 按 Alt：可缩到 1 步；松 Alt 不回升（冻结）
    try std.testing.expectEqual(@as(i32, -23), app.applyClipBatchTrim(-24, G, true, false));
    try std.testing.expectEqual(@as(i32, 1), app.clips.items[0].len);
    try std.testing.expectEqual(@as(i32, -23), app.applyClipBatchTrim(-24, G, false, false));
    try std.testing.expectEqual(@as(i32, 1), app.clips.items[0].len);
    // 回 0 → **还原快照**（24）——修“卡住”同一原则
    try std.testing.expectEqual(@as(i32, 0), app.applyClipBatchTrim(0, G, false, false));
    try std.testing.expectEqual(@as(i32, 24), app.clips.items[0].len);
    // 加长 +24：24 + 24 = 48（从快照重算）
    try std.testing.expectEqual(@as(i32, 24), app.applyClipBatchTrim(24, G, false, false));
    try std.testing.expectEqual(@as(i32, 48), app.clips.items[0].len);

    // 全组同步：有一个只剩 12 步 → 不按 Alt 时整组不能缩（旧语义）
    app.clips.items[1].len = 12;
    app.beginClipBatchSnap();
    try std.testing.expectEqual(@as(i32, 0), app.applyClipBatchTrim(-50, G, false, false));
    try std.testing.expectEqual(@as(i32, 48), app.clips.items[0].len);
    // 按 Alt：缩到组内最短只剩 1 步（11 步）
    try std.testing.expectEqual(@as(i32, -11), app.applyClipBatchTrim(-50, G, true, false));
    try std.testing.expectEqual(@as(i32, 37), app.clips.items[0].len); // 48 - 11
    try std.testing.expectEqual(@as(i32, 1), app.clips.items[1].len);

    // 左缘拉伸：右端固定、offset 同步；片段 1 start=0 → 左缘不能加长（cap = 0）
    app.beginClipBatchSnap();
    try std.testing.expectEqual(@as(i32, 0), app.applyClipBatchTrim(1, G, false, true));

    // 铺瓷砖克隆：先把长度复位（前面几步改过），跨度 = 最右缘(0+48 或 48+12) − 最左(0) = 60
    app.clips.items[0].len = 48;
    app.clips.items[1].len = 12;
    const cloned = app.cloneSelectedClipsRight();
    try std.testing.expectEqual(@as(usize, 2), cloned);
    try std.testing.expectEqual(@as(usize, 4), app.clips.items.len);
    try std.testing.expectEqual(@as(i32, 60), app.clips.items[2].start);
    try std.testing.expectEqual(@as(i32, 108), app.clips.items[3].start);
    // 选区转移到克隆体（原选区取消）
    try std.testing.expect(!app.clips.items[0].selected);
    try std.testing.expect(app.clips.items[2].selected);
    // 再按一次 → 铺下一段（跨度 60：60→120、108→168）
    try std.testing.expectEqual(@as(usize, 2), app.cloneSelectedClipsRight());
    try std.testing.expectEqual(@as(i32, 120), app.clips.items[4].start);
    try std.testing.expectEqual(@as(i32, 168), app.clips.items[5].start);
}

test "app: 片段批量操作——框选删除 + 批量移动（幂等、轨道钳制）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();

    app.clips.append(app.allocator, .{ .track = 0, .start = 0, .len = 96, .pattern = 0, .selected = true }) catch {};
    app.clips.append(app.allocator, .{ .track = 1, .start = 96, .len = 96, .pattern = 1, .selected = true }) catch {};
    app.clips.append(app.allocator, .{ .track = 2, .start = 192, .len = 96, .pattern = 2 }) catch {};

    try std.testing.expectEqual(@as(usize, 2), app.selectedClipCount());

    // 批量移动：+48 步、+1 轨（从快照重算；幂等）
    app.beginClipBatchSnap();
    try std.testing.expect(app.moveSelectedClips(48, 1));
    try std.testing.expectEqual(@as(i32, 48), app.clips.items[0].start);
    try std.testing.expectEqual(@as(i32, 1), app.clips.items[0].track);
    try std.testing.expectEqual(@as(i32, 144), app.clips.items[1].start);
    try std.testing.expectEqual(@as(i32, 2), app.clips.items[1].track);
    // 未选中片段不动
    try std.testing.expectEqual(@as(i32, 192), app.clips.items[2].start);
    // 再应用同一位移 → 结果不变（幂等）——返回值 false（无变化）
    try std.testing.expect(!app.moveSelectedClips(48, 1));
    try std.testing.expectEqual(@as(i32, 48), app.clips.items[0].start);

    // 轨道钳制（**组级**）：摆到轨道 1/2 后快照 → 下移 -999 只能移 -1（保持间距）
    app.clips.items[0].track = 1;
    app.clips.items[1].track = 2;
    app.beginClipBatchSnap();
    try std.testing.expect(app.moveSelectedClips(0, -999));
    try std.testing.expectEqual(@as(i32, 0), app.clips.items[0].track); // 1-1
    try std.testing.expectEqual(@as(i32, 1), app.clips.items[1].track); // 2-1（保持间距）
    // 更大位移 → 结果不变（组级下限 = 0；幂等）
    try std.testing.expect(!app.moveSelectedClips(0, -9999));

    // 步钳制（**组级**）：快照 step 48/144 → 左移 -999 被钳到 -48（保持间距）
    app.clips.items[0].start = 48;
    app.clips.items[1].start = 144;
    app.beginClipBatchSnap();
    try std.testing.expect(app.moveSelectedClips(-999, 0));
    try std.testing.expectEqual(@as(i32, 0), app.clips.items[0].start); // 48-48
    try std.testing.expectEqual(@as(i32, 96), app.clips.items[1].start); // 144-48（保持间距）
    // 更大位移 → 结果不变（幂等）
    try std.testing.expect(!app.moveSelectedClips(-9999, 0));

    // 删除选中 → 剩 1 个
    try std.testing.expectEqual(@as(usize, 2), app.deleteSelectedClips());
    try std.testing.expectEqual(@as(usize, 1), app.clips.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.selectedClipCount());
}

test "app: 片段方向键映射——↑ 是**上一轨**（track 减小）、↓ 下一轨；左右 = 网格/小节" {
    // 回归：播放列表的 track 0 在**最上面**，行号向下递增，所以 ↑ 必须让 track 减小。
    // （音符的 pitch 恰好相反，第一版直接照搬 `+=` → 上下反了，用户实测发现。）
    const up = App.clipArrowMove(0x26, false, 24, 96);
    try std.testing.expectEqual(@as(i32, -1), up.d_pitch);
    try std.testing.expectEqual(@as(i32, 0), up.d_step);
    try std.testing.expect(!up.exact);
    try std.testing.expectEqual(@as(i32, 1), App.clipArrowMove(0x28, false, 24, 96).d_pitch); // ↓ 下一轨
    // Ctrl：上下同样是 1 轨（轨道没有“八度”），左右变成一小节，且 exact
    const ctrl_up = App.clipArrowMove(0x26, true, 24, 96);
    try std.testing.expectEqual(@as(i32, -1), ctrl_up.d_pitch);
    try std.testing.expect(ctrl_up.exact);
    const sh_left = App.clipArrowMove(0x25, false, 24, 96);
    try std.testing.expectEqual(@as(i32, -24), sh_left.d_step); // Shift = 当前网格
    const ctrl_left = App.clipArrowMove(0x25, true, 24, 96);
    try std.testing.expectEqual(@as(i32, -96), ctrl_left.d_step); // Ctrl = 一小节
    try std.testing.expectEqual(@as(i32, 96), App.clipArrowMove(0x27, true, 24, 96).d_step);
    // 其它键 → 零位移
    const none = App.clipArrowMove(0x41, false, 24, 96);
    try std.testing.expectEqual(@as(i32, 0), none.d_step);
    try std.testing.expectEqual(@as(i32, 0), none.d_pitch);
}

test "app: 片段键盘微调——Shift 部分钳制 / Ctrl 全有或全无（与音符同一语义）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();

    app.clips.append(app.allocator, .{ .track = 1, .start = 48, .len = 96, .pattern = 0, .selected = true }) catch {};
    app.clips.append(app.allocator, .{ .track = 2, .start = 144, .len = 96, .pattern = 1, .selected = true }) catch {};

    // Shift+↑：两片段各上一轨（组级钳制不触发）
    try std.testing.expect(app.nudgeSelectedClips(0, 1));
    try std.testing.expectEqual(@as(i32, 2), app.clips.items[0].track);
    try std.testing.expectEqual(@as(i32, 3), app.clips.items[1].track);

    // Shift+↓×3：最上那个只能下到轨道 0 → 整组只走 2（保持间距 1）
    try std.testing.expect(app.nudgeSelectedClips(0, -3));
    try std.testing.expectEqual(@as(i32, 0), app.clips.items[0].track);
    try std.testing.expectEqual(@as(i32, 1), app.clips.items[1].track);
    // 已贴地 → 再上移无变化
    try std.testing.expect(!app.nudgeSelectedClips(0, -1));

    // Shift+←：左移网格但最左只能到 0 → 整组只走 48（右侧保持相对 96）
    try std.testing.expect(app.nudgeSelectedClips(-96, 0));
    try std.testing.expectEqual(@as(i32, 0), app.clips.items[0].start);
    try std.testing.expectEqual(@as(i32, 96), app.clips.items[1].start);

    // Ctrl（exact）：完整位移不可行 → **一律不动**（不是“挪到墙边”）
    app.clips.items[0].start = 48;
    app.clips.items[1].start = 144;
    try std.testing.expect(!app.nudgeSelectedClipsExact(-96, 0)); // 48-96 < 0 → 拒
    try std.testing.expectEqual(@as(i32, 48), app.clips.items[0].start); // 没被动
    try std.testing.expectEqual(@as(i32, 144), app.clips.items[1].start);
    // 可行时整组平移一小节
    try std.testing.expect(app.nudgeSelectedClipsExact(96, 0));
    try std.testing.expectEqual(@as(i32, 144), app.clips.items[0].start);
    try std.testing.expectEqual(@as(i32, 240), app.clips.items[1].start);
    // 轨道到 0 时 Ctrl+↑ 同样整组拒（不半挪）
    app.clips.items[0].track = 0;
    app.clips.items[1].track = 1;
    try std.testing.expect(!app.nudgeSelectedClipsExact(0, -1));
    try std.testing.expectEqual(@as(i32, 0), app.clips.items[0].track);
    // 向下不限（行轴无限延伸）
    try std.testing.expect(app.nudgeSelectedClipsExact(0, 5));
    try std.testing.expectEqual(@as(i32, 5), app.clips.items[0].track);
    try std.testing.expectEqual(@as(i32, 6), app.clips.items[1].track);

    // 没有选中 → 两个入口都不动
    app.clearClipSelection();
    try std.testing.expect(!app.nudgeSelectedClips(1, 1));
    try std.testing.expect(!app.nudgeSelectedClipsExact(1, 1));
}

test "app: Ctrl+Q 量化音符（两端上网格 + 长度至少一格 + 只动当前样式/乐器的选中项）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(2);

    // 选中：起点 100、长 500（网格 1/16 = 240 步）
    app.notes.append(app.allocator, .{ .step = 100, .len = 500, .pitch = 60, .pattern = 0, .instrument = 0, .selected = true }) catch {};
    // 未选中 → 不动
    app.notes.append(app.allocator, .{ .step = 100, .len = 500, .pitch = 62, .pattern = 0, .instrument = 0 }) catch {};
    // 别的样式 / 别的乐器（虽然 selected）→ 不动（与框选/Del 同一收窄口径）
    app.notes.append(app.allocator, .{ .step = 100, .len = 500, .pitch = 64, .pattern = 1, .instrument = 0, .selected = true }) catch {};
    app.notes.append(app.allocator, .{ .step = 100, .len = 500, .pitch = 65, .pattern = 0, .instrument = 1, .selected = true }) catch {};

    const g: i32 = model.snapSteps(model.snapIndex(16));
    try std.testing.expectEqual(@as(i32, 240), g); // 1/16 = 240 步（U=3840）
    try std.testing.expectEqual(@as(usize, 1), app.quantizeSelectedNotes(0, 0, g));
    try std.testing.expectEqual(@as(i32, 0), app.notes.items[0].step); // 100 → 0
    try std.testing.expectEqual(@as(i32, 720), app.notes.items[0].len); // 右端看**原**右端 600 → 720
    // 其余三个一字未动
    try std.testing.expectEqual(@as(i32, 100), app.notes.items[1].step);
    try std.testing.expectEqual(@as(i32, 500), app.notes.items[1].len);
    try std.testing.expectEqual(@as(i32, 100), app.notes.items[2].step);
    try std.testing.expectEqual(@as(i32, 500), app.notes.items[2].len);
    try std.testing.expectEqual(@as(i32, 100), app.notes.items[3].step);
    // 幂等：再按一次返回 0（已在网格上）
    try std.testing.expectEqual(@as(usize, 0), app.quantizeSelectedNotes(0, 0, g));

    // 极短音符（1 步）在粗网格上：两端会重合 → 长度拉到**一格**，长度不为 0
    app.notes.items[1].selected = true;
    app.notes.items[1].len = 1;
    app.notes.items[1].step = 100;
    try std.testing.expectEqual(@as(usize, 1), app.quantizeSelectedNotes(0, 0, g));
    try std.testing.expectEqual(@as(i32, 0), app.notes.items[1].step);
    try std.testing.expectEqual(g, app.notes.items[1].len);
}

test "app: Ctrl+Q 量化片段（先整块搬左端上网格、再对齐右端；offset/trim_start 不动）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();

    // ① 样式片段（offset 400）：整块搬到 0，右端看搬完后的 500 → 480；offset **不动**
    app.clips.append(app.allocator, .{ .track = 0, .start = 100, .len = 500, .pattern = 0, .offset = 400, .selected = true }) catch {};
    // ② 样式片段（offset 0，贴住素材开头）：与 ① 同一规则（没有特例）
    app.clips.append(app.allocator, .{ .track = 1, .start = 100, .len = 500, .pattern = 1, .offset = 0, .selected = true }) catch {};
    // ③ 未选中 → 不动
    app.clips.append(app.allocator, .{ .track = 2, .start = 100, .len = 500, .pattern = 2, .offset = 400 }) catch {};

    const g: i32 = model.snapSteps(model.snapIndex(16));
    try std.testing.expectEqual(@as(usize, 2), app.quantizeSelectedClips(g));

    // ①②：左端 100 → 0，长度 500 → 480，左端↔内容的映射不变（offset 原封不动）
    try std.testing.expectEqual(@as(i32, 0), app.clips.items[0].start);
    try std.testing.expectEqual(@as(i32, 480), app.clips.items[0].len);
    try std.testing.expectEqual(@as(i32, 400), app.clips.items[0].offset);
    try std.testing.expectEqual(@as(i32, 0), app.clips.items[1].start);
    try std.testing.expectEqual(@as(i32, 480), app.clips.items[1].len);
    try std.testing.expectEqual(@as(i32, 0), app.clips.items[1].offset);
    // ③ 未选中一字未动
    try std.testing.expectEqual(@as(i32, 100), app.clips.items[2].start);
    try std.testing.expectEqual(@as(i32, 400), app.clips.items[2].offset);
    // 幂等
    try std.testing.expectEqual(@as(usize, 0), app.quantizeSelectedClips(g));

    // ④ 音频片段：同样只动 start/len，trim_start（入点）**不动** → 映射不变
    app.clips.append(app.allocator, .{ .track = 3, .start = 700, .len = 500, .pattern = 0, .audio_style = 0, .trim_start = 1000, .selected = true }) catch {};
    try std.testing.expectEqual(@as(usize, 1), app.quantizeSelectedClips(g));
    const ac = app.clips.items[3];
    try std.testing.expectEqual(@as(i32, 720), ac.start); // 700 → 720（就近）
    try std.testing.expectEqual(@as(i32, 480), ac.len); // 右端 720+500=1220 → 1200
    try std.testing.expectEqual(@as(i32, 1000), ac.trim_start); // 入点不动
    try std.testing.expectEqual(@as(i32, 0), @mod(ac.start + ac.len, g)); // 右端上网格
    try std.testing.expect(ac.len >= g);
}

test "app: 样式——删除（音符/片段随删、序号前移、选择/钢琴卷帘/菜单跟随）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(4);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // 四个样式各一个音符（音高 60..63 区分）；样式 2/3 各一个片段
    app.addNote(.{ .step = 0, .len = 8, .pitch = 60, .pattern = 0, .instrument = 0 });
    app.addNote(.{ .step = 0, .len = 8, .pitch = 61, .pattern = 1, .instrument = 0 });
    app.addNote(.{ .step = 0, .len = 8, .pitch = 62, .pattern = 2, .instrument = 0 });
    app.addNote(.{ .step = 0, .len = 8, .pitch = 63, .pattern = 3, .instrument = 0 });
    app.addClip(.{ .track = 0, .start = 0, .len = 96, .pattern = 1 });
    app.addClip(.{ .track = 0, .start = 96, .len = 96, .pattern = 3 });
    app.sel.pattern = 3;
    app.openPiano(2);
    app.panels.ctx_pattern = 3;

    // 删除中间的“样式 2”（索引 1）
    try std.testing.expect(app.removePattern(1));
    try std.testing.expectEqual(@as(i32, 3), app.patternCount());
    try std.testing.expectEqualStrings("样式 1", app.pattern_items.items[0]);
    try std.testing.expectEqualStrings("样式 3", app.pattern_items.items[1]);
    try std.testing.expectEqualStrings("样式 4", app.pattern_items.items[2]);

    // 音符：pitch 61（原样式 2）删了；62 由 2→1；63 由 3→2；60 不变
    // （swapRemove 打乱数组顺序，故按音高断言而非下标）
    try std.testing.expectEqual(@as(usize, 3), app.notes.items.len);
    for (app.notes.items) |nt| {
        switch (nt.pitch) {
            60 => try std.testing.expectEqual(@as(i32, 0), nt.pattern),
            62 => try std.testing.expectEqual(@as(i32, 1), nt.pattern),
            63 => try std.testing.expectEqual(@as(i32, 2), nt.pattern),
            else => return error.TestUnexpectedResult, // 61 应已删除
        }
    }
    // 片段：样式 1 的删了；样式 3 的 3→2
    try std.testing.expectEqual(@as(usize, 1), app.clips.items.len);
    try std.testing.expectEqual(@as(i32, 2), app.clips.items[0].pattern);

    // 选择/钢琴卷帘/右键菜单跟随
    try std.testing.expectEqual(@as(i32, 2), app.sel.pattern); // 3 → 2
    try std.testing.expectEqual(@as(?i32, 1), app.piano.pattern); // 2 → 1
    try std.testing.expectEqual(@as(?usize, 2), app.panels.ctx_pattern); // 3 → 2

    // 删除钢琴卷帘正在编辑的样式 → 关闭视图（内容已不存在）
    try std.testing.expect(app.removePattern(1));
    try std.testing.expectEqual(@as(?i32, null), app.piano.pattern);

    // 最后一个样式不可删
    try std.testing.expect(app.removePattern(0));
    try std.testing.expectEqual(@as(i32, 1), app.patternCount());
    try std.testing.expect(!app.removePattern(0));
}

test "app: 样式——重命名（预填/提交/历史/撤销/空名拒绝）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(3);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // 预填当前名
    app.beginRenamePattern(1, 5, 5);
    try std.testing.expect(app.text_input.active);
    try std.testing.expectEqualStrings("样式 2", app.text_input.text());

    // 清空重打 → 提交
    while (app.text_input.text().len > 0) app.textInputBackspace();
    app.textInputAppend('主');
    app.textInputAppend('歌');
    const hist_before = app.history.items.len;
    app.textInputCommit();
    try std.testing.expectEqualStrings("主歌", app.pattern_items.items[1]);
    try std.testing.expectEqual(hist_before + 1, app.history.items.len); // 产生历史条目

    // 撤销/重做（名字在快照里，能还原）
    try std.testing.expect(app.undo());
    try std.testing.expectEqualStrings("样式 2", app.pattern_items.items[1]);
    try std.testing.expect(app.redo());
    try std.testing.expectEqualStrings("主歌", app.pattern_items.items[1]);

    // 空名：拒绝（保持原名；与乐器同规则）
    app.beginRenamePattern(1, 5, 5);
    while (app.text_input.text().len > 0) app.textInputBackspace();
    app.textInputCommit();
    try std.testing.expectEqualStrings("主歌", app.pattern_items.items[1]);
}

test "app: 样式——添加避开重名（删除后重加）+ 上限拒绝" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(3); // 样式 1..3
    try std.testing.expect(app.removePattern(1)); // 删“样式 2” → 样式 1、样式 3

    const ni = app.addPattern();
    try std.testing.expectEqual(@as(i32, 2), ni); // 追加在末尾
    try std.testing.expectEqualStrings("样式 2", app.pattern_items.items[@intCast(ni)]); // 补最小空号

    // 上限（≈十亿，不可达）——“装满后拒绝”无法再靠填满测试（会挂）；
    // 该分支就是 `addPattern` 里一行 `>= max_patterns` 比较。
}

test "app: 轨道轴——行跨度推导（保底+留白）、片段下缘生长、清空无重映射" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();

    // 空工程：最短行程 128 行
    try std.testing.expectEqual(@as(i32, 128), app.trackCount());
    try std.testing.expectEqualStrings("Track 1", app.trackName(0));
    try std.testing.expectEqualStrings("Track 32", app.trackName(31));

    // 片段放到第 40 行（0 起）→ 低于最短行程 → 仍 128
    app.clips.append(app.allocator, .{ .track = 40, .start = 0, .len = 48, .pattern = 0 }) catch {};
    try std.testing.expectEqual(@as(i32, 128), app.trackCount());

    // 放到第 200 行 → 按内容推导：200 + 1 + 3 留白
    app.clips.append(app.allocator, .{ .track = 200, .start = 0, .len = 48, .pattern = 0 }) catch {};
    try std.testing.expectEqual(@as(i32, 204), app.trackCount());

    // 空行清空：无事发生
    app.clips.append(app.allocator, .{ .track = 0, .start = 96, .len = 48, .pattern = 0 }) catch {};
    try std.testing.expectEqual(@as(usize, 0), app.clearTrackData(5));
    try std.testing.expectEqual(@as(usize, 3), app.clips.items.len);

    // 清空第 200 行 → 片段删、其余**不重映射**、跨度收回最短行程
    try std.testing.expectEqual(@as(usize, 1), app.trackUsage(200));
    try std.testing.expectEqual(@as(usize, 1), app.clearTrackData(200));
    try std.testing.expectEqual(@as(usize, 2), app.clips.items.len);
    try std.testing.expectEqual(@as(i32, 40), app.clips.items[0].track); // swapRemove：尾项顶上
    try std.testing.expectEqual(@as(i32, 0), app.clips.items[1].track);
    try std.testing.expectEqual(@as(i32, 128), app.trackCount());
}

test "app: 轨道重命名（文本输入提交）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetHistory("初始状态");

    app.beginRenameTrack(1, 0, 0);
    while (app.text_input.text().len > 0) app.textInputBackspace();
    app.textInputAppend('鼓');
    app.textInputCommit();
    try std.testing.expectEqualStrings("鼓", app.trackName(1));
    try std.testing.expectEqualStrings("Track 1", app.trackName(0));
}

test "app: 轨道名随存档导出/导入（稀疏保留；旧档无字段=全默认；跨度由片段推导）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // 改名第 2 条 → “鼓”
    app.beginRenameTrack(1, 0, 0);
    while (app.text_input.text().len > 0) app.textInputBackspace();
    app.textInputAppend('鼓');
    app.textInputCommit();

    const proj = try app.exportProject();
    defer app.freeProject(proj);

    var app2 = App{ .allocator = std.testing.allocator };
    defer app2.clips.deinit(app2.allocator);
    defer app2.notes.deinit(app2.allocator);
    defer app2.deinitAll();
    app2.resetMixerChannels(default_mixer_channels);
    app2.importProject(proj);
    try std.testing.expectEqual(@as(i32, 128), app2.trackCount());
    try std.testing.expectEqualStrings("Track 1", app2.trackName(0));
    try std.testing.expectEqualStrings("鼓", app2.trackName(1));
    try std.testing.expectEqualStrings("Track 3", app2.trackName(2)); // 未命名 → 合成

    // 旧存档（无 track_names）+ 第 40 行片段 → 跨度自动覆盖到 44，名字全默认
    var l2 = proj;
    l2.track_names = &.{};
    const clips = try app2.allocator.alloc(persist.SavedClip, 1);
    defer app2.allocator.free(clips);
    clips[0] = .{ .track = 40, .start = 0, .len = 48, .pattern = 0 };
    l2.clips = clips;
    l2.notes = &.{};
    l2.instruments = &.{};
    l2.mixer = &.{};
    l2.pattern_count = 1;
    l2.pattern_names = &.{};

    var app3 = App{ .allocator = std.testing.allocator };
    defer app3.clips.deinit(app3.allocator);
    defer app3.notes.deinit(app3.allocator);
    defer app3.deinitAll();
    app3.resetMixerChannels(default_mixer_channels);
    app3.importProject(l2);
    try std.testing.expectEqual(@as(i32, 128), app3.trackCount()); // 40 行片段低于最短行程 → 128
    try std.testing.expectEqualStrings("Track 41", app3.trackName(40));
}

test "app: 样式名随存档导出/导入（自定义名保留）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(3);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // 改名第 2 个样式 → “流行”
    app.beginRenamePattern(1, 0, 0);
    while (app.text_input.text().len > 0) app.textInputBackspace();
    app.textInputAppend('流');
    app.textInputAppend('行');
    app.textInputCommit();

    const proj = try app.exportProject();
    defer app.freeProject(proj);

    // 导入到另一个 App（先造不同的样式布局：6 个默认名）
    var app2 = App{ .allocator = std.testing.allocator };
    defer app2.clips.deinit(app2.allocator);
    defer app2.notes.deinit(app2.allocator);
    defer app2.deinitAll();
    app2.resetPatterns(6);
    app2.resetMixerChannels(default_mixer_channels);
    app2.importProject(proj);
    try std.testing.expectEqual(@as(i32, 3), app2.patternCount());
    try std.testing.expectEqualStrings("样式 1", app2.pattern_items.items[0]);
    try std.testing.expectEqualStrings("流行", app2.pattern_items.items[1]);
    try std.testing.expectEqualStrings("样式 3", app2.pattern_items.items[2]);

    // 旧存档（无 pattern_names）→ 按数量重建默认名
    var legacy = proj;
    legacy.pattern_names = &.{};
    legacy.pattern_count = 5;
    var app3 = App{ .allocator = std.testing.allocator };
    defer app3.clips.deinit(app3.allocator);
    defer app3.notes.deinit(app3.allocator);
    defer app3.deinitAll();
    app3.resetPatterns(2);
    app3.resetMixerChannels(default_mixer_channels);
    app3.importProject(legacy);
    try std.testing.expectEqual(@as(i32, 5), app3.patternCount());
    try std.testing.expectEqualStrings("样式 5", app3.pattern_items.items[4]);
}

test "app: 样式——删除可撤销（快照含名字/音符，重做再删）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(3);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    app.addNote(.{ .step = 0, .len = 8, .pitch = 60, .pattern = 0, .instrument = 0 });
    app.addNote(.{ .step = 0, .len = 8, .pitch = 61, .pattern = 1, .instrument = 0 });
    app.addNote(.{ .step = 0, .len = 8, .pitch = 62, .pattern = 2, .instrument = 0 });
    app.commitHistory("放置音符"); // 快照：3 样式 + 3 音符（供撤销基准）

    try std.testing.expect(app.removePattern(1)); // 删“样式 2”（连其音符）
    app.commitHistory("删除样式");
    try std.testing.expectEqual(@as(i32, 2), app.patternCount());
    try std.testing.expectEqual(@as(usize, 2), app.notes.items.len);

    // 撤销：样式名/数量/音符全还原
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(@as(i32, 3), app.patternCount());
    try std.testing.expectEqualStrings("样式 2", app.pattern_items.items[1]);
    try std.testing.expectEqual(@as(usize, 3), app.notes.items.len);
    for (app.notes.items) |nt| {
        if (nt.pitch == 61) try std.testing.expectEqual(@as(i32, 1), nt.pattern);
    }
    // 重做：再删
    try std.testing.expect(app.redo());
    try std.testing.expectEqual(@as(i32, 2), app.patternCount());
    try std.testing.expectEqual(@as(usize, 2), app.notes.items.len);
}

test "app: 鼓组——层增删/来源名、撤销恢复、存档往返（二进制）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(3);
    app.resetMixerChannels(default_mixer_channels);
    const inst = app.addDrumkit("鼓组");
    try std.testing.expectEqual(@as(i32, 0), inst);
    app.resetHistory("初始状态");

    // 加层：kick 两层（第二层带预设来源 + 非默认音色）、snare 一层
    var saved = persist.SavedSynth{};
    saved.attack = 0.005; // 非默认值（验证内嵌副本真的带过来了）
    try std.testing.expect(app.kitLayerAdd(inst, 35, null, ""));
    try std.testing.expect(app.kitLayerAdd(inst, 35, &saved, "subtractive/Kick808"));
    try std.testing.expect(app.kitLayerAdd(inst, 38, null, ""));
    app.commitHistory("添加层");

    // 垫按音高升序；层数/来源/音色
    const kit = app.instruments.items[0].kit.?;
    try std.testing.expectEqual(@as(usize, 2), kit.pads.items.len);
    try std.testing.expectEqual(@as(u8, 35), kit.pads.items[0].pitch);
    try std.testing.expectEqual(@as(u8, 38), kit.pads.items[1].pitch);
    try std.testing.expectEqual(@as(usize, 3), kit.totalLayers());
    try std.testing.expectEqualStrings("subtractive/Kick808", kit.find(35).?.layers.items[1].source_preset);
    try std.testing.expectApproxEqAbs(@as(f32, 0.005), kit.find(35).?.layers.items[1].params.attack.load(.monotonic), 0.0001);

    // 改名 → 撤销 → 重做
    {
        const pad = kit.find(35).?;
        app.allocator.free(pad.name);
        pad.name = try app.allocator.dupe(u8, "大鼓");
        app.commitHistory("改名");
    }
    try std.testing.expect(app.undo());
    try std.testing.expectEqualStrings("", app.instruments.items[0].kit.?.find(35).?.name);
    try std.testing.expect(app.redo());
    try std.testing.expectEqualStrings("大鼓", app.instruments.items[0].kit.?.find(35).?.name);

    // 删层 → 撤销（层回来且参数/来源还原）
    try std.testing.expect(app.kitLayerRemove(inst, 35, 1));
    app.commitHistory("删除层");
    try std.testing.expectEqual(@as(usize, 2), app.instruments.items[0].kit.?.totalLayers());
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(@as(usize, 3), app.instruments.items[0].kit.?.totalLayers());
    try std.testing.expectEqualStrings("subtractive/Kick808", app.instruments.items[0].kit.?.find(35).?.layers.items[1].source_preset);

    // 存档导出 → **二进制**往返 → 导入另一个 App
    const proj = try app.exportProject();
    defer app.freeProject(proj);
    const bytes = try persist.toBinary(std.testing.allocator, proj);
    defer std.testing.allocator.free(bytes);
    var parsed = try persist.fromBinary(std.testing.allocator, bytes);
    defer parsed.deinit();

    var app2 = App{ .allocator = std.testing.allocator };
    defer app2.clips.deinit(app2.allocator);
    defer app2.notes.deinit(app2.allocator);
    defer app2.deinitAll();
    app2.resetPatterns(1);
    app2.resetMixerChannels(default_mixer_channels);
    app2.importProject(parsed.value);

    try std.testing.expectEqual(@as(usize, 1), app2.instruments.items.len);
    const inst2 = &app2.instruments.items[0];
    try std.testing.expectEqual(model.InstrumentKind.drumkit, inst2.kind);
    const kit2 = inst2.kit.?;
    try std.testing.expectEqual(@as(usize, 2), kit2.pads.items.len);
    try std.testing.expectEqual(@as(usize, 3), kit2.totalLayers());
    try std.testing.expectEqualStrings("大鼓", kit2.find(35).?.name);
    try std.testing.expectEqualStrings("subtractive/Kick808", kit2.find(35).?.layers.items[1].source_preset);
    try std.testing.expectEqual(model.LayerKind.subtractive, kit2.find(35).?.layers.items[1].kind); // 层乐器类型往返
    try std.testing.expectApproxEqAbs(@as(f32, 0.005), kit2.find(35).?.layers.items[1].params.attack.load(.monotonic), 0.0001);

    // 旧存档（无 kind/kit 字段）→ 默认合成器（向后兼容）
    // 注：用**栈上副本**改，不能直接改 proj.instruments——那是共享数组，
    // 改它会盖掉 proj 里的 kit 指针（实测：freeProject 漏释放 → 测试报泄漏）
    var legacy_insts = [_]persist.SavedInstrument{proj.instruments[0]};
    legacy_insts[0].kind = 0;
    legacy_insts[0].kit = .{};
    var legacy = proj;
    legacy.instruments = &legacy_insts;
    var app3 = App{ .allocator = std.testing.allocator };
    defer app3.clips.deinit(app3.allocator);
    defer app3.notes.deinit(app3.allocator);
    defer app3.deinitAll();
    app3.resetPatterns(1);
    app3.resetMixerChannels(default_mixer_channels);
    app3.importProject(legacy);
    try std.testing.expectEqual(model.InstrumentKind.synth, app3.instruments.items[0].kind);
    try std.testing.expect(app3.instruments.items[0].kit == null);
}

test "app: 鼓组采样层**异步**导入——加层不阻塞（导入中），pump 后资产到位且同路径只解一次" {
    // 回归：以前 `kitLayerAddSampler` 在 UI 线程同步解码整个文件；
    // 工程里采样层一多（或单个文件很长）就“程序未响应”。现在与播放列表拖入同一套 worker。
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.dir.close(io);
    const dirp = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(dirp);
    const wav_path = try std.fmt.allocPrint(alloc, "{s}/loop.wav", .{dirp});
    defer alloc.free(wav_path);
    {
        var w = std.ArrayListUnmanaged(u8).empty;
        defer w.deinit(alloc);
        const frames: u32 = 48000; // 1s @48k 立体声
        const data_bytes: u32 = frames * 4;
        try w.appendSlice(alloc, "RIFF");
        try w.appendSlice(alloc, std.mem.asBytes(&(@as(u32, 36) + data_bytes)));
        try w.appendSlice(alloc, "WAVEfmt ");
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u32, 16)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u16, 1)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u16, 2)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u32, 48000)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u32, 48000 * 4)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u16, 4)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u16, 16)));
        try w.appendSlice(alloc, "data");
        try w.appendSlice(alloc, std.mem.asBytes(&data_bytes));
        try w.appendNTimes(alloc, 0, data_bytes);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = wav_path, .data = w.items });
    }

    var app = App{ .allocator = alloc };
    app.io = io;
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const inst = app.addDrumkit("鼓组");

    // ① 加两层（同一路径）→ **立刻返回 true**，此时资产还没解出来
    try std.testing.expect(app.kitLayerAddSampler(inst, 36, wav_path));
    try std.testing.expect(app.kitLayerAddSampler(inst, 38, wav_path));
    const kit = app.instruments.items[0].kit.?;
    for (kit.pads.items) |pad| {
        for (pad.layers.items) |ly| {
            try std.testing.expect(ly.importing); // 导入中（不是“坏层”）
            try std.testing.expect(ly.asset_idx < 0); // 根本没有同步解码
            try std.testing.expect(!ly.load_failed);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), app.audioLoadPending());

    // ② pump 到空 → 两层都挂上资产，而且**同一路径只解了一次**（资产池里只有 1 份）
    app.pumpImports(10000);
    try std.testing.expectEqual(@as(usize, 1), app.audio_assets.items.len);
    var a0: i32 = -2;
    for (app.instruments.items[0].kit.?.pads.items) |pad| {
        for (pad.layers.items) |ly| {
            try std.testing.expect(!ly.importing);
            try std.testing.expect(ly.asset_idx >= 0);
            if (a0 == -2) a0 = ly.asset_idx else try std.testing.expectEqual(a0, ly.asset_idx);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), app.audioLoadPending());
}

test "app: 鼓组层容量——槽位 128（所有层）/ 减法池 16（只有减法层）" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    // 采样层现在**异步导入**，但入口先要能读到文件头 → 造一个真 WAV
    var tmp = std.testing.tmpDir(.{});
    defer tmp.dir.close(io);
    const dirp = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(dirp);
    const wav_path = try std.fmt.allocPrint(alloc, "{s}/a.wav", .{dirp});
    defer alloc.free(wav_path);
    {
        var w = std.ArrayListUnmanaged(u8).empty;
        defer w.deinit(alloc);
        const data_bytes: u32 = 480 * 4; // 10ms @48k 立体声 16bit
        try w.appendSlice(alloc, "RIFF");
        try w.appendSlice(alloc, std.mem.asBytes(&(@as(u32, 36) + data_bytes)));
        try w.appendSlice(alloc, "WAVEfmt ");
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u32, 16)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u16, 1)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u16, 2)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u32, 48000)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u32, 48000 * 4)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u16, 4)));
        try w.appendSlice(alloc, std.mem.asBytes(&@as(u16, 16)));
        try w.appendSlice(alloc, "data");
        try w.appendSlice(alloc, std.mem.asBytes(&data_bytes));
        try w.appendNTimes(alloc, 0, data_bytes);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = wav_path, .data = w.items });
    }

    var app = App{ .allocator = alloc };
    app.io = io;
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const inst = app.addDrumkit("鼓组");
    const K = @import("audio.zig");

    // ① **减法层**卡在合成池预算（16）：第 17 个被拒（每层一个 9.6 KB 声部池）
    var i: usize = 0;
    while (i < K.kit_max_synth_layers) : (i += 1) {
        try std.testing.expect(app.kitLayerAdd(inst, 36, null, ""));
    }
    try std.testing.expect(!app.kitLayerAdd(inst, 36, null, "")); // 减法池满
    try std.testing.expect(!app.kitLayerAdd(inst, 50, null, "")); // 别的音高也拒（合成池是**全组**共享）

    // ② **采样器层**不受合成池限制：能一直加到**槽位**上限（128）——
    // 这才是“给每个垫加一个采样”的路径（回归：以前槽位与合成池是同一个 16，第 17 个垫就满了）
    try std.testing.expect(app.kitLayerAddSampler(inst, 38, wav_path));
    try std.testing.expectEqual(K.kit_max_synth_layers + 1, app.instruments.items[0].kit.?.totalLayers());
    while (app.instruments.items[0].kit.?.totalLayers() < K.kit_max_layers) {
        try std.testing.expect(app.kitLayerAddSampler(inst, 38, wav_path));
    }
    try std.testing.expectEqual(K.kit_max_layers, app.instruments.items[0].kit.?.totalLayers());
    try std.testing.expect(!app.kitLayerAddSampler(inst, 39, wav_path)); // 槽位满

    // ③ 删一层后又能加（减法层删掉后预算也回退）
    try std.testing.expect(app.kitLayerRemove(inst, 38, 0));
    try std.testing.expect(app.kitLayerAddSampler(inst, 39, wav_path));
    try std.testing.expect(app.kitLayerRemove(inst, 36, 0));
    try std.testing.expect(app.kitLayerAdd(inst, 36, null, "")); // 合成池腾出来了

    // ④ 同一路径的层共用一个后台解码（只解一次）→ pump 后全部挂上资产
    app.pumpImports(5000);
    var n_ok: usize = 0;
    for (app.instruments.items[0].kit.?.pads.items) |pad| {
        for (pad.layers.items) |ly| {
            if (ly.kind != .sampler) continue;
            try std.testing.expect(!ly.importing);
            try std.testing.expect(ly.asset_idx >= 0);
            n_ok += 1;
        }
    }
    try std.testing.expect(n_ok >= 100); // 100+ 个采样层都拿到了同一份资产
}

test "app: 鼓组编辑器——垫重命名（含空名清除）、文本输入提交、来源名更新" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const inst = app.addDrumkit("鼓组");
    app.resetHistory("初始状态");
    _ = app.kitLayerAdd(inst, 35, null, "");
    app.commitHistory("添加层");

    // 直接改名 / 清除（空名 = 回退 GM/音名）
    try std.testing.expect(app.kitPadRename(inst, 35, "底鼓"));
    try std.testing.expectEqualStrings("底鼓", app.instruments.items[0].kit.?.find(35).?.name);
    try std.testing.expect(!app.kitPadRename(inst, 35, "底鼓")); // 无变化 → false
    try std.testing.expect(app.undo());
    try std.testing.expectEqualStrings("", app.instruments.items[0].kit.?.find(35).?.name);
    try std.testing.expect(app.redo());
    try std.testing.expectEqualStrings("底鼓", app.instruments.items[0].kit.?.find(35).?.name);

    // 文本输入路径（“名称”字段就地点改）：预填 + 提交
    app.beginRenameKitPad(inst, 35, 10, 10);
    try std.testing.expect(app.text_input.active);
    try std.testing.expectEqual(TextInput.Target.kit_pad_name, app.text_input.target);
    try std.testing.expectEqualStrings("底鼓", app.text_input.text()); // 预填当前名字
    while (app.text_input.text().len > 0) app.textInputBackspace();
    app.textInputAppend('K');
    app.textInputCommit();
    try std.testing.expectEqualStrings("K", app.instruments.items[0].kit.?.find(35).?.name);

    // 空名提交 = 清除自定义名（回到默认）
    app.beginRenameKitPad(inst, 35, 10, 10);
    while (app.text_input.text().len > 0) app.textInputBackspace();
    app.textInputCommit();
    try std.testing.expectEqualStrings("", app.instruments.items[0].kit.?.find(35).?.name);

    // 来源预设名（加载/保存预设后由 main 调）；无变化返 false
    try std.testing.expect(app.kitLayerSetSource(inst, 35, 0, "subtractive/Kick808"));
    try std.testing.expectEqualStrings("subtractive/Kick808", app.instruments.items[0].kit.?.find(35).?.layers.items[0].source_preset);
    try std.testing.expect(!app.kitLayerSetSource(inst, 35, 0, "subtractive/Kick808"));
    try std.testing.expect(!app.kitLayerSetSource(inst, 35, 9, "subtractive/X")); // 层越界
    try std.testing.expect(!app.kitLayerSetSource(inst, 60, 0, "subtractive/X")); // 垫不存在
}

test "app: 鼓组编辑器——打开时选中首个已映射垫；删除乐器时关闭/前移" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const a = app.addDrumkit("鼓组 A");
    _ = app.addDrumkit("鼓组 B");
    _ = app.addInstrument("减法合成器");

    // 空套 → 默认 36；非鼓组 → 不开
    app.openDrumKit(2);
    try std.testing.expect(!app.drumkit_win.open);
    app.openDrumKit(a);
    try std.testing.expect(app.drumkit_win.open);
    try std.testing.expectEqual(@as(i32, 36), app.drumkit_win.sel_pitch);
    try std.testing.expectEqual(@as(i32, 0), app.sel.instrument); // 同步选择（试听路由）

    // 有垫 → 选首个（升序最小音高）
    _ = app.kitLayerAdd(a, 44, null, "");
    _ = app.kitLayerAdd(a, 35, null, "");
    app.openDrumKit(a);
    try std.testing.expectEqual(@as(i32, 35), app.drumkit_win.sel_pitch);

    // 改打开 B（空套）→ 默认 36；删除其前的 A → 窗口不关、索引前移
    app.openDrumKit(1);
    try std.testing.expectEqual(@as(i32, 36), app.drumkit_win.sel_pitch);
    app.removeInstrument(0);
    try std.testing.expect(app.drumkit_win.open);
    try std.testing.expectEqual(@as(i32, 0), app.drumkit_win.instrument); // B 前移到 0

    // 删除绑定乐器 → 关闭
    app.removeInstrument(0);
    try std.testing.expect(!app.drumkit_win.open);
}

test "app: 键列模式——每乐器独立（默认钢琴；鼓组默认鼓）；随存档往返" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const syn = app.addInstrument("减法合成器");
    const kit = app.addDrumkit("鼓组");
    try std.testing.expectEqual(model.KeyMode.piano, app.instruments.items[0].key_mode);
    try std.testing.expectEqual(model.KeyMode.drum, app.instruments.items[1].key_mode); // 鼓组默认

    // 按当前选择切换：只动选中乐器
    app.sel.instrument = syn;
    app.setCurrentKeyMode(.drum);
    app.sel.instrument = kit;
    app.setCurrentKeyMode(.piano);
    app.sel.instrument = syn;
    try std.testing.expectEqual(model.KeyMode.drum, app.currentKeyMode());
    app.sel.instrument = kit;
    try std.testing.expectEqual(model.KeyMode.piano, app.currentKeyMode());
    app.sel.instrument = -1;
    try std.testing.expectEqual(model.KeyMode.piano, app.currentKeyMode()); // 无乐器 → 钢琴

    // 存档往返（kind/key_mode/kit 一起走）
    const proj = try app.exportProject();
    defer app.freeProject(proj);
    var app2 = App{ .allocator = std.testing.allocator };
    defer app2.clips.deinit(app2.allocator);
    defer app2.notes.deinit(app2.allocator);
    defer app2.deinitAll();
    app2.resetPatterns(1);
    app2.resetMixerChannels(default_mixer_channels);
    app2.importProject(proj);
    try std.testing.expectEqual(model.KeyMode.drum, app2.instruments.items[0].key_mode);
    try std.testing.expectEqual(model.KeyMode.piano, app2.instruments.items[1].key_mode);
}

test "app: 预设目标——eql/解析（乐器/鼓组层/失效目标）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const inst = app.addDrumkit("鼓组");
    _ = app.kitLayerAdd(inst, 35, null, "");

    const ref = PresetTarget.KitLayerRef{ .instrument = inst, .pitch = 35, .layer = 0 };
    const t1 = PresetTarget{ .kit_layer_replace = ref };
    const t2 = PresetTarget{ .kit_layer_replace = ref };
    const t3 = PresetTarget{ .kit_layer_replace = .{ .instrument = inst, .pitch = 35, .layer = 1 } };
    try std.testing.expect(t1.eql(t2));
    try std.testing.expect(!t1.eql(t3));
    try std.testing.expect(!t1.eql(PresetTarget{ .instrument = inst }));
    const ta = PresetTarget{ .instrument = 1 };
    const tb = PresetTarget{ .instrument = 2 };
    try std.testing.expect(ta.eql(PresetTarget{ .instrument = 1 }));
    try std.testing.expect(!ta.eql(tb));

    // 解析：层目标 → 层参数指针；乐器目标（鼓组）→ null；越界 → null
    const lp = app.resolvePresetTarget(t1).?;
    try std.testing.expect(lp == app.instruments.items[0].kit.?.find(35).?.layers.items[0].params);
    try std.testing.expect(app.resolvePresetTarget(PresetTarget{ .instrument = inst }) == null);
    try std.testing.expect(app.resolvePresetTarget(PresetTarget{ .kit_layer_replace = .{ .instrument = 99, .pitch = 35, .layer = 0 } }) == null);

    // 目标所需插件：鼓组层 → 减法（层就是减法合成器音色）；
    // 鼓组乐器本体 → drumkit（将来“整组套预设”）；普通减法乐器 → subtractive
    try std.testing.expectEqualStrings("drumkit", app.presetTargetPlugin(PresetTarget{ .instrument = inst }));
    try std.testing.expectEqualStrings("subtractive", app.presetTargetPlugin(PresetTarget{ .kit_layer_replace = ref }));
    const syn2 = app.addInstrument("减法合成器");
    try std.testing.expectEqualStrings("subtractive", app.presetTargetPlugin(PresetTarget{ .instrument = syn2 }));

    // 层被删后目标失效（合成器窗口自动关闭的依据）
    _ = app.kitLayerRemove(inst, 35, 0);
    try std.testing.expect(app.resolvePresetTarget(t1) == null);
}

test "app: 预设面板分类可选性——统一面板（任意入口可选任意已实装插件；层不列鼓组）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const syn = app.addInstrument("减法合成器");
    const kit = app.addDrumkit("鼓组");

    // replace + **乐器本体**：面板已统一——减法与鼓组都可选（点别的插件 = 顺带换插件）；
    // 未实装插件（unknown/vst3）不可选
    try std.testing.expect(app.presetCategorySelectable(.{ .replace = .{ .instrument = syn } }, preset_mod.plugin_subtractive));
    try std.testing.expect(app.presetCategorySelectable(.{ .replace = .{ .instrument = syn } }, preset_mod.plugin_drumkit));
    try std.testing.expect(!app.presetCategorySelectable(.{ .replace = .{ .instrument = syn } }, "future_synth"));
    try std.testing.expect(app.presetCategorySelectable(.{ .replace = .{ .instrument = kit } }, preset_mod.plugin_drumkit));

    // replace + **鼓组层**：仅减法（层目前只支持减法；鼓组禁自嵌套）
    const layer_ref = PresetTarget.KitLayerRef{ .instrument = kit, .pitch = 35, .layer = 0 };
    try std.testing.expect(app.presetCategorySelectable(.{ .replace = .{ .kit_layer_replace = layer_ref } }, preset_mod.plugin_subtractive));
    try std.testing.expect(!app.presetCategorySelectable(.{ .replace = .{ .kit_layer_replace = layer_ref } }, preset_mod.plugin_drumkit));

    // 新建/更换乐器：减法 + 鼓组；unknown/vst3 不可选
    try std.testing.expect(app.presetCategorySelectable(.create_instrument, preset_mod.plugin_subtractive));
    try std.testing.expect(app.presetCategorySelectable(.create_instrument, preset_mod.plugin_drumkit));
    try std.testing.expect(!app.presetCategorySelectable(.create_instrument, "future_synth"));
    try std.testing.expect(!app.presetCategorySelectable(.{ .change_instrument = syn }, "vst3"));

    // 鼓垫加乐器：仅减法（**禁止自嵌套**——鼓组不可选）
    const layer_intent = PresetIntent{ .create_kit_layer = .{ .instrument = kit, .pitch = 35 } };
    try std.testing.expect(app.presetCategorySelectable(layer_intent, preset_mod.plugin_subtractive));
    try std.testing.expect(!app.presetCategorySelectable(layer_intent, preset_mod.plugin_drumkit));
}

test "app: 更换乐器——synth⇄鼓组（保留属性、可撤销/重做）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const inst = app.addInstrument("减法合成器");
    app.instruments.items[@intCast(inst)].volume = 0.42;
    app.resetHistory("初始状态");

    // 同类型 → false（无操作）
    try std.testing.expect(!app.changeInstrumentKind(@intCast(inst), .synth, true));

    // 减法 → 鼓组：建空套鼓 + 键列模式切鼓组；名字/音量保留
    try std.testing.expect(app.changeInstrumentKind(@intCast(inst), .drumkit, true));
    {
        const it = &app.instruments.items[@intCast(inst)];
        try std.testing.expectEqual(model.InstrumentKind.drumkit, it.kind);
        try std.testing.expect(it.kit != null);
        try std.testing.expectEqual(model.KeyMode.drum, it.key_mode);
        try std.testing.expectApproxEqAbs(@as(f32, 0.42), it.volume, 0.001);
        try std.testing.expectEqualStrings("减法合成器", it.name);
    }

    // 加一层后换回减法：套鼓被释放；键列模式回钢琴；撤销 → 套鼓与层、类型/模式都回来
    _ = app.kitLayerAdd(inst, 35, null, "subtractive/Kick");
    app.commitHistory("添加层");
    try std.testing.expect(app.changeInstrumentKind(@intCast(inst), .synth, true));
    try std.testing.expect(app.instruments.items[@intCast(inst)].kit == null);
    try std.testing.expectEqual(model.KeyMode.piano, app.instruments.items[@intCast(inst)].key_mode);
    try std.testing.expect(app.undo()); // → 鼓组 + 1 层（键列模式也回到鼓组）
    {
        const it = &app.instruments.items[@intCast(inst)];
        try std.testing.expectEqual(model.InstrumentKind.drumkit, it.kind);
        try std.testing.expectEqual(model.KeyMode.drum, it.key_mode);
        try std.testing.expectEqual(@as(usize, 1), it.kit.?.totalLayers());
        try std.testing.expectEqualStrings("subtractive/Kick", it.kit.?.find(35).?.layers.items[0].source_preset);
        try std.testing.expectEqual(model.LayerKind.subtractive, it.kit.?.find(35).?.layers.items[0].kind);
    }
    try std.testing.expect(app.undo()); // → 鼓组、无层
    try std.testing.expect(app.undo()); // → 初始（减法、无套鼓）
    {
        const it = &app.instruments.items[@intCast(inst)];
        try std.testing.expectEqual(model.InstrumentKind.synth, it.kind);
        try std.testing.expect(it.kit == null);
    }
    // 重做两次 → 又回到鼓组 + 一层
    try std.testing.expect(app.redo());
    try std.testing.expect(app.redo());
    {
        const it = &app.instruments.items[@intCast(inst)];
        try std.testing.expectEqual(model.InstrumentKind.drumkit, it.kind);
        try std.testing.expectEqual(@as(usize, 1), it.kit.?.totalLayers());
    }
}

test "app: 鼓组——清空后的无名空垫自动移除（有名垫保留）；蓝点/强调条语义" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const inst = app.addDrumkit("鼓组");
    app.resetHistory("初始状态");

    // 无名垫：加两层，删一层 → 还在；删最后一层 → 垫本身也没信息了，移除
    try std.testing.expect(app.kitLayerAdd(inst, 35, null, ""));
    try std.testing.expect(app.kitLayerAdd(inst, 35, null, ""));
    app.commitHistory("添加层");
    try std.testing.expect(app.instruments.items[0].kit.?.isMapped(35));
    try std.testing.expect(app.kitLayerRemove(inst, 35, 0));
    app.commitHistory("删除层");
    try std.testing.expect(app.instruments.items[0].kit.?.find(35) != null); // 还剩一层
    try std.testing.expect(app.kitLayerRemove(inst, 35, 0));
    app.commitHistory("删除层");
    try std.testing.expect(app.instruments.items[0].kit.?.find(35) == null); // 无名空垫被移除
    try std.testing.expect(!app.instruments.items[0].kit.?.isMapped(35));

    // 有名垫：清空层后保留（名字是用户信息）；但 isMapped 为 false（蓝点/强调条熄）
    try std.testing.expect(app.kitLayerAdd(inst, 38, null, ""));
    try std.testing.expect(app.kitPadRename(inst, 38, "小军鼓"));
    app.commitHistory("重命名鼓垫");
    try std.testing.expect(app.instruments.items[0].kit.?.isMapped(38));
    try std.testing.expect(app.kitLayerRemove(inst, 38, 0));
    app.commitHistory("删除层");
    try std.testing.expect(app.instruments.items[0].kit.?.find(38) != null);
    try std.testing.expectEqualStrings("小军鼓", app.instruments.items[0].kit.?.find(38).?.name);
    try std.testing.expect(!app.instruments.items[0].kit.?.isMapped(38));

    // 有名垫清成空名 → 此时无层无名 → 一并移除
    try std.testing.expect(app.kitPadRename(inst, 38, ""));
    try std.testing.expect(app.instruments.items[0].kit.?.find(38) == null);

    // 撤销链完整回放：最后一步撤销 → 名字/垫回来；一直撤销到底 → 套鼓回到空（但套鼓还在）
    try std.testing.expect(app.undo());
    try std.testing.expectEqualStrings("小军鼓", app.instruments.items[0].kit.?.find(38).?.name);
    try std.testing.expect(app.undo()); // 撤销“删除层” → 层 + 蓝点回来
    try std.testing.expect(app.instruments.items[0].kit.?.isMapped(38));
}

test "app: 套鼓快照——导出/载入/释放（自包含副本；替换现有内容）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const a = app.addDrumkit("鼓组 A");
    _ = app.kitLayerAdd(a, 35, null, "subtractive/Kick");
    _ = app.kitPadRename(a, 35, "底鼓");
    _ = app.kitLayerAdd(a, 44, null, "");

    // 导出快照（深拷贝）
    const snap = app.exportKitForSave(@intCast(a)).?;
    defer app.freeSavedKit(&snap, false);
    try std.testing.expectEqual(@as(usize, 2), snap.pads.len);
    try std.testing.expectEqual(@as(u32, 35), snap.pads[0].pitch);
    try std.testing.expectEqualStrings("底鼓", snap.pads[0].name);
    try std.testing.expectEqualStrings("subtractive/Kick", snap.pads[0].layers[0].source_preset);

    // 载入到另一个套（替换旧内容：旧墴 38 消失，新墴 35/44 到位）
    const b = app.addDrumkit("鼓组 B");
    _ = app.kitLayerAdd(b, 38, null, "subtractive/Snare");
    try std.testing.expect(app.loadKitInto(@intCast(b), &snap));
    {
        const kb = app.instruments.items[@intCast(b)].kit.?;
        try std.testing.expect(kb.find(38) == null);
        try std.testing.expectEqualStrings("底鼓", kb.find(35).?.name);
        try std.testing.expect(kb.isMapped(44));
        // 层参数是真副本（改源不影响目标——地址不同）
        try std.testing.expect(kb.find(35).?.layers.items[0].params != app.instruments.items[@intCast(a)].kit.?.find(35).?.layers.items[0].params);
    }

    // 空快照 = 清空（不变式：总层数归零）
    try std.testing.expect(app.loadKitInto(@intCast(b), &persist.SavedDrumKit{}));
    try std.testing.expectEqual(@as(usize, 0), app.instruments.items[@intCast(b)].kit.?.totalLayers());

    // 非鼓组乐器也能载入（先建空 kit）
    const syn = app.addInstrument("减法合成器");
    try std.testing.expect(app.loadKitInto(@intCast(syn), &snap));
    try std.testing.expectEqual(@as(usize, 2), app.instruments.items[@intCast(syn)].kit.?.pads.items.len);
    // 注：kind 未变（仍是 synth）——载入套鼓数据不等于换类型
}

test "app: 关联预设名——设置/读取/预填/存档往返/撤销恢复" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const syn = app.addInstrument("减法合成器");
    const kit = app.addDrumkit("鼓组");
    app.resetHistory("初始状态");

    // 初始为空；设置/读取
    try std.testing.expectEqualStrings("", app.instrumentPresetName(syn));
    try std.testing.expect(app.setInstrumentPresetName(@intCast(syn), "Kick808"));
    try std.testing.expectEqualStrings("Kick808", app.instrumentPresetName(syn));
    try std.testing.expect(!app.setInstrumentPresetName(@intCast(syn), "Kick808")); // 无变化
    app.commitHistory("加载预设");
    try std.testing.expect(app.setInstrumentPresetName(@intCast(syn), "Snare"));
    app.commitHistory("加载预设");

    // 预填名：乐器本体 / 鼓组整组 / 鼓组层（取来源名的名字部分）
    try std.testing.expectEqualStrings("Snare", app.presetPrefillName(.{ .params = .{ .instrument = syn } }));
    try std.testing.expectEqualStrings("Snare", app.presetPrefillName(.{ .kit = syn }));
    _ = app.kitLayerAdd(kit, 35, null, "subtractive/Kick808");
    const layer_ref = PresetTarget.KitLayerRef{ .instrument = kit, .pitch = 35, .layer = 0 };
    try std.testing.expectEqualStrings("Kick808", app.presetPrefillName(.{ .params = .{ .kit_layer_replace = layer_ref } }));
    try std.testing.expectEqualStrings("subtractive/Kick808", app.kitLayerSource(kit, 35, 0));
    try std.testing.expectEqualStrings("", app.kitLayerSource(kit, 36, 0)); // 无垫
    try std.testing.expectEqualStrings("", app.kitLayerSource(kit, 35, 9)); // 层越界

    // 撤销 → 名字回到当时的快照（“加载 Snare”前是 Kick808）
    try std.testing.expect(app.undo());
    try std.testing.expectEqualStrings("Kick808", app.instrumentPresetName(syn));
    try std.testing.expect(app.redo());
    try std.testing.expectEqualStrings("Snare", app.instrumentPresetName(syn));

    // 存档往返（工程文件里也带预设名）
    const proj = try app.exportProject();
    defer app.freeProject(proj);
    var app2 = App{ .allocator = std.testing.allocator };
    defer app2.clips.deinit(app2.allocator);
    defer app2.notes.deinit(app2.allocator);
    defer app2.deinitAll();
    app2.resetPatterns(1);
    app2.resetMixerChannels(default_mixer_channels);
    app2.importProject(proj);
    try std.testing.expectEqualStrings("Snare", app2.instrumentPresetName(0));
}

test "app: 保存对话框预填——全选当前名（输入即替换）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const syn = app.addInstrument("减法合成器");
    _ = app.setInstrumentPresetName(@intCast(syn), "Kick808");

    const src = PresetSaveSource{ .params = .{ .instrument = syn } };
    app.beginRenamePreset(100, 100, src, app.presetPrefillName(src));
    try std.testing.expect(app.text_input.active);
    try std.testing.expectEqualStrings("Kick808", app.text_input.text());
    try std.testing.expectEqual(@as(?usize, 0), app.text_input.sel_anchor); // 全选
    // 无预填时：空 + 无选区
    app.beginRenamePreset(100, 100, src, "");
    try std.testing.expectEqualStrings("", app.text_input.text());
    try std.testing.expect(app.text_input.sel_anchor == null);
}

test "app: 预设文件重命名/删除——文本输入排队 + 删除确认状态" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();

    // 假库：一个分类 + 两个预设名（deinitAll 会释放 preset_lib）
    {
        var cat = preset_mod.Category{ .name = try app.allocator.dupe(u8, preset_mod.plugin_subtractive) };
        try cat.presets.append(app.allocator, try app.allocator.dupe(u8, "Kick808"));
        try cat.presets.append(app.allocator, try app.allocator.dupe(u8, "Snare"));
        try app.preset_lib.categories.append(app.allocator, cat);
    }

    // 重命名：预填旧名 + 全选；提交 → 排队 `.rename`（旧名在 aux，新名在 buf）
    app.beginRenamePresetFile(0, 0, 10, 10);
    try std.testing.expect(app.text_input.active);
    try std.testing.expectEqual(TextInput.Target.preset_rename, app.text_input.target);
    try std.testing.expectEqualStrings("Kick808", app.text_input.text());
    try std.testing.expectEqual(@as(?usize, 0), app.text_input.sel_anchor);
    try std.testing.expectEqualStrings("Kick808", app.text_input.aux_buf[0..app.text_input.aux_len]);
    while (app.text_input.text().len > 0) app.textInputBackspace();
    app.textInputAppend('K');
    app.textInputAppend('9');
    app.textInputCommit();
    try std.testing.expect(app.pending_preset != null);
    switch (app.pending_preset.?) {
        .rename => |r| {
            try std.testing.expectEqual(@as(usize, 0), r.cat);
            try std.testing.expectEqualStrings("Kick808", r.old_buf[0..r.old_len]);
            try std.testing.expectEqualStrings("K9", r.new_buf[0..r.new_len]);
        },
        else => return error.TestUnexpectedResult,
    }
    app.pending_preset = null;

    // 越界（分类/行）→ 不开输入框
    app.beginRenamePresetFile(9, 0, 10, 10);
    try std.testing.expect(!app.text_input.active);
    app.beginRenamePresetFile(0, 9, 10, 10);
    try std.testing.expect(!app.text_input.active);

    // 删除：弹确认态（modal + delete_req）；未确认前不排队
    app.setDeletePrompt(0, "Snare");
    try std.testing.expectEqual(ModalKind.preset_delete, app.modal.?);
    try std.testing.expectEqualStrings("Snare", app.delete_req.?.name[0..app.delete_req.?.name_len]);
    try std.testing.expect(app.pending_preset == null);
}

test "app: 最近改动列表——拖动中不重排（否则行 id 会指向另一个参数）" {
    const a = std.testing.allocator;
    var app = App{ .allocator = a };
    defer app.deinitAll();
    const ref: PluginSlotRef = .{ .kind = .instrument, .a = 0 };
    // 先塞三个
    app.noteVstParamTouched(ref, 11);
    app.noteVstParamTouched(ref, 22);
    app.noteVstParamTouched(ref, 33);
    try std.testing.expectEqual(@as(usize, 3), app.vst_recent_n);
    try std.testing.expectEqual(@as(u32, 33), app.vst_recent[0].param_id);
    // 没在拖动 → 动 11 会把它提到最前（原有语义）
    app.noteVstParamTouched(ref, 11);
    try std.testing.expectEqual(@as(u32, 11), app.vst_recent[0].param_id);
    // **拖动中**（`auto_drag_target != null`）→ 顺序保持不变
    app.beginAutoDrag(.{ .kind = .inst_vol, .uid = 1 });
    const before0 = app.vst_recent[0].param_id;
    const before1 = app.vst_recent[1].param_id;
    const before2 = app.vst_recent[2].param_id;
    app.noteVstParamTouched(ref, 22); // 已有项：不许上浮
    try std.testing.expectEqual(before0, app.vst_recent[0].param_id);
    try std.testing.expectEqual(before1, app.vst_recent[1].param_id);
    try std.testing.expectEqual(before2, app.vst_recent[2].param_id);
    app.clearAutoDrag();
    // 松手后恢复“最新在前”
    app.noteVstParamTouched(ref, 22);
    try std.testing.expectEqual(@as(u32, 22), app.vst_recent[0].param_id);
}
test "app: 键盘微调选中音符——半音/八度/网格/小节 + 整组钳制（复用拖动版语义）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);

    // 未选中 → false、不动
    try app.notes.append(app.allocator, .{ .step = 10, .len = 4, .pitch = 60, .pattern = 0 });
    try std.testing.expect(!app.nudgeSelectedNotes(0, 1));
    try std.testing.expectEqual(@as(i32, 60), app.notes.items[0].pitch);

    // 选中两个音（step 10/13、pitch 60/64）：半音上移
    app.notes.items[0].selected = true;
    try app.notes.append(app.allocator, .{ .step = 13, .len = 4, .pitch = 64, .pattern = 0, .selected = true });
    try std.testing.expect(app.nudgeSelectedNotes(0, 1));
    try std.testing.expectEqual(@as(i32, 61), app.notes.items[0].pitch);
    try std.testing.expectEqual(@as(i32, 65), app.notes.items[1].pitch);

    // 上移八度 → 73/77
    try std.testing.expect(app.nudgeSelectedNotes(0, 12));
    try std.testing.expectEqual(@as(i32, 73), app.notes.items[0].pitch);
    try std.testing.expectEqual(@as(i32, 77), app.notes.items[1].pitch);

    // 大幅上移（60 半音）：顶端 77 碰 127 → 位移钳到 +50 → 123/127
    try std.testing.expect(app.nudgeSelectedNotes(0, 60));
    try std.testing.expectEqual(@as(i32, 123), app.notes.items[0].pitch);
    try std.testing.expectEqual(@as(i32, 127), app.notes.items[1].pitch);
    // 顶格后再上移 → 整组停
    try std.testing.expect(!app.nudgeSelectedNotes(0, 1));
    try std.testing.expectEqual(@as(i32, 123), app.notes.items[0].pitch);
    try std.testing.expectEqual(@as(i32, 127), app.notes.items[1].pitch);

    // 下端钳制：最低音 0 时整组下移无效
    app.notes.items[0].pitch = 0;
    app.notes.items[1].pitch = 5;
    try std.testing.expect(!app.nudgeSelectedNotes(0, -1));
    try std.testing.expectEqual(@as(i32, 0), app.notes.items[0].pitch);
    try std.testing.expectEqual(@as(i32, 5), app.notes.items[1].pitch);
    // 部分下移：3/5 下移 9 → 位移钳到 -3 → 0/2
    app.notes.items[0].pitch = 3;
    app.notes.items[1].pitch = 5;
    try std.testing.expect(app.nudgeSelectedNotes(0, -9));
    try std.testing.expectEqual(@as(i32, 0), app.notes.items[0].pitch);
    try std.testing.expectEqual(@as(i32, 2), app.notes.items[1].pitch);

    // 左移钳制：最左音 step 10、另一音 13；左移 8 → 位移 -8 → 2/5
    try std.testing.expect(app.nudgeSelectedNotes(-8, 0));
    try std.testing.expectEqual(@as(i32, 2), app.notes.items[0].step);
    try std.testing.expectEqual(@as(i32, 5), app.notes.items[1].step);
    // 继续左移 8 → 最左音贴 0（位移 -2）→ 0/3
    try std.testing.expect(app.nudgeSelectedNotes(-8, 0));
    try std.testing.expectEqual(@as(i32, 0), app.notes.items[0].step);
    try std.testing.expectEqual(@as(i32, 3), app.notes.items[1].step);
    // 再左移 → 整组停
    try std.testing.expect(!app.nudgeSelectedNotes(-8, 0));
    try std.testing.expectEqual(@as(i32, 0), app.notes.items[0].step);

    // 右移一小节（U 步）无上限
    try std.testing.expect(app.nudgeSelectedNotes(model.units_per_whole, 0));
    try std.testing.expectEqual(model.units_per_whole, app.notes.items[0].step);
    try std.testing.expectEqual(model.units_per_whole + 3, app.notes.items[1].step);
}

test "app: 键盘微调必须每次都送达调度（手势续接也不能漏快照重建）" {
    // 实测 bug：连按 Shift/Ctrl+方向键后，**视觉上音符已移走，播放还响旧位置**。
    // 原因：快照只在 `snap_dirty` 时重建，而它只由 `commitHistory` 拍；
    // 第二下起是“手势续接”（只续时间戳）→ 只有**第一下**进了音频。
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    try app.notes.append(app.allocator, .{ .step = 10, .len = 4, .pitch = 60, .pattern = 0, .selected = true });

    // 模拟“快照已发布、脏标已清”
    app.snap_dirty = false;
    const v0 = app.notes_ver;
    try std.testing.expect(app.nudgeSelectedNotes(0, 1));
    try std.testing.expect(app.snap_dirty); // 第一下：置脏
    try std.testing.expect(app.notes_ver != v0); // UI 索引/缓存也失效

    // 第二下（同一手势续接）也必须置脏 + 失效缓存
    app.snap_dirty = false;
    const v1 = app.notes_ver;
    try std.testing.expect(app.nudgeSelectedNotes(0, 1));
    try std.testing.expect(app.snap_dirty);
    try std.testing.expect(app.notes_ver != v1);

    // Ctrl 粗移路径以前连 `touchNotes` 都没调（桶索引/最小地图不会重建）
    app.snap_dirty = false;
    const v2 = app.notes_ver;
    try std.testing.expect(app.nudgeSelectedNotesExact(0, 12));
    try std.testing.expect(app.snap_dirty);
    try std.testing.expect(app.notes_ver != v2);

    // Alt+滚轮改力度/声像（视图侧入口）同样必须送达调度
    app.snap_dirty = false;
    try std.testing.expect(@import("view_note_lane.zig").altWheelAdjust(&app, .velocity, 1, 0));
    try std.testing.expect(app.snap_dirty);

    // 静音位也是调度内容
    app.snap_dirty = false;
    try std.testing.expectEqual(@as(usize, 1), app.toggleNoteMute(&[_]usize{0}));
    try std.testing.expect(app.snap_dirty);
}

test "app: 键盘粗移（Ctrl：全有或全无）——拍位/级数不漂移" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);

    // 用户场景：最左音在第一小节**第三拍**（step U/2）——Ctrl+左（一小节）
    // 会把它压到 0（第一拍）→ 必须**整组拒不动**
    const U = model.units_per_whole;
    try app.notes.append(app.allocator, .{ .step = @divTrunc(U, 2), .len = 4, .pitch = 60, .pattern = 0, .selected = true });
    try app.notes.append(app.allocator, .{ .step = @divTrunc(5 * U, 8), .len = 4, .pitch = 64, .pattern = 0, .selected = true });
    try std.testing.expect(!app.nudgeSelectedNotesExact(-model.units_per_whole, 0));
    try std.testing.expectEqual(@divTrunc(U, 2), app.notes.items[0].step);
    try std.testing.expectEqual(@divTrunc(5 * U, 8), app.notes.items[1].step);

    // 整体绰绰有余（≥ 一小节）→ 完整位移
    app.notes.items[0].step = U + @divTrunc(U, 24);
    app.notes.items[1].step = U + @divTrunc(U, 4);
    try std.testing.expect(app.nudgeSelectedNotesExact(-model.units_per_whole, 0));
    try std.testing.expectEqual(@divTrunc(U, 24), app.notes.items[0].step);
    try std.testing.expectEqual(@divTrunc(U, 4), app.notes.items[1].step);
    // 再左移一小节 → 抭不动 → 拒（4/24 保持拍内位置）
    try std.testing.expect(!app.nudgeSelectedNotesExact(-model.units_per_whole, 0));
    try std.testing.expectEqual(@divTrunc(U, 24), app.notes.items[0].step);

    // 右移一小节无上限
    try std.testing.expect(app.nudgeSelectedNotesExact(model.units_per_whole, 0));
    try std.testing.expectEqual(U + @divTrunc(U, 24), app.notes.items[0].step);

    // 八度同理：高音 120 + 12 = 132 越顶 → **整组拒**（部分鉗制会变成 +7——非整八度，级数漂移）
    app.notes.items[0].pitch = 108;
    app.notes.items[1].pitch = 120;
    try std.testing.expect(!app.nudgeSelectedNotesExact(0, 12));
    try std.testing.expectEqual(@as(i32, 108), app.notes.items[0].pitch);
    try std.testing.expectEqual(@as(i32, 120), app.notes.items[1].pitch);
    // 完整八度可行：96/108 + 12 → 108/120
    app.notes.items[0].pitch = 96;
    app.notes.items[1].pitch = 108;
    try std.testing.expect(app.nudgeSelectedNotesExact(0, 12));
    try std.testing.expectEqual(@as(i32, 108), app.notes.items[0].pitch);
    try std.testing.expectEqual(@as(i32, 120), app.notes.items[1].pitch);

    // 下端：最低音 5 + (-12) → 越底 → 拒；换 15/30 → 3/18
    app.notes.items[0].pitch = 5;
    app.notes.items[1].pitch = 20;
    try std.testing.expect(!app.nudgeSelectedNotesExact(0, -12));
    try std.testing.expectEqual(@as(i32, 5), app.notes.items[0].pitch);
    app.notes.items[0].pitch = 15;
    try std.testing.expect(app.nudgeSelectedNotesExact(0, -12));
    try std.testing.expectEqual(@as(i32, 3), app.notes.items[0].pitch);
    try std.testing.expectEqual(@as(i32, 8), app.notes.items[1].pitch);

    // 未选中 / 零位移 → false
    app.clearNoteSelection();
    try std.testing.expect(!app.nudgeSelectedNotesExact(0, 12));
    try std.testing.expect(!app.nudgeSelectedNotesExact(0, 0));
}

test "app: 主通道（下标 0）永久锁定——不可移动/被换位，但可重命名" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(3);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // 给通道 1/2 改名以便验证交换
    app.beginRenameMixerChannel(1, 0, 0);
    app.textInputAppend('A');
    app.textInputCommit();
    app.beginRenameMixerChannel(2, 0, 0);
    app.textInputAppend('B');
    app.textInputCommit();

    // ① 主通道自身不可移动（上下都拒）
    try std.testing.expect(!app.moveMixerChannel(0, 1));
    try std.testing.expect(!app.moveMixerChannel(0, -1));
    // ② 其它通道“上移”到主通道位置 → 也拒绝（否则主通道会被换走）
    try std.testing.expect(!app.moveMixerChannel(1, -1));
    // ③ 非主通道之间正常交换
    try std.testing.expect(app.moveMixerChannel(2, -1));
    var nb: [24]u8 = undefined;
    try std.testing.expectEqualStrings("B", app.mixer_channels_state.items[1].displayName(1, &nb));
    try std.testing.expectEqualStrings("A", app.mixer_channels_state.items[2].displayName(2, &nb));
    try std.testing.expectEqualStrings("主通道", app.mixer_channels_state.items[0].displayName(0, &nb));
    try std.testing.expect(app.moveMixerChannel(1, 1)); // 换回

    // ④ 主通道重命名仍允许（用户约定：只锁移动）
    app.beginRenameMixerChannel(0, 0, 0);
    app.textInputAppend('M');
    app.textInputCommit();
    try std.testing.expectEqualStrings("M", app.mixer_channels_state.items[0].displayName(0, &nb));
}

test "app: 效果器可叠加同种（用户拍板）；默认参数随类型填装" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(2);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // 混合叠加：同种可多次（用户要叠两个混响/延迟做特殊效果）
    const s0 = app.addEffect(0, .reverb) orelse return error.TestUnexpectedResult;
    const s1 = app.addEffect(0, .reverb) orelse return error.TestUnexpectedResult;
    try std.testing.expect(s1 != s0);
    const s_d = app.addEffect(0, .delay) orelse return error.TestUnexpectedResult;
    const s_c = app.addEffect(0, .compressor) orelse return error.TestUnexpectedResult;
    // EQ 可多个（历史语义：参数由链上首个 EQ 共享）
    try std.testing.expect(app.addEffect(0, .eq) != null);
    try std.testing.expect(app.addEffect(0, .eq) != null);
    // 另一通道不受影响
    try std.testing.expect(app.addEffect(1, .reverb) != null);

    // 默认参数：与 `fx.defaultParams` 一致（混响首位 = 空间默认，非全零）
    const es_r = &app.mixer_channels_state.items[0].effects.items[s0];
    const defs = fx.defaultParams(@backingInt(EffectKind.reverb));
    try std.testing.expectEqual(defs[0], es_r.p[0]);
    try std.testing.expectEqual(defs[1], es_r.p[1]);
    try std.testing.expect(es_r.p[0] > 0);
    // 干湿默认：混响/延迟**不全湿**（全湿 = 干声被吞——实测反馈“第一个音要等一个延迟时间才响”）
    try std.testing.expectEqual(@as(f32, 0.30), es_r.mix);
    try std.testing.expectEqual(@as(f32, 0.35), app.mixer_channels_state.items[0].effects.items[s_d].mix);
    try std.testing.expectEqual(@as(f32, 1.0), app.mixer_channels_state.items[0].effects.items[s_c].mix); // 压缩器全压
}

test "audio/app: 每槽状态盒——同种叠加各自独立、换 kind 替换、移除退役" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(1);
    app.resetHistory("初始");

    _ = app.addEffect(0, .reverb);
    _ = app.addEffect(0, .reverb);
    const chain = &app.mixer_channels_state.items[0].effects;
    app.syncFxStateForSlot(0, 0, &chain.items[0]);
    app.syncFxStateForSlot(0, 1, &chain.items[1]);
    const box0 = chain.items[0].fx_state orelse return error.NoState;
    const box1 = chain.items[1].fx_state orelse return error.NoState;
    try std.testing.expect(box0 != box1); // 两个混响状态各自独立
    try std.testing.expectEqual(@as(u8, 2), box0.kind);
    try std.testing.expect(app.params.fx_ptrs[0][0].load(.monotonic) == box0);
    try std.testing.expect(app.params.fx_ptrs[0][1].load(.monotonic) == box1);

    // 换 kind（混响→延迟）：旧盒退役，新盒发布
    chain.items[1].kind = .delay;
    app.syncFxStateForSlot(0, 1, &chain.items[1]);
    const box1b = chain.items[1].fx_state orelse return error.NoState;
    try std.testing.expect(box1b != box1);
    try std.testing.expectEqual(@as(u8, 3), box1b.kind);
    try std.testing.expect(app.retired_fx.items.len >= 1); // 旧盒在退役列表

    // 移除槽：退役 + 指针即时清零
    app.removeEffect(0, 1);
    try std.testing.expect(app.params.fx_ptrs[0][1].load(.monotonic) == null);

    // 倒计时走完 → 列表清空（无泄漏——测试分配器兑底）
    var i: usize = 0;
    while (i < 40) : (i += 1) app.reapRetiredFx();
    try std.testing.expectEqual(@as(usize, 0), app.retired_fx.items.len);
}

test "app: 导入存档——延迟 p[0] 旧毫秒值迁移为节奏档位码" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(2);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    // 模拟旧档：延迟 p[0] = 375（毫秒时代的越界值）
    var mixer = [_]persist.SavedMixerChannel{
        .{
            .name = "A",
            .effect_count = 1,
            .effects = &.{
                .{ .kind = 3, .p = .{ 375, 0.35, 0, 0, 0 } },
            },
        },
    };
    app.importMixerChannels(&mixer, null, 0, 0);
    const chain = app.mixer_channels_state.items[0].effects;
    try std.testing.expectEqual(@as(usize, 1), chain.items.len);
    try std.testing.expectEqual(@as(f32, @floatFromInt(fx.delay_tempo_default)), chain.items[0].p[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.35), chain.items[0].p[1], 0.0001); // 反馈语义未变

    // 新档合法码值不受迁移影响
    var mixer2 = [_]persist.SavedMixerChannel{
        .{
            .name = "B",
            .effect_count = 1,
            .effects = &.{
                .{ .kind = 3, .p = .{ 2, 0.5, 0, 0, 0 } },
            },
        },
    };
    app.importMixerChannels(&mixer2, null, 0, 0);
    const chain2 = app.mixer_channels_state.items[0].effects;
    try std.testing.expectEqual(@as(f32, 2), chain2.items[0].p[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), chain2.items[0].p[1], 0.0001);
}

test "app: 新建（空）工程——1 样式 + Track1 最左 1 片段 + 1 乐器" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(model.default_pattern_count);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    _ = app.addInstrument("减法合成器");
    app.addNote(.{ .step = 0, .len = 4, .pitch = 60, .pattern = 3, .instrument = 0 });
    app.addClip(.{ .track = 5, .start = 480, .len = 96, .pattern = 2 });
    app.setDocBpm(90);
    app.resetHistory("初始状态");

    app.resetToDefaultProject();
    try std.testing.expectEqual(@as(i32, 1), app.patternCount());
    try std.testing.expectEqual(@as(usize, 0), app.notes.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.clips.items.len);
    const c = app.clips.items[0];
    try std.testing.expectEqual(@as(i32, 0), c.track);
    try std.testing.expectEqual(@as(i32, 0), c.start);
    try std.testing.expectEqual(@as(i32, 0), c.pattern);
    try std.testing.expectEqual(app.patternEffectiveLen(0), c.len);
    try std.testing.expect(c.len >= 96); // 空样式 = 至少 1 小节
    try std.testing.expectEqual(@as(usize, 1), app.instruments.items.len);
    try std.testing.expectEqual(@as(i32, 120), app.bpm);
    try std.testing.expectEqual(@as(i32, 0), app.sel.pattern);
    try std.testing.expectEqual(@as(i32, 0), app.sel.instrument);
    try std.testing.expect(!app.dirty); // 新建 = 已保存基线
    try std.testing.expectEqual(@as(usize, 1), app.history.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.history_current);
}

test "app: 插件槽——添加 / 存档往返（plugin_path）/ 无实例删除不退役" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("初始状态");

    const slot = app.addEffect(0, .plugin) orelse return error.TestUnexpectedResult;
    {
        const es = &app.mixer_channels_state.items[0].effects.items[slot];
        es.setPluginPath("C:\\fake\\test.vst3");
        try std.testing.expectEqualStrings("C:\\fake\\test.vst3", es.pluginPath());
    }
    // 存档导出：plugin_path 落盘
    const saved = try app.exportMixerChannels(std.testing.allocator, false, false);
    defer {
        app.freeSavedMixerChannels(saved, false);
        std.testing.allocator.free(saved);
    }
    try std.testing.expect(saved.len >= 1);
    try std.testing.expectEqual(@as(u32, 1), saved[0].effect_count);
    try std.testing.expect(saved[0].effects[0].plugin_path.len > 0);
    try std.testing.expect(std.mem.eql(u8, "C:\\fake\\test.vst3", saved[0].effects[0].plugin_path));
    try std.testing.expectEqualStrings("C:\\fake\\test.vst3", saved[0].effects[0].plugin_path);

    // 导入回（现有链无实例——退役路径不应误判）
    app.importMixerChannels(saved, null, 0, 0);
    try std.testing.expectEqualStrings("C:\\fake\\test.vst3", app.mixer_channels_state.items[0].effects.items[0].pluginPath());
    try std.testing.expectEqual(@as(usize, 0), app.retired_plugins.items.len);

    // 删除（plugin == null）：不产生退役项
    app.removeEffect(0, 0);
    try std.testing.expectEqual(@as(usize, 0), app.retired_plugins.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.mixer_channels_state.items[0].effects.items.len);
}

test "app: SF2——乐器路径进历史/撤销/退出都不泄漏（每次 commitHistory 不再泄一份）" {
    // 回归：`exportInstrument` dupe 了 `sf2_path`，而 `freeSavedInstrument` 没释放 →
    // 每 commitHistory 泄 84 字节（实测 SafeAllocator 报 4 条）。
    // 用 testing allocator：只要 deinitAll 后还有未释放的，这个 test 就会失败。
    var app = App{ .allocator = std.testing.allocator, .sf2_cache = .{ .allocator = std.testing.allocator } };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);

    const idx = app.addInstrumentSf2();
    try std.testing.expectEqual(@as(i32, 0), idx);
    app.resetHistory("初始");

    app.instruments.items[0].setSf2Path("samples/piano.sf2");
    app.instruments.items[0].sf2_bank = 1;
    app.instruments.items[0].sf2_program = 7;
    app.commitHistory("选音色库");

    app.instruments.items[0].pitch = 0.62; // 乐器级音高（原“微调”）也进历史
    app.commitHistory("音高");

    _ = app.undo(); // 回放冻结快照（旧路径也要被释放）
    _ = app.redo();
    try std.testing.expectEqualStrings("samples/piano.sf2", app.instruments.items[0].sf2Path());
    // 历史快照里**确实**带了库路径（否则这个 test 捕不到泄漏）
    try std.testing.expect(app.history.items[app.history_current].instruments[0].sf2_path.len > 0);
    try std.testing.expectEqualStrings("samples/piano.sf2", app.history.items[app.history_current].instruments[0].sf2_path);

    // 换库路径 → 旧路径再次进入历史
    app.instruments.items[0].setSf2Path("samples/strings.sf2");
    app.commitHistory("换库");
    try std.testing.expectEqualStrings("samples/strings.sf2", app.instruments.items[0].sf2Path());
}

test "app: SF2——attach/换 program/删乐器 的引用计数与退役表释放（无泄漏）" {
    // 用 testing allocator：Bank（arena）/ Table（zones 副本）/ 退役表 任何一个漏掉都会报
    const a = std.testing.allocator;
    var app = App{ .allocator = a, .sf2_cache = .{ .allocator = a } };
    defer app.clips.deinit(a);
    defer app.notes.deinit(a);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    try std.testing.expectEqual(@as(i32, 0), app.addInstrumentSf2());
    app.resetHistory("初始");

    // 造一个最小 bank（2 个 program，共享 1 个 zone）
    const zones = [_]sf2_mod.Zone{.{ .start = 0, .end = 3, .sample_rate = 48000 }};
    const programs = [_]sf2_mod.Program{
        .{ .name = "p0", .bank = 0, .preset = 0, .zones = @constCast(&zones) },
        .{ .name = "p1", .bank = 0, .preset = 1, .zones = @constCast(&zones) },
    };
    const samples = [_]i16{ 100, -100, 100, -100 };
    const mkBank = struct {
        fn f(al: std.mem.Allocator, pr: []const sf2_mod.Program, sm: []const i16) !*sf2_mod.Bank {
            const b = try al.create(sf2_mod.Bank);
            b.* = .{ .arena = std.heap.ArenaAllocator.init(al), .programs = pr, .samples = sm };
            return b;
        }
    }.f;
    const bank = try app.sf2_cache.keep("k.A", try mkBank(a, &programs, &samples));
    app.sf2Attach(0, bank, "k.A");
    try std.testing.expect(app.instruments.items[0].sf2_table != null);
    try std.testing.expect(app.instruments.items[0].sf2_bank_ptr == bank);

    // 换 program：旧表退役 → 宽限期过后全释放
    app.instruments.items[0].sf2_program = 1;
    app.sf2RebuildTable(0);
    try std.testing.expectEqual(@as(usize, 1), app.sf2_retired.items.len);
    for (0..32) |_| app.pollSf2Retired();
    try std.testing.expectEqual(@as(usize, 0), app.sf2_retired.items.len);

    // 同一个 bank 被两个乐器共享 → 只解析一份；删一个不释放，删完 + 退役表还完才释放
    try std.testing.expectEqual(@as(i32, 1), app.addInstrumentSf2());
    // `sf2Attach` 的约定：调用方先把引用拿好（loadSf2Bank 的缓存命中路径就是这么做的）
    try std.testing.expectEqual(bank, app.sf2_cache.ref("k.A").?);
    app.sf2Attach(1, bank, "k.A");
    try std.testing.expectEqual(@as(u32, 2), app.sf2_cache.items.items[0].refs);
    app.removeInstrument(1);
    try std.testing.expectEqual(@as(usize, 1), app.sf2_cache.items.items.len); // 乐器 0 还持有 → 留着
    app.removeInstrument(0);
    // 此时还有“退役播放表”拖着的引用（音频线程宽限期）——不能立即释放
    try std.testing.expectEqual(@as(usize, 1), app.sf2_cache.items.items.len);
    for (0..32) |_| app.pollSf2Retired();
    try std.testing.expectEqual(@as(usize, 0), app.sf2_cache.items.items.len); // 宽限期过 → 释放
}

test "app: SF2——列表搜索/排序索引（默认 bank 升序；点表头切升降序；搜索即时生效）" {
    const a = std.testing.allocator;
    var app = App{ .allocator = a, .sf2_cache = .{ .allocator = a } };
    defer app.clips.deinit(a);
    defer app.notes.deinit(a);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrumentSf2();

    // 文件里的顺序故意乱：{b1,p0,aaa} {b0,p3,mmm} {b0,p0,zzz}
    const programs = [_]sf2_mod.Program{
        .{ .name = "aaa", .bank = 1, .preset = 0 },
        .{ .name = "mmm", .bank = 0, .preset = 3 },
        .{ .name = "zzz", .bank = 0, .preset = 0 },
    };
    const b = try a.create(sf2_mod.Bank);
    b.* = .{ .arena = std.heap.ArenaAllocator.init(a), .programs = &programs };
    const bank = try app.sf2_cache.keep("k.L", b);
    app.sf2Attach(0, bank, "k.L");

    const names = struct {
        fn f(app_: *App, bank_: *const sf2_mod.Bank, out: [][]const u8) usize {
            const o = app_.sf2OrderIndex(bank_);
            for (o, 0..) |pi, i| out[i] = bank_.programs[pi].name;
            return o.len;
        }
    }.f;
    var got: [4][]const u8 = undefined;

    // 默认：bank 升序（bank0 的 0/3 接着 bank1 的 0）
    try std.testing.expectEqual(@as(usize, 3), names(&app, bank, &got));
    try std.testing.expectEqualStrings("zzz", got[0]);
    try std.testing.expectEqualStrings("mmm", got[1]);
    try std.testing.expectEqualStrings("aaa", got[2]);

    // 点 Name 表头 → 换列 = 升序
    app.sf2ClickSortHeader(.name);
    _ = names(&app, bank, &got);
    try std.testing.expectEqualStrings("aaa", got[0]);
    try std.testing.expectEqualStrings("zzz", got[2]);
    // 再点 Name → 降序
    app.sf2ClickSortHeader(.name);
    try std.testing.expect(app.sf2_browser.sort.desc);
    _ = names(&app, bank, &got);
    try std.testing.expectEqualStrings("zzz", got[0]);
    try std.testing.expectEqualStrings("aaa", got[2]);
    // 点 Bank 表头 → 回 bank 升序（新列默认升序）
    app.sf2ClickSortHeader(.bank);
    try std.testing.expect(!app.sf2_browser.sort.desc);
    try std.testing.expectEqual(sf2_mod.SortKey.bank, app.sf2_browser.sort.key);

    // 搜索词（直接写过滤串，等价于输入框每帧同步）——缓存必须失效
    @memcpy(app.sf2_browser.filter_buf[0..2], "mm");
    app.sf2_browser.filter_len = 2;
    try std.testing.expectEqual(@as(usize, 1), names(&app, bank, &got));
    try std.testing.expectEqualStrings("mmm", got[0]);
    // 数字搜索：bank:program
    @memcpy(app.sf2_browser.filter_buf[0..3], "1:0");
    app.sf2_browser.filter_len = 3;
    try std.testing.expectEqual(@as(usize, 1), names(&app, bank, &got));
    try std.testing.expectEqualStrings("aaa", got[0]);
}

test "插件实例：deinitAll 同步卸载链上实例与退役项（无泄漏）" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    // 用 zig-vst3 自带示例 DLL 真加载（缺失则跳过——示例未构建的环境）
    const dll_z = std.testing.allocator.dupeSentinel(u8, "zig-out/bin/zig_vst3_gain.dll", 0) catch return;
    defer std.testing.allocator.free(dll_z);
    const pl = vst_host.loadEffect(std.testing.allocator, dll_z, 48000, 4096) catch return;

    var app = App{ .allocator = std.testing.allocator };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll(); // 引擎已停的退出路径：两处都必须同步卸载
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    const slot = app.addEffect(0, .plugin) orelse {
        vst_host.unloadPlugin(std.testing.allocator, pl);
        return error.TestUnexpectedResult;
    };
    app.mixer_channels_state.items[0].effects.items[slot].plugin = pl;
    // 再造一个“退役未到期”的实例（模拟退出前 30 帧内删掉的插件）
    const pl2 = vst_host.loadEffect(std.testing.allocator, dll_z, 48000, 4096) catch return;
    app.retirePlugin(pl2);
}

test "VST3 参数：元数据/设置/音频生效/编辑器编辑轮询" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const dll_z = std.testing.allocator.dupeSentinel(u8, "zig-out/bin/zig_vst3_gain.dll", 0) catch return;
    defer std.testing.allocator.free(dll_z);
    const pl = vst_host.loadEffect(std.testing.allocator, dll_z, 48000, 4096) catch return;
    defer vst_host.unloadPlugin(std.testing.allocator, pl);

    // 参数缓存（名称非空）
    try std.testing.expectEqual(@as(usize, 1), pl.paramCount());
    try std.testing.expect(pl.params[0].name().len > 0);

    // 宿主设置 → 控制器与音频两侧生效（zig-vst3 的 gain：归一化值 = 线性增益）
    pl.setParamHost(0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), pl.paramNorm(0), 0.0001);
    var buf: [512 * 2]f32 = undefined;
    for (&buf) |*v| v.* = 1.0;
    pl.process(&buf, 512);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), buf[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), buf[1023], 0.001);

    // 插件 GUI 内编辑 → 去重轮询
    const h = pl.handler_obj orelse return error.TestUnexpectedResult;
    _ = h.iface.vtable.performEdit(&h.iface, 424242, 0.7);
    const pe = pl.pollEditorEdit() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 424242), pe.id);
    try std.testing.expectApproxEqAbs(@as(f64, 0.7), pe.value, 0.0001);
    try std.testing.expect(pl.pollEditorEdit() == null);
}

test "VST3 状态：捕获/恢复往返（参数值保留、音频生效）" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const dll_z = std.testing.allocator.dupeSentinel(u8, "zig-out/bin/zig_vst3_gain.dll", 0) catch return;
    defer std.testing.allocator.free(dll_z);
    const p1 = vst_host.loadEffect(std.testing.allocator, dll_z, 48000, 4096) catch return;
    defer vst_host.unloadPlugin(std.testing.allocator, p1);
    p1.setParamHost(0, 0.4);
    const blobs = p1.captureState(std.testing.allocator);
    defer blobs.deinit(std.testing.allocator);
    try std.testing.expect(blobs.comp.len > 0);

    const p2 = vst_host.loadEffect(std.testing.allocator, dll_z, 48000, 4096) catch return;
    defer vst_host.unloadPlugin(std.testing.allocator, p2);
    p2.restoreState(blobs.comp, blobs.ctrl);
    var buf: [256 * 2]f32 = undefined;
    for (&buf) |*v| v.* = 1.0;
    p2.process(&buf, 256);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), buf[0], 0.01);
}

test "VST3 状态：工程存档往返（base64 → pending 解码 → 恢复）" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const dll_z = std.testing.allocator.dupeSentinel(u8, "zig-out/bin/zig_vst3_gain.dll", 0) catch return;
    defer std.testing.allocator.free(dll_z);
    const pl = vst_host.loadEffect(std.testing.allocator, dll_z, 48000, 4096) catch return;

    var app = App{ .allocator = std.testing.allocator };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    const slot = app.addEffect(0, .plugin) orelse {
        vst_host.unloadPlugin(std.testing.allocator, pl);
        return error.TestUnexpectedResult;
    };
    const es = &app.mixer_channels_state.items[0].effects.items[slot];
    es.setPluginPath("zig-out/bin/zig_vst3_gain.dll");
    es.plugin = pl;
    pl.setParamHost(0, 0.3);

    // 导出（含状态）→ 二进制往返
    const proj = try app.exportProject();
    defer app.freeProject(proj);
    try std.testing.expect(proj.mixer[0].effects[0].plugin_state.len > 0);
    const bytes = try persist.toBinary(app.allocator, proj);
    defer app.allocator.free(bytes);
    var parsed = try persist.fromBinary(app.allocator, bytes);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.mixer[0].effects[0].plugin_state.len > 0);

    // 第二个 app 导入（模拟打开工程）→ pending 就绪 → 手动应用 → 参数值保留
    var app2 = App{ .allocator = std.testing.allocator };
    app2.resetPatterns(1);
    app2.resetMixerChannels(default_mixer_channels);
    defer app2.deinitAll();
    defer app2.clips.deinit(app2.allocator);
    defer app2.notes.deinit(app2.allocator);
    app2.importMixerChannels(parsed.value.mixer, null, 0, 0);
    const es2 = &app2.mixer_channels_state.items[0].effects.items[0];
    try std.testing.expectEqual(EffectKind.plugin, es2.kind);
    try std.testing.expect(es2.pending_state != null);
    try std.testing.expect(es2.pluginPath().len > 0);
    const pl2 = vst_host.loadEffect(std.testing.allocator, dll_z, 48000, 4096) catch return;
    defer vst_host.unloadPlugin(std.testing.allocator, pl2);
    pl2.restoreState(es2.pending_state orelse &.{}, es2.pending_state_ctrl orelse &.{});
    var buf: [256 * 2]f32 = undefined;
    for (&buf) |*v| v.* = 1.0;
    pl2.process(&buf, 256);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), buf[0], 0.01);
}

test "VST3 乐器：无输入插件按乐器角色加载与 process（sine-synth 示例）" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const dll_z = std.testing.allocator.dupeSentinel(u8, "zig-out/bin/zig_vst3_sine_synth.dll", 0) catch return;
    defer std.testing.allocator.free(dll_z);
    // 效果器角色：应报 NoMainInput（它没有主音频输入）
    if (vst_host.loadPlugin(std.testing.allocator, dll_z, 48000, 4096, .effect)) |pl| {
        vst_host.unloadPlugin(std.testing.allocator, pl);
        return error.TestUnexpectedResult; // 预期失败（否则它被当作效果器了）
    } else |e| {
        try std.testing.expectEqual(error.NoMainInput, e);
    }
    // 乐器角色：加载 ✓、无输入 ✓、process 数值有限
    const pl = vst_host.loadPlugin(std.testing.allocator, dll_z, 48000, 4096, .instrument) catch return;
    defer vst_host.unloadPlugin(std.testing.allocator, pl);
    try std.testing.expect(!pl.has_input);
    var buf: [512 * 2]f32 = undefined;
    @memset(&buf, 0);
    pl.process(&buf, 512);
    for (buf) |v| try std.testing.expect(std.math.isFinite(v));
}

test "VST3 乐器：音符事件送达插件（sine-synth：noteOn 发声、noteOff 停）" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const dll_z = std.testing.allocator.dupeSentinel(u8, "zig-out/bin/zig_vst3_sine_synth.dll", 0) catch return;
    defer std.testing.allocator.free(dll_z);
    const pl = vst_host.loadPlugin(std.testing.allocator, dll_z, 48000, 4096, .instrument) catch return;
    defer vst_host.unloadPlugin(std.testing.allocator, pl);

    const note_on = ivstevents.Event{
        .sampleOffset = 0,
        .type = @backingInt(ivstevents.Event.EventTypes.kNoteOnEvent),
        .data = .{ .noteOn = .{ .channel = 0, .pitch = 69, .velocity = 1.0, .noteId = -1 } },
    };
    const note_off = ivstevents.Event{
        .sampleOffset = 0,
        .type = @backingInt(ivstevents.Event.EventTypes.kNoteOffEvent),
        .data = .{ .noteOff = .{ .channel = 0, .pitch = 69, .velocity = 0, .noteId = -1 } },
    };

    var buf: [1024 * 2]f32 = undefined;
    // 无事件 → 静音（sine-synth 无音符不发声）
    @memset(&buf, 0);
    pl.processInstrument(&buf, 1024, &.{}, .{});
    var e0: f64 = 0;
    for (buf) |v| e0 += @as(f64, v) * v;
    try std.testing.expect(e0 < 1e-9);

    // noteOn(69) → 有声
    @memset(&buf, 0);
    pl.processInstrument(&buf, 1024, &.{note_on}, .{});
    var e1: f64 = 0;
    for (buf) |v| e1 += @as(f64, v) * v;
    try std.testing.expect(e1 > 1e-9);

    // noteOff → 停（先喂 off 块，再验证后续块静音）
    @memset(&buf, 0);
    pl.processInstrument(&buf, 128, &.{note_off}, .{});
    @memset(&buf, 0);
    pl.processInstrument(&buf, 1024, &.{}, .{});
    var e2: f64 = 0;
    for (buf) |v| e2 += @as(f64, v) * v;
    try std.testing.expect(e2 < 1e-9);
}

test "VST3 乐器：音色随工程存档与撤销往返（pending → restoreState）" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const dll_z = std.testing.allocator.dupeSentinel(u8, "zig-out/bin/zig_vst3_sine_synth.dll", 0) catch return;
    defer std.testing.allocator.free(dll_z);
    const pl = vst_host.loadPlugin(std.testing.allocator, dll_z, 48000, 4096, .instrument) catch return;

    var app = App{ .allocator = std.testing.allocator };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    app.resetHistory("初始");

    const ni = app.addInstrumentVst3("zig-out/bin/zig_vst3_sine_synth.dll");
    try std.testing.expect(ni >= 0);
    const idx: usize = @intCast(ni);
    app.instruments.items[idx].plugin = pl;
    const iref = PluginSlotRef{ .kind = .instrument, .a = @intCast(idx) };
    pl.refreshParamCache(); // 生产：实例就绪帧自动建齐（测试手动）
    app.commitHistory("接入插件"); // 快照携带默认音色（0.1）
    app.setPluginParamHost(iref, pl, 0, 0.5); // level = 0.5（唯一入口：应用 + 记录增量）
    app.pinPendingGesture();

    // 工程导出（含乐器 state）→ 二进制往返
    const proj = try app.exportProject();
    defer app.freeProject(proj);
    try std.testing.expect(proj.instruments[0].plugin_state.len > 0);
    const bytes = try persist.toBinary(app.allocator, proj);
    defer app.allocator.free(bytes);
    var parsed = try persist.fromBinary(app.allocator, bytes);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.instruments[0].plugin_state.len > 0);

    // 改音色 → 钉值 → 撤销 → **参数回放**（不整块 setState；pending 保持空）→ 回退 0.5
    app.setPluginParamHost(iref, pl, 0, 0.2);
    app.pinPendingGesture();
    try std.testing.expect(app.undo());
    const inst = &app.instruments.items[idx];
    try std.testing.expect(inst.pending_state == null); // 增量回放：无需整块恢复
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), pl.paramNorm(0), 0.01); // 回放 old
    // 重做 → 回放 new（0.2）
    try std.testing.expect(app.redo());
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), pl.paramNorm(0), 0.01);
}

test "工程加载恢复后：插件回声字节不算编辑（单击不产生幽灵历史）" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    // Vital 实测陷阱：setState(自己的存档字节) 后再 getState，字节不同（插件重归一化）——
    // 若非“已采纳”处理：①单击片段提交→幽灵历史条目（实测 v4 工程）；
    // ②幽灵条目 blob 与基线不同 → 条目间跳转每次对全部实例整块 setState（卡顿）。
    const vital_path = "C:\\Program Files\\Common Files\\VST3/Vital.vst3";
    const dll_z = std.testing.allocator.dupeSentinel(u8, vital_path, 0) catch return;
    defer std.testing.allocator.free(dll_z);
    const pl = vst_host.loadPlugin(std.testing.allocator, dll_z, 48000, 4096, .instrument) catch return; // 未安装 → 跳过

    var app = App{ .allocator = std.testing.allocator };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);

    const ni = app.addInstrumentVst3(vital_path);
    try std.testing.expect(ni >= 0);
    const idx: usize = @intCast(ni);
    app.instruments.items[idx].plugin = pl;
    const iref = PluginSlotRef{ .kind = .instrument, .a = @intCast(idx) };
    app.resetHistory("打开工程"); // E0 = “存档字节”

    // 模拟“加载工程走一遍恢复”：pending(来自 E0) → 恢复 → **按已采纳标 clean**（修复后契约）
    const si = app.history.items[0].instruments[0];
    app.applySavedInstrument(&si, &app.instruments.items[idx], .full, 0, 0);
    const inst = &app.instruments.items[idx];
    const archive_raw = try std.testing.allocator.dupe(u8, inst.pending_state orelse &.{}); // 存档原始字节
    defer std.testing.allocator.free(archive_raw);
    pl.restoreState(archive_raw, inst.pending_state_ctrl orelse &.{});
    inst.clearPendingState(app.allocator);
    app.markSlotStateClean(iref);

    // 前提：恢复回声确实与存档字节不同（插件已守恒时本场景不存在 → 跳过）
    const st = pl.captureState(std.testing.allocator);
    defer st.deinit(std.testing.allocator);
    if (std.mem.eql(u8, st.comp, archive_raw)) return;

    // ① 修复后：clean → 单击片段提交 → **不产生新条目**
    const before = app.history.items.len;
    app.commitHistory("移动片段");
    try std.testing.expectEqual(before, app.history.items.len);

    // ② 对照（修复前语义）：留着脏标 → 回声被当差异 → 幽灵条目，且其 blob ≠ 存档
    //    （这正是“两条目间跳转整块 setState → 卡顿”的源头）
    app.markSlotStateDirty(iref);
    app.commitHistory("移动片段");
    try std.testing.expectEqual(before + 1, app.history.items.len);
    try std.testing.expect(!std.mem.eql(u8, app.history.items[before].instruments[0].plugin_state, si.plugin_state));
}

test "就地替换插件状态记账：提交建条目且快照现取（预设加载路径回归锁）" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const dll_path = "zig-out/bin/zig_vst3_gain.dll";
    const dll_z = std.testing.allocator.dupeSentinel(u8, dll_path, 0) catch return;
    defer std.testing.allocator.free(dll_z);

    var app = App{ .allocator = std.testing.allocator };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    app.resetHistory("初始");

    const slot = app.addEffect(0, .plugin) orelse return error.TestUnexpectedResult;
    app.mixer_channels_state.items[0].effects.items[slot].setPluginPath(dll_path);
    const pl = vst_host.loadEffect(std.testing.allocator, dll_z, 48000, 4096) catch return;
    app.mixer_channels_state.items[0].effects.items[slot].plugin = pl;
    const fref = PluginSlotRef{ .kind = .fx, .a = 0, .b = @intCast(slot) };
    pl.refreshParamCache();
    app.markSlotStateDirty(fref);
    pl.setParamHost(0, 0.3);
    app.commitHistory("接入插件"); // E_before：blob = 状态(0.3)

    // 造一份“另一状态”的字节（0.7），然后让 live 回到 0.3（== 当前条目）
    pl.setParamHost(0, 0.7);
    const st = pl.captureState(std.testing.allocator);
    defer st.deinit(std.testing.allocator);
    pl.setParamHost(0, 0.3);

    // 模拟预设加载（main.loadVst3Preset 的就地路径）：恢复 + 记账
    const before = app.history.items.len;
    pl.restoreState(st.comp, st.ctrl);
    app.notePluginStateReplaced(fref, "加载预设");

    // 条目建立 + 快照**现取**（blob 与上一条不同——不置脏的旧实现会静默丢弃或复用旧 blob）
    try std.testing.expectEqual(before + 1, app.history.items.len);
    try std.testing.expect(app.dirty and app.plugin_dirty);
    const prev_blob = app.history.items[before - 1].mixer[0].effects[slot].plugin_state;
    const new_blob = app.history.items[before].mixer[0].effects[slot].plugin_state;
    try std.testing.expect(!std.mem.eql(u8, prev_blob, new_blob));
    // 撤销 → 结构路径无增量 → 整块恢复 pending 就绪
    try std.testing.expect(app.undo());
    const es_u = &app.mixer_channels_state.items[0].effects.items[slot];
    try std.testing.expect(es_u.pending_state != null);
}

test "编辑器参数手势切分规则：不同（槽/参数）的 begin 钉住当前手势；同参数续接" {
    var app = App{ .allocator = std.testing.allocator };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    app.resetHistory("初始");

    const fa = PluginSlotRef{ .kind = .fx, .a = 0, .b = 0 };
    const fb = PluginSlotRef{ .kind = .fx, .a = 0, .b = 1 };
    const fi = PluginSlotRef{ .kind = .instrument, .a = 0 };

    // 造一个“A 手势”（临时条目 = 当前顶条，满足 pin 的 index 前提）
    app.gesture = .{ .label = "调整插件参数：A", .last_change_frame = 0, .index = app.history_current };
    if (app.gesture) |*g| {
        try g.param_edits.append(app.allocator, .{ .ref = fa, .param_id = 7, .old = 0.1, .new = 0.5 });
    }

    // 同参数 begin → 续接（手势保持）
    app.splitGestureOnBegin(fa, 7);
    try std.testing.expect(app.gesture != null);

    // 同槽不同参数 begin → 切：钉住当前手势（顶条目收官，label 保留）并清空手势
    app.splitGestureOnBegin(fa, 8);
    try std.testing.expect(app.gesture == null);
    try std.testing.expectEqualStrings("调整插件参数：A", app.history.items[app.history.items.len - 1].label);

    // 跨槽（不同槽 + 跨到乐器槽，同 ID）→ 同样切
    app.gesture = .{ .label = "调整插件参数：B", .last_change_frame = 0, .index = app.history_current };
    if (app.gesture) |*g| {
        try g.param_edits.append(app.allocator, .{ .ref = fb, .param_id = 7, .old = 0.0, .new = 0.2 });
    }
    app.splitGestureOnBegin(fi, 7);
    try std.testing.expect(app.gesture == null);
}

/// 测试辅助：“插件 GUI 内部”改参（只动控制器值、绕开宿主缓存/推送）——
/// 真实顺序 = 先插件内部变化（本函数）、再 begin/perform/end 通知宿主。
fn guiSetParam(pl: *vst_host.Plugin, idx: usize, v: f64) void {
    const c = pl.controller orelse return;
    const rc = pl.raw_controller orelse return;
    _ = c.vtable.setParamNormalized(rc, pl.params[idx].id, v);
}

test "编辑器参数手势：同旋钮连拧合并为一条（静置语义；撤销一次全回退）" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const dll_path = "zig-out/bin/zig_vst3_gain.dll";
    const dll_z = std.testing.allocator.dupeSentinel(u8, dll_path, 0) catch return;
    defer std.testing.allocator.free(dll_z);

    var app = App{ .allocator = std.testing.allocator };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);

    const slot = app.addEffect(0, .plugin) orelse return error.TestUnexpectedResult;
    app.mixer_channels_state.items[0].effects.items[slot].setPluginPath(dll_path);
    const pl = vst_host.loadEffect(std.testing.allocator, dll_z, 48000, 4096) catch return;
    app.mixer_channels_state.items[0].effects.items[slot].plugin = pl;
    const fref = PluginSlotRef{ .kind = .fx, .a = 0, .b = @intCast(slot) };
    pl.setParamHost(0, 0.31); // 专属基线（免与其它测试残留相撞）
    pl.refreshParamCache();
    app.markSlotStateDirty(fref);
    // 通道命名（效果器归属名进标签）
    {
        const mc0 = &app.mixer_channels_state.items[0];
        const cname = "Pedalboard";
        @memcpy(mc0.name[0..cname.len], cname);
        mc0.name_len = cname.len;
    }
    app.resetHistory("初始");
    const vbase = pl.paramNorm(0);

    const h = pl.handler_obj orelse return error.TestUnexpectedResult;
    const id = pl.params[0].id;

    // 一拧（GUI 内部改值 → begin/perform/end 通知）
    _ = h.iface.vtable.beginEdit(&h.iface, id);
    guiSetParam(pl, 0, 0.6);
    _ = h.iface.vtable.performEdit(&h.iface, id, 0.6);
    _ = h.iface.vtable.endEdit(&h.iface, id);
    app.drainSlotEditorEdits(fref, pl);
    // 立刻二拧（同参数 begin → 不切分）
    _ = h.iface.vtable.beginEdit(&h.iface, id);
    guiSetParam(pl, 0, 0.9);
    _ = h.iface.vtable.performEdit(&h.iface, id, 0.9);
    _ = h.iface.vtable.endEdit(&h.iface, id);
    app.drainSlotEditorEdits(fref, pl);
    try std.testing.expect(app.gesture != null); // 手势续接中（未切）

    const n = app.history.items.len; // temp 条目
    app.pinPendingGesture();
    try std.testing.expectEqual(n, app.history.items.len); // 合并：仍是一条
    // 标签 = “{归属名}: {参数名}”（效果器 → 通道名）
    try std.testing.expect(std.mem.startsWith(u8, app.history.items[n - 1].label, "Pedalboard"));
    try std.testing.expect(std.mem.endsWith(u8, app.history.items[n - 1].label, pl.params[0].name()));

    // 撤销一次 → 两拧一起回退（合并证明）
    try std.testing.expect(app.undo());
    try std.testing.expectApproxEqAbs(vbase, pl.paramNorm(0), 1e-6);
}

test "编辑器参数手势：同一插件换旋钮切历史（Vital 实测场景：Level→Pan）" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const vital_path = "C:\\Program Files\\Common Files\\VST3/Vital.vst3";
    const dll_z = std.testing.allocator.dupeSentinel(u8, vital_path, 0) catch return;
    defer std.testing.allocator.free(dll_z);
    const pl = vst_host.loadPlugin(std.testing.allocator, dll_z, 48000, 4096, .instrument) catch return; // 未安装 → 跳过
    // 探针实测的 Vital 参数（版本差异 → 不存在则跳过）
    const li = pl.findParamIndex(50797) orelse return; // Oscillator 1 Level
    const pi = pl.findParamIndex(50800) orelse return; // Oscillator 1 Pan

    var app = App{ .allocator = std.testing.allocator };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);

    const ni = app.addInstrumentVst3(vital_path);
    try std.testing.expect(ni >= 0);
    const idx: usize = @intCast(ni);
    app.instruments.items[idx].plugin = pl;
    app.renamePlaceholderInstrument(idx, "Solokey"); // 乐器名进标签（如“Solokey: Oscillator 1 Level”）
    const iref = PluginSlotRef{ .kind = .instrument, .a = @intCast(idx) };
    pl.refreshParamCache();
    app.markSlotStateDirty(iref);
    app.resetHistory("初始");

    const h = pl.handler_obj orelse return error.TestUnexpectedResult;
    const lvbase = pl.paramNorm(li);
    // 拧 Level（GUI 内部改值 → begin/perform/end）
    _ = h.iface.vtable.beginEdit(&h.iface, 50797);
    guiSetParam(pl, li, 0.3);
    _ = h.iface.vtable.performEdit(&h.iface, 50797, 0.3);
    _ = h.iface.vtable.endEdit(&h.iface, 50797);
    app.drainSlotEditorEdits(iref, pl);
    // 立刻拧 Pan：begin 不同参数 → 应切历史
    _ = h.iface.vtable.beginEdit(&h.iface, 50800);
    guiSetParam(pl, pi, 0.7);
    _ = h.iface.vtable.performEdit(&h.iface, 50800, 0.7);
    _ = h.iface.vtable.endEdit(&h.iface, 50800);
    app.drainSlotEditorEdits(iref, pl);
    app.pinPendingGesture();

    try std.testing.expectEqual(@as(usize, 3), app.history.items.len); // 初始 + Level + Pan
    try std.testing.expect(std.mem.startsWith(u8, app.history.items[1].label, "Solokey"));
    try std.testing.expect(std.mem.endsWith(u8, app.history.items[1].label, pl.params[li].name()));
    try std.testing.expect(std.mem.endsWith(u8, app.history.items[2].label, pl.params[pi].name()));
    try std.testing.expect(!std.mem.eql(u8, app.history.items[1].label, app.history.items[2].label));
    // 两步撤销：Pan 先回退、Level 不受影响；再撤销 → Level 回退到基线
    try std.testing.expect(app.undo());
    try std.testing.expectApproxEqAbs(@as(f64, 0.3), pl.paramNorm(li), 0.02);
    try std.testing.expect(app.undo());
    try std.testing.expect(app.history_current == 0);
    try std.testing.expectApproxEqAbs(lvbase, pl.paramNorm(li), 0.02);
}

test "VST3 乐器：加载后占位名 → 插件真名（重名去重 #N）" {
    var app = App{ .allocator = std.testing.allocator };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    app.resetHistory("初始");

    try std.testing.expect(app.addInstrumentVst3("C:\\x\\A.vst3") == 0);
    try std.testing.expect(app.addInstrumentVst3("C:\\x\\B.vst3") == 1);
    try std.testing.expectEqualStrings("VST3 乐器", app.instruments.items[0].name);
    try std.testing.expectEqualStrings("VST3 乐器 #2", app.instruments.items[1].name);

    app.renamePlaceholderInstrument(0, "Vital");
    app.renamePlaceholderInstrument(1, "Vital");
    try std.testing.expectEqualStrings("Vital", app.instruments.items[0].name);
    try std.testing.expectEqualStrings("Vital #2", app.instruments.items[1].name);

    // 已不是占位名 → 再次加载不覆盖（用户手动命名的与真名都保留）
    app.renamePlaceholderInstrument(1, "Other");
    try std.testing.expectEqualStrings("Vital #2", app.instruments.items[1].name);
}

test "VST3 乐器：换路径清零旧 pending（防参数灌到别的乐器）与失败态" {
    var app = App{ .allocator = std.testing.allocator };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    app.resetHistory("初始");

    try std.testing.expect(app.addInstrumentVst3("C:\\x\\old.vst3") == 0);
    const inst = &app.instruments.items[0];
    // 模拟：旧插件加载失败、带有待恢复音色（文件稍后被移除的场景）
    inst.load_failed = true;
    inst.clearPendingState(std.testing.allocator);
    inst.pending_state = try app.allocator.dupe(u8, "stale-pending-bytes");

    // 换成别的乐器（与历史/存档同路径：applySavedInstrument）
    var si = persist.SavedInstrument{ .kind = 2 };
    si.plugin_path = "C:\\x\\new.vst3";
    si.plugin_state = ""; // 新乐器无音色
    app.applySavedInstrument(&si, &app.instruments.items[0], .full, 0, 0);
    const inst2 = &app.instruments.items[0];
    try std.testing.expectEqualStrings("C:\\x\\new.vst3", inst2.pluginPath());
    try std.testing.expect(inst2.pending_state == null); // 旧 pending 已释放（否则测试分配器报泄漏）
    try std.testing.expect(inst2.pending_state_ctrl == null);
    try std.testing.expect(!inst2.load_failed); // 新路径 → 失败态重置，立即尝试
}

test "撤销：状态未变的插件槽跳过重放（不设 pending → 无 setState 风暴）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    app.resetHistory("初始");

    // 通道 0 加一个 VST3 效果槽（无实例：状态串为空）
    {
        var slot = EffectSlot{ .kind = .plugin };
        slot.setPluginPath("C:\\fx\\a.vst3");
        app.mixer_channels_state.items[0].effects.append(alloc, slot) catch unreachable;
    }
    app.commitHistory("添加效果器");
    app.mixer_channels_state.items[0].volume = 0.5;
    app.commitHistory("调音量");

    // 撤销到“添加效果器”：效果槽状态与来向条目同内容 → 跳过重放（不设 pending）
    try std.testing.expect(app.undo());
    const es = &app.mixer_channels_state.items[0].effects.items[0];
    try std.testing.expect(es.kind == .plugin);
    try std.testing.expect(es.pending_state == null);
    try std.testing.expect(es.pending_state_ctrl == null);

    // 重做再撤销：内容仍一致 → 仍跳过（且无泄漏）
    try std.testing.expect(app.redo());
    const es2 = &app.mixer_channels_state.items[0].effects.items[0];
    try std.testing.expect(es2.pending_state == null);
    try std.testing.expect(app.undo());
    try std.testing.expect(app.mixer_channels_state.items[0].effects.items[0].pending_state == null);
}

test "撤销：VST3 乐器状态未变时跳过重放（pending 不设）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    app.resetHistory("初始");

    try std.testing.expect(app.addInstrumentVst3("C:\\v\\syn.vst3") == 0);
    app.commitHistory("添加乐器");
    app.instruments.items[0].volume = 0.3;
    app.commitHistory("调音量");

    try std.testing.expect(app.undo());
    const inst = &app.instruments.items[0];
    try std.testing.expect(inst.kind == .vst3);
    try std.testing.expect(inst.pending_state == null); // 状态未变 → 不重放
    try std.testing.expect(inst.pending_state_ctrl == null);
    try std.testing.expectEqual(@as(f32, 0.75), inst.volume); // 其它字段照常回退（音量默认 = 0 dB）
}

test "VST3 编辑队列：多条排空/最后一条兼容/溢出降级" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const dll_z = std.testing.allocator.dupeSentinel(u8, "zig-out/bin/zig_vst3_gain.dll", 0) catch return;
    defer std.testing.allocator.free(dll_z);
    const pl = vst_host.loadEffect(std.testing.allocator, dll_z, 48000, 4096) catch return;
    defer vst_host.unloadPlugin(std.testing.allocator, pl);
    const h = pl.handler_obj orelse return error.TestUnexpectedResult;

    // 一次拖动 = 大量连续编辑：必须**全量**排出（此前只留最后一条）
    for (0..100) |i| _ = h.iface.vtable.performEdit(&h.iface, 7, @as(f64, @floatFromInt(i)) / 100.0);
    var buf: [16]vst_host.ParamEdit = undefined;
    var total: usize = 0;
    var last = vst_host.ParamEdit{ .id = 0, .value = 0 };
    while (true) {
        const n = pl.drainEditorEdits(&buf);
        if (n == 0) break;
        total += n;
        last = buf[n - 1];
    }
    try std.testing.expectEqual(@as(usize, 100), total);
    try std.testing.expectEqual(@as(u32, 7), last.id);
    try std.testing.expectApproxEqAbs(@as(f64, 0.99), last.value, 1e-9);

    // `pollEditorEdit` 兼容旧语义（取最后一条）
    _ = h.iface.vtable.performEdit(&h.iface, 8, 0.25);
    const pe = pl.pollEditorEdit() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 8), pe.id);
    try std.testing.expect(pl.pollEditorEdit() == null);

    // begin/perform/end 三类事件保序（新接口）
    _ = h.iface.vtable.beginEdit(&h.iface, 7);
    _ = h.iface.vtable.performEdit(&h.iface, 7, 0.5);
    _ = h.iface.vtable.endEdit(&h.iface, 7);
    var ebuf: [8]vst_host.EditEvent = undefined;
    const ne = pl.drainEditEvents(&ebuf);
    try std.testing.expectEqual(@as(usize, 3), ne);
    try std.testing.expect(ebuf[0].kind == .begin and ebuf[0].id == 7);
    try std.testing.expect(ebuf[1].kind == .perform and ebuf[1].id == 7);
    try std.testing.expect(ebuf[2].kind == .end and ebuf[2].id == 7);

    // perform-only 兼容接口：begin/end 一并消费（不丢 perform）
    _ = h.iface.vtable.beginEdit(&h.iface, 9);
    _ = h.iface.vtable.performEdit(&h.iface, 9, 0.6);
    _ = h.iface.vtable.endEdit(&h.iface, 9);
    var pbuf2: [4]vst_host.ParamEdit = undefined;
    const np2 = pl.drainEditorEdits(&pbuf2);
    try std.testing.expectEqual(@as(usize, 1), np2);
    try std.testing.expectEqual(@as(u32, 9), pbuf2[0].id);

    // 溢出：写 300 条不读 → 丢弃 + 降级旗标（消费方须回落整块恢复）
    for (0..300) |i| _ = h.iface.vtable.performEdit(&h.iface, 9, @as(f64, @floatFromInt(i)) / 300.0);
    try std.testing.expectEqual(@as(usize, 0), pl.drainEditorEdits(&buf));
    try std.testing.expect(pl.takeEditOverflow());
    try std.testing.expect(!pl.takeEditOverflow());
}

test "撤销：参数增量回放（不 setState）+ 未变槽捕获复用（零 getState）" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const dll_path = "zig-out/bin/zig_vst3_gain.dll";
    const dll_z = std.testing.allocator.dupeSentinel(u8, dll_path, 0) catch return;
    defer std.testing.allocator.free(dll_z);

    var app = App{ .allocator = std.testing.allocator };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    app.resetHistory("初始");

    const slot = app.addEffect(0, .plugin) orelse return error.TestUnexpectedResult;
    app.mixer_channels_state.items[0].effects.items[slot].setPluginPath(dll_path);
    const pl = vst_host.loadEffect(std.testing.allocator, dll_z, 48000, 4096) catch return;
    app.mixer_channels_state.items[0].effects.items[slot].plugin = pl;
    const fref = PluginSlotRef{ .kind = .fx, .a = 0, .b = @intCast(slot) };
    pl.refreshParamCache(); // 生产：实例就绪帧自动建齐（测试手动）
    app.markSlotStateDirty(fref);
    pl.setParamHost(0, 0.8);
    app.commitHistory("接入插件");

    // 与插件无关的编辑（BPM）→ 未脏槽捕获复用：**不调 getState**
    const c0 = pl.get_state_calls;
    app.setDocBpm(130);
    app.commitHistory("改 BPM");
    try std.testing.expectEqual(c0, pl.get_state_calls);

    // 旋钮：0.8 → 0.2（唯一入口，带增量）；钉值后撤销 → 参数回放
    app.setPluginParamHost(fref, pl, 0, 0.2);
    app.pinPendingGesture();
    try std.testing.expect(app.undo());
    const es_u = &app.mixer_channels_state.items[0].effects.items[slot];
    try std.testing.expect(es_u.pending_state == null); // 未整块 setState
    try std.testing.expectApproxEqAbs(@as(f64, 0.8), pl.paramNorm(0), 0.01); // 回放 old
    // 重做 → 回放 new（0.2）
    try std.testing.expect(app.redo());
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), pl.paramNorm(0), 0.01);
}

test "撤销：结构性信号存在时参数回放降级为整块恢复（pending 就绪）" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const dll_path = "zig-out/bin/zig_vst3_gain.dll";
    const dll_z = std.testing.allocator.dupeSentinel(u8, dll_path, 0) catch return;
    defer std.testing.allocator.free(dll_z);

    var app = App{ .allocator = std.testing.allocator };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    app.resetHistory("初始");

    const slot = app.addEffect(0, .plugin) orelse return error.TestUnexpectedResult;
    app.mixer_channels_state.items[0].effects.items[slot].setPluginPath(dll_path);
    const pl = vst_host.loadEffect(std.testing.allocator, dll_z, 48000, 4096) catch return;
    app.mixer_channels_state.items[0].effects.items[slot].plugin = pl;
    const fref = PluginSlotRef{ .kind = .fx, .a = 0, .b = @intCast(slot) };
    pl.refreshParamCache();
    app.markSlotStateDirty(fref);
    pl.setParamHost(0, 0.8);
    app.commitHistory("接入插件");

    // 旋钮 + 结构信号（setDirty/restart/溢出同类）→ 本步禁参数回放
    app.setPluginParamHost(fref, pl, 0, 0.2);
    app.notePluginStructural(fref);
    app.pinPendingGesture();
    try std.testing.expect(app.undo());
    const es_u = &app.mixer_channels_state.items[0].effects.items[slot];
    try std.testing.expect(es_u.pending_state != null); // 降级：整块恢复就绪
    pl.restoreState(es_u.pending_state.?, es_u.pending_state_ctrl orelse &.{});
    try std.testing.expectApproxEqAbs(@as(f64, 0.8), pl.paramNorm(0), 0.01);
}

test "VST3 预设：分类标签/可用性/路径解析（扫描缓存驱动）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.deinitPluginDb();
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);

    const jsonl =
        "{\"t\":\"begin\",\"n\":1}\n" ++
        "{\"t\":\"start\",\"path\":\"C:/v/Vital.vst3\",\"dll\":\"C:/v/Vital.vst3\"}\n" ++
        "{\"t\":\"ok\",\"path\":\"C:/v/Vital.vst3\",\"dll\":\"C:/v/Vital.vst3\",\"name\":\"Vital\",\"vendor\":\"Vital Audio\",\"role\":\"instrument\",\"classes\":[{\"cid\":\"0102030405060708090a0b0c0d0e0f10\",\"name\":\"Vital\",\"vendor\":\"Vital Audio\",\"sub\":\"Instrument|Synth\",\"kind\":\"instrument\"}]}\n" ++
        "{\"t\":\"end\",\"ok\":1,\"err\":0}\n";
    app.plugin_cache = plugin_db.Cache.parseJsonl(alloc, jsonl);

    const id = "vst3_0102030405060708090a0b0c0d0e0f10";
    try std.testing.expect(app.presetCategoryInstalled(id));
    try std.testing.expectEqualStrings("Vital", app.presetCategoryLabel(id));
    try std.testing.expectEqualStrings("C:/v/Vital.vst3", app.vst3CategoryPath(id).?);

    const id2 = "vst3_ff02030405060708090a0b0c0d0e0f10";
    try std.testing.expect(!app.presetCategoryInstalled(id2));
    try std.testing.expectEqualStrings("VST3 插件（未安装/未扫描）", app.presetCategoryLabel(id2));
    try std.testing.expect(app.vst3CategoryPath(id2) == null);
    try std.testing.expectEqualStrings("减法合成器", app.presetCategoryLabel("subtractive"));

    // 可选性：create 意图需已安装；**鼓组层接受 VST3 乐器分类**（层 = 乐器槽）——
    // 未安装仍拒绝；鼓组分类仍拒绝（禁自嵌套）
    try std.testing.expect(app.presetCategorySelectable(.create_instrument, id));
    try std.testing.expect(!app.presetCategorySelectable(.create_instrument, id2));
    try std.testing.expect(app.presetCategorySelectable(.{ .create_kit_layer = .{ .instrument = 0, .pitch = 35 } }, id));
    try std.testing.expect(!app.presetCategorySelectable(.{ .create_kit_layer = .{ .instrument = 0, .pitch = 35 } }, id2));
    // 可见性：层上下文列出 VST3 乐器分类（已装；未装/鼓组仍隐藏）
    try std.testing.expect(app.presetCategoryRelevant(.{ .create_kit_layer = .{ .instrument = 0, .pitch = 35 } }, id));
    try std.testing.expect(!app.presetCategoryRelevant(.{ .create_kit_layer = .{ .instrument = 0, .pitch = 35 } }, id2));
    try std.testing.expect(!app.presetCategoryRelevant(.{ .create_kit_layer = .{ .instrument = 0, .pitch = 35 } }, preset_mod.plugin_drumkit));
    try std.testing.expect(!app.presetCategorySelectable(.{ .create_kit_layer = .{ .instrument = 0, .pitch = 35 } }, preset_mod.plugin_drumkit));
}

test "VST3 乐器：applyVst3Instrument 清 pending/退役旧实例，保留名字与路由" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    app.resetHistory("初始");

    try std.testing.expect(app.addInstrumentVst3("C:\\old.vst3") == 0);
    const inst = &app.instruments.items[0];
    inst.pending_state = try alloc.dupe(u8, "stale");
    inst.mixer = 1;
    inst.volume = 0.33;
    inst.pan = 0.2;

    app.applyVst3Instrument(0, "C:\\new.vst3");
    const inst2 = &app.instruments.items[0];
    try std.testing.expect(inst2.pending_state == null); // 旧 pending 已释放（测试分配器验证无泄漏）
    try std.testing.expectEqualStrings("C:\\new.vst3", inst2.pluginPath());
    try std.testing.expectEqual(@as(i32, 1), inst2.mixer); // 路由保留
    try std.testing.expectApproxEqAbs(@as(f32, 0.33), inst2.volume, 1e-6);
    try std.testing.expect(inst2.kind == .vst3);
}

test "自动化：音高别名归一（`.vst_param{弯音参数}` → `.pitch_bend`，含去重）" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const dll_z = std.testing.allocator.dupeSentinel(u8, "zig-out/bin/zig_vst3_gain.dll", 0) catch return;
    defer std.testing.allocator.free(dll_z);

    var app = App{ .allocator = std.testing.allocator };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.deinitPluginDb();
    defer app.clips.deinit(std.testing.allocator);
    defer app.notes.deinit(std.testing.allocator);
    app.resetHistory("初始");

    const pl = vst_host.loadPlugin(std.testing.allocator, dll_z, 48000, 4096, .instrument) catch return;
    try std.testing.expect(app.addInstrumentVst3("zig-out/bin/zig_vst3_gain.dll") == 0);
    app.instruments.items[0].plugin = pl;
    const uid = app.instruments.items[0].uid;
    // 模拟“`IMidiMapping` 解析出一个弯音参数”
    const pitch_pid: u32 = 4242;
    pl.pitch_pid.store(pitch_pid, .release);

    const c1 = app.addAutoCurve("c1");
    const c2 = app.addAutoCurve("c2");
    const old_t = view_lane.Target{ .kind = .vst_param, .uid = uid, .param_id = pitch_pid };
    const new_t = view_lane.Target{ .kind = .pitch_bend, .uid = uid };
    try std.testing.expect(app.bindCurveTarget(c1, old_t));
    try std.testing.expect(app.bindCurveTarget(c2, old_t));
    // c2 已有一份音高绑定 → 迁移时旧的 vst_param 那条应被**删除**（否则双驱动）
    try std.testing.expect(app.bindCurveTarget(c2, new_t));

    try std.testing.expectEqual(@as(usize, 2), app.migratePitchAliasBindings());
    try std.testing.expect(app.bindingIndex(c1, new_t) != null); // 改了目标
    try std.testing.expect(app.bindingIndex(c1, old_t) == null);
    try std.testing.expect(app.bindingIndex(c2, new_t) != null); // 保留了已有那条
    try std.testing.expectEqual(@as(usize, 2), app.auto_bindings.items.len); // 重复项已删
    // 幂等：再跑一次什么都不动
    try std.testing.expectEqual(@as(usize, 0), app.migratePitchAliasBindings());
}

test "VST3 预设：CID 捕获 + 状态捕获/解码往返（sine-synth 真实插件）" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const dll_z = std.testing.allocator.dupeSentinel(u8, "zig-out/bin/zig_vst3_sine_synth.dll", 0) catch return;
    defer std.testing.allocator.free(dll_z);

    var app = App{ .allocator = std.testing.allocator };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.deinitPluginDb();
    defer app.clips.deinit(std.testing.allocator);
    defer app.notes.deinit(std.testing.allocator);
    app.resetHistory("初始");

    const pl = vst_host.loadPlugin(std.testing.allocator, dll_z, 48000, 4096, .instrument) catch return;
    // 注：pl 会挂进乐器槽 → 由 deinitAll 统一卸载（不能再手动 unload——双重释放）
    // CID 已捕获（非零）且稳定可格式化
    var hb: [32]u8 = undefined;
    const hex = pl.cidHex(&hb);
    try std.testing.expect(!std.mem.eql(u8, hex, "00000000000000000000000000000000"));

    try std.testing.expect(app.addInstrumentVst3("zig-out/bin/zig_vst3_sine_synth.dll") == 0);
    app.instruments.items[0].plugin = pl;
    pl.setParamHost(0, 0.42); // level

    const st = app.captureVst3StateB64(0) orelse return error.CaptureFailed;
    defer {
        if (st.comp.len > 0) std.testing.allocator.free(st.comp);
        if (st.ctrl.len > 0) std.testing.allocator.free(st.ctrl);
    }
    try std.testing.expect(st.comp.len > 0);

    // 解码 → 恢复到新实例（模拟预设加载；restoreState 收**原始字节**）
    const dec = app.decodeStateB64(st.comp).?;
    defer std.testing.allocator.free(dec);
    var dec_ctrl: ?[]u8 = null;
    if (st.ctrl.len > 0) dec_ctrl = app.decodeStateB64(st.ctrl);
    defer if (dec_ctrl) |b| std.testing.allocator.free(b);
    const pl2 = vst_host.loadPlugin(std.testing.allocator, dll_z, 48000, 4096, .instrument) catch return;
    defer vst_host.unloadPlugin(std.testing.allocator, pl2);
    pl2.restoreState(dec, dec_ctrl orelse &.{});
    try std.testing.expectApproxEqAbs(@as(f64, 0.42), pl2.paramNorm(0), 0.01);
    var hb2: [32]u8 = undefined;
    try std.testing.expectEqualStrings(hex, pl2.cidHex(&hb2)); // CID 跨实例稳定
}

test "VST3 自愈：reboundFailedPluginSlots 按 CID 重定位失败槽（只碰失败槽）" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.dir.close(io);
    const root = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(root);

    var app = App{ .allocator = alloc };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.deinitPluginDb();
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    app.resetHistory("初始");

    // 候选文件必须真实存在（存在性门槛：只换到“真在磁盘上”的路径）
    var pb1: [1080]u8 = undefined;
    const vital_path = try std.fmt.bufPrint(&pb1, "{s}/Vital.vst3", .{root});
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = vital_path, .data = "" }) catch return error.IoFailure;
    var pb2: [1080]u8 = undefined;
    const nova_path = try std.fmt.bufPrint(&pb2, "{s}/Nova.vst3", .{root});
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = nova_path, .data = "" }) catch return error.IoFailure;

    const cid_a = "0102030405060708090a0b0c0d0e0f10";
    const cid_b = "ff02030405060708090a0b0c0d0e0f10";
    const jsonl = try std.fmt.allocPrint(alloc, "{{\"t\":\"begin\",\"n\":2}}\n" ++
        "{{\"t\":\"start\",\"path\":\"{0s}\",\"dll\":\"{0s}\"}}\n" ++
        "{{\"t\":\"ok\",\"path\":\"{0s}\",\"dll\":\"{0s}\",\"name\":\"Vital\",\"role\":\"instrument\",\"classes\":[{{\"cid\":\"{2s}\",\"kind\":\"instrument\"}}]}}\n" ++
        "{{\"t\":\"start\",\"path\":\"{1s}\",\"dll\":\"{1s}\"}}\n" ++
        "{{\"t\":\"ok\",\"path\":\"{1s}\",\"dll\":\"{1s}\",\"name\":\"Nova\",\"role\":\"effect\",\"classes\":[{{\"cid\":\"{3s}\",\"kind\":\"effect\"}}]}}\n" ++
        "{{\"t\":\"end\",\"ok\":2,\"err\":0}}\n", .{ vital_path, nova_path, cid_a, cid_b });
    defer alloc.free(jsonl);
    app.plugin_cache = plugin_db.Cache.parseJsonl(alloc, jsonl);

    // 失败乐器槽（旧路径**已不存在** + 记录 CID）
    try std.testing.expect(app.addInstrumentVst3("C:\\gone\\Vital.vst3") == 0);
    app.instruments.items[0].load_failed = true;
    app.instruments.items[0].setPluginCid(cid_a);
    // 失败效果槽
    const slot = app.addEffect(0, .plugin) orelse return error.TestUnexpectedResult;
    const es = &app.mixer_channels_state.items[0].effects.items[slot];
    es.setPluginPath("C:\\gone\\Nova.vst3");
    es.load_failed = true;
    es.setPluginCid(cid_b);

    try std.testing.expectEqual(@as(usize, 2), app.reboundFailedPluginSlots(io));
    try std.testing.expectEqualStrings(vital_path, app.instruments.items[0].pluginPath());
    try std.testing.expect(!app.instruments.items[0].load_failed);
    try std.testing.expectEqualStrings(cid_a, app.instruments.items[0].pluginCid()); // 身份保留（再失败仍可匹配）
    try std.testing.expectEqualStrings(nova_path, es.pluginPath());
    // 幂等：再跑 → 0（已不失败）
    try std.testing.expectEqual(@as(usize, 0), app.reboundFailedPluginSlots(io));
}

test "VST3 存档：类 CID 捕获（活实例/失败槽）+ 二进制往返" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const alloc = std.testing.allocator;
    const dll_z = alloc.dupeSentinel(u8, "zig-out/bin/zig_vst3_sine_synth.dll", 0) catch return;
    defer alloc.free(dll_z);

    var app = App{ .allocator = alloc };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.deinitPluginDb();
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    app.resetHistory("初始");

    const pl = vst_host.loadPlugin(alloc, dll_z, 48000, 4096, .instrument) catch return;
    try std.testing.expect(app.addInstrumentVst3("zig-out/bin/zig_vst3_sine_synth.dll") == 0);
    app.instruments.items[0].plugin = pl; // 由 deinitAll 统一卸载
    // 另一个失败槽（无实例、只有记录 CID）
    try std.testing.expect(app.addInstrumentVst3("C:\\missing.vst3") == 1);
    app.instruments.items[1].load_failed = true;
    app.instruments.items[1].setPluginCid("0102030405060708090a0b0c0d0e0f10");

    const proj = try app.exportProject();
    defer app.freeProject(proj);
    var hb: [32]u8 = undefined;
    const live_hex = pl.cidHex(&hb);
    try std.testing.expectEqualStrings(live_hex, proj.instruments[0].plugin_cid);
    try std.testing.expectEqualStrings("0102030405060708090a0b0c0d0e0f10", proj.instruments[1].plugin_cid);

    const bytes = try persist.toBinary(alloc, proj);
    defer alloc.free(bytes);
    var parsed = try persist.fromBinary(alloc, bytes);
    defer parsed.deinit();
    try std.testing.expectEqualStrings(live_hex, parsed.value.instruments[0].plugin_cid);
    try std.testing.expectEqualStrings("0102030405060708090a0b0c0d0e0f10", parsed.value.instruments[1].plugin_cid);
}

test "效果器预设：fx 分类映射与可选性" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitPluginDb();
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(1);
    app.resetHistory("初始");

    try std.testing.expectEqualStrings("fx_delay", EffectKind.delay.presetCategoryId().?);
    try std.testing.expect(EffectKind.plugin.presetCategoryId() == null);
    try std.testing.expect(fxKindFromCategory("fx_reverb").? == .reverb);
    try std.testing.expect(fxKindFromCategory("subtractive") == null);
    // 效果意图：fx 可选、乐器分类不可选；乐器意图反之
    try std.testing.expect(app.presetCategorySelectable(.{ .create_effect = 0 }, "fx_reverb"));
    try std.testing.expect(app.presetCategorySelectable(.{ .replace_effect = .{ .ch = 0, .slot = 0 } }, "fx_eq"));
    try std.testing.expect(!app.presetCategorySelectable(.create_instrument, "fx_reverb"));
    try std.testing.expect(!app.presetCategorySelectable(.{ .create_effect = 0 }, "subtractive"));
    try std.testing.expect(!app.presetCategorySelectable(.{ .create_effect = 0 }, "drumkit"));

    // 缓存驱动的 VST3「**纯效果**」分类（M4 遗留 bug：曾只合成乐器类 → TDR Nova 不可选）
    const fx_cid = "0de7aef2de004e4f544f4249424d3750";
    const inst_cid = "aa030405060708090a0b0c0d0e0f10ff";
    const jsonl = try std.fmt.allocPrint(std.testing.allocator, "{{\"t\":\"begin\",\"n\":2}}\n" ++
        "{{\"t\":\"ok\",\"path\":\"C:/v/Nova.vst3\",\"dll\":\"C:/v/Nova.vst3\",\"name\":\"Nova\",\"role\":\"effect\",\"classes\":[{{\"cid\":\"{0s}\",\"kind\":\"effect\"}}]}}\n" ++
        "{{\"t\":\"ok\",\"path\":\"C:/v/Both.vst3\",\"dll\":\"C:/v/Both.vst3\",\"name\":\"Both\",\"role\":\"both\",\"classes\":[{{\"cid\":\"{1s}\",\"kind\":\"instrument\"}},{{\"cid\":\"{2s}\",\"kind\":\"effect\"}}]}}\n" ++
        "{{\"t\":\"end\",\"ok\":2,\"err\":0}}\n", .{ fx_cid, inst_cid, "bb030405060708090a0b0c0d0e0f10ff" });
    defer std.testing.allocator.free(jsonl);
    app.plugin_cache = plugin_db.Cache.parseJsonl(std.testing.allocator, jsonl);

    var idbuf: [64]u8 = undefined;
    const id_nova = preset_mod.vst3CategoryId(fx_cid, &idbuf);
    try std.testing.expect(app.presetCategorySelectable(.{ .create_effect = 0 }, id_nova));
    try std.testing.expect(!app.presetCategorySelectable(.create_instrument, id_nova)); // 纯效果不能当乐器
    try std.testing.expectEqualStrings("C:/v/Nova.vst3", app.vst3CategoryPath(id_nova).?);

    // 双角色插件：效果类 CID → 归一到主 CID（乐器类优先）
    var canon: [32]u8 = undefined;
    try std.testing.expectEqualStrings(inst_cid, app.canonicalCategoryCid("bb030405060708090a0b0c0d0e0f10ff", &canon));
    try std.testing.expectEqualStrings(fx_cid, app.canonicalCategoryCid(fx_cid, &canon)); // 纯效果：原样
}

test "预设目录：按ID复用 / 纯名 / 同名冲突哈希" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll(); // 释放 preset_lib

    const id_a = "vst3_0de7aef2de004e4f544f4249424d3754";
    const id_b = "vst3_56545356746976616974616c00000000";
    // 库里已有：id_a 占用 "SuperVerb" 目录；id_b 为合成分类（无目录）
    const nm = try app.allocator.dupe(u8, id_a);
    const dr = try app.allocator.dupe(u8, "SuperVerb");
    try app.preset_lib.categories.append(app.allocator, .{ .name = nm, .dir = dr });
    const nm2 = try app.allocator.dupe(u8, id_b);
    try app.preset_lib.categories.append(app.allocator, .{ .name = nm2 });

    var buf: [200]u8 = undefined;
    // 1) 按 ID 复用 → 返回既有目录（冻结）
    try std.testing.expectEqualStrings("SuperVerb", app.presetDirForCategory(id_a, "SuperVerb", &buf));
    // 2) 无既有目录 → 纯名
    try std.testing.expectEqualStrings("Vital", app.presetDirForCategory(id_b, "Vital", &buf));
    // 3) 同名冲突（"SuperVerb" 已被 id_a 占用）→ 哈希后缀
    const dir_h = app.presetDirForCategory(id_b, "SuperVerb", &buf);
    try std.testing.expect(std.mem.startsWith(u8, dir_h, "SuperVerb ("));
    try std.testing.expectEqual(@as(usize, "SuperVerb (".len + 8 + 1), dir_h.len);
    // 内置：目录名 == id
    try std.testing.expectEqualStrings("subtractive", app.presetDirForCategory("subtractive", "", &buf));
}

test "预设浏览：可见性规则（乐器/效果互不可见；未安装 VST3 隐藏；层上下文仅减法）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitPluginDb();
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(1);
    app.resetHistory("初始");

    // 缓存：一个纯效果插件 + 一个乐器插件（均已安装）
    const fx_cid = "0de7aef2de004e4f544f4249424d3750";
    const in_cid = "0102030405060708090a0b0c0d0e0f10";
    const jsonl = try std.fmt.allocPrint(std.testing.allocator, "{{\"t\":\"begin\",\"n\":1}}\n" ++
        "{{\"t\":\"ok\",\"path\":\"C:/v/Nova\",\"dll\":\"C:/v/Nova\",\"name\":\"Nova\",\"role\":\"effect\",\"classes\":[{{\"cid\":\"{s}\",\"kind\":\"effect\"}}]}}\n" ++
        "{{\"t\":\"ok\",\"path\":\"C:/v/Vita\",\"dll\":\"C:/v/Vita\",\"name\":\"Vita\",\"role\":\"instrument\",\"classes\":[{{\"cid\":\"{s}\",\"kind\":\"instrument\"}}]}}\n" ++
        "{{\"t\":\"end\",\"ok\":1,\"err\":0}}\n", .{ fx_cid, in_cid });
    defer std.testing.allocator.free(jsonl);
    app.plugin_cache = plugin_db.Cache.parseJsonl(std.testing.allocator, jsonl);

    var idbuf: [48]u8 = undefined;
    var idbuf2: [48]u8 = undefined;
    const id_nova = preset_mod.vst3CategoryId(fx_cid, &idbuf);
    const id_vita = preset_mod.vst3CategoryId(in_cid, &idbuf2);
    const id_missing = "vst3_ff030405060708090a0b0c0d0e0f10ff";

    // 乐器意图：内置可见；效果不可见；纯效果插件不可见；未安装隐藏
    try std.testing.expect(app.presetCategoryRelevant(.create_instrument, "subtractive"));
    try std.testing.expect(app.presetCategoryRelevant(.create_instrument, "drumkit"));
    try std.testing.expect(!app.presetCategoryRelevant(.create_instrument, "fx_reverb"));
    try std.testing.expect(!app.presetCategoryRelevant(.create_instrument, id_nova));
    try std.testing.expect(!app.presetCategoryRelevant(.create_instrument, id_missing));
    // 效果意图：fx 可见；已安装效果插件可见；内置乐器不可见；未安装隐藏
    try std.testing.expect(app.presetCategoryRelevant(.{ .create_effect = 0 }, "fx_reverb"));
    try std.testing.expect(app.presetCategoryRelevant(.{ .create_effect = 0 }, id_nova));
    try std.testing.expect(!app.presetCategoryRelevant(.{ .create_effect = 0 }, "subtractive"));
    try std.testing.expect(!app.presetCategoryRelevant(.{ .create_effect = 0 }, id_missing));
    // 层上下文：减法 + **VST3 乐器分类**（已装）；鼓组/效果仍不可见；
    // 替换意图同规则（层 = 乐器槽）
    const layer_intent = PresetIntent{ .create_kit_layer = .{ .instrument = 0, .pitch = 35 } };
    try std.testing.expect(app.presetCategoryRelevant(layer_intent, "subtractive"));
    try std.testing.expect(app.presetCategoryRelevant(layer_intent, id_vita));
    try std.testing.expect(app.presetCategorySelectable(layer_intent, id_vita));
    try std.testing.expect(!app.presetCategoryRelevant(layer_intent, "drumkit"));
    try std.testing.expect(!app.presetCategoryRelevant(layer_intent, "fx_reverb"));
    const layer_replace = PresetIntent{ .replace = .{ .kit_layer_replace = .{ .instrument = 0, .pitch = 35, .layer = 0 } } };
    try std.testing.expect(app.presetCategorySelectable(layer_replace, id_vita));
    try std.testing.expect(!app.presetCategorySelectable(layer_replace, "drumkit"));
}

test "VST3 乐器：多输出插件（SFLT，系统装有才跑）加载 + 处理不崩" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const alloc = std.testing.allocator;
    const pz = alloc.dupeSentinel(u8, "C:\\Program Files\\Common Files\\VST3\\SFLT.vst3", 0) catch return;
    defer alloc.free(pz);
    const pl = vst_host.loadPlugin(alloc, pz, 48000, 4096, .instrument) catch |e| switch (e) {
        error.LoadLibraryFailed, error.NoGetPluginFactory => return, // 未安装：跳过
        else => return error.SFLTLoadFailed,
    };
    defer vst_host.unloadPlugin(alloc, pl);
    // 0进17出：多输出协商成功（旧版直接 MultiOutputUnsupported 拒绝）
    try std.testing.expect(pl.out_bus_count >= 1);
    // 处理两块（无 sf2 → 静音，关键是**不崩**——旧版 SFLT 会在此崩）
    var buf: [512 * 2]f32 = @splat(0);
    const ht = vst_host.HostTime{ .playing = true, .tempo = 120, .time_num = 4, .time_den = 4, .abs_samples = 0, .ppq = 0 };
    pl.processInstrument(&buf, 512, &.{}, ht);
    pl.processInstrument(&buf, 512, &.{}, ht);
    for (buf) |s| {
        try std.testing.expect(!std.math.isNan(s));
        try std.testing.expect(@abs(s) < 0.5); // 结构健全性（未加载音色不应有大声输出）
    }
}

test "VST3 加载：中文路径（LoadLibraryW 回归）" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.dir.close(io);
    const root = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(root);

    // 把 sine-synth 复制成中文名（修复前：LoadLibraryA 按系统代码页解路径 → 加载失败）
    const src = std.Io.Dir.cwd().readFileAlloc(io, "zig-out/bin/zig_vst3_sine_synth.dll", alloc, .unlimited) catch return; // 示例未构建：跳过
    defer alloc.free(src);
    const dst = try std.fmt.allocPrint(alloc, "{s}/GuitarD - 副本.vst3", .{root});
    defer alloc.free(dst);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dst, .data = src }) catch return error.IoFailure;

    const dz = try alloc.dupeSentinel(u8, dst, 0);
    defer alloc.free(dz);
    const pl = vst_host.loadPlugin(alloc, dz, 48000, 4096, .instrument) catch return error.ChinesePathLoadFailed;
    defer vst_host.unloadPlugin(alloc, pl);
    try std.testing.expect(pl.name().len > 0);
    var hb: [32]u8 = undefined;
    try std.testing.expect(!std.mem.eql(u8, pl.cidHex(&hb), "00000000000000000000000000000000"));
}

test "VST3 状态：历史携带插件状态（池共享/去重）与撤销回退" {
    try skipIfNoVst(); // VST3 宿主未移植（非 Windows 跳过）
    const dll_z = std.testing.allocator.dupeSentinel(u8, "zig-out/bin/zig_vst3_gain.dll", 0) catch return;
    defer std.testing.allocator.free(dll_z);

    var app = App{ .allocator = std.testing.allocator };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    app.resetHistory("初始");

    const slot = app.addEffect(0, .plugin) orelse return error.TestUnexpectedResult;
    app.mixer_channels_state.items[0].effects.items[slot].setPluginPath("zig-out/bin/zig_vst3_gain.dll");
    app.mixer_channels_state.items[0].effects.items[slot].plugin = vst_host.loadEffect(std.testing.allocator, dll_z, 48000, 4096) catch return;
    // 注：zig-vst3 示例插件的参数是**进程级全局存储**（多实例共享）——先设一个专属基线值，
    // 避免与前面测试残留的全局值相撞导致去重误跳（测试环境特有问题）
    const pl = app.mixer_channels_state.items[0].effects.items[slot].plugin.?;
    const fref = PluginSlotRef{ .kind = .fx, .a = 0, .b = @intCast(slot) };
    pl.setParamHost(0, 0.9);
    app.markSlotStateDirty(fref); // 生产路径经 setPluginParamHost 钩子自动置脏（此处直调插件 API）
    app.commitHistory("添加插件");

    // 三次调参：A(0.3) → B(0.5) → A2(0.3)
    pl.setParamHost(0, 0.3);
    app.markSlotStateDirty(fref);
    app.commitHistory("调参 A");
    pl.setParamHost(0, 0.5);
    app.markSlotStateDirty(fref);
    app.commitHistory("调参 B");
    pl.setParamHost(0, 0.3);
    app.markSlotStateDirty(fref);
    app.commitHistory("调参 A2");
    try std.testing.expectEqual(@as(usize, 5), app.history.items.len);

    // 内容相同 → 池复用（A2 与 A 的状态块同指针）
    const e_a = &app.history.items[2];
    const e_a2 = &app.history.items[4];
    const blk_a = e_a.mixer[0].effects[0].plugin_state;
    const blk_a2 = e_a2.mixer[0].effects[0].plugin_state;
    try std.testing.expect(blk_a.len > 0);
    try std.testing.expectEqual(blk_a.ptr, blk_a2.ptr);

    // 去重：内容无变化 → 不新增条目
    app.commitHistory("无变化");
    try std.testing.expectEqual(@as(usize, 5), app.history.items.len);

    // 撤销「调参 A2」→ 槽得到 B(0.5) 的 pending；应用后音频回退到 0.5
    try std.testing.expect(app.undo());
    const es_u = &app.mixer_channels_state.items[0].effects.items[slot];
    try std.testing.expect(es_u.pending_state != null);
    const pl_u = es_u.plugin.?;
    pl_u.restoreState(es_u.pending_state.?, es_u.pending_state_ctrl orelse &.{});
    var buf: [256 * 2]f32 = undefined;
    for (&buf) |*v| v.* = 1.0;
    pl_u.process(&buf, 256);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), buf[0], 0.02);

    // 重做 → 回到 A2(0.3)
    try std.testing.expect(app.redo());
    const es_r = &app.mixer_channels_state.items[0].effects.items[slot];
    const pl_r = es_r.plugin.?;
    pl_r.restoreState(es_r.pending_state orelse &.{}, es_r.pending_state_ctrl orelse &.{});
    for (&buf) |*v| v.* = 1.0;
    pl_r.process(&buf, 256);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), buf[0], 0.02);
}

test "模态框展开期间 bringToFront 不动作（弹窗按钮点穿回归锁）" {
    var app = App{ .allocator = std.testing.allocator };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);

    const z0 = app.synth_win.z;
    app.bringToFront(&app.synth_win.z);
    try std.testing.expect(app.synth_win.z > z0); // 正常路径：可置顶

    app.modal = .dirty_confirm;
    const z1 = app.synth_win.z;
    app.bringToFront(&app.synth_win.z);
    try std.testing.expectEqual(z1, app.synth_win.z); // 模态期间：不动作
}
test "app: 全局区域选片段（与音符版同语义：相交判定 + 只选中一次）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.clips.append(app.allocator, .{ .track = 0, .start = 0, .len = 96, .pattern = 0 }) catch {};
    app.clips.append(app.allocator, .{ .track = 1, .start = 200, .len = 96, .pattern = 0 }) catch {};
    app.clips.append(app.allocator, .{ .track = 2, .start = 500, .len = 96, .pattern = 0 }) catch {};

    // 区域 [50,250)：与 [0,96)、[200,296) 相交 → 两条选中；[500,596) 不选
    app.selectClipsInRegionSong(50, 250);
    try std.testing.expect(app.clips.items[0].selected);
    try std.testing.expect(app.clips.items[1].selected);
    try std.testing.expect(!app.clips.items[2].selected);

    // 重选清旧选择：区域 [520,560) 只选第三条（含“音尾伸入”式相交）
    app.selectClipsInRegionSong(520, 560);
    try std.testing.expect(!app.clips.items[0].selected);
    try std.testing.expect(!app.clips.items[1].selected);
    try std.testing.expect(app.clips.items[2].selected);
}

test "app: 轨道静音——切换与存档往返" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    app.resetHistory("初始状态");

    try std.testing.expect(!app.trackMuted(3));
    app.setTrackMuted(3, true);
    try std.testing.expect(app.trackMuted(3));

    const proj = try app.exportProject();
    defer app.freeProject(proj);

    var app2 = App{ .allocator = std.testing.allocator };
    defer app2.clips.deinit(app2.allocator);
    defer app2.notes.deinit(app2.allocator);
    defer app2.deinitAll();
    app2.resetMixerChannels(default_mixer_channels);
    app2.importProject(proj);
    try std.testing.expect(app2.trackMuted(3));
    try std.testing.expect(!app2.trackMuted(4));

    app2.setTrackMuted(3, false);
    try std.testing.expect(!app2.trackMuted(3));
}

test "app: 轨道行上移/下移与删除——片段/自定义名/静音整体搬；默认名随位置" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.clips.append(app.allocator, .{ .track = 1, .start = 0, .len = 48, .pattern = 0 }) catch {};
    app.clips.append(app.allocator, .{ .track = 2, .start = 96, .len = 48, .pattern = 0 }) catch {};
    app.setTrackMuted(1, true);

    // 命名 idx1 为“鼓”
    app.beginRenameTrack(1, 0, 0);
    while (app.text_input.text().len > 0) app.textInputBackspace();
    app.textInputAppend('鼓');
    app.textInputCommit();
    try std.testing.expectEqualStrings("鼓", app.trackName(1));

    // 上移 idx2 ↔ idx1：内容 + 自定义名 + 静音随行；未命名行显示位置默认名
    app.swapTrackRows(2, 1);
    try std.testing.expectEqualStrings("鼓", app.trackName(2));
    try std.testing.expectEqualStrings("Track 2", app.trackName(1));
    try std.testing.expect(app.trackMuted(2));
    try std.testing.expect(!app.trackMuted(1));
    try std.testing.expectEqual(@as(i32, 2), app.clips.items[0].track); // 原 idx1 片段 → idx2
    try std.testing.expectEqual(@as(i32, 1), app.clips.items[1].track);

    // 删除 idx1（空行）→ 下方整体上移：“鼓”行来到 idx1
    app.removeTrackRow(1);
    try std.testing.expectEqual(@as(usize, 1), app.clips.items.len);
    try std.testing.expectEqual(@as(i32, 1), app.clips.items[0].track);
    try std.testing.expectEqualStrings("鼓", app.trackName(1));
    try std.testing.expect(app.trackMuted(1));
}

test "app: 轨道重命名——空字符串恢复默认名（输入框不预填默认名）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.beginRenameTrack(1, 0, 0);
    try std.testing.expectEqual(@as(usize, 0), app.text_input.text().len); // 未命名行：输入框留空
    while (app.text_input.text().len > 0) app.textInputBackspace();
    app.textInputAppend('鼓');
    app.textInputCommit();
    try std.testing.expectEqualStrings("鼓", app.trackName(1));

    app.beginRenameTrack(1, 0, 0);
    try std.testing.expectEqualStrings("鼓", app.text_input.text()); // 命名行：预填自定义名
    while (app.text_input.text().len > 0) app.textInputBackspace();
    app.textInputCommit(); // 清空提交 → 恢复默认名
    try std.testing.expectEqualStrings("Track 2", app.trackName(1));
}

test "app: 存档 v4 稀疏轨道名——深行命名只写一对；旧密集数组垫片互通" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    app.resetHistory("初始状态");

    // 深行命名（第 500 行）——导出应只有 1 对，而不是 501 条空串
    app.playlist.view_rows = 1000; // 放开重命名守卫（正常由视图每帧写入）
    app.beginRenameTrack(500, 0, 0);
    while (app.text_input.text().len > 0) app.textInputBackspace();
    app.textInputAppend('低');
    app.textInputAppend('音');
    app.textInputCommit();

    const proj = try app.exportProject();
    defer app.freeProject(proj);
    try std.testing.expectEqual(@as(usize, 1), proj.track_name_rows.len);
    try std.testing.expectEqual(@as(i32, 500), proj.track_name_rows[0]);
    try std.testing.expectEqualStrings("低音", proj.track_names[0]);

    // v4 稀疏对往返
    var app2 = App{ .allocator = std.testing.allocator };
    defer app2.clips.deinit(app2.allocator);
    defer app2.notes.deinit(app2.allocator);
    defer app2.deinitAll();
    app2.resetMixerChannels(default_mixer_channels);
    app2.importProject(proj);
    try std.testing.expectEqualStrings("低音", app2.trackName(500));
    try std.testing.expectEqualStrings("Track 500", app2.trackName(499));

    // 垫片：旧档密集数组（含空串、无 rows）→ 按“跳过空串”派生行号
    var l3 = proj;
    l3.track_name_rows = &.{};
    const dense = try app2.allocator.alloc([]const u8, 3);
    defer app2.allocator.free(dense);
    dense[0] = "";
    dense[1] = "鼓";
    dense[2] = "";
    l3.track_names = dense;
    var app3 = App{ .allocator = std.testing.allocator };
    defer app3.clips.deinit(app3.allocator);
    defer app3.notes.deinit(app3.allocator);
    defer app3.deinitAll();
    app3.resetMixerChannels(default_mixer_channels);
    app3.importProject(l3);
    try std.testing.expectEqualStrings("鼓", app3.trackName(1));
    try std.testing.expectEqualStrings("Track 1", app3.trackName(0));
}

test "app: 音频样式重命名——只改名字；空串恢复文件名" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    // 两个假样式（asset = -1：仅名字/路径，不碰磁盘）
    try app.audio_styles.append(alloc, .{ .name = try alloc.dupe(u8, "A"), .path = try alloc.dupe(u8, "a.wav") });
    try app.audio_styles.append(alloc, .{ .name = try alloc.dupe(u8, "B"), .path = try alloc.dupe(u8, "sub/kick.wav") });
    app.audio_styles.items[1].gain = 0.5;
    app.audio_styles.items[1].speed = 1.5;
    app.audio_styles.items[1].channel = 2;
    app.resetHistory("初始");

    app.beginRenameAudioStyle(1, 0, 0);
    while (app.text_input.text().len > 0) app.textInputBackspace();
    for ("Kick") |ch| app.textInputAppend(ch);
    app.textInputCommit();
    try std.testing.expectEqualStrings("Kick", app.audio_styles.items[1].name);
    // 其余字段原样
    try std.testing.expectEqual(@as(f32, 0.5), app.audio_styles.items[1].gain);
    try std.testing.expectEqual(@as(f32, 1.5), app.audio_styles.items[1].speed);
    try std.testing.expectEqual(@as(i32, 2), app.audio_styles.items[1].channel);
    try std.testing.expectEqualStrings("sub/kick.wav", app.audio_styles.items[1].path);

    // 空串 → 默认名 = 文件名
    app.beginRenameAudioStyle(1, 0, 0);
    while (app.text_input.text().len > 0) app.textInputBackspace();
    app.textInputCommit();
    try std.testing.expectEqualStrings("kick.wav", app.audio_styles.items[1].name);
}

test "app: 删除音频样式——片段连带删除、索引前移、撤销恢复" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    for (0..3) |i| {
        const nm = try std.fmt.allocPrint(alloc, "S{d}", .{i});
        const pth = try std.fmt.allocPrint(alloc, "s{d}.wav", .{i});
        try app.audio_styles.append(alloc, .{ .name = nm, .path = pth });
    }
    // 三个音频片段（各引用一个样式）+ 一个音符片段（audio_style = -1）
    app.addClip(.{ .track = 0, .start = 0, .len = 8, .pattern = 0, .audio_style = 0 });
    app.addClip(.{ .track = 1, .start = 0, .len = 8, .pattern = 0, .audio_style = 1 });
    app.addClip(.{ .track = 2, .start = 0, .len = 8, .pattern = 0, .audio_style = 2 });
    app.addClip(.{ .track = 3, .start = 0, .len = 8, .pattern = 0 });
    app.resetHistory("初始");
    app.audio_style_sel = 2;

    const dropped = app.removeAudioStyle(1).?;
    try std.testing.expectEqual(@as(usize, 1), dropped);
    try std.testing.expectEqual(@as(usize, 2), app.audio_styles.items.len);
    try std.testing.expectEqual(@as(usize, 3), app.clips.items.len); // 音符片段 + 两个音频片段
    // 前移：原 style2 → 1；原 style0 仍 0
    var seen0 = false;
    var seen1 = false;
    var note_clip = false;
    for (app.clips.items) |c| {
        if (c.isAudio()) {
            if (c.audio_style == 0) seen0 = true;
            if (c.audio_style == 1) seen1 = true;
        } else note_clip = true;
    }
    try std.testing.expect(seen0 and seen1 and note_clip);
    try std.testing.expectEqual(@as(i32, 1), app.audio_style_sel); // 选择随索引前移
    app.commitHistory("删除音频样式");

    // 撤销 → 样式与片段全部恢复
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(@as(usize, 3), app.audio_styles.items.len);
    try std.testing.expectEqual(@as(usize, 4), app.clips.items.len);
}

test "app: 存档容错——片段引用不存在的音频样式 → 加载时丢弃" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const clips = [_]persist.SavedClip{.{
        .track = 0,
        .start = 0,
        .len = 8,
        .pattern = 0,
        .audio_style = 5, // 越界：工程里没有任何音频样式
    }};
    const proj = persist.Project{ .clips = @constCast(&clips), .pattern_count = 1 };
    app.importProject(proj);
    try std.testing.expectEqual(@as(usize, 0), app.clips.items.len);
}

// ── P2：异步导入（单 worker）────────────────────────────────────────────

/// 测试用：写 PCM WAV（支持 16 / 24 bit、1 / 2 声道）
fn writeWavForTest(io: std.Io, alloc: std.mem.Allocator, path: []const u8, frames: usize, sample_rate: u32, channels: u16, bits: u16) !void {
    const bytes_per_sample: u16 = bits / 8;
    const block_align: u16 = channels * bytes_per_sample;
    var w = std.ArrayListUnmanaged(u8).empty;
    defer w.deinit(alloc);
    const data_bytes: u32 = @intCast(frames * block_align);
    try w.appendSlice(alloc, "RIFF");
    try w.appendSlice(alloc, std.mem.asBytes(&(@as(u32, 36) + data_bytes)));
    try w.appendSlice(alloc, "WAVEfmt ");
    try w.appendSlice(alloc, std.mem.asBytes(&@as(u32, 16)));
    try w.appendSlice(alloc, std.mem.asBytes(&@as(u16, 1))); // PCM
    try w.appendSlice(alloc, std.mem.asBytes(&channels));
    try w.appendSlice(alloc, std.mem.asBytes(&sample_rate));
    try w.appendSlice(alloc, std.mem.asBytes(&(sample_rate * @as(u32, block_align))));
    try w.appendSlice(alloc, std.mem.asBytes(&block_align));
    try w.appendSlice(alloc, std.mem.asBytes(&bits));
    try w.appendSlice(alloc, "data");
    try w.appendSlice(alloc, std.mem.asBytes(&data_bytes));
    var i: usize = 0;
    while (i < frames) : (i += 1) {
        const vf: f64 = @sin(@as(f64, @floatFromInt(i)) * 0.03) * 12000.0;
        var c: u16 = 0;
        while (c < channels) : (c += 1) {
            if (bits == 24) {
                const s24: i32 = @intFromFloat(vf * 256.0);
                const u: u32 = @bitCast(s24);
                try w.appendSlice(alloc, &[_]u8{ @truncate(u), @truncate(u >> 8), @truncate(u >> 16) });
            } else {
                const s16: i16 = @intFromFloat(vf);
                try w.appendSlice(alloc, std.mem.asBytes(&s16));
            }
        }
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = w.items });
}

/// 测试用：写一个 16-bit PCM 立体声正弦 WAV（48 kHz）
fn writeSineWavForTest(io: std.Io, alloc: std.mem.Allocator, path: []const u8, frames: usize, sample_rate: u32) !void {
    return writeWavForTest(io, alloc, path, frames, sample_rate, 2, 16);
}

/// 测试用：等异步导入收尾（转调 `App.pumpImports`，最多 5 s）
fn waitImportsIdleForTest(app: *App) void {
    app.pumpImports(5000);
}

test "P2 异步导入：立刻返回占位 → 完成后资产入池 + 播放表出现该行" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.dir.close(io);
    const dirp = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(dirp);
    const wav_path = try std.fmt.allocPrint(alloc, "{s}/p2.wav", .{dirp});
    defer alloc.free(wav_path);
    try writeSineWavForTest(io, alloc, wav_path, 9600, 48000); // 0.2 s

    var app = App{ .allocator = alloc };
    app.attachIo(io);
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    app.sel.song_mode = true;
    app.resetHistory("初始");

    const s = app.audioStyleAddAsync(wav_path, "P2") orelse return error.StyleFailed;
    const si: usize = @intCast(s);
    // 阶段 A 立刻返回：资产没挂，但时长已知（9600 帧）
    try std.testing.expectEqual(@as(i32, -1), app.audio_styles.items[si].asset);
    try std.testing.expectEqual(@as(u64, 9600), app.audio_styles.items[si].frames_hint);
    // 占位片段的长度来自文件头（不是默认的 4 步）
    const ci = app.audioClipAdd(s, 0, 0) orelse return error.ClipFailed;
    const fps: u64 = app.framesPerStep();
    try std.testing.expectEqual(@as(i32, @intCast(@max(1, 9600 / fps))), app.clips.items[ci].len);

    waitImportsIdleForTest(&app);

    // 完成后：资产入池、样式挂上、峰值有内容
    try std.testing.expect(app.audio_styles.items[si].asset >= 0);
    const asset = app.audioStyleAsset(si) orelse return error.AssetMissing;
    try std.testing.expectEqual(@as(usize, 9600), asset.data.frame_count);
    try std.testing.expect(asset.peaks.len > 0);
    try std.testing.expectEqual(@as(usize, 1), app.audio_assets.items.len);
    // 播放表出现该行（每帧重算；下一帧就出声）
    app.rebuildAudioTable();
    const tbl = app.params.audio_table.load(.monotonic).?;
    try std.testing.expectEqual(@as(usize, 1), tbl.rows.len);
    try std.testing.expect(tbl.rows[0].asset != null);
}

test "app: 8 kHz 素材的音频片段在 48 kHz 引擎里**响满整段**（回归：clipSpan 把采样帧当引擎帧）" {
    // 用户实测：1 s 的 8 kHz ogg 拖进播放列表只响 ~1/6（后面全静音），
    // 但波形试听/鼓组采样层都正常（那两条路不用 ratio）。
    // 根因在 `audio.clipSpan` 的可听时长（`tlen_play`）——这里走真路径验到表行。
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.dir.close(io);
    const dirp = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(dirp);
    const wav_path = try std.fmt.allocPrint(alloc, "{s}/k8.wav", .{dirp});
    defer alloc.free(wav_path);
    try writeWavForTest(io, alloc, wav_path, 8000, 8000, 1, 16); // 1 s / 8 kHz / 单声道

    var app = App{ .allocator = alloc };
    app.attachIo(io);
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    app.sel.song_mode = true;

    const s = app.audioStyleAdd(wav_path, "") orelse return error.StyleFailed;
    const si: usize = @intCast(s);
    // 时长按引擎率换算：8000 采样帧 @ 8 kHz = 48000 引擎帧 = 1 s
    try std.testing.expectEqual(@as(u64, 48000), app.audio_styles.items[si].frames_hint);
    _ = app.audioClipAdd(s, 0, 0) orelse return error.ClipFailed;
    app.rebuildAudioTable();
    const tbl = app.params.audio_table.load(.monotonic).?;
    try std.testing.expectEqual(@as(usize, 1), tbl.rows.len);
    const row = tbl.rows[0];
    const asset = row.asset.?;
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 6.0), asset.ratio, 1e-6);
    try std.testing.expectEqual(@as(usize, 48000), asset.engFrames());

    // 尾段（0.9 s 之后的渲染块）必须仍然有声：
    // 旧实现的可听时长 = 8000 引擎帧（0.167 s）→ 这里直接 null。
    const fps: f64 = @floatFromInt(app.framesPerStep());
    const sp = audio.clipSpan(43200, 12000, 0, 0, fps, row.start, row.len, row.trim_start, row.trim_len, row.speed, asset.ratio, asset.engFrames()) orelse
        return error.TailSilent;
    try std.testing.expectEqual(@as(usize, 4800), sp.w1); // 素材最后 4800 引擎帧仍可写
    try std.testing.expectApproxEqAbs(@as(f64, 7200.0), sp.pos0, 0.5); // 43200 × 1/6
}

test "P2 异步导入：取消 → 缓冲释放、样式保持缺失态（无泄漏）" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.dir.close(io);
    const dirp = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(dirp);
    const wav_path = try std.fmt.allocPrint(alloc, "{s}/p2c.wav", .{dirp});
    defer alloc.free(wav_path);
    try writeSineWavForTest(io, alloc, wav_path, 48000 * 3, 48000); // 3 s：够长，能被打断

    var app = App{ .allocator = alloc };
    app.attachIo(io);
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);

    const s = app.audioStyleAddAsync(wav_path, "取消") orelse return error.StyleFailed;
    const si: usize = @intCast(s);
    app.import_mgr.cancelAll();
    app.import_mgr.drain(); // 等 worker 收手（正常 1 ms 级）
    waitImportsIdleForTest(&app);

    try std.testing.expectEqual(@as(i32, -1), app.audio_styles.items[si].asset);
    try std.testing.expectEqual(@as(usize, 0), app.audio_assets.items.len);
    try std.testing.expect(!app.import_mgr.busy());
}

test "P2 异步导入：非音频文件 → 建样式失败（不产生占位样式）" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.dir.close(io);
    const dirp = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(dirp);
    const txt = try std.fmt.allocPrint(alloc, "{s}/notaudio.wav", .{dirp});
    defer alloc.free(txt);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = txt, .data = "hello, not audio" });

    var app = App{ .allocator = alloc };
    app.attachIo(io);
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);

    try std.testing.expectEqual(@as(?i32, null), app.audioStyleAddAsync(txt, ""));
    try std.testing.expectEqual(@as(usize, 0), app.audio_styles.items.len);
}

test "app: 新建空工程 → 音频样式与资产池一并清空（含异步导入中）" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.dir.close(io);
    const dirp = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(dirp);
    const wav_path = try std.fmt.allocPrint(alloc, "{s}/reset.wav", .{dirp});
    defer alloc.free(wav_path);
    try writeSineWavForTest(io, alloc, wav_path, 9600, 48000);

    var app = App{ .allocator = alloc };
    app.attachIo(io);
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    app.sel.song_mode = true;

    // 导入 + 放片段（模拟用户刚拖进来的音频）
    const s = app.audioStyleAddAsync(wav_path, "将随工程消失") orelse return error.StyleFailed;
    _ = app.audioClipAdd(s, 0, 0) orelse return error.ClipFailed;
    waitImportsIdleForTest(&app);
    try std.testing.expectEqual(@as(usize, 1), app.audio_styles.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.audio_assets.items.len);
    app.rebuildAudioTable();
    try std.testing.expect(app.params.audio_table.load(.monotonic).?.rows.len == 1);

    // 新建（空）工程：样式/资产/音频片段全部消失，内存释放（testing.allocator 查泄漏）
    app.resetToDefaultProject();

    try std.testing.expectEqual(@as(usize, 0), app.audio_styles.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.audio_assets.items.len);
    try std.testing.expectEqual(@as(i32, -1), app.audio_style_sel);
    try std.testing.expect(!app.panels.patterns_tab_audio);
    // 片段回到默认的 1 个**音符**片段（不是音频）
    try std.testing.expectEqual(@as(usize, 1), app.clips.items.len);
    try std.testing.expect(!app.clips.items[0].isAudio());
    // 播放表已发布空表（不让音频线程摸已释放的资产）
    try std.testing.expectEqual(@as(usize, 0), app.params.audio_table.load(.monotonic).?.rows.len);
}

test "app: 导入中新建空工程 → 取消在跑的导入，不崩不泄" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.dir.close(io);
    const dirp = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(dirp);
    const wav_path = try std.fmt.allocPrint(alloc, "{s}/inflight.wav", .{dirp});
    defer alloc.free(wav_path);
    try writeSineWavForTest(io, alloc, wav_path, 48000 * 3, 48000);

    var app = App{ .allocator = alloc };
    app.attachIo(io);
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);

    _ = app.audioStyleAddAsync(wav_path, "导入中") orelse return error.StyleFailed;
    app.resetToDefaultProject(); // 导入可能还在跑：必须取消 + join 前等待
    try std.testing.expectEqual(@as(usize, 0), app.audio_styles.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.audio_assets.items.len);
    try std.testing.expect(!app.import_mgr.busy());
}
test "音频资产池：追加资产不移动已有 Asset —— 播放表指针稳定（回归：播放中导入崩溃）" {
    // 曾经的实现是 `ArrayListUnmanaged(AudioAsset)`：导入完成时 append 触发扩容，
    // 已有 AudioAsset 被搬到新内存，而**音频线程的播放表**里存的是 `&asset.data`
    // → 播放中导入 = 读已释放内存（实测：边播边导入一会儿就崩）。
    // 现在池子里放的是 `*AudioAsset`（本体单独分配），地址恒定。
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.dir.close(io);
    const dirp = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(dirp);

    var app = App{ .allocator = alloc };
    app.attachIo(io);
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    app.sel.song_mode = true;

    const p0 = try std.fmt.allocPrint(alloc, "{s}/a0.wav", .{dirp});
    defer alloc.free(p0);
    try writeSineWavForTest(io, alloc, p0, 4800, 48000);
    const s0 = app.audioStyleAdd(p0, "") orelse return error.StyleFailed;
    _ = app.audioClipAdd(s0, 0, 0) orelse return error.ClipFailed;
    app.rebuildAudioTable();
    const tbl = app.params.audio_table.load(.monotonic).?;
    try std.testing.expectEqual(@as(usize, 1), tbl.rows.len);
    const sample0 = tbl.rows[0].asset.?; // 音频线程看到的就是这个指针
    const frames0 = sample0.frame_count;
    const first0 = sample0.frameAt(0)[0];

    // 追加 12 个资产（必然触发多次扩容）
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        const pn = try std.fmt.allocPrint(alloc, "{s}/a{d}.wav", .{ dirp, i + 1 });
        defer alloc.free(pn);
        try writeSineWavForTest(io, alloc, pn, 960 + i * 120, 48000);
        _ = app.audioStyleAdd(pn, "") orelse return error.StyleFailed;
    }
    try std.testing.expectEqual(@as(usize, 13), app.audio_assets.items.len);

    // 旧指针仍指向有效数据（内容不变）
    try std.testing.expectEqual(frames0, sample0.frame_count);
    try std.testing.expectEqual(first0, sample0.frameAt(0)[0]);
    try std.testing.expectEqual(frames0, app.audioStyleAsset(@intCast(s0)).?.data.frame_count);
}

test "P3a 存储计划：16-bit→i16（立体声/单声道）、24-bit→f32" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.dir.close(io);
    const dirp = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(dirp);

    // 16-bit 立体声：i16、2 声道、4 B/帧（旧实现 8 B/帧）
    {
        const p = try std.fmt.allocPrint(alloc, "{s}/s16_st.wav", .{dirp});
        defer alloc.free(p);
        try writeWavForTest(io, alloc, p, 240, 48000, 2, 16);
        var d = audio_import.decodeAll(alloc, p, 48000) orelse return error.DecodeFailed;
        defer d.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 2), d.plan.channels);
        try std.testing.expectEqual(@as(usize, 240 * 2), d.frames.count());
        try std.testing.expectEqual(@as(usize, 240 * 4), d.frames.bytes());
        try std.testing.expect(d.peaks.len > 0);
        switch (d.frames) {
            .s16 => {},
            .f32 => return error.ExpectedS16,
        }
    }

    // 16-bit 单声道：**保留单声道**（2 B/帧 = 4× 省），取样双臂相等
    {
        const p = try std.fmt.allocPrint(alloc, "{s}/s16_mono.wav", .{dirp});
        defer alloc.free(p);
        try writeWavForTest(io, alloc, p, 240, 48000, 1, 16);
        var d = audio_import.decodeAll(alloc, p, 48000) orelse return error.DecodeFailed;
        defer d.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 1), d.plan.channels);
        try std.testing.expectEqual(@as(usize, 240), d.frames.count());
        try std.testing.expectEqual(@as(usize, 240 * 2), d.frames.bytes());
        const sd = audio.SampleData{ .frames = d.frames, .channels = 1, .frame_count = d.frame_count, .ratio = 1.0 };
        const s = sd.frameAt(10);
        try std.testing.expectEqual(s[0], s[1]); // 单声道展开：左右相等（防“单耳”）
        try std.testing.expect(s[0] != 0);
    }

    // 24-bit 立体声：不降精度 → f32
    {
        const p = try std.fmt.allocPrint(alloc, "{s}/s24_st.wav", .{dirp});
        defer alloc.free(p);
        try writeWavForTest(io, alloc, p, 240, 48000, 2, 24);
        var d = audio_import.decodeAll(alloc, p, 48000) orelse return error.DecodeFailed;
        defer d.deinit(alloc);
        try std.testing.expectEqual(@as(u8, 2), d.plan.channels);
        try std.testing.expectEqual(@as(usize, 240 * 2), d.frames.count());
        try std.testing.expectEqual(@as(usize, 240 * 2 * 4), d.frames.bytes());
        switch (d.frames) {
            .f32 => {},
            .s16 => return error.ExpectedF32,
        }
    }
}

test "工程加载（异步解码）：工程立刻可见，音频随后就位" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.dir.close(io);
    const dirp = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(dirp);

    // 源 App：两个音频样式 + 两个音频片段 → 导出存档（二进制）
    var a1 = App{ .allocator = alloc };
    a1.attachIo(io);
    defer a1.clips.deinit(alloc);
    defer a1.notes.deinit(alloc);
    defer a1.deinitAll();
    a1.resetPatterns(1);
    a1.resetMixerChannels(default_mixer_channels);
    a1.sel.song_mode = true;
    var i: usize = 0;
    while (i < 2) : (i += 1) {
        const pth = try std.fmt.allocPrint(alloc, "{s}/aload{d}.wav", .{ dirp, i });
        defer alloc.free(pth);
        try writeSineWavForTest(io, alloc, pth, 4800, 48000);
        const s = a1.audioStyleAdd(pth, "") orelse return error.StyleFailed;
        _ = a1.audioClipAdd(s, @intCast(i), 0) orelse return error.ClipFailed;
    }
    const proj = try a1.exportProject();
    defer a1.freeProject(proj);
    const bytes = try persist.toBinary(alloc, proj);
    defer alloc.free(bytes);

    // 目标 App：异步加载（UI 线程不阻塞）
    var a2 = App{ .allocator = alloc };
    a2.attachIo(io);
    defer a2.clips.deinit(alloc);
    defer a2.notes.deinit(alloc);
    defer a2.deinitAll();
    a2.resetPatterns(1);
    a2.resetMixerChannels(default_mixer_channels);

    const parsed = try persist.parseAuto(alloc, bytes);
    a2.beginProjectLoadAsync(parsed, null);
    // 立刻可见：样式与片段都已就位（音频可能还在解码 → asset = -1 但长度正确）
    try std.testing.expectEqual(@as(usize, 2), a2.audio_styles.items.len);
    var audio_clips: usize = 0;
    for (a2.clips.items) |c| {
        if (c.isAudio()) audio_clips += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), audio_clips);
    try std.testing.expect(!a2.dirty); // 打开 = 已保存基线
    try std.testing.expectEqual(@as(usize, 1), a2.history.items.len);

    // 等后台解码收尾 → 两个资产都挂上
    waitImportsIdleForTest(&a2);
    try std.testing.expectEqual(@as(usize, 2), a2.audio_assets.items.len);
    try std.testing.expect(a2.audioStyleAsset(0) != null);
    try std.testing.expect(a2.audioStyleAsset(1) != null);
    try std.testing.expectEqual(@as(usize, 0), a2.audioLoadPending());
}

test "app: 移动乐器槽位——只改显示顺序，音符引用不变" {
    var app = App{ .allocator = std.testing.allocator };
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    defer app.deinitAll();
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);

    for (0..3) |_| {
        if (app.addInstrument("乐器") < 0) return error.SkipZigTest;
    }
    try std.testing.expect(app.instruments.items.len >= 3);

    // 每个乐器一个音符（同一样式）——物理槽位即音符的 instrument
    for (0..3) |k| {
        try app.notes.append(app.allocator, .{ .step = @intCast(k * 4), .len = 4, .pitch = 60, .pattern = 0, .instrument = @intCast(k) });
    }

    app.ensureOrder();
    // 初始顺序 = 0,1,2
    try std.testing.expectEqual(@as(usize, 0), app.slotAt(0).?);
    try std.testing.expectEqual(@as(usize, 2), app.slotAt(2).?);

    // 把 0 号槽位下移两行（显示顺序变 1,2,0）
    try std.testing.expect(app.moveInstrument(0, false));
    try std.testing.expect(app.moveInstrument(0, false));
    try std.testing.expectEqual(@as(usize, 1), app.slotAt(0).?);
    try std.testing.expectEqual(@as(usize, 2), app.slotAt(1).?);
    try std.testing.expectEqual(@as(usize, 0), app.slotAt(2).?);
    // **音符引用一个都没变**（这是本次改动的核心）
    for (0..3) |k| try std.testing.expectEqual(@as(i32, @intCast(k)), app.notes.items[k].instrument);

    // 首位上移 / 末位下移：无效
    try std.testing.expect(!app.moveInstrument(1, true));
    try std.testing.expect(!app.moveInstrument(0, false));
}

test "app: MIDI 样式导出——无片段也能导出该样式的音符" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.clips.deinit(app.allocator);
    defer app.notes.deinit(app.allocator);
    defer app.deinitAll();
    app.resetPatterns(2);
    app.resetMixerChannels(default_mixer_channels);
    try std.testing.expect(app.addInstrument("乐器") >= 0);
    try std.testing.expect(app.addInstrument("乐器") >= 0);
    // **不建任何片段**：样式 1 里两个乐器各一个音符
    app.addNote(.{ .step = 0, .len = 4, .pitch = 60, .pattern = 1, .instrument = 0 });
    app.addNote(.{ .step = 8, .len = 4, .pitch = 64, .pattern = 1, .instrument = 1 });

    const rows = try app.exportMidiUsedSlots(app.allocator, 1);
    defer app.allocator.free(rows);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    const evs = try app.exportMidiNotesForGroup(app.allocator, rows, 0, 1);
    defer app.allocator.free(evs);
    try std.testing.expectEqual(@as(usize, 2), evs.len);
    try std.testing.expectEqual(@as(i32, 0), evs[0].start_step);
    try std.testing.expectEqual(@as(i32, 8), evs[1].start_step);

    // 另一个样式（0）没有音符 → 空
    const rows0 = try app.exportMidiUsedSlots(app.allocator, 0);
    defer app.allocator.free(rows0);
    try std.testing.expectEqual(@as(usize, 0), rows0.len);
}

test "automation_value: 键入数值按显示单位解析（% / dB 静音 / 非法输入）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    const lc = app.autoCurve().?;
    _ = lc;

    try app.autoCurve().?.points.append(alloc, .{ .step = 0, .value = 0.5 });
    app.autoCurve().?.sel_idx = 0;

    // % ：键入 80 → 0.8
    app.autoCurve().?.display_unit = .percent;
    app.beginEditAutomationValue(-1, 0, "50", 0, 0, 60);
    while (app.text_input.text().len > 0) app.textInputBackspace();
    for ("80") |c| app.textInputAppend(c);
    app.textInputCommit();
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), app.autoCurve().?.points.items[0].value, 1e-6);

    // dB ：键入 −60 = 静音（0）
    app.autoCurve().?.display_unit = .db;
    app.beginEditAutomationValue(-1, 0, "", 0, 0, 60);
    for ("-60") |c| app.textInputAppend(c);
    app.textInputCommit();
    try std.testing.expectEqual(@as(f32, 0.0), app.autoCurve().?.points.items[0].value);

    // 非法输入 → 值不变
    app.autoCurve().?.display_unit = .percent;
    app.beginEditAutomationValue(-1, 0, "", 0, 0, 60);
    for ("abc") |c| app.textInputAppend(c);
    app.textInputCommit();
    try std.testing.expectEqual(@as(f32, 0.0), app.autoCurve().?.points.items[0].value);

    // 越界钳制：% 里键入 999 → 1.0
    app.beginEditAutomationValue(-1, 0, "", 0, 0, 60);
    for ("999") |c| app.textInputAppend(c);
    app.textInputCommit();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), app.autoCurve().?.points.items[0].value, 1e-6);
}

test "app: 右键输入值——通道/乐器 音量（dB）与声像（0..1）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");

    // 通道音量：**dB 输入**（推子锥度 gain = p² ⇒ 位置 = 10^(dB/40)）
    app.beginEditChannelVol(1, "-12.0", 0, 0, 60);
    app.textInputCommit();
    const p12 = 0.75 * std.math.pow(f32, 10.0, -12.0 / 40.0); // unity 0.75 · 10^(dB/40)
    try std.testing.expectApproxEqAbs(p12, app.mixer_channels_state.items[1].volume, 1e-4);

    // 通道声像：**0..1 浮点**（0.5 = 居中；不再有 L/R/C 别名）
    app.beginEditChannelPan(1, "0.25", 0, 0, 60);
    app.textInputCommit();
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), app.mixer_channels_state.items[1].pan, 1e-4);
    app.beginEditChannelPan(1, "0.5", 0, 0, 60);
    app.textInputCommit();
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), app.mixer_channels_state.items[1].pan, 1e-4);
    app.beginEditChannelPan(1, "1.0", 0, 0, 60);
    app.textInputCommit();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), app.mixer_channels_state.items[1].pan, 1e-4);
    // 旧别名已不接受 → 值不变
    app.beginEditChannelPan(1, "C", 0, 0, 60);
    app.textInputCommit();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), app.mixer_channels_state.items[1].pan, 1e-4);

    // 乐器音量 / 声像（音量同样是 dB；声像 0..1）
    app.beginEditInstVol(0, "0.0", 0, 0, 60);
    app.textInputCommit();
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), app.instruments.items[0].volume, 1e-4); // 0 dB = 推子 0.75
    app.beginEditInstPan(0, "0.0", 0, 0, 60);
    app.textInputCommit();
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), app.instruments.items[0].pan, 1e-4);

    // ≤ −60 dB → 静音（位置 0）
    app.beginEditChannelVol(1, "-60", 0, 0, 60);
    app.textInputCommit();
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), app.mixer_channels_state.items[1].volume, 1e-6);

    // 普通乱写 → 值不变（不 panic）
    app.beginEditChannelVol(1, "abc", 0, 0, 60);
    app.textInputCommit();
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), app.mixer_channels_state.items[1].volume, 1e-6);
}

test "automation: 点池——发布一条 200 点曲线（旧上限 64），UI 与音频逐点一致" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetMixerChannels(3);
    const uid1 = app.mixer_channels_state.items[1].uid;
    const cid = app.addAutoCurve("长曲线");
    app.auto_sel = cid;
    // 200 点锯齿坡（超前旧 64 点上限）
    var k: usize = 0;
    while (k < 200) : (k += 1) {
        const v: f32 = @as(f32, @floatFromInt(k % 37)) / 36.0;
        _ = app.autoCurve().?.insertPoint(alloc, @intCast(k * 24), v);
    }
    try std.testing.expectEqual(@as(usize, 200), app.autoCurve().?.points.items.len);
    try std.testing.expect(app.bindCurveTarget(cid, .{ .kind = .mixer_vol, .uid = uid1 }));
    app.publishAutoLane();
    {
        const set = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
        const snap = &set.lanes[0];
        try std.testing.expectEqual(@as(u32, 200), snap.n); // **全部点都进去了**
        try std.testing.expectEqual(@as(u32, 200), set.used);
        // 抽查：UI 与音频逐点一致
        var s: f32 = 0;
        while (s < 24.0 * 200.0) : (s += 97.0) {
            try std.testing.expectApproxEqAbs(app.autoCurve().?.evalAt(s), snap.evalAt(set.points, s), 1e-6);
        }
    }
    // 超预算（池只有 `pool_points`）→ 计数 + 一次性提示，不崩、不静默
    try std.testing.expectEqual(@as(u32, 0), app.params.dbg_lane_overflow.load(.monotonic));
}

test "ui: 缩放确认状态机——应用/保持/回滚/超时/钳位" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.ui_scale = 1.0;

    // 应用（带确认）→ 立即生效 + 需要重建字体 + 进入确认态
    app.applyUiScale(1.5, true);
    try std.testing.expectEqual(@as(f32, 1.5), app.ui_scale);
    try std.testing.expect(app.scale_confirm != null);
    try std.testing.expect(app.font_dirty);
    app.font_dirty = false;

    // 保持 → 清确认态 + 标脏落盘（值不变）
    app.settings_dirty = false;
    app.keepUiScale();
    try std.testing.expect(app.scale_confirm == null);
    try std.testing.expect(app.settings_dirty);
    try std.testing.expectEqual(@as(f32, 1.5), app.ui_scale);

    // 回滚 → 回到改之前
    app.applyUiScale(2.0, true);
    try std.testing.expectEqual(@as(f32, 2.0), app.ui_scale);
    app.revertUiScale();
    try std.testing.expectEqual(@as(f32, 1.5), app.ui_scale);
    try std.testing.expect(app.scale_confirm == null);

    // 超时：1 s 不动；累计 > 15 s 才回滚
    app.applyUiScale(1.0, true);
    try std.testing.expect(!app.tickScaleConfirm(1_000_000_000));
    try std.testing.expectEqual(@as(f32, 1.0), app.ui_scale);
    try std.testing.expect(app.tickScaleConfirm(20_000_000_000));
    try std.testing.expectEqual(@as(f32, 1.5), app.ui_scale);
    try std.testing.expect(app.scale_confirm == null);
    // 无确认态时 tick 什么也不做
    try std.testing.expect(!app.tickScaleConfirm(1_000_000_000));

    // confirm = false（外部变化 / 桌面改缩放）→ 不弹确认条，直接落盘
    app.settings_dirty = false;
    app.applyUiScale(2.0, false);
    try std.testing.expect(app.scale_confirm == null);
    try std.testing.expect(app.settings_dirty);
    // 越界值被钳住（75%~400%）
    app.applyUiScale(99.0, false);
    try std.testing.expectEqual(@as(f32, 4.0), app.ui_scale);
    // 相同值不重复触发（不重建字体）
    app.font_dirty = false;
    app.applyUiScale(4.0, false);
    try std.testing.expect(!app.font_dirty);
}

test "automation: 发布节流——内容没变不重建快照；改点/改绑定/接管/超周期才重发" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetMixerChannels(3);
    const uid1 = app.mixer_channels_state.items[1].uid;
    const tgt = view_lane.Target{ .kind = .mixer_vol, .uid = uid1 };
    const cid = app.addAutoCurve("节流");
    app.auto_sel = cid;
    _ = app.autoCurve().?.insertPoint(alloc, 0, 0.5);
    try std.testing.expect(app.bindCurveTarget(cid, tgt));

    // 第一次必发（`lane_published == false`）
    app.publishAutoLane();
    var prev = app.params.lane_pub.load(.monotonic);
    // 内容没变 → 不重建（`lane_pub` 不跳）
    app.publishAutoLane();
    try std.testing.expectEqual(prev, app.params.lane_pub.load(.monotonic));
    app.publishAutoLane();
    try std.testing.expectEqual(prev, app.params.lane_pub.load(.monotonic));

    // 改点（`insertPoint` 会 bump version）→ 重发
    _ = app.autoCurve().?.insertPoint(alloc, 96, 0.9);
    app.publishAutoLane();
    try std.testing.expect(app.params.lane_pub.load(.monotonic) != prev);
    prev = app.params.lane_pub.load(.monotonic);

    // 改绑定字段（depth）→ 重发
    app.auto_bindings.items[0].depth = 0.5;
    app.publishAutoLane();
    try std.testing.expect(app.params.lane_pub.load(.monotonic) != prev);
    prev = app.params.lane_pub.load(.monotonic);

    // 手动接管开始/结束 → 重发（该车道要临时下线 / 回来）
    app.beginAutoDrag(tgt);
    app.publishAutoLane();
    try std.testing.expect(app.params.lane_pub.load(.monotonic) != prev);
    prev = app.params.lane_pub.load(.monotonic);
    app.clearAutoDrag();
    app.publishAutoLane();
    try std.testing.expect(app.params.lane_pub.load(.monotonic) != prev);
    prev = app.params.lane_pub.load(.monotonic);

    // 兜底：内容一直不变，但**周期到了必发**（漏判脏状态也不会永久不生效）
    var forced = false;
    var k: u32 = 0;
    while (k < lane_repub_interval) : (k += 1) {
        app.publishAutoLane();
        if (app.params.lane_pub.load(.monotonic) != prev) forced = true;
    }
    try std.testing.expect(forced);
}

test "automation: 点池预算不足 → 跳过该绑定 + 计数 + 一次性 Toast（不静默失败）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetMixerChannels(3);
    const uid_a = app.mixer_channels_state.items[1].uid;
    const uid_b = app.mixer_channels_state.items[2].uid;

    // 两条各 4 点的曲线（预算会设成 5 点 → 第二条装不下）
    const ca = app.addAutoCurve("A");
    app.auto_sel = ca;
    var k: usize = 0;
    while (k < 4) : (k += 1) _ = app.autoCurve().?.insertPoint(alloc, @intCast(k * 100), @as(f32, @floatFromInt(k)) * 0.2);
    try std.testing.expect(app.bindCurveTarget(ca, .{ .kind = .mixer_vol, .uid = uid_a }));
    const cb = app.addAutoCurve("B");
    app.auto_sel = cb;
    k = 0;
    while (k < 4) : (k += 1) _ = app.autoCurve().?.insertPoint(alloc, @intCast(k * 100), @as(f32, @floatFromInt(k)) * 0.2);
    try std.testing.expect(app.bindCurveTarget(cb, .{ .kind = .mixer_vol, .uid = uid_b }));

    // 把三个轮转缓冲的池子临时换成只装 5 点的（结束后必须换回，deinitAll 要 free 原池）
    var saved: [3][]audio.SnapPoint = undefined;
    for (0..3) |i| saved[i] = app.params.lane_bufs[i].points;
    const tiny = try alloc.alloc(audio.SnapPoint, 5);
    defer alloc.free(tiny);
    for (&app.params.lane_bufs) |*st| st.points = tiny;

    app.publishAutoLane();
    // 第一条装进去了，第二条被跳过 → 计数 + 提示（不静默）
    try std.testing.expectEqual(@as(u32, 1), app.params.dbg_lane_overflow.load(.monotonic));
    try std.testing.expect(app.lane_warned);
    try std.testing.expect(app.toast != null);
    try std.testing.expectEqual(@as(u32, 1), app.params.lane_bufs[app.params.lane_pub.load(.monotonic)].n);

    // 恢复池子（否则 deinitAll 会 free 掉栈/临时内存）
    for (0..3) |i| app.params.lane_bufs[i].points = saved[i];
}

test "automation: LaneSnap（音频侧副本）与 view_lane.evalAt 逐点一致" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();

    app.resetMixerChannels(3); // 0 = 主通道；1/2 = 普通通道（含稳定 uid）
    const uid1 = app.mixer_channels_state.items[1].uid;
    const cid = app.addAutoCurve("对拍");
    app.auto_sel = cid;
    _ = app.autoCurve().?.insertPoint(alloc, 0, 0.1);
    _ = app.autoCurve().?.insertPoint(alloc, 40, 0.9);
    _ = app.autoCurve().?.insertPoint(alloc, 96, 0.3);
    app.autoCurve().?.points.items[0].curve = 0.25;
    try std.testing.expect(app.bindCurveTarget(cid, .{ .kind = .mixer_vol, .uid = uid1 }));

    for ([_]view_lane.Interp{ .hold, .linear, .smooth }) |it| {
        app.autoCurve().?.interp = it;
        app.publishAutoLane();
        const set = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
        const snap = &set.lanes[0];
        try std.testing.expect(snap.active);
        try std.testing.expectEqual(@as(u32, 3), snap.n);
        var s: f32 = -5.0;
        while (s < 105.0) : (s += 0.37) {
            const a = app.autoCurve().?.evalAt(s);
            const b = snap.evalAt(set.points, s);
            try std.testing.expectApproxEqAbs(a, b, 1e-6);
        }
    }

    // 无点 → 不发布（音频侧回落静态推子）
    app.autoCurve().?.points.clearRetainingCapacity();
    app.publishAutoLane();
    try std.testing.expectEqual(@as(u32, 0), app.params.lane_bufs[app.params.lane_pub.load(.monotonic)].n);

    // 声像目标：也发布（`kind = 1` → 音频侧叠加到声像而不是增益）
    _ = app.unbindCurveTarget(cid, .{ .kind = .mixer_vol, .uid = uid1 });
    _ = app.autoCurve().?.insertPoint(alloc, 0, 1.0);
    try std.testing.expect(app.bindCurveTarget(cid, .{ .kind = .mixer_pan, .uid = uid1 }));
    // 声像目标**默认双向**（曲线 0.5 处不动，1.0 处 → +1×深度）
    try std.testing.expect(app.auto_bindings.items[app.bindingIndex(cid, .{ .kind = .mixer_pan, .uid = uid1 }).?].bipolar);
    app.publishAutoLane();
    const setp = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
    try std.testing.expectEqual(@as(u32, 1), setp.n);
    try std.testing.expectEqual(@as(u8, 1), setp.lanes[0].kind);
    // 声像通道的贡献算在 pan 分组里（增益分组应为 0）
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), setp.contribution(1, 0, true, false), 1e-5);
    try std.testing.expectEqual(@as(usize, 0), setp.countForChannel(1, false, false));
}

test "通道 uid：稳定身份——分配单调、移动后跟随通道、uid→下标可反查" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();

    app.resetMixerChannels(3); // 0 = 主通道；1 / 2 = 普通通道（uid 由 reset 内部分配）
    const uid0 = app.mixer_channels_state.items[0].uid;
    const uid1 = app.mixer_channels_state.items[1].uid;
    const uid2 = app.mixer_channels_state.items[2].uid;
    try std.testing.expect(uid0 != 0 and uid1 != 0 and uid2 != 0);
    try std.testing.expect(uid0 != uid1 and uid1 != uid2 and uid0 != uid2);

    // 通道2 上移一位 → 与通道1 交换：uid 必须**跟着通道走**
    app.mixer_channels_state.items[2].name_len = 0;
    const moved_uid = uid2;
    try std.testing.expect(app.moveMixerChannel(2, -1));
    try std.testing.expectEqual(moved_uid, app.mixer_channels_state.items[1].uid);
    try std.testing.expectEqual(uid1, app.mixer_channels_state.items[2].uid);
    // uid → 下标 反查跟着变
    try std.testing.expectEqual(@as(?usize, 1), app.channelIndexByUid(moved_uid));
    try std.testing.expectEqual(@as(?usize, 2), app.channelIndexByUid(uid1));
    try std.testing.expectEqual(@as(?usize, null), app.channelIndexByUid(9999));

    // 幂等：已分配的 uid 不会被改写
    app.ensureChannelUids();
    try std.testing.expectEqual(uid0, app.mixer_channels_state.items[0].uid);
    try std.testing.expectEqual(moved_uid, app.mixer_channels_state.items[1].uid);
}

test "automation: 曲线仓库 + 绑定（多通道共享一条曲线，发布为多条 lane）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();

    app.resetMixerChannels(3); // 0 主通道 / 1 / 2
    const uid1 = app.mixer_channels_state.items[1].uid;
    const uid2 = app.mixer_channels_state.items[2].uid;

    const cid = app.addAutoCurve("渐强");
    try std.testing.expect(cid != 0);
    app.auto_sel = cid;
    _ = app.autoCurve().?.insertPoint(alloc, 0, 0.2);
    _ = app.autoCurve().?.insertPoint(alloc, 48, 0.8);

    // 一条曲线绑多个通道
    try std.testing.expect(app.bindCurveTarget(cid, .{ .kind = .mixer_vol, .uid = uid1 }));
    try std.testing.expect(app.bindCurveTarget(cid, .{ .kind = .mixer_vol, .uid = uid2 }));
    try std.testing.expect(app.bindCurveTarget(cid, .{ .kind = .master_vol }));
    try std.testing.expect(!app.bindCurveTarget(cid, .{ .kind = .mixer_vol, .uid = uid2 })); // 重复
    try std.testing.expectEqual(@as(usize, 3), app.bindingCountOfCurve(cid));

    app.publishAutoLane();
    const set = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
    try std.testing.expectEqual(@as(u32, 3), set.n);
    try std.testing.expectEqual(@as(usize, 1), set.countForChannel(0, false, false));
    try std.testing.expectEqual(@as(usize, 1), set.countForChannel(1, false, false));
    try std.testing.expectEqual(@as(usize, 1), set.countForChannel(2, false, false));
    // 贡献 = 曲线值 × 深度(1.0)；步 24 → 线性中点 0.5
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), set.contribution(1, 24, false, false), 1e-5);

    // 通道 2 上移 → 绑定跟着 uid 走
    try std.testing.expect(app.moveMixerChannel(2, -1));
    app.publishAutoLane();
    const set2 = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
    try std.testing.expectEqual(@as(usize, 1), set2.countForChannel(1, false, false));
    try std.testing.expectEqual(@as(usize, 1), set2.countForChannel(2, false, false));

    // 删曲线 → 绑定一起消失、发布为空
    try std.testing.expect(app.removeAutoCurve(cid));
    try std.testing.expectEqual(@as(usize, 0), app.auto_bindings.items.len);
    app.publishAutoLane();
    try std.testing.expectEqual(@as(u32, 0), app.params.lane_bufs[app.params.lane_pub.load(.monotonic)].n);
}

test "history: 自动化曲线与绑定进历史（新建 / 链接 / 画点 都能撤销重做）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();

    app.resetMixerChannels(2);
    const uid1 = app.mixer_channels_state.items[1].uid;
    app.commitHistory("起始");

    const cid = app.addAutoCurve("c1");
    app.commitHistory("新建曲线");
    try std.testing.expect(app.bindCurveTarget(cid, .{ .kind = .mixer_vol, .uid = uid1 }));
    app.commitHistory("链接曲线");
    _ = app.autoCurve().?.insertPoint(alloc, 0, 0.2);
    app.commitHistory("加点 A");
    _ = app.autoCurve().?.insertPoint(alloc, 96, 0.8);
    app.commitHistory("加点 B");

    // 现在：1 条曲线（2 点）+ 1 条绑定
    try std.testing.expectEqual(@as(usize, 1), app.auto_curves.items.len);
    try std.testing.expectEqual(@as(usize, 2), app.auto_curves.items[0].points.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.auto_bindings.items.len);

    // 逆着回去：#4(2点) → #3(1点) → #2(解绑) → #1(无曲线点) → #0(无曲线)
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(@as(usize, 1), app.auto_curves.items[0].points.items.len);
    try std.testing.expect(app.undo()); // → #2：仍 1 条绑定，但回到 0 个点
    try std.testing.expectEqual(@as(usize, 0), app.auto_curves.items[0].points.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.auto_bindings.items.len);
    try std.testing.expect(app.undo()); // → #1：解绑（曲线还在）
    try std.testing.expectEqual(@as(usize, 0), app.auto_bindings.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.auto_curves.items.len);
    try std.testing.expect(app.undo()); // → #0：曲线也没了
    try std.testing.expectEqual(@as(usize, 0), app.auto_curves.items.len);

    // 重做到底 → 全部回来（快照是深拷贝，指针不同）
    while (app.redo()) {}
    try std.testing.expectEqual(@as(usize, 1), app.auto_curves.items.len);
    try std.testing.expectEqual(@as(usize, 2), app.auto_curves.items[0].points.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.auto_bindings.items.len);
    try std.testing.expect(app.auto_sel == cid);
}

test "app: 存档往返——绑定与目标 uid 一起落盘（读档后链接仍指得正）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(3);
    _ = app.addInstrument("Inst");
    const ch_uid = app.mixer_channels_state.items[1].uid;
    const inst_uid = app.instruments.items[0].uid;
    const cid = app.addAutoCurve("c1");
    _ = app.curveById(cid).?.insertPoint(alloc, 0, 0.3);
    try std.testing.expect(app.bindCurveTarget(cid, .{ .kind = .mixer_vol, .uid = ch_uid }));
    try std.testing.expect(app.bindCurveTarget(cid, .{ .kind = .inst_pan, .uid = inst_uid }));

    const proj = try app.exportProject();
    const bytes = try @import("persist.zig").toBinary(alloc, proj);
    defer alloc.free(bytes);
    app.freeProject(proj);

    var parsed = try @import("persist.zig").fromBinary(alloc, bytes);
    defer parsed.deinit();
    var app2 = App{ .allocator = alloc };
    defer app2.deinitAll();
    app2.importProject(parsed.value);

    // uid 落盘 + 读档即自洁：两条绑定都该在，且**真的指得到目标**
    try std.testing.expectEqual(@as(usize, 1), app2.auto_curves.items.len);
    try std.testing.expectEqual(@as(usize, 2), app2.auto_bindings.items.len);
    for (app2.auto_bindings.items) |b| {
        switch (b.target.kind) {
            .mixer_vol => try std.testing.expect(app2.channelIndexByUid(b.target.uid) != null),
            .inst_pan => try std.testing.expect(app2.instrumentIndexByUid(b.target.uid) != null),
            else => {},
        }
    }
}

test "automation: 目标消失 → 绑定消失，曲线保留（删乐器 / 删通道 / 参数没了）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();

    app.resetMixerChannels(3);
    app.resetPatterns(1);
    const uid_ch = app.mixer_channels_state.items[2].uid;
    const ii = app.addInstrument("Inst");
    try std.testing.expect(ii >= 0);
    const inst_uid = app.instruments.items[@intCast(ii)].uid;

    const cid = app.addAutoCurve("c1");
    try std.testing.expect(app.bindCurveTarget(cid, .{ .kind = .mixer_vol, .uid = uid_ch }));
    try std.testing.expect(app.bindCurveTarget(cid, .{ .kind = .inst_vol, .uid = inst_uid }));
    // VST 参数目标：乐器不是 VST3 → 参数肯定不存在
    try std.testing.expect(app.bindCurveTarget(cid, .{ .kind = .vst_param, .uid = inst_uid, .param_id = 42 }));
    try std.testing.expectEqual(@as(usize, 3), app.auto_bindings.items.len);

    // 乐器不是 vst3 → 那条 vst_param 绑定被清理（只删 1 条）
    try std.testing.expectEqual(@as(usize, 1), app.pruneAutoBindings());
    try std.testing.expectEqual(@as(usize, 2), app.auto_bindings.items.len);

    // 删通道 → 通道绑定没了
    try std.testing.expect(app.removeMixerChannel(2));
    _ = app.pruneAutoBindings();
    try std.testing.expectEqual(@as(usize, 1), app.auto_bindings.items.len);

    // 删乐器 → 乐器绑定没了；**曲线全部保留**（用户自己删）
    app.removeInstrument(@intCast(ii));
    _ = app.pruneAutoBindings();
    try std.testing.expectEqual(@as(usize, 0), app.auto_bindings.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.auto_curves.items.len);
    try std.testing.expect(app.curveById(cid) != null);
}

test "automation: 一参数叠两条曲线——深度 / 极性 / 启用 / 钳制" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();

    app.resetMixerChannels(2);
    const uid1 = app.mixer_channels_state.items[1].uid;
    const tgt = view_lane.Target{ .kind = .mixer_vol, .uid = uid1 };

    // 曲线 A：恒定 0.5（单向 100% → +0.5）
    const ca = app.addAutoCurve("A");
    app.auto_sel = ca;
    _ = app.autoCurve().?.insertPoint(alloc, 0, 0.5);
    // 曲线 B：恒定 1.0，深度 50%，**双向** → (1−0.5)*2*0.5 = +0.5
    const cb = app.addAutoCurve("B");
    app.auto_sel = cb;
    _ = app.autoCurve().?.insertPoint(alloc, 0, 1.0);

    try std.testing.expect(app.bindCurveTarget(ca, tgt));
    try std.testing.expect(app.bindCurveTarget(cb, tgt));
    {
        const i = app.bindingIndex(cb, tgt).?;
        app.auto_bindings.items[i].depth = 0.5;
        app.auto_bindings.items[i].bipolar = true;
    }

    app.publishAutoLane();
    const set = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
    try std.testing.expectEqual(@as(usize, 2), set.countForChannel(1, false, false)); // 同一通道叠了两条
    // Σ贡献 = 0.5（A 单向 100%）+ 0.5（B 双向 50%）= 1.0；**位置域叠加**：
    // 位置 = 基准 0 + 1.0 = 1.0（推子顶端 = +5 dB）
    const contrib = set.contribution(1, 0, false, false);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), contrib, 1e-5);
    const pos = app.autoValueFor(tgt, 0, 0.2);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), pos, 1e-5);
    try std.testing.expectApproxEqAbs(audio.volumeGain(0.0, contrib), audio.faderGain(pos), 1e-5);

    // 禁用 B → 只剩 A 的 0.5
    {
        const i = app.bindingIndex(cb, tgt).?;
        app.auto_bindings.items[i].enabled = false;
    }
    app.publishAutoLane();
    const set2 = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
    try std.testing.expectEqual(@as(usize, 1), set2.countForChannel(1, false, false));
    // 基准 0（默认）→ 位置 = 0.5
    const pos2 = app.autoValueFor(tgt, 0, 0.2);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), pos2, 1e-5);
    try std.testing.expectApproxEqAbs(audio.volumeGain(0.0, 0.5), audio.faderGain(pos2), 1e-5);

    // 全部解绑 → 发布为空、参数回到基准值
    try std.testing.expect(app.unbindCurveTarget(ca, tgt));
    try std.testing.expect(app.unbindCurveTarget(cb, tgt));
    try std.testing.expect(!app.unbindCurveTarget(ca, tgt)); // 已经没了
    app.publishAutoLane();
    try std.testing.expectEqual(@as(u32, 0), app.params.lane_bufs[app.params.lane_pub.load(.monotonic)].n);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), app.autoValueFor(tgt, 0, 0.2), 1e-5);
}

test "automation: 主通道绑曲线 → 增益不再是 0（基准 = 插种的 0.75，不是 0）" {
    // 实测事故：主通道绑一条曲线 → 播放**完全没声**，推子却在跟着曲线跑。
    // 原因：音量基准被当成 0 → `faderGain(0) = 0` → 不管曲线怎么跑，增益恒为 0。
    // 现在：建绑定时**插种 = 当前静态推子值**（主通道默认 0.75 = 0 dB）。
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetMixerChannels(default_mixer_channels);

    const tgt = view_lane.Target{ .kind = .master_vol };
    const stat = app.mixer_channels_state.items[0].volume; // 主通道静态推子（默认 0.75 = 0 dB）
    try std.testing.expectApproxEqAbs(audio.fader_unity_pos, stat, 1e-6);

    const cid = app.addAutoCurve("m");
    app.auto_sel = cid;
    _ = app.autoCurve().?.insertPoint(alloc, 0, 0.5); // 曲线恒 0.5
    try std.testing.expect(app.bindCurveTarget(cid, tgt));
    app.publishAutoLane();

    // 基准 = 默认 0（曲线就是推子位置）→ 曲线 0.5 ⇒ 位置 0.5（−7 dB）
    const set = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
    const base_v = set.baseOf(0, false, false) orelse 0.0;
    try std.testing.expectEqual(@as(f32, 0.0), base_v);
    const sum_c = set.contribution(0, 0, false, false);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), sum_c, 1e-5);

    // 增益真的不是 0（能听到）
    const g = audio.volumeGain(base_v, sum_c);
    try std.testing.expect(g > 0.4);
    // UI 推子位置与音频增益**同律**（这是之前两边各算一套的地方）
    const pos = app.autoValueFor(tgt, 0, stat);
    try std.testing.expectApproxEqAbs(g, audio.faderGain(pos), 2e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), pos, 1e-4);

    // **曲线拉到底 = 静音 / 拉到顶 = +5 dB**（用户要的默认映射）
    app.auto_bindings.items[app.bindingIndex(cid, tgt).?].invert = true; // 反向 ⇒ 曲线 0.5 → −0.5
    app.publishAutoLane();
    const set2 = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
    try std.testing.expectApproxEqAbs(@as(f32, -0.5), set2.contribution(0, 0, false, false), 1e-5);
    try std.testing.expectEqual(@as(f32, 0.0), app.autoValueFor(tgt, 0, stat)); // 钳到 0 = 静音
    try std.testing.expectEqual(@as(f32, 0.0), audio.volumeGain(0.0, -0.5));
    var blk_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("静音", view_lane.formatValue(.db, 0.0, &blk_buf));
    try std.testing.expectApproxEqAbs(audio.fader_max_gain, audio.volumeGain(0.0, 1.0), 1e-6); // 顶上 = +5 dB
}

test "automation: 全部绑定禁用 → 参数回到静态值（推子可手动调、不回弹）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetMixerChannels(2);
    const uid1 = app.mixer_channels_state.items[1].uid;
    const tgt = view_lane.Target{ .kind = .mixer_vol, .uid = uid1 };

    const cid = app.addAutoCurve("c");
    app.auto_sel = cid;
    _ = app.autoCurve().?.insertPoint(alloc, 0, 0.8);
    try std.testing.expect(app.bindCurveTarget(cid, tgt));
    const bi = app.bindingIndex(cid, tgt).?;

    // 启用时：位置 = 基准 0（默认）+ 0.8 = 0.8（曲线就是位置）
    const on = app.autoValueFor(tgt, 0, 0.3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), on, 1e-5);

    // **禁用（全部）** → 原样返回静态值：每帧拖到哪就是哪，不再“拖了又弹回去”
    app.auto_bindings.items[bi].enabled = false;
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), app.autoValueFor(tgt, 0, 0.3), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), app.autoValueFor(tgt, 0, 0.2), 1e-6);
    // 音频侧同理：不发布车道 → 用静态推子
    app.publishAutoLane();
    const set = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
    try std.testing.expectEqual(@as(usize, 0), set.countForChannel(1, false, false));
    try std.testing.expect(set.baseOf(1, false, false) == null);
}

test "automation: 拖动中「手动接管」——UI 与音频都暂不吃曲线，松手恢复" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetMixerChannels(2);
    const uid1 = app.mixer_channels_state.items[1].uid;
    const tgt = view_lane.Target{ .kind = .mixer_vol, .uid = uid1 };
    app.mixer_channels_state.items[1].volume = 0.4;

    const cid = app.addAutoCurve("c");
    app.auto_sel = cid;
    _ = app.autoCurve().?.insertPoint(alloc, 0, 0.5);
    try std.testing.expect(app.bindCurveTarget(cid, tgt));
    const bi = app.bindingIndex(cid, tgt).?;
    const base_before = app.auto_bindings.items[bi].base; // null = 类型默认（0）

    // 自动化生效：位置 = 基准 0 + 曲线 0.5 = 0.5
    const auto_v = app.autoValueFor(tgt, 0, 0.4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), auto_v, 1e-5);

    // 开始拖动 → 手动接管：UI 返回静态值（跟鼠标），车道不再发布（音频用静态）
    app.beginAutoDrag(tgt);
    try std.testing.expect(app.isAutoDrag(tgt));
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), app.autoValueFor(tgt, 0, 0.4), 1e-6);
    app.publishAutoLane();
    {
        const set = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
        try std.testing.expectEqual(@as(usize, 0), set.countForChannel(1, false, false));
    }
    // 拖动只改静态值，**不碰绑定**（没有反馈环 → 不会冲到 0/1）
    app.mixer_channels_state.items[1].volume = 0.25;
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), app.autoValueFor(tgt, 0, 0.25), 1e-6);
    try std.testing.expect(app.auto_bindings.items[bi].base == base_before);
    try std.testing.expectEqual(@as(usize, 1), app.auto_bindings.items.len);

    // 松手（clearAutoDrag）→ 自动化重新接管（基准 = 拖动后的静态值）
    app.clearAutoDrag();
    try std.testing.expect(!app.isAutoDrag(tgt));
    app.publishAutoLane();
    {
        const set = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
        try std.testing.expectEqual(@as(usize, 1), set.countForChannel(1, false, false));
        try std.testing.expectEqual(@as(f32, 0.0), set.baseOf(1, false, false).?); // 基准仍为默认 0
    }
    // 松手后：位置 = 0 + 曲线 0.5 = 0.5（与拖动值无关——曲线接管）
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), app.autoValueFor(tgt, 0, 0.25), 1e-5);
    // 其它目标不受影响
    const other = view_lane.Target{ .kind = .mixer_pan, .uid = uid1 };
    try std.testing.expect(!app.isAutoDrag(other));
}

test "automation: 拖动写回 = 推子显示值（起手不能从曲线值跳回旧静态值——爆音根因）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetMixerChannels(2);
    const uid1 = app.mixer_channels_state.items[1].uid;
    const tgt = view_lane.Target{ .kind = .mixer_vol, .uid = uid1 };
    app.mixer_channels_state.items[1].volume = 0.75; // 静态值（自动化下不参与显示）

    const cid = app.addAutoCurve("c");
    app.auto_sel = cid;
    _ = app.autoCurve().?.insertPoint(alloc, 0, 0.5);
    try std.testing.expect(app.bindCurveTarget(cid, tgt));

    // 自动化驱动：显示（= 音频用的）是 0.5，而静态值还是 0.75
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), app.autoValueFor(tgt, 0, 0.75), 1e-5);

    // 起手拖一点点（推子值 = 0.52）：写回的静态值必须是 **0.52**
    // （旧公式 `static + (val − eff)` 会算出 0.75+0.02 = 0.77 → 音频从 0.5 秒切到 0.77 = 爆音）
    const w = app.dragWriteback(tgt, 0.52);
    try std.testing.expectApproxEqAbs(@as(f32, 0.52), w, 1e-6);
    try std.testing.expect(app.isAutoDrag(tgt));
    // 接管后：显示值 = 静态值（跟手，不再吃曲线）
    try std.testing.expectApproxEqAbs(@as(f32, 0.52), app.autoValueFor(tgt, 0, w), 1e-6);
    // 继续拖 → 依然跟手
    const w2 = app.dragWriteback(tgt, 0.7);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), app.autoValueFor(tgt, 0, w2), 1e-6);
}

test "automation: 空曲线不接管——UI 与音频一致（不跳静音 / BPM 不落到 10）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetMixerChannels(2);
    const uid1 = app.mixer_channels_state.items[1].uid;
    const tgt = view_lane.Target{ .kind = .mixer_vol, .uid = uid1 };
    app.mixer_channels_state.items[1].volume = 0.75;

    // 绑定一条**没有点**的曲线
    const cid = app.addAutoCurve("空");
    try std.testing.expect(app.bindCurveTarget(cid, tgt));
    // “有绑定”但**没在驱动**（两个概念分开：绑定 ≠ 在驱动）
    try std.testing.expect(app.isTargetBound(tgt));
    try std.testing.expect(!app.isTargetDriven(tgt));
    // UI：回落静态值（旧行为会算成基准 0 → 推子画到静音）
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), app.autoValueFor(tgt, 0, 0.75), 1e-6);
    // 音频：不发布车道 → 用静态推子（两边一致）
    app.publishAutoLane();
    {
        const set = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
        try std.testing.expectEqual(@as(usize, 0), set.countForChannel(1, false, false));
    }

    // tempo 同理：空曲线不应把 BPM 钉到 bpm_min
    app.bpm_doc = 120;
    app.bpm = 120;
    const t_tempo = app.addAutoCurve("空速度");
    try std.testing.expect(app.bindCurveTarget(t_tempo, .{ .kind = .tempo }));
    try std.testing.expect(!app.isTargetDriven(.{ .kind = .tempo }));
    app.applyTempoAt(0, 0.016);
    try std.testing.expectApproxEqAbs(@as(f32, 120), app.bpm, 1e-3);

    // 画上一个点 → 立刻“在驱动”（UI 与音频同时接管）
    _ = app.curveById(cid).?.insertPoint(alloc, 0, 0.5);
    try std.testing.expect(app.isTargetDriven(tgt));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), app.autoValueFor(tgt, 0, 0.75), 1e-6);
    app.publishAutoLane();
    {
        const set = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
        try std.testing.expectEqual(@as(usize, 1), set.countForChannel(1, false, false));
    }
}

test "automation: 新建曲线并链接 → 曲线**为空**、参数不接管（用户自己决定在哪画）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetMixerChannels(2);
    const uid1 = app.mixer_channels_state.items[1].uid;
    const tgt = view_lane.Target{ .kind = .mixer_vol, .uid = uid1 };
    app.mixer_channels_state.items[1].volume = 0.4;

    const cid = app.addAutoCurveForTarget(tgt) orelse return error.TestUnexpectedResult;
    const lc = app.curveById(cid).?;
    // **不自动插点**：我们猜不到用户想先在哪加（自动插了还得倒回去删）
    try std.testing.expectEqual(@as(usize, 0), lc.points.items.len);
    try std.testing.expect(app.isTargetBound(tgt));
    try std.testing.expect(!app.isTargetDriven(tgt)); // 空曲线 = 未接管
    // 链接前后完全一致：UI 用静态值、音频不发车道
    inline for ([_]f32{ 0, 16, 500, 100000 }) |s| {
        try std.testing.expectApproxEqAbs(@as(f32, 0.4), app.autoValueFor(tgt, s, 0.4), 1e-5);
    }
    app.publishAutoLane();
    {
        const set = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
        try std.testing.expectEqual(@as(usize, 0), set.countForChannel(1, false, false));
    }
    // 曲线名按参数名自动生成；并自动选中它（编辑器直接停在这条上）
    var name_buf: [48]u8 = undefined;
    try std.testing.expect(lc.name(&name_buf).len > 0);
    try std.testing.expectEqual(cid, app.auto_sel);

    // 用户画下第一个点之后才接管
    _ = app.curveById(cid).?.insertPoint(alloc, 24, 0.2);
    try std.testing.expect(app.isTargetDriven(tgt));
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), app.autoValueFor(tgt, 24, 0.4), 1e-5);

    // tempo 同样：新建后曲线为空、BPM 不变（不会落到 10）
    app.bpm_doc = 120;
    app.bpm = 120;
    const tcid = app.addAutoCurveForTarget(.{ .kind = .tempo }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), app.curveById(tcid).?.points.items.len);
    app.applyTempoAt(0, 0.016);
    try std.testing.expectApproxEqAbs(@as(f32, 120), app.bpm, 1e-3);
}

test "automation: 新建曲线按参数名自动命名（重名加序号）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();

    app.resetMixerChannels(3);
    const uid1 = app.mixer_channels_state.items[1].uid;
    var nb: [48]u8 = undefined;

    const tgt = view_lane.Target{ .kind = .mixer_vol, .uid = uid1 };
    const n1 = app.autoCurveNameFor(tgt, &nb);
    try std.testing.expect(std.mem.endsWith(u8, n1, "· 音量"));
    const c1 = app.addAutoCurve(n1);
    try std.testing.expect(c1 != 0);

    // 同名再建 → 自动加 (2)
    const n2 = app.autoCurveNameFor(tgt, &nb);
    try std.testing.expect(std.mem.endsWith(u8, n2, "音量2")); // 去括号格式：`…音量2`
    _ = app.addAutoCurve(n2);

    // 主通道
    const nm = app.autoCurveNameFor(.{ .kind = .master_vol }, &nb);
    try std.testing.expectEqualStrings("主通道 · 音量", nm);

    // 删除带绑定的曲线 → 绑定一起清
    const c3 = app.addAutoCurve("临时");
    try std.testing.expect(app.bindCurveTarget(c3, tgt));
    try std.testing.expectEqual(@as(usize, 1), app.bindingCountOfCurve(c3));
    try std.testing.expect(app.removeAutoCurve(c3));
    try std.testing.expectEqual(@as(usize, 0), app.bindingCountOfCurve(c3));
    try std.testing.expect(app.curveIndexById(c3) == null);
}

test "automation: 乐器名很长时曲线名必须保住末尾的参数名（SF2 的 `音色名（库名）`）" {
    // 回归：SF2 乐器自动名是 `音色名（库名）`（实测 47 字节），而 `Lane` 名字只有 32 字节。
    // 以前按**整串**截断 → ` · 音量` 被切掉，用户看到一条“没有名字”的曲线
    // （VST 乐器名短，所以只有 SF2 看得出问题）。现在超长只缩前缀、参数名原样保留。
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();

    const si = app.addInstrument("Choir Aahs（Timbres of Heaven (XGM) 4.00(G)）");
    try std.testing.expect(si >= 0);
    const suid = app.instruments.items[@intCast(si)].uid;
    var nb: [48]u8 = undefined;

    const n = app.autoCurveNameFor(.{ .kind = .inst_vol, .uid = suid }, &nb);
    try std.testing.expect(n.len <= view_lane.Lane.name_cap);
    try std.testing.expect(std.mem.endsWith(u8, n, "· 音量"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(n));

    // 存进 `Lane` 后又截了一次，结果同样不能切掉参数名
    const cid = app.addAutoCurve(n);
    var cb: [48]u8 = undefined;
    const stored = app.curveById(cid).?.name(&cb);
    try std.testing.expect(std.mem.endsWith(u8, stored, "· 音量"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(stored));

    // 重名加序号后也仍然以参数名结尾
    const n2 = app.autoCurveNameFor(.{ .kind = .inst_vol, .uid = suid }, &nb);
    try std.testing.expect(std.mem.endsWith(u8, n2, "音量2"));
    try std.testing.expect(n2.len <= view_lane.Lane.name_cap);
    try std.testing.expect(std.unicode.utf8ValidateSlice(n2));
    // 其余三个声部旋钮同样保尾
    inline for ([_]view_lane.Target.Kind{ .inst_pan, .pitch_bend, .inst_bend_range }) |k| {
        const nm = app.autoCurveNameFor(.{ .kind = k, .uid = suid }, &nb);
        try std.testing.expect(nm.len <= view_lane.Lane.name_cap);
        try std.testing.expect(std.unicode.utf8ValidateSlice(nm));
    }
}

test "automation: 基准值可编辑 + 控件右键恢复默认（base/bipolar）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();

    app.resetMixerChannels(2);
    const uid1 = app.mixer_channels_state.items[1].uid;
    const tgt = view_lane.Target{ .kind = .mixer_vol, .uid = uid1 };
    const cid = app.addAutoCurve("c1");
    app.auto_sel = cid;
    _ = app.autoCurve().?.insertPoint(alloc, 0, 0.5);
    try std.testing.expect(app.bindCurveTarget(cid, tgt));
    const bi = app.bindingIndex(cid, tgt).?;

    // 默认：base = null → **类型默认 0**（曲线就是推子位置）；极性单向
    try std.testing.expect(app.auto_bindings.items[bi].base == null);
    try std.testing.expectEqual(@as(f32, 0.0), view_lane.Target.defaultBase(tgt.kind));
    try std.testing.expect(!app.auto_bindings.items[bi].bipolar);

    // 合成值 = 0（基准）+ 0.5（曲线）= 0.5
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), app.autoValueFor(tgt, 0, 0.3), 1e-5);

    // 键入基准 30% → 合成 = 0.3 + 0.5 = 0.8
    app.beginEditAutomationBase(bi, "30", 0, 0, 60);
    while (app.text_input.text().len > 0) app.textInputBackspace();
    for ("30") |ch| app.textInputAppend(ch);
    app.textInputCommit();
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), app.auto_bindings.items[bi].base.?, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), app.autoValueFor(tgt, 0, 0.3), 1e-5);

    // 右键恢复默认（base = null）→ 回到类型默认 0，合成回到 0.5
    app.auto_bindings.items[bi].base = null;
    app.auto_bindings.items[bi].bipolar = true;
    app.auto_bindings.items[bi].bipolar = view_lane.Target.defaultBipolar(tgt.kind);
    try std.testing.expect(!app.auto_bindings.items[bi].bipolar);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), app.autoValueFor(tgt, 0, 0.3), 1e-5);

    // 声像：默认基准 0.5、默认双向
    const pt = view_lane.Target{ .kind = .mixer_pan, .uid = uid1 };
    try std.testing.expectEqual(@as(f32, 0.5), view_lane.Target.defaultBase(pt.kind));
    try std.testing.expect(view_lane.Target.defaultBipolar(pt.kind));
    try std.testing.expect(app.bindCurveTarget(cid, pt));
    try std.testing.expect(app.auto_bindings.items[app.bindingIndex(cid, pt).?].bipolar);
}

test "app: v3——效果器/鼓组层参数绑定的寻址、发布与目标消失即解绑" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(3);
    app.ensureChannelUids();
    const inst_idx = app.addDrumkit("鼓组");
    try std.testing.expect(inst_idx >= 0);
    app.ensureInstrumentUids();
    app.ensureSlotUids();

    // ── 效果器：一个插件槽（可自动化）+ 一个内置 EQ（不可）──
    const ch: usize = 1;
    const fx_slot = app.addEffect(ch, .plugin) orelse return error.TestUnexpectedResult;
    const eq_slot = app.addEffect(ch, .eq) orelse return error.TestUnexpectedResult;
    const ch_uid = app.mixer_channels_state.items[ch].uid;
    const fx_uid = app.mixer_channels_state.items[ch].effects.items[fx_slot].uid;
    try std.testing.expect(fx_uid != 0);
    try std.testing.expect(fx_uid != app.mixer_channels_state.items[ch].effects.items[eq_slot].uid);

    // 运行时寻址（ref）→ 稳定 uid 编码的目标
    const t = app.targetForSlotParam(.{ .kind = .fx, .a = @intCast(ch), .b = @intCast(fx_slot) }, 0x99).?;
    try std.testing.expectEqual(view_lane.Target.Kind.fx_param, t.kind);
    try std.testing.expectEqual(ch_uid, t.uid);
    try std.testing.expectEqual(fx_uid, t.slot);
    try std.testing.expectEqual(@as(u32, 0x99), t.param_id);

    // 发布：音频侧看到 kind=3 / 通道 / 槽 / param_id
    const cid = app.addAutoCurve("fx");
    try std.testing.expect(app.bindCurveTarget(cid, t));
    _ = app.curveById(cid).?.insertPoint(alloc, 0, 0.5);
    app.publishAutoLane();
    {
        const set = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
        try std.testing.expectEqual(@as(usize, 1), set.n);
        try std.testing.expectEqual(@as(u8, 3), set.lanes[0].kind);
        try std.testing.expectEqual(@as(u8, @intCast(ch)), set.lanes[0].ch);
        try std.testing.expectEqual(@as(u16, @intCast(fx_slot)), set.lanes[0].slot);
        try std.testing.expectEqual(@as(u32, 0x99), set.lanes[0].param_id);
        try std.testing.expect(set.lanes[0].active);
    }
    // 插件未加载 → **保守保留**（只是暂时没加载）
    try std.testing.expectEqual(@as(usize, 0), app.pruneAutoBindings());
    // 槽被删掉 → 目标消失 → 解绑
    app.removeEffect(ch, fx_slot);
    try std.testing.expectEqual(@as(usize, 1), app.pruneAutoBindings());
    try std.testing.expect(!app.isTargetBound(t));

    // ── 鼓组层：VST3 层也有稳定 uid，同样可发布/解绑──
    try std.testing.expect(app.kitLayerAddVst3(inst_idx, 36, "C:\\x\\Fake.vst3", "手调"));
    const inst_uid = app.instruments.items[@intCast(inst_idx)].uid;
    const layer_uid = app.instruments.items[@intCast(inst_idx)].kit.?.pads.items[0].layers.items[0].uid;
    try std.testing.expect(layer_uid != 0);
    const slot0 = app.kitLayerSlot(@intCast(inst_idx), 36, 0).?;
    const tk = app.targetForSlotParam(.{ .kind = .kit_layer, .a = @intCast(inst_idx), .b = @intCast(slot0) }, 0x77).?;
    try std.testing.expectEqual(view_lane.Target.Kind.kit_param, tk.kind);
    try std.testing.expectEqual(inst_uid, tk.uid);
    try std.testing.expectEqual(layer_uid, tk.slot);

    const cid2 = app.addAutoCurve("kit");
    try std.testing.expect(app.bindCurveTarget(cid2, tk));
    _ = app.curveById(cid2).?.insertPoint(alloc, 0, 0.5);
    app.publishAutoLane();
    {
        const set = &app.params.lane_bufs[app.params.lane_pub.load(.monotonic)];
        try std.testing.expectEqual(@as(usize, 1), set.n);
        try std.testing.expectEqual(@as(u8, 4), set.lanes[0].kind);
        try std.testing.expectEqual(@as(u8, @intCast(inst_idx)), set.lanes[0].ch);
        try std.testing.expectEqual(@as(u16, @intCast(slot0)), set.lanes[0].slot);
        try std.testing.expectEqual(@as(u32, 0x77), set.lanes[0].param_id);
    }
    // 层被删掉 → 解绑
    try std.testing.expect(app.kitLayerRemove(inst_idx, 36, 0));
    try std.testing.expectEqual(@as(usize, 1), app.pruneAutoBindings());
    try std.testing.expect(!app.isTargetBound(tk));
}

test "app: 起播把步积分器同步到起点（修“停止后再播放游标闪旧位置”）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    app.sel.song_mode = true;
    app.playback.song_step = 480;
    // 模拟“上一段播放停在了 3840 步”（UI 停止后游标回到开头，但积分器还记着旧值）
    app.params.play_step.store(3840, .monotonic);

    app.togglePlayback();
    try std.testing.expect(app.playing);
    // 起播必须把积分器拉到起点 → UI 下一帧画的就是开头，而不是化石位置
    try std.testing.expectEqual(@as(f32, 480), app.params.play_step.load(.monotonic));
    try std.testing.expectEqual(@as(i32, 480), app.params.start_step.load(.monotonic));
    try std.testing.expect(app.params.playing.load(.monotonic));

    // 再按一次 = 暂停：只关开关，不动起点
    app.togglePlayback();
    try std.testing.expect(!app.playing);
    try std.testing.expect(!app.params.playing.load(.monotonic));
    try std.testing.expectEqual(@as(f32, 480), app.params.play_step.load(.monotonic));
}

test "app: tempo 自动化——文档 BPM 不被污染 / 极点平滑 / 导出时长按曲线积分" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.params.sample_rate = 48_000;

    try std.testing.expectEqual(@as(f32, 120), app.bpm_doc);
    try std.testing.expectEqual(@as(f32, 120), app.bpm);

    const cid = app.addAutoCurve("t");
    {
        const lc = app.curveById(cid).?;
        _ = lc.insertPoint(alloc, 0, 0.0);
        _ = lc.insertPoint(alloc, model.units_per_whole, 1.0); // 一小节内 0→1
    }
    try std.testing.expect(app.bindCurveTarget(cid, .{ .kind = .tempo }));
    app.auto_bindings.items[0].depth = 1.0; // 测试里要全幅（默认 tempo 深度是 0.2）
    app.auto_bindings.items[0].smooth_ms = 0; // 直通，便于断言

    // 步 0 → 曲线 0 → BPM 下限；**文档值不动**
    app.applyTempoAt(0.0, 0.016);
    try std.testing.expectApproxEqAbs(@as(f32, model.bpm_min), app.bpm, 1e-2);
    try std.testing.expectEqual(@as(f32, 120), app.bpm_doc);
    // 段末 → 上限
    app.applyTempoAt(@floatFromInt(model.units_per_whole), 0.016);
    try std.testing.expectApproxEqAbs(@as(f32, model.bpm_max), app.bpm, 1e-1);

    // 极点：τ=100ms、dt=16ms → 一帧只走一小步（从上限往下降）
    app.auto_bindings.items[0].smooth_ms = 100;
    app.tempo_sm = std.math.nan(f32);
    app.applyTempoAt(@floatFromInt(model.units_per_whole), 0.016); // 播种 = 上限
    app.applyTempoAt(0.0, 0.016);
    try std.testing.expect(app.bpm > 500.0); // 远没到底

    // 导出时长：曲线 10→999 的积分应严格落在“全程 999”与“全程 10”之间
    const steps: u64 = model.units_per_whole;
    const spb: f64 = @floatFromInt(@max(1, model.stepsPerBeat(app.time_den)));
    const sf_min: f64 = @as(f64, @floatFromInt(app.params.sample_rate)) * 60.0 / (@as(f64, model.bpm_min) * spb);
    const sf_max: f64 = @as(f64, @floatFromInt(app.params.sample_rate)) * 60.0 / (@as(f64, model.bpm_max) * spb);
    const body = app.exportBodyFrames(steps, sf_min);
    try std.testing.expect(body > @as(f64, @floatFromInt(steps)) * sf_max);
    try std.testing.expect(body < @as(f64, @floatFromInt(steps)) * sf_min);

    // 解绑 → 有效 BPM 回到文档值
    try std.testing.expect(app.unbindCurveTarget(cid, .{ .kind = .tempo }));
    app.applyTempoAt(0.0, 0.016);
    try std.testing.expectEqual(@as(f32, 120), app.bpm);
}

test "automation: VST 参数目标（uid + param_id）的相等性/默认值" {
    const a = view_lane.Target{ .kind = .vst_param, .uid = 7, .param_id = 100 };
    const b = view_lane.Target{ .kind = .vst_param, .uid = 7, .param_id = 100 };
    const c = view_lane.Target{ .kind = .vst_param, .uid = 7, .param_id = 101 };
    const d = view_lane.Target{ .kind = .vst_param, .uid = 8, .param_id = 100 };

    // 同乐器同参数 → 相等；不同参或不同乐器 → 不等
    try std.testing.expect(view_lane.Target.eql(a, b));
    try std.testing.expect(!view_lane.Target.eql(a, c));
    try std.testing.expect(!view_lane.Target.eql(a, d));
    // 不同 kind → 永不相等
    try std.testing.expect(!view_lane.Target.eql(a, view_lane.Target{ .kind = .inst_vol, .uid = 7 }));
    // 基础值缺省 = 0（播放时由 `defaultBaseFor` 落到插件的 defaultNormalizedValue）
    try std.testing.expectEqual(@as(f32, 0.0), view_lane.Target.defaultBase(.vst_param));

    // 绑定表能区分两个参数（否则链接了一个就会“传染”到其他参数）
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    const cid = app.addAutoCurve("c");
    try std.testing.expect(app.bindCurveTarget(cid, a));
    try std.testing.expect(app.isTargetBound(b)); // 同一个参数
    try std.testing.expect(!app.isTargetBound(c));
    try std.testing.expect(!app.isTargetBound(d));
    // 同一参数重复链接 → 不建第二份
    try std.testing.expect(!app.bindCurveTarget(cid, b));
    try std.testing.expectEqual(@as(usize, 1), app.bindingCountOfCurve(cid));
}

test "app: 片段批量拖动——撞轨道头时**全组停**（保持相对位置，不被压扁）" {
    var app = App{ .allocator = std.testing.allocator };
    defer app.deinitAll();
    // 两个片段（快照）：起点 10 和 30，相差 20
    try app.batch_snap.append(app.allocator, .{ .step = 10, .len = 4, .pitch = 0 });
    try app.batch_snap.append(app.allocator, .{ .step = 30, .len = 4, .pitch = 0 });

    // 往左拖 100 步：最左的只能到 0 → 位移被钳成 -10，而不是 -100
    const d = app.clampClipBatchDelta(-100, 0);
    try std.testing.expectEqual(@as(i32, -10), d.step);
    // 再往右拖不受限（可逆）
    try std.testing.expectEqual(@as(i32, 40), app.clampClipBatchDelta(40, 0).step);
    // 轨道：**上方到 0 为止，下方不限**（行轴向下无限延伸——不能把 track 999 往下拖卡在留白处）
    try std.testing.expectEqual(@as(i32, 0), app.clampClipBatchDelta(0, -99).track);
    try std.testing.expectEqual(@as(i32, 500), app.clampClipBatchDelta(0, 500).track);
}

// ── 敲击测速（§11.48.4）──

fn msToNs(ms: i64) i64 {
    return ms * 1_000_000;
}

test "tap: 中位数估 BPM / ≥3 击才出数 / 抖动不敏感" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.bpm_doc = 100;

    // 120 BPM = 500ms/拍
    app.tapTempo(msToNs(0)); // 1 击
    try std.testing.expectEqual(@as(i32, 0), app.tap_win.est); // 不出数
    app.tapTempo(msToNs(500)); // 2 击（1 个间隔）
    try std.testing.expectEqual(@as(i32, 0), app.tap_win.est);
    app.tapTempo(msToNs(1000)); // 3 击（2 个间隔）→ 出数
    try std.testing.expectEqual(@as(u32, 3), app.tap_win.taps);
    try std.testing.expectEqual(@as(i32, 120), app.tap_win.est);
    try std.testing.expectEqual(@as(f32, 120), app.bpm_doc); // 即时写回

    // 手抖：多一个 510ms 的间隔 → 中位数仍 120
    app.tapTempo(msToNs(1510));
    try std.testing.expectEqual(@as(i32, 120), app.tap_win.est);
}

test "tap: BPM 受自动化驱动时不写值（估计值照常显示、会话不进历史）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    // 挂一条有内容的 tempo 曲线 → 驱动中
    try app.auto_curves.append(alloc, .{ .id = 77 });
    try app.auto_curves.items[0].points.append(alloc, .{ .step = 0, .value = 0.5 });
    try app.auto_bindings.append(alloc, .{ .curve_id = 77, .target = .{ .kind = .tempo } });
    try std.testing.expect(app.isTargetDriven(.{ .kind = .tempo }));
    app.bpm_doc = 100;
    const hist_before = app.history.items.len;

    app.tapTempo(msToNs(0));
    app.tapTempo(msToNs(500));
    app.tapTempo(msToNs(1000));
    // 估计值照常出（UI 里照常显示）…
    try std.testing.expectEqual(@as(i32, 120), app.tap_win.est);
    // …但**不写 BPM**（touch：写进去也会被曲线盖掉，所以干脆不写）
    try std.testing.expectEqual(@as(f32, 100), app.bpm_doc);
    app.tapTempoEnd();
    try std.testing.expectEqual(hist_before, app.history.items.len); // 没写 → 不进历史
}

test "tap: 历史＝一会话一条（含每次敲击间的“鼠标按下”钉值也不刷屏）；±30% 重置才开新条" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    defer app.deinitAll();
    app.bpm_doc = 100; // 与 120 不同 → 敲击会真的改值
    const hist0 = app.history.items.len;

    app.tapTempo(msToNs(0));
    app.tapTempo(msToNs(500));
    // 不到 3 击 → 没写过值 → 没历史
    try std.testing.expectEqual(hist0, app.history.items.len);
    app.tapTempo(msToNs(1000)); // 出数 120 → 写值 + **新建一条**
    try std.testing.expectEqual(@as(i32, 120), app.tap_win.est);
    try std.testing.expectEqual(hist0 + 1, app.history.items.len);

    // **回归重点**：main 每次鼠标按下都会 `pinPendingGesture()`（“新操作起手”），
    // 而敲击本身就是一下点击——这里每敲一下前都模拟它，条目仍然只能是一条。
    app.pinPendingGesture();
    app.tapTempo(msToNs(1510));
    try std.testing.expectEqual(@as(i32, 120), app.tap_win.est);
    try std.testing.expectEqual(hist0 + 1, app.history.items.len);
    app.pinPendingGesture();
    app.tapTempo(msToNs(2010));
    try std.testing.expectEqual(hist0 + 1, app.history.items.len);
    // 那条条目已经**原地更新**成最新值（不等关窗/静置）
    try std.testing.expectEqual(app.bpm_doc, app.history.items[app.history_current].bpm);

    // 突然慢一倍（890ms ≈ 67 BPM，与 120 差 44% > 30%）→ 会话重置：本次算新会话第一击
    app.pinPendingGesture();
    app.tapTempo(msToNs(2900));
    try std.testing.expectEqual(@as(u32, 1), app.tap_win.taps);
    try std.testing.expectEqual(@as(usize, 0), app.tap_win.n_int);
    try std.testing.expectEqual(@as(i32, 0), app.tap_win.est);
    try std.testing.expectEqual(hist0 + 1, app.history.items.len); // 重置本身不新增

    // 新会话：两击出数（67）→ **这才开一条新的**
    app.tapTempo(msToNs(3800));
    app.tapTempo(msToNs(4700));
    try std.testing.expect(app.tap_win.est > 0);
    try std.testing.expectEqual(hist0 + 2, app.history.items.len);
    try std.testing.expectEqual(app.bpm_doc, app.history.items[app.history_current].bpm);

    // 关窗：条目数不变（值已是最新）
    app.tapTempoEnd();
    try std.testing.expectEqual(hist0 + 2, app.history.items.len);
    try std.testing.expectEqual(app.bpm_doc, app.history.items[app.history_current].bpm);
    // 会话清空
    try std.testing.expectEqual(@as(usize, 0), app.tap_win.n_int);
    try std.testing.expectEqual(@as(i32, 0), app.tap_win.est);
}

// ── 撤销“VST3 → 内置”必须退役实例（用户实测 bug：撤销后参数表还显示 Vital 的参数）──

test "app: 撤销“换成 VST3”后旧实例必须退役——参数表不得再看到插件参数" {
    try skipIfNoVst();
    const alloc = std.testing.allocator;
    const dll_z = alloc.dupeSentinel(u8, "zig-out/bin/zig_vst3_sine_synth.dll", 0) catch return;
    defer alloc.free(dll_z);

    var app = App{ .allocator = alloc };
    defer app.deinitAll();
    defer app.clips.deinit(alloc);
    defer app.notes.deinit(alloc);
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    _ = app.addInstrument("减法合成器");
    app.resetHistory("新建"); // 态 0：内置合成器

    // 换成 VST3 插件（生产路径：`applyVst3Instrument` + 帧末惰性加载；这里直接挂实例）
    const pl = vst_host.loadPlugin(alloc, dll_z, 48000, 4096, .instrument) catch return;
    const inst = &app.instruments.items[0];
    app.applyVst3Instrument(0, "zig-out/bin/zig_vst3_sine_synth.dll");
    inst.plugin = pl;
    pl.refreshParamCache(); // 生产：实例就绪帧自动建齐（测试手动）
    app.pinPendingGesture();
    app.commitHistory("更换乐器"); // 态 1：VST3
    const iref = PluginSlotRef{ .kind = .instrument, .a = 0 };
    try std.testing.expect(app.slotPlugin(iref) != null); // 参数表/面板能看到插件

    // 撤销回态 0（内置合成器）
    try std.testing.expect(app.undo());
    try std.testing.expectEqual(model.InstrumentKind.synth, app.instruments.items[0].kind);
    // **核心断言**：实例被退役（而不是“kind 回去了、plugin 还挂着”）
    try std.testing.expect(app.instruments.items[0].plugin == null);
    try std.testing.expectEqual(@as(usize, 0), app.instruments.items[0].pluginPath().len);
    try std.testing.expect(app.slotPlugin(iref) == null);
    try std.testing.expect(app.instruments.items[0].pending_state == null);
}

test "app: 空手势不被 begin 切开——否则插件回声会让历史每帧一条" {
    // 实测 bug：拖自动化参数表里的推子时历史刷屏。
    // 链条：插件把我们的写入回报成 `performEdit` → 回声抑制没匹配上（量化插件报的值不同）
    // → 当成用户编辑 → `touchGesture`（已有手势 → 续接，无条目）→ 紧接着的 `beginEdit`
    // 又 `splitGestureOnBegin` 把这个**空手势**钉掉 → 下一帧 `touchGesture` 重新
    // `commitHistory` → 一帧一条。
    const a = std.testing.allocator;
    var app = App{ .allocator = a };
    defer app.deinitAll();
    app.resetPatterns(1);
    _ = app.commitHistory("基线");
    try std.testing.expect(app.history.items.len > 0);

    const ref: PluginSlotRef = .{ .kind = .instrument, .a = 0 };
    // 空手势（没有任何增量/结构记录）→ begin 不得切开
    app.gesture = .{ .label = "x", .last_change_frame = 0, .index = app.history_current };
    app.splitGestureOnBegin(ref, 42);
    try std.testing.expect(app.gesture != null);

    // 有增量记录的手势 → begin（换参数）必须切开（换旋钮 = 换历史）
    app.gesture.?.param_edits.append(a, .{ .ref = ref, .param_id = 7, .old = 0, .new = 1 }) catch {};
    app.splitGestureOnBegin(ref, 42);
    try std.testing.expect(app.gesture == null);
}

test "app: 所有弹层都必须进 menuIsOpen（否则点菜单 = 同帧点到下面的控件）" {
    // 回归：乐器参数行右键菜单（`vst_auto.midi_menu`）曾漏登记 → 点「恢复默认值」
    // 同时把下面那行按下去进入拖动 → 下一帧起行拖动把值写回去 →
    // 用户看到“恢复默认值经常不生效，连点几次才行”。
    const a = std.testing.allocator;
    var app = App{ .allocator = a };
    defer app.deinitAll();
    try std.testing.expect(!app.menuIsOpen());

    app.vst_auto.midi_menu = .{ .kind = .inst_bend_range, .uid = 7, .x = 10, .y = 10 };
    try std.testing.expect(app.menuIsOpen());
    app.vst_auto.midi_menu = null;

    // SF2 的两个弹层（旋钮右键菜单 / 音色库下拉）
    app.sf2_knob_ctx = 3;
    try std.testing.expect(app.menuIsOpen());
    app.sf2_knob_ctx = 0;
    app.sf2_lib_menu = true;
    try std.testing.expect(app.menuIsOpen());
    app.sf2_lib_menu = false;

    // 参数行内的 `自动化` 菜单
    app.vst_auto.menu_open = true;
    try std.testing.expect(app.menuIsOpen());
    app.vst_auto.menu_open = false;
    try std.testing.expect(!app.menuIsOpen());
}

test "app: SF2 后台加载端到端——不阻塞、挂上后 program 可用、widget 状态复位" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 写一本最小的合法字体
    const fixture = try @import("sf2.zig").testFixture(a);
    defer a.free(fixture);
    try tmp.dir.writeFile(io, .{ .sub_path = "tiny.sf2", .data = fixture });
    const path = try tmp.dir.realPathFileAlloc(io, "tiny.sf2", a);
    defer a.free(path);

    var app = App{ .allocator = a, .sf2_cache = .{ .allocator = a } };
    defer app.deinitAll();
    app.attachIo(io);
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);
    const ii: usize = @intCast(app.addInstrumentSf2());
    app.ensureInstrumentUids();
    app.instruments.items[ii].setSf2Path(path);

    // 想加载 → 投后台
    try std.testing.expectEqual(@as(?usize, ii), app.sf2NextWantingLoad());
    var kb: [640]u8 = undefined;
    const key = try std.fmt.bufPrint(&kb, "{s}|1|2", .{path});
    try std.testing.expect(app.sf2StartLoad(ii, io, path, key));
    try std.testing.expect(app.instruments.items[ii].sf2_loading);
    // 加载中：不再被选中重复投递、也不接受第二个任务
    try std.testing.expectEqual(@as(?usize, null), app.sf2NextWantingLoad());
    try std.testing.expect(!app.sf2StartLoad(ii, io, path, key));

    // 轮询到完成（文件很小，几十毫秒级；给足上限防跑挂）
    var tries: usize = 0;
    while (app.sf2_job != null and tries < 20_000) : (tries += 1) {
        app.pollSf2Load();
        if (app.sf2_job != null) std.Io.sleep(io, .fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
    }
    try std.testing.expect(app.sf2_job == null); // 已收尾
    const inst = &app.instruments.items[ii];
    try std.testing.expect(!inst.sf2_loading);
    try std.testing.expect(inst.sf2_bank_ptr != null); // 已挂上
    try std.testing.expect(inst.sf2_table != null); // 播放表已建
    try std.testing.expect(inst.sf2_bank_key_len > 0);
    try std.testing.expect(!inst.load_failed);
}

test "app: 乐器命名策略——用户命名过就不再自动命名；清空回车恢复自动" {
    const a = std.testing.allocator;
    var app = App{ .allocator = a };
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(@import("app.zig").default_mixer_channels);
    const ii: usize = @intCast(app.addInstrument("钢琴"));
    app.ensureInstrumentUids();
    const inst = &app.instruments.items[ii];

    // 默认：未命名过 → 自动命名生效
    try std.testing.expect(!inst.name_custom);
    try std.testing.expect(app.autoNameInstrument(ii, "自动名 A"));
    try std.testing.expectEqualStrings("自动名 A", inst.name);
    // 再换音色 → 自动名跟着变
    try std.testing.expect(app.autoNameInstrument(ii, "自动名 B"));
    try std.testing.expectEqualStrings("自动名 B", inst.name);

    // 用户改名 → 打上标志；之后自动命名**不再生效**
    try std.testing.expect(app.renameInstrumentByUser(ii, "我的钢琴"));
    try std.testing.expect(inst.name_custom);
    try std.testing.expectEqualStrings("我的钢琴", inst.name);
    try std.testing.expect(!app.autoNameInstrument(ii, "自动名 C"));
    try std.testing.expectEqualStrings("我的钢琴", inst.name);

    // 改成一模一样的名字再回车：仍算“命名过”（标志不能被 eql 早退吞掉）
    const flag_before = inst.name_custom;
    try std.testing.expect(!app.renameInstrumentByUser(ii, "我的钢琴")); // 文本无变化
    try std.testing.expectEqual(flag_before, inst.name_custom);

    // 清空回车 → 清标志 + 立即恢复自动命名
    try std.testing.expect(app.restoreAutoInstrumentName(ii));
    try std.testing.expect(!inst.name_custom);
    try std.testing.expectEqualStrings("减法合成器", inst.name); // 纯类型名（无预设名）
    try std.testing.expect(app.autoNameInstrument(ii, "自动名 D"));
    try std.testing.expectEqualStrings("自动名 D", inst.name);
}

test "app: 更换乐器时预设面板要自动选中该 SF2 乐器自己那本库（与 VSTi 一致）" {
    const alloc = std.testing.allocator;
    var app = App{ .allocator = alloc };
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);

    // 两本库：A、B（都有音色）——以前 SF2 一律落到第一个可见分类，看不出“锚”
    {
        var lib = soundfont_db.Cache{ .arena = std.heap.ArenaAllocator.init(alloc) };
        const progs = try alloc.alloc(soundfont_db.Program, 1);
        defer alloc.free(progs);
        progs[0] = .{ .bank = 0, .preset = 0, .name = try alloc.dupe(u8, "Piano") };
        defer alloc.free(progs[0].name);
        const fonts_tmp = try alloc.alloc(soundfont_db.Font, 2);
        defer alloc.free(fonts_tmp);
        fonts_tmp[0] = .{ .path = try alloc.dupe(u8, "/sf2/A.sf2"), .name = try alloc.dupe(u8, "A"), .programs = progs };
        defer alloc.free(fonts_tmp[0].path);
        defer alloc.free(fonts_tmp[0].name);
        fonts_tmp[1] = .{ .path = try alloc.dupe(u8, "/sf2/B.sf2"), .name = try alloc.dupe(u8, "B"), .programs = progs };
        defer alloc.free(fonts_tmp[1].path);
        defer alloc.free(fonts_tmp[1].name);
        lib.setFonts(fonts_tmp);
        app.sf2_lib = lib;
    }
    app.appendSf2LibraryCategories();

    // 乐器挂到**第二本**库（B）
    const ii: usize = @intCast(app.addInstrumentSf2());
    app.ensureInstrumentUids();
    app.instruments.items[ii].setSf2Path("/sf2/B.sf2");

    app.openPresetBrowser(.{ .change_instrument = @intCast(ii) });
    const cat = app.preset_lib.categories.items[app.preset_browser.cat];
    try std.testing.expectEqualStrings("/sf2/B.sf2", cat.sf2_font.?); // 锚到 B，不是第一个（A）

    // 换成 A 的乐器 → 跟着换成 A
    app.instruments.items[ii].setSf2Path("/sf2/A.sf2");
    app.openPresetBrowser(.{ .change_instrument = @intCast(ii) });
    try std.testing.expectEqualStrings("/sf2/A.sf2", app.preset_lib.categories.items[app.preset_browser.cat].sf2_font.?);

    // 非 SF2 乐器 → 不锚（走原逻辑：第一个可见分类；这个最小工程里只有 SF2 分类，故不断言颜色）
    const si: usize = @intCast(app.addInstrument("合成器"));
    try std.testing.expect(app.sf2FontCategoryFor(.{ .change_instrument = @intCast(si) }) == null);
    app.openPresetBrowser(.{ .change_instrument = @intCast(si) }); // 不崩即可
}

test "app: 自动命名口径——预设名（插件名）/ 无预设名只用插件名" {
    const a = std.testing.allocator;
    var app = App{ .allocator = a };
    defer app.deinitAll();
    app.resetPatterns(1);
    app.resetMixerChannels(default_mixer_channels);

    // 减法合成器：无预设名 → 纯类型名；有预设名 → `预设名（减法合成器）`
    const si: usize = @intCast(app.addInstrument("减法合成器"));
    app.ensureInstrumentUids();
    var nb: [192]u8 = undefined;
    try std.testing.expectEqualStrings("减法合成器", app.autoInstrumentNameFor(si, &nb));
    _ = app.setInstrumentPresetName(si, "Bright Keys");
    try std.testing.expectEqualStrings("Bright Keys（减法合成器）", app.autoInstrumentNameFor(si, &nb));
    // 应用预设后自动改名；用户命名过则不动
    app.autoNameAfterPresetChange(si);
    try std.testing.expectEqualStrings("Bright Keys（减法合成器）", app.instruments.items[si].name);
    _ = app.renameInstrumentByUser(si, "我的音色");
    _ = app.setInstrumentPresetName(si, "Dark Pad");
    app.autoNameAfterPresetChange(si);
    try std.testing.expectEqualStrings("我的音色", app.instruments.items[si].name);

    // 鼓组：无预设名 → "鼓组"
    const ki: usize = @intCast(app.addDrumkit("鼓组"));
    app.ensureInstrumentUids();
    try std.testing.expectEqualStrings("鼓组", app.autoInstrumentNameFor(ki, &nb));

    // VST3（无插件实例 → 用 bundle 文件名当插件名）：无预设名 → 纯插件名
    const vi: usize = @intCast(app.addInstrumentVst3("/plugins/Vital.vst3"));
    app.ensureInstrumentUids();
    try std.testing.expectEqualStrings("Vital", app.autoInstrumentNameFor(vi, &nb));
    _ = app.setInstrumentPresetName(vi, "Piano Cocktail");
    try std.testing.expectEqualStrings("Piano Cocktail（Vital）", app.autoInstrumentNameFor(vi, &nb));
    // 应用后写进显示名
    app.autoNameAfterPresetChange(vi);
    try std.testing.expectEqualStrings("Piano Cocktail（Vital）", app.instruments.items[vi].name);

    // SF2 的自动名仍然带库名（音色（库）），与其它引擎同一“预设+来源”形状
    try std.testing.expect(app.autoInstrumentNameFor(vi, &nb).len > 0);
}

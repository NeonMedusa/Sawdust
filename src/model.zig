//! 数据模型与纯逻辑：片段 / 音符 / 乐器 + 坐标换算、重叠检测、裁剪。
//!
//! 本模块**不依赖 UI**（只依赖 std），全部可单测。
//! 坐标约定见各结构体注释（全局 = 播放列表小节；局部 = 样式内部小节/步）。

const std = @import("std");
const synth = @import("synth.zig");
const vst_host = (if (@import("builtin").os.tag == .linux and @import("builtin").abi.isAndroid()) @import("vst_stub.zig") else @import("vst_host.zig"));
const sf2_mod = @import("sf2.zig");

/// 播放列表中的一个样式片段。
///
/// **坐标系**（重要）：
/// - 播放列表 = **全局坐标**（单位 = `units_per_whole` 步；96 = 4/4 一小节）：
///   `start`（起始步，0 起）、`len`（可见长度，步）、`offset`（左缘对应的局部步）；
/// - 片段内部 = **局部坐标**（钢琴卷帘里的步）：音符数据在局部坐标，
///   左缘折叠只是改变“显示窗口”，不动内容。
/// - 换算：局部 = 全局 − `start` + `offset`；全局 = 局部 + `start` − `offset`。
///
/// 约束（左缘拖动的语义）：
/// - `offset >= 0`：不能展开到局部第 0 步之前
///   （凭空往左 = 造出内容里不存在的音符位置，不对）；
/// - 折叠右移 `offset` 增大、`len` 减小（右端不动）；展开反之。
pub const Clip = struct {
    track: i32, // 轨道序号（0 起）
    start: i32, // 起始步（全局坐标，0 起；U=96 单位）
    len: i32, // 可见长度（步，>= 1）
    pattern: i32, // 样式序号（0 起；音频片段恒 0）
    offset: i32 = 0, // 左缘对应的局部步（0 = 从片段自身第 1 步开始）
    /// **音频片段**：引用的音频样式序号（>= 0 = 音频片段；-1 = 样式片段）——
    /// 音频片段不消费 `pattern`/`offset`（时间轴与采样内 trim 各自独立）
    audio_style: i32 = -1,
    /// 音频片段：采样内起点（帧）
    trim_start: i32 = 0,
    /// 音频片段：采样内长度（帧；<= 0 = 用到素材末尾）
    trim_len: i32 = 0,
    /// 框选/批量操作选中（**瞬态**：不存档）
    selected: bool = false,
    /// 静音（**存档**；调度阶段只跳过 on，off 照发 → 不挂音）
    muted: bool = false,
    /// **左右端点被用户拉过**（存档 v13）：
    /// - false（默认）= 长度是**派生的** → 钢琴窗里放音符时片段会自动**加长**
    ///   （向上取整到小节）；
    /// - true = 用户手动定了长度 → 不再自动加长。
    /// 只对**样式片段**有意义（音频片段的边就是裁切，恒 false）。
    edges_trimmed: bool = false,

    /// 用户**显式定了长度**（拉端点 / Ctrl+Q 量化）→ 置标志；音频片段不参与。
    /// 集中一处：这条不变式（“音频的边是裁切”）不应在每个调用点重复。
    pub fn markLenEdited(self: *Clip) void {
        self.edges_trimmed = !self.isAudio();
    }

    pub fn isAudio(self: *const Clip) bool {
        return self.audio_style >= 0;
    }
};

/// 钢琴卷帘中的音符（**局部坐标**，按样式 + 乐器归属）。
/// step：局部步（U=96 单位，0 = 样式自身第 1 步）；
/// pitch：MIDI 音高（0-127，越大越高）。
/// 片段（Clip）只是样式的“窗口”（start/len/offset 决定显示哪一段），音符本身归样式。
pub const Note = struct {
    step: i32, // 局部起始步（U=96 单位）
    len: i32, // 长度（步，>= 1）
    pitch: i32, // MIDI 音高（0-127）
    pattern: i32, // 所属样式序号
    instrument: i32 = 0, // 所属乐器（通道机架槽位，0 起）
    /// 力度（1-127；默认 100 = MIDI 惯例）——影响发声响度
    velocity: i32 = default_velocity,
    /// 声像（**0..1**；0.5 = 居中）——全项目只有这一个声像域（MIDI 仅在导入/导出时换算）
    pan: f32 = default_pan,
    /// 框选/批量操作选中（**瞬态**：不存档）
    selected: bool = false,
    /// 静音（**存档**；调度阶段跳过——“以后不再触发”，不追着掐正在响的音）
    muted: bool = false,
};

/// 默认力度（新音符；MIDI 惯例 100——柱条不顶格、有编辑余量）
pub const default_velocity: i32 = 100;
/// **BPM 范围**（全项目唯一定义：工具栏拖动 / 输入值 / 自动化归一化都引用它，
/// 不要再写字面量 20 / 999——曾乘 11 处）。
pub const bpm_min: f32 = 10.0;
pub const bpm_max: f32 = 999.0;
/// 默认声像（居中）
pub const default_pan: f32 = 0.5;
/// **弯音行程默认值**（半音）：±2 = MIDI RPN 0 的默认值（GS/GM 惯例）。
/// 上限 127 = MIDI RPN 0 的值域上限（也是 SF2 §8.4.10 默认调制器的满量程 12700 音分）。
pub const bend_range_default: f32 = 2.0;
pub const bend_range_max: f32 = 127.0;
/// SF2 音色库路径缓冲容量（`Instrument.sf2_path`）
pub const sf2_path_cap = 512;
/// MIDI 0..127 声像 → 0..1（**64 精确映射成 0.5**，否则 64/127 = 0.5039 会让界面出现
/// “R1” 这种不对称显示）。导入 CC10 与读旧存档（v5–v8 存的是 0..127）共用。
pub fn panFromMidi(v: f32) f32 {
    if (v == 64.0) return 0.5;
    return std.math.clamp(v / 127.0, 0.0, 1.0);
}

/// 0..1 声像 → MIDI 0..127（四舍五入；0.5 → 64）
pub fn panToMidi(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0.0, 1.0) * 127.0));
}

/// 乐器（通道机架中的一个槽位）。
/// `synth` 指向该乐器自己的合成器参数（堆分配、地址稳定——音频线程可安全读取）。
pub const Instrument = struct {
    /// **稳定身份**（0 = 未分配）：自动化绑定用它而不是数组下标（删乐器会搬移下标）
    uid: u32 = 0,
    name: []const u8, // 显示名（堆分配；由 App 管理生命周期）
    volume: f32 = 0.75, // 推子位置（0..1；0 dB 在 0.75，见 audio.faderGain）
    pan: f32 = 0.5, // 0-1（0.5 = 居中）
    /// **弯音行程**（半音，0..127）：`音高位置 × 行程` 才得到实际弯音量。
    /// - 内置合成器 / SF2：**我们自己的渲染行程**；
    /// - VST3：**插件自己的行程**（无标准可查）与本值无关，本值仅用于半音读数/输入换算。
    /// 宿主级（跨引擎同一语义）；可被自动化曲线驱动（车道 kind = 6）。
    bend_range: f32 = bend_range_default,
    /// **弯音位置**（0..1；0.5 = 不弯）——MIDI 标准 pitch bend 语义（±2 半音默认行程）。
    /// 作用域是**乐器**（不是插件）：换成内置合成器照样生效；VST3 经 `IMidiMapping`
    /// 解析到插件的弯音参数（见 `vst_host.Plugin.queryPitchParam`）。
    pitch: f32 = 0.5,
    muted: bool = false,
    /// 混音通道（**0 起**，对应调音台通道序号 0..n-1）
    mixer: i32 = 0,
    /// MIDI 通道（0-15；-1 = 无）：**实时 MIDI 输入的寻址通道**（外来按键/CC 按它分发到乐器；
    /// 见 `audio.zig` 的 `instrument_midi_channel`）。MIDI 导入时记住来源通道。
    /// ⚠ **导出不用它**：MIDI 导出的通道 = 该文件组内“用到的乐器”序号（0..15），
    /// 否则多个乐器同通道会撞车（旧注释说“导出优先按它”已废弃）。
    midi_channel: i32 = -1,
    /// 乐器类型（synth = 普通合成器；drumkit = 鼓组——按音高分发到各垫）
    kind: InstrumentKind = .synth,
    /// 钢琴卷帘键列模式（**每乐器独立**，随工程保存；无 UI 时不受影响）
    key_mode: KeyMode = .piano,
    /// 关联预设名（最近加载/保存的预设名；**保存预填/展示用**；空 = 无）。
    /// 注：仅是一个标签——参数始终是**内嵌副本**，不引用预设文件（见 §5.3）
    preset_name: []u8,
    /// 鼓组数据（`kind == .drumkit` 时非空；由 App 管理生命周期）
    kit: ?*DrumKit = null,
    /// 合成器参数（synth 类型用；鼓组类型的“本体”不使用但保留——
    /// 类型切换/存档兼容都靠它）
    synth: *synth.SynthParams,

    // ── VST3 乐器（kind == .vst3）──
    /// 插件路径（固定缓冲零分配；同 EffectSlot 惯例）
    plugin_path: [512]u8 = @splat(0),
    plugin_path_len: u16 = 0,
    /// 运行时插件实例（**不存档**；main 侧惰性加载/退役回收）
    plugin: ?*vst_host.Plugin = null,
    /// 加载失败标记（**运行时，不存档**）——机架标红/面板提示用。
    /// 失败后路径保留；扫描完成后由 `reboundFailedPluginSlots` 清标/改路径，再重新加载。
    load_failed: bool = false,

    // ── 名字 / 关联预设名 ──
    /// 名字是否被**用户亲手改过**（v11）。true → 换乐器/换音色/加载预设都**不许**自动改名；
    /// 重命名框清空并回车 → 清回 false 并立即重新自动命名。
    name_custom: bool = false,

    /// 待恢复的插件音色（工程加载/撤销时从存档解码；实例就绪后由 syncInstrumentPlugins 应用）
    pending_state: ?[]u8 = null,
    pending_state_ctrl: ?[]u8 = null,

    /// 最后已知类 CID（32 hex 文本；0 长 = 未知）——重绑定自愈/存档身份。
    /// 加载成功时回填；路径变化时清空（身份失效，等新加载回填）。
    plugin_cid: [32]u8 = @splat(0),
    plugin_cid_len: u8 = 0,

    // ── SF2 乐器（kind == .sf2；见 `docs/sf2.md`）──
    /// 音色库路径（固定缓冲零分配；存档按**相对路径**——与鼓组采样器层同惯例）
    sf2_path: [sf2_path_cap]u8 = @splat(0),
    sf2_path_len: u16 = 0,
    /// 选中的 program（bank 128 = 打击乐 bank）
    sf2_bank: u16 = 0,
    sf2_program: u16 = 0,
    /// 字体**元数据指纹**（运行时 + 存档；0 = 未知）——移动/改名/换机器后的自愈身份。
    /// 算法见 `soundfont_db.metaSigPrograms`：只哈希 program 列表（与顺序无关），不读采样体。
    sf2_sig: u64 = 0,
    /// **运行时**：已解析的音色库（引用计数由 `App.sf2_cache` 管；不存档）与发布的播放表
    sf2_bank_ptr: ?*sf2_mod.Bank = null,
    sf2_bank_key: [192]u8 = @splat(0),
    sf2_bank_key_len: u16 = 0,
    sf2_table: ?*sf2_mod.Table = null,
    /// **后台加载中**（运行时，不存档）：`syncSf2Instruments` 每帧据此跳过该乐器，
    /// 避免同一本库被重复投递（一本 GM 字库几百 MB）
    sf2_loading: bool = false,
    /// 面板音色列表的滚动位置（运行时）
    sf2_list_scroll: i32 = 0,
    /// 下次开面板时把列表滚到选中行（换库/换 preset 后可能不在可视区）
    sf2_scroll_sel: bool = false,

    pub fn sf2Path(self: *const Instrument) []const u8 {
        return self.sf2_path[0..self.sf2_path_len];
    }
    pub fn setSf2Path(self: *Instrument, path: []const u8) void {
        const n = @min(path.len, self.sf2_path.len);
        const same = self.sf2_path_len == n and std.mem.eql(u8, self.sf2_path[0..n], path[0..n]);
        @memcpy(self.sf2_path[0..n], path[0..n]);
        self.sf2_path_len = @intCast(n);
        if (!same) {
            self.load_failed = false; // 新路径允许立即尝试
        }
    }
    pub fn sf2BankKey(self: *const Instrument) []const u8 {
        return self.sf2_bank_key[0..self.sf2_bank_key_len];
    }
    pub fn setSf2BankKey(self: *Instrument, key: []const u8) void {
        const n = @min(key.len, self.sf2_bank_key.len);
        @memcpy(self.sf2_bank_key[0..n], key[0..n]);
        self.sf2_bank_key_len = @intCast(n);
    }

    pub fn pluginCid(self: *const Instrument) []const u8 {
        return self.plugin_cid[0..self.plugin_cid_len];
    }
    pub fn setPluginCid(self: *Instrument, text: []const u8) void {
        const n = @min(text.len, self.plugin_cid.len);
        @memcpy(self.plugin_cid[0..n], text[0..n]);
        self.plugin_cid_len = @intCast(n);
    }

    /// 释放待恢复状态（槽被移除/切换类型前必须调用）
    pub fn clearPendingState(self: *Instrument, allocator: std.mem.Allocator) void {
        if (self.pending_state) |b| allocator.free(b);
        if (self.pending_state_ctrl) |b| allocator.free(b);
        self.pending_state = null;
        self.pending_state_ctrl = null;
    }

    pub fn pluginPath(self: *const Instrument) []const u8 {
        return self.plugin_path[0..self.plugin_path_len];
    }
    pub fn setPluginPath(self: *Instrument, path: []const u8) void {
        const n = @min(path.len, self.plugin_path.len);
        const same = self.plugin_path_len == n and std.mem.eql(u8, self.plugin_path[0..n], path[0..n]);
        @memcpy(self.plugin_path[0..n], path[0..n]);
        self.plugin_path_len = @intCast(n);
        // 路径真变化 → 重置加载失败态（新文件允许立即尝试；同路径保留节流）
        if (!same) {
            self.load_failed = false;
            self.plugin_cid_len = 0; // 身份失效：加载成功后回填
        }
    }
};

/// 钢琴卷帘键列模式：琴键（音名）/ 鼓组（GM 鼓名、垫名）
/// （定义在 model：跟随 `Instrument` 存活——每乐器独立、随工程保存）
pub const KeyMode = enum(u8) { piano = 0, drum = 1 };

/// 乐器类型
pub const InstrumentKind = enum(u8) { synth = 0, drumkit = 1, vst3 = 2, sf2 = 4 };

/// 鼓组层的乐器类型（层 = 乐器槽）：减法合成器 / VST3 乐器；
/// 采样器/FM 将来实装。**不含鼓组**——禁止自嵌套（`docs/drumkit.md` §7）。
/// 数值与 `InstrumentKind` 对齐（1 = 鼓组，被禁，不设成员）。
pub const LayerKind = enum(u8) {
    subtractive = 0,
    vst3 = 2,
    /// 采样器层（一次性、原速；变速靠 `speed` 旋钮）
    sampler = 3,

    pub fn displayName(self: LayerKind) []const u8 {
        return switch (self) {
            .subtractive => "减法合成器",
            .vst3 => "VST3 乐器",
            .sampler => "采样器",
        };
    }
};

/// 鼓组层：一份内嵌合成器参数（源自某预设或手调）+ 层内增益。
/// **内嵌副本**（非按名引用）：鼓组自包含——工程不依赖 data 目录、
/// 预设删改不悬空（见 `docs/drumkit.md` §5.3）。
pub const DrumLayer = struct {
    /// **稳定 uid**（v3：鼓组层参数自动化按它引用层；0 = 未分配）
    uid: u32 = 0,
    /// 乐器类型（层 = 乐器槽；减法 / VST3——鼓组被禁）
    kind: LayerKind = .subtractive,
    /// 合成器参数（堆分配、地址稳定——音频线程读；VST3 层不读，字段统一仍分配）
    params: *synth.SynthParams,
    /// 层内增益（多层叠加的配比；0-1）
    gain: f32 = 1.0,
    /// 来源预设名（展示用；`分类/名字` 格式；空 = 手调/空层）
    source_preset: []u8,

    // ── VST3 层（kind == .vst3；字段/惯例同 `Instrument` 的插件段）──
    /// 插件路径（固定缓冲零分配；同 Instrument/EffectSlot 惯例）
    plugin_path: [512]u8 = @splat(0),
    plugin_path_len: u16 = 0,
    /// 运行时插件实例（**不存档**；main 侧 `syncKitLayerPlugins` 惰性加载/退役回收）
    plugin: ?*vst_host.Plugin = null,
    /// 加载失败标记（运行时，不存档；扫描后重定位——文件恢复→自动加载）
    load_failed: bool = false,
    /// 待恢复的插件音色（存档/撤销解码；实例就绪后应用一次）
    pending_state: ?[]u8 = null,
    pending_state_ctrl: ?[]u8 = null,
    /// 最后已知类 CID（32 hex 文本；0 长 = 未知）——重绑定自愈/存档身份
    plugin_cid: [32]u8 = @splat(0),
    plugin_cid_len: u8 = 0,

    // ── 采样器层（kind == .sampler）──
    /// 采样源文件路径（固定缓冲；**绝对路径**；存档另存一份相对做兜底）
    asset_path: [512]u8 = @splat(0),
    asset_path_len: u16 = 0,
    /// 运行时资产下标（`App.audio_assets`；-1 = 未加载/失败）
    asset_idx: i32 = -1,
    /// 文件内容指纹（xxh3-64；0 = 未知/旧档）——媒体重定位靠它
    fp: u64 = 0,
    /// 文件字节数（0 = 未知；扫描时先按它筛候选）
    file_bytes: u64 = 0,
    /// 文件时长（**原生**毫秒；0 = 未知/旧档）——媒体重定位的「时长」条件
    dur_ms: u32 = 0,
    /// **正在异步导入**（瞬态，不存档）：这层要先以“导入中”出现，
    /// 完成后由 `App.finalizeImport` 挂上 `asset_idx`（不再在 UI 线程同步解码）。
    importing: bool = false,
    /// 采样内起点（帧）
    trim_start: i32 = 0,
    /// 采样内长度（帧；<= 0 = 到素材末尾）
    trim_len: i32 = 0,
    /// 播放速度（1 = 原速；v1 = 变速变调；0.5..2.0 旋钮范围）
    speed: f32 = 1.0,

    pub fn assetPath(self: *const DrumLayer) []const u8 {
        return self.asset_path[0..self.asset_path_len];
    }
    pub fn setAssetPath(self: *DrumLayer, path: []const u8) void {
        const n = @min(path.len, self.asset_path.len);
        const same = self.asset_path_len == n and std.mem.eql(u8, self.asset_path[0..n], path[0..n]);
        @memcpy(self.asset_path[0..n], path[0..n]);
        self.asset_path_len = @intCast(n);
        if (!same) self.load_failed = false;
    }

    pub fn pluginCid(self: *const DrumLayer) []const u8 {
        return self.plugin_cid[0..self.plugin_cid_len];
    }
    pub fn setPluginCid(self: *DrumLayer, text: []const u8) void {
        const n = @min(text.len, self.plugin_cid.len);
        @memcpy(self.plugin_cid[0..n], text[0..n]);
        self.plugin_cid_len = @intCast(n);
    }

    /// 释放待恢复状态（层被移除/切换类型前必须调用）
    pub fn clearPendingState(self: *DrumLayer, allocator: std.mem.Allocator) void {
        if (self.pending_state) |b| allocator.free(b);
        if (self.pending_state_ctrl) |b| allocator.free(b);
        self.pending_state = null;
        self.pending_state_ctrl = null;
    }

    pub fn pluginPath(self: *const DrumLayer) []const u8 {
        return self.plugin_path[0..self.plugin_path_len];
    }
    pub fn setPluginPath(self: *DrumLayer, path: []const u8) void {
        const n = @min(path.len, self.plugin_path.len);
        const same = self.plugin_path_len == n and std.mem.eql(u8, self.plugin_path[0..n], path[0..n]);
        @memcpy(self.plugin_path[0..n], path[0..n]);
        self.plugin_path_len = @intCast(n);
        // 路径真变化 → 重置加载失败态（新文件允许立即尝试；同路径保留节流）
        if (!same) {
            self.load_failed = false;
            self.plugin_cid_len = 0; // 身份失效：加载成功后回填
        }
    }
};

/// 鼓垫：一个音高 → 一或多个层
pub const DrumPad = struct {
    /// MIDI 音高（0-127）
    pitch: u8,
    /// 自定义名（空 = 用 GM 标准名/音名）
    name: []u8,
    /// 层列表（空 = 已建垫但无音源）
    layers: std.ArrayListUnmanaged(DrumLayer) = .empty,
};

/// 一套鼓（按音高升序存放 pads）
pub const DrumKit = struct {
    pads: std.ArrayListUnmanaged(DrumPad) = .empty,

    /// 按音高找垫（未建垫返回 null）
    pub fn find(self: *const DrumKit, pitch: u8) ?*DrumPad {
        for (self.pads.items) |*pad| {
            if (pad.pitch == pitch) return pad;
        }
        return null;
    }

    /// 全组总层数（音频槽位占用数；上限 `audio.kit_max_layers`）
    pub fn totalLayers(self: *const DrumKit) usize {
        var n: usize = 0;
        for (self.pads.items) |pad| n += pad.layers.items.len;
        return n;
    }

    /// 指定类型的层数（全组）：减法层要额外占一个**合成池**（`audio.kit_max_synth_layers`，
    /// 比槽位贵得多）——添层时按它判容量。
    pub fn countKind(self: *const DrumKit, kind: LayerKind) usize {
        var n: usize = 0;
        for (self.pads.items) |pad| {
            for (pad.layers.items) |ly| {
                if (ly.kind == kind) n += 1;
            }
        }
        return n;
    }

    /// 该音高是否**已映射**（有垫且**至少有一层**——会发声）。
    /// 空垫（无层）不算：键列 2px 强调条 / 编辑器 ● 都用这个语义
    /// （用户反馈：清空层后不该还亮着蓝点）。
    pub fn isMapped(self: *const DrumKit, pitch: u8) bool {
        const pad = self.find(pitch) orelse return false;
        return pad.layers.items.len > 0;
    }
};

/// 路由到混音通道 `ch`（**0 起**——与调音台标尺名、`Instrument.mixer`
/// 同一基准）的乐器名摘要：单个 = 该名；多个 = `首个 +N`；无 = 空串。
/// `buf` 供多乐器情形写入（≥ 64 字节足够）。
///
/// 提取为公用函数的动机：调音台右区抬头与效果器窗口标题都要这份摘要——
/// 两处曾经各写一份，效果器那份误用 `mixer == ch + 1`（把 0 起当 1 起），
/// 显示成**下一个通道**的乐器（实测 bug：通道 Bass 的 EQ 标题显示 CH2·Key）。
///
/// 注：**不能增量拼接**（`bufPrint(buf, "{s}+", .{inst_names})`）——第二次时
/// `inst_names` 已指向同一缓冲 → 源与目标别名 → 运行时 panic（实测：两个乐器
/// 都路由到同通道时，打开效果器面板必崩）。
pub fn routedInstrumentNames(insts: []const Instrument, ch: usize, buf: []u8) []const u8 {
    var first: ?[]const u8 = null;
    var total: usize = 0;
    for (insts) |inst| {
        if (inst.mixer != @as(i32, @intCast(ch))) continue;
        if (total == 0) first = inst.name;
        total += 1;
    }
    const f = first orelse return "";
    if (total == 1) return f;
    return std.fmt.bufPrint(buf, "{s} +{d}", .{ f, total - 1 }) catch f;
}

/// **每全音符的份数**（分辨率 `U`）：数据层的时间单位。
/// `3840 = 2⁸ × 3 × 5`（= **960 PPQN**，主流 DAW 的常见上限档）。
/// 可精确表示的分母 = 3840 的约数：二进制细分到 1/3840、三连音全系、
/// **五连音**（3840/5 = 768）；7 / 11 连音为亚毫秒近似（主流 DAW 同样做不到整数 tick）。
/// `Note.step`、`Clip.start/len/offset` 均以它为单位；120 BPM 下 1 步 ≈ 0.52 ms。
///
/// 迁移（U=96 → 3840）的完整清单与验收见 `docs/units-3840.md`；
/// 旧存档在小节/步域字段上 ×40（`persist` 读入时按版本换算）。
pub const units_per_whole: i32 = 3840;

/// 旧单位（U=96）与新单位的比值 = 存档迁移的乘数
pub const unit_migration_scale: i32 = units_per_whole / 96; // = 40

/// 默认每小节步数（4/4 → 3840 步；实际用 `App.steps_per_bar`）
pub const steps_per_bar: i32 = units_per_whole;

/// 样式数量上限（样式列表动态增长，但不超过此值）。
/// 播放列表预览（音域统计数组）等固定缓冲按此设限。
/// 注：无类型常量（comptime_int）——既可作数组长度，也可参与 i32 运算。
/// 样式上限——**≈无上限**（十亿；索引是 i32，值域 ~21 亿，留裕量）。
/// 名单/音符/片段全部动态、成本完全按真实用量；预览统计按实际数量复用缓冲，
/// 本值不参与任何预分配（纯粹防呆护栏）。
pub const max_patterns = 1_000_000_000;

/// 轨道（= 播放列表的行，纯编排行）的规模由内容推导（最短 128 行；上限受
/// 滚动防溢出帽与 i32 字段值域约束）——处理见 docs/pitfalls.md“坐标界与防护措施”。
/// 行轴**最短行程**（= 初始跨度与回收下限；横向“保底 4 小节 + 3 留白”的纵向版）。
/// 实际跨度 = max(本值, 内容下缘 + 1 + `track_headroom`)，随内容自动生长/收回。
pub const min_track_span = 128;

/// 轨道轴末端的留白行数（与横向“3 小节留白”对称——永远留出可放置的下一行）
pub const track_headroom = 3;

/// 新工程的默认样式数（“样式 1”…“样式 N”）。
pub const default_pattern_count = 6;

/// 拍号 → 每小节步数（`units_per_whole` 单位）。
/// `steps = num × (U / den)`；当 `den` 不整除 `U` 时会截断（UI 只允许 2 的幂分母，故不会发生）。
pub fn stepsPerBarFor(numerator: i32, denominator: i32) i32 {
    const num = std.math.clamp(numerator, 1, 32);
    const den = std.math.clamp(denominator, 1, units_per_whole);
    return @max(1, num * @divTrunc(units_per_whole, den));
}

/// 每拍步数（用于画拍线）：`U / den`
pub fn stepsPerBeat(denominator: i32) i32 {
    return @max(1, @divTrunc(units_per_whole, std.math.clamp(denominator, 1, units_per_whole)));
}

test "stepsPerBarFor / stepsPerBeat：常用拍号（以 `units_per_whole` 为基准）" {
    const U = units_per_whole;
    // 4/4 = U 步；每拍 U/4
    try std.testing.expectEqual(U, stepsPerBarFor(4, 4));
    try std.testing.expectEqual(@divTrunc(U, 4), stepsPerBeat(4));
    // 3/4 = 3×U/4
    try std.testing.expectEqual(@divTrunc(3 * U, 4), stepsPerBarFor(3, 4));
    try std.testing.expectEqual(@divTrunc(U, 4), stepsPerBeat(4));
    // 6/8 = 6 × U/8（= 3/4 的小节长度，正确的等价关系）
    try std.testing.expectEqual(@divTrunc(6 * U, 8), stepsPerBarFor(6, 8));
    try std.testing.expectEqual(@divTrunc(U, 8), stepsPerBeat(8));
    // 2/4 = U/2；每拍 U/4
    try std.testing.expectEqual(@divTrunc(U, 2), stepsPerBarFor(2, 4));
    // 4/2 = 2U；每拍 U/2
    try std.testing.expectEqual(2 * U, stepsPerBarFor(4, 2));
    try std.testing.expectEqual(@divTrunc(U, 2), stepsPerBeat(2));
    // 6/8 与 3/4 长度相等（拍号等价关系不随 U 变）
    try std.testing.expectEqual(stepsPerBarFor(6, 8), stepsPerBarFor(3, 4));
}

/// 找该样式**最靠左**的片段（无则为 null）。
/// 用于 SONG 模式下把“钢琴卷帘游标”换算为全局位置。
pub fn leftmostClipFor(clips: []const Clip, pattern: i32) ?Clip {
    var best: ?Clip = null;
    for (clips) |c| {
        if (c.pattern != pattern) continue;
        if (best == null or c.start < best.?.start) best = c;
    }
    return best;
}

/// 离参考位置（全局小数步）最近的该样式片段（PAT/SONG 锚选择用）：
/// 窗口含参考位置者优先；否则取“窗口边缘到参考位置”距离最小者；
/// 等距 → 更左者（稳定、可预测）；无片段 → null。
pub fn nearestClipFor(clips: []const Clip, pattern: i32, ref_song: f32) ?Clip {
    var best: ?Clip = null;
    var best_dist: f32 = std.math.floatMax(f32);
    for (clips) |c| {
        if (c.pattern != pattern) continue;
        const ws: f32 = @floatFromInt(c.start);
        const we: f32 = @floatFromInt(c.start + c.len);
        const dist: f32 = if (ref_song < ws) ws - ref_song else if (ref_song >= we) ref_song - we else 0;
        // 更近者胜；等距取更左（含“两窗口都含参考位置”的重叠情形）
        if (best == null or dist < best_dist or (dist == best_dist and c.start < best.?.start)) {
            best = c;
            best_dist = dist;
        }
    }
    return best;
}

test "nearestClipFor: 含参考位置优先；否则最近；等距最左" {
    var clips = [_]Clip{
        .{ .track = 0, .start = 0, .len = 96, .pattern = 0 },
        .{ .track = 0, .start = 384, .len = 96, .pattern = 0 },
        .{ .track = 0, .start = 480, .len = 96, .pattern = 1 },
    };
    // 含参考位置（434 ∈ [384,480)）→ 该片段
    try std.testing.expectEqual(@as(i32, 384), nearestClipFor(&clips, 0, 434).?.start);
    // 窗外 → 边缘距离最近（ref 300：到 [0,96) 距离 204；到 [384,480) 距离 84 → 384）
    try std.testing.expectEqual(@as(i32, 384), nearestClipFor(&clips, 0, 300).?.start);
    // 等距（ref 240：两窗口边缘距离都 144）→ 更左
    try std.testing.expectEqual(@as(i32, 0), nearestClipFor(&clips, 0, 240).?.start);
    // 无该样式片段 → null
    try std.testing.expect(nearestClipFor(&clips, 9, 0) == null);
}

/// 全局步 → 片段内的**局部**步（不在片段可见范围内 → null）。
/// 注：片段与音符现已同为 **U=96 步**坐标，无需再乘每小节步数。
pub fn clipSongToLocal(c: Clip, song_step: i32) ?i32 {
    if (song_step < c.start or song_step >= c.start + c.len) return null;
    return song_step - c.start + c.offset;
}

/// 局部步 → 全局步（不在片段可见范围内 → null）
pub fn clipLocalToSong(c: Clip, local_step: i32) ?i32 {
    const lo = c.offset;
    const hi = lo + c.len;
    if (local_step < lo or local_step >= hi) return null;
    return c.start + (local_step - lo);
}

/// 局部步 → 全局步（**带鉗制**：超出片段窗口 → 鉗到窗口边缘）。
/// 用于“在局部视图（钢琴卷帘标尺）上设置全局区域（SONG 循环）”
pub fn clipLocalToSongClamped(c: Clip, local_step: i32) i32 {
    if (local_step < c.offset) return c.start;
    if (local_step >= c.offset + c.len) return c.start + c.len;
    return c.start + (local_step - c.offset);
}

/// 全局步 → 局部步（**带鉗制**）。用于“在局部视图上显示全局区域”
pub fn clipSongToLocalClamped(c: Clip, song_step: i32) i32 {
    if (song_step < c.start) return c.offset;
    if (song_step >= c.start + c.len) return c.offset + c.len;
    return c.offset + (song_step - c.start);
}

test "游标换算：最左片段 / 全局↔局部 / 折叠截断" {
    const B: i32 = units_per_whole; // 一小节（4/4）= 96 步
    const clips = [_]Clip{
        .{ .track = 0, .start = 6 * B, .len = 4 * B, .pattern = 0 },
        .{ .track = 1, .start = 2 * B, .len = 4 * B, .pattern = 0 }, // 更靠左
        .{ .track = 2, .start = B, .len = 2 * B, .pattern = 1 },
    };
    const c = leftmostClipFor(&clips, 0).?;
    try std.testing.expectEqual(2 * B, c.start);
    try std.testing.expect(leftmostClipFor(&clips, 9) == null);

    // 片段从第 3 小节（步 2B）开始：全局 2B → 局部 0
    const c0 = Clip{ .track = 0, .start = 2 * B, .len = 4 * B, .pattern = 0 };
    try std.testing.expectEqual(@as(i32, 0), clipSongToLocal(c0, 2 * B).?);
    try std.testing.expectEqual(B, clipSongToLocal(c0, 3 * B).?);
    try std.testing.expect(clipSongToLocal(c0, 2 * B - 1) == null); // 片段左界外
    try std.testing.expect(clipSongToLocal(c0, 6 * B) == null); // 片段右界外
    try std.testing.expectEqual(2 * B, clipLocalToSong(c0, 0).?);
    try std.testing.expect(clipLocalToSong(c0, 4 * B) == null);

    // 折叠：offset = B（折叠 1 小节）、len = 3B → 可见局部 [B, 4B)
    const fold = Clip{ .track = 0, .start = 4 * B, .len = 3 * B, .pattern = 0, .offset = B };
    try std.testing.expect(clipLocalToSong(fold, B - 1) == null); // 被折叠部分不可设置
    try std.testing.expectEqual(4 * B, clipLocalToSong(fold, B).?);
    try std.testing.expectEqual(4 * B + 2 * B - 1, clipLocalToSong(fold, 3 * B - 1).?);
    try std.testing.expect(clipLocalToSong(fold, 4 * B) == null); // 超出可见末小节
    try std.testing.expectEqual(B, clipSongToLocal(fold, 4 * B).?);

    // 鉗制版（循环区域跨出片段窗口的换算）：局部→全局、全局→局部都鉗到边缘
    try std.testing.expectEqual(4 * B, clipLocalToSongClamped(fold, B - 1)); // 左溢出 → 片段起点
    try std.testing.expectEqual(4 * B + 3 * B, clipLocalToSongClamped(fold, 9 * B)); // 右溢出 → 片段终点
    try std.testing.expectEqual(4 * B + B, clipLocalToSongClamped(fold, 2 * B)); // 窗口内：正常换算
    try std.testing.expectEqual(B, clipSongToLocalClamped(fold, 4 * B - 1)); // 左溢出 → offset
    try std.testing.expectEqual(4 * B, clipSongToLocalClamped(fold, 9 * B)); // 右溢出 → offset+len
    try std.testing.expectEqual(2 * B, clipSongToLocalClamped(fold, 5 * B)); // 窗口内：正常换算
    // 往返一致（窗口内）：局部 → 全局 → 局部 = 原值
    var lp: i32 = B;
    while (lp < 4 * B) : (lp += B) {
        try std.testing.expectEqual(lp, clipSongToLocalClamped(fold, clipLocalToSongClamped(fold, lp)));
    }
}

/// **量化/吸附网格**：分母（1/1 … 1/3840）→ 步数（`U` 单位）。
///
/// 分**四个族**，同族内是干净的 ×2 阶梯（见 `snap_groups`；菜单按族分列显示）：
///   · 二等分 `2^a`：1/1、1/2、1/4、1/8…（最常用）
///   · 三连音 `3·2^a`：1/3、1/6、1/12…（半拍三等分后继续二等分）
///   · 五连音 `5·2^a`：1/5、1/10、1/20…（五等分后继续二等分）
///   · 其他：复合 `15·2^a`（1/960）与逐 tick（1/3840）
///
/// 三族的分母形态互不相同（`2^a` / `3·2^a` / `5·2^a` **永不相等**）→ 档位不会重复。
/// 每族都取到 `U = 3840 = 2⁸·3·5` 能**整除**的最细一档：
/// 1/256（15 步）、1/768（5 步）、1/1280（3 步）；再细一档就是 7.5 / 2.5 / 1.5 步。
pub const snap_denoms = [_]i32{
    // 二等分（下标 0-8；下标 4 = 1/16 是两个 `snap` 默认值）
    1,   2,    4,  8,  16, 32,  64,  128, 256,
    // 三连音
    3,   6,    12, 24, 48, 96,  192, 384, 768,
    // 五连音
    5,   10,   20, 40, 80, 160, 320, 640, 1280,
    // 其他（不是“另一种连音”，而是两家叠起来 / 逐 tick）
    960, 3840,
};

/// 网格族的菜单分组：`start/len` 必须**无缝隙地铺满** `snap_denoms`（有测试钉住）。
pub const SnapGroup = struct {
    title: []const u8,
    start: usize,
    len: usize,
};

pub const snap_groups = [_]SnapGroup{
    .{ .title = "二等分", .start = 0, .len = 9 },
    .{ .title = "三连音", .start = 9, .len = 9 },
    .{ .title = "五连音", .start = 18, .len = 9 },
    .{ .title = "其他", .start = 27, .len = 2 },
};

/// 档位下标 → 步数（每格多少步）
pub fn snapSteps(idx: i32) i32 {
    if (idx < 0 or idx >= snap_denoms.len) return 1;
    const d = snap_denoms[@intCast(idx)];
    return @max(1, @divTrunc(units_per_whole, d)); // U/d：1/3840 → 1 步、1/1 → U 步
}

/// 分母 → 档位下标（找不到返回 -1）。
/// **代码/测试里不要写死档位下标**：族重排或加档就会静默变义（实测踩过）。
pub fn snapIndex(denom: i32) i32 {
    for (snap_denoms, 0..) |d, i| {
        if (d == denom) return @intCast(i);
    }
    return -1;
}

/// 把步对齐到网格（向下取整）；`steps` = 网格步数
pub fn snapFloor(step: i32, steps: i32) i32 {
    if (steps <= 1) return step;
    return @divFloor(step, steps) * steps;
}

/// 把步对齐到网格（就近取整）
pub fn snapRound(step: i32, steps: i32) i32 {
    if (steps <= 1) return step;
    return @divFloor(step + @divTrunc(steps, 2), steps) * steps;
}

/// 一次**绝对量化**的结果。
pub const QuantizedSpan = struct {
    start: i32,
    len: i32,
};

/// 内部实现的两种“右端基准”。
const EndBase = enum {
    /// 右端看**原**右端（音符）
    original,
    /// 右端看**左端上网格之后**的右端（片段：先整块搬、再量右端）
    after_move,
};

fn quantizeSpanWith(start: i32, len: i32, grid: i32, end: EndBase) QuantizedSpan {
    const g: i32 = @max(1, grid);
    const s0: i32 = @max(0, start);
    const s: i32 = snapRound(s0, g); // ① 左端上网格
    const base: i32 = if (end == .original) s0 else s;
    const e: i32 = snapRound(base + @max(1, len), g); // ② 右端上网格
    return .{ .start = s, .len = @max(g, e - s) }; // 两端不能重合 → 至少一格
}

/// **绝对量化：音符**（Ctrl+Q）。两端**各自就近**到网格线：
/// ```
/// s = snapRound(step, g)
/// e = snapRound(step + len, g)     // 看**原**右端 → 每端移动量都 ≤ 半格
/// len = max(g, e - s)
/// ```
/// 为何音符用“原右端”：这样**每一端相对原位置都只拿半格去换**（用户实测手感更好）；
/// 若改成看“搬完后的右端”，短音符的尾端可能被拉回到原位置**之前**一整格（显得失真）。
pub fn quantizeNoteSpan(step: i32, len: i32, grid: i32) QuantizedSpan {
    return quantizeSpanWith(step, len, grid, .original);
}

/// **绝对量化：片段**（Ctrl+Q）。两步（用户拍定）：
///   ① **整块移动**片段 → 左端上网格（调用方**不动** `offset`/`trim_start`，
///      所以“左端 ↔ 内部内容”的映射不变，内容跟着片段一起走）；
///   ② 再把**右端**上网格——看的是**①之后**的右端（`s + len`），不是原右端。
/// 例：`g=240, start=100, len=300` → `[0, 240)`（看原右端会得 480）。
/// 唯一硬边界是时间轴 0（0 是任何网格的网格点 → 对齐不会被破坏）。
pub fn quantizeClipSpan(start: i32, len: i32, grid: i32) QuantizedSpan {
    return quantizeSpanWith(start, len, grid, .after_move);
}

// 注：旧的 `model.gridSteps`（“位移 → 网格倍数”参考实现）已**删除**——
// 它在生产路径上无人调用（编辑路径一律走 `GridRebase`），留着只会被误用。
// 它的四舍五入语义（过半格即换一格、负数对称）由下面这条测试继续钉住。

/// **拖动网格重锚**：拖动过程中吸附网格变了（按住/松开 Alt）时，保证**结果不跳**。
/// 语义：`生效位移 = base + snapRound(raw - anchor, g)`；
/// 网格一变，就把“当前已生效的位移”折进 `base`、把锚点挪到当前 `raw`。
///
/// **为什么需要**：拖动每帧都从“按下点”重新量化。若拖动中 Alt 松开、网格从 1 变回 24，
/// 之前攒下的半格位移会被重新四舍五入 → 位置/长度瞬间回退（实测 bug：
/// “微调了半天，一松 Alt 就弹回去”）。重锚后位移是连续累积的，切换网格只影响**之后的**步长。
pub const GridRebase = struct {
    /// 已生效的位移（跨网格切换累积；0 = 从未细调过）
    base: i32 = 0,
    /// 上次重锚时的 `raw`
    anchor: i32 = 0,
    /// 上次使用的网格
    last_g: i32 = 1,
    /// 钳住时的**饱和点**（raw 空间）：值首次被下限/上限钳住时的鼠标位移。
    /// 保留它 = 保留超额行程（橡皮筋）——反向拖时先把多拖的那段走回来，
    /// 回到饱和点那一刻端点精确贴着鼠标；同时把量化锚点钉在这里，
    /// 所以切网格不会导致格子错位（±2 问题）。
    sat_raw: ?i32 = null,

    /// 拖动开始时调用（`raw = 0` 对应当前按下点）
    pub fn reset(self: *GridRebase, g: i32) void {
        self.* = .{ .base = 0, .anchor = 0, .last_g = @max(1, g) };
    }

    /// 每帧取当前应生效的位移；`raw` = 鼠标相对按下点的原始步数（可为负）
    ///
    /// **两侧基准不同**（这是消除“反复切 Alt 漂移”的关键）：
    /// - 切到**细调**（`g == 1`，按 Alt）：回到**按下点**对齐 → 值 = `按下时值 + 鼠标累计位移`，
    ///   1 步/单位跟手。若沿用“保当前值 + 锚点挪到此刻”，切换时那段**未兑现的子格位移**
    ///   会在细调下被重算一遍 → 每切一次净赚半格，反复切就能把音符拖得越来越远（实测 bug）。
    /// - 切到**粗调**（松 Alt）：保当前值不变（不丢细调成果），锚点挪到此刻，之后按新网格整格走。
    ///   （必须“相对”，否则松 Alt 会把值 snap 回网格 = 微调半天一回退。）
    pub fn applied(self: *GridRebase, raw: i32, g: i32) i32 {
        const gg = @max(1, g);
        if (gg != self.last_g) {
            if (gg == 1) {
                self.base = 0; // 细调：绝对基准（按下点）
                self.anchor = 0;
            } else {
                self.base += snapRound(raw - self.anchor, self.last_g); // 粗调：相对基准（此刻）
                self.anchor = raw;
            }
            self.last_g = gg;
            self.sat_raw = null; // 换网格：饱和点作废（钳住时重新记）
        }
        return self.base + snapRound(raw - self.anchor, gg);
    }

    /// **把“本帧期望位移 `want`”与“钳制后实际采用 `got`”反馈给重锚器**：
    /// - 未钳住：清掉饱和记录（恢复正常跟手）；
    /// - 钳住：把量化锚点钉在**饱和点**（首次被钳住的鼠标位置），
    ///   但**不做饱和截断** —— 反向拖时会先把超额行程走完再跟手。
    ///
    /// 为什么两者都要：只保留超额行程 → 松 Alt 后格子错位（长度落在 `-14+6k`，
    /// 永远到不了 7，用户看到“1/16 ± 2”）；只丢超额行程 → 鼠标与端点永久错位
    /// （用户看到“鼠标在左、端点立刻跑到右”）。
    pub fn settle(self: *GridRebase, raw: i32, g: i32, want: i32, got: i32) void {
        if (want == got) {
            self.sat_raw = null; // 未钳住：清掉
            return;
        }
        const sat = self.sat_raw orelse (raw - (want - got));
        self.sat_raw = sat;
        self.base = got;
        self.anchor = sat;
        self.last_g = @max(1, g);
    }
};
/// 拉伸下限（最小格点）：`原长 − k×格`（k >= 0）中仍 >= 1 的最小值。
/// 例：1/8 音符（12 步）+ 1/4 格（24 步）→ 12（拖不短）；1/2 音符 → 24。
/// 语义：只剩不足一格时**不能再减**（没有整格可减）。
pub fn trimMinGridLen(orig_len: i32, grid: i32) i32 {
    const g = @max(1, grid);
    const l = @max(1, orig_len);
    return l - @divFloor(l - 1, g) * g;
}

test "GridRebase：切换网格（按住/松开 Alt）不跳" {
    var rb = GridRebase{};
    rb.reset(1); // 按下时 Alt 按住 → 1 步网格
    // 细调 +5 步
    try std.testing.expectEqual(@as(i32, 5), rb.applied(5, 1));
    // 松开 Alt（网格 24）：位置**保持 5**（旧行为会回退到 0）
    try std.testing.expectEqual(@as(i32, 5), rb.applied(5, 24));
    // 之后的步长才是粗的：鼠标再走 24 步 → +24
    try std.testing.expectEqual(@as(i32, 29), rb.applied(29, 24));
    // 再次按住 Alt：仍不跳，继续以 1 步递增
    try std.testing.expectEqual(@as(i32, 29), rb.applied(29, 1));
    try std.testing.expectEqual(@as(i32, 30), rb.applied(30, 1));

    // 没按过 Alt 时：与旧行为完全一致（纯量化，不产生偏移）
    rb.reset(24);
    try std.testing.expectEqual(@as(i32, 24), rb.applied(13, 24));
    try std.testing.expectEqual(@as(i32, 0), rb.applied(0, 24));
}

test "GridRebase：反复切 Alt 不能“白赚”子格位移（漂移回归）" {
    // 网格 6 步（1/16）；按下点 raw = 0
    var rb = GridRebase{};
    rb.reset(6);
    // 微微左移 3 步：粗调量化后 = 0（音符不动）
    try std.testing.expectEqual(@as(i32, 0), rb.applied(-3, 6));
    // **按 Alt**：细调立刻反映已走过的距离（跟手）
    try std.testing.expectEqual(@as(i32, -3), rb.applied(-3, 1));
    // 右移回按下点：1:1 跟随
    try std.testing.expectEqual(@as(i32, 0), rb.applied(0, 1));
    // **松 Alt**：保住当前值（= 0），之后按整格走
    try std.testing.expectEqual(@as(i32, 0), rb.applied(0, 6));

    // 十轮循环：旧实现每轮净赚 3（→ +30），现在必须仍为 0
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        _ = rb.applied(-3, 6);
        try std.testing.expectEqual(@as(i32, -3), rb.applied(-3, 1));
        _ = rb.applied(0, 1);
        try std.testing.expectEqual(@as(i32, 0), rb.applied(0, 6));
    }
}

test "GridRebase.settle：橡皮筋（保留超额行程）+ 格子不错位" {
    // 场景：1/16（6 步）音符，Alt 缩到 1/96（1 步）后继续左拖到 raw = -20。
    // want = -20（未钳），got = -5（长度 1）→ settle 把锚点钉在饱和点 raw = -5
    var rb = GridRebase{};
    rb.reset(1);
    try std.testing.expectEqual(@as(i32, -20), rb.applied(-20, 1));
    rb.settle(-20, 1, -20, -5);
    // 继续左拖：位移随 raw 继续变大（超额行程保留，由调用方 clamp 显示）
    try std.testing.expectEqual(@as(i32, -25), rb.applied(-25, 1));
    // 反向拖回饱和点：位移正好回到 -5（端点跟手的位置）
    try std.testing.expectEqual(@as(i32, -5), rb.applied(-5, 1));
    // 松 Alt（g=6）且鼠标仍在超额区：调用方仍 clamp 到 -5（不跳）；视图会再 settle
    rb.settle(-20, 6, -20, -5);
    // 回到饱和点 → -5；再往右一格（6 步）→ +1 → 长度 6+1 = 7 ✓
    try std.testing.expectEqual(@as(i32, 1), rb.applied(1, 6));
}

test "trimFloorLen：Alt 缩出的 1/96 松 Alt 后能回去" {
    const g = 6; // 1/16 网格 = 6 步
    // 按住 Alt：6 步音符可自由缩到 1 步
    try std.testing.expectEqual(@as(i32, 1), trimFloorLen(6, g, true));
    try std.testing.expectEqual(@as(i32, 1), trimFloorLen(1, g, true));
    // 松 Alt 后拉宽一格 → 7 步；此时下限仍是 1（不是按下时的 6）
    try std.testing.expectEqual(@as(i32, 1), trimFloorLen(7, g, false));
    try std.testing.expectEqual(@as(i32, 1), trimFloorLen(13, g, false));
    // 旧语义不变：12 步（2 格）→ 下限 6；6 步（1 格）→ 不能再缩
    try std.testing.expectEqual(@as(i32, 6), trimFloorLen(12, g, false));
    try std.testing.expectEqual(@as(i32, 6), trimFloorLen(6, g, false));
}

test "snapSteps / snapFloor / snapRound（以 `units_per_whole` 为基准）" {
    const U = units_per_whole;
    // 按**分母**查下标 → 步长（不写死下标：族重排/加档不会弄红测试）
    const idxOf = snapIndex;
    try std.testing.expectEqual(U, snapSteps(idxOf(1))); // 1/1
    try std.testing.expectEqual(@divTrunc(U, 4), snapSteps(idxOf(4))); // 1/4
    try std.testing.expectEqual(@divTrunc(U, 8), snapSteps(idxOf(8))); // 1/8
    try std.testing.expectEqual(@divTrunc(U, 3), snapSteps(idxOf(3))); // 1/3（三连音）
    try std.testing.expectEqual(@divTrunc(U, 12), snapSteps(idxOf(12))); // 1/12
    try std.testing.expectEqual(@divTrunc(U, 96), snapSteps(idxOf(96))); // 1/96
    try std.testing.expectEqual(@divTrunc(U, 64), snapSteps(idxOf(64))); // 1/64（U=3840 才能整除）
    try std.testing.expectEqual(@divTrunc(U, 128), snapSteps(idxOf(128))); // 1/128
    try std.testing.expectEqual(@divTrunc(U, 384), snapSteps(idxOf(384))); // 1/384
    try std.testing.expectEqual(@as(i32, 1), snapSteps(idxOf(3840))); // 1/3840 = 1 步
    try std.testing.expectEqual(@divTrunc(U, 5), snapSteps(idxOf(5))); // 1/5（五连音，精确）
    // 越界/负数：当作 1 步（不 panic）
    try std.testing.expectEqual(@as(i32, 1), snapSteps(-1));
    try std.testing.expectEqual(@as(i32, 1), snapSteps(999));
    // 默认档位（`app.piano.snap` / 量化 `snap` = 4）必须是 1/16
    try std.testing.expectEqual(@as(i32, 16), snap_denoms[4]);

    // 对齐：1/4 网格（U/4 步）
    const g = @divTrunc(U, 4);
    try std.testing.expectEqual(@as(i32, 0), snapFloor(5, g));
    try std.testing.expectEqual(g, snapFloor(g + 6, g));
    try std.testing.expectEqual(g, snapRound(g + 6, g));
    try std.testing.expectEqual(2 * g, snapRound(g + g / 2, g));
    // 网格 = 1 步时不改动
    try std.testing.expectEqual(@as(i32, 37), snapFloor(37, 1));
    try std.testing.expectEqual(@as(i32, 37), snapRound(37, 1));
}

test "网格族：三族 ×2 阶梯 + 「其他」，无缺档/无重复/全整除 U" {
    const U = units_per_whole;
    // 1) 分组必须**无缝隙铺满**整个数组（菜单按下标分列，错位会点错档）
    var next: usize = 0;
    for (snap_groups) |gr| {
        try std.testing.expectEqual(next, gr.start);
        next += gr.len;
    }
    try std.testing.expectEqual(snap_denoms.len, next);

    // 2) 三个主族：首项 1/2/3/5，之后逐项 ×2；末项是 U 能整除的**最细**一档
    const bases = [_]i32{ 1, 3, 5 };
    for (bases, 0..) |base, gi| {
        const gr = snap_groups[gi];
        try std.testing.expectEqual(base, snap_denoms[gr.start]);
        for (0..gr.len) |k| {
            try std.testing.expectEqual(base * (@as(i32, 1) << @intCast(k)), snap_denoms[gr.start + k]);
        }
        const last = snap_denoms[gr.start + gr.len - 1];
        try std.testing.expectEqual(@as(i32, 0), @mod(U, last)); // 本档整除
        try std.testing.expect(@mod(U, last * 2) != 0); // 再细一档就不整除了（到顶了）
    }

    // 3) 全表：每档都整除 U，且**无重复**（三家分母形态 2^a / 3·2^a / 5·2^a 永不相等）
    for (snap_denoms, 0..) |d, i| {
        try std.testing.expect(d > 0);
        try std.testing.expectEqual(@as(i32, 0), @mod(U, d));
        for (snap_denoms[i + 1 ..]) |d2| try std.testing.expect(d != d2);
    }
}

test "quantizeNoteSpan / quantizeClipSpan：两端上网格（音符看原右端、片段看搬完之后）" {
    const g: i32 = 240; // 1/16
    // **两条规则的差别就在这一步**（同一个输入）：start=100、len=300（原右端 400）
    {
        // 音符：右端看**原**右端 400 → 480；每端移动量 ≤ 半格
        const q = quantizeNoteSpan(100, 300, g);
        try std.testing.expectEqual(@as(i32, 0), q.start);
        try std.testing.expectEqual(@as(i32, 480), q.len);
    }
    {
        // 片段：先整块搬到 0，再看搬完后的右端 300 → 240
        const q = quantizeClipSpan(100, 300, g);
        try std.testing.expectEqual(@as(i32, 0), q.start);
        try std.testing.expectEqual(@as(i32, 240), q.len);
    }
    // 两端都已上网格时 → 两条规则给出同一结果（保留原长度）
    {
        const a = quantizeNoteSpan(480, 720, g);
        const b = quantizeClipSpan(480, 720, g);
        try std.testing.expectEqual(@as(i32, 480), a.start);
        try std.testing.expectEqual(@as(i32, 720), a.len);
        try std.testing.expectEqual(a.start, b.start);
        try std.testing.expectEqual(a.len, b.len);
    }
    // 极短对象（1 步）落在粗网格上：两端会重合成 0 长 → 拉到**一格**（两条规则同）
    {
        inline for (.{ quantizeNoteSpan, quantizeClipSpan }) |f| {
            const q = f(100, 1, g);
            try std.testing.expectEqual(@as(i32, 0), q.start);
            try std.testing.expectEqual(g, q.len);
        }
    }
    // 时间轴 0：向左就近不越界（两条规则同）
    {
        inline for (.{ quantizeNoteSpan, quantizeClipSpan }) |f| {
            const q = f(37, 500, g);
            try std.testing.expectEqual(@as(i32, 0), q.start);
            try std.testing.expect(q.len >= g);
            try std.testing.expectEqual(@as(i32, 0), @mod(q.start + q.len, g));
        }
    }
    // 不变里（两条规则都验）：两端在网格上 + 长度 ≥ 一格 + 起点非负 + **幂等**
    const grids = [_]i32{ 15, 30, 45, 60, 240, 960, 3840 };
    inline for (.{ quantizeNoteSpan, quantizeClipSpan }) |f| {
        for (grids) |gg| {
            var s: i32 = 0;
            while (s < 4 * 3840) : (s += 337) {
                var l: i32 = 1;
                while (l < 3 * 3840) : (l = l * 3 + 7) {
                    const q = f(s, l, gg);
                    try std.testing.expectEqual(@as(i32, 0), @mod(q.start, gg));
                    try std.testing.expectEqual(@as(i32, 0), @mod(q.start + q.len, gg));
                    try std.testing.expect(q.len >= gg);
                    try std.testing.expect(q.start >= 0);
                    const q2 = f(q.start, q.len, gg);
                    try std.testing.expectEqual(q.start, q2.start);
                    try std.testing.expectEqual(q.len, q2.len);
                }
            }
        }
    }
}

test "trimMinGridLen / trimFloorLen：拉伸下限" {
    // “位移 → 网格倍数”的四舍五入语义（过半格即换一格、负数对称）仍在此钉住；
    // 生产代码不再直接用这个换算（一律走 `GridRebase`，见模型顶部注释）。
    const gridSteps = struct {
        fn f(delta: i32, grid: i32) i32 {
            const g = @max(1, grid);
            if (g <= 1) return delta;
            const half = @divTrunc(g, 2);
            return if (delta >= 0) @divTrunc(delta + half, g) else -@divTrunc(-delta + half, g);
        }
    }.f;
    try std.testing.expectEqual(@as(i32, 0), gridSteps(11, 24)); // 不足半格：不变
    try std.testing.expectEqual(@as(i32, 1), gridSteps(12, 24)); // 半格：进一格
    try std.testing.expectEqual(@as(i32, 1), gridSteps(35, 24));
    try std.testing.expectEqual(@as(i32, 0), gridSteps(-11, 24));
    try std.testing.expectEqual(@as(i32, -1), gridSteps(-12, 24));
    try std.testing.expectEqual(@as(i32, -1), gridSteps(-35, 24));
    try std.testing.expectEqual(@as(i32, 25), gridSteps(25, 1));

    // **实测手感**：1/8 音符（12 步）+ 1/4 网格（24 步）→ 只剩不足一格 → 下限 12
    try std.testing.expectEqual(@as(i32, 12), trimMinGridLen(12, 24));
    // 1/2 音符（48 步）+ 1/4 网格：最低减到 1/4（24）
    try std.testing.expectEqual(@as(i32, 24), trimMinGridLen(48, 24));
    // 自由精度（网格 = 1 步）：下限 1
    try std.testing.expectEqual(@as(i32, 1), trimMinGridLen(12, 1));
}

/// **单条拉伸的长度下限**（判据跟 Alt 走，锚在**当前长度**）：
/// - `fine`（按住 Alt）：1 步（自由精度）；
/// - 否则：从**当前长度**再剥一整格后的值（`trimMinGridLen`）——
///   所以 Alt 缩出来的短长度在松 Alt 后能原路回去，且“凑不满一格就停止缩短”。
pub fn trimFloorLen(cur_len: i32, grid: i32, fine: bool) i32 {
    if (fine) return 1;
    return trimMinGridLen(cur_len, grid);
}

/// 值域映射（minimap 的纵向压缩）：把 `[min_v, max_v]` 归一化到 `[0, 1]`。
/// 适用于任何有纵向语义的序号：**音高**（钢琴卷帘/机架 minimap）、**轨道**（播放列表 minimap）。
/// - **保底范围** `min_range`：值域过窄（或只有一个值）时扩到该宽度，
///   否则 minimap 会看起来像“通高块”；
/// - 以值域**中点**为中心扩展（内容居中，视觉最自然）。
pub const RangeMap = struct {
    span: i32,
    lo: i32,

    /// 值 → 归一化位置（自动钳制到 [0,1]）
    pub fn yOf(self: RangeMap, v: i32) f32 {
        const t = @as(f32, @floatFromInt(v - self.lo)) / @as(f32, @floatFromInt(@max(1, self.span)));
        return std.math.clamp(t, 0, 1);
    }
};

/// 计算值域映射（见 `RangeMap` 注释）
pub fn rangeMap(min_v: i32, max_v: i32, min_range: i32) RangeMap {
    const span = @max(@max(1, min_range), max_v - min_v);
    const mid = @divTrunc(min_v + max_v, 2);
    return .{ .span = span, .lo = mid - @divTrunc(span, 2) };
}

test "rangeMap: 保底范围 + 中点扩展 + 映射" {
    // 只有一个值 → 扩到保底范围，居中（y = 0.5）
    {
        const r = rangeMap(60, 60, 12);
        try std.testing.expectEqual(@as(i32, 12), r.span);
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), r.yOf(60), 0.001);
    }
    // 宽值域 → 用实际范围（低 0、高 1）
    {
        const r = rangeMap(48, 72, 12);
        try std.testing.expectEqual(@as(i32, 24), r.span);
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), r.yOf(48), 0.001);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), r.yOf(72), 0.001);
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), r.yOf(60), 0.001);
    }
    // 窄值域（差异小于保底）→ 居中分布、不贴边
    {
        const r = rangeMap(60, 63, 12);
        try std.testing.expectEqual(@as(i32, 12), r.span);
        const y0 = r.yOf(60);
        const y1 = r.yOf(63);
        try std.testing.expect(y0 > 0.3 and y0 < 0.5);
        try std.testing.expect(y1 > 0.5 and y1 < 0.7);
    }
    // 超界值 → 钳制（不溢出）
    {
        const r = rangeMap(48, 60, 12);
        try std.testing.expectEqual(@as(f32, 1.0), r.yOf(200));
        try std.testing.expectEqual(@as(f32, 0.0), r.yOf(-100));
    }
}

/// 片段命中模式：中部（拖动）/ 左缘（折叠展开）/ 右缘（改长度）
pub const ClipHitMode = enum { body, left, right };

/// 音符命中模式：中部（移动）/ 左缘（改起点+长度，右端不动）/ 右缘（改长度）
pub const NoteHitMode = enum { body, left, right };

/// MIDI 音高 → 频率（Hz）；A4 = 440Hz（转发 synth 的实现，避免两处实现）
pub const pitchHz = @import("synth.zig").pitchHz;

/// 音名（MIDI 音高 → 如 "C4"）。用于钢琴键标签。
pub fn pitchName(buf: []u8, pitch: i32) []const u8 {
    const names = [_][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };
    const pc = @mod(pitch, 12);
    const octave = @divFloor(pitch, 12) - 1; // MIDI 60 = C4
    return std.fmt.bufPrint(buf, "{s}{d}", .{ names[@intCast(pc)], octave }) catch "";
}

/// 鼓组模式键列标签（`docs/drumkit.md` §6）：
/// 1) 该音高**已映射**（当前鼓组有垫）且垫有自定义名 → 垫名；
/// 2) 35-81 → GM 标准名（已映射但无自定义名也走这里）；
/// 3) 其余 → 音名（**仅 C 行**，与琴键视图同一规则）；
/// 返回空 = 该行不画标签。`kit` = 当前乐器的鼓组（非鼓组乐器传 null）。
pub fn drumKeyLabel(buf: []u8, kit: ?*const DrumKit, pitch: i32) []const u8 {
    if (kit) |k| {
        if (pitch >= 0 and pitch <= 127) {
            if (k.find(@intCast(pitch))) |pad| {
                if (pad.name.len > 0) return pad.name;
            }
        }
    }
    const gm = gmDrumName(pitch);
    if (gm.len > 0) return gm;
    const nm = pitchName(buf, pitch);
    if (nm.len > 0 and nm[0] == 'C') return nm;
    return "";
}

/// 是否为黑键（C#/D#/F#/G#/A#）
pub fn isBlackKey(pitch: i32) bool {
    const pc = @mod(pitch, 12);
    return pc == 1 or pc == 3 or pc == 6 or pc == 8 or pc == 10;
}

/// GM 鼓表（35-81）标准名（MIDI 真源 = 编号；名字用于键列/编辑器显示）。
/// 超出范围 → ""。
pub fn gmDrumName(pitch: i32) []const u8 {
    if (pitch < 35 or pitch > 81) return "";
    const names = [_][]const u8{
        "Acoustic Bass Drum", // 35
        "Bass Drum 1", // 36
        "Side Stick", // 37
        "Acoustic Snare", // 38
        "Hand Clap", // 39
        "Electric Snare", // 40
        "Low Floor Tom", // 41
        "Closed Hi-Hat", // 42
        "High Floor Tom", // 43
        "Pedal Hi-Hat", // 44
        "Low Tom", // 45
        "Open Hi-Hat", // 46
        "Low-Mid Tom", // 47
        "Hi-Mid Tom", // 48
        "Crash Cymbal 1", // 49
        "High Tom", // 50
        "Ride Cymbal 1", // 51
        "Chinese Cymbal", // 52
        "Ride Bell", // 53
        "Tambourine", // 54
        "Splash Cymbal", // 55
        "Cowbell", // 56
        "Crash Cymbal 2", // 57
        "Vibraslap", // 58
        "Ride Cymbal 2", // 59
        "Hi Bongo", // 60
        "Low Bongo", // 61
        "Mute Hi Conga", // 62
        "Open Hi Conga", // 63
        "Low Conga", // 64
        "High Timbale", // 65
        "Low Timbale", // 66
        "High Agogo", // 67
        "Low Agogo", // 68
        "Cabasa", // 69
        "Maracas", // 70
        "Short Whistle", // 71
        "Long Whistle", // 72
        "Short Guiro", // 73
        "Long Guiro", // 74
        "Claves", // 75
        "Hi Wood Block", // 76
        "Low Wood Block", // 77
        "Mute Cuica", // 78
        "Open Cuica", // 79
        "Mute Triangle", // 80
        "Open Triangle", // 81
    };
    return names[@intCast(pitch - 35)];
}

/// GM 鼓表短记（紧凑场景备用；键列用标准名 + 中略——见 `docs/drumkit.md` §2）
pub fn gmDrumShortName(pitch: i32) []const u8 {
    if (pitch < 35 or pitch > 81) return "";
    const names = [_][]const u8{
        "Kick",   "Kick2",   "Stick",  "Snare",  "Clap",   "Snare2",  "Tom1",   "CHH",    "Tom2",   "PHH",
        "Tom3",   "OHH",     "Tom4",   "Tom5",   "Crash1", "Tom6",    "Ride1",  "China",  "Bell",   "Tamb",
        "Splash", "Cowbell", "Crash2", "Vibra",  "Ride2",  "BongoH",  "BongoL", "CongaH", "CongaM", "CongaL",
        "TimbH",  "TimbL",   "AgogoH", "AgogoL", "Cabasa", "Maracas", "WhistS", "WhistL", "GuiroS", "GuiroL",
        "Claves", "WoodH",   "WoodL",  "CuicaM", "CuicaO", "TriM",    "TriO",
    };
    return names[@intCast(pitch - 35)];
}

/// 片段是否与其它片段重叠（排除 exclude 下标；exclude == len 表示不排除任何）。
/// 坐标单位：步（U=96）——区间为 `[start, start+len)`。
/// 命中叠放音符：同（样式、乐器、音高）、含 `step` 的候选中取**最顶层**——
/// 层级规则（与片段同规则，用户拍板）：左端点（start）越靠右越上层；
/// 相同 → 数组序（越后越上层）。
pub fn topmostNoteAt(notes: []const Note, pattern: i32, instrument: i32, pitch: i32, step: i32) ?usize {
    var best: ?usize = null;
    for (notes, 0..) |n, i| {
        if (n.pattern != pattern or n.instrument != instrument or n.pitch != pitch) continue;
        if (step < n.step or step >= n.step + n.len) continue;
        if (best) |b| {
            const bn = notes[b];
            if (n.step > bn.step or (n.step == bn.step and i > b)) best = i;
        } else best = i;
    }
    return best;
}

/// 命中叠放片段：同轨道、含 `step` 的候选中取**最顶层**——
/// 层级规则（用户拍板）：左端点越靠右越上层；左端相同 → 数组序（越后越上层）。
pub fn topmostClipAt(clips: []const Clip, track: i32, step: i32) ?usize {
    var best: ?usize = null;
    for (clips, 0..) |c, ci| {
        if (c.track != track) continue;
        if (step < c.start or step >= c.start + c.len) continue;
        if (best) |b| {
            const bc = clips[b];
            if (c.start > bc.start or (c.start == bc.start and ci > b)) best = ci;
        } else best = ci;
    }
    return best;
}

pub fn clipOverlaps(clips: []const Clip, exclude: usize, track: i32, start: i32, len: i32) bool {
    for (clips, 0..) |o, oi| {
        if (oi == exclude or o.track != track) continue;
        if (start < o.start + o.len and o.start < start + len) return true;
    }
    return false;
}

/// 左缘裁剪/展开：`new_start` 为鼠标所在步（**全局坐标**）。
/// 折叠 = offset 增大、len 减小（右端不动）；展开反之。
/// 约束：offset >= 0（局部坐标不能为负——不能展开到自身第 1 步之前）、
/// `len >= min_len`（通常 = 吸附格——不能折得比一格还短）。
/// 无效返回 null（调用方保持原样）。
pub fn clipTrimLeft(c: Clip, new_start: i32, min_len: i32) ?Clip {
    const min_l = @max(1, min_len);
    const delta = new_start - c.start;
    const new_offset = c.offset + delta;
    const new_len = c.len - delta;
    if (new_offset < 0 or new_len < min_l) return null;
    var r = c;
    r.start = new_start;
    r.offset = new_offset;
    r.len = new_len;
    return r;
}

/// 音符是否与同样式、同乐器、同音高的其它音符重叠（排除 exclude 下标）
///
/// **注意**：数据层允许重叠（与 MIDI 一致）；本函数仅用于需要“找重叠”的场景
/// （如擦除、诊断），**放置/拖动不再拦截**。
pub fn noteOverlaps(notes: []const Note, exclude: usize, pattern: i32, instrument: i32, step: i32, len: i32, pitch: i32) bool {
    for (notes, 0..) |o, oi| {
        if (oi == exclude or o.pattern != pattern or o.instrument != instrument or o.pitch != pitch) continue;
        if (step < o.step + o.len and o.step < step + len) return true;
    }
    return false;
}

/// 拖音符左缘：改起点+长度（右端固定）。
/// `new_step` 为目标起点（局部坐标，已由调用方按增量式拉伸算好）；
/// `min_len` 为最短长度（通常 = `trimMinGridLen`——原长减去整数格后仍 >= 1 的值）。
/// 约束：`0 <= new_step <= right - min_len`、长度不可能变长（右端固定）。
/// 无效返回 null（调用方保持原样）。
pub fn noteTrimLeft(n: Note, new_step: i32, right: i32, min_len: i32) ?Note {
    const min_l = @max(1, min_len);
    const s = std.math.clamp(new_step, 0, @max(0, right - min_l));
    if (s == n.step) return null;
    var r = n;
    r.step = s;
    r.len = right - s;
    return r;
}

// ── 测试 ──

test "pitchHz: A4 = 440、八度翻倍" {
    try std.testing.expectApproxEqAbs(@as(f32, 440.0), pitchHz(69), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 880.0), pitchHz(81), 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 220.0), pitchHz(57), 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 261.63), pitchHz(60), 0.01); // C4
}

test "pitchName / isBlackKey" {
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("C4", pitchName(&buf, 60));
    try std.testing.expectEqualStrings("C#4", pitchName(&buf, 61));
    try std.testing.expectEqualStrings("A4", pitchName(&buf, 69));
    try std.testing.expectEqualStrings("C-1", pitchName(&buf, 0));
    try std.testing.expect(!isBlackKey(60)); // C
    try std.testing.expect(isBlackKey(61)); // C#
    try std.testing.expect(!isBlackKey(62)); // D
    try std.testing.expect(isBlackKey(66)); // F#
}

test "topmostClipAt: 叠放命中——左端越右越上、同左端取数组序最大" {
    const B: i32 = units_per_whole;
    const clips = [_]Clip{
        .{ .track = 0, .start = 0, .len = 2 * B, .pattern = 0 }, // 0
        .{ .track = 0, .start = B, .len = 2 * B, .pattern = 0 }, // 1（更右 → 更上）
        .{ .track = 0, .start = 0, .len = 2 * B, .pattern = 0 }, // 2（同左端，序最大 → 最上）
        .{ .track = 1, .start = 0, .len = 2 * B, .pattern = 0 }, // 3（另一轨道）
    };
    try std.testing.expectEqual(@as(?usize, 2), topmostClipAt(&clips, 0, 5)); // 0/2 重叠 → 2
    try std.testing.expectEqual(@as(?usize, 1), topmostClipAt(&clips, 0, B + 5)); // 1 与 2 → 1（左端更右）
    try std.testing.expectEqual(@as(?usize, null), topmostClipAt(&clips, 0, 5 * B)); // 全无
    try std.testing.expectEqual(@as(?usize, 3), topmostClipAt(&clips, 1, 5)); // 轨道 1
}

test "topmostNoteAt: 音符叠放命中——左端越右越上、同左端取数组序最大" {
    const notes = [_]Note{
        .{ .step = 0, .len = 48, .pitch = 60, .pattern = 0, .instrument = 0 }, // 0
        .{ .step = 24, .len = 48, .pitch = 60, .pattern = 0, .instrument = 0 }, // 1（更右 → 更上）
        .{ .step = 0, .len = 48, .pitch = 60, .pattern = 0, .instrument = 0 }, // 2（同左端 → 最上）
        .{ .step = 0, .len = 48, .pitch = 62, .pattern = 0, .instrument = 0 }, // 3（另一音高）
    };
    try std.testing.expectEqual(@as(?usize, 2), topmostNoteAt(&notes, 0, 0, 60, 5)); // 0/2 → 2
    try std.testing.expectEqual(@as(?usize, 1), topmostNoteAt(&notes, 0, 0, 60, 30)); // 1/2 → 1
    try std.testing.expectEqual(@as(?usize, 3), topmostNoteAt(&notes, 0, 0, 62, 5));
    try std.testing.expectEqual(@as(?usize, null), topmostNoteAt(&notes, 0, 0, 60, 100));
    try std.testing.expectEqual(@as(?usize, null), topmostNoteAt(&notes, 0, 1, 60, 5)); // 另一乐器
}

test "clipOverlaps: 重叠检测、排除自身、不同轨道" {
    const B: i32 = units_per_whole;
    const clips = [_]Clip{
        .{ .track = 0, .start = 4 * B, .len = 4 * B, .pattern = 0 }, // 占 [4B, 8B)
    };
    try std.testing.expect(clipOverlaps(&clips, clips.len, 0, 5 * B, 2 * B)); // 重叠
    try std.testing.expect(clipOverlaps(&clips, clips.len, 0, 3 * B, 2 * B)); // 左缘相接处重叠
    try std.testing.expect(!clipOverlaps(&clips, clips.len, 0, 8 * B, 2 * B)); // 紧邻右侧不重叠
    try std.testing.expect(!clipOverlaps(&clips, clips.len, 1, 5 * B, 2 * B)); // 不同轨道
    try std.testing.expect(!clipOverlaps(&clips, 0, 0, 4 * B, 4 * B)); // 排除自身
}

test "clipTrimLeft: 左缘折叠/展开（不能超过自身第 1 步、受最短长度约束）" {
    const B: i32 = units_per_whole;
    const c0 = Clip{ .track = 0, .start = 4 * B, .len = 8 * B, .pattern = 0 };

    // 向右折叠 2 小节：offset +2B、len -2B、右端（4B+8B=12B）不动
    const folded = clipTrimLeft(c0, 6 * B, 1).?;
    try std.testing.expectEqual(6 * B, folded.start);
    try std.testing.expectEqual(2 * B, folded.offset);
    try std.testing.expectEqual(6 * B, folded.len);
    try std.testing.expectEqual(c0.start + c0.len, folded.start + folded.len);

    // 再展开回来（offset 归 0、len 复原）
    const unfolded = clipTrimLeft(folded, 4 * B, 1).?;
    try std.testing.expectEqual(@as(i32, 0), unfolded.offset);
    try std.testing.expectEqual(8 * B, unfolded.len);

    // 凭空向左超过自身第 1 步 → 拒绝
    try std.testing.expect(clipTrimLeft(c0, 4 * B - 1, 1) == null);
    // 折叠后最多展开回自身第 1 步（anchor = 4B）：到 4B 可以、更小不行
    try std.testing.expect(clipTrimLeft(folded, 4 * B, 1) != null);
    try std.testing.expect(clipTrimLeft(folded, 4 * B - 1, 1) == null);
    // 步级折叠（U=96 精度）：右移 1 步也可以
    const fine = clipTrimLeft(c0, 4 * B + 1, 1).?;
    try std.testing.expectEqual(@as(i32, 1), fine.offset);
    try std.testing.expectEqual(8 * B - 1, fine.len);
    // 折叠到不足 1 步 → 拒绝（最多折到 start = 12B - 1）
    try std.testing.expect(clipTrimLeft(c0, 12 * B - 1, 1) != null);
    try std.testing.expect(clipTrimLeft(c0, 12 * B, 1) == null);

    // **最短长度约束**（如吸附格 = 1 小节）：最多折到 start = 12B - B
    const limited = clipTrimLeft(c0, 12 * B - B, B).?;
    try std.testing.expectEqual(B, limited.len); // 长度为 1 格
    try std.testing.expect(clipTrimLeft(c0, 12 * B - B + 1, B) == null);
}

test "noteTrimLeft: 左缘自由拖动（右端固定、不撞出第 1 步、受最短长度约束）" {
    const n0 = Note{ .step = 8, .len = 8, .pitch = 60, .pattern = 0 }; // 占 8-15
    const right = n0.step + n0.len; // 16

    // 向左扩到步 4：step 4、len 12、右端不动
    const grew = noteTrimLeft(n0, 4, right, 1).?;
    try std.testing.expectEqual(@as(i32, 4), grew.step);
    try std.testing.expectEqual(@as(i32, 12), grew.len);
    try std.testing.expectEqual(right, grew.step + grew.len);

    // 向右收到步 12：step 12、len 4
    const shrunk = noteTrimLeft(n0, 12, right, 1).?;
    try std.testing.expectEqual(@as(i32, 12), shrunk.step);
    try std.testing.expectEqual(@as(i32, 4), shrunk.len);
    try std.testing.expectEqual(right, shrunk.step + shrunk.len);

    // 拖到第 1 步左边 → 限在 0（len = 16）
    const clamped = noteTrimLeft(n0, -5, right, 1).?;
    try std.testing.expectEqual(@as(i32, 0), clamped.step);
    try std.testing.expectEqual(@as(i32, 16), clamped.len);

    // 拖到右端或越过 → 至少留 1 步（step = right-1）
    const minned = noteTrimLeft(n0, 999, right, 1).?;
    try std.testing.expectEqual(@as(i32, 15), minned.step);
    try std.testing.expectEqual(@as(i32, 1), minned.len);

    // **最短长度约束**（如吸附格 = 4 步）：左缘最多右移到 right - 4
    const limited = noteTrimLeft(n0, 999, right, 4).?;
    try std.testing.expectEqual(@as(i32, 12), limited.step);
    try std.testing.expectEqual(@as(i32, 4), limited.len); // 长度为 1 格
    // 最短 = 整段长度时（min_len >= len）无法再缩（step 不变 → null）
    try std.testing.expect(noteTrimLeft(n0, 15, right, 8) == null);

    // 无变化 → null
    try std.testing.expect(noteTrimLeft(n0, 8, right, 1) == null);
}

test "noteOverlaps: 同音高重叠检测、排除自身、不同音高/样式" {
    const notes = [_]Note{
        .{ .step = 0, .len = 4, .pitch = 60, .pattern = 0 },
        .{ .step = 8, .len = 4, .pitch = 62, .pattern = 0 },
    };
    try std.testing.expect(noteOverlaps(&notes, notes.len, 0, 0, 2, 4, 60)); // 与首音符重叠
    try std.testing.expect(!noteOverlaps(&notes, notes.len, 0, 0, 4, 4, 60)); // 紧邻右侧不重叠
    try std.testing.expect(!noteOverlaps(&notes, notes.len, 0, 0, 2, 4, 61)); // 不同音高
    try std.testing.expect(!noteOverlaps(&notes, notes.len, 1, 0, 2, 4, 60)); // 不同样式
    try std.testing.expect(!noteOverlaps(&notes, notes.len, 0, 1, 2, 4, 60)); // 不同乐器
    try std.testing.expect(!noteOverlaps(&notes, 0, 0, 0, 0, 4, 60)); // 排除自身
}

test "model: routedInstrumentNames——0 起基准（修效果器标题显示下一通道乐器）" {
    var sp: synth.SynthParams = .{};
    // 实测场景：Bass → 通道 1，Key → 通道 2。效果器标题曾误用
    // `mixer == ch + 1`：打开通道 1 的 EQ 显示成通道 2 的 Key（应显示 Bass）。
    const insts = [_]Instrument{
        .{ .name = @constCast("Bass"), .mixer = 1, .synth = &sp, .preset_name = @constCast("") },
        .{ .name = @constCast("Key"), .mixer = 2, .synth = &sp, .preset_name = @constCast("") },
    };
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Bass", routedInstrumentNames(&insts, 1, &buf));
    try std.testing.expectEqualStrings("Key", routedInstrumentNames(&insts, 2, &buf));
    // 无路由到此通道 → 空串（而不是借位到别的通道）
    try std.testing.expectEqualStrings("", routedInstrumentNames(&insts, 0, &buf));
    try std.testing.expectEqualStrings("", routedInstrumentNames(&insts, 3, &buf));

    // 多乐器同通道：首个 + N
    const two = [_]Instrument{
        .{ .name = @constCast("Bass"), .mixer = 1, .synth = &sp, .preset_name = @constCast("") },
        .{ .name = @constCast("Key"), .mixer = 1, .synth = &sp, .preset_name = @constCast("") },
    };
    try std.testing.expectEqualStrings("Bass +1", routedInstrumentNames(&two, 1, &buf));
}

test "model: GM 鼓表——范围/抽查/边界" {
    // 抽查标准名（实测工程常用）
    try std.testing.expectEqualStrings("Acoustic Bass Drum", gmDrumName(35));
    try std.testing.expectEqualStrings("Acoustic Snare", gmDrumName(38));
    try std.testing.expectEqualStrings("Pedal Hi-Hat", gmDrumName(44));
    try std.testing.expectEqualStrings("Open Triangle", gmDrumName(81));
    // 超出 GM 鼓范围 → 空串
    try std.testing.expectEqualStrings("", gmDrumName(34));
    try std.testing.expectEqualStrings("", gmDrumName(82));
    try std.testing.expectEqualStrings("", gmDrumName(0));

    // 短记表与标准名表同样 47 项且都非空（防表格错位）
    var p: i32 = 35;
    while (p <= 81) : (p += 1) {
        try std.testing.expect(gmDrumName(p).len > 0);
        try std.testing.expect(gmDrumShortName(p).len > 0);
    }
    try std.testing.expectEqualStrings("Kick", gmDrumShortName(35));
    try std.testing.expectEqualStrings("CHH", gmDrumShortName(42));
    try std.testing.expectEqualStrings("TriO", gmDrumShortName(81));
    try std.testing.expectEqualStrings("", gmDrumShortName(34));
}

test "model: 鼓组键列标签——垫名 > GM 名 > 音名（仅 C 行）" {
    const alloc = std.testing.allocator;
    var kit = DrumKit{ .pads = .empty };
    defer kit.pads.deinit(alloc);
    var buf: [16]u8 = undefined;

    // 空套：GM 范围 → GM 名；范围外 → 仅 C 行给音名
    try std.testing.expectEqualStrings("Acoustic Snare", drumKeyLabel(&buf, &kit, 38));
    try std.testing.expectEqualStrings("", drumKeyLabel(&buf, &kit, 30)); // 范围外非 C
    try std.testing.expectEqualStrings("C1", drumKeyLabel(&buf, &kit, 24)); // 范围外 C 行
    try std.testing.expectEqualStrings("", drumKeyLabel(&buf, null, 30)); // 非鼓组乐器

    // 有垫：自定义名优先；空名 → GM 名；范围外空名 → 音名规则
    try kit.pads.append(alloc, .{ .pitch = 38, .name = @constCast("小军鼓") });
    try kit.pads.append(alloc, .{ .pitch = 40, .name = @constCast("") });
    try kit.pads.append(alloc, .{ .pitch = 24, .name = @constCast("") });
    try std.testing.expectEqualStrings("小军鼓", drumKeyLabel(&buf, &kit, 38));
    try std.testing.expectEqualStrings("Electric Snare", drumKeyLabel(&buf, &kit, 40));
    try std.testing.expectEqualStrings("C1", drumKeyLabel(&buf, &kit, 24));
}

test "model: isMapped——有垫且至少一层才算已映射（空垫不亮）" {
    const alloc = std.testing.allocator;
    var kit = DrumKit{ .pads = .empty };
    defer kit.pads.deinit(alloc);

    try std.testing.expect(!kit.isMapped(35)); // 无垫
    try kit.pads.append(alloc, .{ .pitch = 35, .name = @constCast("底鼓") });
    try std.testing.expect(!kit.isMapped(35)); // 有垫无名层（空垫）→ 不算

    // 加一层 → 已映射；清空层列表 → 又不算（用户反馈的场景）
    var dummy_params: synth.SynthParams = .{};
    try kit.pads.items[0].layers.append(alloc, .{ .params = &dummy_params, .source_preset = @constCast("") });
    defer kit.pads.items[0].layers.deinit(alloc);
    try std.testing.expect(kit.isMapped(35));
    kit.pads.items[0].layers.clearRetainingCapacity();
    try std.testing.expect(!kit.isMapped(35));
}

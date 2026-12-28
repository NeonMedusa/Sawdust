//! **值轨控件**（value lane）——自动化包络的渲染与手势。v0 原型，见 `docs/automation.md` §九。
//!
//! 设计要点（定稿）：
//! - 锚点 + **每段** `(interp, curve)`；曲线 = `lerp + curve*4t(1-t)`（抛物鼓包，
//!   **穿过两个锚点、也穿过段中点的手柄**——不是贝塞尔控制点）；
//! - 曲率是**左锚点上的属性**，手柄是**派生**的（不占点）；
//! - `interp = .hold` 的段没有曲率（手柄隐藏）。
//!
//! v0 范围：单 lane、不进历史/存档；求值由 UI 线程每帧做（写通道增益），音频线程不参与。

const std = @import("std");
const model = @import("model.zig");
const r_mod = @import("render.zig");
const Ui = @import("ui.zig").Ui;
const util = @import("view_util.zig");

/// 段间插值
pub const Interp = enum { hold, linear, smooth };

/// 一个锚点；`curve` 属于“以本点为起点的那一段”（归一化，-1..1，0 = 直线）
/// 一个锚点；`curve` 属于“以本点为起点的那一段”（归一化，-1..1，0 = 直线）
/// `drawValueHeader` 的返回（值行是否被点、以及值行矩形）
pub const HeaderHit = struct { value_clicked: bool, rect: Rect, unit_changed: bool = false };

/// `draw` 的返回：本帧改了曲线内容吗？（**历史/未保存标记由调用方提交**——
/// 本文件不依赖 `App`，只报“改了 / 这次是原子操作 / 是哪一种改动”）
pub const EditResult = struct {
    /// 本帧有修改（拖动中每帧都可能为 true → 调用方用 `history_pending` 合并）
    changed: bool = false,
    /// 原子操作（双击加点 / 右键删点 / 曲率复位）→ 调用方应**立即** `commitHistory`
    atomic: bool = false,
    /// 动的是哪一种（历史提示用：不同动作 → 不同 label，而不是笼统一句“编辑曲线”）
    kind: EditKind = .none,
};

pub const EditKind = enum {
    none,
    /// 双击空白处加点
    add_point,
    /// 右键删点
    delete_point,
    /// 拖锚点（改时间/值）
    move_point,
    /// 拖曲率手柄（pivot / curve）
    curve_handle,
    /// 曲率复位（双击手柄 / Ctrl 拖 / Ctrl 点击）
    reset_curve,
};

pub const Point = struct {
    step: i32,
    value: f32,
    /// 本段（到下一个点）的弯曲量；0 = 直线。正 = 向上鼓。
    /// **单位是值域**（不是归一化 0..1）：手柄会被夹到**两端值之间**，
    /// 所以能拖出的极限就是“顶到 上/下 边界”（`curveFromHandle` 保证）。
    curve: f32 = 0,
    /// **曲率手柄的横向位置**（0..1；0.5 = 正中）。左右拖曲率手柄改它。
    /// 它就是段形状的**控制点 x**：弯曲最鼓的地方大约在这里（不是严格的峰值坐标）。
    pivot: f32 = 0.5,
    /// **出生序号**：同一步可以有多个点（形成垂直断崖），组内顺序 = 出生顺序
    seq: u32 = 0,
};

/// v0 支持的目标（正式版会换成稳定 id 的 target 表）
/// 自动化**目标**：参数种类 + 对象身份（**不是数组下标**）。
///
/// - `mixer_vol` / `mixer_pan`：`uid` = 混音台通道的**稳定身份**（`MixerChannel.uid`）——
///   通道上移/下移后绑定仍然跟着那个通道（用户明确要求）；发布时再用 `uid → 当前下标` 解析。
/// - `master_vol`：主通道推子（`uid` 忽略）。
/// - BPM / CC 暂不开放入口（见 `docs/automation.md` §11.22）。
pub const Target = struct {
    kind: Kind = .none,
    uid: u32 = 0,
    /// **`vst_param` / `fx_param` / `kit_param` 专用**：VST3 参数 ID（`ParamID`）。
    /// 其他 target 恒 0。**插件身份用 `uid` + `slot`（稳定）**，不用槽位下标。
    param_id: u32 = 0,
    /// **`fx_param` / `kit_param` 专用**：容器内子对象 uid
    /// - `fx_param`：`uid` = 混音台通道 uid，`slot` = `EffectSlot.uid`
    /// - `kit_param`：`uid` = 乐器 uid，`slot` = `DrumLayer.uid`
    slot: u32 = 0,

    /// `none` = 未绑定（曲线不驱动任何参数）
    /// **`tempo`（BPM）**：全局目标（`uid` 忽略）；曲线值按 `bpmFromNorm` 映射到 BPM。
    /// **`vst_param`**：`uid` = 乐器 uid、`param_id` = 插件参数 ID（v1/v2 只支持乐器 VSTi）。
    /// **`fx_param`**：效果器链上的 VST3 参数——`uid` = 通道、`slot` = 效果槽（v3）。
    /// **`kit_param`**：鼓组层 VST3 参数——`uid` = 乐器、`slot` = 层（v3）。
    pub const Kind = enum {
        none,
        master_vol,
        mixer_vol,
        mixer_pan,
        inst_vol,
        inst_pan,
        tempo,
        vst_param,
        fx_param,
        kit_param,
        /// **乐器音高（MIDI 标准 pitch bend 语义）**：`uid` = 乐器 uid。
        /// 音频侧：内置合成器 / SF2 → 频率倍率；VST3 → 插件弯音参数（`IMidiMapping`，查不到则不可用）。
        /// **必须永远追加在末尾**——存档 `SavedBinding.target_kind` 存的是枚举序号。
        pitch_bend,
        /// **乐器弯音行程**（半音 0..127，乐器级）：`uid` = 乐器 uid。
        /// 内置合成器 / SF2：**真实渲染行程**；VST3：仅读数换算（插件行程未知，UI 标灰）。
        inst_bend_range,
    };
    /// **BPM 的归一化映射区间**（线性）：0 → 20，1 → 999
    pub const tempo_min: f32 = @import("model.zig").bpm_min;
    pub const tempo_span: f32 = @import("model.zig").bpm_max - tempo_min;
    /// 曲线值（0..1）→ BPM
    pub fn bpmFromNorm(v: f32) f32 {
        return tempo_min + std.math.clamp(v, 0.0, 1.0) * tempo_span;
    }
    /// BPM → 曲线值（0..1）
    pub fn normFromBpm(bpm: f32) f32 {
        return std.math.clamp((bpm - tempo_min) / tempo_span, 0.0, 1.0);
    }

    /// 同种类且同一对象 → 相等（主通道/节奏忽略 uid）
    pub fn eql(a: Target, b: Target) bool {
        if (a.kind != b.kind) return false;
        if (a.kind == .none) return true;
        if (a.kind == .master_vol or a.kind == .tempo) return true;
        if (a.kind == .vst_param) return a.uid == b.uid and a.param_id == b.param_id;
        // fx/kit：容器 uid + 子对象 uid + 参数 id 三者都要相等
        if (a.kind == .fx_param or a.kind == .kit_param) return a.uid == b.uid and a.slot == b.slot and a.param_id == b.param_id;
        return a.uid == b.uid;
    }

    /// 是否是**插件参数类**目标（基值取插件自己报的默认值，UI 走参数列表那一套）
    pub fn isPluginParam(self: Target) bool {
        return self.kind == .vst_param or self.kind == .fx_param or self.kind == .kit_param;
    }

    /// **默认基准值**（新绑定的叠加起点）——音量类 **0 = 曲线值直接就是推子位置**：
    /// 曲线最低点 → 位置 0 → **静音**；最高点 → 位置 1 → **+5 dB**。
    /// 其他映射关系就自己调「基础值 / 深度」（深度默认 100%）。
    /// 声像类 = 0.5（中心）；**BPM 也是 0**（曲线 0 → 20 BPM、1 → 999 BPM）。
    pub fn defaultBase(kind: Kind) f32 {
        return switch (kind) {
            .master_vol, .mixer_vol, .inst_vol => 0.0,
            .mixer_pan, .inst_pan => 0.5,
            .pitch_bend => 0.5, // 中点 = 不弯（向两边弯 = 0..1 的偏移）
            .inst_bend_range => 0.0, // 行程：曲线 0 → 0 半音、1 → 127 半音（同音量）
            .tempo => 0.0,
            .vst_param, .fx_param, .kit_param => 0.0, // 实际基值取插件自己报的默认值（`App.defaultBaseFor`）
            .none => 0.0,
        };
    }

    /// **默认极性**（对齐 VST3 的 `kIsBipolar` 标志：声像类参数有中心位置）。
    /// 弯音同声像：0.5 = 中心（不弯）→ 双向。
    pub fn defaultBipolar(kind: Kind) bool {
        return switch (kind) {
            .mixer_pan, .inst_pan, .pitch_bend => true,
            else => false,
        };
    }

    /// **默认叠加深度**：音量/声像给满（1.0）；
    /// **BPM 只给 20%**——深度 1.0 时一条 0→1 的缓坡会把速度从 20 拉到 999。
    pub fn defaultDepth(kind: Kind) f32 {
        return switch (kind) {
            .tempo => 0.2,
            else => 1.0,
        };
    }

    /// 该目标是否由**音量**驱动（影响默认显示单位）
    pub fn isVolume(self: Target) bool {
        return self.kind == .master_vol or self.kind == .mixer_vol or self.kind == .inst_vol;
    }
};

/// **绑定**：曲线 → 参数（同一条曲线可绑多个参数；同一个参数也可被多条曲线叠加）
pub const Binding = struct {
    curve_id: u32,
    target: Target,
    /// 叠加深度 0..2（0 = 不起作用；>1 = 超出基线的夸张幅度）
    depth: f32 = 1.0,
    /// **基准值**（叠加起点，归一化 0..1）；`null` = 用目标类型的默认值
    /// （见 `Target.defaultBase`：音量 0 / 声像 0.5）。右键可恢复默认。
    base: ?f32 = null,
    /// **极性**：false = 单向（曲线 0 处不改变，只往上加）；true = 双向（曲线 0.5 处不改变，可上可下）
    bipolar: bool = false,
    /// **反向**（与 `bipolar` 独立）：把贡献取负。
    /// `单向 + 反向` = 曲线越高、参数压得越低（**ducking** 的天然形状：平线在 0、事件处抬到 1）；
    /// `双向 + 反向` = 双向的镜像。
    invert: bool = false,
    /// **极点追赶的平滑时间常数**（毫秒；0 = 不平滑。块内斜坡始终保留，不受它影响）。
    /// 与 `depth`/`bipolar` 同层（每条绑定自己一个）。
    smooth_ms: f32 = default_smooth_ms,
    enabled: bool = true,
};

/// 平滑时间常数：**默认 0（不平滑）**、上限 200ms。
/// 无极点时仍有"块内线性斜坡"（去掉块率阶梯），所以 0 不等于"跳变"；
/// 只有需要额外阻尼（快速拖动时更露、自动化跟手更柔和）时才往上调。
pub const default_smooth_ms: f32 = 0.0;
pub const smooth_ms_max: f32 = 200.0;
/// 深度上限（200%；`publishAutoLane` 与 UI 共用）
pub const depth_max: f32 = 2.0;

/// 手势态
const DragKind = enum { none, anchor, curve };

pub const Lane = struct {
    /// 曲线名容量（字节）。`app.autoCurveNameFor` 按这个上限拼名，**优先保末尾的参数名**。
    pub const name_cap: usize = 32;
    /// **稳定 id**（单调、不重用）——绑定表按 id 引用，删除/重排不会错位
    id: u32 = 0,
    /// 曲线名（定长 UTF-8；`name_len == 0` → 显示 `curveNameFallback`）。
    /// **32 字节 = 10 个汉字**（或 32 个 ASCII）。存储放宽、**显示时中段省略**（见 `Ui.ellipsisMiddle`）：
    /// 行头列/窗口里只有 ~6 个字的位置，存不下 10 个字的名就只能截。
    name_buf: [name_cap]u8 = @splat(0),
    name_len: u8 = 0,
    target: Target = .{},
    /// **归属乐器**（乐器作用域的 target 用）：-1 = 未绑定。
    /// 求值只作用于它，不再用“当前选中的乐器”——否则给 A 画线会去控 B（实测隐患）。
    inst: i32 = -1,
    interp: Interp = .smooth,
    points: std.ArrayListUnmanaged(Point) = .empty,
    /// 出生序号发生器（同一步的多个点靠它定序；只增不减）
    next_seq: u32 = 1,
    /// **内容版本**：任何影响曲线形状的改动都 +1。发布节流（`publishAutoLane`）用它
    /// 判断“要不要重建音频快照”；`draw` 在返回 `changed` 时统一 `touch()`→ 交互编辑全被覆盖；
    /// 非交互写入（右键“输入值…”/读档/撤销）要自己调 `touch()`。
    version: u32 = 0,
    drag_kind: DragKind = .none,
    drag_idx: usize = 0,
    /// 悬停中的点/段（每帧由 `draw` 更新；行头列顶部读数用）
    hover_kind: DragKind = .none,
    hover_idx: usize = 0,
    /// 行头列顶部**显示单位**（只影响显示与键入；内部永远存归一化 0..1）
    display_unit: Unit = .percent,
    /// **选中的锚点**（左键点选；读数/键入都以它为准，鼠标移开也不丢）
    sel_idx: ?usize = null,
    /// 拖动**抓取偏移**：按下瞬间 `鼠标位置 − 点位置`，拖动期间保持。
    /// 没有它的话，按下那一刻点会**瞬移到鼠标正下方**（用户实测：只想点选却“抖一下”）。
    /// 单位：`grab_step` = 步（取整后用于 step），`grab_value` = 归一化值。
    grab_step: i32 = 0,
    grab_value: f32 = 0,
    /// 曲率手柄的 **pivot 抓取偏移**（归一化 0..1）：按下时 `手柄 pivot − 鼠标处的 pivot`。
    /// 没有它 → 按手柄任意一边拖动，手柄会先**瞬移到鼠标 x** 上（用户实测：“单击手柄会乱跑”）。
    grab_pivot: f32 = 0,

    pub fn deinit(self: *Lane, alloc: std.mem.Allocator) void {
        self.points.deinit(alloc);
        self.points = .empty;
        self.drag_kind = .none;
    }

    /// 曲线名（无自定义名 → `"曲线#"`；由调用方给缓冲）
    pub fn name(self: *const Lane, buf: []u8) []const u8 {
        if (self.name_len > 0) return self.name_buf[0..self.name_len];
        return std.fmt.bufPrint(buf, "曲线{d}", .{self.id}) catch "曲线";
    }

    /// 标记本曲线内容已变（发布节流用）
    pub fn touch(self: *Lane) void {
        self.version +%= 1;
    }

    /// 设名字：**按码点截断**（绝不切出半个汉字——旧的按字节截断会把
    /// “减法合成器 · 音量”（25 字节）切成非法 UTF-8，渲染成豆腐块）
    pub fn setName(self: *Lane, s: []const u8) void {
        var n: usize = @min(s.len, self.name_buf.len);
        if (n < s.len) {
            // 回退到多字节序列的起始字节（continuation = 0b10xxxxxx）
            while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
        }
        @memcpy(self.name_buf[0..n], s[0..n]);
        self.name_len = @intCast(n);
    }

    pub fn hasPoints(self: *const Lane) bool {
        return self.points.items.len > 0;
    }

    /// 在 `step` 处求值（**同一 step 允许多点 = 垂直断崖**）：
    /// 段定位 = “最后一个 step ≤ 查询步的点”（跳崖时取组内**最右**那个），
    /// 然后向右与下一个点插值；`a.curve ≠ 0` 时叠加**偏斜鼓包**（峰值位置 `a.pivot`）。
    /// **连续**求值（`step` 可为小数）。
    pub fn evalAt(self: *const Lane, step_in: f32) f32 {
        const ps = self.points.items;
        if (ps.len == 0) return -1; // -1 = 无 lane（调用方回落静态值）
        const step = step_in;
        // ① 找“最后一个 step <= 查询步”的点（同 step → 组内最右，即断崖右侧的高度）
        var i: usize = ps.len;
        while (i > 0) : (i -= 1) {
            if (@as(f32, @floatFromInt(ps[i - 1].step)) <= step) break;
        }
        if (i == 0) return ps[0].value;
        const a = ps[i - 1];
        if (i >= ps.len) return a.value; // 尾点之后：保持
        const b = ps[i];
        // ② `a` 是组内最后一个 → `b.step > a.step` 恒成立（无需除零保护）
        const a_step: f32 = @floatFromInt(a.step);
        const b_step: f32 = @floatFromInt(b.step);
        const span: f32 = @max(1.0, b_step - a_step);
        const t: f32 = std.math.clamp((step - a_step) / span, 0.0, 1.0);
        const v = switch (self.interp) {
            .hold => a.value,
            .linear => a.value + (b.value - a.value) * t,
            .smooth => segEval(a.value, b.value, a.pivot, a.curve, t),
        };
        return std.math.clamp(v, 0.0, 1.0);
    }

    /// **单条曲线的点数上限** = 音频侧共享点池的 1/4（`audio.LaneSet.pool_points / 4`）。
    /// 为什么不是整池：一条曲线吃满池会让其它曲线发布不出去（音频只载入前 16 K 点）。
    /// 4 条满额曲线 = 刚好一池；超过时 `publishAutoLane` 跳过超出的绑定 + 弹一次 Toast。
    pub const max_points: usize = @import("audio.zig").LaneSet.pool_points / 4;

    /// 插入锚点（按 `(step, seq)` 保序；**同一步已有点 → 追加到该组末尾**（出生顺序））。
    /// 同 step 且值几乎相同（双击重复点）→ 返回既有下标（不产生零高度断崖）。
    /// 已到 `max_points` → **不插入**（返回既有下标 0；点数上限是硬约束，见上）。
    pub fn insertPoint(self: *Lane, alloc: std.mem.Allocator, step: i32, value: f32) usize {
        var i: usize = 0;
        while (i < self.points.items.len and self.points.items[i].step <= step) : (i += 1) {
            const p = self.points.items[i];
            if (p.step == step and @abs(p.value - value) < 0.002) return i;
        }
        if (self.points.items.len >= max_points) return 0; // 满：宁可不动，也不让音频/UI 分叉
        self.touch(); // 内容变了（发布节流用）
        const seq = self.next_seq;
        self.next_seq +%= 1;
        if (self.next_seq == 0) self.next_seq = 1;
        self.points.insert(alloc, i, .{ .step = step, .value = std.math.clamp(value, 0, 1), .seq = seq }) catch return 0;
        return i;
    }

    pub fn removeAt(self: *Lane, idx: usize) void {
        if (idx >= self.points.items.len) return;
        _ = self.points.orderedRemove(idx);
        self.touch();
    }
};

// ─────────────────────────── 渲染 + 手势 ───────────────────────────

const anchor_half: i32 = 4; // 锚点方块半宽（像素）
const handle_half: i32 = 5; // 曲率手柄半宽（菱形）
/// **手柄隐藏阈值（横/竖同一个值）**：段的屏幕宽或高小于它 → 手柄不画也不可点。
/// 理由：太小时手柄必然与锚点抢点击（用户实测“分不开”），不如直接让位给锚点。
const handle_min_extent: f32 = 20;

/// **段形状（有理二次贝塞尔 / conic）**——曲率手柄是**控制点**（悬浮，**曲线不穿过它**）。
///
/// ```
/// v(t) = 弦值(t) + φ(u)·d          φ(u) = 2w·u(1−u) / D(u)
/// D(u) = (1−u)² + 2w·u(1−u) + u²   d = h − 弦值(pivot)   h = 控制点值（已夹在两端值内）
/// ```
///
/// - 手柄仍是 `(pivot, 弦值+curve)`（旧公式不变）→ **交互/存档零变动**；
/// - `u` 由 x = t 反解：`x(u)` 的控制点横坐标是 `(0, p, 1)`（单调）⇒ 有理贝塞尔保单调
///   ⇒ 区间内**唯一根**，一次二次求根即可（不迭代）；
/// - **`φ ≤ w/(w+1)`**（w=3 → 75%）：曲线最多弯到手柄偏移的 75%，**永不穿过手柄、永不越界**
///   （conic 凸包：控制点值在两端值之间）；
/// - `curve == 0`（手柄在弦上）→ d=0 → **整段直线**（与 w 无关）；
/// - **单弧**：conic 无拐点。历史：v0 抛物鼓包（两端零斜率 → S 形）、
///   “直线+倒圆角”（弯折集中 → 硬）、双三次两段（切向选择导致 S 形）都被它替掉。
pub fn segEval(a: f32, b: f32, pivot: f32, curve: f32, t_in: f32) f32 {
    const p = std.math.clamp(pivot, 0.0, 1.0);
    const t = std.math.clamp(t_in, 0.0, 1.0);
    // 控制点值也夹在两端值之间（**模型层就不过冲**；UI 已通过 `curveFromHandle` 预夹一次）
    const lo = @min(a, b);
    const hi = @max(a, b);
    const h = std.math.clamp(a + (b - a) * p + curve, lo, hi);
    // **不要**在 `pivot` 贴边（p≈0/1）时另走直线分支——那会让曲线“突然变硬折线”（实测反馈）。
    // conic 在 p=0/1 也有定义且与 p→0⁺/1⁻ **连续**，让它自己渐进即可。
    // 权重：越大越贴手柄（φ_max = w/(w+1)）；3 → 75%
    const w: f32 = 3.0;
    // 由 x=t 反解参数 u：x(u) = [2wp·u(1−u) + u²] / D  →  A u² + B u + C = 0
    const qa = 1.0 - 2.0 * w * p - 2.0 * t * (1.0 - w);
    const qb = 2.0 * w * p - 2.0 * t * (w - 1.0);
    var u: f32 = t;
    if (@abs(qa) < 1e-6) {
        if (@abs(qb) > 1e-6) u = t / qb;
    } else {
        const disc = @max(0.0, qb * qb + 4.0 * qa * t);
        const sq = @sqrt(disc);
        const r1 = (-qb + sq) / (2.0 * qa);
        const r2 = (-qb - sq) / (2.0 * qa);
        u = if (r1 >= -0.001 and r1 <= 1.001) r1 else r2;
    }
    u = std.math.clamp(u, 0.0, 1.0);
    const dnom = 1.0 + (2.0 * w - 2.0) * u + (2.0 - 2.0 * w) * u * u;
    const phi = (2.0 * w * u * (1.0 - u)) / @max(dnom, 1e-6);
    const d = h - (a + (b - a) * p);
    return a + (b - a) * t + phi * d;
}

/// 把值 0..1 映射到 y（1 在上）
fn yOf(value: f32, y: i32, h: i32) i32 {
    // **值轴不内缩**：0 → 面板底边、1 → 顶边、0.5 → 正中心。
    // 曾经上下各缩 4px（"柱条不贴边"），结果 50% 的点与几何中线差 0~1px，
    // 且柱条/曲线看起来"悬空"（用户实测），已去掉。
    const usable: f32 = @floatFromInt(@max(1, h));
    return y + @as(i32, @intFromFloat((1.0 - std.math.clamp(value, 0, 1)) * usable));
}

fn valueOfY(py: i32, y: i32, h: i32) f32 {
    const usable: f32 = @floatFromInt(@max(1, h));
    const t: f32 = @as(f32, @floatFromInt(py - y)) / usable;
    return std.math.clamp(1.0 - t, 0.0, 1.0);
}

// 注：`step_px` 是**未缩放**的步宽；屏幕步宽 = `step_px * zoom`
//（与 `util.drawTimelineGrid` 内部 `step_w * zoom` 同一口径）。
/// 步 → 屏幕 x。**与竖向网格完全同一表达式**：`lane_x + step*step_ws − scroll_s`
/// （`scroll_s` = 内容滚动像素 × zoom，**不截断成整步**）。
/// 曾把滚动截断成整步再乘步宽 → 点的位置比网格多偏最多一个步宽，
/// 且偏移量随缩放变化（用户实测：点落不到竖网格线上）。
fn xOf(step: f32, x: i32, step_px: f32, zoom: f32, scroll_s: f32) i32 {
    const sp = step_px * zoom;
    return x + @as(i32, @intFromFloat(step * sp - scroll_s));
}

/// 屏幕 x → **小数**步（绘制曲线用；不做取整 → 曲线平滑）
fn stepOfXf(px: i32, x: i32, step_px: f32, zoom: f32, scroll_s: f32) f32 {
    const sp = step_px * zoom;
    if (sp <= 0.0001) return 0;
    return (@as(f32, @floatFromInt(px - x)) + scroll_s) / sp;
}

/// 屏幕 y → 值（**不夹到 0..1**，拖动专用）。
/// 拖动时点是追“鼠标值 + 抓取偏移”，若先把鼠标值夹到 1.0，再叠加**负的**抓取偏移
/// （按下时鼠标在点中心偏上 → 偏移为负），就永远到不了 1.0（实测：拖到底只到 97~99%）。
fn valueOfYRaw(py: i32, y: i32, h: i32) f32 {
    const usable: f32 = @floatFromInt(@max(1, h));
    const t: f32 = @as(f32, @floatFromInt(py - y)) / usable;
    return 1.0 - t;
}

/// 屏幕 x → 步（**取最近的步**，于是拖动/加点自然吸附到网格线上）
fn stepOfX(px: i32, x: i32, step_px: f32, zoom: f32, scroll_s: f32) i32 {
    const sp = step_px * zoom;
    if (sp <= 0.0001) return 0;
    const content = (@as(f32, @floatFromInt(px - x)) + scroll_s) / sp;
    return @intFromFloat(@round(content));
}

/// **曲率手柄 → 曲率**（主流 DAW 手感：手柄被夹在两锚点构成的平行四边形内，**永不过冲**）：
/// 手柄的 y 就是“曲线在 pivot 处的值”，它被夹到**两端值之间**，
/// 于是整条曲线（端点精确、鼓包只能落在两点值之间）不会超出两端值。
pub fn curveFromHandle(a: f32, b: f32, pivot: f32, want_value: f32) f32 {
    const p = std.math.clamp(pivot, 0.0, 1.0);
    const chord = a + (b - a) * p;
    const lo = @min(a, b);
    const hi = @max(a, b);
    return std.math.clamp(want_value, lo, hi) - chord;
}

/// 曲率手柄的 **pivot 允许范围**（满了 = 允许贴到锚点所在的**垂直线**）。
/// 叠到锚点上时靠“命中取更近者、平局归手柄”区分（见下方命中测试）。
pub const pivot_min: f32 = 0.0;
pub const pivot_max: f32 = 1.0;

/// 段太窄/太矮 → 手柄**隐藏且不可点**（否则与锚点抢点击）。横竖用**同一个阈值**。
fn handleTooSmall(a: Point, b: Point, x: i32, step_px: f32, zoom: f32, scroll_s: f32, h: i32) bool {
    const x1 = xOf(@floatFromInt(a.step), x, step_px, zoom, scroll_s);
    const x2 = xOf(@floatFromInt(b.step), x, step_px, zoom, scroll_s);
    if (@as(f32, @floatFromInt(x2 - x1)) < handle_min_extent) return true;
    return @as(f32, @floatFromInt(h)) * @abs(b.value - a.value) < handle_min_extent;
}

/// 段内曲率手柄位置：**x 由 `pivot` 决定**（左右可拖），y = **控制点值**（弦值 + `curve`）。
/// 手柄被夹在两个锚点构成的平行四边形内（x ∈ [x1,x2]，值 ∈ [两端值]）；
/// 它**不落在曲线上**——它是 conic 的**控制点**，曲线朝它鼓、最多弯到它 75% 处（w=3）。
fn curveHandlePos(lane: *const Lane, i: usize, x: i32, y: i32, h: i32, step_px: f32, zoom: f32, scroll_s: f32) ?struct { x: i32, y: i32 } {
    const ps = lane.points.items;
    if (i + 1 >= ps.len) return null;
    const a = ps[i];
    const b = ps[i + 1];
    if (b.step <= a.step) return null; // 零宽段（断崖）没有水平可拖空间 → 不做手柄
    if (handleTooSmall(a, b, x, step_px, zoom, scroll_s, h)) return null;
    const p = std.math.clamp(a.pivot, pivot_min, pivot_max);
    const step_f: f32 = @as(f32, @floatFromInt(a.step)) + @as(f32, @floatFromInt(b.step - a.step)) * p;
    const lo = @min(a.value, b.value);
    const hi = @max(a.value, b.value);
    const v = a.value + (b.value - a.value) * p + (if (lane.interp == .smooth) a.curve else 0.0);
    return .{ .x = xOf(step_f, x, step_px, zoom, scroll_s), .y = yOf(std.math.clamp(v, lo, hi), y, h) };
}

/// 绘制 + 处理手势。调用方负责面板背景/网格/游标；这里只管 lane 本体
/// （曲线 + 锚点 + 曲率手柄）与鼠标手势。
pub fn draw(
    ui: *Ui,
    lane: *Lane,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    step_px: f32,
    bar_steps: i32,
    scroll_x: i32,
    zoom: f32,
    alloc: std.mem.Allocator,
) EditResult {
    _ = bar_steps; // 网格/刻度由调用方绘制（此处不重复画）
    // **内容坐标 → 内部步号**：`scroll_x` 是内容像素、`step_px` 是内容步宽 →
    // 左沿对应的步号在此**唯一一处**换算（以前让调用方传，出现过 “传了像素当步数”
    // 的 bug：静止时看不出、Ctrl+滚轮缩放时曲线与网格各走各的）。
    const scroll_s: f32 = @as(f32, @floatFromInt(scroll_x)) * zoom; // 屏幕滚动（精确；与网格同源）
    if (w <= 8 or h <= 16) return .{};
    const r = &ui.renderer;

    // ⚠️ **不铺底色、不画网格**——底色/竖向网格/游标由调用方铺满**整个面板**。
    // 这里只负责：曲线 + 曲率手柄 + 锚点 + 手势。
    const saved_clip = r.pushClip(x, y, w, h);
    defer r.popClip(saved_clip);

    const ps = lane.points.items;

    // ── 命中测试 + 悬停状态（**绘制之前**先算：hover 外环不滞后一帧）──
    const inside = util.inRect(ui.mouse_x, ui.mouse_y, x, y, w, h);

    // 命中：**曲率手柄优先**（否则手柄贴到锚点边上就再也抓不回来），
    // 但**鼠标离锚点更近（含相等）→ 归锚点**——这样“叠在一起”时仍能拖锚点。
    var hit_anchor: ?usize = null;
    for (ps, 0..) |p, i| {
        const px = xOf(@floatFromInt(p.step), x, step_px, zoom, scroll_s);
        const py = yOf(p.value, y, h);
        if (ui.mouse_x >= px - anchor_half - 2 and ui.mouse_x <= px + anchor_half + 2 and
            ui.mouse_y >= py - anchor_half - 2 and ui.mouse_y <= py + anchor_half + 2)
        {
            hit_anchor = i;
            break;
        }
    }
    var hit_curve: ?usize = null;
    if (lane.interp == .smooth) {
        var i: usize = 0;
        while (i + 1 < ps.len) : (i += 1) {
            if (curveHandlePos(lane, i, x, y, h, step_px, zoom, scroll_s)) |hp| {
                if (ui.mouse_x >= hp.x - handle_half and ui.mouse_x <= hp.x + handle_half and
                    ui.mouse_y >= hp.y - handle_half and ui.mouse_y <= hp.y + handle_half)
                {
                    hit_curve = i;
                    break;
                }
            }
        }
    }
    if (hit_curve != null and hit_anchor != null) {
        const ci = hit_curve.?;
        const ai = hit_anchor.?;
        const cp = curveHandlePos(lane, ci, x, y, h, step_px, zoom, scroll_s).?;
        const ap_x = xOf(@floatFromInt(ps[ai].step), x, step_px, zoom, scroll_s);
        const ap_y = yOf(ps[ai].value, y, h);
        const d_curve = @max(@abs(ui.mouse_x - cp.x), @abs(ui.mouse_y - cp.y));
        const d_anchor = @max(@abs(ui.mouse_x - ap_x), @abs(ui.mouse_y - ap_y));
        // **严格更近的锚点才抢**；平局归手柄（否则手柄贴到锚点就再也抓不回来）
        if (d_anchor < d_curve) hit_curve = null else hit_anchor = null;
    }

    // 光标：**一律保持默认箭头**（用户拍板）——可操作提示由锚点/手柄自身的高亮承担。
    // 记录悬停对象（供 hover 外环与行头列读数用；拖动中优先看 `drag_*`）
    if (lane.sel_idx) |si| {
        if (si >= ps.len) lane.sel_idx = null;
    }
    lane.hover_kind = .none;
    if (inside) {
        if (hit_anchor) |i| {
            lane.hover_kind = .anchor;
            lane.hover_idx = i;
        } else if (hit_curve) |i| {
            lane.hover_kind = .curve;
            lane.hover_idx = i;
        }
    }

    // ── 绘制 ──
    // 实际曲线：逐像素列**连续**求值（`stepOfXf` 返回小数步 → 平滑，无 1/96 台阶）
    // 注：原来还画一条“锚点直连”的灰色参考线，它在 `curve ≠ 0` / `hold` 段与真值不符
    // （用户实测“白线和蓝线到底跟哪条”），已按用户要求**删除**。
    if (ps.len >= 2) {
        var px = x;
        var has_prev = false;
        var prev_x: i32 = 0;
        var prev_y: i32 = 0;
        var prev_st: f32 = 0;
        while (px <= x + w) : (px += 1) {
            const st = stepOfXf(px, x, step_px, zoom, scroll_s);
            const cy = yOf(lane.evalAt(st), y, h);
            if (has_prev) {
                // **断崖**（同一步的多个点）：这一列不画斜线——竖向由下面“按数据画”的
                // 真·竖线负责。否则 1px 斜线看起来像“两条差 1~2px 的竖线”。
                var cliff = false;
                for (ps[0 .. ps.len - 1], ps[1..]) |aa, bb| {
                    if (bb.step != aa.step) continue;
                    const s: f32 = @floatFromInt(aa.step);
                    if (prev_st < s and st >= s) {
                        cliff = true;
                        break;
                    }
                }
                if (!cliff) r.line(prev_x, prev_y, px, cy, ui.theme.accent);
            }
            prev_x = px;
            prev_y = cy;
            prev_st = st;
            has_prev = true;
        }
    }

    // **断崖竖线：直接从数据画**（不经过逐像素采样）——x 用与锚点方块**同一个** `xOf`，
    // 保证竖线精确穿过两个锚点，不会差 1~2px。
    if (ps.len >= 2) {
        for (ps[0 .. ps.len - 1], ps[1..]) |aa, bb| {
            if (bb.step != aa.step) continue;
            const vx = xOf(@floatFromInt(aa.step), x, step_px, zoom, scroll_s);
            const y0 = yOf(aa.value, y, h);
            const y1 = yOf(bb.value, y, h);
            const top = @min(y0, y1);
            const len: i32 = @max(1, @as(i32, @intCast(@abs(y1 - y0))));
            r.vline(vx, top, len, ui.theme.accent);
        }
    }

    // **只有一个点时**：画一条穿过它的水平线——否则用户看不到“这个值作用于整条曲线”
    if (ps.len == 1) {
        r.hline(x, yOf(ps[0].value, y, h), w, ui.theme.accent);
    }

    // 曲率手柄（菱形近似：4 条线）：悬停/拖动中 → accent（“可抓”提示，替代改鼠标形状）
    // 注：先画手柄、后画锚点（锚点默认在上）；**悬停的手柄**在锚点之后**补画一遍**，
    // 实现“hover 到谁谁在上”。
    const drawHandle = struct {
        fn f(ui2: *Ui, hx: i32, hy: i32, col: u32) void {
            const rr = &ui2.renderer;
            rr.line(hx, hy - handle_half, hx + handle_half, hy, col);
            rr.line(hx + handle_half, hy, hx, hy + handle_half, col);
            rr.line(hx, hy + handle_half, hx - handle_half, hy, col);
            rr.line(hx - handle_half, hy, hx, hy - handle_half, col);
        }
    }.f;
    const handleHot = struct {
        fn f(l: *const Lane, i: usize) bool {
            return (l.drag_kind == .curve and l.drag_idx == i) or
                (l.drag_kind == .none and l.hover_kind == .curve and l.hover_idx == i);
        }
    }.f;
    if (lane.interp == .smooth and ps.len >= 2) {
        var i: usize = 0;
        while (i + 1 < ps.len) : (i += 1) {
            if (curveHandlePos(lane, i, x, y, h, step_px, zoom, scroll_s)) |hp| {
                drawHandle(ui, hp.x, hp.y, if (handleHot(lane, i)) ui.theme.accent else ui.theme.text);
            }
        }
    }

    // 锚点（方块 + 蓝色外环）
    // - **悬停**：只加外环（与选中环同款）→ 取代“改鼠标形状”的 hover 提示
    // - **选中 / 拖动中**：外环 + 方块本身变 accent（与“仅悬停”区分）
    for (ps, 0..) |p, i| {
        const px = xOf(@floatFromInt(p.step), x, step_px, zoom, scroll_s);
        const py = yOf(p.value, y, h);
        const dragging = lane.drag_kind == .anchor and lane.drag_idx == i;
        const selected = lane.sel_idx != null and lane.sel_idx.? == i;
        const hovered = lane.drag_kind == .none and lane.hover_kind == .anchor and lane.hover_idx == i;
        const col = if (dragging or selected) ui.theme.accent else ui.theme.text;
        if (dragging or selected or hovered) {
            const rs = anchor_half + 3;
            r.fillRect(px - rs, py - rs, rs * 2 + 1, 1, ui.theme.accent);
            r.fillRect(px - rs, py + rs, rs * 2 + 1, 1, ui.theme.accent);
            r.fillRect(px - rs, py - rs, 1, rs * 2 + 1, ui.theme.accent);
            r.fillRect(px + rs, py - rs, 1, rs * 2 + 1, ui.theme.accent);
        }
        r.fillRect(px - anchor_half, py - anchor_half, anchor_half * 2, anchor_half * 2, col);
    }

    // **hover / 拖动到谁，谁补画在最上**：锚点已经后画（默认在上），
    // 所以这里只需把“热的”曲率手柄再补画一遍。
    if (lane.interp == .smooth) {
        if (lane.drag_kind == .curve) {
            if (curveHandlePos(lane, lane.drag_idx, x, y, h, step_px, zoom, scroll_s)) |hp| {
                drawHandle(ui, hp.x, hp.y, ui.theme.accent);
            }
        } else if (lane.hover_kind == .curve) {
            if (curveHandlePos(lane, lane.hover_idx, x, y, h, step_px, zoom, scroll_s)) |hp| {
                drawHandle(ui, hp.x, hp.y, ui.theme.accent);
            }
        }
    }

    // ── 手势（命中结果见上方）──
    // 左键点选：锚点 → 选中（读数/键入以它为准）；点空白 → 取消选中
    if (ui.mouse_pressed and inside and !ui.mouse_double) {
        if (hit_anchor) |i| {
            lane.sel_idx = i;
        } else if (hit_curve == null) {
            lane.sel_idx = null;
        }
    }

    // 本帧修改标记（调用方据此提交历史；拖动用 pending 合并到松手）
    var res = EditResult{};
    // 本帧双击新建的锚点：拖动块不能再把它当“移动”覆盖掉 add_point 结果
    var just_added_anchor: ?usize = null;

    // 按下：开始拖动 / 双击加点 / 右键删点
    if (ui.mouse_pressed and inside) {
        if (ui.mouse_double) {
            // 双击曲率手柄 → 本段恢复直线：**curve 归零 + pivot 回到段中点**
            // （否则手柄会停在边上，看起来“还是歪的”，得再手动拖回来）
            if (hit_curve) |i| {
                lane.points.items[i].curve = 0;
                lane.points.items[i].pivot = 0.5;
                res = .{ .changed = true, .atomic = true, .kind = .reset_curve };
            } else if (hit_anchor == null) {
                const st = @max(0, stepOfX(ui.mouse_x, x, step_px, zoom, scroll_s));
                const before = lane.points.items.len;
                const ni = lane.insertPoint(alloc, st, valueOfY(ui.mouse_y, y, h));
                // 放完即**选中**（用户要求）：接着就能去行头列直接键入数值/看到读数
                if (ni < lane.points.items.len) lane.sel_idx = ni;
                res = .{ .changed = true, .atomic = true, .kind = .add_point };
                // 双击后不松手继续拖：新点立即进入锚点拖动，鼠标移动时拐点直接跟手。
                // 只有真的插入新点才启动（点数已满时 insertPoint 返回 0，不能误拖已有 0 号点）。
                if (lane.points.items.len > before and ni < lane.points.items.len) {
                    lane.drag_kind = .anchor;
                    lane.drag_idx = ni;
                    lane.grab_step = lane.points.items[ni].step - stepOfX(ui.mouse_x, x, step_px, zoom, scroll_s);
                    lane.grab_value = lane.points.items[ni].value - valueOfY(ui.mouse_y, y, h);
                    ui.active_id = 7701;
                    just_added_anchor = ni;
                }
            }
        } else if (hit_anchor) |i| {
            lane.drag_kind = .anchor;
            lane.drag_idx = i;
            // **抓取偏移**：点相对鼠标的偏移，拖动时保持 → 按下不再“瞬移到鼠标处”
            lane.grab_step = lane.points.items[i].step - stepOfX(ui.mouse_x, x, step_px, zoom, scroll_s);
            lane.grab_value = lane.points.items[i].value - valueOfY(ui.mouse_y, y, h);
            ui.active_id = 7701;
        } else if (hit_curve) |i| {
            // Ctrl + 拖 → 直接吸附成直线
            if (ui.mods_ctrl) {
                lane.points.items[i].curve = 0;
                res = .{ .changed = true, .atomic = true, .kind = .reset_curve };
            } else {
                lane.drag_kind = .curve;
                lane.drag_idx = i;
                // **抓取偏移（两个轴都要）**：否则按下瞬间手柄会瞬移到鼠标位置——
                // 旧代码只算了 y 且用的还是**旧公式**（中点 + curve，忽略 pivot）→ “单击手柄乱跑”。
                const a0 = lane.points.items[i];
                const b0 = lane.points.items[i + 1];
                const lo0 = @min(a0.value, b0.value);
                const hi0 = @max(a0.value, b0.value);
                // pivot 夹在 [0.1, 0.9]（避免与锚点完全重叠）
                const p0 = std.math.clamp(a0.pivot, pivot_min, pivot_max);
                const handle_v0 = std.math.clamp(a0.value + (b0.value - a0.value) * p0 + a0.curve, lo0, hi0);
                lane.grab_value = handle_v0 - valueOfY(ui.mouse_y, y, h);
                // x：把鼠标位置换算成“该处的 pivot”，记下与当前 pivot 的差
                const x1 = xOf(@floatFromInt(a0.step), x, step_px, zoom, scroll_s);
                const x2 = xOf(@floatFromInt(b0.step), x, step_px, zoom, scroll_s);
                const span_px: f32 = @floatFromInt(@max(1, x2 - x1));
                const mouse_p = std.math.clamp(@as(f32, @floatFromInt(ui.mouse_x - x1)) / span_px, 0.0, 1.0);
                lane.grab_pivot = p0 - mouse_p;
                ui.active_id = 7702;
            }
        }
    }

    // 右键：删锚点（至少保留 1 个）
    if (ui.mouse_right_pressed and !ui.mouse_right_long and inside) {
        if (hit_anchor) |i| {
            if (lane.points.items.len > 1) {
                lane.removeAt(i);
                res = .{ .changed = true, .atomic = true, .kind = .delete_point };
            }
        }
    }

    // 拖动中
    if (lane.drag_kind != .none) {
        if (!ui.mouse_down or ui.active_id == 0) {
            // **松手必须把 active_id 还回去**：否则它会一直卡在 7701/7702，
            // 所有“要求 active_id == 0”的控件（窗口右上角 ×）全部失灵（实测）。
            if (ui.active_id == 7701 or ui.active_id == 7702) ui.active_id = 0;
            lane.drag_kind = .none;
        } else switch (lane.drag_kind) {
            .none => {},
            .anchor => {
                const i = @min(lane.drag_idx, lane.points.items.len -| 1);
                // 双击加点那一帧：新点已经落在当前鼠标位置，不计成「移动」也不覆盖 add_point 结果
                if (lane.points.items.len > 0 and (just_added_anchor == null or just_added_anchor.? != i)) {
                    const p = &lane.points.items[i];
                    // 追“鼠标 − 抓取偏移”而不是鼠标本身（否则按下即微跳）
                    p.value = std.math.clamp(valueOfYRaw(ui.mouse_y, y, h) + lane.grab_value, 0.0, 1.0);
                    // **位置手柄不互插**（主流 DAW 手感）：水平被夹在左右邻居之间——
                    // 允许**等于**邻居的步（同一步多点 = 垂直断崖，组内顺序 = 出生顺序），
                    // 但不能越过它们。因此数组顺序永不改变，无需重排（重排会把本段曲率换给别的段）。
                    var st: i32 = @max(0, stepOfX(ui.mouse_x, x, step_px, zoom, scroll_s) + lane.grab_step);
                    if (i > 0) st = @max(st, lane.points.items[i - 1].step);
                    if (i + 1 < lane.points.items.len) st = @min(st, lane.points.items[i + 1].step);
                    p.step = st;
                    res.changed = true;
                    res.kind = .move_point;
                }
            },
            .curve => {
                const i = @min(lane.drag_idx, lane.points.items.len -| 1);
                if (i + 1 < lane.points.items.len) {
                    const a = lane.points.items[i];
                    const b = lane.points.items[i + 1];
                    // **手柄在平行四边形内活动**（不过冲）：
                    // x → `pivot`（夹到两端之间）；y → `curve`（= 曲线在该处的值与直连线之差）。
                    const x1 = xOf(@floatFromInt(a.step), x, step_px, zoom, scroll_s);
                    const x2 = xOf(@floatFromInt(b.step), x, step_px, zoom, scroll_s);
                    const span_px: f32 = @floatFromInt(@max(1, x2 - x1));
                    const want = valueOfYRaw(ui.mouse_y, y, h) + lane.grab_value;
                    const pv = std.math.clamp(@as(f32, @floatFromInt(ui.mouse_x - x1)) / span_px + lane.grab_pivot, pivot_min, pivot_max);
                    lane.points.items[i].pivot = pv;
                    // 手柄夹在平行四边形内（两端值之间）→ 曲线**永不过冲**
                    lane.points.items[i].curve = curveFromHandle(a.value, b.value, pv, want);
                    res.changed = true;
                    res.kind = .curve_handle;
                }
            },
        }
    }
    if (res.changed) lane.touch(); // 交互式编辑（拖点/改曲率/增删点）统一在这里标记
    return res;
}

// ─────────────────────────── 单测 ───────────────────────────

test "view_lane: 曲率手柄不过冲——值被夹在两端之间（平行四边形的上下边）" {
    // 段：0.2 → 0.8；pivot 0.5 时直连线值 = 0.5
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), curveFromHandle(0.2, 0.8, 0.5, 9.9), 1e-6); // 顶到上限 → 峰值 = 0.8
    try std.testing.expectApproxEqAbs(@as(f32, -0.3), curveFromHandle(0.2, 0.8, 0.5, -9.9), 1e-6); // 顶到下限 → 峰值 = 0.2
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), curveFromHandle(0.2, 0.8, 0.5, 0.5), 1e-6); // 不拖 = 直线
    // pivot 偏左 → 直连线更靠近下端 → 可向上支配的空间变大
    try std.testing.expectApproxEqAbs(@as(f32, 0.48), curveFromHandle(0.2, 0.8, 0.2, 9.9), 1e-6); // 0.8 − (0.2+0.6*0.2)
    // 平段：两端同值 → 手柄没有活动余地（不允许造出鼓包 = 不过冲）
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), curveFromHandle(0.5, 0.5, 0.5, 9.9), 1e-6);
}

test "view_lane: 同一步多点 = 垂直断崖（左取组内最左、右取组内最右）" {
    const a = std.testing.allocator;
    var lane = Lane{ .interp = .linear };
    defer lane.deinit(a);
    _ = lane.insertPoint(a, 0, 0.5);
    _ = lane.insertPoint(a, 48, 0.9); // 断崖**左侧**的高度
    _ = lane.insertPoint(a, 48, 0.1); // 同一步第二个点（出生在后 → 组内最右）
    _ = lane.insertPoint(a, 96, 0.5);
    // 段落：0→(48,0.9) 线性；断崖处瞬间跳到 0.1；然后 (48,0.1)→(96,0.5)
    try std.testing.expectApproxEqAbs(@as(f32, 0.5 + 0.4 * (47.5 / 48.0)), lane.evalAt(47.5), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), lane.evalAt(48.0), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1 + 0.4 * 0.5), lane.evalAt(72.0), 1e-6);
}

test "view_lane: 曲率手柄可左右挪（pivot）——弯曲最鼓处跟着手柄走" {
    const a = std.testing.allocator;
    var lane = Lane{ .interp = .smooth };
    defer lane.deinit(a);
    _ = lane.insertPoint(a, 0, 0.2);
    _ = lane.insertPoint(a, 96, 0.8);
    const p = &lane.points.items[0];
    // 端点精确穿过锚点
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), lane.evalAt(0), 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), lane.evalAt(96), 1e-5);

    // 手柄（= 控制点）停在 0.65（弦值 + curve）；曲线朝它鼓，**最多弯到偏移的 75%**（w=3），
    // 而且“最鼓的地方”跟着 pivot 走。
    inline for ([_]f32{ 0.25, 0.4 }) |want_pivot| {
        p.pivot = want_pivot;
        p.curve = curveFromHandle(0.2, 0.8, want_pivot, 0.65);
        var best_dev: f32 = -1;
        var best_x: f32 = 0;
        var st: f32 = 0;
        while (st <= 96) : (st += 1) {
            const chord = 0.2 + 0.6 * (st / 96.0);
            const dev = lane.evalAt(st) - chord;
            if (dev > best_dev) {
                best_dev = dev;
                best_x = st / 96.0;
            }
        }
        const d = 0.65 - (0.2 + 0.6 * want_pivot); // 手柄离弦的距离
        try std.testing.expectApproxEqAbs(d * 0.75, best_dev, 5e-3); // 75% 封顶
        try std.testing.expect(@abs(best_x - want_pivot) < 0.10); // 最鼓处跟着 pivot
    }

    // pivot 挪到 0.75：手柄落回直连线上（curve = 0）→ 整段就是直线
    p.pivot = 0.75;
    p.curve = curveFromHandle(0.2, 0.8, 0.75, 0.65);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), p.curve, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.65), lane.evalAt(72.0), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.35), lane.evalAt(24.0), 1e-4);
}

test "view_lane: 段形状 = 有理二次（conic）——单弧、不过冲、手柄不穿过" {
    const a = std.testing.allocator;
    var lane = Lane{ .interp = .smooth };
    defer lane.deinit(a);
    _ = lane.insertPoint(a, 0, 0.8); // 左高
    _ = lane.insertPoint(a, 96, 0.2); // 右低
    lane.points.items[0].pivot = 0.5;
    lane.points.items[0].curve = curveFromHandle(0.8, 0.2, 0.5, -9.9); // 拉到底 → 控制点被夹到 0.2
    // 两端精确穿过锚点
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), lane.evalAt(0), 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), lane.evalAt(96), 1e-5);
    // 手柄处只弯到偏移的 75%（w=3）：弦值 0.5 + 0.75×(0.2−0.5) = 0.275
    try std.testing.expectApproxEqAbs(@as(f32, 0.275), lane.evalAt(48), 5e-3);
    // **单弧**：离弦的**距离**从 0 涨到峰、再回 0（只有一个起伏 = 无反曲点）
    var prev_mag: f32 = 0;
    var rising = true;
    var st: i32 = 1;
    while (st <= 95) : (st += 1) {
        const chord = 0.8 - 0.6 * (@as(f32, @floatFromInt(st)) / 96.0);
        const mag = @abs(lane.evalAt(@floatFromInt(st)) - chord);
        if (rising) {
            if (mag < prev_mag - 1e-6) rising = false;
        } else {
            try std.testing.expect(mag <= prev_mag + 1e-6);
        }
        prev_mag = mag;
    }
    try std.testing.expect(!rising); // 既有上升段也有下降段（而不是一直单向）
    // 全程单调下降，且永不越出两端值（不过冲）
    var prev: f32 = 1.0;
    st = 0;
    while (st <= 96) : (st += 1) {
        const v = lane.evalAt(@floatFromInt(st));
        try std.testing.expect(v <= prev + 1e-6);
        try std.testing.expect(v >= 0.2 - 1e-4 and v <= 0.8 + 1e-4);
        prev = v;
    }
}

test "view_lane: 曲率数学——穿过锚点、折点在 H、hold 段阶跃" {
    const a = std.testing.allocator;
    var lane = Lane{ .interp = .linear };
    defer lane.deinit(a);
    _ = lane.insertPoint(a, 0, 0.2);
    _ = lane.insertPoint(a, 96, 0.2);

    // 直线：中点仍是 0.2
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), lane.evalAt(48), 1e-4);

    // 平段不允许鼓包（不过冲规则）→ 给了 curve 也只是直线
    lane.interp = .smooth;
    lane.points.items[0].curve = 0.4;
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), lane.evalAt(48), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), lane.evalAt(0), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), lane.evalAt(96), 1e-4);

    // 负曲率一样不生效（两端同值 → 折点也被夹在同一高度）
    lane.points.items[0].curve = -0.15;
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), lane.evalAt(48), 1e-4);

    // hold：整段保持左值
    lane.interp = .hold;
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), lane.evalAt(80), 1e-4);

    // 范围外 → 端点值（“保持”语义）
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), lane.evalAt(-10), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), lane.evalAt(500), 1e-4);

    // 空 lane → -1（调用方据此回落静态值）
    var empty = Lane{};
    defer empty.deinit(a);
    try std.testing.expect(empty.evalAt(0) < 0);
}

/// `drawValueHeader` 的返回（值行是否被点、以及值行矩形）\npub const HeaderHit = struct { value_clicked: bool, rect: Rect };\n\n/// 简单矩形（行头列命中判断用）
pub const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

// ─────────────────────────── 显示单位 ───────────────────────────

/// 曲线的**显示单位**（存储永远是归一化 0..1）。一条曲线可绑多个异构目标，
/// 所以单位是“曲线的显示设置”，由用户在行头列顶部切换。
pub const Unit = enum {
    percent, // 0–100
    midi, // 0–127
    // 注：这里曾是 `db`（**v13 已删**）。它曾经占序号 2，删掉后后面成员序号整体前移
    // → 旧档（v12 及以前）的 `SavedLane.display_unit` 必须**值迁移**：
    // 旧 2 → percent，旧 3..6 → 各 −1（见 `persist.fromBinary` 的 `remapDisplayUnits`）。
    // dB **仍可文本输入**（推子），但不在单位循环里，也不是存档单位：见 `formatDb`/`parseDb`。
    bpm, // 20–999
    pan, // 0..1（0.50 = 居中）
    /// **弯音**（半音，带符号；0 = 不弯）。换算 = (v−0.5)·2·`bend_range`（默认 ±2）。
    /// **必须永远追加在末尾**——lane 的显示单位存的是枚举序号。
    semitone,
    /// **弯音行程**（0..127 半音，无符号，整数显示）：乐器级 `Instrument.bend_range`。
    semitone_range,

    pub fn label(u: Unit) []const u8 {
        return switch (u) {
            .percent => "百分比",
            .midi => "MIDI",
            .bpm => "BPM",
            .pan => "PAN",
            .semitone => "半音",
            .semitone_range => "行程（半音）",
        };
    }
};

/// **带符号半音显示**（0 = 不弯）：`range` = 行程（半音，默认 2 / 内置合成器可调）
pub fn formatSemitone(v: f32, range: f32, buf: []u8) []const u8 {
    const vc = std.math.clamp(v, 0.0, 1.0);
    const semi = (vc - 0.5) * 2.0 * @max(0.0, range);
    const sign: []const u8 = if (semi >= 0) "+" else "";
    return std.fmt.bufPrint(buf, "{s}{d:.2}", .{ sign, semi }) catch "";
}

/// 半音文本 → 归一化位置（0.5 = 不弯）
pub fn parseSemitone(text_in: []const u8, range: f32) ?f32 {
    const text = std.mem.trim(u8, text_in, " ");
    if (text.len == 0) return null;
    const x = std.fmt.parseFloat(f32, text) catch return null;
    const r = @max(0.0, range);
    if (r <= 0.0) return 0.5; // 行程 0：怎么写都不弯
    return std.math.clamp(0.5 + x / (2.0 * r), 0.0, 1.0);
}

/// 归一化值 → 显示字符串（`buf` 由调用方给）
pub fn formatValue(u: Unit, v: f32, buf: []u8) []const u8 {
    const vc = std.math.clamp(v, 0.0, 1.0);
    return switch (u) {
        .percent => std.fmt.bufPrint(buf, "{d}", .{@as(i32, @intFromFloat(@round(vc * 100.0)))}) catch "",
        .midi => std.fmt.bufPrint(buf, "{d}", .{@as(i32, @intFromFloat(@round(vc * 127.0)))}) catch "",
        .bpm => std.fmt.bufPrint(buf, "{d}", .{@as(i32, @intFromFloat(@round(Target.bpmFromNorm(vc))))}) catch "",
        .pan => blk: {
            // **0..1，两位小数**（0.50 = 居中）——全项目一个声像域，不再用 L/R 百分比
            break :blk std.fmt.bufPrint(buf, "{d:.2}", .{vc}) catch "";
        },
        .semitone => blk: {
            // **带符号半音**（无上下文时按默认行程 ±2 换算；
            // 参数表的音高行走 `formatSemitone(v, 乐器行程)`，行程 0..127）
            break :blk formatSemitone(vc, @import("model.zig").bend_range_default, buf);
        },
        .semitone_range => blk: {
            // 行程本身：0..127 半音。**整数就不带小数，有小数才显小数**（和 BPM 推子同款）：
            // 拖是 8px/半音的整数步进，右键“输入值”可以给 2.5；存多少就显示多少。
            const semis = vc * @import("model.zig").bend_range_max;
            const q = @round(semis);
            if (@abs(semis - q) < 0.05) break :blk std.fmt.bufPrint(buf, "{d}", .{@as(i32, @intFromFloat(q))}) catch "";
            break :blk std.fmt.bufPrint(buf, "{d:.1}", .{semis}) catch "";
        },
    };
}

/// 显示字符串 → 归一化值（键入用）。解析失败返回 null。
pub fn parseValue(u: Unit, text_in: []const u8) ?f32 {
    const text = std.mem.trim(u8, text_in, " ");
    if (text.len == 0) return null;
    switch (u) {
        .percent => {
            const x = std.fmt.parseFloat(f32, text) catch return null;
            return std.math.clamp(x / 100.0, 0.0, 1.0);
        },
        .midi => {
            const x = std.fmt.parseFloat(f32, text) catch return null;
            return std.math.clamp(x / 127.0, 0.0, 1.0);
        },
        .bpm => {
            const x = std.fmt.parseFloat(f32, text) catch return null;
            return std.math.clamp((x - 20.0) / 979.0, 0.0, 1.0);
        },
        .pan => {
            // 0..1 浮点（0.5 = 居中）；**不再接受 L/R/C 别名**（用户拍板：只留一个声像域）
            const x = std.fmt.parseFloat(f32, text) catch return null;
            return std.math.clamp(x, 0.0, 1.0);
        },
        .semitone => {
            // 带符号半音（如 -1.5 / +2）；无上下文时按默认行程 ±2
            return parseSemitone(text, @import("model.zig").bend_range_default);
        },
        .semitone_range => {
            // 行程：0..127 半音（接受小数，内部存 f32；UI 显示取整）
            const x = std.fmt.parseFloat(f32, text) catch return null;
            return std.math.clamp(x / @import("model.zig").bend_range_max, 0.0, 1.0);
        },
    }
}

/// **dB 文本 ↔ 推子位置**（不是显示单位！dB 已从单位循环/存档单位里删除，
/// 但仍保留为**推子文本输入**的写法：用户可以直接输 `-7`）。
/// 映射 = 音量推子锥度：位置 0.75 = 0 dB、顶部 1.0 = +5 dB（`audio.faderGain`）。
pub fn formatDb(v: f32, buf: []u8) []const u8 {
    const vc = std.math.clamp(v, 0.0, 1.0);
    if (vc <= 0.0005) return "静音"; // 约 −∞ dB
    const db = 40.0 * std.math.log10(vc / 0.75);
    // ≤ −60 dB 就叫静音（与 `parseDb` 的“≤−60 = 0”对称，否则会显示−120.0 却听着是静音）
    if (db <= -59.95) return "静音";
    return std.fmt.bufPrint(buf, "{d:.1}", .{std.math.clamp(db, -60.0, 6.0)}) catch "";
}

pub fn parseDb(text_in: []const u8) ?f32 {
    const text = std.mem.trim(u8, text_in, " ");
    if (text.len == 0) return null;
    const x = std.fmt.parseFloat(f32, text) catch return null;
    if (x <= -60.0) return 0.0; // −60 dB 及以下 = 静音（用户拍板）
    // 与 `formatDb` 同式（推子锥度：位置 = 0.75 · 10^(dB/40)，+5 dB 封顶）
    return std.math.clamp(0.75 * std.math.pow(f32, 10.0, x / 40.0), 0.0, 1.0);
}

/// 该 lane 可作为显示单位循环切换的单位（按目标种类过滤：BPM 曲线不出现 PAN 等）
pub fn unitCycle(lane: *const Lane, out: *[4]Unit) []const Unit {
    var n: usize = 0;
    out[n] = .percent;
    n += 1;
    switch (lane.target.kind) {
        .mixer_pan, .inst_pan => {
            // 声像类：附带 MIDI（CC10 原生单位）与 PAN
            out[n] = .midi;
            n += 1;
            out[n] = .pan;
            n += 1;
        },
        else => {
            // 只有百分比 ↔ MIDI（**dB 已从循环里去掉**，用户拍板：对 0..1 的深度曲线没意义）。
            // 枚举/存档字段**不动**：旧工程里选过 dB 的曲线仍能正确显示，点一下单位按钮即可换走。
            out[n] = .midi;
            n += 1;
        },
        .pitch_bend => {
            // 弯音类：**默认就是半音**（PAN/dB 对它没意义）
            out[n] = .semitone;
            n += 1;
        },
        .inst_bend_range => {
            // 行程类：默认显示为半音整数（0..127）
            out[n] = .semitone_range;
            n += 1;
        },
    }
    return out[0..n];
}

/// 切到下一个可用单位
pub fn cycleUnit(lane: *Lane) void {
    var buf: [4]Unit = undefined;
    const list = unitCycle(lane, &buf);
    // 当前单位不在可选列表里（旧档存过 dB）→ 回到第一个（百分比）
    var next: usize = 0;
    for (list, 0..) |u, i| {
        if (u == lane.display_unit) {
            next = (i + 1) % list.len;
            break;
        }
    }
    lane.display_unit = list[next];
}

/// **行头列顶部两行**（两个编辑区共用）：
/// 第 1 行 = 单位按钮（点击循环切换），第 2 行 = 当前数值（未来可点击键入）。
/// 返回本帧数值行的矩形（x, y, w, h），供调用方做“点击键入”的命中判断。
pub fn drawValueHeader(ui: *Ui, lane: *Lane, x: i32, y: i32, header_w: i32) HeaderHit {
    const row_h: i32 = 18;
    const bx = x + 2;
    const bw = header_w - 3;
    var unit_changed = false;
    // 第 1 行：单位按钮（整行宽；点击循环切换）
    {
        const ubtn_y = y + 2;
        const hovered = util.inRect(ui.mouse_x, ui.mouse_y, bx, ubtn_y, bw, row_h - 2);
        if (hovered) ui.renderer.fillRect(bx, ubtn_y, bw, row_h - 2, ui.theme.toolbar);
        var ubuf: [20]u8 = undefined;
        const ut = std.fmt.bufPrint(&ubuf, "单位：{s}", .{Unit.label(lane.display_unit)}) catch "";
        ui.labelClipped(ut, bx + 2, ubtn_y + 2, bw - 4, if (hovered) ui.theme.accent else ui.theme.text);
        if (hovered and ui.mouse_pressed) {
            cycleUnit(lane);
            unit_changed = true;
        }
    }
    // 第 2 行：数值（**点击 → 键入**；调用方负责弹输入框）
    const val = Rect{ .x = bx, .y = y + 2 + row_h, .w = bw, .h = row_h - 2 };
    const v_hovered = util.inRect(ui.mouse_x, ui.mouse_y, val.x, val.y, val.w, val.h);
    if (v_hovered) ui.renderer.fillRect(val.x, val.y, val.w, val.h, ui.theme.toolbar);
    var rbuf: [24]u8 = undefined;
    var vbuf: [32]u8 = undefined;
    const vt = std.fmt.bufPrint(&vbuf, "值：{s}", .{activeReadout(lane, &rbuf) orelse "—"}) catch "—";
    ui.labelClipped(vt, val.x + 2, val.y + 2, val.w - 4, if (v_hovered) ui.theme.accent else ui.theme.text);
    const clicked = v_hovered and ui.mouse_pressed and lane.sel_idx != null;
    return .{ .value_clicked = clicked, .rect = val, .unit_changed = unit_changed };
}

/// **正在调整 / 悬停的点的读数**（行头列顶部固定行显示）。`null` = 当前没有可读的点。
/// 拖动中优先；其次悬停；都没有返回 null（调用方显示“—”）。
pub fn activeReadout(lane: *const Lane, buf: []u8) ?[]const u8 {
    var kind: DragKind = .none;
    var idx: usize = 0;
    if (lane.drag_kind != .none) {
        kind = lane.drag_kind;
        idx = lane.drag_idx;
    } else if (lane.sel_idx) |si| {
        kind = .anchor;
        idx = si;
    } else if (lane.hover_kind != .none) {
        kind = lane.hover_kind;
        idx = lane.hover_idx;
    }
    if (kind == .none) return null;
    const ps = lane.points.items;
    if (idx >= ps.len) return null;
    return switch (kind) {
        .anchor => formatValue(lane.display_unit, ps[idx].value, buf),
        .curve => blk: {
            if (idx + 1 >= ps.len) break :blk null;
            const pct: i32 = @intFromFloat(@round(ps[idx].curve * 100.0));
            break :blk std.fmt.bufPrint(buf, "曲率 {d}%", .{pct}) catch null;
        },
        .none => null,
    };
}

// ─────────────────────── 编辑器外壳（两个编辑区共用） ───────────────────────

/// 编辑器外壳的几何参数。**钢琴窗底部编辑区与播放列表自动化区都用这一份**，
/// 于是“底色/网格/分隔线/游标/行头列列表”只有一处实现（曾经两边各写一份，
/// 反复出现 1–3px 对不齐、横线缺失、游标被盖等问题）。
pub const Shell = struct {
    /// 面板块（含行头列）：与钢琴窗 `x+1, w-2` / 播放列表 `main_x, panel_w` 对应
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    /// 网格区左沿（行头列右沿）
    lane_x: i32,
    /// **内容**步宽（未乘 zoom；由本函数统一乘——调用方只给内容坐标，避免“有的地方乘了有的没乘”）
    step_w: f32,
    zoom: f32,
    /// **内容**滚动步数（未乘 zoom）
    scroll_x: i32,
    bar_steps: i32,
    beat_steps: i32,
    snap_steps: i32,
    /// 三层的**最小屏上间距**（设置项「网格最小间距」；细 → 粗，见 `drawTimelineGrid`）
    /// **必填**（不设默认值）：每个调用方都要显式传 `app.grid_min_px_*`
    g_snap: f32,
    g_beat: f32,
    g_bar: f32,
    /// 播放游标（步；null = 不画）
    cursor_step: ?f32,
    playing: bool,
};

/// 画外壳：底色 + 顶线 + 行头列分隔线 + 竖向网格（小节/拍/吸附格）+ 可选播放游标。
/// **横向值参考线不在这里**：它依赖“值 → 像素”的映射（力度柱条 / 包络线性），归内容层。
pub fn drawShell(ui: *Ui, sh: Shell) void {
    const r = &ui.renderer;
    if (sh.w <= 4 or sh.h <= 4) return;
    r.fillRect(sh.x, sh.y, sh.w, sh.h, ui.theme.bg);
    r.hline(sh.x, sh.y, sh.w, ui.theme.panel_border);
    r.vline(sh.lane_x, sh.y, sh.h, ui.theme.panel_border);

    const grid_w = @max(1, sh.x + sh.w - sh.lane_x);
    const step_ws: f32 = sh.step_w * sh.zoom; // 屏上步宽
    const scroll_s: f32 = @as(f32, @floatFromInt(sh.scroll_x)) * sh.zoom; // 屏上滚动
    {
        const saved = r.pushClip(sh.lane_x, sh.y, grid_w, sh.h);
        defer r.popClip(saved);
        // 竖向网格：与音符区/播放列表**同一个函数**、**同样的内容坐标参数**
        util.drawTimelineGrid(
            r,
            &ui.theme,
            sh.lane_x,
            grid_w,
            sh.y,
            sh.h,
            sh.lane_x,
            sh.scroll_x,
            sh.zoom,
            sh.step_w,
            sh.bar_steps,
            @max(1, sh.beat_steps),
            sh.snap_steps,
            sh.g_snap,
            sh.g_beat,
            sh.g_bar,
        );
        // 播放游标：与音符区/标尺**同一映射**（只画竖线，不带标尺倒三角）
        if (sh.cursor_step) |cs| {
            const cx = sh.lane_x + @as(i32, @intFromFloat(cs * step_ws - scroll_s));
            if (cx >= sh.lane_x and cx < sh.lane_x + grid_w) {
                r.vline(cx, sh.y, sh.h, if (sh.playing) ui.theme.cursor_play else ui.theme.cursor_idle);
            }
        }
    }
}

/// 行头列 lane 列表的一项
pub const ListEntry = struct {
    text: []const u8,
    active: bool,
    /// 二级弱化（如：**没被任何参数链接的曲线**）——用 `text_dim` 而非正常白字
    dimmed: bool = false,
};

/// 列表命中结果：`index` = 左键点中；`right` = 右键点中；`dbl` = 双击
pub const ListHit = struct { index: ?usize = null, right: ?usize = null, dbl: ?usize = null };

/// 在行头列画 **lane 列表**（每行 18px、选中高亮、**榨满行头列**、**可滚动 + 右侧细滚动条**）。
/// `scroll` = 顶部跳过的行数（调用方持有；本函数负责轮盘滚动与钳制）。
/// 返回被点中的**绝对下标**（`scroll + 可见行号`）。
/// 点击型动作：**不认领 `active_id`**（认领了就必须有人清，否则会卡死标题栏 ×）。
pub fn drawList(ui: *Ui, x: i32, y: i32, h: i32, header_w: i32, top_row: i32, scroll: *i32, entries: []const ListEntry) ListHit {
    const row_h: i32 = 18;
    const bx = x + 2;
    const bw = header_w - 3;
    const list_y = y + 4 + top_row;
    const list_h = @max(row_h, y + h - list_y);
    const view_rows: i32 = @max(1, @divTrunc(list_h, row_h));
    const content_rows: i32 = @intCast(entries.len);
    const max_scroll: i32 = @max(0, content_rows - view_rows);
    // 轮盘滚动（鼠标在本列内才吃；吃完清零 wheel，防下层再滚）
    if (util.inRect(ui.mouse_x, ui.mouse_y, bx - 1, list_y, bw + 1, list_h) and ui.wheel != 0 and max_scroll > 0) {
        scroll.* = std.math.clamp(scroll.* - ui.wheel, 0, max_scroll);
        ui.wheel = 0;
    }
    scroll.* = std.math.clamp(scroll.*, 0, max_scroll);

    var hit = ListHit{};
    // 滚动条占位：有滚动条时行命中/绘制都让出 7px（否则点滚动条会同时选中下面的行）
    const row_w: i32 = bw + 1 - (if (max_scroll > 0) @as(i32, 7) else 0);
    var i: usize = @intCast(scroll.*);
    var by = list_y;
    while (i < entries.len and by + row_h <= list_y + list_h) : (i += 1) {
        const it = entries[i];
        const hovered = util.inRect(ui.mouse_x, ui.mouse_y, bx - 1, by, row_w, row_h);
        if (it.active) ui.renderer.fillRect(bx - 1, by, bw + 1, row_h - 1, ui.theme.toolbar);
        const col: r_mod.Color = if (it.active) ui.theme.accent else if (it.dimmed) ui.theme.text_dim else ui.theme.text;
        // 曲线名**存得多、显不了那么多** → 中段省略（头…尾）
        ui.labelMiddle(it.text, bx + 2, by + 2, bw - 3, col);
        if (hovered) {
            if (ui.mouse_pressed) hit.index = i;
            if (ui.mouse_double) hit.dbl = i;
            if (ui.mouse_right_pressed) hit.right = i;
        }
        by += row_h;
    }
    // 右侧细滚动条（与乐器/调音台同款 5px）
    if (content_rows > view_rows) {
        // 滚动量存的是**行**，滚动条用像素 → 转一下（拖动/点轨道都能用）
        var spx: i32 = scroll.* * row_h;
        _ = ui.scrollbarV(Ui.idOf("param_list_scroll", 0), x + header_w - 6, list_y, 5, list_h, &spx, content_rows * row_h, list_h);
        scroll.* = std.math.clamp(@divTrunc(spx, row_h), 0, content_rows - view_rows);
    }
    return hit;
}

// ─────────────────── 下方编辑面板的统一布局（播放列表 / 钢琴窗共用） ───────────────────

/// 面板布局结果
pub const PanelLayout = struct {
    /// 编辑面板高度（不含分割条）
    panel_h: i32,
    /// 面板上方内容区（轨道 / 音符）可用高度
    content_h: i32,
    /// 分割条 y
    split_y: i32,
    /// 面板顶（= split_y + splitter_h）
    panel_y: i32,
    /// 面板高度上限（内容区一半）
    max_h: i32,
};

/// 计算“下方编辑面板”的布局。**播放列表与钢琴窗走同一份数学**，
/// 于是两者位置/上限/最小高度/分割条行为完全一致（它们本来就是同一块窗口区域、互斥显示）。
/// - `content_top`：内容区顶（扣掉标题栏与两行标尺之后）
/// - `bottom`：内容区底（= 窗口底）
pub fn layoutPanel(content_top: i32, bottom: i32, splitter_h: i32, want_h: i32, min_h: i32) PanelLayout {
    const content_all = @max(1, bottom - content_top);
    // 上限 = 内容区 **80%**（用户拍板），但仍要给上方内容区留 ≥48px
    const cap80: i32 = @divTrunc(content_all * 8, 10);
    const max_h: i32 = @max(min_h, @min(cap80, content_all - splitter_h - 48));
    const panel_h: i32 = std.math.clamp(want_h, min_h, max_h);
    const split_y: i32 = bottom - panel_h - splitter_h;
    return .{
        .panel_h = panel_h,
        .content_h = @max(48, content_all - panel_h - splitter_h),
        .split_y = split_y,
        .panel_y = split_y + splitter_h,
        .max_h = max_h,
    };
}

test "unit: 归一化 ↔ 显示 往返稳定（dB 有舍入，其余精确）" {
    var buf: [24]u8 = undefined;

    // %
    try std.testing.expectEqualStrings("50", formatValue(.percent, 0.5, &buf));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), parseValue(.percent, "50").?, 1e-6);
    try std.testing.expectEqual(@as(?f32, 1.0), parseValue(.percent, "999")); // 钳制
    try std.testing.expectEqual(@as(?f32, null), parseValue(.percent, "abc"));

    // MIDI
    const midi_v: f32 = 64.0 / 127.0;
    try std.testing.expectEqualStrings("64", formatValue(.midi, midi_v, &buf));
    try std.testing.expectApproxEqAbs(midi_v, parseValue(.midi, "64").?, 1e-6);

    // dB：**推子锥度**（位置 0.75 = 0 dB，顶部 1.0 = +5.0）；−60dB 及以下 = 静音（用户拍板）
    // 注：dB 已从“显示单位”里删除（v13），文本换算走独立的 `formatDb`/`parseDb`
    try std.testing.expectEqualStrings("-7.0", formatDb(0.5, &buf));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), parseDb("-7.0").?, 0.01);
    try std.testing.expectEqualStrings("0.0", formatDb(0.75, &buf));
    try std.testing.expectEqualStrings("5.0", formatDb(1.0, &buf));
    try std.testing.expectEqualStrings("静音", formatDb(0.0, &buf));
    try std.testing.expectEqual(@as(?f32, 0.0), parseDb("-60"));
    try std.testing.expectEqual(@as(?f32, 0.0), parseDb("-80"));

    // **单位枚举序号**（存档里存序号，v13 删了 `db` 后整体前移）—— 碎线测试：
    try std.testing.expectEqual(@as(u8, 0), @backingInt(Unit.percent));
    try std.testing.expectEqual(@as(u8, 1), @backingInt(Unit.midi));
    try std.testing.expectEqual(@as(u8, 2), @backingInt(Unit.bpm));
    try std.testing.expectEqual(@as(u8, 3), @backingInt(Unit.pan));
    try std.testing.expectEqual(@as(u8, 4), @backingInt(Unit.semitone));
    try std.testing.expectEqual(@as(u8, 5), @backingInt(Unit.semitone_range));
    // （旧档序号 → 新序号的迁移在 `persist.zig` 自己的测试里验）

    // BPM：`model.bpm_min`–`model.bpm_max`（归一化 ↔ 真实 BPM 用 `Target` 的那一套）
    const bpm_v: f32 = Target.normFromBpm(120.0);
    try std.testing.expectEqualStrings("120", formatValue(.bpm, bpm_v, &buf));
    try std.testing.expectApproxEqAbs(120.0, Target.bpmFromNorm(bpm_v), 1e-3);

    // 声像：**0..1 两位小数**（0.50 = 居中）；不再接受 L/R/C 别名
    // 声像：**0..1 两位小数**（0.50 = 居中）；不再接受 L/R/C 别名
    try std.testing.expectEqualStrings("0.50", formatValue(.pan, 0.5, &buf));
    try std.testing.expectEqualStrings("0.34", formatValue(.pan, 0.34, &buf));
    try std.testing.expectApproxEqAbs(@as(f32, 0.34), parseValue(.pan, "0.34").?, 1e-6);
    try std.testing.expectEqual(@as(?f32, 1.0), parseValue(.pan, "9")); // 钳制
    try std.testing.expectEqual(@as(?f32, null), parseValue(.pan, "C")); // 旧别名已废
    // 单位循环：按目标种类过滤（普通参数 = 百分比 ↔ MIDI；dB 已从循环里去掉）
    var lane = Lane{ .target = .{ .kind = .mixer_vol, .uid = 1 } };
    var cyc: [4]Unit = undefined;
    try std.testing.expectEqual(@as(usize, 2), unitCycle(&lane, &cyc).len);
    lane.display_unit = .percent;
    cycleUnit(&lane);
    try std.testing.expectEqual(Unit.midi, lane.display_unit);
    cycleUnit(&lane);
    try std.testing.expectEqual(Unit.percent, lane.display_unit); // 回环
    // 旧工程里存过 dB 的：v13 读档时已迁成百分比（迁移表见 `persist.remapDisplayUnitLegacy`），
    // 这里只能验“单位不在循环里也不崩”：手动设一个列表外的单位 → 回落第一项。
    lane.display_unit = .semitone;
    cycleUnit(&lane);
    try std.testing.expectEqual(Unit.percent, lane.display_unit);
}

/// **横向值参考线**（两个编辑区共用）：把值域 0..1 **等分 8 份**，
/// 中线（50%）用 `grid_bar`、四分之一线（25%/75%）用 `grid_beat`、其余用 `grid_snap`。
///
/// 以前这里按 **CC 值 0..127 的 8 的倍数** 画，于是 vv=64 落在 **50.394%**，
/// 和“真正的 50% 中线”是两条线——面板一高就差出 2~3px（用户实测“网格中线比曲线中线高几像素”）。
/// 现在只有一套等分，中线**只会被画一次**。
pub fn drawValueGrid(ui: *Ui, r: Rect, dense: bool) void {
    if (r.h < 8) return;
    const usable: f32 = @floatFromInt(r.h);
    var k: i32 = 1;
    while (k < 8) : (k += 1) {
        const t: f32 = @as(f32, @floatFromInt(k)) / 8.0;
        const vy = r.y + @as(i32, @intFromFloat((1.0 - t) * usable));
        const col = if (k == 4)
            ui.theme.grid_bar // 正中心（= 50%）
        else if (k == 2 or k == 6)
            ui.theme.grid_beat // 25% / 75%
        else if (dense)
            ui.theme.grid_snap // 12.5% / 37.5% / 62.5% / 87.5%
        else
            continue;
        ui.renderer.hline(r.x, vy, r.w, col);
    }
}

test "lane: 点数上限 = 音频快照容量（超出被拒绝，UI/音频不分叉）" {
    const a = std.testing.allocator;
    var lane = Lane{};
    defer lane.deinit(a);
    var k: usize = 0;
    while (k < Lane.max_points) : (k += 1) _ = lane.insertPoint(a, @intCast(k * 2), 0.5);
    try std.testing.expectEqual(Lane.max_points, lane.points.items.len);
    // 第 65 个点：**拒绝**（音频侧只取前 64 个 → 允许多余的点就会“UI 画得细、听起来截断”）
    _ = lane.insertPoint(a, @intCast(Lane.max_points * 2), 0.9);
    try std.testing.expectEqual(Lane.max_points, lane.points.items.len);
    // 同 step 同值仍返回既有下标（重复点不报错）
    _ = lane.insertPoint(a, 0, 0.5);
    try std.testing.expectEqual(Lane.max_points, lane.points.items.len);
}

test "lane: 曲线名——**按码点截断**（32 字节 = 10 汉字），自动命名不再切出非法 UTF-8" {
    var lane = Lane{ .id = 7 };
    var nb: [24]u8 = undefined;

    // ① 默认自动命名：“减法合成器 · 音量” = 25 字节 —— 旧 24 字节缓冲会在最后一个字中间切开
    lane.setName("减法合成器 · 音量");
    try std.testing.expect(std.unicode.utf8ValidateSlice(lane.name(&nb)));
    try std.testing.expectEqualStrings("减法合成器 · 音量", lane.name(&nb));

    // ② 11 个汉字（33 字节）→ 截到 10 个（30 字节），仍然合法 UTF-8
    lane.setName("一二三四五六七八九十一");
    try std.testing.expectEqual(@as(u8, 30), lane.name_len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(lane.name(&nb)));
    try std.testing.expectEqualStrings("一二三四五六七八九十", lane.name(&nb));

    // ③ 刚好 32 字节的 ASCII 全收
    lane.setName("0123456789012345678901234567890A");
    try std.testing.expectEqual(@as(u8, 32), lane.name_len);

    // ④ 空名 → 回退显示 “曲线N”
    lane.setName("");
    try std.testing.expectEqualStrings("曲线7", lane.name(&nb));
}

test "lane: 锚点 x 与竖向网格线**逐像素重合**（任意缩放/滚动）" {
    const step_px: f32 = 8.0;
    const lane_x: i32 = 100;
    const zooms = [_]f32{ 0.5, 1.0, 1.5, 2.0, 3.7 };
    const scrolls = [_]i32{ 0, 7, 96, 1000, 4321 };
    for (zooms) |z| {
        const ws = step_px * z; // 屏上步宽（与 `drawTimelineGrid` 同式）
        for (scrolls) |sc| {
            const scroll_s: f32 = @as(f32, @floatFromInt(sc)) * z; // 屏上滚动（精确）
            var step: i32 = 0;
            while (step < 400) : (step += 1) {
                const grid_x = lane_x + @as(i32, @intFromFloat(@as(f32, @floatFromInt(step)) * ws - scroll_s));
                const pt_x = xOf(@floatFromInt(step), lane_x, step_px, z, scroll_s);
                try std.testing.expectEqual(grid_x, pt_x);
                try std.testing.expectEqual(step, stepOfX(pt_x, lane_x, step_px, z, scroll_s));
            }
        }
    }
}

test "lane: 拖动到面板外可达 0% / 100%（抓取偏移为负时也能到顶）" {
    // 模拟：面板 y=100 h=200 → 值域 [100, 300] 的屏幕区间
    // 按下时鼠标在点中心**上方** 3px（→ 抓取偏移为负），一路往上拖到面板外 50px
    const y: i32 = 100;
    const h: i32 = 200;
    const grab_value: f32 = 0.5 - valueOfY(y + h / 2 - 3, y, h); // 负值
    try std.testing.expect(grab_value < 0);

    // 旧写法（先夹紧再叠加）到不了 1.0：
    const old_way = std.math.clamp(std.math.clamp(valueOfY(y - 50, y, h), 0.0, 1.0) + grab_value, 0.0, 1.0);
    try std.testing.expect(old_way < 1.0);

    // 新写法（raw 再夹紧一次）到顶：
    const new_way = std.math.clamp(valueOfYRaw(y - 50, y, h) + grab_value, 0.0, 1.0);
    try std.testing.expectEqual(@as(f32, 1.0), new_way);

    // 反向：拖到面板下方 50px → 0%
    const g2: f32 = 0.5 - valueOfY(y + h / 2 + 3, y, h); // 正值
    const bottom = std.math.clamp(valueOfYRaw(y + h + 50, y, h) + g2, 0.0, 1.0);
    try std.testing.expectEqual(@as(f32, 0.0), bottom);
}

test "view_lane: 双击加点后不松手继续拖动——新拐点直接跟手" {
    const a = std.testing.allocator;
    const Font = @import("font.zig").Font;
    var lane = Lane{ .interp = .linear };
    defer lane.deinit(a);
    var buf: [200 * 100]u32 = undefined;
    @memset(&buf, 0);
    var fb = r_mod.Framebuffer{ .pixels = &buf, .width = 200, .height = 100 };
    const fake_font: *Font = @ptrFromInt(@alignOf(Font));
    var ui = Ui.init(r_mod.Renderer.init(&fb), fake_font);
    const x: i32 = 10;
    const y: i32 = 10;
    const w: i32 = 180;
    const h: i32 = 80;
    const step_px: f32 = 8.0;

    // 第一帧：双击空白处加点（此时鼠标仍按住，等价于双击后的“不松手”）
    ui.mouse_x = x + 4 * @as(i32, @intFromFloat(step_px));
    ui.mouse_y = y + @divTrunc(h, 2);
    ui.mouse_down = true;
    ui.mouse_pressed = true;
    ui.mouse_double = true;
    const er1 = draw(&ui, &lane, x, y, w, h, step_px, 16, 0, 1.0, a);
    try std.testing.expectEqual(@as(usize, 1), lane.points.items.len);
    try std.testing.expect(er1.changed and er1.atomic);
    try std.testing.expectEqual(EditKind.add_point, er1.kind);
    try std.testing.expectEqual(@as(?usize, 0), lane.sel_idx);
    try std.testing.expectEqual(DragKind.anchor, lane.drag_kind);
    try std.testing.expectEqual(@as(usize, 0), lane.drag_idx);
    try std.testing.expectEqual(@as(u64, 7701), ui.active_id);
    try std.testing.expectEqual(@as(i32, 4), lane.points.items[0].step);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), lane.points.items[0].value, 1e-5);

    // 第二帧：按住鼠标继续拖动（不是新按下）→ 拐点应跟随鼠标移动
    ui.mouse_pressed = false;
    ui.mouse_double = false;
    ui.mouse_down = true;
    ui.mouse_x = x + 6 * @as(i32, @intFromFloat(step_px));
    ui.mouse_y = y + @divTrunc(h, 4);
    const er2 = draw(&ui, &lane, x, y, w, h, step_px, 16, 0, 1.0, a);
    try std.testing.expect(er2.changed and !er2.atomic);
    try std.testing.expectEqual(EditKind.move_point, er2.kind);
    try std.testing.expectEqual(@as(i32, 6), lane.points.items[0].step);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), lane.points.items[0].value, 1e-5);

    // 第三帧：松手 → 拖动状态与 active_id 正常清理
    ui.mouse_down = false;
    _ = draw(&ui, &lane, x, y, w, h, step_px, 16, 0, 1.0, a);
    try std.testing.expectEqual(DragKind.none, lane.drag_kind);
    try std.testing.expectEqual(@as(u64, 0), ui.active_id);
}

test "evalAt: 连续求值（小数步）——linear 段中点、smooth 鼓包、hold 阶跃" {
    const a = std.testing.allocator;
    var lane = Lane{ .interp = .linear };
    defer lane.deinit(a);
    _ = lane.insertPoint(a, 0, 0.0);
    _ = lane.insertPoint(a, 96, 1.0);

    // 整数步
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), lane.evalAt(@as(f32, 48)), 1e-5);
    // **小数步**（旧实现会先取整 → 台阶；现在连续）
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), lane.evalAt(@as(f32, 24)), 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1875), lane.evalAt(@as(f32, 18)), 1e-5);
    // 单调递增（任意两点之间不应有台阶平台）
    var prev = lane.evalAt(@as(f32, 0));
    var s: f32 = 0.5;
    while (s < 96.0) : (s += 0.5) {
        const v = lane.evalAt(s);
        try std.testing.expect(v >= prev - 1e-6);
        try std.testing.expect(v - prev < 0.02);
        prev = v;
    }

    // smooth：手柄抬到 0.9，conic 只弯到偏移的 75%（w=3）→ 中点 = 0.5 + 0.75×0.4 = 0.8
    lane.interp = .smooth;
    lane.points.items[0].curve = 0.4;
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), lane.evalAt(@as(f32, 48)), 5e-3);
    // hold：整段保持左值
    lane.interp = .hold;
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), lane.evalAt(@as(f32, 95.9)), 1e-5);
}

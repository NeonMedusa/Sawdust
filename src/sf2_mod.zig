//! SF2 调制器（`pmod` / `imod`）——**第 1 步：数据模型 + 曲线数学 + 默认表 + 合并**
//!
//! 规范依据：§7.4/§7.8（`sfModList` 10 字节记录）、§8.2（源编码）、§8.2.4（曲线）、
//! §8.4（默认 10 条）、§9.5.1（合并：imod 替换、pmod 相加）。
//!
//! 本文件只放**纯逻辑**（无 IO、无 arena），便于单测；解析/挂接在 `sf2.zig` 里。

const std = @import("std");

/// 曲线类型（§8.2 源编码的 bit 10..15）
pub const CurveType = enum(u6) {
    linear = 0,
    concave = 1,
    convex = 2,
    switch_ = 3,
    _,

    pub fn known(self: CurveType) bool {
        return @backingInt(self) <= 3;
    }
};

/// 解包 16-bit `sfModSrcOper`（§8.2）
pub const Src = struct {
    index: u7,
    is_cc: bool,
    /// D 位：false = 正向，true = 负向
    negative: bool,
    /// P 位：false = 单极，true = 双极
    bipolar: bool,
    curve: CurveType,

    pub fn decode(raw: u16) Src {
        return .{
            .index = @truncate(raw & 0x7F),
            .is_cc = (raw & 0x0080) != 0,
            .negative = (raw & 0x0100) != 0,
            .bipolar = (raw & 0x0200) != 0,
            .curve = @fromBackingInt(@intCast(@as(u6, @truncate(raw >> 10)))),
        };
    }
};

/// 基准凹原语 u∈[0,1] → [0,1]（左平右陡）。注意系数是 **−40/96**，不是 `1−x²`
fn concaveUnit(u: f32) f32 {
    if (u <= 0.0) return 0.0;
    if (u >= 1.0) return 1.0;
    return std.math.clamp(-(40.0 / 96.0) * std.math.log10(1.0 - u), 0.0, 1.0);
}

/// 基准凸原语 u∈[0,1] → [0,1]（左陡右平）
fn convexUnit(u: f32) f32 {
    if (u <= 0.0) return 0.0;
    if (u >= 1.0) return 1.0;
    return std.math.clamp(1.0 + (40.0 / 96.0) * std.math.log10(u), 0.0, 1.0);
}

/// §8.2.4 7-bit 调制源曲线（v∈0..127）
pub fn curve(t: CurveType, d: bool, p: bool, v_raw: u8) f32 {
    const v: u8 = @min(v_raw, 127);
    if (t == .switch_) {
        const hi = v >= 64;
        if (!p) return if (hi != d) 1.0 else 0.0;
        return if (hi != d) 1.0 else -1.0;
    }
    if (!p) {
        const u: f32 = if (!d)
            @as(f32, @floatFromInt(v)) / 127.0
        else
            @as(f32, @floatFromInt(127 - v)) / 127.0;
        return switch (t) {
            .linear => u,
            .concave => concaveUnit(u),
            .convex => convexUnit(u),
            else => 0.0,
        };
    }
    // 双极：64 为精确零点，右半区除 63（保证 v=127 → ±1）
    if (v == 64) return 0.0;
    const sign: f32 = if ((v > 64) != d) 1.0 else -1.0;
    const mag: f32 = if (v < 64)
        @as(f32, @floatFromInt(64 - v)) / 64.0
    else
        @as(f32, @floatFromInt(v - 64)) / 63.0;
    const shaped: f32 = switch (t) {
        .linear => mag,
        .concave => concaveUnit(mag),
        .convex => convexUnit(mag),
        else => 0.0,
    };
    return sign * shaped;
}

/// 一条调制器记录（`sfModList`，10 字节）
pub const Modulator = struct {
    src: u16,
    dest: u16,
    amount: i16,
    amt_src: u16,
    transform: u16,

    /// "相同"判据（§9.5.1 的四元组）
    pub fn sameKey(a: Modulator, b: Modulator) bool {
        return a.src == b.src and a.dest == b.dest and a.amt_src == b.amt_src and a.transform == b.transform;
    }

    /// 合并期过滤（§8.2.1/§8.2.4/§8.3）：不合法就忽略**整条**调制器。
    /// 为什么不在解析期就丢：`parseMods` 必须与原始记录 **1:1 对齐**，否则 `wModNdx`
    /// 切片会错位（丢一条就会把后面所有 zone 的调制器整体前移）。
    /// 注：`src == 0`（No Controller）是**合法源**（输出常量 1.0），不能当终止符。
    pub fn valid(self: Modulator) bool {
        if ((self.dest & 0x8000) != 0) return false; // 链接调制器
        if (!destOk(self.dest)) return false; // 目标必须是能调制的生成器
        if (self.transform != 0 and self.transform != 2) return false; // 只支持 Linear / Absolute
        const s = Src.decode(self.src);
        if (!s.curve.known()) return false;
        if (!s.is_cc and s.index == 127) return false; // Link 源不支持
        const a = Src.decode(self.amt_src);
        if (!a.curve.known()) return false;
        if (!a.is_cc and a.index == 127) return false;
        return true;
    }
};

/// 合法调制目标（§8.1.1：目标只能是能影响声音的生成器）。
///
/// 用**白名单**而不是“排除几个”：现在这些非法目标本来就会被 `sf2NoteOn` 的 `switch` 忽略，
/// 对声音**零影响**；但接 CC 通路后，非法 `imod` 若留在 `Program.mods` 里，会参与 §9.5.1 的
/// 四元组匹配（同键的 preset 调制器会与它“相加”），到时候就是真 bug 了。现在定死成本最低。
///
/// **放行**：§8.1.2 的音频参数类（`#5–#13`、`#15–#40` 除保留号）+ 采样偏移类
/// （`#0–#4`、`#12`、`#45`、`#50`；钢琴/鼓组真的用力度调 `#0` 裁音头）+ 调音类（`#51/#52`，
/// 用 `modEnv → coarseTune` 做音高扫频是真实写法）。
/// **拦掉**：结构类（`#41 instrument`、`#43 keyRange`、`#44 velRange`、`#46 keynum`、`#47 velocity`、
/// `#53 sampleID`、`#54 sampleModes`、`#57 exclusiveClass`、`#58 overridingRootKey`、`#60 endOper`）、
/// 保留/未定义号（`#14`、`#18–#20`、`#42`、`#49`、`#55`、`#59`）与超出 §8.1.2 表的编号。
fn destOk(dest: u16) bool {
    return switch (dest) {
        // 采样/循环偏移（含 coarse 版）
        0, 1, 2, 3, 4, 12, 45, 50 => true,
        // 音高/滤波/音量/包络/LFO/力度-键号缩放/衰减/发送/调音
        5, 6, 7, 8, 9, 10, 11, 13 => true,
        15, 16, 17 => true,
        21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32 => true,
        33, 34, 35, 36, 37, 38, 39, 40 => true,
        48, 51, 52, 56 => true,
        else => false,
    };
}

/// **力度→振幅曲线**开关（源码常量）：
/// - `true`  = 规范凹曲线（§8.4.1 concave，默认调制器 #48 amount = 960 cB）→ 振幅 ∝ (v/127)²
/// - `false` = 线性振幅 → 等价于把 amount 改成 **480 cB**（因为 480 × 凹曲线 = −200·log10(v/127)）
pub const velocity_squared: bool = true;

/// **力度→滤波截止**（§8.4.2 默认调制器）开关：`false` 时把默认 #8 的 amount 置 0（关闭）。
pub const vel_to_fc: bool = true;

/// §8.4 默认 10 条（**已修正规范印刷错误**：§8.4.5 的 CC7 = `0x0587`、§8.4.6 的目标 = Pan #17）。
/// 源里用到 CC / 通道压力的条目暂时**不会被求值**（我们还没有 CC 通路），但它们必须存在，
/// 否则字体的 `imod` 无法用"同键"把它们替换掉。
pub const default_modulators = [_]Modulator{
    // 1) 力度 → 初始衰减（960 cB，concave，负向单极）；线性模式用 480 cB 等价实现
    .{ .src = 0x0502, .dest = 48, .amount = if (velocity_squared) 960 else 480, .amt_src = 0, .transform = 0 },
    // 2) 力度 → 滤波截止（−2400 音分，linear，负向单极）；关闭时 amount = 0
    .{ .src = 0x0102, .dest = 8, .amount = if (vel_to_fc) -2400 else 0, .amt_src = 0, .transform = 0 },
    // 3) 通道压力 → 颤音深度（50 音分）
    .{ .src = 0x000D, .dest = 6, .amount = 50, .amt_src = 0, .transform = 0 },
    // 4) CC1 → 颤音深度（50 音分）
    .{ .src = 0x0081, .dest = 6, .amount = 50, .amt_src = 0, .transform = 0 },
    // 5) CC7 → 初始衰减（960 cB）
    .{ .src = 0x0587, .dest = 48, .amount = 960, .amt_src = 0, .transform = 0 },
    // 6) CC10 → 声像（1000 = 0.1% 单位）
    .{ .src = 0x028A, .dest = 17, .amount = 1000, .amt_src = 0, .transform = 0 },
    // 7) CC11 → 初始衰减（960 cB）
    .{ .src = 0x058B, .dest = 48, .amount = 960, .amt_src = 0, .transform = 0 },
    // 8) CC91 → 混响发送（200）
    .{ .src = 0x00DB, .dest = 16, .amount = 200, .amt_src = 0, .transform = 0 },
    // 9) CC93 → 合唱发送（200）
    .{ .src = 0x00DD, .dest = 15, .amount = 200, .amt_src = 0, .transform = 0 },
    // 10) 弯音轮 → 音高（12700 音分；副源 = RPN0 灵敏度）。音高由宿主弯音通路处理，这里保留占位。
    .{ .src = 0x020E, .dest = 0x8000, .amount = 12700, .amt_src = 0x0010, .transform = 0 },
};

// ───────────────────────── 合并（§9.5.1）─────────────────────────

/// 把 `extra` 合进 `list`：
/// - 与已有条目**同键** → `replace = true` 时替换（imod），否则 `amount` 相加（pmod）
/// - 不同键 → 追加
pub fn mergeInto(
    list: *std.ArrayListUnmanaged(Modulator),
    alloc: std.mem.Allocator,
    extra: []const Modulator,
    replace: bool,
) !void {
    for (extra) |m| {
        // 过滤放在**合并期**：`wModNdx` 是对原始 `imod`/`pmod` 记录数组的下标，
        // 若在解析期就丢掉非法条目，后面所有 zone 的切片会整体左移、张冠李戴。
        if (!m.valid()) continue;
        if (m.src == 0 and m.dest == 0 and m.amount == 0) continue; // 表尾全零终止记录
        var hit = false;
        for (list.items) |*e| {
            if (!Modulator.sameKey(e.*, m)) continue;
            if (replace) {
                e.amount = m.amount;
            } else {
                e.amount = @intCast(std.math.clamp(@as(i32, e.amount) + @as(i32, m.amount), -32768, 32767));
            }
            hit = true;
            break;
        }
        if (!hit) try list.append(alloc, m);
    }
}

// ───────────────────────── 单测 ─────────────────────────

const expectApprox = std.testing.expectApproxEqAbs;

test "sf2mod: 曲线表（对照 §8.2.4 手算值）" {
    // Concave 单极正向
    try expectApprox(@as(f32, 0.0), curve(.concave, false, false, 0), 1e-4);
    try expectApprox(@as(f32, 0.0014), curve(.concave, false, false, 1), 1e-4);
    try expectApprox(@as(f32, 0.1240), curve(.concave, false, false, 63), 1e-3);
    try expectApprox(@as(f32, 0.1269), curve(.concave, false, false, 64), 1e-3);
    try expectApprox(@as(f32, 0.8766), curve(.concave, false, false, 126), 1e-3);
    try expectApprox(@as(f32, 1.0), curve(.concave, false, false, 127), 1e-4);
    // Concave 单极负向
    try expectApprox(@as(f32, 1.0), curve(.concave, true, false, 0), 1e-4);
    try expectApprox(@as(f32, 0.8766), curve(.concave, true, false, 1), 1e-3);
    try expectApprox(@as(f32, 0.0), curve(.concave, true, false, 127), 1e-4);
    // Convex 单极正向
    try expectApprox(@as(f32, 0.1234), curve(.convex, false, false, 1), 1e-3);
    try expectApprox(@as(f32, 0.8731), curve(.convex, false, false, 63), 1e-3);
    // Concave 双极正向（64 为零点）
    try expectApprox(@as(f32, -1.0), curve(.concave, false, true, 0), 1e-4);
    try expectApprox(@as(f32, -0.7526), curve(.concave, false, true, 1), 1e-3);
    try expectApprox(@as(f32, 0.0), curve(.concave, false, true, 64), 1e-6);
    try expectApprox(@as(f32, 0.7497), curve(.concave, false, true, 126), 1e-3);
    try expectApprox(@as(f32, 1.0), curve(.concave, false, true, 127), 1e-4);
    // Linear 单极/双极
    try expectApprox(@as(f32, 0.0), curve(.linear, false, false, 0), 1e-6);
    try expectApprox(@as(f32, 64.0 / 127.0), curve(.linear, false, false, 64), 1e-6);
    try expectApprox(@as(f32, 1.0), curve(.linear, false, false, 127), 1e-6);
    try expectApprox(@as(f32, 0.0), curve(.linear, false, true, 64), 1e-6);
    // Switch：分界 64
    try expectApprox(@as(f32, 0.0), curve(.switch_, false, false, 63), 1e-6);
    try expectApprox(@as(f32, 1.0), curve(.switch_, false, false, 64), 1e-6);
    try expectApprox(@as(f32, 1.0), curve(.switch_, true, false, 63), 1e-6);
    // Switch D=1,P=1：低半区 +1、高半区 −1（对照表）
    try expectApprox(@as(f32, 1.0), curve(.switch_, true, true, 63), 1e-6);
    try expectApprox(@as(f32, -1.0), curve(.switch_, true, true, 64), 1e-6);
}

test "sf2mod: 力度→衰减的默认调制器等价于 (v/127)²" {
    // 默认：src=0x0502（concave 负向单极）、amount=960 cB
    const m = default_modulators[0];
    try std.testing.expectEqual(@as(u16, 0x0502), m.src);
    try std.testing.expectEqual(@as(i16, 960), m.amount);
    for ([_]u8{ 1, 32, 64, 100, 127 }) |v| {
        const s = Src.decode(m.src);
        const c = curve(s.curve, s.negative, s.bipolar, v);
        const atten_cb = @as(f32, @floatFromInt(m.amount)) * c; // 960 × 0..1
        const gain = std.math.pow(f32, 10.0, -atten_cb / 200.0);
        const x = @as(f32, @floatFromInt(v)) / 127.0;
        try expectApprox(x * x, gain, 2e-3);
    }
}

test "sf2mod: imod 同键替换、pmod 同键相加" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var list: std.ArrayListUnmanaged(Modulator) = .empty;
    try mergeInto(&list, a, &default_modulators, true);
    // 默认表里 #10（弯音轮）的 dest 用了 0x8000 占位 → 会被 `valid()` 过滤，所以有效条数 = 9
    var n_valid: usize = 0;
    for (default_modulators) |m| {
        if (m.valid() and !(m.src == 0 and m.dest == 0 and m.amount == 0)) n_valid += 1;
    }
    try std.testing.expectEqual(@as(usize, default_modulators.len - 1), n_valid);
    try std.testing.expectEqual(n_valid, list.items.len);

    // imod：同键、amount 480 → 替换掉默认的 960
    const imod = [_]Modulator{.{ .src = 0x0502, .dest = 48, .amount = 480, .amt_src = 0, .transform = 0 }};
    try mergeInto(&list, a, &imod, true);
    try std.testing.expectEqual(n_valid, list.items.len); // 不新增
    try std.testing.expectEqual(@as(i16, 480), list.items[0].amount);

    // pmod：同键 → amount 相加（480 + 120 = 600）
    const pmod = [_]Modulator{.{ .src = 0x0502, .dest = 48, .amount = 120, .amt_src = 0, .transform = 0 }};
    try mergeInto(&list, a, &pmod, false);
    try std.testing.expectEqual(@as(i16, 600), list.items[0].amount);

    // 不同键（曲线改成 linear）→ 追加，两条同时生效
    const imod2 = [_]Modulator{.{ .src = 0x0102, .dest = 48, .amount = 300, .amt_src = 0, .transform = 0 }};
    try mergeInto(&list, a, &imod2, true);
    try std.testing.expectEqual(n_valid + 1, list.items.len);
}

test "sf2mod: 非法记录（链接目标 / 未知曲线 / 未知变换）被过滤" {
    try std.testing.expect(!(Modulator{ .src = 0x0502, .dest = 0x8001, .amount = 1, .amt_src = 0, .transform = 0 }).valid());
    try std.testing.expect(!(Modulator{ .src = 0x1402, .dest = 48, .amount = 1, .amt_src = 0, .transform = 0 }).valid()); // type=5
    try std.testing.expect(!(Modulator{ .src = 0x0502, .dest = 48, .amount = 1, .amt_src = 0, .transform = 1 }).valid()); // 未知变换
    // src = 0（No Controller）是**合法源**（常量 1.0），不能被当成终止符丢掉
    try std.testing.expect((Modulator{ .src = 0, .dest = 48, .amount = 1, .amt_src = 0, .transform = 0 }).valid());
    try std.testing.expect((Modulator{ .src = 0x0502, .dest = 48, .amount = 1, .amt_src = 0, .transform = 0 }).valid());
}

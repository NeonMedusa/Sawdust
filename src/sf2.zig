//! **SF2（SoundFont 2）解析器**——只做"文件 → 内存结构"，不碰 UI / 音频。
//!
//! 设计约定（见 `docs/sf2.md`）：
//! - **一个乐器 = 一个 program**（bank/program 二元组选一个）；SF2 是"库"不是"乐器"，
//!   一个 GM 音源里有 128 个旋律 program + 打击乐 bank——文件级映射会炸机架；
//! - 解析结果 `Bank` **自包含**：`pdta` 表（program/zone/采样头）在 arena 里，
//!   `smpl` 采样数据**零拷贝**（S1：小端且对齐时直接视图文件字节；否则退回逐样本解码）；
//! - 原始文件在解析完即可释放；`Bank` 的生命周期由 `App.sf2_cache` 引用计数管理；
//! - **v1 支持矩阵**：16/24-bit 采样（24-bit = `smpl` 高 16 位 + `sm24` 低 8 位）、
//!   视器 §7.1/§2 的完整清单（滤波 / 调制包络 / LFO / 力度默认调制器 / 抢音均已实现）；
//!   调制矩阵 `pmod`/`imod`（§9.5.1）已实现：`sf2_mod.zig` 负责曲线/默认表/合并，
//!   这里负责按 `wModNdx` 切片；**源仍只支持力度/键号**（CC 源需要先有 CC 通路）。
//!
//! 关键规范细节（踩过就难查，写在这里）：
//! - **整个 SF2 文件都是小端**（RIFF 头、chunk 大小、hydra 值、采样数据）；
//! - `shdr.dwEnd` / `dwEndloop` 是**开区间**（dwEnd = “样本后那 46 个零的第一个”）；
//!   内部统一折成**闭区间**（`end − 1`），播放长度 = `end − start + 1`；
//! - `chPitchCorrection` 是采样头自带的音分补偿，必须叠加进 fine tune；
//! - `initialAttenuation`/`sustainVolEnv` 单位是 **centibel（cB）**：`gain = 10^(-cB/200)`；
//! - 时间生成器单位是 **timecent**：`秒 = 2^(tc/1200)`。

const std = @import("std");
const builtin = @import("builtin");
const sf2_mod = @import("sf2_mod.zig");
const Modulator = sf2_mod.Modulator;

pub const ParseError = error{
    BadRiff,
    TruncatedChunk,
    MissingTable,
    BadIndex,
    Unsupported,
    NoSamples,
    OutOfMemory,
};

/// 采样类型过滤：v1 只支持 16-bit（mono/左右/链接）。
fn sampleTypeOk(t: u16) bool {
    return switch (t) {
        1, 2, 4 => true, // mono / right / left
        8 => true, // linked（我们按左右两份解释，见 parse）
        else => false,
    };
}

/// 立体声（左右成对）采样：**数据不是交错存的**！
/// 规范 §6.1/§7.10：每个 `sfSample` 头有自己的 `dwStart/dwEnd`，样本池是“每段连续 + 后跟 46 个零”；
/// 立体声 = **两个独立的样本头**（左/右各一段），zone 引用其中一个。
/// —— 以前当成交错（stride=2）读，立体声音色会**时值减半、音高高 1 个八度**（实测：Timbres 的
/// Concert Grand 听起来像“吉他”就是这个，它全是立体声样本）。
/// 展开后的 zone（两级 zone 已经合并、偏移已折算成 `samples` 里的绝对帧下标）
pub const Zone = struct {
    /// 采样区间（帧；`[start, end]` 闭区间，与 shdr 一致）
    start: u32 = 0,
    end: u32 = 0,
    /// 循环区间（帧；闭区间）。`modes == 0` 时无意义
    loop_start: u32 = 0,
    loop_end: u32 = 0,
    /// 原始采样率（用于播放速率换算）
    sample_rate: u32 = 44100,
    root_key: u8 = 60,
    key_lo: u8 = 0,
    /// §8.1.2 #46：**强制键号**（null = 用真实 Note-On 键号）。鼓组/固定音高音效靠它锁定音高
    keynum: ?u8 = null,
    /// §8.1.2 #47：**强制力度**（null = 用真实 Note-On 力度）。管风琴/羽管键琴靠它取消力度响应
    velocity: ?u8 = null,
    key_hi: u8 = 127,
    vel_lo: u8 = 0,
    vel_hi: u8 = 127,
    /// 半音 / 音分 / 每键音分（默认 100）
    coarse: i16 = 0,
    fine: i16 = 0,
    scale: i16 = 100,
    /// 衰减（cB）、声像（0.1%）、效果发送（0.1%）与滤波参数（截止 绝对音分 / 谐振 cB）。
    ///
    /// **钳制策略（全字段统一）**：解析期 `inst + preset` 求和后**钳一次**（`applyPresetRelToGens`），
    /// `audio.zig` 叠加完调制器/包络/LFO 后再**钳一次**（§10.5 的最终求和节点）。
    /// 不在 `applyGen` 读 inst 级时就钳 —— 否则 preset 用负值抵消 inst 正值的合法写法会被吃掉。
    /// + 为什么不把第一次钳制推到最终节点：实测底鼓写了 `initialAttenuation = −260`，
    /// 净负值透传到最终节点会吃掉力度调制器（整层丧失力度响应 + 峰值过 1.0）；
    /// 声像/Q/发送同理（会出现“拧不动”的死区）。
    /// 衰减 cB [0,1440]、声像 0.1% [−500,500]、效果发送 0.1% [0,1000]、
    /// 截止绝对音分 [1500,13500]、Q cB [0,960]。钳过所以都是紧凑类型。
    atten_cb: u16 = 0,
    pan: i16 = 0,
    reverb_send: u16 = 0,
    chorus_send: u16 = 0,
    /// 截止频率（绝对音分；13500 = 20 kHz = 全开，即规范说的“不起作用”）
    filter_fc: u16 = 13500,
    /// 谐振峰高（cB；0 = 无谐振）
    filter_q_cb: u16 = 0,
    /// 调制包络/LFO → 截止（音分）
    modenv_to_fc: i16 = 0,
    modlfo_to_fc: i16 = 0,
    // ── 调制（音高 / 音量；规范 §8.1.2 #5/#6/#7/#13）──
    mod_lfo_to_pitch: i16 = 0,
    vib_lfo_to_pitch: i16 = 0,
    mod_env_to_pitch: i16 = 0,
    mod_lfo_to_vol_cb: i16 = 0,
    /// 两个 LFO（秒 / Hz）
    mod_lfo_delay: f32 = 0.001,
    mod_lfo_freq_hz: f32 = 8.176,
    vib_lfo_delay: f32 = 0.001,
    vib_lfo_freq_hz: f32 = 8.176,
    /// **调制包络**（秒 / 线性增益）
    mod_env_delay: f32 = 0.001,
    mod_env_attack: f32 = 0.001,
    mod_env_hold: f32 = 0.001,
    mod_env_decay: f32 = 0.001,
    mod_env_sustain: f32 = 1.0,
    mod_env_release: f32 = 0.001,
    /// 键号 → 包络时长（timecent/key；按 (60 − key) 修正 hold/decay）
    keynum_to_vol_hold: i16 = 0,
    keynum_to_vol_decay: i16 = 0,
    keynum_to_mod_hold: i16 = 0,
    keynum_to_mod_decay: i16 = 0,
    /// 抢音组（§8.1.2 #57）
    exclusive_class: u8 = 0,
    /// 0 = 不循环；1 = 连续循环；3 = 循环到释放
    modes: u8 = 0,
    /// 本 zone 生效的调制器（`Program.mods` 里的区间；§9.5.1 合并结果）
    mod_lo: u32 = 0,
    mod_len: u16 = 0,
    /// 采样数据步长：**恒为 1**（每个样本头就是一段 mono 数据）。
    /// 字段保留只为兼容旧存档/测试构造；不要再按“立体声交错”去读。
    stride: u8 = 1,

    // ── 音量包络（已换算成"秒 / 线性增益"，见顶部注释）──
    env_delay: f32 = 0.001,
    env_attack: f32 = 0.001,
    env_hold: f32 = 0.001,
    env_decay: f32 = 0.001,
    /// 线性增益（由 `sustainVolEnv` 的 cB 换算；1.0 = 不衰减）
    env_sustain: f32 = 1.0,
    env_release: f32 = 0.001,
};

pub const Program = struct {
    name: []const u8 = "",
    bank: u16 = 0,
    preset: u16 = 0,
    zones: []const Zone = &.{},
    /// 该 preset 因坏/ROM 样本头、坏区间被**跳过的 zone 数**（0 = 健康）
    skipped: u16 = 0,
    /// 本 preset 所有 zone 的调制器池（zone 用 `mod_lo/mod_len` 索引进来）
    mods: []const Modulator = &.{},
};

// ───────────────────── 列表排序 / 搜索（面板用；纯函数，可单测）─────────────────────

/// 音色列表的**排序方式**（表头三列同文件夹管理器：点列换排序，再点切升降序）。
pub const SortKey = enum { name, patch, bank };

pub const Sort = struct {
    /// **默认 Bank**：bank0 的 program 0..127 接着 bank1 的 0..127……
    key: SortKey = .bank,
    /// 降序（表头箭头朝下）
    desc: bool = false,
};

/// 大小写不敏感字典序（ASCII；非 ASCII 按字节比——与 `findIgnoreCase` 同惯用）
fn nameLess(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    while (i < a.len and i < b.len) : (i += 1) {
        const ca = std.ascii.toLower(a[i]);
        const cb = std.ascii.toLower(b[i]);
        if (ca != cb) return ca < cb;
    }
    return a.len < b.len;
}

/// 排序上下文（`std.mem.sort` 的 ctx：按 program 下标比——不搬家 `Program`）
pub const OrderCtx = struct {
    programs: []const Program,
    sort: Sort = .{},
};

/// 比较函数（idx_a 是否应排在 idx_b 之前）。
/// 主键相同 → 按 (bank, program) **升序**作次键（降序时次键不反转：可预期、不抖动）。
pub fn programLess(ctx: OrderCtx, ia: u32, ib: u32) bool {
    if (ia == ib) return false;
    if (ia >= ctx.programs.len or ib >= ctx.programs.len) return ia < ib;
    const a = ctx.programs[ia];
    const b = ctx.programs[ib];
    var c: i32 = 0;
    switch (ctx.sort.key) {
        .bank => {
            if (a.bank != b.bank) c = if (a.bank < b.bank) -1 else 1;
        },
        // Patch（= program 号）优先：跨 bank 按号排（GM 用户找“第 40 号”顺手）
        .patch => {
            if (a.preset != b.preset) c = if (a.preset < b.preset) -1 else 1;
        },
        .name => {
            if (nameLess(a.name, b.name)) {
                c = -1;
            } else if (nameLess(b.name, a.name)) {
                c = 1;
            }
        },
    }
    if (c != 0) return if (ctx.sort.desc) c > 0 else c < 0;
    // 次键：bank → program 升序（同键时顺序稳定可预期）
    if (a.bank != b.bank) return a.bank < b.bank;
    if (a.preset != b.preset) return a.preset < b.preset;
    return ia < ib;
}

/// 搜索匹配：**空格分词、全部命中（AND）、大小写不敏感**（与参数表搜索同语义）。
/// 命中范围 = 音色名，或 `bank` / `program` / `bank:program` 的十进制文本
/// （所以输入 `128`、`128:25`、`0:40` 都能直接定位）。
///
/// 拆成 `(name, bank, preset)` 三参数是为了让**预设面板**（`soundfont_db.Program`，
/// 扫描缓存里的轻量副本）与面板（`sf2.Program`，解析结果）共用**同一套搜索**——
/// 以前两边各写一份，语义漂了就得改两处。
pub fn programMatchName(name: []const u8, bank: u16, preset: u16, q: []const u8) bool {
    if (q.len == 0) return true;
    var nb: [48]u8 = undefined;
    const nums = std.fmt.bufPrint(&nb, "{d} {d} {d}:{d}", .{ bank, preset, bank, preset }) catch "";
    var it = std.mem.tokenizeScalar(u8, q, ' ');
    while (it.next()) |tok| {
        var hit = std.ascii.findIgnoreCase(name, tok) != null;
        if (!hit) hit = std.ascii.findIgnoreCase(nums, tok) != null;
        if (!hit) return false;
    }
    return true;
}

pub fn programMatches(p: Program, q: []const u8) bool {
    return programMatchName(p.name, p.bank, p.preset, q);
}

/// 过滤 + 排序后的 program 下标（写进调用方缓冲；返回条数——缓冲不够则截断）。
/// **零分配**：面板每帧调它（366 个 program 的排序是微秒级）。
pub fn programOrder(bank: *const Bank, q: []const u8, sort: Sort, out: []u32) usize {
    var n: usize = 0;
    for (bank.programs, 0..) |p, i| {
        if (!programMatches(p, q)) continue;
        if (n >= out.len) break;
        out[n] = @intCast(i);
        n += 1;
    }
    std.mem.sort(u32, out[0..n], OrderCtx{ .programs = bank.programs, .sort = sort }, programLess);
    return n;
}

/// 一个已解析的 `.sf2` 文件（引用计数由 `App.sf2_cache` 管；`deinit` 释放全部）
pub const Bank = struct {
    arena: std.heap.ArenaAllocator,
    /// `smpl` 采样数据（小端 i16，已做对齐拷贝）；zone 的 start/end 指向这里
    samples: []const i16 = &.{},
    /// 24-bit 音源的低 8 位（`sm24` 块；空 = 纯 16-bit）。与 `samples` 一一对应
    samples_lo: []const u8 = &.{},
    programs: []const Program = &.{},
    /// 诊断：解析时看到的 instrument 记录数 / 展开出的 instrument zone 数
    n_inst_records: usize = 0,
    n_inst_zones: usize = 0,
    n_sample_headers: usize = 0,
    /// 因样本头损坏（非法 `sfSampleType` / ROM / 空区间）而被跳过的 zone 数（UI 可据此标红）
    n_bad_zones: usize = 0,
    /// S1 零拷贝：`parseOwned` 时由 Bank 接管的**文件字节缓冲**（其生命周期必须 ≥ Bank，
    /// 因为 `samples` / `samples_lo` 是指向它的视图）。`parse` 路径下为 null（调用方自己管）。
    owned_file: ?[]u8 = null,

    pub fn deinit(self: *Bank) void {
        // S1 零拷贝：`samples` / `samples_lo` 可能是指向文件字节的**视图**，
        // 所以文件缓冲必须跟 Bank 同寿命（`parseOwned` 时由 Bank 接管并在这里释放）。
        if (self.owned_file) |f| self.arena.child_allocator.free(f);
        self.arena.deinit();
    }

    /// 按 (bank, preset) 找 program 下标
    pub fn findProgram(self: *const Bank, bank: u16, preset: u16) ?usize {
        for (self.programs, 0..) |p, i| {
            if (p.bank == bank and p.preset == preset) return i;
        }
        return null;
    }
};

/// 音频线程只读的**播放表**（App 持有、发布指针；程序切换时重建一份并退役旧的）。
/// `zones` 是拷贝（小结构体），`samples` 指向 `Bank`（由乐器的 Bank 引用保活）。
pub const Table = struct {
    allocator: std.mem.Allocator,
    zones: []const Zone = &.{},
    samples: []const i16 = &.{},
    /// 24-bit 音源的低 8 位（与 `samples` 等长；空 = 纯 16-bit）
    samples_lo: []const u8 = &.{},
    /// 本 program 的调制器池（zone 用 `mod_lo/mod_len` 索引）——**指向 Bank，不拷贝**
    mods: []const Modulator = &.{},

    pub fn deinit(self: *Table) void {
        if (self.zones.len > 0) self.allocator.free(self.zones);
    }
};

pub fn buildTable(allocator: std.mem.Allocator, bank: *const Bank, prog: usize) !*Table {
    if (prog >= bank.programs.len) return ParseError.BadIndex;
    const t = try allocator.create(Table);
    errdefer allocator.destroy(t);
    const src = bank.programs[prog].zones;
    const src_mods = bank.programs[prog].mods;
    const zones = try allocator.dupe(Zone, src);
    t.* = .{ .allocator = allocator, .zones = zones, .samples = bank.samples, .samples_lo = bank.samples_lo, .mods = src_mods };
    return t;
}

// ───────────────────────────── 缓存（引用计数）─────────────────────────────

/// 已解析音色库的**引用计数缓存**（key = 规范化路径 + size + mtime）。
/// 同一个 `.sf2` 被多个乐器使用 → 只解析/占内存一份；最后一个引用释放时才 `deinit`。
/// 文件 IO 在 main（本模块不碰 io）；这里只负责所有权与计数。
pub const Cache = struct {
    /// 默认 page_allocator（安全兜底）；生产路径由 `main` 显式换成 App 的分配器
    allocator: std.mem.Allocator = std.heap.page_allocator,
    items: std.ArrayListUnmanaged(Entry) = .empty,

    pub const Entry = struct { key: []u8, bank: *Bank, refs: u32 };

    pub fn deinit(self: *Cache) void {
        for (self.items.items) |e| {
            self.allocator.free(e.key);
            e.bank.deinit();
            self.allocator.destroy(e.bank);
        }
        self.items.deinit(self.allocator);
        // **显式清空**：之后若还有 stray `unref`（退出路径曾实测遍历已释放内存 → segfault），
        // 在空表上遍历就是 no-op
        self.items = .empty;
    }

    fn find(self: *Cache, key: []const u8) ?usize {
        for (self.items.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.key, key)) return i;
        }
        return null;
    }

    /// 取一份引用（已有则复用并 refs+1；否则返回 null——调用方应解析后 `insert`）
    pub fn ref(self: *Cache, key: []const u8) ?*Bank {
        const i = self.find(key) orelse return null;
        self.items.items[i].refs += 1;
        return self.items.items[i].bank;
    }

    /// 按指针取一份引用（已退役但音频线程可能还在读的播放表用它把自己挂住）
    pub fn refPtr(self: *Cache, bank: *Bank) void {
        for (self.items.items) |*e| {
            if (e.bank == bank) {
                e.refs += 1;
                return;
            }
        }
    }

    /// 接管一个刚才 `parse` 出来的 bank（refs = 1）。返回缓存里的指针。
    /// 若同 key 已存在（竞态/重复），丢弃传入的那份、复用旧的。
    pub fn keep(self: *Cache, key: []const u8, bank: *Bank) !*Bank {
        if (self.find(key)) |i| {
            bank.deinit();
            self.allocator.destroy(bank);
            self.items.items[i].refs += 1;
            return self.items.items[i].bank;
        }
        const k = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(k);
        try self.items.append(self.allocator, .{ .key = k, .bank = bank, .refs = 1 });
        return bank;
    }

    /// 释放一份引用（归零即销毁并移出缓存）
    pub fn unref(self: *Cache, bank: *Bank) void {
        for (self.items.items, 0..) |e, i| {
            if (e.bank != bank) continue;
            if (e.refs > 1) {
                self.items.items[i].refs -= 1;
                return;
            }
            self.allocator.free(e.key);
            e.bank.deinit(); // 先放 Bank 内部（arena：采样/表）
            self.allocator.destroy(e.bank);
            _ = self.items.swapRemove(i);
            return;
        }
    }
};

// （`IRange` 定义在 `parse` 内部：instrument 在 `inst_zones` 里的连续区间）

/// **SF2 全文件都是小端**（RIFF 头、chunk 大小、hydra 值、采样数据）。
/// （实测：两本真实音源的 phdr "Violin" = preset 40、shdr sampleRate = 24000，只有 LE 能读出正常值）
fn rd16(b: []const u8) u16 {
    return @as(u16, b[0]) | (@as(u16, b[1]) << 8);
}
fn rd32(b: []const u8) u32 {
    return @as(u32, b[0]) | (@as(u32, b[1]) << 8) | (@as(u32, b[2]) << 16) | (@as(u32, b[3]) << 24);
}
fn le16i(b: []const u8) i16 {
    return @bitCast(@as(u16, b[0]) | (@as(u16, b[1]) << 8));
}

const GeneratorKind = enum(u16) {
    start_addrs_offset = 0,
    end_addrs_offset = 1,
    startloop_addrs_offset = 2,
    endloop_addrs_offset = 3,
    start_addrs_coarse = 4,
    /// 采样/循环偏移的 coarse 部分（单位 32768 样本；SF2.04 把循环 coarse 放在 45/50）
    end_addrs_coarse = 12,
    /// 调制 LFO / 颤音 LFO / 调制包络 → 音高与音量（规范 §8.1.2 #5/#6/#7/#13）
    modlfo_to_pitch = 5,
    vib_lfo_to_pitch = 6,
    modenv_to_pitch = 7,
    modlfo_to_volume = 13,
    /// 低通滤波器截止频率（**绝对音分**；默认 13500 = 20 kHz = 全开）——规范 §8.1.2 #8
    initial_filter_fc = 8,
    /// 谐振峰高（cB；默认 0 = 无谐振）——§8.1.2 #9
    initial_filter_q = 9,
    /// 调制 LFO → 截止（音分）——§8.1.2 #10
    modlfo_to_filter_fc = 10,
    /// 调制包络 → 截止（音分）——§8.1.2 #11
    modenv_to_filter_fc = 11,
    /// 效果发送（§8.1.2 #15/#16，单位 0.1%；preset 级按 §8.5 相加到每条 zone）
    chorus_send = 15,
    reverb_send = 16,
    pan = 17,
    /// LFO（timecent / 绝对音分；0 绝对音分 = 8.176 Hz）——§8.1.2 #21–#24
    delay_mod_lfo = 21,
    freq_mod_lfo = 22,
    delay_vib_lfo = 23,
    freq_vib_lfo = 24,
    /// 调制包络（timecent / cB）——§8.1.2 #25–#30
    delay_mod_env = 25,
    attack_mod_env = 26,
    hold_mod_env = 27,
    decay_mod_env = 28,
    sustain_mod_env = 29,
    release_mod_env = 30,
    /// 键号 → 包络 hold/decay 时长（timecent/key）——§8.1.2 #31/#32/#39/#40
    keynum_to_mod_env_hold = 31,
    keynum_to_mod_env_decay = 32,
    keynum_to_vol_env_hold = 39,
    keynum_to_vol_env_decay = 40,
    delay_vol_env = 33,
    attack_vol_env = 34,
    hold_vol_env = 35,
    decay_vol_env = 36,
    sustain_vol_env = 37,
    release_vol_env = 38,
    instrument = 41,
    key_range = 43,
    vel_range = 44,
    start_loop_coarse = 45,
    keynum = 46,
    velocity = 47,
    initial_attenuation = 48,
    end_loop_coarse = 50,
    coarse_tune = 51,
    fine_tune = 52,
    sample_id = 53,
    sample_modes = 54,
    scale_tuning = 56,
    /// 抢音组（同组新音抢旧音；鼓组闭合镲切开镲）——§8.1.2 #57
    exclusive_class = 57,
    overriding_root_key = 58,
    _,
};

/// 生成器原始值（`amount` 按 SF2 规则：低字节 = lo，高字节 = hi）
const GenVal = struct { lo: u8, hi: u8 };

inline fn genI16(g: GenVal) i16 {
    return @bitCast(@as(u16, g.lo) | (@as(u16, g.hi) << 8));
}
inline fn genU16(g: GenVal) u16 {
    return @as(u16, g.lo) | (@as(u16, g.hi) << 8);
}

/// 一个 zone 的生成器集合（两级 zone 中：preset 级只取 keyRange/velRange，其余来自 instrument 级）
const ZoneGens = struct {
    key_lo: u8 = 0,
    /// §8.1.2 #46：**强制键号**（null = 用真实 Note-On 键号）。鼓组/固定音高音效靠它锁定音高
    keynum: ?u8 = null,
    /// §8.1.2 #47：**强制力度**（null = 用真实 Note-On 力度）。管风琴/羽管键琴靠它取消力度响应
    velocity: ?u8 = null,
    key_hi: u8 = 127,
    vel_lo: u8 = 0,
    vel_hi: u8 = 127,
    /// 采样/循环的**有符号**偏移 = §8.1.2 的 **8 个独立生成器**：`#0/#1/#2/#3`（fine，单位 1 样本）
    /// 与 `#4/#12/#45/#50`（coarse，单位 32768 样本）。以前 fine+coarse 合存在一个 i32 里用 `+=`，
    /// 导致 ①同一 zone 内重复出现同号生成器会被**累加**（§7.9 要求“后者覆盖前者”）；
    /// ②局部 zone 写 fine 时不得不把整组清零 → 连带清掉全局 zone 的 coarse（§9.4 只要求覆盖**同号**）。
    /// 分开存 + `=` 赋值，两个问题一起消失，也就不再需要解析期那段 `ops: u64` 位图预扫描。
    start_addrs_off: i16 = 0,
    start_addrs_coarse: i16 = 0,
    end_addrs_off: i16 = 0,
    end_addrs_coarse: i16 = 0,
    startloop_addrs_off: i16 = 0,
    startloop_addrs_coarse: i16 = 0,
    endloop_addrs_off: i16 = 0,
    endloop_addrs_coarse: i16 = 0,
    root_key: ?u8 = null,
    coarse: i16 = 0,
    fine: i16 = 0,
    scale: i16 = 100,
    atten_cb: i32 = 0,
    pan: i32 = 0,
    /// 效果发送（0.1% 单位；preset 级与 instrument 级**相加**，不提前钳）
    reverb_send: i32 = 0,
    chorus_send: i32 = 0,
    filter_fc: i32 = 13500,
    filter_q_cb: i32 = 0,
    modenv_to_fc: i16 = 0,
    modlfo_to_fc: i16 = 0,
    // 音高/音量调制（音分 / cB）
    modlfo_to_pitch: i16 = 0,
    vib_lfo_to_pitch: i16 = 0,
    modenv_to_pitch: i16 = 0,
    modlfo_to_volume: i16 = 0,
    // LFO（timecent / 绝对音分）
    mod_lfo_delay_tc: i16 = -12000,
    mod_lfo_freq_cents: i16 = 0,
    vib_lfo_delay_tc: i16 = -12000,
    vib_lfo_freq_cents: i16 = 0,
    // 调制包络
    mod_env_delay_tc: i16 = -12000,
    mod_env_attack_tc: i16 = -12000,
    mod_env_hold_tc: i16 = -12000,
    mod_env_decay_tc: i16 = -12000,
    mod_env_sustain_cb: i16 = 0,
    mod_env_release_tc: i16 = -12000,
    // 键号 → 包络时长（timecent/key）
    keynum_to_vol_hold: i16 = 0,
    keynum_to_vol_decay: i16 = 0,
    keynum_to_mod_hold: i16 = 0,
    keynum_to_mod_decay: i16 = 0,
    exclusive_class: u8 = 0,
    modes: u8 = 0,
    delay_tc: i16 = -12000,
    attack_tc: i16 = -12000,
    hold_tc: i16 = -12000,
    decay_tc: i16 = -12000,
    sustain_cb: i16 = 0,
    release_tc: i16 = -12000,
    sample_id: ?u32 = null,
};

/// timecent → 秒（**不设下限**：规范 `−32768` = 瞬时；下限吞瞬态，如鼓/拨弦的音头）
fn tcToSec(tc: i16) f32 {
    const s = std.math.pow(f32, 2.0, @as(f32, @floatFromInt(tc)) / 1200.0);
    return @max(0.0, s);
}

/// timecent → **延迟**秒。除 §8.1.2 的四个 `delay*` 外不要用它。
///
/// 规范 §8.1.2（#21/#23/#25/#33）只说“最小值 −32768 表示实际上的零延迟”，
/// 而 **−12000 本身就是“不到 1 ms”**（规范的原文描述）——低于任何播放器有意义的时间粒度。
/// 所以 **tc ≤ −12000（含默认值）一律当成 0 延迟**（§8.1.2 的默认值 −12000 因此变成“无延迟”）。
///
/// ⚠ 真实事故（Timbres of Heaven 0:52 Choir Aahs）：两个 preset zone 叠同一个采样，
/// 延迟分别是 0.1 ms（preset 级递了 −3986 tc）与 0.98 ms（默认 −12000）→ 两层相差 0.88 ms，
/// 叠出一个**梳状滤波器**：512 Hz 部分被陷掉、1 kHz 被抬高（听感“变薄”），
/// 而且两层错位循环 → 每圈（0.711 s）接缝对不齐 → 周期性“爆音”。
/// 把亚毫秒延迟归零后两层重新对齐，实测频谱与参考播放器一致（见 `docs/sf2.md`）。
fn tcToDelaySec(tc: i16) f32 {
    if (tc <= -12000) return 0.0;
    return tcToSec(tc);
}
/// centibel → 线性增益
/// `sustainModEnv`（§8.1.2 #29）：单位 **0.1%**、表示从峰值**下降的百分比** → 电平 = 1 − val/1000。
/// 例如 600 → 保留峰值的 40%。它**不是** cB，不能走 `cbToGain`（那会得 0.5，整条扫频曲线都错）。
fn modEnvSustainLevel(permille: i16) f32 {
    return 1.0 - @as(f32, @floatFromInt(std.math.clamp(permille, 0, 1000))) / 1000.0;
}

fn cbToGain(cb: i16) f32 {
    const db = @as(f32, @floatFromInt(cb)) / 10.0;
    return std.math.clamp(std.math.pow(f32, 10.0, -db / 20.0), 0.0, 1.0);
}

const SampleHeader = struct {
    start: u32 = 0,
    end: u32 = 0,
    loop_start: u32 = 0,
    loop_end: u32 = 0,
    sample_rate: u32 = 44100,
    original_pitch: u8 = 60,
    pitch_correction: i8 = 0,
    sample_type: u16 = 1,
    /// 该样本头不可用（非法类型/ROM/空区间）→ 引用它的 zone 会被跳过（§5.4/§5.5：孤立样本不应拖垮整库）
    bad: bool = false,
};

/// 诊断开关（`SAWDUST_SF2_DEBUG=1`）
pub fn sf2Debug() bool {
    return std.c.getenv("SAWDUST_SF2_DEBUG") != null;
}

/// 在 `data` 里找顶层 RIFF chunk 的载荷（不做递归，SF2 只有两级 LIST）
fn findList(data: []const u8, list_type: []const u8) ?[]const u8 {
    if (data.len < 12) return null;
    if (!std.mem.eql(u8, data[0..4], "RIFF") or !std.mem.eql(u8, data[8..12], "sfbk")) return null;
    var i: usize = 12;
    while (i + 8 <= data.len) {
        const cid = data[i .. i + 4];
        const sz = rd32(data[i + 4 .. i + 8]);
        const body_start = i + 8;
        const body_end = body_start + @as(usize, sz);
        if (body_end > data.len) return null;
        if (std.mem.eql(u8, cid, "LIST") and body_end >= body_start + 4) {
            const sub = data[body_start .. body_start + 4];
            if (std.mem.eql(u8, sub, list_type)) return data[body_start + 4 .. body_end];
        }
        i = body_end + (sz & 1); // RIFF 要求偶数对齐
    }
    return null;
}

/// 从 LIST 载荷里取某个 chunk（`want` 为空 → 返回整个载荷的 chunk 迭代器起点）
fn findChunk(list: []const u8, comptime want: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + 8 <= list.len) {
        const cid = list[i .. i + 4];
        const sz = rd32(list[i + 4 .. i + 8]);
        const start = i + 8;
        const end = start + @as(usize, sz);
        if (end > list.len) return null;
        if (std.mem.eql(u8, cid, want)) return list[start..end];
        i = end + (sz & 1);
    }
    return null;
}

/// 解析一个 `.sf2` 文件（`data` = 整个文件字节；解析完可释放）。
/// 解析 `.sf2`（**不接管** `data`：调用方需保证缓冲活到 `Bank.deinit` 之后。测试用）
pub fn parse(allocator: std.mem.Allocator, data: []const u8) ParseError!Bank {
    return parseInner(allocator, data, null);
}

/// 同 `parse`，但**接管** `data`（零拷贝：`samples`/`samples_lo` 是文件的视图，
/// 缓冲必须活到 Bank 销毁 —— 生产路径一律用这个，`Bank.deinit` 会 free 它）
pub fn parseOwned(allocator: std.mem.Allocator, data: []u8) ParseError!Bank {
    return parseInner(allocator, data, data);
}

fn parseInner(allocator: std.mem.Allocator, data: []const u8, owned: ?[]u8) ParseError!Bank {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    errdefer arena_state.deinit();
    const a = arena_state.allocator();
    // 解析期临时内存（样本头表 / instrument zone / 全局 zone）放**局部** scratch arena：
    // 函数返回即释放，不跟着 Bank 长期驻留；只有 samples / samples_lo / programs / zones / name 进常驻 arena。
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const sa = scratch_state.allocator();

    const pdta = findList(data, "pdta") orelse return ParseError.BadRiff;
    const sdta = findList(data, "sdta");

    const phdr = findChunk(pdta, "phdr") orelse return ParseError.MissingTable;
    const pbag = findChunk(pdta, "pbag") orelse return ParseError.MissingTable;
    const pgen = findChunk(pdta, "pgen") orelse return ParseError.MissingTable;

    const inst = findChunk(pdta, "inst") orelse return ParseError.MissingTable;
    const ibag = findChunk(pdta, "ibag") orelse return ParseError.MissingTable;
    const igen = findChunk(pdta, "igen") orelse return ParseError.MissingTable;
    const shdr = findChunk(pdta, "shdr") orelse return ParseError.MissingTable;
    // ── 调制器（§7.4/§7.8）：`imod`/`pmod` 每条 10 字节，列表以 `src == 0` 的记录终止；
    //    一条终止记录对应一个 zone（顺序与 bag 一致）──
    const mods_imod = try parseMods(sa, findChunk(pdta, "imod") orelse &.{});
    const mods_pmod = try parseMods(sa, findChunk(pdta, "pmod") orelse &.{});

    // ── 采样数据：smpl（小端 i16）+ 可选 sm24（低 8 位，规范 §6.2/§7.9）──
    // 24-bit 音源 = `smpl` 存高 16 位 + `sm24` 存低 8 位（**同一顺序、一个点一个字节**），
    // 这样 16-bit 播放器也能直接用（只是少 8 位精度）。
    var samples: []const i16 = &.{};
    var samples_lo: []const u8 = &.{};
    if (sdta) |s| {
        if (findChunk(s, "smpl")) |smpl| {
            const n = smpl.len / 2;
            if (n > 0) {
                // **S1 零拷贝**：小端 + 地址 2 字节对齐时，`samples` 直接**视图**到文件字节，
                // 不再 memcpy 一份（以前：文件缓冲 + 拷贝 = 峰值两份，449MB 字体峰值 ~800MB）。
                // 字节序不同 / 地址不对齐 → 退回拷贝（逐样本解码）。
                if (builtin.cpu.arch.endian() == .little and @intFromPtr(smpl.ptr) % @alignOf(i16) == 0) {
                    const aligned: [*]const i16 = @ptrCast(@alignCast(smpl.ptr));
                    samples = aligned[0..n];
                } else {
                    const buf = a.alloc(i16, n) catch return ParseError.OutOfMemory;
                    var k: usize = 0;
                    while (k < n) : (k += 1) buf[k] = le16i(smpl[k * 2 .. k * 2 + 2]);
                    samples = buf;
                }
                // §5.1/§6.2：`ifil` 缺失或 < 2.04 时，`sm24` 必须被忽略（我们选择“忽略 sm24”
                // 而不是“拒载整个文件”——多 8 bit 精度不影响发声，兼容优先）
                const sm24_ok = blk: {
                    const info = findList(data, "INFO") orelse break :blk false;
                    const f = findChunk(info, "ifil") orelse break :blk false;
                    if (f.len < 4) break :blk false;
                    const maj = rd16(f[0..2]);
                    const min = rd16(f[2..4]);
                    break :blk maj > 2 or (maj == 2 and min >= 4);
                };
                // `sm24`：§6.2 —— 每样本 1 字节低 8 位，chunk 长度必须**精确**为 `n`
                // 或（`n` 为奇数时）`n + 1`（那 1 字节是 RIFF 偶对齐填充）；另需 `ifil ≥ 2.04`。
                if (findChunk(s, "sm24")) |lo| {
                    const ok_len = lo.len == n or (n % 2 == 1 and lo.len == n + 1);
                    if (ok_len and sm24_ok) {
                        // 同样零拷贝（u8 无对齐要求）
                        samples_lo = lo[0..n];
                    } else if (sf2Debug()) {
                        std.debug.print("[sf2] 忽略 sm24（len={d}，n={d}，ifil>=2.04={any}）\n", .{ lo.len, n, sm24_ok });
                    }
                }
            }
        }
    }

    // ── 采样头 ──
    const nsh_raw: usize = shdr.len / 46;
    if (nsh_raw == 0) return ParseError.MissingTable;
    const headers_all = sa.alloc(SampleHeader, nsh_raw) catch return ParseError.OutOfMemory;
    for (0..nsh_raw) |i| {
        const r = shdr[i * 46 ..][0..46];
        headers_all[i] = .{
            .start = rd32(r[20..24]),
            .end = rd32(r[24..28]),
            .loop_start = rd32(r[28..32]),
            .loop_end = rd32(r[32..36]),
            .sample_rate = blk: {
                const sr = rd32(r[36..40]);
                break :blk if (sr == 0) 44100 else sr;
            },
            // §7.10：`byOriginalPitch` = 255（无音高）/128..254 非法 → 一律回退 60
            .original_pitch = if (r[40] <= 127) r[40] else 60,
            .pitch_correction = @bitCast(r[41]),
            .sample_type = rd16(r[44..46]),
        };
    }
    // 规范要求最后一条是**全零终止记录**（sampleType == 0）：丢掉它，不算采样
    var n_headers = nsh_raw;
    while (n_headers > 0 and headers_all[n_headers - 1].sample_type == 0) n_headers -= 1;
    const headers = headers_all[0..n_headers];
    for (headers_all[0..n_headers], 0..) |h, hi| {
        // §5.4/§5.5：单个坏/ROM 样本头不应导致整库拒载 → 标记为坏，引用它的 zone 在展开时跳过并计数
        if (!sampleTypeOk(h.sample_type)) headers_all[hi].bad = true;
        // `dwEnd` 是**开区间**（可以等于 smpl 长度：最后一个数据点后面就是那 46 个零）
        if (h.end > samples.len or h.start >= h.end) headers_all[hi].bad = true;
    }

    // ── 乐器（inst + ibag + igen）→ 每个 instrument 的"原始 zone 列表" ──
    const nbags: usize = ibag.len / 4;
    // 首尾两级表的**终止记录**（bagNdx 指向表尾的最后一个 bag —— 它的 gen 区间为空）不计入真实记录数
    // §7.6：`inst` 的**最后一条无条件**是终止记录（EOI），只用来给末条真实记录提供
    // `bag_hi` → 真实记录数 = 原始条数 − 1。
    // ⚠ 以前是"终止记录的 bagNdx + 1 >= nbags 才减 1"的猜测式判断：字体把终止 bagNdx
    // 写歪（不等于 nbags）时就猜不中 → 终止记录被当成真实记录 → 循环里读 `inst[(ii+1)*22+20]`
    // 先越界 panic，再也不可能走到后面那个 `ii + 1 >= raw_inst` 检查。
    const raw_inst: usize = inst.len / 22;
    if (raw_inst < 2 or ibag.len < 4) return ParseError.MissingTable;
    const n_inst_records: usize = raw_inst - 1;

    const bagGenIdx = struct {
        fn get(bag: []const u8, i: usize) u16 {
            return rd16(bag[i * 4 ..][0..2]);
        }
    };

    // instrument zone = 一条 ibag 记录（gen 起点 .. 下一条 ibag 起点）
    //
    // ⚠ **全局 zone（global zone）**：规范 §7.6——一条 ibag 里**没有 sampleID** 的 zone
    // 不是“空 zone”，而是“全局 zone”：它的生成器对**本 instrument 的所有 zone 叠加生效**。
    // 实测：Timbres of Heaven 的 Concert Grand 就是靠一个全局 zone 把 `initialFilterFc`
    // 减了 3986 音分（≈2 kHz 低通）没这个，钢琴会偏高音、发薄——用户听出来的“单薄”就是这个。
    const inst_zones = sa.alloc(InstZone, n_inst_records * 1 + nbags) catch return ParseError.OutOfMemory;
    var n_inst_zones: usize = 0;
    const globals = sa.alloc(ZoneGens, n_inst_records) catch return ParseError.OutOfMemory;
    // 每个 instrument 在 `inst_zones` 里的**连续区间**：展开 preset zone 时 O(1) 切片，
    // 不再全表线性扫描（大字库：数百 preset × 上万 zone 的数百万次无效分支）。
    const IRange = struct { lo: usize, len: usize };
    const inst_range = sa.alloc(IRange, n_inst_records) catch return ParseError.OutOfMemory;
    @memset(globals, ZoneGens{});
    const globals_mods = sa.alloc([]const Modulator, n_inst_records) catch return ParseError.OutOfMemory;
    @memset(globals_mods, &.{});
    for (0..n_inst_records) |ii| {
        const bag_lo = rd16(inst[ii * 22 + 20 ..][0..2]);
        // `ii + 1` 可能是终止记录（它总存在：`raw_inst >= 2` 且 `n_inst_records == raw_inst - 1`）
        const bag_hi = rd16(inst[(ii + 1) * 22 + 20 ..][0..2]);
        if (bag_lo > bag_hi or bag_hi > nbags) return ParseError.BadIndex;
        // 第一轮：收集全局 zone（无 sampleID）——**它是“如同写在每个 zone 里”，即覆盖默认值**，
        // 不是相对量相加！（踩过：相加会把 `vDecay = −126tc` 加在默认 −12000 上 → 音符 1ms 就衰完）
        var bi: usize = bag_lo;
        while (bi < bag_hi) : (bi += 1) {
            const g_lo = bagGenIdx.get(ibag, bi);
            const g_hi = if (bi + 1 < nbags) bagGenIdx.get(ibag, bi + 1) else @as(u16, @intCast(igen.len / 4));
            if (g_lo > g_hi or @as(usize, g_hi) > igen.len / 4) return ParseError.BadIndex;
            var g = ZoneGens{};
            var gi: usize = g_lo;
            while (gi < g_hi) : (gi += 1) {
                const rec = igen[gi * 4 ..][0..4];
                const op: u16 = rd16(rec[0..2]);
                const val = GenVal{ .lo = rec[2], .hi = rec[3] };
                if (op == 60) continue; // endOper（保留枚举，不是流终止符，忽略） // endOper（⚠ 不是 0）
                applyGen(&g, @fromBackingInt(@intCast(op)), val);
                // §7.9：`sampleID` 必须是 zone 的最后一条 → 之后的生成器一律忽略
                if (op == @backingInt(GeneratorKind.sample_id)) break;
            }
            // 只有**第一个** zone（`bi == bag_lo`）才允许是无 sampleID 的全局 zone（§7.3/§7.7）；
            // 其余无索引 zone 必须忽略，不能覆盖已收集的全局值
            if (g.sample_id == null and bi == bag_lo) {
                globals[ii] = g;
                globals_mods[ii] = modRange(mods_imod, ibag, bi, nbags);
            }
        }
        // 第二轮：普通 zone（有 sampleID）→ **以全局 zone 为基底**，自身生成器覆盖其上
        const z_lo = n_inst_zones; // 本 instrument 的 zone 区间起点
        bi = bag_lo;
        while (bi < bag_hi) : (bi += 1) {
            const g_lo = bagGenIdx.get(ibag, bi);
            const g_hi = if (bi + 1 < nbags) bagGenIdx.get(ibag, bi + 1) else @as(u16, @intCast(igen.len / 4));
            if (g_lo > g_hi or @as(usize, g_hi) > igen.len / 4) return ParseError.BadIndex;
            var g = globals[ii]; // 全局 zone 的生成器（已带默认值的覆盖）
            var gi: usize = g_lo;
            while (gi < g_hi) : (gi += 1) {
                const rec = igen[gi * 4 ..][0..4];
                const op: u16 = rd16(rec[0..2]);
                const val = GenVal{ .lo = rec[2], .hi = rec[3] };
                // ⚠ **终止符是 60（endOper）**，不是 0！
                // 0 = `startAddrsOffset`（一个非常常见的合法生成器）——早期把 0 当终止符，
                // 导致蜂窝式丢 zone（实测：两本 GM 音源 366 个 program 只解出 2k 个 zone，多数为 0）
                if (op == 60) continue; // endOper（保留枚举，不是流终止符，忽略）
                applyGen(&g, @fromBackingInt(@intCast(op)), val);
                // §7.9：`sampleID` 必须是 zone 的最后一条 → 之后的生成器一律忽略
                if (op == @backingInt(GeneratorKind.sample_id)) break;
            }
            if (g.sample_id == null) continue; // 全局 zone（已经在第一轮收到）
            inst_zones[n_inst_zones] = .{
                .inst = @intCast(ii),
                .gens = g,
                .gmods = globals_mods[ii],
                .mods = modRange(mods_imod, ibag, bi, nbags),
            };
            n_inst_zones += 1;
        }
        inst_range[ii] = .{ .lo = z_lo, .len = n_inst_zones - z_lo };
    }

    // ── program（phdr + pbag + pgen）→ 展开成 Zone ──
    const npbags: usize = pbag.len / 4;
    // §7.2：`phdr` 同理——最后一条无条件是 EOP。
    const raw_phdr: usize = phdr.len / 38;
    if (raw_phdr < 2) return ParseError.MissingTable;
    const nprog: usize = raw_phdr - 1;
    const programs = a.alloc(Program, nprog) catch return ParseError.OutOfMemory;
    var bad_zones: usize = 0; // 被跳过的 zone 数（坏样本头 / 坏区间）
    var p_skipped: u16 = 0; // 当前 preset 的跳过数（每轮重置）
    for (0..nprog) |pi| {
        const r = phdr[pi * 38 ..][0..38];
        const name_raw = r[0..20];
        // ⚠ 名字必须**拷进 arena**：`data` 是调用方的临时缓冲（解析完就释放），
        // 直接引用会悬垂 —— 实测：加载完成后再画面板就 segfault（`bufPrint` 拷一个野指针）
        const name = a.dupe(u8, std.mem.trimEnd(u8, std.mem.sliceTo(name_raw, 0), " ")) catch return ParseError.OutOfMemory;
        const preset = rd16(r[20..22]);
        const bank = rd16(r[22..24]);
        const bag_lo = rd16(r[24..26]);
        const bag_hi = rd16(phdr[(pi + 1) * 38 ..][24..26]); // pi+1 可能是 EOP（它总存在）
        var zones = std.ArrayListUnmanaged(Zone).empty;
        var mod_pool: std.ArrayListUnmanaged(Modulator) = .empty;
        p_skipped = 0; // 每个 preset 重新计数（UI 按行标“缺 N 层”）
        if (bag_lo <= bag_hi and bag_hi <= npbags) {
            // 第一轮：**全局 preset zone**（无 instrument 生成器）。规范 §9.4：
            // 局部 zone 里出现的同一生成器必须**覆盖**全局 zone 的值（不是相加）→
            // 这里原样存下全局记录，第二轮按“局部出现过的 op”过滤后再施加。
            var global_recs = std.ArrayListUnmanaged([4]u8).empty;
            var pmod_global: []const Modulator = &.{};
            var global_pz = ZoneGens{}; // 全局 zone 的 keyRange/velRange（以前被丢掉）
            var bi: usize = bag_lo;
            while (bi < bag_hi) : (bi += 1) {
                const g_lo = bagGenIdx.get(pbag, bi);
                const g_hi = if (bi + 1 < npbags) bagGenIdx.get(pbag, bi + 1) else @as(u16, @intCast(pgen.len / 4));
                if (g_lo > g_hi or @as(usize, g_hi) > pgen.len / 4) return ParseError.BadIndex;
                var has_inst = false;
                var recs = std.ArrayListUnmanaged([4]u8).empty;
                var gi: usize = g_lo;
                while (gi < g_hi) : (gi += 1) {
                    const rec = pgen[gi * 4 ..][0..4];
                    const op: u16 = rd16(rec[0..2]);
                    if (op == 60) continue; // endOper（保留枚举，不是流终止符，忽略）
                    if (op == @backingInt(GeneratorKind.instrument)) {
                        has_inst = true;
                        break; // §7.5：`instrument` 是最后一条，后续生成器一律忽略
                    }
                    recs.append(sa, .{ rec[0], rec[1], rec[2], rec[3] }) catch return ParseError.OutOfMemory;
                }
                // §7.3：**只有首个 zone 才允许是全局 zone**；非首个且无 instrument 的必须忽略
                if (!has_inst and bi == bag_lo) {
                    pmod_global = modRange(mods_pmod, pbag, bi, npbags);
                    for (recs.items) |rec| {
                        global_recs.append(sa, rec) catch return ParseError.OutOfMemory;
                        const gop = rd16(rec[0..2]);
                        if (gop < 64) applyGen(&global_pz, @fromBackingInt(@intCast(gop)), .{ .lo = rec[2], .hi = rec[3] });
                    }
                }
            }
            // 第二轮：真正的 zone（有 instrument）→ 叠加全局相对量 + 自身相对量
            bi = bag_lo;
            while (bi < bag_hi) : (bi += 1) {
                const g_lo = bagGenIdx.get(pbag, bi);
                const g_hi = if (bi + 1 < npbags) bagGenIdx.get(pbag, bi + 1) else @as(u16, @intCast(pgen.len / 4));
                if (g_lo > g_hi or @as(usize, g_hi) > pgen.len / 4) return ParseError.BadIndex;
                // preset 级 zone：keyRange/velRange（交集）+ 其余生成器（**相加**，规范 §8.5）
                var pz = ZoneGens{};
                var rel = PresetRel{};
                var local_ops: u64 = 0; // 局部 zone 出现过的 op 位图（用于覆盖全局）
                const pmod_local: []const Modulator = modRange(mods_pmod, pbag, bi, npbags);
                var inst_id: ?u16 = null;
                var gi: usize = g_lo;
                while (gi < g_hi) : (gi += 1) {
                    const rec = pgen[gi * 4 ..][0..4];
                    const op: u16 = rd16(rec[0..2]);
                    const val = GenVal{ .lo = rec[2], .hi = rec[3] };
                    if (op == 60) continue; // endOper（保留枚举，不是流终止符，忽略） // endOper（⚠ 不是 0——见上面 igen 的注释）
                    if (op == @backingInt(GeneratorKind.instrument)) {
                        inst_id = genU16(val);
                        break; // §7.5：`instrument` 是最后一条
                    }
                    const k: GeneratorKind = @fromBackingInt(@intCast(op));
                    if (op < 64) local_ops |= @as(u64, 1) << @intCast(op);
                    applyGen(&pz, k, val);
                    applyPresetRel(&rel, k, val);
                }
                const iid = inst_id orelse continue;
                if (iid >= n_inst_records) return ParseError.BadIndex;

                // 展开：preset zone × 该 instrument 的所有 zone
                const rgi = inst_range[iid];
                for (inst_zones[rgi.lo..][0..rgi.len]) |iz| {
                    // 合并（规范 §8.5）：preset 级生成器是**相对值**，对 instrument 级**相加**；
                    // keyRange/velRange 例外——取**交集**
                    var gens = iz.gens;
                    // §9.4：**局部覆盖全局**——全局 zone 里被本局部 zone 重复指定的 op 直接丢弃
                    var g_rel = PresetRel{};
                    for (global_recs.items) |rec| {
                        const gop = rd16(rec[0..2]);
                        if (gop < 64 and (local_ops & (@as(u64, 1) << @intCast(gop))) != 0) continue;
                        if (gop < 64) applyPresetRel(&g_rel, @fromBackingInt(@intCast(gop)), .{ .lo = rec[2], .hi = rec[3] });
                    }
                    // §9.4 局部覆盖全局 → 先合成**一份** PresetRel，再一次性施加（§10.5：求和后再钳制）
                    var merged = g_rel;
                    mergeRel(&merged, rel);
                    applyPresetRelToGens(&gens, merged);
                    const zopt = zoneFromGens(gens, headers);
                    if (zopt == null) {
                        bad_zones += 1; // 坏样本头/坏区间：只跳过这个 zone，不拖垮整个库
                        p_skipped += 1;
                        continue;
                    }
                    var z = zopt.?;
                    // 调制器（§9.5.1）：
                    // ① preset 层先**局部覆盖全局**（同键替换），得到“生效的 preset 列表”
                    // ② 再把它与 instrument 列表同键 **amount 相加**
                    var plist: std.ArrayListUnmanaged(Modulator) = .empty;
                    sf2_mod.mergeInto(&plist, sa, pmod_global, true) catch return ParseError.OutOfMemory;
                    sf2_mod.mergeInto(&plist, sa, pmod_local, true) catch return ParseError.OutOfMemory;
                    var mlist: std.ArrayListUnmanaged(Modulator) = .empty;
                    sf2_mod.mergeInto(&mlist, sa, &sf2_mod.default_modulators, true) catch return ParseError.OutOfMemory;
                    sf2_mod.mergeInto(&mlist, sa, iz.gmods, true) catch return ParseError.OutOfMemory;
                    sf2_mod.mergeInto(&mlist, sa, iz.mods, true) catch return ParseError.OutOfMemory;
                    sf2_mod.mergeInto(&mlist, sa, plist.items, false) catch return ParseError.OutOfMemory;
                    z.mod_lo = @intCast(mod_pool.items.len);
                    z.mod_len = @intCast(@min(mlist.items.len, std.math.maxInt(u16)));
                    mod_pool.appendSlice(a, mlist.items) catch return ParseError.OutOfMemory;
                    // §9.4：**局部 preset zone 的范围覆盖全局**（不是三方取交集！）
                    // 以前写法 `max(z, max(pz, global_pz))` 会在“全局 64..127、局部 0..63”时
                    // 算出空区间（64..63）→ **整个力度层被静默丢弃**（实测 bug）。
                    const k_lo_src = if ((local_ops & (@as(u64, 1) << @intCast(@backingInt(GeneratorKind.key_range)))) != 0) pz.key_lo else global_pz.key_lo;
                    const k_hi_src = if ((local_ops & (@as(u64, 1) << @intCast(@backingInt(GeneratorKind.key_range)))) != 0) pz.key_hi else global_pz.key_hi;
                    const v_lo_src = if ((local_ops & (@as(u64, 1) << @intCast(@backingInt(GeneratorKind.vel_range)))) != 0) pz.vel_lo else global_pz.vel_lo;
                    const v_hi_src = if ((local_ops & (@as(u64, 1) << @intCast(@backingInt(GeneratorKind.vel_range)))) != 0) pz.vel_hi else global_pz.vel_hi;
                    z.key_lo = @max(z.key_lo, k_lo_src);
                    z.key_hi = @min(z.key_hi, k_hi_src);
                    z.vel_lo = @max(z.vel_lo, v_lo_src);
                    z.vel_hi = @min(z.vel_hi, v_hi_src);
                    if (z.key_lo > z.key_hi or z.vel_lo > z.vel_hi) continue;
                    zones.append(a, z) catch return ParseError.OutOfMemory;
                }
            }
        }
        programs[pi] = .{ .name = name, .bank = bank, .preset = preset, .zones = zones.items, .mods = mod_pool.items, .skipped = @intCast(@min(p_skipped, 65535)) };
    }

    return .{
        .arena = arena_state,
        .samples = samples,
        .samples_lo = samples_lo,
        .programs = programs,
        .n_inst_records = n_inst_records,
        .n_inst_zones = n_inst_zones,
        .n_sample_headers = headers.len,
        .n_bad_zones = bad_zones,
        .owned_file = owned,
    };
}

const InstZone = struct {
    inst: u16,
    gens: ZoneGens,
    /// 本 instrument 的**全局 zone** 的调制器（§9.5.1：局部同键替换它）
    gmods: []const Modulator = &.{},
    /// 本 zone 自己的调制器
    mods: []const Modulator = &.{},
};

/// `imod`/`pmod` → **平铺**的调制器数组（每条 10 字节）。
/// **不是**按 zone 分组：每个 zone 拥有哪些调制器由 `ibag`/`pbag` 记录的
/// **`wModNdx`（偏移 2..4）** 按 `[m_lo, m_hi)` 切片给出（§7.3/§7.4/§7.7/§7.8）。
fn parseMods(a: std.mem.Allocator, raw: []const u8) ParseError![]const Modulator {
    var list: std.ArrayListUnmanaged(Modulator) = .empty;
    var off: usize = 0;
    while (off + 10 <= raw.len) : (off += 10) {
        const rec = raw[off..][0..10];
        const m = Modulator{
            .src = rd16(rec[0..2]),
            .dest = rd16(rec[2..4]),
            .amount = @bitCast(rd16(rec[4..6])),
            .amt_src = rd16(rec[6..8]),
            .transform = rd16(rec[8..10]),
        };
        list.append(a, m) catch return ParseError.OutOfMemory; // **不过滤**：保持与原始记录 1:1 对齐
    }
    return list.items;
}

/// 取某个 bag（zone）的调制器切片：`[wModNdx(bi), wModNdx(bi+1))`。
/// 区间为空是**常态**（大多数 zone 没有自定义调制器）；越界一律当空切片（防御）。
fn modRange(mods: []const Modulator, bag: []const u8, bi: usize, n_bags: usize) []const Modulator {
    if ((bi + 1) * 4 > bag.len) return &.{};
    const lo: usize = rd16(bag[bi * 4 + 2 ..][0..2]);
    const hi: usize = if (bi + 1 < n_bags and (bi + 2) * 4 <= bag.len)
        rd16(bag[(bi + 1) * 4 + 2 ..][0..2])
    else
        mods.len;
    if (lo > hi or hi > mods.len) return &.{};
    return mods[lo..hi];
}

fn applyGen(g: *ZoneGens, kind: GeneratorKind, val: GenVal) void {
    switch (kind) {
        // ── 采样/循环偏移（§8.1.2 #0..#4 / #12 / 扩展 #45/#50）：8 个**独立**生成器，
        // 每个都是 **`=` 赋值**（§7.9：同一 zone 里重复出现同号生成器时后者覆盖前者）
        .start_addrs_offset => g.start_addrs_off = genI16(val),
        .end_addrs_offset => g.end_addrs_off = genI16(val),
        .startloop_addrs_offset => g.startloop_addrs_off = genI16(val),
        .endloop_addrs_offset => g.endloop_addrs_off = genI16(val),
        .start_addrs_coarse => g.start_addrs_coarse = genI16(val),
        .end_addrs_coarse => g.end_addrs_coarse = genI16(val),
        // §8.1.2 #15/#16 效果发送（0.1% 单位）—— 这里只存原值；
        // 钳制在 `applyPresetRelToGens` 的“inst + preset”之和处（§8.1.2 的范围作用于生成器值）
        .chorus_send => g.chorus_send = genI16(val),
        .reverb_send => g.reverb_send = genI16(val),
        .pan => g.pan = genI16(val),
        // §8.1.2 #8/#9：同理只存原值（preset 可以用负值抵消 inst 的正值）
        .initial_filter_fc => g.filter_fc = genI16(val),
        .initial_filter_q => g.filter_q_cb = genI16(val),
        .modlfo_to_filter_fc => g.modlfo_to_fc = genI16(val),
        .modenv_to_filter_fc => g.modenv_to_fc = genI16(val),
        .modlfo_to_pitch => g.modlfo_to_pitch = genI16(val),
        .vib_lfo_to_pitch => g.vib_lfo_to_pitch = genI16(val),
        .modenv_to_pitch => g.modenv_to_pitch = genI16(val),
        .modlfo_to_volume => g.modlfo_to_volume = genI16(val),
        .delay_mod_lfo => g.mod_lfo_delay_tc = genI16(val),
        .freq_mod_lfo => g.mod_lfo_freq_cents = genI16(val),
        .delay_vib_lfo => g.vib_lfo_delay_tc = genI16(val),
        .freq_vib_lfo => g.vib_lfo_freq_cents = genI16(val),
        .delay_mod_env => g.mod_env_delay_tc = genI16(val),
        .attack_mod_env => g.mod_env_attack_tc = genI16(val),
        .hold_mod_env => g.mod_env_hold_tc = genI16(val),
        .decay_mod_env => g.mod_env_decay_tc = genI16(val),
        .sustain_mod_env => g.mod_env_sustain_cb = genI16(val),
        .release_mod_env => g.mod_env_release_tc = genI16(val),
        .keynum_to_mod_env_hold => g.keynum_to_mod_hold = genI16(val),
        .keynum_to_mod_env_decay => g.keynum_to_mod_decay = genI16(val),
        .keynum_to_vol_env_hold => g.keynum_to_vol_hold = genI16(val),
        .keynum_to_vol_env_decay => g.keynum_to_vol_decay = genI16(val),
        // §8.1.2 #57：有效范围 0..127；以前取 `val.lo`，字体写 256 会绕回 0
        .exclusive_class => g.exclusive_class = @intCast(std.math.clamp(@as(i32, genI16(val)), 0, 127)),
        .delay_vol_env => g.delay_tc = genI16(val),
        .attack_vol_env => g.attack_tc = genI16(val),
        .hold_vol_env => g.hold_tc = genI16(val),
        .decay_vol_env => g.decay_tc = genI16(val),
        .sustain_vol_env => g.sustain_cb = genI16(val),
        .release_vol_env => g.release_tc = genI16(val),
        .key_range => {
            g.key_lo = val.lo;
            g.key_hi = val.hi;
        },
        .vel_range => {
            g.vel_lo = val.lo;
            g.vel_hi = val.hi;
        },
        // §8.1.2 #48：规范写 0..1440 cB。真实字体会写负值（实测鼓组 -120/-140），语义是“抵消其它层的正衰减”；
        // 合并后钳到 [0,1440] → 负值只是回到 0 dB（**不提升**：不做负衰减的增益补偿）。
        .initial_attenuation => g.atten_cb = genI16(val),
        .coarse_tune => g.coarse = genI16(val),
        .fine_tune => g.fine = genI16(val),
        .sample_id => g.sample_id = genU16(val),
        .sample_modes => g.modes = val.lo,
        .scale_tuning => g.scale = genI16(val),
        // §8.1.2 #46/#47：强制键号 / 力度（−1 = 不覆盖）
        // #46 键号合法范围 0..127（键 0 是真实存在的键）；
        // #47 力度合法范围是 **1..127**（0 在 MIDI 里是 Note-Off，不该被当成一个可用的力度）。
        .keynum => {
            const kv = genI16(val);
            g.keynum = if (kv >= 0 and kv <= 127) @intCast(kv) else null;
        },
        .velocity => {
            const vv = genI16(val);
            g.velocity = if (vv >= 1 and vv <= 127) @intCast(vv) else null;
        },
        // §8.1.2 #58：−1（0xFFFF）或越界 → 回退用采样头的 `byOriginalPitch`
        .overriding_root_key => {
            const rk = genI16(val);
            g.root_key = if (rk >= 0 and rk <= 127) @intCast(rk) else null;
        },
        .start_loop_coarse => g.startloop_addrs_coarse = genI16(val),
        .end_loop_coarse => g.endloop_addrs_coarse = genI16(val),
        // 主动忽略（v1 不做），保留分支便于以后扩展
        else => {},
    }
}

/// 绝对音分 → Hz（规范 §9.3：0 绝对音分 = 8.176 Hz；6900 = 440 Hz）
fn absCentsToHz(cents: i16) f32 {
    return 8.176 * std.math.pow(f32, 2.0, @as(f32, @floatFromInt(cents)) / 1200.0);
}

/// **preset 级的相对（相加）生成器**（规范 §8.5）。
/// 语义：preset zone 里的生成器对 instrument 级**相加**；没写 = 0（不影响）。
/// 例外：keyRange/velRange 取交集（在调用处处理）；采样偏移/循环模式/抢音组/rootKey
/// 这些是 **instrument 独有**（规范标 `+`），即使出现在 preset 级也忽略。
const PresetRel = struct {
    coarse: i16 = 0,
    fine: i16 = 0,
    scale: i16 = 0,
    atten_cb: i32 = 0,
    pan: i32 = 0,
    reverb_send: i32 = 0,
    chorus_send: i32 = 0,
    filter_fc: i32 = 0,
    filter_q_cb: i32 = 0,
    modlfo_to_fc: i16 = 0,
    modenv_to_fc: i16 = 0,
    modlfo_to_pitch: i16 = 0,
    vib_lfo_to_pitch: i16 = 0,
    modenv_to_pitch: i16 = 0,
    modlfo_to_volume: i16 = 0,
    // 音量包络
    delay_tc: i16 = 0,
    attack_tc: i16 = 0,
    hold_tc: i16 = 0,
    decay_tc: i16 = 0,
    sustain_cb: i16 = 0,
    release_tc: i16 = 0,
    // 调制包络 / LFO
    mod_env_delay_tc: i16 = 0,
    mod_env_attack_tc: i16 = 0,
    mod_env_hold_tc: i16 = 0,
    mod_env_decay_tc: i16 = 0,
    mod_env_sustain_cb: i16 = 0,
    mod_env_release_tc: i16 = 0,
    mod_lfo_delay_tc: i16 = 0,
    mod_lfo_freq_cents: i16 = 0,
    vib_lfo_delay_tc: i16 = 0,
    vib_lfo_freq_cents: i16 = 0,
    // 键号 → 包络时长
    keynum_to_vol_hold: i16 = 0,
    keynum_to_vol_decay: i16 = 0,
    keynum_to_mod_hold: i16 = 0,
    keynum_to_mod_decay: i16 = 0,
};

/// 两个相对量叠加（多个全局 zone 时用；字段全为加性）
fn mergeRel(dst: *PresetRel, src: PresetRel) void {
    const info = @typeInfo(PresetRel).@"struct";
    inline for (info.field_names) |fname| {
        @field(dst, fname) = @field(dst, fname) +| @field(src, fname);
    }
}

/// 把 preset 级生成器收集成相对量（只收 **可相加** 的那些）
fn applyPresetRel(r: *PresetRel, k: GeneratorKind, v: GenVal) void {
    const i = genI16(v);
    switch (k) {
        .coarse_tune => r.coarse = i,
        .fine_tune => r.fine = i,
        .scale_tuning => r.scale = i,
        .initial_attenuation => r.atten_cb = i,
        .pan => r.pan = i,
        // 效果发送（§8.1.2 #15/#16）：preset 级是**相加**（规范 §8.5 允许）
        .reverb_send => r.reverb_send = i,
        .chorus_send => r.chorus_send = i,
        .initial_filter_fc => r.filter_fc = i,
        .initial_filter_q => r.filter_q_cb = i,
        .modlfo_to_filter_fc => r.modlfo_to_fc = i,
        .modenv_to_filter_fc => r.modenv_to_fc = i,
        .modlfo_to_pitch => r.modlfo_to_pitch = i,
        .vib_lfo_to_pitch => r.vib_lfo_to_pitch = i,
        .modenv_to_pitch => r.modenv_to_pitch = i,
        .modlfo_to_volume => r.modlfo_to_volume = i,
        .delay_vol_env => r.delay_tc = i,
        .attack_vol_env => r.attack_tc = i,
        .hold_vol_env => r.hold_tc = i,
        .decay_vol_env => r.decay_tc = i,
        .sustain_vol_env => r.sustain_cb = i,
        .release_vol_env => r.release_tc = i,
        .delay_mod_env => r.mod_env_delay_tc = i,
        .attack_mod_env => r.mod_env_attack_tc = i,
        .hold_mod_env => r.mod_env_hold_tc = i,
        .decay_mod_env => r.mod_env_decay_tc = i,
        .sustain_mod_env => r.mod_env_sustain_cb = i,
        .release_mod_env => r.mod_env_release_tc = i,
        .delay_mod_lfo => r.mod_lfo_delay_tc = i,
        .freq_mod_lfo => r.mod_lfo_freq_cents = i,
        .delay_vib_lfo => r.vib_lfo_delay_tc = i,
        .freq_vib_lfo => r.vib_lfo_freq_cents = i,
        .keynum_to_vol_env_hold => r.keynum_to_vol_hold = i,
        .keynum_to_vol_env_decay => r.keynum_to_vol_decay = i,
        .keynum_to_mod_env_hold => r.keynum_to_mod_hold = i,
        .keynum_to_mod_env_decay => r.keynum_to_mod_decay = i,
        // 其余（采样偏移/循环模式/抢音组/rootKey/sampleID 等）= instrument 独有 → 忽略
        else => {},
    }
}

/// 把相对量**相加**进 instrument 级生成器，并按规范范围钳制
fn applyPresetRelToGens(g: *ZoneGens, r: PresetRel) void {
    const addClamp = struct {
        fn f(base: i64, rel: i16, lo: i64, hi: i64) i16 {
            return @intCast(std.math.clamp(base + @as(i64, rel), lo, hi));
        }
    }.f;
    g.coarse = addClamp(g.coarse, r.coarse, -120, 120);
    g.fine = g.fine +| r.fine; // §8.1.2 #52 的 ±99 是**单个生成器**的表示区间，不是总和上限：
    // preset 叠 instrument（如各 +60 的失谐叠层）必须得到 +120，钳 ±99 会直接走音 21 音分。
    // 采样头 `chPitchCorrection` 也在 `zoneFromGens` 里不钳地叠上去。
    g.scale = addClamp(g.scale, r.scale, 0, 1200);
    // 六个“求和后钳一次”的字段（§8.1.2 的范围作用于 inst + preset 之和）：
    // `applyGen` 读 inst 级时**不钳**（否则 preset 负值抵消 inst 正值的写法会失效），
    // 在这里相加后统一钳；`audio.zig` 再在叠加完调制器后钳第二次（§10.5）。
    g.atten_cb = @intCast(std.math.clamp(@as(i64, g.atten_cb) + r.atten_cb, 0, 1440));
    g.pan = @intCast(std.math.clamp(@as(i64, g.pan) + r.pan, -500, 500));
    g.reverb_send = @intCast(std.math.clamp(@as(i64, g.reverb_send) + r.reverb_send, 0, 1000));
    g.chorus_send = @intCast(std.math.clamp(@as(i64, g.chorus_send) + r.chorus_send, 0, 1000));
    g.filter_fc = @intCast(std.math.clamp(@as(i64, g.filter_fc) + r.filter_fc, 1500, 13500));
    g.filter_q_cb = @intCast(std.math.clamp(@as(i64, g.filter_q_cb) + r.filter_q_cb, 0, 960));
    g.modlfo_to_fc = addClamp(g.modlfo_to_fc, r.modlfo_to_fc, -12000, 12000);
    g.modenv_to_fc = addClamp(g.modenv_to_fc, r.modenv_to_fc, -12000, 12000);
    g.modlfo_to_pitch = addClamp(g.modlfo_to_pitch, r.modlfo_to_pitch, -12000, 12000);
    g.vib_lfo_to_pitch = addClamp(g.vib_lfo_to_pitch, r.vib_lfo_to_pitch, -12000, 12000);
    g.modenv_to_pitch = addClamp(g.modenv_to_pitch, r.modenv_to_pitch, -12000, 12000);
    g.modlfo_to_volume = addClamp(g.modlfo_to_volume, r.modlfo_to_volume, -960, 960);
    g.delay_tc = addClamp(g.delay_tc, r.delay_tc, -32768, 5000);
    g.attack_tc = addClamp(g.attack_tc, r.attack_tc, -32768, 8000);
    g.hold_tc = addClamp(g.hold_tc, r.hold_tc, -32768, 5000);
    g.decay_tc = addClamp(g.decay_tc, r.decay_tc, -32768, 8000);
    g.sustain_cb = @intCast(std.math.clamp(@as(i64, g.sustain_cb) + r.sustain_cb, 0, 1440));
    g.release_tc = addClamp(g.release_tc, r.release_tc, -32768, 8000);
    g.mod_env_delay_tc = addClamp(g.mod_env_delay_tc, r.mod_env_delay_tc, -32768, 5000);
    g.mod_env_attack_tc = addClamp(g.mod_env_attack_tc, r.mod_env_attack_tc, -32768, 8000);
    g.mod_env_hold_tc = addClamp(g.mod_env_hold_tc, r.mod_env_hold_tc, -32768, 5000);
    g.mod_env_decay_tc = addClamp(g.mod_env_decay_tc, r.mod_env_decay_tc, -32768, 8000);
    // `sustainModEnv` 单位是 **0.1%**（0..1000），不是 cB → 合并后钳 0..1000
    g.mod_env_sustain_cb = @intCast(std.math.clamp(@as(i64, g.mod_env_sustain_cb) + r.mod_env_sustain_cb, 0, 1000));
    g.mod_env_release_tc = addClamp(g.mod_env_release_tc, r.mod_env_release_tc, -32768, 8000);
    g.mod_lfo_delay_tc = addClamp(g.mod_lfo_delay_tc, r.mod_lfo_delay_tc, -32768, 5000);
    g.mod_lfo_freq_cents = addClamp(g.mod_lfo_freq_cents, r.mod_lfo_freq_cents, -16000, 4500);
    g.vib_lfo_delay_tc = addClamp(g.vib_lfo_delay_tc, r.vib_lfo_delay_tc, -32768, 5000);
    g.vib_lfo_freq_cents = addClamp(g.vib_lfo_freq_cents, r.vib_lfo_freq_cents, -16000, 4500);
    g.keynum_to_vol_hold = addClamp(g.keynum_to_vol_hold, r.keynum_to_vol_hold, -1200, 1200);
    g.keynum_to_vol_decay = addClamp(g.keynum_to_vol_decay, r.keynum_to_vol_decay, -1200, 1200);
    g.keynum_to_mod_hold = addClamp(g.keynum_to_mod_hold, r.keynum_to_mod_hold, -1200, 1200);
    g.keynum_to_mod_decay = addClamp(g.keynum_to_mod_decay, r.keynum_to_mod_decay, -1200, 1200);
}

/// 把 instrument 级 zone + 采样头折算成可播放的 `Zone`（偏移应用到绝对帧下标）
/// 把 fine/coarse 两个生成器合成 1 样本为单位的偏移（§8.1.2 #0..#4/#12/#45/#50）。
/// 生成器值先各自合法，sum 才按样本使用 → 用 i32 装，不会溢出。
fn offOf(fine: i16, coarse: i16) i64 {
    return @as(i64, fine) + @as(i64, coarse) * 32768;
}

fn zoneFromGens(g: ZoneGens, headers: []const SampleHeader) ?Zone {
    const sid = g.sample_id orelse return null;
    if (sid >= headers.len) {
        if (sf2Debug()) std.debug.print("[sf2] zone: sample_id {d} >= headers {d}\n", .{ sid, headers.len });
        return null;
    }
    const h = headers[sid];
    if (h.bad) return null; // 坏/ROM 样本头 → 调用方计数并跳过这个 zone

    // ── **开区间 → 闭区间**（规范原文）──
    // `dwEnd` = “该样本后面那 46 个零值的第一个”；`dwEndloop` = “循环后第一个数据点
    // （等价于循环起点的那个）”。两者都是**开区间**；我们内部用闭区间（`len = end-start+1`）
    // → 这里各减 1。不减的后果：每层多读 1 帧，且循环末尾多带一个零点（循环处可听到“咔”）。
    // **全程有符号**（i64）：生成器的采样/循环偏移可以是负的
    const h_start: i64 = h.start;
    const h_end: i64 = h.end; // 开区间右界（规范：`dwEnd` = 数据后面那个零值的下标）
    var s_start = h_start + offOf(g.start_addrs_off, g.start_addrs_coarse);
    var s_end_excl = h_end + offOf(g.end_addrs_off, g.end_addrs_coarse);
    s_start = std.math.clamp(s_start, h_start, h_end - 1);
    s_end_excl = std.math.clamp(s_end_excl, s_start + 1, h_end);
    // 循环点：算出越界（真实字体里见过把循环推到样本外的垃圾偏移）→ 退回样本头自带的循环
    var l_start = @as(i64, h.loop_start) + offOf(g.startloop_addrs_off, g.startloop_addrs_coarse);
    var l_end_excl = @as(i64, h.loop_end) + offOf(g.endloop_addrs_off, g.endloop_addrs_coarse);
    if (l_start < s_start or l_end_excl > s_end_excl or l_end_excl <= l_start) {
        l_start = @as(i64, h.loop_start);
        l_end_excl = @as(i64, h.loop_end);
    }
    l_start = std.math.clamp(l_start, s_start, s_end_excl - 1);
    l_end_excl = std.math.clamp(l_end_excl, l_start + 1, s_end_excl);
    const s_end = s_end_excl - 1; // 闭区间
    const l_end = l_end_excl - 1; // 闭区间
    if (s_end > std.math.maxInt(u32) or l_end > std.math.maxInt(u32)) return null;

    return .{
        .start = @intCast(s_start),
        .end = @intCast(s_end),
        .loop_start = @intCast(std.math.clamp(l_start, s_start, s_end)),
        .loop_end = @intCast(l_end),
        .sample_rate = h.sample_rate,
        .root_key = g.root_key orelse h.original_pitch,
        // 采样头自带的音分修正（`chPitchCorrection`：录制不准时的补偿）必须叠加——
        // 以前漏了，有的样本会高/低几音分
        .fine = g.fine +| h.pitch_correction,
        // §8.1.2 #46/#47：强制键号/力度（null = 用真实值）
        .keynum = g.keynum,
        .velocity = g.velocity,
        .key_lo = g.key_lo,
        .key_hi = g.key_hi,
        .vel_lo = g.vel_lo,
        .vel_hi = g.vel_hi,
        .coarse = g.coarse,
        // `scaleTuning`：**0 是合法值**（“不跟随键高”，鼓类采样常用）；规范范围 0..1200
        .scale = std.math.clamp(g.scale, 0, 1200),
        // 六个字段在这里再钳一次作保险（主钳制在 `applyPresetRelToGens` 的和处）
        .atten_cb = @intCast(std.math.clamp(g.atten_cb, 0, 1440)),
        .pan = @intCast(std.math.clamp(g.pan, -500, 500)),
        .reverb_send = @intCast(std.math.clamp(g.reverb_send, 0, 1000)),
        .chorus_send = @intCast(std.math.clamp(g.chorus_send, 0, 1000)),
        .filter_fc = @intCast(std.math.clamp(g.filter_fc, 1500, 13500)),
        .filter_q_cb = @intCast(std.math.clamp(g.filter_q_cb, 0, 960)),
        .modenv_to_fc = g.modenv_to_fc,
        .modlfo_to_fc = g.modlfo_to_fc,
        .mod_lfo_to_pitch = g.modlfo_to_pitch,
        .vib_lfo_to_pitch = g.vib_lfo_to_pitch,
        .mod_env_to_pitch = g.modenv_to_pitch,
        .mod_lfo_to_vol_cb = g.modlfo_to_volume,
        .mod_lfo_delay = tcToDelaySec(g.mod_lfo_delay_tc),
        .mod_lfo_freq_hz = absCentsToHz(g.mod_lfo_freq_cents),
        .vib_lfo_delay = tcToDelaySec(g.vib_lfo_delay_tc),
        .vib_lfo_freq_hz = absCentsToHz(g.vib_lfo_freq_cents),
        .mod_env_delay = tcToDelaySec(g.mod_env_delay_tc),
        .mod_env_attack = tcToSec(g.mod_env_attack_tc),
        .mod_env_hold = tcToSec(g.mod_env_hold_tc),
        .mod_env_decay = tcToSec(g.mod_env_decay_tc),
        .mod_env_sustain = modEnvSustainLevel(g.mod_env_sustain_cb),
        .mod_env_release = tcToSec(g.mod_env_release_tc),
        .keynum_to_vol_hold = g.keynum_to_vol_hold,
        .keynum_to_vol_decay = g.keynum_to_vol_decay,
        .keynum_to_mod_hold = g.keynum_to_mod_hold,
        .keynum_to_mod_decay = g.keynum_to_mod_decay,
        .exclusive_class = g.exclusive_class,
        // §8.1.2 #54：只有**低 2 位**是循环模式；2 = 未使用（按无循环）、高位忽略。
        // 以前只认 1/3，字体写 5（= 0b101，低两位 = 1）会被当成无循环。
        .modes = switch (g.modes & 0x03) {
            1 => 1,
            3 => 3,
            else => 0,
        },
        // 立体声在 SF2 里是**两条独立样本头**（非交错）→ 不需要 `stride` 字段
        .env_delay = tcToDelaySec(g.delay_tc),
        .env_attack = tcToSec(g.attack_tc),
        .env_hold = tcToSec(g.hold_tc),
        .env_decay = tcToSec(g.decay_tc),
        .env_sustain = cbToGain(g.sustain_cb),
        .env_release = tcToSec(g.release_tc),
    };
}

// ───────────────────────────── 测试 ─────────────────────────────

/// 构造一个极小的合法 SF2（1 program / 1 preset zone / 1 instrument / 2 instrument zone /
/// 1 个 100 帧的循环采样）——用来测解析而无需真实音源文件。
fn buildTestSf2(allocator: std.mem.Allocator) ![]u8 {
    return buildTestSf2Opt2(allocator, false, 1);
}

/// 给**其它模块的测试**用：生成一个最小合法 `.sf2` 文件字节（含 INFO/INAM + sdta + pdta）。
pub fn testFixture(allocator: std.mem.Allocator) ![]u8 {
    return buildTestSf2Opt2(allocator, false, 1);
}

/// 同上，但可选带 **`sm24`**（24-bit 低 8 位块，规范 §6.2/§7.9）
fn buildTestSf2Opt(allocator: std.mem.Allocator, with_sm24: bool) ![]u8 {
    return buildTestSf2Opt2(allocator, with_sm24, 1);
}

/// 同上，可指定 `sfSampleType`（1 = mono；2/4/8 = 右/左/链接声道）
fn buildTestSf2Opt2(allocator: std.mem.Allocator, with_sm24: bool, sample_type: u16) ![]u8 {
    var body = std.ArrayListUnmanaged(u8).empty;
    defer body.deinit(allocator);
    const w = struct {
        fn w16le(l: *std.ArrayListUnmanaged(u8), al: std.mem.Allocator, v: u16) !void {
            try l.append(al, @intCast(v & 0xFF));
            try l.append(al, @intCast(v >> 8));
        }
        fn w32le(l: *std.ArrayListUnmanaged(u8), al: std.mem.Allocator, v: u32) !void {
            try l.append(al, @intCast(v & 0xFF));
            try l.append(al, @intCast((v >> 8) & 0xFF));
            try l.append(al, @intCast((v >> 16) & 0xFF));
            try l.append(al, @intCast((v >> 24) & 0xFF));
        }
        fn chunk(al: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), id: []const u8, payload: []const u8) !void {
            try out.appendSlice(al, id);
            try w32le(out, al, @intCast(payload.len));
            try out.appendSlice(al, payload);
            if (payload.len % 2 == 1) try out.append(al, 0);
        }
    };

    // smpl：100 帧 i16（全 0）；可选 sm24：同 100 字节（低 8 位）
    var smpl = std.ArrayListUnmanaged(u8).empty;
    defer smpl.deinit(allocator);
    try smpl.appendNTimes(allocator, 0, 200);
    var sm24 = std.ArrayListUnmanaged(u8).empty;
    defer sm24.deinit(allocator);
    if (with_sm24) try sm24.appendNTimes(allocator, 0, 100);

    // phdr：1 条 + 终止条（指向 pbag 末尾）
    var phdr = std.ArrayListUnmanaged(u8).empty;
    defer phdr.deinit(allocator);
    try phdr.appendNTimes(allocator, 0, 20);
    @memcpy(phdr.items[0..4], "Pno1");
    try w.w16le(&phdr, allocator, 0); // preset
    try w.w16le(&phdr, allocator, 0); // bank
    try w.w16le(&phdr, allocator, 0); // bagNdx
    try w.w32le(&phdr, allocator, 0);
    try w.w32le(&phdr, allocator, 0);
    try w.w32le(&phdr, allocator, 0);
    // 终止
    try phdr.appendNTimes(allocator, 0, 20);
    try w.w16le(&phdr, allocator, 0);
    try w.w16le(&phdr, allocator, 0);
    try w.w16le(&phdr, allocator, 1); // 末尾 = 1 个 pbag
    try w.w32le(&phdr, allocator, 0);
    try w.w32le(&phdr, allocator, 0);
    try w.w32le(&phdr, allocator, 0);

    // pbag：2 条（zone0 = gen 起点 0；终止 = gen 起点 5）
    var pbag = std.ArrayListUnmanaged(u8).empty;
    defer pbag.deinit(allocator);
    try w.w16le(&pbag, allocator, 0);
    try w.w16le(&pbag, allocator, 0);
    try w.w16le(&pbag, allocator, 4);
    try w.w16le(&pbag, allocator, 0);

    // pgen（**preset 级相对量**，规范 §8.5 相加）：
    //   [pan=+200] [initialAttenuation=+100] [attackVolEnv=+1200] [instrument=0（**§7.5：最后一条**）]
    var pgen = std.ArrayListUnmanaged(u8).empty;
    defer pgen.deinit(allocator);
    try w.w16le(&pgen, allocator, 17); // pan
    try pgen.append(allocator, 0xC8); // lo = 200
    try pgen.append(allocator, 0x00); // hi
    try w.w16le(&pgen, allocator, 48); // initialAttenuation
    try pgen.append(allocator, 100); // lo = 100 cB
    try pgen.append(allocator, 0);
    try w.w16le(&pgen, allocator, 34); // attackVolEnv
    try pgen.append(allocator, 0xB0); // lo = 1200 timecent
    try pgen.append(allocator, 0x04);
    try w.w16le(&pgen, allocator, 41); // instrument（**最后一条**）
    try w.w16le(&pgen, allocator, 0);

    // inst：1 条 + 终止
    var inst = std.ArrayListUnmanaged(u8).empty;
    defer inst.deinit(allocator);
    try inst.appendNTimes(allocator, 0, 20);
    @memcpy(inst.items[0..5], "Inst1");
    try w.w16le(&inst, allocator, 0); // bagNdx
    try inst.appendNTimes(allocator, 0, 20);
    try w.w16le(&inst, allocator, 2); // 终止 bagNdx = 终止 bag 的下标（3 条 ibag → 2）

    // ibag：3 条（zone0 gen 起点 0；zone1 gen 起点 6；终止 gen 起点 7）
    var ibag = std.ArrayListUnmanaged(u8).empty;
    defer ibag.deinit(allocator);
    try w.w16le(&ibag, allocator, 0);
    try w.w16le(&ibag, allocator, 0);
    try w.w16le(&ibag, allocator, 5);
    try w.w16le(&ibag, allocator, 0);
    try w.w16le(&ibag, allocator, 6);
    try w.w16le(&ibag, allocator, 0);

    // igen：zone0 = coarseTune(51)=+2 + initialFilterFc(8)=9000 + initialFilterQ(9)=60
    //                + modEnvToFilterFc(11)=1200 + sampleID(53)=0（**§7.9：最后一条**）
    // 注：生成器 amount 是 **lo, hi 两字节**（lo 在前）；带符号值要按小端写
    var igen = std.ArrayListUnmanaged(u8).empty;
    defer igen.deinit(allocator);
    try w.w16le(&igen, allocator, 51); // op = coarseTune
    try igen.append(allocator, 2); // lo = 2（带符号 i16 的小端写法）
    try igen.append(allocator, 0); // hi
    try w.w16le(&igen, allocator, 8); // op = initialFilterFc
    try igen.append(allocator, 0x28); // lo = 9000 & 0xFF（9000 绝对音分 ≈ 8.2 kHz）
    try igen.append(allocator, 0x23); // hi = 9000 >> 8
    try w.w16le(&igen, allocator, 9); // op = initialFilterQ（cB）
    try igen.append(allocator, 60); // lo = 60 cB
    try igen.append(allocator, 0); // hi
    try w.w16le(&igen, allocator, 11); // op = modEnvToFilterFc（音分）
    try igen.append(allocator, 0xB0); // lo = 1200 & 0xFF
    try igen.append(allocator, 0x04); // hi = 1200 >> 8
    try w.w16le(&igen, allocator, 53); // op = sampleID（**最后一条**）
    try igen.append(allocator, 0); // lo
    try igen.append(allocator, 0); // hi
    try w.w16le(&igen, allocator, 60); // zone1 的 endOper
    try w.w16le(&igen, allocator, 0);

    // shdr：1 条 + 终止
    var shdr = std.ArrayListUnmanaged(u8).empty;
    defer shdr.deinit(allocator);
    try shdr.appendNTimes(allocator, 0, 20);
    @memcpy(shdr.items[0..4], "Smp1");
    try w.w32le(&shdr, allocator, 0); // start
    // **规范：dwEnd / dwEndloop 是开区间**（dwEnd = “样本后那 46 个零的第一个”）→ 写 100 / 81
    try w.w32le(&shdr, allocator, 100); // end（开区间：覆盖帧 0..99）
    try w.w32le(&shdr, allocator, 10); // startLoop
    try w.w32le(&shdr, allocator, 81); // endLoop（开区间：循环帧 10..80）
    try w.w32le(&shdr, allocator, 44100);
    try shdr.append(allocator, 60); // originalPitch
    try shdr.append(allocator, 0); // pitchCorrection
    try w.w16le(&shdr, allocator, 0); // sampleLink
    try w.w16le(&shdr, allocator, sample_type); // sampleType（1 = mono；4 = 左声道）
    try shdr.appendNTimes(allocator, 0, 46); // 终止条

    // 组装 pdta / sdta / RIFF
    var pdta = std.ArrayListUnmanaged(u8).empty;
    defer pdta.deinit(allocator);
    try pdta.appendSlice(allocator, "pdta");
    try w.chunk(allocator, &pdta, "phdr", phdr.items);
    try w.chunk(allocator, &pdta, "pbag", pbag.items);
    try w.chunk(allocator, &pdta, "pmod", &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }); // sfModList = **10 字节**
    try w.chunk(allocator, &pdta, "pgen", pgen.items);
    try w.chunk(allocator, &pdta, "inst", inst.items);
    try w.chunk(allocator, &pdta, "ibag", ibag.items);
    try w.chunk(allocator, &pdta, "imod", &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }); // sfModList = **10 字节**
    try w.chunk(allocator, &pdta, "igen", igen.items);
    try w.chunk(allocator, &pdta, "shdr", shdr.items);

    var sdta = std.ArrayListUnmanaged(u8).empty;
    defer sdta.deinit(allocator);
    try sdta.appendSlice(allocator, "sdta");
    try w.chunk(allocator, &sdta, "smpl", smpl.items);
    if (with_sm24) try w.chunk(allocator, &sdta, "sm24", sm24.items);

    var list_pdta = std.ArrayListUnmanaged(u8).empty;
    defer list_pdta.deinit(allocator);
    try w.chunk(allocator, &list_pdta, "LIST", pdta.items);
    var list_sdta = std.ArrayListUnmanaged(u8).empty;
    defer list_sdta.deinit(allocator);
    try w.chunk(allocator, &list_sdta, "LIST", sdta.items);

    var payload = std.ArrayListUnmanaged(u8).empty;
    defer payload.deinit(allocator);
    try payload.appendSlice(allocator, "sfbk");
    // 规范 §6.1：`LIST` + 类型 `INFO`。
    // ⚠ 以前这里用了 `blk:` 里的局部 ArrayList + `break :blk info.items`，而局部 `defer deinit`
    // 在 break 后立即释放 → 外层拷到的是**已释放内存**（解析素不读 INFO 所以一直没暴露）。
    var list_info = std.ArrayListUnmanaged(u8).empty;
    defer list_info.deinit(allocator);
    try list_info.appendSlice(allocator, "INFO");
    try w.chunk(allocator, &list_info, "ifil", &[_]u8{ 2, 0, 4, 0 }); // major=2 minor=4（小端）
    // `INAM` = 库名（规范 §6.1；扫描列表的显式名字优先取它）
    try w.chunk(allocator, &list_info, "INAM", "Test Bank\x00");
    try w.chunk(allocator, &payload, "LIST", list_info.items);
    try payload.appendSlice(allocator, list_sdta.items);
    try payload.appendSlice(allocator, list_pdta.items);

    try body.appendSlice(allocator, "RIFF");
    try w.w32le(&body, allocator, @intCast(payload.items.len));
    try body.appendSlice(allocator, payload.items);
    return body.toOwnedSlice(allocator);
}

test "sf2: 解析最小音源——program/zone/采样区间/循环/调音" {
    const al = std.testing.allocator;
    const bytes = try buildTestSf2(al);
    defer al.free(bytes);

    var bank = try parse(al, bytes);
    defer bank.deinit();

    try std.testing.expectEqual(@as(usize, 1), bank.programs.len);
    const p = bank.programs[0];
    try std.testing.expectEqualStrings("Pno1", p.name);
    try std.testing.expectEqual(@as(u16, 0), p.bank);
    try std.testing.expectEqual(@as(u16, 0), p.preset);
    try std.testing.expectEqual(@as(usize, 100), bank.samples.len);

    // 只有一个有 sampleID 的 instrument zone（另一条是空 zone，被跳过）
    try std.testing.expectEqual(@as(usize, 1), p.zones.len);
    const z = p.zones[0];
    try std.testing.expectEqual(@as(u32, 0), z.start);
    // 内部统一用**闭区间**（音频侧 len = end-start+1）：开区间的 100 → 闭区间的 99
    try std.testing.expectEqual(@as(u32, 99), z.end);
    try std.testing.expectEqual(@as(u32, 10), z.loop_start);
    try std.testing.expectEqual(@as(u32, 80), z.loop_end);
    try std.testing.expectEqual(@as(u8, 60), z.root_key);
    try std.testing.expectEqual(@as(i16, 2), z.coarse); // coarseTune=2
    try std.testing.expectEqual(@as(u32, 44100), z.sample_rate);
    // 滤波生成器（**已解析、DSP 未实现**）：截止 9000 绝对音分、谐振 60 cB、包络→截止 1200 音分
    try std.testing.expectEqual(@as(u16, 9000), z.filter_fc);
    try std.testing.expectEqual(@as(u16, 60), z.filter_q_cb);
    try std.testing.expectEqual(@as(i16, 1200), z.modenv_to_fc);

    // **preset 级相对量相加**（规范 §8.5）：iffixture 里 preset zone 写了 pan+200、
    // attenuation+100、attackVolEnv+1200 → 必须体现在最终 zone 上
    try std.testing.expectEqual(@as(i16, 200), z.pan);
    try std.testing.expectEqual(@as(u16, 100), z.atten_cb);
    // attack：instrument 级默认 −12000 tc（≈0.98ms→钳到 1ms）+ 1200 tc → ≈ 1.95 ms
    try std.testing.expectApproxEqAbs(@as(f32, 0.00195), z.env_attack, 0.0005);

    // zone → 播放表
    const t = try buildTable(al, &bank, 0);
    defer {
        t.deinit();
        al.destroy(t);
    }
    try std.testing.expectEqual(@as(usize, 1), t.zones.len);
    try std.testing.expectEqual(@as(usize, 100), t.samples.len);

    // ⚠ **所有切片都不许指向源文件缓冲**（否则释放后悬垂 → 画面板时 segfault，实测）
    const src_lo = @intFromPtr(bytes.ptr);
    const src_hi = src_lo + bytes.len;
    const in_src = struct {
        fn f(sl: []const u8, lo: usize, hi: usize) bool {
            if (sl.len == 0) return false;
            const a = @intFromPtr(sl.ptr);
            return a >= lo and a < hi;
        }
    }.f;
    try std.testing.expect(!in_src(bank.programs[0].name, src_lo, src_hi));
    // S1 零拷贝：`bank.samples` 现在是**指向文件字节的视图**（不再拷贝一份），
    // 所以它必然落在原缓冲里；寿命由调用方/`parseOwned`（Bank 接管缓冲）保证。
    try std.testing.expect(in_src(std.mem.sliceAsBytes(bank.samples), src_lo, src_hi));
}

test "sf2: 坏文件/截断/不支持——全部走明确错误，不 panic" {
    const al = std.testing.allocator;
    const good = try buildTestSf2(al);
    defer al.free(good);

    try std.testing.expectError(ParseError.BadRiff, parse(al, "not a riff file at all"));
    try std.testing.expectError(ParseError.BadRiff, parse(al, ""));

    // 截断到一半：必须报错而不是越界读
    const half = good[0 .. good.len / 2];
    const r = parse(al, half);
    try std.testing.expect(r == ParseError.BadRiff or r == ParseError.TruncatedChunk or r == ParseError.MissingTable);
}

test "sf2: 真实文件冒烟（`SAWDUST_SF2_SMOKE=<path>`）" {
    // 只在显式给了环境变量时跑（测试不依赖用户机器的绝对路径）
    const path_z = std.c.getenv("SAWDUST_SF2_SMOKE") orelse return;
    const path = std.mem.span(path_z);
    const data = std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.heap.page_allocator, .unlimited) catch |e| {
        std.debug.print("sf2 smoke: 读取失败 {s}: {s}\n", .{ path, @errorName(e) });
        return error.SkipZigTest;
    };
    defer std.heap.page_allocator.free(data);
    var bank = parse(std.heap.page_allocator, data) catch |e| {
        std.debug.print("sf2 smoke: 解析失败 {s}: {s}\n", .{ path, @errorName(e) });
        return e;
    };
    defer {
        bank.deinit();
        // arena 自己用 page_allocator（parse 传入的那个）
    }
    std.debug.print("sf2 smoke: {s}\n  programs={d} samples={d} inst_rec={d} inst_zones={d} headers={d}\n", .{
        path,
        bank.programs.len,
        bank.samples.len,
        bank.n_inst_records,
        bank.n_inst_zones,
        bank.n_sample_headers,
    });
    var n_zones: usize = 0;
    var with_loop: usize = 0;
    var filtered: usize = 0; // 会被低通滤波**听出来**的 zone（截止 < 20kHz 或有谐振）
    var with_modenv_fc: usize = 0; // 还要求调制包络/LFO 扫滤波的
    for (bank.programs) |p| {
        n_zones += p.zones.len;
        for (p.zones) |z| {
            if (z.modes != 0) with_loop += 1;
            if (z.filter_fc < 13500 or z.filter_q_cb > 0) filtered += 1;
            if (z.modenv_to_fc != 0 or z.modlfo_to_fc != 0) with_modenv_fc += 1;
            try std.testing.expect(z.end < bank.samples.len);
            try std.testing.expect(z.start <= z.end);
        }
    }
    std.debug.print("  zones={d} loop_zones={d} p0='{s}' (bank {d} prog {d}) zones={d}\n" ++
        "  低通滤波相关：截止<20kHz 或 有谐振 = {d}/{d} zone；要求包络/LFO 扫滤波 = {d}\n", .{
        n_zones,
        with_loop,
        bank.programs[0].name,
        bank.programs[0].bank,
        bank.programs[0].preset,
        bank.programs[0].zones.len,
        filtered,
        n_zones,
        with_modenv_fc,
    });
    // 诊断：前 6 个 program 的 zone 数（`SAWDUST_SF2_DEBUG=1` 时打印）
    if (sf2Debug()) {
        var di: usize = 0;
        while (di < 6 and di < bank.programs.len) : (di += 1) {
            const p = bank.programs[di];
            std.debug.print("   p{d}: '{s}' bank={d} prog={d} zones={d}\n", .{ di, p.name, p.bank, p.preset, p.zones.len });
        }
    }
    try std.testing.expect(bank.programs.len > 0);
    try std.testing.expect(n_zones > 0);
    // **全局 zone 生效的回归**：两本真实音源都有用全局 preset zone 设滤波的音色；
    // 如果全局 zone 被跳过，这里会是 0（曾被这么漏过）。
    try std.testing.expect(filtered > 0);

    // 列表排序（默认 bank 升序 / Name）——真音源上看前 3 个',}
    {
        var ord_buf: [4096]u32 = undefined;
        const nb = programOrder(&bank, "", .{}, &ord_buf);
        std.debug.print("  bank 序前3：", .{});
        for (ord_buf[0..@min(3, nb)]) |pi| {
            const p = bank.programs[pi];
            std.debug.print("[{d}:{d}]{s} ", .{ p.bank, p.preset, p.name });
        }
        const nn = programOrder(&bank, "", .{ .key = .name }, &ord_buf);
        std.debug.print(" | Name 序前3：", .{});
        for (ord_buf[0..@min(3, nn)]) |pi| std.debug.print("{s} ", .{bank.programs[pi].name});
        std.debug.print("\n", .{});
    }
}

test "sf2: 缓存引用计数——归零销毁 Bank（含 arena）/退役后 stray unref 不崩" {
    const a = std.testing.allocator;
    var cache = Cache{ .allocator = a };
    defer cache.deinit();

    // 造两个最小 bank（带一段 arena 分配——用来抓“忘了 bank.deinit()”的泄漏）
    const mk = struct {
        fn f(al: std.mem.Allocator) !*Bank {
            var arena = std.heap.ArenaAllocator.init(al);
            const aa = arena.allocator();
            _ = try aa.alloc(u8, 32); // 模拟 samples/zones 占的 arena
            const b = try al.create(Bank);
            b.* = .{ .arena = arena };
            return b;
        }
    }.f;
    const b1 = try mk(a);
    const cached = try cache.keep("k1", b1);
    try std.testing.expectEqual(@as(u32, 1), cache.items.items[0].refs);

    // 同 key 重复 keep：旧的那份被丢弃，复用缓存里的（refs = 2）
    const b2 = try mk(a);
    const again = try cache.keep("k1", b2);
    try std.testing.expectEqual(cached, again);
    try std.testing.expectEqual(@as(u32, 2), cache.items.items[0].refs);

    // 按 key / 按指针各取一份 → 归零前不销毁
    try std.testing.expectEqual(cached, cache.ref("k1").?);
    cache.refPtr(cached);
    try std.testing.expectEqual(@as(u32, 4), cache.items.items[0].refs);

    // 逐个归还：前三次只减计数，第四次销毁并从缓存移出
    cache.unref(cached);
    cache.unref(cached);
    cache.unref(cached);
    try std.testing.expectEqual(@as(u32, 1), cache.items.items[0].refs);
    cache.unref(cached);
    try std.testing.expectEqual(@as(usize, 0), cache.items.items.len);

    // ⚠ 退出路径实测：cache.deinit 之后再 stray unref 曾遍历已释放内存 → segfault
    cache.deinit();
    cache.unref(cached); // 空表 → no-op（不得崩）
    cache.deinit(); // 可重入
}

test "sf2: 音色列表——Bank/Patch/Name 三种排序 + 搜索过滤（名字与 bank/program 数字）" {
    const programs = [_]Program{
        // **文件里的顺序故意乱**（真实音源也不保证有序）
        .{ .name = "delta", .bank = 1, .preset = 5 },
        .{ .name = "Alpha", .bank = 0, .preset = 40 },
        .{ .name = "charlie", .bank = 0, .preset = 1 },
        .{ .name = "Bravo", .bank = 0, .preset = 0 },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bank = Bank{ .arena = arena, .programs = &programs };

    var buf: [8]u32 = undefined;
    const check = struct {
        fn f(b: *const Bank, q: []const u8, s: Sort, out: []u32, want: []const []const u8) !void {
            const n = programOrder(b, q, s, out);
            try std.testing.expectEqual(want.len, n);
            for (want, 0..) |w, i| {
                try std.testing.expectEqualStrings(w, b.programs[out[i]].name);
            }
        }
    }.f;
    const asc = struct {
        fn f(k: SortKey) Sort {
            return .{ .key = k, .desc = false };
        }
    }.f;

    // **默认 bank**：bank0 的 0/1/40 紧接着 bank1 的 5（用户指定的顺序）
    try check(&bank, "", asc(.bank), &buf, &.{ "Bravo", "charlie", "Alpha", "delta" });
    // 降序：bank 大的在前（但同 bank 内仍按 program 升序——次键不翻转）
    try check(&bank, "", .{ .key = .bank, .desc = true }, &buf, &.{ "delta", "Bravo", "charlie", "Alpha" });
    // Patch：按 program 号排（同号再按 bank）
    try check(&bank, "", asc(.patch), &buf, &.{ "Bravo", "charlie", "delta", "Alpha" });
    // Name：**大小写不敏感**字典序（Bravo < charlie 说明按小写比）
    try check(&bank, "", asc(.name), &buf, &.{ "Alpha", "Bravo", "charlie", "delta" });
    // Name 降序 = 完全反过来
    try check(&bank, "", .{ .key = .name, .desc = true }, &buf, &.{ "delta", "charlie", "Bravo", "Alpha" });

    // 搜索：名字子串（大小写不敏感）
    try check(&bank, "alp", asc(.bank), &buf, &.{"Alpha"});
    try check(&bank, "BRAV", asc(.bank), &buf, &.{"Bravo"});
    // 搜索：空格分词 AND（全命中才留）
    try check(&bank, "bravo alpha", asc(.bank), &buf, &.{});
    try check(&bank, "a", asc(.bank), &buf, &.{ "Bravo", "charlie", "Alpha", "delta" }); // 四名都含 'a'（顺序跟 bank）
    try check(&bank, "ra", asc(.bank), &buf, &.{"Bravo"});
    // 搜索：bank / program / bank:program 数字
    try check(&bank, "40", asc(.bank), &buf, &.{"Alpha"});
    try check(&bank, "0:40", asc(.bank), &buf, &.{"Alpha"});
    try check(&bank, "1:5", asc(.bank), &buf, &.{"delta"});
    try check(&bank, "128", asc(.bank), &buf, &.{}); // 没有 bank 128

    // 缓冲不够 → 截断而不越界
    var tiny: [2]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 2), programOrder(&bank, "", asc(.bank), &tiny));
}

test "sf2: 24-bit 采样（`sm24`）——低 8 位要真的被解析并在渲染时参与" {
    const al = std.testing.allocator;
    const bytes = try buildTestSf2Opt(al, true);
    defer al.free(bytes);
    var bank = try parse(al, bytes);
    defer bank.deinit();
    // 低位块被接住，长度与 smpl 帧数一致
    try std.testing.expectEqual(bank.samples.len, bank.samples_lo.len);
    try std.testing.expectEqual(@as(usize, 100), bank.samples_lo.len);
    // 播放表继承同一个低位块（不拷贝，与 samples 同源）
    const t = try buildTable(al, &bank, 0);
    defer {
        t.deinit();
        al.destroy(t);
    }
    try std.testing.expectEqual(t.samples.len, t.samples_lo.len);
}

test "sf2: 立体声样本（左/右声道）按 **mono 连续段** 解析——时长不折半（音高不高八度的回归）" {
    // 规范 §6.1/§7.10：每个 sfSample 头自带 dwStart/dwEnd，数据是“每段连续”；
    // 立体声 = 两条**独立**样本头（左/右各一段），**不是交错**。
    // 早期误把 stride 设成 2 去读交错 → 立体声音色时值减半、音高**高 1 个八度**
    // （实测：Timbres 的 Concert Grand 听起来像“吉他”就是这个原因）。
    const al = std.testing.allocator;
    const bytes = try buildTestSf2Opt2(al, false, 4); // 4 = leftSample
    defer al.free(bytes);
    var bank = try parse(al, bytes);
    defer bank.deinit();
    try std.testing.expectEqual(@as(usize, 1), bank.programs[0].zones.len);
    const z = bank.programs[0].zones[0];
    // fixture 写了 100 帧（开区间 dwEnd=100）→ 闭区间应是 0..99（**完整 100 帧**，不是 50）
    try std.testing.expectEqual(@as(u32, 0), z.start);
    try std.testing.expectEqual(@as(u32, 99), z.end);
    try std.testing.expectEqual(@as(u32, 100), z.end - z.start + 1);
}

test "sf2: preset 级相对量相加（全局 zone 的 filterFc = −3986 → 9514）" {
    // 实测：Timbres of Heaven 的 Concert Grand 用一个**全局 preset zone**（无 instrument）
    // 把 initialFilterFc 减了 3986 音分（≈2 kHz 低通），另把 attenuation 减 120 cB。
    // 以前我们**跳过**无 instrument 的 preset zone → 钢琴没滤波 → 高音多、发薄（用户实测）。
    var g = ZoneGens{};
    const r = PresetRel{ .filter_fc = -3986, .atten_cb = -120, .pan = 200, .coarse = -12 };
    applyPresetRelToGens(&g, r);
    try std.testing.expectEqual(@as(i32, 9514), g.filter_fc); // 13500 − 3986
    // 负 attenuation **在合并时已钳到 0**（不能推到最终节点：会让鼓组丧失力度响应，
    // 见 `Zone.atten_cb` 的注释），所以这里就是最终的 0 dB —— 不做提升。
    try std.testing.expectEqual(@as(i32, 0), g.atten_cb);
    try std.testing.expectEqual(@as(i32, 200), g.pan);
    try std.testing.expectEqual(@as(i16, -12), g.coarse);
    // 多个全局 zone → 字段叠加
    var acc = PresetRel{};
    mergeRel(&acc, .{ .filter_fc = -2000 });
    mergeRel(&acc, .{ .filter_fc = -1986 });
    try std.testing.expectEqual(@as(i32, -3986), acc.filter_fc);
}

// ───────────────────── 音色库元数据（扫描/列举用；**不读采样数据**）─────────────────────

/// 只读随机访问源。
/// 生产环境用文件（`pread` 只读需要的几段：RIFF 头 + INFO + sdta 子块头 + pdta），
/// 测试用内存切片——两套实现共用同一套解析逻辑。
/// ⚠ `ctx` 只在 `parseMeta` 调用期间有效（不保存），所以调用方可以直接传栈上上下文。
pub const Src = struct {
    /// 文件源：读函数（`slice` 为空时用它）
    read_at: ?*const fn (ctx: *anyopaque, buf: []u8, off: u64) usize = null,
    ctx: ?*anyopaque = null,
    /// 内存源（测试用）：非空时直接用切片
    slice: []const u8 = &.{},
    size: u64 = 0,

    pub fn initSlice(data: []const u8) Src {
        return .{ .slice = data, .size = data.len };
    }

    pub fn readAll(self: Src, buf: []u8, off: u64) usize {
        const avail: u64 = if (self.read_at == null) self.slice.len else self.size;
        if (off >= avail) return 0;
        const want: usize = @intCast(@min(@as(u64, buf.len), avail - off));
        if (self.read_at) |f| {
            const got = f(self.ctx orelse return 0, buf[0..want], off);
            return @min(got, want);
        }
        @memcpy(buf[0..want], self.slice[@intCast(off)..][0..want]);
        return want;
    }
};

/// 一个 `.sf2` 文件的**元数据**（扫描缓存/预设面板列表用）：
/// 库名（INFO 的 `INAM`，取不到用文件名）+ 全部音色（preset：bank/program/名字）+ 展示信息。
pub const Meta = struct {
    /// 库名（`INAM` 或文件名去扩展名）
    name: []u8 = &.{},
    /// 库里的音色（preset；按文件顺序，未排序）
    programs: []Program = &.{},
    n_sample_headers: usize = 0,
    has_sm24: bool = false,
    /// 第一个采样头的采样率（展示用；0 = 未知）
    sample_rate: u32 = 0,

    pub fn deinit(self: *Meta, allocator: std.mem.Allocator) void {
        if (self.name.len > 0) allocator.free(self.name);
        for (self.programs) |p| allocator.free(p.name);
        if (self.programs.len > 0) allocator.free(self.programs);
        self.* = .{};
    }
};

/// 解析元数据（**不碰 `smpl`**：一本 400 MB 的字体只读几 KB～几 MB）。
/// `fallback_name`：INFO 里没有 `INAM` 时用作库名（调用方传文件名去掉扩展名）。
pub fn parseMeta(allocator: std.mem.Allocator, src: Src, fallback_name: []const u8) ParseError!Meta {
    var meta = Meta{};

    // ① RIFF 头
    var head: [12]u8 = undefined;
    if (src.readAll(&head, 0) != 12) return ParseError.BadRiff;
    if (!std.mem.eql(u8, head[0..4], "RIFF") or !std.mem.eql(u8, head[8..12], "sfbk")) return ParseError.BadRiff;

    var name_buf: [256]u8 = undefined;
    var name_len: usize = 0;
    // §5.1：`ifil` 缺失或 < 2.04 → `sm24` 必须被忽略（与 `parseInner` 同口径）
    var meta_ifil_ok = false;
    // `smpl`/`sm24` 的长度校验结果（最终 `has_sm24` 在顶层循环之后才算，见函数尾）
    var meta_sm24_len_ok = false;
    var pdta_block: ?[]u8 = null;
    defer if (pdta_block) |p| allocator.free(p);
    var pdta: []const u8 = &.{};

    // ② 走顶层 chunk（只读 8 字节头 + 需要的载荷）
    var off: u64 = 12;
    while (off + 8 <= src.size) {
        var ch: [8]u8 = undefined;
        if (src.readAll(&ch, off) != 8) break;
        const id = ch[0..4];
        const sz: u64 = rd32(ch[4..8]);
        const body = off + 8;
        if (body + sz > src.size) break; // 截断文件：能读多少算多少
        if (std.mem.eql(u8, id, "INFO")) {
            // 容错：少数工具写出**裸 `INFO` 块**（缺 LIST 外壳）——规范是 `LIST`+"INFO"
            const n: usize = @intCast(@min(sz, 64 * 1024));
            const buf = allocator.alloc(u8, n) catch return ParseError.OutOfMemory;
            defer allocator.free(buf);
            const got = src.readAll(buf, body);
            if (findChunk(buf[0..got], "INAM")) |inam| {
                const nm = std.mem.trimEnd(u8, std.mem.sliceTo(inam, 0), " ");
                name_len = @min(nm.len, name_buf.len);
                @memcpy(name_buf[0..name_len], nm[0..name_len]);
            }
        } else if (std.mem.eql(u8, id, "LIST") and sz >= 4) {
            var lt: [4]u8 = undefined;
            if (src.readAll(&lt, body) == 4) {
                if (std.mem.eql(u8, &lt, "INFO")) {
                    // INFO 很小：整段读（上限 64 KiB 防御）
                    const n: usize = @intCast(@min(sz - 4, 64 * 1024));
                    const buf = allocator.alloc(u8, n) catch return ParseError.OutOfMemory;
                    defer allocator.free(buf);
                    const got = src.readAll(buf, body + 4);
                    // §5.1/§6.2：跟 `parseInner` 同口径——`ifil` 缺失或 < 2.04 → 忽略 `sm24`
                    if (findChunk(buf[0..got], "ifil")) |f| {
                        if (f.len >= 4) {
                            const major = rd16(f[0..2]);
                            const minor = rd16(f[2..4]);
                            meta_ifil_ok = major > 2 or (major == 2 and minor >= 4);
                        }
                    }
                    if (findChunk(buf[0..got], "INAM")) |inam| {
                        const nm = std.mem.trimEnd(u8, std.mem.sliceTo(inam, 0), " ");
                        name_len = @min(nm.len, name_buf.len);
                        @memcpy(name_buf[0..name_len], nm[0..name_len]);
                    }
                } else if (std.mem.eql(u8, &lt, "sdta")) {
                    // 只看子块头：判断有没有 `sm24`（**不读采样数据**）——
                    // 但**长度必须跟 `parseInner` 一样校**（§6.2：n 或 n+1 字节），否则
                    // 元数据说“有 24-bit”而真解析时因长度不对把它忽略了 → 缓存里记着 sm24、
                    // 加载后却是 16-bit，两边信号链/switches 不一致。
                    var so: u64 = body + 4;
                    const send = body + sz;
                    var smpl_bytes: u64 = 0;
                    var sm24_bytes: u64 = 0;
                    while (so + 8 <= send) {
                        var sh: [8]u8 = undefined;
                        if (src.readAll(&sh, so) != 8) break;
                        const csz: u64 = rd32(sh[4..8]);
                        if (std.mem.eql(u8, sh[0..4], "smpl")) smpl_bytes = csz;
                        if (std.mem.eql(u8, sh[0..4], "sm24")) sm24_bytes = csz;
                        const n2 = so + 8 + csz + (csz & 1);
                        if (n2 <= so) break;
                        so = n2;
                    }
                    const frames = smpl_bytes / 2;
                    const len_ok = sm24_bytes == frames or (frames % 2 == 1 and sm24_bytes == frames + 1);
                    // ⚠ 只记下长度校验结果，**循环结束后**再结合 `ifil` 定论：规范里 `INFO` 总在前面，
                    // 但脏文件可能把 `sdta` 放前面 → 当场判定会读到还没解析的 `ifil`
                    // （也会与裸 `INFO` 容错分支的判定不一致）。
                    meta_sm24_len_ok = sm24_bytes > 0 and len_ok;
                } else if (std.mem.eql(u8, &lt, "pdta")) {
                    // pdta 通常几十 KB～几 MB：整段读（上限 32 MiB 防御）
                    const n: usize = @intCast(@min(sz - 4, 32 * 1024 * 1024));
                    const buf = allocator.alloc(u8, n) catch return ParseError.OutOfMemory;
                    const got = src.readAll(buf, body + 4);
                    pdta_block = buf;
                    pdta = buf[0..got];
                }
            }
        }
        const next = body + sz + (sz & 1);
        if (next <= off) break;
        off = next;
    }

    const p = if (pdta.len > 0) pdta else return ParseError.MissingTable;
    const phdr = findChunk(p, "phdr") orelse return ParseError.MissingTable;
    // §7.2：最后一条无条件是 EOP（与上面 `parse` 同口径；不再靠 pbag 数量推断）
    const raw_phdr: usize = phdr.len / 38;
    if (raw_phdr < 2) return ParseError.MissingTable;
    const nprog: usize = raw_phdr - 1;

    meta.programs = allocator.alloc(Program, nprog) catch return ParseError.OutOfMemory;
    var made: usize = 0;
    errdefer {
        for (meta.programs[0..made]) |mp| allocator.free(mp.name);
        allocator.free(meta.programs);
    }
    for (0..nprog) |i| {
        const r = phdr[i * 38 ..][0..38];
        const nm = std.mem.trimEnd(u8, std.mem.sliceTo(r[0..20], 0), " ");
        const dup = allocator.dupe(u8, nm) catch return ParseError.OutOfMemory;
        meta.programs[i] = .{ .name = dup, .bank = rd16(r[22..24]), .preset = rd16(r[20..22]) };
        made += 1;
    }

    // 采样头：数量 + 首个采样率（展示用）
    if (findChunk(p, "shdr")) |shdr| {
        var nsh: usize = shdr.len / 46;
        while (nsh > 0 and rd16(shdr[(nsh - 1) * 46 + 44 ..][0..2]) == 0) nsh -= 1;
        meta.n_sample_headers = nsh;
        if (nsh > 0) {
            const sr = rd32(shdr[36..40]);
            meta.sample_rate = if (sr == 0) 44100 else sr;
        }
    }

    // §5.1/§6.2：`sm24` 的最终判定放在顶层循环之后——与 `ifil` 的扫描顺序解耦，
    // 也与 `parseInner` 同口径（`ifil >= 2.04` + 长度精确为 `n` 或奇数帧 `n+1`）。
    meta.has_sm24 = meta_sm24_len_ok and meta_ifil_ok;

    const final_name = if (name_len > 0) name_buf[0..name_len] else fallback_name;
    meta.name = allocator.dupe(u8, final_name) catch return ParseError.OutOfMemory;
    return meta;
}

test "sf2: parseMeta——只读元数据（库名 + 音色列表 + sm24 检测）" {
    const a = std.testing.allocator;
    // 16-bit 版
    {
        const bytes = try buildTestSf2(a);
        defer a.free(bytes);
        var meta = try parseMeta(a, Src.initSlice(bytes), "Fallback");
        defer meta.deinit(a);
        try std.testing.expect(meta.programs.len >= 1);
        try std.testing.expectEqualStrings("Test Bank", meta.name); // INFO/INAM
        try std.testing.expect(!meta.has_sm24);
        try std.testing.expect(meta.n_sample_headers >= 1);
        try std.testing.expectEqual(@as(u32, 44100), meta.sample_rate);
    }
    // 24-bit 版（有 sm24）
    {
        const bytes = try buildTestSf2Opt(a, true);
        defer a.free(bytes);
        var meta = try parseMeta(a, Src.initSlice(bytes), "Fallback");
        defer meta.deinit(a);
        try std.testing.expect(meta.has_sm24);
    }
    // 无 INAM → 用 fallback 名字
    {
        const bytes = try buildTestSf2(a);
        defer a.free(bytes);
        // 把 INAM 的块 id 改掉（等价于 INFO 里没有库名）
        const at = std.mem.indexOf(u8, bytes, "INAM") orelse return error.TestUnexpectedResult;
        @memcpy(bytes[at..][0..4], "INMX");
        var meta = try parseMeta(a, Src.initSlice(bytes), "文件名回退");
        defer meta.deinit(a);
        try std.testing.expectEqualStrings("文件名回退", meta.name);
    }
}

test "sf2: 时间/衰减单位换算" {
    // 1200 timecent = 1 秒；0 tc = 1 秒（2^0）
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), tcToSec(0), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), tcToSec(1200), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), tcToSec(-1200), 0.01);
    // 0 cB = 不衰减；1000 cB = -100 dB ≈ 1e-5；200 cB = -20 dB = 0.1
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cbToGain(0), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), cbToGain(200), 0.0005);
    try std.testing.expect(cbToGain(1000) < 0.0001);
    // §8.1.2 #29：sustainModEnv 是 0.1% 的下降百分比，不是 cB
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), modEnvSustainLevel(0), 0.0001); // 0 → 保持峰值
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), modEnvSustainLevel(600), 0.0001); // 降 60% → 0.4
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), modEnvSustainLevel(1000), 0.0001); // 降满 → 0
}

test "sf2: 采样/循环偏移生成器必须接受**负值**（fine 与 coarse 都有符号）" {
    // 实测事故：Timbres of Heaven 的电吉他靠 `endloopAddrsOffset = -32` 把循环末点
    // 往回拉 32 样本；以前 `if (v >= 0)` 把负值丢掉 → 循环长出 32 样本 → 接缝跳变 20×
    // → 长按 1 s 后变成 59 Hz 的“电流音”。
    var g = ZoneGens{};
    // startloopAddrsOffset = +24691
    applyGen(&g, .startloop_addrs_offset, .{ .lo = 24691 & 0xFF, .hi = @intCast(24691 >> 8) });
    // endloopAddrsOffset = -32
    applyGen(&g, .endloop_addrs_offset, .{ .lo = 0xE0, .hi = 0xFF });
    try std.testing.expectEqual(@as(i16, 24691), g.startloop_addrs_off);
    try std.testing.expectEqual(@as(i16, -32), g.endloop_addrs_off);
    // coarse 同样有符号（45/50，单位 32768 样本）
    applyGen(&g, .start_loop_coarse, .{ .lo = 0xFF, .hi = 0xFF }); // -1
    try std.testing.expectEqual(@as(i16, -1), g.startloop_addrs_coarse);
    try std.testing.expectEqual(@as(i64, 24691 - 32768), offOf(g.startloop_addrs_off, g.startloop_addrs_coarse));
    applyGen(&g, .end_addrs_coarse, .{ .lo = 0xFF, .hi = 0xFF }); // -1（12）
    try std.testing.expectEqual(@as(i64, -32768), offOf(g.end_addrs_off, g.end_addrs_coarse));
    // fine + coarse 叠加（真实字体常见写法）
    applyGen(&g, .end_addrs_offset, .{ .lo = 100, .hi = 0 });
    try std.testing.expectEqual(@as(i64, -32768 + 100), offOf(g.end_addrs_off, g.end_addrs_coarse));
    // §7.9：同一 zone 内重复出现同号生成器 → **后者覆盖前者**（不是累加）
    applyGen(&g, .end_addrs_coarse, .{ .lo = 2, .hi = 0 });
    try std.testing.expectEqual(@as(i64, 2 * 32768 + 100), offOf(g.end_addrs_off, g.end_addrs_coarse));
}

test "sf2: 效果 send 解析——instrument 级 + preset 级**相加**（§8.5），合并期钳 0..1000" {
    // 真实字体：Timbres of Heaven 0:29 电吉他的 C4 层
    //   preset 全局 zone: reverb=250 / chorus=50；inst[71] 层: reverb=+70 / chorus=+50
    //   → 合计 reverb=320 / chorus=100（= 32% / 10%）
    var g = ZoneGens{};
    applyGen(&g, .reverb_send, .{ .lo = 70, .hi = 0 }); // instrument 级
    applyGen(&g, .chorus_send, .{ .lo = 50, .hi = 0 });
    try std.testing.expectEqual(@as(i32, 70), g.reverb_send);
    try std.testing.expectEqual(@as(i32, 50), g.chorus_send); // preset 级（相对量）相加
    var r = PresetRel{};
    applyPresetRel(&r, .reverb_send, .{ .lo = 250, .hi = 0 });
    applyPresetRel(&r, .chorus_send, .{ .lo = 50, .hi = 0 });
    applyPresetRelToGens(&g, r);
    try std.testing.expectEqual(@as(i32, 320), g.reverb_send);
    try std.testing.expectEqual(@as(i32, 100), g.chorus_send);
    // 越界钳制（规范范围 0..100%）：**相加后**钳，不是在 `applyGen` 读 inst 时就钳
    var g2 = ZoneGens{};
    applyGen(&g2, .reverb_send, .{ .lo = 0xFF, .hi = 0xFF }); // -1（inst 级不钳）
    try std.testing.expectEqual(@as(i32, -1), g2.reverb_send);
    applyPresetRelToGens(&g2, .{}); // 加上空的 preset 相对量 → 钳 0
    try std.testing.expectEqual(@as(i32, 0), g2.reverb_send);
    var g3 = ZoneGens{};
    var r3 = PresetRel{};
    applyPresetRel(&r3, .reverb_send, .{ .lo = 0xE8, .hi = 0x03 }); // 1000
    applyGen(&g3, .reverb_send, .{ .lo = 0xE8, .hi = 0x03 }); // 1000
    applyPresetRelToGens(&g3, r3);
    try std.testing.expectEqual(@as(i32, 1000), g3.reverb_send); // 相加后钳到 1000
    // preset 负值抵消 inst 正值是合法用法（inst 200 + preset −120 = 80），不能被吃掉
    var g4 = ZoneGens{};
    applyGen(&g4, .reverb_send, .{ .lo = 200, .hi = 0 });
    var r4 = PresetRel{};
    applyPresetRel(&r4, .reverb_send, .{ .lo = 0x88, .hi = 0xFF }); // -120
    applyPresetRelToGens(&g4, r4);
    try std.testing.expectEqual(@as(i32, 80), g4.reverb_send);
}

test "sf2: 负的 initialAttenuation → 合并时钳到 0（不提升、也不当成 -144 dB 静音）" {
    var g = ZoneGens{};
    applyGen(&g, .initial_attenuation, .{ .lo = 0x88, .hi = 0xFF }); // -120
    try std.testing.expectEqual(@as(i32, -120), g.atten_cb); // 生成器本身有符号保留
    var r = PresetRel{};
    applyPresetRel(&r, .initial_attenuation, .{ .lo = 0x74, .hi = 0xFF }); // -140（preset 全局 zone）
    applyPresetRelToGens(&g, r);
    try std.testing.expectEqual(@as(i32, 0), g.atten_cb); // 相加为负 → 钳 0
    // 正衰减同样在合并时钳上限 1440
    var g2 = ZoneGens{};
    applyGen(&g2, .initial_attenuation, .{ .lo = 0x10, .hi = 0x27 }); // 10000 cB（越界）
    const r2 = PresetRel{};
    applyPresetRelToGens(&g2, r2);
    try std.testing.expectEqual(@as(i32, 1440), g2.atten_cb);
}

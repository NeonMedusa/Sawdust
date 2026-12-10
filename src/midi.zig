//! MIDI 文件（SMF，Standard MIDI File）导入 / 导出。
//!
//! **范围**：
//! - 解析：合并全部轨道；按 (通道, 音高) **FIFO** 配对 note-on/off；
//!   支持 running status、vel=0 的 note-on（= off）；meta/sysex 正确跳过；
//!   顺带收集**轨道名 FF 03**、每通道**首个 CC10（声像）**、**bank select（CC0/CC32）**、
//!   **音色号（0xC0 program change）**——导入时映射到乐器（名字/声像/音色）。
//! - 写出：format 1（指挥轨 + 每用到的通道一条音符轨），tpq = 960（1 step = 1 tick）；
//!   每轨头部写**轨名（FF 03）**、**乐器名（FF 04）**、**音色号（仅 SF2 乐器）**、CC10 声像，
//!   音符保留力度。
//! - 通道 ↔ 乐器：导入时每个 (轨道, 通道) 建一个乐器；导出时“用到的乐器”序号作通道。
//!
//! 纯逻辑、不依赖 UI/音频（可单测）。

const std = @import("std");
const model = @import("model.zig");

/// 每四分音符的步数（U=3840 → 每四分音符 960 步，即 960 PPQN）
pub const steps_per_quarter: i32 = @divTrunc(model.units_per_whole, 4);

/// 导出用的每四分音符 tick 数（**960**：与 `steps_per_quarter` 持平，1 step = 1 tick，
/// 导出无损；同时 960 也是 MIDI 文件里常见的分辨率）。
/// 注：U=96 时代这里写死 480（480/24 = 20 tick/步）；若仍用 480，新单位下
/// 1 step = 0.5 tick → 导出反而丢一半精度（见 `docs/units-3840.md` §2.1）。
pub const export_tpq: i32 = 960;

/// tick → 步（**就近取整**：每个事件独立换算，不会像增量累加那样漂移）。
/// `tpq` = 该文件的每四分音符 tick 数（每个 MIDI 文件自带头块声明，常见 96/192/384/480）。
pub fn tickToStep(tick: i64, tpq: i32) i32 {
    const q: i64 = @max(1, tpq);
    const num = tick * steps_per_quarter;
    return @intCast(@divFloor(num + @divTrunc(q, 2), q));
}

/// 步 → tick（导出用）
pub fn stepToTick(step: i32, tpq: i32) i64 {
    return @divFloor(@as(i64, step) * tpq, steps_per_quarter);
}

// ── 变长量（VLQ）──

/// 读一个 VLQ（最多 4 字节）；成功返回 `{ 值, 新位置 }`
fn readVlq(data: []const u8, i: *usize) ?i64 {
    var v: i64 = 0;
    var n: usize = 0;
    while (i.* < data.len and n < 4) : (n += 1) {
        const b = data[i.*];
        i.* += 1;
        v = (v << 7) | (b & 0x7F);
        if ((b & 0x80) == 0) return v;
    }
    return null;
}

/// 写一个 VLQ
fn writeVlq(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, value: u64) !void {
    var tmp: [5]u8 = undefined;
    var v = value;
    tmp[0] = @intCast(v & 0x7F);
    v >>= 7;
    var n: usize = 1;
    while (v != 0) {
        tmp[n] = @intCast(v & 0x7F);
        v >>= 7;
        n += 1;
    }
    var k: usize = n;
    while (k > 0) {
        k -= 1;
        const b: u8 = tmp[k] | (if (k > 0) @as(u8, 0x80) else 0);
        try out.append(allocator, b);
    }
}

// ── 解析 ──

/// 解析出的一个音符（tick 坐标；调用方按 `tickToStep` 换算）
pub const ParsedNote = struct {
    start_tick: i64,
    end_tick: i64,
    pitch: u8,
    channel: u8,
    /// 力度（1-127）——note-on 的力度字节
    velocity: u8 = 100,
    /// 来自第几个 MTrk（0 起）。**导入按“轨道”分组**而不是只按通道：
    /// 多条轨道共用一个通道（如 Drums/Guitar/String 都在 ch0）以前会被拼成一个乐器。
    track: u16 = 0,
};

pub const Parsed = struct {
    /// 文件声明的每四分音符 tick 数
    ticks_per_quarter: i32,
    notes: []ParsedNote,
    /// 每通道**首个** CC10（声像）事件值（0-127；无 → 64）。
    /// 语义：MIDI 声像是**通道级**的（没有音符级声像）——导入时映射到乐器声像；
    /// 音符级声像一律居中（动态曲线以后再做）。
    channel_pan: [16]u8 = @splat(64),
    /// 每条 MTrk 的**轨道名**（meta FF 03；没有 → 空串）。长度 = 文件声明的轨数。
    /// 导入时用作乐器名（非法 UTF-8 / 空 → 退回“MIDI 轨 N”）。
    track_names: [][]u8 = &.{},
    /// 每通道的 **bank select**（CC0 = MSB、CC32 = LSB，14 位）。
    /// `channel_bank_set[ch] == false` → 文件里没写（导入时别覆盖乐器现有银行）。
    channel_bank: [16]u16 = @splat(0),
    channel_bank_set: [16]bool = @splat(false),
    /// 每通道**首个**音色号（0xC0 program change）；`channel_program_set` 同上。
    channel_program: [16]u8 = @splat(0),
    channel_program_set: [16]bool = @splat(false),

    pub fn deinit(self: *Parsed, allocator: std.mem.Allocator) void {
        allocator.free(self.notes);
        self.notes = &.{};
        for (self.track_names) |nm| {
            if (nm.len > 0) allocator.free(nm);
        }
        if (self.track_names.len > 0) allocator.free(self.track_names);
        self.track_names = &.{};
    }
};

const Pending = struct { channel: u8, pitch: u8, start: i64, velocity: u8 };

/// 跨轨累积的**通道级**状态（format 1 的多条轨共享同一通道状态）。
/// 语义：只认**首个**值（静态基准；动态曲线以后再做）。
const ChanState = struct {
    pan: [16]u8 = @splat(64),
    pan_set: [16]bool = @splat(false),
    /// bank select 拼成 14 位：MSB（CC0）<< 7 | LSB（CC32）
    bank: [16]u16 = @splat(0),
    bank_set: [16]bool = @splat(false),
    program: [16]u8 = @splat(0),
    program_set: [16]bool = @splat(false),
};

/// 关闭最早的 (channel, pitch) 配对（FIFO——同 MIDI 接收端语义）
fn closeNote(
    allocator: std.mem.Allocator,
    notes: *std.ArrayListUnmanaged(ParsedNote),
    pending: *std.ArrayListUnmanaged(Pending),
    channel: u8,
    pitch: u8,
    end_tick: i64,
    track: u16,
) !void {
    for (pending.items, 0..) |p, i| {
        if (p.channel == channel and p.pitch == pitch) {
            _ = pending.orderedRemove(i);
            try notes.append(allocator, .{
                .start_tick = p.start,
                .end_tick = @max(end_tick, p.start + 1),
                .pitch = pitch,
                .channel = channel,
                .velocity = p.velocity,
                .track = track,
            });
            return;
        }
    }
    // 无匹配（幽灵 note-off）→ 忽略
}

/// 解析一条轨道（事件 → note 配对；未配对的 note-on 以轨道末尾收尾）
fn parseTrack(
    allocator: std.mem.Allocator,
    data: []const u8,
    track_idx: u16,
    notes: *std.ArrayListUnmanaged(ParsedNote),
    chan: *ChanState,
    name_out: *?[]u8,
) !void {
    var pending: std.ArrayListUnmanaged(Pending) = .empty;
    defer pending.deinit(allocator);
    // 轨道名已 dup 给调用方前就出错 → 得自己还回去（否则解析失败时漏一块）
    errdefer if (name_out.*) |nm| allocator.free(nm);

    var i: usize = 0;
    var abs: i64 = 0;
    var running: u8 = 0; // running status（上一个事件状态字节）
    // CC10（声像）不在音符级落地——只记每通道“首个”值（见 `Parsed.channel_pan`）
    while (i < data.len) {
        const delta = readVlq(data, &i) orelse return; // 损坏：宽容停止
        abs += delta;
        if (i >= data.len) break;

        var status = data[i];
        if (status >= 0x80) {
            i += 1;
            if (status < 0xF0) running = status;
        } else {
            if (running == 0) return; // 无 running status 可沿用：损坏
            status = running;
        }

        const kind = status & 0xF0;
        const ch = status & 0x0F;
        switch (kind) {
            0x80, 0x90 => {
                if (i + 2 > data.len) return;
                const key = data[i];
                const vel = data[i + 1];
                i += 2;
                if (kind == 0x90 and vel > 0) {
                    try pending.append(allocator, .{ .channel = ch, .pitch = key, .start = abs, .velocity = vel });
                } else {
                    try closeNote(allocator, notes, &pending, ch, key, abs, track_idx);
                }
            },
            0xB0 => {
                // 控制器：只认 CC10（声像）/ CC0+CC32（bank select），其余跳过
                if (i + 2 > data.len) return;
                const cc = data[i];
                const val = data[i + 1];
                i += 2;
                const c: usize = ch & 0x0F;
                // 只记**首个**值（该通道的静态基准；动态曲线以后再做）
                switch (cc) {
                    10 => if (!chan.pan_set[c]) {
                        chan.pan[c] = val;
                        chan.pan_set[c] = true;
                    },
                    // bank select：MSB = CC0、LSB = CC32，拼成 14 位（bank 128 = 打击乐）
                    0 => {
                        chan.bank[c] = (chan.bank[c] & 0x007F) | (@as(u16, val & 0x7F) << 7);
                        chan.bank_set[c] = true;
                    },
                    32 => {
                        chan.bank[c] = (chan.bank[c] & 0x3F80) | @as(u16, val & 0x7F);
                        chan.bank_set[c] = true;
                    },
                    else => {},
                }
            },
            0xA0, 0xE0 => i += 2, // 触后 / 弯音：跳过
            0xC0 => { // 音色号（program change）：记首个
                if (i + 1 > data.len) return;
                const val = data[i];
                i += 1;
                const c: usize = ch & 0x0F;
                if (!chan.program_set[c]) {
                    chan.program[c] = val & 0x7F;
                    chan.program_set[c] = true;
                }
            },
            0xD0 => i += 1, // 通道触后：跳过
            0xF0 => switch (status) {
                0xF0, 0xF7 => {
                    const len = readVlq(data, &i) orelse return;
                    i += @intCast(@max(0, len));
                },
                0xFF => {
                    if (i >= data.len) return;
                    const meta_type = data[i];
                    i += 1;
                    const len = readVlq(data, &i) orelse return;
                    const nbytes: usize = @intCast(@max(0, len));
                    const payload_end = @min(data.len, i + nbytes);
                    // 轨道名（FF 03）：只取本轨**首个**非空值（容忍尾部 NUL）
                    if (meta_type == 0x03 and name_out.* == null and payload_end > i) {
                        var nm = data[i..payload_end];
                        while (nm.len > 0 and nm[nm.len - 1] == 0) nm = nm[0 .. nm.len - 1];
                        if (nm.len > 0) name_out.* = try allocator.dupe(u8, nm);
                    }
                    i = payload_end;
                    if (meta_type == 0x2F) break; // end of track
                },
                else => return, // 其他系统消息：宽容停止本轨
            },
            else => return,
        }
    }

    // 未配对的 note-on → 以轨道末尾收尾（文件截断/缺 off 的容错）
    for (pending.items) |p| {
        try notes.append(allocator, .{
            .start_tick = p.start,
            .end_tick = @max(abs, p.start + 1),
            .pitch = p.pitch,
            .channel = p.channel,
            .velocity = p.velocity,
            .track = track_idx,
        });
    }
}

/// 解析 MIDI 文件（全部轨道合并；返回的音符按原顺序）
pub fn parse(allocator: std.mem.Allocator, data: []const u8) !Parsed {
    if (data.len < 14) return error.InvalidMidi;
    if (!std.mem.eql(u8, data[0..4], "MThd")) return error.InvalidMidi;
    const header_len = std.mem.readInt(u32, data[4..8], .big);
    if (header_len < 6) return error.InvalidMidi;
    _ = std.mem.readInt(u16, data[8..10], .big); // format（0/1/2 一律按“多轨合并”处理）
    const ntrks = std.mem.readInt(u16, data[10..12], .big);
    const division = std.mem.readInt(u16, data[12..14], .big);
    if (division & 0x8000 != 0) return error.SmpteTimeNotSupported; // SMPTE 时基暂不支持
    const tpq: i32 = @max(1, division);

    var notes: std.ArrayListUnmanaged(ParsedNote) = .empty;
    errdefer notes.deinit(allocator);

    // 每条轨的轨道名（FF 03）；自己拥有 → `Parsed.deinit` 释放
    const names = try allocator.alloc([]u8, ntrks);
    @memset(names, &.{});
    errdefer {
        for (names) |nm| {
            if (nm.len > 0) allocator.free(nm);
        }
        allocator.free(names);
    }

    var pos: usize = 8 + header_len;
    var track_i: usize = 0;
    // 通道级状态跨轨全局（format 1 多轨共享同一通道状态）
    var chan = ChanState{};
    while (track_i < ntrks and pos + 8 <= data.len) : (track_i += 1) {
        if (!std.mem.eql(u8, data[pos .. pos + 4], "MTrk")) break; // 结构异常：宽容停止
        const tlen = std.mem.readInt(u32, data[pos + 4 .. pos + 8][0..4], .big);
        pos += 8;
        const end = @min(data.len, pos + tlen);
        var nm: ?[]u8 = null;
        try parseTrack(allocator, data[pos..end], @intCast(track_i), &notes, &chan, &nm);
        if (nm) |s| names[track_i] = s;
        pos = end;
    }

    // bank = (MSB << 7) | LSB（文件里没写 bank select 的通道保持 0，用 `channel_bank_set` 区分）
    return .{
        .ticks_per_quarter = tpq,
        .notes = try notes.toOwnedSlice(allocator),
        .channel_pan = chan.pan,
        .channel_bank = chan.bank,
        .channel_bank_set = chan.bank_set,
        .channel_program = chan.program,
        .channel_program_set = chan.program_set,
        .track_names = names,
    };
}

// ── 写出 ──

/// 待导出的一个音符（步坐标；`channel` 0-15）
pub const ExportNote = struct {
    start_step: i32,
    len_steps: i32,
    pitch: u8,
    channel: u8,
    /// 力度（1-127；默认 100）
    velocity: u8 = 100,
};

pub const ExportSong = struct {
    bpm: f32 = 120,
    time_num: u8 = 4,
    time_den: u8 = 4,
    notes: []const ExportNote,
    /// 每通道声像（0-127）= 该通道乐器的声像——**轨首一次性 CC10**。
    /// 音符级声像（Sawdust 特色）不导出：MIDI 只有通道级声像。
    channel_pan: [16]u8 = @splat(64),
    /// 每通道**轨名**（meta FF 03，`null`/空 = 不写）= 该通道乐器的名字。
    /// 不写的话导出→导入会只剩“MIDI 轨 N”（实测痛点）——导入正是拿 FF 03 当乐器名。
    track_names: [16]?[]const u8 = @splat(null),
    /// 每通道**乐器名**（meta FF 04）= 音源标识（“减法合成器”/“Vital”/“FluidR3_GM 0:35”）。
    /// 多数 DAW 拿它显示乐器块；留空不写。
    instrument_names: [16]?[]const u8 = @splat(null),
    /// 每通道**音色号**（`null` = 不写）：先 CC0/CC32 bank select，再 0xC0 program change。
    /// 只有 SF2 乐器有确定的 bank/program；VST3 / 内置合成器无标准音色号。
    programs: [16]?Program = @splat(null),
};

/// 音色号：SoundFont 的 bank（14 位，128 = 打击乐 bank）+ program
pub const Program = struct {
    bank: u16 = 0,
    program: u8 = 0,
};

const Event = struct { tick: i64, pitch: u8, is_on: bool, velocity: u8 = 100 };

/// CC10（声像）事件（每通道轨首一条）
const CcEvent = struct { tick: i64, value: u8 };

fn evLess(_: void, a: Event, b: Event) bool {
    if (a.tick != b.tick) return a.tick < b.tick;
    // 同 tick：off 先于 on（同音高快速重触发不粘连）
    const pa: u8 = if (a.is_on) 1 else 0;
    const pb: u8 = if (b.is_on) 1 else 0;
    return pa < pb;
}

fn ccLess(_: void, a: CcEvent, b: CcEvent) bool {
    return a.tick < b.tick;
}

/// 写指挥轨（tempo + 拍号 + 结束）
fn writeConductorTrack(
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    song: ExportSong,
) !void {
    // tempo：微秒/四分音符 = 60,000,000 / BPM
    try writeVlq(out, allocator, 0);
    try out.appendSlice(allocator, &.{ 0xFF, 0x51, 0x03 });
    const us: u32 = @intFromFloat(@round(60_000_000.0 / @max(1.0, song.bpm)));
    try out.append(allocator, @intCast((us >> 16) & 0xFF));
    try out.append(allocator, @intCast((us >> 8) & 0xFF));
    try out.append(allocator, @intCast(us & 0xFF));

    // 拍号：nn dd cc bb（dd = log2(分母)）
    try writeVlq(out, allocator, 0);
    try out.appendSlice(allocator, &.{ 0xFF, 0x58, 0x04 });
    try out.append(allocator, song.time_num);
    const den_log2: u8 = @intCast(std.math.log2_int(u16, std.math.clamp(song.time_den, 1, 64)));
    try out.append(allocator, den_log2);
    try out.append(allocator, 24); // 每节拍 MIDI 时钟数
    try out.append(allocator, 8); // 每四分音符 32 分音符数

    // 结束
    try writeVlq(out, allocator, 0);
    try out.appendSlice(allocator, &.{ 0xFF, 0x2F, 0x00 });
}

/// 一条轨的头部信息（轨名 / 乐器名 / 音色号；都可缺）
const TrackMeta = struct {
    name: ?[]const u8 = null,
    instrument: ?[]const u8 = null,
    program: ?Program = null,
};

/// 写一条文本 meta（轨首 delta 0；FF 03 = 轨名、FF 04 = 乐器名）
fn writeTextMeta(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), meta_type: u8, text: []const u8) !void {
    try writeVlq(out, allocator, 0); // delta 0（轨首）
    try out.appendSlice(allocator, &.{ 0xFF, meta_type });
    try writeVlq(out, allocator, text.len);
    try out.appendSlice(allocator, text);
}

/// 写一条音符轨（固定通道；力度用音符自身的；轨首写 meta + 声像/音色号）
fn writeNoteTrack(
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    evs: []const Event,
    ccs: []const CcEvent,
    channel: u4,
    meta: TrackMeta,
) !void {
    // ── 轨首（全 delta 0）：FF03 轨名 → 可选 FF04 乐器名 → bank select →
    //    音色号（0xC0）——必须 bank 在前、program 在后（否则合成器按旧 bank 找音色）──
    if (meta.name) |nm| {
        if (nm.len > 0) try writeTextMeta(allocator, out, 0x03, nm);
    }
    if (meta.instrument) |nm| {
        if (nm.len > 0) try writeTextMeta(allocator, out, 0x04, nm);
    }
    if (meta.program) |pr| {
        const bank14: u14 = @intCast(@min(pr.bank, 16383)); // bank 是 14 位
        const msb: u8 = @intCast((bank14 >> 7) & 0x7F);
        const lsb: u8 = @intCast(bank14 & 0x7F);
        try writeVlq(out, allocator, 0);
        try out.appendSlice(allocator, &.{ 0xB0 | @as(u8, channel), 0, msb }); // CC0 = bank MSB
        try writeVlq(out, allocator, 0);
        try out.appendSlice(allocator, &.{ 0xB0 | @as(u8, channel), 32, lsb }); // CC32 = bank LSB
        try writeVlq(out, allocator, 0);
        try out.appendSlice(allocator, &.{ 0xC0 | @as(u8, channel), pr.program & 0x7F });
    }
    // 合并两个有序序列（音符事件 + CC10），按 tick 先后写出
    var last: i64 = 0;
    var ei: usize = 0;
    var ci: usize = 0;
    while (ei < evs.len or ci < ccs.len) {
        // 同 tick：CC 先于音符事件（轨首 CC10 在有音符前就位）
        const take_cc = ci < ccs.len and (ei >= evs.len or ccs[ci].tick <= evs[ei].tick);
        if (take_cc) {
            const c = ccs[ci];
            ci += 1;
            try writeVlq(out, allocator, @intCast(@max(0, c.tick - last)));
            last = c.tick;
            try out.append(allocator, 0xB0 | @as(u8, channel));
            try out.append(allocator, 10); // CC10 = 声像
            try out.append(allocator, c.value);
        } else {
            const e = evs[ei];
            ei += 1;
            try writeVlq(out, allocator, @intCast(@max(0, e.tick - last)));
            last = e.tick;
            const status: u8 = (if (e.is_on) @as(u8, 0x90) else 0x80) | @as(u8, channel);
            try out.append(allocator, status);
            try out.append(allocator, e.pitch);
            try out.append(allocator, if (e.is_on) e.velocity else 64);
        }
    }
    try writeVlq(out, allocator, 0);
    try out.appendSlice(allocator, &.{ 0xFF, 0x2F, 0x00 });
}

/// 把歌曲写成 MIDI 文件字节（format 1：指挥轨 + 每用到的通道一条轨）
pub fn write(allocator: std.mem.Allocator, song: ExportSong) ![]u8 {
    const tpq = export_tpq;

    // 按通道收集事件（音符 + 声像 CC10；CC 去重：同值连续不重发）
    var evs: [16]std.ArrayListUnmanaged(Event) = @splat(.empty);
    var ccs: [16]std.ArrayListUnmanaged(CcEvent) = @splat(.empty);
    defer for (&evs) |*e| e.deinit(allocator);
    defer for (&ccs) |*c| c.deinit(allocator);
    var used: [16]bool = @splat(false);

    for (song.notes) |n| {
        const ch: u4 = @intCast(@min(n.channel, 15));
        used[ch] = true;
        const on_tick = stepToTick(n.start_step, tpq);
        const off_tick = stepToTick(n.start_step + @max(1, n.len_steps), tpq);
        try evs[ch].append(allocator, .{ .tick = on_tick, .pitch = n.pitch, .is_on = true, .velocity = @max(1, n.velocity) });
        try evs[ch].append(allocator, .{ .tick = off_tick, .pitch = n.pitch, .is_on = false });
    }
    // 每通道轨首一条 CC10：通道声像（= 乐器声像——音符级声像不导出）
    for (&ccs, 0..) |*c, ch| {
        if (used[ch]) try c.append(allocator, .{ .tick = 0, .value = @min(127, song.channel_pan[ch]) });
    }
    for (&evs, 0..) |*e, ch| {
        if (used[ch]) std.mem.sort(Event, e.items, {}, evLess);
        if (used[ch]) std.mem.sort(CcEvent, ccs[ch].items, {}, ccLess);
    }

    // 头块
    var ntrks: u16 = 1; // 指挥轨
    for (used) |u| {
        if (u) ntrks += 1;
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "MThd");
    try appendU32(allocator, &out, 6);
    try appendU16(allocator, &out, 1); // format 1
    try appendU16(allocator, &out, ntrks);
    try appendU16(allocator, &out, @intCast(tpq));

    // 指挥轨
    {
        var track: std.ArrayListUnmanaged(u8) = .empty;
        defer track.deinit(allocator);
        try writeConductorTrack(allocator, &track, song);
        try appendChunk(allocator, &out, track.items);
    }
    // 各通道音符轨
    for (&evs, 0..) |*e, ch| {
        if (!used[ch]) continue;
        var track: std.ArrayListUnmanaged(u8) = .empty;
        defer track.deinit(allocator);
        try writeNoteTrack(allocator, &track, e.items, ccs[ch].items, @intCast(ch), .{
            .name = song.track_names[ch],
            .instrument = song.instrument_names[ch],
            .program = song.programs[ch],
        });
        try appendChunk(allocator, &out, track.items);
    }

    return out.toOwnedSlice(allocator);
}

fn appendU16(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), v: u16) !void {
    var buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &buf, v, .big);
    try out.appendSlice(allocator, &buf);
}

fn appendU32(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), v: u32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, v, .big);
    try out.appendSlice(allocator, &buf);
}

/// 追加一个 MTrk 块（自动填长度）
fn appendChunk(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), data: []const u8) !void {
    try out.appendSlice(allocator, "MTrk");
    try appendU32(allocator, out, @intCast(data.len));
    try out.appendSlice(allocator, data);
}

// ── 测试 ──

test "midi: VLQ 编解码（边界值）" {
    const allocator = std.testing.allocator;
    const cases = [_]u64{ 0, 1, 127, 128, 255, 0x3FFF, 0x4000, 0x1FFFFF, 0x0FFFFFFF };
    for (cases) |v| {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(allocator);
        try writeVlq(&buf, allocator, v);
        var i: usize = 0;
        const got = readVlq(buf.items, &i) orelse return error.TestFailed;
        try std.testing.expectEqual(@as(i64, @intCast(v)), got);
        try std.testing.expectEqual(buf.items.len, i);
    }
    // 损坏输入（全部带续标志）
    var i: usize = 0;
    try std.testing.expect(readVlq(&.{ 0x80, 0x80, 0x80, 0x80, 0x00 }, &i) == null);
}

test "midi: tick ↔ 步换算（就近取整；常见 tpq）" {
    // 每四分音符 = `steps_per_quarter`（U=3840 → 960）
    const q = steps_per_quarter;
    try std.testing.expectEqual(q, tickToStep(96, 96));
    try std.testing.expectEqual(q, tickToStep(480, 480));
    try std.testing.expectEqual(q, tickToStep(192, 192));
    try std.testing.expectEqual(@as(i32, 0), tickToStep(0, 480));
    // 就近取整：tpq 不整除时——1 tick @ 640ppq = 1.5 步 → 2
    try std.testing.expectEqual(@as(i32, 2), tickToStep(1, 640));
    try std.testing.expectEqual(@as(i32, 8), tickToStep(5, 640)); // 7.5 → 8
    // 半分以下舍去：1 tick @ 2000ppq = 0.48 步 → 0
    try std.testing.expectEqual(@as(i32, 0), tickToStep(1, 2000));
    // 反向：四分音符 → tpq tick
    try std.testing.expectEqual(@as(i64, 480), stepToTick(q, 480));
    try std.testing.expectEqual(@as(i64, 96), stepToTick(q, 96));
    try std.testing.expectEqual(@as(i64, 1), stepToTick(2, 480)); // 2 步 = 1 tick @480
    try std.testing.expectEqual(@as(i64, export_tpq), stepToTick(q, export_tpq)); // 导出分辨率 1:1
}

test "midi: 解析最小文件（running status + vel=0 off + 未配对收尾）" {
    const allocator = std.testing.allocator;
    // MThd：format 0、1 轨、tpq 96
    // MTrk：
    //   delta 0   : 90 3C 40   on  C4 ch0（running ← 90）
    //   delta 96  : 3C 00      running on vel=0（= off C4）
    //   delta 0   : 3E 40      running on  D4
    //   delta 48  : 3E 00      running off D4（vel=0）
    //   delta 0   : 90 45 40   on  A4（未配对——到轨道末尾收尾）
    //   delta 0   : FF 2F 00   end
    const track = [_]u8{
        0x00, 0x90, 0x3C, 0x40,
        0x60, 0x3C, 0x00, 0x00,
        0x3E, 0x40, 0x30, 0x3E,
        0x00, 0x00, 0x90, 0x45,
        0x40, 0x00, 0xFF, 0x2F,
        0x00,
    };
    var file: std.ArrayListUnmanaged(u8) = .empty;
    defer file.deinit(allocator);
    try file.appendSlice(allocator, "MThd");
    try appendU32(allocator, &file, 6);
    try appendU16(allocator, &file, 0);
    try appendU16(allocator, &file, 1);
    try appendU16(allocator, &file, 96);
    try appendChunk(allocator, &file, &track);

    var parsed = try parse(allocator, file.items);
    defer parsed.deinit(allocator);
    try std.testing.expectEqual(@as(i32, 96), parsed.ticks_per_quarter);
    try std.testing.expectEqual(@as(usize, 3), parsed.notes.len);

    // C4：0..96
    try std.testing.expectEqual(@as(u8, 60), parsed.notes[0].pitch);
    try std.testing.expectEqual(@as(i64, 0), parsed.notes[0].start_tick);
    try std.testing.expectEqual(@as(i64, 96), parsed.notes[0].end_tick);
    // D4：96..144（running status + vel=0 off）
    try std.testing.expectEqual(@as(u8, 62), parsed.notes[1].pitch);
    try std.testing.expectEqual(@as(i64, 96), parsed.notes[1].start_tick);
    try std.testing.expectEqual(@as(i64, 144), parsed.notes[1].end_tick);
    // A4：144..144+（未配对 → 以轨道末尾收尾，至少 1 tick）
    try std.testing.expectEqual(@as(u8, 69), parsed.notes[2].pitch);
    try std.testing.expectEqual(@as(i64, 144), parsed.notes[2].start_tick);
    try std.testing.expect(parsed.notes[2].end_tick >= 145);
}

test "midi: 同音高重叠——note-off FIFO 配对最早的一个" {
    const allocator = std.testing.allocator;
    // 两次 on C4（0、48），两次 off（96、144）→ 音符 0..96 与 48..144
    const track = [_]u8{
        0x00, 0x90, 0x3C, 0x40,
        0x30, 0x90, 0x3C, 0x40,
        0x30, 0x80, 0x3C, 0x40,
        0x30, 0x80, 0x3C, 0x40,
        0x00, 0xFF, 0x2F, 0x00,
    };
    var file: std.ArrayListUnmanaged(u8) = .empty;
    defer file.deinit(allocator);
    try file.appendSlice(allocator, "MThd");
    try appendU32(allocator, &file, 6);
    try appendU16(allocator, &file, 0);
    try appendU16(allocator, &file, 1);
    try appendU16(allocator, &file, 96);
    try appendChunk(allocator, &file, &track);

    var parsed = try parse(allocator, file.items);
    defer parsed.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), parsed.notes.len);
    try std.testing.expectEqual(@as(i64, 0), parsed.notes[0].start_tick);
    try std.testing.expectEqual(@as(i64, 96), parsed.notes[0].end_tick);
    try std.testing.expectEqual(@as(i64, 48), parsed.notes[1].start_tick);
    try std.testing.expectEqual(@as(i64, 144), parsed.notes[1].end_tick);
}

test "midi: 导出 → 解析往返（音高/时值/通道）" {
    const allocator = std.testing.allocator;
    const q = steps_per_quarter;
    const notes = [_]ExportNote{
        .{ .start_step = 0, .len_steps = q, .pitch = 60, .channel = 0 }, // 四分音符
        .{ .start_step = q, .len_steps = @divTrunc(q, 2), .pitch = 64, .channel = 0 },
        .{ .start_step = 0, .len_steps = 4 * q, .pitch = 48, .channel = 3 }, // 另一通道
        .{ .start_step = 2 * q, .len_steps = 1, .pitch = 72, .channel = 15 }, // 最短
    };
    const bytes = try write(allocator, .{ .bpm = 140, .time_num = 3, .time_den = 4, .notes = &notes });
    defer allocator.free(bytes);

    // 头块自检（导出分辨率 = `export_tpq`）
    try std.testing.expectEqualStrings("MThd", bytes[0..4]);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, bytes[8..10], .big)); // format 1
    try std.testing.expectEqual(@as(u16, @intCast(export_tpq)), std.mem.readInt(u16, bytes[12..14], .big));

    var parsed = try parse(allocator, bytes);
    defer parsed.deinit(allocator);
    try std.testing.expectEqual(export_tpq, parsed.ticks_per_quarter);
    try std.testing.expectEqual(@as(usize, 4), parsed.notes.len);

    // 每个音符都能精确还原成步坐标（tpq 480 → tick = step × 20，整除无误差）
    for (notes) |want| {
        var found = false;
        for (parsed.notes) |got| {
            if (got.pitch != want.pitch or got.channel != want.channel) continue;
            const s = tickToStep(got.start_tick, parsed.ticks_per_quarter);
            const e = tickToStep(got.end_tick, parsed.ticks_per_quarter);
            if (s == want.start_step and e - s == want.len_steps) found = true;
        }
        try std.testing.expect(found);
    }
}

test "midi: 力度/通道声像（CC10）导出 → 解析往返" {
    const allocator = std.testing.allocator;
    const notes = [_]ExportNote{
        .{ .start_step = 0, .len_steps = 24, .pitch = 60, .channel = 0, .velocity = 40 },
        .{ .start_step = 24, .len_steps = 24, .pitch = 64, .channel = 0, .velocity = 127 },
        .{ .start_step = 48, .len_steps = 24, .pitch = 67, .channel = 1 }, // 通道 1：默认力度 / 声像
    };
    var cpan: [16]u8 = @splat(64);
    cpan[0] = 20; // 模拟乐器声像：通道 0 偏左
    const bytes = try write(allocator, .{ .notes = &notes, .channel_pan = cpan });
    defer allocator.free(bytes);

    var parsed = try parse(allocator, bytes);
    defer parsed.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), parsed.notes.len);

    // 通道声像：轨首一次性 CC10 → 解析为通道级值（导入时映射到乐器）
    try std.testing.expectEqual(@as(u8, 20), parsed.channel_pan[0]);
    try std.testing.expectEqual(@as(u8, 64), parsed.channel_pan[1]);

    // 力度逐音符还原；音符级声像一律居中（Sawdust 语义：声像在乐器/通道级）
    for (parsed.notes) |got| {
        switch (got.pitch) {
            60 => try std.testing.expectEqual(@as(u8, 40), got.velocity),
            64 => try std.testing.expectEqual(@as(u8, 127), got.velocity),
            67 => try std.testing.expectEqual(@as(u8, 100), got.velocity),
            else => unreachable,
        }
    }
}

test "midi: 轨名（FF03）/ 乐器名（FF04）/ 音色号（CC0+CC32+0xC0）导出 → 解析往返" {
    const allocator = std.testing.allocator;
    const notes = [_]ExportNote{
        .{ .start_step = 0, .len_steps = 96, .pitch = 60, .channel = 0 },
        .{ .start_step = 0, .len_steps = 96, .pitch = 38, .channel = 1 },
    };
    var names: [16]?[]const u8 = @splat(null);
    var insts: [16]?[]const u8 = @splat(null);
    var progs: [16]?Program = @splat(null);
    names[0] = "Lead";
    names[1] = "Drums";
    insts[0] = "Vital";
    insts[1] = "FluidR3_GM 128:0";
    progs[1] = .{ .bank = 128, .program = 0 }; // 打击乐 bank：MSB=1、LSB=0
    const bytes = try write(allocator, .{
        .notes = &notes,
        .track_names = names,
        .instrument_names = insts,
        .programs = progs,
    });
    defer allocator.free(bytes);

    var parsed = try parse(allocator, bytes);
    defer parsed.deinit(allocator);

    // 轨 0 = 指挥轨（无名）；之后每条音符轨一个名字（通道 0、1）
    try std.testing.expectEqual(@as(usize, 3), parsed.track_names.len);
    try std.testing.expectEqualStrings("Lead", parsed.track_names[1]);
    try std.testing.expectEqualStrings("Drums", parsed.track_names[2]);

    // 音色号：只有通道 1 写了 bank/program
    try std.testing.expect(!parsed.channel_program_set[0]);
    try std.testing.expect(parsed.channel_program_set[1]);
    try std.testing.expectEqual(@as(u8, 0), parsed.channel_program[1]);
    try std.testing.expect(parsed.channel_bank_set[1]);
    try std.testing.expectEqual(@as(u16, 128), parsed.channel_bank[1]);

    // FF 04 是乐器名，不参与导入（导入只认 FF 03）；但字节里得真有它
    try std.testing.expect(std.mem.indexOf(u8, bytes, "FluidR3_GM 128:0") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "Vital") != null);
}

test "midi: 解析容错（坏头 / 截断轨道 / SMPTE）" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidMidi, parse(allocator, "not midi at all!"));
    // 头块正常但轨道截断：能解析出已完成的事件（宽容）
    var file: std.ArrayListUnmanaged(u8) = .empty;
    defer file.deinit(allocator);
    try file.appendSlice(allocator, "MThd");
    try appendU32(allocator, &file, 6);
    try appendU16(allocator, &file, 0);
    try appendU16(allocator, &file, 1);
    try appendU16(allocator, &file, 96);
    try file.appendSlice(allocator, "MTrk");
    try appendU32(allocator, &file, 100); // 声称 100 字节，实际只有 4
    try file.appendSlice(allocator, &.{ 0x00, 0x90, 0x3C, 0x40 });
    var parsed = try parse(allocator, file.items);
    defer parsed.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), parsed.notes.len); // 未配对 → 收尾

    // SMPTE 时基（division 高位 1）→ 明确报错
    var smpte: std.ArrayListUnmanaged(u8) = .empty;
    defer smpte.deinit(allocator);
    try smpte.appendSlice(allocator, "MThd");
    try appendU32(allocator, &smpte, 6);
    try appendU16(allocator, &smpte, 0);
    try appendU16(allocator, &smpte, 0);
    try appendU16(allocator, &smpte, 0xE728); // SMPTE 标志
    try std.testing.expectError(error.SmpteTimeNotSupported, parse(allocator, smpte.items));
}

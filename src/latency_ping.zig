//! 往返延迟实测（ping，docs/recording.md「Step 6」）：在输出上发一串短探测脉冲，在输入上听回波。
//! 输出发出位置 → 输入最响位置 的差 = 往返延迟（帧）。设置页「测量往返延迟」读它显示实测值
//! （需要输出 → 输入的物理回环：一根线，或虚拟声卡 / 内录）。
//!
//! 两种驱动方式：
//! - **单回调**（`process`，用于单元测试/旧单回调模型）：同一块里同时写输出、读输入；
//! - **拆流**（`processOutput` + `processCapture`，生产路径）：播放和采集是两条独立设备流；
//!   输出按帧游标发脉冲，采集按采集帧游标找峰值；两个游标用各自回调的系统单调时钟原点
//!   （取多次回调最小值以抑制唤醒抖动）对齐，最终直接相减得到帧数（包含两端驱动缓冲）。
//!
//! 做法：
//! - 共 `default_probes`（6）个探测脉冲，间隔 `gap` 帧（引擎取 `max(4096, 采样率×0.3)`，约 0.3 秒）；
//!   第一个脉冲之前先空一个间隔，用来量输入底噪（均方根）；
//! - 脉冲是 7 帧三角包络 `{0.25, 0.5, 0.75, 1.0, 0.75, 0.5, 0.25}`，中心（第 3 帧）是时间基准；
//! - 每个间隔内听回波：窗口里 |输入| 的最大值必须超过门限 `max(0.004, 6 × 底噪)` 才算听到；
//! - 各次延迟排序取中位数（偶数个取中间两个的平均）；最大 − 最小 = 波动（> 8 帧判不稳定）；
//! - 找回数 < `max(2, ⌈发出数 / 2⌉)` 判「脉冲缺失」，一个都没找回判「没信号」。
//!
//! 线程模型（无锁；`state` 原子 = generation + phase 打包在 u64 里）：
//! - UI 线程：`start` / `startTimed` / `cancel` / `isRunning` / `isDone` / `takeResult`；
//! - 输出/采集实时回调：`processOutput` / `processCapture`（或单回调 `process`）——无分配、无阻塞；
//! - 参数在 `start*`（UI 线程、状态仍空闲）里先写好；回调只做**同 generation 的 CAS**
//!   （armed→running、running→finished）——`cancel()` 或重新 `start()` 后旧回调的 CAS 必然失败，
//!   不会把取消/重开后的状态覆盖成 running/finished，也不会冒出过期结果。

const std = @import("std");

/// 一次测量的探测脉冲数
pub const default_probes: u32 = 6;
pub const max_probes: u32 = 10;

/// 7 帧三角包络：中心（下标 3）就是脉冲的时间基准
const pulse_shape = [7]f32{ 0.25, 0.5, 0.75, 1.0, 0.75, 0.5, 0.25 };
const pulse_center: u32 = 3;

/// 听到回波的最低峰值（-48 dBFS）
const min_echo: f32 = 0.004;
/// 回波峰值还须超过底噪 RMS 的这么多倍
const echo_snr: f32 = 6.0;
/// 各次延迟极差超过这么多帧 = 不稳定（驱动抖动/漏样）
const max_jitter: u32 = 8;
/// 状态字：低 2 位 phase + 高位 generation
const phase_mask: u64 = 3;
const phase_idle: u8 = 0;
const phase_armed: u8 = 1;
const phase_running: u8 = 2;
const phase_finished: u8 = 3;

fn statePhase(s: u64) u8 {
    return @intCast(s & phase_mask);
}

fn stateGen(s: u64) u64 {
    return s >> 2;
}

fn stateMake(gen: u64, phase: u8) u64 {
    return (gen << 2) | @as(u64, phase);
}

pub const Problem = enum(u8) {
    none,
    /// 没听到任何回来的脉冲（没接回环 / 输入选错 / 静音）
    no_signal,
    /// 回来的脉冲不够（不到发出数的一半）
    clicks_missing,
    /// 各次延迟差太多（波动 > 8 帧）
    unstable,
};

pub fn problemText(p: Problem) []const u8 {
    return switch (p) {
        .none => "",
        .no_signal => "没听到返回的脉冲（需要输出→输入的物理回环或内录）",
        .clicks_missing => "只找回一部分脉冲（输入被节流或缓冲过大）",
        .unstable => "延迟不稳定（各次差得太多；驱动在这个缓冲下漏样）",
    };
}

pub const Result = struct {
    ok: bool = false,
    /// 往返延迟中位数（帧）
    frames: u32 = 0,
    /// 各次延迟的 max − min（帧）
    spread: u32 = 0,
    /// 找回的脉冲数 / 打出的脉冲数
    found: u32 = 0,
    sent: u32 = 0,
    /// 回来的峰值电平中位数（0..1）
    peak: f32 = 0.0,
    /// 输入底噪（RMS；第一个空窗里量）
    noise: f32 = 0.0,
    problem: Problem = .no_signal,

    /// 中位数延迟的毫秒值
    pub fn ms(self: Result, sample_rate: u32) f64 {
        if (sample_rate == 0) return 0;
        return 1000.0 * @as(f64, @floatFromInt(self.frames)) / @as(f64, @floatFromInt(sample_rate));
    }
};

pub const LatencyPing = struct {
    // ── UI ↔ 音频线程 共享 ──
    state: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    req_probes: std.atomic.Value(u32) = std.atomic.Value(u32).init(default_probes),
    req_gap: std.atomic.Value(u32) = std.atomic.Value(u32).init(14400),
    req_level: std.atomic.Value(f32) = std.atomic.Value(f32).init(0.5),
    req_sr: std.atomic.Value(u32) = std.atomic.Value(u32).init(48000),

    // ── 以下字段：音频线程在 running 时写；UI 只在 finished 时读（见文件头）──
    gap: u32 = 0, // 相邻脉冲的间隔帧数 ＝ 每次的听窗口
    probes: u32 = 0, // 本轮要打的脉冲数
    level: f32 = 0.5,
    sample_rate: u32 = 48000,
    cursor: u64 = 0, // 本轮已处理的帧数（单回调模式）
    next_tick: u64 = 0, // 下一个「结算回波 / 发脉冲」的帧
    emitted: u32 = 0,
    heard: u32 = 0,
    waiting: bool = false, // 是否正在听某个脉冲的回波
    echo_start: u64 = 0, // 正在听的回波的发出帧（脉冲第 1 帧）
    echo_peak: f32 = 0.0,
    echo_at: u64 = 0,
    quiet_sum: f64 = 0.0,
    quiet_frames: u32 = 0,
    delays: [max_probes]i64 = @splat(0),
    levels: [max_probes]f32 = @splat(0.0),

    // ── 拆流模式（processOutput / processCapture）──
    /// 采样率下的纳秒/帧；由 UI 线程在 start* 里写好
    ns_per_frame: f64 = 1_000_000_000.0 / 48000.0,
    /// 输出回调已经写出的帧数（仅输出回调线程读写）
    split_out_cursor: u64 = 0,
    /// 采集回调已经收到的帧数（仅采集回调线程读写）
    split_cap_cursor: u64 = 0,
    /// 输出回调已经发出的探测数（仅输出回调线程读写）
    split_emitted: u32 = 0,
    /// 每个探测脉冲中心在输出帧游标上的位置；输出线程按序写、再发布 `probes_emitted`
    probe_emit_cursor: [max_probes]std.atomic.Value(u64) = @splat(std.atomic.Value(u64).init(0)),
    /// 已发出的探测数（release/acquire 发布上面的游标）
    probes_emitted: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// 输出帧 0 对应的系统单调时钟（ns，取多次回调最小值，抑制回调唤醒抖动）
    out_origin_min: std.atomic.Value(i64) = std.atomic.Value(i64).init(std.math.maxInt(i64)),
    /// 采集帧 0 对应的系统单调时钟（ns，仅采集线程写）
    cap_origin_min: i64 = std.math.maxInt(i64),
    /// 采集回调记录的各探测窗口峰值与峰值所在采集帧游标（仅采集线程写）
    split_peak: [max_probes]f32 = @splat(0.0),
    split_peak_cursor: [max_probes]u64 = @splat(0),

    /// 测量进行中（请求已发出或音频线程正在测；完成待取不算）
    pub fn isRunning(self: *const LatencyPing) bool {
        const p = statePhase(self.state.load(.acquire));
        return p == phase_armed or p == phase_running;
    }

    /// 测完了、结果还没被 `takeResult` 取走
    pub fn isDone(self: *const LatencyPing) bool {
        return statePhase(self.state.load(.acquire)) == phase_finished;
    }

    /// UI 线程：请求开始（正在测 → false）。`gap` = 两次脉冲的间隔帧数（也是每次的听窗口）。
    /// 返回 true 只代表请求已发出：音频线程下一块看到才开始。
    pub fn start(self: *LatencyPing, probes: u32, gap: u32, level: f32) bool {
        return self.startTimed(probes, gap, level, 48000);
    }

    /// 拆流模式用：额外指定采样率，用于把系统单调时钟时间戳换算成帧。
    pub fn startTimed(self: *LatencyPing, probes: u32, gap: u32, level: f32, sample_rate: u32) bool {
        const cur = self.state.load(.acquire);
        const p = statePhase(cur);
        if (p == phase_armed or p == phase_running) return false;
        const n: u32 = @min(@max(probes, 1), max_probes);
        const g: u32 = @max(gap, 512);
        const lv: f32 = std.math.clamp(level, 0.02, 1.0);
        const sr: u32 = if (sample_rate == 0) 48000 else sample_rate;
        self.req_probes.store(n, .monotonic);
        self.req_gap.store(g, .monotonic);
        self.req_level.store(lv, .monotonic);
        self.req_sr.store(sr, .monotonic);
        // 先在 UI 线程把本轮字段全部初始化好，再发布 armed：
        // 播放/采集两个回调可能并发看到 armed，不能各自在回调里 arm（会互相踩）。
        self.armCommon(n, g, lv, sr);
        self.state.store(stateMake(stateGen(cur) +% 1, phase_armed), .release);
        return true;
    }

    /// UI 线程：取消（音频线程下一块看到 idle 即停；在途旧块的 generation CAS 会失败）。
    /// 完成后调用 = 丢弃结果。
    pub fn cancel(self: *LatencyPing) void {
        const cur = self.state.load(.acquire);
        self.state.store(stateMake(stateGen(cur), phase_idle), .release);
    }

    /// UI 线程：完成（`isDone()`）后取结果并回到空闲；未完成 → null（不改状态）。
    pub fn takeResult(self: *LatencyPing) ?Result {
        const cur = self.state.load(.acquire);
        if (statePhase(cur) != phase_finished) return null;
        const r = self.summarize();
        self.state.store(stateMake(stateGen(cur), phase_idle), .release);
        return r;
    }

    fn quietRms(self: *const LatencyPing) f32 {
        if (self.quiet_frames == 0) return 0;
        return @floatCast(@sqrt(self.quiet_sum / @as(f64, @floatFromInt(self.quiet_frames))));
    }

    /// UI 线程（start 时，状态仍空闲）：清零全部音频侧字段并写本轮参数。
    fn armCommon(self: *LatencyPing, probes: u32, gap: u32, level: f32, sample_rate: u32) void {
        self.probes = probes;
        self.gap = gap;
        self.level = level;
        self.sample_rate = sample_rate;
        self.ns_per_frame = 1_000_000_000.0 / @as(f64, @floatFromInt(@max(sample_rate, 1)));
        self.cursor = 0;
        self.next_tick = gap;
        self.emitted = 0;
        self.heard = 0;
        self.waiting = false;
        self.echo_start = 0;
        self.echo_peak = 0.0;
        self.echo_at = 0;
        self.quiet_sum = 0.0;
        self.quiet_frames = 0;
        @memset(self.delays[0..], 0);
        @memset(self.levels[0..], 0.0);
        self.split_out_cursor = 0;
        self.split_cap_cursor = 0;
        self.split_emitted = 0;
        self.probes_emitted.store(0, .release);
        for (&self.probe_emit_cursor) |*a| a.store(0, .release);
        self.out_origin_min.store(std.math.maxInt(i64), .release);
        self.cap_origin_min = std.math.maxInt(i64);
        @memset(self.split_peak[0..], 0.0);
        @memset(self.split_peak_cursor[0..], 0);
    }

    /// 一个间隔走完：先结算刚听完的回波，再决定是发下一个脉冲（true）还是收工（false）。
    fn closeWindow(self: *LatencyPing) bool {
        if (self.waiting) {
            const gate: f32 = @max(min_echo, echo_snr * self.quietRms());
            if (self.echo_peak > gate and self.heard < max_probes) {
                const mark: i64 = @intCast(self.echo_start + pulse_center);
                const peak: i64 = @intCast(self.echo_at);
                const d: i64 = peak - mark;
                if (d >= 0) {
                    self.delays[self.heard] = d;
                    self.levels[self.heard] = self.echo_peak;
                    self.heard += 1;
                }
            }
            self.waiting = false;
            self.echo_peak = 0.0;
        }
        if (self.emitted >= self.probes) return false;
        self.waiting = true;
        self.echo_start = self.next_tick;
        self.echo_peak = 0.0;
        self.echo_at = self.next_tick;
        self.emitted += 1;
        return true;
    }

    /// 音频线程：每个回调块调用一次。
    /// `input` = 交织的采集输入（只听**端口 0**；null = 没开采集 → 只会打脉冲 / 报没信号）；
    /// `output` = 交织的输出（脉冲叠加在 `renderBlock` 写好的内容上，所有声道同加；null = 无声）。
    pub fn process(self: *LatencyPing, input: ?[*]const f32, input_channels: u8, output: ?[*]f32, output_channels: u8, frames: u32) void {
        const cur = self.state.load(.acquire);
        const p = statePhase(cur);
        if (p == phase_armed) {
            if (self.state.cmpxchgStrong(cur, stateMake(stateGen(cur), phase_running), .release, .monotonic) != null) return;
        } else if (p != phase_running) {
            return;
        }
        const gen = stateGen(cur);
        if (frames == 0) return;

        const in_step: usize = @max(1, input_channels);
        const out_step: usize = @max(1, output_channels);
        const gap: u64 = self.gap;

        var i: u32 = 0;
        while (i < frames) : (i += 1) {
            const at: u64 = self.cursor + i;
            const idx: usize = @intCast(i);
            const x: f32 = if (input) |inp| @abs(inp[idx * in_step]) else 0.0;

            if (at == self.next_tick) {
                // 一个间隔结束：结算上一个回波 → 发下一个脉冲，或收工
                const more = self.closeWindow();
                self.next_tick = at + gap;
                if (!more) {
                    self.cursor = at;
                    // 仅当仍是本轮 running 才能置 finished：取消/重开改了 state 时 CAS 失败
                    _ = self.state.cmpxchgStrong(stateMake(gen, phase_running), stateMake(gen, phase_finished), .release, .monotonic);
                    return;
                }
            } else if (at < self.next_tick) {
                // 初始空窗：量底噪；之后的窗口：听回波最响处
                if (self.emitted == 0) {
                    const xd: f64 = x;
                    self.quiet_sum += xd * xd;
                    self.quiet_frames += 1;
                }
                if (self.waiting and x > self.echo_peak) {
                    self.echo_peak = x;
                    self.echo_at = at;
                }
            }

            // 当前脉冲的波形（跟着它跨块）
            if (self.waiting) {
                const off: u64 = at - self.echo_start;
                if (off < pulse_shape.len) {
                    const v: f32 = self.level * pulse_shape[@intCast(off)];
                    if (output) |out| {
                        const base: usize = idx * out_step;
                        var c: usize = 0;
                        while (c < out_step) : (c += 1) out[base + c] += v;
                    }
                }
            }
        }
        self.cursor += @as(u64, frames);
    }

    /// 拆流模式 · 输出实时回调：在输出帧游标上叠加探测脉冲，并发布脉冲中心的游标位置。
    /// `now_ns` = 本块第一帧的系统单调时钟时间戳（ns，用于校准输出/采集两个帧游标的原点）。
    pub fn processOutput(self: *LatencyPing, output: ?[*]f32, output_channels: u8, frames: u32, now_ns: i64) void {
        const cur = self.state.load(.acquire);
        const p = statePhase(cur);
        if (p == phase_armed) {
            if (self.state.cmpxchgStrong(cur, stateMake(stateGen(cur), phase_running), .release, .monotonic) != null) return;
        } else if (p != phase_running) {
            return;
        }
        if (frames == 0) return;

        const out_step: usize = @max(1, output_channels);
        const gap_frames: u64 = self.gap;
        const cursor0 = self.split_out_cursor;
        // 帧游标 → 时钟原点；取最小值：回调唤醒抖动永远让时间戳偏晚，最小值最接近真实帧边界。
        const origin_est: i64 = now_ns - originNsForCursor(cursor0, self.ns_per_frame);
        const prev_origin = self.out_origin_min.load(.monotonic);
        if (origin_est < prev_origin) self.out_origin_min.store(origin_est, .release);

        var i: u32 = 0;
        while (i < frames) : (i += 1) {
            const at: u64 = cursor0 + i;
            for (0..self.probes) |k| {
                // 第 k 个脉冲中心落在 (k+1)*gap（第一个 gap 留给底噪）
                const center: u64 = gap_frames * @as(u64, @intCast(k + 1));
                const pulse_start: u64 = center - pulse_center;
                if (at >= pulse_start and at < pulse_start + pulse_shape.len) {
                    const off: u64 = at - pulse_start;
                    const v: f32 = self.level * pulse_shape[@intCast(off)];
                    if (output) |out| {
                        const base: usize = @as(usize, @intCast(i)) * out_step;
                        var c: usize = 0;
                        while (c < out_step) : (c += 1) out[base + c] += v;
                    }
                    if (off == pulse_center) {
                        self.probe_emit_cursor[k].store(at, .release);
                        self.split_emitted = @intCast(k + 1);
                        self.probes_emitted.store(@intCast(k + 1), .release);
                    }
                }
            }
        }
        self.split_out_cursor = cursor0 + frames;
    }

    /// 拆流模式 · 采集实时回调：按采集帧游标把输入块落进各探测窗口找峰值；在所有探测
    /// 窗口都过期后结算并置 finished。`now_ns` = 本块第一帧的系统单调时钟时间戳（ns）。
    /// 只听输入端口 0（与原单回调模型一致）。
    pub fn processCapture(self: *LatencyPing, input: ?[*]const f32, input_channels: u8, frames: u32, now_ns: i64) void {
        const cur = self.state.load(.acquire);
        const p = statePhase(cur);
        if (p == phase_armed) {
            if (self.state.cmpxchgStrong(cur, stateMake(stateGen(cur), phase_running), .release, .monotonic) != null) return;
        } else if (p != phase_running) {
            return;
        }
        const gen = stateGen(cur);
        if (frames == 0) return;

        const in_step: usize = @max(1, input_channels);
        const ns_per_frame = self.ns_per_frame;
        const cursor0 = self.split_cap_cursor;
        const block_end = cursor0 + frames;
        const cap_origin_est: i64 = now_ns - originNsForCursor(cursor0, ns_per_frame);
        if (cap_origin_est < self.cap_origin_min) self.cap_origin_min = cap_origin_est;

        const out_origin = self.out_origin_min.load(.acquire);
        const have_offset = out_origin != std.math.maxInt(i64) and self.cap_origin_min != std.math.maxInt(i64);
        const offset_frames: i64 = if (have_offset) frameOffset(out_origin, self.cap_origin_min, ns_per_frame) else 0;
        const emitted: u32 = self.probes_emitted.load(.acquire);

        if (input) |inp| {
            // 底噪：只统计第一枚脉冲窗口之前的样本
            var quiet_frames_in_block: u64 = frames;
            if (emitted > 0 and have_offset) {
                const first_emit: i128 = @as(i128, self.probe_emit_cursor[0].load(.acquire));
                const first_expected = first_emit + @as(i128, offset_frames);
                const qend: u64 = if (first_expected <= @as(i128, cursor0))
                    0
                else if (first_expected >= @as(i128, block_end))
                    frames
                else
                    @intCast(first_expected - @as(i128, cursor0));
                quiet_frames_in_block = qend;
            } else if (emitted > 0) {
                quiet_frames_in_block = 0;
            }
            var j: u32 = 0;
            while (j < @as(u32, @intCast(@min(quiet_frames_in_block, frames)))) : (j += 1) {
                const x: f64 = inp[@as(usize, @intCast(j)) * in_step];
                self.quiet_sum += x * x;
                self.quiet_frames += 1;
            }

            // 每个已发出脉冲的听窗口（换算到采集帧游标）与本块求交
            const n_probes: u32 = @min(emitted, self.probes);
            if (have_offset) {
                var k: u32 = 0;
                while (k < n_probes) : (k += 1) {
                    const emit_cursor = self.probe_emit_cursor[k].load(.acquire);
                    const exp: i128 = @as(i128, emit_cursor) + @as(i128, offset_frames);
                    const wexp: i128 = exp + @as(i128, self.gap);
                    if (wexp <= @as(i128, cursor0) or exp >= @as(i128, block_end)) continue;
                    const lo: u64 = if (exp <= @as(i128, cursor0)) cursor0 else @intCast(exp);
                    const hi: u64 = if (wexp >= @as(i128, block_end)) block_end else @intCast(wexp);
                    if (hi <= lo) continue;
                    const j0: u32 = @intCast(lo - cursor0);
                    const j1: u32 = @intCast(hi - cursor0);
                    var jj: u32 = j0;
                    while (jj < j1) : (jj += 1) {
                        const x: f32 = @abs(inp[@as(usize, @intCast(jj)) * in_step]);
                        if (x > self.split_peak[k]) {
                            self.split_peak[k] = x;
                            self.split_peak_cursor[k] = cursor0 + jj;
                        }
                    }
                }
            }
        }
        self.split_cap_cursor = block_end;

        // 最后一枚脉冲的听窗口也走完 → 结算（两个帧游标已用单调时钟原点对齐）
        const emitted_after: u32 = self.probes_emitted.load(.acquire);
        if (self.probes > 0 and emitted_after >= self.probes) {
            const out_origin_after = self.out_origin_min.load(.acquire);
            if (out_origin_after != std.math.maxInt(i64) and self.cap_origin_min != std.math.maxInt(i64)) {
                const off_after = frameOffset(out_origin_after, self.cap_origin_min, ns_per_frame);
                const last_emit_cursor = self.probe_emit_cursor[@min(emitted_after, self.probes) - 1].load(.acquire);
                const end_cursor: i128 = @as(i128, last_emit_cursor) + @as(i128, off_after) + @as(i128, self.gap);
                if (@as(i128, block_end) >= end_cursor) {
                    self.finalizeSplit(emitted_after, off_after);
                    _ = self.state.cmpxchgStrong(stateMake(gen, phase_running), stateMake(gen, phase_finished), .release, .monotonic);
                }
            }
        }
    }

    /// 采集线程在最后一窗结束后调用：把峰值按底噪门限筛成 delays/levels，交给 summarize。
    fn finalizeSplit(self: *LatencyPing, emitted_count: u32, offset_frames: i64) void {
        self.emitted = emitted_count;
        self.heard = 0;
        self.waiting = false;
        const gate: f32 = @max(min_echo, echo_snr * self.quietRms());
        const max_i64: i128 = std.math.maxInt(i64);
        const n: u32 = @min(emitted_count, self.probes);
        var k: u32 = 0;
        while (k < n and self.heard < max_probes) : (k += 1) {
            const peak = self.split_peak[k];
            if (peak <= gate) continue;
            const emit_cursor = self.probe_emit_cursor[k].load(.acquire);
            const expected: i128 = @as(i128, emit_cursor) + @as(i128, offset_frames);
            const delay128: i128 = @as(i128, self.split_peak_cursor[k]) - expected;
            if (delay128 < 0) continue;
            self.delays[self.heard] = @intCast(@min(delay128, max_i64));
            self.levels[self.heard] = peak;
            self.heard += 1;
        }
    }

    /// 仅 UI 线程、且 `state` 的 phase == finished 时调（音频线程这时不再写这些字段）。
    fn summarize(self: *const LatencyPing) Result {
        var r = Result{ .sent = self.emitted, .found = self.heard, .noise = self.quietRms() };
        if (self.heard == 0) {
            r.problem = .no_signal;
            return r;
        }
        const n: usize = @min(self.heard, max_probes);
        var d: [max_probes]i64 = undefined;
        var lv: [max_probes]f32 = undefined;
        @memcpy(d[0..n], self.delays[0..n]);
        @memcpy(lv[0..n], self.levels[0..n]);
        std.mem.sort(i64, d[0..n], {}, std.sort.asc(i64));
        std.mem.sort(f32, lv[0..n], {}, std.sort.asc(f32));

        // 中位数：奇数取正中间；偶数取中间两个的平均
        const mid: i64 = if (n % 2 == 1) d[n / 2] else @divFloor(d[n / 2 - 1] + d[n / 2], 2);
        r.peak = if (n % 2 == 1) lv[n / 2] else (lv[n / 2 - 1] + lv[n / 2]) * 0.5;
        const span: i64 = d[n - 1] - d[0];
        r.spread = @intCast(@max(@as(i64, 0), span));
        if (mid > 0) r.frames = @intCast(@min(mid, std.math.maxInt(u32)));

        const need: u32 = @max(@as(u32, 2), (r.sent + 1) / 2);
        if (r.found < need) {
            r.problem = .clicks_missing;
        } else if (r.spread > max_jitter) {
            r.problem = .unstable;
        } else {
            r.problem = .none;
            r.ok = true;
        }
        return r;
    }
};

/// 帧游标 → 相对原点的纳秒偏移（四舍五入）。
fn originNsForCursor(cursor: u64, ns_per_frame: f64) i64 {
    const raw: f64 = @as(f64, @floatFromInt(cursor)) * ns_per_frame;
    const v = @round(raw);
    if (v >= @as(f64, @floatFromInt(std.math.maxInt(i64)))) return std.math.maxInt(i64);
    return @intFromFloat(v);
}

/// 两个流各自的原点（ns）→ 输出帧游标换算到采集帧游标时的帧偏移（四舍五入）。
fn frameOffset(out_origin_ns: i64, cap_origin_ns: i64, ns_per_frame: f64) i64 {
    const diff_ns: f64 = @floatFromInt(out_origin_ns - cap_origin_ns);
    return @intFromFloat(@round(diff_ns / ns_per_frame));
}

/// 测试用回环：把输出延迟 `delay` 帧后送进输入（模拟一根回环线）。
/// 每次 `run` 先按历史生成输入，再调 `ping.process`，最后把本块输出记进历史；
/// 所以模拟里 `delay` 必须不小于 `block`（同块内的输出还读不到）。
const Loopback = struct {
    line: [4096]f32 = @splat(0),
    delay: u32,
    /// 非 null 时按间隔交替（模拟不稳的驱动）
    alt_delay: ?u32 = null,
    gap: u32,
    block: u32,
    call: u32 = 0,

    fn run(self: *Loopback, ping: *LatencyPing) void {
        var inp: [1024]f32 = undefined;
        // 输出是交织双声道：进程按 `output_channels = 2` 写 out[idx*2] 与 out[idx*2+1]
        var out: [1024 * 2]f32 = undefined;
        const n: u32 = @min(self.block, inp.len);
        const base: u64 = @as(u64, self.call) * n;
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const at = base + i;
            const d: u32 = if (self.alt_delay) |d2|
                (if ((at / self.gap) % 2 == 0) self.delay else d2)
            else
                self.delay;
            inp[i] = if (at >= d) self.line[@intCast((at - d) & (self.line.len - 1))] else 0;
            out[i * 2] = 0;
            out[i * 2 + 1] = 0;
        }
        const in_ptr: ?[*]const f32 = &inp;
        const out_ptr: ?[*]f32 = &out;
        ping.process(in_ptr, 1, out_ptr, 2, n);
        i = 0;
        while (i < n) : (i += 1) {
            self.line[@intCast((base + i) & (self.line.len - 1))] = out[i * 2];
        }
        self.call += 1;
    }

    fn runToEnd(self: *Loopback, ping: *LatencyPing, limit: u32) void {
        var k: u32 = 0;
        while (!ping.isDone() and k < limit) : (k += 1) self.run(ping);
    }
};

test "latency_ping：已知延迟的回环 → 实测中位数 = 延迟、波动 0" {
    const testing = std.testing;
    var ping: LatencyPing = .{};
    try testing.expect(ping.start(6, 4096, 0.5));
    try testing.expect(ping.isRunning());

    var loop: Loopback = .{ .delay = 700, .gap = 4096, .block = 256 };
    loop.runToEnd(&ping, 400);
    try testing.expect(ping.isDone());
    try testing.expect(!ping.isRunning());

    const r = ping.takeResult().?;
    try testing.expect(r.ok);
    try testing.expectEqual(Problem.none, r.problem);
    try testing.expectEqual(@as(u32, 700), r.frames);
    try testing.expectEqual(@as(u32, 6), r.found);
    try testing.expectEqual(@as(u32, 6), r.sent);
    try testing.expectEqual(@as(u32, 0), r.spread);
    try testing.expectApproxEqAbs(@as(f32, 0.5), r.peak, 1e-3);
    try testing.expectEqual(@as(f32, 0.0), r.noise);
    try testing.expectApproxEqAbs(@as(f64, 14.583333), r.ms(48000), 1e-4);
    // 取走后回到空闲、再取为 null；可以再测
    try testing.expect(!ping.isDone());
    try testing.expect(ping.takeResult() == null);
    try testing.expect(ping.start(6, 4096, 0.5));
}

test "latency_ping：块比间隔小/大、脉冲峰值落在块边界附近都测得准" {
    const testing = std.testing;
    // 块 100 帧（≪ 间隔），延迟 1234；7 帧的脉冲可能跨 2–3 个块
    var ping: LatencyPing = .{};
    try testing.expect(ping.start(5, 2048, 0.4));
    var loop: Loopback = .{ .delay = 1234, .gap = 2048, .block = 100 };
    loop.runToEnd(&ping, 3000);
    const r = ping.takeResult().?;
    try testing.expect(r.ok);
    try testing.expectEqual(@as(u32, 1234), r.frames);
    try testing.expectEqual(@as(u32, 5), r.found);
    try testing.expectEqual(@as(u32, 0), r.spread);

    // 块 1024 帧：一次块里跨多个间隔也不漏（延迟须不小于块，见 `Loopback` 的模拟方式）
    var ping2: LatencyPing = .{};
    try testing.expect(ping2.start(6, 1500, 0.5));
    var loop2: Loopback = .{ .delay = 1300, .gap = 1500, .block = 1024 };
    loop2.runToEnd(&ping2, 200);
    const r2 = ping2.takeResult().?;
    try testing.expect(r2.ok);
    try testing.expectEqual(@as(u32, 1300), r2.frames);
    try testing.expectEqual(@as(u32, 6), r2.found);
}

test "latency_ping：输入没信号 → no_signal；延迟交替抖动 → unstable" {
    const testing = std.testing;

    // 输入全是 0：脉冲打出去了，但一个都没回来
    var ping: LatencyPing = .{};
    try testing.expect(ping.start(6, 2048, 0.5));
    var silent_in: [512]f32 = @splat(0);
    var out: [512]f32 = @splat(0);
    var b: u32 = 0;
    while (!ping.isDone() and b < 200) : (b += 1) {
        const in_ptr: ?[*]const f32 = &silent_in;
        const out_ptr: ?[*]f32 = &out;
        ping.process(in_ptr, 1, out_ptr, 2, 512);
    }
    const r = ping.takeResult().?;
    try testing.expect(!r.ok);
    try testing.expectEqual(Problem.no_signal, r.problem);
    try testing.expectEqual(@as(u32, 0), r.found);
    try testing.expectEqual(@as(u32, 6), r.sent);

    // 延迟在 700 / 800 帧间交替：每次都找到了，但波动 100 帧 → unstable
    var ping2: LatencyPing = .{};
    try testing.expect(ping2.start(6, 4096, 0.5));
    var loop: Loopback = .{ .delay = 700, .alt_delay = 800, .gap = 4096, .block = 256 };
    loop.runToEnd(&ping2, 400);
    const r2 = ping2.takeResult().?;
    try testing.expect(!r2.ok);
    try testing.expectEqual(Problem.unstable, r2.problem);
    try testing.expectEqual(@as(u32, 6), r2.found);
    try testing.expect(r2.spread >= 100);
}

test "latency_ping：运行中拒绝二次开始；取消后不再运行、无结果；空闲时无副作用" {
    const testing = std.testing;
    var ping: LatencyPing = .{};
    var out: [256]f32 = @splat(0);
    var inp: [256]f32 = @splat(0);
    // 空闲：process 直接返回，输出不动
    {
        const in_ptr: ?[*]const f32 = &inp;
        const out_ptr: ?[*]f32 = &out;
        for (&out) |*x| x.* = 0.25;
        ping.process(in_ptr, 1, out_ptr, 2, 256);
        try testing.expectEqual(@as(f32, 0.25), out[0]);
        try testing.expect(!ping.isRunning());
        try testing.expect(!ping.isDone());
        try testing.expect(ping.takeResult() == null);
    }
    try testing.expect(ping.start(6, 2048, 0.5));
    try testing.expect(!ping.start(6, 2048, 0.5)); // 正在测 → 拒绝
    try testing.expect(ping.takeResult() == null); // 没测完 → 取不到
    ping.cancel();
    try testing.expect(!ping.isRunning());
    {
        const in_ptr: ?[*]const f32 = &inp;
        const out_ptr: ?[*]f32 = &out;
        ping.process(in_ptr, 1, out_ptr, 2, 256);
    }
    try testing.expect(!ping.isDone());
    try testing.expect(ping.takeResult() == null);
    // 取消后可再次开始
    try testing.expect(ping.start(4, 2048, 0.5));
    try testing.expect(ping.isRunning());
    ping.cancel();
}

test "latency_ping：拆流（输出回调 + 采集回调按帧游标/时钟原点回环）→ 中位数 = 延迟" {
    const testing = std.testing;
    const sr: u32 = 48000;
    const block: u32 = 480; // 10 ms
    const block_ns: i64 = 10_000_000;
    const delay_frames: u32 = 700;
    var ping: LatencyPing = .{};
    try testing.expect(ping.startTimed(6, 4096, 0.5, sr));

    var hist: [8192]f32 = @splat(0);
    var t: i64 = 1_000_000_000;
    var block_i: u32 = 0;
    var steps: u32 = 0;
    while (!ping.isDone() and steps < 200) : (steps += 1) {
        var out: [block * 2]f32 = undefined;
        @memset(&out, 0);
        ping.processOutput(&out, 2, block, t);
        const base = @as(u64, block_i) * block;
        var j: u32 = 0;
        while (j < block) : (j += 1) hist[@intCast((base + j) & (hist.len - 1))] = out[j * 2];

        var inp: [block]f32 = undefined;
        j = 0;
        while (j < block) : (j += 1) {
            const abs = base + j;
            inp[j] = if (abs >= delay_frames)
                hist[@intCast((abs - delay_frames) & (hist.len - 1))]
            else
                0;
        }
        ping.processCapture(&inp, 1, block, t);
        t += block_ns;
        block_i += 1;
    }
    try testing.expect(ping.isDone());
    const r = ping.takeResult().?;
    try testing.expect(r.ok);
    try testing.expectEqual(Problem.none, r.problem);
    try testing.expectEqual(delay_frames, r.frames);
    try testing.expectEqual(@as(u32, 6), r.found);
    try testing.expectEqual(@as(u32, 6), r.sent);
    try testing.expectEqual(@as(u32, 0), r.spread);
    try testing.expectApproxEqAbs(@as(f32, 0.5), r.peak, 1e-3);
    try testing.expectEqual(@as(f32, 0.0), r.noise);
}

test "latency_ping：拆流不同块大小（输出 480 / 采集 384）也能按游标对齐" {
    const testing = std.testing;
    const sr: u32 = 48000;
    const ns_per_frame: f64 = 1_000_000_000.0 / @as(f64, @floatFromInt(sr));
    const out_block: u32 = 480; // 10 ms
    const cap_block: u32 = 384; // 8 ms
    const delay_frames: u64 = 700;
    var ping: LatencyPing = .{};
    try testing.expect(ping.startTimed(6, 4096, 0.5, sr));

    var hist: [8192]f32 = @splat(0);
    var next_out: u64 = 0;
    var next_cap: u64 = 0;
    const base: i64 = 3_000_000_000;
    var steps: u32 = 0;
    while (!ping.isDone() and steps < 400) : (steps += 1) {
        const t_out = base + @as(i64, @intFromFloat(@round(@as(f64, @floatFromInt(next_out)) * ns_per_frame)));
        const t_cap = base + @as(i64, @intFromFloat(@round(@as(f64, @floatFromInt(next_cap)) * ns_per_frame)));
        if (t_out <= t_cap) {
            var out: [out_block * 2]f32 = undefined;
            @memset(&out, 0);
            ping.processOutput(&out, 2, out_block, t_out);
            var j: u32 = 0;
            while (j < out_block) : (j += 1) hist[@intCast((next_out + j) & (hist.len - 1))] = out[j * 2];
            next_out += out_block;
        } else {
            var inp: [cap_block]f32 = undefined;
            var j: u32 = 0;
            while (j < cap_block) : (j += 1) {
                const abs = next_cap + j;
                inp[j] = if (abs >= delay_frames)
                    hist[@intCast((abs - delay_frames) & (hist.len - 1))]
                else
                    0;
            }
            ping.processCapture(&inp, 1, cap_block, t_cap);
            next_cap += cap_block;
        }
    }
    try testing.expect(ping.isDone());
    const r = ping.takeResult().?;
    try testing.expect(r.ok);
    try testing.expectEqual(@as(u32, 6), r.found);
    try testing.expectEqual(@as(u32, 6), r.sent);
    try testing.expectEqual(@as(u32, @intCast(delay_frames)), r.frames);
    try testing.expectEqual(@as(u32, 0), r.spread);
}

test "latency_ping：拆流无输入 → no_signal（仍能按时间线收工）" {
    const testing = std.testing;
    const block: u32 = 512;
    var ping: LatencyPing = .{};
    try testing.expect(ping.startTimed(6, 2048, 0.5, 48000));
    var silent: [block]f32 = @splat(0);
    var out: [block * 2]f32 = @splat(0);
    var t: i64 = 2_000_000_000;
    var steps: u32 = 0;
    while (!ping.isDone() and steps < 200) : (steps += 1) {
        ping.processOutput(&out, 2, block, t);
        ping.processCapture(&silent, 1, block, t);
        t += @as(i64, block) * 1_000_000_000 / 48000;
    }
    try testing.expect(ping.isDone());
    const r = ping.takeResult().?;
    try testing.expect(!r.ok);
    try testing.expectEqual(Problem.no_signal, r.problem);
    try testing.expectEqual(@as(u32, 0), r.found);
    try testing.expectEqual(@as(u32, 6), r.sent);
}

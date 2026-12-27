//! 音频导入（P2）：**单工作线程 + 队列 + 原子进度**。
//!
//! 设计要点（用户拍板）：
//! - **统一异步**：所有拖入都走这条路，没有"小文件同步快路径"；
//! - **单 worker**：同一时刻只有一个解码在跑 → 内存天然有界、并发面最小；
//! - **缓冲"轮到时"分配**（不是入队时）：队列里只放元数据，
//!   所以拖 5 个 30 分钟文件也不会一次性吃掉 3.5 GB；
//! - **分块解码**：每次读 `chunk_frames` 帧 —— 取消能及时响应（毫秒级），
//!   进度百分比也才有意义（整块读的话只有 0% 和 100%）。
//!
//! 线程契约（**硬性**，违反即崩/泄漏）：
//! - worker **只写自己 job 的缓冲与原子量**；不分配、不 free、不碰 `App`；
//! - 只有 UI 线程分配/释放/读 App 状态；
//! - 状态转移：`queued` --(UI 提升)--> `running` --(worker)--> `done|failed|cancelled`；
//! - `done` 之后由 UI 线程 `takeBuffers()` **过继**缓冲给资产池，`destroyJob` 不再释放它们。
const std = @import("std");
// miniaudio 绑定：**按平台选择**。结构体布局随编译期启用的后端变化
// （Linux 的 ma_device/ma_context 内嵌 pulse/alsa/jack 状态 → sizeof 比 Windows 大 464 字节），
// 所以用同一份绑定会在跨平台时**越界写**。两份都由 `zig translate-c` 生成并入库。
const builtin = @import("builtin");
const ma = if (builtin.os.tag == .windows)
    @import("c/miniaudio_win.zig")
else if (builtin.os.tag == .macos)
    @import("c/miniaudio_macos.zig")
else
    @import("c/miniaudio_linux.zig");
const audio = @import("audio.zig");
const port_io = @import("port_io.zig");

/// 波形峰值桶（`App.AudioAsset.Peak` 直接复用它当单一真源）
pub const Peak = struct { min: f32, max: f32 };

pub const State = enum(u32) { queued, running, done, failed, cancelled };

pub const FailReason = enum(u8) {
    none = 0,
    open_failed,
    decode_failed,

    /// 失败原因文案（失败 toast 用）
    pub fn text(self: FailReason) []const u8 {
        return switch (self) {
            .none => "",
            .open_failed => "打不开文件（格式不支持/文件缺失）",
            .decode_failed => "解码失败或内存不足",
        };
    }
};

/// 存储计划（**P3a**：导入时定，解码/分配/取样三方共用）
///
/// 内存对比（立体声 48k，1 分钟）：
/// - 16-bit 源 → `i16` 立体声 4 B/帧 = 11 MB；单声道再减半 = 5.5 MB
/// - 24/32f 源 → `f32`（零损失，不省）
pub const Plan = struct {
    /// true = 存 `i16`（位深 ≤ 16、以及有损格式）；false = 存 `f32`
    store_s16: bool = true,
    /// 1 = 单声道（**保留**，不强制上混）；2 = 立体声
    channels: u8 = 2,

    pub fn maFormat(self: Plan) ma.ma_format {
        return if (self.store_s16) ma.ma_format_s16 else ma.ma_format_f32;
    }

    pub fn maChannels(self: Plan) u32 {
        return if (self.channels < 2) 1 else 2;
    }

    /// 每采样点字节数
    pub fn bytesPerSample(self: Plan) u64 {
        return if (self.store_s16) @sizeOf(i16) else @sizeOf(f32);
    }
};

/// 阶段 A（UI 线程，毫秒级）读到的文件头信息
pub const Header = struct {
    native_sr: u32,
    /// 原生帧数
    total_frames: u64,
    /// 引擎帧数（`total / ratio`；**解码前**就能算出片段长度）
    eng_frames: u64,
    /// 存储计划（声道数 + i16/f32）
    plan: Plan = .{},

    /// **原生时长**（毫秒；0 = 未知）。媒体重定位的「时长」条件用它——
    /// 与引擎采样率无关（改采样率/重编码都不变，所以比字节数更耐久）。
    pub fn durMs(self: Header) u32 {
        const sr: u64 = @max(1, self.native_sr);
        const ms: u64 = self.total_frames * 1000 / sr;
        return @intCast(@min(ms, std.math.maxInt(u32)));
    }
};

/// 单文件内存预算：超过就拒绝导入。
/// 替代旧的“30 分钟上限”——同样时长在不同格式/声道下能差 4 倍，按字节算才准。
/// 16-bit 立体声 48k 下 ≈ 91 分钟。
pub const max_file_bytes: u64 = 1 << 30; // 1 GB

// 文件头探测/同步解码用的阻塞 io（见 `port_io.zig`）

/// 读容器位深（决定 i16 / f32）。`null` = 无法判断 → 用 f32 兜底（宁可不省也不降精度）。
/// - WAV：`fmt ` 块的 `wBitsPerSample`；`WAVE_FORMAT_EXTENSIBLE` 一律当 >16（可能是 24-in-32）
/// - FLAC：`STREAMINFO` 的 bits-per-sample
/// - MP3 / OGG（有损）：16—— 编码噪底本来远高于 −96 dB
fn sourceBitDepth(path: []const u8) ?u16 {
    const io = port_io.blocking();
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    var buf: [4096]u8 = undefined;
    const n = f.readPositionalAll(io, buf[0..], 0) catch return null;
    const h: []const u8 = buf[0..n];

    if (h.len >= 12 and std.mem.eql(u8, h[0..4], "RIFF") and std.mem.eql(u8, h[8..12], "WAVE")) {
        var off: usize = 12;
        while (off + 8 <= h.len) {
            const sz: usize = std.mem.readInt(u32, h[off + 4 ..][0..4], .little);
            if (std.mem.eql(u8, h[off .. off + 4], "fmt ")) {
                if (off + 24 > h.len) return null;
                const afmt = std.mem.readInt(u16, h[off + 8 ..][0..2], .little);
                const bits = std.mem.readInt(u16, h[off + 22 ..][0..2], .little);
                if (afmt == 0xFFFE) return null; // extensible：可能 24-in-32，保守走 f32
                return if (bits == 0) null else bits;
            }
            off += 8 + sz + (sz & 1);
        }
        return null;
    }
    if (h.len >= 26 and std.mem.eql(u8, h[0..4], "fLaC")) {
        // STREAMINFO 必须是第一个元数据块：magic(4) + 块头(4) → 数据从 8 开始
        // 其内 offset 10 起是 8 字节打包字段：20b 采样率 + 3b 声道 + 5b 位深 + 36b 总帧数
        const v = std.mem.readInt(u64, h[18..26], .big);
        const bps: u16 = @intCast((v >> 36) & 0x1F);
        return if (bps == 0) null else bps;
    }
    if (h.len >= 4) {
        if (std.mem.eql(u8, h[0..4], "OggS")) return 16;
        if (std.mem.eql(u8, h[0..3], "ID3")) return 16;
        if (h[0] == 0xFF and (h[1] & 0xE0) == 0xE0) return 16; // MPEG 帧同步
    }
    return null;
}

/// 单次解码块（帧）：48 kHz 下约 0.68 s。取 64k 是"取消响应 vs 调用开销"的折中。
const chunk_frames: usize = 65536;

/// 峰值目标桶数（与历史实现保持一致，UI 波形数量感不变）
const peak_buckets: usize = 4096;

/// 导入**目标**（一个 job 可以服务多个目标：工程里多个垫/样式引用同一采样时只解一次）。
///
/// 为什么用 union：播放列表要挂到**样式下标**（`audio_styles`），而鼓组采样层要挂到
/// **层 uid**（层可被增删/重排，下标不稳）。以前 Job 只有 `style: usize`，
/// 所以鼓组那条路只能同步解码（在 UI 线程上拉——工程里采样一多就“未响应”）。
pub const Target = union(enum) {
    /// 音频样式（`App.audio_styles` 下标）
    style: usize,
    /// 鼓组采样层（乐器与层各自用 **uid**）
    kit_layer: struct { instrument_uid: u32, layer_uid: u32 },

    /// 两个目标是否指向同一处（union 不能直接 `==`）
    pub fn eql(a: Target, b: Target) bool {
        return switch (a) {
            .style => |si| switch (b) {
                .style => |sj| si == sj,
                else => false,
            },
            .kit_layer => |ka| switch (b) {
                .kit_layer => |kb| ka.instrument_uid == kb.instrument_uid and ka.layer_uid == kb.layer_uid,
                else => false,
            },
        };
    }
};

pub const Job = struct {
    /// 源文件路径（job 独占；UI 线程 dup/free）
    path: []u8 = &.{},
    /// 完成后要“挂资产”的所有目标（UI 线程维护；worker 不碰）
    targets: std.ArrayListUnmanaged(Target) = .empty,
    native_sr: u32 = 0,
    eng_sr: u32 = 0,
    total_frames: u64 = 0,
    /// 引擎帧数（片段长度来源；来自文件头）
    eng_frames: u64 = 0,

    // ── 提升为 active 时在 UI 线程分配（worker 只写内容）──
    /// 存储计划：决定 `frames_s16` / `frames_f32` 哪个非空
    plan: Plan = .{},
    frames_s16: []i16 = &.{},
    frames_f32: []f32 = &.{},
    peaks: []Peak = &.{},
    peak_frames: u32 = 0,
    /// 完成时实际解出的帧数（< total 表示文件比头里声明的短）
    got_frames: u64 = 0,
    /// 文件内容指纹 + 字节数（worker 算；媒体重定位的身份）
    fp: u64 = 0,
    file_bytes: u64 = 0,

    state: std.atomic.Value(State) = .init(.queued),
    cancel: std.atomic.Value(bool) = .init(false),
    done_frames: std.atomic.Value(u64) = .init(0),
    fail_reason: std.atomic.Value(u8) = .init(0),

    /// 进度（0..1）；total == 0 时按 0 处理
    pub fn progress(self: *const Job) f32 {
        const total = self.total_frames;
        if (total == 0) return 0;
        const done = @min(self.done_frames.load(.acquire), total);
        return @floatCast(@as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(total)));
    }

    /// 本 job 是否服务于某个目标
    pub fn hasTarget(self: *const Job, t: Target) bool {
        for (self.targets.items) |x| if (x.eql(t)) return true;
        return false;
    }
};

pub const Manager = struct {
    allocator: std.mem.Allocator = undefined,
    io: std.Io = undefined,
    started: bool = false,

    /// 待处理（只有元数据；缓冲在提升时才分配）
    queue: std.ArrayListUnmanaged(*Job) = .empty,
    /// 正在解码的 job（同一时刻最多一个）
    active: ?*Job = null,
    /// **僵尸 job**：`drain` 超时后不敢当场释放（worker 可能仍在里面读文件/哈希，
    /// 释放就是 use-after-free）。交给 worker 跑完，等状态终结后再回收。
    zombies: std.ArrayListUnmanaged(*Job) = .empty,
    /// 交给 worker 的指针：UI 写 → wake；worker 取走后清 null
    handoff: std.atomic.Value(?*Job) = .init(null),
    /// 唤醒序号（配合 futex；worker 侧零轮询、空闲零 CPU）
    wake: std.atomic.Value(u32) = .init(0),
    quit: std.atomic.Value(bool) = .init(false),
    worker: ?std.Thread = null,

    // ── 阶段 A：读文件头（UI 线程；毫秒级）──
    /// 打开解码器只取格式与时长；失败/非音频/超长 → null
    pub fn probeFile(path: []const u8, eng_sr: u32) ?Header {
        const cfg = ma.ma_decoder_config_init(ma.ma_format_f32, 0, 0);
        var dec: ma.ma_decoder = undefined;
        if (initDecoderFile(path, &cfg, &dec) != ma.MA_SUCCESS) return null;
        defer _ = ma.ma_decoder_uninit(&dec);

        var native_sr: ma.ma_uint32 = eng_sr;
        var ch_out: ma.ma_uint32 = 2;
        var fmt_out: ma.ma_format = ma.ma_format_f32;
        if (ma.ma_decoder_get_data_format(&dec, &fmt_out, &ch_out, &native_sr, null, 0) != ma.MA_SUCCESS) return null;
        if (native_sr == 0) native_sr = eng_sr;
        if (ch_out == 0) ch_out = 2; // 防御：个别后端不给声道信息
        var total: ma.ma_uint64 = 0;
        if (ma.ma_decoder_get_length_in_pcm_frames(&dec, &total) != ma.MA_SUCCESS) return null;
        if (total == 0) {
            // **Vorbis 恒返回 0**（stb_vorbis 在 push 模式下没法给总长，miniaudio 文档明写）
            // → 用 stb_vorbis 自己读**末页**拿帧数（瞬时，不解码）。
            // 其它“拿不到长度”的来源（如流式 mp3）这里也会失败 → 保持旧行为（拒载）。
            const n = oggFrames(path);
            if (n <= 0) return null;
            total = @intCast(n);
        }

        // 存储计划：位深 ≤ 16 / 有损 → i16；24·32f / 未知 → f32。声道 ≥ 2 一律存 2。
        const plan: Plan = .{
            .store_s16 = (sourceBitDepth(path) orelse 32) <= 16,
            .channels = if (ch_out >= 2) 2 else 1,
        };
        // 内存闸门（字节，不是时长）
        const need: u64 = @as(u64, total) * plan.maChannels() * plan.bytesPerSample();
        if (need > max_file_bytes) return null;

        const sr_eng: u64 = @max(1, eng_sr);
        const eng_frames: u64 = @intCast(@as(u64, total) * sr_eng / @as(u64, native_sr));
        return .{
            .native_sr = @intCast(native_sr),
            .total_frames = @intCast(total),
            .eng_frames = @max(1, eng_frames),
            .plan = plan,
        };
    }

    /// 峰值分桶（UI 线程在提升时用；与历史实现同口径）
    fn bucketFor(total_frames: u64) struct { bucket: usize, npeaks: usize } {
        const n: usize = @intCast(@max(1, total_frames));
        const bucket: usize = @max(1, n / peak_buckets);
        const npeaks: usize = (n + bucket - 1) / bucket;
        return .{ .bucket = bucket, .npeaks = @max(1, npeaks) };
    }

    /// 单遍峰值更新（供 worker 与同步导入共用——**唯一一份算法**）
    /// 格式分支只判一次，内层循环无 switch。
    pub fn updatePeaks(
        frames: audio.SampleFrames,
        channels: u8,
        s0: usize,
        s1: usize,
        peaks: []Peak,
        bucket: usize,
        stride: usize,
    ) void {
        const mono = channels < 2;
        switch (frames) {
            .s16 => |fs| updatePeaksSlice(i16, fs, 1.0 / 32768.0, mono, s0, s1, peaks, bucket, stride),
            .f32 => |fs| updatePeaksSlice(f32, fs, 1.0, mono, s0, s1, peaks, bucket, stride),
        }
    }

    /// 样本值 → f32（i16/f32 两种元素类型共用一套循环）
    inline fn toF32(comptime T: type, v: T) f32 {
        return if (T == f32) v else @floatFromInt(v);
    }

    fn updatePeaksSlice(
        comptime T: type,
        fs: []const T,
        scale: f32,
        mono: bool,
        s0: usize,
        s1: usize,
        peaks: []Peak,
        bucket: usize,
        stride: usize,
    ) void {
        if (bucket == 0 or peaks.len == 0) return;
        var pi = s0 / bucket;
        while (pi < peaks.len and pi * bucket < s1) : (pi += 1) {
            const b0 = @max(s0, pi * bucket);
            const b1 = @min(s1, (pi + 1) * bucket);
            if (b1 <= b0) continue;
            var mn: f32 = 1;
            var mx: f32 = -1;
            var fi = b0;
            while (fi < b1) : (fi += stride) {
                const m: f32 = if (mono)
                    toF32(T, fs[fi]) * scale
                else
                    (toF32(T, fs[fi * 2]) + toF32(T, fs[fi * 2 + 1])) * 0.5 * scale;
                mn = @min(mn, m);
                mx = @max(mx, m);
            }
            if (mn > mx) {
                mn = 0;
                mx = 0;
            }
            if (b0 == pi * bucket) {
                peaks[pi] = .{ .min = mn, .max = mx };
            } else { // 跨块桶：取更宽的包络
                peaks[pi] = .{ .min = @min(peaks[pi].min, mn), .max = @max(peaks[pi].max, mx) };
            }
        }
    }

    /// 首次使用时启动 worker（拿到 allocator/io 后必须调一次）
    /// **起线程失败不能当成“已启动”**：否则 `enqueue` 会一直往队列塞、`promote` 把 job
    /// 交给一个不存在的 worker → 状态栏“后台载入音频 (N)…”永远卡着不动（静默永久阻塞）。
    /// 起不来就让 `enqueue` 返回 null（调用方按“导入失败”处理：标缺失 + toast）。
    fn ensureStarted(self: *Manager, allocator: std.mem.Allocator, io: std.Io) void {
        if (self.started) return;
        self.allocator = allocator;
        self.io = io;
        self.worker = std.Thread.spawn(.{}, workerMain, .{self}) catch null;
        self.started = self.worker != null;
    }

    // ── 阶段 A：入队（UI 线程）──
    /// 入队（或**挂到同路径的未完成 job 上**——同一采样被多个目标引用时只解一次）。
    pub fn enqueue(
        self: *Manager,
        allocator: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        target: Target,
        hdr: Header,
        eng_sr: u32,
    ) ?*Job {
        self.ensureStarted(allocator, io);
        if (!self.started) return null; // 线程起不来 → 当导入失败（不要塞进一个没人消费的队列）
        // 同路径已在排队/进行中 → 直接追加目标
        if (self.findPending(path)) |job| {
            job.targets.append(self.allocator, target) catch {};
            return job;
        }
        const job = self.allocator.create(Job) catch return null;
        const p = self.allocator.dupe(u8, path) catch {
            self.allocator.destroy(job);
            return null;
        };
        job.* = .{
            .path = p,
            .native_sr = hdr.native_sr,
            .eng_sr = @max(1, eng_sr),
            .total_frames = hdr.total_frames,
            .eng_frames = hdr.eng_frames,
            .plan = hdr.plan,
        };
        job.targets.append(self.allocator, target) catch {};
        self.queue.append(self.allocator, job) catch {
            job.targets.deinit(self.allocator);
            self.allocator.free(p);
            self.allocator.destroy(job);
            return null;
        };
        return job;
    }

    /// 同路径的未完成 job（排队中或进行中）
    fn findPending(self: *Manager, path: []const u8) ?*Job {
        if (self.active) |a| {
            if (std.mem.eql(u8, a.path, path)) return a;
        }
        for (self.queue.items) |q| {
            if (std.mem.eql(u8, q.path, path)) return q;
        }
        return null;
    }

    /// UI 每帧：取走**已结束**的 active（done/failed/cancelled），交给 App 收尾。
    pub fn takeFinished(self: *Manager) ?*Job {
        const job = self.active orelse return null;
        const st = job.state.load(.acquire);
        if (st == .queued or st == .running) return null;
        self.active = null;
        return job;
    }

    /// UI 每帧：空闲且队列非空 → **在这里分配缓冲**（不在入队时）→ 唤醒 worker。
    /// 分配失败：把该 job 直接标 failed 并留在 active，等 `takeFinished` 收尾。
    pub fn promote(self: *Manager) void {
        if (self.active != null) return;
        const job = blk: {
            if (self.queue.items.len == 0) return;
            break :blk self.queue.orderedRemove(0);
        };
        self.active = job;
        const nframes: usize = @intCast(@max(1, job.total_frames));
        const b = bucketFor(job.total_frames);
        const n_samples = nframes * job.plan.maChannels();
        if (job.plan.store_s16) {
            job.frames_s16 = self.allocator.alloc(i16, n_samples) catch {
                job.fail_reason.store(@backingInt(FailReason.decode_failed), .release);
                job.state.store(.failed, .release);
                return;
            };
        } else {
            job.frames_f32 = self.allocator.alloc(f32, n_samples) catch {
                job.fail_reason.store(@backingInt(FailReason.decode_failed), .release);
                job.state.store(.failed, .release);
                return;
            };
        }
        job.peaks = self.allocator.alloc(Peak, b.npeaks) catch {
            freeFrames(self.allocator, job);
            job.fail_reason.store(@backingInt(FailReason.decode_failed), .release);
            job.state.store(.failed, .release);
            return;
        };
        job.peak_frames = @intCast(b.bucket);
        job.state.store(.running, .release);
        self.handoff.store(job, .release);
        _ = self.wake.fetchAdd(1, .release);
        std.Io.futexWake(self.io, u32, &self.wake.raw, 1);
    }

    /// 队列里还有活 / 正在解码
    pub fn busy(self: *const Manager) bool {
        return self.active != null or self.queue.items.len > 0;
    }

    /// 正在解码的文件路径（没在跑 → null）。
    /// UI 拿来在状态栏显示“当前是哪个文件”——用户反馈“卡在某个数字不动”时靠它定位到文件。
    /// 安全：job 由 UI 线程创建/销毁，`path` 内容不变；`active` 非空时它一定活着。
    pub fn activePath(self: *const Manager) ?[]const u8 {
        const a = self.active orelse return null;
        if (a.path.len == 0) return null;
        return a.path;
    }

    /// 某个目标（样式 / 鼓组采样层）的导入进度（含排队中的：按 0% 处理）
    pub fn progressForTarget(self: *const Manager, target: Target) ?f32 {
        if (self.active) |a| {
            if (a.hasTarget(target)) return a.progress();
        }
        for (self.queue.items) |q| {
            if (q.hasTarget(target)) return 0;
        }
        return null;
    }

    /// 取消某个样式的导入（**目标级**：摘掉目标；job 没目标了才丢）。
    /// 以前是直接给整个 job 置 `cancel`——同一样采样文件被多个目标引用时
    /// （`enqueue` 会合并），会把其他目标的导入**一起误杀** → 那些层永远卡在“导入中”。
    pub fn cancelStyle(self: *Manager, style: usize) void {
        self.cancelTarget(.{ .style = style });
    }

    /// 取消**一个目标**的导入：
    /// - 排队中的：从 job 的目标表里摘掉；**job 没目标了才整个丢掉**；
    /// - 进行中的：同样只摘目标，摘空了才喊停（正在解的内容还能喂给其他目标）。
    pub fn cancelTarget(self: *Manager, target: Target) void {
        self.cancelMatching(.{ .one = target });
    }

    /// 取消**整套鼓组**（乐器 uid）的所有采样层目标。
    /// 换套鼓预设 / 撤销 / 删乐器时用：否则旧层未完成的 job 会在新结构里
    /// **按 uid 找到同号的层**，把旧采样灌进去（实测 bug）。
    pub fn cancelInstrument(self: *Manager, instrument_uid: u32) void {
        self.cancelMatching(.{ .instrument = instrument_uid });
    }

    /// 取消选择器：单个目标 / 整个乐器
    pub const CancelSel = union(enum) { one: Target, instrument: u32 };

    fn cancelMatching(self: *Manager, sel: CancelSel) void {
        if (!self.started) return;
        var i: usize = 0;
        while (i < self.queue.items.len) {
            const job = self.queue.items[i];
            removeJobTargets(job, sel);
            if (job.targets.items.len == 0) {
                const dead = self.queue.orderedRemove(i);
                self.destroyJob(dead);
                continue;
            }
            i += 1;
        }
        if (self.active) |a| {
            removeJobTargets(a, sel);
            if (a.targets.items.len == 0) a.cancel.store(true, .release);
        }
    }

    /// 摘掉 job 里命中选择器的目标（找不到 → 无所谓）
    fn removeJobTargets(job: *Job, sel: Manager.CancelSel) void {
        var i: usize = 0;
        while (i < job.targets.items.len) {
            const t = job.targets.items[i];
            const hit = switch (sel) {
                .one => |want| t.eql(want),
                .instrument => |uid| switch (t) {
                    .kit_layer => |kl| kl.instrument_uid == uid,
                    .style => false,
                },
            };
            if (hit) {
                _ = job.targets.orderedRemove(i);
                continue;
            }
            i += 1;
        }
    }

    /// 删除音频样式后修索引：引用被删样式的目标取消，更大索引的目标前移
    /// （`.kit_layer` 目标按 uid，不受样式下标变动影响）
    pub fn remapAfterRemove(self: *Manager, removed: usize) void {
        if (!self.started) return;
        self.cancelStyle(removed);
        for (self.queue.items) |job| remapJobTargets(job, removed);
        if (self.active) |a| remapJobTargets(a, removed);
    }
    /// 单个 job 的样式类目标重定位（删样式用；两处共用，不碰 Manager 状态）
    fn remapJobTargets(job: *Job, removed: usize) void {
        var i: usize = 0;
        while (i < job.targets.items.len) {
            switch (job.targets.items[i]) {
                .style => |si| {
                    if (si == removed) {
                        _ = job.targets.orderedRemove(i);
                        continue;
                    }
                    if (si > removed) job.targets.items[i] = .{ .style = si - 1 };
                },
                .kit_layer => {},
            }
            i += 1;
        }
    }

    /// 全部取消（撤销/重做/换工程/退出前）
    pub fn cancelAll(self: *Manager) void {
        if (!self.started) return;
        for (self.queue.items) |job| self.destroyJob(job);
        self.queue.clearRetainingCapacity();
        if (self.active) |a| a.cancel.store(true, .release);
    }

    /// 阻塞等待 active 结束（换工程/退出前用；必须**在释放资产池之前**）。
    /// 只在 UI 线程的用户动作里调用，最多等一个解码块（毫秒级）。
    ///
    /// **超时绝不能当场 destroy**：worker 可能正卡在 `openDecoder`（网络盘）或
    /// `hashFile`（大文件整读）里，它还在写这块内存——实测会在之后的音频回调里
    /// 以“读到垃圾 SampleData*”的形式崩掉（堆被写坏）。超时 → 移进 `zombies`，
    /// 由 `reapZombies` 在状态终结后才释放。
    pub fn drain(self: *Manager) void {
        if (!self.started) return;
        const io = self.io;
        var spins: usize = 0;
        while (self.active) |a| {
            const st = a.state.load(.acquire);
            if (st != .queued and st != .running) {
                self.destroyJob(a);
                self.active = null;
                break;
            }
            std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            spins += 1;
            if (spins > 5000) { // 5 s 兜底：正常永远走不到
                self.zombies.append(self.allocator, a) catch {}; // 极端情况：宁漏一点内存也不 UAF
                self.active = null;
                break;
            }
        }
        for (self.queue.items) |job| self.destroyJob(job);
        self.queue.clearRetainingCapacity();
    }

    /// 回收已经跑完的僵尸 job（`pollImports` 每帧顺手调一次）
    pub fn reapZombies(self: *Manager) void {
        var i: usize = 0;
        while (i < self.zombies.items.len) {
            const job = self.zombies.items[i];
            const st = job.state.load(.acquire);
            if (st == .queued or st == .running) {
                i += 1;
                continue;
            }
            _ = self.zombies.swapRemove(i);
            self.destroyJob(job);
        }
    }

    /// 过继的缓冲（UI 线程拿到后写进资产池）
    pub const Buffers = struct {
        frames: audio.SampleFrames,
        plan: Plan,
        peaks: []Peak,
        peak_frames: u32,
        got_frames: u64,
    };

    /// 过继缓冲给资产池（UI 线程；之后 `destroyJob` 不再释放它们）
    pub fn takeBuffers(self: *Manager, job: *Job) Buffers {
        _ = self;
        const out: Buffers = .{
            .frames = framesOf(job),
            .plan = job.plan,
            .peaks = job.peaks,
            .peak_frames = job.peak_frames,
            .got_frames = job.got_frames,
        };
        job.frames_s16 = &.{};
        job.frames_f32 = &.{};
        job.peaks = &.{};
        return out;
    }

    /// job 的帧存储（两种布局二选一）
    inline fn framesOf(job: *const Job) audio.SampleFrames {
        return if (job.plan.store_s16) .{ .s16 = job.frames_s16 } else .{ .f32 = job.frames_f32 };
    }

    /// 释放 job 的帧缓冲（不碰 peaks/path）
    fn freeFrames(allocator: std.mem.Allocator, job: *Job) void {
        framesOf(job).freeFrames(allocator);
        job.frames_s16 = &.{};
        job.frames_f32 = &.{};
    }

    /// 销毁 job（未过继的缓冲在这里释放）
    pub fn destroyJob(self: *Manager, job: *Job) void {
        freeFrames(self.allocator, job);
        if (job.peaks.len > 0) self.allocator.free(job.peaks);
        if (job.path.len > 0) self.allocator.free(job.path);
        job.targets.deinit(self.allocator);
        self.allocator.destroy(job);
    }

    /// 退出：停 worker（join）并清空一切
    pub fn deinit(self: *Manager) void {
        if (!self.started) return;
        self.quit.store(true, .release);
        _ = self.wake.fetchAdd(1, .release);
        std.Io.futexWake(self.io, u32, &self.wake.raw, 1);
        if (self.worker) |t| t.join(); // join 后 worker 真的不在了 → 下面才能安全释放
        self.worker = null;
        if (self.active) |a| {
            self.destroyJob(a);
            self.active = null;
        }
        for (self.zombies.items) |job| self.destroyJob(job);
        self.zombies.deinit(self.allocator);
        self.zombies = .empty;
        for (self.queue.items) |job| self.destroyJob(job);
        self.queue.deinit(self.allocator);
        self.queue = .empty;
        self.started = false;
    }

    // ── 阶段 B：worker ──
    fn workerMain(self: *Manager) void {
        var seen: u32 = 0;
        while (true) {
            // 等活（futex：空闲时零 CPU 占用，不轮询）
            while (true) {
                if (self.quit.load(.acquire)) return;
                const seq = self.wake.load(.acquire);
                if (seq != seen) {
                    seen = seq;
                    break;
                }
                std.Io.futexWaitUncancelable(self.io, u32, &self.wake.raw, seq);
            }
            const job = self.handoff.swap(null, .acquire) orelse continue;
            runJob(job, self.io);
        }
    }

    fn runJob(job: *Job, io: std.Io) void {
        if (job.cancel.load(.acquire)) {
            job.state.store(.cancelled, .release);
            return;
        }
        const bucket: usize = @intCast(@max(1, job.peak_frames));
        switch (decodeInto(job.path, job.plan, job.total_frames, framesOf(job), job.peaks, bucket, &job.cancel, &job.done_frames)) {
            .ok => |n| {
                job.got_frames = @intCast(n);
                job.done_frames.store(@intCast(n), .release);
                // 取消优先：`hashFile` 要把整个文件再读一遍（大文件好几秒，且不支持中途中断），
                // 已经叫停就别再花这个 IO（也让 `drain` 的等待窗口短得多）
                if (job.cancel.load(.acquire)) {
                    job.state.store(.cancelled, .release);
                    return;
                }
                // 指纹：流式读原始字节（不碰解码器输出，扫描候选时可等价重算）
                const fh = hashFile(io, job.path);
                job.fp = fh.fp;
                job.file_bytes = fh.bytes;
                job.state.store(.done, .release);
            },
            .cancelled => job.state.store(.cancelled, .release),
            .open_failed => {
                job.fail_reason.store(@backingInt(FailReason.open_failed), .release);
                job.state.store(.failed, .release);
            },
            .decode_failed => {
                job.fail_reason.store(@backingInt(FailReason.decode_failed), .release);
                job.state.store(.failed, .release);
            },
        }
    }
};

/// 宽字符路径缓冲：**Windows = UTF-16（u16）**。
/// POSIX 不走 `*_w` 宽字符入口（miniaudio 内部用 `wcsrtombs`，未设 locale 时中文失败）；
/// 解码器与 Vorbis 时长在 POSIX 统一走 UTF-8 窄路径（见 `toNarrowZ` / `initDecoderFile`）。
const WideChar = if (builtin.os.tag == .windows) u16 else u32;
const wide_cap: usize = 1024;

/// Vorbis 总帧数（stb_vorbis 读**末页**，瞬时、不解码；失败/非 ogg → ≤ 0）。
/// 实现在 `libs/stb/stb_vorbis_impl.c`——因为 miniaudio 的
/// `ma_decoder_get_length_in_pcm_frames` 对 Vorbis **恒返回 0**。
extern fn sawdust_ogg_frames_u16(path: [*c]const u16) c_longlong;
extern fn sawdust_ogg_frames_u8(path: [*c]const u8) c_longlong;
inline fn oggFrames(path: []const u8) c_longlong {
    if (builtin.os.tag == .windows) {
        var wbuf: [wide_cap]WideChar = undefined;
        const w = toWide(path, &wbuf) orelse return -1;
        return sawdust_ogg_frames_u16(widePtr(w));
    }
    var nbuf: [narrow_cap]u8 = undefined;
    const z = toNarrowZ(path, &nbuf) orelse return -1;
    return sawdust_ogg_frames_u8(z);
}

/// UTF-8 → 窄字符（含 NUL）；POSIX miniaudio 的 `ma_decoder_init_file` 直接收 UTF-8，
/// 不能用 `*_w` 宽字符入口（未 `setlocale` 时 C locale 的 `wcsrtombs` 遇中文直接失败）。
const narrow_cap: usize = 4096;
fn toNarrowZ(path: []const u8, buf: []u8) ?[*:0]const u8 {
    if (path.len == 0 or path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf[0..path.len :0].ptr;
}

/// UTF-8 → 宽字符（含 NUL）；失败 null。
fn toWide(path: []const u8, wbuf: []WideChar) ?[]WideChar {
    if (builtin.os.tag == .windows) {
        const wn = std.unicode.utf8ToUtf16Le(wbuf, path) catch return null;
        if (wn + 1 > wbuf.len) return null;
        wbuf[wn] = 0;
        return wbuf[0 .. wn + 1];
    }
    // Unix：wchar_t = UTF-32（标准库只有 utf16 转换，这里手动跑一遍）
    var view = std.unicode.Utf8View.init(path) catch return null;
    var it = view.iterator();
    var n: usize = 0;
    while (it.nextCodepoint()) |cp| {
        if (n + 1 >= wbuf.len) return null;
        wbuf[n] = cp;
        n += 1;
    }
    wbuf[n] = 0;
    return wbuf[0 .. n + 1];
}

/// 宽缓冲 → miniaudio 的 `const wchar_t*` 参数
inline fn widePtr(w: []WideChar) [*c]const if (builtin.os.tag == .windows) u16 else c_int {
    return @ptrCast(w.ptr);
}

/// 打开解码器文件（平台无关入口）：
/// - Windows：UTF-8 → UTF-16，走 `ma_decoder_init_file_w`（`_wfopen`，原生支持中文路径）；
/// - POSIX（macOS/Linux）：直接把 UTF-8 字节路径传给 `ma_decoder_init_file`。
///   **不能在 POSIX 上走 `_w`**：miniaudio 在那里用 `wcsrtombs` 把 wchar_t 转回多字节，
///   而 `wcsrtombs` 受进程 locale 影响 —— 默认 C locale 下中文路径返回 EILSEQ 导致打不开
///   （macOS 上录音/导入含中文名的音频会失败）。POSIX 的 `fopen` 本就接收 UTF-8 字节。
fn initDecoderFile(path: []const u8, cfg: *const ma.ma_decoder_config, dec: *ma.ma_decoder) ma.ma_result {
    if (builtin.os.tag == .windows) {
        var wbuf: [wide_cap]WideChar = undefined;
        const w = toWide(path, &wbuf) orelse return ma.MA_ERROR;
        return ma.ma_decoder_init_file_w(widePtr(w), cfg, dec);
    }
    var cbuf: [wide_cap * 4 + 1]u8 = undefined;
    if (path.len + 1 > cbuf.len) return ma.MA_ERROR;
    @memcpy(cbuf[0..path.len], path);
    cbuf[path.len] = 0;
    return ma.ma_decoder_init_file(@ptrCast(&cbuf), cfg, dec);
}

/// 按存储计划打开解码器
fn openDecoder(path: []const u8, plan: Plan, dec: *ma.ma_decoder) bool {
    const cfg = ma.ma_decoder_config_init(plan.maFormat(), plan.maChannels(), 0);
    return initDecoderFile(path, &cfg, dec) == ma.MA_SUCCESS;
}

/// 同步解码结果（**只给无 io 兜底 + 测试夹具**；UI 路径走异步 worker 的 `Job`）
pub const Decoded = struct {
    frames: audio.SampleFrames,
    plan: Plan,
    peaks: []Peak,
    peak_frames: u32,
    frame_count: usize,
    native_sr: u32,
    /// 文件内容指纹（xxh3-64 of 原始文件字节；0 = 读不了）
    fp: u64 = 0,
    /// 文件字节数
    file_bytes: u64 = 0,

    pub fn deinit(self: Decoded, allocator: std.mem.Allocator) void {
        self.frames.freeFrames(allocator);
        if (self.peaks.len > 0) allocator.free(self.peaks);
    }
};

/// 文件内容指纹（媒体重定位的身份）：流式读**原始字节**算 xxh3-64。
///
/// 为什么是“原始字节”而不是“解码后的 PCM”：
/// - 扫描候选目录时**不需要解码**（重算一遍解码比读文件慢一个数量级）；
/// - 不随解码器版本漂移（升 miniaudio 不会让老工程的指纹全部失效）。
/// 代价：改标签/重新编码会让指纹不匹配 → 那条路径靠“同名建议 + 用户确认”兼底。
pub const FileHash = struct { fp: u64 = 0, bytes: u64 = 0 };

pub fn hashFile(io: std.Io, path: []const u8) FileHash {
    if (path.len == 0) return .{};
    var f = openAny(io, path) catch return .{};
    defer f.close(io);
    var h = std.hash.XxHash3.init(0);
    var buf: [64 * 1024]u8 = undefined;
    var off: u64 = 0;
    while (true) {
        const n = f.readPositionalAll(io, &buf, off) catch return .{};
        if (n == 0) break;
        h.update(buf[0..n]);
        off += n;
    }
    return .{ .fp = h.final(), .bytes = off };
}

/// 文件是否存在（重定位解析用；不看格式）
pub fn fileExists(io: std.Io, path: []const u8) bool {
    if (path.len == 0) return false;
    var f = openAny(io, path) catch return false;
    f.close(io);
    return true;
}

/// 文件字节数（扫描时先按它筛候选；不存在/打不开 → null）
pub fn fileSize(io: std.Io, path: []const u8) ?u64 {
    if (path.len == 0) return null;
    var f = openAny(io, path) catch return null;
    defer f.close(io);
    const st = f.stat(io) catch return null;
    return st.size;
}

fn openAny(io: std.Io, path: []const u8) !std.Io.File {
    return if (std.fs.path.isAbsolute(path))
        std.Io.Dir.openFileAbsolute(io, path, .{})
    else
        std.Io.Dir.cwd().openFile(io, path, .{});
}

/// 扩展名是不是我们支持的音频格式（扫描目录用；与 `filedialog.audio_filter` 同口径）
pub fn isSupportedAudioPath(p: []const u8) bool {
    const ext = std.fs.path.extension(p);
    inline for (.{ ".wav", ".flac", ".mp3", ".ogg" }) |e| {
        if (ext.len == e.len) {
            var same = true;
            for (ext, e) |x, y| if (std.ascii.toLower(x) != y) {
                same = false;
                break;
            };
            if (same) return true;
        }
    }
    return false;
}

/// 解码结果（worker 用它区分失败类型 → 写入 `fail_reason`）
const DecodeOutcome = union(enum) {
    /// 实际解码帧数
    ok: usize,
    cancelled,
    open_failed,
    decode_failed,
};

/// **唯一的解码循环**（worker 与同步路径共用）。
/// `cancel` / `done` 传 null = 同步路径（不响应取消、不写进度）。
/// 尾部未解码到的峰值桶会置零（文件实际长度 < 头里声明的长度时）。
fn decodeInto(
    path: []const u8,
    plan: Plan,
    total_frames: u64,
    frames: audio.SampleFrames,
    peaks: []Peak,
    bucket: usize,
    cancel: ?*const std.atomic.Value(bool),
    done: ?*std.atomic.Value(u64),
) DecodeOutcome {
    var dec: ma.ma_decoder = undefined;
    if (!openDecoder(path, plan, &dec)) return .open_failed;
    defer _ = ma.ma_decoder_uninit(&dec);

    const nframes: usize = @intCast(@max(1, total_frames));
    const nch: usize = plan.maChannels();
    const bk: usize = @max(1, bucket);
    const stride: usize = if (bk > 32) @max(1, bk / 16) else 1;
    var got_total: usize = 0;
    while (got_total < nframes) {
        if (cancel) |c| {
            if (c.load(.acquire)) return .cancelled;
        }
        const want: usize = @min(nframes - got_total, chunk_frames);
        var got: ma.ma_uint64 = 0;
        const dst: ?*anyopaque = switch (frames) {
            .s16 => |v| @ptrCast(@constCast(v.ptr) + got_total * nch),
            .f32 => |v| @ptrCast(@constCast(v.ptr) + got_total * nch),
        };
        const rc = ma.ma_decoder_read_pcm_frames(&dec, dst, @intCast(want), &got);
        // **`MA_AT_END` 不是错误**：头里声明的长度可能只是**估计值**（VBR 的 Xing/Info 帧数、
        // CBR 按文件大小/码率反推的长度都会被“改过的/拼接过的”文件欺骗）。
        // 实际比声明短是合法情况：读到多少算多少，尾部峰值桶补 0。
        // 以前一律当 `decode_failed` → 用户看到“解码失败或内存不足”
        //（实测：Michael Jackson《Give In to Me》这类 VBR 文件必挂）。
        if (rc != ma.MA_SUCCESS and rc != ma.MA_AT_END) return .decode_failed;
        if (got == 0) break;
        const s0 = got_total;
        const s1 = got_total + @as(usize, @intCast(got));
        Manager.updatePeaks(frames, plan.channels, s0, s1, peaks, bk, stride);
        got_total = s1;
        if (done) |d| d.store(@intCast(got_total), .release);
    }
    var pz = got_total / bk;
    while (pz < peaks.len) : (pz += 1) peaks[pz] = .{ .min = 0, .max = 0 };
    return .{ .ok = got_total };
}

/// 同步整文件解码（与异步路径**共用**存储计划/解码循环/宽路径）。
/// 失败/超预算 → null。
/// 注：`decodeAllWithHash` 是带指纹的包装（同步兜底/测试用）
pub fn decodeAll(allocator: std.mem.Allocator, path: []const u8, eng_sr: u32) ?Decoded {
    return decodeAllImpl(allocator, path, eng_sr);
}

fn decodeAllImpl(allocator: std.mem.Allocator, path: []const u8, eng_sr: u32) ?Decoded {
    const hdr = Manager.probeFile(path, eng_sr) orelse return null;
    const plan = hdr.plan;
    const nframes: usize = @intCast(@max(1, hdr.total_frames));
    const b = Manager.bucketFor(hdr.total_frames);

    var out: Decoded = .{
        .frames = .{ .s16 = &.{} },
        .plan = plan,
        .peaks = &.{},
        .peak_frames = @intCast(b.bucket),
        .frame_count = 0,
        .native_sr = hdr.native_sr,
    };
    const n_samples = nframes * plan.maChannels();
    if (plan.store_s16) {
        out.frames = .{ .s16 = allocator.alloc(i16, n_samples) catch return null };
    } else {
        out.frames = .{ .f32 = allocator.alloc(f32, n_samples) catch return null };
    }
    out.peaks = allocator.alloc(Peak, b.npeaks) catch {
        out.deinit(allocator);
        return null;
    };

    switch (decodeInto(path, plan, hdr.total_frames, out.frames, out.peaks, b.bucket, null, null)) {
        .ok => |n| {
            if (n == 0) {
                out.deinit(allocator);
                return null;
            }
            out.frame_count = n;
        },
        else => {
            out.deinit(allocator);
            return null;
        },
    }
    return out;
}

/// 同上，但顺手算文件指纹（同步入口用：无 io 兜底 + 测试）
pub fn decodeAllWithHash(allocator: std.mem.Allocator, path: []const u8, eng_sr: u32, io: ?std.Io) ?Decoded {
    var out = decodeAll(allocator, path, eng_sr) orelse return null;
    if (io) |i| {
        const fh = hashFile(i, path);
        out.fp = fh.fp;
        out.file_bytes = fh.bytes;
    }
    return out;
}

test "audio_import: 头声明长度 > 实际长度时仍能导入（回归：VBR 的 Xing 帧数只是估计值）" {
    // 实测事故：用户导入 Michael Jackson《Give In to Me》→ toast「解码失败或内存不足」。
    // 根因不是解码失败：VBR 文件头（Xing/Info）里声明的帧数只是**估计值**，实际数据比它短，
    // `ma_decoder_read_pcm_frames` 读到末尾返回 **`MA_AT_END`**（以前一律当成 `decode_failed`）。
    // 修法：`MA_AT_END` 视为正常结束（读到多少算多少，尾部峰值桶补 0）。
    //
    // ⚠ 夹具在 `src/testdata/tiny_vbr.mp3`——**别删**（删了就只剩片测试报错）：
    //   Vorbis/MP3 都要编码器才能生成，测试里造不出来；说明见 `src/testdata/README.md`。
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();

    // 夹具：1 秒 440 Hz 单声道 44.1k VBR（`ffmpeg -f lavfi -i sine -ar 44100 -ac 1 -c:a libmp3lame -q:a 0`）
    const base = @embedFile("testdata/tiny_vbr.mp3").*;
    // 把 Xing 里的 frames 字段改大（模拟“声明比实际长”）：tag + flags(bit0=frames) + 4 字节
    var patched = base;
    const tag_at = std.mem.indexOf(u8, &patched, "Xing") orelse {
        testdataHint("tiny_vbr.mp3 里没有 Xing 头", &.{
            "夹具被换过了：用 `-q:a 0`（VBR）重生，**不要**用固定码率（不写 Xing）",
            "重生命令见 src/testdata/README.md",
        });
        return error.NoXing;
    };
    const flags = std.mem.readInt(u32, patched[tag_at + 4 ..][0..4], .big);
    try std.testing.expect((flags & 1) != 0); // 有 frames 字段
    const frames_at = tag_at + 8;
    const frames = std.mem.readInt(u32, patched[frames_at..][0..4], .big);
    std.mem.writeInt(u32, patched[frames_at..][0..4], frames + 1000, .big); // +1000 帧 ≈ +26 秒

    const p_base = "tmp/import_test_vbr.mp3";
    const p_over = "tmp/import_test_vbr_over.mp3";
    try cwd.writeFile(io, .{ .sub_path = p_base, .data = &base });
    defer cwd.deleteFile(io, p_base) catch {};
    try cwd.writeFile(io, .{ .sub_path = p_over, .data = &patched });
    defer cwd.deleteFile(io, p_over) catch {};

    const h_base = Manager.probeFile(p_base, 44100) orelse return error.ProbeFailed;
    const h_over = Manager.probeFile(p_over, 44100) orelse return error.ProbeFailed;
    // 声明变长了（probeFile 直接信头里的数）
    try std.testing.expect(h_over.total_frames > h_base.total_frames + 1000000);

    // 两个都能解出**同样**的帧数（真实数据一样）——旧代码里被改过的这个会直接 `null`
    var d_base = decodeAll(alloc, p_base, 44100) orelse return error.DecodeFailedBase;
    defer d_base.deinit(alloc);
    var d_over = decodeAll(alloc, p_over, 44100) orelse {
        testdataHint("声明比实际长的 VBR 解不出来（本测试守的就是这条）", &.{
            "`decodeInto` 是否把 `MA_AT_END` 当成 decode_failed？它应视为“正常读完末尾”",
            "升过 miniaudio？确认 `ma_decoder_read_pcm_frames` 的末尾语义没变",
        });
        return error.DecodeFailedOverDeclared;
    };
    defer d_over.deinit(alloc);
    // 两个都能解出来（旧代码里被改过的这个会直接 `null`）；帧数不等是**正常的**：
    // 正常文件在“声明的长度”处就停（实测 Xing 帧数比实际少 ~875 帧 = 20 ms），
    // 而被改过的那个能一直读到真实末尾 → **只会多不会少**。
    try std.testing.expect(d_base.frame_count > 40000); // 1 秒 @44.1k
    try std.testing.expect(d_over.frame_count >= d_base.frame_count);
    try std.testing.expect(d_over.frame_count < 46000); // 不能因为“声明长”就凭空补出更多数据
}

test "audio_import: Ogg Vorbis 能探测到时长（回归：miniaudio 对 Vorbis 恒返回 0）" {
    // 背景：`ma_decoder_get_length_in_pcm_frames` 对 **Vorbis 恒返回 0**（stb_vorbis push 模式
    // 拿不到总长），而 `probeFile` 以前把 `total == 0` 当“打不开” → **ogg 永远导入失败**，
    // 而 UI/文档（`filedialog.audio_filter`）却写着支持。现在 total == 0 时转调
    // `stb_vorbis_stream_length_in_samples`（读末页，瞬时）。
    //
    // ⚠ 夹具在 `src/testdata/tiny_vorbis.ogg`——**别删**（删了就只剩片测试报错）：
    //   Vorbis 要编码器才能生成，测试里造不出来；说明见 `src/testdata/README.md`。
    // 这条测试同时守住**构建配置**：`MA_HAS_VORBIS` 只在
    //   `#ifdef STB_VORBIS_INCLUDE_STB_VORBIS_H` 里生效 → C 源列表一改就静默丢功能。
    // 生成：ffmpeg -f lavfi -i "sine=frequency=440:duration=1" -ar 8000 -ac 1 -c:a libvorbis -q:a 0
    // 放 `src/testdata/` 而不是仓库根 `tests/`：`@embedFile` 不能跨出模块根目录（`src/`）。
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const path = "tmp/import_test_tiny.ogg";
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = @embedFile("testdata/tiny_vorbis.ogg") });
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const hdr = Manager.probeFile(path, 48000) orelse {
        testdataHint("ogg 夹具探测失败（本测试守的是“构建配置里 Vorbis 后端还在”）", &.{
            "`build.zig` 里还有 `libs/stb/stb_vorbis_impl.c` 这个 C 源吗？",
            "`libs/miniaudio/miniaudio_impl.c` 是否还 #define STB_VORBIS_INCLUDE_STB_VORBIS_H？",
            "`probeFile` 的 `total == 0` 分支是否还在调 `oggFrames()`？",
        });
        return error.ProbeFailed;
    };
    try std.testing.expectEqual(@as(u32, 8000), hdr.native_sr);
    try std.testing.expectEqual(@as(u8, 1), hdr.plan.channels);
    // 1 秒 @8k → 8000 帧（容器帧数与引擎帧数各自换算）
    try std.testing.expect(@as(i64, @intCast(hdr.total_frames)) > 7900);
    try std.testing.expect(@as(i64, @intCast(hdr.total_frames)) < 8100);
    try std.testing.expectEqual(@as(u64, 48000), hdr.eng_frames);

    // 能真解码出样本（不是只有头）
    var dec = decodeAll(alloc, path, 48000) orelse {
        testdataHint("ogg 夹具能探测但解不出来", &.{
            "`decodeInto` 是否把 `MA_AT_END` 当成 decode_failed？（应视为正常读完末尾）",
            "`stb_vorbis` 的 TU 是否还在 `libs/stb/stb_vorbis_impl.c` 里被链接？",
        });
        return error.DecodeFailed;
    };
    defer dec.deinit(alloc);
    try std.testing.expect(dec.frame_count > 7900);
    try std.testing.expect(dec.peaks.len > 0);
}

test "audio_import: 中文路径 WAV 能探测并解码（回归：POSIX 上 ma_decoder_init_file_w 的 wcsrtombs 依赖 locale）" {
    // 事故：V37 录音落盘文件名为中文（未命名工程_…_通道#N.wav），macOS 上 loadAudioAsset
    // 读回失败 → 4 个录音测试挂在 `st.asset >= 0`。
    // 根因：miniaudio 在 POSIX 上用 `wcsrtombs` 把 wchar_t 路径转多字节，而 `wcsrtombs`
    // 受进程 locale 影响——默认 C locale 下中文返回 EILSEQ，导致 `_w` 系列打不开文件。
    // 修法：POSIX 直接把 UTF-8 字节路径传给 `ma_decoder_init_file`（`fopen` 收 UTF-8）；
    // Windows 仍走 `_wfopen`（`ma_decoder_init_file_w`）。
    // 这守的是“中文/非 ASCII 路径在任意 locale 下都能打开”这条不变量。
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    std.Io.Dir.cwd().createDirPath(io, "tmp") catch {};
    const path = "tmp/中文路径_未命名工程_通道#1.wav";
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    // 最小合法 PCM WAV：48 kHz 单声道 16-bit，0.1 秒（4800 帧）
    const frames: u32 = 4800;
    const data_bytes: u32 = frames * 2;
    var wav: std.ArrayListUnmanaged(u8) = .empty;
    defer wav.deinit(alloc);
    try wav.appendSlice(alloc, "RIFF");
    try wav.appendSlice(alloc, std.mem.asBytes(&(@as(u32, 36) + data_bytes)));
    try wav.appendSlice(alloc, "WAVEfmt ");
    try wav.appendSlice(alloc, std.mem.asBytes(&@as(u32, 16)));
    try wav.appendSlice(alloc, std.mem.asBytes(&@as(u16, 1))); // PCM
    try wav.appendSlice(alloc, std.mem.asBytes(&@as(u16, 1))); // 单声道
    try wav.appendSlice(alloc, std.mem.asBytes(&@as(u32, 48000)));
    try wav.appendSlice(alloc, std.mem.asBytes(&@as(u32, 48000 * 2)));
    try wav.appendSlice(alloc, std.mem.asBytes(&@as(u16, 2)));
    try wav.appendSlice(alloc, std.mem.asBytes(&@as(u16, 16)));
    try wav.appendSlice(alloc, "data");
    try wav.appendSlice(alloc, std.mem.asBytes(&data_bytes));
    var i: u32 = 0;
    while (i < frames) : (i += 1) {
        const s: i16 = @intFromFloat(@sin(@as(f64, @floatFromInt(i)) * 0.05) * 8000.0);
        try wav.appendSlice(alloc, std.mem.asBytes(&s));
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = wav.items });

    const hdr = Manager.probeFile(path, 48000) orelse {
        testdataHint("中文路径 WAV 探测失败（本测试守的是“POSIX 不依赖 locale 打开文件”）", &.{
            "POSIX 打开解码器是否仍走 `_w`（`wcsrtombs` 受 locale 影响）？应走 `ma_decoder_init_file`",
            "Windows：`_wfopen`（`ma_decoder_init_file_w`）路径是否被误改？",
        });
        return error.ProbeFailed;
    };
    try std.testing.expectEqual(@as(u32, 48000), hdr.native_sr);
    try std.testing.expectEqual(@as(u8, 1), hdr.plan.channels);
    try std.testing.expectEqual(@as(u64, frames), hdr.total_frames);

    var dec = decodeAll(alloc, path, 48000) orelse return error.DecodeFailed;
    defer dec.deinit(alloc);
    try std.testing.expectEqual(@as(usize, frames), dec.frame_count);
    try std.testing.expect(dec.peaks.len > 0);
}

/// 夹具相关断言失败时的**诊断提示**（错误本身只有名字，不写会“看不懂为什么红”）。
/// 仅测试用；`title` 说明守的是什么，`lines` 是排查步骤。
fn testdataHint(title: []const u8, lines: []const []const u8) void {
    std.debug.print("\n[夹具诊断] {s}\n  夹具目录：src/testdata/（说明与重生命令见该目录 README.md，勿删）\n", .{title});
    for (lines) |l| std.debug.print("  - {s}\n", .{l});
}

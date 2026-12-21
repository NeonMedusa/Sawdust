//! 录音落盘（Step 4/5）：把 `audio.CaptureRing` 里的干声写成 **24-bit PCM WAV**。
//!
//! 线程模型（一条铁律：**音频回调里绝不做 I/O**）：
//!  音频线程 ──► CaptureRing.write（只碰环 + 原子量）
//!  本模块写入线程 ──► CaptureRing.read → **每个 take 抽自己的端口** → wav.Writer（磁盘）
//!  UI 线程 ──► start / stop（stop 会 join，保证“停止后帧数/文件尺寸是终值”）
//!
//! **一个写入线程管所有 take**（不是每个 take 一个线程）：环是单消费者，
//! 由同一个线程读一次、分发给 N 个文件，天然不会抢数据。
//!
//! 失败语义：任一文件写失败 → 记 `err` 并停（其余 take 继续 `finish`，不留半截头）。

const std = @import("std");
const audio = @import("audio.zig");
const wav = @import("wav.zig");

/// 错因（0 = 正常）
pub const Err = enum(u8) {
    ok = 0,
    write = 1,
    finish = 2,
};

/// 一次写入线程处理的块（帧）。越大越省事，但线程栈上要放 `block_frames * 8` 个 f32。
const block_frames = 2048;

/// 一个 take 的落盘目标（**写入线程独占**）
const Take = struct {
    wav: wav.Writer,
    /// 从环里抽的起始端口
    lo: u8,
    /// 抽几个通道（1 = 单声道 → 复制到 L/R；2 = 立体声对）
    span: u8,
};

/// 调用方给的目标描述（路径 + 端口）
pub const TakeSpec = struct {
    path: []const u8,
    lo: u8 = 0,
    span: u8 = 2,
};

pub const Recorder = struct {
    allocator: std.mem.Allocator = undefined,
    io: std.Io = undefined,
    /// 指向引擎的采集环（地址稳定；录音期间不会搬家）
    ring: ?*audio.CaptureRing = null,
    /// 写入线程独占
    takes: std.ArrayListUnmanaged(Take) = .empty,
    thread: ?std.Thread = null,
    /// 已写出的帧数（原子：UI 每帧读来画增长片段；所有 take 相同）
    frames: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    quit: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    err: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    /// 是否在录
    pub fn active(self: *const Recorder) bool {
        return self.thread != null;
    }

    /// 开始录音：建**所有** take 的文件 + 起写入线程。失败 → 无副作用（调用方 Toast）。
    pub fn start(
        self: *Recorder,
        allocator: std.mem.Allocator,
        io: std.Io,
        ring: *audio.CaptureRing,
        specs: []const TakeSpec,
        sample_rate: u32,
    ) !void {
        std.debug.assert(self.thread == null);
        if (specs.len == 0) return error.NoTakes;
        self.allocator = allocator;
        self.io = io;
        self.ring = ring;
        self.frames.store(0, .monotonic);
        self.err.store(@backingInt(Err.ok), .monotonic);
        self.quit.store(false, .release);
        // 环里可能有“待录/监听期间的旧数据” → 从这一刻起算新的录音
        ring.reset();
        self.takes.clearRetainingCapacity();
        errdefer {
            for (self.takes.items) |*t| t.wav.abandon();
            self.takes.clearRetainingCapacity();
            self.ring = null;
        }
        for (specs) |s| {
            const w = try wav.Writer.create(io, s.path, sample_rate, 2);
            var ww = w;
            self.takes.append(allocator, .{ .wav = ww, .lo = s.lo, .span = @max(1, s.span) }) catch {
                ww.abandon();
                return error.OutOfMemory;
            };
        }
        self.thread = std.Thread.spawn(.{}, threadMain, .{self}) catch {
            for (self.takes.items) |*t| t.wav.abandon();
            self.takes.clearRetainingCapacity();
            self.ring = null;
            return error.ThreadUnavailable;
        };
    }

    /// 停止并 **join**（返回时所有文件已 `finish`，`frames` 是终值）。
    pub fn stop(self: *Recorder) void {
        if (self.thread == null) return;
        self.quit.store(true, .release);
        self.thread.?.join();
        self.thread = null;
        self.ring = null;
        self.takes.clearRetainingCapacity();
    }

    pub fn framesWritten(self: *const Recorder) u64 {
        return self.frames.load(.monotonic);
    }

    pub fn failed(self: *const Recorder) bool {
        return self.err.load(.monotonic) != @backingInt(Err.ok);
    }

    fn threadMain(self: *Recorder) void {
        const ring = self.ring.?;
        const src_ch: usize = @max(1, @as(usize, ring.channels));
        var src: [block_frames * 8]f32 = undefined; // 环读出的**设备多通道**交织数据
        var dst: [block_frames * 2]f32 = undefined; // 每个 take 拼出来的立体声
        loop: while (true) {
            const frames = ring.read(src[0 .. src_ch * block_frames]);
            if (frames > 0) {
                for (self.takes.items) |*t| {
                    mixTake(t, src[0 .. frames * src_ch], frames, src_ch, &dst);
                    t.wav.writeFrames(dst[0 .. frames * 2]) catch {
                        self.err.store(@backingInt(Err.write), .monotonic);
                        break :loop;
                    };
                }
                _ = self.frames.fetchAdd(frames, .monotonic);
                continue;
            }
            if (self.quit.load(.acquire)) break; // 已排空 + 要求停止 → 收工
            // 环空：睡 2ms 再看。8 秒的环，2ms 延迟无风险；比 futex 简单得多。
            std.Io.sleep(self.io, .fromMilliseconds(2), .awake) catch {};
        }
        for (self.takes.items) |*t| {
            t.wav.finish() catch {
                self.err.store(@backingInt(Err.finish), .monotonic);
            };
        }
    }
};

/// 从设备多通道数据里抽出这个 take 的端口 → 立体声（单声道复制到 L/R）
fn mixTake(t: *const Take, src: []const f32, frames: usize, src_ch: usize, dst: []f32) void {
    const lo: usize = @min(t.lo, src_ch - 1);
    const hi: usize = if (t.span >= 2) @min(lo + 1, src_ch - 1) else lo;
    for (0..frames) |i| {
        const base = i * src_ch;
        dst[i * 2] = src[base + lo];
        dst[i * 2 + 1] = src[base + hi];
    }
}

test "record: 端口抽取——单声道复制到 L/R、立体声对按顺序" {
    const alloc = std.testing.allocator;
    _ = alloc;
    // 4 声道设备的一帧： [0.1, 0.2, 0.3, 0.4]
    const src = [_]f32{ 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8 };
    var dst: [4]f32 = undefined;

    // 单声道取端口 1（下标 1 → 0.2 / 0.6）
    const mono = Take{ .wav = undefined, .lo = 1, .span = 1 };
    mixTake(&mono, &src, 2, 4, &dst);
    try std.testing.expectEqual(@as(f32, 0.2), dst[0]);
    try std.testing.expectEqual(@as(f32, 0.2), dst[1]); // 复制到 R
    try std.testing.expectEqual(@as(f32, 0.6), dst[2]);

    // 立体声取端口 2..3（下标 2/3 → 0.3/0.4）
    const st = Take{ .wav = undefined, .lo = 2, .span = 2 };
    mixTake(&st, &src, 2, 4, &dst);
    try std.testing.expectEqual(@as(f32, 0.3), dst[0]);
    try std.testing.expectEqual(@as(f32, 0.4), dst[1]);
    try std.testing.expectEqual(@as(f32, 0.7), dst[2]);

    // 越界端口：钳到最后一个通道（防御性，不崩）
    const oob = Take{ .wav = undefined, .lo = 9, .span = 2 };
    mixTake(&oob, &src, 1, 4, &dst);
    try std.testing.expectEqual(@as(f32, 0.4), dst[0]);
}

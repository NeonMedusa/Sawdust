//! 跨线程监听缓冲（SPSC）：capture-only 回调写，播放 render 回调读。
//!
//! 用途：WASAPI 独占/多设备/异步采集流与 playback 回调不在同一线程/时钟，
//! 监听（湿声）必须跨线程传音频。录音干声走各 CaptureStream 的 CaptureRing，
//! 不经过本缓冲；这里只服务监听路径。
//!
//! 水位策略：
//! - 启动：未 primed 时先攒 `target_frames` 再开始读（预填，防前几块 underrun）；
//! - 读：`available > high_frames` 时消费侧丢最旧帧（把延迟锁在 high_frames 内）；
//! - 读不足：返回实到帧数并 `primed = false`，下次重新预填（调用方只混实到部分）；
//! - `discard()`：消费侧丢弃全部（监听关掉/无监听路由时清旧数据）。
//! 容量固定按 `max_channels` 分配；`configure()` 只改逻辑声道/水位（缓冲地址不变）。

const std = @import("std");

pub const MonitorFifo = struct {
    buf: []f32 = &.{},
    cap_frames: usize = 0,
    max_channels: u8 = 8,
    channels: u8 = 2,
    target_frames: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    high_frames: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// 水位配置代数：`configure` / `setWatermarks` 修改水位时递增，消费侧在下一次 read 重新预填/裁旧
    config_gen: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    head: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    tail: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// 仅消费者（render 回调线程）读写
    seen_gen: u32 = 0,
    primed: bool = false,
    underrun_frames: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    dropped_frames: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn init(allocator: std.mem.Allocator, cap_frames: usize, max_channels: u8) !MonitorFifo {
        const cap: usize = @max(cap_frames, 1);
        const max_ch: u8 = @max(1, @min(max_channels, 8));
        const buf = try allocator.alloc(f32, cap * @as(usize, max_ch));
        @memset(buf, 0);
        return .{
            .buf = buf,
            .cap_frames = cap,
            .max_channels = max_ch,
            .channels = @min(@as(u8, 2), max_ch),
        };
    }

    pub fn deinit(self: *MonitorFifo, allocator: std.mem.Allocator) void {
        if (self.buf.len > 0) allocator.free(self.buf);
        self.buf = &.{};
        self.cap_frames = 0;
    }

    /// 配置逻辑声道与水位（容量不足时钳到 `cap_frames`；不重新分配）。
    pub fn configure(self: *MonitorFifo, channels: u8, target_frames: usize, high_frames: usize) void {
        self.channels = @max(1, @min(channels, self.max_channels));
        self.setWatermarks(target_frames, high_frames);
        // 初始 configure（开流前/测试）视为当前消费者的基线配置：首次 read 不做热调裁旧。
        self.seen_gen = self.config_gen.load(.acquire);
    }

    /// 运行中热调水位（只改 target/high，不碰声道/缓冲地址；消费侧下一次 read 自动生效）。
    pub fn setWatermarks(self: *MonitorFifo, target_frames: usize, high_frames: usize) void {
        const cap: usize = @max(self.cap_frames, 1);
        const t: u32 = @intCast(@min(@max(target_frames, 1), cap));
        const h: u32 = @intCast(@min(@max(high_frames, t), cap));
        self.target_frames.store(t, .release);
        self.high_frames.store(h, .release);
        _ = self.config_gen.fetchAdd(1, .release);
    }

    /// 仅在生产/消费都停止时调用：指针与水位状态归零。
    pub fn reset(self: *MonitorFifo) void {
        self.head.store(0, .monotonic);
        self.tail.store(0, .monotonic);
        self.primed = false;
        self.seen_gen = self.config_gen.load(.acquire);
        self.underrun_frames.store(0, .monotonic);
        self.dropped_frames.store(0, .monotonic);
    }

    /// 消费侧（render 回调）丢弃当前可读全部帧。
    pub fn discard(self: *MonitorFifo) void {
        if (self.cap_frames == 0) return;
        const head = self.head.load(.acquire);
        self.tail.store(head, .release);
        self.primed = false;
    }

    /// 生产侧（capture 回调）：写入交织 `frames × channels`。写不下丢最新并计数。
    pub fn write(self: *MonitorFifo, src: []const f32, frames: usize) void {
        if (self.cap_frames == 0 or frames == 0) return;
        const ch: usize = self.channels;
        const want: usize = @min(frames, src.len / ch);
        if (want == 0) return;
        const head = self.head.load(.monotonic);
        const tail = self.tail.load(.acquire);
        const used: usize = @intCast(@min(head -% tail, @as(u64, self.cap_frames)));
        const space = self.cap_frames - used;
        const n = @min(want, space);
        if (n < want) _ = self.dropped_frames.fetchAdd(want - n, .monotonic);
        if (n == 0) return;
        const start: usize = @intCast(head % @as(u64, self.cap_frames));
        const first: usize = @min(n, self.cap_frames - start);
        @memcpy(self.buf[start * ch .. (start + first) * ch], src[0 .. first * ch]);
        if (n > first) {
            @memcpy(self.buf[0 .. (n - first) * ch], src[first * ch .. n * ch]);
        }
        self.head.store(head + n, .release);
    }

    /// 消费侧（render 回调）：最多读 `frames` 帧；返回实到帧数（0 = 预填/无数据）。
    /// `dst` 至少 `frames × channels`，只写前 `ret × channels` 个样本。
    pub fn read(self: *MonitorFifo, dst: []f32, frames: usize) usize {
        if (self.cap_frames == 0 or frames == 0) return 0;
        const ch: usize = self.channels;
        if (dst.len < frames * ch) return 0;
        const head = self.head.load(.acquire);
        var tail = self.tail.load(.monotonic);
        var avail: u64 = head -% tail;
        const gen = self.config_gen.load(.acquire);
        const target: u64 = self.target_frames.load(.acquire);
        const high: u64 = self.high_frames.load(.acquire);
        // 运行中调整了水位：消费侧裁掉多余旧帧（降延迟），重新按新 target 判断预填
        if (gen != self.seen_gen) {
            self.seen_gen = gen;
            self.primed = false;
            if (avail > target) {
                const skip: u64 = avail - target;
                tail += skip;
                self.tail.store(tail, .release);
                _ = self.dropped_frames.fetchAdd(skip, .monotonic);
                avail = target;
            }
        }
        if (avail > high) {
            const skip: u64 = avail - high;
            tail += skip;
            self.tail.store(tail, .release);
            _ = self.dropped_frames.fetchAdd(skip, .monotonic);
            avail = high;
        }
        if (!self.primed) {
            if (avail < target) return 0;
            self.primed = true;
        }
        const want: usize = @min(frames, @as(usize, @intCast(avail)));
        if (want > 0) {
            const start: usize = @intCast(tail % @as(u64, self.cap_frames));
            const first: usize = @min(want, self.cap_frames - start);
            @memcpy(dst[0 .. first * ch], self.buf[start * ch .. (start + first) * ch]);
            if (want > first) {
                @memcpy(dst[first * ch .. want * ch], self.buf[0 .. (want - first) * ch]);
            }
            self.tail.store(tail + want, .release);
        }
        if (want < frames) {
            _ = self.underrun_frames.fetchAdd(frames - want, .monotonic);
            self.primed = false;
        }
        return want;
    }

    pub fn available(self: *const MonitorFifo) u64 {
        return self.head.load(.acquire) -% self.tail.load(.acquire);
    }
};

test "monitor_fifo：预填、正常读、读空后重新预填" {
    const testing = std.testing;
    const a = testing.allocator;
    var f = try MonitorFifo.init(a, 16, 2);
    defer f.deinit(a);
    f.configure(2, 4, 8);

    const src = [_]f32{ 1, 2, 3, 4, 5, 6, 7, 8 }; // 4 帧 × 2
    var dst: [8]f32 = undefined;
    // 3 帧 < target(4)：不读
    f.write(src[0..6], 3);
    try testing.expectEqual(@as(usize, 0), f.read(&dst, 4));
    try testing.expectEqual(@as(u64, 3), f.available());
    // 再写 1 帧 → 够 target，读 4 帧
    f.write(src[6..8], 1);
    try testing.expectEqual(@as(usize, 4), f.read(&dst, 4));
    try testing.expectEqualSlices(f32, &src, &dst);
    try testing.expectEqual(@as(u64, 0), f.available());
    // 空读：实到 0，计 underrun 4，primed 复位
    try testing.expectEqual(@as(usize, 0), f.read(&dst, 4));
    try testing.expectEqual(@as(u64, 4), f.underrun_frames.load(.monotonic));
    // 重新预填后可再读
    f.write(src[0..8], 4);
    try testing.expectEqual(@as(usize, 4), f.read(&dst, 4));
}

test "monitor_fifo：部分欠载——返回实到帧数、计 underrun、下次重新预填" {
    const testing = std.testing;
    const a = testing.allocator;
    var f = try MonitorFifo.init(a, 16, 2);
    defer f.deinit(a);
    f.configure(2, 2, 4);
    const src = [_]f32{ 1, 2, 3, 4, 5, 6 }; // 3 帧
    var dst: [8]f32 = undefined;
    f.write(&src, 3);
    try testing.expectEqual(@as(usize, 3), f.read(&dst, 4)); // target=2 → primed，实到 3
    try testing.expectEqual(@as(u64, 1), f.underrun_frames.load(.monotonic));
    try testing.expectEqual(@as(f32, 1), dst[0]);
    try testing.expectEqual(@as(f32, 6), dst[5]);
    // 读欠载后 primed=false：再写 1 帧不足 target，读 0
    f.write(&src, 1);
    try testing.expectEqual(@as(usize, 0), f.read(&dst, 4));
}

test "monitor_fifo：高水位丢最旧帧（延迟有界）；回绕读写正确" {
    const testing = std.testing;
    const a = testing.allocator;
    var f = try MonitorFifo.init(a, 8, 1);
    defer f.deinit(a);
    f.configure(1, 1, 4);

    var src: [8]f32 = undefined;
    for (&src, 0..) |*v, i| v.* = @floatFromInt(i);
    f.write(&src, 8); // 填满
    // high=4 → 读时先丢掉最旧 4 帧（0..3），读到 4..7；再读 1 帧 = 4
    var dst: [8]f32 = undefined;
    try testing.expectEqual(@as(usize, 1), f.read(&dst, 1));
    try testing.expectEqual(@as(f32, 4), dst[0]);
    try testing.expectEqual(@as(u64, 4), f.dropped_frames.load(.monotonic));

    // 回绕：继续读、写
    var one: [1]f32 = .{9};
    f.write(&one, 1);
    try testing.expectEqual(@as(usize, 1), f.read(&dst, 1)); // 5
    try testing.expectEqual(@as(f32, 5), dst[0]);
    f.write(&one, 1);
    try testing.expectEqual(@as(usize, 1), f.read(&dst, 1)); // 6
    try testing.expectEqual(@as(f32, 6), dst[0]);
}

test "monitor_fifo：discard 清空并复位预填；configure 改声道" {
    const testing = std.testing;
    const a = testing.allocator;
    var f = try MonitorFifo.init(a, 16, 8);
    defer f.deinit(a);
    f.configure(2, 2, 4);
    var src: [8]f32 = @splat(0.5);
    f.write(src[0..4], 2);
    f.discard();
    try testing.expectEqual(@as(u64, 0), f.available());
    var dst: [8]f32 = undefined;
    try testing.expectEqual(@as(usize, 0), f.read(&dst, 4));
    // 改单声道 + target=1：1 帧即可预填读取
    f.configure(1, 1, 2);
    var mono: [1]f32 = .{0.25};
    f.write(&mono, 1);
    try testing.expectEqual(@as(usize, 1), f.read(&dst, 1));
    try testing.expectEqual(@as(f32, 0.25), dst[0]);
}

test "monitor_fifo：运行中热调水位——降目标裁掉多余旧帧" {
    const testing = std.testing;
    const a = testing.allocator;
    var f = try MonitorFifo.init(a, 16, 1);
    defer f.deinit(a);
    f.configure(1, 4, 8);
    var src: [6]f32 = undefined;
    for (&src, 0..) |*v, i| v.* = @floatFromInt(i);
    f.write(&src, 6);
    var dst: [1]f32 = undefined;
    // 首次读触发预填：target=4，avail=6 → 读出第 0 帧，剩 5 帧
    try testing.expectEqual(@as(usize, 1), f.read(&dst, 1));
    try testing.expectEqual(@as(f32, 0), dst[0]);
    // 热调：target 降到 2 / high=4 → 下一次 read 裁掉最旧 3 帧（1,2,3），从 4 开始读
    f.setWatermarks(2, 4);
    try testing.expectEqual(@as(usize, 1), f.read(&dst, 1));
    try testing.expectEqual(@as(f32, 4), dst[0]);
    try testing.expectEqual(@as(u64, 3), f.dropped_frames.load(.monotonic));
    try testing.expectEqual(@as(usize, 1), f.read(&dst, 1));
    try testing.expectEqual(@as(f32, 5), dst[0]);
}

//! 设备输出层的抽象（docs/recording.md「Step 6 前置」）：`Engine` 只通过 `AudioSink` 接口碰设备，
//! 不再直接访问 `ma_device` 字段——换后端/换实现（miniaudio，将来 WDM-KS 等）只改这一层。
//!
//! 接口：`init` 打开设备（不启动）→ `start` 启动 → `stop` 暂停 → `deinit` 关闭；
//! `sampleRate` / `framesPlayed` / `state` 是设备状态；`info` 给出**实际**延迟参数
//! （周期帧数 × 周期数、是否真独占）——设置页“实际延迟”显示与独占失败回退都读它。
//!
//! 现有实现：`audio.zig` 的 `MiniaudioSink`（包一个 `ma_device`）；测试用本文件的 `FakeSink`
//! 验证契约，不需要声卡。

const std = @import("std");

/// 设备实际运行参数（`Engine.outputInfo()` 给设置页显示用）。
pub const DeviceInfo = struct {
    /// 设备采样率（= 回调的 `sample_rate`）
    sample_rate: u32 = 0,
    /// 实际周期帧数（每个回调块；miniaudio 的 `internalPeriodSizeInFrames`，独占/共享都取实际生效值）
    period_frames: u32 = 0,
    /// 周期数（设备缓冲 = period_frames × periods；miniaudio 默认 3）
    periods: u32 = 0,
    /// 实际生效的是独占模式（请求独占且打开成功）
    exclusive: bool = false,

    /// 缓冲总帧数（period_frames × periods；乘法用 u64 防溢出）
    pub fn bufferFrames(self: DeviceInfo) u32 {
        const n = @as(u64, self.period_frames) * @as(u64, self.periods);
        return @intCast(@min(n, std.math.maxInt(u32)));
    }
};

/// 缓冲延迟（毫秒）：`bufferLatencyMs(帧数, 采样率)`。
pub fn bufferLatencyMs(frames: u32, sample_rate: u32) f64 {
    if (sample_rate == 0) return 0;
    return 1000.0 * @as(f64, @floatFromInt(frames)) / @as(f64, @floatFromInt(sample_rate));
}

pub const OpenConfig = struct {
    /// 播放设备（后端私有设备 ID 的指针；null = 系统默认）
    playback_device: ?*const anyopaque = null,
    /// 采集设备（null = 仅播放，非 duplex）
    capture_device: ?*const anyopaque = null,
    /// 锁定采样率（0 = 用设备默认）
    sample_rate: u32 = 0,
    /// 采集声道数（`capture_device != null` 时有效）
    capture_channels: u8 = 2,
    /// 请求的每周期帧数（0 = 后端/设备默认）
    period_frames: u32 = 0,
    /// 请求独占模式（不支持的后端忽略；Windows WASAPI 才会真的独占）
    exclusive: bool = false,
    /// 音频回调（实时线程）：`output` / `input` 为交织 f32；**无分配、无锁、无阻塞**
    on_data: *const fn (userdata: ?*anyopaque, output: ?[*]f32, input: ?[*]const f32, frames: u32, sample_rate: u32) callconv(.c) void,
    userdata: ?*anyopaque = null,
};

pub const OpenError = error{
    /// 设备打不开（格式/配置/驱动拒绝等一般失败）
    OpenFailed,
    /// 设备被别的程序独占，或无权访问（WASAPI：E_ACCESSDENIED / 设备占用）
    Denied,
    /// 后端/设备不支持独占模式（WASAPI：MA_SHARE_MODE_NOT_SUPPORTED）
    ExclusiveUnsupported,
};

/// 类型擦除的设备接口：`ptr` 指向具体实现（如 `MiniaudioSink`），`vtable` 静态分发。
pub const AudioSink = struct {
    ptr: *anyopaque = undefined,
    vtable: *const VTable = undefined,

    pub const VTable = struct {
        /// 关闭设备（停止 + 释放；未打开 → 无操作）
        deinit: *const fn (ptr: *anyopaque) void,
        /// 打开设备（不启动）。失败时实现方须自行清理干净（`state()` == -1）
        init: *const fn (ptr: *anyopaque, cfg: OpenConfig) OpenError!void,
        /// 启动；false = 启动失败（调用方随后 `deinit`）
        start: *const fn (ptr: *anyopaque) bool,
        /// 暂停（保留资源，可再 `start`）
        stop: *const fn (ptr: *anyopaque) void,
        sampleRate: *const fn (ptr: *const anyopaque) u32,
        /// 已送进回调的设备帧数（单调递增；`init` 归零）
        framesPlayed: *const fn (ptr: *const anyopaque) u64,
        /// -1 = 未打开；其余同 `ma_device_state`（0 uninit / 1 stopped / 2 started / 3 starting / 4 stopping）
        state: *const fn (ptr: *const anyopaque) i32,
        info: *const fn (ptr: *const anyopaque) DeviceInfo,
    };

    pub fn init(self: AudioSink, cfg: OpenConfig) OpenError!void {
        return self.vtable.init(self.ptr, cfg);
    }
    pub fn deinit(self: AudioSink) void {
        self.vtable.deinit(self.ptr);
    }
    pub fn start(self: AudioSink) bool {
        return self.vtable.start(self.ptr);
    }
    pub fn stop(self: AudioSink) void {
        self.vtable.stop(self.ptr);
    }
    pub fn sampleRate(self: AudioSink) u32 {
        return self.vtable.sampleRate(self.ptr);
    }
    pub fn framesPlayed(self: AudioSink) u64 {
        return self.vtable.framesPlayed(self.ptr);
    }
    pub fn state(self: AudioSink) i32 {
        return self.vtable.state(self.ptr);
    }
    pub fn info(self: AudioSink) DeviceInfo {
        return self.vtable.info(self.ptr);
    }
};

test "audio_sink：DeviceInfo 缓冲帧数与毫秒换算" {
    const testing = std.testing;
    const info: DeviceInfo = .{ .sample_rate = 48000, .period_frames = 240, .periods = 3 };
    try testing.expectEqual(@as(u32, 720), info.bufferFrames());
    try testing.expectApproxEqAbs(@as(f64, 15.0), bufferLatencyMs(info.bufferFrames(), info.sample_rate), 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 5.333333), bufferLatencyMs(256, 48000), 1e-5);
    try testing.expectEqual(@as(f64, 0), bufferLatencyMs(256, 0));
    // 大数不溢出
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), (DeviceInfo{ .period_frames = 1 << 31, .periods = 4 }).bufferFrames());
}

/// 契约自测用的假设备：不碰声卡，记录调用次序与参数。
const FakeSink = struct {
    open: bool = false,
    running: bool = false,
    rate: u32 = 0,
    played: u64 = 0,
    info_value: DeviceInfo = .{},
    /// 非 null 时 `init` 返回这个错误（模拟独占失败等）
    fail_init: ?OpenError = null,
    start_ok: bool = true,
    last_cfg: ?OpenConfig = null,
    deinit_calls: u32 = 0,
    /// 记录回调被调用时的 userdata 观察值（验证透传）
    pushed: u64 = 0,

    fn sink(self: *FakeSink) AudioSink {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: AudioSink.VTable = .{
        .init = init,
        .deinit = deinit,
        .start = start,
        .stop = stop,
        .sampleRate = sampleRate,
        .framesPlayed = framesPlayed,
        .state = state,
        .info = info,
    };

    fn ptr(ptr0: *anyopaque) *FakeSink {
        return @ptrCast(@alignCast(ptr0));
    }

    fn emit(self: *FakeSink, frames: u32) void {
        if (!self.running) return;
        self.played += @as(u64, frames);
        const cb = (self.last_cfg orelse return).on_data;
        var out: [480]f32 = @splat(0);
        var inp: [480]f32 = @splat(0);
        const outp: ?[*]f32 = &out;
        const inpp: ?[*]const f32 = &inp;
        const n: u32 = @min(frames, 480);
        cb(self.last_cfg.?.userdata, outp, inpp, n, self.rate);
        self.pushed += @as(u64, frames);
    }

    fn init(ptr0: *anyopaque, cfg: OpenConfig) OpenError!void {
        const self = ptr(ptr0);
        self.last_cfg = cfg;
        if (self.fail_init) |e| {
            self.open = false;
            return e;
        }
        self.open = true;
        self.running = false;
        self.played = 0;
        self.rate = if (cfg.sample_rate != 0) cfg.sample_rate else 44100;
        self.info_value = .{
            .sample_rate = self.rate,
            .period_frames = if (cfg.period_frames > 0) cfg.period_frames else 512,
            .periods = 3,
            .exclusive = cfg.exclusive,
        };
    }
    fn deinit(ptr0: *anyopaque) void {
        const self = ptr(ptr0);
        self.open = false;
        self.running = false;
        self.deinit_calls += 1;
        self.rate = 0;
    }
    fn start(ptr0: *anyopaque) bool {
        const self = ptr(ptr0);
        if (!self.open or !self.start_ok) return false;
        self.running = true;
        return true;
    }
    fn stop(ptr0: *anyopaque) void {
        ptr(ptr0).running = false;
    }
    fn sampleRate(ptr0: *const anyopaque) u32 {
        const self: *const FakeSink = @ptrCast(@alignCast(ptr0));
        return self.rate;
    }
    fn framesPlayed(ptr0: *const anyopaque) u64 {
        const self: *const FakeSink = @ptrCast(@alignCast(ptr0));
        return self.played;
    }
    fn state(ptr0: *const anyopaque) i32 {
        const self: *const FakeSink = @ptrCast(@alignCast(ptr0));
        if (!self.open) return -1;
        return if (self.running) 2 else 1;
    }
    fn info(ptr0: *const anyopaque) DeviceInfo {
        const self: *const FakeSink = @ptrCast(@alignCast(ptr0));
        return if (self.open) self.info_value else .{};
    }
};

/// 回调里从 userdata 读回计数（模拟引擎的 `onSinkBlock` 只拿到 userdata）
fn fakeOnData(userdata: ?*anyopaque, output: ?[*]f32, input: ?[*]const f32, frames: u32, sample_rate: u32) callconv(.c) void {
    _ = output;
    _ = input;
    _ = sample_rate;
    const counter: *u64 = @ptrCast(@alignCast(userdata.?));
    counter.* += @as(u64, frames);
}

test "audio_sink：接口契约——init/start/stop/sampleRate/framesPlayed/state/info/deinit" {
    const testing = std.testing;
    var fake: FakeSink = .{};
    const s = fake.sink();

    // 未打开：state = -1，info 为空
    try testing.expectEqual(@as(i32, -1), s.state());
    try testing.expectEqual(@as(u32, 0), s.sampleRate());
    try testing.expectEqual(@as(u32, 0), s.info().period_frames);

    // 打开（回调透传 userdata）
    var seen: u64 = 0;
    try s.init(.{ .sample_rate = 48000, .period_frames = 256, .exclusive = true, .on_data = &fakeOnData, .userdata = &seen });
    try testing.expectEqual(@as(i32, 1), s.state()); // stopped
    try testing.expectEqual(@as(u32, 48000), s.sampleRate());
    try testing.expectEqual(@as(u32, 256), s.info().period_frames);
    try testing.expectEqual(@as(u32, 768), s.info().bufferFrames());
    try testing.expect(s.info().exclusive);
    try testing.expect(fake.last_cfg.?.exclusive);

    // 启动 → 回调推进 framesPlayed / userdata
    try testing.expect(s.start());
    try testing.expectEqual(@as(i32, 2), s.state());
    fake.emit(480);
    fake.emit(480);
    try testing.expectEqual(@as(u64, 960), s.framesPlayed());
    try testing.expectEqual(@as(u64, 960), seen);

    // 暂停保留资源、不再计数；再启动照常
    s.stop();
    try testing.expectEqual(@as(i32, 1), s.state());
    fake.emit(480);
    try testing.expectEqual(@as(u64, 960), s.framesPlayed());
    try testing.expect(s.start());
    fake.emit(480);
    try testing.expectEqual(@as(u64, 1440), s.framesPlayed());

    // 关闭
    s.deinit();
    try testing.expectEqual(@as(i32, -1), s.state());
    try testing.expectEqual(@as(u32, 1), fake.deinit_calls);

    // 打开失败：抛出约定的错误，且设备仍是关闭态；启动失败：start 返回 false
    fake.fail_init = error.ExclusiveUnsupported;
    try testing.expectError(error.ExclusiveUnsupported, s.init(.{ .exclusive = true, .on_data = &fakeOnData }));
    try testing.expectEqual(@as(i32, -1), s.state());
    fake.fail_init = null;
    fake.start_ok = false;
    try s.init(.{ .on_data = &fakeOnData });
    try testing.expect(!s.start());
    try testing.expectEqual(@as(i32, 1), s.state());
    s.deinit();
}

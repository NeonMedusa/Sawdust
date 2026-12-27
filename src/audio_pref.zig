//! 音频输出偏好（**纯内存**；持久化在 `settings.json` 的 `audio_backend` / `audio_device` /
//! `audio_exclusive` / `audio_buffer_frames` / `monitor_buffer_ms`）。
//!
//! 设置页与主循环都要访问本模块；音频引擎只在启动时读取，因此改**后端**要重启生效；
//! 同一后端内改**设备 / 独占模式 / 缓冲帧数**由引擎立即重开；监听缓冲由 `App.setMonitorBufferMs`
//! 热更新所有活动采集流的 FIFO 水位，不重启设备。设备以**名称**保存：设备 ID 是后端私有的二进制
//! 联合体，跨重启/驱动更新并不稳定；找不到同名设备时引擎会安全回退到系统默认设备。
//!
//! 注：早期版本写 `<data_root>/audio.txt`；现在全部设置都在 `settings.json`，旧文件不再读写。

const std = @import("std");
const builtin = @import("builtin");

pub const Backend = enum(u8) {
    auto = 0,
    pulse = 1,
    alsa = 2,
    jack = 3,
    /// macOS 的 CoreAudio（偏好持久化用 4，避免与已发布设置的 jack=3 冲突）
    coreaudio = 4,
};

pub const device_name_cap = 256;

/// 独占模式只有 Windows 的 WASAPI 支持（其他后端的 miniaudio 设备没有真正的独占）
pub const exclusive_supported: bool = builtin.os.tag == .windows;

/// 「缓冲帧数（每周期）」范围：0 = 设备/后端默认；设置页滑块 32..2048（对数刻度）。
pub const buffer_min: u32 = 32;
/// 手改 settings.json / 滑块上限（0 = 默认）；超出按 0 处理
pub const buffer_max: u32 = 2048;

/// 每周期帧数滑块的映射：32..2048 用**对数刻度**（低端 32/40/100 也容易精确选到）。
pub fn bufferFramesToT(frames: u32) f32 {
    const f: f32 = @floatFromInt(std.math.clamp(frames, buffer_min, buffer_max));
    const lo: f32 = @log2(@as(f32, @floatFromInt(buffer_min)));
    const hi: f32 = @log2(@as(f32, @floatFromInt(buffer_max)));
    return std.math.clamp((@log2(f) - lo) / (hi - lo), 0.0, 1.0);
}

pub fn bufferTToFrames(t: f32) u32 {
    const lo: f32 = @log2(@as(f32, @floatFromInt(buffer_min)));
    const hi: f32 = @log2(@as(f32, @floatFromInt(buffer_max)));
    const f = @exp2(lo + std.math.clamp(t, 0.0, 1.0) * (hi - lo));
    return std.math.clamp(@as(u32, @intFromFloat(@round(f))), buffer_min, buffer_max);
}

/// 监听 FIFO 预填目标（毫秒）：1..100，默认 30（越小监听延迟越低，也越易欠载/断续）
pub const monitor_buffer_min_ms: u32 = 1;
pub const monitor_buffer_max_ms: u32 = 100;
pub const monitor_buffer_default_ms: u32 = 30;

/// `settings.json` 里的监听缓冲毫秒值 → 合法值：越界/非法 → 默认 30ms
pub fn sanitizeMonitorMs(ms: i32) u32 {
    if (ms < @as(i32, @intCast(monitor_buffer_min_ms)) or ms > @as(i32, @intCast(monitor_buffer_max_ms))) return monitor_buffer_default_ms;
    return @intCast(ms);
}

/// 设置文件里的缓冲帧数 → 合法值：≤0 或 > `buffer_max` → 0（设备默认）；
/// 1..31 → 夹到 `buffer_min`（避免手改出 0.02ms 的毁耳缓冲）
pub fn sanitizeBuffer(frames: i32) u32 {
    if (frames <= 0 or frames > @as(i32, @intCast(buffer_max))) return 0;
    return @max(@as(u32, @intCast(frames)), buffer_min);
}

pub const Selection = struct {
    backend: Backend = .auto,
    device: [device_name_cap]u8 = @splat(0),
    device_len: usize = 0,
    /// 请求 WASAPI 独占模式（`exclusive_supported == false` 时忽略；打开失败引擎自动回退共享）
    exclusive: bool = false,
    /// 请求每周期帧数（0 = 设备/后端默认）
    buffer_frames: u32 = 0,

    pub fn deviceName(self: *const Selection) []const u8 {
        return self.device[0..self.device_len];
    }

    fn setDevice(self: *Selection, name: []const u8) void {
        self.device_len = 0;
        for (name) |c| {
            if (self.device_len >= self.device.len) break;
            // 配置是一行一个键；设备名意外含换行时也不能破坏文件结构。
            self.device[self.device_len] = if (c == '\n' or c == '\r') ' ' else c;
            self.device_len += 1;
        }
    }
};

/// 当前（本次进程启动时生效的）选择。
pub var current: Selection = .{};
/// 设置页刚点下的选择，等主循环帧末落盘。
pub var pending: ?Selection = null;
/// 落盘完成 → 设置页显示“重启后生效”。
pub var saved: bool = false;

pub fn label(b: Backend) []const u8 {
    return switch (b) {
        .auto => "自动",
        .pulse => "PulseAudio",
        .alsa => "ALSA",
        .jack => "JACK",
        .coreaudio => "CoreAudio",
    };
}

/// 设置页显示名（Windows 的 `.auto` 实际就是 WASAPI）。
pub fn displayLabel(b: Backend) []const u8 {
    return switch (b) {
        .auto => if (builtin.os.tag == .windows) "自动（WASAPI）" else "自动",
        .pulse => "PulseAudio",
        .alsa => "ALSA",
        .jack => "JACK",
        .coreaudio => "CoreAudio",
    };
}

/// 当前选的后端是否 WASAPI（目前 Windows 只有 `.auto` = 默认 WASAPI；将来加 WDM-KS/ASIO 时这里按枚举判断）。
pub fn backendIsWasapi(b: Backend) bool {
    return builtin.os.tag == .windows and b == .auto;
}

/// 独占模式只对 WASAPI 有意义。
pub fn supportsExclusive(b: Backend) bool {
    return backendIsWasapi(b);
}

/// 每周期帧数（`periodSizeInFrames`）按后端能力显示：
/// - Pulse / ALSA / WASAPI / CoreAudio：可作为设备周期 hint；
/// - JACK：周期由 JACK 服务端 buffer size 决定，客户端改不了（不做无效控件）。
pub fn supportsBufferFrames(b: Backend) bool {
    return switch (b) {
        .auto, .pulse, .alsa, .coreaudio => true,
        .jack => false,
    };
}

/// 可选后端（Windows 只有 WASAPI：miniaudio 的 wasapi 是默认且唯一推荐；
/// macOS 只有 CoreAudio；Linux 可显式选 pulse/alsa/jack）。
pub const options: []const Backend = if (exclusive_supported)
    &.{.auto}
else if (builtin.os.tag == .macos)
    &.{ .auto, .coreaudio }
else
    &.{ .auto, .pulse, .alsa, .jack };

/// miniaudio 的 `ma_backend` 编号（coreaudio=3 / pulseaudio=7 / alsa=8 / jack=9）；`.auto` 返回 null。
pub fn maBackend(b: Backend) ?c_uint {
    return switch (b) {
        .auto => null,
        .coreaudio => 3,
        .pulse => 7,
        .alsa => 8,
        .jack => 9,
    };
}

pub fn shown() *const Selection {
    return if (pending) |*p| p else &current;
}

pub fn requestBackend(backend: Backend) void {
    var next = shown().*;
    next.backend = backend;
    // 换后端时旧设备 ID/name 没有可比性，明确回到新后端的系统默认。
    next.device_len = 0;
    if (!supportsExclusive(backend)) next.exclusive = false;
    pending = next;
    saved = false;
}

/// `name.len == 0` = 选择系统默认输出设备。
pub fn requestDevice(name: []const u8) void {
    var next = shown().*;
    next.setDevice(name);
    pending = next;
    saved = false;
}

/// 请求独占模式（仅 WASAPI；打开失败时引擎回退共享并在设置页/提示里说明）。
pub fn requestExclusive(on: bool) void {
    var next = shown().*;
    next.exclusive = supportsExclusive(next.backend) and on;
    pending = next;
    saved = false;
}

/// 请求每周期帧数（0 = 设备默认；超出 `buffer_max` 按 0 处理；过小夹到 `buffer_min`）。
pub fn requestBufferFrames(frames: u32) void {
    var next = shown().*;
    next.buffer_frames = if (frames == 0 or frames > buffer_max) 0 else @max(frames, buffer_min);
    pending = next;
    saved = false;
}

/// 从 `settings.json` 装填（启动时一次；`device` 空 = 系统默认）
pub fn fromSettings(backend: i32, device: []const u8, exclusive: bool, buffer_frames: i32) void {
    const b = backendFromInt(backend);
    var s = Selection{
        .backend = b,
        .exclusive = supportsExclusive(b) and exclusive,
        .buffer_frames = sanitizeBuffer(buffer_frames),
    };
    s.setDevice(device);
    current = s;
    pending = null;
    saved = false;
}

/// `settings.json` 里的整数 → 后端（未知值 → 自动）
pub fn backendFromInt(n: i32) Backend {
    return switch (n) {
        1 => .pulse,
        2 => .alsa,
        3 => .jack,
        4 => .coreaudio,
        else => .auto,
    };
}

/// 落盘用的整数（与 `backendFromInt` 互逆）
pub fn backendToInt(b: Backend) i32 {
    return @backingInt(b);
}

test "音频偏好：设置值 ↔ 后端、设备名称、独占与缓冲帧数" {
    const testing = std.testing;
    try testing.expectEqual(Backend.jack, backendFromInt(3));
    try testing.expectEqual(Backend.auto, backendFromInt(99));
    try testing.expectEqual(@as(i32, 2), backendToInt(.alsa));

    fromSettings(2, "USB Audio", true, 256);
    try testing.expectEqual(Backend.alsa, current.backend);
    try testing.expectEqualStrings("USB Audio", current.deviceName());
    try testing.expectEqual(supportsExclusive(.alsa), current.exclusive); // 非 WASAPI 不存独占
    try testing.expectEqual(@as(u32, 256), current.buffer_frames);
    // 很长的设备名被截断，且换行不破坏存储
    var long_buf: [device_name_cap + 40]u8 = @splat('x');
    long_buf[10] = '\n';
    fromSettings(0, &long_buf, false, -1);
    try testing.expectEqual(@as(usize, device_name_cap), current.deviceName().len);
    try testing.expect(std.mem.indexOfScalar(u8, current.deviceName(), '\n') == null);
    try testing.expectEqual(@as(u32, 0), current.buffer_frames); // 负数 → 0（设备默认）
    fromSettings(0, "", false, 99999);
    try testing.expectEqual(@as(u32, 0), current.buffer_frames); // 超上限 → 0
    try testing.expectEqual(@as(u32, 0), sanitizeBuffer(0));
    try testing.expectEqual(@as(u32, 32), sanitizeBuffer(16));
    try testing.expectEqual(@as(u32, 2048), sanitizeBuffer(2048));
    try testing.expectEqual(@as(u32, 0), sanitizeBuffer(4096)); // 新上限外 → 默认
    try testing.expectEqual(@as(u32, 30), monitor_buffer_default_ms);
    try testing.expectEqual(@as(u32, 1), sanitizeMonitorMs(1));
    try testing.expectEqual(@as(u32, 100), sanitizeMonitorMs(100));
    try testing.expectEqual(@as(u32, 30), sanitizeMonitorMs(0));
    try testing.expectEqual(@as(u32, 30), sanitizeMonitorMs(101));
    try testing.expectEqual(@as(u32, 30), sanitizeMonitorMs(-5));

    // 请求链：pending 以已请求的值为底（设备 → 独占 → 缓冲）
    fromSettings(0, "", false, 0);
    requestDevice("Speakers");
    requestExclusive(true);
    requestBufferFrames(128);
    try testing.expect(pending != null);
    try testing.expectEqualStrings("Speakers", pending.?.deviceName());
    try testing.expectEqual(exclusive_supported, pending.?.exclusive);
    try testing.expectEqual(@as(u32, 128), pending.?.buffer_frames);
    try testing.expectEqual(pending.?.buffer_frames, shown().buffer_frames);
    requestBufferFrames(8192);
    try testing.expectEqual(@as(u32, 0), pending.?.buffer_frames); // 超上限 → 0

    try testing.expectEqualStrings("JACK", label(.jack));
    try testing.expectEqualStrings(if (builtin.os.tag == .windows) "自动（WASAPI）" else "自动", displayLabel(.auto));
    try testing.expectEqual(builtin.os.tag == .windows, backendIsWasapi(.auto));
    try testing.expectEqual(builtin.os.tag == .windows, supportsExclusive(.auto));
    try testing.expect(supportsBufferFrames(.auto));
    try testing.expect(!supportsBufferFrames(.jack));
    try testing.expectEqualStrings("PulseAudio", displayLabel(.pulse));
    try testing.expect(!supportsExclusive(.pulse));
    // 换后端：设备名清空，独占强制关闭（即使旧选择开着）
    fromSettings(0, "Speakers", true, 128);
    requestExclusive(true);
    requestBackend(.pulse);
    try testing.expectEqual(Backend.pulse, pending.?.backend);
    try testing.expectEqual(@as(usize, 0), pending.?.deviceName().len);
    try testing.expect(!pending.?.exclusive);
    try testing.expect(maBackend(.auto) == null);
    try testing.expectEqual(@as(c_uint, 9), maBackend(.jack).?);
    try testing.expect(options.len >= 1);
    try testing.expect(buffer_min == 32 and buffer_max == 2048);
    // 对数滑块：端点精确，中段可回到同一帧数（32/40/100/128 等自由值）
    try testing.expectEqual(@as(u32, 32), bufferTToFrames(0.0));
    try testing.expectEqual(@as(u32, 2048), bufferTToFrames(1.0));
    try testing.expectEqual(@as(f32, 0.0), bufferFramesToT(32));
    try testing.expectEqual(@as(f32, 1.0), bufferFramesToT(2048));
    for ([_]u32{ 40, 100, 128, 256, 1000 }) |f| {
        try testing.expectEqual(f, bufferTToFrames(bufferFramesToT(f)));
    }
}

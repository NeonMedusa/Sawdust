//! 文件名用的**本地时间**格式化（`YYYYMMDD_HHMMSS`）。
//!
//! - Windows：`GetLocalTime`（用户看到的就是自己系统的时间；Zig 0.17 的 std 已不带这个 API，
//!   所以在这里手写 6 行 `extern`——与 `window.zig` 同一套手写 Win32 风格）。
//! - 其它平台：退回 **UTC**（Linux 目前只在 WSLg 上验证过，先不引入时区处理；
//!   文件名冲突由调用方的 `_2/_3` 去重兜底）。

const std = @import("std");
const builtin = @import("builtin");

pub const Civil = struct {
    year: u16 = 1970,
    month: u8 = 1,
    day: u8 = 1,
    hour: u8 = 0,
    min: u8 = 0,
    sec: u8 = 0,
};

/// 当前时间（本地；非 Windows 平台为 UTC）
pub fn now(io: ?std.Io) Civil {
    if (builtin.os.tag == .windows) return nowWindows();
    return nowUtc(io);
}

fn nowUtc(io: ?std.Io) Civil {
    const io_ = io orelse return .{};
    const ns: u64 = @intCast(@max(std.Io.Timestamp.now(io_, .awake).nanoseconds, 0));
    const secs: u64 = ns / std.time.ns_per_s;
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const ed = es.getEpochDay();
    const yd = ed.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return .{
        .year = yd.year,
        .month = @intCast(@backingInt(md.month)),
        .day = @intCast(md.day_index + 1),
        .hour = ds.getHoursIntoDay(),
        .min = ds.getMinutesIntoHour(),
        .sec = ds.getSecondsIntoMinute(),
    };
}

const SYSTEMTIME = extern struct {
    wYear: u16,
    wMonth: u16,
    wDayOfWeek: u16,
    wDay: u16,
    wHour: u16,
    wMinute: u16,
    wSecond: u16,
    wMilliseconds: u16,
};

extern "kernel32" fn GetLocalTime(lpSystemTime: *SYSTEMTIME) callconv(.winapi) void;

fn nowWindows() Civil {
    var st: SYSTEMTIME = std.mem.zeroes(SYSTEMTIME);
    GetLocalTime(&st);
    return .{
        .year = st.wYear,
        .month = @truncate(st.wMonth),
        .day = @truncate(st.wDay),
        .hour = @truncate(st.wHour),
        .min = @truncate(st.wMinute),
        .sec = @truncate(st.wSecond),
    };
}

/// `YYYYMMDD_HHMMSS`（19 字节足够；返回实写字长）
pub fn formatStamp(buf: []u8, c: Civil) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>4}{d:0>2}{d:0>2}_{d:0>2}{d:0>2}{d:0>2}", .{
        c.year, c.month, c.day, c.hour, c.min, c.sec,
    }) catch "";
}

/// 净化成可做文件名的片段：非法字符 → `_`，截到 `max` 字节（**按 UTF-8 边界截**）
pub fn sanitize(buf: []u8, text: []const u8, max: usize) []const u8 {
    const cap = @min(buf.len, max);
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const cp_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = @min(i + cp_len, text.len);
        const ch = text[i..end];
        // 路径分隔符与 Windows 保留字符 + 控制字符 → `_`（整字符替换，不切坏 UTF-8）
        const bad = ch.len == 1 and (ch[0] < 0x20 or std.mem.indexOfScalar(u8, "\\/:*?\"<>|", ch[0]) != null);
        const piece: []const u8 = if (bad) "_" else ch;
        if (n + piece.len > cap) break;
        @memcpy(buf[n .. n + piece.len], piece);
        n += piece.len;
        i = end;
    }
    if (n == 0) {
        const fallback = "_";
        @memcpy(buf[0..fallback.len], fallback);
        return buf[0..fallback.len];
    }
    return buf[0..n];
}

test "timefmt: 时间戳格式 + 文件名净化（按 UTF-8 边界截断）" {
    var sbuf: [32]u8 = undefined;
    const stamp = formatStamp(&sbuf, .{ .year = 2026, .month = 12, .day = 14, .hour = 9, .min = 5, .sec = 7 });
    try std.testing.expectEqualStrings("20261214_090507", stamp);

    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("A_B", sanitize(&b, "A/B", 64));
    try std.testing.expectEqualStrings("a_b_c", sanitize(&b, "a*b?c", 64));
    // 中文不截坏：每个汉字 3 字节，max = 6 → 正好两个字
    try std.testing.expectEqualStrings("工程", sanitize(&b, "工程名称", 6));
    // 全是非法字符 → 逐个替换成 `_`（不合并、不丢字）
    try std.testing.expectEqualStrings("___", sanitize(&b, "///", 64));
    // 空输入 → 至少一个 `_`（文件名不能为空）
    try std.testing.expectEqualStrings("_", sanitize(&b, "", 64));
}

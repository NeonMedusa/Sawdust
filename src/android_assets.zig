//! 安卓 assets 读取 + 内置音色库落盘。
//! 内置 GM 音色库（VintageDreamsWaves-v2.sf2，136 预设 / 238 乐器）打进 APK，
//! 首次启动复制到应用私有目录，再登记进音色库缓存，用户开箱即用。
const std = @import("std");

const AAssetManager = opaque {};
const AAsset = opaque {};
extern fn AAssetManager_open(mgr: *AAssetManager, filename: [*:0]const u8, mode: c_int) ?*AAsset;
extern fn AAsset_getLength(a: *AAsset) c_long;
extern fn AAsset_read(a: *AAsset, buf: ?*anyopaque, count: usize) c_int;
extern fn AAsset_close(a: *AAsset) void;
const AASSET_MODE_BUFFER: c_int = 3;

var mgr: ?*AAssetManager = null;
var data_dir_buf: [512]u8 = @splat(0);
var data_dir_len: usize = 0;

/// 应用私有数据目录（NativeActivity.internalDataPath），main 用它当 data_root
pub fn setDataDir(p: []const u8) void {
    const n = @min(p.len, data_dir_buf.len);
    @memcpy(data_dir_buf[0..n], p[0..n]);
    data_dir_len = n;
}

pub fn dataDir() []const u8 {
    return data_dir_buf[0..data_dir_len];
}

pub fn setManager(p: ?*anyopaque) void {
    mgr = @ptrCast(p);
}

pub fn hasManager() bool {
    return mgr != null;
}

/// 从 assets 读整个文件（调用方 free）
pub fn readAsset(allocator: std.mem.Allocator, name: [:0]const u8) ![]u8 {
    const m = mgr orelse return error.NoAssetManager;
    const a = AAssetManager_open(m, name.ptr, AASSET_MODE_BUFFER) orelse return error.AssetNotFound;
    defer AAsset_close(a);
    const len = AAsset_getLength(a);
    if (len <= 0) return error.AssetEmpty;
    const buf = try allocator.alloc(u8, @intCast(len));
    errdefer allocator.free(buf);
    const got = AAsset_read(a, buf.ptr, buf.len);
    if (got < 0) return error.AssetReadFailed;
    return buf[0..@intCast(got)];
}

/// 把内置音色库复制到 `dest_dir/BuiltIn-GM.sf2`；已存在则跳过。
/// 返回写入的绝对路径（调用方 free），失败返回 null。
pub fn ensureBuiltinSoundfont(allocator: std.mem.Allocator, io: std.Io, dest_dir: []const u8) ?[]u8 {
    const dest = std.fmt.allocPrint(allocator, "{s}/BuiltIn-GS.sf2", .{dest_dir}) catch return null;
    errdefer allocator.free(dest);

    // 已存在且大小对得上 → 直接复用
    if (std.Io.Dir.cwd().statFile(io, dest, .{})) |st| {
        if (st.size > 1000) return dest;
    } else |_| {}

    std.Io.Dir.createDirAbsolute(io, dest_dir, .default_dir) catch {};
    const data = readAsset(allocator, "soundfonts/BuiltIn-GS.sf2") catch readAsset(allocator, "soundfonts/BuiltIn-GM.sf2") catch {
        allocator.free(dest);
        return null;
    };
    defer allocator.free(data);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dest, .data = data }) catch {
        allocator.free(dest);
        return null;
    };
    return dest;
}

/// 把包里带的字体复制到 `dest_dir/fonts/wqy.ttc`（已有且大小一致就跳过）。
///
/// 仓库里**不带字体**：谁要内置就在打包时往 `assets/fonts/` 放一份，
/// 不放也行——`loadFontRaw` 会退到系统自带的 Noto Sans CJK。
pub fn ensureBuiltinFont(allocator: std.mem.Allocator, io: std.Io, dest_dir: []const u8) void {
    const src = readAsset(allocator, "fonts/wqy.ttc") catch return;
    defer allocator.free(src);

    const dir = std.fmt.allocPrint(allocator, "{s}/fonts", .{dest_dir}) catch return;
    defer allocator.free(dir);
    std.Io.Dir.createDirAbsolute(io, dir, .default_dir) catch {};

    const dest = std.fmt.allocPrint(allocator, "{s}/fonts/wqy.ttc", .{dest_dir}) catch return;
    defer allocator.free(dest);
    if (std.Io.Dir.cwd().statFile(io, dest, .{})) |st| {
        if (st.size == src.len) return;
    } else |_| {}
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dest, .data = src }) catch return;
}

//! 安卓应用私有数据目录传递（`main_android.zig` 在 onCreate 写入，`main.zig` 读取）。
const std = @import("std");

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

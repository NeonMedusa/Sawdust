//! Windows API 调用约定别名。
//!
//! Windows 上就是 `.winapi`；其它平台落到主机 C 约定。这样那些"只在 Windows 调用、
//! 但声明会被非 Windows 编译路径分析到"的 Win32 extern（例如 vst_host 的 EditorFrame
//! vtable）不会在 aarch64-macos 上报 `aarch64_aapcs_win 不被支持`，从而允许交叉编译
//! 出 arm64 / universal 二进制。真正调用这些符号的代码仍被 `builtin.os.tag == .windows` 门控。

const std = @import("std");
const builtin = @import("builtin");

pub const win_cc: std.builtin.CallingConvention = if (builtin.os.tag == .windows) .winapi else .c;

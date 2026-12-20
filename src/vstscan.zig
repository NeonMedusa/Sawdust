//! VST3 探测工具（阶段 1：**只读枚举**——不接音频、不显示界面）。
//!
//! **已并入主程序（同二进制自举）**：入口为 `Sawdust.exe --vst-scan …`——
//! 插件扫描以**独立进程**运行同一 exe（坏插件崩溃隔离在 worker 里），
//! 不再单独构建 `vstscan.exe`。
//! 用法：`Sawdust.exe --vst-scan [目录...]`（默认扫描系统 VST3 目录）。
//! 输出：每个 .vst3 模块一行路径，其下列出效果器类（名称 · 厂商 · 版本）。
//!
//! 复用 `src/vst_host.zig` 的模块加载/枚举（主程序接入同一实现）。

const std = @import("std");
const builtin = @import("builtin");
const win_cc = @import("win_abi.zig").win_cc;
const host = if (builtin.abi.isAndroid()) @import("vst_stub.zig") else @import("vst_host.zig");
const vst_scan = @import("vst_scan.zig");
const ivstevents = if (builtin.abi.isAndroid()) @import("vst_stub.zig").pluginterfaces.vst.ivstevents else @import("zig_vst3").pluginterfaces.vst.ivstevents;

// 消息泵（--editor 冒烟用）
const POINT = extern struct { x: i32, y: i32 };
const MSG = extern struct {
    hwnd: ?*anyopaque,
    message: u32,
    wParam: usize,
    lParam: isize,
    time: u32,
    pt: POINT,
    lPrivate: u32 = 0,
};
extern "user32" fn PeekMessageW(*MSG, ?*anyopaque, u32, u32, u32) callconv(win_cc) i32;
extern "user32" fn TranslateMessage(*const MSG) callconv(win_cc) i32;
extern "user32" fn DispatchMessageW(*const MSG) callconv(win_cc) isize;
extern "kernel32" fn Sleep(u32) callconv(win_cc) void;

// 控制台接驳（GUI 子系统 exe 的 CLI 模式）
extern "kernel32" fn AttachConsole(dwProcessId: u32) callconv(win_cc) i32;
extern "kernel32" fn GetStdHandle(nStdHandle: u32) callconv(win_cc) ?*anyopaque;
extern "kernel32" fn SetStdHandle(nStdHandle: u32, hHandle: ?*anyopaque) callconv(win_cc) i32;
extern "kernel32" fn CreateFileW(
    lpFileName: [*:0]const u16,
    dwDesiredAccess: u32,
    dwShareMode: u32,
    lpSecurityAttributes: ?*anyopaque,
    dwCreationDisposition: u32,
    dwFlagsAndAttributes: u32,
    hTemplateFile: ?*anyopaque,
) callconv(win_cc) ?*anyopaque;

/// 接上**父控制台**（`ATTACH_PARENT_PROCESS`）——GUI 子系统的 exe 从终端启动时，
/// 标准句柄可能为 NULL（`std.debug.print` 无处可去）。策略：
/// - 无父控制台（双击；或被 GUI 进程 spawn 的扫描 worker）→ 静默失败，**不弹窗**；
/// - 已有合法标准句柄（终端继承 / 重定向管道）→ **不覆盖**（重定向才能正常捕获）；
/// - 句柄为 NULL 时 → 重开 `CONOUT$` 并 SetStdHandle。
/// 从终端启动时把自己接到父控制台（GUI 子系统下 panic/日志才看得见）
pub fn attachParentConsole() void {
    // Linux：stdio 本来就继承终端，没有"GUI 子系统"问题 → 不需要这个补丁
    if (comptime builtin.os.tag != .windows) return;
    if (AttachConsole(0xFFFF_FFFF) == 0) return; // ATTACH_PARENT_PROCESS
    const h = CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("CONOUT$"), 0x8000_0000 | 0x4000_0000, 1 | 2, null, 3, 0, null);
    const raw = @intFromPtr(h orelse return);
    if (raw == std.math.maxInt(usize)) return; // INVALID_HANDLE_VALUE
    if (GetStdHandle(0xFFFF_FFF5) == null) _ = SetStdHandle(0xFFFF_FFF5, h); // STD_OUTPUT_HANDLE
    if (GetStdHandle(0xFFFF_FFF4) == null) _ = SetStdHandle(0xFFFF_FFF4, h); // STD_ERROR_HANDLE
}

/// 同二进制自举入口（原 `vstscan.exe` 的 main；由主程序 `--vst-scan` 转发）。
pub fn cliMain(init: std.process.Init) !u8 {
    const alloc = init.gpa;
    const io = init.io;
    attachParentConsole(); // GUI 子系统下从终端启动：把输出接回父控制台

    // 命令行：`vstscan [目录...]`（默认扫系统 VST3 目录）
    var arg_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer arg_it.deinit();
    _ = arg_it.skip(); // argv0
    var dirs: [16][]const u8 = undefined;
    var nd: usize = 0;
    while (arg_it.next()) |a| {
        if (nd == 0 and std.mem.eql(u8, a, "--vst-scan")) continue; // 同二进制自举前缀（主程序转发）
        if (nd < dirs.len) {
            dirs[nd] = a;
            nd += 1;
        }
    }
    // `vstscan --jsonl <out.jsonl> <路径...>`：插件管理器扫描 worker
    // （只枚举工厂类、不实例化；JSONL 协议与崩溃定位见 `vst_scan.zig`）
    if (nd > 0 and std.mem.eql(u8, dirs[0], "--jsonl")) {
        if (nd < 3) {
            std.debug.print("用法：Sawdust --vst-scan --jsonl <输出.jsonl> <目录或文件...>\n", .{});
            return 1;
        }
        const out_path = dirs[1];
        const roots: []const []const u8 = dirs[2..nd];
        vst_scan.runScan(io, alloc, roots, out_path) catch |e| {
            std.debug.print("扫描失败：{s}\n", .{@errorName(e)});
            return 1;
        };
        return 0;
    }
    // `vstscan --buses <路径>`：打印音频总线布局（多输出插件支持前后的探测：
    // 总线数/类型/通道数/默认激活位）。路径可以是 `.vst3` **包目录**——
    // 先解析成包内 `Contents/<arch>/` 的模块再加载（与扫描器同一套解析）。
    if (nd > 0 and std.mem.eql(u8, dirs[0], "--buses")) {
        const p = if (nd > 1) dirs[1] else {
            std.debug.print("用法：Sawdust --vst-scan --buses <文件.vst3 | .vst3 包目录 | 模块.so>", .{});
            std.debug.print("\n", .{});
            return 1;
        };
        const module_path = vst_scan.resolveModulePath(io, alloc, p) catch {
            std.debug.print("路径解析失败：{s}\n", .{p});
            return 1;
        };
        defer alloc.free(module_path);
        const pz = alloc.dupeSentinel(u8, module_path, 0) catch return 1;
        defer alloc.free(pz);
        host.dumpBuses(pz) catch |e| {
            std.debug.print("探测失败：{s}（路径 {s}）\n", .{ @errorName(e), module_path });
            return 1;
        };
        return 0;
    }
    // `vstscan --classes <文件.vst3>`：列出工厂里**全部类**（含非效果器：控制器等）
    if (nd > 0 and std.mem.eql(u8, dirs[0], "--classes")) {
        const p = if (nd > 1) dirs[1] else {
            std.debug.print("用法：Sawdust --vst-scan --classes <文件.vst3>\n", .{});
            return 1;
        };
        const pz = alloc.dupeSentinel(u8, p, 0) catch return 1;
        defer alloc.free(pz);
        const s = host.scanModule(pz) catch |e| {
            std.debug.print("探测失败：{s}\n", .{@errorName(e)});
            return 1;
        };
        for (s.slice(), 0..) |c, i| {
            std.debug.print("[{d}] {s} | 类别 {s} | 子类 {s} | cid={x}\n", .{ i, c.name(), c.category(), c.subCategories(), c.cid[0..] });
        }
        return 0;
    }
    // `vstscan --params <文件.vst3>`：列出参数（阶段 4 面板数据的无头验证）
    if (nd > 0 and std.mem.eql(u8, dirs[0], "--params")) {
        const p = if (nd > 1) dirs[1] else {
            std.debug.print("用法：Sawdust --vst-scan --params <文件.vst3>\n", .{});
            return 1;
        };
        const pz = alloc.dupeSentinel(u8, p, 0) catch return 1;
        defer alloc.free(pz);
        const pl = host.loadEffect(alloc, pz, 48000, 4096) catch |e| {
            std.debug.print("加载失败：{s}\n", .{@errorName(e)});
            return 1;
        };
        defer host.unloadPlugin(alloc, pl);
        std.debug.print("{s}：{d} 个参数\n", .{ pl.name(), pl.paramCount() });
        var i: usize = 0;
        while (i < pl.paramCount()) : (i += 1) {
            const m = &pl.params[i];
            var vb: [40]u8 = undefined;
            const vt = pl.paramText(i, &vb);
            std.debug.print("    [{d}] id={d} 步数={d} · {s} = {s}\n", .{ i, m.id, m.step_count, m.name(), vt });
        }
        return 0;
    }
    // `vstscan --run <文件.vst3> [effect|instrument]`：音频试跑（加载 → 喂正弦/静音 → 统计输出）
    if (nd > 0 and std.mem.eql(u8, dirs[0], "--run")) {
        const p = if (nd > 1) dirs[1] else {
            std.debug.print("用法：Sawdust --vst-scan --run <文件.vst3> [effect|instrument]\n", .{});
            return 1;
        };
        const role: host.Role = if (nd > 2 and std.mem.eql(u8, dirs[2], "instrument")) .instrument else .effect;
        runTest(alloc, p, role);
        return 0;
    }
    // `vstscan --editor <文件.vst3> [秒数]`：编辑器接口冒烟（打开 → 泵消息 → 关闭）
    if (nd > 0 and std.mem.eql(u8, dirs[0], "--editor")) {
        const p = if (nd > 1) dirs[1] else {
            std.debug.print("用法：Sawdust --vst-scan --editor <文件.vst3> [秒数]\n", .{});
            return 1;
        };
        const secs: u32 = if (nd > 2) (std.fmt.parseInt(u32, dirs[2], 10) catch 1) else 1;
        editorSmoke(alloc, p, secs);
        return 0;
    }
    // 默认扫描目录（按平台）
    const defaults_linux = [_][]const u8{ "/usr/lib/vst3", "/usr/local/lib/vst3" };
    // macOS：`~` 不会被 std.fs 自动展开，运行时拼 HOME（取不到则只留系统级目录）
    var macos_home_buf: [1024]u8 = undefined;
    var defaults_macos: [2][]const u8 = .{ "/Library/Audio/Plug-Ins/VST3", "" };
    var defaults_macos_n: usize = 1;
    if (std.c.getenv("HOME")) |hv| {
        const home = std.mem.span(hv);
        const p = std.fmt.bufPrint(&macos_home_buf, "{s}/Library/Audio/Plug-Ins/VST3", .{home}) catch "";
        if (p.len > 0) {
            defaults_macos[defaults_macos_n] = p;
            defaults_macos_n += 1;
        }
    }
    const defaults_win = [_][]const u8{
        "C:\\Program Files\\Common Files\\VST3",
        "C:\\Program Files (x86)\\Common Files\\VST3",
    };
    const scan: []const []const u8 = if (nd > 0)
        dirs[0..nd]
    else if (comptime builtin.os.tag == .linux)
        &defaults_linux
    else if (comptime builtin.os.tag == .macos)
        defaults_macos[0..defaults_macos_n]
    else
        &defaults_win;

    // 用**统一**的候选发现（和 JSONL worker 同一条代码路径）：
    // `.vst3` 包目录 → 包内 `Contents/<arch>/` 模块；裸文件 → 自身。
    var cands: std.ArrayListUnmanaged(vst_scan.Candidate) = .empty;
    defer vst_scan.freeCandidates(alloc, &cands);
    for (scan) |d| {
        vst_scan.discover(io, alloc, d, &cands) catch |e| {
            std.debug.print("跳过（{s}）：{s}\n", .{ @errorName(e), d });
        };
    }

    for (cands.items) |c| {
        std.debug.print("\n▸ {s}\n    {s}\n", .{ c.path, c.dll });
        const dllz = alloc.dupeSentinel(u8, c.dll, 0) catch continue;
        defer alloc.free(dllz);
        const s = host.scanModule(dllz) catch |e| {
            std.debug.print("    （探测失败：{s}）\n", .{@errorName(e)});
            continue;
        };
        var printed: usize = 0;
        for (s.slice()) |cls| {
            if (!cls.isAudioEffect()) continue;
            std.debug.print("    [{d}] {s}", .{ printed, cls.name() });
            if (cls.vendor().len > 0) std.debug.print(" · {s}", .{cls.vendor()});
            if (cls.version().len > 0) std.debug.print(" · v{s}", .{cls.version()});
            std.debug.print("\n", .{});
            printed += 1;
        }
        if (printed == 0) std.debug.print("    （无 Audio Module Class 类）\n", .{});
    }
    std.debug.print("\n共扫描到 {d} 个 .vst3 模块\n", .{cands.items.len});
    return 0;
}

/// 音频试跑：加载 → 效果器喂正弦 / 乐器发音符 → 打印 RMS、峰值。
fn runTest(alloc: std.mem.Allocator, path: []const u8, role: host.Role) void {
    const pz = alloc.dupeSentinel(u8, path, 0) catch return;
    defer alloc.free(pz);
    const sr: f64 = 48000;
    const sr_u: u32 = 48000;
    const mb: u32 = 4096;
    const pl = host.loadPlugin(alloc, pz, sr, mb, role) catch |e| {
        std.debug.print("加载失败：{s}\n", .{@errorName(e)});
        return;
    };
    defer host.unloadPlugin(alloc, pl);
    std.debug.print("已加载：{s}（延迟 {d} 样本 ≈ {d:.1}ms）\n", .{
        pl.name(),
        pl.latency,
        @as(f64, @floatFromInt(pl.latency)) / sr * 1000.0,
    });

    // ── 乐器：发 noteOn → 渲染约 1 秒 → 统计峰值/RMS（无声 = 宿主链路有问题）──
    if (role == .instrument) {
        const note_on = ivstevents.Event{
            .sampleOffset = 0,
            .type = @backingInt(ivstevents.Event.EventTypes.kNoteOnEvent),
            .data = .{ .noteOn = .{ .channel = 0, .pitch = 69, .velocity = 1.0, .noteId = -1 } },
        };
        const note_off = ivstevents.Event{
            .sampleOffset = 0,
            .type = @backingInt(ivstevents.Event.EventTypes.kNoteOffEvent),
            .data = .{ .noteOff = .{ .channel = 0, .pitch = 69, .velocity = 0, .noteId = -1 } },
        };
        const block_frames: u32 = 512;
        var buf: [512 * 2]f32 = undefined;
        const blocks: usize = 48000 / block_frames; // ≈1 秒
        var peak: f32 = 0;
        var sum: f64 = 0;
        var total: usize = 0;
        const host_time = host.HostTime{ .playing = true, .tempo = 120, .time_num = 4, .time_den = 4 };
        for (0..blocks) |b| {
            @memset(&buf, 0);
            const ev: []const ivstevents.Event = if (b == 0)
                &.{note_on}
            else if (b + 2 == blocks)
                &.{note_off}
            else
                &.{};
            pl.processInstrument(&buf, block_frames, ev, host_time);
            var blk_peak: f32 = 0;
            for (buf) |v| {
                const a = @abs(v);
                if (a > blk_peak) blk_peak = a;
                sum += @as(f64, v) * v;
            }
            if (blk_peak > peak) peak = blk_peak;
            total += block_frames;
            if (b < 3 or b % 20 == 0) std.debug.print("  块 {d:3} 峰值 {d:.4}\n", .{ b, blk_peak });
        }
        const rms = @sqrt(sum / @as(f64, @floatFromInt(total * 2)));
        std.debug.print("\n乐器发声：峰值 {d:.4} · RMS {d:.4} → {s}\n", .{
            peak, rms,
            if (peak > 1e-4) "✅ 有声" else "❌ 无声",
        });
        return;
    }

    const frames: u32 = 4096; // 适配 max_block
    var buf: [4096 * 2]f32 = undefined;
    var i: usize = 0;
    while (i < frames) : (i += 1) {
        const v = 0.5 * @sin(2.0 * std.math.pi * 440.0 * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(sr_u)));
        buf[i * 2] = v;
        buf[i * 2 + 1] = v;
    }
    var in_sum: f64 = 0;
    for (buf) |s| in_sum += @as(f64, s) * s;
    pl.process(&buf, frames);
    var out_sum: f64 = 0;
    for (buf) |s| out_sum += @as(f64, s) * s;
    const inn = @sqrt(in_sum / @as(f64, @floatFromInt(frames * 2)));
    const out = @sqrt(out_sum / @as(f64, @floatFromInt(frames * 2)));
    std.debug.print("输入 RMS {d:.4} → 输出 RMS {d:.4}（比值 {d:.3}）\n", .{ inn, out, if (inn > 0) out / inn else 0 });
    // 总线报告（多输出 VSTi 支持验证：模式 + 每总线能量）
    if (pl.out_bus_count > 1) {
        std.debug.print("多输出模式：{d} 总线激活（求和混音）\n", .{pl.out_bus_count});
        var b: usize = 0;
        while (b < pl.out_bus_count) : (b += 1) {
            const ch: usize = pl.out_chan_counts[b];
            var s: f64 = 0;
            var c: usize = 0;
            while (c < ch) : (c += 1) {
                const ptr = pl.out_ptrs[b][c];
                var k: usize = 0;
                while (k < frames) : (k += 1) s += @as(f64, ptr[k]) * ptr[k];
            }
            std.debug.print("  总线 {d}：{d} 通道 RMS {d:.5}\n", .{ b, ch, @sqrt(s / @as(f64, @floatFromInt(frames * ch))) });
        }
    } else {
        std.debug.print("单输出总线\n", .{});
    }
}

/// 编辑器接口冒烟：加载 → openEditor → 泵消息 N 秒 → destroyEditor。
/// （窗口会真实弹出；期间可交互测试；无 GUI 会话也能验证协议调用不崩）
fn editorSmoke(alloc: std.mem.Allocator, path: []const u8, secs: u32) void {
    const pz = alloc.dupeSentinel(u8, path, 0) catch return;
    defer alloc.free(pz);

    // 乐器优先（Dexed/Vital 都是乐器），失败再按效果器试——CLI 冒烟不想让用户先想清楚角色
    const pl = host.loadPlugin(alloc, pz, 48000, 4096, .instrument) catch blk: {
        break :blk host.loadEffect(alloc, pz, 48000, 4096) catch |e| {
            std.debug.print("加载失败（乐器/效果器都不行）：{s}\n", .{@errorName(e)});
            return;
        };
    };
    defer host.unloadPlugin(alloc, pl);
    // 先跑一小块音频（真实宿主里音频一直在跑；某些插件的 UI 依赖处理已开始）
    {
        var warm: [512 * 2]f32 = @splat(0);
        pl.process(&warm, 512);
    }
    // 诊断用：SAWDUST_EDITOR_WRAP=1 时先建一个"包装父窗口"，把编辑器嵌进去
    // （复现主程序里的"嵌进宿主窗口"场景；null = 顶层窗口）
    var wrap: ?*anyopaque = null;
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .macos) {
        if (std.c.getenv("SAWDUST_EDITOR_WRAP") != null) {
            wrap = @import("vst_editor_x11.zig").create(null, "Sawdust - 包装窗口", 1000, 800);
            if (wrap) |w| @import("vst_editor_x11.zig").show(w);
        }
    }
    switch (pl.openEditor(wrap)) {
        .opened => std.debug.print("编辑器已打开（{s}，{d}×{d}）— 泵消息 {d} 秒，期间可交互测试…\n", .{
            pl.name(), pl.editor_w, pl.editor_h, secs,
        }),
        .no_editor => {
            std.debug.print("此插件没有编辑器界面\n", .{});
            return;
        },
        .failed => {
            std.debug.print("编辑器创建失败\n", .{});
            return;
        },
    }
    if (comptime builtin.os.tag == .windows) {
        var msg: MSG = undefined;
        var n: usize = 0;
        const steps: usize = @as(usize, secs) * 200; // 200 × 5ms = 1s
        while (n < steps) : (n += 1) {
            if (!pl.editorOpen()) break; // 用户点右上角 X 关闭了编辑器：立即结束等待
            while (PeekMessageW(&msg, null, 0, 0, 1) != 0) { // PM_REMOVE
                _ = TranslateMessage(&msg);
                _ = DispatchMessageW(&msg);
            }
            Sleep(5);
        }
    } else {
        // X11：先定位并 map（顶层窗口就放在 (80,80)），然后每帧抽干事件
        pl.syncEditorRect(80, 80);
        const io = @import("port_io.zig").blocking();
        var n: usize = 0;
        const steps: usize = @as(usize, secs) * 60; // ≈60fps
        var edits_total: usize = 0;
        var ev_total: usize = 0;
        var base_state: host.StateBlobs = .{};
        // **静置期**：插件开窗/初始化时会自己发一堆 setParamNormalized（默认值 0.5 那类），
        // 那不是"用户改动"。先空转 drain 掉，再开始计数，否则会把初始化误判成"能点"。
        {
            const settle_steps: usize = 90; // ≈1.5s
            var k: usize = 0;
            while (k < settle_steps) : (k += 1) {
                _ = host.pumpEditorEvents();
                var junk: [32]host.ParamEdit = undefined;
                _ = pl.drainEditorEdits(&junk);
                std.Io.sleep(io, .fromNanoseconds(16 * std.time.ns_per_ms), .awake) catch {};
            }
            std.debug.print("静置完成，开始计数（此后收到的参数编辑才算用户操作）\n", .{});
            base_state = pl.captureState(alloc);
        }
        var log_budget: usize = 12; // 只打前 12 条，免得刷屏
        while (n < steps) : (n += 1) {
            ev_total += host.pumpEditorEvents();
            // 插件 GUI 上改参数 → 会回调我们的 IComponentHandler → 这里能"看到"输入是否到达
            var edits: [32]host.ParamEdit = undefined;
            const ne = pl.drainEditorEdits(&edits);
            if (ne > 0) {
                edits_total += ne;
                if (log_budget > 0) {
                    log_budget -= 1;
                    std.debug.print("GUI 参数编辑：id={d} → {d:.4}\n", .{ edits[0].id, edits[0].value });
                }
            }
            std.Io.sleep(io, .fromNanoseconds(16 * std.time.ns_per_ms), .awake) catch {};
        }
        // **状态快照对比**：不依赖 IComponentHandler 手势——凡"界面真的改到参数"都算数
        const now_state = pl.captureState(alloc);
        const state_changed = !std.mem.eql(u8, base_state.comp, now_state.comp) or
            !std.mem.eql(u8, base_state.ctrl, now_state.ctrl);
        std.debug.print("本次共收到 {d} 条 GUI 参数编辑事件；容器收到 {d} 个 X 事件；插件状态是否变化：{s}\n", .{
            edits_total, ev_total,
            if (state_changed) "**变了 ✅（界面确实改到了插件）**" else "没变 ❌",
        });
        var ns = now_state;
        ns.deinit(alloc);
        var bs = base_state;
        bs.deinit(alloc);
    }
    pl.destroyEditor();
    std.debug.print("编辑器已关闭（removed → 销毁窗口）— OK\n", .{});
}

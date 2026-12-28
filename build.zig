const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
    // 安卓后端：**opt-in**。不传 `-Dandroid` 时下面整段都不走——桌面 exe 的
    // 配置、产物、链接的系统库跟以前一个字节都不差，`zig build` / `zig build test`
    // 的行为完全不变。只有 `zig build -Dandroid` 才会去编 `libmain.so`。
    //
    // 两个选项都在这里注册（而不是只写在 buildAndroid 里），`zig build --help` 才看得见。
    const ndk_opt = b.option([]const u8, "ndk", "NDK 根目录（配合 -Dandroid 使用，必填）");
    if (b.option(bool, "android", "构建安卓后端（libmain.so）而不是桌面可执行文件") orelse false) {
        buildAndroid(b, ndk_opt);
        return;
    }
    // **目标 CPU 默认 baseline**（x86-64 只用最老的 SSE2）。
    //
    // 为什么：`zig build` 不指定 CPU 时 Zig 是按**本机**编的（会带上 AVX/AVX2 等
    // 本机专有指令集），那样的包换到稍老的电脑上会直接 **Illegal instruction** 崩掉。
    // 本项目的发布包必须**开箱即用**，所以默认就锁到最保守的 baseline——
    // Debug / ReleaseFast 一视同仁，你日常跑的就是你要发的东西。
    //
    // 想在本机嗅性能（启用 AVX/AVX2）就自己显式传参，CLI 优先于这里的默认值：
    //   zig build -Doptimize=ReleaseFast -Dcpu=native        // 本机全部特性
    //   zig build -Doptimize=ReleaseFast -Dcpu=x86_64_v3     // 只要 AVX2 那一档（~2013 年后的 CPU）
    // ⚠ 这样编出来的二进制**不能分发**：老 CPU 上会崩。我们**不发布性能版**。
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_model = .baseline },
    });
    const optimize = b.standardOptimizeOption(.{});
    // 调试构建（默认 `zig build run` = Debug）**不 strip**：否则 SafeAllocator 的泄漏报告
    // 与 panic 栈都只剩“Cannot print stack trace: stack tracing is disabled”，
    // 没任何可诊断信息（实测：退出时两条 1MB/280KB 泄漏无从下手）。
    // 发布构建（ReleaseFast/Small/Safe）仍默认 strip。
    const strip = b.option(bool, "strip", "Strip debug info (default: off for Debug, on otherwise)") orelse (optimize != .debug);

    const exe = b.addExecutable(.{
        .name = "Sawdust",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .link_libc = true,
        }),
    });

    // ── 第三方库（手动引入，不用包管理器）──
    // stb_truetype：单头文件，字形光栅化
    exe.root_module.addIncludePath(b.path("libs/stb"));
    exe.root_module.addCSourceFile(.{
        .file = b.path("libs/stb/stb_impl.c"),
        .flags = &.{"-std=c99"},
    });
    // miniaudio：单头文件，跨平台音频 I/O
    exe.root_module.addIncludePath(b.path("libs/miniaudio"));
    exe.root_module.addCSourceFile(.{
        .file = b.path("libs/miniaudio/miniaudio_impl.c"),
        .flags = &.{"-std=c99"},
    });
    // stb_vorbis：Ogg Vorbis 解码（公有领域）。**单独一个 TU**——它的实现段定义了一批短宏
    // （`TRUE`/`FALSE`/`MALLOC`…），跟 miniaudio 放同一个 TU 会污染 windows.h 等系统头。
    // miniaudio 那边只需 header-only 声明（见 `libs/miniaudio/miniaudio_impl.c`）。
    exe.root_module.addCSourceFile(.{
        .file = b.path("libs/stb/stb_vorbis_impl.c"),
        .flags = &.{"-std=c99"},
    });

    // Windows 系统库（窗口 + GDI 软件渲染 + 文件对话框 + shell（文件夹选择／插件管理）
    // + miniaudio 的 WASAPI 后端）
    if (target.result.os.tag == .windows) {
        for ([_][]const u8{ "user32", "gdi32", "kernel32", "ole32", "uuid", "winmm", "comdlg32", "shell32" }) |lib| {
            exe.root_module.linkSystemLibrary(lib, .{});
        }
        // **GUI 子系统**：双击 exe 不再弹控制台黑框。CLI 自举模式（`--vst-scan`）
        // 从终端启动时会接上父控制台（见 `vstscan.attachParentConsole`），
        // 被 GUI spawn 的扫描 worker 则静默无窗口。
        exe.subsystem = .windows;
        // 图标资源：Zig 自带 `zig rc`，把 `src/assets/Sawdust.ico` 直接编进 PE。
        exe.root_module.addWin32ResourceFile(.{
            .file = b.path("src/assets/Sawdust.rc"),
            .include_paths = &.{b.path("src/assets")},
        });
    }

    // Linux 系统库：X11 窗口后端（`src/window_x11.zig`）。
    // miniaudio 的 ALSA/PulseAudio 后端是**运行时 dlopen**，无需链接。
    if (target.result.os.tag == .linux) {
        for ([_][]const u8{ "X11", "Xext" }) |lib| {
            exe.root_module.linkSystemLibrary(lib, .{});
        }
    }

    // macOS 系统库：Cocoa 窗口后端（`src/window_macos.zig`）。
    // objc 运行时 + AppKit（NSWindow/NSEvent/NSPasteboard）+ CoreGraphics（CGImage 上屏）。
    // miniaudio 的 CoreAudio 后端是系统内置，无需额外链接。
    if (target.result.os.tag == .macos) {
        // 交叉编译（如 x86_64 主机产 aarch64 / universal）时 Zig 不会自动定位 SDK；
        // 传 `-Dmacos-sdk=<sdk 路径>` 显式补上 framework 与系统库搜索路径（本机构建可省略）。
        if (b.option([]const u8, "macos-sdk", "macOS SDK root for cross-compiling")) |sdk| {
            exe.root_module.addFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) });
            exe.root_module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
        }
        exe.root_module.linkSystemLibrary("objc", .{});
        exe.root_module.linkFramework("Foundation", .{});
        exe.root_module.linkFramework("AppKit", .{});
        exe.root_module.linkFramework("CoreGraphics", .{});
    }

    b.installArtifact(exe);
    // VST3 绑定：**直接建模块**（不跑 submodule 的 build.zig）——
    // 1) 构建全程不碰网络；2) submodule 的 build.zig 仍在用 0.16 构建 API（0.17 里
    //    `getInstallPath` 等已移除），而我们只需要它的两个源码模块。
    const vst3_core_mod = b.createModule(.{
        .root_source_file = b.path("libs/zig-vst3/zig-vst3-plugin/src/core.zig"),
        .target = target,
        .optimize = optimize,
    });
    const vst3_mod = b.createModule(.{
        .root_source_file = b.path("libs/zig-vst3/zig-vst3/src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    vst3_mod.addImport("zig-vst3-plugin-core", vst3_core_mod);
    exe.root_module.addImport("zig_vst3", vst3_mod);

    // VST3 探测/扫描工具已**并入主程序**（`Sawdust.exe --vst-scan …` 同二进制自举；
    // 插件扫描以独立进程运行自身 = 保留坏插件崩溃隔离）；不再单独构建 vstscan.exe。

    const run_step = b.step("run", "Run Sawdust");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    // 0.17：`--` 之后的透传参数统一由 Run 步骤自己添加（`b.args` 已移除）
    run_cmd.addPassthruArgs();

    const exe_tests = b.addTest(.{ .root_module = exe.root_module });
    const run_exe_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run tests");
    // 测试夹具：示例 VST3 插件（**只给单元测试用**）。直接从子模块源码编译，
    // 不跑它的 build.zig；装到 zig-out/bin，与测试里写死的路径一致
    //→ `zig build test` / `zig build` 一条命令就够，干净 clone 也不会缺夹具。
    if (target.result.os.tag == .windows) {
        for ([_][]const u8{ "sine_synth", "gain" }) |fname| {
            const fixture = b.addLibrary(.{
                .name = b.fmt("zig_vst3_{s}", .{fname}),
                .linkage = .dynamic,
                .root_module = b.createModule(.{
                    .root_source_file = b.path(b.fmt("libs/zig-vst3/zig-vst3/src/{s}_plugin.zig", .{fname})),
                    .target = target,
                    .optimize = optimize,
                }),
            });
            fixture.root_module.addImport("zig-vst3", vst3_mod);
            fixture.root_module.addImport("zig-vst3-plugin-core", vst3_core_mod);
            const inst = b.addInstallFileWithDir(fixture.getEmittedBin(), .bin, b.fmt("zig_vst3_{s}.dll", .{fname}));
            // 只挂在 test 上：`zig build run` 不该为跑测试而多编两个 DLL
            test_step.dependOn(&inst.step);
        }
    }
    test_step.dependOn(&run_exe_tests.step);
}

/// 安卓后端：产出 `libmain.so`，也就是 APK 里 `lib/arm64-v8a/` 下面那一份。
///
/// 跟桌面构建只差三处：交叉目标、NDK sysroot 里的系统库、以及**不链 zig-vst3**
/// （安卓上没有 VST3 宿主环境，走 `src/vst_stub.zig` 那套空实现，接口签名与真库一致）。
fn buildAndroid(b: *std.Build, ndk_opt: ?[]const u8) void {
    const host = switch (builtin.os.tag) {
        .linux => "linux-x86_64",
        .macos => "darwin-x86_64",
        .windows => "windows-x86_64",
        else => @panic("安卓构建只在 linux / macos / windows 主机上验过"),
    };
    // NDK 只作为**本机工具链**存在（不联网、不拉包，符合"离线可构建"），必须显式传：
    //   zig build -Dandroid -Dndk=/path/to/android-ndk
    const ndk_root = ndk_opt orelse @panic("请传 -Dndk=<NDK 根目录>");
    const sysroot = b.pathJoin(&.{ ndk_root, "toolchains", "llvm", "prebuilt", host, "sysroot" });

    const optimize = b.standardOptimizeOption(.{});
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .linux,
        .abi = .android,
        .android_api_level = 26,
    });

    const lib = b.addLibrary(.{
        .name = "main",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main_android.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .strip = true,
        }),
    });
    // libc 描述在构建期按 -Dndk 动态生成（仓库里不提交任何机器上的绝对路径）；
    // 头文件路径都由传入的 NDK 根目录拼出来，换机器/换 NDK 路径都不用改仓库。
    const wf = b.addWriteFiles();
    const libc_file = wf.add("libc_android.txt", b.fmt(
        \\include_dir={s}/usr/include
        \\sys_include_dir={s}/usr/include/aarch64-linux-android
        \\cc_dir={s}/usr/lib/aarch64-linux-android/26
        \\crt_dir={s}/usr/lib/aarch64-linux-android/26
        \\msvc_lib_dir=
        \\kernel32_lib_dir=
        \\darwin_sdk_dir=
        \\
    , .{ sysroot, sysroot, sysroot, sysroot }));
    lib.setLibCFile(libc_file);

    // 第三方：跟桌面同一份源码、同一个 TU 划分，不额外引入任何东西
    lib.root_module.addIncludePath(b.path("libs/stb"));
    lib.root_module.addCSourceFile(.{
        .file = b.path("libs/stb/stb_impl.c"),
        .flags = &.{"-std=c99"},
    });
    lib.root_module.addIncludePath(b.path("libs/miniaudio"));
    lib.root_module.addCSourceFile(.{
        .file = b.path("libs/miniaudio/miniaudio_impl.c"),
        .flags = &.{"-std=c99"},
    });
    lib.root_module.addCSourceFile(.{
        .file = b.path("libs/stb/stb_vorbis_impl.c"),
        .flags = &.{"-std=c99"},
    });

    // aaio（API 26+）与 OpenSL ES：miniaudio 在安卓上就走这两个输出后端
    lib.root_module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sysroot, "usr", "lib", "aarch64-linux-android", "26" }) });
    for ([_][]const u8{ "android", "log", "aaudio", "OpenSLES" }) |name| {
        lib.root_module.linkSystemLibrary(name, .{});
    }

    // 直接装成打包脚本要的目录结构，省得再手工搬一次
    const install = b.addInstallFileWithDir(lib.getEmittedBin(), .{ .custom = "apk/lib/arm64-v8a" }, "libmain.so");
    b.getInstallStep().dependOn(&install.step);
}

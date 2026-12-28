# 第三方组件与许可证

除下表所列第三方组件外，Sawdust 自身的代码以 **Apache-2.0** 发布（全文见 [`LICENSE`](LICENSE)，版权与贡献者声明见 [`NOTICE`](NOTICE)）。
各第三方组件的许可证原文在 [`LICENSES/`](LICENSES/) 下。

| 组件 | 版本 / 来源 | 许可证 | 版权声明 | 覆盖路径 | 备注 |
|---|---|---|---|---|---|
| miniaudio | v0.11.25 · <https://github.com/mackron/miniaudio> | Public Domain (Unlicense) 或 MIT-0（二选一） | Copyright 2026 David Reid | `libs/miniaudio/**`；`src/c/miniaudio_win.zig`、`src/c/miniaudio_linux.zig` | 绑定由 `zig translate-c` 生成 |
| stb_truetype | v1.26 · <https://github.com/nothings/stb> | MIT 或 Public Domain（二选一） | Copyright (c) 2017 Sean Barrett | `libs/stb/stb_truetype.h`；`src/c/stb_truetype.zig` | 绑定由 `zig translate-c` 生成 |
| zig-vst3 | submodule `libs/zig-vst3` @ `2c4f39d`（joshburgess/zig-vst3 0.2.1+2，本项目 fork） | MIT | Copyright (c) 2026 Josh Burgess | `libs/zig-vst3/**` | 本项目 fork（submodule） |
| VST3 SDK | v3.8.0 build 66 · <https://github.com/steinbergmedia/vst3sdk> | MIT（2025 起） | Copyright (c) 2025 Steinberg Media Technologies GmbH | `src/vst_host.zig` 中的 VST3 接口 / ABI 声明（对齐 SDK）；`src/vst_stub.zig`（安卓端空实现，接口声明沿用同一范围） | 使用 VST 商标 / Logo 另须遵守 Steinberg 的商标指引 |
| Android NDK 头声明（AOSP） | NDK r27c · <https://developer.android.com/ndk> | Apache-2.0 | Copyright (C) 2005-2024 The Android Open Source Project | `src/c/android_activity.zig` | 仅手写保留实际用到的 NDK API 声明（native_activity / native_window / input / keycodes / configuration / asset_manager），未复制头文件全文；不含 bionic libc（BSD-3-Clause）声明 |

许可证原文：[`LICENSES/miniaudio.txt`](LICENSES/miniaudio.txt)、[`LICENSES/stb.txt`](LICENSES/stb.txt)、
[`LICENSES/zig-vst3.txt`](LICENSES/zig-vst3.txt)、[`LICENSES/vst3-sdk.txt`](LICENSES/vst3-sdk.txt)、
[`LICENSES/android-ndk.txt`](LICENSES/android-ndk.txt)。

## 维护规则

- 第三方组件**只收 Public Domain（含 CC0 / MIT-0）、MIT 与 Apache-2.0**（见 [`contributing.md`](contributing.md) §0）。
  额外库能不用就不用；确需引入先开 issue 讨论。
- 新增第三方组件时必须：把其许可证原文放进 `LICENSES/`；在本表登记（组件、版本/来源、许可证、版权行、覆盖路径、是否修改）；
  上游有 `NOTICE` 的，把 attribution notices **原样**追加到根 [`NOTICE`](NOTICE) 的第三方区（用分割线隔开，标明组件名与来源 URL，不改写原文）；
  并同步更新程序「帮助 → 关于」页的第三方表（`src/view_help.zig`）。
- 修改了第三方文件时，在「备注」列写「已修改」；若修改的是 Apache-2.0 文件，还要在该文件头加简短修改声明（Apache-2.0 §4(b)）。
- 发布二进制时，确保用户可获得上述版权、许可与 `NOTICE` 声明（当前关于页列组件 / 版权 / 链接，全文见本仓库 `LICENSES/`）。

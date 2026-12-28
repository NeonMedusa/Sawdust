# Android 支持（原生 Activity，无 Java 层）

> 状态：可用的 alpha（跟随上游 V38，`versionCode=3800` / `versionName=38.0.0（安卓触屏版）`）。
> 产物是单个 `libmain.so`，由外部打包脚本套上 `AndroidManifest.xml`（及桌面图标资源）后组成 APK 安装。

## 版本策略

- Android 端**跟随上游主版本**：上游 `V38`（`build.zig.zon` 为 `38.0.0`）对应安卓版 `V38（安卓触屏版）`；
  发版时 `AndroidManifest.xml` 的 `versionCode = 主版本 × 100`（如 3800）、`versionName = 38.0.0（安卓触屏版）`，
  与 `src/app.zig` 的 `app_version` 一起改。桌面的 `app_version` 仍显示上游的 `V38`，不受影响。

## 目标与取舍

- **不引 Java / Kotlin / Gradle**：入口是 `android.app.NativeActivity`（`android:hasCode="false"`），
  平台层用 Zig 直接调 NDK 的 native API（ANativeActivity / ANativeWindow / AInputQueue / AAudio / OpenSLES）。
- **构建期零网络**：NDK 只当本机工具链用（`-Dndk=<路径>` 显式传入），不拉包、不跑子项目 build.zig。
  libc 描述文件由 `build.zig` 按 `-Dndk` 在构建期动态生成（仓库里不提交任何绝对路径）。
- **桌面构建不受影响**：`-Dandroid` 是 opt-in。不传时 `build.zig` 走的还是原来那条路，
  桌面可执行文件的配置/产物与上游一致；所有安卓专属行为都包在 `builtin.abi.isAndroid()` 里
  （启动动画、长按右键、空轨道删除确认、删除确认里的「撤销」提示等都只在安卓生效）。
- **不新增第三方库**：`src/c/android_activity.zig` 是**手写的最小 NDK API 声明**（只含实际用到的
  native_activity / native_window / input / keycodes / configuration / asset_manager 类型声明，
  来源为 Android NDK r27c 的 AOSP Apache-2.0 头文件，已登记到 `THIRD_PARTY.md` / `LICENSES/android-ndk.txt`；
  **不含** bionic libc 的 BSD-3-Clause 声明）。VST3 宿主在安卓上走 `src/vst_stub.zig` 空实现
  （接口声明沿用项目已有的 VST3 SDK MIT 范围，已登记到 `THIRD_PARTY.md`），`zig-vst3` 只在非安卓目标链接。

## 文件

| 文件 | 职责 |
|---|---|
| `src/main_android.zig` | `ANativeActivity_onCreate` 入口、回调表、用 `AConfiguration` 读屏幕密度、应用线程 |
| `src/window_android.zig` | `window.Window` 的安卓实现：NativeActivity + ANativeWindow + 触摸输入 → `window_types.Event` |
| `src/android_data.zig` | 把 `NativeActivity.internalDataPath` 传给 `main.zig` 当数据根目录 |
| `src/vst_stub.zig` | `vst_host` 的空实现（接口签名与真库一致，什么都不做） |
| `src/c/android_activity.zig` | 手写的最小 NDK API 声明（Apache-2.0，AOSP 头文件，见上） |
| `src/zh.zig` | 中文界面字典（英文原文 → 中文），挂在 `Font.draw/measure` 入口，**只在安卓端启用** |
| `android/AndroidManifest.xml` | 打包用的清单（`hasCode="false"`、`NativeActivity`、横屏、minSdk 26 / targetSdk 34） |

启动动画图标直接复用上游 `src/assets/Sawdust-Icon-128.rgba`；Android 桌面图标（mipmap）在打包机上由
上游 `src/assets/Sawdust-Icon.png` 生成，不在仓库里重复提交图标资产。

## 构建与打包

```bash
# 1) 编 libmain.so → zig-out/apk/lib/arm64-v8a/libmain.so
zig build -Dandroid -Dndk=/path/to/android-ndk-r27c -Doptimize=ReleaseFast

# 2) 组包（aapt2 / zipalign / apksigner 属于「打包机」上的工具，不在仓库构建里）
aapt2 link -I android.jar --manifest android/AndroidManifest.xml \
      -o base.apk res.zip --min-sdk-version 26 --target-sdk-version 34
zip -0 base.apk lib/arm64-v8a/libmain.so && zipalign -p 4 base.apk aligned.apk
apksigner sign --ks ... --out Sawdust.apk aligned.apk
```

- 只要机器上有对应系统的主机预构建目录（`toolchains/llvm/prebuilt/<host>/sysroot`），
  `-Dndk` 指到任意路径/任意机器上的 NDK r27c 都能编；仓库内没有写死的 NDK 路径。
- 仓库与 APK 均不内置音色库或字体：字体用安卓系统自带的 `NotoSansCJK` 等中文字体
  （找不到时可在设置里自选字体文件），音色库由用户自选 `.sf2` 或使用内置合成器。
- 体积：`libmain.so` 约 4MB（已 strip）。

## 触屏适配要点（都在 `isAndroid()` 分支里）

- **手势**：单指 = 鼠标；移动超过 22 物理像素才算拖动（否则轻点）；静止 480ms = 长按 →
  合成一次右键（钢琴窗、步进音序器里长按不转右键）。双指捏合 → 滚轮（带 ctrl 语义），
  捏合期间和结束后剩下的那根手指在全部抬起前一律忽略（不产生误触/误拖动）。
- **右键保护**：触屏长按合成的右键带 `touch_long` 标记；下游「右键擦除/右键删除」看到
  `ui.mouse_right_long` 时跳过，避免长按一下就把片段/音符删了。
- **滑块**：`touch_mode` 下点哪跳哪（桌面保持原版「按下锚定、拖动才改」）。
- **返回键**：`AInputQueue_finishEvent(q,e,1)` 标成已处理 → 系统不 finish；进主循环逐层返回：
  模态框 → 音序器 → 钢琴窗 → 机架/调音台 → 退出确认框。
- **生命周期**：
  - `onPause/onResume` → 置暂停标志；主循环最前面拦住：**只在刚切后台时落一次盘**
    （`<data>/autosave.saw` + `<data>/ui_state.txt`），然后纯睡眠不画帧。
  - surface / 输入队列销毁重建后，主循环读的是全局 `g_native` / `g_queue`（回调只更新全局；
    `main.zig` 里的 `win` 是主线程 init 出的第二个实例，自己那份字段会悬垂）。
  - 切后台再回来不会再锁已释放的 ANativeWindow；窗口尺寸变化（分屏/折叠屏）走
    `setWindowSize` 置脏标志，主循环下一帧按新尺寸重排画布。
- **自动存档**：正式存盘 / 打开别的工程 / 新建 / 主动退出 / 用户选「不保存」退出 → 删掉
  `autosave.saw`；启动时若存在则恢复并标脏、清掉工程路径（点保存会弹另存，不会写回
  `autosave.saw`），恢复成功时清掉 `pending_open`（否则「启动打开上次工程」会把刚恢复的盖掉）。
- **中文**：`src/zh.zig` 静态字典只在安卓端生效；桌面端界面保持原版英文。
- **关于页**：沿用上游 Apache-2.0 + 版权行；安卓端额外列出 Android NDK 声明（Apache-2.0，
  `about_items[].android_only`）。
- **启动动画**：只在安卓端播放（桌面初始即 `splash_done = true`，与上游一致）。

## 已知限制

- 没有 VST3 / 外部插件；SF2 与内置合成器可用。
- **录音输入不可用**：上游 V38 已合入录音分支（桌面端支持录音输入、实时监听、多通道轨），
  但 Android 端目前只接了音频**输出**（AAudio / OpenSL ES），还没有接 AAudio 输入采集与麦克风权限，
  所以安卓上录音/输入监听不可用；后续要接需另加 `android.permission.RECORD_AUDIO` 与输入流。
- 需要系统 WebView 以外的任何东西吗？不需要——全部自绘，无 Java。
- `zig build test` 在 Linux 上有 3 条与平台相关的既有失败（Windows 盘符路径、字体夹具、ogg 夹具），
  上游 main 在 Linux 上同样失败，与本分支无关；本分支改动在 Windows/macOS 下交给 CI 验证。

# Android 支持（原生 Activity，无 Java 层）

> 状态：可用的 alpha（v0.52，基于 V36 代码）。产物是单个 `libmain.so`，由外部打包脚本套上
> `AndroidManifest.xml` 与 assets 后组成 APK 安装。

## 目标与取舍

- **不引 Java / Kotlin / Gradle**：入口是 `android.app.NativeActivity`（`android:hasCode="false"`），
  平台层用 Zig 直接调 NDK 的 native API（ANativeActivity / ANativeWindow / AInputQueue / AAudio / OpenSLES）。
- **构建期零网络**：NDK 只当本机工具链用（`-Dndk=<路径>` 显式传入），不拉包、不跑子项目 build.zig。
  libc 用仓库里的手写描述 `android/libc_android.txt`（只声明安卓用到的那部分头与符号）。
- **桌面构建不受影响**：`-Dandroid` 是 opt-in。不传时 `build.zig` 走的还是原来那条路，
  桌面可执行文件的配置/产物与上游一致；所有安卓专属行为都包在 `builtin.abi.isAndroid()` 里。
- **不新增第三方库**：`src/c/android_activity.zig` 是从 NDK 系统头 `zig translate-c` 预生成的绑定
  （同 `src/c/miniaudio_*.zig` 的入库方式）；VST3 宿主在安卓上走 `src/vst_stub.zig` 空实现
  （安卓没有 VST3 / COM 宿主环境），`zig-vst3` 只在非安卓目标链接。

## 文件

| 文件 | 职责 |
|---|---|
| `src/main_android.zig` | `ANativeActivity_onCreate` 入口、回调表、用 `AConfiguration` 读屏幕密度、应用线程 |
| `src/window_android.zig` | `window.Window` 的安卓实现：NativeActivity + ANativeWindow + 触摸输入 → `window_types.Event` |
| `src/android_assets.zig` | 从 APK assets 把内置 SF2 / 字体复制到应用私有目录；读 asset |
| `src/vst_stub.zig` | `vst_host` 的空实现（接口签名与真库一致，什么都不做） |
| `src/c/android_activity.zig` | NDK 头（android_native_activity / native_window / input / aconfiguration …）的预生成绑定 |
| `src/zh.zig` | 中文界面字典（英文原文 → 中文），挂在 `Font.draw/measure` 入口，**只在安卓端启用** |
| `android/AndroidManifest.xml` | 打包用的清单（`hasCode="false"`、`NativeActivity`、横屏、minSdk 26 / targetSdk 34） |
| `android/libc_android.txt` | 手写 libc 描述（给交叉编译用） |
| `src/assets/logo.rgba` | 启动动画用的图标像素（RGBA8 原始数据，由构建时 `@embedFile` 进 so） |

## 构建与打包

```bash
# 1) 编 libmain.so → zig-out/apk/lib/arm64-v8a/libmain.so
zig build -Dandroid -Dndk=/path/to/android-ndk-r27c -Doptimize=ReleaseFast

# 2) 组包（aapt2 / zipalign / apksigner 属于「打包机」上的工具，不在仓库构建里）
aapt2 link -I android.jar --manifest android/AndroidManifest.xml -A assets \
      -o base.apk res.zip --min-sdk-version 26 --target-sdk-version 34
zip -0 base.apk lib/arm64-v8a/libmain.so && zipalign -p 4 base.apk aligned.apk
apksigner sign --ks ... --out Sawdust.apk aligned.apk
```

- assets 目录结构（不进仓库，由打包时提供）：
  `assets/soundfonts/BuiltIn-GS.sf2`（可选，GeneralUser GS，30MB）、`assets/fonts/wqy.ttc`（可选，
  文泉驿微米黑）。两者都没有时也能跑：字体依次回退到 `NotoSansCJK` 等系统字体，SF2 走用户自选的音色库。
- 体积：`libmain.so` 约 4MB（已 strip）；完整包（带 SF2+字体）约 34MB，瘦包约 4MB。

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
- **关于页**：沿用上游 Apache-2.0 + 版权行；安卓包里额外内置的 GeneralUser GS / 文泉驿微米黑
  只在安卓端列出（`about_items[].android_only`）。

## 已知限制

- 没有 VST3 / 外部插件；SF2 与内置合成器可用。
- 需要系统 WebView 以外的任何东西吗？不需要——全部自绘，无 Java。
- 无录音输入（上游本身也没有）。
- `zig build test` 在 Linux 上有 3 条与平台相关的既有失败（Windows 盘符路径、字体夹具、ogg 夹具），
  上游 main 在 Linux 上同样失败，与本分支无关；本分支改动在 Windows 下未跑过测试（没有环境）。
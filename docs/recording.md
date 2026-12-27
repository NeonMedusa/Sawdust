# 录音（输入源 → 监听 → 录制）——设计文档

> 状态：**Step 1–7 已落地**（2026-12），分支 `feat/recording`（已 rebase 到 `main` `154116e`）。
> 相关：[`audio-output-export.md`](audio-output-export.md)（输出后端与设备）、
> [`save-format.md`](save-format.md)（字段登记纪律）、[`automation.md`](automation.md)（参数/自动化）、
> [`pitfalls.md`](pitfalls.md)（音频线程纪律）。

## 0. 范围

**做**：多通道录音（WASAPI **共享模式**起步）、干声落盘、可选监听、播放列表里随游标增长
的临时片段、落地为音频样式 + 片段、随工程保存输入源。

**不做（本轮）**：湿声录制/冻结（bounce）、循环叠录、录音偏移补偿、输入增益、
MIDI 录制、ASIO、WDM-KS（后两者是**后端**话题，见 §10 Step 3）。

**为什么不做湿声录制**：湿文件回放若再走同一通道 → FX 叠两遍；且把当时的 FX 焊死、
开头是混响灌入、结尾没有尾音。干声文件 + `AudioStyle.channel = 录制通道` 回放时
自动变成湿声，**听感与录音时一致且可重调**——这不是折中，这就是标准模型。

## 1. 信号链（唯一权威图）

```
输入源(设备·端口) ─┬─► ① CaptureRing（录音干声：pre-FX / pre-fader / pre-mute）
                    └─[监听门]─► MonitorFifo ─► ② 通道混音（与乐器/片段相加）
                                      ─► FX 链 ─► 推子/声像 ─► 主通道
```

**六条不变量**（每条都要有回归测试或手工清单项）：

1. **录制 tap 在监听门之前** → 监听关掉时照样录（歌手场景）。
2. **录制 tap 在推子 / 静音 / 声像之前** → 推子拉小、通道静音都**不影响文件电平**
   （静音 = 听不到，不是不录）。
3. **监听走完整 FX 链**（湿声监听）；当前播放/采集拆流，监听经 `MonitorFifo` 缓冲后
   在 `renderSegment` 里混进通道（有目标填充延迟，不是“零额外延迟”）；以后可在同回调
   后端加 direct 快路径，见 §5.6。
4. **录制中的临时片段只显示、不发声**（否则会边录边放自己的回环）。
5. **干声文件 + `style.channel = 录制通道` + `gain = 1.0`** → 回放自动走同一条 FX 链。
6. **一路输入只服务一个通道**（同一 设备·端口 不能被两个通道同时选中，见 §7）。

## 2. 输入源（右区 UI）

位置：混音台右区、效果链**抬头之下**（`view_mixer.zig` `drawEffectPanel` 的分隔线之后），
视觉上就是"信号链的头部"。

```
┌ CH 1 · 减法合成器 ─────────────────┐
│ 输入源  ▸ 麦克风 (Realtek(R) Audio) · 输入 1    [✓监听] │  ← 新行
├────────────────────────────────────┤
│ [●] EQ                 混响 30%     │
│ [●] 延迟               混响 20%     │
│ + 效果器                            │
└────────────────────────────────────┘
```

- 折叠行显示当前选择，单击展开**浮层下拉**（同 SF2 乐器那行"点击切音色库"的手感；
  浮层必须走"浮窗外壳三件套"，不能被后面的视图盖住，点击穿透要吃掉）。
- 下拉内容：`无` + 按设备分组 → 端口：`输入 1` / `输入 1+2（立体声）`。
  只有一个设备时也**保留设备名**，否则分不清是哪台机器的"输入 1"。
- 默认 `无`。**选择随工程保存**（§8）；清空输入源只让通道回到“待输入源”，
  **保留**录音开关 / 监听开关意图，不自动关闭。
- 设备缺失（换机、拔掉）→ 显示 `输入源 ▸ 设备缺失（Realtek(R) Audio）`；
  可先保持 R/听 点亮（待设备恢复），但实际不录音不监听，选回设备后自动生效。
- **监听开关**放在这一行右侧（`[听]` 16×16 小方框，开着 = 主题高亮），**默认关**：
  不戴耳机也能选源 → 打开录音开关 → 直接录，不会外放啸叫；耳返/电吉他实时监听由用户自己点 `[听]`。
  - **三个开关/选择相互独立**：输入源、`[R]` 录音开关、`[听]` 监听开关都可以单独点亮/调整；
    `[R]` 和 `[听]` 无输入源也能先点亮（UI 用灰底+主题色边框表示“待输入源”），不选设备就不录不听。
  - `[听]` **不需要点亮 R**：只开监听就能听到输入（即使停止态、通道录音开关关着）；
    打开采集流的需求 = 有效通道 `capture.isSet() && (record_armed || capture.monitor)`。
  - **外放啸叫（声学正反馈，不是 bug）**：`[听]` 开着且设备已选时，输入以增益 1.0 混进通道
    （`audio.mixMonitorInto`）→ FX / 推子 → 主通道 → 扬声器 → 又被麦克风收进去。
    默认推子 0.75 = 0 dB（增益 1.0）、主音量也接近 1.0 → 环路增益在某频点 ≥ 1 就自激，
    听起来是又尖又刺耳的单一音调。所以默认关、点开时 Toast 提示
    「监听已开：外放扬声器会啸叫，请戴耳机；不用耳返就关掉 [听]，录音不受影响」；
    无输入源时只提示「监听已开：选择输入源后开始监听」，选上设备时再弹啸叫/延迟提醒。
    关 `[听]` 不影响录音（录制 tap 在监听门之前，不变量 1）；切独占模式只降延迟，不会消除啸叫。
  - **实现（Step 7 / 拆流后）**：UI 只改 `MixerChannel.capture.monitor`；每帧末 `App.syncMonitorRoutes`
    把「`monitor == true` **且有输入源**」的通道发布到音频参数 `Params.monitor_stream[ch]`（采集流 `StreamId`，
    -1 = 关）/ `monitor_port[ch]`（采集端口号；-1 = 关）/ `monitor_stereo[ch]`，并把相应流的 `monitor_enabled`
    发给引擎。路由数组随调音台通道容量动态增长（不再有固定 32 上限）。无输入源 → 不发布（待输入源）。
  - 采集走**独立的 capture-only `ma_device`**（`MiniaudioCapture`），回调（`onCaptureBlock`）写
    dry `CaptureRing`；仅当 `monitor_enabled` 时同时写 `MonitorFifo`（见 §5.6）。
    播放回调在 `renderSegment` 的 **step 2.7** 从 FIFO 读本段帧，按端口混进通道缓冲（`mixMonitorInto`），
    与乐器/片段相加后照常走 **通道 FX 链 → 推子/声像 → 主通道**。
  - 取端口语义与录制一致（`audio.mixMonitorInto` / `record.mixTake`）：单声道复制到左右，
    立体声取 `(port, port+1)`，越界钳到最后一（两）路。
  - 停止态也监听（`renderBlock` 的 `!playing` 分支同样走 `renderSegment`）——练琴/耳返不需要
    在播；导出中不混（`export_render`），监听关/无路由时 `MonitorFifo.discard()` 清旧数据。
  - 通道静音 / 推子拉小 → 监听听不到（监听走推子/静音），**但录制文件照样有内容**
    （录制 tap 在监听门之前、推子/静音之前——不变量 1、2）。
  - 待录 / 监听时设备一直在采（写环由 `pollRecording` 每帧排空，§5.5）→ 状态栏只显示
    `输入 <设备名> · 采 N.Ns`，不会出现「丢」；点 `●` 起录自然落在新的临时片段里。

## 3. 通道条：`[on/off][R]`

- `[R]` = **录音开关意图**：未点亮 = 灰底；有效（已选输入源）= 红底白字；
  无输入源但已点亮 = 灰底 + 红框/红字（待输入源，不拒绝点击）。
- 单击切换；无输入源也可点亮/熄灭（不会 Toast 拒绝）；真正录音时只统计
  `record_armed && capture.isSet() && 采集流已打开` 的通道，未就绪的跳过。
- **录音开关随工程保存**（`SavedCapture.record_enabled`）；全局工具栏 `●` 与录音会话仍是会话态，
  不进入存档——打开工程会恢复通道 R 开关，但不会自动开始录音。

## 4. 录音会话状态机

| 状态 | 进入条件 | 退出 | UI |
|---|---|---|---|
| `idle` | 启动 / 停录完成 | 全局 `●` 点亮 + 至少一个就绪录音通道 + 传输起播 → `recording` | 工具栏 `●` 熄灭 |
| `recording` | `●` 亮 + 有就绪通道 + 开始播放 | 见下方停录表 → `finalize` | 工具栏 `●` 实心红 + 已录时长；播放列表红色临时片段随游标增长 |
| `finalize` | 停录 | 落盘 + 建样式/片段 → `idle` | 短暂进度（大 take 走后台） |

**启动规则**：只在“`●` 已点亮 **且** 至少一个通道已就绪（R 开 + 设备已选 + 采集流打开） **且** 传输在播”时录。点 `●` 时：
- 没有任何通道打开 R 录音开关 → Toast 提示先打开录音开关；
- 有 R 意图但全部无输入源/设备打不开 → Toast 提示没有可用录音通道，不进入录音；
- **停止态**：只等待，等下次播放才开始（起点 = 静止游标）；
- **播放中**：**立刻开录**（用户拍板 2026-12），起点 = **当前播放头**
  （`recordAnchorStep` → `cursorStepFrac`，BPM 自动化下也准）。
  部分通道无输入源/设备打不开时只录就绪通道（未就绪的跳过）。

**录制中不回跳**（用户拍板 2026-12）：`tickPlaybackLoop` 在 `recording` 时**直接 return**——
循环区与“内容末尾自动循环”都不生效，播放头一直往前走，直到你停。

**停录触发（全部收敛到一处）**：

| 触发 | 说明 |
|---|---|
| 暂停 / 停止 | 常规 |
| 游标跳转 | 点时间轴、HOME、拖滚动条、跳小节… |
| SONG ↔ PAT 切换 | 播放域变了 |
| 换工程 / 新建工程 | 先落盘再切 |
| 输入设备被拔 / 打开失败 | 停 + 红色 Toast |
| 磁盘写失败 / 磁盘满 | 停 + 红色 Toast |
| 手动再点 `●` | **停录但继续播放**（不打断演奏） |

> **循环回跳不再是停录触发**：录制中根本不回跳（见上）。

> ✅ **落地情况（Step 1 已做）**：跳转**本来就有**统一入口 `App.jumpPlaybackCursor(step)`——
> 标尺拖动/单击（`jumpPlaybackCursorDrag`）、双击片段（`patCursorIntoClip`）、循环回跳
> （`tickPlaybackLoop`）、非无缝的模式切换都走它；`song_step` / `piano_step` 的其余赋值点
> 大多在**测试**里（初稿写的“26 / 23 处、没有统一入口”是误判）。所以停录钩子只需挂 **4 处**：
> `stopPlayback` / `togglePlayback`（暂停 + 起播）/ `jumpPlaybackCursor` / `seamlessSwitchPlayback`。
>
> ⚠ **必须排除**：`main.zig` 里“每帧跟随播放游标”的那次 `song_step` / `piano_step` 同步
> ——它不是跳转，绝不能挂停录钩子（否则一边录一边停）。

## 5. 时间、长度与片段

- 录制长度按**录制时的步进时钟**折算：`step = frames / sr * bpm/60 * U`（`U = 3840`）。
- **不对齐小节**：音频素材保留精确长度（与现有音频片段一致）。
- 落地片段：`Clip{ track, start = 录制起点, len = 折算步, audio_style = idx, audio_style >= 0 }`；
  音频片段的 `edges_trimmed` 恒 `false`，且**不参与** `pollClipAutoGrow` 的自动加长。
- **目标轨道**（用户拍板 2026-12，维护者方案）：**从上到下**（轨 0 起，与当前选中轨无关）
  找第一条「播放游标（录音起点）的右侧没有任何其他片段」的轨道——即该轨所有片段都结束于起点
  或更早（`c.start + c.len <= 起点` 才算空）；起点之后还有内容的轨（含跨过起点的片段、
  起点右侧的片段）都算占用。都不空 → 落到最下面一条之后的新轨（沿用既有 `track_headroom`
  自动生长）。实现：`App.pickRecordTrack(start, below)`。
- **多通道轨序**（用户拍板 2026-12）：通道号小的在靠上的轨，通道号大的依次往下——
  `beginRecordTake` 按通道号升序逐条调用 `pickRecordTrack(start, below)`，`below` = 上一条
  通道分到的轨（-1 = 从头找），后一条只从上一条的下方开始找 → 轨道严格递增且各自合格。
- **录音暂停泊游标**：`togglePlayback` 暂停落地后，把播放游标泊到本次落地片段的末尾（多通道取
  `max(start + len)`）。否则 `framesToSteps` 四舍五入 + 暂停时 `song_step` 取 `floor(play_step)`
  再叠加 UI/音频回调延迟，游标会停在片段末尾前几步；下次从该游标起录时上一轨被
  `clip.end > start` 判为占用，空工程连录就会在 track0 / track1 间来回跳。泊到末尾后起点恰好等于
  `clip.end`，同一轨可继续用。只改暂停路径；跳转 / 停止 / 模式切换各自的目标游标不受影响。
- 已知性质（**不是本轮 bug**）：改 BPM 或加 BPM 自动化后，音频片段按时间播放、音符按步进播放
  → 两者会错位。文档里写明，不修。

## 5.5 采集链路（Step 3 已落地，实现侧要点）

```
音频回调（duplex）──► CaptureRing.write（SPSC，只碰环 + 原子量）
                        └─ params.capture_seen / capture_head / capture_dropped
落盘线程（Step 4）──► CaptureRing.read（消费者独占 tail）
```

- **环容量 8 秒**（@当前采样率，首次开启采集时分配；关闭采集不释放）——
  所以 **Step 4 之前（没人读）必然“采 8 秒后全丢”**，那是预期现象，不是故障。
- **三个计数器分工**：`capture_seen` = 设备真送进来的（环满也照走，可用来判断“到底采了多久”）；
  `capture_head` = 真正写进环的；`capture_dropped` = 写不进去丢掉的。
  状态栏报 `采 N.Ns` 用 `seen`，`丢 N.Ns` 用 `dropped`——两个数分开才不会“录了 8 秒就卡住”。
- **溢出不改 `tail`**（那是消费者独占的，改它就是竞态）→ 写不下的帧计入 `capture_dropped`，
  状态栏会把它标红；`>0` 就是“落盘跟不上”，Step 4 必须提示而不是默默断带。
- **非录音态排空（Step 7 起）**：待录 / 实时监听时设备开着，但没有落盘线程来取环 →
  UI 帧末 `App.pollRecording` 调 `CaptureRing.discard()`（消费者侧把 `tail` 追到 `head`，
  不拷贝）。不排空的话 8 秒环满后写不下的帧会被计成“丢帧”，练琴监听时状态栏常驻红字
  「丢 N.Ns」纯属误报。录音中环的消费者是 `record.Recorder` 线程，此时**不能** discard；
  起录时 `Recorder.start` 会 `ring.reset()`，排空/丢弃的数据不会混进 take。
- **采集流与播放流拆开**：`Engine` 持 `playback-only` 的 `AudioSink` + 独立的 capture-only
  `MiniaudioCapture`。开关/改输入源只开关采集流，**不重建 playback sink**（修复 WASAPI 独占播放 +
  共享采集被塞进同一个 duplex 导致的爆音/欠载；独占仍只作用在输出）。只能在帧末做
  （`App.pollCaptureDevice`），采集打不开时只关闭采集（播放照常）并报错；换输出设备不再触碰采集流。
- **状态栏常显**：`输入 <设备名> · 采 N.Ns`（开着采集才显示）——这是“采集流到底建没建起来”的唯一可见证据，
  实机验证先看它。

## 5.6 低延迟与监听缓冲（Step 6 前置 + Step 6）

- **`AudioSink`（playback）**（`src/audio_sink.zig`）：`Engine` 只通过这一层碰播放设备——`init / start / stop / sampleRate /
  framesPlayed / state / info / deinit`。`MiniaudioSink`（`audio.zig`）是现有实现；`FakeSink` 契约测试不碰声卡。
  播放回调 `onSinkBlock` **只做 `renderBlock`**，不再等采集。
- **`MiniaudioCapture`（capture-only）**（`audio.zig`）：`ma_device_type_capture`，回调 `onCaptureBlock` 只写
  dry `CaptureRing`（及监听开时的 `MonitorFifo`）；与 playback sink 完全解耦。
- **`MonitorFifo`**（`src/monitor_fifo.zig`）：跨线程 SPSC 监听缓冲；capture 回调写、render 回调读。
  启动先预填 `target_frames`（设置页「监听缓冲」**1–100 ms**，默认 30ms，按当前采样率换算；高水位 = 2×目标），
  **水位的 target 自动不小于设备实际周期帧数**（取请求周期、输出实际周期、采集实际周期的最大值）：
  采集/播放按整周期整块回调，若高水位 `2×target` 小于周期，读侧每块会被裁成不足一整块→primed 复位→
  有规律的断续/爆音；因此监听缓冲请求低于周期时运行时会自动抬到周期（设置页显示提示）。
  读不足计 underrun 并重新预填；`available > high_frames` 丢最旧帧把延迟锁住；`discard()` 在监听关/无路由时清旧数据。
  设置页点“应用”热调水位（`Engine.setMonitorTargetMs` → `MonitorFifo.setWatermarks`），消费侧下一次 read 自动裁旧重预填；
  调小能降延迟但太小时容易欠载/爆音。录音干声不经过它。
- **监听缓冲设置**：`settings.json` 的 `monitor_buffer_ms`（1..100，默认 30；越界/非法回 30）；
  UI 在「延迟与缓冲」段用滑块（与 UI 缩放同风格），不重启，只影响实时监听；若请求值小于
  每周期帧数，滑块下方会显示“实际自动抬到周期”的提示（`Engine.monitorPeriodFrames()`）。
- **独占模式**（Windows WASAPI；`audio_pref.exclusive_supported`）：`config.playback.shareMode = exclusive`，
  只作用于**输出**（capture-only 流保持共享）；独占失败由 `startDeviceOn` 用共享重开并把原因存在
  `Engine.exclusiveFallback()`（设置页警示行/切换 toast 显示「独占不可用（原因）→ 已回退共享」）。
  ⚠ 独占播放与共享采集不再共用 duplex——这样播放回调不会因为采集周期/抖动而欠载爆音；
  若输入恰好是同一物理输出设备，独占输出下再开共享采集可能被驱动拒绝（按采集打开失败处理）。
- **每周期帧数**：`audio_pref.buffer_min/max = 32/2048`（设置页对数滑块 32–2048 + 「默认」回 0；
  手改 settings.json 小于 32 夹到 32、大于 2048 回 0），作为 `ma_device_config.periodSizeInFrames`
  同时传给 playback sink 与 capture 流（采集流在周期变化时自动重建）；JACK 周期由服务端决定，滑块禁用。
  共享模式下周期受引擎/PipeWire 混音周期限制，**实际值**以 `DeviceInfo` 为准。
- **实际延迟显示**：`Engine.outputInfo()` = `{ sample_rate, period_frames(= internalPeriodSizeInFrames),
  periods(= internalPeriods), exclusive(= playback.shareMode == exclusive) }`；缓冲 = `period_frames × periods` 帧，
  毫秒 = `audio_sink.bufferLatencyMs(frames, sr)`。请求周期与设备实际不相等时设置页给一行说明。
- **设置与生效**：`settings.json` 的 `audio_exclusive` / `audio_buffer_frames` / `monitor_buffer_ms`；同后端内改设备 / 独占 / 缓冲帧数
  **立即生效**（`Engine.switchPlaybackDevice(name, exclusive, buffer_frames)` 重开设备；失败连同原独占/缓冲请求回滚）；
  改后端仍需重启。
- **仍不做**：WDM-KS / ASIO 后端；按实测值自动补偿录音偏移（§0 已列）；插件延迟补偿（PDC）。

## 6. 文件与命名

- 目录：`<exe 同目录>/data/samples/`（代码里既有约定，见锚点表测试；**不要**发明 `recorded/`）。
- 命名：`<工程名>_<YYYYMMDD>_<HHMMSS>_<通道名>.wav`，例 `lulls_20261210_204512_CH1.wav`
  - 未保存工程 → `未命名工程`；
  - 工程名 / 通道名里的 `\ / : * ? " < > |` 与控制字符 → `_`，整名截断到 ~60 字节；
  - 同秒重名 → 追加 `_2`、`_3`。
- 格式：**24-bit PCM WAV**，采样率 = 引擎当前采样率（不重采样）。
- 声道：**v1 一律写立体声 WAV**（单声道源把同一采样复制到 L/R）。
  理由：素材管线（`audio_import` / `AudioStyle` / 波形峰值）已默认立体声，
  单独做“单声道文件”要改三处且收益只是省一半体积（一个 take 到不了 GB 级）。
  **以后要做**时：`wav.Writer` 的 `channels` 已是参数，主要是让 `RecordTake` 记住声道数并传给素材导入。
- 写盘：**音频线程只写环形缓冲**，后台线程落盘（回调里绝不碰 I/O，见 pitfalls 音频纪律）。
  实现：`record.Recorder`（2ms 轮询 `CaptureRing`；`stop()` 会 **join**，返回时文件已 `finish`）。
- 落地建样式：`audioStyleAppend`（**先 `asset = -1`**，录制期间该样式静音——于是临时片段
  天然“只显示不发声”）；停止时 `loadAudioAsset` 把干声文件载入 → 片段直接可播。
  放弃“录完再解码两份”的做法：现在只解一次。
- 临时片段的视觉：播放列表里**红框 + 「● 录音 N.Ns」**（`view_playlist` 的 `is_rec` 分支），
  绝不走“音频缺失”分支。

## 7. 端口使用（不独占）

- 同一 `(设备, 端口)` **允许**被多个通道同时选中（重叠端口/同端口也行）：每台设备仍只开一条采集流，
  各通道自己从同一流的相同/不同端口抽取数据，各自生成 take / 监听路由；不同通道的 FX/推子/静音仍然独立。
  录到重复内容或监听重复由用户自行决定。
- **每条采集流一个写入线程管该流的所有 take**（环是单消费者）：读一次 → 按端口分发到 N 个文件。
  “每 take 一个线程”会抢同一个环，是错的。
- 多通道录音的 **take 必须落在不同轨道**，且**通道号小的在靠上的轨**（`pickRecordTrack(start, below)`
  从上到下现找，后一条只看上一条下面；见 §5）。
- 通道删除 / 改选 / 换工程 → 释放。
- **多设备**：同一设备的不同端口（输入 1 / 输入 2）或相同/重叠端口都可以分给不同通道；不同设备也允许
  同时打开录音/监听（**不设设备数上限**，每条活跃设备一条独立 capture-only 流：各 8 秒 `CaptureRing` + 监听 `MonitorFifo`）。
  不同设备的硬件时钟独立：目前按引擎采样率重采样，短录音可用；**长时间多设备录音的时钟漂移
  尚未自动补偿**（Phase 3 再做水位/重采样校正）。流畅度/内存由用户承担；同时打开很多设备可能增加 CPU、回调线程、
  内存和 USB/驱动压力，较多设备时可能爆音、卡顿或部分设备打不开（单设备失败会跳过，不影响其余设备）。

## 8. 存档字段

新增一个嵌套结构挂在 `SavedMixerChannel` **末尾**（`effects` 之后）：

```zig
pub const SavedCapture = struct {
    device: []const u8 = "",  // 设备名（与设置页同一套 label）；空 = 无输入源
    port: u8 = 0,             // 端口序号（0 起）
    stereo: bool = false,     // false = 单声道（输入 N）；true = 输入 N+1 立体声对
    monitor: bool = false,    // 监听开关（默认关：直接录；耳返自己开）
    record_enabled: bool = false, // 录音开关 `[R]`（无输入源也可为 true，待输入源）
};
```

- **v14 新增字段 → 必须抬版本**：v13 已随 V36 正式发布（不含 capture）；`SavedMixerChannel.capture`
  与 `record_enabled` 登记为 `introducedVersion(..., 14)`，`binary_version` 升到 14；
  v13 及以前的旧档读取时整个 capture 跳过 → 默认空、监听/录音开关默认关。
- **采集配置不进撤销历史**：`exportMixerChannels(..., include_capture=false)` 写历史快照；
  输入源/监听/录音开关只通过工程 `Ctrl+S` 落盘。历史恢复（`importMixerChannelsWithCapture(..., false)`）
  按通道 uid 保留当前采集配置，不会因为撤销一首音符/推子改动而清掉采样设备。
- **脏标记**：采集配置改动置 `capture_dirty=true`（与历史脏标记同源参与 `dirty` 标题/关闭确认），
  `markSaved()` / 打开工程后清零。
- **守门测试**：`persist: v14 新增通道录音字段清单——introducedVersion 必须刚好是这几条`
  + `persist: v13（V36）旧档没有 capture——v14 读取跳过并给默认值`
  + `persist: 通道录音输入源——二进制往返（设备名/端口/单双声道/监听/录音开关）`
  + `app: 采集配置随存档持久化（输入源/监听/录音开关）；不进历史且撤销保留`。
- 录制产物走**既有** `SavedAudioStyle` + 锚点表（`app_data`），不新增格式。
- 打开工程时设备名匹配不到 → 视为"设备缺失"（§2），**不改写存档里的值**（换回原机器就恢复）。

## 9. 失败与边界

| 情况 | 行为 |
|---|---|
| 极短 take（< 0.3 s） | **丢弃** + Toast「录音太短已丢弃」（不产生垃圾文件与样式） |
| 录音中保存工程 | 允许；take 尚未落地 → 存档里没有它（落地后再存一次） |
| 录音中关程序 | 停录 + 尽力落盘（`deinit` 最终化） |
| 共享模式下开监听 | 允许；点开 `[听]` 的 Toast 会提示共享模式延迟较高（Windows 建议独占/硬件监听，其他平台建议硬件监听），并提示外放啸叫/戴耳机；关 `[听]` 不影响录音 |
| 外放扬声器 + 开 `[听]` | 物理声学啸叫（麦克风又收到扬声器，环路自激）→ `[听]` **默认关**；点开时 Toast 提示戴耳机/不用耳返关掉；关 `[听]` 照样录 |
| 声卡有硬件直通监听 | 文档建议：硬件监听 + 关掉 Sawdust 监听（零延迟、无双重声音） |
| 采样率被设备改 | 现有 `SampleRateMismatch` 路径：停录 + 提示 |
| 多通道同时录 | 各自独立 take / 文件 / FX，互不影响；同设备同端口/重叠端口也允许（多通道录同一输入） |
| 多设备同时录 | 每台设备一条 capture-only 流 + 各自 dry ring / 写入线程；take 按各自帧数定长、落不同轨；**不设固定设备上限**（动态流注册表 + 稳定 StreamId） |
| 某台输入设备打不开 | `syncCaptureStreams` 跳过该设备并 Toast「已跳过 N 台」；不影响播放；起录时未就绪通道自动跳过，全不可用则拒绝 |
| 多设备时钟漂移 | 暂不自动补偿（短录音可用）；监听靠 FIFO 水位，长时间对齐待后续 |
| 设备数量很多 | 不设硬上限，用户自行承担 CPU/内存/爆音风险；单设备打不开只跳过该设备（不拖垮其余）；活跃流对象堆分配、快照按渲染 epoch 延迟回收 |
| WASAPI 独占 + 输入采集 | 输出独占用 playback-only；采集独立 capture-only；不再因共享采集周期拖慢独占输出（修复爆音） |

## 10. 实施步骤

| 步骤 | 内容 | 判据 |
|---|---|---|
| **Step 1** ✅ | 录音会话状态机 + 4 处传输钩子 + `toggleRecordArm`（无输入源拒绝）+ 3 条回归测试 | `record_session` 随传输正确进出 |
| **Step 2** ✅ | 采集设备枚举；右区「输入源」行（浮层下拉）；通道条 `[S]` → `[R]`；`menuIsOpen`/点穿透处理 | 能选设备、能开录音开关、能开关监听（已实机验证） |
| **Step 3** ✅ | `ma_device` 改 duplex（playback ↔ duplex）+ `CaptureRing`（SPSC 环，8 秒）+ `params.capture_head/capture_dropped` + `pollCaptureDevice` + 状态栏采集指示 | 状态栏“输入 X · 采 N.Ns”随说话增长 |
| **Step 4** ✅ | 干声录制落盘：`record.Recorder`（写入线程）+ `timefmt`（本地时间戳）+ `beginRecordTake/finishRecordTake/pollRecording` + 播放列表红框增长片段 + `<0.3 s` 丢弃 + 2 条回归测试 | 录一段 → 样式栏出现 take、片段可回放 |
| **Step 5** ✅ | 多通道同时录（每通道一条 take / 文件 / 片段，各自端口）；环改 **N 声道**（= 设备端口数）；下拉可选 `输入 1 / 输入 2 / 输入 1+2`；录音开关早期拒绝端口重叠与不同设备；存档字段 `SavedCapture` + 守门测试 | 两通道并行 + 存档往返 |
| **Step 6 前置** ✅ | `Engine` 抽一层 `AudioSink`（`audio_sink.zig`：`init / start / stop / sampleRate / framesPlayed / state / info / deinit`；`MiniaudioSink` 实现 + `FakeSink` 契约测试）——`Engine` 不再直接摸 `ma_device` 字段 | `zig build test`（audio_sink 契约测试） |
| **Step 6** ✅ | 低延迟：`独占模式`（WASAPI，失败自动回退共享 + 原因提示）/ `缓冲帧数`（预设档）/ `实际延迟显示`（`DeviceInfo`）/ 监听缓冲 ms 滑块 + 设置持久化（见 §5.6） | 设置页改独占/缓冲 → “实际…”行随 `DeviceInfo` 变；调监听缓冲滑块 → 活动采集流 FIFO 水位立即更新。之后才是 WDM-KS |
| **Step 7** ✅ | **实时监听**（`monitor_port/monitor_stereo` + `renderSegment` step 2.7 + `audio.mixMonitorInto` + `App.syncMonitorRoutes`，湿声走完整 FX 链）+ **目标轨道规则**（从上到下找起点右侧无片段的轨）+ **多通道轨序**（通道号小的在上）+ 回归测试（`audio`：`mixMonitorInto` / 实时监听走推子/声像/静音/导出不混；`app`：目标轨道 / 多通道轨序 / 监听路由发布） | 打开 R + 开监听 → 说话/弹琴即时从输出听到（停止态也响）；关监听 → 听不到但文件仍有内容；多通道录音片段按通道号自上而下落轨 |
| **Step 8** ✅ | 播放/采集拆流（playback-only sink + 每设备 capture-only）；`MonitorFifo`（预填/水位/under-run）；多设备采集（不设固定设备上限，动态流注册表 + 稳定 StreamId + 每流 dry ring/监听 FIFO/写入线程）；同设备/同端口允许多通道并行；每条 take 按各自流帧数定长 | 独占 + 录音不爆音；两台不同设备同时录 → 各自 take / 文件 / 片段 / 轨道；单设备回归 |

## 11. 手工回归清单（每步完成都要过一遍）

1. 选麦克风 → 打开 R 录音开关 → 点 `●` → 播放 → 说话 → 停止 → 样式栏出现 take，片段长度 ≈ 录音时长。
2. 暂停 → 停录；再播放 → **不**自动续录；暂停时游标停在刚录完片段的末尾（不是停下时的整数步前一点）。
3. 点时间轴跳转 → 停录。
4. 循环播放中录音 → **不回跳、不自动停**（用户拍板）；手动跳转才停。
5. 选源 + 打开录音开关后 `[听]` **默认关**、不外放，状态栏只有 `输入 … · 采 N.Ns`（无红字「丢」），直接按 `●` + `▶` 就能录；用户点开 `[听]`（戴耳机）→ 弹 Toast 提示外放会啸叫，说话/弹琴即时从输出听到（停止态也响）；再关 → 听不到，但录音仍有内容（外放/歌手场景）。**不点 R 只开 `[听]` 也应能监听**；无输入源时 R/听 可先点亮为“待输入源”，选源后自动生效，清空输入源后意图保留。
6. 通道静音 / 推子拉到最小 → 监听听不到（或变小）；录音仍有内容，文件电平不变（干声 pre-fader / pre-mute）。
7. 空工程连续「录一段 → 暂停 → 不碰游标直接续录」→ 每段起点 = 上一段末尾，连续落在 track0（不会在 track0/track1 来回跳）；轨道上已有片段时起录 → 新片段落在**从上往下第一条起点右侧没有片段的轨**；多通道同时录 → 通道号小的在上、大的在下。
8. 两个通道同时录 → 两个文件、两段片段、各自通道 FX。
9. 拔掉设备 → 停录 + 红色 Toast，程序不崩。
10. 录音中切工程 → 停录并落盘；打开该工程 → 样式与片段都在。
11. 录一段后改 FX 参数 → 回放听感跟着变（证明文件是干声）。
12. 旧档（v11 / v12 / v13 各一份，其中 v13 = V36）用新 exe 打开 + `--check-save` → 全部通过（新增字段不破坏读档，并升级到 v14）。
13. 两台不同输入设备（如麦克风 + 吉他接口）各选一个通道并打开录音开关 → 两侧各自生成 take/文件/片段/轨道；关掉一台的录音开关不影响另一台；状态栏显示「输入 2 台设备 · 采 …」。

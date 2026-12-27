# 音频输出与离线导出

> 一句话：输出设备在启动时从 miniaudio 枚举并按保存的名称选中（**运行时也可热切换，
> 仅后端切换需重启**）；离线渲染始终先写 24-bit WAV，压缩格式在渲染完成后交给 FFmpeg 编码。

## 核心模型

### 输出设备

`audio_pref.zig` 保存后端（设置页下拉：Windows 仅 `自动（WASAPI）`；Linux 为
自动 / PulseAudio / ALSA / JACK）、播放设备名称、是否请求 WASAPI 独占（`audio_exclusive`）
与每周期帧数（`audio_buffer_frames`，0 = 设备/后端默认；设置页对数滑块 32–2048 帧）。
切换后端会清空已选设备并强制关闭独占（不同后端设备名不通用）。
设置页打开时会用临时 `ma_context_init` 探测各显式后端可用性：不可用项置灰禁用，
“自动”会显示 `自动（当前：实际后端名）`（来自 `Engine.activeBackendName()` / `ctx.backend`）；
若启动时手选后端失败回退自动，设置页底部显示回退提示。
名称而非 `ma_device_id` 是持久化键：后者是后端私有二进制联合体，驱动更新、重插设备
和重启后都不保证稳定。

启动时 `audio.Engine.init()` 必定建立 `ma_context`，枚举播放设备并复制名称和临时 ID：

1. 偏好为空 → `pDeviceID = null`，miniaudio 选该后端的系统默认设备；
2. 找到同名设备 → 用本次 context 枚举到的 ID 初始化；
3. 找不到 → 记录诊断并安全回退系统默认。

**设备切换立即生效**（同一后端内）：`Engine.switchPlaybackDevice(name, exclusive, buffer_frames)`
会停掉旧 sink → 用新 `pDeviceID`（及新独占/缓冲请求）重建 → 启动，**锁定当前采样率**（`config.sampleRate =
当前值`，由后端重采样）——这样插件实例、效果器缓冲、帧↔步换算全部不用重建。
切换失败（设备被占、不支持当前采样率、启动失败）会**自动回滚到原设备（连同原独占/缓冲请求）**并弹提示；
新设备给不出同一采样率时**不会默默换**（音高/速度会整体跑偏）。
导出进行中不切（设备已被独占停用），`pending` 保留到导出结束。

**后端切换仍需重启**：换后端 = 重建 `ma_context`，影响面比设备大得多，暂不做热切换。
设备列表与后端可用性在**打开设置页时重新枚举/探测**（运行中新插的设备、后启动的 Pulse/JACK 服务能立刻看到）。

### 低延迟（播放/采集拆流 / 独占 / 缓冲帧数 / 监听 FIFO）

- **播放/采集拆流**：`AudioSink`（`src/audio_sink.zig`）只包 playback-only `ma_device`；
  `MiniaudioCapture`（`audio.zig`）是独立的 capture-only `ma_device`，采集流注册表动态增长
  （不设设备数上限，每条活跃设备一条 `CaptureStream`：dry `CaptureRing` + 监听 `MonitorFifo`）。
  开关录音/监听或改输入源只开关采集流，**不重建 playback sink**；换输出设备也不触碰采集流。将来换 WDM-KS / ASIO 只改对应设备层。
- **独占模式**（仅 WASAPI；`audio_pref.backendIsWasapi` / `supportsExclusive`）：设置页仅在 WASAPI 下显示开关，
  `config.playback.shareMode = exclusive`，只作用于输出（capture-only 流保持共享）。独占不再和采集塞进同一 duplex——避免独占播放
  被共享采集的周期/抖动拖慢欠载（爆音）。miniaudio 独占失败不会自己回退，由引擎 `startDeviceOn` 用共享
  重开并把原因记在 `Engine.exclusiveFallback()`；设置页警示行 + 切换 toast 显示「独占不可用（原因）→ 已回退共享」。
- **监听缓冲**（`src/monitor_fifo.zig`，`MonitorFifo`）：每条采集流一个 FIFO；capture 回调写（仅监听开时）、
  播放 render 回调读；预填目标默认 ~30ms（设置页「监听缓冲」可按 1–100 **毫秒**调节，
  按引擎采样率换算为帧；高水位 = 2×目标，容量 ~250ms 且至少 2×周期）。调小可降低监听延迟，
  但太小可能欠载/断续/爆音；**水位 target 自动 ≥ 设备周期帧数**（否则整块回调会导致有规律断续），
  设置页会提示实际自动抬高的值；只影响实时监听，不影响录音干声与导出。运行时调水位由
  `MonitorFifo.setWatermarks()` 原子发布，消费侧下一次 `read` 自动裁旧重预填；监听关/无路由时 `discard()` 清旧数据。
- **每周期帧数**：`periodSizeInFrames`（设置页**对数滑块 32–2048 帧** + 「默认」按钮回 0；
  低端 32/40/100 也能精确选到；按 `audio_pref.supportsBufferFrames` 能力显示）。
  Pulse/ALSA 会作为设备周期 hint；**JACK 周期由服务端决定，滑块禁用并显示当前服务端周期**
  （miniaudio JACK 后端忽略客户端 period 请求，且只支持默认设备）。
  该周期同时传给 playback sink 与 capture-only 流（采集流在周期设置变化时自动重建）。
  共享模式下客户端周期受引擎混音周期限制——设置页「实际（共享/独占）：N 帧/周期 × K 周期 =
  … ≈ X ms @ sr」直接读 `Engine.outputInfo()`（sink `info()`：`internalPeriodSizeInFrames` /
  `internalPeriods` / `playback.shareMode`）；请求值与实际不同会给一行说明。

### 导出

离线导出沿用 `audio.renderBlock()`，所以实时与离线的合成、调音台和插件路径一致。
WAV 直接写目标；MP3/FLAC/OGG 先写同目录的
`<目标>.sawdust-render.tmp.wav`，再以无 shell 的 argv 调用 FFmpeg：

| 格式 | 质量参数 | FFmpeg 参数 |
|---|---|---|
| WAV | 固定 24-bit PCM | 不需要 FFmpeg |
| MP3 | 128 / 192 / 256 / 320 kbps | `libmp3lame -b:a` |
| FLAC | 0 / 5 / 8 / 12 | `flac -compression_level` |
| OGG Vorbis | 128 / 192 / 256 / 320 kbps | `libvorbis -b:a` |
| Opus | 128 / 192 / 256 / 320 kbps | `libopus -b:a` |

文件扩展名由格式选择决定：保存框里手打了不匹配的扩展名时会被替换，避免容器和后缀
不一致。压缩格式需要 `ffmpeg` 在 `PATH` 上；**打开导出面板时会重新探测一次**
（`ffmpeg -version`，热 53ms / 冷 171ms），缺失时 MP3/FLAC/OGG/Opus 按钮**置灰不可点**、
当前选择自动回退到 WAV；**点一下置灰的按钮也会重测**——运行期用 scoop/winget 装好即可用，
不必重启（但 `PATH` 是启动时快照：若 ffmpeg 装到了**新目录**，仍需重启软件）。
真正编码失败时保留渲好的 WAV 并显示可操作的原因（见下）。

### 导出日志（`SAWDUST_EXPORT_LOG`）

默认**不写** `.log`（早先的排障产物，不该往用户目录里丢）。需要现场排障时
以 `SAWDUST_EXPORT_LOG=1` 启动，成功导出会在目标旁边生成 `<目标>.log`，
记录每 32 块的帧数/事件/峰值等诊断字段。

### 编码失败时的行为

WAV 渲染完成、只是最后的 FFmpeg 编码失败时：**保留整整渲好的 WAV**（不删），
目标文件/半成品删掉，提示里给出保留路径，例如
「未找到 FFmpeg（请安装并加入 PATH，或改用 WAV 导出）；渲染好的 WAV 已保留：…」。
渲染本身失败（磁盘满/写入错误）时仍然删半成品。

## 手势与状态

1. 文件 → 导出音频：先弹格式/质量面板；
2. 选格式、码率或 FLAC 压缩等级后，点“选择位置并导出”；
3. 保存框只收集路径；随后进入现有的进度/取消对话框；
4. Esc 在格式面板中关闭面板，在渲染进度中请求取消。

设置 → 音频输出中，“系统默认”永远是列表首行；其它设备按当前启动后端的枚举结果
展示。设备多时列表独立滚动，不截断设备集合。每个设备行附带声道数 / 采样率（取原生格式
里的最大值；设备没报则省略），真正在用的那一行右侧标「使用中」，独占生效时追加「 · 独占」
（读引擎实时状态；独占失败回退共享后只显示「使用中」）。「恢复默认音频设置」把后端 / 设备 / 独占 /
缓冲一次复位为 自动 / 系统默认 / 关 / 默认（只改草案，点“应用”生效）。

## 不变量

- 音频回调内不枚举设备、不分配、不执行 FFmpeg；
- 导出期间设备保持暂停，结束、取消、失败均恢复传输快照、插件状态和设备；
- 压缩格式的临时 WAV 只在最终编码成功后删除；取消/失败删除临时文件和可能的半成品；
- 已保存但暂时不存在的设备绝不能让应用无声启动失败，必须回退系统默认；
- 输出设备名称只在本次 context 的枚举 ID 有效期内映射，绝不持久化 ID。

## 调用方契约

- `audio_pref.load()` 必须早于 `Engine.init()`；设置页只调用 `requestBackend` /
  `requestDevice` / `requestExclusive` / `requestBufferFrames`，由主循环帧末落盘
  （同后端内设备/独占/缓冲由 `switchPlaybackDevice` 立即重开生效，后端变更重启生效）；
- 调用 `App.exportAudioBegin()` 的路径必须来自 `audio_export.targetPath()`，以保证扩展
  名与编码格式一致；
- 发布版本若要承诺“零外部依赖的 MP3/FLAC/OGG”，必须替换 FFmpeg 适配层为随程序分发
  的编码器，并重新核对相应许可证；当前实现明确依赖用户系统的 FFmpeg。

## 测试清单

- `audio_pref`：设置值 ↔ 后端 / 设备名称 / 独占 / 缓冲帧数（含截断、非法缓冲值归 0 / 非法监听缓冲回默认）；
- `audio_sink`：`DeviceInfo` 缓冲帧数/毫秒换算；`AudioSink` 接口契约（`FakeSink`）；
- `monitor_fifo`：预填 / 高水位丢最旧帧 / 部分欠载 / 运行中热调水位裁旧；
- `persist`：`audio_exclusive` / `audio_buffer_frames` / `monitor_buffer_ms` JSON 往返，老文件缺字段回默认；
- `audio_export`：格式扩展名、扩展名替换；有 FFmpeg 时实际生成 MP3 / FLAC / OGG；
- 手测：选择非默认输出设备后重启，确认 `Engine` 使用该设备；拔掉已保存设备后重启，
  确认回退系统默认；
- 手测：设备行显示声道数 / 采样率与「使用中」标记；点「恢复默认音频设置」并应用后，
  回到自动 / 系统默认 / 共享 / 默认缓冲；
- 手测：四种格式分别导出，检查播放器可打开、码率/FLAC 等级符合选择，并在 FFmpeg
  不存在时确认不会残留 `.tmp.wav` 或空目标文件。

# Sawdust

**S**imple **A**udio **W**orkstation — 用 Zig 写的 DAW。

> **项目已迁移到 Gitee 主仓：[gitee.com/NeonMedusa/Sawdust](https://gitee.com/NeonMedusa/Sawdust)**
> 开发、issue、PR、CLA 签署都在 Gitee 进行；GitHub 仓库仅作镜像，**不接受 GitHub PR**。

SAWtooth（锯齿波）是我最喜欢的波形之一，而Zig的'Z'就是锯齿波的形状，SAW刚好是Simple Audio Workstation的缩写，而 "dust" 你可以理解为**声音的尘埃**：数字音频就是每秒几万个微小的采样点，
我们只是把它们扫成形状，声音是DAW里产出的锯末（你也可以理解为此软件的作者做的音乐难听得像是在拉锯子一样😄）。

<img width="1920" height="1032" alt="图片" src="https://github.com/user-attachments/assets/1ab0e049-c2be-4864-805d-abc977cd7843" />

## 示例工程和演示视频：
https://drive.google.com/drive/folders/1vHJcw6CiEt24WLKBgtTzmiMKY8IMpbfF?usp=sharing

## 下载与安装

**直接使用**：从 [Gitee Releases](https://gitee.com/NeonMedusa/Sawdust/releases)
（或 [GitHub Releases](https://github.com/NeonMedusa/Sawdust/releases) 镜像）
下载对应二进制，双击（或命令行）运行即可——**单个二进制，无需安装任何运行时**：

- Windows：`Sawdust.exe`
- Linux（x86-64，动态链接 X11）：`Sawdust-Linux-amd64`（依赖与已知差异见 [`docs/linux.md`](docs/linux.md)）

首次启动会在 **exe 同目录自动创建 `data/` 子目录**（设置 `settings.json`、预设 `presets/`、日志 `logs/` 都在里面），整个目录可以随意移动/拷贝，即插即用。

**使用 Scoop 安装**（Windows）：本程序已收录进 [lemon bucket](https://github.com/hoilc/scoop-lemon)，执行：

```powershell
scoop bucket add lemon https://github.com/hoilc/scoop-lemon
scoop install sawdust
```

升级 `scoop update sawdust`；卸载 `scoop uninstall sawdust`（`data/` 目录**默认保留**——设置/预设/日志在里面；加 `-p` 连数据一起删）。

## 当前状态

已经是一个**可以拿来写东西**的工作站——从编曲到混音的全流程闭环都在：

- **VST3 插件**：效果器、乐器与鼓组垫层（加载 / 插件界面 / 参数编辑 / 状态随工程存档与撤销 /
  BPM 同步），多输出 VSTi（如 SFLT），扫描管理器 + 预设浏览器
  —— **已知限制**：宿主只开 **1 条事件总线 × 16 MIDI 通道**（VST3 **多端口 / multi-port
  未实现**，多音色插件第 2 条以后的端口收不到事件）；**辅助音频输入（侧链）未接**。
  详见 [`docs/plugin-hosting.md`](docs/plugin-hosting.md)
- **音序器**：SONG / PAT 双模式（**保位无缝切换**：播放中切换不释音、不重击；
  锚片段映射与幽灵游标的完整规则见 [`docs/song-pat.md`](docs/song-pat.md)）、
  循环播放、BPM 与拍号（工具栏拖动调整）
- **钢琴卷帘**：绘图 / 移动 / 复制音符，网格选择，力度与声像编辑轨
- **播放列表**：多轨片段编排（拖拽 / 复制 / 裁剪），时间轴缩放与滚动
- **调音台**：动态增删通道、声像 / 推子 / 静音（**推子 dB 锥度**：0 dB 在 75% 行程、顶部 +5 dB，
  读数与“输入值”都是 dB）；**每通道效果链**
  （EQ / 混响 / 延迟 / 压缩器）；**主通道聚合**——所有子通道汇入主通道，
  主推子与主通道效果作用于全体混音
- **效果器**：
  - 4 段参数均衡（频谱背景 + 拖拽控制点）
  - 混响（Freeverb 风格，空间 / 阻尼 / 宽度）
  - 延迟（**按节奏卡拍**：1/2 ~ 1/32 共 11 档音符时值，BPM 变化实时跟随；
    时间平滑滑移防爆音）
  - 压缩器（阈值 / 比率 / 启动 / 释放 / 补偿）
  - 每个效果器干湿可调；混响 / 延迟 / 压缩同类每通道至多一个
- **乐器**：减法合成器（ADSR / 滤波 / 波形）、**乐器声像**（含右键恢复默认）、
  路由到任意调音台通道
- **鼓组插件**：每个垫可叠加多层合成器，独立的增益与预设来源
- **预设库**：合成器 / 效果器参数的扫描、保存、删除与覆盖确认
- **MIDI 导入 / 导出**：导入（多轨合并；轨道名 = 乐器名、通道声像映射到乐器、音符声像居中）；
  导出（每轨写**轨名 FF03 = 乐器名**、**乐器名 FF04 = 音源**、**音色号 = SF2 的 bank/program**、
  轨首 CC10 = 乐器声像，音符保留力度）；单测覆盖解析 / 写出的往返
- **音频输出 / 导出**：设置页可选择后端与播放设备（重启生效）；离线导出 WAV、MP3、
  FLAC、OGG，MP3/OGG 可选码率、FLAC 可选压缩等级（压缩格式需系统 FFmpeg）
- **工程**：`.saw`（二进制）保存 / 加载、打开 / 新建（空）的未保存提醒、
  **命令行 / 文件关联接工程**（双击 `.saw`、拖到 exe 上、`Sawdust.exe 某工程.saw`）、
  **操作历史**（面板跳转 / Ctrl+Z / Ctrl+Alt+Z；播放中撤销不中断播放）

界面自绘（零 GUI 框架）：窗口、控件、图标形状全部像素级绘制。

## 路线图（下一步）
- [x] VST3 插件（效果器 + 乐器：参数编辑 / 插件界面 / 状态存档与撤销 / BPM 同步 /
  多输出 VSTi（SFLT）/ 扫描管理器 + 预设浏览器）
  —— **未做**：多端口（多条事件总线，目前只有 1 条 × 16 通道）、辅助音频输入（侧链）
- [x] 跨平台：**Linux（X11）已支持**（在 WSLg 上开发并验证，**尚未在真机 Linux 上实测**，见 [`docs/linux.md`](docs/linux.md)）；
  macOS 未开始
- [x] 音频文件（WAV/MP3）加载与波形缓存（音频样式 / 音频片段 / 波形窗 / 采样器层，
  见 `docs/audio-files.md`）
- [x] 自动化曲线，已实现：**音量·声像·插件参数·BPM·音高** 五类目标（`automation` 分支已并入 main）
  **仍是雏形**：
  - [ ] **框选曲线上的点、批量移动**（目前只能一个点一个点拖）；
  - [ ] **ALT + 鼠标划过直接画线**（划时按细采样落点、松手再量化简化，设计见 [`docs/automation.md`](docs/automation.md) §11.45）；
  - 曲线点数与绑定数受**音频侧共享点池**约束：总预算 **16384 点**（单条曲线至多 4096 点）、
  同时生效绑定 **64 条**；超出时跳过 + 计数 + 弹一次 Toast（不静默，见 `docs/automation.md` §11.45）；
  - VST3 参数自动化：多端口/侧链未做；参数每块只有 2 个求值点（块内线性插值，听不出差）。
  细节与已知限制见 [`docs/automation.md`](docs/automation.md)（§11.44 叠加语义定稿 / §11.45 雏形与两条未实现手势）
- [x] **SF2（SoundFont 2）音色库原生支持**：乐器类型 = `SF2 乐器`；音色库（`.sf2`）由**插件管理器扫描**顺带登记，
  预设面板左栏每本库一行 → 右栏列它的音色（`bank:program`，可搜索/排序）→ **单击一行即建好乐器**；
  同一 `.sf2` 多乐器**共享一份解析结果**（后台线程读盘+解析，存档只引路径）。
  实现已尽可能按 **[SoundFont 2.04 规范](https://www.synthfont.com/sfspec24.pdf)** 逐条对齐，
  但**实际渲染出来的声音是否合格仍待考察**——支持矩阵、逐条规范依据与已知限制见 [`docs/sf2.md`](docs/sf2.md)
- [ ] 更多效果器（合唱 / 失真 / 滤波器……）
- [ ] 将自带的减法合成器升级成更强大的波表合成器，用合成器捏出一整套midi标准乐器音色
- [ ] **音频录制**（输入设备 → 干声落盘 → 音频样式 + 片段；可选监听走通道 FX；
  设计定稿见 [`docs/recording.md`](docs/recording.md)，先做 WASAPI 共享模式）
- [ ] asio支持（**待定**：ASIO SDK 是 GPLv3-only，引入就等于放弃把项目再许可为
  「任何许可」的自由——见 [`contributing.md`](contributing.md) §0「来源与许可红线」）
- [ ] MIDI 键盘/控制器输入与音符录制（设备枚举与热插拔 / 实时 thru 试听 /
  播放中录音符：量化、力度、声像 / 循环叠录）
- [ ] 音频内存：**P3a** i16 / 保留单声道存储（2~4×）+ 字节预算闸门；
  （流式播放与热集 LRU 已评估，**延后**；峰值懒算已作废——详见 `docs/audio-files.md` §8）
- [ ] 性能打磨（长工程滚动、打开/保存耗时、内存峰值）

## 已知问题（已确认、尚未修复）

- **BPM 自动化变速时，自带减法合成器会出杂音 / 爆音**。
  复现：把 **BPM** 绑一条自动化曲线 → 播放中变速，正在发声的音会冒出短促杂音、咔哒甚至爆音。
  **根因未定位，暂未修复**（记录于本版，待排查）。BPM 自动化的“文档 BPM / 有效 BPM /
  逐绑定平滑”设计见 [`docs/bpm-automation.md`](docs/bpm-automation.md)。
- **VST3**：多端口（multi-port）与辅助音频输入（侧链）未实现；参数自动化每块只有 2 个求值点。
  见 [`docs/plugin-hosting.md`](docs/plugin-hosting.md)、[`docs/automation.md`](docs/automation.md) §11.45。
- **自动化编辑器**：不能框选曲线上的点批量移动；“ALT + 鼠标划过画线”未实现；点数与同时生效
  绑定数受音频侧共享点池预算限制（**16384 点 / 64 条绑定**，超出会跳过并弹一次 Toast）。
  见 [`docs/automation.md`](docs/automation.md) §11.45。
- **Linux**：只在 WSLg 上开发验证过，**尚未在真机 Linux 上实测**。见 [`docs/linux.md`](docs/linux.md)。

## 参与开发

- **开 issue / 参与讨论前**：先读 [`CLA.md`](CLA.md)（贡献者许可协议——提交贡献即视为接受）；**只在 Gitee 接收 PR（需先签 CLA）；建议每次 PR 在描述/评论里留一句「我已阅读并接受 CLA」**
- **动手写代码前**：读 [`contributing.md`](contributing.md)
  —— 来源与许可红线、环境与构建、代码与测试纪律、提交约定、存档自检都在里面
- **维护者（合并 PR / 发版）**：看 [`maintaining.md`](maintaining.md)
- 踩坑记录见 [`docs/pitfalls.md`](docs/pitfalls.md)（AI 维护的高密度清单，人按需全文搜）
- 各功能的设计取舍在 `docs/` 下的主题文档里（索引见 [`contributing.md`](contributing.md) §7）

## 平台支持

| 平台 | 状态 |
|---|---|
| **Windows** | 主要开发平台，功能完整 |
| **Linux（X11）** | 已支持：窗口/输入/剪贴板/拖放/音频（PulseAudio、可选 JACK）/VST3 宿主均可用。**在 WSLg 上开发并验证，尚未在真机 Linux 上实测**——已知差异、限制与待办见 [`docs/linux.md`](docs/linux.md) |
| macOS | 未开始 |

> Linux 构建/运行与 Windows 相同（`zig build run`）；依赖、已知问题、与 Windows 的差异详见 [`docs/linux.md`](docs/linux.md)。

## 开发工具

本项目使用 **[SkyNet](https://github.com/NeonMedusa/SkyNet)** 协作开发——
一个开源的 AI coding agent，模型使用 **deepseek-v4.1-flash** ：
从架构设计、DSP 到界面交互，全部工作在人机结对中完成。

## 第三方组件

- [stb_truetype](https://github.com/nothings/stb) — Public Domain
- [miniaudio](https://github.com/mackron/miniaudio) — Public Domain / MIT-0
- [zig-vst3](https://github.com/joshburgess/zig-vst3)（本项目 fork，submodule `libs/zig-vst3`）— MIT；
  VST3 绑定 + 插件侧框架（钉版 VST3 SDK v3.8.0 build 66；VST3 SDK 2025 起亦为 MIT）

完整清单、版权行与许可证原文见 [`THIRD_PARTY.md`](THIRD_PARTY.md) 与 [`LICENSES/`](LICENSES/)。

## 交流

**Sawdust 编作曲交流群（QQ）：1130996634** —— 使用问题、报 bug、交流编曲都可以在这里（虽然群主经常失踪，但交流依然会比提issues更即时一些）。

## 许可证

Sawdust 以 **AGPLv3** 开源许可证发布，全文见 [`LICENSE`](LICENSE)。

本程序包含的第三方组件（miniaudio / stb / zig-vst3 / VST3 SDK）均为 MIT 或 Public Domain 类许可（与 AGPLv3 兼容）：
组件、版权与链接列在程序内 **「帮助 → 关于」**，完整清单与许可证原文见 [`THIRD_PARTY.md`](THIRD_PARTY.md) / [`LICENSES/`](LICENSES/)。

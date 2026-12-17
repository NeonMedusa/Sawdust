# 参与开发：环境与构建、设计检查、代码纪律、存档自检、发版清单

> 面向第一次提交 PR 的人。**先读这一页，再动代码。**
> ⚠ **动手前先读 [`CLA.md`](CLA.md)（贡献者许可协议）**：提交贡献即视为接受——
> 你保留著作权，但授权维护者**未来按任何 OSI 批准的开源许可（可能更严格如未来版本的 AGPL，也可能更宽松如 MIT）重新发布**
> （承诺：贡献始终至少在一个 OSI 批准的开源许可下可用）。
> **每次提 PR 时，建议在 PR 描述里留一句「我已阅读并接受 CLA.md」**——不写也视为接受
> （提交即视为接受，见 CLA §1），但留一句能让“谁在何时接受”在 GitHub 上有明确记录。
> 存档的硬规则在 [`save-format.md`](docs/save-format.md)；踩坑记录在 [`pitfalls.md`](docs/pitfalls.md)
> （那份是**给 AI 看的高密度清单**，人类逐行读性价比低，需要时全文搜即可）；
> 各功能的设计取舍在 `docs/` 下各自的文档里。

## 0. 环境与构建

需要 **Zig 0.17**（主要开发平台 Windows；Linux/X11 命令完全相同，依赖与差异见 [`linux.md`](docs/linux.md)）。
仓库含 submodule，**克隆必须带 `--recursive`**；克隆之后**构建期不需要联网**。

```bash
git clone --recursive https://github.com/NeonMedusa/Sawdust.git   # 仓库含 submodule
cd Sawdust
zig build run                     # 构建并运行
zig build test                    # 全部单测（必须全绿）
zig build -Doptimize=ReleaseFast  # 发布构建 → zig-out/bin/
```

产物在 `zig-out/bin/`（Windows `Sawdust.exe`，Linux `Sawdust`）。
想在本机启用 **AVX/AVX2**（更快，但**不能分发**，老 CPU 上会崩）：

```bash
zig build -Doptimize=ReleaseFast -Dcpu=native      # 本机全部指令集
zig build -Doptimize=ReleaseFast -Dcpu=x86_64_v3   # AVX2 那一档（约 2013 年后的 CPU）
```

**两条硬约束：离线可构建 / 单产物。**

- **克隆即可离线编译**：不在 `build.zig` 里拉依赖包、不跑子项目的 `build.zig`、不调外部命令生成代码
  （第三方源码与 `zig translate-c` 预生成绑定一律入库）。`libs/zig-vst3` 只当**普通源码目录**用
  （`createModule` 直引 `zig-vst3/src/root.zig`），**不跑它的 `build.zig`**——这样既不碰网络，
  也不受它自身构建 API 与 Zig 版本同步的影响。
- **产物必须是一个可直接运行的单个可执行文件**（Windows `Sawdust.exe`）：不引入需要随程序分发的
  DLL / 资源文件 / 解释器 / 运行时（Linux 仅依赖系统自带的动态库，如 X11，见 [`linux.md`](docs/linux.md)）。
  首次运行在 exe 同目录自动创建的 `data/`（设置 / 预设 / 日志）是**运行期数据**，不是构建产物。

### 引入第三方 C 库（`@cImport` 在 Zig 0.17 已移除）

头文件用 `zig translate-c` **预生成绑定并入库**（`src/c/*.zig`），C 实现走 `addCSourceFile`
（`libs/*/*_impl.c`）——**构建期零网络、零翻译步骤**：

| 绑定文件 | 说明 |
|---|---|
| `src/c/miniaudio_win.zig` / `src/c/miniaudio_linux.zig` | **按平台各一份**（`miniaudio.h` 里的系统头与后端不同）；`app.zig` / `audio.zig` / `audio_import.zig` 按 `builtin.os.tag` 二选一 import |
| `src/c/stb_truetype.zig` | 跨平台一份 |

需要升级/更换第三方头文件时重新生成。⚠ **`translate-c` 默认按宿主平台翻译系统头**，所以两份 miniaudio 绑定要在各自的平台上跑（或用 `-target` 显式指定），否则会得到另一平台的声明：

```bash
# 在 Windows 上：
zig translate-c -I libs/miniaudio libs/miniaudio/miniaudio.h > src/c/miniaudio_win.zig
# 在 Linux 上：
zig translate-c -I libs/miniaudio libs/miniaudio/miniaudio.h > src/c/miniaudio_linux.zig
# 两边一致：
zig translate-c -I libs/stb       libs/stb/stb_truetype.h    > src/c/stb_truetype.zig
```

### 代码地图：哪个文件管什么

| 文件 | 职责 |
|---|---|
| `src/window.zig` | 窗口层：Win32 API + 消息循环 + 帧缓冲（DIB）。跨平台时只换这个文件 |
| `src/render.zig` | 渲染层：软件光栅化图元（矩形/线/alpha blit），**可独立单测** |
| `src/font.zig` | 字体层：stb_truetype 光栅化 + 字形缓存 + UTF-8 迭代 |
| `src/ui.zig` | UI 层：立即式控件（按钮/旋钮/推子/菜单/滚动条，全自绘） |
| `src/audio.zig` | 音频引擎：设备 + 实时回调 + 原子参数 + 调音台/效果链渲染 |
| `src/synth.zig` | 减法合成器 + 鼓组层声部（复音管理/ADSR/滤波） |
| `src/eq.zig` / `src/effects.zig` | 效果器 DSP：参数 EQ / 混响 / 延迟 / 压缩（含频谱分析） |
| `src/sequencer.zig` | 音序器：事件调度、编辑重扫（播放中编辑水位线） |
| `src/model.zig` | 数据模型：音符 / 片段 / 乐器 / 鼓组（`U = 3840` = 960 PPQN 的步长单位） |
| `src/midi.zig` | MIDI 导入/导出（SMF 解析 + 写出；纯逻辑可单测） |
| `src/persist.zig` | 工程保存/加载（二进制 `.saw`；版本迁移与字段登记表） |
| `src/preset.zig` | 预设库（扫描 / 读写 / 分类） |
| `src/vst_host.zig` | VST3 宿主：加载 / 处理 / 参数 / 状态 / 编辑器窗口（见 `docs/plugin-hosting.md`） |
| `src/vstscan.zig` | VST3 探测工具（枚举 / 试跑 / 参数 / 编辑器冒烟） |
| `src/main.zig` + `src/view_*.zig` | 应用主循环与各视图（播放列表/卷帘/调音台/机架/效果器/鼓组/预设） |

（`src/c/*.zig` 的预生成 C 绑定见上方「引入第三方 C 库」。）

### 线程模型

UI 在主线程，音频回调在 miniaudio 的实时线程；参数用 `std.atomic.Value` 传递（无锁，实时安全）；
编辑提交走“重扫”机制（作废未触发的旧事件、按新数据补齐，播放不中断）。
全貌见 [`scheduler-protocol.md`](docs/scheduler-protocol.md)（不变量 / 事件生命期 / 重扫门控 / 诊断字段）。

## 1. 动手前：先把设计想清楚

- **这个功能会不会动存档字段？** 会 → 先读第 4 节和 [`save-format.md`](docs/save-format.md)。
- **有没有更小、不动格式的做法？** 能"加个字段填默认值"就不要"改字段 / 删字段"；
  能"用已有字段推导"就不要"再加一个冗余字段"。
- **设计先落文档**（`docs/*.md`），哪怕只有十几行：目标、取舍、为什么不用另外两种方案、已知局限。
  仓库里的 `docs/` 就是这么长出来的，评审时它是唯一能把预期对齐的东西。
- **鼓励先做实验**：拿不准就开一条**实验分支**去验证（改存档形态、试交互都行）。
  “未发布 = 不存在” → 开发期的字段可以随便改形，**不需要迁移**。
- **唯一不能越过的线是“发布”**：一旦带某个字段的版本发布了，那一版的字段集合就是契约，
  之后再改就必须走 `introducedVersion` / `removed_fields` / 值迁移（见 §4）。
  换句话说：“先做出来再说”只适用于**开发**，不适用于**发布**。
- **推荐流程**：实验分支验证可用性 → 好用就补存档门控/迁移 + `--check-save` 实测 + 守门测试 → 合入并发版；
  不好用就把该分支留作参考或重构后将commit压缩。
- **大功能先沟通，再动手**：新增功能（尤其会改交互范式 / 改存档形态 / 动音频架构的）请**先开 issue** 或到 QQ 群（`1130996634`）把**目标 + 设计草案**说一声再开工。
  不是流程主义：**设计方向不合会被拒合 PR**（改动越大越容易），提前聊十分钟能省几天。
  **小修小补 / 明确的 bug / 已经验证过方向的实现可以不等回答**——拿一个原型换来的结论，通常比一轮讨论更硬。

## 2. 代码纪律

- **只写 Zig**；第三方 C 库按既有方式引入（预生成绑定 + `addCSourceFile`，见 §0）。
- 提交前 `zig fmt src build.zig`。
- `zig build` 与 `zig build test` 必须都过。
- **`zig build test` 不跟 UI 代码的引用链**：`view_*.zig` / `drawApp` 的绘制代码不在测试链上 →
  动过 UI 必须 `zig build` + **手动跑一遍**（点一遍改到的界面）。
- **新增带测试的文件，必须在 `src/main.zig` 末尾的 `test { _ = @import("xxx.zig"); }` 清单里登记**，
  否则那个文件的测试**根本不会被跑**（本仓库特有陷阱，静默失败）。
- **音频相关的单测不要 `engine.init`**（会真起 WASAPI 回调线程，跟测试抢时序）：
  用 `Engine{}` + `setCapacity` + `renderSegment`，参考 `src/audio.zig` 里现有用例；
  需要 `renderBlock` 时记得挂 `params.events`（不挂是 `undefined` 索引 → 崩）。
- **实时音频线程里**：不做内存分配、不 `std.debug.print`、不调 COM；跨线程只走 `Params` 里的原子量，
  指针类（插件实例 / DSP 状态盒）走"UI 发布 + **退役列表延迟销毁**"，直接 `destroy` 会踩空。
- 写完发现"某个不变量必须一直成立"→ 把它写成**测试**（很多回归测试的名字就是坑的名字）。

## 3. 提交与文档

- **一块功能一个 commit**；message 描述**最终形态**，不要“试了 A 不行又改 B”的过程
  （过程中踩的坑可以写进`pitfalls.md`）。
  —— 过程 commit 不用活在历史里：分支合入前**压成一个**（`git rebase -i` / `git reset --soft` 后重提），
  或者用 `git merge --squash`。**压完建议用树哈希对拍**（`git diff <旧> <新> --stat` 应为空），
  确认只改了历史、没改内容。
- **实验分支的三种收尾**（都与上面那条兼容，叉路不用藏着）：
  1. **好用** → 补存档门控/迁移 + `--check-save` 实测 + 守门测试 → 压成一个 commit 合入并发版；
  2. **部分可用** → **就在分支上重构**（往往比丢掉重写快）→ 再压成一个 commit 合入；
  3. **全废** → 分支留作参考（当成设计实例/反面教材），或直接删。
- **`pitfalls.md` 主要由 AI 维护**（它是 AI 的长期记忆，读者也是 AI）——人类 PR **不强制**写。
  人该做的是把“碰到的坑”写清楚：**PR 描述 / commit 正文 / 代码旁注释**都行（现象、为什么坑、怎么避开）；
  反复出现的坑，写进对应 topic 文档的“已知限制”更有用。AI 会将它归纳成 `pitfalls.md` 的四件套
  （现象 / 根因 / 规矩 / 回归测试名）。**如果你确实想直接写，就按这四件套写、不要写调试故事。**
- 改了行为就改文档（`README.md` / `docs/*.md`）。
- **合并 PR / 打版前扫一遍“排除性声明”**（**不靠眼睛，靠命令**；CLA.md §1 明确不接受）：

  ```bash
  git grep -niE "not a contribution|non-contribution|not licensed|非贡献|不构成贡献" \
      -- . ':!CLA.md' ':!contributing.md'
  git log --all --grep="not a contribution" -i
  ```

  命中即要求作者删除或澄清后再合（不要自己删了了事——那等于替对方改许可声明）。
- **来源不明 / 贡献渠道外的代码不进仓库**：issue / 讨论区里的代码按 CLA §1 **已经算授权**，
  但采用仍请作者提 PR（来源可核 + 有陈述记录）；**贡献渠道之外的**（聊天群、私聊、外部论坛等）
  不属于 CLA §1 的贡献渠道、**没有授权**——其中的问题描述与解决思路可以借鉴（版权不保护思想），
  但**具体代码不要照抄**：自己独立实现，或请原作者走 GitHub PR 提交。直接抄进仓库的
  代码属于“来源不明”（风险不在许可而在出处）；Review 时发现来源不明的代码，要求作者说明来源或删除。
- **PR 里混着别人的 commit**（fork 协作者等）：请**每一位**在 PR 里出现 commit 的作者
  本人在该 PR 下留一句确认（例如 "I accept the CLA" / "我接受 CLA" 即可，GitHub 上永久留痕）；
  或者由提交者在 PR 里明确声明“已按 CLA §5.5 取得这些作者的授权”。两样都没有就别合。
- **第三方只收 Public Domain / MIT**：Public Domain（含 CC0 / MIT-0）与 MIT 可以进；
  **其它（BSD / Apache-2.0 / 任何 copyleft / 专有 SDK）一律不收**——它们会带来额外义务，
  或把项目锁死在某个许可上、挡掉将来的再许可自由。
- 不提交 `zig-out/`、`.zig-cache*/`、`workspace/`、`tmp/`；草稿、生成物、调试数据放 `tmp/` 或 `workspace/`。
- 运行期写入只允许落在 `<exe 同目录>/data/`（**唯一例外**：用户自己选择的路径，如导出音频、保存工程、导入采样）。

## 4. 存档兼容性：提交前自检

**新增功能必须再三确认设计的正确性。**
在设计与开发新功能时，首先要考虑到新功能是否需要增加、改动存档里的字段，
正式发布的程序必须要有打开旧版存档的能力，而由于升级、迁移存档是一个较为危险且复杂的过程，
所以我们需要尽量避免频繁的抬高存档版本，必须反复确认存档新增的字段是否合理，尽量避免出现字段加了又改又删的情况，
存档升级一定要走已经设计好的流程——弹模态窗让用户确认、备份旧存档——尽最大可能避免用户的存档损坏，
可以先设计、开发新功能，确认设计与实现均无问题后，最后再补旧存档的升级补丁
（**前提是这个版本还没发布**：一旦发版，那一版的字段集合就是契约，之后只能靠字段登记表去覆盖它），
可以用旧版本先造一份包含多个音符、音频片段的工程文件，再用新版本打开确认升级功能是否正常。

完整的字段登记表、版本矩阵、默认值冻结表、历史事故都在 [`save-format.md`](docs/save-format.md)；
这里只列"提交前必须过一遍"的东西。

### 加字段 / 改字段 / 删字段，分别要动哪里（都在 `src/persist.zig`）

| 我做了什么 | 必须登记 | 要不要抬版本 | 不登记的后果 |
|---|---|---|---|
| **加了字段** | `introducedVersion(T, "field", ver)` | 不要 | 旧档读到垃圾值（或整体错位） |
| **改了类型** | `changed_fields`（`old_T` / `changed_in`；旧刻度不同再加 `legacy_scale`） | 要 | 旧档按新类型解释 → 数值/字符串全乱（v9 的 `bpm` 事故） |
| **删了字段** | `removed_fields`（**只跳过、不分配**） | 要 | 多跳/漏跳一个字符串 → 后面字段**整体错位且不报错**（V36 实测） |
| **改值域 / 语义 / 默认值** | 视为“改类型” | 要 | 静默改变老工程的听感 |
| **存档里按序号存的枚举**（`SavedBinding.target_kind`、`Unit` 等） | 只许在**末尾追加** | 追加不要；重排/删除要 | 老档全指错目标 |

### 验证：三条缺一不可

1. **守门测试**——每加/删一个字段，加一条“清单必须**刚好**是这几条”的测试
   （例：`persist: v12（V34）媒体字段清单——removed_fields 必须刚好补上 v13 删掉的那几个`；
   V36 实测：多登记一个字符串 → `synth` 被读成 `sf2_path`）。
   登记表**不报错**，漏一条只是“能打开但内容不对”，可能几个月后才被用户发现。
2. **旧档矩阵**——用**每个已发布版本**各留一份工程（现成样本在 `workspace/user/测试工程/back/`：v6 / v10 / v11），
   外加一份“多音符 + 多个音频片段 + VST3 + SF2 + 鼓组”的复杂档。
3. **`--check-save` 过一遍**（不需要开 GUI，发布前必做）：

   ```bash
   Sawdust.exe --check-save="C:\path\某工程.saw"
   # 版本 v11（当前 v13）  文件 198970 字节
   # ✓ 读档 OK：bpm=80.0 样式=13 音符=12994 片段=1 乐器=7 通道=2 …
   # ✓ 可升级到 v13：重写 198989 字节      ← 退出码 0 才算通过
   ```

   发布后**再**用新 exe 手动打开这些档，确认音符 / 片段 / 乐器 / 混音都在。

## 5. 发版清单（维护者）

1. **版本号两处一起改**：
   - `src/app.zig` 的 `app_version`（显示用，如 `"V36"`，帮助页的「关于」会显示它）；
   - `build.zig.zon` 的 `.version`（包管理器语义化版本，如 `"36.0.0"`，必须 `x.y.z`）。
2. `zig fmt` → `zig build` → `zig build test`；**再用 `-Doptimize=ReleaseFast` 跑一遍 `zig build test`**
   （未定义行为这类问题往往只在优化构建下才暴露）。
3. 产物：
   - Windows：`zig build -Doptimize=ReleaseFast` → `zig-out/bin/Sawdust.exe`
   - Linux：`zig build -Dcpu=baseline -Doptimize=ReleaseFast`
     （**`baseline` 才能分发**；`-Dcpu=native` / `x86_64_v3` 只在本机用，老 CPU 上会崩）
4. 校验：两个二进制里都能搜到版本串；Linux 用 `ldd` 确认只依赖系统库（X11 / libc / libm …）。
5. 公告必须写清：本次更新、**存档版本有没有变**（变了要说明"旧档会弹「备份并升级」、回退用 `.bak.saw`"）、SHA256。

## 6. 目录约定（放东西的地方）

| 想放什么 | 放哪 |
|---|---|
| 运行期数据（设置 / 预设 / 缓存 / 日志） | `<exe 同目录>/data/`（程序自己管） |
| 草稿、生成物、调试数据、导出的音频 | `tmp/` 或 `workspace/`（已被 gitignore） |
| 构建产物 / 缓存（**不要提交**） | `zig-out/`、`.zig-cache*/`（已被 gitignore） |
| 设计文档 / 取舍记录 | `docs/<主题>.md` |
| 踩坑记录（**AI 维护**，人按需搜） | `docs/pitfalls.md` |

## 7. 文档索引（`docs/` 下各主题文档）

各功能的设计取舍都在 `docs/` 下；这里按文件名排序一览（链接相对仓库根）：

- [`audio-files.md`](docs/audio-files.md) —— 音频文件与采样器：波形缓存 / 内存账
- [`audio-output-export.md`](docs/audio-output-export.md) —— 音频输出后端与离线导出（WAV / MP3 / FLAC / OGG）
- [`automation.md`](docs/automation.md) —— 自动化（参数曲线）：点 + 每段插值 / 两种编辑视图 / 存取与历史纪律
- [`bpm-automation.md`](docs/bpm-automation.md) —— BPM 自动化：文档 BPM / 有效 BPM / 逐绑定平滑
- [`drag-snap.md`](docs/drag-snap.md) —— 拖动 / 吸附 / Alt 细调 / Ctrl+Q 绝对量化（八条不变式 / `GridRebase` 量化与重锚 / 橡皮筋与饱和点 / 手势路径对照表 / §9 量化两步法）
- [`drumkit.md`](docs/drumkit.md) —— 鼓组插件设计
- [`file-dialogs.md`](docs/file-dialogs.md) —— 文件对话框：方案与决策记录
- [`linear-refactor.md`](docs/linear-refactor.md) —— 线性工作流改造（轨道 + 片段）设计稿
- [`linux.md`](docs/linux.md) —— Linux（X11）支持：依赖 / 已知差异 / 待办
- [`midi-cc-model.md`](docs/midi-cc-model.md) —— MIDI CC 与调制模型（参数 / 源 / 映射三层；设计稿、未实现）
- [`note-lane.md`](docs/note-lane.md) —— 力度 / 声像编辑轨
- [`pianoroll-hit.md`](docs/pianoroll-hit.md) —— 命中判定（像素容差 `noteAtMousePx` / 边缘热区 / 手势帧序瞬移 / 播放列表片段命中与叠放轮换）
- [`pitfalls.md`](docs/pitfalls.md) —— 踩坑与不变量清单（**AI 维护**的高密度清单，人类按需全文搜）
- [`plugin-hosting.md`](docs/plugin-hosting.md) —— VST3 宿主
- [`recording.md`](docs/recording.md) —— 录音（输入源 / 监听 / 干声落盘 / 低延迟与往返延迟实测；Step 1–6 已落地）
- [`resources.md`](docs/resources.md) —— 内存 / CPU / 二进制体积账本（池化现状 / 优化 backlog / 发布口径矩阵 / `.rodata` 初值镜像坑）
- [`save-format.md`](docs/save-format.md) —— 存档格式与版本迁移（版本矩阵 / 字段登记表 / 默认值冻结表 / 历史事故）
- [`scheduler-protocol.md`](docs/scheduler-protocol.md) —— 播放中编辑的调度与释音协议（不变量 / 事件生命期 / 重扫门控 / 诊断字段）
- [`sf2.md`](docs/sf2.md) —— SF2 原生支持（规范依据 / 支持矩阵 / 已知限制）
- [`shared-controls.md`](docs/shared-controls.md) —— 共享控件：右键菜单面板 / 浮动窗口外壳
- [`song-pat.md`](docs/song-pat.md) —— SONG / PAT 双模式（两个播放域 / 锚片段与白环 / 切换映射表 / 幽灵游标 / 点片段带游标 / 手工回归清单）
- [`timeline-scrollbar.md`](docs/timeline-scrollbar.md) —— 时间轴滚动条
- [`ui-scaling.md`](docs/ui-scaling.md) —— UI 缩放（DPI）：逻辑像素单点乘算 / 字体按 DPI 光栅化 / 设置页滑块 + 自动检测 / 15 s 后悔窗口
- [`units-3840.md`](docs/units-3840.md) —— 网格与时间分辨率（960 PPQN = U 3840；四族网格档位 / 整除上限 / 存档 v9 迁移 / 实机问题录）
- [`zig-017-migration.md`](docs/zig-017-migration.md) —— Zig 0.17 迁移实录

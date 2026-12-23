# 工程存档格式与版本迁移——设计文档

> 实现：`src/persist.zig`（序列化）、`src/main.zig`（读写/升级路径）。
> 迁移流程参考 SkyNet（`C:\Users\32182\Develop\SkyNet`，`src/db.zig` 的
> `probeVersionMismatch` / `migrateIfNeeded` / `backupBeforeMigrate` 模式）。

## 当前版本（**改本文任何内容前先看这里**）

| 格式 | 当前版本常量 | 含义 | 已发布？ |
|---|---|---|---|
| **`.saw`（唯一工程格式）** | `persist.binary_version = 14` | v14 = 新增 `SavedMixerChannel.capture`（录音输入设备/端口/单双声道/监听/录音开关 `record_enabled`）；v13 = **媒体定位**（绝对路径 + **锚点表** `anchors` + `fp`/`file_bytes` 指纹 + `dur_ms`；**删掉 v12 的 `*_rel`**）+ 片段长度语义 `SavedClip.edges_trimmed` + 删废弃 dB 显示单位；v12 = 媒体定位首版（含 `asset_path_rel`/`path_rel`/`sf2_path_rel`）= **V34 发布格式**；v11 = SF2 字段/`bend_range`/`name_custom`；v10 = `pitch`；v9 = U 96→3840 + 自动化整套 + 清格式 | v9/v11/**v12（V34）**/**v13（V36）**/**v14（V37）** ✅ 已发布：旧档靠字段门控 + `removed_fields` 读入 |

> **工程存档只有二进制一种**。JSON 工程通道（`toJson`/`fromJson`、"导入 JSON"“导出 JSON”）
> 已在 v9 这一轮**整条删掉**——理由与经过见「v9 清格式」节。预设、`settings.json` 仍是 JSON，
> 那不属于工程存档。


### 版本矩阵（各版本到底装了什么 / 读取时怎么处理）

| 二进制版本 | 引入内容（引入于 main 的哪个提交） | 读到旧档时 |
| --- | --- | --- |
| v5 | 首版二进制（`f4a7960`） | 字段门控跳过后加的；步域 **×40** |
| v6 | 鼓组 VST3 层 / 音频片段（`audio_style`/`trim_*`）/ `audio_styles`（`85f9bad`、`767c11e`） | 同上 |
| v7 | `Project.instrument_order`（乐器上下移，`c47a6c3`） | `×40` + `instrument_order` 缺失 → 空（按槽位顺序） |
| v8 | 音符/片段静音 `muted`（静音体系那一轮） | `×40` + `muted` 缺失 → `false` |
| **v9** | **自动化整套**（`auto_lanes`/`auto_bindings`/`auto_sel`）+ `SavedBinding.smooth_ms·invert·param_id·target_slot` + `SavedInstrument/SavedMixerChannel/SavedEffectSlot/SavedDrumLayer.uid` + **单位 U 96→3840** + **清格式**（删 5 个死字段、`bpm` 改 f32、删 JSON 通道） | 不发迁移（已是新单位） |
| **v10** | 纯新增：`SavedInstrument.pitch`（弯音位置） | v9 档：不读（取默认 0.5） |
| **v11** | `SavedInstrument.bend_range` / `name_custom` + **SF2 字段**（`sf2_path`/`sf2_bank`/`sf2_program`/`sf2_sig`） | v10 档：不读（取默认）——**漏登就整档错位**（实测：真实 v10 工程打不开） |
| **v12** | **媒体定位**：`SavedAudioStyle.fp/file_bytes/dur_ms/name_custom`、`SavedDrumLayer.fp/file_bytes/dur_ms`（+ 当时还有 `*_rel` 相对字段，**v13 已删**） | v11 及以前：这些字段跳过 → `fp = 0`、`file_bytes = 0`、`dur_ms = 0`（不参与指纹/尺寸/时长匹配）、`name_custom = false`（会随换文件自动改名）；旧档 `path` 若是相对路径 → 读取时当 project 相对项拼 base_dir。**无需迁移函数**（值域没变，只是多一种写法） |
| **v13** | ① **路径锚点表**（相对路径的**唯一**表示）：`SavedDrumLayer.anchors`+`plugin_anchors` / `SavedAudioStyle.anchors` / `SavedInstrument.sf2_anchors`+`plugin_anchors` / `SavedEffectSlot.plugin_anchors`（`(base,rel)` 列表：`project` / `app_data` / `user_data`）；**同时删掉 v12 的 `*_rel`**（与 `project` 项完全重复）；② **`SavedClip.edges_trimmed`**（片段左右端点是否被用户拉过 → 端点未拉过的随音符自动加长）；③ **删 `view_lane.Unit.db`**（后面成员序号前移）。**V36 正式发布格式** | ① v12 及以前：锚点字段跳过 → 空表；**v12 的 `*_rel` 已在 `removed_fields` 里登记**（`added_in=12 / removed_in=13`）→ 读 V34 档不会错位，**但值丢弃**（只剩绝对路径；失效则进重定位面板）；② `edges_trimmed` 缺失 → false（= 长度派生，与旧行为一致）；③ `display_unit` 走 `remapDisplayUnitLegacy`（旧 2→0、旧 3..6 → −1） |
| **v14（当前，V37 发布格式）** | 纯新增：`SavedMixerChannel.capture`（输入设备/端口/单双声道/监听/录音开关 `record_enabled`；不进撤销历史，只随工程保存） | v13 及以前：整个 `capture` 跳过 → 无输入源、监听/录音开关默认关 |

> **v9 已随正式版发布 → 格式冻结**。旧档已经在用户手上，所以：
> - **只加字段**（旧档填默认）→ 登记 `introducedVersion`；若当前版本已发布，必须抬 `binary_version`（如 v14→v15），不必写值迁移；
> - **其他任何改动**（改语义、调顺序、删字段、改类型）→ **必须抬 `binary_version`**
>   并写迁移函数。

> 关键事实（免得再误判“空造版本”）：**v6/v7/v8 都是 main 真实发布过的**（v18 写 v8）。
> automation 分支只新增了 **v9** 一个版本。读 v5–v8 时的 ×40 与字段默认值全在
> `fromBinary` 一个入口里（`ver < 9 → migrateUnitsToV5`），**没有逐版本补丁函数**——
> 这正是想要的形式：**加字段 = 登记一行；改语义 = 写一个迁移函数**。

### 什么时候开始写“旧版→新版”补丁（判断标准）

字段的**三种变化**各有一张登记表，外加“语义/值域变”才写迁移函数：

| 变化 | 登记位置 | 读旧档时的动作 |
|---|---|---|
| **新增字段** | `introducedVersion(T, "field")` | `ver < intro` → 不读，取声明默认值 |
| **类型变更**（同名不同类型） | `changed_fields`（`owner`/`name`/`old_T`/`changed_in`[/`legacy_scale`]） | `ver < changed_in` → 按 `old_T` 读，再转成当前类型（`legacy_scale` = 旧档数值刻度，见 §v9 第 5 条） |
| **含义/值域变更** | 读入唯一入口的迁移函数（先例：`migrateUnitsToV5`） | 读完后统一换算 |

- 三张表都是**编译期表**（`inline for` + comptime 匹配），不加运行时开销；
  漏登记的后果都是“字节错位 → `CorruptProject`”，所以每张表都要配**旧布局往返测试**
  （`toBinaryAtVersion(…, N)` 会对称地写旧布局：补写已删字段的零值、按旧类型写）。
- **发布新版二进制之前**必须做的三件事（已就位）：
  1. `probeVersion()` 能探出旧版本号（看 `SAWD` 魔数后的版本字节）——测试 `probeVersion` 守着；
  2. 打开旧档 → **备份 `.bak.saw` + 原地升级**（`performUpgrade`）；
  3. “版本过新”要拒绝并提示（不能让新版存档悄悄丢字段）。


**当前迁移链**：二进制 `v5..v8 → v9`（字段跳过/读掉/类型转换三张表 + 值域换算）。
升级永远 **单向**：打开旧档 → 弹窗“备份并升级”→ 改写为当前格式（见末尾章节）。

## 宗旨

- **存档必须能被未来的自己读出来**：格式的每条规则都要写在这里，包括“为什么删这个字段”。
- **不承诺可被第三方解析**：工程存档只此一种（二进制 `.saw`）；需要跨 DAW 搬运的内容
  （MIDI 导出、WAV 导出）单独做，不从存档格式上找补。

## 历史：现状事实（file_version = 3 时代）

> 本节是当时（JSON 时代）的实测记录，保留作历史；**工程存档的 JSON 通道已于 v9 删除**，
> 只作为“当年为什么走 ⼆进制”的依据留在这里。

- 存档 = **带 `whitespace = .indent_2` 的缩进 JSON**（`persist.toJson`）：
  一条音符约 5 行 ≈ 100 字节（`project.saw` 实测）；
- **插件状态 = base64 文本**（`plugin_state` / `plugin_state_ctrl`，+33% 且不可免——JSON 里放不了原始字节）；
- `Note` 已有字段省略的 `jsonStringify`（velocity/pan 为默认值时不写——实测老档可见）；
- `track_names` / `pattern_names` 为**密集-稀疏数组**（填 `""` 到最大命名行号）；
- `track_muted` 已是稀疏列表（`[]i32` 排序）——**其他稀疏化的参照样式**。

## 一、轨道名稀疏化（已拍板：方案 A）

```jsonc
"track_name_rows": [1, 500],     // 与 names 同长、升序、行号唯一
"track_names": ["鼓", "Bass"],   // 只含"用户命名过"的行；空串不允许出现
```

**为什么 A 最干净**（对比对象数组方案 B）：

1. 两个平行数组都是反射序列化器的**原生类型**（`[]i32` + `[]const []const u8`），
   序列化/反序列化零自定义代码；
2. 每条**零元数据开销**（B 每条约多 ~15 字节键名），深行命名的最坏情况从 3.5KB 噪声 → 0；
3. 与 `track_muted` 同型，加载侧"压缩/拆开"逻辑可共用模式。

**不变量（加载时校验，违反则修复/拒绝）**：`rows.len == names.len`、升序、名字非空。
（手改 JSON 的自由度带来的唯一风险就是两数组不同步——文档化 + 加载校验。）

**读取旧档的垫片**（兼容虽不承诺，但此垫片 5 行，建议保留）：无 `track_name_rows`
字段时，把旧密集数组按"跳过空串"派生出行号。

**第二梯队**：`pattern_names` 同样稀疏化（行号 = 样式号；注意样式删除会重编号，需重映射）。

## 二、JSON 瘦身清单（讨论已定，按序实施）

1. **手写序列化器**（推荐首做）：骨架保留缩进、**大数组每条一行紧凑**——
   音符 ≈ 55B、片段 ≈ 60B（现 ~100B），**总量 ≈ -45%**，仍逐行可读可改；
   顺带拿回浮点格式/字段省略/键序的完整控制权（取代逐类型 `jsonStringify` 的拼凑）。
2. **浮点三位小数**（`{d:.3}`）：velocity/pan/volume 的 f32 全精度文本（12 字符）→ 6 字符；
   加载侧本来就有 clamp，三位小数足够。
3. **默认值省略覆盖度补齐**：clip / instrument / mixer 各类型对齐 Note 的做法
   （offset、选中位、muted 等默认值不写；反序列化端 std.json 对缺省字段填默认 ✓）。
4. **base64 插件状态**：JSON 时代接受（+33%）；真解留给未来二进制默认格式。
   **不做 sidecar 旁挂文件**（破坏"单文件带走"）。

## 三、版本迁移（照 SkyNet 模式，**只在打开存档时检测**）

```
打开存档
  └─ 探针读 version（轻量：只取顶层 version 字段，不全量解析）
       ├─ version == file_version        → 正常加载
       ├─ version >  file_version        → 拒绝打开（弹窗："存档版本比程序新"）
       └─ version <  file_version        → 弹窗："检测到旧版存档（vN）。
                                            是否备份并升级？【备份并升级 / 不打开】"
             ├─ 否（不打开）              → 什么都不做（原文件零接触）
             └─ 是 →
                  ① 内存中跑完整条迁移链（注册表 {from, fn} 逐级 v→v+1；缺路径→拒绝）
                  ② 新内容先写为 `<原名>.tmp`（**动原件之前**——写失败则原件未被碰）
                  ③ 备份 = **重命名**原件 → `<原名>.bak.saw`（同目录；占用则 `.bak.2.saw`…）
                  ④ 提示："旧存档已备份为 xxx.bak.saw"；
                  ⑤ 重命名 `.tmp` → 原路径（收尾替换，与③相邻、纯元数据操作）
                  ⑥ 走正常加载路径（clamp/修复照旧）。
```

**为什么备份用重命名而不是复制**（“迁移后写回原路径”前提下，用户拍板）：

- 复制方案 = “读 + **整写一份备份** + 写回”共两份满量 I/O；重命名方案 = “读 + 写 tmp +
  两次重命名”只有**一份满量写**——省一整份文件大小的 I/O（插件重的存档可达数十 MB）；
- 峰值磁盘占用：复制 = 3 份（原/备份/新）、重命名 = 2 份（旧即备份，新在 tmp）；
- **同名替换本来就需要把原来的移开**——重命名把“备份”与“腾位”合为一步；
- 一致性：SkyNet 的 `backupBeforeMigrate` 正是重命名（`<base>.old.db` …），模式同源；
- 失败语义：①②失败 → 原件未动；③之后失败 → 原路径暂时无文件，但 `.tmp`（完整新内容）
  与 `.bak.saw`（完整旧内容）俱在，改名即恢复（窗口 = 两次相邻重命名之间，极小）。
  Windows：同目录重命名有效；文件句柄已在读档后关闭。

**迁移函数准则**：

- 只做**结构升级**（字段搬迁/形状变化），不做业务修复（那是加载路径的事）；
- 每步一个函数、只认识"从 vN 到 vN+1"一件事，可单测（构造 vN 的 `Project` → 断言 vN+1 形状）；
- 迁移链跑完后 `version = file_version` 再验证一遍（防漏步）。

**第一个实例（轨道名稀疏化，v3 → v4）**：旧密集 `track_names`（含空串）→ 派生
`track_name_rows` + 压缩数组；这正是上面"读取垫片"升格成的正式迁移函数。

## 四、未决项（实现时定夺）

- 备份方式：**已定 —— 重命名**（理由见上；与“写回原路径”配套）；
- 迁写目标：**已定 —— 写回原路径**（用户明确同意升级；`.tmp` + 重命名收尾）；
- 对话框形态（现有模态基建沿用：`.save/.cancel` 两键即“备份并升级/不打开”）；
- 探针的轻量实现细节（JSON：扫描顶层 `"version"` 键值，避免全量 `parseFromSlice`）。

## v4 未发布——定型自由度（本轮决定）

- 实测：现存档案中只有**一份真实 v4 文件**（VST示例原件，4.1MB，内部产出、从未发布）；其余全部为 v3（含其两份“- 副本”）。
- 结论：v4 仍是内部版本，定型前可自由改形（密集打包/编码/字段省略都在定型这一刻一次合入），**无需 v4→v5 中间跳版本**。
- 迁移承诺只针对 v1/v2/v3 已发布存档：终版发布时做"任意旧版 → 终版一跳"的弹窗迁移（链式对齐代码可保留，UI 层面是一次操作）。
- 兼容性夹具（真实存档）：
  - tmp/测试工程/VST示例(Vital+SFLT)-lulls[3]v4.saw（**唯一真实 v4**，4.1MB，含 VST 插件状态——定型前最后一个自产 v4 样本）
  - tmp/测试工程/VST示例(Vital+SFLT)-lulls[3]v4 - 副本.saw（其 v3 前身，**含 VST 状态 blob**——v3→终版迁移的真正金夹具）
  - tmp/测试工程/lulls[3].saw（v3）
  - tmp/测试工程/[示例工程]lulls[3]v4.saw（v3，3580 notes，无插件）
- 批次顺序（用户拍板）：① 池化动态 → ② 默认二进制 + 迁移弹窗 → ③ JSON 导入/导出完善（手写序列化器降级为"可读+diff 友好"目标，base64 仅对 JSON 通道有意义）。

## v4 定型审计（实测于 [示例工程]lulls[3]v4.saw，571KB / 3580 notes）与执行计划

### 结论：现在的写法 = "反射全写，几乎无省略"
证据（从真实文件统计）：
- Note：7 个键**全部**写（含默认 velocity=100、pan=64、pattern=0、instrument=0）；
- 乐器：空 preset_name、muted:false、key_mode:0、midi_channel、空 kit{pads:[]} **都写**；
- SynthParam 块：4 个振荡器 × 6 字段 + ADSR + 2 滤波器 **全量写**（kit 层也各带一份）；
- 浮点全精度：`0.3500000238418579` 这种 17 字符怪兽到处是；
- 工程级：`legacy_units_per_bar`（v1 兼容，永不需要再写）、`pattern_count`（names 非空时冗余）都写；
- 唯一的省默认先例：`SavedClip.jsonStringify`（offset=0 不写）——**已有机制，只是没铺开**。
- 更正：plugin_state 早已是 **base64 文本**（b64Encode/state 池），无需再改。样本文件无插件字段
  是因为它保存于 v3 时代，不是省略。

### 瘦身清单（v4 定型，逐结构省默认；机制照抄 SavedClip 的 jsonStringify）
1. **SavedNote**（收益最大，笔记占 79%）：velocity=100 / pan=64 / pattern=0 / instrument=0 不写 → 每条省 ~45 字符；
2. **SavedSynth**：默认值字段不写（osc 缺省项、filter 缺省、ADSR=默认）；浮点 3 位小数格式化；
3. **SavedInstrument**：空串（preset/plugin×3）不写；kind=0/key_mode=0/muted=false 不写；空 kit 不写；
   鼓组（kind=1）不写 synth 块、合成器乐器不写 kit 块；
4. **SavedEffectSlot**：bands 仅 EQ；p 全 0 不写；空串不写；enabled=true/mix=1.0 不写；
5. **SavedMixerChannel**：空 name / muted=false 不写；effect_count 省略（= effects.len，旧档兼容读取保留）；
6. **Project**：legacy_units_per_bar 永不写；pattern_count 仅当 names 为空时写；
   全局浮点（volume 等）3 位小数；
7. 浮点格式化规则：手写 stringify 里统一 `{d:.3}`（f32 存 3 位足够——听感/参数分辨率都远超）；
   需保证 roundtrip 测试用近似比较（现有测试已用 expectApproxEqAbs）。
   预期：571KB → ~250-300KB（优化 JSON）；再去二进制 ~60-80KB。

### 执行顺序（建议）
① **结构级省默认 + 精度**（本清单 1-7，逐结构实现 + 往返测试；= "JSON 瘦身"的真正形态，
   也是 v4 定型动作——定型后 v3→v4 内容不再变）；
② **默认二进制（v5）**：typed/varint/raw blob 逐字节编码；JSON 转为导入/导出通道
   （瘦身后的 JSON 兼作可读/diff 友好的存档格式）；探针按魔数分发；
③ **迁移弹窗流程**：v1/v2/v3 老档 → 终版一跳（探针/备份 .bak.saw/UI）；发布前做，独立于①②。
## 续66：JSON 瘦身（v4 定型）完成——实测 71.9%

- 机制：per-结构 jsonStringify 省默认 + 全 f32 3 位小数（去尾零）；解析侧靠
  既有默认值天然兼容两种形态（旧全量档 / 新瘦身档都能读）。
- 覆盖：SavedNote（默认 pattern/instrument/velocity/pan 省略）、SavedOsc/Filter/Synth、
  SavedInstrument（空串/默认枚举/空 kit 省略；鼓组不写 synth、合成器不写 kit）、
  SavedDrumLayer/Pad/Kit、SavedEqBand（3 位小数）、SavedEffectSlot（bands 非空即写、
  全零 p 省略、空串省略）、SavedMixerChannel（effect_count 省略 = effects.len）、
  Project（legacy_units_per_bar 永不写、pattern_count 仅无名时写、空数组省略）。
- 修正：SavedNote.pattern 补默认 0（省略该字段需解析默认）；preset 顺序测试锚点
  attack → osc（attack 缺省时不再必然出现）。
- 实测（[示例工程]lulls[3]v4.saw）：571,436 → 410,902 字节（71.9%）。
- 剩余大头：**逐字段缩进排版**（每条 note 仍是多行）——"数组每条单行紧凑"是下一个
  大项（~再 -30-40%），归入二进制前的紧凑排版/手写通道；пресets 文件同受益（同结构）。

## 默认值冻结表（v4 定型——**改任一值 = 破坏性格式变更，须版本号+迁移**）

> 写入侧"省默认"与解析侧"缺字段回填"共用同一份默认值——它们是**格式规范的一部分**，
> 永不追随运行时默认（`model.default_velocity`、`SynthParams{}` 等）的改动：
> 运行时默认变了只影响**新建实体**（值与冻结默认不同 → 会被显式写出）；旧档照读冻结默认。
> 实现：velocity/pan/pattern_count 已用 persist 本地常量与 model 解耦。
> 绊线测试：persist.zig「冻结默认值」用例——改动任意默认值会当场红。

| 结构 | 字段 | 冻结默认 |
|---|---|---|
| SavedNote | velocity / pan | 100 / **0.5**（本地常量，与 model 解耦；v9 起 pan 是 0..1） |
| SavedNote | pattern / instrument | 0 / 0 |
| SavedClip | start / len / offset | 0（bar/len_bars：v1 专用，永不写） |
| SavedOsc | enabled / volume / waveform / unison / unison_detune / detune_power | false / 0.5 / 0 / 1 / 0.05 / 0 |
| SavedFilter | enabled / cutoff | false / 0.7 |
| SavedSynth | attack / decay / sustain / release | 0.05 / 0.30 / 0.70 / 0.30 |
| SavedDrumLayer | kind / gain / source_preset | 0 / 1.0 / ""（空省略） |
| SavedDrumPad | pitch / name / layers | 0 / "" / 空 |
| SavedInstrument | volume / pan / muted / mixer / midi_channel / kind / key_mode | 0.8 / 0.5 / false / 0 / -1 / 0 / 0 |
| SavedInstrument | name / preset_name / plugin_path / plugin_state / plugin_state_ctrl / plugin_cid | ""（空省略） |
| SavedEqBand | freq / gain_db / q | 1000 / 0 / 1.0 |
| SavedEffectSlot | kind / enabled / mix / p | 0 / true / 1.0 / 全 0 |
| SavedMixerChannel | volume / pan / muted | 0.8 / 0.5 / false |
| SavedMixerChannel | effect_count | 0（**派生 = effects.len**；写入省略，加载按 kind 推断） |
| Project | bpm / volume / time_num / time_den | 120 / 0.75 / 4 / 4 |
| Project | steps_per_bar | 96（= units_per_whole，坐标结构常量） |
| Project | pattern_count | 6（本地常量；仅 names 为空时写，其余省略） |
| Project | legacy_units_per_bar | 96（**永不写**——v1 迁移专用，加载用默认即最新） |

护栏（防漂移三件套，已就位）：
1. 本地冻结常量（velocity/pan/pattern_count 与 model 解耦）；
2. 冻结默认值绊线测试（改默认当场红）；
3. 全字段非默认往返测试（手写序列化漏字段当场红）。

待定（记录）：二进制成为默认保存后，JSON **导出**通道是否切"全量显式版"（自包含优先）
——实现=给 writer 加 verbose 开关；届时机拍板（见对话决策记录）。

## 决定（Z+）：省默认范围收窄——只留 Note（用户拍板）

**结论**：省默认**仅限 SavedNote 的四个字段**（pattern/instrument/velocity/pan）；
其余全部结构（Synth/Osc/Filter/鼓组/乐器/EQ/效果/通道/Project）**回退为反射全写**。
（SavedClip 的 offset 省略为既有设计，保留。）

**实测数据（[示例工程] 样本，571,436 字节）**：
| 方案 | 体积 | 代码量 |
|---|---|---|
| 全结构省默认 + 3 位小数 | 410,902（71.9%） | ~300 行手写序列化 |
| **Z+：仅 Note** | **429,687（75.2%）** | **~15 行** |
| 全量反射 | ~571,436（100%） | 0 |

Note 规则用 5% 的代码拿到了 88% 的收益（141.7KB / 160.5KB）——其余结构的省默认
在低频实体上只省 ~19KB，却背 250 行维护面。

**理由（写进决策，防翻案）**：
1. 低频实体（乐器/效果/通道，几十个）本来就没有体积压力；
2. **破坏性更新 × 省默认 = 复杂度爆炸**：将来改内置乐器/效果器的默认参数时，
   省默认的"缺失=默认"语义会把版本迁移搅成一团（用户核心论据）；
3. 二进制（v5）是体积主战场（~60-80KB 量级），JSON 是导出/归档通道——
   自包含（每值显式）对"带走"场景更友好，且 git diff 的收益仅在高基数的 notes 上显著；
4. Note 四字段的省略语义 = MIDI 世界最稳定的默认（100/64/0/0），且已冻死 + 绊线测试。

**保留的护栏**（无论范围如何都有效）：冻结默认值表（解析侧缺字段回填仍依赖它）、
绊线测试、全字段非默认往返测试（deepEq）、Note 四字段的往返回归测试。

## v5 二进制（默认保存）——**已落地**（319/319 绿）

### 格式
- 布局：magic "SAWD" + u8 版本(5) + 载荷；载荷 = **comptime 反射编码**（全量字段，
  零逐结构维护——与 JSON 的 Z+ 策略互补：二进制不做任何省略）。
- 编码：整数 varint（有符号 zigzag）；bool 1B；枚举 varint；f32 原始 4B（本机序，
  仅承诺 Windows x64）；字符串/切片 = varint 长度 + 内容；optional = tag + 载荷。
- **特殊字段**：plugin_state / plugin_state_ctrl（base64 文本）→ 解码为 raw 字节
  （tag 0=空 / 1=raw / 2=非法回退原文）——省 25%。
- 读取严格：magic/版本校验 + 全量消费（尾部垃圾=错误，防截断/错位静默）。

### 接线
- 保存（main 保存路径）：toBinary（**默认**）；打开（loadProjectFromPath）：parseAuto
  （magic 前缀 → 二进制；否则 JSON v1–v4 旧档——**旧档照常直接打开**）。
- JSON 保留为导入/导出通道（toJson/fromJson 原样保留）；presets/settings 仍 JSON。
- fromBinary 返回值与 fromJson 同型（std.json.Parsed，内部 Arena）——调用方零差异。

### 实测
| 文件 | JSON 原 | v5 二进制 | 比例 |
|---|---|---|---|
| [示例工程]（纯 MIDI） | 571,436 | **40,321** | **7.1%** |
| VST示例（Vital+SFLT） | 4,104,098 | **2,693,940** | 65.6%（含 raw 插件状态 ~2.6MB） |

### 测试
- v5 往返（代表性子结构 + 全字段工程 + 空工程；复用 deepEq/expectBinRoundtrip）；
- base64→raw 通道 + 非法回退保真；
- parseAuto 双识别 + magic 严格性（尾部垃圾/版本不符 → 错误）。

### 仍待
- **③ 迁移弹窗流程**（v1/v2/v3 老档打开时探针/备份/提示——发布前做）；
- （可选）JSON 导出/导入 UI 入口；presets 是否二进制化（后话）。

## ③ 迁移弹窗流程 + JSON 出入口——已落地（320/320 绿）

### 打开旧档（③ 迁移流程）
- 判定（`loadProjectFromPath`）：非二进制（无 SAWD magic）→ `probeJsonVersion` 探针：
  - v > 4（JSON 声称过新）→ toast 拒绝；
  - v == 4 → 直接加载（当前 JSON 形态，无需迁移）；
  - **v1–v3 → 弹窗「这是旧版存档（vN），升级为最新格式？」**（备份并升级 / 取消）。
- 确认 = `performUpgrade`：读 → `parseAuto` 内存迁移链 → import → 写 `.tmp` →
  原件**重命名**为 `.bak.saw`（碰撞 `.bak2.saw`…）→ `.tmp` 重命名回原路径 →
  登记路径 / 重置历史基线 / 标记已保存；危险窗口 = 两次相邻重命名之间。
- 取消 = 不打开（原文件不动）。任一步失败 = 保留原件 + 清理 tmp + toast 报错
  （替换失败还会尝试把备份改回原名回滚）。
- 二进制（v5）文件直接加载，无弹窗。

### JSON 出入口（**已删除**——v9 清格式时移走）

> 历史：二进制 v5 落地后，设置窗口曾有「数据交换」区（“导入 JSON…”“导出 JSON…”），
> 用于跨 DAW 迁移。**v9 这一轮整条删除**（用户拍板：两份格式=两份维护面，不划算），
> 现在 `.saw` 只认二进制，`loadProjectFromPath` 遇到非 `SAWD` 文件直接拒绝。
> 跨 DAW 搬运走 MIDI / WAV 导出。

### 待办记录
- **预设二进制化：暂不做**——等出现"存了**一亿个预设**把硬盘存爆"的疯狂用户反馈再议
  （用户拍板，原话记录）。预设仍为 JSON（结构与 persist 同族，将来要切成本很低）。
## v5 → v6：二进制布局版本纪律（2026-10-19 事故）

**事故**：v5 二进制首版（`f4a7960`）之后，`SavedDrumLayer`（层 VST3 字段）、`SavedClip`
（音频片段字段）、`Project`（`audio_styles`）都**追加了字段但没递增 `binary_version`**
→ 10/18 及更早的工程用新代码读取时字节错位，报 `integer does not fit in destination type`
后 panic（GUI 里表现为进程直接退出，无任何提示）。

**规则（不变量）**：任何 `Saved*` / `Project` 字段的增删或调序 —— **必须**递增
`persist.binary_version`，并在 `legacyV5Skip` 同类的兼容表里登记新增字段。

**v6 实现**：
- `binary_version = 6`；
- 读档支持 **v5 旧布局**：`BinReader.legacy_v5` → 按 `legacyV5Skip(T, 字段名)`
  **跳过读取** v5 之后追加的字段（保留声明默认值），从而与旧字节流严格对齐；
- 写档永远写当前版本；测试用 `toBinaryLegacyV5` 生成旧布局字节做回归
  （`persist: v5 旧布局兼容读`）。
- 未知/更高版本 → `error.UnsupportedBinaryVersion`（上层给提示，不再 panic）。
## 存档版本纪律（硬性）

1. **一次提交只升一级**：禁止出现「v5→v6→v7」这种一次提交连跳两级的情况（版本号要能对应到一次可回滚的变更）。
2. **任何 `Saved*` / `Project` 字段增删/调序**都必须：
   - 递增 `persist.binary_version`，并
   - 在同一次提交里把新增字段登记进 `legacySkip(ver, T, field)` 跳过表（保证所有历史版本仍可读）。
3. 预发布期（v6 未对外）可以自由揉捻布局，但**只要有过"用 v6 保存过真实工程"的记录**，之后的改动就必须走第 2 条。

## 升级 = 单向迁移 → **打开时一次性"备份并升级"**

**事实**：旧版本 `fromBinary` 严格匹配版本号（`ver != 5 → UnsupportedBinaryVersion`）。
所以"用新版本保存一次"= **旧版 Sawdust 再也打不开这个工程**（数据不丢，但格式不可回退）。

**决策（用户拍板）**：与 JSON v1–v3 走**同一条**路径——打开旧格式时弹一次窗，
"备份并升级" = **立刻备份 + 立刻改写为当前格式**，然后加载新字节；"取消" = 不打开。
用户只做一次选择，不承担"什么时候会升级/什么时候要备份"的心智负担。

| 来源版本 | 处理 |
|---|---|
| `< 当前版本`（JSON v1–v4 / 二进制 v5） | 弹窗：**备份并升级 / 取消**；确认 → 复制 `<文件名>.saw.v<旧版>.bak`（重名自动加 `.2`/`.3`…）→ 以当前格式重写原文件 → 用新字节加载 |
| `== 当前版本` | 直接打开（零打扰） |
| `> 当前版本` | 拒绝并提示"请使用更新的 Sawdust"（不 panic） |

- 备份失败 / 改写失败 → toast 报错并**不打开**（原文件保持不动），绝不"升级到一半"。
- 备份只做一次；同名备份已存在则加序号，**不覆盖历史备份**。
- JSON v4 也弹窗：字段虽无迁移，但保存后同样变成不可回退的 v6 二进制，性质一致。

## v9：时间分辨率 U=96 → 3840（2026-11，960 PPQN）

**动机**：U=96（= 24 PPQN）做不出 1/64 / 1/128 网格，自动化精度也不够；
目标 **3840 = 960 PPQN**（主流 DAW 的常见上限档）。完整清单见 `docs/units-3840.md`。

**迁移方式（读入后一处统一换算，`migrateUnitsToV5`）**：源版本 `< 9` 时把**步域**字段 ×40
（i64 中间值 + 饱和，防手改极端值溢出）。

| 字段 | 域 | ×40？ |
|---|---|---|
| `Clip.start` / `Clip.len` / `Clip.offset` | 步 | ✅ |
| `Note.step` / `Note.len` | 步 | ✅ |
| 自动化曲线点 `SavedLanePoint.step` | 步 | ✅ |
| 冗余的 `Project.steps_per_bar`（仅当 == 96） | 步 | ✅ |
| `Clip.trim_start` / `trim_len` | **帧** | ❌ |
| `speed` / `audio_style` / `bpm` / `time_num` / `time_den` | 参数/索引 | ❌ |
| 乐器/效果器参数、调音台、各类索引 | — | ❌ |

**两个坑（已踩过并修）**：
1. `legacy_units_per_bar` 必须**冻结为 96**（v1 写档时的 U），**不能跟 `model.units_per_whole` 走**——
   否则 v1 档会先按 3840 换成步、再 ×40，多乘 40 倍；
2. JSON 必须**同步升到 `file_version = 5`**：JSON 是导入/导出通道，若仍写 v4，
   导出再导入就会被×40 两次。

**两个搬运过程中抳出来的冡（写在这里防再犯）**：
- **`steps_per_bar` 是派生量**（= `stepsPerBarFor(拍号)`）。它是步域字段 → 迁移里**一律 ×40**
  （不能只按 `== 96` 判定；3/4 档是 72）；而且**加载侧完全不信它**：
  `importProject` / `applyHistoryState` 直接由拍号推导。否则旧值会让
  `bar_w = spb × 480 / U` 错 40 倍——实测表现为“启动后一屏看到 70 小节”。
- **字段引入版本必须钉死**：`introducedVersion` 里原本把 `muted` 的引入版本写成
  “当前版本”（`binary_version`）——抬到 9 之后，旧 v8 档会被当成“无 `muted` 字段”
  而跳过它 → **字节错位**。现固定为 `binary_version_v8 = 8`（与 v6 同型）；
  新增测试用“写当前版本→版本字节改回 8→读”的路子守住这条。
- **v9 引入的字段**（统一钉 `binary_version_v9 = 9`）：
  `Project.auto_lanes` / `auto_bindings` / `auto_sel`（v8 发布版**没有**自动化整套——不登记就会在旧档末尾
    “多读三个字段”→ 字节错位）、`SavedBinding.smooth_ms`、`SavedBinding.invert`、`SavedBinding.param_id`
    （VST 参数自动化 v1）、`SavedBinding.target_slot`（v3：fx/kit 的子对象 uid）、
    `SavedInstrument.uid` 与 `SavedMixerChannel.uid`（**稳定 uid**：
    不落盘的话读档/撤销后 uid 重新编号 → 自动化绑定指向不存在的目标，“表面在、实际失效”）、
    `SavedEffectSlot.uid` / `SavedDrumLayer.uid`（v3：效果槽/鼓组层的稳定 uid——效果链插入删除、
    鼓组层增删会让**位置漂移**，绑定必须按 uid 引用）。
  测试改用 `toBinaryAtVersion(…, 8)` **真实写出 v8 布局**（不再“写 v9 再改版本字节”——那种做法在有 v9 新字段时必炸），
  曲线点 ×40 的迁移另用 `migrateUnitsToV5` 的函数级测试盖住。

**连带修的真问题**（U 变大后误差被放大 40 倍）：
- 导出时长：`exportAudioBegin` 原本“每步取整成整数帧再 × 步数”→ 改为 **f64 帧/步先乘后取整**
  （否则 240BPM 下 12.5 帧/步写成 12，整曲短 4%）；
- `App.framesPerStep()` 原来读的是给音频线程的原子镜像（`params.steps_per_beat`，
  由 `main` 每帧同步）→ 改为 **直接用 model 推导**；
- MIDI 导出 `export_tpq` 480 → **960**（不抬的话每步 0.5 tick，导出反而变粗）。

## 版本与兼容纪律（**未发布 = 不存在**）——它如何落到存档上

> 源头在 `AGENTS.md`（同名章节）。存档是这条纪律**最容易踩到的地方**，所以在这里再具体化一遍。

**判据永远是“是否存在真实文件”，不是代码里的版本号**：

| 状态 | 存档场景下的具体含义 | 该做什么 |
|---|---|---|
| 已发布 / 用户手上有文件 | 出过正式版本；或用户目录有该格式的 `.saw` | **必须**兼容 + 正式迁移（如 v8 → v9） |
| 未提交 / 未发布 | 只存在于当前工作树或 git 历史 | **零兼容义务**：可直接改形、改版本号，**禁止**为它编迁移 |

**本文件内的反面教材（2026-10 事故）**：v5 二进制追加字段却没递增 `binary_version`
→ 老工程字节错位 panic（见上一节）。结论：**“值要迁移”和“布局要版本化”是两件事**——
前者靠读入换算，后者靠版本号 + 字段跳过表，缺一个就会出事。

**每次改存档的检查单**：
1. 这个变更是否**动到已发布版本的字节/语义**？否 → 直接改，不造迁移。
2. 是 → 递增版本号（**一次提交只升一级**）+ 登记字段跳过表（布局类）或写读入换算（值域类）。
3. 两种都涉及 → **分两步提交**，别混在一起。
4. 无论如何：加一个**读旧档**的回归测试（本项目已有：v5 旧布局、v6/v7/v8 三布局、v8→v9 单位、v9 清格式往返）。

**v9 已随本版发布 → 格式从此刻起冻结**。以后任何改动（改形/加字段/改语义）都必须
**抬到 v10** 并登记迁移；别再在 9 上揉。

> 推论（排查时非常容易误判）：**开发中间状态产生的 `.saw` 不保证能被后续代码读回**。
> 实测过三类“看着像 v8/v9 却读不开”的文件，**它们都不是发布版**：
> ① 自动化分支早期（头部还写 v8，但 `bpm` 已是 f32）；② 其它 WIP 分支自造布局的档；
> ③ 清格式之前的旧 v9 内测档（含已删字段 / `pan` 还是 i32）。遇到 `CorruptProject` 先用
> `git show main:src/persist.zig` 对一下**该版本当时的字段布局**，别直接当迁移 bug 查。

## v9 清格式：删 JSON 通道 + 删死字段 + `bpm` 改 f32（2026-11）

**背景**：v9 开发期间尚未发布，所以下面这些都直接扣在 9 上；**已随本版发布并冻结**（不再回改）。

### 1. 工程存档只留二进制

删除 `persist.toJson` / `fromJson` / `probeJsonVersion` / `file_version` / 各结构的
`jsonStringify`/`parseFromValue` 分支；`parseAuto` 现在**只接受二进制**
（非 `SAWD` → `NotBinaryProject`）；设置窗口的「数据交换」区（导入/导出 JSON）一并删掉。

> `settings.json`、预设/音色库仍是 JSON——它们不是工程存档，不属本次范围。
> 跨 DAW 搬运用 MIDI / WAV 导出。
>
> **打开旧 JSON 工程怎么办**：读取器不恢复，只留一个**版本探针**
> （`probeLegacyJsonVersion`，见本文末「打不开存档一律弹窗」）——
> 提示用户用旧版程序（V16–V18）打开并另存为 `.saw`，再用本版操作。

### 2. 删掉的死字段（`removed_fields`）

| 结构体 | 旧字段 | 插在哪里 | 为什么删 |
|---|---|---|---|
| `Project` | `version: u32` | `bpm` 前 | JSON 时代的“文件版本”，二进制头里已有真版本 |
| `Project` | `steps_per_bar: i32` | `pattern_count` 前 | 由拍号推导，加载侧**从来不信它** |
| `Project` | `legacy_units_per_bar: i32` | `clips` 前 | 只服务 JSON v1 迁移 |
| `SavedClip` | `bar`/`len_bars: ?i32` | 末尾 | v1 兼容残留，读入时已被 `start`/`len` 覆盖 |
| `SavedLane` | `curve_kind: u8` | `points` 前 | 占位常量（恒 1） |

读 `ver < 9` 的档时按旧类型**读掉丢弃**；写测试旧布局时对称地补写零值。

### 3. `bpm` 的类型变更（`changed_fields`）—— **本次排查的主角**

main（v5–v8）的 `Project.bpm` 是 **`i32`**（整数 BPM），automation 分支为支持小数 BPM
改成了 **`f32`**，但**没登记**→ 旧档的 `bpm` 被按 4 字节 f32 读，后面全错位，
**发布版 v5–v8 全部打不开**。修法：`changed_fields` 登记 `{owner=Project, name=bpm,
old_T=i32, changed_in=9}`，读旧档时按 `i32` 读再转 `f32`（写旧布局测试时对称地
`@intFromFloat`，小数在 v8 档里会被截成整数——那是该版本的固有约束）。

> 教训：删字段会错位是被记住的，**“同名换类型”同样会错位**且更隐蔽（字段名还在，
> 迁移检查表看上去“没动过”）。以后改任何字段的类型，第一件事是往 `changed_fields` 添一行。

### 4. 实测（真实旧档，`zig build test` 外的临时探针，已删）

| 文件 | 版本 | 结果 |
|---|---|---|
| `【示例工程】lulls[3].saw` | v5 | ✅ bpm=112、3578 音符 |
| `【示例工程】lulls[2].saw` / `音频文件测试.saw` | v6 | ✅ bpm=105 / 120 |
| `VST示例(…)-lulls[3].bak3.saw` | v7 | ✅ bpm=112 |
| `VST示例(Vital+SFLT)-lulls[3].saw`（2.7MB）/ `project.saw` / `lulls[2]v2.saw` / `lulls[3]v4.saw` | v8 | ✅ 含 VST3 插件状态与鼓组 |
| `project2.saw` / `线性化.saw` / `自动化 - 副本.saw` | v8（分支中间档） | ❌ 预期：`bpm` 已是 f32 但头写 8 → 不属发布格式 |
| `15.saw` / `自动化.saw` | v9（清格式前内测） | ❌ 预期：含已删字段 |

测试覆盖改用二进制往返（`persist: v6 / v7 / v8 三种旧布局都能读` 里同时验
×40 迁移、字段门控、`bpm` 类型转换与小数保留）。


## 打不开存档一律弹窗（不再是右下角 Toast）

**实测反馈**：双击旧 JSON 工程 → 右下角 Toast 一闪就没了 → 用户以为「程序坏了」，
根本不知道发生了什么。现在 `loadProjectFromPath` / `performUpgrade` 的**每条失败路径**
都走**单按钮模态窗**（`ModalKind.notice`：标题「无法打开工程」+ 最多 4 行正文 + 「确定」，
`App.setNotice` / `clearNotice`，Enter/Esc/点击均可关闭）：

| 情况 | 正文（`\n` 分行） |
|---|---|
| 旧版 **JSON** 工程（v1–v5） | 存档版本过旧（旧版 JSON vN），本版已不支持打开。请用旧版程序（V16–V18）打开并「另存为」.saw，再用本版打开。 |
| 非工程文件 | 这不是 Sawdust 工程文件。需要二进制 .saw 存档（旧版 JSON 工程需用 V16–V18 转换）。 |
| 版本比本版新 | 存档版本过新（vN），本版打不开。请使用更新的 Sawdust。 |
| 只有 magic 的截断文件 | 存档被截断（只有文件头），无法打开。文件可能拷贝/下载不完整。 |
| 载荷损坏 | 存档无法解析：…（`parseErrorHint`） |
| 升级任一步失败 | 升级失败：…。原文件未改动。 |

- **只加探针，不恢复读取器**：`probeLegacyJsonVersion` 只读一个 `version` 字段，并要求
  同时出现工程键（`"clips"`/`"notes"`）——`settings.json`、预设 JSON 没它们，
  不会被误报成「旧版工程」。JSON 读/写通道保持删除。
- **为什么不直接做"只读导入器"**：多一份解析器 = 多一份维护面，而升级**只需一次**——
  旧版程序（V16–V18）都能打开 JSON 并写成 v6/v8 二进制，本版再升到 v9（链路已用真档验过）。
  将来若真要做，读端当年是纯反射（`std.json.parseFromSlice(Project, …)`）+ 44 行迁移链，
  成本约 200 行，写端永久不要。
- 另一个坑（本次踩到）：`probeLegacyJsonVersion` 里**不能**用全量 `parseFromSlice(Project)`
  ——已删字段会被 `ignore_unknown_fields` 吞掉，看上去"能解析"，但 v1 的
  `bar`/`len_bars`/`legacy_units_per_bar` 已经没了，迁移链无从下手。
- 回归测试：`main: 打不开的存档 → 弹窗（不是 Toast）：旧 JSON / 非工程 / 版本过新 / 升级失败`、
  `persist: 旧版 JSON 探针——只认工程（settings/预设不误报）`。

## 故障档案：v8 带鼓组工程读不了（`SavedDrumLayer.uid` 漏登记，2026-11）

**现象**：V18 升级产生的 v8 `.saw`（带鼓组）在新分支打开 → 弹窗「升级失败：存档无法解析」。

**根因**：v9 给 `SavedDrumLayer` 加了 `uid`（自动化按它引用鼓组层），但
`introducedVersion` 里 `SavedDrumLayer` 的**第一段**（v6 的 VST3/采样器字段）以
`return null` 结束，把后面那段 `SavedEffectSlot or SavedDrumLayer → uid=v9` 挡在门外 →
读 v8 档时多读了 `uid` 的 1 字节 → 后面全部错位（表现为 `SavedOsc.unison` 变成大 varint、
`waveform` 溢出 u8 → `CorruptProject`）。

**修法**：`uid` 登记进 `SavedDrumLayer` 自己那段；`legacySkip` 去掉
`comptime ... orelse return` 的写法（见 pitfalls）。

**验证（真实旧档）**：

| 文件 | 版本 | 结果 |
|---|---|---|
| `升级测试/1/【示例工程】lulls[3].saw` | v8（V18 升级，含 3 个鼓组层） | ✅ bpm=112 / clips=1 / notes=3578 / insts=7 / kit_layers=3 |
| `测试工程/【VST示例Vital+SFLT】lulls[3].saw` | v6（2.69 MB，VST3 状态） | ✅ bpm=112 / clips=1 / notes=3578 / insts=7 |

**教训（写进流程）**：`introducedVersion` 是**字节级契约**，写/读共用同一张表 →
漏登记是“自洽”的，往返测试发现不了；只有真旧档 + 专门断言 `legacySkip` 才拦得住。

### 5. `SavedNote.pan` 的值域变更（i32 0..127 → f32 0..1；`legacy_scale`）
**动机**：全项目统一"一个声像域"。旧档/UI/MIDI 各用一套（0..127 / L100-R100 / 0..1），
已经在悄悄出错：MIDI 导入 CC10=64 → `64/127 = 0.5039` → 按 L/R 百分比四舍五入后显示 **`R1`**。

**做法**（`changed_fields` 加了 `legacy_scale` 字段，默认 1）：

```zig
.{ .owner = "SavedNote", .name = "pan", .old_T = i32, .changed_in = binary_version_v9, .legacy_scale = 127.0 }
```

- 读旧档：`新值 = convert(旧值) / legacy_scale` → 64 / 127 = 0.5039；
- 读完后在 `fromBinary` 的唯一迁移入口再 `panFromMidi(...)` 把 **64 归成精确 0.5**（用户能"回正"）；
- 写旧布局（仅测试用）：`旧值 = convert(新值 × legacy_scale)`，float→int 走**四舍五入**
  （0.5 × 127 = 63.5 → 64；这也是 `bpm` 90.5 → 91 的行为）。

**同批变化**：`model.Note.pan`、`synth.NoteEvent/SchedEvent.pan`、`sequencer`、`snapshot`、
`view_note_lane` 全部改 0..1；`model.panFromMidi` / `model.panToMidi` 是**唯一**的
MIDI 换算处（导入 CC10 与读旧存档共用，导出 CC10 同源）。

## v13：媒体**路径锚点表** + 删废弃 dB 单位（2026-12）

两件事共用一次版本号，改动本身互相独立。

### 1. 路径锚点表 `anchors`（纯新增字段）

**动机**（用户场景）：用户习惯“往 exe 目录里丢东西”（mod 风格）——把
`presets/` + `drumkit/` + `samples/` 打包丢进 `data/`，或把 `.sf2` 丢进
`data/soundfonts/`，然后告诉对方“解压到 exe 目录就能用我配好的鼓组”。

旧口径只有「绝对路径 + 每个媒体一个 `*_rel` 字段（相对**工程**）」，而**预设是独立分发物**：
对它来说“工程相对”是发送方的工程目录，没有意义 → 这种分享过去基本靠绝对路径碰运气。
（v13 把相对路径**统一成锚点表**，`*_rel` 字段全部删掉。）

```zig
pub const SavedPathAnchor = struct { base: u8, rel: []const u8 };
// base: 0 = project / 1 = app_data（`<exe>/data`）/ 2 = user_data（预留）
```

- 挂在 `SavedDrumLayer.anchors` / `SavedAudioStyle.anchors` / `SavedInstrument.sf2_anchors`；
  预设（套鼓/乐器）与工程存档共用同一套媒体记录 → **改一处两边都受益**。
- **VST3 插件同样有锚点**（v13）：`SavedInstrument.plugin_anchors`、
  `SavedEffectSlot.plugin_anchors`、`SavedDrumLayer.plugin_anchors`——
  “工程和 `.vst3` 放一起打包”靠锚点表的 `project` 项；
  用户把插件丢进 `data/vst3/` 也能跟着工程/预设走（**默认**扫描配置里就含 `<data>/vst3` 与
  `<data>/soundfonts`——应用目录里用小写，与系统级 `Common Files/SoundFonts` 区分；
  用户删了不会重启复活）。
  与采样不同的是：**插件身份是 CID** → 命中后必须**加载并比对 CID**
  （`App.pluginIdentityOk`；不符 → 退役实例 + 标失败，不会静默接错插件）。
  探路径要接受**目录**（bundle 是目录不是文件；`MediaQuery.any`）。
- 解析顺序**固定**：`绝对 → project → app_data → user_data`（与列表排列无关，见
  `app.mediaCandidates`）；v12 以前的旧档 `path` 若是相对路径 → 当 `project` 项用。
- **非绝对路径命中必须过指纹校验**（`fp`）；命中前先比 `file_bytes`（不相等连哈希都省）。
  SF2 没有内容指纹 → 命中即采信（与旧口径一致）。VST3 没有内容指纹 → 命中后**加载比 CID**。
- 基准目录为空/算不出相对路径（跨盘）→ 不写该项；`data_root` 是相对路径时
  （便携/dev 模式）先用 CWD 归一成绝对（`absBaseFor`）。
- 分发约定（写进 `docs/drumkit.md`）：**把 zip 里的 `samples/` 解到 `data/` 下**。

### 2. `SavedClip.edges_trimmed`（新增字段）

片段“左右端点是否被用户拉过”：false（默认）= 长度**派生**，钢琴窗里放音符时片段
自动加长（向上取整到小节，只加长不缩短）；true = 用户手动定长，不再自动加长。
放置新片段时的默认长度见 `docs/drag-snap.md` §10（last-clip 语义）。

### 3. 删掉 `view_lane.Unit.db`（**值迁移**，不是字段增删）

- `Unit` 的序号就是存档里的 `SavedLane.display_unit` 值；`db` 原本在**中间**：
  `percent=0 midi=1 db=2 bpm=3 pan=4 semitone=5 semitone_range=6`。
- v13 删掉 `db` → 后面成员整体前移 → 旧档必须**值迁移**（`fromBinary` 唯一入口）：

```zig
if (ver < binary_version_v13) {
    for (out.auto_lanes) |*l| l.display_unit = remapDisplayUnitLegacy(l.display_unit);
}
// 旧 2（dB）→ 0（百分比）；旧 3..6 → 各 −1；越界（损坏档）→ 0
```

- **行为变化**（接受）：旧工程里真存成 dB 的曲线从“显示 dB”变成“显示百分比”。
  dB 当初就是因为“对 0..1 的深度曲线没意义”被移出单位循环的，这是修正而非退步。
- dB **仍支持文本输入**（推子）：换算挪到 `view_lane.formatDb` / `parseDb`
  （位置 0.75 = 0 dB，顶部 +5 dB，≤−60 = 静音），不再是一个“显示单位”。
- 注意：这**不改变字节布局**（仍是一个 `u8`）→ 不需要 `removed_fields` 登记。

## v14：录音输入源 `SavedMixerChannel.capture`（2026-12，纯新增；**V37 发布格式**）

`v13` 已随 V36 正式发布（含锚点表、`edges_trimmed` 与单位迁移）；录音分支新增的输入源配置
不能继续挤在同一个版本号里，否则 V36 产出的 v13 工程会被当成“带 capture”而读坏
（实测：V36 工程报 `CorruptProject`）。

- `SavedMixerChannel` **末尾**新增 `capture: SavedCapture`：
  `device` / `port` / `stereo` / `monitor` / `record_enabled`；
- `introducedVersion(SavedMixerChannel, "capture") = 14`，`record_enabled` 同样登记为 v14；
  v13 及以前读取时整个 capture 跳过 → 默认无输入源、监听/录音开关关闭；
- 只有新增字段，**没有值迁移函数**；`toBinary` 写出 v14，旧 v13 文件在 `fromBinary` 读入后
  下一次保存即升级为 v14；
- 守门测试：`persist: v14 新增通道录音字段清单` + `persist: v13（V36）旧档没有 capture` +
  `persist: v13 门控`（`legacySkip`）。



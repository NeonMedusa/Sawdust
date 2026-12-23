# 维护者手册：合并 PR 与发版

> **先读 [`contributing.md`](contributing.md)**：维护者（maintainer，即有仓库写权限 / PR 合并权限的人，口语中也叫仓库管理员）和贡献者适用同一套技术标准——设计取舍（§2）、代码纪律（§3）、提交约定（§4）、存档兼容（§5）都写在那里；不熟悉这些“技术审美”的人不应该合代码。
> 本手册只补充合并 PR 前的检查、发版清单与误合处理。

## 1. 合并 PR 前的检查
- **许可红线**：第三方代码/库只收 Public Domain / MIT / Apache-2.0；发现 BSD / 任何 copyleft / 专有 SDK
  一律要求去掉（见 [`contributing.md`](contributing.md) §0）；提倡净室开发、额外库能不用就不用，新引入第三方库
  需先有 issue 讨论；Apache-2.0 组件须核对版权/NOTICE 声明是否已收录；新增/升级第三方组件时检查
  [`THIRD_PARTY.md`](THIRD_PARTY.md) / `LICENSES/` / 关于页第三方表是否同步更新。
- **许可**：项目为 Apache-2.0（[`LICENSE`](LICENSE) / [`NOTICE`](NOTICE)）；提交贡献按 Apache-2.0 §5 授权，无 CLA 流程。
- **治理/合规文件只由维护者修改**：`maintaining.md`、`THIRD_PARTY.md`、`LICENSES/`、`NOTICE` 不接受非维护者提交的改动
  （其他人提的 PR 直接关闭）；GitHub 仓库只给维护者管理员权限，`main` 分支开分支保护（禁止强推/删除、限制推送者）。
- **排除性声明**（不接受含 Not a Contribution 一类声明的提交）——**不靠眼睛，靠命令**：

  ```bash
  git grep -niE "not a contribution|non-contribution|not licensed|非贡献|不构成贡献" \
      -- . ':!contributing.md' ':!maintaining.md'
  git log --all --grep="not a contribution" -i
  ```

  命中即要求作者删除或澄清后再合（不要自己删了了事——那等于替对方改许可声明）。
- **来源不明 / 渠道外的代码**：发现来源不明的代码，要求作者说明来源或删除；聊天群、私聊、
  外部论坛等贡献渠道之外的代码没有授权，不能进仓库（见 [`contributing.md`](contributing.md) §0）。

## 2. 发版清单（维护者）

1. **版本号三处一起改**：
   - `src/app.zig` 的 `app_version`（显示用，如 `"V37"`，帮助页的「关于」会显示它）；
   - `build.zig.zon` 的 `.version`（包管理器语义化版本，如 `"37.0.0"`，必须 `x.y.z`）；
   - `src/assets/Sawdust.rc` 的 `FILEVERSION` / `FileVersion` / `PRODUCTVERSION` / `ProductVersion`（Windows 文件属性）。
2. `zig fmt` → `zig build` → `zig build test`；**再用 `-Doptimize=ReleaseFast` 跑一遍 `zig build test`**
   （未定义行为这类问题往往只在优化构建下才暴露）。
3. 产物：
   - Windows：`zig build -Doptimize=ReleaseFast` → `zig-out/bin/Sawdust.exe`
   - Linux：`zig build -Dcpu=baseline -Doptimize=ReleaseFast`
     （**`baseline` 才能分发**；`-Dcpu=native` / `x86_64_v3` 只在本机用，老 CPU 上会崩）
4. 校验：两个二进制里都能搜到版本串；Linux 用 `ldd` 确认只依赖系统库（X11 / libc / libm …）。
5. 公告必须写清：本次更新、**存档版本有没有变**（变了要说明"旧档会弹「备份并升级」、回退用 `.bak.saw`"）、SHA256。
6. 存档自检见 [`contributing.md`](contributing.md) §5（守门测试 / 旧档矩阵 / `--check-save`）。
7. 确认 [`THIRD_PARTY.md`](THIRD_PARTY.md) / `LICENSES/` 与关于页第三方表一致（有新增 / 升级第三方时）。

## 3. 误合了不合规贡献怎么办

先判断是哪一种误合：

- **普通 PR（无排除声明）**：按 Apache-2.0 §5，有意提交给本项目的贡献即按 Apache-2.0 授权——已有授权，**无需移除**。
- **带「Not a Contribution」等排除声明 / 无授权的贡献**：对方明确表示不授权，**必须处理**，按下面流程：

1. **先停**：暂停发版 / 别打新 tag；若已进 Release，先评估影响。
2. **联系作者澄清**：请对方删掉排除声明或书面确认「同意按 Apache-2.0 授权」（PR 评论即可）。
   拿到授权 → 留档（PR 链接 + 记录），不用动代码；拿不到 / 对方拒绝 → 继续。
3. **先 revert（止血）**：新 commit 把该部分代码 / 改动删掉，后续版本不再包含；commit message 写明原因
   （如「移除：许可 / 来源问题，见 <PR 链接>」）。这样保留「加了又删」的真实历史。
4. **如确认不能合法保留 → 重写历史彻底抹掉**：
   - `git filter-repo` 删掉相关提交 / 文件 → 重写 `main`、`feat/*`、tag；`--force-with-lease` 强推；
   - 删掉含该代码的 tag / Release / 二进制产物（并重建新版本）；
   - 提醒：重写只影响当前仓库；旧克隆 / 镜像 / 已发出的二进制收不回，GitHub 等平台可能仍有 dangling
     对象（必要时开工单）。所以**不要为了历史好看去重写**，只在「代码确实不能留」时做。
5. **留记录**：私下记一份（PR / 作者 / 声明内容 / 你的处理 / 对方回复 / 日期）；公开的 revert / PR
   说明保持简短。

> 平时预防：只合 GitHub 的 PR + 排除性声明扫描。

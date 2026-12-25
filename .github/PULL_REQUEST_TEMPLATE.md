<!--
开 PR 前请先看 contributing.md 与 AGENTS.md。
本模板的勾选项与 CI 检查一一对应：CI 自动跑「格式/构建/测试/提交信息/CLA」，
剩下的「UI 手测、存档兼容、来源声明」靠贡献者自觉 + reviewer 把关。
-->

## 本次改动

<!-- 简述：改了什么、为什么。改了行为请同步更新 README.md / docs/*.md。 -->

## 贡献者自检清单

- [ ] 我已阅读并接受 [CLA.md](../CLA.md)，且 PR 中没有 CLA.md §1 所列的任何排除性声明
- [ ] 提交信息符合 `type(scope): 简述`（中文，如 `fix(ui): 修复缩放跳变`），一块功能一个 commit，本分支已压成单 commit
- [ ] 已执行 `zig fmt src build.zig`
- [ ] 已执行 `zig build` 且通过
- [ ] 已执行 `zig build test` 且全绿
- [ ] 新增的带 test 文件已在 `src/main.zig` 末尾 `test {}` 清单登记（未登记则测试静默不跑）
- [ ] 若改动了 UI（`view_*.zig` / `ui.zig` / `main.zig`）：已 `zig build` 后启动程序手动验证（`zig build test` 不覆盖绘制路径）
- [ ] 若改动了存档 / 预设 / 协议 / 缓存等版本化格式：已按 `contributing.md` §4 登记字段变更、补守门测试、用旧档矩阵验证
- [ ] 第三方代码仅来自 Public Domain / MIT，来源可核；未照抄贡献渠道之外的具体代码
- [ ] 未提交 `zig-out/`、`tmp/`、`workspace/`、`*.saw` 等生成物或用户数据

## 多人协作（如适用）

<!-- 若 PR 含他人的 commit：请每位作者在本 PR 下留一句「我接受 CLA」，
     或在此声明「已按 CLA §5.5 取得授权」。两样都没有 CI/reviewer 不会合并。 -->

## CI 说明

CI 会自动检查：格式、Debug/ReleaseFast 构建与单测、提交信息格式、CLA 排除性声明、测试文件登记。
红了的检查请在本 PR 内追加 commit 修复（最终合入前仍按规范压成单 commit）。

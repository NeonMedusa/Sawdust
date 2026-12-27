#!/usr/bin/env bash
# 检查 PR 新增的 src/*.zig 若含 test 块，是否已在 src/main.zig 末尾 test{} 清单登记。
# 背景：contributing.md §2 —— 未登记则测试静默不跑，是本仓库特有的坑。
# 用法：check-test-registration.sh <base_sha>
set -euo pipefail

BASE="${1:?缺少 base sha}"

gh_escape() {
  local s="$1"
  s="${s//'%'/%25}"
  s="${s//$'\r'/%0D}"
  s="${s//$'\n'/%0A}"
  printf '%s' "$s"
}

# 只关心 PR 新增的 src 顶层 .zig 文件（src/c/* 是预生成绑定，不写 test）。
new_files="$(git diff --name-only --diff-filter=A "$BASE..HEAD" -- 'src/*.zig' || true)"
if [ -z "$new_files" ]; then
  echo "无新增测试文件，跳过登记检查。"
  exit 0
fi

# 从 main.zig 的 test{} 块里抽出已登记的 @import 文件名。
registered="$(sed -n '/^test {/,/^}/p' src/main.zig | grep -oE '@import\("[^"]+\.zig"\)' | sed 's/.*"\(.*\)"/\1/' || true)"

fail=0
while IFS= read -r file; do
  [ -n "$file" ] || continue
  name="$(basename "$file")"
  # 该文件是否有 test 声明（test "..." 或 test { ... }）。
  if ! grep -qE '^test([[:space:]]|"|\{)' "$file"; then
    continue
  fi
  if printf '%s\n' "$registered" | grep -qx "$name"; then
    echo "OK：$name 已在 main.zig test 清单登记。"
  elif grep -rqF "@import(\"$name\")" src/ --include='*.zig'; then
    echo "::warning::$(gh_escape "$name") 含 test 但不在 main.zig 清单；请确认其 import 链会被测试覆盖。"
  else
    echo "::error::$(gh_escape "$name") 含 test，但既未登记也未被任何模块 import——测试永远不会运行。"
    fail=1
  fi
done <<< "$new_files"

if [ "$fail" -ne 0 ]; then
  echo "::error::请在 src/main.zig 末尾 test{} 清单补 _ = @import(\"xxx.zig\");"
  exit 1
fi
echo "新增测试文件登记检查通过。"

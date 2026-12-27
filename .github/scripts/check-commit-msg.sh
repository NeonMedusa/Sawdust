#!/usr/bin/env bash
# 检查 PR 内提交信息是否符合 AGENTS.md 约定：type(scope): 简述。
# 兼容两种现实写法：半角冒号+空格（AGENTS.md 示例）与全角冒号无空格（本仓库历史习惯）。
# 用法：check-commit-msg.sh <base_sha> [head_sha]
set -euo pipefail

BASE="${1:?缺少 base sha}"
HEAD="${2:-HEAD}"

# GitHub workflow 命令转义：commit message 是外部输入，直接塞进 ::error:: 会注入命令。
gh_escape() {
  local s="$1"
  s="${s//'%'/%25}"
  s="${s//$'\r'/%0D}"
  s="${s//$'\n'/%0A}"
  printf '%s' "$s"
}

# 允许的 type 取 conventional commits 常用集合；scope 可选。
pattern='^(feat|fix|docs|style|refactor|perf|test|build|ci|chore|revert)(\([^()]+\))?[:：][[:space:]]*[^[:space:]]'

# 用 while read 而非 mapfile，兼容 macOS 自带 bash 3.2（本地验证用）。
count=0
fail=0
while IFS= read -r msg; do
  count=$((count + 1))
  # 从 main 同步产生的 merge commit 不算贡献者写的功能提交，跳过。
  case "$msg" in
    Merge\ *) continue ;;
  esac
  if ! printf '%s' "$msg" | grep -qE "$pattern"; then
    echo "::error::提交信息不符合 type(scope): 简述 —— $(gh_escape "$msg")"
    fail=1
  fi
done < <(git log --format=%s "$BASE..$HEAD")

if [ "$count" -eq 0 ]; then
  echo "::error::PR 中没有可检查的 commit（base=$BASE head=${HEAD}）"
  exit 1
fi

if [ "$fail" -ne 0 ]; then
  echo "::error::请按 AGENTS.md 重写提交信息（中文，如 fix(ui): 修复缩放跳变），并把分支压成单 commit。"
  exit 1
fi
echo "提交信息格式检查通过（${count} 条）。"

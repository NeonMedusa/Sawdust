#!/usr/bin/env bash
# CLA  gates：扫描「排除性声明」（CLA.md §1 明确不接受）。
# 规则来自 contributing.md §3：命中即要求作者删除/澄清，不能由 reviewer 代删。
# 用法：check-cla.sh <base_sha>
set -euo pipefail

BASE="${1:?缺少 base sha}"

gh_escape() {
  local s="$1"
  s="${s//'%'/%25}"
  s="${s//$'\r'/%0D}"
  s="${s//$'\n'/%0A}"
  printf '%s' "$s"
}

# 关键：把关键字拆成两段拼接，避免本脚本源码自身被 git grep 命中（自匹配）。
PATTERN="not a contrib""ution|non-""contribution|not ""licensed|非""贡献|不""构成贡献"

# 1) 工作树扫描：排除 CLA.md / contributing.md（它们本身讨论这些词）。
hits="$(git grep -niE "$PATTERN" -- . ':!CLA.md' ':!contributing.md' || true)"
if [ -n "$hits" ]; then
  echo "::error::检测到 CLA 排除性声明（CLA.md §1 不接受），请作者删除或澄清后再合："
  while IFS= read -r line; do
    echo "::error::$(gh_escape "$line")"
  done <<< "$hits"
  exit 1
fi

# 2) PR 内 commit message 扫描（同样用拼接模式避免自匹配）。
hits="$(git log "$BASE..HEAD" --grep="not a contrib""ution" -i --format='%H %s' || true)"
if [ -n "$hits" ]; then
  echo "::error::PR 提交信息中包含排除性声明："
  while IFS= read -r line; do
    echo "::error::$(gh_escape "$line")"
  done <<< "$hits"
  exit 1
fi

echo "CLA 排除性声明扫描通过。"
echo "::notice::提醒：若 PR 含多位作者的 commit，请每位作者在本 PR 下留一句接受 CLA 的确认（contributing.md §3）。"

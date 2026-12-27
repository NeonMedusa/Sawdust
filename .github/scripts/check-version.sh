#!/usr/bin/env bash
# 发版前校验：tag(vN) / src/app.zig 的 app_version(VN) / build.zig.zon 的 .version(N.0.0) 三者一致。
# 对应 contributing.md §5 第 1 条「版本号两处一起改」。
# 用法：check-version.sh <tag>，如 check-version.sh v36
set -euo pipefail

TAG="${1:?缺少 tag 参数}"
NUM="${TAG#v}"

if ! printf '%s' "$NUM" | grep -qE '^[0-9]+$'; then
  echo "tag 形如 vN（N 为数字），当前为：$TAG"
  exit 1
fi

app_line="$(grep -oE 'app_version = "V[0-9]+"' src/app.zig | head -1 || true)"
app_num="$(printf '%s' "$app_line" | grep -oE '[0-9]+' || true)"

pkg_line="$(grep -oE '\.version = "[0-9]+\.[0-9]+\.[0-9]+"' build.zig.zon | head -1 || true)"
pkg_ver="$(printf '%s' "$pkg_line" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' || true)"
pkg_major="${pkg_ver%%.*}"

if [ -z "$app_num" ] || [ -z "$pkg_ver" ]; then
  echo "无法解析版本号：app_version='$app_line'  .version='$pkg_line'"
  exit 1
fi

if [ "$NUM" != "$app_num" ] || [ "$NUM" != "$pkg_major" ]; then
  echo "版本号不一致：tag=v${NUM}，app.zig=V${app_num}，build.zig.zon=${pkg_ver}"
  echo "发版前请同步两处（contributing.md §5）。"
  exit 1
fi

echo "版本一致：V${NUM}（tag / app.zig / build.zig.zon 均为 ${NUM}）。"

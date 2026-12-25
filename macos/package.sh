#!/usr/bin/env bash
# 打包 macOS .app bundle：Sawdust.app/Contents/{Info.plist, MacOS/sawdust, Resources/}
#
# 用法：./macos/package.sh [输出路径]   （默认 zig-out/Sawdust.app）
# 产物是 x86_64 + arm64 的 universal 二进制，并使用 ad-hoc 签名（无需开发者账号）。
#
# 注意：合并架构必须先 lipo 再 codesign —— 先签名再合会让单个签名失效。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_OUT="${1:-$ROOT/zig-out/Sawdust.app}"
DIST="$ROOT/tmp/macos-dist"
SDK="$(xcrun --show-sdk-path 2>/dev/null || true)"

cd "$ROOT"

# 1) 分别构建两个架构（ReleaseFast；build.zig 默认 CPU baseline，可分发）
#    候选目标显式锁定 macOS 12.0（Zig 默认 target 会写成当前工具链要求的高版本）
MACOS_MIN="12.0"
rm -rf "$DIST"
mkdir -p "$DIST"
for arch in x86_64 aarch64; do
    build_args=("-Dtarget=${arch}-macos.${MACOS_MIN}" "-Doptimize=ReleaseFast")
    if [[ -n "$SDK" ]]; then
        build_args+=("-Dmacos-sdk=$SDK")
    fi
    zig build "${build_args[@]}" -p "$DIST/$arch"
done

# 2) 建 bundle 结构
rm -rf "$APP_OUT"
mkdir -p "$APP_OUT/Contents/MacOS" "$APP_OUT/Contents/Resources"

# 3) 先 lipo 合并，再放 Info.plist，最后签名
lipo -create -output "$APP_OUT/Contents/MacOS/sawdust" \
    "$DIST/x86_64/bin/Sawdust" \
    "$DIST/aarch64/bin/Sawdust"
chmod +x "$APP_OUT/Contents/MacOS/sawdust"
cp "$ROOT/macos/Info.plist" "$APP_OUT/Contents/Info.plist"

# 4) ad-hoc 签名（Apple Silicon 上不签名会被内核直接 SIGKILL）
codesign --force --sign - "$APP_OUT"

echo "已生成：$APP_OUT"
lipo -info "$APP_OUT/Contents/MacOS/sawdust"
codesign --verify --strict "$APP_OUT" && echo "签名校验通过"

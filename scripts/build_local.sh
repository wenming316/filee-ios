#!/usr/bin/env bash
# 在 Mac 上把源码编译成 ad-hoc IPA（需 Xcode + XcodeGen + 网络拉取 SPM 依赖）。
# 产物：build/Filee.ipa —— 供后续用个人 Apple ID 自签安装。
# 用法：cd Filee-iOS && bash scripts/build_local.sh
set -euo pipefail

SCHEME="FileeiOS"
PROJECT="FileeiOS.xcodeproj"
DERIVED="build/DerivedData"
OUTPUT="build/Filee.ipa"

echo "==> 检查工具"
if ! command -v xcodegen >/dev/null 2>&1; then
  echo "未安装 XcodeGen，正在通过 Homebrew 安装…"
  brew install xcodegen
fi
xcodebuild -version

echo "==> 生成 Xcode 工程"
xcodegen generate --spec project.yml --project "$PROJECT"

echo "==> 解析 SPM 依赖（ZIPFoundation）"
xcodebuild -resolvePackageDependencies -project "$PROJECT" -scheme "$SCHEME"

echo "==> 编译（不签名）"
xcodebuild clean build \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$DERIVED" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  ONLY_ACTIVE_ARCH=NO

echo "==> 定位 App 并 ad-hoc 签名"
APP=$(find "$DERIVED/Build/Products" -name "Filee.app" -maxdepth 4 | head -1)
if [ -z "$APP" ]; then echo "错误：未找到 Filee.app"; exit 1; fi
codesign --force --deep --sign - "$APP"

echo "==> 打包 IPA"
rm -rf build/Payload
mkdir -p build/Payload
cp -R "$APP" build/Payload/
(cd build && zip -qry Filee.ipa Payload)

echo "==> 完成：$OUTPUT"
ls -lh "$OUTPUT"
shasum -a 256 "$OUTPUT"
echo "下一步：用 Sideloadly / AltStore 以个人 Apple ID 重签名安装到 iPhone。"

#!/bin/bash
# ============================================================
# 用 Xcode 自带的 clang 直接编译 dylib —— 不需要 Theos / make package
# 本地 Mac：双击 build_dylib.command 即可
# 云编译：GitHub Actions 会自动调用本脚本
# ============================================================
set -euo pipefail

cd "$(dirname "$0")"

echo "=========================================="
echo " VCAM dylib build (no Theos needed)"
echo "=========================================="

# 定位 iPhoneOS SDK（Xcode 装好就有，不用手动下载）
SDK=$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || true)
if [ -z "$SDK" ] || [ ! -d "$SDK" ]; then
    echo "ERROR: 找不到 iPhoneOS SDK。请先安装 Xcode 并在终端执行："
    echo "  xcode-select --install"
    echo "  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
    exit 1
fi
echo "SDK : $SDK"
echo "ARCH: arm64"

clang -dynamiclib \
    -isysroot "$SDK" \
    -target arm64-apple-ios14.0 \
    -fobjc-arc \
    -fobjc-arc-exceptions \
    -fobjc-exceptions \
    -O2 \
    -framework Foundation \
    -framework AVFoundation \
    -framework CoreMedia \
    -framework CoreVideo \
    -framework CoreGraphics \
    -framework CoreImage \
    -framework CoreAudio \
    -framework AudioToolbox \
    -framework MediaToolbox \
    -framework UIKit \
    -framework QuartzCore \
    -framework UniformTypeIdentifiers \
    -framework Network \
    -framework VideoToolbox \
    -o libVCAM.dylib \
    VCAMHook.m \
    VCDelegateProxy.m \
    VCPixelWriter.m \
    VCFrameSource.m \
    VCStreamSource.m \
    VCAudioSource.m \
    VCDedup.m \
    VCConfig.m \
    VCSettingsUI.m \
    VCSync.m \
    VCUSBReceiver.m

echo ""
echo "BUILD OK -> $(pwd)/libVCAM.dylib"

# ad-hoc 签名：不签的话 iOS 加载器可能拒绝这个 dylib（尤其是重签后没被工具补签时）
if command -v codesign >/dev/null 2>&1; then
    codesign -f -s - libVCAM.dylib && echo "ad-hoc signed OK"
fi

file libVCAM.dylib
lipo -info libVCAM.dylib 2>/dev/null || true
ls -lh libVCAM.dylib

# ============================================================
# 虚拟摄像头 POC — Theos 构建配置
# 编译环境：Mac + Xcode + Theos（或 Linux/WSL + Theos + iOS SDK）
# ============================================================

# 目标 SDK 与最低系统版本。SDK 版本按你本机 $THEOS/sdks 里实际有的改。
# 例：只有 iPhoneOS16.5.sdk，就写 iphone:clang:16.5:14.0
TARGET := iphone:clang:16.5:14.0

# 架构：现代 iPhone 都是 arm64；arm64e 针对 A12+ 且需要指针认证支持。
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = VCAMTest

# 源文件：Tweak.xm 会经 Logos 处理；另外两个是纯 Objective-C。
VCAMTest_FILES = Tweak.xm VCDelegateProxy.m VCFrameSource.m VCStreamSource.m VCConfig.m

# 需要链接的系统框架
VCAMTest_FRAMEWORKS = AVFoundation CoreMedia CoreVideo CoreGraphics CoreImage UIKit QuartzCore

# ARC + Objective-C 异常，现代 Theos 推荐
VCAMTest_CFLAGS = -fobjc-arc -fobjc-exceptions

# 越狱设备 SSH 地址（可选）。不填就只 make package，手动装。
# THEOS_DEVICE_IP = 192.168.1.100
# THEOS_DEVICE_PORT = 22

include $(THEOS_MAKE_PATH)/tweak.mk

# 安装后自动重启目标 App，让 hook 生效
after-install::
	install.exec "killall -9 Aweme 2>/dev/null; killall -9 抖音 2>/dev/null; true"

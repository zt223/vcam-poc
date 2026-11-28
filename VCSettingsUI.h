#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 手机端设置面板：一个可拖动的悬浮球，点开是原生设置界面。
/// 配置直接写 Documents/vcam_config.plist，热重载 1 秒内生效，
/// 不用重启直播、不用重签名。
///
/// 隐藏后恢复方式：三指在屏幕上长按 1.2 秒。
@interface VCSettingsUI : NSObject

+ (void)install;

@end

NS_ASSUME_NONNULL_END

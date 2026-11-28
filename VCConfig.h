#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 运行时配置。查找顺序（第一个存在就用）：
///   1. <App沙盒>/Documents/vcam_config.plist
///   2. <App沙盒>/Library/vcam_config.plist
///   3. App Bundle 内 vcam_config.plist（重签时塞进包里，最省事）
///   4. /tmp/vcam_config.plist
///
/// plist 示例：
///   enabled  : true
///   mode     : file | hls | pattern      // 不写=自动（有本地片就 file，否则 hls）
///   file     : myvideo.mp4               // 只写文件名=去 vcam/ 目录找；也可写绝对路径
///   stream_url: http://192.168.1.8:8080/live.m3u8
///   fit      : fill | fit
///   fallback : pattern | camera           // 取不到帧时：画彩条 / 保留真实摄像头画面
@interface VCConfig : NSObject

+ (BOOL)enabled;
+ (NSString *)mode;               // file / hls / pattern
+ (NSString *)fit;                // fill / fit
+ (NSString *)fallback;           // pattern / camera
+ (NSString *)streamURL;
/// 本地视频的绝对路径；找不到返回 nil
+ (nullable NSString *)localVideoPath;
/// vcam 素材目录（放视频的地方）
+ (NSString *)mediaDirectory;

+ (NSDictionary *)currentConfig;
+ (void)logEffectiveConfig;

@end

NS_ASSUME_NONNULL_END

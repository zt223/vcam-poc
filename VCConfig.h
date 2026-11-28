#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 运行时配置。查找顺序（第一个存在就用）：
///   1. <App沙盒>/Documents/vcam_config.plist      ← 设置面板写这里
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
///   orientation : normal | mirror | flip | rotate180
///                 摄像头回调 buffer 的朝向因机型/前后摄而异，方向不对时改这一项即可，不用重签。
///                 normal=不动  mirror=水平翻转  flip=垂直翻转  rotate180=上下左右都翻
///   audio_enabled : true                  // 音频替换总开关（false=用真实麦克风）
///   audio    : talk.m4a                   // 讲解音频；不写=用视频自带的音轨
///   audio_volume : 1.0                    // 0~2，1=原始音量
@interface VCConfig : NSObject

+ (BOOL)enabled;
+ (NSString *)mode;               // file / hls / pattern
+ (NSString *)fit;                // fill / fit
+ (NSString *)fallback;           // pattern / camera
+ (NSString *)orientation;        // normal / mirror / flip / rotate180
+ (NSString *)streamURL;
/// 电脑控制台地址，形如 http://192.168.1.8:8000；不配置就不启用同步
+ (nullable NSString *)consoleURL;
/// 本地视频的绝对路径；找不到返回 nil
+ (nullable NSString *)localVideoPath;
/// vcam 素材目录（放视频的地方）
+ (NSString *)mediaDirectory;
/// 所有候选素材目录
+ (NSArray<NSString *> *)mediaDirectories;
/// 目录里符合扩展名的文件（完整路径，按名字排序）
+ (NSArray<NSString *> *)filesWithExtensions:(NSArray<NSString *> *)exts;

// ---- 音频 ----
+ (BOOL)audioEnabled;
+ (float)audioVolume;
/// 独立的讲解音频绝对路径；没配或找不到返回 nil（此时用视频音轨）
+ (nullable NSString *)audioPath;

// ---- 实时扰动（防重复判定）----
+ (BOOL)dedupEnabled;
/// 1=轻 2=中 3=强
+ (NSInteger)dedupLevel;

// ---- 设置面板用 ----
+ (BOOL)uiEnabled;
+ (NSDictionary *)currentConfig;
+ (void)logEffectiveConfig;

/// 写回 Documents/vcam_config.plist，并立即让缓存失效（1 秒内生效）
+ (BOOL)setConfigValue:(nullable id)value forKey:(NSString *)key;
/// 立刻清掉配置缓存（下次读会重新扫盘）
+ (void)invalidateCache;

@end

NS_ASSUME_NONNULL_END

#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>

NS_ASSUME_NONNULL_BEGIN

/// 音频源：把本地音频文件（或视频文件的音轨）解码成 PCM，
/// 按采集回调要求的格式/帧数交出去。
///
/// 关键设计：不改格式、不改时间戳、不改帧数 —— 只把真实麦克风那段
/// PCM 数据原地换成我们自己的。下游 RTC 的抖动缓冲、AEC、编码器
/// 拿到的仍是它认识的那个 buffer，兼容性最好。
@interface VCAudioSource : NSObject

+ (instancetype)shared;

/// 用音频源的内容原地改写这个音频 CMSampleBuffer。
/// 返回 YES = 已替换；NO = 没动（调用方保留真实麦克风音频）。
- (BOOL)fillSampleBuffer:(CMSampleBufferRef)sb;

/// 丢掉当前解码器（换文件 / 关开关时用）
- (void)reset;

/// 已交付的帧数，调试用
@property (nonatomic, readonly) unsigned long long deliveredFrames;
@property (nonatomic, readonly, nullable) NSString *activePath;

@end

NS_ASSUME_NONNULL_END

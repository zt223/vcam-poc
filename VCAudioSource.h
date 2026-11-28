#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreAudio/CoreAudioTypes.h>

NS_ASSUME_NONNULL_BEGIN

/// 音频源：把本地音频文件（或视频文件的音轨）解码成 PCM，
/// 按采集回调要求的格式/帧数交出去。
///
/// 关键设计：不改格式、不改时间戳、不改帧数 —— 只把真实麦克风那段
/// PCM 数据原地换成我们自己的。下游 RTC 的抖动缓冲、AEC、编码器
/// 拿到的仍是它认识的那个 buffer，兼容性最好。
///
/// 两种供源方式：
///   1. 文件模式（本地播放）：自己解码音频文件，循环喂。
///   2. 直播模式（电脑推流）：HLS 播放器解码出的音频由 MTAudioProcessingTap
///      回灌进来。视频和声音共用 AVPlayer 同一个时钟，所以天然对齐 ——
///      这是电脑端做去重时音画不飘的前提。
@interface VCAudioSource : NSObject

+ (instancetype)shared;

/// 用音频源的内容原地改写这个音频 CMSampleBuffer。
/// 返回 YES = 已替换；NO = 没动（调用方保留真实麦克风音频）。
- (BOOL)fillSampleBuffer:(CMSampleBufferRef)sb;

/// 丢掉当前解码器（换文件 / 关开关时用）
- (void)reset;

#pragma mark - 直播模式（HLS 音频回灌）

/// 播放器音频轨开始工作，format 是 tap 给出的处理格式
- (void)beginLiveAudioWithFormat:(const AudioStreamBasicDescription *)fmt;

/// tap 每拿到一段音频就推一次
- (void)pushLiveAudio:(const AudioBufferList *)abl frames:(NSUInteger)frames;

/// 播放器停了 / 换源了
- (void)endLiveAudio;

@property (nonatomic, readonly) BOOL liveAudioActive;

/// 已交付的帧数，调试用
@property (nonatomic, readonly) unsigned long long deliveredFrames;
@property (nonatomic, readonly, nullable) NSString *activePath;

@end

NS_ASSUME_NONNULL_END

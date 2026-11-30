#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import "VCUSBReceiver.h"

NS_ASSUME_NONNULL_BEGIN

/// 真实画面来源，两种模式：
///   file —— 手机里的本地视频（AVAssetReader 逐帧解码，读到头自动重开实现无缝循环）
///   hls  —— 电脑推的 HLS 流（AVPlayer + AVPlayerItemVideoOutput 取当前帧）
///
/// 本地文件是首选：不依赖电脑、不依赖 WiFi、没有网络抖动。
@interface VCStreamSource : NSObject

+ (instancetype)sharedSource;

/// 把下一帧写进 dst（尺寸/格式由 dst 决定，内部做缩放）。
/// @return YES=写成功；NO=暂时没有帧（调用方按 fallback 策略处理）
- (BOOL)renderIntoPixelBuffer:(CVPixelBufferRef)dst;

@property (nonatomic, readonly) BOOL ready;
@property (nonatomic, readonly) NSUInteger renderedFrames;
@property (nonatomic, copy, nullable) NSString *lastError;

- (void)stop;

/// 丢掉当前的解码器/播放器，下一次取帧按最新配置重新打开。
/// 换素材、切 file/hls 模式后必须调，否则会一直播旧文件。
- (void)reload;

@end

NS_ASSUME_NONNULL_END

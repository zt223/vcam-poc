#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>

NS_ASSUME_NONNULL_BEGIN

/// USB 直连接收端（HJUD v1，与四海 PC 端线级兼容）
///
/// 电脑 ──USB──▶ usbmuxd(127.0.0.1:27015) ──▶ 本监听(127.0.0.1:38471)
///
/// 收到 HJUD 帧后：
///   VIDEO (Annex-B H264, 一帧一包) → VideoToolbox 硬解 → CVPixelBuffer
///   AUDIO (裸 PCM s16le 48k/2ch) → VCAudioSource.pushLiveAudio
///
/// 设计成单例，画面/音频各自只保留"最新一帧 / 最新一段"，
/// 取帧那一侧永远拿到可用的最后一帧，绝不因为 stall 回退到彩条。
@interface VCUSBReceiver : NSObject

+ (instancetype)shared;

/// 启动/停止监听。可重复调用，内部幂等。
- (void)start;
- (void)stop;

@property (nonatomic, readonly) BOOL listening;

/// 当前画面帧（借用，调用方不要 release）。没有帧返回 NULL。
/// 每次取都会尝试从解码队列里换上最新的一帧。
- (CVPixelBufferRef _Nullable)currentPixelBuffer;

/// 当前视频宽高（解码出来后更新），供日志/自检
@property (nonatomic, readonly) NSUInteger width;
@property (nonatomic, readonly) NSUInteger height;

/// 统计
@property (nonatomic, readonly) unsigned long long videoFrames;
@property (nonatomic, readonly) unsigned long long audioFrames;
@property (nonatomic, readonly) unsigned long long helloCount;
@property (nonatomic, readonly) NSString * _Nullable lastError;

/// 自检用：本机模拟一个客户端连上来发握手+一个测试帧。
/// 只在 DEBUG 或显式调用时用。
- (BOOL)selftest;

@end

NS_ASSUME_NONNULL_END

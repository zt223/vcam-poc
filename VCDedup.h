#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// 实时扰动（俗称"实时去重"）
///
/// 电脑端（四海/OBS）是在编码前对画面做微调。我们在**采样回调**里做，
/// 比它更靠前一层：改的是喂给 RTC 的那一帧像素，编码器拿到的已经是
/// 处理过的内容，链路上看不出任何中间环节。
///
/// 参数对标四海「视频实时调节」预设2，量都很小 —— 小到观众看不出来，
/// 但每一帧的像素值、每一段音频的增益都和上一次不一样。
///
/// 具体做四件事：
///   1. 几何：整体放大 1.000~1.030 + 0~3px 随机平移（每 8~15 秒换一次）
///   2. 色彩：亮度 ±3/255、RGB 通道增益 0.99~1.01（每 5~10 秒换一次）
///   3. 颗粒：Y 平面叠加随机噪声，强度 0~5（每帧都变）
///   4. 音频：增益 0.96~1.04 随机漂移（每 20~50 秒换一次）
@interface VCDedup : NSObject

+ (instancetype)shared;

/// 每次渲染前调一次（内部按各自周期决定要不要换参数）
- (void)tick;

/// 总开关（读配置 dedup，默认开）
- (BOOL)enabled;

/// 强度档位 1=轻 2=中 3=强（配置 dedup_level，默认 2）
- (NSInteger)level;

/// 几何
- (CGFloat)scaleFactor;
- (CGPoint)offsetForSize:(CGSize)size;

/// 色彩（CIColorMatrix 用）
- (CGFloat)rGain;
- (CGFloat)gGain;
- (CGFloat)bGain;
- (CGFloat)bias;          // 归一化亮度偏移，±0.02

/// 颗粒：给 Y 平面叠噪声。strength<=0 时什么都不做
- (void)applyGrainToPlane:(uint8_t *)y
              bytesPerRow:(size_t)bpr
                    width:(size_t)w
                   height:(size_t)h;

/// 音频增益抖动倍数
- (CGFloat)audioGain;

/// 速度抖动：偶尔丢掉一帧源（约 2% 概率）
- (BOOL)shouldDropFrame;

@end

NS_ASSUME_NONNULL_END

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

/// 阶段一验证用的假画面：8 色彩条 + 移动方块 + 帧号。
/// 用途是确认"Hook 装上了、帧确实被我们改写了"，不依赖网络和推流。
@interface VCFrameSource : NSObject

+ (instancetype)sharedSource;

/// 把测试图案画进 dst（任意支持格式，见 VCPixelWriter）。
/// @return YES=画上了
- (BOOL)renderIntoPixelBuffer:(CVPixelBufferRef)dst;

/// 当前已画的帧数，调试用
@property (nonatomic, readonly) NSUInteger frameCount;

@end

NS_ASSUME_NONNULL_END

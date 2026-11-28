#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreImage/CoreImage.h>

NS_ASSUME_NONNULL_BEGIN

/// 把一张 CIImage 画进**任意格式**的 CVPixelBuffer。
///
/// 为什么需要它：摄像头回调给的 buffer 绝大多数不是 BGRA，而是
/// kCVPixelFormatType_420YpCbCr8BiPlanarFullRange（'420f'，NV12 双平面）。
/// 早期版本只认 32bpp，于是每帧都走进 "unsupported pixel format" 分支直接 return，
/// 表现就是"hook 装上了但画面一动没动"。这里补上 NV12 写入。
///
/// 线程安全：内部串行化，可从任意队列调用。
@interface VCPixelWriter : NSObject

/// 把 img 缩放到 dst 尺寸后写入 dst（原地覆盖，尺寸/格式/时间戳全部保持不变）。
/// @param fill YES=裁剪铺满(默认)  NO=留黑边完整显示
/// @param orientation normal / mirror / flip / rotate180，见 VCConfig
/// @return YES=写入成功；NO=格式不支持（已打日志），调用方可跳过
+ (BOOL)drawImage:(CIImage *)img
  intoPixelBuffer:(CVPixelBufferRef)dst
             fill:(BOOL)fill
      orientation:(NSString *)orientation;

/// 等价于 orientation=normal
+ (BOOL)drawImage:(CIImage *)img intoPixelBuffer:(CVPixelBufferRef)dst fill:(BOOL)fill;

/// 当前这台设备上出现过的目标格式（调试用）
+ (NSString *)formatReport;

@end

NS_ASSUME_NONNULL_END

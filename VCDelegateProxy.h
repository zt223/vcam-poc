#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 用 NSProxy 顶替真正的 sampleBufferDelegate：
/// 除了视频帧回调以外，所有消息原样转发给真 delegate，保证其它功能不受影响。
@interface VCDelegateProxy : NSProxy

- (instancetype)initWithTarget:(id)target;

@end

NS_ASSUME_NONNULL_END

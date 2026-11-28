#import "VCDelegateProxy.h"
#import "VCFrameSource.h"
#import "VCStreamSource.h"
#import "VCAudioSource.h"
#import "VCConfig.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>

@interface VCDelegateProxy ()
// 必须 weak：典型结构是 VC → session → output → proxy → VC，
// strong 会形成环导致页面释放不掉。
@property (nonatomic, weak) id target;
@end

@implementation VCDelegateProxy

- (instancetype)initWithTarget:(id)target {
    _target = target;
    return self;
}

// NSProxy 必须自己实现这两个，系统才会把我们当成真的 delegate
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    NSMethodSignature *sig = [_target methodSignatureForSelector:sel];
    if (sig) return sig;
    return [NSMethodSignature signatureWithObjCTypes:"v@:"];
}

- (BOOL)respondsToSelector:(SEL)sel {
    return [_target respondsToSelector:sel];
}

- (BOOL)conformsToProtocol:(Protocol *)protocol {
    return [_target conformsToProtocol:protocol];
}

- (BOOL)isKindOfClass:(Class)aClass {
    // 有些 SDK 会校验 delegate 类型，这里伪装成真 delegate 的类
    return [_target isKindOfClass:aClass];
}

- (void)forwardInvocation:(NSInvocation *)invocation {
    if (!_target) return;   // 真 delegate 已释放，直接丢弃

    if (invocation.selector == @selector(captureOutput:didOutputSampleBuffer:fromConnection:)) {
        CMSampleBufferRef sb = NULL;
        [invocation getArgument:&sb atIndex:3];
        if (sb) [self processSampleBuffer:sb];
    }

    // 转发给真 delegate —— 除了画面内容，其它行为一概不干预
    [invocation invokeWithTarget:_target];
}

/// 原地改写这一帧的内容。尺寸、格式、时间戳、attachments 全都不动，
/// 下游（预览 / 编码器 / 推流 SDK）拿到的还是它认识的那个 buffer。
- (void)processSampleBuffer:(CMSampleBufferRef)sb {
    if (![VCConfig enabled]) return;

    CVPixelBufferRef px = CMSampleBufferGetImageBuffer(sb);
    if (!px) {
        // 音频样本没有 imageBuffer：走音频替换。
        // 同样是原地改写 PCM 字节，格式/帧数/时间戳全不动。
        [[VCAudioSource shared] fillSampleBuffer:sb];
        return;
    }

    NSString *mode = [VCConfig mode];

    if ([mode isEqualToString:@"pattern"]) {
        [[VCFrameSource sharedSource] renderIntoPixelBuffer:px];
        return;
    }

    BOOL drawn = [[VCStreamSource sharedSource] renderIntoPixelBuffer:px];
    if (!drawn && [[VCConfig fallback] isEqualToString:@"pattern"]) {
        [[VCFrameSource sharedSource] renderIntoPixelBuffer:px];
    }
    // fallback=camera 时不画，保留真实摄像头画面
}

@end

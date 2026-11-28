#import <AVFoundation/AVFoundation.h>
#import <dispatch/dispatch.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "VCDelegateProxy.h"
#import "VCConfig.h"

// ============================================================
// 纯 Objective-C Hook 入口 —— 不依赖 Theos / Logos / Substrate
//
// 目标方法：-[AVCaptureVideoDataOutput setSampleBufferDelegate:queue:]
// 为什么打这里：摄像头帧不是通过 C 回调交给 App 的，而是通过一个
// sampleBufferDelegate 对象。把 delegate 换成我们的 proxy，就能在帧
// 交给 App 之前改写内容。
//
// 实测依据：四海 vcam3.8.7.dylib 里同时含有这两个选择器
//   setSampleBufferDelegate:queue:
//   captureOutput:didOutputSampleBuffer:fromConnection:
// 说明它用的就是这条路；抖音直播真正的采集在 VolcEngineRTC.framework 里。
// ============================================================

static const void *kVCProxyKey = &kVCProxyKey;

@interface VCAMHook : NSObject
// 交换后，收到原 setSampleBufferDelegate:queue: 的调用
- (void)vcam_setSampleBufferDelegate:(id)delegate queue:(dispatch_queue_t)queue;
@end

@implementation VCAMHook

- (void)vcam_setSampleBufferDelegate:(id)delegate queue:(dispatch_queue_t)queue {
    // self 是 AVCaptureVideoDataOutput 实例；调用 vcam_ 前缀方法实际执行的是原实现。

    BOOL shouldWrap = NO;
    if (delegate && [VCConfig enabled] &&
        [self isKindOfClass:[AVCaptureVideoDataOutput class]]) {
        // 用 object_getClass 判断真实类型，不能用 isKindOfClass:
        // VCDelegateProxy 重写了 isKindOfClass: 会伪装成目标类，用它会让防重复检查失效
        shouldWrap = (object_getClass(delegate) != [VCDelegateProxy class]);
    }

    if (shouldWrap) {
        VCDelegateProxy *proxy = [[VCDelegateProxy alloc] initWithTarget:delegate];
        // 关键：AVCaptureVideoDataOutput **不持有** delegate（文档明确为 weak 语义），
        // 局部变量一释放就变野指针 → 回调时崩溃。所以用关联对象挂住它，
        // 生命周期跟着 output 走，output 释放时自动清掉。
        objc_setAssociatedObject(self, kVCProxyKey, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSLog(@"[VCAM] wrapped sampleBufferDelegate (%@)",
              NSStringFromClass(object_getClass(delegate)));
        [self vcam_setSampleBufferDelegate:proxy queue:queue];
    } else {
        if (!delegate) {
            objc_setAssociatedObject(self, kVCProxyKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        [self vcam_setSampleBufferDelegate:delegate queue:queue];
    }
}

@end

__attribute__((constructor)) static void vcam_install(void) {
    NSLog(@"[VCAM] tweak loaded (self-written, no license server)");
    [VCConfig logEffectiveConfig];

    Class target = [AVCaptureVideoDataOutput class];
    SEL origSel  = @selector(setSampleBufferDelegate:queue:);
    SEL newSel   = @selector(vcam_setSampleBufferDelegate:queue:);

    Method orig = class_getInstanceMethod(target, origSel);
    Method repl = class_getInstanceMethod([VCAMHook class], newSel);
    if (!orig || !repl) {
        NSLog(@"[VCAM] ERROR: method not found (orig=%p repl=%p)", orig, repl);
        return;
    }

    // 先把替换实现装到目标类上，再交换，避免污染其它类
    if (class_addMethod(target, newSel,
                        method_getImplementation(repl),
                        method_getTypeEncoding(repl))) {
        repl = class_getInstanceMethod(target, newSel);
    }
    method_exchangeImplementations(orig, repl);

    NSLog(@"[VCAM] hook installed on AVCaptureVideoDataOutput.setSampleBufferDelegate:queue:");
}

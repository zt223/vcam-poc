#import <AVFoundation/AVFoundation.h>
#import <dispatch/dispatch.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "VCDelegateProxy.h"
#import "VCConfig.h"
#import "VCAudioSource.h"
#import "VCSettingsUI.h"
#import "VCSync.h"
#import "VCUSBReceiver.h"

// ============================================================
// 纯 Objective-C Hook 入口 —— 不依赖 Theos / Logos / Substrate
//
// 目标方法：-[AVCaptureVideoDataOutput setSampleBufferDelegate:queue:]
//           -[AVCaptureAudioDataOutput setSampleBufferDelegate:queue:]
// 为什么打这里：采集帧/音频包不是通过 C 回调交给 App 的，而是通过一个
// sampleBufferDelegate 对象。把 delegate 换成我们的 proxy，就能在数据
// 交给 App 之前改写内容。
//
// 实测依据（41.2.0 包，RTCLive.framework）：
//   AVCaptureAudioDataOutput            3 次
//   AVCaptureVideoDataOutput            7 次
//   setSampleBufferDelegate:queue:      1 次
//   captureOutput:didOutputSampleBuffer:fromConnection:  3 次
// 说明直播链路同时用了视频和音频的 delegate 方式，两条都能从同一个
// 方法名下手。抖音直播真正的采集在 RTCLive.framework 里，不在主二进制。
// ============================================================

static const void *kVCProxyKey = &kVCProxyKey;

@interface VCAMHook : NSObject
// 交换后，收到原 setSampleBufferDelegate:queue: 的调用
- (void)vcam_setSampleBufferDelegate:(id)delegate queue:(dispatch_queue_t)queue;
@end

@implementation VCAMHook

- (void)vcam_setSampleBufferDelegate:(id)delegate queue:(dispatch_queue_t)queue {
    // self 是 AVCaptureVideoDataOutput / AVCaptureAudioDataOutput 实例；
    // 调用 vcam_ 前缀方法实际执行的是原实现。

    BOOL isCaptureOutput =
        [self isKindOfClass:[AVCaptureVideoDataOutput class]] ||
        [self isKindOfClass:[AVCaptureAudioDataOutput class]];

    BOOL shouldWrap = NO;
    if (delegate && isCaptureOutput && [VCConfig enabled]) {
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
        NSLog(@"[VCAM] wrapped %@ delegate (%@)",
              [self isKindOfClass:[AVCaptureAudioDataOutput class]] ? @"audio" : @"video",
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

static void VCInstallHookOnClass(Class cls) {
    SEL origSel = @selector(setSampleBufferDelegate:queue:);
    SEL newSel  = @selector(vcam_setSampleBufferDelegate:queue:);

    Method orig = class_getInstanceMethod(cls, origSel);
    Method repl = class_getInstanceMethod([VCAMHook class], newSel);
    if (!orig || !repl) {
        NSLog(@"[VCAM] ERROR: %@ 上没有 setSampleBufferDelegate:queue: (orig=%p repl=%p)",
              NSStringFromClass(cls), orig, repl);
        return;
    }

    // 先把替换实现装到目标类上，再交换，避免污染其它类
    if (class_addMethod(cls, newSel,
                        method_getImplementation(repl),
                        method_getTypeEncoding(repl))) {
        repl = class_getInstanceMethod(cls, newSel);
    }
    method_exchangeImplementations(orig, repl);
    NSLog(@"[VCAM] hook installed on %@.setSampleBufferDelegate:queue:",
          NSStringFromClass(cls));
}

__attribute__((constructor)) static void vcam_install(void) {
    NSLog(@"[VCAM] tweak loaded (self-written, no license server)");
    [VCConfig logEffectiveConfig];

    VCInstallHookOnClass([AVCaptureVideoDataOutput class]);
    VCInstallHookOnClass([AVCaptureAudioDataOutput class]);

    // USB 数据线直连：提前把 38471 监听拉起来，等电脑端连入。
    // 必须在抖音自己初始化摄像头之前就绪，否则第一波帧会被真摄像头占住。
    if ([[VCConfig mode] isEqualToString:@"usb"]) {
        [[VCUSBReceiver shared] start];
        NSLog(@"[VCAM] USB 模式：接收端已提前启动");
    }

    // 设置面板：独立 UIWindow + 悬浮球，延迟一点等抖音自己的窗口就绪
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [VCSettingsUI install];

        // 电脑控制台：配置了 console 地址才启动，否则什么都不做
        [[VCSync shared] start];
    });
}

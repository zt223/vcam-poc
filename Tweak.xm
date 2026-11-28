#import <AVFoundation/AVFoundation.h>
#import "VCDelegateProxy.h"
#import "VCFrameSource.h"
#import "VCStreamSource.h"
#import "VCConfig.h"

// 插件被加载时打印一次生效配置，方便确认 plist 有没有被读到。
%ctor {
    NSLog(@"[VCAM] tweak loaded (self-written, no license check)");
    [VCConfig logEffectiveConfig];
}

// ============================================================
// 阶段一：验证 Hook 链路是否打通
// 目标：让 App 的摄像头预览出现滚动彩条。
// 出现彩条 == delegate 被成功接管 + 帧被成功替换 == 核心难点已验证。
// 后面把 paintTestPattern 换成"网络流取帧"，就是完整方案。
// ============================================================

static BOOL VCEnabled = YES;  // 总开关，方便编译期/运行时关掉对比

%hook AVCaptureVideoDataOutput

// App 设置摄像头帧代理的入口。我们在它设置之前把 delegate 换成自己的代理。
- (void)setSampleBufferDelegate:(id<AVCaptureVideoDataOutputSampleBufferDelegate>)delegate
                          queue:(dispatch_queue_t)queue {
    if (!VCEnabled || !delegate) {
        %orig;
        return;
    }

    // 防止重复包装：如果传进来的已经是我们自己的代理，直接原样设置。
    if ([delegate isKindOfClass:[VCDelegateProxy class]]) {
        %orig;
        return;
    }

    VCDelegateProxy *proxy = [[VCDelegateProxy alloc] initWithTarget:delegate];
    NSLog(@"[VCAM] hook installed on %@ (proxy=%@)", delegate, proxy);
    %orig(proxy, queue);
}

%end

// ------------------------------------------------------------
// 可选增强：部分 App 不通过 setSampleBufferDelegate:queue: 设置，
// 而是直接读 sampleBufferDelegate 属性或走 AVCaptureSession。
// 若阶段一没出现彩条，先解注释下面这段做兜底（会让范围变大，注意性能）。
// ------------------------------------------------------------
/*
%hook AVCaptureSession
- (void)addOutput:(AVCaptureOutput *)output {
    %orig;
    if ([output isKindOfClass:[AVCaptureVideoDataOutput class]] && VCEnabled) {
        AVCaptureVideoDataOutput *vout = (AVCaptureVideoDataOutput *)output;
        id real = vout.sampleBufferDelegate;
        if (real && ![real isKindOfClass:[VCDelegateProxy class]]) {
            VCDelegateProxy *proxy = [[VCDelegateProxy alloc] initWithTarget:real];
            [vout setSampleBufferDelegate:proxy queue:dispatch_get_main_queue()];
        }
    }
}
%end
*/

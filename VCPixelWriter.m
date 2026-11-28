#import "VCPixelWriter.h"
#import "VCDedup.h"
#import <CoreGraphics/CoreGraphics.h>
#import <os/lock.h>
#import <math.h>

// ============================================================
// 摄像头回调 buffer 的格式现实：
//   抖音直播走 VolcEngineRTC，它给 AVCaptureVideoDataOutput 设的
//   videoSettings 通常是 420f（NV12 双平面全范围），不是 BGRA。
//   所以必须能往 NV12 里写，否则每帧都会被跳过。
// ============================================================

static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;

static CIContext *VCSharedCIContext(void) {
    static CIContext *ctx = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 默认走 Metal，后台也能渲染；关掉工作色彩空间减少一次转换
        ctx = [CIContext contextWithOptions:@{
            kCIContextWorkingColorSpace : (id)[NSNull null],
        }];
    });
    return ctx;
}

// 复用的 BGRA 中转缓冲（NV12 路线要先在 BGRA 上渲染，再转平面）
static CVPixelBufferRef gScratch = NULL;
static size_t gScratchW = 0, gScratchH = 0;

static CVPixelBufferRef VCScratchBuffer(size_t w, size_t h) {
    if (gScratch && gScratchW == w && gScratchH == h) return gScratch;
    if (gScratch) { CVPixelBufferRelease(gScratch); gScratch = NULL; }
    NSDictionary *attrs = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
        (id)kCVPixelBufferCGImageCompatibilityKey : @NO,
        (id)kCVPixelBufferCGBitmapContextCompatibilityKey : @NO,
    };
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA,
                            (__bridge CFDictionaryRef)attrs, &pb) != kCVReturnSuccess) {
        return NULL;
    }
    gScratch = pb; gScratchW = w; gScratchH = h;
    return pb;
}

/// 把 img 缩放/居中到 dst 尺寸的坐标系里；fill=YES 裁剪铺满，NO 留黑边
static CIImage *VCFittedImage(CIImage *img, CGSize dst, BOOL fill) {
    CGRect ext = img.extent;
    if (ext.size.width <= 0 || ext.size.height <= 0) return nil;

    // 先把 extent 归到原点，否则后面算居中会偏
    CIImage *n = [img imageByApplyingTransform:
                  CGAffineTransformMakeTranslation(-ext.origin.x, -ext.origin.y)];

    CGFloat sx = dst.width / ext.size.width;
    CGFloat sy = dst.height / ext.size.height;
    CGFloat s = fill ? MAX(sx, sy) : MIN(sx, sy);

    // 实时扰动（几何）：整体再放大一点点，配合随机平移。
    // 先放大再位移，放大倍数 >= 1，所以平移不会露出黑边。
    s *= [[VCDedup shared] scaleFactor];

    CIImage *scaled = [n imageByApplyingTransform:CGAffineTransformMakeScale(s, s)];
    CGRect se = scaled.extent;
    CGPoint jit = [[VCDedup shared] offsetForSize:dst];
    CGFloat ox = (dst.width - se.size.width) / 2.0 - se.origin.x + jit.x;
    CGFloat oy = (dst.height - se.size.height) / 2.0 - se.origin.y + jit.y;
    CIImage *moved = [scaled imageByApplyingTransform:CGAffineTransformMakeTranslation(ox, oy)];

    // 黑底：fit 模式留边、fill 模式防止取整露缝
    CIImage *black = [CIImage imageWithColor:[CIColor colorWithRed:0 green:0 blue:0 alpha:1]];
    CIImage *over = [moved imageByCompositingOverImage:black];
    return [over imageByCroppingToRect:CGRectMake(0, 0, dst.width, dst.height)];
}

/// 实时扰动（色彩）：亮度微偏 + RGB 通道增益微调。
/// 用 CIColorMatrix 做，在 Metal 上基本免费。
/// 参数全部在 1.0 附近，肉眼看不出来，但每个像素值都和上一次不同。
static CIImage *VCColorPerturb(CIImage *img) {
    VCDedup *d = [VCDedup shared];
    CGFloat r = [d rGain];
    CGFloat g = [d gGain];
    CGFloat b = [d bGain];
    CGFloat bias = [d bias];

    if (fabs(r - 1.0) < 0.0006 && fabs(g - 1.0) < 0.0006 &&
        fabs(b - 1.0) < 0.0006 && fabs(bias) < 0.0006) {
        return img;
    }

    CIFilter *f = [CIFilter filterWithName:@"CIColorMatrix"];
    if (!f) return img;
    [f setValue:img forKey:kCIInputImageKey];
    [f setValue:[CIVector vectorWithX:r Y:0 Z:0 W:0] forKey:@"inputRVector"];
    [f setValue:[CIVector vectorWithX:0 Y:g Z:0 W:0] forKey:@"inputGVector"];
    [f setValue:[CIVector vectorWithX:0 Y:0 Z:b W:0] forKey:@"inputBVector"];
    [f setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:1] forKey:@"inputAVector"];
    [f setValue:[CIVector vectorWithX:bias Y:bias Z:bias W:0] forKey:@"inputBiasVector"];

    CIImage *out = f.outputImage;
    return out ?: img;
}

// ---------------- BT.709 换算（整数，够快） ----------------// 全范围:  Y = 0.2126R + 0.7152G + 0.0722B          (系数×256：54/183/19)
//          U = 128 - 0.1146R - 0.3854G + 0.5B        (×256：-29/-99/128)
//          V = 128 + 0.5R - 0.4542G - 0.0458B        (×256：128/-116/-12)
static inline int VCYFull(int r, int g, int b) {
    int v = (54 * r + 183 * g + 19 * b + 128) >> 8;
    return v < 0 ? 0 : (v > 255 ? 255 : v);
}
static inline int VCClamp(int v) { return v < 0 ? 0 : (v > 255 ? 255 : v); }
static inline int VCUFull(int r, int g, int b) {
    return VCClamp(((128 * b - 29 * r - 99 * g) >> 8) + 128);
}
static inline int VCVFull(int r, int g, int b) {
    return VCClamp(((128 * r - 116 * g - 12 * b) >> 8) + 128);
}

/// BGRA(scratch) → NV12(dst)，2x2 采样色度
static BOOL VCWriteNV12(CVPixelBufferRef src, CVPixelBufferRef dst, BOOL fullRange) {
    if (CVPixelBufferGetPlaneCount(dst) < 2) return NO;

    if (CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return NO;
    if (CVPixelBufferLockBaseAddress(dst, 0) != kCVReturnSuccess) {
        CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
        return NO;
    }

    BOOL ok = NO;
    uint8_t *sp   = CVPixelBufferGetBaseAddress(src);
    size_t  sbpr  = CVPixelBufferGetBytesPerRow(src);
    uint8_t *yp   = CVPixelBufferGetBaseAddressOfPlane(dst, 0);
    size_t  ybpr  = CVPixelBufferGetBytesPerRowOfPlane(dst, 0);
    uint8_t *cp   = CVPixelBufferGetBaseAddressOfPlane(dst, 1);
    size_t  cbpr  = CVPixelBufferGetBytesPerRowOfPlane(dst, 1);
    size_t  w     = CVPixelBufferGetWidth(dst);
    size_t  h     = CVPixelBufferGetHeight(dst);
    size_t  sw    = CVPixelBufferGetWidth(src);
    size_t  sh    = CVPixelBufferGetHeight(src);

    if (sp && yp && cp && w > 0 && h > 0 && sw >= w && sh >= h) {
        for (size_t y = 0; y < h; y += 2) {
            const uint8_t *s0 = sp + y * sbpr;
            const uint8_t *s1 = (y + 1 < h) ? s0 + sbpr : s0;
            uint8_t *y0 = yp + y * ybpr;
            uint8_t *y1 = (y + 1 < h) ? y0 + ybpr : y0;
            uint8_t *crow = cp + (y / 2) * cbpr;

            for (size_t x = 0; x < w; x += 2) {
                size_t xa = x;
                size_t xb = (x + 1 < w) ? x + 1 : x;
                const uint8_t *p00 = s0 + xa * 4;   // BGRA
                const uint8_t *p01 = s0 + xb * 4;
                const uint8_t *p10 = s1 + xa * 4;
                const uint8_t *p11 = s1 + xb * 4;

                int r0 = p00[2], g0 = p00[1], b0 = p00[0];
                int r1 = p01[2], g1 = p01[1], b1 = p01[0];
                int r2 = p10[2], g2 = p10[1], b2 = p10[0];
                int r3 = p11[2], g3 = p11[1], b3 = p11[0];

                if (fullRange) {
                    y0[xa] = (uint8_t)VCYFull(r0, g0, b0);
                    y0[xb] = (uint8_t)VCYFull(r1, g1, b1);
                    y1[xa] = (uint8_t)VCYFull(r2, g2, b2);
                    y1[xb] = (uint8_t)VCYFull(r3, g3, b3);
                } else {
                    y0[xa] = (uint8_t)(16 + ((VCYFull(r0, g0, b0) * 219) >> 8));
                    y0[xb] = (uint8_t)(16 + ((VCYFull(r1, g1, b1) * 219) >> 8));
                    y1[xa] = (uint8_t)(16 + ((VCYFull(r2, g2, b2) * 219) >> 8));
                    y1[xb] = (uint8_t)(16 + ((VCYFull(r3, g3, b3) * 219) >> 8));
                }

                int ar = (r0 + r1 + r2 + r3) >> 2;
                int ag = (g0 + g1 + g2 + g3) >> 2;
                int ab = (b0 + b1 + b2 + b3) >> 2;
                int U = VCUFull(ar, ag, ab);
                int V = VCVFull(ar, ag, ab);
                if (!fullRange) {
                    U = 128 + (((U - 128) * 224) >> 8);
                    V = 128 + (((V - 128) * 224) >> 8);
                }
                size_t cx = (x / 2) * 2;             // 色度平面按像素对存，索引是 x/2*2
                crow[cx]     = (uint8_t)VCClamp(U);
                crow[cx + 1] = (uint8_t)VCClamp(V);
            }
        }
        ok = YES;

        // 实时扰动（颗粒）：直接往 Y 平面叠噪声。
        // 放在转平面之后做，走的是纯整数循环，比在 CIImage 里叠一层快得多。
        if (ok) {
            [[VCDedup shared] applyGrainToPlane:yp bytesPerRow:ybpr width:w height:h];
        }
    }

    CVPixelBufferUnlockBaseAddress(dst, 0);
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    return ok;
}

/// 按配置纠正朝向。摄像头回调 buffer 的正负朝向跟机型/前后摄有关：
/// 前置通常已经是镜像的，某些模组还额外上下颠倒，
/// 而我们灌进去的是"已经拍好的成品视频"，它不该被镜像或翻转。
/// 变换后 extent 仍严格是 (0,0,w,h)，不影响后续 crop。
static CIImage *VCOriented(CIImage *img, CGSize dst, NSString *ori) {
    if (ori.length == 0) return img;
    BOOL mx = [ori isEqualToString:@"mirror"] || [ori isEqualToString:@"rotate180"];
    BOOL my = [ori isEqualToString:@"flip"]   || [ori isEqualToString:@"rotate180"];
    if (!mx && !my) return img;

    // x' = a*x + c*y + tx ; y' = b*x + d*y + ty  →  负系数 + 平移到正区间
    CGAffineTransform t = CGAffineTransformMake(mx ? -1 : 1, 0,
                                                0, my ? -1 : 1,
                                                mx ? dst.width : 0,
                                                my ? dst.height : 0);
    return [img imageByApplyingTransform:t];
}

@implementation VCPixelWriter

+ (BOOL)drawImage:(CIImage *)img intoPixelBuffer:(CVPixelBufferRef)dst fill:(BOOL)fill {
    return [self drawImage:img intoPixelBuffer:dst fill:fill orientation:@"normal"];
}

+ (BOOL)drawImage:(CIImage *)img
  intoPixelBuffer:(CVPixelBufferRef)dst
             fill:(BOOL)fill
      orientation:(NSString *)orientation {
    if (!img || !dst) return NO;

    // 每帧推进一次扰动参数（内部按各自周期决定要不要换值）
    [[VCDedup shared] tick];

    size_t dw = CVPixelBufferGetWidth(dst);
    size_t dh = CVPixelBufferGetHeight(dst);
    if (dw == 0 || dh == 0) return NO;

    OSType fmt = CVPixelBufferGetPixelFormatType(dst);
    CIImage *fitted = VCFittedImage(img, CGSizeMake(dw, dh), fill);
    if (!fitted) return NO;

    // 朝向纠正在"已铺满到目标尺寸"之后做，这样平移量就是 dst 的宽高，最直观
    fitted = VCOriented(fitted, CGSizeMake(dw, dh), orientation);

    // 实时扰动（色彩）—— 放在最后，所有几何变换都做完了
    fitted = VCColorPerturb(fitted);

    BOOL ok = NO;
    os_unfair_lock_lock(&gLock);
    @try {
        if (fmt == kCVPixelFormatType_32BGRA) {
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            [VCSharedCIContext() render:fitted
                        toCVPixelBuffer:dst
                                 bounds:CGRectMake(0, 0, dw, dh)
                             colorSpace:cs];
            CGColorSpaceRelease(cs);
            ok = YES;

        } else if (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                   fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
            CVPixelBufferRef scratch = VCScratchBuffer(dw, dh);
            if (scratch) {
                CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                [VCSharedCIContext() render:fitted
                            toCVPixelBuffer:scratch
                                     bounds:CGRectMake(0, 0, dw, dh)
                                 colorSpace:cs];
                CGColorSpaceRelease(cs);
                ok = VCWriteNV12(scratch, dst,
                                 fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
            }
        } else {
            // 只打一次，方便按真实 FourCC 补分支
            static OSType lastLogged = 0;
            if (lastLogged != fmt) {
                lastLogged = fmt;
                char fourcc[5] = {
                    (char)((fmt >> 24) & 0xff), (char)((fmt >> 16) & 0xff),
                    (char)((fmt >> 8) & 0xff),  (char)(fmt & 0xff), 0
                };
                NSLog(@"[VCAM] unsupported pixel format: 0x%08x (%s) — 需要补分支",
                      (unsigned)fmt, fourcc);
            }
        }
    } @catch (NSException *e) {
        NSLog(@"[VCAM] draw exception: %@", e.reason);
    } @finally {
        os_unfair_lock_unlock(&gLock);
    }
    return ok;
}

+ (NSString *)formatReport {
    os_unfair_lock_lock(&gLock);
    NSString *s = [NSString stringWithFormat:@"scratch=%zux%zu", gScratchW, gScratchH];
    os_unfair_lock_unlock(&gLock);
    return s;
}

@end

#import "VCFrameSource.h"
#import "VCPixelWriter.h"
#import "VCConfig.h"
#import <CoreVideo/CoreVideo.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreImage/CoreImage.h>
#import <UIKit/UIKit.h>

@implementation VCFrameSource {
    NSUInteger _frameCount;
    CGContextRef _ctx;
    size_t _ctxW, _ctxH;
    CFAbsoluteTime _lastLog;
}

+ (instancetype)sharedSource {
    static VCFrameSource *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[self alloc] init]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) { _lastLog = CFAbsoluteTimeGetCurrent(); }
    return self;
}

- (void)dealloc {
    if (_ctx) { CGContextRelease(_ctx); _ctx = NULL; }
}

- (NSUInteger)frameCount { return _frameCount; }

/// 生成一张 w×h 的测试图案（BGRA 位图 → CIImage）
- (CIImage *)imageForWidth:(size_t)w height:(size_t)h {
    if (w == 0 || h == 0) return nil;

    @synchronized (self) {
        if (!_ctx || _ctxW != w || _ctxH != h) {
            if (_ctx) { CGContextRelease(_ctx); _ctx = NULL; }
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            _ctx = CGBitmapContextCreate(NULL, w, h, 8, 0, cs,
                                         kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
            CGColorSpaceRelease(cs);
            _ctxW = w; _ctxH = h;
            if (!_ctx) return nil;
        }

        CGContextRef ctx = _ctx;

        // 底色：纯黑，避免和彩条混色造成误判
        CGContextSetRGBFillColor(ctx, 0, 0, 0, 1);
        CGContextFillRect(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h));

        // 8 色彩条，每 6 帧滚动一格
        static const CGFloat colors[8][3] = {
            {1,1,1},{1,1,0},{0,1,1},{0,1,0},
            {1,0,1},{1,0,0},{0,0,1},{0.1,0.1,0.1}
        };
        CGFloat barW = (CGFloat)w / 8.0;
        NSUInteger shift = (_frameCount / 6) % 8;
        for (int i = 0; i < 8; i++) {
            int idx = (i + (int)shift) % 8;
            CGContextSetRGBFillColor(ctx, colors[idx][0], colors[idx][1], colors[idx][2], 1.0);
            CGContextFillRect(ctx, CGRectMake(i * barW, 0, barW + 1, (CGFloat)h));
        }

        // 中间一个左右移动的方块，确认画面是"活"的
        CGFloat boxW = barW;
        CGFloat span = (CGFloat)w > boxW ? (CGFloat)w - boxW : 1.0f;
        CGFloat x = (CGFloat)fmod((double)(_frameCount * 5), (double)span);
        CGContextSetRGBFillColor(ctx, 0, 0, 0, 0.85);
        CGContextFillRect(ctx, CGRectMake(x, (CGFloat)h / 2 - boxW / 2, boxW, boxW));

        // ---------- 方位标记：让截图自己说明方向 ----------
        // CGContext 原点在左下、y 向上。四角色块 + 顶底三角，
        // 看截图就能判断是哪一种翻转，不用再靠读字符猜。
        //   左上=红  右上=绿  左下=蓝  右下=黄
        //   顶部中央=白色三角朝上   底部中央=黑色三角朝下
        CGFloat sq = MAX((CGFloat)w * 0.13, 60.0);
        CGContextSetRGBFillColor(ctx, 1, 0, 0, 1);   // TL 红
        CGContextFillRect(ctx, CGRectMake(0, (CGFloat)h - sq, sq, sq));
        CGContextSetRGBFillColor(ctx, 0, 1, 0, 1);   // TR 绿
        CGContextFillRect(ctx, CGRectMake((CGFloat)w - sq, (CGFloat)h - sq, sq, sq));
        CGContextSetRGBFillColor(ctx, 0, 0.4, 1, 1); // BL 蓝
        CGContextFillRect(ctx, CGRectMake(0, 0, sq, sq));
        CGContextSetRGBFillColor(ctx, 1, 0.85, 0, 1); // BR 黄
        CGContextFillRect(ctx, CGRectMake((CGFloat)w - sq, 0, sq, sq));

        CGFloat tri = sq * 0.62;
        CGFloat cx  = (CGFloat)w / 2.0;
        // 顶部中央：白色三角，尖朝上
        CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
        CGContextMoveToPoint(ctx, cx, (CGFloat)h - tri * 0.15);          // 顶点
        CGContextAddLineToPoint(ctx, cx - tri * 0.7, (CGFloat)h - tri);  // 左下
        CGContextAddLineToPoint(ctx, cx + tri * 0.7, (CGFloat)h - tri);  // 右下
        CGContextClosePath(ctx);
        CGContextFillPath(ctx);
        // 底部中央：黑色三角，尖朝下
        CGContextSetRGBFillColor(ctx, 0, 0, 0, 1);
        CGContextMoveToPoint(ctx, cx, tri * 0.15);
        CGContextAddLineToPoint(ctx, cx - tri * 0.7, tri);
        CGContextAddLineToPoint(ctx, cx + tri * 0.7, tri);
        CGContextClosePath(ctx);
        CGContextFillPath(ctx);

        // 文字：显式把 CTM 翻成 UIKit 坐标（原点左上、y 向下），
        // 这样 drawAtPoint 的位置可预测，不依赖 UIGraphicsPushContext 的隐式行为。
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, 0, (CGFloat)h);
        CGContextScaleCTM(ctx, 1, -1);

        UIFont *f      = [UIFont boldSystemFontOfSize:MAX(15.0, h / 20.0)];
        UIFont *bigF   = [UIFont boldSystemFontOfSize:MAX(22.0, h / 13.0)];
        UIGraphicsPushContext(ctx);

        [[UIColor whiteColor] set];
        [@"TOP" drawAtPoint:CGPointMake(cx - 30, sq + 6)
             withAttributes:@{NSFontAttributeName : bigF,
                              NSForegroundColorAttributeName : [UIColor whiteColor]}];
        [@"BOTTOM" drawAtPoint:CGPointMake(cx - 60, (CGFloat)h - sq - 46)
                withAttributes:@{NSFontAttributeName : bigF,
                                 NSForegroundColorAttributeName : [UIColor whiteColor]}];

        NSString *text = [NSString stringWithFormat:@"VCAM POC  frame=%lu  orient=%@",
                          (unsigned long)_frameCount, [VCConfig orientation]];
        [text drawAtPoint:CGPointMake(12, sq + 4)
           withAttributes:@{NSFontAttributeName : f,
                            NSForegroundColorAttributeName : [UIColor whiteColor]}];

        UIGraphicsPopContext();
        CGContextRestoreGState(ctx);

        CGImageRef cg = CGBitmapContextCreateImage(ctx);
        if (!cg) return nil;
        CIImage *ci = [CIImage imageWithCGImage:cg];
        CGImageRelease(cg);
        return ci;
    }
}

- (BOOL)renderIntoPixelBuffer:(CVPixelBufferRef)dst {
    if (!dst) return NO;
    size_t w = CVPixelBufferGetWidth(dst);
    size_t h = CVPixelBufferGetHeight(dst);

    CIImage *img = [self imageForWidth:w height:h];
    if (!img) return NO;

    BOOL ok = [VCPixelWriter drawImage:img intoPixelBuffer:dst
                                  fill:NO
                           orientation:[VCConfig orientation]];
    if (ok) {
        _frameCount++;
        if (CFAbsoluteTimeGetCurrent() - _lastLog > 3.0) {
            _lastLog = CFAbsoluteTimeGetCurrent();
            NSLog(@"[VCAM] pattern painted %lu frames (%zux%zu)",
                  (unsigned long)_frameCount, w, h);
        }
    }
    return ok;
}

@end

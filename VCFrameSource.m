#import "VCFrameSource.h"
#import "VCPixelWriter.h"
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

        // 帧号
        NSString *text = [NSString stringWithFormat:@"VCAM POC  frame=%lu",
                          (unsigned long)_frameCount];
        UIGraphicsPushContext(ctx);
        [text drawAtPoint:CGPointMake(12, 12)
           withAttributes:@{
               NSFontAttributeName : [UIFont boldSystemFontOfSize:MAX(14.0, h / 22.0)],
               NSForegroundColorAttributeName : [UIColor whiteColor],
           }];
        UIGraphicsPopContext();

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

    BOOL ok = [VCPixelWriter drawImage:img intoPixelBuffer:dst fill:NO];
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

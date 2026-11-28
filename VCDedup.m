#import "VCDedup.h"
#import "VCConfig.h"
#import <QuartzCore/QuartzCore.h>
#import <os/lock.h>
#import <math.h>

// ============================================================
// 实时扰动参数发生器
//
// 设计原则：所有变化都必须是"人眼人耳几乎无感、但像素值确实变了"。
// 参数周期各自独立（5~50 秒），互不同步，避免周期性被识别。
// ============================================================

typedef struct {
    float minVal;
    float maxVal;
    float cur;
    double nextAt;      // 下次换值的时刻（CACurrentMediaTime）
} VCParam;

typedef struct {
    float sMin, sMax;      // 整体缩放
    float jMax;            // 最大平移像素
    float bMin, bMax;      // 亮度偏移（归一化）
    float gMin, gMax;      // 颗粒强度（像素级 ±值）
    float aMin, aMax;      // 音频增益
} VCProfile;

// 三档：轻 / 中（对标四海预设2）/ 强
static const VCProfile kVCProfiles[3] = {
    { 1.000f, 1.015f, 1.5f, -0.006f,  0.006f, 1.0f, 3.0f, 0.985f, 1.015f },
    { 1.005f, 1.030f, 3.0f, -0.012f,  0.012f, 2.0f, 5.0f, 0.965f, 1.035f },
    { 1.010f, 1.055f, 5.0f, -0.020f,  0.020f, 3.0f, 7.0f, 0.945f, 1.055f },
};

static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
static uint8_t gNoise[256 * 256];
static BOOL gNoiseReady = NO;
static uint32_t gFrameSeed = 1;

static inline float VCRand01(void) {
    return (float)arc4random_uniform(1000000) / 1000000.0f;
}

static void VCInitNoise(void) {
    if (gNoiseReady) return;
    uint32_t s = 0x9e3779b9u;
    for (int i = 0; i < 256 * 256; i++) {
        s ^= s << 13; s ^= s >> 17; s ^= s << 5;
        gNoise[i] = (uint8_t)(s >> 24);
    }
    gNoiseReady = YES;
}

static void VCParamUpdate(VCParam *p, double now, float ivMin, float ivMax) {
    if (p->nextAt > now) return;
    p->cur = p->minVal + (p->maxVal - p->minVal) * VCRand01();
    p->nextAt = now + ivMin + (ivMax - ivMin) * VCRand01();
}

@interface VCDedup ()
- (void)applyProfileIfNeeded;
- (CGFloat)gainFor:(VCParam *)p;
- (BOOL)active;
@end

@implementation VCDedup {
    VCParam _scale;
    VCParam _jx;
    VCParam _jy;
    VCParam _bright;
    VCParam _rg;
    VCParam _gg;
    VCParam _bg;
    VCParam _grain;
    VCParam _again;

    NSInteger _lastLevel;
}

+ (instancetype)shared {
    static VCDedup *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[self alloc] init]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lastLevel = -1;
        VCInitNoise();
        [self applyProfileIfNeeded];
    }
    return self;
}

- (BOOL)enabled {
    return [VCConfig dedupEnabled];
}

// 真正要不要动手，看这条。
//
// 流模式（hls）下扰动已经在电脑端、编码之前做完了：
//   电脑解码 → ffmpeg 滤镜扰动 → NVENC 编码 → 手机
// 手机拿到的这一帧本身就是扰动过的，再叠一层只会把 CPU/发热
// 翻一倍（每帧 92 万像素查表），画质还要再损一次。
// 所以手机端在流模式下必须"只解码、不加工"。
- (BOOL)active {
    if (![VCConfig dedupEnabled]) return NO;
    if ([[VCConfig mode] isEqualToString:@"hls"]) return NO;
    return YES;
}

- (NSInteger)level {
    NSInteger lv = [VCConfig dedupLevel];
    if (lv < 1) lv = 1;
    if (lv > 3) lv = 3;
    return lv;
}

- (void)applyProfileIfNeeded {
    NSInteger lv = [self level];
    if (lv == _lastLevel) return;
    _lastLevel = lv;

    const VCProfile *p = &kVCProfiles[lv - 1];

    _scale.minVal = p->sMin;  _scale.maxVal = p->sMax;
    _jx.minVal = -p->jMax;    _jx.maxVal = p->jMax;
    _jy.minVal = -p->jMax;    _jy.maxVal = p->jMax;
    _bright.minVal = p->bMin; _bright.maxVal = p->bMax;
    _rg.minVal = 0.990f;      _rg.maxVal = 1.010f;
    _gg.minVal = 0.990f;      _gg.maxVal = 1.010f;
    _bg.minVal = 0.990f;      _bg.maxVal = 1.010f;
    _grain.minVal = p->gMin;  _grain.maxVal = p->gMax;
    _again.minVal = p->aMin;  _again.maxVal = p->aMax;

    // 立刻取一组初值，别等第一个周期
    double now = CACurrentMediaTime();
    _scale.nextAt = 0;   VCParamUpdate(&_scale, now, 8.0f, 15.0f);
    _jx.nextAt = 0;      VCParamUpdate(&_jx, now, 8.0f, 15.0f);
    _jy.nextAt = 0;      VCParamUpdate(&_jy, now, 8.0f, 15.0f);
    _bright.nextAt = 0;  VCParamUpdate(&_bright, now, 5.0f, 10.0f);
    _rg.nextAt = 0;      VCParamUpdate(&_rg, now, 5.0f, 10.0f);
    _gg.nextAt = 0;      VCParamUpdate(&_gg, now, 5.0f, 10.0f);
    _bg.nextAt = 0;      VCParamUpdate(&_bg, now, 5.0f, 10.0f);
    _grain.nextAt = 0;   VCParamUpdate(&_grain, now, 5.0f, 10.0f);
    _again.nextAt = 0;   VCParamUpdate(&_again, now, 20.0f, 50.0f);

    NSLog(@"[VCAM] 实时扰动档位 = %ld（缩放 %.3f~%.3f，颗粒 %.1f~%.1f，音频 %.3f~%.3f）",
          (long)lv, p->sMin, p->sMax, p->gMin, p->gMax, p->aMin, p->aMax);
}

- (void)tick {
    if (![self active]) return;

    os_unfair_lock_lock(&gLock);
    [self applyProfileIfNeeded];
    double now = CACurrentMediaTime();
    VCParamUpdate(&_scale, now, 8.0f, 15.0f);
    VCParamUpdate(&_jx, now, 8.0f, 15.0f);
    VCParamUpdate(&_jy, now, 8.0f, 15.0f);
    VCParamUpdate(&_bright, now, 5.0f, 10.0f);
    VCParamUpdate(&_rg, now, 5.0f, 10.0f);
    VCParamUpdate(&_gg, now, 5.0f, 10.0f);
    VCParamUpdate(&_bg, now, 5.0f, 10.0f);
    VCParamUpdate(&_grain, now, 5.0f, 10.0f);
    VCParamUpdate(&_again, now, 20.0f, 50.0f);
    gFrameSeed++;
    os_unfair_lock_unlock(&gLock);
}

- (CGFloat)scaleFactor {
    if (![self active]) return 1.0;
    os_unfair_lock_lock(&gLock);
    float v = _scale.cur > 0 ? _scale.cur : 1.0f;
    os_unfair_lock_unlock(&gLock);
    return (CGFloat)v;
}

- (CGPoint)offsetForSize:(CGSize)size {
    if (![self active]) return CGPointZero;
    os_unfair_lock_lock(&gLock);
    CGFloat x = (CGFloat)_jx.cur;
    CGFloat y = (CGFloat)_jy.cur;
    os_unfair_lock_unlock(&gLock);
    // 给个上限，别越界露黑边
    CGFloat lim = MIN(size.width, size.height) * 0.02;
    if (lim < 1.0) lim = 1.0;
    if (x > lim) x = lim;  if (x < -lim) x = -lim;
    if (y > lim) y = lim;  if (y < -lim) y = -lim;
    return CGPointMake(x, y);
}

- (CGFloat)rGain { return [self gainFor:&_rg]; }
- (CGFloat)gGain { return [self gainFor:&_gg]; }
- (CGFloat)bGain { return [self gainFor:&_bg]; }

- (CGFloat)gainFor:(VCParam *)p {
    if (![self active]) return 1.0;
    os_unfair_lock_lock(&gLock);
    float v = p->cur > 0 ? p->cur : 1.0f;
    os_unfair_lock_unlock(&gLock);
    return (CGFloat)v;
}

- (CGFloat)bias {
    if (![self active]) return 0.0;
    os_unfair_lock_lock(&gLock);
    float v = _bright.cur;
    os_unfair_lock_unlock(&gLock);
    return (CGFloat)v;
}

- (CGFloat)audioGain {
    if (![self active]) return 1.0;
    os_unfair_lock_lock(&gLock);
    float v = _again.cur > 0 ? _again.cur : 1.0f;
    os_unfair_lock_unlock(&gLock);
    return (CGFloat)v;
}

- (BOOL)shouldDropFrame {
    if (![self active]) return NO;
    // 约 2%：让它偶尔掉一帧，节奏上跟固定帧率错开
    return arc4random_uniform(1000) < 20;
}

- (void)applyGrainToPlane:(uint8_t *)y
              bytesPerRow:(size_t)bpr
                    width:(size_t)w
                   height:(size_t)h {
    if (!y || w == 0 || h == 0) return;
    if (![self active]) return;

    os_unfair_lock_lock(&gLock);
    float g = _grain.cur;
    uint32_t seed = gFrameSeed;
    os_unfair_lock_unlock(&gLock);

    if (g < 0.5f) return;                       // 太弱就别浪费 CPU
    int g256 = (int)(g * 256.0f);               // 强度定点化，避免每像素浮点乘

    for (size_t row = 0; row < h; row++) {
        uint8_t *p = y + row * bpr;
        const uint8_t *n = gNoise + (((row + seed) & 0xFF) << 8);
        for (size_t x = 0; x < w; x++) {
            int d = (((int)n[(x + seed) & 0xFF] - 128) * g256) >> 15;
            int v = (int)p[x] + d;
            p[x] = (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v));
        }
    }
}

@end

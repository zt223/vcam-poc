#import "VCStreamSource.h"
#import "VCConfig.h"
#import "VCPixelWriter.h"
#import "VCDedup.h"
#import "VCAudioSource.h"
#import <AVFoundation/AVFoundation.h>
#import <MediaToolbox/MediaToolbox.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>
#import <stdarg.h>

// ============================================================
// 文件日志
//
// NSLog 在真机上没人看得见（Windows 上没有 Console.app）。
// 所以同时写一份到 Documents/vcam.log ——「文件」App → 我的 iPhone
// → 抖音 → vcam.log 就能直接读到，出问题不用再靠猜。
// 调用点都做了节流，最频繁也是每秒一条，不会把日志撑爆。
// ============================================================

static void VCLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    NSLog(@"[VCAM] %@", msg);

    static dispatch_queue_t q = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("vcam.filelog", NULL);
    });
    dispatch_async(q, ^{
        @autoreleasepool {
            NSString *dir = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                                 NSUserDomainMask, YES) firstObject];
            if (!dir) return;
            NSString *path = [dir stringByAppendingPathComponent:@"vcam.log"];
            NSString *line = [NSString stringWithFormat:@"%@ %@\n",
                              [NSDateFormatter localizedStringFromDate:[NSDate date]
                                                            dateStyle:NSDateFormatterNoStyle
                                                            timeStyle:NSDateFormatterMediumStyle],
                              msg];
            NSDictionary *at = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
            if ([at fileSize] > 1024 * 512) {
                // 超过 512KB 就清空，别让它无限长
                [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            }
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
            if (!fh) {
                [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
                return;
            }
            @try {
                [fh seekToEndOfFile];
                [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
                [fh closeFile];
            } @catch (__unused NSException *e) {}
        }
    });
}

// ============================================================
// 直播流的音频：MTAudioProcessingTap
//
// 画面是 AVPlayer 硬解出来的，声音也必须从同一个 AVPlayer 里取，
// 否则就是两套时钟。tap 挂在音频轨上，拿到的是跟画面同一时刻的 PCM，
// 直接回灌给 VCAudioSource，再由它原地写进采集回调的 buffer。
//
// 这样手机端在流模式下只做两件事：硬解 + 拷贝。
// 去重、滤镜、编码全部在电脑上，发热和 CPU 都不在手机上。
// ============================================================

static void VCTapInit(MTAudioProcessingTapRef tap, void *clientInfo, void **tapStorageOut) {
    if (tapStorageOut) *tapStorageOut = clientInfo;
}

static void VCTapFinalize(MTAudioProcessingTapRef tap) {
    [[VCAudioSource shared] endLiveAudio];
}

static void VCTapPrepare(MTAudioProcessingTapRef tap,
                         CMItemCount maxFrames,
                         const AudioStreamBasicDescription *processingFormat) {
    [[VCAudioSource shared] beginLiveAudioWithFormat:processingFormat];
}

static void VCTapUnprepare(MTAudioProcessingTapRef tap) {
    [[VCAudioSource shared] endLiveAudio];
}

static void VCTapProcess(MTAudioProcessingTapRef tap,
                         CMItemCount numberFrames,
                         MTAudioProcessingTapFlags flags,
                         AudioBufferList *bufferListInOut,
                         CMItemCount *numberFramesOut,
                         MTAudioProcessingTapFlags *flagsOut) {
    // 数一下 tap 到底有没有被调用：这是「有画面没声音」唯一能自证的地方。
    // 有回调 = 播放器在走音频管线（问题在采集侧）；没回调 = 播放器根本没渲染音频。
    static unsigned long long gTapCalls = 0;
    gTapCalls++;
    if (gTapCalls == 1 || gTapCalls % 2400 == 0) {
        VCLog(@"音频 tap 回调 #%llu", gTapCalls);
    }
    OSStatus st = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut,
                                                     flagsOut, NULL, numberFramesOut);
    if (st != noErr || !bufferListInOut || !numberFramesOut || *numberFramesOut <= 0) return;
    [[VCAudioSource shared] pushLiveAudio:bufferListInOut frames:(NSUInteger)*numberFramesOut];
}

static MTAudioProcessingTapRef VCCreateAudioTap(void) {
    MTAudioProcessingTapCallbacks cbs;
    memset(&cbs, 0, sizeof(cbs));
    cbs.version = kMTAudioProcessingTapCallbacksVersion_0;
    cbs.clientInfo = NULL;
    cbs.init = VCTapInit;
    cbs.finalize = VCTapFinalize;
    cbs.prepare = VCTapPrepare;
    cbs.unprepare = VCTapUnprepare;
    cbs.process = VCTapProcess;

    MTAudioProcessingTapRef tap = NULL;
    OSStatus st = MTAudioProcessingTapCreate(kCFAllocatorDefault, &cbs,
                                             kMTAudioProcessingTapCreationFlag_PostEffects, &tap);
    if (st != noErr) {
        NSLog(@"[VCAM] 音频 tap 创建失败: %d（直播将退回本地音频，可能音画不同步）", (int)st);
        return NULL;
    }
    return tap;
}


@interface VCStreamSource ()
@property (nonatomic, readwrite) BOOL ready;
@property (nonatomic, readwrite) NSUInteger renderedFrames;
@end

@implementation VCStreamSource {
    // ---- 本地文件 ----
    AVURLAsset *_asset;
    AVAssetReader *_reader;
    AVAssetReaderTrackOutput *_readerOut;

    // ---- HLS ----
    AVPlayer *_player;
    AVPlayerItem *_item;
    AVPlayerItemVideoOutput *_videoOut;
    MTAudioProcessingTapRef _tap;
    BOOL _tapAttached;
    // HLS 的 asset.tracks 是异步加载的：刚 readyToPlay 时往往是空数组。
    // 原来只在 readyToPlay 那一刻同步取一次，取不到就永久放弃 —— 表现就是「有画面没声音」。
    // 现在改成多轮重试 + 从 _item.tracks 兜底。
    NSInteger _tapTries;
    NSUInteger _audioTrackID;

    NSString *_activeKey;
    CFAbsoluteTime _lastLog;

    // ---- HLS 帧缓存 ----
    // 直播流被 AVPlayer 播的时候，只要缓冲没跟上就会 rate=0 停一下，
    // 那一瞬间 hasNewPixelBufferForItemTime 是 NO。以前这里直接 return NO，
    // 调用方就回退到彩条 —— 于是画面一卡就变彩条，看起来就是「一直彩条」。
    // 正确做法跟所有直播管线一样：没有新帧就重复上一帧。
    CVPixelBufferRef _lastFrame;
    CFAbsoluteTime _lastDiag;
    unsigned long long _missCount;
}

+ (instancetype)sharedSource {
    static VCStreamSource *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[self alloc] init]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) { _lastLog = CFAbsoluteTimeGetCurrent(); }
    return self;
}

- (BOOL)fillMode {
    return [[VCConfig fit] isEqualToString:@"fill"];
}

#pragma mark - 入口

- (BOOL)renderIntoPixelBuffer:(CVPixelBufferRef)dst {
    if (!dst) return NO;

    NSString *mode = [VCConfig mode];
    BOOL ok = NO;

    @synchronized (self) {
        if ([mode isEqualToString:@"file"]) {
            ok = [self renderFileInto:dst];
        } else if ([mode isEqualToString:@"hls"]) {
            ok = [self renderHLSInto:dst];
        } else if ([mode isEqualToString:@"usb"]) {
            ok = [self renderUSBInto:dst];
        } else {
            // 模式值不认识 —— 以前这里是静默什么都不画，只能看到彩条。
            static NSString *lastBad = nil;
            if (![lastBad isEqualToString:mode ?: @"(nil)"]) {
                lastBad = [mode copy] ?: @"(nil)";
                VCLog(@"画面来源模式无法识别: %@（面板里选了「电脑推流」但配置没写进去？）",
                      mode ?: @"(nil)");
            }
        }
    }

    if (ok) {
        self.renderedFrames = self.renderedFrames + 1;
        if (CFAbsoluteTimeGetCurrent() - _lastLog > 3.0) {
            _lastLog = CFAbsoluteTimeGetCurrent();
            NSLog(@"[VCAM] %@ rendered %lu frames (err=%@)",
                  mode, (unsigned long)self.renderedFrames, self.lastError ?: @"none");
        }
    }
    return ok;
}

#pragma mark - 本地文件

- (BOOL)ensureFileReaderForPath:(NSString *)path {
    if (_reader && [_activeKey isEqualToString:path]) return YES;

    [self teardownFileReader];

    NSURL *url = [NSURL fileURLWithPath:path];
    _asset = [AVURLAsset URLAssetWithURL:url
                                 options:@{AVURLAssetPreferPreciseDurationAndTimingKey : @YES}];

    AVAssetTrack *track = [[_asset tracksWithMediaType:AVMediaTypeVideo] firstObject];
    if (!track) {
        self.lastError = @"no video track";
        NSLog(@"[VCAM] %@ 里没有视频轨", path);
        return NO;
    }

    NSError *err = nil;
    _reader = [[AVAssetReader alloc] initWithAsset:_asset error:&err];
    if (!_reader) {
        self.lastError = err.localizedDescription ?: @"reader init failed";
        NSLog(@"[VCAM] AVAssetReader init 失败: %@", self.lastError);
        return NO;
    }

    NSDictionary *settings = @{
        (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
    };
    _readerOut = [[AVAssetReaderTrackOutput alloc] initWithTrack:track outputSettings:settings];
    _readerOut.alwaysCopiesSampleData = NO;

    if (![_reader canAddOutput:_readerOut]) {
        self.lastError = @"cannot add output";
        _reader = nil; _readerOut = nil;
        return NO;
    }
    [_reader addOutput:_readerOut];
    [_reader startReading];

    _activeKey = [path copy];
    self.ready = YES;
    self.lastError = nil;
    NSLog(@"[VCAM] file source started: %@ (%.1fs)",
          path, CMTimeGetSeconds(_asset.duration));
    return YES;
}

- (void)teardownFileReader {
    if (_reader) {
        if (_reader.status == AVAssetReaderStatusReading) [_reader cancelReading];
        _reader = nil;
    }
    _readerOut = nil;
    _asset = nil;
    _activeKey = nil;
}

- (BOOL)renderFileInto:(CVPixelBufferRef)dst {
    // 正在读就不重新解析路径，否则每帧都要扫一次目录
    NSString *path = _activeKey ?: [VCConfig localVideoPath];
    if (!path) {
        self.lastError = @"no local video";
        return NO;
    }
    if (![self ensureFileReaderForPath:path]) return NO;

    CMSampleBufferRef sb = [_readerOut copyNextSampleBuffer];

    // 速度抖动：约 2% 概率丢一帧，让播放节奏和固定帧率错开
    if (sb && [[VCDedup shared] shouldDropFrame]) {
        CFRelease(sb);
        sb = [_readerOut copyNextSampleBuffer];
    }

    // 读到头 → 立刻重开一个 reader，做到无缝循环
    if (!sb) {
        [self teardownFileReader];
        if (![self ensureFileReaderForPath:path]) return NO;
        sb = [_readerOut copyNextSampleBuffer];
    }
    if (!sb) return NO;

    BOOL ok = NO;
    CVPixelBufferRef px = CMSampleBufferGetImageBuffer(sb);
    if (px) {
        CIImage *img = [CIImage imageWithCVPixelBuffer:px];
        ok = [VCPixelWriter drawImage:img intoPixelBuffer:dst
                                 fill:[self fillMode]
                          orientation:[VCConfig orientation]];
    }
    CFRelease(sb);
    return ok;
}

#pragma mark - HLS

- (void)startHLSWithURL:(NSString *)urlString {
    [self teardownHLS];

    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        self.lastError = @"bad stream url";
        return;
    }

    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:url];
    // 直播流要多攒几秒再播，否则每播完一片就断一次
    item.preferredForwardBufferDuration = 6.0;

    NSDictionary *attrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
    };
    AVPlayerItemVideoOutput *out =
        [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:attrs];
    [item addOutput:out];

    // 没有 AVPlayerLayer 的情况下，让 output 独占解码输出；
    // 再让它「有新帧就通知」，比纯轮询可靠 —— 轮询在 stall 时会漏帧。
    out.suppressesPlayerRendering = YES;
    [out requestNotificationOfMediaDataChangeWithAdvanceInterval:0.1];

    _videoOut = out;
    _item = item;

    _tap = VCCreateAudioTap();
    _tapTries = 0;

    AVPlayer *p = [AVPlayer playerWithPlayerItem:item];
    // 不能用 muted：muted 会直接跳过音频渲染，tap 就收不到数据了。
    // 用 volume=0 静音 —— 音量是在输出单元上生效的，tap 在它之前拿到的是原幅度。
    p.muted = NO;
    p.volume = 0.0f;
    // 原来是 NO（不等缓冲直接播）。直播流这样会每播两秒就 stall 一次，
    // rate 归零 → hasNewPixelBuffer 恒为 NO → 画面回退成彩条。
    p.automaticallyWaitsToMinimizeStalling = YES;
    _player = p;

    [item addObserver:self forKeyPath:@"status" options:NSKeyValueObservingOptionNew context:NULL];
    if (item.status == AVPlayerItemStatusReadyToPlay) {
        [self attachAudioTap];
    }

    [_player play];

    _activeKey = [urlString copy];
    self.ready = YES;
    VCLog(@"hls 启动: %@", urlString);
}

// HLS 的 asset.tracks 是异步加载的，刚 readyToPlay 时经常还是空数组。
// 先走 asset.tracks，取不到再从 AVPlayerItemTrack 里兜底。
- (AVAssetTrack *)audioTrackOfItem:(AVPlayerItem *)item {
    AVAssetTrack *at = [[item.asset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    if (at) return at;

    for (AVPlayerItemTrack *t in item.tracks) {
        AVAssetTrack *a = t.assetTrack;
        if (a && [a.mediaType isEqualToString:AVMediaTypeAudio]) return a;
    }
    return nil;
}

- (void)applyAudioTapToTrack:(AVAssetTrack *)at {
    AVMutableAudioMixInputParameters *params =
        [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:at];
    params.audioTapProcessor = _tap;

    AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
    mix.inputParameters = @[params];
    _item.audioMix = mix;
}

- (void)attachAudioTap {
    if (_tapAttached || !_tap || !_item) return;

    AVAssetTrack *at = [self audioTrackOfItem:_item];
    if (!at) {
        // 还没加载出来就排队重试，不要一次取不到就永久放弃（这是 G9「有画面没声音」的根因）
        _tapTries++;
        if (_tapTries <= 20) {
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(0.4 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakSelf attachAudioTap];
            });
        } else {
            VCLog(@"[失败] 重试 %ld 次仍取不到音频轨：asset=%lu 条 item=%lu 条 —— "
                  @"电脑端推流要带 -c:a aac", (long)_tapTries,
                  (unsigned long)[[_item.asset tracksWithMediaType:AVMediaTypeAudio] count],
                  (unsigned long)[_item.tracks count]);
        }
        return;
    }

    [self applyAudioTapToTrack:at];

    _audioTrackID = (NSUInteger)at.trackID;
    _tapAttached = YES;

    AVAudioSession *s = [AVAudioSession sharedInstance];
    VCLog(@"音频 tap 已挂上：trackID=%d 第 %ld 次尝试 会话 %@/%@ %.0fHz 输入%@",
          (int)at.trackID, (long)_tapTries + 1, s.category, s.mode, s.sampleRate,
          s.isInputAvailable ? @"可用" : @"不可用");

    // 播放开始之后才设的 audioMix，有些 iOS 版本不会重建音频管线。
    // 隔一会儿用新建的 mix 实例再应用一次，强制生效。
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        typeof(self) s2 = weakSelf;
        if (!s2 || !s2->_tapAttached || !s2->_item) return;
        AVAssetTrack *again = [s2 audioTrackOfItem:s2->_item];
        if (!again) return;
        [s2 applyAudioTapToTrack:again];
        VCLog(@"音频 tap 二次应用（强制重建音频管线）");
    });
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    if ([keyPath isEqualToString:@"status"] && object == _item) {
        if (_item.status == AVPlayerItemStatusReadyToPlay) {
            VCLog(@"流就绪 readyToPlay（时长 %.1fs）", CMTimeGetSeconds(_item.duration));
            [self attachAudioTap];
        } else if (_item.status == AVPlayerItemStatusFailed) {
            VCLog(@"流加载失败: %@ / %@",
                  _item.error.localizedDescription ?: @"?",
                  _item.error.userInfo ?: @{});
        }
        return;
    }
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
}

- (void)teardownHLS {
    if (_item) {
        @try {
            [_item removeObserver:self forKeyPath:@"status"];
        } @catch (__unused NSException *e) {
            // 没加上观察者就拆，忽略
        }
        _item.audioMix = nil;
        _item = nil;
    }
    if (_player) { [_player pause]; _player = nil; }
    _videoOut = nil;
    _tapAttached = NO;
    _tapTries = 0;
    if (_tap) { CFRelease(_tap); _tap = NULL; }
    if (_lastFrame) { CVPixelBufferRelease(_lastFrame); _lastFrame = NULL; }
    [[VCAudioSource shared] endLiveAudio];
    if ([[VCConfig mode] isEqualToString:@"hls"]) _activeKey = nil;
}

- (BOOL)renderHLSInto:(CVPixelBufferRef)dst {
    NSString *url = [VCConfig streamURL];
    if (!_player || ![_activeKey isEqualToString:url]) {
        [self startHLSWithURL:url];
    }
    if (!_videoOut) return NO;

    // 用主机时间换算 item 时间，这是 AVPlayerItemVideoOutput 的标准用法。
    // 直接读 currentItemTime 在刚起播时可能无效，会导致永远 hasNewPixelBuffer=NO。
    CMTime itemTime = [_videoOut itemTimeForHostTime:CACurrentMediaTime()];

    CVPixelBufferRef fresh = NULL;
    if (CMTIME_IS_VALID(itemTime) &&
        [_videoOut hasNewPixelBufferForItemTime:itemTime]) {
        fresh = [_videoOut copyPixelBufferForItemTime:itemTime itemTimeForDisplay:NULL];
    }
    // 主机时间那条走空（起播第一秒、或者 stall 之后时间轴重算）时，
    // 再用播放器当前位置问一次。两条都试，比只试一条稳。
    if (!fresh && _item) {
        CMTime t2 = _item.currentTime;
        if (CMTIME_IS_VALID(t2) && [_videoOut hasNewPixelBufferForItemTime:t2]) {
            fresh = [_videoOut copyPixelBufferForItemTime:t2 itemTimeForDisplay:NULL];
        }
    }

    if (fresh) {
        if (_lastFrame) CVPixelBufferRelease(_lastFrame);
        _lastFrame = CVPixelBufferRetain(fresh);
        _missCount = 0;
    }

    CVPixelBufferRef use = fresh ? fresh : _lastFrame;   // 借用，别 release
    if (!use) {
        // 一帧都还没拿到过，这才是真异常。每秒最多记一条，把状态全打出来。
        _missCount++;
        if (CFAbsoluteTimeGetCurrent() - _lastDiag > 1.0) {
            _lastDiag = CFAbsoluteTimeGetCurrent();
            NSString *tt = CMTIME_IS_VALID(itemTime)
                ? [NSString stringWithFormat:@"%.3f", CMTimeGetSeconds(itemTime)]
                : @"invalid";
            VCLog(@"hls 还没拿到帧: rate=%.2f status=%ld itemTime=%@ miss=%llu err=%@",
                  _player ? _player.rate : -1.0,
                  (long)(_item ? _item.status : -1),
                  tt, _missCount,
                  (_item && _item.error) ? _item.error.localizedDescription : @"none");
        }
        if (fresh) CVPixelBufferRelease(fresh);
        return NO;
    }

    CIImage *img = [CIImage imageWithCVPixelBuffer:use];
    BOOL ok = [VCPixelWriter drawImage:img intoPixelBuffer:dst
                                  fill:[self fillMode]
                           orientation:[VCConfig orientation]];

    // 每 5 秒报一次真实情况：有没有新帧、rate 多少
    if (CFAbsoluteTimeGetCurrent() - _lastDiag > 5.0) {
        _lastDiag = CFAbsoluteTimeGetCurrent();
        VCLog(@"hls 出帧: rate=%.2f 新帧=%d 画入=%d 累计=%llu 漏=%llu",
              _player ? _player.rate : -1.0, fresh ? 1 : 0, ok ? 1 : 0,
              self.renderedFrames, _missCount);
    }

    if (fresh) CVPixelBufferRelease(fresh);
    return ok;
}

#pragma mark - USB 数据线直连

- (BOOL)renderUSBInto:(CVPixelBufferRef)dst {
    VCUSBReceiver *usb = [VCUSBReceiver shared];
    if (!usb.listening) [usb start];

    CVPixelBufferRef frame = [usb currentPixelBuffer];  // retain 过的
    if (!frame) {
        // 还没收到第一帧：保持真实摄像头画面，不画彩条
        if (CFAbsoluteTimeGetCurrent() - _lastDiag > 2.0) {
            _lastDiag = CFAbsoluteTimeGetCurrent();
            VCLog(@"USB 还没出帧: listening=%d 视频帧=%llu 音频帧=%llu 错误=%@",
                  usb.listening, usb.videoFrames, usb.audioFrames,
                  usb.lastError ?: @"none");
        }
        return NO;
    }

    CIImage *img = [CIImage imageWithCVPixelBuffer:frame];
    BOOL ok = [VCPixelWriter drawImage:img intoPixelBuffer:dst
                                  fill:[self fillMode]
                           orientation:[VCConfig orientation]];
    CVPixelBufferRelease(frame);

    if (CFAbsoluteTimeGetCurrent() - _lastDiag > 5.0) {
        _lastDiag = CFAbsoluteTimeGetCurrent();
        VCLog(@"USB 出帧: %lux%lu 画入=%d 视频=%llu 音频=%llu",
              (unsigned long)usb.width, (unsigned long)usb.height,
              ok ? 1 : 0, usb.videoFrames, usb.audioFrames);
    }
    return ok;
}

#pragma mark - 停止

- (void)stop {
    @synchronized (self) {
        [self teardownFileReader];
        [self teardownHLS];
        if ([[VCConfig mode] isEqualToString:@"usb"]) {
            [[VCUSBReceiver shared] stop];
        }
        self.ready = NO;
    }
}

- (void)reload {
    [self stop];
    NSLog(@"[VCAM] 视频源已重置，下次取帧按新配置打开");
}

@end

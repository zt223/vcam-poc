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

    NSString *_activeKey;
    CFAbsoluteTime _lastLog;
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
    NSDictionary *attrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
    };
    AVPlayerItemVideoOutput *out =
        [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:attrs];
    [item addOutput:out];
    _videoOut = out;
    _item = item;

    _tap = VCCreateAudioTap();

    AVPlayer *p = [AVPlayer playerWithPlayerItem:item];
    // 不能用 muted：muted 会直接跳过音频渲染，tap 就收不到数据了。
    // 用 volume=0 静音 —— 音量是在输出单元上生效的，tap 在它之前拿到的是原幅度。
    p.muted = NO;
    p.volume = 0.0f;
    p.automaticallyWaitsToMinimizeStalling = NO;
    _player = p;

    [item addObserver:self forKeyPath:@"status" options:NSKeyValueObservingOptionNew context:NULL];
    if (item.status == AVPlayerItemStatusReadyToPlay) {
        [self attachAudioTap];
    }

    [_player play];

    _activeKey = [urlString copy];
    self.ready = YES;
    NSLog(@"[VCAM] hls source started: %@", urlString);
}

- (void)attachAudioTap {
    if (_tapAttached || !_tap || !_item) return;

    AVAssetTrack *at = [[_item.asset tracksWithMediaType:AVMediaTypeAudio] firstObject];
    if (!at) {
        NSLog(@"[VCAM] 这条流里没有音频轨 —— 电脑端推流要带 -c:a aac，否则只能靠手机本地音频");
        return;
    }

    AVMutableAudioMixInputParameters *params =
        [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:at];
    params.audioTapProcessor = _tap;

    AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
    mix.inputParameters = @[params];
    _item.audioMix = mix;

    _tapAttached = YES;
    NSLog(@"[VCAM] 直播音频 tap 已挂上：声音和画面同一个时钟，不再各走各的");
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    if ([keyPath isEqualToString:@"status"] && object == _item) {
        if (_item.status == AVPlayerItemStatusReadyToPlay) {
            [self attachAudioTap];
        } else if (_item.status == AVPlayerItemStatusFailed) {
            NSLog(@"[VCAM] 流加载失败: %@", _item.error.localizedDescription);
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
    if (_tap) { CFRelease(_tap); _tap = NULL; }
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
    if (!CMTIME_IS_VALID(itemTime)) return NO;
    if (![_videoOut hasNewPixelBufferForItemTime:itemTime]) return NO;

    CVPixelBufferRef src = [_videoOut copyPixelBufferForItemTime:itemTime itemTimeForDisplay:NULL];
    if (!src) return NO;

    CIImage *img = [CIImage imageWithCVPixelBuffer:src];
    BOOL ok = [VCPixelWriter drawImage:img intoPixelBuffer:dst
                                  fill:[self fillMode]
                           orientation:[VCConfig orientation]];
    CVPixelBufferRelease(src);
    return ok;
}

#pragma mark - 停止

- (void)stop {
    @synchronized (self) {
        [self teardownFileReader];
        [self teardownHLS];
        self.ready = NO;
    }
}

- (void)reload {
    [self stop];
    NSLog(@"[VCAM] 视频源已重置，下次取帧按新配置打开");
}

@end

#import "VCStreamSource.h"
#import "VCConfig.h"
#import "VCPixelWriter.h"
#import "VCDedup.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>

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
    AVPlayerItemVideoOutput *_videoOut;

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

    AVPlayer *p = [AVPlayer playerWithPlayerItem:item];
    p.muted = YES;
    p.automaticallyWaitsToMinimizeStalling = NO;
    _player = p;
    [_player play];

    _activeKey = [urlString copy];
    self.ready = YES;
    NSLog(@"[VCAM] hls source started: %@", urlString);
}

- (void)teardownHLS {
    if (_player) { [_player pause]; _player = nil; }
    _videoOut = nil;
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

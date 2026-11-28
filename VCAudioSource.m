#import "VCAudioSource.h"
#import "VCConfig.h"
#import "VCDedup.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudioTypes.h>
#import <math.h>

// ============================================================
// 音频源
//
// 链路：音频文件 → AVAssetReader(AudioMixOutput, LPCM)
//        → 环形缓冲 → 按目标 ASBD 切片 → 原地写进 CMSampleBuffer
//
// 为什么原地改写、而不是造一个新的 CMSampleBuffer：
//   真实回调拿到的 buffer 已经带好了正确的 format / 帧数 /
//   时间戳 / attachments。我们只覆盖 mData 里的 PCM 字节，
//   RTC 侧的同步、抖动缓冲、AAC 编码全部无感。
// ============================================================

static BOOL VCAudioFormatUsable(const AudioStreamBasicDescription *a) {
    if (!a) return NO;
    if (a->mFormatID != kAudioFormatLinearPCM) return NO;        // 只处理未压缩
    if (a->mFormatFlags & kAudioFormatFlagIsNonInterleaved) return NO; // 先只支持交错
    if (a->mChannelsPerFrame == 0 || a->mChannelsPerFrame > 2) return NO;
    if (a->mBitsPerChannel != 16 && a->mBitsPerChannel != 32) return NO;
    if (a->mBytesPerFrame == 0) return NO;
    if (a->mSampleRate < 8000 || a->mSampleRate > 192000) return NO;
    return YES;
}

static void VCApplyGain(void *p, size_t bytes, const AudioStreamBasicDescription *a, float gain) {
    if (!p || bytes == 0) return;
    BOOL isFloat = (a->mFormatFlags & kAudioFormatFlagIsFloat) != 0;

    if (isFloat && a->mBitsPerChannel == 32) {
        float *f = (float *)p;
        size_t n = bytes / sizeof(float);
        for (size_t i = 0; i < n; i++) {
            float v = f[i] * gain;
            if (v > 1.0f) v = 1.0f;
            if (v < -1.0f) v = -1.0f;
            f[i] = v;
        }
    } else if (!isFloat && a->mBitsPerChannel == 16) {
        int16_t *s = (int16_t *)p;
        size_t n = bytes / sizeof(int16_t);
        for (size_t i = 0; i < n; i++) {
            int32_t v = (int32_t)lrintf((float)s[i] * gain);
            if (v > 32767) v = 32767;
            if (v < -32768) v = -32768;
            s[i] = (int16_t)v;
        }
    }
}

@interface VCAudioSource ()
@property (nonatomic, readwrite) unsigned long long deliveredFrames;
@property (nonatomic, readwrite, nullable) NSString *activePath;
@end

@implementation VCAudioSource {
    AVURLAsset *_asset;
    AVAssetReader *_reader;
    AVAssetReaderAudioMixOutput *_out;

    AudioStreamBasicDescription _fmt;   // 当前 reader 的输出格式 = 目标格式
    BOOL _hasFmt;

    NSMutableData *_pcm;                // 解码后的 PCM（可能多于一次回调所需）
    NSUInteger _consumed;               // _pcm 里已经被取走的字节数

    CFAbsoluteTime _lastLog;
    unsigned long long _loops;
    BOOL _loggedNoSource;
    BOOL _loggedBadFormat;

    // ---- 直播模式 ----
    BOOL _live;
    AudioStreamBasicDescription _liveFmt;
    BOOL _liveNonInterleaved;
    NSMutableData *_liveBuf;            // 只放"还没被取走"的字节
    NSMutableData *_liveChunk;          // 交织用临时区
    NSMutableData *_xsrc;               // 重采样源缓冲
    double _liveFrac;                   // 重采样相位余量（源帧为单位）
    unsigned long long _liveFrames;
    BOOL _loggedLiveStarve;
    BOOL _loggedLiveMismatch;
}

+ (instancetype)shared {
    static VCAudioSource *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[self alloc] init]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _pcm = [NSMutableData dataWithCapacity:256 * 1024];
        _liveBuf = [NSMutableData dataWithCapacity:256 * 1024];
        _liveChunk = [NSMutableData dataWithCapacity:64 * 1024];
        _xsrc = [NSMutableData dataWithCapacity:64 * 1024];
        _lastLog = CFAbsoluteTimeGetCurrent();
    }
    return self;
}

#pragma mark - 对外

- (BOOL)fillSampleBuffer:(CMSampleBufferRef)sb {
    if (!sb) return NO;
    if (![VCConfig audioEnabled]) return NO;

    // 只处理音频：有 imageBuffer 的是视频帧
    if (CMSampleBufferGetImageBuffer(sb) != NULL) return NO;
    if (CMSampleBufferGetNumSamples(sb) <= 0) return NO;

    CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
    if (!fd) return NO;
    const AudioStreamBasicDescription *dst = CMAudioFormatDescriptionGetStreamBasicDescription(fd);
    if (!VCAudioFormatUsable(dst)) {
        if (!_loggedBadFormat) {
            _loggedBadFormat = YES;
            NSLog(@"[VCAM] 音频格式不支持（id=%u ch=%u bits=%u flags=0x%x），保留原声",
                  dst ? (unsigned)dst->mFormatID : 0u,
                  dst ? dst->mChannelsPerFrame : 0u,
                  dst ? dst->mBitsPerChannel : 0u,
                  dst ? dst->mFormatFlags : 0u);
        }
        return NO;
    }

    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
    if (!bb) return NO;
    size_t len = 0;
    char *ptr = NULL;
    OSStatus st = CMBlockBufferGetDataPointer(bb, 0, NULL, &len, &ptr);
    if (st != kCMBlockBufferNoErr || !ptr || len == 0) return NO;

    @synchronized (self) {
        size_t bpf = (size_t)dst->mBytesPerFrame;
        if (bpf == 0) return NO;
        NSInteger frames = (NSInteger)(len / bpf);
        if (frames <= 0) return NO;

        // ---- 直播模式：声音来自播放器，跟视频共用同一个时钟 ----
        if ([self liveAudioActive]) {
            NSInteger got = [self takeLiveInto:(uint8_t *)ptr
                                        frames:frames
                                        target:dst
                                  bytesPerFrame:bpf];
            if (got <= 0) {
                if (!_loggedLiveStarve) {
                    _loggedLiveStarve = YES;
                    NSLog(@"[VCAM] 直播音频暂时没有数据，先保留原声（视频会比声音快一点）");
                }
                return NO;
            }
            if (got < frames) {
                memset(ptr + (size_t)got * bpf, 0, (size_t)(frames - got) * bpf);
            }
            // 电脑端已经做过音量抖动，这里只叠加用户自己设的音量
            float gain = (float)[VCConfig audioVolume];
            if (fabsf(gain - 1.0f) > 0.005f) {
                VCApplyGain(ptr, (size_t)frames * bpf, dst, gain);
            }
            self.deliveredFrames += (unsigned long long)got;
            return YES;
        }

        NSString *path = [self currentSourcePath];
        if (!path) {
            if (!_loggedNoSource) {
                _loggedNoSource = YES;
                NSLog(@"[VCAM] 没有可用的音频源（Documents/vcam 下没音频，视频也没音轨），保留原声");
            }
            return NO;
        }

        if (![self ensureReaderForPath:path format:dst]) return NO;

        NSInteger got = [self takeFrames:frames into:(uint8_t *)ptr bytesPerFrame:bpf];
        if (got <= 0) return NO;   // 一帧都没解出来 → 宁可留原声，也别搞成静音

        if (got < frames) {
            memset(ptr + (size_t)got * bpf, 0, (size_t)(frames - got) * bpf);
        }

        // 音量 = 用户设的增益 × 实时扰动增益（0.96~1.04 慢漂移）
        float gain = [VCConfig audioVolume] * (float)[[VCDedup shared] audioGain];
        if (fabsf(gain - 1.0f) > 0.005f) {
            VCApplyGain(ptr, (size_t)frames * bpf, dst, gain);
        }

        self.deliveredFrames += (unsigned long long)frames;
        self.activePath = path;

        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - _lastLog > 5.0) {
            _lastLog = now;
            NSLog(@"[VCAM] audio %@ | %.1fkHz/%uch/%ubit%s | 已送 %llu 帧 | 循环 %llu 次",
                  path.lastPathComponent,
                  dst->mSampleRate / 1000.0,
                  dst->mChannelsPerFrame,
                  dst->mBitsPerChannel,
                  (dst->mFormatFlags & kAudioFormatFlagIsFloat) ? " float" : "",
                  self.deliveredFrames, _loops);
        }
        return YES;
    }
}

- (void)reset {
    @synchronized (self) {
        [self closeReader];
        [_pcm setLength:0];
        _consumed = 0;
        self.deliveredFrames = 0;
        _loops = 0;
        _loggedNoSource = NO;
        _loggedBadFormat = NO;
        self.activePath = nil;
    }
}

#pragma mark - 直播模式（HLS 音频回灌）

// 为什么要有这条：
// 电脑推流时，画面是 AVPlayer 硬解出来的，声音如果还让手机自己读本地文件，
// 就是两套时钟 —— 视频快一点、音频慢一点，越播越偏，讲解口型对不上。
// 所以音频必须从同一个 AVPlayer 里取：MTAudioProcessingTap 挂在音频轨上，
// 拿到的是跟画面同一时刻的 PCM，直接回灌到这里。
// 手机端因此只做"硬解 + 拷贝"，不做任何滤镜 —— CPU/发热都留在电脑那边。

- (BOOL)liveAudioActive { return _live; }

- (void)beginLiveAudioWithFormat:(const AudioStreamBasicDescription *)fmt {
    if (!fmt || fmt->mSampleRate <= 0 || fmt->mChannelsPerFrame == 0) return;

    @synchronized (self) {
        _live = YES;
        _liveFmt = *fmt;
        _liveNonInterleaved = (fmt->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
        [_liveBuf setLength:0];
        _liveFrac = 0;
        _liveFrames = 0;
        _loggedLiveStarve = NO;
        _loggedLiveMismatch = NO;

        NSLog(@"[VCAM] 直播音频已接管: %.1fkHz/%uch/%ubit%s%s",
              fmt->mSampleRate / 1000.0,
              fmt->mChannelsPerFrame,
              fmt->mBitsPerChannel,
              (fmt->mFormatFlags & kAudioFormatFlagIsFloat) ? " float" : "",
              _liveNonInterleaved ? " planar" : "");
    }
}

- (void)endLiveAudio {
    @synchronized (self) {
        if (!_live) return;
        _live = NO;
        [_liveBuf setLength:0];
        [_xsrc setLength:0];
        _liveFrac = 0;
        NSLog(@"[VCAM] 直播音频已释放（共回灌 %llu 帧）", _liveFrames);
    }
}

- (void)pushLiveAudio:(const AudioBufferList *)abl frames:(NSUInteger)frames {
    if (!abl || frames == 0) return;

    @synchronized (self) {
        if (!_live) return;

        UInt32 ch = _liveFmt.mChannelsPerFrame;
        if (ch == 0) return;

        [_liveChunk setLength:0];

        if (!_liveNonInterleaved) {
            if (abl->mNumberBuffers == 0) return;
            const AudioBuffer *b = &abl->mBuffers[0];
            size_t want = frames * (size_t)_liveFmt.mBytesPerFrame;
            if (!b->mData || b->mDataByteSize < want) return;
            [_liveChunk appendBytes:b->mData length:want];
        } else {
            // 非交错（tap 给的默认就是这个）：每个声道一个 buffer，先交织回来
            size_t bps = _liveFmt.mBitsPerChannel / 8;
            if (bps != 4 && bps != 2) return;
            [_liveChunk setLength:frames * ch * bps];
            uint8_t *out = (uint8_t *)_liveChunk.mutableBytes;
            BOOL isFloat = (_liveFmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0;
            UInt32 nb = MIN(abl->mNumberBuffers, ch);
            for (UInt32 c = 0; c < nb; c++) {
                const AudioBuffer *b = &abl->mBuffers[c];
                if (!b->mData) continue;
                if (isFloat && bps == 4) {
                    const float *s = (const float *)b->mData;
                    float *o = (float *)out;
                    for (NSUInteger i = 0; i < frames; i++) o[i * ch + c] = s[i];
                } else if (!isFloat && bps == 2) {
                    const int16_t *s = (const int16_t *)b->mData;
                    int16_t *o = (int16_t *)out;
                    for (NSUInteger i = 0; i < frames; i++) o[i * ch + c] = s[i];
                }
            }
        }

        if (_liveChunk.length == 0) return;
        [_liveBuf appendData:_liveChunk];
        _liveFrames += frames;

        // 上限 2 秒：消费端万一来不及，丢最老的，绝不无限涨
        NSUInteger cap = (NSUInteger)(_liveFmt.mSampleRate * 2.0) * (NSUInteger)_liveFmt.mBytesPerFrame;
        if (cap > 0 && _liveBuf.length > cap) {
            NSUInteger drop = _liveBuf.length - cap;
            drop -= drop % (NSUInteger)_liveFmt.mBytesPerFrame;
            [_liveBuf replaceBytesInRange:NSMakeRange(0, drop) withBytes:NULL length:0];
        }
    }
}

/// 格式与采集回调要求完全一致：纯拷贝，这是设计上的主路径
- (NSInteger)takeLiveDirect:(uint8_t *)dst frames:(NSInteger)frames bytesPerFrame:(size_t)bpf {
    size_t need = (size_t)frames * bpf;
    size_t avail = _liveBuf.length;
    size_t n = avail < need ? avail : need;
    if (n == 0) return 0;
    memcpy(dst, _liveBuf.bytes, n);
    [_liveBuf replaceBytesInRange:NSMakeRange(0, n) withBytes:NULL length:0];
    return (NSInteger)(n / bpf);
}

- (BOOL)liveFormatMatches:(const AudioStreamBasicDescription *)dst {
    return _liveFmt.mSampleRate == dst->mSampleRate &&
           _liveFmt.mChannelsPerFrame == dst->mChannelsPerFrame &&
           _liveFmt.mBitsPerChannel == dst->mBitsPerChannel &&
           ((_liveFmt.mFormatFlags & kAudioFormatFlagIsFloat) ==
            (dst->mFormatFlags & kAudioFormatFlagIsFloat));
}

/// 格式不一致时的兜底：声道折叠 + 线性重采样。
/// 正常不会走到 —— 电脑端编码参数是按采集格式定的，这里是保险。
- (NSInteger)takeLiveConverted:(uint8_t *)dst
                        frames:(NSInteger)frames
                        target:(const AudioStreamBasicDescription *)df
                  bytesPerFrame:(size_t)bpf {
    if (!(_liveFmt.mFormatFlags & kAudioFormatFlagIsFloat) || _liveFmt.mBitsPerChannel != 32) return 0;

    UInt32 sc = _liveFmt.mChannelsPerFrame;
    UInt32 dc = df->mChannelsPerFrame;
    if (sc == 0 || dc == 0) return 0;

    if (!_loggedLiveMismatch) {
        _loggedLiveMismatch = YES;
        NSLog(@"[VCAM] 直播音频格式与采集不一致：流 %.0f/%uch → 采集 %.0f/%uch，走重采样兜底",
              _liveFmt.mSampleRate, sc, df->mSampleRate, dc);
    }

    double ratio = _liveFmt.mSampleRate / df->mSampleRate;
    size_t srcFrameBytes = (size_t)_liveFmt.mBytesPerFrame;
    if (srcFrameBytes == 0) return 0;

    NSInteger avail = (NSInteger)(_liveBuf.length / srcFrameBytes);
    if (avail <= 0) return 0;

    NSInteger need = (NSInteger)ceil(frames * ratio) + 2;
    NSInteger take = MIN(need, avail);

    [_xsrc setLength:(NSUInteger)take * srcFrameBytes];
    memcpy(_xsrc.mutableBytes, _liveBuf.bytes, (size_t)take * srcFrameBytes);
    [_liveBuf replaceBytesInRange:NSMakeRange(0, (NSUInteger)take * srcFrameBytes)
                        withBytes:NULL length:0];

    const float *src = (const float *)_xsrc.bytes;
    BOOL dstFloat = (df->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    NSInteger made = 0;

    for (NSInteger i = 0; i < frames; i++) {
        double pos = _liveFrac + i * ratio;
        NSInteger i0 = (NSInteger)pos;
        if (i0 + 1 >= take) break;
        float fr = (float)(pos - i0);

        for (UInt32 c = 0; c < dc; c++) {
            float v;
            if (sc == dc) {
                v = src[i0 * sc + c] * (1 - fr) + src[(i0 + 1) * sc + c] * fr;
            } else if (sc == 1) {
                v = src[i0] * (1 - fr) + src[i0 + 1] * fr;
            } else {
                float a = 0, b = 0;
                for (UInt32 k = 0; k < sc; k++) { a += src[i0 * sc + k]; b += src[(i0 + 1) * sc + k]; }
                v = (a / sc) * (1 - fr) + (b / sc) * fr;
            }
            if (dstFloat && df->mBitsPerChannel == 32) {
                ((float *)dst)[i * dc + c] = v;
            } else if (!dstFloat && df->mBitsPerChannel == 16) {
                int32_t q = (int32_t)lrintf(v * 32767.0f);
                if (q > 32767) q = 32767;
                if (q < -32768) q = -32768;
                ((int16_t *)dst)[i * dc + c] = (int16_t)q;
            }
        }
        made++;
    }

    _liveFrac = _liveFrac + made * ratio - take;
    if (_liveFrac < 0) _liveFrac = 0;
    if (_liveFrac > 1.0) _liveFrac -= floor(_liveFrac);

    (void)bpf;
    return made;
}

- (NSInteger)takeLiveInto:(uint8_t *)dst
                   frames:(NSInteger)frames
                   target:(const AudioStreamBasicDescription *)df
             bytesPerFrame:(size_t)bpf {
    if ([self liveFormatMatches:df]) {
        return [self takeLiveDirect:dst frames:frames bytesPerFrame:bpf];
    }
    return [self takeLiveConverted:dst frames:frames target:df bytesPerFrame:bpf];
}

#pragma mark - 取源

- (NSString *)currentSourcePath {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *p = [VCConfig audioPath];
    if (p && [fm fileExistsAtPath:p]) return p;
    return [VCConfig localVideoPath];
}

#pragma mark - reader 生命周期

- (void)closeReader {
    if (_reader) {
        if (_reader.status == AVAssetReaderStatusReading) [_reader cancelReading];
        _reader = nil;
    }
    _out = nil;
    _asset = nil;
    _hasFmt = NO;
    [_pcm setLength:0];
    _consumed = 0;
}

- (BOOL)ensureReaderForPath:(NSString *)path format:(const AudioStreamBasicDescription *)dst {
    if (_reader && _hasFmt && [self.activePath isEqualToString:path] &&
        _fmt.mSampleRate == dst->mSampleRate &&
        _fmt.mChannelsPerFrame == dst->mChannelsPerFrame &&
        _fmt.mBitsPerChannel == dst->mBitsPerChannel &&
        ((_fmt.mFormatFlags & kAudioFormatFlagIsFloat) ==
         (dst->mFormatFlags & kAudioFormatFlagIsFloat))) {
        return YES;
    }

    // 换了源 / 格式变了 → 重建
    NSString *keep = [path copy];
    AudioStreamBasicDescription want = *dst;

    BOOL wasSame = [self.activePath isEqualToString:keep];
    [self closeReader];
    self.activePath = nil;

    if (![self openReaderForPath:keep format:&want]) {
        return NO;
    }
    if (!wasSame) _loops = 0;
    return YES;
}

- (BOOL)openReaderForPath:(NSString *)path format:(const AudioStreamBasicDescription *)dst {
    NSURL *url = [NSURL fileURLWithPath:path];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url
                                           options:@{AVURLAssetPreferPreciseDurationAndTimingKey : @YES}];
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeAudio];
    if (tracks.count == 0) {
        NSLog(@"[VCAM] %@ 里没有音轨", path.lastPathComponent);
        return NO;
    }

    NSError *err = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
    if (!reader) {
        NSLog(@"[VCAM] 音频 reader 创建失败: %@", err.localizedDescription);
        return NO;
    }

    BOOL isFloat  = (dst->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    BOOL isBE     = (dst->mFormatFlags & kAudioFormatFlagIsBigEndian) != 0;

    NSDictionary *settings = @{
        AVFormatIDKey : @(kAudioFormatLinearPCM),
        AVSampleRateKey : @(dst->mSampleRate),
        AVNumberOfChannelsKey : @(dst->mChannelsPerFrame),
        AVLinearPCMBitDepthKey : @(dst->mBitsPerChannel),
        AVLinearPCMIsFloatKey : @(isFloat),
        AVLinearPCMIsBigEndianKey : @(isBE),
        AVLinearPCMIsNonInterleaved : @NO,
    };

    AVAssetReaderAudioMixOutput *out =
        [[AVAssetReaderAudioMixOutput alloc] initWithAudioTracks:tracks audioSettings:settings];
    if (![reader canAddOutput:out]) {
        NSLog(@"[VCAM] 音频 output 加不进 reader");
        return NO;
    }
    [reader addOutput:out];

    if (![reader startReading]) {
        NSLog(@"[VCAM] 音频 reader 起不来: %@", reader.error.localizedDescription);
        return NO;
    }

    _asset = asset;
    _reader = reader;
    _out = out;
    _fmt = *dst;
    _hasFmt = YES;
    self.activePath = path;      // 必须记下来：ensureReader 靠它判断"还是同一个源"
    [_pcm setLength:0];
    _consumed = 0;

    NSLog(@"[VCAM] 音频源已挂上: %@ (%.1fs, %.1fkHz/%uch)",
          path.lastPathComponent,
          CMTimeGetSeconds(asset.duration),
          dst->mSampleRate / 1000.0,
          dst->mChannelsPerFrame);
    return YES;
}

#pragma mark - 取帧

- (BOOL)pumpOneBuffer {
    if (!_reader || !_out) return NO;

    CMSampleBufferRef sb = [_out copyNextSampleBuffer];
    if (!sb) {
        // 读到头（或失败）→ 重新打开实现循环
        if (_reader.status == AVAssetReaderStatusCompleted ||
            _reader.status == AVAssetReaderStatusFailed) {
            NSString *path = [self.activePath copy];
            AudioStreamBasicDescription f = _fmt;
            BOOL hadFmt = _hasFmt;

            if (path && hadFmt) {
                [self closeReader];
                if ([self openReaderForPath:path format:&f]) {
                    _loops++;
                    self.activePath = path;
                    // 不在这里递归取：交给 takeFrames 的 while 继续（最多 16 轮），
                    // 万一是 0 字节的坏文件也不会把栈打爆。
                    return YES;
                }
            }
            self.activePath = path;
        }
        return NO;
    }

    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
    if (bb) {
        size_t len = 0;
        char *p = NULL;
        if (CMBlockBufferGetDataPointer(bb, 0, NULL, &len, &p) == kCMBlockBufferNoErr && p && len) {
            [_pcm appendBytes:p length:len];
        }
    }
    CFRelease(sb);
    return YES;
}

- (NSInteger)takeFrames:(NSInteger)frames into:(uint8_t *)dst bytesPerFrame:(size_t)bpf {
    size_t need = (size_t)frames * bpf;
    int rounds = 0;

    while ((_pcm.length - _consumed) < need && rounds < 16) {
        if (![self pumpOneBuffer]) break;
        rounds++;
    }

    size_t avail = _pcm.length - _consumed;
    size_t n = avail < need ? avail : need;
    if (n == 0) return 0;

    memcpy(dst, (const uint8_t *)_pcm.bytes + _consumed, n);
    _consumed += n;

    // 压缩一次，避免 NSMutableData 无限增长
    if (_consumed >= _pcm.length) {
        [_pcm setLength:0];
        _consumed = 0;
    } else if (_consumed > 128 * 1024) {
        [_pcm replaceBytesInRange:NSMakeRange(0, _consumed) withBytes:NULL length:0];
        _consumed = 0;
    }

    return (NSInteger)(n / bpf);
}

@end

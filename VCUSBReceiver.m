#import "VCUSBReceiver.h"
#import "VCAudioSource.h"
#import "VCConfig.h"
#import <Foundation/Foundation.h>
#import <Network/Network.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreAudio/CoreAudioTypes.h>
#include <string.h>

// C 回调前置声明（VT 解码输出）
static void VCUSBDecodeCallback(void *refCon, OSStatus status,
                                VTDecodeInfoFlags flags, CVImageBufferRef image,
                                CMTime pts, CMTime duration);

// ============================================================
// HJUD v1 —— 与四海 PC 端 1.0.68 usb-direct-runtime.js 线级兼容
// 32 字节头，全部大端：
//   0 magic "HJUD" | 4 version=1 | 5 type | 6 flags(2)
//   8 generation(4) | 12 sequence(4) | 16 pts us(8)
//   24 payload len(4) | 28 reserved(4)=0
// type: 1 HELLO 2 HELLO_ACK 3 PING 4 PONG
//       16 VIDEO(Annex-B AU) 17 AUDIO(s16le PCM) 18 END 255 ERROR
// ============================================================

static const uint16_t kVCPort = 38471;
static NSString *const kVCLogTag = @"[USB]";

static const uint8_t kMagic[4] = {0x48, 0x4A, 0x55, 0x44};  // "HJUD"
static const int kHeaderBytes = 32;
static const uint32_t kMaxVideo = 8 * 1024 * 1024;
static const uint32_t kMaxAudio = 256 * 1024;
static const uint32_t kMaxControl = 64 * 1024;

enum {
    HJUD_HELLO = 1, HJUD_HELLO_ACK = 2, HJUD_PING = 3, HJUD_PONG = 4,
    HJUD_VIDEO = 16, HJUD_AUDIO = 17, HJUD_END = 18, HJUD_ERROR = 255,
};

static NSString *VCUSBErr(NSError *e) {
    return e.localizedDescription ?: @"?";
}

#pragma mark - Annex-B 工具

/// 把一个 access unit 里所有 NAL 收齐，分成 SPS / PPS / 其它。
/// 起始码可能是 3 字节 00 00 01 或 4 字节 00 00 00 01。
static BOOL VCUSBCollectNALs(const uint8_t *buf, size_t len,
                             NSMutableArray<NSData *> **outSPS,
                             NSMutableArray<NSData *> **outPPS,
                             NSMutableData **outSlice) {
    NSMutableArray *sps = [NSMutableArray array];
    NSMutableArray *pps = [NSMutableArray array];
    NSMutableData *slice = [NSMutableData data];

    size_t i = 0;
    NSData *cur = nil;
    size_t curStart = 0;
    while (i + 3 <= len) {
        BOOL three = (buf[i] == 0 && buf[i + 1] == 0 && buf[i + 2] == 1);
        BOOL four = (i + 4 <= len && buf[i] == 0 && buf[i + 1] == 0 &&
                     buf[i + 2] == 0 && buf[i + 3] == 1);
        if (three || four) {
            if (cur) {
                NSData *nal = [NSData dataWithBytes:buf + curStart length:i - curStart];
                if (nal.length > 0) {
                    uint8_t type = ((const uint8_t *)nal.bytes)[0] & 0x1f;
                    if (type == 7) [sps addObject:nal];
                    else if (type == 8) [pps addObject:nal];
                    else if (type == 9) { /* AUD，忽略 */ }
                    else [slice appendData:nal];  // SEI/切片都留下
                }
            }
            size_t scLen = four ? 4 : 3;
            curStart = i + scLen;
            cur = [NSData data];       // 标记"当前有一段"
            i += scLen;
        } else {
            i++;
        }
    }
    if (cur && curStart < len) {
        NSData *nal = [NSData dataWithBytes:buf + curStart length:len - curStart];
        if (nal.length > 0) {
            uint8_t type = ((const uint8_t *)nal.bytes)[0] & 0x1f;
            if (type == 7) [sps addObject:nal];
            else if (type == 8) [pps addObject:nal];
            else if (type != 9) [slice appendData:nal];
        }
    }
    if (slice.length == 0) return NO;
    *outSPS = sps; *outPPS = pps; *outSlice = slice;
    return YES;
}

#pragma mark - 接收端

@interface VCUSBReceiver () <NSStreamDelegate>
// C 解码回调会调用它，必须在编译器见到 C 函数前声明
- (void)decodedFrame:(CVPixelBufferRef)img;

// 监听
@property (nonatomic, strong) NWListener *listener;
@property (nonatomic, strong) dispatch_queue_t listenerQueue;
@property (nonatomic, assign) BOOL listening;

// 当前连接
@property (nonatomic, strong) NWConnection *conn;
@property (nonatomic, strong) dispatch_queue_t connQueue;
@property (nonatomic, assign) uint32_t generation;
@property (nonatomic, assign) uint32_t expectedSeq;

// HJUD 收包缓冲（跨 TCP 分包）
@property (nonatomic, strong) NSMutableData *rxBuf;

// H.264 解码
@property (nonatomic, assign) CMVideoFormatDescriptionRef fmtDesc;
@property (nonatomic, assign) VTDecompressionSessionRef decodeSession;
@property (nonatomic, assign) BOOL needKeyframe;

// 最新画面帧
@property (nonatomic, assign) CVPixelBufferRef latestPixel;
@property (nonatomic, assign) NSUInteger width;
@property (nonatomic, assign) NSUInteger height;

// 音频：把 s16le 交织 PCM 转成 AudioBufferList 喂给 VCAudioSource
@property (nonatomic, assign) AudioStreamBasicDescription audioFmt;
@property (nonatomic, assign) BOOL audioBegun;

// 统计
@property (nonatomic, assign) unsigned long long videoFrames;
@property (nonatomic, assign) unsigned long long audioFrames;
@property (nonatomic, assign) unsigned long long helloCount;
@property (nonatomic, copy, nullable) NSString *lastError;

// 日志节流
@property (nonatomic, assign) NSTimeInterval lastLogTime;
@end

@implementation VCUSBReceiver

+ (instancetype)shared {
    static VCUSBReceiver *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[self alloc] init]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _listenerQueue = dispatch_queue_create("vcam.usb.listener", DISPATCH_QUEUE_SERIAL);
        _connQueue = dispatch_queue_create("vcam.usb.conn", DISPATCH_QUEUE_SERIAL);
        _rxBuf = [NSMutableData dataWithCapacity:64 * 1024];
        memset(&_audioFmt, 0, sizeof(_audioFmt));
        _audioFmt.mSampleRate = 48000;
        _audioFmt.mFormatID = kAudioFormatLinearPCM;
        _audioFmt.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
        _audioFmt.mChannelsPerFrame = 2;
        _audioFmt.mBitsPerChannel = 16;
        _audioFmt.mFramesPerPacket = 1;
        _audioFmt.mBytesPerFrame = 4;
        _audioFmt.mBytesPerPacket = 4;
        _needKeyframe = YES;
    }
    return self;
}

- (void)dealloc {
    [self stop];
}

- (void)log:(NSString *)fmt, ... {
    if (CFAbsoluteTimeGetCurrent() - _lastLogTime < 0.5) return;
    _lastLogTime = CFAbsoluteTimeGetCurrent();
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"%@ %@", kVCLogTag, s);
}

#pragma mark - 生命周期

- (void)start {
    @synchronized (self) {
        if (_listener) return;

        NWParameters *params = [NWParameters tcp];
        params.allowLocalEndpointReuse = YES;  // set_reuse_local_address(1)

        NWEndpoint *port = [NWEndpoint port:[NSNumber numberWithUnsignedShort:kVCPort]];
        NWListener *lv = [[NWListener alloc] initWithPort:port parameters:params];
        if (!lv) {
            self.lastError = @"NWListener 创建失败";
            NSLog(@"%@ %@", kVCLogTag, self.lastError);
            return;
        }

        __weak typeof(self) weakSelf = self;
        lv.newConnectionHandler = ^(NWConnection *conn) {
            [weakSelf acceptConnection:conn];
        };
        lv.stateUpdateHandler = ^(NWListenerState st) {
            switch (st) {
                case NWListenerStateReady:
                    NSLog(@"%@ 监听就绪 127.0.0.1:%d", kVCLogTag, kVCPort);
                    break;
                case NWListenerStateFailed:
                    NSLog(@"%@ 监听失败", kVCLogTag);
                    weakSelf.lastError = @"监听失败";
                    break;
                default: break;
            }
        };

        self.listener = lv;
        self.listening = YES;
        [lv startQueue:self.listenerQueue];
        NSLog(@"%@ 自研 USB 接收端启动（HJUD v1, port %d）", kVCLogTag, kVCPort);
    }
}

- (void)stop {
    @synchronized (self) {
        [self closeConnection];
        if (_listener) {
            [_listener cancel];
            _listener = nil;
        }
        self.listening = NO;

        if (_decodeSession) {
            VTDecompressionSessionInvalidate(_decodeSession);
            CFRelease(_decodeSession);
            _decodeSession = NULL;
        }
        if (_fmtDesc) {
            CFRelease(_fmtDesc);
            _fmtDesc = NULL;
        }
        if (_latestPixel) {
            CVPixelBufferRelease(_latestPixel);
            _latestPixel = NULL;
        }
        if (_audioBegun) {
            [[VCAudioSource shared] endLiveAudio];
            _audioBegun = NO;
        }
    }
}

- (void)closeConnection {
    if (_conn) {
        [_conn cancel];
        _conn = nil;
    }
    [_rxBuf setLength:0];
    _expectedSeq = 0;
}

#pragma mark - 连接与收包

- (void)acceptConnection:(NWConnection *)conn {
    [self closeConnection];
    self.conn = conn;
    self.generation += 1;
    _expectedSeq = 0;
    _needKeyframe = YES;

    __weak typeof(self) weakSelf = self;
    conn.stateUpdateHandler = ^(NWConnectionState st) {
        switch (st) {
            case NWConnectionStateReady:
                NSLog(@"%@ 电脑端已接入 (generation=%u)", kVCLogTag, weakSelf.generation);
                break;
            case NWConnectionStateFailed:
            case NWConnectionStateCancelled:
                NSLog(@"%@ 连接断开，等重连", kVCLogTag);
                [weakSelf closeConnection];
                break;
            default: break;
        }
    };
    [conn startQueue:self.connQueue];
    [self receiveLoop];
}

- (void)receiveLoop {
    __weak typeof(self) weakSelf = self;
    [self.conn receiveMinimum:4096 maximum:1 * 1024 * 1024
                   completion:^(NSData *data, NWConnectionContentContext context, NSError *error) {
        if (error) {
            NSLog(@"%@ 收包错误: %@", kVCLogTag, VCUSBErr(error));
            [weakSelf closeConnection];
            return;
        }
        if (!data || data.length == 0) {
            [weakSelf closeConnection];
            return;
        }
        [weakSelf appendRxData:data];
        [weakSelf drainFrames];
        if (weakSelf.conn) [weakSelf receiveLoop];
    }];
}

- (void)appendRxData:(NSData *)data {
    [_rxBuf appendData:data];
    // 防止异常包把缓冲撑爆
    if (_rxBuf.length > 16 * 1024 * 1024) {
        NSLog(@"%@ 接收缓冲超限，清空重来", kVCLogTag);
        [_rxBuf setLength:0];
    }
}

/// 按 32 字节头切包，收齐一个完整帧就处理
- (void)drainFrames {
    while (_rxBuf.length >= kHeaderBytes) {
        const uint8_t *p = _rxBuf.bytes;
        if (memcmp(p, kMagic, 4) != 0) {
            // 不同步：丢弃到下一个 magic
            const uint8_t *f = memmem(p, _rxBuf.length, kMagic, 4);
            if (!f) { [_rxBuf setLength:0]; return; }
            NSUInteger off = (NSUInteger)(f - p);
            [_rxBuf replaceBytesInRange:NSMakeRange(0, off) withBytes:NULL length:0];
            continue;
        }
        uint8_t ver = p[4];
        uint8_t type = p[5];
        uint16_t flags = CFSwapInt16BigToHost(*(const uint16_t *)(p + 6));
        uint32_t gen = CFSwapInt32BigToHost(*(const uint32_t *)(p + 8));
        uint32_t seq = CFSwapInt32BigToHost(*(const uint32_t *)(p + 12));
        uint64_t pts = CFSwapInt64BigToHost(*(const uint64_t *)(p + 16));
        uint32_t len = CFSwapInt32BigToHost(*(const uint32_t *)(p + 24));
        uint32_t reserved = CFSwapInt32BigToHost(*(const uint32_t *)(p + 28));

        if (ver != 1 || reserved != 0 || len > kMaxVideo) {
            NSLog(@"%@ 坏帧头 ver=%d reserved=%u len=%u —— 丢弃重同步",
                  kVCLogTag, ver, reserved, len);
            [_rxBuf setLength:0];
            return;
        }
        NSUInteger total = (NSUInteger)kHeaderBytes + len;
        if (_rxBuf.length < total) return;  // 包还没到齐，下次再试

        NSData *payload = [NSData dataWithBytes:p + kHeaderBytes length:len];
        [_rxBuf replaceBytesInRange:NSMakeRange(0, total) withBytes:NULL length:0];

        // 代际变化 = 电脑端重连，丢掉旧序列
        if (gen != _generation) {
            _generation = gen;
            _expectedSeq = 0;
            _needKeyframe = YES;
        }
        _expectedSeq = seq + 1;

        [self handleType:type flags:flags pts:pts payload:payload];
    }
}

- (void)handleType:(uint8_t)type flags:(uint16_t)flags
               pts:(uint64_t)pts payload:(NSData *)payload {
    switch (type) {
        case HJUD_HELLO: {
            self.helloCount++;
            NSString *info = [[NSString alloc] initWithData:payload encoding:NSUTF8StringEncoding];
            [self log:@"收到 HELLO: %@", info ?: @"(非JSON)"];
            [self sendType:HJUD_HELLO_ACK flags:0 pts:0 payload:[self helloAckJSON]];
            break;
        }
        case HJUD_PING:
            [self sendType:HJUD_PONG flags:0 pts:0 payload:nil];
            break;
        case HJUD_VIDEO:
            [self handleVideo:payload keyframe:(flags & 1) != 0 pts:pts];
            break;
        case HJUD_AUDIO:
            [self handleAudio:payload pts:pts];
            break;
        case HJUD_END:
            NSLog(@"%@ 电脑端结束推流", kVCLogTag);
            [self closeConnection];
            break;
        case HJUD_ERROR: {
            NSString *s = [[NSString alloc] initWithData:payload encoding:NSUTF8StringEncoding];
            NSLog(@"%@ 电脑端 ERROR: %@", kVCLogTag, s ?: @"?");
            break;
        }
        default:
            break;
    }
}

- (NSData *)helloAckJSON {
    // 告诉电脑端我们的解码能力，让它自动选档
    NSDictionary *caps = @{
        @"video_caps_version": @1,
        @"max_video_long_edge": @1920,
        @"max_video_short_edge": @1080,
        @"max_video_pixels": @(2073600),
        @"max_video_fps": @30,
        @"max_video_payload_bytes": @(kMaxVideo),
    };
    return [NSJSONSerialization dataWithJSONObject:caps options:0 error:nil];
}

- (void)sendType:(uint8_t)type flags:(uint16_t)flags
             pts:(uint64_t)pts payload:(NSData * _Nullable)payload {
    if (!self.conn) return;
    NSMutableData *frame = [NSMutableData dataWithCapacity:kHeaderBytes + payload.length];
    uint8_t hdr[kHeaderBytes];
    memset(hdr, 0, sizeof(hdr));
    memcpy(hdr, kMagic, 4);
    hdr[4] = 1;
    hdr[5] = type;
    uint16_t f = CFSwapInt16HostToBig(flags);
    memcpy(hdr + 6, &f, 2);
    uint32_t g = CFSwapInt32HostToBig(self.generation);
    memcpy(hdr + 8, &g, 4);
    uint32_t s = CFSwapInt32HostToBig(_expectedSeq);
    memcpy(hdr + 12, &s, 4);
    uint64_t pt = CFSwapInt64HostToBig(pts);
    memcpy(hdr + 16, &pt, 8);
    uint32_t l = CFSwapInt32HostToBig((uint32_t)payload.length);
    memcpy(hdr + 24, &l, 4);
    // 28..31 保留 = 0
    [frame appendBytes:hdr length:kHeaderBytes];
    if (payload) [frame appendData:payload];

    __weak typeof(self) weakSelf = self;
    [self.conn send:frame completion:^(NSError * _Nullable error) {
        if (error) NSLog(@"%@ 发送失败: %@", kVCLogTag, VCUSBErr(error));
        (void)weakSelf;
    }];
}

#pragma mark - 视频解码

- (void)handleVideo:(NSData *)payload keyframe:(BOOL)keyframe pts:(uint64_t)pts {
    if (_needKeyframe && !keyframe) {
        // 还没收到关键帧，解码器起不来；丢掉这一帧
        return;
    }

    NSMutableArray *sps, *pps;
    NSMutableData *slice;
    if (!VCUSBCollectNALs(payload.bytes, payload.length, &sps, &pps, &slice)) return;

    // SPS/PPS 到了就（重）建 format description 和解码会话
    if (sps.count > 0 && pps.count > 0) {
        const uint8_t *paramSetPointers[2] = { sps[0].bytes, pps[0].bytes };
        size_t paramSetSizes[2] = { sps[0].length, pps[0].length };
        CMVideoFormatDescriptionRef desc = NULL;
        OSStatus st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            kCFAllocatorDefault, 2, paramSetPointers, paramSetSizes, 4, &desc);
        if (st == noErr) {
            CMVideoDimensions dim = CMVideoFormatDescriptionGetDimensions(desc);
            self.width = dim.width;
            self.height = dim.height;
            if (!_fmtDesc ||
                !CMFormatDescriptionEqual(_fmtDesc, desc)) {
                [self resetDecoderWithFormat:desc];
            }
            CFRelease(desc);
        }
    }
    if (!_decodeSession) {
        self.lastError = @"H.264 解码器未就绪（等 SPS/PPS）";
        return;
    }

    // AVCC 长度前缀（大端 4 字节）替换 Annex-B 起始码
    size_t sliceLen = slice.length;
    NSMutableData *avcc = [NSMutableData dataWithCapacity:sliceLen + 4];
    uint32_t beLen = CFSwapInt32HostToBig((uint32_t)sliceLen);
    [avcc appendBytes:&beLen length:4];
    [avcc appendData:slice];

    CMBlockBufferRef block = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault, (void *)avcc.bytes, avcc.length, kCFAllocatorNull,
        NULL, 0, avcc.length, 0, &block);
    if (st != noErr) return;

    CMSampleBufferRef sb = NULL;
    CMSampleTimingInfo ti = {
        .duration = CMTimeMake(1, 30),
        .presentationTimeStamp = CMTimeMake((int64_t)pts, 1000000),
        .decodeTimeStamp = CMTimeMake((int64_t)pts, 1000000),
    };
    size_t sampleSizes[1] = { avcc.length };
    st = CMSampleBufferCreateReady(kCFAllocatorDefault, block, _fmtDesc,
                                   1, 1, &ti, 1, sampleSizes, &sb);
    CFRelease(block);
    if (st != noErr || !sb) return;

    VTDecompressionOutputCallbackRecord cb = {
        .decompressionCallback = VCUSBDecodeCallback,
        .decompressionCallbackRefCon = (__bridge void *)self,
    };

    VTDecodeFrameFlags decodeFlags = kVTDecodeFrame_EnableAsynchronousDecompression;
    st = VTDecompressionSessionDecodeFrame(_decodeSession, sb, decodeFlags, NULL, NULL);
    CFRelease(sb);
    if (st != noErr) {
        NSLog(@"%@ 送解码器失败 status=%d —— 重建会话", kVCLogTag, (int)st);
        if (_fmtDesc) [self resetDecoderWithFormat:_fmtDesc];
    }
}

/// C 回调桥：把 image 交回 self
static void VCUSBDecodeCallback(void *refCon, OSStatus status,
                                VTDecodeInfoFlags flags, CVImageBufferRef image,
                                CMTime pts, CMTime duration) {
    VCUSBReceiver *self = (__bridge VCUSBReceiver *)refCon;
    if (status == noErr && image) {
        [self decodedFrame:(CVPixelBufferRef)image];
    } else if (status != noErr) {
        NSLog(@"%@ 解码失败 status=%d", kVCLogTag, (int)status);
    }
}

- (void)decodedFrame:(CVPixelBufferRef)img {
    if (!img) return;
    @synchronized (self) {
        if (_latestPixel) CVPixelBufferRelease(_latestPixel);
        _latestPixel = CVPixelBufferRetain(img);
        _needKeyframe = NO;
        self.videoFrames++;
    }
}

- (void)resetDecoderWithFormat:(CMVideoFormatDescriptionRef)desc {
    if (_decodeSession) {
        VTDecompressionSessionInvalidate(_decodeSession);
        CFRelease(_decodeSession);
        _decodeSession = NULL;
    }
    if (_fmtDesc) CFRelease(_fmtDesc);
    _fmtDesc = CFRetain(desc);

    NSDictionary *attrs = @{
        (__bridge id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (__bridge id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    VTDecompressionOutputCallbackRecord cb = {
        .decompressionCallback = VCUSBDecodeCallback,
        .decompressionCallbackRefCon = (__bridge void *)self,
    };
    OSStatus st = VTDecompressionSessionCreate(kCFAllocatorDefault, _fmtDesc,
                                               NULL, (__bridge CFDictionaryRef)attrs,
                                               &cb, &_decodeSession);
    if (st != noErr) {
        NSLog(@"%@ 解码器创建失败 status=%d", kVCLogTag, (int)st);
        self.lastError = [NSString stringWithFormat:@"解码器创建失败 %d", (int)st];
        _decodeSession = NULL;
    } else {
        NSLog(@"%@ 解码器就绪 %lux%lu", kVCLogTag,
              (unsigned long)self.width, (unsigned long)self.height);
    }
}

- (CVPixelBufferRef)currentPixelBuffer {
    @synchronized (self) {
        return _latestPixel ? CVPixelBufferRetain(_latestPixel) : NULL;
    }
}

#pragma mark - 音频回灌

- (void)handleAudio:(NSData *)payload pts:(uint64_t)pts {
    if (payload.length < 4) return;
    if (!_audioBegun) {
        [[VCAudioSource shared] beginLiveAudioWithFormat:&_audioFmt];
        _audioBegun = YES;
        NSLog(@"%@ 音频回灌启动 48k/2ch s16le", kVCLogTag);
    }

    NSUInteger frames = payload.length / 4;  // 2ch * 2B
    if (frames == 0) return;

    // HJUD 的 AUDIO 就是交织 s16le（L,R,L,R...），而 VCAudioSource 的
    // beginLiveAudioWithFormat 用的是交错格式（flags 里没有 NonInterleaved），
    // pushLiveAudio 会直接读 mBuffers[0].mData 的连续字节。所以这里直接用
    // payload 的字节，不要拆成平面 —— 拆了反而会把左右声道搞乱。
    AudioBufferList *abl = (AudioBufferList *)calloc(1, sizeof(AudioBufferList));
    abl->mNumberBuffers = 1;
    abl->mBuffers[0].mNumberChannels = 2;
    abl->mBuffers[0].mDataByteSize = (UInt32)payload.length;
    abl->mBuffers[0].mData = (void *)payload.bytes;

    [[VCAudioSource shared] pushLiveAudio:abl frames:frames];
    self.audioFrames += frames;

    free(abl);
}

#pragma mark - 自检

- (BOOL)selftest {
    [self start];
    return self.listening;
}

@end

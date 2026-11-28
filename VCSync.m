#import "VCSync.h"
#import "VCConfig.h"
#import "VCStreamSource.h"
#import "VCAudioSource.h"

static NSString * const kVCDeviceKey = @"vcam.device.id";

static NSString *VCEnc(NSString *s);
static NSString *VCBaseName(NSString *p);

@implementation VCSync {
    NSString *_base;          // http://192.168.1.8:8000
    NSString *_device;        // 本机指纹（首次生成，写 NSUserDefaults）
    NSURLSession *_session;
    dispatch_queue_t _q;
    dispatch_source_t _timer;
    BOOL _busy;               // 上一轮还没回来就跳过，别堆请求
    BOOL _downloading;
}

+ (instancetype)shared {
    static VCSync *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[self alloc] init]; });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _q = dispatch_queue_create("vcam.sync", DISPATCH_QUEUE_SERIAL);

        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        _device = [ud stringForKey:kVCDeviceKey];
        if (!_device.length) {
            _device = [[NSUUID UUID] UUIDString];
            [ud setObject:_device forKey:kVCDeviceKey];
        }

        NSURLSessionConfiguration *c = [NSURLSessionConfiguration defaultSessionConfiguration];
        c.timeoutIntervalForRequest = 6;
        c.timeoutIntervalForResource = 600;
        c.HTTPMaximumConnectionsPerHost = 2;
        c.waitsForConnectivity = NO;
        _session = [NSURLSession sessionWithConfiguration:c];
    }
    return self;
}

#pragma mark - 生命周期

- (void)start {
    [self stop];

    NSString *u = [VCConfig consoleURL];
    if (!u.length) {
        NSLog(@"[VCAM] 未配置控制台地址，同步不启动");
        return;
    }
    u = [u stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([u hasSuffix:@"/"]) u = [u substringToIndex:u.length - 1];
    if (![u hasPrefix:@"http://"] && ![u hasPrefix:@"https://"]) u = [@"http://" stringByAppendingString:u];
    _base = [u copy];

    NSLog(@"[VCAM] 控制台 %@  device=%@", _base, _device);

    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _q);
    dispatch_source_set_timer(_timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                              (uint64_t)(3.0 * NSEC_PER_SEC),
                              (uint64_t)(0.3 * NSEC_PER_SEC));
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_timer, ^{ [weakSelf tick]; });
    dispatch_resume(_timer);
}

- (void)restart {
    [self stop];
    [self start];
}

- (void)stop {
    if (_timer) {
        dispatch_source_cancel(_timer);
        _timer = nil;
    }
    _busy = NO;
    _downloading = NO;
    _base = nil;
}

#pragma mark - 一轮

- (void)tick {
    if (!_base.length || _busy) return;
    _busy = YES;

    NSString *have = [[self localNames] componentsJoinedByString:@","];
    NSString *url = [NSString stringWithFormat:@"%@/api/sync?device=%@&have=%@",
                     _base, VCEnc(_device), VCEnc(have)];

    NSURLSessionDataTask *t = [_session dataTaskWithURL:[NSURL URLWithString:url]
                                      completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (!data.length) {
            if (err) NSLog(@"[VCAM] 同步失败：%@", err.localizedDescription);
            self->_busy = NO;
            return;
        }
        NSDictionary *j = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        dispatch_async(self->_q, ^{
            if ([j isKindOfClass:[NSDictionary class]]) [self handle:j];
            self->_busy = NO;
        });
    }];
    [t resume];
}

- (void)handle:(NSDictionary *)j {
    [self applyCfg:j[@"cfg"]];

    NSString *play = j[@"play"];
    if (![play isKindOfClass:[NSString class]]) play = @"";

    NSArray *need = j[@"need"];
    if (![need isKindOfClass:[NSArray class]]) need = @[];

    // 素材一次只下一个，下完等下一轮再问。慢一点没关系，别把 WiFi 打满。
    if (need.count && !_downloading) {
        NSString *n = need.firstObject;
        if ([n isKindOfClass:[NSString class]] && n.length && ![self hasFile:n]) {
            _downloading = YES;
            NSLog(@"[VCAM] 下载 %@ …", n);
            [self download:n then:^(BOOL ok) {
                self->_downloading = NO;
                NSLog(@"[VCAM] 下载 %@ %@", n, ok ? @"完成" : @"失败");
                if (ok && play.length && [n isEqualToString:play]) [self switchTo:play];
            }];
            return;
        }
    }

    if (play.length && ![play isEqualToString:VCBaseName([self currentName])] && [self hasFile:play]) {
        [self switchTo:play];
    }
}

#pragma mark - 参数

- (void)applyCfg:(NSDictionary *)cfg {
    if (![cfg isKindOfClass:[NSDictionary class]] || !cfg.count) return;

    NSDictionary *cur = [VCConfig currentConfig];
    BOOL audioTouched = NO;

    for (NSString *k in @[@"orientation", @"fit", @"dedup", @"dedup_level",
                          @"audio_enabled", @"audio_volume"]) {
        id v = cfg[k];
        if (!v || v == [NSNull null]) continue;

        id old = cur[k];
        if (old && [old isEqual:v]) continue;

        [VCConfig setConfigValue:v forKey:k];
        if ([k hasPrefix:@"audio_"]) audioTouched = YES;
        NSLog(@"[VCAM] 控制台下参数 %@ = %@", k, v);
    }

    if (audioTouched) [[VCAudioSource shared] reset];
}

#pragma mark - 切换

- (NSString *)currentName {
    id f = [VCConfig currentConfig][@"file"];
    return [f isKindOfClass:[NSString class]] ? f : nil;
}

- (void)switchTo:(NSString *)name {
    if (![self hasFile:name]) return;
    [VCConfig setConfigValue:name forKey:@"file"];
    [VCConfig setConfigValue:@"file" forKey:@"mode"];
    [[VCStreamSource sharedSource] reload];
    NSLog(@"[VCAM] 切到 %@", name);
}

#pragma mark - 文件

- (NSString *)dir {
    NSString *d = [VCConfig mediaDirectory];
    [[NSFileManager defaultManager] createDirectoryAtPath:d
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    return d;
}

- (NSArray<NSString *> *)localNames {
    NSArray *all = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:[self dir] error:NULL];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *n in all) {
        if ([n hasSuffix:@".part"]) continue;
        [out addObject:n];
    }
    return out;
}

- (BOOL)hasFile:(NSString *)name {
    if (!name.length) return NO;
    return [[NSFileManager defaultManager] fileExistsAtPath:
            [[self dir] stringByAppendingPathComponent:name]];
}

- (void)download:(NSString *)name then:(void (^)(BOOL))done {
    NSString *url = [NSString stringWithFormat:@"%@/files/%@", _base, VCEnc(name)];
    NSURLSessionDownloadTask *t =
        [_session downloadTaskWithURL:[NSURL URLWithString:url]
                    completionHandler:^(NSURL *loc, NSURLResponse *resp, NSError *err) {
            if (!loc || err) {
                NSLog(@"[VCAM] 下载失败 %@：%@", name, err.localizedDescription ?: @"-");
                done(NO);
                return;
            }
            NSString *dst = [[self dir] stringByAppendingPathComponent:name];
            NSFileManager *fm = [NSFileManager defaultManager];
            [fm removeItemAtPath:dst error:NULL];
            NSError *e2 = nil;
            BOOL ok = [fm moveItemAtPath:loc.path toPath:dst error:&e2];
            if (!ok) NSLog(@"[VCAM] 落盘失败 %@：%@", name, e2.localizedDescription);
            done(ok);
        }];
    [t resume];
}

#pragma mark - 小工具

static NSString *VCEnc(NSString *s) {
    NSCharacterSet *allow = [NSCharacterSet characterSetWithCharactersInString:
                             @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~,"];
    return [s stringByAddingPercentEncodingWithAllowedCharacters:allow] ?: @"";
}

static NSString *VCBaseName(NSString *p) {
    return p.length ? [p lastPathComponent] : nil;
}

@end

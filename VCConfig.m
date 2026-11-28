#import "VCConfig.h"

NSString * const VCConfigDefaultURL = @"http://192.168.1.8:8080/live.m3u8";

// ------------------------------------------------------------
// 缓存放在文件作用域，是为了让设置面板改完配置后能一键失效。
// 埋在方法里的 static 清不掉，改完要等 1 秒节流过期。
// ------------------------------------------------------------
static NSDictionary *gCachedConfig = nil;
static NSString *gCachedPath = nil;
static NSDate *gCachedMTime = nil;
static CFAbsoluteTime gLastScan = 0;

static NSString *gCachedOrient = nil;
static NSDate *gOrientMTime = nil;
static CFAbsoluteTime gOrientScan = 0;

static NSArray<NSString *> *VCMovieExtensions(void) {
    static NSArray *a = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ a = @[@"mp4", @"mov", @"m4v", @"MP4", @"MOV"]; });
    return a;
}

static NSArray<NSString *> *VCAudioExtensions(void) {
    static NSArray *a = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ a = @[@"m4a", @"mp3", @"wav", @"aac", @"caf", @"M4A", @"MP3", @"WAV"]; });
    return a;
}

@implementation VCConfig

+ (NSArray<NSString *> *)candidatePaths {
    NSMutableArray *a = [NSMutableArray array];
    NSString *home = NSHomeDirectory();
    [a addObject:[home stringByAppendingPathComponent:@"Documents/vcam_config.plist"]];
    [a addObject:[home stringByAppendingPathComponent:@"Library/vcam_config.plist"]];
    NSString *bundlePath = [[NSBundle mainBundle] pathForResource:@"vcam_config" ofType:@"plist"];
    if (bundlePath) [a addObject:bundlePath];
    [a addObject:@"/tmp/vcam_config.plist"];
    return a;
}

+ (NSString *)documentsConfigPath {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/vcam_config.plist"];
}

+ (void)invalidateCache {
    @synchronized (self) {
        gLastScan = 0;
        gOrientScan = 0;
    }
}

+ (NSDictionary *)currentConfig {
    // 热重载：采集队列每秒会调几十次，这里做 1 秒节流 + 文件 mtime 比对，
    // 用户在设置面板或「文件」App 里改了配置，最多 1 秒后生效，不用重启直播。
    @synchronized (self) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (gCachedConfig && (now - gLastScan) < 1.0) return gCachedConfig;
        gLastScan = now;

        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *p in [self candidatePaths]) {
            if (![fm fileExistsAtPath:p]) continue;

            NSDictionary *attrs = [fm attributesOfItemAtPath:p error:NULL];
            NSDate *m = attrs[NSFileModificationDate];

            // 同一个文件、mtime 没变 → 直接复用，连解析都省了
            if (gCachedConfig && [p isEqualToString:gCachedPath] && [m isEqualToDate:gCachedMTime]) {
                return gCachedConfig;
            }

            NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
            if ([d isKindOfClass:[NSDictionary class]]) {
                gCachedConfig = d; gCachedPath = p; gCachedMTime = m;
                NSLog(@"[VCAM] config loaded from %@ (%lu keys)",
                      p, (unsigned long)d.count);
                return gCachedConfig;
            }
        }

        if (!gCachedConfig) {
            gCachedConfig = @{};
            gCachedPath = nil; gCachedMTime = nil;
            NSLog(@"[VCAM] no config file found, using built-in defaults");
        }
        return gCachedConfig;
    }
}

+ (NSArray<NSString *> *)mediaDirectories {
    // 优先级：沙盒 Documents（可用「文件」App 随时换片，不用重签）
    //        → App Bundle 内 vcam/（重签时塞进去，写死在包里）
    NSMutableArray *a = [NSMutableArray array];
    [a addObject:[NSHomeDirectory() stringByAppendingPathComponent:@"Documents/vcam"]];
    [a addObject:[[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"vcam"]];
    return a;
}

+ (NSString *)mediaDirectory {
    return [[self mediaDirectories] firstObject];
}

+ (NSArray<NSString *> *)filesWithExtensions:(NSArray<NSString *> *)exts {
    NSMutableArray *out = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *dir in [self mediaDirectories]) {
        NSArray *names = [fm contentsOfDirectoryAtPath:dir error:NULL];
        if (!names.count) continue;
        names = [names sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *n in names) {
            if ([exts containsObject:[n pathExtension]]) {
                [out addObject:[dir stringByAppendingPathComponent:n]];
            }
        }
    }
    return out;
}

+ (nullable NSString *)localVideoPath {
    NSFileManager *fm = [NSFileManager defaultManager];
    id v = [self currentConfig][@"file"];

    // 1) 配置里点名了文件
    if ([v isKindOfClass:[NSString class]] && [v length] > 0) {
        if ([v isAbsolutePath]) {
            if ([fm fileExistsAtPath:v]) return v;
        } else {
            for (NSString *dir in [self mediaDirectories]) {
                NSString *p = [dir stringByAppendingPathComponent:v];
                if ([fm fileExistsAtPath:p]) return p;
            }
        }
        NSLog(@"[VCAM] config 指定的 file 找不到: %@", v);
    }

    // 2) 没点名 → 按目录优先级找第一个视频（文件名排序，结果稳定）
    for (NSString *dir in [self mediaDirectories]) {
        NSArray *names = [fm contentsOfDirectoryAtPath:dir error:NULL];
        if (!names.count) continue;
        names = [names sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *n in names) {
            if ([VCMovieExtensions() containsObject:[n pathExtension]]) {
                return [dir stringByAppendingPathComponent:n];
            }
        }
    }
    return nil;
}

+ (BOOL)enabled {
    id v = [self currentConfig][@"enabled"];
    if (v == nil) return YES;
    return [v boolValue];
}

+ (BOOL)uiEnabled {
    id v = [self currentConfig][@"ui"];
    if (v == nil) return YES;
    return [v boolValue];
}

+ (NSString *)mode {
    id v = [self currentConfig][@"mode"];
    if ([v isKindOfClass:[NSString class]] && [v length] > 0) {
        return [v lowercaseString];
    }
    // 自动：有本地片用 file，否则 hls
    return [self localVideoPath] ? @"file" : @"hls";
}

+ (NSString *)fit {
    id v = [self currentConfig][@"fit"];
    if (![v isKindOfClass:[NSString class]]) return @"fill";
    return [v lowercaseString];
}

+ (NSString *)fallback {
    id v = [self currentConfig][@"fallback"];
    if (![v isKindOfClass:[NSString class]]) return @"pattern";
    return [v lowercaseString];
}

#pragma mark - 音频

+ (BOOL)audioEnabled {
    id v = [self currentConfig][@"audio_enabled"];
    if (v == nil) return YES;
    return [v boolValue];
}

+ (float)audioVolume {
    id v = [self currentConfig][@"audio_volume"];
    if (![v respondsToSelector:@selector(floatValue)]) return 1.0f;
    float f = [v floatValue];
    if (f < 0) f = 0;
    if (f > 2.0f) f = 2.0f;
    return f;
}

+ (nullable NSString *)audioPath {
    id v = [self currentConfig][@"audio"];
    if (![v isKindOfClass:[NSString class]] || [v length] == 0) return nil;

    NSFileManager *fm = [NSFileManager defaultManager];
    if ([v isAbsolutePath]) {
        return [fm fileExistsAtPath:v] ? v : nil;
    }
    for (NSString *dir in [self mediaDirectories]) {
        NSString *p = [dir stringByAppendingPathComponent:v];
        if ([fm fileExistsAtPath:p]) return p;
    }
    NSLog(@"[VCAM] config 指定的 audio 找不到: %@", v);
    return nil;
}

#pragma mark - 实时扰动

+ (BOOL)dedupEnabled {
    id v = [self currentConfig][@"dedup"];
    if (v == nil) return YES;
    return [v boolValue];
}

+ (NSInteger)dedupLevel {
    id v = [self currentConfig][@"dedup_level"];
    if (![v respondsToSelector:@selector(integerValue)]) return 2;
    NSInteger lv = [v integerValue];
    if (lv < 1) lv = 1;
    if (lv > 3) lv = 3;
    return lv;
}

#pragma mark - 方向

/// 把各种写法归一成 4 个标准值
+ (NSString *)normalizeOrientation:(NSString *)raw {
    if (![raw isKindOfClass:[NSString class]] || raw.length == 0) return @"normal";
    NSString *s = [[[raw lowercaseString]
                    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
                   stringByReplacingOccurrencesOfString:@"\r" withString:@""];
    if ([s isEqualToString:@"hflip"] || [s isEqualToString:@"mirror"] ||
        [s isEqualToString:@"flipx"] || [s isEqualToString:@"1"])  return @"mirror";
    if ([s isEqualToString:@"vflip"] || [s isEqualToString:@"flip"] ||
        [s isEqualToString:@"flipy"] || [s isEqualToString:@"2"])  return @"flip";
    if ([s isEqualToString:@"rotate180"] || [s isEqualToString:@"180"] ||
        [s isEqualToString:@"r180"] || [s isEqualToString:@"3"])   return @"rotate180";
    return @"normal";
}

+ (NSString *)orientation {
    // 手机上 plist 不好编辑，所以优先读纯文本 / 标记文件：
    //   「文件」App → 我的 iPhone → 抖音 → vcam → orientation.txt
    //   或者放一个空的 orient_mirror 之类
    // 1 秒节流 + mtime 比对，改完不用重启直播。
    @synchronized (self) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (gCachedOrient && (now - gOrientScan) < 1.0) return gCachedOrient;
        gOrientScan = now;

        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *dir = [self mediaDirectory];
        NSArray *cands = @[
            [dir stringByAppendingPathComponent:@"orientation.txt"],
            [dir stringByAppendingPathComponent:@"orient.txt"],
            [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/orientation.txt"],
        ];
        for (NSString *p in cands) {
            NSDictionary *attrs = [fm attributesOfItemAtPath:p error:NULL];
            if (!attrs) continue;
            NSDate *m = attrs[NSFileModificationDate];
            if (gCachedOrient && [m isEqualToDate:gOrientMTime]) return gCachedOrient;

            NSString *s = [NSString stringWithContentsOfFile:p
                                                    encoding:NSUTF8StringEncoding
                                                       error:NULL];
            if (!s) s = [NSString stringWithContentsOfFile:p
                                                  encoding:NSISOLatin1StringEncoding
                                                     error:NULL];
            NSString *o = [self normalizeOrientation:s];
            if (![o isEqualToString:gCachedOrient]) {
                NSLog(@"[VCAM] orientation=%@  (来自 %@)", o, p.lastPathComponent);
            }
            gCachedOrient = o;
            gOrientMTime = m;
            return o;
        }

        // 没有 txt → 看「标记文件」：vcam/ 下存在哪个空文件就用哪种方向
        for (NSString *o in @[@"rotate180", @"mirror", @"flip", @"normal"]) {
            NSString *p = [dir stringByAppendingPathComponent:
                           [@"orient_" stringByAppendingString:o]];
            if ([fm fileExistsAtPath:p]) {
                if (![gCachedOrient isEqualToString:o]) {
                    NSLog(@"[VCAM] orientation=%@  (来自标记文件 %@)", o, p.lastPathComponent);
                }
                gCachedOrient = o;
                gOrientMTime = nil;
                return o;
            }
        }

        // 都没有 → 退回 plist 里的键
        if (gCachedOrient && gOrientMTime) return gCachedOrient;   // txt 被删了，保留上次读到的值
        gCachedOrient = [self normalizeOrientation:[self currentConfig][@"orientation"]];
        gOrientMTime = nil;
        return gCachedOrient;
    }
}

+ (NSString *)streamURL {
    id v = [self currentConfig][@"stream_url"];
    if (![v isKindOfClass:[NSString class]] || [v length] == 0) return VCConfigDefaultURL;
    return v;
}

+ (nullable NSString *)consoleURL {
    id v = [self currentConfig][@"console"];
    if (![v isKindOfClass:[NSString class]] || [v length] == 0) return nil;
    return v;
}

#pragma mark - 写配置（设置面板）

+ (BOOL)setConfigValue:(nullable id)value forKey:(NSString *)key {
    if (key.length == 0) return NO;

    NSMutableDictionary *cfg = [NSMutableDictionary dictionary];
    NSDictionary *cur = [NSDictionary dictionaryWithContentsOfFile:[self documentsConfigPath]];
    if ([cur isKindOfClass:[NSDictionary class]]) [cfg addEntriesFromDictionary:cur];

    if (value == nil) {
        [cfg removeObjectForKey:key];
    } else {
        cfg[key] = value;
    }

    NSString *path = [self documentsConfigPath];
    BOOL ok = [cfg writeToFile:path atomically:YES];
    if (!ok) {
        NSLog(@"[VCAM] 配置写入失败: %@", path);
        return NO;
    }

    // 方向要顺手覆盖 orientation.txt，否则 txt 会一直压着 plist
    if ([key isEqualToString:@"orientation"]) {
        NSString *dir = [self mediaDirectory];
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:dir]) {
            [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
        }
        NSString *txt = [dir stringByAppendingPathComponent:@"orientation.txt"];
        [[NSString stringWithFormat:@"%@\n", value] writeToFile:txt
                                                     atomically:YES
                                                       encoding:NSUTF8StringEncoding
                                                          error:NULL];
        for (NSString *o in @[@"rotate180", @"mirror", @"flip", @"normal"]) {
            NSString *m = [dir stringByAppendingPathComponent:
                           [@"orient_" stringByAppendingString:o]];
            (void)[fm removeItemAtPath:m error:NULL];
        }
    }

    [self invalidateCache];
    NSLog(@"[VCAM] 配置已更新: %@ = %@", key, value ?: @"(nil)");
    return YES;
}

#pragma mark - 日志

+ (void)logEffectiveConfig {
    NSLog(@"[VCAM] ===== effective config =====");
    NSLog(@"[VCAM] enabled   = %@", [self enabled] ? @"YES" : @"NO");
    NSLog(@"[VCAM] mode      = %@", [self mode]);
    NSLog(@"[VCAM] fit       = %@", [self fit]);
    NSLog(@"[VCAM] fallback  = %@", [self fallback]);
    NSLog(@"[VCAM] orient    = %@", [self orientation]);
    NSLog(@"[VCAM] mediaDir  = %@", [self mediaDirectory]);
    NSLog(@"[VCAM] localFile = %@", [self localVideoPath] ?: @"(none)");
    NSLog(@"[VCAM] streamURL = %@", [self streamURL]);
    NSLog(@"[VCAM] audio     = %@ (vol %.2f, %@)",
          [self audioPath] ?: @"(用视频音轨)",
          [self audioVolume],
          [self audioEnabled] ? @"ON" : @"OFF");
    NSLog(@"[VCAM] ==============================");
}

@end

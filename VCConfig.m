#import "VCConfig.h"

NSString * const VCConfigDefaultURL = @"http://192.168.1.8:8080/live.m3u8";

static NSArray<NSString *> *VCMovieExtensions(void) {
    static NSArray *a = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ a = @[@"mp4", @"mov", @"m4v", @"MP4", @"MOV"]; });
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

+ (NSDictionary *)currentConfig {
    // 热重载：采集队列每秒会调几十次，这里做 1 秒节流 + 文件 mtime 比对，
    // 用户用「文件」App 改了 vcam_config.plist，最多 1 秒后生效，不用重启直播。
    static NSDictionary *cached = nil;
    static NSString *cachedPath = nil;
    static NSDate *cachedMTime = nil;
    static CFAbsoluteTime lastScan = 0;

    @synchronized (self) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (cached && (now - lastScan) < 1.0) return cached;
        lastScan = now;

        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *p in [self candidatePaths]) {
            if (![fm fileExistsAtPath:p]) continue;

            NSDictionary *attrs = [fm attributesOfItemAtPath:p error:NULL];
            NSDate *m = attrs[NSFileModificationDate];

            // 同一个文件、mtime 没变 → 直接复用，连解析都省了
            if (cached && [p isEqualToString:cachedPath] && [m isEqualToDate:cachedMTime]) {
                return cached;
            }

            NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
            if ([d isKindOfClass:[NSDictionary class]]) {
                cached = d; cachedPath = p; cachedMTime = m;
                NSLog(@"[VCAM] config loaded from %@ (%lu keys)",
                      p, (unsigned long)d.count);
                return cached;
            }
        }

        if (!cached) {
            cached = @{};
            cachedPath = nil; cachedMTime = nil;
            NSLog(@"[VCAM] no config file found, using built-in defaults");
        }
        return cached;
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
    // 手机上 plist 不好编辑，所以优先读一个纯文本：
    //   「文件」App → 我的 iPhone → 抖音 → vcam → orientation.txt，内容就一行单词。
    // 1 秒节流 + mtime 比对，改完不用重启直播。
    static NSString *cached = nil;
    static NSDate *cachedMTime = nil;
    static CFAbsoluteTime lastScan = 0;

    @synchronized (self) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (cached && (now - lastScan) < 1.0) return cached;
        lastScan = now;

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
            if (cached && [m isEqualToDate:cachedMTime]) return cached;

            NSString *s = [NSString stringWithContentsOfFile:p
                                                    encoding:NSUTF8StringEncoding
                                                       error:NULL];
            if (!s) s = [NSString stringWithContentsOfFile:p
                                                  encoding:NSISOLatin1StringEncoding
                                                     error:NULL];
            cached = [self normalizeOrientation:s];
            cachedMTime = m;
            NSLog(@"[VCAM] orientation=%@  (来自 %@)", cached, p.lastPathComponent);
            return cached;
        }

        // 没有 txt → 看「标记文件」：vcam/ 下存在哪个空文件就用哪种方向
        // 手机「文件」App 里能直接新建空文件，比编辑文本更省事
        for (NSString *o in @[@"rotate180", @"mirror", @"flip", @"normal"]) {
            NSString *p = [dir stringByAppendingPathComponent:
                           [@"orient_" stringByAppendingString:o]];
            if ([fm fileExistsAtPath:p]) {
                if (![cached isEqualToString:o]) {
                    NSLog(@"[VCAM] orientation=%@  (来自标记文件 %@)", o, p.lastPathComponent);
                }
                cached = o;
                cachedMTime = nil;
                return cached;
            }
        }

        // 都没有 → 退回 plist 里的键
        if (cached && cachedMTime) return cached;   // txt 被删了，保留上次读到的值
        cached = [self normalizeOrientation:[self currentConfig][@"orientation"]];
        cachedMTime = nil;
        return cached;
    }
}

+ (NSString *)streamURL {
    id v = [self currentConfig][@"stream_url"];
    if (![v isKindOfClass:[NSString class]] || [v length] == 0) return VCConfigDefaultURL;
    return v;
}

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
    NSLog(@"[VCAM] ==============================");
}

@end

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

+ (NSString *)orientation {
    id v = [self currentConfig][@"orientation"];
    if (![v isKindOfClass:[NSString class]] || [v length] == 0) return @"normal";
    NSString *s = [[v lowercaseString] stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceCharacterSet]];
    // 容错：几种常见写法都认
    if ([s isEqualToString:@"hflip"] || [s isEqualToString:@"mirror"] ||
        [s isEqualToString:@"flipx"])            return @"mirror";
    if ([s isEqualToString:@"vflip"] || [s isEqualToString:@"flip"] ||
        [s isEqualToString:@"flipy"])            return @"flip";
    if ([s isEqualToString:@"rotate180"] || [s isEqualToString:@"180"] ||
        [s isEqualToString:@"r180"])             return @"rotate180";
    if ([s isEqualToString:@"normal"] || [s isEqualToString:@"none"] ||
        [s isEqualToString:@"0"])                return @"normal";
    return @"normal";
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

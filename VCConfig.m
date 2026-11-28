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
    static NSDictionary *cached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (NSString *p in [self candidatePaths]) {
            if ([[NSFileManager defaultManager] fileExistsAtPath:p]) {
                NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
                if ([d isKindOfClass:[NSDictionary class]]) {
                    cached = d;
                    NSLog(@"[VCAM] config loaded from %@", p);
                    return;
                }
            }
        }
        cached = @{};
        NSLog(@"[VCAM] no config file found, using built-in defaults");
    });
    return cached;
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
    NSLog(@"[VCAM] mediaDir  = %@", [self mediaDirectory]);
    NSLog(@"[VCAM] localFile = %@", [self localVideoPath] ?: @"(none)");
    NSLog(@"[VCAM] streamURL = %@", [self streamURL]);
    NSLog(@"[VCAM] ==============================");
}

@end

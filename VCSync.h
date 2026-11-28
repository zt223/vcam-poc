#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 电脑控制台客户端。
///
/// 每 3 秒向电脑问一次："现在该播哪个、有没有新素材、参数改成什么了"，
/// 有就自己下载、自己切。电脑只当仓库和遥控器，画面处理仍在手机采样层。
///
/// 配置项 console 为空时完全不启动（默认空 = 行为和没有这个功能一样）。
@interface VCSync : NSObject

+ (instancetype)shared;

/// 读配置里的 console 地址并启动轮询；地址为空则什么都不做
- (void)start;
/// 改过地址后重新启动
- (void)restart;
- (void)stop;

@end

NS_ASSUME_NONNULL_END

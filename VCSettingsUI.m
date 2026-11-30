#import "VCSettingsUI.h"
#import "VCConfig.h"
#import "VCAudioSource.h"
#import "VCSync.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>

/// 面板在自己的窗口里，关闭要连窗口一起收，所以走类方法
@interface VCSettingsUI (PanelHost)
+ (void)closePanel;
@end

// ============================================================
// 手机端设置面板
//
// 为什么单独开一个 UIWindow，而不是往抖音的 keyWindow 上贴：
//   抖音自己会频繁换 keyWindow、弹自己的浮层、切横屏。挂在它上面
//   早晚被盖住或者跟着一起被回收。我们开一个 windowLevel 更高的
//   独立窗口，只放自己的东西，互不干扰。
// ============================================================

static UIWindow *gVCBallWindow = nil;    // 只有 64x64，压根不覆盖全屏
static UIWindow *gVCPanelWindow = nil;   // 全屏，但只在面板打开期间显示
static UIView   *gVCBall = nil;
static UIWindow *gVCPrevKeyWindow = nil; // 打开面板前的抖音 keyWindow，关掉要还回去
static BOOL gVCInstalled = NO;

static NSString * const kVCPosKey = @"vcam.ball.center";   // 绝对坐标（点），不是比例
static NSString * const kVCBallHiddenKey = @"vcam.ball.hidden";
static const void *kVCRevealKey = &kVCRevealKey;   // 标记"这个窗口已经挂过唤回手势"

static UIColor *VCCardBG(void)  { return [UIColor colorWithWhite:0.13 alpha:1.0]; }
static UIColor *VCPanelBG(void) { return [UIColor colorWithWhite:0.07 alpha:1.0]; }
static UIColor *VCText(void)    { return [UIColor colorWithWhite:0.96 alpha:1.0]; }
static UIColor *VCSubText(void) { return [UIColor colorWithWhite:0.62 alpha:1.0]; }
static UIColor *VCAccent(void)  { return [UIColor colorWithRed:0.98 green:0.27 blue:0.35 alpha:1.0]; }

#pragma mark - 悬浮球

@interface VCFloatBall : UIView
@property (nonatomic, copy) void (^onTap)(void);
@end

@implementation VCFloatBall {
    CGPoint _startOrigin;
    BOOL _dragged;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.62];
        self.layer.cornerRadius = frame.size.width / 2.0;
        self.layer.borderWidth = 1.0;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
        self.layer.shadowColor = [UIColor blackColor].CGColor;
        self.layer.shadowOpacity = 0.35;
        self.layer.shadowRadius = 6;
        self.layer.shadowOffset = CGSizeMake(0, 2);
        self.userInteractionEnabled = YES;

        UILabel *l = [[UILabel alloc] initWithFrame:self.bounds];
        l.text = @"VC";
        l.textColor = [UIColor whiteColor];
        l.font = [UIFont boldSystemFontOfSize:15];
        l.textAlignment = NSTextAlignmentCenter;
        l.userInteractionEnabled = NO;
        l.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:l];

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTap:)];
        [self addGestureRecognizer:tap];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        [self addGestureRecognizer:pan];
    }
    return self;
}

- (void)handleTap:(UITapGestureRecognizer *)g {
    if (_dragged) { _dragged = NO; return; }
    if (self.onTap) self.onTap();
}

- (void)handlePan:(UIPanGestureRecognizer *)g {
    // 拖的是"窗口"本身，不是视图。窗口只占球的这一小块，
    // 所以无论拖到哪儿都不会挡住抖音的其他按钮。
    UIWindow *w = self.window;
    if (!w) return;
    CGPoint t = [g translationInView:nil];

    if (g.state == UIGestureRecognizerStateBegan) {
        _startOrigin = w.frame.origin;
        _dragged = NO;
        self.alpha = 0.85;
    } else if (g.state == UIGestureRecognizerStateChanged) {
        if (fabs(t.x) > 4 || fabs(t.y) > 4) _dragged = YES;

        CGRect sb = [UIScreen mainScreen].bounds;
        if (@available(iOS 13.0, *)) {
            if (w.windowScene) sb = w.windowScene.coordinateSpace.bounds;
        }
        CGSize ws = w.frame.size;
        CGFloat x = _startOrigin.x + t.x;
        CGFloat y = _startOrigin.y + t.y;
        // 顶端留 44pt，避免球拖到状态栏上点不到
        x = MAX(0, MIN(sb.size.width  - ws.width,  x));
        y = MAX(44, MIN(sb.size.height - ws.height, y));
        w.frame = CGRectMake(x, y, ws.width, ws.height);
    } else if (g.state == UIGestureRecognizerStateEnded ||
               g.state == UIGestureRecognizerStateCancelled) {
        self.alpha = 0.72;
        [[NSUserDefaults standardUserDefaults] setObject:@[@(w.center.x), @(w.center.y)]
                                                  forKey:kVCPosKey];
    }
}

@end

#pragma mark - 设置面板

typedef NS_ENUM(NSInteger, VCSection) {
    VCSectionMaster = 0,
    VCSectionDedup,
    VCSectionStream,
    VCSectionVideo,
    VCSectionAudio,
    VCSectionLook,
    VCSectionAbout,
    VCSectionCount
};

@interface VCSettingsPanel : UIViewController <UITableViewDataSource, UITableViewDelegate, UIDocumentPickerDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIView *card;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) NSArray<NSString *> *videos;
@property (nonatomic, strong) NSArray<NSString *> *audios;
@property (nonatomic, weak) UISlider *volumeSlider;
@property (nonatomic, assign) float pendingVolume;
@end

@implementation VCSettingsPanel

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];

    if (@available(iOS 13.0, *)) {
        self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    }

    // 点遮罩关闭。必须挂 delegate 过滤，否则这个 tap 会连 cell 的点击一起吞掉
    // （默认 cancelsTouchesInView=YES，表现为「点任何一格，面板直接关掉」）
    UITapGestureRecognizer *bgTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(close)];
    bgTap.delegate = self;
    bgTap.cancelsTouchesInView = NO;
    [self.view addGestureRecognizer:bgTap];

    _card = [[UIView alloc] initWithFrame:CGRectZero];
    _card.backgroundColor = VCPanelBG();
    _card.layer.cornerRadius = 18;
    _card.layer.masksToBounds = YES;
    [self.view addSubview:_card];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.text = @"VCam 设置";
    _titleLabel.textColor = VCText();
    _titleLabel.font = [UIFont boldSystemFontOfSize:17];
    [_card addSubview:_titleLabel];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.frame = CGRectZero;
    [close setTitle:@"完成" forState:UIControlStateNormal];
    [close setTitleColor:VCAccent() forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    [close addTarget:self action:@selector(close) forControlEvents:UIControlEventTouchUpInside];
    close.tag = 7001;
    [_card addSubview:close];

    _table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    _table.backgroundColor = [UIColor clearColor];
    _table.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    _table.dataSource = self;
    _table.delegate = self;
    _table.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    if (@available(iOS 15.0, *)) {
        _table.sectionHeaderTopPadding = 8;
    }
    [_card addSubview:_table];

    [self reloadAll];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;
    CGFloat w = MIN(560.0, b.size.width - 20.0);
    CGFloat h = MIN(b.size.height - 60.0, 720.0);
    CGFloat x = (b.size.width - w) / 2.0;
    CGFloat y = b.size.height - h - 20.0;
    if (y < 20.0) y = 20.0;
    _card.frame = CGRectMake(x, y, w, h);

    _titleLabel.frame = CGRectMake(18, 14, w - 120, 24);
    UIView *close = [_card viewWithTag:7001];
    close.frame = CGRectMake(w - 74, 8, 62, 36);
    _table.frame = CGRectMake(0, 46, w, h - 46);
}

- (void)close {
    [VCSettingsUI closePanel];
}

/// 只有点在遮罩本身上才关闭面板；点卡片、点表格里的任何一格都要正常响应
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)t {
    return t.view == self.view;
}

- (void)reloadAll {
    _videos = [VCConfig filesWithExtensions:@[@"mp4", @"mov", @"m4v", @"MP4", @"MOV"]];
    _audios = [VCConfig filesWithExtensions:@[@"m4a", @"mp3", @"wav", @"aac", @"caf", @"M4A", @"MP3", @"WAV"]];
    [_table reloadData];
}

#pragma mark - 数据

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return VCSectionCount; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    switch (s) {
        case VCSectionMaster: return 3;
        case VCSectionDedup:  return 4;                              // 开关 + 3 档
        case VCSectionStream: return 5;                              // 本地/USB直连/电脑/彩条/地址
        case VCSectionVideo:  return (NSInteger)_videos.count + 1;   // +1 导入
        case VCSectionAudio:  return (NSInteger)_audios.count + 1;   // +1 用视频音轨
        case VCSectionLook:   return 8;
        case VCSectionAbout:  return 4;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    switch (s) {
        case VCSectionMaster: return @"开关";
        case VCSectionDedup:  return @"实时扰动（防重复判定）";
        case VCSectionStream: return @"画面来源";
        case VCSectionVideo:  return @"画面素材（放在 我的 iPhone/抖音/vcam/）";
        case VCSectionAudio:  return @"讲解音频";
        case VCSectionLook:   return @"画面校正";
        case VCSectionAbout:  return @"其他";
        default: return @"";
    }
}

- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.section == VCSectionMaster && ip.row == 2) return 64;
    return 58;
}

- (UITableViewCell *)baseCell:(UITableView *)tv {
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"c"];
    if (!c) c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"c"];
    c.backgroundColor = VCCardBG();
    c.textLabel.textColor = VCText();
    c.textLabel.font = [UIFont systemFontOfSize:15];
    c.detailTextLabel.textColor = VCSubText();
    c.detailTextLabel.font = [UIFont systemFontOfSize:12];
    c.accessoryType = UITableViewCellAccessoryNone;
    c.accessoryView = nil;
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    return c;
}

- (UITableViewCell *)switchCell:(UITableView *)tv title:(NSString *)t detail:(NSString *)d
                          on:(BOOL)on action:(SEL)action {
    UITableViewCell *c = [self baseCell:tv];
    c.textLabel.text = t;
    c.detailTextLabel.text = d;
    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = on;
    sw.onTintColor = VCAccent();
    [sw addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    c.accessoryView = sw;
    return c;
}

- (UITableViewCell *)checkCell:(UITableView *)tv title:(NSString *)t detail:(NSString *)d checked:(BOOL)checked {
    UITableViewCell *c = [self baseCell:tv];
    c.textLabel.text = t;
    c.detailTextLabel.text = d;
    if (checked) {
        c.accessoryType = UITableViewCellAccessoryCheckmark;
        c.tintColor = VCAccent();
        c.textLabel.textColor = VCAccent();
    }
    c.selectionStyle = UITableViewCellSelectionStyleDefault;
    return c;
}

- (NSString *)fileSizeString:(NSString *)path {
    NSDictionary *a = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
    unsigned long long n = [a fileSize];
    if (n > 1024ULL * 1024 * 1024) return [NSString stringWithFormat:@"%.2f GB", n / 1073741824.0];
    if (n > 1024ULL * 1024) return [NSString stringWithFormat:@"%.1f MB", n / 1048576.0];
    return [NSString stringWithFormat:@"%llu KB", n / 1024ULL];
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    if (ip.section == VCSectionMaster) {
        if (ip.row == 0) {
            return [self switchCell:tv title:@"虚拟摄像头" detail:@"关掉就恢复真实摄像头"
                                 on:[VCConfig enabled] action:@selector(toggleEnabled:)];
        }
        if (ip.row == 1) {
            return [self switchCell:tv title:@"替换音频" detail:@"关掉就用手机麦克风原声"
                                 on:[VCConfig audioEnabled] action:@selector(toggleAudio:)];
        }
        UITableViewCell *c = [self baseCell:tv];
        c.textLabel.text = @"音量";
        c.detailTextLabel.text = [NSString stringWithFormat:@"%.0f%%（100%% = 原始音量）",
                                  [VCConfig audioVolume] * 100.0f];
        UISlider *sl = [[UISlider alloc] initWithFrame:CGRectMake(0, 0, 140, 30)];
        sl.minimumValue = 0.0f;
        sl.maximumValue = 2.0f;
        sl.value = [VCConfig audioVolume];
        _pendingVolume = sl.value;
        sl.minimumTrackTintColor = VCAccent();
        [sl addTarget:self action:@selector(volumeChanged:) forControlEvents:UIControlEventValueChanged];
        c.accessoryView = sl;
        self.volumeSlider = sl;
        return c;
    }

    if (ip.section == VCSectionDedup) {
        if (ip.row == 0) {
            return [self switchCell:tv title:@"实时扰动（防重复判定）"
                             detail:@"每几秒微调画面和声音，观众看不出来"
                                 on:[VCConfig dedupEnabled] action:@selector(toggleDedup:)];
        }
        NSArray *names = @[@"轻（几乎无损）", @"中（对标四海预设2）", @"强（画质略降）"];
        NSArray *tips = @[@"缩放 1%~1.5%，颗粒很细，正常看片感受不到",
                          @"缩放 1%~3%，颗粒和色彩都有细微漂移",
                          @"缩放 1%~5.5%，颗粒更明显，适合反复播同一段"];
        NSInteger lv = [VCConfig dedupLevel];
        return [self checkCell:tv title:names[ip.row - 1]
                        detail:tips[ip.row - 1]
                       checked:(lv == ip.row)];
    }

    if (ip.section == VCSectionStream) {
        NSString *m = [VCConfig mode];
        if (ip.row == 0) {
            return [self checkCell:tv title:@"本地视频（不用电脑）"
                            detail:@"vcam 目录里的视频循环播放，最稳，不受网络影响"
                           checked:[m isEqualToString:@"file"]];
        }
        if (ip.row == 1) {
            return [self checkCell:tv title:@"USB 数据线直连"
                            detail:@"不耗流量、不用 WiFi，电脑用数据线推画面和声音"
                           checked:[m isEqualToString:@"usb"]];
        }
        if (ip.row == 2) {
            return [self checkCell:tv title:@"电脑推流（WiFi）"
                            detail:@"手机和电脑连同一个 WiFi，从电脑拉 HLS"
                           checked:[m isEqualToString:@"hls"]];
        }
        if (ip.row == 3) {
            return [self checkCell:tv title:@"测试彩条"
                            detail:@"验证插件有没有生效，正常应看到彩条和方块"
                           checked:[m isEqualToString:@"pattern"]];
        }
        UITableViewCell *c = [self baseCell:tv];
        c.textLabel.text = @"电脑地址";
        c.detailTextLabel.text = [VCConfig streamURL];
        c.detailTextLabel.numberOfLines = 2;
        c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        c.selectionStyle = UITableViewCellSelectionStyleDefault;
        return c;
    }

    if (ip.section == VCSectionVideo) {
        if (ip.row < (NSInteger)_videos.count) {
            NSString *p = _videos[ip.row];
            NSString *name = p.lastPathComponent;
            NSString *cur = [VCConfig currentConfig][@"file"];
            BOOL checked = NO;
            if ([cur isKindOfClass:[NSString class]] && cur.length) {
                checked = [cur.lastPathComponent isEqualToString:name];
            } else {
                checked = [[VCConfig localVideoPath] isEqualToString:p];
            }
            return [self checkCell:tv title:name detail:[self fileSizeString:p] checked:checked];
        }
        UITableViewCell *c = [self baseCell:tv];
        c.textLabel.text = @"＋ 导入视频 / 音频";
        c.textLabel.textColor = VCAccent();
        c.detailTextLabel.text = @"从「文件」App 或相册选文件，拷进 vcam 目录";
        c.selectionStyle = UITableViewCellSelectionStyleDefault;
        return c;
    }

    if (ip.section == VCSectionAudio) {
        if (ip.row == 0) {
            BOOL checked = ([VCConfig audioPath] == nil);
            return [self checkCell:tv title:@"使用视频自带音轨" detail:@"素材本身有讲话声就选这个" checked:checked];
        }
        NSInteger idx = ip.row - 1;
        if (idx < (NSInteger)_audios.count) {
            NSString *p = _audios[idx];
            BOOL checked = [[VCConfig audioPath] isEqualToString:p];
            return [self checkCell:tv title:p.lastPathComponent
                            detail:[self fileSizeString:p] checked:checked];
        }
        UITableViewCell *c = [self baseCell:tv];
        c.textLabel.text = @"没有音频文件";
        c.detailTextLabel.text = @"点上面「导入视频 / 音频」加一个";
        return c;
    }

    if (ip.section == VCSectionLook) {
        NSArray *orient = @[@"normal", @"mirror", @"flip", @"rotate180"];
        NSArray *orientName = @[@"正常", @"左右翻转", @"上下翻转", @"上下左右都翻"];
        NSArray *orientTip = @[@"画面本来就是正的",
                               @"左右反了（文字是镜像的）",
                               @"上下反了",
                               @"完全倒过来"];
        if (ip.row < 4) {
            BOOL checked = [[VCConfig orientation] isEqualToString:orient[ip.row]];
            return [self checkCell:tv title:orientName[ip.row]
                            detail:orientTip[ip.row] checked:checked];
        }
        if (ip.row < 6) {
            BOOL fill = [[VCConfig fit] isEqualToString:@"fill"];
            BOOL checked = (ip.row == 4) ? fill : !fill;
            return [self checkCell:tv title:(ip.row == 4 ? @"铺满（裁剪）" : @"完整（留黑边）")
                            detail:(ip.row == 4 ? @"素材比例和屏幕不一致时裁掉边缘" : @"整幅画面都在，边上留黑")
                           checked:checked];
        }
        BOOL cam = [[VCConfig fallback] isEqualToString:@"camera"];
        BOOL checked = (ip.row == 6) ? !cam : cam;
        return [self checkCell:tv title:(ip.row == 6 ? @"取不到帧画彩条" : @"取不到帧用真实画面")
                        detail:(ip.row == 6 ? @"一眼能看出插件有没有生效" : @"素材读不出来时静默回退")
                       checked:checked];
    }

    // About
    UITableViewCell *c = [self baseCell:tv];
    if (ip.row == 0) {
        c.textLabel.text = @"隐藏悬浮球";
        c.detailTextLabel.text = @"隐藏后三指长按屏幕 1.2 秒恢复";
        c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        c.selectionStyle = UITableViewCellSelectionStyleDefault;
        return c;
    }
    if (ip.row == 1) {
        c.textLabel.text = @"控制台地址";
        c.detailTextLabel.text = [VCConfig consoleURL] ?: @"未配置（不连电脑也能正常播）";
        c.detailTextLabel.numberOfLines = 2;
        c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        c.selectionStyle = UITableViewCellSelectionStyleDefault;
        return c;
    }
    if (ip.row == 2) {
        c.textLabel.text = @"素材目录";
        c.detailTextLabel.text = @"我的 iPhone / 抖音 / vcam";
        return c;
    }
    c.textLabel.text = @"当前配置";
    c.textLabel.font = [UIFont systemFontOfSize:12];
    c.detailTextLabel.text = [NSString stringWithFormat:@"%@ | %@ | 音频 %@",
                              [VCConfig mode], [VCConfig fit],
                              [VCConfig audioEnabled] ? @"开" : @"关"];
    c.detailTextLabel.numberOfLines = 2;
    return c;
}

#pragma mark - 交互

- (void)toggleEnabled:(UISwitch *)sw {
    [VCConfig setConfigValue:@(sw.on) forKey:@"enabled"];
}

- (void)toggleAudio:(UISwitch *)sw {
    [VCConfig setConfigValue:@(sw.on) forKey:@"audio_enabled"];
    if (!sw.on) [[VCAudioSource shared] reset];
}

- (void)toggleDedup:(UISwitch *)sw {
    [VCConfig setConfigValue:@(sw.on) forKey:@"dedup"];
}

- (void)volumeChanged:(UISlider *)sl {
    _pendingVolume = sl.value;

    // 直接改这一行的副标题。千万别在这里 reloadData —— 会把正在拖的
    // slider 整个重建，手指还没松就断掉了。
    UIView *host = sl.superview;
    if ([host isKindOfClass:[UITableViewCell class]]) {
        ((UITableViewCell *)host).detailTextLabel.text =
            [NSString stringWithFormat:@"%.0f%%（100%% = 原始音量）", sl.value * 100.0f];
    }

    // 连续拖动时不要每次都写盘，停手 0.25 秒再写
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(commitVolume) object:nil];
    [self performSelector:@selector(commitVolume) withObject:nil afterDelay:0.25];
}

- (void)commitVolume {
    [VCConfig setConfigValue:@(_pendingVolume) forKey:@"audio_volume"];
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];

    if (ip.section == VCSectionDedup) {
        if (ip.row == 0) return;   // 开关自己处理
        [VCConfig setConfigValue:@(ip.row) forKey:@"dedup_level"];
        [self reloadAll];
        return;
    }

    if (ip.section == VCSectionStream) {
        if (ip.row == 0) {
            [VCConfig setConfigValue:@"file" forKey:@"mode"];
        } else if (ip.row == 1) {
            [VCConfig setConfigValue:@"usb" forKey:@"mode"];
        } else if (ip.row == 2) {
            [VCConfig setConfigValue:@"hls" forKey:@"mode"];
        } else if (ip.row == 3) {
            [VCConfig setConfigValue:@"pattern" forKey:@"mode"];
        } else {
            [self promptForStreamURL];
            return;
        }
        [self reloadAll];
        return;
    }

    if (ip.section == VCSectionVideo) {
        if (ip.row < (NSInteger)_videos.count) {
            NSString *name = _videos[ip.row].lastPathComponent;
            [VCConfig setConfigValue:name forKey:@"file"];
            [self reloadAll];
        } else {
            [self presentImporter];
        }
        return;
    }

    if (ip.section == VCSectionAudio) {
        if (ip.row == 0) {
            [VCConfig setConfigValue:nil forKey:@"audio"];
            [[VCAudioSource shared] reset];
            [self reloadAll];
            return;
        }
        NSInteger idx = ip.row - 1;
        if (idx < (NSInteger)_audios.count) {
            [VCConfig setConfigValue:_audios[idx].lastPathComponent forKey:@"audio"];
            [[VCAudioSource shared] reset];
            [self reloadAll];
        }
        return;
    }

    if (ip.section == VCSectionLook) {
        NSArray *orient = @[@"normal", @"mirror", @"flip", @"rotate180"];
        if (ip.row < 4) {
            [VCConfig setConfigValue:orient[ip.row] forKey:@"orientation"];
        } else if (ip.row == 4) {
            [VCConfig setConfigValue:@"fill" forKey:@"fit"];
        } else if (ip.row == 5) {
            [VCConfig setConfigValue:@"fit" forKey:@"fit"];
        } else if (ip.row == 6) {
            [VCConfig setConfigValue:@"pattern" forKey:@"fallback"];
        } else if (ip.row == 7) {
            [VCConfig setConfigValue:@"camera" forKey:@"fallback"];
        }
        [self reloadAll];
        return;
    }

    if (ip.section == VCSectionAbout && ip.row == 0) {
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kVCBallHiddenKey];
        [UIView animateWithDuration:0.2 animations:^{
            if (gVCBall) gVCBall.alpha = 0.0;
        } completion:^(BOOL finished) {
            if (gVCBall) gVCBall.hidden = YES;
            if (gVCBallWindow) gVCBallWindow.hidden = YES;   // 整个窗口都收起来
        }];
        [self close];
        return;
    }

    if (ip.section == VCSectionAbout && ip.row == 1) {
        [self promptForConsole];
        return;
    }
}

#pragma mark - 电脑推流地址

- (void)promptForStreamURL {
    NSString *cur = [VCConfig streamURL];
    UIAlertController *a =
        [UIAlertController alertControllerWithTitle:@"电脑推流地址"
                                            message:@"在电脑上双击「一键推流.bat」，窗口里会显示出这个地址（形如 http://192.168.1.8:8080/live.m3u8）。手机和电脑必须连同一个 WiFi。"
                                     preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = cur;
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];

    __weak typeof(self) weakSelf = self;
    __weak UIAlertController *weakAlert = a;

    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"保存并启用"
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *act) {
        NSString *t = weakAlert.textFields.firstObject.text ?: @"";
        t = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length == 0) return;
        if (![t hasPrefix:@"http://"] && ![t hasPrefix:@"https://"]) {
            t = [@"http://" stringByAppendingString:t];
        }
        [VCConfig setConfigValue:t forKey:@"stream_url"];
        [VCConfig setConfigValue:@"hls" forKey:@"mode"];
        [weakSelf reloadAll];
    }]];

    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark - 控制台地址

- (void)promptForConsole {
    NSString *cur = [VCConfig consoleURL] ?: @"";
    UIAlertController *a =
        [UIAlertController alertControllerWithTitle:@"电脑控制台地址"
                                            message:@"电脑上双击「启动控制台.bat」，窗口里有一行「手机填这个 http://192.168.x.x:8000」。\n填进来之后，换素材、改参数都在电脑上做，手机不用动。\n留空并点「断开」就完全不连电脑。"
                                     preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = cur;
        tf.placeholder = @"http://192.168.1.8:8000";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];

    __weak typeof(self) weakSelf = self;
    __weak UIAlertController *weakAlert = a;

    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"断开" style:UIAlertActionStyleDestructive
                                        handler:^(UIAlertAction *act) {
        [VCConfig setConfigValue:nil forKey:@"console"];
        [[VCSync shared] stop];
        [weakSelf reloadAll];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"保存并连接" style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *act) {
        NSString *t = weakAlert.textFields.firstObject.text ?: @"";
        t = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length == 0) return;
        [VCConfig setConfigValue:t forKey:@"console"];
        [[VCSync shared] restart];
        [weakSelf reloadAll];
    }]];

    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark - 导入

- (void)presentImporter {
    // 视频和音频一起给，按扩展名自动归位
    if (@available(iOS 14.0, *)) {
        UIDocumentPickerViewController *p =
            [[UIDocumentPickerViewController alloc]
                initForOpeningContentTypes:@[UTTypeMovie, UTTypeAudio]
                                    asCopy:YES];
        p.delegate = self;
        p.allowsMultipleSelection = NO;
        [self presentViewController:p animated:YES completion:nil];
    } else {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"系统版本过低"
                                                                  message:@"用「文件」App 直接拖进 我的 iPhone/抖音/vcam 即可"
                                                           preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
    }
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *src = urls.firstObject;
    if (!src) return;

    NSString *dir = [VCConfig mediaDirectory];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:dir]) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    }

    NSString *name = src.lastPathComponent;
    if (name.length == 0) name = @"import.mp4";
    NSString *dst = [dir stringByAppendingPathComponent:name];
    [fm removeItemAtPath:dst error:NULL];

    NSError *err = nil;
    BOOL ok = [fm copyItemAtPath:src.path toPath:dst error:&err];
    if (!ok) {
        // asCopy 失败时（安全作用域问题）再试一次读数据写文件
        NSData *d = [NSData dataWithContentsOfURL:src];
        if (d.length) ok = [d writeToFile:dst atomically:YES];
    }

    NSLog(@"[VCAM] 导入 %@ → %@ (%@)", name, ok ? @"成功" : @"失败", err.localizedDescription ?: @"-");

    NSString *ext = name.pathExtension.lowercaseString;
    NSArray *movieExts = @[@"mp4", @"mov", @"m4v"];
    NSArray *audioExts = @[@"m4a", @"mp3", @"wav", @"aac", @"caf"];

    if (ok) {
        if ([movieExts containsObject:ext]) {
            [VCConfig setConfigValue:name forKey:@"file"];
        } else if ([audioExts containsObject:ext]) {
            [VCConfig setConfigValue:name forKey:@"audio"];
            [[VCAudioSource shared] reset];
        }
    }
    [self reloadAll];
}

@end

#pragma mark - 窗口

/// 全屏透明 window 有个致命的坑：根视图 hitTest 返回 nil 之后，
/// UIWindow 自己会兜住并返回 window 本身，事件照样被吞掉
/// （实测表现就是：悬浮球能点，抖音自己的「同意」按钮点不动）。
/// 正解是根本不要全屏窗口：球的窗口只有 64x64，面板按需再开一个。

static UIWindowScene *VCActiveScene(void) {
    if (@available(iOS 13.0, *)) {
        UIWindowScene *any = nil;
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if (![s isKindOfClass:[UIWindowScene class]]) continue;
            if (s.activationState == UISceneActivationStateForegroundActive) {
                return (UIWindowScene *)s;
            }
            if (!any) any = (UIWindowScene *)s;
        }
        return any;
    }
    return nil;
}

static CGRect VCScreenBounds(void) {
    if (@available(iOS 13.0, *)) {
        UIWindowScene *sc = VCActiveScene();
        if (sc) return sc.coordinateSpace.bounds;
    }
    return [UIScreen mainScreen].bounds;
}

/// 悬浮球窗口：面积等于球，永不成为 keyWindow，不抢输入焦点
@interface VCBallWindow : UIWindow
@end

@implementation VCBallWindow
- (BOOL)canBecomeKeyWindow { return NO; }
@end

/// 面板窗口：全屏，需要能成为 keyWindow（填电脑地址时要弹键盘）
@interface VCPanelWindow : UIWindow
@end

@implementation VCPanelWindow
- (BOOL)canBecomeKeyWindow { return YES; }
@end

#pragma mark - 安装

@implementation VCSettingsUI

+ (void)install {
    if (gVCInstalled) return;
    if (![VCConfig uiEnabled]) {
        NSLog(@"[VCAM] 设置面板已按配置关闭（ui=false）");
        return;
    }
    gVCInstalled = YES;

    [self buildBallWindow];
    [self watchKeyWindow];

    NSLog(@"[VCAM] 悬浮球已就绪（拖动改位置，点开设置，三指长按 1.2 秒唤回）");
}

+ (void)buildBallWindow {
    CGFloat side = 52.0;
    CGFloat pad  = 6.0;                 // 留给阴影，不裁掉
    CGFloat ws   = side + pad * 2.0;

    CGRect sb = VCScreenBounds();
    CGFloat cx = sb.size.width - side / 2.0 - 8.0;
    CGFloat cy = sb.size.height * 0.55;

    NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:kVCPosKey];
    if (saved.count == 2) {
        cx = [saved[0] doubleValue];
        cy = [saved[1] doubleValue];
    }
    cx = MAX(side / 2.0 + 4.0, MIN(sb.size.width  - side / 2.0 - 4.0, cx));
    cy = MAX(side / 2.0 + 44.0, MIN(sb.size.height - side / 2.0 - 40.0, cy));

    UIWindowScene *sc = VCActiveScene();
    VCBallWindow *w = sc ? [[VCBallWindow alloc] initWithWindowScene:sc]
                         : [[VCBallWindow alloc] initWithFrame:sb];
    w.frame = CGRectMake(cx - ws / 2.0, cy - ws / 2.0, ws, ws);
    w.windowLevel = UIWindowLevelAlert + 120;
    w.backgroundColor = [UIColor clearColor];
    w.clipsToBounds = NO;

    UIViewController *root = [[UIViewController alloc] init];
    root.view.backgroundColor = [UIColor clearColor];
    w.rootViewController = root;
    w.hidden = NO;
    gVCBallWindow = w;   // 必须强引用，window 释放 = 悬浮球消失

    VCFloatBall *ball = [[VCFloatBall alloc] initWithFrame:CGRectMake(pad, pad, side, side)];
    ball.alpha = 0.72;
    __weak typeof(self) weakSelf = self;
    ball.onTap = ^{ [weakSelf presentPanel]; };

    BOOL hidden = [[NSUserDefaults standardUserDefaults] boolForKey:kVCBallHiddenKey];
    ball.hidden = hidden;
    w.hidden = hidden;

    [root.view addSubview:ball];
    gVCBall = ball;
}

/// 三指长按挂在"抖音自己的窗口"上，而不是我们的窗口上。
/// 球隐藏后我们的窗口也隐藏了，如果手势在我们窗口里，就永远唤不回来。
+ (void)watchKeyWindow {
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(keyWindowChanged:)
                                                 name:UIWindowDidBecomeKeyNotification
                                               object:nil];
    for (UIWindow *w in VCActiveScene().windows) {
        [self installRevealOnWindow:w];
    }
    [self installRevealOnWindow:[self appKeyWindow]];
}

+ (void)keyWindowChanged:(NSNotification *)n {
    id w = n.object;
    if ([w isKindOfClass:[UIWindow class]]) [self installRevealOnWindow:w];
}

+ (UIWindow *)appKeyWindow {
    UIWindowScene *sc = VCActiveScene();
    if (@available(iOS 15.0, *)) {
        if (sc.keyWindow) return sc.keyWindow;
    }
    for (UIWindow *w in sc.windows) {
        if (w.isKeyWindow) return w;
    }
    return nil;
}

+ (void)installRevealOnWindow:(UIWindow *)w {
    if (!w) return;
    if (w == gVCBallWindow || w == gVCPanelWindow) return;
    if (objc_getAssociatedObject(w, kVCRevealKey)) return;   // 已经挂过

    UILongPressGestureRecognizer *lp =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                      action:@selector(handleReveal:)];
    lp.numberOfTouchesRequired = 3;
    lp.minimumPressDuration = 1.2;
    lp.cancelsTouchesInView = NO;   // 不抢抖音自己的手势
    [w addGestureRecognizer:lp];
    objc_setAssociatedObject(w, kVCRevealKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

+ (void)handleReveal:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    [[NSUserDefaults standardUserDefaults] setBool:NO forKey:kVCBallHiddenKey];
    if (gVCBallWindow) gVCBallWindow.hidden = NO;
    if (gVCBall) {
        gVCBall.hidden = NO;
        [UIView animateWithDuration:0.2 animations:^{
            gVCBall.alpha = 0.72;
        }];
    }
    NSLog(@"[VCAM] 悬浮球已恢复");
}

+ (void)presentPanel {
    if (gVCPanelWindow && !gVCPanelWindow.hidden) return;   // 已经在显示

    gVCPrevKeyWindow = [self appKeyWindow];

    CGRect sb = VCScreenBounds();
    UIWindowScene *sc = VCActiveScene();
    VCPanelWindow *w = sc ? [[VCPanelWindow alloc] initWithWindowScene:sc]
                          : [[VCPanelWindow alloc] initWithFrame:sb];
    w.frame = sb;
    w.windowLevel = UIWindowLevelAlert + 200;
    w.backgroundColor = [UIColor clearColor];

    w.rootViewController = [[VCSettingsPanel alloc] init];
    w.alpha = 0.0;
    w.hidden = NO;
    gVCPanelWindow = w;      // 先登记，避免 keyWindow 通知把它当成抖音窗口挂手势
    [w makeKeyAndVisible];   // 要能成为 key，否则输入框弹不出键盘

    [UIView animateWithDuration:0.16 animations:^{ w.alpha = 1.0; }];
}

+ (void)closePanel {
    UIWindow *w = gVCPanelWindow;
    if (!w) return;
    gVCPanelWindow = nil;

    [UIView animateWithDuration:0.14 animations:^{
        w.alpha = 0.0;
    } completion:^(BOOL finished) {
        w.hidden = YES;
        w.rootViewController = nil;
        if (gVCPrevKeyWindow && !gVCPrevKeyWindow.hidden) {
            [gVCPrevKeyWindow makeKeyWindow];
        }
        gVCPrevKeyWindow = nil;
    }];
}

@end

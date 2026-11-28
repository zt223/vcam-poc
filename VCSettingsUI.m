#import "VCSettingsUI.h"
#import "VCConfig.h"
#import "VCAudioSource.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

// ============================================================
// 手机端设置面板
//
// 为什么单独开一个 UIWindow，而不是往抖音的 keyWindow 上贴：
//   抖音自己会频繁换 keyWindow、弹自己的浮层、切横屏。挂在它上面
//   早晚被盖住或者跟着一起被回收。我们开一个 windowLevel 更高的
//   独立窗口，只放自己的东西，互不干扰。
// ============================================================

static UIWindow *gVCWindow = nil;
static UIView *gVCBall = nil;
static BOOL gVCInstalled = NO;

static NSString * const kVCPosKey = @"vcam.ball.pos";
static NSString * const kVCBallHiddenKey = @"vcam.ball.hidden";

static UIColor *VCCardBG(void)  { return [UIColor colorWithWhite:0.13 alpha:1.0]; }
static UIColor *VCPanelBG(void) { return [UIColor colorWithWhite:0.07 alpha:1.0]; }
static UIColor *VCText(void)    { return [UIColor colorWithWhite:0.96 alpha:1.0]; }
static UIColor *VCSubText(void) { return [UIColor colorWithWhite:0.62 alpha:1.0]; }
static UIColor *VCAccent(void)  { return [UIColor colorWithRed:0.98 green:0.27 blue:0.35 alpha:1.0]; }

#pragma mark - 悬浮球

@interface VCFloatBall : UIView
@property (nonatomic, copy) void (^onTap)(void);
@property (nonatomic, weak) UIView *hostView;
@end

@implementation VCFloatBall {
    CGPoint _startCenter;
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
    UIView *host = self.hostView ?: self.superview;
    if (!host) return;
    CGPoint t = [g translationInView:host];

    if (g.state == UIGestureRecognizerStateBegan) {
        _startCenter = self.center;
        _dragged = NO;
        self.alpha = 0.85;
    } else if (g.state == UIGestureRecognizerStateChanged) {
        if (fabs(t.x) > 4 || fabs(t.y) > 4) _dragged = YES;
        CGPoint c = CGPointMake(_startCenter.x + t.x, _startCenter.y + t.y);
        CGFloat half = self.bounds.size.width / 2.0;
        CGFloat maxX = host.bounds.size.width - half - 4;
        CGFloat maxY = host.bounds.size.height - half - 4;
        c.x = MAX(half + 4, MIN(maxX, c.x));
        c.y = MAX(half + 40, MIN(maxY, c.y));
        self.center = c;
    } else if (g.state == UIGestureRecognizerStateEnded ||
               g.state == UIGestureRecognizerStateCancelled) {
        self.alpha = 0.72;
        UIView *host2 = self.hostView ?: self.superview;
        if (host2 && host2.bounds.size.width > 0) {
            CGFloat rx = self.center.x / host2.bounds.size.width;
            CGFloat ry = self.center.y / host2.bounds.size.height;
            [[NSUserDefaults standardUserDefaults] setObject:@[@(rx), @(ry)] forKey:kVCPosKey];
        }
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

@interface VCSettingsPanel : UIViewController <UITableViewDataSource, UITableViewDelegate, UIDocumentPickerDelegate>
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

    UITapGestureRecognizer *bgTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(close)];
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
    [self dismissViewControllerAnimated:YES completion:nil];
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
        case VCSectionStream: return 4;                              // 本地/电脑/彩条/地址
        case VCSectionVideo:  return (NSInteger)_videos.count + 1;   // +1 导入
        case VCSectionAudio:  return (NSInteger)_audios.count + 1;   // +1 用视频音轨
        case VCSectionLook:   return 8;
        case VCSectionAbout:  return 3;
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
            return [self checkCell:tv title:@"电脑推流"
                            detail:@"手机和电脑连同一个 WiFi，从电脑拉 HLS"
                           checked:[m isEqualToString:@"hls"]];
        }
        if (ip.row == 2) {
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
            [VCConfig setConfigValue:@"hls" forKey:@"mode"];
        } else if (ip.row == 2) {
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
        }];
        [self close];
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

#pragma mark - 穿透窗口

/// 全屏透明 window 有个致命坑：UIView 的默认 hitTest 会把自己返回出去，
/// 于是抖音所有点击都被吞掉（表现为"装上插件后 App 点不动"）。
/// 这里让根视图在没命中子控件时返回 nil，事件继续往下层 window 传。
@interface VCPassthroughView : UIView
@end

@implementation VCPassthroughView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self) ? nil : v;
}
@end

@interface VCRootVC : UIViewController
@end

@implementation VCRootVC
- (void)loadView {
    self.view = [[VCPassthroughView alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.view.backgroundColor = [UIColor clearColor];
}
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

    UIWindow *win = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if (![s isKindOfClass:[UIWindowScene class]]) continue;
            if (s.activationState != UISceneActivationStateForegroundActive) continue;
            win = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)s];
            break;
        }
    }
    if (!win) win = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];

    win.frame = [UIScreen mainScreen].bounds;
    win.windowLevel = UIWindowLevelAlert + 120;
    win.backgroundColor = [UIColor clearColor];

    VCRootVC *root = [[VCRootVC alloc] init];
    win.rootViewController = root;
    win.hidden = NO;
    gVCWindow = win;   // 必须强引用，window 释放 = 悬浮球消失

    [self buildBallIn:root.view];
    [self installRevealGestureIn:root.view];

    NSLog(@"[VCAM] 设置面板已就绪（悬浮球可拖动，隐藏后三指长按恢复）");
}

+ (void)buildBallIn:(UIView *)host {
    CGSize scr = host.bounds.size;
    CGFloat side = 52.0;
    CGFloat x = scr.width - side - 8.0;
    CGFloat y = scr.height * 0.55;

    NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:kVCPosKey];
    if (saved.count == 2 && scr.width > 0 && scr.height > 0) {
        x = [saved[0] doubleValue] * scr.width - side / 2.0;
        y = [saved[1] doubleValue] * scr.height - side / 2.0;
    }
    x = MAX(8.0, MIN(scr.width - side - 8.0, x));
    y = MAX(60.0, MIN(scr.height - side - 40.0, y));

    VCFloatBall *ball = [[VCFloatBall alloc] initWithFrame:CGRectMake(x, y, side, side)];
    ball.hostView = host;
    ball.alpha = 0.72;
    __weak typeof(self) weakSelf = self;
    ball.onTap = ^{ [weakSelf presentPanel]; };

    BOOL hidden = [[NSUserDefaults standardUserDefaults] boolForKey:kVCBallHiddenKey];
    ball.hidden = hidden;

    [host addSubview:ball];
    gVCBall = ball;
}

+ (void)installRevealGestureIn:(UIView *)host {
    // 三指长按 1.2 秒 → 唤回悬浮球。直播时三指几乎不会误触。
    UILongPressGestureRecognizer *lp =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                      action:@selector(handleReveal:)];
    lp.numberOfTouchesRequired = 3;
    lp.minimumPressDuration = 1.2;
    lp.cancelsTouchesInView = NO;
    [host addGestureRecognizer:lp];
}

+ (void)handleReveal:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    [[NSUserDefaults standardUserDefaults] setBool:NO forKey:kVCBallHiddenKey];
    if (gVCBall) {
        gVCBall.hidden = NO;
        [UIView animateWithDuration:0.2 animations:^{
            gVCBall.alpha = 0.72;
        }];
    }
    NSLog(@"[VCAM] 悬浮球已恢复");
}

+ (void)presentPanel {
    UIViewController *root = gVCWindow.rootViewController;
    if (!root) return;
    if (root.presentedViewController) return;   // 已经在显示

    VCSettingsPanel *p = [[VCSettingsPanel alloc] init];
    p.modalPresentationStyle = UIModalPresentationOverFullScreen;
    p.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [root presentViewController:p animated:YES completion:nil];
}

@end

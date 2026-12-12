//
//  Tweak.x  —  FinderSpeed
//  微信视频号：默认倍速 + 悬浮球调倍速 + 播完自动下一条
//
//  设计要点：
//  1. 纯 objc runtime swizzle，不依赖 CydiaSubstrate / Logos。
//  2. 悬浮球是独立 UIWindow，windowLevel 高于微信自身，全屏播放时也在最上层。
//  3. 倍速写进 NSUserDefaults，重启微信后保持。
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>

#pragma mark - 配置

static const BOOL kScopeAllVideos = YES;   // YES=微信内全部视频
static const BOOL kEnableAutoNext = YES;   // 播完自动下一条
static const double kAutoNextDelay = 0.35;
static const BOOL kVerboseLog = YES;

#define FSLog(fmt, ...) do { if (kVerboseLog) NSLog(@"[FinderSpeed] " fmt, ##__VA_ARGS__); } while (0)

static NSString *const kPrefRate  = @"FinderSpeed.rate";
static NSString *const kPrefX     = @"FinderSpeed.ballX";
static NSString *const kPrefY     = @"FinderSpeed.ballY";
static NSString *const kPrefShow  = @"FinderSpeed.ballVisible";

#pragma mark - 全局状态

static IMP gOrigSetRate = NULL;
static IMP gOrigPlay = NULL;
static IMP gOrigPlayImmediately = NULL;

static NSHashTable<AVPlayer *> *gPlayers = nil;   // 弱引用，记录见过的播放器
static float gTargetRate = 1.75f;
static BOOL  gAutoApply  = YES;

static NSArray<NSNumber *> *FSRateOptions(void) {
    static NSArray *arr;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        arr = @[@0.5, @0.75, @1.0, @1.25, @1.5, @1.75, @2.0, @2.5, @3.0];
    });
    return arr;
}

static NSString *FSRateLabel(float r) {
    if (fabsf(r - roundf(r)) < 0.01f) return [NSString stringWithFormat:@"%.0fx", r];
    return [NSString stringWithFormat:@"%.2fx", r];
}

#pragma mark - 基础工具

static NSArray<UIWindow *> *FSAllWindows(void) {
    NSMutableArray *out = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w.isHidden) continue;
            [out addObject:w];
        }
    }
    return out;
}

static UIWindowScene *FSActiveWindowScene(void) {
    UIWindowScene *fallback = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        if (s.activationState == UISceneActivationStateForegroundActive) return (UIWindowScene *)s;
        if (!fallback) fallback = (UIWindowScene *)s;
    }
    return fallback;
}

static BOOL FSClassLooksLikeFinder(NSString *cls) {
    if (!cls.length) return NO;
    return [cls rangeOfString:@"Finder" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

#pragma mark - 视频号判定

static BOOL FSURLIsFinder(NSString *url) {
    if (!url.length) return NO;
    NSString *s = url.lowercaseString;
    if ([s containsString:@"finder"]) return YES;
    if ([s containsString:@"wxapp.tc.qq.com"]) return YES;
    if ([s containsString:@"res.wx.qq.com"] && [s containsString:@"video"]) return YES;
    return NO;
}

static BOOL FSIsFinderPlayer(AVPlayer *player) {
    if (!player) return NO;
    AVPlayerItem *item = player.currentItem;
    if (!item) return NO;
    AVAsset *asset = item.asset;
    if (![asset isKindOfClass:[AVURLAsset class]]) return NO;
    return FSURLIsFinder(((AVURLAsset *)asset).URL.absoluteString);
}

static void FSLogURL(AVPlayerItem *item) {
    if (!kVerboseLog || !item) return;
    AVAsset *asset = item.asset;
    if (![asset isKindOfClass:[AVURLAsset class]]) {
        FSLog(@"url: <非 AVURLAsset>");
        return;
    }
    NSString *url = ((AVURLAsset *)asset).URL.absoluteString;
    FSLog(@"url: %@", url.length > 140 ? [url substringToIndex:140] : url);
}

#pragma mark - 倍速应用

static void FSApplyRateToPlayer(AVPlayer *p) {
    if (!p || !gOrigSetRate) return;
    if (p.rate <= 0.01f) return;                       // 暂停中不动
    if (fabsf(p.rate - gTargetRate) < 0.01f) return;   // 已是目标值
    FSLog(@"force rate %.2f -> %.2f", p.rate, gTargetRate);
    ((void (*)(id, SEL, float))gOrigSetRate)(p, @selector(setRate:), gTargetRate);
}

static void FSApplyRateToAllPlayers(void) {
    if (!gPlayers) return;
    NSArray *snapshot = gPlayers.allObjects;
    FSLog(@"apply %.2f to %lu player(s)", gTargetRate, (unsigned long)snapshot.count);
    for (AVPlayer *p in snapshot) {
        FSApplyRateToPlayer(p);
    }
}

#pragma mark - 自动下一条

static NSArray<NSString *> *FSNextSelectors(void) {
    static NSArray *arr;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        arr = @[@"playNextVideo", @"playNextFeed", @"playNext", @"nextVideo",
                @"goToNextVideo", @"showNextVideo", @"scrollToNextVideo", @"scrollToNextItem"];
    });
    return arr;
}

static NSArray<NSString *> *FSFinderControllerClasses(void) {
    static NSArray *arr;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        arr = @[@"WCFinderFeedPlayerViewController",
                @"WCFinderFullScreenPlayerViewController",
                @"WCFinderProfilePlayerViewController",
                @"WCFinderVideoPlayerViewController",
                @"WCFinderFeedDetailViewController",
                @"WCFinderTimelineViewController",
                @"WCFinderFeedContentViewController"];
    });
    return arr;
}

static BOOL FSLayerHasPlayerLayer(CALayer *layer, int depth) {
    if (!layer || depth > 4) return NO;
    if ([layer isKindOfClass:[AVPlayerLayer class]]) return YES;
    for (CALayer *sub in layer.sublayers) {
        if (FSLayerHasPlayerLayer(sub, depth + 1)) return YES;
    }
    return NO;
}

static void FSCollectViews(UIView *root, NSMutableArray<UIView *> *acc, int depth) {
    if (!root || depth > 20) return;
    [acc addObject:root];
    for (UIView *sub in root.subviews) {
        FSCollectViews(sub, acc, depth + 1);
    }
}

static NSArray<UIView *> *FSPlayerHostViews(void) {
    NSMutableArray *views = [NSMutableArray array];
    for (UIWindow *w in FSAllWindows()) {
        NSMutableArray *all = [NSMutableArray array];
        FSCollectViews(w, all, 0);
        for (UIView *v in all) {
            if (FSLayerHasPlayerLayer(v.layer, 0)) [views addObject:v];
        }
    }
    return views;
}

static UIScrollView *FSFindVerticalPagingScrollView(void) {
    NSMutableArray *all = [NSMutableArray array];
    for (UIWindow *w in FSAllWindows()) {
        FSCollectViews(w, all, 0);
    }
    UIScrollView *best = nil;
    for (UIView *v in all) {
        if (![v isKindOfClass:[UIScrollView class]]) continue;
        UIScrollView *sv = (UIScrollView *)v;
        if (!sv.isPagingEnabled) continue;
        if (sv.bounds.size.height <= 1) continue;
        if (sv.contentSize.height < sv.bounds.size.height * 1.5) continue;
        if (FSLayerHasPlayerLayer(sv.layer, 0)) return sv;
        if (!best) best = sv;
    }
    return best;
}

static UIViewController *FSSearchControllerTree(UIViewController *vc, int depth) {
    if (!vc || depth > 14) return nil;
    if (FSClassLooksLikeFinder(NSStringFromClass([vc class]))) return vc;
    for (UIViewController *child in vc.childViewControllers) {
        UIViewController *hit = FSSearchControllerTree(child, depth + 1);
        if (hit) return hit;
    }
    if (vc.presentedViewController) {
        return FSSearchControllerTree(vc.presentedViewController, depth + 1);
    }
    return nil;
}

static BOOL FSTrySelectorsOn(id obj) {
    if (!obj) return NO;
    for (NSString *selName in FSNextSelectors()) {
        SEL sel = NSSelectorFromString(selName);
        if ([obj respondsToSelector:sel]) {
            FSLog(@"next: -[%@ %@]", NSStringFromClass([obj class]), selName);
            ((void (*)(id, SEL))objc_msgSend)(obj, sel);
            return YES;
        }
    }
    return NO;
}

static BOOL FSTryResponderChain(UIView *start) {
    for (UIResponder *r = start; r; r = r.nextResponder) {
        if (FSTrySelectorsOn(r)) return YES;
        if ([r isKindOfClass:[UIViewController class]]) {
            for (UIViewController *child in ((UIViewController *)r).childViewControllers) {
                if (FSTrySelectorsOn(child)) return YES;
            }
        }
    }
    return NO;
}

static BOOL FSPageToNext(void) {
    UIScrollView *sv = FSFindVerticalPagingScrollView();
    if (!sv) {
        FSLog(@"next: 未找到竖向分页 scrollView");
        return NO;
    }
    CGFloat page = sv.bounds.size.height;
    CGFloat target = sv.contentOffset.y + page;
    if (target + page > sv.contentSize.height + 1.0) {
        FSLog(@"next: 已是最后一页");
        return NO;
    }
    FSLog(@"next: 翻页 %.0f -> %.0f", sv.contentOffset.y, target);
    [sv setContentOffset:CGPointMake(sv.contentOffset.x, target) animated:YES];
    return YES;
}

static BOOL FSTriggerNextVideo(void) {
    for (UIWindow *w in FSAllWindows()) {
        UIViewController *vc = FSSearchControllerTree(w.rootViewController, 0);
        if (vc) {
            FSLog(@"next: 命中控制器 %@", NSStringFromClass([vc class]));
            if (FSTrySelectorsOn(vc)) return YES;
            if (FSTryResponderChain(vc.view)) return YES;
        }
    }
    for (UIView *host in FSPlayerHostViews()) {
        if (FSTryResponderChain(host)) return YES;
    }
    if (FSPageToNext()) return YES;

    FSLog(@"next: 全部失败。可见的 Finder 类：");
    for (NSString *clsName in FSFinderControllerClasses()) {
        if (NSClassFromString(clsName)) FSLog(@"next:   存在 %@", clsName);
    }
    return NO;
}

static void FSHandlePlaybackEnded(AVPlayerItem *item) {
    if (!kEnableAutoNext) return;
    FSLogURL(item);

    BOOL isFinder = NO;
    AVAsset *asset = item.asset;
    if ([asset isKindOfClass:[AVURLAsset class]]) {
        isFinder = FSURLIsFinder(((AVURLAsset *)asset).URL.absoluteString);
    }
    FSLog(@"ended: isFinder=%d", isFinder);

    if (!isFinder && !kScopeAllVideos) {
        FSLog(@"ended: 非视频号，跳过");
        return;
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAutoNextDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        FSLog(@"ended: 触发下一条");
        FSTriggerNextVideo();
    });
}

#pragma mark - 悬浮球

@interface FSFloatBall : NSObject
+ (instancetype)shared;
- (void)install;
- (void)refreshTitle;
@end

@implementation FSFloatBall {
    UIWindow *_window;
    UIButton *_ball;
    BOOL _menuOpen;
}

+ (instancetype)shared {
    static FSFloatBall *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [FSFloatBall new]; });
    return s;
}

- (void)install {
    if (_window) return;

    UIWindowScene *scene = FSActiveWindowScene();
    if (!scene) {
        FSLog(@"ball: 没有可用 windowScene，延迟重试");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [self install]; });
        return;
    }

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    CGFloat x = [ud objectForKey:kPrefX] ? [ud doubleForKey:kPrefX] : 12.0;
    CGFloat y = [ud objectForKey:kPrefY] ? [ud doubleForKey:kPrefY] : 180.0;
    const CGFloat d = 54.0;

    _window = [[UIWindow alloc] initWithWindowScene:scene];
    _window.frame = CGRectMake(x, y, d, d);
    _window.windowLevel = UIWindowLevelAlert + 100;
    _window.backgroundColor = [UIColor clearColor];
    _window.rootViewController = [UIViewController new];
    _window.rootViewController.view.backgroundColor = [UIColor clearColor];
    _window.hidden = NO;

    _ball = [UIButton buttonWithType:UIButtonTypeCustom];
    _ball.frame = CGRectMake(0, 0, d, d);
    _ball.layer.cornerRadius = d / 2.0;
    _ball.layer.borderWidth = 1.0;
    _ball.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    _ball.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.72];
    _ball.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    [_ball setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [_ball addTarget:self action:@selector(onTap) forControlEvents:UIControlEventTouchUpInside];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [_ball addGestureRecognizer:pan];

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLongPress:)];
    [_ball addGestureRecognizer:lp];

    [_window.rootViewController.view addSubview:_ball];
    [self refreshTitle];
    FSLog(@"ball: installed at (%.0f, %.0f)", x, y);
}

- (void)refreshTitle {
    [_ball setTitle:FSRateLabel(gTargetRate) forState:UIControlStateNormal];
}

- (void)onPan:(UIPanGestureRecognizer *)g {
    UIView *v = g.view;
    CGPoint t = [g translationInView:v.superview];
    CGRect f = _window.frame;
    f.origin.x += t.x;
    f.origin.y += t.y;
    _window.frame = f;
    [g setTranslation:CGPointZero inView:v.superview];

    if (g.state == UIGestureRecognizerStateEnded) {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setDouble:f.origin.x forKey:kPrefX];
        [ud setDouble:f.origin.y forKey:kPrefY];
        [ud synchronize];
    }
}

- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;

    // 长按：打印当前所有播放器状态，用于诊断
    FSLog(@"diag: rate=%.2f players=%lu", gTargetRate, (unsigned long)gPlayers.allObjects.count);
    for (AVPlayer *p in gPlayers.allObjects) {
        NSString *u = @"";
        AVAsset *a = p.currentItem.asset;
        if ([a isKindOfClass:[AVURLAsset class]]) {
            u = ((AVURLAsset *)a).URL.absoluteString;
            if (u.length > 80) u = [u substringToIndex:80];
        }
        FSLog(@"diag:   player=%p rate=%.2f finder=%d url=%@", p, p.rate, FSIsFinderPlayer(p), u);
    }

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"诊断已输出"
                                                               message:@"打开 Console 过滤 FinderSpeed 查看当前播放器状态"
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self presentController:ac];
}

- (UIViewController *)topController {
    UIViewController *top = nil;
    for (UIWindow *w in FSAllWindows()) {
        UIViewController *vc = w.rootViewController;
        while (vc.presentedViewController) vc = vc.presentedViewController;
        if (vc) top = vc;
    }
    return top;
}

- (void)presentController:(UIViewController *)vc {
    UIViewController *top = [self topController];
    if (top) {
        [top presentViewController:vc animated:YES completion:nil];
    } else {
        [_window.rootViewController presentViewController:vc animated:YES completion:nil];
    }
}

- (void)onTap {
    if (_menuOpen) return;
    _menuOpen = YES;

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"播放倍速"
                                                                  message:[NSString stringWithFormat:@"当前 %@", FSRateLabel(gTargetRate)]
                                                           preferredStyle:UIAlertControllerStyleActionSheet];

    __weak typeof(self) weakSelf = self;
    for (NSNumber *n in FSRateOptions()) {
        float r = n.floatValue;
        NSString *title = FSRateLabel(r);
        if (fabsf(r - gTargetRate) < 0.01f) title = [title stringByAppendingString:@"  ✓"];
        [sheet addAction:[UIAlertAction actionWithTitle:title
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *a) {
            __strong typeof(weakSelf) self2 = weakSelf;
            self2->_menuOpen = NO;
            gTargetRate = r;
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            [ud setFloat:r forKey:kPrefRate];
            [ud synchronize];
            [self2 refreshTitle];
            FSLog(@"user picked %.2f", r);
            FSApplyRateToAllPlayers();
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
        __strong typeof(weakSelf) self2 = weakSelf;
        if (self2) self2->_menuOpen = NO;
    }]];

    // iPad / 分屏兜底
    sheet.popoverPresentationController.sourceView = _ball;
    sheet.popoverPresentationController.sourceRect = _ball.bounds;

    [self presentController:sheet];
}

@end

#pragma mark - Rate swizzle

static void FSReplacementSetRate(AVPlayer *self, SEL _cmd, float rate) {
    if (!gOrigSetRate) return;

    if (gPlayers && self) [gPlayers addObject:self];

    static int logged = 0;
    if (kVerboseLog && logged < 30) {
        logged++;
        FSLog(@"setRate: %.3f  player=%p", rate, self);
    }

    if (gAutoApply && rate > 0.01f && rate <= 1.001f) {
        if (kScopeAllVideos || FSIsFinderPlayer(self)) {
            rate = gTargetRate;
        }
    }

    ((void (*)(id, SEL, float))gOrigSetRate)(self, _cmd, rate);
}

static void FSReplacementPlay(AVPlayer *self, SEL _cmd) {
    if (!gOrigPlay) return;
    ((void (*)(id, SEL))gOrigPlay)(self, _cmd);

    if (gPlayers && self) [gPlayers addObject:self];

    if (kScopeAllVideos || FSIsFinderPlayer(self)) {
        __weak AVPlayer *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            FSApplyRateToPlayer(weakSelf);
        });
    }
}

static void FSReplacementPlayImmediately(AVPlayer *self, SEL _cmd, float rate) {
    if (!gOrigPlayImmediately) return;
    if (gPlayers && self) [gPlayers addObject:self];

    if (gAutoApply && rate > 0.01f && rate <= 1.001f) {
        if (kScopeAllVideos || FSIsFinderPlayer(self)) {
            rate = gTargetRate;
        }
    }
    ((void (*)(id, SEL, float))gOrigPlayImmediately)(self, _cmd, rate);
}

#pragma mark - 探针

static void FSDumpControllerTree(UIViewController *vc, int depth, int *counter) {
    if (!vc || depth > 3 || *counter > 40) return;
    (*counter)++;
    FSLog(@"probe: %*s%@", depth * 2, "", NSStringFromClass([vc class]));
    for (UIViewController *child in vc.childViewControllers) {
        FSDumpControllerTree(child, depth + 1, counter);
    }
    if (vc.presentedViewController) {
        FSDumpControllerTree(vc.presentedViewController, depth + 1, counter);
    }
}

static void FSDumpContextOnce(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;

    FSLog(@"probe: windows=%lu", (unsigned long)FSAllWindows().count);
    for (UIWindow *w in FSAllWindows()) {
        FSLog(@"probe: window %@  root=%@", NSStringFromClass([w class]),
              NSStringFromClass([w.rootViewController class]));
        int counter = 0;
        FSDumpControllerTree(w.rootViewController, 0, &counter);
    }
}

#pragma mark - 安装

__attribute__((constructor))
static void FSInitialize(void) {
    gPlayers = [NSHashTable weakObjectsHashTable];

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:kPrefRate]) {
        gTargetRate = [ud floatForKey:kPrefRate];
    }

    FSLog(@"loaded. rate=%.2f scopeAll=%d autoNext=%d",
          gTargetRate, kScopeAllVideos, kEnableAutoNext);

    Class avPlayer = NSClassFromString(@"AVPlayer");
    if (!avPlayer) {
        FSLog(@"AVPlayer 不存在，放弃");
        return;
    }

    Method m = class_getInstanceMethod(avPlayer, @selector(setRate:));
    if (m) {
        IMP cur = method_getImplementation(m);
        if (cur == (IMP)FSReplacementSetRate) {
            FSLog(@"setRate: 已 hook 过，跳过");
        } else {
            gOrigSetRate = cur;
            method_setImplementation(m, (IMP)FSReplacementSetRate);
            FSLog(@"hooked -[AVPlayer setRate:]");
        }
    }

    Method p = class_getInstanceMethod(avPlayer, @selector(play));
    if (p) {
        IMP cur = method_getImplementation(p);
        if (cur == (IMP)FSReplacementPlay) {
            FSLog(@"play: 已 hook 过，跳过");
        } else {
            gOrigPlay = cur;
            method_setImplementation(p, (IMP)FSReplacementPlay);
            FSLog(@"hooked -[AVPlayer play]");
        }
    }

    SEL pimSel = NSSelectorFromString(@"playImmediatelyAtRate:");
    Method pim = class_getInstanceMethod(avPlayer, pimSel);
    if (pim) {
        IMP cur = method_getImplementation(pim);
        if (cur == (IMP)FSReplacementPlayImmediately) {
            FSLog(@"playImmediatelyAtRate: 已 hook 过，跳过");
        } else {
            gOrigPlayImmediately = cur;
            method_setImplementation(pim, (IMP)FSReplacementPlayImmediately);
            FSLog(@"hooked -[AVPlayer playImmediatelyAtRate:]");
        }
    }

    [[NSNotificationCenter defaultCenter] addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                                                     object:nil
                                                      queue:[NSOperationQueue mainQueue]
                                                 usingBlock:^(NSNotification *note) {
        if ([note.object isKindOfClass:[AVPlayerItem class]]) {
            FSHandlePlaybackEnded((AVPlayerItem *)note.object);
        }
    }];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        FSDumpContextOnce();
        [[FSFloatBall shared] install];
    });
}

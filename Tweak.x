//
//  Tweak.x  —  FinderSpeed
//  微信视频号：悬浮球循环切倍率 + 默认倍速 + 播完自动下一条
//
//  关键设计（针对「球出现但倍率无效」）：
//  1. 不只 swizzle AVPlayer，而是遍历全部 AVPlayer 子类逐个 swizzle。
//     微信很可能用子类重写了 setRate:，只改父类无效。
//  2. hook init / replaceCurrentItem 把播放器实例登记进弱表，
//     不依赖 setRate: 被调用。
//  3. 0.4s 定时器兜底：发现 rate 掉回 1.0 就再压一次。
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>

#pragma mark - 配置

static const BOOL kScopeAllVideos = YES;
static const BOOL kEnableAutoNext = YES;
static const double kAutoNextDelay = 0.35;
static const BOOL kVerboseLog = YES;
static const double kTickInterval = 0.4;

#define FSLog(fmt, ...) do { if (kVerboseLog) NSLog(@"[FinderSpeed] " fmt, ##__VA_ARGS__); } while (0)

static NSString *const kPrefRate = @"FinderSpeed.rate";
static NSString *const kPrefX    = @"FinderSpeed.ballX";
static NSString *const kPrefY    = @"FinderSpeed.ballY";

#pragma mark - 全局状态

static NSHashTable<AVPlayer *> *gPlayers = nil;
static NSMutableDictionary<NSString *, NSValue *> *gOrigSetRateMap = nil;
static IMP gOrigSetRateRoot = NULL;
static IMP gOrigPlay = NULL;
static IMP gOrigPlayImmediately = NULL;
static IMP gOrigReplaceItem = NULL;

// 前置声明
static void FSReplacementSetRate(AVPlayer *self, SEL _cmd, float rate);
static void FSReplacementPlay(AVPlayer *self, SEL _cmd);
static void FSReplacementPlayImmediately(AVPlayer *self, SEL _cmd, float rate);
static void FSReplacementReplaceItem(AVPlayer *self, SEL _cmd, AVPlayerItem *item);
static void FSTick(void);

static float gTargetRate = 1.75f;

static NSArray<NSNumber *> *FSRateOptions(void) {
    static NSArray *arr;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        arr = @[@1.25, @1.5, @1.75, @2.0, @3.0];
    });
    return arr;
}

static NSString *FSRateLabel(float r) {
    if (fabsf(r - roundf(r)) < 0.01f) return [NSString stringWithFormat:@"%.0fx", r];
    if (fabsf(r * 10 - roundf(r * 10)) < 0.01f) return [NSString stringWithFormat:@"%.1fx", r];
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

static NSString *FSPlayerURL(AVPlayer *p) {
    if (!p) return @"";
    AVAsset *a = p.currentItem.asset;
    if (![a isKindOfClass:[AVURLAsset class]]) return @"";
    return ((AVURLAsset *)a).URL.absoluteString ?: @"";
}

static BOOL FSIsFinderPlayer(AVPlayer *p) {
    return FSURLIsFinder(FSPlayerURL(p));
}

#pragma mark - 倍速应用（核心）

static IMP FSOrigSetRateFor(id self) {
    Class c = object_getClass(self);
    while (c) {
        NSValue *v = gOrigSetRateMap[NSStringFromClass(c)];
        if (v) return [v pointerValue];
        c = class_getSuperclass(c);
    }
    return gOrigSetRateRoot;
}

static void FSForceRate(AVPlayer *p, const char *why) {
    if (!p) return;
    float cur = p.rate;
    if (cur <= 0.01f) return;                          // 暂停/停止
    if (fabsf(cur - gTargetRate) < 0.01f) return;      // 已是目标
    if (!kScopeAllVideos && !FSIsFinderPlayer(p)) return;

    IMP orig = FSOrigSetRateFor(p);
    if (!orig) return;

    FSLog(@"force(%s) %.2f -> %.2f  %@", why, cur, gTargetRate,
          [NSStringFromClass(object_getClass(p)) substringToIndex:MIN(24u, (unsigned)NSStringFromClass(object_getClass(p)).length)]);
    ((void (*)(id, SEL, float))orig)(p, @selector(setRate:), gTargetRate);
}

static void FSForceRateAll(const char *why) {
    NSArray *snap = gPlayers.allObjects;
    for (AVPlayer *p in snap) {
        FSForceRate(p, why);
    }
}

/// 遍历所有 AVPlayer 子类，swizzle 其自身重写的 setRate:
static int FSSwizzleAVPlayerSubclasses(void) {
    Class root = NSClassFromString(@"AVPlayer");
    if (!root) return 0;

    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return 0;

    Class *classes = (Class *)malloc(sizeof(Class) * total);
    total = objc_getClassList(classes, total);

    int swizzled = 0;
    for (int i = 0; i < total; i++) {
        Class c = classes[i];
        if (c == root) continue;

        // 是否 AVPlayer 子类
        BOOL isSub = NO;
        for (Class s = class_getSuperclass(c); s; s = class_getSuperclass(s)) {
            if (s == root) { isSub = YES; break; }
        }
        if (!isSub) continue;

        // 只处理自己实现了 setRate: 的类
        unsigned int mcount = 0;
        Method *methods = class_copyMethodList(c, &mcount);
        for (unsigned int j = 0; j < mcount; j++) {
            SEL sel = method_getName(methods[j]);
            if (!sel_isEqual(sel, @selector(setRate:))) continue;

            IMP cur = method_getImplementation(methods[j]);
            if (cur == (IMP)FSReplacementSetRate) break;   // 已处理

            NSString *key = NSStringFromClass(c);
            gOrigSetRateMap[key] = [NSValue valueWithPointer:cur];
            method_setImplementation(methods[j], (IMP)FSReplacementSetRate);
            FSLog(@"swizzled %@ setRate:", key);
            swizzled++;
            break;
        }
        free(methods);
    }
    free(classes);
    return swizzled;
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
    if (!sv) return NO;
    CGFloat page = sv.bounds.size.height;
    CGFloat target = sv.contentOffset.y + page;
    if (target + page > sv.contentSize.height + 1.0) return NO;
    FSLog(@"next: 翻页 %.0f -> %.0f", sv.contentOffset.y, target);
    [sv setContentOffset:CGPointMake(sv.contentOffset.x, target) animated:YES];
    return YES;
}

static BOOL FSTriggerNextVideo(void) {
    for (UIWindow *w in FSAllWindows()) {
        UIViewController *vc = FSSearchControllerTree(w.rootViewController, 0);
        if (vc) {
            FSLog(@"next: 命中 %@", NSStringFromClass([vc class]));
            if (FSTrySelectorsOn(vc)) return YES;
            if (FSTryResponderChain(vc.view)) return YES;
        }
    }
    for (UIView *host in FSPlayerHostViews()) {
        if (FSTryResponderChain(host)) return YES;
    }
    if (FSPageToNext()) return YES;

    FSLog(@"next: 全部失败，可见 Finder 类：");
    for (NSString *clsName in FSFinderControllerClasses()) {
        if (NSClassFromString(clsName)) FSLog(@"next:   存在 %@", clsName);
    }
    return NO;
}

static void FSHandlePlaybackEnded(AVPlayerItem *item) {
    if (!kEnableAutoNext) return;

    NSString *u = @"";
    AVAsset *a = item.asset;
    if ([a isKindOfClass:[AVURLAsset class]]) u = ((AVURLAsset *)a).URL.absoluteString ?: @"";
    FSLog(@"ended: finder=%d url=%@", FSURLIsFinder(u), u.length > 120 ? [u substringToIndex:120] : u);

    if (!FSURLIsFinder(u) && !kScopeAllVideos) return;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAutoNextDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        FSLog(@"ended: 触发下一条");
        FSTriggerNextVideo();
    });
}

#pragma mark - 悬浮球

@interface FSFloatBall : NSObject
+ (instancetype)shared;
- (void)start;
- (void)setBallVisible:(BOOL)visible;
- (void)tickProxy;
@end

@implementation FSFloatBall {
    UIWindow *_window;
    UIButton *_ball;
}

+ (instancetype)shared {
    static FSFloatBall *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [FSFloatBall new]; });
    return s;
}

- (void)start {
    if (_window) return;

    UIWindowScene *scene = FSActiveWindowScene();
    if (!scene) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [self start]; });
        return;
    }

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    CGFloat x = [ud objectForKey:kPrefX] ? [ud doubleForKey:kPrefX] : 12.0;
    CGFloat y = [ud objectForKey:kPrefY] ? [ud doubleForKey:kPrefY] : 180.0;
    const CGFloat d = 52.0;

    _window = [[UIWindow alloc] initWithWindowScene:scene];
    _window.frame = CGRectMake(x, y, d, d);
    _window.windowLevel = UIWindowLevelAlert + 100;
    _window.backgroundColor = [UIColor clearColor];
    _window.rootViewController = [UIViewController new];
    _window.rootViewController.view.backgroundColor = [UIColor clearColor];
    _window.hidden = YES;   // 默认隐藏，进视频号才显示

    _ball = [UIButton buttonWithType:UIButtonTypeCustom];
    _ball.frame = CGRectMake(0, 0, d, d);
    _ball.layer.cornerRadius = d / 2.0;
    _ball.layer.borderWidth = 1.0;
    _ball.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.4].CGColor;
    _ball.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.68];
    _ball.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    [_ball setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [_ball addTarget:self action:@selector(onTap) forControlEvents:UIControlEventTouchUpInside];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [_ball addGestureRecognizer:pan];

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLongPress:)];
    [_ball addGestureRecognizer:lp];

    [_window.rootViewController.view addSubview:_ball];
    [self refreshTitle];
    FSLog(@"ball: ready at (%.0f,%.0f)", x, y);
}

- (void)refreshTitle {
    [_ball setTitle:FSRateLabel(gTargetRate) forState:UIControlStateNormal];
}

- (void)setBallVisible:(BOOL)visible {
    if (!_window) return;
    if (_window.hidden == !visible) return;
    _window.hidden = !visible;
    FSLog(@"ball: %@", visible ? @"show" : @"hide");
}

- (void)onPan:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:g.view.superview];
    CGRect f = _window.frame;
    f.origin.x += t.x;
    f.origin.y += t.y;
    _window.frame = f;
    [g setTranslation:CGPointZero inView:g.view.superview];

    if (g.state == UIGestureRecognizerStateEnded) {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setDouble:f.origin.x forKey:kPrefX];
        [ud setDouble:f.origin.y forKey:kPrefY];
        [ud synchronize];
    }
}

- (void)onTap {
    // 循环切档：1.25 → 1.5 → 1.75 → 2 → 3 → 1.25
    NSArray *opts = FSRateOptions();
    NSUInteger idx = 0;
    for (NSUInteger i = 0; i < opts.count; i++) {
        if (fabsf([opts[i] floatValue] - gTargetRate) < 0.01f) { idx = i; break; }
    }
    idx = (idx + 1) % opts.count;
    gTargetRate = [opts[idx] floatValue];

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setFloat:gTargetRate forKey:kPrefRate];
    [ud synchronize];

    [self refreshTitle];
    FSLog(@"tap -> %.2f", gTargetRate);

    // 立刻压一次；如果播放器还没登记（比如刚开始加载），0.3s 后再压一次
    FSForceRateAll("tap");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        FSForceRateAll("tap-retry");
    });

    // 触觉反馈，确认点击生效
    UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [gen impactOccurred];
}

- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;

    NSArray *snap = gPlayers.allObjects;
    FSLog(@"==== diag ====");
    FSLog(@"target=%.2f  players=%lu", gTargetRate, (unsigned long)snap.count);
    FSLog(@"swizzled classes: %@", gOrigSetRateMap.allKeys);
    for (AVPlayer *p in snap) {
        NSString *u = FSPlayerURL(p);
        if (u.length > 90) u = [u substringToIndex:90];
        FSLog(@"  %@ rate=%.2f finder=%d %@",
              NSStringFromClass(object_getClass(p)), p.rate, FSURLIsFinder(u), u);
    }

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"诊断已输出"
                                                               message:[NSString stringWithFormat:@"players=%lu  swizzled=%lu\n详见 Console",
                                                                        (unsigned long)snap.count,
                                                                        (unsigned long)gOrigSetRateMap.count]
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self present:ac];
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

- (void)present:(UIViewController *)vc {
    UIViewController *top = [self topController];
    if (top) [top presentViewController:vc animated:YES completion:nil];
}

- (void)tickProxy {
    FSTick();
}

@end

#pragma mark - swizzle 实现

static void FSReplacementSetRate(AVPlayer *self, SEL _cmd, float rate) {
    if (gPlayers && self) [gPlayers addObject:self];

    static int logged = 0;
    if (kVerboseLog && logged < 40) {
        logged++;
        FSLog(@"setRate: %.3f %@", rate, NSStringFromClass(object_getClass(self)));
    }

    if (rate > 0.01f && rate <= 1.001f) {
        if (kScopeAllVideos || FSIsFinderPlayer(self)) {
            rate = gTargetRate;
        }
    }

    IMP orig = FSOrigSetRateFor(self);
    if (orig) ((void (*)(id, SEL, float))orig)(self, _cmd, rate);
}

static void FSReplacementPlay(AVPlayer *self, SEL _cmd) {
    ((void (*)(id, SEL))gOrigPlay)(self, _cmd);
    if (gPlayers && self) [gPlayers addObject:self];

    __weak AVPlayer *ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        FSForceRate(ws, "play");
    });
}

static void FSReplacementPlayImmediately(AVPlayer *self, SEL _cmd, float rate) {
    if (gPlayers && self) [gPlayers addObject:self];
    if (rate > 0.01f && rate <= 1.001f) {
        if (kScopeAllVideos || FSIsFinderPlayer(self)) rate = gTargetRate;
    }
    ((void (*)(id, SEL, float))gOrigPlayImmediately)(self, _cmd, rate);
}

static void FSReplacementReplaceItem(AVPlayer *self, SEL _cmd, AVPlayerItem *item) {
    ((void (*)(id, SEL, id))gOrigReplaceItem)(self, _cmd, item);
    if (gPlayers && self) [gPlayers addObject:self];
    FSLog(@"replaceItem: %@", NSStringFromClass(object_getClass(self)));

    __weak AVPlayer *ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        FSForceRate(ws, "replaceItem");
    });
}

#pragma mark - 定时器

static BOOL FSInFinderContext(void) {
    for (UIWindow *w in FSAllWindows()) {
        UIViewController *vc = w.rootViewController;
        while (vc.presentedViewController) vc = vc.presentedViewController;
        if (!vc) continue;
        if (FSClassLooksLikeFinder(NSStringFromClass([vc class]))) return YES;
        if (FSSearchControllerTree(vc, 0)) return YES;
    }
    for (AVPlayer *p in gPlayers.allObjects) {
        if (FSIsFinderPlayer(p)) return YES;
    }
    return NO;
}

/// 是否有任意视频正在播放（兜底判据：保证球不会彻底消失）
static BOOL FSAnyVideoPlaying(void) {
    for (AVPlayer *p in gPlayers.allObjects) {
        if (p.rate > 0.01f) return YES;
    }
    return NO;
}

static void FSTick(void) {
    // 1. 纠偏
    FSForceRateAll("tick");

    // 2. 球显隐：视频号上下文 或 有视频在播（兜底，避免判据失效时球彻底消失）
    BOOL show = FSInFinderContext() || FSAnyVideoPlaying();
    [[FSFloatBall shared] setBallVisible:show];
}

#pragma mark - 安装

__attribute__((constructor))
static void FSInitialize(void) {
    gPlayers = [NSHashTable weakObjectsHashTable];
    gOrigSetRateMap = [NSMutableDictionary dictionary];

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:kPrefRate]) gTargetRate = [ud floatForKey:kPrefRate];

    FSLog(@"loaded. rate=%.2f", gTargetRate);

    Class avPlayer = NSClassFromString(@"AVPlayer");
    if (!avPlayer) { FSLog(@"AVPlayer 不存在"); return; }

    // 根类 setRate:
    Method m = class_getInstanceMethod(avPlayer, @selector(setRate:));
    if (m) {
        IMP cur = method_getImplementation(m);
        if (cur != (IMP)FSReplacementSetRate) {
            gOrigSetRateRoot = cur;
            method_setImplementation(m, (IMP)FSReplacementSetRate);
            gOrigSetRateMap[@"AVPlayer"] = [NSValue valueWithPointer:cur];
            FSLog(@"hooked AVPlayer setRate:");
        }
    }

    // 子类 setRate:
    int n = FSSwizzleAVPlayerSubclasses();
    FSLog(@"subclass setRate: swizzled %d", n);

    // play
    Method p = class_getInstanceMethod(avPlayer, @selector(play));
    if (p) {
        IMP cur = method_getImplementation(p);
        if (cur != (IMP)FSReplacementPlay) {
            gOrigPlay = cur;
            method_setImplementation(p, (IMP)FSReplacementPlay);
            FSLog(@"hooked play");
        }
    }

    // playImmediatelyAtRate:
    SEL pimSel = NSSelectorFromString(@"playImmediatelyAtRate:");
    Method pim = class_getInstanceMethod(avPlayer, pimSel);
    if (pim) {
        IMP cur = method_getImplementation(pim);
        if (cur != (IMP)FSReplacementPlayImmediately) {
            gOrigPlayImmediately = cur;
            method_setImplementation(pim, (IMP)FSReplacementPlayImmediately);
            FSLog(@"hooked playImmediatelyAtRate:");
        }
    }

    // replaceCurrentItemWithPlayerItem:
    Method rep = class_getInstanceMethod(avPlayer, @selector(replaceCurrentItemWithPlayerItem:));
    if (rep) {
        IMP cur = method_getImplementation(rep);
        if (cur != (IMP)FSReplacementReplaceItem) {
            gOrigReplaceItem = cur;
            method_setImplementation(rep, (IMP)FSReplacementReplaceItem);
            FSLog(@"hooked replaceCurrentItem");
        }
    }

    // 播完
    [[NSNotificationCenter defaultCenter] addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                                                     object:nil
                                                      queue:[NSOperationQueue mainQueue]
                                                 usingBlock:^(NSNotification *note) {
        if ([note.object isKindOfClass:[AVPlayerItem class]]) {
            FSHandlePlaybackEnded((AVPlayerItem *)note.object);
        }
    }];

    // 延迟再扫一遍子类（有些类懒加载）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        int again = FSSwizzleAVPlayerSubclasses();
        FSLog(@"rescan swizzled %d more", again);
        [[FSFloatBall shared] start];
    });

    // 定时器
    [NSTimer scheduledTimerWithTimeInterval:kTickInterval
                                     target:[FSFloatBall shared]
                                   selector:@selector(tickProxy)
                                   userInfo:nil
                                    repeats:YES];
}

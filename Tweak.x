//
//  Tweak.x  —  FinderSpeed
//  微信视频号：悬浮球循环切倍率 + 强制倍速 + 播完自动下一条
//
//  针对实测发现的问题：
//  1. 球窗口用全屏 window + 按钮定位，避免「点不到球」的坐标错位。
//  2. 微信视频号自带「倍速」按钮，rate 由微信控制。
//     因此补 hook setRate:time:atHostTime:（微信可能走这个新 API）。
//  3. 加 KVO 监听 rate，一旦掉回 1.0 立刻纠偏（带重入保护）。
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <CoreMedia/CoreMedia.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>
#import <string.h>

#pragma mark - 配置

static const BOOL kScopeAllVideos = YES;
static const BOOL kEnableAutoNext = YES;
static const double kAutoNextDelay = 0.35;
static const BOOL kVerboseLog = YES;
static const double kTickInterval = 0.5;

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
static IMP gOrigSetRateTime = NULL;

static BOOL gApplyingRate = NO;
static float gTargetRate = 1.75f;

// 前置声明
static void FSReplacementSetRate(AVPlayer *self, SEL _cmd, float rate);
static void FSReplacementPlay(AVPlayer *self, SEL _cmd);
static void FSReplacementPlayImmediately(AVPlayer *self, SEL _cmd, float rate);
static void FSReplacementReplaceItem(AVPlayer *self, SEL _cmd, AVPlayerItem *item);
static void FSTick(void);
static void FSForceRate(AVPlayer *p, const char *why);
static void FSScanPlayerLayers(void);
static void FSDumpClassNames(void);
static void FSDumpViewTree(void);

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

#pragma mark - 倍速应用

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
    if (cur <= 0.01f) return;
    if (fabsf(cur - gTargetRate) < 0.01f) return;
    if (!kScopeAllVideos && !FSIsFinderPlayer(p)) return;

    IMP orig = FSOrigSetRateFor(p);
    if (!orig) return;

    FSLog(@"force(%s) %.2f -> %.2f", why, cur, gTargetRate);
    gApplyingRate = YES;
    ((void (*)(id, SEL, float))orig)(p, @selector(setRate:), gTargetRate);
    gApplyingRate = NO;
}

static void FSForceRateAll(const char *why) {
    NSArray *snap = gPlayers.allObjects;
    for (AVPlayer *p in snap) {
        FSForceRate(p, why);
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
    FSLog(@"ended: finder=%d", FSURLIsFinder(u));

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

/// 只让球本身接收触摸，其余区域一律穿透给下层（防止拦截微信的触摸）
@interface FSBallWindow : UIWindow
@property (nonatomic, weak) UIView *hitView;
@end

@implementation FSBallWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    if (v == self || v == self.rootViewController.view) return nil;   // 穿透
    if (self.hitView) {
        CGPoint p = [self.hitView convertPoint:point fromView:self];
        if (![self.hitView pointInside:p withEvent:event]) return nil;
    }
    return v;
}
@end

@implementation FSFloatBall {
    FSBallWindow *_window;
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

    CGRect bounds = scene.coordinateSpace.bounds;

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    CGFloat x = [ud objectForKey:kPrefX] ? [ud doubleForKey:kPrefX] : bounds.size.width - 70.0;
    CGFloat y = [ud objectForKey:kPrefY] ? [ud doubleForKey:kPrefY] : 180.0;
    const CGFloat d = 54.0;

    // 关键：窗口必须只有球那么大。
    // 之前用全屏 window 会拦截整个屏幕的触摸，导致微信点不动。
    _window = [[FSBallWindow alloc] initWithWindowScene:scene];
    _window.frame = CGRectMake(x, y, d, d);
    _window.windowLevel = UIWindowLevelAlert + 100;
    _window.backgroundColor = [UIColor clearColor];
    _window.rootViewController = [UIViewController new];
    _window.rootViewController.view.frame = _window.bounds;
    _window.rootViewController.view.backgroundColor = [UIColor clearColor];
    _window.hidden = YES;

    _ball = [UIButton buttonWithType:UIButtonTypeCustom];
    _ball.frame = _window.bounds;
    _ball.layer.cornerRadius = d / 2.0;
    _ball.layer.borderWidth = 1.0;
    _ball.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.45].CGColor;
    _ball.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.7];
    _ball.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    [_ball setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _ball.exclusiveTouch = YES;
    [_ball addTarget:self action:@selector(onTap) forControlEvents:UIControlEventTouchUpInside];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [_ball addGestureRecognizer:pan];

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLongPress:)];
    lp.minimumPressDuration = 0.8;
    [_ball addGestureRecognizer:lp];

    [_window.rootViewController.view addSubview:_ball];
    _window.hitView = _ball;
    [self refreshTitle];
    FSLog(@"ball: ready at (%.0f,%.0f) size=%.0f screen=%.0fx%.0f", x, y, d, bounds.size.width, bounds.size.height);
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
    CGPoint t = [g translationInView:_window];
    CGRect f = _window.frame;
    f.origin.x += t.x;
    f.origin.y += t.y;
    _window.frame = f;
    [g setTranslation:CGPointZero inView:_window];

    if (g.state == UIGestureRecognizerStateEnded) {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setDouble:f.origin.x forKey:kPrefX];
        [ud setDouble:f.origin.y forKey:kPrefY];
        [ud synchronize];
        FSLog(@"ball moved to (%.0f,%.0f)", f.origin.x, f.origin.y);
    }
}

- (void)onTap {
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
    FSLog(@"==== TAP -> %.2f  players=%lu ====", gTargetRate, (unsigned long)gPlayers.allObjects.count);

    FSForceRateAll("tap");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        FSForceRateAll("tap-retry");
    });

    UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [gen impactOccurred];
}

- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;

    NSArray *snap = gPlayers.allObjects;
    FSLog(@"==== DIAG ====");
    FSLog(@"target=%.2f players=%lu swizzled=%@", gTargetRate,
          (unsigned long)snap.count, gOrigSetRateMap.allKeys);
    for (AVPlayer *p in snap) {
        NSString *u = FSPlayerURL(p);
        if (u.length > 90) u = [u substringToIndex:90];
        FSLog(@"  cls=%@ rate=%.2f finder=%d url=%@",
              NSStringFromClass(object_getClass(p)), p.rate, FSURLIsFinder(u), u);
    }

    // 全量诊断：类名 + 视图树
    FSDumpClassNames();
    FSDumpViewTree();

    NSString *msg = [NSString stringWithFormat:@"players=%lu\nswizzled=%lu\n已输出类名/视图树到 Console",
                     (unsigned long)snap.count, (unsigned long)gOrigSetRateMap.count];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"FinderSpeed 诊断"
                                                               message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self present:ac];
}

- (UIViewController *)topController {
    UIViewController *top = nil;
    for (UIWindow *w in FSAllWindows()) {
        if (w == _window) continue;
        UIViewController *vc = w.rootViewController;
        while (vc.presentedViewController) vc = vc.presentedViewController;
        if (vc) top = vc;
    }
    if (!top) top = _window.rootViewController;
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

    if (!gApplyingRate && rate > 0.01f && rate <= 1.001f) {
        if (kScopeAllVideos || FSIsFinderPlayer(self)) rate = gTargetRate;
    }

    IMP orig = FSOrigSetRateFor(self);
    if (orig) ((void (*)(id, SEL, float))orig)(self, _cmd, rate);
}

/// 微信可能走这个新 API：-setRate:time:atHostTime:
static void FSReplacementSetRateTime(AVPlayer *self, SEL _cmd, float rate, CMTime time, CMTime hostTime) {
    if (gPlayers && self) [gPlayers addObject:self];

    FSLog(@"setRate:time:atHostTime: %.3f", rate);

    if (!gApplyingRate && rate > 0.01f && rate <= 1.001f) {
        if (kScopeAllVideos || FSIsFinderPlayer(self)) rate = gTargetRate;
    }

    if (gOrigSetRateTime) {
        ((void (*)(id, SEL, float, CMTime, CMTime))gOrigSetRateTime)(self, _cmd, rate, time, hostTime);
    }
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
    if (!gApplyingRate && rate > 0.01f && rate <= 1.001f) {
        if (kScopeAllVideos || FSIsFinderPlayer(self)) rate = gTargetRate;
    }
    ((void (*)(id, SEL, float))gOrigPlayImmediately)(self, _cmd, rate);
}

static void FSReplacementReplaceItem(AVPlayer *self, SEL _cmd, AVPlayerItem *item) {
    ((void (*)(id, SEL, id))gOrigReplaceItem)(self, _cmd, item);
    if (gPlayers && self) [gPlayers addObject:self];

    __weak AVPlayer *ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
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

static BOOL FSAnyVideoPlaying(void) {
    for (AVPlayer *p in gPlayers.allObjects) {
        if (p.rate > 0.01f) return YES;
    }
    return NO;
}

/// 诊断：枚举所有类名含关键字的类，输出到 syslog。
/// 用来定位微信视频号真实使用的播放器类。
static void FSDumpClassNames(void) {
    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * total);
    total = objc_getClassList(classes, total);

    const char *keys[] = {"Finder", "Player", "Video", "Media"};
    const int nkeys = 4;

    for (int k = 0; k < nkeys; k++) {
        FSLog(@"==== classes containing \"%s\" ====", keys[k]);
        int shown = 0;
        for (int i = 0; i < total && shown < 120; i++) {
            const char *nm = class_getName(classes[i]);
            if (!nm) continue;
            if (strstr(nm, keys[k]) == NULL) continue;
            FSLog(@"  CLS %s", nm);
            shown++;
        }
        FSLog(@"==== end \"%s\" (%d shown) ====", keys[k], shown);
    }
    free(classes);
}

/// 诊断：打印当前所有视图的类名（找播放器容器）
static void FSDumpViewTree(void) {
    NSMutableArray *all = [NSMutableArray array];
    for (UIWindow *w in FSAllWindows()) {
        if ([w isKindOfClass:[FSBallWindow class]]) continue;
        FSCollectViews(w, all, 0);
    }
    FSLog(@"==== view classes (%lu views) ====", (unsigned long)all.count);
    int shown = 0;
    for (UIView *v in all) {
        if (shown++ > 150) break;
        NSString *cls = NSStringFromClass([v class]);
        if ([cls containsString:@"Player"] || [cls containsString:@"Video"] ||
            [cls containsString:@"Finder"] || [cls containsString:@"MM"] ||
            [cls containsString:@"WC"]) {
            FSLog(@"  VIEW %@  frame=%@", cls, NSStringFromCGRect(v.frame));
        }
    }
    FSLog(@"==== end view tree ====");
}

static void FSTick(void) {
    FSScanPlayerLayers();
    FSForceRateAll("tick");
    BOOL show = FSInFinderContext() || FSAnyVideoPlaying();
    [[FSFloatBall shared] setBallVisible:show];
}

/// 从 AVPlayerLayer 反查 AVPlayer 并登记。
/// 微信视频号很可能用 AVPlayerLayer 直接渲染，不经过我们 hook 的方法。
static void FSScanPlayerLayers(void) {    NSMutableArray *all = [NSMutableArray array];
    for (UIWindow *w in FSAllWindows()) {
        if ([w isKindOfClass:[FSBallWindow class]]) continue;
        FSCollectViews(w, all, 0);
    }

    static int logged = 0;
    for (UIView *v in all) {
        CALayer *layer = v.layer;
        if ([layer isKindOfClass:[AVPlayerLayer class]]) {
            AVPlayer *p = ((AVPlayerLayer *)layer).player;
            if (p) {
                if (gPlayers) [gPlayers addObject:p];
                if (kVerboseLog && logged < 10) {
                    logged++;
                    FSLog(@"found via layer: %@ rate=%.2f", NSStringFromClass(object_getClass(p)), p.rate);
                }
            }
        }
        for (CALayer *sub in layer.sublayers) {
            if ([sub isKindOfClass:[AVPlayerLayer class]]) {
                AVPlayer *p = ((AVPlayerLayer *)sub).player;
                if (p) {
                    if (gPlayers) [gPlayers addObject:p];
                    if (kVerboseLog && logged < 10) {
                        logged++;
                        FSLog(@"found via sublayer: %@ rate=%.2f", NSStringFromClass(object_getClass(p)), p.rate);
                    }
                }
            }
        }
    }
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

    Method m = class_getInstanceMethod(avPlayer, @selector(setRate:));
    if (m) {
        IMP cur = method_getImplementation(m);
        if (cur != (IMP)FSReplacementSetRate) {
            gOrigSetRateRoot = cur;
            method_setImplementation(m, (IMP)FSReplacementSetRate);
            gOrigSetRateMap[@"AVPlayer"] = [NSValue valueWithPointer:cur];
            FSLog(@"hooked setRate:");
        }
    }

    SEL stSel = NSSelectorFromString(@"setRate:time:atHostTime:");
    Method st = class_getInstanceMethod(avPlayer, stSel);
    if (st) {
        IMP cur = method_getImplementation(st);
        if (cur != (IMP)FSReplacementSetRateTime) {
            gOrigSetRateTime = cur;
            method_setImplementation(st, (IMP)FSReplacementSetRateTime);
            FSLog(@"hooked setRate:time:atHostTime:");
        }
    }

    Method p = class_getInstanceMethod(avPlayer, @selector(play));
    if (p) {
        IMP cur = method_getImplementation(p);
        if (cur != (IMP)FSReplacementPlay) {
            gOrigPlay = cur;
            method_setImplementation(p, (IMP)FSReplacementPlay);
            FSLog(@"hooked play");
        }
    }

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

    Method rep = class_getInstanceMethod(avPlayer, @selector(replaceCurrentItemWithPlayerItem:));
    if (rep) {
        IMP cur = method_getImplementation(rep);
        if (cur != (IMP)FSReplacementReplaceItem) {
            gOrigReplaceItem = cur;
            method_setImplementation(rep, (IMP)FSReplacementReplaceItem);
            FSLog(@"hooked replaceCurrentItem");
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

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[FSFloatBall shared] start];
    });

    [NSTimer scheduledTimerWithTimeInterval:kTickInterval
                                     target:[FSFloatBall shared]
                                   selector:@selector(tickProxy)
                                   userInfo:nil
                                    repeats:YES];
}

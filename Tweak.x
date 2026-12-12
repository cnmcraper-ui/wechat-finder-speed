//
//  Tweak.x  —  FinderSpeed
//  微信视频号增强：
//  1. 进视频号默认 1.75x 播放（记忆上次选择的倍率）
//  2. 视频播完自动播下一条
//  3. 仅在视频号显示可拖动悬浮球，点击循环切换：1.25 → 1.5 → 1.75 → 2 → 3 → 1.25
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>
#import <string.h>

#pragma mark - 日志与配置

#define FSLog(fmt, ...) NSLog(@"[FinderSpeed] " fmt, ##__VA_ARGS__)

static NSString *const kPrefRate = @"FinderSpeed.rate";
static NSString *const kPrefX    = @"FinderSpeed.ballX";
static NSString *const kPrefY    = @"FinderSpeed.ballY";

static float gTargetRate = 1.75f;
static BOOL gApplyingRate = NO;
static NSTimeInterval gLastNativeAutoNextTime = 0;
static __weak UIView *gLastAppliedCell = nil;
static __weak UIView *gLastEndedCell = nil;
static NSTimeInterval gLastEndedTime = 0;

static NSTimeInterval FSNow(void) {
    return NSProcessInfo.processInfo.systemUptime;
}

static NSArray<NSNumber *> *FSRateOptions(void) {
    return @[@1.0f, @1.25f, @1.5f, @1.75f, @2.0f];
}

static NSString *FSRateLabel(float r) {
    if (fabsf(r - 1.0f) < 0.01f) return @"1x";
    if (fabsf(r - 2.0f) < 0.01f) return @"2x";
    if (fabsf(r - 1.5f) < 0.01f) return @"1.5x";
    return [NSString stringWithFormat:@"%.2fx", r];
}

#pragma mark - 基础视图/场景工具

static UIWindowScene *FSActiveWindowScene(void) {
    UIWindowScene *fallback = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        if (ws.activationState == UISceneActivationStateForegroundActive) return ws;
        if (!fallback) fallback = ws;
    }
    return fallback;
}

static NSArray<UIWindow *> *FSAllWindows(void) {
    NSMutableArray *out = [NSMutableArray array];
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) {
            if (w.isHidden) continue;
            [out addObject:w];
        }
    }
    return out;
}

static void FSCollectViews(UIView *root, NSMutableArray<UIView *> *acc, int depth) {
    if (!root || depth > 32) return;
    [acc addObject:root];
    for (UIView *sub in root.subviews) FSCollectViews(sub, acc, depth + 1);
}

static NSArray<UIView *> *FSAllViews(void) {
    NSMutableArray *all = [NSMutableArray array];
    for (UIWindow *w in FSAllWindows()) {
        if ([NSStringFromClass([w class]) containsString:@"FSBallWindow"]) continue;
        FSCollectViews(w, all, 0);
    }
    return all;
}

static BOOL FSIsVisibleView(UIView *v) {
    if (!v || v.isHidden || v.alpha < 0.01 || !v.window) return NO;
    CGRect f = v.frame;
    return f.size.width > 10 && f.size.height > 10;
}

static UIView *FSFindActiveFinderView(NSString *clsNamePart) {
    UIView *fallback = nil;
    CGPoint center = CGPointMake(195.0, 422.0);
    for (UIView *v in FSAllViews()) {
        NSString *cls = NSStringFromClass([v class]);
        if (![cls containsString:clsNamePart]) continue;
        if (!FSIsVisibleView(v)) continue;
        if (!fallback) fallback = v;
        CGRect r = [v convertRect:v.bounds toView:nil];
        if (CGRectContainsPoint(r, center)) return v;
    }
    return fallback;
}

static BOOL FSIsInFinder(void) {
    if (FSFindActiveFinderView(@"WCFinderFeedVideoCollectionViewCell")) return YES;
    if (FSFindActiveFinderView(@"WCFinderFullNewMultiMediaView")) return YES;
    if (FSFindActiveFinderView(@"WCFinderFullMultiMediaView")) return YES;
    return NO;
}

#pragma mark - 播放器方法/编码探测（一次性诊断）

static void FSDumpClassMethodsWithTypes(const char *clsName, BOOL allMethods) {
    Class c = objc_getClass(clsName);
    if (!c) {
        FSLog(@"  [class missing: %s]", clsName);
        return;
    }
    unsigned int count = 0;
    Method *methods = class_copyMethodList(c, &count);
    FSLog(@"---- %s (%u methods) ----", clsName, count);
    int shown = 0;
    for (unsigned int i = 0; i < count && shown < 160; i++) {
        const char *nm = sel_getName(method_getName(methods[i]));
        const char *enc = method_getTypeEncoding(methods[i]);
        if (!nm) continue;
        if (allMethods ||
            strcasestr(nm, "rate") || strcasestr(nm, "speed") ||
            strcasestr(nm, "play") || strcasestr(nm, "loop") ||
            strcasestr(nm, "end")  || strcasestr(nm, "next") ||
            strcasestr(nm, "auto") || strcasestr(nm, "pause") ||
            strcasestr(nm, "stop") || strcasestr(nm, "time")) {
            FSLog(@"  M -%s  [%s]", nm, enc ? enc : "?");
            shown++;
        }
    }
    free(methods);
}

static void FSDumpPlayerStackOnce(void) {
    static BOOL dumped = NO;
    if (dumped) return;
    dumped = YES;
    FSLog(@"==== PLAYER STACK SIGNATURES ====");
    FSDumpClassMethodsWithTypes("WCPlayerView", NO);
    FSDumpClassMethodsWithTypes("WCCorePlayer", NO);
    FSDumpClassMethodsWithTypes("WCThumbPlayer", YES);
    FSDumpClassMethodsWithTypes("WCTPPlayer", YES);
    FSDumpClassMethodsWithTypes("TPPlayer", NO);
    FSDumpClassMethodsWithTypes("WCFinderPortraitProgressPanelView", NO);
    FSDumpClassMethodsWithTypes("WCFinderFeedVideoCollectionViewCell", NO);
    FSDumpClassMethodsWithTypes("WCFinderFullMultiMediaTableViewCell", NO);
    FSDumpClassMethodsWithTypes("WCFinderTLBaseViewController", NO);
    FSLog(@"==== END PLAYER STACK SIGNATURES ====");
}

#pragma mark - ABI 安全的倍速调用

static BOOL FSInvokeSetPlayRate(id target, float rate) {
    if (!target) return NO;
    SEL sel = @selector(setPlayRate:);
    Method m = class_getInstanceMethod(object_getClass(target), sel);
    if (!m || method_getNumberOfArguments(m) < 3) return NO;

    char argType[32] = {0};
    method_getArgumentType(m, 2, argType, sizeof(argType));
    if (argType[0] == 'f') {
        ((void (*)(id, SEL, float))objc_msgSend)(target, sel, rate);
        return YES;
    }
    if (argType[0] == 'd') {
        ((void (*)(id, SEL, double))objc_msgSend)(target, sel, (double)rate);
        return YES;
    }
    FSLog(@"setPlayRate: unexpected argType=%s on %@", argType, NSStringFromClass(object_getClass(target)));
    return NO;
}

static id FSFindResponderOrSuperview(UIView *start, NSString *clsMatch) {
    for (UIResponder *r = start; r; r = r.nextResponder) {
        if ([NSStringFromClass([r class]) containsString:clsMatch]) return r;
        if ([r isKindOfClass:[UIWindow class]]) break;
    }
    return nil;
}

static void FSApplyRateToCell(UIView *cell, const char *reason) {
    if (!cell) return;
    gApplyingRate = YES;
    BOOL okCell = FSInvokeSetPlayRate(cell, gTargetRate);
    id mmView = FSFindResponderOrSuperview(cell, @"WCFinderFullNewMultiMediaView");
    if (!mmView) mmView = FSFindResponderOrSuperview(cell, @"WCFinderFullMultiMediaView");
    id tableCell = FSFindResponderOrSuperview(cell, @"WCFinderFullMultiMediaTableViewCell");

    // 优先走 tableCell / mmView / cell（三者内部通常逐层透传到播放器）
    BOOL okTable = NO;
    BOOL okMM = NO;
    if (!okCell) {
        okTable = FSInvokeSetPlayRate(tableCell, gTargetRate);
        if (!okTable) okMM = FSInvokeSetPlayRate(mmView, gTargetRate);
    }
    gApplyingRate = NO;
    FSLog(@"apply(%s): rate=%.2f cell=%d table=%d mm=%d (%@)",
          reason, gTargetRate, okCell ? 1 : 0, okTable ? 1 : 0, okMM ? 1 : 0,
          NSStringFromClass([cell class]));
}

static void FSApplyRateNow(const char *reason) {
    UIView *cell = FSFindActiveFinderView(@"WCFinderFeedVideoCollectionViewCell");
    if (cell) {
        gLastAppliedCell = cell;
        FSApplyRateToCell(cell, reason);
        return;
    }
    UIView *mmView = FSFindActiveFinderView(@"WCFinderFullNewMultiMediaView");
    if (!mmView) mmView = FSFindActiveFinderView(@"WCFinderFullMultiMediaView");
    if (mmView) {
        gApplyingRate = YES;
        BOOL ok = FSInvokeSetPlayRate(mmView, gTargetRate);
        gApplyingRate = NO;
        FSLog(@"apply(%s): mmView=%.2f ok=%d", reason, gTargetRate, ok ? 1 : 0);
    } else {
        FSLog(@"apply(%s): no active Finder cell", reason);
    }
}

#pragma mark - 自动连播下一条

static BOOL FSTriggerNextVideoFallback(UIView *endedCell) {
    UIView *cur = endedCell ?: FSFindActiveFinderView(@"WCFinderFeedVideoCollectionViewCell");
    UITableViewCell *tbCell = nil;
    UITableView *tv = nil;
    for (UIView *v = cur; v; v = v.superview) {
        if (!tbCell && [v isKindOfClass:[UITableViewCell class]]) tbCell = (UITableViewCell *)v;
        if ([v isKindOfClass:[UITableView class]]) { tv = (UITableView *)v; break; }
    }
    if (tv && tbCell) {
        NSIndexPath *ip = [tv indexPathForCell:tbCell];
        if (ip) {
            NSInteger rows = [tv numberOfRowsInSection:ip.section];
            if (ip.row + 1 < rows) {
                NSIndexPath *nextIP = [NSIndexPath indexPathForRow:ip.row + 1 inSection:ip.section];
                FSLog(@"autoNext: tableView scroll row %ld -> %ld", (long)ip.row, (long)nextIP.row);
                [tv scrollToRowAtIndexPath:nextIP atScrollPosition:UITableViewScrollPositionTop animated:YES];
                return YES;
            }
        }
        CGFloat page = tv.bounds.size.height;
        if (page > 100 && tv.contentOffset.y + page < tv.contentSize.height + 10) {
            FSLog(@"autoNext: tableView offset %.0f -> %.0f", tv.contentOffset.y, tv.contentOffset.y + page);
            [tv setContentOffset:CGPointMake(tv.contentOffset.x, tv.contentOffset.y + page) animated:YES];
            return YES;
        }
    }
    FSLog(@"autoNext: fallback could not find next row");
    return NO;
}

static void FSScheduleAutoNextForCell(UIView *cell, const char *source) {
    NSTimeInterval now = FSNow();
    if (cell && cell == gLastEndedCell && (now - gLastEndedTime) < 1.2) {
        return; // 去重：onPlayToEnd 和 contentMediaDidEndPlay 可能同一次触发
    }
    gLastEndedCell = cell;
    gLastEndedTime = now;
    NSTimeInterval triggerAt = now;

    FSLog(@"ended(%s): scheduling auto-next check", source);
    __weak UIView *wCell = cell;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (gLastNativeAutoNextTime >= triggerAt - 0.1) {
            FSLog(@"autoNext: handled natively by WeChat");
            return;
        }
        UIView *c = wCell ?: FSFindActiveFinderView(@"WCFinderFeedVideoCollectionViewCell");
        FSTriggerNextVideoFallback(c);
    });
}

#pragma mark - Runtime Swizzle 工具与 Hook 实现

static IMP gOrigCellSetRate = NULL;
static IMP gOrigTableSetRate = NULL;
static IMP gOrigMMSetRate = NULL;
static IMP gOrigOnStartPlay = NULL;
static IMP gOrigOnPlayToEnd = NULL;
static IMP gOrigDidEndPlayVC = NULL;
static IMP gOrigIsAutoPlayOn = NULL;
static IMP gOrigTryAutoNextVoid = NULL;
static IMP gOrigTryAutoNextBool = NULL;

static float FSNormalizeIncomingRate(float r, const char *tag) {
    if (!gApplyingRate && r > 0.01f && r <= 1.01f && fabsf(gTargetRate - 1.0f) > 0.01f) {
        FSLog(@"hook(%s): override %.2f -> %.2f", tag, r, gTargetRate);
        return gTargetRate;
    }
    return r;
}

static void FSHookCellSetRateF(id self, SEL _cmd, float r) {
    r = FSNormalizeIncomingRate(r, "cell-f");
    if (gOrigCellSetRate) ((void (*)(id, SEL, float))gOrigCellSetRate)(self, _cmd, r);
}
static void FSHookCellSetRateD(id self, SEL _cmd, double r) {
    r = (double)FSNormalizeIncomingRate((float)r, "cell-d");
    if (gOrigCellSetRate) ((void (*)(id, SEL, double))gOrigCellSetRate)(self, _cmd, r);
}

static void FSHookTableSetRateF(id self, SEL _cmd, float r) {
    r = FSNormalizeIncomingRate(r, "table-f");
    if (gOrigTableSetRate) ((void (*)(id, SEL, float))gOrigTableSetRate)(self, _cmd, r);
}
static void FSHookTableSetRateD(id self, SEL _cmd, double r) {
    r = (double)FSNormalizeIncomingRate((float)r, "table-d");
    if (gOrigTableSetRate) ((void (*)(id, SEL, double))gOrigTableSetRate)(self, _cmd, r);
}

static void FSHookMMSetRateF(id self, SEL _cmd, float r) {
    r = FSNormalizeIncomingRate(r, "mm-f");
    if (gOrigMMSetRate) ((void (*)(id, SEL, float))gOrigMMSetRate)(self, _cmd, r);
}
static void FSHookMMSetRateD(id self, SEL _cmd, double r) {
    r = (double)FSNormalizeIncomingRate((float)r, "mm-d");
    if (gOrigMMSetRate) ((void (*)(id, SEL, double))gOrigMMSetRate)(self, _cmd, r);
}

static void FSHookOnStartPlay(id self, SEL _cmd, id playerView) {
    if (gOrigOnStartPlay) ((void (*)(id, SEL, id))gOrigOnStartPlay)(self, _cmd, playerView);
    if (![self isKindOfClass:[UIView class]]) return;
    UIView *cell = (UIView *)self;
    gLastAppliedCell = cell;
    FSApplyRateToCell(cell, "onStartPlay");
    __weak UIView *wCell = cell;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (wCell) FSApplyRateToCell(wCell, "onStartPlay-retry");
    });
}

static void FSHookOnPlayToEnd(id self, SEL _cmd) {
    if (gOrigOnPlayToEnd) ((void (*)(id, SEL))gOrigOnPlayToEnd)(self, _cmd);
    UIView *cell = [self isKindOfClass:[UIView class]] ? (UIView *)self : nil;
    FSScheduleAutoNextForCell(cell, "cell-onPlayToEnd");
}

static void FSHookDidEndPlayVC(id self, SEL _cmd, id mediaInfo, id contentVM, id report) {
    if (gOrigDidEndPlayVC) ((void (*)(id, SEL, id, id, id))gOrigDidEndPlayVC)(self, _cmd, mediaInfo, contentVM, report);
    FSScheduleAutoNextForCell(FSFindActiveFinderView(@"WCFinderFeedVideoCollectionViewCell"), "vc-contentMediaDidEndPlay");
}

static BOOL FSHookIsAutoPlaySwitchOn(id self, SEL _cmd) {
    if (gOrigIsAutoPlayOn) {
        (void)((BOOL (*)(id, SEL))gOrigIsAutoPlayOn)(self, _cmd);
    }
    return YES;
}

static void FSHookTryAutoNextVoid(id self, SEL _cmd, id contentVM) {
    gLastNativeAutoNextTime = FSNow();
    FSLog(@"native tryAutoPlayNextFeedAfterContentVM: called");
    if (gOrigTryAutoNextVoid) ((void (*)(id, SEL, id))gOrigTryAutoNextVoid)(self, _cmd, contentVM);
}

static BOOL FSHookTryAutoNextBool(id self, SEL _cmd, id contentVM) {
    gLastNativeAutoNextTime = FSNow();
    BOOL res = NO;
    if (gOrigTryAutoNextBool) res = ((BOOL (*)(id, SEL, id))gOrigTryAutoNextBool)(self, _cmd, contentVM);
    FSLog(@"native tryAutoPlayNextFeedAfterContentVM: -> %d", res ? 1 : 0);
    return res;
}

static BOOL FSSwizzleSetPlayRate(const char *clsName, IMP *outOrig, IMP hookF, IMP hookD) {
    Class c = objc_getClass(clsName);
    if (!c) return NO;
    Method m = class_getInstanceMethod(c, @selector(setPlayRate:));
    if (!m || method_getNumberOfArguments(m) != 3) return NO;
    char arg[32] = {0};
    method_getArgumentType(m, 2, arg, sizeof(arg));
    IMP target = NULL;
    if (arg[0] == 'f') target = hookF;
    else if (arg[0] == 'd') target = hookD;
    else {
        FSLog(@"skip hook %s setPlayRate: arg=%s", clsName, arg);
        return NO;
    }
    *outOrig = method_setImplementation(m, target);
    FSLog(@"hooked -[%s setPlayRate:] (%s)", clsName, arg);
    return YES;
}

static void FSInstallHooks(void) {
    FSSwizzleSetPlayRate("WCFinderFeedVideoCollectionViewCell", &gOrigCellSetRate, (IMP)FSHookCellSetRateF, (IMP)FSHookCellSetRateD);
    FSSwizzleSetPlayRate("WCFinderFullMultiMediaTableViewCell", &gOrigTableSetRate, (IMP)FSHookTableSetRateF, (IMP)FSHookTableSetRateD);
    FSSwizzleSetPlayRate("WCFinderFullNewMultiMediaView", &gOrigMMSetRate, (IMP)FSHookMMSetRateF, (IMP)FSHookMMSetRateD);

    Class cellCls = objc_getClass("WCFinderFeedVideoCollectionViewCell");
    if (cellCls) {
        Method mStart = class_getInstanceMethod(cellCls, @selector(onPlayerStartPlay:));
        if (mStart && method_getNumberOfArguments(mStart) == 3) {
            char a[16] = {0}; method_getArgumentType(mStart, 2, a, sizeof(a));
            if (a[0] == '@') {
                gOrigOnStartPlay = method_setImplementation(mStart, (IMP)FSHookOnStartPlay);
                FSLog(@"hooked -[WCFinderFeedVideoCollectionViewCell onPlayerStartPlay:]");
            }
        }
        Method mEnd = class_getInstanceMethod(cellCls, @selector(onPlayToEnd));
        if (mEnd && method_getNumberOfArguments(mEnd) == 2) {
            gOrigOnPlayToEnd = method_setImplementation(mEnd, (IMP)FSHookOnPlayToEnd);
            FSLog(@"hooked -[WCFinderFeedVideoCollectionViewCell onPlayToEnd]");
        }
    }

    Class machineVC = objc_getClass("WCFinderFullFeedMachineViewController");
    if (machineVC) {
        SEL sEnd = NSSelectorFromString(@"contentMediaDidEndPlay:contentVM:finderPlayerReport:");
        Method mVC = class_getInstanceMethod(machineVC, sEnd);
        if (mVC && method_getNumberOfArguments(mVC) == 5) {
            gOrigDidEndPlayVC = method_setImplementation(mVC, (IMP)FSHookDidEndPlayVC);
            FSLog(@"hooked -[WCFinderFullFeedMachineViewController contentMediaDidEndPlay:...]");
        }
    }

    Class tlBaseVC = objc_getClass("WCFinderTLBaseViewController");
    if (tlBaseVC) {
        Method mAuto = class_getInstanceMethod(tlBaseVC, @selector(isClickAutoPlaySwitchOn));
        if (mAuto && method_getNumberOfArguments(mAuto) == 2) {
            char r[16] = {0}; method_getReturnType(mAuto, r, sizeof(r));
            if (r[0] == 'B' || r[0] == 'c') {
                gOrigIsAutoPlayOn = method_setImplementation(mAuto, (IMP)FSHookIsAutoPlaySwitchOn);
                FSLog(@"hooked -[WCFinderTLBaseViewController isClickAutoPlaySwitchOn] (%s)", r);
            }
        }
        SEL sTry = NSSelectorFromString(@"tryAutoPlayNextFeedAfterContentVM:");
        Method mTry = class_getInstanceMethod(tlBaseVC, sTry);
        if (mTry && method_getNumberOfArguments(mTry) == 3) {
            char r[16] = {0}; method_getReturnType(mTry, r, sizeof(r));
            if (r[0] == 'v') {
                gOrigTryAutoNextVoid = method_setImplementation(mTry, (IMP)FSHookTryAutoNextVoid);
                FSLog(@"hooked tryAutoPlayNextFeedAfterContentVM: (void)");
            } else if (r[0] == 'B' || r[0] == 'c') {
                gOrigTryAutoNextBool = method_setImplementation(mTry, (IMP)FSHookTryAutoNextBool);
                FSLog(@"hooked tryAutoPlayNextFeedAfterContentVM: (BOOL)");
            }
        }
    }
}

#pragma mark - 悬浮球

@interface FSBallWindow : UIWindow
@property (nonatomic, weak) UIView *hitView;
@end

@implementation FSBallWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    if (v == self || v == self.rootViewController.view) return nil;
    if (self.hitView) {
        CGPoint p = [self.hitView convertPoint:point fromView:self];
        if (![self.hitView pointInside:p withEvent:event]) return nil;
    }
    return v;
}
@end

@interface FSFloatBall : NSObject
@property (nonatomic, strong) UIButton *ball;
+ (instancetype)shared;
- (void)start;
- (void)tickProxy;
@end

@implementation FSFloatBall {
    FSBallWindow *_window;
}

+ (instancetype)shared {
    static FSFloatBall *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [FSFloatBall new]; });
    return s;
}

- (void)refreshTitle {
    [_ball setTitle:FSRateLabel(gTargetRate) forState:UIControlStateNormal];
}

- (void)start {
    if (_window) return;
    UIWindowScene *scene = FSActiveWindowScene();
    if (!scene) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self start];
        });
        return;
    }

    CGRect b = scene.coordinateSpace.bounds;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    const CGFloat d = 54.0;
    CGFloat x = [ud objectForKey:kPrefX] ? [ud doubleForKey:kPrefX] : (b.size.width - 70.0);
    CGFloat y = [ud objectForKey:kPrefY] ? [ud doubleForKey:kPrefY] : 180.0;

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
    _ball.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.28].CGColor;
    _ball.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.28];
    _ball.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    [_ball setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.88] forState:UIControlStateNormal];
    _ball.exclusiveTouch = YES;
    [_ball addTarget:self action:@selector(onTap) forControlEvents:UIControlEventTouchUpInside];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [_ball addGestureRecognizer:pan];

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLong:)];
    lp.minimumPressDuration = 0.8;
    [_ball addGestureRecognizer:lp];

    [_window.rootViewController.view addSubview:_ball];
    _window.hitView = _ball;
    [self refreshTitle];
    FSLog(@"ball: ready at (%.0f,%.0f) size=%.0f screen=%.0fx%.0f", x, y, d, b.size.width, b.size.height);

    [NSTimer scheduledTimerWithTimeInterval:0.5
                                     target:self
                                   selector:@selector(tickProxy)
                                   userInfo:nil
                                    repeats:YES];
    [self tickProxy];
}

- (void)tickProxy {
    if (!_window) return;
    BOOL show = FSIsInFinder();
    if (_window.hidden == show) {
        _window.hidden = !show;
        FSLog(@"ball: %@", show ? @"show" : @"hide");
    }
    if (show) {
        UIView *curCell = FSFindActiveFinderView(@"WCFinderFeedVideoCollectionViewCell");
        if (curCell && curCell != gLastAppliedCell) {
            gLastAppliedCell = curCell;
            FSApplyRateToCell(curCell, "tick-new-cell");
            __weak UIView *wCell = curCell;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (wCell) FSApplyRateToCell(wCell, "tick-new-cell-retry");
            });
        }
    }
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
    }
}

- (void)onTap {
    NSArray<NSNumber *> *opts = FSRateOptions();
    NSUInteger idx = 0;
    for (NSUInteger i = 0; i < opts.count; i++) {
        if (fabsf(opts[i].floatValue - gTargetRate) < 0.01f) { idx = i; break; }
    }
    idx = (idx + 1) % opts.count;
    gTargetRate = opts[idx].floatValue;

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setFloat:gTargetRate forKey:kPrefRate];
    [ud synchronize];

    [self refreshTitle];
    FSLog(@"==== TAP -> %@ ====", FSRateLabel(gTargetRate));
    FSApplyRateNow("tap");

    UIImpactFeedbackGenerator *g = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [g impactOccurred];
}

- (void)onLong:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    FSLog(@"==== LONG PRESS DIAG ====");
    UIView *cell = FSFindActiveFinderView(@"WCFinderFeedVideoCollectionViewCell");
    FSLog(@"active cell=%@ rate=%.2f", cell ? NSStringFromClass([cell class]) : @"nil", gTargetRate);
    FSDumpPlayerStackOnce();
}

@end

#pragma mark - 安装

__attribute__((constructor))
static void FSInitialize(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:kPrefRate]) {
        float saved = [ud floatForKey:kPrefRate];
        BOOL valid = NO;
        for (NSNumber *opt in FSRateOptions()) {
            if (fabsf(opt.floatValue - saved) < 0.01f) { valid = YES; break; }
        }
        gTargetRate = valid ? saved : 1.75f;
    }
    FSLog(@"loaded. rate=%.2f", gTargetRate);

    FSInstallHooks();

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[FSFloatBall shared] start];
    });
}

//
//  Tweak.x  —  FinderSpeed (Full Diagnostic Probe v2)
//  微信视频号：定位真实播放器、倍速入口与翻页入口
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <math.h>
#import <string.h>

#pragma mark - 日志与配置

#define FSLog(fmt, ...) NSLog(@"[FinderSpeed] " fmt, ##__VA_ARGS__)

static NSString *const kPrefRate = @"FinderSpeed.rate";
static NSString *const kPrefX    = @"FinderSpeed.ballX";
static NSString *const kPrefY    = @"FinderSpeed.ballY";
static float gTargetRate = 1.75f;

#pragma mark - 基础工具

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

static BOOL FSIsFinderViewVisible(UIView *v) {
    if (!v || v.isHidden || v.alpha < 0.01 || !v.window) return NO;
    CGRect f = v.frame;
    return f.size.width > 10 && f.size.height > 10;
}

static BOOL FSIsInFinder(void) {
    for (UIView *v in FSAllViews()) {
        NSString *cls = NSStringFromClass([v class]);
        if (([cls containsString:@"WCFinderFeedVideoCollectionViewCell"] ||
             [cls containsString:@"WCFinderFullNewMultiMediaView"] ||
             [cls containsString:@"WCFinderFullMultiMediaView"]) &&
            FSIsFinderViewVisible(v)) {
            return YES;
        }
    }
    return NO;
}

#pragma mark - 探针工具

static BOOL FSShouldStopClass(Class c) {
    if (!c) return YES;
    return (c == [UIView class] ||
            c == [UIControl class] ||
            c == [UIButton class] ||
            c == [UICollectionViewCell class] ||
            c == [UICollectionView class] ||
            c == [UIScrollView class] ||
            c == [UIViewController class] ||
            c == [UIResponder class] ||
            c == [NSObject class]);
}

static BOOL FSIsPrimitiveFoundationClass(NSString *cls) {
    static NSSet *skip = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        skip = [NSSet setWithObjects:
                @"NSString", @"__NSCFConstantString", @"__NSCFString", @"NSTaggedPointerString",
                @"NSNumber", @"__NSCFNumber", @"NSValue", @"NSDate", @"NSURL", @"NSData",
                @"UIColor", @"UIDeviceRGBColor", @"UIFont", @"UIImage", @"NSIndexPath",
                @"CALayer", @"CAShapeLayer", @"CAGradientLayer", @"CATextLayer",
                nil];
    });
    if ([skip containsObject:cls]) return YES;
    if ([cls hasPrefix:@"__NSCF"] || [cls hasPrefix:@"NSConcrete"] || [cls hasPrefix:@"UIImage"]) return YES;
    return NO;
}

static BOOL FSIsInterestingIvarClass(NSString *cls) {
    const char *s = cls.UTF8String;
    if (!s) return NO;
    const char *keys[] = {
        "Player", "Play", "Video", "Media", "Render", "Decoder", "Engine",
        "Speed", "Rate", "Thumb", "TP", "TX", "WCPlayer", "Finder",
        "Wrap", "Core", "Kernel", "VM", "ViewModel", "Adapter", "Manager",
        "Controller", "Delegate", "Item", "Content", "Progress", "Panel"
    };
    for (int i = 0; i < (int)(sizeof(keys) / sizeof(keys[0])); i++) {
        if (strcasestr(s, keys[i]) != NULL) return YES;
    }
    return NO;
}

static BOOL FSIsInterestingPlayerClass(NSString *cls) {
    const char *s = cls.UTF8String;
    if (!s) return NO;
    const char *keys[] = {"Player", "TP", "TX", "WCPlayer", "Speed", "Rate", "PlayCore"};
    for (int i = 0; i < (int)(sizeof(keys) / sizeof(keys[0])); i++) {
        if (strcasestr(s, keys[i]) != NULL) return YES;
    }
    return NO;
}

static void FSDumpIvars(id obj, int depth, NSMutableSet<NSString *> *visitedPtrs,
                        NSMutableArray *discoveredObjs, int *budget) {
    if (!obj || depth > 3 || *budget <= 0) return;

    NSString *ptr = [NSString stringWithFormat:@"%p", obj];
    if ([visitedPtrs containsObject:ptr]) return;
    [visitedPtrs addObject:ptr];

    Class cls = object_getClass(obj);
    while (cls && !FSShouldStopClass(cls) && *budget > 0) {
        NSString *ownerName = NSStringFromClass(cls);
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(cls, &count);
        for (unsigned int i = 0; i < count && *budget > 0; i++) {
            const char *name = ivar_getName(ivars[i]);
            const char *type = ivar_getTypeEncoding(ivars[i]);
            ptrdiff_t offset = ivar_getOffset(ivars[i]);
            if (!name || !type || offset <= 0 || strcmp(name, "isa") == 0) continue;

            if (type[0] != '@') {
                if (depth <= 1 &&
                    (strcasestr(name, "rate") || strcasestr(name, "speed") ||
                     strcasestr(name, "play") || strcasestr(name, "loop") ||
                     strcasestr(name, "auto") || strcasestr(name, "duration"))) {
                    FSLog(@"  %*sSCALAR [%@] %s (%s)", depth * 2, "", ownerName, name, type);
                    (*budget)--;
                }
                continue;
            }

            @try {
                id val = object_getIvar(obj, ivars[i]);
                if (!val) continue;
                NSString *vcls = NSStringFromClass(object_getClass(val));

                if (depth == 0 || FSIsInterestingIvarClass(vcls)) {
                    FSLog(@"  %*sIVAR [%@] %s = %@ (%p)", depth * 2, "", ownerName, name, vcls, val);
                    (*budget)--;
                }

                if ([val isKindOfClass:[NSArray class]]) {
                    NSArray *arr = (NSArray *)val;
                    if (arr.count > 0 && depth <= 1) {
                        id first = arr.firstObject;
                        NSString *fcls = NSStringFromClass(object_getClass(first));
                        FSLog(@"  %*s  ARR[0/%lu] = %@", depth * 2, "", (unsigned long)arr.count, fcls);
                        if (FSIsInterestingIvarClass(fcls) && !FSIsPrimitiveFoundationClass(fcls)) {
                            [discoveredObjs addObject:first];
                            FSDumpIvars(first, depth + 1, visitedPtrs, discoveredObjs, budget);
                        }
                    }
                    continue;
                }

                if (FSIsPrimitiveFoundationClass(vcls)) continue;
                if (FSIsInterestingIvarClass(vcls)) {
                    [discoveredObjs addObject:val];
                    FSDumpIvars(val, depth + 1, visitedPtrs, discoveredObjs, budget);
                } else if (depth == 0) {
                    FSDumpIvars(val, depth + 1, visitedPtrs, discoveredObjs, budget);
                }
            } @catch (NSException *e) {
            }
        }
        free(ivars);
        cls = class_getSuperclass(cls);
    }
}

static BOOL FSMethodMatchesFilter(const char *nm) {
    const char *keys[] = {
        "rate", "speed", "play", "pause", "stop", "video", "next",
        "scroll", "end", "finish", "complete", "loop", "progress",
        "time", "duration", "seek", "fast", "slow", "btn", "tap", "click"
    };
    for (int i = 0; i < (int)(sizeof(keys) / sizeof(keys[0])); i++) {
        if (strcasestr(nm, keys[i]) != NULL) return YES;
    }
    return NO;
}

static void FSDumpMethods(Class rootCls, BOOL dumpAll, NSMutableSet<NSString *> *dumpedClasses) {
    Class c = rootCls;
    while (c && !FSShouldStopClass(c)) {
        NSString *cname = NSStringFromClass(c);
        if ([dumpedClasses containsObject:cname]) {
            c = class_getSuperclass(c);
            continue;
        }
        [dumpedClasses addObject:cname];

        unsigned int mcount = 0;
        Method *methods = class_copyMethodList(c, &mcount);
        FSLog(@"---- methods of %@ (%u, all=%d) ----", cname, mcount, dumpAll ? 1 : 0);
        int shown = 0;
        for (unsigned int i = 0; i < mcount; i++) {
            const char *nm = sel_getName(method_getName(methods[i]));
            if (!nm) continue;
            if (dumpAll || FSMethodMatchesFilter(nm)) {
                FSLog(@"  M -%s", nm);
                if (++shown >= 150) {
                    FSLog(@"  M ...(truncated at 150)");
                    break;
                }
            }
        }
        free(methods);
        c = class_getSuperclass(c);
    }
}

static void FSWalkView(UIView *v, int depth, int maxDepth, int *counter) {
    if (!v || depth > maxDepth || *counter > 120) return;
    (*counter)++;
    FSLog(@"  %*s%@ frame=%@ hid=%d", depth * 2, "",
          NSStringFromClass([v class]), NSStringFromCGRect(v.frame), v.isHidden ? 1 : 0);
    for (UIView *s in v.subviews) FSWalkView(s, depth + 1, maxDepth, counter);
}

static void FSDumpTargetClassesOnce(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;

    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)total);
    if (!classes) return;
    total = objc_getClassList(classes, total);

    FSLog(@"==== runtime player/speed classes (total=%d) ====", total);
    int shown = 0;
    for (int i = 0; i < total && shown < 200; i++) {
        const char *nm = class_getName(classes[i]);
        if (!nm) continue;
        BOOL hit = NO;
        if (strstr(nm, "WCPlayer") != NULL) hit = YES;
        else if (strstr(nm, "TPPlayer") != NULL || strstr(nm, "TPThumb") != NULL || strstr(nm, "TPVod") != NULL) hit = YES;
        else if (strstr(nm, "TXVod") != NULL || strstr(nm, "TXLive") != NULL || strstr(nm, "TXPlayer") != NULL) hit = YES;
        else if (strstr(nm, "WCFinder") != NULL &&
                 (strcasestr(nm, "Player") || strcasestr(nm, "Speed") || strcasestr(nm, "Rate") || strcasestr(nm, "Video"))) hit = YES;
        else if (strstr(nm, "WeChat.") != NULL &&
                 (strcasestr(nm, "Player") || strcasestr(nm, "Speed") || strcasestr(nm, "Rate") || strcasestr(nm, "Finder"))) hit = YES;
        else if (strcasestr(nm, "PlayRate") || strcasestr(nm, "PlaybackRate") || strcasestr(nm, "VideoSpeed")) hit = YES;

        if (hit) {
            FSLog(@"  CLS %s", nm);
            shown++;
        }
    }
    FSLog(@"==== end runtime classes (%d shown) ====", shown);
    free(classes);
}

static void FSDumpControlsAndGestures(void) {
    FSLog(@"==== Finder controls & gestures ====");
    NSArray<UIView *> *views = FSAllViews();
    int btnCount = 0;
    int gestCount = 0;
    UIControlEvents events[] = {
        UIControlEventTouchUpInside,
        UIControlEventTouchDown,
        UIControlEventValueChanged,
        UIControlEventPrimaryActionTriggered
    };

    for (UIView *v in views) {
        if ([v isKindOfClass:[UIControl class]] && btnCount < 80) {
            UIControl *ctl = (UIControl *)v;
            if (!ctl.window || ctl.frame.size.width < 1) continue;
            CGRect screenRect = [ctl convertRect:ctl.bounds toView:nil];
            if (screenRect.origin.y < -50 || screenRect.origin.y > 900) continue;

            NSString *title = nil;
            if ([ctl isKindOfClass:[UIButton class]]) {
                UIButton *b = (UIButton *)ctl;
                title = b.currentTitle ?: b.titleLabel.text;
            }
            NSMutableArray *acts = [NSMutableArray array];
            for (id tgt in ctl.allTargets) {
                for (int e = 0; e < 4; e++) {
                    NSArray<NSString *> *list = [ctl actionsForTarget:tgt forControlEvent:events[e]];
                    for (NSString *a in list) {
                        [acts addObject:[NSString stringWithFormat:@"%@->%@", NSStringFromClass(object_getClass(tgt)), a]];
                    }
                }
            }
            if (acts.count > 0 || title.length > 0 || ctl.accessibilityLabel.length > 0) {
                FSLog(@"  CTL %@ rect=%@ hid=%d title=%@ a11y=%@ acts=[%@]",
                      NSStringFromClass([ctl class]),
                      NSStringFromCGRect(screenRect),
                      ctl.isHidden ? 1 : 0,
                      title ?: @"",
                      ctl.accessibilityLabel ?: @"",
                      [acts componentsJoinedByString:@", "]);
                btnCount++;
            }
        }

        NSString *vcls = NSStringFromClass([v class]);
        if ([vcls containsString:@"WCFinder"] || [vcls containsString:@"Player"]) {
            for (UIGestureRecognizer *gr in v.gestureRecognizers) {
                if (gestCount >= 40) break;
                FSLog(@"  GR on %@: %@", vcls, gr);
                gestCount++;
            }
        }
    }
    FSLog(@"==== end controls (%d) & gestures (%d) ====", btnCount, gestCount);
}

static UIView *FSFindBestOnScreenCell(NSArray<UIView *> *views, NSString *clsMatch) {
    UIView *fallback = nil;
    CGPoint center = CGPointMake(195.0, 422.0);
    for (UIView *v in views) {
        NSString *cls = NSStringFromClass([v class]);
        if (![cls containsString:clsMatch]) continue;
        if (!fallback) fallback = v;
        if (!FSIsFinderViewVisible(v)) continue;
        CGRect r = [v convertRect:v.bounds toView:nil];
        if (CGRectContainsPoint(r, center)) return v;
    }
    return fallback;
}

static void FSRunFullProbe(const char *reason) {
    FSLog(@"================ PROBE START (%s) ================", reason);
    FSDumpTargetClassesOnce();

    NSArray<UIView *> *views = FSAllViews();
    UIView *cell = FSFindBestOnScreenCell(views, @"WCFinderFeedVideoCollectionViewCell");
    if (!cell) cell = FSFindBestOnScreenCell(views, @"WCFinderFullNewMultiMediaView");
    if (!cell) cell = FSFindBestOnScreenCell(views, @"WCFinderFullMultiMediaView");

    if (!cell) {
        FSLog(@"probe: no Finder cell/media view found (views=%lu)", (unsigned long)views.count);
        FSLog(@"================ PROBE END ================");
        return;
    }

    FSLog(@"TARGET CELL: %@ (%p) frame=%@", NSStringFromClass([cell class]), cell, NSStringFromCGRect(cell.frame));

    // 1. Responder chain -> VC
    UIViewController *vc = nil;
    FSLog(@"---- responder chain ----");
    for (UIResponder *r = cell; r; r = r.nextResponder) {
        FSLog(@"  R %@", NSStringFromClass([r class]));
        if (!vc && [r isKindOfClass:[UIViewController class]]) vc = (UIViewController *)r;
        if ([r isKindOfClass:[UIWindow class]]) break;
    }

    // 2. Collect extra hosts
    UIView *mmView = FSFindBestOnScreenCell(views, @"WCFinderFullNewMultiMediaView");
    if (!mmView) mmView = FSFindBestOnScreenCell(views, @"WCFinderFullMultiMediaView");
    UIView *collView = FSFindBestOnScreenCell(views, @"WCFinderFullMultiMediaCollectionView");
    UIView *progView = FSFindBestOnScreenCell(views, @"WCFinderPortraitProgressPanelView");

    // 3. Ivar dumps
    NSMutableSet<NSString *> *visitedPtrs = [NSMutableSet set];
    NSMutableArray *discoveredObjs = [NSMutableArray array];
    int budget = 360;

    FSLog(@"---- ivars of CELL %@ ----", NSStringFromClass([cell class]));
    FSDumpIvars(cell, 0, visitedPtrs, discoveredObjs, &budget);

    if (mmView && mmView != cell) {
        FSLog(@"---- ivars of MMVIEW %@ ----", NSStringFromClass([mmView class]));
        FSDumpIvars(mmView, 0, visitedPtrs, discoveredObjs, &budget);
    }
    if (vc) {
        FSLog(@"---- ivars of VC %@ ----", NSStringFromClass([vc class]));
        FSDumpIvars(vc, 0, visitedPtrs, discoveredObjs, &budget);
    }

    // 4. Methods of cell, mmView, collView, vc, and discovered player/VM objects
    NSMutableSet<NSString *> *dumpedClasses = [NSMutableSet set];
    FSDumpMethods(object_getClass(cell), NO, dumpedClasses);
    if (mmView) FSDumpMethods(object_getClass(mmView), NO, dumpedClasses);
    if (collView) FSDumpMethods(object_getClass(collView), NO, dumpedClasses);
    if (vc) FSDumpMethods(object_getClass(vc), NO, dumpedClasses);

    int extraShown = 0;
    for (id obj in discoveredObjs) {
        Class dc = object_getClass(obj);
        NSString *dname = NSStringFromClass(dc);
        if ([dumpedClasses containsObject:dname]) continue;
        BOOL isPlayer = FSIsInterestingPlayerClass(dname);
        if (isPlayer || [dname containsString:@"WCFinder"]) {
            FSDumpMethods(dc, isPlayer, dumpedClasses);
            if (++extraShown >= 14) break;
        }
    }

    // 5. Subviews
    FSLog(@"---- subviews of CELL ----");
    int counter = 0;
    FSWalkView(cell, 0, 5, &counter);
    if (progView) {
        FSLog(@"---- subviews of ProgressPanel ----");
        counter = 0;
        FSWalkView(progView, 0, 4, &counter);
    }

    // 6. Controls & Gestures
    FSDumpControlsAndGestures();

    FSLog(@"================ PROBE END ================");
}

#pragma mark - 悬浮球（不拦截触摸）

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
    BOOL _autoProbed;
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
    _ball.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.45].CGColor;
    _ball.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.72];
    _ball.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    [_ball setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [_ball setTitle:@"PROBE" forState:UIControlStateNormal];
    _ball.exclusiveTouch = YES;
    [_ball addTarget:self action:@selector(onTap) forControlEvents:UIControlEventTouchUpInside];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [_ball addGestureRecognizer:pan];

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLong:)];
    lp.minimumPressDuration = 0.8;
    [_ball addGestureRecognizer:lp];

    [_window.rootViewController.view addSubview:_ball];
    _window.hitView = _ball;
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
    if (show && !_autoProbed) {
        _autoProbed = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            FSRunFullProbe("auto");
        });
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
    [_ball setTitle:@"..." forState:UIControlStateNormal];
    FSRunFullProbe("tap");
    [_ball setTitle:@"OK" forState:UIControlStateNormal];
    __weak FSFloatBall *ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [ws.ball setTitle:@"PROBE" forState:UIControlStateNormal];
    });
    UIImpactFeedbackGenerator *g = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [g impactOccurred];
}

- (void)onLong:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    FSRunFullProbe("long");
}

@end

#pragma mark - 安装

__attribute__((constructor))
static void FSInitialize(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:kPrefRate]) gTargetRate = [ud floatForKey:kPrefRate];
    FSLog(@"loaded. rate=%.2f", gTargetRate);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[FSFloatBall shared] start];
    });
}

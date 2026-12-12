//
//  Tweak.x  —  FinderSpeed
//  微信视频号：悬浮球切倍率 + 播完自动下一条
//
//  基于实测的类名链（不是猜的）：
//    WCFinderFullMultiMediaView
//      └ WCFinderFullMultiMediaCollectionView
//          └ WCFinderFeedVideoCollectionViewCell  ← 播放器宿主
//              └ WCFinderPlayerLoadingView
//
//  核心思路：
//  1. 从 WCFinderFeedVideoCollectionViewCell 实例出发，
//     递归 dump 它的所有 ivar 和子视图，找到真正的播放器对象。
//  2. 播放器很可能不是 AVPlayer，而是微信自研的播放内核。
//     先把它找出来，再决定怎么设 rate。
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>
#import <string.h>

#pragma mark - 配置

static const BOOL kVerboseLog = YES;
#define FSLog(fmt, ...) do { if (kVerboseLog) NSLog(@"[FinderSpeed] " fmt, ##__VA_ARGS__); } while (0)

static NSString *const kPrefRate = @"FinderSpeed.rate";
static float gTargetRate = 1.75f;

#pragma mark - 基础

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

static void FSCollectViews(UIView *root, NSMutableArray<UIView *> *acc, int depth) {
    if (!root || depth > 30) return;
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

#pragma mark - 播放器探测

/// 递归 dump 一个对象的 ivar，找播放器
static void FSDumpIvars(id obj, int depth, NSMutableSet *visited) {
    if (!obj || depth > 4) return;
    NSString *cls = NSStringFromClass(object_getClass(obj));
    if ([visited containsObject:cls]) return;
    [visited addObject:cls];

    unsigned int count = 0;
    Ivar *ivars = class_copyIvarList(object_getClass(obj), &count);
    for (unsigned int i = 0; i < count; i++) {
        const char *name = ivar_getName(ivars[i]);
        const char *type = ivar_getTypeEncoding(ivars[i]);
        if (!name) continue;

        // 只看对象类型
        if (type && type[0] == '@') {
            @try {
                id val = object_getIvar(obj, ivars[i]);
                if (!val) continue;
                NSString *vcls = NSStringFromClass(object_getClass(val));
                // 只打印像播放器的
                if ([vcls containsString:@"Player"] || [vcls containsString:@"Video"] ||
                    [vcls containsString:@"Media"] || [vcls containsString:@"Render"] ||
                    [vcls containsString:@"Decoder"] || [vcls containsString:@"Engine"]) {
                    FSLog(@"    IVAR %s = %@", name, vcls);
                    FSDumpIvars(val, depth + 1, visited);
                }
            } @catch (NSException *e) {
                // 忽略
            }
        }
    }
    free(ivars);
}

/// 递归打印视图树（C 函数，避免 block 自引用）
static void FSWalkView(UIView *v, int depth, int *counter) {
    if (!v || depth > 3 || *counter > 60) return;
    (*counter)++;
    FSLog(@"    %*s%@  %@", depth * 2, "", NSStringFromClass([v class]), NSStringFromCGRect(v.frame));
    for (UIView *s in v.subviews) FSWalkView(s, depth + 1, counter);
}

/// 找到视频号播放器 cell，dump 它
static void FSProbeFinderCell(void) {
    NSArray *views = FSAllViews();

    // 优先找 cell
    UIView *target = nil;
    for (UIView *v in views) {
        NSString *cls = NSStringFromClass([v class]);
        if ([cls containsString:@"WCFinderFeedVideoCollectionViewCell"]) {
            target = v;
            break;
        }
    }
    if (!target) {
        for (UIView *v in views) {
            NSString *cls = NSStringFromClass([v class]);
            if ([cls containsString:@"WCFinder"] && [cls containsString:@"Video"]) {
                target = v;
                break;
            }
        }
    }

    if (!target) {
        FSLog(@"probe: 没找到 WCFinderFeedVideoCollectionViewCell");
        return;
    }

    FSLog(@"==== PROBE CELL %@ ====", NSStringFromClass([target class]));

    // 1. dump ivar
    NSMutableSet *visited = [NSMutableSet set];
    FSDumpIvars(target, 0, visited);

    // 2. 列出该类的全部方法（找 rate/speed/play 相关）
    Class c = [target class];
    while (c && c != [UIView class] && c != [NSObject class]) {
        unsigned int mcount = 0;
        Method *methods = class_copyMethodList(c, &mcount);
        FSLog(@"---- methods of %@ (%u) ----", NSStringFromClass(c), mcount);
        for (unsigned int i = 0; i < mcount; i++) {
            const char *nm = sel_getName(method_getName(methods[i]));
            if (!nm) continue;
            if (strstr(nm, "rate") || strstr(nm, "Rate") ||
                strstr(nm, "speed") || strstr(nm, "Speed") ||
                strstr(nm, "play") || strstr(nm, "Play") ||
                strstr(nm, "video") || strstr(nm, "Video")) {
                FSLog(@"    M -%s", nm);
            }
        }
        free(methods);
        c = class_getSuperclass(c);
    }

    // 3. dump 子视图树（只打印 3 层）
    FSLog(@"---- subviews ----");
    int counter = 0;
    FSWalkView(target, 0, &counter);

    FSLog(@"==== END PROBE ====");
}

#pragma mark - 悬浮球

@interface FSFloatBall : NSObject
+ (instancetype)shared;
- (void)start;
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
    UIWindowScene *scene = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]] &&
            s.activationState == UISceneActivationStateForegroundActive) {
            scene = (UIWindowScene *)s; break;
        }
    }
    if (!scene) return;

    CGRect b = scene.coordinateSpace.bounds;
    const CGFloat d = 54.0;
    CGFloat x = b.size.width - 90.0;
    CGFloat y = 200.0;

    _window = [[UIWindow alloc] initWithWindowScene:scene];
    _window.frame = CGRectMake(x, y, d, d);
    _window.windowLevel = UIWindowLevelAlert + 100;
    _window.backgroundColor = [UIColor clearColor];
    _window.rootViewController = [UIViewController new];
    _window.rootViewController.view.backgroundColor = [UIColor clearColor];
    _window.hidden = YES;

    _ball = [UIButton buttonWithType:UIButtonTypeCustom];
    _ball.frame = _window.bounds;
    _ball.layer.cornerRadius = d / 2;
    _ball.backgroundColor = [UIColor colorWithWhite:0 alpha:0.72];
    _ball.titleLabel.font = [UIFont boldSystemFontOfSize:13];
    [_ball setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [_ball setTitle:@"1.75x" forState:UIControlStateNormal];
    [_ball addTarget:self action:@selector(onTap) forControlEvents:UIControlEventTouchUpInside];

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLong:)];
    lp.minimumPressDuration = 0.8;
    [_ball addGestureRecognizer:lp];

    [_window.rootViewController.view addSubview:_ball];
    FSLog(@"ball: ready at (%.0f,%.0f)", x, y);
}

- (void)onTap {
    FSLog(@"==== TAP ====");
    FSProbeFinderCell();
    UIImpactFeedbackGenerator *g = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [g impactOccurred];
}

- (void)onLong:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    FSLog(@"==== LONG PRESS ====");
    FSProbeFinderCell();
}

@end

#pragma mark - 安装

__attribute__((constructor))
static void FSInitialize(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:kPrefRate]) gTargetRate = [ud floatForKey:kPrefRate];
    FSLog(@"loaded. rate=%.2f", gTargetRate);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[FSFloatBall shared] start];
    });
}

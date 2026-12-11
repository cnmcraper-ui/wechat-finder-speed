//
//  Tweak.x  —  FinderSpeed
//  微信视频号：默认 1.75x 倍速 + 播放完自动下一条
//
//  设计要点：
//  1. 纯 objc runtime swizzle，不依赖 CydiaSubstrate / Logos，
//     TrollFools / TrollStore 注入未越狱设备也能用。
//  2. 倍速和连播都由下面的编译期常量控制，不做设置面板。
//  3. 带 probe 日志，用来确认视频号播放器的真实类名、URL、以及下一条入口。
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>

#pragma mark - 配置

// 目标倍速
static const float kTargetRate = 1.75f;

// 作用范围：
//   YES = 微信内所有 AVPlayer 视频（视频号 / 朋友圈 / 聊天视频）统一倍速，最稳
//   NO  = 只在 URL 命中视频号特征时生效
static const BOOL kScopeAllVideos = YES;

// 播完自动下一条
static const BOOL kEnableAutoNext = YES;

// 自动连播延迟（秒）
static const double kAutoNextDelay = 0.35;

// 调试日志
static const BOOL kVerboseLog = YES;

#define FSLog(fmt, ...) do { if (kVerboseLog) NSLog(@"[FinderSpeed] " fmt, ##__VA_ARGS__); } while (0)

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
    if (out.count == 0) {
        for (UIWindow *w in UIApplication.sharedApplication.windows) {
            if (!w.isHidden) [out addObject:w];
        }
    }
    return out;
}

static UIWindow *FSKeyWindow(void) {
    for (UIWindow *w in FSAllWindows()) {
        if (w.isKeyWindow) return w;
    }
    return FSAllWindows().firstObject;
}

/// 类名是否像视频号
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

#pragma mark - 视图树：找承载 AVPlayerLayer 的视图 / 分页滚动视图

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

/// 找所有承载播放器画面的视图
static NSArray<UIView *> *FSPlayerHostViews(void) {
    NSMutableArray *views = [NSMutableArray array];
    for (UIWindow *w in FSAllWindows()) {
        NSMutableArray *all = [NSMutableArray array];
        FSCollectViews(w, all, 0);
        for (UIView *v in all) {
            if (FSLayerHasPlayerLayer(v.layer, 0)) {
                [views addObject:v];
            }
        }
    }
    return views;
}

/// 找竖向分页滚动视图（视频号全屏播放常驻在分页 scrollView 里）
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
        // 更偏向包含播放器画面的那个
        if (FSLayerHasPlayerLayer(sv.layer, 0)) return sv;
        if (!best) best = sv;
    }
    return best;
}

#pragma mark - 自动下一条

static NSArray<NSString *> *FSNextSelectors(void) {
    static NSArray *arr;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        arr = @[
            @"playNextVideo",
            @"playNextFeed",
            @"playNext",
            @"nextVideo",
            @"goToNextVideo",
            @"showNextVideo",
            @"scrollToNextVideo",
            @"scrollToNextItem",
        ];
    });
    return arr;
}

static NSArray<NSString *> *FSFinderControllerClasses(void) {
    static NSArray *arr;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        arr = @[
            @"WCFinderFeedPlayerViewController",
            @"WCFinderFullScreenPlayerViewController",
            @"WCFinderProfilePlayerViewController",
            @"WCFinderVideoPlayerViewController",
            @"WCFinderFeedDetailViewController",
            @"WCFinderTimelineViewController",
            @"WCFinderFeedContentViewController",
        ];
    });
    return arr;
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

/// 从播放器宿主视图向上遍历响应者链，试 selector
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

/// 兜底：翻页
static BOOL FSPageToNext(void) {
    UIScrollView *sv = FSFindVerticalPagingScrollView();
    if (!sv) {
        FSLog(@"next: 未找到竖向分页 scrollView");
        return NO;
    }
    CGFloat page = sv.bounds.size.height;
    CGFloat target = sv.contentOffset.y + page;
    if (target + page > sv.contentSize.height + 1.0) {
        FSLog(@"next: 已经是最后一页 (offset=%.0f content=%.0f)",
              sv.contentOffset.y, sv.contentSize.height);
        return NO;
    }
    FSLog(@"next: 翻页 %.0f -> %.0f (page=%.0f)", sv.contentOffset.y, target, page);
    [sv setContentOffset:CGPointMake(sv.contentOffset.x, target) animated:YES];
    return YES;
}

static BOOL FSTriggerNextVideo(void) {
    // 1) 控制器树
    for (UIWindow *w in FSAllWindows()) {
        UIViewController *vc = FSSearchControllerTree(w.rootViewController, 0);
        if (vc) {
            FSLog(@"next: 命中控制器 %@", NSStringFromClass([vc class]));
            if (FSTrySelectorsOn(vc)) return YES;
            if (FSTryResponderChain(vc.view)) return YES;
        }
    }

    // 2) 播放器宿主视图的响应者链
    for (UIView *host in FSPlayerHostViews()) {
        if (FSTryResponderChain(host)) return YES;
    }

    // 3) 分页翻页
    if (FSPageToNext()) return YES;

    // 4) 报告已知候选类，方便下次补 selector
    FSLog(@"next: 全部失败。当前可见的 Finder 相关类：");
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
        FSLog(@"ended: 非视频号，跳过自动连播");
        return;
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAutoNextDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        FSLog(@"ended: 触发下一条");
        FSTriggerNextVideo();
    });
}

#pragma mark - Rate swizzle

static IMP gOrigSetRate = NULL;
static IMP gOrigPlay = NULL;
static IMP gOrigPlayImmediately = NULL;

static void FSApplyRate(AVPlayer *player) {
    if (!player || !gOrigSetRate) return;
    if (!kScopeAllVideos && !FSIsFinderPlayer(player)) return;
    if (player.rate == 0.0f) return;
    if (fabsf(player.rate - kTargetRate) < 0.01f) return;
    FSLog(@"apply rate %.2f -> %.2f", player.rate, kTargetRate);
    ((void (*)(id, SEL, float))gOrigSetRate)(player, @selector(setRate:), kTargetRate);
}

static void FSReplacementSetRate(AVPlayer *self, SEL _cmd, float rate) {
    if (!gOrigSetRate) return;

    static int logged = 0;
    if (kVerboseLog && logged < 20) {
        logged++;
        FSLog(@"setRate: %.3f  player=%p", rate, self);
    }

    // 只在 0 < rate <= 1 的「正常播放」调用上抬速：
    // 0 是暂停；>1 说明已经设过倍速，不再干预。
    if (rate > 0.01f && rate <= 1.001f) {
        if (kScopeAllVideos || FSIsFinderPlayer(self)) {
            rate = kTargetRate;
        }
    }

    ((void (*)(id, SEL, float))gOrigSetRate)(self, _cmd, rate);
}

static void FSReplacementPlay(AVPlayer *self, SEL _cmd) {
    if (!gOrigPlay) return;
    ((void (*)(id, SEL))gOrigPlay)(self, _cmd);

    if (kScopeAllVideos || FSIsFinderPlayer(self)) {
        __weak AVPlayer *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            FSApplyRate(weakSelf);
        });
    }
}

static void FSReplacementPlayImmediately(AVPlayer *self, SEL _cmd, float rate) {
    if (!gOrigPlayImmediately) return;
    if (rate > 0.01f && rate <= 1.001f) {
        if (kScopeAllVideos || FSIsFinderPlayer(self)) {
            rate = kTargetRate;
        }
    }
    ((void (*)(id, SEL, float))gOrigPlayImmediately)(self, _cmd, rate);
}

#pragma mark - 探针

static void FSDumpContextOnce(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;

    FSLog(@"probe: windows=%lu", (unsigned long)FSAllWindows().count);
    for (UIWindow *w in FSAllWindows()) {
        FSLog(@"probe: window %@  root=%@", NSStringFromClass([w class]),
              NSStringFromClass([w.rootViewController class]));
        __block int n = 0;
        __block void (^walk)(UIViewController *, int);
        walk = ^(UIViewController *c, int d) {
            if (!c || d > 3 || n > 40) return;
            n++;
            FSLog(@"probe: %*s%@", d * 2, "", NSStringFromClass([c class]));
            for (UIViewController *child in c.childViewControllers) walk(child, d + 1);
            if (c.presentedViewController) walk(c.presentedViewController, d + 1);
        };
        walk(w.rootViewController, 0);
    }
}

#pragma mark - 安装

__attribute__((constructor))
static void FSInitialize(void) {
    FSLog(@"loaded. rate=%.2f scopeAll=%d autoNext=%d",
          kTargetRate, kScopeAllVideos, kEnableAutoNext);

    Class avPlayer = NSClassFromString(@"AVPlayer");
    if (!avPlayer) {
        FSLog(@"AVPlayer 不存在，放弃");
        return;
    }

    // 幂等：重复注入时不要再套一层，否则 gOrig 指向自己 → 无限递归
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
    });
}

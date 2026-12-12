# 微信视频号倍速插件 — 项目交接文档

> 把本文档整段粘贴给另一个 AI，即可无缝接手。文档包含：目标、环境、已确认结论、失败教训、当前进度、下一步动作。

---

## 一、任务目标

给 iPhone 上的微信（8.0.75）做视频号增强，需求三条：

1. **进视频号默认按 1.75x 播放**
2. **视频播完自动播下一条**
3. **悬浮球**：只在视频号显示，点一下循环切倍率 `1.25 → 1.5 → 1.75 → 2 → 3 → 1.25`，球上实时显示当前倍率

---

## 二、环境

### 设备
- iPhone 12，iOS 15.4，UDID `00008101-0014785C3C28001E`
- **未越狱**，用 TrollStore + 「巨魔注入器」（TrollFools 4.4-257）注入 dylib

### 微信
- Bundle ID：`com.tencent.xin`
- 版本：`8.0.75`（`8.0.75.33`）
- App Bundle：`/private/var/containers/Bundle/Application/770500CC-4D45-4D60-890A-EC3EA2D7772D/WeChat.app`
- Data 容器：`/private/var/mobile/Containers/Data/Application/E6D2BC5F-7644-4534-B06D-084FA6033D3D`
- dylib 注入位置：`WeChat.app/Frameworks/FinderSpeed.dylib`

### 控制通道（Windows 本机）

**WebDriverAgent**
- 地址：`http://10.0.0.172:8100`（Wi-Fi）；USB 转发时用 `http://127.0.0.1:8100`
- 工具目录：`d:\项目\乱七八糟\ios-wda\`
- `iphone_ctl.py` 子命令：`status` / `screen` / `tree` / `tap x y` / `swipe x1 y1 x2 y2 [dur]` / `type "文本"` / `home` / `open <bundle_id>`
- 截图输出：`d:\项目\乱七八糟\ios-wda\live_screen.png`
- 屏幕逻辑尺寸：**390 × 844**
- 直接用 `facebook-wda`：`wda.Client('http://10.0.0.172:8100').session()`

**tidevice（关键能力）**
```bash
python -m tidevice list                      # 设备列表（network 连接）
python -m tidevice appinfo com.tencent.xin   # 拿 Container / Path
python -m tidevice fsync ls /Downloads       # AFC 文件浏览
python -m tidevice fsync push <本地> <设备路径>
python -m tidevice syslog                    # 实时日志
```

**syslog 捕获脚本**（已验证可用）
`d:\项目\乱七八糟\ios-wda\cap.py`：用 subprocess 跑 `tidevice syslog`，过滤含 `FinderSpeed` 的行，写入 `d:\项目\乱七八糟\ios-wda\syslog_fs.log`。

启动方式：
```powershell
$proc = Start-Process -FilePath "python" -ArgumentList "d:\项目\乱七八糟\ios-wda\cap.py" -WindowStyle Hidden -PassThru
```

### 构建流水线

- GitHub 仓库：`https://github.com/cnmcraper-ui/wechat-finder-speed`（公开）
- 账号：`cnmcraper-ui`，token 存在 Windows 凭据管理器，scopes = `gist, repo, workflow`
- 工作流：`.github/workflows/build.yml`，`runs-on: macos-latest`，装 Theos + ldid，`make` 后上传 artifact `FinderSpeed-dylib`
- 取产物：
```powershell
$out = "protocol=https`nhost=github.com`n`n" | git credential fill 2>&1
$tok=($out | Where-Object {$_ -match '^password='}) -replace '^password=',''
$h=@{Authorization="token $tok";'User-Agent'='dsh';'Accept'='application/vnd.github+json'}
# 列 run → 取 artifacts → 下载 zip → Expand-Archive
```
- 本地产物路径：`D:\FinderSpeed\FinderSpeed.dylib`

### Makefile（已验证）
```makefile
ARCHS = arm64 arm64e
TARGET := iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FinderSpeed
FinderSpeed_FILES = Tweak.x
FinderSpeed_CFLAGS = -fobjc-arc -O2
FinderSpeed_FRAMEWORKS = UIKit AVFoundation

include $(THEOS_MAKE_PATH)/tweak.mk
```

### FinderSpeed.plist
```xml
<key>Filter</key>
<dict>
  <key>Bundles</key>
  <array><string>com.tencent.xin</string></array>
</dict>
```

---

## 三、已确认的关键结论（务必先读，别重复踩坑）

### 结论 1：微信视频号**不使用 AVPlayer** ⚠️ 最重要

实测证据：

- 在视频号播放过程中长按悬浮球，诊断弹窗显示 **`players=0`**
- 五个 hook 全部挂载成功（日志有 `hooked setRate:` 等），但播放过程中**一条调用日志都没有**
- 遍历视图树找 `AVPlayerLayer`，**一个都没找到**

已 hook 且确认无效的方法：
```
-[AVPlayer setRate:]
-[AVPlayer setRate:time:atHostTime:]
-[AVPlayer play]
-[AVPlayer playImmediatelyAtRate:]
-[AVPlayer replaceCurrentItemWithPlayerItem:]
```

**任何基于 AVPlayer 的方案都不会生效。** 不要再往这个方向走。

### 结论 2：微信的 Swift 类带 `WeChat.` 前缀

从运行时类名 dump 拿到的真实类名：

```
WeChat.FinderLog
WeChat.FinderBulletVideoClock
WeChat.FinderInterestBottomVM
WeChat.FinderFavoriteCollectionListViewModel
WeChat.KaraFinderPostFeature
WeChat.MagicNativeFinderCardServiceConstants
WeChat.MMPinderLiveLog
```

所以 `NSClassFromString(@"WCFinderXXX")` **永远返回 nil**。前几版代码里那串候选类名（`WCFinderFeedPlayerViewController` 等）全部查不到。

### 结论 3：真正的播放器视图链（已实测）

视频号全屏播放时的视图树：

```
MMScrollView                                  390×844
└ WCFinderFullMultiMediaView
  └ WCFinderFullMultiMediaCollectionView
    └ WCFinderFeedVideoCollectionViewCell     390×750   ← 播放器宿主
      ├ WCFinderPageControl
      ├ WCFinderAnimationLoadingView
      ├ WCFinderPassThoughView
      ├ WeChat.FinderBulletCanvasView         390×168   （弹幕画布）
      ├ WCFinderPortraitProgressPanelView
      ├ WCFinderProgressSpritesView
      ├ WCFinderPhotoProgressBar
      └ WCFinderPlayerLoadingView                        ← 播放器相关
```

**注意：这些 ObjC 类名没有 `WeChat.` 前缀，可以正常 `NSClassFromString` 访问。**

`WCFinderFeedVideoCollectionViewCell` 是最可能的播放器持有者，是下一步的突破口。

### 结论 4：微信视频号**自带「倍速」按钮**

截图确认，播放界面时间旁边有一个「倍速」按钮（逻辑坐标约 `(207, 406)`）。

**这条极其重要**：说明微信内部有现成的 rate 控制入口。与其去改播放器内核，**hook 这个按钮的点击逻辑、或它调用的那个 setter，成功率更高**。

### 结论 5：现成插件都不满足需求

**WCPulse 1.5-8**（23 MB 完整包，SHA256 `36154948B8C5E498AA78328491A13D72271E9ADEADB50EA025F4B91F5BB1AC58`）

- 字符串被加密，但 selector 明文可读
- 倍速相关 selector 只有手势：`enableVideoSpeedGesture` / `handleLeftSpeedText` / `handleRightSpeedText` / `showWithSpeed:isLeftSide:`
- 中文说明：「在聊天播放视频时，长按屏幕左侧区域切换到 0.5 倍速，长按右侧区域切换到 2 倍速，松开恢复正常速度」
- **作用域是聊天视频（`WCPlayerView`），不是视频号**
- `WCPulseConfig` 63 个属性里**没有任何 rate/speed 字段** → 架构上不支持「默认倍速」
- 1.5-8 新增的视频号功能是：下载、存相册、长按菜单、隐藏入口，**没有倍速**

**锤子助手 `WeChatTweak(3).dylib`**（14.8 MB）
- `speedSlider` / `speedLabel` / `语速: %.1fx` 是**TTS 语音合成语速**，不是视频
- `PlaybackRate` 只出现在 FFmpeg 的 DASH MPD 字符串里
- 无视频号倍速功能

---

## 四、踩过的坑（不要重复）

### 坑 1：全屏悬浮球窗口会拦截所有触摸 ❌ 严重

早期版本把球的 `UIWindow` 设成全屏，结果**整个屏幕都点不动**，微信无法退出视频号、无法切下一条。

**正确做法**：
- 窗口 frame 只有球那么大（54×54）
- 或者用全屏窗口但重写 `hitTest:`，非球区域 `return nil` 穿透

### 坑 2：AFC 写不进「我的iPhone→下载→微信」

那个文件夹属于 `com.apple.FileProvider.LocalStorage`，**只有 Files App 进程能写**。

- `tidevice fsync push /Downloads/xxx` 推到的是 AFC 的 `/Downloads`，**和 Files App 的「下载」不是同一个目录**
- Files App 里搜不到 AFC 推过去的文件

**结论：dylib 必须用户手动放进去**（微信传文件 → 存储到「文件」→ 选目录 → 替换）。

### 坑 3：AFC 读不到 WeChat.app

未越狱，`fsync ls /private/var/containers/Bundle/Application/.../WeChat.app` 直接报错。

**结论：无法静态分析微信二进制，只能靠运行时反射 dump。**

### 坑 4：Theos 把 warning 当 error

三次编译失败原因：
1. `UIApplication.windows` 在 iOS 15 已弃用 → 改用 `UIWindowScene.windows`
2. 递归 block 自引用触发 `-Warc-retain-cycles` → 改成 C 递归函数
3. 函数定义了但没调用，触发 `-Wunused-function` → 删掉

### 坑 5：坐标换算

WDA 用**逻辑坐标（390×844）**，截图是 **1170×2532**（3x）。

球的实际位置以日志为准：
```
[FinderSpeed] ball: ready at (300,276) size=54 screen=390x844
```
→ 球中心 = `(300+27, 276+27)` = **`(327, 303)`**

不要从截图按比例反推，误差会导致点不中。

---

## 五、当前代码状态

**仓库**：`https://github.com/cnmcraper-ui/wechat-finder-speed`

**当前版本**：纯探针版，174,256 字节，SHA256 `6528E3F721E6D02E130F280F7050BBC8D4DBB7D91E972C168F5B87585A78DFDD`

**这一版做的事**（点球或长按球触发）：

1. 在视图树里找 `WCFinderFeedVideoCollectionViewCell`
2. 递归 dump 它的 ivar（4 层），只打印类名含 `Player` / `Video` / `Media` / `Render` / `Decoder` / `Engine` 的成员变量
3. 打印该类和父类里方法名含 `rate` / `speed` / `play` / `video` 的 selector
4. 打印 3 层子视图树

**核心探测代码**：

```objc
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
        if (!name || !type || type[0] != '@') continue;

        @try {
            id val = object_getIvar(obj, ivars[i]);
            if (!val) continue;
            NSString *vcls = NSStringFromClass(object_getClass(val));
            if ([vcls containsString:@"Player"] || [vcls containsString:@"Video"] ||
                [vcls containsString:@"Media"]  || [vcls containsString:@"Render"] ||
                [vcls containsString:@"Decoder"]|| [vcls containsString:@"Engine"]) {
                NSLog(@"[FinderSpeed]    IVAR %s = %@", name, vcls);
                FSDumpIvars(val, depth + 1, visited);
            }
        } @catch (NSException *e) {}
    }
    free(ivars);
}
```

---

## 六、下一步动作（接手后从这里继续）

### Step 1：装探针版，拿 ivar 清单

1. 把 `FinderSpeed.dylib`（174,256 字节）放进 `我的iPhone → 下载 → 微信`，用巨魔注入器注入微信，重启
2. 进视频号，让视频播起来
3. **点一下悬浮球**
4. 读 syslog：`d:\项目\乱七八糟\ios-wda\syslog_fs.log`，过滤 `[FinderSpeed]`

预期输出形如：
```
==== PROBE CELL WCFinderFeedVideoCollectionViewCell ====
    IVAR _player = XXXXPlayer
    IVAR _videoView = XXXXVideoView
---- methods of WCFinderFeedVideoCollectionViewCell (N) ----
    M -playVideo
    M -setPlayRate:
    M -videoDidPlay
---- subviews ----
```

### Step 2：根据拿到的类名写真正的 hook

三种可能的走向：

**A. ivar 里挖到播放器类**（最理想）
→ hook 该类的 rate setter，或直接对它调 `setRate:` / `setSpeed:`

**B. ivar 里没有**（播放器在单例里）
→ 继续 dump `WCFinderFullMultiMediaView` 的 ivar，或找 `MMServiceCenter` 里的播放器单例

**C. 播放器是 Swift 类**（`WeChat.XXX`）
→ 用 `NSClassFromString(@"WeChat.XXX")`，注意带前缀
→ Swift 方法 hook 需要用 `objc_getClass` + `class_getInstanceMethod`，且 Swift 方法可能不在 objc runtime 里，需要改走 `hook 按钮点击` 路线

### Step 3：备选路线 — hook 原生「倍速」按钮

如果播放器内部拿不到，改攻按钮：

1. 用 WDA 点一下原生「倍速」按钮（逻辑坐标约 `(207, 406)`），看弹出的选项
2. 从视图树找到那个按钮的 target/action
3. hook 它的 action 方法，或者在 `viewDidAppear` 时自动触发一次「1.75x」

**这条路线的好处**：微信自己的倍速功能一定是有效的，hook 它必然生效。

### Step 4：自动连播

已实现但未验证。当前逻辑：
- 监听 `AVPlayerItemDidPlayToEndTimeNotification`（**可能无效，因为不用 AVPlayer**）
- 三级降级：控制器 selector → 响应者链 → 竖向分页 scrollView 翻页

**需要改**：如果播放器不是 AVPlayer，这个通知不会触发。改成：
- hook `WCFinderFeedVideoCollectionViewCell` 的播放结束回调
- 或 hook `WCFinderFullMultiMediaCollectionView` 的滚动，播完自动 `setContentOffset` 翻页

---

## 七、给接手 AI 的提醒

1. **不要再写 AVPlayer hook**，`players=0` 已经证明无效，浪费了四轮
2. **类名一定要带 `WeChat.` 前缀试一遍**，Swift 类都在这个命名空间
3. **悬浮球窗口不能全屏**，会拦截微信所有触摸，用户会骂人
4. **dylib 只能用户手动放**，AFC 写不进 FileProvider 目录，不要承诺自动化
5. **坐标以日志为准**，不要从截图按比例算
6. **Theos 开 `-Werror`**，未使用函数、弃用 API、block 循环引用都会导致编译失败
7. 每次改完必须真编译验证，不能只做括号配平就说"能用"

---

## 八、验证清单

每版交付前确认：

- [ ] GitHub Actions 构建 `conclusion=success`
- [ ] 下载的 dylib 大小和 SHA256 与预期一致
- [ ] `tidevice syslog` 能看到 `[FinderSpeed] loaded. rate=x.xx`
- [ ] 所有预期 hook 都有 `hooked xxx` 日志
- [ ] 球出现后，微信其他区域**能正常点击**（重点验证，防触摸拦截）
- [ ] 球只在视频号显示，微信首页不显示

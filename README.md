# FinderSpeed

微信视频号增强：**默认 1.75x 倍速** + **播放完自动下一条**。

## 功能

| 功能 | 行为 |
|---|---|
| 默认倍速 | 视频开始播放时自动把 `AVPlayer.rate` 抬到 `1.75`；暂停(0)和用户手动改速(>1)不干预 |
| 自动连播 | `AVPlayerItemDidPlayToEndTimeNotification` 触发后 0.35s 尝试播放下一条 |

两个功能都由 `Tweak.x` 顶部的编译期常量控制，改完重新编译即可，没有运行时设置面板。

## 配置项

```objc
static const float  kTargetRate       = 1.75f;  // 目标倍速
static const BOOL   kScopeAllVideos   = YES;    // YES=微信内全部视频；NO=仅视频号
static const BOOL   kEnableAutoNext   = YES;    // 播完自动下一条
static const double kAutoNextDelay    = 0.35;   // 连播延迟（秒）
static const BOOL   kVerboseLog       = YES;    // 调试日志，稳定后可设 NO
```

**建议先用 `kScopeAllVideos = YES`**。视频号 CDN 域名会随版本变化，URL 判据未必命中；全局模式不依赖判据，最稳。

## 编译

本地需要 macOS + Xcode + Theos：

```bash
export THEOS=~/theos
make package
```

产物：`.theos/obj/FinderSpeed.dylib`

没有 Mac 就用 GitHub Actions：把本目录推到仓库，`build.yml` 会在 `macos-14` 上编译并把 `.dylib` 作为 artifact 上传。

## 注入

1. 取出 `FinderSpeed.dylib`
2. TrollFools / 锤子助手的插件列表 → 添加 dylib → 选中微信 → 启用
3. 杀进程重开微信

`Makefile` 里没有链接 `substrate`，因为全程用 `method_setImplementation`，不依赖 CydiaSubstrate 符号。TrollFools 的注入环境通常自带 Substrate 运行时，这样能少一个依赖。

## 验证

用 Xcode → Window → Devices and Simulators → Open Console，过滤 `FinderSpeed`。

启动后应看到：

```
[FinderSpeed] loaded. rate=1.75 scopeAll=1 autoNext=1
[FinderSpeed] hooked -[AVPlayer setRate:]
[FinderSpeed] hooked -[AVPlayer play]
[FinderSpeed] hooked -[AVPlayer playImmediatelyAtRate:]
[FinderSpeed] probe: window ... root=...
```

进视频号播一条，应看到：

```
[FinderSpeed] setRate: 1.000  player=0x...
[FinderSpeed] apply rate 1.00 -> 1.75
[FinderSpeed] url: https://finder.video.qq.com/...
```

播完应看到：

```
[FinderSpeed] ended: isFinder=1
[FinderSpeed] ended: 触发下一条
[FinderSpeed] next: -[WCFinderXXX playNextVideo]
```

### 自动连播没生效怎么办

`next:` 后面如果出现 `未命中任何下一条入口`，说明当前微信版本的下一条 selector 不在候选表里。把日志里 `next:   存在 WCFinderXXX` 的类名贴回来，按下面步骤补：

1. 用 `class-dump` 或 Frida 列出该类的全部方法
2. 找到名字像 `next` / `playNext` / `scrollTo` 的那个
3. 加进 `FSNextSelectors()` 数组
4. 重新编译

代码里已经准备了三级降级：控制器 selector → 播放器宿主视图的响应者链 → 竖向分页 scrollView 翻页。三级全失败才会打印诊断信息。

## 已知限制

- **音画同步**：`AVPlayer.rate` 高于 1.0 时音频可能轻微变调，这是 AVFoundation 的固有行为。
- **服务端覆盖**：部分视频会带服务端下发的播放参数，可能在播放中途把 rate 重置回 1.0。`-play` 里的 0.05s 补偿能覆盖大部分情况，但不是 100%。
- **未编译验证**：当前工程由 Windows 环境生成，本地无 clang/Xcode，**代码未经过实际编译**。首次构建请留意 `build.log`。

## 文件

```
Tweak.x                     主实现
Makefile                    Theos 构建（library.mk，输出裸 dylib）
.github/workflows/build.yml GitHub Actions 编译流水线
check.py                    括号配平 / 结构自检
```

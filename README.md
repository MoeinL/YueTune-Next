# YueTune

一款原生 SwiftUI 音乐播放器，iPhone、iPad 与 Mac 共用一套代码。本地音乐开箱即用，在线平台由兼容 `.codaplugin` 格式的第三方插件提供。

> 本仓库是从零开始的全新实现（clean rewrite），只参考了旧版 YueTune 的功能清单，没有复用旧代码。

## 功能（v1）

- **本地导入**：通过系统文件选择器导入 MP3 / M4A / FLAC / WAV 等音频文件，或直接选择整个文件夹（递归扫描）。
  - 不复制音频文件，使用 security-scoped bookmark 记住授权，重启后依然可以播放。
  - 资料库以 JSON 保存在 Application Support（`library.json`），封面缩略图和歌词也缓存在这里。
  - 使用 `AVAsset` 异步加载 API 读取标题、艺人、专辑、专辑艺人、音轨号、时长、封面和内嵌歌词。
- **播放引擎**（`AVQueuePlayer`）：播放 / 暂停、上一首 / 下一首、拖动进度、随机播放、重复（关闭 / 全部 / 单曲），无缝预加载下一首。
- **播放队列**：下一首播放、添加到队列、拖动排序、删除、清空、点按跳转。
- **后台与系统控制**：后台播放（`UIBackgroundModes: audio`）、锁屏 / 控制中心 / macOS「正在播放」信息与按钮（`MPNowPlayingInfoCenter` + `MPRemoteCommandCenter`），处理来电等中断和耳机拔出。
- **正在播放界面**：大封面、进度条、控制按钮；背景是从封面提取主色（k-means 聚类）生成的缓慢流动渐变——iOS 18 / macOS 15 上使用 `MeshGradient`，更早的系统使用模糊色块动画。
- **同步歌词**：
  - LRC 解析：一行多个时间戳、`[offset:]`、元数据标签、增强型逐字标签（自动去除）、同一时间戳的第二行作为翻译显示在原文下方。
  - 歌词来源：导入时一起选择的同名 `.lrc`、音频旁边的同名 `.lrc`、文件内嵌歌词，或在播放界面手动「导入歌词」。
  - 自动滚动并高亮当前行，点按某一行跳转到对应时间；手动滚动时暂停自动滚动 3 秒。
  - 支持 UTF-8 / UTF-16 / GB18030 / Big5 编码的歌词文件。
- **资料库界面**：歌曲列表、专辑网格、艺人、歌单（新建 / 重命名 / 删除 / 添加歌曲 / 排序）、搜索。
- **自适应布局**：iPad / Mac 使用 `NavigationSplitView` 侧边栏，iPhone 使用 `TabView`；底部迷你播放条点按展开为全屏播放界面；iPhone 横屏时左侧封面与控制、右侧歌词。
- **macOS 菜单命令**：⌘O 导入，⌘↩ 播放 / 暂停，⌘← / ⌘→ 切歌，⌥⌘S 随机，⌥⌘R 重复，⌥⌘L 打开正在播放；正在播放界面中空格键播放 / 暂停，Esc 收起。

## 插件（在线平台）

YueTune 不内置任何音乐平台。网易云音乐、QQ 音乐、汽水音乐、酷我、咪咕、Spotify、YouTube、YouTube Music 等平台由第三方插件提供，插件格式与 Coda / 旧版 YueTune 的 `.codaplugin`（插件格式 1）**完全兼容**，现有插件无需修改即可安装使用。

### 安装插件

「设置 → 插件」：

- **插件源**：添加一个插件源网址（类似 AltStore 的源），列表里每个插件右侧显示「安装 / 已安装 / 更新」。例如：
  `https://cdn.jsdelivr.net/gh/GJY1026/coda-plugins@main/index.json`
  （应用不预置插件源；插件源为空时页面上有一键添加这个源的按钮。）
- **从文件安装…**：选择 `.codaplugin`（zip）文件。
- **从网址安装…**：粘贴 `.codaplugin` 的下载地址。

安装前会显示确认页：提供的平台与能力、权限（`net` / `storage` / `secrets` / `ui.web` / `files.pick`）、可访问的网站（`*` 会醒目提示）、签名状态和来源。插件源给出的 `sha256` 与下载文件不一致时会提示（常见原因是 CDN 缓存未更新），由你决定是否「仍然安装」。

已安装插件的详情页：启用 / 停用、重新启动、检查并安装更新（插件源版本与清单 `updateURL`）、每个平台的「启用 / 只用于匹配 / 停用」、权限与网站、签名与来源、插件日志（`coda.log` 的警告与错误同时写入「运行日志」）、清除插件数据、卸载。

### 登录账号

「设置 → 登录账号」：按插件实现的方式提供扫码（含多渠道）、短信验证码、网页登录（WKWebView）。登录后在「账号管理」显示彩色账号卡片（平台配色、头像、昵称、会员状态、当前账号勾选），点按卡片可切换账号、刷新会员状态或退出登录。凭证保存在钥匙串；支持「导出登录数据到剪贴板 / 从剪贴板导入登录数据」（导出内容包含登录凭证，请勿分享）。

### 搜索与播放

「搜索」默认在所有启用的平台中聚合搜索（可按平台筛选），点按即播放，也可「下一首播放 / 加入播放队列」。播放时才向插件取流（`playback.audio@1`），音质在「设置 → 通用」选择，平台没有该音质时自动降到它能提供的最高一档。

- 平台不提供音源（如 Spotify）或当前歌曲无版权 / 需会员时，自动在其他平台和纯音源插件（`foreignSongs`）中按歌名、歌手、时长匹配同一首歌换源。
- 加密音频：QQ 音乐 `mflac` / `mmp4`（`qmc`，ekey 派生 + Map / RC4 解密）、汽水音乐（`qishui`，play_auth → AES-128 密钥，CENC AES-CTR 逐样本解密）在本机下载后解密播放，最近几首保留在缓存中用于重播。`wholeFile` 平台同样先下载完整文件。Ogg（`mgg`）格式系统播放器不支持，会提示换音质。
- 歌词：见下方「歌词」。

### 歌词

- **逐字歌词**：像 Apple Music / AMLL 一样逐字平滑填充高亮，正在唱的字轻微上浮，长音带柔光；非当前行按距离模糊、缩小；点按任意行跳转，手动滚动 3 秒后恢复自动滚动。
- **格式**：AMLL / Apple TTML（逐字、和声 `x-bg`、对唱声部、行内 `x-translation` / `x-roman`、iTunes 头部翻译、TTML2 ruby）、增强 LRC（`<mm:ss.xx>` 字级标签）、网易云 `yrc`、QQ `qrc`（含 XML 包装与加密）、酷狗 `krc`（含 `[language:]` 翻译 / 罗马音）、汽水逐字歌词（krc 式相对偏移）、酷我 / 波点 `lrcx`，以及普通 LRC。导入歌词也支持 `.ttml`。
- **翻译 / 罗马音 / 假名**：每行下方显示翻译和罗马音（数据没有时，罗马音 / 拼音由系统转写生成）；日语歌词的汉字上方显示假名注音（数据自带优先，否则用 `CFStringTokenizer` 生成）。歌词右上角菜单里可分别开关。
- **多源歌词选择**：每首歌向所有启用（含「只用于匹配」）且支持 `lyrics@1` 的插件查询——本平台直接取，其他平台按标题 / 歌手 / 时长匹配后取；网易云 / QQ / Apple Music 的匹配结果还会查 AMLL TTML DB。按「逐字 > 逐行」「有翻译」「时间轴与时长吻合」「匹配度」打分自动选最好的一条；播放页「歌词源」可手动切换，选择按歌曲记住（「自动选择最佳」恢复自动）。本地歌曲同样会参与在线匹配，手动导入的歌词始终优先。

### 主页与在线浏览

- **主页**（iPhone 第一个标签，iPad / Mac 侧边栏「在线 → 主页」）：顶部按平台切换（网易云、汽水、QQ 音乐…，只显示提供主页能力的已启用平台），内容全部来自插件：每日推荐、私人 FM、我喜欢的音乐、我的歌单（登录后）、平台首页区块（`coda.home@1`，如推荐歌单、近期热播、新歌速递、电台）、分地区新歌、猜你喜欢、推荐歌单、雷达歌单、今日歌单、排行榜、新碟上架、热门歌手、精品歌单、场景模式、歌单广场分类。下拉刷新（Mac 用工具栏刷新按钮），载入时显示骨架屏；需要登录的区块显示「登录」卡片，直接进入该平台的扫码 / 短信 / 网页登录；没有安装插件时显示「未安装插件」并可一键打开插件源。
- **未登录也有内容**：网易云未登录可看推荐歌单、近期热播、分地区新歌、私人 FM、排行榜、新碟、热门歌手、雷达 / 精品歌单、歌单广场与评论；汽水未登录可看电台列表、推荐歌单、排行榜和歌单广场（电台、场景和私人 FM 播放需要登录）。
- **歌单 / 专辑 / 歌手页**：封面取色背景、播放全部 / 随机播放、收藏歌单或专辑、关注歌手、热门歌曲 / 专辑 / 相似歌手分页加载；「我的」页显示账号卡片、听歌统计、我喜欢的音乐、最近播放、收藏的专辑、关注的歌手、创建与收藏的歌单。
- **评论**：正在播放 → 评论按钮（或歌曲菜单「查看评论」），可在提供评论的平台间切换（其他平台或本地歌曲先按歌名、歌手匹配），最热 / 最新、分页、点赞、回复、发表与删除（需登录）。
- **收藏与喜欢**：任意歌曲可「收藏到歌单」——本地歌单（可放在线歌曲）或任一已登录平台自己的歌单（跨平台时先匹配同一首歌），也可在平台上新建歌单；红心按「当前平台账号的我喜欢」或本地「我喜欢的音乐」切换。
- **搜索**：在线搜索支持单曲 / 专辑 / 歌手 / 歌单，结果可进入对应详情页；歌曲菜单可跳到专辑或歌手页。
- **账号管理**：每个支持登录的平台一张卡片（已登录的排在前面）。点按卡片只是勾选（✓）或取消勾选（—）这个平台，决定它是否出现在推荐、探索和音乐库；未登录的平台同样可以勾选。长按卡片可切换账号、登录其他账号、刷新会员状态或退出。
- **登录入口**：只有 设置 →「登录账号」，打开「添加音乐平台账号」，选择平台后扫码、短信验证码或在官方网页中登录。

### 兼容性说明

- 运行时：每个插件一个独立的 `JSContext`（独立 `JSVirtualMachine`）和串行队列；`activate(coda)` 限时 5 秒，一般调用 20 秒，`getAudioSource` 30 秒（`timeoutMs` 最多 60 秒），换源 10 / 20 秒，登录 10 分钟，云盘上传 30 分钟。超时后脚本再返回的结果被丢弃。Promise 与 Swift `async` 互相桥接，错误按 `coda.sources.error` 的 `code`（`auth-required`、`membership-required`、`not-found`、`no-stream`、`network`…）映射。
- 宿主 API：`coda.sources`、`coda.net`（`hosts` 白名单、每个插件独立且持久的 Cookie 罐、`query` / `json` / `form` / 字节 / `URLSearchParams` / `multipart` 请求体、重定向控制、`text()` 支持 GBK 等字符集、`upload` 流式上传）、`coda.crypto`（MD5 / SHA1 / SHA256 / SHA384 / SHA512、HMAC、AES ECB / CBC / CTR / GCM、DES / 3DES、RSA PKCS#1 / OAEP / 无填充，支持 PEM、base64 DER 与十六进制模数）、`coda.codec`（UTF-8、base64、hex、latin1、zlib / gzip / raw deflate）、`coda.decrypt`（QRC、KRC、lrcx）、`coda.storage`（4 MB）、`coda.secrets`（钥匙串槽位）、`coda.files`、`coda.ui`（`openWebSession`、`openPage` 含 `evaluate` / `runScript` / `show` / `hide` / `codaFetch` 桥、`openExternal`、`toast`）、`coda.device`、`coda.i18n`、`coda.log`，以及 `fetch`、`URL`、`URLSearchParams`、`Headers`、`TextEncoder` / `TextDecoder`、`atob` / `btoa`、定时器、`console` 等全局对象。原生代码执行所有哈希、加解密与压缩（iOS 上 JavaScriptCore 没有 JIT）。
- 能力：`search@1`、`songs@1`、`playback.audio@1`、`reports@1`、`lyrics@1`、`auth@1`、`library@1`、`catalog@1`、`recommendations@1`、`explore@1`、`mutations@1`、`coda.home@1`、`coda.charts@1`、`coda.browse@1`、`coda.comments@1`、`coda.cloud@1`、`coda.stats@1` 都有对应的宿主调用；`covers@1`、`coda.settingsSync@1` 与 Coda 一样可以声明但宿主不调用。
- 管理：插件包为 zip（最大 32 MB，忽略以 `.` 开头的文件），安装时不运行脚本即校验清单；平台 id 被其他插件占用时拒绝安装；插件源 `sha256` 校验；可选的作者 Ed25519 签名（`coda.sig.json`）在首次安装时固定公钥，之后的更新必须由同一把密钥签名；启动崩溃保护（上次启动时崩溃的插件会被暂停）。
- 已验证：用插件源中的 14 个真实插件（网易云、QQ 音乐、汽水、酷狗、酷我、咪咕、波点、Spotify、YouTube、YouTube Music、Bilibili、Emby、Apple Music、映匣）跑过激活与能力注册，并对网易云、QQ 音乐、汽水、酷我、咪咕、酷狗、波点、Bilibili 实际调用了搜索、取流和歌词（见 `Tools/plugin-harness`）。

### 插件开发调试

DEBUG 构建支持从本机目录直接加载插件（无需打包），与 Coda 相同：

```bash
CODA_PLUGIN_DEV_DIR=~/coda-plugins "/path/to/YueTune.app/Contents/MacOS/YueTune"
```

目录本身或其一级子目录含 `plugin.json` 即会加载，自动确认并启用，插件列表中标为「开发」。也可以用 `YUETUNE_PLUGIN_DEV_DIR`。在 Xcode 中可在 Scheme → Run → Environment Variables 里设置。

不用 Xcode 也可以在 Linux / macOS 上用 Node 快速检查插件与宿主运行环境的兼容性：

```bash
node Tools/plugin-harness/harness.js ~/coda-plugins/netease "晴天 周杰伦"
```

它直接载入 `PluginPrelude.swift` 里的 JavaScript 运行环境，用 Node 模拟原生桥，执行 `activate`、列出注册的能力，并调用 `searchSongs`、`getAudioSource`、`getLyrics`。

`node Tools/plugin-harness/harness.js <插件目录> probe` 以未登录状态调用主页用到的全部接口（首页区块、推荐、排行榜、新碟、歌单广场、详情页、评论）并打印返回内容；`... eval '<JS>'` 可直接调用任意能力（`await invoke(id, "coda.charts@1", "getToplists", [])`）。

## 环境要求

- Xcode 16 及以上（CI 使用 `macos-latest` 自带的 Xcode；Xcode 15 未测试）
- iOS / iPadOS 17.0+，macOS 14.0+
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)

## 构建步骤

```bash
brew install xcodegen
git clone <本仓库地址> YueTune && cd YueTune
xcodegen            # 根据 project.yml 生成 YueTune.xcodeproj
open YueTune.xcodeproj
```

1. 选择 Scheme：`YueTune-iOS`（iPhone / iPad）或 `YueTune-macOS`（Mac）。
2. **真机运行 iOS**：在 *Signing & Capabilities* 里选择你自己的 Team（免费 Apple ID 也可以），如有冲突把 Bundle Identifier `com.moeinl.yuetune` 改成你自己的。模拟器无需签名。
3. **macOS**：默认使用「Sign to Run Locally」（`CODE_SIGN_IDENTITY = -`），不需要 Team 即可直接运行。
4. `xcodeproj` 不进 Git，修改 `project.yml` 后重新运行 `xcodegen` 即可。

### 运行单元测试

LRC 解析器和插件核心（zip、deflate、清单校验、QMC / TEA、QRC / KRC、汽水密钥、RSA）有独立的单元测试（`Tests/YueTuneTests/`），在 macOS 上运行：

```bash
xcodebuild test -project YueTune.xcodeproj -scheme YueTune-macOS -destination 'platform=macOS'
```

或在 Xcode 中选择 `YueTune-macOS` Scheme 后按 ⌘U。

歌词解析器和插件核心不依赖 Apple 框架，也能用 Linux 版 Swift 工具链跑：`SWIFT=/path/to/swift/usr/bin Tools/linux-tests/run.sh`（假名生成依赖 CoreFoundation，只在 Apple 平台上生效）。

## 自动构建与侧载安装（AltStore / SideStore）

`.github/workflows/build-ipa.yml` 会在推送到 `main` 或手动触发（*Actions → Build IPA → Run workflow*）时：

1. 在 `macos-latest` 上安装 XcodeGen 并生成工程；
2. 运行单元测试；
3. 以 Release 配置、**不签名**方式编译 iOS 应用，并打包为 `YueTune-unsigned.ipa`；
4. 编译 macOS 应用，ad-hoc 签名后打包为 `YueTune-macOS-unsigned.zip`；
5. 上传为 Actions 构建产物，并发布到 GitHub Release（标签 `build-<运行编号>`，标记为预发布）。

> 如果仓库设置里限制了 workflow 权限，请在 *Settings → Actions → General → Workflow permissions* 中选择 *Read and write permissions*，否则无法创建 Release。

**在 iPhone / iPad 上安装：**

- **AltStore**：在电脑上安装 AltServer 并把 AltStore 装到设备上，然后从 Release 页面下载 `YueTune-unsigned.ipa`，在 AltStore 的 *My Apps* 里点 `+` 选择该 IPA。AltStore 会用你的 Apple ID 重新签名。
- **SideStore**：按 SideStore 官方指南完成配对和 VPN / LocalDevVPN 设置，然后在 SideStore 里点 `+` 选择下载好的 IPA 即可。
- 免费 Apple ID 签名的应用每 7 天需要刷新一次（AltStore / SideStore 可以自动刷新），且同时最多 3 个侧载应用。

**在 Mac 上使用：** 下载 `YueTune-macOS-unsigned.zip` 解压，把 `YueTune.app` 拖到「应用程序」。由于没有经过公证，首次打开前执行：

```bash
xattr -cr /Applications/YueTune.app
```

或在 Finder 中右键 → 打开。

## 项目结构

```
project.yml                      XcodeGen 配置（iOS、macOS 两个 App target + 单元测试）
Config/                          Info.plist 与 macOS 沙盒 entitlements
Resources/Assets.xcassets        App 图标与主题色
Sources/
  App/                           @main 入口、菜单命令、全局 UI 状态
  Models/                        Track、Playlist、Album/Artist、QueueEntry、Lyrics
  Services/
    Library/                     LibraryStore（资料库 + 持久化）、MetadataLoader（AVAsset 元数据）
    Playback/                    PlayerService（AVQueuePlayer 引擎）、NowPlayingService、AudioSessionManager
    Lyrics/                      LRC / TTML / 逐字格式解析、多源歌词选择、假名与罗马音
    Artwork/                     ArtworkCache（缩略图缓存）、ArtworkColorExtractor（k-means 主色提取）
    Sources/                     MusicSource 协议（早期占位）
  Plugins/
    Core/                        纯 Swift：JSONValue、清单、zip / deflate、QMC / 汽水 / QRC / KRC 解密、RSA
    Runtime/                     JavaScriptCore 运行时、JS 运行环境（prelude）、coda.net / crypto / storage、WebView 与文件桥
    Manager/                     插件安装与管理、插件源、账号、能力调用客户端
    Playback/                    播放时取流、换源、加密音频下载解密、歌词转换
  Utilities/                     书签、路径、图片解码、跨平台图片、格式化
  Views/
    Root/                        RootView、侧边栏 / TabView 布局
    Library/                     歌曲、专辑、艺人、歌单、搜索
    NowPlaying/                  正在播放、流动背景、歌词、播放控制、队列
    Components/                  封面、歌曲行、迷你播放条
    Settings/                    设置、插件、插件源、登录、运行日志等
    Online/                      聚合搜索
    Plugins/                     平台标识、账号卡片等组件
Tests/YueTuneTests/              LRC 解析器与插件核心单元测试
Tools/plugin-harness/            用 Node 检查插件兼容性的小工具
```

架构要点：

- 服务层使用 Observation（`@Observable`），通过 `.environment(_:)` 注入视图。
- `PlayerService` 自己维护逻辑队列（含随机前的原始顺序），`AVQueuePlayer` 中只放「当前 + 下一首」，这样随机、重复、拖动排序不会和 AVFoundation 自身的队列冲突，同时保留无缝切歌。
- 在线歌曲是带 `remote` 引用的 `Track`，播放时 `PlayerService` 通过 `PluginPlaybackResolver` 向插件取流（含换源与解密），并提前解析下一首以便无缝切歌。

## AutoMix（设置 → AutoMix）

- 像 DJ 一样在相邻两首歌之间平滑过渡：上一首的尾奏与下一首的前奏重叠，等功率（equal-power）交叉淡入淡出。
- **本机后台分析**（每首歌一次，结果按歌曲缓存在 `Caches/AutoMixAnalysis`，可设上限 / 清除）：门限化 RMS 响度（类 LUFS）、峰值、BPM 与节拍网格（起音包络自相关 + 梳状相位）、首尾静音、前奏结束 / 尾奏开始（能量包络）。
- **过渡引擎**：主播放器（`AVQueuePlayer`）照常切到下一首，上一首的尾巴交给 `AVAudioEngine`（`AVAudioPlayerNode` → `AVAudioUnitTimePitch` → 高通 `AVAudioUnitEQ`）继续播放：两首 BPM 相差不超过 ±6% 时把上一首的速度平滑调到下一首并按小节对齐节拍（不变调），同时逐渐滤掉上一首的低频；音量均衡按响度差衰减较响的一首，过渡后再平滑恢复。本地、已下载、已解密和已缓存的歌曲都走这条路径；仍在网络串流的歌曲退回普通交叉淡入淡出（第二个 `AVPlayer`）。分析结果缺失时同样使用普通交叉淡入淡出。
- 设置：开关、过渡时长（自动 4–12 秒 / 固定秒数）、节拍对齐、音量均衡、跳过静音、滤波扫频、只在歌单 / 专辑连续播放时启用。过渡时播放页和迷你播放条显示「AutoMix」标记；每次分析和过渡都会写入运行日志（播放分类）。关闭时保持原有的无缝播放，单曲循环时不过渡。

## 听歌报告（资料库 / 「我的」页）

- 每次播放（超过 5 秒）记录听歌时长、是否听完、来源平台和时间，与 300 首的「最近播放」分开保存。
- 周报 / 月报 / 年报：总时长与环比、播放次数、歌曲 / 艺人数、每日（年报为每月）时长、最常听的歌曲 / 艺人 / 专辑、平台占比、星期 × 小时热力图、新发现的歌、活跃天数与连续听歌天数；可把摘要卡片分享为图片。
- 统计数据作为「听歌统计」分类参与同步，按每次播放的 id 合并，清空统计会同步到其他设备。

## 同步（设置 → iCloud 同步）

同步内容（可分别开关）：歌单（含收藏进本地歌单的在线歌曲）、我喜欢的音乐、播放记录（最近 300 首）、设置（音质、下载音质、歌词显示开关等）、插件列表与插件设置（插件源、启用状态、每个平台的用途）、每首歌的歌词源选择，以及默认关闭的登录数据。

- **合并规则**：每条记录（一个歌单、一首喜欢的歌、一个设置项……）带修改时间，两边合并时以较新的为准；删除会以“墓碑”记录同步出去（90 天后清理）。喜欢的歌曲、播放记录按条目合并，不会整份覆盖。本地音乐文件不会上传，其他设备会按歌名 + 歌手 + 专辑匹配自己资料库里的同一首歌；暂时匹配不到的会保留在歌单数据里，导入后自动出现。
- **iCloud（CloudKit 私有数据库，容器 `iCloud.com.moeinl.yuetune`）**：只有用**付费**开发者账号签名、并带上 iCloud 权限的安装包才能使用。CI 发布的 IPA 未签名；用 AltStore / SideStore 侧载时会以你自己的 Apple ID 重新签名，免费账号不支持 iCloud，权限会被去掉。应用启动后读取自身签名里的权限来判断，没有权限时不会触碰 CloudKit（避免崩溃），并在页面上说明原因。如需自行启用：在 Xcode 中给 YueTune-iOS 设置 `CODE_SIGN_ENTITLEMENTS = Config/iOS/YueTune-iCloud.entitlements` 并打开 iCloud → CloudKit 能力；生产环境需在 CloudKit Dashboard 部署 `YueTuneSyncDocument` 记录类型（字段 `payload` Asset、`modifiedAt` Date、`device` String、`format` Int64）。
- **WebDAV**（坚果云、Nextcloud、群晖等，无需任何权限）：填写地址、用户名、密码（密码保存在钥匙串），数据保存在 `YueTune/yuetune-sync.json`，用 ETag 防止多台设备同时写入。
- **同步包**：导出 `.yuetunebackup`（JSON）文件，通过「文件」、AirDrop 等传到其他设备后导入，与现有数据合并。
- 可选「打开 App 时自动同步」，也可随时点「立即同步」。

## 已知限制

- iOS 上只授权了你选择的文件本身。若想自动读取音频旁边的 `.lrc`，请在导入时一并选中歌词文件，或直接导入整个文件夹。
- 位于 iCloud Drive 且尚未下载到本地的文件可能无法读取元数据或播放，请先在「文件」App 中下载。
- 原始文件被移动或删除后需要重新导入。
- 暂不恢复上次退出时的播放队列和进度。

## Roadmap

- [x] **在线音源插件**：兼容 `.codaplugin` 的插件系统、聚合搜索与在线播放。
- [x] **在线浏览界面**：主页、排行榜、歌单广场、歌单 / 专辑 / 歌手详情、评论、我的音乐、跨平台收藏。
- [ ] **AutoMix**：根据节拍 / 响度做歌曲间的平滑过渡与交叉淡化。
- [ ] **听歌报告**：记录播放历史，生成每周 / 年度统计（最常听的歌曲、艺人、时段）。
- [x] **同步**：iCloud（CloudKit）/ WebDAV / 同步包，同步歌单、喜欢、播放记录、设置、插件、歌词源选择。
- [ ] 恢复播放状态、睡眠定时器、均衡器、播放速度。
- [x] 逐字歌词高亮、翻译 / 罗马音 / 假名开关、多源歌词选择。
- [ ] 歌词偏移微调。
- [ ] 小组件、Live Activity、CarPlay、Apple Watch。

## 许可

尚未选择许可证，添加前保留所有权利。

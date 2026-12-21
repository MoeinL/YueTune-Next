# YueTune

一款原生 SwiftUI 本地音乐播放器，iPhone、iPad 与 Mac 共用一套代码。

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

LRC 解析器有独立的单元测试（`Tests/YueTuneTests/LRCParserTests.swift`），在 macOS 上运行：

```bash
xcodebuild test -project YueTune.xcodeproj -scheme YueTune-macOS -destination 'platform=macOS'
```

或在 Xcode 中选择 `YueTune-macOS` Scheme 后按 ⌘U。

## 自动构建与侧载安装（AltStore / SideStore）

`.github/workflows/build-ipa.yml` 会在推送到 `main` 或手动触发（*Actions → Build IPA → Run workflow*）时：

1. 在 `macos-latest` 上安装 XcodeGen 并生成工程；
2. 运行 LRC 单元测试；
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
    Lyrics/                      LRCParser、LyricsService（查找 / 解码歌词）
    Artwork/                     ArtworkCache（缩略图缓存）、ArtworkColorExtractor（k-means 主色提取）
    Sources/                     MusicSource 协议（未来在线音源插件的占位）
  Utilities/                     书签、路径、图片解码、跨平台图片、格式化
  Views/
    Root/                        RootView、侧边栏 / TabView 布局
    Library/                     歌曲、专辑、艺人、歌单、搜索
    NowPlaying/                  正在播放、流动背景、歌词、播放控制、队列
    Components/                  封面、歌曲行、迷你播放条
Tests/YueTuneTests/              LRC 解析器单元测试
```

架构要点：

- 服务层使用 Observation（`@Observable`），通过 `.environment(_:)` 注入视图。
- `PlayerService` 自己维护逻辑队列（含随机前的原始顺序），`AVQueuePlayer` 中只放「当前 + 下一首」，这样随机、重复、拖动排序不会和 AVFoundation 自身的队列冲突，同时保留无缝切歌。
- `MusicSource` 协议与 `MusicSourceRegistry` 为后续在线音源插件预留接口，v1 只注册了 `LocalMusicSource`。

## 已知限制

- iOS 上只授权了你选择的文件本身。若想自动读取音频旁边的 `.lrc`，请在导入时一并选中歌词文件，或直接导入整个文件夹。
- 位于 iCloud Drive 且尚未下载到本地的文件可能无法读取元数据或播放，请先在「文件」App 中下载。
- 原始文件被移动或删除后需要重新导入。
- 暂不恢复上次退出时的播放队列和进度。

## Roadmap

- [ ] **在线音源插件**：基于 `MusicSource` 协议加载用户安装的插件（搜索、播放地址、歌词、封面）。
- [ ] **AutoMix**：根据节拍 / 响度做歌曲间的平滑过渡与交叉淡化。
- [ ] **听歌报告**：记录播放历史，生成每周 / 年度统计（最常听的歌曲、艺人、时段）。
- [ ] **iCloud 同步**：通过 CloudKit 同步资料库、歌单和播放记录。
- [ ] 恢复播放状态、睡眠定时器、均衡器、播放速度。
- [ ] 逐字（卡拉 OK）歌词高亮、歌词翻译开关与偏移微调。
- [ ] 小组件、Live Activity、CarPlay、Apple Watch。

## 许可

尚未选择许可证，添加前保留所有权利。

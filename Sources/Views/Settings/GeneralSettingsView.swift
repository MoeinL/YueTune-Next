import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 通用

@MainActor
struct GeneralSettingsView: View {
    @State private var prefs = AppPreferences.shared
    @State private var plugins = PluginManager.shared

    private let tiers = ["standard", "higher", "exhigh", "lossless", "hires", "jymaster"]

    var body: some View {
        List {
            Section {
                Picker("主题", selection: $prefs.theme) {
                    ForEach(AppTheme.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
            }

            Section {
                #if os(iOS)
                SubtitledToggle(title: "播放页常亮", subtitle: "停留在播放页时屏幕不会自动锁定", isOn: $prefs.keepScreenOnInPlayer)
                SubtitledToggle(title: "允许与其他应用同时播放", subtitle: "锁屏、控制中心与车载将不显示播放的歌曲", isOn: $prefs.mixWithOthers)
                if UIDevice.current.userInterfaceIdiom == .phone {
                    SubtitledToggle(title: "摇一摇切换横竖屏", subtitle: "开启系统竖排方向锁定时也可切换", isOn: $prefs.shakeToRotate)
                }
                #else
                SubtitledToggle(title: "允许与其他应用同时播放", subtitle: "Mac 上总是可以与其他应用同时播放", isOn: $prefs.mixWithOthers)
                    .disabled(true)
                #endif
            }

            Section {
                SubtitledToggle(title: "动态封面",
                                subtitle: "用歌名、歌手与专辑名在 Apple Music 网页匹配动态封面，在播放页大封面中全屏显示",
                                isOn: $prefs.animatedArtwork)
            } header: {
                Text("实验性功能")
            } footer: {
                Text("每张专辑的视频约 10 MB，仅下载一次，低数据模式下不下载。匹配不到时显示静态封面。")
            }

            Section {
                Picker("在线播放音质", selection: $plugins.quality) {
                    ForEach(tiers, id: \.self) { tier in
                        Text(PluginPlaybackResolver.qualityTitles[tier] ?? tier).tag(tier)
                    }
                }
                .pickerStyle(.menu)
            } header: {
                Text("在线播放")
            } footer: {
                Text("平台没有所选音质时，自动使用它能提供的最高一档。部分无损音质是 Ogg 格式，系统播放器不支持时请改选“极高”。")
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .navigationTitle("通用")
        .onChange(of: plugins.quality) { old, new in
            guard old != new else { return }
            AppLog.shared.add(.info, LogCategory.settings, "在线播放音质：\(PluginPlaybackResolver.qualityTitles[new] ?? new)")
        }
    }
}

/// Toggle with a gray second line, as in the original settings pages.
struct SubtitledToggle: View {
    let title: String
    let subtitle: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }
}

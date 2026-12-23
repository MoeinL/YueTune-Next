import SwiftUI

/// 设置 → AutoMix.
@MainActor
struct AutoMixSettingsView: View {
    @State private var prefs = AutoMixPreferences.shared
    @Environment(PlayerService.self) private var player
    @State private var previewMessage: String?
    @State private var usage: (bytes: Int64, count: Int) = (0, 0)
    @State private var confirmClear = false

    private func binding<T>(_ keyPath: WritableKeyPath<AutoMixSettings, T>) -> Binding<T> {
        Binding(get: { prefs.settings[keyPath: keyPath] }, set: { prefs.settings[keyPath: keyPath] = $0 })
    }

    var body: some View {
        List {
            Section {
                SubtitledToggle(title: "AutoMix",
                                subtitle: "像 DJ 一样让相邻两首歌平滑过渡：在上一首的尾奏里叠入下一首的前奏",
                                isOn: binding(\.enabled))
            } footer: {
                Text("关闭时保持原有的无缝播放。单曲循环时不会过渡。")
            }

            if prefs.settings.enabled {
                Section {
                    Picker("过渡时长", selection: binding(\.durationMode)) {
                        ForEach(AutoMixSettings.DurationMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    if prefs.settings.durationMode == .fixed {
                        Stepper(value: binding(\.fixedSeconds), in: AutoMixSettings.fixedRange, step: 1) {
                            HStack {
                                Text("固定时长")
                                Spacer()
                                Text("\(Int(prefs.settings.fixedSeconds)) 秒").foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                    }
                } header: {
                    Text("过渡")
                } footer: {
                    Text(prefs.settings.durationMode == .automatic
                         ? "自动：根据上一首的尾奏和下一首的前奏长度选择 4–12 秒，节拍对齐时取整小节。"
                         : "每次过渡固定使用所选时长（不超过歌曲长度的四分之一）。")
                }

                Section {
                    Button {
                        previewMessage = player.previewAutoMixTransition()
                    } label: {
                        Label("试听过渡", systemImage: "waveform.path")
                    }
                    .disabled(player.currentTrack == nil)
                } footer: {
                    Text(previewMessage ?? "把正在播放的歌曲跳到结尾前约 15 秒，马上听到与下一首的过渡效果。过渡的每一步都会记在 设置 → 运行日志（播放）里，以 automix: 开头。")
                }

                Section {
                    SubtitledToggle(title: "节拍对齐", subtitle: "两首歌速度相近（±6%）时微调上一首的速度并对齐节拍，不改变音调",
                                    isOn: binding(\.beatAlign))
                    SubtitledToggle(title: "音量均衡", subtitle: "按响度分析结果匹配两首歌的音量，过渡后平滑恢复",
                                    isOn: binding(\.volumeMatch))
                    SubtitledToggle(title: "跳过静音", subtitle: "跳过歌曲开头和结尾的静音部分",
                                    isOn: binding(\.skipSilence))
                    SubtitledToggle(title: "滤波扫频", subtitle: "过渡时逐渐滤掉上一首的低频，让下一首的鼓点接上",
                                    isOn: binding(\.filterSweep))
                    SubtitledToggle(title: "只在歌单/专辑连续播放时启用", subtitle: "搜索结果、单曲、电台等其他队列使用普通播放",
                                    isOn: binding(\.onlyInCollections))
                } header: {
                    Text("效果")
                } footer: {
                    Text("节拍对齐和滤波扫频需要上一首的音频已在本机（本地歌曲、已下载或已缓存）；还在网络串流的歌曲同样会过渡，使用普通的交叉淡入淡出。")
                }
            }

            Section {
                Picker("分析缓存上限", selection: binding(\.cacheLimitMB)) {
                    ForEach(AutoMixSettings.cacheChoicesMB, id: \.self) { Text("\($0) MB").tag($0) }
                }
                HStack {
                    Text("已分析")
                    Spacer()
                    Text("\(usage.count) 首 · \(usage.bytes.byteText)").foregroundStyle(.secondary)
                }
                Button("清除分析缓存", role: .destructive) { confirmClear = true }
                    .disabled(usage.count == 0)
            } header: {
                Text("分析缓存")
            } footer: {
                Text("响度、BPM 与节拍、前奏/尾奏在本机后台分析，每首歌只分析一次。")
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
        .navigationTitle("AutoMix")
        .onAppear { usage = AutoMixAnalysisStore.shared.usage }
        .onChange(of: prefs.settings.cacheLimitMB) { _, _ in usage = AutoMixAnalysisStore.shared.usage }
        .confirmationDialog("清除 AutoMix 分析缓存？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清除", role: .destructive) {
                AutoMixAnalysisStore.shared.clear()
                usage = AutoMixAnalysisStore.shared.usage
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("之后播放时会重新分析。")
        }
    }
}

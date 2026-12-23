import SwiftUI

/// 资料库 → 最近播放.
@MainActor
struct RecentlyPlayedView: View {
    @Environment(PlayerService.self) private var player
    @State private var history = PlayHistoryStore.shared
    @State private var confirmClear = false

    var body: some View {
        Group {
            if history.entries.isEmpty {
                ContentUnavailableView {
                    Label("还没有播放记录", systemImage: "clock")
                } description: {
                    Text("播放过的歌曲会出现在这里，开启同步后也会出现在你的其他设备上。")
                }
            } else {
                List {
                    Section {
                        PlayShuffleButtons(tracks: history.tracks)
                            .listRowSeparator(.hidden)
                    } footer: {
                        Text("\(history.entries.count) 首")
                    }
                    ForEach(Array(history.entries.enumerated()), id: \.element.id) { index, entry in
                        TrackRow(track: entry.track)
                            .contentShape(Rectangle())
                            .onTapGesture { player.play(history.tracks, startAt: index) }
                            .contextMenu { TrackContextMenu(track: entry.track) }
                            .swipeActions {
                                Button("删除", systemImage: "trash", role: .destructive) { history.remove(entry.id) }
                            }
                    }
                }
            }
        }
        .navigationTitle("最近播放")
        .toolbar {
            ToolbarItem {
                Button("清空", systemImage: "trash") { confirmClear = true }
                    .disabled(history.entries.isEmpty)
            }
        }
        .confirmationDialog("清空播放记录？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清空", role: .destructive) { history.clear() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("开启同步时，其他设备上的播放记录也会被清空。")
        }
    }
}

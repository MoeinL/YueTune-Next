import SwiftUI

/// The play queue: the current song and everything after it.
/// Supports tap to jump, drag to reorder and swipe/delete to remove.
@MainActor
struct QueueView: View {
    @Environment(PlayerService.self) private var player
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let current = player.currentTrack {
                    Section("正在播放") {
                        TrackRow(track: current)
                    }
                }

                Section {
                    if player.upNext.isEmpty {
                        Text("队列中没有更多歌曲")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(player.upNext) { entry in
                        TrackRow(track: entry.track)
                            .onTapGesture { player.jump(to: entry.id) }
                            .contextMenu {
                                Button("立即播放", systemImage: "play") { player.jump(to: entry.id) }
                                Button("从队列移除", systemImage: "minus.circle", role: .destructive) {
                                    if let index = player.upNext.firstIndex(where: { $0.id == entry.id }) {
                                        player.removeUpNext(atOffsets: IndexSet(integer: index))
                                    }
                                }
                            }
                    }
                    .onMove { source, destination in
                        player.moveUpNext(fromOffsets: source, toOffset: destination)
                    }
                    .onDelete { offsets in
                        player.removeUpNext(atOffsets: offsets)
                    }
                } header: {
                    HStack {
                        Text("接下来播放")
                        Spacer()
                        if !player.upNext.isEmpty {
                            Button("清空") { player.clearUpNext() }
                                .font(.caption)
                        }
                    }
                }
            }
            .navigationTitle("播放队列")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
                #if os(iOS)
                ToolbarItem(placement: .topBarLeading) {
                    EditButton()
                }
                #endif
                ToolbarItem(placement: .automatic) {
                    HStack {
                        Button {
                            player.toggleShuffle()
                        } label: {
                            Label("随机播放", systemImage: "shuffle")
                        }
                        .tint(player.shuffleEnabled ? Color.accentColor : Color.secondary)
                        Button {
                            player.cycleRepeatMode()
                        } label: {
                            Label("重复", systemImage: player.repeatMode.systemImage)
                        }
                        .tint(player.repeatMode == .off ? Color.secondary : Color.accentColor)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 540)
        #endif
    }
}

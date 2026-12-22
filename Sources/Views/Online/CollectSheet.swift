import SwiftUI

/// 收藏到歌单: local playlists and the signed-in accounts' playlists on every
/// platform. Songs from another platform are matched by title and artist.
@MainActor
struct CollectSheet: View {
    let tracks: [Track]

    @Environment(\.dismiss) private var dismiss
    @Environment(LibraryStore.self) private var library
    @State private var platformLists: [String: [RemoteCollection]] = [:]
    @State private var platformErrors: [String: String] = [:]
    @State private var working: String?
    @State private var newName = ""
    @State private var newTarget: String?   // "local" or a source id
    @State private var plugins = PluginManager.shared
    @State private var accounts = AccountStore.shared

    private var platforms: [PlatformSource] { CollectService.collectPlatforms }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        ArtworkView(trackID: tracks.first?.id, cornerRadius: 6, pixelSize: 120)
                            .frame(width: 44, height: 44)
                        VStack(alignment: .leading) {
                            Text(tracks.count == 1 ? tracks[0].title : "\(tracks.count) 首歌曲").font(.headline).lineLimit(1)
                            if tracks.count == 1 { Text(tracks[0].artist).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }

                Section("本地歌单") {
                    Button { newName = ""; newTarget = "local" } label: {
                        Label("新建歌单…", systemImage: "plus")
                    }
                    ForEach(library.playlists) { playlist in
                        Button {
                            library.addAny(tracks, toPlaylist: playlist.id)
                            PluginUI.shared.toast("已收藏到「\(playlist.name)」")
                            dismiss()
                        } label: {
                            HStack {
                                Image(systemName: playlist.isFavorites == true ? "heart.fill" : "music.note.list")
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 24)
                                Text(playlist.name).foregroundStyle(.primary)
                                Spacer()
                                Text("\(playlist.trackIDs.count)").foregroundStyle(.secondary).font(.caption)
                            }
                        }
                    }
                }

                ForEach(platforms) { source in
                    Section {
                        if plugins.client(for: source.id)?.supports("mutations@1", "createPlaylist") == true {
                            Button { newName = ""; newTarget = source.id } label: {
                                Label("在\(source.shortName)新建歌单…", systemImage: "plus")
                            }
                        }
                        if let error = platformErrors[source.id] {
                            Text(error).font(.footnote).foregroundStyle(.secondary)
                        } else if let lists = platformLists[source.id] {
                            if lists.isEmpty { Text("没有可编辑的歌单").font(.footnote).foregroundStyle(.secondary) }
                            ForEach(lists) { list in
                                Button { Task { await add(to: list) } } label: {
                                    HStack(spacing: 10) {
                                        RemoteCoverImage(url: list.coverURL, cornerRadius: 5, pixels: 90)
                                            .frame(width: 36, height: 36)
                                        Text(list.title).foregroundStyle(.primary).lineLimit(1)
                                        Spacer()
                                        if working == list.id { ProgressView().controlSize(.small) }
                                        else if let n = list.trackCount { Text("\(n)").foregroundStyle(.secondary).font(.caption) }
                                    }
                                }
                                .disabled(working != nil)
                            }
                        } else {
                            HStack { ProgressView(); Text("载入歌单…").foregroundStyle(.secondary) }
                        }
                    } header: {
                        HStack(spacing: 6) {
                            SourceMarkView(source: source, size: 13, color: PlatformStyle.colors(for: source)[0])
                            Text("\(source.name) · \(accounts.activeAccount(for: source.id)?.nickname ?? "")")
                        }
                    } footer: {
                        if tracks.contains(where: { $0.remoteSong?.sourceID != source.id }) {
                            Text("其他平台或本地的歌曲会先在\(source.shortName)按歌名和歌手匹配。")
                        }
                    }
                }

                if platforms.isEmpty {
                    Section {
                        Text("登录支持歌单的平台（如网易云音乐、QQ 音乐、汽水音乐）后，也可以收藏到平台歌单。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("收藏到歌单")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
            .alert("新建歌单", isPresented: Binding(get: { newTarget != nil }, set: { if !$0 { newTarget = nil } })) {
                TextField("歌单名称", text: $newName)
                Button("取消", role: .cancel) { newTarget = nil }
                Button("创建并收藏") { Task { await createAndAdd() } }
            }
            .task { await loadPlatformLists() }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 560)
        #endif
    }

    private func loadPlatformLists() async {
        await withTaskGroup(of: (String, Result<[RemoteCollection], Error>).self) { group in
            for source in platforms {
                let id = source.id
                group.addTask {
                    do { return (id, .success(try await CollectService.ownPlaylists(id))) } catch { return (id, .failure(error)) }
                }
            }
            for await (id, result) in group {
                switch result {
                case .success(let lists): platformLists[id] = lists
                case .failure(let error): platformErrors[id] = error.localizedDescription
                }
            }
        }
    }

    private func add(to list: RemoteCollection) async {
        working = list.id
        let message = await CollectService.add(tracks, to: list)
        working = nil
        PluginUI.shared.toast(message)
        dismiss()
    }

    private func createAndAdd() async {
        guard let target = newTarget else { return }
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        newTarget = nil
        if target == "local" {
            let playlist = library.createPlaylist(named: name, adding: tracks)
            PluginUI.shared.toast("已收藏到「\(playlist.name)」")
            dismiss()
            return
        }
        guard !name.isEmpty else { return }
        do {
            if let created = try await CollectService.createPlaylist(on: target, name: name) {
                await add(to: created)
            } else {
                PluginUI.shared.toast("歌单已创建，请重新打开收藏")
            }
        } catch {
            PluginUI.shared.toast(error.localizedDescription)
        }
    }
}

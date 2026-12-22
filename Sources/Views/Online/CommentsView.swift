import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

struct RemoteComment: Identifiable, Hashable {
    let json: JSONValue
    var id: String { json["id"]?.stringValue ?? UUID().uuidString }
    var content: String { json["content"]?.stringValue ?? "" }
    var time: Double { json["time"]?.doubleValue ?? 0 }
    var likedCount: Int { json["likedCount"]?.intValue ?? 0 }
    var liked: Bool { json["liked"]?.boolValue ?? false }
    var nickname: String { json["user"]?["nickname"]?.stringValue ?? "用户" }
    var avatarURL: String? { json["user"]?["avatarUrl"]?.nonEmptyString }
    var replyNickname: String? { json["replyTo"]?["nickname"]?.nonEmptyString }
    var replyContent: String? { json["replyTo"]?["content"]?.nonEmptyString }

    func toggledLike() -> RemoteComment {
        let now = !liked
        let count = max(0, likedCount + (now ? 1 : -1))
        return RemoteComment(json: json.setting("liked", .bool(now)).setting("likedCount", .number(Double(count))))
    }
}

/// 评论: a song's comments on any platform that has `coda.comments@1`.
/// Songs from another platform (or local files) are matched there first.
@MainActor
struct CommentsView: View {
    let track: Track

    @Environment(\.dismiss) private var dismiss
    @State private var plugins = PluginManager.shared
    @State private var accounts = AccountStore.shared
    @State private var sourceID: String = ""
    @State private var sort = "hot"
    @State private var matched: [String: RemoteSong] = [:]
    @State private var hot: [RemoteComment] = []
    @State private var comments: [RemoteComment] = []
    @State private var total: Int?
    @State private var hasMore = false
    @State private var state: OnlineLoadState = .idle
    @State private var loadingMore = false
    @State private var draft = ""
    @State private var replyTo: RemoteComment?
    @State private var posting = false

    private var platforms: [PlatformSource] {
        plugins.platformSources.filter { $0.mode != .disabled && $0.descriptor?.has("coda.comments@1", "getComments") == true }
    }

    private var client: PluginSourceClient? { plugins.client(for: sourceID) }
    private var song: RemoteSong? { matched[sourceID] }
    private var canPost: Bool {
        client?.supports("coda.comments@1", "postComment") == true && accounts.activeAccount(for: sourceID) != nil
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                header
                Divider()
                list
                if canPost && song != nil { composer }
            }
            .navigationTitle("评论")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
        }
        .task {
            guard sourceID.isEmpty else { return }
            let own = track.remoteSong?.sourceID
            // Setting the platform starts loading through onChange.
            sourceID = platforms.first { $0.id == own }?.id ?? platforms.first?.id ?? ""
        }
        .onChange(of: sourceID) { _, _ in Task { await reload() } }
        .onChange(of: sort) { _, _ in Task { await reload() } }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 620)
        #endif
    }

    private var header: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                ArtworkView(trackID: track.id, cornerRadius: 6, pixelSize: 120)
                    .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title).font(.headline).lineLimit(1)
                    Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if let total { Text("\(total) 条").font(.caption).foregroundStyle(.secondary) }
            }
            if platforms.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(platforms) { p in
                            PlatformChip(source: p, selected: p.id == sourceID) { sourceID = p.id }
                        }
                    }
                }
            }
            Picker("排序", selection: $sort) {
                Text("最热").tag("hot")
                Text("最新").tag("latest")
            }
            .pickerStyle(.segmented)
        }
        .padding(16)
    }

    @ViewBuilder
    private var list: some View {
        if platforms.isEmpty {
            ContentUnavailableView("没有提供评论的平台", systemImage: "text.bubble",
                                   description: Text("安装支持评论的平台插件（如网易云音乐、QQ 音乐、汽水音乐）后可查看评论。"))
                .frame(maxHeight: .infinity)
        } else if state != .loaded {
            ScrollView { OnlineStateView(state: state, sourceID: sourceID) { Task { await reload() } } }
                .frame(maxHeight: .infinity)
        } else if hot.isEmpty && comments.isEmpty {
            ContentUnavailableView("还没有评论", systemImage: "text.bubble")
                .frame(maxHeight: .infinity)
        } else {
            List {
                if sort == "latest", !hot.isEmpty {
                    Section("精彩评论") { ForEach(hot.prefix(10)) { row($0, hot: true) } }
                }
                let main = (sort == "hot" && comments.isEmpty) ? hot : comments
                Section(sort == "hot" ? "热门评论" : "最新评论") {
                    ForEach(main) { comment in
                        row(comment, hot: false)
                            .onAppear { if comment.id == main.last?.id { Task { await loadMore() } } }
                    }
                    if loadingMore { HStack { Spacer(); ProgressView(); Spacer() } }
                }
            }
            .listStyle(.plain)
        }
    }

    private func row(_ c: RemoteComment, hot: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            AvatarView(url: c.avatarURL, name: c.nickname, size: 34)
                .background(Circle().fill(Color.accentColor.opacity(0.5)))
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(c.nickname).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        Task { await like(c, hot: hot) }
                    } label: {
                        HStack(spacing: 3) {
                            if c.likedCount > 0 { Text(OnlineFormat.count(Double(c.likedCount))).font(.caption) }
                            Image(systemName: c.liked ? "hand.thumbsup.fill" : "hand.thumbsup").font(.caption)
                        }
                        .foregroundStyle(c.liked ? Color.accentColor : .secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(!(client?.supports("coda.comments@1", "likeComment") == true && accounts.activeAccount(for: sourceID) != nil))
                }
                Text(c.content).font(.body).textSelection(.enabled)
                if let n = c.replyNickname, let r = c.replyContent {
                    Text("@\(n)：\(r)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                }
                Text(OnlineFormat.commentTime(c.time)).font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .contextMenu {
            if canPost { Button("回复", systemImage: "arrowshape.turn.up.left") { replyTo = c } }
            Button("复制", systemImage: "doc.on.doc") { copy(c.content) }
            if client?.supports("coda.comments@1", "deleteComment") == true,
               accounts.activeAccount(for: sourceID)?.nickname == c.nickname {
                Button("删除", systemImage: "trash", role: .destructive) { Task { await delete(c) } }
            }
        }
    }

    private var composer: some View {
        VStack(spacing: 6) {
            if let replyTo {
                HStack {
                    Text("回复 @\(replyTo.nickname)").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button { self.replyTo = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            HStack {
                TextField("说点什么…", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                Button {
                    Task { await post() }
                } label: {
                    if posting { ProgressView().controlSize(.small) } else { Text("发送") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(posting || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(12)
        .background(.bar)
    }

    // MARK: Loading

    private func reload() async {
        guard !sourceID.isEmpty else { return }
        let target = sourceID
        state = .loading
        hot = []
        comments = []
        total = nil
        hasMore = false
        do {
            var resolved = matched[target]
            if resolved == nil {
                resolved = try await CrossPlatformMatcher.match(track, on: target)
                if let resolved { matched[target] = resolved }
            }
            guard target == sourceID else { return }
            guard let resolved, let client else {
                state = .failed("在\(plugins.platform(target)?.name ?? target)没有找到这首歌")
                return
            }
            let value = try await client.comments(resolved.pluginShape, sort: sort, offset: 0, limit: 30)
            guard target == sourceID else { return }
            apply(value, append: false)
            state = .loaded
        } catch {
            guard target == sourceID else { return }
            state = error.onlineState
        }
    }

    private func loadMore() async {
        guard hasMore, !loadingMore, let song, let client else { return }
        loadingMore = true
        defer { loadingMore = false }
        let before = sort == "latest" ? comments.last?.time : nil
        if let value = try? await client.comments(song.pluginShape, sort: sort, offset: comments.count, limit: 30, before: before) {
            apply(value, append: true)
        } else {
            hasMore = false
        }
    }

    private func apply(_ value: JSONValue, append: Bool) {
        let fresh = (value["comments"]?.arrayValue ?? []).map(RemoteComment.init(json:))
        if !append {
            hot = (value["hotComments"]?.arrayValue ?? []).map(RemoteComment.init(json:))
            comments = fresh
        } else {
            let known = Set(comments.map(\.id))
            comments += fresh.filter { !known.contains($0.id) }
        }
        if let t = value["total"]?.intValue { total = t }
        hasMore = (value["hasMore"]?.boolValue ?? (fresh.count >= 30)) && !fresh.isEmpty
    }

    private func like(_ c: RemoteComment, hot isHot: Bool) async {
        guard let song, let client else { return }
        let target = !c.liked
        replace(c.toggledLike())
        do {
            try await client.likeComment(song.pluginShape, id: c.id, liked: target)
        } catch {
            replace(c)
            PluginUI.shared.toast(error.localizedDescription)
        }
    }

    private func replace(_ c: RemoteComment) {
        if let i = hot.firstIndex(where: { $0.id == c.id }) { hot[i] = c }
        if let i = comments.firstIndex(where: { $0.id == c.id }) { comments[i] = c }
    }

    private func post() async {
        guard let song, let client else { return }
        posting = true
        defer { posting = false }
        do {
            try await client.postComment(song.pluginShape, content: draft.trimmingCharacters(in: .whitespacesAndNewlines), replyTo: replyTo?.id)
            draft = ""
            replyTo = nil
            PluginUI.shared.toast("评论已发送")
            sort = "latest"
            await reload()
        } catch {
            PluginUI.shared.toast(error.localizedDescription)
        }
    }

    private func delete(_ c: RemoteComment) async {
        guard let song, let client else { return }
        do {
            try await client.deleteComment(song.pluginShape, id: c.id)
            hot.removeAll { $0.id == c.id }
            comments.removeAll { $0.id == c.id }
        } catch {
            PluginUI.shared.toast(error.localizedDescription)
        }
    }

    private func copy(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

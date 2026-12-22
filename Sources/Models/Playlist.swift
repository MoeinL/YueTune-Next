import Foundation

struct Playlist: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String
    var trackIDs: [UUID] = []
    var dateCreated: Date = Date()
    /// The library's 「我喜欢的音乐」 list.
    var isFavorites: Bool? = nil
}

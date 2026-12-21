import Foundation

struct Playlist: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String
    var trackIDs: [UUID] = []
    var dateCreated: Date = Date()
}

import Foundation

/// Creates and resolves security-scoped bookmarks with the right options per platform.
enum SecurityScopedBookmark {

    static func create(for url: URL) throws -> Data {
        #if os(macOS)
        do {
            return try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                        includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            // Unsandboxed / ad-hoc builds may refuse security-scoped bookmarks.
            return try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        #else
        return try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        #endif
    }

    /// Resolves `data`. `isStale` tells the caller to re-create the bookmark.
    static func resolve(_ data: Data) throws -> (url: URL, isStale: Bool) {
        var stale = false
        #if os(macOS)
        let url: URL
        do {
            url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        } catch {
            url = try URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        }
        #else
        let url = try URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        #endif
        return (url, stale)
    }
}

/// Keeps `startAccessingSecurityScopedResource` balanced for URLs that stay
/// open for a while (e.g. the file that is currently playing).
@MainActor
final class SecurityScopeKeeper {
    private var counts: [URL: Int] = [:]

    func retain(_ url: URL) {
        if let count = counts[url] {
            counts[url] = count + 1
        } else {
            // Returns false for URLs that are not security scoped; that is fine.
            _ = url.startAccessingSecurityScopedResource()
            counts[url] = 1
        }
    }

    func release(_ url: URL) {
        guard let count = counts[url] else { return }
        if count <= 1 {
            counts[url] = nil
            url.stopAccessingSecurityScopedResource()
        } else {
            counts[url] = count - 1
        }
    }

    func releaseAll() {
        for url in counts.keys { url.stopAccessingSecurityScopedResource() }
        counts.removeAll()
    }
}

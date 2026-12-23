import Foundation

/// Where a lyrics candidate came from.
enum LyricsOrigin: String, Codable, Sendable {
    /// Lyrics the user imported for this track (always wins).
    case imported
    /// Sidecar / embedded lyrics of a local file.
    case local
    /// `getLyrics` of the song's own platform (exact song).
    case ownSource
    /// Another platform's lyrics for a matched song.
    case crossSource
    /// AMLL TTML DB (community word-by-word TTML).
    case amll
    /// LRCLIB (lrclib.net): open fallback database, ranked low.
    case lrclib
}

/// Ranks lyrics candidates: word timing > line timing > unsynced, a
/// translation helps, the timeline has to fit the track's duration, and the
/// song match has to be good.
enum LyricsScoring {

    /// - Parameters:
    ///   - matchScore: `SongMatcher.score` of the matched song (ignored for
    ///     exact / local origins).
    ///   - trackDuration: the playing track's duration in seconds (0 = unknown).
    static func score(_ lyrics: Lyrics, origin: LyricsOrigin, matchScore: Double = 0, trackDuration: TimeInterval) -> Double {
        if lyrics.isEmpty { return -1000 }
        if origin == .imported { return 1000 }
        var score = 0.0

        if lyrics.metadata["instrumental"] != nil {
            // Instrumental markers are only trusted from the song's own source.
            return origin == .ownSource || origin == .local ? 30 : 5
        }

        // Timing quality.
        if lyrics.hasWordTiming { score += 40 } else if lyrics.isSynced { score += 20 } else { score += 5 }

        // Extras.
        if lyrics.hasTranslation { score += 10 }
        if lyrics.hasRomanization { score += 3 }
        if lyrics.hasBackgroundVocals || lyrics.hasDuet { score += 2 }

        // Content size: a handful of lines is usually a stub ("作词：…").
        let count = lyrics.textLineCount
        if count < 3 { score -= 15 } else if count < 6 { score -= 5 }

        // Timeline vs. track duration.
        if trackDuration > 30, lyrics.isSynced {
            let last = lyrics.lastLineTime
            if last > trackDuration + 10 { score -= 25 }                 // another (longer) version
            else if last < trackDuration * 0.45 { score -= 15 }          // excerpt / wrong song
            else { score += 8 }
        }

        switch origin {
        case .ownSource: score += 6
        case .amll: score += 5
        case .local: score += 4
        case .crossSource: score += max(0, min(matchScore, 8) - 3.5) * 2
        case .lrclib: score -= 10
        case .imported: break
        }
        return score
    }

    /// Short Chinese tags for the source picker (逐字 · 翻译 · 罗马音).
    static func badges(_ lyrics: Lyrics) -> [String] {
        var out: [String] = []
        if lyrics.metadata["instrumental"] != nil { return ["纯音乐"] }
        if lyrics.hasWordTiming { out.append("逐字") } else if lyrics.isSynced { out.append("逐行") } else { out.append("无时间轴") }
        if lyrics.hasTranslation { out.append("翻译") }
        if lyrics.hasRomanization { out.append("罗马音") }
        if lyrics.hasDuet { out.append("对唱") }
        if lyrics.hasBackgroundVocals { out.append("和声") }
        return out
    }
}

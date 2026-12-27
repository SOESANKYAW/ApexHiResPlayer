import Foundation

/// Writes lyrics as a real "Song.lrc" next to "Song.flac" in the app's music folder, so they show in Finder
/// and the Files app and travel with the music to a Mac or another player. The audio file is never touched.
enum LyricsFiles {
    enum SaveError: LocalizedError {
        case cueTrack, writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .cueTrack:
                return "This song is part of one big album file split by a CUE sheet. A .lrc file next to it would cover the whole album, so lyrics for single CUE tracks stay in the app."
            case .writeFailed(let reason):
                return "Couldn't write the lyrics file: \(reason)"
            }
        }
    }

    /// Where the file goes: an existing .lrc for this song (any letter case), or "<song name>.lrc".
    static func url(for track: Track) -> URL? {
        guard !track.isCueTrack else { return nil }
        if let existing = existing(for: track) { return existing }
        let base = (track.fileName as NSString).deletingPathExtension
        return track.url.deletingLastPathComponent().appendingPathComponent(base + ".lrc")
    }

    static func existing(for track: Track) -> URL? {
        LyricsLoader.lrcFile(forAudioPath: track.filePath)
    }

    /// Standard LRC with title, artist and album tags on top. Synced lyrics keep their times.
    static func text(_ lyrics: Lyrics, for track: Track) -> String {
        var header: [String] = []
        if let t = track.title, !t.isEmpty { header.append("[ti:\(t)]") }
        if let a = track.artist ?? track.albumArtist, !a.isEmpty { header.append("[ar:\(a)]") }
        if let al = track.album, !al.isEmpty { header.append("[al:\(al)]") }
        let body: String
        if lyrics.isSynced {
            body = LRCWriter.text(lyrics.lines.map { (time: $0.time ?? 0, text: $0.text) })
        } else {
            body = lyrics.lines.map(\.text).joined(separator: "\n")
        }
        return (header + [body]).joined(separator: "\n") + "\n"
    }

    /// Writes the file (UTF-8). Returns its name.
    @discardableResult
    static func save(_ lyrics: Lyrics, for track: Track) throws -> String {
        guard let url = url(for: track) else { throw SaveError.cueTrack }
        do {
            try Data(text(lyrics, for: track).utf8).write(to: url, options: .atomic)
        } catch {
            throw SaveError.writeFailed(error.localizedDescription)
        }
        return url.lastPathComponent
    }
}

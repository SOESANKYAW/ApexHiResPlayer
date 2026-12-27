import Foundation
import Observation

/// Where the app keeps what is the user's own (playlists, favourites, covers, lyrics, the queue).
enum AppFolder {
    static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
}

/// Tracks non-blocking storage write failures so disk-full (`ENOSPC`) or permission errors are surfaced
/// cleanly in the UI instead of silently dropping Playlists, Favourites, EQ profiles, or Library caches.
@Observable
final class StorageHealthMonitor {
    static let shared = StorageHealthMonitor()
    var lastWriteError: String?

    func clear() {
        lastWriteError = nil
    }
}

extension StorageHealthMonitor: @unchecked Sendable {}

enum SafeAtomicWriter {
    @discardableResult
    static func write(_ data: Data, to url: URL, label: String, allowEmpty: Bool = false) -> Bool {
        do {
            let parent = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            if !allowEmpty && !data.isEmpty {
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
                guard size > 0 else {
                    reportFailure("Saved \(label) produced an empty 0-byte file.")
                    return false
                }
            }
            return true
        } catch {
            reportFailure("Couldn't save \(label): \(error.localizedDescription)")
            return false
        }
    }

    private static func reportFailure(_ message: String) {
        DispatchQueue.main.async {
            StorageHealthMonitor.shared.lastWriteError = message
        }
    }
}

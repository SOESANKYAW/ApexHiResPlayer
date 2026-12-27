import Darwin
import Foundation
import Observation

/// Linked external music folders (especially useful on Mac for `~/Music` or external SSDs):
/// plays FLAC, ALAC, WAV, AIFF and DSD directly in place via security-scoped bookmarks without copying files.
struct LinkedFolder: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var displayPath: String
    var bookmarkData: Data
}

@Observable
final class ExternalFolderStore {
    static let shared = ExternalFolderStore()

    private(set) var folders: [LinkedFolder] = []
    @ObservationIgnored private var activeURLs: [UUID: URL] = [:]
    /// Copy of `folders` guarded by `lock`, because library scans read it off the main thread.
    @ObservationIgnored private var folderSnapshot: [LinkedFolder] = []
    @ObservationIgnored private let lock = NSLock()

    private static var storeURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("external-folders.json")
    }

    private init() {
        if let data = try? Data(contentsOf: Self.storeURL),
           let decoded = try? JSONDecoder().decode([LinkedFolder].self, from: data) {
            folders = decoded
            folderSnapshot = decoded
            restoreAllBookmarks()
        }
    }

    /// On Mac Catalyst (with `com.apple.security.assets.music.read-write`), resolves the real POSIX `~/Music`
    /// directory (not the App Sandbox container) and links it in place with 1 click.
    @discardableResult
    func linkMacUserMusicFolder() -> Bool {
        #if targetEnvironment(macCatalyst)
        let realHome: String
        if let pw = getpwuid(getuid()), let dirPtr = pw.pointee.pw_dir {
            realHome = String(cString: dirPtr)
        } else {
            realHome = NSHomeDirectory()
        }
        let musicURL = URL(fileURLWithPath: realHome, isDirectory: true).appendingPathComponent("Music", isDirectory: true)
        guard FileManager.default.fileExists(atPath: musicURL.path) else {
            StorageHealthMonitor.shared.lastWriteError = "Couldn't find ~/Music at \(musicURL.path)."
            return false
        }
        return addFolder(musicURL)
        #else
        return false
        #endif
    }

    @discardableResult
    func addFolder(_ url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let stdPath = url.standardizedFileURL.path
        if folders.contains(where: { $0.displayPath == stdPath }) {
            return true
        }

        do {
            let bookmark = try Self.makeBookmark(for: url)
            let entry = LinkedFolder(
                id: previousID(forPath: stdPath) ?? UUID(),
                name: url.lastPathComponent.isEmpty ? "Music Folder" : url.lastPathComponent,
                displayPath: stdPath,
                bookmarkData: bookmark
            )
            _ = activateBookmark(for: entry)
            setFolders(folders + [entry])
            save()
            return true
        } catch {
            StorageHealthMonitor.shared.lastWriteError = "Couldn't link folder \(url.lastPathComponent): \(error.localizedDescription)"
            return false
        }
    }

    /// IDs of unlinked folders by path. Favourites, play counts, playlists and picked lyrics are saved under
    /// "ext:<UUID>/…", so a folder linked again gets its old ID back and keeps them.
    private static let unlinkedKey = "unlinkedFolderIDs"

    private func previousID(forPath path: String) -> UUID? {
        guard let saved = UserDefaults.standard.dictionary(forKey: Self.unlinkedKey)?[path] as? String,
              let id = UUID(uuidString: saved), !folders.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    private func rememberID(of folder: LinkedFolder) {
        var saved = UserDefaults.standard.dictionary(forKey: Self.unlinkedKey) ?? [:]
        saved[folder.displayPath] = folder.id.uuidString
        UserDefaults.standard.set(saved, forKey: Self.unlinkedKey)
    }

    func removeFolder(id: UUID) {
        if let folder = folders.first(where: { $0.id == id }) { rememberID(of: folder) }
        lock.withLock {
            if let active = activeURLs.removeValue(forKey: id) {
                active.stopAccessingSecurityScopedResource()
            }
        }
        setFolders(folders.filter { $0.id != id })
        save()
    }

    /// Main thread only (the UI observes `folders`).
    private func setFolders(_ new: [LinkedFolder]) {
        folders = new
        lock.withLock { folderSnapshot = new }
    }

    private static func makeBookmark(for url: URL) throws -> Data {
        #if targetEnvironment(macCatalyst)
        if let scoped = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
            return scoped
        }
        #endif
        return try url.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// The name shown for a linked folder's own path ("ext:<UUID>"), or nil for any other path.
    func linkedFolderName(forPath path: String) -> String? {
        guard path.hasPrefix("ext:"), let id = UUID(uuidString: String(path.dropFirst(4))) else { return nil }
        return lock.withLock { folderSnapshot.first { $0.id == id }?.name }
    }

    func activeRootURLs() -> [(id: UUID, name: String, url: URL)] {
        var result: [(UUID, String, URL)] = []
        for entry in lock.withLock({ folderSnapshot }) {
            if let u = resolvedURL(for: entry.id) ?? activateBookmark(for: entry) {
                result.append((entry.id, entry.name, u))
            }
        }
        return result
    }

    /// Resolves `ext:<UUID>/<relativeSubpath>` back to its on-disk `URL`.
    func resolveExtPath(_ path: String) -> URL? {
        guard path.hasPrefix("ext:") else { return nil }
        let rest = String(path.dropFirst(4))
        guard let slash = rest.firstIndex(of: "/") else {
            guard let id = UUID(uuidString: rest) else { return nil }
            return resolvedURL(for: id)
        }
        let idStr = String(rest[..<slash])
        let sub = String(rest[rest.index(after: slash)...])
        guard let id = UUID(uuidString: idStr), let root = resolvedURL(for: id) else { return nil }
        return root.appendingPathComponent(sub)
    }

    private func resolvedURL(for id: UUID) -> URL? {
        lock.withLock { activeURLs[id] }
    }

    private func restoreAllBookmarks() {
        for entry in folders {
            _ = activateBookmark(for: entry)
        }
    }

    @discardableResult
    private func activateBookmark(for entry: LinkedFolder) -> URL? {
        var stale = false
        #if targetEnvironment(macCatalyst)
        // Plain resolution second: `makeBookmark` may have had to save a minimal bookmark.
        let attempts: [URL.BookmarkResolutionOptions] = [[.withSecurityScope], []]
        #else
        let attempts: [URL.BookmarkResolutionOptions] = [[]]
        #endif
        var found: URL?
        for options in attempts where found == nil {
            stale = false
            found = try? URL(
                resolvingBookmarkData: entry.bookmarkData,
                options: options,
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
        }
        guard let resolved = found else {
            let fallback = URL(fileURLWithPath: entry.displayPath)
            guard FileManager.default.fileExists(atPath: fallback.path) else { return nil }
            lock.withLock { activeURLs[entry.id] = fallback }
            return fallback
        }
        _ = resolved.startAccessingSecurityScopedResource()
        lock.withLock { activeURLs[entry.id] = resolved }
        if stale, let fresh = try? Self.makeBookmark(for: resolved) {
            // The folder moved or the system changed: save a fresh bookmark now, while this one still works.
            let path = resolved.standardizedFileURL.path
            DispatchQueue.main.async { [self] in
                refreshBookmark(id: entry.id, data: fresh, path: path)
            }
        }
        return resolved
    }

    private func refreshBookmark(id: UUID, data: Data, path: String) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        var updated = folders
        updated[index].bookmarkData = data
        updated[index].displayPath = path
        setFolders(updated)
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(folders) else { return }
        SafeAtomicWriter.write(data, to: Self.storeURL, label: "linked folders", allowEmpty: true)
    }
}

extension ExternalFolderStore: @unchecked Sendable {}

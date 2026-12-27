import Foundation
import Observation
import UIKit

/// Songs you hearted, newest first. Saved in Application Support/favourites.json by song path (the same paths
/// playlists use), so they survive rescans and reinstalls, and a moved file is found again like a playlist entry.
@Observable
final class FavouritesStore {
    static let shared = FavouritesStore()

    /// Newest first.
    private(set) var paths: [String] = []
    @ObservationIgnored private var lookup: Set<String> = []
    @ObservationIgnored private let saveQueue = DispatchQueue(label: "favourites.save", qos: .utility)

    @ObservationIgnored private let fileURL: URL

    init(directory: URL = AppFolder.support) {
        fileURL = directory.appendingPathComponent("favourites.json")
        reload()
    }

    func reload() {
        saveQueue.sync {}
        paths = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        lookup = Set(paths)
    }

    func flush() { saveQueue.sync {} }

    /// Favourites from a backup go below the ones here. Returns how many were new.
    @discardableResult
    func merge(_ incoming: [String]) -> Int {
        let new = incoming.filter { lookup.insert($0).inserted }
        guard !new.isEmpty else { return 0 }
        paths.append(contentsOf: new)
        save()
        return new.count
    }

    func contains(_ track: Track) -> Bool {
        // Reading `paths` makes views that ask this redraw when favourites change.
        _ = paths.count
        return lookup.contains(track.relativePath)
    }

    func allContained(_ tracks: [Track]) -> Bool {
        !tracks.isEmpty && tracks.allSatisfy { contains($0) }
    }

    func toggle(_ track: Track) {
        if contains(track) { remove([track]) } else { add([track]) }
        #if !targetEnvironment(macCatalyst)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    func add(_ tracks: [Track]) {
        let new = tracks.map(\.relativePath).filter { !lookup.contains($0) }
        guard !new.isEmpty else { return }
        // Keep the album order when hearting a whole album, newest batch on top.
        paths.insert(contentsOf: new, at: 0)
        lookup.formUnion(new)
        save()
    }

    func remove(_ tracks: [Track]) {
        let gone = Set(tracks.map(\.relativePath))
        guard !gone.isDisjoint(with: lookup) else { return }
        paths.removeAll { gone.contains($0) }
        lookup.subtract(gone)
        save()
    }

    private func save() {
        let list = paths
        let url = fileURL
        saveQueue.async {
            if let data = try? JSONEncoder().encode(list) {
                SafeAtomicWriter.write(data, to: url, label: "favourites", allowEmpty: true)
            }
        }
    }
}

/// Only mutated on the main thread; saving hands a copy to a background queue.
extension FavouritesStore: @unchecked Sendable {}

/// Asks the screen in front to show Track Details (a context menu can't present a sheet itself).
@Observable
final class TrackDetailsRequest {
    static let shared = TrackDetailsRequest()
    var track: Track?
}

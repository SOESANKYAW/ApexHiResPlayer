import SwiftUI
import UIKit

/// The letter a name is filed under in the A–Z strip: A to Z (accents ignored, so "Édith" is under E),
/// あ for Japanese, က for Burmese, # for numbers, symbols and other scripts.
enum IndexLetter {
    static func key(for name: String) -> String {
        guard let first = name.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.first else { return "#" }
        let v = first.value
        if (0x1000...0x109F).contains(v) || (0xAA60...0xAA7F).contains(v) || (0xA9E0...0xA9FF).contains(v) {
            return "က"
        }
        if (0x3040...0x30FF).contains(v) || (0x31F0...0x31FF).contains(v) || (0x4E00...0x9FFF).contains(v)
            || (0xFF66...0xFF9F).contains(v) {
            return "あ"
        }
        let folded = String(first).folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive],
                                           locale: nil).uppercased()
        if let c = folded.unicodeScalars.first, (65...90).contains(c.value) { return String(c) }
        return "#"
    }

    /// The first item for each letter, in list order, so the strip matches how the list is sorted.
    static func firstIDs<Item, ID: Hashable>(_ items: [Item], id: (Item) -> ID, name: (Item) -> String)
        -> [(key: String, id: ID)] {
        var seen: Set<String> = []
        var out: [(key: String, id: ID)] = []
        for item in items {
            let letter = key(for: name(item))
            if seen.insert(letter).inserted { out.append((letter, id(item))) }
        }
        return out
    }

    /// Lists shorter than this scroll easily without a strip.
    static let minimumItems = 50
}

/// The letter strip down the right edge. Tap or slide along it to jump; a big letter shows while sliding.
struct AlphabetIndexBar: View {
    let keys: [String]
    var onSelect: (String) -> Void

    @State private var current: String?
    private let feedback = UISelectionFeedbackGenerator()

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                ForEach(keys, id: \.self) { key in
                    Text(key)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: 20, height: barHeight(geo.size.height))
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        let height = barHeight(geo.size.height)
                        let top = (geo.size.height - height) / 2
                        let fraction = (value.location.y - top) / max(height, 1)
                        let index = min(keys.count - 1, max(0, Int(fraction * CGFloat(keys.count))))
                        let key = keys[index]
                        if key != current {
                            current = key
                            feedback.selectionChanged()
                            onSelect(key)
                        }
                    }
                    .onEnded { _ in
                        withAnimation(.easeOut(duration: 0.2)) { current = nil }
                    }
            )
        }
        .frame(width: 20)
        .overlay(alignment: .trailing) {
            if let current {
                Text(current)
                    .font(.system(size: 40, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 72, height: 72)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Theme.accent.opacity(0.9)))
                    .offset(x: -90)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .accessibilityHidden(true)
    }

    /// About 16 points per letter, never taller than the space available.
    private func barHeight(_ available: CGFloat) -> CGFloat {
        min(available - 16, CGFloat(keys.count) * 16)
    }
}

import AVFoundation
import Combine
import SwiftUI
import UIKit

/// Tap along with the song to time lyrics: each mark gives the next line the time being heard.
/// Works for any language, because it is your ear, not a speech model, that decides.
/// Opened with existing times (Edit Timing), it starts in Check Timing so single lines can be fixed.
/// Every tap is kept as a draft at once (Continue Syncing), so closing the window loses nothing. Saved when all
/// lines are timed as the song's own lyrics (standard LRC), so it works offline and Remove Lyrics undoes it.
struct LyricsSyncView: View {
    let track: Track
    var onSave: () -> Void

    @Environment(PlayerController.self) private var player
    @Environment(\.dismiss) private var dismiss
    /// A phone on its side: little height, so the controls share rows and the lyrics keep the middle.
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    private var short: Bool { verticalSizeClass == .compact }

    /// One line, or an instrumental gap (no text) that ends the previous line's highlight.
    struct Item: Identifiable, Equatable {
        let id = UUID()
        var text: String
        var time: Double?
        var isGap: Bool { text.isEmpty }
    }

    /// A step Undo can take back, and where to listen again afterwards.
    private struct Step {
        var items: [Item]
        var listenFrom: Double?
    }

    @State private var items: [Item]
    @State private var history: [Step] = []
    @State private var reviewing: Bool
    @State private var touched = false
    @State private var scrubValue: Double = 0
    @State private var isScrubbing = false
    /// The window has been started (Start, play or a mark): the Start button gives way to Mark Line.
    @State private var started = false
    @State private var confirmStartOver = false
    /// Slower playback for timing (same pitch), on its own player: the main (bit-perfect) one is paused meanwhile.
    @State private var speed: Double = 1
    @State private var slow: SlowSyncPlayer?
    @State private var canSlow = false
    /// The time being heard and the time shown, read ten times a second.
    @State private var heard: Double = 0
    @State private var shown: Double = 0
    /// Opened from finished synced lyrics (Edit Timing): Cancel keeps them as they were.
    private let editsSynced: Bool

    /// People tap a little after they hear the line start.
    private let reaction = 0.15
    private let ticker = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    /// Fresh timing: the lines without times, blank lines left out (use ♪ Gap for breaks). With a draft, the
    /// times of lines that are still the same are kept.
    init(track: Track, lines: [String], draft: LyricsSyncDraft? = nil, onSave: @escaping () -> Void) {
        self.track = track
        self.onSave = onSave
        let list: [Item]
        if let draft {
            list = LyricsSyncDraft.reconcile(draft.items, with: lines).map { Item(text: $0.text, time: $0.time) }
        } else {
            list = lines.map { Item(text: $0, time: nil) }
        }
        _items = State(initialValue: list)
        _reviewing = State(initialValue: false)
        editsSynced = false
    }

    /// Edit Timing: synced lyrics with their times, opened in Check Timing. Blank lines become gaps.
    init(track: Track, synced: Lyrics, onSave: @escaping () -> Void) {
        self.track = track
        self.onSave = onSave
        let list = synced.lines.map { Item(text: $0.text.trimmingCharacters(in: .whitespaces), time: $0.time ?? 0) }
        _items = State(initialValue: list)
        _reviewing = State(initialValue: true)
        editsSynced = true
    }

    /// The first line without a time: the one Mark Line times next.
    private var next: Int { items.firstIndex { $0.time == nil } ?? items.count }
    private var isDone: Bool { next >= items.count }
    private var lineCount: Int { items.filter { !$0.isGap }.count }
    private var timedCount: Int { items.filter { !$0.isGap && $0.time != nil }.count }
    private var linesLeft: Int { lineCount - timedCount }
    private var hasProgress: Bool { items.contains { $0.time != nil } }
    private var isPlaying: Bool { slow?.isPlaying ?? player.isPlaying }
    private var duration: Double { slow?.duration ?? player.duration }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                scrubber
                    .padding(.horizontal, 20)
                    .padding(.top, 6)
                if short {
                    HStack(spacing: 16) {
                        transport
                        if canSlow { speedPicker }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 2)
                } else {
                    transport
                        .padding(.vertical, 6)
                    if canSlow { speedPicker.padding(.horizontal, 20).padding(.bottom, 6) }
                }
                Divider()
                if reviewing {
                    review
                } else {
                    marking
                }
            }
            .background(keyCommands)
            .navigationTitle(reviewing ? "Check" : "Sync Lyrics")  // short: fits beside "Save 5 of 12" on a phone
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCloseButton(title: editsSynced ? "Cancel" : "Close") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isDone || editsSynced ? "Save" : "Save \(timedCount) of \(lineCount)") { save() }
                        .dimmedOff(editsSynced ? !touched : !hasProgress)
                }
                if !editsSynced {
                    ToolbarItem(placement: .secondaryAction) {
                        Button(role: .destructive) { confirmStartOver = true } label: {
                            Label("Start Over", systemImage: "arrow.counterclockwise")
                        }
                        .dimmedOff(!hasProgress)
                    }
                }
            }
            .confirmationDialog("Start over?", isPresented: $confirmStartOver, titleVisibility: .visible) {
                Button("Clear All Times", role: .destructive) { startOver() }
            } message: {
                Text("The times of all \(lineCount) lines are cleared, and timing starts again from 0:00. The lyrics stay.")
            }
        }
        // Half a song of tapping shouldn't vanish with a stray swipe (it is kept as a draft anyway).
        .interactiveDismissDisabled(touched)
        .onAppear {
            player.lyricsSyncOpen = true
            canSlow = SlowSyncPlayer.canPlay(track, player: player)
            if !editsSynced {
                // A clear start: paused at 0:00 (or just before the last timed line), the Start button waiting.
                if player.isPlaying { player.pause() }
                let last = items[..<next].last { $0.time != nil }?.time
                seek(to: last.map { max(0, $0 - 3) } ?? 0)
            }
            readClock()
        }
        .onDisappear {
            backToNormalSpeed()
            player.lyricsSyncOpen = false
        }
        .onReceive(ticker) { _ in readClock() }
        // The main player started from elsewhere (lock screen, headphones): never two players at once.
        .onChange(of: player.isPlaying) { _, playing in
            if playing, slow != nil { backToNormalSpeed(keepPlaying: true) }
        }
        .onChange(of: items) { _, _ in keepDraft() }
        // iPad and Mac: a page-sized window, so more lines show above and below the one being marked.
        .presentationSizing(.page)
    }

    // MARK: Clock (the main player, or the slow one)

    private func readClock() {
        if let slow {
            shown = slow.position
            heard = slow.audiblePosition
        } else {
            shown = player.position
            heard = player.audiblePosition
        }
    }

    private func togglePlay() {
        guard hasThisSongsClock else { return }
        started = true
        if let slow {
            slow.isPlaying ? slow.pause() : slow.play()
        } else {
            player.togglePlayPause()
        }
    }

    private func play() {
        guard hasThisSongsClock else { return }
        if let slow {
            if !slow.isPlaying { slow.play() }
        } else if !player.isPlaying {
            player.togglePlayPause()
        }
    }

    private func seek(to seconds: Double) {
        // Never move another song that the main player went on to.
        guard hasThisSongsClock else { return }
        let t = min(max(0, seconds), max(0, duration - 0.5))
        if let slow { slow.seek(to: t) } else { player.seek(to: t) }
        shown = t
        heard = t
    }

    private func skip(_ seconds: Double) {
        seek(to: shown + seconds)
    }

    /// 1×: the main player. Slower: its own player at the place heard now, the main one paused.
    private func setSpeed(_ newSpeed: Double) {
        guard newSpeed != speed else { return }
        if newSpeed >= 1 {
            backToNormalSpeed(keepPlaying: isPlaying)
            speed = 1
            return
        }
        if let slow {
            slow.setRate(newSpeed)
        } else {
            let wasPlaying = player.isPlaying
            let at = player.audiblePosition
            guard let made = SlowSyncPlayer(track: track, rate: newSpeed) else {
                canSlow = false
                return
            }
            if wasPlaying { player.pause() }
            made.seek(to: at)
            if wasPlaying { made.play() }
            slow = made
            // Never two players: the main one starting (lock screen, another device, after a call) silences this
            // one at once, and takes over at the place heard if it is still this song.
            let song = track.id
            player.mainStartsPlaying = { [weak made, weak player] in
                guard let made, let player, !made.handedOver else { return }
                let at = min(made.audiblePosition, max(0, made.duration - 0.5))
                made.stop()
                made.handedOver = true
                if player.current?.track.id == song {
                    DispatchQueue.main.async { player.seek(to: at) }
                }
            }
        }
        speed = newSpeed
        readClock()
    }

    /// The main player takes over again at the place heard, playing or paused as the slow one was.
    private func backToNormalSpeed(keepPlaying: Bool? = nil) {
        player.mainStartsPlaying = nil
        guard let slow else { return }
        self.slow = nil
        speed = 1
        // The main player already took over (it started on its own): leave it as it is.
        guard !slow.handedOver else { return }
        // Not the very end: that would end the song and start the next one.
        let at = min(slow.audiblePosition, max(0, slow.duration - 0.5))
        let playing = keepPlaying ?? slow.isPlaying
        slow.stop()
        guard isMainOnThisSong else { return }
        player.seek(to: at)
        if playing, !player.isPlaying { player.togglePlayPause() }
    }

    /// False when the main player went on to another song (queue, another device): its time is not this song's.
    private var isMainOnThisSong: Bool { player.current?.track.id == track.id }

    /// The clock that times this song: the slow player, or the main one while it is on this song.
    private var hasThisSongsClock: Bool {
        Self.hasThisSongsClock(slowActive: slow != nil, mainIsOnThisSong: isMainOnThisSong)
    }

    static func hasThisSongsClock(slowActive: Bool, mainIsOnThisSong: Bool) -> Bool {
        slowActive || mainIsOnThisSong
    }

    // MARK: Shared controls

    private var scrubber: some View {
        VStack(spacing: 2) {
            Slider(value: Binding(get: { isScrubbing ? scrubValue : shown },
                                  set: { scrubValue = $0 }),
                   in: 0...max(1, duration),
                   onEditingChanged: { editing in
                       if editing { scrubValue = shown }
                       isScrubbing = editing
                       if slow == nil { player.setScrubbing(editing) }
                       if !editing { seek(to: scrubValue) }
                   })
            HStack {
                Text(formatTime(isScrubbing ? scrubValue : shown))
                Spacer()
                Text("-" + formatTime(max(0, duration - (isScrubbing ? scrubValue : shown))))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private var transport: some View {
        HStack(spacing: 34) {
            Button { skip(-5) } label: { Image(systemName: "gobackward.5").frame(minWidth: 44, minHeight: 44) }
                .accessibilityLabel("Back 5 seconds")
            Button { togglePlay() } label: {
                Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: short ? 40 : 50))
            }
            .accessibilityLabel(isPlaying ? "Pause" : "Play")
            Button { skip(5) } label: { Image(systemName: "goforward.5").frame(minWidth: 44, minHeight: 44) }
                .accessibilityLabel("Forward 5 seconds")
        }
        .font(.title2)
    }

    private var speedPicker: some View {
        Picker("Speed", selection: Binding(get: { speed }, set: { setSpeed($0) })) {
            Text("1×").tag(1.0)
            Text("0.75×").tag(0.75)
            Text("0.5×").tag(0.5)
        }
        .pickerStyle(.segmented)
        .accessibilityLabel("Playback speed, same pitch")
    }

    /// Keyboard (Mac, and iPad with a keyboard): Space or Return marks, Delete undoes, ← → move 3 s, P plays.
    /// UIKit key commands that come before the system's own use of these keys, so a focused button can't take
    /// Space or Return and the arrows don't move focus or scroll (SwiftUI's keyboardShortcut doesn't ask for that).
    private var keyCommands: some View {
        // Keys do nothing while the Start Over dialog is open (they belong to it); back when it closes.
        SyncKeyCatcher(isActive: !confirmStartOver) { key in
            switch SyncKey.action(for: key, reviewing: reviewing, started: started, playing: isPlaying) {
            case .begin: begin()
            case .mark: mark()
            case .togglePlay: togglePlay()
            case .undo: undo()
            case .skip(let seconds): skip(seconds)
            case .none: break
            }
        }
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    // MARK: Marking

    private var marking: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            markingRow(index: index, item: item)
                                .id(item.id)
                        }
                        if isDone {
                            Text("All lines are timed. Tap Save, or Check to fine-tune.")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(Theme.accent)
                                .id("done")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                }
                // A tap anywhere in the lyrics marks the line, like the big button (timed lines: see the row).
                .contentShape(Rectangle())
                .onTapGesture { tapToMark() }
                .onAppear { follow(proxy, animated: false) }
                .onChange(of: next) { _, _ in follow(proxy, animated: true) }
            }

            if short {
                HStack(spacing: 10) {
                    mainButton(height: 52)
                    actionButtons.frame(maxWidth: 360)
                }
                .padding(.horizontal, 20)
                .padding(.top, 6)
            } else {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 6)
                mainButton(height: 72)
                    .padding(.horizontal, 20)
                actionButtons
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
            }
            #if targetEnvironment(macCatalyst)
            Text("Space or Return: mark · Delete: undo · ← →: 3 s · P: play or pause")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 8)
            #endif
            Spacer().frame(height: 12)
        }
    }

    /// Start / Continue before the first tap, then Mark Line.
    @ViewBuilder private func mainButton(height: CGFloat) -> some View {
        if !started && !isPlaying && !isDone {
            Button { begin() } label: {
                Label(hasProgress ? "Continue" : "Start", systemImage: "play.fill")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: height)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
            .dimmedOff(player.current == nil)
        } else {
            Button { mark() } label: {
                Text("Mark Line")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: height)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
            .dimmedOff(isDone || player.current == nil)
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 10) {
            Button { undo() } label: {
                Label("Undo", systemImage: "arrow.uturn.backward").frame(maxWidth: .infinity, minHeight: 30)
            }
            .dimmedOff(history.isEmpty)
            Button { markGap() } label: {
                Text("♪ Gap").frame(maxWidth: .infinity, minHeight: 30)
            }
            .dimmedOff(next == 0 || isDone || items[next - 1].isGap)
            Button { reviewing = true } label: {
                Label("Check", systemImage: "list.bullet").frame(maxWidth: .infinity, minHeight: 30)
            }
            .dimmedOff(!hasProgress)
        }
        .buttonStyle(.bordered)
    }

    private var hint: String {
        if isDone { return "\(lineCount) of \(lineCount) lines timed" }
        if !started && !isPlaying {
            return hasProgress ? "\(timedCount) of \(lineCount) timed. Continue plays from just before the last timed line."
                : "Start plays the song from 0:00. Mark each line as its singing starts."
        }
        return "\(timedCount) of \(lineCount) timed · tap anywhere when the line starts"
    }

    /// Timed lines small with their time, the next line large, the lines after it below.
    @ViewBuilder
    private func markingRow(index: Int, item: Item) -> some View {
        let isNext = index == next
        let text = item.isGap ? "♪" : item.text
        if isNext {
            Text(text)
                .font(.title.weight(.bold))
                .foregroundStyle(Theme.accent)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Next line: \(text)")
        } else if let time = item.time {
            // A timed line: tapping it continues from there (Undo brings the times back).
            Button { continueFrom(index) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(String(LRCWriter.tag(time).dropFirst().dropLast()))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(text)
                        .font(index == next - 1 ? .body.weight(.semibold) : .callout)
                        .foregroundStyle(index == next - 1 ? .primary : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Times this line again from here")
        } else {
            Text(text)
                .font(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Keeps the next line in view, a little below the top, with the last timed line above it.
    private func follow(_ proxy: ScrollViewProxy, animated: Bool) {
        let target: AnyHashable = isDone ? AnyHashable("done") : AnyHashable(items[next].id)
        if animated {
            withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(target, anchor: UnitPoint(x: 0, y: 0.3)) }
        } else {
            proxy.scrollTo(target, anchor: UnitPoint(x: 0, y: 0.3))
        }
    }

    /// Start: from 0:00, the first line waiting. Continue: from 3 s before the last timed line.
    private func begin() {
        started = true
        let last = items[..<next].last { $0.time != nil }?.time
        seek(to: last.map { max(0, $0 - 3) } ?? 0)
        play()
    }

    private func tapToMark() {
        if !started && !isPlaying { begin() } else { mark() }
    }

    private func record(listenFrom: Double?) {
        history.append(Step(items: items, listenFrom: listenFrom))
        if history.count > 200 { history.removeFirst() }
        touched = true
    }

    /// The time heard now, minus the reaction time, never before the line above or after the line below.
    private func stampTime(at index: Int) -> Double {
        let previous = items[..<index].last { $0.time != nil }?.time ?? 0
        var t = max(previous, heard - reaction, 0)
        if let following = items[(index + 1)...].first(where: { $0.time != nil })?.time {
            t = min(t, max(previous, following - 0.01))
        }
        return t
    }

    private func mark() {
        guard hasThisSongsClock, !isDone else { return }
        started = true
        readClock()
        let index = next
        let time = stampTime(at: index)
        record(listenFrom: max(0, time - 3))
        items[index].time = time
        #if !targetEnvironment(macCatalyst)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        #endif
    }

    private func markGap() {
        guard hasThisSongsClock, next > 0, !isDone else { return }
        readClock()
        let index = next
        let time = stampTime(at: index)
        record(listenFrom: max(0, time - 3))
        items.insert(Item(text: "", time: time), at: index)
        #if !targetEnvironment(macCatalyst)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    /// Takes back the last step (a mark, a gap, Continue From Here) and goes 3 seconds before it.
    private func undo() {
        guard let step = history.popLast() else { return }
        items = step.items
        touched = true
        if let t = step.listenFrom { seek(to: t) }
    }

    /// Marking continues from a timed line: its time and the times after it are cleared (Undo brings them back).
    private func continueFrom(_ index: Int) {
        guard items.indices.contains(index), let oldTime = items[index].time else { return }
        record(listenFrom: shown)
        resetTimes(from: index)
        started = true
        let before = items[..<index].last { $0.time != nil }?.time ?? 0
        seek(to: max(before, oldTime - 3, 0))
        play()
    }

    private func resetTimes(from index: Int) {
        var kept = Array(items[..<index])
        kept.append(contentsOf: items[index...].filter { !$0.isGap }.map { Item(text: $0.text, time: nil) })
        items = kept
    }

    private func startOver() {
        record(listenFrom: nil)
        history.removeAll()
        resetTimes(from: 0)
        LyricsSyncDraft.remove(for: track)
        reviewing = false
        started = false
        if slow == nil, player.isPlaying { player.pause() }
        slow?.pause()
        seek(to: 0)
    }

    // MARK: Check Timing

    /// The line playing now (shown highlighted), from the time heard.
    private var playingIndex: Int? {
        let now = heard + 0.2
        return items.lastIndex { ($0.time ?? .greatestFiniteMagnitude) <= now }
    }

    private var review: some View {
        let playing = playingIndex
        return List {
            Section {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    row(index: index, item: item, isPlaying: index == playing)
                }
            } footer: {
                Text("Tap a line to hear it from 2 seconds before. While it plays, Now sets that line to this moment; − and + move it 0.1 s (never past its neighbours). The ⋯ button continues tapping from that line, keeping the lines above."
                     + (isDone ? "" : "\n\n\(linesLeft) lines are not timed yet: tap Back to Marking to finish them."))
            }
        }
        .listStyle(.plain)
        .safeAreaInset(edge: .bottom) {
            Button(isDone ? "Back to Marking" : "Back to Marking (\(linesLeft) left)") { reviewing = false }
                .buttonStyle(.bordered)
                .frame(minHeight: 44)
                .padding(.vertical, 8)
                .dimmedOff(isDone)
                // A solid bar: the lines scroll up above it rather than showing through under it.
                .frame(maxWidth: .infinity)
                .background(.bar)
        }
    }

    private func row(index: Int, item: Item, isPlaying: Bool) -> some View {
        HStack(spacing: 4) {
            Button {
                guard let t = item.time else { return }
                started = true
                seek(to: max(0, t - 2))
                play()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.time.map { String(LRCWriter.tag($0).dropFirst().dropLast()) } ?? "not timed")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(item.isGap ? "♪" : item.text)
                        .font(isPlaying ? .body.weight(.bold) : .body)
                        .foregroundStyle(isPlaying ? Theme.accent : .primary)
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if item.time != nil {
                Button("Now") { setToNow(index) }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                Button { nudge(index, by: -0.1) } label: {
                    Image(systemName: "minus.circle").frame(width: 36, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("0.1 seconds earlier")
                Button { nudge(index, by: 0.1) } label: {
                    Image(systemName: "plus.circle").frame(width: 36, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("0.1 seconds later")
            }
            // Only timed lines (or the next one to time).
            if item.time != nil || index == next {
                Menu {
                    Button { resync(from: index) } label: {
                        Label("Re-sync From This Line", systemImage: "hand.tap")
                    }
                    if item.isGap {
                        Button(role: .destructive) { removeGap(index) } label: { Label("Remove Gap", systemImage: "trash") }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 36, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("More for this line")
            }
        }
        .listRowBackground(isPlaying ? Theme.accent.opacity(0.12) : Color.clear)
    }

    /// The times a line may take: after the line above, before the line below.
    private func limits(_ index: Int) -> ClosedRange<Double> {
        let low = index > 0 ? (items[index - 1].time ?? 0) + 0.01 : 0
        var high = Double.greatestFiniteMagnitude
        if index + 1 < items.count, let t = items[index + 1].time { high = t - 0.01 }
        return low...max(low, high)
    }

    private func nudge(_ index: Int, by step: Double) {
        guard let t = items[index].time else { return }
        let range = limits(index)
        items[index].time = min(max(t + step, range.lowerBound), range.upperBound)
        touched = true
    }

    private func setToNow(_ index: Int) {
        guard hasThisSongsClock else { return }
        readClock()
        let range = limits(index)
        items[index].time = min(max(heard - reaction, range.lowerBound), range.upperBound)
        touched = true
        #if !targetEnvironment(macCatalyst)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        #endif
    }

    /// Clears the times from this line on (and the gaps after it) and goes back to tapping, a little before it.
    private func resync(from index: Int) {
        guard index <= next else { return }
        let oldTime = items[index].time
        record(listenFrom: shown)
        resetTimes(from: index)
        reviewing = false
        started = true
        let before = index > 0 ? (items[index - 1].time ?? 0) : 0
        seek(to: max(before, (oldTime ?? before) - 3, 0))
    }

    private func removeGap(_ index: Int) {
        guard items[index].isGap else { return }
        record(listenFrom: nil)
        items.remove(at: index)
    }

    // MARK: Draft and Save

    private var draft: LyricsSyncDraft {
        LyricsSyncDraft(items: items.map { LyricsSyncDraft.Item(text: $0.text, time: $0.time) })
    }

    /// After every change: the work so far, kept for Continue Syncing. Edit Timing of finished lyrics is kept
    /// only while some lines have lost their times (Re-sync From This Line); Cancel otherwise leaves them as they were.
    private func keepDraft() {
        guard touched else { return }
        if editsSynced && isDone { return }
        // A small file, written at once and in order (a later tap never loses to an earlier one).
        if draft.hasProgress {
            draft.save(for: track)
        } else {
            LyricsSyncDraft.remove(for: track)
        }
    }

    /// All lines timed: saved as the song's synced lyrics and the draft goes. Only some: the draft is kept and the
    /// song keeps its lyrics as they are (nothing dropped) until the rest is timed.
    private func save() {
        if let lrc = draft.lrc {
            PastedLyrics.save(lrc, for: track)
            LyricsSyncDraft.remove(for: track)
        } else {
            draft.save(for: track)
        }
        onSave()
        dismiss()
    }
}

/// Plays the song slower for timing, at the same pitch, on its own small engine (AVAudioEngine with a time-pitch
/// unit), so the bit-perfect player is never touched; that one is paused meanwhile. Times are the song's own:
/// a CUE track's start in the album file is taken off. Formats the system can't open (DSD, DTS, APE, Opus…)
/// get no slow speeds.
@Observable
final class SlowSyncPlayer {
    let duration: Double
    private(set) var isPlaying = false
    private(set) var rate: Double

    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let pitch = AVAudioUnitTimePitch()
    private let file: AVAudioFile
    private let sampleRate: Double
    private let cueStart: Double
    private let firstFrame: AVAudioFramePosition
    private let endFrame: AVAudioFramePosition
    /// The file frame the scheduled part starts at.
    private var segmentStart: AVAudioFramePosition = 0
    /// Song time while not playing.
    private var pausedAt: Double = 0
    /// Goes up whenever the scheduled part changes, so an old "played to the end" is ignored.
    private var generation = 0
    private var observers: [NSObjectProtocol] = []
    /// The main player started and took over; this one is stopped for good.
    @ObservationIgnored var handedOver = false
    /// The last song time read while playing: after a call or an unplugged headphone the engine has already
    /// stopped, and its clock is gone.
    @ObservationIgnored private var lastKnown: Double = 0

    /// True when slow speeds can be offered: a local file the system can open, played on this device.
    static func canPlay(_ track: Track, player: PlayerController) -> Bool {
        guard !player.isDirectMacOutput, !player.isPlayingDirectRemote, !track.isDSD, !track.isDTS,
              !track.filePath.hasPrefix(Track.directStreamPrefix) else { return false }
        #if targetEnvironment(macCatalyst)
        // Exclusive (hog) mode: the paused main player still holds the DAC, so a second player can't be heard.
        if UserDefaults.standard.bool(forKey: "macHogMode") { return false }
        #endif
        return (try? AVAudioFile(forReading: track.url)) != nil
    }

    init?(track: Track, rate: Double) {
        guard !track.isDSD, !track.isDTS, let file = try? AVAudioFile(forReading: track.url) else { return nil }
        self.file = file
        self.rate = rate
        sampleRate = file.processingFormat.sampleRate
        cueStart = track.cueStart ?? 0
        firstFrame = SlowSyncPlayer.frame(forSongTime: 0, cueStart: cueStart, sampleRate: sampleRate)
        let end = track.cueEnd.map { AVAudioFramePosition(($0 * file.processingFormat.sampleRate).rounded()) } ?? file.length
        endFrame = min(end, file.length)
        guard sampleRate > 0, endFrame > firstFrame else { return nil }
        duration = Double(endFrame - firstFrame) / sampleRate
        engine.attach(node)
        engine.attach(pitch)
        engine.connect(node, to: pitch, format: file.processingFormat)
        engine.connect(pitch, to: engine.mainMixerNode, format: file.processingFormat)
        pitch.rate = Float(rate)
        engine.prepare()
        // A route change (headphones out) or an interruption (a call) stops the engine: paused where it was heard.
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                            queue: .main) { [weak self] _ in self?.stoppedBySystem() })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                            queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if raw == AVAudioSession.InterruptionType.began.rawValue { self?.stoppedBySystem() }
        })
    }

    private func stoppedBySystem() {
        guard isPlaying else { return }
        pausedAt = lastKnown
        isPlaying = false
        generation += 1
        node.stop()
        engine.pause()
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        node.stop()
        engine.stop()
    }

    /// The file frame of a song time (a CUE track's start in the album file added).
    static func frame(forSongTime seconds: Double, cueStart: Double, sampleRate: Double) -> AVAudioFramePosition {
        AVAudioFramePosition(((max(0, seconds) + cueStart) * sampleRate).rounded())
    }

    /// The song time of `played` frames after `segmentStart` (a file frame).
    static func songTime(segmentStart: AVAudioFramePosition, played: AVAudioFramePosition,
                         cueStart: Double, sampleRate: Double) -> Double {
        guard sampleRate > 0 else { return 0 }
        return max(0, Double(segmentStart + max(0, played)) / sampleRate - cueStart)
    }

    /// Heard time: the output's latency is real time, which is `rate` times as much song time.
    static func audible(rendered: Double, latency: Double, rate: Double) -> Double {
        PlayerController.audible(rendered: rendered, latency: latency * max(0, min(rate, 1)))
    }

    var position: Double {
        guard isPlaying else { return pausedAt }
        guard let nodeTime = node.lastRenderTime, nodeTime.isSampleTimeValid,
              let playerTime = node.playerTime(forNodeTime: nodeTime) else { return lastKnown }
        let now = min(duration, SlowSyncPlayer.songTime(segmentStart: segmentStart, played: playerTime.sampleTime,
                                                        cueStart: cueStart, sampleRate: sampleRate))
        lastKnown = now
        return now
    }

    var audiblePosition: Double {
        guard isPlaying else { return pausedAt }
        #if targetEnvironment(macCatalyst)
        let device = MacAudioHAL.outputLatencySeconds()
        #else
        let device = AVAudioSession.sharedInstance().outputLatency
        #endif
        let latency = max(engine.outputNode.presentationLatency, device) + max(0, pitch.auAudioUnit.latency)
        return SlowSyncPlayer.audible(rendered: position, latency: latency, rate: rate)
    }

    func play() {
        guard !isPlaying else { return }
        if pausedAt >= duration - 0.05 { pausedAt = 0 }
        schedule(from: pausedAt)
        do {
            if !engine.isRunning { try engine.start() }
        } catch {
            return
        }
        node.play()
        isPlaying = true
    }

    func pause() {
        guard isPlaying else { return }
        pausedAt = audiblePosition
        isPlaying = false
        generation += 1
        node.stop()
        engine.pause()
    }

    func seek(to seconds: Double) {
        pausedAt = min(max(0, seconds), duration)
        guard isPlaying else { return }
        schedule(from: pausedAt)
        node.play()
    }

    func setRate(_ newRate: Double) {
        rate = newRate
        pitch.rate = Float(newRate)
    }

    func stop() {
        isPlaying = false
        generation += 1
        node.stop()
        engine.stop()
    }

    private func schedule(from seconds: Double) {
        lastKnown = seconds
        generation += 1
        let mine = generation
        node.stop()
        let start = min(max(firstFrame, SlowSyncPlayer.frame(forSongTime: seconds, cueStart: cueStart, sampleRate: sampleRate)),
                        endFrame)
        segmentStart = start
        let count = endFrame - start
        guard count > 0 else { return }
        node.scheduleSegment(file, startingFrame: start, frameCount: AVAudioFrameCount(count), at: nil,
                             completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.generation == mine, self.isPlaying else { return }
                self.isPlaying = false
                self.pausedAt = self.duration
                self.engine.pause()
            }
        }
    }
}

extension View {
    /// Disabled, and looking so: these windows set their own text colour (see `sheetColors`), which keeps
    /// SwiftUI from greying out a disabled button by itself.
    func dimmedOff(_ off: Bool) -> some View {
        disabled(off).opacity(off ? 0.4 : 1)
    }
}

/// Writes standard LRC: one "[mm:ss.xx]text" line per entry.
enum LRCWriter {
    static func tag(_ seconds: Double) -> String {
        let cs = max(0, Int((seconds * 100).rounded()))
        return String(format: "[%02d:%02d.%02d]", cs / 6000, (cs % 6000) / 100, cs % 100)
    }

    static func text(_ lines: [(time: Double, text: String)]) -> String {
        lines.map { tag($0.time) + $0.text }.joined(separator: "\n")
    }

    /// The same synced lyrics with every line moved by `shift` seconds (negative: earlier).
    static func shifted(_ lyrics: Lyrics, by shift: Double) -> String {
        text(lyrics.lines.map { (time: max(0, ($0.time ?? 0) + shift), text: $0.text) })
    }
}

/// The keys of the Sync window.
enum SyncKey: String, CaseIterable {
    case space, returnKey, delete, left, right, p

    enum Action: Equatable {
        case begin, mark, togglePlay, undo, skip(Double), none
    }

    /// What a key does: Space or Return starts (first time), then marks; in Check Timing they play or pause.
    /// Delete undoes the last mark (not in Check Timing, where there is nothing to undo by key).
    static func action(for key: SyncKey, reviewing: Bool, started: Bool, playing: Bool) -> Action {
        switch key {
        case .space, .returnKey:
            if reviewing { return .togglePlay }
            return !started && !playing ? .begin : .mark
        case .delete: return reviewing ? .none : .undo
        case .left: return .skip(-3)
        case .right: return .skip(3)
        case .p: return .togglePlay
        }
    }

    var input: String {
        switch self {
        case .space: return " "
        case .returnKey: return "\r"
        case .delete: return UIKeyCommand.inputDelete
        case .left: return UIKeyCommand.inputLeftArrow
        case .right: return UIKeyCommand.inputRightArrow
        case .p: return "p"
        }
    }

    var title: String {
        switch self {
        case .space, .returnKey: return "Mark Line"
        case .delete: return "Undo"
        case .left: return "Back 3 Seconds"
        case .right: return "Forward 3 Seconds"
        case .p: return "Play or Pause"
        }
    }

    /// The key command, ahead of the system's own use of the key (a focused control, focus moves, scrolling).
    var command: UIKeyCommand {
        let command = UIKeyCommand(title: title, action: #selector(SyncKeyCatcher.CatcherView.pressed(_:)),
                                   input: input, modifierFlags: [], propertyList: rawValue)
        command.wantsPriorityOverSystemBehavior = true
        return command
    }
}

/// An invisible view that holds the keys while the Sync window is open: it stays first responder, so its key
/// commands are asked first whatever control has focus.
struct SyncKeyCatcher: UIViewRepresentable {
    var isActive = true
    let onKey: (SyncKey) -> Void

    func makeUIView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.onKey = onKey
        view.isActive = isActive
        return view
    }

    func updateUIView(_ view: CatcherView, context: Context) {
        view.onKey = onKey
        view.isActive = isActive
        if isActive {
            view.takeKeys()
        } else if view.isFirstResponder {
            view.resignFirstResponder()
        }
    }

    final class CatcherView: UIView {
        var onKey: ((SyncKey) -> Void)?
        /// False while a dialog is open: no key commands, so Space and Return go to the dialog.
        var isActive = true
        override var canBecomeFirstResponder: Bool { isActive }
        override var keyCommands: [UIKeyCommand]? { isActive ? SyncKey.allCases.map(\.command) : [] }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            // After the sheet is on screen (a window is needed to take first responder).
            DispatchQueue.main.async { [weak self] in self?.takeKeys() }
        }

        /// Back as first responder after a dialog or menu closed. Never from a text field someone is typing in.
        func takeKeys() {
            guard isActive, window != nil, !isFirstResponder else { return }
            if let current = window?.firstResponder, current is UITextInput { return }
            becomeFirstResponder()
        }

        @objc func pressed(_ command: UIKeyCommand) {
            guard isActive, let raw = command.propertyList as? String, let key = SyncKey(rawValue: raw) else { return }
            onKey?(key)
        }
    }
}

private extension UIWindow {
    /// The view or controller that has the keyboard now, if any.
    var firstResponder: UIResponder? {
        func find(_ view: UIView) -> UIResponder? {
            if view.isFirstResponder { return view }
            for sub in view.subviews { if let found = find(sub) { return found } }
            return nil
        }
        return find(self)
    }
}

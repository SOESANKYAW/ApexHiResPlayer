import SwiftUI

/// Lyrics for the song playing, in place of the artwork on Now Playing. Synced lyrics follow the song and
/// a tap on a line jumps there.
struct LyricsView: View {
    @Environment(PlayerController.self) private var player
    @Environment(AppSettings.self) private var settings
    @State private var lyrics: Lyrics?
    /// The song `lyrics` belongs to.
    @State private var loadedFor: String?
    /// Bumped by Try Again and by a pick in Search LRCLIB, to load again.
    @State private var reloadToken = 0
    @State private var showSearch = false
    @State private var showPaste = false
    /// The Sync sheet, and how it opens. Carried in the item (not separate flags) so the sheet always sees the
    /// choice made when it was asked for.
    @State private var syncRequest: SyncRequest?
    /// Timing in progress for this song (Continue Syncing).
    @State private var draft: LyricsSyncDraft?
    /// Save and Sync in the Paste window: the Sync window opens once that window has closed.
    @State private var syncAfterPaste = false
    /// The Adjust Timing bar over the lyrics, and how far it has moved them so far.
    @State private var adjusting = false
    @State private var adjustTotal = 0.0
    /// Save as .lrc File: asking before replacing a file, and the result (or why it couldn't be saved).
    @State private var confirmOverwrite: String?
    @State private var fileMessage: String?
    /// Compact when the iPhone is sideways: less empty space above and below the lines.
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        let currentID = player.current?.track.id
        Group {
            if loadedFor != currentID {
                ProgressView()
                    .tint(.white)
            } else if let lyrics {
                if lyrics.isSynced {
                    synced(lyrics)
                } else {
                    plain(lyrics)
                }
            } else {
                empty
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Change or remove the lyrics from the top, since the list auto-scrolls while playing.
        .overlay(alignment: .topTrailing) {
            if loadedFor == currentID, lyrics != nil { lyricsMenu }
        }
        .overlay(alignment: .bottom) {
            if adjusting, loadedFor == currentID, lyrics?.isSynced == true { adjustBar }
        }
        .onChange(of: currentID) { adjusting = false }
        // Also reloads when Find Lyrics Online is switched on with the lyrics already open.
        .task(id: "\(currentID ?? "")|\(settings.fetchLyricsOnline)|\(reloadToken)") { await load() }
        .sheet(isPresented: $showSearch) {
            if let track = player.current?.track {
                LyricsSearchView(track: track) {
                    loadedFor = nil  // shows the spinner at once
                    reloadToken += 1
                }
                .environment(player)
                .environment(settings)
                .sheetColors()
            }
        }
        .sheet(item: $syncRequest, onDismiss: refreshDraft) { request in
            if let track = player.current?.track, let lyrics {
                let reload: () -> Void = {
                    loadedFor = nil
                    reloadToken += 1
                }
                if request.editing && lyrics.isSynced {
                    LyricsSyncView(track: track, synced: lyrics, onSave: reload)
                        .environment(player)
                        .environment(settings)
                        .sheetColors()
                } else {
                    LyricsSyncView(track: track, lines: syncLines(lyrics), draft: request.draft,
                                   onSave: reload)
                        .environment(player)
                        .environment(settings)
                        .sheetColors()
                }
            }
        }
        .confirmationDialog("Replace \(confirmOverwrite ?? "")?",
                            isPresented: Binding(get: { confirmOverwrite != nil }, set: { if !$0 { confirmOverwrite = nil } }),
                            titleVisibility: .visible) {
            Button("Replace", role: .destructive) { saveFile() }
        } message: {
            Text("This song already has a lyrics file. It will be replaced with the lyrics shown now.")
        }
        .alert("Lyrics File", isPresented: Binding(get: { fileMessage != nil }, set: { if !$0 { fileMessage = nil } })) {
            Button("OK") {}
        } message: {
            Text(fileMessage ?? "")
        }
        .sheet(isPresented: $showPaste, onDismiss: {
            guard syncAfterPaste else { return }
            syncAfterPaste = false
            // Save and Sync: the pasted lines, straight into timing.
            guard let track = player.current?.track, let pasted = LyricsLoader.loadPasted(for: track) else { return }
            lyrics = pasted
            loadedFor = track.id
            let kept = LyricsSyncDraft.load(for: track)
            draft = kept
            adjusting = false
            syncRequest = SyncRequest(editing: false, draft: kept?.hasProgress == true ? kept : nil)
        }) {
            if let track = player.current?.track {
                PasteLyricsView(track: track, onSave: {
                    loadedFor = nil
                    reloadToken += 1
                }, onSaveAndSync: {
                    syncAfterPaste = true
                })
                .environment(player)
                .environment(settings)
                .sheetColors()
            }
        }
    }

    private func load() async {
        guard let track = player.current?.track else {
            lyrics = nil
            loadedFor = nil
            return
        }
        // What the person chose for this song comes first: pasted lyrics, then a pick from Search LRCLIB.
        // Then a .lrc or .txt file, the tags, and finally the automatic LRCLIB lookup.
        var found = await Task.detached(priority: .userInitiated) {
            LyricsLoader.loadPasted(for: track) ?? LyricsLoader.loadPicked(for: track) ?? LyricsLoader.load(for: track)
        }.value
        if found == nil && settings.fetchLyricsOnline {
            found = await LyricsLoader.loadOnline(for: track, syncedOnly: settings.syncedLyricsOnly)
            // Also keep synced ones as "Song.lrc" next to the song when asked, never over a file that is there.
            // Plain text is never written: a file would stop a synced version from being found later.
            if let online = found, online.isSynced, settings.saveLyricsFiles, !track.isCueTrack {
                await Task.detached(priority: .utility) {
                    if LyricsFiles.existing(for: track) == nil { _ = try? LyricsFiles.save(online, for: track) }
                }.value
            }
        }
        guard !Task.isCancelled else { return }
        lyrics = found
        draft = found == nil ? nil : LyricsSyncDraft.load(for: track)
        loadedFor = track.id
    }

    private func refreshDraft() {
        guard let track = player.current?.track else { return }
        draft = LyricsSyncDraft.load(for: track)
    }

    /// "Continue Syncing (12 of 40)" while some lines of this song are still waiting for their time.
    private var draftTitle: String? {
        guard let draft, draft.hasProgress, !draft.isComplete || lyrics?.isSynced == false else { return nil }
        return "Continue Syncing (\(draft.timedCount) of \(draft.lineCount))"
    }

    private func synced(_ lyrics: Lyrics) -> some View {
        // A little ahead, so a line lights up as it starts rather than just after.
        // As heard: with AirPods the sound comes a little after it is rendered.
        let active = lyrics.activeLine(at: player.audibleCoarsePosition + 0.2)
        return ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(lyrics.lines) { line in
                        Text(line.text.isEmpty ? "♪" : line.text)
                            .font(.title2.weight(.bold))
                            .foregroundStyle(line.id == active ? Color.white : Color.white.opacity(0.5))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if let time = line.time { player.seek(to: time) }
                            }
                            .id(line.id)
                    }
                    sourceNote(lyrics)
                }
                .padding(.vertical, verticalSizeClass == .compact ? 60 : 140)
                .animation(.easeInOut(duration: 0.25), value: active)
            }
            .lyricsEdgeFade(verticalSizeClass == .compact ? 24 : 44)
            .onAppear {
                if let active { proxy.scrollTo(active, anchor: .center) }
            }
            .onChange(of: active) { _, line in
                guard let line else { return }
                withAnimation(.easeInOut(duration: 0.4)) { proxy.scrollTo(line, anchor: .center) }
            }
        }
    }

    private func plain(_ lyrics: Lyrics) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(lyrics.lines) { line in
                    Text(line.text.isEmpty ? " " : line.text)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                sourceNote(lyrics)
            }
            .padding(.vertical, 24)
        }
        .lyricsEdgeFade(24)
    }

    private var lyricsMenu: some View {
        Menu {
            if let draftTitle {
                Button { openSync(editing: false, continuing: true) } label: {
                    Label(draftTitle, systemImage: "hand.tap")
                }
            }
            Button { showPaste = true } label: {
                Label(lyrics?.source == "Pasted" ? "Edit Pasted Lyrics…" : "Paste Lyrics…",
                      systemImage: "doc.on.clipboard")
            }
            if lyrics?.isSynced == true {
                Button {
                    adjustTotal = 0
                    withAnimation { adjusting = true }
                } label: {
                    Label("Adjust Timing (All Lines)…", systemImage: "clock.arrow.2.circlepath")
                }
                Button { openSync(editing: true) } label: {
                    Label("Edit Timing…", systemImage: "slider.horizontal.3")
                }
                Button { openSync(editing: false) } label: {
                    Label("Sync Again From Scratch…", systemImage: "hand.tap")
                }
            } else if draftTitle == nil {
                // With a draft, Continue Syncing stands in for it: a fresh start would overwrite the draft at the
                // first tap. Start Over in the sync window clears it, after asking.
                Button { openSync(editing: false) } label: { Label("Sync Lyrics…", systemImage: "hand.tap") }
            }
            if canSaveFile {
                Button { askToSaveFile() } label: {
                    Label("Save as .lrc File", systemImage: "square.and.arrow.down")
                }
            }
            Button { showSearch = true } label: { Label("Search Lyrics Online…", systemImage: "magnifyingglass") }
            if isRemovable {
                Button(role: .destructive) { removeLyrics() } label: { Label("Remove Lyrics", systemImage: "trash") }
            }
        } label: {
            Image(systemName: "ellipsis.circle.fill")
                .font(.title2)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.white.opacity(0.8))
                .padding(6)
        }
        .macFlatControls()
        .accessibilityLabel("Lyrics options")
    }

    private func openSync(editing: Bool, continuing: Bool = false) {
        adjusting = false
        syncRequest = SyncRequest(editing: editing, draft: continuing ? draft : nil)
    }

    /// Stays over the lyrics while you listen: each tap moves every line and saves at once.
    private var adjustBar: some View {
        VStack(spacing: 6) {
            Text(adjustTotal == 0 ? "Move all lines while listening"
                 : String(format: "Lines %.2f s %@", abs(adjustTotal), adjustTotal < 0 ? "earlier" : "later"))
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.8))
            HStack(spacing: 8) {
                adjustButton("−1 s", -1)
                adjustButton("−0.25", -0.25)
                adjustButton("+0.25", 0.25)
                adjustButton("+1 s", 1)
                Button("Done") { withAnimation { adjusting = false } }
                    .font(.subheadline.weight(.bold))
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
            }
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .environment(\.colorScheme, .dark)
        .padding(.bottom, 8)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func adjustButton(_ title: String, _ seconds: Double) -> some View {
        Button(title) {
            shift(by: seconds)
            adjustTotal += seconds
        }
        .font(.subheadline.weight(.semibold).monospacedDigit())
        .buttonStyle(.bordered)
        .tint(.white)
    }

    /// The lines to time in Sync Lyrics: the text without times, blank lines left out.
    private func syncLines(_ lyrics: Lyrics) -> [String] {
        lyrics.lines.map(\.text).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// Moves every synced line, saved as this song's own lyrics (Remove Lyrics goes back to the original).
    private func shift(by seconds: Double) {
        guard let track = player.current?.track, let current = lyrics, current.isSynced else { return }
        PastedLyrics.save(LRCWriter.shifted(current, by: seconds), for: track)
        // Shown at once, without the spinner, so you can nudge again while listening.
        if let updated = LyricsLoader.loadPasted(for: track) { lyrics = updated }
    }

    /// Lyrics not already in a file next to the song: from LRCLIB, pasted or timed here, or from the tags.
    private var canSaveFile: Bool {
        guard let source = lyrics?.source else { return false }
        return source == "LRCLIB" || source == "Pasted" || source == "Tags"
    }

    private func askToSaveFile() {
        guard let track = player.current?.track else { return }
        if track.isCueTrack {
            fileMessage = LyricsFiles.SaveError.cueTrack.errorDescription
        } else if let existing = LyricsFiles.existing(for: track) {
            confirmOverwrite = existing.lastPathComponent
        } else {
            saveFile()
        }
    }

    /// Writes "Song.lrc" next to the song. The lyrics on screen stay as they are (pasted ones still come first).
    private func saveFile() {
        confirmOverwrite = nil
        guard let track = player.current?.track, let lyrics else { return }
        do {
            let name = try LyricsFiles.save(lyrics, for: track)
            fileMessage = track.isExternalLinked
                ? "Saved as \(name) next to the song, in its linked folder."
                : "Saved as \(name) next to the song. You can see it in the Files app under On My iPhone > Apex Hi-Res Player."
        } catch {
            fileMessage = error.localizedDescription
        }
    }

    /// Lyrics the app keeps itself (pasted or from LRCLIB). A .lrc or .txt file or the tags stay as they are.
    private var isRemovable: Bool { lyrics?.source == "LRCLIB" || lyrics?.source == "Pasted" }

    /// This song only. Pasted lyrics go, and the song falls back to its .lrc file, tags or LRCLIB.
    /// LRCLIB lyrics go, and the automatic lookup leaves the song alone from now on.
    private func removeLyrics() {
        guard let track = player.current?.track else { return }
        if lyrics?.source == "Pasted" {
            PastedLyrics.remove(for: track)
        } else {
            OnlineLyrics.remove(for: track)
        }
        LyricsSyncDraft.remove(for: track)
        draft = nil
        loadedFor = nil
        reloadToken += 1
    }

    private func sourceNote(_ lyrics: Lyrics) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(lyrics.source == "Tags" ? "Lyrics from the song's tags"
                 : lyrics.source == "Pasted" ? (lyrics.isSynced ? "Your lyrics, timed or adjusted by you" : "Lyrics you pasted")
                 : lyrics.source == "LRCLIB" && !lyrics.isSynced ? "Plain lyrics from LRCLIB (nobody has timed a version of this length yet). Sync them yourself, or Search LRCLIB for a synced one."
                 : lyrics.source == "LRCLIB" ? "Synced lyrics from LRCLIB. If the lines run early or late, use ⋯ > Adjust Timing."
                 : "Lyrics from \(lyrics.source)")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.45))
            if let draftTitle {
                Button { openSync(editing: false, continuing: true) } label: {
                    Label(draftTitle, systemImage: "hand.tap")
                        .frame(minHeight: 34)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .font(.subheadline.weight(.semibold))
            }
            if lyrics.source == "Pasted" {
                HStack(spacing: 16) {
                    if !lyrics.isSynced && draftTitle == nil { Button("Sync Lyrics…") { openSync(editing: false) } }
                    Button("Edit Lyrics…") { showPaste = true }
                    Button("Remove Lyrics", role: .destructive) { removeLyrics() }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.7))
            } else if lyrics.source == "LRCLIB" {
                HStack(spacing: 16) {
                    if !lyrics.isSynced { Button("Sync…") { openSync(editing: false) } }
                    Button("Wrong lyrics? Search LRCLIB…") { showSearch = true }
                    Button("Remove Lyrics", role: .destructive) { removeLyrics() }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.7))
            }
        }
        .padding(.top, 16)
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "quote.bubble")
                .font(.system(size: 40))
            Text("No lyrics for this song")
                .font(.headline)
            Text(settings.fetchLyricsOnline
                 ? "None found by itself, or removed. Search online with other words, paste them, or put a .lrc file with the same name next to the song."
                 : "Search online (LRCLIB, free), paste them, or put a .lrc file with the same name next to the song.")
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white.opacity(0.6))
            if let track = player.current?.track {
                VStack(spacing: 10) {
                    Button { showSearch = true } label: {
                        Label("Search Lyrics Online…", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                    HStack(spacing: 12) {
                        Button("Paste Lyrics…") { showPaste = true }
                        if settings.fetchLyricsOnline {
                            Button("Try Again") {
                                OnlineLyrics.forget(track)
                                loadedFor = nil  // shows the spinner at once
                                reloadToken += 1
                            }
                        } else {
                            // Looks up this song at once, and every song after it.
                            Button("Always Find Automatically") { settings.fetchLyricsOnline = true }
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                }
                .font(.subheadline.weight(.semibold))
                .padding(.top, 6)
            }
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 12)
    }
}

/// Search LRCLIB by hand, for songs the automatic lookup misses (remixes, covers, Romaji or kanji titles,
/// missing tags) or gets wrong. The picked lyrics are saved for this song in the app.
struct LyricsSearchView: View {
    let track: Track
    var onPick: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [OnlineLyrics.Match] = []
    @State private var searching = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Artist and title", text: $query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit { Task { await runSearch() } }
                } footer: {
                    Text("This song is \(formatTime(track.duration)). Synced versions are listed first, closest length on top. The one you tap is kept as it is (synced whenever it has times) and replaces lyrics you pasted. If its lines run early or late, use Adjust Timing in the ⋯ menu.")
                }
                if searching {
                    HStack { Spacer(); ProgressView(); Spacer() }
                } else if let message {
                    Text(message).foregroundStyle(.secondary)
                }
                ForEach(results) { match in
                    Button {
                        // Your pick replaces lyrics you pasted for this song, so it shows at once.
                        PastedLyrics.remove(for: track)
                        OnlineLyrics.save(match, for: track)
                        onPick()
                        dismiss()
                    } label: {
                        row(match)
                    }
                    .foregroundStyle(.primary)
                }
            }
            .navigationTitle("Search Lyrics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { SheetCloseButton(title: "Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Search") { Task { await runSearch() } }
                        .dimmedOff(query.trimmingCharacters(in: .whitespaces).isEmpty || searching)
                }
            }
            .task {
                if query.isEmpty {
                    query = OnlineLyrics.suggestedQuery(for: track)
                    await runSearch()
                }
            }
        }        // Mac and iPad: a page-sized window instead of a small form sheet.
        .presentationSizing(.page)
    }

    private func row(_ match: OnlineLyrics.Match) -> some View {
        let difference = match.duration.map { $0 - track.duration }
        let label: String
        if !match.hasSynced {
            label = "Plain only"
        } else if let difference, abs(difference) >= 2 {
            label = String(format: "Synced (length %+.0f s)", difference)
        } else {
            label = "Synced"
        }
        return VStack(alignment: .leading, spacing: 3) {
            Text(Myanmar.fixed(match.trackName) ?? "Untitled").font(.body.weight(.semibold))
            Text([match.artistName, match.albumName].compactMap { Myanmar.fixed($0) }.joined(separator: " · "))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(spacing: 8) {
                if let d = match.duration { Text(formatTime(d)) }
                Text(label)
                    .foregroundStyle(match.hasSynced ? Theme.accent : .secondary)
            }
            .font(.caption)
        }
    }

    private func runSearch() async {
        searching = true
        message = nil
        let found = await OnlineLyrics.search(query)
        searching = false
        guard let found else {
            results = []
            message = "Couldn't reach LRCLIB. Check the internet connection."
            return
        }
        let length = track.duration
        // Synced first, then the closest length.
        results = found.sorted {
            if $0.hasSynced != $1.hasSynced { return $0.hasSynced }
            return $0.lengthDifference(to: length) < $1.lengthDifference(to: length)
        }
        if results.isEmpty { message = "Nothing found. Try the title alone, or in kana/kanji or Romaji." }
    }
}

/// Paste lyrics for one song: copied from Safari, YouTube, a chord site or a message. Plain text, or LRC with
/// [mm:ss.xx] times for synced lyrics. Pasted text is tidied (web leftovers, section names, extra blank lines;
/// Undo puts it back as it was). Zawgyi Burmese is turned into Unicode when saved.
struct PasteLyricsView: View {
    let track: Track
    var onSave: () -> Void
    /// Save and Sync: saved, then the Sync window opens.
    var onSaveAndSync: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var loaded = false
    /// The last tidy-up ("Cleaned 6 lines"), and the text before it for Undo.
    @State private var change: (message: String, before: String, after: String)?

    private var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// Lines with [mm:ss.xx] times are already synced: nothing to tap.
    private var hasTimes: Bool { LRCParser.parse(text, source: "")?.isSynced == true }
    private var cleanup: LyricsCleaner.Result { LyricsCleaner.clean(text) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    PasteTextButton { pasted in
                        let cleaned = LyricsCleaner.clean(pasted)
                        apply(cleaned.text, before: pasted,
                              message: cleaned.changed > 0 ? "Cleaned \(cleaned.changed) \(cleaned.changed == 1 ? "line" : "lines")" : nil)
                    }
                    TextEditor(text: $text)
                        .frame(minHeight: 260)
                        .font(.body)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    tidyRow
                } header: {
                    Text(track.displayTitle)
                } footer: {
                    Text(footer)
                }
                if onSaveAndSync != nil && !hasTimes {
                    Section {
                        Button {
                            PastedLyrics.save(text, for: track)
                            onSave()
                            onSaveAndSync?()
                            dismiss()
                        } label: {
                            Label("Save and Sync", systemImage: "hand.tap")
                                .font(.headline)
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                        .dimmedOff(isEmpty)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    } footer: {
                        Text("Saves the lyrics and opens Sync Lyrics: play the song and tap as each line starts.")
                    }
                }
            }
            .navigationTitle("Paste Lyrics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { SheetCloseButton(title: "Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        PastedLyrics.save(text, for: track)
                        onSave()
                        dismiss()
                    }
                    .dimmedOff(isEmpty)
                }
            }
            .onAppear {
                guard !loaded else { return }
                loaded = true
                text = PastedLyrics.text(for: track) ?? ""
            }
            // Typing after a tidy-up keeps the typing: Undo would throw it away.
            .onChange(of: text) { _, now in
                if let change, now != change.after { self.change = nil }
            }
        }
        .presentationSizing(.page)
    }

    /// "Cleaned 6 lines · Undo", and the tidy-ups this text could still use.
    @ViewBuilder
    private var tidyRow: some View {
        if let change {
            HStack {
                Label(change.message, systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Undo") {
                    text = change.before
                    self.change = nil
                }
                .foregroundStyle(Theme.accent)
                .frame(minHeight: 44)
            }
        } else {
            let pending = cleanup
            if pending.changed > 0 {
                Button {
                    apply(pending.text, before: text, message: "Cleaned \(pending.changed) \(pending.changed == 1 ? "line" : "lines")")
                } label: {
                    Label("Clean Up \(pending.changed) \(pending.changed == 1 ? "Line" : "Lines")", systemImage: "wand.and.stars")
                        .frame(minHeight: 44)
                }
                .foregroundStyle(Theme.accent)
            }
        }
        if LyricsCleaner.hasLongLines(text) {
            Button {
                apply(LyricsCleaner.splitLongLines(text), before: text, message: "Long lines split")
            } label: {
                Label("Split Long Lines", systemImage: "text.line.first.and.arrowtriangle.forward")
                    .frame(minHeight: 44)
            }
            .foregroundStyle(Theme.accent)
        }
    }

    private func apply(_ new: String, before: String, message: String?) {
        text = new
        change = message.map { (message: $0, before: before, after: new) }
    }

    private var footer: String {
        var s = "Saved in the app for this song only, so they work offline. Lines with times such as [01:23.45] scroll with the song."
            + " Pasted text is tidied: web leftovers, section names such as [Chorus], credit lines and extra blank lines go; words in any language stay."
        if Myanmar.isZawgyi(text) {
            s += Myanmar.canConvert
                ? " Zawgyi Burmese found: it will be changed to Unicode when saved."
                : " Zawgyi Burmese found, but this iPhone can't convert it, so it is saved as it is."
        }
        return s
    }
}

/// How the Sync sheet opens: Edit Timing of the existing times, or timing from scratch or from a draft.
private struct SyncRequest: Identifiable {
    let id = UUID()
    let editing: Bool
    let draft: LyricsSyncDraft?
}

private extension View {
    /// The lyrics sit on Now Playing's white-on-colour text; a sheet opened from them would inherit white text
    /// (invisible on its light background). Its own colours come back here.
    func sheetColors() -> some View {
        foregroundStyle(Color.primary)
    }
}

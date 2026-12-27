import SwiftUI
import UniformTypeIdentifiers

struct EQView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(PlayerController.self) private var player
    /// Set when the Equalizer is shown over the player: adds a Close button that closes the whole window.
    var onClose: (() -> Void)?

    @State private var importing = false
    @State private var showPasteSheet = false
    @State private var message: String?
    @State private var renaming: EQProfile?
    @State private var newName = ""
    @State private var checking = false
    @State private var checkResult: String?

    var body: some View {
        @Bindable var settings = settings
        // Read so this screen redraws when the output changes, even with nothing playing.
        let _ = player.routeRevision
        let uid = AudioSessionManager.outputUID
        let active = settings.activeEQ(forOutputUID: uid)
        List {
            if settings.pureSound {
                Section { PureSoundNotice() }
            }
            Section {
                Toggle("Equalizer", isOn: $settings.eqEnabled)
                Picker("Type", selection: $settings.eqMode) {
                    ForEach(EQMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                LabeledContent("In Use Now", value: active.isOutputProfile ? "\(active.name) (this output's)" : active.name)
            } footer: {
                Text("The EQ is skipped completely when it's off or flat, so it never touches a bit-perfect signal, and DoP is never equalized. A pre-amp is applied automatically, so boosted bands never clip.")
            }

            if settings.eqMode == .graphic {
                graphicSections
            } else {
                profileSections(uid: uid)
            }
        }
        .navigationTitle("Equalizer")
        .toolbar {
            if let onClose {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Close", action: onClose)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText, .text, .data]) { result in
            importFile(result)
        }
        .sheet(isPresented: $showPasteSheet) {
            PasteEQProfileView(defaultName: "Pasted profile \(settings.eqProfiles.count + 1)") { name, text in
                add(text: text, name: name)
            }
        }
        .alert("Rename Profile", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Rename") { rename() }
        }
        .modifier(AppliesEQChanges())
    }

    // MARK: 10-band EQ

    @ViewBuilder
    private var graphicSections: some View {
        Section {
            Picker("Preset", selection: Binding(
                get: { settings.eqPresetName },
                set: { settings.selectEQPreset(named: $0) }
            )) {
                ForEach(EQPreset.all) { Text($0.name).tag($0.name) }
                if !EQPreset.all.contains(where: { $0.name == settings.eqPresetName }) {
                    Text(settings.eqPresetName).tag(settings.eqPresetName)
                }
            }
        }

        Section {
            EQBandSliders(height: 200)
                .padding(.vertical, 8)

            LabeledContent("Automatic Pre-amp", value: String(format: "%.1f dB", EQMath.safePreampDB(EQFilter.graphic(gains: settings.eqBands))))
            Button("Reset to Flat") {
                settings.eqBands = Array(repeating: 0, count: EQPreset.frequencies.count)
                settings.eqPresetName = "Flat"
            }
        } footer: {
            Text("10 bands, each one octave wide.")
        }
    }

    // MARK: Headphone profiles

    @ViewBuilder
    private func profileSections(uid: String) -> some View {
        Section {
            if settings.eqProfiles.isEmpty {
                Text("No profiles yet. Import a ParametricEQ.txt file for your headphones from AutoEq (it includes oratory1990's measurements).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if !settings.eqProfiles.isEmpty {
                Button {
                    settings.eqProfileID = nil
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("None")
                                .foregroundStyle(.primary)
                            Text("Only outputs with their own profile use one")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if settings.selectedProfile == nil {
                            Image(systemName: "checkmark")
                                .foregroundStyle(Theme.accent)
                        }
                    }
                }
            }
            ForEach(settings.eqProfiles) { profile in
                Button {
                    settings.eqProfileID = profile.id
                    settings.eqEnabled = true
                } label: {
                    profileRow(profile)
                }
                .swipeActions {
                    Button(role: .destructive) { delete(profile) } label: { Label("Delete", systemImage: "trash") }
                    Button { startRename(profile) } label: { Label("Rename", systemImage: "pencil") }
                }
            }
            Button { importing = true } label: { Label("Import Profile File…", systemImage: "doc.badge.plus") }
            Button { showPasteSheet = true } label: { Label("Paste Profile Text…", systemImage: "doc.on.clipboard") }
            if let message {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Headphone Profiles")
        } footer: {
            Text("Tap a profile to use it on every output that has no profile of its own, or tap None. Profiles are text from AutoEq or oratory1990 with lines like \"Filter 1: ON PK Fc 105 Hz Gain -4.2 dB Q 0.70\". The app reads the Preamp line and the PK, LSC and HSC filters (up to 16) and skips the rest. Swipe a profile to rename or delete it.")
        }

        Section {
            LabeledContent("Output", value: AudioSessionManager.routeName)
            Picker("Profile for This Output", selection: outputProfileBinding(uid: uid)) {
                Text("None").tag(UUID?.none)
                ForEach(settings.eqProfiles) { Text($0.name).tag(UUID?.some($0.id)) }
            }
            .disabled(uid.isEmpty || settings.eqProfiles.isEmpty)
        } header: {
            Text("This Output")
        } footer: {
            Text("A profile set here turns on by itself whenever this output is connected, for example your Sony headphones over Bluetooth. Through a USB Bluetooth transmitter the iPhone only sees the transmitter, so a profile set for it applies to whatever headphones are paired with it.")
        }

        if let profile = settings.eqProfiles.first(where: { $0.isTied(to: uid) }) ?? settings.selectedProfile {
            Section {
                LabeledContent("Pre-amp", value: String(format: "%.1f dB", profile.safePreampDB))
                ForEach(Array(profile.filters.enumerated()), id: \.offset) { _, filter in
                    Text(filter.summary)
                        .font(.footnote.monospacedDigit())
                }
                Button {
                    runCheck(profile)
                } label: {
                    Label(checking ? "Checking…" : "Check EQ Accuracy", systemImage: "waveform.path.ecg")
                }
                .disabled(checking)
                if let checkResult {
                    Text(checkResult).font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text(profile.name)
            } footer: {
                Text("Check EQ Accuracy sends a single click through Apple's EQ offline (nothing is played), measures the curve that comes out, and compares it with this profile from 20 Hz to 20 kHz. It also keeps whichever bandwidth formula matches Apple's EQ better. Shelf filters can differ a little, because Apple's shelves have no Q setting.")
            }
        }
    }

    private func profileRow(_ profile: EQProfile) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(profile.name)
                    .foregroundStyle(.primary)
                Text(rowDetail(profile))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if profile.id == settings.eqProfileID {
                Image(systemName: "checkmark")
                    .foregroundStyle(Theme.accent)
            }
        }
    }

    private func rowDetail(_ profile: EQProfile) -> String {
        var text = "\(profile.filters.count) filters · pre-amp \(String(format: "%.1f", profile.safePreampDB)) dB"
        if !profile.outputs.isEmpty {
            text += " · for " + profile.outputs.map(\.name).joined(separator: ", ")
        }
        return text
    }

    /// Which profile turns on by itself on output `uid`. Choosing one also turns the EQ on.
    private func outputProfileBinding(uid: String) -> Binding<UUID?> {
        Binding(
            get: { settings.eqProfiles.first { $0.isTied(to: uid) }?.id },
            set: { id in
                var profiles = settings.eqProfiles
                for i in profiles.indices {
                    profiles[i].outputs.removeAll { $0.uid == uid }
                }
                if let id, !uid.isEmpty, let i = profiles.firstIndex(where: { $0.id == id }) {
                    profiles[i].outputs.append(EQProfile.Output(uid: uid, name: AudioSessionManager.routeName))
                    settings.eqEnabled = true
                    // The profile now belongs to this output. If it was also the "every output" choice,
                    // drop that, so it can't follow you onto a USB DAC and quietly end bit-perfect playback there.
                    if settings.eqProfileID == id { settings.eqProfileID = nil }
                }
                settings.eqProfiles = profiles
            }
        )
    }

    private func importFile(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            message = "Couldn't open the file: \(error.localizedDescription)"
        case .success(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let text = try AutoEqParser.loadText(url: url)
                add(text: text, name: AutoEqParser.profileName(fromFileName: url.lastPathComponent))
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func add(text: String, name: String) {
        do {
            let (profile, parsed) = try AutoEqParser.makeProfile(name: name, text: text)
            // Not switched on by itself: you choose where it applies (every output, or one output below).
            settings.eqProfiles.append(profile)
            var note = "Added \"\(profile.name)\" with \(profile.filters.count) filters"
            if parsed.preamp == nil { note += ". It had no Preamp line, so the app set a safe one" }
            if parsed.skipped > 0 { note += ". \(parsed.skipped) line(s) skipped (off, or a filter type this EQ doesn't do)" }
            if parsed.dropped > 0 { note += ". \(parsed.dropped) filter(s) over the 16-filter limit left out" }
            message = note + ". Tap it to use it on every output, or choose it under This Output for these headphones only."
            checkResult = nil
        } catch {
            message = error.localizedDescription
        }
    }

    private func delete(_ profile: EQProfile) {
        settings.eqProfiles.removeAll { $0.id == profile.id }
        if settings.eqProfileID == profile.id { settings.eqProfileID = nil }
    }

    private func startRename(_ profile: EQProfile) {
        newName = profile.name
        renaming = profile
    }

    private func rename() {
        defer { renaming = nil }
        guard let target = renaming, let i = settings.eqProfiles.firstIndex(where: { $0.id == target.id }) else { return }
        let name = newName.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty { settings.eqProfiles[i].name = name }
    }

    private func runCheck(_ profile: EQProfile) {
        checking = true
        checkResult = nil
        let filters = profile.filters
        let current = settings.eqBandwidthMapping
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<EQSelfCheck.Report, Error> in
                Result { try EQSelfCheck.run(filters: filters, current: current) }
            }.value
            checking = false
            switch result {
            case .success(let report):
                settings.eqBandwidthMapping = report.bestMapping
                checkResult = describe(report)
            case .failure(let error):
                checkResult = error.localizedDescription
            }
        }
    }

    private func describe(_ report: EQSelfCheck.Report) -> String {
        var text = String(format: "Largest difference from the profile: %.2f dB.", report.maxErrorDB)
        if let worst = report.worstFilter {
            text += " Least exact filter: \(worst.summary), off by \(String(format: "%.2f", report.worstFilterErrorDB)) dB."
        }
        if let standard = report.peakErrorDB[.standard], let warped = report.peakErrorDB[.warped] {
            text += String(format: " Bandwidth formula: standard %.2f dB, warped %.2f dB, so ", standard, warped)
                + "the \(report.bestMapping.label) one is used."
        }
        return text
    }
}

/// Sends every Equalizer change to the player while an Equalizer screen or panel is open.
private struct AppliesEQChanges: ViewModifier {
    @Environment(AppSettings.self) private var settings
    @Environment(PlayerController.self) private var player

    func body(content: Content) -> some View {
        content
            .onChange(of: settings.eqEnabled) { player.settingsChanged() }
            .onChange(of: settings.eqBands) { player.settingsChanged() }
            .onChange(of: settings.eqMode) { player.settingsChanged() }
            .onChange(of: settings.eqProfileID) { player.settingsChanged() }
            .onChange(of: settings.eqProfiles) { player.settingsChanged() }
            .onChange(of: settings.eqBandwidthMapping) { player.settingsChanged() }
    }
}

/// Why the Equalizer does nothing now, and the way back.
private struct PureSoundNotice: View {
    @Environment(PlayerController.self) private var player

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Pure Sound is on, so the Equalizer is paused.")
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            Button("Turn Off Pure Sound") { player.setPureSound(false) }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.borderless)
        }
    }
}

/// The 10 band sliders. Greyed out while the Equalizer is off or paused.
struct EQBandSliders: View {
    @Environment(AppSettings.self) private var settings
    let height: CGFloat

    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            ForEach(0..<EQPreset.frequencies.count, id: \.self) { i in
                VStack(spacing: 6) {
                    Text(String(format: "%+.0f", settings.eqBands[i]))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    VerticalSlider(value: bandBinding(i), range: -12...12)
                        .frame(width: 28, height: height)
                        .accessibilityLabel("\(label(EQPreset.frequencies[i])) hertz")
                    Text(label(EQPreset.frequencies[i]))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .disabled(!settings.activeEQEnabled)
        .opacity(settings.activeEQEnabled ? 1 : 0.4)
    }

    private func bandBinding(_ i: Int) -> Binding<Double> {
        Binding(
            get: { Double(settings.eqBands[i]) },
            set: { v in
                var bands = settings.eqBands
                bands[i] = Float((v * 2).rounded() / 2)
                settings.eqBands = bands
                settings.eqPresetName = EQPreset.all.first(where: { $0.gains == bands })?.name ?? "Custom"
            }
        )
    }

    private func label(_ f: Float) -> String {
        f >= 1000 ? "\(Int(f / 1000))k" : "\(Int(f))"
    }
}

/// Mac and iPad: the Equalizer's daily controls next to the music. Everything else is one button away.
struct QuickEQPanel: View {
    @Environment(AppSettings.self) private var settings
    @Environment(PlayerController.self) private var player
    /// Opens the full Equalizer.
    var onMore: () -> Void

    private static let favourites = ["Flat", "Bass Boost", "Vocal", "Treble Boost"]

    var body: some View {
        @Bindable var settings = settings
        // Read so the panel follows the output, which can have a profile of its own.
        let _ = player.routeRevision
        let active = settings.activeEQ(forOutputUID: AudioSessionManager.outputUID)
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Equalizer")
                        .font(.headline)
                    Text(settings.activeEQEnabled ? "On: \(active.name)" : active.name)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Toggle("Equalizer", isOn: $settings.eqEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(.green)
            }

            if settings.pureSound { PureSoundNotice() }

            if settings.eqMode == .graphic {
                EQBandSliders(height: 130)
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible())], spacing: 8) {
                    ForEach(Self.favourites, id: \.self) { presetButton($0) }
                }
                HStack {
                    Menu("More Presets") {
                        ForEach(EQPreset.all.filter { !Self.favourites.contains($0.name) }) { preset in
                            Button(preset.name) { settings.selectEQPreset(named: preset.name) }
                        }
                    }
                    Spacer()
                    Button("All Settings…", action: onMore)
                }
                .font(.subheadline)
                .frame(minHeight: 32)
            } else {
                Text("A headphone profile sets the sound, so the 10 bands aren't used.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Use the 10 Bands") { settings.eqMode = .graphic }
                    Spacer()
                    Button("All Settings…", action: onMore)
                }
                .font(.subheadline)
                .frame(minHeight: 32)
            }
        }
        .padding(18)
        .modifier(AppliesEQChanges())
    }

    private func presetButton(_ name: String) -> some View {
        let selected = settings.eqEnabled && settings.eqPresetName == name
        return Button { settings.selectEQPreset(named: name) } label: {
            Text(name)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .foregroundStyle(selected ? .white : .primary)
                .frame(maxWidth: .infinity, minHeight: 36)
                .background(selected ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.primary.opacity(0.1)),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Native PasteButton + text editor sheet so iOS never blocks clipboard access across Mac/iPhone or prompts "Allow Paste".
private struct PasteEQProfileView: View {
    private static let sampleCurveName = "EQ Accuracy Test Curve"
    private static let sampleCurve = """
    Preamp: -6.0 dB
    Filter 1: ON PK Fc 100 Hz Gain 3.0 dB Q 1.00
    Filter 2: ON PK Fc 1000 Hz Gain -3.0 dB Q 2.00
    Filter 3: ON PK Fc 10000 Hz Gain 6.0 dB Q 4.00
    """

    let defaultName: String
    let onAdd: (_ name: String, _ text: String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var text = ""

    init(defaultName: String, onAdd: @escaping (_ name: String, _ text: String) -> Void) {
        self.defaultName = defaultName
        self.onAdd = onAdd
        _name = State(initialValue: defaultName)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Profile name", text: $name)
                }
                Section {
                    PasteTextButton { text = $0 }
                    Button {
                        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name == defaultName {
                            name = Self.sampleCurveName
                        }
                        text = Self.sampleCurve
                    } label: {
                        Label("Load Sample Test Curve", systemImage: "waveform.path.ecg")
                    }
                    TextEditor(text: $text)
                        .frame(minHeight: 220)
                        .font(.footnote.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } footer: {
                    Text(footer)
                }
            }
            .navigationTitle("Paste EQ Profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { SheetCloseButton(title: "Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        onAdd(trimmed.isEmpty ? defaultName : trimmed, text)
                        dismiss()
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private var footer: String {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Tap Paste, paste ParametricEQ.txt lines below, or tap Load Sample Test Curve to test EQ accuracy."
        }
        if let parsed = try? AutoEqParser.parse(text) {
            return "Found \(parsed.filters.count) filter\(parsed.filters.count == 1 ? "" : "s")."
        }
        return AutoEqParser.ParseError.noFilters.errorDescription ?? "No PK, LSC or HSC filter lines found."
    }
}

/// A slider turned on its side for the graphic EQ.
struct VerticalSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>

    var body: some View {
        GeometryReader { geo in
            Slider(value: $value, in: range)
                .frame(width: geo.size.height)
                .rotationEffect(.degrees(-90))
                .frame(width: geo.size.width, height: geo.size.height)
        }
    }
}

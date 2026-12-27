import SwiftUI

/// Settings > Equal Loudness > Scan Loudness: measures songs without ReplayGain tags (or all songs) with
/// EBU R128, keeps the results in the app and never writes to the music files.
struct LoudnessScanView: View {
    @Environment(LibraryStore.self) private var library
    @State private var scanner = LoudnessScanner.shared
    @State private var store = LoudnessStore.shared
    @State private var scanAll = false
    @State private var confirmForget = false
    @State private var checks: [(name: String, measured: String, passed: Bool)] = []
    @State private var checking = false
    /// Songs the Scan button would measure. Worked out when the choice or the library changes, not while scanning.
    @State private var toScan = 0

    var body: some View {
        List {
            Section {
                Picker("Songs", selection: $scanAll) {
                    Text("Without Tags").tag(false)
                    Text("All Songs").tag(true)
                }
                .pickerStyle(.segmented)
                .disabled(scanner.isRunning)
                if scanner.isRunning {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: Double(scanner.done), total: Double(max(scanner.total, 1)))
                            .tint(Theme.accent)
                        Text("\(scanner.done) of \(scanner.total) · \(scanner.current)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Button("Stop Scan", role: .destructive) { scanner.cancel() }
                } else {
                    Button("Scan \(toScan) Song\(toScan == 1 ? "" : "s")") {
                        scanner.start(albums: library.albums, all: scanAll)
                    }
                    .disabled(toScan == 0)
                }
                if let message = scanner.lastMessage, !scanner.isRunning {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Measures how loud each song sounds (EBU R128, the broadcast standard ReplayGain 2.0 uses) and its true peak, and sets ReplayGain from it, aiming at −18 LUFS. Results stay in the app: your music files are never changed, and ReplayGain tags in a file always win. Whole albums are measured together for Album mode. DSD files are measured using your DSD to PCM Gain setting. The scan keeps going while music plays, or for a short while after you leave the app.")
            }

            Section {
                LabeledContent("Songs Measured", value: "\(store.entries.count)")
                Button("Forget Scan Results", role: .destructive) { confirmForget = true }
                    .disabled(store.entries.isEmpty || scanner.isRunning)
            }

            Section {
                Button(checking ? "Checking…" : "Check the Meter With Test Tones") { runChecks() }
                    .disabled(checking)
                ForEach(checks.indices, id: \.self) { i in
                    let check = checks[i]
                    HStack(alignment: .firstTextBaseline) {
                        Image(systemName: check.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(check.passed ? .green : .red)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(check.name).font(.subheadline)
                            Text(check.measured).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: {
                Text("Plays generated tones from the EBU Tech 3341 meter tests through the scanner (silently) and compares the reading with the expected value.")
            }
        }
        .task(id: "\(scanAll)|\(library.albums.count)|\(library.isScanning)|\(store.entries.count)|\(scanner.isRunning)") {
            guard !scanner.isRunning else { return }
            toScan = LoudnessScanner.songsToScan(in: library.albums, all: scanAll).reduce(0) { $0 + $1.count }
        }
        .navigationTitle("Scan Loudness")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Forget all scan results?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget Results", role: .destructive) { store.clear() }
        } message: {
            Text("Songs without ReplayGain tags go back to the Untagged Files level until scanned again.")
        }
    }

    private func runChecks() {
        checking = true
        Task {
            let results = await Task.detached(priority: .userInitiated) { LoudnessAnalyzer.selfTest() }.value
            checks = results
            checking = false
        }
    }
}

import SwiftUI
import UIKit

/// Library > + > Wi-Fi Transfer (also in Settings). While this screen is open, a browser on the
/// same Wi-Fi can send music to the iPhone. The screen stays awake, and the server stops when it closes.
struct WiFiTransferView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var server = WiFiTransferServer()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    statusView
                }

                if case .running = server.status {
                    Section {
                        Text(server.code)
                            .font(.system(size: 54, weight: .bold, design: .rounded).monospacedDigit())
                            .kerning(10)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .accessibilityLabel("Code \(server.code.map(String.init).joined(separator: " "))")
                    } header: {
                        Text("Code")
                    } footer: {
                        Text("Type this code in the browser. Only someone who can see your iPhone screen can send files.")
                    }
                }

                if let current = server.current {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(current).font(.subheadline).lineLimit(2)
                            ProgressView(value: server.progress).tint(Theme.accent)
                        }
                    } header: {
                        Text("Receiving")
                    }
                }

                if !server.recent.isEmpty {
                    Section {
                        ForEach(Array(server.recent.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.subheadline).lineLimit(2)
                        }
                    } header: {
                        Text("Received (\(server.savedCount) new)")
                    }
                }
            }
            .navigationTitle("Wi-Fi Transfer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear {
            server.onBatchFinished = { [library] in library.rescan() }
            server.start()
            #if !targetEnvironment(macCatalyst)
            UIApplication.shared.isIdleTimerDisabled = true
            #endif
        }
        .onDisappear {
            server.stop()
            #if !targetEnvironment(macCatalyst)
            UIApplication.shared.isIdleTimerDisabled = false
            #endif
            if server.savedCount > 0 { library.rescan() }
        }
        // iOS suspends the app in the background, so stop cleanly and start again on return.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                server.start()
            } else if phase == .background {
                server.stop()
            }
        }
    }

    @ViewBuilder
    private var statusView: some View {
        switch server.status {
        case .running(let address):
            VStack(alignment: .leading, spacing: 8) {
                Label("Ready", systemImage: "wifi")
                    .font(.headline)
                    .foregroundStyle(.green)
                Text("On a Mac or PC on the same Wi-Fi, open this address in a web browser:")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(address)
                    .font(.title3.weight(.semibold).monospaced())
                    .textSelection(.enabled)
                Text("Then drop music files or whole folders on the page. Folders keep their Artist / Album structure. Keep this screen open until the browser says Done.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        case .starting:
            HStack {
                ProgressView()
                Text("Starting…").foregroundStyle(.secondary)
            }
        case .noWiFi:
            VStack(alignment: .leading, spacing: 6) {
                Label("Not on Wi-Fi", systemImage: "wifi.slash")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Text("Connect the iPhone to the same Wi-Fi as your computer, then come back to this screen.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Try Again") { server.start() }
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Label("Couldn't start", systemImage: "exclamationmark.triangle")
                    .font(.headline)
                    .foregroundStyle(.red)
                Text(message).font(.subheadline).foregroundStyle(.secondary)
                Button("Try Again") { server.start() }
            }
        case .stopped:
            Text("Stopped.").foregroundStyle(.secondary)
        }
    }
}

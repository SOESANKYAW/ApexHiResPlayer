import SwiftUI
import UIKit

/// Unified Apple-style Hi-Res Sync control sheet for iPhone (sender/multi-room picker)
/// and Mac / iPad (receiver status, mode toggle, and live multi-room timing offset).
struct HiResSyncSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(PlayerController.self) private var player
    @Environment(AppSettings.self) private var settings

    var body: some View {
        let companion = CompanionSyncService.shared
        let _ = player.routeRevision

        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if CompanionSyncService.isReceiverDevice {
                        receiverContent(companion: companion)
                    } else {
                        phoneContent(companion: companion)
                    }
                    optionsCard
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !CompanionSyncService.isReceiverDevice {
                    phoneMainAction(companion: companion)
                }
            }
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("Hi-Res Connect")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        companion.reconnectNow()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Refresh Devices")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .onChange(of: settings.multiRoomSyncOffsetMs) { oldVal, newVal in
            player.applyLiveSyncOffsetChange(from: oldVal, to: newVal)
        }
    }

    /// The switches that belong here, moved from Settings.
    @ViewBuilder
    private var optionsCard: some View {
        let available = HiResConnectOptions.available
        if !available.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Options")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .padding(.horizontal, 4)
                VStack(alignment: .leading, spacing: 16) {
                    HiResConnectOptions(show: { available.contains($0) })
                }
                .padding(16)
                .background(cardBackground)
            }
        }
    }

    // MARK: - iPhone Sender View

    @ViewBuilder
    private func phoneContent(companion: CompanionSyncService) -> some View {
        phoneStatusHeaderCard(companion: companion)

        if companion.hasActiveMultiRoomBluetoothConflict {
            bluetoothConflictCard(
                message: "AirPods Pro can only stream from one device at a time. Switch Mac or iPad to Speakers for smooth Multi-Room Sync."
            )
        }

        VStack(alignment: .leading, spacing: 8) {
            Text("Output Devices")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                phoneLocalDeviceRow

                if companion.connectedReceivers.isEmpty && companion.reconnectingReceivers.isEmpty {
                    Divider()
                        .padding(.leading, 16)
                    emptyReceiversCard(companion: companion)
                } else {
                    ForEach(companion.connectedReceivers) { peer in
                        Divider()
                            .padding(.leading, 64)
                        receiverDeviceRow(peer: peer, companion: companion)
                    }
                    ForEach(companion.reconnectingReceivers) { peer in
                        Divider()
                            .padding(.leading, 64)
                        reconnectingDeviceRow(peer: peer, companion: companion)
                    }
                }
            }
            .background(cardBackground)

            if player.current == nil && !companion.connectedReceivers.isEmpty {
                Text("Start playing a song on iPhone to stream lossless audio to connected devices.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }
        }

        phoneQuickActions(companion: companion)
    }

    private func phoneStatusHeaderCard(companion: CompanionSyncService) -> some View {
        let activeCount = companion.activeDirectPeerIDs.count
        let isMultiSynced = player.isDirectMacOutput && activeCount >= 2

        let iconName: String = {
            if isMultiSynced { return "hifispeaker.2.fill" }
            if player.isDirectMacOutput { return "bolt.horizontal.fill" }
            return "iphone"
        }()

        let headerTitle: String = {
            if isMultiSynced {
                return "Hi-Res Sync · \(activeCount) Devices"
            }
            if player.isDirectMacOutput {
                return "Hi-Res Direct · \(companion.activeDirectSummaryName)"
            }
            if !companion.connectedReceivers.isEmpty {
                return "Playing on iPhone"
            }
            return "Searching on Wi-Fi"
        }()

        let badgeTint: Color = isMultiSynced ? .green : Theme.accent

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(player.isDirectMacOutput ? badgeTint.opacity(0.16) : Color.secondary.opacity(0.12))
                        .frame(width: 46, height: 46)
                    Image(systemName: iconName)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(player.isDirectMacOutput ? badgeTint : .primary)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if player.isDirectMacOutput {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 8, height: 8)
                        }
                        Text(headerTitle)
                            .font(.headline)
                            .lineLimit(2)
                    }
                    if !companion.isTransferringToMac {
                        Text(companion.connectionStatusText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 0)
            }

            if companion.isTransferringToMac {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: companion.directTransferProgress)
                        .tint(Theme.accent)
                    Text("Streaming lossless audio… \(Int(companion.directTransferProgress * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
    }

    private var phoneLocalDeviceRow: some View {
        let isLocalActive = !player.isDirectMacOutput
        return Button {
            player.setDirectMacOutput(false)
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isLocalActive ? Theme.accent.opacity(0.15) : Color.secondary.opacity(0.12))
                        .frame(width: 38, height: 38)
                    Image(systemName: "iphone")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(isLocalActive ? Theme.accent : .primary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("iPhone (This Device)")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                    HStack(spacing: 6) {
                        Text(AudioSessionManager.routeName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if isLocalActive {
                            Text("Playing here")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.green.opacity(0.15)))
                        }
                    }
                }

                Spacer(minLength: 8)

                Image(systemName: isLocalActive ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(isLocalActive ? Theme.accent : Color.secondary.opacity(0.45))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("iPhone, \(AudioSessionManager.routeName)\(isLocalActive ? ", Playing here" : "")")
    }

    private func receiverDeviceRow(peer: CompanionPeerInfo, companion: CompanionSyncService) -> some View {
        let live = companion.peerLiveStatusByID[peer.id]
        let isSelected = player.isDirectMacOutput && companion.activeDirectPeerIDs.contains(peer.id)
        let rttMs = companion.peerRTTMilliseconds(for: peer.id)
        let routeSubtitle: String = {
            if let route = live?.routeName, !route.isEmpty {
                return route
            }
            return "Connected on Wi-Fi"
        }()

        return Button {
            companion.toggleDirectTargetPeer(peer.id)
        } label: {
            HStack(spacing: 12) {
                ZStack(alignment: .bottomTrailing) {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isSelected ? Theme.accent.opacity(0.15) : Color.secondary.opacity(0.12))
                        .frame(width: 38, height: 38)
                    Image(systemName: peer.symbolName)
                        .font(.title3.weight(.medium))
                        .foregroundStyle(isSelected ? Theme.accent : .primary)
                        .frame(width: 38, height: 38)
                    Circle()
                        .fill(Color.green)
                        .frame(width: 10, height: 10)
                        .overlay(
                            Circle()
                                .stroke(Color(uiColor: .secondarySystemGroupedBackground), lineWidth: 1.5)
                        )
                        .offset(x: 2, y: 2)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(peer.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(routeSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if live?.isBitPerfect == true || live?.isBluetooth == true || rttMs != nil {
                        HStack(spacing: 6) {
                            if live?.isBitPerfect == true {
                                HStack(spacing: 3) {
                                    Image(systemName: "checkmark.seal.fill")
                                        .font(.caption2)
                                    Text("Bit-Perfect")
                                }
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.green.opacity(0.14)))
                            } else if live?.isBluetooth == true {
                                Text("Bluetooth")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.orange.opacity(0.16)))
                            }

                            if let ms = rttMs {
                                Text("\(ms) ms")
                                    .font(.caption2.weight(.medium).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.secondary.opacity(0.14)))
                            }
                        }
                    }
                }

                Spacer(minLength: 8)

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(isSelected ? Theme.accent : Color.secondary.opacity(0.45))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(peer.name), \(routeSubtitle)\(isSelected ? ", Active" : "")")
    }

    /// A receiver of the group that dropped out and is expected back; a tap leaves it out.
    private func reconnectingDeviceRow(peer: CompanionPeerInfo, companion: CompanionSyncService) -> some View {
        Button {
            companion.forgetReconnectingReceiver(peer.id)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: peer.symbolName)
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(peer.name) is reconnecting…")
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("Tap to leave it out")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                ProgressView()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Leaves this device out of the group")
    }

    private func emptyReceiversCard(companion: CompanionSyncService) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "hifispeaker.2")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(.secondary)
            VStack(spacing: 4) {
                Text("No Mac or iPad Connected")
                    .font(.headline)
                Text("Open Apex Hi-Res Player on your Mac or iPad on the same Wi-Fi network.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                companion.reconnectNow()
            } label: {
                Label("Restart Hi-Res Connect", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
        }
        .padding(16)
        .frame(maxWidth: .infinity)
    }

    /// What the button at the bottom of the iPhone sheet does.
    enum MainAction { case none, playTogether, resync }

    static func mainAction(connected: Set<String>, active: Set<String>, isDirect: Bool) -> MainAction {
        guard connected.count >= 2 else { return .none }
        return isDirect && connected.isSubset(of: active) ? .resync : .playTogether
    }

    /// Stays at the bottom of the sheet, so it is in view at half height however many devices are listed.
    @ViewBuilder
    private func phoneMainAction(companion: CompanionSyncService) -> some View {
        let connected = Set(companion.connectedReceivers.map(\.id))
        let action = Self.mainAction(connected: connected, active: companion.activeDirectPeerIDs,
                                     isDirect: player.isDirectMacOutput)
        if action != .none {
            Button {
                if action == .resync {
                    companion.resyncAllDirectPeers()
                } else {
                    player.setDirectTargets(connected)
                }
            } label: {
                Label(action == .resync ? "Re-Sync Timing Now" : "Play Together (All Devices)",
                      systemImage: action == .resync ? "arrow.clockwise" : "hifispeaker.2.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    @ViewBuilder
    private func phoneQuickActions(companion: CompanionSyncService) -> some View {
        if player.isDirectMacOutput {
            Button {
                player.setDirectMacOutput(false)
            } label: {
                Label("Return Audio to iPhone", systemImage: "iphone")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: - Mac & iPad Receiver View

    @ViewBuilder
    private func receiverContent(companion: CompanionSyncService) -> some View {
        let snapshot = companion.remoteSnapshot
        let isDirectHere = player.isPlayingDirectRemote || companion.isReceivingDirectStream
        let isMultiSynced = snapshot?.isMultiRoom == true

        receiverConnectionCard(companion: companion, snapshot: snapshot)

        if companion.isConnectedToPeer, snapshot != nil, !companion.isReceivingDirectStream {
            if !isDirectHere && snapshot?.isDirectHiResStream == true {
                Button {
                    companion.sendRemoteCommand(.joinDirectHiRes)
                } label: {
                    Label("Join & Play Together", systemImage: "hifispeaker.2.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
            } else if !isDirectHere {
                Button {
                    companion.sendRemoteCommand(.enableDirectHiRes(true))
                } label: {
                    Label("Play Hi-Res Direct", systemImage: "bolt.horizontal.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
            } else {
                Button {
                    companion.sendRemoteCommand(.leaveDirectHiRes)
                } label: {
                    Label(isMultiSynced ? "Leave Multi-Room" : "Return to iPhone", systemImage: "iphone")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
            }
        }

        MultiRoomSyncControlCard()

        Button {
            companion.reconnectNow()
        } label: {
            Label("Reconnect to iPhone", systemImage: "arrow.clockwise")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
    }

    private func receiverConnectionCard(companion: CompanionSyncService, snapshot: CompanionNowPlayingSnapshot?) -> some View {
        let deviceIcon = CompanionSyncService.currentDeviceKind == .mac ? "desktopcomputer" : "ipad"
        let hasReceiverBluetoothConflict = companion.receiverLocalIsBluetooth
            && snapshot?.isMultiRoom == true

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Circle()
                    .fill(companion.isConnectedToPeer ? Color.green : Color.orange)
                    .frame(width: 10, height: 10)
                Text(companion.connectionStatusText)
                    .font(.headline)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Image(systemName: deviceIcon)
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }

            if companion.localNetworkNotice != .none {
                VStack(alignment: .leading, spacing: 8) {
                    Text(CompanionSyncService.localNetworkBlockedText(
                        isMac: CompanionSyncService.currentDeviceKind == .mac,
                        certain: companion.localNetworkNotice == .certain
                    ))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        companion.openLocalNetworkSettings()
                    } label: {
                        Label("Open Settings", systemImage: "gear")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                }
            }

            Divider()

            HStack(spacing: 10) {
                Image(systemName: "waveform")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("This Device Output")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(companion.receiverLocalRouteName)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if companion.receiverLocalIsBluetooth {
                    Text("Bluetooth")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.orange.opacity(0.16)))
                }
            }

            if hasReceiverBluetoothConflict {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.top, 2)
                    Text("AirPods or Bluetooth output on \(CompanionSyncService.localDeviceName) can interrupt Multi-Room Sync. Switch to Speakers for smooth synchronized playback.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.orange.opacity(0.12))
                )
            }

            if companion.isReceivingDirectStream {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: companion.directTransferProgress)
                        .tint(.green)
                    Text("Buffering lossless stream (\(Int(companion.directTransferProgress * 100))%)…")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
    }

    // MARK: - Shared Helpers

    private func bluetoothConflictCard(message: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title3)
                .foregroundStyle(.orange)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text("Bluetooth Multi-Room Conflict")
                    .font(.subheadline.weight(.semibold))
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.orange.opacity(0.14))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.30), lineWidth: 1)
        )
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Color(uiColor: .secondarySystemGroupedBackground))
    }
}

/// Reusable live multi-room timing offset slider (`-300..+300 ms`) for Mac and iPad receivers.
private struct MultiRoomSyncControlCard: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        let offset = settings.multiRoomSyncOffsetMs
        let formatted = offset == 0 ? "0 ms" : String(format: "%+d ms", offset)

        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Multi-Room Sync Timing", systemImage: "slider.horizontal.3")
                        .font(.headline)
                    Text(CompanionSyncService.localDeviceName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(formatted)
                    .font(.title3.weight(.bold).monospacedDigit())
                    .foregroundStyle(offset == 0 ? Color.primary : Theme.accent)
            }

            Text("If this device sounds ahead, move right (+) to delay it.")
                .font(.caption)
                .foregroundStyle(.secondary)

            VStack(spacing: 4) {
                HStack(spacing: 8) {
                    Button {
                        settings.multiRoomSyncOffsetMs = max(-300, settings.multiRoomSyncOffsetMs - 5)
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .font(.title2)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accent)
                    .accessibilityLabel("5 ms earlier")

                    Slider(
                        value: Binding(
                            get: { Double(settings.multiRoomSyncOffsetMs) },
                            set: { settings.multiRoomSyncOffsetMs = Int($0.rounded()) }
                        ),
                        in: -300...300,
                        step: 5
                    )
                    .tint(Theme.accent)

                    Button {
                        settings.multiRoomSyncOffsetMs = min(300, settings.multiRoomSyncOffsetMs + 5)
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title2)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accent)
                    .accessibilityLabel("5 ms later")
                }

                HStack {
                    Text("Earlier (-)")
                    Spacer()
                    Text("Later (+)")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Button {
                    CompanionSyncService.shared.sendRemoteCommand(.resyncMultiRoom)
                } label: {
                    Label("Re-Sync Both Now", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)

                Button {
                    settings.multiRoomSyncOffsetMs = 0
                } label: {
                    Text("Reset (0 ms)")
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(offset == 0)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        )
    }
}

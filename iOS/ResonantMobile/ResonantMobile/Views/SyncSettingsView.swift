import ResonantSync
import SwiftUI
import UIKit

/// Sync, voice typing and storage settings laid out as Resonant settings cards (`.set-card` on
/// macOS): eyebrow + status chip header, hairline rows, mono numerals.
struct SyncSettingsView: View {
    let store: MobileMeetingStore
    let syncController: MobileSyncController
    let calendarService: MobileCalendarService
    let locationService: MobileLocationService
    let warmDictationManager: WarmDictationSessionManager
    let onOpenPairing: () -> Void

    @State private var directHost = "127.0.0.1"
    @State private var directPort = ""
    @State private var showingAdvanced = false
    @State private var showingUnpairConfirm = false
    @State private var peerToUnpair: PairedPeerRecord?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: RSpace.s4) {
                    pairedMacCard

                    if let err = syncController.lastError {
                        Label(err, systemImage: "exclamationmark.triangle")
                            .font(.rCallout)
                            .foregroundStyle(RColor.liveText)
                            .rCard(padding: RSpace.s3)
                    }

                    if let summary = syncController.lastSummary {
                        lastSyncCard(summary)
                    }

                    voiceTypingCard
                    calendarCard
                    locationCard
                    storageCard

                    if !syncController.pairedMacs.isEmpty {
                        advancedCard
                    }

                    Text("Sync runs directly between your devices over Wi-Fi and AWDL with end-to-end encryption. No account, no cloud.")
                        .font(.rCaption)
                        .foregroundStyle(RColor.ink3)
                        .padding(.horizontal, RSpace.s1)
                        .padding(.top, RSpace.s2)
                }
                .padding(.horizontal, RSpace.s4)
                .padding(.vertical, RSpace.s2)
                .animation(.spring(response: 0.32, dampingFraction: 0.88), value: syncController.isSyncing)
                .animation(.spring(response: 0.32, dampingFraction: 0.88), value: warmDictationManager.isWarmSessionActive)
            }
            .background(RColor.bg)
            .navigationTitle("Sync")
            .refreshable { await syncWithFeedback(peer: nil) }
            .alert(
                "Unpair this Mac?",
                isPresented: $showingUnpairConfirm,
                presenting: peerToUnpair
            ) { peer in
                Button("Cancel", role: .cancel) {}
                Button("Unpair", role: .destructive) {
                    RHaptics.warning()
                    syncController.unpair(deviceID: peer.deviceID)
                }
            } message: { peer in
                Text("\(peer.deviceName) will stop syncing with this iPhone. Meetings already on this iPhone stay here.")
            }
        }
    }

    // MARK: - Paired Mac

    private var pairedMacCard: some View {
        VStack(alignment: .leading, spacing: RSpace.s3) {
            cardHeader("Paired Mac") {
                if syncController.isSyncing {
                    RStatusChip(label: "Syncing", tone: .on, pulses: true)
                } else if let mac = syncController.primaryPairedMac {
                    syncController.isPeerNearby(mac)
                        ? RStatusChip(label: "Nearby", tone: .on)
                        : RStatusChip(label: "Not nearby", tone: .idle)
                } else {
                    RStatusChip(label: "Not paired", tone: .idle)
                }
            }

            if syncController.pairedMacs.isEmpty {
                VStack(alignment: .leading, spacing: RSpace.s3) {
                    Text("Pair once with a QR code. After that, meetings move between this iPhone and your Mac whenever they’re near each other.")
                        .font(.rCallout)
                        .foregroundStyle(RColor.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        RHaptics.tap()
                        onOpenPairing()
                    } label: {
                        Label("Pair with Mac", systemImage: "qrcode.viewfinder")
                    }
                    .buttonStyle(.resonant(.primary, fullWidth: true))
                }
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(syncController.pairedMacs.enumerated()), id: \.element.id) { index, mac in
                        macRow(mac)
                            .rHairlineTop(index > 0)
                    }
                }
                .rWell(padding: 0)

                if syncController.isSyncing {
                    syncProgress
                        .transition(.opacity)
                }

                Button {
                    RHaptics.tap()
                    onOpenPairing()
                } label: {
                    Label("Pair another Mac", systemImage: "plus")
                }
                .buttonStyle(.resonant(.ghost, height: RSize.controlSmall))
                .padding(.leading, -RSpace.s3)
            }
        }
        .rCard()
    }

    private func macRow(_ mac: PairedPeerRecord) -> some View {
        HStack(spacing: RSpace.s3) {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(syncController.isPeerNearby(mac) ? RColor.ink : RColor.ink3)
                .frame(width: 36, height: 36)
                .background(RColor.bg2, in: RoundedRectangle(cornerRadius: RRadius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: RRadius.control, style: .continuous)
                        .strokeBorder(RColor.line, lineWidth: 1)
                )

            VStack(alignment: .leading, spacing: RSpace.half) {
                Text(mac.deviceName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(RColor.ink)
                    .lineLimit(1)
                Text(macSubtitle(mac))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(RColor.ink3)
                    .lineLimit(1)
            }

            Spacer(minLength: RSpace.s2)

            Menu {
                Button {
                    Task { await syncWithFeedback(peer: mac) }
                } label: {
                    Label("Sync now", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(syncController.isSyncing)
                Button(role: .destructive) {
                    peerToUnpair = mac
                    showingUnpairConfirm = true
                } label: {
                    Label("Unpair", systemImage: "xmark.circle")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(RColor.ink2)
                    .frame(width: RSize.touch, height: RSize.touch)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Options for \(mac.deviceName)")

            Button("Sync") {
                Task { await syncWithFeedback(peer: mac) }
            }
            .buttonStyle(.resonant(.primary, height: RSize.controlSmall))
            .disabled(syncController.isSyncing)
        }
        .padding(.leading, RSpace.s3)
        .padding(.trailing, RSpace.s2)
        .padding(.vertical, RSpace.s3)
    }

    private func macSubtitle(_ mac: PairedPeerRecord) -> String {
        if let lastSynced = mac.lastSyncedAt {
            return "Synced \(lastSynced.formatted(.relative(presentation: .named)))"
        }
        return "Paired \(mac.pairedAt.formatted(date: .abbreviated, time: .omitted)) · not synced yet"
    }

    private var syncProgress: some View {
        VStack(alignment: .leading, spacing: RSpace.s2) {
            if case .transferring(let done, let total, _) = syncController.progress, total > 0 {
                ProgressView(value: Double(done), total: Double(total))
                    .tint(RColor.ink)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(RColor.ink)
            }
            Text(progressLabel)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(RColor.ink3)
                .lineLimit(1)
        }
    }

    private var progressLabel: String {
        switch syncController.progress {
        case .connecting: return "Connecting…"
        case .authenticating: return "Verifying keys…"
        case .diffing: return "Comparing meetings…"
        case .transferring(let done, let total, let detail): return "\(done)/\(total) · \(detail)"
        default: return "Syncing…"
        }
    }

    // MARK: - Last sync

    private func lastSyncCard(_ summary: SyncSessionSummary) -> some View {
        VStack(alignment: .leading, spacing: RSpace.s3) {
            cardHeader("Last sync") {
                if let at = syncController.lastSyncedAt {
                    Text(at.formatted(date: .omitted, time: .shortened))
                        .font(.rMono)
                        .foregroundStyle(RColor.ink3)
                }
            }
            HStack(spacing: RSpace.s2) {
                statTile("\(summary.recordsPushed)", "sent")
                statTile("\(summary.recordsPulled)", "received")
                statTile(
                    summary.bytesTransferred > 0
                        ? ByteCountFormatter.string(fromByteCount: summary.bytesTransferred, countStyle: .file)
                        : "\(summary.audioFilesPushed + summary.audioFilesPulled)",
                    summary.bytesTransferred > 0 ? "audio" : "audio files"
                )
            }
        }
        .rCard()
    }

    // MARK: - Voice typing

    private var voiceTypingCard: some View {
        VStack(alignment: .leading, spacing: RSpace.s3) {
            cardHeader("Voice typing keyboard") {
                if warmDictationManager.isListening {
                    RStatusChip(label: "Live", tone: .live, pulses: true)
                } else if warmDictationManager.lastDictationText != nil {
                    RStatusChip(label: "Ready", tone: .on)
                } else {
                    RStatusChip(label: "Standby", tone: .idle)
                }
            }

            HStack(alignment: .center, spacing: RSpace.s3) {
                VStack(alignment: .leading, spacing: RSpace.half) {
                    Text(voiceTypingHeadline)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(RColor.ink)
                    Text(voiceTypingSubtitle)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(RColor.ink3)
                        .lineLimit(1)
                }
                Spacer(minLength: RSpace.s2)
                if warmDictationManager.isListening {
                    Button("Stop") {
                        RHaptics.stop()
                        Task { await warmDictationManager.stopInAppCapture() }
                    }
                    .buttonStyle(.resonant(.secondary, height: RSize.controlSmall))
                } else {
                    Button("Dictate") {
                        RHaptics.start()
                        Task {
                            if await warmDictationManager.startInAppCapture() {
                                RHaptics.success()
                            } else {
                                RHaptics.error()
                            }
                        }
                    }
                    .buttonStyle(.resonant(.primary, height: RSize.controlSmall))
                }
            }

            if warmDictationManager.isListening, !warmDictationManager.livePartialTranscript.isEmpty {
                Text(warmDictationManager.livePartialTranscript)
                    .font(.rCallout)
                    .foregroundStyle(RColor.ink)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .rWell(padding: RSpace.s3)
            } else if let latest = warmDictationManager.lastDictationText, !latest.isEmpty {
                VStack(alignment: .leading, spacing: RSpace.half) {
                    REyebrow("Ready for 1-tap keyboard insert")
                    Text(latest)
                        .font(.rCallout)
                        .foregroundStyle(RColor.ink2)
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .rWell(padding: RSpace.s3)
            }

            speechModelPicker

            dictionaryPreview

            HStack {
                Text("Recent offline dictations")
                    .font(.rCallout)
                    .foregroundStyle(RColor.ink2)
                Spacer()
                Text("\(warmDictationManager.recentDictations.count)")
                    .font(.rMono)
                    .foregroundStyle(RColor.ink)
            }
            .padding(.top, RSpace.s1)
            .rHairlineTop()
            .padding(.top, RSpace.s1)

            if let dictationError = warmDictationManager.lastError {
                Label(dictationError, systemImage: "exclamationmark.triangle")
                    .font(.rCaption)
                    .foregroundStyle(RColor.liveText)
            }

            HStack(alignment: .top, spacing: RSpace.s2) {
                Image(systemName: "keyboard")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(RColor.ink3)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: RSpace.s1) {
                    Text("Add Resonant Voice in Settings › General › Keyboard › Keyboards, then turn on Allow Full Access. Start dictating here for live handoff or 1-tap keyboard insert — iOS pauses idle apps in the background.")
                        .font(.rCaption)
                        .foregroundStyle(RColor.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Open Settings") {
                        RHaptics.tap()
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .tint(RColor.ink)
                }
            }
            .rWell(padding: RSpace.s3)
        }
        .rCard()
    }

    private var voiceTypingHeadline: String {
        if warmDictationManager.isListening { return "Listening — switch apps or tap Stop" }
        if warmDictationManager.lastDictationText != nil { return "Last dictation ready in keyboard" }
        return "Capture offline & insert from keyboard"
    }

    private var voiceTypingSubtitle: String {
        if warmDictationManager.isListening {
            return "\(warmDictationManager.activeEngineName) · live audio handoff"
        }
        return "\(warmDictationManager.activeEngineName) · 100% offline"
    }

    private var speechModelPicker: some View {
        let store = warmDictationManager.nanoModelStore
        let usingNano = warmDictationManager.selectedEnginePreference == .cohere2Nano && store.isDownloaded
        let busyCapture = warmDictationManager.isListening || warmDictationManager.isTranscribing

        return VStack(alignment: .leading, spacing: RSpace.s2) {
            HStack {
                Text("On-device speech model")
                    .font(.rCallout)
                    .foregroundStyle(RColor.ink2)
                Spacer()
                Text(usingNano ? "Cohere 2 Nano" : "Apple Speech")
                    .font(.rMono)
                    .foregroundStyle(RColor.ink)
            }

            VStack(spacing: 0) {
                HStack(spacing: RSpace.s3) {
                    VStack(alignment: .leading, spacing: RSpace.half) {
                        HStack(spacing: RSpace.s1 + RSpace.half) {
                            Text(MobileDictationEnginePreference.cohere2Nano.title)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(RColor.ink)
                            if CohereMobileAudioPrep.supportsLocale(.current) {
                                Text("Best fit")
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(usingNano ? RColor.onFill : RColor.ink2)
                                    .padding(.horizontal, RSpace.s1 + RSpace.half)
                                    .padding(.vertical, 2)
                                    .background(usingNano ? RColor.fill : RColor.bg3, in: Capsule())
                            }
                        }
                        Text(MobileDictationEnginePreference.cohere2Nano.subtitle)
                            .font(.rCaption)
                            .foregroundStyle(RColor.ink3)
                    }
                    Spacer(minLength: RSpace.s2)

                    if store.isDownloading {
                        Button("Cancel") {
                            RHaptics.tap()
                            warmDictationManager.cancelNanoDownload()
                        }
                        .buttonStyle(.resonant(.secondary, height: RSize.controlSmall))
                    } else if store.isDownloaded {
                        if usingNano {
                            Button("Remove") {
                                RHaptics.tap()
                                warmDictationManager.removeNanoModel()
                            }
                            .buttonStyle(.resonant(.secondary, height: RSize.controlSmall))
                            .disabled(busyCapture)
                        } else {
                            HStack(spacing: RSpace.s2) {
                                Button("Remove") {
                                    RHaptics.tap()
                                    warmDictationManager.removeNanoModel()
                                }
                                .buttonStyle(.resonant(.secondary, height: RSize.controlSmall))
                                .disabled(busyCapture)

                                Button("Use") {
                                    RHaptics.tap()
                                    warmDictationManager.selectEnginePreference(.cohere2Nano)
                                }
                                .buttonStyle(.resonant(.primary, height: RSize.controlSmall))
                                .disabled(busyCapture)
                            }
                        }
                    } else {
                        Button("Download") {
                            RHaptics.tap()
                            warmDictationManager.downloadNanoModel()
                        }
                        .buttonStyle(.resonant(.primary, height: RSize.controlSmall))
                    }
                }
                .padding(.horizontal, RSpace.s3)
                .padding(.vertical, RSpace.s2 + RSpace.half)

                if store.isDownloading {
                    VStack(alignment: .leading, spacing: RSpace.s1) {
                        ProgressView(value: store.progress)
                            .tint(RColor.ink)
                        if let status = store.statusText {
                            Text("\(status) \(Int((store.progress * 100).rounded()))%")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(RColor.ink3)
                        }
                    }
                    .padding(.horizontal, RSpace.s3)
                    .padding(.bottom, RSpace.s2 + RSpace.half)
                }

                HStack(spacing: RSpace.s3) {
                    VStack(alignment: .leading, spacing: RSpace.half) {
                        Text(MobileDictationEnginePreference.appleSpeech.title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(RColor.ink)
                        Text(MobileDictationEnginePreference.appleSpeech.subtitle)
                            .font(.rCaption)
                            .foregroundStyle(RColor.ink3)
                    }
                    Spacer(minLength: RSpace.s2)
                    if !usingNano {
                        RStatusChip(label: "Active", tone: .on)
                    } else {
                        Button("Use") {
                            RHaptics.tap()
                            warmDictationManager.selectEnginePreference(.appleSpeech)
                        }
                        .buttonStyle(.resonant(.secondary, height: RSize.controlSmall))
                        .disabled(busyCapture)
                    }
                }
                .padding(.horizontal, RSpace.s3)
                .padding(.vertical, RSpace.s2 + RSpace.half)
                .rHairlineTop()
            }
            .rWell(padding: 0)

            if let modelErr = store.errorMessage {
                Label(modelErr, systemImage: "exclamationmark.triangle")
                    .font(.rCaption)
                    .foregroundStyle(RColor.liveText)
            }
        }
        .padding(.top, RSpace.s1)
        .rHairlineTop()
        .padding(.top, RSpace.s1)
    }

    private var dictionaryPreview: some View {
        let entries = store.activeDictionaryEntries
        return VStack(alignment: .leading, spacing: RSpace.s2) {
            HStack {
                Text("Custom dictionary from Mac")
                    .font(.rCallout)
                    .foregroundStyle(RColor.ink2)
                Spacer()
                Text("\(store.stats.activeDictionaryCount.formatted()) words")
                    .font(.rMono)
                    .foregroundStyle(RColor.ink)
            }
            if !entries.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: RSpace.s1 + RSpace.half) {
                        ForEach(entries.prefix(12)) { entry in
                            Text(entry.written)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(RColor.ink2)
                                .lineLimit(1)
                                .padding(.horizontal, RSpace.s2)
                                .frame(height: RSize.chip)
                                .background(RColor.bg, in: Capsule())
                                .overlay(Capsule().strokeBorder(RColor.line, lineWidth: 1))
                        }
                        if entries.count > 12 {
                            Text("+\(entries.count - 12)")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(RColor.ink3)
                                .padding(.horizontal, RSpace.s1)
                        }
                    }
                }
                .scrollClipDisabled()
            } else {
                Text("Words you teach Resonant on your Mac arrive here on the next sync.")
                    .font(.rCaption)
                    .foregroundStyle(RColor.ink3)
            }
        }
        .padding(.top, RSpace.s1)
        .rHairlineTop()
        .padding(.top, RSpace.s1)
    }

    // MARK: - Calendar

    private var calendarCard: some View {
        VStack(alignment: .leading, spacing: RSpace.s3) {
            cardHeader("Calendar") {
                calendarService.isAuthorized
                    ? RStatusChip(label: "Connected", tone: .on)
                    : RStatusChip(label: "Off", tone: .idle)
            }
            if calendarService.isAuthorized {
                HStack {
                    Text("Upcoming meetings")
                        .font(.rCallout)
                        .foregroundStyle(RColor.ink2)
                    Spacer()
                    Text("\(calendarService.upcomingMeetings.count)")
                        .font(.rMono)
                        .foregroundStyle(RColor.ink)
                }
            } else {
                Text("Fill in meeting titles and people from your calendar, and auto-name recordings that match the current slot.")
                    .font(.rCallout)
                    .foregroundStyle(RColor.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    RHaptics.tap()
                    Task { await calendarService.requestAccessAndLoad() }
                } label: {
                    Label("Connect calendar", systemImage: "calendar")
                }
                .buttonStyle(.resonant(.secondary, fullWidth: true))
            }
        }
        .rCard()
    }

    // MARK: - Location naming

    private var locationCard: some View {
        VStack(alignment: .leading, spacing: RSpace.s3) {
            cardHeader("Location naming") {
                locationService.isEnabledAndAuthorized
                    ? RStatusChip(label: "On", tone: .on)
                    : RStatusChip(label: "Off", tone: .idle)
            }
            if locationService.isEnabledAndAuthorized {
                HStack {
                    Text("Fallback when recording starts")
                        .font(.rCallout)
                        .foregroundStyle(RColor.ink2)
                    Spacer()
                    Text(locationService.lastPlace?.name ?? "Ready")
                        .font(.rMono)
                        .foregroundStyle(RColor.ink)
                        .lineLimit(1)
                }
                Text("Uses Apple Location Services to look up the venue or neighborhood only when you start a recording and no calendar slot matches. Audio and notes stay on your devices.")
                    .font(.rCaption)
                    .foregroundStyle(RColor.ink3)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    RHaptics.tap()
                    locationService.setLocationNamingEnabled(false)
                } label: {
                    Text("Turn off location naming")
                }
                .buttonStyle(.resonant(.secondary, fullWidth: true))
            } else {
                Text("Optional. When no calendar event matches, Apple Location Services looks up your venue or neighborhood as you start recording (audio and notes stay strictly on-device).")
                    .font(.rCallout)
                    .foregroundStyle(RColor.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                if locationService.isDenied {
                    Button {
                        RHaptics.tap()
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        Label("Open Settings", systemImage: "location")
                    }
                    .buttonStyle(.resonant(.secondary, fullWidth: true))
                } else {
                    Button {
                        RHaptics.tap()
                        locationService.setLocationNamingEnabled(true)
                    } label: {
                        Label("Enable location naming", systemImage: "location")
                    }
                    .buttonStyle(.resonant(.secondary, fullWidth: true))
                }
            }
        }
        .rCard()
    }

    // MARK: - Storage

    private var storageCard: some View {
        let stats = store.stats
        return VStack(alignment: .leading, spacing: RSpace.s3) {
            cardHeader("On this iPhone") { EmptyView() }
            HStack(spacing: RSpace.s2) {
                statTile("\(stats.activeMeetingCount)", "meetings")
                statTile("\(stats.pendingTranscriptionCount)", "waiting for Mac")
                statTile(stats.formattedAudioSize, "audio")
            }
        }
        .rCard()
    }

    // MARK: - Advanced

    private var advancedCard: some View {
        DisclosureGroup(isExpanded: $showingAdvanced) {
            VStack(alignment: .leading, spacing: RSpace.s3) {
                Text("Connect straight to a host and port, for the iOS Simulator or a LAN where discovery is blocked.")
                    .font(.rCaption)
                    .foregroundStyle(RColor.ink3)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: RSpace.s2) {
                    advancedField("Host", text: $directHost)
                    advancedField("Port", text: $directPort)
                        .keyboardType(.numberPad)
                        .frame(width: 88)
                }
                Button {
                    if let port = parsedPort {
                        RHaptics.tap()
                        Task {
                            await syncController.syncDirect(host: directHost, port: port)
                            if syncController.lastError == nil {
                                RHaptics.success()
                            } else {
                                RHaptics.warning()
                            }
                        }
                    }
                } label: {
                    Label("Sync to host", systemImage: "network")
                }
                .buttonStyle(.resonant(.secondary, fullWidth: true))
                .disabled(syncController.isSyncing || parsedPort == nil)
            }
            .padding(.top, RSpace.s3)
        } label: {
            REyebrow("Advanced · direct connect")
        }
        .tint(RColor.ink3)
        .rCard()
    }

    private var parsedPort: UInt16? {
        UInt16(directPort.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func advancedField(_ placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.system(size: 13, design: .monospaced))
            .padding(.horizontal, RSpace.s3)
            .frame(height: RSize.controlSmall + RSpace.s1)
            .background(RColor.bg, in: RoundedRectangle(cornerRadius: RRadius.control, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: RRadius.control, style: .continuous)
                    .strokeBorder(RColor.line2, lineWidth: 1)
            )
    }

    // MARK: - Building blocks

    private func cardHeader<Trailing: View>(_ title: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(alignment: .center) {
            REyebrow(title)
            Spacer()
            trailing()
        }
    }

    private func statTile(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: RSpace.half) {
            Text(value)
                .font(.system(size: 20, weight: .semibold, design: .monospaced))
                .tracking(-0.6)
                .foregroundStyle(RColor.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(label)
                .font(.rCaption)
                .foregroundStyle(RColor.ink3)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, RSpace.s3)
        .padding(.vertical, RSpace.s2 + RSpace.half)
        .background(RColor.bg, in: RoundedRectangle(cornerRadius: RRadius.well, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: RRadius.well, style: .continuous)
                .strokeBorder(RColor.line, lineWidth: 1)
        )
    }

    // MARK: - Actions

    private func syncWithFeedback(peer: PairedPeerRecord?) async {
        guard syncController.primaryPairedMac != nil else { return }
        RHaptics.tap()
        await syncController.syncNow(peer: peer)
        if syncController.lastError == nil {
            RHaptics.success()
        } else {
            RHaptics.warning()
        }
    }
}

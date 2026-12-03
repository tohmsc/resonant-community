import AVFoundation
import ResonantSync
import SwiftUI
import UIKit

struct PairingView: View {
    @Environment(\.dismiss) private var dismiss

    let syncController: MobileSyncController

    @State private var manualPayloadText = ""
    @State private var manualHost = ""
    @State private var manualPort = ""
    @State private var isPairing = false
    @State private var errorMessage: String?
    @State private var pairedName: String?
    @State private var showingManualEntry = false
    @State private var showingManualOverride = false

    private var trimmedPayload: String {
        manualPayloadText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: RSpace.s6) {
                    viewfinder
                        .frame(maxWidth: .infinity)

                    steps

                    manualEntry

                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .font(.rCallout)
                            .foregroundStyle(RColor.liveText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .rCard(padding: RSpace.s3)
                            .transition(.opacity)
                    }
                }
                .padding(.horizontal, RSpace.s4)
                .padding(.top, RSpace.s2)
                .padding(.bottom, RSpace.s8)
                .animation(.spring(response: 0.32, dampingFraction: 0.88), value: showingManualEntry)
                .animation(.easeOut(duration: 0.2), value: errorMessage)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(RColor.bg)
            .navigationTitle("Pair with Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .tint(RColor.ink)
                }
            }
        }
    }

    // MARK: - Viewfinder

    private var viewfinder: some View {
        ZStack {
            QRScannerContainerView { scannedCode in
                guard !isPairing, pairedName == nil else { return }
                manualPayloadText = scannedCode
                RHaptics.tap()
                Task { await performPairing(with: scannedCode) }
            }

            ViewfinderOverlay(state: viewfinderState)
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: 320)
        .background(RColor.studio)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(RColor.line2, lineWidth: 1)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(viewfinderAccessibilityLabel)
    }

    private var viewfinderState: ViewfinderOverlay.Phase {
        if let pairedName { return .paired(pairedName) }
        if isPairing { return .pairing }
        return .scanning
    }

    private var viewfinderAccessibilityLabel: String {
        switch viewfinderState {
        case .scanning: return "Camera viewfinder. Point at the pairing code on your Mac."
        case .pairing: return "Pairing with Mac"
        case .paired(let name): return "Paired with \(name)"
        }
    }

    // MARK: - Steps

    private var steps: some View {
        VStack(alignment: .leading, spacing: RSpace.s3) {
            REyebrow("On your Mac")
            stepRow(1, "Open Resonant › Settings › Meetings")
            stepRow(2, "Find iPhone Sync (Offline) and click Pair iPhone")
            stepRow(3, "Point this camera at the code. It pairs on its own.")
        }
    }

    private func stepRow(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: RSpace.s3) {
            Text(String(format: "%02d", number))
                .font(.rMono)
                .foregroundStyle(RColor.ink3)
            Text(text)
                .font(.rCallout)
                .foregroundStyle(RColor.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Manual code fallback

    private var manualEntry: some View {
        VStack(alignment: .leading, spacing: RSpace.s3) {
            Button {
                RHaptics.tap()
                showingManualEntry.toggle()
            } label: {
                HStack {
                    Text("Can’t scan? Enter the code instead")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(RColor.ink)
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(RColor.ink3)
                        .rotationEffect(.degrees(showingManualEntry ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showingManualEntry {
                VStack(alignment: .leading, spacing: RSpace.s3) {
                    HStack(alignment: .top, spacing: RSpace.s2) {
                        TextField("resonant-sync://pair?v=1&…", text: $manualPayloadText, axis: .vertical)
                            .lineLimit(2...4)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(RColor.ink)
                            .padding(RSpace.s3)
                            .background(RColor.bg, in: RoundedRectangle(cornerRadius: RRadius.control, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: RRadius.control, style: .continuous)
                                    .strokeBorder(RColor.line2, lineWidth: 1)
                            )

                        Button {
                            RHaptics.tap()
                            if let pasted = UIPasteboard.general.string {
                                manualPayloadText = pasted
                            }
                        } label: {
                            Image(systemName: "doc.on.clipboard")
                        }
                        .buttonStyle(.resonant(.secondary, height: RSize.control))
                        .accessibilityLabel("Paste pairing code")
                    }

                    DisclosureGroup(isExpanded: $showingManualOverride) {
                        HStack(spacing: RSpace.s2) {
                            overrideField("Host, e.g. 127.0.0.1", text: $manualHost)
                            overrideField("Port", text: $manualPort)
                                .keyboardType(.numberPad)
                                .frame(width: 88)
                        }
                        .padding(.top, RSpace.s2)
                    } label: {
                        Text("Advanced: direct host and port")
                            .font(.rCaption)
                            .foregroundStyle(RColor.ink3)
                    }
                    .tint(RColor.ink3)

                    Button {
                        Task { await performPairing(with: manualPayloadText) }
                    } label: {
                        HStack(spacing: RSpace.s2) {
                            if isPairing {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(RColor.onFill)
                            }
                            Text(isPairing ? "Pairing…" : "Pair with Mac")
                        }
                    }
                    .buttonStyle(.resonant(.primary, fullWidth: true))
                    .disabled(isPairing || trimmedPayload.isEmpty)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .rCard()
    }

    private func overrideField(_ placeholder: String, text: Binding<String>) -> some View {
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

    // MARK: - Pairing

    private func performPairing(with rawCode: String) async {
        isPairing = true
        errorMessage = nil
        defer { isPairing = false }

        do {
            let host = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
            let port = UInt16(manualPort.trimmingCharacters(in: .whitespacesAndNewlines))
            let peer = try await syncController.pair(
                rawPayload: rawCode,
                manualHost: host.isEmpty ? nil : host,
                manualPort: port
            )
            RHaptics.success()
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                pairedName = peer.deviceName
            }
            try? await Task.sleep(for: .milliseconds(550))
            dismiss()
        } catch {
            RHaptics.error()
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Viewfinder overlay

/// Dimmed surround, four corner brackets, and a slow scan line. Brackets snap to solid ink with a
/// check when pairing succeeds.
private struct ViewfinderOverlay: View {
    enum Phase: Equatable {
        case scanning
        case pairing
        case paired(String)
    }

    let state: Phase

    @State private var scanAtBottom = false

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let inset = side * 0.16
            let window = CGRect(x: inset, y: inset, width: side - inset * 2, height: side - inset * 2)

            ZStack {
                // Dim everything outside the scan window.
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: geo.size))
                    path.addRoundedRect(in: window, cornerSize: CGSize(width: 18, height: 18), style: .continuous)
                }
                .fill(Color.black.opacity(0.42), style: FillStyle(eoFill: true))

                CornerBrackets(length: 26, radius: 18)
                    .stroke(
                        bracketColor,
                        style: StrokeStyle(lineWidth: isPaired ? 4 : 3, lineCap: .round, lineJoin: .round)
                    )
                    .frame(width: window.width, height: window.height)
                    .position(x: window.midX, y: window.midY)
                    .scaleEffect(isPaired ? 0.94 : 1)

                if state == .scanning {
                    LinearGradient(
                        colors: [.white.opacity(0), .white.opacity(0.85), .white.opacity(0)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: window.width - 24, height: 1.5)
                    .shadow(color: .white.opacity(0.6), radius: 4)
                    .position(x: window.midX, y: scanAtBottom ? window.maxY - 14 : window.minY + 14)
                    .onAppear {
                        withAnimation(.easeInOut(duration: 2.2).repeatForever(autoreverses: true)) {
                            scanAtBottom = true
                        }
                    }
                }

                switch state {
                case .scanning:
                    EmptyView()
                case .pairing:
                    statusBadge {
                        ProgressView().controlSize(.small).tint(.white)
                        Text("Pairing…")
                    }
                    .position(x: window.midX, y: window.midY)
                case .paired(let name):
                    statusBadge {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                        Text("Paired with \(name)")
                            .lineLimit(1)
                    }
                    .position(x: window.midX, y: window.midY)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.75), value: state)
        }
        .allowsHitTesting(false)
    }

    private var isPaired: Bool {
        if case .paired = state { return true }
        return false
    }

    private var bracketColor: Color {
        isPaired ? .white : .white.opacity(0.9)
    }

    private func statusBadge<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: RSpace.s2) {
            content()
        }
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, RSpace.s3)
        .frame(height: 32)
        .background(Color.black.opacity(0.55), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
    }
}

/// Four L-shaped corners with rounded elbows, drawn in the shape's own rect.
private struct CornerBrackets: Shape {
    var length: CGFloat
    var radius: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let r = min(radius, length)
        // top-left
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + length))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + length, y: rect.minY))
        // top-right
        path.move(to: CGPoint(x: rect.maxX - length, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r), control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + length))
        // bottom-right
        path.move(to: CGPoint(x: rect.maxX, y: rect.maxY - length))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - length, y: rect.maxY))
        // bottom-left
        path.move(to: CGPoint(x: rect.minX + length, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r), control: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - length))
        return path
    }
}

// MARK: - Camera QR Scanner (AVCaptureSession)

private struct QRScannerContainerView: View {
    let onScan: (String) -> Void

    var body: some View {
        #if targetEnvironment(simulator)
        VStack(spacing: RSpace.s2) {
            Image(systemName: "camera")
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(RColor.studioInk3)
            Text("No camera in Simulator")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(RColor.studioInk)
            Text("Copy the pairing code on your Mac and enter it below.")
                .font(.rCaption)
                .foregroundStyle(RColor.studioInk3)
                .multilineTextAlignment(.center)
                .padding(.horizontal, RSpace.s8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RColor.studio)
        #else
        QRCodeCameraScannerRepresentable(onScan: onScan)
        #endif
    }
}

private struct QRCodeCameraScannerRepresentable: UIViewControllerRepresentable {
    let onScan: (String) -> Void

    func makeUIViewController(context: Context) -> QRCodeCameraViewController {
        let controller = QRCodeCameraViewController()
        controller.onCodeScanned = onScan
        return controller
    }

    func updateUIViewController(_ uiViewController: QRCodeCameraViewController, context: Context) {
        uiViewController.onCodeScanned = onScan
    }
}

private final class QRCodeCameraViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCodeScanned: ((String) -> Void)?

    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didConfigure = false
    private var lastScannedPayload: String?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(rgb: 0x0E1217)
        checkCameraAndConfigure()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        lastScannedPayload = nil
        if didConfigure && !session.isRunning {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.session.startRunning()
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if session.isRunning {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.session.stopRunning()
            }
        }
    }

    private func checkCameraAndConfigure() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.configureSession()
                    } else {
                        self?.showFallbackLabel("Camera access is off. Allow it in Settings, or enter the code below.")
                    }
                }
            }
        default:
            showFallbackLabel("Camera unavailable. Enter the pairing code below.")
        }
    }

    private func configureSession() {
        guard !didConfigure else { return }
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            showFallbackLabel("No camera found. Enter the pairing code below.")
            return
        }

        session.addInput(input)
        let metadataOutput = AVCaptureMetadataOutput()
        guard session.canAddOutput(metadataOutput) else { return }
        session.addOutput(metadataOutput)
        metadataOutput.setMetadataObjectsDelegate(self, queue: .main)
        metadataOutput.metadataObjectTypes = [.qr]

        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)
        previewLayer = preview
        didConfigure = true

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.session.startRunning()
        }
    }

    private func showFallbackLabel(_ text: String) {
        let label = UILabel()
        label.text = text
        label.textColor = UIColor(white: 1, alpha: 0.72)
        label.font = .preferredFont(forTextStyle: .footnote)
        label.numberOfLines = 0
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 20),
            label.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -20),
        ])
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = readable.stringValue,
              value != lastScannedPayload else {
            return
        }
        lastScannedPayload = value
        onCodeScanned?(value)
    }
}

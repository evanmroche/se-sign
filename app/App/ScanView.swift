import AgentSignCore
import AVFoundation
import SwiftUI

/// Reads the pairing code with the camera. It takes only a pairing link, and it keeps no picture.
struct ScanView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    @State private var isAllowed: Bool?
    /// Why the last code is not for us, for 3 s.
    @State private var problem: String?
    @State private var isDone = false

    var body: some View {
        ScanPage(isDenied: isAllowed == false, problem: problem, camera: {
            if isAllowed == true { CameraView(isOn: !isDone, found: found) }
        }, openSettings: {
            if let u = URL(string: UIApplication.openSettingsURLString) { openURL(u) }
        }, paste: {
            model.closeSheet()
            model.screens.show(.paste, first: true)
        }, cancel: { model.closeSheet() })
        // iOS asks when the scanner opens the first time, and not before.
        .task(id: phase) {
            guard phase == .active, isAllowed != true else { return }
            let allowed = await AVCaptureDevice.requestAccess(for: .video)
            isAllowed = allowed && AVCaptureDevice.default(for: .video) != nil
        }
        .task(id: problem) {
            guard problem != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { problem = nil }
        }
    }

    private func found(_ text: String) {
        guard !isDone else { return }
        switch Scanned(text) {
        case .link(let link):
            isDone = true
            model.closeSheet()
            model.screens.show(.pair(link), first: true)
        case .no(let why):
            guard problem != why else { return }
            problem = why
            AccessibilityNotification.Announcement(why).post()
        }
    }
}

/// The scanner, dark in both looks. The panel under the camera is opaque, so its text never depends on
/// what the camera sees.
struct ScanPage<Camera: View>: View {
    @Environment(\.dynamicTypeSize) private var size
    @ScaledMetric(relativeTo: .title) private var symbol: CGFloat = Theme.Size.resultSymbol
    let isDenied: Bool
    let problem: String?
    @ViewBuilder let camera: Camera
    let openSettings: () -> Void
    let paste: () -> Void
    let cancel: () -> Void

    var body: some View {
        NavigationStack {
            GeometryReader { g in
                VStack(spacing: 0) {
                    if size.isAccessibilitySize {
                        // The camera keeps half of the screen, and the words scroll.
                        if !isDenied { view.frame(height: g.size.height / 2) }
                        ScrollView {
                            if isDenied { denied }
                            panel
                        }
                    } else {
                        if isDenied { denied } else { view }
                        panel
                    }
                }
            }
            .background(Theme.cardPage)
            .navigationTitle("Scan the code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel).tint(Theme.Ink.primary) } }
        }
        .environment(\.colorScheme, .dark)
        .presentationDragIndicator(.hidden)
        .presentationBackground(Theme.cardPage)
    }

    private var view: some View {
        ZStack {
            Color.black
            camera
            Corners().stroke(.white, style: StrokeStyle(lineWidth: Theme.Space.xs, lineCap: .round, lineJoin: .round))
                .aspectRatio(1, contentMode: .fit)
                .padding(Theme.Space.xl * 2)
        }
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Camera")
    }

    private var denied: some View {
        VStack(spacing: Theme.Space.s) {
            Image(.camera).resizable().scaledToFit().frame(width: symbol * 1.5, height: symbol * 1.5)
                .foregroundStyle(Theme.Ink.secondary).padding(.bottom, Theme.Space.s).accessibilityHidden(true)
            NameText("The camera is off").textRole(.status).accessibilityAddTraits(.isHeader)
            NameText("Turn it on, or paste the link.").textRole(.value, color: Theme.Ink.secondary)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, Theme.Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var panel: some View {
        VStack(spacing: Theme.Space.l) {
            if isDenied {
                VStack(spacing: Theme.Space.s) {
                    SheetButton(CardText.turnOnInSettings, action: openSettings)
                    pasteButton
                }
            } else {
                VStack(alignment: large ? .leading : .center, spacing: Theme.Space.xs) {
                    if let problem {
                        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                            Image(.notice).accessibilityHidden(true)
                            NameText(problem)
                        }
                        .textRole(.noticeTitle, color: Theme.Ink.warning)
                    }
                    if problem == nil || !large { NameText("Point the camera at the code on your server’s screen.").textRole(.row) }
                }
                .multilineTextAlignment(large ? .leading : .center)
                .frame(maxWidth: .infinity, alignment: large ? .leading : .center)
                pasteButton
            }
        }
        .padding(Theme.Space.xl)
        .frame(maxWidth: .infinity)
        .background(Theme.cardPage)
    }

    private var large: Bool { size.isAccessibilitySize }

    private var pasteButton: some View { SheetButton("Paste a link instead", .neutral, action: paste) }
}

/// Four corners around the middle square.
private struct Corners: Shape {
    func path(in r: CGRect) -> Path {
        let arm = r.width * 0.17, round = r.width * 0.08
        var p = Path()
        for (corner, x, y) in [(CGPoint(x: r.minX, y: r.minY), 1.0, 1.0), (CGPoint(x: r.maxX, y: r.minY), -1.0, 1.0),
                               (CGPoint(x: r.maxX, y: r.maxY), -1.0, -1.0), (CGPoint(x: r.minX, y: r.maxY), 1.0, -1.0)] {
            p.move(to: CGPoint(x: corner.x, y: corner.y + y * arm))
            p.addArc(tangent1End: corner, tangent2End: CGPoint(x: corner.x + x * arm, y: corner.y), radius: round)
            p.addLine(to: CGPoint(x: corner.x + x * arm, y: corner.y))
        }
        return p
    }
}

/// The picture of the camera, and the text of each QR code in it.
private struct CameraView: UIViewRepresentable {
    let isOn: Bool
    let found: (String) -> Void

    func makeCoordinator() -> Reader { Reader(found) }

    func makeUIView(context: Context) -> Preview {
        let v = Preview()
        v.layer.session = context.coordinator.session
        v.layer.videoGravity = .resizeAspectFill
        return v
    }

    func updateUIView(_ v: Preview, context: Context) {
        context.coordinator.found = found
        context.coordinator.run(isOn)
    }

    static func dismantleUIView(_ v: Preview, coordinator: Reader) { coordinator.run(false) }

    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        override var layer: AVCaptureVideoPreviewLayer { super.layer as! AVCaptureVideoPreviewLayer }
    }

    final class Reader: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let session = AVCaptureSession()
        var found: (String) -> Void
        /// Starting and stopping the camera blocks for a moment.
        private let queue = DispatchQueue(label: "camera")

        init(_ found: @escaping (String) -> Void) {
            self.found = found
            super.init()
            queue.async { [self] in
                guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else { return }
                session.addInput(input)
                let out = AVCaptureMetadataOutput()
                guard session.canAddOutput(out) else { return }
                session.addOutput(out)
                out.setMetadataObjectsDelegate(self, queue: .main)
                out.metadataObjectTypes = out.availableMetadataObjectTypes.filter { $0 == .qr }
            }
        }

        func run(_ on: Bool) {
            queue.async { [session] in
                if on, !session.isRunning { session.startRunning() }
                if !on, session.isRunning { session.stopRunning() }
            }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            let codes = objects.compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }
            // Two codes in the picture: ours comes first.
            if let text = codes.first(where: { if case .link = Scanned($0) { return true } else { return false } }) ?? codes.first { found(text) }
        }
    }
}

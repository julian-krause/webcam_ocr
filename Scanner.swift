import AVFoundation
import SwiftUI

@main
enum Main {
    static func main() throws {
        let arguments = CommandLine.arguments
        if arguments.contains("--selftest") { try selftest(output: arguments.last.flatMap { $0.hasSuffix(".pdf") ? $0 : nil }) }
        ScannerApp.main()
    }
}

/// Ein Dokument = eine PDF-Datei. Sie wird nach jeder Seite neu geschrieben, ein Absturz kostet also nichts.
struct Document {
    var pages: [Page] = []
    var url: URL?
}

@MainActor
final class Scanner: ObservableObject {
    static let shared = Scanner()
    static let folder = URL.documentsDirectory.appending(path: "Scans")

    @Published var devices: [AVCaptureDevice] = []
    @Published var deviceID = "" { didSet { if deviceID != oldValue { selectCamera() } } }
    @Published var document = Document()
    @Published var live = LiveSheet()
    @Published var status = "Bereit" { didSet { logger.notice("Status: \(self.status, privacy: .public)") } }
    @Published var heard = "Sprache startet …"
    let camera = Camera()
    private let voice = VoiceListener()
    private var commands: Task<Void, Never>? // auslösen, nacheinander
    private var processing: Task<Void, Never>? // Text lesen und speichern, nacheinander; blockiert das Auslösen nicht

    func start() {
        voice.onText = { [weak self] in self?.heard = $0 }
        voice.onCommand = { [weak self] in self?.run($0) }
        voice.start()
        camera.onLive = { [weak self] in self?.live = $0 }
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in self.refreshDevices() }
            }
        }
        Task {
            if await AVCaptureDevice.requestAccess(for: .video) { refreshDevices() }
            else { status = "Kamera in den Systemeinstellungen erlauben" }
        }
    }

    private func refreshDevices() {
        let known = devices
        // Eigens angeschlossene Kamera zuerst, dann iPhone, dann eingebaute. Schreibtischansichten zuletzt.
        devices = Camera.devices.sorted { rank($0) < rank($1) }
        if let best = devices.first, rank(best) < 2, !known.contains(best) { deviceID = best.uniqueID }
        if !devices.contains(where: { $0.uniqueID == deviceID }) { deviceID = devices.first?.uniqueID ?? "" }
        if devices.isEmpty { live = LiveSheet(); status = "Keine Kamera gefunden" }
    }

    private func rank(_ device: AVCaptureDevice) -> Int {
        device.isContinuityCamera ? 1 : device.deviceType == .deskViewCamera ? 3 : device.deviceType == .external ? 0 : 2
    }

    private func selectCamera() {
        guard let device = devices.first(where: { $0.uniqueID == deviceID }) else { return }
        camera.use(device) { self.status = $0 }
    }

    func run(_ command: Command) {
        commands = Task { [commands] in
            await commands?.value
            switch command {
            case .capture: await capture()
            case .newDocument: process { try self.finishDocument() }
            case .deleteLast: process { try await self.delete(self.document.pages.last?.id) }
            }
        }
    }

    private func process(_ work: @escaping () async throws -> Void) {
        processing = Task { [processing] in
            await processing?.value
            do { try await work() } catch { fail(error) }
        }
    }

    private func fail(_ error: Error) {
        status = error.localizedDescription
        NSSound(named: "Basso")?.play()
    }

    private func capture() async {
        status = "Nehme auf …"
        // Kurz warten, bis das Blatt ruhig liegt, sonst verwackelt das Foto.
        for _ in 0..<40 where !live.steady { try? await Task.sleep(for: .milliseconds(50)) }
        do {
            let photo = try await camera.photo()
            let (quad, certain) = try await Task.detached { try locateSheet(photo) }.value
            NSSound(named: "Tink")?.play() // Blatt sicher im Kasten, ab hier darf umgeblättert werden
            status = "Lese Text …"
            process {
                let page = try await Task.detached { try makePage(photo, quad, certain: certain) }.value
                try await self.store(self.document.pages + [page])
                self.status = "Seite \(self.document.pages.count) gespeichert" + (page.warning.map { ", aber: \($0)" } ?? "")
                if page.warning != nil { NSSound(named: "Funk")?.play() }
            }
        } catch { fail(error) }
    }

    /// Schreibt erst die Datei und übernimmt die Seiten danach, damit Anzeige und Datei nie auseinanderlaufen.
    private func store(_ pages: [Page]) async throws {
        guard !pages.isEmpty else {
            if let url = document.url { try FileManager.default.removeItem(at: url) } // nur die eigene, jetzt leere Datei
            document = Document()
            return
        }
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let isNew = document.url == nil
        let url = document.url ?? Self.folder.appending(path: "Scan \(Self.timestamp()).pdf")
        try await Task.detached { try makePDF(pages).write(to: url, options: isNew ? .withoutOverwriting : .atomic) }.value
        document = Document(pages: pages, url: url)
    }

    private static func timestamp() -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return format.string(from: Date())
    }

    private func finishDocument() throws {
        guard let url = document.url else { throw ScanError("Noch keine Seite aufgenommen") }
        status = "Fertig: \(url.lastPathComponent), \(document.pages.count) Seite(n)"
        document = Document()
        NSSound(named: "Glass")?.play()
    }

    func remove(_ page: Page) { process { try await self.delete(page.id) } }

    private func delete(_ id: UUID?) async throws {
        guard let index = document.pages.firstIndex(where: { $0.id == id }) else { throw ScanError("Keine Seite zum Löschen") }
        var pages = document.pages
        pages.remove(at: index)
        try await store(pages)
        status = "Seite \(index + 1) gelöscht"
        NSSound(named: "Pop")?.play()
    }

    /// Vor dem Beenden laufende Aufnahmen zu Ende speichern.
    func finish() async {
        await commands?.value
        await processing?.value
    }
}

// MARK: - Oberfläche

/// Kamerabild mit Live-Rahmen um das erkannte Blatt.
struct Preview: NSViewRepresentable {
    let session: AVCaptureSession
    let live: LiveSheet

    final class View: NSView {
        let video = AVCaptureVideoPreviewLayer()
        let outline = CAShapeLayer()
        var live = LiveSheet() { didSet { needsLayout = true } }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.backgroundColor = .black
            video.videoGravity = .resizeAspect
            outline.lineWidth = 4
            outline.lineJoin = .round
            layer?.addSublayer(video)
            layer?.addSublayer(outline)
        }
        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            video.frame = bounds
            outline.frame = bounds
            if let connection = video.connection { Camera.disableMirroring(connection) }
            let image = AVMakeRect(aspectRatio: live.imageSize, insideRect: bounds)
            let path = CGMutablePath()
            if let quad = live.quad {
                path.addLines(between: quad.scaled(image.width, image.height).corners.map { $0 + image.origin })
                path.closeSubpath()
            }
            let color: NSColor = !live.steady ? .systemYellow : live.good ? .systemGreen : .systemOrange
            outline.path = path
            outline.strokeColor = color.cgColor
            outline.fillColor = color.withAlphaComponent(0.15).cgColor
            CATransaction.commit()
        }
    }

    func makeNSView(context: Context) -> View {
        let view = View(frame: .zero)
        view.video.session = session
        return view
    }
    func updateNSView(_ view: View, context: Context) { view.live = live }
}

struct ContentView: View {
    @ObservedObject var scanner = Scanner.shared

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Picker("Kamera", selection: $scanner.deviceID) {
                    ForEach(scanner.devices, id: \.uniqueID) { Text($0.localizedName + ($0.deviceType == .deskViewCamera ? " (nur Videoqualität)" : "")).tag($0.uniqueID) }
                }
                Button("Ordner öffnen") {
                    try? FileManager.default.createDirectory(at: Scanner.folder, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(Scanner.folder)
                }
            }
            HStack(spacing: 12) {
                Preview(session: scanner.camera.session, live: scanner.live)
                    .frame(minWidth: 480, minHeight: 480)
                    .overlay(alignment: .bottom) {
                        Text(scanner.live.hint).font(.title3.bold()).padding(.horizontal, 14).padding(.vertical, 7)
                            .background(.regularMaterial, in: Capsule()).padding()
                    }
                pages
            }
            HStack {
                VStack(alignment: .leading) {
                    Text(scanner.status).font(.headline)
                    Text(scanner.heard).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button("Aufnehmen") { scanner.run(.capture) }.keyboardShortcut(.space, modifiers: [])
                Button("Neues Dokument") { scanner.run(.newDocument) }.keyboardShortcut("n")
            }
        }
        .padding()
    }

    private var pages: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
                    ForEach(Array(scanner.document.pages.enumerated()), id: \.element.id) { index, page in
                        VStack(spacing: 4) {
                            if let image = NSImage(data: page.jpeg) {
                                Image(nsImage: image).resizable().scaledToFit().border(.separator)
                                    .accessibilityLabel("Seite \(index + 1)")
                            }
                            HStack {
                                Text("Seite \(index + 1)")
                                Spacer()
                                Button { scanner.remove(page) } label: { Image(systemName: "trash") }
                                    .buttonStyle(.borderless).accessibilityLabel("Seite \(index + 1) löschen")
                            }
                            if let warning = page.warning {
                                Label(warning, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                            }
                        }
                        .id(page.id)
                    }
                }
                .padding(.trailing, 8)
            }
            .frame(width: 260)
            .onChange(of: scanner.document.pages.last?.id) { _, id in proxy.scrollTo(id, anchor: .bottom) }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { Scanner.shared.start() }
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        Task { @MainActor in
            await Scanner.shared.finish()
            app.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

struct ScannerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene { Window("Webcam-Scanner", id: "main") { ContentView() } }
}

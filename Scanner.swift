import AVFoundation
import CoreImage.CIFilterBuiltins
import PDFKit
import OSLog
import Speech
import SwiftUI
import Vision

/// Ansehen: log show --last 5m --predicate 'subsystem == "local.webcam-scanner"'. Nie Gesprochenes oder Dokumenttext loggen.
let logger = Logger(subsystem: "local.webcam-scanner", category: "app")

// MARK: - Sprachbefehle

enum Command { case capture, newDocument }

/// Der zuerst gesagte Befehl gewinnt, damit „Aufnehmen … neues Dokument“ nie die Seite verschluckt.
func command(in text: String) -> Command? {
    let t = text.lowercased()
    let found: [(String, Command)] = [("aufnehmen", .capture), ("aufnahme", .capture), ("foto", .capture), ("neues dokument", .newDocument)]
    return found.compactMap { word, cmd in t.range(of: word).map { ($0.lowerBound, cmd) } }
        .min { $0.0 < $1.0 }?.1
}

final class VoiceListener {
    var onText: (String) -> Void = { _ in }
    var onCommand: (Command) -> Void = { _ in }

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "de-DE"))
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var generation = 0

    func start() {
        SFSpeechRecognizer.requestAuthorization { status in
            AVCaptureDevice.requestAccess(for: .audio) { micAllowed in
                DispatchQueue.main.async {
                    guard status == .authorized, micAllowed else {
                        return self.onText("Sprache aus: Mikrofon und Spracherkennung in den Systemeinstellungen erlauben")
                    }
                    guard self.recognizer?.supportsOnDeviceRecognition == true else {
                        return self.onText("Sprache aus: Diktat für Deutsch in den Systemeinstellungen > Tastatur laden")
                    }
                    // Mikrofonwechsel (z. B. AirPods) hält die Engine an.
                    NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: self.engine, queue: .main) { _ in
                        self.startEngine()
                    }
                    self.startEngine()
                    self.listen()
                }
            }
        }
    }

    private func startEngine() {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return onText("Kein Mikrofon gefunden") }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            self.lock.withLock { self.request }?.append(buffer)
        }
        logger.notice("Mikrofon: \(format.sampleRate) Hz, \(format.channelCount) Kanäle")
        do { try engine.start() } catch { onText("Mikrofon: \(error.localizedDescription)") }
    }

    private func listen() {
        generation += 1
        let current = generation
        task?.cancel()
        let new = SFSpeechAudioBufferRecognitionRequest()
        new.requiresOnDeviceRecognition = true
        new.contextualStrings = ["Aufnehmen", "Neues Dokument"]
        lock.withLock { request = new }
        task = recognizer?.recognitionTask(with: new) { result, error in
            DispatchQueue.main.async {
                guard current == self.generation else { return }
                let text = result?.bestTranscription.formattedString ?? ""
                if !text.isEmpty { self.onText("Gehört: " + text.suffix(60)) }
                if let cmd = command(in: text) {
                    logger.notice("Sprachbefehl: \(String(describing: cmd), privacy: .public)")
                    self.onCommand(cmd)
                    self.restart(after: 1) // Pause, damit der Wortrest nicht doppelt auslöst
                } else if let error {
                    logger.notice("Sprachfehler: \((error as NSError).domain, privacy: .public) \((error as NSError).code)")
                    if (error as NSError).code != 1110 { self.onText("Sprache: \(error.localizedDescription)") } // 1110 = Stille
                    self.restart(after: 0.5)
                } else if result?.isFinal == true {
                    self.restart(after: 0)
                }
            }
        }
    }

    private func restart(after delay: Double) {
        generation += 1
        lock.withLock { request = nil }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.listen() }
    }
}

// MARK: - Blatt erkennen, ausrichten, Text lesen, PDF

struct ScanError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

struct Page {
    let jpeg: Data
    let lines: [(text: String, box: CGRect)] // Box normiert, Ursprung unten links
}

let ciContext = CIContext()

func recognize(_ image: CGImage, _ level: VNRequestTextRecognitionLevel) throws -> [(text: String, box: CGRect, confidence: Float)] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = level
    request.recognitionLanguages = ["de-DE", "en-US"]
    try VNImageRequestHandler(cgImage: image).perform([request])
    return (request.results ?? []).compactMap { line in
        line.topCandidates(1).first.map { ($0.string, line.boundingBox, $0.confidence) }
    }
}

func scan(_ photo: CIImage) throws -> Page {
    let detect = VNDetectDocumentSegmentationRequest()
    try VNImageRequestHandler(ciImage: photo).perform([detect])
    guard let sheet = detect.results?.first, sheet.confidence > 0.5 else { throw ScanError("Kein Blatt erkannt, bitte noch einmal") }

    func point(_ p: CGPoint) -> CGPoint {
        CGPoint(x: photo.extent.minX + p.x * photo.extent.width, y: photo.extent.minY + p.y * photo.extent.height)
    }
    let warp = CIFilter.perspectiveCorrection()
    warp.inputImage = photo
    warp.topLeft = point(sheet.topLeft)
    warp.topRight = point(sheet.topRight)
    warp.bottomLeft = point(sheet.bottomLeft)
    warp.bottomRight = point(sheet.bottomRight)
    guard let flat = warp.outputImage else { throw ScanError("Ausrichten fehlgeschlagen") }

    // Quer oder kopfüber liegende Blätter: die Drehung mit dem am besten lesbaren Text gewinnt.
    var best: (score: Float, image: CGImage)?
    for orientation in [CGImagePropertyOrientation.up, .right, .down, .left] {
        let turned = flat.oriented(orientation)
        guard let image = ciContext.createCGImage(turned, from: turned.extent) else { continue }
        let score = try recognize(image, .fast).reduce(Float(0)) { $0 + $1.confidence * Float($1.text.count) }
        if best == nil || score > best!.score { best = (score, image) }
    }
    guard let image = best?.image,
          let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    else { throw ScanError("Bild konnte nicht verarbeitet werden") }
    return Page(jpeg: jpeg, lines: try recognize(image, .accurate).map { ($0.text, $0.box) })
}

func makePDF(_ pages: [Page]) throws -> Data {
    let data = NSMutableData()
    guard let consumer = CGDataConsumer(data: data), let pdf = CGContext(consumer: consumer, mediaBox: nil, nil)
    else { throw ScanError("PDF konnte nicht erstellt werden") }
    for page in pages {
        guard let source = CGDataProvider(data: page.jpeg as CFData),
              let image = CGImage(jpegDataProviderSource: source, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw ScanError("Seite konnte nicht gelesen werden") }
        let scale = 842 / CGFloat(max(image.width, image.height)) // lange Seite = A4
        var media = CGRect(x: 0, y: 0, width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        pdf.beginPage(mediaBox: &media)
        pdf.draw(image, in: media)
        pdf.setTextDrawingMode(.invisible) // durchsuchbar, aber unsichtbar über dem Bild
        for (text, box) in page.lines {
            let height = box.height * media.height
            let font = CTFontCreateWithName("Helvetica" as CFString, height * 0.8, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
            let width = CTLineGetTypographicBounds(line, nil, nil, nil)
            guard width > 0 else { continue }
            pdf.textMatrix = CGAffineTransform(a: box.width * media.width / width, b: 0, c: 0, d: 1,
                                               tx: box.minX * media.width, ty: box.minY * media.height + height * 0.2)
            CTLineDraw(line, pdf)
        }
        pdf.endPage()
    }
    pdf.closePDF()
    return data as Data
}

// MARK: - Kamera

// @unchecked: veränderlicher Zustand wird nur auf `queue` angefasst.
final class Camera: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "kamera")
    private var waiting: CheckedContinuation<CIImage, Error>?

    static var devices: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
                                         mediaType: .video, position: .unspecified).devices
    }

    func use(_ device: AVCaptureDevice, onError: @escaping (String) -> Void) {
        queue.async { [self] in
            session.beginConfiguration()
            session.inputs.forEach(session.removeInput)
            if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
            do {
                let input = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(input) else { throw ScanError("nicht verwendbar") }
                session.addInput(input)
                if !session.outputs.contains(output) {
                    guard session.canAddOutput(output) else { throw ScanError("liefert keine Fotos") }
                    session.addOutput(output)
                }
            } catch {
                DispatchQueue.main.async { onError("Kamera \(device.localizedName): \(error.localizedDescription)") }
            }
            session.commitConfiguration()
            if !session.isRunning { session.startRunning() }
        }
    }

    func photo() async throws -> CIImage {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard session.isRunning, let connection = output.connection(with: .video), connection.isActive else {
                    return continuation.resume(throwing: ScanError("Keine Kamera aktiv"))
                }
                if connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = false
                }
                let settings = AVCapturePhotoSettings()
                // Erst hier lesen: das aktive Format ändert sich nach dem Start, eine alte Größe lässt capturePhoto abstürzen.
                let device = (session.inputs.first as? AVCaptureDeviceInput)?.device
                if let size = device?.activeFormat.supportedMaxPhotoDimensions.max(by: { $0.width < $1.width }) {
                    output.maxPhotoDimensions = size
                    settings.maxPhotoDimensions = size
                }
                waiting = continuation
                output.capturePhoto(with: settings, delegate: self)
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let image = photo.fileDataRepresentation().flatMap { CIImage(data: $0, options: [.applyOrientationProperty: true]) }
        queue.async { [self] in
            if let image, error == nil { waiting?.resume(returning: image) }
            else { waiting?.resume(throwing: error ?? ScanError("Foto fehlgeschlagen")) }
            waiting = nil
        }
    }
}

struct Preview: NSViewRepresentable {
    let session: AVCaptureSession
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.backgroundColor = .black
        view.layer = layer
        view.wantsLayer = true
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

// MARK: - App

@MainActor
final class Scanner: ObservableObject {
    static let shared = Scanner()
    static let folder = URL.documentsDirectory.appending(path: "Scans")

    @Published var devices: [AVCaptureDevice] = []
    @Published var deviceID = "" { didSet { if deviceID != oldValue { selectCamera() } } }
    @Published var pages: [Page] = []
    @Published var status = "Bereit" { didSet { logger.notice("Status: \(self.status, privacy: .public)") } }
    @Published var heard = "Sprache startet …"
    let camera = Camera()
    private let voice = VoiceListener()
    private var last: Task<Void, Never>?

    func start() {
        voice.onText = { [weak self] in self?.heard = $0 }
        voice.onCommand = { [weak self] in self?.run($0) }
        voice.start()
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
        devices = Camera.devices
        if !devices.contains(where: { $0.uniqueID == deviceID }) { deviceID = devices.first?.uniqueID ?? "" }
        if devices.isEmpty { status = "Keine Kamera gefunden" }
    }

    private func selectCamera() {
        guard let device = devices.first(where: { $0.uniqueID == deviceID }) else { return }
        camera.use(device) { self.status = $0 }
    }

    /// Befehle laufen nacheinander: „Neues Dokument“ wartet auf eine noch laufende Aufnahme.
    func run(_ command: Command) {
        last = Task { [last] in
            await last?.value
            do {
                switch command {
                case .capture: try await capture()
                case .newDocument: try save()
                }
            } catch {
                status = error.localizedDescription
                NSSound(named: "Basso")?.play()
            }
        }
    }

    private func capture() async throws {
        status = "Nehme auf …"
        let photo = try await camera.photo()
        NSSound(named: "Tink")?.play() // ab hier darf umgeblättert werden
        status = "Lese Text …"
        let page = try await Task.detached { try scan(photo) }.value
        pages.append(page)
        status = page.lines.isEmpty ? "Seite \(pages.count) aufgenommen, aber kein Text erkannt" : "Seite \(pages.count) aufgenommen"
    }

    private func save() throws {
        guard !pages.isEmpty else { throw ScanError("Noch keine Seite aufgenommen") }
        try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let url = Self.folder.appending(path: "Scan \(format.string(from: Date())).pdf")
        try makePDF(pages).write(to: url, options: .withoutOverwriting)
        pages = []
        status = "Gespeichert: \(url.lastPathComponent)"
        NSSound(named: "Glass")?.play()
    }

    /// Offene Seiten beim Beenden sichern. false = Beenden abbrechen.
    func finish() async -> Bool {
        await last?.value
        guard !pages.isEmpty else { return true }
        do { try save(); return true } catch {
            let alert = NSAlert()
            alert.messageText = "\(pages.count) Seite(n) nicht gespeichert"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "Abbrechen")
            alert.addButton(withTitle: "Trotzdem beenden")
            return alert.runModal() == .alertSecondButtonReturn
        }
    }
}

struct ContentView: View {
    @ObservedObject var scanner = Scanner.shared

    var body: some View {
        VStack(spacing: 12) {
            Picker("Kamera", selection: $scanner.deviceID) {
                ForEach(scanner.devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
            }
            HStack(spacing: 12) {
                Preview(session: scanner.camera.session).frame(minWidth: 480, minHeight: 320)
                if let page = scanner.pages.last, let image = NSImage(data: page.jpeg) {
                    Image(nsImage: image).resizable().scaledToFit().frame(width: 240)
                        .accessibilityLabel("Zuletzt aufgenommene Seite")
                }
            }
            HStack {
                VStack(alignment: .leading) {
                    Text(scanner.status).font(.headline)
                    Text(scanner.heard).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Text("Seiten: \(scanner.pages.count)").monospacedDigit()
                Button("Aufnehmen") { scanner.run(.capture) }.keyboardShortcut(.space, modifiers: [])
                Button("Neues Dokument") { scanner.run(.newDocument) }.keyboardShortcut("n")
            }
        }
        .padding()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) { Scanner.shared.start() }
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        Task { @MainActor in app.reply(toApplicationShouldTerminate: await Scanner.shared.finish()) }
        return .terminateLater
    }
}

struct ScannerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene { Window("Webcam-Scanner", id: "main") { ContentView() } }
}

@main
enum Main {
    static func main() throws {
        if CommandLine.arguments.contains("--selftest") { try selftest() } else { ScannerApp.main() }
    }
}

// MARK: - Selbsttest (./build.sh test)

func selftest() throws {
    precondition(command(in: "Aufnehmen") == .capture)
    precondition(command(in: "Mach ein Foto") == .capture)
    precondition(command(in: "Ja, neues Dokument.") == .newDocument)
    precondition(command(in: "aufnehmen und neues Dokument") == .capture)
    precondition(command(in: "ein Dokument") == nil)

    // Schräg fotografiertes Blatt auf dunklem Tisch, in allen vier Drehungen.
    let sheet = CGContext(data: nil, width: 1240, height: 1754, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    sheet.setFillColor(.white)
    sheet.fill(CGRect(x: 0, y: 0, width: 1240, height: 1754))
    let font = CTFontCreateWithName("Helvetica" as CFString, 44, nil)
    for (i, text) in ["Rechnung Nummer 4711", "Sehr geehrte Damen und Herren,", "wir danken für Ihren Auftrag.",
                      "Der Betrag ist sofort fällig.", "Mit freundlichen Grüßen"].enumerated() {
        sheet.textPosition = CGPoint(x: 140, y: 1500 - i * 130)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font])), sheet)
    }
    let flat = CIImage(cgImage: sheet.makeImage()!)
    var pages: [Page] = []
    for orientation in [CGImagePropertyOrientation.up, .right, .down, .left] {
        let warp = CIFilter.perspectiveTransform()
        warp.inputImage = flat.oriented(orientation)
        let wide = orientation == .right || orientation == .left
        let (w, h): (CGFloat, CGFloat) = wide ? (1754, 1240) : (1240, 1754)
        warp.topLeft = CGPoint(x: 400, y: 150 + h)
        warp.topRight = CGPoint(x: 330 + w, y: 220 + h)
        warp.bottomLeft = CGPoint(x: 300, y: 200)
        warp.bottomRight = CGPoint(x: 400 + w, y: 150)
        let table = CIImage(color: CIColor(red: 0.25, green: 0.18, blue: 0.12)).cropped(to: CGRect(x: 0, y: 0, width: 2500, height: 2100))
        pages.append(try scan(warp.outputImage!.composited(over: table)))
    }
    let pdf = PDFDocument(data: try makePDF(pages))!
    precondition(pdf.pageCount == 4)
    for i in 0..<4 {
        let page = pdf.page(at: i)!, text = page.string ?? "", size = page.bounds(for: .mediaBox).size
        print("Seite \(i + 1): \(Int(size.width))x\(Int(size.height))\n\(text)\n")
        precondition(size.height > size.width, "Drehung falsch")
        precondition(text.contains("Rechnung Nummer 4711") && text.contains("Grüßen"), "Text fehlt")
    }
    if let path = CommandLine.arguments.last, path.hasSuffix(".pdf") { pdf.write(toFile: path) }
    print("Selbsttest OK")
}

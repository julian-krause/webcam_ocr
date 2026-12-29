import AVFoundation
import CoreImage

/// Was die Vorschau gerade zeigt. Ecken in Anteilen des Bildes (0...1, Ursprung unten links).
struct LiveSheet: Equatable {
    var quad: Quad?
    var good = false // Kanten sicher und genug Auflösung
    var steady = false
    var hint = "Blatt ins Bild legen"
    var imageSize = CGSize(width: 4, height: 3)
}

/// `session`, `output` und `waiting` nur auf `queue`, die Live-Erkennung nur auf `liveQueue`.
final class Camera: NSObject, @unchecked Sendable {
    let session = AVCaptureSession()
    var onLive: (LiveSheet) -> Void = { _ in } // kommt auf dem Hauptthread
    private let output = AVCapturePhotoOutput()
    private let video = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "kamera")
    private let liveQueue = DispatchQueue(label: "live", qos: .userInitiated)
    private var waiting: CheckedContinuation<CIImage, Error>?
    private var history: [Quad] = []
    private var misses = 0
    private var lastFrame = 0.0
    private var photoScale: CGFloat = 1 // Foto ist so viel größer als das Livebild
    private var isDeskView = false // Apple liefert sie nur in Videoauflösung

    static var devices: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
                                         mediaType: .video, position: .unspecified).devices
    }

    func use(_ device: AVCaptureDevice, onError: @escaping (String) -> Void) {
        queue.async { [self] in
            session.beginConfiguration()
            session.inputs.forEach(session.removeInput)
            do {
                let input = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(input) else { throw ScanError("nicht verwendbar") }
                session.addInput(input)
                if session.outputs.isEmpty {
                    video.alwaysDiscardsLateVideoFrames = true
                    video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                    video.setSampleBufferDelegate(self, queue: liveQueue)
                    guard session.canAddOutput(output), session.canAddOutput(video) else { throw ScanError("liefert keine Fotos") }
                    session.addOutput(output)
                    session.addOutput(video)
                    output.maxPhotoQualityPrioritization = .quality
                }
            } catch {
                DispatchQueue.main.async { onError("Kamera \(device.localizedName): \(error.localizedDescription)") }
            }
            // iPhone: ohne diesen Schalter liefert macOS nur Videoauflösung statt 12 Megapixel. Muss vor dem Start stehen.
            // Apple führt ihn als veraltet, maxPhotoDimensions bietet fürs iPhone am Mac aber nur 1920 x 1440 an.
            if output.connection(with: .video) != nil { output.isHighResolutionCaptureEnabled = device.isContinuityCamera }
            for connection in [output.connection(with: .video), video.connection(with: .video)].compactMap({ $0 }) {
                Self.disableMirroring(connection)
            }
            session.commitConfiguration()
            // Erst nach commit setzen und bis nach dem Start sperren, sonst stellt die Session ihr eigenes Format ein.
            let locked = (try? device.lockForConfiguration()) != nil
            if locked, let format = Self.bestFormat(device) { device.activeFormat = format }
            if !session.isRunning { session.startRunning() }
            if locked { device.unlockForConfiguration() }
            let width = CGFloat(device.activeFormat.formatDescription.dimensions.width)
            liveQueue.async { 
                self.photoScale = device.isContinuityCamera ? 4032 / width : 1
                self.isDeskView = device.deviceType == .deskViewCamera
                self.history = []
            }
            logger.notice("Kamera: \(device.deviceType.rawValue, privacy: .public) \(device.activeFormat.formatDescription.dimensions.width) x \(device.activeFormat.formatDescription.dimensions.height)")
        }
    }

    /// Format, in dem ein A4-Blatt die meisten Pixel bekommt; bei Gleichstand Hochformat.
    private static func bestFormat(_ device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        func a4Pixels(_ d: CMVideoDimensions) -> Double {
            let w = Double(d.width), h = Double(d.height), a4 = 297.0 / 210
            return max(min(h, w * a4), min(w, h * a4))
        }
        func rank(_ f: AVCaptureDevice.Format) -> (Double, Double, Int32) {
            let d = f.formatDescription.dimensions
            return (f.supportedMaxPhotoDimensions.map(a4Pixels).max() ?? 0, a4Pixels(d), d.height)
        }
        // Unter 5 Bildern pro Sekunde wäre der Live-Rahmen unbrauchbar.
        return device.formats.filter { $0.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 5 } }.max { rank($0) < rank($1) }
    }

    /// Gespiegelt wäre die Schrift unlesbar.
    static func disableMirroring(_ connection: AVCaptureConnection) {
        guard connection.isVideoMirroringSupported else { return }
        connection.automaticallyAdjustsVideoMirroring = false
        connection.isVideoMirrored = false
    }

    func photo() async throws -> CIImage {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard session.isRunning, let connection = output.connection(with: .video), connection.isActive else {
                    return continuation.resume(throwing: ScanError("Keine Kamera aktiv"))
                }
                let settings = AVCapturePhotoSettings()
                settings.photoQualityPrioritization = output.maxPhotoQualityPrioritization
                // Erst hier lesen: das aktive Format ändert sich nach dem Start, eine alte Größe lässt capturePhoto abstürzen.
                let device = (session.inputs.first as? AVCaptureDeviceInput)?.device
                if output.isHighResolutionCaptureEnabled {
                    settings.isHighResolutionPhotoEnabled = true
                } else if let size = device?.activeFormat.supportedMaxPhotoDimensions.max(by: { $0.width < $1.width }) {
                    output.maxPhotoDimensions = size
                    settings.maxPhotoDimensions = size
                }
                waiting = continuation
                output.capturePhoto(with: settings, delegate: self)
            }
        }
    }
}

extension Camera: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let image = photo.fileDataRepresentation().flatMap { CIImage(data: $0, options: [.applyOrientationProperty: true]) }
        if let image { logger.notice("Foto: \(Int(image.extent.width)) x \(Int(image.extent.height))") }
        queue.async { [self] in
            if let image, error == nil { waiting?.resume(returning: image) }
            else { waiting?.resume(throwing: error ?? ScanError("Foto fehlgeschlagen")) }
            waiting = nil
        }
    }
}

extension Camera: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastFrame > 0.08, let buffer = sample.imageBuffer else { return } // rund 12 Bilder/s genügen
        lastFrame = now
        let image = CIImage(cvPixelBuffer: buffer)
        var live = LiveSheet(imageSize: image.extent.size)
        do {
            let (found, certain) = try locateSheet(image)
            let quad = found.scaled(1 / image.extent.width, 1 / image.extent.height)
            // Sprung = Blatt bewegt oder gewechselt, dann neu anfangen statt zu mitteln.
            if let last = history.last, last.maxDistance(to: quad) > 0.008 { history = [] }
            history = history.suffix(5) + [quad]
            misses = 0
            live.quad = Quad(corners: (0..<4).map { i in
                history.reduce(CGPoint.zero) { $0 + $1.corners[i] } * (1 / CGFloat(history.count))
            })
            let dpi = Int((found.area / (8.27 * 11.69)).squareRoot() * photoScale) // angenommen A4
            live.good = certain && dpi >= minimumDPI
            live.steady = history.count >= 4
            live.hint = !live.steady ? "Ruhig halten" : !certain ? "Kante unsicher, dunklere Unterlage verwenden"
                : !live.good && isDeskView ? "Nur \(dpi) dpi: Schreibtischansicht ist zu grob, Hauptkamera wählen"
                : live.good ? "Bereit (\(dpi) dpi): „Aufnehmen“ sagen" : found.liesAcross(image.extent.size) ? "Nur \(dpi) dpi: Blatt um 90° drehen"
                : "Nur \(dpi) dpi: näher heran oder bessere Kamera wählen"
        } catch {
            misses += 1
            if misses < 3, let last = history.last { // einzelner Aussetzer lässt den Rahmen nicht flackern
                live.quad = last
                live.hint = "Ruhig halten"
            } else {
                history = []
                live.hint = error.localizedDescription
            }
        }
        DispatchQueue.main.async { self.onLive(live) }
    }
}

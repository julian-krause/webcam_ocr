import AVFoundation
import OSLog
import Speech

/// Ansehen: log show --last 5m --predicate 'subsystem == "local.webcam-scanner"'. Nie Gesprochenes oder Dokumenttext loggen.
let logger = Logger(subsystem: "local.webcam-scanner", category: "app")

// MARK: - Sprachbefehle

enum Command { case capture, newDocument, deleteLast }

/// Der zuerst gesagte Befehl gewinnt, damit „Aufnehmen … neues Dokument“ nie die Seite verschluckt.
func command(in text: String) -> Command? {
    let t = text.lowercased()
    let found: [(String, Command)] = [("aufnehmen", .capture), ("aufnahme", .capture), ("foto", .capture), ("neues dokument", .newDocument),
                                      ("seite löschen", .deleteLast)]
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
        new.contextualStrings = ["Aufnehmen", "Neues Dokument", "Letzte Seite löschen"]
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

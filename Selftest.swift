import AppKit
import CoreImage.CIFilterBuiltins
import PDFKit
import Vision

// ./build.sh test: künstliche Fotos mit bekannten Ecken, dazu Sprachbefehle und PDF.

private let letter = ["Rechtsanwälte Muster & Partner", "Aktenzeichen: 12 O 345/26", "Sehr geehrte Damen und Herren,",
    "in der vorbezeichneten Angelegenheit zeigen wir an, dass wir die", "rechtlichen Interessen der Klägerin vertreten. Eine auf uns lautende",
    "Vollmacht ist beigefügt. Wir fordern Sie auf, den offenen Betrag in", "Höhe von 4.711,50 Euro bis zum 15.01.2027 auf das unten genannte",
    "Konto zu überweisen. Nach fruchtlosem Ablauf der Frist werden wir", "ohne weitere Ankündigung gerichtliche Schritte einleiten.", "Mit freundlichen Grüßen"]

/// A4-Brief mit 11-Punkt-Schrift, Druck auf Wunsch leicht schief.
private func sheet(printSkew: CGFloat = 0, handwritten: Bool = false) -> CIImage {
    let context = CGContext(data: nil, width: 1654, height: 2339, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(srgbRed: 0.95, green: 0.95, blue: 0.93, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 1654, height: 2339))
    context.translateBy(x: 827, y: 1170); context.rotate(by: printSkew * .pi / 180); context.translateBy(x: -827, y: -1170)
    context.setFillColor(CGColor(srgbRed: 0.1, green: 0.2, blue: 0.5, alpha: 1))
    context.fill(CGRect(x: 1250, y: 2050, width: 220, height: 120))
    let font = CTFontCreateWithName((handwritten ? "Bradley Hand" : "Times New Roman") as CFString, (handwritten ? 15 : 11) * 200 / 72, nil)
    let ink = handwritten ? CGColor(srgbRed: 0.5, green: 0.55, blue: 0.78, alpha: 1) : .black
    for (i, text) in letter.enumerated() {
        context.textPosition = CGPoint(x: 197, y: 1900 - i * 62)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): ink])), context)
    }
    return CIImage(cgImage: context.makeImage()!)
}

private struct TestScene { let name: String, photo: CIImage, truth: Quad }

/// Lochkamera: das Blatt wird im Raum gekippt und gedreht, daher stimmen Perspektive und Ecken exakt.
private func scene(_ name: String, table: (CGFloat, CGFloat, CGFloat), size: CGSize = CGSize(width: 1328, height: 1760), tiltX: CGFloat, tiltY: CGFloat,
                   turn: CGFloat, fill: CGFloat, shadow: Bool = true, grainy: CGFloat = 0.08, finger: Bool = false, under: Bool = false, printSkew: CGFloat = 0, handwritten: Bool = false, seed: UInt64) -> TestScene {
    let f = 0.9 * max(size.width, size.height), distance = f * 297 / (fill * size.height)
    func project(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        let (x1, y1) = (x * cos(turn) - y * sin(turn), x * sin(turn) + y * cos(turn))
        let (y2, z2) = (y1 * cos(tiltX), y1 * sin(tiltX))
        let (x3, z3) = (x1 * cos(tiltY) + z2 * sin(tiltY), -x1 * sin(tiltY) + z2 * cos(tiltY))
        return CGPoint(x: size.width / 2 + f * x3 / (distance + z3), y: size.height / 2 + f * y2 / (distance + z3))
    }
    func place(_ image: CIImage, _ q: [CGPoint]) -> CIImage {
        let warp = CIFilter.perspectiveTransform()
        warp.inputImage = image
        (warp.topLeft, warp.topRight, warp.bottomRight, warp.bottomLeft) = (q[0], q[1], q[2], q[3])
        return warp.outputImage!
    }
    let frame = CGRect(origin: .zero, size: size)
    let q = [project(-105, 148.5), project(105, 148.5), project(105, -148.5), project(-105, -148.5)]
    let noise = CIFilter.randomGenerator().outputImage!.transformed(by: CGAffineTransform(translationX: CGFloat(seed) * -37, y: CGFloat(seed) * -91))
    // Holzmaserung: stark in die Länge gezogenes Rauschen
    let grain = noise.transformed(by: CGAffineTransform(scaleX: 60, y: 3)).applyingFilter("CIColorMatrix", parameters: [
        "inputRVector": CIVector(x: grainy, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: grainy, y: 0, z: 0, w: 0),
        "inputBVector": CIVector(x: grainy, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
        "inputBiasVector": CIVector(x: table.0 - grainy / 2, y: table.1 - grainy / 2, z: table.2 - grainy / 2, w: 1)]).cropped(to: frame)
    var image = grain
    if shadow { // weicher Schlagschatten neben dem Blatt
        let dark = place(CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.35)).cropped(to: CGRect(x: 0, y: 0, width: 100, height: 100)),
                         q.map { $0 + CGPoint(x: 9, y: -9) })
        image = dark.applyingGaussianBlur(sigma: 7).composited(over: image).cropped(to: frame)
    }
    if under { // zweites Blatt schaut darunter hervor
        image = place(sheet(), q.map { $0 + CGPoint(x: 45, y: 30) }).composited(over: image)
    }
    image = place(sheet(printSkew: printSkew, handwritten: handwritten), q).composited(over: image)
    if finger {
        let c = (q[1] + q[2]) * 0.5
        let tip = CIFilter.radialGradient()
        tip.center = c; tip.radius0 = 52; tip.radius1 = 55
        tip.color0 = CIColor(red: 0.8, green: 0.6, blue: 0.5); tip.color1 = CIColor(red: 0.8, green: 0.6, blue: 0.5, alpha: 0)
        image = tip.outputImage!.cropped(to: frame).composited(over: image)
    }
    // Lichtabfall, leichte Unschärfe und Sensorrauschen
    let light = CIFilter.linearGradient()
    light.point0 = .zero; light.point1 = CGPoint(x: size.width, y: size.height)
    light.color0 = CIColor(red: 0.62, green: 0.6, blue: 0.56); light.color1 = CIColor(red: 1, green: 1, blue: 1)
    image = image.applyingFilter("CIMultiplyCompositing", parameters: ["inputBackgroundImage": light.outputImage!.cropped(to: frame)])
    let speckle = noise.applyingFilter("CIColorMatrix", parameters: [
        "inputRVector": CIVector(x: 0.06, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0.06, z: 0, w: 0),
        "inputBVector": CIVector(x: 0, y: 0, z: 0.06, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
        "inputBiasVector": CIVector(x: -0.03, y: -0.03, z: -0.03, w: 0)])
    image = image.applyingGaussianBlur(sigma: 0.7).cropped(to: frame)
        .applyingFilter("CIAdditionCompositing", parameters: ["inputBackgroundImage": speckle.cropped(to: frame)]).cropped(to: frame)
    let fixed = CIImage(cgImage: ciContext.createCGImage(image, from: frame, format: .RGBA8, colorSpace: sRGB)!)
    return TestScene(name: name, photo: fixed, truth: Quad(corners: q))
}

/// Größter Eckenfehler in Prozent der Bildlänge; die Zählrichtung der Ecken ist egal.
private func cornerError(_ quad: Quad, _ scene: TestScene) -> CGFloat {
    let long = max(scene.photo.extent.width, scene.photo.extent.height)
    return (0..<4).map { r in Quad(corners: (0..<4).map { quad.corners[($0 + r) % 4] }).maxDistance(to: scene.truth) }.min()! / long * 100
}

private func similarity(_ text: String) -> Double {
    let words = letter.joined(separator: " ").split(separator: " ").map(String.init)
    let found = Set(text.split(whereSeparator: \.isWhitespace).map(String.init))
    return Double(words.filter(found.contains).count) / Double(words.count)
}

func selftest(output: String?) throws {
    precondition(command(in: "Aufnehmen") == .capture)
    precondition(command(in: "Mach ein Foto") == .capture)
    precondition(command(in: "Ja, neues Dokument.") == .newDocument)
    precondition(command(in: "aufnehmen und neues Dokument") == .capture)
    precondition(command(in: "Letzte Seite löschen") == .deleteLast)
    precondition(command(in: "ein Dokument") == nil)

    let wood = (0.45, 0.32, 0.2) as (CGFloat, CGFloat, CGFloat), light = (0.86, 0.85, 0.83) as (CGFloat, CGFloat, CGFloat)
    let dark = (0.15, 0.15, 0.17) as (CGFloat, CGFloat, CGFloat)
    let scenes = [
        scene("Holz, gerade", table: wood, tiltX: 0.05, tiltY: 0.02, turn: 0.02, fill: 0.85, seed: 1),
        scene("Holz, gekippt", table: wood, tiltX: 0.45, tiltY: 0.12, turn: 0.1, fill: 0.62, seed: 2),
        scene("Dunkel, gedreht", table: dark, tiltX: -0.3, tiltY: 0.25, turn: -0.2, fill: 0.7, seed: 3),
        scene("Heller Tisch", table: light, tiltX: 0.2, tiltY: -0.1, turn: 0.06, fill: 0.8, grainy: 0.02, seed: 4),
        scene("Hell ohne Schatten", table: light, tiltX: 0.1, tiltY: 0.1, turn: -0.05, fill: 0.8, shadow: false, grainy: 0.02, seed: 5),
        scene("Finger am Rand", table: wood, tiltX: 0.2, tiltY: 0.1, turn: 0.05, fill: 0.8, finger: true, seed: 6),
        scene("Zweites Blatt darunter", table: wood, tiltX: 0.1, tiltY: 0.05, turn: 0.03, fill: 0.75, under: true, seed: 7),
        scene("Kopfüber", table: wood, tiltX: 0.15, tiltY: 0.1, turn: .pi + 0.05, fill: 0.8, seed: 8),
        scene("Quer", table: dark, size: CGSize(width: 1920, height: 1440), tiltX: 0.1, tiltY: 0.1, turn: .pi / 2 + 0.05, fill: 0.95, seed: 9),
        scene("Schiefer Druck", table: wood, tiltX: 0.1, tiltY: 0, turn: 0, fill: 0.8, printSkew: 1.5, seed: 10),
        scene("Handschrift kopfüber", table: wood, tiltX: 0.1, tiltY: 0.05, turn: .pi, fill: 0.85, handwritten: true, seed: 11),
        scene("4K hochkant", table: dark, size: CGSize(width: 3840, height: 2160), tiltX: 0.08, tiltY: 0.04, turn: 0.02, fill: 0.88, seed: 22),
        scene("4K quer", table: wood, size: CGSize(width: 3840, height: 2160), tiltX: 0.08, tiltY: 0.04, turn: .pi / 2 + 0.02, fill: 1.25, seed: 20),
    ]
    var pages: [Page] = [], failures: [String] = []
    print("Szene                    Ecken alt   neu    Wörter  dpi  Sicherheit  ms")
    let lock = NSLock()
    var ordered = [Page?](repeating: nil, count: scenes.count)
    DispatchQueue.concurrentPerform(iterations: scenes.count) { index in
        let scene = scenes[index]
        let request = VNDetectDocumentSegmentationRequest()
        try? VNImageRequestHandler(ciImage: scene.photo).perform([request])
        let before = request.results?.first.map {
            cornerError(Quad(corners: [$0.topLeft, $0.topRight, $0.bottomRight, $0.bottomLeft]).scaled(scene.photo.extent.width, scene.photo.extent.height), scene)
        } ?? .nan
        do {
            let start = Date()
            let (quad, certain) = try locateSheet(scene.photo)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            let page = try makePage(scene.photo, quad, certain: certain)
            let error = cornerError(quad, scene), words = similarity(page.lines.map(\.text).joined(separator: " "))
            lock.lock(); defer { lock.unlock() }
            ordered[index] = page
            print(scene.name.padding(toLength: 24, withPad: " ", startingAt: 0),
                  String(format: "%6.2f%% %6.2f%%  %5.0f%%  %4d     %.2f    %d", before, error, words * 100, page.dpi, page.confidence, ms), certain ? "" : "unsicher")
            // Zwei gleiche Blätter ohne Kontrast dazwischen sind nicht trennbar, dort zählt nur der Text.
            if error > (certain ? 0.2 : 2), scene.name != "Zweites Blatt darunter" { failures.append("\(scene.name): Ecken") }
            if certain == (scene.name == "Hell ohne Schatten") { failures.append("\(scene.name): Sicherheit falsch eingeschätzt") }
            // Schreibschrift: es zählt, dass die Seite richtig herum steht, also die erste Zeile oben ist.
            let top = page.lines.max { $0.box.maxY < $1.box.maxY }
            if (top?.box.midY ?? 0) < 0.7 { failures.append("\(scene.name): Drehung") }
            if words < (scene.name == "Handschrift kopfüber" ? 0.3 : 0.85) { failures.append("\(scene.name): Text") }
            if !page.ocria { failures.append("\(scene.name): OCRia lief nicht") }
            if !page.isA4 { failures.append("\(scene.name): nicht A4") }
        } catch { lock.lock(); defer { lock.unlock() }; print(scene.name, error.localizedDescription); failures.append("\(scene.name): \(error.localizedDescription)") }
    }
    let wide = CGSize(width: 3840, height: 2160)
    if !Quad(corners: [.init(x: 0, y: 9), .init(x: 6, y: 9), .init(x: 6, y: 0), .init(x: 0, y: 0)]).liesAcross(wide)
        || Quad(corners: [.init(x: 0, y: 6), .init(x: 9, y: 6), .init(x: 9, y: 0), .init(x: 0, y: 0)]).liesAcross(wide) { failures.append("Lage-Hinweis") }
    pages = ordered.compactMap { $0 }
    let cut = scene("Angeschnitten", table: wood, tiltX: 0.45, tiltY: 0.12, turn: 0.1, fill: 0.9, seed: 2)
    if (try? locateSheet(cut.photo)) != nil { failures.append("Angeschnittenes Blatt nicht abgelehnt") }
    let empty = CIImage(color: CIColor(red: 0.45, green: 0.32, blue: 0.2)).cropped(to: CGRect(x: 0, y: 0, width: 1328, height: 1760))
    let whole = try makePage(cut.photo, nil, certain: false)
    if !whole.whole || whole.warning == nil || similarity(whole.lines.map(\.text).joined(separator: " ")) < 0.5 { failures.append("Ganzes Foto ohne Blatterkennung") }
    pages.append(whole)
    if (try? locateSheet(empty)) != nil { failures.append("Leerer Tisch als Blatt erkannt") }

    let data = try makePDF(pages), pdf = PDFDocument(data: data)!
    if pdf.pageCount != pages.count || !(pdf.page(at: 0)?.string ?? "").contains("Aktenzeichen: 12 O 345/26") { failures.append("PDF-Text") }
    if data.range(of: Data("GTS_PDFA1".utf8)) == nil { failures.append("PDF/A-Kennung fehlt") }
    if let output {
        try data.write(to: URL(fileURLWithPath: output))
        for (i, s) in scenes.enumerated() {
            try NSBitmapImageRep(cgImage: render(s.photo)).representation(using: .jpeg, properties: [:])!.write(to: URL(fileURLWithPath: output + ".\(i).jpg"))
        }
        // Ecken mit Ursprung oben links, damit die Windows-Version dieselben Fotos prüfen kann
        try scenes.map { s in s.name + ";" + s.truth.corners.map { "\($0.x);\(s.photo.extent.height - $0.y)" }.joined(separator: ";") }
            .joined(separator: "\n").write(toFile: output + ".truth.txt", atomically: true, encoding: .utf8)
    }
    print(failures.isEmpty ? "Selbsttest OK" : "FEHLER:\n" + failures.joined(separator: "\n"))
    exit(failures.isEmpty ? 0 : 1)
}

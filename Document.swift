import AppKit
import CoreImage.CIFilterBuiltins
import PDFKit
import Vision

struct ScanError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

let ciContext = CIContext()
let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func + (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x + b.x, y: a.y + b.y) }
func - (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x - b.x, y: a.y - b.y) }
func * (a: CGPoint, s: CGFloat) -> CGPoint { CGPoint(x: a.x * s, y: a.y * s) }
func cross(_ a: CGPoint, _ b: CGPoint) -> CGFloat { a.x * b.y - a.y * b.x }

/// Ecken im Uhrzeigersinn: oben links, oben rechts, unten rechts, unten links. Ursprung unten links.
struct Quad: Equatable {
    var corners: [CGPoint]

    var area: CGFloat { abs((0..<4).reduce(0) { $0 + cross(corners[$1], corners[($1 + 1) % 4]) }) / 2 }
    var isConvex: Bool {
        (0..<4).allSatisfy { cross(corners[($0 + 1) % 4] - corners[$0], corners[($0 + 2) % 4] - corners[($0 + 1) % 4]) < 0 }
    }
    /// Hochkant im Querbild oder umgekehrt: so gehen bis zu 30 % der Auflösung verloren.
    func liesAcross(_ frame: CGSize) -> Bool {
        let width = hypot(corners[1].x - corners[0].x, corners[1].y - corners[0].y)
        let height = hypot(corners[2].x - corners[1].x, corners[2].y - corners[1].y)
        return (width > height) != (frame.width > frame.height)
    }
    func scaled(_ x: CGFloat, _ y: CGFloat) -> Quad { Quad(corners: corners.map { CGPoint(x: $0.x * x, y: $0.y * y) }) }
    func maxDistance(to other: Quad) -> CGFloat {
        zip(corners, other.corners).map { hypot($0.x - $1.x, $0.y - $1.y) }.max()!
    }
}

// MARK: - Blatt finden

/// Verkleinerte RGB-Kopie für schnellen Pixelzugriff.
struct Bitmap {
    let width: Int, height: Int
    private var bytes: [UInt8]

    init(_ image: CIImage, maxSide: CGFloat) {
        let scale = min(1, maxSide / max(image.extent.width, image.extent.height))
        let small = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale)))
        width = Int(small.extent.width)
        height = Int(small.extent.height)
        bytes = [UInt8](repeating: 0, count: width * height * 4)
        ciContext.render(small, toBitmap: &bytes, rowBytes: width * 4,
                         bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBA8, colorSpace: sRGB)
    }

    subscript(p: CGPoint) -> SIMD3<Float>? {
        let x = Int(p.x), y = height - 1 - Int(p.y)
        guard p.x >= 0, p.y >= 0, x < width, y >= 0 else { return nil }
        let i = (y * width + x) * 4
        return SIMD3(Float(bytes[i]), Float(bytes[i + 1]), Float(bytes[i + 2]))
    }
}

/// Grobe Lage laut Vision, in Anteilen des Bildes. Bei 16:9 verschätzt es sich je nach Ansicht, daher drei:
/// ganzes Bild, um 90° gedreht und mittleres Quadrat.
private func roughSheets(_ image: CIImage) throws -> [(quad: Quad, confidence: Float)] {
    let e = image.extent, side = min(e.width, e.height)
    let square = CGRect(x: e.midX - side / 2, y: e.midY - side / 2, width: side, height: side)
    let views: [(CIImage, (CGPoint) -> CGPoint)] = [
        (image, { $0 }),
        (image.oriented(.right), { CGPoint(x: 1 - $0.y, y: $0.x) }),
        (image.cropped(to: square), { CGPoint(x: (square.minX - e.minX + $0.x * side) / e.width, y: (square.minY - e.minY + $0.y * side) / e.height) }),
    ]
    return try views.compactMap { view, back in
        let request = VNDetectDocumentSegmentationRequest()
        try VNImageRequestHandler(ciImage: view).perform([request])
        guard let f = request.results?.first, f.confidence > 0.5 else { return nil }
        let ring = [f.topLeft, f.topRight, f.bottomRight, f.bottomLeft].map(back)
        let first = ring.indices.min { ring[$0].x - ring[$0].y < ring[$1].x - ring[$1].y }! // oben links
        return (Quad(corners: (0..<4).map { ring[(first + $0) % 4] }), f.confidence)
    }
}

/// Vision liefert die grobe Lage, danach wird jede Blattkante im Bild gesucht und als Gerade angepasst.
/// Ergebnis in Pixeln des Bildes (Ursprung 0,0). certain = false: Kanten heben sich kaum vom Tisch ab.
func locateSheet(_ image: CIImage) throws -> (quad: Quad, certain: Bool) {
    let bitmap = Bitmap(image, maxSide: 1600)
    let w = CGFloat(bitmap.width), h = CGFloat(bitmap.height)
    var best: (quad: Quad, sides: Int, score: CGFloat)?
    var fallback: Quad?
    for (view, confidence) in try roughSheets(image) {
        let rough = view.scaled(w, h)
        guard rough.isConvex, rough.area > 0.06 * w * h else { continue }
        let first = refine(rough, in: bitmap, reach: 0.028 * max(w, h))
        let fine = refine(first.quad, in: bitmap, reach: 0.008 * max(w, h))
        if fine.sides >= 3, fine.quad.isConvex {
            // Belegte Kanten zählen am meisten, bei gleich guten gewinnt das größere Viereck.
            let score = fine.score * fine.score * (fine.quad.area / (w * h)).squareRoot()
            if best == nil || (fine.sides, score) > (best!.sides, best!.score) { best = (fine.quad, fine.sides, score) }
        }
        // Zu wenig Kontrast: nicht an Zufallskanten anpassen, sondern Vision glauben, wenn es A4-förmig ist.
        let aspect = trueAspect(rough, imageSize: CGSize(width: w, height: h))
        if confidence > 0.9, a4Range.contains(max(aspect, 1 / aspect)), fallback == nil { fallback = rough }
    }
    guard let quad = best?.quad ?? fallback else { throw ScanError("Kein Blatt erkannt") }
    // Abgeschnitten, wenn eine Ecke außerhalb liegt oder eine ganze Seite am Bildrand klebt.
    let margin = 0.01 * max(w, h)
    let distances: [(CGPoint) -> CGFloat] = [{ $0.x }, { $0.y }, { w - $0.x }, { h - $0.y }]
    guard distances.allSatisfy({ d in quad.corners.allSatisfy { d($0) > -margin / 2 } && quad.corners.filter { d($0) < margin }.count < 2 })
    else { throw ScanError("Blatt ragt aus dem Bild") }
    return (quad.scaled(image.extent.width / w, image.extent.height / h), best?.sides == 4)
}

/// Sucht quer zu jeder Seite nach Helligkeits- und Farbkanten und legt per RANSAC eine Gerade hindurch.
/// Liefert auch, wie viele der vier Seiten im Bild wirklich belegt sind.
func refine(_ quad: Quad, in bitmap: Bitmap, reach: CGFloat) -> (quad: Quad, sides: Int, score: CGFloat) {
    var random = SeededGenerator(state: 7)
    let samples = 64, range = Int(reach.rounded())
    var lines: [(CGPoint, CGPoint)] = []
    var supported = 0
    var total: CGFloat = 0

    for side in 0..<4 {
        let a = quad.corners[side], b = quad.corners[(side + 1) % 4]
        let length = hypot(b.x - a.x, b.y - a.y)
        let along = (b - a) * (1 / length)
        let outward = CGPoint(x: -along.y, y: along.x) // Uhrzeigersinn: links der Laufrichtung ist außen
        var peaks: [[(offset: CGFloat, strength: CGFloat)]] = []

        for s in 0..<samples {
            let base = a + (b - a) * (0.04 + 0.92 * CGFloat(s) / CGFloat(samples - 1))
            let profile: [SIMD3<Float>?] = (-range - 3...range + 3).map { d in
                var sum = SIMD3<Float>()
                for t in [-7, -5, -3, -1, 1, 3, 5, 7] as [CGFloat] {
                    guard let c = bitmap[base + outward * CGFloat(d) + along * t] else { return nil }
                    sum += c
                }
                return sum / 8
            }
            var edge = [CGFloat](repeating: 0, count: 2 * range + 1)
            for i in edge.indices {
                guard let i1 = profile[i], let i2 = profile[i + 1], let i3 = profile[i + 2],
                      let o1 = profile[i + 4], let o2 = profile[i + 5], let o3 = profile[i + 6] else { continue }
                let step = (i1 + i2 + i3 - o1 - o2 - o3) / 3
                let strength = CGFloat(abs(step.x) + abs(step.y) + abs(step.z))
                edge[i] = step.sum() > 0 ? strength : 0.6 * strength // Papier ist meist heller als der Tisch
            }
            var found: [(offset: CGFloat, strength: CGFloat)] = []
            for i in 1..<edge.count - 1 where edge[i] > 6 && edge[i] >= edge[i - 1] && edge[i] > edge[i + 1] {
                // Parabel durch drei Punkte: Kante genauer als ein Pixel
                let bend = edge[i - 1] - 2 * edge[i] + edge[i + 1]
                let shift = bend == 0 ? 0 : 0.5 * (edge[i - 1] - edge[i + 1]) / bend
                found.append((CGFloat(i - range) + shift, edge[i]))
            }
            peaks.append(Array(found.sorted { $0.strength > $1.strength }.prefix(5)))
        }

        func inliers(_ start: CGFloat, _ slope: CGFloat, _ tolerance: CGFloat) -> [(x: CGFloat, offset: CGFloat, strength: CGFloat)] {
            peaks.enumerated().compactMap { s, list in
                let x = CGFloat(s) / CGFloat(samples - 1), expected = start + slope * x
                return list.filter { abs($0.offset - expected) < tolerance }.max { $0.strength < $1.strength }
                    .map { (x, $0.offset, $0.strength) }
            }
        }
        var best: (score: CGFloat, start: CGFloat, slope: CGFloat) = (0, 0, 0)
        let usable = peaks.indices.filter { !peaks[$0].isEmpty }
        if usable.count > samples / 4 {
            for _ in 0..<500 {
                let i = usable.randomElement(using: &random)!, j = usable.randomElement(using: &random)!
                guard abs(i - j) > samples / 5 else { continue }
                let p = peaks[i].randomElement(using: &random)!, q = peaks[j].randomElement(using: &random)!
                let slope = (q.offset - p.offset) / CGFloat(j - i) * CGFloat(samples - 1)
                let start = p.offset - slope * CGFloat(i) / CGFloat(samples - 1)
                guard abs(start) < reach, abs(start + slope) < reach else { continue }
                let hits = inliers(start, slope, 2)
                let score = hits.reduce(0) { $0 + 0.5 + min($1.strength, 90) / 90 } * (1 - 0.3 * abs(start + slope / 2) / reach)
                if score > best.score { best = (score, start, slope) }
            }
        }
        total += best.score / CGFloat(samples)
        var (start, slope) = (best.start, best.slope)
        let hits = inliers(start, slope, 2)
        if hits.count >= samples * 2 / 5 {
            supported += 1
            // Ausgleichsgerade über alle Treffer
            let n = CGFloat(hits.count), mx = hits.reduce(0) { $0 + $1.x } / n, mo = hits.reduce(0) { $0 + $1.offset } / n
            let xx = hits.reduce(0) { $0 + ($1.x - mx) * ($1.x - mx) }
            if xx > 0 { slope = hits.reduce(0) { $0 + ($1.x - mx) * ($1.offset - mo) } / xx; start = mo - slope * mx }
        } else {
            (start, slope) = (0, 0)
        }
        lines.append((a + (b - a) * 0.04 + outward * start, a + (b - a) * 0.96 + outward * (start + slope)))
    }

    var corners: [CGPoint] = []
    for i in 0..<4 {
        let (p, p2) = lines[(i + 3) % 4], (q, q2) = lines[i]
        let u = p2 - p, v = q2 - q, denominator = cross(u, v)
        let corner = abs(denominator) < 1e-6 ? quad.corners[i] : p + u * (cross(q - p, v) / denominator)
        corners.append(hypot(corner.x - quad.corners[i].x, corner.y - quad.corners[i].y) < 3 * reach ? corner : quad.corners[i])
    }
    return (Quad(corners: corners), supported, total)
}

/// Fester Startwert: gleiches Bild ergibt immer das gleiche Ergebnis.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

// MARK: - Ausrichten

/// Wahres Seitenverhältnis (Breite/Höhe) des Blatts trotz Perspektive, nach Zhang & He „Whiteboard scanning“.
func trueAspect(_ quad: Quad, imageSize: CGSize) -> CGFloat {
    typealias V = SIMD3<Double>
    func v(_ p: CGPoint) -> V { V(p.x - imageSize.width / 2, p.y - imageSize.height / 2, 1) }
    func cross3(_ a: V, _ b: V) -> V { V(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x) }
    func dot(_ a: V, _ b: V) -> Double { (a * b).sum() }
    let m1 = v(quad.corners[0]), m2 = v(quad.corners[1]), m4 = v(quad.corners[2]), m3 = v(quad.corners[3])
    let n2 = m2 * (dot(cross3(m1, m4), m3) / dot(cross3(m2, m4), m3)) - m1
    let n3 = m3 * (dot(cross3(m1, m4), m2) / dot(cross3(m3, m4), m2)) - m1
    let side = Double(max(imageSize.width, imageSize.height))
    var f2 = -(n2.x * n3.x + n2.y * n3.y) / (n2.z * n3.z)
    // Fast frontal ist die Brennweite nicht bestimmbar, dann gilt ein üblicher Webcam-Wert.
    if !f2.isFinite || f2 < 0.36 * side * side || f2 > 4 * side * side { f2 = 0.81 * side * side }
    return CGFloat((((n2.x * n2.x + n2.y * n2.y) / f2 + n2.z * n2.z) / ((n3.x * n3.x + n3.y * n3.y) / f2 + n3.z * n3.z)).squareRoot())
}

let a4Range: ClosedRange<CGFloat> = 1.30...1.54

/// Entzerrt das Blatt. Was nahe an A4 liegt, wird genau A4.
func flatten(_ photo: CIImage, _ quad: Quad) -> CIImage {
    let c = quad.corners
    func side(_ i: Int, _ j: Int) -> CGFloat { hypot(c[i].x - c[j].x, c[i].y - c[j].y) }
    var aspect = trueAspect(quad, imageSize: photo.extent.size)
    let a4: CGFloat = 297 / 210
    if a4Range.contains(max(aspect, 1 / aspect)) { aspect = aspect > 1 ? a4 : 1 / a4 }
    // Mindestens 200 dpi (A4), damit kleine Schrift für die Texterkennung groß genug ist.
    let long = min(max(side(0, 1), side(2, 3), side(1, 2), side(3, 0), 2339), 4677)
    let size = aspect > 1 ? CGSize(width: long, height: long / aspect) : CGSize(width: long * aspect, height: long)

    let center = (c[0] + c[1] + c[2] + c[3]) * 0.25
    let p = c.map { center + ($0 - center) * 0.996 + photo.extent.origin } // hauchdünn nach innen, sonst bleibt ein Tischrand
    let warp = CIFilter.perspectiveCorrection()
    warp.inputImage = photo
    (warp.topLeft, warp.topRight, warp.bottomRight, warp.bottomLeft) = (p[0], p[1], p[2], p[3])
    let flat = warp.outputImage!
    let frame = CGRect(x: 0, y: 0, width: size.width.rounded(), height: size.height.rounded())
    return flat.transformed(by: CGAffineTransform(translationX: -flat.extent.minX, y: -flat.extent.minY)
        .concatenating(CGAffineTransform(scaleX: frame.width / flat.extent.width, y: frame.height / flat.extent.height)))
        .clampedToExtent().cropped(to: frame)
}

/// Restschräge des Drucks in Grad: der Winkel, bei dem die Textzeilen am klarsten getrennt sind.
func skew(_ page: CIImage) -> CGFloat {
    let bitmap = Bitmap(page, maxSide: 900)
    let w = bitmap.width, h = bitmap.height
    var ink: [(x: Float, y: Float, weight: Float)] = []
    for y in h / 20..<h * 19 / 20 {
        for x in w / 20..<w * 19 / 20 {
            guard let c = bitmap[CGPoint(x: x, y: y)] else { continue }
            let dark = 200 - c.sum() / 3
            if dark > 0 { ink.append((Float(x - w / 2), Float(y), dark)) }
        }
    }
    guard ink.count > 300 else { return 0 }
    func sharpness(_ degrees: Double) -> Float {
        let slope = Float(tan(degrees * .pi / 180))
        var rows = [Float](repeating: 0, count: h + 200)
        for p in ink {
            let y = p.y - p.x * slope + 100
            let i = Int(y), part = y - Float(i)
            guard i >= 0, i + 1 < rows.count else { continue }
            rows[i] += p.weight * (1 - part)
            rows[i + 1] += p.weight * part
        }
        return zip(rows, rows.dropFirst()).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }
    }
    let coarse = stride(from: -4.0, through: 4, by: 0.25).map { ($0, sharpness($0)) }
    let top = coarse.max { $0.1 < $1.1 }!
    let fine = stride(from: top.0 - 0.25, through: top.0 + 0.25, by: 0.05).map { ($0, sharpness($0)) }.max { $0.1 < $1.1 }!
    // Nur drehen, wenn klar besser als gerade; sonst (Foto, Skizze) nichts verändern.
    return abs(fine.0) < 4 && fine.1 > 1.05 * sharpness(0) ? CGFloat(fine.0) : 0
}

/// Nur zum Messen, gespeichert wird das unbearbeitete Bild. Schatten und Gelbstich entfernen: jeder Bereich wird durch seine Papierhelligkeit geteilt, Farben bleiben.
func cleaned(_ page: CIImage) -> CIImage {
    let k = 0.125
    let small = page.transformed(by: CGAffineTransform(scaleX: k, y: k))
    let paper = small.clampedToExtent()
        .applyingFilter("CIMorphologyMaximum", parameters: ["inputRadius": 10])
        .applyingGaussianBlur(sigma: 12)
        .transformed(by: CGAffineTransform(scaleX: 1 / k, y: 1 / k))
        .cropped(to: page.extent)
        // Untergrenze: große dunkle Flächen (Fotos, Balken) sollen dunkel bleiben
        .applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0.3, y: 0.3, z: 0.3, w: 1)])
    let divide = CIFilter.divideBlendMode()
    divide.inputImage = paper
    divide.backgroundImage = page
    return divide.outputImage!.cropped(to: page.extent)
        // Papier ganz weiß, blasse Tinte kräftiger
        .applyingFilter("CIColorMatrix", parameters: ["inputRVector": CIVector(x: 1.12, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 1.12, z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: 1.12, w: 0)])
        .applyingFilter("CIColorClamp")
        .applyingFilter("CIGammaAdjust", parameters: ["inputPower": 1.7])
        .applyingFilter("CIUnsharpMask", parameters: ["inputRadius": 2.0, "inputIntensity": 0.4]).cropped(to: page.extent)
}

// MARK: - Text und PDF

struct Page: Identifiable {
    let id = UUID()
    let jpeg: Data
    let isA4: Bool
    let dpi: Int // echte Auflösung des Fotos, nicht die des vergrößerten Bildes
    let confidence: Float // 0...1, nach Textlänge gewichtet
    let certain: Bool // Blattkanten sicher gefunden
    let whole: Bool // kein Blatt gefunden, Seite ist das ganze Foto
    let ocria: Bool // false: OCRia lief nicht, Text stammt von der Apple-Erkennung
    let lines: [(text: String, box: CGRect)] // Box normiert, Ursprung unten links
}

struct Line {
    let text: String
    let box: CGRect
    let confidence: Float
    let quarterTurns: Int // Leserichtung: 0 nach rechts, 1 nach oben, 2 nach links (kopfüber), 3 nach unten
}

func recognize(_ image: CGImage) throws -> [Line] {
    let request = VNRecognizeTextRequest()
    request.recognitionLanguages = ["de-DE", "en-US"]
    try VNImageRequestHandler(cgImage: image).perform([request])
    return (request.results ?? []).compactMap { line in
        guard let text = line.topCandidates(1).first else { return nil }
        let angle = atan2((line.topRight.y - line.topLeft.y) * CGFloat(image.height), (line.topRight.x - line.topLeft.x) * CGFloat(image.width))
        return Line(text: text.string, box: line.boundingBox, confidence: text.confidence,
                    quarterTurns: (Int((angle / (.pi / 2)).rounded()) + 4) % 4)
    }
}

func render(_ image: CIImage) throws -> CGImage {
    guard let result = ciContext.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: sRGB)
    else { throw ScanError("Bild konnte nicht verarbeitet werden") }
    return result
}

/// Von build.sh eingerichtet. Eigener Modellordner, weil andere Projekte im gemeinsamen Cache noch OCRia-nano-1.0 brauchen.
private let ocriaFolder = URL.applicationSupportDirectory.appending(path: "Webcam-Scanner/ocria")

/// Liest die fertige Seite mit OCRia-nano-1.5 (LiteParse), lokal und mit gesperrtem Netzwerk.
func recognizeOCRia(_ jpeg: Data) throws -> [Line] {
    struct Output: Decodable {
        struct Item: Decodable { let text: String; let x, y, width, height: CGFloat; let confidence: Float? }
        struct Sheet: Decodable { let width, height: CGFloat; let text_items: [Item] }
        let pages: [Sheet]
    }
    // Eingabe als Datei statt Pipe: kein Verklemmen. Sofort nach dem Öffnen gelöscht, es bleibt kein Dokument liegen.
    let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try jpeg.write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let input = try FileHandle(forReadingFrom: file), output = Pipe(), process = Process()
    try FileManager.default.removeItem(at: file)
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
    process.arguments = ["-p", "(version 1)(allow default)(deny network*)", ocriaFolder.appending(path: "venv/bin/python").path, "-I",
                         ocriaFolder.appending(path: "venv/bin/lit").path, "parse", "-", "--format", "json", "--ocr-backend", "ocria-nano", "-q"]
    process.environment = ProcessInfo.processInfo.environment.merging(["LITEPARSE_MODEL_DIR": ocriaFolder.appending(path: "models").path]) { $1 }
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let timeout = DispatchWorkItem { process.terminate() } // hängt es, soll die Seite trotzdem gespeichert werden
    DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: timeout)
    let json = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    timeout.cancel()
    guard process.terminationStatus == 0, let sheet = try JSONDecoder().decode(Output.self, from: json).pages.first
    else { throw ScanError("OCRia-Fehler \(process.terminationStatus)") }
    return sheet.text_items.map {
        Line(text: $0.text, box: CGRect(x: $0.x / sheet.width, y: 1 - ($0.y + $0.height) / sheet.height, width: $0.width / sheet.width, height: $0.height / sheet.height),
             confidence: $0.confidence ?? 1, quarterTurns: 0)
    }
}

/// quad = nil: kein Blatt gefunden, dann wird das ganze Foto unverändert zur Seite. Eine Aufnahme geht nie verloren.
func makePage(_ photo: CIImage, _ quad: Quad?, certain: Bool) throws -> Page {
    let flat = quad.map { flatten(photo, $0) } ?? photo

    // Quer oder kopfüber liegende Blätter: Vision liest jede Lage und meldet die Leserichtung, die Mehrheit entscheidet.
    var votes = [Float](repeating: 0, count: 4)
    for line in try recognize(render(flat)) { votes[line.quarterTurns] += line.confidence * Float(line.text.count) }
    let turns = votes.indices.max { votes[$0] < votes[$1] }!
    var page = votes[turns] > 0 ? flat.oriented([.up, .right, .down, .left][turns]) : flat
    page = page.transformed(by: CGAffineTransform(translationX: -page.extent.minX, y: -page.extent.minY))

    let angle = quad == nil ? 0 : skew(cleaned(page))
    if angle != 0 {
        let frame = page.extent
        page = page.clampedToExtent().transformed(by: CGAffineTransform(translationX: frame.midX, y: frame.midY)
            .rotated(by: -angle * .pi / 180).translatedBy(x: -frame.midX, y: -frame.midY)).cropped(to: frame)
    }

    let image = try render(page)
    guard let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.9])
    else { throw ScanError("Bild konnte nicht gespeichert werden") }
    var ocria = true
    let lines: [Line]
    do { lines = try recognizeOCRia(jpeg) } catch {
        logger.error("OCRia: \(error.localizedDescription, privacy: .public)")
        ocria = false
        lines = try recognize(image)
    }
    let characters = lines.reduce(0) { $0 + $1.text.count }
    let long = max(page.extent.width, page.extent.height), short = min(page.extent.width, page.extent.height)
    return Page(jpeg: jpeg, isA4: abs(long / short - 297.0 / 210) < 0.01,
                dpi: quad.map { Int(($0.area / (long * short)).squareRoot() * long / 11.69) } ?? 0,
                confidence: characters == 0 ? 0 : lines.reduce(0) { $0 + $1.confidence * Float($1.text.count) } / Float(characters),
                certain: certain, whole: quad == nil, ocria: ocria, lines: lines.map { ($0.text, $0.box) })
}

/// Gemessen: darunter wird 8-Punkt-Schrift lückenhaft gelesen, darüber vollständig.
let minimumDPI = 120

extension Page {
    /// Was der Nutzer prüfen sollte, bevor das Papier weggelegt wird.
    var warning: String? {
        if whole { return "Blatt nicht erkannt, ganzes Foto gespeichert" }
        if !certain { return "Blattkante unsicher, dunklere Unterlage verwenden" }
        if !ocria { return "OCRia lief nicht, Text von der Apple-Erkennung" }
        if lines.isEmpty { return "kein Text erkannt" }
        if confidence < 0.9 { return "Text schlecht lesbar, bitte prüfen" }  // gemessen: darunter sind über 10 % der Zeichen falsch
        if dpi < minimumDPI { return "nur \(dpi) dpi, kleine Schrift evtl. unlesbar" }
        return nil
    }
}

func makePDF(_ pages: [Page]) throws -> Data {
    let data = NSMutableData()
    guard let consumer = CGDataConsumer(data: data),
          let pdf = CGContext(consumer: consumer, mediaBox: nil, [kCGPDFContextCreatePDFA: true] as CFDictionary)
    else { throw ScanError("PDF konnte nicht erstellt werden") }
    for page in pages {
        guard let source = CGDataProvider(data: page.jpeg as CFData),
              let image = CGImage(jpegDataProviderSource: source, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw ScanError("Seite konnte nicht gelesen werden") }
        let scale = 841.89 / CGFloat(max(image.width, image.height)) // lange Seite = A4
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

// uishot: the checks of the pictures that `agent-sign-desk shots` and the iPhone gallery write.
// Build it with: swiftc -O main.swift -o uishot
// uishot check <dir>                         reads each <name>.json and its picture. Exit 1: a problem
// uishot winid <pid>                         windows of one process: id layer width height title
// uishot diff <old.png> <new.png> <out.png> [tolerance 0-255, default 8]   exit 0 same, 1 changed, 2 other size
// uishot sheet <out.png> <columns> <cell width> <png>...   one labelled overview picture
// uishot ocr <png>                           the text that can be read in the picture
// uishot frames <movie> <out dir> <step ms>  pictures from a recording
// uishot strip <dir> <out dir> <step ms> <cell width> [columns]   one strip for each recorded change (`agent-sign-desk
//                                            motion`, the iPhone gallery), and a line that says when the pixels changed
import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import Vision

func die(_ s: String) -> Never { FileHandle.standardError.write(Data((s + "\n").utf8)); exit(3) }

func load(_ path: String) -> CGImage {
    guard let s = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let i = CGImageSourceCreateImageAtIndex(s, 0, nil) else { die("cannot read \(path)") }
    return i
}

func save(_ image: CGImage, _ path: String) {
    guard let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { die("cannot write \(path)") }
    CGImageDestinationAddImage(d, image, nil)
    if !CGImageDestinationFinalize(d) { die("cannot write \(path)") }
}

/// sRGB, 8 bits, 4 bytes a pixel. Both pictures go through the same conversion.
func bitmap(_ w: Int, _ h: Int) -> CGContext {
    guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { die("no bitmap") }
    return c
}

func draw(_ i: CGImage) -> CGContext {
    let c = bitmap(i.width, i.height)
    c.draw(i, in: CGRect(x: 0, y: 0, width: i.width, height: i.height))
    return c
}

func diff(_ oldPath: String, _ newPath: String, _ out: String, _ tolerance: Int) {
    let old = load(oldPath), new = load(newPath)
    guard old.width == new.width, old.height == new.height else {
        print("size changed: \(old.width)x\(old.height) to \(new.width)x\(new.height)")
        exit(2)
    }
    let a = draw(old), b = draw(new)
    let n = old.width * old.height
    let p = a.data!.bindMemory(to: UInt8.self, capacity: n * 4), q = b.data!.bindMemory(to: UInt8.self, capacity: n * 4)
    var changed = 0, minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
    for i in 0..<n {
        let k = i * 4
        var d = 0
        for c in 0..<4 { d = max(d, abs(Int(p[k + c]) - Int(q[k + c]))) }
        if d > tolerance {
            changed += 1
            let x = i % old.width, y = i / old.width
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            q[k] = 255; q[k + 1] = 0; q[k + 2] = 80; q[k + 3] = 255
        } else {
            for c in 0..<3 { q[k + c] = UInt8(170 + Int(q[k + c]) / 3) }
            q[k + 3] = 255
        }
    }
    if changed == 0 { print("same"); exit(0) }
    save(b.makeImage()!, out)
    let percent = String(format: "%.3f", 100 * Double(changed) / Double(n))
    print("changed \(changed) px (\(percent)%), box \(minX),\(minY) \(maxX - minX + 1)x\(maxY - minY + 1), see \(out)")
    exit(1)
}

func sheet(_ out: String, _ columns: Int, _ cell: Int, _ paths: [String]) {
    let gap = 24, label = 36
    let images = paths.map { ($0, load($0)) }
    let heights = images.map { cell * $0.1.height / max($0.1.width, 1) }
    var rows: [Int] = []
    for s in stride(from: 0, to: images.count, by: columns) { rows.append(heights[s..<min(s + columns, images.count)].max()!) }
    let w = gap + columns * (cell + gap), h = gap + rows.reduce(0) { $0 + $1 + label + gap }
    let c = bitmap(w, h)
    c.setFillColor(CGColor(gray: 0.5, alpha: 1))
    c.fill(CGRect(x: 0, y: 0, width: w, height: h))
    c.interpolationQuality = .high
    NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
    var top = h - gap
    for (r, rowHeight) in rows.enumerated() {
        for k in 0..<columns where r * columns + k < images.count {
            let i = r * columns + k, x = gap + k * (cell + gap)
            let name = ((images[i].0 as NSString).lastPathComponent as NSString).deletingPathExtension
            (name as NSString).draw(at: NSPoint(x: x, y: top - label + 10),
                                    withAttributes: [.font: NSFont.systemFont(ofSize: 18), .foregroundColor: NSColor.white])
            c.draw(images[i].1, in: CGRect(x: x, y: top - label - heights[i], width: cell, height: heights[i]))
        }
        top -= rowHeight + label + gap
    }
    save(c.makeImage()!, out)
    print("wrote \(out), \(w)x\(h)")
}

func lines(_ path: String) -> [String] {
    let r = VNRecognizeTextRequest()
    r.recognitionLevel = .accurate
    r.usesLanguageCorrection = false
    do { try VNImageRequestHandler(cgImage: load(path)).perform([r]) } catch { die("\(error)") }
    return (r.results ?? []).compactMap { $0.topCandidates(1).first?.string }
}

/// The part of the picture that has its most common color.
func oneColor(_ image: CGImage) -> Double {
    let c = draw(image), n = image.width * image.height
    let p = c.data!.bindMemory(to: UInt32.self, capacity: n)
    var counts: [UInt32: Int] = [:]
    for i in 0..<n { counts[p[i], default: 0] += 1 }
    return Double(counts.values.max() ?? n) / Double(max(n, 1))
}

/// Without the marks and the differences that the tool often reads wrong: "I" and "l", "O" and "0", "…".
func alike(_ s: String) -> String {
    let letters = bare(s).map { "il1".contains($0) ? "l" : $0 == "0" ? "o" : $0 }
    // A text with signs only stays as it is.
    return letters.isEmpty ? s.filter { !$0.isWhitespace } : String(letters)
}

/// Only the letters and digits, to compare a text with what the tool read.
func bare(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }

/// What the app reported about each picture, and what only the picture shows: that it is not empty, that
/// the end of each long text is on it, and which lines end with an ellipsis.
func check(_ dir: String) {
    struct Report: Decodable { var name: String, problems: [String], notes: [String], ends: [String], ellipses: [String] }
    let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".json") }.sorted()
    if files.isEmpty { die("no reports in \(dir)") }
    var bad = 0
    for f in files {
        guard let d = FileManager.default.contents(atPath: "\(dir)/\(f)"), let r = try? JSONDecoder().decode(Report.self, from: d) else { die("cannot read \(f)") }
        let path = "\(dir)/\(r.name).png"
        var problems = r.problems, notes = r.notes
        let same = oneColor(load(path))
        if same > 0.9995 { problems.append("the picture is empty") }
        let text = lines(path), all = alike(text.joined())
        for end in r.ends where !all.contains(alike(end)) { problems.append("'\(end)' is not on the picture. A text is cut, or the tool cannot read it: look") }
        let meant = Set(r.ellipses.map(bare))
        for l in text where (l.hasSuffix("…") || l.hasSuffix("...")) && !meant.contains(bare(l)) { notes.append("ends with an ellipsis: \(l)") }
        for p in problems { print("PROBLEM \(r.name): \(p)") }
        for n in notes { print("note \(r.name): \(n)") }
        bad += problems.count
    }
    print("\(files.count) pictures, \(bad) problems")
    exit(bad == 0 ? 0 : 1)
}

func winid(_ pid: Int) {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list where w[kCGWindowOwnerPID as String] as? Int == pid {
        let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
        let width = (b["Width"] as? NSNumber)?.intValue ?? 0, height = (b["Height"] as? NSNumber)?.intValue ?? 0
        guard width > 60, height > 60, let id = w[kCGWindowNumber as String] as? Int else { continue }
        print(id, w[kCGWindowLayer as String] as? Int ?? 0, width, height, w[kCGWindowName as String] as? String ?? "")
    }
}

func frames(_ movie: String, _ dir: String, _ step: Double) async {
    let asset = AVURLAsset(url: URL(fileURLWithPath: movie))
    let g = AVAssetImageGenerator(asset: asset)
    g.appliesPreferredTrackTransform = true
    g.requestedTimeToleranceBefore = .zero
    g.requestedTimeToleranceAfter = .zero
    do {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let end = try await asset.load(.duration).seconds
        var t = 0.0
        while t < end {
            let shot = try await g.image(at: CMTime(seconds: t, preferredTimescale: 600))
            save(shot.image, "\(dir)/" + String(format: "%06d", Int(t * 1000)) + ".png")
            t += step / 1000
        }
    } catch { die("\(error)") }
}

/// `<name>__<ms + 1000>.png` and `<name>__marks.txt` of one folder.
func strips(_ dir: String, _ outDir: String, _ step: Int, _ cell: Int, _ columns: Int) {
    let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".png") }.sorted()
    var groups: [String: [(ms: Int, path: String)]] = [:]
    for f in files {
        let stem = String(f.dropLast(4)), parts = stem.components(separatedBy: "__")
        guard let last = parts.last, let n = Int(last) else { continue }
        groups[parts.dropLast().joined(separator: "__"), default: []].append((n - 1000, "\(dir)/\(f)"))
    }
    if groups.isEmpty { die("no frames in \(dir)") }
    try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    for (name, shots) in groups.sorted(by: { $0.key < $1.key }) {
        let marks = ((try? String(contentsOfFile: "\(dir)/\(name)__marks.txt", encoding: .utf8)) ?? "").split(separator: "\n").map { l -> (Int, String) in
            let p = l.split(separator: " ", maxSplits: 1)
            return (Int(p[0]) ?? 0, p.count > 1 ? String(p[1]) : "")
        }
        // The changes, as runs with less than 90 ms of rest in them.
        var runs: [(from: Int, to: Int)] = [], green: Int?, last: CGContext?
        for (i, s) in shots.enumerated() {
            let c = draw(load(s.path)), n = c.width * c.height
            let p = c.data!.bindMemory(to: UInt8.self, capacity: n * 4)
            var changed = 0, greens = 0
            let q = last.flatMap { $0.width == c.width && $0.height == c.height ? $0.data!.bindMemory(to: UInt8.self, capacity: n * 4) : nil }
            for k in stride(from: 0, to: n * 4, by: 4) {
                if let q, abs(Int(p[k]) - Int(q[k])) + abs(Int(p[k + 1]) - Int(q[k + 1])) + abs(Int(p[k + 2]) - Int(q[k + 2])) > 12 { changed += 1 }
                if Int(p[k + 1]) > Int(p[k]) + 60, Int(p[k + 1]) > Int(p[k + 2]) + 30 { greens += 1 }
            }
            if green == nil, greens > 20 { green = s.ms }
            if changed > 8 {
                let from = shots[i - 1].ms
                if let r = runs.last, from - r.to < 90 { runs[runs.count - 1].to = s.ms } else { runs.append((from, s.ms)) }
            }
            last = c
        }
        print("\(name): changes \(runs.map { "\($0.from) to \($0.to)" }.joined(separator: ", ")) ms; green \(green.map { "from \($0) ms" } ?? "never"); marks \(marks.map { "\($0.1) \($0.0)" }.joined(separator: ", "))")
        let end = (runs.last?.to ?? 0) + 2 * step
        var picked: [(label: String, path: String)] = [], before = Int.min
        for t in stride(from: -step, through: end, by: step) {
            guard let s = shots.min(by: { abs($0.ms - t) < abs($1.ms - t) }), s.ms > before else { continue }
            let new = marks.filter { $0.0 > before && $0.0 <= s.ms && before != .min }.map(\.1)
            picked.append(((["\(s.ms) ms"] + new).joined(separator: ", "), s.path))
            before = s.ms
        }
        // `sheet` writes the name of the file over each picture.
        let tmp = NSTemporaryDirectory() + "uishot-\(getpid())"
        try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        let links = picked.enumerated().map { i, p -> String in
            let folder = "\(tmp)/\(i)"
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let link = "\(folder)/\(p.label.replacingOccurrences(of: "/", with: ":")).png"
            try? FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: URL(fileURLWithPath: p.path).path)
            return link
        }
        sheet("\(outDir)/\(name).png", columns, cell, links)
        try? FileManager.default.removeItem(atPath: tmp)
    }
}

let a = Array(CommandLine.arguments.dropFirst())
switch (a.first, a.count) {
case ("winid", 2): winid(Int(a[1]) ?? -1)
case ("diff", 4), ("diff", 5): diff(a[1], a[2], a[3], a.count == 5 ? Int(a[4]) ?? 8 : 8)
case ("sheet", 5...): sheet(a[1], max(Int(a[2]) ?? 4, 1), Int(a[3]) ?? 400, Array(a[4...]))
case ("check", 2): check(a[1])
case ("ocr", 2): lines(a[1]).forEach { print($0) }
case ("strip", 5), ("strip", 6): strips(a[1], a[2], max(Int(a[3]) ?? 50, 1), Int(a[4]) ?? 300, a.count == 6 ? Int(a[5]) ?? 6 : 6)
case ("frames", 4): await frames(a[1], a[2], Double(a[3]) ?? 50)
default: die("usage: uishot check|winid|diff|sheet|ocr|frames|strip ...")
}

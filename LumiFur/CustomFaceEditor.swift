import SwiftUI
import Foundation
import UniformTypeIdentifiers
import AVFoundation
import ImageIO
import CoreGraphics

private struct SnootrixAnimation {
    let frames: [[UInt16]]
    let order: [UInt16]
    let durations: [UInt16]
    static func parse(_ source: String) throws -> Self {
        func bad(_ s: String) -> NSError { NSError(domain: "Snootrix", code: 1, userInfo: [NSLocalizedDescriptionKey: s]) }
        let text = source.replacingOccurrences(of: #"/\*[\s\S]*?\*/|//[^\r\n]*"#, with: "", options: .regularExpression)
        func capture(_ pattern: String) throws -> String {
            let re = try NSRegularExpression(pattern: pattern)
            guard let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), let r = Range(m.range(at: 1), in: text) else { throw bad("Missing Snootrix field: \(pattern)") }
            return String(text[r])
        }
        func number(_ field: String) throws -> Int {
            guard let n = Int(try capture("\\b" + field + #"\s*=\s*(\d+)\s*;"#)) else { throw bad("Invalid number") }; return n
        }
        func values(_ body: String) throws -> [UInt16] {
            try body.components(separatedBy: CharacterSet(charactersIn: ",{} \t\r\n")).filter { !$0.isEmpty }.map { token in
                let n = token.lowercased().hasPrefix("0x") ? UInt16(token.dropFirst(2), radix: 16) : UInt16(token)
                guard let n else { throw bad("Invalid pixel or timing value") }; return n
            }
        }
        guard try number("snootrix_anim_w") == 128, try number("snootrix_anim_h") == 32 else { throw bad("Expected 128 × 32 pixels") }
        let count = try number("snootrix_anim_frames"), steps = try number("snootrix_anim_steps")
        guard (1...383).contains(count), (1...512).contains(steps) else { throw bad("Animation exceeds firmware limits") }
        let order = try values(capture(#"\bsnootrix_anim_order\s*\[[^\]]+\]\s*(?:PROGMEM\s*)?=\s*\{([^}]+)\}"#))
        let durations = try values(capture(#"\bsnootrix_anim_ms\s*\[[^\]]+\]\s*(?:PROGMEM\s*)?=\s*\{([^}]+)\}"#))
        let raw = try capture(#"\bsnootrix_anim\s*\[[^\]]+\]\s*\[[^\]]+\]\s*(?:PROGMEM\s*)?=\s*\{([\s\S]*?)\}\s*;"#)
        let re = try NSRegularExpression(pattern: #"\{([^{}]*)\}"#)
        let frames = try re.matches(in: raw, range: NSRange(raw.startIndex..., in: raw)).map { m -> [UInt16] in
            guard let r = Range(m.range(at: 1), in: raw) else { throw bad("Invalid frame") }; return try values(String(raw[r]))
        }
        guard frames.count == count, frames.allSatisfy({ $0.count == 4096 }), order.count == steps, durations.count == steps, order.allSatisfy({ Int($0) < count }), durations.allSatisfy({ $0 > 0 }) else { throw bad("Invalid frame count, order or timing") }
        return Self(frames: frames, order: order, durations: durations)
    }
    func encoded() -> Data {
        var data = Data("SNOOTRX1".utf8)
        func append(_ n: UInt16) { data.append(UInt8(truncatingIfNeeded: n)); data.append(UInt8(n >> 8)) }
        append(UInt16(frames.count)); append(UInt16(order.count))
        for i in order.indices { append(order[i]); append(durations[i]) }
        data.append(Data(repeating: 0, count: 8192 - data.count))
        for frame in frames { for pixel in frame { append(pixel) } }
        return data
    }
}

struct CustomFaceEditor: View {
    let client: BLEClient
    @State private var pixels = Array(repeating: UInt16(0), count: 4096)
    @State private var ink: UInt16 = 0x07ff
    @State private var mirror = true
    @State private var name = "face1"
    @State private var message = "Connect to a visor with updated firmware."
    @State private var busy = false
    @State private var names: [String] = []
    @State private var undo: [UInt16]? = nil
    @State private var drawing = false
    @State private var importing = false
    @State private var animation: SnootrixAnimation?
    @State private var previewID = UUID()
    @State private var scaling = "Fit"
    @State private var panelLayout = "Mirrored"
    @State private var fps = 15
    @State private var storage: [Int] = []
    @State private var sizes: [String: Int] = [:]
    @State private var deleteTarget: String? = nil
    @State private var confirmAll = false
    @State private var confirmVideo = false
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Button("Import image, GIF, video or Snootrix") { importing = true }.buttonStyle(.bordered).disabled(busy)
                Picker("Panel layout", selection: $panelLayout) {
                    ForEach(["Full visor", "Duplicate", "Mirrored"], id: \.self) { Text($0) }
                }.pickerStyle(.segmented).disabled(busy)
                Text("Panel layout applies to images and videos. Snootrix keeps its original layout.").font(.caption)
                Picker("Scaling", selection: $scaling) {
                    ForEach(["Fit", "Crop", "Stretch"], id: \.self) { Text($0) }
                }.pickerStyle(.segmented).disabled(busy)
                Picker("Video FPS", selection: $fps) {
                    ForEach([5, 10, 15, 20, 25], id: \.self) { Text("\($0) FPS").tag($0) }
                }.disabled(busy)
                Text("Choose panel layout, scaling and FPS before importing.").font(.caption)
                if let animation {
                    Text("\(animation.frames.count) frames · \(animation.durations.reduce(0) { $0 + Int($1) }) ms loop").font(.caption)
                    Button("Use first frame as static face") { pixels = animation.frames[Int(animation.order[0])]; self.animation = nil; undo = nil; previewID = UUID() }.disabled(busy)
                }
                Text("128 × 32 pixel face").font(.headline)
                GeometryReader { geometry in
                    Canvas { context, size in
                        let w = size.width / 128, h = size.height / 32
                        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black))
                        for i in pixels.indices where pixels[i] != 0 {
                            let c = pixels[i]
                            let color = Color(red: Double((c >> 11) & 31)/31, green: Double((c >> 5) & 63)/63, blue: Double(c & 31)/31)
                            context.fill(Path(CGRect(x: CGFloat(i % 128)*w, y: CGFloat(i / 128)*h, width: w, height: h)), with: .color(color))
                        }
                    }.gesture(DragGesture(minimumDistance: 0).onChanged { value in
                        guard !busy, animation == nil, geometry.size.width > 0, geometry.size.height > 0 else { return }
                        if !drawing { undo = pixels; drawing = true }
                        let x = Int(value.location.x / geometry.size.width * 128), y = Int(value.location.y / geometry.size.height * 32)
                        guard (0..<128).contains(x), (0..<32).contains(y) else { return }
                        pixels[y*128+x] = ink
                        if mirror { pixels[y*128+127-x] = ink }
                    }.onEnded { _ in drawing = false })
                }.aspectRatio(4, contentMode: .fit)
                HStack {
                    ForEach([UInt16(0x07ff), 0xf800, 0x07e0, 0x001f, 0xffff, 0xf81f, 0xffe0, 0], id: \.self) { c in
                        Button { ink = c } label: {
                            Circle().fill(Color(red: Double((c >> 11)&31)/31, green: Double((c >> 5)&63)/63, blue: Double(c&31)/31)).frame(width: 25, height: 25).overlay(Circle().stroke(ink == c ? Color.primary : Color.gray, lineWidth: 2))
                        }.buttonStyle(.plain).accessibilityLabel(c == 0 ? "Eraser" : "Color \(c)")
                    }
                }.disabled(busy || animation != nil)
                Toggle("Mirror drawing", isOn: $mirror).disabled(busy || animation != nil)
                HStack {
                    Button("Undo") { if let old = undo { pixels = old; undo = nil } }.disabled(undo == nil || busy || animation != nil)
                    Spacer()
                    Button("Clear") { undo = animation == nil ? pixels : nil; animation = nil; previewID = UUID(); pixels = Array(repeating: 0, count: 4096) }.disabled(busy)
                }
                TextField("Face name (1–32 letters or digits)", text: $name).textFieldStyle(.roundedBorder).disabled(busy)
                Button(animation == nil ? "Upload and display" : "Upload animation and play") { run { try await upload() } }.buttonStyle(.borderedProminent).disabled(busy)
                Divider()
                Text("Visor Storage").font(.headline)
                if storage.count == 3 {
                    ProgressView(value: Double(storage[1]), total: Double(max(1, storage[0])))
                    Text("\(formatBytes(storage[2])) free / \(formatBytes(storage[0])) total")
                }
                Text("Upload size: \(formatBytes(animation.map { ($0.frames.count + 1) * 8192 } ?? 8192))").font(.caption)
                Button("Refresh storage and saved faces") { run { try await refreshStorage() } }.disabled(busy)
                Button("Delete all custom media", role: .destructive) { confirmAll = true }.disabled(busy)
                Button("Remove preloaded Bad Apple video", role: .destructive) { confirmVideo = true }.disabled(busy)
                ForEach(names, id: \.self) { face in
                    HStack {
                        Text(face); if let size = sizes[face] { Text(formatBytes(size)).font(.caption) }; Spacer()
                        Button("Display") { run { try await named(6, face, expected: "SELECTED") } }
                        Button("Delete", role: .destructive) { deleteTarget = face }
                    }.disabled(busy)
                }
                Button("Return to built-in face") { run { try await command(Data([7]), expected: "STOPPED") } }.disabled(busy)
                if busy { ProgressView() }
                Text(message).font(.footnote)
            }.padding()
        }.fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            run {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let parsed = try await importMedia(url)
                animation = parsed.frames.count == 1 ? nil : parsed
                pixels = parsed.frames[Int(parsed.order[0])]; undo = nil
                name = String(url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression).prefix(32))
                if name.isEmpty { name = "media" }
                previewID = UUID()
            }
        }.confirmationDialog("Delete this saved face?", isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }), presenting: deleteTarget) { face in
            Button("Delete \(face)", role: .destructive) { deleteTarget = nil; run { try await named(5, face, expected: "DELETED"); try await refreshStorage() } }
        }.confirmationDialog("Delete every custom face and animation?", isPresented: $confirmAll) {
            Button("Delete all", role: .destructive) { run { try await command(Data([10]), expected: "CLEARED"); try await refreshStorage() } }
        }.confirmationDialog("Delete the preloaded Bad Apple video?", isPresented: $confirmVideo) {
            Button("Delete video", role: .destructive) { run { try await command(Data([11]), expected: "VIDEO_REMOVED"); try await refreshStorage() } }
        }.task(id: previewID) {
            guard let animation else { return }
            while !Task.isCancelled {
                for i in animation.order.indices {
                    if Task.isCancelled { return }
                    pixels = animation.frames[Int(animation.order[i])]
                    do { try await Task.sleep(nanoseconds: UInt64(animation.durations[i]) * 1_000_000) } catch { return }
                }
            }
        }
    }
    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }; busy = true
        Task { @MainActor in
            defer { busy = false }
            do { try await work(); message = "Done" } catch { message = error.localizedDescription }
        }
    }
    private func failure(_ text: String) -> NSError { NSError(domain: "CustomFace", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }
    private func wait(_ revision: Int, expected: String) async throws {
        for _ in 0..<5000 {
            let (rev, status, _) = client.customSnapshot()
            if rev != revision {
                if status == expected || (expected == "LIST_OK" && status == "LIST_TRUNCATED") { return }
                if status.hasPrefix("ERR") || status.hasPrefix("ACK:") { throw failure(status) }
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        throw failure("Timed out waiting for \(expected)")
    }
    private func command(_ data: Data, expected: String, payload: Bool = false) async throws {
        let rev = client.customSnapshot().0
        try client.customSend(data, payload: payload)
        try await wait(rev, expected: expected)
    }
    private func named(_ op: UInt8, _ face: String, expected: String) async throws { try await command(Data([op]) + Data(face.utf8), expected: expected) }
    private func refresh() async throws {
        try await command(Data([4]), expected: "LIST_OK")
        let rev = client.customSnapshot().0; client.customReadList()
        try await wait(rev, expected: "LIST_READ"); names = client.customSnapshot().2
    }
    private func formatBytes(_ n: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }
    private func readValues() async throws -> [String] {
        let rev = client.customSnapshot().0; client.customReadList()
        try await wait(rev, expected: "LIST_READ"); return client.customSnapshot().2
    }
    private func refreshStorage() async throws {
        try await command(Data([8]), expected: "STORAGE_OK")
        storage = try await readValues().compactMap { Int($0) }
        try await refresh()
        sizes = [:]
        for face in names {
            try await named(9, face, expected: "SIZE_OK")
            let values = try await readValues()
            sizes[face] = values.first.flatMap { Int($0) }
        }
    }
    private func raster(_ image: CGImage) throws -> [UInt16] {
        let width = panelLayout == "Full visor" ? 128 : 64
        let targetWidth = CGFloat(width)
        var rgba = [UInt8](repeating: 0, count: width * 32 * 4)
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let factor = scaling == "Crop" ? max(targetWidth/w, 32/h) : min(targetWidth/w, 32/h)
        let dw = scaling == "Stretch" ? targetWidth : w*factor
        let dh = scaling == "Stretch" ? 32 : h*factor
        let ok = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: width, height: 32, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: targetWidth, height: 32))
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: (targetWidth-dw)/2, y: (32-dh)/2, width: dw, height: dh)); return true
        }
        guard ok else { throw failure("Cannot convert image") }
        var result: [UInt16] = []
        result.reserveCapacity(4096)
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let red: UInt16 = UInt16(rgba[i] >> 3) << 11
            let green: UInt16 = UInt16(rgba[i + 1] >> 2) << 5
            let blue: UInt16 = UInt16(rgba[i + 2] >> 3)
            result.append(red | green | blue)
        }
        if width == 128 { return result }
        var full = [UInt16](repeating: 0, count: 4096)
        for y in 0..<32 {
            for x in 0..<64 {
                let pixel = result[y * 64 + x]
                full[y * 128 + x] = pixel
                let rightX = panelLayout == "Mirrored" ? 127 - x : 64 + x
                full[y * 128 + rightX] = pixel
            }
        }
        return full
    }
    private func importMedia(_ url: URL) async throws -> SnootrixAnimation {
        let ext = url.pathExtension.lowercased()
        if ext == "h" {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= 20_000_000 else { throw failure("Header too large") }
            return try SnootrixAnimation.parse(String(contentsOf: url, encoding: .utf8))
        }
        var frames: [[UInt16]] = []; var durations: [UInt16] = []
        if ["mp4", "mov", "m4v"].contains(ext) {
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration > 0, duration * Double(fps) <= 383 else { throw failure("Video too long for selected FPS (383 frames maximum)") }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 1024, height: 1024)
            generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
            let count = max(1, Int(ceil(duration * Double(fps))))
            for i in 0..<count {
                let time = CMTime(seconds: Double(i)/Double(fps), preferredTimescale: 60000)
                let (image, _) = try await generator.image(at: time)
                frames.append(try raster(image))
                let frameRate: Double = Double(fps)
                let startSeconds: Double = Double(i) / frameRate
                let nextSeconds: Double = Double(i + 1) / frameRate
                let endSeconds: Double = min(duration, nextSeconds)
                let milliseconds: Double = (endSeconds - startSeconds) * 1000.0
                let delay: Int = max(1, Int(milliseconds))
                durations.append(UInt16(delay))
                message = "Converting \(i+1)/\(count)"
            }
        } else {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw failure("Unsupported image format") }
            let count = CGImageSourceGetCount(source)
            guard (1...383).contains(count) else { throw failure("Too many image frames") }
            for i in 0..<count {
                guard let image = CGImageSourceCreateImageAtIndex(source, i, nil) else { throw failure("Cannot decode image") }
                frames.append(try raster(image))
                let props = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any]
                let gif = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
                let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
                durations.append(UInt16(delay.isFinite ? min(65535, max(20, delay*1000)) : 100))
            }
        }
        return SnootrixAnimation(frames: frames, order: frames.indices.map { UInt16($0) }, durations: durations)
    }
    private func le(_ n: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: n >> ($0*8)) }) }
    private func rle(_ data: Data) -> Data {
        let input = Array(data); var out = Data(); var i = 0
        while i < input.count {
            var n = 1
            while n < 255 && i+n < input.count && input[i+n] == input[i] { n += 1 }
            out.append(UInt8(n)); out.append(input[i]); i += n
        }
        return out
    }
    private func upload() async throws {
        let face = name
        guard face.range(of: "^[A-Za-z0-9_-]{1,32}$", options: .regularExpression) != nil else { throw failure("Invalid face name") }
        let bytes = animation?.encoded() ?? Data(pixels.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] })
        try await command(Data([8]), expected: "STORAGE_OK")
        storage = try await readValues().compactMap { Int($0) }
        guard storage.count == 3, storage[2] >= bytes.count + 8192 else { throw failure("Not enough visor storage") }
        var crc: UInt32 = 0xffffffff
        for b in bytes { crc ^= UInt32(b); for _ in 0..<8 { crc = (crc >> 1) ^ ((crc & 1) != 0 ? 0xedb88320 : 0) } }
        try await command(Data([1]) + le(UInt32(bytes.count)) + le(crc ^ 0xffffffff) + Data(face.utf8), expected: "ACK:0")
        do {
            let fast = client.customFastLimit()
            let chunk = fast > 0 ? fast : client.customPayloadLimit()
            guard chunk > 0 else { throw failure("Invalid BLE packet size") }
            let started = Date()
            var offset = 0
            while offset < bytes.count {
                let batchStart = offset
                var packets: [Data] = []
                for _ in 0..<(fast > 0 ? 4 : 1) {
                    if offset == bytes.count { break }
                    // Compress up to 508 decoded bytes even on a small ATT link.
                    var end = min(offset + 508, bytes.count)
                    var raw = bytes.subdata(in: offset..<end)
                    var packed = rle(raw)
                    if packed.count > chunk && raw.count > chunk {
                        end = min(offset + chunk, bytes.count)
                        raw = bytes.subdata(in: offset..<end)
                        packed = rle(raw)
                    }
                    let usePacked = packed.count < raw.count
                    let flag: UInt32 = usePacked ? 0x80000000 : 0
                    packets.append(le(UInt32(offset) | flag) + (usePacked ? packed : raw))
                    offset = end
                }
                if fast > 0 {
                    // Four packets maximum, below the firmware's 12-item queue.
                    // Retransmit the same offsets on timeout; firmware ignores duplicates.
                    var acknowledged = false
                    for _ in 0..<3 {
                        let revision = client.customSnapshot().0
                        for (index, original) in packets.enumerated() {
                            var packet = original
                            if index + 1 < packets.count { packet[3] |= 0x40 }
                            try await client.customFastSend(packet)
                        }
                        for _ in 0..<1000 {
                            let (rev, status, _) = client.customSnapshot()
                            if rev != revision {
                                if status == "ACK:\(offset)" { acknowledged = true; break }
                                if status.hasPrefix("ERR") { throw failure(status) }
                            }
                            try await Task.sleep(nanoseconds: 2_000_000)
                        }
                        if acknowledged { break }
                    }
                    guard acknowledged else { throw failure("Fast upload stalled at byte \(batchStart); reconnect and retry") }
                } else {
                    try await command(packets[0], expected: "ACK:\(offset)", payload: true)
                }
                let speed = Double(offset) / max(0.01, Date().timeIntervalSince(started))
                let eta = speed > 0 ? Int(Double(bytes.count-offset)/speed) : 0
                message = "Uploading \(offset * 100 / bytes.count)% · \(Int(speed/1024)) KiB/s · \(eta)s left"
            }
            try await command(Data([2]), expected: "SAVED")
        } catch { try? client.customSend(Data([3])); throw error }
        try await named(6, face, expected: "SELECTED"); try await refreshStorage()
    }
}

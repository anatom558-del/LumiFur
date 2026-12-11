import SwiftUI
import Foundation
import UniformTypeIdentifiers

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
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Button("Import Snootrix File (.h)") { importing = true }.buttonStyle(.bordered).disabled(busy)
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
                Button("Refresh saved faces") { run { try await refresh() } }.disabled(busy)
                ForEach(names, id: \.self) { face in
                    HStack {
                        Text(face); Spacer()
                        Button("Display") { run { try await named(6, face, expected: "SELECTED") } }
                        Button("Delete", role: .destructive) { run { try await named(5, face, expected: "DELETED"); try await refresh() } }
                    }.disabled(busy)
                }
                Button("Return to built-in face") { run { try await command(Data([7]), expected: "STOPPED") } }.disabled(busy)
                if busy { ProgressView() }
                Text(message).font(.footnote)
            }.padding()
        }.fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                guard url.pathExtension.lowercased() == "h" else { throw failure("Choose a Snootrix .h export") }
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= 20_000_000 else { throw failure("File too large") }
                let data = try Data(contentsOf: url)
                guard data.count <= 20_000_000, let text = String(data: data, encoding: .utf8) else { throw failure("Invalid header file") }
                let parsed = try SnootrixAnimation.parse(text)
                animation = parsed; pixels = parsed.frames[Int(parsed.order[0])]; undo = nil
                name = String(url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression).prefix(32))
                if name.isEmpty { name = "snootrix" }
                previewID = UUID(); message = "Imported \(parsed.frames.count) frames"
            } catch { message = error.localizedDescription }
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
        for _ in 0..<1000 {
            let (rev, status, _) = client.customSnapshot()
            if rev != revision {
                if status == expected || (expected == "LIST_OK" && status == "LIST_TRUNCATED") { return }
                if status.hasPrefix("ERR") || status.hasPrefix("ACK:") { throw failure(status) }
            }
            try await Task.sleep(nanoseconds: 10_000_000)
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
    private func le(_ n: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: n >> ($0*8)) }) }
    private func upload() async throws {
        let face = name
        guard face.range(of: "^[A-Za-z0-9_-]{1,32}$", options: .regularExpression) != nil else { throw failure("Invalid face name") }
        let bytes = animation?.encoded() ?? Data(pixels.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] })
        var crc: UInt32 = 0xffffffff
        for b in bytes { crc ^= UInt32(b); for _ in 0..<8 { crc = (crc >> 1) ^ ((crc & 1) != 0 ? 0xedb88320 : 0) } }
        try await command(Data([1]) + le(UInt32(bytes.count)) + le(crc ^ 0xffffffff) + Data(face.utf8), expected: "ACK:0")
        do {
            for offset in stride(from: 0, to: bytes.count, by: 16) {
                let end = min(offset+16, bytes.count); message = "Uploading \(end * 100 / bytes.count)%"
                try await command(le(UInt32(offset)) + bytes.subdata(in: offset..<end), expected: "ACK:\(end)", payload: true)
            }
            try await command(Data([2]), expected: "SAVED")
        } catch { try? client.customSend(Data([3])); throw error }
        try await named(6, face, expected: "SELECTED"); try await refresh()
    }
}

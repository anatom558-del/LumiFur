import SwiftUI
import Foundation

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

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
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
                    }
                    .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                        guard !busy, geometry.size.width > 0, geometry.size.height > 0 else { return }
                        if !drawing { undo = pixels; drawing = true }
                        let x = Int(value.location.x / geometry.size.width * 128)
                        let y = Int(value.location.y / geometry.size.height * 32)
                        guard (0..<128).contains(x), (0..<32).contains(y) else { return }
                        pixels[y*128+x] = ink
                        if mirror { pixels[y*128+127-x] = ink }
                    }.onEnded { _ in drawing = false })
                }.aspectRatio(4, contentMode: .fit)
                HStack {
                    ForEach([UInt16(0x07ff), 0xf800, 0x07e0, 0x001f, 0xffff, 0xf81f, 0xffe0, 0], id: \.self) { c in
                        Button { ink = c } label: {
                            Circle().fill(Color(red: Double((c >> 11)&31)/31, green: Double((c >> 5)&63)/63, blue: Double(c&31)/31))
                                .frame(width: 25, height: 25).overlay(Circle().stroke(ink == c ? Color.primary : Color.gray, lineWidth: 2))
                        }.buttonStyle(.plain).accessibilityLabel(c == 0 ? "Eraser" : "Color \(c)")
                    }
                }
                Toggle("Mirror drawing", isOn: $mirror)
                HStack {
                    Button("Undo") { if let old = undo { pixels = old; undo = nil } }.disabled(undo == nil || busy)
                    Spacer()
                    Button("Clear") { undo = pixels; pixels = Array(repeating: 0, count: 4096) }.disabled(busy)
                }
                TextField("Face name (1–32 letters or digits)", text: $name).textFieldStyle(.roundedBorder)
                Button("Upload and display") { run { try await upload() } }.buttonStyle(.borderedProminent).disabled(busy)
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
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do { try await work(); message = "Done" }
            catch { message = error.localizedDescription }
        }
    }
    private func failure(_ text: String) -> NSError { NSError(domain: "CustomFace", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }
    private func wait(_ revision: Int, expected: String) async throws {
        for _ in 0..<200 {
            let (rev, status, _) = client.customSnapshot()
            if rev != revision {
                if status == expected || (expected == "LIST_OK" && status == "LIST_TRUNCATED") { return }
                if status.hasPrefix("ERR") || status.hasPrefix("ACK:") { throw failure(status) }
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw failure("Timed out waiting for \(expected)")
    }
    private func command(_ data: Data, expected: String, payload: Bool = false) async throws {
        let rev = client.customSnapshot().0
        try client.customSend(data, payload: payload)
        try await wait(rev, expected: expected)
    }
    private func named(_ op: UInt8, _ face: String, expected: String) async throws {
        try await command(Data([op]) + Data(face.utf8), expected: expected)
    }
    private func refresh() async throws {
        try await command(Data([4]), expected: "LIST_OK")
        let rev = client.customSnapshot().0
        client.customReadList()
        try await wait(rev, expected: "LIST_READ")
        names = client.customSnapshot().2
    }
    private func le(_ n: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: n >> ($0*8)) }) }
    private func upload() async throws {
        let face = name
        guard face.range(of: "^[A-Za-z0-9_-]{1,32}$", options: .regularExpression) != nil else { throw failure("Invalid face name") }
        let bytes = Data(pixels.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] })
        var crc: UInt32 = 0xffffffff
        for b in bytes { crc ^= UInt32(b); for _ in 0..<8 { crc = (crc >> 1) ^ ((crc & 1) != 0 ? 0xedb88320 : 0) } }
        try await command(Data([1]) + le(UInt32(bytes.count)) + le(crc ^ 0xffffffff) + Data(face.utf8), expected: "ACK:0")
        do {
            for offset in stride(from: 0, to: bytes.count, by: 16) {
                let end = min(offset+16, bytes.count)
                message = "Uploading \(end * 100 / bytes.count)%"
                try await command(le(UInt32(offset)) + bytes.subdata(in: offset..<end), expected: "ACK:\(end)", payload: true)
            }
            try await command(Data([2]), expected: "SAVED")
        } catch { try? client.customSend(Data([3])); throw error }
        try await named(6, face, expected: "SELECTED")
        try await refresh()
    }
}

import Foundation
import SwiftUI
import UIKit

/// App-wide diagnostic log. Every subsystem logs here (GDL 39, external GPS, network, …).
/// A rolling in-memory buffer is always kept; with "Capture log to file" on, every line is also
/// appended to a file in Documents/Logs that can be shared (AirDrop, Mail, Files) for debugging.
@MainActor
final class AppLog: ObservableObject {
    static let shared = AppLog()
    private static let d = UserDefaults.standard
    private static let maxFileBytes = 25 * 1_048_576

    @Published private(set) var capturing = d.bool(forKey: "logCapture")
    @Published private(set) var fileURL: URL?
    @Published private(set) var fileBytes = 0
    @Published private(set) var startedAt: Date?
    @Published private(set) var recent: [String] = []

    private var handle: FileHandle?
    private let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        return f
    }()

    static var directory: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private init() {
        if capturing { openNewFile(reason: "app launched with capture on") }
    }

    /// Log one line under a short category tag, e.g. "GDL39", "EXTGPS", "NET".
    func log(_ category: String, _ message: String) {
        let line = "\(stamp.string(from: Date())) [\(category)] \(message)"
        recent.append(line)
        if recent.count > 3000 { recent.removeFirst(recent.count - 3000) }
        guard capturing, let h = handle else { return }
        guard fileBytes < Self.maxFileBytes else { return }
        if let data = (line + "\n").data(using: .utf8) {
            h.write(data)
            fileBytes += data.count
            if fileBytes >= Self.maxFileBytes {
                h.write(Data("--- log reached \(Self.maxFileBytes / 1_048_576) MB; capture paused. Share it and start a new one. ---\n".utf8))
            }
        }
    }

    func setCapturing(_ on: Bool) {
        guard on != capturing else { return }
        capturing = on
        Self.d.set(on, forKey: "logCapture")
        if on {
            openNewFile(reason: "capture started")
        } else {
            log("LOG", "capture stopped")
            try? handle?.synchronize()
            try? handle?.close()
            handle = nil
        }
    }

    /// Make sure everything written so far is on disk (before sharing).
    func flush() { try? handle?.synchronize() }

    func clearAll() {
        try? handle?.close()
        handle = nil
        try? FileManager.default.removeItem(at: Self.directory)
        fileURL = nil
        fileBytes = 0
        startedAt = nil
        recent = []
        if capturing { openNewFile(reason: "log cleared") }
    }

    private func openNewFile(reason: String) {
        let name = "aeropulse-" + {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyyMMdd-HHmmss"
            return f.string(from: Date())
        }() + ".log"
        let url = Self.directory.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
        fileURL = url
        fileBytes = 0
        startedAt = Date()
        let info = Bundle.main.infoDictionary ?? [:]
        let header = [
            "AeroPulse diagnostic log",
            "app \(info["CFBundleShortVersionString"] ?? "?") build \(info["CFBundleVersion"] ?? "?") commit \(info["BuildCommit"] ?? "?") built \(info["BuildTimestamp"] ?? "?")",
            "device \(Self.deviceModel()) · \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
            "started \(stamp.string(from: Date())) (times are UTC) · \(reason)",
            String(repeating: "-", count: 60)
        ].joined(separator: "\n") + "\n"
        if let data = header.data(using: .utf8) { handle?.write(data); fileBytes += data.count }
        // Include what happened just before capture started.
        for line in recent.suffix(200) {
            if let data = (line + "\n").data(using: .utf8) { handle?.write(data); fileBytes += data.count }
        }
        log("LOG", "capture file \(name)")
    }

    static func deviceModel() -> String {
        var sys = utsname()
        uname(&sys)
        return withUnsafeBytes(of: &sys.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }
}

/// About → Diagnostics.
struct LogCaptureSection: View {
    @ObservedObject private var appLog = AppLog.shared

    var body: some View {
        Section {
            Toggle("Capture log to file", isOn: Binding(get: { appLog.capturing }, set: { appLog.setCapturing($0) }))
            if let url = appLog.fileURL {
                HStack {
                    Text(url.lastPathComponent).font(.caption.monospaced()).lineLimit(1)
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: Int64(appLog.fileBytes), countStyle: .file))
                        .font(.caption).foregroundStyle(.secondary)
                }
                ShareLink(item: url) { Label("Share log file", systemImage: "square.and.arrow.up") }
                    .simultaneousGesture(TapGesture().onEnded { appLog.flush() })
            }
            Button(role: .destructive) { appLog.clearAll() } label: { Label("Delete all logs", systemImage: "trash") }
                .disabled(appLog.fileURL == nil && appLog.recent.isEmpty)
        } header: {
            Text("Diagnostics")
        } footer: {
            Text("Turn on, reproduce the problem (for the GDL 39: open its screen and let it connect), then Share log file. Records GDL 39 packets, external GPS and network changes with timestamps. Logs are also in the Files app under On My iPhone → AeroPulse → Logs.")
        }
    }
}

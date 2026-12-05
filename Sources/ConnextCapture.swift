import Foundation
import SwiftUI
import UIKit

/// Flight-capture recorder for the GDL 39 Connext link.
///
/// The point: get airborne, receive FIS-B / TIS-B / ADS-R (which we can never see on the bench), and
/// write a **complete, byte-perfect dump** of everything the app receives so we can decode those
/// never-before-seen products offline. One "capture" is a folder under Documents/Captures containing:
///
///   * `connext_raw.bin`     – the raw inbound byte stream exactly as read from the accessory. This is
///                             the ground truth: re-parse it offline with tools/gdl39/pyconnext.py logic
///                             regardless of any bug in the live decoder.
///   * `connext_frames.jsonl`– one JSON object per decoded app record: {t, cxp, type, len, hex}. The
///                             `hex` is the raw message body — feed FIS-B (0x3010) / traffic (0x3000)
///                             bodies straight into an offline decoder.
///   * `app-diagnostic.log`  – the full AppLog (handshake, status, every subsystem) for context.
///   * `meta.json`           – session metadata + a per-cxpId histogram (what arrived and how much).
///   * `README.txt`          – what the files are and how to re-parse them.
///
/// Stop the capture, then Share the generated `.zip` (Mail, AirDrop, Files…) from the GDL 39 screen.
@MainActor
final class ConnextCapture: ObservableObject {
    static let shared = ConnextCapture()
    private static let maxBytes = 200 * 1_048_576     // safety cap so a long flight can't fill the phone

    @Published private(set) var active = false
    @Published private(set) var rawBytes = 0
    @Published private(set) var messageCount = 0
    @Published private(set) var startedAt: Date?
    @Published private(set) var sessionName: String?
    @Published private(set) var perCxp: [UInt32: Int] = [:]   // cxpId → count, for live "did we get it?" UI
    @Published private(set) var hitCap = false

    private var rawHandle: FileHandle?
    private var jsonlHandle: FileHandle?
    private var sessionDir: URL?
    private var byteHist: [UInt32: Int] = [:]
    private var device: [String: String] = [:]

    private let iso: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        return f
    }()

    private init() {}

    static var directory: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Captures", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: Control

    func start(device: [String: String] = [:]) {
        guard !active else { return }
        self.device = device
        let name = "gdl39-" + {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyyMMdd-HHmmss"; return f.string(from: Date())
        }()
        let dir = Self.directory.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir.appendingPathComponent("connext_raw.bin").path, contents: nil)
        FileManager.default.createFile(atPath: dir.appendingPathComponent("connext_frames.jsonl").path, contents: nil)
        rawHandle = try? FileHandle(forWritingTo: dir.appendingPathComponent("connext_raw.bin"))
        jsonlHandle = try? FileHandle(forWritingTo: dir.appendingPathComponent("connext_frames.jsonl"))
        sessionDir = dir
        sessionName = name
        startedAt = Date()
        rawBytes = 0; messageCount = 0; perCxp = [:]; byteHist = [:]; hitCap = false
        active = true
        writeReadme(dir)
        // Also run the full diagnostic log so the capture carries handshake/status context.
        AppLog.shared.setCapturing(true)
        AppLog.shared.log("CAPTURE", "flight capture started → \(name)")
    }

    func stop() {
        guard active else { return }
        active = false
        AppLog.shared.log("CAPTURE", "flight capture stopped (\(messageCount) msgs, \(rawBytes) raw bytes)")
        writeMeta()
        try? rawHandle?.synchronize(); try? rawHandle?.close(); rawHandle = nil
        try? jsonlHandle?.synchronize(); try? jsonlHandle?.close(); jsonlHandle = nil
    }

    // MARK: Ingest (called from GDL39Manager)

    /// Every inbound byte from the accessory, verbatim. Byte-perfect, re-parseable offline.
    func appendRaw(_ bytes: [UInt8]) {
        guard active, let h = rawHandle, !bytes.isEmpty else { return }
        guard rawBytes < Self.maxBytes else { capReached(); return }
        h.write(Data(bytes))
        rawBytes += bytes.count
    }

    /// One decoded app record. `hex` is the raw body — the thing to decode offline.
    func appendMessage(_ m: Connext.AppMessage) {
        guard active, let h = jsonlHandle else { return }
        guard rawBytes < Self.maxBytes else { capReached(); return }
        let t = startedAt.map { Date().timeIntervalSince($0) } ?? 0
        let hex = m.body.map { String(format: "%02x", $0) }.joined()
        let line = String(format: "{\"t\":%.3f,\"cxp\":\"0x%04x\",\"type\":%d,\"len\":%d,\"hex\":\"%@\"}\n",
                          t, m.cxpId, m.type, m.body.count, hex)
        if let d = line.data(using: .utf8) { h.write(d) }
        messageCount += 1
        perCxp[m.cxpId, default: 0] += 1
        byteHist[m.cxpId, default: 0] += m.body.count
    }

    private func capReached() {
        guard !hitCap else { return }
        hitCap = true
        AppLog.shared.log("CAPTURE", "reached \(Self.maxBytes / 1_048_576) MB cap; capture paused. Stop and share it.")
        stop()
    }

    // MARK: Export

    /// Build a single shareable `.zip` of a capture folder. Uses NSFileCoordinator's `.forUploading`
    /// option, which produces a zip of a directory with no third-party dependency.
    static func zip(session dir: URL) -> URL? {
        AppLog.shared.flush()
        // Pull the current diagnostic log into the session folder so the zip is self-contained.
        if let logURL = AppLog.shared.fileURL {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("app-diagnostic.log"))
            try? FileManager.default.copyItem(at: logURL, to: dir.appendingPathComponent("app-diagnostic.log"))
        }
        let coordinator = NSFileCoordinator()
        var err: NSError?
        var out: URL?
        coordinator.coordinate(readingItemAt: dir, options: [.forUploading], error: &err) { zipped in
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent(dir.lastPathComponent + ".zip")
            try? FileManager.default.removeItem(at: dest)
            do { try FileManager.default.copyItem(at: zipped, to: dest); out = dest }
            catch { AppLog.shared.log("CAPTURE", "zip copy failed: \(error.localizedDescription)") }
        }
        if let e = err { AppLog.shared.log("CAPTURE", "zip failed: \(e.localizedDescription)") }
        return out
    }

    /// All capture folders, newest first.
    static func sessions() -> [URL] {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey],
                                                 options: [.skipsHiddenFiles])) ?? []
        return items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { ($0.lastPathComponent) > ($1.lastPathComponent) }
    }

    static func sizeOf(session dir: URL) -> Int {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    func delete(session dir: URL) {
        if dir == sessionDir { stop() }
        try? FileManager.default.removeItem(at: dir)
        objectWillChange.send()
    }

    // MARK: Files

    private func writeReadme(_ dir: URL) {
        let text = """
        AeroPulse — GDL 39 Connext flight capture
        =========================================
        A complete dump of everything received from the GDL 39 over Connext, for offline decoding of
        FIS-B / TIS-B / ADS-R / GPS / AHRS data.

        Files
        -----
        connext_raw.bin      Raw inbound byte stream, exactly as read from the accessory (bare iAP app
                             records: 01 | len16LE | type | cxpId32LE | body, concatenated). Byte-perfect
                             ground truth — re-parse with tools/gdl39/pyconnext.py framing.
        connext_frames.jsonl One JSON object per app record:
                               {"t":<s since start>,"cxp":"0xNNNN","type":N,"len":N,"hex":"..."}
                             `hex` is the raw message body. Key ids: 0x3010 FIS-B uplink, 0x3000/0x3001
                             traffic (ADS-B/TIS-B/ADS-R), 0x2000/0x2002/0x2004 GPS NMEA, 0x2100/0x2101
                             attitude, 0x2200 pressure. See docs/GDL39-Protocol.md §10.12.
        app-diagnostic.log   Full app log (handshake, status, all subsystems) for context.
        meta.json            Session metadata + a per-cxpId histogram (what arrived, counts, bytes).

        Re-parsing hint
        ---------------
        To pull every FIS-B body: grep '"cxp":"0x3010"' connext_frames.jsonl and hex-decode each `hex`.
        Each body is a UAT ground-uplink frame; read the 11-bit FIS-B Product ID per §10.12.2.
        """
        try? text.data(using: .utf8)?.write(to: dir.appendingPathComponent("README.txt"))
    }

    private func writeMeta() {
        guard let dir = sessionDir else { return }
        let info = Bundle.main.infoDictionary ?? [:]
        var hist: [[String: Any]] = []
        for id in perCxp.keys.sorted() {
            hist.append([
                "cxp": String(format: "0x%04x", id),
                "name": Self.cxpName(id),
                "count": perCxp[id] ?? 0,
                "body_bytes": byteHist[id] ?? 0
            ])
        }
        let meta: [String: Any] = [
            "session": sessionName ?? "",
            "started": startedAt.map { iso.string(from: $0) } ?? "",
            "ended": iso.string(from: Date()),
            "duration_s": startedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0,
            "raw_bytes": rawBytes,
            "message_count": messageCount,
            "hit_cap": hitCap,
            "app_version": "\(info["CFBundleShortVersionString"] ?? "?") build \(info["CFBundleVersion"] ?? "?")",
            "app_commit": "\(info["BuildCommit"] ?? "?")",
            "ios": "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
            "phone": AppLog.deviceModel(),
            "gdl39": device,
            "cxp_histogram": hist
        ]
        if let data = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: dir.appendingPathComponent("meta.json"))
        }
    }

    static func cxpName(_ id: UInt32) -> String {
        switch id {
        case 0x0: return "control/directory"
        case 0x1: return "provisioning"
        case 0x2: return "hello/ack"
        case 0x4: return "auth-ok/confirm"
        case 0x1000: return "product"
        case 0x2000: return "GPGGA-1Hz"; case 0x2001: return "GPGGA-5Hz"
        case 0x2002: return "GPRMC-1Hz"; case 0x2003: return "GPRMC-5Hz"
        case 0x2004: return "GPGSA-1Hz"; case 0x2005: return "GPGSA-5Hz"
        case 0x2010: return "PVT"
        case 0x2100: return "attitude-5Hz"; case 0x2101: return "attitude-10Hz"
        case 0x2110: return "attitude-source"
        case 0x2200: return "pressure-alt"; case 0x2201: return "baro"
        case 0x3000: return "traffic"; case 0x3001: return "traffic-unfiltered"
        case 0x3010: return "FIS-B-uplink"
        case 0x3011, 0x3012, 0x3013: return "FIS-B-priority"
        default: return "unknown"
        }
    }
}

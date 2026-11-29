import SwiftUI
import CoreLocation

/// Shared context so the METAR, Map and Airports tabs know what you last searched for.
struct MapPlate: Identifiable {
    let id = UUID()
    let title: String
    let data: Data
}

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    enum Tab: Hashable { case metars, charts, map, airports, about }

    @Published var tab: Tab = .metars
    @Published var focus: NASRIndexEntry?
    @Published var route: [NASRIndexEntry] = []
    @Published var mapFocusToken = 0
    @Published var airportsQuery = ""
    @Published var mapPlate: MapPlate?
    @Published var plateOpacity: Double = 0.85

    func overlayOnMap(_ plate: MapPlate) {
        mapPlate = plate
        tab = .map
    }

    /// Remember an airport as the current context (prefills the Airports search).
    func setFocus(_ entry: NASRIndexEntry) {
        focus = entry
        if tab != .airports { airportsQuery = entry.id }
    }

    func showOnMap(_ entry: NASRIndexEntry) {
        setFocus(entry)
        mapFocusToken += 1
        tab = .map
    }

    func showRouteOnMap() {
        mapFocusToken += 1
        tab = .map
    }
}

enum RouteMath {
    static func distanceNM(_ a: NASRIndexEntry, _ b: NASRIndexEntry) -> Double? {
        guard let la = a.lat, let lo = a.lon, let lb = b.lat, let lob = b.lon else { return nil }
        return CLLocation(latitude: la, longitude: lo).distance(from: CLLocation(latitude: lb, longitude: lob)) / 1852
    }

    static func trueCourse(_ a: NASRIndexEntry, _ b: NASRIndexEntry) -> Double? {
        guard let la = a.lat, let lo = a.lon, let lb = b.lat, let lob = b.lon else { return nil }
        let φ1 = la * .pi / 180, φ2 = lb * .pi / 180, Δλ = (lob - lo) * .pi / 180
        let y = sin(Δλ) * cos(φ2)
        let x = cos(φ1) * sin(φ2) - sin(φ1) * cos(φ2) * cos(Δλ)
        return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }

    static func summary(_ route: [NASRIndexEntry]) -> String {
        guard route.count >= 2 else { return "" }
        var total = 0.0
        for i in 1..<route.count { total += distanceNM(route[i - 1], route[i]) ?? 0 }
        var s = "\(Int(total.rounded())) nm"
        if route.count == 2, let tc = trueCourse(route[0], route[1]) {
            s += String(format: " · %03.0f° true", tc)
        }
        return s
    }
}

extension NASRStore {
    /// "5B2", "K5B2", "BED", "KBED" → NASR airport.
    func resolve(_ token: String) -> NASRIndexEntry? {
        let q = token.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !q.isEmpty else { return nil }
        if let e = index.first(where: { $0.id == q }) { return e }
        if let e = index.first(where: { !$0.icao.isEmpty && $0.icao == q }) { return e }
        if q.count == 4, q.hasPrefix("K"), let e = index.first(where: { $0.id == String(q.dropFirst()) }) { return e }
        return nil
    }

    /// Station identifier aviationweather.gov uses for METARs.
    static func metarID(_ e: NASRIndexEntry) -> String {
        if !e.icao.isEmpty { return e.icao }
        let lower48 = !["AK", "HI", "PR", "VI", "GU", "AS", "MP"].contains(e.state)
        return lower48 && e.id.count == 3 ? "K\(e.id)" : e.id
    }

    static func guessMetarID(_ token: String) -> String {
        let q = token.uppercased()
        return q.count == 3 ? "K\(q)" : q
    }
}

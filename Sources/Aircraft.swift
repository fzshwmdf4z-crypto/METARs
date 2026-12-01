import SwiftUI
import Security

/// One aircraft's performance and flight-plan data.
struct AircraftProfile: Codable, Equatable, Identifiable {
    var id = UUID()
    var name = "N4320Y · PA-28-161 Warrior"
    var tailNumber = "N4320Y"
    var typeDesignator = "P28A"
    var equipment = "SDFGRY/S"        // ICAO equipment / surveillance
    var color = ""
    var cruiseTASSeaLevel = 106.0
    var tasGainPer1000 = 1.4
    var cruiseGPH = 8.5
    var climbIAS = 79.0
    var climbFPMSeaLevel = 650.0
    var climbFPMAtCeiling = 100.0
    var climbGPH = 10.0
    var descentTAS = 115.0
    var descentFPM = 500.0
    var descentGPH = 7.0
    var ceiling = 12_500.0
    var usableFuel = 48.0
    var taxiFuel = 1.0
    var reserveMinutes = 45.0
    /// Engine-out glide (PA-28-161 POH: best glide 73 KIAS; ~1.5 NM per 1,000 ft ≈ 9:1).
    var bestGlideKIAS = 73.0
    var glideRatio = 9.0
    /// Shortest runway you'd accept for "nearest airport".
    var minRunwayFt = 2000.0
    var needsHardSurface = false
    /// Airspeed tape arcs (KIAS): white Vso–Vfe, green Vs1–Vno, yellow Vno–Vne, red line Vne.
    var vso = 44.0
    var vs1 = 50.0
    var vfe = 103.0
    var vno = 126.0
    var vne = 160.0

    init() {}

    // Tolerant decoding so older saved profiles keep working as fields are added.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AircraftProfile()
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? def }
        id = v(.id, d.id); name = v(.name, d.name); tailNumber = v(.tailNumber, d.tailNumber)
        typeDesignator = v(.typeDesignator, d.typeDesignator); equipment = v(.equipment, d.equipment); color = v(.color, d.color)
        cruiseTASSeaLevel = v(.cruiseTASSeaLevel, d.cruiseTASSeaLevel); tasGainPer1000 = v(.tasGainPer1000, d.tasGainPer1000)
        cruiseGPH = v(.cruiseGPH, d.cruiseGPH); climbIAS = v(.climbIAS, d.climbIAS)
        climbFPMSeaLevel = v(.climbFPMSeaLevel, d.climbFPMSeaLevel); climbFPMAtCeiling = v(.climbFPMAtCeiling, d.climbFPMAtCeiling)
        climbGPH = v(.climbGPH, d.climbGPH); descentTAS = v(.descentTAS, d.descentTAS); descentFPM = v(.descentFPM, d.descentFPM)
        descentGPH = v(.descentGPH, d.descentGPH); ceiling = v(.ceiling, d.ceiling); usableFuel = v(.usableFuel, d.usableFuel)
        taxiFuel = v(.taxiFuel, d.taxiFuel); reserveMinutes = v(.reserveMinutes, d.reserveMinutes)
        bestGlideKIAS = v(.bestGlideKIAS, d.bestGlideKIAS); glideRatio = v(.glideRatio, d.glideRatio)
        minRunwayFt = v(.minRunwayFt, d.minRunwayFt); needsHardSurface = v(.needsHardSurface, d.needsHardSurface)
        vso = v(.vso, d.vso); vs1 = v(.vs1, d.vs1); vfe = v(.vfe, d.vfe); vno = v(.vno, d.vno); vne = v(.vne, d.vne)
    }

    func cruiseTAS(at alt: Double) -> Double { cruiseTASSeaLevel + tasGainPer1000 * alt / 1000 }
    func climbTAS(at alt: Double) -> Double { climbIAS * (1 + 0.02 * alt / 1000) }
    var enduranceMinutes: Double { usableFuel / max(cruiseGPH, 0.1) * 60 }

    func climbMinutes(from h0: Double, to h1: Double) -> Double {
        guard h1 > h0 else { return 0 }
        let a = climbFPMSeaLevel
        let b = (climbFPMSeaLevel - climbFPMAtCeiling) / max(ceiling, 1)
        if abs(b) < 1e-6 { return (h1 - h0) / max(a, 1) }
        let r0 = a - b * h0, r1 = max(a - b * h1, 1)
        guard r0 > 0 else { return .infinity }
        return log(r0 / r1) / b
    }
}

@MainActor
final class AircraftStore: ObservableObject {
    static let shared = AircraftStore()
    @Published var aircraft: [AircraftProfile] { didSet { save() } }
    @Published var activeID: UUID { didSet { UserDefaults.standard.set(activeID.uuidString, forKey: "activeAircraft") } }

    init() {
        var list: [AircraftProfile] = []
        if let d = UserDefaults.standard.data(forKey: "aircraftList"),
           let l = try? JSONDecoder().decode([AircraftProfile].self, from: d) { list = l }
        else if let d = UserDefaults.standard.data(forKey: "aircraftProfile"),
                let p = try? JSONDecoder().decode(AircraftProfile.self, from: d) { list = [p] }   // migrate single profile
        if list.isEmpty { list = [AircraftProfile()] }
        aircraft = list
        let saved = UserDefaults.standard.string(forKey: "activeAircraft").flatMap(UUID.init)
        activeID = list.first { $0.id == saved }?.id ?? list[0].id
    }

    /// The active aircraft (read/write).
    var profile: AircraftProfile {
        get { aircraft.first { $0.id == activeID } ?? aircraft[0] }
        set { if let i = aircraft.firstIndex(where: { $0.id == newValue.id }) { aircraft[i] = newValue } }
    }

    func add() -> UUID {
        var p = AircraftProfile()
        p.id = UUID()
        p.name = "New aircraft"
        p.tailNumber = ""
        aircraft.append(p)
        return p.id
    }

    func delete(_ id: UUID) {
        guard aircraft.count > 1 else { return }
        aircraft.removeAll { $0.id == id }
        if activeID == id { activeID = aircraft[0].id }
    }

    private func save() {
        if let d = try? JSONEncoder().encode(aircraft) { UserDefaults.standard.set(d, forKey: "aircraftList") }
    }
}

struct AircraftListView: View {
    @ObservedObject private var store = AircraftStore.shared

    var body: some View {
        List {
            Section {
                ForEach(store.aircraft) { a in
                    HStack {
                        Button { store.activeID = a.id } label: {
                            Image(systemName: store.activeID == a.id ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.borderless)
                        NavigationLink {
                            AircraftEditor(id: a.id)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(a.name)
                                Text("\(a.typeDesignator) · \(Int(a.cruiseTAS(at: 6000))) KTAS · \(String(format: "%.1f", a.cruiseGPH)) gal/h")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .onDelete { idx in idx.map { store.aircraft[$0].id }.forEach(store.delete) }
            } footer: {
                Text("Tap the circle to make an aircraft active. The active aircraft is used on the Route tab.")
            }
            Section {
                Button { _ = store.add() } label: { Label("Add aircraft", systemImage: "plus") }
            }
        }
        .navigationTitle("My aircraft")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct AircraftEditor: View {
    let id: UUID
    @ObservedObject private var store = AircraftStore.shared

    private var index: Int? { store.aircraft.firstIndex { $0.id == id } }

    var body: some View {
        if let i = index {
            Form {
                Section("Aircraft") {
                    TextField("Display name", text: $store.aircraft[i].name)
                    text("Tail number", $store.aircraft[i].tailNumber)
                    text("Type designator", $store.aircraft[i].typeDesignator)
                    text("Equipment (ICAO)", $store.aircraft[i].equipment)
                    text("Color", $store.aircraft[i].color)
                    Toggle("Active aircraft", isOn: Binding(get: { store.activeID == id }, set: { if $0 { store.activeID = id } }))
                }
                Section {
                    num("TAS at sea level", $store.aircraft[i].cruiseTASSeaLevel, "kt")
                    num("TAS gain per 1,000 ft", $store.aircraft[i].tasGainPer1000, "kt")
                    num("Fuel burn", $store.aircraft[i].cruiseGPH, "gal/h")
                    HStack {
                        Text("TAS at 8,000 ft").foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int(store.aircraft[i].cruiseTAS(at: 8000).rounded())) kt")
                    }.font(.subheadline)
                } header: { Text("Cruise") }
                Section("Climb") {
                    num("Climb speed (IAS)", $store.aircraft[i].climbIAS, "kt")
                    num("Rate at sea level", $store.aircraft[i].climbFPMSeaLevel, "fpm")
                    num("Rate at ceiling", $store.aircraft[i].climbFPMAtCeiling, "fpm")
                    num("Fuel burn", $store.aircraft[i].climbGPH, "gal/h")
                }
                Section("Descent") {
                    num("Descent speed (TAS)", $store.aircraft[i].descentTAS, "kt")
                    num("Rate", $store.aircraft[i].descentFPM, "fpm")
                    num("Fuel burn", $store.aircraft[i].descentGPH, "gal/h")
                }
                Section {
                    num("Ceiling (highest altitude offered)", $store.aircraft[i].ceiling, "ft")
                    num("Usable fuel", $store.aircraft[i].usableFuel, "gal")
                    num("Taxi / run-up fuel", $store.aircraft[i].taxiFuel, "gal")
                    num("Reserve", $store.aircraft[i].reserveMinutes, "min")
                } header: { Text("Limits & fuel") } footer: {
                    Text("Defaults are typical PA-28-161 numbers; replace them with your POH and your own logs.")
                }
                Section {
                    num("Best glide", $store.aircraft[i].bestGlideKIAS, "KIAS")
                    num("Glide ratio", $store.aircraft[i].glideRatio, ": 1")
                    num("Shortest runway", $store.aircraft[i].minRunwayFt, "ft")
                    Toggle("Paved runway only", isOn: $store.aircraft[i].needsHardSurface)
                } header: { Text("Engine out / nearest airport") } footer: {
                    Text("Used for the glide ring and the nearest-airport button on the map. Glide ratio 9:1 ≈ 1.5 NM per 1,000 ft.")
                }
                Section {
                    num("Vso (stall, landing config)", $store.aircraft[i].vso, "KIAS")
                    num("Vs1 (stall, clean)", $store.aircraft[i].vs1, "KIAS")
                    num("Vfe (max flaps extended)", $store.aircraft[i].vfe, "KIAS")
                    num("Vno (max structural cruise)", $store.aircraft[i].vno, "KIAS")
                    num("Vne (never exceed)", $store.aircraft[i].vne, "KIAS")
                } header: { Text("V-speeds (airspeed tape)") } footer: {
                    Text("White arc Vso–Vfe, green Vs1–Vno, yellow Vno–Vne, red line at Vne. Defaults are PA-28-161 Warrior II values; check your POH.")
                }
                Section {
                    Button("Reset performance to PA-28-161 defaults") {
                        var d = AircraftProfile()
                        let cur = store.aircraft[i]
                        d.id = cur.id; d.name = cur.name; d.tailNumber = cur.tailNumber
                        d.typeDesignator = cur.typeDesignator; d.equipment = cur.equipment; d.color = cur.color
                        store.aircraft[i] = d
                    }
                    if store.aircraft.count > 1 {
                        Button("Delete aircraft", role: .destructive) { store.delete(id) }
                    }
                }
            }
            .navigationTitle(store.aircraft[i].name)
            .navigationBarTitleDisplayMode(.inline)
        } else {
            Text("Aircraft deleted.").foregroundStyle(.secondary)
        }
    }

    private func text(_ label: String, _ value: Binding<String>) -> some View {
        HStack {
            Text(label)
            Spacer()
            TextField(label, text: value)
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
        }.font(.subheadline)
    }

    private func num(_ label: String, _ value: Binding<Double>, _ unit: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            TextField("0", value: value, format: .number)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .frame(width: 80)
            Text(unit).foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
        }
        .font(.subheadline)
    }
}

// MARK: - My pilot (stored in the Keychain)

struct PilotProfile: Codable, Equatable {
    var fullName = ""
    var phone = ""
    var email = ""
    var address = ""
    var homeBase = ""
    var certificateType = "Private"
    var certificateNumber = ""
    var leidosUsername = ""
    var emergencyContact = ""
    // eAPIS (international flights)
    var dateOfBirth = ""
    var gender = ""
    var citizenship = "USA"
    var residenceCountry = "USA"
    var passportNumber = ""
    var passportCountry = "USA"
    var passportExpiration = ""
    var notes = ""
}

@MainActor
final class PilotStore: ObservableObject {
    static let shared = PilotStore()
    private static let service = "metars.pilot.profile"
    @Published var pilot: PilotProfile { didSet { save() } }

    init() {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service,
                                kSecAttrAccount as String: "pilot", kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
           let p = try? JSONDecoder().decode(PilotProfile.self, from: d) { pilot = p } else { pilot = PilotProfile() }
    }

    private func save() {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service,
                                   kSecAttrAccount as String: "pilot"]
        SecItemDelete(base as CFDictionary)
        guard let d = try? JSONEncoder().encode(pilot) else { return }
        var add = base
        add[kSecValueData as String] = d
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}

struct PilotEditor: View {
    @ObservedObject private var store = PilotStore.shared

    var body: some View {
        Form {
            Section("Pilot") {
                field("Full name", $store.pilot.fullName)
                field("Phone", $store.pilot.phone, .phonePad)
                field("Email", $store.pilot.email, .emailAddress)
                field("Address", $store.pilot.address)
                field("Home base", $store.pilot.homeBase)
                field("Certificate", $store.pilot.certificateType)
                field("Certificate number", $store.pilot.certificateNumber)
                field("Emergency contact", $store.pilot.emergencyContact)
            }
            Section {
                field("1800wxBrief / Leidos username", $store.pilot.leidosUsername)
            } header: { Text("Flight Service") } footer: {
                Text("Used to fill the flight plan summary on the Route tab (pilot name, phone, home base).")
            }
            Section {
                field("Date of birth (YYYY-MM-DD)", $store.pilot.dateOfBirth)
                field("Gender", $store.pilot.gender)
                field("Citizenship", $store.pilot.citizenship)
                field("Country of residence", $store.pilot.residenceCountry)
                field("Passport number", $store.pilot.passportNumber)
                field("Passport country", $store.pilot.passportCountry)
                field("Passport expiration", $store.pilot.passportExpiration)
            } header: { Text("eAPIS (international)") } footer: {
                Text("Stored only on this iPhone, encrypted in the Keychain, and never uploaded by this app.")
            }
            Section("Notes") {
                TextEditor(text: $store.pilot.notes).frame(minHeight: 80)
            }
        }
        .navigationTitle("My pilot")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func field(_ label: String, _ v: Binding<String>, _ kb: UIKeyboardType = .default) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            TextField(label, text: v).keyboardType(kb).autocorrectionDisabled()
        }
    }
}

// MARK: - Flight plan summary

struct FlightPlanView: View {
    let option: AltitudeOption
    let magCourse: Double
    @ObservedObject private var app = AppState.shared
    @ObservedObject private var aircraft = AircraftStore.shared
    @ObservedObject private var pilot = PilotStore.shared
    @State private var copied = false

    private var text: String {
        let a = aircraft.profile, p = pilot.pilot
        let dep = app.route.first.map(NASRStore.metarID) ?? ""
        let dest = app.route.last.map(NASRStore.metarID) ?? ""
        let via = app.route.dropFirst().dropLast().map(\.id).joined(separator: " ")
        let tas = Int(a.cruiseTAS(at: option.altitude).rounded())
        let ete = RoutePlanner.hm(option.minutes).replacingOccurrences(of: ":", with: "")
        let endurance = RoutePlanner.hm(a.enduranceMinutes).replacingOccurrences(of: ":", with: "")
        return """
        Flight rules: VFR   Type of flight: G (general)
        Aircraft ID: \(a.tailNumber)   Type: \(a.typeDesignator)/L   Equipment: \(a.equipment)
        Departure: \(dep)   Destination: \(dest)
        Cruise speed: N\(String(format: "%04d", tas))   Level: A\(String(format: "%03d", Int(option.altitude / 100)))
        Route: \(via.isEmpty ? "DCT" : "DCT \(via) DCT")
        Total EET: \(String(repeating: "0", count: max(0, 4 - ete.count)) + ete)   Fuel endurance: \(String(repeating: "0", count: max(0, 4 - endurance.count)) + endurance)
        Estimated fuel: \(String(format: "%.1f", option.fuel)) gal   Magnetic course: \(String(format: "%03.0f", magCourse))°
        Aircraft color: \(a.color.isEmpty ? "—" : a.color)
        Pilot: \(p.fullName.isEmpty ? "—" : p.fullName)   Phone: \(p.phone.isEmpty ? "—" : p.phone)
        Home base: \(p.homeBase.isEmpty ? "—" : p.homeBase)   Persons on board: 
        """
    }

    var body: some View {
        List {
            Section {
                Text(text).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
            } footer: {
                Text("ICAO-style fields for filing with Leidos Flight Service (1800wxbrief.com or 1-800-WX-BRIEF). Fill in persons on board and alternates when you file.")
            }
            Section {
                Button {
                    UIPasteboard.general.string = text
                    copied = true
                } label: { Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") }
                Link(destination: URL(string: "https://www.1800wxbrief.com/Website/flightplan")!) {
                    Label("Open 1800wxBrief flight plan", systemImage: "safari")
                }
            }
        }
        .navigationTitle("Flight plan")
        .navigationBarTitleDisplayMode(.inline)
    }
}

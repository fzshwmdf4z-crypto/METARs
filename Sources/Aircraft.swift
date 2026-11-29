import SwiftUI

/// "My aircraft" performance used by the Route planner.
struct AircraftProfile: Codable, Equatable {
    var name = "N4320Y · PA-28-161 Warrior"
    var cruiseTASSeaLevel = 106.0     // kt at sea level, cruise power
    var tasGainPer1000 = 1.4          // kt gained per 1,000 ft
    var cruiseGPH = 8.5
    var climbIAS = 79.0               // kt (Vy)
    var climbFPMSeaLevel = 650.0
    var climbFPMAtCeiling = 100.0
    var climbGPH = 10.0
    var descentTAS = 115.0
    var descentFPM = 500.0
    var descentGPH = 7.0
    var ceiling = 12_500.0
    var usableFuel = 48.0             // gal
    var taxiFuel = 1.0                // gal
    var reserveMinutes = 45.0

    func cruiseTAS(at alt: Double) -> Double { cruiseTASSeaLevel + tasGainPer1000 * alt / 1000 }
    func climbTAS(at alt: Double) -> Double { climbIAS * (1 + 0.02 * alt / 1000) }

    /// Minutes to climb from h0 to h1 with climb rate falling linearly from sea level to ceiling.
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
    @Published var profile: AircraftProfile {
        didSet { if let d = try? JSONEncoder().encode(profile) { UserDefaults.standard.set(d, forKey: "aircraftProfile") } }
    }
    init() {
        if let d = UserDefaults.standard.data(forKey: "aircraftProfile"),
           let p = try? JSONDecoder().decode(AircraftProfile.self, from: d) { profile = p } else { profile = AircraftProfile() }
    }
}

struct AircraftEditor: View {
    @ObservedObject private var store = AircraftStore.shared

    var body: some View {
        Form {
            Section("Aircraft") {
                TextField("Name", text: $store.profile.name)
            }
            Section {
                num("TAS at sea level", $store.profile.cruiseTASSeaLevel, "kt")
                num("TAS gain per 1,000 ft", $store.profile.tasGainPer1000, "kt")
                num("Fuel burn", $store.profile.cruiseGPH, "gal/h")
                HStack {
                    Text("TAS at 8,000 ft").foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int(store.profile.cruiseTAS(at: 8000).rounded())) kt")
                }.font(.subheadline)
            } header: { Text("Cruise") }
            Section("Climb") {
                num("Climb speed (IAS)", $store.profile.climbIAS, "kt")
                num("Rate at sea level", $store.profile.climbFPMSeaLevel, "fpm")
                num("Rate at ceiling", $store.profile.climbFPMAtCeiling, "fpm")
                num("Fuel burn", $store.profile.climbGPH, "gal/h")
            }
            Section("Descent") {
                num("Descent speed (TAS)", $store.profile.descentTAS, "kt")
                num("Rate", $store.profile.descentFPM, "fpm")
                num("Fuel burn", $store.profile.descentGPH, "gal/h")
            }
            Section {
                num("Ceiling (highest altitude offered)", $store.profile.ceiling, "ft")
                num("Usable fuel", $store.profile.usableFuel, "gal")
                num("Taxi / run-up fuel", $store.profile.taxiFuel, "gal")
                num("Reserve", $store.profile.reserveMinutes, "min")
            } header: { Text("Limits & fuel") } footer: {
                Text("Defaults are typical PA-28-161 numbers; replace them with your POH and your own logs.")
            }
            Section {
                Button("Reset to PA-28-161 defaults", role: .destructive) { store.profile = AircraftProfile() }
            }
        }
        .navigationTitle("My aircraft")
        .navigationBarTitleDisplayMode(.inline)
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

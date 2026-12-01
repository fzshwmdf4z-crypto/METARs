import SwiftUI

@main
struct METARsApp: App {
    var body: some Scene {
        WindowGroup { RootView() }
    }
}

struct RootView: View {
    @ObservedObject private var app = AppState.shared

    var body: some View {
        TabView(selection: $app.tab) {
            ContentView()
                .tabItem { Label("Route", systemImage: "point.topleft.down.curvedto.point.bottomright.up") }
                .tag(AppState.Tab.metars)
            ChartsView()
                .tabItem { Label("Charts", systemImage: "chart.xyaxis.line") }
                .tag(AppState.Tab.charts)
            NavigationStack { MapScreen().toolbar(.hidden, for: .navigationBar) }
                .tabItem { Label("Map", systemImage: "globe.americas") }
                .tag(AppState.Tab.map)
            TerrainProfileView()
                .tabItem { Label("Terrain", systemImage: "mountain.2") }
                .tag(AppState.Tab.terrain)
            AirportsView()
                .tabItem { Label("Airports", systemImage: "doc.text.magnifyingglass") }
                .tag(AppState.Tab.airports)
        }
        .sheet(isPresented: $app.showAbout) { AboutView() }
        .onChange(of: app.tab) { t in if t == .about { app.tab = .metars; app.showAbout = true } }
        .task {
            _ = NetworkModeStore.shared   // start watching the network path
            _ = ChartDownloadStore.shared // scan saved chart tiles
            await NASRStore.shared.loadIndex()
            await DATISStore.shared.refreshIfNeeded()
            await AeroStore.shared.loadIfNeeded()
            await TPPStore.shared.load()
        }
    }
}

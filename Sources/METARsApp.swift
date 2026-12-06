import SwiftUI

/// Portrait everywhere except the Terrain tab, which can rotate to a full-screen profile.
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var landscapeAllowed = false
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.landscapeAllowed ? .allButUpsideDown : .portrait
    }
}

enum OrientationLock {
    @MainActor static func allowLandscape(_ on: Bool) {
        AppDelegate.landscapeAllowed = on
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            if !on { scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in } }
        }
    }
}

@main
struct METARsApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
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
            TrafficView()
                .tabItem { Label("Traffic", systemImage: "airplane") }
                .tag(AppState.Tab.traffic)
            TerrainProfileView()
                .tabItem { Label("Terrain", systemImage: "mountain.2") }
                .tag(AppState.Tab.terrain)
            AirportsView()
                .tabItem { Label("Airports", systemImage: "doc.text.magnifyingglass") }
                .tag(AppState.Tab.airports)
        }
        .sheet(isPresented: $app.showAbout) { AboutView() }
        .onChange(of: app.tab) { t in
            if t == .about { app.tab = .metars; app.showAbout = true }
            OrientationLock.allowLandscape(t == .terrain)
        }
        .task {
            GDL39Manager.shared.start()   // auto-connect to a GDL 39 if iOS reports one
            ExternalGPSManager.shared.start()   // and to a Bad Elf / Dual XGPS GPS
            _ = NetworkModeStore.shared   // start watching the network path
            _ = ChartDownloadStore.shared // scan saved chart tiles
            await NASRStore.shared.loadIndex()
            await DATISStore.shared.refreshIfNeeded()
            await AeroStore.shared.loadIfNeeded()
            await TPPStore.shared.load()
        }
    }
}

import SwiftUI

@main
struct METARsApp: App {
    var body: some Scene {
        WindowGroup { RootView() }
    }
}

struct RootView: View {
    var body: some View {
        TabView {
            ContentView()
                .tabItem { Label("METARs", systemImage: "airplane") }
            ChartsView()
                .tabItem { Label("Charts", systemImage: "map") }
        }
    }
}

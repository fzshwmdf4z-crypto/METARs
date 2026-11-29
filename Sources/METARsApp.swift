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
                .tabItem { Label("Charts", systemImage: "chart.xyaxis.line") }
            NavigationStack {
                WebChartView(title: "1800wxBrief Map",
                             url: URL(string: "https://www.1800wxbrief.com/Website/interactiveMap")!)
            }
            .tabItem { Label("Map", systemImage: "globe.americas") }
            AirportsView()
                .tabItem { Label("Airports", systemImage: "doc.text.magnifyingglass") }
            AboutView()
                .tabItem { Label("About", systemImage: "info.circle") }
        }
    }
}

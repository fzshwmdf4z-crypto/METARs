import SwiftUI
import MapKit

// MARK: - Chart layers (official FAA tile services, USGS topo, Apple base maps)

enum ChartLayer: String, CaseIterable, Identifiable {
    case vfr, tac, ifrLow, ifrHigh, topo, satellite, street
    var id: String { rawValue }

    var title: String {
        switch self {
        case .vfr: return "VFR"
        case .tac: return "TAC"
        case .ifrLow: return "IFR Low"
        case .ifrHigh: return "IFR High"
        case .topo: return "Topo"
        case .satellite: return "Satellite"
        case .street: return "Street"
        }
    }

    var icon: String {
        switch self {
        case .vfr: return "airplane"
        case .tac: return "scope"
        case .ifrLow: return "cloud"
        case .ifrHigh: return "cloud.fill"
        case .topo: return "mountain.2"
        case .satellite: return "globe.americas.fill"
        case .street: return "map"
        }
    }

    private static let faa = "https://tiles.arcgis.com/tiles/ssFJjBXIUyZDrSYZ/arcgis/rest/services"

    /// (URL template, highest native zoom). nil = Apple base map only.
    var tiles: (template: String, maxZ: Int)? {
        switch self {
        case .vfr: return ("\(Self.faa)/VFR_Sectional/MapServer/tile/{z}/{y}/{x}", 12)
        case .tac: return ("\(Self.faa)/VFR_Terminal/MapServer/tile/{z}/{y}/{x}", 12)
        case .ifrLow: return ("\(Self.faa)/IFR_AreaLow/MapServer/tile/{z}/{y}/{x}", 12)
        case .ifrHigh: return ("\(Self.faa)/IFR_High/MapServer/tile/{z}/{y}/{x}", 9)
        case .topo: return ("https://basemap.nationalmap.gov/arcgis/rest/services/USGSTopo/MapServer/tile/{z}/{y}/{x}", 16)
        case .satellite, .street: return nil
        }
    }
}

/// Tile overlay that keeps showing charts past the service's last zoom level by enlarging parent tiles.
final class ChartTileOverlay: MKTileOverlay {
    let template: String
    let nativeMaxZ: Int

    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 30 << 20, diskCapacity: 300 << 20)
        config.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: config)
    }()

    init(template: String, maxZ: Int) {
        self.template = template
        self.nativeMaxZ = maxZ
        super.init(urlTemplate: nil)
        minimumZ = 0
        maximumZ = 19
    }

    override func url(forTilePath path: MKTileOverlayPath) -> URL {
        URL(string: template
            .replacingOccurrences(of: "{z}", with: "\(path.z)")
            .replacingOccurrences(of: "{x}", with: "\(path.x)")
            .replacingOccurrences(of: "{y}", with: "\(path.y)"))!
    }

    override func loadTile(at path: MKTileOverlayPath, result: @escaping (Data?, Error?) -> Void) {
        guard path.z > nativeMaxZ else {
            Self.session.dataTask(with: url(forTilePath: path)) { data, resp, err in
                let ok = (resp as? HTTPURLResponse)?.statusCode == 200
                result(ok ? data : nil, err)
            }.resume()
            return
        }
        let dz = path.z - nativeMaxZ
        let scale = 1 << dz
        var parent = path
        parent.z = nativeMaxZ
        parent.x = path.x / scale
        parent.y = path.y / scale
        let subX = path.x % scale, subY = path.y % scale
        Self.session.dataTask(with: url(forTilePath: parent)) { data, resp, err in
            guard (resp as? HTTPURLResponse)?.statusCode == 200, let data,
                  let image = UIImage(data: data)?.cgImage else { result(nil, err); return }
            let w = CGFloat(image.width) / CGFloat(scale)
            let h = CGFloat(image.height) / CGFloat(scale)
            guard let piece = image.cropping(to: CGRect(x: CGFloat(subX) * w, y: CGFloat(subY) * h, width: w, height: h)) else {
                result(nil, nil); return
            }
            let size = CGSize(width: 256, height: 256)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let out = UIGraphicsImageRenderer(size: size, format: format).pngData { ctx in
                ctx.cgContext.interpolationQuality = .medium
                UIImage(cgImage: piece).draw(in: CGRect(origin: .zero, size: size))
            }
            result(out, nil)
        }.resume()
    }
}

final class RadarOverlay: MKTileOverlay {}

final class AirportAnnotation: MKPointAnnotation {
    let entry: NASRIndexEntry
    let role: String
    init(entry: NASRIndexEntry, role: String) {
        self.entry = entry
        self.role = role
        super.init()
        coordinate = CLLocationCoordinate2D(latitude: entry.lat ?? 0, longitude: entry.lon ?? 0)
        title = entry.icao.isEmpty ? entry.id : entry.icao
        subtitle = entry.name.capitalized
    }
}

// MARK: - MKMapView wrapper

struct AviationMapView: UIViewRepresentable {
    var layer: ChartLayer
    var radar: Bool
    var showUser: Bool
    var focus: NASRIndexEntry?
    var route: [NASRIndexEntry]
    var focusToken: Int
    var userToken: Int
    var onSelect: (NASRIndexEntry) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSelect: onSelect) }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsCompass = true
        map.showsScale = true
        map.pointOfInterestFilter = .excludingAll
        map.setRegion(MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 42.9, longitude: -73.9),
                                         span: MKCoordinateSpan(latitudeDelta: 2.5, longitudeDelta: 2.5)),
                      animated: false)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let c = context.coordinator
        c.onSelect = onSelect

        if c.layer != layer {
            c.layer = layer
            map.removeOverlays(map.overlays.filter { $0 is ChartTileOverlay })
            map.preferredConfiguration = layer == .satellite ? MKHybridMapConfiguration() : MKStandardMapConfiguration()
            if let t = layer.tiles {
                let overlay = ChartTileOverlay(template: t.template, maxZ: t.maxZ)
                map.insertOverlay(overlay, at: 0, level: .aboveLabels)
            }
        }

        if c.radar != radar {
            c.radar = radar
            map.removeOverlays(map.overlays.filter { $0 is RadarOverlay })
            if radar {
                let r = RadarOverlay(urlTemplate: "https://mesonet.agron.iastate.edu/cache/tile.py/1.0.0/nexrad-n0q-900913/{z}/{x}/{y}.png")
                r.maximumZ = 12
                map.addOverlay(r, level: .aboveLabels)
            }
        }

        if map.showsUserLocation != showUser { map.showsUserLocation = showUser }

        // Airports and route
        let ids = ([focus].compactMap { $0 } + route).map(\.id)
        if c.annotationIDs != ids {
            c.annotationIDs = ids
            map.removeAnnotations(map.annotations.filter { $0 is AirportAnnotation })
            map.removeOverlays(map.overlays.filter { $0 is MKPolyline })
            var seen = Set<String>()
            for (i, e) in route.enumerated() where e.lat != nil && seen.insert(e.id).inserted {
                map.addAnnotation(AirportAnnotation(entry: e, role: i == 0 ? "dep" : (i == route.count - 1 ? "arr" : "via")))
            }
            if let f = focus, f.lat != nil, seen.insert(f.id).inserted {
                map.addAnnotation(AirportAnnotation(entry: f, role: "focus"))
            }
            let coords = route.compactMap { e -> CLLocationCoordinate2D? in
                guard let la = e.lat, let lo = e.lon else { return nil }
                return CLLocationCoordinate2D(latitude: la, longitude: lo)
            }
            if coords.count >= 2 {
                map.addOverlay(MKGeodesicPolyline(coordinates: coords, count: coords.count), level: .aboveLabels)
            }
        }

        if c.focusToken != focusToken {
            c.focusToken = focusToken
            if let line = map.overlays.first(where: { $0 is MKPolyline }) {
                map.setVisibleMapRect(line.boundingMapRect, edgePadding: UIEdgeInsets(top: 80, left: 50, bottom: 80, right: 200), animated: true)
            } else if let f = focus, let la = f.lat, let lo = f.lon {
                map.setRegion(MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: la, longitude: lo),
                                                 span: MKCoordinateSpan(latitudeDelta: 0.35, longitudeDelta: 0.35)), animated: true)
            }
        }

        if c.userToken != userToken {
            c.userToken = userToken
            if let loc = map.userLocation.location?.coordinate ?? LocationTracker.shared.location?.coordinate {
                map.setRegion(MKCoordinateRegion(center: loc, span: MKCoordinateSpan(latitudeDelta: 0.35, longitudeDelta: 0.35)), animated: true)
            }
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var onSelect: (NASRIndexEntry) -> Void
        var layer: ChartLayer?
        var radar = false
        var annotationIDs: [String] = []
        var focusToken = -1
        var userToken = 0

        init(onSelect: @escaping (NASRIndexEntry) -> Void) { self.onSelect = onSelect }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let tiles = overlay as? MKTileOverlay {
                let r = MKTileOverlayRenderer(tileOverlay: tiles)
                r.alpha = overlay is RadarOverlay ? 0.6 : 1
                return r
            }
            if let line = overlay as? MKPolyline {
                let r = MKPolylineRenderer(polyline: line)
                r.strokeColor = UIColor.systemPink
                r.lineWidth = 4
                return r
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            guard let a = annotation as? AirportAnnotation else { return nil }
            let v = mapView.dequeueReusableAnnotationView(withIdentifier: "apt") as? MKMarkerAnnotationView
                ?? MKMarkerAnnotationView(annotation: a, reuseIdentifier: "apt")
            v.annotation = a
            v.canShowCallout = true
            v.glyphText = a.entry.id
            v.markerTintColor = a.role == "dep" ? .systemGreen : a.role == "arr" ? .systemRed : .systemBlue
            v.rightCalloutAccessoryView = UIButton(type: .detailDisclosure)
            v.displayPriority = .required
            return v
        }

        func mapView(_ mapView: MKMapView, annotationView view: MKAnnotationView, calloutAccessoryControlTapped control: UIControl) {
            if let a = view.annotation as? AirportAnnotation { onSelect(a.entry) }
        }
    }
}

// MARK: - Map screen with collapsible side panel

struct MapScreen: View {
    @ObservedObject private var app = AppState.shared
    @ObservedObject private var nasr = NASRStore.shared
    @ObservedObject private var tpp = TPPStore.shared
    @ObservedObject private var tracker = LocationTracker.shared
    @AppStorage("mapLayer") private var layerRaw = ChartLayer.vfr.rawValue
    @AppStorage("mapRadar") private var radar = false
    @AppStorage("mapShowUser") private var showUser = false
    @State private var panelOpen = true
    @State private var query = ""
    @State private var message: String?
    @State private var userToken = 0
    @State private var selected: NASRIndexEntry?
    @State private var showWeb = false

    private var layer: ChartLayer { ChartLayer(rawValue: layerRaw) ?? .vfr }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            AviationMapView(layer: layer, radar: radar, showUser: showUser,
                            focus: app.focus, route: app.route,
                            focusToken: app.mapFocusToken, userToken: userToken,
                            onSelect: { selected = $0 })
                .ignoresSafeArea(edges: .top)

            panel
                .padding(.top, 8)
                .padding(.trailing, 8)
        }
        .overlay(alignment: .bottomLeading) {
            Text(layer.tiles != nil && layer != .topo ? "Charts: FAA AIS" : layer == .topo ? "Topo: USGS" : "")
                .font(.caption2)
                .padding(4)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 4))
                .padding(6)
                .opacity(layer.tiles == nil ? 0 : 1)
        }
        .sheet(item: $selected) { entry in
            NavigationStack {
                AirportInfoView(entry: entry, nasr: nasr, tpp: tpp)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Done") { selected = nil } }
                    }
            }
        }
        .sheet(isPresented: $showWeb) {
            NavigationStack {
                WebChartView(title: "1800wxBrief", url: URL(string: "https://www.1800wxbrief.com/Website/interactiveMap")!)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Done") { showWeb = false } }
                    }
            }
        }
        .onAppear { if showUser { tracker.start() } }
        .onDisappear { if showUser { tracker.stop() } }
    }

    private var panel: some View {
        VStack(alignment: .trailing, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { panelOpen.toggle() }
            } label: {
                Image(systemName: panelOpen ? "chevron.right" : "slider.horizontal.3")
                    .font(.headline)
                    .frame(width: 44, height: 44)
                    .background(.regularMaterial, in: Circle())
            }

            if panelOpen {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Airport", text: $query)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .submitLabel(.go)
                            .onSubmit(goToAirport)
                    }
                    .padding(8)
                    .background(Color(.systemBackground).opacity(0.8), in: RoundedRectangle(cornerRadius: 8))
                    if let message { Text(message).font(.caption2).foregroundStyle(.red) }

                    Text("CHART").font(.caption2.bold()).foregroundStyle(.secondary)
                    ForEach(ChartLayer.allCases) { l in
                        Button { layerRaw = l.rawValue } label: {
                            Label(l.title, systemImage: l.icon)
                                .font(.subheadline)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 6).padding(.horizontal, 8)
                                .background(layer == l ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                                .foregroundStyle(layer == l ? .white : .primary)
                        }
                    }

                    Text("SHOW").font(.caption2.bold()).foregroundStyle(.secondary)
                    Toggle(isOn: $radar) { Label("Radar", systemImage: "cloud.rain") }
                        .font(.subheadline)
                    Toggle(isOn: Binding(get: { showUser }, set: { v in
                        showUser = v
                        if v { tracker.start(); userToken += 1 } else { tracker.stop() }
                    })) { Label("My position", systemImage: "location") }
                        .font(.subheadline)
                    if showUser {
                        Button { userToken += 1 } label: { Label("Center on me", systemImage: "location.viewfinder") }
                            .font(.subheadline)
                    }

                    if app.route.count >= 2 {
                        Divider()
                        Text("ROUTE").font(.caption2.bold()).foregroundStyle(.secondary)
                        Text(app.route.map(\.id).joined(separator: " → ")).font(.subheadline.monospaced())
                        Text(RouteMath.summary(app.route)).font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button("Fit") { app.mapFocusToken += 1 }
                            Spacer()
                            Button("Clear", role: .destructive) { app.route = [] }
                        }
                        .font(.subheadline)
                    } else if let f = app.focus {
                        Divider()
                        Button { selected = f } label: {
                            Label("\(f.id) info", systemImage: "info.circle")
                        }
                        .font(.subheadline)
                    }

                    Divider()
                    Button { showWeb = true } label: { Label("1800wxBrief", systemImage: "safari") }
                        .font(.subheadline)
                }
                .padding(10)
                .frame(width: 170)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
    }

    private func goToAirport() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        if let e = nasr.resolve(q) ?? nasr.search(q).first {
            message = nil
            query = ""
            app.setFocus(e)
            app.mapFocusToken += 1
        } else {
            message = nasr.index.isEmpty ? "Airport database still loading." : "No airport \"\(q.uppercased())\"."
        }
    }
}

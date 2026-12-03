//
//  IncidentMap.swift
//  MercyDrones — live incident map
//
//  Everything map-related lives here: where the map opens, the live drone
//  markers built from the fleet, the in-page map card and the full-screen map.
//  Nothing is pre-placed: drones appear once the fleet link reports their
//  positions (FleetFeed.swift), and everything else is pinned or drawn by
//  responders. The map itself is the Google Maps SDK so the same map works
//  once the app is brought over to Android.
//
//  Responders drop category pins and draw boundaries on the full-screen map.
//  That data, its storage and its sync hook live in MapAnnotations.swift.
//
//  Staying inside Google's free tier:
//  - Map loads through the native mobile SDK (iOS/Android) are unlimited and
//    free. Only the SDK is used here — no Directions, Geocoding, Places, Static
//    Maps or Street View calls, which are the metered ones.
//  - Directions open Google Maps through a plain Maps URL, which needs no key
//    and is not billed.
//  - Without an API key (or in SwiftUI previews, or before the GoogleMaps
//    package is added) the map falls back to an offline drawing that makes no
//    network calls at all.
//
//  Shared styling (Theme, Card, ActionLabel, LegendItem, MapGrid) comes from UI.swift.
//

import SwiftUI
import CoreLocation
#if canImport(GoogleMaps)
import GoogleMaps
#endif

// MARK: - Geometry

/// Plain latitude/longitude pair. Kept free of MapKit and CoreLocation types so
/// the incident data can be shared with the Android build.
struct GeoPoint: Equatable, Codable {
    let latitude: Double
    let longitude: Double
}

/// Distances, areas and the flat projection used by the offline map. There is
/// no fixed incident site: everything is measured around the point that
/// matters (the responder, the incident, or the shape itself).
enum MapGeometry {
    /// Roughly how much ground the default view covers, edge to edge.
    static let spanMeters = 900.0
    /// Google zoom level that shows about `spanMeters` across a phone-width map.
    static let zoom: Float = 15.8

    private static let metersPerDegree = 111_320.0
    private static let earthRadiusM = 6_371_008.8

    /// Ground area inside a boundary, in square meters. Flat projection around
    /// the shape's own center, which is accurate at incident scale anywhere.
    static func area(of points: [GeoPoint]) -> Double {
        guard points.count >= 3 else { return 0 }
        let origin = centroid(of: points)
        // A spanMeters-wide canvas makes one point equal one meter.
        let canvas = CGSize(width: spanMeters, height: spanMeters)
        let flat = points.map { project($0, around: origin, into: canvas) }
        let doubled = zip(flat, flat.dropFirst() + flat.prefix(1))
            .reduce(0.0) { $0 + Double($1.0.x * $1.1.y - $1.1.x * $1.0.y) }
        return abs(doubled) / 2
    }

    /// Average of the corners: good enough to label or measure a shape a few km across.
    static func centroid(of points: [GeoPoint]) -> GeoPoint {
        guard !points.isEmpty else { return GeoPoint(latitude: 0, longitude: 0) }
        let n = Double(points.count)
        return GeoPoint(latitude: points.reduce(0) { $0 + $1.latitude } / n,
                        longitude: points.reduce(0) { $0 + $1.longitude } / n)
    }

    /// Great-circle distance in meters.
    static func distance(_ a: GeoPoint, _ b: GeoPoint) -> Double {
        let lat1 = a.latitude * .pi / 180, lat2 = b.latitude * .pi / 180
        let dLat = lat2 - lat1, dLon = (b.longitude - a.longitude) * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * earthRadiusM * asin(min(1, sqrt(h)))
    }

    /// A circle as a polygon, for "500 m around me" search areas.
    static func circle(around center: GeoPoint, radiusM: Double, sides: Int = 24) -> [GeoPoint] {
        (0..<sides).map { i in
            let angle = Double(i) / Double(sides) * 2 * .pi
            let dLat = radiusM * cos(angle) / metersPerDegree
            let dLon = radiusM * sin(angle) / (metersPerDegree * cos(center.latitude * .pi / 180))
            return GeoPoint(latitude: center.latitude + dLat, longitude: center.longitude + dLon)
        }
    }

    /// Flat projection around `origin`, used by the offline map.
    static func project(_ point: GeoPoint, around origin: GeoPoint, into size: CGSize) -> CGPoint {
        let dx = (point.longitude - origin.longitude) * metersPerDegree * cos(origin.latitude * .pi / 180)
        let dy = (point.latitude - origin.latitude) * metersPerDegree
        let scale = min(size.width, size.height) / spanMeters
        return CGPoint(x: size.width / 2 + dx * scale, y: size.height / 2 - dy * scale)
    }

    /// Inverse of `project`, for taps on the offline map.
    static func unproject(_ point: CGPoint, around origin: GeoPoint, from size: CGSize) -> GeoPoint {
        let scale = min(size.width, size.height) / spanMeters
        let dx = (point.x - size.width / 2) / scale
        let dy = (size.height / 2 - point.y) / scale
        return GeoPoint(latitude: origin.latitude + dy / metersPerDegree,
                        longitude: origin.longitude + dx / (metersPerDegree * cos(origin.latitude * .pi / 180)))
    }

    /// "1.2 mi²" for large areas, "3.4 ac" for small ones.
    static func areaText(squareMeters: Double) -> String {
        guard squareMeters > 0 else { return "—" }
        let squareMiles = squareMeters / 2_589_988
        return squareMiles >= 0.1
            ? String(format: "%.1f mi²", squareMiles)
            : String(format: "%.1f ac", squareMeters / 4_046.86)
    }

    /// "350 m" or "2.4 km".
    static func distanceText(meters: Double) -> String {
        meters < 1000 ? "\(Int(meters.rounded())) m" : String(format: "%.1f km", meters / 1000)
    }
}

/// A person the drone camera flagged. The Victims view shows sample ones until
/// a drone with a camera is connected; they aren't put on the map.
struct Detection: Identifiable {
    let id: Int
    let title: String
    let confidence: Double

    static let samples = [
        Detection(id: 1, title: "Victim 01 · behind rubble", confidence: 0.94),
        Detection(id: 2, title: "Victim 02 · street level", confidence: 0.71),
        Detection(id: 3, title: "Possible · near vehicle", confidence: 0.51)
    ]
}

struct IncidentMarker: Identifiable {
    enum Kind: Equatable { case drone, hoveringDrone, hazard(PinCategory) }

    let id: String
    let kind: Kind
    let coordinate: GeoPoint
    let title: String
    let detail: String
    var shortName: String? = nil

    /// Short name drawn on the map, e.g. "Victim 01" instead of the full title.
    var label: String { shortName ?? title.components(separatedBy: " · ").first ?? title }

    /// Set for pins a responder dropped by hand.
    var category: PinCategory? {
        if case .hazard(let category) = kind { return category }
        return nil
    }

    var icon: String {
        switch kind {
        case .drone:         return "airplane"
        case .hoveringDrone: return "pause.fill"
        case .hazard:        return "mappin"
        }
    }

    var color: Color {
        switch kind {
        case .drone, .hoveringDrone: return Theme.blue
        case .hazard(let category):  return category.color
        }
    }

    /// Google Maps link for driving directions. Opens the Google Maps app when
    /// installed (iOS and Android), otherwise the browser. No key, no billing.
    var directionsURL: URL? {
        var components = URLComponents(string: "https://www.google.com/maps/dir/")
        components?.queryItems = [
            URLQueryItem(name: "api", value: "1"),
            URLQueryItem(name: "destination", value: "\(coordinate.latitude),\(coordinate.longitude)"),
            URLQueryItem(name: "travelmode", value: "driving")
        ]
        return components?.url
    }
}

extension PrototypeStore {
    /// Live drones that have reported a position. Built on demand so renamed
    /// callsigns show up on the map.
    var incidentMarkers: [IncidentMarker] {
        drones.compactMap { drone -> IncidentMarker? in
            guard let position = drone.position else { return nil }
            return IncidentMarker(id: drone.id,
                                  kind: drone.status == .hovering ? .hoveringDrone : .drone,
                                  coordinate: position,
                                  title: drone.name,
                                  detail: "\(drone.id) · \(drone.status.rawValue)\(drone.battery.map { " · batt \($0)%" } ?? "")")
        }
    }
}

enum MapLayer: String, CaseIterable, Identifiable {
    case standard = "Map"
    case satellite = "Satellite"
    case hybrid = "Hybrid"
    var id: Self { self }
}

/// A request to move the map. Every request made with `to(_:)` is unique, so
/// tapping "Recenter" again still works after the responder has panned away.
struct MapFocus: Equatable {
    enum Target: Equatable {
        /// The map's origin: the active incident, else the responder.
        case home
        case userLocation
        /// Zoom so all of these points are on screen (a mission's search area).
        case fit([GeoPoint])
    }

    let target: Target
    private let id = UUID()

    private init(_ target: Target) { self.target = target }

    /// Where the map starts.
    static let initial = MapFocus(.home)
    static func to(_ target: Target) -> MapFocus { MapFocus(target) }
}

// MARK: - Google Maps setup

enum GoogleMapsConfig {
    /// Comes from Info.plist (`GMSApiKey`), which is filled from
    /// GOOGLE_MAPS_API_KEY in the gitignored Secrets.xcconfig.
    static let apiKey: String? = {
        let key = (Bundle.main.object(forInfoDictionaryKey: "GMSApiKey") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let key, !key.isEmpty, !key.hasPrefix("$(") else { return nil }
        return key
    }()

    /// True once the SDK has a key. Evaluated once, on first use.
    static let isAvailable: Bool = {
        #if canImport(GoogleMaps)
        let inPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
        guard let apiKey, !inPreview else { return false }
        return GMSServices.provideAPIKey(apiKey)
        #else
        return false
        #endif
    }()

    /// Call once at launch, before any map is shown.
    static func configure() { _ = isAvailable }
}

// MARK: - Map

/// The map itself, shared by the in-page card, the full-screen view and
/// mission setup. It opens at the active incident, else where the responder
/// is. With location access off it is grayed out instead: there is no
/// made-up default place.
struct IncidentMap: View {
    let markers: [IncidentMarker]
    var boundaries: [IncidentBoundary] = []
    /// Corners of a boundary still being drawn.
    var draftBoundary: [GeoPoint] = []
    let layer: MapLayer
    @Binding var focus: MapFocus
    @Binding var selection: String?
    var interactive = true
    /// When set, every tap (markers included) reports its coordinate here
    /// instead of selecting. Used while dropping a pin or drawing a boundary.
    var onMapTap: ((GeoPoint) -> Void)? = nil

    @EnvironmentObject private var location: LocationService
    @EnvironmentObject private var incidents: IncidentStore

    /// Where the camera starts and "Recenter" goes: the active incident, else the responder.
    private var origin: GeoPoint? { incidents.active?.origin ?? location.current }

    var body: some View {
        if location.access != .allowed {
            MapUnavailableView(access: location.access, compact: !interactive)
        } else if let origin {
            map(origin: origin)
        } else {
            MapUnavailableView(access: .allowed, compact: !interactive)
        }
    }

    @ViewBuilder private func map(origin: GeoPoint) -> some View {
        #if canImport(GoogleMaps)
        if GoogleMapsConfig.isAvailable {
            GoogleIncidentMap(markers: markers, boundaries: boundaries, draftBoundary: draftBoundary,
                              origin: origin, layer: layer, focus: $focus, selection: $selection,
                              interactive: interactive, onMapTap: onMapTap)
        } else {
            offlineMap(origin: origin)
        }
        #else
        offlineMap(origin: origin)
        #endif
    }

    private func offlineMap(origin: GeoPoint) -> some View {
        OfflineIncidentMap(markers: markers, boundaries: boundaries, draftBoundary: draftBoundary,
                           origin: origin, selection: $selection, interactive: interactive, onMapTap: onMapTap)
    }
}

#if canImport(GoogleMaps)
private extension GeoPoint {
    init(_ coordinate: CLLocationCoordinate2D) {
        self.init(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }

    var clCoordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
}

private extension MapLayer {
    var mapType: GMSMapViewType {
        switch self {
        case .standard:  return .normal
        case .satellite: return .satellite
        case .hybrid:    return .hybrid
        }
    }
}

/// GMSMapView wrapped for SwiftUI.
private struct GoogleIncidentMap: UIViewRepresentable {
    let markers: [IncidentMarker]
    let boundaries: [IncidentBoundary]
    let draftBoundary: [GeoPoint]
    let origin: GeoPoint
    let layer: MapLayer
    @Binding var focus: MapFocus
    @Binding var selection: String?
    let interactive: Bool
    let onMapTap: ((GeoPoint) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    func makeUIView(context: Context) -> GMSMapView {
        let options = GMSMapViewOptions()
        options.camera = GMSCameraPosition(target: origin.clCoordinate, zoom: MapGeometry.zoom)
        let map = GMSMapView(options: options)
        map.delegate = context.coordinator
        map.isMyLocationEnabled = interactive
        map.settings.setAllGesturesEnabled(interactive)
        map.settings.consumesGesturesInView = interactive
        map.settings.compassButton = interactive
        context.coordinator.appliedFocus = focus
        context.coordinator.appliedOrigin = origin
        // A non-interactive card opened straight onto a mission area still frames it.
        if case .fit = focus.target { map.moveCamera(update(for: focus.target, on: map)) }
        return map
    }

    func updateUIView(_ map: GMSMapView, context: Context) {
        let coordinator = context.coordinator
        coordinator.selection = $selection
        coordinator.onMapTap = onMapTap
        if map.mapType != layer.mapType { map.mapType = layer.mapType }
        coordinator.sync(markers, selected: selection, on: map)
        coordinator.syncBoundaries(boundaries, selected: selection, on: map)
        coordinator.syncDraft(draftBoundary, on: map)

        if focus != coordinator.appliedFocus {
            coordinator.appliedFocus = focus
            map.animate(with: update(for: focus.target, on: map))
        } else if origin != coordinator.appliedOrigin, focus.target == .home, !interactive {
            // The in-page card follows its origin (e.g. once an incident is declared);
            // the full-screen map never jumps while a responder is using it.
            map.animate(with: update(for: .home, on: map))
        }
        coordinator.appliedOrigin = origin
    }

    private func update(for target: MapFocus.Target, on map: GMSMapView) -> GMSCameraUpdate {
        switch target {
        case .userLocation:
            if let here = map.myLocation?.coordinate {
                return .setCamera(GMSCameraPosition(target: here, zoom: max(map.camera.zoom, MapGeometry.zoom)))
            }
            return .setCamera(GMSCameraPosition(target: origin.clCoordinate, zoom: MapGeometry.zoom))
        case .fit(let points) where points.count >= 2:
            var bounds = GMSCoordinateBounds()
            for point in points { bounds = bounds.includingCoordinate(point.clCoordinate) }
            return .fit(bounds, withPadding: 48)
        default:
            return .setCamera(GMSCameraPosition(target: origin.clCoordinate, zoom: MapGeometry.zoom))
        }
    }

    final class Coordinator: NSObject, GMSMapViewDelegate {
        var selection: Binding<String?>
        var appliedFocus: MapFocus?
        var appliedOrigin: GeoPoint?
        var onMapTap: ((GeoPoint) -> Void)?
        private var pins: [String: GMSMarker] = [:]
        private var pinState: [String: String] = [:]
        private var shapes: [UUID: GMSPolygon] = [:]
        private var shapeState: [UUID: String] = [:]
        private var draftLine: GMSPolyline?
        private var draftCorners: [GMSMarker] = []
        private var appliedDraft: [GeoPoint] = []

        init(selection: Binding<String?>) { self.selection = selection }

        /// Adds, moves and removes pins so they match `markers`.
        func sync(_ markers: [IncidentMarker], selected: String?, on map: GMSMapView) {
            let ids = Set(markers.map(\.id))
            for (id, pin) in pins where !ids.contains(id) {
                pin.map = nil
                pins[id] = nil
                pinState[id] = nil
            }

            for marker in markers {
                let pin = pins[marker.id] ?? GMSMarker()
                pin.position = marker.coordinate.clCoordinate
                pin.userData = marker.id
                pin.title = marker.title
                pin.snippet = marker.detail
                pin.accessibilityLabel = "\(marker.title), \(marker.detail)"

                // Only redraw the image when its label, kind or selection changed.
                let isSelected = marker.id == selected
                let state = "\(marker.label)|\(marker.kind)|\(isSelected)"
                if pinState[marker.id] != state {
                    let (image, anchor) = PinImage.render(marker, selected: isSelected)
                    pin.icon = image
                    pin.groundAnchor = anchor
                    pin.zIndex = isSelected ? 3 : 2
                    pinState[marker.id] = state
                }

                if pin.map == nil { pin.map = map }
                pins[marker.id] = pin
            }
        }

        /// Adds, reshapes and removes boundary polygons so they match `boundaries`.
        func syncBoundaries(_ boundaries: [IncidentBoundary], selected: String?, on map: GMSMapView) {
            let ids = Set(boundaries.map(\.id))
            for (id, shape) in shapes where !ids.contains(id) {
                shape.map = nil
                shapes[id] = nil
                shapeState[id] = nil
            }

            let tappable = onMapTap == nil
            for boundary in boundaries {
                let shape = shapes[boundary.id] ?? GMSPolygon()
                let isSelected = boundary.selectionID == selected
                let state = "\(boundary)|\(isSelected)|\(tappable)"
                if shapeState[boundary.id] != state {
                    let path = GMSMutablePath()
                    boundary.points.forEach { path.add($0.clCoordinate) }
                    let color = UIColor(boundary.color)
                    shape.path = path
                    shape.fillColor = color.withAlphaComponent(0.25)
                    shape.strokeColor = color
                    shape.strokeWidth = isSelected ? 4 : 2
                    shape.title = boundary.name
                    shape.userData = boundary.selectionID
                    // While pinning or drawing, taps on a boundary go to the map instead.
                    shape.isTappable = tappable
                    shape.zIndex = 1
                    shapeState[boundary.id] = state
                }

                if shape.map == nil { shape.map = map }
                shapes[boundary.id] = shape
            }
        }

        /// Redraws the outline and corner dots of the boundary being drawn.
        func syncDraft(_ points: [GeoPoint], on map: GMSMapView) {
            guard points != appliedDraft else { return }
            appliedDraft = points
            draftLine?.map = nil
            draftLine = nil
            draftCorners.forEach { $0.map = nil }
            draftCorners = []
            guard !points.isEmpty else { return }

            let path = GMSMutablePath()
            points.forEach { path.add($0.clCoordinate) }
            if points.count >= 3, let first = points.first { path.add(first.clCoordinate) }
            let line = GMSPolyline(path: path)
            line.strokeWidth = 3
            line.strokeColor = UIColor(Theme.blue)
            line.zIndex = 4
            line.map = map
            draftLine = line

            draftCorners = points.map { point in
                let corner = GMSMarker(position: point.clCoordinate)
                corner.icon = PinImage.corner
                corner.groundAnchor = CGPoint(x: 0.5, y: 0.5)
                corner.isTappable = false
                corner.zIndex = 5
                corner.map = map
                return corner
            }
        }

        func mapView(_ mapView: GMSMapView, didTap marker: GMSMarker) -> Bool {
            if let onMapTap {
                onMapTap(GeoPoint(marker.position))
            } else {
                selection.wrappedValue = marker.userData as? String
            }
            return true  // We show MarkerDetailCard instead of Google's info window.
        }

        func mapView(_ mapView: GMSMapView, didTap overlay: GMSOverlay) {
            selection.wrappedValue = overlay.userData as? String
        }

        func mapView(_ mapView: GMSMapView, didTapAt coordinate: CLLocationCoordinate2D) {
            if let onMapTap {
                onMapTap(GeoPoint(coordinate))
            } else {
                selection.wrappedValue = nil
            }
        }
    }
}

/// Draws a round pin with an SF Symbol and the marker's short name under it,
/// so Google pins look like the legend. Responder pins use their category logo
/// and get a pointer under the badge.
private enum PinImage {
    static func render(_ marker: IncidentMarker, selected: Bool) -> (UIImage, CGPoint) {
        let circleSize: CGFloat = selected ? 40 : 32
        let tail: CGFloat = marker.category == nil ? 0 : 8
        let font = UIFont.systemFont(ofSize: 11, weight: .semibold)
        let label = NSAttributedString(string: marker.label, attributes: [
            .font: font,
            .foregroundColor: UIColor(Theme.textPrimary)
        ])
        let labelSize = label.size()
        let capsule = CGSize(width: labelSize.width + 10, height: labelSize.height + 4)
        let size = CGSize(width: max(circleSize, capsule.width), height: circleSize + tail + 3 + capsule.height)

        let image = UIGraphicsImageRenderer(size: size).image { _ in
            let circle = CGRect(x: (size.width - circleSize) / 2, y: 0, width: circleSize, height: circleSize)

            if let category = marker.category {
                let pointer = UIBezierPath()
                pointer.move(to: CGPoint(x: circle.midX - circleSize * 0.25, y: circle.maxY - circleSize * 0.2))
                pointer.addLine(to: CGPoint(x: circle.midX, y: circle.maxY + tail))
                pointer.addLine(to: CGPoint(x: circle.midX + circleSize * 0.25, y: circle.maxY - circleSize * 0.2))
                pointer.close()
                UIColor.white.setFill()
                pointer.fill()
                HazardLogo.draw(category, in: circle)
            } else {
                UIColor.white.setFill()
                UIBezierPath(ovalIn: circle).fill()
                UIColor(marker.color).setFill()
                UIBezierPath(ovalIn: circle.insetBy(dx: 2.5, dy: 2.5)).fill()

                let config = UIImage.SymbolConfiguration(pointSize: circleSize * 0.4, weight: .bold)
                if let symbol = UIImage(systemName: marker.icon, withConfiguration: config)?
                    .withTintColor(.white, renderingMode: .alwaysOriginal) {
                    symbol.draw(at: CGPoint(x: circle.midX - symbol.size.width / 2,
                                            y: circle.midY - symbol.size.height / 2))
                }
            }

            let pill = CGRect(x: (size.width - capsule.width) / 2, y: circleSize + tail + 3,
                              width: capsule.width, height: capsule.height)
            UIColor(Theme.surface).withAlphaComponent(0.9).setFill()
            UIBezierPath(roundedRect: pill, cornerRadius: pill.height / 2).fill()
            label.draw(at: CGPoint(x: pill.minX + 5, y: pill.minY + 2))
        }

        // Anchor on the circle's centre (or the pointer's tip) so the pin sits on the coordinate.
        let anchorY = marker.category == nil ? circleSize / 2 : circleSize + tail
        return (image, CGPoint(x: 0.5, y: anchorY / size.height))
    }

    /// Dot marking a corner of the boundary being drawn.
    static let corner: UIImage = {
        let rect = CGRect(x: 0, y: 0, width: 16, height: 16)
        return UIGraphicsImageRenderer(size: rect.size).image { _ in
            UIColor(Theme.blue).setFill()
            UIBezierPath(ovalIn: rect).fill()
            UIColor.white.setFill()
            UIBezierPath(ovalIn: rect.insetBy(dx: 4, dy: 4)).fill()
        }
    }()
}
#endif

/// Network-free stand-in used when there's no Google Maps key (and in
/// previews). Same pins, boundaries and selection, drawn on the placeholder grid.
private struct OfflineIncidentMap: View {
    let markers: [IncidentMarker]
    let boundaries: [IncidentBoundary]
    let draftBoundary: [GeoPoint]
    let origin: GeoPoint
    @Binding var selection: String?
    let interactive: Bool
    let onMapTap: ((GeoPoint) -> Void)?

    private func project(_ point: GeoPoint, _ size: CGSize) -> CGPoint {
        MapGeometry.project(point, around: origin, into: size)
    }

    var body: some View {
        GeometryReader { geo in
            // While pinning or drawing, taps fall through to the map underneath.
            let selectable = onMapTap == nil
            ZStack {
                Theme.surfaceAlt
                    .onTapGesture(coordinateSpace: .local) { location in
                        if let onMapTap {
                            if interactive { onMapTap(MapGeometry.unproject(location, around: origin, from: geo.size)) }
                        } else {
                            selection = nil
                        }
                    }
                MapGrid().stroke(Theme.border, lineWidth: 0.6)
                    .allowsHitTesting(false)

                ForEach(boundaries) { boundary in
                    let shape = PolygonShape(points: boundary.points.map { project($0, geo.size) })
                    let isSelected = boundary.selectionID == selection
                    shape.fill(boundary.color.opacity(0.25))
                        .overlay(shape.stroke(boundary.color, lineWidth: isSelected ? 4 : 2))
                        .contentShape(shape)
                        .onTapGesture { if interactive { selection = boundary.selectionID } }
                        .allowsHitTesting(selectable)
                        .accessibilityLabel("\(boundary.name) boundary")
                        .accessibilityAddTraits(.isButton)
                }

                if !draftBoundary.isEmpty {
                    let corners = draftBoundary.map { project($0, geo.size) }
                    PolygonShape(points: corners, closed: corners.count >= 3)
                        .stroke(Theme.blue, style: StrokeStyle(lineWidth: 2.5, dash: [6, 4]))
                        .allowsHitTesting(false)
                    ForEach(corners.indices, id: \.self) { i in
                        Circle()
                            .fill(Color.white)
                            .overlay(Circle().stroke(Theme.blue, lineWidth: 4))
                            .frame(width: 16, height: 16)
                            .position(corners[i])
                            .allowsHitTesting(false)
                    }
                }

                ForEach(markers) { marker in
                    OfflinePin(marker: marker, selected: marker.id == selection)
                        .onTapGesture { if interactive { selection = marker.id } }
                        .allowsHitTesting(selectable)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(marker.title), \(marker.detail)")
                        .accessibilityAddTraits(.isButton)
                        .position(project(marker.coordinate, geo.size))
                }
            }
        }
        .overlay(alignment: .bottomLeading) {
            if interactive {
                Text("Offline map · add a Google Maps key for live tiles")
                    .font(.caption2)
                    .foregroundColor(Theme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(10)
            }
        }
    }
}

private struct PolygonShape: Shape {
    let points: [CGPoint]
    var closed = true

    func path(in rect: CGRect) -> Path {
        Path { path in
            path.addLines(points)
            if closed { path.closeSubpath() }
        }
    }
}

private struct OfflinePin: View {
    let marker: IncidentMarker
    let selected: Bool

    var body: some View {
        if let category = marker.category {
            let size: CGFloat = selected ? 40 : 32
            VStack(spacing: -2) {
                HazardBadge(category: category, diameter: size)
                PinPointer()
                    .fill(Color.white)
                    .frame(width: size * 0.5, height: 10)
            }
            .overlay(alignment: .bottom) {
                nameTag.fixedSize().alignmentGuide(.bottom) { $0[.top] - 3 }
            }
            // Keep the pointer's tip on the coordinate.
            .offset(y: -(size + 8) / 2)
        } else {
            VStack(spacing: 3) {
                Image(systemName: marker.icon)
                    .font(.system(size: selected ? 16 : 13, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: selected ? 40 : 32, height: selected ? 40 : 32)
                    .background(marker.color)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white, lineWidth: 2.5))
                nameTag
            }
            // Keep the circle, not the whole stack, centred on the coordinate.
            .offset(y: 10)
        }
    }

    private var nameTag: some View {
        Text(marker.label)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(Theme.textPrimary)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Theme.surface.opacity(0.9), in: Capsule())
    }
}

/// Downward triangle under a responder pin's badge.
private struct PinPointer: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.closeSubpath()
        }
    }
}

/// In-page map for the Overview. It stays still so the page scrolls normally;
/// tapping it opens the full-screen map for panning and zooming.
struct IncidentMapCard: View {
    @EnvironmentObject private var store: PrototypeStore
    @EnvironmentObject private var annotations: MapAnnotationStore
    @EnvironmentObject private var location: LocationService
    @EnvironmentObject private var incidents: IncidentStore
    @EnvironmentObject private var account: CloudAccount
    @AppStorage("mapLayer") private var layer: MapLayer = .standard
    @State private var expanded = false

    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            // With location off the card is grayed out; tapping it goes straight to Settings.
            if location.access == .denied, let url = LocationService.settingsURL {
                openURL(url)
            } else {
                expanded = true
            }
        } label: {
            IncidentMap(markers: store.incidentMarkers + annotations.markers,
                        boundaries: annotations.boundaries,
                        layer: layer,
                        focus: .constant(incidents.cardFocus),
                        selection: .constant(nil),
                        interactive: false)
                .allowsHitTesting(false)
                .frame(height: 300)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.border, lineWidth: 1))
                .overlay(alignment: .topTrailing) {
                    if location.access != .denied {
                        Label("Expand", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(Theme.textPrimary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(10)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Incident map")
        .accessibilityHint(location.access == .denied ? "Opens Settings to turn on location" : "Opens the map full screen")
        .fullScreenCover(isPresented: $expanded) {
            FullScreenMapView()
                .environmentObject(store)
                .environmentObject(annotations)
                .environmentObject(location)
                .environmentObject(incidents)
                .environmentObject(account)
                .tint(Theme.blue)
        }
    }
}

/// What a tap on the full-screen map does.
private enum MapEditMode {
    case browse, droppingPin, drawingBoundary
}

/// Map coordinate waiting for a category in `NewPinSheet`. The time is taken
/// at the tap, not when the category is chosen, so the report shows when the
/// responder actually marked it.
private struct PinDraft: Identifiable {
    let id = UUID()
    let coordinate: GeoPoint
    let stamp: IncidentStamp
}

/// Full-screen, fully interactive map so responders can see the wider area,
/// find themselves, get directions to a victim or drone, and mark up the
/// scene with pins and boundaries.
struct FullScreenMapView: View {
    @EnvironmentObject private var store: PrototypeStore
    @EnvironmentObject private var annotations: MapAnnotationStore
    @Environment(\.dismiss) private var dismiss
    @AppStorage("mapLayer") private var layer: MapLayer = .standard
    @State private var focus = MapFocus.initial
    @State private var selection: String?
    @EnvironmentObject private var location: LocationService
    @EnvironmentObject private var incidents: IncidentStore
    @State private var editMode = MapEditMode.browse
    @State private var draftCorners: [GeoPoint] = []
    @State private var newPin: PinDraft?
    @State private var choosingCover = false

    private var markers: [IncidentMarker] { store.incidentMarkers + annotations.markers }

    private var selectedMarker: IncidentMarker? {
        markers.first { $0.id == selection }
    }

    private var selectedPin: HazardPin? {
        annotations.pins.first { $0.selectionID == selection }
    }

    private var selectedBoundary: IncidentBoundary? {
        annotations.boundaries.first { $0.selectionID == selection }
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            IncidentMap(markers: markers,
                        boundaries: annotations.boundaries,
                        draftBoundary: draftCorners,
                        layer: layer,
                        focus: $focus,
                        selection: $selection,
                        onMapTap: editMode == .browse ? nil : handleMapTap)
                .safeAreaInset(edge: .bottom) {
                    bottomBar.padding(16)
                }
        }
        .background(Theme.surface.ignoresSafeArea())
        .onAppear { location.start() }
        .task { await annotations.refresh() }
        .sheet(item: $newPin) { draft in
            NewPinSheet(coordinate: draft.coordinate, placedText: Self.placedText(draft.stamp)) { category, note in
                let pin = annotations.addPin(category, note: note, at: draft.coordinate, stamp: draft.stamp)
                editMode = .browse
                selection = pin.selectionID
            }
        }
        .sheet(isPresented: $choosingCover) {
            BoundaryCoverSheet(defaultName: "Boundary \(annotations.boundaries.count + 1)",
                               cornerCount: draftCorners.count) { name, colorHex in
                let boundary = annotations.addBoundary(name: name, corners: draftCorners, colorHex: colorHex,
                                                       stamp: incidents.stamp())
                draftCorners = []
                editMode = .browse
                selection = boundary.selectionID
            }
        }
    }

    private func handleMapTap(_ point: GeoPoint) {
        switch editMode {
        case .browse:          selection = nil
        case .droppingPin:     newPin = PinDraft(coordinate: point, stamp: incidents.stamp())
        case .drawingBoundary: draftCorners.append(point)
        }
    }

    /// Only responder pins can be deleted, not live drones.
    private var deleteSelectedPin: (() -> Void)? {
        guard let pin = selectedPin else { return nil }
        return {
            annotations.removePin(pin.id, stamp: incidents.stamp())
            selection = nil
        }
    }

    /// "Marked 2:32:07 PM · T+00:18:42"
    static func placedText(_ stamp: IncidentStamp) -> String {
        let time = stamp.date.formatted(date: .omitted, time: .standard)
        return stamp.elapsedSeconds.map { "Marked \(time) · \(IncidentClock.format($0))" } ?? "Marked \(time) · no incident active"
    }

    private func begin(_ mode: MapEditMode) {
        selection = nil
        draftCorners = []
        editMode = mode
    }

    @ViewBuilder private var bottomBar: some View {
        switch editMode {
        case .browse:
            HStack(alignment: .bottom, spacing: 12) {
                if let marker = selectedMarker {
                    MarkerDetailCard(marker: marker, onDelete: deleteSelectedPin) {
                        selection = nil
                    }
                } else if let boundary = selectedBoundary {
                    BoundaryDetailCard(boundary: boundary,
                                       onRecolor: { annotations.recolorBoundary(boundary.id, to: $0) },
                                       onDelete: { annotations.removeBoundary(boundary.id, stamp: incidents.stamp()); selection = nil },
                                       onClose: { selection = nil })
                } else {
                    Spacer()
                }
                VStack(spacing: 10) {
                    Menu {
                        Button { begin(.droppingPin) } label: {
                            Label("Drop pin", systemImage: "mappin.and.ellipse")
                        }
                        Button { begin(.drawingBoundary) } label: {
                            Label("Draw boundary", systemImage: "hexagon")
                        }
                    } label: {
                        MapControlLabel(icon: "plus")
                    }
                    .accessibilityLabel("Add to map")
                    MapControlButton(icon: "location.fill", label: "Show my location") {
                        focus = .to(.userLocation)
                    }
                    MapControlButton(icon: "scope", label: incidents.active == nil ? "Recenter on me" : "Recenter on incident") {
                        focus = .to(.home)
                    }
                }
            }
        case .droppingPin:
            MapEditBanner(icon: "mappin.and.ellipse",
                          title: "Drop a pin",
                          message: "Tap the map where the pin goes.") {
                Button { editMode = .browse } label: { ActionLabel(title: "Cancel", style: .secondary) }
            }
        case .drawingBoundary:
            MapEditBanner(icon: "hexagon",
                          title: "Draw a boundary",
                          message: draftCorners.isEmpty
                            ? "Tap the map to place each corner."
                            : "\(draftCorners.count) corner\(draftCorners.count == 1 ? "" : "s") · tap to add more") {
                HStack(spacing: 10) {
                    Button { draftCorners.removeLast() } label: {
                        ActionLabel(title: "Undo", icon: "arrow.uturn.backward", style: .secondary)
                    }
                    .disabled(draftCorners.isEmpty)
                    Button { begin(.browse) } label: { ActionLabel(title: "Cancel", style: .secondary) }
                    Button { choosingCover = true } label: { ActionLabel(title: "Next", style: .green) }
                        .disabled(draftCorners.count < 3)
                        .opacity(draftCorners.count < 3 ? 0.45 : 1)
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(incidents.current?.name ?? "Incident map").font(.headline).foregroundColor(Theme.textPrimary)
                        .lineLimit(1)
                    if incidents.current != nil {
                        IncidentClockText(font: .subheadline.weight(.semibold))
                    } else {
                        Text("tap a marker for details · + to pin or draw a boundary")
                            .font(.caption)
                            .foregroundColor(Theme.textSecondary)
                    }
                }
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.headline)
                        .foregroundColor(Theme.textPrimary)
                        .frame(width: 44, height: 44)
                        .background(Theme.surfaceAlt)
                        .clipShape(Circle())
                }
                .accessibilityLabel("Close map")
            }

            Picker("Map style", selection: $layer) {
                ForEach(MapLayer.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)

            MapLegend()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Theme.surface)
    }
}

// MARK: - Map components

struct MarkerDetailCard: View {
    let marker: IncidentMarker
    /// Set for responder pins, which can be removed.
    var onDelete: (() -> Void)? = nil
    let onClose: () -> Void
    @Environment(\.openURL) private var openURL
    @State private var confirmingDelete = false

    var body: some View {
        Card(padding: 12) {
            HStack(alignment: .top, spacing: 12) {
                if let category = marker.category {
                    HazardBadge(category: category, diameter: 36)
                } else {
                    Image(systemName: marker.icon)
                        .foregroundColor(.white)
                        .frame(width: 36, height: 36)
                        .background(marker.color)
                        .clipShape(Circle())
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(marker.title).font(.subheadline.weight(.semibold)).foregroundColor(Theme.textPrimary)
                    Text(marker.detail).font(.caption).foregroundColor(Theme.textSecondary)
                }
                Spacer(minLength: 0)
                if onDelete != nil {
                    DeleteButton(label: "Delete pin") { confirmingDelete = true }
                }
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundColor(Theme.textSecondary)
                        .frame(width: 32, height: 32)
                }
                .accessibilityLabel("Close details")
            }
            Button {
                if let url = marker.directionsURL { openURL(url) }
            } label: {
                ActionLabel(title: "Directions", icon: "car.fill")
            }
        }
        .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
        .confirmationDialog("Delete this pin?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete pin", role: .destructive) { onDelete?() }
        }
    }
}

/// Instructions and actions shown in place of the map controls while dropping
/// a pin or drawing a boundary.
private struct MapEditBanner<Actions: View>: View {
    let icon: String
    let title: String
    let message: String
    @ViewBuilder var actions: Actions

    var body: some View {
        Card(padding: 12) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .foregroundColor(.white)
                    .frame(width: 36, height: 36)
                    .background(Theme.blue)
                    .clipShape(Circle())
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.subheadline.weight(.semibold)).foregroundColor(Theme.textPrimary)
                    Text(message).font(.caption).foregroundColor(Theme.textSecondary)
                }
            }
            actions
        }
        .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
    }
}

struct MapLegend: View {
    @EnvironmentObject private var store: PrototypeStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Live drones only reach the map once the fleet link reports positions.
            if !store.incidentMarkers.isEmpty {
                HStack(spacing: 14) {
                    LegendItem(symbol: "airplane.circle.fill", label: "live drone", color: Theme.blue)
                    LegendItem(symbol: "pause.circle.fill", label: "hovering", color: Theme.blue)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(PinCategory.allCases) { category in
                        HStack(spacing: 4) {
                            HazardBadge(category: category, diameter: 18)
                            Text(category.shortName.lowercased()).foregroundColor(Theme.textSecondary)
                        }
                    }
                }
            }
        }
        .font(.caption)
    }
}

struct MapControlButton: View {
    let icon: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            MapControlLabel(icon: icon)
        }
        .accessibilityLabel(label)
    }
}

/// The square look of the map's floating controls, for buttons and menus alike.
struct MapControlLabel: View {
    let icon: String

    var body: some View {
        Image(systemName: icon)
            .font(.title3)
            .foregroundColor(Theme.blue)
            .frame(width: 50, height: 50)
            .background(Theme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
    }
}

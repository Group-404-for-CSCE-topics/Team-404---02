//
//  LocationService.swift
//  MercyDrones — where this responder is
//
//  One location manager for the whole app. The map opens where the responder
//  is standing (or at the active incident), never at a made-up default: if
//  location access is off, the map is grayed out and asks for it instead.
//
//  Fixes older than 30 s or less accurate than 100 m are ignored for placing
//  the map, so a stale cell-tower guess doesn't open it on the wrong block.
//  The last good fix is remembered, so the map can open straight away next
//  time while GPS locks on.
//

import CoreLocation
import SwiftUI
import UIKit

@MainActor
final class LocationService: NSObject, ObservableObject {
    enum Access: Equatable {
        /// Not asked yet: the system prompt is about to appear.
        case notDetermined
        /// Denied, restricted by parental controls/MDM, or Location Services off.
        case denied
        case allowed
    }

    @Published private(set) var access: Access
    /// Latest usable fix (see `isUsable`), or the one remembered from last time.
    @Published private(set) var current: GeoPoint?
    /// Horizontal accuracy of `current` in meters; nil for a remembered fix.
    @Published private(set) var accuracyM: Double?

    nonisolated static let maxAgeS: TimeInterval = 30
    nonisolated static let maxAccuracyM: CLLocationAccuracy = 100

    private let manager = CLLocationManager()
    private static let savedKey = "lastGoodLocation"

    override init() {
        access = Self.access(for: manager.authorizationStatus)
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 5
        if access == .allowed {
            current = Self.loadSaved()
        }
    }

    /// Asks for permission the first time, then keeps the fix fresh while the app is open.
    func start() {
        switch access {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .allowed:       manager.startUpdatingLocation()
        case .denied:        break
        }
    }

    /// This app's page in Settings, where location can be turned back on.
    static var settingsURL: URL? { URL(string: UIApplication.openSettingsURLString) }

    /// A fix good enough to place the map or a pin.
    nonisolated static func isUsable(_ location: CLLocation, now: Date = Date()) -> Bool {
        location.horizontalAccuracy >= 0
            && location.horizontalAccuracy <= maxAccuracyM
            && now.timeIntervalSince(location.timestamp) <= maxAgeS
    }

    nonisolated static func access(for status: CLAuthorizationStatus) -> Access {
        switch status {
        case .notDetermined:                            return .notDetermined
        case .authorizedWhenInUse, .authorizedAlways:   return .allowed
        default:                                        return .denied  // .denied, .restricted
        }
    }

    // MARK: Updates

    fileprivate func apply(_ status: CLAuthorizationStatus) {
        access = Self.access(for: status)
        switch access {
        case .allowed:
            if current == nil { current = Self.loadSaved() }
            manager.startUpdatingLocation()
        case .denied:
            manager.stopUpdatingLocation()
            current = nil
            accuracyM = nil
        case .notDetermined:
            break
        }
    }

    fileprivate func apply(_ location: CLLocation) {
        guard Self.isUsable(location) else { return }
        let point = GeoPoint(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
        current = point
        accuracyM = location.horizontalAccuracy
        UserDefaults.standard.set([point.latitude, point.longitude], forKey: Self.savedKey)
    }

    private static func loadSaved() -> GeoPoint? {
        guard let pair = UserDefaults.standard.array(forKey: savedKey) as? [Double], pair.count == 2 else { return nil }
        return GeoPoint(latitude: pair[0], longitude: pair[1])
    }
}

extension LocationService: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in self.apply(status) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        Task { @MainActor in self.apply(latest) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // kCLErrorLocationUnknown is temporary; denial arrives as an authorization change.
    }
}

/// Shown in place of the map when there's nothing honest to show: location
/// is off, or on but still waiting for the first fix.
struct MapUnavailableView: View {
    let access: LocationService.Access
    var compact = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        ZStack {
            Theme.surfaceAlt
            MapGrid().stroke(Theme.border, lineWidth: 0.6)
            Color.gray.opacity(0.35)
            VStack(spacing: compact ? 8 : 12) {
                if access == .denied {
                    Image(systemName: "location.slash.fill")
                        .font(compact ? .title2 : .largeTitle)
                        .foregroundColor(Theme.textSecondary)
                    Text("Enable Map within Settings")
                        .font(compact ? .subheadline.weight(.semibold) : .headline)
                        .foregroundColor(Theme.textPrimary)
                    Text("MercyDrones needs your location to show the map.")
                        .font(.caption)
                        .foregroundColor(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                    Button {
                        if let url = LocationService.settingsURL { openURL(url) }
                    } label: {
                        Label("Open Settings", systemImage: "gear")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Theme.surface, in: Capsule())
                    }
                } else {
                    ProgressView()
                    Text("Finding your location…")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(Theme.textSecondary)
                }
            }
            .padding(20)
        }
        .accessibilityElement(children: .combine)
    }
}

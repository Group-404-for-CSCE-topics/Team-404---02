//
//  FleetFeed.swift
//  MercyDrones — where the Fleet tab's drones come from
//
//  The app uses CloudFleetFeed: every drone registered in AWS, asked for every
//  few seconds while signed in with a team role (GET /drones, the same list
//  the drone controller shows). Each update replaces the fleet. Callsigns
//  renamed on this device are kept, and drones that report a position also
//  show on the map. Another source (a ground station, MAVLink…) only needs a
//  type that conforms to `FleetFeed`, passed as `PrototypeStore(feed:)`.
//

import Foundation

protocol FleetFeed: Sendable {
    /// The whole fleet as last reported, sent again whenever anything changes.
    /// The stream ends when the link closes.
    func updates() -> AsyncStream<[Drone]>
}

/// No drones at all. Used by previews.
struct NoFleetFeed: FleetFeed {
    func updates() -> AsyncStream<[Drone]> {
        AsyncStream { $0.finish() }
    }
}

/// Drones registered in AWS, polled while someone on the team is signed in.
struct CloudFleetFeed: FleetFeed {
    let interval: Duration
    /// The registered drones, or nil when there's nobody to ask for
    /// (signed out, or an account without a team role).
    let fetch: @Sendable () async throws -> [ControlledDrone]?

    func updates() -> AsyncStream<[Drone]> {
        AsyncStream { continuation in
            let task = Task {
                var last: [Drone]?
                while !Task.isCancelled {
                    var fleet: [Drone]?
                    do {
                        fleet = try await fetch()?.map(Drone.init(reported:)) ?? []
                    } catch {
                        // No signal or an AWS hiccup: keep showing the last known
                        // fleet. Signed out or refused: show nothing.
                        if Self.clearsFleet(error) { fleet = [] }
                    }
                    if let fleet, fleet != last {
                        continuation.yield(fleet)
                        last = fleet
                    }
                    try? await Task.sleep(for: interval)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func clearsFleet(_ error: Error) -> Bool {
        switch error as? CloudError {
        case .signedOut?, .notConfigured?, .notAuthorized?, .server(403, _)?: return true
        default: return false
        }
    }
}

extension CloudFleetFeed {
    /// The app's feed: asks AWS as the signed-in account, every 5 s.
    @MainActor
    static func aws(account: CloudAccount, interval: Duration = .seconds(5)) -> CloudFleetFeed {
        CloudFleetFeed(interval: interval) { @MainActor in
            guard account.isConfigured, account.isSignedIn, account.isOnTeam else { return nil }
            do {
                let drones = try await CloudDroneControl(api: account.api).drones()
                account.markOnline()
                return drones
            } catch {
                account.handle(error)
                throw error
            }
        }
    }
}

// MARK: - From AWS to the Fleet tab

extension DroneStatus {
    /// The drone's own status words (docs/backend-plan.md §4).
    init(wire: String?, online: Bool) {
        guard online else { self = .offline; return }
        switch wire {
        case "in_flight": self = .inFlight
        case "hovering":  self = .hovering
        case "docked":    self = .docked
        case "charging":  self = .charging
        default:          self = .online
        }
    }
}

extension Drone {
    init(reported drone: ControlledDrone) {
        var position: GeoPoint?
        if let lat = drone.lat, let lon = drone.lon, (-90...90).contains(lat), (-180...180).contains(lon),
           !(lat == 0 && lon == 0) {  // 0,0 means no GPS fix yet
            position = GeoPoint(latitude: lat, longitude: lon)
        }
        self.init(id: drone.droneId,
                  name: drone.droneId,
                  status: DroneStatus(wire: drone.status, online: drone.online),
                  battery: drone.battery.map { min(100, max(0, Int($0.rounded()))) },
                  position: position)
    }
}

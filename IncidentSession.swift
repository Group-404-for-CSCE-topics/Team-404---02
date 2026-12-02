//
//  IncidentSession.swift
//  MercyDrones — the shared incident, its clock and its missions
//
//  The Incident Commander declares an incident (backend: POST /incidents);
//  every responder's phone follows it by polling GET /incidents/active every
//  10 s. AWS stamps the start time, and each poll also returns AWS's clock, so
//  every phone corrects for its own clock being off and they all show the same
//  T+. Each pin and log entry records both its time of day and its T+ for the
//  incident report.
//
//  The incident is saved on the phone, so the clock keeps running with no
//  signal and after the app restarts. Pins and the log for the incident sync
//  through CloudAnnotationSync / CloudLogSync below; the map and log stores
//  switch to the incident's own copy when it changes (MercyDronesApp wires it).
//

import Foundation
import SwiftUI

// MARK: - Wire format (backend/lambda/incidents/handler.mjs)

enum IncidentType: String, CaseIterable, Identifiable, Codable {
    case wildfire, earthquake, flood, other
    var id: Self { self }

    var title: String { rawValue.capitalized }

    var icon: String {
        switch self {
        case .wildfire:   return "flame"
        case .earthquake: return "waveform.path.ecg"
        case .flood:      return "drop"
        case .other:      return "questionmark.circle"
        }
    }
}

struct Incident: Codable, Equatable, Identifiable {
    let incidentId: String
    let name: String
    let type: String
    let status: String
    let startedAt: Date
    let closedAt: Date?
    let declaredByEmail: String?
    let origin: GeoPoint

    var id: String { incidentId }
    var isActive: Bool { status == "active" }
    var incidentType: IncidentType { IncidentType(rawValue: type) ?? .other }
}

struct MissionArea: Codable, Equatable {
    let boundaryId: UUID
    let name: String
    let points: [GeoPoint]
    let colorHex: UInt32
}

struct Mission: Codable, Equatable, Identifiable {
    let missionId: String
    let incidentId: String
    let type: String
    let name: String
    let area: MissionArea
    let droneIds: [String]
    let noDrones: Bool
    let launchedAt: Date
    let launchedByEmail: String?
    let elapsedSeconds: Int?
    let status: String
    let endedAt: Date?

    var id: String { missionId }
    var isActive: Bool { status == "active" }
    var crewText: String {
        noDrones ? "No drones" : "\(droneIds.count) drone\(droneIds.count == 1 ? "" : "s") · \(droneIds.joined(separator: ", "))"
    }
}

/// What the mission setup screen sends to POST /missions.
struct MissionDraft {
    var type: IncidentType
    var areaName: String
    var points: [GeoPoint]
    var colorHex: UInt32 = 0x15924A
    var droneIds: [String]
    var noDrones: Bool

    var json: [String: Any] {
        [
            "type": type.rawValue,
            "area": [
                "boundaryId": UUID().uuidString,
                "name": areaName,
                "points": points.map { ["latitude": $0.latitude, "longitude": $0.longitude] },
                "colorHex": colorHex,
            ] as [String: Any],
            "droneIds": droneIds,
            "noDrones": noDrones,
        ]
    }
}

// MARK: - Clock

/// T+ formatting for the incident clock and reports.
enum IncidentClock {
    /// "T+00:18:42". Hours keep counting past 24 ("T+26:03:04"); before the start reads "T−00:01:05".
    static func format(_ seconds: Int) -> String {
        let sign = seconds < 0 ? "T−" : "T+"
        let s = abs(seconds)
        return String(format: "%@%02d:%02d:%02d", sign, s / 3600, (s / 60) % 60, s % 60)
    }

    /// "00:18:42" for tiles where the T+ is implied.
    static func short(_ seconds: Int) -> String {
        String(format: "%02d:%02d:%02d", max(0, seconds) / 3600, (max(0, seconds) / 60) % 60, max(0, seconds) % 60)
    }

    /// Clock offset (AWS minus this phone) from a request's round trip: AWS's
    /// time is taken to be at the midpoint between sending and receiving.
    static func offset(serverTimeMs: Double, sentAt: Date, receivedAt: Date) -> TimeInterval {
        let midpoint = sentAt.timeIntervalSince1970 + receivedAt.timeIntervalSince(sentAt) / 2
        return serverTimeMs / 1000 - midpoint
    }
}

/// When something happened, for stamping pins and log entries: AWS-corrected
/// time of day, rounded to whole seconds like every synced date, plus T+.
struct IncidentStamp: Equatable {
    let date: Date
    let incidentId: String?
    let elapsedSeconds: Int?

    static func local(_ date: Date = Date()) -> IncidentStamp {
        IncidentStamp(date: date.wholeSeconds, incidentId: nil, elapsedSeconds: nil)
    }
}

extension Date {
    var wholeSeconds: Date { Date(timeIntervalSince1970: timeIntervalSince1970.rounded(.down)) }
}

// MARK: - Store

@MainActor
final class IncidentStore: ObservableObject {
    /// The incident this phone is working: the active one, or the one that just
    /// closed (kept on screen until another is declared).
    @Published private(set) var current: Incident?
    @Published private(set) var missions: [Mission] = []
    /// AWS's clock minus this phone's, in seconds.
    @Published private(set) var clockOffset: TimeInterval = 0
    @Published private(set) var lastSync: Date?
    @Published var error: String?
    /// Where the Map tab's card should look: set to a mission's area when one launches.
    @Published var cardFocus = MapFocus.initial

    private let account: CloudAccount
    private let fileURL: URL?
    private weak var annotations: MapAnnotationStore?
    private weak var log: IncidentLog?

    init(account: CloudAccount, fileURL: URL? = URL.documentsDirectory.appending(path: "incident.json")) {
        self.account = account
        self.fileURL = fileURL
        if let saved = Self.load(fileURL) {
            current = saved.incident
            missions = saved.missions
            clockOffset = saved.clockOffset
        }
    }

    /// The active incident, if there is one.
    var active: Incident? { current?.isActive == true ? current : nil }
    /// Missions still running. None are, once their incident has closed, even
    /// if this phone hasn't heard yet that the backend ended them.
    var activeMissions: [Mission] {
        guard let active else { return [] }
        return missions.filter { $0.isActive && $0.incidentId == active.incidentId }
    }

    /// Now, by AWS's clock.
    func now() -> Date { Date().addingTimeInterval(clockOffset) }

    /// Seconds since the current incident started, at a moment measured by this phone's clock.
    func elapsed(atDeviceTime date: Date = Date()) -> Int? {
        guard let current else { return nil }
        let end = current.closedAt ?? date.addingTimeInterval(clockOffset)
        return Int(end.timeIntervalSince(current.startedAt).rounded(.down))
    }

    /// Stamp for something that happened at `date` on this phone (e.g. a map tap).
    func stamp(atDeviceTime date: Date = Date()) -> IncidentStamp {
        let corrected = date.addingTimeInterval(clockOffset).wholeSeconds
        guard let active else { return IncidentStamp(date: corrected, incidentId: nil, elapsedSeconds: nil) }
        return IncidentStamp(date: corrected,
                             incidentId: active.incidentId,
                             elapsedSeconds: Int(corrected.timeIntervalSince(active.startedAt).rounded(.down)))
    }

    // MARK: Following AWS

    /// The map and the log follow the current incident: its own copy, shared
    /// through AWS while signed in with a team role, kept on the phone otherwise.
    func connect(annotations: MapAnnotationStore, log: IncidentLog) {
        self.annotations = annotations
        self.log = log
        reconnect()
    }

    /// Points the map and log at the current incident and the right sync.
    func reconnect() {
        let incident = current
        let shared = account.isSignedIn && account.isOnTeam
        if let id = incident?.incidentId, shared {
            annotations?.switchTo(incidentId: id, startedAt: incident?.startedAt,
                                  sync: CloudAnnotationSync(auth: account.auth, incidentId: id))
            log?.switchTo(incidentId: id, startedAt: incident?.startedAt,
                          sync: CloudLogSync(auth: account.auth, incidentId: id))
        } else {
            annotations?.switchTo(incidentId: incident?.incidentId, startedAt: incident?.startedAt, sync: LocalOnlySync())
            log?.switchTo(incidentId: incident?.incidentId, startedAt: incident?.startedAt, sync: LocalOnlyLogSync())
        }
    }

    /// Polls every 10 s while the app is open: the incident and missions, then
    /// every responder's pins and log entries.
    func follow() async {
        while !Task.isCancelled {
            await refresh()
            await annotations?.refresh()
            await log?.refresh()
            try? await Task.sleep(for: .seconds(10))
        }
    }

    func refresh() async {
        guard account.isSignedIn, account.isConfigured else { return }
        if account.profile == nil { await account.refreshProfile() }
        guard account.can(.readIncident) else { return }
        struct Reply: Decodable {
            let incident: Incident?
            let missions: [Mission]
            let serverTimeMs: Double
        }
        do {
            let sent = Date()
            let reply = try await account.api.get("incidents/active", as: Reply.self)
            clockOffset = IncidentClock.offset(serverTimeMs: reply.serverTimeMs, sentAt: sent, receivedAt: Date())
            if let incident = reply.incident {
                setCurrent(incident, missions: reply.missions)
            } else if let current, current.isActive {
                // It was closed since the last poll: fetch how it ended, keep it on screen.
                try await refreshClosed(current.incidentId)
            }
            lastSync = Date()
            error = nil
            account.markOnline()
            save()
        } catch {
            account.handle(error)
            // Offline is shown by the status card's badge, not as an error.
            if case .offline? = error as? CloudError {
                self.error = nil
            } else {
                self.error = CloudAccount.message(error)
            }
        }
    }

    private func refreshClosed(_ incidentId: String) async throws {
        struct One: Decodable { let incident: Incident }
        struct Missions: Decodable { let missions: [Mission] }
        let closed = try await account.api.get("incidents/\(incidentId.pathEscaped)", as: One.self).incident
        let missions = try await account.api.get("incidents/\(incidentId.pathEscaped)/missions", as: Missions.self).missions
        setCurrent(closed, missions: missions)
    }

    private func setCurrent(_ incident: Incident, missions: [Mission]) {
        let changed = incident.incidentId != current?.incidentId
        current = incident
        self.missions = missions
        if changed { cardFocus = .initial }
        reconnect()
    }

    // MARK: Commands (the backend checks the role again)

    func declare(name: String, type: IncidentType, origin: GeoPoint) async throws {
        struct Reply: Decodable { let incident: Incident }
        let reply = try await account.api.send("POST", "incidents", json: [
            "name": name,
            "type": type.rawValue,
            "origin": ["latitude": origin.latitude, "longitude": origin.longitude],
        ], as: Reply.self)
        setCurrent(reply.incident, missions: [])
        save()
        await refresh()
    }

    func close() async throws {
        guard let active else { return }
        struct Reply: Decodable { let incident: Incident }
        let reply = try await account.api.send("POST", "incidents/\(active.incidentId.pathEscaped)/close", json: [:], as: Reply.self)
        current = reply.incident
        save()
        // Closing ends its missions on AWS; fetch them so this phone shows that too.
        try? await refreshClosed(reply.incident.incidentId)
        await refresh()
    }

    @discardableResult
    func launch(_ draft: MissionDraft) async throws -> Mission {
        struct Reply: Decodable {
            let incident: Incident
            let mission: Mission
        }
        let reply = try await account.api.send("POST", "missions", json: draft.json, as: Reply.self)
        if reply.incident.incidentId != current?.incidentId { setCurrent(reply.incident, missions: []) }
        await refresh()
        cardFocus = .to(.fit(reply.mission.area.points))
        return reply.mission
    }

    func end(_ mission: Mission) async throws {
        struct Reply: Decodable { let missions: [Mission] }
        let path = "incidents/\(mission.incidentId.pathEscaped)/missions/\(mission.missionId.pathEscaped)/end"
        missions = try await account.api.send("POST", path, json: [:], as: Reply.self).missions
        save()
    }

    // MARK: Persistence

    private struct Saved: Codable {
        var incident: Incident?
        var missions: [Mission]
        var clockOffset: TimeInterval
    }

    private func save() {
        guard let fileURL else { return }
        let saved = Saved(incident: current, missions: missions, clockOffset: clockOffset)
        try? CloudAPI.encoder.encode(saved).write(to: fileURL, options: .atomic)
    }

    private static func load(_ url: URL?) -> Saved? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? CloudAPI.decoder.decode(Saved.self, from: data)
    }
}

// MARK: - Sync hooks for the map and the log

/// Shares an incident's pins and boundaries through AWS (MapAnnotationSync in MapAnnotations.swift).
struct CloudAnnotationSync: MapAnnotationSync {
    let auth: CognitoAuth
    let incidentId: String

    private var path: String { "incidents/\(incidentId.pathEscaped)/annotations" }

    func push(_ snapshot: MapAnnotationSnapshot) async throws {
        _ = try await CloudAPI(auth: auth).send("PUT", path, encoding: snapshot, as: Ignored.self)
    }

    func pull() async throws -> MapAnnotationSnapshot? {
        try await CloudAPI(auth: auth).get(path, as: MapAnnotationSnapshot.self)
    }
}

/// Shares an incident's Alerts & log through AWS (IncidentLogSync in IncidentLog.swift).
struct CloudLogSync: IncidentLogSync {
    let auth: CognitoAuth
    let incidentId: String

    private var path: String { "incidents/\(incidentId.pathEscaped)/log" }

    func push(_ entry: LogEntry) async throws {
        _ = try await CloudAPI(auth: auth).send("POST", path, encoding: entry, as: Ignored.self)
    }

    func pull() async throws -> [LogEntry] {
        struct Reply: Decodable { let entries: [LogEntry] }
        return try await CloudAPI(auth: auth).get(path, as: Reply.self).entries
    }
}

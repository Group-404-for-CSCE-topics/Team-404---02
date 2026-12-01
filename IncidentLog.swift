//
//  IncidentLog.swift
//  MercyDrones — Alerts & log
//
//  Every pin placed or deleted and every boundary drawn or deleted on the map
//  is written here (MapAnnotationStore does the recording), and the Alerts tab
//  shows it newest first. During an incident the log is shared with every
//  responder through AWS (CloudLogSync in IncidentSession.swift). AWS adds its
//  own entries for what commanders do: incident declared or closed, missions,
//  role changes, team codes and drone takeovers.
//
//  Every entry has its time of day and, during an incident, its T+ on the
//  incident clock, so the log reads as a timeline for the incident report.
//

import Foundation

// MARK: - Entries

struct LogEntry: Identifiable, Codable, Equatable {
    // Raw values are the sync wire format, so don't rename them.
    enum Kind: String, Codable {
        case pinPlaced = "pin_placed"
        case pinRemoved = "pin_removed"
        case boundaryDrawn = "boundary_drawn"
        case boundaryRemoved = "boundary_removed"
        // Written by AWS (backend/lambda/incidents, drone-control).
        case incidentDeclared = "incident_declared"
        case incidentClosed = "incident_closed"
        case missionLaunched = "mission_launched"
        case missionEnded = "mission_ended"
        case roleChanged = "role_changed"
        case codeCreated = "code_created"
        case codeRevoked = "code_revoked"
        case droneTakeover = "drone_takeover"
        case droneReleased = "drone_released"
        /// A kind this version of the app doesn't know yet. Still shown, never sent.
        case unknown

        init(from decoder: Decoder) throws {
            self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    var id = UUID()
    var kind: Kind
    var title: String
    var detail: String
    /// Set for pin entries, so the log can show the pin's logo.
    var pinCategory: PinCategory?
    /// Set for boundary entries: the cover color as 0xRRGGBB.
    var colorHex: UInt32?
    var coordinate: GeoPoint?
    var urgent = false
    /// The device that logged it. Entries synced in from other teams keep theirs; AWS's are "server".
    var deviceID = ResponderDevice.id
    var createdAt = Date.syncStamp
    /// The incident it belongs to, and its T+ then. Nil outside an incident.
    var incidentId: String? = nil
    var elapsedSeconds: Int? = nil
    /// Who did it, filled in by AWS from the sign-in.
    var author: String? = nil

    var isMine: Bool { deviceID == ResponderDevice.id }
}

extension LogEntry {
    /// Logged at the moment the pin was placed, with the pin's own T+.
    static func pinPlaced(_ pin: HazardPin) -> LogEntry {
        LogEntry(kind: .pinPlaced,
                 title: "Pin placed · \(pin.title)",
                 detail: coordinateText(pin.coordinate),
                 pinCategory: pin.category,
                 coordinate: pin.coordinate,
                 urgent: pin.category.isUrgent,
                 createdAt: pin.createdAt,
                 incidentId: pin.incidentId,
                 elapsedSeconds: pin.elapsedSeconds)
    }

    static func pinRemoved(_ pin: HazardPin, stamp: IncidentStamp) -> LogEntry {
        LogEntry(kind: .pinRemoved,
                 title: "Pin removed · \(pin.title)",
                 detail: "\(coordinateText(pin.coordinate)) · \(pin.placedText)",
                 pinCategory: pin.category,
                 coordinate: pin.coordinate,
                 createdAt: stamp.date,
                 incidentId: stamp.incidentId,
                 elapsedSeconds: stamp.elapsedSeconds)
    }

    static func boundaryDrawn(_ boundary: IncidentBoundary, stamp: IncidentStamp) -> LogEntry {
        LogEntry(kind: .boundaryDrawn,
                 title: "Boundary drawn · \(boundary.name)",
                 detail: "\(boundary.points.count) corners · \(BoundaryCover.name(for: boundary.colorHex).lowercased()) cover",
                 colorHex: boundary.colorHex,
                 coordinate: boundary.points.first,
                 createdAt: stamp.date,
                 incidentId: stamp.incidentId,
                 elapsedSeconds: stamp.elapsedSeconds)
    }

    static func boundaryRemoved(_ boundary: IncidentBoundary, stamp: IncidentStamp) -> LogEntry {
        LogEntry(kind: .boundaryRemoved,
                 title: "Boundary removed · \(boundary.name)",
                 detail: "\(boundary.points.count) corners",
                 colorHex: boundary.colorHex,
                 coordinate: boundary.points.first,
                 createdAt: stamp.date,
                 incidentId: stamp.incidentId,
                 elapsedSeconds: stamp.elapsedSeconds)
    }

    private static func coordinateText(_ point: GeoPoint) -> String {
        String(format: "%.4f, %.4f", point.latitude, point.longitude)
    }
}

/// Identifies this install, so the log can tell your entries from other teams'.
enum ResponderDevice {
    static let id: String = {
        let key = "responderDeviceID"
        if let saved = UserDefaults.standard.string(forKey: key) { return saved }
        let new = UUID().uuidString
        UserDefaults.standard.set(new, forKey: key)
        return new
    }()
}

// MARK: - Sync

/// Hook for sharing Alerts & log with every team on the incident.
///
/// The log only ever grows, so syncing is a merge, never an overwrite: `push`
/// sends each entry recorded on this device (entries that fail are retried on
/// the next refresh), and `pull` returns entries from every team. Any the
/// device hasn't seen are added by `id`. To sync, write a type that talks to
/// the backend and pass it as `IncidentLog(sync:)` in `MercyDronesApp`.
protocol IncidentLogSync: Sendable {
    func push(_ entry: LogEntry) async throws
    func pull() async throws -> [LogEntry]
}

/// The default: nothing leaves the device. Pushing fails, so entries stay
/// queued and are sent once the phone is signed in to the team.
struct LocalOnlyLogSync: IncidentLogSync {
    struct NotShared: Error {}
    func push(_ entry: LogEntry) async throws { throw NotShared() }
    func pull() async throws -> [LogEntry] { [] }
}

// MARK: - Store

final class IncidentLog: ObservableObject {
    /// Newest first.
    @Published private(set) var entries: [LogEntry]
    /// The incident being shared; nil before any incident is declared.
    @Published private(set) var incidentId: String?

    private let fileURL: URL?
    private var sync: IncidentLogSync
    /// Entries recorded here that the backend hasn't accepted yet.
    private var unsent: Set<UUID>

    /// Pass `fileURL: nil` to keep everything in memory (previews).
    init(fileURL: URL? = URL.documentsDirectory.appending(path: "incident-log.json"),
         sync: IncidentLogSync = LocalOnlyLogSync()) {
        self.fileURL = fileURL
        self.sync = sync
        let saved = Self.load(from: fileURL)
        entries = saved?.entries ?? []
        unsent = saved?.unsent ?? []
        incidentId = saved?.incidentId
    }

    /// This incident's entries (or, with none declared, the ones made outside any incident).
    var currentEntries: [LogEntry] { entries.filter { $0.incidentId == incidentId } }

    func record(_ entry: LogEntry) {
        entries.insert(entry, at: 0)
        entries.sort { $0.createdAt > $1.createdAt }
        guard entry.incidentId != nil, entry.incidentId == incidentId else {
            save()
            return  // nothing to share it with
        }
        unsent.insert(entry.id)
        save()
        Task { await send([entry]) }
    }

    /// Shares the log of `incidentId` from now on. This device's entries made
    /// before any incident was declared join it (they describe the pins carried in).
    func switchTo(incidentId: String?, startedAt: Date?, sync: IncidentLogSync) {
        self.sync = sync
        guard incidentId != self.incidentId else { return }
        let previous = self.incidentId
        self.incidentId = incidentId
        if previous == nil, let incidentId {
            entries = entries.map { entry in
                guard entry.incidentId == nil, entry.isMine, entry.kind != .unknown else { return entry }
                var entry = entry
                entry.incidentId = incidentId
                entry.elapsedSeconds = startedAt.map { Int(entry.createdAt.timeIntervalSince($0).rounded(.down)) }
                unsent.insert(entry.id)
                return entry
            }
        }
        save()
    }

    /// Retries anything unsent, then merges in every team's entries.
    @MainActor
    func refresh() async {
        guard let incidentId else { return }
        await send(entries.filter { unsent.contains($0.id) && $0.incidentId == incidentId })
        guard let remote = try? await sync.pull(), incidentId == self.incidentId else { return }
        let known = Set(entries.map(\.id))
        let new = remote
            .filter { !known.contains($0.id) }
            .map { entry -> LogEntry in
                var entry = entry
                if entry.incidentId == nil { entry.incidentId = incidentId }
                return entry
            }
        guard !new.isEmpty else { return }
        entries = (entries + new).sorted { $0.createdAt > $1.createdAt }
        save()
    }

    @MainActor
    private func send(_ batch: [LogEntry]) async {
        guard !batch.isEmpty else { return }
        for entry in batch {
            do {
                try await sync.push(entry)
                unsent.remove(entry.id)
            } catch {
                break  // Probably offline; the rest wait for the next refresh.
            }
        }
        save()
    }

    // MARK: Persistence

    private struct Saved: Codable {
        var entries: [LogEntry]
        var unsent: Set<UUID>
        var incidentId: String?
    }

    private func save() {
        guard let fileURL else { return }
        do {
            try Self.encoder.encode(Saved(entries: entries, unsent: unsent, incidentId: incidentId)).write(to: fileURL, options: .atomic)
        } catch {
            print("IncidentLog: couldn't save — \(error)")
        }
    }

    private static func load(from url: URL?) -> Saved? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(Saved.self, from: data)
    }

    // Same JSON style as MapAnnotationStore, so a server can read both.
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

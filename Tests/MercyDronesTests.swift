//
//  MercyDronesTests.swift
//  Unit tests for the parts that go into an incident report: the clock, pin
//  times, files saved by earlier versions, area maths away from LA, and the
//  mission launch rule. Run with ⌘U or `xcodebuild test`.
//

import CoreLocation
import XCTest
@testable import MercyDrones

final class IncidentClockTests: XCTestCase {
    func testFormat() {
        XCTAssertEqual(IncidentClock.format(0), "T+00:00:00")
        XCTAssertEqual(IncidentClock.format(18 * 60 + 42), "T+00:18:42")
        XCTAssertEqual(IncidentClock.format(26 * 3600 + 3 * 60 + 4), "T+26:03:04")
        XCTAssertEqual(IncidentClock.format(-65), "T−00:01:05")
        XCTAssertEqual(IncidentClock.short(3 * 3600 + 5), "03:00:05")
    }

    func testOffsetUsesTheRoundTripMidpoint() {
        let sent = Date(timeIntervalSince1970: 1_000)
        let received = Date(timeIntervalSince1970: 1_002)
        // AWS said 1 006.5 s at the midpoint (1 001 s on this phone): this phone is 5.5 s slow.
        XCTAssertEqual(IncidentClock.offset(serverTimeMs: 1_006_500, sentAt: sent, receivedAt: received), 5.5, accuracy: 0.001)
    }
}

@MainActor
final class IncidentStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A saved incident, as the app writes it, started `ago` seconds before now by AWS's clock.
    private func savedStore(startedAgo ago: TimeInterval, clockOffset: TimeInterval) throws -> IncidentStore {
        let started = Date().addingTimeInterval(clockOffset - ago).wholeSeconds
        let json = """
        {"incident":{"incidentId":"INC-1","name":"Ridge fire","type":"wildfire","status":"active",
          "startedAt":"\(ISO8601DateFormatter().string(from: started))","origin":{"latitude":39.74,"longitude":-104.99}},
         "missions":[],"clockOffset":\(clockOffset)}
        """
        let url = directory.appending(path: "incident.json")
        try Data(json.utf8).write(to: url)
        return IncidentStore(account: CloudAccount(), fileURL: url)
    }

    func testClockSurvivesRelaunchAndUsesAWSTime() throws {
        // This phone is 90 s slow; the incident started 18:42 ago by AWS's clock.
        let store = try savedStore(startedAgo: 1122, clockOffset: 90)
        XCTAssertEqual(store.active?.incidentId, "INC-1")
        let elapsed = try XCTUnwrap(store.elapsed())
        XCTAssertEqual(elapsed, 1122, accuracy: 2)
    }

    func testPinStampIsTheTapTimeWithTPlus() throws {
        let store = try savedStore(startedAgo: 600, clockOffset: -30)
        let tap = Date().addingTimeInterval(-45) // tapped 45 s ago, category chosen now
        let stamp = store.stamp(atDeviceTime: tap)
        XCTAssertEqual(stamp.incidentId, "INC-1")
        XCTAssertEqual(try XCTUnwrap(stamp.elapsedSeconds), 555, accuracy: 2)
        XCTAssertEqual(stamp.date.timeIntervalSince1970.truncatingRemainder(dividingBy: 1), 0)
        XCTAssertEqual(stamp.date.timeIntervalSince(tap.addingTimeInterval(-30)), 0, accuracy: 1)
    }

    /// A saved incident with one mission still marked active, as a phone may have it.
    private func storeWithMission(incidentStatus: String) throws -> IncidentStore {
        let json = """
        {"incident":{"incidentId":"INC-2","name":"Test","type":"flood","status":"\(incidentStatus)",
          "startedAt":"2026-12-01T17:06:20Z","origin":{"latitude":39.74,"longitude":-104.99}},
         "missions":[{"missionId":"M-1","incidentId":"INC-2","type":"flood","name":"Flood search",
           "area":{"boundaryId":"B6A197FB-E9F9-4F0D-9A37-BB52DE282352","name":"Area",
                   "points":[{"latitude":1,"longitude":1},{"latitude":1,"longitude":2},{"latitude":2,"longitude":2}],
                   "colorHex":1413706},
           "droneIds":[],"noDrones":true,"launchedAt":"2026-12-01T17:08:07Z","status":"active"}],
         "clockOffset":0}
        """
        let url = directory.appending(path: "incident.json")
        try Data(json.utf8).write(to: url)
        return IncidentStore(account: CloudAccount(), fileURL: url)
    }

    func testMissionsOfAClosedIncidentAreNotActive() throws {
        XCTAssertEqual(try storeWithMission(incidentStatus: "active").activeMissions.map(\.missionId), ["M-1"])
        // The incident closed but this phone still has the mission marked active: it must not show.
        XCTAssertTrue(try storeWithMission(incidentStatus: "closed").activeMissions.isEmpty)
    }

    func testNoIncidentStampHasNoTPlus() {
        let store = IncidentStore(account: CloudAccount(), fileURL: nil)
        XCTAssertNil(store.stamp().elapsedSeconds)
        XCTAssertNil(store.stamp().incidentId)
        XCTAssertNil(store.elapsed())
    }
}

final class SavedDataTests: XCTestCase {
    /// Pins saved by the previous version (no incident fields) still load.
    func testOldPinFileLoads() throws {
        let old = """
        {"pins":[{"id":"11111111-1111-1111-1111-111111111111","category":"gas_leak","note":"",
          "coordinate":{"latitude":34.05,"longitude":-118.24},"createdAt":"2026-11-30T18:12:03Z"}],
         "boundaries":[],"updatedAt":"2026-11-30T18:12:03Z"}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot = try decoder.decode(MapAnnotationSnapshot.self, from: Data(old.utf8))
        XCTAssertEqual(snapshot.pins.count, 1)
        XCTAssertNil(snapshot.pins[0].elapsedSeconds)
        XCTAssertTrue(snapshot.pins[0].placedText.hasPrefix("placed "))
        XCTAssertFalse(snapshot.pins[0].placedText.contains("T+"))
    }

    func testPinWithIncidentShowsTimeAndTPlus() {
        let pin = HazardPin(category: .personTrapped, coordinate: GeoPoint(latitude: 0, longitude: 0),
                            incidentId: "INC-1", elapsedSeconds: 1122)
        XCTAssertTrue(pin.placedText.hasSuffix("· T+00:18:42"), pin.placedText)
        XCTAssertTrue(pin.marker.detail.contains("T+00:18:42"))
    }

    /// The backend's copy has no updatedAt; that alone must not trigger a re-upload.
    func testSameContentIgnoresUpdatedAt() {
        let pin = HazardPin(category: .accelerant, coordinate: GeoPoint(latitude: 1, longitude: 2))
        var a = MapAnnotationSnapshot(pins: [pin])
        a.updatedAt = Date()
        let b = MapAnnotationSnapshot(pins: [pin])
        XCTAssertNotEqual(a, b)
        XCTAssertTrue(a.hasSameContent(as: b))
    }

    func testUnknownLogKindsFromNewerServersStillDecode() throws {
        let json = """
        [{"id":"22222222-2222-2222-2222-222222222222","kind":"something_new","title":"New thing","detail":"",
          "urgent":false,"deviceID":"server","createdAt":"2026-12-01T14:32:07Z","author":"ic@example.com","elapsedSeconds":42},
         {"id":"33333333-3333-3333-3333-333333333333","kind":"drone_takeover","title":"Emergency takeover · SIM-01",
          "detail":"","urgent":true,"deviceID":"server","createdAt":"2026-12-01T14:33:07Z"}]
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let entries = try decoder.decode([LogEntry].self, from: Data(json.utf8))
        XCTAssertEqual(entries.map(\.kind), [.unknown, .droneTakeover])
        XCTAssertEqual(entries[0].author, "ic@example.com")
        XCTAssertFalse(entries[0].isMine)
    }

    /// Pins dropped before the incident was declared join it, with a negative T+.
    func testPinsBeforeTheIncidentAreCarriedIn() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = IncidentLog(fileURL: nil)
        let store = MapAnnotationStore(fileURL: directory.appending(path: "map-annotations.json"), log: log)
        let early = Date(timeIntervalSince1970: 1_000_000)
        store.addPin(.personTrapped, at: GeoPoint(latitude: 1, longitude: 1), stamp: IncidentStamp(date: early, incidentId: nil, elapsedSeconds: nil))

        store.switchTo(incidentId: "INC-9", startedAt: early.addingTimeInterval(300), sync: LocalOnlySync())
        XCTAssertEqual(store.pins.count, 1)
        XCTAssertEqual(store.pins[0].incidentId, "INC-9")
        XCTAssertEqual(store.pins[0].elapsedSeconds, -300)

        // Back to no incident: the pre-incident copy was emptied, the pin lives in INC-9.
        store.switchTo(incidentId: nil, startedAt: nil, sync: LocalOnlySync())
        XCTAssertTrue(store.pins.isEmpty)
        store.switchTo(incidentId: "INC-9", startedAt: nil, sync: LocalOnlySync())
        XCTAssertEqual(store.pins.count, 1)
    }
}

final class MapGeometryTests: XCTestCase {
    /// A ~100 m square has ~10 000 m² wherever it is, not just near LA.
    func testAreaIsRightAwayFromLosAngeles() {
        for center in [GeoPoint(latitude: 39.74, longitude: -104.99),   // Denver
                       GeoPoint(latitude: -33.87, longitude: 151.21),   // Sydney
                       GeoPoint(latitude: 64.14, longitude: -21.94)] {  // Reykjavík
            let dLat = 100 / 111_320.0
            let dLon = 100 / (111_320.0 * cos(center.latitude * .pi / 180))
            let square = [center,
                          GeoPoint(latitude: center.latitude + dLat, longitude: center.longitude),
                          GeoPoint(latitude: center.latitude + dLat, longitude: center.longitude + dLon),
                          GeoPoint(latitude: center.latitude, longitude: center.longitude + dLon)]
            XCTAssertEqual(MapGeometry.area(of: square), 10_000, accuracy: 100, "\(center)")
        }
    }

    func testCircleAndDistance() {
        let here = GeoPoint(latitude: 39.74, longitude: -104.99)
        let circle = MapGeometry.circle(around: here, radiusM: 500)
        XCTAssertEqual(circle.count, 24)
        for point in circle { XCTAssertEqual(MapGeometry.distance(here, point), 500, accuracy: 5) }
        // A 24-gon covers ~98.9 % of the true circle.
        XCTAssertEqual(MapGeometry.area(of: circle), .pi * 500 * 500 * 0.9886, accuracy: 2_000)
        XCTAssertEqual(MapGeometry.distanceText(meters: 350), "350 m")
        XCTAssertEqual(MapGeometry.distanceText(meters: 2400), "2.4 km")
    }
}

final class RulesTests: XCTestCase {
    func testMissionNeedsDronesOrAnExplicitNoDrones() {
        let steps = MissionSetupView.completedSteps
        XCTAssertEqual(steps(nil, 0, 0, false), 0)
        XCTAssertEqual(steps(.wildfire, 2, 1, false), 1)
        XCTAssertEqual(steps(.wildfire, 4, 0, false), 2, "an empty drone list is not 'no drones'")
        XCTAssertEqual(steps(.wildfire, 4, 0, true), 3)
        XCTAssertEqual(steps(.wildfire, 4, 2, false), 3)
    }

    func testMissionDraftSendsTheChoice() {
        let draft = MissionDraft(type: .flood, areaName: "Search area", points: [], droneIds: [], noDrones: true)
        XCTAssertEqual(draft.json["noDrones"] as? Bool, true)
        XCTAssertEqual(draft.json["droneIds"] as? [String], [])
        XCTAssertEqual(draft.json["type"] as? String, "flood")
    }

    func testPermissionsComeFromTheServer() {
        let fc = TeamProfile(username: "u", email: "fc@example.com", role: .fieldCommander, isPilot: false,
                             permissions: ["readIncident", "launchMission", "manageTeam", "takeover"])
        XCTAssertTrue(fc.can(.launchMission))
        XCTAssertTrue(fc.can(.takeover))
        XCTAssertFalse(fc.can(.declareIncident))
        XCTAssertFalse(fc.can(.appointFieldCommander))
    }

    func testStaleOrVagueFixesAreIgnored() {
        let now = Date()
        func fix(accuracy: Double, age: TimeInterval) -> CLLocation {
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: 39.74, longitude: -104.99), altitude: 0,
                       horizontalAccuracy: accuracy, verticalAccuracy: 5, timestamp: now.addingTimeInterval(-age))
        }
        XCTAssertTrue(LocationService.isUsable(fix(accuracy: 10, age: 1), now: now))
        XCTAssertFalse(LocationService.isUsable(fix(accuracy: 500, age: 1), now: now))
        XCTAssertFalse(LocationService.isUsable(fix(accuracy: 10, age: 120), now: now))
        XCTAssertFalse(LocationService.isUsable(fix(accuracy: -1, age: 1), now: now))
    }
}

// MARK: - Staying signed in with no signal

/// Answers every request with whatever `respond` returns, or fails it like a phone with no signal.
final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var respond: (URLRequest) -> Result<(Int, String), URLError> = { _ in .failure(URLError(.notConnectedToInternet)) }
    nonisolated(unsafe) static var requests = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.requests += 1
        switch Self.respond(request) {
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        case .success(let (status, body)):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

@MainActor
final class StayingSignedInTests: XCTestCase {
    private let keychainAccount = "cognito-tests"

    override func setUp() {
        StubURLProtocol.requests = 0
        // A sign-in whose ID token has expired, so the next request must renew it.
        Keychain.save(CognitoSession(idToken: "old", refreshToken: "refresh", expiresAt: .distantPast,
                                     email: "responder@example.com", groups: ["pilot"]),
                      account: keychainAccount)
    }

    override func tearDown() {
        Keychain.delete(account: keychainAccount)
    }

    private func auth() -> CognitoAuth {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return CognitoAuth(settings: CloudSettings(region: "us-east-2", apiId: "api", clientId: "client"),
                           urlSession: URLSession(configuration: configuration),
                           keychainAccount: keychainAccount)
    }

    func testNoSignalKeepsTheSignIn() async {
        StubURLProtocol.respond = { _ in .failure(URLError(.notConnectedToInternet)) }
        let auth = auth()
        do {
            _ = try await auth.idToken()
            XCTFail("should have thrown")
        } catch CloudError.offline {
            // expected
        } catch {
            XCTFail("expected .offline, got \(error)")
        }
        XCTAssertNotNil(auth.session, "a lost signal must not sign anyone out")
        XCTAssertNotNil(Keychain.load(CognitoSession.self, account: keychainAccount))
        XCTAssertEqual(StubURLProtocol.requests, 1)
    }

    func testAWSHavingABadMomentKeepsTheSignIn() async {
        StubURLProtocol.respond = { _ in .success((503, #"{"__type":"InternalErrorException","message":"oops"}"#)) }
        let auth = auth()
        do { _ = try await auth.idToken() } catch {}
        XCTAssertNotNil(auth.session)
    }

    func testRevokedSignInSignsOut() async {
        StubURLProtocol.respond = { _ in
            .success((400, #"{"__type":"NotAuthorizedException","message":"Refresh Token has been revoked"}"#))
        }
        let auth = auth()
        do {
            _ = try await auth.idToken()
            XCTFail("should have thrown")
        } catch CloudError.signedOut {
            // expected
        } catch {
            XCTFail("expected .signedOut, got \(error)")
        }
        XCTAssertNil(auth.session)
        XCTAssertNil(Keychain.load(CognitoSession.self, account: keychainAccount))
    }

    func testSignalBackRenewsTheToken() async throws {
        // A JWT whose payload carries the email claim (signature isn't checked on the phone).
        let payload = Data(#"{"email":"responder@example.com","cognito:groups":["pilot"]}"#.utf8)
            .base64EncodedString().replacingOccurrences(of: "=", with: "")
        let token = "h.\(payload).s"
        StubURLProtocol.respond = { _ in .failure(URLError(.notConnectedToInternet)) }
        let auth = auth()
        _ = try? await auth.idToken()
        StubURLProtocol.respond = { _ in .success((200, #"{"AuthenticationResult":{"IdToken":"\#(token)","ExpiresIn":3600}}"#)) }
        let renewed = try await auth.idToken()
        XCTAssertEqual(renewed, token)
        XCTAssertGreaterThan(try XCTUnwrap(auth.session).expiresAt.timeIntervalSinceNow, 3000)
    }
}


final class FleetFeedTests: XCTestCase {
    private func reported(_ json: String) throws -> ControlledDrone {
        try CloudAPI.decoder.decode(ControlledDrone.self, from: Data(json.utf8))
    }

    func testStatusWords() {
        XCTAssertEqual(DroneStatus(wire: "in_flight", online: true), .inFlight)
        XCTAssertEqual(DroneStatus(wire: "hovering", online: true), .hovering)
        XCTAssertEqual(DroneStatus(wire: "docked", online: true), .docked)
        XCTAssertEqual(DroneStatus(wire: "charging", online: true), .charging)
        XCTAssertEqual(DroneStatus(wire: "something_new", online: true), .online)
        XCTAssertEqual(DroneStatus(wire: "in_flight", online: false), .offline)
    }

    func testAWSReplyBecomesAFleetDrone() throws {
        let drone = Drone(reported: try reported("""
            {"droneId":"SIM-01","online":true,"status":"hovering","battery":98.7,"lat":39.7392,"lon":-104.9903}
            """))
        XCTAssertEqual(drone, Drone(id: "SIM-01", name: "SIM-01", status: .hovering, battery: 99,
                                    position: GeoPoint(latitude: 39.7392, longitude: -104.9903)))
    }

    func testNoFixAndNoBatteryStayUnknown() throws {
        let drone = Drone(reported: try reported("""
            {"droneId":"MD-01","online":false,"lat":0,"lon":0}
            """))
        XCTAssertEqual(drone.status, .offline)
        XCTAssertNil(drone.position, "0,0 is no GPS fix, not a spot in the ocean")
        XCTAssertNil(drone.battery)
    }

    /// Hands out one scripted reply per poll.
    private actor Script {
        var replies: [Result<[ControlledDrone]?, Error>]
        init(_ replies: [Result<[ControlledDrone]?, Error>]) { self.replies = replies }
        func next() throws -> [ControlledDrone]? {
            guard !replies.isEmpty else { throw CancellationError() }
            return try replies.removeFirst().get()
        }
    }

    func testNoSignalKeepsTheFleetAndSigningOutClearsIt() async throws {
        let one = try reported(#"{"droneId":"SIM-01","online":true,"status":"docked","battery":100}"#)
        let script = Script([.success([one]), .failure(CloudError.offline), .success([one]),
                             .failure(CloudError.signedOut), .success(nil)])
        let feed = CloudFleetFeed(interval: .milliseconds(1)) { try await script.next() }

        var seen: [[String]] = []
        for await fleet in feed.updates() {
            seen.append(fleet.map(\.id))
            if seen.count == 2 { break }
        }
        // The offline poll and the unchanged repeat send nothing; signing out empties the fleet.
        XCTAssertEqual(seen, [["SIM-01"], []])
    }
}

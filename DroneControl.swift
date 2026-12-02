//
//  DroneControl.swift
//  MercyDrones — the AWS side of the drone controller
//
//  The controller (DroneControllerView.swift) talks to the drone-control HTTP
//  API in backend/ (lib/drone-control.ts):
//
//    app ──HTTPS + Cognito ID token──▶ API Gateway ──▶ Lambda ──MQTT──▶ drone
//                                                       └─▶ CommandLog table + CloudWatch
//
//  Sign-in uses Cognito's own HTTPS API (USER_PASSWORD_AUTH), so no AWS SDK
//  package is needed. Tokens are kept in the Keychain. Settings come from
//  Info.plist (Maps.xcconfig / Secrets.xcconfig) and can be changed in the
//  app's AWS sign-in sheet; see backend/README.md "Drone controller".
//
//  To fly over a different link (e.g. MQTT straight to IoT Core), write
//  another `DroneControlLink`; the controller screen doesn't change.
//

import Foundation
import Security

// MARK: - Settings

struct CloudSettings: Codable, Equatable {
    var region: String
    var apiId: String
    var clientId: String

    var isComplete: Bool { !region.isEmpty && !apiId.isEmpty && !clientId.isEmpty }

    /// `DroneApiId` from `cdk deploy` → https://<id>.execute-api.<region>.amazonaws.com
    var apiBase: URL? {
        isComplete ? URL(string: "https://\(apiId).execute-api.\(region).amazonaws.com") : nil
    }

    private static let key = "cloudSettings"

    /// Values typed into the sign-in sheet win over the ones built into the app.
    static func load() -> CloudSettings {
        if let data = UserDefaults.standard.data(forKey: key),
           let saved = try? JSONDecoder().decode(CloudSettings.self, from: data) {
            return saved
        }
        return bundled
    }

    static var bundled: CloudSettings {
        let info = Bundle.main.infoDictionary ?? [:]
        func value(_ key: String) -> String {
            (info[key] as? String ?? "").trimmingCharacters(in: .whitespaces)
        }
        let region = value("MercyAwsRegion")
        return CloudSettings(region: region.isEmpty ? "us-west-2" : region,
                             apiId: value("MercyDroneApiId"),
                             clientId: value("MercyCognitoClientId"))
    }

    func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }
}

// MARK: - Wire format (backend/lambda/drone-control/handler.mjs)

/// A commander's Emergency takeover: while set, only that commander can fly the drone.
struct DroneTakeover: Decodable, Equatable {
    let holder: String?
    let byEmail: String
    let byRole: String
    let since: Date

    var roleTitle: String { TeamRole(rawValue: byRole)?.title ?? byRole }
}

struct ControlledDrone: Identifiable, Decodable, Equatable {
    let droneId: String
    let online: Bool
    let status: String?
    let battery: Double?
    let lat: Double?
    let lon: Double?
    let altM: Double?
    let headingDeg: Double?
    let speedMps: Double?
    let lastSeen: Date?
    let takeover: DroneTakeover?

    var id: String { droneId }
    var isAirborne: Bool { status == "in_flight" || status == "hovering" }

    /// The same wire values the fleet feed maps (docs/backend-plan.md §4).
    var statusText: String {
        guard online else { return "Offline" }
        switch status {
        case "in_flight": return DroneStatus.inFlight.rawValue
        case "hovering":  return DroneStatus.hovering.rawValue
        case "docked":    return DroneStatus.docked.rawValue
        case "charging":  return DroneStatus.charging.rawValue
        default:          return "Online"
        }
    }
}

struct CommandRecord: Identifiable, Decodable, Equatable {
    struct Ack: Decodable, Equatable {
        let result: String
        let reason: String?
    }

    let commandId: String
    let type: String
    let summary: String?
    let createdAt: Date?
    let issuedByEmail: String?
    let ack: Ack?

    var id: String { commandId }
}

struct SentCommand: Decodable, Equatable {
    let commandId: String
    let topic: String
    let summary: String
}

/// What the controller can ask a drone to do. Stick values are -1…1 in the
/// drone's own frame: forward = where the nose points, yaw = turn right.
enum DroneCommand: Equatable {
    case move(forward: Double, right: Double, up: Double, yaw: Double, speedMps: Double, durationMs: Int)
    case takeoff(altM: Double)
    case land
    case hover
    case returnHome
    case dropPayload

    var type: String {
        switch self {
        case .move:        return "move"
        case .takeoff:     return "takeoff"
        case .land:        return "land"
        case .hover:       return "hover"
        case .returnHome:  return "return_home"
        case .dropPayload: return "drop_payload"
        }
    }

    var body: [String: Any] {
        var body: [String: Any] = ["type": type]
        switch self {
        case let .move(forward, right, up, yaw, speedMps, durationMs):
            body.merge(["forward": forward, "right": right, "up": up, "yaw": yaw,
                        "speedMps": speedMps, "durationMs": durationMs]) { $1 }
        case let .takeoff(altM):
            body["altM"] = altM
        default:
            break
        }
        return body
    }
}

@MainActor
protocol DroneControlLink {
    func drones() async throws -> [ControlledDrone]
    func send(_ command: DroneCommand, to droneId: String) async throws -> SentCommand
    func recentCommands(for droneId: String, limit: Int) async throws -> [CommandRecord]
    func takeOver(_ droneId: String) async throws
    func release(_ droneId: String) async throws
}

enum CloudError: LocalizedError {
    case notConfigured
    case signedOut
    case server(status: Int, message: String)
    case cognito(String)
    case newPasswordRequired
    case notConfirmed
    /// AWS said the sign-in itself is no good: wrong password, revoked or
    /// expired refresh token, deleted account. The only error that signs out.
    case notAuthorized(String)
    /// No signal, or AWS couldn't be reached right now. Never signs anyone out.
    case offline

    var errorDescription: String? {
        switch self {
        case .notConfigured:              return "Add the AWS settings from `cdk deploy` first."
        case .signedOut:                  return "Sign in first."
        case let .server(status, message): return status == 401 ? "AWS didn't accept the sign-in; retrying." : message
        case let .cognito(message):       return message
        case let .notAuthorized(message): return message
        case .offline:                    return "No signal. Your work is saved on this phone and syncs when you're back online."
        case .newPasswordRequired:        return "Choose a new password to finish signing in."
        case .notConfirmed:               return "Enter the code we emailed you to finish creating your account."
        }
    }
}

// MARK: - Sign-in (Cognito User Pool)

struct CognitoSession: Codable, Equatable {
    var idToken: String
    var refreshToken: String
    var expiresAt: Date
    var email: String
    var groups: [String]

    /// Groups when the token was issued. The live role comes from GET /me (CloudAccount.profile).
    var isPilot: Bool { groups.contains("pilot") }
}

/// Plain HTTPS calls to Cognito: https://docs.aws.amazon.com/cognito-user-identity-pools/latest/APIReference/
@MainActor
final class CognitoAuth {
    private(set) var session: CognitoSession?
    var settings: CloudSettings
    /// Set when Cognito asks a new (admin-invited) user to replace their temporary password.
    private var challenge: (email: String, session: String)?
    private let urlSession: URLSession
    private let keychainAccount: String

    /// `urlSession` and `keychainAccount` are for tests.
    init(settings: CloudSettings, urlSession: URLSession = .shared, keychainAccount: String = "cognito") {
        self.settings = settings
        self.urlSession = urlSession
        self.keychainAccount = keychainAccount
        self.session = Keychain.load(CognitoSession.self, account: keychainAccount)
    }

    var needsNewPassword: Bool { challenge != nil }

    func signIn(email: String, password: String) async throws -> CognitoSession {
        let email = email.trimmingCharacters(in: .whitespaces).lowercased()
        let reply = try await call("InitiateAuth", [
            "AuthFlow": "USER_PASSWORD_AUTH",
            "ClientId": settings.clientId,
            "AuthParameters": ["USERNAME": email, "PASSWORD": password],
        ])
        return try finish(reply, email: email, refreshToken: nil)
    }

    func setNewPassword(_ password: String) async throws -> CognitoSession {
        guard let challenge else { throw CloudError.signedOut }
        let reply = try await call("RespondToAuthChallenge", [
            "ChallengeName": "NEW_PASSWORD_REQUIRED",
            "ClientId": settings.clientId,
            "Session": challenge.session,
            "ChallengeResponses": ["USERNAME": challenge.email, "NEW_PASSWORD": password],
        ])
        return try finish(reply, email: challenge.email, refreshToken: nil)
    }

    // MARK: Create account (self sign-up; see backend/lambda/signup)

    /// Creates the account and has Cognito email a 6-digit code. Returns where it went (e.g. "y***@g***").
    /// With the right team code the account becomes a pilot once confirmed; without one it can only watch.
    func signUp(email: String, password: String, teamCode: String) async throws -> String {
        struct Reply: Decodable {
            struct Delivery: Decodable { let Destination: String? }
            let CodeDeliveryDetails: Delivery?
        }
        let email = email.trimmingCharacters(in: .whitespaces).lowercased()
        let data = try await send("SignUp", [
            "ClientId": settings.clientId,
            "Username": email,
            "Password": password,
            "UserAttributes": [["Name": "email", "Value": email]],
            "ClientMetadata": ["teamCode": teamCode.trimmingCharacters(in: .whitespaces)],
        ])
        return (try? JSONDecoder().decode(Reply.self, from: data))?.CodeDeliveryDetails?.Destination ?? email
    }

    /// Confirms the emailed code. The team code is checked again here, server side, before granting pilot.
    func confirmSignUp(email: String, code: String, teamCode: String) async throws {
        _ = try await send("ConfirmSignUp", [
            "ClientId": settings.clientId,
            "Username": email.trimmingCharacters(in: .whitespaces).lowercased(),
            "ConfirmationCode": code.trimmingCharacters(in: .whitespaces),
            "ClientMetadata": ["teamCode": teamCode.trimmingCharacters(in: .whitespaces)],
        ])
    }

    func resendCode(email: String) async throws {
        _ = try await send("ResendConfirmationCode", [
            "ClientId": settings.clientId,
            "Username": email.trimmingCharacters(in: .whitespaces).lowercased(),
        ])
    }

    /// A current ID token, renewed when it has under 5 minutes left.
    ///
    /// Only AWS saying the sign-in is no longer valid (revoked, past the refresh
    /// token's 30 days, account deleted) signs out. With no signal the sign-in is
    /// kept and this throws `.offline`; the next request tries again. Responders
    /// work in places with no coverage and must not be made to type a password
    /// when they get it back.
    func idToken() async throws -> String {
        guard var current = session else { throw CloudError.signedOut }
        if current.expiresAt.timeIntervalSinceNow > 300 { return current.idToken }
        do {
            let reply = try await call("InitiateAuth", [
                "AuthFlow": "REFRESH_TOKEN_AUTH",
                "ClientId": settings.clientId,
                "AuthParameters": ["REFRESH_TOKEN": current.refreshToken],
            ])
            current = try finish(reply, email: current.email, refreshToken: current.refreshToken)
            return current.idToken
        } catch CloudError.notAuthorized {
            signOut()
            throw CloudError.signedOut
        } catch {
            throw CloudError.offline
        }
    }

    /// Treat the ID token as expired so the next request renews it, e.g. after
    /// AWS refused it. Keeps the sign-in.
    func expireIDToken() {
        session?.expiresAt = .distantPast
    }

    func signOut() {
        session = nil
        challenge = nil
        Keychain.delete(account: keychainAccount)
    }

    private struct Reply: Decodable {
        struct Result: Decodable {
            let IdToken: String
            let RefreshToken: String?
            let ExpiresIn: Int
        }
        let AuthenticationResult: Result?
        let ChallengeName: String?
        let Session: String?
    }

    private func finish(_ reply: Reply, email: String, refreshToken: String?) throws -> CognitoSession {
        if reply.ChallengeName == "NEW_PASSWORD_REQUIRED", let token = reply.Session {
            challenge = (email, token)
            throw CloudError.newPasswordRequired
        }
        guard let result = reply.AuthenticationResult,
              let refresh = result.RefreshToken ?? refreshToken else {
            throw CloudError.cognito("Cognito asked for \(reply.ChallengeName ?? "an unknown step"), which this app can't do yet.")
        }
        let claims = JWT.claims(result.IdToken)
        let session = CognitoSession(idToken: result.IdToken,
                                     refreshToken: refresh,
                                     expiresAt: Date().addingTimeInterval(TimeInterval(result.ExpiresIn)),
                                     email: claims["email"] as? String ?? email,
                                     groups: claims["cognito:groups"] as? [String] ?? [])
        self.session = session
        challenge = nil
        Keychain.save(session, account: keychainAccount)
        return session
    }

    private func call(_ target: String, _ body: [String: Any]) async throws -> Reply {
        try JSONDecoder().decode(Reply.self, from: try await send(target, body))
    }

    private func send(_ target: String, _ body: [String: Any]) async throws -> Data {
        guard settings.isComplete,
              let url = URL(string: "https://cognito-idp.\(settings.region).amazonaws.com/") else {
            throw CloudError.notConfigured
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/x-amz-json-1.1", forHTTPHeaderField: "Content-Type")
        request.setValue("AWSCognitoIdentityProviderService.\(target)", forHTTPHeaderField: "X-Amz-Target")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data, response: URLResponse
        do {
            (data, response) = try await urlSession.data(for: request)
        } catch is URLError {
            throw CloudError.offline
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let error = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let type = error?["__type"] as? String ?? ""
            if type.hasSuffix("UserNotConfirmedException") { throw CloudError.notConfirmed }
            // AWS having a bad moment, or throttling: not the responder's fault.
            if status >= 500 || type.hasSuffix("TooManyRequestsException") { throw CloudError.offline }
            var message = error?["message"] as? String ?? error?["Message"] as? String ?? "Cognito refused the request."
            // Errors thrown by our sign-up Lambda arrive as "PreSignUp failed with error <ours>."
            if let range = message.range(of: "failed with error ") {
                message = String(message[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            }
            if type.hasSuffix("NotAuthorizedException") || type.hasSuffix("UserNotFoundException") {
                throw CloudError.notAuthorized(message)
            }
            throw CloudError.cognito(message)
        }
        return data
    }
}

// MARK: - Controller API

@MainActor
struct CloudDroneControl: DroneControlLink {
    let api: CloudAPI

    func drones() async throws -> [ControlledDrone] {
        struct Reply: Decodable { let drones: [ControlledDrone] }
        return try await api.get("drones", as: Reply.self).drones
    }

    func send(_ command: DroneCommand, to droneId: String) async throws -> SentCommand {
        try await api.send("POST", "drones/\(droneId.pathEscaped)/commands", json: command.body, as: SentCommand.self)
    }

    func recentCommands(for droneId: String, limit: Int = 25) async throws -> [CommandRecord] {
        struct Reply: Decodable { let commands: [CommandRecord] }
        return try await api.get("drones/\(droneId.pathEscaped)/commands?limit=\(limit)", as: Reply.self).commands
    }

    func takeOver(_ droneId: String) async throws {
        _ = try await api.send("POST", "drones/\(droneId.pathEscaped)/takeover", json: [:], as: Ignored.self)
    }

    func release(_ droneId: String) async throws {
        _ = try await api.send("DELETE", "drones/\(droneId.pathEscaped)/takeover", body: nil, as: Ignored.self)
    }
}

// MARK: - Helpers

enum JWT {
    /// The token's claims. Not verified here; API Gateway verifies every request.
    static func claims(_ token: String) -> [String: Any] {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return [:] }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }
}

enum Keychain {
    private static let service = "MercyDrones"

    static func save<T: Encodable>(_ value: T, account: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        delete(account: account)
        SecItemAdd([kSecClass: kSecClassGenericPassword,
                    kSecAttrService: service,
                    kSecAttrAccount: account,
                    kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                    kSecValueData: data] as CFDictionary, nil)
    }

    static func load<T: Decodable>(_ type: T.Type, account: String) -> T? {
        var item: CFTypeRef?
        let status = SecItemCopyMatching([kSecClass: kSecClassGenericPassword,
                                          kSecAttrService: service,
                                          kSecAttrAccount: account,
                                          kSecReturnData: true] as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func delete(account: String) {
        SecItemDelete([kSecClass: kSecClassGenericPassword,
                       kSecAttrService: service,
                       kSecAttrAccount: account] as CFDictionary)
    }
}

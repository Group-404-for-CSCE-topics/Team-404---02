//
//  CloudAccount.swift
//  MercyDrones — one sign-in for the whole app, and the role that comes with it
//
//  The drone controller, the incident clock, missions, the shared map and the
//  team screens all use this account. The role shown is the *live* one from
//  the backend (GET /me), not the one baked into the sign-in token, so a
//  promotion or demotion shows up on the next refresh instead of an hour later.
//  The backend checks every request against the live role too; hiding a button
//  here is only a convenience (backend/lambda/shared/roles.mjs).
//

import Foundation
import SwiftUI

// MARK: - Roles

enum TeamRole: String, Codable, CaseIterable, Identifiable {
    // Raw values are the Cognito group names.
    case incidentCommander = "incident_commander"
    case fieldCommander = "field_commander"
    case pilot
    case responder
    var id: Self { self }

    var title: String {
        switch self {
        case .incidentCommander: return "Incident Commander"
        case .fieldCommander:    return "Field Commander"
        case .pilot:             return "Pilot"
        case .responder:         return "Responder"
        }
    }

    var shortTitle: String {
        switch self {
        case .incidentCommander: return "IC"
        case .fieldCommander:    return "FC"
        case .pilot:             return "Pilot"
        case .responder:         return "Responder"
        }
    }

    var summary: String {
        switch self {
        case .incidentCommander: return "declares incidents · full command"
        case .fieldCommander:    return "missions · team · drone takeover"
        case .pilot:             return "flies drones"
        case .responder:         return "map + alerts"
        }
    }

    var icon: String {
        switch self {
        case .incidentCommander: return "star.circle.fill"
        case .fieldCommander:    return "star.leadinghalf.filled"
        case .pilot:             return "gamecontroller.fill"
        case .responder:         return "person.fill"
        }
    }

    var color: Color {
        switch self {
        case .incidentCommander: return Theme.danger
        case .fieldCommander:    return Theme.warning
        case .pilot:             return Theme.green
        case .responder:         return Theme.blue
        }
    }

    var isCommander: Bool { self == .incidentCommander || self == .fieldCommander }
}

/// Mirrors PERMISSIONS in backend/lambda/shared/roles.mjs.
enum TeamAction: String, Codable {
    case readIncident, editMap, declareIncident, closeIncident, launchMission, endMission
    case manageTeam, appointFieldCommander, takeover
}

/// GET /me
struct TeamProfile: Codable, Equatable {
    let username: String
    let email: String
    let role: TeamRole?
    let isPilot: Bool
    let permissions: [String]

    func can(_ action: TeamAction) -> Bool { permissions.contains(action.rawValue) }
}

// MARK: - HTTP API

/// Calls the MercyDrones HTTP API (drone controller + incidents) with the
/// signed-in responder's ID token.
@MainActor
struct CloudAPI {
    let auth: CognitoAuth

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601 // whole seconds, as the backend sends them
        return decoder
    }()

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    func get<T: Decodable>(_ path: String, as type: T.Type) async throws -> T {
        try await send("GET", path, body: nil, as: type)
    }

    func send<T: Decodable>(_ method: String, _ path: String, json: [String: Any], as type: T.Type) async throws -> T {
        try await send(method, path, body: try JSONSerialization.data(withJSONObject: json), as: type)
    }

    func send<T: Decodable, Body: Encodable>(_ method: String, _ path: String, encoding value: Body, as type: T.Type) async throws -> T {
        try await send(method, path, body: try Self.encoder.encode(value), as: type)
    }

    /// Sends a request and returns the decoded reply. Errors carry the backend's
    /// own message ("Only the Incident Commander can declare an incident.").
    func send<T: Decodable>(_ method: String, _ path: String, body: Data?, as: T.Type) async throws -> T {
        guard let base = auth.settings.apiBase, let url = URL(string: path, relativeTo: base) else {
            throw CloudError.notConfigured
        }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = method
        request.setValue("Bearer \(try await auth.idToken())", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch is URLError {
            throw CloudError.offline
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let error = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            throw CloudError.server(status: status,
                                    message: error?["error"] as? String ?? error?["message"] as? String
                                        ?? "AWS answered \(status).")
        }
        return try Self.decoder.decode(T.self, from: data)
    }
}

/// For replies whose body we don't need.
struct Ignored: Decodable {}

extension String {
    /// For IDs and usernames placed in a URL path.
    var pathEscaped: String { addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? self }
}

// MARK: - Account

@MainActor
final class CloudAccount: ObservableObject {
    @Published private(set) var settings: CloudSettings
    @Published private(set) var session: CognitoSession?
    /// Role and permissions from the backend. Saved on the phone, so a
    /// commander still sees their controls after starting the app with no signal.
    @Published private(set) var profile: TeamProfile?
    @Published private(set) var profileError: String?
    /// The last request couldn't reach AWS. The sign-in is kept; polling retries.
    @Published private(set) var isOffline = false
    /// When AWS last answered.
    @Published private(set) var lastOnline: Date?

    let auth: CognitoAuth
    var api: CloudAPI { CloudAPI(auth: auth) }

    private static let profileKey = "teamProfile"

    init() {
        let settings = CloudSettings.load()
        let auth = CognitoAuth(settings: settings)
        self.settings = settings
        self.auth = auth
        self.session = auth.session
        if let session = auth.session,
           let data = UserDefaults.standard.data(forKey: Self.profileKey),
           let saved = try? JSONDecoder().decode(TeamProfile.self, from: data),
           saved.email == session.email {
            profile = saved
        }
    }

    var isConfigured: Bool { settings.isComplete }
    var isSignedIn: Bool { session != nil }
    var role: TeamRole? { profile?.role }
    /// On the team: has any role. Without one, no incident data is shared with this account.
    var isOnTeam: Bool { role != nil }

    func can(_ action: TeamAction) -> Bool { profile?.can(action) == true }

    // MARK: Sign-in

    func applySettings(_ new: CloudSettings) {
        if new != settings { signOut() }
        settings = new
        new.save()
        auth.settings = new
    }

    func signIn(email: String, password: String) async throws {
        session = try await auth.signIn(email: email, password: password)
        await refreshProfile()
    }

    func setNewPassword(_ password: String) async throws {
        session = try await auth.setNewPassword(password)
        await refreshProfile()
    }

    /// Returns where Cognito emailed the confirmation code.
    func signUp(email: String, password: String, teamCode: String) async throws -> String {
        try await auth.signUp(email: email, password: password, teamCode: teamCode)
    }

    /// Confirms the emailed code, then signs straight in.
    func confirmSignUp(email: String, code: String, teamCode: String, password: String) async throws {
        try await auth.confirmSignUp(email: email, code: code, teamCode: teamCode)
        try await signIn(email: email, password: password)
    }

    func resendCode(email: String) async throws {
        try await auth.resendCode(email: email)
    }

    func signOut() {
        auth.signOut()
        session = nil
        setProfile(nil)
        isOffline = false
    }

    private func setProfile(_ new: TeamProfile?) {
        profile = new
        if let new, let data = try? JSONEncoder().encode(new) {
            UserDefaults.standard.set(data, forKey: Self.profileKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.profileKey)
        }
    }

    /// Call after any request AWS answered.
    func markOnline() {
        if isOffline { isOffline = false }
        lastOnline = Date()
    }

    // MARK: Role

    func refreshProfile() async {
        guard isSignedIn, isConfigured else { return }
        do {
            setProfile(try await api.get("me", as: TeamProfile.self))
            profileError = nil
            markOnline()
        } catch CloudError.offline {
            // Keep the saved role; the next poll tries again.
            isOffline = true
        } catch CloudError.server(404, _) {
            // Signed in to a backend deployed before roles existed.
            profileError = "Roles need the latest backend: run npx cdk deploy in backend/."
        } catch {
            handle(error)
            profileError = Self.message(error)
        }
    }

    /// Joins the team with a code from a commander (an account made without one).
    func join(code: String) async throws {
        setProfile(try await api.send("POST", "me/join", json: ["code": code], as: TeamProfile.self))
    }

    /// Reacts to a failed request. Only a sign-in AWS has rejected signs out
    /// (CognitoAuth.idToken turns that into `.signedOut`); no signal never does.
    func handle(_ error: Error) {
        switch error as? CloudError {
        case .signedOut?:
            session = nil
            setProfile(nil)
            isOffline = false
        case .server(401, _)?:
            // Renew the token on the next request. If AWS rejects the renewal
            // too, that signs out; a blip doesn't.
            auth.expireIDToken()
        case .offline?:
            isOffline = true
        default:
            break
        }
    }

    static func message(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

//
//  DroneControllerView.swift
//  MercyDrones — fly one drone by hand through AWS
//
//  Pick a drone, then fly it with two sticks (Mode 2 layout):
//    left stick   up/down = climb/descend   left/right = turn
//    right stick  up/down = forward/back    left/right = slide left/right
//  plus Take off, Land, Stop (hover) and Return home.
//
//  Every input is an HTTPS request to the drone-control API (DroneControl.swift),
//  which publishes it to the drone over AWS IoT Core and logs it in DynamoDB and
//  CloudWatch. The list at the bottom reads that log back, with each drone's ack.
//
//  Safety: a held stick is re-sent every 250 ms and each input only lasts 1 s on
//  the drone, so if the app, the phone's signal or AWS goes away the drone stops
//  and hovers by itself. Letting go of both sticks sends Stop right away.
//

import SwiftUI

// MARK: - Model

@MainActor
final class DroneControllerModel: ObservableObject {
    @Published var settings: CloudSettings
    @Published private(set) var session: CognitoSession?
    @Published private(set) var drones: [ControlledDrone] = []
    @Published var selectedId: String?
    @Published private(set) var commands: [CommandRecord] = []
    @Published private(set) var lastSent: SentCommand?
    @Published var error: String?
    @Published private(set) var loading = false

    /// Stick positions, -1…1, up and right positive.
    @Published private(set) var left: CGVector = .zero   // dx = yaw, dy = up
    @Published private(set) var right: CGVector = .zero  // dx = right, dy = forward
    @Published var speedMps: Double = 4
    @Published var takeoffAltM: Double = 10

    let auth: CognitoAuth
    private var link: DroneControlLink
    private var stickLoop: Task<Void, Never>?

    static let stickInterval: Duration = .milliseconds(250)
    static let moveDurationMs = 1000

    init() {
        let settings = CloudSettings.load()
        let auth = CognitoAuth(settings: settings)
        self.settings = settings
        self.auth = auth
        self.session = auth.session
        self.link = CloudDroneControl(auth: auth)
    }

    var selected: ControlledDrone? { drones.first { $0.id == selectedId } }
    var isConfigured: Bool { settings.isComplete }
    var canFly: Bool { session?.isPilot == true && selected?.online == true }
    var sticksActive: Bool { left != .zero || right != .zero }

    // MARK: Sign-in

    func applySettings(_ new: CloudSettings) {
        if new != settings { signOut() }
        settings = new
        new.save()
        auth.settings = new
    }

    func signIn(email: String, password: String) async throws {
        session = try await auth.signIn(email: email, password: password)
        await refresh()
    }

    func setNewPassword(_ password: String) async throws {
        session = try await auth.setNewPassword(password)
        await refresh()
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
        releaseSticks()
        auth.signOut()
        session = nil
        drones = []
        commands = []
    }

    // MARK: Polling

    /// Keeps the drone list and command log fresh while the screen is open.
    func follow() async {
        while !Task.isCancelled {
            if session != nil { await refresh() }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func refresh() async {
        guard session != nil, isConfigured else { return }
        loading = drones.isEmpty
        defer { loading = false }
        do {
            drones = try await link.drones()
            if selectedId == nil || !drones.contains(where: { $0.id == selectedId }) {
                selectedId = drones.first(where: \.online)?.id ?? drones.first?.id
            }
            if let id = selectedId {
                commands = try await link.recentCommands(for: id, limit: 25)
            }
            if error == CloudError.signedOut.errorDescription { error = nil }
        } catch {
            report(error)
        }
    }

    func select(_ id: String) {
        guard id != selectedId else { return }
        releaseSticks()
        selectedId = id
        commands = []
        Task { await refresh() }
    }

    // MARK: Commands

    func send(_ command: DroneCommand, to droneId: String? = nil) async {
        guard let id = droneId ?? selectedId else { return }
        do {
            lastSent = try await link.send(command, to: id)
            if error != nil { error = nil }
        } catch {
            report(error)
        }
    }

    /// A button command: send, then show its row (and ack) straight away.
    func tap(_ command: DroneCommand) {
        releaseSticks(sendStop: false)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        Task {
            await send(command)
            await refresh()
        }
    }

    // MARK: Sticks

    func moveLeft(_ value: CGVector) { left = value; sticksChanged() }
    func moveRight(_ value: CGVector) { right = value; sticksChanged() }

    private func sticksChanged() {
        guard canFly, sticksActive, stickLoop == nil else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        stickLoop = Task { [weak self] in await self?.flyWhileHeld() }
    }

    /// Sends the stick position every 250 ms while either stick is off center,
    /// then one Stop when both are released. Requests go one after another, so
    /// they reach AWS in order.
    private func flyWhileHeld() async {
        while !Task.isCancelled {
            let started = ContinuousClock.now
            guard sticksActive else { break }
            await send(.move(forward: Self.round(right.dy), right: Self.round(right.dx),
                             up: Self.round(left.dy), yaw: Self.round(left.dx),
                             speedMps: speedMps.rounded(), durationMs: Self.moveDurationMs))
            try? await Task.sleep(until: started + Self.stickInterval, clock: .continuous)
        }
        stickLoop = nil
        if !Task.isCancelled { await send(.hover) }
    }

    /// Centers both sticks; the drone holds position.
    func releaseSticks(sendStop: Bool = true) {
        let wasFlying = stickLoop != nil
        let droneId = selectedId // the drone being flown, even if the selection changes next
        stickLoop?.cancel()
        stickLoop = nil
        left = .zero
        right = .zero
        if wasFlying && sendStop { Task { await send(.hover, to: droneId) } }
    }

    private static func round(_ value: CGFloat) -> Double {
        (Double(value) * 20).rounded() / 20 // 0.05 steps: steady values, a readable log
    }

    private func report(_ error: Error) {
        switch error as? CloudError {
        case .signedOut?:
            session = nil
        case .server(401, _)?:
            auth.signOut()
            session = nil
        default:
            break
        }
        self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

// MARK: - Screen

struct DroneControllerView: View {
    @StateObject private var model = DroneControllerModel()
    /// Which tab the AWS sheet opens on; nil = closed.
    @State private var signInSheet: SignInStart?
    @State private var confirmingTakeoff = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !model.isConfigured || model.session == nil {
                    ConnectCard(configured: model.isConfigured,
                                signIn: { signInSheet = .signIn },
                                createAccount: { signInSheet = .create })
                } else {
                    accountRow
                    if let error = model.error { ErrorBanner(text: error) }
                    dronePicker
                    if let drone = model.selected {
                        TelemetryCard(drone: drone)
                        actions(for: drone)
                        CommandLogCard(commands: model.commands, lastSent: model.lastSent)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle("Controller")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .safeAreaInset(edge: .bottom) {
            if model.session != nil, model.selected != nil { stickPanel }
        }
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { signInSheet = .signIn } label: { Image(systemName: "cloud") }
                    .accessibilityLabel("AWS settings")
            }
        }
        .sheet(item: $signInSheet) { start in
            CloudSignInSheet(model: model, startCreating: start == .create)
        }
        .confirmationDialog("Take off to \(Int(model.takeoffAltM)) m?", isPresented: $confirmingTakeoff,
                            titleVisibility: .visible) {
            Button("Take off") { model.tap(.takeoff(altM: model.takeoffAltM)) }
        } message: {
            Text("Check that people are clear of the propellers.")
        }
        .task { await model.follow() }
        .onDisappear { model.releaseSticks() }
    }

    private var accountRow: some View {
        HStack(spacing: 8) {
            Image(systemName: model.session?.isPilot == true ? "person.badge.key.fill" : "eye")
                .foregroundColor(model.session?.isPilot == true ? Theme.green : Theme.warning)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.session?.email ?? "").font(.subheadline.weight(.semibold)).foregroundColor(Theme.textPrimary)
                Text(model.session?.roleName ?? "").font(.caption).foregroundColor(Theme.textSecondary)
            }
            Spacer()
            Text("AWS \(model.settings.region)")
                .font(.caption.monospaced())
                .foregroundColor(Theme.textSecondary)
        }
        .padding(.top, 4)
    }

    @ViewBuilder private var dronePicker: some View {
        SectionHeader(title: "Drone", trailing: model.loading ? "loading…" : "\(model.drones.count) registered")
        if model.drones.isEmpty && !model.loading {
            EmptyStateCard(icon: "antenna.radiowaves.left.and.right",
                           title: "No drones registered",
                           message: "Register one with npm run register-drone -- SIM-01 in backend/, then start it with python sim.py SIM-01 --manual.")
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(model.drones) { drone in
                        DroneChip(drone: drone, selected: drone.id == model.selectedId) { model.select(drone.id) }
                    }
                }
            }
        }
    }

    @ViewBuilder private func actions(for drone: ControlledDrone) -> some View {
        SectionHeader(title: "Flight", trailing: model.canFly ? nil : (model.session?.isPilot == true ? "drone offline" : "pilots only"))
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
            if drone.isAirborne {
                FlightButton(title: "Land", icon: "arrow.down.to.line", color: Theme.blue) { model.tap(.land) }
                FlightButton(title: "Return home", icon: "house.fill", color: Theme.blue) { model.tap(.returnHome) }
            } else {
                FlightButton(title: "Take off · \(Int(model.takeoffAltM)) m", icon: "arrow.up.to.line", color: Theme.green) {
                    confirmingTakeoff = true
                }
                Stepper("Altitude", value: $model.takeoffAltM, in: 5...120, step: 5)
                    .labelsHidden()
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(Theme.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.border, lineWidth: 1))
                    .accessibilityLabel("Takeoff altitude")
            }
        }
        .disabled(!model.canFly)
        .opacity(model.canFly ? 1 : 0.45)

        Button { model.tap(.hover) } label: {
            Label("STOP · hover in place", systemImage: "hand.raised.fill")
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 52)
                .foregroundColor(.white)
                .background(Theme.danger)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .disabled(!model.canFly || !drone.isAirborne)
        .opacity(model.canFly && drone.isAirborne ? 1 : 0.45)
    }

    private var stickPanel: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "tortoise").foregroundColor(Theme.textSecondary)
                Slider(value: $model.speedMps, in: 1...10, step: 1)
                Image(systemName: "hare").foregroundColor(Theme.textSecondary)
                Text("\(Int(model.speedMps)) m/s")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .frame(width: 52, alignment: .trailing)
            }
            HStack(alignment: .top) {
                ControlStick(value: model.left, label: "Climb · Turn",
                             hints: ("arrow.up", "arrow.down", "arrow.counterclockwise", "arrow.clockwise"),
                             onChange: model.moveLeft)
                Spacer(minLength: 12)
                ControlStick(value: model.right, label: "Move",
                             hints: ("arrow.up", "arrow.down", "arrow.left", "arrow.right"),
                             onChange: model.moveRight)
            }
            .disabled(!model.canFly || model.selected?.isAirborne != true)
            .opacity(model.canFly && model.selected?.isAirborne == true ? 1 : 0.4)
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .background(.ultraThinMaterial)
    }
}

// MARK: - Pieces

/// A spring-centered thumbstick. Reports -1…1 on each axis, up and right positive.
struct ControlStick: View {
    let value: CGVector
    let label: String
    let hints: (up: String, down: String, left: String, right: String)
    let onChange: @MainActor (CGVector) -> Void

    @Environment(\.isEnabled) private var isEnabled
    private let size: CGFloat = 150
    private let knob: CGFloat = 58
    private let deadZone: CGFloat = 0.08

    var body: some View {
        let travel = (size - knob) / 2
        VStack(spacing: 6) {
            ZStack {
                Circle().fill(Theme.surfaceAlt)
                Circle().stroke(Theme.border, lineWidth: 1.5)
                Rectangle().fill(Theme.border).frame(width: 1, height: size - 24)
                Rectangle().fill(Theme.border).frame(width: size - 24, height: 1)
                hint(hints.up).offset(y: -size / 2 + 14)
                hint(hints.down).offset(y: size / 2 - 14)
                hint(hints.left).offset(x: -size / 2 + 14)
                hint(hints.right).offset(x: size / 2 - 14)
                Circle()
                    .fill(Theme.brandGradient)
                    .frame(width: knob, height: knob)
                    .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                    .offset(x: value.dx * travel, y: -value.dy * travel)
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        guard isEnabled else { return }
                        var x = drag.translation.width / travel
                        var y = -drag.translation.height / travel
                        let length = hypot(x, y)
                        if length > 1 { x /= length; y /= length }
                        if hypot(x, y) < deadZone { x = 0; y = 0 }
                        onChange(CGVector(dx: x, dy: y))
                    }
                    .onEnded { _ in onChange(.zero) }
            )
            .animation(.interactiveSpring(response: 0.18, dampingFraction: 0.7), value: value)
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityValue(String(format: "%.0f%% up, %.0f%% right", value.dy * 100, value.dx * 100))

            Text(label.uppercased())
                .font(.caption2.weight(.semibold))
                .tracking(0.6)
                .foregroundColor(Theme.textSecondary)
        }
    }

    private func hint(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.caption2.weight(.bold)).foregroundColor(Theme.textSecondary.opacity(0.7))
    }
}

private struct ConnectCard: View {
    let configured: Bool
    let signIn: () -> Void
    let createAccount: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            EmptyStateCard(icon: "gamecontroller",
                           title: configured ? "Sign in to fly" : "Connect to AWS",
                           message: configured
                               ? "Sign in or create a MercyDrones account. Pilots fly; everyone else can watch. Every command is sent through AWS and logged there."
                               : "Enter the DroneApiId and UserPoolClientId that cdk deploy printed, then sign in.")
            Button(action: signIn) {
                ActionLabel(title: configured ? "Sign in" : "Set up AWS", icon: "cloud")
            }
            if configured {
                Button(action: createAccount) {
                    ActionLabel(title: "Create account", icon: "person.badge.plus", style: .secondary)
                }
            }
        }
        .padding(.top, 8)
    }
}

private struct ErrorBanner: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(text).font(.subheadline)
            Spacer(minLength: 0)
        }
        .foregroundColor(Theme.danger)
        .padding(12)
        .background(Theme.danger.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct DroneChip: View {
    let drone: ControlledDrone
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Circle().fill(drone.online ? Theme.green : Theme.textSecondary).frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 1) {
                    Text(drone.droneId).font(.subheadline.weight(.semibold).monospaced())
                    Text(drone.statusText).font(.caption2)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .foregroundColor(selected ? .white : Theme.textPrimary)
            .background(selected ? Theme.blue : Theme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(selected ? Theme.blue : Theme.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(drone.droneId), \(drone.statusText)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct TelemetryCard: View {
    let drone: ControlledDrone

    var body: some View {
        Card {
            HStack {
                Text(drone.droneId).font(.headline.monospaced()).foregroundColor(Theme.textPrimary)
                StatusPill(text: drone.statusText, color: drone.online ? (drone.isAirborne ? Theme.green : Theme.blue) : Theme.textSecondary)
                Spacer()
                if let seen = drone.lastSeen {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text("updated \(max(0, Int(context.date.timeIntervalSince(seen))))s ago")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(Theme.textSecondary)
                    }
                }
            }
            HStack(spacing: 0) {
                readout("ALT", drone.altM.map { String(format: "%.1f m", $0) })
                readout("SPEED", drone.speedMps.map { String(format: "%.1f m/s", $0) })
                VStack(spacing: 4) {
                    HStack(spacing: 4) {
                        Image(systemName: "location.north.fill")
                            .font(.caption)
                            .rotationEffect(.degrees(drone.headingDeg ?? 0))
                            .foregroundColor(Theme.blue)
                        Text(drone.headingDeg.map { "\(Int($0))°" } ?? "—")
                            .font(.title3.monospacedDigit().weight(.semibold))
                    }
                    Text("HEADING").font(.caption2.weight(.semibold)).foregroundColor(Theme.textSecondary)
                }
                .frame(maxWidth: .infinity)
                readout("BATTERY", drone.battery.map { "\(Int($0))%" }, warn: (drone.battery ?? 100) < 30)
            }
            if let lat = drone.lat, let lon = drone.lon {
                Text(String(format: "%.5f, %.5f", lat, lon))
                    .font(.caption.monospaced())
                    .foregroundColor(Theme.textSecondary)
            }
        }
    }

    private func readout(_ title: String, _ value: String?, warn: Bool = false) -> some View {
        VStack(spacing: 4) {
            Text(value ?? "—")
                .font(.title3.monospacedDigit().weight(.semibold))
                .foregroundColor(warn ? Theme.warning : Theme.textPrimary)
                .minimumScaleFactor(0.7)
                .lineLimit(1)
            Text(title).font(.caption2.weight(.semibold)).foregroundColor(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct CommandLogCard: View {
    let commands: [CommandRecord]
    let lastSent: SentCommand?

    var body: some View {
        SectionHeader(title: "Sent through AWS", trailing: lastSent.map { "topic \($0.topic)" })
        Card(padding: 10) {
            if commands.isEmpty {
                Text("Nothing sent to this drone yet. Each command shows up here once AWS has logged it, then turns green or red when the drone answers.")
                    .font(.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .padding(6)
            }
            ForEach(commands) { command in
                HStack(alignment: .top, spacing: 10) {
                    ackPill(command.ack)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(command.summary ?? command.type)
                            .font(.subheadline)
                            .foregroundColor(Theme.textPrimary)
                        if let reason = command.ack?.reason {
                            Text(reason).font(.caption).foregroundColor(Theme.danger)
                        }
                        Text(command.commandId)
                            .font(.caption2.monospaced())
                            .foregroundColor(Theme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 0)
                    if let created = command.createdAt {
                        Text(created, style: .time).font(.caption2).foregroundColor(Theme.textSecondary)
                    }
                }
                .padding(.vertical, 3)
                if command.id != commands.last?.id { Divider() }
            }
        }
        Text("Logged in DynamoDB (CommandLog) and CloudWatch (/mercydrones/drone-control, dashboard MercyDrones-DroneControl).")
            .font(.caption2)
            .foregroundColor(Theme.textSecondary)
    }

    private func ackPill(_ ack: CommandRecord.Ack?) -> some View {
        let (text, color): (String, Color) = switch ack?.result {
        case "accepted": ("OK", Theme.green)
        case "done":     ("DONE", Theme.green)
        case "rejected": ("NO", Theme.danger)
        case nil:        ("SENT", Theme.textSecondary)
        default:         (ack!.result.uppercased(), Theme.warning)
        }
        return StatusPill(text: text, color: color).frame(width: 52)
    }
}

private struct FlightButton: View {
    let title: String
    let icon: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 52)
                .foregroundColor(.white)
                .background(color)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - AWS sign-in

enum SignInStart: Identifiable {
    case signIn, create
    var id: Self { self }
}

struct CloudSignInSheet: View {
    private enum Mode: String, CaseIterable, Identifiable {
        case signIn = "Sign in"
        case create = "Create account"
        var id: Self { self }
    }

    @ObservedObject var model: DroneControllerModel
    var startCreating = false
    @Environment(\.dismiss) private var dismiss
    @State private var settings = CloudSettings.load()
    @State private var mode: Mode = .signIn
    @State private var email = ""
    @State private var password = ""
    @State private var teamCode = ""
    @State private var newPassword = ""
    @State private var code = ""
    @State private var needsNewPassword = false
    /// Set once Cognito has emailed a confirmation code: where it went.
    @State private var codeSentTo: String?
    @State private var working = false
    @State private var message: String?
    @State private var notice: String?

    /// What the password still lacks under Cognito's rule for this pool
    /// (backend/lib/mercydrones-stack.ts: 12+ characters, upper, lower, digit).
    private var passwordMissing: [String] {
        var missing: [String] = []
        if password.count < 12 {
            let more = 12 - password.count
            missing.append("\(more) more character\(more == 1 ? "" : "s")")
        }
        if !password.contains(where: \.isUppercase) { missing.append("an uppercase letter") }
        if !password.contains(where: \.isLowercase) { missing.append("a lowercase letter") }
        if !password.contains(where: \.isNumber) { missing.append("a number") }
        return missing
    }

    private var passwordOK: Bool { passwordMissing.isEmpty }

    var body: some View {
        NavigationStack {
            Form {
                if let session = model.session {
                    Section("Signed in") {
                        LabeledContent("Account", value: session.email)
                        LabeledContent("Role", value: session.roleName)
                        Button("Sign out", role: .destructive) { model.signOut() }
                    }
                } else if needsNewPassword {
                    newPasswordSection
                } else if let codeSentTo {
                    confirmSection(sentTo: codeSentTo)
                } else {
                    Section {
                        Picker("Mode", selection: $mode) {
                            ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                    }
                    switch mode {
                    case .signIn: signInSection
                    case .create: createSection
                    }
                }

                if let notice {
                    Section { Label(notice, systemImage: "envelope").foregroundColor(Theme.green) }
                }
                if let message {
                    Section { Text(message).foregroundColor(Theme.danger) }
                }

                awsSection
            }
            .navigationTitle(model.session == nil && mode == .create ? "Create account" : "AWS")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                if working { ToolbarItem(placement: .principal) { ProgressView() } }
            }
            .onChange(of: mode) { _, _ in message = nil }
            .onAppear { if startCreating { mode = .create } }
            .onChange(of: settings) { _, new in
                model.applySettings(CloudSettings(region: new.region.trimmingCharacters(in: .whitespaces),
                                                  apiId: new.apiId.trimmingCharacters(in: .whitespaces),
                                                  clientId: new.clientId.trimmingCharacters(in: .whitespaces)))
            }
        }
    }

    // MARK: Sections

    private var emailField: some View {
        TextField("Email", text: $email)
            .textContentType(.username)
            .keyboardType(.emailAddress)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
    }

    private var teamCodeField: some View {
        TextField("Team code (optional)", text: $teamCode)
            .textInputAutocapitalization(.characters)
            .autocorrectionDisabled()
    }

    private var signInSection: some View {
        Section {
            emailField
            SecureField("Password", text: $password)
                .textContentType(.password)
            Button("Sign in") { run { try await model.signIn(email: email, password: password) } }
                .disabled(email.isEmpty || password.isEmpty || !settings.isComplete || working)
        } footer: {
            Text("Only pilots can fly; everyone else can watch. New here? Choose Create account.")
        }
    }

    private var createSection: some View {
        Section {
            emailField
            SecureField("Password", text: $password)
                .textContentType(.newPassword)
            if !password.isEmpty {
                Label(passwordOK ? "Password is good" : "Still needs " + passwordMissing.formatted(.list(type: .and)),
                      systemImage: passwordOK ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .font(.footnote)
                    .foregroundColor(passwordOK ? Theme.green : Theme.warning)
            }
            teamCodeField
            Button("Create account") {
                run(dismissing: false) {
                    codeSentTo = try await model.signUp(email: email, password: password, teamCode: teamCode)
                    notice = nil
                }
            }
            .disabled(!email.contains("@") || !passwordOK || !settings.isComplete || working)
        } footer: {
            Text("Password: at least 12 characters, with an uppercase letter, a lowercase letter and a number.\n\nTeam code: ask your team lead. With it, your account can fly drones; without it, you can watch but not fly.")
        }
    }

    private func confirmSection(sentTo: String) -> some View {
        Section {
            TextField("6-digit code", text: $code)
                .textContentType(.oneTimeCode)
                .keyboardType(.numberPad)
            teamCodeField
            if password.isEmpty {
                SecureField("Password", text: $password).textContentType(.password)
            }
            Button("Confirm and sign in") {
                run {
                    try await model.confirmSignUp(email: email, code: code, teamCode: teamCode, password: password)
                }
            }
            .disabled(code.count < 6 || password.isEmpty || working)
            Button("Send a new code") {
                run(dismissing: false) {
                    try await model.resendCode(email: email)
                    notice = "New code sent to \(sentTo)."
                }
            }
            .disabled(working)
            Button("Use a different email") {
                codeSentTo = nil
                code = ""
                notice = nil
                message = nil
            }
        } header: {
            Text("Check your email")
        } footer: {
            Text("We sent a 6-digit code to \(sentTo). It can take a minute; check spam too.")
        }
    }

    private var newPasswordSection: some View {
        Section {
            SecureField("New password (12+ characters)", text: $newPassword)
                .textContentType(.newPassword)
            Button("Set password and sign in") { run { try await model.setNewPassword(newPassword) } }
                .disabled(newPassword.count < 12 || working)
        } header: {
            Text("Choose a new password")
        } footer: {
            Text("Your account was created with a temporary password.")
        }
    }

    private var awsSection: some View {
        Section {
            LabeledContent("Region") {
                TextField("us-east-2", text: $settings.region)
            }
            LabeledContent("DroneApiId") {
                TextField("from cdk deploy", text: $settings.apiId)
            }
            LabeledContent("UserPoolClientId") {
                TextField("from cdk deploy", text: $settings.clientId)
            }
        } header: {
            Text("AWS")
        } footer: {
            Text("Printed as outputs by `npx cdk deploy` in backend/. To build them into the app, put them in Secrets.xcconfig (see backend/README.md).")
        }
        .textFieldStyle(.plain)
        .multilineTextAlignment(.trailing)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
    }

    private func run(dismissing: Bool = true, _ work: @escaping () async throws -> Void) {
        working = true
        message = nil
        Task {
            defer { working = false }
            do {
                try await work()
                if dismissing { dismiss() }
            } catch CloudError.newPasswordRequired {
                needsNewPassword = true
            } catch CloudError.notConfirmed {
                // Signed up earlier but never entered the emailed code.
                codeSentTo = email
                message = CloudError.notConfirmed.errorDescription
            } catch {
                message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }
}

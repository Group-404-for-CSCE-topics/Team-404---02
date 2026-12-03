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

    let account: CloudAccount
    private var link: DroneControlLink
    private var stickLoop: Task<Void, Never>?

    static let stickInterval: Duration = .milliseconds(250)
    static let moveDurationMs = 1000

    init(account: CloudAccount) {
        self.account = account
        self.link = CloudDroneControl(api: account.api)
    }

    var selected: ControlledDrone? { drones.first { $0.id == selectedId } }
    var isSignedIn: Bool { account.isSignedIn && account.isConfigured }
    var sticksActive: Bool { left != .zero || right != .zero }

    /// This responder holds the selected drone through an Emergency takeover.
    var hasTakenOver: Bool {
        guard let takeover = selected?.takeover, let me = account.profile else { return false }
        return takeover.holder == me.username || takeover.byEmail == me.email
    }

    /// A commander other than this responder has the selected drone.
    var takenOverByOther: DroneTakeover? {
        guard let takeover = selected?.takeover, !hasTakenOver else { return nil }
        return takeover
    }

    /// Same rule as the backend: pilots fly unless a commander has taken over;
    /// commanders fly only the drone they took over.
    var canFly: Bool {
        guard selected?.online == true else { return false }
        if hasTakenOver { return account.can(.takeover) }
        return account.profile?.isPilot == true && takenOverByOther == nil
    }

    var flightBlockedReason: String? {
        guard !canFly else { return nil }
        if let other = takenOverByOther { return "taken over by \(other.byEmail)" }
        if account.profile?.isPilot != true { return account.can(.takeover) ? "commanders: use takeover" : "pilots only" }
        return selected?.online == true ? nil : "drone offline"
    }

    func signOut() {
        releaseSticks()
        account.signOut()
        drones = []
        commands = []
    }

    // MARK: Polling

    /// Keeps the drone list and command log fresh while the screen is open.
    func follow() async {
        while !Task.isCancelled {
            if isSignedIn { await refresh() }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func refresh() async {
        guard isSignedIn else { return }
        if account.profile == nil { await account.refreshProfile() }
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
            if error == CloudError.signedOut.errorDescription || error == CloudError.offline.errorDescription { error = nil }
            account.markOnline()
            // A commander took over while this pilot's sticks were held: let go at once.
            if takenOverByOther != nil, stickLoop != nil { releaseSticks(sendStop: false) }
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

    // MARK: Emergency takeover (commanders)

    func takeOver() {
        guard let id = selectedId else { return }
        releaseSticks(sendStop: false)
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        Task {
            do {
                try await link.takeOver(id)
                error = nil
            } catch {
                report(error)
            }
            await refresh()
        }
    }

    func releaseControl() {
        guard let id = selectedId else { return }
        releaseSticks()
        Task {
            do {
                try await link.release(id)
                error = nil
            } catch {
                report(error)
            }
            await refresh()
        }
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
        account.handle(error)
        if case .server(409, _)? = error as? CloudError { releaseSticks(sendStop: false) }
        self.error = CloudAccount.message(error)
    }
}

// MARK: - Screen

struct DroneControllerView: View {
    @StateObject private var model: DroneControllerModel
    @ObservedObject private var account: CloudAccount
    /// Which tab the AWS sheet opens on; nil = closed.
    @State private var signInSheet: SignInStart?
    @State private var confirmingTakeoff = false
    @State private var confirmingTakeover = false

    init(account: CloudAccount) {
        self.account = account
        _model = StateObject(wrappedValue: DroneControllerModel(account: account))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !account.isConfigured || !account.isSignedIn {
                    ConnectCard(configured: account.isConfigured,
                                signIn: { signInSheet = .signIn },
                                createAccount: { signInSheet = .create })
                } else {
                    accountRow
                    if let error = model.error { ErrorBanner(text: error) }
                    dronePicker
                    if let drone = model.selected {
                        TelemetryCard(drone: drone)
                        takeoverCard(for: drone)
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
            if account.isSignedIn, model.selected != nil { stickPanel }
        }
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { signInSheet = .signIn } label: { Image(systemName: "cloud") }
                    .accessibilityLabel("AWS settings")
            }
        }
        .sheet(item: $signInSheet) { start in
            CloudSignInSheet(startCreating: start == .create)
                .environmentObject(account)
        }
        .confirmationDialog("Take over \(model.selectedId ?? "this drone")?", isPresented: $confirmingTakeover,
                            titleVisibility: .visible) {
            Button("Emergency takeover", role: .destructive) { model.takeOver() }
        } message: {
            Text("The drone stops and hovers now. Only you can fly it until you release it; the pilot's commands are refused. This is logged as urgent.")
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
            let role = account.role
            Image(systemName: role?.icon ?? "eye")
                .foregroundColor(role?.color ?? Theme.warning)
            VStack(alignment: .leading, spacing: 1) {
                Text(account.session?.email ?? "").font(.subheadline.weight(.semibold)).foregroundColor(Theme.textPrimary)
                Text(role.map { "\($0.title)\(account.profile?.isPilot == true && $0 != .pilot ? " · Pilot" : "")" } ?? "No team role (watch only)")
                    .font(.caption).foregroundColor(Theme.textSecondary)
            }
            Spacer()
            if account.isOffline { OfflineBadge(lastOnline: account.lastOnline) }
            Text("AWS \(account.settings.region)")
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
                           message: "Register one with npm run register-drone -- SIM-01 in backend/, then start it with python sim.py SIM-01 --home <your lat,lon> --manual.")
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

    /// Who holds the drone, and the commanders' Emergency takeover / release.
    @ViewBuilder private func takeoverCard(for drone: ControlledDrone) -> some View {
        if model.hasTakenOver {
            TakeoverBanner(icon: "exclamationmark.shield.fill", color: Theme.danger,
                           title: "You have control of \(drone.droneId)",
                           detail: "Emergency takeover since \(drone.takeover?.since.formatted(date: .omitted, time: .standard) ?? "—"). Pilots' commands are refused.") {
                Button { model.releaseControl() } label: {
                    ActionLabel(title: "Release control to pilots", icon: "arrow.uturn.backward", style: .secondary)
                }
            }
        } else if let other = model.takenOverByOther {
            TakeoverBanner(icon: "lock.fill", color: Theme.warning,
                           title: "Control taken by \(other.byEmail)",
                           detail: "\(other.roleTitle) · Emergency takeover since \(other.since.formatted(date: .omitted, time: .standard)). Your commands are refused until it's released.") {
                if account.can(.takeover) {
                    Button { model.releaseControl() } label: {
                        ActionLabel(title: "Release their takeover", icon: "lock.open", style: .secondary)
                    }
                }
            }
        } else if account.can(.takeover) {
            Button { confirmingTakeover = true } label: {
                Label("Emergency takeover", systemImage: "exclamationmark.shield.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .foregroundColor(Theme.danger)
                    .background(Theme.danger.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.danger, lineWidth: 1.5))
            }
            .disabled(!drone.online)
            .opacity(drone.online ? 1 : 0.45)
            .accessibilityHint("Stops the drone and gives you sole control")
        }
    }

    @ViewBuilder private func actions(for drone: ControlledDrone) -> some View {
        SectionHeader(title: "Flight", trailing: model.flightBlockedReason)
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
                               ? "Sign in or create a MercyDrones account. Pilots fly; commanders can take over in an emergency. Every command is sent through AWS and logged there."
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

private struct TakeoverBanner<Actions: View>: View {
    let icon: String
    let color: Color
    let title: String
    let detail: String
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon).font(.title3).foregroundColor(color)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.subheadline.weight(.semibold)).foregroundColor(Theme.textPrimary)
                    Text(detail).font(.caption).foregroundColor(Theme.textSecondary)
                }
                Spacer(minLength: 0)
            }
            actions
        }
        .padding(12)
        .background(color.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(color.opacity(0.6), lineWidth: 1))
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

    @EnvironmentObject private var model: CloudAccount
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
                        LabeledContent("Role", value: model.role?.title ?? "No team role")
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
        TextField("Team code (XXXX-XXXX)", text: $teamCode)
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
            Text("Your role comes from your team: pilots fly, commanders run the incident. New here? Choose Create account.")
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
            Text("Password: at least 12 characters, with an uppercase letter, a lowercase letter and a number.\n\nTeam code: ask a commander. It puts you on the team as a pilot or responder. Without one you can sign in, but you won't see incident data until you join with a code.")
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

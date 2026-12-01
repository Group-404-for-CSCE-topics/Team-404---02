//
//  IncidentViews.swift
//  MercyDrones — the incident clock, Start/End incident, and missions
//
//  Only the Incident Commander sees Start incident and End incident. Everyone
//  on the team sees the same running T+ clock (corrected to AWS's time, see
//  IncidentSession.swift) and the incident's missions.
//

import SwiftUI

/// The running clock for the incident report: "T+00:18:42".
struct IncidentClockText: View {
    @EnvironmentObject private var incidents: IncidentStore
    var font: Font = .system(size: 40, weight: .bold, design: .rounded)

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            Text(incidents.elapsed(atDeviceTime: context.date).map(IncidentClock.format) ?? "T+—")
                .font(font.monospacedDigit())
                .foregroundColor(Theme.textPrimary)
                .contentTransition(.numericText())
                .accessibilityLabel(incidents.elapsed(atDeviceTime: context.date).map { "Elapsed \($0 / 3600) hours \(($0 / 60) % 60) minutes \($0 % 60) seconds" } ?? "No incident")
        }
    }
}

/// Top of the Map tab: the incident and its clock, or how to get one going.
struct IncidentStatusCard: View {
    @EnvironmentObject private var incidents: IncidentStore
    @EnvironmentObject private var account: CloudAccount
    @EnvironmentObject private var store: PrototypeStore
    @EnvironmentObject private var location: LocationService
    @State private var starting = false
    @State private var signingIn = false
    @State private var working = false
    @State private var message: String?

    var body: some View {
        Card {
            if account.isSignedIn && account.isOffline {
                OfflineBadge(lastOnline: account.lastOnline)
            }
            // Hidden only from an account known to have no team role.
            if let incident = incidents.current, !(account.profile != nil && !account.isOnTeam) {
                // The incident saved on this phone keeps its clock with no signal, and even signed out.
                incidentBody(incident)
                if !account.isSignedIn {
                    Button { signingIn = true } label: {
                        ActionLabel(title: "Sign in to sync", icon: "cloud", style: .secondary)
                    }
                }
            } else if !account.isSignedIn {
                header(icon: "person.crop.circle.badge.questionmark", color: Theme.textSecondary,
                       title: "Sign in to follow the incident",
                       detail: "The incident clock, missions and the shared map come from AWS.")
                Button { signingIn = true } label: { ActionLabel(title: "Sign in", icon: "cloud", style: .secondary) }
            } else if account.profile != nil && !account.isOnTeam {
                header(icon: "person.badge.plus", color: Theme.warning,
                       title: "Join the team to see the incident",
                       detail: "Ask a commander for a team code, then enter it on the Team tab.")
                Button { store.selectedTab = .team } label: { ActionLabel(title: "Enter team code", icon: "key", style: .secondary) }
            } else {
                header(icon: "flag", color: Theme.textSecondary,
                       title: "No active incident",
                       detail: account.can(.declareIncident)
                           ? "Start the incident to begin the clock for the report. Everyone on the team sees it."
                           : "The Incident Commander starts the incident; the clock appears here for everyone.")
                if account.can(.declareIncident) { startButton }
            }
            if let message = message ?? incidents.error {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(Theme.danger)
            }
        }
        .sheet(isPresented: $starting) {
            StartIncidentSheet()
                .environmentObject(incidents)
                .environmentObject(account)
                .environmentObject(location)
        }
        .sheet(isPresented: $signingIn) {
            CloudSignInSheet().environmentObject(account)
        }
    }

    @ViewBuilder private func incidentBody(_ incident: Incident) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    StatusPill(text: incident.isActive ? "ACTIVE" : "CLOSED",
                               color: incident.isActive ? Theme.danger : Theme.textSecondary)
                    Text(incident.incidentType.title).font(.caption.weight(.semibold)).foregroundColor(Theme.textSecondary)
                }
                Text(incident.name).font(.headline).foregroundColor(Theme.textPrimary)
                Text("Started \(incident.startedAt.formatted(date: .abbreviated, time: .standard))\(incident.declaredByEmail.map { " · \($0)" } ?? "")")
                    .font(.caption)
                    .foregroundColor(Theme.textSecondary)
                if let closed = incident.closedAt {
                    Text("Closed \(closed.formatted(date: .omitted, time: .standard))")
                        .font(.caption)
                        .foregroundColor(Theme.textSecondary)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: incident.incidentType.icon)
                .font(.title2)
                .foregroundColor(incident.isActive ? Theme.danger : Theme.textSecondary)
        }
        IncidentClockText()
        if incident.isActive, account.can(.closeIncident) {
            if account.isOffline {
                // Ending needs AWS so every phone agrees; don't let it fail silently.
                ActionLabel(title: "End incident · needs signal", icon: "wifi.slash", style: .secondary)
                    .opacity(0.6)
                    .accessibilityLabel("End incident, waiting for signal")
            } else {
                HoldToConfirmButton(title: working ? "Ending…" : "Hold to end incident",
                                    color: Theme.danger,
                                    confirmedTitle: "Ending incident…") {
                    run { try await incidents.close() }
                }
            }
        } else if !incident.isActive, account.can(.declareIncident) {
            startButton
        }
    }

    private var startButton: some View {
        Button { starting = true } label: {
            ActionLabel(title: account.isOffline ? "Start incident · needs signal" : "Start incident",
                        icon: account.isOffline ? "wifi.slash" : "flag.fill")
        }
        .disabled(account.isOffline)
        .opacity(account.isOffline ? 0.6 : 1)
    }

    private func header(icon: String, color: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundColor(color)
                .frame(width: 40, height: 40)
                .background(color.opacity(0.12))
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline).foregroundColor(Theme.textPrimary)
                Text(detail).font(.caption).foregroundColor(Theme.textSecondary)
            }
        }
    }

    private func run(_ work: @escaping () async throws -> Void) {
        working = true
        message = nil
        Task {
            defer { working = false }
            do { try await work() } catch { message = CloudAccount.message(error) }
        }
    }
}

/// "Offline · last synced 3 min ago". Work keeps going on the phone and syncs
/// when the signal comes back; nobody is signed out.
struct OfflineBadge: View {
    let lastOnline: Date?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "wifi.slash")
            if let lastOnline {
                Text("Offline · last synced ") + Text(lastOnline, style: .relative) + Text(" ago")
            } else {
                Text("Offline · waiting for signal")
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundColor(Theme.warning)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Theme.warning.opacity(0.12), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Your work is saved on this phone and syncs when you're back online")
    }
}

/// The Incident Commander declares the incident where they are standing.
struct StartIncidentSheet: View {
    @EnvironmentObject private var incidents: IncidentStore
    @EnvironmentObject private var location: LocationService
    @Environment(\.dismiss) private var dismiss
    @State private var type: IncidentType = .wildfire
    @State private var name = ""
    @State private var working = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Incident type") {
                    Picker("Type", selection: $type) {
                        ForEach(IncidentType.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                Section {
                    TextField("Name (optional), e.g. Ridge Road fire", text: $name)
                } footer: {
                    Text("Left empty, it's named after the type and date.")
                }
                Section {
                    if let here = location.current {
                        LabeledContent("Location", value: String(format: "%.5f, %.5f", here.latitude, here.longitude))
                        if let accuracy = location.accuracyM {
                            LabeledContent("Accuracy", value: "±\(Int(accuracy)) m")
                        }
                    } else {
                        Label(location.access == .denied ? "Enable Location in Settings to start an incident here."
                                                         : "Finding your location…",
                              systemImage: "location.slash")
                            .foregroundColor(Theme.warning)
                    }
                } header: {
                    Text("Where")
                } footer: {
                    Text("The clock starts when you tap Start, by AWS's time, and every responder sees the same T+. Only you can end it.")
                }
                if let message {
                    Section { Text(message).foregroundColor(Theme.danger) }
                }
            }
            .navigationTitle("Start incident")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working {
                        ProgressView()
                    } else {
                        Button("Start") { start() }
                            .fontWeight(.bold)
                            .disabled(location.current == nil)
                    }
                }
            }
        }
    }

    private func start() {
        guard let here = location.current else { return }
        working = true
        message = nil
        Task {
            defer { working = false }
            do {
                try await incidents.declare(name: name.trimmingCharacters(in: .whitespaces), type: type, origin: here)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                dismiss()
            } catch {
                message = CloudAccount.message(error)
            }
        }
    }
}

/// The incident's active missions, newest first. Commanders can end one; an
/// ended mission leaves this list (its search area stays on the map, and the
/// end is in Alerts & log).
struct MissionsSection: View {
    @EnvironmentObject private var incidents: IncidentStore
    @EnvironmentObject private var account: CloudAccount
    @State private var ending: Mission?
    @State private var message: String?

    private var missions: [Mission] {
        incidents.activeMissions.sorted { $0.launchedAt > $1.launchedAt }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !missions.isEmpty { list }
        }
        .confirmationDialog("End \(ending?.name ?? "mission")?", isPresented: Binding(get: { ending != nil }, set: { if !$0 { ending = nil } }),
                            titleVisibility: .visible) {
            Button("End mission", role: .destructive) {
                guard let mission = ending else { return }
                Task {
                    do { try await incidents.end(mission) } catch { message = CloudAccount.message(error) }
                }
            }
        } message: {
            Text("Its search area stays on the map. This is logged.")
        }
    }

    @ViewBuilder private var list: some View {
        SectionHeader(title: "Missions", trailing: "\(missions.count) active")
        ForEach(missions) { mission in
            Card(padding: 12) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: mission.noDrones ? "person.2.fill" : "airplane")
                        .foregroundColor(.white)
                        .frame(width: 36, height: 36)
                        .background(Color(hex: mission.area.colorHex))
                        .clipShape(Circle())
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(mission.name).font(.subheadline.weight(.semibold)).foregroundColor(Theme.textPrimary)
                            StatusPill(text: "Active", color: Theme.green)
                        }
                        Text(mission.crewText).font(.caption).foregroundColor(Theme.textSecondary)
                        Text("\(mission.elapsedSeconds.map { IncidentClock.format($0) + " · " } ?? "")launched \(mission.launchedAt.formatted(date: .omitted, time: .standard)) · \(MapGeometry.areaText(squareMeters: MapGeometry.area(of: mission.area.points)))")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(Theme.textSecondary)
                    }
                    Spacer(minLength: 0)
                }
                if account.can(.endMission) {
                    Button { ending = mission } label: {
                        ActionLabel(title: "End mission", icon: "stop.circle", style: .secondary)
                    }
                }
            }
        }
        if let message {
            Text(message).font(.caption).foregroundColor(Theme.danger)
        }
    }
}

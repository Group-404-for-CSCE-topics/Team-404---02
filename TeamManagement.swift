//
//  TeamManagement.swift
//  MercyDrones — Team tab: your role, the team, and team codes
//
//  Commanders (Incident Commander and Field Commander) see everyone's role
//  and can switch people between Pilot and Responder, and create and revoke
//  team codes. Only the Incident Commander can appoint or remove Field
//  Commanders, and the Incident Commander role itself is assigned outside the
//  app (backend/README.md). The backend enforces all of it
//  (backend/lambda/shared/roles.mjs); this screen only hides what you can't do.
//

import SwiftUI

// MARK: - Wire format (backend/lambda/incidents/handler.mjs)

struct TeamMember: Decodable, Identifiable, Equatable {
    let username: String
    let email: String
    let status: String
    let role: TeamRole?

    var id: String { username }
}

struct TeamCode: Decodable, Identifiable, Equatable {
    let id: String
    let role: TeamRole
    let createdByEmail: String?
    let createdAt: Date?
    let expiresAt: Date
    let uses: Int
    let maxUses: Int?
    let status: String
    /// Only in the reply that created it; never shown again.
    let code: String?

    var isActive: Bool { status == "active" }
    var usesText: String { maxUses.map { "\(uses)/\($0) used" } ?? "\(uses) used" }
    var statusText: String {
        switch status {
        case "active":  return "ends \(expiresAt.formatted(date: .abbreviated, time: .shortened))"
        case "expired": return "expired"
        case "revoked": return "revoked"
        case "used_up": return "used up"
        default:        return status
        }
    }
}

// MARK: - Screen

struct TeamView: View {
    @EnvironmentObject private var store: PrototypeStore
    @EnvironmentObject private var account: CloudAccount
    @AppStorage("appearance") private var appearance: Appearance = .system

    @State private var members: [TeamMember] = []
    @State private var codes: [TeamCode] = []
    @State private var loading = false
    @State private var message: String?
    @State private var signingIn = false
    @State private var creatingCode = false
    @State private var joinCode = ""
    @State private var joining = false
    @State private var pendingRole: (member: TeamMember, role: TeamRole)?
    @State private var revoking: TeamCode?

    private var subtitle: String {
        guard account.isSignedIn else { return "signed out" }
        if let role = account.role { return "you're \(role.title)" }
        if account.profile == nil { return account.profileError == nil ? "checking your role…" : "role unavailable" }
        return "no team role yet"
    }

    var body: some View {
        ScreenScaffold(title: "Team & roles", subtitle: subtitle) {
            youCard

            if let message {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(Theme.danger)
            }

            if account.can(.manageTeam) {
                teamSection
                codesSection
            } else if account.isOnTeam {
                rolesExplainer
            }

            SectionHeader(title: "Drone names")
            Card(padding: 4) {
                if store.drones.isEmpty {
                    Text("No drones connected yet.")
                        .font(.subheadline)
                        .foregroundColor(Theme.textSecondary)
                        .padding(12)
                }
                ForEach(store.drones) { drone in
                    Button { store.renaming = drone } label: {
                        HStack {
                            Image(systemName: "airplane").foregroundColor(Theme.blue)
                            Text(drone.name).font(.subheadline.weight(.semibold)).foregroundColor(Theme.textPrimary)
                            Text(drone.id).font(.caption.monospaced()).foregroundColor(Theme.textSecondary)
                            Spacer()
                            Text("Edit").font(.subheadline).foregroundColor(Theme.blue)
                        }
                        .padding(12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            Text("Callsigns are spoken over radio, so keep them short.")
                .font(.caption)
                .foregroundColor(Theme.textSecondary)

            SectionHeader(title: "Appearance")
            Picker("Appearance", selection: $appearance) {
                ForEach(Appearance.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
        } bottom: {
            if account.can(.manageTeam) {
                BottomActionBar {
                    Button { creatingCode = true } label: {
                        ActionLabel(title: "Create team code", icon: "key.fill")
                    }
                }
            }
        }
        .task(id: account.profile) { await reload() }
        .refreshable {
            await account.refreshProfile()
            await reload()
        }
        .sheet(isPresented: $signingIn) {
            CloudSignInSheet().environmentObject(account)
        }
        .sheet(isPresented: $creatingCode) {
            CreateTeamCodeSheet { Task { await reload() } }
                .environmentObject(account)
        }
        .confirmationDialog(pendingRole.map { "Make \($0.member.email) a \($0.role.title)?" } ?? "",
                            isPresented: Binding(get: { pendingRole != nil }, set: { if !$0 { pendingRole = nil } }),
                            titleVisibility: .visible) {
            Button("Make \(pendingRole?.role.title ?? "")") {
                guard let change = pendingRole else { return }
                Task { await setRole(change.member, change.role) }
            }
        } message: {
            Text("Takes effect within 30 seconds, including for drones they're flying. It's logged with your name.")
        }
        .confirmationDialog("Revoke this team code?", isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
                            titleVisibility: .visible) {
            Button("Revoke code", role: .destructive) {
                guard let code = revoking else { return }
                Task { await revoke(code) }
            }
        } message: {
            Text("Nobody else can join with it. People who already joined keep their role.")
        }
    }

    // MARK: You

    @ViewBuilder private var youCard: some View {
        Card {
            if let session = account.session {
                HStack(spacing: 12) {
                    avatar(session.email, role: account.role)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(session.email).font(.subheadline.weight(.semibold)).foregroundColor(Theme.textPrimary)
                        if let role = account.role {
                            HStack(spacing: 6) {
                                StatusPill(text: role.title, color: role.color)
                                if account.profile?.isPilot == true && role != .pilot {
                                    StatusPill(text: "Pilot", color: TeamRole.pilot.color)
                                }
                            }
                            Text(role.summary).font(.caption).foregroundColor(Theme.textSecondary)
                        } else if account.profile != nil {
                            Text("No team role: you can't see incident data yet.")
                                .font(.caption)
                                .foregroundColor(Theme.warning)
                        } else {
                            Text(account.profileError ?? "Checking your role…").font(.caption).foregroundColor(Theme.textSecondary)
                        }
                    }
                    Spacer(minLength: 0)
                    Button("Sign out") { account.signOut() }
                        .font(.subheadline)
                }
                if account.profile != nil && (account.role == nil || account.role == .responder) {
                    joinRow
                }
            } else {
                HStack(spacing: 12) {
                    avatar("?", role: nil)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Not signed in").font(.subheadline.weight(.semibold)).foregroundColor(Theme.textPrimary)
                        Text("Sign in to see your role and the incident.").font(.caption).foregroundColor(Theme.textSecondary)
                    }
                }
                Button { signingIn = true } label: { ActionLabel(title: "Sign in", icon: "cloud", style: .secondary) }
            }
        }
    }

    private var joinRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(account.role == nil ? "Join the team with a code from a commander" : "Have a pilot code? Enter it to fly")
                .font(.caption.weight(.semibold))
                .foregroundColor(Theme.textSecondary)
            HStack(spacing: 8) {
                TextField("XXXX-XXXX", text: $joinCode)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
                    .padding(.horizontal, 12)
                    .frame(height: 44)
                    .background(Theme.surfaceAlt)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                Button(joining ? "Joining…" : "Join") {
                    joining = true
                    message = nil
                    Task {
                        defer { joining = false }
                        do {
                            try await account.join(code: joinCode)
                            joinCode = ""
                        } catch {
                            message = CloudAccount.message(error)
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(joinCode.trimmingCharacters(in: .whitespaces).count < 8 || joining)
            }
        }
    }

    // MARK: Team (commanders)

    @ViewBuilder private var teamSection: some View {
        SectionHeader(title: "Team", trailing: loading ? "loading…" : "\(members.count) account\(members.count == 1 ? "" : "s")")
        Card(padding: 4) {
            ForEach(Array(members.enumerated()), id: \.element.id) { index, member in
                HStack(spacing: 12) {
                    avatar(member.email, role: member.role)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(member.email).font(.subheadline.weight(.semibold)).foregroundColor(Theme.textPrimary)
                            .lineLimit(1)
                        Text(member.role?.title ?? "No team role")
                            .font(.caption)
                            .foregroundColor(member.role?.color ?? Theme.textSecondary)
                    }
                    Spacer(minLength: 0)
                    roleMenu(for: member)
                }
                .padding(10)
                if index < members.count - 1 { Divider().padding(.leading, 60) }
            }
        }
        Text(account.can(.appointFieldCommander)
             ? "You can switch people between Pilot and Responder, and appoint or remove Field Commanders."
             : "You can switch people between Pilot and Responder. Only the Incident Commander appoints Field Commanders.")
            .font(.caption)
            .foregroundColor(Theme.textSecondary)
    }

    /// Only the changes this commander may make; the backend checks again.
    private func options(for member: TeamMember) -> [TeamRole] {
        guard member.username != account.profile?.username, member.role != .incidentCommander else { return [] }
        if member.role == .fieldCommander && !account.can(.appointFieldCommander) { return [] }
        var roles: [TeamRole] = [.pilot, .responder]
        if account.can(.appointFieldCommander) { roles.insert(.fieldCommander, at: 0) }
        return roles.filter { $0 != member.role }
    }

    @ViewBuilder private func roleMenu(for member: TeamMember) -> some View {
        let choices = options(for: member)
        if member.username == account.profile?.username {
            Text("You").font(.caption).foregroundColor(Theme.textSecondary)
        } else if member.role == .incidentCommander {
            Image(systemName: "lock.fill").font(.caption).foregroundColor(Theme.textSecondary)
                .accessibilityLabel("Assigned outside the app")
        } else if choices.isEmpty {
            EmptyView()
        } else {
            Menu {
                ForEach(choices) { role in
                    Button { pendingRole = (member, role) } label: {
                        Label("Make \(role.title)", systemImage: role.icon)
                    }
                }
            } label: {
                Text("Change")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Theme.blue.opacity(0.12), in: Capsule())
            }
            .accessibilityLabel("Change role for \(member.email)")
        }
    }

    // MARK: Codes (commanders)

    @ViewBuilder private var codesSection: some View {
        let shown = codes.filter { $0.isActive } + codes.filter { !$0.isActive }.prefix(5)
        SectionHeader(title: "Team codes", trailing: "\(codes.filter(\.isActive).count) active")
        Card(padding: 4) {
            if shown.isEmpty {
                Text("No codes yet. Create one to add people to the team.")
                    .font(.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .padding(12)
            }
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, code in
                HStack(spacing: 12) {
                    Image(systemName: code.isActive ? "key.fill" : "key")
                        .foregroundColor(code.isActive ? code.role.color : Theme.textSecondary)
                        .frame(width: 36, height: 36)
                        .background((code.isActive ? code.role.color : Theme.textSecondary).opacity(0.12))
                        .clipShape(Circle())
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(code.role.title) code").font(.subheadline.weight(.semibold))
                            .foregroundColor(code.isActive ? Theme.textPrimary : Theme.textSecondary)
                        Text("\(code.statusText) · \(code.usesText)\(code.createdByEmail.map { " · by \($0)" } ?? "")")
                            .font(.caption)
                            .foregroundColor(Theme.textSecondary)
                    }
                    Spacer(minLength: 0)
                    if code.isActive {
                        Button("Revoke", role: .destructive) { revoking = code }
                            .font(.subheadline)
                    }
                }
                .padding(10)
                if index < shown.count - 1 { Divider().padding(.leading, 60) }
            }
        }
        Text("Codes are shown only once, when created. AWS keeps only a fingerprint of each.")
            .font(.caption)
            .foregroundColor(Theme.textSecondary)
    }

    private var rolesExplainer: some View {
        Card {
            ForEach(TeamRole.allCases) { role in
                HStack(spacing: 10) {
                    Image(systemName: role.icon).foregroundColor(role.color).frame(width: 22)
                    Text(role.title).font(.subheadline.weight(.semibold)).foregroundColor(Theme.textPrimary)
                    Text(role.summary).font(.caption).foregroundColor(Theme.textSecondary)
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func avatar(_ email: String, role: TeamRole?) -> some View {
        Text(String(email.prefix(1)).uppercased())
            .font(.headline)
            .foregroundColor(.white)
            .frame(width: 38, height: 38)
            .background(role?.color ?? Theme.textSecondary)
            .clipShape(Circle())
    }

    // MARK: Actions

    private func reload() async {
        guard account.can(.manageTeam) else {
            members = []
            codes = []
            return
        }
        loading = true
        defer { loading = false }
        struct Members: Decodable { let members: [TeamMember] }
        struct Codes: Decodable { let codes: [TeamCode] }
        do {
            members = try await account.api.get("team", as: Members.self).members
            codes = try await account.api.get("team/codes", as: Codes.self).codes
            message = nil
        } catch {
            account.handle(error)
            message = CloudAccount.message(error)
        }
    }

    private func setRole(_ member: TeamMember, _ role: TeamRole) async {
        do {
            _ = try await account.api.send("PUT", "team/\(member.username.pathEscaped)/role",
                                           json: ["role": role.rawValue], as: Ignored.self)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            await reload()
        } catch {
            message = CloudAccount.message(error)
        }
    }

    private func revoke(_ code: TeamCode) async {
        do {
            _ = try await account.api.send("DELETE", "team/codes/\(code.id.pathEscaped)", body: nil, as: Ignored.self)
            await reload()
        } catch {
            message = CloudAccount.message(error)
        }
    }
}

// MARK: - Create a code

struct CreateTeamCodeSheet: View {
    let onCreated: () -> Void
    @EnvironmentObject private var account: CloudAccount
    @Environment(\.dismiss) private var dismiss
    @State private var role: TeamRole = .responder
    @State private var hours = 24
    @State private var limitUses = false
    @State private var maxUses = 1
    @State private var created: TeamCode?
    @State private var working = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                if let created, let code = created.code {
                    Section {
                        VStack(spacing: 10) {
                            Text(code)
                                .font(.system(size: 40, weight: .bold, design: .monospaced))
                                .textSelection(.enabled)
                                .foregroundColor(Theme.textPrimary)
                            Text("\(created.role.title) · \(created.statusText)\(created.maxUses.map { " · \($0) use\($0 == 1 ? "" : "s")" } ?? "")")
                                .font(.caption)
                                .foregroundColor(Theme.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        ShareLink(item: "MercyDrones team code (\(created.role.title)): \(code)") {
                            Label("Share code", systemImage: "square.and.arrow.up")
                        }
                        Button { UIPasteboard.general.string = code } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                        }
                    } footer: {
                        Text("This is the only time the code is shown. Read it out or share it now; new people enter it when they create their account, or on the Team tab.")
                    }
                } else {
                    Section {
                        Picker("Grants", selection: $role) {
                            Text("Responder").tag(TeamRole.responder)
                            Text("Pilot").tag(TeamRole.pilot)
                        }
                        .pickerStyle(.segmented)
                    } header: {
                        Text("Role")
                    } footer: {
                        Text("Codes can't make commanders. Field Commanders are appointed by the Incident Commander on this tab.")
                    }
                    Section("Valid for") {
                        Picker("Valid for", selection: $hours) {
                            Text("12 hours").tag(12)
                            Text("24 hours").tag(24)
                            Text("7 days").tag(168)
                        }
                        .pickerStyle(.segmented)
                    }
                    Section {
                        Toggle("Limit uses", isOn: $limitUses)
                        if limitUses {
                            Stepper("\(maxUses) use\(maxUses == 1 ? "" : "s")", value: $maxUses, in: 1...100)
                        }
                    }
                    if let message {
                        Section { Text(message).foregroundColor(Theme.danger) }
                    }
                }
            }
            .navigationTitle("Team code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(created == nil ? "Cancel" : "Done") { dismiss() }
                }
                if created == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        if working { ProgressView() } else { Button("Create") { create() }.fontWeight(.bold) }
                    }
                }
            }
        }
        .interactiveDismissDisabled(created != nil)
    }

    private func create() {
        working = true
        message = nil
        var body: [String: Any] = ["role": role.rawValue, "hours": hours]
        if limitUses { body["maxUses"] = maxUses }
        Task {
            defer { working = false }
            do {
                created = try await account.api.send("POST", "team/codes", json: body, as: TeamCode.self)
                onCreated()
            } catch {
                message = CloudAccount.message(error)
            }
        }
    }
}

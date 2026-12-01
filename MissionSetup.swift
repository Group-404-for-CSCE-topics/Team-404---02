//
//  MissionSetup.swift
//  MercyDrones — New mission: type, a search area near you, and the drones
//
//  Commanders only (Incident Commander or Field Commander); the backend checks
//  again. Steps:
//    1. Type of incident.
//    2. Search area, on a map that opens where you are: a quick radius around
//       you (250 m / 500 m / 1 km) or a boundary drawn corner by corner.
//    3. Drones from AWS, or "Launch without drones". An empty selection never
//       counts as no drones: it has to be chosen.
//  Launching saves the mission on AWS for every responder, puts its area on
//  the shared map, and logs it. With no incident active, the Incident
//  Commander's launch also declares one; a Field Commander has to wait for one.
//

import SwiftUI

struct MissionSetupView: View {
    @EnvironmentObject private var store: PrototypeStore
    @EnvironmentObject private var account: CloudAccount
    @EnvironmentObject private var incidents: IncidentStore
    @EnvironmentObject private var annotations: MapAnnotationStore
    @EnvironmentObject private var location: LocationService
    @Environment(\.dismiss) private var dismiss

    @State private var type: IncidentType?
    @State private var area: [GeoPoint] = []
    @State private var areaName = ""
    @State private var choosingArea = false
    @State private var areaFocus = MapFocus.initial
    @State private var drones: [ControlledDrone] = []
    @State private var dronesLoading = true
    @State private var dronesError: String?
    @State private var assigned: Set<String> = []
    @State private var noDrones = false
    @State private var confirmingDeclare = false
    @State private var working = false
    @State private var message: String?

    /// Farther than this from the responder, the area is probably a mistake.
    static let farAwayM = 50_000.0

    private var completedSteps: Int {
        Self.completedSteps(type: type, corners: area.count, drones: assigned.count, noDrones: noDrones)
    }

    /// Steps done (0–3). The drone step is done only with at least one drone
    /// or "Launch without drones" chosen: an empty list never counts.
    static func completedSteps(type: IncidentType?, corners: Int, drones: Int, noDrones: Bool) -> Int {
        if type == nil { return 0 }
        if corners < 3 { return 1 }
        return drones == 0 && !noDrones ? 2 : 3
    }

    private var needsIncident: Bool { incidents.active == nil }
    private var canLaunch: Bool {
        completedSteps == 3 && !working && (!needsIncident || account.can(.declareIncident))
    }

    private var distanceFromYou: Double? {
        guard let here = location.current, area.count >= 3 else { return nil }
        return MapGeometry.distance(here, MapGeometry.centroid(of: area))
    }

    var body: some View {
        ScreenScaffold(title: "New mission", subtitle: "step \(min(completedSteps + 1, 3)) of 3") {
            StepIndicator(steps: ["Type", "Area", "Drones"], completed: completedSteps)

            if needsIncident {
                notice(icon: account.can(.declareIncident) ? "flag.fill" : "exclamationmark.triangle.fill",
                       color: account.can(.declareIncident) ? Theme.blue : Theme.warning,
                       text: account.can(.declareIncident)
                           ? "No incident is active. Launching this mission also starts the incident and its clock."
                           : "No incident is active. Only the Incident Commander can declare one; you can launch once they have.")
            }

            SectionHeader(title: "Incident type")
            typeGrid

            SectionHeader(title: "Search area", trailing: area.count >= 3 ? MapGeometry.areaText(squareMeters: MapGeometry.area(of: area)) : nil)
            areaCard

            SectionHeader(title: "Drones", trailing: dronesLoading ? "loading…" : "\(drones.count) registered")
            dronesCard

            if let message {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundColor(Theme.danger)
            }
        } bottom: {
            BottomActionBar {
                Button {
                    if needsIncident { confirmingDeclare = true } else { launch() }
                } label: {
                    ActionLabel(title: working ? "Launching…" : "Launch mission", icon: "paperplane.fill", style: .green)
                }
                .disabled(!canLaunch)
                .opacity(canLaunch ? 1 : 0.45)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if type == nil, let current = incidents.active { type = current.incidentType }
        }
        .task { await loadDrones() }
        .fullScreenCover(isPresented: $choosingArea) {
            MissionAreaPicker(initial: area) { points, name in
                area = points
                areaName = name
                areaFocus = .to(.fit(points))
            }
            .environmentObject(location)
            .environmentObject(incidents)
            .environmentObject(annotations)
            .tint(Theme.blue)
        }
        .confirmationDialog("Start the incident and launch?", isPresented: $confirmingDeclare, titleVisibility: .visible) {
            Button("Start incident and launch") { launch() }
        } message: {
            Text("No incident is active. This declares one at the search area, starts the clock for everyone, and launches the mission.")
        }
    }

    // MARK: Steps

    private var typeGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
            ForEach(IncidentType.allCases) { option in
                let selected = type == option
                Button { type = option } label: {
                    VStack(spacing: 8) {
                        Image(systemName: option.icon).font(.title2)
                        Text(option.title).font(.subheadline.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity, minHeight: 84)
                    .foregroundColor(selected ? .white : Theme.textPrimary)
                    .background(selected ? Theme.blue : Theme.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(selected ? Theme.blue : Theme.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    @ViewBuilder private var areaCard: some View {
        Button { choosingArea = true } label: {
            ZStack {
                if area.count >= 3 {
                    IncidentMap(markers: [],
                                boundaries: [IncidentBoundary(name: areaName, points: area, colorHex: 0x15924A)],
                                layer: .standard,
                                focus: .constant(areaFocus),
                                selection: .constant(nil),
                                interactive: false)
                        .allowsHitTesting(false)
                        .overlay(alignment: .topTrailing) {
                            Label("Change", systemImage: "pencil")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(.ultraThinMaterial, in: Capsule())
                                .padding(10)
                        }
                } else {
                    MapPlaceholder(height: 170) {
                        VStack(spacing: 6) {
                            Image(systemName: "hand.draw").font(.title)
                            Text("Choose an area near you").font(.subheadline.weight(.semibold))
                            Text("Radius around you, or draw a boundary").font(.caption)
                        }
                        .foregroundColor(Theme.textSecondary)
                    }
                }
            }
            .frame(height: 170)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.border, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(area.count >= 3 ? "Search area \(areaName), change" : "Choose search area")

        if area.count >= 3 {
            HStack(spacing: 6) {
                Text(areaName).font(.caption.weight(.semibold)).foregroundColor(Theme.textPrimary)
                Text("· \(area.count) corners").font(.caption).foregroundColor(Theme.textSecondary)
                if let distance = distanceFromYou {
                    Text("· center \(MapGeometry.distanceText(meters: distance)) from you")
                        .font(.caption)
                        .foregroundColor(distance > Self.farAwayM ? Theme.warning : Theme.textSecondary)
                }
            }
            if let distance = distanceFromYou, distance > Self.farAwayM {
                notice(icon: "exclamationmark.triangle.fill", color: Theme.warning,
                       text: "This area is \(MapGeometry.distanceText(meters: distance)) away. Check it's the right place before launching.")
            }
        }
    }

    private var dronesCard: some View {
        Card(padding: 10) {
            if let dronesError {
                Text(dronesError).font(.subheadline).foregroundColor(Theme.danger).padding(6)
            } else if drones.isEmpty && !dronesLoading {
                Text("No drones registered on AWS.")
                    .font(.subheadline)
                    .foregroundColor(Theme.textSecondary)
                    .padding(6)
            }
            ForEach(drones) { drone in
                SelectableRow(title: drone.droneId,
                              detail: "\(drone.statusText)\(drone.battery.map { " · batt \(Int($0))%" } ?? "")",
                              isOn: assigned.contains(drone.id)) {
                    if assigned.contains(drone.id) {
                        assigned.remove(drone.id)
                    } else {
                        assigned.insert(drone.id)
                        noDrones = false
                    }
                }
                .opacity(drone.online ? 1 : 0.6)
            }
            if !drones.isEmpty { Divider() }
            SelectableRow(title: "Launch without drones",
                          detail: "Ground teams only. Must be selected to launch with no drones.",
                          isOn: noDrones) {
                noDrones.toggle()
                if noDrones { assigned.removeAll() }
            }
            .accessibilityHint("Required to launch a mission with no drones assigned")
        }
    }

    private func notice(icon: String, color: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundColor(color)
            Text(text).font(.caption).foregroundColor(Theme.textPrimary)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(color.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: Actions

    private func loadDrones() async {
        dronesLoading = true
        defer { dronesLoading = false }
        do {
            drones = try await CloudDroneControl(api: account.api).drones()
                .sorted { ($0.online ? 0 : 1, $0.droneId) < ($1.online ? 0 : 1, $1.droneId) }
            dronesError = nil
        } catch {
            dronesError = "Couldn't load drones: \(CloudAccount.message(error))"
        }
    }

    private func launch() {
        guard let type, area.count >= 3 else { return }
        working = true
        message = nil
        let draft = MissionDraft(type: type,
                                 areaName: areaName.isEmpty ? "Search area" : areaName,
                                 points: area,
                                 droneIds: assigned.sorted(),
                                 noDrones: noDrones)
        Task {
            defer { working = false }
            do {
                try await incidents.launch(draft)
                await annotations.refresh()
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                dismiss()
                store.selectedTab = .map
            } catch {
                message = CloudAccount.message(error)
            }
        }
    }
}

/// Full-screen map for choosing a mission's search area, opened where the
/// responder is: a quick radius around them, or a boundary drawn by tapping.
struct MissionAreaPicker: View {
    enum Mode: String, CaseIterable, Identifiable {
        case radius = "Around me"
        case draw = "Draw boundary"
        var id: Self { self }
    }

    let initial: [GeoPoint]
    let onDone: ([GeoPoint], String) -> Void

    @EnvironmentObject private var location: LocationService
    @Environment(\.dismiss) private var dismiss
    @AppStorage("mapLayer") private var layer: MapLayer = .standard
    @State private var mode: Mode = .radius
    @State private var radiusM: Double = 500
    @State private var corners: [GeoPoint] = []
    @State private var focus = MapFocus.initial
    @State private var selection: String?

    static let radii: [Double] = [250, 500, 1000]

    private var points: [GeoPoint] {
        switch mode {
        case .radius: return location.current.map { MapGeometry.circle(around: $0, radiusM: radiusM) } ?? []
        case .draw:   return corners
        }
    }

    private var name: String {
        mode == .radius ? "Search area · \(MapGeometry.distanceText(meters: radiusM)) around start" : "Search area"
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Button("Cancel") { dismiss() }
                    Spacer()
                    Text("Search area").font(.headline)
                    Spacer()
                    Button("Use area") {
                        onDone(points, name)
                        dismiss()
                    }
                    .fontWeight(.bold)
                    .disabled(points.count < 3)
                }
                Picker("How", selection: $mode) {
                    ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                if mode == .radius {
                    Picker("Radius", selection: $radiusM) {
                        ForEach(Self.radii, id: \.self) { Text(MapGeometry.distanceText(meters: $0)).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
            }
            .padding(16)
            .background(Theme.surface)

            IncidentMap(markers: [],
                        boundaries: mode == .radius && points.count >= 3
                            ? [IncidentBoundary(name: name, points: points, colorHex: 0x15924A)] : [],
                        draftBoundary: mode == .draw ? corners : [],
                        layer: layer,
                        focus: $focus,
                        selection: $selection,
                        onMapTap: mode == .draw ? { corners.append($0) } : nil)
                .safeAreaInset(edge: .bottom) { footer.padding(16) }
        }
        .background(Theme.surface.ignoresSafeArea())
        .onAppear {
            if initial.count >= 3 {
                mode = .draw
                corners = initial
                focus = .to(.fit(initial))
            } else if location.current != nil {
                focus = .to(.fit(points))
            }
        }
        .onChange(of: radiusM) { _, _ in focus = .to(.fit(points)) }
        .onChange(of: mode) { _, new in
            if new == .radius { focus = .to(.fit(points)) }
        }
    }

    private var footer: some View {
        Card(padding: 12) {
            HStack(spacing: 12) {
                Image(systemName: mode == .radius ? "circle.dashed" : "hexagon")
                    .foregroundColor(.white)
                    .frame(width: 36, height: 36)
                    .background(Theme.green)
                    .clipShape(Circle())
                VStack(alignment: .leading, spacing: 3) {
                    Text(points.count >= 3 ? MapGeometry.areaText(squareMeters: MapGeometry.area(of: points)) : "No area yet")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(Theme.textPrimary)
                    Text(mode == .radius
                         ? "\(MapGeometry.distanceText(meters: radiusM)) around where you are now"
                         : corners.isEmpty ? "Tap the map to place each corner."
                                           : "\(corners.count) corner\(corners.count == 1 ? "" : "s") · tap to add more")
                        .font(.caption)
                        .foregroundColor(Theme.textSecondary)
                }
                Spacer(minLength: 0)
            }
            if mode == .draw {
                HStack(spacing: 10) {
                    Button { corners.removeLast() } label: {
                        ActionLabel(title: "Undo", icon: "arrow.uturn.backward", style: .secondary)
                    }
                    .disabled(corners.isEmpty)
                    Button { corners = [] } label: { ActionLabel(title: "Clear", style: .secondary) }
                        .disabled(corners.isEmpty)
                }
            }
        }
        .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
    }
}

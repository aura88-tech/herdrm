import HerdrKit
import SwiftUI

/// Mirrors the Mac app's information architecture: a Server (device), its
/// Spaces, then a Space's Agents (the primary thing) and Terminals (side
/// helpers). Three columns on iPad; on iPhone the same columns collapse into a
/// push stack (servers and spaces → agents and terminals → agent).
struct MobileRootView: View {
    @Bindable var model: MobileAppModel
    /// The sidebar's selection; drives the middle column (and the push on iPhone).
    @State private var spaceRoute: SpaceRoute?

    var body: some View {
        splitView
        .onChange(of: model.listOrder) { _, _ in
            // The two layouts differ, so start the other one from the list.
            spaceRoute = nil
        }
        .onChange(of: spaceRoute) { _, route in
            switch route {
            case .space(let id): model.selectedSpaceID = id
            case .agent(let space, _): model.selectedSpaceID = space
            case .all, nil: model.selectedSpaceID = nil
            }
            if case .agent(_, let pane) = route {
                model.selectedAgentPaneID = pane
            } else {
                model.selectedAgentPaneID = nil
            }
        }
        .onChange(of: model.selectedDeviceID) { _, _ in
            spaceRoute = nil
            model.filterText = ""
        }
        .sheet(isPresented: $model.showAddDevice) {
            AddDeviceSheet(model: model)
        }
        .task {
            if model.selectedDeviceID != nil { model.connectSelected() }
        }
    }

    /// By space: list → space → agent. By recent activity the agents are one flat
    /// list, so there is no space screen in between: list → agent.
    @ViewBuilder
    private var splitView: some View {
        if model.listOrder == .byActivity {
            NavigationSplitView {
                SidebarListView(model: model, spaceRoute: $spaceRoute)
            } detail: {
                detail
            }
        } else {
            NavigationSplitView {
                SidebarListView(model: model, spaceRoute: $spaceRoute)
            } content: {
                if spaceRoute != nil {
                    SpaceContentList(model: model)
                } else {
                    ContentUnavailableView(
                        String(localized: "No Space Selected"),
                        systemImage: "folder",
                        description: Text(String(localized: "Pick a space to see its agents and terminals."))
                    )
                }
            } detail: {
                detail
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let agent = model.selectedAgent,
           let session = model.selectedSession {
            // The chat answers choices and sends prompts over herdr RPCs, so it
            // works over tailcat too; only the Terminal tab needs SSH.
            // The session's proxy, not its raw transport: it outlives a
            // reconnect, so this screen stays put while the link comes back.
            MobileAgentDetailView(
                transport: session.proxy,
                agent: agent,
                title: agent.title(tabLabel: model.tabLabel(for: agent)),
                terminalAvailable: model.selectedDevice?.isTailcat != true,
                connection: model.selectedConnectionState,
                reconnect: { model.connectSelected() },
                cacheKey: "\(session.device.id.uuidString)-\(agent.paneID)"
            )
            .id(agent.paneID)
        } else if let device = model.selectedDevice, device.isTailcat,
                  model.selectedTerminalPane != nil {
            // tailcat carries herdr's control plane only — no shell, no PTY
            // channel — so there is no terminal byte stream to attach to on iOS.
            ContentUnavailableView(
                String(localized: "No Terminal over Tailcat"),
                systemImage: "terminal",
                description: Text(String(localized: "This device's tunnel reaches herdr's control plane only. Use an SSH device to attach to a live terminal."))
            )
        } else if let pane = model.selectedTerminalPane,
                  let terminalID = pane.terminalID,
                  let session = model.selectedSession {
            MobileTerminalScreen(
                transport: session.proxy,
                target: .terminal(terminalID: terminalID),
                paneID: pane.paneID,
                title: model.terminalLabel(for: pane),
                isConnected: model.selectedConnectionState.isConnected
            )
            .id(pane.paneID)
        } else {
            ContentUnavailableView(
                String(localized: "No Agent Selected"),
                systemImage: "bubble.left.and.text.bubble.right",
                description: Text(String(localized: "Pick an agent to chat with it, or a terminal to attach to it."))
            )
        }
    }
}

/// Which spaces the middle column lists: all of the server's, or one.
enum SpaceRoute: Hashable {
    case all
    case space(String)
    /// An agent picked from the filtered list, with its space.
    case agent(space: String, pane: String)
}

/// Top level: the servers, then the selected server's spaces.
private struct SidebarListView: View {
    @Bindable var model: MobileAppModel
    @Binding var spaceRoute: SpaceRoute?
    @State private var showKeys = false
    @State private var showingConnectionLog = false
    @State private var editingDevice: MobileDevice?
    @State private var removingDevice: MobileDevice?
    @State private var updater = MobileUpdateChecker()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        List(selection: $spaceRoute) {
            if let update = updater.available {
                Section {
                    Button {
                        UIApplication.shared.open(update.installURL)
                    } label: {
                        Label(String(localized: "Update to build \(update.build)"),
                              systemImage: "arrow.down.circle.fill")
                    }
                } footer: {
                    Text(String(localized: "Version \(update.version). iOS asks to install, then the app restarts."))
                }
            }
            if model.devices.isEmpty {
                ContentUnavailableView {
                    Label(String(localized: "No Devices"), systemImage: "desktopcomputer")
                } description: {
                    Text(String(localized: "Add a Mac running herdr to get started."))
                } actions: {
                    Button(String(localized: "Add Device")) { model.showAddDevice = true }
                        .buttonStyle(.borderedProminent)
                }
                .listRowSeparator(.hidden)
            } else {
                serversSection
                connectionSection
                spacesSection
            }
            Section {} footer: {
                Text(Self.versionLine)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
                    .textSelection(.enabled)
            }
        }
        .listStyle(.sidebar)
        .refreshable {
            // Pull down to fetch the list again; also reconnects if it has dropped.
            if case .connected = model.selectedConnectionState {
                await model.selectedSession?.refresh()
            } else {
                await model.selectedSession?.connect()
            }
        }
        .searchable(
            text: $model.filterText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: String(localized: "Filter agents and spaces")
        )
        .navigationTitle("Herdrm")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker(String(localized: "Order"), selection: $model.listOrder) {
                        Label(String(localized: "By space"), systemImage: "folder")
                            .tag(MobileAppModel.ListOrder.bySpace)
                        Label(String(localized: "By recent activity"), systemImage: "clock")
                            .tag(MobileAppModel.ListOrder.byActivity)
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                }
                .accessibilityLabel(String(localized: "Sort order"))
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showKeys = true
                } label: {
                    Image(systemName: "key.horizontal")
                }
                .accessibilityLabel(String(localized: "Keys"))
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    model.showAddDevice = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(String(localized: "Add Device"))
            }
        }
        .sheet(isPresented: $showKeys) { IdentitiesView() }
        .sheet(isPresented: $showingConnectionLog) { ConnectionDetailsView(model: model) }
        .sheet(item: $editingDevice) { AddDeviceSheet(model: model, editing: $0) }
        .confirmationDialog(
            removingDevice.map { String(localized: "Remove \($0.name)?") } ?? "",
            isPresented: Binding(get: { removingDevice != nil }, set: { if !$0 { removingDevice = nil } }),
            titleVisibility: .visible
        ) {
            if let device = removingDevice {
                Button(String(localized: "Remove \(device.name)"), role: .destructive) {
                    model.removeDevice(device)
                    removingDevice = nil
                }
            }
        } message: {
            Text(String(localized: "Its saved password, token and trusted host key are erased from this iPhone."))
        }
        .refreshable {
            await model.selectedSession?.refresh()
        }
        .task { await checkForUpdate() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await checkForUpdate() } }
        }
    }

    private func checkForUpdate() async {
        let hosts = model.devices.filter { $0.kind == .ssh }.map(\.host)
        await updater.check(hosts: hosts)
    }

    /// The installed build, e.g. "Herdrm 0.1.0 (build 17)".
    private static var versionLine: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "Herdrm \(version) (build \(build))"
    }

    private var serversSection: some View {
        Section(String(localized: "Servers")) {
            ForEach(model.devices) { device in
                let selected = device.id == model.selectedDeviceID
                Button {
                    model.selectDevice(device.id)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "desktopcomputer")
                            .foregroundStyle(selected ? Color.accentColor : .secondary)
                        Text(device.name)
                            .fontWeight(selected ? .semibold : .regular)
                            .lineLimit(1)
                        Spacer()
                        if selected {
                            ConnectionDot(state: model.selectedConnectionState)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(device.name)
                .accessibilityValue(selected ? String(localized: "Selected") : "")
                .accessibilityHint(String(localized: "Shows this server's spaces."))
                .swipeActions {
                    Button(String(localized: "Remove"), role: .destructive) { removingDevice = device }
                    Button(String(localized: "Edit")) { editingDevice = device }
                        .tint(.accentColor)
                }
                .contextMenu {
                    Button(String(localized: "Edit \(device.name)")) { editingDevice = device }
                    Button(String(localized: "Remove \(device.name)"), role: .destructive) {
                        removingDevice = device
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var connectionSection: some View {
        if model.selectedSession != nil {
            switch model.selectedConnectionState {
            case .idle, .connecting:
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(model.selectedSession?.phase?.title ?? String(localized: "Connecting…"))
                            .foregroundStyle(.secondary)
                    }
                    if let note = model.selectedSession?.savedListNote {
                        Text(note).font(.caption).foregroundStyle(.secondary)
                    }
                    Button(String(localized: "Details")) { showingConnectionLog = true }
                        .font(.caption)
                }
                .listRowSeparator(.hidden)
            case .failed(let reason):
                VStack(alignment: .leading, spacing: 8) {
                    Text(reason)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    HStack {
                        Button(String(localized: "Reconnect")) { model.connectSelected() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        Button(String(localized: "Details")) { showingConnectionLog = true }
                            .font(.caption)
                    }
                    Text(model.selectedSession?.savedListNote
                         ?? String(localized: "The lists below are the last known state. An agent you open waits for the connection."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .listRowSeparator(.hidden)
            case .connected(let version):
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(String(localized: "Connected · herdr \(version)"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button(String(localized: "Details")) { showingConnectionLog = true }
                        .font(.caption)
                }
                .listRowSeparator(.hidden)
            }
        }
    }

    private var spacesSection: some View {
        let filter = model.spaceFilter
        return Section(spacesTitle(filter)) {
            if model.listOrder == .byActivity {
                let matching = Set(filter.agents.map(\.paneID))
                let agents = model.agentsByActivity.filter { !filter.isFiltering || matching.contains($0.paneID) }
                if agents.isEmpty {
                    Text(filter.isFiltering ? String(localized: "No matches") : String(localized: "No agents"))
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }
                ForEach(agents) { agent in
                    NavigationLink(value: SpaceRoute.agent(space: agent.workspaceID, pane: agent.paneID)) {
                        AgentRow(
                            agent: agent,
                            title: agent.title(tabLabel: model.tabLabel(for: agent)),
                            spaceName: model.spaceName(for: agent.workspaceID),
                            lastActive: model.lastActive(of: agent)
                        )
                    }
                }
            } else if let only = filter.onlySpace {
                ForEach(filter.agents) { agent in
                    NavigationLink(value: SpaceRoute.agent(space: only.workspaceID, pane: agent.paneID)) {
                        AgentRow(
                            agent: agent,
                            title: agent.title(tabLabel: model.tabLabel(for: agent)),
                            spaceName: only.label
                        )
                    }
                }
            } else if filter.isFiltering {
                if filter.spaces.isEmpty {
                    Text(String(localized: "No matches"))
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }
                ForEach(filter.spaces) { space in
                    NavigationLink(value: SpaceRoute.space(space.workspaceID)) {
                        SpaceRow(label: space.label, systemImage: "folder", count: nil,
                                 selected: spaceRoute == .space(space.workspaceID))
                    }
                }
            } else {
                NavigationLink(value: SpaceRoute.all) {
                    SpaceRow(
                        label: String(localized: "All Spaces"),
                        systemImage: "square.grid.2x2",
                        count: model.spaces.count,
                        selected: spaceRoute == .all
                    )
                }
                ForEach(model.spaces) { space in
                    NavigationLink(value: SpaceRoute.space(space.workspaceID)) {
                        SpaceRow(
                            label: space.label,
                            systemImage: "folder",
                            count: nil,
                            selected: spaceRoute == .space(space.workspaceID)
                        )
                    }
                }
            }
        }
        .staleWhileDisconnected(model.selectedConnectionState)
    }

    private func spacesTitle(_ filter: SpaceAgentFilter.Result) -> String {
        if model.listOrder == .byActivity { return String(localized: "Recent agents") }
        if let only = filter.onlySpace { return String(localized: "Agents in \(only.label)") }
        return String(localized: "Spaces")
    }
}

/// A space's agents first (where the work happens), then its terminals.
private struct SpaceContentList: View {
    @Bindable var model: MobileAppModel

    var body: some View {
        List(selection: $model.selectedAgentPaneID) {
            agentsSection.staleWhileDisconnected(model.selectedConnectionState)
            if model.spaceFilter.isFiltering == false {
                terminalsSection.staleWhileDisconnected(model.selectedConnectionState)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(model.selectedSpaceID.map(model.spaceName(for:)) ?? String(localized: "All Spaces"))
        .refreshable {
            await model.selectedSession?.refresh()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { newMenu }
        }
        .alert(
            String(localized: "Couldn't create it"),
            isPresented: Binding(get: { model.actionError != nil }, set: { if !$0 { model.actionError = nil } })
        ) {
            Button(String(localized: "OK"), role: .cancel) {}
        } message: {
            Text(model.actionError ?? "")
        }
    }

    private var isConnected: Bool {
        if case .connected = model.selectedConnectionState { return true }
        return false
    }

    /// New Agent (Claude and Codex first, the rest under More) and New Terminal,
    /// in the space on screen.
    private var newMenu: some View {
        Menu {
            Section(String(localized: "New Agent")) {
                ForEach(AgentKinds.known.prefix(2), id: \.kind) { row in
                    Button(row.label, systemImage: "sparkles") { model.newAgent(kind: row.kind) }
                }
                Menu(String(localized: "More Agents"), systemImage: "ellipsis.circle") {
                    ForEach(AgentKinds.known.dropFirst(2), id: \.kind) { row in
                        Button(row.label) { model.newAgent(kind: row.kind) }
                    }
                }
            }
            Button(String(localized: "New Terminal"), systemImage: "terminal") { model.newTerminal() }
        } label: {
            if model.isCreating {
                ProgressView()
            } else {
                Image(systemName: "plus")
            }
        }
        .disabled(!isConnected || model.isCreating)
        .accessibilityLabel(String(localized: "New agent or terminal"))
    }

    @ViewBuilder
    private var terminalsSection: some View {
        if !model.terminalPanes.isEmpty {
            Section(String(localized: "Terminals")) {
                ForEach(model.terminalPanes) { pane in
                    NavigationLink(value: pane.paneID) {
                        HStack(spacing: 10) {
                            Image(systemName: "terminal")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.terminalLabel(for: pane))
                                    .lineLimit(1)
                                Text(model.spaceName(for: pane.workspaceID))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }
        }
    }

    private var agentsSection: some View {
        Section(String(localized: "Agents")) {
            if model.agents.isEmpty {
                Text(String(localized: "No agents"))
                    .foregroundStyle(.secondary)
                    .font(.callout)
            }
            ForEach(model.agents) { agent in
                NavigationLink(value: agent.paneID) {
                    AgentRow(
                        agent: agent,
                        title: agent.title(tabLabel: model.tabLabel(for: agent)),
                        spaceName: model.spaceName(for: agent.workspaceID)
                    )
                }
            }
        }
    }
}

private struct SpaceRow: View {
    let label: String
    let systemImage: String
    let count: Int?
    let selected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(selected ? Color.accentColor : .secondary)
            Text(label)
                .fontWeight(selected ? .semibold : .regular)
            Spacer()
            if let count {
                Text("\(count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }
}

private struct AgentRow: View {
    let agent: AgentInfo
    let title: String
    let spaceName: String
    /// Shown on the right when given: what the recent-activity order is based on.
    var lastActive: Date?

    var body: some View {
        HStack(spacing: 10) {
            StatusGlyph(status: agent.status)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Text(agent.agent)
                    Text("·")
                    Text(spaceName)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer()
            if let lastActive {
                Text(lastActive.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if agent.status == .blocked {
                Text(String(localized: "needs input"))
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.orange.opacity(0.18), in: Capsule())
                    .foregroundStyle(.orange)
            }
        }
    }
}

/// The Mac app's status marks, phone-sized: spinner while working, exclamation
/// when the agent waits on you, check when done, dot when idle.
private struct StatusGlyph: View {
    let status: AgentStatus

    var body: some View {
        switch status {
        case .working:
            ProgressView().controlSize(.small)
        case .blocked:
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .idle, .unknown:
            Image(systemName: "circle")
                .foregroundStyle(.secondary)
        }
    }
}

private struct ConnectionDot: View {
    let state: MobileConnectionState

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
    }

    private var color: Color {
        switch state {
        case .connected: return .green
        case .connecting: return .yellow
        case .failed: return .red
        case .idle: return .gray
        }
    }
}

/// Adds a server, or with `editing` changes one: same fields, the connection
/// kind fixed, and the stored password or token kept while its field is empty.
struct AddDeviceSheet: View {
    @Bindable var model: MobileAppModel
    let editing: MobileDevice?
    @Environment(\.dismiss) private var dismiss
    @State private var kind: MobileDevice.Kind
    @State private var name: String
    @State private var host: String
    @State private var port: String
    @State private var username: String
    @State private var authMethod: MobileDevice.AuthMethod
    @State private var identityID: UUID?

    init(model: MobileAppModel, editing: MobileDevice? = nil) {
        self.model = model
        self.editing = editing
        _kind = State(initialValue: editing?.kind ?? .ssh)
        _name = State(initialValue: editing?.name ?? "")
        _host = State(initialValue: editing?.host ?? "")
        _port = State(initialValue: String(editing?.port ?? 22))
        _username = State(initialValue: editing?.username ?? "")
        _authMethod = State(initialValue: editing?.authMethod ?? .identity)
        _identityID = State(initialValue: editing?.identityID)
    }
    @State private var password = ""
    @State private var tailcatToken = ""
    @State private var copiedKey = false
    @State private var copiedClientKey = false
    @State private var confirmRegenerateClientKey = false

    private var canAdd: Bool {
        switch kind {
        case .ssh:
            return !host.trimmingCharacters(in: .whitespaces).isEmpty
                && !username.trimmingCharacters(in: .whitespaces).isEmpty
                && (authMethod != .password || !password.isEmpty || editing?.authMethod == .password)
                && UInt16(port) != nil
        case .tailcat:
            return editing != nil || !tailcatToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .relay:
            return editing != nil // pairing adds a new relay device itself
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if editing == nil {
                Section {
                    Picker(String(localized: "Connection"), selection: $kind) {
                        Text(String(localized: "Direct (IP or hostname)")).tag(MobileDevice.Kind.ssh)
                        Text(String(localized: "Pair with Mac (no public IP)")).tag(MobileDevice.Kind.relay)
                        Text(String(localized: "Tailcat")).tag(MobileDevice.Kind.tailcat)
                    }
                }
                }

                if kind == .relay && editing == nil {
                    RelayPairingSections(model: model, onPaired: { dismiss() })
                } else if kind == .relay {
                    Section(String(localized: "Device")) {
                        TextField(String(localized: "Name"), text: $name)
                    }
                } else {
                Section(String(localized: "Device")) {
                    TextField(String(localized: "Name (optional)"), text: $name)
                    if kind == .ssh {
                        TextField(String(localized: "Host or IP"), text: $host)
                            .textContentType(.URL)
                            .keyboardType(.URL)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        TextField(String(localized: "Port"), text: $port)
                            .keyboardType(.numberPad)
                    }
                }

                if kind == .tailcat {
                    Section {
                        SecureField(
                            editing == nil ? String(localized: "Token") : String(localized: "Token (empty keeps the saved one)"),
                            text: $tailcatToken)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    } header: {
                        Text(String(localized: "Tailcat Token"))
                    } footer: {
                        Text(String(localized: "From the host: herdr plugin action invoke herdr.tailcat.token — the token is stored in this device's Keychain, and the tunnel needs no SSH."))
                    }
                    tailcatClientKeySection
                } else {
                    sshSections
                }
                }
            }
            .navigationTitle(editing == nil ? String(localized: "Add Device") : String(localized: "Edit Device"))
            // A herdrm://pair link (the Camera scanned a Mac's code) goes
            // straight to pairing, whatever the default connection is.
            .onAppear { if editing == nil, model.pendingPairingLink != nil { kind = .relay } }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(editing == nil ? String(localized: "Add") : String(localized: "Save")) {
                        if let editing {
                            switch kind {
                            case .ssh:
                                model.updateDevice(
                                    editing.id, name: name, host: host, port: UInt16(port) ?? editing.port,
                                    username: username, authMethod: authMethod, password: password,
                                    identityID: identityID)
                            case .tailcat:
                                model.updateTailcatDevice(editing.id, name: name, token: tailcatToken)
                            case .relay:
                                model.updateDevice(
                                    editing.id, name: name, host: editing.host, port: editing.port,
                                    username: editing.username, authMethod: editing.authMethod,
                                    password: "", identityID: editing.identityID)
                            }
                            dismiss()
                            return
                        }
                        switch kind {
                        case .ssh:
                            model.addDevice(
                                name: name,
                                host: host,
                                port: UInt16(port) ?? 22,
                                username: username,
                                authMethod: authMethod,
                                password: password,
                                identityID: authMethod == .identity ? identityID : nil
                            )
                        case .tailcat:
                            model.addTailcatDevice(name: name, token: tailcatToken)
                        case .relay:
                            break
                        }
                        dismiss()
                    }
                    .disabled(!canAdd)
                    .opacity(kind == .relay && editing == nil ? 0 : 1)
                }
            }
        }
    }

    /// The app-wide tailcat client key a host's allow list must name.
    private var tailcatClientKeySection: some View {
        Section {
            if let publicKey = model.tailcatClientPublicKey {
                Text(publicKey)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(3)
                    .textSelection(.enabled)
                Button(copiedClientKey
                    ? String(localized: "Copied")
                    : String(localized: "Copy Client Key")
                ) {
                    UIPasteboard.general.string = publicKey
                    copiedClientKey = true
                }
            }
            if let error = model.tailcatClientKeyError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            Button(String(localized: "Regenerate Key"), role: .destructive) {
                confirmRegenerateClientKey = true
            }
            .confirmationDialog(
                String(localized: "Regenerate the client key?"),
                isPresented: $confirmRegenerateClientKey,
                titleVisibility: .visible
            ) {
                Button(String(localized: "Regenerate Key"), role: .destructive) {
                    model.regenerateTailcatClientKey()
                    copiedClientKey = false
                }
            } message: {
                Text(String(localized: "Every host's allow.list must be updated with the new key, and all tailcat devices will reconnect."))
            }
        } header: {
            Text(String(localized: "Client Key"))
        } footer: {
            Text(String(localized: "If the host uses an allow list, add this key to allow.list in the folder from herdr plugin config-dir herdr.tailcat (one key per line), then run: herdr plugin action invoke herdr.tailcat.restart. All tailcat devices on this phone share this key."))
        }
        .onAppear { model.loadTailcatClientPublicKey() }
    }

    @ViewBuilder
    private var sshSections: some View {
        Section(String(localized: "SSH Login")) {
            TextField(String(localized: "Username"), text: $username)
                .textContentType(.username)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Picker(String(localized: "Authentication"), selection: $authMethod) {
                Text(String(localized: "SSH Key")).tag(MobileDevice.AuthMethod.identity)
                Text(String(localized: "This Phone's Key")).tag(MobileDevice.AuthMethod.deviceKey)
                Text(String(localized: "Password")).tag(MobileDevice.AuthMethod.password)
            }
            if authMethod == .identity {
                IdentityPicker(identityID: $identityID)
            }
            if authMethod == .password {
                SecureField(
                    editing?.authMethod == .password
                        ? String(localized: "Password (empty keeps the saved one)")
                        : String(localized: "Password"),
                    text: $password)
                    .textContentType(.password)
            }
        }
        if authMethod == .deviceKey {
            Section(String(localized: "This Phone's Key")) {
                Text(model.deviceKeyAuthorizedLine)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(3)
                    .textSelection(.enabled)
                Button(copiedKey
                    ? String(localized: "Copied")
                    : String(localized: "Copy authorized_keys Line")
                ) {
                    UIPasteboard.general.string = model.deviceKeyAuthorizedLine
                    copiedKey = true
                }
                Text(String(localized: "On the server, run: echo '<key>' >> ~/.ssh/authorized_keys. A Mac without a public IP can pair by QR code instead (Pair with Mac)."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } else if authMethod == .password {
            Section {
                Text(String(localized: "The password is stored in this device's Keychain and never leaves it except to log in over SSH."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}


extension View {
    /// After a failed connection the lists keep their last snapshot so the
    /// screen doesn't empty out, but they are dimmed and can't be opened: the
    /// agents behind them can't be reached.
    func staleWhileDisconnected(_ state: MobileConnectionState) -> some View {
        // Dimmed, but still tappable: an agent opened now waits for the
        // connection (its screen shows a banner) instead of being locked out.
        let stale: Bool = { if case .failed = state { return true } else { return false } }()
        return self.opacity(stale ? 0.55 : 1)
    }
}

/// What the last connection attempt did and how long each step took.
private struct ConnectionDetailsView: View {
    let model: MobileAppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        // Reading the state subscribes this sheet to the session's updates.
        let state = model.selectedConnectionState
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(Self.summary(state))
                        .font(.headline)
                    Text(model.selectedSession?.log.text ?? "")
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding()
            }
            .navigationTitle(String(localized: "Connection"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done")) { dismiss() }
                }
            }
        }
    }

    private static func summary(_ state: MobileConnectionState) -> String {
        switch state {
        case .idle: return String(localized: "Not connected")
        case .connecting: return String(localized: "Connecting…")
        case .connected(let version): return String(localized: "Connected (herdr \(version))")
        case .failed(let reason): return reason
        }
    }
}

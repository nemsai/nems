import SwiftUI
import UniformTypeIdentifiers
import NemsProtocol

/// Edits the shared settings of a group, or a workspace's overrides of them.
struct SharedSettingsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let target: SettingsTarget

    @State private var name = ""
    @State private var settings = SharedSettings()
    @State private var environmentText = ""
    @State private var hostsText = ""
    @State private var rules: [SandboxRule] = []
    /// The shared profile the Sandbox tab edits, when the settings come from one.
    @State private var profileDraft: SandboxProfile?
    @State private var tab = "general"
    @State private var didLoad = false
    /// The workspace's icon as it will be saved.
    @State private var iconID: String?
    @State private var websiteAddress = ""
    @State private var isAskingWebsite = false
    @State private var isFetchingIcon = false
    @State private var iconError: String?

    private var isGroup: Bool {
        if case .group = target { return true }
        return false
    }

    /// For a workspace: what its group provides, shown as the inherited value.
    private var parent: SharedSettings {
        guard case .workspace(let id) = target,
              let workspace = model.state.workspaces.first(where: { $0.id == id }) else { return SharedSettings() }
        return model.group(workspace.groupID)?.settings ?? SharedSettings()
    }

    private var parentName: String {
        guard case .workspace(let id) = target,
              let workspace = model.state.workspaces.first(where: { $0.id == id }),
              let group = model.group(workspace.groupID) else { return "app default" }
        return group.name
    }

    /// The color well: shows the color in use and sets a custom one.
    private var customColor: Binding<Color> {
        Binding(
            get: {
                if let hex = settings.colorHex { return Color(hex: hex) }
                if case .workspace(let id) = target,
                   let workspace = model.state.workspaces.first(where: { $0.id == id }) {
                    return Color(hex: parent.colorHex ?? workspace.colorHex)
                }
                return Color(hex: Theme.workspacePalette[0])
            },
            set: { settings.colorHex = $0.hexString }
        )
    }

    /// The workspace's picture: from a file, or the icon of a website.
    private var iconRow: some View {
        LabeledContent("Icon") {
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 8) {
                    iconPreview
                    Button("Choose Image…", action: chooseIconFile)
                    Button("From Website…") { isAskingWebsite = true }
                        .popover(isPresented: $isAskingWebsite, arrowEdge: .bottom) { websitePopover }
                    if iconID != nil {
                        Button("Remove") { iconID = nil; iconError = nil }
                    }
                }
                if let iconError {
                    Text(iconError).font(.caption).foregroundStyle(.red)
                }
            }
        }
    }

    @ViewBuilder private var iconPreview: some View {
        if let iconID, let image = WorkspaceIconStore.image(for: iconID) {
            Image(nsImage: image).resizable().interpolation(.high)
                .frame(width: 24, height: 24)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        } else {
            Text(name.first.map { String($0).uppercased() } ?? "?")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(customColor.wrappedValue, in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private var websitePopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Use a website's icon").font(.headline)
            TextField("example.com or localhost:3000", text: $websiteAddress)
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)
                .onSubmit(fetchWebsiteIcon)
            HStack {
                if isFetchingIcon { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { isAskingWebsite = false }
                Button("Get Icon", action: fetchWebsiteIcon)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isFetchingIcon || websiteAddress.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(16)
    }

    private func chooseIconFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a picture for this workspace"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard let image = NSImage(contentsOf: url) else { throw WorkspaceIconStore.IconError.unreadable }
            iconID = try WorkspaceIconStore.save(image)
            iconError = nil
        } catch {
            iconError = error.localizedDescription
        }
    }

    private func fetchWebsiteIcon() {
        let address = websiteAddress
        guard !isFetchingIcon, !address.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        isFetchingIcon = true
        Task {
            defer { isFetchingIcon = false }
            do {
                let image = try await FaviconFetcher.fetch(from: address)
                iconID = try WorkspaceIconStore.save(image)
                iconError = nil
                isAskingWebsite = false
            } catch {
                iconError = error.localizedDescription
                isAskingWebsite = false
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isGroup ? "Group Settings" : "Workspace Settings")
                .font(.headline)
                .padding([.horizontal, .top], 20)
            Picker("Section", selection: $tab) {
                Text("General").tag("general")
                Text("Sandbox").tag("sandbox")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .frame(maxWidth: .infinity)
            .padding(.top, 10)
            if tab == "general" {
            Form {
                TextField("Name", text: $name)

                HStack {
                    Picker("Color", selection: $settings.colorHex) {
                        Text(isGroup ? "None" : "Workspace color").tag(String?.none)
                        ForEach(Theme.workspacePalette, id: \.self) { hex in
                            Label {
                                Text(Theme.colorName(hex))
                            } icon: {
                                Theme.swatch(hex)
                            }
                            .tag(Optional(hex))
                        }
                        // A color picked with the well beside it, not one of the palette's.
                        if let hex = settings.colorHex, !Theme.workspacePalette.contains(hex) {
                            Label {
                                Text("Custom")
                            } icon: {
                                Theme.swatch(hex)
                            }
                            .tag(Optional(hex))
                        }
                    }
                    ColorPicker("Custom color", selection: customColor, supportsOpacity: false)
                        .labelsHidden()
                        .help("Pick any color")
                }

                if !isGroup { iconRow }

                Picker("Notifications", selection: $settings.isMuted) {
                    Text(isGroup ? "On" : "Inherit from \(parentName)").tag(Bool?.none)
                    Text("Muted").tag(Optional(true))
                    if !isGroup { Text("On").tag(Optional(false)) }
                }

                // Whether this workspace's agents count for Nems' agent-based keep-awake modes.
                Picker("Agents keep the Mac awake", selection: $settings.keepAwake) {
                    Text(isGroup ? "Yes" : "Inherit from \(parentName)").tag(KeepAwakeMode?.none)
                    if !isGroup { Text("Yes").tag(Optional(KeepAwakeMode.automatic)) }
                    Text("No").tag(Optional(KeepAwakeMode.off))
                }

                ThemeChooser(
                    title: "Terminal theme",
                    selection: Binding(
                        get: { settings.terminalTheme ?? "" },
                        set: { settings.terminalTheme = $0.isEmpty ? nil : $0 }
                    ),
                    noneLabel: isGroup ? "App theme" : "Inherit from \(parentName)"
                )
                .help("A theme of its own makes this \(isGroup ? "group's workspaces" : "workspace") easy to tell apart, e.g. production servers.")

                Picker("Searchable history", selection: $settings.searchableHistory) {
                    Text(isGroup ? "On" : "Inherit from \(parentName)").tag(Bool?.none)
                    if !isGroup { Text("On").tag(Optional(true)) }
                    Text("Off").tag(Optional(false))
                }
                .help("Off: terminal output here is not indexed for Find Everywhere, and what was is deleted.")

                Picker("Command history", selection: $settings.history) {
                    Text(isGroup ? "On" : "Inherit from \(parentName)").tag(Bool?.none)
                    if !isGroup { Text("On").tag(Optional(true)) }
                    Text("Off").tag(Optional(false))
                }
                .help("Off: commands run here are not saved, and no suggestions or ⌃R search show.")

                TextField("Default agent", text: Binding(
                    get: { settings.defaultAgent ?? "" },
                    set: { settings.defaultAgent = $0.isEmpty ? nil : $0 }
                ), prompt: Text(parent.defaultAgent ?? "e.g. claude"))

                Section {
                    TextEditor(text: $environmentText)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 90)
                        .scrollContentBackground(.hidden)
                } header: {
                    Text("Environment variables")
                } footer: {
                    Text(isGroup
                        ? "One KEY=value per line. Applies to new shells in every workspace of the group."
                        : "One KEY=value per line, added to the group's variables. Applies to new shells.")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            } else {
            SandboxSettingsTab(
                settings: $settings,
                hostsText: $hostsText,
                rules: $rules,
                profileDraft: $profileDraft,
                isGroup: isGroup,
                parent: parent,
                parentName: parentName,
                ownerName: name
            )
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
        .frame(width: 560, height: 660)
        .onAppear(perform: load)
    }

    private func load() {
        guard !didLoad else { return }
        didLoad = true
        switch target {
        case .workspace(let id):
            guard let workspace = model.state.workspaces.first(where: { $0.id == id }) else { return }
            name = workspace.name
            settings = workspace.settings
            iconID = workspace.iconID
            // A browser pane's site is the likeliest one to take the icon from.
            websiteAddress = workspace.tabs.lazy.flatMap(\.root.panes).compactMap(\.browser?.url).first ?? ""
        case .group(let id):
            guard let group = model.group(id) else { return }
            name = group.name
            settings = group.settings
        }
        if case .profile(let id)? = settings.sandboxSource, let profile = model.sandboxProfile(id) {
            profileDraft = profile
            hostsText = (profile.settings.hosts ?? []).joined(separator: "\n")
            rules = profile.settings.rules ?? []
        } else {
            hostsText = (settings.sandboxHosts ?? []).joined(separator: "\n")
            // Writable folders from before rules existed become read & write rules.
            rules = (settings.sandboxPaths ?? []).map { SandboxRule(path: ($0 as NSString).abbreviatingWithTildeInPath, access: .readWrite) }
                + (settings.sandboxRules ?? [])
        }
        environmentText = (settings.environment ?? [:])
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "\n")
    }

    private func save() {
        var environment: [String: String] = [:]
        for line in environmentText.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            let key = parts.first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            guard !key.isEmpty, !key.hasPrefix("#") else { continue }
            environment[key] = parts.count > 1 ? String(parts[1]) : ""
        }
        settings.environment = environment.isEmpty ? nil : environment
        // The Sandbox tab edits either the shared profile or these settings' own fields.
        if var profile = profileDraft {
            profile.settings.hosts = SandboxEditor.hosts(from: hostsText)
            profile.settings.rules = SandboxEditor.cleaned(rules)
            model.updateSandboxProfile(profile)
        } else if settings.sandboxSource == .custom || (isGroup && settings.sandboxSource == nil) {
            settings.sandboxHosts = SandboxEditor.hosts(from: hostsText)
            settings.sandboxRules = SandboxEditor.cleaned(rules)
            settings.sandboxPaths = nil
        }

        switch target {
        case .workspace(let id):
            model.renameWorkspace(id, to: name)
            model.updateWorkspaceSettings(id, settings)
            if model.state.workspaces.first(where: { $0.id == id })?.iconID != iconID {
                model.setIcon(iconID, forWorkspace: id)
            }
        case .group(let id):
            model.renameGroup(id, to: name)
            model.updateGroupSettings(id, settings)
        }
        dismiss()
    }
}

import SwiftUI
import NemsProtocol

/// Read and write access, network, hosts and rules: the editor for a workspace's own
/// sandbox settings and for profiles. Sections, to go in a grouped form.
struct SandboxEditor: View {
    @Binding var readAccess: SandboxPolicy.ReadAccess?
    @Binding var writeAccess: SandboxPolicy.WriteAccess?
    @Binding var network: SandboxPolicy.Network?
    /// One host per line.
    @Binding var hostsText: String
    @Binding var rules: [SandboxRule]
    /// "Same as Client A" for a workspace whose group has settings to follow; nil when
    /// there is nothing to inherit, and an unset value shows the default.
    var inheritLabel: String?
    /// Rules a workspace also gets from its group.
    var inheritedRules: [SandboxRule] = []
    var inheritedFrom: String = ""

    var body: some View {
        Section {
            choice("Can read", $readAccess, default: SandboxDefaults.readAccess, Self.readOptions)
            choice("Can write", $writeAccess, default: SandboxDefaults.writeAccess, Self.writeOptions)
            choice("Network", $network, default: SandboxDefaults.network, Self.networkOptions)
            if network == .allowlist || (network == nil && inheritLabel != nil) {
                LabeledContent("Allowed hosts") {
                    TextEditor(text: $hostsText)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 50)
                        .scrollContentBackground(.hidden)
                }
            }
        } header: {
            Text("Access")
        } footer: {
            Text("“Its folder” is the folder the pane's shell starts in, usually the workspace folder. Writing to temporary folders, agent state, caches and the keychain, and reading the system, shell setup and toolchains, always work. Rules below allow or block more. With “Only allowed hosts”, one host per line is added to the defaults (agents' APIs, GitHub, package registries) and applies at once.")
                .foregroundStyle(.secondary)
        }

        Section {
            ForEach($rules) { $rule in
                HStack(spacing: 8) {
                    TextField("Path", text: $rule.path, prompt: Text(verbatim: ".env, dist, ~/shared, **/*.pem"))
                        .font(.system(size: 12, design: .monospaced))
                        .labelsHidden()
                    Picker("Access", selection: $rule.access) {
                        ForEach(SandboxRule.Access.allCases, id: \.self) { access in
                            Text(access.label).tag(access)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Button {
                        rules.removeAll { $0.id == rule.id }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove this rule")
                }
            }
            Button("Add Rule") { rules.append(SandboxRule(path: "", access: .blocked)) }
            if !inheritedRules.isEmpty {
                Text("Also \(inheritedRules.count == 1 ? "1 rule" : "\(inheritedRules.count) rules") from \(inheritedFrom); a rule here for the same path replaces it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Rules")
        } footer: {
            // Verbatim: as a string literal, ** and * would be read as Markdown.
            Text(verbatim: "A relative path (.env, dist, config/secrets) is inside the pane's folder; ~/ or / paths are anywhere. * matches within a name, ** any folders: **/.env* is every .env file. A rule covers everything in its folder; patterns win over folders, deeper folders over shallower ones. Rules apply to shells started after saving (pane menu › Restart Shell).")
                .foregroundStyle(.secondary)
        }
    }

    // Typed out: inferring them inside the pickers made the compiler crawl.
    private static let readOptions: [(SandboxPolicy.ReadAccess, String)] = [
        (SandboxPolicy.ReadAccess.everywhere, "Any file"),
        (SandboxPolicy.ReadAccess.allowedOnly, "Only files in its folder"),
    ]
    private static let writeOptions: [(SandboxPolicy.WriteAccess, String)] = [
        (SandboxPolicy.WriteAccess.folderOnly, "Only files in its folder"),
        (SandboxPolicy.WriteAccess.everywhere, "Any file"),
    ]
    private static let networkOptions: [(SandboxPolicy.Network, String)] = [
        (SandboxPolicy.Network.open, "Open"),
        (SandboxPolicy.Network.allowlist, "Only allowed hosts"),
        (SandboxPolicy.Network.off, "Off (localhost only)"),
    ]

    /// A picker of explicit choices. With something to inherit, it also offers "Same as
    /// …" (nil); without, nil shows as the default choice.
    @ViewBuilder
    private func choice<Value: Hashable>(_ title: String, _ value: Binding<Value?>, default defaultValue: Value, _ options: [(Value, String)]) -> some View {
        if let inheritLabel {
            Picker(title, selection: value) {
                Text(inheritLabel).tag(Value?.none)
                ForEach(options, id: \.0) { option in
                    Text(option.1).tag(Optional(option.0))
                }
            }
        } else {
            Picker(title, selection: Binding(
                get: { value.wrappedValue ?? defaultValue },
                set: { value.wrappedValue = $0 }
            )) {
                ForEach(options, id: \.0) { option in
                    Text(option.1).tag(option.0)
                }
            }
        }
    }

    static func hosts(from text: String) -> [String]? {
        let hosts = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return hosts.isEmpty ? nil : hosts
    }

    static func cleaned(_ rules: [SandboxRule]) -> [SandboxRule]? {
        let kept = rules
            .map { SandboxRule(id: $0.id, path: $0.path.trimmingCharacters(in: .whitespaces), access: $0.access) }
            .filter { !$0.path.isEmpty }
        return kept.isEmpty ? nil : kept
    }
}

/// The Sandbox tab of a workspace's or group's settings: whether new panes are sandboxed,
/// and where the settings come from (inherited, its own, or a shared profile).
struct SandboxSettingsTab: View {
    @Environment(AppModel.self) private var model
    @Binding var settings: SharedSettings
    @Binding var hostsText: String
    @Binding var rules: [SandboxRule]
    /// The profile being edited here, saved with the sheet.
    @Binding var profileDraft: SandboxProfile?
    let isGroup: Bool
    let parent: SharedSettings
    let parentName: String
    /// The workspace's name, for a new profile's name.
    let ownerName: String

    var body: some View {
        Form {
            Section {
                Picker("Sandbox new panes", selection: $settings.sandbox) {
                    Text(isGroup ? "Off" : "Inherit from \(parentName)").tag(Bool?.none)
                    Text("On").tag(Optional(true))
                    if !isGroup { Text("Off").tag(Optional(false)) }
                }
                Picker("Settings from", selection: sourceBinding) {
                    if !isGroup { Text("Inherit from \(parentName)").tag(SandboxSource?.none) }
                    Text(isGroup ? "This group" : "This workspace").tag(ownSettingsTag)
                    if !model.sandboxProfiles.isEmpty {
                        Divider()
                        ForEach(model.sandboxProfiles) { profile in
                            Text("Profile: \(profile.name)").tag(Optional(SandboxSource.profile(profile.id)))
                        }
                    }
                }
            } footer: {
                Text(sourceFooter)
                    .foregroundStyle(.secondary)
            }

            if profileDraft != nil {
                Section {
                    TextField("Profile name", text: Binding(
                        get: { profileDraft?.name ?? "" },
                        set: { profileDraft?.name = $0 }
                    ))
                } footer: {
                    Text(sharedByText)
                        .foregroundStyle(.secondary)
                }
                SandboxEditor(
                    readAccess: draftBinding(\.readAccess),
                    writeAccess: draftBinding(\.writeAccess),
                    network: draftBinding(\.network),
                    hostsText: $hostsText,
                    rules: $rules
                )
            } else if isCustom {
                SandboxEditor(
                    readAccess: $settings.sandboxReads,
                    writeAccess: $settings.sandboxWrites,
                    network: $settings.sandboxNetwork,
                    hostsText: $hostsText,
                    rules: $rules,
                    inheritLabel: inheritLabel,
                    inheritedRules: inheritedRules,
                    inheritedFrom: parentName
                )
                Section {
                    Button("Save as Profile…") { saveAsProfile() }
                        .help("Make these settings a profile other workspaces can use too")
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Source

    /// The choice for its own settings: a group's are its default (nil), a workspace's
    /// are `custom`.
    private var ownSettingsTag: SandboxSource? {
        isGroup ? nil : .custom
    }

    /// "Same as Client A" when the group has sandbox settings of its own to follow.
    private var inheritLabel: String? {
        if isGroup { return nil }
        if parent.sandboxSource == nil { return nil }
        return "Same as \(parentName)"
    }

    /// The group's own rules, which this workspace's rules add to.
    private var inheritedRules: [SandboxRule] {
        if isGroup { return [] }
        if let source = parent.sandboxSource, source != .custom { return [] }
        return parent.sandboxRules ?? []
    }

    private var isCustom: Bool {
        isGroup ? settings.sandboxSource == nil || settings.sandboxSource == .custom : settings.sandboxSource == .custom
    }

    private var sourceBinding: Binding<SandboxSource?> {
        Binding(
            get: { isGroup && settings.sandboxSource == .custom ? nil : settings.sandboxSource },
            set: { source in
                settings.sandboxSource = source
                if case .profile(let id)? = source, let profile = model.sandboxProfile(id) {
                    profileDraft = profile
                    hostsText = (profile.settings.hosts ?? []).joined(separator: "\n")
                    rules = profile.settings.rules ?? []
                } else {
                    profileDraft = nil
                    hostsText = (settings.sandboxHosts ?? []).joined(separator: "\n")
                    rules = AppModel.customSandboxSettings(settings).rules ?? []
                }
            }
        )
    }

    private func draftBinding<Value>(_ keyPath: WritableKeyPath<SandboxSettings, Value?>) -> Binding<Value?> {
        Binding(
            get: { profileDraft?.settings[keyPath: keyPath] ?? nil },
            set: { profileDraft?.settings[keyPath: keyPath] = $0 }
        )
    }

    private var sourceFooter: String {
        if profileDraft != nil {
            return "Changes to the profile apply to every workspace that uses it."
        }
        if !isGroup, settings.sandboxSource == nil {
            switch parent.sandboxSource {
            case .profile(let id)?:
                return "\(parentName) uses the profile “\(model.sandboxProfile(id)?.name ?? "deleted")”."
            default:
                return "Uses \(parentName)'s sandbox settings."
            }
        }
        return "Profiles are managed in Settings › Sandbox. Save these settings as one to share them."
    }

    private var sharedByText: String {
        guard let id = profileDraft?.id else { return "" }
        let users = model.workspaces(usingSandboxProfile: id).map(\.name)
        switch users.count {
        case 0: return "Not used by any workspace yet."
        case 1: return "Used by \(users[0])."
        default: return "Shared by \(users.count) workspaces: \(users.prefix(4).joined(separator: ", "))\(users.count > 4 ? "…" : "")."
        }
    }

    private func saveAsProfile() {
        let id = model.addSandboxProfile(
            named: "\(ownerName) sandbox",
            settings: SandboxSettings(
                network: settings.sandboxNetwork,
                readAccess: settings.sandboxReads,
                writeAccess: settings.sandboxWrites,
                hosts: SandboxEditor.hosts(from: hostsText),
                rules: SandboxEditor.cleaned(rules)
            )
        )
        sourceBinding.wrappedValue = .profile(id)
    }
}

/// Settings › Sandbox: the profiles workspaces can share.
struct SandboxProfilesSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: UUID?
    @State private var draft: SandboxProfile?
    @State private var hostsText = ""
    @State private var rules: [SandboxRule] = []

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 0) {
                List(selection: $selection) {
                    ForEach(model.sandboxProfiles) { profile in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile.name)
                            Text(usage(profile.id))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .tag(profile.id)
                    }
                }
                // A plain bordered list: a sidebar list would run up under the window's
                // toolbar.
                .listStyle(.bordered(alternatesRowBackgrounds: false))
                .overlay {
                    if model.sandboxProfiles.isEmpty {
                        Text("No profiles yet")
                            .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 4) {
                    Button {
                        selection = model.addSandboxProfile(named: "Sandbox profile")
                    } label: { Image(systemName: "plus") }
                        .help("New profile")
                    Button {
                        if let id = selection { selection = model.duplicateSandboxProfile(id) }
                    } label: { Image(systemName: "plus.square.on.square") }
                        .help("Duplicate")
                        .disabled(selection == nil)
                    Button {
                        if let id = selection { delete(id) }
                    } label: { Image(systemName: "minus") }
                        .help("Delete")
                        .disabled(selection == nil)
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(.vertical, 6)
            }
            .frame(width: 180)
            .padding([.leading, .vertical], 20)
            if draft != nil {
                Form {
                    Section {
                        TextField("Name", text: nameBinding)
                    } footer: {
                        Text("Workspaces and groups use a profile from their settings (Sandbox tab). Changes apply to all of them.")
                            .foregroundStyle(.secondary)
                    }
                    SandboxEditor(
                        readAccess: setting(\.readAccess),
                        writeAccess: setting(\.writeAccess),
                        network: setting(\.network),
                        hostsText: hostsBinding,
                        rules: rulesBinding
                    )
                }
                .formStyle(.grouped)
                // The form's own background would reach up under the window's toolbar
                // above this column only; the whole tab has one background instead.
                .scrollContentBackground(.hidden)
            } else {
                VStack(spacing: 8) {
                    Text("Sandbox profiles").font(.headline)
                    Text("A profile is a set of sandbox settings (what panes can read and write, network, rules) that several workspaces can share. Add one with +, or save a workspace's settings as a profile from its Sandbox tab.")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 300)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { if selection == nil { selection = model.sandboxProfiles.first?.id }; load() }
        .onChange(of: selection) { load() }
    }

    // MARK: - Bindings (each saves the profile)

    private func setting<Value>(_ keyPath: WritableKeyPath<SandboxSettings, Value?>) -> Binding<Value?> {
        Binding<Value?>(
            get: { draft?.settings[keyPath: keyPath] ?? nil },
            set: { newValue in
                draft?.settings[keyPath: keyPath] = newValue
                save()
            }
        )
    }

    private var nameBinding: Binding<String> {
        Binding<String>(
            get: { draft?.name ?? "" },
            set: { newValue in
                draft?.name = newValue
                save()
            }
        )
    }

    private var hostsBinding: Binding<String> {
        Binding<String>(
            get: { hostsText },
            set: { newValue in
                hostsText = newValue
                save()
            }
        )
    }

    private var rulesBinding: Binding<[SandboxRule]> {
        Binding<[SandboxRule]>(
            get: { rules },
            set: { newValue in
                rules = newValue
                save()
            }
        )
    }

    private func usage(_ id: UUID) -> String {
        let count = model.workspaces(usingSandboxProfile: id).count
        return count == 0 ? "Not used" : count == 1 ? "1 workspace" : "\(count) workspaces"
    }

    private func load() {
        draft = selection.flatMap(model.sandboxProfile)
        hostsText = (draft?.settings.hosts ?? []).joined(separator: "\n")
        rules = draft?.settings.rules ?? []
    }

    /// Saved as edited: the profile is shared, there is no sheet to confirm.
    private func save() {
        guard var profile = draft else { return }
        profile.settings.hosts = SandboxEditor.hosts(from: hostsText)
        profile.settings.rules = SandboxEditor.cleaned(rules)
        model.updateSandboxProfile(profile)
    }

    private func delete(_ id: UUID) {
        let users = model.workspaces(usingSandboxProfile: id)
        if !users.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Delete “\(model.sandboxProfile(id)?.name ?? "")”?"
            alert.informativeText = "\(users.count == 1 ? "1 workspace uses it" : "\(users.count) workspaces use it"). They keep its settings, as their own."
            alert.addButton(withTitle: "Delete")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        model.deleteSandboxProfile(id)
        selection = model.sandboxProfiles.first?.id
    }
}

import Foundation
import NemsAgents
import NemsProtocol
import NemsRemote
import Observation
import os

/// The Mac app's half of iPhone and iPad access (spec 7). The background server owns
/// the connections, pairing, encryption and terminals (`RemoteHost`); the app tells it
/// the layout (`publishOverview`) and answers what only it knows: notes, code changes,
/// files, and changes to tabs, panes and keep-awake.
@Observable
final class RemoteAccessController {
    static let shared = RemoteAccessController()

    /// From the server: on or off, the port, the paired devices.
    private(set) var status = RemoteHostStatus()
    /// The code on screen while pairing, until it is used or expires.
    private(set) var invitation: PairingInvitation?
    /// The code to type on a phone, while Settings shows it.
    private(set) var pairingCode: RemotePairingCode?
    /// The remote activity log, newest last, once loaded.
    private(set) var log: [RemoteLogEntry] = []

    /// Settings is on screen: the server renews the code only then.
    @ObservationIgnored private var showsPairingCode = false
    @ObservationIgnored private var publishTask: Task<Void, Never>?
    @ObservationIgnored private var changesTask: Task<Void, Never>?
    @ObservationIgnored private var lastPublished: RemoteOverview?
    /// Files changed per pane, while a device is connected.
    @ObservationIgnored private var changeCounts: [UUID: RemoteChangeCount] = [:]
    @ObservationIgnored private let logger = Logger(subsystem: "dev.nems", category: "remote")

    /// Placeholder: the server puts in the Mac's real id and name.
    private static let placeholderMacID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    private init() {}

    /// On this network.
    var isEnabled: Bool { status.isEnabled }
    /// The "From anywhere" switch; it works with Nems Pro.
    var isAnywhereOn: Bool { status.isAnywhereEnabled ?? status.isEnabled }
    /// A code is of use: a phone on this network, or through the relay, can reach this Mac.
    var canPair: Bool { status.isEnabled || status.relay?.isConnected == true }
    var connectedDevices: [RemoteDevice] { status.connectedDevices }

    // MARK: - Talking to the server

    private func send(_ message: RemoteAppMessage) {
        guard let json = try? JSONEncoder.nemsRemote.encode(message) else { return }
        ServerClient.shared.send(.remote(json))
    }

    /// The server (re)connected: it learns the layout again.
    func serverConnected() {
        lastPublished = nil
        pairingCode = nil
        startPublishing()
        if showsPairingCode { send(.showPairingCode(true)) }
        // The server uses the relay only once it knows the account, or that this build
        // has no plans. Before the Keychain was read, `AccountController.start` sends it.
        if AccountController.shared.hasLoaded { sendAccount() }
    }

    func receive(_ json: Data) {
        guard let message = try? JSONDecoder.nemsRemote.decode(RemoteServerMessage.self, from: json) else { return }
        switch message {
        case .status(let status):
            self.status = status
            updateChangeCounting()
            useBuiltInRelay()
            // A server that just started doesn't have the account yet.
            if status.relay?.hasAccount == false, AccountController.shared.token != nil { sendAccount() }
        case .pairingInvitation(let invitation):
            self.invitation = invitation
        case .pairingCode(let code):
            pairingCode = code
        case .paired(let device):
            invitation = nil
            Analytics.track("device_paired", ["platform": device.kind.lowercased().hasPrefix("ipad") ? "ipad" : "iphone"])
        case .request(let id, let device, let request):
            Task { await answer(id, request, from: device) }
        case .log(let entries):
            log = entries
        case .logEntry(let entry):
            log.append(entry)
            if log.count > 500 { log.removeFirst(log.count - 500) }
        }
    }

    // MARK: - Settings actions

    func setEnabled(_ enabled: Bool) {
        if enabled, !status.isEnabled { Analytics.track("remote_enabled") }
        status.isEnabled = enabled
        if !enabled {
            invitation = nil
            pairingCode = nil
        }
        send(.setEnabled(enabled))
        if enabled, showsPairingCode { send(.showPairingCode(true)) }
    }

    func showPairingCode(_ shown: Bool) {
        guard shown != showsPairingCode else { return }
        showsPairingCode = shown
        send(.showPairingCode(shown))
    }

    func newPairingCode() {
        send(.newPairingCode)
    }

    func setAnywhereEnabled(_ enabled: Bool) {
        status.isAnywhereEnabled = enabled
        send(.setAnywhereEnabled(enabled))
    }

    func startPairing() {
        invitation = nil
        send(.startPairing(macName: Host.current().localizedName ?? "Mac"))
    }

    func cancelPairing() {
        invitation = nil
        send(.cancelPairing)
    }

    func setAccess(_ access: RemoteAccess, for device: RemoteDevice) {
        send(.setAccess(deviceID: device.id, access))
    }

    private var sentRegistrationKey = false

    /// Access from anywhere goes through the relay this build was made with, and no
    /// other (`NEMS_RELAY_URL`); the user never sees or chooses it.
    private func useBuiltInRelay() {
        let builtIn = BuildConfig.relayURL
        // Also once per launch while this Mac isn't registered: the server may have the
        // relay from before without the key (a build without one), and registering
        // needs it.
        let needsKey = builtIn != nil && status.relay?.hostID == nil && !sentRegistrationKey
        guard status.relay?.url != builtIn || needsKey else { return }
        sentRegistrationKey = true
        // Once per server status: the server answers with the new relay.
        status.relay = builtIn.map { RemoteRelayStatus(url: $0) }
        send(.setRelay(url: builtIn, registrationKey: BuildConfig.relayRegistrationKey))
    }

    /// The account signed in on this Mac, for the relay pass the server keeps (the relay
    /// lets this Mac in only with Nems Pro). After each account check, sign in and out.
    func sendAccount() {
        send(.setAccount(websiteURL: BuildConfig.websiteURL, token: AccountController.shared.token))
    }

    /// Nems Pro can be had: this build has a relay and a website to buy it on.
    var offersPlans: Bool { BuildConfig.relayURL != nil && BuildConfig.websiteURL != nil }

    func remove(_ device: RemoteDevice) {
        status.devices.removeAll { $0.id == device.id }
        send(.removeDevice(device.id))
    }

    func loadLog() {
        send(.loadLog(limit: 500))
    }

    func clearLog() {
        log.removeAll()
        send(.clearLog)
    }

    // MARK: - The overview

    /// Publishes the layout whenever it changes. Cheap: names and ids only; the server
    /// adds the live sessions.
    private func startPublishing() {
        publishTask?.cancel()
        publishTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.publishIfChanged()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func publishIfChanged() {
        let overview = buildOverview()
        // The time it was made doesn't count as a change.
        var comparable = overview
        comparable.updatedAt = lastPublished?.updatedAt ?? overview.updatedAt
        guard comparable != lastPublished else { return }
        lastPublished = overview
        send(.publishOverview(overview))
    }

    /// The workspace's terminal theme (its own, its group's or the app's).
    private static func terminalColors(for workspace: Workspace) -> RemoteTerminalColors {
        let name = AppModel.shared.effectiveSettings(for: workspace).terminalTheme
        let theme = name.flatMap { ThemeLibrary.shared.theme(named: $0) } ?? AppearanceStore.shared.activeTheme
        return RemoteTerminalColors(
            background: theme.background,
            foreground: theme.foreground,
            cursor: theme.cursor,
            cursorText: theme.cursorText,
            selectionBackground: theme.selectionBackground,
            selectionForeground: theme.selectionForeground,
            palette: Array(theme.palette.prefix(16))
        )
    }

    private func buildOverview() -> RemoteOverview {
        let model = AppModel.shared
        let keepAwake = KeepAwakeController.shared
        let mac = RemoteMacInfo(
            id: Self.placeholderMacID,
            name: "",
            keepAwake: RemoteKeepAwake(mode: Self.remoteMode(keepAwake.mode), summary: keepAwake.summary)
        )
        let groups = model.state.groups.map { RemoteGroup(id: $0.id, name: $0.name) }
        let workspaces = model.state.workspaces.map { workspace in
            RemoteWorkspace(
                id: workspace.id,
                name: workspace.name,
                colorHex: model.color(for: workspace),
                path: workspace.path,
                branch: model.branches[workspace.id],
                groupID: workspace.groupID,
                // Simulator panes are for this Mac only: a tab of nothing else isn't sent.
                tabs: workspace.tabs.filter { tab in tab.root.panes.contains { !$0.isSimulator } }.map { tab in
                    // Laid out without them, so the others fill the room on the phone.
                    let root = tab.root.panes.filter(\.isSimulator).reduce(tab.root) { $0.removing($1.id) ?? $0 }
                    var frames: [UUID: RemoteRect] = [:]
                    Self.layout(root, in: .whole, into: &frames)
                    let panes = root.panes
                    // A focused simulator isn't on the phone: the tab's first other pane is.
                    let focused = panes.contains { $0.id == tab.focusedPaneID } ? tab.focusedPaneID : panes[0].id
                    let title = tab.customTitle.flatMap { $0.isEmpty ? nil : $0 }
                        ?? (focused == tab.focusedPaneID ? model.title(for: tab) : model.paneTitle(focused))
                    return RemoteTab(
                        id: tab.id,
                        title: title,
                        isPinned: tab.isPinned,
                        // Depth first: left to right, top to bottom, as on the Mac.
                        panes: panes.filter(\.isTerminal).map { pane in
                            RemotePane(
                                id: pane.id,
                                frame: frames[pane.id] ?? .whole,
                                workingDirectory: pane.workingDirectory,
                                isSandboxed: model.registry.existingTerminal(pane.id)?.spec.sandbox != nil,
                                changes: changeCounts[pane.id],
                                parentPaneID: pane.parentPaneID,
                                // The dot's state, not the count: it changes rarely.
                                hidden: pane.hidden ? RemoteHiddenPane(activity: model.hiddenPaneState(pane.id).remote) : nil
                            )
                        },
                        focusedPaneID: focused,
                        hasNote: NoteStore.shared.hasNote(tab.id),
                        browsers: panes.filter(\.isBrowser).map { pane in
                            RemoteBrowserPane(
                                id: pane.id,
                                frame: frames[pane.id] ?? .whole,
                                url: BrowserRegistry.shared.existing(pane.id)?.url?.absoluteString ?? pane.browser?.url ?? "",
                                title: model.browserTitle(pane.id) ?? "",
                                driver: BrowserRegistry.shared.existing(pane.id)?.driver,
                                localPorts: DevServerMonitor.shared.servers(inWorkspace: workspace.id).map(\.port)
                            )
                        }
                    )
                },
                selectedTabID: workspace.selectedTabID.flatMap { id in
                    workspace.tabs.first { $0.id == id }?.root.panes.contains { !$0.isSimulator } == true ? id : nil
                },
                terminalColors: Self.terminalColors(for: workspace),
                // Only the id: the phone asks for the picture when it hasn't got it.
                iconID: workspace.iconID
            )
        }
        return RemoteOverview(mac: mac, groups: groups, workspaces: workspaces)
    }

    /// Where each pane sits in the tab, in the unit square.
    private static func layout(_ node: PaneNode, in rect: RemoteRect, into frames: inout [UUID: RemoteRect]) {
        switch node {
        case .leaf(let pane):
            frames[pane.id] = rect
        case .split(_, let axis, let ratio, let first, let second):
            if axis == .horizontal {
                let width = rect.width * ratio
                layout(first, in: RemoteRect(x: rect.x, y: rect.y, width: width, height: rect.height), into: &frames)
                layout(second, in: RemoteRect(x: rect.x + width, y: rect.y, width: rect.width - width, height: rect.height), into: &frames)
            } else {
                let height = rect.height * ratio
                layout(first, in: RemoteRect(x: rect.x, y: rect.y, width: rect.width, height: height), into: &frames)
                layout(second, in: RemoteRect(x: rect.x, y: rect.y + height, width: rect.width, height: rect.height - height), into: &frames)
            }
        }
    }

    // MARK: - Files changed per pane

    /// The pane list shows how many files each pane changed; counted only while a
    /// device is connected, every 15 seconds.
    private func updateChangeCounting() {
        guard !connectedDevices.isEmpty else {
            changesTask?.cancel()
            changesTask = nil
            return
        }
        guard changesTask == nil else { return }
        changesTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.countChanges()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    /// A simulator pane isn't sent to devices; one asked for by id was never shown there.
    private func refuseIfOnlyOnMac(_ paneID: UUID) throws {
        if AppModel.shared.paneContext(paneID)?.pane.isSimulator == true {
            throw RemoteAnswerError("That pane is only on your Mac.")
        }
    }

    private func countChanges() async {
        var byRoot: [String: RemoteChangeCount] = [:]
        var counts: [UUID: RemoteChangeCount] = [:]
        for (_, _, pane) in AppModel.shared.allPanes where pane.isTerminal {
            guard let root = await Git.root(of: folder(of: pane.id) ?? pane.workingDirectory) else { continue }
            if byRoot[root] == nil {
                let snapshot = await Git.snapshot(in: root)
                byRoot[root] = RemoteChangeCount(
                    files: snapshot.files.count,
                    added: snapshot.lineCounts.values.reduce(0) { $0 + $1.added },
                    removed: snapshot.lineCounts.values.reduce(0) { $0 + $1.removed }
                )
            }
            counts[pane.id] = byRoot[root]
        }
        changeCounts = counts
    }

    // MARK: - Answering requests

    private func answer(_ id: UUID, _ request: RemoteRequest, from device: RemoteDevice) async {
        let response: RemoteResponse
        do {
            response = try await respond(to: request)
        } catch let error as RemoteAnswerError {
            response = .failure(error.message)
        } catch {
            response = .failure(error.localizedDescription)
        }
        // Tabs or panes changed: the server knows the new layout before the answer,
        // so the phone's next overview (and the log) has them.
        if request.needsFullAccess { publishIfChanged() }
        send(.reply(requestID: id, response))
    }

    private func respond(to request: RemoteRequest) async throws -> RemoteResponse {
        let model = AppModel.shared
        switch request {
        case .note(let tabID):
            return .note(note(for: tabID))

        case .noteAsset(let tabID, let path):
            let folder = NoteStore.folder(for: tabID).path
            guard let file = Self.resolve(path, under: folder) else { throw RemoteAnswerError("No such image in the note.") }
            let size = (try? FileManager.default.attributesOfItem(atPath: file)[.size] as? Int) ?? 0
            guard size <= 20 * 1024 * 1024, let data = FileManager.default.contents(atPath: file) else {
                throw RemoteAnswerError("The image is too large to send.")
            }
            return .asset(data)

        case .changes(let paneID):
            let folder = try folderOrFail(paneID)
            guard let root = await Git.root(of: folder) else {
                return .changes(RemoteChanges(paneID: paneID, repositoryRoot: nil))
            }
            let snapshot = await Git.snapshot(in: root)
            let files = snapshot.files.map { file in
                let counts = snapshot.lineCounts[file.path]
                return RemoteFileChange(path: file.path, oldPath: file.oldPath, kind: Self.kind(file.kind), isStaged: file.hasStagedChanges, added: counts?.added, removed: counts?.removed)
            }
            let branch = snapshot.branch
            return .changes(RemoteChanges(
                paneID: paneID, repositoryRoot: root, branch: branch.branch, files: files,
                upstream: branch.upstream, ahead: branch.ahead, behind: branch.behind,
                canPush: branch.ahead > 0 || (branch.upstream == nil && branch.pushRemote != nil && branch.branch != nil),
                messageAgent: model.location(ofPane: paneID).flatMap { location in
                    model.commitMessageAgent(inTab: model.state.workspaces[location.workspace].tabs[location.tab].id)
                }
            ))

        case .diff(let paneID, let path):
            let folder = try folderOrFail(paneID)
            guard let root = await Git.root(of: folder) else { throw RemoteAnswerError("This pane's folder isn't in a git repository.") }
            let snapshot = await Git.snapshot(in: root)
            guard let file = snapshot.files.first(where: { $0.path == path }) else { throw RemoteAnswerError("\(path) has no changes now.") }
            let diff = await Git.diff(of: file, in: root)
            return .diff(Self.remoteDiff(diff, paneID: paneID, path: path))

        case .listFiles(let paneID, let path):
            let base = try await browseRoot(paneID)
            guard let folder = Self.resolve(path, under: base) else { throw RemoteAnswerError("That folder is outside the pane's folder.") }
            return .files(try Self.list(folder, relativeTo: base))

        case .readFile(let paneID, let path):
            let base = try await browseRoot(paneID)
            guard let file = Self.resolve(path, under: base) else { throw RemoteAnswerError("That file is outside the pane's folder.") }
            return .file(Self.read(file, path: path))

        case .newTab(let workspaceID, let command):
            guard model.state.workspaces.contains(where: { $0.id == workspaceID }) else { throw RemoteAnswerError("That workspace no longer exists.") }
            guard let pane = model.openTab(runningCommand: command, in: nil, workspace: workspaceID, after: nil, parent: nil, select: false),
                  let tab = model.paneContext(pane)?.tab else { throw RemoteAnswerError("Couldn't open a tab.") }
            await waitUntilRunning(pane)
            return .tabOpened(tabID: tab.id, paneID: pane)

        case .closeTab(let tabID):
            guard model.location(ofTab: tabID) != nil else { throw RemoteAnswerError("That tab is already closed.") }
            model.closeTab(tabID)
            return .ok

        case .splitPane(let paneID, let vertical, let command):
            try refuseIfOnlyOnMac(paneID)
            guard let pane = model.splitForRemote(paneID, axis: vertical ? .vertical : .horizontal, command: command) else {
                throw RemoteAnswerError("That pane no longer exists.")
            }
            await waitUntilRunning(pane)
            return .paneOpened(paneID: pane)

        case .browserFrame(let paneID, let maxWidth, let after):
            guard let browser = model.browser(forPane: paneID) else { throw RemoteAnswerError("That browser pane is closed on your Mac.") }
            return .browserFrame(try await browser.remoteFrame(paneID: paneID, maxWidth: maxWidth, after: after))

        case .browserAction(let paneID, let action, let maxWidth):
            guard let browser = model.browser(forPane: paneID) else { throw RemoteAnswerError("That browser pane is closed on your Mac.") }
            try await browser.perform(action)
            return .browserFrame(try await browser.remoteFrame(paneID: paneID, maxWidth: maxWidth, after: nil))

        case .browserCookies(let paneID, let url):
            guard let browser = model.browser(forPane: paneID) else { throw RemoteAnswerError("That browser pane is closed on your Mac.") }
            return .cookies(await browser.cookies(for: url))

        case .closePane(let paneID):
            guard model.location(ofPane: paneID) != nil else { throw RemoteAnswerError("That pane is already closed.") }
            try refuseIfOnlyOnMac(paneID)
            model.closePane(paneID)
            return .ok

        case .setKeepAwake(let mode):
            KeepAwakeController.shared.setMode(Self.macMode(mode))
            lastPublished = nil
            return .ok

        case .saveNote(let tabID, let markdown, let replacing):
            guard model.location(ofTab: tabID) != nil else { throw RemoteAnswerError("That tab is closed on your Mac.") }
            // Edited on the Mac too since the phone loaded it: never write over that.
            guard NoteStore.shared.text(for: tabID) == replacing else { return .noteConflict(note(for: tabID)) }
            NoteStore.shared.update(tabID, text: markdown)
            return .note(note(for: tabID))

        case .addNoteImage(let tabID, let data, let fileExtension):
            guard model.location(ofTab: tabID) != nil else { throw RemoteAnswerError("That tab is closed on your Mac.") }
            guard !data.isEmpty, data.count <= 20 * 1024 * 1024 else { throw RemoteAnswerError("The image is too large to add.") }
            let ext = fileExtension.lowercased()
            guard ["jpg", "jpeg", "png", "gif", "heic"].contains(ext) else { throw RemoteAnswerError("That isn't an image Nems can add.") }
            // Named like the Mac editor's pasted images, beside them in `assets/`.
            let name = "image-\(UUID().uuidString.prefix(8).lowercased()).\(ext)"
            do {
                try data.write(to: NoteStore.assetsFolder(for: tabID).appending(path: name), options: .atomic)
            } catch {
                throw RemoteAnswerError("Couldn't save the image on your Mac.")
            }
            return .noteImageAdded(path: "assets/\(name)")

        case .commit(let paneID, let message, let paths):
            let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !message.isEmpty else { throw RemoteAnswerError("Write a commit message.") }
            let folder = try folderOrFail(paneID)
            guard let root = await Git.root(of: folder) else { throw RemoteAnswerError("This pane's folder isn't in a git repository.") }
            // Only files that have changes now, with a rename's old path.
            let wanted = Set(paths)
            let chosen = await Git.snapshot(in: root).files.filter { wanted.contains($0.path) }
            guard !chosen.isEmpty else { throw RemoteAnswerError("Those files have no changes now.") }
            let result = await Git.commit(message: message, paths: chosen.map(\.path) + chosen.compactMap(\.oldPath), in: root)
            guard result.succeeded else { throw RemoteAnswerError(result.message.isEmpty ? "The commit failed." : result.message) }
            return .committed(summary: result.output.split(separator: "\n").first.map(String.init) ?? "Committed.")

        case .writeCommitMessage(let paneID, let paths):
            let folder = try folderOrFail(paneID)
            guard let root = await Git.root(of: folder) else { throw RemoteAnswerError("This pane's folder isn't in a git repository.") }
            guard let location = model.location(ofPane: paneID),
                  let agent = model.commitMessageAgent(inTab: model.state.workspaces[location.workspace].tabs[location.tab].id) else {
                throw RemoteAnswerError("Open Claude Code or Codex in this tab to write commit messages.")
            }
            let wanted = Set(paths)
            let chosen = await Git.snapshot(in: root).files.filter { wanted.contains($0.path) }
            guard !chosen.isEmpty else { throw RemoteAnswerError("Those files have no changes now.") }
            let diff = await Self.commitDiff(of: chosen, in: root)
            do {
                let message = try await CommitMessageWriter.write(agent: agent, diff: diff)
                Analytics.track("commit_message_generated", ["agent": agent, "ok": true, "remote": true])
                return .commitMessage(message)
            } catch {
                Analytics.track("commit_message_generated", ["agent": agent, "ok": false, "remote": true])
                throw RemoteAnswerError(error.localizedDescription)
            }

        case .push(let paneID):
            let folder = try folderOrFail(paneID)
            guard let root = await Git.root(of: folder) else { throw RemoteAnswerError("This pane's folder isn't in a git repository.") }
            let state = await Git.snapshot(in: root).branch
            guard state.branch != nil else { throw RemoteAnswerError("There's no branch checked out to push.") }
            guard state.ahead > 0 || (state.upstream == nil && state.pushRemote != nil) else {
                throw RemoteAnswerError(state.upstream == nil && state.pushRemote == nil
                    ? "This repository has no remote to push to."
                    : "Nothing to push: \(state.branch ?? "the branch") is up to date with \(state.upstream ?? "its remote").")
            }
            let result = await Git.push(state, in: root)
            guard result.succeeded else { throw RemoteAnswerError(ReviewModel.explainPush(result.message)) }
            let target = state.upstream ?? state.pushRemote.map { "\($0)/\(state.branch ?? "")" }
            return .pushed(summary: "Pushed \(state.branch ?? "the branch")\(target.map { " to \($0)" } ?? "").")

        default:
            // The server answers everything else itself.
            return .failure("Unexpected request.")
        }
    }

    private func note(for tabID: UUID) -> RemoteNote {
        let folder = NoteStore.folder(for: tabID)
        let assets = (try? FileManager.default.contentsOfDirectory(atPath: NoteStore.assetsFolder(for: tabID).path)) ?? []
        let edited = try? FileManager.default.attributesOfItem(atPath: folder.appending(path: "note.md").path)[.modificationDate] as? Date
        return RemoteNote(
            tabID: tabID,
            markdown: NoteStore.shared.text(for: tabID),
            assets: assets.filter { !$0.hasPrefix(".") }.sorted().map { "assets/\($0)" },
            editedAt: edited
        )
    }

    /// Where the pane is now.
    private func folder(of paneID: UUID) -> String? {
        AppModel.shared.registry.existingTerminal(paneID)?.currentDirectory
            ?? AppModel.shared.paneContext(paneID)?.pane.workingDirectory
    }

    private func folderOrFail(_ paneID: UUID) throws -> String {
        guard let folder = folder(of: paneID) else { throw RemoteAnswerError("That pane no longer exists.") }
        return folder
    }

    /// The file browser shows the pane's repository, or its folder outside one.
    private func browseRoot(_ paneID: UUID) async throws -> String {
        let folder = try folderOrFail(paneID)
        return await Git.root(of: folder) ?? folder
    }

    /// A pane the phone just opened: its session exists before the answer goes back,
    /// so the phone can open the terminal right away.
    private func waitUntilRunning(_ paneID: UUID) async {
        for _ in 0..<50 {
            if AppModel.shared.registry.existingTerminal(paneID)?.attachState == .attached { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: - Files

    /// `relative` inside `base`, with symlinks resolved; nil when it leads outside.
    static func resolve(_ relative: String, under base: String) -> String? {
        let root = URL(fileURLWithPath: base).standardizedFileURL.resolvingSymlinksInPath().path
        let joined = relative.isEmpty ? root : (root as NSString).appendingPathComponent(relative)
        let resolved = URL(fileURLWithPath: joined).standardizedFileURL.resolvingSymlinksInPath().path
        return resolved == root || resolved.hasPrefix(root + "/") ? resolved : nil
    }

    static let listLimit = 2000
    static let readLimit = 1024 * 1024

    static func list(_ folder: String, relativeTo base: String) throws -> [RemoteFileEntry] {
        let root = URL(fileURLWithPath: base).standardizedFileURL.resolvingSymlinksInPath().path
        let url = URL(fileURLWithPath: folder, isDirectory: true)
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        guard let items = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys) else {
            throw RemoteAnswerError("Can't read that folder.")
        }
        let entries = items.compactMap { item -> RemoteFileEntry? in
            let name = item.lastPathComponent
            guard name != ".git", name != ".DS_Store" else { return nil }
            let values = try? item.resourceValues(forKeys: Set(keys))
            let path = String(item.standardizedFileURL.resolvingSymlinksInPath().path.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return RemoteFileEntry(path: path, name: name, isDirectory: values?.isDirectory ?? false, size: values?.fileSize.map(Int64.init), modifiedAt: values?.contentModificationDate)
        }
        // Folders first, then by name.
        return entries.sorted { lhs, rhs in
            lhs.isDirectory != rhs.isDirectory ? lhs.isDirectory : lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }.prefix(listLimit).map { $0 }
    }

    static func read(_ file: String, path: String) -> RemoteFileContent {
        let language = SyntaxLanguage.name(for: path)
        guard let handle = FileHandle(forReadingAtPath: file) else {
            return RemoteFileContent(path: path, text: nil, isBinary: false, language: language)
        }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: readLimit + 1)) ?? Data()
        let isTruncated = data.count > readLimit
        let head = data.prefix(8192)
        // A NUL byte early on: not text.
        if head.contains(0) {
            return RemoteFileContent(path: path, text: nil, isBinary: true, language: language)
        }
        let text = String(decoding: data.prefix(readLimit), as: UTF8.self)
        return RemoteFileContent(path: path, text: text, isTruncated: isTruncated, language: language)
    }

    // MARK: - Conversions

    /// What the commit of these files would take, for the agent to describe: the diff
    /// against HEAD with its stat, and the start of each new (untracked) file.
    private static func commitDiff(of files: [GitFileChange], in root: String) async -> String {
        let tracked = files.filter { $0.kind != .untracked }
        let paths = tracked.map(\.path) + tracked.compactMap(\.oldPath)
        var parts: [String] = []
        if !paths.isEmpty {
            let options = ["--no-color", "--no-ext-diff", "--find-renames"]
            async let stat = Git.run(["diff", "HEAD"] + options + ["--stat", "--"] + paths, in: root, outputLimit: 16_000)
            async let patch = Git.run(["diff", "HEAD"] + options + ["-U2", "--"] + paths, in: root, outputLimit: CommitMessageWriter.diffLimit)
            let (summary, changes) = await (stat, patch)
            parts += [summary.output, changes.output]
        }
        for file in files where file.kind == .untracked {
            let url = URL(fileURLWithPath: root).appending(path: file.path)
            let start = (try? FileHandle(forReadingFrom: url)).flatMap { handle in
                defer { try? handle.close() }
                return try? handle.read(upToCount: 4000)
            }
            let text = start.map { String(decoding: $0, as: UTF8.self) } ?? ""
            parts.append("New file \(file.path):\n\(text)")
        }
        return String(parts.joined(separator: "\n").prefix(CommitMessageWriter.diffLimit + 16_000))
    }

    private static func kind(_ kind: GitFileChange.Kind) -> RemoteFileChange.Kind {
        switch kind {
        case .modified: .modified
        case .added: .added
        case .deleted: .deleted
        case .renamed: .renamed
        case .untracked: .untracked
        case .conflicted: .conflicted
        }
    }

    /// At most this many lines go to the phone for one file.
    static let diffLineLimit = 5000

    private static func remoteDiff(_ diff: GitDiff, paneID: UUID, path: String) -> RemoteDiff {
        var remaining = diffLineLimit
        var isTruncated = diff.isTruncated
        var hunks: [RemoteDiff.Hunk] = []
        for hunk in diff.hunks {
            guard remaining > 0 else {
                isTruncated = true
                break
            }
            let lines = hunk.lines.prefix(remaining).compactMap { line -> RemoteDiff.Line? in
                switch line.kind {
                case .context: RemoteDiff.Line(kind: .context, text: line.text, oldNumber: line.oldNumber, newNumber: line.newNumber)
                case .added: RemoteDiff.Line(kind: .added, text: line.text, oldNumber: nil, newNumber: line.newNumber)
                case .removed: RemoteDiff.Line(kind: .removed, text: line.text, oldNumber: line.oldNumber, newNumber: nil)
                case .note: nil
                }
            }
            remaining -= hunk.lines.count
            if remaining < 0 { isTruncated = true }
            hunks.append(RemoteDiff.Hunk(header: hunk.header, lines: Array(lines)))
        }
        return RemoteDiff(paneID: paneID, path: path, hunks: hunks, isBinary: diff.isBinary, isTruncated: isTruncated, language: SyntaxLanguage.name(for: path))
    }

    static func remoteMode(_ mode: KeepAwakeController.Mode) -> RemoteKeepAwake.Mode {
        switch mode {
        case .off: .off
        case .on: .indefinitely
        case .until(let date): .until(date)
        case .untilAgentsFinish: .untilAgentsFinish
        case .automatic: .automatic
        }
    }

    static func macMode(_ mode: RemoteKeepAwake.Mode) -> KeepAwakeController.Mode {
        switch mode {
        case .off: .off
        case .indefinitely: .on
        case .until(let date): .until(date)
        case .untilAgentsFinish: .untilAgentsFinish
        case .automatic: .automatic
        }
    }
}

/// A request the app can't answer, in words for the phone.
struct RemoteAnswerError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// Language names for highlighting on the phone, from the file name.
enum SyntaxLanguage {
    static func name(for path: String) -> String? {
        let name = (path as NSString).lastPathComponent.lowercased()
        if name == "dockerfile" { return "dockerfile" }
        if name == "makefile" { return "makefile" }
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty else { return nil }
        let aliases = ["js": "javascript", "mjs": "javascript", "cjs": "javascript", "jsx": "javascript",
                       "ts": "typescript", "tsx": "typescript", "py": "python", "rb": "ruby", "rs": "rust",
                       "md": "markdown", "yml": "yaml", "sh": "shell", "zsh": "shell", "bash": "shell",
                       "h": "c", "hpp": "cpp", "cc": "cpp", "m": "objectivec", "kt": "kotlin"]
        return aliases[ext] ?? ext
    }
}

extension AppModel {
    /// A split asked for from a phone: like ⌘D, but focus on the Mac stays where it is,
    /// and the new pane's session starts right away (it isn't on screen to start itself).
    func splitForRemote(_ paneID: UUID, axis: SplitAxis, command: String?) -> UUID? {
        guard let location = location(ofPane: paneID) else { return nil }
        let tab = state.workspaces[location.workspace].tabs[location.tab]
        let source = tab.root.pane(paneID)
        let directory = registry.existingTerminal(paneID)?.currentDirectory
            ?? source?.workingDirectory
            ?? state.workspaces[location.workspace].path
        let pane = Pane(workingDirectory: directory, fontSize: source?.fontSize)
        state.workspaces[location.workspace].tabs[location.tab].root = tab.root.splitting(paneID, axis: axis, with: pane)
        _ = terminal(for: pane, in: state.workspaces[location.workspace])
        if let command { runWhenReady(command, in: pane.id) }
        return pane.id
    }
}

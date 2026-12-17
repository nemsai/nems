import SwiftUI
import NemsProtocol

/// What importing a file would do, with a choice for each project that clashes with one
/// already here. Nothing is written until Import.
struct TasksImportSheet: View {
    let request: TasksModel.ImportRequest

    /// The user's choice for one project of the file.
    private struct Choice: Equatable {
        enum Mode: Hashable { case create, merge, copy, skip }
        var mode: Mode
        var key: String
    }

    @State private var choices: [String: Choice] = [:]
    @State private var report: TaskImportReport?
    @State private var isImporting = false
    @State private var model = TasksModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(report == nil ? "Import tasks" : "Imported")
                    .font(.system(size: 15, weight: .semibold))
                Text(URL(fileURLWithPath: request.path).lastPathComponent)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.bottom, 16)

            if let report {
                reportView(report)
            } else {
                preview
            }

            Spacer(minLength: 18)

            HStack {
                if isImporting { ProgressView().controlSize(.small) }
                Spacer()
                if report == nil {
                    Button("Cancel") { model.importPreview = nil }
                        .keyboardShortcut(.cancelAction)
                        .buttonStyle(TaskOutlineButtonStyle())
                    Button("Import") { runImport() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(TaskOutlineButtonStyle(isProminent: true))
                        .disabled(isImporting || !isValid)
                } else {
                    Button("Done") { model.importPreview = nil }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(TaskOutlineButtonStyle(isProminent: true))
                }
            }
        }
        .padding(22)
        .frame(width: 500)
        .frame(minHeight: 340)
        .background(Theme.chromeBackground)
        .task { await prepareChoices() }
    }

    // MARK: - Preview

    private var preview: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !request.preview.projects.isEmpty {
                sectionTitle("Projects")
                VStack(spacing: 0) {
                    ForEach(Array(request.preview.projects.enumerated()), id: \.element.id) { index, project in
                        if index > 0 { Theme.hairline.frame(height: 1) }
                        projectRow(project)
                    }
                }
                .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.border))
            }
            if !request.preview.templateNames.isEmpty {
                sectionTitle("Templates")
                Text(request.preview.templateNames.joined(separator: ", "))
                    .font(.system(size: 13))
                Text("A template with the same id is replaced.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
            }
            if request.preview.attachmentCount > 0 {
                Label("\(request.preview.attachmentCount) attachment\(request.preview.attachmentCount == 1 ? "" : "s")", systemImage: "paperclip")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.5)
            .foregroundStyle(Theme.textSecondary)
    }

    @ViewBuilder
    private func projectRow(_ project: TaskImportPreview.Project) -> some View {
        let choice = choices[project.id] ?? Choice(mode: .create, key: project.key)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(project.key)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                Text(project.name).font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("\(project.taskCount) task\(project.taskCount == 1 ? "" : "s")")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
            }
            if project.existsByID {
                Text("This project is already here.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                Picker("", selection: modeBinding(project)) {
                    Text("Merge: the newer version of each task wins").tag(Choice.Mode.merge)
                    Text("Import as a copy").tag(Choice.Mode.copy)
                    Text("Skip").tag(Choice.Mode.skip)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .font(.system(size: 12.5))
                if choice.mode == .copy { keyField(project) }
            } else if project.keyTaken {
                Text("Another project already uses the key \(project.key).")
                    .font(.system(size: 12))
                    .foregroundStyle(TaskColors.blockedText)
                Picker("", selection: modeBinding(project)) {
                    Text("Import with a new key").tag(Choice.Mode.create)
                    Text("Skip").tag(Choice.Mode.skip)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .font(.system(size: 12.5))
                if choice.mode == .create { keyField(project) }
            }
        }
        .padding(12)
    }

    private func keyField(_ project: TaskImportPreview.Project) -> some View {
        let key = choices[project.id]?.key ?? ""
        return HStack(spacing: 8) {
            Text("Key").font(.system(size: 12.5))
            TextField("KEY", text: Binding(
                get: { choices[project.id]?.key ?? "" },
                set: { choices[project.id]?.key = String($0.uppercased().prefix(6)) }
            ))
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12.5, design: .monospaced))
            .frame(width: 90)
            if !key.isEmpty && !TaskKey.isValidProjectKey(key) {
                Text("2–6 letters or digits, starting with a letter")
                    .font(.system(size: 11))
                    .foregroundStyle(TaskColors.blockedText)
            } else if !key.isEmpty {
                Text("→ \(key)-1, \(key)-2…")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private func modeBinding(_ project: TaskImportPreview.Project) -> Binding<Choice.Mode> {
        Binding(
            get: { choices[project.id]?.mode ?? .create },
            set: { choices[project.id, default: Choice(mode: .create, key: project.key)].mode = $0 }
        )
    }

    /// Merge what's here already; a free key where the file's is taken.
    private func prepareChoices() async {
        var prepared: [String: Choice] = [:]
        for project in request.preview.projects {
            if project.existsByID {
                prepared[project.id] = Choice(mode: .merge, key: await suggestedKey(project))
            } else if project.keyTaken {
                prepared[project.id] = Choice(mode: .create, key: await suggestedKey(project))
            } else {
                prepared[project.id] = Choice(mode: .create, key: project.key)
            }
        }
        choices = prepared
    }

    /// A free key like NEMS2: from the file's key, else from the name.
    private func suggestedKey(_ project: TaskImportPreview.Project) async -> String {
        let base = TaskKey.isValidProjectKey(project.key) ? project.key : project.name
        if case .key(let key)? = try? await model.call(.suggestKey(name: base)) { return key }
        return project.key
    }

    private var isValid: Bool {
        request.preview.projects.allSatisfy { project in
            guard let choice = choices[project.id] else { return true }
            switch choice.mode {
            case .skip, .merge: return true
            case .copy: return TaskKey.isValidProjectKey(choice.key)
            case .create: return !project.keyTaken || TaskKey.isValidProjectKey(choice.key)
            }
        }
    }

    // MARK: - Import

    private func runImport() {
        let wire: [TaskImportChoice] = request.preview.projects.compactMap { project in
            guard let choice = choices[project.id] else { return nil }
            switch choice.mode {
            case .merge: return TaskImportChoice(projectID: project.id, mode: .merge)
            case .copy: return TaskImportChoice(projectID: project.id, mode: .copy, key: choice.key)
            case .skip: return TaskImportChoice(projectID: project.id, mode: .skip)
            case .create: return TaskImportChoice(projectID: project.id, mode: .merge, key: project.keyTaken ? choice.key : nil)
            }
        }
        isImporting = true
        Task {
            let reply = await model.perform(.importFile(path: request.path, choices: wire))
            isImporting = false
            guard case .imported(let result)? = reply else { return }
            Analytics.track("tasks_imported")
            report = result
        }
    }

    private func reportView(_ report: TaskImportReport) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(summary(report)).font(.system(size: 13))
            ForEach(report.projects) { project in
                HStack(spacing: 8) {
                    ProjectBadge(project: project, size: 18)
                    Text(project.name).font(.system(size: 13, weight: .semibold))
                    Text(project.key).font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button("Open board") {
                        model.importPreview = nil
                        AppModel.shared.openTasksBoard(projectID: project.id)
                    }
                    .buttonStyle(TaskOutlineButtonStyle())
                }
            }
        }
    }

    private func summary(_ report: TaskImportReport) -> String {
        var parts = ["\(report.tasksCreated) new task\(report.tasksCreated == 1 ? "" : "s")"]
        if report.tasksUpdated > 0 { parts.append("\(report.tasksUpdated) updated") }
        if report.templates > 0 { parts.append("\(report.templates) template\(report.templates == 1 ? "" : "s")") }
        return parts.joined(separator: ", ") + "."
    }
}

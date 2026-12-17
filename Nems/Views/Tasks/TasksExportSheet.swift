import SwiftUI
import AppKit
import NemsProtocol

/// Export tasks (board 5): a format, what to export, and options, then where to save it.
struct TasksExportSheet: View {
    let request: TasksModel.ExportRequest

    private enum What: Hashable { case project, all, templates }

    @State private var format: TaskExportFormat = .archive
    @State private var what: What = .all
    @State private var includeClosed = true
    @State private var includeAttachments = true
    /// Total size of the attachments in scope, once counted.
    @State private var attachmentBytes: Int?
    @State private var isExporting = false
    @State private var model = TasksModel.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Export tasks")
                    .font(.system(size: 15, weight: .semibold))
                Text("From the board's ••• menu, or File › Export Tasks…")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
            }
            .padding(.bottom, 16)

            sectionTitle("Format")
            VStack(alignment: .leading, spacing: 10) {
                formatRow(.archive, "Nems archive (.zip)", "JSON with everything, a Markdown file per task, and attachments. Import it back without losing anything.")
                formatRow(.markdown, "Markdown folder", "One .md file per task with front matter. Good in a repo or Obsidian.")
                formatRow(.csv, "CSV", "One row per task for spreadsheets. No attachments.")
                formatRow(.json, "JSON", "A single file for scripts.")
            }
            .padding(.bottom, 16)

            sectionTitle("What")
            HStack(spacing: 8) {
                whatButton(.project, "This project")
                    .disabled(request.projectID == nil)
                whatButton(.all, "All projects")
                whatButton(.templates, "Templates")
            }
            .padding(.bottom, 14)

            Toggle(isOn: $includeClosed) {
                Text("Include done and canceled tasks").font(.system(size: 13))
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(what == .templates)
            .padding(.bottom, 8)
            Toggle(isOn: $includeAttachments) {
                HStack(spacing: 6) {
                    Text("Include attachments").font(.system(size: 13))
                    Text(attachmentLabel).font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(format == .csv || format == .json)
            .padding(.bottom, 14)

            Text(tree)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(Theme.textTertiary)
                .lineSpacing(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.border))

            Spacer(minLength: 18)

            HStack {
                if isExporting { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { model.exportRequest = nil }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(TaskOutlineButtonStyle())
                Button("Export…") { export() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(TaskOutlineButtonStyle(isProminent: true))
                    .disabled(isExporting || !formatAllowed(format))
            }
        }
        .padding(22)
        .frame(width: 460)
        .frame(minHeight: 600)
        .background(Theme.chromeBackground)
        .onAppear {
            what = request.projectID == nil ? .all : .project
        }
        .task(id: "\(what)\(includeClosed)") { await countAttachments() }
        .onChange(of: what) { _, new in
            if !formatAllowed(format) || new == .templates && (format == .markdown || format == .csv) { format = .archive }
        }
    }

    // MARK: - Pieces

    private func sectionTitle(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.5)
            .foregroundStyle(Theme.textSecondary)
            .padding(.bottom, 8)
    }

    private func formatRow(_ value: TaskExportFormat, _ title: String, _ detail: String) -> some View {
        let isOn = format == value
        let allowed = formatAllowed(value)
        return Button {
            format = value
        } label: {
            HStack(alignment: .top, spacing: 9) {
                ZStack {
                    Circle().strokeBorder(isOn ? Theme.textPrimary : Theme.textSecondary.opacity(0.6), lineWidth: isOn ? 4.5 : 1)
                }
                .frame(width: 15, height: 15)
                .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13, weight: isOn ? .semibold : .regular))
                    Text(detail).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!allowed)
        .opacity(allowed ? 1 : 0.45)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private func whatButton(_ value: What, _ title: String) -> some View {
        let isOn = what == value
        return Button {
            what = value
        } label: {
            Text(title)
                .font(.system(size: 12.5, weight: isOn ? .semibold : .regular))
                .foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, 11)
                .frame(height: 28)
                .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(isOn ? Theme.textPrimary : Theme.border, lineWidth: isOn ? 1.5 : 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    /// Templates export as an archive or JSON only.
    private func formatAllowed(_ value: TaskExportFormat) -> Bool {
        what != .templates || value == .archive || value == .json
    }

    // MARK: - Scope

    private var scope: TaskExportScope {
        switch what {
        case .project: request.projectID.map { .project($0) } ?? .allProjects
        case .all: .allProjects
        case .templates: .templates
        }
    }

    private var projectsInScope: [TaskProject] {
        switch what {
        case .project: model.project(request.projectID).map { [$0] } ?? []
        case .all: model.projects
        case .templates: []
        }
    }

    private var tasksInScope: [TaskSummary] {
        projectsInScope.flatMap { model.tasks(of: $0.id) }.filter { includeClosed || $0.status.isOpen }
    }

    private var attachmentLabel: String {
        if what == .templates {
            let count = model.templates.reduce(0) { $0 + $1.tasks.reduce(0) { $0 + $1.attachments.count } }
            let bytes = model.templates.reduce(0) { $0 + $1.tasks.reduce(0) { $0 + $1.attachments.reduce(0) { $0 + $1.size } } }
            return count == 0 ? "(none)" : "(\(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)))"
        }
        let count = tasksInScope.reduce(0) { $0 + $1.attachmentCount }
        if count == 0 { return "(none)" }
        guard let attachmentBytes else { return "(\(count) file\(count == 1 ? "" : "s"))" }
        return "(\(ByteCountFormatter.string(fromByteCount: Int64(attachmentBytes), countStyle: .file)))"
    }

    /// Adds up the attachments of the tasks in scope (only tasks that have some are read).
    private func countAttachments() async {
        attachmentBytes = nil
        guard what != .templates else { return }
        var total = 0
        var seen = Set<String>()
        for task in tasksInScope where task.attachmentCount > 0 {
            guard case .task(let detail?)? = try? await model.call(.getTask(task.id)) else { continue }
            // Stored once by content, written once.
            for attachment in detail.attachments where seen.insert(attachment.sha256).inserted {
                total += attachment.size
            }
        }
        attachmentBytes = total
    }

    // MARK: - Preview

    private static var day: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    private static func slug(_ title: String) -> String {
        var slug = ""
        for character in title.lowercased().folding(options: .diacriticInsensitive, locale: nil) {
            if character.isASCII && (character.isLetter || character.isNumber) {
                slug.append(character)
            } else if !slug.hasSuffix("-") {
                slug.append("-")
            }
        }
        return String(slug.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(50))
    }

    private var sampleTaskFile: String {
        guard let project = projectsInScope.first(where: { !model.tasks(of: $0.id).isEmpty }) ?? projectsInScope.first else {
            return "projects/nems/NEMS-1-first-task.md"
        }
        let task = model.tasks(of: project.id).first
        let slug = task.map { Self.slug($0.title) } ?? "first-task"
        return "projects/\(project.key.lowercased())/\(task?.key ?? "\(project.key)-1")\(slug.isEmpty ? "" : "-\(slug)").md"
    }

    private var hasAttachments: Bool {
        guard includeAttachments else { return false }
        if what == .templates { return model.templates.contains { $0.tasks.contains { !$0.attachments.isEmpty } } }
        return tasksInScope.contains { $0.attachmentCount > 0 }
    }

    private var multipleCSV: Bool { what != .project || request.projectID == nil }

    /// The files the export makes, as a small tree.
    private var tree: String {
        let attachments = "attachments/9f2c….png"
        switch format {
        case .archive:
            var lines = ["nems-\(Self.day).zip", "├─ nems.json"]
            if what != .templates { lines.append("├─ \(sampleTaskFile)") }
            if hasAttachments { lines.append("├─ \(attachments)") }
            lines[lines.count - 1] = lines[lines.count - 1].replacingOccurrences(of: "├─", with: "└─")
            return lines.joined(separator: "\n")
        case .markdown:
            var lines = ["nems-\(Self.day)/", "├─ \(sampleTaskFile)"]
            if hasAttachments { lines.append("├─ \(attachments)") }
            lines[lines.count - 1] = lines[lines.count - 1].replacingOccurrences(of: "├─", with: "└─")
            return lines.joined(separator: "\n")
        case .csv:
            if !multipleCSV, let project = projectsInScope.first { return "\(project.key.lowercased()).csv" }
            let keys = projectsInScope.prefix(3).map { "\($0.key.lowercased()).csv" }
            var lines = ["nems-\(Self.day)-csv/"] + keys.map { "├─ \($0)" }
            if projectsInScope.count > 3 { lines.append("├─ …") }
            if lines.count > 1 { lines[lines.count - 1] = lines[lines.count - 1].replacingOccurrences(of: "├─", with: "└─") }
            return lines.joined(separator: "\n")
        case .json:
            return "nems-\(Self.day).json"
        }
    }

    // MARK: - Exporting

    /// Asks where, then has the server write it, then shows it in Finder.
    private func export() {
        let destination: String
        let writesFolder = format == .markdown || (format == .csv && multipleCSV)
        if writesFolder {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Export Here"
            panel.message = "Choose a folder for the export"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            destination = url.path
        } else {
            let panel = NSSavePanel()
            panel.canCreateDirectories = true
            panel.nameFieldStringValue = defaultFileName
            guard panel.runModal() == .OK, let url = panel.url else { return }
            destination = url.path
        }
        let options = TaskExportOptions(
            format: format, scope: scope,
            includeClosed: includeClosed,
            includeAttachments: includeAttachments && format != .csv && format != .json,
            destination: destination
        )
        isExporting = true
        Task {
            let reply = await model.perform(.export(options))
            isExporting = false
            guard case .exported(let path)? = reply else { return }
            Analytics.track("tasks_exported", ["format": format.rawValue])
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            model.exportRequest = nil
        }
    }

    private var defaultFileName: String {
        switch format {
        case .archive: "nems-\(Self.day).zip"
        case .json: "nems-\(Self.day).json"
        case .csv: "\(projectsInScope.first?.key.lowercased() ?? "tasks").csv"
        case .markdown: "nems-\(Self.day)"
        }
    }
}

import SwiftUI

/// Notes of closed tabs: searchable, grouped by workspace and newest first. A note can be
/// reopened into a new tab, copied, or deleted.
struct NotesArchiveView: View {
    @Environment(AppModel.self) private var model
    @State private var store = NoteStore.shared
    @State private var search = ""
    @State private var selection: UUID?
    @State private var pendingDelete: NoteStore.ArchivedNote?

    private var filtered: [NoteStore.ArchivedNote] {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return store.archive }
        return store.archive.filter {
            $0.text.localizedCaseInsensitiveContains(query)
                || $0.tabTitle.localizedCaseInsensitiveContains(query)
                || $0.workspaceName.localizedCaseInsensitiveContains(query)
        }
    }

    /// Workspace sections, the one with the newest note first.
    private var sections: [(workspace: String, notes: [NoteStore.ArchivedNote])] {
        let grouped = Dictionary(grouping: filtered, by: \.workspaceName)
        return grouped
            .map { ($0.key, $0.value.sorted { $0.archivedAt > $1.archivedAt }) }
            .sorted { ($0.1.first?.archivedAt ?? .distantPast) > ($1.1.first?.archivedAt ?? .distantPast) }
    }

    private var selected: NoteStore.ArchivedNote? {
        store.archive.first { $0.id == selection }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(sections, id: \.workspace) { section in
                    Section(section.workspace) {
                        ForEach(section.notes) { note in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(note.tabTitle)
                                    .font(.system(size: 13, weight: .medium))
                                    .lineLimit(1)
                                Text(note.archivedAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                Text(Self.snippet(note.text))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            .padding(.vertical, 2)
                            .tag(note.id)
                            .contextMenu { actions(for: note) }
                        }
                    }
                }
            }
            .searchable(text: $search, placement: .sidebar, prompt: "Search notes")
            .overlay {
                if filtered.isEmpty {
                    ContentUnavailableView(
                        search.isEmpty ? "No archived notes" : "No matches",
                        systemImage: "note.text",
                        description: Text(search.isEmpty ? "When you close a tab, its note is kept here." : "Try other words.")
                    )
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260)
        } detail: {
            if let note = selected {
                VStack(spacing: 0) {
                    MarkdownNoteEditor(
                        tabID: note.id,
                        isEditable: false,
                        baseFolder: NoteStore.archivedFolder(note.id),
                        text: note.text
                    )
                    .id(note.id)
                }
                .navigationTitle(note.tabTitle)
                .navigationSubtitle("\(note.workspaceName) · \(note.archivedAt.formatted(date: .abbreviated, time: .shortened))")
                .toolbar {
                    ToolbarItemGroup {
                        Button("Reopen in New Tab", systemImage: "arrow.uturn.backward") {
                            model.reopenArchivedNote(note)
                            selection = nil
                        }
                        Button("Copy", systemImage: "doc.on.doc") { copy(note) }
                        Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = note }
                    }
                }
            } else {
                ContentUnavailableView("Select a note", systemImage: "note.text")
            }
        }
        .frame(minWidth: 720, minHeight: 440)
        .confirmationDialog(
            "Delete this note?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete
        ) { note in
            Button("Delete Note", role: .destructive) {
                store.deleteArchived(note.id)
                if selection == note.id { selection = nil }
            }
        } message: { note in
            Text("“\(note.tabTitle)” and its images are removed for good.")
        }
    }

    @ViewBuilder private func actions(for note: NoteStore.ArchivedNote) -> some View {
        Button("Reopen in New Tab") { model.reopenArchivedNote(note) }
        Button("Copy") { copy(note) }
        Divider()
        Button("Delete…", role: .destructive) { pendingDelete = note }
    }

    private func copy(_ note: NoteStore.ArchivedNote) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(note.text, forType: .string)
    }

    /// First lines of the note, without Markdown marks.
    static func snippet(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "#>-*[] x\t")) }
            .filter { !$0.isEmpty && !$0.hasPrefix("![") }
            .prefix(2)
            .joined(separator: " ")
    }
}

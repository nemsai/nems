import SwiftUI

extension Notification.Name {
    /// Asks the note editor of a tab (`object`: the tab id) to insert a checkbox.
    static let nemsInsertCheckbox = Notification.Name("nems.note.insertCheckbox")
}

/// The tab's notes, beside the terminal (⌘⇧N).
struct NotePanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var store = NoteStore.shared
    let tab: TerminalTab

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Notes")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text(model.title(for: tab))
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(store.unsaved.contains(tab.id) ? "Editing…" : "Saved")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                Button {
                    NotificationCenter.default.post(name: .nemsInsertCheckbox, object: tab.id)
                } label: {
                    Image(systemName: "checklist")
                }
                .help("Add a checkbox")
                Menu {
                    Button("Copy Notes") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(store.text(for: tab.id), forType: .string)
                    }
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([NoteStore.folder(for: tab.id)])
                    }
                    let versions = store.versions(for: tab.id)
                    Menu("Earlier Versions") {
                        ForEach(versions) { version in
                            Button("\(version.savedAt.formatted(date: .abbreviated, time: .shortened)) — \(version.preview)") {
                                store.restore(version, of: tab.id)
                            }
                        }
                    }
                    .disabled(versions.isEmpty)
                    Divider()
                    Button("Notes Archive…") { openWindow(id: "notes-archive") }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More")
                Button {
                    model.toggleNotePanel()
                } label: {
                    Image(systemName: "xmark")
                }
                .help("Hide notes (⌘⇧N)")
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .overlay(alignment: .bottom) { Theme.hairline.frame(height: 1) }

            MarkdownNoteEditor(
                tabID: tab.id,
                baseFolder: NoteStore.folder(for: tab.id),
                text: store.text(for: tab.id),
                onChange: { store.update(tab.id, text: $0) }
            )
            .id(tab.id)
            .overlay(alignment: .topLeading) {
                if !store.hasNote(tab.id) {
                    Text("Notes for this task: goals, findings, a checklist. Type [ ] for a to-do (⌘↩ checks it), paste or drop images.")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textSecondary.opacity(0.7))
                        .padding(.horizontal, 19)
                        .padding(.vertical, 12)
                        .allowsHitTesting(false)
                }
            }

            Text("Markdown · ⌘↩ checks a to-do · archived when the tab closes")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .overlay(alignment: .top) { Theme.hairline.frame(height: 1) }
        }
        .background(Theme.paneBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.border).allowsHitTesting(false))
    }
}

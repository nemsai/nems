import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// The note editor: a native text view that renders Markdown as you type. Headings,
/// emphasis, code, lists, quotes and links are styled in place; `- [ ]` items become
/// checkboxes you can click; pasted or dropped images show inline and are saved next to
/// the note. The Markdown text stays the source of truth.
struct MarkdownNoteEditor: NSViewRepresentable {
    let tabID: UUID
    var isEditable = true
    /// Folder that relative image paths (`assets/…`) resolve against.
    var baseFolder: URL
    var text: String
    var onChange: ((String) -> Void)?
    /// Saves a pasted or dropped image somewhere else than the note's `assets/` folder
    /// (a task's attachments): given the bytes and a name, answers the path to insert.
    var imageSaver: ((Data, String) -> String?)?

    func makeCoordinator() -> Coordinator {
        Coordinator(onChange: onChange)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        // Opaque, in the panel's color: a transparent text view can leave stale glyphs
        // from earlier layout passes on screen.
        scrollView.drawsBackground = true
        scrollView.backgroundColor = NSColor(Theme.paneBackground)
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true

        let textView = NoteTextView(frame: .zero)
        textView.tabID = tabID
        textView.baseFolder = baseFolder
        textView.imageSaver = imageSaver
        textView.isEditable = isEditable
        textView.isRichText = true
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = true
        textView.backgroundColor = NSColor(Theme.paneBackground)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.textContainerInset = NSSize(width: 14, height: 12)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.typingAttributes = NoteMarkup.baseAttributes
        textView.linkTextAttributes = [.foregroundColor: NSColor(Theme.accent), .cursor: NSCursor.pointingHand]
        textView.delegate = context.coordinator

        scrollView.documentView = textView
        context.coordinator.load(text, into: textView)
        context.coordinator.listenForCheckboxRequests(textView)
        context.coordinator.listenForFontSizeChanges(textView)
        context.coordinator.listenForUndo(textView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.onChange = onChange
        guard let textView = scrollView.documentView as? NoteTextView else { return }
        // Only replace the content when it changed elsewhere (not from typing here), and
        // as an edit ⌘Z can take back: text replaced from outside is never lost for good.
        if text != context.coordinator.lastMarkdown {
            context.coordinator.load(text, into: textView, undoable: true)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onChange: ((String) -> Void)?
        var lastMarkdown = ""
        private weak var textView: NoteTextView?
        private var observer: NSObjectProtocol?
        private var fontObserver: NSObjectProtocol?
        private var undoObservers: [NSObjectProtocol] = []

        init(onChange: ((String) -> Void)?) {
            self.onChange = onChange
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            if let fontObserver { NotificationCenter.default.removeObserver(fontObserver) }
            undoObservers.forEach(NotificationCenter.default.removeObserver)
        }

        /// Undo and redo change the text without telling the delegate, which left the saved
        /// note behind what's on screen (and a later reload duplicated text). Pick it up here.
        func listenForUndo(_ textView: NoteTextView) {
            for name in [NSNotification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                undoObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self, weak textView] notification in
                    MainActor.assumeIsolated {
                        guard let self, let textView, notification.object as AnyObject? === textView.undoManager else { return }
                        self.edited(textView, convertTyped: false)
                    }
                })
            }
        }

        /// The panel's "add checkbox" button targets this tab's editor.
        func listenForCheckboxRequests(_ textView: NoteTextView) {
            self.textView = textView
            observer = NotificationCenter.default.addObserver(forName: .nemsInsertCheckbox, object: nil, queue: .main) { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let textView = self?.textView, notification.object as? UUID == textView.tabID else { return }
                    textView.window?.makeFirstResponder(textView)
                    textView.insertCheckbox()
                }
            }
        }

        /// Every open note follows the note text size (⌘+ / ⌘- / ⌘0).
        func listenForFontSizeChanges(_ textView: NoteTextView) {
            fontObserver = NotificationCenter.default.addObserver(forName: .nemsNoteFontSizeChanged, object: nil, queue: .main) { [weak self, weak textView] _ in
                MainActor.assumeIsolated {
                    guard let self, let textView else { return }
                    // Rebuild from the Markdown so checkboxes and bullets are redrawn at the new size.
                    let selection = textView.selectedRanges
                    self.load(NoteMarkup.markdown(from: textView.attributedString()), into: textView)
                    textView.selectedRanges = selection.map { value in
                        let range = value.rangeValue
                        let location = min(range.location, textView.string.utf16.count)
                        return NSValue(range: NSRange(location: location, length: min(range.length, textView.string.utf16.count - location)))
                    }
                }
            }
        }

        func load(_ markdown: String, into textView: NoteTextView, undoable: Bool = false) {
            lastMarkdown = markdown
            let attributed = NoteMarkup.attributedString(from: markdown, baseFolder: textView.baseFolder)
            guard let storage = textView.textStorage else { return }
            let whole = NSRange(location: 0, length: storage.length)
            if undoable, storage.length > 0, textView.isEditable,
               textView.shouldChangeText(in: whole, replacementString: attributed.string) {
                textView.breakUndoCoalescing()
                storage.replaceCharacters(in: whole, with: attributed)
                textView.didChangeText()
                textView.breakUndoCoalescing()
            } else {
                storage.setAttributedString(attributed)
            }
            NoteMarkup.applyStyles(to: textView)
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NoteTextView else { return }
            edited(textView)
        }

        /// After each edit: turn typed `[ ]` into checkboxes, restyle, and save. Not while
        /// undoing or redoing: that would redo the conversion the undo just took back.
        func edited(_ textView: NoteTextView, convertTyped: Bool = true) {
            guard !textView.hasMarkedText() else { return }
            let undoManager = textView.undoManager
            if convertTyped, undoManager?.isUndoing != true, undoManager?.isRedoing != true {
                NoteMarkup.convertTypedCheckboxes(in: textView)
            }
            NoteMarkup.applyStyles(to: textView)
            let markdown = NoteMarkup.markdown(from: textView.attributedString())
            guard markdown != lastMarkdown else { return }
            lastMarkdown = markdown
            onChange?(markdown)
        }
    }
}

extension Notification.Name {
    /// The note text size changed; open editors restyle.
    static let nemsNoteFontSizeChanged = Notification.Name("nems.note.fontSizeChanged")
}

// MARK: - Text view

final class NoteTextView: NSTextView {
    var tabID = UUID()
    var baseFolder = URL(fileURLWithPath: NSTemporaryDirectory())
    var imageSaver: ((Data, String) -> String?)?

    /// ⌘↩ checks or unchecks the to-do on each selected line; a line without one gets one.
    /// ⌘+ and ⌘- change the note text size, ⌘0 resets it.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.keyCode == 36 || event.keyCode == 76 {
            toggleTodosInSelection()
            return true
        }
        if flags.subtracting(.shift) == .command {
            switch event.charactersIgnoringModifiers {
            case "=", "+":
                NoteMarkup.adjustFontSize(by: 1)
                return true
            case "-", "_":
                NoteMarkup.adjustFontSize(by: -1)
                return true
            case "0" where flags == .command:
                NoteMarkup.adjustFontSize(by: nil)
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    private func toggleTodosInSelection() {
        guard let storage = textStorage else { return }
        let text = string as NSString
        let selection = selectedRange()
        // Each line the selection touches, last first so earlier ranges stay valid.
        var lines: [NSRange] = []
        text.enumerateSubstrings(in: text.lineRange(for: selection), options: [.byLines, .substringNotRequired]) { _, range, _, _ in
            lines.append(range)
        }
        if lines.isEmpty { lines = [text.lineRange(for: selection)] }
        var shift = 0
        for line in lines.reversed() {
            if let index = checkboxIndex(inLine: line), let checked = storage.attribute(NoteMarkup.checkboxKey, at: index, effectiveRange: nil) as? Bool {
                let range = NSRange(location: index, length: 1)
                let replacement = NoteMarkup.checkbox(checked: !checked)
                guard shouldChangeText(in: range, replacementString: replacement.string) else { continue }
                storage.replaceCharacters(in: range, with: replacement)
            } else if let index = bulletIndex(inLine: line) {
                // A bullet becomes a to-do.
                let range = NSRange(location: index, length: 1)
                let replacement = NoteMarkup.checkbox(checked: false)
                guard shouldChangeText(in: range, replacementString: replacement.string) else { continue }
                storage.replaceCharacters(in: range, with: replacement)
            } else {
                // Not a to-do yet: make it one, after any indentation.
                let indent = text.substring(with: line).prefix { $0 == " " || $0 == "\t" }.utf16.count
                let insertion = NSMutableAttributedString(attributedString: NoteMarkup.checkbox(checked: false))
                insertion.append(NSAttributedString(string: " ", attributes: NoteMarkup.baseAttributes))
                let range = NSRange(location: line.location + indent, length: 0)
                guard shouldChangeText(in: range, replacementString: insertion.string) else { continue }
                storage.replaceCharacters(in: range, with: insertion)
                if line.location + indent <= selection.location { shift += insertion.length }
            }
        }
        didChangeText()
        setSelectedRange(NSRange(location: min(selection.location + shift, storage.length), length: selection.length))
    }

    /// Position of the checkbox at the start of a line (after indentation), if there is one.
    private func checkboxIndex(inLine line: NSRange) -> Int? {
        markerIndex(inLine: line, key: NoteMarkup.checkboxKey)
    }

    /// Position of the bullet at the start of a line (after indentation), if there is one.
    private func bulletIndex(inLine line: NSRange) -> Int? {
        markerIndex(inLine: line, key: NoteMarkup.bulletKey)
    }

    private func markerIndex(inLine line: NSRange, key: NSAttributedString.Key) -> Int? {
        guard let storage = textStorage else { return nil }
        var index = line.location
        let text = string as NSString
        while index < line.upperBound, [" ", "\t"].contains(text.substring(with: NSRange(location: index, length: 1))) { index += 1 }
        guard index < storage.length, index < line.upperBound, storage.attribute(key, at: index, effectiveRange: nil) != nil else { return nil }
        return index
    }

    /// Return continues a list: a to-do starts a new to-do, a bullet a new bullet, and a
    /// numbered item the next number. Return on an empty item ends the list instead.
    override func insertNewline(_ sender: Any?) {
        guard let storage = textStorage, !hasMarkedText() else { return super.insertNewline(sender) }
        let selection = selectedRange()
        let text = string as NSString
        var line = text.lineRange(for: NSRange(location: selection.location, length: 0))
        if line.length > 0, text.character(at: line.upperBound - 1) == 0x0A { line.length -= 1 }
        let lineText = text.substring(with: line)
        let indent = String(lineText.prefix { $0 == " " || $0 == "\t" })
        let indentLength = indent.utf16.count

        // The item's marker: a checkbox, "- " / "* " / "+ ", or "1. ".
        var markerLength = 0
        var continuation: NSAttributedString?
        if let box = checkboxIndex(inLine: line) {
            markerLength = box - line.location - indentLength + 1
            if box + 1 < line.upperBound, text.character(at: box + 1) == 0x20 { markerLength += 1 }
            let next = NSMutableAttributedString(attributedString: NoteMarkup.checkbox(checked: false))
            next.append(NSAttributedString(string: " ", attributes: NoteMarkup.baseAttributes))
            continuation = next
        } else if let dot = bulletIndex(inLine: line),
                  let marker = storage.attribute(NoteMarkup.bulletKey, at: dot, effectiveRange: nil) as? String {
            markerLength = dot - line.location - indentLength + 1
            if dot + 1 < line.upperBound, text.character(at: dot + 1) == 0x20 { markerLength += 1 }
            let next = NSMutableAttributedString(attributedString: NoteMarkup.bullet(marker: marker))
            next.append(NSAttributedString(string: " ", attributes: NoteMarkup.baseAttributes))
            continuation = next
        } else if let match = Self.listMarker.firstMatch(in: lineText, range: NSRange(location: 0, length: (lineText as NSString).length)) {
            let marker = (lineText as NSString).substring(with: match.range(at: 1))
            markerLength = match.range.length - indentLength
            let nextMarker = Int(marker.dropLast()).map { "\($0 + 1)\(marker.last!)" } ?? marker
            continuation = NSAttributedString(string: nextMarker + " ", attributes: NoteMarkup.baseAttributes)
        }
        guard let continuation, selection.length == 0, selection.location >= line.location + indentLength + markerLength else {
            return super.insertNewline(sender)
        }

        let content = text.substring(with: NSRange(location: line.location + indentLength + markerLength, length: line.length - indentLength - markerLength))
        if content.trimmingCharacters(in: .whitespaces).isEmpty {
            // Empty item: end the list by removing its marker.
            let markerRange = NSRange(location: line.location, length: line.length)
            breakUndoCoalescing()
            guard shouldChangeText(in: markerRange, replacementString: "") else { return }
            storage.replaceCharacters(in: markerRange, with: "")
            didChangeText()
            setSelectedRange(NSRange(location: line.location, length: 0))
            return
        }
        let insertion = NSMutableAttributedString(string: "\n" + indent, attributes: NoteMarkup.baseAttributes)
        insertion.append(continuation)
        // Its own undo step, separate from the typing around it.
        breakUndoCoalescing()
        guard shouldChangeText(in: selection, replacementString: insertion.string) else { return }
        storage.replaceCharacters(in: selection, with: insertion)
        didChangeText()
        setSelectedRange(NSRange(location: selection.location + insertion.length, length: 0))
    }

    private static let listMarker = try! NSRegularExpression(pattern: #"^[ \t]*([-*+]|\d{1,4}[.)]) "#)

    /// Clicking a checkbox toggles it.
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let index = checkboxIndex(at: point) {
            toggleCheckbox(at: index)
            return
        }
        super.mouseDown(with: event)
    }

    private func checkboxIndex(at point: NSPoint) -> Int? {
        guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else { return nil }
        let containerPoint = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let glyph = layoutManager.glyphIndex(for: containerPoint, in: textContainer)
        let rect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
        guard rect.insetBy(dx: -3, dy: -3).contains(containerPoint) else { return nil }
        let index = layoutManager.characterIndexForGlyph(at: glyph)
        guard index < storage.length, storage.attribute(NoteMarkup.checkboxKey, at: index, effectiveRange: nil) != nil else { return nil }
        return index
    }

    private func toggleCheckbox(at index: Int) {
        guard let storage = textStorage,
              let checked = storage.attribute(NoteMarkup.checkboxKey, at: index, effectiveRange: nil) as? Bool else { return }
        let range = NSRange(location: index, length: 1)
        let replacement = NoteMarkup.checkbox(checked: !checked)
        guard shouldChangeText(in: range, replacementString: replacement.string) else { return }
        storage.replaceCharacters(in: range, with: replacement)
        didChangeText()
    }

    /// Inserts a checkbox at the start of the current line (toolbar / shortcut).
    /// The panel's "add checkbox" button: makes the caret's line a to-do. A bullet turns
    /// into the checkbox, indentation stays in front of it, and a line that already is a
    /// to-do is left alone (the caret moves past its box).
    func insertCheckbox() {
        guard let storage = textStorage else { return }
        let text = string as NSString
        var line = text.lineRange(for: NSRange(location: selectedRange().location, length: 0))
        if line.length > 0, text.character(at: line.upperBound - 1) == 0x0A { line.length -= 1 }
        if let box = checkboxIndex(inLine: line) {
            let after = box + 1 < line.upperBound && text.character(at: box + 1) == 0x20 ? box + 2 : box + 1
            if selectedRange().location < after { setSelectedRange(NSRange(location: after, length: 0)) }
            return
        }
        let selection = selectedRange()
        let range: NSRange
        let replacement: NSAttributedString
        if let dot = bulletIndex(inLine: line) {
            range = NSRange(location: dot, length: 1)
            replacement = NoteMarkup.checkbox(checked: false)
        } else {
            let indent = text.substring(with: line).prefix { $0 == " " || $0 == "\t" }.utf16.count
            let insertion = NSMutableAttributedString(attributedString: NoteMarkup.checkbox(checked: false))
            insertion.append(NSAttributedString(string: " ", attributes: NoteMarkup.baseAttributes))
            range = NSRange(location: line.location + indent, length: 0)
            replacement = insertion
        }
        guard shouldChangeText(in: range, replacementString: replacement.string) else { return }
        storage.replaceCharacters(in: range, with: replacement)
        didChangeText()
        let shift = replacement.length - range.length
        let location = selection.location >= range.location ? selection.location + shift : selection.location
        setSelectedRange(NSRange(location: min(max(location, range.location + replacement.length), storage.length), length: 0))
    }

    // MARK: Images

    /// Images count as pasteable, so ⌘V and Edit › Paste are enabled for a copied image
    /// (a screenshot): with `importsGraphics` off, the text view only accepts text.
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        super.readablePasteboardTypes + [.fileURL] + NSImage.imageTypes.map { NSPasteboard.PasteboardType($0) }
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), isEditable, Self.holdsImage(NSPasteboard.general) { return true }
        return super.validateUserInterfaceItem(item)
    }

    override func paste(_ sender: Any?) {
        let pasteboard = NSPasteboard.general
        if Self.holdsImage(pasteboard), insertImages(from: pasteboard) { return }
        // Plain text only; styling comes from the Markdown itself.
        pasteAsPlainText(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let point = convert(sender.draggingLocation, from: nil)
        let index = characterIndexForInsertion(at: point)
        setSelectedRange(NSRange(location: index, length: 0))
        let pasteboard = sender.draggingPasteboard
        if Self.holdsImage(pasteboard) { return insertImages(from: pasteboard) }
        return super.performDragOperation(sender)
    }

    /// Image files (copied in Finder, dragged in).
    private static func imageFiles(on pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { url in
            (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)?.conforms(to: .image) == true
        }
    }

    /// The pasteboard holds an image to paste rather than text. A copied image often comes
    /// with text too: a browser's "Copy Image" adds its address, Finder the file name.
    /// Office apps put a picture of copied text beside the text, and that is text.
    static func holdsImage(_ pasteboard: NSPasteboard) -> Bool {
        if !imageFiles(on: pasteboard).isEmpty { return true }
        guard pasteboard.canReadItem(withDataConformingToTypes: NSImage.imageTypes) else { return false }
        // Finder copying a file that isn't an image puts its icon here: that's not one.
        if pasteboard.types?.contains(.fileURL) == true { return false }
        guard let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return true
        }
        let lower = text.lowercased()
        return !text.contains(where: \.isWhitespace) && ["http://", "https://", "file:", "data:image"].contains { lower.hasPrefix($0) }
    }

    /// Saves pasted or dropped images into the note's `assets/` folder and inserts them.
    private func insertImages(from pasteboard: NSPasteboard) -> Bool {
        let files = Self.imageFiles(on: pasteboard)
        var saved: [String] = []
        if let imageSaver {
            for file in files {
                if let data = try? Data(contentsOf: file), let path = imageSaver(data, file.lastPathComponent) { saved.append(path) }
            }
            if files.isEmpty, let png = Self.pngData(from: pasteboard), let path = imageSaver(png, "image-\(UUID().uuidString.prefix(8)).png") {
                saved.append(path)
            }
            return insertSaved(saved)
        }
        let assets = NoteStore.assetsFolder(for: tabID)
        for file in files {
            let name = "\(UUID().uuidString.prefix(8))-\(file.lastPathComponent)"
            if (try? FileManager.default.copyItem(at: file, to: assets.appending(path: name))) != nil {
                saved.append("assets/\(name)")
            }
        }
        if files.isEmpty, let png = Self.pngData(from: pasteboard) {
            let name = "image-\(UUID().uuidString.prefix(8)).png"
            if (try? png.write(to: assets.appending(path: name))) != nil {
                saved.append("assets/\(name)")
            }
        }
        return insertSaved(saved)
    }

    private func insertSaved(_ saved: [String]) -> Bool {
        guard !saved.isEmpty else { return false }
        let insertion = NSMutableAttributedString()
        for path in saved {
            insertion.append(NSAttributedString(string: "\n", attributes: NoteMarkup.baseAttributes))
            insertion.append(NoteMarkup.image(path: path, alt: "", baseFolder: baseFolder))
            insertion.append(NSAttributedString(string: "\n", attributes: NoteMarkup.baseAttributes))
        }
        let range = selectedRange()
        guard shouldChangeText(in: range, replacementString: insertion.string) else { return true }
        textStorage?.replaceCharacters(in: range, with: insertion)
        didChangeText()
        // The cursor goes after the image, ready to keep typing.
        setSelectedRange(NSRange(location: range.location + insertion.length, length: 0))
        scrollRangeToVisible(selectedRange())
        return true
    }

    /// The image on the pasteboard as PNG: as it is when it's PNG already, else converted
    /// (TIFF from screenshots and most apps, JPEG, HEIC…).
    private static func pngData(from pasteboard: NSPasteboard) -> Data? {
        if let png = pasteboard.data(forType: .png) { return png }
        guard let image = NSImage(pasteboard: pasteboard),
              let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        // Keep the image's size in points (a Retina screenshot stays its on-screen size).
        bitmap.size = image.size
        return bitmap.representation(using: .png, properties: [:])
    }
}

// MARK: - Markdown ⇄ attributed text

enum NoteMarkup {
    /// The file of a task attachment (`nems-attachment://<id>` images), set by the task view.
    nonisolated(unsafe) static var attachmentResolver: ((String) -> URL?)?
    /// Marks a checkbox attachment; the value is whether it is checked.
    static let checkboxKey = NSAttributedString.Key("nems.note.checkbox")
    /// Marks a bullet attachment; the value is the Markdown marker it stands for ("-", "*", "+").
    static let bulletKey = NSAttributedString.Key("nems.note.bullet")
    /// Marks an image attachment; the value is its relative path.
    static let imageKey = NSAttributedString.Key("nems.note.image")
    static let imageAltKey = NSAttributedString.Key("nems.note.imageAlt")

    // MARK: Text size

    static let defaultFontSize: CGFloat = 13
    static let fontSizeRange: ClosedRange<CGFloat> = 10...28
    private static let fontSizeKey = "noteFontSize"

    /// Body text size of every note, kept across launches.
    static var fontSize: CGFloat {
        let stored = UserDefaults.standard.double(forKey: fontSizeKey)
        return stored > 0 ? min(max(stored, fontSizeRange.lowerBound), fontSizeRange.upperBound) : defaultFontSize
    }

    /// Steps the note text size; `nil` resets it to the default.
    static func adjustFontSize(by step: CGFloat?) {
        let size = step.map { min(max(fontSize + $0, fontSizeRange.lowerBound), fontSizeRange.upperBound) } ?? defaultFontSize
        guard size != fontSize || step == nil else { return }
        UserDefaults.standard.set(Double(size), forKey: fontSizeKey)
        NotificationCenter.default.post(name: .nemsNoteFontSizeChanged, object: nil)
    }

    /// Everything else in a note scales with the body size.
    private static var scale: CGFloat { fontSize / defaultFontSize }
    static func scaled(_ value: CGFloat) -> CGFloat { (value * scale).rounded(.toNearestOrEven) }

    static var bodyFont: NSFont { NSFont.systemFont(ofSize: fontSize) }
    static var monoFont: NSFont { NSFont.monospacedSystemFont(ofSize: fontSize - 1, weight: .regular) }
    /// Faded link targets after a link's text.
    static var linkTailFont: NSFont { NSFont.systemFont(ofSize: scaled(10)) }

    static var baseAttributes: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2
        paragraph.paragraphSpacing = 4
        return [.font: bodyFont, .foregroundColor: NSColor(Theme.textPrimary), .paragraphStyle: paragraph]
    }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern)
    }

    private static let checkboxPattern = regex(#"(?m)^([ \t]*)[-*+] \[([ xX])\] "#)
    private static let typedCheckboxPattern = regex(#"(?m)^([ \t]*)(?:[-*+] |\x{FFFC} )?\[([ xX]?)\] "#)
    /// "- ", "* " or "+ " at the start of a line, unless a to-do follows.
    private static let bulletPattern = regex(#"(?m)^([ \t]*)([-*+]) (?!\[[ xX]?\] )"#)
    /// `![alt](path)`, `![alt](<path with spaces>)`, or a bare path with spaces (older notes).
    private static let imagePattern = regex(#"!\[([^\]\n]*)\]\((<[^>\n]+>|[^)\n]+)\)"#)

    // MARK: Loading

    static func attributedString(from markdown: String, baseFolder: URL) -> NSAttributedString {
        let result = NSMutableAttributedString(string: markdown, attributes: baseAttributes)
        // Replace from the end so earlier ranges stay valid.
        var replacements: [(NSRange, NSAttributedString)] = []
        let whole = NSRange(location: 0, length: (markdown as NSString).length)
        for match in checkboxPattern.matches(in: markdown, range: whole) {
            let indent = (markdown as NSString).substring(with: match.range(at: 1))
            let checked = (markdown as NSString).substring(with: match.range(at: 2)).lowercased() == "x"
            let replacement = NSMutableAttributedString(string: indent, attributes: baseAttributes)
            replacement.append(checkbox(checked: checked))
            replacement.append(NSAttributedString(string: " ", attributes: baseAttributes))
            replacements.append((match.range, replacement))
        }
        for match in bulletPattern.matches(in: markdown, range: whole) {
            let marker = (markdown as NSString).substring(with: match.range(at: 2))
            // Only the marker character becomes a bullet; indentation and the space stay text.
            replacements.append((match.range(at: 2), bullet(marker: marker)))
        }
        for match in imagePattern.matches(in: markdown, range: whole) {
            let alt = (markdown as NSString).substring(with: match.range(at: 1))
            var path = (markdown as NSString).substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
            if path.hasPrefix("<"), path.hasSuffix(">") { path = String(path.dropFirst().dropLast()) }
            replacements.append((match.range, image(path: path, alt: alt, baseFolder: baseFolder)))
        }
        for (range, replacement) in replacements.sorted(by: { $0.0.location > $1.0.location }) {
            result.replaceCharacters(in: range, with: replacement)
        }
        return result
    }

    static func checkbox(checked: Bool) -> NSAttributedString {
        let attachment = NSTextAttachment()
        let symbol = checked ? "checkmark.square.fill" : "square"
        let color = checked ? NSColor(Theme.accent) : NSColor(Theme.textSecondary)
        let configuration = NSImage.SymbolConfiguration(pointSize: fontSize, weight: .regular)
            .applying(.init(paletteColors: [checked ? .white : color, color]))
        attachment.image = NSImage(systemSymbolName: symbol, accessibilityDescription: checked ? "Done" : "To do")?
            .withSymbolConfiguration(configuration)
        let side = scaled(15)
        attachment.bounds = NSRect(x: 0, y: -2.5 * scale, width: side, height: side)
        let string = NSMutableAttributedString(attachment: attachment)
        string.addAttributes(baseAttributes, range: NSRange(location: 0, length: string.length))
        string.addAttribute(checkboxKey, value: checked, range: NSRange(location: 0, length: string.length))
        return string
    }

    /// A round bullet that stands for a "-", "*" or "+" list marker.
    static func bullet(marker: String) -> NSAttributedString {
        let attachment = NSTextAttachment()
        let size = NSSize(width: scaled(12), height: scaled(14))
        let dot = 5 * scale
        attachment.image = NSImage(size: size, flipped: false) { _ in
            NSColor(Theme.textSecondary).setFill()
            NSBezierPath(ovalIn: NSRect(x: (size.width - dot) / 2, y: (size.height - dot) / 2, width: dot, height: dot)).fill()
            return true
        }
        attachment.image?.accessibilityDescription = "Bullet"
        attachment.bounds = NSRect(x: 0, y: -3 * scale, width: size.width, height: size.height)
        let string = NSMutableAttributedString(attachment: attachment)
        let range = NSRange(location: 0, length: string.length)
        string.addAttributes(baseAttributes, range: range)
        string.addAttribute(bulletKey, value: marker, range: range)
        return string
    }

    static func image(path: String, alt: String, baseFolder: URL) -> NSAttributedString {
        let attachment = NSTextAttachment()
        let url = path.hasPrefix("nems-attachment://")
            ? attachmentResolver?(String(path.dropFirst("nems-attachment://".count))) ?? baseFolder.appending(path: "missing")
            : path.hasPrefix("/") ? URL(fileURLWithPath: path) : baseFolder.appending(path: path)
        // Task images are usually preloaded off the main thread (TaskImages); notes' are small.
        if let image = TaskImages.image(url) {
            attachment.image = image
            let maxWidth: CGFloat = 280
            let scale = min(1, maxWidth / max(image.size.width, 1))
            attachment.bounds = NSRect(x: 0, y: 0, width: image.size.width * scale, height: image.size.height * scale)
        } else {
            attachment.image = NSImage(systemSymbolName: "photo", accessibilityDescription: alt.isEmpty ? "Missing image" : alt)
        }
        let string = NSMutableAttributedString(attachment: attachment)
        let range = NSRange(location: 0, length: string.length)
        string.addAttributes(baseAttributes, range: range)
        string.addAttribute(imageKey, value: path, range: range)
        string.addAttribute(imageAltKey, value: alt, range: range)
        return string
    }

    // MARK: Saving

    static func markdown(from attributed: NSAttributedString) -> String {
        var result = ""
        let string = attributed.string as NSString
        attributed.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attributed.length)) { value, range, _ in
            guard value != nil else {
                result += string.substring(with: range)
                return
            }
            for offset in 0..<range.length {
                let index = range.location + offset
                if let checked = attributed.attribute(checkboxKey, at: index, effectiveRange: nil) as? Bool {
                    result += checked ? "- [x]" : "- [ ]"
                } else if let marker = attributed.attribute(bulletKey, at: index, effectiveRange: nil) as? String {
                    result += marker
                } else if let path = attributed.attribute(imageKey, at: index, effectiveRange: nil) as? String {
                    let alt = attributed.attribute(imageAltKey, at: index, effectiveRange: nil) as? String ?? ""
                    // A path with spaces goes in <…>, so Markdown readers still see an image.
                    result += path.contains(" ") ? "![\(alt)](<\(path)>)" : "![\(alt)](\(path))"
                }
            }
        }
        return result
    }

    /// Turns `[ ]`, `- [ ]` or "• [ ]" typed at the start of a line into a checkbox, and
    /// `- `, `* ` or `+ ` into a bullet.
    static func convertTypedCheckboxes(in textView: NSTextView) {
        guard let storage = textView.textStorage else { return }
        var selection = textView.selectedRange()
        func replace(_ range: NSRange, with replacement: NSAttributedString) {
            // Recorded for undo, so later undos still line up with the text.
            guard textView.shouldChangeText(in: range, replacementString: replacement.string) else { return }
            storage.replaceCharacters(in: range, with: replacement)
            if selection.location >= range.upperBound {
                selection.location -= range.length - replacement.length
            } else if selection.location > range.location {
                selection.location = range.location + replacement.length
            }
        }
        storage.beginEditing()
        var text = storage.string
        for match in typedCheckboxPattern.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).reversed() {
            // A "\u{FFFC} " prefix only counts when that character is a bullet.
            let prefixStart = match.range(at: 1).upperBound
            if prefixStart < storage.length, (text as NSString).character(at: prefixStart) == 0xFFFC,
               storage.attribute(bulletKey, at: prefixStart, effectiveRange: nil) == nil { continue }
            let indent = (text as NSString).substring(with: match.range(at: 1))
            let checked = (text as NSString).substring(with: match.range(at: 2)).lowercased() == "x"
            let replacement = NSMutableAttributedString(string: indent, attributes: baseAttributes)
            replacement.append(checkbox(checked: checked))
            replacement.append(NSAttributedString(string: " ", attributes: baseAttributes))
            replace(match.range, with: replacement)
        }
        text = storage.string
        for match in bulletPattern.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).reversed() {
            let marker = (text as NSString).substring(with: match.range(at: 2))
            replace(match.range(at: 2), with: bullet(marker: marker))
        }
        storage.endEditing()
        textView.setSelectedRange(NSRange(location: min(selection.location, storage.length), length: 0))
    }

    // MARK: Styling

    private static let heading = regex(#"(?m)^(#{1,6})[ \t]+.*$"#)
    private static let fence = regex(#"(?ms)^```[^\n]*\n.*?^```[ \t]*$"#)
    private static let inlineCode = regex(#"`[^`\n]+`"#)
    private static let bold = regex(#"(\*\*|__)(?=\S)[^\n]+?(?<=\S)\1"#)
    private static let italic = regex(#"(?<![*_\w])([*_])(?=\S)[^*_\n]+?(?<=\S)\1(?![*_\w])"#)
    private static let link = regex(#"\[([^\]\n]+)\]\(([^)\s]+)\)"#)
    private static let bareURL = regex(#"https?://[^\s)>\]]+"#)
    private static let listItem = regex(#"(?m)^([ \t]*)([-*+]|\d+[.)]|\x{FFFC}) "#)
    private static let quote = regex(#"(?m)^>.*$"#)

    /// Restyles the whole note. Notes are short, so a full pass per edit is cheap.
    static func applyStyles(to textView: NSTextView) {
        guard let storage = textView.textStorage else { return }
        let text = storage.string
        let whole = NSRange(location: 0, length: storage.length)
        let secondary = NSColor(Theme.textSecondary)
        let codeBackground = NSColor(Theme.chip)

        storage.beginEditing()
        // Reset everything except attachments and their markers.
        storage.removeAttribute(.link, range: whole)
        storage.removeAttribute(.backgroundColor, range: whole)
        storage.removeAttribute(.strikethroughStyle, range: whole)
        storage.addAttributes(baseAttributes, range: whole)

        var codeRanges: [NSRange] = []
        for match in fence.matches(in: text, range: whole) {
            codeRanges.append(match.range)
            storage.addAttributes([.font: monoFont, .backgroundColor: codeBackground], range: match.range)
        }
        func inCode(_ range: NSRange) -> Bool {
            codeRanges.contains { NSIntersectionRange($0, range).length > 0 }
        }

        // Markdown marks stay in the text but fade, so the note reads as rendered.
        let markColor = NSColor(Theme.textSecondary).withAlphaComponent(0.45)
        func fade(_ location: Int, _ length: Int) {
            guard length > 0, location >= 0, location + length <= storage.length else { return }
            storage.addAttribute(.foregroundColor, value: markColor, range: NSRange(location: location, length: length))
        }
        for match in fence.matches(in: text, range: whole) {
            // The ``` lines themselves.
            let open = (text as NSString).lineRange(for: NSRange(location: match.range.location, length: 0))
            let close = (text as NSString).lineRange(for: NSRange(location: match.range.upperBound - 1, length: 0))
            for line in [open, close] {
                storage.addAttributes([.foregroundColor: markColor, .font: NSFont.monospacedSystemFont(ofSize: scaled(10), weight: .regular)], range: line)
            }
        }
        for match in heading.matches(in: text, range: whole) where !inCode(match.range) {
            let level = match.range(at: 1).length
            let size = scaled([20, 17, 15, 14, 13, 13][level - 1])
            storage.addAttribute(.font, value: NSFont.systemFont(ofSize: size, weight: .semibold), range: match.range)
            fade(match.range(at: 1).location, match.range(at: 1).length)
        }
        for match in listItem.matches(in: text, range: whole) where !inCode(match.range) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 2
            paragraph.paragraphSpacing = 2
            // Wrapped lines start under the item's text: the measured width of the
            // indentation, the marker and the space after it.
            let indentText = (text as NSString).substring(with: match.range(at: 1))
            let marker = (text as NSString).substring(with: match.range(at: 2))
            let font = bodyFont
            let measure: (String) -> CGFloat = { ($0 as NSString).size(withAttributes: [.font: font]).width }
            var markerWidth = measure(marker)
            if marker == "\u{FFFC}", let attachment = storage.attribute(.attachment, at: match.range(at: 2).location, effectiveRange: nil) as? NSTextAttachment {
                markerWidth = attachment.bounds.width
            }
            paragraph.headIndent = measure(indentText) + markerWidth + measure(" ")
            let line = (text as NSString).lineRange(for: match.range)
            storage.addAttribute(.paragraphStyle, value: paragraph, range: line)
            storage.addAttribute(.foregroundColor, value: secondary, range: match.range(at: 2))
        }
        for match in quote.matches(in: text, range: whole) where !inCode(match.range) {
            storage.addAttribute(.foregroundColor, value: secondary, range: match.range)
            fade(match.range.location, 1)
        }
        for match in bold.matches(in: text, range: whole) where !inCode(match.range) {
            storage.applyFontTraits(.boldFontMask, range: match.range)
            fade(match.range.location, 2)
            fade(match.range.upperBound - 2, 2)
        }
        for match in italic.matches(in: text, range: whole) where !inCode(match.range) {
            storage.applyFontTraits(.italicFontMask, range: match.range)
            fade(match.range.location, 1)
            fade(match.range.upperBound - 1, 1)
        }
        for match in inlineCode.matches(in: text, range: whole) where !inCode(match.range) {
            storage.addAttributes([.font: monoFont, .backgroundColor: codeBackground], range: match.range)
            fade(match.range.location, 1)
            fade(match.range.upperBound - 1, 1)
        }
        for match in link.matches(in: text, range: whole) where !inCode(match.range) {
            let target = (text as NSString).substring(with: match.range(at: 2))
            if let url = URL(string: target) {
                storage.addAttribute(.link, value: url, range: match.range(at: 1))
            }
            // "[" before the text, and "](url)" after it, fade and shrink.
            fade(match.range.location, 1)
            let tail = NSRange(location: match.range(at: 1).upperBound, length: match.range.upperBound - match.range(at: 1).upperBound)
            storage.addAttributes([.foregroundColor: markColor, .font: linkTailFont], range: tail)
        }
        for match in bareURL.matches(in: text, range: whole) where !inCode(match.range) {
            // Skip the URL inside a [text](url) link; its text carries the link.
            if storage.attribute(.font, at: match.range.location, effectiveRange: nil) as? NSFont == linkTailFont { continue }
            if let url = URL(string: (text as NSString).substring(with: match.range)) {
                storage.addAttribute(.link, value: url, range: match.range)
            }
        }
        // Checked items read as done.
        storage.enumerateAttribute(checkboxKey, in: whole) { value, range, _ in
            guard (value as? Bool) == true else { return }
            let line = (text as NSString).lineRange(for: range)
            let rest = NSRange(location: range.upperBound, length: line.upperBound - range.upperBound)
            storage.addAttributes([.strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: secondary], range: rest)
        }
        storage.endEditing()
        textView.typingAttributes = baseAttributes
    }
}

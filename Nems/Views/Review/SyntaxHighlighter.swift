import SwiftUI

/// Colors code one line at a time: strings, comments, numbers and keywords. Lines are
/// read alone, so a comment or string that spans lines only colors where it starts;
/// that's enough to read a diff.
nonisolated struct SyntaxHighlighter: Sendable {
    private let keywords: Set<String>
    private let lineComments: [String]
    private let stringQuotes: Set<Character>

    init(path: String) {
        let ext = (path as NSString).pathExtension.lowercased()
        let name = (path as NSString).lastPathComponent.lowercased()
        let language = Self.languages.first { $0.extensions.contains(ext) || $0.names.contains(name) } ?? Self.plain
        keywords = language.keywords
        lineComments = language.lineComments
        stringQuotes = language.quotes
    }

    /// Lines longer than this aren't colored: generated code, and not worth the time.
    private static let colorLimit = 1_000

    func highlight(_ line: String) -> AttributedString {
        guard line.count <= Self.colorLimit, !(keywords.isEmpty && lineComments.isEmpty && stringQuotes.isEmpty) else {
            return AttributedString(line)
        }
        // Built from whole tokens: plain text between them is one piece, not a piece per
        // character.
        var result = AttributedString()
        var plain = ""
        func flushPlain() {
            guard !plain.isEmpty else { return }
            result += AttributedString(plain)
            plain = ""
        }
        func append(_ text: String, _ color: Color) {
            flushPlain()
            var piece = AttributedString(text)
            piece.foregroundColor = color
            result += piece
        }
        let characters = Array(line)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            // A comment runs to the end of the line.
            if lineComments.contains(where: { !$0.isEmpty && matches($0, characters, at: index) }) {
                append(String(characters[index...]), Self.comment)
                index = characters.count
                break
            }
            if stringQuotes.contains(character) {
                var end = index + 1
                while end < characters.count, characters[end] != character {
                    end += characters[end] == "\\" ? 2 : 1
                }
                end = min(end + 1, characters.count)
                append(String(characters[index..<end]), Self.string)
                index = end
                continue
            }
            if character.isLetter || character.isNumber || character == "_" {
                var end = index + 1
                while end < characters.count, characters[end].isLetter || characters[end].isNumber || characters[end] == "_" || (characters[end] == "." && character.isNumber) {
                    end += 1
                }
                let word = String(characters[index..<end])
                if keywords.contains(word) {
                    append(word, Self.keyword)
                } else if character.isNumber {
                    append(word, Self.number)
                } else {
                    plain += word
                }
                index = end
                continue
            }
            plain.append(character)
            index += 1
        }
        flushPlain()
        return result
    }

    private func matches(_ marker: String, _ characters: [Character], at index: Int) -> Bool {
        let marker = Array(marker)
        guard index + marker.count <= characters.count else { return false }
        return Array(characters[index..<(index + marker.count)]) == marker
    }

    // MARK: - Colors

    private static let keyword = Color(light: 0xAD3DA4, dark: 0xFC5FA3)
    private static let string = Color(light: 0xC41A16, dark: 0xFC6A5D)
    private static let comment = Color(light: 0x5D6C79, dark: 0x7F8C98)
    private static let number = Color(light: 0x1C00CF, dark: 0xD0BF69)

    // MARK: - Languages

    private struct Language {
        var extensions: Set<String>
        var names: Set<String> = []
        var keywords: Set<String>
        var lineComments: [String]
        var quotes: Set<Character> = ["\"", "'"]
    }

    private static let plain = Language(extensions: [], keywords: [], lineComments: [], quotes: [])

    private static let cFamily: Set<String> = ["if", "else", "for", "while", "do", "switch", "case", "default", "break", "continue", "return", "true", "false", "null", "nil", "new", "class", "struct", "enum", "interface", "public", "private", "protected", "static", "const", "final", "void", "try", "catch", "throw", "throws", "import", "package", "extends", "implements", "this", "super", "in", "is", "as"]

    private static let languages: [Language] = [
        Language(extensions: ["swift"], keywords: cFamily.union(["func", "let", "var", "guard", "protocol", "extension", "self", "Self", "init", "deinit", "where", "some", "any", "async", "await", "inout", "private", "fileprivate", "internal", "open", "override", "mutating", "lazy", "weak", "unowned", "defer", "repeat", "typealias", "associatedtype", "subscript", "operator", "rethrows", "nonisolated", "actor"]), lineComments: ["//"], quotes: ["\""]),
        Language(extensions: ["ts", "tsx", "js", "jsx", "mjs", "cjs", "vue", "svelte"], keywords: cFamily.union(["function", "let", "var", "const", "async", "await", "export", "from", "of", "typeof", "instanceof", "undefined", "type", "yield", "delete", "readonly", "keyof", "declare", "namespace", "abstract"]), lineComments: ["//"], quotes: ["\"", "'", "`"]),
        Language(extensions: ["py", "pyi"], keywords: ["def", "class", "if", "elif", "else", "for", "while", "return", "import", "from", "as", "with", "try", "except", "finally", "raise", "pass", "break", "continue", "lambda", "yield", "None", "True", "False", "and", "or", "not", "in", "is", "global", "nonlocal", "async", "await", "self"], lineComments: ["#"]),
        Language(extensions: ["rb", "rake"], names: ["gemfile", "rakefile"], keywords: ["def", "class", "module", "if", "elsif", "else", "unless", "end", "do", "while", "until", "for", "in", "return", "yield", "nil", "true", "false", "self", "require", "begin", "rescue", "ensure", "then", "and", "or", "not"], lineComments: ["#"]),
        Language(extensions: ["go"], keywords: cFamily.union(["func", "var", "type", "map", "chan", "go", "defer", "select", "range", "fallthrough", "goto"]), lineComments: ["//"], quotes: ["\"", "'", "`"]),
        Language(extensions: ["rs"], keywords: cFamily.union(["fn", "let", "mut", "impl", "trait", "pub", "use", "mod", "crate", "self", "Self", "match", "loop", "where", "move", "ref", "dyn", "async", "await", "unsafe", "Some", "None", "Ok", "Err"]), lineComments: ["//"]),
        Language(extensions: ["java", "kt", "kts", "scala", "cs", "c", "h", "cc", "cpp", "hpp", "m", "mm", "dart"], keywords: cFamily.union(["fun", "val", "var", "object", "override", "using", "namespace", "template", "typename", "auto", "unsigned", "int", "long", "char", "float", "double", "bool", "sizeof", "when"]), lineComments: ["//"]),
        Language(extensions: ["php"], keywords: cFamily.union(["function", "echo", "foreach", "as", "use", "namespace", "fn", "match", "array", "isset", "unset", "require", "include"]), lineComments: ["//", "#"]),
        Language(extensions: ["sh", "bash", "zsh", "fish"], names: [".zshrc", ".bashrc", ".profile", "dockerfile", "makefile"], keywords: ["if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "case", "esac", "function", "return", "export", "local", "echo", "exit", "set", "source", "FROM", "RUN", "COPY", "CMD", "ENV", "WORKDIR"], lineComments: ["#"]),
        Language(extensions: ["yml", "yaml", "toml", "ini", "conf", "env"], keywords: ["true", "false", "null", "yes", "no"], lineComments: ["#"]),
        Language(extensions: ["json", "jsonc"], keywords: ["true", "false", "null"], lineComments: ["//"], quotes: ["\""]),
        Language(extensions: ["sql"], keywords: ["select", "from", "where", "insert", "into", "update", "delete", "create", "table", "alter", "drop", "join", "left", "right", "inner", "on", "and", "or", "not", "null", "as", "order", "by", "group", "limit", "values", "set", "SELECT", "FROM", "WHERE", "INSERT", "INTO", "UPDATE", "DELETE", "CREATE", "TABLE", "JOIN", "ON", "AND", "OR", "NOT", "NULL", "AS", "ORDER", "BY", "GROUP", "LIMIT", "VALUES", "SET"], lineComments: ["--"]),
        Language(extensions: ["css", "scss", "less"], keywords: ["import", "media", "important"], lineComments: ["//"]),
        Language(extensions: ["html", "xml", "svg", "plist"], keywords: [], lineComments: [], quotes: ["\""]),
        Language(extensions: ["md", "markdown", "txt"], keywords: [], lineComments: [], quotes: []),
    ]
}

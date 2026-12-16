import Foundation
import T3Engine

enum DictatedText {
    static func draft(_ transcript: String) -> String {
        let pieces = transcript.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\t", with: " ").components(separatedBy: .newlines)
        return pieces.map { line in
            // C0/C1 are terminal controls. Unicode format characters such as ZWJ
            // are legitimate parts of words and emoji and must survive dictation.
            String(line.unicodeScalars.filter { $0.value >= 32 && !(127...159).contains($0.value) })
        }.joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }
}

struct DictationTarget: Equatable {
    enum Editor { case codex, console, ordinary }
    let editor: Editor
    let process: Int
    let command: String

    init(editor: Editor, process: Int, command: String) {
        self.editor = editor
        self.process = process
        self.command = command
    }

    init(job: (pid: pid_t, command: String), bracketed: Bool) {
        let editor: Editor
        if job.command == "codex" && bracketed {
            editor = .codex
        } else {
            editor = .ordinary
        }
        self.init(editor: editor, process: Int(job.pid), command: job.command)
    }

    enum Caret { case end, placeholder, uncertain }

    static func caret(in engine: TerminalEngine) -> Caret {
        let row = engine.historyCount + engine.cursorRow
        let cells = engine.line(at: row)
        let x = engine.cursorColumn
        guard engine.modes.cursorVisible, x > 0, x < cells.count,
              engine.wrappedLength(at: row) == nil,
              cells[x - 1].width == 1, cells[x - 1].text.utf8.count == 1 else { return .uncertain }
        let suffix = cells[x...]
        if suffix.allSatisfy({ $0.width == 1 && $0.text == " " }) { return .end }
        // Codex draws a dim hint after its prompt marker when the composer is empty.
        // Ordinary draft text to the right of the cursor must never be erased.
        if x >= 2, cells[x - 2].text == "›", cells[x - 1].text == " ",
           cells[x].style.faint, suffix.allSatisfy({ $0.text == " " || $0.style.faint }) {
            return .placeholder
        }
        return .uncertain
    }

    func needsMarkedText(_ text: String) -> Bool {
        if editor != .codex { return editor != .console }
        // The CLI edits by legacy grapheme boundary. Complex speech remains
        // marked until settled, so a correction cannot consume adjacent text.
        return !text.utf8.allSatisfy { (32...126).contains($0) }
    }

    func edit(from old: String, to new: String, bracketed: Bool, applicationCursor: Bool) -> Data {
        guard old != new else { return Data() }
        let begin = "\u{1b}[200~"
        let end = "\u{1b}[201~"
        var previous = old[...], replacement = new[...]
        while let first = previous.first, first == replacement.first {
            previous.removeFirst()
            replacement.removeFirst()
        }
        var bytes = Data()
        let deleted = previous.count
        if editor == .codex {
            // Only printable ASCII is provisionally inserted in Codex.
            // Move to the owned range before deleting it.
            let left = applicationCursor ? "\u{1b}OD" : "\u{1b}[D"
            bytes.append(contentsOf: String(repeating: left, count: deleted).utf8)
            bytes.append(contentsOf: String(repeating: "\u{1b}[3~", count: deleted).utf8)
        } else {
            bytes.append(Data(repeating: 0x7f, count: deleted))
        }
        if !bracketed {
            bytes.append(contentsOf: replacement.utf8)
        } else {
            // Codex turns a paste above 1,000 scalars into an atomic attachment.
            // Smaller frames keep the inserted draft editable by normal keys.
            var scalars = replacement.unicodeScalars[...]
            while !scalars.isEmpty {
                let chunk = scalars.prefix(800)
                bytes.append(contentsOf: (begin + String(chunk) + end).utf8)
                scalars = scalars[chunk.endIndex...]
            }
        }
        return bytes
    }
}

import Foundation

extension TerminalEngine {
    /// Compose marked text into a copy of the visible grid. No bytes are sent
    /// to the host and no terminal history, attributes or cursor state changes.
    public func previewInput(_ text: String, hidingSuffix: Bool = false) -> (lines: [[TerminalCell]], row: Int, column: Int) {
        let original: [[TerminalCell]] = (0..<rows).map { self.line(at: historyCount + $0) }
        let caretRow = cursorRow
        var caretColumn = screen.pendingWrap ? columns : cursorColumn
        if caretColumn < columns, original[caretRow][caretColumn].width == 0 {
            caretColumn = max(0, caretColumn - 1)
        }
        var lines = Array(original.prefix(caretRow))
        var line: [TerminalCell] = Array(original[caretRow].prefix(caretColumn))
        let blank = TerminalCell()
        func nextLine() {
            line += Array(repeating: blank, count: columns - line.count)
            lines.append(line)
            line = []
        }
        func appendCell(_ cell: TerminalCell) {
            guard cell.width > 0 else { return }
            let width = min(columns, cell.width)
            if line.count + width > columns { nextLine() }
            var copy = cell
            copy.width = width
            line.append(copy)
            if width == 2 { line.append(TerminalCell(text: "", width: 0, style: cell.style)) }
        }

        var marked = TerminalStyle()
        marked.underline = true
        for character in text {
            let value = String(character)
            appendCell(TerminalCell(text: value, width: expandedCellWidth(value), style: marked))
        }
        if line.count == columns { nextLine() }
        let markedEnd = (row: lines.count, column: line.count)
        var last = caretRow
        var offset = caretColumn
        while !hidingSuffix {
            let wrap = wrappedLength(at: historyCount + last)
            let cells = original[last]
            let lastContent = cells.lastIndex { $0.width > 0 && $0.text != " " }
            let end = wrap ?? lastContent.map { $0 + 1 } ?? 0
            for cell in cells.dropFirst(offset).prefix(max(0, end - offset)) { appendCell(cell) }
            guard wrap != nil, last + 1 < rows else { break }
            last += 1
            offset = 0
        }
        nextLine()
        lines.append(contentsOf: original.dropFirst(last + 1))
        let top = max(0, markedEnd.row - rows + 1)
        var visible = Array(lines.dropFirst(top).prefix(rows))
        let blankRow = Array(repeating: blank, count: columns)
        visible += Array(repeating: blankRow, count: rows - visible.count)
        return (visible, markedEnd.row - top, markedEnd.column)
    }
}

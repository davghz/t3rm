import UIKit

@MainActor
final class PaneDictation {
    let speech: TerminalDictating
    private var current: Draft?

    @MainActor private final class Draft {
        weak var pane: TerminalPane?
        var target: DictationTarget?
        let canEditCodexAtCaret: Bool
        let canLaunchCodex: Bool
        var inserted = ""
        var marked = ""

        init(pane: TerminalPane) {
            self.pane = pane
            target = pane.model.dictationTarget
            canEditCodexAtCaret = pane.model.canEditCodexAtCaret
            canLaunchCodex = !pane.userEditedLine && pane.model.atIdleShellPrompt
        }

        func replace(with text: String, final: Bool) -> Bool {
            guard let pane else { return false }
            if target == nil { target = pane.model.dictationTarget }
            guard let target else { return false }
            let preview = !final && (target.needsMarkedText(text) || (target.editor == .codex && !canEditCodexAtCaret))
            let replacement = preview ? "" : text
            guard pane.model.replaceDictation(in: target, from: inserted, to: replacement) else { return false }
            let nextMarked = preview ? text : ""
            if marked != nextMarked {
                marked = nextMarked
                pane.model.showDictationPreview(marked, for: target)
            }
            if inserted != replacement || !marked.isEmpty { pane.followDictation() }
            inserted = replacement
            return true
        }
    }

    init(speech: TerminalDictating) { self.speech = speech }

    func toggle(in pane: TerminalPane, from workspace: UIViewController,
                openCodex: @escaping (TerminalPane) -> Void) {
        if speech.isListening { speech.stop(); return }
        let draft = Draft(pane: pane)
        current = draft
        // Manual editing takes ownership of the visible draft before the key,
        // cursor motion or paste is delivered. Late recognizer results are stale.
        pane.willEditDictation = { [weak self, weak draft] in
            guard let self, let draft, self.current === draft else { return }
            if !draft.marked.isEmpty { _ = draft.replace(with: draft.marked, final: true) }
            if !draft.inserted.isEmpty { draft.pane?.userEditedLine = true }
            self.clear()
            self.speech.cancel()
        }
        speech.start(in: workspace, onHypothesis: { [weak self, weak draft] words in
            guard let self, let draft, self.current === draft else { return }
            if !draft.replace(with: DictatedText.draft(words), final: false) { self.cancel() }
        }, onFinal: { [weak self, weak draft] words in
            guard let self, let draft, self.current === draft, let pane = draft.pane else { return }
            let text = DictatedText.draft(words)
            let launch = draft.canLaunchCodex && text.caseInsensitiveCompare("codex") == .orderedSame
            let applied = draft.replace(with: launch ? "" : text, final: true)
            self.clear()
            guard applied else { return }
            if launch { openCodex(pane) }
            else if !text.isEmpty { pane.userEditedLine = true }
        }, onCancel: { [weak self, weak draft] in
            guard let self, let draft, self.current === draft else { return }
            self.rollBack()
        })
    }

    func selectionChanged(to selected: TerminalPane?) {
        if let current, current.pane !== selected { cancel() }
    }

    private func clear() {
        if let current, !current.marked.isEmpty { current.pane?.model.showDictationPreview("") }
        current?.pane?.willEditDictation = nil
        current = nil
    }

    private func rollBack() {
        if let current, !current.inserted.isEmpty { _ = current.replace(with: "", final: true) }
        clear()
    }

    func cancel() {
        rollBack()
        speech.cancel()
    }
}

import UIKit
import T3Engine
import XCTest
@testable import t3rm

@MainActor
final class DictationTests: XCTestCase {
    private final class SpeechStub: TerminalDictating {
        var onListeningChanged: (() -> Void)?
        var isListening = false
        var words = ""
        var hypothesis: ((String) -> Void)?
        var callback: ((String) -> Void)?
        var cancelled: (() -> Void)?
        func start(in presenter: UIViewController, onHypothesis: @escaping (String) -> Void,
                   onFinal: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
            hypothesis = onHypothesis
            callback = onFinal
            cancelled = onCancel
            isListening = true
            onListeningChanged?()
        }
        func stop() {
            isListening = false
            onListeningChanged?()
            callback?(words)
        }
        func cancel() {
            isListening = false
            onListeningChanged?()
            cancelled?()
        }
    }

    func testSingleLineDraftPreservesShellSyntaxAndRemovesTerminalControls() {
        XCTAssertEqual(DictatedText.draft("echo one\r\ntwo; cd /\u{1b}\u{3}"), "echo one two; cd /")
        XCTAssertEqual(DictatedText.draft("run\tmy\u{2028}test"), "run my test")
    }

    func testDictationFollowsTheSelectedPaneAndRejectsLateRecognition() {
        let speech = SpeechStub()
        let dictation = PaneDictation(speech: speech)
        let workspace = UIViewController()
        let first = TerminalPane(directory: nil)
        let second = TerminalPane(directory: nil)
        let launch: (TerminalPane) -> Void = { _ in XCTFail("A stale recognition opened Codex") }
        dictation.toggle(in: first, from: workspace, openCodex: launch)
        let oldHypothesis = speech.hypothesis
        let oldFinal = speech.callback
        dictation.selectionChanged(to: second)
        XCTAssertFalse(speech.isListening)
        dictation.toggle(in: second, from: workspace, openCodex: launch)
        oldHypothesis?("wrong pane")
        oldFinal?("Codex")
        XCTAssertTrue(speech.isListening)
        dictation.cancel()
        speech.hypothesis?("after background")
        speech.callback?("Codex")
        XCTAssertNil(first.willEditDictation)
        XCTAssertNil(second.willEditDictation)
    }

    func testCodexCorrectsASCIIAndMarksUnicodeWithoutSplittingLargePastes() {
        let target = DictationTarget(editor: .codex, process: 1, command: "codex")
        let bytes = target.edit(from: "hello ab", to: "hello cd", bracketed: true, applicationCursor: false)
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "\u{1b}[D\u{1b}[D\u{1b}[3~\u{1b}[3~\u{1b}[200~cd\u{1b}[201~")
        XCTAssertTrue(target.edit(from: "ready", to: "ready", bracketed: true, applicationCursor: false).isEmpty)
        let long = String(repeating: "é", count: 1800)
        let frames = target.edit(from: "", to: long, bracketed: true, applicationCursor: false)
        // Compare the actual PTY bytes. Foundation string searches can ignore ESC.
        let expected = [800, 800, 200].map { count in
            "\u{1b}[200~" + String(repeating: "é", count: count) + "\u{1b}[201~"
        }.joined()
        XCTAssertEqual(frames, Data(expected.utf8))
        XCTAssertEqual(DictatedText.draft("👩🏽‍💻"), "👩🏽‍💻")
        XCTAssertTrue(target.needsMarkedText("\u{301}x"))
        XCTAssertTrue(target.needsMarkedText("ทำ"))
        XCTAssertTrue(target.needsMarkedText("👩🏽‍💻"))
        XCTAssertFalse(target.needsMarkedText("hello"))
    }

    func testEmptyCodexComposerAcceptsLiveEditsOverItsPlaceholder() {
        let engine = TerminalEngine(columns: 28, rows: 2)
        _ = engine.feed(Data("› \u{1b}[2mAsk Codex to do anything\u{1b}[0m\r\u{1b}[2C".utf8))
        XCTAssertEqual(DictationTarget.caret(in: engine), .placeholder)
        let marked = engine.previewInput("ทำ", hidingSuffix: true)
        XCTAssertEqual(marked.lines[0].map(\.text).joined().trimmingCharacters(in: .whitespaces), "› ทำ")
        _ = engine.feed(Data("user draft\u{1b}[K\r\u{1b}[2C".utf8))
        XCTAssertEqual(DictationTarget.caret(in: engine), .uncertain)
        _ = engine.feed(Data("\u{1b}[10C".utf8))
        XCTAssertEqual(DictationTarget.caret(in: engine), .end)
    }

    func testMarkedInputWrapsAtTheCaretAndPreservesUnderlyingCells() {
        let engine = TerminalEngine(columns: 8, rows: 2)
        _ = engine.feed(Data("before\r\nab|END\u{1b}[3D".utf8))
        func string(_ line: [TerminalCell]) -> String { line.filter { $0.width > 0 }.map(\.text).joined() }
        let before = engine.line(at: 1)
        let preview = engine.previewInput("👩🏽‍💻 abc")
        XCTAssertEqual(preview.lines.map(string), ["ab|👩🏽‍💻 ab", "cEND    "])
        XCTAssertEqual(preview.row, 1)
        XCTAssertEqual(preview.column, 1)
        XCTAssertEqual(engine.line(at: 1), before)
        XCTAssertEqual(engine.cursorColumn, 3)
    }

    func testWorkspaceMicrophoneTogglesAndInsertsDraftWithoutEnter() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prior = scene.windows.first(where: { $0.isKeyWindow })
        let window = UIWindow(windowScene: scene)
        let workspace = WorkspaceController()
        let speech = SpeechStub()
        workspace.dictation = PaneDictation(speech: speech)
        window.rootViewController = workspace
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        defer { workspace.closeSessions(); window.isHidden = true; prior?.makeKeyAndVisible() }

        func findPane(_ root: UIView) -> TerminalPane? {
            if let pane = root as? TerminalPane { return pane }
            return root.subviews.lazy.compactMap(findPane).first
        }
        let pane = try XCTUnwrap(findPane(workspace.view))
        func renderedText() -> String {
            var text = ""
            let completed = expectation(description: "terminal snapshot")
            pane.model.transcript(line: nil, column: nil) { text = $0.text; completed.fulfill() }
            wait(for: [completed], timeout: 4)
            return text
        }
        func visibleDraft() -> String {
            var text = ""
            let received = expectation(description: "displayed terminal cells")
            pane.model.frame(top: nil, capacity: 500, force: true) { frame in
                text = frame?.changes.sorted { $0.key < $1.key }.map { row in
                    row.value.filter { $0.width > 0 }.map(\.text).joined().trimmingCharacters(in: .whitespaces)
                }.joined(separator: "\n") ?? ""
                received.fulfill()
            }
            wait(for: [received], timeout: 4)
            return text
        }
        func eventually(_ predicate: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(6)
            repeat {
                if predicate() { return true }
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            } while Date() < deadline
            return predicate()
        }
        pane.pasteText("echo DRAFT-")
        XCTAssertTrue(eventually { renderedText().contains("echo DRAFT-") })
        workspace.toggleDictation()
        speech.hypothesis?("co")
        XCTAssertTrue(eventually { visibleDraft().contains("echo DRAFT-co") })
        speech.hypothesis?("code")
        speech.hypothesis?("codex")
        XCTAssertTrue(eventually { visibleDraft().contains("echo DRAFT-codex") })
        speech.words = "codex"
        workspace.toggleDictation()
        XCTAssertFalse(speech.isListening)
        XCTAssertNil(workspace.presentedViewController)
        // Rendering the shell echo can follow the write by one PTY read.
        let visible = expectation(description: "draft echoed")
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if renderedText().contains("echo DRAFT-codex") { visible.fulfill(); break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        wait(for: [visible], timeout: 0.1)
        XCTAssertFalse(renderedText().components(separatedBy: .newlines).contains("DRAFT-codex"))
        workspace.toggleDictation()
        speech.hypothesis?("wrong")
        XCTAssertTrue(eventually { visibleDraft().contains("codexwrong") })
        workspace.setForeground(false)
        speech.callback?("stale")
        workspace.setForeground(true)
        XCTAssertTrue(eventually { !visibleDraft().contains("wrong") && visibleDraft().contains("DRAFT-codex") })
        workspace.toggleDictation()
        speech.hypothesis?(" live")
        pane.pasteText("-manual")
        speech.hypothesis?("obsolete")
        speech.callback?("obsolete")
        XCTAssertTrue(eventually { renderedText().contains("DRAFT-codexlive-manual") })
        XCTAssertFalse(speech.isListening)

    }
    #if targetEnvironment(simulator)
    func testCodexAloneOpensInActiveSplitAndRestoresItsOriginalShell() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prior = scene.windows.first(where: { $0.isKeyWindow })
        let window = UIWindow(windowScene: scene)
        let workspace = WorkspaceController()
        let speech = SpeechStub()
        workspace.dictation = PaneDictation(speech: speech)
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let program = fixture.appendingPathComponent("codex")
        try "#!/bin/sh\nprintf 'fixture-ready\\n'\nIFS= read -r draft\nprintf '%s' \"$draft\" > \"$DICTATION_FIXTURE/result\"\n".write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        let oldPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        setenv("PATH", fixture.path + ":" + oldPath, 1)
        setenv("DICTATION_FIXTURE", fixture.path, 1)
        defer { setenv("PATH", oldPath, 1); unsetenv("DICTATION_FIXTURE") }
        window.rootViewController = workspace
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        defer { workspace.closeSessions(); window.isHidden = true; prior?.makeKeyAndVisible() }

        func findDeck(_ view: UIView) -> PaneDeck? {
            if let deck = view as? PaneDeck { return deck }
            return view.subviews.lazy.compactMap(findDeck).first
        }
        func eventually(_ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(12)
            repeat {
                if condition() { return true }
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            } while Date() < deadline
            return condition()
        }
        let deck = try XCTUnwrap(findDeck(workspace.view))
        let sibling = try XCTUnwrap(deck.paneViews.first)
        _ = workspace.perform(NSSelectorFromString("splitPane"))
        window.layoutIfNeeded()
        let shell = try XCTUnwrap(deck.paneViews.last)
        XCTAssertEqual(deck.paneViews.count, 2)
        guard eventually({ shell.model.atIdleShellPrompt }) else { return XCTFail("Shell never reached its prompt") }
        // Selection invalidates both the preview and callbacks for its old pane.
        workspace.toggleDictation()
        speech.hypothesis?("temporary selection")
        let stale = speech.callback
        sibling.focus()
        stale?("Codex")
        XCTAssertFalse(speech.isListening)
        XCTAssertTrue(deck.paneViews.first === sibling)
        XCTAssertTrue(deck.paneViews.last === shell)
        shell.focus()
        speech.words = "Codex"
        workspace.toggleDictation()
        speech.hypothesis?("code")
        speech.hypothesis?("Codex")
        XCTAssertTrue(deck.paneViews.last === shell)
        workspace.toggleDictation()
        XCTAssertNil(workspace.presentedViewController)
        let child = try XCTUnwrap(deck.paneViews.last)
        XCTAssertFalse(shell === child)
        XCTAssertTrue(deck.paneViews.first === sibling)
        XCTAssertEqual(deck.paneViews.count, 2)
        window.layoutIfNeeded()

        // The child waits for Return. The same word is a draft inside it.
        let result = fixture.appendingPathComponent("result")
        speech.words = "codex"
        workspace.toggleDictation()
        workspace.toggleDictation()
        XCTAssertTrue(deck.paneViews.last === child)
        XCTAssertFalse(FileManager.default.fileExists(atPath: result.path))
        child.model.send { _ in Data([13]) }
        XCTAssertTrue(eventually { deck.paneViews.last === shell })
        XCTAssertEqual(try String(contentsOf: result, encoding: .utf8), "codex")
        XCTAssertTrue(shell.active)
        XCTAssertTrue(deck.paneViews.first === sibling)
    }
    #endif
}

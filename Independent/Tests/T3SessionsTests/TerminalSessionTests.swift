import Darwin
import Foundation
import XCTest
@testable import T3Sessions

private final class Output {
    private let condition = NSCondition()
    private var bytes = Data()
    private(set) var status: Int32?

    func append(_ data: Data) {
        condition.lock()
        bytes.append(data)
        condition.broadcast()
        condition.unlock()
    }

    func exit(_ code: Int32) {
        condition.lock()
        status = code
        condition.broadcast()
        condition.unlock()
    }

    func waitFor(_ marker: String, timeout: TimeInterval = 5) -> Bool {
        let needle = Data(marker.utf8)
        return wait(timeout) { bytes.range(of: needle) != nil }
    }

    func waitForExit(timeout: TimeInterval = 5) -> Bool {
        wait(timeout) { status != nil }
    }

    private func wait(_ timeout: TimeInterval, until test: () -> Bool) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while !test() && condition.wait(until: deadline) {}
        return test()
    }

    var data: Data {
        condition.lock()
        defer { condition.unlock() }
        return bytes
    }

    var text: String { String(decoding: data, as: UTF8.self) }
}

final class TerminalSessionTests: XCTestCase {
    /// SwiftPM puts the launcher beside the test bundle on macOS. App-hosted
    /// tests can use the same executable as the phone app.
    private var launcher: String {
        let candidates = [
            Bundle(for: Self.self).bundleURL.deletingLastPathComponent(),
            Bundle.main.executableURL!.deletingLastPathComponent()
        ]
        return candidates.map { $0.appendingPathComponent("T3ShellLauncher").path }
            .first(where: { access($0, X_OK) == 0 }) ?? "missing-T3ShellLauncher"
    }

    func testUsesHomeAndLoginShellOfMatchingBootstrapAccount() {
        let database = """
            malformed
            root:*:0:0:root:/var/jb/var/root:/bin/sh
            mobile:*:501:501:Mobile User:/var/jb/var/mobile:/var/jb/bin/zsh
            other:*:502:502:Other::relative-shell
            """
        let login = TerminalSession.rootlessAccount(in: database, uid: 501)
        XCTAssertEqual(login?.home, "/var/jb/var/mobile")
        XCTAssertEqual(login?.shell, "/var/jb/bin/zsh")
        let incomplete = TerminalSession.rootlessAccount(in: database, uid: 502)
        XCTAssertNil(incomplete?.home)
        XCTAssertNil(incomplete?.shell)
        XCTAssertNil(TerminalSession.rootlessAccount(in: database, uid: 503))
    }

    func testForegroundCommandTracksThePTYJob() throws {
        let session = TerminalSession()
        XCTAssertFalse(session.foregroundCommandIs("cat"))
        let output = try start(session)
        defer { session.close() }
        command("exec /bin/cat", session)
        let deadline = Date().addingTimeInterval(4)
        while !session.foregroundCommandIs("cat") && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(session.foregroundCommandIs("cat"), output.text)
        XCTAssertFalse(session.foregroundCommandIs("codex"))
    }

    @discardableResult
    private func start(_ session: TerminalSession, shell: String = "/bin/sh",
                       directory: String? = "/tmp") throws -> Output {
        let output = Output()
        try session.start(launcher: launcher, shell: shell, directory: directory, columns: 78, rows: 23,
                          onData: output.append, onExit: output.exit)
        return output
    }

    private func command(_ command: String, _ session: TerminalSession) {
        XCTAssertTrue(session.tryWrite(Data((command + "\n").utf8)))
    }

    func testLocalePreferenceAndFallbackInInteractiveBash() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wrapper = directory.appendingPathComponent("launch-with-locale")
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("helper"),
                                                   withDestinationURL: URL(fileURLWithPath: launcher))
        // Isolate inherited overrides to this child and skip local Bash startup files.
        try """
        #!/bin/sh
        IFS= read -r inherited < "${0%/*}/inherited"
        export LANG="$inherited" LC_ALL="$inherited" LC_CTYPE="$inherited"
        export HISTFILE=/dev/null
        exec "${0%/*}/helper" "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        let shell = directory.appendingPathComponent("bash")
        try "#!/bin/sh\nexec /bin/bash --noprofile --norc -i\n".write(to: shell, atomically: true, encoding: .utf8)
        for file in [wrapper, shell] {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }

        let defaults = UserDefaults.standard
        let savedLocale = defaults.object(forKey: "preferredLocale")
        defer { defaults.set(savedLocale, forKey: "preferredLocale") }
        for (requested, inherited, charmap) in [("missing_t3rm_locale", "missing_t3rm_locale", "UTF-8"),
                                               ("UTF-8", "C", "UTF-8"), ("C", "en_US.UTF-8", "US-ASCII")] {
            try (inherited + "\n").write(to: directory.appendingPathComponent("inherited"), atomically: true, encoding: .utf8)
            defaults.set(requested, forKey: "preferredLocale")
            let session = TerminalSession()
            defer { session.close() }
            let output = Output()
            try session.start(launcher: wrapper.path, shell: shell.path, directory: directory.path,
                              columns: 100, rows: 24, onData: output.append, onExit: output.exit)
            command("printf 'CHARMAP=%s\\n' \"$(/usr/bin/locale charmap)\"", session)
            XCTAssertTrue(output.waitFor("CHARMAP=\(charmap)\r\n"), output.text)
            command("/bin/bash --noprofile --norc -i", session)
            if charmap == "UTF-8" {
                command("printf 'TEXT=%s\\n' 'café雪'", session)
                XCTAssertTrue(output.waitFor("TEXT=café雪\r\n"), output.text)
            }
            command("printf 'NESTED=%s\\n' \"$(/usr/bin/locale charmap)\"; " +
                    "test -z \"$LC_ALL\" && test \"$LANG\" != missing_t3rm_locale && " +
                    "test \"$LC_CTYPE\" != missing_t3rm_locale; exit $?", session)
            command("exit $?", session)
            XCTAssertTrue(output.waitForExit(), output.text)
            XCTAssertEqual(output.status, 0, output.text)
            XCTAssertTrue(output.text.contains("NESTED=\(charmap)\r\n"), output.text)
        }
    }

    func testControllingTTYDirectoryEnvironmentAndResize() throws {
        let session = TerminalSession()
        defer { session.close() }
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent("T3 shell " + UUID().uuidString)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: cwd) }
        let output = try start(session, directory: cwd.path)
        command("stty -echo; test -t 0 && test -t 1 && test -t 2 && printf 'TTY%s\\n' OK >/dev/tty; stty size", session)
        XCTAssertTrue(output.waitFor("TTYOK\r\n"), output.text)
        XCTAssertTrue(output.waitFor("23 78\r\n"), output.text)
        session.resize(columns: 132, rows: 41)
        command("stty size; pwd -P; printf '%s|%s|%s\\n' \"$TERM\" \"$TERM_PROGRAM\" \"$LC_TERMINAL\"; exit 17", session)
        XCTAssertTrue(output.waitForExit(), output.text)
        XCTAssertEqual(output.status, 17)
        XCTAssertTrue(output.text.contains("41 132\r\n"), output.text)
        XCTAssertTrue(output.text.contains(cwd.lastPathComponent), output.text)
        XCTAssertTrue(output.text.contains("xterm-256color|t3rm|t3rm"), output.text)
    }

    func testForegroundJobsReceiveTerminalInterrupt() throws {
        let session = TerminalSession()
        defer { session.close() }
        let output = try start(session)
        // printf runs inside the foreground job, after the shell transfers the tty.
        command("stty -echo; sh -c 'printf \"JOB%s\\n\" READY; exec sleep 30'", session)
        XCTAssertTrue(output.waitFor("JOBREADY\r\n"), output.text)
        session.write(Data([3]))
        command("printf 'RESULT=%s\\n' \"$?\"; exit", session)
        XCTAssertTrue(output.waitForExit(), output.text)
        XCTAssertTrue(output.text.contains("RESULT=130"), output.text)
    }

    func testFinalOutputDeliveredBeforeExit() throws {
        let session = TerminalSession()
        defer { session.close() }
        let output = try start(session)
        command("stty -echo; exec sh -c 'head -c 180000 /dev/zero; printf \"TAIL%s\\n\" END; exit 42'", session)
        XCTAssertTrue(output.waitForExit(), "No exit event")
        XCTAssertEqual(output.status, 42)
        XCTAssertEqual(output.data.filter { $0 == 0 }.count, 180000)
        XCTAssertTrue(output.text.hasSuffix("TAILEND\r\n"), String(reflecting: output.text.suffix(48)))
    }

    func testSetupErrorsAndRetryOnSameObject() throws {
        let session = TerminalSession()
        defer { session.close() }
        let missing = "/tmp/" + UUID().uuidString
        XCTAssertThrowsError(try session.start(launcher: missing, shell: "/bin/sh", directory: "/",
                                              columns: 3, rows: 3, onData: { _ in }, onExit: { _ in })) {
            XCTAssertEqual(($0 as NSError).code, Int(ENOENT))
        }
        XCTAssertThrowsError(try start(session, directory: missing)) {
            XCTAssertEqual(($0 as NSError).code, Int(ENOENT))
            XCTAssertTrue($0.localizedDescription.contains("directory"))
        }
        XCTAssertThrowsError(try start(session, shell: missing)) {
            XCTAssertEqual(($0 as NSError).code, Int(ENOENT))
            XCTAssertTrue($0.localizedDescription.contains("Execute shell"))
        }
        let valid = try start(session)
        XCTAssertThrowsError(try start(session)) {
            XCTAssertEqual(($0 as NSError).code, Int(EBUSY))
        }
        command("exit 0", session)
        XCTAssertTrue(valid.waitForExit())
        let next = try start(session)
        command("exit 23", session)
        XCTAssertTrue(next.waitForExit())
        XCTAssertEqual(next.status, 23)
    }

    func testCloseReapsShellAndForegroundJob() throws {
        let session = TerminalSession()
        let output = try start(session)
        command("stty -echo; trap '' HUP; sh -c 'trap \"\" HUP; printf \"PIDS %s %s!\\n\" \"$PPID\" \"$$\"; exec sleep 30'", session)
        XCTAssertTrue(output.waitFor("!\r\n"), output.text)
        let pattern = try NSRegularExpression(pattern: "PIDS ([0-9]+) ([0-9]+)!")
        let transcript = output.text as NSString
        let match = try XCTUnwrap(pattern.firstMatch(in: output.text, range: NSRange(location: 0, length: transcript.length)))
        let shell = try XCTUnwrap(Int32(transcript.substring(with: match.range(at: 1))))
        let child = try XCTUnwrap(Int32(transcript.substring(with: match.range(at: 2))))
        session.close()
        session.close()
        XCTAssertTrue(output.waitForExit(), output.text)
        XCTAssertEqual(kill(shell, 0), -1)
        XCTAssertEqual(errno, ESRCH)
        let deadline = Date().addingTimeInterval(2)
        while kill(child, 0) == 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(kill(child, 0), -1)
        XCTAssertEqual(errno, ESRCH)
        XCTAssertFalse(session.tryWrite(Data([1])))
    }

    func testCloseLetsShellHangUpBackgroundJobsAfterUnresponsiveForegroundJob() throws {
        let session = TerminalSession()
        defer { session.close() }
        let output = try start(session)
        command("stty -echo; sleep 30 & printf '\\nBACKGROUND=%d\\n' $!\n" +
                "sh -c 'trap \"\" HUP; printf \"FOREGROUND%s\\n\" READY; exec sleep 30'", session)
        XCTAssertTrue(output.waitFor("FOREGROUNDREADY\r\n"), output.text)
        let line = try XCTUnwrap(output.text.components(separatedBy: .newlines).first { $0.hasPrefix("BACKGROUND=") })
        let background = try XCTUnwrap(Int32(line.dropFirst("BACKGROUND=".count)))
        XCTAssertEqual(getpgid(background), background)
        session.close()
        XCTAssertTrue(output.waitForExit(), output.text)
        let deadline = Date().addingTimeInterval(2)
        while getpgid(background) == background && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        if getpgid(background) == background {
            kill(background, SIGKILL)
            XCTFail("The shell's background job survived close")
        }
    }

    func testCloseKillsForegroundPipelineAfterItsLeaderExited() throws {
        let session = TerminalSession(), other = TerminalSession()
        defer { session.close(); other.close() }
        let output = try start(session), untouched = try start(other)
        command("stty -echo; trap '' HUP; true | sh -c 'trap \"\" HUP; printf \"MEMBER=%d!\\n\" \"$$\"; exec sleep 15'", session)
        XCTAssertTrue(output.waitFor("!\r\n"), output.text)
        let line = output.text as NSString
        let pattern = try NSRegularExpression(pattern: "MEMBER=([0-9]+)!")
        let match = try XCTUnwrap(pattern.firstMatch(in: output.text, range: NSRange(location: 0, length: line.length)))
        let member = try XCTUnwrap(Int32(line.substring(with: match.range(at: 1))))
        let group = getpgid(member), sid = getsid(member)
        XCTAssertGreaterThan(group, 1)
        XCTAssertNotEqual(group, member)
        let until = Date().addingTimeInterval(2)
        while getsid(group) != -1 && Date() < until { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(getsid(group), -1, "The foreground process-group leader must already have exited")
        session.close()
        XCTAssertTrue(output.waitForExit(), output.text)
        let deadline = Date().addingTimeInterval(2)
        while kill(member, 0) == 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        let survived = getpgid(member) == group && getsid(member) == sid
        if survived { kill(member, SIGKILL) }
        XCTAssertFalse(survived)
        command("printf 'STILL%s\\n' RUNNING; exit 0", other)
        XCTAssertTrue(untouched.waitForExit())
        XCTAssertTrue(untouched.text.contains("STILLRUNNING\r\n"))
    }

    func testLargeInputSurvivesPartialWrites() throws {
        let session = TerminalSession()
        defer { session.close() }
        let output = try start(session)
        command("stty raw -echo; printf 'RAW%s' READY; head -c 1500000 | LC_ALL=C tr -d Q | wc -c; printf 'END%s' RAW; exit", session)
        XCTAssertTrue(output.waitFor("RAWREADY"), output.text)
        XCTAssertTrue(session.tryWrite(Data(repeating: 81, count: 1_500_000)))
        XCTAssertTrue(output.waitForExit(timeout: 15), output.text)
        XCTAssertTrue(output.text.range(of: #"RAWREADY\s*0\s*ENDRAW"#, options: .regularExpression) != nil, output.text)
    }

    func testInputBudgetAndIndependentSessions() throws {
        let first = TerminalSession(), second = TerminalSession()
        defer { first.close(); second.close() }
        let a = try start(first), b = try start(second)
        XCTAssertFalse(first.tryWrite(Data(repeating: 65, count: 2 * 1024 * 1024 + 1)))
        command("printf 'SESSION%s\\n' ONE; exit 11", first)
        command("printf 'SESSION%s\\n' TWO; exit 22", second)
        XCTAssertTrue(a.waitForExit())
        XCTAssertTrue(b.waitForExit())
        XCTAssertEqual(a.status, 11)
        XCTAssertEqual(b.status, 22)
        XCTAssertTrue(a.text.contains("SESSIONONE"))
        XCTAssertTrue(b.text.contains("SESSIONTWO"))
        XCTAssertFalse(a.text.contains("SESSIONTWO"))
        XCTAssertFalse(b.text.contains("SESSIONONE"))
    }
}

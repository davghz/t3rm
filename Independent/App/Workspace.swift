import UIKit
import UniformTypeIdentifiers
import T3Integration
import T3Sessions

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    static func main() {
        #if targetEnvironment(simulator)
        if let status = TerminalSession.runSimulatorLauncherIfRequested() { exit(status) }
        #endif
        UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(AppDelegate.self))
    }

    private var workspaces: [String: WorkspaceController] = [:]
    private var connected: [String: ObjectIdentifier] = [:]

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        if let identifier = Bundle.main.bundleIdentifier {
            setenv("T3RM_BUNDLE_ID", identifier, 1)
        }
        CodexVoiceLink.configureShells()
        Preferences.register()
        UIDevice.current.isBatteryMonitoringEnabled = true
        return true
    }
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: "Terminal", sessionRole: session.role)
        config.delegateClass = TerminalSceneDelegate.self
        return config
    }
    func workspace(for session: UISceneSession, scene: UIScene) -> WorkspaceController {
        connected[session.persistentIdentifier] = ObjectIdentifier(scene)
        if let existing = workspaces[session.persistentIdentifier] { return existing }
        let workspace = WorkspaceController()
        workspaces[session.persistentIdentifier] = workspace
        return workspace
    }
    func disconnect(_ scene: UIScene) {
        let id = scene.session.persistentIdentifier
        if connected[id] == ObjectIdentifier(scene) { connected.removeValue(forKey: id) }
    }
    func application(_ application: UIApplication, didDiscardSceneSessions sessions: Set<UISceneSession>) {
        for session in sessions where connected[session.persistentIdentifier] == nil {
            workspaces.removeValue(forKey: session.persistentIdentifier)?.closeSessions()
        }
    }
}

final class TerminalSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var workspace: WorkspaceController? { window?.rootViewController as? WorkspaceController }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene, let app = UIApplication.shared.delegate as? AppDelegate else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = app.workspace(for: session, scene: scene)
        self.window = window
        window.makeKeyAndVisible()
        scene.title = "t3rm"
        if let url = connectionOptions.urlContexts.first?.url { showURL(url) }
    }
    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        if let url = URLContexts.first?.url { showURL(url) }
    }
    private var pendingVoiceURL: URL?

    private func showURL(_ url: URL) {
        if CodexVoiceLink.registered && url.scheme == CodexVoiceLink.scheme {
            guard CodexVoiceLink.accepts(url) else { return }
            if window?.windowScene?.activationState == .foregroundActive, let workspace = workspace {
                CodexVoiceLink.present(url, from: workspace)
            } else {
                pendingVoiceURL = url
            }
            return
        }
        if let command = ShellLinks.command(for: url) {
            DispatchQueue.main.async { [weak self] in self?.workspace?.confirmSSH(command) }
        }
    }
    func sceneWillResignActive(_ scene: UIScene) { workspace?.prepareForDeactivation() }
    func sceneDidBecomeActive(_ scene: UIScene) {
        workspace?.restoreKeyboard()
        if let url = pendingVoiceURL, let workspace = workspace {
            pendingVoiceURL = nil
            CodexVoiceLink.present(url, from: workspace)
        }
    }
    func sceneDidEnterBackground(_ scene: UIScene) { workspace?.setForeground(false) }
    func sceneWillEnterForeground(_ scene: UIScene) { workspace?.setForeground(true) }
    func sceneDidDisconnect(_ scene: UIScene) {
        pendingVoiceURL = nil
        (UIApplication.shared.delegate as? AppDelegate)?.disconnect(scene)
        workspace?.setForeground(false)
        window?.rootViewController = nil
        window = nil
    }
}

private final class TerminalTab {
    var panes: [TerminalPane] = []
    var weights: [CGFloat] = []
    var activeIndex = 0
    var customTitle: String?
    var active: TerminalPane? { panes.indices.contains(activeIndex) ? panes[activeIndex] : nil }
}

final class WorkspaceController: UIViewController, UIDocumentPickerDelegate {
    private let toolbar = WorkspaceBar()
    private let headerBackground = UIView()
    private var chrome = TerminalChrome.current
    private let panes = PaneDeck()
    private let root = UIStackView()
    private lazy var workspaceBottom = root.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor)
    private var tabs: [TerminalTab] = []
    private var selected = 0
    private var foreground = true
    private var pickerPurpose: PickerPurpose?
    private enum PickerPurpose { case upload(TerminalPane), download(URL) }
    private var current: TerminalTab { tabs[selected] }

    override func viewDidLoad() {
        super.viewDidLoad()
        root.axis = .vertical
        root.translatesAutoresizingMaskIntoConstraints = false
        headerBackground.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(headerBackground)
        view.addSubview(root)
        root.addArrangedSubview(toolbar)
        root.addArrangedSubview(panes)
        panes.changed = { [weak self] weights in self?.current.weights = weights }
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            root.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            workspaceBottom,
            toolbar.heightAnchor.constraint(equalToConstant: 46),
            headerBackground.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            headerBackground.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            headerBackground.topAnchor.constraint(equalTo: view.topAnchor),
            headerBackground.bottomAnchor.constraint(equalTo: toolbar.bottomAnchor)
        ])
        toolbar.connect(to: self, add: #selector(newTab), toggleDictation: #selector(toggleDictation), splitPane: #selector(splitPane),
                        find: #selector(search), preferences: #selector(settings))
        dictation.speech.onListeningChanged = { [weak self] in self?.refreshDictation() }
        toolbar.selectTab = { [weak self] index in self?.selectTab(index) }
        toolbar.makeMenu = { [weak self] compact in self?.actionMenu(compact: compact) ?? UIMenu(children: []) }
        NotificationCenter.default.addObserver(self, selector: #selector(applyAppearance),
                                               name: .terminalSettingsChanged, object: nil)
        applyAppearance()
        newTab()
        NotificationCenter.default.addObserver(self, selector: #selector(updateWorkspaceBottom),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(updateWorkspaceBottom),
                                               name: UIResponder.keyboardDidChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardPresented),
                                               name: UIResponder.keyboardDidShowNotification, object: nil)
    }

    @objc private func updateWorkspaceBottom() {
        // The iPad keyboard guide can stop at the keys, below our accessory.
        // Subtract only the portion of the docked shelf above the guide.
        let guide = view.keyboardLayoutGuide.layoutFrame
        var overlap: CGFloat = 0
        if let input = tabs.isEmpty ? nil : current.active?.input, input.isFirstResponder,
           let shelf = input.inputAccessoryView, let scene = view.window?.windowScene,
           shelf.window?.windowScene === scene, guide.minY < view.safeAreaLayoutGuide.layoutFrame.maxY {
            let frame = shelf.convert(shelf.bounds, to: view)
            if frame.minX <= guide.minX + 1, frame.maxX >= guide.maxX - 1, frame.maxY >= guide.minY - 1 {
                overlap = min(frame.height, max(0, guide.minY - frame.minY))
            }
        }
        if workspaceBottom.constant != -overlap { workspaceBottom.constant = -overlap }
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { chrome.isDark ? .lightContent : .darkContent }

    @objc private func applyAppearance() {
        let palette = Palette(name: Preferences.defaults.string(forKey: "themeName") ?? "Midnight")
        chrome = TerminalChrome(palette: palette)
        view.backgroundColor = palette.background
        view.tintColor = chrome.accent
        headerBackground.backgroundColor = chrome.surface
        toolbar.apply(chrome)
        toolbar.overrideUserInterfaceStyle = chrome.isDark ? .dark : .light
        panes.apply(chrome)
        if let panel = presentedViewController as? UINavigationController { stylePanel(panel) }
        if !tabs.isEmpty { markActive() }
        setNeedsStatusBarAppearanceUpdate()
    }

    private func actionMenu(compact: Bool) -> UIMenu {
        var actions = [
            UIAction(title: "Paste", image: UIImage(systemName: "doc.on.clipboard")) { [weak self] _ in self?.current.active?.pasteContent() },
            UIAction(title: "Select Text", image: UIImage(systemName: "selection.pin.in.out")) { [weak self] _ in self?.current.active?.showTranscript(search: false) }
        ]
        let close = [
            UIAction(title: "Close Pane", image: UIImage(systemName: "xmark"), attributes: .destructive) { [weak self] _ in self?.closePane() },
            UIAction(title: "Close Tab", image: UIImage(systemName: "xmark.square"), attributes: .destructive) { [weak self] _ in self?.closeTab() }
        ]
        if UIApplication.shared.supportsMultipleScenes {
            actions.insert(UIAction(title: "New Window", image: UIImage(systemName: "plus.rectangle.on.rectangle")) { _ in
                UIApplication.shared.requestSceneSessionActivation(nil, userActivity: nil, options: nil)
            }, at: 0)
        }
        var sections: [UIMenuElement] = []
        let dictationAction = UIAction(title: dictation.speech.isListening ? "Stop Dictation" : "Voice Dictation",
                                       image: UIImage(systemName: dictation.speech.isListening ? "mic.fill" : "mic")) { [weak self] _ in
            self?.toggleDictation()
        }
        if compact {
            let split = UIAction(title: "Split Pane", image: UIImage(systemName: "rectangle.split.2x1")) { [weak self] _ in self?.splitPane() }
            let settings = UIAction(title: "Settings", image: UIImage(systemName: "gearshape")) { [weak self] _ in self?.settings() }
            sections.append(UIMenu(options: .displayInline, children: [dictationAction, split, settings]))
        } else {
            sections.append(UIMenu(options: .displayInline, children: [dictationAction]))
        }
        sections.append(UIMenu(options: .displayInline, children: actions))
        sections.append(UIMenu(options: .displayInline, children: close))
        return UIMenu(children: sections)
    }

    @objc private func newTab() {
        openTab(directory: tabs.isEmpty ? nil : current.active?.directory)
    }

    private func openTab(directory: String?) {
        let tab = TerminalTab()
        tab.panes.append(makePane(directory: directory, tab: tab))
        tab.weights = [1]
        tabs.append(tab)
        selectTab(tabs.count - 1)
    }

    private func makePane(directory: String?, tab: TerminalTab, launchCodex: Bool = false) -> TerminalPane {
        let pane = TerminalPane(directory: directory, launchCodex: launchCodex)
        pane.selectedInput = { [weak tab] in tab?.active?.input }
        pane.onActivate = { [weak self, weak pane, weak tab] in
            guard let self = self, let pane = pane, let tab = tab, self.current === tab,
                  let index = tab.panes.firstIndex(where: { $0 === pane }) else { return }
            tab.activeIndex = index
            self.markActive()
        }
        pane.onTitle = { [weak self, weak tab] title in
            guard let self = self, let tab = tab, tab.customTitle != title else { return }
            tab.customTitle = title
            self.refreshTabs()
        }
        pane.onTranscript = { [weak self, weak pane] transcript, search in
            guard let self = self, self.current.active === pane, self.presentedViewController == nil else { return }
            let controller = TranscriptController(transcript, search: search)
            self.presentPanel(controller)
        }
        pane.onError = { [weak self] value in self?.alert("Terminal", value) }
        pane.onUpload = { [weak self, weak pane] in
            guard let self = self, let pane = pane else { return }
            guard self.current.active === pane, self.foreground, self.presentedViewController == nil else {
                pane.model.send { _ in TransferArchive.cancel }; return
            }
            self.offerUpload(pane)
        }
        pane.onDownload = { [weak self, weak pane] name, data in
            guard let self = self, self.current.active === pane, self.foreground, self.presentedViewController == nil else { return }
            self.offerDownload(name: name, data: data)
        }
        HistoryBudget.shared.add(pane)
        return pane
    }

    private func selectTab(_ index: Int) {
        guard tabs.indices.contains(index) else { return }
        let keyboardWasVisible = panes.paneViews.contains { $0.input.isFirstResponder }
        selected = index
        displayPanes()
        refreshTabs()
        if keyboardWasVisible { current.active?.focus() }
    }
    private func displayPanes() {
        for pane in current.panes { pane.inForeground = foreground }
        panes.display(current.panes, weights: current.weights)
        markActive()
        view.setNeedsLayout()
    }
    var dictation = PaneDictation(speech: TerminalDictation())

    private func refreshDictation() {
        guard let window = viewIfLoaded?.window else { return }
        let orientation = window.windowScene?.interfaceOrientation ?? .unknown
        let landscape = orientation == .unknown ? view.bounds.width > view.bounds.height : orientation.isLandscape
        toolbar.showDictation(listening: dictation.speech.isListening, landscape: landscape)
    }

    @objc func toggleDictation() {
        guard foreground, !tabs.isEmpty, let pane = current.active, presentedViewController == nil else { return }
        dictation.toggle(in: pane, from: self) { [weak self] shell in
            guard let self, self.foreground, !self.tabs.isEmpty, self.current.active === shell else { return }
            self.openCodex(in: shell)
        }
    }

    private func openCodex(in shell: TerminalPane) {
        let tab = current
        guard let index = tab.panes.firstIndex(where: { $0 === shell }) else { return }
        let wasTyping = shell.input.isFirstResponder
        let child = makePane(directory: shell.directory, tab: tab, launchCodex: true)
        // This child has its own PTY. Keep the user's shell, line editor and
        // scrollback alive without submitting anything into its input stream.
        child.onTitle = nil
        child.onSessionExit = { [weak self, weak tab, weak child, shell] reason, focused in
            guard let self, let tab, let child, let slot = tab.panes.firstIndex(where: { $0 === child }) else { return }
            tab.panes[slot] = shell
            HistoryBudget.shared.remove(child)
            if !self.tabs.isEmpty, self.current === tab {
                self.displayPanes()
                if focused && self.foreground && tab.active === shell { shell.focus() }
                if reason.hasPrefix("Unable to start") { self.alert("Cannot Open Codex", reason) }
            }
        }
        shell.active = false
        shell.inForeground = false
        tab.panes[index] = child
        displayPanes()
        if wasTyping { child.focus() }
    }

    private func markActive() {
        dictation.selectionChanged(to: current.active)
        refreshDictation()

        for (index,pane) in current.panes.enumerated() {
            pane.active = index == current.activeIndex
            pane.layer.borderWidth = current.panes.count > 1 && pane.active ? 1 : 0
            pane.layer.borderColor = chrome.accent.cgColor
        }
    }

    private func refreshTabs() {
        let titles = tabs.enumerated().map { index, tab in tab.customTitle ?? "Shell \(index + 1)" }
        toolbar.show(titles: titles, selected: selected)
    }
    @objc private func splitPane() {
        let tab = current
        let wasTyping = tab.active?.input.isFirstResponder == true
        let pane = makePane(directory: tab.active?.directory, tab: tab)
        let half = tab.weights[tab.activeIndex] / 2
        tab.weights[tab.activeIndex] = half
        tab.weights.insert(half, at: tab.activeIndex + 1)
        tab.panes.insert(pane, at: tab.activeIndex + 1)
        tab.activeIndex += 1
        displayPanes()
        if wasTyping { pane.focus() }
    }
    @objc private func closePane() {
        if current.panes.count == 1 { closeTab(); return }
        let wasTyping = current.active?.input.isFirstResponder == true
        let pane = current.panes.remove(at: current.activeIndex)
        current.weights.remove(at: current.activeIndex)
        pane.model.close()
        HistoryBudget.shared.remove(pane)
        current.activeIndex = min(current.activeIndex, current.panes.count - 1)
        displayPanes()
        if wasTyping { current.active?.focus() }
    }
    @objc private func closeTab() {
        let removed = tabs.remove(at: selected)
        for pane in removed.panes { pane.model.close(); HistoryBudget.shared.remove(pane) }
        if tabs.isEmpty { newTab() } else { selectTab(min(selected,tabs.count-1)) }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        refreshDictation()
        updateWorkspaceBottom()
        let axis: NSLayoutConstraint.Axis = view.bounds.width >= view.bounds.height ? .horizontal : .vertical
        if panes.axis != axis { panes.axis = axis }
    }
    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        HistoryBudget.shared.underPressure()
    }
    func closeSessions() {
        dictation.cancel()
        for tab in tabs { for pane in tab.panes { pane.model.close(); HistoryBudget.shared.remove(pane) } }
    }

    private weak var typingPane: TerminalPane?
    private var suspendedPanes: [TerminalPane] = []

    private var keyboardGeneration = 0
    private var waitingForPresentation = false
    private var wasBackgrounded = false

    // Emoji search can own text focus while the terminal shelf stays onscreen.
    // A keyboard guide alone could belong to an unrelated editor.
    private func hasVisibleShelf(_ input: TerminalInput) -> Bool {
        guard let scene = input.window?.windowScene, let shelf = input.inputAccessoryView,
              let host = shelf.window, host.windowScene === scene,
              !host.isHidden, !shelf.isHidden, host.alpha > 0, shelf.alpha > 0 else { return false }
        let frame = shelf.convert(shelf.bounds, to: view)
        return view.bounds.intersection(frame).height > 1
    }

    func prepareForDeactivation() {
        keyboardGeneration += 1
        waitingForPresentation = false
        guard suspendedPanes.isEmpty, !tabs.isEmpty, let pane = current.active,
              pane.input.isFirstResponder || (presentedViewController == nil && hasVisibleShelf(pane.input))
        else { return }
        typingPane = pane
        // A temporary keyboard dismissal must not reflow the terminal during an app switch.
        suspendedPanes = panes.paneViews
        for pane in suspendedPanes { pane.awaitingKeyboardLayout = true }
    }

    func restoreKeyboard() {
        guard !suspendedPanes.isEmpty else { return }
        keyboardGeneration += 1
        // Let the system search keyboard leave before requesting our own session.
        requestKeyboard(generation: keyboardGeneration, attempts: 10)
    }

    private func requestKeyboard(generation: Int, attempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self = self, generation == self.keyboardGeneration else { return }
            guard let pane = self.typingPane, !self.tabs.isEmpty, self.current.active === pane,
                  pane.active, self.presentedViewController == nil else {
                self.finishKeyboardRestore()
                return
            }
            if let window = pane.window, window.isKeyWindow,
               window.windowScene?.activationState == .foregroundActive {
                if self.wasBackgrounded, pane.input.isFirstResponder, pane.input.canRestartKeyboard,
                   attempts > 1 {
                    // UIKit may have restored the old responder during foregrounding.
                    pane.input.resignFirstResponder()
                    self.requestKeyboard(generation: generation, attempts: attempts - 1)
                    return
                }
                if pane.input.isFirstResponder {
                    // A transient interruption or protected composition kept focus.
                    self.finishKeyboardRestore()
                    return
                }
                self.waitingForPresentation = true
                pane.focus()
                guard generation == self.keyboardGeneration else { return }
                if pane.input.isFirstResponder {
                    // Hardware keyboards need not produce a didShow notification.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                        guard let self = self, generation == self.keyboardGeneration else { return }
                        self.finishKeyboardRestore()
                    }
                    return
                }
                self.waitingForPresentation = false
            }
            if attempts > 1 {
                self.requestKeyboard(generation: generation, attempts: attempts - 1)
            } else {
                self.finishKeyboardRestore()
            }
        }
    }

    @objc private func keyboardPresented() {
        guard waitingForPresentation, typingPane?.input.isFirstResponder == true,
              typingPane?.window?.isKeyWindow == true else { return }
        finishKeyboardRestore()
    }

    private func finishKeyboardRestore() {
        keyboardGeneration += 1
        waitingForPresentation = false
        wasBackgrounded = false
        typingPane = nil
        view.setNeedsLayout()
        view.layoutIfNeeded()
        updateWorkspaceBottom()
        view.layoutIfNeeded()
        for pane in suspendedPanes { pane.awaitingKeyboardLayout = false }
        suspendedPanes.removeAll()
    }

    func setForeground(_ value: Bool) {
        if !value { dictation.cancel() }
        // Reloading an already-focused input can retain the accessory and a
        // detached system keyboard. End the session before another app takes it.
        if !value, let input = typingPane?.input {
            wasBackgrounded = true
            if input.isFirstResponder, input.canRestartKeyboard { input.resignFirstResponder() }
        }
        foreground = value
        for tab in tabs { for pane in tab.panes { pane.inForeground = value } }
    }

    @objc private func search() { current.active?.showTranscript(search: true) }
    @objc private func settings() {
        guard presentedViewController == nil else { return }
        let controller = SettingsController(style: .insetGrouped)
        if let pane = current.active, pane.input.isFirstResponder {
            pane.input.resignFirstResponder()
            controller.onDismiss = { [weak pane] in
                guard let pane = pane, pane.active, pane.window?.isKeyWindow == true else { return }
                pane.focus()
            }
        }
        presentPanel(controller)
        presentedViewController?.presentationController?.delegate = controller
    }

    private func presentPanel(_ controller: UIViewController) {
        dictation.cancel()
        let navigation = UINavigationController(rootViewController: controller)
        stylePanel(navigation)
        present(navigation, animated: true)
    }

    private func stylePanel(_ panel: UINavigationController) {
        panel.overrideUserInterfaceStyle = chrome.isDark ? .dark : .light
        panel.view.tintColor = chrome.accent
    }

    override var keyCommands: [UIKeyCommand]? {
        func command(_ title: String, _ input: String, _ flags: UIKeyModifierFlags, _ action: Selector) -> UIKeyCommand {
            let c = UIKeyCommand(input: input, modifierFlags: flags, action: action)
            c.discoverabilityTitle = title
            return c
        }
        return [command("New Tab", "t", .command, #selector(newTab)),
                command("Split Pane", "d", .command, #selector(splitPane)),
                command("Close Pane", "w", .command, #selector(closePane)),
                command("Search", "f", .command, #selector(search)),
                command("Settings", ",", .command, #selector(settings)),
                command("Next Tab", "]", [.command,.shift], #selector(nextTab)),
                command("Previous Tab", "[", [.command,.shift], #selector(previousTab))]
    }
    @objc private func nextTab() { selectTab((selected+1) % tabs.count) }
    @objc private func previousTab() { selectTab((selected+tabs.count-1) % tabs.count) }

    func confirmSSH(_ command: String) {
        loadViewIfNeeded()
        let alert = UIAlertController(title: "Open SSH session?", message: command, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Connect", style: .default) { [weak self] _ in
            guard let self = self else { return }
            self.newTab()
            self.view.layoutIfNeeded()
            self.current.active?.layoutIfNeeded()
            self.current.active?.insertCommand(command)
        })
        guard presentedViewController == nil else { return }
        present(alert, animated: true)
    }
    private func alert(_ title: String, _ message: String) {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }

    private func offerUpload(_ pane: TerminalPane) {
        let alert = UIAlertController(title: "Upload a file?", message: "This shell requested a file. Choose a file up to 1 MiB to send.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in pane.model.send { _ in TransferArchive.cancel } })
        alert.addAction(UIAlertAction(title: "Choose File", style: .default) { [weak self] _ in
            guard let self = self else { return }
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: false)
            self.pickerPurpose = .upload(pane)
            picker.delegate = self
            self.present(picker, animated: true)
        })
        present(alert, animated: true)
    }

    private func retryUpload(_ pane: TerminalPane, file: String, after previous: UIViewController, message: String? = nil) {
        let presentRetry = { [weak self] in
            guard let self = self, self.current.active === pane, self.presentedViewController == nil else {
                pane.model.send { _ in TransferArchive.cancel }
                return
            }
            let instructions = "In Files, touch and hold “\(file)”, choose Copy, then return here."
            let retry = UIAlertController(title: "Upload from Files",
                                          message: [message, instructions].compactMap { $0 }.joined(separator: "\n\n"),
                                          preferredStyle: .alert)
            retry.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in pane.model.send { _ in TransferArchive.cancel } })
            retry.addAction(UIAlertAction(title: "Paste Copied File", style: .default) { [weak self, weak retry] _ in
                guard let self = self, let retry = retry else { pane.model.send { _ in TransferArchive.cancel }; return }
                CopiedFileUpload.read(named: file) { result in
                    switch result {
                    case .success(let response): pane.model.send { _ in response }
                    case .failure(let error):
                        DispatchQueue.main.async { self.retryUpload(pane, file: file, after: retry, message: error.localizedDescription) }
                    }
                }
            })
            self.present(retry, animated: true)
        }
        if previous.isBeingDismissed, let transition = previous.transitionCoordinator {
            transition.animate(alongsideTransition: nil) { _ in presentRetry() }
        } else if presentedViewController === previous {
            previous.dismiss(animated: true, completion: presentRetry)
        } else {
            presentRetry()
        }
    }

    private static func isFilePermissionError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain && [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(error.code) { return true }
        if error.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(error.code) { return true }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isFilePermissionError) ?? false
    }

    private func offerDownload(name: String, data: Data) {
        let leaf = (name as NSString).lastPathComponent
        guard !leaf.isEmpty, leaf != ".", leaf != "..", leaf.utf8.count <= 255,
              !leaf.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return }
        let alert = UIAlertController(title: "Save a file?", message: "\(leaf)\n\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Save", style: .default) { [weak self] _ in
            guard let self = self else { return }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let url = dir.appendingPathComponent(leaf)
                try data.write(to: url, options: .atomic)
                let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
                self.pickerPurpose = .download(dir)
                picker.delegate = self
                self.present(picker, animated: true)
            } catch { try? FileManager.default.removeItem(at: dir); self.alert("Download", error.localizedDescription) }
        })
        present(alert, animated: true)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        defer { pickerPurpose = nil }
        switch pickerPurpose {
        case .upload(let pane): pane.model.send { _ in TransferArchive.cancel }
        case .download(let directory): try? FileManager.default.removeItem(at: directory)
        case nil: break
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        defer { pickerPurpose = nil }
        switch pickerPurpose {
        case .upload(let pane):
            guard let source = urls.first else { pane.model.send { _ in TransferArchive.cancel }; return }
            let scoped = source.startAccessingSecurityScopedResource()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                do {
                    var coordinationError: NSError?
                    var result: Result<Data, Error>?
                    NSFileCoordinator().coordinate(readingItemAt: source, options: .withoutChanges, error: &coordinationError) { url in
                        result = Result { try TransferArchive.upload(file: url) }
                    }
                    if let error = coordinationError { throw error }
                    guard let result = result else { throw CocoaError(.fileReadUnknown) }
                    let response = try result.get()
                    pane.model.send { _ in response }
                } catch {
                    if Self.isFilePermissionError(error as NSError) {
                        DispatchQueue.main.async {
                            self.retryUpload(pane, file: source.lastPathComponent, after: controller,
                                             message: "The file provider denied access to the selected document.")
                        }
                    } else {
                        pane.model.send { _ in TransferArchive.cancel }
                        DispatchQueue.main.async { [weak self] in self?.alert("Upload", error.localizedDescription) }
                    }
                }
            }
        case .download(let directory): try? FileManager.default.removeItem(at: directory)
        case nil: break
        }
    }
}

import Darwin
import UIKit

/// The optional native voice package supplies both the proxy and the terminal-hosted UI.
enum CodexVoiceLink {
    static let scheme = "t3rm-codex-voice"
    static let registered = (Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? [])
        .contains { ($0["CFBundleURLSchemes"] as? [String])?.contains(scheme) == true }

    static func configureShells() {
        if registered {
            setenv("T3RM_CODEX_VOICE_SCHEME", scheme, 1)
        }
    }

    static func accepts(_ url: URL) -> Bool {
        let prefix = scheme + "://session/"
        guard url.absoluteString.hasPrefix(prefix) else { return false }
        let nonce = url.absoluteString.dropFirst(prefix.count).utf8
        return nonce.count == 32 && nonce.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private typealias Present = @convention(c) (NSURL, UIViewController) -> Void
    private typealias Query = @convention(c) (UIWindow) -> Int32
    private struct API {
        let present: Present
        let state: Query
    }
    private static var loaded: API?

    private static func load() -> API? {
        if let loaded = loaded { return loaded }
        guard let library = dlopen("/var/jb/usr/libexec/codex-ios/voice/libCodexVoice.dylib", RTLD_NOW | RTLD_LOCAL) else { return nil }
        guard let present = dlsym(library, "CodexVoicePresent"),
              let state = dlsym(library, "CodexVoiceStateForWindow") else {
            dlclose(library)
            return nil
        }
        // The native session owns callbacks that outlive this presentation.
        let api = API(present: unsafeBitCast(present, to: Present.self),
                      state: unsafeBitCast(state, to: Query.self))
        loaded = api
        return api
    }

    static func state(in window: UIWindow) -> Int32 { loaded?.state(window) ?? 0 }

    static func present(_ url: URL, from workspace: UIViewController) {
        guard registered, accepts(url), workspace.viewIfLoaded?.window != nil else { return }
        var presenter = workspace
        while let presented = presenter.presentedViewController { presenter = presented }

        if let api = load() {
            api.present(url as NSURL, presenter)
        } else {
            let alert = UIAlertController(title: "Codex Voice unavailable",
                                          message: "Install or update the rootless Codex CLI package to use voice in this terminal.",
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            presenter.present(alert, animated: true)
        }
    }
}

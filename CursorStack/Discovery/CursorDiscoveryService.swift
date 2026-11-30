import AppKit
import Foundation

struct DiscoveredCursorApp {
    var runningApplication: NSRunningApplication
    var pid: pid_t { runningApplication.processIdentifier }
    var name: String { runningApplication.localizedName ?? "Cursor" }
    var bundleIdentifier: String { runningApplication.bundleIdentifier ?? "" }
}

enum ManagedEditorKind: Equatable {
    case cursor
    case grokBot
}

enum CursorAppIdentity {
    static let editorBundleIDs: Set<String> = [
        "com.todesktop.230313mzl4w4u92"
    ]

    static let grokBotBundleIDs: Set<String> = [
        "com.anysphere.sand"
    ]

    static func identify(
        bundleID: String?,
        localizedName: String?,
        bundleFileName: String?,
        activationPolicy: NSApplication.ActivationPolicy,
        excludingBundleID: String?
    ) -> ManagedEditorKind? {
        if let excludingBundleID, bundleID == excludingBundleID {
            return nil
        }
        guard activationPolicy == .regular else {
            return nil
        }

        let bundle = (bundleID ?? "").lowercased()
        let name = (localizedName ?? "").lowercased()
        let file = (bundleFileName ?? "").lowercased()

        if name.contains("cursorstack") || bundle.contains("cursorstack") {
            return nil
        }
        if bundle.hasPrefix("com.apple.") || bundle.hasSuffix(".xpc") {
            return nil
        }
        if bundle.contains(".helper") || bundle.contains("electron-helper") || name.contains("helper") || file.contains("helper") {
            return nil
        }
        if editorBundleIDs.contains(bundle) || file == "cursor.app" || name == "cursor" || name.hasPrefix("cursor ") {
            return .cursor
        }
        if grokBotBundleIDs.contains(bundle) || file == "grok bot.app" || name == "grok bot" || name.hasPrefix("grok bot ") {
            return .grokBot
        }
        return nil
    }

    static func matches(
        bundleID: String?,
        localizedName: String?,
        bundleFileName: String?,
        activationPolicy: NSApplication.ActivationPolicy,
        excludingBundleID: String?
    ) -> Bool {
        identify(
            bundleID: bundleID,
            localizedName: localizedName,
            bundleFileName: bundleFileName,
            activationPolicy: activationPolicy,
            excludingBundleID: excludingBundleID
        ) != nil
    }

    /// Cursor chat marks read Cursor's local status. Grok Bot windows stay unmarked.
    static func tracksCursorChat(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return true }
        return identify(
            bundleID: app.bundleIdentifier,
            localizedName: app.localizedName,
            bundleFileName: app.bundleURL?.lastPathComponent,
            activationPolicy: app.activationPolicy,
            excludingBundleID: Bundle.main.bundleIdentifier
        ) != .grokBot
    }
}

final class CursorDiscoveryService {
    func cursorApplications() -> [DiscoveredCursorApp] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard isCursor(app) else { return nil }
            return DiscoveredCursorApp(runningApplication: app)
        }
    }

    func isCursor(_ app: NSRunningApplication) -> Bool {
        kind(of: app) != nil
    }

    func isCursorEditor(_ app: NSRunningApplication) -> Bool {
        kind(of: app) == .cursor
    }

    func cursorEditorApplications() -> [DiscoveredCursorApp] {
        cursorApplications().filter { isCursorEditor($0.runningApplication) }
    }

    func activateCursor(pid: pid_t) {
        let app = NSRunningApplication(processIdentifier: pid)
        app?.activate(options: [.activateIgnoringOtherApps])
    }

    func openCursor() {
        if let existing = cursorEditorApplications().first, let url = existing.runningApplication.bundleURL {
            NSWorkspace.shared.open(url)
            return
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.todesktop.230313mzl4w4u92") {
            NSWorkspace.shared.open(url)
            return
        }
        NSWorkspace.shared.launchApplication("Cursor")
    }

    private func kind(of app: NSRunningApplication) -> ManagedEditorKind? {
        CursorAppIdentity.identify(
            bundleID: app.bundleIdentifier,
            localizedName: app.localizedName,
            bundleFileName: app.bundleURL?.lastPathComponent,
            activationPolicy: app.activationPolicy,
            excludingBundleID: Bundle.main.bundleIdentifier
        )
    }
}

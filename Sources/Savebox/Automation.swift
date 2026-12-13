import AppKit
import SaveboxCore

/// Switches for automated testing against a local mock of Instagram. All of them are off in
/// normal use; they are read from environment variables so a test run cannot leak into the app.
///
///   SAVEBOX_BASE_URL        talk to this origin instead of https://www.instagram.com
///   SAVEBOX_BACKUP_DIR      back up here instead of the folder in Settings
///   SAVEBOX_AUTOLOGIN=1     open the login window as soon as the app is signed out
///   SAVEBOX_AUTORUN=1       start a backup as soon as the app is signed in
///   SAVEBOX_PACING=none     do not pause between API requests
///   SAVEBOX_SNAPSHOT_DIR    save PNG pictures of the window at each stage (window kept off screen)
///   SAVEBOX_EXIT_WHEN_DONE  quit after the first backup finishes
///   SAVEBOX_LOG_FILE        while testing, write the log here (normally test runs keep no log file)
@MainActor
final class Automation {
    let environment: InstagramEnvironment
    let isTesting: Bool
    let backupFolder: URL?
    let autoLogin: Bool
    let autoRun: Bool
    let exitWhenDone: Bool
    let snapshotDirectory: URL?
    let pacing: Pacing?
    let logFile: URL?
    weak var delegate: AppDelegate?
    private var finished = false

    init(environment variables: [String: String] = ProcessInfo.processInfo.environment) {
        if let base = variables["SAVEBOX_BASE_URL"], let url = URL(string: base), url.scheme != nil {
            environment = InstagramEnvironment(baseURL: url)
            isTesting = true
        } else {
            environment = .production
            isTesting = false
        }
        backupFolder = variables["SAVEBOX_BACKUP_DIR"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
        autoLogin = variables["SAVEBOX_AUTOLOGIN"] == "1"
        autoRun = variables["SAVEBOX_AUTORUN"] == "1"
        exitWhenDone = variables["SAVEBOX_EXIT_WHEN_DONE"] == "1"
        snapshotDirectory = variables["SAVEBOX_SNAPSHOT_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        pacing = variables["SAVEBOX_PACING"] == "none" ? Pacing.none : nil
        logFile = variables["SAVEBOX_LOG_FILE"].map { URL(fileURLWithPath: $0) }
    }

    var keepsWindowOffscreen: Bool { isTesting && snapshotDirectory != nil }

    func snapshot(_ name: String, after delay: Double = 0) {
        guard snapshotDirectory != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.delegate?.saveSnapshots(named: name)
        }
    }

    func backupStarted() {
        snapshot("3-progress", after: 2.5)
    }

    func backupFinished(model: AppModel) {
        guard !finished else { return }
        finished = true
        guard snapshotDirectory != nil || exitWhenDone else { return }
        var delay = 1.5
        if snapshotDirectory != nil {
            snapshot("4-done", after: delay)
            if let named = model.manifest?.collections.first(where: { $0.kind == .named }) {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.5) { model.selection = named.id }
                delay += 2.5
                snapshot("5-collection", after: delay)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.5) { [weak self] in
                self?.delegate?.showPostDetailForSnapshot(model: model)
            }
            delay += 2.0
            snapshot("6-post", after: delay)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.5) { [weak self] in
                self?.delegate?.dismissPostDetailForSnapshot(model: model)
                self?.delegate?.showSettings(nil)
            }
            delay += 2.0
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.delegate?.saveSnapshot(of: self?.delegate?.settingsWindow, named: "7-settings")
            }
        }
        if exitWhenDone {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 1.0) { NSApp.terminate(nil) }
        }
    }
}

/// Pictures of the app's own windows, for checking the interface without a screen.
enum WindowSnapshot {
    static func capture(_ window: NSWindow) -> CGImage? {
        // CGWindowListCreateImage is hidden from Swift in this SDK; it is still the one call that
        // renders a window exactly as the window server composites it (glass sidebar included).
        typealias Function = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        let function = unsafeBitCast(symbol, to: Function.self)
        let includingWindow: UInt32 = 1 << 3
        let options: UInt32 = (1 << 0) | (1 << 3)   // ignore framing, best resolution
        return function(CGRect.null, includingWindow, UInt32(window.windowNumber), options)?.takeRetainedValue()
    }

    static func write(_ image: CGImage, to url: URL) {
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url)
    }
}

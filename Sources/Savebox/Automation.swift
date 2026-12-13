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
///   SAVEBOX_EXIT_ON_LOGIN_NOTICE=1  quit once the login window explains a failed Facebook login
///   SAVEBOX_ADD_DURING_SYNC=a   once the sync has started, also download this collection (by name), as if
///                               "Download This Folder" were pressed while the sync is running
///   SAVEBOX_REFRESH_DURING_SYNC=/path   once the sync has started, request this path on the test server
///                               (it changes the counts it reports), then press Refresh
///   SAVEBOX_RETRY_FAILED=1  with SAVEBOX_AUTORUN, try the failed posts again instead of updating
///   SAVEBOX_KEEP_OFFLINE=a,b    with SAVEBOX_AUTORUN, keep these collections (names, or "Unsorted") on the
///                               Mac before updating, as if chosen in the folder chooser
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
    let exitOnLoginNotice: Bool
    let keepOffline: [String]?
    let retryFailed: Bool
    let addDuringSync: String?
    let refreshDuringSync: String?
    private var addedDuringSync = false
    private var refreshedDuringSync = false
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
        exitOnLoginNotice = variables["SAVEBOX_EXIT_ON_LOGIN_NOTICE"] == "1"
        retryFailed = variables["SAVEBOX_RETRY_FAILED"] == "1"
        addDuringSync = variables["SAVEBOX_ADD_DURING_SYNC"].flatMap { $0.isEmpty ? nil : $0 }
        refreshDuringSync = isTesting ? variables["SAVEBOX_REFRESH_DURING_SYNC"].flatMap { $0.isEmpty ? nil : $0 } : nil
        keepOffline = variables["SAVEBOX_KEEP_OFFLINE"].flatMap { $0.isEmpty ? nil : $0.split(separator: ",").map { String($0) } }
    }

    var keepsWindowOffscreen: Bool { isTesting && snapshotDirectory != nil }

    func snapshot(_ name: String, after delay: Double = 0) {
        guard snapshotDirectory != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.delegate?.saveSnapshots(named: name)
        }
    }

    func loginNoticeShown() {
        snapshot("2-login-notice", after: 0.8)
        if exitOnLoginNotice {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                // AppKit ignores terminate while a sheet is open on the main window.
                self?.delegate?.model.showLogin = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { NSApp.terminate(nil) }
            }
        }
    }

    func accountChoicesShown() {
        snapshot("2-login-accounts", after: 0.6)
    }

    func backupStarted() {
        snapshot("3-progress", after: 2.5)
        if let name = addDuringSync, !addedDuringSync {
            addedDuringSync = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let model = self?.delegate?.model,
                      let record = model.manifest?.collections.first(where: { $0.name == name }) else { return }
                model.setKeepOffline(record, true, startNow: true)
            }
        }
        if let path = refreshDuringSync, !refreshedDuringSync {
            refreshedDuringSync = true
            let url = URL(string: path, relativeTo: environment.baseURL) ?? environment.baseURL
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                URLSession.shared.dataTask(with: url) { _, _, _ in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.delegate?.model.refresh() } }
                }.resume()
            }
        }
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
            // A folder viewed straight from Instagram, without downloading it.
            if let remote = model.manifest?.collections.first(where: { $0.kind == .named && (model.folderCounts[$0.id] ?? 0) == 0 && ($0.remoteCount ?? 0) > 0 }) {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.5) { model.selection = remote.id }
                delay += 4.0
                snapshot("5b-browse", after: delay)
            }
            if model.manifest?.collection(RemoteCollection.highlightsID) != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.5) { model.selection = RemoteCollection.highlightsID }
                delay += 3.0
                snapshot("5c-highlights", after: delay)
            }
            if !model.failedPostIDs.isEmpty {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.5) { model.selection = AppModel.failedSelection }
                delay += 2.5
                snapshot("5d-failed", after: delay)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.5) { [weak self] in
                self?.delegate?.showPostDetailForSnapshot(model: model)
            }
            delay += 2.0
            snapshot("6-post", after: delay)
            // A downloaded video, then a video played straight from Instagram: both use the player.
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.5) { [weak self] in
                self?.delegate?.dismissPostDetailForSnapshot(model: model)
            }
            if let video = model.manifest?.posts.values.first(where: { $0.post.isVideo && !$0.post.isCarousel && !$0.files.isEmpty }),
               let folder = model.manifest?.collections.first(where: { $0.allPostIDs.contains(video.id) }) {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay + 1.2) {
                    model.selection = folder.id
                    model.openPost = OpenPost(postID: video.id, collectionID: folder.id)
                }
                delay += 4.0
                snapshot("6b-video", after: delay)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.5) { model.openPost = nil }
                DispatchQueue.main.asyncAfter(deadline: .now() + delay + 1.2) {
                    model.openRemote = RemoteOpen(collectionID: folder.id, posts: [RemotePost(post: video.post, rawJSON: Data())], index: 0)
                }
                delay += 4.0
                snapshot("6c-remote-video", after: delay)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.5) { model.openRemote = nil }
                delay += 0.8
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.5) { [weak self] in
                self?.delegate?.showSettings(nil)
            }
            delay += 2.0
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.delegate?.saveSnapshot(of: self?.delegate?.settingsWindow, named: "7-settings")
                self?.delegate?.settingsWindow?.orderOut(nil)
                model.selection = RemoteCollection.othersID
                model.showFolderChooser = true
            }
            delay += 2.0
            snapshot("8-folders", after: delay)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.6) { model.showFolderChooser = false }
            delay += 1.0
            // The Refresh button: reads the folders again and downloads nothing.
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.4) { model.refresh() }
            delay += 3.0
            snapshot("9-refreshed", after: delay)
        }
        if exitWhenDone {
            // AppKit ignores terminate while a sheet is open on the main window.
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 1.0) {
                model.showFolderChooser = false
                model.openPost = nil
                model.openRemote = nil
                NSApp.terminate(nil)
            }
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

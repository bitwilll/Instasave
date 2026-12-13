import AppKit
import Combine
import SaveboxCore

/// Settings, stored in user defaults.
@MainActor
final class Preferences: ObservableObject {
    private let defaults = UserDefaults.standard
    private let folderOverride: URL?

    @Published var backupFolder: URL { didSet { if folderOverride == nil { defaults.set(backupFolder.path, forKey: "backupFolder") } } }
    @Published var includeVideos: Bool { didSet { defaults.set(includeVideos, forKey: "includeVideos") } }
    @Published var saveMetadata: Bool { didSet { defaults.set(saveMetadata, forKey: "saveMetadata") } }
    @Published var exportGallery: Bool { didSet { defaults.set(exportGallery, forKey: "exportGallery") } }
    @Published var gentlePace: Bool { didSet { defaults.set(gentlePace, forKey: "gentlePace") } }
    @Published var concurrentDownloads: Int { didSet { defaults.set(concurrentDownloads, forKey: "concurrentDownloads") } }

    init(folderOverride: URL?) {
        self.folderOverride = folderOverride
        defaults.register(defaults: [
            "includeVideos": true, "saveMetadata": true, "exportGallery": true,
            "gentlePace": false, "concurrentDownloads": 3,
        ])
        if let folderOverride {
            backupFolder = folderOverride
        } else if let path = defaults.string(forKey: "backupFolder"), !path.isEmpty {
            backupFolder = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            backupFolder = Self.defaultFolder
        }
        includeVideos = defaults.bool(forKey: "includeVideos")
        saveMetadata = defaults.bool(forKey: "saveMetadata")
        exportGallery = defaults.bool(forKey: "exportGallery")
        gentlePace = defaults.bool(forKey: "gentlePace")
        concurrentDownloads = min(6, max(1, defaults.integer(forKey: "concurrentDownloads")))
    }

    static var defaultFolder: URL {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Pictures")
        return pictures.appendingPathComponent("Savebox", isDirectory: true)
    }

    func backupOptions(selected: Set<String>? = nil, mode: BackupOptions.Mode = .incremental) -> BackupOptions {
        var options = BackupOptions()
        options.mode = mode
        options.includeVideos = includeVideos
        options.saveMetadata = saveMetadata
        options.exportGallery = exportGallery
        options.concurrentDownloads = concurrentDownloads
        options.selectedCollectionIDs = selected
        return options
    }
}

struct AppAlert: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var message: String
    var offersLogin = false
}

@MainActor
final class AppModel: ObservableObject {
    let log: Log
    let session: WebSession
    let preferences: Preferences
    let automation: Automation
    let environment: InstagramEnvironment

    private let api: InstagramAPI
    private let store: LibraryStore
    private let engine: BackupEngine
    private let counter = ByteCounter()

    @Published private(set) var account: Account?
    @Published private(set) var manifest: LibraryManifest?
    @Published private(set) var libraryRoot: URL?
    @Published private(set) var progress: BackupProgress?
    @Published private(set) var isBackingUp = false
    @Published private(set) var isStopping = false
    @Published private(set) var lastSummary: BackupSummary?
    @Published var alert: AppAlert?
    @Published var showLogin = false
    @Published var selection: String? = RemoteCollection.allPostsID
    @Published var openPost: OpenPost?

    private var backupTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var refreshScheduled = false
    private var activity: NSObjectProtocol?

    init(automation: Automation) {
        self.automation = automation
        let log = Log(fileURL: automation.isTesting ? automation.logFile : Log.defaultFileURL())
        self.log = log
        self.environment = automation.environment
        self.preferences = Preferences(folderOverride: automation.backupFolder)
        self.session = WebSession(environment: automation.environment, persistent: !automation.isTesting, log: log)
        let pacing: Pacing = automation.pacing ?? (preferences.gentlePace ? .gentle : .normal)
        self.api = InstagramAPI(transport: WebViewTransport(session: session), pacing: pacing, log: log)
        self.store = LibraryStore(log: log)
        let downloader = URLSessionMediaDownloader(
            userAgent: session.userAgent,
            referer: automation.environment.isProduction ? "https://www.instagram.com/" : nil,
            counter: counter
        )
        self.engine = BackupEngine(service: api, store: store, downloader: downloader, counter: counter, log: log)

        session.$state
            .removeDuplicates()
            .sink { [weak self] state in self?.sessionChanged(state) }
            .store(in: &cancellables)
        preferences.$gentlePace
            .dropFirst()
            .sink { [weak self] gentle in
                guard let self, self.automation.pacing == nil else { return }
                Task { await self.api.setPacing(gentle ? .gentle : .normal) }
            }
            .store(in: &cancellables)
    }

    func start() {
        Task { await session.start() }
    }

    var isSignedIn: Bool {
        if case .signedIn = session.state { return true }
        return false
    }

    // MARK: Session

    private func sessionChanged(_ state: SessionState) {
        switch state {
        case .signedIn(let userID):
            showLogin = false
            Task { await loadAccount(userID: userID) }
        case .signedOut:
            if isBackingUp { stopBackup() }
            account = nil
            manifest = nil
            libraryRoot = nil
            if automation.autoLogin {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
                    if self?.session.state == .signedOut { self?.showLogin = true }
                }
            }
        case .checking:
            break
        }
    }

    private func loadAccount(userID: String) async {
        if account?.id != userID, let cached = cachedAccount(), cached.id == userID {
            account = cached
            await openLibrary(for: cached)
        }
        do {
            let fresh = try await api.account(userID: userID)
            guard session.state == .signedIn(userID: userID) else { return }
            account = fresh
            saveCachedAccount(fresh)
            await openLibrary(for: fresh)
            log.info("Signed in as @\(fresh.username).")
            if automation.autoRun, !isBackingUp { startBackup() }
        } catch {
            handle(error, duringBackup: false)
            if account == nil, session.state == .signedIn(userID: userID) {
                account = Account(id: userID, username: "instagram-\(userID)")
            }
        }
    }

    func logIn() {
        session.loginURL = environment.url(path: environment.loginPath)
        showLogin = true
    }

    func logOut() {
        stopBackup()
        Task {
            await backupTask?.value
            await session.signOut()
        }
    }

    // MARK: Library

    private func openLibrary(for account: Account) async {
        do {
            manifest = try await store.open(account: account, backupRoot: preferences.backupFolder)
            libraryRoot = await store.rootURL
        } catch {
            log.error("Could not open the backup folder: \(error.localizedDescription)")
            alert = AppAlert(title: "Can't use the backup folder", message: "\(error.localizedDescription) Choose another folder in Settings.")
        }
    }

    func backupFolderChanged() {
        guard !isBackingUp, let account else { return }
        Task { await openLibrary(for: account) }
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            Task { self.manifest = await self.store.snapshot() }
        }
    }

    // MARK: Backup

    func startBackup(mode: BackupOptions.Mode = .incremental) {
        guard !isBackingUp else { return }
        guard case .signedIn(let userID) = session.state else {
            logIn()
            return
        }
        isBackingUp = true
        isStopping = false
        progress = BackupProgress()
        lastSummary = nil
        alert = nil
        let options = preferences.backupOptions(mode: mode)
        let folder = preferences.backupFolder
        automation.backupStarted()
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Backing up saved Instagram posts"
        )
        backupTask = Task { [weak self] in
            guard let self else { return }
            do {
                let account: Account
                if let current = self.account, current.id == userID, !current.username.hasPrefix("instagram-") {
                    account = current
                } else {
                    account = try await self.api.account(userID: userID)
                    self.account = account
                    self.saveCachedAccount(account)
                }
                let summary = try await self.engine.run(account: account, backupRoot: folder, options: options) { [weak self] event in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self?.receive(event) }
                    }
                }
                self.lastSummary = summary
                if !summary.cancelled, summary.postsFailed > 0 {
                    self.alert = AppAlert(
                        title: "Some posts could not be downloaded",
                        message: "\(summary.postsFailed) post(s) failed. Back up again later to retry them; everything else is saved."
                    )
                }
            } catch {
                self.handle(error, duringBackup: true)
            }
            self.manifest = await self.store.snapshot()
            self.libraryRoot = await self.store.rootURL
            self.isBackingUp = false
            self.isStopping = false
            if let activity = self.activity {
                ProcessInfo.processInfo.endActivity(activity)
                self.activity = nil
            }
            if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
            self.automation.backupFinished(model: self)
        }
    }

    func stopBackup() {
        guard isBackingUp else { return }
        isStopping = true
        backupTask?.cancel()
    }

    /// Waits for a running backup to wind down (used when quitting).
    func finishBackupForQuit() async {
        stopBackup()
        await backupTask?.value
    }

    private func receive(_ event: BackupEvent) {
        switch event {
        case .progress(let value):
            progress = value
        case .collections, .post:
            scheduleRefresh()
        }
    }

    private func handle(_ error: Error, duringBackup: Bool) {
        if error is CancellationError { return }
        log.error(error.localizedDescription)
        switch error {
        case InstagramError.notLoggedIn:
            alert = AppAlert(
                title: "Please log in again",
                message: "Instagram ended the session. Log in again and the backup will carry on where it stopped.",
                offersLogin: true
            )
            Task { await session.invalidateSession() }
        case InstagramError.challengeRequired:
            alert = AppAlert(
                title: "Instagram wants to confirm it's you",
                message: "Open Instagram, follow its steps, then back up again. Nothing already saved is lost.",
                offersLogin: true
            )
            if !WebSession.isChallengeURL(session.loginURL.absoluteString) {
                session.loginURL = environment.url(path: "/")
            }
        case InstagramError.rateLimited:
            alert = AppAlert(
                title: "Instagram asked Savebox to slow down",
                message: "Everything downloaded so far is saved. Wait an hour or so and back up again. Turning on “Gentle pace” in Settings helps with large collections."
            )
        case BackupError.diskFull:
            alert = AppAlert(title: "The disk is full", message: BackupError.diskFull.localizedDescription)
        default:
            alert = AppAlert(
                title: duringBackup ? "The backup stopped" : "Couldn't reach Instagram",
                message: error.localizedDescription + (duringBackup ? " Back up again to continue where it left off." : "")
            )
        }
    }

    // MARK: Files

    func revealLibrary() {
        guard let url = libraryRoot ?? Optional(preferences.backupFolder) else { return }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func revealCollection(_ record: CollectionRecord) {
        guard let root = libraryRoot else { return }
        let url = root.appendingPathComponent(record.folderName, isDirectory: true)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            revealLibrary()
        }
    }

    var galleryURL: URL? {
        guard let root = libraryRoot else { return nil }
        let url = root.appendingPathComponent(LibraryNaming.galleryFile)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func openGallery() {
        guard let url = galleryURL else { return }
        NSWorkspace.shared.open(url)
    }

    func fileURL(for record: PostRecord, in collection: CollectionRecord, index: Int = 0) -> URL? {
        guard let root = libraryRoot, record.files.indices.contains(index) else { return nil }
        return LibraryStore.fileURL(root: root, collection: collection, file: record.files[index])
    }

    // MARK: Cached account

    private func cachedAccount() -> Account? {
        guard let data = UserDefaults.standard.data(forKey: "lastAccount") else { return nil }
        return try? JSONDecoder().decode(Account.self, from: data)
    }

    private func saveCachedAccount(_ account: Account) {
        guard !automation.isTesting, let data = try? JSONEncoder().encode(account) else { return }
        UserDefaults.standard.set(data, forKey: "lastAccount")
    }
}

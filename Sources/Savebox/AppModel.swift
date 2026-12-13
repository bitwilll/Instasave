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
            "gentlePace": false, "concurrentDownloads": 6,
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
        concurrentDownloads = min(8, max(1, defaults.integer(forKey: "concurrentDownloads")))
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

    let api: InstagramAPI
    /// For viewing folders without downloading: a quicker, human-like pace.
    let browseAPI: InstagramAPI
    let store: LibraryStore
    let engine: BackupEngine
    private let counter = ByteCounter()

    @Published private(set) var account: Account?
    @Published private(set) var manifest: LibraryManifest? { didSet { recountFolders() } }
    /// Posts on the Mac per folder, worked out once per change instead of by every sidebar row.
    @Published private(set) var folderCounts: [String: Int] = [:]
    @Published private(set) var downloadedTotals: (posts: Int, bytes: Int64) = (0, 0)
    /// The sidebar's Failed to Download entry (not a folder on disk).
    static let failedSelection = "SAVEBOX_FAILED"
    /// Posts whose download failed, or that are gone on Instagram: most recent failure first.
    @Published private(set) var failedPostIDs: [String] = []
    /// Of those, the ones worth trying again (not reported gone by Instagram).
    @Published private(set) var retryablePostIDs: [String] = []
    /// A retry of failed posts is running (it shows like an update).
    @Published private(set) var isRetrying = false
    /// Something was asked for too late to join the sync that was running: sync again after it.
    private var syncAgainWhenDone = false
    /// The collection list read at sign-in, reused by an update that starts soon after.
    private var recentCollections: (list: CollectionList, at: Date)?
    /// Folders viewed straight from Instagram, without downloading (in memory only).
    @Published var browse: [String: BrowseState] = [:]
    @Published var openRemote: RemoteOpen?
    /// Archive days by month, read when the Story Archive is viewed.
    var archiveDays: [String: [StoryDay]] = [:]
    @Published var storiesLoading: Set<String> = []
    /// Why a story section could not be read, by section id.
    @Published var storyProblems: [String: String] = [:]
    @Published var savingPosts: Set<String> = []
    @Published private(set) var libraryRoot: URL?
    @Published private(set) var progress: BackupProgress?
    @Published private(set) var isBackingUp = false
    @Published private(set) var isStopping = false
    @Published private(set) var lastSummary: BackupSummary?
    @Published var alert: AppAlert?
    @Published var showLogin = false
    @Published var selection: String? = RemoteCollection.allPostsID
    @Published var openPost: OpenPost?
    /// The sheet for choosing which folders to keep on the Mac.
    @Published var showFolderChooser = false
    /// Sorting downloads into folders: (posts checked, posts in total) while it runs.
    @Published private(set) var sorting: (done: Int, total: Int)?
    @Published private(set) var lastSortMessage: String?
    @Published private(set) var refreshingCollections = false
    /// When the Refresh button last brought the folder numbers up to date.
    @Published private(set) var refreshedAt: Date?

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
        self.browseAPI = InstagramAPI(transport: WebViewTransport(session: session), pacing: automation.pacing ?? Pacing(minInterval: 0.6, maxInterval: 1.2), log: log)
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
            var fresh = try await api.account(userID: userID)
            guard session.state == .signedIn(userID: userID) else { return }
            // When Instagram's account details can't be read right now, the lookup falls back to
            // a made-up name; keep the real one known from before.
            if fresh.username == "instagram-\(userID)", let known = account ?? cachedAccount(), known.id == userID,
               known.username != fresh.username {
                log.info("Instagram's account details were not available just now; keeping @\(known.username).")
                fresh = known
            }
            account = fresh
            saveCachedAccount(fresh)
            await openLibrary(for: fresh)
            log.info("Signed in as @\(fresh.username).")
            refreshCollections()
            if automation.autoRun, !isBackingUp {
                if automation.retryFailed {
                    retryFailed()
                } else if let names = automation.keepOffline {
                    // As if these were ticked in the folder chooser.
                    let list = try await api.collections()
                    try await store.syncCollections(list.collections, authoritative: list.isComplete)
                    manifest = await store.snapshot()
                    let ids = (manifest?.collections ?? []).filter { names.contains($0.name) }.map(\.id)
                        + (names.contains(LibraryNaming.unsortedName) ? [RemoteCollection.othersID] : [])
                    keepOffline(Set(ids), startNow: true)
                } else {
                    startBackup()
                }
            }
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
            await store.ensureStorySections()
            await sortRecordedPosts()
            await importLoggedFailures(for: account)
        } catch {
            log.error("Could not open the backup folder: \(error.localizedDescription)")
            alert = AppAlert(title: "Can't use the backup folder", message: "\(error.localizedDescription) Choose another folder in Settings.")
        }
    }

    // MARK: Offline folders

    private func recountFolders() {
        guard let manifest else {
            folderCounts = [:]
            downloadedTotals = (0, 0)
            failedPostIDs = []
            retryablePostIDs = []
            return
        }
        var counts: [String: Int] = [:]
        for record in manifest.collections {
            counts[record.id] = record.allPostIDs.reduce(0) { $0 + ((manifest.posts[$1]?.files.isEmpty == false) ? 1 : 0) }
        }
        // A story section counts the stories in its folders.
        counts[RemoteCollection.highlightsID] = manifest.collections.filter { $0.kind == .highlight }.reduce(0) { $0 + (counts[$1.id] ?? 0) }
        counts[RemoteCollection.storyArchiveID] = manifest.collections.filter { $0.kind == .storyMonth }.reduce(0) { $0 + (counts[$1.id] ?? 0) }
        var posts = 0
        var bytes: Int64 = 0
        var failed: [PostRecord] = []
        for record in manifest.posts.values {
            if record.failedToDownload { failed.append(record) }
            guard !record.files.isEmpty else { continue }
            posts += 1
            bytes += record.byteCount
        }
        failed.sort { ($0.downloadFailure?.at ?? $0.firstSeenAt, $0.id) > ($1.downloadFailure?.at ?? $1.firstSeenAt, $1.id) }
        folderCounts = counts
        downloadedTotals = (posts, bytes)
        failedPostIDs = failed.map(\.id)
        retryablePostIDs = failed.filter { $0.unavailableReason == nil }.map(\.id)
        if !savingPosts.isEmpty, isBackingUp {
            // Single posts added to a running sync: done once their files are here, or they failed.
            let finished = savingPosts.filter { manifest.posts[$0]?.files.isEmpty == false || manifest.posts[$0]?.failedToDownload == true }
            if !finished.isEmpty { savingPosts.subtract(finished) }
        }
    }

    /// The folders a post is in, for showing where a failed post belongs.
    func folderNames(of postID: String) -> [String] {
        (manifest?.collections ?? [])
            .filter { $0.kind != .allPosts && $0.allPostIDs.contains(postID) }
            .map(\.name)
    }

    // MARK: Refresh

    /// Reads the folder list, the counts and whatever is on screen from Instagram again. Nothing
    /// is downloaded.
    func refresh() {
        guard isSignedIn else {
            logIn()
            return
        }
        // Works during a sync too: the numbers are read again while the sync carries on.
        if !isBackingUp {
            recentCollections = nil
            lastSummary = nil
            lastSortMessage = nil
        }
        refreshCollections(announce: true)
        guard let id = selection, let record = manifest?.collection(id) else { return }
        switch record.kind {
        case .highlights, .storyArchive:
            loadStories(record.kind)
        default:
            if browse[id] != nil { reloadBrowse(record) }
        }
    }

    // MARK: Failed downloads

    /// Once per account: failures from before Savebox recorded them are taken from its own log
    /// (the warnings name the file and the reason), so they show under Failed to Download.
    private func importLoggedFailures(for account: Account) async {
        let key = "failuresImported-\(account.id)"
        guard !automation.isTesting, !UserDefaults.standard.bool(forKey: key), let url = log.logFileURL else { return }
        UserDefaults.standard.set(true, forKey: key)
        let entries = await Task.detached(priority: .utility) { Self.loggedFailures(in: url) }.value
        guard !entries.isEmpty else { return }
        let adopted = await store.adoptFailures(entries)
        guard adopted > 0 else { return }
        try? await store.flush()
        manifest = await store.snapshot()
        log.info("\(adopted) post(s) that failed in earlier updates are now listed under Failed to Download.")
    }

    nonisolated static func loggedFailures(in url: URL) -> [(baseName: String, reason: String, at: Date)] {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue,
              size < 200_000_000, let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let marker = "Could not download "
        let stamps = ISO8601DateFormatter()
        var entries: [(baseName: String, reason: String, at: Date)] = []
        for line in text.split(separator: "\n") where line.contains(marker) {
            guard let start = line.range(of: marker)?.upperBound,
                  let colon = line[start...].range(of: ": ") else { continue }
            let name = String(line[start..<colon.lowerBound])
            let detail = String(line[colon.upperBound...])
            let date = line.split(separator: " ").first.flatMap { stamps.date(from: String($0)) } ?? Date()
            let reason: String
            if detail.contains("no longer valid") {
                reason = "Instagram's download link didn't work, even after asking for a fresh one."
            } else if detail.contains("App Transport Security") {
                reason = "Instagram gave a link that wasn't secure. Savebox now fixes such links, so trying again should work."
            } else if detail.contains("enough space") {
                reason = "The disk was full."
            } else {
                reason = detail
            }
            entries.append((name, reason, date))
        }
        return entries
    }

    /// Tries failed posts again: all of them, or the ones given. Only their missing files are
    /// downloaded.
    func retryFailed(_ ids: [String]? = nil) {
        guard sorting == nil else { return }
        guard case .signedIn = session.state else {
            logIn()
            return
        }
        let wanted = ids ?? failedPostIDs
        guard !wanted.isEmpty else { return }
        if isBackingUp {
            // A sync is running: these posts join it.
            Task {
                if await engine.add(retrying: wanted) {
                    log.info("Added \(wanted.count) failed post(s) to the running sync.")
                } else if !isBackingUp {
                    retryFailed(wanted)
                }
            }
            return
        }
        let options = preferences.backupOptions()
        isRetrying = true
        runEngine { [engine, preferences] account, onEvent in
            try await engine.retry(postIDs: wanted, account: account, backupRoot: preferences.backupFolder, options: options, onEvent: onEvent)
        } finished: { [weak self] summary in
            guard let self else { return }
            var parts: [String] = []
            if summary.postsBackedUp > 0 { parts.append("\(summary.postsBackedUp) downloaded") }
            if summary.postsFailed > 0 { parts.append("\(summary.postsFailed) failed again") }
            if summary.postsUnavailable > 0 { parts.append("\(summary.postsUnavailable) no longer on Instagram") }
            self.lastSortMessage = summary.cancelled
                ? "Retry stopped."
                : "Tried \(wanted.count) post\(wanted.count == 1 ? "" : "s") again: " + (parts.isEmpty ? "nothing changed" : parts.joined(separator: ", ")) + "."
            self.lastSummary = nil
        }
    }

    /// Folders the person keeps on the Mac.
    var keptCollectionIDs: Set<String> {
        Set(manifest?.collections.filter { $0.keepOffline == true }.map(\.id) ?? [])
    }

    /// Reads the list of collections (and how many posts each holds) from Instagram, without
    /// listing or downloading posts, so folders can be chosen before anything is downloaded.
    ///
    /// With `announce` (the Refresh button) it also runs during a sync, and every folder's numbers
    /// in the sidebar and the folder header are brought up to date: how many posts Instagram
    /// holds, and how many of them are on this Mac.
    func refreshCollections(announce: Bool = false) {
        guard isSignedIn, libraryRoot != nil, !refreshingCollections, announce || !isBackingUp else { return }
        refreshingCollections = true
        Task {
            defer { refreshingCollections = false }
            do {
                // The button answers quickly, at the pace used for viewing.
                let list = try await (announce ? browseAPI : api).collections()
                if !isBackingUp { recentCollections = (list, Date()) }
                guard announce || !isBackingUp else { return }
                let before = Dictionary((manifest?.collections ?? []).map { ($0.id, $0.remoteCount) }, uniquingKeysWith: { first, _ in first })
                try await store.syncCollections(list.collections, authoritative: list.isComplete)
                if isBackingUp {
                    // The sync files posts into folders itself; only the numbers are taken over.
                    manifest = await store.snapshot()
                } else {
                    await sortRecordedPosts()
                }
                guard announce else { return }
                let folders = list.collections.filter { $0.kind == .named }.count
                let changed = (manifest?.collections ?? []).filter { before[$0.id] != .some($0.remoteCount) }.count
                refreshedAt = Date()
                log.info("Refreshed the folder counts from Instagram: \(folders) collection(s), \(changed) changed\(isBackingUp ? ", during the sync" : "").")
                guard list.isComplete else {
                    lastSortMessage = "Instagram didn't return the folder list just now. The numbers on this Mac are up to date; try Refresh again in a moment."
                    return
                }
                lastSortMessage = "Refreshed from Instagram: \(folders) collection\(folders == 1 ? "" : "s")"
                    + (changed == 0 ? ", no numbers changed" : ", \(changed) with new numbers")
                    + ". Nothing was downloaded."
            } catch {
                log.warning("Could not read your collections from Instagram: \(error.localizedDescription)")
                if announce {
                    lastSortMessage = nil
                    if !isBackingUp { handle(error, duringBackup: false) }
                }
            }
        }
    }

    /// Works out, from the labels already recorded, which posts belong to which collection and which
    /// are Unsorted, so the sidebar shows them right away. Nothing is downloaded or copied here;
    /// "Sort Downloads into Folders" (and every update) puts the files into the folders on disk.
    private func sortRecordedPosts() async {
        guard !isBackingUp else { return }
        let changed = await store.sortIntoFolders()
        manifest = await store.snapshot()
        if !changed.isEmpty {
            try? await store.flush()
            let unsorted = manifest?.collection(RemoteCollection.othersID)?.postIDs.count ?? 0
            log.info("Grouped \(changed.count) recorded post(s) by collection: \(unsorted) are Unsorted, the rest are in collections.")
        }
    }

    func chooseFolders() {
        refreshCollections()
        showFolderChooser = true
    }

    /// Keeps exactly `chosen` on the Mac; with `startNow`, downloads them straight away.
    func keepOffline(_ chosen: Set<String>, startNow: Bool) {
        let before = keptCollectionIDs
        Task {
            if chosen.contains(RemoteCollection.othersID) {
                await store.setKeepOffline(collectionID: RemoteCollection.othersID, true)
            }
            for record in await store.snapshot()?.collections ?? [] {
                await store.setKeepOffline(collectionID: record.id, chosen.contains(record.id))
            }
            try? await store.flush()
            manifest = await store.snapshot()
            log.info("Keeping \(chosen.count) folder(s) offline.")
            guard startNow, !chosen.isEmpty else { return }
            if isBackingUp {
                // A sync is running: the new folders join it and download alongside the others.
                await addToRunningSync(chosen.subtracting(before))
            } else {
                startBackup()
            }
        }
    }

    /// Adds folders to the sync that is running. If it is a retry, or the sync is already
    /// finishing, another sync starts as soon as it is done.
    private func addToRunningSync(_ ids: Set<String>) async {
        guard !ids.isEmpty else { return }
        if !isRetrying, await engine.add(collectionIDs: ids) {
            let names = (manifest?.collections ?? []).filter { ids.contains($0.id) }.map(\.name)
            log.info("Added \(names.count) folder(s) to the running sync.")
        } else if isBackingUp {
            syncAgainWhenDone = true
        } else {
            startBackup()
        }
    }

    func setKeepOffline(_ record: CollectionRecord, _ keep: Bool, startNow: Bool = false) {
        var chosen = keptCollectionIDs
        if keep { chosen.insert(record.id) } else { chosen.remove(record.id) }
        keepOffline(chosen, startNow: startNow && keep)
    }

    /// Files every downloaded post into its folders (its collections, or Unsorted), offline.
    func sortDownloadsIntoFolders() {
        guard !isBackingUp, sorting == nil, manifest != nil else { return }
        sorting = (0, 0)
        lastSortMessage = nil
        let includeVideos = preferences.includeVideos
        Task {
            let result = await store.placeAllDownloads(includeVideos: includeVideos) { done, total in
                DispatchQueue.main.async { MainActor.assumeIsolated { self.sorting = (done, total) } }
            }
            try? await store.flush()
            manifest = await store.snapshot()
            sorting = nil
            lastSortMessage = result.files == 0
                ? "Folders are already sorted."
                : "Sorted \(result.posts.formatted()) posts into their folders (\(result.files.formatted()) copies, which take no extra space)."
            log.info(lastSortMessage ?? "")
        }
    }

    func backupFolderChanged() {
        guard !isBackingUp, let account else { return }
        Task { await openLibrary(for: account) }
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        // Large libraries make each refresh costly; during a backup a slower pace is plenty.
        DispatchQueue.main.asyncAfter(deadline: .now() + (isBackingUp ? 4 : 1.2)) { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            Task { self.manifest = await self.store.snapshot() }
        }
    }

    // MARK: Backup

    func startBackup(mode: BackupOptions.Mode = .incremental) {
        guard !isBackingUp, sorting == nil else { return }
        guard case .signedIn = session.state else {
            logIn()
            return
        }
        // Only folders the person chose are downloaded.
        let kept = keptCollectionIDs
        if kept.isEmpty, !automation.autoRun {
            chooseFolders()
            return
        }
        var options = preferences.backupOptions(mode: mode)
        if !kept.isEmpty {
            options.selectedCollectionIDs = kept
            options.downloadCollections = kept
        }
        if let recent = recentCollections, Date().timeIntervalSince(recent.at) < 15 * 60 {
            options.knownCollections = recent.list
        }
        recentCollections = nil
        let folder = preferences.backupFolder
        runEngine { [engine] account, onEvent in
            try await engine.run(account: account, backupRoot: folder, options: options, onEvent: onEvent)
        } finished: { [weak self] summary in
            guard let self else { return }
            self.lastSummary = summary
            if !summary.notes.isEmpty {
                self.alert = AppAlert(title: "Some stories could not be read", message: summary.notes.joined(separator: "\n"))
            } else if !summary.cancelled, summary.postsFailed > 0 {
                self.alert = AppAlert(
                    title: "Some posts could not be downloaded",
                    message: "\(summary.postsFailed) post\(summary.postsFailed == 1 ? "" : "s") failed. They are listed under Failed to Download in the sidebar, with the reason, and can be tried again there. Everything else is saved."
                )
            }
        }
    }

    /// Runs an update or a retry: shows progress, keeps the Mac awake, and tidies up afterwards.
    private func runEngine(
        _ work: @escaping (Account, @escaping @Sendable (BackupEvent) -> Void) async throws -> BackupSummary,
        finished: @escaping (BackupSummary) -> Void
    ) {
        guard case .signedIn(let userID) = session.state else { return }
        isBackingUp = true
        isStopping = false
        progress = BackupProgress()
        lastSummary = nil
        alert = nil
        lastSortMessage = nil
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
                let summary = try await work(account) { [weak self] event in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self?.receive(event) }
                    }
                }
                finished(summary)
            } catch {
                self.handle(error, duringBackup: true)
            }
            self.manifest = await self.store.snapshot()
            self.libraryRoot = await self.store.rootURL
            let stopped = self.isStopping
            self.isBackingUp = false
            self.isRetrying = false
            self.isStopping = false
            self.savingPosts = []
            if let activity = self.activity {
                ProcessInfo.processInfo.endActivity(activity)
                self.activity = nil
            }
            if self.syncAgainWhenDone, !stopped, self.isSignedIn {
                // A folder was chosen too late to join this run: carry straight on with it.
                self.syncAgainWhenDone = false
                self.startBackup()
                return
            }
            self.syncAgainWhenDone = false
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
        case .storageWarning(let estimate):
            guard alert == nil else { return }
            let size = { (bytes: Int64) in ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
            alert = AppAlert(
                title: "The whole backup won't fit on this disk",
                message: "Instagram reports \(estimate.savedPosts.formatted()) saved posts. At about \(size(estimate.bytesPerPost)) per post, the rest needs about \(size(estimate.bytesNeeded)), and the backup disk has \(size(estimate.bytesAvailable)) free. Savebox keeps going and stops when \(size(estimate.reserve)) are left.\n\nTo back up everything, quit Savebox, move the Savebox folder to an external drive, and choose that folder in Settings; the backup carries on from where it is. Turning off videos in Settings needs far less space."
            )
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
        let file = record.files[index]
        let preferred = LibraryStore.fileURL(root: root, collection: collection, file: file)
        if FileManager.default.fileExists(atPath: preferred.path) { return preferred }
        // Not in this folder on disk yet (before sorting): show the copy in another of its folders.
        for other in manifest?.collections ?? [] where other.id != collection.id {
            let url = LibraryStore.fileURL(root: root, collection: other, file: file)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return preferred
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

// MARK: - Viewing without downloading

/// A folder viewed straight from Instagram. Held in memory only: nothing is written to the backup.
struct BrowseState {
    var posts: [RemotePost] = []
    var cursor: String?
    var loading = false
    var finished = false
    var error: String?
}

/// A post being viewed from Instagram, with its neighbours for the arrows.
struct RemoteOpen: Identifiable {
    let collectionID: String
    let posts: [RemotePost]
    var index: Int
    var id: String { collectionID + "/" + (posts.indices.contains(index) ? posts[index].post.id : "") }
}

extension AppModel {
    /// Loads the next page of a folder from Instagram, for viewing without downloading.
    func browseMore(_ record: CollectionRecord) {
        var state = browse[record.id] ?? BrowseState()
        guard isSignedIn, !state.loading, !state.finished else { return }
        state.loading = true
        state.error = nil
        browse[record.id] = state
        let cursor = state.cursor
        Task {
            do {
                let page = try await browsePage(record, cursor: cursor)
                var current = browse[record.id] ?? BrowseState()
                let known = Set(current.posts.map(\.post.id))
                current.posts += page.posts.filter { !known.contains($0.post.id) }
                current.cursor = page.next
                current.finished = page.next == nil
                current.loading = false
                browse[record.id] = current
                // Unsorted is picked out of All Posts pages: keep reading until a screenful shows.
                if record.kind == .others, current.posts.count < 24, !current.finished { browseMore(record) }
            } catch {
                browse[record.id]?.loading = false
                browse[record.id]?.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                log.warning("Could not show \(record.name) from Instagram: \(error.localizedDescription)")
            }
        }
    }

    func reloadBrowse(_ record: CollectionRecord) {
        browse[record.id] = nil
        browseMore(record)
    }

    private func browsePage(_ record: CollectionRecord, cursor: String?) async throws -> (posts: [RemotePost], next: String?) {
        switch record.kind {
        case .allPosts, .named:
            let page = try await browseAPI.posts(in: RemoteCollection(id: record.id, name: record.name, kind: record.kind), cursor: cursor)
            return (page.posts, page.nextCursor)
        case .others:
            let page = try await browseAPI.posts(in: .allPosts, cursor: cursor)
            let named = Set(manifest?.collections.filter { $0.kind == .named }.map(\.id) ?? [])
            let unsorted = page.posts.filter { ($0.post.savedCollectionIDs ?? []).allSatisfy { !named.contains($0) } }
            return (unsorted, page.nextCursor)
        case .highlight:
            let items = try await browseAPI.storyItems(reelIDs: [record.id])
            return (items[record.id] ?? [], nil)
        case .storyMonth:
            if archiveDays[record.id] == nil { try await readArchiveDays() }
            let days = archiveDays[record.id] ?? []
            let start = Int(cursor ?? "0") ?? 0
            let batch = Array(days.dropFirst(start).prefix(5))
            guard !batch.isEmpty else { return ([], nil) }
            let items = try await browseAPI.storyItems(reelIDs: batch.map(\.id))
            let end = start + batch.count
            return (batch.flatMap { items[$0.id] ?? [] }, end < days.count ? String(end) : nil)
        case .highlights, .storyArchive:
            return ([], nil)
        }
    }

    /// Reads the list of highlights, or the archive's days, so their folders appear. Nothing is
    /// downloaded.
    func loadStories(_ kind: CollectionKind) {
        let key = kind == .highlights ? RemoteCollection.highlightsID : RemoteCollection.storyArchiveID
        guard isSignedIn, let account, !storiesLoading.contains(key) else { return }
        storiesLoading.insert(key)
        storyProblems[key] = nil
        Task {
            defer { storiesLoading.remove(key) }
            do {
                if kind == .highlights {
                    let tray = try await browseAPI.highlights(userID: account.id)
                    try await store.syncHighlights(tray)
                    if tray.isEmpty { storyProblems[key] = "Instagram shows no highlights for this account." }
                } else {
                    try await readArchiveDays()
                    if archiveDays.isEmpty { storyProblems[key] = "Instagram shows no archived stories for this account." }
                }
                try? await store.flush()
                manifest = await store.snapshot()
            } catch {
                let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                storyProblems[key] = "Instagram didn't return this (\(reason))."
                log.warning("Could not read \(kind == .highlights ? "highlights" : "the story archive"): \(reason)")
            }
        }
    }

    private func readArchiveDays() async throws {
        var days: [StoryDay] = []
        var cursor: String?
        var pages = 0
        repeat {
            let page = try await browseAPI.storyArchiveDays(cursor: cursor)
            days += page.days
            cursor = page.nextCursor
            pages += 1
        } while cursor != nil && pages < 1000
        archiveDays = try await store.syncArchiveMonths(days)
        manifest = await store.snapshot()
    }

    /// Downloads just these posts (ones being viewed) into the folder.
    func save(_ posts: [RemotePost], into record: CollectionRecord) {
        guard let account, !posts.isEmpty else { return }
        let ids = Set(posts.map(\.post.id))
        if isBackingUp {
            // A sync is running: these posts join it and download alongside it.
            savingPosts.formUnion(ids)
            Task {
                if await engine.add(posts: posts, into: record.id) {
                    manifest = await store.snapshot()
                } else {
                    savingPosts.subtract(ids)
                    if !isBackingUp { save(posts, into: record) }
                }
            }
            return
        }
        savingPosts.formUnion(ids)
        let options = preferences.backupOptions()
        let folder = preferences.backupFolder
        Task {
            defer { savingPosts.subtract(ids) }
            do {
                let summary = try await engine.save(posts, into: record.id, account: account, backupRoot: folder, options: options)
                manifest = await store.snapshot()
                lastSortMessage = "Downloaded \(summary.postsBackedUp) post\(summary.postsBackedUp == 1 ? "" : "s") into \(record.name)."
            } catch {
                handle(error, duringBackup: false)
            }
        }
    }
}

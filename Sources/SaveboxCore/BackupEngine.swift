import Foundation

public struct BackupOptions: Sendable, Equatable {
    public enum Mode: String, Sendable, Codable {
        /// Stop listing a collection once it reaches posts that are already backed up.
        case incremental
        /// Walk every collection to the end and verify every file on disk.
        case full
    }

    public var mode: Mode = .incremental
    public var includeVideos = true
    public var saveMetadata = true
    public var exportGallery = true
    public var concurrentDownloads = 6
    /// Collections to list. nil lists every collection. Unsorted (`RemoteCollection.othersID`)
    /// is found through All Posts, so selecting it lists All Posts.
    public var selectedCollectionIDs: Set<String>?
    /// Collections whose posts are downloaded. nil downloads every post that is listed; otherwise
    /// a post is downloaded only if it is in one of these, and posts already on disk are still
    /// placed into every folder they belong to.
    public var downloadCollections: Set<String>?
    /// Downloads stop while the backup disk has less than this free, so a backup never fills a
    /// disk (above all the startup disk) to the brim.
    public var minimumFreeSpace: Int64 = 10_000_000_000
    /// The collection list, when it was read moments ago (at sign-in), so an update can start
    /// listing right away instead of reading it again.
    public var knownCollections: CollectionList?

    public init() {}
}

public struct BackupProgress: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case preparing
        case listing(collection: String)
        case downloading
        case waiting(until: Date, reason: String)
        case finishing
    }

    public var phase: Phase = .preparing
    public var collectionsTotal = 0
    public var collectionsListed = 0
    /// Distinct posts seen on Instagram during this run.
    public var postsFound = 0
    /// Posts that needed work in this run, and how they went.
    public var postsQueued = 0
    public var postsDone = 0
    public var postsFailed = 0
    public var filesDownloaded = 0
    public var bytesDownloaded: Int64 = 0
    public var bytesPerSecond: Double = 0
    public var activeDownloads: [String] = []
    public var startedAt = Date()

    public init() {}

    public var fractionComplete: Double? {
        guard postsQueued > 0 else { return nil }
        return min(1, Double(postsDone + postsFailed) / Double(postsQueued))
    }
}

public enum BackupEvent: Sendable {
    case progress(BackupProgress)
    case collections([CollectionRecord])
    case post(PostRecord)
    /// The rest of the backup will not fit on the disk; it will stop at the reserve.
    case storageWarning(StorageEstimate)
}

/// How much space the rest of a backup needs, judged from what is on disk so far.
public struct StorageEstimate: Sendable, Equatable {
    /// Saved posts Instagram reports in All Posts.
    public var savedPosts: Int
    /// Posts already on disk.
    public var postsOnDisk: Int
    public var bytesPerPost: Int64
    public var bytesNeeded: Int64
    public var bytesAvailable: Int64
    public var reserve: Int64

    public var fits: Bool { bytesNeeded <= max(0, bytesAvailable - reserve) }
}

public struct BackupSummary: Sendable, Equatable {
    /// Things that did not work but did not stop the update (for example a refused story read).
    public var notes: [String] = []
    public var postsFound = 0
    public var postsBackedUp = 0
    public var postsFailed = 0
    public var postsUnavailable = 0
    public var filesDownloaded = 0
    public var bytesDownloaded: Int64 = 0
    public var duration: TimeInterval = 0
    public var cancelled = false

    public init() {}
}

public enum BackupError: Error, LocalizedError, Equatable {
    case alreadyRunning
    case diskFull

    public var errorDescription: String? {
        switch self {
        case .alreadyRunning: return "A backup is already running."
        case .diskFull: return "Savebox stopped so the backup disk keeps some free space. Choose a backup folder on another drive in Settings, or free up space, then back up again; it carries on where it stopped."
        }
    }
}

/// Lists every saved collection and gets each post's files onto disk.
///
/// Listing and downloading run side by side: pages are listed one at a time at a calm pace while
/// a few workers download what has been found so far. Everything is resumable — a later run skips
/// what is already on disk.
public actor BackupEngine {
    private enum Outcome { case done, unavailable, failed, cancelled }
    /// How many updates try a failing post on their own before leaving it to the person.
    static let automaticAttempts = 3

    private let service: InstagramService
    private let store: LibraryStore
    private let downloader: MediaDownloading
    private let log: Log
    private let sleeper: Sleeper
    private let counter: ByteCounter

    private var running = false
    private var options = BackupOptions()
    private var effectiveMode = BackupOptions.Mode.incremental
    private var progress = BackupProgress()
    private var onEvent: (@Sendable (BackupEvent) -> Void)?
    private var lastEmit = Date.distantPast

    // Work queue of post ids.
    private var queue: [String] = []
    private var queueHead = 0
    private var waiters: [CheckedContinuation<String?, Never>] = []
    private var queueClosed = false

    private var scheduled = Set<String>()         // queued or being processed
    private var changedWhileBusy = Set<String>()  // gained a collection while being processed
    private var finished = Set<String>()          // completed earlier in this run
    private var placementOnly = Set<String>()     // re-queued just to copy into a further folder
    private var refreshFirst = Set<String>()      // recorded URLs are stale: re-read before downloading
    private var seenThisRun = Set<String>()
    private var active: [String: String] = [:]
    /// Why a post's download failed in this run, in plain words.
    private var failureReasons: [String: String] = [:]

    // Folders and posts added while an update runs.
    private var acceptsAdditions = false
    private var additions: [Task<Void, Never>] = []
    /// Collections being listed right now, in the order they started (for the status line).
    private var listingNow: [(id: String, name: String)] = []
    private var listedThisRun = Set<String>()
    /// Posts the person asked for one by one: downloaded whatever folder they are in.
    private var forced = Set<String>()
    private var additionsMade = false
    private var runAccount: Account?
    private var unavailable = 0
    private var bytesInstalled: Int64 = 0
    private var fatal: Error?
    private var counterBase: Int64 = 0
    private var lastTick: (date: Date, bytes: Int64)?
    private var listIsComplete = true
    private var notes: [String] = []
    /// nil until All Posts is listed in this run; then whether it was listed to the end.
    private var allPostsListing: Bool?

    public init(
        service: InstagramService,
        store: LibraryStore,
        downloader: MediaDownloading,
        counter: ByteCounter = ByteCounter(),
        log: Log = Log(),
        sleeper: Sleeper = RealSleeper()
    ) {
        self.service = service
        self.store = store
        self.downloader = downloader
        self.counter = counter
        self.log = log
        self.sleeper = sleeper
    }

    // MARK: Run

    public func run(
        account: Account,
        backupRoot: URL,
        options: BackupOptions,
        onEvent: @escaping @Sendable (BackupEvent) -> Void
    ) async throws -> BackupSummary {
        guard !running else { throw BackupError.alreadyRunning }
        running = true
        defer { running = false; self.onEvent = nil }

        self.options = options
        self.onEvent = onEvent
        progress = BackupProgress()
        queue = []; queueHead = 0; waiters = []; queueClosed = false
        scheduled = []; changedWhileBusy = []; finished = []; placementOnly = []; refreshFirst = []
        seenThisRun = []; active = [:]; unavailable = 0; bytesInstalled = 0; fatal = nil; failureReasons = [:]
        counterBase = counter.value
        lastTick = nil
        listIsComplete = true
        allPostsListing = nil
        notes = []
        acceptsAdditions = false; additions = []; listingNow = []; listedThisRun = []; forced = []; additionsMade = false
        runAccount = account

        let started = Date()
        var failure: Error?
        var cancelled = false
        log.info("Backup started for @\(account.username).")
        emitProgress(force: true)

        do {
            try await store.open(account: account, backupRoot: backupRoot)

            effectiveMode = options.mode

            let listing: CollectionList
            if let known = options.knownCollections {
                listing = known
            } else {
                listing = try await withRetry("read your collections") { try await self.service.collections() }
            }
            var remote = listing.collections
            listIsComplete = listing.isComplete
            if !listing.isComplete {
                log.warning("Instagram did not return the list of collections. Backing up All Posts and finding collections through the posts instead.")
                // Collections known from earlier backups are still worth visiting.
                for record in await store.snapshot()?.collections ?? []
                where record.kind == .named && !record.deletedRemotely && !remote.contains(where: { $0.id == record.id }) {
                    remote.append(RemoteCollection(id: record.id, name: record.name, kind: .named))
                }
            }
            let records = try await store.syncCollections(remote, authoritative: listing.isComplete)
            emit(.collections(records))
            acceptsAdditions = true
            var selected = remote.filter { options.selectedCollectionIDs?.contains($0.id) ?? true }
            let needsAllPosts = !listing.isComplete || options.selectedCollectionIDs?.contains(RemoteCollection.othersID) == true
            if needsAllPosts, !selected.contains(where: { $0.kind == .allPosts }) {
                selected.insert(remote.first(where: { $0.kind == .allPosts }) ?? .allPosts, at: 0)
            }
            // All Posts first: its posts carry their collection labels, which fill the collection
            // folders without listing every collection separately.
            selected.sort { ($0.kind == .allPosts ? 0 : 1) < ($1.kind == .allPosts ? 0 : 1) }
            progress.collectionsTotal = selected.count
            emitProgress(force: true)

            if let estimate = await storageEstimate(savedPosts: postsToDownload(remote)) {
                if estimate.fits {
                    log.info("About \(Self.size(estimate.bytesNeeded)) more to download; \(Self.size(estimate.bytesAvailable)) free.")
                } else {
                    log.warning("Instagram reports \(estimate.savedPosts) saved posts; the rest needs about \(Self.size(estimate.bytesNeeded)), and the backup disk has \(Self.size(estimate.bytesAvailable)) free. Savebox will stop with \(Self.size(estimate.reserve)) left.")
                    emit(.storageWarning(estimate))
                }
            }

            let ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    await self?.tick()
                }
            }
            defer { ticker.cancel() }

            let workerCount = max(1, min(options.concurrentDownloads, 8))
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<workerCount {
                    group.addTask { await self.worker() }
                }
                do {
                    // Posts already on disk go into every folder they belong to.
                    for id in await self.store.sortIntoFolders() { self.schedule(id) }
                    for collection in selected {
                        try Task.checkCancellation()
                        if collection.kind == .named, await self.coveredByLabels(collection, selected: selected) { continue }
                        try await self.listWithFallback(collection)
                    }
                    if !listing.isComplete, options.selectedCollectionIDs == nil {
                        try await self.discoverCollectionsFromPosts()
                    }
                    try await self.listStories(account: account, selection: options.selectedCollectionIDs)
                    try await self.queueStalePosts()
                    for id in await self.store.sortIntoFolders() { self.schedule(id) }
                    self.showListingPhase()
                    // Folders added along the way are listed and downloaded before the update ends.
                    try await self.waitUntilIdle()
                } catch is CancellationError {
                    cancelled = true
                } catch {
                    failure = error
                }
                self.acceptsAdditions = false
                let stopping = cancelled || failure != nil
                if stopping { for task in self.additions { task.cancel() } }
                self.closeQueue(dropPending: stopping)
                await group.waitForAll()
                for task in self.additions { await task.value }
                self.additions = []
            }
            acceptsAdditions = false
        } catch is CancellationError {
            cancelled = true
        } catch {
            failure = error
        }

        acceptsAdditions = false
        if Task.isCancelled { cancelled = true }
        if failure == nil, let fatal { failure = fatal }

        setPhase(.finishing)
        if failure == nil, !cancelled { await store.markBackupFinished() }
        do { try await store.flush() } catch { log.error("Could not save the library index: \(error.localizedDescription)") }
        if options.exportGallery {
            do { try await store.exportGallery() } catch { log.warning("Could not write the offline gallery: \(error.localizedDescription)") }
        }
        if let manifest = await store.snapshot() { emit(.collections(manifest.collections)) }
        tick()
        emitProgress(force: true)

        var summary = BackupSummary()
        summary.postsFound = progress.postsFound
        summary.postsBackedUp = progress.postsDone
        summary.postsFailed = progress.postsFailed
        summary.postsUnavailable = unavailable
        summary.filesDownloaded = progress.filesDownloaded
        summary.bytesDownloaded = bytesInstalled
        summary.duration = Date().timeIntervalSince(started)
        summary.notes = notes
        summary.cancelled = cancelled

        if let failure {
            log.error("Backup stopped: \(failure.localizedDescription)")
            throw failure
        }
        log.info(cancelled
            ? "Backup cancelled after \(summary.filesDownloaded) file(s)."
            : "Backup finished: \(summary.postsFound) post(s) checked, \(summary.filesDownloaded) file(s) downloaded, \(summary.postsFailed) failed.")
        return summary
    }

    // MARK: Saving single posts

    /// Downloads the given posts (for example ones the person is viewing) into a folder, with the
    /// same placing, naming and disk checks as an update. Nothing else is listed or downloaded.
    public func save(
        _ posts: [RemotePost], into collectionID: String,
        account: Account, backupRoot: URL, options: BackupOptions
    ) async throws -> BackupSummary {
        guard !running else { throw BackupError.alreadyRunning }
        running = true
        defer { running = false }
        self.options = options
        self.options.downloadCollections = nil
        acceptsAdditions = false; forced = []
        effectiveMode = .incremental
        progress = BackupProgress()
        queue = []; queueHead = 0; waiters = []; queueClosed = false
        scheduled = []; changedWhileBusy = []; finished = []; placementOnly = []; refreshFirst = []
        seenThisRun = []; active = [:]; unavailable = 0; bytesInstalled = 0; fatal = nil; notes = []; failureReasons = [:]
        counterBase = counter.value

        try await store.open(account: account, backupRoot: backupRoot)
        _ = try await store.ingest(posts, collectionID: collectionID, saveRawMetadata: options.saveMetadata, includeVideos: options.includeVideos)
        for remote in posts {
            try Task.checkCancellation()
            scheduled.insert(remote.post.id)
            await process(remote.post.id)
            if let fatal { throw fatal }
        }
        try await store.flush()
        var summary = BackupSummary()
        summary.postsFound = posts.count
        summary.postsBackedUp = progress.postsDone
        summary.postsFailed = progress.postsFailed
        summary.filesDownloaded = progress.filesDownloaded
        summary.bytesDownloaded = bytesInstalled
        log.info("Saved \(summary.postsBackedUp) of \(posts.count) post(s) into \(collectionID): \(summary.filesDownloaded) file(s).")
        return summary
    }

    // MARK: Adding to a running update

    /// Adds folders to the update that is running, so they download at the same time as the ones
    /// already in progress: each added folder is listed alongside the others, and its posts go
    /// to the same download workers. Returns false when no update is running, or it is already
    /// finishing; the caller then starts a new update.
    public func add(collectionIDs ids: Set<String>) -> Bool {
        guard running, acceptsAdditions, fatal == nil else { return false }
        guard !ids.isEmpty, options.selectedCollectionIDs != nil else { return true }
        options.selectedCollectionIDs?.formUnion(ids)
        options.downloadCollections?.formUnion(ids)
        additionsMade = true
        additions.append(Task { await self.listAdded(ids) })
        return true
    }

    /// Downloads single posts (ones being viewed) into a folder while an update runs.
    public func add(posts: [RemotePost], into collectionID: String) async -> Bool {
        guard running, acceptsAdditions, fatal == nil else { return false }
        do {
            _ = try await store.ingest(posts, collectionID: collectionID, saveRawMetadata: options.saveMetadata, includeVideos: options.includeVideos)
        } catch {
            log.warning("Could not add \(posts.count) post(s) to the update: \(error.localizedDescription)")
            return false
        }
        guard running, acceptsAdditions else { return false }
        for remote in posts {
            forced.insert(remote.post.id)
            finished.remove(remote.post.id)
            schedule(remote.post.id)
        }
        return true
    }

    /// Tries failed posts again while an update runs: each is read afresh, then downloaded.
    public func add(retrying postIDs: [String]) async -> Bool {
        guard running, acceptsAdditions, fatal == nil else { return false }
        for id in postIDs {
            guard let record = await store.record(for: id), running, acceptsAdditions else { continue }
            forced.insert(id)
            if record.post.isStory != true { refreshFirst.insert(id) }
            finished.remove(id)
            schedule(id)
        }
        return true
    }

    /// Lists the folders added to a running update, then queues what they still need.
    private func listAdded(_ ids: Set<String>) async {
        guard let manifest = await store.snapshot() else { return }
        let records = manifest.collections.filter { ids.contains($0.id) }
        log.info("Added to the running update: \(records.map(\.name).joined(separator: ", ")).")
        var feeds = records.filter { $0.kind == .named || $0.kind == .allPosts }
            .map { RemoteCollection(id: $0.id, name: $0.name, kind: $0.kind, mediaCount: $0.remoteCount) }
        // Unsorted is found through All Posts.
        if ids.contains(RemoteCollection.othersID), !feeds.contains(where: { $0.kind == .allPosts }) {
            let all = manifest.collection(RemoteCollection.allPostsID)
            feeds.insert(RemoteCollection(id: RemoteCollection.allPostsID, name: "All Posts", kind: .allPosts, mediaCount: all?.remoteCount), at: 0)
        }
        feeds = feeds.filter { feed in !listedThisRun.contains(feed.id) && !listingNow.contains { $0.id == feed.id } }
        let stories = ids.contains { $0 == RemoteCollection.highlightsID || $0 == RemoteCollection.storyArchiveID || $0.hasPrefix("highlight:") || $0.hasPrefix("archive:") }
        progress.collectionsTotal += feeds.count
        emitProgress(force: true)
        do {
            for feed in feeds {
                try Task.checkCancellation()
                guard !listedThisRun.contains(feed.id), !listingNow.contains(where: { $0.id == feed.id }) else {
                    progress.collectionsListed += 1
                    continue
                }
                try await listWithFallback(feed)
            }
            if stories, let account = runAccount {
                try await listStories(account: account, selection: ids)
            }
            try Task.checkCancellation()
            await queueIncomplete(in: ids)
        } catch is CancellationError {
            return
        } catch let error as InstagramError where error.needsSignIn || error.isRateLimit {
            fatal = fatal ?? error
        } catch BackupError.diskFull {
            fatal = fatal ?? BackupError.diskFull
        } catch {
            log.warning("An added folder could not be listed: \(error.localizedDescription)")
            notes.append("\(records.map(\.name).joined(separator: ", ")) could not be read from Instagram (\(error.localizedDescription)).")
        }
        showListingPhase()
    }

    /// Queues the posts of these folders that are on record but not on disk. Posts looked at
    /// earlier in this update, before their folder was wanted, are taken up again.
    private func queueIncomplete(in ids: Set<String>) async {
        let soon = Date().addingTimeInterval(15 * 60)
        for id in await store.incompletePostIDs(includeVideos: options.includeVideos, within: ids) {
            guard let record = await store.record(for: id) else { continue }
            if effectiveMode != .full, (record.downloadFailure?.attempts ?? 0) >= Self.automaticAttempts { continue }
            let missing = record.post.assets.filter { record.file(forAsset: $0.id) == nil && (options.includeVideos || $0.kind != .video) }
            if missing.contains(where: { ($0.expiresAt ?? .distantFuture) < soon }) { refreshFirst.insert(id) }
            finished.remove(id)
            schedule(id)
        }
    }

    /// Keeps the update open while added folders are being listed and while anything is still
    /// queued or downloading, so more can be added until the very end.
    private func waitUntilIdle() async throws {
        while true {
            while !additions.isEmpty {
                let task = additions.removeFirst()
                await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            }
            try Task.checkCancellation()
            if let fatal { throw fatal }
            if additionsMade {
                // Posts the added folders brought in go into every folder they belong to.
                additionsMade = false
                for id in await store.sortIntoFolders() { schedule(id) }
                continue
            }
            if scheduled.isEmpty {
                acceptsAdditions = false
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// The status line: every folder being listed right now, or "downloading" when none is.
    private func showListingPhase() {
        guard let first = listingNow.first else {
            setPhase(.downloading)
            return
        }
        let name: String
        switch listingNow.count {
        case 1: name = first.name
        case 2: name = "\(first.name) and \(listingNow[1].name)"
        default: name = "\(first.name) and \(listingNow.count - 1) more"
        }
        setPhase(.listing(collection: name))
    }

    private func beginListing(_ id: String, _ name: String) {
        listingNow.append((id, name))
        showListingPhase()
    }

    private func endListing(_ id: String) {
        listingNow.removeAll { $0.id == id }
        listedThisRun.insert(id)
        if !listingNow.isEmpty { showListingPhase() }
    }

    // MARK: Retrying failed posts

    /// Tries the given posts again (the ones under Failed to Download): each is read from
    /// Instagram afresh for new links, then only its missing files are downloaded. Nothing is
    /// listed, and nothing already on disk is downloaded again.
    public func retry(
        postIDs: [String],
        account: Account,
        backupRoot: URL,
        options: BackupOptions,
        onEvent: @escaping @Sendable (BackupEvent) -> Void
    ) async throws -> BackupSummary {
        guard !running else { throw BackupError.alreadyRunning }
        running = true
        defer { running = false; self.onEvent = nil }

        self.options = options
        self.options.downloadCollections = nil
        self.onEvent = onEvent
        acceptsAdditions = false; forced = []
        // Posts Instagram reported gone are asked about again.
        effectiveMode = .full
        progress = BackupProgress()
        progress.phase = .downloading
        queue = []; queueHead = 0; waiters = []; queueClosed = false
        scheduled = []; changedWhileBusy = []; finished = []; placementOnly = []; refreshFirst = []
        seenThisRun = []; active = [:]; unavailable = 0; bytesInstalled = 0; fatal = nil; notes = []; failureReasons = [:]
        counterBase = counter.value
        lastTick = nil

        let started = Date()
        try await store.open(account: account, backupRoot: backupRoot)
        log.info("Trying \(postIDs.count) failed post(s) again.")
        emitProgress(force: true)

        let ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                await self?.tick()
            }
        }
        defer { ticker.cancel() }

        for id in postIDs {
            guard let record = await store.record(for: id) else { continue }
            // Stories are read through the story routes; their links are refreshed only if expired.
            if record.post.isStory != true { refreshFirst.insert(id) }
            schedule(id)
        }
        progress.postsFound = progress.postsQueued
        closeQueue(dropPending: false)
        let workerCount = max(1, min(options.concurrentDownloads, 8))
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<workerCount {
                group.addTask { await self.worker() }
            }
            await group.waitForAll()
        }
        let cancelled = Task.isCancelled

        setPhase(.finishing)
        do { try await store.flush() } catch { log.error("Could not save the library index: \(error.localizedDescription)") }
        if options.exportGallery {
            do { try await store.exportGallery() } catch { log.warning("Could not write the offline gallery: \(error.localizedDescription)") }
        }
        tick()
        emitProgress(force: true)

        var summary = BackupSummary()
        summary.postsFound = postIDs.count
        summary.postsBackedUp = progress.postsDone - unavailable
        summary.postsFailed = progress.postsFailed
        summary.postsUnavailable = unavailable
        summary.filesDownloaded = progress.filesDownloaded
        summary.bytesDownloaded = bytesInstalled
        summary.duration = Date().timeIntervalSince(started)
        summary.cancelled = cancelled
        if let fatal {
            log.error("Retry stopped: \(fatal.localizedDescription)")
            throw fatal
        }
        log.info("Retry finished: \(summary.postsBackedUp) downloaded (\(summary.filesDownloaded) file(s)), \(summary.postsFailed) failed again, \(unavailable) no longer on Instagram.")
        return summary
    }

    // MARK: Listing

    /// Lists a collection. If a named collection's own feed cannot be read, its members are taken
    /// from the collection labels Instagram puts on every saved post.
    private func listWithFallback(_ collection: RemoteCollection) async throws {
        guard collection.kind == .named else {
            allPostsListing = try await list(collection, forceFull: false)
            return
        }
        do {
            _ = try await list(collection, forceFull: false)
        } catch let error as InstagramError where Self.routeUnavailable(error) {
            log.warning("Could not open \(collection.name) directly (\(error.localizedDescription)). Using the collection labels on All Posts instead.")
            if allPostsListing == nil {
                allPostsListing = try await list(.allPosts, forceFull: false)
                progress.collectionsTotal += 1
            }
            setPhase(.listing(collection: collection.name))
            let members = try await store.adoptMembershipFromAllPosts(collectionID: collection.id, complete: allPostsListing == true)
            for id in members { schedule(id) }
            progress.collectionsListed += 1
            log.info("\(collection.name): \(members.count) post(s) found through All Posts.")
            emit(.collections(await store.snapshot()?.collections ?? []))
            emitProgress(force: true)
        }
    }

    /// Whether a named collection can skip listing its own feed this time. While All Posts is
    /// being listed for the first time, collections fill in through the labels on its posts; once
    /// it has been listed to the end, a collection is listed only if its labels account for fewer
    /// posts than Instagram reports in it.
    private func coveredByLabels(_ collection: RemoteCollection, selected: [RemoteCollection]) async -> Bool {
        guard effectiveMode == .incremental, selected.contains(where: { $0.kind == .allPosts }),
              let manifest = await store.snapshot(),
              let allPosts = manifest.collection(RemoteCollection.allPostsID),
              let record = manifest.collection(collection.id) else { return false }
        // Waiting for All Posts only makes sense when All Posts itself is being downloaded;
        // otherwise a chosen collection is listed straight away.
        let allPostsWanted = options.downloadCollections?.contains(RemoteCollection.allPostsID) ?? true
        if allPostsWanted, allPosts.lastFullListingAt == nil {
            progress.collectionsListed += 1
            log.info("\(collection.name): \(record.postIDs.count) post(s) so far, filled from All Posts while All Posts is still being listed.")
            return true
        }
        guard let remoteCount = collection.mediaCount ?? record.remoteCount, record.postIDs.count >= remoteCount else { return false }
        progress.collectionsListed += 1
        log.info("\(collection.name): all \(remoteCount) post(s) found through All Posts.")
        return true
    }

    // MARK: Stories

    /// Reads the chosen highlights and months of the story archive. A refusal from Instagram is
    /// noted rather than stopping the update; sign-in problems still stop it.
    private func listStories(account: Account, selection: Set<String>?) async throws {
        let someHighlights = selection?.filter { $0.hasPrefix("highlight:") } ?? []
        let allHighlights = selection == nil || selection!.contains(RemoteCollection.highlightsID)
        let someMonths = selection?.filter { $0.hasPrefix("archive:") } ?? []
        let allArchive = selection == nil || selection!.contains(RemoteCollection.storyArchiveID)

        if allHighlights || !someHighlights.isEmpty {
            await readStories("Highlights") {
                let tray = try await self.withRetry("read your highlights") { try await self.service.highlights(userID: account.id) }
                let known = await self.store.snapshot()?.collection(RemoteCollection.highlightsID) != nil
                if !tray.isEmpty || known {
                    try await self.store.syncHighlights(tray)
                }
                let chosen = tray.filter { allHighlights || someHighlights.contains($0.id) }
                var stories = 0
                for batch in Self.chunks(chosen, of: 5) {
                    try Task.checkCancellation()
                    let ids = batch.map(\.id)
                    let items = try await self.withRetry("read highlights") { try await self.service.storyItems(reelIDs: ids) }
                    for highlight in batch {
                        let found = items[highlight.id] ?? []
                        stories += found.count
                        try await self.ingestStories(found, into: highlight.id)
                        try await self.store.finishListing(collectionID: highlight.id, orderedPostIDs: found.map(\.post.id), complete: true)
                    }
                }
                if !tray.isEmpty { self.log.info("Highlights: \(chosen.count) of \(tray.count) highlight(s), \(stories) stories.") }
            }
        }

        if allArchive || !someMonths.isEmpty {
            await readStories("Story Archive") {
                var days: [StoryDay] = []
                var cursor: String?
                var pages = 0
                repeat {
                    try Task.checkCancellation()
                    let pageCursor = cursor
                    let page = try await self.withRetry("read your story archive") { try await self.service.storyArchiveDays(cursor: pageCursor) }
                    days += page.days
                    cursor = page.nextCursor
                    pages += 1
                } while cursor != nil && pages < 1000
                guard !days.isEmpty else {
                    self.log.info("Story Archive: no archived stories found.")
                    return
                }
                let months = try await self.store.syncArchiveMonths(days)
                var read = 0
                for monthID in months.keys.sorted(by: >) where allArchive || someMonths.contains(monthID) {
                    let pending = await self.store.storyDaysToFetch(monthID: monthID, days: months[monthID] ?? [])
                    for batch in Self.chunks(pending, of: 5) {
                        try Task.checkCancellation()
                        let ids = batch.map(\.id)
                        let items = try await self.withRetry("read your story archive") { try await self.service.storyItems(reelIDs: ids) }
                        for day in batch {
                            let found = items[day.id] ?? []
                            read += found.count
                            try await self.ingestStories(found, into: monthID)
                            await self.store.markStoryDayFetched(monthID: monthID, dayID: day.id, count: found.count)
                        }
                    }
                }
                self.log.info("Story Archive: \(days.count) day(s) in \(months.count) month(s); \(read) new stories read.")
            }
        }
    }

    private func readStories(_ section: String, _ body: () async throws -> Void) async {
        let key = "stories:" + section + ":" + String(listingNow.count)
        beginListing(key, section)
        defer {
            listingNow.removeAll { $0.id == key }
            showListingPhase()
        }
        do {
            try await body()
        } catch {
            if error is CancellationError || (error as? InstagramError)?.needsSignIn == true || (error as? InstagramError) == .challengeRequired {
                fatal = fatal ?? error
                return
            }
            log.warning("\(section) could not be read: \(error.localizedDescription)")
            notes.append("\(section) could not be read from Instagram (\(error.localizedDescription)).")
        }
        progress.collectionsListed += 1
        emit(.collections(await store.snapshot()?.collections ?? []))
        emitProgress(force: true)
    }

    private func ingestStories(_ stories: [RemotePost], into collectionID: String) async throws {
        let results = try await store.ingest(stories, collectionID: collectionID, saveRawMetadata: options.saveMetadata, includeVideos: options.includeVideos)
        for result in results {
            if seenThisRun.insert(result.postID).inserted { progress.postsFound += 1 }
            if !result.wasMember || (!result.isComplete && !result.isUnavailable) || effectiveMode == .full {
                schedule(result.postID)
            }
        }
    }

    static func chunks<T>(_ items: [T], of size: Int) -> [[T]] {
        stride(from: 0, to: items.count, by: size).map { Array(items[$0..<min($0 + size, items.count)]) }
    }

    /// When the collection list was unavailable: add the collections that saved posts point to.
    private func discoverCollectionsFromPosts() async throws {
        let unknown = await store.unknownCollectionIDsFromPosts()
        guard !unknown.isEmpty else { return }
        log.info("Found \(unknown.count) more collection(s) through saved posts.")
        var number = (await store.snapshot()?.collections.filter { $0.kind == .named }.count ?? 0)
        for id in unknown {
            try Task.checkCancellation()
            number += 1
            var name: String?
            do {
                name = try await withRetry("read a collection's name") { try await self.service.collectionName(id: id) }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as InstagramError where error.needsSignIn {
                throw error
            } catch {
                log.debug("No name for collection \(id): \(error.localizedDescription)")
            }
            let collection = RemoteCollection(id: id, name: name ?? "Collection \(number)", kind: .named)
            try await store.syncCollections([collection], authoritative: false)
            progress.collectionsTotal += 1
            try await listWithFallback(collection)
        }
    }

    static func routeUnavailable(_ error: InstagramError) -> Bool {
        switch error {
        case .notFound, .unexpectedResponse: return true
        case .server(let status, _): return status == 400 || status == 404 || status == 405 || status == 410
        default: return false
        }
    }

    /// Returns whether the collection was listed to the end.
    ///
    /// A first listing that is interrupted (a closed app, a full disk, Instagram asking for a
    /// pause) saves Instagram's page cursor. The next backup lists only the newest pages, until it
    /// reaches posts it already has, then jumps to the saved cursor and carries on, so a library of
    /// a hundred thousand posts is never walked from the top twice.
    @discardableResult
    private func list(_ collection: RemoteCollection, forceFull: Bool) async throws -> Bool {
        beginListing(collection.id, collection.name)
        defer { endListing(collection.id) }
        let record = await store.snapshot()?.collection(collection.id)
        let knownCount = record?.postIDs.count ?? 0
        let firstListing = record?.lastFullListingAt == nil
        // Stopping early is only safe once the whole collection has been listed before, and only
        // while Instagram does not report more posts than we hold.
        let canStopEarly = !forceFull && effectiveMode == .incremental
            && !firstListing
            && (collection.mediaCount.map { $0 <= knownCount } ?? true)
        var resumeAt = (!forceFull && firstListing) ? record?.resumeCursor : nil
        if resumeAt != nil {
            log.info("\(collection.name): checking for new saves, then carrying on from post \(knownCount + 1) where the last backup stopped.")
        }

        var cursor: String?
        var listed: [String] = []        // in Instagram's order, before any jump
        var jumped = false
        /// The saved cursor jumped to, and the cursor to fall back to if Instagram refuses it.
        var jump: (to: String, fallback: String)?
        var complete = false
        do {
            while true {
                try Task.checkCancellation()
                if let fatal { throw fatal }
                try await waitForQueueRoom()
                let pageCursor = cursor
                let page: PostPage
                do {
                    page = try await withRetry("list \(collection.name)") {
                        try await self.service.posts(in: collection, cursor: pageCursor)
                    }
                } catch let error as InstagramError where jump != nil && pageCursor == jump?.to && Self.routeUnavailable(error) {
                    // The saved cursor no longer works: list on from where the check stopped.
                    log.warning("\(collection.name): Instagram no longer accepts the saved point (\(error.localizedDescription)); listing on from the newest posts instead.")
                    await store.saveResumePoint(collectionID: collection.id, cursor: nil)
                    jumped = false
                    cursor = jump?.fallback
                    jump = nil
                    continue
                }
                let results = try await store.ingest(
                    page.posts, collectionID: collection.id,
                    saveRawMetadata: options.saveMetadata, includeVideos: options.includeVideos
                )
                var allKnown = !results.isEmpty
                for result in results {
                    if !jumped { listed.append(result.postID) }
                    if seenThisRun.insert(result.postID).inserted { progress.postsFound += 1 }
                    if !result.wasMember { allKnown = false }
                    let needsFiles = !result.isComplete && !result.isUnavailable
                    if !result.wasMember || needsFiles || result.joinedCollections || effectiveMode == .full {
                        schedule(result.postID)
                    }
                }
                emit(.collections(await store.snapshot()?.collections ?? []))
                emitProgress()

                guard let next = page.nextCursor else {
                    complete = true
                    break
                }
                if canStopEarly, allKnown {
                    log.info("\(collection.name): nothing new past the first \(listed.count) post(s).")
                    break
                }
                if let resume = resumeAt, allKnown {
                    // Caught up with the newest saves: skip the stretch listed last time.
                    resumeAt = nil
                    jumped = true
                    jump = (resume, next)
                    cursor = resume
                    log.info("\(collection.name): \(listed.count) newest post(s) checked; carrying on from the saved point.")
                    continue
                }
                if firstListing, resumeAt == nil {
                    await store.saveResumePoint(collectionID: collection.id, cursor: next)
                }
                cursor = next
            }
        } catch {
            // Keep what was learned, even though the listing did not finish.
            try? await store.finishListing(collectionID: collection.id, orderedPostIDs: listed, complete: false)
            throw error
        }
        if jumped {
            // The newest posts go on top; the ones listed after the jump were added in order at
            // the end, after the stretch listed by earlier backups.
            try await store.finishListing(collectionID: collection.id, orderedPostIDs: listed, complete: false)
            if complete { await store.markListedToEnd(collectionID: collection.id) }
        } else {
            try await store.finishListing(collectionID: collection.id, orderedPostIDs: listed, complete: complete)
        }
        progress.collectionsListed += 1
        log.info("\(collection.name): listed \(complete ? "to the end" : "the newest posts"), \(knownCount) post(s) on record before this backup.")
        await store.flushIfDue()
        emit(.collections(await store.snapshot()?.collections ?? []))
        emitProgress(force: true)
        return complete
    }

    /// Posts known from earlier runs that still lack files and were not listed again this time.
    /// Their recorded links are used while they are valid (Instagram's links say when they
    /// expire); only posts whose links have run out are read from Instagram again first.
    private func queueStalePosts() async throws {
        var stale = await store.incompletePostIDs(includeVideos: options.includeVideos)
        if let wanted = options.downloadCollections {
            var kept: [String] = []
            for id in stale where await store.isMember(id, ofAnyOf: wanted) { kept.append(id) }
            stale = kept
        }
        let soon = Date().addingTimeInterval(15 * 60)
        var refreshed = 0
        var givenUp = 0
        for id in stale where !seenThisRun.contains(id) && !finished.contains(id) && !scheduled.contains(id) {
            if let record = await store.record(for: id) {
                // After three failed tries a post waits under Failed to Download for the person
                // to try it again, instead of costing a request on every update.
                if effectiveMode != .full, (record.downloadFailure?.attempts ?? 0) >= Self.automaticAttempts {
                    givenUp += 1
                    continue
                }
                let missing = record.post.assets.filter { record.file(forAsset: $0.id) == nil && (options.includeVideos || $0.kind != .video) }
                if missing.contains(where: { ($0.expiresAt ?? .distantFuture) < soon }) {
                    refreshFirst.insert(id)
                    refreshed += 1
                }
            }
            schedule(id)
        }
        if !stale.isEmpty {
            log.info("\(stale.count - givenUp) unfinished post(s) from earlier backups queued; \(refreshed) need fresh links from Instagram.")
        }
        if givenUp > 0 {
            log.info("\(givenUp) post(s) that failed \(Self.automaticAttempts) times are left under Failed to Download.")
        }
    }

    private func waitForQueueRoom() async throws {
        while queue.count - queueHead > 600 {
            try Task.checkCancellation()
            if let fatal { throw fatal }
            setPhase(.downloading)
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    // MARK: Queue

    private func schedule(_ postID: String) {
        if scheduled.contains(postID) {
            changedWhileBusy.insert(postID)
            return
        }
        scheduled.insert(postID)
        if finished.contains(postID) {
            placementOnly.insert(postID)
        } else {
            progress.postsQueued += 1
        }
        if waiters.isEmpty {
            queue.append(postID)
        } else {
            waiters.removeFirst().resume(returning: postID)
        }
    }

    private func dequeue() async -> String? {
        if queueHead < queue.count {
            let id = queue[queueHead]
            queueHead += 1
            if queueHead > 512 {
                queue.removeFirst(queueHead)
                queueHead = 0
            }
            return id
        }
        if queueClosed { return nil }
        return await withCheckedContinuation { waiters.append($0) }
    }

    private func closeQueue(dropPending: Bool) {
        queueClosed = true
        if dropPending {
            queue.removeAll()
            queueHead = 0
        }
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume(returning: nil) }
    }

    // MARK: Workers

    private func worker() async {
        while let postID = await dequeue() {
            if Task.isCancelled || fatal != nil {
                scheduled.remove(postID)
                continue
            }
            await process(postID)
        }
    }

    private func process(_ postID: String) async {
        let counts = !placementOnly.contains(postID)
        var outcome = Outcome.done
        repeat {
            changedWhileBusy.remove(postID)
            outcome = await reconcile(postID)
        } while changedWhileBusy.contains(postID) && outcome == .done && !Task.isCancelled

        scheduled.remove(postID)
        placementOnly.remove(postID)
        active[postID] = nil
        if counts {
            switch outcome {
            case .done, .unavailable:
                progress.postsDone += 1
                finished.insert(postID)
            case .failed:
                progress.postsFailed += 1
            case .cancelled:
                break
            }
        }
        // A failure of this post (not a stop of the whole update) is kept on record, so the post
        // shows under Failed to Download until a later try works.
        if outcome == .failed, fatal == nil, !Task.isCancelled {
            await store.markDownloadFailed(postID: postID, reason: failureReasons[postID] ?? "The download didn't finish.")
        }
        failureReasons[postID] = nil
        if let record = await store.record(for: postID) { emit(.post(record)) }
        await store.flushIfDue()
        emitProgress()
    }

    private func reconcile(_ postID: String) async -> Outcome {
        do {
            if refreshFirst.remove(postID) != nil {
                guard try await refresh(postID) != nil else { return fatal == nil ? .unavailable : .failed }
            }
            let plan = try await store.plan(postID: postID, includeVideos: options.includeVideos)
            guard !plan.missing.isEmpty else {
                await store.clearDownloadFailure(postID: postID)
                return .done
            }
            // Only folders the person chose are downloaded; other posts are just placed.
            // A post the person asked for by itself is downloaded whatever folder it is in.
            let asked = forced.contains(postID)
            if !asked, let wanted = options.downloadCollections, !(await store.isMember(postID, ofAnyOf: wanted)) { return .done }
            // Known to be gone: only a full re-check asks Instagram about it again.
            if !asked, plan.record.unavailableReason != nil, effectiveMode != .full { return .done }
            // Failed several times already: it waits under Failed to Download to be tried by hand.
            if !asked, effectiveMode != .full, (plan.record.downloadFailure?.attempts ?? 0) >= Self.automaticAttempts { return .done }

            if let free = await store.availableCapacity(), free < options.minimumFreeSpace {
                log.warning("Stopping downloads: \(Self.size(free)) free on the backup disk, below the \(Self.size(options.minimumFreeSpace)) Savebox keeps free.")
                fatal = BackupError.diskFull
                return .failed
            }

            active[postID] = "@\(plan.record.post.username)"
            var assets = plan.missing
            var refreshed = false
            var failed = 0
            var reason = ""
            var index = 0
            while index < assets.count {
                if Task.isCancelled { return .cancelled }
                if fatal != nil { return .failed }
                let asset = assets[index]
                do {
                    try await downloadAndInstall(asset, postID: postID)
                    index += 1
                } catch is CancellationError {
                    return .cancelled
                } catch DownloadError.expired where !refreshed {
                    // The signed link ran out. Ask Instagram for the post again and retry once.
                    refreshed = true
                    guard let fresh = try await refresh(postID) else { return fatal == nil ? .unavailable : .failed }
                    assets = assets.map { old in
                        fresh.assets.first { $0.id == old.id }
                            ?? fresh.assets.first { $0.index == old.index && $0.kind == old.kind }
                            ?? old
                    }
                } catch DownloadError.outOfSpace {
                    fatal = BackupError.diskFull
                    return .failed
                } catch {
                    log.warning("Could not download \(LibraryNaming.baseName(post: plan.record.post, asset: asset)): \(error.localizedDescription)")
                    failed += 1
                    reason = Self.plainReason(error)
                    index += 1
                }
            }
            guard failed == 0 else {
                failureReasons[postID] = plan.record.post.assets.count > 1
                    ? "\(failed) of \(plan.record.post.assets.count) files didn't download. \(reason)"
                    : reason
                return .failed
            }
            await store.clearDownloadFailure(postID: postID)
            return .done
        } catch is CancellationError {
            return .cancelled
        } catch {
            log.warning("Post \(postID): \(error.localizedDescription)")
            failureReasons[postID] = Self.plainReason(error)
            return .failed
        }
    }

    /// Why a download did not work, for the person rather than the log.
    static func plainReason(_ error: Error) -> String {
        if let download = error as? DownloadError {
            switch download {
            case .expired: return "Instagram's download link didn't work, even after asking for a fresh one."
            case .http(let status): return "Instagram's media server returned an error (HTTP \(status))."
            case .network(let detail): return "Connection problem: \(detail)"
            case .invalidContent: return "Instagram sent something that isn't a photo or video."
            case .outOfSpace: return "The disk was full."
            }
        }
        if let instagram = error as? InstagramError {
            switch instagram {
            case .rateLimited: return "Instagram asked Savebox to slow down before this post could be read."
            case .network(let detail): return "Connection problem: \(detail)"
            default: return "Instagram couldn't be asked about this post: \(instagram.localizedDescription)"
            }
        }
        return error.localizedDescription
    }

    /// Re-reads a post for fresh download links. Returns nil when the post is gone.
    private func refresh(_ postID: String) async throws -> Post? {
        do {
            let fresh = try await withRetry("refresh a post") { try await self.service.post(id: postID) }
            await store.update(fresh)
            return fresh.post
        } catch InstagramError.notFound {
            await store.markUnavailable(postID: postID, reason: "No longer available on Instagram")
            unavailable += 1
            log.info("Post \(postID) is no longer available on Instagram.")
            return nil
        } catch let error as InstagramError where error == .notLoggedIn || error == .challengeRequired {
            fatal = error
            return nil
        }
    }

    private func downloadAndInstall(_ asset: MediaAsset, postID: String) async throws {
        let retryDelays = [2.0, 6.0, 15.0]
        var attempt = 0
        while true {
            let temp = try await store.temporaryFileURL()
            do {
                let media = try await downloader.download(MediaAsset.secure(asset.url), to: temp)
                try await store.install(tempFile: temp, contentType: media.contentType, asset: asset, postID: postID)
                progress.filesDownloaded += 1
                bytesInstalled += media.byteCount
                return
            } catch {
                try? FileManager.default.removeItem(at: temp)
                var transient = false
                if let download = error as? DownloadError {
                    switch download {
                    case .network: transient = true
                    case .http(let status): transient = status >= 500 || status == 429
                    default: transient = false
                    }
                }
                guard transient, attempt < retryDelays.count else { throw error }
                try await sleeper.sleep(seconds: retryDelays[attempt])
                attempt += 1
            }
        }
    }

    // MARK: Disk space

    /// How many posts the chosen folders hold on Instagram, for the space estimate.
    private func postsToDownload(_ remote: [RemoteCollection]) -> Int? {
        let allPosts = remote.first(where: { $0.kind == .allPosts })?.mediaCount
        guard let wanted = options.downloadCollections else { return allPosts }
        if wanted.contains(RemoteCollection.allPostsID) { return allPosts }
        let named = remote.filter { $0.kind == .named }
        var total = named.filter { wanted.contains($0.id) }.reduce(0) { $0 + ($1.mediaCount ?? 0) }
        if wanted.contains(RemoteCollection.othersID), let allPosts {
            // Unsorted posts: at least All Posts minus everything in collections.
            total += max(0, allPosts - named.reduce(0) { $0 + ($1.mediaCount ?? 0) })
        }
        return total > 0 ? total : nil
    }

    /// Compares what the rest of the backup needs with the free space, using the average size
    /// of the posts on disk so far (or a typical size before there are enough of them).
    private func storageEstimate(savedPosts: Int?) async -> StorageEstimate? {
        guard let savedPosts, savedPosts > 0, let free = await store.availableCapacity() else { return nil }
        let done = await store.completedTotals(includeVideos: options.includeVideos, within: options.downloadCollections)
        let typical: Int64 = options.includeVideos ? 3_000_000 : 700_000
        let perPost = done.posts >= 50 ? max(1, done.bytes / Int64(done.posts)) : typical
        let remaining = max(0, savedPosts - done.posts)
        return StorageEstimate(
            savedPosts: savedPosts, postsOnDisk: done.posts, bytesPerPost: perPost,
            bytesNeeded: Int64(remaining) * perPost, bytesAvailable: free, reserve: options.minimumFreeSpace
        )
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: Retrying API calls

    private func withRetry<T: Sendable>(_ what: String, _ operation: @Sendable () async throws -> T) async throws -> T {
        var rateLimitWaits: [Double] = [120, 300, 600, 900, 1800]
        var transientWaits: [Double] = [5, 15, 30, 60, 120]
        while true {
            do {
                return try await operation()
            } catch InstagramError.rateLimited(let message) {
                await service.slowDown()
                guard !rateLimitWaits.isEmpty else { throw InstagramError.rateLimited(message: message) }
                let wait = rateLimitWaits.removeFirst()
                log.warning("Instagram asked to slow down while trying to \(what). Pausing for \(Int(wait / 60)) minute(s).")
                try await pause(wait, reason: "Instagram asked to slow down")
            } catch let error as InstagramError {
                let transient: Bool
                switch error {
                case .network: transient = true
                case .server(let status, _): transient = status >= 500
                default: transient = false
                }
                guard transient, !transientWaits.isEmpty else { throw error }
                let wait = transientWaits.removeFirst()
                log.warning("Could not \(what) (\(error.localizedDescription)). Trying again in \(Int(wait)) s.")
                try await pause(wait, reason: "Connection problem")
            }
        }
    }

    private func pause(_ seconds: Double, reason: String) async throws {
        let previous = progress.phase
        setPhase(.waiting(until: Date().addingTimeInterval(seconds), reason: reason))
        defer { setPhase(previous) }
        try await sleeper.sleep(seconds: seconds)
    }

    // MARK: Progress

    private func setPhase(_ phase: BackupProgress.Phase) {
        guard progress.phase != phase else { return }
        progress.phase = phase
        emitProgress(force: true)
    }

    private func tick() {
        let bytes = counter.value - counterBase
        let now = Date()
        if let last = lastTick {
            let interval = now.timeIntervalSince(last.date)
            if interval > 0.2 {
                let instant = Double(bytes - last.bytes) / interval
                progress.bytesPerSecond = progress.bytesPerSecond * 0.6 + instant * 0.4
                if progress.bytesPerSecond < 1 { progress.bytesPerSecond = 0 }
                lastTick = (now, bytes)
            }
        } else {
            lastTick = (now, bytes)
        }
        progress.bytesDownloaded = max(bytes, bytesInstalled)
        emitProgress()
    }

    private func emitProgress(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastEmit) >= 0.2 else { return }
        lastEmit = now
        progress.activeDownloads = active.values.sorted()
        onEvent?(.progress(progress))
    }

    private func emit(_ event: BackupEvent) {
        onEvent?(event)
    }
}

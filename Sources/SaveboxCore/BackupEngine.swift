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
    public var concurrentDownloads = 3
    /// nil backs up every collection.
    public var selectedCollectionIDs: Set<String>?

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
}

public struct BackupSummary: Sendable, Equatable {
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
        case .diskFull: return "The backup disk is almost full. Free up some space or choose another folder, then back up again."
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
    private var unavailable = 0
    private var bytesInstalled: Int64 = 0
    private var fatal: Error?
    private var counterBase: Int64 = 0
    private var lastTick: (date: Date, bytes: Int64)?
    private var listIsComplete = true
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
        seenThisRun = []; active = [:]; unavailable = 0; bytesInstalled = 0; fatal = nil
        counterBase = counter.value
        lastTick = nil
        listIsComplete = true
        allPostsListing = nil

        let started = Date()
        var failure: Error?
        var cancelled = false
        log.info("Backup started for @\(account.username).")
        emitProgress(force: true)

        do {
            try await store.open(account: account, backupRoot: backupRoot)

            let stale = await store.incompletePostIDs(includeVideos: options.includeVideos)
            effectiveMode = options.mode
            if effectiveMode == .incremental, stale.count > 40 {
                // Many posts still lack files and their download links have expired. Listing
                // everything again is far cheaper than asking Instagram about each one.
                effectiveMode = .full
                log.info("\(stale.count) posts still need files; doing a full pass.")
            }

            let listing = try await withRetry("read your collections") { try await self.service.collections() }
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
            var selected = remote.filter { options.selectedCollectionIDs?.contains($0.id) ?? true }
            if !listing.isComplete, !selected.contains(where: { $0.kind == .allPosts }) {
                selected.insert(.allPosts, at: 0)
            }
            progress.collectionsTotal = selected.count
            emitProgress(force: true)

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
                    for collection in selected {
                        try Task.checkCancellation()
                        try await self.listWithFallback(collection)
                    }
                    if !listing.isComplete, options.selectedCollectionIDs == nil {
                        try await self.discoverCollectionsFromPosts()
                    }
                    try await self.queueStalePosts()
                    self.setPhase(.downloading)
                } catch is CancellationError {
                    cancelled = true
                } catch {
                    failure = error
                }
                self.closeQueue(dropPending: cancelled || failure != nil)
                await group.waitForAll()
            }
        } catch is CancellationError {
            cancelled = true
        } catch {
            failure = error
        }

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
    @discardableResult
    private func list(_ collection: RemoteCollection, forceFull: Bool) async throws -> Bool {
        setPhase(.listing(collection: collection.name))
        let record = await store.snapshot()?.collection(collection.id)
        let knownCount = record?.postIDs.count ?? 0
        // Stopping early is only safe once the whole collection has been listed before, and only
        // while Instagram does not report more posts than we hold.
        let canStopEarly = !forceFull && effectiveMode == .incremental
            && record?.lastFullListingAt != nil
            && (collection.mediaCount.map { $0 <= knownCount } ?? true)

        var cursor: String?
        var listed: [String] = []
        var complete = false
        do {
            while true {
                try Task.checkCancellation()
                if let fatal { throw fatal }
                try await waitForQueueRoom()
                let pageCursor = cursor
                let page = try await withRetry("list \(collection.name)") {
                    try await self.service.posts(in: collection, cursor: pageCursor)
                }
                let results = try await store.ingest(
                    page.posts, collectionID: collection.id,
                    saveRawMetadata: options.saveMetadata, includeVideos: options.includeVideos
                )
                var allKnown = !results.isEmpty
                for result in results {
                    listed.append(result.postID)
                    if seenThisRun.insert(result.postID).inserted { progress.postsFound += 1 }
                    if !result.wasMember { allKnown = false }
                    let needsFiles = !result.isComplete && !result.isUnavailable
                    if !result.wasMember || needsFiles || effectiveMode == .full {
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
                cursor = next
            }
        } catch {
            // Keep what was learned, even though the listing did not finish.
            try? await store.finishListing(collectionID: collection.id, orderedPostIDs: listed, complete: false)
            throw error
        }
        try await store.finishListing(collectionID: collection.id, orderedPostIDs: listed, complete: complete)
        progress.collectionsListed += 1
        log.info("\(collection.name): listed \(listed.count) post(s)\(complete ? "" : " (new ones only)").")
        await store.flushIfDue()
        emit(.collections(await store.snapshot()?.collections ?? []))
        emitProgress(force: true)
        return complete
    }

    /// Posts known from earlier runs that still lack files and were not listed again this time.
    /// Their saved download links have expired, so each is re-read first.
    private func queueStalePosts() async throws {
        let stale = await store.incompletePostIDs(includeVideos: options.includeVideos)
        for id in stale where !seenThisRun.contains(id) && !finished.contains(id) && !scheduled.contains(id) {
            refreshFirst.insert(id)
            schedule(id)
        }
    }

    private func waitForQueueRoom() async throws {
        while queue.count - queueHead > 120 {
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
            guard !plan.missing.isEmpty else { return .done }
            // Known to be gone: only a full re-check asks Instagram about it again.
            if plan.record.unavailableReason != nil, effectiveMode != .full { return .done }

            if let free = await store.availableCapacity(), free < 300_000_000 {
                fatal = BackupError.diskFull
                return .failed
            }

            active[postID] = "@\(plan.record.post.username)"
            var assets = plan.missing
            var refreshed = false
            var failed = false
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
                    failed = true
                    index += 1
                }
            }
            return failed ? .failed : .done
        } catch is CancellationError {
            return .cancelled
        } catch {
            log.warning("Post \(postID): \(error.localizedDescription)")
            return .failed
        }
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
                let media = try await downloader.download(asset.url, to: temp)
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

    // MARK: Retrying API calls

    private func withRetry<T: Sendable>(_ what: String, _ operation: @Sendable () async throws -> T) async throws -> T {
        var rateLimitWaits: [Double] = [120, 300, 600, 900, 1800]
        var transientWaits: [Double] = [5, 15, 30, 60, 120]
        while true {
            do {
                return try await operation()
            } catch InstagramError.rateLimited(let message) {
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

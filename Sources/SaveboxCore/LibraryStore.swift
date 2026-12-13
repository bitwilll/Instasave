import Foundation
import Darwin

/// Owns the backup folder: the index, folder and file naming, and putting files in place.
///
/// The index is built for very large libraries (Instagram allows hundreds of thousands of saved
/// posts). Everything is changed in place, never through a copy of the whole index, and saving
/// writes only the parts that changed: post records live in `index/posts-NNNN.json` files, and a
/// changed post rewrites just its own file.
public actor LibraryStore {
    static let shardCount = 1024

    private let log: Log
    private let fm = FileManager.default
    private var root: URL?
    private var manifest: LibraryManifest?
    /// collection id → every post id recorded for it (current and removed).
    private var membership: [String: Set<String>] = [:]
    private var headerDirty = false
    private var dirtyShards = Set<Int>()
    private var lastFlush = Date.distantPast

    public init(log: Log = Log()) {
        self.log = log
    }

    public var rootURL: URL? { root }

    public func snapshot() -> LibraryManifest? { manifest }

    private var dirty: Bool { headerDirty || !dirtyShards.isEmpty }

    /// Which index file holds a post (FNV-1a of its id).
    static func shard(of postID: String) -> Int {
        var hash: UInt32 = 2_166_136_261
        for byte in postID.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        return Int(hash % UInt32(shardCount))
    }

    private func touch(_ postID: String) {
        dirtyShards.insert(Self.shard(of: postID))
    }

    private func collectionIndex(_ id: String) -> Int? {
        manifest?.collections.firstIndex { $0.id == id }
    }

    // MARK: Opening

    /// Opens the library for `account` under `backupRoot`, creating it on first use.
    @discardableResult
    public func open(account: Account, backupRoot: URL) throws -> LibraryManifest {
        if manifest != nil, let root, manifest!.account.id == account.id,
           root.deletingLastPathComponent().standardizedFileURL.path == backupRoot.standardizedFileURL.path {
            if manifest!.account != account {
                manifest!.account = account
                headerDirty = true
            }
            return manifest!
        }
        try? flush()
        manifest = nil
        root = nil
        membership = [:]
        headerDirty = false
        dirtyShards = []

        do {
            try fm.createDirectory(at: backupRoot, withIntermediateDirectories: true)
        } catch {
            throw LibraryError.cannotCreate(backupRoot.path)
        }
        let folder = locateFolder(for: account, in: backupRoot)
        let dataFolder = folder.appendingPathComponent(LibraryNaming.dataFolder, isDirectory: true)
        do {
            try fm.createDirectory(at: dataFolder.appendingPathComponent("posts", isDirectory: true), withIntermediateDirectories: true)
            try fm.createDirectory(at: dataFolder.appendingPathComponent(LibraryNaming.indexFolder, isDirectory: true), withIntermediateDirectories: true)
        } catch {
            throw LibraryError.cannotCreate(dataFolder.path)
        }

        // Left-over partial downloads from an interrupted run are worthless: clear them.
        let incoming = dataFolder.appendingPathComponent(LibraryNaming.incomingFolder, isDirectory: true)
        try? fm.removeItem(at: incoming)
        try fm.createDirectory(at: incoming, withIntermediateDirectories: true)

        var loaded = readIndex(in: dataFolder, account: account)
        loaded.account = account

        if let data = try? Self.encoder.encode(account) {
            try? data.write(to: dataFolder.appendingPathComponent("account.json"), options: .atomic)
        }

        // A collection listed twice (a damaged or hand-edited index) is kept once.
        var listedOnce = Set<String>()
        loaded.collections = loaded.collections.filter { listedOnce.insert($0.id).inserted }
        manifest = loaded
        root = folder
        membership = Dictionary(loaded.collections.map { ($0.id, Set($0.allPostIDs)) }, uniquingKeysWith: { first, _ in first })
        headerDirty = true
        renameOldOthersFolder()
        if let i = collectionIndex(RemoteCollection.othersID),
           let allPosts = collectionIndex(RemoteCollection.allPostsID), i != allPosts + 1 {
            // Earlier versions kept it after the collections; it belongs right after All Posts.
            let unsorted = manifest!.collections.remove(at: i)
            manifest!.collections.insert(unsorted, at: (collectionIndex(RemoteCollection.allPostsID) ?? -1) + 1)
        }
        log.info("Library opened at \(folder.path) (\(loaded.posts.count) post(s) on record).")
        return manifest!
    }

    /// Reads `library.json` and, for the split format, every `index/posts-NNNN.json`. An index
    /// in the old single-file format is converted on the next save.
    private func readIndex(in dataFolder: URL, account: Account) -> LibraryManifest {
        let manifestURL = dataFolder.appendingPathComponent(LibraryNaming.manifestFile)
        guard let data = try? Data(contentsOf: manifestURL) else { return LibraryManifest(account: account) }
        let file: ManifestFile
        do {
            file = try Self.decoder.decode(ManifestFile.self, from: data)
        } catch {
            // Never overwrite an index we could not read: set it aside and rebuild.
            let stamp = Int(Date().timeIntervalSince1970)
            let aside = dataFolder.appendingPathComponent("library.unreadable-\(stamp).json")
            try? fm.moveItem(at: manifestURL, to: aside)
            log.error("The library index could not be read (\(error.localizedDescription)); kept it as \(aside.lastPathComponent) and started a new one. Files already downloaded will be recognised by name.")
            return LibraryManifest(account: account)
        }

        var manifest = LibraryManifest(account: account, now: file.createdAt)
        manifest.updatedAt = file.updatedAt
        manifest.lastBackupAt = file.lastBackupAt
        manifest.collections = file.collections
        if let posts = file.posts {
            // The old single-file index: every record gets written to the split index next save.
            manifest.posts = posts
            dirtyShards = Set(0..<Self.shardCount)
            log.info("Converting the library index to the split format (\(posts.count) post(s)).")
        } else {
            let indexFolder = dataFolder.appendingPathComponent(LibraryNaming.indexFolder, isDirectory: true)
            let files = (try? fm.contentsOfDirectory(at: indexFolder, includingPropertiesForKeys: nil)) ?? []
            var posts: [String: PostRecord] = [:]
            for url in files where url.pathExtension == "json" && url.lastPathComponent.hasPrefix("posts-") {
                do {
                    let part = try Self.decoder.decode([String: PostRecord].self, from: Data(contentsOf: url))
                    posts.merge(part) { current, _ in current }
                } catch {
                    log.error("Part of the library index could not be read (\(url.lastPathComponent): \(error.localizedDescription)). Its posts will be listed again; files already downloaded are recognised by name.")
                }
            }
            manifest.posts = posts
        }
        return manifest
    }

    /// The account's folder: an existing library of the same account if there is one, else a
    /// folder named after the username.
    private func locateFolder(for account: Account, in backupRoot: URL) -> URL {
        let children = (try? fm.contentsOfDirectory(at: backupRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        var takenByOthers = Set<String>()
        for child in children {
            let accountFile = child.appendingPathComponent(LibraryNaming.dataFolder).appendingPathComponent("account.json")
            guard let data = try? Data(contentsOf: accountFile),
                  let owner = try? Self.decoder.decode(Account.self, from: data) else { continue }
            if owner.id == account.id { return child }
            takenByOthers.insert(child.lastPathComponent.lowercased())
        }
        let name = LibraryNaming.sanitized(account.username, fallback: "instagram-\(account.id)")
        return backupRoot.appendingPathComponent(LibraryNaming.unique(name, taken: takenByOthers), isDirectory: true)
    }

    // MARK: Collections

    /// Brings the recorded collections in line with Instagram's list. Keeps collections that
    /// were deleted on Instagram (flagged), because a backup does not forget. With
    /// `authoritative` false the list is partial: collections missing from it are left alone.
    @discardableResult
    public func syncCollections(_ remote: [RemoteCollection], authoritative: Bool = true) throws -> [CollectionRecord] {
        guard manifest != nil, let root else { throw LibraryError.notOpen }
        let current = manifest!.collections
        // Instagram can name a collection twice in one answer; each is taken once.
        var namedOnce = Set<String>()
        let remote = remote.filter { namedOnce.insert($0.id).inserted }
        var existing = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var taken: Set<String> = [LibraryNaming.dataFolder.lowercased(), LibraryNaming.galleryFile.lowercased()]
        for record in current { taken.insert(record.folderName.lowercased()) }

        var ordered: [CollectionRecord] = []
        for collection in remote {
            let desired = collection.kind == .allPosts
                ? "All Posts"
                : LibraryNaming.sanitized(collection.name, fallback: "Collection \(collection.id)")
            if var record = existing.removeValue(forKey: collection.id) {
                record.deletedRemotely = false
                record.remoteCount = collection.mediaCount ?? record.remoteCount
                record.kind = collection.kind
                if record.name != collection.name {
                    record.name = collection.name
                    if desired.lowercased() != record.folderName.lowercased() {
                        // Renamed on Instagram: rename the folder too, unless something is in the way.
                        taken.remove(record.folderName.lowercased())
                        let newName = LibraryNaming.unique(desired, taken: taken)
                        let oldURL = root.appendingPathComponent(record.folderName, isDirectory: true)
                        let newURL = root.appendingPathComponent(newName, isDirectory: true)
                        if !fm.fileExists(atPath: oldURL.path) {
                            record.folderName = newName
                        } else if !fm.fileExists(atPath: newURL.path), (try? fm.moveItem(at: oldURL, to: newURL)) != nil {
                            record.folderName = newName
                        }
                        taken.insert(record.folderName.lowercased())
                    }
                }
                ordered.append(record)
            } else {
                let folderName = LibraryNaming.unique(desired, taken: taken)
                taken.insert(folderName.lowercased())
                var record = CollectionRecord(id: collection.id, name: collection.name, kind: collection.kind, folderName: folderName)
                record.remoteCount = collection.mediaCount
                ordered.append(record)
                membership[collection.id] = []
            }
        }
        if authoritative {
            // Instagram's order (Unsorted is moved after All Posts below), then the ones Instagram no longer lists.
            for record in current where existing[record.id] != nil && record.kind.isSaveboxManaged {
                ordered.append(record)
            }
            for var record in current where existing[record.id] != nil && !record.kind.isSaveboxManaged {
                record.deletedRemotely = true
                ordered.append(record)
            }
        } else {
            // A partial list: keep the existing order and add new collections at the end.
            let updated = Dictionary(ordered.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let known = Set(current.map(\.id))
            ordered = current.map { updated[$0.id] ?? $0 } + ordered.filter { !known.contains($0.id) }
        }
        existing = [:]
        manifest!.collections = Self.inDisplayOrder(ordered)
        headerDirty = true
        return manifest!.collections
    }

    /// Named collections mentioned by saved posts (`saved_collection_ids`) that are not on record yet.
    public func unknownCollectionIDsFromPosts() -> [String] {
        guard let manifest else { return [] }
        let known = Set(manifest.collections.map(\.id))
        var seen = Set<String>()
        var result: [String] = []
        let allPosts = manifest.collection(RemoteCollection.allPostsID)?.allPostIDs ?? Array(manifest.posts.keys)
        for id in allPosts {
            for collectionID in manifest.posts[id]?.post.savedCollectionIDs ?? []
            where !collectionID.isEmpty && !known.contains(collectionID) && seen.insert(collectionID).inserted {
                result.append(collectionID)
            }
        }
        return result
    }

    /// Fills a collection from the labels on All Posts, for when its own feed cannot be read.
    /// Returns the member post ids, in All Posts order.
    public func adoptMembershipFromAllPosts(collectionID: String, complete: Bool) throws -> [String] {
        guard manifest != nil else { throw LibraryError.notOpen }
        guard let index = collectionIndex(collectionID) else { throw LibraryError.noCollection(collectionID) }
        let allPosts = manifest!.collection(RemoteCollection.allPostsID)?.postIDs ?? []
        let members = allPosts.filter { manifest!.posts[$0]?.post.savedCollectionIDs?.contains(collectionID) == true }
        for id in members where membership[collectionID, default: []].insert(id).inserted {
            manifest!.collections[index].postIDs.append(id)
        }
        headerDirty = true
        try finishListing(collectionID: collectionID, orderedPostIDs: members, complete: complete)
        return members
    }

    /// Files every recorded All Posts post into the named collections its labels mention.
    /// Returns the posts that joined a collection, so their files can be placed there.
    public func adoptCollectionLabels() -> [String] {
        guard manifest != nil, let allPosts = manifest!.collection(RemoteCollection.allPostsID) else { return [] }
        var named: [String: Int] = [:]
        for (index, record) in manifest!.collections.enumerated() where record.kind == .named {
            named[record.id] = index
        }
        guard !named.isEmpty else { return [] }
        var joined: [String] = []
        for id in allPosts.postIDs {
            var added = false
            for label in manifest!.posts[id]?.post.savedCollectionIDs ?? [] {
                guard let index = named[label], membership[label, default: []].insert(id).inserted else { continue }
                manifest!.collections[index].postIDs.append(id)
                added = true
            }
            if added { joined.append(id) }
        }
        if !joined.isEmpty { headerDirty = true }
        return joined
    }

    // MARK: Order

    /// All Posts, Unsorted, the collections, the ones deleted on Instagram, then Highlights and
    /// its highlights, then Story Archive and its months (newest first). Within each group the
    /// order is kept.
    static func inDisplayOrder(_ records: [CollectionRecord]) -> [CollectionRecord] {
        func rank(_ record: CollectionRecord) -> Int {
            switch record.kind {
            case .allPosts: return 0
            case .others: return 1
            case .named: return record.deletedRemotely ? 3 : 2
            case .highlights: return 4
            case .highlight: return 5
            case .storyArchive: return 6
            case .storyMonth: return 7
            }
        }
        let months = records.filter { $0.kind == .storyMonth }.sorted { $0.id > $1.id }
        let others = records.enumerated().filter { $0.element.kind != .storyMonth }
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
        return others + months
    }

    // MARK: Stories

    /// The Highlights or Story Archive section record, adding it if needed.
    private func ensureStorySection(_ kind: CollectionKind) {
        let id = kind == .highlights ? RemoteCollection.highlightsID : RemoteCollection.storyArchiveID
        guard manifest != nil, collectionIndex(id) == nil else { return }
        let name = kind == .highlights ? "Highlights" : "Story Archive"
        var taken: Set<String> = [LibraryNaming.dataFolder.lowercased(), LibraryNaming.galleryFile.lowercased()]
        for record in manifest!.collections { taken.insert(record.folderName.lowercased()) }
        manifest!.collections.append(CollectionRecord(id: id, name: name, kind: kind, folderName: LibraryNaming.unique(name, taken: taken)))
        membership[id] = []
        manifest!.collections = Self.inDisplayOrder(manifest!.collections)
        headerDirty = true
    }

    /// Makes sure the Highlights and Story Archive sections exist, so they can be shown and chosen.
    public func ensureStorySections() {
        ensureStorySection(.highlights)
        ensureStorySection(.storyArchive)
    }

    /// Brings the recorded highlights in line with Instagram's: one folder each, inside the
    /// Highlights folder. Highlights deleted on Instagram are kept (flagged), like collections.
    @discardableResult
    public func syncHighlights(_ remote: [RemoteCollection]) throws -> [CollectionRecord] {
        guard manifest != nil else { throw LibraryError.notOpen }
        ensureStorySection(.highlights)
        let section = manifest!.collection(RemoteCollection.highlightsID)!.folderName
        var taken = Set(manifest!.collections.filter { $0.kind == .highlight }.map { $0.folderName.lowercased() })
        var listed = Set<String>()
        for highlight in remote {
            listed.insert(highlight.id)
            if let index = collectionIndex(highlight.id) {
                manifest!.collections[index].name = highlight.name
                manifest!.collections[index].remoteCount = highlight.mediaCount
                manifest!.collections[index].deletedRemotely = false
            } else {
                let folder = LibraryNaming.unique(section + "/" + LibraryNaming.sanitized(highlight.name, fallback: "Highlight"), taken: taken)
                taken.insert(folder.lowercased())
                var record = CollectionRecord(id: highlight.id, name: highlight.name, kind: .highlight, folderName: folder)
                record.remoteCount = highlight.mediaCount
                manifest!.collections.append(record)
                membership[highlight.id] = []
            }
        }
        for index in manifest!.collections.indices where manifest!.collections[index].kind == .highlight && !listed.contains(manifest!.collections[index].id) {
            manifest!.collections[index].deletedRemotely = true
        }
        // Instagram's order of highlights.
        let order = Dictionary(remote.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let highlights = manifest!.collections.filter { $0.kind == .highlight }
            .sorted { (order[$0.id] ?? Int.max) < (order[$1.id] ?? Int.max) }
        manifest!.collections = Self.inDisplayOrder(manifest!.collections.filter { $0.kind != .highlight } + highlights)
        headerDirty = true
        return highlights
    }

    /// Records the archive's days as months: one folder per month inside the Story Archive
    /// folder. Returns each month's days.
    @discardableResult
    public func syncArchiveMonths(_ days: [StoryDay]) throws -> [String: [StoryDay]] {
        guard manifest != nil else { throw LibraryError.notOpen }
        ensureStorySection(.storyArchive)
        let section = manifest!.collection(RemoteCollection.storyArchiveID)!.folderName
        let months = Dictionary(grouping: days, by: \.monthID)
        let title = DateFormatter()
        title.setLocalizedDateFormatFromTemplate("MMMM yyyy")
        for (monthID, monthDays) in months {
            let count = monthDays.reduce(0) { $0 + ($1.mediaCount ?? 0) }
            if let index = collectionIndex(monthID) {
                manifest!.collections[index].remoteCount = count > 0 ? count : nil
            } else {
                let stamp = String(monthID.dropFirst("archive:".count))
                var record = CollectionRecord(
                    id: monthID, name: monthDays.first.map { title.string(from: $0.date) } ?? stamp,
                    kind: .storyMonth, folderName: section + "/" + stamp
                )
                record.remoteCount = count > 0 ? count : nil
                manifest!.collections.append(record)
                membership[monthID] = []
            }
        }
        manifest!.collections = Self.inDisplayOrder(manifest!.collections)
        headerDirty = true
        return months
    }

    /// The archive days of a month whose stories are not all on record yet.
    public func storyDaysToFetch(monthID: String, days: [StoryDay]) -> [StoryDay] {
        let known = manifest?.collection(monthID)?.storyDays ?? [:]
        return days.filter { day in
            guard let count = known[day.id] else { return true }
            return day.mediaCount.map { $0 != count } ?? false
        }
    }

    public func markStoryDayFetched(monthID: String, dayID: String, count: Int) {
        guard manifest != nil, let index = collectionIndex(monthID) else { return }
        manifest!.collections[index].storyDays = (manifest!.collections[index].storyDays ?? [:]).merging([dayID: count]) { _, new in new }
        headerDirty = true
    }

    /// Section ids stand for every folder in them.
    private func expanded(_ collectionIDs: Set<String>) -> Set<String> {
        var result = collectionIDs
        guard let manifest else { return result }
        if collectionIDs.contains(RemoteCollection.highlightsID) {
            result.formUnion(manifest.collections.filter { $0.kind == .highlight }.map(\.id))
        }
        if collectionIDs.contains(RemoteCollection.storyArchiveID) {
            result.formUnion(manifest.collections.filter { $0.kind == .storyMonth }.map(\.id))
        }
        return result
    }

    // MARK: Sorting into folders

    private func inAnyNamedCollection(_ postID: String) -> Bool {
        guard let manifest else { return false }
        return manifest.collections.contains { $0.kind == .named && membership[$0.id]?.contains(postID) == true }
    }

    private func inOthers(_ postID: String) -> Bool {
        membership[RemoteCollection.othersID]?.contains(postID) == true
    }

    /// Earlier versions called the folder for posts in no collection "Others"; it is "Unsorted" now.
    private func renameOldOthersFolder() {
        guard let root, let index = collectionIndex(RemoteCollection.othersID),
              manifest!.collections[index].name == "Others" else { return }
        manifest!.collections[index].name = LibraryNaming.unsortedName
        let old = manifest!.collections[index].folderName
        var taken: Set<String> = [LibraryNaming.dataFolder.lowercased(), LibraryNaming.galleryFile.lowercased()]
        for record in manifest!.collections where record.id != RemoteCollection.othersID { taken.insert(record.folderName.lowercased()) }
        let new = LibraryNaming.unique(LibraryNaming.unsortedName, taken: taken)
        let oldURL = root.appendingPathComponent(old, isDirectory: true)
        let newURL = root.appendingPathComponent(new, isDirectory: true)
        if !fm.fileExists(atPath: oldURL.path) {
            manifest!.collections[index].folderName = new
        } else if !fm.fileExists(atPath: newURL.path), (try? fm.moveItem(at: oldURL, to: newURL)) != nil {
            manifest!.collections[index].folderName = new
        }
        headerDirty = true
    }

    /// The Unsorted folder's position in the collection list, adding it if needed.
    @discardableResult
    private func ensureOthers() -> Int? {
        guard manifest != nil else { return nil }
        if let index = collectionIndex(RemoteCollection.othersID) { return index }
        var taken: Set<String> = [LibraryNaming.dataFolder.lowercased(), LibraryNaming.galleryFile.lowercased()]
        for record in manifest!.collections { taken.insert(record.folderName.lowercased()) }
        let record = CollectionRecord(
            id: RemoteCollection.othersID, name: LibraryNaming.unsortedName, kind: .others,
            folderName: LibraryNaming.unique(LibraryNaming.unsortedName, taken: taken)
        )
        // Unsorted is part of All Posts: right after it.
        let position = manifest!.collections.firstIndex(where: { $0.kind == .allPosts }).map { $0 + 1 } ?? 0
        manifest!.collections.insert(record, at: position)
        membership[RemoteCollection.othersID] = []
        headerDirty = true
        return position
    }

    /// Takes a post out of Unsorted because it turned out to be in a collection. Its copy in the
    /// Unsorted folder is removed only when another copy is on disk; otherwise it is moved into one
    /// of the post's folders.
    private func leaveOthers(_ postID: String) {
        guard let root, let index = collectionIndex(RemoteCollection.othersID),
              membership[RemoteCollection.othersID]?.remove(postID) != nil else { return }
        manifest!.collections[index].postIDs.removeAll { $0 == postID }
        manifest!.collections[index].removedPostIDs.removeAll { $0 == postID }
        headerDirty = true
        let othersFolder = root.appendingPathComponent(manifest!.collections[index].folderName, isDirectory: true)
        let otherFolders = memberFolders(of: postID)
        for file in manifest!.posts[postID]?.files ?? [] {
            let copy = othersFolder.appendingPathComponent(file.fileName)
            guard fm.fileExists(atPath: copy.path) else { continue }
            if otherFolders.contains(where: { existsNonEmpty($0.appendingPathComponent(file.fileName)) }) {
                try? fm.removeItem(at: copy)
            } else if let destination = otherFolders.first {
                try? fm.createDirectory(at: destination, withIntermediateDirectories: true)
                try? fm.moveItem(at: copy, to: destination.appendingPathComponent(file.fileName))
            }
        }
    }

    /// Files every recorded post into the folders it belongs to: each collection its labels
    /// mention, and Unsorted for posts saved in no collection. Works only on what is recorded; it
    /// does not contact Instagram. Returns the posts whose folders changed, in All Posts order,
    /// so their files can be placed (cloned) into the new folders.
    public func sortIntoFolders() -> [String] {
        guard manifest != nil, let allPosts = manifest!.collection(RemoteCollection.allPostsID) else { return [] }
        guard let othersIndex = ensureOthers() else { return [] }
        var changed = Set(adoptCollectionLabels())
        for id in allPosts.postIDs {
            let named = inAnyNamedCollection(id)
            if !named, membership[RemoteCollection.othersID, default: []].insert(id).inserted {
                manifest!.collections[othersIndex].postIDs.append(id)
                headerDirty = true
                changed.insert(id)
            } else if named, inOthers(id) {
                leaveOthers(id)
                changed.insert(id)
            }
        }
        return allPosts.postIDs.filter { changed.contains($0) }
    }

    /// Sorts every downloaded post into its folders (see `sortIntoFolders`) and puts a copy
    /// (an APFS clone, which takes no extra space) into each folder that lacks one. Offline;
    /// `progress` is called now and then with (posts checked, posts in total).
    public func placeAllDownloads(includeVideos: Bool, progress: (@Sendable (Int, Int) -> Void)? = nil) -> (posts: Int, files: Int) {
        _ = sortIntoFolders()
        guard let manifest else { return (0, 0) }
        let downloaded = manifest.posts.values.filter { !$0.files.isEmpty }.map(\.id)
        var posts = 0
        var files = 0
        for (number, id) in downloaded.enumerated() {
            if let plan = try? plan(postID: id, includeVideos: includeVideos), plan.placed > 0 {
                posts += 1
                files += plan.placed
            }
            if number % 200 == 0 { progress?(number, downloaded.count) }
        }
        progress?(downloaded.count, downloaded.count)
        return (posts, files)
    }

    /// Whether the person keeps the collection on the Mac.
    public func setKeepOffline(collectionID: String, _ keep: Bool) {
        guard manifest != nil else { return }
        if collectionID == RemoteCollection.othersID { ensureOthers() }
        guard let index = collectionIndex(collectionID) else { return }
        manifest!.collections[index].keepOffline = keep
        headerDirty = true
    }

    /// Whether the post belongs to any of the collections (a section counts as all its folders).
    public func isMember(_ postID: String, ofAnyOf collectionIDs: Set<String>) -> Bool {
        expanded(collectionIDs).contains { membership[$0]?.contains(postID) == true }
    }

    // MARK: Listing

    /// Records one page of a collection's posts: metadata, raw JSON and membership. When the
    /// page is from All Posts, each post is also filed into the named collections its labels
    /// mention (or Unsorted), so collection folders fill in without listing every collection separately.
    public func ingest(_ posts: [RemotePost], collectionID: String, saveRawMetadata: Bool, includeVideos: Bool) throws -> [IngestResult] {
        guard manifest != nil, let root else { throw LibraryError.notOpen }
        let listingAllPosts = collectionID == RemoteCollection.allPostsID
        // Added first: adding it moves the positions of the collections after it.
        let othersIndex = listingAllPosts ? ensureOthers() : nil
        guard let index = collectionIndex(collectionID) else { throw LibraryError.noCollection(collectionID) }
        let postsFolder = root.appendingPathComponent(LibraryNaming.dataFolder).appendingPathComponent("posts", isDirectory: true)
        var named: [String: Int] = [:]
        if listingAllPosts {
            for (i, record) in manifest!.collections.enumerated() where record.kind == .named { named[record.id] = i }
        }
        var results: [IngestResult] = []
        let now = Date()

        for remote in posts {
            let id = remote.post.id
            let wasMember = membership[collectionID]?.contains(id) ?? false
            if let known = manifest!.posts[id] {
                if known.post != remote.post {
                    manifest!.posts[id]!.post = remote.post
                    touch(id)
                }
            } else {
                manifest!.posts[id] = PostRecord(post: remote.post, firstSeenAt: now)
                touch(id)
            }
            if !wasMember {
                membership[collectionID, default: []].insert(id)
                manifest!.collections[index].postIDs.append(id)
                headerDirty = true
            }
            var joined = false
            for label in remote.post.savedCollectionIDs ?? [] {
                guard let i = named[label], membership[label, default: []].insert(id).inserted else { continue }
                manifest!.collections[i].postIDs.append(id)
                headerDirty = true
                joined = true
            }
            if let othersIndex, !inAnyNamedCollection(id), membership[RemoteCollection.othersID, default: []].insert(id).inserted {
                manifest!.collections[othersIndex].postIDs.append(id)
                headerDirty = true
                joined = true
            }
            if inOthers(id), inAnyNamedCollection(id) {
                // Listed in a collection after all: it no longer belongs in Unsorted.
                leaveOthers(id)
                joined = true
            }
            if saveRawMetadata {
                let file = postsFolder.appendingPathComponent("\(LibraryNaming.sanitized(id, fallback: "post")).json")
                if !fm.fileExists(atPath: file.path) {
                    try? remote.rawJSON.write(to: file, options: .atomic)
                }
            }
            let record = manifest!.posts[id]!
            results.append(IngestResult(
                postID: id, wasMember: wasMember,
                isComplete: record.isComplete(includingVideos: includeVideos),
                isUnavailable: record.unavailableReason != nil,
                joinedCollections: joined
            ))
        }
        return results
    }

    /// Stores the order Instagram returned. With `complete`, posts that were not listed are
    /// moved to the collection's "removed" list (their files stay).
    public func finishListing(collectionID: String, orderedPostIDs: [String], complete: Bool) throws {
        guard manifest != nil else { throw LibraryError.notOpen }
        guard let index = collectionIndex(collectionID) else { return }
        var seen = Set<String>()
        let listed = orderedPostIDs.filter { seen.insert($0).inserted }
        let now = Date()
        let current = manifest!.collections[index].postIDs
        let removed = manifest!.collections[index].removedPostIDs

        if complete {
            var goneSeen = Set<String>()
            let gone = (current + removed).filter { !seen.contains($0) && goneSeen.insert($0).inserted }
            manifest!.collections[index].removedPostIDs = gone
            manifest!.collections[index].postIDs = listed
            manifest!.collections[index].lastFullListingAt = now
            manifest!.collections[index].resumeCursor = nil
            manifest!.collections[index].resumeSavedAt = nil
        } else {
            manifest!.collections[index].postIDs = listed + current.filter { !seen.contains($0) }
            manifest!.collections[index].removedPostIDs = removed.filter { !seen.contains($0) }
        }
        manifest!.collections[index].lastSyncedAt = now
        headerDirty = true
    }

    /// Remembers where an unfinished first listing got to.
    public func saveResumePoint(collectionID: String, cursor: String?) {
        guard manifest != nil, let index = collectionIndex(collectionID) else { return }
        manifest!.collections[index].resumeCursor = cursor
        manifest!.collections[index].resumeSavedAt = cursor == nil ? nil : Date()
        headerDirty = true
    }

    /// Every post of the collection has now been listed at least once (over several backups).
    public func markListedToEnd(collectionID: String) {
        guard manifest != nil, let index = collectionIndex(collectionID) else { return }
        manifest!.collections[index].lastFullListingAt = Date()
        manifest!.collections[index].resumeCursor = nil
        manifest!.collections[index].resumeSavedAt = nil
        manifest!.collections[index].lastSyncedAt = Date()
        headerDirty = true
    }

    // MARK: Files

    private func memberFolders(of postID: String) -> [URL] {
        guard let manifest, let root else { return [] }
        return manifest.collections
            .filter { membership[$0.id]?.contains(postID) == true }
            .map { root.appendingPathComponent($0.folderName, isDirectory: true) }
    }

    private func existsNonEmpty(_ url: URL) -> Bool {
        guard let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value else { return false }
        return size > 0
    }

    private func fileSize(_ url: URL) -> Int64 {
        ((try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value) ?? 0
    }

    /// Works out what a post still needs. Files that already exist in one collection folder are
    /// copied (cloned) into the post's other collection folders right away; only assets with no
    /// local copy at all are returned for download.
    public func plan(postID: String, includeVideos: Bool) throws -> PlacementPlan {
        guard manifest != nil else { throw LibraryError.notOpen }
        guard var record = manifest!.posts[postID] else { throw LibraryError.unknownPost(postID) }
        let folders = memberFolders(of: postID)
        guard !folders.isEmpty else { throw LibraryError.noCollection(postID) }

        var missing: [MediaAsset] = []
        var placed = 0
        var changed = false

        for asset in record.post.assets {
            var fileName = record.file(forAsset: asset.id)?.fileName
            var source: URL?
            if let name = fileName {
                source = folders.map { $0.appendingPathComponent(name) }.first(where: existsNonEmpty)
            }
            if source == nil {
                // No record, or the recorded file is gone: look for a file with the expected name.
                // This is how an interrupted run, or a rebuilt index, finds what is already there.
                let base = LibraryNaming.baseName(post: record.post, asset: asset)
                search: for folder in folders {
                    for ext in LibraryNaming.knownExtensions {
                        let candidate = folder.appendingPathComponent("\(base).\(ext)")
                        if existsNonEmpty(candidate) {
                            source = candidate
                            fileName = candidate.lastPathComponent
                            break search
                        }
                    }
                }
                if let source, let name = fileName {
                    let modified = (try? fm.attributesOfItem(atPath: source.path)[.modificationDate] as? Date) ?? Date()
                    record.files.removeAll { $0.assetID == asset.id }
                    record.files.append(FileRecord(
                        assetID: asset.id, index: asset.index, kind: asset.kind, fileName: name,
                        byteCount: fileSize(source), downloadedAt: modified
                    ))
                    changed = true
                }
            }

            guard let source, let name = fileName else {
                if record.file(forAsset: asset.id) != nil {
                    record.files.removeAll { $0.assetID == asset.id }
                    changed = true
                }
                if includeVideos || asset.kind != .video { missing.append(asset) }
                continue
            }
            for folder in folders {
                let destination = folder.appendingPathComponent(name)
                if destination.path == source.path || existsNonEmpty(destination) { continue }
                do {
                    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                    try? fm.removeItem(at: destination)
                    try place(source, at: destination)
                    placed += 1
                } catch {
                    log.warning("Could not copy \(name) into \(folder.lastPathComponent): \(error.localizedDescription)")
                }
            }
        }

        if changed {
            record.files.sort { $0.index < $1.index }
            manifest!.posts[postID] = record
            touch(postID)
        }
        return PlacementPlan(record: record, missing: missing, placed: placed)
    }

    /// Moves a finished download into the library and records it.
    @discardableResult
    public func install(tempFile: URL, contentType: String?, asset: MediaAsset, postID: String) throws -> PostRecord {
        guard manifest != nil else { throw LibraryError.notOpen }
        guard manifest!.posts[postID] != nil else { throw LibraryError.unknownPost(postID) }
        let post = manifest!.posts[postID]!.post
        let folders = memberFolders(of: postID)
        guard let primary = folders.first else { throw LibraryError.noCollection(postID) }

        let ext = LibraryNaming.fileExtension(contentType: contentType, url: asset.url, kind: asset.kind)
        let fileName = "\(LibraryNaming.baseName(post: post, asset: asset)).\(ext)"
        try fm.createDirectory(at: primary, withIntermediateDirectories: true)
        let destination = primary.appendingPathComponent(fileName)
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: tempFile, to: destination)

        // Date the file like the post, so Finder can sort a collection chronologically.
        if let takenAt = post.takenAt {
            try? fm.setAttributes([.creationDate: takenAt, .modificationDate: takenAt], ofItemAtPath: destination.path)
        }
        for folder in folders.dropFirst() {
            let copy = folder.appendingPathComponent(fileName)
            do {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                try? fm.removeItem(at: copy)
                try place(destination, at: copy)
            } catch {
                log.warning("Could not copy \(fileName) into \(folder.lastPathComponent): \(error.localizedDescription)")
            }
        }

        let file = FileRecord(
            assetID: asset.id, index: asset.index, kind: asset.kind, fileName: fileName,
            byteCount: fileSize(destination), downloadedAt: Date()
        )
        manifest!.posts[postID]!.files.removeAll { $0.assetID == asset.id }
        manifest!.posts[postID]!.files.append(file)
        manifest!.posts[postID]!.files.sort { $0.index < $1.index }
        manifest!.posts[postID]!.unavailableReason = nil
        touch(postID)
        return manifest!.posts[postID]!
    }

    /// Clone on APFS (no extra space), else hard link, else a plain copy.
    private func place(_ source: URL, at destination: URL) throws {
        if clonefile(source.path, destination.path, 0) == 0 { return }
        if link(source.path, destination.path) == 0 { return }
        try fm.copyItem(at: source, to: destination)
    }

    /// Replaces a post's metadata (fresh download URLs) while keeping its files.
    public func update(_ remote: RemotePost) {
        guard let known = manifest?.posts[remote.post.id], known.post != remote.post else { return }
        manifest!.posts[remote.post.id]!.post = remote.post
        touch(remote.post.id)
    }

    public func markUnavailable(postID: String, reason: String) {
        guard manifest?.posts[postID] != nil else { return }
        manifest!.posts[postID]!.unavailableReason = reason
        touch(postID)
    }

    /// Records that a download was tried and failed, so the post shows under Failed to Download.
    public func markDownloadFailed(postID: String, reason: String, at date: Date = Date()) {
        guard manifest?.posts[postID] != nil else { return }
        let attempts = (manifest!.posts[postID]!.downloadFailure?.attempts ?? 0) + 1
        manifest!.posts[postID]!.downloadFailure = DownloadFailure(reason: reason, at: date, attempts: attempts)
        touch(postID)
    }

    public func clearDownloadFailure(postID: String) {
        guard manifest?.posts[postID]?.downloadFailure != nil else { return }
        manifest!.posts[postID]!.downloadFailure = nil
        touch(postID)
    }

    /// Posts whose download failed or that are gone on Instagram, most recent failure first.
    public func failedPostIDs() -> [String] {
        guard let manifest else { return [] }
        return manifest.posts.values
            .filter(\.failedToDownload)
            .sorted { ($0.downloadFailure?.at ?? $0.firstSeenAt, $0.id) > ($1.downloadFailure?.at ?? $1.firstSeenAt, $1.id) }
            .map(\.id)
    }

    /// Marks posts named in earlier warnings (file base name and reason) as failed, when they are
    /// still not on disk. Used once to bring failures from before they were recorded into view.
    @discardableResult
    public func adoptFailures(_ entries: [(baseName: String, reason: String, at: Date)]) -> Int {
        guard manifest != nil, !entries.isEmpty else { return 0 }
        var wanted: [String: (reason: String, at: Date)] = [:]
        for entry in entries { wanted[entry.baseName] = (entry.reason, entry.at) }
        var found: [String: (reason: String, at: Date)] = [:]
        for record in manifest!.posts.values where record.downloadFailure == nil && record.unavailableReason == nil {
            for asset in record.post.assets where record.file(forAsset: asset.id) == nil {
                if let hit = wanted[LibraryNaming.baseName(post: record.post, asset: asset)] {
                    found[record.id] = hit
                    break
                }
            }
        }
        for (id, hit) in found {
            manifest!.posts[id]!.downloadFailure = DownloadFailure(reason: hit.reason, at: hit.at)
            touch(id)
        }
        return found.count
    }

    public func record(for postID: String) -> PostRecord? {
        manifest?.posts[postID]
    }

    /// Known posts that still lack files and are not known to be gone.
    public func incompletePostIDs(includeVideos: Bool, within collectionIDs: Set<String>? = nil) -> [String] {
        guard let manifest else { return [] }
        let wanted = collectionIDs.map(expanded)
        var result: [String] = []
        var seen = Set<String>()
        for collection in manifest.collections where wanted?.contains(collection.id) ?? true {
            for id in collection.allPostIDs where seen.insert(id).inserted {
                guard let record = manifest.posts[id], record.unavailableReason == nil else { continue }
                if !record.isComplete(includingVideos: includeVideos) { result.append(id) }
            }
        }
        return result
    }

    /// How much is on disk so far: posts with all their files, and their bytes. With
    /// `collectionIDs`, only posts in those collections count.
    public func completedTotals(includeVideos: Bool, within collectionIDs: Set<String>? = nil) -> (posts: Int, bytes: Int64) {
        guard let manifest else { return (0, 0) }
        var posts = 0
        var bytes: Int64 = 0
        for record in manifest.posts.values where !record.files.isEmpty {
            if let collectionIDs, !isMember(record.id, ofAnyOf: collectionIDs) { continue }
            bytes += record.byteCount
            if record.isComplete(includingVideos: includeVideos) { posts += 1 }
        }
        return (posts, bytes)
    }

    /// A fresh path for a download in progress, on the same volume as the library.
    public func temporaryFileURL() throws -> URL {
        guard let root else { throw LibraryError.notOpen }
        let incoming = root.appendingPathComponent(LibraryNaming.dataFolder).appendingPathComponent(LibraryNaming.incomingFolder, isDirectory: true)
        if !fm.fileExists(atPath: incoming.path) {
            try fm.createDirectory(at: incoming, withIntermediateDirectories: true)
        }
        return incoming.appendingPathComponent("\(UUID().uuidString).part")
    }

    /// Free space on the backup's disk that can be written right now. The "important usage"
    /// figure counts space macOS could purge later, which is not there when a download lands.
    public func availableCapacity() -> Int64? {
        guard let root else { return nil }
        let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        if let plain = values?.volumeAvailableCapacity { return Int64(plain) }
        return values?.volumeAvailableCapacityForImportantUsage
    }

    // MARK: Saving

    public func markBackupFinished() {
        manifest?.lastBackupAt = Date()
        headerDirty = true
    }

    public func flushIfDue(every interval: TimeInterval = 10) {
        guard dirty, Date().timeIntervalSince(lastFlush) >= interval else { return }
        do { try flush() } catch { log.error("Could not save the library index: \(error.localizedDescription)") }
    }

    /// Writes the changed parts of the index: first the post records, then `library.json`, so the
    /// header never points at records that are not on disk yet.
    public func flush() throws {
        guard manifest != nil, let root, dirty else { return }
        let dataFolder = root.appendingPathComponent(LibraryNaming.dataFolder, isDirectory: true)
        let indexFolder = dataFolder.appendingPathComponent(LibraryNaming.indexFolder, isDirectory: true)
        try fm.createDirectory(at: indexFolder, withIntermediateDirectories: true)

        if !dirtyShards.isEmpty {
            var parts: [Int: [String: PostRecord]] = [:]
            for (id, record) in manifest!.posts {
                let shard = Self.shard(of: id)
                if dirtyShards.contains(shard) { parts[shard, default: [:]][id] = record }
            }
            for shard in dirtyShards.sorted() {
                let url = indexFolder.appendingPathComponent(String(format: "posts-%04d.json", shard))
                if let part = parts[shard] {
                    try Self.encoder.encode(part).write(to: url, options: .atomic)
                } else {
                    try? fm.removeItem(at: url)
                }
            }
            dirtyShards = []
        }

        manifest!.updatedAt = Date()
        manifest!.formatVersion = LibraryManifest.currentFormat
        let header = ManifestFile(
            formatVersion: LibraryManifest.currentFormat,
            account: manifest!.account,
            createdAt: manifest!.createdAt,
            updatedAt: manifest!.updatedAt,
            lastBackupAt: manifest!.lastBackupAt,
            collections: manifest!.collections,
            posts: nil
        )
        try Self.encoder.encode(header).write(to: dataFolder.appendingPathComponent(LibraryNaming.manifestFile), options: .atomic)
        headerDirty = false
        lastFlush = Date()
    }

    /// Writes the offline gallery page and its data file.
    public func exportGallery() throws {
        guard let manifest, let root else { throw LibraryError.notOpen }
        try GalleryExporter.write(manifest: manifest, to: root)
    }

    // MARK: Coding

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    /// Where a recorded file lives inside a collection's folder.
    public static func fileURL(root: URL, collection: CollectionRecord, file: FileRecord) -> URL {
        root.appendingPathComponent(collection.folderName, isDirectory: true).appendingPathComponent(file.fileName)
    }
}

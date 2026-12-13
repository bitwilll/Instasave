import Foundation
import Darwin

/// Owns the backup folder: the manifest, folder and file naming, and putting files in place.
public actor LibraryStore {
    private let log: Log
    private let fm = FileManager.default
    private var root: URL?
    private var manifest: LibraryManifest?
    /// collection id → every post id recorded for it (current and removed).
    private var membership: [String: Set<String>] = [:]
    private var dirty = false
    private var lastFlush = Date.distantPast

    public init(log: Log = Log()) {
        self.log = log
    }

    public var rootURL: URL? { root }

    public func snapshot() -> LibraryManifest? { manifest }

    // MARK: Opening

    /// Opens the library for `account` under `backupRoot`, creating it on first use.
    @discardableResult
    public func open(account: Account, backupRoot: URL) throws -> LibraryManifest {
        if var current = manifest, let root, current.account.id == account.id,
           root.deletingLastPathComponent().standardizedFileURL.path == backupRoot.standardizedFileURL.path {
            if current.account != account {
                current.account = account
                manifest = current
                dirty = true
            }
            return current
        }
        try? flush()
        manifest = nil
        root = nil
        membership = [:]

        do {
            try fm.createDirectory(at: backupRoot, withIntermediateDirectories: true)
        } catch {
            throw LibraryError.cannotCreate(backupRoot.path)
        }
        let folder = locateFolder(for: account, in: backupRoot)
        let dataFolder = folder.appendingPathComponent(LibraryNaming.dataFolder, isDirectory: true)
        do {
            try fm.createDirectory(at: dataFolder.appendingPathComponent("posts", isDirectory: true), withIntermediateDirectories: true)
        } catch {
            throw LibraryError.cannotCreate(dataFolder.path)
        }

        // Left-over partial downloads from an interrupted run are worthless: clear them.
        let incoming = dataFolder.appendingPathComponent(LibraryNaming.incomingFolder, isDirectory: true)
        try? fm.removeItem(at: incoming)
        try fm.createDirectory(at: incoming, withIntermediateDirectories: true)

        let manifestURL = dataFolder.appendingPathComponent(LibraryNaming.manifestFile)
        var loaded: LibraryManifest
        if let data = try? Data(contentsOf: manifestURL) {
            do {
                loaded = try Self.decoder.decode(LibraryManifest.self, from: data)
                loaded.account = account
            } catch {
                // Never overwrite a manifest we could not read: set it aside and rebuild.
                let stamp = Int(Date().timeIntervalSince1970)
                let aside = dataFolder.appendingPathComponent("library.unreadable-\(stamp).json")
                try? fm.moveItem(at: manifestURL, to: aside)
                log.error("The library index could not be read (\(error.localizedDescription)); kept it as \(aside.lastPathComponent) and started a new one. Files already downloaded will be recognised by name.")
                loaded = LibraryManifest(account: account)
            }
        } else {
            loaded = LibraryManifest(account: account)
        }

        if let data = try? Self.encoder.encode(account) {
            try? data.write(to: dataFolder.appendingPathComponent("account.json"), options: .atomic)
        }

        manifest = loaded
        root = folder
        membership = Dictionary(uniqueKeysWithValues: loaded.collections.map { ($0.id, Set($0.allPostIDs)) })
        dirty = true
        log.info("Library opened at \(folder.path) (\(loaded.posts.count) post(s) on record).")
        return loaded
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
        guard var manifest, let root else { throw LibraryError.notOpen }
        var existing = Dictionary(uniqueKeysWithValues: manifest.collections.map { ($0.id, $0) })
        var taken: Set<String> = [LibraryNaming.dataFolder.lowercased(), LibraryNaming.galleryFile.lowercased()]
        for record in manifest.collections { taken.insert(record.folderName.lowercased()) }

        var ordered: [CollectionRecord] = []
        for collection in remote {
            let desired = collection.kind == .allPosts
                ? "All Posts"
                : LibraryNaming.sanitized(collection.name, fallback: "Collection \(collection.id)")
            if var record = existing.removeValue(forKey: collection.id) {
                record.deletedRemotely = false
                record.remoteCount = collection.mediaCount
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
            // Instagram's order, then the ones it no longer lists.
            for var record in manifest.collections where existing[record.id] != nil {
                record.deletedRemotely = true
                ordered.append(record)
            }
        } else {
            // A partial list: keep the existing order and add new collections at the end.
            let updated = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, $0) })
            let known = Set(manifest.collections.map(\.id))
            ordered = manifest.collections.map { updated[$0.id] ?? $0 } + ordered.filter { !known.contains($0.id) }
        }
        manifest.collections = ordered
        self.manifest = manifest
        dirty = true
        return ordered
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
        guard let manifest else { throw LibraryError.notOpen }
        let allPosts = manifest.collection(RemoteCollection.allPostsID)?.postIDs ?? []
        let members = allPosts.filter { manifest.posts[$0]?.post.savedCollectionIDs?.contains(collectionID) == true }
        guard let index = manifest.collections.firstIndex(where: { $0.id == collectionID }) else {
            throw LibraryError.noCollection(collectionID)
        }
        var updated = manifest
        var set = membership[collectionID] ?? []
        for id in members where set.insert(id).inserted {
            updated.collections[index].postIDs.append(id)
        }
        membership[collectionID] = set
        self.manifest = updated
        dirty = true
        try finishListing(collectionID: collectionID, orderedPostIDs: members, complete: complete)
        return members
    }

    // MARK: Listing

    /// Records one page of a collection's posts: metadata, raw JSON and membership.
    public func ingest(_ posts: [RemotePost], collectionID: String, saveRawMetadata: Bool, includeVideos: Bool) throws -> [IngestResult] {
        guard var manifest, let root else { throw LibraryError.notOpen }
        guard let index = manifest.collections.firstIndex(where: { $0.id == collectionID }) else {
            throw LibraryError.noCollection(collectionID)
        }
        let postsFolder = root.appendingPathComponent(LibraryNaming.dataFolder).appendingPathComponent("posts", isDirectory: true)
        var members = membership[collectionID] ?? []
        var results: [IngestResult] = []
        let now = Date()

        for remote in posts {
            let id = remote.post.id
            let wasMember = members.contains(id)
            var record: PostRecord
            if var known = manifest.posts[id] {
                known.post = remote.post
                record = known
            } else {
                record = PostRecord(post: remote.post, firstSeenAt: now)
            }
            manifest.posts[id] = record
            if !wasMember {
                members.insert(id)
                manifest.collections[index].postIDs.append(id)
            }
            if saveRawMetadata {
                let file = postsFolder.appendingPathComponent("\(LibraryNaming.sanitized(id, fallback: "post")).json")
                if !fm.fileExists(atPath: file.path) {
                    try? remote.rawJSON.write(to: file, options: .atomic)
                }
            }
            results.append(IngestResult(
                postID: id, wasMember: wasMember,
                isComplete: record.isComplete(includingVideos: includeVideos),
                isUnavailable: record.unavailableReason != nil
            ))
        }
        membership[collectionID] = members
        self.manifest = manifest
        dirty = true
        return results
    }

    /// Stores the order Instagram returned. With `complete`, posts that were not listed are
    /// moved to the collection's "removed" list (their files stay).
    public func finishListing(collectionID: String, orderedPostIDs: [String], complete: Bool) throws {
        guard var manifest else { throw LibraryError.notOpen }
        guard let index = manifest.collections.firstIndex(where: { $0.id == collectionID }) else { return }
        var record = manifest.collections[index]
        var seen = Set<String>()
        let listed = orderedPostIDs.filter { seen.insert($0).inserted }
        let now = Date()

        if complete {
            let gone = record.allPostIDs.filter { !seen.contains($0) }
            var goneSeen = Set<String>()
            record.removedPostIDs = gone.filter { goneSeen.insert($0).inserted }
            record.postIDs = listed
            record.lastFullListingAt = now
        } else {
            record.postIDs = listed + record.postIDs.filter { !seen.contains($0) }
            record.removedPostIDs.removeAll { seen.contains($0) }
        }
        record.lastSyncedAt = now
        manifest.collections[index] = record
        self.manifest = manifest
        dirty = true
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
        guard var manifest else { throw LibraryError.notOpen }
        guard var record = manifest.posts[postID] else { throw LibraryError.unknownPost(postID) }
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
            manifest.posts[postID] = record
            self.manifest = manifest
            dirty = true
        }
        return PlacementPlan(record: record, missing: missing, placed: placed)
    }

    /// Moves a finished download into the library and records it.
    @discardableResult
    public func install(tempFile: URL, contentType: String?, asset: MediaAsset, postID: String) throws -> PostRecord {
        guard var manifest else { throw LibraryError.notOpen }
        guard var record = manifest.posts[postID] else { throw LibraryError.unknownPost(postID) }
        let folders = memberFolders(of: postID)
        guard let primary = folders.first else { throw LibraryError.noCollection(postID) }

        let ext = LibraryNaming.fileExtension(contentType: contentType, url: asset.url, kind: asset.kind)
        let fileName = "\(LibraryNaming.baseName(post: record.post, asset: asset)).\(ext)"
        try fm.createDirectory(at: primary, withIntermediateDirectories: true)
        let destination = primary.appendingPathComponent(fileName)
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: tempFile, to: destination)

        // Date the file like the post, so Finder can sort a collection chronologically.
        if let takenAt = record.post.takenAt {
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

        record.files.removeAll { $0.assetID == asset.id }
        record.files.append(FileRecord(
            assetID: asset.id, index: asset.index, kind: asset.kind, fileName: fileName,
            byteCount: fileSize(destination), downloadedAt: Date()
        ))
        record.files.sort { $0.index < $1.index }
        record.unavailableReason = nil
        manifest.posts[postID] = record
        self.manifest = manifest
        dirty = true
        return record
    }

    /// Clone on APFS (no extra space), else hard link, else a plain copy.
    private func place(_ source: URL, at destination: URL) throws {
        if clonefile(source.path, destination.path, 0) == 0 { return }
        if link(source.path, destination.path) == 0 { return }
        try fm.copyItem(at: source, to: destination)
    }

    /// Replaces a post's metadata (fresh download URLs) while keeping its files.
    public func update(_ remote: RemotePost) {
        guard var manifest, var record = manifest.posts[remote.post.id] else { return }
        record.post = remote.post
        manifest.posts[remote.post.id] = record
        self.manifest = manifest
        dirty = true
    }

    public func markUnavailable(postID: String, reason: String) {
        guard var manifest, var record = manifest.posts[postID] else { return }
        record.unavailableReason = reason
        manifest.posts[postID] = record
        self.manifest = manifest
        dirty = true
    }

    public func record(for postID: String) -> PostRecord? {
        manifest?.posts[postID]
    }

    /// Known posts that still lack files and are not known to be gone.
    public func incompletePostIDs(includeVideos: Bool) -> [String] {
        guard let manifest else { return [] }
        var result: [String] = []
        var seen = Set<String>()
        for collection in manifest.collections {
            for id in collection.allPostIDs where seen.insert(id).inserted {
                guard let record = manifest.posts[id], record.unavailableReason == nil else { continue }
                if !record.isComplete(includingVideos: includeVideos) { result.append(id) }
            }
        }
        return result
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

    public func availableCapacity() -> Int64? {
        guard let root else { return nil }
        let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    // MARK: Saving

    public func markBackupFinished() {
        manifest?.lastBackupAt = Date()
        dirty = true
    }

    public func flushIfDue(every interval: TimeInterval = 5) {
        guard dirty, Date().timeIntervalSince(lastFlush) >= interval else { return }
        do { try flush() } catch { log.error("Could not save the library index: \(error.localizedDescription)") }
    }

    public func flush() throws {
        guard var manifest, let root, dirty else { return }
        manifest.updatedAt = Date()
        let url = root.appendingPathComponent(LibraryNaming.dataFolder).appendingPathComponent(LibraryNaming.manifestFile)
        let data = try Self.encoder.encode(manifest)
        try data.write(to: url, options: .atomic)
        self.manifest = manifest
        dirty = false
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

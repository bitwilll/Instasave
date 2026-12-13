import Foundation

// The on-disk library.
//
//   <Backup Folder>/<username>/
//       All Posts/                 every saved post
//       <Collection name>/         one folder per saved collection
//       Open Gallery.html          offline viewer, works in any browser
//       Savebox Data/
//           library.json           the index: account and collections
//           index/posts-NNNN.json  the index's post records, split so a save only rewrites what changed
//           posts/<id>.json        the untouched JSON Instagram returned for each post
//           gallery-data.js        data for the offline viewer
//
// A post that sits in several collections appears in each folder. On APFS those are clones, so
// the extra copies take no extra disk space.

public struct FileRecord: Codable, Sendable, Hashable {
    public var assetID: String
    public var index: Int
    public var kind: MediaKind
    /// File name, identical in every collection folder the post belongs to.
    public var fileName: String
    public var byteCount: Int64
    public var downloadedAt: Date

    public init(assetID: String, index: Int, kind: MediaKind, fileName: String, byteCount: Int64, downloadedAt: Date) {
        self.assetID = assetID
        self.index = index
        self.kind = kind
        self.fileName = fileName
        self.byteCount = byteCount
        self.downloadedAt = downloadedAt
    }
}

/// Why a post's files could not be downloaded, kept until a later try succeeds.
public struct DownloadFailure: Codable, Sendable, Hashable {
    /// In plain words, for the person.
    public var reason: String
    public var at: Date
    /// How many updates have tried and failed.
    public var attempts: Int

    public init(reason: String, at: Date, attempts: Int = 1) {
        self.reason = reason
        self.at = at
        self.attempts = attempts
    }
}

public struct PostRecord: Codable, Sendable, Hashable, Identifiable {
    public var post: Post
    public var files: [FileRecord]
    public var firstSeenAt: Date
    /// Set when Instagram reports the post gone before it could be downloaded.
    public var unavailableReason: String?
    /// Set when a download was tried and did not work; cleared once the post is on disk.
    public var downloadFailure: DownloadFailure?

    /// The post was tried and is not (fully) on this Mac: a failed download, or gone on Instagram.
    public var failedToDownload: Bool { downloadFailure != nil || unavailableReason != nil }

    /// Why, in plain words.
    public var failureText: String? { unavailableReason ?? downloadFailure?.reason }

    public init(post: Post, files: [FileRecord] = [], firstSeenAt: Date, unavailableReason: String? = nil) {
        self.post = post
        self.files = files
        self.firstSeenAt = firstSeenAt
        self.unavailableReason = unavailableReason
    }

    public var id: String { post.id }

    public func file(forAsset assetID: String) -> FileRecord? {
        files.first { $0.assetID == assetID }
    }

    /// Whether every wanted file of the post is on disk.
    public func isComplete(includingVideos: Bool = true) -> Bool {
        post.assets.allSatisfy { asset in
            (!includingVideos && asset.kind == .video) || file(forAsset: asset.id) != nil
        }
    }

    public var byteCount: Int64 { files.reduce(0) { $0 + $1.byteCount } }
}

public struct CollectionRecord: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var kind: CollectionKind
    public var folderName: String
    /// Posts in Instagram's order (most recently saved first).
    public var postIDs: [String]
    /// Posts that were backed up from this collection but are no longer in it on Instagram.
    /// A backup keeps them.
    public var removedPostIDs: [String]
    public var remoteCount: Int?
    public var lastFullListingAt: Date?
    public var lastSyncedAt: Date?
    /// True when the collection itself no longer exists on Instagram.
    public var deletedRemotely: Bool
    /// Where an unfinished first listing stopped (Instagram's page cursor), so the next backup
    /// carries on from there instead of starting over.
    public var resumeCursor: String?
    public var resumeSavedAt: Date?
    /// The person chose to keep this folder on the Mac: updates download its new posts.
    public var keepOffline: Bool?
    /// For a month of the story archive: each archive day read so far, and how many stories it had.
    public var storyDays: [String: Int]?

    public init(id: String, name: String, kind: CollectionKind, folderName: String) {
        self.id = id
        self.name = name
        self.kind = kind
        self.folderName = folderName
        self.postIDs = []
        self.removedPostIDs = []
        self.remoteCount = nil
        self.lastFullListingAt = nil
        self.lastSyncedAt = nil
        self.deletedRemotely = false
    }

    public var allPostIDs: [String] { postIDs + removedPostIDs }
}

/// `library.json` as stored. Format 1 kept every post record in it; format 2 keeps them in
/// `index/posts-NNNN.json` and this file holds only the account and the collections.
struct ManifestFile: Codable {
    var formatVersion: Int
    var account: Account
    var createdAt: Date
    var updatedAt: Date
    var lastBackupAt: Date?
    var collections: [CollectionRecord]
    var posts: [String: PostRecord]?
}

public struct LibraryManifest: Codable, Sendable {
    public static let currentFormat = 2

    public var formatVersion: Int
    public var account: Account
    public var createdAt: Date
    public var updatedAt: Date
    public var lastBackupAt: Date?
    public var collections: [CollectionRecord]
    public var posts: [String: PostRecord]

    public init(account: Account, now: Date = Date()) {
        self.formatVersion = Self.currentFormat
        self.account = account
        self.createdAt = now
        self.updatedAt = now
        self.lastBackupAt = nil
        self.collections = []
        self.posts = [:]
    }

    public func collection(_ id: String) -> CollectionRecord? {
        collections.first { $0.id == id }
    }

    public var totalBytes: Int64 { posts.values.reduce(0) { $0 + $1.byteCount } }
}

/// What a post still needs before it is fully on disk.
public struct PlacementPlan: Sendable {
    public var record: PostRecord
    /// Assets with no local copy anywhere: these have to be downloaded.
    public var missing: [MediaAsset]
    /// Files copied into further collection folders while planning.
    public var placed: Int
}

public struct IngestResult: Sendable {
    public var postID: String
    /// The post was already recorded as a member of the collection being listed.
    public var wasMember: Bool
    /// All of its wanted files are already on disk.
    public var isComplete: Bool
    /// Instagram reported the post gone in an earlier run.
    public var isUnavailable: Bool = false
    /// Listing All Posts filed the post into a further collection through its collection labels.
    public var joinedCollections: Bool = false
}

public enum LibraryError: Error, LocalizedError {
    case notOpen
    case unknownPost(String)
    case noCollection(String)
    case cannotCreate(String)

    public var errorDescription: String? {
        switch self {
        case .notOpen: return "The backup library is not open."
        case .unknownPost(let id): return "Post \(id) is not in the library."
        case .noCollection(let id): return "Post \(id) does not belong to any collection."
        case .cannotCreate(let path): return "Could not create \(path)."
        }
    }
}

// MARK: - Naming

public enum LibraryNaming {
    public static let dataFolder = "Savebox Data"
    public static let galleryFile = "Open Gallery.html"
    public static let manifestFile = "library.json"
    public static let incomingFolder = ".incoming"
    public static let indexFolder = "index"
    /// The folder for saved posts that are in no collection.
    public static let unsortedName = "Unsorted"

    static let storyStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter
    }()
    public static let knownExtensions = ["jpg", "jpeg", "png", "webp", "heic", "gif", "mp4", "mov", "m4v", "webm"]

    /// Makes a string safe to use as a single file or folder name on macOS volumes.
    public static func sanitized(_ raw: String, fallback: String, maxLength: Int = 80) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in raw.precomposedStringWithCanonicalMapping.unicodeScalars {
            if scalar == "/" || scalar == ":" || scalar == "\\" {
                scalars.append("-")
            } else if CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar) {
                scalars.append(" ")
            } else {
                scalars.append(scalar)
            }
        }
        var name = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.count > maxLength { name = String(name.prefix(maxLength)) }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        return name.isEmpty ? fallback : name
    }

    /// `name`, or `name (2)`, `name (3)`… — whichever is not taken. Comparison ignores case
    /// because the default macOS file system does.
    public static func unique(_ name: String, taken: Set<String>) -> String {
        if !taken.contains(name.lowercased()) { return name }
        var n = 2
        while taken.contains("\(name) (\(n))".lowercased()) { n += 1 }
        return "\(name) (\(n))"
    }

    /// File name without extension: `username_shortcode` or `username_shortcode_3` for carousels.
    public static func baseName(post: Post, asset: MediaAsset) -> String {
        let user = sanitized(post.username, fallback: "unknown", maxLength: 40)
        if post.isStory == true {
            // Stories have no post code: name them by when they were posted.
            let stamp = post.takenAt.map { storyStamp.string(from: $0) } ?? "story"
            return "\(user)_\(stamp)_\(sanitized(post.id, fallback: "story", maxLength: 40))"
        }
        let code = sanitized(post.shortcode ?? post.id, fallback: post.id, maxLength: 60)
        var name = "\(user)_\(code)"
        if post.assets.count > 1 { name += "_\(asset.index)" }
        return name
    }

    public static func fileExtension(contentType: String?, url: URL, kind: MediaKind) -> String {
        if let type = contentType?.lowercased().split(separator: ";").first.map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch type {
            case "image/jpeg", "image/jpg", "image/pjpeg": return "jpg"
            case "image/png": return "png"
            case "image/webp": return "webp"
            case "image/heic", "image/heif": return "heic"
            case "image/gif": return "gif"
            case "video/mp4": return "mp4"
            case "video/quicktime": return "mov"
            case "video/webm": return "webm"
            default: break
            }
        }
        let ext = url.pathExtension.lowercased()
        if knownExtensions.contains(ext) { return ext == "jpeg" ? "jpg" : ext }
        return kind.defaultExtension
    }
}

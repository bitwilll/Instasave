import Foundation
@testable import SaveboxCore

struct InstantSleeper: Sleeper {
    func sleep(seconds: Double) async throws {}
}

func json(_ object: Any) -> Data {
    try! JSONSerialization.data(withJSONObject: object)
}

/// Answers API requests from a closure and records them.
final class ScriptedTransport: InstagramTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [TransportRequest] = []
    var context: PageContext
    var contextRefreshes = 0
    let handler: (TransportRequest) -> TransportResponse

    init(context: PageContext = ScriptedTransport.signedIn, handler: @escaping (TransportRequest) -> TransportResponse) {
        self.context = context
        self.handler = handler
    }

    static var signedIn: PageContext {
        var c = PageContext()
        c.viewerID = "42"
        c.username = "tester"
        c.dtsg = "DT+SG"
        c.lsd = "L"
        return c
    }

    var requests: [TransportRequest] {
        lock.lock(); defer { lock.unlock() }
        return log
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        lock.withLock { log.append(request) }
        return handler(request)
    }

    func pageContext(refresh: Bool) async throws -> PageContext {
        if refresh { lock.withLock { contextRefreshes += 1 } }
        return context
    }
}

func makePost(_ n: Int, assets: Int = 1, video: Bool = false, collections: [String]? = nil, stamp: String = "a", expires: Date? = nil) -> RemotePost {
    let id = "\(1000 + n)"
    var list: [MediaAsset] = []
    let expiry = expires.map { "&oe=" + String(UInt64($0.timeIntervalSince1970), radix: 16).uppercased() } ?? ""
    for i in 1...assets {
        let isVideo = video && i == assets
        let url = URL(string: "https://cdn.test/\(id)_\(i).\(isVideo ? "mp4" : "jpg")?s=\(stamp)\(expiry)")!
        list.append(MediaAsset(id: assets == 1 ? id : "\(id)\(i)", index: i, kind: isVideo ? .video : .image, url: url))
    }
    let post = Post(
        id: id, shortcode: "code\(n)", takenAt: Date(timeIntervalSince1970: 1_767_225_600 + Double(n) * 3600),
        username: "author\(n % 3)", caption: "Caption \(n)", assets: list, savedCollectionIDs: collections
    )
    return RemotePost(post: post, rawJSON: json(["pk": id]))
}

/// An in-memory Instagram.
final class FakeService: InstagramService, @unchecked Sendable {
    private let lock = NSLock()
    var collectionList: CollectionList
    var feeds: [String: [RemotePost]]
    var pageSize = 3
    var brokenFeeds: Set<String> = []
    /// After this many page requests in total, every further one fails as signed out.
    var signOutAfterPages: Int?
    /// Saved cursors Instagram no longer accepts (each is refused once; a fresh one works).
    var rejectedCursors: Set<String> = []
    private(set) var cursorsRequested: [String?] = []
    var gone: Set<String> = []
    var fresh: [String: RemotePost] = [:]
    var names: [String: String] = [:]
    private(set) var pageCalls: [String: Int] = [:]
    /// The collection of every page request, in order.
    private(set) var pageOrder: [String] = []
    /// Called during a page request (collection id, how many pages of it were asked for so far),
    /// to act while an update is in the middle of listing.
    var onPage: (@Sendable (String, Int) async -> Void)?
    private(set) var refreshCalls: [String] = []

    init(collections: [RemoteCollection], complete: Bool = true, feeds: [String: [RemotePost]]) {
        self.collectionList = CollectionList(collections: collections, isComplete: complete)
        self.feeds = feeds
    }

    func account(userID: String) async throws -> Account { Account(id: userID, username: "tester") }
    func collections() async throws -> CollectionList { collectionList }
    func collectionName(id: String) async throws -> String? { names[id] }

    func posts(in collection: RemoteCollection, cursor: String?) async throws -> PostPage {
        let (total, rejected): (Int, Bool) = lock.withLock {
            pageCalls[collection.id, default: 0] += 1
            cursorsRequested.append(cursor)
            let rejected = cursor.map { rejectedCursors.remove($0) != nil } ?? false
            return (pageCalls.values.reduce(0, +), rejected)
        }
        let asked = lock.withLock { () -> Int in
            pageOrder.append(collection.id)
            return pageCalls[collection.id] ?? 0
        }
        await onPage?(collection.id, asked)
        if let limit = signOutAfterPages, total > limit { throw InstagramError.notLoggedIn }
        if brokenFeeds.contains(collection.id) { throw InstagramError.notFound }
        if rejected { throw InstagramError.server(status: 400, message: "invalid cursor") }
        let all = feeds[collection.id] ?? []
        let start = Int(cursor ?? "0") ?? 0
        let end = min(all.count, start + pageSize)
        return PostPage(posts: Array(all[start..<end]), nextCursor: end < all.count ? String(end) : nil)
    }

    // Stories
    var highlightTray: [RemoteCollection] = []
    var reels: [String: [RemotePost]] = [:]
    var archive: [StoryDay] = []
    var refuseHighlights = false
    private(set) var storyRequests: [[String]] = []
    private(set) var archivePageCalls = 0

    func highlights(userID: String) async throws -> [RemoteCollection] {
        if refuseHighlights { throw InstagramError.server(status: 403, message: "Forbidden") }
        return highlightTray
    }

    func storyArchiveDays(cursor: String?) async throws -> (days: [StoryDay], nextCursor: String?) {
        lock.withLock { archivePageCalls += 1 }
        let start = Int(cursor ?? "0") ?? 0
        let end = min(archive.count, start + 2)
        return (Array(archive[start..<end]), end < archive.count ? String(end) : nil)
    }

    func storyItems(reelIDs: [String]) async throws -> [String: [RemotePost]] {
        lock.withLock { storyRequests.append(reelIDs) }
        return Dictionary(uniqueKeysWithValues: reelIDs.map { ($0, reels[$0] ?? []) })
    }

    func post(id: String) async throws -> RemotePost {
        lock.withLock { refreshCalls.append(id) }
        if gone.contains(id) { throw InstagramError.notFound }
        if let post = fresh[id] { return post }
        throw InstagramError.notFound
    }
}

final class FakeDownloader: MediaDownloading, @unchecked Sendable {
    private let lock = NSLock()
    var expired: Set<String> = []
    /// URLs (without query) that fail for good.
    var broken: Set<String> = []
    private(set) var hits: [String: Int] = [:]

    var total: Int {
        lock.lock(); defer { lock.unlock() }
        return hits.values.reduce(0, +)
    }

    func download(_ url: URL, to destination: URL) async throws -> DownloadedMedia {
        lock.withLock { hits[url.absoluteString, default: 0] += 1 }
        if expired.contains(url.absoluteString) { throw DownloadError.expired(status: 403) }
        if broken.contains(url.absoluteString.components(separatedBy: "?")[0]) { throw DownloadError.invalidContent("broken") }
        let data = Data("bytes of \(url.absoluteString)".utf8)
        try data.write(to: destination)
        return DownloadedMedia(byteCount: Int64(data.count), contentType: url.pathExtension == "mp4" ? "video/mp4" : "image/jpeg")
    }
}

func temporaryFolder() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("savebox-tests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func files(in folder: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
}

/// Collects backup events from the engine's callback.
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [BackupEvent] = []
    func add(_ event: BackupEvent) { lock.withLock { events.append(event) } }
    var storageWarnings: [StorageEstimate] {
        lock.withLock { events.compactMap { if case .storageWarning(let e) = $0 { return e } else { return nil } } }
    }
}

func makeStory(_ n: Int, at date: Date, video: Bool = false) -> RemotePost {
    let id = "\(39000 + n)"
    let url = URL(string: "https://cdn.test/story_\(id).\(video ? "mp4" : "jpg")?s=a")!
    var post = Post(id: id, takenAt: date, username: "tester", assets: [MediaAsset(id: id, index: 1, kind: video ? .video : .image, url: url)])
    post.isStory = true
    return RemotePost(post: post, rawJSON: json(["pk": id]))
}

/// 2026-07-14 12:00 UTC plus `days`.
func storyDate(_ days: Double, hour: Double = 12) -> Date {
    Date(timeIntervalSince1970: 1_784_030_400 + days * 86_400 + (hour - 12) * 3600)
}

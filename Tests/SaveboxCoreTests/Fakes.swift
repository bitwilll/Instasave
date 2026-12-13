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

func makePost(_ n: Int, assets: Int = 1, video: Bool = false, collections: [String]? = nil, stamp: String = "a") -> RemotePost {
    let id = "\(1000 + n)"
    var list: [MediaAsset] = []
    for i in 1...assets {
        let isVideo = video && i == assets
        let url = URL(string: "https://cdn.test/\(id)_\(i).\(isVideo ? "mp4" : "jpg")?s=\(stamp)")!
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
    var gone: Set<String> = []
    var fresh: [String: RemotePost] = [:]
    var names: [String: String] = [:]
    private(set) var pageCalls: [String: Int] = [:]
    private(set) var refreshCalls: [String] = []

    init(collections: [RemoteCollection], complete: Bool = true, feeds: [String: [RemotePost]]) {
        self.collectionList = CollectionList(collections: collections, isComplete: complete)
        self.feeds = feeds
    }

    func account(userID: String) async throws -> Account { Account(id: userID, username: "tester") }
    func collections() async throws -> CollectionList { collectionList }
    func collectionName(id: String) async throws -> String? { names[id] }

    func posts(in collection: RemoteCollection, cursor: String?) async throws -> PostPage {
        lock.withLock { pageCalls[collection.id, default: 0] += 1 }
        if brokenFeeds.contains(collection.id) { throw InstagramError.notFound }
        let all = feeds[collection.id] ?? []
        let start = Int(cursor ?? "0") ?? 0
        let end = min(all.count, start + pageSize)
        return PostPage(posts: Array(all[start..<end]), nextCursor: end < all.count ? String(end) : nil)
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
    private(set) var hits: [String: Int] = [:]

    var total: Int {
        lock.lock(); defer { lock.unlock() }
        return hits.values.reduce(0, +)
    }

    func download(_ url: URL, to destination: URL) async throws -> DownloadedMedia {
        lock.withLock { hits[url.absoluteString, default: 0] += 1 }
        if expired.contains(url.absoluteString) { throw DownloadError.expired(status: 403) }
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

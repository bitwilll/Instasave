import XCTest
@testable import SaveboxCore

/// Behaviour that matters for very large libraries (Instagram allows hundreds of thousands of
/// saved posts): an index that saves only what changed, listings that resume, retries that do not
/// start over, collections filled from labels, and never filling the disk.
final class LargeLibraryTests: XCTestCase {
    let account = Account(id: "42", username: "tester")
    let allPostsID = RemoteCollection.allPostsID

    private func run(
        _ service: FakeService, _ downloader: FakeDownloader, root: URL,
        options: BackupOptions = BackupOptions(), events: EventLog? = nil
    ) async throws -> (BackupSummary, LibraryManifest) {
        let store = LibraryStore()
        let engine = BackupEngine(service: service, store: store, downloader: downloader, sleeper: InstantSleeper())
        var options = options
        if options.minimumFreeSpace == BackupOptions().minimumFreeSpace { options.minimumFreeSpace = 0 }
        let summary = try await engine.run(account: account, backupRoot: root, options: options) { events?.add($0) }
        return (summary, await store.snapshot()!)
    }

    private func reopen(_ root: URL) async throws -> LibraryManifest {
        try await LibraryStore().open(account: account, backupRoot: root)
    }

    private func dataFolder(_ root: URL) -> URL {
        root.appendingPathComponent("tester/Savebox Data")
    }

    private func header(_ root: URL) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: dataFolder(root).appendingPathComponent("library.json"))) as! [String: Any]
    }

    func testIndexIsSplitIntoPartsAndOldIndexesAreConverted() async throws {
        let posts = (1...30).map { makePost($0) }
        let service = FakeService(collections: [.allPosts], feeds: [allPostsID: posts])
        let root = temporaryFolder()
        _ = try await run(service, FakeDownloader(), root: root)

        XCTAssertEqual(try header(root)["formatVersion"] as? Int, 2)
        XCTAssertNil(try header(root)["posts"], "post records live in index/, not library.json")
        XCTAssertFalse(files(in: dataFolder(root).appendingPathComponent("index")).isEmpty)
        let reopened = try await reopen(root)
        XCTAssertEqual(reopened.posts.count, 30)
        XCTAssertEqual(reopened.posts["1001"]?.files.count, 1)

        // An index in the old single-file format is read, and converted on the next save.
        var legacy = reopened
        legacy.formatVersion = 1
        try LibraryStore.encoder.encode(legacy).write(to: dataFolder(root).appendingPathComponent("library.json"))
        try FileManager.default.removeItem(at: dataFolder(root).appendingPathComponent("index"))
        let store = LibraryStore()
        let converted = try await store.open(account: account, backupRoot: root)
        XCTAssertEqual(converted.posts.count, 30)
        try await store.flush()
        XCTAssertEqual(try header(root)["formatVersion"] as? Int, 2)
        XCTAssertNil(try header(root)["posts"])
        let again = try await reopen(root)
        XCTAssertEqual(again.posts.count, 30)
        XCTAssertEqual(again.posts["1030"]?.files.count, 1)
    }

    func testOnlyChangedPartsOfTheIndexAreRewritten() async throws {
        let posts = (1...200).map { makePost($0) }
        let service = FakeService(collections: [.allPosts], feeds: [RemoteCollection.allPostsID: posts])
        service.pageSize = 50
        let root = temporaryFolder()
        _ = try await run(service, FakeDownloader(), root: root)
        let index = dataFolder(root).appendingPathComponent("index")
        func stamps() -> [String: Date] {
            Dictionary(uniqueKeysWithValues: files(in: index).map {
                ($0, (try? FileManager.default.attributesOfItem(atPath: index.appendingPathComponent($0).path)[.modificationDate] as? Date) ?? .distantPast)
            })
        }
        let before = stamps()
        try await Task.sleep(nanoseconds: 1_100_000_000)
        service.feeds[RemoteCollection.allPostsID] = [makePost(201)] + posts
        _ = try await run(service, FakeDownloader(), root: root)
        let after = stamps()
        let rewritten = after.filter { before[$0.key] != $0.value }.count
        XCTAssertGreaterThan(before.count, 100)
        XCTAssertLessThanOrEqual(rewritten, 3, "only the new post's part of the index; unchanged posts are not rewritten")
    }

    func testAnInterruptedFirstListingCarriesOnWhereItStopped() async throws {
        var posts = (1...30).map { makePost($0) }
        let service = FakeService(collections: [.allPosts], feeds: [allPostsID: posts])
        service.signOutAfterPages = 4
        let root = temporaryFolder()
        do {
            _ = try await run(service, FakeDownloader(), root: root)
            XCTFail("expected the listing to stop")
        } catch {
            XCTAssertEqual(error as? InstagramError, .notLoggedIn)
        }
        let first = try await reopen(root)
        XCTAssertEqual(first.collection(allPostsID)?.postIDs.count, 12)
        XCTAssertEqual(first.collection(allPostsID)?.resumeCursor, "12")
        XCTAssertNil(first.collection(allPostsID)?.lastFullListingAt)

        // Two new saves since; the next backup checks the newest pages, then jumps to the saved point.
        posts = [makePost(31), makePost(32)] + posts
        service.feeds[allPostsID] = posts
        service.signOutAfterPages = nil
        let earlier = service.cursorsRequested.count
        let (_, manifest) = try await run(service, FakeDownloader(), root: root)
        XCTAssertEqual(Array(service.cursorsRequested[earlier...]), [nil, "3", "12", "15", "18", "21", "24", "27", "30"])

        let allPosts = manifest.collection(allPostsID)!
        XCTAssertEqual(allPosts.postIDs, ["1031", "1032"] + (1...30).map { "\(1000 + $0)" })
        XCTAssertNotNil(allPosts.lastFullListingAt)
        XCTAssertNil(allPosts.resumeCursor)
        XCTAssertEqual(manifest.posts.values.filter { $0.isComplete() }.count, 32)
    }

    func testARejectedSavedPointFallsBackWithinTheSameBackup() async throws {
        let posts = (1...30).map { makePost($0) }
        let service = FakeService(collections: [.allPosts], feeds: [allPostsID: posts])
        service.signOutAfterPages = 4
        let root = temporaryFolder()
        _ = try? await run(service, FakeDownloader(), root: root)
        service.signOutAfterPages = nil
        service.rejectedCursors = ["12"]
        let (_, manifest) = try await run(service, FakeDownloader(), root: root)
        XCTAssertEqual(manifest.collection(allPostsID)?.postIDs.count, 30)
        XCTAssertNotNil(manifest.collection(allPostsID)?.lastFullListingAt)
    }

    func testUnfinishedPostsAreRetriedWithoutListingEverythingAgain() async throws {
        let tomorrow = Date().addingTimeInterval(86_400)
        let posts = (1...60).map { makePost($0, expires: tomorrow) }
        let service = FakeService(collections: [.allPosts], feeds: [allPostsID: posts])
        let downloader = FakeDownloader()
        downloader.broken = Set(posts.prefix(50).map { $0.post.assets[0].url.absoluteString.components(separatedBy: "?")[0] })
        let root = temporaryFolder()
        let (first, _) = try await run(service, downloader, root: root)
        XCTAssertEqual(first.postsFailed, 50)

        downloader.broken = []
        let pagesBefore = service.pageCalls[allPostsID] ?? 0
        let (second, manifest) = try await run(service, downloader, root: root)
        XCTAssertEqual((service.pageCalls[allPostsID] ?? 0) - pagesBefore, 1, "only the newest page is checked")
        XCTAssertEqual(second.filesDownloaded, 50)
        XCTAssertTrue(service.refreshCalls.isEmpty, "the recorded links are still valid")
        XCTAssertEqual(manifest.posts.values.filter { $0.isComplete() }.count, 60)
    }

    func testOnlyExpiredLinksAreReadAgain() async throws {
        let yesterday = Date().addingTimeInterval(-86_400)
        let posts = (1...12).map { makePost($0, expires: yesterday) }
        let service = FakeService(collections: [.allPosts], feeds: [allPostsID: posts])
        for n in 1...12 { service.fresh["\(1000 + n)"] = makePost(n, stamp: "fresh", expires: Date().addingTimeInterval(86_400)) }
        let downloader = FakeDownloader()
        downloader.broken = Set(posts.map { $0.post.assets[0].url.absoluteString.components(separatedBy: "?")[0] })
        let root = temporaryFolder()
        _ = try await run(service, downloader, root: root)
        downloader.broken = []
        let (second, _) = try await run(service, downloader, root: root)
        XCTAssertEqual(second.filesDownloaded, 12)
        // The three on the first page come with the feed's links; the other nine had expired links.
        XCTAssertEqual(Set(service.refreshCalls), Set((4...12).map { "\(1000 + $0)" }))
    }

    func testCollectionsFillFromLabelsWithoutListingThem() async throws {
        let recipes = RemoteCollection(id: "11", name: "Recipes", kind: .named, mediaCount: 2)
        let travel = RemoteCollection(id: "12", name: "Travel", kind: .named, mediaCount: 3)
        let posts = [
            makePost(1, collections: ["11"]),
            makePost(2, collections: ["11", "12"]),
            makePost(3, collections: ["12"]),
            makePost(4, collections: []), // in Travel on Instagram, but its label is missing
        ]
        let service = FakeService(
            collections: [.allPosts, recipes, travel],
            feeds: [allPostsID: posts, "11": [posts[0], posts[1]], "12": [posts[1], posts[2], posts[3]]]
        )
        let downloader = FakeDownloader()
        let root = temporaryFolder()
        let (_, manifest) = try await run(service, downloader, root: root)

        XCTAssertNil(service.pageCalls["11"], "every Recipes post was found through its label")
        XCTAssertEqual(service.pageCalls["12"], 1, "Travel has more posts than labels show, so it is listed")
        XCTAssertEqual(downloader.total, 4, "each file is downloaded once")
        let tester = root.appendingPathComponent("tester")
        XCTAssertEqual(files(in: tester.appendingPathComponent("Recipes")), ["author1_code1.jpg", "author2_code2.jpg"])
        XCTAssertEqual(files(in: tester.appendingPathComponent("Travel")), ["author0_code3.jpg", "author1_code4.jpg", "author2_code2.jpg"])
        XCTAssertEqual(Set(manifest.collection("12")?.postIDs ?? []), ["1002", "1003", "1004"])
    }

    func testCollectionsWaitForAllPostsDuringItsFirstListing() async throws {
        let recipes = RemoteCollection(id: "11", name: "Recipes", kind: .named, mediaCount: 5)
        let posts = (1...9).map { makePost($0, collections: $0 <= 5 ? ["11"] : []) }
        let service = FakeService(collections: [.allPosts, recipes], feeds: [allPostsID: posts, "11": Array(posts.prefix(5))])
        service.signOutAfterPages = 1
        let root = temporaryFolder()
        _ = try? await run(service, FakeDownloader(), root: root)
        XCTAssertNil(service.pageCalls["11"])
        let manifest = try await reopen(root)
        XCTAssertEqual(manifest.collection("11")?.postIDs, ["1001", "1002", "1003"], "filled from the labels of the posts listed so far")
    }

    func testStopsBeforeTheDiskFills() async throws {
        let service = FakeService(collections: [.allPosts], feeds: [allPostsID: (1...3).map { makePost($0) }])
        let downloader = FakeDownloader()
        var options = BackupOptions()
        options.minimumFreeSpace = Int64.max
        do {
            _ = try await run(service, downloader, root: temporaryFolder(), options: options)
            XCTFail("expected the backup to stop")
        } catch {
            XCTAssertEqual(error as? BackupError, .diskFull)
        }
        XCTAssertEqual(downloader.total, 0)
    }

    func testWarnsWhenTheRestWillNotFit() async throws {
        let allPosts = RemoteCollection(id: allPostsID, name: "All Posts", kind: .allPosts, mediaCount: 10_000_000)
        let service = FakeService(collections: [allPosts], feeds: [allPostsID: (1...3).map { makePost($0) }])
        let events = EventLog()
        _ = try await run(service, FakeDownloader(), root: temporaryFolder(), events: events)
        let warning = try XCTUnwrap(events.storageWarnings.first)
        XCTAssertFalse(warning.fits)
        XCTAssertEqual(warning.savedPosts, 10_000_000)
        XCTAssertGreaterThan(warning.bytesNeeded, warning.bytesAvailable)

        let small = RemoteCollection(id: allPostsID, name: "All Posts", kind: .allPosts, mediaCount: 3)
        let quiet = EventLog()
        _ = try await run(FakeService(collections: [small], feeds: [allPostsID: (1...3).map { makePost($0) }]),
                          FakeDownloader(), root: temporaryFolder(), events: quiet)
        XCTAssertTrue(quiet.storageWarnings.isEmpty)
    }

    func testLinksCarryTheirExpiryAndAreUpgradedToHTTPS() {
        let asset = MediaAsset(id: "1", index: 1, kind: .image, url: URL(string: "http://scontent.cdninstagram.com/v/a.jpg?oe=6763C2A1&x=1")!)
        XCTAssertEqual(asset.url.scheme, "https")
        XCTAssertEqual(asset.expiresAt, Date(timeIntervalSince1970: 0x6763C2A1))
        XCTAssertNil(MediaAsset(id: "2", index: 1, kind: .image, url: URL(string: "https://cdn/x.jpg")!).expiresAt)
        XCTAssertEqual(MediaAsset.secure(URL(string: "http://127.0.0.1:8765/cdn/a.jpg")!).scheme, "http", "a local test server is left alone")
    }
}

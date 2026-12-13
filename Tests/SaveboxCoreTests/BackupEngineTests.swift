import XCTest
@testable import SaveboxCore

final class BackupEngineTests: XCTestCase {
    let account = Account(id: "42", username: "tester")
    let recipes = RemoteCollection(id: "11", name: "Recipes", kind: .named)
    let travel = RemoteCollection(id: "12", name: "Travel / 2026", kind: .named)

    private func run(_ service: FakeService, _ downloader: FakeDownloader, root: URL, options: BackupOptions = BackupOptions()) async throws -> (BackupSummary, LibraryManifest) {
        let store = LibraryStore()
        let engine = BackupEngine(service: service, store: store, downloader: downloader, sleeper: InstantSleeper())
        let summary = try await engine.run(account: account, backupRoot: root, options: options) { _ in }
        let manifest = await store.snapshot()!
        return (summary, manifest)
    }

    private func library(_ root: URL) -> URL { root.appendingPathComponent("tester") }

    func testBacksUpEveryCollectionAndDownloadsSharedPostsOnce() async throws {
        let posts = (1...7).map { makePost($0, assets: $0 == 2 ? 3 : 1, video: $0 == 2 || $0 == 5) }
        let service = FakeService(
            collections: [.allPosts, recipes, travel],
            feeds: [RemoteCollection.allPostsID: posts, "11": [posts[0], posts[1], posts[2]], "12": [posts[1], posts[3]]]
        )
        let downloader = FakeDownloader()
        let root = temporaryFolder()
        let (summary, manifest) = try await run(service, downloader, root: root)

        XCTAssertEqual(summary.postsFound, 7)
        XCTAssertEqual(summary.filesDownloaded, 9)
        XCTAssertEqual(downloader.total, 9, "a post in three folders is downloaded once")
        XCTAssertEqual(files(in: library(root).appendingPathComponent("All Posts")).count, 9)
        XCTAssertEqual(files(in: library(root).appendingPathComponent("Recipes")),
                       ["author0_code3.jpg", "author1_code1.jpg", "author2_code2_1.jpg", "author2_code2_2.jpg", "author2_code2_3.mp4"])
        XCTAssertEqual(files(in: library(root).appendingPathComponent("Travel - 2026")).count, 4)
        XCTAssertEqual(manifest.collection("11")?.postIDs, ["1001", "1002", "1003"])
        XCTAssertNotNil(manifest.lastBackupAt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: library(root).appendingPathComponent("Open Gallery.html").path))
        let gallery = try String(contentsOf: library(root).appendingPathComponent("Savebox Data/gallery-data.js"), encoding: .utf8)
        XCTAssertTrue(gallery.hasPrefix("window.SAVEBOX_DATA = {"))

        // File dates follow the post.
        let first = library(root).appendingPathComponent("All Posts/author1_code1.jpg")
        let date = try FileManager.default.attributesOfItem(atPath: first.path)[.modificationDate] as? Date
        XCTAssertEqual(date?.timeIntervalSince1970 ?? 0, posts[0].post.takenAt!.timeIntervalSince1970, accuracy: 1)
    }

    func testSecondRunOnlyLooksAtTheNewestPage() async throws {
        let posts = (1...10).map { makePost($0) }
        let service = FakeService(collections: [.allPosts], feeds: [RemoteCollection.allPostsID: posts])
        let downloader = FakeDownloader()
        let root = temporaryFolder()
        _ = try await run(service, downloader, root: root)
        XCTAssertEqual(service.pageCalls[RemoteCollection.allPostsID], 4)

        // One new save at the top.
        service.feeds[RemoteCollection.allPostsID] = [makePost(11)] + posts
        let (summary, _) = try await run(service, downloader, root: root)
        XCTAssertEqual(summary.filesDownloaded, 1)
        XCTAssertEqual(service.pageCalls[RemoteCollection.allPostsID], 6, "stops at the first page made only of known posts")
        XCTAssertEqual(downloader.total, 11)

        // A file deleted from one folder is put back from its copy in another (here Unsorted).
        let deleted = library(root).appendingPathComponent("All Posts/author2_code5.jpg")
        try FileManager.default.removeItem(at: deleted)
        var options = BackupOptions()
        options.mode = .full
        let (restored, _) = try await run(service, downloader, root: root, options: options)
        XCTAssertEqual(restored.filesDownloaded, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: deleted.path))

        // Deleted everywhere: it is downloaded again.
        try FileManager.default.removeItem(at: deleted)
        try FileManager.default.removeItem(at: library(root).appendingPathComponent("Unsorted/author2_code5.jpg"))
        let (again, _) = try await run(service, downloader, root: root, options: options)
        XCTAssertEqual(again.filesDownloaded, 1)
    }

    func testExpiredLinksAreRefreshedAndGonePostsRemembered() async throws {
        let posts = (1...3).map { makePost($0) }
        let service = FakeService(collections: [.allPosts], feeds: [RemoteCollection.allPostsID: posts])
        service.fresh["1001"] = makePost(1, stamp: "fresh")
        service.gone = ["1002"]
        let downloader = FakeDownloader()
        downloader.expired = [posts[0].post.assets[0].url.absoluteString, posts[1].post.assets[0].url.absoluteString]
        let root = temporaryFolder()
        let (summary, manifest) = try await run(service, downloader, root: root)

        XCTAssertEqual(summary.postsFailed, 0)
        XCTAssertEqual(summary.postsUnavailable, 1)
        XCTAssertEqual(summary.filesDownloaded, 2)
        XCTAssertNotNil(manifest.posts["1002"]?.unavailableReason)
        XCTAssertEqual(Set(service.refreshCalls), ["1001", "1002"])

        // The gone post is not asked about again on the next run.
        let (second, _) = try await run(service, downloader, root: root)
        XCTAssertEqual(second.filesDownloaded, 0)
        XCTAssertEqual(service.refreshCalls.count, 2)
    }

    func testCollectionsFoundThroughPostsWhenTheListIsUnavailable() async throws {
        let posts = [
            makePost(1, collections: ["11"]),
            makePost(2, collections: ["11", "12"]),
            makePost(3, collections: []),
        ]
        let service = FakeService(collections: [.allPosts], complete: false, feeds: [RemoteCollection.allPostsID: posts, "11": [posts[0], posts[1]]])
        service.brokenFeeds = ["12"]
        service.names = ["11": "Recipes"]
        let root = temporaryFolder()
        let (_, manifest) = try await run(service, FakeDownloader(), root: root)

        XCTAssertEqual(manifest.collections.map(\.folderName), ["All Posts", "Unsorted", "Recipes", "Collection 2"])
        XCTAssertEqual(manifest.collection("11")?.postIDs, ["1001", "1002"], "listed through its own feed")
        XCTAssertEqual(manifest.collection("12")?.postIDs, ["1002"], "taken from the labels on All Posts")
        XCTAssertEqual(files(in: library(root).appendingPathComponent("Collection 2")), ["author2_code2.jpg"])
    }

    func testRenamedAndDeletedCollections() async throws {
        let posts = (1...3).map { makePost($0) }
        let service = FakeService(collections: [.allPosts, recipes, travel],
                                  feeds: [RemoteCollection.allPostsID: posts, "11": [posts[0]], "12": [posts[1]]])
        let root = temporaryFolder()
        _ = try await run(service, FakeDownloader(), root: root)

        service.collectionList = CollectionList(collections: [.allPosts, RemoteCollection(id: "11", name: "Cooking", kind: .named)], isComplete: true)
        let (_, manifest) = try await run(service, FakeDownloader(), root: root)

        XCTAssertEqual(manifest.collection("11")?.folderName, "Cooking")
        XCTAssertEqual(files(in: library(root).appendingPathComponent("Cooking")), ["author1_code1.jpg"])
        XCTAssertEqual(manifest.collection("12")?.deletedRemotely, true)
        XCTAssertEqual(files(in: library(root).appendingPathComponent("Travel - 2026")), ["author2_code2.jpg"], "a deleted collection's files are kept")
    }

    func testPostsRemovedFromACollectionAreKept() async throws {
        let posts = (1...3).map { makePost($0) }
        let service = FakeService(collections: [.allPosts, recipes], feeds: [RemoteCollection.allPostsID: posts, "11": posts])
        let root = temporaryFolder()
        _ = try await run(service, FakeDownloader(), root: root)
        service.feeds["11"] = [posts[0]]
        var options = BackupOptions()
        options.mode = .full
        let (_, manifest) = try await run(service, FakeDownloader(), root: root, options: options)
        XCTAssertEqual(manifest.collection("11")?.postIDs, ["1001"])
        XCTAssertEqual(manifest.collection("11")?.removedPostIDs, ["1002", "1003"])
        XCTAssertEqual(files(in: library(root).appendingPathComponent("Recipes")).count, 3)
    }

    func testReopeningRecognisesFilesWithoutAnIndex() async throws {
        let posts = (1...4).map { makePost($0) }
        let service = FakeService(collections: [.allPosts], feeds: [RemoteCollection.allPostsID: posts])
        let root = temporaryFolder()
        _ = try await run(service, FakeDownloader(), root: root)
        try FileManager.default.removeItem(at: library(root).appendingPathComponent("Savebox Data/library.json"))

        let downloader = FakeDownloader()
        let (summary, manifest) = try await run(service, downloader, root: root)
        XCTAssertEqual(downloader.total, 0, "files already on disk are adopted, not downloaded again")
        XCTAssertEqual(summary.filesDownloaded, 0)
        XCTAssertEqual(manifest.posts.values.filter { !$0.files.isEmpty }.count, 4)
    }
}

import XCTest
@testable import SaveboxCore

/// Folders and posts chosen while a sync is running join it, and download alongside the folder
/// already in progress.
final class AddWhileSyncingTests: XCTestCase {
    let account = Account(id: "42", username: "tester")
    let recipes = RemoteCollection(id: "11", name: "Recipes", kind: .named, mediaCount: 9)
    let travel = RemoteCollection(id: "12", name: "Travel", kind: .named, mediaCount: 4)

    private func library(_ root: URL) -> URL { root.appendingPathComponent("tester") }

    /// Posts 1–9 are in Recipes, 10–13 in Travel, 14–15 in no collection.
    private func makeLibrary() -> (FakeService, FakeDownloader, LibraryStore, BackupEngine, URL) {
        let inRecipes = (1...9).map { makePost($0, collections: ["11"]) }
        let inTravel = (10...13).map { makePost($0, collections: ["12"]) }
        let loose = (14...15).map { makePost($0) }
        let service = FakeService(
            collections: [.allPosts, recipes, travel],
            feeds: [RemoteCollection.allPostsID: inRecipes + inTravel + loose, "11": inRecipes, "12": inTravel]
        )
        for post in inRecipes + inTravel + loose { service.fresh[post.post.id] = post }
        let downloader = FakeDownloader()
        let store = LibraryStore()
        let engine = BackupEngine(service: service, store: store, downloader: downloader, sleeper: InstantSleeper())
        return (service, downloader, store, engine, temporaryFolder())
    }

    private func options(_ kept: Set<String>) -> BackupOptions {
        var options = BackupOptions()
        options.selectedCollectionIDs = kept
        options.downloadCollections = kept
        return options
    }

    func testAFolderAddedMidSyncDownloadsAlongsideTheFirst() async throws {
        let (service, downloader, _, engine, root) = makeLibrary()
        let accepted = Flag()
        service.onPage = { collection, page in
            // While Recipes is on its first page, the person asks for Travel too.
            if collection == "11", page == 1 {
                if await engine.add(collectionIDs: ["12"]) { accepted.set() }
            }
        }
        let summary = try await engine.run(account: account, backupRoot: root, options: options(["11"])) { _ in }

        XCTAssertTrue(accepted.isSet, "the running sync took the extra folder")
        XCTAssertEqual(files(in: library(root).appendingPathComponent("Recipes")).count, 9)
        XCTAssertEqual(files(in: library(root).appendingPathComponent("Travel")).count, 4, "the added folder was downloaded in the same sync")
        XCTAssertEqual(summary.filesDownloaded, 13)
        XCTAssertEqual(downloader.total, 13, "nothing outside the two folders was downloaded")
        let order = service.pageOrder
        let firstTravel = try XCTUnwrap(order.firstIndex(of: "12"))
        let lastRecipes = try XCTUnwrap(order.lastIndex(of: "11"))
        XCTAssertLessThan(firstTravel, lastRecipes, "Travel was listed while Recipes was still being listed, not after it")
        XCTAssertNil(service.pageCalls[RemoteCollection.allPostsID], "All Posts was not listed for it")
    }

    func testPostsSeenBeforeTheirFolderWasAddedAreTakenUpAgain() async throws {
        let (service, downloader, store, engine, root) = makeLibrary()
        let accepted = Flag()
        service.onPage = { collection, page in
            // Unsorted lists All Posts. By its last page the Travel posts have gone by, unwanted.
            if collection == RemoteCollection.allPostsID, page == 5 {
                if await engine.add(collectionIDs: ["12"]) { accepted.set() }
            }
        }
        _ = try await engine.run(account: account, backupRoot: root, options: options([RemoteCollection.othersID])) { _ in }

        XCTAssertTrue(accepted.isSet)
        XCTAssertEqual(files(in: library(root).appendingPathComponent("Unsorted")).count, 2)
        XCTAssertEqual(files(in: library(root).appendingPathComponent("Travel")).count, 4)
        XCTAssertEqual(downloader.total, 6, "Recipes, which was never asked for, was not downloaded")
        let recipe = await store.record(for: "1001")!
        XCTAssertTrue(recipe.files.isEmpty)
    }

    func testASinglePostAndAFailedPostJoinTheRunningSync() async throws {
        let (service, downloader, store, engine, root) = makeLibrary()
        // A first sync of Recipes in which one post fails.
        downloader.broken = ["https://cdn.test/1003_1.jpg"]
        _ = try await engine.run(account: account, backupRoot: root, options: options(["11"])) { _ in }
        let failedFirst = await store.failedPostIDs()
        XCTAssertEqual(failedFirst, ["1003"])
        downloader.broken = []

        // During the next sync, the person downloads one Travel post and retries the failed one.
        let travelPost = service.feeds["12"]![0]
        let accepted = Flag()
        let asked = Flag()
        service.onPage = { collection, _ in
            // On the first Recipes page of this second sync.
            if collection == "11", !asked.isSet {
                asked.set()
                let one = await engine.add(posts: [travelPost], into: "12")
                let two = await engine.add(retrying: ["1003"])
                if one && two { accepted.set() }
            }
        }
        // Three failed tries would leave the post alone in a sync; asking for it by hand must not.
        for _ in 1..<BackupEngine.automaticAttempts { await store.markDownloadFailed(postID: "1003", reason: "again") }
        _ = try await engine.run(account: account, backupRoot: root, options: options(["11"])) { _ in }

        XCTAssertTrue(accepted.isSet)
        XCTAssertEqual(files(in: library(root).appendingPathComponent("Travel")), ["author1_code10.jpg"], "just the one post asked for")
        XCTAssertEqual(files(in: library(root).appendingPathComponent("Recipes")).count, 9)
        let failedAfter = await store.failedPostIDs()
        XCTAssertEqual(failedAfter, [])
    }

    func testAddingWithNoSyncRunningIsRefused() async throws {
        let (_, _, _, engine, root) = makeLibrary()
        let before = await engine.add(collectionIDs: ["12"])
        XCTAssertFalse(before)
        _ = try await engine.run(account: account, backupRoot: root, options: options(["11"])) { _ in }
        let after = await engine.add(collectionIDs: ["12"])
        XCTAssertFalse(after, "once a sync has finished, a new one has to be started")
        let posts = await engine.add(posts: [makePost(10)], into: "12")
        XCTAssertFalse(posts)
    }

    func testStoppingASyncAlsoStopsAnAddedFolder() async throws {
        let (service, _, _, engine, root) = makeLibrary()
        service.pageSize = 1
        let task = Task { try await engine.run(account: self.account, backupRoot: root, options: self.options(["11"])) { _ in } }
        service.onPage = { collection, page in
            if collection == "11", page == 1 { _ = await engine.add(collectionIDs: ["12"]) }
            if collection == "12", page == 2 { task.cancel() }
        }
        let summary = try await task.value
        XCTAssertTrue(summary.cancelled)
        XCTAssertLessThan(service.pageCalls["12"] ?? 0, 4, "the added folder stopped being listed")
        let again = await engine.add(collectionIDs: ["12"])
        XCTAssertFalse(again)
    }
}

/// A flag set from inside a callback.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

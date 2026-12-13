import XCTest
@testable import SaveboxCore

/// Posts that fail to download are kept on record with the reason, and can be tried again
/// without downloading anything that is already on disk.
final class FailedDownloadTests: XCTestCase {
    let account = Account(id: "42", username: "tester")

    private func library(_ root: URL) -> URL { root.appendingPathComponent("tester") }

    private func setUp(posts: [RemotePost]) -> (FakeService, FakeDownloader, LibraryStore, BackupEngine, URL) {
        let service = FakeService(collections: [.allPosts], feeds: [RemoteCollection.allPostsID: posts])
        for post in posts { service.fresh[post.post.id] = post }
        let downloader = FakeDownloader()
        let store = LibraryStore()
        let engine = BackupEngine(service: service, store: store, downloader: downloader, sleeper: InstantSleeper())
        return (service, downloader, store, engine, temporaryFolder())
    }

    func testAFailedPostIsRecordedWithItsReason() async throws {
        let posts = (1...5).map { makePost($0, assets: $0 == 3 ? 3 : 1) }
        let (_, downloader, store, engine, root) = setUp(posts: posts)
        downloader.broken = ["https://cdn.test/1002_1.jpg", "https://cdn.test/1003_2.jpg"]

        let summary = try await engine.run(account: account, backupRoot: root, options: BackupOptions()) { _ in }
        XCTAssertEqual(summary.postsFailed, 2)
        XCTAssertEqual(summary.filesDownloaded, 5)

        let failed = await store.failedPostIDs()
        XCTAssertEqual(Set(failed), ["1002", "1003"])
        let whole = await store.record(for: "1002")!
        XCTAssertEqual(whole.downloadFailure?.reason, "Instagram sent something that isn't a photo or video.")
        XCTAssertEqual(whole.downloadFailure?.attempts, 1)
        XCTAssertTrue(whole.failedToDownload)
        let partial = await store.record(for: "1003")!
        XCTAssertEqual(partial.files.count, 2, "the files that did download are kept")
        XCTAssertEqual(partial.downloadFailure?.reason, "1 of 3 files didn't download. Instagram sent something that isn't a photo or video.")
        let fine = await store.record(for: "1001")!
        XCTAssertNil(fine.downloadFailure)

        // The failure survives closing and opening the library.
        let reopened = LibraryStore()
        let manifest = try await reopened.open(account: account, backupRoot: root)
        XCTAssertEqual(manifest.posts["1002"]?.downloadFailure?.attempts, 1)
        XCTAssertNil(manifest.posts["1004"]?.downloadFailure)
    }

    func testRetryDownloadsOnlyWhatIsMissing() async throws {
        let posts = (1...5).map { makePost($0, assets: $0 == 3 ? 3 : 1) }
        let (service, downloader, store, engine, root) = setUp(posts: posts)
        downloader.broken = ["https://cdn.test/1002_1.jpg", "https://cdn.test/1003_2.jpg"]
        _ = try await engine.run(account: account, backupRoot: root, options: BackupOptions()) { _ in }
        let before = downloader.total

        // Still broken: the retry fails again and counts the attempt.
        var summary = try await engine.retry(postIDs: await store.failedPostIDs(), account: account, backupRoot: root, options: BackupOptions()) { _ in }
        XCTAssertEqual(summary.postsFailed, 2)
        XCTAssertEqual(summary.postsBackedUp, 0)
        XCTAssertEqual(downloader.total, before + 2, "only the two missing files were tried")
        let again = await store.record(for: "1002")!
        XCTAssertEqual(again.downloadFailure?.attempts, 2)

        // Working again: the retry fetches the two missing files and nothing else.
        downloader.broken = []
        let tried = downloader.total
        summary = try await engine.retry(postIDs: await store.failedPostIDs(), account: account, backupRoot: root, options: BackupOptions()) { _ in }
        XCTAssertEqual(summary.postsBackedUp, 2)
        XCTAssertEqual(summary.postsFailed, 0)
        XCTAssertEqual(summary.filesDownloaded, 2)
        XCTAssertEqual(downloader.total, tried + 2)
        let failed = await store.failedPostIDs()
        XCTAssertEqual(failed, [])
        XCTAssertEqual(files(in: library(root).appendingPathComponent("All Posts")).count, 7)
        XCTAssertEqual(Set(service.refreshCalls), ["1002", "1003"], "each failed post was read afresh; no other post was touched")
    }

    func testSyncTriesFailedPostsAgainAndThenLeavesThemAlone() async throws {
        let posts = (1...4).map { makePost($0) }
        let (service, downloader, store, engine, root) = setUp(posts: posts)
        downloader.broken = ["https://cdn.test/1002_1.jpg"]
        for expected in 1...BackupEngine.automaticAttempts {
            _ = try await engine.run(account: account, backupRoot: root, options: BackupOptions()) { _ in }
            let record = await store.record(for: "1002")!
            XCTAssertEqual(record.downloadFailure?.attempts, expected)
        }
        // A fourth sync no longer spends requests on it…
        let hits = downloader.total
        let summary = try await engine.run(account: account, backupRoot: root, options: BackupOptions()) { _ in }
        XCTAssertEqual(downloader.total, hits, "nothing already on disk is downloaded again, and the failing post is left alone")
        XCTAssertEqual(summary.postsFailed, 0)
        let failedAfterSync = await store.failedPostIDs()
        XCTAssertEqual(failedAfterSync, ["1002"], "it stays listed as failed")

        // …but trying it by hand still works once the file can be fetched.
        downloader.broken = []
        _ = try await engine.retry(postIDs: ["1002"], account: account, backupRoot: root, options: BackupOptions()) { _ in }
        XCTAssertEqual(downloader.total, hits + 1)
        let fixed = await store.record(for: "1002")!
        XCTAssertNil(fixed.downloadFailure)
        XCTAssertTrue(fixed.isComplete())
        XCTAssertTrue(service.refreshCalls.contains("1002"))
    }

    func testASyncThatSucceedsClearsTheFailure() async throws {
        let posts = (1...3).map { makePost($0) }
        let (_, downloader, store, engine, root) = setUp(posts: posts)
        downloader.broken = ["https://cdn.test/1003_1.jpg"]
        _ = try await engine.run(account: account, backupRoot: root, options: BackupOptions()) { _ in }
        let failedFirst = await store.failedPostIDs()
        XCTAssertEqual(failedFirst, ["1003"])

        downloader.broken = []
        let summary = try await engine.run(account: account, backupRoot: root, options: BackupOptions()) { _ in }
        XCTAssertEqual(summary.filesDownloaded, 1, "only the remaining file")
        let failedAfter = await store.failedPostIDs()
        XCTAssertEqual(failedAfter, [])
    }

    func testPostsGoneOnInstagramAreListedAndCheckedAgainOnRetry() async throws {
        let posts = (1...3).map { makePost($0) }
        let (service, downloader, store, engine, root) = setUp(posts: posts)
        downloader.expired = [posts[1].post.assets[0].url.absoluteString]
        service.gone = ["1002"]
        _ = try await engine.run(account: account, backupRoot: root, options: BackupOptions()) { _ in }
        let failed = await store.failedPostIDs()
        XCTAssertEqual(failed, ["1002"])
        let gone = await store.record(for: "1002")!
        XCTAssertNotNil(gone.unavailableReason)
        XCTAssertNil(gone.downloadFailure)

        // Still gone: asked again, still listed.
        var summary = try await engine.retry(postIDs: ["1002"], account: account, backupRoot: root, options: BackupOptions()) { _ in }
        XCTAssertEqual(summary.postsUnavailable, 1)
        XCTAssertEqual(summary.postsBackedUp, 0)

        // Back on Instagram with a working link: the retry downloads it.
        service.gone = []
        service.fresh["1002"] = makePost(2, stamp: "b")
        summary = try await engine.retry(postIDs: ["1002"], account: account, backupRoot: root, options: BackupOptions()) { _ in }
        XCTAssertEqual(summary.postsBackedUp, 1)
        let back = await store.record(for: "1002")!
        XCTAssertNil(back.unavailableReason)
        XCTAssertTrue(back.isComplete())
        let none = await store.failedPostIDs()
        XCTAssertEqual(none, [])
    }

    func testEarlierFailuresAreAdoptedByFileName() async throws {
        let posts = (1...4).map { makePost($0, assets: $0 == 4 ? 2 : 1) }
        let (_, downloader, store, engine, root) = setUp(posts: posts)
        // Only All Posts' first two are kept, so 1003 and 1004 are on record but not downloaded.
        var options = BackupOptions()
        options.downloadCollections = ["none"]
        _ = try await engine.run(account: account, backupRoot: root, options: options) { _ in }
        XCTAssertEqual(downloader.total, 0)

        let when = Date(timeIntervalSince1970: 1_800_000_000)
        let adopted = await store.adoptFailures([
            (baseName: "author0_code3", reason: "The disk was full.", at: when),
            (baseName: "author1_code4_2", reason: "Link expired.", at: when),
            (baseName: "nobody_nothing", reason: "x", at: when),
        ])
        XCTAssertEqual(adopted, 2)
        let failed = await store.failedPostIDs()
        XCTAssertEqual(Set(failed), ["1003", "1004"])
        let record = await store.record(for: "1003")!
        XCTAssertEqual(record.downloadFailure, DownloadFailure(reason: "The disk was full.", at: when))
    }
}

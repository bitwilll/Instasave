import XCTest
@testable import SaveboxCore

/// Opt-in timing of the library index at the size of a very large Instagram account.
///
///   SAVEBOX_BENCHMARK=1 swift test --filter IndexBenchmark
///   SAVEBOX_BENCHMARK_INDEX=/path/to/a/copy/of/library.json  (optional: also convert a real index)
final class IndexBenchmark: XCTestCase {
    func testLargeIndex() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["SAVEBOX_BENCHMARK"] == "1", "set SAVEBOX_BENCHMARK=1 to run")
        let account = Account(id: "42", username: "tester")
        let root = temporaryFolder()
        let data = root.appendingPathComponent("tester/Savebox Data")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try LibraryStore.encoder.encode(account).write(to: data.appendingPathComponent("account.json"))

        func time(_ label: String, _ body: () async throws -> Void) async rethrows {
            let start = Date()
            try await body()
            print(String(format: "  %-48@ %7.2f s", label as NSString, Date().timeIntervalSince(start)))
        }

        if let path = environment["SAVEBOX_BENCHMARK_INDEX"] {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: data.appendingPathComponent("library.json"))
            let store = LibraryStore()
            try await time("open + read a real single-file index") { _ = try await store.open(account: account, backupRoot: root) }
            let count = await store.snapshot()?.posts.count ?? 0
            try await time("convert it to the split index (\(count) posts)") { try await store.flush() }
            let reopened = LibraryStore()
            try await time("open the split index") { _ = try await reopened.open(account: account, backupRoot: root) }
            try FileManager.default.removeItem(at: root.appendingPathComponent("tester"))
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            try LibraryStore.encoder.encode(account).write(to: data.appendingPathComponent("account.json"))
        }

        // A synthetic library of 150,000 posts in All Posts and 50 collections.
        let store = LibraryStore()
        try await store.open(account: account, backupRoot: root)
        var remote = [RemoteCollection.allPosts]
        for c in 1...50 { remote.append(RemoteCollection(id: "\(c)", name: "Collection \(c)", kind: .named)) }
        try await store.syncCollections(remote)
        let pages = 150_000 / 21
        try await time("ingest \(pages) pages of 21 posts (150,000)") {
            for page in 0..<pages {
                let posts = (0..<21).map { i -> RemotePost in
                    let n = page * 21 + i
                    return makePost(n, assets: 2, collections: n % 4 == 0 ? ["\(n % 50 + 1)"] : [])
                }
                _ = try await store.ingest(posts, collectionID: RemoteCollection.allPostsID, saveRawMetadata: false, includeVideos: true)
            }
        }
        try await time("first save of the whole index") { try await store.flush() }
        try await time("one more page, then a save") {
            let posts = (0..<21).map { makePost(200_000 + $0) }
            _ = try await store.ingest(posts, collectionID: RemoteCollection.allPostsID, saveRawMetadata: false, includeVideos: true)
            try await store.flush()
        }
        let reopened = LibraryStore()
        try await time("open the 150,000-post index") { _ = try await reopened.open(account: account, backupRoot: root) }
        let count = await reopened.snapshot()?.posts.count ?? 0
        XCTAssertEqual(count, pages * 21 + 21)
    }
}

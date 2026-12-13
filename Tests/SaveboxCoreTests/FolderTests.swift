import XCTest
@testable import SaveboxCore

/// Folders that mirror Instagram's collections, an Unsorted folder for posts in no collection,
/// and downloads limited to the folders the person chose.
final class FolderTests: XCTestCase {
    let account = Account(id: "42", username: "tester")
    let allPostsID = RemoteCollection.allPostsID
    let othersID = RemoteCollection.othersID
    let recipes = RemoteCollection(id: "11", name: "Recipes", kind: .named)
    let travel = RemoteCollection(id: "12", name: "Travel", kind: .named)

    private func run(_ service: FakeService, _ downloader: FakeDownloader, root: URL, list: Set<String>? = nil, download: Set<String>? = nil) async throws -> LibraryManifest {
        let store = LibraryStore()
        let engine = BackupEngine(service: service, store: store, downloader: downloader, sleeper: InstantSleeper())
        var options = BackupOptions()
        options.minimumFreeSpace = 0
        options.selectedCollectionIDs = list
        options.downloadCollections = download
        _ = try await engine.run(account: account, backupRoot: root, options: options) { _ in }
        return await store.snapshot()!
    }

    private func folder(_ root: URL, _ name: String) -> [String] {
        files(in: root.appendingPathComponent("tester").appendingPathComponent(name))
    }

    /// Posts 1–2 in Recipes, 2–3 in Travel, 4–5 in no collection; every post carries its labels.
    private func labelledService() -> FakeService {
        let posts = [
            makePost(1, collections: ["11"]),
            makePost(2, collections: ["11", "12"]),
            makePost(3, collections: ["12"]),
            makePost(4, collections: []),
            makePost(5, collections: []),
        ]
        return FakeService(
            collections: [.allPosts, recipes, travel],
            feeds: [allPostsID: posts, "11": [posts[0], posts[1]], "12": [posts[1], posts[2]]]
        )
    }

    func testEveryDownloadedPostLandsInItsFoldersAndUnsorted() async throws {
        let root = temporaryFolder()
        let manifest = try await run(labelledService(), FakeDownloader(), root: root)
        XCTAssertEqual(folder(root, "Recipes"), ["author1_code1.jpg", "author2_code2.jpg"])
        XCTAssertEqual(folder(root, "Travel"), ["author0_code3.jpg", "author2_code2.jpg"])
        XCTAssertEqual(folder(root, "Unsorted"), ["author1_code4.jpg", "author2_code5.jpg"])
        XCTAssertEqual(manifest.collection(othersID)?.postIDs, ["1004", "1005"])
        XCTAssertEqual(manifest.collections.map(\.name), ["All Posts", "Unsorted", "Recipes", "Travel"])
    }

    func testSortingFilesExistingDownloadsWithoutContactingInstagram() async throws {
        let root = temporaryFolder()
        let service = labelledService()
        _ = try await run(service, FakeDownloader(), root: root, list: [allPostsID], download: [allPostsID])
        // As in a library from before folders were sorted: everything only in All Posts.
        let tester = root.appendingPathComponent("tester")
        for name in ["Recipes", "Travel", "Unsorted"] { try? FileManager.default.removeItem(at: tester.appendingPathComponent(name)) }
        let calls = service.pageCalls

        let store = LibraryStore()
        try await store.open(account: account, backupRoot: root)
        let placed = await store.placeAllDownloads(includeVideos: true)
        XCTAssertEqual(placed.files, 6)
        XCTAssertEqual(folder(root, "Recipes"), ["author1_code1.jpg", "author2_code2.jpg"])
        XCTAssertEqual(folder(root, "Travel"), ["author0_code3.jpg", "author2_code2.jpg"])
        XCTAssertEqual(folder(root, "Unsorted"), ["author1_code4.jpg", "author2_code5.jpg"])
        XCTAssertEqual(service.pageCalls, calls, "sorting works on what is recorded, offline")
    }

    func testOnlyTheChosenFolderIsDownloaded() async throws {
        let root = temporaryFolder()
        let service = labelledService()
        let downloader = FakeDownloader()
        let manifest = try await run(service, downloader, root: root, list: ["11"], download: ["11"])
        XCTAssertNil(service.pageCalls[allPostsID], "All Posts is not listed for one collection")
        XCTAssertNil(service.pageCalls["12"])
        XCTAssertEqual(downloader.total, 2)
        XCTAssertEqual(folder(root, "Recipes"), ["author1_code1.jpg", "author2_code2.jpg"])
        XCTAssertEqual(manifest.posts.values.filter { !$0.files.isEmpty }.count, 2)
    }

    func testKeepingUnsortedDownloadsOnlyPostsInNoCollection() async throws {
        let root = temporaryFolder()
        let service = labelledService()
        let downloader = FakeDownloader()
        _ = try await run(service, downloader, root: root, list: [othersID], download: [othersID])
        XCTAssertNotNil(service.pageCalls[allPostsID], "All Posts is listed to find posts in no collection")
        XCTAssertEqual(downloader.total, 2)
        XCTAssertEqual(folder(root, "Unsorted"), ["author1_code4.jpg", "author2_code5.jpg"])
        XCTAssertTrue(folder(root, "Recipes").isEmpty)
    }

    func testAPostLeavesUnsortedWhenItTurnsOutToBeInACollection() async throws {
        let root = temporaryFolder()
        // Post 3 is in Travel, but its label is missing, so listing All Posts files it under Unsorted.
        let posts = [makePost(1, collections: ["11"]), makePost(3, collections: [])]
        let service = FakeService(collections: [.allPosts, recipes, travel], feeds: [allPostsID: posts, "11": [posts[0]], "12": [posts[1]]])
        let manifest = try await run(service, FakeDownloader(), root: root)
        XCTAssertEqual(manifest.collection(othersID)?.postIDs, [], "Travel's own list showed where it belongs")
        XCTAssertEqual(manifest.collection("12")?.postIDs, ["1003"])
        XCTAssertEqual(folder(root, "Travel"), ["author0_code3.jpg"])
        XCTAssertTrue(folder(root, "Unsorted").isEmpty)
        XCTAssertEqual(folder(root, "All Posts"), ["author0_code3.jpg", "author1_code1.jpg"])
    }

    func testAnOldOthersFolderBecomesUnsortedRightAfterAllPosts() async throws {
        let root = temporaryFolder()
        _ = try await run(labelledService(), FakeDownloader(), root: root)
        // As an earlier version left it: called "Others", in a folder "Others", after the collections.
        let data = root.appendingPathComponent("tester/Savebox Data/library.json")
        var header = try JSONSerialization.jsonObject(with: Data(contentsOf: data)) as! [String: Any]
        var collections = header["collections"] as! [[String: Any]]
        var unsorted = collections.remove(at: collections.firstIndex { $0["kind"] as? String == "others" }!)
        unsorted["name"] = "Others"
        unsorted["folderName"] = "Others"
        collections.append(unsorted)
        header["collections"] = collections
        try JSONSerialization.data(withJSONObject: header).write(to: data)
        let tester = root.appendingPathComponent("tester")
        try FileManager.default.moveItem(at: tester.appendingPathComponent("Unsorted"), to: tester.appendingPathComponent("Others"))

        let manifest = try await LibraryStore().open(account: account, backupRoot: root)
        XCTAssertEqual(manifest.collections.map(\.name), ["All Posts", "Unsorted", "Recipes", "Travel"])
        XCTAssertEqual(manifest.collection(othersID)?.folderName, "Unsorted")
        XCTAssertEqual(folder(root, "Unsorted"), ["author1_code4.jpg", "author2_code5.jpg"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: tester.appendingPathComponent("Others").path))
    }

    func testKeepOfflineIsRemembered() async throws {
        let root = temporaryFolder()
        _ = try await run(labelledService(), FakeDownloader(), root: root, list: ["11"], download: ["11"])
        let store = LibraryStore()
        try await store.open(account: account, backupRoot: root)
        await store.setKeepOffline(collectionID: "11", true)
        await store.setKeepOffline(collectionID: othersID, true)
        try await store.flush()
        let reopened = try await LibraryStore().open(account: account, backupRoot: root)
        XCTAssertEqual(reopened.collection("11")?.keepOffline, true)
        XCTAssertEqual(reopened.collection(othersID)?.keepOffline, true)
        XCTAssertNil(reopened.collection("12")?.keepOffline)
    }

    /// Instagram naming a collection or highlight twice must not stop the app (it used to: a
    /// dictionary was built from the list on the assumption that every id is there once).
    func testCollectionsAndHighlightsListedTwiceAreTakenOnce() async throws {
        let root = temporaryFolder()
        let store = LibraryStore()
        _ = try await store.open(account: Account(id: "42", username: "tester"), backupRoot: root)
        let recipes = RemoteCollection(id: "11", name: "Recipes", kind: .named)
        var records = try await store.syncCollections([.allPosts, recipes, recipes, .allPosts])
        XCTAssertEqual(records.filter { $0.id == "11" }.count, 1)
        records = try await store.syncCollections([recipes, recipes], authoritative: false)
        XCTAssertEqual(records.filter { $0.id == "11" }.count, 1)

        let summer = RemoteCollection(id: "highlight:1", name: "Summer", kind: .highlight)
        let highlights = try await store.syncHighlights([summer, summer])
        XCTAssertEqual(highlights.map(\.id), ["highlight:1"])
        try await store.flush()

        // An index that lists a collection twice still opens.
        let file = root.appendingPathComponent("tester/Savebox Data/library.json")
        var header = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        var listed = header["collections"] as! [[String: Any]]
        listed.append(listed.first { ($0["id"] as? String) == "11" }!)
        header["collections"] = listed
        try JSONSerialization.data(withJSONObject: header).write(to: file)
        let reopened = try await LibraryStore().open(account: Account(id: "42", username: "tester"), backupRoot: root)
        XCTAssertEqual(reopened.collections.filter { $0.id == "11" }.count, 1)
    }
}

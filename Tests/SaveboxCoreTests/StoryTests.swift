import XCTest
@testable import SaveboxCore

/// Story highlights and the story archive: their own folders, only when chosen, read once.
final class StoryTests: XCTestCase {
    let account = Account(id: "42", username: "tester")
    let summer = RemoteCollection(id: "highlight:1", name: "Summer / 2026", kind: .highlight, mediaCount: 2)
    let food = RemoteCollection(id: "highlight:2", name: "Food", kind: .highlight, mediaCount: 1)

    private func service() -> FakeService {
        let service = FakeService(collections: [.allPosts], feeds: [RemoteCollection.allPostsID: [makePost(1)]])
        service.highlightTray = [summer, food]
        service.reels = [
            "highlight:1": [makeStory(1, at: storyDate(0)), makeStory(2, at: storyDate(1), video: true)],
            "highlight:2": [makeStory(3, at: storyDate(20))],
        ]
        // Two archive days in July, one in August (all mid-month, whatever the time zone).
        let days = [storyDate(31), storyDate(2), storyDate(1)]
        service.archive = days.enumerated().map { StoryDay(id: "archiveDay:\($0.offset)", date: $0.element, mediaCount: 1) }
        for (n, day) in days.enumerated() { service.reels["archiveDay:\(n)"] = [makeStory(10 + n, at: day)] }
        return service
    }

    private func run(_ service: FakeService, _ downloader: FakeDownloader = FakeDownloader(), root: URL, list: Set<String>? = nil, download: Set<String>? = nil) async throws -> (BackupSummary, LibraryManifest) {
        let store = LibraryStore()
        let engine = BackupEngine(service: service, store: store, downloader: downloader, sleeper: InstantSleeper())
        var options = BackupOptions()
        options.minimumFreeSpace = 0
        options.selectedCollectionIDs = list
        options.downloadCollections = download
        let summary = try await engine.run(account: account, backupRoot: root, options: options) { _ in }
        return (summary, await store.snapshot()!)
    }

    private func folder(_ root: URL, _ path: String) -> [String] {
        files(in: root.appendingPathComponent("tester").appendingPathComponent(path))
    }

    private func stamp(_ date: Date) -> String { LibraryNaming.storyStamp.string(from: date) }

    private func month(_ date: Date) -> String { String(StoryDay(id: "x", date: date).monthID.dropFirst("archive:".count)) }

    func testHighlightsAndArchiveGoIntoTheirOwnFolders() async throws {
        let root = temporaryFolder()
        let (_, manifest) = try await run(service(), root: root)
        XCTAssertEqual(folder(root, "Highlights/Summer - 2026"), [
            "tester_\(stamp(storyDate(0)))_39001.jpg", "tester_\(stamp(storyDate(1)))_39002.mp4",
        ])
        XCTAssertEqual(folder(root, "Highlights/Food"), ["tester_\(stamp(storyDate(20)))_39003.jpg"])
        XCTAssertEqual(folder(root, "Story Archive/\(month(storyDate(1)))").count, 2)
        XCTAssertEqual(folder(root, "Story Archive/\(month(storyDate(31)))"), ["tester_\(stamp(storyDate(31)))_39010.jpg"])
        XCTAssertEqual(manifest.collections.map(\.kind), [.allPosts, .others, .highlights, .highlight, .highlight, .storyArchive, .storyMonth, .storyMonth])
        XCTAssertEqual(manifest.collections.filter { $0.kind == .storyMonth }.map(\.id), ["archive:\(month(storyDate(31)))", "archive:\(month(storyDate(1)))"], "newest month first")
        XCTAssertEqual(folder(root, "All Posts"), ["author1_code1.jpg"], "saved posts are unaffected")
    }

    func testOnlyTheChosenStoriesAreRead() async throws {
        let root = temporaryFolder()
        let service = service()
        let downloader = FakeDownloader()
        _ = try await run(service, downloader, root: root, list: [RemoteCollection.highlightsID], download: [RemoteCollection.highlightsID])
        XCTAssertEqual(service.archivePageCalls, 0, "the archive was not chosen")
        XCTAssertNil(service.pageCalls[RemoteCollection.allPostsID], "nor were saved posts")
        XCTAssertEqual(downloader.total, 3)

        // One highlight on its own.
        let other = temporaryFolder()
        let alone = FakeDownloader()
        _ = try await run(self.service(), alone, root: other, list: ["highlight:2"], download: ["highlight:2"])
        XCTAssertEqual(alone.total, 1)
        XCTAssertEqual(folder(other, "Highlights/Food").count, 1)
        XCTAssertTrue(folder(other, "Highlights/Summer - 2026").isEmpty)
    }

    func testArchiveDaysAreReadOnce() async throws {
        let root = temporaryFolder()
        let service = service()
        let downloader = FakeDownloader()
        _ = try await run(service, downloader, root: root, list: [RemoteCollection.storyArchiveID], download: [RemoteCollection.storyArchiveID])
        XCTAssertEqual(downloader.total, 3)
        let reads = service.storyRequests.flatMap { $0 }.filter { $0.hasPrefix("archiveDay:") }.count
        _ = try await run(service, downloader, root: root, list: [RemoteCollection.storyArchiveID], download: [RemoteCollection.storyArchiveID])
        XCTAssertEqual(service.storyRequests.flatMap { $0 }.filter { $0.hasPrefix("archiveDay:") }.count, reads, "days already read are skipped")
        XCTAssertEqual(downloader.total, 3)
    }

    func testARefusedHighlightsTrayDoesNotStopTheUpdate() async throws {
        let service = service()
        service.refuseHighlights = true
        let (summary, _) = try await run(service, root: temporaryFolder())
        XCTAssertEqual(summary.notes.count, 1)
        XCTAssertTrue(summary.notes[0].contains("Highlights"))
        XCTAssertGreaterThanOrEqual(summary.filesDownloaded, 4, "the saved post and the archive still came through")
    }

    func testSavingJustThePostsBeingViewed() async throws {
        let root = temporaryFolder()
        let store = LibraryStore()
        let downloader = FakeDownloader()
        let engine = BackupEngine(service: service(), store: store, downloader: downloader, sleeper: InstantSleeper())
        try await store.open(account: account, backupRoot: root)
        try await store.syncCollections([.allPosts, RemoteCollection(id: "11", name: "Recipes", kind: .named)])
        try await store.flush()
        var options = BackupOptions()
        options.minimumFreeSpace = 0
        let summary = try await engine.save([makePost(7, collections: ["11"])], into: "11", account: account, backupRoot: root, options: options)
        XCTAssertEqual(summary.filesDownloaded, 1)
        XCTAssertEqual(downloader.total, 1)
        XCTAssertEqual(folder(root, "Recipes"), ["author1_code7.jpg"])
    }

    func testReadingInstagramsStoryAnswers() throws {
        let tray = JSON(try JSONSerialization.jsonObject(with: Data(#"{"tray":[{"id":"highlight:17","title":"Trips","media_count":4,"cover_media":{"cropped_image_version":{"url":"http://cdn.example/c.jpg"}}}],"status":"ok"}"#.utf8)))
        let highlights = StoryParser.highlights(in: tray)
        XCTAssertEqual(highlights.map(\.id), ["highlight:17"])
        XCTAssertEqual(highlights.first?.name, "Trips")
        XCTAssertEqual(highlights.first?.mediaCount, 4)
        XCTAssertEqual(highlights.first?.coverURLs.first?.scheme, "https")

        let web = JSON(try JSONSerialization.jsonObject(with: Data(#"{"data":{"xdt_api__v1__feed__reels_media":{"reels_media":[{"id":"highlight:17","user":{"username":"me"},"items":[{"pk":"5","id":"5_42","taken_at":1784030400,"media_type":1,"image_versions2":{"candidates":[{"url":"https://cdn/a.jpg","width":1080,"height":1920}]}}]}]}}}"#.utf8)))
        let stories = StoryParser.reels(in: web)["highlight:17"] ?? []
        XCTAssertEqual(stories.map(\.post.id), ["5"])
        XCTAssertEqual(stories.first?.post.isStory, true)
        XCTAssertEqual(stories.first?.post.username, "me")

        let rest = JSON(try JSONSerialization.jsonObject(with: Data(#"{"reels":{"archiveDay:1784030400":{"id":"archiveDay:1784030400","items":[{"pk":"6","taken_at":1784030400,"user":{"username":"me"},"video_versions":[{"url":"https://cdn/v.mp4","width":720,"height":1280}]}]}},"status":"ok"}"#.utf8)))
        XCTAssertEqual(StoryParser.reels(in: rest)["archiveDay:1784030400"]?.first?.post.assets.first?.kind, .video)

        let shells = JSON(try JSONSerialization.jsonObject(with: Data(#"{"items":[{"id":"archiveDay:1784030400","timestamp":1784030400,"media_count":3},{"id":"archiveDay:1786708800","timestamp":1786708800,"media_count":1}],"more_available":true,"next_max_id":"QQ=="}"#.utf8)))
        let days = StoryParser.days(in: shells)
        XCTAssertEqual(days.map(\.id), ["archiveDay:1786708800", "archiveDay:1784030400"], "newest first")
        XCTAssertEqual(days.last?.mediaCount, 3)
    }
}

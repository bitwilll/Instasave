import Foundation

// Story highlights and the story archive.
//
// Instagram changes these requests often (late 2026: the Stories query moved to
// PolarisStoriesV3ReelPageStandaloneQuery on /api/graphql; the REST highlights tray has answered
// 403 at times). Each read tries the route Instagram's own website uses now, then an older one,
// and every answer is read tolerantly: whatever object carries a highlight or archive-day id.

public protocol StoryService: Sendable {
    /// The account's story highlights, as collections of kind `.highlight` ("highlight:<n>").
    func highlights(userID: String) async throws -> [RemoteCollection]
    /// One page of the story archive: days with stories, newest first.
    func storyArchiveDays(cursor: String?) async throws -> (days: [StoryDay], nextCursor: String?)
    /// The stories in each reel: a highlight ("highlight:<n>") or an archive day ("archiveDay:<n>").
    func storyItems(reelIDs: [String]) async throws -> [String: [RemotePost]]
}

extension StoryService {
    public func highlights(userID: String) async throws -> [RemoteCollection] { [] }
    public func storyArchiveDays(cursor: String?) async throws -> (days: [StoryDay], nextCursor: String?) { ([], nil) }
    public func storyItems(reelIDs: [String]) async throws -> [String: [RemotePost]] { [:] }
}

extension InstagramAPI {
    public static let storiesQueryName = "PolarisStoriesV3ReelPageStandaloneQuery"
    public static let storiesDocID = "29341065465524437"
    public static let highlightsTrayQueryName = "PolarisProfileStoryHighlightsTrayContentQuery"
    public static let highlightsTrayDocID = "26970053832668570"

    public func highlights(userID: String) async throws -> [RemoteCollection] {
        do {
            let json = try await perform(TransportRequest(path: "/api/v1/highlights/\(userID)/highlights_tray/"))
            return StoryParser.highlights(in: json)
        } catch let error as InstagramError where StoryParser.tryAnotherRoute(error) {
            let json = try await graphQL(name: Self.highlightsTrayQueryName, docID: Self.highlightsTrayDocID, variables: ["user_id": userID])
            return StoryParser.highlights(in: json)
        }
    }

    public func storyArchiveDays(cursor: String?) async throws -> (days: [StoryDay], nextCursor: String?) {
        var query = [
            URLQueryItem(name: "include_suggested_highlights", value: "false"),
            URLQueryItem(name: "is_in_archive_home", value: "true"),
            URLQueryItem(name: "include_cover", value: "0"),
            URLQueryItem(name: "timezone_offset", value: String(TimeZone.current.secondsFromGMT())),
        ]
        if let cursor, !cursor.isEmpty { query.append(URLQueryItem(name: "max_id", value: cursor)) }
        let json = try await perform(TransportRequest(path: "/api/v1/archive/reel/day_shells/", query: query))
        let more = json["more_available"].bool ?? (json["next_max_id"].string != nil)
        return (StoryParser.days(in: json), more ? json["next_max_id"].string : nil)
    }

    public func storyItems(reelIDs: [String]) async throws -> [String: [RemotePost]] {
        guard !reelIDs.isEmpty else { return [:] }
        // Highlights: Instagram's website reads them with its Story page query. Archive days have
        // been read through the REST reels endpoint; each route is tried when the other gives nothing.
        let highlightsFirst = reelIDs.allSatisfy { $0.hasPrefix("highlight:") }
        let routes: [() async throws -> JSON] = [
            {
                try await self.graphQL(name: Self.storiesQueryName, docID: Self.storiesDocID, variables: [
                    "media_id": NSNull(),
                    "reel_ids_arr": reelIDs,
                    "__relay_internal__pv__PolarisCommunityNoteStoriesLabelEnabledrelayprovider": true,
                ])
            },
            {
                try await self.perform(TransportRequest(path: "/api/v1/feed/reels_media/", query: reelIDs.map { URLQueryItem(name: "reel_ids", value: $0) }))
            },
        ]
        var lastError: Error?
        for route in highlightsFirst ? routes : routes.reversed() {
            do {
                let found = StoryParser.reels(in: try await route())
                if !found.isEmpty { return found }
            } catch let error as InstagramError where StoryParser.tryAnotherRoute(error) {
                lastError = error
            }
        }
        if let lastError { throw lastError }
        return [:]
    }
}

enum StoryParser {
    /// Errors after which another route is worth trying; sign-in problems and rate limits are not.
    static func tryAnotherRoute(_ error: InstagramError) -> Bool {
        switch error {
        case .notFound, .unexpectedResponse: return true
        case .server(let status, _): return status == 400 || status == 403 || status == 404 || status == 405 || status == 410 || status == 200
        default: return false
        }
    }

    /// Every object in the answer that describes a highlight.
    static func highlights(in json: JSON) -> [RemoteCollection] {
        var result: [RemoteCollection] = []
        var seen = Set<String>()
        walk(json.raw) { object in
            guard let id = JSON(object["id"]).string, id.hasPrefix("highlight:"), seen.insert(id).inserted else { return }
            let item = JSON(object)
            let title = item["title"].string ?? item["name"].string
            let cover = item["cover_media"]["cropped_image_version"]["url"].url
                ?? item["cover_media"]["full_image_version"]["url"].url
                ?? item["cover_media"]["cropped_image_version"]["uri"].url
            result.append(RemoteCollection(
                id: id,
                name: (title?.isEmpty == false ? title! : "Highlight"),
                kind: .highlight,
                mediaCount: item["media_count"].int,
                coverURLs: cover.map { [MediaAsset.secure($0)] } ?? []
            ))
        }
        return result
    }

    /// Every archive day in the answer.
    static func days(in json: JSON) -> [StoryDay] {
        var result: [StoryDay] = []
        var seen = Set<String>()
        walk(json.raw) { object in
            guard let id = JSON(object["id"]).string, id.hasPrefix("archiveDay:"), seen.insert(id).inserted else { return }
            let item = JSON(object)
            let date = MediaParser.date(item["timestamp"]) ?? MediaParser.date(item["latest_reel_media"])
                ?? Double(id.dropFirst("archiveDay:".count)).flatMap { $0 > 0 ? MediaParser.date(JSON($0)) : nil }
            guard let date else { return }
            result.append(StoryDay(id: id, date: date, mediaCount: item["media_count"].int))
        }
        return result.sorted { $0.date > $1.date }
    }

    /// The stories of each reel in the answer, by reel id: from the website query
    /// (`data.xdt_api__v1__feed__reels_media.reels_media`) or the REST endpoint (`reels`).
    static func reels(in json: JSON) -> [String: [RemotePost]] {
        var reels: [(id: String, reel: JSON)] = []
        for reel in json["data"]["xdt_api__v1__feed__reels_media"]["reels_media"].array {
            if let id = reel["id"].string { reels.append((id, reel)) }
        }
        for reel in json["reels_media"].array {
            if let id = reel["id"].string { reels.append((id, reel)) }
        }
        if let map = json["reels"].dictionary {
            for (id, reel) in map { reels.append((id, JSON(reel))) }
        }
        var result: [String: [RemotePost]] = [:]
        for (id, reel) in reels where result[id] == nil {
            let owner = reel["user"]["username"].string ?? reel["owner"]["username"].string
            result[id] = reel["items"].array.compactMap { item -> RemotePost? in
                guard var post = MediaParser.post(from: item) else { return nil }
                post.isStory = true
                if post.username == "unknown", let owner { post.username = owner }
                return RemotePost(post: post, rawJSON: item.data() ?? Data())
            }
        }
        return result
    }

    private static func walk(_ value: Any?, _ visit: ([String: Any]) -> Void) {
        if let object = value as? [String: Any] {
            visit(object)
            for child in object.values { walk(child, visit) }
        } else if let list = value as? [Any] {
            for child in list { walk(child, visit) }
        }
    }
}

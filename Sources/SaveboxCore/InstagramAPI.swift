import Foundation

// MARK: - Transport

public enum HTTPMethod: String, Sendable {
    case get = "GET"
    case post = "POST"
}

public struct TransportRequest: Sendable {
    public var method: HTTPMethod
    /// Absolute path on the Instagram origin, e.g. `/api/v1/feed/saved/posts/`.
    public var path: String
    public var query: [URLQueryItem]
    /// Body of a POST, sent as `application/x-www-form-urlencoded`.
    public var form: [URLQueryItem]
    /// Extra headers on top of the ones every request carries (CSRF token, app id, claim).
    public var headers: [String: String]
    public var timeout: TimeInterval

    public init(
        method: HTTPMethod = .get,
        path: String,
        query: [URLQueryItem] = [],
        form: [URLQueryItem] = [],
        headers: [String: String] = [:],
        timeout: TimeInterval = 40
    ) {
        self.method = method
        self.path = path
        self.query = query
        self.form = form
        self.headers = headers
        self.timeout = timeout
    }

    /// Path plus query string, strictly percent-encoded (cursors are base64 and contain `+`, `/`, `=`).
    public var relativeURL: String {
        query.isEmpty ? path : path + "?" + Self.encode(query)
    }

    public var formBody: String { Self.encode(form) }

    public static func encode(_ items: [URLQueryItem]) -> String {
        items.map { "\(escape($0.name))=\(escape($0.value ?? ""))" }.joined(separator: "&")
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func escape(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }
}

public struct TransportResponse: Sendable {
    public var status: Int
    public var body: Data
    /// True when the server redirected the request (typically to the login or a challenge page).
    public var redirected: Bool
    public var finalURL: String?

    public init(status: Int, body: Data, redirected: Bool = false, finalURL: String? = nil) {
        self.status = status
        self.body = body
        self.redirected = redirected
        self.finalURL = finalURL
    }
}

public enum TransportError: Error, Sendable, CustomStringConvertible {
    case notReady(String)
    case network(String)
    case timedOut

    public var description: String {
        switch self {
        case .notReady(let why): return "The Instagram session is not ready: \(why)"
        case .network(let why): return why
        case .timedOut: return "The request timed out."
        }
    }
}

/// Talks to the Instagram web origin as the signed-in person.
///
/// The app's implementation runs `fetch()` inside a signed-in web view, so cookies never leave
/// WebKit. Tests substitute a scripted transport.
public protocol InstagramTransport: Sendable {
    func send(_ request: TransportRequest) async throws -> TransportResponse
    /// Reads Instagram's signed-in page for the viewer and the page tokens. `refresh` reloads it.
    func pageContext(refresh: Bool) async throws -> PageContext
}

// MARK: - Errors

public enum InstagramError: Error, Sendable, Equatable {
    /// No valid session: the person has to sign in again.
    case notLoggedIn
    /// Instagram wants the person to confirm something (checkpoint / challenge) in the browser.
    case challengeRequired
    /// Instagram asked us to slow down.
    case rateLimited(message: String?)
    /// The post or collection no longer exists, or the route is gone.
    case notFound
    case server(status: Int, message: String?)
    case unexpectedResponse(String)
    case network(String)

    /// Problems that end a backup until the person acts in the browser.
    public var needsSignIn: Bool {
        self == .notLoggedIn || self == .challengeRequired
    }

    public var isRateLimit: Bool {
        if case .rateLimited = self { return true }
        return false
    }
}

extension InstagramError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notLoggedIn:
            return "Your Instagram session has expired. Please log in again."
        case .challengeRequired:
            return "Instagram wants you to confirm it's you before continuing."
        case .rateLimited(let message):
            return "Instagram asked to slow down" + (message.map { " (\($0))" } ?? "") + "."
        case .notFound:
            return "This item is no longer available on Instagram."
        case .server(let status, let message):
            return "Instagram returned an error (HTTP \(status))" + (message.map { ": \($0)" } ?? "") + "."
        case .unexpectedResponse(let detail):
            return "Instagram sent an unexpected response: \(detail)"
        case .network(let detail):
            return "Network problem: \(detail)"
        }
    }
}

// MARK: - Service

public protocol InstagramService: StoryService {
    func account(userID: String) async throws -> Account
    /// Every saved collection, "All Posts" first.
    func collections() async throws -> CollectionList
    /// The name of one collection, for collections found only through their posts.
    func collectionName(id: String) async throws -> String?
    func posts(in collection: RemoteCollection, cursor: String?) async throws -> PostPage
    /// Re-reads one post, which yields fresh download URLs.
    func post(id: String) async throws -> RemotePost
    /// Instagram asked to slow down: keep a gentler pace from now on.
    func slowDown() async
}

extension InstagramService {
    public func slowDown() async {}
}

/// How long to wait between API requests. Listing is deliberately unhurried: downloads are the
/// slow part anyway, and a calm request rate is what keeps an account in good standing.
public struct Pacing: Sendable, Equatable, Codable {
    public var minInterval: Double
    public var maxInterval: Double

    public init(minInterval: Double, maxInterval: Double) {
        self.minInterval = minInterval
        self.maxInterval = max(minInterval, maxInterval)
    }

    /// About the pace of someone scrolling through their saved posts.
    public static let normal = Pacing(minInterval: 1.5, maxInterval: 3.0)
    public static let gentle = Pacing(minInterval: 4.0, maxInterval: 8.0)
    public static let none = Pacing(minInterval: 0, maxInterval: 0)
}

/// Instagram's web endpoints for saved posts, called the way its own web client calls them.
public actor InstagramAPI: InstagramService {
    public static let collectionsQueryName = "PolarisProfileSavedTabContentQuery"
    public static let collectionsDocID = "27584326974521636"
    static let collectionTypes = ["ALL_MEDIA_AUTO_COLLECTION", "MEDIA", "AUDIO_AUTO_COLLECTION"]

    private let transport: InstagramTransport
    private var pacing: Pacing
    private let log: Log
    private let sleeper: Sleeper
    private var lastRequestAt: Date?
    private var gateHeld = false
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []
    private var requestCounter = 0

    public init(transport: InstagramTransport, pacing: Pacing = .normal, log: Log = Log(), sleeper: Sleeper = RealSleeper()) {
        self.transport = transport
        self.pacing = pacing
        self.log = log
        self.sleeper = sleeper
    }

    public func setPacing(_ pacing: Pacing) {
        self.pacing = pacing
    }

    // MARK: Account

    public func account(userID: String) async throws -> Account {
        // The signed-in page names its viewer; that is how Instagram's own client knows.
        do {
            let context = try await transport.pageContext(refresh: false)
            if let username = context.username {
                return Account(
                    id: context.viewerID ?? userID,
                    username: username,
                    fullName: context.fullName,
                    profilePictureURL: context.profilePictureURL
                )
            }
            log.warning("Instagram's page did not name the signed-in account; asking the API instead.")
        } catch let error as InstagramError where error.needsSignIn {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log.warning("Could not read Instagram's page: \(error.localizedDescription)")
        }

        // Older routes. They are often rate limited for web sessions now, so failures are not fatal.
        do {
            let user = try await perform(TransportRequest(path: "/api/v1/users/\(Self.pathComponent(userID))/info/"))["user"]
            if let username = user["username"].string, !username.isEmpty {
                return Account(
                    id: user["pk"].string ?? user["id"].string ?? userID,
                    username: username,
                    fullName: user["full_name"].string.flatMap { $0.isEmpty ? nil : $0 },
                    profilePictureURL: user["profile_pic_url"].url
                )
            }
        } catch let error as InstagramError where error.needsSignIn {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log.debug("Profile lookup failed: \(error.localizedDescription)")
        }
        do {
            let form = try await perform(TransportRequest(path: "/api/v1/accounts/edit/web_form_data/"))["form_data"]
            if let username = form["username"].string, !username.isEmpty {
                return Account(id: userID, username: username, fullName: form["first_name"].string.flatMap { $0.isEmpty ? nil : $0 })
            }
        } catch let error as InstagramError where error.needsSignIn {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log.debug("Account form lookup failed: \(error.localizedDescription)")
        }
        log.warning("Could not find the account's username; using its id for the folder name.")
        return Account(id: userID, username: "instagram-\(userID)")
    }

    // MARK: Collections

    public func collections() async throws -> CollectionList {
        do {
            return CollectionList(collections: Self.ordered(try await collectionsViaGraphQL()), isComplete: true)
        } catch let error as InstagramError where error.isRateLimit || error == .challengeRequired {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log.warning("Instagram's collections query failed (\(error.localizedDescription)); trying the older route.")
        }
        do {
            return CollectionList(collections: Self.ordered(try await collectionsViaREST()), isComplete: true)
        } catch let error as InstagramError where error.isRateLimit || error == .challengeRequired {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log.warning("The older collections route failed too (\(error.localizedDescription)).")
        }
        return CollectionList(collections: [.allPosts], isComplete: false)
    }

    private func collectionsViaGraphQL() async throws -> [RemoteCollection] {
        var result: [RemoteCollection] = []
        var seen = Set<String>()
        var after: String?
        var pages = 0
        repeat {
            var variables: [String: Any] = ["collection_types": Self.collectionTypes, "first": 12]
            if let after { variables["after"] = after }
            let json = try await graphQL(name: Self.collectionsQueryName, docID: Self.collectionsDocID, variables: variables)
            let connection = json["data"]["viewer"]["collections_unified_with_auto_collections"]
            guard connection["edges"].raw is [Any] else {
                throw InstagramError.unexpectedResponse("the collections query returned no list")
            }
            for edge in connection["edges"].array {
                if let collection = Self.parseCollection(edge["node"]), seen.insert(collection.id).inserted {
                    result.append(collection)
                }
            }
            let info = connection["page_info"]
            let next = info["has_next_page"].bool == true ? info["end_cursor"].string : nil
            after = (next?.isEmpty == false && next != after) ? next : nil
            pages += 1
        } while after != nil && pages < 200
        log.info("Found \(result.count) saved collection(s).")
        return result
    }

    private func collectionsViaREST() async throws -> [RemoteCollection] {
        var result: [RemoteCollection] = []
        var seen = Set<String>()
        var cursor: String?
        var pages = 0
        repeat {
            var query = [
                URLQueryItem(name: "collection_types", value: #"["ALL_MEDIA_AUTO_COLLECTION","MEDIA","AUDIO_AUTO_COLLECTION"]"#),
                URLQueryItem(name: "get_cover_media_lists", value: "true"),
                URLQueryItem(name: "include_public_only", value: "0"),
            ]
            if let cursor { query.append(URLQueryItem(name: "max_id", value: cursor)) }
            let json = try await perform(TransportRequest(path: "/api/v1/collections/list/", query: query))
            guard json["items"].raw is [Any] else {
                throw InstagramError.unexpectedResponse("the collections list has no items")
            }
            for item in json["items"].array {
                if let collection = Self.parseCollection(item), seen.insert(collection.id).inserted {
                    result.append(collection)
                }
            }
            cursor = Self.nextCursor(json, previous: cursor)
            pages += 1
        } while cursor != nil && pages < 200
        log.info("Found \(result.count) saved collection(s).")
        return result
    }

    public func collectionName(id: String) async throws -> String? {
        let json = try await perform(TransportRequest(
            path: "/api/v1/feed/collection/\(Self.pathComponent(id))/all/",
            query: [URLQueryItem(name: "max_id", value: "")]
        ))
        let name = json["save_media_response"]["collection_name"].string ?? json["collection_name"].string
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: Posts

    public func posts(in collection: RemoteCollection, cursor: String?) async throws -> PostPage {
        let request: TransportRequest
        if collection.kind == .allPosts {
            // The web client sends no query at all on the first page.
            var query: [URLQueryItem] = []
            if let cursor, !cursor.isEmpty { query.append(URLQueryItem(name: "max_id", value: cursor)) }
            request = TransportRequest(path: "/api/v1/feed/saved/posts/", query: query)
        } else {
            // …but always sends max_id (empty on the first page) for a collection.
            request = TransportRequest(
                path: "/api/v1/feed/collection/\(Self.pathComponent(collection.id))/posts/",
                query: [URLQueryItem(name: "max_id", value: cursor ?? "")]
            )
        }
        let json = try await perform(request)
        guard json["items"].raw is [Any] else {
            throw InstagramError.unexpectedResponse("the saved feed has no items")
        }
        var posts: [RemotePost] = []
        var skipped = 0
        for item in json["items"].array {
            let media = item["media"].exists ? item["media"] : item
            if let post = MediaParser.post(from: media), let raw = media.data() {
                posts.append(RemotePost(post: post, rawJSON: raw))
            } else {
                skipped += 1
            }
        }
        if skipped > 0 { log.debug("Skipped \(skipped) saved item(s) without downloadable media in \(collection.name).") }
        return PostPage(posts: posts, nextCursor: Self.nextCursor(json, previous: cursor), skipped: skipped)
    }

    public func post(id: String) async throws -> RemotePost {
        let json = try await perform(TransportRequest(path: "/api/v1/media/\(Self.pathComponent(id))/info/"))
        let media = json["items"][0]
        guard media.exists else { throw InstagramError.notFound }
        guard let post = MediaParser.post(from: media), let raw = media.data() else {
            throw InstagramError.unexpectedResponse("the post has no downloadable media")
        }
        return RemotePost(post: post, rawJSON: raw)
    }

    // MARK: GraphQL

    func graphQL(name: String, docID: String, variables: [String: Any]) async throws -> JSON {
        var context = try await transport.pageContext(refresh: false)
        var attempt = 0
        while true {
            guard let dtsg = context.dtsg else {
                guard attempt == 0 else {
                    throw InstagramError.unexpectedResponse("Instagram's page did not include the token its own client uses")
                }
                attempt += 1
                context = try await transport.pageContext(refresh: true)
                continue
            }
            requestCounter += 1
            let variablesData = try JSONSerialization.data(withJSONObject: variables, options: [.sortedKeys, .withoutEscapingSlashes])
            var form: [URLQueryItem] = [
                URLQueryItem(name: "av", value: context.actorID ?? "0"),
                URLQueryItem(name: "__d", value: "www"),
                URLQueryItem(name: "__user", value: context.userParam ?? "0"),
                URLQueryItem(name: "__a", value: "1"),
                URLQueryItem(name: "__req", value: String(requestCounter, radix: 36)),
                URLQueryItem(name: "dpr", value: "2"),
            ]
            if let revision = context.clientRevision { form.append(URLQueryItem(name: "__rev", value: revision)) }
            form += [
                URLQueryItem(name: "fb_dtsg", value: dtsg),
                URLQueryItem(name: "jazoest", value: Self.jazoest(dtsg)),
            ]
            if let lsd = context.lsd { form.append(URLQueryItem(name: "lsd", value: lsd)) }
            form += [
                URLQueryItem(name: "fb_api_caller_class", value: "RelayModern"),
                URLQueryItem(name: "fb_api_req_friendly_name", value: name),
                URLQueryItem(name: "server_timestamps", value: "true"),
                URLQueryItem(name: "variables", value: String(decoding: variablesData, as: UTF8.self)),
                URLQueryItem(name: "doc_id", value: context.collectionsDocID ?? docID),
            ]
            var headers = ["X-FB-Friendly-Name": name, "X-IG-Max-Touch-Points": "0"]
            if let lsd = context.lsd { headers["X-FB-LSD"] = lsd }

            do {
                return try await perform(TransportRequest(method: .post, path: "/api/graphql", form: form, headers: headers))
            } catch let error as InstagramError where attempt == 0 && (error == .notLoggedIn || Self.isStaleToken(error)) {
                // Page tokens expire; read the page again once before giving up.
                attempt += 1
                context = try await transport.pageContext(refresh: true)
            }
        }
    }

    static func jazoest(_ token: String) -> String {
        "2" + String(token.utf16.reduce(0) { $0 + Int($1) })
    }

    static func isStaleToken(_ error: InstagramError) -> Bool {
        if case .server(_, let message) = error {
            let lower = (message ?? "").lowercased()
            return lower.contains("1357004") || lower.contains("1357054") || lower.contains("token")
        }
        return false
    }

    // MARK: Request plumbing

    public func slowDown() {
        guard pacing.maxInterval > 0, pacing.minInterval < Pacing.gentle.minInterval else { return }
        pacing = .gentle
        log.info("Instagram asked to slow down; keeping a gentler pace from now on.")
    }

    func perform(_ request: TransportRequest) async throws -> JSON {
        await acquireGate()
        defer { releaseGate() }
        try Task.checkCancellation()

        if let last = lastRequestAt, pacing.maxInterval > 0 {
            let target = Double.random(in: pacing.minInterval...pacing.maxInterval)
            let elapsed = Date().timeIntervalSince(last)
            if elapsed < target { try await sleeper.sleep(seconds: target - elapsed) }
        }

        let label = "\(request.method.rawValue) \(request.path)"
        let started = Date()
        let response: TransportResponse
        do {
            response = try await transport.send(request)
        } catch let error as TransportError {
            lastRequestAt = Date()
            log.warning("\(label) failed: \(error.description)")
            throw InstagramError.network(error.description)
        } catch let error as InstagramError {
            lastRequestAt = Date()
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            lastRequestAt = Date()
            log.warning("\(label) failed: \(error.localizedDescription)")
            throw InstagramError.network(error.localizedDescription)
        }
        lastRequestAt = Date()

        do {
            let json = try Self.interpret(response)
            log.debug("\(label) → \(response.status) in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
            return json
        } catch {
            let snippet = String(decoding: response.body.prefix(240), as: UTF8.self)
                .replacingOccurrences(of: "\n", with: " ")
            log.warning("\(label) → \(response.status)\(response.redirected ? " (redirected to \(response.finalURL ?? "?"))" : ""): \(snippet)")
            throw error
        }
    }

    /// Serialises requests: one at a time, in order.
    private func acquireGate() async {
        if !gateHeld {
            gateHeld = true
            return
        }
        await withCheckedContinuation { gateWaiters.append($0) }
    }

    private func releaseGate() {
        if gateWaiters.isEmpty {
            gateHeld = false
        } else {
            gateWaiters.removeFirst().resume()
        }
    }

    // MARK: Response interpretation (pure, tested)

    /// Turns a raw response into JSON, or into the error it represents.
    public static func interpret(_ response: TransportResponse) throws -> JSON {
        var body = response.body
        // GraphQL replies may start with an anti-hijacking prefix.
        let prefix = Data("for (;;);".utf8)
        if body.starts(with: prefix) { body = body.dropFirst(prefix.count) }
        let json = try? JSON(data: body)
        let isObject = json?.dictionary != nil

        if response.redirected, !isObject {
            let url = (response.finalURL ?? "").lowercased()
            if url.contains("/challenge") || url.contains("/checkpoint") || url.contains("/accounts/suspended")
                || url.contains("/auth_platform") {
                throw InstagramError.challengeRequired
            }
            if url.contains("/accounts/login") || url.contains("/accounts/onetap") {
                throw InstagramError.notLoggedIn
            }
            throw InstagramError.unexpectedResponse("redirected to \(response.finalURL ?? "another page")")
        }

        let message = json?["message"].string
            ?? json?["errorSummary"].string
            ?? json?["errors"][0]["message"].string
        let lower = (message ?? "").lowercased()

        if response.status == 429 || lower.contains("wait a few minutes") || lower.contains("rate limit")
            || lower.contains("feedback_required") || json?["spam"].bool == true {
            throw InstagramError.rateLimited(message: message)
        }
        if lower.contains("challenge_required") || lower.contains("checkpoint_required")
            || json?["checkpoint_url"].exists == true || json?["challenge"].exists == true {
            throw InstagramError.challengeRequired
        }
        if lower.contains("login_required") || json?["require_login"].bool == true || response.status == 401
            || json?["error"].int == 1357001 {
            throw InstagramError.notLoggedIn
        }
        if response.status == 404 || lower.contains("media not found") || lower.contains("media is unavailable")
            || lower.contains("has been deleted") || lower.contains("invalid media_id") {
            throw InstagramError.notFound
        }
        guard (200...299).contains(response.status) else {
            throw InstagramError.server(status: response.status, message: message)
        }
        guard let json, isObject else {
            let head = String(decoding: body.prefix(300), as: UTF8.self).lowercased()
            if head.contains("<!doctype html") || head.contains("<html") {
                throw InstagramError.unexpectedResponse("a web page arrived instead of data")
            }
            throw InstagramError.unexpectedResponse("the response was not JSON")
        }
        // GraphQL-style failures arrive with HTTP 200.
        if let code = json["error"].int, code != 0 {
            throw InstagramError.server(status: response.status, message: "\(code) \(message ?? "")".trimmingCharacters(in: .whitespaces))
        }
        if !json["data"].exists, json["errors"].array.isEmpty == false {
            throw InstagramError.server(status: response.status, message: message)
        }
        if let status = json["status"].string, status != "ok" {
            throw InstagramError.server(status: response.status, message: message ?? status)
        }
        return json
    }

    static func nextCursor(_ json: JSON, previous: String?) -> String? {
        guard json["more_available"].bool == true,
              let next = json["next_max_id"].string ?? json["max_id"].string, !next.isEmpty, next != previous
        else { return nil }
        return next
    }

    static func ordered(_ collections: [RemoteCollection]) -> [RemoteCollection] {
        var result = collections
        // "All Posts" always exists and always comes first.
        if let index = result.firstIndex(where: { $0.kind == .allPosts }) {
            if index != 0 { result.insert(result.remove(at: index), at: 0) }
        } else {
            result.insert(.allPosts, at: 0)
        }
        return result
    }

    /// Reads a collection from either the GraphQL node or the older REST item; both use the same keys.
    static func parseCollection(_ item: JSON) -> RemoteCollection? {
        guard let id = item["collection_id"].string, !id.isEmpty else { return nil }
        let type = item["collection_type"].string ?? ""
        let typename = item["__typename"].string ?? ""
        let covers = coverURLs(item)
        if id == RemoteCollection.allPostsID || type == RemoteCollection.allPostsID || typename == "IGAllMediaAutoCollection" {
            return RemoteCollection(
                id: RemoteCollection.allPostsID,
                name: "All Posts",
                kind: .allPosts,
                mediaCount: item["collection_media_count"].int,
                coverURLs: covers
            )
        }
        // Only collections of posts: saved audio, series, products and the like hold nothing to download.
        if id.hasSuffix("_AUTO_COLLECTION") || typename.contains("Auto") { return nil }
        guard type == "MEDIA" || type.isEmpty else { return nil }
        let name = (item["collection_name"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return RemoteCollection(
            id: id,
            name: name.isEmpty ? "Collection \(id)" : name,
            kind: .named,
            mediaCount: item["collection_media_count"].int,
            coverURLs: covers
        )
    }

    private static func coverURLs(_ item: JSON) -> [URL] {
        var media = item["cover_media_list"].array
        if media.isEmpty, item["cover_media"].exists { media = [item["cover_media"]] }
        return media.prefix(4).compactMap { cover in
            let candidates = cover["image_versions2"]["candidates"].array
            // A thumbnail is enough here: the smallest candidate that is still at least 300 px wide.
            let sized = candidates.compactMap { c -> (URL, Int)? in
                guard let url = c["url"].url else { return nil }
                return (url, c["width"].int ?? 0)
            }
            if let good = sized.filter({ $0.1 >= 300 }).min(by: { $0.1 < $1.1 }) { return good.0 }
            return sized.first?.0
        }
    }

    static func pathComponent(_ value: String) -> String {
        TransportRequest.escape(value)
    }
}

// MARK: - Media parsing

public enum MediaParser {
    /// Reads one media object (the REST shape shared by the saved feed, collection feed and media info).
    public static func post(from media: JSON) -> Post? {
        guard let id = identifier(of: media), !id.isEmpty else { return nil }

        var assets: [MediaAsset] = []
        let children = media["carousel_media"].array
        if !children.isEmpty {
            for (offset, child) in children.enumerated() {
                if let asset = asset(from: child, index: offset + 1, fallbackID: "\(id)_\(offset + 1)") {
                    assets.append(asset)
                }
            }
        } else if let asset = asset(from: media, index: 1, fallbackID: id) {
            assets.append(asset)
        }
        guard !assets.isEmpty else { return nil }
        // Keep indices contiguous even if a slide could not be read.
        for i in assets.indices { assets[i].index = i + 1 }

        let user = media["user"].exists ? media["user"] : media["owner"]
        let caption = media["caption"]["text"].string
        return Post(
            id: id,
            shortcode: media["code"].string ?? media["shortcode"].string,
            productType: media["product_type"].string,
            takenAt: date(media["taken_at"]),
            username: user["username"].string ?? "unknown",
            fullName: user["full_name"].string.flatMap { $0.isEmpty ? nil : $0 },
            caption: caption.flatMap { $0.isEmpty ? nil : $0 },
            likeCount: media["like_count"].int,
            commentCount: media["comment_count"].int,
            locationName: media["location"]["name"].string,
            assets: assets,
            savedCollectionIDs: media["saved_collection_ids"].raw is [Any]
                ? media["saved_collection_ids"].array.compactMap { $0.string }
                : nil
        ).withPreview(preview(of: children.first ?? media) ?? preview(of: media))
    }

    /// A small picture for showing the post without downloading it: the smallest candidate at
    /// least 320 pixels wide, else the largest.
    static func preview(of item: JSON) -> URL? {
        let candidates = item["image_versions2"]["candidates"].array.compactMap(candidate)
        guard !candidates.isEmpty else { return item["display_url"].url.map(MediaAsset.secure) }
        let wide = candidates.filter { ($0.width ?? 0) >= 320 }
        let pick = wide.min { ($0.width ?? 0) < ($1.width ?? 0) } ?? candidates.max { $0.area < $1.area }
        return pick.map { MediaAsset.secure($0.url) }
    }

    static func identifier(of item: JSON) -> String? {
        if let pk = item["pk"].string, !pk.isEmpty { return pk }
        // "id" is "<media pk>_<owner pk>".
        if let id = item["id"].string, let first = id.split(separator: "_").first { return String(first) }
        return nil
    }

    static func asset(from item: JSON, index: Int, fallbackID: String) -> MediaAsset? {
        let id = identifier(of: item) ?? fallbackID
        let videos = item["video_versions"].array
        if !videos.isEmpty, let best = bestVideo(videos) {
            return MediaAsset(
                id: id, index: index, kind: .video, url: best.url,
                width: best.width ?? item["original_width"].int,
                height: best.height ?? item["original_height"].int,
                duration: item["video_duration"].double
            )
        }
        if let best = bestImage(item["image_versions2"]["candidates"].array) {
            return MediaAsset(
                id: id, index: index, kind: .image, url: best.url,
                width: best.width ?? item["original_width"].int,
                height: best.height ?? item["original_height"].int
            )
        }
        // Older GraphQL-shaped objects.
        if let url = item["video_url"].url {
            return MediaAsset(id: id, index: index, kind: .video, url: url, duration: item["video_duration"].double)
        }
        if let url = item["display_url"].url {
            return MediaAsset(id: id, index: index, kind: .image, url: url)
        }
        return nil
    }

    struct Candidate {
        var url: URL
        var width: Int?
        var height: Int?
        var area: Int { (width ?? 0) * (height ?? 0) }
    }

    /// The largest image. Instagram lists the best candidate first, so ties keep the earliest.
    static func bestImage(_ candidates: [JSON]) -> Candidate? {
        let parsed = candidates.compactMap(candidate)
        guard var best = parsed.first else { return nil }
        for c in parsed.dropFirst() where c.area > best.area { best = c }
        return best
    }

    /// The largest video; among equals the highest bitrate, then the last listed.
    static func bestVideo(_ versions: [JSON]) -> Candidate? {
        var best: (candidate: Candidate, bitrate: Int)?
        for version in versions {
            guard let c = candidate(version) else { continue }
            let bitrate = version["bitrate"].int ?? 0
            if let current = best {
                if c.area > current.candidate.area
                    || (c.area == current.candidate.area && bitrate >= current.bitrate) {
                    best = (c, bitrate)
                }
            } else {
                best = (c, bitrate)
            }
        }
        return best?.candidate
    }

    private static func candidate(_ json: JSON) -> Candidate? {
        guard let url = json["url"].url else { return nil }
        return Candidate(url: url, width: json["width"].int, height: json["height"].int)
    }

    static func date(_ json: JSON) -> Date? {
        guard var seconds = json.double, seconds > 0 else { return nil }
        // Some fields carry milliseconds or microseconds.
        while seconds > 100_000_000_000 { seconds /= 1000 }
        return Date(timeIntervalSince1970: seconds)
    }
}

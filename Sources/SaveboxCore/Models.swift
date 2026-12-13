import Foundation

// MARK: - Environment

/// Where the app talks to. Production is instagram.com; tests point it at a local mock server.
public struct InstagramEnvironment: Sendable, Equatable {
    public var baseURL: URL
    /// The web client's public application id (`instagramWebDesktopFBAppId`), sent as `X-IG-App-ID`.
    public var appID: String
    /// Sent as `X-ASBD-ID`, mirroring the web client (`BDHeaderConfig.ASBD_ID`).
    public var asbdID: String
    public var loginPath: String

    public init(
        baseURL: URL,
        appID: String = "936619743392459",
        asbdID: String = "359341",
        loginPath: String = "/accounts/login/"
    ) {
        self.baseURL = baseURL
        self.appID = appID
        self.asbdID = asbdID
        self.loginPath = loginPath
    }

    public static let production = InstagramEnvironment(baseURL: URL(string: "https://www.instagram.com")!)

    public var isProduction: Bool { baseURL.host == "www.instagram.com" }
    public var host: String { baseURL.host ?? "" }

    /// `scheme://host[:port]`, as `location.origin` reports it.
    public var origin: String {
        var s = "\(baseURL.scheme ?? "https")://\(host)"
        if let port = baseURL.port { s += ":\(port)" }
        return s
    }

    public func url(path: String) -> URL {
        URL(string: origin + path) ?? baseURL
    }

    /// Whether a cookie domain belongs to this environment (`.instagram.com` covers `www.instagram.com`).
    public func ownsCookieDomain(_ domain: String) -> Bool {
        let d = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
        return host == d || host.hasSuffix("." + d)
    }
}

// MARK: - Account & collections

public struct Account: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var username: String
    public var fullName: String?
    public var profilePictureURL: URL?

    public init(id: String, username: String, fullName: String? = nil, profilePictureURL: URL? = nil) {
        self.id = id
        self.username = username
        self.fullName = fullName
        self.profilePictureURL = profilePictureURL
    }
}

public enum CollectionKind: String, Codable, Sendable {
    /// Instagram's automatic "All posts" collection: every saved post.
    case allPosts
    /// A collection the person created.
    case named
}

/// A saved collection as Instagram lists it.
public struct RemoteCollection: Codable, Sendable, Hashable, Identifiable {
    public static let allPostsID = "ALL_MEDIA_AUTO_COLLECTION"

    public var id: String
    public var name: String
    public var kind: CollectionKind
    public var mediaCount: Int?
    /// Small cover images (remote, short-lived URLs) for showing the collection before it is backed up.
    public var coverURLs: [URL]

    public init(id: String, name: String, kind: CollectionKind, mediaCount: Int? = nil, coverURLs: [URL] = []) {
        self.id = id
        self.name = name
        self.kind = kind
        self.mediaCount = mediaCount
        self.coverURLs = coverURLs
    }

    public static let allPosts = RemoteCollection(id: allPostsID, name: "All Posts", kind: .allPosts)
}

// MARK: - Posts

public enum MediaKind: String, Codable, Sendable {
    case image
    case video

    public var defaultExtension: String { self == .image ? "jpg" : "mp4" }
}

/// One downloadable file of a post: the photo, the video, or one slide of a carousel.
public struct MediaAsset: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    /// 1-based position inside the post.
    public var index: Int
    public var kind: MediaKind
    /// Best-quality CDN URL. Signed and short-lived: download soon after listing.
    public var url: URL
    public var width: Int?
    public var height: Int?
    public var duration: Double?

    public init(id: String, index: Int, kind: MediaKind, url: URL, width: Int? = nil, height: Int? = nil, duration: Double? = nil) {
        self.id = id
        self.index = index
        self.kind = kind
        self.url = url
        self.width = width
        self.height = height
        self.duration = duration
    }
}

public struct Post: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var shortcode: String?
    public var productType: String?
    public var takenAt: Date?
    public var username: String
    public var fullName: String?
    public var caption: String?
    public var likeCount: Int?
    public var commentCount: Int?
    public var locationName: String?
    public var assets: [MediaAsset]
    /// The named collections Instagram says the post is saved in (`saved_collection_ids`).
    public var savedCollectionIDs: [String]?

    public init(
        id: String,
        shortcode: String? = nil,
        productType: String? = nil,
        takenAt: Date? = nil,
        username: String,
        fullName: String? = nil,
        caption: String? = nil,
        likeCount: Int? = nil,
        commentCount: Int? = nil,
        locationName: String? = nil,
        assets: [MediaAsset],
        savedCollectionIDs: [String]? = nil
    ) {
        self.savedCollectionIDs = savedCollectionIDs
        self.id = id
        self.shortcode = shortcode
        self.productType = productType
        self.takenAt = takenAt
        self.username = username
        self.fullName = fullName
        self.caption = caption
        self.likeCount = likeCount
        self.commentCount = commentCount
        self.locationName = locationName
        self.assets = assets
    }

    public var isVideo: Bool { assets.count == 1 && assets[0].kind == .video }
    public var isCarousel: Bool { assets.count > 1 }

    /// The post's page on instagram.com.
    public var permalink: URL? {
        guard let shortcode, !shortcode.isEmpty else { return nil }
        let kind = (productType == "clips") ? "reel" : "p"
        return URL(string: "https://www.instagram.com/\(kind)/\(shortcode)/")
    }
}

/// A post plus the untouched JSON Instagram returned for it, kept as the metadata backup.
public struct RemotePost: Sendable {
    public var post: Post
    public var rawJSON: Data

    public init(post: Post, rawJSON: Data) {
        self.post = post
        self.rawJSON = rawJSON
    }
}

public struct PostPage: Sendable {
    public var posts: [RemotePost]
    /// Cursor for the next page, or nil when this was the last page.
    public var nextCursor: String?
    /// Items on the page that were not posts with downloadable media.
    public var skipped: Int

    public init(posts: [RemotePost], nextCursor: String?, skipped: Int = 0) {
        self.posts = posts
        self.nextCursor = nextCursor
        self.skipped = skipped
    }
}

/// The saved collections, and whether Instagram actually returned the list. When it did not,
/// only "All Posts" is certain and named collections are found through the posts themselves.
public struct CollectionList: Sendable {
    public var collections: [RemoteCollection]
    public var isComplete: Bool

    public init(collections: [RemoteCollection], isComplete: Bool) {
        self.collections = collections
        self.isComplete = isComplete
    }
}

// MARK: - Page context

/// What Instagram's own signed-in page tells us: who is signed in, plus the page tokens its web
/// client sends with GraphQL queries. Read from the page, never typed in by anyone.
public struct PageContext: Sendable, Equatable {
    public var finalURL: String?
    public var viewerID: String?
    public var username: String?
    public var fullName: String?
    public var profilePictureURL: URL?
    /// Sent as `av`.
    public var actorID: String?
    /// Sent as `__user`.
    public var userParam: String?
    public var dtsg: String?
    public var lsd: String?
    public var clientRevision: String?
    public var collectionsDocID: String?

    public init() {}

    public var isSignedIn: Bool { viewerID != nil || username != nil }

    /// Reads the JSON the page script returns: `{href, blocks: {Name: "<raw object>"}, page: {…}}`.
    public static func parse(_ data: Data) -> PageContext {
        var context = PageContext()
        guard let root = try? JSON(data: data) else { return context }
        func nonEmpty(_ s: String?) -> String? {
            guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty, s != "null" else { return nil }
            return s
        }
        func block(_ name: String) -> JSON {
            if root["blocks"][name].dictionary != nil { return root["blocks"][name] }
            guard let text = root["blocks"][name].string, let raw = text.data(using: .utf8),
                  let json = try? JSON(data: raw) else { return JSON(nil) }
            return json
        }
        context.finalURL = nonEmpty(root["href"].string)

        var viewer = block("PolarisViewer")
        if !viewer["data"].exists, root["page"]["viewer"].exists { viewer = root["page"]["viewer"] }
        let user = viewer["data"]
        context.viewerID = nonEmpty(viewer["id"].string) ?? nonEmpty(user["id"].string) ?? nonEmpty(user["pk"].string)
        context.username = nonEmpty(user["username"].string)
        context.fullName = nonEmpty(user["full_name"].string)
        context.profilePictureURL = user["profile_pic_url_hd"].url ?? user["profile_pic_url"].url

        let current = block("CurrentUserInitialData")
        let accountID = nonEmpty(current["ACCOUNT_ID"].string).flatMap { $0 == "0" ? nil : $0 }
        context.actorID = nonEmpty(user["fbid"].string) ?? accountID ?? context.viewerID
        context.userParam = nonEmpty(current["USER_ID"].string) ?? "0"

        context.dtsg = nonEmpty(root["page"]["dtsg"].string)
            ?? nonEmpty(block("DTSGInitialData")["token"].string)
            ?? nonEmpty(block("DTSGInitData")["token"].string)
        context.lsd = nonEmpty(root["page"]["lsd"].string) ?? nonEmpty(block("LSD")["token"].string)
        context.clientRevision = nonEmpty(block("SiteData")["client_revision"].string)
            ?? nonEmpty(block("InstagramWebPushInfo")["rollout_hash"].string)
        context.collectionsDocID = nonEmpty(root["page"]["docID"].string)
        return context
    }
}

// MARK: - Session

public enum SessionState: Sendable, Equatable {
    /// Still working out whether a saved session exists.
    case checking
    case signedOut
    case signedIn(userID: String)
}

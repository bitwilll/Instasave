import XCTest
@testable import SaveboxCore

final class ParsingTests: XCTestCase {
    func testParsesImageVideoAndCarousel() throws {
        let body = """
        {"items":[
          {"media":{"pk":"3982613260166763064","id":"3982613260166763064_7","code":"ABC","taken_at":1767225600,"media_type":1,
            "user":{"pk":"7","username":"lumen","full_name":"Lumen"},"caption":{"text":"Hello ☀️"},
            "image_versions2":{"candidates":[{"url":"https://cdn/x_big.jpg","width":1080,"height":1350},{"url":"https://cdn/x_small.jpg","width":150,"height":150}]},
            "saved_collection_ids":["17890000000000001"]}},
          {"media":{"pk":3982613260166763065,"code":"REEL","media_type":2,"product_type":"clips","user":{"username":"clipper"},"caption":null,
            "image_versions2":{"candidates":[{"url":"https://cdn/r.jpg"}]},
            "video_versions":[{"type":101,"url":"https://cdn/r_hi.mp4"},{"type":102,"url":"https://cdn/r_lo.mp4","width":240,"height":426}]}},
          {"media":{"pk":"9","code":"CAR","media_type":8,"user":{"username":"c"},
            "carousel_media":[
              {"pk":"91","image_versions2":{"candidates":[{"url":"https://cdn/c1.jpg","width":1080,"height":1080}]}},
              {"pk":"92","video_versions":[{"url":"https://cdn/c2.mp4","width":720,"height":1280}],"image_versions2":{"candidates":[{"url":"https://cdn/c2.jpg"}]}}]}},
          {"media":{"pk":"10","media_type":1,"user":{"username":"nothing"}}}
        ],"more_available":true,"next_max_id":"QVFE+/x==","status":"ok"}
        """
        let json = try InstagramAPI.interpret(TransportResponse(status: 200, body: Data(body.utf8)))
        let posts = json["items"].array.compactMap { MediaParser.post(from: $0["media"]) }
        XCTAssertEqual(posts.count, 3, "the item without media is skipped")

        let image = posts[0]
        XCTAssertEqual(image.id, "3982613260166763064")
        XCTAssertEqual(image.assets.first?.url.absoluteString, "https://cdn/x_big.jpg")
        XCTAssertEqual(image.caption, "Hello ☀️")
        XCTAssertEqual(image.savedCollectionIDs, ["17890000000000001"])
        XCTAssertEqual(image.permalink?.absoluteString, "https://www.instagram.com/p/ABC/")

        let reel = posts[1]
        XCTAssertEqual(reel.id, "3982613260166763065", "a numeric id above 2^53 survives exactly")
        XCTAssertEqual(reel.assets.first?.kind, .video)
        XCTAssertEqual(reel.assets.first?.url.absoluteString, "https://cdn/r_lo.mp4", "with dimensions known, the larger video wins")
        XCTAssertNil(reel.caption)
        XCTAssertEqual(reel.permalink?.absoluteString, "https://www.instagram.com/reel/REEL/")

        let carousel = posts[2]
        XCTAssertEqual(carousel.assets.map(\.kind), [.image, .video])
        XCTAssertEqual(carousel.assets.map(\.index), [1, 2])
        XCTAssertEqual(InstagramAPI.nextCursor(json, previous: nil), "QVFE+/x==")
    }

    func testErrorMapping() {
        func error(_ status: Int, _ body: String, redirected: Bool = false, url: String? = nil) -> InstagramError? {
            do {
                _ = try InstagramAPI.interpret(TransportResponse(status: status, body: Data(body.utf8), redirected: redirected, finalURL: url))
                return nil
            } catch {
                return error as? InstagramError
            }
        }
        XCTAssertEqual(error(200, "<html>login</html>", redirected: true, url: "https://www.instagram.com/accounts/login/?next=x"), .notLoggedIn)
        XCTAssertEqual(error(200, "<html></html>", redirected: true, url: "https://www.instagram.com/challenge/abc/"), .challengeRequired)
        XCTAssertEqual(error(401, #"{"message":"Please wait a few minutes before you try again.","require_login":true,"status":"fail"}"#),
                       .rateLimited(message: "Please wait a few minutes before you try again."))
        XCTAssertEqual(error(401, #"{"require_login":true,"status":"fail"}"#), .notLoggedIn)
        XCTAssertEqual(error(429, ""), .rateLimited(message: nil))
        XCTAssertEqual(error(400, #"{"message":"challenge_required","status":"fail"}"#), .challengeRequired)
        XCTAssertEqual(error(400, #"{"message":"Media not found or unavailable","status":"fail"}"#), .notFound)
        XCTAssertEqual(error(404, "<!DOCTYPE html><html></html>"), .notFound)
        XCTAssertEqual(error(200, #"for (;;);{"error":1357001,"errorSummary":"Please log in to continue."}"#), .notLoggedIn)
        if case .server = error(200, #"for (;;);{"error":1357004,"errorSummary":"Sorry, something went wrong"}"#) {} else { XCTFail("stale token") }
        if case .unexpectedResponse = error(200, "<!DOCTYPE html><html></html>") {} else { XCTFail("html") }
        if case .unexpectedResponse = error(200, "", redirected: true, url: "https://www.instagram.com/") {} else { XCTFail("home") }
        XCTAssertNil(error(200, #"for (;;);{"data":{"viewer":null}}"#))
    }

    func testPageContext() {
        let viewer = #"{"id":"4242","data":{"id":"4242","username":"mock.saver","full_name":"Mock","fbid":"17841400000004242"}}"#
        let payload: [String: Any] = [
            "href": "https://www.instagram.com/",
            "blocks": [
                "PolarisViewer": viewer,
                "DTSGInitialData": #"{"token":"NAf+token"}"#,
                "LSD": #"{"token":"lsd1"}"#,
                "CurrentUserInitialData": #"{"ACCOUNT_ID":"17841400000004242","USER_ID":"0"}"#,
                "SiteData": #"{"client_revision":1058777364}"#,
            ],
            "page": [:],
        ]
        let context = PageContext.parse(json(payload))
        XCTAssertEqual(context.viewerID, "4242")
        XCTAssertEqual(context.username, "mock.saver")
        XCTAssertEqual(context.actorID, "17841400000004242")
        XCTAssertEqual(context.userParam, "0")
        XCTAssertEqual(context.dtsg, "NAf+token")
        XCTAssertEqual(context.lsd, "lsd1")
        XCTAssertEqual(context.clientRevision, "1058777364")
        XCTAssertTrue(context.isSignedIn)

        let loggedOut = PageContext.parse(json(["href": "https://www.instagram.com/accounts/login/", "blocks": ["PolarisViewer": #"{"id":null,"data":null}"#, "DTSGInitData": #"{"token":""}"#]]))
        XCTAssertFalse(loggedOut.isSignedIn)
        XCTAssertNil(loggedOut.dtsg, "an empty token counts as missing")
    }

    func testRequestEncoding() {
        let request = TransportRequest(path: "/api/v1/feed/saved/posts/", query: [URLQueryItem(name: "max_id", value: "QVFE+/x==")])
        XCTAssertEqual(request.relativeURL, "/api/v1/feed/saved/posts/?max_id=QVFE%2B%2Fx%3D%3D")
        XCTAssertEqual(InstagramAPI.jazoest("ab"), "2195")
    }

    func testNaming() {
        XCTAssertEqual(LibraryNaming.sanitized("Travel / 2026", fallback: "x"), "Travel - 2026")
        XCTAssertEqual(LibraryNaming.sanitized("Design: Ideas", fallback: "x"), "Design- Ideas")
        XCTAssertEqual(LibraryNaming.sanitized("..hidden", fallback: "x"), "hidden")
        XCTAssertEqual(LibraryNaming.sanitized("  ", fallback: "fallback"), "fallback")
        XCTAssertEqual(LibraryNaming.unique("Recipes", taken: ["recipes", "recipes (2)"]), "Recipes (3)")
        let post = makePost(1, assets: 2).post
        XCTAssertEqual(LibraryNaming.baseName(post: post, asset: post.assets[1]), "author1_code1_2")
        let url = URL(string: "https://cdn/x.heic?x=1")!
        XCTAssertEqual(LibraryNaming.fileExtension(contentType: "image/jpeg; charset=binary", url: url, kind: .image), "jpg")
        XCTAssertEqual(LibraryNaming.fileExtension(contentType: nil, url: url, kind: .image), "heic")
        XCTAssertEqual(LibraryNaming.fileExtension(contentType: "application/octet-stream", url: URL(string: "https://cdn/v")!, kind: .video), "mp4")
    }
}

final class CollectionListingTests: XCTestCase {
    func testGraphQLListingPagesAndSkipsAudio() async throws {
        let transport = ScriptedTransport { request in
            XCTAssertEqual(request.method, .post)
            let form = Dictionary(uniqueKeysWithValues: request.form.map { ($0.name, $0.value ?? "") })
            XCTAssertEqual(form["fb_dtsg"], "DT+SG")
            XCTAssertEqual(form["doc_id"], InstagramAPI.collectionsDocID)
            XCTAssertEqual(request.headers["X-FB-Friendly-Name"], InstagramAPI.collectionsQueryName)
            let variables = try! JSONSerialization.jsonObject(with: Data(form["variables"]!.utf8)) as! [String: Any]
            let after = variables["after"] as? String
            let nodes: [[String: Any]] = after == nil
                ? [["__typename": "XDTAudioAutoCollection", "collection_id": "AUDIO_AUTO_COLLECTION", "collection_name": "Audio"],
                   ["__typename": "MediaCollection", "collection_id": "11", "collection_name": "Recipes", "collection_media_count": 4]]
                : [["__typename": "IGAllMediaAutoCollection", "collection_id": "ALL_MEDIA_AUTO_COLLECTION", "collection_name": "All posts", "collection_media_count": 9],
                   ["__typename": "MediaCollection", "collection_id": 12, "collection_name": "  "]]
            let body: [String: Any] = ["data": ["viewer": ["collections_unified_with_auto_collections": [
                "edges": nodes.map { ["node": $0] },
                "page_info": ["end_cursor": after == nil ? "c1" as Any : NSNull(), "has_next_page": after == nil],
            ]]]]
            return TransportResponse(status: 200, body: Data("for (;;);".utf8) + json(body))
        }
        let api = InstagramAPI(transport: transport, pacing: .none, sleeper: InstantSleeper())
        let list = try await api.collections()
        XCTAssertTrue(list.isComplete)
        XCTAssertEqual(list.collections.map(\.id), ["ALL_MEDIA_AUTO_COLLECTION", "11", "12"])
        XCTAssertEqual(list.collections.map(\.name), ["All Posts", "Recipes", "Collection 12"])
        XCTAssertEqual(list.collections[0].mediaCount, 9)
        XCTAssertEqual(transport.requests.count, 2)
    }

    func testFallsBackWhenNoRouteListsCollections() async throws {
        let transport = ScriptedTransport { request in
            if request.path == "/api/graphql" {
                return TransportResponse(status: 200, body: Data(#"for (;;);{"errors":[{"message":"Unknown query"}]}"#.utf8))
            }
            return TransportResponse(status: 404, body: Data("<!DOCTYPE html><html>PolarisErrorRoot</html>".utf8))
        }
        let api = InstagramAPI(transport: transport, pacing: .none, sleeper: InstantSleeper())
        let list = try await api.collections()
        XCTAssertFalse(list.isComplete)
        XCTAssertEqual(list.collections.map(\.id), [RemoteCollection.allPostsID])
        XCTAssertEqual(transport.requests.map(\.path), ["/api/graphql", "/api/v1/collections/list/"])
    }

    func testAccountComesFromThePage() async throws {
        let transport = ScriptedTransport { _ in
            XCTFail("no API call is needed")
            return TransportResponse(status: 500, body: Data())
        }
        let api = InstagramAPI(transport: transport, pacing: .none, sleeper: InstantSleeper())
        let account = try await api.account(userID: "42")
        XCTAssertEqual(account.username, "tester")
    }

    func testSessionProblemsStopTheCollectionListing() async {
        let transport = ScriptedTransport { _ in
            TransportResponse(status: 200, body: Data(), redirected: true, finalURL: "https://www.instagram.com/challenge/x/")
        }
        let api = InstagramAPI(transport: transport, pacing: .none, sleeper: InstantSleeper())
        do {
            _ = try await api.collections()
            XCTFail("expected a challenge")
        } catch {
            XCTAssertEqual(error as? InstagramError, .challengeRequired)
        }
    }
}

import Chatmail
import Foundation
import Testing

@testable import Digues

struct MessageLinksTests {
    @Test func cleansTrackingOnlyOnMatchingHostsAndPreservesEscaping() {
        let text = "👀 https://youtu.be/abc?si=x&t=90#video and https://example.org/a?si=x&utm_source=y&q=a%2Bb."
        #expect(PastedLinkCleaner.clean(text) == "👀 https://youtu.be/abc?t=90#video and https://example.org/a?si=x&q=a%2Bb.")
    }

    @MainActor
    @Test(arguments: [
        (12, false, true, "https://youtu.be/abc?t=90"), (1, false, true, nil), (12, true, true, nil), (12, false, false, nil),
    ])
    func cleansOnlyReceivedMessagesWhenOn(from: Int, info: Bool, enabled: Bool, shown: String?) throws {
        let json = """
            {"id":7,"chatId":10,"fromId":\(from),"text":"https://youtu.be/abc?si=x&t=90","state":10,"timestamp":0,
             "sortTimestamp":0,"receivedTimestamp":0,
             "sender":{"id":\(from),"displayName":"Laia","address":"laia@example.org","color":"#876492"},
             "viewType":"Text","dimensionsWidth":0,"dimensionsHeight":0,"isInfo":\(info),"systemMessageType":"Unknown"}
            """
        let message = try JSONDecoder().decode(ChatMessage.self, from: Data(json.utf8))
        #expect(PastedLinkCleaner.cleanedReceived(message, enabled: enabled) == shown)
    }

    @Test(arguments: [
        ("Watch https://youtu.be/abc?si=x&t=90 now", ["?si=x"]),
        ("https://example.org/a?utm_source=y&q=1&utm_medium=z#top", ["?utm_source=y", "&utm_medium=z"]),
        ("https://www.google.com/url?q=https%3A%2F%2Fa.org%2F", ["https://www.google.com/url?q=https%3A%2F%2Fa.org%2F"]),
        ("https://example.org/a?q=1", []),
        ("`https://youtu.be/a?si=x` and https://youtu.be/b?si=y", ["?si=y"]),
        ("```\nhttps://youtu.be/a?si=x\n```", []),
    ])
    func marksWhatCleaningRemoves(text: String, removed: [String]) {
        #expect(PastedLinkCleaner.removedRanges(in: text).map { String(text[$0]) } == removed)
    }

    @Test func customListAddsToBuiltinsAndHonorsExceptions() throws {
        let filter = try #require(
            TrackingFilter(
                """
                $removeparam=campaign
                ||example.org^$removeparam=/^ref_/
                @@||example.org/keep^$removeparam=campaign
                """))
        let text = "https://example.org/keep?campaign=7&ref_id=1&utm_source=x#top"
        #expect(PastedLinkCleaner.clean(text, filter: filter) == "https://example.org/keep?campaign=7#top")
        #expect(
            PastedLinkCleaner.clean("https://else.test/?campaign=7&ref_id=1", filter: filter) == "https://else.test/?ref_id=1")
        let teatsy =
            "https://teatsy.com/products/vortex-kit\u{2014}heat-resistant-glass-handled-teapot-with-rotating-strainer-travel-set?utm_source=fb&utm_medium=paid_social&utm_campaign=120241310391060169&utm_content=120254210706200169&new=1&utm_term=120241310391080169"
        #expect(
            PastedLinkCleaner.clean(teatsy, filter: filter)
                == "https://teatsy.com/products/vortex-kit\u{2014}heat-resistant-glass-handled-teapot-with-rotating-strainer-travel-set?new=1"
        )
        #expect(TrackingFilter("! empty list") == nil)
    }

    @MainActor
    @Test(arguments: ["https://192.168.1.1/list.txt", "https://router.local/list.txt", "https://localhost/list.txt"])
    func customListRefusesPrivateHosts(_ link: String) async throws {
        let suite = "MessageLinksTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TrackingFilterStore(defaults: defaults, sharedFileURL: nil)
        await #expect(throws: URLError(.badURL)) { try await store.apply(link, model: AppModel()) }
        #expect(store.address.isEmpty)
    }

    @Test func sharedLinksCleanAndCollapseDuplicatePageURLs() throws {
        let canonical = "https://es.hoooyi.com/products/multicolor-long-pile-faux-fur-longline-coat"
        let tracked =
            "https://es.hoooyi.com/products/multicolor-long-pile-faux-fur-longline-coat?utm_content=Facebook_UA&utm_source=facebook&variant=51649809154287&utm_medium=carol&fbclid=PAdGRleAWftPx&utm_id=123&utm_term=456&utm_campaign=789&shpxid=588bec84-ba03-4156-9f04-95bb0138609a"
        let cleaned = PastedLinkCleaner.prepareShared([canonical, tracked], clean: true)
        #expect(cleaned == ["https://es.hoooyi.com/products/multicolor-long-pile-faux-fur-longline-coat?variant=51649809154287"])

        // Even when cleaning is off, sharing the same page twice collapses into the version with query parameters.
        let uncleaned = PastedLinkCleaner.prepareShared([canonical, tracked], clean: false)
        #expect(uncleaned == [tracked])

        // Multi-line text with title + URL is kept intact, and invite fragments survive.
        let titled = "Check this out\nhttps://example.org/item?utm_source=fb&id=4"
        let invite = "https://i.delta.chat/#AABBCCDD&a=alice%40example.org&i=123"
        #expect(
            PastedLinkCleaner.prepareShared([titled, invite], clean: true)
                == ["Check this out\nhttps://example.org/item?id=4", invite])
    }

    @Test func sharedTrackingFilterRoundTripsThroughAppGroupFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "digues-filter-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try #require(TrackingFilter.sharedFileURL(in: dir))
        await TrackingFilter.writeShared("$removeparam=campaign_id\n", to: file)
        let loaded = try #require(await TrackingFilter.load(from: file))
        #expect(
            PastedLinkCleaner.clean("https://example.org/p?campaign_id=9&variant=2", filter: loaded)
                == "https://example.org/p?variant=2")
        await TrackingFilter.writeShared(nil, to: file)
        #expect(await TrackingFilter.load(from: file) == nil)
    }

    @Test(arguments: [
        (
            "https://www.google.com/url?rct=j&sa=t&url=https://www.youtube.com/watch%3Fv%3DuUbNjqCuC5g&ct=ga&usg=AOv",
            "https://www.youtube.com/watch?v=uUbNjqCuC5g"
        ),
        (
            "a https://www.google.co.uk/url?q=https%3A%2F%2Fexample.org%2Fa%3Fb%3D1%26utm_source%3Dx&sa=D b",
            "a https://example.org/a?b=1 b"
        ),
        (
            "https://l.facebook.com/l.php?u=https%3A%2F%2Fwww.google.es%2Furl%3Fq%3Dhttps%253A%252F%252Fexample.org%252F&h=AT",
            "https://example.org/"
        ),
        (
            "https://www.google.com/url?sa=t&q=&esrc=s&url=https%3A%2F%2Fexample.org%2F&usg=x",
            "https://example.org/"
        ),
        ("https://www.google.com/url?q=https%3A%2F%2Fexample.org%2Fpage&sa=D#section", "https://example.org/page#section"),
        ("https://steamcommunity.com/linkfilter/?u=https%3A%2F%2Fexample.org%2F", "https://example.org/"),
    ])
    func unwrapsKnownRedirectors(pasted: String, expected: String) {
        #expect(PastedLinkCleaner.clean(pasted) == expected)
    }

    @Test(arguments: [
        "https://www.google.com/url?q=javascript%3Aalert(1)", "https://www.google.com/url?q=data%3Atext%2Fhtml%2Chi",
        "https://www.google.com/url?sa=t", "https://www.google.com/url?q=https%3A%2F%2Fa.org%2F%ZZ",
        "https://www.google.com/url?q=https%3A%2F%2Fa.org%2Fa%20b", "https://www.google.com/search?q=https://a.org/",
        "https://google.com.evil.org/url?q=https://a.org/", "https://example.org/login?url=https://a.org/",
        "https://www.google.com@evil.org/url?q=https://a.org/", "https://www.google.com/url?q=https%3A%2F%2Fa.org%2Fa%29b",
        "https://www.google.com/url?q=https%3A%2F%2Fevil.com%5C%40google.com%2F", "https://www.google.com/url?q=https://:80/",
        "https://www.google.com/url?q=https%3A%2F%2Fa.org%2F%25ZZ", "https://google.co.com/url?q=https://a.org/",
    ])
    func leavesOtherLinksWrapped(pasted: String) {
        #expect(PastedLinkCleaner.clean(pasted) == pasted)
    }

    @Test(arguments: [
        ("See https://www.instagram.com/reel/ExampleReel/?gwpx=c2hhcmU= ", "See https://www.instagram.com/reel/ExampleReel/ "),
        (
            "https://m.instagram.com/p/Cxyz/?img_index=2&IGSI=x&stkn=y&avpt=z&mode=grid#comments",
            "https://m.instagram.com/p/Cxyz/?img_index=2&mode=grid#comments"
        ),
        ("https://instagram.com.example.org/?gwpx=1&stkn=2", "https://instagram.com.example.org/?gwpx=1&stkn=2"),
        ("https://www.threads.com/@user/post/abc?stkn=x&xmt=y&hl=en", "https://www.threads.com/@user/post/abc?hl=en"),
        ("https://twitter.com/user/status/123?ref_src=twsrc%5Etfw&cxt=abc", "https://twitter.com/user/status/123"),
        (
            "https://www.facebook.com/story.php?story_fbid=1&id=2&mibextid=Nif5oz&xmt=abc",
            "https://www.facebook.com/story.php?story_fbid=1&id=2"
        ),
        (
            "https://www.reddit.com/r/x/comments/abc/foo/?share_id=xyz&context=3&ref_campaign=abc",
            "https://www.reddit.com/r/x/comments/abc/foo/?context=3"
        ),
        ("https://youtu.be/abc?is=xyz&t=42&list=PL123", "https://youtu.be/abc?t=42&list=PL123"),
        ("https://open.spotify.com/episode/abc?dlsi=xyz&sp_cid=123&t=42", "https://open.spotify.com/episode/abc?t=42"),
        (
            "https://music.apple.com/us/album/album/123?i=456&itscg=30&itsct=music_box",
            "https://music.apple.com/us/album/album/123?i=456"
        ),
        ("https://www.netflix.com/watch/123?trackId=456&tctx=1", "https://www.netflix.com/watch/123"),
        ("https://www.imdb.com/title/tt123/?ref_=fn_al_tt_1", "https://www.imdb.com/title/tt123/"),
        (
            "https://www.nytimes.com/2026/12/11/example.html?smid=url-share&unlocked_article_code=abc",
            "https://www.nytimes.com/2026/12/11/example.html?unlocked_article_code=abc"
        ),
        (
            "https://github.com/o/r/pull/1?reference_location=repo&diff=split#files",
            "https://github.com/o/r/pull/1?diff=split#files"
        ),
        (
            "https://www.bilibili.com/video/BV123/?share_session_id=abc&vd_source=xyz&p=2&t=31",
            "https://www.bilibili.com/video/BV123/?p=2&t=31"
        ),
    ])
    func dropsSiteShareTokensAndKeepsContentKeys(pasted: String, expected: String) {
        #expect(PastedLinkCleaner.clean(pasted) == expected)
    }

    @Test func firstWebURLSkipsMailAndPhone() {
        let text =
            "Mail me at a@example.org or call +44 7700 900123, then see https://example.org/x?y=1 and http://second.example.net"
        #expect(MessageLinks.firstWebURL(in: text)?.absoluteString == "https://example.org/x?y=1")
        let schemes = MessageLinks.matches(in: text).map { $0.url.scheme }
        #expect(schemes.contains("mailto"))
        #expect(schemes.contains("tel"))
        #expect(MessageLinks.firstWebURL(in: "no links here") == nil)
    }

    @Test(arguments: [("/open @rvalles:matrix.org", true), ("  /help", true), ("see matrix.org/x", false), ("", false)])
    func botCommandsStartWithASlash(text: String, isCommand: Bool) {
        #expect(MessageLinks.isBotCommand(text) == isCommand)
    }

    @Test func onlyWebMailAndPhoneLinksLeaveTheApp() {
        for allowed in ["https://example.org", "HTTP://example.org", "mailto:a@example.org", "tel:+447700900123"] {
            #expect(MessageLinks.isAllowedExternal(URL(string: allowed)!), "\(allowed)")
        }
        for blocked in ["javascript:alert(1)", "file:///etc/hosts", "sms:123", "otherapp://x", "data:text/plain,hi"] {
            #expect(!MessageLinks.isAllowedExternal(URL(string: blocked)!), "\(blocked)")
        }
    }

    @Test func bareDomainBecomesWebLink() {
        #expect(MessageLinks.firstWebURL(in: "visit example.com today")?.host() == "example.com")
    }

    @Test(arguments: [
        ("Fem mulassa.cat.", "https://mulassa.cat"), ("see delta.chat/en/help, ok", "https://delta.chat/en/help"),
        ("ondori.dev", "https://ondori.dev"), ("x.eus i y.es", "https://x.eus"),
    ])
    func bareDomainsWithOtherTLDsBecomeWebLinks(text: String, url: String) {
        #expect(MessageLinks.webURLs(in: text).first?.absoluteString == url)
    }

    @Test(arguments: ["file.txt", "main.py", "v1.2", "e.g. this", "a@b.cat", "hola.que tal"])
    func fileNamesAndAddressesStayPlainText(text: String) {
        #expect(MessageLinks.webURLs(in: text).isEmpty)
    }

    @Test func cacheKeyIsStablePerURL() throws {
        let a = try #require(URL(string: "https://example.org/a"))
        let b = try #require(URL(string: "https://example.org/b"))
        #expect(LinkPreviewStore.key(for: a) == LinkPreviewStore.key(for: a))
        #expect(LinkPreviewStore.key(for: a) != LinkPreviewStore.key(for: b))
        #expect(LinkPreviewStore.key(for: a).count == 64)
    }

    @MainActor @Test func rowLayoutCleansReceivedLinksAndQuotesWhenEnabled() throws {
        let incoming = try ChatHistoryFixture.message(
            51, text: "Check https://example.org/p?utm_source=x&keep=1 and `https://example.org/code?utm_source=x`",
            fields: [
                "fromId": 10,
                "quote": ["kind": "WithMessage", "text": "See https://youtu.be/abc?si=track&t=5", "messageId": 50],
            ])
        let outgoing = try ChatHistoryFixture.message(
            52, text: "Check https://example.org/p?utm_source=x&keep=1", fields: ["fromId": 1])
        let itemIn = HistoryItem.message(
            incoming, position: .standalone, showsName: false, showsAvatar: false, groupColumn: false, key: 51)
        let itemOut = HistoryItem.message(
            outgoing, position: .standalone, showsName: false, showsAvatar: false, groupColumn: false, key: 52)
        var options = ChatRowOptions()
        options.cleanReceivedLinks = true

        let cleanedIn = ChatRowLayout(entry: .item(itemIn), width: 360, style: ChatRowStyle(), options: options)
        #expect(cleanedIn.bodyText == "Check https://example.org/p?keep=1 and https://example.org/code?utm_source=x")
        #expect(cleanedIn.parts.map(\.layout.text.string).contains("See https://youtu.be/abc?t=5"))

        let unchangedOut = ChatRowLayout(entry: .item(itemOut), width: 360, style: ChatRowStyle(), options: options)
        #expect(unchangedOut.bodyText == "Check https://example.org/p?utm_source=x&keep=1")
    }
}

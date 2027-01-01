import AppKit
import Foundation
import ImageIO
import Testing

@testable import Digues

struct HtmlCardModelTests {
    @Test func resolvesHtmlV1ManifestAndToleratesNonNumericAspectRatioOnOtherTypes() throws {
        let valid = try #require(
            WebxdcNativeManifest.parse(Data(#"{"schema":1,"type":"html","version":1,"aspectRatio":1.5}"#.utf8))
        )
        #expect(WebxdcNativeType.resolve(valid) == .htmlV1(aspectRatio: 1.5))

        let missingRatio = try #require(
            WebxdcNativeManifest.parse(Data(#"{"schema":1,"type":"html","version":1}"#.utf8))
        )
        #expect(WebxdcNativeType.resolve(missingRatio) == nil)

        let tooSmall = try #require(
            WebxdcNativeManifest.parse(Data(#"{"schema":1,"type":"html","version":1,"aspectRatio":0.4}"#.utf8))
        )
        #expect(WebxdcNativeType.resolve(tooSmall) == nil)

        let tooLarge = try #require(
            WebxdcNativeManifest.parse(Data(#"{"schema":1,"type":"html","version":1,"aspectRatio":3.1}"#.utf8))
        )
        #expect(WebxdcNativeType.resolve(tooLarge) == nil)

        // Forward compatibility: non-numeric `aspectRatio` on another type must not reject the manifest.
        let otherType = try #require(
            WebxdcNativeManifest.parse(Data(#"{"schema":1,"type":"ask","version":1,"aspectRatio":"16:9"}"#.utf8))
        )
        #expect(WebxdcNativeType.resolve(otherType) == .askV1)
    }

    @Test func htmlV1TrustFailsClosedWithoutAcceptedChat() {
        let defaultContext = WebxdcNativeTrust.Context(isOutgoing: false, isOneToOneChat: true, isPeerBot: true)
        #expect(!WebxdcNativeTrust.allows(.htmlV1(aspectRatio: 1.5), in: defaultContext))

        let contactRequest = WebxdcNativeTrust.Context(
            isOutgoing: false, isOneToOneChat: true, isPeerBot: false, isAcceptedChat: false)
        #expect(!WebxdcNativeTrust.allows(.htmlV1(aspectRatio: 1.5), in: contactRequest))

        let acceptedGroup = WebxdcNativeTrust.Context(
            isOutgoing: false, isOneToOneChat: false, isPeerBot: false, isAcceptedChat: true)
        #expect(WebxdcNativeTrust.allows(.htmlV1(aspectRatio: 1.5), in: acceptedGroup))
    }

    @Test(arguments: [
        "", "/card.html", "card.html/", "../card.html", "a/../b.png", "./card.html",
        "a\\b.png", "a%2fb.png", "a%5Cb.png", "a//b.png", "bad\0name.html",
    ])
    func rejectsUnsafeArchivePaths(_ path: String) {
        #expect(!HtmlCardModel.isValidArchivePath(path))
    }

    @Test func validatesArchiveAndRejectsMissingCardOrOversizedImages() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("html-card-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let smallPng = makeSolidPNG(width: 8, height: 8)
        let validZip = StickerPackInstallTests.zip([
            StickerPackInstallTests.File(
                name: "native.json", data: Data(#"{"schema":1,"type":"html","version":1,"aspectRatio":1.5}"#.utf8)),
            StickerPackInstallTests.File(name: "card.html", data: Data("<h1>Hello</h1><img src='ok.png'>".utf8)),
            StickerPackInstallTests.File(name: "ok.png", data: smallPng),
        ])
        let validURL = dir.appendingPathComponent("valid.xdc")
        try validZip.write(to: validURL)
        let loaded = try #require(HtmlCardModel.loadPackage(fromFile: validURL.path, aspectRatio: 1.5))
        #expect(loaded.spokenText == "Hello")

        // Missing card.html must fail validation.
        let missingZip = StickerPackInstallTests.zip([
            StickerPackInstallTests.File(
                name: "native.json", data: Data(#"{"schema":1,"type":"html","version":1,"aspectRatio":1.5}"#.utf8)),
            StickerPackInstallTests.File(name: "index.html", data: Data("<h1>No card</h1>".utf8)),
        ])
        let missingURL = dir.appendingPathComponent("missing.xdc")
        try missingZip.write(to: missingURL)
        #expect(HtmlCardModel.loadPackage(fromFile: missingURL.path, aspectRatio: 1.5) == nil)

        // Raster image exceeding 2,048 px per side must fail validation.
        let hugePng = makeSolidPNG(width: 2_049, height: 2)
        let hugeZip = StickerPackInstallTests.zip([
            StickerPackInstallTests.File(name: "card.html", data: Data("<img src='huge.png'>".utf8)),
            StickerPackInstallTests.File(name: "huge.png", data: hugePng),
        ])
        let hugeURL = dir.appendingPathComponent("huge.xdc")
        try hugeZip.write(to: hugeURL)
        #expect(HtmlCardModel.loadPackage(fromFile: hugeURL.path, aspectRatio: 1.5) == nil)

        // Inline data:image exceeding 2,048 px must also fail validation.
        let inlineHtml = "<img src=\"data:image/png;base64,\(hugePng.base64EncodedString())\">"
        let inlineZip = StickerPackInstallTests.zip([
            StickerPackInstallTests.File(name: "card.html", data: Data(inlineHtml.utf8))
        ])
        let inlineURL = dir.appendingPathComponent("inline.xdc")
        try inlineZip.write(to: inlineURL)
        #expect(HtmlCardModel.loadPackage(fromFile: inlineURL.path, aspectRatio: 1.5) == nil)

        // Disguised non-image extension holding an oversized PNG must fail validation.
        let disguisedZip = StickerPackInstallTests.zip([
            StickerPackInstallTests.File(name: "card.html", data: Data("<img src='blob.bin'>".utf8)),
            StickerPackInstallTests.File(name: "blob.bin", data: hugePng),
        ])
        let disguisedURL = dir.appendingPathComponent("disguised.xdc")
        try disguisedZip.write(to: disguisedURL)
        #expect(HtmlCardModel.loadPackage(fromFile: disguisedURL.path, aspectRatio: 1.5) == nil)

        // Packaged stylesheet embedding an oversized data:image must fail validation.
        let css = ".bg { background-image: url(data:image/png;charset=utf-8;base64,\(hugePng.base64EncodedString())); }"
        let cssZip = StickerPackInstallTests.zip([
            StickerPackInstallTests.File(name: "card.html", data: Data("<link rel='stylesheet' href='s.css'>".utf8)),
            StickerPackInstallTests.File(name: "s.css", data: Data(css.utf8)),
        ])
        let cssURL = dir.appendingPathComponent("css.xdc")
        try cssZip.write(to: cssURL)
        #expect(HtmlCardModel.loadPackage(fromFile: cssURL.path, aspectRatio: 1.5) == nil)
    }

    @Test func extractsSpokenTextMatchingConformanceFixturesAndEdgeCases() {
        let fixture1 =
            "<!doctype html><html><head><title>Ignored head title</title><style>.x{color:red}</style></head>"
            + "<body><h1>Invoice #42</h1><p>Total: <strong>12.50 EUR</strong></p><p hidden>Secret hidden</p>"
            + "<div aria-hidden=\"true\">Decorative badge</div><span style=\"color:red; display: none\">CSS hidden</span>"
            + "<script>alert(1)</script><img src=\"logo.png\" alt=\"Acme Corp\">"
            + "<svg><title>Monthly trend up 14%</title><text>SVG axis noise</text></svg>"
            + "<noscript>No JS</noscript></body></html>"
        #expect(
            HtmlCardModel.extractSpokenText(from: fixture1)
                == "Invoice #42\nTotal: 12.50 EUR\nAcme Corp\nMonthly trend up 14%"
        )

        let fixture2 = "<article><p>A &amp; B \u{202E}&lt;ok&gt;</p><p>Line 2</p></article>"
        #expect(HtmlCardModel.extractSpokenText(from: fixture2) == "A & B <ok>\nLine 2")

        // Tabs and vertical whitespace must collapse to a single space instead of joining words.
        #expect(HtmlCardModel.extractSpokenText(from: "<p>Hello\t\tWorld\u{000C}2026</p>") == "Hello World 2026")

        // Unclosed HTML comments must terminate linearly without catastrophic backtracking.
        let unclosed = "<p>Visible</p>" + String(repeating: "<!--", count: 4_000)
        #expect(HtmlCardModel.extractSpokenText(from: unclosed) == "Visible")

        // Null numeric entity stays literal for parity with webxdc-native/src/html.ts.
        #expect(HtmlCardModel.extractSpokenText(from: "<p>&#0;ok</p>") == "&#0;ok")

        // Spoken text is capped at 2,000 Unicode scalar values.
        let longText = "<p>" + String(repeating: "a", count: 2_500) + "</p>"
        #expect(HtmlCardModel.extractSpokenText(from: longText).unicodeScalars.count == HtmlCardModel.maxSpokenCodePoints)
    }

    @MainActor @Test func webxdcNativeStoreFallsBackToUnsupportedForInvalidHtmlArchive() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("html-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let invalidZip = StickerPackInstallTests.zip([
            StickerPackInstallTests.File(
                name: "native.json", data: Data(#"{"schema":1,"type":"html","version":1,"aspectRatio":1.5}"#.utf8)),
            StickerPackInstallTests.File(name: "index.html", data: Data("<html></html>".utf8)),
        ])
        let url = dir.appendingPathComponent("invalid.xdc")
        try invalidZip.write(to: url)

        let accountId = 99_771
        defer { WebxdcNativeStore.shared.forget(accountId: accountId) }
        let resolved = await WebxdcNativeStore.shared.load(accountId: accountId, messageId: 1, file: url.path)
        #expect(resolved == nil)
        #expect(WebxdcNativeStore.shared.resolution(accountId: accountId, messageId: 1) == .unsupported)
    }

    private func makeSolidPNG(width: Int, height: Int) -> Data {
        guard
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return Data() }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:]) ?? Data()
    }
}

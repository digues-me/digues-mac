import AppKit
import Chatmail
import Observation
import WebKit

/// Renders and caches static `webxdc-native` `html` v1 cards offscreen using a strict sandboxed `WKWebView`.
@MainActor @Observable final class HtmlCardSnapshotCache {
    static let shared = HtmlCardSnapshotCache()

    struct CacheKey: Hashable, Sendable {
        let accountId: Int
        let messageId: Int
        let isDark: Bool
        let displayScale: Int

        var storageKey: NSString {
            "\(accountId):\(messageId):\(isDark ? 1 : 0):\(displayScale)" as NSString
        }
    }

    enum State {
        case loading
        case ready(NSImage, spokenText: String)
        case failed
    }

    private final class CachedEntry: NSObject {
        let image: NSImage
        let spokenText: String

        init(image: NSImage, spokenText: String) {
            self.image = image
            self.spokenText = spokenText
        }
    }

    private static let maxCacheBytes = 48 * 1024 * 1024
    private static let maxConcurrentRenders = 2
    private static let transientFailureRetryDelay: Duration = .seconds(10)

    @ObservationIgnored private let imageCache: NSCache<NSString, CachedEntry> = {
        let cache = NSCache<NSString, CachedEntry>()
        cache.totalCostLimit = maxCacheBytes
        return cache
    }()
    @ObservationIgnored private var keysByAccount: [Int: Set<CacheKey>] = [:]
    @ObservationIgnored private var generationByAccount: [Int: Int] = [:]
    @ObservationIgnored private var failedAt: [CacheKey: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var inFlightTasks: [CacheKey: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeRenders = 0
    @ObservationIgnored private var renderWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    private(set) var revision = 0

    private init() {}

    func state(for key: CacheKey) -> State? {
        if let entry = imageCache.object(forKey: key.storageKey) {
            return .ready(entry.image, spokenText: entry.spokenText)
        }
        if inFlightTasks[key] != nil {
            return .loading
        }
        if failedAt[key] != nil {
            return .failed
        }
        return nil
    }

    func forget(accountId: Int) {
        generationByAccount[accountId, default: 0] &+= 1
        for (key, task) in inFlightTasks where key.accountId == accountId {
            task.cancel()
            inFlightTasks.removeValue(forKey: key)
        }
        if let keys = keysByAccount.removeValue(forKey: accountId) {
            for key in keys {
                imageCache.removeObject(forKey: key.storageKey)
            }
        }
        failedAt = failedAt.filter { $0.key.accountId != accountId }
        revision += 1
    }

    /// Starts (or awaits an existing) offscreen render owned by the cache so cell teardown never orphans other views.
    func renderIfNeeded(key: CacheKey, file: String, aspectRatio: Double) async {
        if imageCache.object(forKey: key.storageKey) != nil { return }
        if let lastFail = failedAt[key], (ContinuousClock.now - lastFail) < Self.transientFailureRetryDelay {
            return
        }
        if let existing = inFlightTasks[key] {
            await existing.value
            return
        }

        let accountGen = generationByAccount[key.accountId, default: 0]
        failedAt.removeValue(forKey: key)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.inFlightTasks.removeValue(forKey: key)
                self.revision += 1
            }

            guard await self.acquireRenderSlot() else { return }
            defer { self.releaseRenderSlot() }
            guard !Task.isCancelled, self.generationByAccount[key.accountId, default: 0] == accountGen else { return }

            let loaded = await Self.loadPackageOffMain(file: file, aspectRatio: aspectRatio)
            guard !Task.isCancelled, self.generationByAccount[key.accountId, default: 0] == accountGen else { return }

            guard let loaded else {
                self.failedAt[key] = .now
                return
            }

            let viewportWidth = HtmlCardModel.viewportWidthPx
            let viewportHeight = HtmlCardModel.reservedHeight(forWidth: viewportWidth, aspectRatio: aspectRatio)
            let image = await HtmlCardOffscreenRenderer.render(
                files: loaded.files,
                viewportSize: CGSize(width: viewportWidth, height: viewportHeight),
                displayScale: max(1, key.displayScale),
                isDark: key.isDark
            )
            guard !Task.isCancelled, self.generationByAccount[key.accountId, default: 0] == accountGen else { return }

            if let image {
                let cost = max(
                    1, Int(image.size.width * CGFloat(key.displayScale)) * Int(image.size.height * CGFloat(key.displayScale)) * 4)
                self.imageCache.setObject(
                    CachedEntry(image: image, spokenText: loaded.spokenText),
                    forKey: key.storageKey,
                    cost: cost
                )
                self.keysByAccount[key.accountId, default: []].insert(key)
                self.failedAt.removeValue(forKey: key)
            } else {
                self.failedAt[key] = .now
            }
        }
        inFlightTasks[key] = task
        revision += 1
        await task.value
    }

    private func acquireRenderSlot() async -> Bool {
        if Task.isCancelled { return false }
        if activeRenders < Self.maxConcurrentRenders {
            activeRenders += 1
            return true
        }
        let waiterId = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled {
                    cont.resume(returning: false)
                } else {
                    renderWaiters.append((waiterId, cont))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let idx = self.renderWaiters.firstIndex(where: { $0.id == waiterId }) else { return }
                let waiter = self.renderWaiters.remove(at: idx)
                waiter.continuation.resume(returning: false)
            }
        }
    }

    private func releaseRenderSlot() {
        if !renderWaiters.isEmpty {
            let next = renderWaiters.removeFirst()
            next.continuation.resume(returning: true)
        } else {
            activeRenders = max(0, activeRenders - 1)
        }
    }

    private struct LoadedArchive: Sendable {
        let files: [String: Data]
        let spokenText: String
    }

    @concurrent private nonisolated static func loadPackageOffMain(
        file: String, aspectRatio: Double
    ) async -> LoadedArchive? {
        guard let pkg = HtmlCardModel.loadPackage(fromFile: file, aspectRatio: aspectRatio) else { return nil }
        var files: [String: Data] = ["card.html": pkg.cardHtml]
        for name in pkg.archive.entries.keys where name != "card.html" {
            if let data = pkg.archive.read(name, limit: HtmlCardModel.maxTotalUncompressedBytes) {
                files[name] = data
            }
        }
        return LoadedArchive(files: files, spokenText: pkg.spokenText)
    }
}

/// Offscreen one-shot `WKWebView` renderer enforcing `webxdc-native/spec/types/html/v1.md` §1 & §3.
@MainActor private final class HtmlCardOffscreenRenderer: NSObject, WKNavigationDelegate, WKURLSchemeHandler {
    private let files: [String: Data]
    private var initialLoadCompleted = false
    private var loadContinuation: CheckedContinuation<Bool, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var webView: WKWebView?

    private static let cspHeader =
        "default-src 'none'; img-src \(HtmlCardModel.scheme): data:; style-src \(HtmlCardModel.scheme): 'unsafe-inline'; font-src \(HtmlCardModel.scheme): data:; script-src 'none'; object-src 'none'; frame-src 'none'; form-action 'none'; base-uri 'none'; media-src 'none'; connect-src 'none'"

    private static let blockRules = """
        [{"trigger": {"url-filter": ".*"}, "action": {"type": "block"}},
         {"trigger": {"url-filter": "^\(HtmlCardModel.scheme)://card/"}, "action": {"type": "ignore-previous-rules"}},
         {"trigger": {"url-filter": "^data:"}, "action": {"type": "ignore-previous-rules"}}]
        """

    private static var compiledRuleList: WKContentRuleList?

    private init(files: [String: Data]) {
        self.files = files
    }

    private static func contentRuleList() async -> WKContentRuleList? {
        if let compiledRuleList { return compiledRuleList }
        let rules = try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "HtmlCardBlockAllV1",
            encodedContentRuleList: blockRules
        )
        compiledRuleList = rules
        return rules
    }

    static func render(
        files: [String: Data],
        viewportSize: CGSize,
        displayScale: Int,
        isDark: Bool
    ) async -> NSImage? {
        let renderer = HtmlCardOffscreenRenderer(files: files)
        return await renderer.run(viewportSize: viewportSize, displayScale: displayScale, isDark: isDark)
    }

    private func run(viewportSize: CGSize, displayScale: Int, isDark: Bool) async -> NSImage? {
        guard let ruleList = await Self.contentRuleList() else { return nil }
        guard !Task.isCancelled else { return nil }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.userContentController.add(ruleList)
        config.setURLSchemeHandler(self, forURLScheme: HtmlCardModel.scheme)

        let wv = WKWebView(frame: NSRect(origin: .zero, size: viewportSize), configuration: config)
        wv.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        wv.navigationDelegate = self
        self.webView = wv

        // Host in an offscreen ordered-back borderless window so WebKit commits layer trees without taking focus.
        let hostWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: viewportSize.width, height: viewportSize.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        hostWindow.ignoresMouseEvents = true
        hostWindow.alphaValue = 0.01
        hostWindow.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        hostWindow.backgroundColor = isDark ? .windowBackgroundColor : .white
        hostWindow.contentView = wv
        hostWindow.orderBack(nil)

        defer {
            timeoutTask?.cancel()
            timeoutTask = nil
            wv.stopLoading()
            wv.navigationDelegate = nil
            hostWindow.contentView = nil
            hostWindow.close()
            self.webView = nil
        }

        guard let url = URL(string: "\(HtmlCardModel.scheme)://card/card.html") else { return nil }
        let loaded = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                self.loadContinuation = cont
                wv.load(URLRequest(url: url))
                self.timeoutTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    self?.finishLoad(false)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finishLoad(false)
            }
        }
        guard loaded, !Task.isCancelled else { return nil }

        let snapConfig = WKSnapshotConfiguration()
        snapConfig.rect = CGRect(origin: .zero, size: viewportSize)
        snapConfig.snapshotWidth = NSNumber(value: Double(viewportSize.width) * Double(max(1, displayScale)))
        return try? await wv.takeSnapshot(configuration: snapConfig)
    }

    private func finishLoad(_ succeeded: Bool) {
        timeoutTask?.cancel()
        timeoutTask = nil
        if let cont = loadContinuation {
            loadContinuation = nil
            cont.resume(returning: succeeded)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard !initialLoadCompleted,
            navigationAction.targetFrame?.isMainFrame == true,
            navigationAction.request.url?.scheme == HtmlCardModel.scheme,
            navigationAction.request.url?.host == "card",
            navigationAction.request.url?.path == "/card.html"
        else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        initialLoadCompleted = true
        finishLoad(true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        finishLoad(false)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        finishLoad(false)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishLoad(false)
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
            url.scheme == HtmlCardModel.scheme,
            url.host == "card"
        else {
            urlSchemeTask.didFailWithError(URLError(.unsupportedURL))
            return
        }
        let rawPath = String(url.path.dropFirst())
        guard HtmlCardModel.isValidArchivePath(rawPath) else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        guard let bytes = files[rawPath] else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }

        let mime = Self.mimeType(for: rawPath)
        var headers: [String: String] = [
            "Content-Type": mime,
            "Content-Length": String(bytes.count),
            "Cache-Control": "no-store",
        ]
        if rawPath == "card.html" {
            headers["Content-Security-Policy"] = Self.cspHeader
        }
        guard
            let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
        else {
            urlSchemeTask.didFailWithError(URLError(.cannotParseResponse))
            return
        }
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(bytes)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}

    private static func mimeType(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "html", "htm": "text/html; charset=utf-8"
        case "css": "text/css; charset=utf-8"
        case "svg": "image/svg+xml"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "webp": "image/webp"
        case "gif": "image/gif"
        case "woff2": "font/woff2"
        case "woff": "font/woff"
        case "ttf": "font/ttf"
        case "otf": "font/otf"
        default: "application/octet-stream"
        }
    }
}

struct HtmlCardLayout: Equatable {
    let accountId: Int
    let messageId: Int
    let file: String
    let aspectRatio: Double
    let title: String
    let rect: CGRect
    let isDark: Bool
    let secondary: NSColor
}

/// Pure AppKit native inline card for `webxdc-native` `html` v1 static cards.
@MainActor
final class HtmlCardView: NSView {
    override var isFlipped: Bool { true }

    private static let maxCardWidth: CGFloat = 320

    private let imageView = NSImageView()
    private let spinner = NSProgressIndicator()
    private let fallbackLabel = NSTextField(labelWithString: "")
    private var layoutModel: HtmlCardLayout?
    private var renderTask: Task<Void, Never>?
    var onOpen: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true

        imageView.imageScaling = .scaleAxesIndependently
        addSubview(imageView)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        addSubview(spinner)

        fallbackLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        fallbackLabel.alignment = .center
        fallbackLabel.lineBreakMode = .byTruncatingTail
        fallbackLabel.isHidden = true
        addSubview(fallbackLabel)

        let click = NSClickGestureRecognizer(target: self, action: #selector(cardClicked))
        addGestureRecognizer(click)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    override func accessibilityPerformPress() -> Bool {
        onOpen?()
        return true
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if let layoutModel { applyState(layoutModel) }
    }

    func teardown() {
        renderTask?.cancel()
        renderTask = nil
        spinner.stopAnimation(nil)
        imageView.image = nil
        layoutModel = nil
    }

    static func measure(
        accountId: Int,
        messageId: Int,
        file: String,
        aspectRatio: Double,
        title: String,
        at origin: CGPoint,
        maxWidth: CGFloat,
        style: ChatRowStyle
    ) -> HtmlCardLayout {
        let width = min(maxWidth, maxCardWidth)
        let height = HtmlCardModel.reservedHeight(forWidth: width, aspectRatio: aspectRatio)
        return HtmlCardLayout(
            accountId: accountId,
            messageId: messageId,
            file: file,
            aspectRatio: aspectRatio,
            title: title,
            rect: CGRect(origin: origin, size: CGSize(width: width, height: height)),
            isDark: style.isDark,
            secondary: style.incomingMeta
        )
    }

    func configure(_ model: HtmlCardLayout) {
        layoutModel = model
        frame = model.rect
        applyState(model)
        let scale = max(1, Int((window?.backingScaleFactor ?? 2).rounded()))
        let key = HtmlCardSnapshotCache.CacheKey(
            accountId: model.accountId,
            messageId: model.messageId,
            isDark: model.isDark,
            displayScale: scale
        )
        if case .ready = HtmlCardSnapshotCache.shared.state(for: key) {
            return
        }
        renderTask?.cancel()
        renderTask = Task { @MainActor [weak self] in
            await HtmlCardSnapshotCache.shared.renderIfNeeded(
                key: key, file: model.file, aspectRatio: model.aspectRatio)
            guard !Task.isCancelled, let self, self.layoutModel == model else { return }
            self.applyState(model)
        }
    }

    private func applyState(_ model: HtmlCardLayout) {
        let scale = max(1, Int((window?.backingScaleFactor ?? 2).rounded()))
        let key = HtmlCardSnapshotCache.CacheKey(
            accountId: model.accountId,
            messageId: model.messageId,
            isDark: model.isDark,
            displayScale: scale
        )
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let bg: NSColor =
                model.isDark
                ? NSColor.white.withAlphaComponent(0.06)
                : NSColor.black.withAlphaComponent(0.04)
            layer?.backgroundColor = bg.cgColor
            fallbackLabel.textColor = model.secondary
        }
        switch HtmlCardSnapshotCache.shared.state(for: key) {
        case .ready(let image, let spokenText):
            spinner.stopAnimation(nil)
            fallbackLabel.isHidden = true
            imageView.isHidden = false
            imageView.image = image
            let label = spokenText.isEmpty ? model.title : spokenText
            setAccessibilityLabel(label)
            setAccessibilityHelp(String(localized: "Opens the app"))
        case .failed:
            spinner.stopAnimation(nil)
            imageView.isHidden = true
            imageView.image = nil
            fallbackLabel.isHidden = false
            fallbackLabel.stringValue = model.title
            setAccessibilityLabel(model.title)
            setAccessibilityHelp(String(localized: "Opens the app"))
        case .loading, nil:
            imageView.isHidden = true
            imageView.image = nil
            fallbackLabel.isHidden = true
            spinner.startAnimation(nil)
            setAccessibilityLabel(model.title)
        }
    }

    override func layout() {
        super.layout()
        imageView.frame = bounds
        let spinSize: CGFloat = 16
        spinner.frame = CGRect(
            x: floor((bounds.width - spinSize) / 2),
            y: floor((bounds.height - spinSize) / 2),
            width: spinSize,
            height: spinSize
        )
        fallbackLabel.frame = CGRect(
            x: 12,
            y: floor((bounds.height - 18) / 2),
            width: max(1, bounds.width - 24),
            height: 18
        )
    }

    @objc private func cardClicked() {
        onOpen?()
    }
}

import AVFoundation
import AppKit
import Chatmail
import ImageIO
import SwiftUI

/// Bounds concurrent `AVQueuePlayer` instances in the Mac chat list to at most 3 active hardware decode sessions.
@MainActor final class MacBotAvatarListPlaybackPool {
    static let shared = MacBotAvatarListPlaybackPool()

    private static let maxActivePlayers = 3
    private var activeIds: [ObjectIdentifier] = []

    private init() {}

    func acquire(id: ObjectIdentifier) -> Bool {
        if activeIds.contains(id) { return true }
        guard activeIds.count < Self.maxActivePlayers else { return false }
        activeIds.append(id)
        return true
    }

    func release(id: ObjectIdentifier) {
        activeIds.removeAll { $0 == id }
    }
}

/// Round avatar (or floating transparent bot avatar with optional subtle idle video playback). Same frame either way.
@MainActor
final class AvatarView: NSView {
    private let gradient = CAGradientLayer()
    private let picture = CALayer()
    private let videoLayer = AVPlayerLayer()
    private let initials = NSTextField(labelWithString: "")
    private let symbol = NSImageView()

    private var isFloating = false
    private var basePosterImage: CGImage?
    private var idleVideoURL: URL?
    private var idleWebPURL: URL?
    private var queuePlayer: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var readyObservation: NSKeyValueObservation?
    private var webpTask: Task<Void, Never>?
    private var webpGeneration = 0
    private var windowObservers: [NSObjectProtocol] = []
    private var policyObservers: [NSObjectProtocol] = []
    private var poolId: ObjectIdentifier { ObjectIdentifier(self) }

    private static var decodedWebPCache: [URL: [BotAvatar.AnimatedFrame]] = [:]
    private static var decodedWebPOrder: [URL] = []
    private static var failedWebPURLs: Set<URL> = []

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        gradient.startPoint = CGPoint(x: 0.5, y: 1)
        gradient.endPoint = CGPoint(x: 0.5, y: 0)
        picture.contentsGravity = .resizeAspectFill
        videoLayer.videoGravity = .resizeAspect
        videoLayer.backgroundColor = NSColor.clear.cgColor
        videoLayer.isOpaque = false
        videoLayer.opacity = 0
        layer?.addSublayer(gradient)
        layer?.addSublayer(picture)
        layer?.addSublayer(videoLayer)
        initials.font = MacTypography.avatarInitials
        initials.textColor = .white
        initials.alignment = .center
        symbol.contentTintColor = .white
        symbol.symbolConfiguration = .init(pointSize: 22, weight: .medium)
        addSubview(initials)
        addSubview(symbol)

        installPolicyObservers()
    }

    required init?(coder: NSCoder) { nil }

    isolated deinit {
        tearDownIdlePlayer()
        for obs in windowObservers { NotificationCenter.default.removeObserver(obs) }
        for obs in policyObservers { NotificationCenter.default.removeObserver(obs) }
    }

    func show(_ item: ChatListItem, accountId: Int? = nil, animateIdle: Bool = false) {
        if !item.isDeviceTalk, !item.isSelfTalk, !item.isContactRequest, let accountId,
            let cached = BotAvatarStore.shared.chatListAvatar(accountId: accountId, chatId: item.id),
            cached.presentation == .floating
                || (animateIdle && (cached.idleVideoURL != nil || cached.idleWebPURL != nil)),
            let poster = AvatarImages.image(atPath: cached.posterURL.path, pixelSize: 200)
        {
            showBotAvatar(
                poster: poster,
                idleVideoURL: animateIdle ? cached.idleVideoURL : nil,
                idleWebPURL: animateIdle ? cached.idleWebPURL : nil,
                floating: cached.presentation == .floating
            )
            return
        }
        show(
            id: item.id, name: item.name, coreColor: item.avatarContactColor, picture: item.avatarPath,
            isDevice: item.isDeviceTalk, isSelf: item.isSelfTalk)
    }

    func show(_ chat: ChatInfo) {
        show(
            id: chat.id, name: chat.name, coreColor: chat.chatType == "Single" ? chat.color : nil,
            picture: chat.profileImage, isDevice: chat.isDeviceChat, isSelf: chat.isSelfTalk)
    }

    func show(_ sender: ContactInfo) {
        show(
            id: sender.id, name: sender.displayName, coreColor: sender.color, picture: sender.profileImage,
            isDevice: false, isSelf: false)
    }

    func show(_ contact: PeerContact) {
        show(
            id: contact.id, name: contact.displayName, coreColor: contact.color, picture: contact.profileImage,
            isDevice: false, isSelf: false)
    }

    func showProfile(id: Int, name: String, coreColor: String?, picture path: String?) {
        show(id: id, name: name, coreColor: coreColor, picture: path, isDevice: false, isSelf: false)
    }

    /// Replaces the picture shown after `show`, nil for the initials; a group photo change shows before core has it.
    func showPicture(_ image: CGImage?) {
        picture.contents = image
        initials.isHidden = image != nil
    }

    private func showBotAvatar(poster: CGImage, idleVideoURL: URL?, idleWebPURL: URL?, floating: Bool) {
        let floatingChanged = isFloating != floating
        isFloating = floating
        basePosterImage = poster
        layer?.masksToBounds = !floating
        layer?.cornerRadius = floating ? 0 : min(bounds.width, bounds.height) / 2
        layer?.shadowOpacity = 0
        gradient.isHidden = true
        initials.isHidden = true
        symbol.isHidden = true
        picture.contentsGravity = floating ? .resizeAspect : .resizeAspectFill
        videoLayer.videoGravity = floating ? .resizeAspect : .resizeAspectFill
        let mediaChanged = self.idleVideoURL != idleVideoURL || self.idleWebPURL != idleWebPURL
        if mediaChanged {
            tearDownIdlePlayer()
            self.idleVideoURL = idleVideoURL
            self.idleWebPURL = idleWebPURL
        }
        if webpTask == nil {
            picture.contents = poster
        }
        if floatingChanged {
            needsLayout = true
        }
        updateFloatingShadow()
        startIdleIfAllowed()
    }

    private func show(id: Int, name: String, coreColor: String?, picture path: String?, isDevice: Bool, isSelf: Bool) {
        if isFloating || idleVideoURL != nil || idleWebPURL != nil || basePosterImage != nil {
            isFloating = false
            basePosterImage = nil
            idleVideoURL = nil
            idleWebPURL = nil
            tearDownIdlePlayer()
            layer?.masksToBounds = true
            layer?.shadowOpacity = 0
            gradient.isHidden = false
            picture.contentsGravity = .resizeAspectFill
            needsLayout = true
        }
        if isDevice {
            show(colors: DiguesAvatarPalette.accentSystemGradient, symbol: "desktopcomputer")
        } else if isSelf {
            show(colors: DiguesAvatarPalette.accentSystemGradient, symbol: "bookmark.fill")
        } else {
            show(colors: DiguesAvatarPalette.gradient(for: id, coreColor: coreColor), symbol: nil)
            initials.stringValue = DiguesAvatarPalette.initials(for: name)
            picture.contents = path.flatMap { AvatarImages.image(atPath: $0, pixelSize: 200) }
            initials.isHidden = picture.contents != nil
        }
    }

    private func show(colors: (top: Color, bottom: Color), symbol name: String?) {
        gradient.colors = [NSColor(colors.top).cgColor, NSColor(colors.bottom).cgColor]
        picture.contents = nil
        initials.isHidden = name != nil
        symbol.isHidden = name == nil
        symbol.image = name.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    }

    private var shouldPlayIdleMedia: Bool {
        guard idleVideoURL != nil || idleWebPURL != nil,
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            !ProcessInfo.processInfo.isLowPowerModeEnabled,
            ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue,
            let window, window.isVisible, !window.isMiniaturized,
            window.occlusionState.contains(.visible) || Snapshot.isEnabled,
            !isHiddenOrHasHiddenAncestor
        else { return false }
        return true
    }

    private func startIdleIfAllowed() {
        guard shouldPlayIdleMedia else {
            tearDownIdlePlayer()
            return
        }
        if let url = idleVideoURL {
            guard queuePlayer == nil else {
                queuePlayer?.play()
                return
            }
            guard MacBotAvatarListPlaybackPool.shared.acquire(id: poolId) else { return }

            let player = AVQueuePlayer()
            player.isMuted = true
            player.preventsDisplaySleepDuringVideoPlayback = false
            player.allowsExternalPlayback = false
            let template = AVPlayerItem(url: url)
            let looper = AVPlayerLooper(player: player, templateItem: template)
            self.queuePlayer = player
            self.looper = looper
            videoLayer.player = player
            player.play()

            if videoLayer.isReadyForDisplay {
                revealIdleVideo()
            } else {
                readyObservation = videoLayer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] observed, _ in
                    guard observed.isReadyForDisplay else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.queuePlayer != nil else { return }
                        self.revealIdleVideo()
                    }
                }
            }
            return
        }

        if let webpURL = idleWebPURL {
            startWebPIdleLoop(url: webpURL)
        }
    }

    private func startWebPIdleLoop(url: URL) {
        guard webpTask == nil, !Self.failedWebPURLs.contains(url) else { return }
        guard MacBotAvatarListPlaybackPool.shared.acquire(id: poolId) else { return }

        webpGeneration &+= 1
        let generation = webpGeneration
        let targetURL = url
        webpTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.webpGeneration == generation {
                    self.webpTask = nil
                    self.picture.contents = self.basePosterImage
                    MacBotAvatarListPlaybackPool.shared.release(id: self.poolId)
                }
            }
            let frames: [BotAvatar.AnimatedFrame]
            if let cached = Self.decodedWebPCache[targetURL] {
                frames = cached
            } else {
                let decoded = await Self.decodeWebPFrames(at: targetURL)
                guard !Task.isCancelled else { return }
                guard let decoded, decoded.count > 1 else {
                    Self.failedWebPURLs.insert(targetURL)
                    return
                }
                Self.storeDecodedWebP(decoded, for: targetURL)
                frames = decoded
            }

            var index = 0
            while !Task.isCancelled {
                guard let self, self.webpGeneration == generation, self.idleWebPURL == targetURL,
                    self.shouldPlayIdleMedia
                else { break }
                let frame = frames[index]
                self.picture.contents = frame.image
                index = (index + 1) % frames.count
                do {
                    try await Task.sleep(for: .seconds(max(frame.duration, 0.04)))
                } catch {
                    break
                }
            }
        }
    }

    @concurrent private nonisolated static func decodeWebPFrames(at url: URL) async -> [BotAvatar.AnimatedFrame]? {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        return BotAvatarLoader.decodeValidAnimatedFrames(data)
    }

    private static func storeDecodedWebP(_ frames: [BotAvatar.AnimatedFrame], for url: URL) {
        decodedWebPCache[url] = frames
        decodedWebPOrder.removeAll { $0 == url }
        decodedWebPOrder.append(url)
        while decodedWebPOrder.count > 6 {
            let evicted = decodedWebPOrder.removeFirst()
            decodedWebPCache.removeValue(forKey: evicted)
        }
    }

    private func revealIdleVideo() {
        readyObservation?.invalidate()
        readyObservation = nil
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.20)
        videoLayer.opacity = 1
        CATransaction.commit()
        picture.isHidden = true
    }

    private func tearDownIdlePlayer() {
        readyObservation?.invalidate()
        readyObservation = nil
        looper?.disableLooping()
        looper = nil
        queuePlayer?.pause()
        queuePlayer?.removeAllItems()
        queuePlayer = nil
        videoLayer.player = nil
        webpGeneration &+= 1
        webpTask?.cancel()
        webpTask = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.opacity = 0
        CATransaction.commit()
        if let basePosterImage {
            picture.contents = basePosterImage
        }
        picture.isHidden = false
        MacBotAvatarListPlaybackPool.shared.release(id: poolId)
    }

    private func updateFloatingShadow() {
        guard isFloating, let layer else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            layer.shadowColor = NSColor.black.cgColor
            layer.shadowOpacity = isDark ? 0.08 : 0.14
            layer.shadowRadius = 3
            layer.shadowOffset = CGSize(width: 0, height: -1.5)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateFloatingShadow()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for obs in windowObservers { NotificationCenter.default.removeObserver(obs) }
        windowObservers.removeAll()
        if let window {
            let nc = NotificationCenter.default
            let names: [Notification.Name] = [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
            ]
            windowObservers = names.map { name in
                nc.addObserver(forName: name, object: window, queue: nil) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.startIdleIfAllowed()
                    }
                }
            }
            startIdleIfAllowed()
        } else {
            tearDownIdlePlayer()
        }
    }

    private func installPolicyObservers() {
        let nc = NotificationCenter.default
        let names: [Notification.Name] = [
            .NSProcessInfoPowerStateDidChange,
            ProcessInfo.thermalStateDidChangeNotification,
        ]
        policyObservers = names.map { name in
            nc.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.startIdleIfAllowed()
                }
            }
        }
        let motionObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.startIdleIfAllowed()
            }
        }
        policyObservers.append(motionObs)
    }

    override func layout() {
        super.layout()
        let diameter = min(bounds.width, bounds.height)
        layer?.cornerRadius = isFloating ? 0 : diameter / 2
        if diameter > 0 {
            let initialsSize = max(12, round(diameter * 0.38))
            if initials.font?.pointSize != initialsSize {
                initials.font = .systemFont(ofSize: initialsSize, weight: .semibold)
            }
            let symbolSize = max(13, round(diameter * 0.44))
            symbol.symbolConfiguration = .init(pointSize: symbolSize, weight: .medium)
        }
        let mediaFrame: CGRect
        if isFloating {
            let scale: CGFloat = 1.16
            let w = bounds.width * scale
            let h = bounds.height * scale
            mediaFrame = CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
        } else {
            mediaFrame = bounds
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        picture.frame = mediaFrame
        videoLayer.frame = mediaFrame
        CATransaction.commit()
        let height = ceil(initials.intrinsicContentSize.height)
        initials.frame = CGRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
        symbol.frame = bounds
    }
}

/// Decoded avatar pictures. Read synchronously and kept, so a row shows its final picture in its first frame.
// shortcut: keyed by path only; core writes a changed avatar to a new blob file, so a stale hit needs a reused name.
@MainActor
enum AvatarImages {
    private static let cache = NSCache<NSString, CGImage>()

    static func image(atPath path: String, pixelSize: Int) -> CGImage? {
        let key = "\(path)#\(pixelSize)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelSize,
        ]
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
            let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}

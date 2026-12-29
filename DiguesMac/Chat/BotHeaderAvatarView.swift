import AppKit
import Chatmail
import QuartzCore

/// Renders a chat header avatar with `bot-avatar` v1 Lottie / animated-frames playback, `AvatarView` fallback,
/// Core Animation breathing motion, and a `CAShapeLayer` status ring.
@MainActor
final class BotHeaderAvatarView: NSView {
    private let clipView = NSView()
    private let fallbackAvatar = AvatarView()
    private let customLayer = CALayer()
    private let ringLayer = CAShapeLayer()

    private var chat: ChatInfo?
    private var item: ChatListItem?
    private var avatar: BotAvatar?
    private var presence: PresenceStore.ActivePresence?
    private var elevated = false
    private var accentColor: NSColor = .controlAccentColor
    private var finishedTerminalPresence: PresenceStore.ActivePresence?
    private var playbackTask: Task<Void, Never>?
    private var terminalSettleTask: Task<Void, Never>?
    private var playingCacheKey: String?
    private var windowObserver: NSObjectProtocol?
    private var powerObserver: NSObjectProtocol?
    private var motionObserver: NSObjectProtocol?
    private var isAnimatingBreathing = false
    private var breathingSize: CGSize = .zero
    private var isAnimatingRing = false

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false

        clipView.wantsLayer = true
        clipView.layer?.masksToBounds = true
        addSubview(clipView)

        clipView.addSubview(fallbackAvatar)

        customLayer.contentsGravity = .resizeAspectFill
        customLayer.actions = [
            "contents": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "opacity": NSNull(),
        ]
        customLayer.isHidden = true
        clipView.layer?.addSublayer(customLayer)

        ringLayer.fillColor = nil
        ringLayer.actions = [
            "path": NSNull(),
            "bounds": NSNull(),
            "position": NSNull(),
            "strokeColor": NSNull(),
            "lineWidth": NSNull(),
            "opacity": NSNull(),
        ]
        layer?.addSublayer(ringLayer)

        powerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPlaybackAndAnimations() }
        }
        motionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPlaybackAndAnimations() }
        }
    }

    required init?(coder: NSCoder) { nil }

    isolated deinit {
        playbackTask?.cancel()
        terminalSettleTask?.cancel()
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        if let powerObserver { NotificationCenter.default.removeObserver(powerObserver) }
        if let motionObserver { NSWorkspace.shared.notificationCenter.removeObserver(motionObserver) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var activeKind: PresenceKind {
        guard let presence else { return .idle }
        if finishedTerminalPresence == presence { return .idle }
        return presence.kind
    }

    private var shouldAnimate: Bool {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            !ProcessInfo.processInfo.isLowPowerModeEnabled,
            let window, window.isVisible,
            window.occlusionState.contains(.visible) || Snapshot.isEnabled,
            !isHiddenOrHasHiddenAncestor
        else { return false }
        return true
    }

    private var isActiveBreathing: Bool {
        switch activeKind {
        case .thinking, .searching, .working, .waitingForUser, .speaking, .typing,
            .recordingVoice, .recordingVideo, .uploading:
            true
        case .idle, .done, .error:
            false
        }
    }

    func setAccent(_ color: NSColor) {
        guard accentColor != color else { return }
        accentColor = color
        updateRingAppearance()
    }

    func configure(
        chat: ChatInfo?, item: ChatListItem?, avatar: BotAvatar?,
        presence: PresenceStore.ActivePresence?, elevated: Bool = false
    ) {
        self.chat = chat
        self.item = item
        self.avatar = avatar
        if presence != finishedTerminalPresence {
            finishedTerminalPresence = nil
        }
        self.presence = presence
        self.elevated = elevated

        if let chat {
            fallbackAvatar.show(chat)
        } else if let item {
            fallbackAvatar.show(item)
        }

        updateShadow()
        refreshPlaybackAndAnimations()
    }

    override func layout() {
        super.layout()
        let diameter = min(bounds.width, bounds.height)
        clipView.frame = bounds
        clipView.layer?.cornerRadius = diameter / 2
        fallbackAvatar.frame = clipView.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        customLayer.frame = clipView.bounds
        ringLayer.frame = bounds
        let inset = ringLayer.lineWidth / 2
        ringLayer.path = CGPath(ellipseIn: bounds.insetBy(dx: inset, dy: inset), transform: nil)
        CATransaction.commit()
        updateShadow()
        refreshPlaybackAndAnimations()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let windowObserver {
            NotificationCenter.default.removeObserver(windowObserver)
            self.windowObserver = nil
        }
        if let window {
            windowObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshPlaybackAndAnimations() }
            }
        }
        refreshPlaybackAndAnimations()
    }

    override func viewDidHide() {
        super.viewDidHide()
        refreshPlaybackAndAnimations()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        refreshPlaybackAndAnimations()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateShadow()
        updateRingAppearance()
    }

    private func updateShadow() {
        guard let layer else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if elevated {
                layer.shadowColor = NSColor.black.cgColor
                layer.shadowOpacity = 0.24
                layer.shadowRadius = 10
                layer.shadowOffset = CGSize(width: 0, height: -4)
            } else {
                layer.shadowOpacity = 0
                layer.shadowRadius = 0
                layer.shadowOffset = .zero
            }
        }
    }

    private func refreshPlaybackAndAnimations() {
        let kind = activeKind
        let animate = shouldAnimate

        if let avatar {
            fallbackAvatar.isHidden = true
            customLayer.isHidden = false
            stopBreathing()
            updateCustomAvatar(avatar, kind: kind, animate: animate)
        } else {
            stopCustomPlayback()
            customLayer.isHidden = true
            fallbackAvatar.isHidden = false
            updateBreathing(active: animate && isActiveBreathing)
        }
        updateTerminalSettle(kind: kind, animate: animate)

        updateRingAppearance()
    }

    private func updateCustomAvatar(_ avatar: BotAvatar, kind: PresenceKind, animate: Bool) {
        guard animate, let clip = avatar.clip(for: kind), bounds.width > 0 else {
            stopCustomPlayback()
            if let clip = avatar.clip(for: kind), case .frames(let frames) = clip.media, let still = frames.first?.image {
                customLayer.contents = still
            } else {
                customLayer.contents = avatar.posterImage
            }
            return
        }

        guard playingCacheKey != clip.cacheKey || playbackTask == nil else { return }
        stopCustomPlayback()
        playingCacheKey = clip.cacheKey
        customLayer.contents = avatar.posterImage

        let scale = window?.backingScaleFactor ?? 2
        let side = max(32, Int((bounds.width * scale).rounded()))
        let targetPresence = presence

        playbackTask = Task { [weak self] in
            switch clip.media {
            case .lottie(let animation):
                let frames = LottieFrames.shared(
                    animation, key: clip.cacheKey, side: side, maxFPS: 30, highPriority: true)
                let frameDelay = Duration.seconds(1.0 / max(1.0, frames.fps))
                var index = 0
                while !Task.isCancelled {
                    if let image = await frames.imageAsync(index) {
                        guard !Task.isCancelled, let self, self.playingCacheKey == clip.cacheKey else { return }
                        self.customLayer.contents = image
                    }
                    if frames.count <= 1 {
                        if !clip.loop {
                            self?.handleNonLoopingFinished(for: targetPresence)
                        }
                        return
                    }
                    index += 1
                    if index >= frames.count {
                        if clip.loop {
                            index = 0
                        } else {
                            self?.handleNonLoopingFinished(for: targetPresence)
                            return
                        }
                    }
                    do {
                        try await Task.sleep(for: frameDelay)
                    } catch {
                        return
                    }
                }
            case .frames(let frames):
                guard !frames.isEmpty else { return }
                var index = 0
                while !Task.isCancelled {
                    guard let self, self.playingCacheKey == clip.cacheKey else { return }
                    let frame = frames[index]
                    self.customLayer.contents = frame.image
                    if frames.count == 1 {
                        if !clip.loop {
                            do {
                                try await Task.sleep(for: .seconds(1.8))
                            } catch {
                                return
                            }
                            guard !Task.isCancelled else { return }
                            self.handleNonLoopingFinished(for: targetPresence)
                        }
                        return
                    }
                    do {
                        try await Task.sleep(for: .seconds(frame.duration))
                    } catch {
                        return
                    }
                    index += 1
                    if index >= frames.count {
                        if clip.loop {
                            index = 0
                        } else {
                            self.handleNonLoopingFinished(for: targetPresence)
                            return
                        }
                    }
                }
            }
        }
    }

    private func handleNonLoopingFinished(for targetPresence: PresenceStore.ActivePresence?) {
        guard let targetPresence, targetPresence == presence,
            targetPresence.kind == .done || targetPresence.kind == .error
        else { return }
        finishedTerminalPresence = targetPresence
        refreshPlaybackAndAnimations()
    }

    private func stopCustomPlayback() {
        playbackTask?.cancel()
        playbackTask = nil
        playingCacheKey = nil
    }

    private func updateTerminalSettle(kind: PresenceKind, animate: Bool) {
        let needsStaticSettle = (!animate || avatar == nil) && (kind == .done || kind == .error)
        guard needsStaticSettle, let targetPresence = presence else {
            terminalSettleTask?.cancel()
            terminalSettleTask = nil
            return
        }
        guard terminalSettleTask == nil else { return }
        terminalSettleTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(1.8))
            } catch {
                return
            }
            guard let self else { return }
            self.terminalSettleTask = nil
            self.handleNonLoopingFinished(for: targetPresence)
        }
    }

    private func updateBreathing(active: Bool) {
        guard let hostLayer = clipView.layer else { return }
        if active {
            let size = clipView.bounds.size
            guard size.width > 0, size.height > 0 else { return }
            guard !isAnimatingBreathing || breathingSize != size else { return }
            isAnimatingBreathing = true
            breathingSize = size
            let cx = clipView.bounds.midX
            let cy = clipView.bounds.midY
            var scaled = CATransform3DMakeTranslation(cx, cy, 0)
            scaled = CATransform3DScale(scaled, 1.07, 1.07, 1)
            scaled = CATransform3DTranslate(scaled, -cx, -cy, 0)
            let scale = CABasicAnimation(keyPath: "sublayerTransform")
            scale.fromValue = CATransform3DIdentity
            scale.toValue = scaled
            scale.duration = 0.95
            scale.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            scale.autoreverses = true
            scale.repeatCount = .infinity
            hostLayer.add(scale, forKey: "botHeaderBreathing")
        } else if isAnimatingBreathing {
            isAnimatingBreathing = false
            breathingSize = .zero
            hostLayer.removeAnimation(forKey: "botHeaderBreathing")
        }
    }

    private func stopBreathing() {
        guard isAnimatingBreathing else { return }
        isAnimatingBreathing = false
        breathingSize = .zero
        clipView.layer?.removeAnimation(forKey: "botHeaderBreathing")
    }

    private func ringColor(for kind: PresenceKind) -> NSColor? {
        switch kind {
        case .idle: nil
        case .thinking, .searching, .working, .speaking, .typing, .recordingVoice, .recordingVideo, .uploading:
            accentColor
        case .waitingForUser: .systemOrange
        case .done: .systemGreen
        case .error: .systemRed
        }
    }

    private func updateRingAppearance() {
        let kind = activeKind
        let animate = shouldAnimate
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if let color = ringColor(for: kind) {
                ringLayer.isHidden = false
                ringLayer.lineWidth = 2
                ringLayer.strokeColor = color.cgColor
                let inset = ringLayer.lineWidth / 2
                ringLayer.path = CGPath(ellipseIn: bounds.insetBy(dx: inset, dy: inset), transform: nil)
                if animate && isActiveBreathing {
                    ringLayer.opacity = 0.95
                    if !isAnimatingRing {
                        isAnimatingRing = true
                        let pulse = CABasicAnimation(keyPath: "opacity")
                        pulse.fromValue = 0.45
                        pulse.toValue = 0.95
                        pulse.duration = 1.0
                        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                        pulse.autoreverses = true
                        pulse.repeatCount = .infinity
                        ringLayer.add(pulse, forKey: "botHeaderRingPulse")
                    }
                } else {
                    if isAnimatingRing {
                        isAnimatingRing = false
                        ringLayer.removeAnimation(forKey: "botHeaderRingPulse")
                    }
                    ringLayer.opacity = animate ? 0.95 : 0.45
                }
            } else if !elevated {
                if isAnimatingRing {
                    isAnimatingRing = false
                    ringLayer.removeAnimation(forKey: "botHeaderRingPulse")
                }
                ringLayer.isHidden = false
                ringLayer.lineWidth = 0.5
                ringLayer.strokeColor = NSColor.white.withAlphaComponent(0.18).cgColor
                ringLayer.opacity = 1
                let inset = ringLayer.lineWidth / 2
                ringLayer.path = CGPath(ellipseIn: bounds.insetBy(dx: inset, dy: inset), transform: nil)
            } else {
                if isAnimatingRing {
                    isAnimatingRing = false
                    ringLayer.removeAnimation(forKey: "botHeaderRingPulse")
                }
                ringLayer.isHidden = true
            }
        }
    }
}

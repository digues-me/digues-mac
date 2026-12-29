// Adapted from Telegram for iOS (GPL-2.0-or-later), see NOTICE

import AppKit
import QuartzCore

/// Activity indicator style for live chat header status.
enum ChatActivityIndicatorKind: Equatable, Sendable {
    case typing
    case recordingVoice
    case recordingVideo
    case choosing
    case uploading

    init?(presenceKind: PresenceKind) {
        switch presenceKind {
        case .typing: self = .typing
        case .recordingVoice: self = .recordingVoice
        case .recordingVideo: self = .recordingVideo
        case .choosingSticker, .choosingGif: self = .choosing
        case .uploading, .uploadingPhoto, .uploadingVideo, .uploadingFile: self = .uploading
        default: return nil
        }
    }

    var duration: CFTimeInterval {
        switch self {
        case .typing, .recordingVoice: 0.7
        case .recordingVideo: 0.9
        case .choosing: 2.0
        case .uploading: 1.75
        }
    }

    var usesEaseInEaseOut: Bool {
        switch self {
        case .typing, .recordingVoice, .choosing: false
        case .recordingVideo, .uploading: true
        }
    }
}

/// Pure AppKit + CoreGraphics + CADisplayLink activity indicator for typing, recording, choosing and uploading states.
@MainActor
final class ChatActivityIndicatorView: NSView {
    static let indicatorSize = CGSize(width: 24, height: 16)

    var kind: ChatActivityIndicatorKind {
        didSet {
            guard kind != oldValue else { return }
            startTime = CACurrentMediaTime()
            needsDisplay = true
        }
    }

    var indicatorColor: NSColor {
        didSet { needsDisplay = true }
    }

    private var displayLink: CADisplayLink?
    private var startTime: CFTimeInterval = CACurrentMediaTime()
    private var progress: CGFloat = 0

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var intrinsicContentSize: NSSize { Self.indicatorSize }

    @MainActor private final class DisplayLinkProxy: NSObject {
        weak var target: ChatActivityIndicatorView?
        init(target: ChatActivityIndicatorView) { self.target = target }
        @objc func tick(_ link: CADisplayLink) { target?.tick(link) }
    }

    init(kind: ChatActivityIndicatorKind, color: NSColor) {
        self.kind = kind
        self.indicatorColor = color
        super.init(frame: CGRect(origin: .zero, size: Self.indicatorSize))
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    isolated deinit {
        displayLink?.invalidate()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil && !isHidden {
            startAnimation()
        } else {
            stopAnimation()
        }
    }

    override var isHidden: Bool {
        didSet {
            guard isHidden != oldValue else { return }
            if !isHidden && window != nil {
                startAnimation()
            } else {
                stopAnimation()
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func startAnimation() {
        stopAnimation()
        if PowerSaving.reducesMotion {
            progress = 0.35
            needsDisplay = true
            return
        }
        startTime = CACurrentMediaTime()
        let link = displayLink(target: DisplayLinkProxy(target: self), selector: #selector(DisplayLinkProxy.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopAnimation() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func tick(_ link: CADisplayLink) {
        let duration = kind.duration
        guard duration > 0 else { return }
        let elapsed = link.timestamp - startTime
        let raw = CGFloat(elapsed.truncatingRemainder(dividingBy: duration) / duration)
        progress = kind.usesEaseInEaseOut ? Self.easeInEaseOut(raw) : raw
        needsDisplay = true
    }

    private static func easeInEaseOut(_ t: CGFloat) -> CGFloat {
        let x = min(max(t, 0), 1)
        return x * x * (3 - 2 * x)
    }

    private static func interpolate(from: CGFloat, to: CGFloat, value: CGFloat) -> CGFloat {
        (1.0 - value) * from + value * to
    }

    private static func typingRadius(value: CGFloat, timeOffset: CGFloat) -> CGFloat {
        let minDiameter: CGFloat = 3.0
        let maxDiameter: CGFloat = 4.5
        var clamped = value + timeOffset
        if clamped > 1.0 { clamped -= floor(clamped) }
        if clamped < 0.4 {
            return interpolate(from: minDiameter, to: maxDiameter, value: clamped / 0.4)
        } else if clamped < 0.8 {
            return interpolate(from: maxDiameter, to: minDiameter, value: (clamped - 0.4) / 0.4)
        }
        return minDiameter
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        var resolved: NSColor = indicatorColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = indicatorColor.usingColorSpace(.sRGB) ?? indicatorColor
        }

        switch kind {
        case .typing:
            drawTyping(in: context, color: resolved)
        case .recordingVoice:
            drawRecordingVoice(in: context, color: resolved)
        case .recordingVideo:
            drawRecordingVideo(in: context, color: resolved)
        case .choosing:
            drawChoosing(in: context, color: resolved)
        case .uploading:
            drawUploading(in: context, color: resolved)
        }
    }

    private func drawTyping(in context: CGContext, color: NSColor) {
        let minDiameter: CGFloat = 3.0
        let maxDiameter: CGFloat = 4.5
        let leftPadding: CGFloat = 6.0
        let topPadding: CGFloat = 9.0
        let distance: CGFloat = 5.5
        let minAlpha: CGFloat = 0.75
        let deltaAlpha: CGFloat = 1.0 - minAlpha
        let initialAlpha = color.alphaComponent

        let offsets: [CGFloat] = [0.4, 0.2, 0.0]
        for (index, offset) in offsets.enumerated() {
            var radius = Self.typingRadius(value: progress, timeOffset: offset)
            radius = (max(minDiameter, radius) - minDiameter) / (maxDiameter - minDiameter)
            radius *= 1.5
            let alpha = (radius * deltaAlpha + minAlpha) * initialAlpha
            context.setFillColor(color.withAlphaComponent(alpha).cgColor)
            let cx = leftPadding + distance * CGFloat(index)
            let diameter = minDiameter + radius
            context.fillEllipse(
                in: CGRect(x: cx - diameter / 2.0, y: topPadding - diameter / 2.0, width: diameter, height: diameter))
        }
    }

    private func drawRecordingVoice(in context: CGContext, color: NSColor) {
        context.setStrokeColor(color.cgColor)
        context.setLineCap(.round)
        context.setLineWidth(2.0)

        let delta: CGFloat = 5.0
        let origin = CGPoint(x: 3.0, y: bounds.size.height / 2.0 + 1.0)
        let angle = 18.0 * CGFloat.pi / 180.0
        let scaled = progress * delta

        let waves: [(CGFloat, CGFloat)] = [(scaled, 50), (scaled + delta, 10), (scaled + delta * 2.0, 10)]
        for (radius, power) in waves {
            let norm = radius / (3.0 * delta)
            let alpha = 1.0 - pow(cos(norm * CGFloat.pi), power)
            context.setAlpha(max(0, min(1, alpha)))
            context.beginPath()
            context.addArc(center: origin, radius: radius, startAngle: -angle, endAngle: angle, clockwise: false)
            context.strokePath()
        }
    }

    private func drawRecordingVideo(in context: CGContext, color: NSColor) {
        context.setFillColor(color.cgColor)
        let wave: CGFloat = progress < 0.5 ? progress / 0.5 : (1.0 - progress) / 0.5
        let alpha = 1.0 - wave * 0.6
        let radius = 3.5 - wave * 0.66
        context.setAlpha(alpha)
        context.fillEllipse(in: CGRect(x: 16.0 - radius, y: 9.0 - radius, width: radius * 2.0, height: radius * 2.0))
    }

    private func drawChoosing(in context: CGContext, color: NSColor) {
        context.setFillColor(color.cgColor)
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(1.0)

        var heightProgress: CGFloat = progress * 4.0
        if heightProgress > 3.0 {
            heightProgress = 4.0 - heightProgress
        } else if heightProgress > 2.0 {
            heightProgress = heightProgress - 2.0
            heightProgress *= heightProgress
        } else if heightProgress > 1.0 {
            heightProgress = 2.0 - heightProgress
        } else {
            heightProgress *= heightProgress
        }

        var pupilProgress: CGFloat = progress * 4.0
        if pupilProgress > 2.0 {
            pupilProgress = 3.0 - pupilProgress
        }
        pupilProgress = min(1.0, max(0.0, pupilProgress))
        pupilProgress *= pupilProgress

        var positionProgress: CGFloat = progress * 2.0
        if positionProgress > 1.0 {
            positionProgress = 2.0 - positionProgress
        }

        let eyeWidth: CGFloat = 6.0
        let eyeHeight: CGFloat = 11.0 - 2.0 * heightProgress
        let eyeOffset: CGFloat = -1.0 + positionProgress * 2.0
        let centerY = bounds.height / 2.0
        let leftCenter = CGPoint(x: bounds.width / 2.0 - eyeWidth / 2.0 - 1.0 + eyeOffset, y: centerY)
        let rightCenter = CGPoint(x: bounds.width / 2.0 + eyeWidth / 2.0 + 1.0 + eyeOffset, y: centerY)

        let pupilSize: CGFloat = 4.0
        let pupilOffsetX: CGFloat = (-1.0 + pupilProgress * 2.0) * eyeWidth / 4.0

        for center in [leftCenter, rightCenter] {
            context.strokeEllipse(
                in: CGRect(x: center.x - eyeWidth / 2.0, y: center.y - eyeHeight / 2.0, width: eyeWidth, height: eyeHeight))
            context.fillEllipse(
                in: CGRect(
                    x: center.x - pupilSize / 2.0 + pupilOffsetX, y: center.y - pupilSize / 2.0,
                    width: pupilSize, height: pupilSize))
        }
    }

    private func drawUploading(in context: CGContext, color: NSColor) {
        let scale = max(window?.backingScaleFactor ?? 2.0, 1.0)
        let pixel = 1.0 / scale
        let origin = CGPoint(x: 4.0 + pixel, y: 7.0)
        let size = CGSize(width: 13.0, height: 4.0)
        let radius: CGFloat = 1.25
        let initialAlpha = color.alphaComponent

        context.saveGState()
        let track = CGPath(
            roundedRect: CGRect(origin: origin, size: size), cornerWidth: radius, cornerHeight: radius, transform: nil)
        context.setFillColor(color.withAlphaComponent(initialAlpha * 0.3).cgColor)
        context.addPath(track)
        context.fillPath()
        context.addPath(track)
        context.clip()

        let shift = Self.interpolate(from: 0.0, to: size.width * 2.0, value: progress)
        let bar = CGPath(
            roundedRect: CGRect(x: origin.x - size.width + shift, y: origin.y, width: size.width, height: size.height),
            cornerWidth: radius, cornerHeight: radius, transform: nil)
        context.setFillColor(color.cgColor)
        context.addPath(bar)
        context.fillPath()
        context.restoreGState()
    }
}

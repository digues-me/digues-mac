import AppKit
import Chatmail

/// Pure value-type scheduler for narrated background-task phrases.
/// Enforces readable dwell times (5.5-8.5 s), queues newly arrived batches until the current phrase
/// has been visible for at least 5 s, and stops calmly on the last phrase instead of looping endlessly.
nonisolated struct TaskPhraseScheduler: Equatable, Sendable {
    static let minimumInterBatchDwell: TimeInterval = 5.0

    private(set) var currentBatch: [String] = []
    private(set) var currentIndex: Int = 0
    private(set) var queuedBatch: [String]?
    private(set) var displayedPhrase: String?
    private(set) var displayedAt: TimeInterval = 0

    static func dwellDuration(for phrase: String) -> TimeInterval {
        min(8.5, max(5.5, 2.5 + 0.06 * Double(phrase.count)))
    }

    struct Update: Equatable, Sendable {
        let newPhrase: String?
        let nextFireIn: TimeInterval?
    }

    mutating func setBatch(_ phrases: [String], now: TimeInterval, immediate: Bool = false) -> Update {
        guard !phrases.isEmpty else {
            return Update(newPhrase: nil, nextFireIn: nil)
        }
        if displayedPhrase == nil || immediate {
            return adopt(phrases, now: now)
        }
        if phrases == currentBatch || phrases == queuedBatch {
            return Update(newPhrase: nil, nextFireIn: nil)
        }
        let elapsed = now - displayedAt
        if elapsed >= Self.minimumInterBatchDwell {
            return adopt(phrases, now: now)
        }
        queuedBatch = phrases
        return Update(newPhrase: nil, nextFireIn: max(0.2, Self.minimumInterBatchDwell - elapsed))
    }

    mutating func tick(now: TimeInterval) -> Update {
        if let queued = queuedBatch {
            queuedBatch = nil
            return adopt(queued, now: now)
        }
        let nextIndex = currentIndex + 1
        guard nextIndex < currentBatch.count else {
            return Update(newPhrase: nil, nextFireIn: nil)
        }
        currentIndex = nextIndex
        let phrase = currentBatch[nextIndex]
        displayedPhrase = phrase
        displayedAt = now
        let hasMore = nextIndex + 1 < currentBatch.count
        return Update(newPhrase: phrase, nextFireIn: hasMore ? Self.dwellDuration(for: phrase) : nil)
    }

    mutating func reset() {
        currentBatch = []
        currentIndex = 0
        queuedBatch = nil
        displayedPhrase = nil
        displayedAt = 0
    }

    private mutating func adopt(_ phrases: [String], now: TimeInterval) -> Update {
        currentBatch = phrases
        queuedBatch = nil
        if let current = displayedPhrase, phrases.first == current, phrases.count > 1 {
            currentIndex = 1
        } else {
            currentIndex = 0
        }
        let phrase = currentBatch[currentIndex]
        let changed = phrase != displayedPhrase
        displayedPhrase = phrase
        displayedAt = now
        let hasMore = currentIndex + 1 < currentBatch.count
        return Update(
            newPhrase: changed ? phrase : nil,
            nextFireIn: hasMore ? Self.dwellDuration(for: phrase) : nil
        )
    }
}

struct AssistantTaskCardLayout: Equatable {
    let accountId: Int
    let chatId: Int
    let messageId: Int
    let state: AssistantTaskReducedState
    let isStopPending: Bool
    let canSend: Bool
    let rect: CGRect
    let ink: NSColor
    let secondary: NSColor
    let accent: NSColor
    let isDark: Bool
}

/// Crisp vector 14 pt arc spinner for active assistant tasks.
@MainActor
private final class CrispArcSpinnerView: NSView {
    private let trackLayer = CAShapeLayer()
    private let arcLayer = CAShapeLayer()
    private var isSpinning = false

    var tint: NSColor = .controlAccentColor {
        didSet { applyColors() }
    }

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false

        trackLayer.fillColor = NSColor.clear.cgColor
        trackLayer.lineWidth = 1.8
        layer?.addSublayer(trackLayer)

        arcLayer.fillColor = NSColor.clear.cgColor
        arcLayer.lineWidth = 1.8
        arcLayer.lineCap = .round
        arcLayer.strokeStart = 0
        arcLayer.strokeEnd = 0.28
        layer?.addSublayer(arcLayer)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let rect = bounds.insetBy(dx: 1.4, dy: 1.4)
        let path = CGPath(ellipseIn: rect, transform: nil)
        trackLayer.frame = bounds
        trackLayer.path = path
        arcLayer.frame = bounds
        arcLayer.path = path
        if isSpinning { updateAnimation() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil && isSpinning {
            applyColors()
            updateAnimation()
        } else {
            arcLayer.removeAnimation(forKey: "spin")
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    func startAnimating() {
        isHidden = false
        isSpinning = true
        applyColors()
        updateAnimation()
    }

    func stopAnimating() {
        isSpinning = false
        isHidden = true
        arcLayer.removeAnimation(forKey: "spin")
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            trackLayer.strokeColor = tint.withAlphaComponent(0.22).cgColor
            arcLayer.strokeColor = tint.cgColor
        }
    }

    private func updateAnimation() {
        arcLayer.removeAnimation(forKey: "spin")
        guard isSpinning, window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let anim = CABasicAnimation(keyPath: "transform.rotation.z")
        anim.fromValue = 0
        anim.toValue = CGFloat.pi * 2
        anim.duration = 0.95
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        arcLayer.add(anim, forKey: "spin")
    }
}

/// Pure AppKit native inline card for `webxdc-native` `assistant-task` v1 messages.
@MainActor
final class AssistantTaskCardView: NSView {
    override var isFlipped: Bool { true }

    private static let maxCardWidth: CGFloat = 340
    private static let sideInset: CGFloat = 10
    private static let verticalInset: CGFloat = 8
    private static let titleFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let phraseFont = NSFont.systemFont(ofSize: 12, weight: .regular)
    private static let stopFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)

    private let container = FlippedView()
    private let glyphSlot = NSView()
    private let arcSpinner = CrispArcSpinnerView()
    private let stateGlyphView = NSImageView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let stopButton = NSButton()

    private var layoutModel: AssistantTaskCardLayout?
    private var scheduler = TaskPhraseScheduler()
    private var rotationTimer: Timer?
    private var isActive = false
    private var currentState: AssistantTaskState?
    private var currentStopPending = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true

        container.wantsLayer = true
        container.layer?.cornerRadius = 10
        container.layer?.masksToBounds = true
        addSubview(container)

        container.addSubview(glyphSlot)
        glyphSlot.addSubview(arcSpinner)
        stateGlyphView.imageScaling = .scaleProportionallyDown
        glyphSlot.addSubview(stateGlyphView)

        titleLabel.font = Self.titleFont
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.isSelectable = false
        container.addSubview(titleLabel)

        statusLabel.font = Self.phraseFont
        statusLabel.maximumNumberOfLines = 2
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.isSelectable = false
        container.addSubview(statusLabel)

        stopButton.title = String(localized: "Stop")
        stopButton.font = Self.stopFont
        stopButton.isBordered = false
        stopButton.target = self
        stopButton.action = #selector(stopTapped)
        stopButton.setAccessibilityLabel(String(localized: "Stop"))
        container.addSubview(stopButton)
    }

    required init?(coder: NSCoder) { nil }

    isolated deinit {
        rotationTimer?.invalidate()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            if currentState == .running || currentStopPending {
                arcSpinner.startAnimating()
            }
            if isActive && !currentStopPending, let next = remainingFireInterval() {
                scheduleTimer(after: next)
            }
        } else {
            cancelTimer()
            arcSpinner.stopAnimating()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if let layoutModel { applyColors(layoutModel) }
    }

    func teardown() {
        cancelTimer()
        arcSpinner.stopAnimating()
        scheduler.reset()
        layoutModel = nil
        currentState = nil
        isActive = false
        currentStopPending = false
    }

    static func measure(
        accountId: Int,
        chatId: Int,
        messageId: Int,
        state: AssistantTaskReducedState,
        isStopPending: Bool,
        canSend: Bool,
        at origin: CGPoint,
        maxWidth: CGFloat,
        style: ChatRowStyle
    ) -> AssistantTaskCardLayout? {
        guard let snapshot = state.snapshot else { return nil }
        let width = min(maxWidth, maxCardWidth)
        let showsStop = snapshot.state.isActive && snapshot.canStop && !isStopPending && canSend
        let stopW: CGFloat =
            showsStop
            ? ceil((String(localized: "Stop") as NSString).size(withAttributes: [.font: stopFont]).width) + 12
            : 0
        let textAvail = max(100, width - sideInset * 2 - 16 - 10 - stopW)

        let titleMaxH = ceil((titleFont.ascender - titleFont.descender + titleFont.leading) * 2) + 2
        let titleRect = (snapshot.title as NSString).boundingRect(
            with: CGSize(width: textAvail, height: titleMaxH),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: titleFont]
        )

        let candidates: [String]
        if snapshot.state.isTerminal {
            candidates = [terminalDetail(for: snapshot)]
        } else if isStopPending {
            candidates = [String(localized: "Stopping…")]
        } else if let phrases = state.effectivePhrases, !phrases.isEmpty {
            candidates = phrases
        } else if let line = state.effectiveStatusLine, !line.isEmpty {
            candidates = [line]
        } else {
            candidates = [fallbackActiveLabel(for: snapshot.state)]
        }
        let phraseMaxH = ceil((phraseFont.ascender - phraseFont.descender + phraseFont.leading) * 2) + 2
        let statusH =
            candidates.map { candidate -> CGFloat in
                let rect = (candidate as NSString).boundingRect(
                    with: CGSize(width: textAvail, height: phraseMaxH),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: phraseFont]
                )
                return ceil(rect.height)
            }.max() ?? ceil(phraseFont.ascender - phraseFont.descender + phraseFont.leading)

        let height = max(46, ceil(titleRect.height) + 2 + statusH + verticalInset * 2)
        return AssistantTaskCardLayout(
            accountId: accountId,
            chatId: chatId,
            messageId: messageId,
            state: state,
            isStopPending: isStopPending,
            canSend: canSend,
            rect: CGRect(origin: origin, size: CGSize(width: width, height: height)),
            ink: style.incomingText,
            secondary: style.incomingMeta,
            accent: style.accent,
            isDark: style.isDark
        )
    }

    func configure(_ model: AssistantTaskCardLayout) {
        guard let snapshot = model.state.snapshot else { return }
        let sameCard =
            layoutModel?.accountId == model.accountId
            && layoutModel?.messageId == model.messageId
        if !sameCard {
            cancelTimer()
            scheduler.reset()
        }
        let previousState = currentState
        let wasStopPending = currentStopPending
        layoutModel = model
        currentState = snapshot.state
        currentStopPending = model.isStopPending
        isActive = snapshot.state.isActive
        frame = model.rect

        titleLabel.stringValue = snapshot.title
        let showStop = snapshot.state.isActive && snapshot.canStop && !model.isStopPending && model.canSend
        stopButton.isHidden = !showStop
        stopButton.isEnabled = showStop

        if !isActive {
            cancelTimer()
            arcSpinner.stopAnimating()
            scheduler.reset()
            stateGlyphView.isHidden = false
            let symbol: String
            switch snapshot.state {
            case .done: symbol = "checkmark.circle.fill"
            case .failed: symbol = "exclamationmark.circle.fill"
            case .stopped, .running, .waiting: symbol = "stop.circle.fill"
            }
            let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            stateGlyphView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
            statusLabel.stringValue = Self.terminalDetail(for: snapshot)
        } else {
            if model.isStopPending || snapshot.state == .running {
                stateGlyphView.isHidden = true
                arcSpinner.startAnimating()
            } else {
                arcSpinner.stopAnimating()
                stateGlyphView.isHidden = false
                let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
                stateGlyphView.image = NSImage(systemSymbolName: "hourglass", accessibilityDescription: nil)?
                    .withSymbolConfiguration(cfg)
            }

            if model.isStopPending {
                cancelTimer()
                statusLabel.stringValue = String(localized: "Stopping…")
            } else {
                let incomingPhrases: [String]
                if let phrases = model.state.effectivePhrases, !phrases.isEmpty {
                    incomingPhrases = phrases
                } else if let line = model.state.effectiveStatusLine, !line.isEmpty {
                    incomingPhrases = [line]
                } else {
                    incomingPhrases = [Self.fallbackActiveLabel(for: snapshot.state)]
                }
                let immediate = snapshot.state == .waiting || previousState == .waiting || wasStopPending
                let update = scheduler.setBatch(incomingPhrases, now: CACurrentMediaTime(), immediate: immediate)
                if let phrase = update.newPhrase {
                    statusLabel.stringValue = phrase
                } else if wasStopPending || statusLabel.stringValue.isEmpty {
                    statusLabel.stringValue = scheduler.displayedPhrase ?? incomingPhrases[0]
                }
                if let nextFire = update.nextFireIn {
                    scheduleTimer(after: nextFire)
                } else if rotationTimer == nil, let next = remainingFireInterval() {
                    scheduleTimer(after: next)
                }
            }
        }

        applyColors(model)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        container.frame = bounds
        let glyphSize: CGFloat = 16
        glyphSlot.frame = CGRect(
            x: Self.sideInset,
            y: floor((bounds.height - glyphSize) / 2),
            width: glyphSize,
            height: glyphSize
        )
        arcSpinner.frame = glyphSlot.bounds
        stateGlyphView.frame = glyphSlot.bounds

        var trailingEdge = bounds.width - Self.sideInset
        if !stopButton.isHidden {
            stopButton.sizeToFit()
            let bw = ceil(stopButton.frame.width) + 4
            let bh = ceil(stopButton.frame.height)
            stopButton.frame = CGRect(
                x: bounds.width - Self.sideInset - bw,
                y: floor((bounds.height - bh) / 2),
                width: bw,
                height: bh
            )
            trailingEdge = stopButton.frame.minX - 8
        }

        let textX = glyphSlot.frame.maxX + 10
        let textW = max(60, trailingEdge - textX)
        let titleH = titleLabel.sizeThatFits(CGSize(width: textW, height: 100)).height
        let statusH = statusLabel.sizeThatFits(CGSize(width: textW, height: 100)).height
        let totalH = titleH + 2 + statusH
        let topY = max(Self.verticalInset, floor((bounds.height - totalH) / 2))
        titleLabel.frame = CGRect(x: textX, y: topY, width: textW, height: ceil(titleH))
        statusLabel.frame = CGRect(x: textX, y: titleLabel.frame.maxY + 2, width: textW, height: ceil(statusH))
    }

    private func applyColors(_ model: AssistantTaskCardLayout) {
        guard let snapshot = model.state.snapshot else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let stripFill: NSColor =
                model.isDark
                ? NSColor.white.withAlphaComponent(0.08)
                : NSColor.black.withAlphaComponent(0.045)
            container.layer?.backgroundColor = stripFill.cgColor
            let destructive: NSColor =
                model.isDark
                ? NSColor(srgbRed: 1.0, green: 0.35, blue: 0.32, alpha: 1)
                : NSColor(srgbRed: 0.85, green: 0.18, blue: 0.13, alpha: 1)
            let positive: NSColor =
                model.isDark
                ? .systemGreen
                : NSColor(srgbRed: 0.14, green: 0.54, blue: 0.24, alpha: 1)

            stopButton.contentTintColor = destructive
            stopButton.attributedTitle = NSAttributedString(
                string: String(localized: "Stop"),
                attributes: [.font: Self.stopFont, .foregroundColor: destructive]
            )

            if snapshot.state.isTerminal {
                titleLabel.textColor = snapshot.state == .stopped ? model.secondary : model.ink
                switch snapshot.state {
                case .done:
                    stateGlyphView.contentTintColor = positive
                    statusLabel.textColor = model.secondary
                case .failed:
                    stateGlyphView.contentTintColor = destructive
                    statusLabel.textColor = destructive
                case .stopped, .running, .waiting:
                    stateGlyphView.contentTintColor = model.secondary
                    statusLabel.textColor = model.secondary
                }
            } else {
                titleLabel.textColor = model.ink
                statusLabel.textColor = model.secondary
                arcSpinner.tint = model.isStopPending ? model.secondary : model.accent
                stateGlyphView.contentTintColor = .systemOrange
            }
        }
    }

    private func remainingFireInterval() -> TimeInterval? {
        guard isActive, !currentStopPending else { return nil }
        let now = CACurrentMediaTime()
        if scheduler.queuedBatch != nil {
            let elapsed = now - scheduler.displayedAt
            return max(0.2, TaskPhraseScheduler.minimumInterBatchDwell - elapsed)
        }
        guard scheduler.currentIndex + 1 < scheduler.currentBatch.count,
            let phrase = scheduler.displayedPhrase
        else { return nil }
        let dwell = TaskPhraseScheduler.dwellDuration(for: phrase)
        return max(0.2, dwell - (now - scheduler.displayedAt))
    }

    private func scheduleTimer(after interval: TimeInterval) {
        rotationTimer?.invalidate()
        guard window != nil else { return }
        let timer = Timer(timeInterval: max(0.2, interval), repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleTimerFired() }
        }
        RunLoop.main.add(timer, forMode: .common)
        rotationTimer = timer
    }

    private func handleTimerFired() {
        rotationTimer = nil
        guard isActive, !currentStopPending else { return }
        let update = scheduler.tick(now: CACurrentMediaTime())
        if let phrase = update.newPhrase {
            statusLabel.stringValue = phrase
            needsLayout = true
        }
        if let nextFire = update.nextFireIn {
            scheduleTimer(after: nextFire)
        }
    }

    private func cancelTimer() {
        rotationTimer?.invalidate()
        rotationTimer = nil
    }

    @objc private func stopTapped() {
        guard let model = layoutModel, let snapshot = model.state.snapshot,
            snapshot.state.isActive, snapshot.canStop, !model.isStopPending
        else { return }
        Task {
            await AssistantTaskStore.shared.requestStop(
                accountId: model.accountId,
                messageId: model.messageId
            )
        }
    }

    static func terminalDetail(for snapshot: AssistantTaskSnapshot) -> String {
        switch snapshot.state {
        case .done:
            if let summary = snapshot.resultSummary, !summary.isEmpty { return summary }
            return String(localized: "Done")
        case .failed:
            if let reason = snapshot.statusLine, !reason.isEmpty { return reason }
            return String(localized: "Failed")
        case .stopped:
            if let reason = snapshot.statusLine, !reason.isEmpty { return reason }
            return String(localized: "Stopped")
        case .running, .waiting:
            return ""
        }
    }

    private static func fallbackActiveLabel(for state: AssistantTaskState) -> String {
        switch state {
        case .waiting: String(localized: "Waiting…")
        case .running, .done, .stopped, .failed: String(localized: "Working…")
        }
    }
}

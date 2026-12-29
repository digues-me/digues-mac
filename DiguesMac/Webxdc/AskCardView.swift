import AppKit
import Chatmail
import SwiftUI

/// Measured layout and style for an inline `ask` v1 card inside a `ChatRowView`.
@MainActor
struct AskCardLayout {
    struct Palette {
        let primaryText: NSColor
        let secondaryText: NSColor
        let accent: NSColor
        let accentInk: NSColor
        let destructive: NSColor
        let isDark: Bool
    }

    let rect: CGRect
    let accountId: Int
    let messageId: Int
    let state: AskReducedState
    let draft: AskDraft
    let errorText: String?
    let expandedDetails: Set<String>
    let isResolvedExpanded: Bool
    let canSend: Bool
    let palette: Palette
    let reservedBatchPageHeight: CGFloat
    let statusText: String?
}

/// Native AppKit inline card for `webxdc-native` `ask` v1 messages (single-question and 2..4 batch cards).
@MainActor
final class AskCardView: NSView {
    static func minimumWidth(for maxWidth: CGFloat) -> CGFloat { min(260, max(0, maxWidth)) }

    static func cardWidth(for maxWidth: CGFloat) -> CGFloat {
        let clamped = max(0, maxWidth)
        return min(clamped, max(minimumWidth(for: clamped), 320))
    }

    static func statusText(for snapshot: AskSnapshot, pendingAction: AskPendingAction?) -> String? {
        if pendingAction != nil { return String(localized: "Sent") }
        switch snapshot.state {
        case .open: return nil
        case .answered: return String(localized: "Answered")
        case .cancelled: return String(localized: "Cancelled")
        case .expired: return String(localized: "Expired")
        }
    }

    static func isTextInputResponder(_ view: NSView) -> Bool {
        if view is AskTextView { return true }
        guard view is NSTextView else { return false }
        return sequence(first: view, next: \.superview).contains { $0 is AskCardView }
    }

    static func makePalette(isOutgoing: Bool, style: ChatRowStyle) -> AskCardLayout.Palette {
        let primaryText = isOutgoing ? style.outgoingText : style.incomingText
        let secondaryText = isOutgoing ? style.outgoingMeta : style.incomingMeta
        let accent = isOutgoing ? style.outgoingAccent : style.accent
        let accentInk = contrastingInk(over: accent, outgoingFill: style.outgoing, isOutgoing: isOutgoing)
        return AskCardLayout.Palette(
            primaryText: primaryText,
            secondaryText: secondaryText,
            accent: accent,
            accentInk: accentInk,
            destructive: .systemRed,
            isDark: style.isDark
        )
    }

    private static func contrastingInk(over accent: NSColor, outgoingFill: NSColor, isOutgoing: Bool) -> NSColor {
        guard let rgb = accent.usingColorSpace(.sRGB) else { return .white }
        if isOutgoing, rgb.redComponent > 0.99, rgb.greenComponent > 0.99, rgb.blueComponent > 0.99 {
            return outgoingFill
        }
        return NSColor(DiguesTheme.textColor(over: [Color(nsColor: rgb)]))
    }

    // MARK: - Metrics

    private static let horizontalInset: CGFloat = 2
    private static let titleFont = MacTypography.header
    private static let bodyFont = MacTypography.body
    private static let detailFont = MacTypography.body
    private static let optionTitleFont = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
    private static let optionDescriptionFont = MacTypography.chatListDate
    private static let batchQuestionTitleFont = MacTypography.chatHeaderTitle
    private static let counterFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
    private static let pagerFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
    private static let errorFont = MacTypography.chatListDate
    private static let singleButtonMinHeight: CGFloat = 36
    private static let submitButtonHeight: CGFloat = 34
    private static let cancelButtonHeight: CGFloat = 28
    private static let detailsToggleHeight: CGFloat = 20
    private static let detailsCollapsedMaxLines = 4
    private static let pagerBarHeight: CGFloat = 30
    private static let freeTextLineHeight: CGFloat = 18
    private static let freeTextVerticalPadding: CGFloat = 14

    // MARK: - Measurement

    static func measure(
        accountId: Int,
        messageId: Int,
        state: AskReducedState,
        draft: AskDraft,
        errorText: String?,
        expandedDetails: Set<String> = [],
        isResolvedExpanded: Bool = false,
        canSend: Bool,
        isOutgoing: Bool,
        at origin: CGPoint,
        maxWidth: CGFloat,
        style: ChatRowStyle
    ) -> AskCardLayout? {
        guard let snapshot = state.snapshot else { return nil }
        let width = cardWidth(for: maxWidth)
        let innerWidth = max(1, width - 2 * horizontalInset)
        let palette = makePalette(isOutgoing: isOutgoing, style: style)
        let isResolved = snapshot.state != .open || state.pendingAction != nil
        let isInteractive = canSend && snapshot.state == .open && state.pendingAction == nil
        var y: CGFloat = 0
        var reservedBatchHeight: CGFloat = 0

        if isResolved && !isResolvedExpanded {
            y = measureCompactResolved(snapshot: snapshot, pendingAction: state.pendingAction, width: innerWidth)
            return AskCardLayout(
                rect: CGRect(x: origin.x, y: origin.y, width: width, height: ceil(y)),
                accountId: accountId,
                messageId: messageId,
                state: state,
                draft: draft,
                errorText: errorText,
                expandedDetails: expandedDetails,
                isResolvedExpanded: false,
                canSend: canSend,
                palette: palette,
                reservedBatchPageHeight: 0,
                statusText: nil
            )
        }

        if let questions = snapshot.questions {
            if let title = snapshot.title {
                let titleW = isResolved ? max(1, innerWidth - 28) : innerWidth
                y += measureText(title, font: titleFont, width: titleW) + 8
            } else if isResolved {
                y += 22
            }
            if let submitted = submittedBatchAnswers(snapshot: snapshot, pendingAction: state.pendingAction) {
                y += measureBatchSummary(questions: questions, answers: submitted, width: innerWidth)
            } else if isInteractive {
                reservedBatchHeight =
                    questions.map { question in
                        measureBatchQuestionPage(
                            question: question,
                            freeText: draft.batchTexts[question.id] ?? "",
                            isDetailsExpanded: expandedDetails.contains("q:\(question.id)"),
                            width: innerWidth)
                    }.max() ?? 0
                y += reservedBatchHeight + 12 + pagerBarHeight + 4 + cancelButtonHeight
            }
        } else {
            y += measureSingleHeader(
                snapshot: snapshot,
                isDetailsExpanded: expandedDetails.contains("root"),
                hasCollapseButton: isResolved,
                width: innerWidth)
            if snapshot.selection == .single {
                y += 12 + measureSingleOptions(snapshot.options, width: innerWidth)
            } else {
                y += 10 + measureMultiOptions(snapshot.options, width: innerWidth)
            }
            if let submitted = submittedSingleText(snapshot: snapshot, pendingAction: state.pendingAction) {
                y += 10 + measureSubmittedText(submitted, width: innerWidth)
            } else if snapshot.allowFreeText, isInteractive {
                let overLimit = sanitizedCodePoints(draft.freeText) > AskReducer.maxAnswerTextCodePoints
                y +=
                    10
                    + measureFreeText(
                        draft.freeText, isSingle: snapshot.selection == .single, maxLines: 4,
                        overLimit: overLimit, width: innerWidth)
            }
            if snapshot.selection == .multiple, isInteractive {
                y += 8 + submitButtonHeight
            }
            if snapshot.kind == .question, isInteractive {
                y += 4 + cancelButtonHeight
            }
        }

        if let errorText, !errorText.isEmpty {
            y += 6 + measureText(errorText, font: errorFont, width: innerWidth)
        }

        return AskCardLayout(
            rect: CGRect(x: origin.x, y: origin.y, width: width, height: ceil(y)),
            accountId: accountId,
            messageId: messageId,
            state: state,
            draft: draft,
            errorText: errorText,
            expandedDetails: expandedDetails,
            isResolvedExpanded: isResolvedExpanded,
            canSend: canSend,
            palette: palette,
            reservedBatchPageHeight: ceil(reservedBatchHeight),
            statusText: statusText(for: snapshot, pendingAction: state.pendingAction)
        )
    }

    fileprivate static func measureText(_ text: String, font: NSFont, width: CGFloat, maxLines: Int = 0) -> CGFloat {
        let singleLine = ceil(font.ascender - font.descender + font.leading)
        guard !text.isEmpty else { return singleLine }
        let layout = ChatTextLayout(NSAttributedString(string: text, attributes: [.font: font]), width: max(1, width))
        let full = ceil(layout.size.height)
        if maxLines > 0 {
            return min(full, ceil(singleLine * CGFloat(maxLines)))
        }
        return full
    }

    private static func measureDetailsBox(_ details: String, isExpanded: Bool, width: CGFloat) -> CGFloat {
        let inner = max(1, width - 20)
        let collapsible = AskReducer.isDetailsCollapsible(details)
        let textHeight = measureText(
            details, font: detailFont, width: inner, maxLines: (collapsible && !isExpanded) ? detailsCollapsedMaxLines : 0)
        return textHeight + 16 + (collapsible ? 6 + detailsToggleHeight : 0)
    }

    fileprivate enum CompactOutcome {
        case positive(String)
        case destructive(String)
        case cancelled
        case expired
    }

    fileprivate static func compactHeading(for snapshot: AskSnapshot) -> String {
        if let title = snapshot.title { return title }
        if !snapshot.prompt.isEmpty { return snapshot.prompt }
        return snapshot.questions?.first?.prompt ?? ""
    }

    fileprivate static func compactOutcome(for snapshot: AskSnapshot, pendingAction: AskPendingAction?) -> CompactOutcome {
        if case .dismiss = pendingAction { return .cancelled }
        if snapshot.state == .cancelled { return .cancelled }
        if snapshot.state == .expired { return .expired }
        if let questions = snapshot.questions {
            let answers =
                snapshot.answers
                ?? {
                    if case .batchAnswer(_, let list) = pendingAction { return list }
                    return []
                }()
            let byId = Dictionary(uniqueKeysWithValues: answers.map { ($0.id, $0) })
            let summaries: [String] = questions.compactMap { q in
                guard let a = byId[q.id] else { return nil }
                let formatted = formattedBatchAnswer(question: q, answer: a)
                return formatted == "—" ? nil : formatted
            }
            let joined = summaries.joined(separator: " · ")
            return .positive(joined.isEmpty ? String(localized: "Answered") : joined)
        }
        let optionIds: [String] =
            snapshot.answer?.options
            ?? {
                if case .answer(let opts, _, _) = pendingAction { return opts }
                return []
            }()
        let freeText: String? =
            snapshot.answer?.text
            ?? {
                if case .answer(_, let text, _) = pendingAction { return text }
                return nil
            }()
        let chosenOpts = optionIds.compactMap { id in snapshot.options.first { $0.id == id } }
        let labels = chosenOpts.map(\.label).joined(separator: ", ")
        let parts = [labels, freeText ?? ""].filter { !$0.isEmpty }
        let text = parts.isEmpty ? String(localized: "Answered") : parts.joined(separator: " — ")
        if chosenOpts.count == 1 && chosenOpts[0].style == .destructive {
            return .destructive(text)
        }
        return .positive(text)
    }

    private static func measureCompactResolved(
        snapshot: AskSnapshot, pendingAction: AskPendingAction?, width: CGFloat
    ) -> CGFloat {
        let heading = compactHeading(for: snapshot)
        let titleH = measureText(heading, font: titleFont, width: max(1, width - 24), maxLines: 2)
        let outcomeText: String = {
            switch compactOutcome(for: snapshot, pendingAction: pendingAction) {
            case .positive(let t), .destructive(let t): return t
            case .cancelled: return String(localized: "Cancelled")
            case .expired: return String(localized: "Expired")
            }
        }()
        let outcomeH = measureText(outcomeText, font: bodyFont, width: max(1, width - 18), maxLines: 2)
        return titleH + 4 + outcomeH
    }

    private static func measureSingleHeader(
        snapshot: AskSnapshot, isDetailsExpanded: Bool, hasCollapseButton: Bool, width: CGFloat
    ) -> CGFloat {
        var y: CGFloat = 0
        let firstLineW = hasCollapseButton ? max(1, width - 28) : width
        if let title = snapshot.title {
            y += measureText(title, font: titleFont, width: firstLineW)
            y += 4 + measureText(snapshot.prompt, font: bodyFont, width: width)
        } else {
            y += measureText(snapshot.prompt, font: titleFont, width: firstLineW)
        }
        if let details = snapshot.details {
            y += 10 + measureDetailsBox(details, isExpanded: isDetailsExpanded, width: width)
        }
        return y
    }

    private static func measureSingleOptions(_ options: [AskOption], width: CGFloat) -> CGFloat {
        var y: CGFloat = 0
        for (index, option) in options.enumerated() {
            if index > 0 { y += 8 }
            y += measureSingleOption(option, width: width)
        }
        return y
    }

    fileprivate static func measureSingleOption(_ option: AskOption, width: CGFloat) -> CGFloat {
        let textWidth = max(1, width - 24 - 18)
        var content = measureText(option.label, font: optionTitleFont, width: textWidth)
        if let description = option.description {
            content += 2 + measureText(description, font: optionDescriptionFont, width: textWidth)
        }
        return max(singleButtonMinHeight, ceil(content) + 16)
    }

    private static func measureMultiOptions(_ options: [AskOption], width: CGFloat) -> CGFloat {
        var y: CGFloat = 0
        for (index, option) in options.enumerated() {
            y += measureMultiOption(option, width: width)
            if index < options.count - 1 { y += 0.5 }
        }
        return y
    }

    fileprivate static func measureMultiOption(_ option: AskOption, width: CGFloat) -> CGFloat {
        let textWidth = max(1, width - 32)
        var content = measureText(option.label, font: bodyFont, width: textWidth)
        if let description = option.description {
            content += 2 + measureText(description, font: optionDescriptionFont, width: textWidth)
        }
        return max(34, ceil(content) + 16)
    }

    private static func measureSubmittedText(_ text: String, width: CGFloat) -> CGFloat {
        let textWidth = max(1, width - 20 - 18)
        return max(32, measureText(text, font: detailFont, width: textWidth) + 16)
    }

    fileprivate static func measureFreeTextHeight(_ text: String, maxLines: Int, fieldWidth: CGFloat) -> CGFloat {
        let inner = max(1, fieldWidth - 18)
        let textHeight = text.isEmpty ? freeTextLineHeight : measureText(text, font: bodyFont, width: inner)
        let minHeight = freeTextLineHeight + freeTextVerticalPadding
        let maxHeight = CGFloat(maxLines) * freeTextLineHeight + freeTextVerticalPadding
        return min(maxHeight, max(minHeight, ceil(textHeight) + freeTextVerticalPadding))
    }

    private static func measureFreeText(
        _ text: String, isSingle: Bool, maxLines: Int, overLimit: Bool, width: CGFloat
    ) -> CGFloat {
        let fieldWidth = isSingle ? max(1, width - 40) : width
        var height = max(isSingle ? 32 : 0, measureFreeTextHeight(text, maxLines: maxLines, fieldWidth: fieldWidth))
        if overLimit {
            height += 4 + measureText("500/500", font: counterFont, width: width)
        }
        return height
    }

    private static func measureBatchQuestionPage(
        question: AskBatchQuestion, freeText: String, isDetailsExpanded: Bool, width: CGFloat
    ) -> CGFloat {
        var y: CGFloat = 0
        if let title = question.title {
            y += measureText(title, font: batchQuestionTitleFont, width: width) + 2
        }
        y += measureText(question.prompt, font: bodyFont, width: width)
        if let details = question.details {
            y += 8 + measureDetailsBox(details, isExpanded: isDetailsExpanded, width: width)
        }
        if question.selection == .single {
            y += 10 + measureSingleOptions(question.options, width: width)
        } else {
            y += 8 + measureMultiOptions(question.options, width: width)
        }
        if question.allowFreeText {
            let overLimit = sanitizedCodePoints(freeText) > AskReducer.maxBatchAnswerTextCodePoints
            y += 10 + measureFreeText(freeText, isSingle: false, maxLines: 3, overLimit: overLimit, width: width)
        }
        return y
    }

    private static func measureBatchSummary(
        questions: [AskBatchQuestion], answers: [AskBatchAnswer], width: CGFloat
    ) -> CGFloat {
        let byId = Dictionary(uniqueKeysWithValues: answers.map { ($0.id, $0) })
        let innerWidth = max(1, width - 20)
        var y: CGFloat = 0
        for (index, question) in questions.enumerated() {
            if index > 0 { y += 8 }
            let answer = byId[question.id]
            let joined = formattedBatchAnswer(question: question, answer: answer)
            let qHeight = measureText(question.title ?? question.prompt, font: optionDescriptionFont, width: innerWidth)
            let aHeight = measureText(joined, font: MacTypography.chatHeaderTitle, width: max(1, innerWidth - 16))
            y += qHeight + 2 + aHeight + 16
        }
        return y
    }

    fileprivate static func formattedBatchAnswer(question: AskBatchQuestion, answer: AskBatchAnswer?) -> String {
        let labels = (answer?.options ?? []).map { id in
            question.options.first { $0.id == id }?.label ?? id
        }
        let joined = [labels.joined(separator: ", "), answer?.text ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: " — ")
        return joined.isEmpty ? "—" : joined
    }

    fileprivate static func sanitizedCodePoints(_ raw: String) -> Int {
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return 0 }
        return AskTextSanitizer.sanitize(raw, maxCodePoints: Int.max, multiline: true)?.unicodeScalars.count ?? 0
    }

    private static func submittedSingleText(snapshot: AskSnapshot, pendingAction: AskPendingAction?) -> String? {
        if let text = snapshot.answer?.text { return text }
        if case .answer(_, let text, _) = pendingAction { return text }
        return nil
    }

    private static func submittedBatchAnswers(snapshot: AskSnapshot, pendingAction: AskPendingAction?) -> [AskBatchAnswer]? {
        if let answers = snapshot.answers { return answers }
        if case .batchAnswer(_, let answers) = pendingAction { return answers }
        return nil
    }

    // MARK: - Instance state

    private var config: AskCardLayout?
    private var currentKey: WebxdcStore.Key?
    private var currentSeq: Int?
    private var renderedStructure: StructureKey?
    private var isAdvancing = false
    private var advanceTask: Task<Void, Never>?
    var onEscapeFocus: (() -> Void)?

    private struct StructureKey: Equatable {
        let key: WebxdcStore.Key
        let seq: Int
        let state: AskCardState
        let hasPending: Bool
        let isInteractive: Bool
        let isResolvedExpanded: Bool
        let expandedDetails: Set<String>
        let activePage: Int
    }

    // Reusable UI subviews built for the current structure.
    private var compactResolvedView: AskCompactResolvedView?
    private var collapseCardButton: AskSymbolToggleButton?
    private var headerTitleLabel: NSTextField?
    private var headerPromptLabel: NSTextField?
    private var detailsBox: AskRoundedBox?
    private var detailsLabel: NSTextField?
    private var detailsToggleButton: AskInlineToggleButton?
    private var detailsIsCollapsible = false
    private var detailsIsExpanded = false
    private var batchTitleLabel: NSTextField?
    private var singleButtons: [AskSingleOptionButton] = []
    private var multiRows: [AskMultiOptionRowView] = []
    private var multiDividers: [NSView] = []
    private var cancelButton: AskCancelLinkButton?
    private var submittedBox: AskRoundedBox?
    private var submittedIcon: NSImageView?
    private var submittedLabel: NSTextField?
    private var summaryRows: [AskBatchSummaryRowView] = []
    private var freeTextInput: AskTextInputView?
    private var standaloneSendButton: AskCircleButton?
    private var overLimitLabel: NSTextField?
    private var multiSubmitButton: AskActionButton?
    private var pagerBar: AskBatchPagerBarView?
    private var errorLabel: NSTextField?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cancelAdvance() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    func teardown() {
        cancelAdvance()
        config = nil
        currentKey = nil
        currentSeq = nil
        renderedStructure = nil
    }

    private func cancelAdvance() {
        advanceTask?.cancel()
        advanceTask = nil
        isAdvancing = false
    }

    func configure(_ next: AskCardLayout) {
        let key = WebxdcStore.Key(accountId: next.accountId, messageId: next.messageId)
        guard let snapshot = next.state.snapshot else {
            teardown()
            clearSubviews()
            return
        }

        if currentKey != key || currentSeq != snapshot.seq {
            cancelAdvance()
            currentKey = key
            currentSeq = snapshot.seq
        }

        config = next
        let isInteractive = next.canSend && snapshot.state == .open && next.state.pendingAction == nil
        let activePage: Int
        if let questions = snapshot.questions, !questions.isEmpty {
            activePage = min(max(0, next.draft.currentPage), questions.count - 1)
        } else {
            activePage = 0
        }

        let structure = StructureKey(
            key: key,
            seq: snapshot.seq,
            state: snapshot.state,
            hasPending: next.state.pendingAction != nil,
            isInteractive: isInteractive,
            isResolvedExpanded: next.isResolvedExpanded,
            expandedDetails: next.expandedDetails,
            activePage: activePage
        )

        if renderedStructure != structure {
            renderedStructure = structure
            rebuildSubviews(for: next, snapshot: snapshot, isInteractive: isInteractive, activePage: activePage)
        }
        updateControlStates(for: next, snapshot: snapshot, isInteractive: isInteractive, activePage: activePage)
        applyColors()
        needsLayout = true
    }

    private func clearSubviews() {
        for subview in subviews { subview.removeFromSuperview() }
        compactResolvedView = nil
        collapseCardButton = nil
        headerTitleLabel = nil
        headerPromptLabel = nil
        detailsBox = nil
        detailsLabel = nil
        detailsToggleButton = nil
        detailsIsCollapsible = false
        detailsIsExpanded = false
        batchTitleLabel = nil
        singleButtons.removeAll()
        multiRows.removeAll()
        multiDividers.removeAll()
        cancelButton = nil
        submittedBox = nil
        submittedIcon = nil
        submittedLabel = nil
        summaryRows.removeAll()
        freeTextInput = nil
        standaloneSendButton = nil
        overLimitLabel = nil
        multiSubmitButton = nil
        pagerBar = nil
        errorLabel = nil
    }

    private func buildDetailsBox(_ details: String, detailKey: String, isExpanded: Bool) -> AskRoundedBox {
        let collapsible = AskReducer.isDetailsCollapsible(details)
        detailsIsCollapsible = collapsible
        detailsIsExpanded = isExpanded
        let box = AskRoundedBox(cornerRadius: 10)
        let label = makeWrappingLabel(details, font: Self.detailFont)
        if collapsible && !isExpanded {
            label.maximumNumberOfLines = Self.detailsCollapsedMaxLines
            label.lineBreakMode = .byTruncatingTail
        }
        box.addSubview(label)
        detailsLabel = label
        if collapsible {
            let toggle = AskInlineToggleButton(
                title: isExpanded ? String(localized: "Collapse") : String(localized: "Expand"),
                symbol: isExpanded ? "chevron.up" : "chevron.down"
            ) { [weak self] in
                self?.toggleDetails(detailKey: detailKey)
            }
            box.addSubview(toggle)
            detailsToggleButton = toggle
        }
        detailsBox = box
        return box
    }

    private func rebuildSubviews(
        for layout: AskCardLayout, snapshot: AskSnapshot, isInteractive: Bool, activePage: Int
    ) {
        clearSubviews()

        let isResolved = snapshot.state != .open || layout.state.pendingAction != nil
        if isResolved && !layout.isResolvedExpanded {
            let compact = AskCompactResolvedView(
                heading: Self.compactHeading(for: snapshot),
                outcome: Self.compactOutcome(for: snapshot, pendingAction: layout.state.pendingAction)
            ) { [weak self] in
                self?.toggleResolvedCard()
            }
            compactResolvedView = compact
            addSubview(compact)
            return
        }

        if isResolved {
            let collapseBtn = AskSymbolToggleButton(symbol: "chevron.up", accessibilityLabel: String(localized: "Collapse")) {
                [weak self] in
                self?.toggleResolvedCard()
            }
            collapseCardButton = collapseBtn
            addSubview(collapseBtn)
        }

        if let questions = snapshot.questions {
            if let title = snapshot.title {
                let label = makeWrappingLabel(title, font: Self.titleFont)
                batchTitleLabel = label
                addSubview(label)
            }
            if let submitted = Self.submittedBatchAnswers(snapshot: snapshot, pendingAction: layout.state.pendingAction) {
                let byId = Dictionary(uniqueKeysWithValues: submitted.map { ($0.id, $0) })
                for question in questions {
                    let row = AskBatchSummaryRowView(
                        title: question.title ?? question.prompt,
                        answer: Self.formattedBatchAnswer(question: question, answer: byId[question.id])
                    )
                    summaryRows.append(row)
                    addSubview(row)
                }
            } else if isInteractive, questions.indices.contains(activePage) {
                let question = questions[activePage]
                if let title = question.title {
                    let label = makeWrappingLabel(title, font: Self.batchQuestionTitleFont)
                    headerTitleLabel = label
                    addSubview(label)
                }
                let prompt = makeWrappingLabel(question.prompt, font: Self.bodyFont)
                headerPromptLabel = prompt
                addSubview(prompt)

                if let details = question.details {
                    let detailKey = "q:\(question.id)"
                    let box = buildDetailsBox(
                        details, detailKey: detailKey, isExpanded: layout.expandedDetails.contains(detailKey))
                    addSubview(box)
                }

                if question.selection == .single {
                    let leading = question.options.contains { $0.description != nil }
                    for option in question.options {
                        let button = AskSingleOptionButton(option: option, leadingAligned: leading) { [weak self] in
                            self?.handleBatchSingleTap(question: question, optionId: option.id)
                        }
                        singleButtons.append(button)
                        addSubview(button)
                    }
                } else {
                    for (index, option) in question.options.enumerated() {
                        let row = AskMultiOptionRowView(option: option) { [weak self] in
                            self?.toggleBatchMulti(questionId: question.id, optionId: option.id)
                        }
                        multiRows.append(row)
                        addSubview(row)
                        if index < question.options.count - 1 {
                            let divider = NSView()
                            divider.wantsLayer = true
                            multiDividers.append(divider)
                            addSubview(divider)
                        }
                    }
                }

                if question.allowFreeText {
                    let input = makeFreeTextInput(
                        initialText: layout.draft.batchTexts[question.id] ?? "",
                        submitsOnReturn: false
                    ) { [weak self] newText in
                        self?.updateBatchFreeText(questionId: question.id, text: newText)
                    }
                    freeTextInput = input
                    addSubview(input)

                    let counter = makeWrappingLabel("", font: Self.counterFont)
                    counter.isHidden = true
                    overLimitLabel = counter
                    addSubview(counter)
                }

                let bar = AskBatchPagerBarView(
                    onPrevious: { [weak self] in self?.stepBatchPage(by: -1) },
                    onNextPage: { [weak self] in self?.stepBatchPage(by: 1) },
                    onPrimaryAction: { [weak self] in self?.handleBatchPrimaryButton() }
                )
                pagerBar = bar
                addSubview(bar)

                let cancel = AskCancelLinkButton(title: String(localized: "Cancel")) { [weak self] in
                    self?.dismissCard()
                }
                cancelButton = cancel
                addSubview(cancel)
            }
        } else {
            if let title = snapshot.title {
                let titleLabel = makeWrappingLabel(title, font: Self.titleFont)
                headerTitleLabel = titleLabel
                addSubview(titleLabel)
                let promptLabel = makeWrappingLabel(snapshot.prompt, font: Self.bodyFont)
                headerPromptLabel = promptLabel
                addSubview(promptLabel)
            } else {
                let promptLabel = makeWrappingLabel(snapshot.prompt, font: Self.titleFont)
                headerPromptLabel = promptLabel
                addSubview(promptLabel)
            }

            if let details = snapshot.details {
                let box = buildDetailsBox(
                    details, detailKey: "root", isExpanded: layout.expandedDetails.contains("root"))
                addSubview(box)
            }

            if snapshot.selection == .single {
                let leading = snapshot.options.contains { $0.description != nil }
                for option in snapshot.options {
                    let button = AskSingleOptionButton(option: option, leadingAligned: leading) { [weak self] in
                        self?.handleSingleOptionTap(optionId: option.id)
                    }
                    singleButtons.append(button)
                    addSubview(button)
                }
            } else {
                for (index, option) in snapshot.options.enumerated() {
                    let row = AskMultiOptionRowView(option: option) { [weak self] in
                        self?.toggleSingleMulti(optionId: option.id)
                    }
                    multiRows.append(row)
                    addSubview(row)
                    if index < snapshot.options.count - 1 {
                        let divider = NSView()
                        divider.wantsLayer = true
                        multiDividers.append(divider)
                        addSubview(divider)
                    }
                }
            }

            if let submitted = Self.submittedSingleText(snapshot: snapshot, pendingAction: layout.state.pendingAction) {
                let box = AskRoundedBox(cornerRadius: 10)
                let icon = NSImageView()
                icon.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 10.5, weight: .bold))
                let label = makeWrappingLabel(submitted, font: Self.detailFont)
                box.addSubview(icon)
                box.addSubview(label)
                submittedBox = box
                submittedIcon = icon
                submittedLabel = label
                addSubview(box)
            } else if snapshot.allowFreeText, isInteractive {
                let isSingle = snapshot.selection == .single
                let input = makeFreeTextInput(
                    initialText: layout.draft.freeText,
                    submitsOnReturn: isSingle
                ) { [weak self] newText in
                    self?.updateSingleFreeText(text: newText)
                }
                input.onSubmitReturn = { [weak self] in self?.submitSingleStandaloneText() }
                freeTextInput = input
                addSubview(input)

                if isSingle {
                    let send = AskCircleButton(symbol: "arrow.up", accessibilityLabel: String(localized: "Send reply")) {
                        [weak self] in
                        self?.submitSingleStandaloneText()
                    }
                    standaloneSendButton = send
                    addSubview(send)
                }

                let counter = makeWrappingLabel("", font: Self.counterFont)
                counter.isHidden = true
                overLimitLabel = counter
                addSubview(counter)
            }

            if snapshot.selection == .multiple, isInteractive {
                let submit = AskActionButton(title: String(localized: "Send")) { [weak self] in
                    self?.submitSingleMulti()
                }
                multiSubmitButton = submit
                addSubview(submit)
            }

            if snapshot.kind == .question, isInteractive {
                let cancel = AskCancelLinkButton(title: String(localized: "Cancel")) { [weak self] in
                    self?.dismissCard()
                }
                cancelButton = cancel
                addSubview(cancel)
            }
        }

        let label = makeWrappingLabel(layout.errorText ?? "", font: Self.errorFont)
        label.isHidden = layout.errorText?.isEmpty != false
        errorLabel = label
        addSubview(label)
    }

    private func makeWrappingLabel(_ text: String, font: NSFont) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = font
        label.isSelectable = false
        label.drawsBackground = false
        label.isBezeled = false
        label.lineBreakMode = .byWordWrapping
        return label
    }

    private func makeFreeTextInput(
        initialText: String, submitsOnReturn: Bool, onChange: @escaping (String) -> Void
    ) -> AskTextInputView {
        let input = AskTextInputView(placeholder: String(localized: "Additional notes…"), font: Self.bodyFont)
        input.submitsOnReturn = submitsOnReturn
        input.setTextIfNotEditing(initialText)
        input.onTextChange = onChange
        input.onEscape = { [weak self] in self?.returnFocusFromTextField() }
        return input
    }

    private func returnFocusFromTextField() {
        if let onEscapeFocus {
            onEscapeFocus()
        } else {
            window?.makeFirstResponder(superview)
        }
    }

    private func updateControlStates(
        for layout: AskCardLayout, snapshot: AskSnapshot, isInteractive: Bool, activePage: Int
    ) {
        if let questions = snapshot.questions {
            if isInteractive, questions.indices.contains(activePage) {
                let question = questions[activePage]
                let selected = layout.draft.batchOptions[question.id] ?? []
                let interactiveNow = isInteractive && !isAdvancing
                if question.selection == .single {
                    for (button, option) in zip(singleButtons, question.options) {
                        button.update(
                            isSelected: selected.contains(option.id),
                            isInteractive: interactiveNow,
                            isDimmed: false,
                            palette: layout.palette)
                    }
                } else {
                    for (row, option) in zip(multiRows, question.options) {
                        row.update(
                            isChecked: selected.contains(option.id),
                            isInteractive: interactiveNow,
                            isDimmed: false,
                            palette: layout.palette)
                    }
                }
                if question.allowFreeText {
                    let rawText = layout.draft.batchTexts[question.id] ?? ""
                    freeTextInput?.setTextIfNotEditing(rawText)
                    let count = Self.sanitizedCodePoints(rawText)
                    let over = count > AskReducer.maxBatchAnswerTextCodePoints
                    overLimitLabel?.isHidden = !over
                    if over {
                        overLimitLabel?.stringValue = "\(count)/\(AskReducer.maxBatchAnswerTextCodePoints)"
                    }
                }
                let allAnswered = questions.allSatisfy { isBatchQuestionAnswered($0, draft: layout.draft) }
                pagerBar?.update(
                    currentPage: activePage,
                    totalPages: questions.count,
                    allAnswered: allAnswered,
                    palette: layout.palette)
            }
        } else {
            let selectedIds: Set<String> = {
                if let answer = snapshot.answer { return Set(answer.options) }
                if case .answer(let options, _, _) = layout.state.pendingAction { return Set(options) }
                return []
            }()
            let trimmedFreeText = layout.draft.freeText.trimmingCharacters(in: .whitespacesAndNewlines)
            let count = Self.sanitizedCodePoints(layout.draft.freeText)
            let isNoteTooLong = count > AskReducer.maxAnswerTextCodePoints

            if snapshot.selection == .single {
                for (button, option) in zip(singleButtons, snapshot.options) {
                    let isSelected = selectedIds.contains(option.id)
                    button.update(
                        isSelected: isSelected,
                        isInteractive: isInteractive && !isNoteTooLong,
                        isDimmed: !isInteractive && !isSelected,
                        palette: layout.palette)
                }
            } else {
                for (row, option) in zip(multiRows, snapshot.options) {
                    let isChecked =
                        isInteractive ? layout.draft.selectedOptions.contains(option.id) : selectedIds.contains(option.id)
                    row.update(
                        isChecked: isChecked,
                        isInteractive: isInteractive,
                        isDimmed: !isInteractive && !isChecked,
                        palette: layout.palette)
                }
            }

            if snapshot.allowFreeText, isInteractive {
                freeTextInput?.setTextIfNotEditing(layout.draft.freeText)
                let canSendStandalone = snapshot.selection == .single && !trimmedFreeText.isEmpty && !isNoteTooLong
                standaloneSendButton?.update(isEnabled: canSendStandalone, palette: layout.palette)
                overLimitLabel?.isHidden = !isNoteTooLong
                if isNoteTooLong {
                    overLimitLabel?.stringValue = "\(count)/\(AskReducer.maxAnswerTextCodePoints)"
                }
            }

            if snapshot.selection == .multiple, isInteractive {
                let ordered = snapshot.options.map(\.id).filter { layout.draft.selectedOptions.contains($0) }
                let canSubmit = !isNoteTooLong && (!ordered.isEmpty || (snapshot.allowFreeText && !trimmedFreeText.isEmpty))
                multiSubmitButton?.update(isEnabled: canSubmit, palette: layout.palette)
            }
        }

        let errorText = layout.errorText ?? ""
        errorLabel?.stringValue = errorText
        errorLabel?.isHidden = errorText.isEmpty
    }

    private func applyColors() {
        guard let layout = config else { return }
        let palette = layout.palette
        effectiveAppearance.performAsCurrentDrawingAppearance {
            compactResolvedView?.apply(palette: palette)
            collapseCardButton?.apply(tint: palette.secondaryText)
            batchTitleLabel?.textColor = palette.primaryText
            headerTitleLabel?.textColor =
                layout.state.snapshot?.isBatch == true ? palette.secondaryText : palette.primaryText
            headerPromptLabel?.textColor = palette.primaryText
            detailsBox?.fillColor = palette.secondaryText.withAlphaComponent(0.08)
            detailsLabel?.textColor = palette.primaryText.withAlphaComponent(0.9)
            detailsToggleButton?.apply(tint: palette.accent)
            cancelButton?.apply(tint: palette.secondaryText)
            submittedBox?.fillColor = palette.accent.withAlphaComponent(0.10)
            submittedIcon?.contentTintColor = palette.accent
            submittedLabel?.textColor = palette.primaryText
            overLimitLabel?.textColor = palette.destructive
            errorLabel?.textColor = palette.destructive
            let dividerColor = palette.secondaryText.withAlphaComponent(0.24).cgColor
            for divider in multiDividers { divider.layer?.backgroundColor = dividerColor }
            freeTextInput?.apply(palette: palette)
            for row in summaryRows { row.apply(palette: palette) }
            for button in singleButtons { button.refreshAppearance() }
            for row in multiRows { row.refreshAppearance() }
            standaloneSendButton?.refreshAppearance()
            multiSubmitButton?.refreshAppearance()
            pagerBar?.refreshAppearance()
        }
    }

    // MARK: - Layout

    override func layout() {
        super.layout()
        guard let layout = config, let snapshot = layout.state.snapshot else { return }
        let x = Self.horizontalInset
        let width = max(1, bounds.width - 2 * Self.horizontalInset)
        var y: CGFloat = 0

        if let compactResolvedView {
            compactResolvedView.frame = CGRect(x: x, y: 0, width: width, height: bounds.height)
            return
        }

        let hasCollapse = collapseCardButton != nil
        if let collapseCardButton {
            collapseCardButton.frame = CGRect(x: x + width - 24, y: 0, width: 24, height: 22)
        }

        if let questions = snapshot.questions {
            if let batchTitleLabel {
                let titleW = hasCollapse ? max(1, width - 28) : width
                let h = Self.measureText(batchTitleLabel.stringValue, font: Self.titleFont, width: titleW)
                batchTitleLabel.frame = CGRect(x: x, y: y, width: titleW, height: h)
                y += h + 8
            } else if hasCollapse {
                y += 22
            }
            if !summaryRows.isEmpty {
                for (index, row) in summaryRows.enumerated() {
                    if index > 0 { y += 8 }
                    let h = row.height(for: width)
                    row.frame = CGRect(x: x, y: y, width: width, height: h)
                    y += h
                }
            } else if let pagerBar {
                let pageStartY = y
                let activePage = min(max(0, layout.draft.currentPage), max(0, questions.count - 1))
                if questions.indices.contains(activePage) {
                    let question = questions[activePage]
                    if let headerTitleLabel {
                        let h = Self.measureText(headerTitleLabel.stringValue, font: Self.batchQuestionTitleFont, width: width)
                        headerTitleLabel.frame = CGRect(x: x, y: y, width: width, height: h)
                        y += h + 2
                    }
                    if let headerPromptLabel {
                        let h = Self.measureText(headerPromptLabel.stringValue, font: Self.bodyFont, width: width)
                        headerPromptLabel.frame = CGRect(x: x, y: y, width: width, height: h)
                        y += h
                    }
                    if let detailsBox, let detailsLabel {
                        y += 8
                        y = layoutDetailsBox(detailsBox, label: detailsLabel, at: CGPoint(x: x, y: y), width: width)
                    }
                    if question.selection == .single {
                        y += 10
                        y = layoutSingleButtons(question.options, at: CGPoint(x: x, y: y), width: width)
                    } else {
                        y += 8
                        y = layoutMultiRows(question.options, at: CGPoint(x: x, y: y), width: width)
                    }
                    if let freeTextInput {
                        y += 10
                        let text = layout.draft.batchTexts[question.id] ?? ""
                        let h = Self.measureFreeTextHeight(text, maxLines: 3, fieldWidth: width)
                        freeTextInput.frame = CGRect(x: x, y: y, width: width, height: h)
                        y += h
                        if let overLimitLabel, !overLimitLabel.isHidden {
                            let ch = Self.measureText(overLimitLabel.stringValue, font: Self.counterFont, width: width)
                            overLimitLabel.frame = CGRect(x: x, y: y + 4, width: width, height: ch)
                            y += 4 + ch
                        }
                    }
                }
                // Pin pager bar below the reserved tallest page height so paging never shifts chat history.
                let pagerTop = max(y, pageStartY + layout.reservedBatchPageHeight) + 12
                pagerBar.frame = CGRect(x: x, y: pagerTop, width: width, height: Self.pagerBarHeight)
                y = pagerBar.frame.maxY
                if let cancelButton {
                    y += 4
                    cancelButton.frame = CGRect(x: x, y: y, width: width, height: Self.cancelButtonHeight)
                    y = cancelButton.frame.maxY
                }
            }
        } else {
            let firstLineW = hasCollapse ? max(1, width - 28) : width
            if let headerTitleLabel, let headerPromptLabel {
                let th = Self.measureText(headerTitleLabel.stringValue, font: Self.titleFont, width: firstLineW)
                headerTitleLabel.frame = CGRect(x: x, y: y, width: firstLineW, height: th)
                y += th + 4
                let ph = Self.measureText(headerPromptLabel.stringValue, font: Self.bodyFont, width: width)
                headerPromptLabel.frame = CGRect(x: x, y: y, width: width, height: ph)
                y += ph
            } else if let headerPromptLabel {
                let ph = Self.measureText(headerPromptLabel.stringValue, font: Self.titleFont, width: firstLineW)
                headerPromptLabel.frame = CGRect(x: x, y: y, width: firstLineW, height: ph)
                y += ph
            }
            if let detailsBox, let detailsLabel {
                y += 10
                y = layoutDetailsBox(detailsBox, label: detailsLabel, at: CGPoint(x: x, y: y), width: width)
            }
            if snapshot.selection == .single {
                y += 12
                y = layoutSingleButtons(snapshot.options, at: CGPoint(x: x, y: y), width: width)
            } else {
                y += 10
                y = layoutMultiRows(snapshot.options, at: CGPoint(x: x, y: y), width: width)
            }
            if let submittedBox, let submittedIcon, let submittedLabel {
                y += 10
                let textWidth = max(1, width - 20 - 18)
                let th = Self.measureText(submittedLabel.stringValue, font: Self.detailFont, width: textWidth)
                let boxH = max(32, th + 16)
                submittedBox.frame = CGRect(x: x, y: y, width: width, height: boxH)
                submittedIcon.frame = CGRect(x: 10, y: 10, width: 12, height: 12)
                submittedLabel.frame = CGRect(x: 28, y: 8, width: textWidth, height: th)
                y = submittedBox.frame.maxY
            } else if let freeTextInput {
                y += 10
                let isSingle = snapshot.selection == .single
                let fieldWidth = isSingle ? max(1, width - 40) : width
                let fieldH = Self.measureFreeTextHeight(layout.draft.freeText, maxLines: 4, fieldWidth: fieldWidth)
                let rowH = max(isSingle ? 32 : 0, fieldH)
                freeTextInput.frame = CGRect(x: x, y: y + (rowH - fieldH), width: fieldWidth, height: fieldH)
                if let standaloneSendButton {
                    standaloneSendButton.frame = CGRect(x: x + width - 32, y: y + rowH - 32, width: 32, height: 32)
                }
                y += rowH
                if let overLimitLabel, !overLimitLabel.isHidden {
                    let ch = Self.measureText(overLimitLabel.stringValue, font: Self.counterFont, width: width)
                    overLimitLabel.frame = CGRect(x: x, y: y + 4, width: width, height: ch)
                    y += 4 + ch
                }
            }
            if let multiSubmitButton {
                y += 8
                multiSubmitButton.frame = CGRect(x: x, y: y, width: width, height: Self.submitButtonHeight)
                y = multiSubmitButton.frame.maxY
            }
            if let cancelButton {
                y += 4
                cancelButton.frame = CGRect(x: x, y: y, width: width, height: Self.cancelButtonHeight)
                y = cancelButton.frame.maxY
            }
        }

        if let errorLabel, !errorLabel.isHidden {
            let eh = Self.measureText(errorLabel.stringValue, font: Self.errorFont, width: width)
            errorLabel.frame = CGRect(x: x, y: y + 6, width: width, height: eh)
        }
    }

    private func layoutDetailsBox(
        _ box: AskRoundedBox, label: NSTextField, at origin: CGPoint, width: CGFloat
    ) -> CGFloat {
        let inner = max(1, width - 20)
        let maxLines = (detailsIsCollapsible && !detailsIsExpanded) ? Self.detailsCollapsedMaxLines : 0
        let h = Self.measureText(label.stringValue, font: Self.detailFont, width: inner, maxLines: maxLines)
        var boxHeight = h + 16
        label.frame = CGRect(x: 10, y: 8, width: inner, height: h)
        if let toggle = detailsToggleButton {
            toggle.frame = CGRect(x: 10, y: 8 + h + 6, width: inner, height: Self.detailsToggleHeight)
            boxHeight += 6 + Self.detailsToggleHeight
        }
        box.frame = CGRect(x: origin.x, y: origin.y, width: width, height: boxHeight)
        return box.frame.maxY
    }

    private func toggleDetails(detailKey: String) {
        guard let layout = config else { return }
        AskStore.shared.toggleDetailsExpanded(
            accountId: layout.accountId, messageId: layout.messageId, detailKey: detailKey)
    }

    private func toggleResolvedCard() {
        guard let layout = config else { return }
        AskStore.shared.toggleResolvedCardExpanded(accountId: layout.accountId, messageId: layout.messageId)
    }

    private func dismissCard() {
        guard let layout = config, let snapshot = layout.state.snapshot else { return }
        let accountId = layout.accountId
        let messageId = layout.messageId
        let expectedSeq = snapshot.seq
        Task {
            await AskStore.shared.dismiss(accountId: accountId, messageId: messageId, expectedSeq: expectedSeq)
        }
    }

    private func layoutSingleButtons(_ options: [AskOption], at origin: CGPoint, width: CGFloat) -> CGFloat {
        var y = origin.y
        for (index, (button, option)) in zip(singleButtons, options).enumerated() {
            if index > 0 { y += 8 }
            let h = Self.measureSingleOption(option, width: width)
            button.frame = CGRect(x: origin.x, y: y, width: width, height: h)
            y += h
        }
        return y
    }

    private func layoutMultiRows(_ options: [AskOption], at origin: CGPoint, width: CGFloat) -> CGFloat {
        var y = origin.y
        for (index, (row, option)) in zip(multiRows, options).enumerated() {
            let h = Self.measureMultiOption(option, width: width)
            row.frame = CGRect(x: origin.x, y: y, width: width, height: h)
            y += h
            if index < multiDividers.count {
                multiDividers[index].frame = CGRect(x: origin.x + 32, y: y, width: max(0, width - 32), height: 0.5)
                y += 0.5
            }
        }
        return y
    }

    // MARK: - Actions

    private func handleSingleOptionTap(optionId: String) {
        guard let layout = config, let snapshot = layout.state.snapshot else { return }
        let draft = AskStore.shared.draft(accountId: layout.accountId, messageId: layout.messageId, seq: snapshot.seq)
        let trimmed = draft.freeText.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = snapshot.allowFreeText && !trimmed.isEmpty ? draft.freeText : nil
        submitSingle(options: [optionId], text: text)
    }

    private func toggleSingleMulti(optionId: String) {
        guard let layout = config, let snapshot = layout.state.snapshot else { return }
        var draft = AskStore.shared.draft(accountId: layout.accountId, messageId: layout.messageId, seq: snapshot.seq)
        if draft.selectedOptions.contains(optionId) {
            draft.selectedOptions.remove(optionId)
        } else {
            draft.selectedOptions.insert(optionId)
        }
        AskStore.shared.setDraft(draft, accountId: layout.accountId, messageId: layout.messageId)
    }

    private func updateSingleFreeText(text: String) {
        guard let layout = config, let snapshot = layout.state.snapshot else { return }
        var draft = AskStore.shared.draft(accountId: layout.accountId, messageId: layout.messageId, seq: snapshot.seq)
        guard draft.freeText != text else { return }
        draft.freeText = text
        AskStore.shared.setDraft(draft, accountId: layout.accountId, messageId: layout.messageId)
    }

    private func submitSingleStandaloneText() {
        guard let layout = config, let snapshot = layout.state.snapshot,
            snapshot.selection == .single, snapshot.allowFreeText
        else { return }
        let draft = AskStore.shared.draft(accountId: layout.accountId, messageId: layout.messageId, seq: snapshot.seq)
        let trimmed = draft.freeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, Self.sanitizedCodePoints(draft.freeText) <= AskReducer.maxAnswerTextCodePoints else {
            return
        }
        submitSingle(options: [], text: draft.freeText)
    }

    private func submitSingleMulti() {
        guard let layout = config, let snapshot = layout.state.snapshot else { return }
        let draft = AskStore.shared.draft(accountId: layout.accountId, messageId: layout.messageId, seq: snapshot.seq)
        let ordered = snapshot.options.map(\.id).filter { draft.selectedOptions.contains($0) }
        let trimmed = draft.freeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.sanitizedCodePoints(draft.freeText) <= AskReducer.maxAnswerTextCodePoints,
            !ordered.isEmpty || (snapshot.allowFreeText && !trimmed.isEmpty)
        else { return }
        submitSingle(options: ordered, text: snapshot.allowFreeText && !trimmed.isEmpty ? draft.freeText : nil)
    }

    private func submitSingle(options: [String], text: String?) {
        guard let layout = config, let snapshot = layout.state.snapshot else { return }
        let accountId = layout.accountId
        let messageId = layout.messageId
        let expectedSeq = snapshot.seq
        Task {
            await AskStore.shared.submitAnswer(
                accountId: accountId, messageId: messageId, expectedSeq: expectedSeq, options: options, text: text)
        }
    }

    private func isBatchQuestionAnswered(_ question: AskBatchQuestion, draft: AskDraft) -> Bool {
        let opts = draft.batchOptions[question.id] ?? []
        let textCount = Self.sanitizedCodePoints(draft.batchTexts[question.id] ?? "")
        if textCount > AskReducer.maxBatchAnswerTextCodePoints { return false }
        return !opts.isEmpty || (question.allowFreeText && textCount > 0)
    }

    private func handleBatchSingleTap(question: AskBatchQuestion, optionId: String) {
        guard let layout = config, let snapshot = layout.state.snapshot, let questions = snapshot.questions else { return }
        var draft = AskStore.shared.draft(accountId: layout.accountId, messageId: layout.messageId, seq: snapshot.seq)
        let wasAnswered = isBatchQuestionAnswered(question, draft: draft)
        let existing = draft.batchOptions[question.id] ?? []
        if question.allowFreeText && existing.contains(optionId) {
            draft.batchOptions[question.id] = []
            AskStore.shared.setDraft(draft, accountId: layout.accountId, messageId: layout.messageId)
            return
        }

        draft.batchOptions[question.id] = [optionId]
        AskStore.shared.setDraft(draft, accountId: layout.accountId, messageId: layout.messageId)

        let activePage = min(max(0, draft.currentPage), max(0, questions.count - 1))
        let shouldAutoAdvance =
            !question.allowFreeText
            && !wasAnswered
            && !NSWorkspace.shared.isVoiceOverEnabled
            && activePage < questions.count - 1
        guard shouldAutoAdvance else { return }

        isAdvancing = true
        advanceTask?.cancel()
        let nextPage = activePage + 1
        let expectedKey = WebxdcStore.Key(accountId: layout.accountId, messageId: layout.messageId)
        let expectedSeq = snapshot.seq
        advanceTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard let self, !Task.isCancelled, self.currentKey == expectedKey, self.currentSeq == expectedSeq else {
                self?.isAdvancing = false
                return
            }
            var nextDraft = AskStore.shared.draft(
                accountId: expectedKey.accountId, messageId: expectedKey.messageId, seq: expectedSeq)
            nextDraft.currentPage = nextPage
            AskStore.shared.setDraft(nextDraft, accountId: expectedKey.accountId, messageId: expectedKey.messageId)
            self.isAdvancing = false
        }
    }

    private func toggleBatchMulti(questionId: String, optionId: String) {
        guard let layout = config, let snapshot = layout.state.snapshot else { return }
        var draft = AskStore.shared.draft(accountId: layout.accountId, messageId: layout.messageId, seq: snapshot.seq)
        var selected = draft.batchOptions[questionId] ?? []
        if selected.contains(optionId) {
            selected.remove(optionId)
        } else {
            selected.insert(optionId)
        }
        draft.batchOptions[questionId] = selected
        AskStore.shared.setDraft(draft, accountId: layout.accountId, messageId: layout.messageId)
    }

    private func updateBatchFreeText(questionId: String, text: String) {
        guard let layout = config, let snapshot = layout.state.snapshot else { return }
        var draft = AskStore.shared.draft(accountId: layout.accountId, messageId: layout.messageId, seq: snapshot.seq)
        guard (draft.batchTexts[questionId] ?? "") != text else { return }
        draft.batchTexts[questionId] = text
        AskStore.shared.setDraft(draft, accountId: layout.accountId, messageId: layout.messageId)
    }

    private func stepBatchPage(by delta: Int) {
        guard let layout = config, let snapshot = layout.state.snapshot, let questions = snapshot.questions else { return }
        let current = min(max(0, layout.draft.currentPage), max(0, questions.count - 1))
        goToBatchPage(current + delta, total: questions.count)
    }

    private func goToBatchPage(_ target: Int, total: Int) {
        guard let layout = config, let snapshot = layout.state.snapshot else { return }
        let clamped = min(max(0, target), max(0, total - 1))
        var draft = AskStore.shared.draft(accountId: layout.accountId, messageId: layout.messageId, seq: snapshot.seq)
        guard draft.currentPage != clamped else { return }
        cancelAdvance()
        draft.currentPage = clamped
        AskStore.shared.setDraft(draft, accountId: layout.accountId, messageId: layout.messageId)
    }

    private func handleBatchPrimaryButton() {
        guard let layout = config, let snapshot = layout.state.snapshot, let questions = snapshot.questions else { return }
        let draft = AskStore.shared.draft(accountId: layout.accountId, messageId: layout.messageId, seq: snapshot.seq)
        let activePage = min(max(0, draft.currentPage), max(0, questions.count - 1))
        if let firstMissing = questions.firstIndex(where: { !isBatchQuestionAnswered($0, draft: draft) }) {
            if let nextMissing = questions.indices.first(where: {
                $0 > activePage && !isBatchQuestionAnswered(questions[$0], draft: draft)
            }) {
                goToBatchPage(nextMissing, total: questions.count)
            } else {
                goToBatchPage(firstMissing, total: questions.count)
            }
            return
        }

        let builtAnswers: [AskBatchAnswer] = questions.map { question in
            let selected = draft.batchOptions[question.id] ?? []
            let ordered = question.options.map(\.id).filter { selected.contains($0) }
            let rawText = draft.batchTexts[question.id] ?? ""
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            return AskBatchAnswer(
                id: question.id,
                options: ordered,
                text: question.allowFreeText && !trimmed.isEmpty ? rawText : nil
            )
        }
        let accountId = layout.accountId
        let messageId = layout.messageId
        let expectedSeq = snapshot.seq
        Task {
            await AskStore.shared.submitBatchAnswer(
                accountId: accountId, messageId: messageId, expectedSeq: expectedSeq, answers: builtAnswers)
        }
    }

    isolated deinit {
        advanceTask?.cancel()
    }
}

// MARK: - Subviews

@MainActor
private final class AskRoundedBox: NSView {
    var fillColor: NSColor = .clear { didSet { refreshColor() } }
    private let radius: CGFloat
    override var isFlipped: Bool { true }

    init(cornerRadius: CGFloat) {
        radius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColor()
    }

    private func refreshColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = fillColor.cgColor
        }
    }
}

@MainActor
private final class AskSingleOptionButton: NSView {
    private let option: AskOption
    private let leadingAligned: Bool
    private let onTap: () -> Void
    private let checkmark = NSImageView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let descriptionLabel: NSTextField?
    private var isSelected = false
    private var isInteractive = true
    private var isDimmed = false
    private var isPressed = false
    private var palette: AskCardLayout.Palette?
    override var isFlipped: Bool { true }

    init(option: AskOption, leadingAligned: Bool, onTap: @escaping () -> Void) {
        self.option = option
        self.leadingAligned = leadingAligned
        self.onTap = onTap
        if let description = option.description {
            let label = NSTextField(wrappingLabelWithString: description)
            label.font = MacTypography.chatListDate
            label.isSelectable = false
            label.drawsBackground = false
            label.isBezeled = false
            label.lineBreakMode = .byWordWrapping
            label.alignment = .left
            descriptionLabel = label
        } else {
            descriptionLabel = nil
        }
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous

        checkmark.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .bold))
        checkmark.isHidden = true
        addSubview(checkmark)

        titleLabel.stringValue = option.label
        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.isSelectable = false
        titleLabel.drawsBackground = false
        titleLabel.isBezeled = false
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.alignment = leadingAligned ? .left : .center
        addSubview(titleLabel)
        if let descriptionLabel { addSubview(descriptionLabel) }

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(
            option.description.map { "\(option.label), \($0)" } ?? option.label)
    }

    required init?(coder: NSCoder) { nil }

    func update(isSelected: Bool, isInteractive: Bool, isDimmed: Bool, palette: AskCardLayout.Palette) {
        self.isSelected = isSelected
        self.isInteractive = isInteractive
        self.isDimmed = isDimmed
        self.palette = palette
        checkmark.isHidden = !isSelected
        alphaValue = isDimmed ? 0.45 : (isPressed ? 0.72 : 1)
        setAccessibilityEnabled(isInteractive)
        setAccessibilitySelected(isSelected)
        refreshAppearance()
        needsLayout = true
    }

    func refreshAppearance() {
        guard let palette else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let fill: NSColor
            let labelColor: NSColor
            if isSelected {
                fill =
                    option.style == .destructive
                    ? palette.destructive.withAlphaComponent(0.18)
                    : palette.accent.withAlphaComponent(0.18)
                labelColor = option.style == .destructive ? palette.destructive : palette.accent
            } else {
                switch option.style {
                case .primary:
                    fill = palette.accent
                    labelColor = palette.accentInk
                case .destructive:
                    fill = palette.destructive.withAlphaComponent(0.12)
                    labelColor = palette.destructive
                case .default:
                    fill = palette.secondaryText.withAlphaComponent(0.12)
                    labelColor = palette.primaryText
                }
            }
            let descColor =
                !isSelected && option.style == .primary
                ? palette.accentInk.withAlphaComponent(0.8) : palette.secondaryText
            layer?.backgroundColor = fill.cgColor
            titleLabel.textColor = labelColor
            checkmark.contentTintColor = labelColor
            descriptionLabel?.textColor = descColor
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isInteractive { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func layout() {
        super.layout()
        let paddingX: CGFloat = 12
        let checkWidth: CGFloat = isSelected ? 18 : 0
        let textWidth = max(1, bounds.width - 2 * paddingX - checkWidth)
        let titleHeight = ceil(
            ChatTextLayout(
                NSAttributedString(string: option.label, attributes: [.font: titleLabel.font!]),
                width: textWidth
            ).size.height)
        let descHeight: CGFloat =
            if let description = option.description, let font = descriptionLabel?.font {
                ceil(
                    ChatTextLayout(
                        NSAttributedString(string: description, attributes: [.font: font]),
                        width: textWidth
                    ).size.height)
            } else {
                0
            }
        let totalTextHeight = titleHeight + (descHeight > 0 ? 2 + descHeight : 0)
        let startY = floor((bounds.height - totalTextHeight) / 2)

        if leadingAligned {
            if isSelected {
                checkmark.frame = CGRect(x: paddingX, y: floor((bounds.height - 13) / 2), width: 13, height: 13)
            }
            let textX = paddingX + checkWidth
            titleLabel.frame = CGRect(x: textX, y: startY, width: textWidth, height: titleHeight)
            descriptionLabel?.frame = CGRect(x: textX, y: startY + titleHeight + 2, width: textWidth, height: descHeight)
        } else {
            let naturalWidth = ceil(
                ChatTextLayout(
                    NSAttributedString(string: option.label, attributes: [.font: titleLabel.font!]),
                    width: textWidth
                ).size.width)
            let groupWidth = min(bounds.width - 2 * paddingX, checkWidth + naturalWidth)
            let groupX = floor((bounds.width - groupWidth) / 2)
            if isSelected {
                checkmark.frame = CGRect(x: groupX, y: floor((bounds.height - 13) / 2), width: 13, height: 13)
            }
            titleLabel.frame = CGRect(x: groupX + checkWidth, y: startY, width: groupWidth - checkWidth, height: titleHeight)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isInteractive else { return }
        isPressed = true
        alphaValue = 0.72
    }

    override func mouseUp(with event: NSEvent) {
        guard isInteractive else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        alphaValue = isDimmed ? 0.45 : 1
        if inside { onTap() }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isInteractive else { return false }
        onTap()
        return true
    }
}

@MainActor
private final class AskMultiOptionRowView: NSView {
    private let option: AskOption
    private let onToggle: () -> Void
    private let boxView = NSView()
    private let checkIcon = NSImageView()
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let descriptionLabel: NSTextField?
    private var isChecked = false
    private var isInteractive = true
    private var isDimmed = false
    private var palette: AskCardLayout.Palette?
    override var isFlipped: Bool { true }

    init(option: AskOption, onToggle: @escaping () -> Void) {
        self.option = option
        self.onToggle = onToggle
        if let description = option.description {
            let label = NSTextField(wrappingLabelWithString: description)
            label.font = MacTypography.chatListDate
            label.isSelectable = false
            label.drawsBackground = false
            label.isBezeled = false
            label.lineBreakMode = .byWordWrapping
            descriptionLabel = label
        } else {
            descriptionLabel = nil
        }
        super.init(frame: .zero)
        wantsLayer = true

        boxView.wantsLayer = true
        boxView.layer?.cornerRadius = 6
        boxView.layer?.cornerCurve = .continuous
        boxView.layer?.borderWidth = 1.5
        addSubview(boxView)

        checkIcon.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .bold))
        checkIcon.isHidden = true
        boxView.addSubview(checkIcon)

        titleLabel.stringValue = option.label
        titleLabel.font = MacTypography.body
        titleLabel.isSelectable = false
        titleLabel.drawsBackground = false
        titleLabel.isBezeled = false
        titleLabel.lineBreakMode = .byWordWrapping
        addSubview(titleLabel)
        if let descriptionLabel { addSubview(descriptionLabel) }

        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilityLabel(option.description.map { "\(option.label), \($0)" } ?? option.label)
    }

    required init?(coder: NSCoder) { nil }

    func update(isChecked: Bool, isInteractive: Bool, isDimmed: Bool, palette: AskCardLayout.Palette) {
        self.isChecked = isChecked
        self.isInteractive = isInteractive
        self.isDimmed = isDimmed
        self.palette = palette
        checkIcon.isHidden = !isChecked
        alphaValue = isDimmed ? 0.45 : 1
        setAccessibilityEnabled(isInteractive)
        setAccessibilityValue(isChecked ? 1 : 0)
        refreshAppearance()
    }

    func refreshAppearance() {
        guard let palette else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            boxView.layer?.borderColor = (isChecked ? palette.accent : palette.secondaryText.withAlphaComponent(0.6)).cgColor
            boxView.layer?.backgroundColor = (isChecked ? palette.accent : .clear).cgColor
            checkIcon.contentTintColor = palette.accentInk
            titleLabel.textColor = palette.primaryText
            descriptionLabel?.textColor = palette.secondaryText
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isInteractive { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func layout() {
        super.layout()
        let controlSize: CGFloat = 20
        let textX: CGFloat = 32
        let textWidth = max(1, bounds.width - textX)
        let titleHeight = ceil(
            ChatTextLayout(
                NSAttributedString(string: option.label, attributes: [.font: titleLabel.font!]),
                width: textWidth
            ).size.height)
        let descHeight: CGFloat =
            if let description = option.description, let font = descriptionLabel?.font {
                ceil(
                    ChatTextLayout(
                        NSAttributedString(string: description, attributes: [.font: font]),
                        width: textWidth
                    ).size.height)
            } else {
                0
            }
        let totalHeight = titleHeight + (descHeight > 0 ? 2 + descHeight : 0)
        let startY = floor((bounds.height - totalHeight) / 2)
        let boxY = option.description == nil ? floor((bounds.height - controlSize) / 2) : startY + 1
        boxView.frame = CGRect(x: 0, y: boxY, width: controlSize, height: controlSize)
        checkIcon.frame = CGRect(x: 4, y: 4, width: 12, height: 12)
        titleLabel.frame = CGRect(x: textX, y: startY, width: textWidth, height: titleHeight)
        descriptionLabel?.frame = CGRect(x: textX, y: startY + titleHeight + 2, width: textWidth, height: descHeight)
    }

    override func mouseDown(with event: NSEvent) {
        guard isInteractive else { return }
        alphaValue = 0.72
    }

    override func mouseUp(with event: NSEvent) {
        guard isInteractive else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        alphaValue = isDimmed ? 0.45 : 1
        if inside { onToggle() }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isInteractive else { return false }
        onToggle()
        return true
    }
}

@MainActor
private final class AskActionButton: NSView {
    private let titleLabel = NSTextField(labelWithString: "")
    private let onTap: () -> Void
    private var isEnabled = true
    private var useAccentStyle = true
    private var palette: AskCardLayout.Palette?
    override var isFlipped: Bool { true }

    init(title: String, cornerRadius: CGFloat = 10, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        titleLabel.stringValue = title
        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.alignment = .center
        titleLabel.drawsBackground = false
        titleLabel.isBezeled = false
        titleLabel.isSelectable = false
        addSubview(titleLabel)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }

    required init?(coder: NSCoder) { nil }

    func update(title: String? = nil, isEnabled: Bool, useAccentStyle: Bool = true, palette: AskCardLayout.Palette) {
        if let title {
            titleLabel.stringValue = title
            setAccessibilityLabel(title)
        }
        self.isEnabled = isEnabled
        self.useAccentStyle = useAccentStyle
        self.palette = palette
        setAccessibilityEnabled(isEnabled)
        refreshAppearance()
    }

    func refreshAppearance() {
        guard let palette else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isEnabled && useAccentStyle {
                layer?.backgroundColor = palette.accent.cgColor
                titleLabel.textColor = palette.accentInk
            } else if isEnabled {
                layer?.backgroundColor = palette.secondaryText.withAlphaComponent(0.14).cgColor
                titleLabel.textColor = palette.primaryText
            } else {
                layer?.backgroundColor = palette.secondaryText.withAlphaComponent(0.14).cgColor
                titleLabel.textColor = palette.secondaryText
            }
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func layout() {
        super.layout()
        let h = titleLabel.fittingSize.height
        titleLabel.frame = CGRect(x: 8, y: floor((bounds.height - h) / 2), width: max(0, bounds.width - 16), height: h)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        alphaValue = 0.72
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        alphaValue = 1
        if inside { onTap() }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onTap()
        return true
    }
}

@MainActor
private final class AskCircleButton: NSView {
    private let icon = NSImageView()
    private let onTap: () -> Void
    private var isEnabled = false
    private var palette: AskCardLayout.Palette?
    override var isFlipped: Bool { true }

    init(symbol: String, accessibilityLabel: String, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        wantsLayer = true
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))
        addSubview(icon)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(accessibilityLabel)
    }

    required init?(coder: NSCoder) { nil }

    func update(isEnabled: Bool, palette: AskCardLayout.Palette) {
        self.isEnabled = isEnabled
        self.palette = palette
        setAccessibilityEnabled(isEnabled)
        refreshAppearance()
    }

    func refreshAppearance() {
        guard let palette else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (isEnabled ? palette.accent : palette.secondaryText.withAlphaComponent(0.14)).cgColor
            icon.contentTintColor = isEnabled ? palette.accentInk : palette.secondaryText
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        icon.frame = CGRect(x: floor((bounds.width - 14) / 2), y: floor((bounds.height - 14) / 2), width: 14, height: 14)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        alphaValue = 0.72
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        alphaValue = 1
        if inside { onTap() }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onTap()
        return true
    }
}

@MainActor
private final class AskBatchPagerBarView: NSView {
    private let prevButton: AskIconStepButton
    private let pageLabel = NSTextField(labelWithString: "")
    private let nextButton: AskIconStepButton
    private let primaryButton: AskActionButton
    private var currentPage = 0
    private var totalPages = 1
    private var allAnswered = false
    private var palette: AskCardLayout.Palette?
    override var isFlipped: Bool { true }

    init(
        onPrevious: @escaping () -> Void,
        onNextPage: @escaping () -> Void,
        onPrimaryAction: @escaping () -> Void
    ) {
        prevButton = AskIconStepButton(
            symbol: "chevron.left", accessibilityLabel: String(localized: "Previous question"), onTap: onPrevious)
        nextButton = AskIconStepButton(
            symbol: "chevron.right", accessibilityLabel: String(localized: "Next question"), onTap: onNextPage)
        primaryButton = AskActionButton(title: String(localized: "Next"), cornerRadius: 9, onTap: onPrimaryAction)
        super.init(frame: .zero)
        pageLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
        pageLabel.alignment = .center
        pageLabel.drawsBackground = false
        pageLabel.isBezeled = false
        pageLabel.isSelectable = false
        for child in [prevButton, pageLabel, nextButton, primaryButton] { addSubview(child) }
    }

    required init?(coder: NSCoder) { nil }

    func update(currentPage: Int, totalPages: Int, allAnswered: Bool, palette: AskCardLayout.Palette) {
        self.currentPage = currentPage
        self.totalPages = totalPages
        self.allAnswered = allAnswered
        self.palette = palette
        pageLabel.stringValue = "\(currentPage + 1)/\(totalPages)"
        prevButton.update(isEnabled: currentPage > 0, palette: palette)
        nextButton.update(isEnabled: currentPage < totalPages - 1, palette: palette)
        primaryButton.update(
            title: allAnswered ? String(localized: "Send") : String(localized: "Next"),
            isEnabled: true,
            useAccentStyle: allAnswered,
            palette: palette)
        refreshAppearance()
        needsLayout = true
    }

    func refreshAppearance() {
        guard let palette else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            pageLabel.textColor = palette.secondaryText
            prevButton.refreshAppearance()
            nextButton.refreshAppearance()
            primaryButton.refreshAppearance()
        }
    }

    override func layout() {
        super.layout()
        let stepSize: CGFloat = 28
        let stepY = floor((bounds.height - stepSize) / 2)
        prevButton.frame = CGRect(x: 0, y: stepY, width: stepSize, height: stepSize)
        let labelH = pageLabel.fittingSize.height
        let labelW = max(32, ceil(pageLabel.fittingSize.width))
        pageLabel.frame = CGRect(
            x: prevButton.frame.maxX + 4, y: floor((bounds.height - labelH) / 2), width: labelW, height: labelH)
        nextButton.frame = CGRect(x: pageLabel.frame.maxX + 4, y: stepY, width: stepSize, height: stepSize)
        let primaryW = max(
            68,
            ceil(
                primaryButton.accessibilityLabel()?.size(withAttributes: [
                    .font: NSFont.systemFont(ofSize: 13.5, weight: .semibold)
                ]).width ?? 40) + 28)
        primaryButton.frame = CGRect(x: bounds.width - primaryW, y: 0, width: primaryW, height: bounds.height)
    }
}

@MainActor
private final class AskIconStepButton: NSView {
    private let icon = NSImageView()
    private let onTap: () -> Void
    private var isEnabled = true
    private var palette: AskCardLayout.Palette?
    override var isFlipped: Bool { true }

    init(symbol: String, accessibilityLabel: String, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11.5, weight: .semibold))
        addSubview(icon)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(accessibilityLabel)
    }

    required init?(coder: NSCoder) { nil }

    func update(isEnabled: Bool, palette: AskCardLayout.Palette) {
        self.isEnabled = isEnabled
        self.palette = palette
        setAccessibilityEnabled(isEnabled)
        refreshAppearance()
    }

    func refreshAppearance() {
        guard let palette else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = palette.secondaryText.withAlphaComponent(0.10).cgColor
            icon.contentTintColor = isEnabled ? palette.primaryText : palette.secondaryText.withAlphaComponent(0.4)
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func layout() {
        super.layout()
        icon.frame = CGRect(x: floor((bounds.width - 12) / 2), y: floor((bounds.height - 12) / 2), width: 12, height: 12)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        alphaValue = 0.72
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        alphaValue = 1
        if inside { onTap() }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onTap()
        return true
    }
}

@MainActor
private final class AskBatchSummaryRowView: NSView {
    private let titleLabel: NSTextField
    private let checkIcon = NSImageView()
    private let answerLabel: NSTextField
    private var palette: AskCardLayout.Palette?
    override var isFlipped: Bool { true }

    init(title: String, answer: String) {
        titleLabel = NSTextField(wrappingLabelWithString: title)
        titleLabel.font = MacTypography.chatListDate
        titleLabel.isSelectable = false
        titleLabel.drawsBackground = false
        titleLabel.isBezeled = false

        answerLabel = NSTextField(wrappingLabelWithString: answer)
        answerLabel.font = MacTypography.chatHeaderTitle
        answerLabel.isSelectable = false
        answerLabel.drawsBackground = false
        answerLabel.isBezeled = false

        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous

        checkIcon.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9.5, weight: .bold))
        for child in [titleLabel, checkIcon, answerLabel] { addSubview(child) }
    }

    required init?(coder: NSCoder) { nil }

    func apply(palette: AskCardLayout.Palette) {
        self.palette = palette
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = palette.secondaryText.withAlphaComponent(0.08).cgColor
            titleLabel.textColor = palette.secondaryText
            checkIcon.contentTintColor = palette.accent
            answerLabel.textColor = palette.primaryText
        }
    }

    func height(for width: CGFloat) -> CGFloat {
        let inner = max(1, width - 20)
        let th = ceil(
            ChatTextLayout(
                NSAttributedString(string: titleLabel.stringValue, attributes: [.font: titleLabel.font!]), width: inner
            )
            .size.height)
        let ah = ceil(
            ChatTextLayout(
                NSAttributedString(string: answerLabel.stringValue, attributes: [.font: answerLabel.font!]),
                width: max(1, inner - 16)
            ).size.height)
        return th + 2 + ah + 16
    }

    override func layout() {
        super.layout()
        let inner = max(1, bounds.width - 20)
        let th = ceil(
            ChatTextLayout(
                NSAttributedString(string: titleLabel.stringValue, attributes: [.font: titleLabel.font!]), width: inner
            )
            .size.height)
        let ah = ceil(
            ChatTextLayout(
                NSAttributedString(string: answerLabel.stringValue, attributes: [.font: answerLabel.font!]),
                width: max(1, inner - 16)
            ).size.height)
        titleLabel.frame = CGRect(x: 10, y: 8, width: inner, height: th)
        checkIcon.frame = CGRect(x: 10, y: titleLabel.frame.maxY + 4, width: 11, height: 11)
        answerLabel.frame = CGRect(x: 26, y: titleLabel.frame.maxY + 2, width: max(1, inner - 16), height: ah)
    }
}

// MARK: - Free-text input

@MainActor
private final class AskTextInputView: NSView, NSTextViewDelegate {
    private let scrollView = NSScrollView()
    private let textView = AskTextView()
    private let placeholderLabel = NSTextField(labelWithString: "")
    private var palette: AskCardLayout.Palette?
    var submitsOnReturn = false { didSet { textView.submitsOnReturn = submitsOnReturn } }
    var onTextChange: ((String) -> Void)?
    var onSubmitReturn: (() -> Void)? { didSet { textView.onSubmitReturn = onSubmitReturn } }
    var onEscape: (() -> Void)? { didSet { textView.onEscape = onEscape } }
    override var isFlipped: Bool { true }

    init(placeholder: String, font: NSFont) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.autohidesScrollers = true

        textView.font = font
        textView.drawsBackground = false
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.allowsUndo = true
        textView.textContainerInset = NSSize(width: 6, height: 7)
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.delegate = self
        textView.setAccessibilityPlaceholderValue(placeholder)
        scrollView.documentView = textView

        placeholderLabel.stringValue = placeholder
        placeholderLabel.font = font
        placeholderLabel.drawsBackground = false
        placeholderLabel.isBezeled = false
        placeholderLabel.isSelectable = false
        placeholderLabel.lineBreakMode = .byTruncatingTail

        addSubview(scrollView)
        addSubview(placeholderLabel)
    }

    required init?(coder: NSCoder) { nil }

    func setTextIfNotEditing(_ text: String) {
        let isEditing = window?.firstResponder === textView
        if !isEditing, textView.string != text {
            textView.string = text
        }
        placeholderLabel.isHidden = !textView.string.isEmpty
    }

    func apply(palette: AskCardLayout.Palette) {
        self.palette = palette
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = palette.secondaryText.withAlphaComponent(0.08).cgColor
            textView.textColor = palette.primaryText
            textView.insertionPointColor = palette.accent
            placeholderLabel.textColor = palette.secondaryText.withAlphaComponent(0.75)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if let palette { apply(palette: palette) }
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        textView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height, textView.frame.height))
        let ph = placeholderLabel.fittingSize.height
        placeholderLabel.frame = CGRect(x: 11, y: 7, width: max(0, bounds.width - 22), height: ph)
    }

    func textDidChange(_ notification: Notification) {
        placeholderLabel.isHidden = !textView.string.isEmpty
        onTextChange?(textView.string)
    }
}

@MainActor
private final class AskTextView: NSTextView {
    var submitsOnReturn = false
    var onSubmitReturn: (() -> Void)?
    var onEscape: (() -> Void)?

    override func insertNewline(_ sender: Any?) {
        let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
        if submitsOnReturn && !shift {
            onSubmitReturn?()
            return
        }
        super.insertNewline(sender)
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

// MARK: - Compact resolved card, details toggle, and cancel button

@MainActor
private final class AskCompactResolvedView: NSView {
    private let headingLabel = NSTextField(wrappingLabelWithString: "")
    private let chevronView = NSImageView()
    private let outcomeIcon = NSImageView()
    private let outcomeLabel = NSTextField(wrappingLabelWithString: "")
    private let outcome: AskCardView.CompactOutcome
    private let onExpand: () -> Void
    private var palette: AskCardLayout.Palette?
    override var isFlipped: Bool { true }

    init(heading: String, outcome: AskCardView.CompactOutcome, onExpand: @escaping () -> Void) {
        self.outcome = outcome
        self.onExpand = onExpand
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(heading)
        setAccessibilityHelp(String(localized: "Expand"))

        headingLabel.stringValue = heading
        headingLabel.font = MacTypography.header
        headingLabel.isSelectable = false
        headingLabel.drawsBackground = false
        headingLabel.isBezeled = false
        headingLabel.maximumNumberOfLines = 2
        headingLabel.lineBreakMode = .byTruncatingTail

        chevronView.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))

        let symbolName: String
        let text: String
        switch outcome {
        case .positive(let t):
            symbolName = "checkmark"
            text = t
        case .destructive(let t):
            symbolName = "xmark"
            text = t
        case .cancelled:
            symbolName = "minus.circle"
            text = String(localized: "Cancelled")
        case .expired:
            symbolName = "clock"
            text = String(localized: "Expired")
        }
        outcomeIcon.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .bold))
        outcomeLabel.stringValue = text
        outcomeLabel.font = MacTypography.body
        outcomeLabel.isSelectable = false
        outcomeLabel.drawsBackground = false
        outcomeLabel.isBezeled = false
        outcomeLabel.maximumNumberOfLines = 2
        outcomeLabel.lineBreakMode = .byTruncatingTail

        addSubview(headingLabel)
        addSubview(chevronView)
        addSubview(outcomeIcon)
        addSubview(outcomeLabel)
    }

    required init?(coder: NSCoder) { nil }

    func apply(palette: AskCardLayout.Palette) {
        self.palette = palette
        effectiveAppearance.performAsCurrentDrawingAppearance {
            headingLabel.textColor = palette.primaryText
            chevronView.contentTintColor = palette.secondaryText
            switch outcome {
            case .positive:
                outcomeIcon.contentTintColor = palette.accent
                outcomeLabel.textColor = palette.primaryText.withAlphaComponent(0.9)
            case .destructive:
                outcomeIcon.contentTintColor = palette.destructive
                outcomeLabel.textColor = palette.destructive
            case .cancelled, .expired:
                outcomeIcon.contentTintColor = palette.secondaryText
                outcomeLabel.textColor = palette.secondaryText
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if let palette { apply(palette: palette) }
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let titleW = max(1, w - 24)
        let titleH = AskCardView.measureText(headingLabel.stringValue, font: MacTypography.header, width: titleW, maxLines: 2)
        headingLabel.frame = CGRect(x: 0, y: 0, width: titleW, height: titleH)
        chevronView.frame = CGRect(x: w - 16, y: 3, width: 14, height: 14)

        let y = titleH + 4
        let outW = max(1, w - 18)
        let outH = AskCardView.measureText(outcomeLabel.stringValue, font: MacTypography.body, width: outW, maxLines: 2)
        outcomeIcon.frame = CGRect(x: 0, y: y + 3, width: 12, height: 12)
        outcomeLabel.frame = CGRect(x: 18, y: y, width: outW, height: outH)
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if bounds.contains(p) { onExpand() }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

@MainActor
private final class AskSymbolToggleButton: NSView {
    private let iconView = NSImageView()
    private let onTap: () -> Void
    override var isFlipped: Bool { true }

    init(symbol: String, accessibilityLabel: String, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(accessibilityLabel)
        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        addSubview(iconView)
    }

    required init?(coder: NSCoder) { nil }

    func apply(tint: NSColor) {
        iconView.contentTintColor = tint
    }

    override func layout() {
        super.layout()
        iconView.frame = CGRect(x: bounds.width - 14, y: (bounds.height - 14) / 2, width: 14, height: 14)
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if bounds.contains(p) { onTap() }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

@MainActor
private final class AskInlineToggleButton: NSView {
    private let label = NSTextField(labelWithString: "")
    private let iconView = NSImageView()
    private let onTap: () -> Void
    override var isFlipped: Bool { true }

    init(title: String, symbol: String, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        label.stringValue = title
        label.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        label.drawsBackground = false
        label.isBezeled = false
        label.isSelectable = false
        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        addSubview(label)
        addSubview(iconView)
    }

    required init?(coder: NSCoder) { nil }

    func apply(tint: NSColor) {
        label.textColor = tint
        iconView.contentTintColor = tint
    }

    override func layout() {
        super.layout()
        let size = label.fittingSize
        label.frame = CGRect(x: 0, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
        iconView.frame = CGRect(x: size.width + 4, y: (bounds.height - 12) / 2, width: 12, height: 12)
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if bounds.contains(p) { onTap() }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

@MainActor
private final class AskCancelLinkButton: NSView {
    private let label = NSTextField(labelWithString: "")
    private let onTap: () -> Void
    override var isFlipped: Bool { true }

    init(title: String, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        label.stringValue = title
        label.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        label.alignment = .center
        label.drawsBackground = false
        label.isBezeled = false
        label.isSelectable = false
        addSubview(label)
    }

    required init?(coder: NSCoder) { nil }

    func apply(tint: NSColor) {
        label.textColor = tint
    }

    override func layout() {
        super.layout()
        let h = label.fittingSize.height
        label.frame = CGRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if bounds.contains(p) { onTap() }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

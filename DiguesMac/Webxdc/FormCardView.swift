import AppKit
import Chatmail

struct FormCardLayout: Equatable {
    let accountId: Int
    let messageId: Int
    let state: FormReducedState
    let canSend: Bool
    let isOutgoing: Bool
    let rect: CGRect
    let ink: NSColor
    let secondary: NSColor
    let accent: NSColor
    let isDark: Bool
}

/// Pure AppKit native inline card for `webxdc-native` `form` v1 messages.
/// Keeps a compact card in the chat feed and opens native macOS sheets for filling in or viewing answers.
@MainActor
final class FormCardView: NSView {
    override var isFlipped: Bool { true }

    private static let maxCardWidth: CGFloat = 296
    private static let titleFont = MacTypography.chatHeaderTitle
    private static let bodyFont = MacTypography.body
    private static let statusFont = MacTypography.chatListDate
    private static let buttonFont = MacTypography.chatHeaderTitle
    private static let buttonHeight: CGFloat = 36
    private static let verticalGap: CGFloat = 8
    private static let edgeBleed: CGFloat = 11

    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let bodyLabel = NSTextField(wrappingLabelWithString: "")
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let statusIcon = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let actionDivider = NSView()
    private let actionButton = NSButton()

    private var layoutModel: FormCardLayout?
    private var expiryTask: Task<Void, Never>?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false

        titleLabel.font = Self.titleFont
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.isSelectable = false

        bodyLabel.font = Self.bodyFont
        bodyLabel.maximumNumberOfLines = 4
        bodyLabel.lineBreakMode = .byWordWrapping
        bodyLabel.isSelectable = false

        errorLabel.font = Self.statusFont
        errorLabel.maximumNumberOfLines = 3
        errorLabel.lineBreakMode = .byWordWrapping
        errorLabel.isSelectable = false

        statusIcon.imageScaling = .scaleProportionallyDown
        statusLabel.font = Self.statusFont
        statusLabel.lineBreakMode = .byTruncatingTail

        actionDivider.wantsLayer = true

        actionButton.font = Self.buttonFont
        actionButton.isBordered = false
        actionButton.wantsLayer = true
        actionButton.layer?.cornerRadius = 6
        actionButton.layer?.masksToBounds = true
        actionButton.target = self
        actionButton.action = #selector(actionPressed)

        for child in [titleLabel, bodyLabel, errorLabel, statusIcon, statusLabel, actionDivider, actionButton] {
            addSubview(child)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if let layoutModel { applyColors(layoutModel) }
    }

    func teardown() {
        expiryTask?.cancel()
        expiryTask = nil
        layoutModel = nil
    }

    static func measure(
        accountId: Int,
        messageId: Int,
        state: FormReducedState,
        canSend: Bool,
        isOutgoing: Bool,
        at origin: CGPoint,
        maxWidth: CGFloat,
        style: ChatRowStyle
    ) -> FormCardLayout? {
        guard let snapshot = state.snapshot else { return nil }
        let width = min(maxWidth, maxCardWidth)
        let heading = snapshot.title ?? String(localized: "Form")
        let isExpiredNow = Self.isExpiredNow(snapshot)
        let isTerminal = snapshot.state.isTerminal || isExpiredNow

        var y = measureHeight(heading, font: titleFont, width: width, maxLines: 2)
        if isTerminal {
            let statusLineH = ceil(statusFont.ascender - statusFont.descender + statusFont.leading)
            y += verticalGap + max(16, statusLineH)
            if snapshot.state == .submitted, !(snapshot.values?.isEmpty ?? true) {
                y += verticalGap + buttonHeight
            }
        } else {
            if let prompt = snapshot.prompt, !prompt.isEmpty {
                y += 4 + measureHeight(prompt, font: bodyFont, width: width, maxLines: 4)
            }
            if let err = errorText(for: snapshot) {
                y += 6 + measureHeight(err, font: statusFont, width: width, maxLines: 3)
            }
            y += verticalGap + buttonHeight
        }

        let ink = isOutgoing ? style.outgoingText : style.incomingText
        let secondary = isOutgoing ? style.outgoingMeta : style.incomingMeta
        let accent = isOutgoing ? style.outgoingAccent : style.accent
        return FormCardLayout(
            accountId: accountId,
            messageId: messageId,
            state: state,
            canSend: canSend,
            isOutgoing: isOutgoing,
            rect: CGRect(origin: origin, size: CGSize(width: width, height: ceil(y))),
            ink: ink,
            secondary: secondary,
            accent: accent,
            isDark: style.isDark
        )
    }

    func configure(_ model: FormCardLayout) {
        let sameCard =
            layoutModel?.accountId == model.accountId
            && layoutModel?.messageId == model.messageId
            && layoutModel?.state == model.state
            && layoutModel?.canSend == model.canSend
            && layoutModel?.isDark == model.isDark
        layoutModel = model
        if !sameCard {
            scheduleExpiryIfNeeded(model)
            applyContent(model)
        }
        applyColors(model)
        needsLayout = true
    }

    private func applyContent(_ model: FormCardLayout) {
        guard let snapshot = model.state.snapshot else { return }
        let heading = snapshot.title ?? String(localized: "Form")
        let isExpiredNow = Self.isExpiredNow(snapshot)
        let isTerminal = snapshot.state.isTerminal || isExpiredNow

        titleLabel.stringValue = heading
        if isTerminal {
            bodyLabel.isHidden = true
            errorLabel.isHidden = true
            statusIcon.isHidden = false
            statusLabel.isHidden = false

            let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            if snapshot.state == .submitted {
                statusIcon.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
                    .withSymbolConfiguration(cfg)
                statusLabel.stringValue = String(localized: "Submitted")
                let hasValues = !(snapshot.values?.isEmpty ?? true)
                actionButton.isHidden = !hasValues
                actionButton.isEnabled = hasValues
                actionButton.title = String(localized: "View answers")
            } else if isExpiredNow || snapshot.state == .expired {
                statusIcon.image = NSImage(systemSymbolName: "clock", accessibilityDescription: nil)?
                    .withSymbolConfiguration(cfg)
                statusLabel.stringValue = String(localized: "Expired")
                actionButton.isHidden = true
            } else {
                statusIcon.image = NSImage(systemSymbolName: "minus.circle", accessibilityDescription: nil)?
                    .withSymbolConfiguration(cfg)
                statusLabel.stringValue = String(localized: "Cancelled")
                actionButton.isHidden = true
            }
        } else {
            statusIcon.isHidden = true
            statusLabel.isHidden = true
            if let prompt = snapshot.prompt, !prompt.isEmpty {
                bodyLabel.isHidden = false
                bodyLabel.stringValue = prompt
            } else {
                bodyLabel.isHidden = true
            }
            if let err = Self.errorText(for: snapshot) {
                errorLabel.isHidden = false
                errorLabel.stringValue = err
            } else {
                errorLabel.isHidden = true
            }
            let isPending = model.state.pendingAction != nil
            actionButton.isHidden = false
            actionButton.isEnabled = !isPending && model.canSend
            actionButton.title =
                isPending ? String(localized: "Sending…") : (snapshot.submitLabel ?? String(localized: "Fill in"))
        }
    }

    private func applyColors(_ model: FormCardLayout) {
        guard let snapshot = model.state.snapshot else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            titleLabel.textColor = model.ink
            bodyLabel.textColor = model.secondary
            let destructive: NSColor =
                model.isDark
                ? NSColor(srgbRed: 1.0, green: 0.35, blue: 0.32, alpha: 1)
                : NSColor(srgbRed: 0.85, green: 0.18, blue: 0.13, alpha: 1)
            let positive: NSColor =
                model.isDark
                ? .systemGreen
                : NSColor(srgbRed: 0.14, green: 0.54, blue: 0.24, alpha: 1)
            errorLabel.textColor = destructive

            if snapshot.state == .submitted {
                statusIcon.contentTintColor = positive
                statusLabel.textColor = positive
            } else {
                statusIcon.contentTintColor = model.secondary
                statusLabel.textColor = model.secondary
            }

            let hairline: NSColor =
                model.isDark
                ? NSColor.white.withAlphaComponent(0.12)
                : NSColor(srgbRed: 60 / 255, green: 60 / 255, blue: 67 / 255, alpha: 0.14)
            actionDivider.layer?.backgroundColor = hairline.cgColor
            actionDivider.isHidden = actionButton.isHidden
            actionButton.layer?.backgroundColor = NSColor.clear.cgColor
            let titleColor = actionButton.isEnabled ? model.accent : model.secondary
            actionButton.attributedTitle = NSAttributedString(
                string: actionButton.title,
                attributes: [.font: Self.buttonFont, .foregroundColor: titleColor]
            )
        }
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        var y: CGFloat = 0

        let titleH = Self.measureHeight(titleLabel.stringValue, font: Self.titleFont, width: width, maxLines: 2)
        titleLabel.frame = CGRect(x: 0, y: y, width: width, height: titleH)
        y = titleLabel.frame.maxY

        if !bodyLabel.isHidden {
            let bodyH = Self.measureHeight(bodyLabel.stringValue, font: Self.bodyFont, width: width, maxLines: 4)
            y += 4
            bodyLabel.frame = CGRect(x: 0, y: y, width: width, height: bodyH)
            y = bodyLabel.frame.maxY
        }

        if !errorLabel.isHidden {
            let errH = Self.measureHeight(errorLabel.stringValue, font: Self.statusFont, width: width, maxLines: 3)
            y += 6
            errorLabel.frame = CGRect(x: 0, y: y, width: width, height: errH)
            y = errorLabel.frame.maxY
        }

        if !statusLabel.isHidden {
            y += Self.verticalGap
            let iconSize: CGFloat = 14
            let lineH = ceil(Self.statusFont.ascender - Self.statusFont.descender + Self.statusFont.leading)
            let rowH = max(iconSize, lineH)
            statusIcon.frame = CGRect(x: 0, y: y + floor((rowH - iconSize) / 2), width: iconSize, height: iconSize)
            statusLabel.frame = CGRect(
                x: iconSize + 6, y: y + floor((rowH - lineH) / 2), width: max(1, width - iconSize - 6), height: lineH)
            y += rowH
        }

        if !actionButton.isHidden {
            y += Self.verticalGap
            actionDivider.isHidden = false
            actionDivider.frame = CGRect(x: -Self.edgeBleed, y: y, width: width + Self.edgeBleed * 2, height: 1)
            actionButton.frame = CGRect(
                x: -Self.edgeBleed, y: y + 1, width: width + Self.edgeBleed * 2, height: Self.buttonHeight - 1)
        } else {
            actionDivider.isHidden = true
        }
    }

    private func scheduleExpiryIfNeeded(_ model: FormCardLayout) {
        expiryTask?.cancel()
        expiryTask = nil
        guard let snapshot = model.state.snapshot, snapshot.state == .open, let expiresAt = snapshot.expiresAt else {
            return
        }
        let remaining = Double(expiresAt) - Date().timeIntervalSince1970
        guard remaining > 0 else { return }
        let accountId = model.accountId
        let messageId = model.messageId
        expiryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(remaining + 0.1))
            } catch {
                return
            }
            guard let self, let current = self.layoutModel,
                current.accountId == accountId, current.messageId == messageId
            else { return }
            self.applyContent(current)
            self.applyColors(current)
            self.needsLayout = true
            FormStore.shared.notifyExpiry()
        }
    }

    @objc private func actionPressed() {
        guard let model = layoutModel, let snapshot = model.state.snapshot,
            let parentWindow = window, parentWindow.attachedSheet == nil
        else { return }
        if snapshot.state == .submitted {
            let controller = FormSummarySheetController(snapshot: snapshot)
            let sheetWindow = NSWindow(contentViewController: controller)
            sheetWindow.styleMask = [.titled, .closable]
            sheetWindow.title = snapshot.title ?? String(localized: "Form")
            parentWindow.beginSheet(sheetWindow)
        } else if snapshot.state == .open && !Self.isExpiredNow(snapshot) {
            let controller = FormSheetController(
                accountId: model.accountId,
                messageId: model.messageId,
                snapshot: snapshot
            )
            let sheetWindow = NSWindow(contentViewController: controller)
            sheetWindow.styleMask = [.titled, .closable]
            sheetWindow.title = snapshot.title ?? String(localized: "Form")
            parentWindow.beginSheet(sheetWindow)
        }
    }

    private static func isExpiredNow(_ snapshot: FormSnapshot) -> Bool {
        guard snapshot.state == .open, let exp = snapshot.expiresAt else { return false }
        return Int(Date().timeIntervalSince1970) >= exp
    }

    private static func errorText(for snapshot: FormSnapshot) -> String? {
        if let err = snapshot.error { return err }
        if snapshot.fields.contains(where: { $0.error != nil }) {
            return String(localized: "Please check highlighted fields")
        }
        return nil
    }

    private static func measureHeight(_ text: String, font: NSFont, width: CGFloat, maxLines: Int) -> CGFloat {
        let lineH = ceil(font.ascender - font.descender + font.leading)
        let maxH = lineH * CGFloat(maxLines) + 2
        let rect = (text as NSString).boundingRect(
            with: CGSize(width: max(1, width), height: maxH),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        return min(maxH, ceil(rect.height))
    }
}

// MARK: - Native macOS Form Sheet

@MainActor
private final class FormSheetController: NSViewController, NSTextFieldDelegate {
    private let accountId: Int
    private let messageId: Int
    private let snapshot: FormSnapshot
    private var values: [String: FormValue] = [:]
    private var isSubmitting = false

    private let scrollView = NSScrollView()
    private let stack = NSStackView()
    private let sendButton = NSButton()
    private let cancelButton = NSButton()

    private var textFields: [String: (field: NSTextField, maxLen: Int)] = [:]
    private var numberFields: [String: NSTextField] = [:]
    private var toggleControls: [String: NSSwitch] = [:]
    private var choiceButtons: [String: [(optionId: String, button: NSButton)]] = [:]
    private var datePickers: [String: (picker: NSDatePicker, withTime: Bool)] = [:]

    init(accountId: Int, messageId: Int, snapshot: FormSnapshot) {
        self.accountId = accountId
        self.messageId = messageId
        self.snapshot = snapshot
        super.init(nibName: nil, bundle: nil)

        let saved = FormStore.shared.draft(accountId: accountId, messageId: messageId)
        for field in snapshot.fields {
            if let existing = saved?[field.id] {
                values[field.id] = existing
                continue
            }
            switch field.kind {
            case .text(_, _, _, let def):
                if let def { values[field.id] = .text(def) }
            case .number(_, _, _, let def):
                if let def { values[field.id] = .number(def) }
            case .toggle(let def):
                values[field.id] = .toggle(def)
            case .choice(_, _, let def):
                if let def { values[field.id] = .choice(def) }
            case .date(_, _, _, let def):
                if let def { values[field.id] = .date(def) }
            }
        }
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 420))
        view = root

        let headerTitle = NSTextField(labelWithString: snapshot.title ?? String(localized: "Form"))
        headerTitle.font = NSFont.systemFont(ofSize: 16, weight: .semibold)
        headerTitle.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(headerTitle)

        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scrollView)

        let docView = FlippedView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = docView

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(stack)

        if let prompt = snapshot.prompt, !prompt.isEmpty {
            let promptLabel = NSTextField(wrappingLabelWithString: prompt)
            promptLabel.font = NSFont.systemFont(ofSize: 13)
            promptLabel.textColor = .secondaryLabelColor
            stack.addArrangedSubview(promptLabel)
            promptLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        for field in snapshot.fields {
            let row = buildFieldView(field)
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(footer)

        cancelButton.title = String(localized: "Cancel")
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelPressed)
        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(cancelButton)

        sendButton.title = snapshot.submitLabel ?? String(localized: "Send")
        sendButton.bezelStyle = .rounded
        sendButton.keyEquivalent = "\r"
        sendButton.target = self
        sendButton.action = #selector(submitPressed)
        sendButton.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(sendButton)

        NSLayoutConstraint.activate([
            headerTitle.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            headerTitle.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            headerTitle.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            scrollView.topAnchor.constraint(equalTo: headerTitle.bottomAnchor, constant: 12),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -10),

            docView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            docView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            docView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
            docView.widthAnchor.constraint(equalTo: scrollView.widthAnchor),

            stack.topAnchor.constraint(equalTo: docView.topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: docView.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: docView.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: docView.bottomAnchor, constant: -12),

            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            footer.heightAnchor.constraint(equalToConstant: 32),

            sendButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            sendButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            cancelButton.trailingAnchor.constraint(equalTo: sendButton.leadingAnchor, constant: -10),
            cancelButton.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
        ])

        updateSubmitEnabled()
    }

    private func buildFieldView(_ field: FormField) -> NSView {
        let box = NSStackView()
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 5
        box.translatesAutoresizingMaskIntoConstraints = false

        if case .toggle = field.kind {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            row.translatesAutoresizingMaskIntoConstraints = false

            let label = NSTextField(labelWithString: field.label)
            label.font = NSFont.systemFont(ofSize: 13, weight: .medium)
            let sw = NSSwitch()
            if case .toggle(let on) = values[field.id] { sw.state = on ? .on : .off }
            sw.identifier = NSUserInterfaceItemIdentifier(field.id)
            sw.target = self
            sw.action = #selector(toggleChanged(_:))
            toggleControls[field.id] = sw

            row.addArrangedSubview(label)
            row.addArrangedSubview(NSView())
            row.addArrangedSubview(sw)
            box.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true
        } else {
            let headerText = field.required ? "\(field.label) *" : field.label
            let label = NSTextField(labelWithString: headerText)
            label.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
            box.addArrangedSubview(label)

            switch field.kind {
            case .text(_, let maxLen, _, _):
                let tf = NSTextField()
                tf.placeholderString = field.hint ?? field.label
                if case .text(let s) = values[field.id] { tf.stringValue = s }
                tf.identifier = NSUserInterfaceItemIdentifier(field.id)
                tf.delegate = self
                tf.translatesAutoresizingMaskIntoConstraints = false
                textFields[field.id] = (tf, maxLen)
                box.addArrangedSubview(tf)
                tf.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true

            case .number(let minVal, let maxVal, _, _):
                let tf = NSTextField()
                var parts: [String] = []
                if let minVal { parts.append("≥ \(FormValue.number(minVal).displayText)") }
                if let maxVal { parts.append("≤ \(FormValue.number(maxVal).displayText)") }
                tf.placeholderString = parts.isEmpty ? "0" : parts.joined(separator: ", ")
                if case .number(let n) = values[field.id] { tf.stringValue = FormValue.number(n).displayText }
                tf.identifier = NSUserInterfaceItemIdentifier(field.id)
                tf.delegate = self
                tf.translatesAutoresizingMaskIntoConstraints = false
                numberFields[field.id] = tf
                box.addArrangedSubview(tf)
                tf.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true

            case .choice(let options, let selection, _):
                let currentSelected: Set<String> = {
                    if case .choice(let arr) = values[field.id] { return Set(arr) }
                    return []
                }()
                var buttons: [(String, NSButton)] = []
                for opt in options {
                    let btn: NSButton
                    if selection == .multiple {
                        btn = NSButton(checkboxWithTitle: opt.label, target: self, action: #selector(choiceChanged(_:)))
                    } else {
                        btn = NSButton(radioButtonWithTitle: opt.label, target: self, action: #selector(choiceChanged(_:)))
                    }
                    btn.state = currentSelected.contains(opt.id) ? .on : .off
                    btn.identifier = NSUserInterfaceItemIdentifier("\(field.id)::\(opt.id)")
                    box.addArrangedSubview(btn)
                    buttons.append((opt.id, btn))
                }
                choiceButtons[field.id] = buttons

            case .date(let withTime, let minStr, let maxStr, _):
                let picker = NSDatePicker()
                picker.datePickerStyle = .textFieldAndStepper
                picker.datePickerElements = withTime ? [.yearMonthDay, .hourMinute] : [.yearMonthDay]
                if let minStr, let minDate = Self.parseDate(minStr, withTime: withTime) {
                    picker.minDate = minDate
                }
                if let maxStr, let maxDate = Self.parseDate(maxStr, withTime: withTime) {
                    picker.maxDate = maxDate
                }
                if case .date(let str) = values[field.id], let parsed = Self.parseDate(str, withTime: withTime) {
                    picker.dateValue = parsed
                } else {
                    var initial = Date()
                    if let minDate = picker.minDate, initial < minDate { initial = minDate }
                    if let maxDate = picker.maxDate, initial > maxDate { initial = maxDate }
                    picker.dateValue = initial
                    if field.required {
                        values[field.id] = .date(Self.formatDate(initial, withTime: withTime))
                    }
                }
                picker.identifier = NSUserInterfaceItemIdentifier(field.id)
                picker.target = self
                picker.action = #selector(dateChanged(_:))
                datePickers[field.id] = (picker, withTime)
                box.addArrangedSubview(picker)

            case .toggle:
                break
            }
        }

        if let err = field.error {
            let errLabel = NSTextField(wrappingLabelWithString: err)
            errLabel.font = NSFont.systemFont(ofSize: 11.5)
            errLabel.textColor = .systemRed
            box.addArrangedSubview(errLabel)
        } else if let hint = field.hint, !hint.isEmpty {
            let hintLabel = NSTextField(wrappingLabelWithString: hint)
            hintLabel.font = NSFont.systemFont(ofSize: 11.5)
            hintLabel.textColor = .secondaryLabelColor
            box.addArrangedSubview(hintLabel)
        }

        return box
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let tf = obj.object as? NSTextField, let id = tf.identifier?.rawValue else { return }
        if let entry = textFields[id] {
            let trimmed = String(tf.stringValue.prefix(entry.maxLen))
            if trimmed != tf.stringValue { tf.stringValue = trimmed }
            values[id] = .text(trimmed)
        } else if numberFields[id] != nil {
            let raw = tf.stringValue.replacingOccurrences(of: ",", with: ".")
            if let parsed = Double(raw), parsed.isFinite {
                values[id] = .number(parsed)
            } else {
                values.removeValue(forKey: id)
            }
        }
        updateSubmitEnabled()
    }

    @objc private func toggleChanged(_ sender: NSSwitch) {
        guard let id = sender.identifier?.rawValue else { return }
        values[id] = .toggle(sender.state == .on)
        updateSubmitEnabled()
    }

    @objc private func choiceChanged(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue,
            let sep = raw.range(of: "::")
        else { return }
        let fieldId = String(raw[..<sep.lowerBound])
        let optionId = String(raw[sep.upperBound...])
        guard let field = snapshot.fields.first(where: { $0.id == fieldId }),
            case .choice(_, let selection, _) = field.kind,
            let buttons = choiceButtons[fieldId]
        else { return }

        if selection == .single {
            for (optId, btn) in buttons {
                btn.state = (optId == optionId) ? .on : .off
            }
            values[fieldId] = .choice([optionId])
        } else {
            let selected = buttons.compactMap { $0.button.state == .on ? $0.optionId : nil }
            if selected.isEmpty {
                values.removeValue(forKey: fieldId)
            } else {
                values[fieldId] = .choice(selected)
            }
        }
        updateSubmitEnabled()
    }

    @objc private func dateChanged(_ sender: NSDatePicker) {
        guard let id = sender.identifier?.rawValue, let entry = datePickers[id] else { return }
        values[id] = .date(Self.formatDate(sender.dateValue, withTime: entry.withTime))
        updateSubmitEnabled()
    }

    private func updateSubmitEnabled() {
        let raw = values.mapValues(\.jsonValue)
        let valid = FormModel.validateValues(raw, against: snapshot.fields) != nil
        sendButton.isEnabled = valid && !isSubmitting
    }

    @objc private func cancelPressed() {
        FormStore.shared.saveDraft(values, accountId: accountId, messageId: messageId)
        dismissSheet()
    }

    @objc private func submitPressed() {
        guard !isSubmitting else { return }
        isSubmitting = true
        updateSubmitEnabled()
        let submitted = values
        Task { @MainActor [weak self] in
            guard let self else { return }
            let ok = await FormStore.shared.submit(
                accountId: accountId, messageId: messageId, expectedSeq: snapshot.seq, values: submitted)
            self.isSubmitting = false
            if ok {
                self.dismissSheet()
            } else {
                self.updateSubmitEnabled()
                let alert = NSAlert()
                alert.messageText = String(localized: "Could not send message.")
                alert.addButton(withTitle: String(localized: "OK"))
                if let win = self.view.window {
                    _ = await alert.beginSheetModal(for: win)
                }
            }
        }
    }

    private func dismissSheet() {
        guard let sheetWindow = view.window else { return }
        sheetWindow.sheetParent?.endSheet(sheetWindow)
    }

    private static func formatDate(_ date: Date, withTime: Bool) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = withTime ? "yyyy-MM-dd'T'HH:mm" : "yyyy-MM-dd"
        return fmt.string(from: date)
    }

    private static func parseDate(_ string: String, withTime: Bool) -> Date? {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = withTime ? "yyyy-MM-dd'T'HH:mm" : "yyyy-MM-dd"
        return fmt.date(from: string)
    }
}

// MARK: - Native macOS Form Summary Sheet

@MainActor
private final class FormSummarySheetController: NSViewController {
    private let snapshot: FormSnapshot

    init(snapshot: FormSnapshot) {
        self.snapshot = snapshot
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 320))
        view = root

        let title = NSTextField(labelWithString: snapshot.title ?? String(localized: "Form"))
        title.font = NSFont.systemFont(ofSize: 16, weight: .semibold)
        title.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(title)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scroll)

        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = doc

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)

        let values = snapshot.values ?? [:]
        for field in snapshot.fields {
            guard let val = values[field.id] else { continue }
            let k = NSTextField(labelWithString: field.label)
            k.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
            k.textColor = .secondaryLabelColor

            let display: String
            if case .choice(let ids) = val, case .choice(let options, _, _) = field.kind {
                let labels = Dictionary(uniqueKeysWithValues: options.map { ($0.id, $0.label) })
                display = ids.map { labels[$0] ?? $0 }.joined(separator: ", ")
            } else {
                display = val.displayText
            }
            let v = NSTextField(wrappingLabelWithString: display)
            v.font = NSFont.systemFont(ofSize: 13)
            v.isSelectable = true

            let pair = NSStackView(views: [k, v])
            pair.orientation = .vertical
            pair.alignment = .leading
            pair.spacing = 2
            stack.addArrangedSubview(pair)
            pair.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        let done = NSButton(title: String(localized: "Done"), target: self, action: #selector(closePressed))
        done.bezelStyle = .rounded
        done.keyEquivalent = "\r"
        done.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(done)

        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            title.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            title.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            scroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: done.topAnchor, constant: -14),

            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.widthAnchor),

            stack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -12),

            done.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            done.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])
    }

    @objc private func closePressed() {
        guard let sheetWindow = view.window else { return }
        sheetWindow.sheetParent?.endSheet(sheetWindow)
    }
}

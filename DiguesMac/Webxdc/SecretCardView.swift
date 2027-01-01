import AppKit
import Foundation

struct SecretCardLayout: Equatable {
    let accountId: Int
    let messageId: Int
    let state: SecretReducedState
    let errorText: String?
    let canSend: Bool
    let isOutgoing: Bool
    let rect: CGRect
    let ink: NSColor
    let secondary: NSColor
    let accent: NSColor
    let isDark: Bool
}

/// Pure AppKit native inline card for `webxdc-native` `secret` v1 messages.
final class SecretCardView: NSView, NSTextFieldDelegate {
    override var isFlipped: Bool { true }

    var onEscapeFocus: (() -> Void)?

    private var layoutModel: SecretCardLayout?
    private var fieldViews: [(field: SecretField, secure: NSSecureTextField?, plain: NSTextField?, eyeButton: NSButton?)] = []
    private var values: [String: String] = [:]
    private var revealedIds: Set<String> = []
    private var expiryTask: Task<Void, Never>?
    private var isSubmitting = false

    private let stack = NSStackView()
    private let declineButton = NSButton()
    private let submitButton = NSButton()
    private let errorLabel = NSTextField(labelWithString: "")

    static func isTextInputResponder(_ view: NSView) -> Bool {
        sequence(first: view, next: \.superview).contains { $0 is SecretCardView }
    }

    static func measure(
        accountId: Int,
        messageId: Int,
        state: SecretReducedState,
        errorText: String?,
        canSend: Bool,
        isOutgoing: Bool,
        at origin: CGPoint,
        maxWidth: CGFloat,
        style: ChatRowStyle
    ) -> SecretCardLayout? {
        guard let snapshot = state.snapshot else { return nil }
        let width = min(maxWidth, 320)
        let isExpiredNow = snapshot.state == .open && Int(Date().timeIntervalSince1970) >= snapshot.expiresAt
        let isTerminal = snapshot.state != .open || isExpiredNow

        let height: CGFloat
        if isTerminal {
            height = 30
        } else {
            var h: CGFloat = 22  // header
            let promptRect = (snapshot.prompt as NSString).boundingRect(
                with: NSSize(width: width - 8, height: 400),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: MacTypography.body]
            )
            h += 6 + ceil(promptRect.height)
            if snapshot.url != nil {
                h += 8 + 26
            }
            // Each field: 16pt label + 4pt gap + 28pt input + 8pt spacing
            h += 10 + CGFloat(snapshot.fields.count) * 56
            if !snapshot.allowedHosts.isEmpty {
                h += 6 + 16
            }
            // Privacy note
            h += 8 + 16
            if snapshot.error != nil || errorText != nil {
                h += 6 + 18
            }
            // Action buttons
            h += 10 + 30 + 6
            height = ceil(h)
        }

        let ink = isOutgoing ? style.outgoingText : style.incomingText
        let secondary = isOutgoing ? style.outgoingMeta : style.incomingMeta
        let accent = isOutgoing ? style.outgoingAccent : style.accent
        return SecretCardLayout(
            accountId: accountId,
            messageId: messageId,
            state: state,
            errorText: errorText,
            canSend: canSend,
            isOutgoing: isOutgoing,
            rect: CGRect(origin: origin, size: CGSize(width: width, height: height)),
            ink: ink,
            secondary: secondary,
            accent: accent,
            isDark: style.isDark
        )
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 2),
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if let layoutModel {
            rebuild(layoutModel)
        }
    }

    func teardown() {
        expiryTask?.cancel()
        expiryTask = nil
        values.removeAll()
        revealedIds.removeAll()
        fieldViews.removeAll()
        layoutModel = nil
    }

    func configure(_ model: SecretCardLayout) {
        let sameCard =
            layoutModel?.accountId == model.accountId
            && layoutModel?.messageId == model.messageId
            && layoutModel?.state == model.state
            && layoutModel?.errorText == model.errorText
            && layoutModel?.canSend == model.canSend
            && layoutModel?.isDark == model.isDark
        layoutModel = model
        if model.state.snapshot?.state != .open {
            values.removeAll()
            revealedIds.removeAll()
        }
        if !sameCard {
            scheduleExpiryIfNeeded(model)
            rebuild(model)
        }
    }

    private func scheduleExpiryIfNeeded(_ model: SecretCardLayout) {
        expiryTask?.cancel()
        expiryTask = nil
        guard let snapshot = model.state.snapshot, snapshot.state == .open else { return }
        let remaining = Double(snapshot.expiresAt) - Date().timeIntervalSince1970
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
            self.values.removeAll()
            self.revealedIds.removeAll()
            self.rebuild(current)
            SecretStore.shared.notifyExpiry()
        }
    }

    private func rebuild(_ model: SecretCardLayout) {
        guard let snapshot = model.state.snapshot else { return }
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        fieldViews.removeAll()

        let isExpiredNow = snapshot.state == .open && Int(Date().timeIntervalSince1970) >= snapshot.expiresAt
        let isTerminal = snapshot.state != .open || isExpiredNow

        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isTerminal {
                buildResolved(model, snapshot: snapshot, isExpiredNow: isExpiredNow)
            } else {
                buildOpen(model, snapshot: snapshot)
            }
        }
    }

    private func buildResolved(_ model: SecretCardLayout, snapshot: SecretSnapshot, isExpiredNow: Bool) {
        let iconName: String
        let statusLabel: String
        if snapshot.state == .received {
            iconName = "checkmark.shield.fill"
            statusLabel = String(localized: "Saved securely")
        } else if snapshot.state == .cancelled {
            iconName = "minus.circle"
            statusLabel = String(localized: "Declined")
        } else if snapshot.state == .expired || isExpiredNow {
            iconName = "clock"
            statusLabel = String(localized: "Expired")
        } else {
            iconName = "lock.fill"
            statusLabel = String(localized: "Closed")
        }

        let heading =
            snapshot.title
            ?? snapshot.prompt.split(separator: "\n").first.map(String.init)
            ?? String(localized: "Secret")

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6

        if let img = NSImage(systemSymbolName: iconName, accessibilityDescription: nil) {
            let iv = NSImageView(image: img)
            iv.contentTintColor = snapshot.state == .received ? model.accent : model.secondary
            row.addArrangedSubview(iv)
        }

        let label = NSTextField(labelWithString: "\(heading) · \(statusLabel)")
        label.font = MacTypography.body
        label.textColor = model.secondary
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        row.addArrangedSubview(label)
        stack.addArrangedSubview(row)
    }

    private func buildOpen(_ model: SecretCardLayout, snapshot: SecretSnapshot) {
        // Header
        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6
        if let img = NSImage(systemSymbolName: "lock.shield.fill", accessibilityDescription: nil) {
            let iv = NSImageView(image: img)
            iv.contentTintColor = model.accent
            header.addArrangedSubview(iv)
        }
        let titleLabel = NSTextField(labelWithString: snapshot.title ?? String(localized: "Secret request"))
        titleLabel.font = MacTypography.header
        titleLabel.textColor = model.ink
        titleLabel.maximumNumberOfLines = 2
        header.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(header)

        // Prompt
        let promptLabel = NSTextField(wrappingLabelWithString: snapshot.prompt)
        promptLabel.font = MacTypography.body
        promptLabel.textColor = model.ink
        promptLabel.preferredMaxLayoutWidth = model.rect.width - 8
        stack.addArrangedSubview(promptLabel)

        // Optional URL button
        if let url = snapshot.url {
            let linkButton = NSButton(
                title: url.host ?? url.absoluteString, target: self, action: #selector(openLinkTapped))
            linkButton.bezelStyle = .inline
            linkButton.contentTintColor = model.accent
            linkButton.image = NSImage(systemSymbolName: "arrow.up.right.square", accessibilityDescription: nil)
            linkButton.imagePosition = .imageLeading
            stack.addArrangedSubview(linkButton)
        }

        // Input fields
        for field in snapshot.fields {
            let container = NSStackView()
            container.orientation = .vertical
            container.alignment = .leading
            container.spacing = 3
            container.translatesAutoresizingMaskIntoConstraints = false

            let labelText =
                field.optional
                ? String(localized: "\(field.label) (optional)")
                : field.label
            let fieldLabel = NSTextField(labelWithString: labelText)
            fieldLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            fieldLabel.textColor = model.secondary
            container.addArrangedSubview(fieldLabel)

            let inputRow = NSStackView()
            inputRow.orientation = .horizontal
            inputRow.alignment = .centerY
            inputRow.spacing = 4
            inputRow.translatesAutoresizingMaskIntoConstraints = false

            let isRevealed = revealedIds.contains(field.id)
            if field.kind == .secret && !isRevealed {
                let secure = NSSecureTextField()
                secure.placeholderString = field.placeholder ?? ""
                secure.stringValue = values[field.id] ?? ""
                secure.font = MacTypography.body
                secure.delegate = self
                secure.identifier = NSUserInterfaceItemIdentifier(field.id)
                secure.translatesAutoresizingMaskIntoConstraints = false
                secure.widthAnchor.constraint(equalToConstant: model.rect.width - 44).isActive = true
                inputRow.addArrangedSubview(secure)

                let eye = makeEyeButton(fieldId: field.id, revealed: false, tint: model.secondary)
                inputRow.addArrangedSubview(eye)
                fieldViews.append((field, secure, nil, eye))
            } else {
                let plain = NSTextField()
                plain.placeholderString = field.placeholder ?? ""
                plain.stringValue = values[field.id] ?? ""
                plain.font = MacTypography.body
                plain.delegate = self
                plain.identifier = NSUserInterfaceItemIdentifier(field.id)
                plain.translatesAutoresizingMaskIntoConstraints = false
                let fieldW = field.kind == .secret ? model.rect.width - 44 : model.rect.width - 12
                plain.widthAnchor.constraint(equalToConstant: fieldW).isActive = true
                inputRow.addArrangedSubview(plain)

                if field.kind == .secret {
                    let eye = makeEyeButton(fieldId: field.id, revealed: true, tint: model.secondary)
                    inputRow.addArrangedSubview(eye)
                    fieldViews.append((field, nil, plain, eye))
                } else {
                    fieldViews.append((field, nil, plain, nil))
                }
            }

            container.addArrangedSubview(inputRow)
            stack.addArrangedSubview(container)
        }

        // Allowed hosts scope
        if !snapshot.allowedHosts.isEmpty {
            let hostRow = NSStackView()
            hostRow.orientation = .horizontal
            hostRow.alignment = .centerY
            hostRow.spacing = 4
            if let img = NSImage(systemSymbolName: "globe", accessibilityDescription: nil) {
                let iv = NSImageView(image: img)
                iv.contentTintColor = model.secondary
                hostRow.addArrangedSubview(iv)
            }
            let hostLabel = NSTextField(
                labelWithString: String(localized: "Allowed for: \(snapshot.allowedHosts.joined(separator: ", "))"))
            hostLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            hostLabel.textColor = model.secondary
            hostLabel.lineBreakMode = .byTruncatingTail
            hostLabel.maximumNumberOfLines = 1
            hostRow.addArrangedSubview(hostLabel)
            stack.addArrangedSubview(hostRow)
        }

        // Privacy note
        let privacyRow = NSStackView()
        privacyRow.orientation = .horizontal
        privacyRow.alignment = .centerY
        privacyRow.spacing = 4
        if let img = NSImage(systemSymbolName: "checkmark.shield", accessibilityDescription: nil) {
            let iv = NSImageView(image: img)
            iv.contentTintColor = model.secondary
            privacyRow.addArrangedSubview(iv)
        }
        let privacyLabel = NSTextField(labelWithString: privacyNote(for: snapshot.retention))
        privacyLabel.font = NSFont.systemFont(ofSize: 11)
        privacyLabel.textColor = model.secondary
        privacyRow.addArrangedSubview(privacyLabel)
        stack.addArrangedSubview(privacyRow)

        // Error
        if let errorText = snapshot.error ?? model.errorText {
            errorLabel.stringValue = errorText
            errorLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            errorLabel.textColor = .systemRed
            stack.addArrangedSubview(errorLabel)
        }

        // Actions
        let isPending = model.state.pendingAction != nil || isSubmitting
        let actionsRow = NSStackView()
        actionsRow.orientation = .horizontal
        actionsRow.spacing = 8

        declineButton.title =
            model.state.pendingAction == .dismiss
            ? String(localized: "Declining…") : String(localized: "Decline")
        declineButton.bezelStyle = .rounded
        declineButton.target = self
        declineButton.action = #selector(declineTapped)
        declineButton.isEnabled = model.canSend && !isPending

        submitButton.title =
            model.state.pendingAction == .submit
            ? String(localized: "Sending…") : String(localized: "Save securely")
        submitButton.bezelStyle = .rounded
        submitButton.keyEquivalent = ""
        submitButton.target = self
        submitButton.action = #selector(submitTapped)
        submitButton.bezelColor = model.accent
        submitButton.isEnabled = canSubmit(snapshot: snapshot) && model.canSend && !isPending

        actionsRow.addArrangedSubview(declineButton)
        actionsRow.addArrangedSubview(submitButton)
        stack.addArrangedSubview(actionsRow)
    }

    private func makeEyeButton(fieldId: String, revealed: Bool, tint: NSColor) -> NSButton {
        let btn = NSButton()
        btn.isBordered = false
        btn.image = NSImage(
            systemSymbolName: revealed ? "eye.slash" : "eye",
            accessibilityDescription: revealed ? String(localized: "Hide secret") : String(localized: "Show secret"))
        btn.contentTintColor = tint
        btn.identifier = NSUserInterfaceItemIdentifier(fieldId)
        btn.target = self
        btn.action = #selector(toggleReveal(_:))
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.widthAnchor.constraint(equalToConstant: 22).isActive = true
        btn.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return btn
    }

    @objc private func toggleReveal(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue, let model = layoutModel else { return }
        if revealedIds.contains(id) {
            revealedIds.remove(id)
        } else {
            revealedIds.insert(id)
        }
        rebuild(model)
    }

    @objc private func openLinkTapped() {
        guard let url = layoutModel?.state.snapshot?.url else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func declineTapped() {
        guard let model = layoutModel, let snapshot = model.state.snapshot, !isSubmitting else { return }
        isSubmitting = true
        updateButtonStates()
        Task { @MainActor [weak self] in
            let ok = await SecretStore.shared.dismiss(
                accountId: model.accountId, messageId: model.messageId, expectedSeq: snapshot.seq)
            if ok {
                self?.values.removeAll()
                self?.revealedIds.removeAll()
            }
            self?.isSubmitting = false
            self?.updateButtonStates()
        }
    }

    @objc private func submitTapped() {
        guard let model = layoutModel, let snapshot = model.state.snapshot,
            canSubmit(snapshot: snapshot), !isSubmitting
        else { return }
        let payloadValues = values
        isSubmitting = true
        updateButtonStates()
        Task { @MainActor [weak self] in
            let ok = await SecretStore.shared.submit(
                accountId: model.accountId,
                messageId: model.messageId,
                expectedSeq: snapshot.seq,
                values: payloadValues
            )
            if ok {
                self?.values.removeAll()
                self?.revealedIds.removeAll()
                self?.onEscapeFocus?()
            }
            self?.isSubmitting = false
            self?.updateButtonStates()
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, let id = field.identifier?.rawValue else { return }
        values[id] = field.stringValue
        updateButtonStates()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onEscapeFocus?()
            return true
        }
        return false
    }

    private func updateButtonStates() {
        guard let model = layoutModel, let snapshot = model.state.snapshot else { return }
        declineButton.isEnabled = model.canSend && !isSubmitting
        submitButton.isEnabled = canSubmit(snapshot: snapshot) && model.canSend && !isSubmitting
    }

    private func canSubmit(snapshot: SecretSnapshot) -> Bool {
        var nonEmpty = 0
        for field in snapshot.fields {
            let trimmed = (values[field.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if !field.optional { return false }
            } else {
                nonEmpty += 1
            }
        }
        return nonEmpty > 0
    }

    private func privacyNote(for retention: SecretRetention) -> String {
        switch retention {
        case .ephemeral:
            String(localized: "Sealed for this bot · Cleared after use")
        case .task:
            String(localized: "Sealed for this bot · Cleared when this task ends")
        case .vault:
            String(localized: "Sealed for this bot · Saved to vault")
        }
    }
}

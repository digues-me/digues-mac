import CryptoKit
import Foundation

/// Lifecycle state of a `webxdc-native` `secret` v1 card.
enum SecretState: String, Sendable, Equatable {
    case open
    case received
    case cancelled
    case expired

    nonisolated var isTerminal: Bool {
        self != .open
    }
}

/// Input field kind in a `secret` v1 card.
enum SecretFieldKind: String, Sendable, Equatable {
    case secret
    case text
}

/// How the bot intends to retain the submitted secret.
enum SecretRetention: String, Sendable, Equatable {
    case ephemeral
    case task
    case vault
}

/// Autofill hint for a `secret` v1 field. Defaults to `.off` so ephemeral API tokens never trigger password save prompts.
enum SecretAutocomplete: String, Sendable, Equatable {
    case off
    case username
    case password
    case oneTimeCode = "one-time-code"
}

/// One field requested in a `secret` v1 card.
struct SecretField: Sendable, Equatable, Identifiable {
    let id: String
    let label: String
    let kind: SecretFieldKind
    let placeholder: String?
    let optional: Bool
    let autocomplete: SecretAutocomplete

    init(
        id: String,
        label: String,
        kind: SecretFieldKind,
        placeholder: String?,
        optional: Bool,
        autocomplete: SecretAutocomplete = .off
    ) {
        self.id = id
        self.label = label
        self.kind = kind
        self.placeholder = placeholder
        self.optional = optional
        self.autocomplete = autocomplete
    }
}

/// Validated `secret` v1 snapshot sent by the bot.
struct SecretSnapshot: Sendable, Equatable {
    let seq: Int
    let state: SecretState
    let title: String?
    let prompt: String
    let url: URL?
    let retention: SecretRetention
    let allowedHosts: [String]
    let error: String?
    let handoffPk: String
    let fields: [SecretField]
    let expiresAt: Int
}

/// Optimistic action sent by the client before the bot echoes a terminal snapshot.
enum SecretPendingAction: Sendable, Equatable {
    case submit
    case dismiss
}

/// Reduced state for a single `secret` v1 card.
struct SecretReducedState: Sendable, Equatable {
    let snapshot: SecretSnapshot?
    let pendingAction: SecretPendingAction?

    nonisolated static let empty = SecretReducedState(snapshot: nil, pendingAction: nil)
}

/// Cryptographic sealing/unsealing for `secret` v1 (X25519 + HKDF-SHA256 + ChaCha20-Poly1305).
enum SecretCrypto {
    nonisolated static let sealInfo = Data("agent-chat-controls:secret:v1".utf8)
    nonisolated static let sealVersion: UInt8 = 0x01
    nonisolated static let maxPlaintextBytes = 4_096

    enum CryptoError: Error, Equatable {
        case invalidPublicKey
        case invalidPrivateKey
        case invalidSharedSecret
        case invalidSealedPayload
        case plaintextTooLarge
        case invalidPlaintextJSON
    }

    nonisolated static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    nonisolated static func base64URLDecode(_ string: String) -> Data? {
        var base64 =
            string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: base64)
    }

    nonisolated static func seal(values: [String: String], handoffPk: String) throws -> String {
        guard let recipientPk = base64URLDecode(handoffPk), recipientPk.count == 32 else {
            throw CryptoError.invalidPublicKey
        }
        let recipientKey: Curve25519.KeyAgreement.PublicKey
        do {
            recipientKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipientPk)
        } catch {
            throw CryptoError.invalidPublicKey
        }

        let plaintext = try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])
        guard !plaintext.isEmpty, plaintext.count <= maxPlaintextBytes else {
            throw CryptoError.plaintextTooLarge
        }

        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let epk = ephemeral.publicKey.rawRepresentation
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: recipientKey)
        if shared.withUnsafeBytes({ $0.allSatisfy { $0 == 0 } }) {
            throw CryptoError.invalidSharedSecret
        }

        var salt = Data(capacity: 64)
        salt.append(epk)
        salt.append(recipientPk)
        let okmKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: salt, sharedInfo: sealInfo, outputByteCount: 44)
        let okm = okmKey.withUnsafeBytes { Data($0) }
        let key = SymmetricKey(data: okm[0..<32])
        let nonce = try ChaChaPoly.Nonce(data: okm[32..<44])

        var aad = Data(capacity: sealInfo.count + 64)
        aad.append(sealInfo)
        aad.append(epk)
        aad.append(recipientPk)

        let sealedBox = try ChaChaPoly.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
        var raw = Data(capacity: 1 + 32 + sealedBox.ciphertext.count + 16)
        raw.append(sealVersion)
        raw.append(epk)
        raw.append(sealedBox.ciphertext)
        raw.append(sealedBox.tag)
        return base64URLEncode(raw)
    }

    nonisolated static func unseal(
        sealed: String, handoffPk: String, privateKeyRaw: Data
    ) throws -> [String: String] {
        guard let recipientPk = base64URLDecode(handoffPk), recipientPk.count == 32 else {
            throw CryptoError.invalidPublicKey
        }
        guard privateKeyRaw.count == 32 else {
            throw CryptoError.invalidPrivateKey
        }
        guard let raw = base64URLDecode(sealed), raw.count >= 1 + 32 + 2 + 16, raw[0] == sealVersion else {
            throw CryptoError.invalidSealedPayload
        }

        let epk = Data(raw[1..<33])
        let tag = Data(raw[(raw.count - 16)..<raw.count])
        let ciphertext = Data(raw[33..<(raw.count - 16)])

        let privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKeyRaw)
        let ephemeralPublic = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: epk)
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: ephemeralPublic)
        if shared.withUnsafeBytes({ $0.allSatisfy { $0 == 0 } }) {
            throw CryptoError.invalidSharedSecret
        }

        var salt = Data(capacity: 64)
        salt.append(epk)
        salt.append(recipientPk)
        let okmKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: salt, sharedInfo: sealInfo, outputByteCount: 44)
        let okm = okmKey.withUnsafeBytes { Data($0) }
        let key = SymmetricKey(data: okm[0..<32])
        let nonce = try ChaChaPoly.Nonce(data: okm[32..<44])

        var aad = Data(capacity: sealInfo.count + 64)
        aad.append(sealInfo)
        aad.append(epk)
        aad.append(recipientPk)

        let box = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        let plaintext = try ChaChaPoly.open(box, using: key, authenticating: aad)
        guard plaintext.count <= maxPlaintextBytes,
            let obj = try JSONSerialization.jsonObject(with: plaintext) as? [String: String]
        else {
            throw CryptoError.invalidPlaintextJSON
        }
        return obj
    }
}

/// Pure reducer and wire encoder for `agent-chat-controls` `secret` v1 status updates.
enum SecretReducer {
    nonisolated static let maxUpdateBytes = 8_192

    nonisolated static func isValidId(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1...32).contains(bytes.count) else { return false }
        return bytes.allSatisfy { b in
            (65...90).contains(b) || (97...122).contains(b) || (48...57).contains(b) || b == 95 || b == 45
        }
    }

    nonisolated static func isValidBase64URL(_ value: String, minLength: Int, maxLength: Int) -> Bool {
        let bytes = Array(value.utf8)
        guard (minLength...maxLength).contains(bytes.count) else { return false }
        return bytes.allSatisfy { b in
            (65...90).contains(b) || (97...122).contains(b) || (48...57).contains(b) || b == 95 || b == 45
        }
    }

    private nonisolated static func exactInt(_ value: Any?) -> Int? {
        guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let dbl = num.doubleValue
        guard dbl.isFinite, floor(dbl) == dbl, dbl >= Double(Int.min), dbl <= Double(Int.max) else { return nil }
        return Int(dbl)
    }

    private nonisolated static func exactBool(_ value: Any?) -> Bool? {
        guard let num = value as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else { return nil }
        return num.boolValue
    }

    private nonisolated static func isAbsent(_ value: Any?) -> Bool {
        value == nil || value is NSNull
    }

    private nonisolated static func parseURL(_ raw: Any?) -> (ok: Bool, value: URL?) {
        if isAbsent(raw) { return (true, nil) }
        guard let str = raw as? String,
            let cleaned = WebxdcTextSanitizer.sanitize(str, maxCodePoints: 512),
            let parsed = URL(string: cleaned),
            let scheme = parsed.scheme?.lowercased(),
            scheme == "https" || scheme == "http",
            let host = parsed.host, !host.isEmpty
        else { return (false, nil) }
        return (true, parsed)
    }

    nonisolated static func parseSnapshot(_ payload: [String: Any]) -> SecretSnapshot? {
        guard exactInt(payload["v"]) == 1,
            isAbsent(payload["action"]),
            let seq = exactInt(payload["seq"]), seq >= 1,
            let stateRaw = payload["state"] as? String,
            let state = SecretState(rawValue: stateRaw)
        else { return nil }

        let title: String?
        if isAbsent(payload["title"]) {
            title = nil
        } else if let raw = payload["title"] as? String,
            let cleaned = WebxdcTextSanitizer.sanitize(raw, maxCodePoints: 80)
        {
            title = cleaned
        } else {
            return nil
        }

        guard let promptRaw = payload["prompt"] as? String,
            let prompt = WebxdcTextSanitizer.sanitize(promptRaw, maxCodePoints: 500, multiline: true)
        else { return nil }

        let urlParsed = parseURL(payload["url"])
        guard urlParsed.ok else { return nil }

        let retention: SecretRetention
        if isAbsent(payload["retention"]) {
            retention = .ephemeral
        } else if let raw = payload["retention"] as? String, let parsed = SecretRetention(rawValue: raw) {
            retention = parsed
        } else {
            return nil
        }

        var allowedHosts: [String] = []
        if !isAbsent(payload["allowedHosts"]) {
            guard let rawHosts = payload["allowedHosts"] as? [String], (1...8).contains(rawHosts.count) else {
                return nil
            }
            var seen = Set<String>()
            for rawHost in rawHosts {
                guard let cleaned = WebxdcTextSanitizer.sanitize(rawHost, maxCodePoints: 120),
                    !cleaned.contains(where: { $0.isWhitespace })
                else { return nil }
                let lower = cleaned.lowercased()
                if seen.insert(lower).inserted {
                    allowedHosts.append(lower)
                }
            }
        }

        let error: String?
        if isAbsent(payload["error"]) {
            error = nil
        } else if state == .open, let raw = payload["error"] as? String,
            let cleaned = WebxdcTextSanitizer.sanitize(raw, maxCodePoints: 200)
        {
            error = cleaned
        } else {
            return nil
        }

        guard let handoffPk = payload["handoff_pk"] as? String,
            isValidBase64URL(handoffPk, minLength: 43, maxLength: 43)
        else { return nil }

        guard let rawFields = payload["fields"] as? [[String: Any]],
            (1...8).contains(rawFields.count)
        else { return nil }

        var seenIds = Set<String>()
        var fields: [SecretField] = []
        fields.reserveCapacity(rawFields.count)
        for item in rawFields {
            guard let id = item["id"] as? String, isValidId(id), seenIds.insert(id).inserted,
                let labelRaw = item["label"] as? String,
                let label = WebxdcTextSanitizer.sanitize(labelRaw, maxCodePoints: 60),
                let kindRaw = item["kind"] as? String,
                let kind = SecretFieldKind(rawValue: kindRaw)
            else { return nil }

            let placeholder: String?
            if isAbsent(item["placeholder"]) {
                placeholder = nil
            } else if let pRaw = item["placeholder"] as? String,
                let p = WebxdcTextSanitizer.sanitize(pRaw, maxCodePoints: 60)
            {
                placeholder = p
            } else {
                return nil
            }

            let optional: Bool
            if isAbsent(item["optional"]) {
                optional = false
            } else if let opt = exactBool(item["optional"]) {
                optional = opt
            } else {
                return nil
            }

            let autocomplete: SecretAutocomplete
            if isAbsent(item["autocomplete"]) {
                autocomplete = .off
            } else if let acRaw = item["autocomplete"] as? String, let ac = SecretAutocomplete(rawValue: acRaw) {
                autocomplete = ac
            } else {
                return nil
            }

            fields.append(
                SecretField(
                    id: id, label: label, kind: kind, placeholder: placeholder, optional: optional,
                    autocomplete: autocomplete))
        }

        guard let expiresAt = exactInt(payload["expiresAt"]), expiresAt >= 1 else { return nil }

        return SecretSnapshot(
            seq: seq,
            state: state,
            title: title,
            prompt: prompt,
            url: urlParsed.value,
            retention: retention,
            allowedHosts: allowedHosts,
            error: error,
            handoffPk: handoffPk,
            fields: fields,
            expiresAt: expiresAt
        )
    }

    nonisolated static func parseAction(_ payload: [String: Any]) -> SecretPendingAction? {
        guard exactInt(payload["v"]) == 1,
            isAbsent(payload["seq"]),
            let action = payload["action"] as? String
        else { return nil }

        if action == "dismiss" {
            guard isAbsent(payload["sealed"]) else { return nil }
            return .dismiss
        }
        if action == "submit" {
            guard let sealed = payload["sealed"] as? String,
                isValidBase64URL(sealed, minLength: 68, maxLength: 5_600)
            else { return nil }
            return .submit
        }
        return nil
    }

    nonisolated static func reduce(
        _ payloads: [[String: Any]], initial: SecretReducedState = .empty
    ) -> SecretReducedState {
        var snapshot = initial.snapshot
        var pendingAction = initial.pendingAction

        for payload in payloads {
            guard exactInt(payload["v"]) == 1 else { continue }
            if let current = snapshot, current.state.isTerminal { continue }

            if !isAbsent(payload["seq"]) {
                guard let next = parseSnapshot(payload) else { continue }
                if let current = snapshot, next.seq <= current.seq { continue }
                snapshot = next
                pendingAction = nil
                continue
            }

            if !isAbsent(payload["action"]) {
                guard let current = snapshot, current.state == .open, pendingAction == nil else { continue }
                guard let action = parseAction(payload) else { continue }
                pendingAction = action
            }
        }

        return SecretReducedState(snapshot: snapshot, pendingAction: pendingAction)
    }

    nonisolated static func decodeAndReduceIncremental(
        json: String, initial: SecretReducedState, lastSerial: Int
    ) -> (state: SecretReducedState, lastSerial: Int) {
        guard let data = json.data(using: .utf8),
            let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else {
            return (initial, lastSerial)
        }
        var maxSerial = lastSerial
        var payloads: [[String: Any]] = []
        payloads.reserveCapacity(items.count)
        for item in items {
            if let serial = exactInt(item["serial"]), serial > maxSerial {
                maxSerial = serial
            }
            if let payload = item["payload"] as? [String: Any] {
                payloads.append(payload)
            }
        }
        return (reduce(payloads, initial: initial), maxSerial)
    }

    nonisolated static func encodeSubmit(
        values: [String: String], snapshot: SecretSnapshot, now: Date = Date()
    ) -> (action: SecretPendingAction, json: String)? {
        guard snapshot.state == .open else { return nil }
        guard Int(now.timeIntervalSince1970) < snapshot.expiresAt else { return nil }

        var cleaned: [String: String] = [:]
        for field in snapshot.fields {
            let trimmed = (values[field.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if !field.optional { return nil }
                continue
            }
            cleaned[field.id] = trimmed
        }
        guard !cleaned.isEmpty else { return nil }

        guard let sealed = try? SecretCrypto.seal(values: cleaned, handoffPk: snapshot.handoffPk) else {
            return nil
        }

        let envelope: [String: Any] = [
            "payload": [
                "v": 1,
                "action": "submit",
                "sealed": sealed,
            ] as [String: Any],
            "summary": "Submitted",
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: envelope),
            data.count <= maxUpdateBytes,
            let json = String(data: data, encoding: .utf8)
        else { return nil }
        return (.submit, json)
    }

    nonisolated static func encodeDismiss(snapshot: SecretSnapshot) -> (action: SecretPendingAction, json: String)? {
        guard snapshot.state == .open else { return nil }
        let envelope: [String: Any] = [
            "payload": [
                "v": 1,
                "action": "dismiss",
            ] as [String: Any],
            "summary": "Declined",
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: envelope),
            data.count <= maxUpdateBytes,
            let json = String(data: data, encoding: .utf8)
        else { return nil }
        return (.dismiss, json)
    }
}

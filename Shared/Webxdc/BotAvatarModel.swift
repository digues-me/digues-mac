import CoreGraphics
import Foundation
import ImageIO

/// Validated `avatar.json` manifest from a `webxdc-native` `bot-avatar` v1 `.avatar.xdc` pack.
struct BotAvatarManifest: Sendable, Equatable {
    struct StateSpec: Sendable, Equatable {
        let file: String
        let loop: Bool
    }

    nonisolated static let filePath = "avatar.json"
    nonisolated static let maxManifestBytes = 8_192
    nonisolated static let maxStates = 8
    nonisolated static let maxLottieBytes = 256 * 1024
    nonisolated static let maxStateFrames = 32
    nonisolated static let maxPosterBytes = 512 * 1024
    nonisolated static let maxPosterSide = 512
    nonisolated static let maxArchiveBytes = 1024 * 1024

    nonisolated static let allowedStates: Set<PresenceKind> = [
        .idle, .thinking, .searching, .working, .waitingForUser, .speaking, .done, .error,
    ]

    let rev: Int
    let poster: String
    let states: [PresenceKind: StateSpec]

    private struct RawManifest: Decodable {
        struct RawState: Decodable {
            let file: String
            let loop: Bool
        }
        let v: Int
        let rev: Int
        let poster: String
        let states: [String: RawState]
    }

    nonisolated static func parse(_ data: Data) -> BotAvatarManifest? {
        guard data.count <= maxManifestBytes,
            let raw = try? JSONDecoder().decode(RawManifest.self, from: data),
            raw.v == 1,
            raw.rev >= 1,
            isSafeFilename(raw.poster, extensions: [".png", ".webp"]),
            (1...maxStates).contains(raw.states.count)
        else { return nil }

        var parsedStates: [PresenceKind: StateSpec] = [:]
        for (key, value) in raw.states {
            guard let kind = PresenceKind(rawValue: key),
                allowedStates.contains(kind),
                isSafeFilename(value.file, extensions: [".tgs", ".json", ".webp", ".png"])
            else { return nil }
            parsedStates[kind] = StateSpec(file: value.file, loop: value.loop)
        }
        return BotAvatarManifest(rev: raw.rev, poster: raw.poster, states: parsedStates)
    }

    nonisolated static func isSafeFilename(_ name: String, extensions: [String]) -> Bool {
        let bytes = Array(name.utf8)
        guard (5...128).contains(bytes.count), !name.contains(".."), !name.hasPrefix(".") else { return false }
        let first = bytes[0]
        guard (65...90).contains(first) || (97...122).contains(first) || (48...57).contains(first) else {
            return false
        }
        let validChars = bytes.allSatisfy { b in
            (65...90).contains(b) || (97...122).contains(b) || (48...57).contains(b)
                || b == 46 || b == 95 || b == 45
        }
        guard validChars else { return false }
        return extensions.contains { name.hasSuffix($0) }
    }
}

/// Validated, unpacked `bot-avatar` v1 pack ready to render in the chat header.
struct BotAvatar: Sendable {
    struct AnimatedFrame: Sendable {
        let image: CGImage
        let duration: TimeInterval
    }

    enum Media: Sendable {
        case lottie(LottieSticker.Animation)
        case frames([AnimatedFrame])
    }

    struct StateClip: Sendable {
        let media: Media
        let loop: Bool
        let cacheKey: String
    }

    let rev: Int
    let posterImage: CGImage
    let states: [PresenceKind: StateClip]
    let estimatedDecodedBytes: Int

    func clip(for kind: PresenceKind) -> StateClip? {
        if let exact = states[kind] { return exact }
        if kind == .searching { return states[.thinking] ?? states[.working] ?? states[.idle] }
        return states[.idle]
    }
}

/// Validates and loads `.avatar.xdc` archives off the main actor.
enum BotAvatarLoader {
    private nonisolated static let allowedPosterTypes: Set<String> = [
        "public.png",
        "org.webmproject.webp",
    ]

    @concurrent nonisolated static func load(file: String, keyPrefix: String) async -> BotAvatar? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: file), options: .alwaysMapped) else { return nil }
        return parse(archiveData: data, keyPrefix: keyPrefix)
    }

    nonisolated static func parse(archiveData: Data, keyPrefix: String) -> BotAvatar? {
        guard archiveData.count <= BotAvatarManifest.maxArchiveBytes,
            let archive = StickerPackArchive(archiveData)
        else { return nil }

        // Check total uncompressed archive size and path safety before unpacking any entry.
        var totalUncompressed = 0
        for (name, entry) in archive.entries {
            if name.contains("..") || name.hasPrefix("/") || name.contains("\\") { return nil }
            totalUncompressed += entry.size
            if totalUncompressed > BotAvatarManifest.maxArchiveBytes { return nil }
        }

        guard let native = WebxdcNativeManifest.read(from: archive),
            WebxdcNativeType.resolve(native) == .botAvatarV1,
            let avatarData = archive.read(BotAvatarManifest.filePath, limit: BotAvatarManifest.maxManifestBytes),
            let manifest = BotAvatarManifest.parse(avatarData)
        else { return nil }

        guard let posterData = archive.read(manifest.poster, limit: BotAvatarManifest.maxPosterBytes),
            let posterImage = decodeValidPosterImage(posterData)
        else { return nil }

        var clips: [PresenceKind: BotAvatar.StateClip] = [:]
        var decodedByFile: [String: BotAvatar.Media] = [:]
        var decodedBytes = posterImage.bytesPerRow * posterImage.height
        let maxAvatarDecodedBytes = 16 * 1024 * 1024
        for (kind, spec) in manifest.states {
            let media: BotAvatar.Media
            if let reused = decodedByFile[spec.file] {
                media = reused
            } else {
                guard let raw = archive.read(spec.file, limit: BotAvatarManifest.maxLottieBytes) else { return nil }
                let parsed: BotAvatar.Media?
                if spec.file.hasSuffix(".tgs") {
                    parsed = LottieSticker.gunzip(raw, limit: BotAvatarManifest.maxLottieBytes)
                        .flatMap(LottieSticker.parseJSON)
                        .map(BotAvatar.Media.lottie)
                } else if spec.file.hasSuffix(".json") {
                    parsed = LottieSticker.parseJSON(raw).map(BotAvatar.Media.lottie)
                } else if spec.file.hasSuffix(".png") {
                    parsed = decodeValidAnimatedFrames(raw, maxFrames: 1).map(BotAvatar.Media.frames)
                } else {
                    parsed = decodeValidAnimatedFrames(raw).map(BotAvatar.Media.frames)
                }
                guard let parsed else { return nil }
                if case .frames(let frames) = parsed {
                    let frameBytes = frames.reduce(0) { $0 + $1.image.bytesPerRow * $1.image.height }
                    decodedBytes += frameBytes
                    guard decodedBytes <= maxAvatarDecodedBytes else { return nil }
                }
                decodedByFile[spec.file] = parsed
                media = parsed
            }
            clips[kind] = BotAvatar.StateClip(
                media: media,
                loop: spec.loop,
                cacheKey: "\(keyPrefix)#rev\(manifest.rev)#\(spec.file)"
            )
        }

        return BotAvatar(
            rev: manifest.rev, posterImage: posterImage, states: clips, estimatedDecodedBytes: decodedBytes)
    }

    private nonisolated static func decodeValidPosterImage(_ data: Data) -> CGImage? {
        guard let frames = decodeValidAnimatedFrames(data, maxFrames: 1), let first = frames.first else {
            return nil
        }
        return first.image
    }

    private nonisolated static func decodeValidAnimatedFrames(
        _ data: Data, maxFrames: Int = BotAvatarManifest.maxStateFrames
    ) -> [BotAvatar.AnimatedFrame]? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let uti = CGImageSourceGetType(source) as String?,
            allowedPosterTypes.contains(uti)
        else { return nil }

        let count = CGImageSourceGetCount(source)
        guard count >= 1, count <= maxFrames else { return nil }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 224,
        ]

        var frames: [BotAvatar.AnimatedFrame] = []
        frames.reserveCapacity(count)
        for index in 0..<count {
            guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                let width = props[kCGImagePropertyPixelWidth] as? Int,
                let height = props[kCGImagePropertyPixelHeight] as? Int,
                width > 0, height > 0,
                width <= BotAvatarManifest.maxPosterSide,
                height <= BotAvatarManifest.maxPosterSide,
                let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
            else { return nil }

            let delay = frameDelay(from: props)
            frames.append(BotAvatar.AnimatedFrame(image: image, duration: delay))
        }
        return frames
    }

    private nonisolated static func frameDelay(from props: [CFString: Any]) -> TimeInterval {
        if let webp = props[kCGImagePropertyWebPDictionary] as? [CFString: Any] {
            if let unclamped = webp[kCGImagePropertyWebPUnclampedDelayTime] as? Double, unclamped > 0 {
                return min(max(unclamped, 0.04), 2.0)
            }
            if let clamped = webp[kCGImagePropertyWebPDelayTime] as? Double, clamped > 0 {
                return min(max(clamped, 0.04), 2.0)
            }
        }
        return 0.12
    }
}

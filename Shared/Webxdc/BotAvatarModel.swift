import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Validated `avatar.json` manifest from a `webxdc-native` `bot-avatar` v1 `.avatar.xdc` pack.
struct BotAvatarManifest: Sendable, Equatable {
    enum Presentation: String, Sendable, Equatable, Codable {
        case floating
        case circle
    }

    struct StateSpec: Sendable, Equatable {
        let file: String
        let fallback: String?
        let loop: Bool

        init(file: String, fallback: String? = nil, loop: Bool) {
            self.file = file
            self.fallback = fallback
            self.loop = loop
        }

        nonisolated var usesVideo: Bool {
            BotAvatarManifest.isVideoFilename(file) || fallback.map(BotAvatarManifest.isVideoFilename) == true
        }
    }

    nonisolated static let filePath = "avatar.json"
    nonisolated static let maxManifestBytes = 8_192
    nonisolated static let maxStates = 8
    nonisolated static let maxLottieBytes = 256 * 1024
    nonisolated static let maxVideoBytes = 1_536 * 1024
    nonisolated static let maxVideoDuration: TimeInterval = 12.0
    nonisolated static let maxStateFrames = 32
    nonisolated static let maxPosterBytes = 512 * 1024
    nonisolated static let maxPosterSide = 512
    nonisolated static let maxArchiveBytes = 1024 * 1024
    nonisolated static let maxVideoArchiveBytes = 8 * 1024 * 1024

    nonisolated static let allowedStates: Set<PresenceKind> = [
        .idle, .thinking, .searching, .working, .waitingForUser, .speaking, .done, .error,
    ]

    let rev: Int
    let poster: String
    let flat: String?
    let presentation: Presentation
    let states: [PresenceKind: StateSpec]

    nonisolated var hasVideoStates: Bool {
        states.values.contains { $0.usesVideo }
    }

    nonisolated var effectiveMaxArchiveBytes: Int {
        hasVideoStates ? Self.maxVideoArchiveBytes : Self.maxArchiveBytes
    }

    private struct RawManifest: Decodable {
        struct RawState: Decodable {
            let file: String
            let fallback: String?
            let loop: Bool
        }
        let v: Int
        let rev: Int
        let poster: String
        let flat: String?
        let presentation: String?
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

        if let flat = raw.flat, !isSafeFilename(flat, extensions: [".png", ".webp"]) {
            return nil
        }

        let presentation: Presentation
        if let rawPresentation = raw.presentation {
            guard let parsed = Presentation(rawValue: rawPresentation) else { return nil }
            presentation = parsed
        } else {
            presentation = .circle
        }

        let stateExtensions = [".tgs", ".json", ".webp", ".png", ".mov", ".webm"]
        var parsedStates: [PresenceKind: StateSpec] = [:]
        for (key, value) in raw.states {
            guard let kind = PresenceKind(rawValue: key),
                allowedStates.contains(kind),
                isSafeFilename(value.file, extensions: stateExtensions)
            else { return nil }
            if let fallback = value.fallback, !isSafeFilename(fallback, extensions: stateExtensions) {
                return nil
            }
            parsedStates[kind] = StateSpec(file: value.file, fallback: value.fallback, loop: value.loop)
        }
        return BotAvatarManifest(
            rev: raw.rev,
            poster: raw.poster,
            flat: raw.flat,
            presentation: presentation,
            states: parsedStates
        )
    }

    nonisolated static func isVideoFilename(_ name: String) -> Bool {
        name.hasSuffix(".mov") || name.hasSuffix(".webm")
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

/// Validated, unpacked `bot-avatar` v1 pack ready to render in the chat header, chat list, and profile.
struct BotAvatar: Sendable {
    struct AnimatedFrame: Sendable {
        let image: CGImage
        let duration: TimeInterval
    }

    enum Media: Sendable {
        case lottie(LottieSticker.Animation)
        case frames([AnimatedFrame])
        case video(URL)
    }

    struct StateClip: Sendable {
        let media: Media
        let loop: Bool
        let cacheKey: String
    }

    let rev: Int
    let presentation: BotAvatarManifest.Presentation
    let posterImage: CGImage
    let posterURL: URL?
    let idleWebPURL: URL?
    let states: [PresenceKind: StateClip]
    let estimatedDecodedBytes: Int

    nonisolated init(
        rev: Int,
        presentation: BotAvatarManifest.Presentation,
        posterImage: CGImage,
        posterURL: URL?,
        idleWebPURL: URL? = nil,
        states: [PresenceKind: StateClip],
        estimatedDecodedBytes: Int
    ) {
        self.rev = rev
        self.presentation = presentation
        self.posterImage = posterImage
        self.posterURL = posterURL
        self.idleWebPURL = idleWebPURL
        self.states = states
        self.estimatedDecodedBytes = estimatedDecodedBytes
    }

    nonisolated var idleVideoURL: URL? {
        guard let idle = states[.idle], case .video(let url) = idle.media else { return nil }
        return url
    }

    func clip(for kind: PresenceKind) -> StateClip? {
        if let exact = states[kind] { return exact }
        if kind == .searching { return states[.thinking] ?? states[.working] ?? states[.idle] }
        return states[.idle]
    }
}

/// Persisted lightweight metadata written beside `poster.png` and extracted idle clips for instant frame-0 startup.
struct PersistedBotAvatarMeta: Codable, Sendable, Equatable {
    let rev: Int
    let presentation: BotAvatarManifest.Presentation
    let idleVideoFile: String?
    let idleWebPFile: String?

    nonisolated init(
        rev: Int,
        presentation: BotAvatarManifest.Presentation,
        idleVideoFile: String?,
        idleWebPFile: String? = nil
    ) {
        self.rev = rev
        self.presentation = presentation
        self.idleVideoFile = idleVideoFile
        self.idleWebPFile = idleWebPFile
    }
}

/// Validates and loads `.avatar.xdc` archives off the main actor.
enum BotAvatarLoader {
    private nonisolated static let allowedPosterTypes: Set<String> = [
        "public.png",
        "org.webmproject.webp",
    ]
    private nonisolated static let maxAvatarDecodedBytes = 16 * 1024 * 1024

    @concurrent nonisolated static func load(
        file: String,
        keyPrefix: String,
        cacheDirectory: URL? = nil
    ) async -> BotAvatar? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: file), options: .alwaysMapped) else { return nil }
        return await parseAsync(archiveData: data, keyPrefix: keyPrefix, cacheDirectory: cacheDirectory)
    }

    /// Synchronous parser for Lottie and image-only packs (used by existing unit tests and non-video archives).
    nonisolated static func parse(archiveData: Data, keyPrefix: String) -> BotAvatar? {
        guard let prepared = prepareArchive(archiveData) else { return nil }
        guard !prepared.manifest.hasVideoStates else { return nil }
        return parseNonVideoStates(prepared: prepared, keyPrefix: keyPrefix, posterURL: nil)
    }

    /// Full async parser supporting Lottie, WebP/PNG, and hardware-decoded HEVC+Alpha `.mov` packs with disk caching.
    @concurrent nonisolated static func parseAsync(
        archiveData: Data,
        keyPrefix: String,
        cacheDirectory: URL? = nil
    ) async -> BotAvatar? {
        guard let prepared = prepareArchive(archiveData) else { return nil }
        let manifest = prepared.manifest
        let archive = prepared.archive
        let posterImage = prepared.posterImage

        guard manifest.hasVideoStates else {
            // Validate all state entries before writing anything to disk so rejected packs leave no cache behind.
            guard let parsed = parseNonVideoStates(prepared: prepared, keyPrefix: keyPrefix, posterURL: nil) else {
                return nil
            }
            guard let cacheDirectory else { return parsed }
            let persisted = persistNonVideoAssets(
                posterImage: posterImage,
                archive: archive,
                manifest: manifest,
                destination: cacheDirectory
            )
            return BotAvatar(
                rev: parsed.rev,
                presentation: parsed.presentation,
                posterImage: parsed.posterImage,
                posterURL: persisted.posterURL,
                idleWebPURL: persisted.idleWebPURL,
                states: parsed.states,
                estimatedDecodedBytes: parsed.estimatedDecodedBytes
            )
        }

        // Extract only manifest-referenced video files into a temp folder, validate each via AVURLAsset,
        // then atomically move to `cacheDirectory` (prevents zip-slip and partial writes).
        let targetDir =
            cacheDirectory
            ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("digues-bot-avatar-\(UUID().uuidString)", isDirectory: true)
        let stagingDir = targetDir.deletingLastPathComponent()
            .appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)

        let fm = FileManager.default
        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        var succeeded = false
        defer {
            if !succeeded {
                try? fm.removeItem(at: stagingDir)
            }
        }

        // Write downsampled 180px transparent poster.png for instant frame-0 chat list hydration.
        let stagedPosterURL = stagingDir.appendingPathComponent("poster.png")
        guard writePNG(posterImage, to: stagedPosterURL, maxSide: 180) else { return nil }

        // Deduplicate video validation per filename.
        var validatedMovFiles: Set<String> = []
        var pendingClips: [(PresenceKind, String?, Bool)] = []

        for (kind, spec) in manifest.states {
            // Pick the Apple-playable .mov file between primary `file` and optional `fallback`.
            let movName: String?
            if spec.file.hasSuffix(".mov") {
                movName = spec.file
            } else if let fb = spec.fallback, fb.hasSuffix(".mov") {
                movName = fb
            } else {
                movName = nil
            }

            // Validate sizes of both referenced entries even if Apple only plays `.mov`.
            let primaryLimit =
                BotAvatarManifest.isVideoFilename(spec.file)
                ? BotAvatarManifest.maxVideoBytes : BotAvatarManifest.maxLottieBytes
            guard let primaryEntry = archive.entries[spec.file],
                primaryEntry.size > 0, primaryEntry.size <= primaryLimit
            else { return nil }

            if let fb = spec.fallback {
                let fbLimit =
                    BotAvatarManifest.isVideoFilename(fb)
                    ? BotAvatarManifest.maxVideoBytes : BotAvatarManifest.maxLottieBytes
                guard let fbEntry = archive.entries[fb],
                    fbEntry.size > 0, fbEntry.size <= fbLimit
                else { return nil }
            }

            if let movName {
                if !validatedMovFiles.contains(movName) {
                    guard let movData = archive.read(movName, limit: BotAvatarManifest.maxVideoBytes) else {
                        return nil
                    }
                    let stagedMovURL = stagingDir.appendingPathComponent(movName)
                    do {
                        try movData.write(to: stagedMovURL, options: .atomic)
                    } catch {
                        return nil
                    }
                    guard await validateVideo(at: stagedMovURL, requireAlpha: manifest.presentation == .floating) else {
                        return nil
                    }
                    validatedMovFiles.insert(movName)
                }
                pendingClips.append((kind, movName, spec.loop))
            } else {
                // WebM-only state on Apple platforms falls back cleanly to static poster per spec.
                pendingClips.append((kind, nil, spec.loop))
            }
        }

        let idleMovName = pendingClips.first(where: { $0.0 == .idle })?.1
        let meta = PersistedBotAvatarMeta(
            rev: manifest.rev,
            presentation: manifest.presentation,
            idleVideoFile: idleMovName
        )
        if let metaData = try? JSONEncoder().encode(meta) {
            try? metaData.write(to: stagingDir.appendingPathComponent("meta.json"), options: .atomic)
        }

        guard !Task.isCancelled else { return nil }

        // Atomic install into final cache directory.
        let finalDir: URL
        if fm.fileExists(atPath: targetDir.path) {
            try? fm.removeItem(at: targetDir)
        }
        do {
            try fm.createDirectory(at: targetDir.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: stagingDir, to: targetDir)
            finalDir = targetDir
            succeeded = true
        } catch {
            return nil
        }

        var clips: [PresenceKind: BotAvatar.StateClip] = [:]
        for (kind, movName, loop) in pendingClips {
            if let movName {
                let url = finalDir.appendingPathComponent(movName)
                clips[kind] = BotAvatar.StateClip(
                    media: .video(url),
                    loop: loop,
                    cacheKey: "\(keyPrefix)#rev\(manifest.rev)#\(movName)"
                )
            } else {
                clips[kind] = BotAvatar.StateClip(
                    media: .frames([BotAvatar.AnimatedFrame(image: posterImage, duration: 1.0)]),
                    loop: loop,
                    cacheKey: "\(keyPrefix)#rev\(manifest.rev)#poster"
                )
            }
        }

        let decodedBytes = posterImage.bytesPerRow * posterImage.height
        return BotAvatar(
            rev: manifest.rev,
            presentation: manifest.presentation,
            posterImage: posterImage,
            posterURL: finalDir.appendingPathComponent("poster.png"),
            states: clips,
            estimatedDecodedBytes: decodedBytes
        )
    }

    /// Validates an extracted `.mov` clip: HEVC (`hvc1`), alpha channel present when `requireAlpha` is true
    /// (floating packs), NO audio track, dimensions <= 512x512, and duration > 0 && <= 12s.
    @concurrent nonisolated static func validateVideo(at url: URL, requireAlpha: Bool) async -> Bool {
        let asset = AVURLAsset(url: url)
        do {
            let duration = try await asset.load(.duration)
            let seconds = CMTimeGetSeconds(duration)
            guard seconds.isFinite, seconds > 0, seconds <= BotAvatarManifest.maxVideoDuration else {
                return false
            }

            // Strictly reject any clip carrying an audio track so playback never interrupts user music/calls.
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            guard audioTracks.isEmpty else { return false }

            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            guard let track = videoTracks.first else { return false }

            let naturalSize = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let transformed = naturalSize.applying(transform)
            let width = Int(abs(transformed.width).rounded())
            let height = Int(abs(transformed.height).rounded())
            guard width > 0, height > 0,
                width <= BotAvatarManifest.maxPosterSide,
                height <= BotAvatarManifest.maxPosterSide
            else { return false }

            let formatDescriptions = try await track.load(.formatDescriptions)
            guard let desc = formatDescriptions.first else { return false }
            let codec = CMFormatDescriptionGetMediaSubType(desc)
            guard codec == kCMVideoCodecType_HEVC else { return false }

            if requireAlpha {
                let hasAlpha =
                    (CMFormatDescriptionGetExtension(
                        desc, extensionKey: kCMFormatDescriptionExtension_ContainsAlphaChannel) as? Bool) == true
                return hasAlpha
            }
            return true
        } catch {
            return false
        }
    }

    private struct PreparedArchive {
        let archive: StickerPackArchive
        let manifest: BotAvatarManifest
        let posterImage: CGImage
    }

    private nonisolated static func prepareArchive(_ archiveData: Data) -> PreparedArchive? {
        guard archiveData.count <= BotAvatarManifest.maxVideoArchiveBytes,
            let archive = StickerPackArchive(archiveData)
        else { return nil }

        guard let native = WebxdcNativeManifest.read(from: archive),
            WebxdcNativeType.resolve(native) == .botAvatarV1,
            let avatarData = archive.read(BotAvatarManifest.filePath, limit: BotAvatarManifest.maxManifestBytes),
            let manifest = BotAvatarManifest.parse(avatarData)
        else { return nil }

        let archiveCap = manifest.effectiveMaxArchiveBytes
        guard archiveData.count <= archiveCap else { return nil }

        // Check total uncompressed archive size and path safety before unpacking any entry.
        var totalUncompressed = 0
        for (name, entry) in archive.entries {
            if name.contains("..") || name.hasPrefix("/") || name.contains("\\") { return nil }
            totalUncompressed += entry.size
            if totalUncompressed > archiveCap { return nil }
        }

        guard let posterData = archive.read(manifest.poster, limit: BotAvatarManifest.maxPosterBytes),
            let posterImage = decodeValidPosterImage(posterData)
        else { return nil }

        // Validate optional `flat` image under the same trust and size rules as `poster`.
        if let flat = manifest.flat {
            guard let flatData = archive.read(flat, limit: BotAvatarManifest.maxPosterBytes),
                decodeValidPosterImage(flatData) != nil
            else { return nil }
        }

        return PreparedArchive(archive: archive, manifest: manifest, posterImage: posterImage)
    }

    private nonisolated static func parseNonVideoStates(
        prepared: PreparedArchive,
        keyPrefix: String,
        posterURL: URL?,
        idleWebPURL: URL? = nil
    ) -> BotAvatar? {
        let manifest = prepared.manifest
        let archive = prepared.archive
        let posterImage = prepared.posterImage

        var clips: [PresenceKind: BotAvatar.StateClip] = [:]
        var decodedByFile: [String: BotAvatar.Media] = [:]
        var decodedBytes = posterImage.bytesPerRow * posterImage.height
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
            rev: manifest.rev,
            presentation: manifest.presentation,
            posterImage: posterImage,
            posterURL: posterURL,
            idleWebPURL: idleWebPURL,
            states: clips,
            estimatedDecodedBytes: decodedBytes
        )
    }

    private nonisolated static func persistNonVideoAssets(
        posterImage: CGImage,
        archive: StickerPackArchive,
        manifest: BotAvatarManifest,
        destination: URL
    ) -> (posterURL: URL?, idleWebPURL: URL?) {
        let fm = FileManager.default
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            let stagedPoster = staging.appendingPathComponent("poster.png")
            guard writePNG(posterImage, to: stagedPoster, maxSide: 180) else {
                try? fm.removeItem(at: staging)
                return (nil, nil)
            }
            var idleWebPFile: String? = nil
            if let idleSpec = manifest.states[.idle],
                idleSpec.file.hasSuffix(".webp"),
                let webpData = archive.read(idleSpec.file, limit: BotAvatarManifest.maxLottieBytes)
            {
                let stagedWebP = staging.appendingPathComponent("idle.webp")
                if (try? webpData.write(to: stagedWebP, options: .atomic)) != nil {
                    idleWebPFile = "idle.webp"
                }
            }
            let meta = PersistedBotAvatarMeta(
                rev: manifest.rev,
                presentation: manifest.presentation,
                idleVideoFile: nil,
                idleWebPFile: idleWebPFile
            )
            if let data = try? JSONEncoder().encode(meta) {
                try? data.write(to: staging.appendingPathComponent("meta.json"), options: .atomic)
            }
            if fm.fileExists(atPath: destination.path) {
                try? fm.removeItem(at: destination)
            }
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: staging, to: destination)
            return (
                destination.appendingPathComponent("poster.png"),
                idleWebPFile.map { destination.appendingPathComponent($0) }
            )
        } catch {
            try? fm.removeItem(at: staging)
            return (nil, nil)
        }
    }

    private nonisolated static func writePNG(_ image: CGImage, to url: URL, maxSide: Int) -> Bool {
        let target: CGImage
        if image.width > maxSide || image.height > maxSide {
            let scale = min(CGFloat(maxSide) / CGFloat(image.width), CGFloat(maxSide) / CGFloat(image.height))
            let w = max(1, Int((CGFloat(image.width) * scale).rounded()))
            let h = max(1, Int((CGFloat(image.height) * scale).rounded()))
            if let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                ctx.interpolationQuality = .high
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                target = ctx.makeImage() ?? image
            } else {
                target = image
            }
        } else {
            target = image
        }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(dest, target, nil)
        return CGImageDestinationFinalize(dest)
    }

    private nonisolated static func decodeValidPosterImage(_ data: Data) -> CGImage? {
        guard let frames = decodeValidAnimatedFrames(data, maxFrames: 1), let first = frames.first else {
            return nil
        }
        return first.image
    }

    nonisolated static func decodeValidAnimatedFrames(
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

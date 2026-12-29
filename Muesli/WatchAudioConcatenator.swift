import AVFoundation
import Foundation

enum WatchAudioConcatenatorError: Error, LocalizedError, Equatable {
    case noSegments
    case unreadableSegment(URL)
    case exportSessionCreationFailed
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .noSegments:
            "No Watch audio segments were available to concatenate."
        case .unreadableSegment(let url):
            "Watch audio segment could not be read: \(url.lastPathComponent)."
        case .exportSessionCreationFailed:
            "Could not prepare the audio exporter for Watch recording."
        case .exportFailed(let detail):
            "Could not combine Watch audio segments: \(detail)"
        }
    }
}

struct WatchAudioConcatenationResult: Sendable, Equatable {
    let outputURL: URL
    let totalDuration: TimeInterval
    let segmentDurations: [TimeInterval]
}

/// Losslessly concatenates ordered AAC `.m4a` segments transferred from Apple Watch
/// into one `.m4a` file (using passthrough when segment formats match, falling back
/// to Apple M4A re-encoding if negotiated formats differ across segments).
enum WatchAudioConcatenator {
    static func segmentFileName(index: Int) -> String {
        String(format: "%06d.m4a", index)
    }

    static func orderedSegmentURLs(in directory: URL, count: Int) -> [URL] {
        guard count > 0 else { return [] }
        return (0..<count).map { directory.appendingPathComponent(segmentFileName(index: $0)) }
    }

    /// Combines ordered `.m4a` segments into `destinationURL` using `AVMutableComposition`.
    /// Single-segment inputs copy directly after validating the audio track.
    static func concatenate(
        segmentURLs: [URL],
        destinationURL: URL
    ) async throws -> WatchAudioConcatenationResult {
        guard !segmentURLs.isEmpty else {
            throw WatchAudioConcatenatorError.noSegments
        }

        try Task.checkCancellation()
        let fileManager = FileManager.default
        let destinationDirectory = destinationURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

        if segmentURLs.count == 1 {
            let sourceURL = segmentURLs[0]
            let (_, _, timeRange) = try await loadAudioTrack(from: sourceURL)
            let durationSeconds = max(CMTimeGetSeconds(timeRange.duration), 0)

            if sourceURL.standardizedFileURL != destinationURL.standardizedFileURL {
                let tempURL = destinationDirectory.appendingPathComponent("watch-concat-\(UUID().uuidString).m4a")
                defer { try? fileManager.removeItem(at: tempURL) }
                try fileManager.copyItem(at: sourceURL, to: tempURL)
                try applyDataProtection(to: tempURL)
                try replaceFile(at: destinationURL, with: tempURL)
            } else {
                try applyDataProtection(to: destinationURL)
            }

            return WatchAudioConcatenationResult(
                outputURL: destinationURL,
                totalDuration: durationSeconds,
                segmentDurations: [durationSeconds]
            )
        }

        let composition = AVMutableComposition()
        guard let compositionTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw WatchAudioConcatenatorError.exportSessionCreationFailed
        }

        var cursor = CMTime.zero
        var retainedAssets: [AVURLAsset] = []
        retainedAssets.reserveCapacity(segmentURLs.count)
        var segmentDurations: [TimeInterval] = []
        segmentDurations.reserveCapacity(segmentURLs.count)

        for url in segmentURLs {
            try Task.checkCancellation()
            let (asset, audioTrack, timeRange) = try await loadAudioTrack(from: url)
            retainedAssets.append(asset)
            do {
                try compositionTrack.insertTimeRange(timeRange, of: audioTrack, at: cursor)
            } catch {
                throw WatchAudioConcatenatorError.exportFailed(
                    "Insert \(url.lastPathComponent): \(error.localizedDescription)"
                )
            }
            cursor = CMTimeAdd(cursor, timeRange.duration)
            segmentDurations.append(max(CMTimeGetSeconds(timeRange.duration), 0))
        }

        let tempURL = destinationDirectory.appendingPathComponent("watch-concat-\(UUID().uuidString).m4a")
        defer {
            _ = retainedAssets.count
            try? fileManager.removeItem(at: tempURL)
        }

        do {
            try await exportComposition(composition, to: tempURL, preset: AVAssetExportPresetPassthrough)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Heterogeneous segment sample rates/codecs cannot use passthrough; fall back to M4A encode.
            try? fileManager.removeItem(at: tempURL)
            try await exportComposition(composition, to: tempURL, preset: AVAssetExportPresetAppleM4A)
        }

        try Task.checkCancellation()
        try applyDataProtection(to: tempURL)
        try replaceFile(at: destinationURL, with: tempURL)

        let totalDuration = max(CMTimeGetSeconds(cursor), segmentDurations.reduce(0, +))
        return WatchAudioConcatenationResult(
            outputURL: destinationURL,
            totalDuration: totalDuration,
            segmentDurations: segmentDurations
        )
    }

    private static func exportComposition(
        _ composition: AVMutableComposition,
        to tempURL: URL,
        preset: String
    ) async throws {
        guard let exporter = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw WatchAudioConcatenatorError.exportSessionCreationFailed
        }
        exporter.shouldOptimizeForNetworkUse = false

        do {
            if #available(iOS 18.0, *) {
                try await exporter.export(to: tempURL, as: .m4a)
            } else {
                try await exportLegacy(exporter, to: tempURL)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WatchAudioConcatenatorError.exportFailed(error.localizedDescription)
        }
    }

    private static func loadAudioTrack(from url: URL) async throws -> (AVURLAsset, AVAssetTrack, CMTimeRange) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw WatchAudioConcatenatorError.unreadableSegment(url)
        }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let tracks: [AVAssetTrack]
        let assetDuration: CMTime
        do {
            tracks = try await asset.loadTracks(withMediaType: .audio)
            assetDuration = try await asset.load(.duration)
        } catch {
            throw WatchAudioConcatenatorError.unreadableSegment(url)
        }
        guard let audioTrack = tracks.first else {
            throw WatchAudioConcatenatorError.unreadableSegment(url)
        }
        let loadedRange = (try? await audioTrack.load(.timeRange))
            ?? CMTimeRange(start: .zero, duration: assetDuration)
        let effectiveDuration: CMTime
        if loadedRange.duration.isNumeric, CMTimeCompare(loadedRange.duration, .zero) > 0 {
            effectiveDuration = loadedRange.duration
        } else {
            effectiveDuration = assetDuration
        }
        guard effectiveDuration.isNumeric, CMTimeCompare(effectiveDuration, .zero) > 0 else {
            throw WatchAudioConcatenatorError.unreadableSegment(url)
        }
        let start = loadedRange.start.isNumeric && CMTimeCompare(loadedRange.start, .zero) >= 0
            ? loadedRange.start
            : .zero
        return (asset, audioTrack, CMTimeRange(start: start, duration: effectiveDuration))
    }

    private static func exportLegacy(_ exporter: AVAssetExportSession, to url: URL) async throws {
        exporter.outputURL = url
        exporter.outputFileType = .m4a
        await exporter.export()
        switch exporter.status {
        case .completed:
            return
        case .cancelled:
            throw CancellationError()
        default:
            throw WatchAudioConcatenatorError.exportFailed(
                exporter.error?.localizedDescription ?? "Export status \(exporter.status.rawValue)"
            )
        }
    }

    private static func applyDataProtection(to url: URL) throws {
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
    }

    private static func replaceFile(at destinationURL: URL, with tempURL: URL) throws {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: destinationURL.path) {
            _ = try fileManager.replaceItemAt(destinationURL, withItemAt: tempURL)
        } else {
            try fileManager.moveItem(at: tempURL, to: destinationURL)
        }
    }
}

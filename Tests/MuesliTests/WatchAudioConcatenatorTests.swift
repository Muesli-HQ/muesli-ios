import AVFoundation
import XCTest
@testable import Muesli

final class WatchAudioConcatenatorTests: XCTestCase {
    func testOrderedSegmentURLsUseZeroPaddedNames() {
        let root = URL(fileURLWithPath: "/tmp/watch-segments", isDirectory: true)
        XCTAssertEqual(WatchAudioConcatenator.orderedSegmentURLs(in: root, count: 0), [])
        XCTAssertEqual(
            WatchAudioConcatenator.orderedSegmentURLs(in: root, count: 3).map(\.lastPathComponent),
            ["000000.m4a", "000001.m4a", "000002.m4a"]
        )
    }

    func testConcatenateThrowsForEmptySegments() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("out.m4a")

        do {
            _ = try await WatchAudioConcatenator.concatenate(segmentURLs: [], destinationURL: destination)
            XCTFail("Expected noSegments error")
        } catch let error as WatchAudioConcatenatorError {
            XCTAssertEqual(error, .noSegments)
        }
    }

    func testConcatenateThrowsForMissingSegment() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let missing = directory.appendingPathComponent("000000.m4a")
        let destination = directory.appendingPathComponent("out.m4a")

        do {
            _ = try await WatchAudioConcatenator.concatenate(segmentURLs: [missing], destinationURL: destination)
            XCTFail("Expected unreadableSegment error")
        } catch let error as WatchAudioConcatenatorError {
            XCTAssertEqual(error, .unreadableSegment(missing))
        }
    }

    func testConcatenateSingleSegmentCopiesValidM4A() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let segment0 = directory.appendingPathComponent("000000.m4a")
        try writeAACSegment(to: segment0, durationSeconds: 0.4, frequency: 440)
        let destination = directory.appendingPathComponent("combined-single.m4a")

        let result = try await WatchAudioConcatenator.concatenate(
            segmentURLs: [segment0],
            destinationURL: destination
        )

        XCTAssertEqual(result.outputURL, destination)
        XCTAssertEqual(result.segmentDurations.count, 1)
        XCTAssertGreaterThan(result.totalDuration, 0.25)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))

        let asset = AVURLAsset(url: destination)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertFalse(tracks.isEmpty)
    }

    func testConcatenateMultipleSegmentsProducesCombinedM4A() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let segments = (0..<3).map { directory.appendingPathComponent(WatchAudioConcatenator.segmentFileName(index: $0)) }
        for (index, url) in segments.enumerated() {
            try writeAACSegment(to: url, durationSeconds: 0.35, frequency: 440 + Double(index) * 110)
        }
        let destination = directory.appendingPathComponent("combined-multi.m4a")

        let result = try await WatchAudioConcatenator.concatenate(
            segmentURLs: segments,
            destinationURL: destination
        )

        XCTAssertEqual(result.outputURL, destination)
        XCTAssertEqual(result.segmentDurations.count, 3)
        XCTAssertGreaterThan(result.totalDuration, 0.85)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))

        let asset = AVURLAsset(url: destination)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let duration = try await asset.load(.duration)
        XCTAssertFalse(tracks.isEmpty)
        XCTAssertGreaterThan(CMTimeGetSeconds(duration), 0.85)
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-watch-concat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writeAACSegment(to url: URL, durationSeconds: Double, frequency: Double) throws {
        let sampleRate: Double = 16_000
        let frameCount = AVAudioFrameCount(sampleRate * durationSeconds)
        guard let pcmFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: frameCount)
        else {
            XCTFail("Failed to allocate PCM buffer")
            return
        }
        buffer.frameLength = frameCount
        let channelData = buffer.floatChannelData![0]
        for frame in 0..<Int(frameCount) {
            channelData[frame] = Float(sin(2.0 * .pi * frequency * Double(frame) / sampleRate) * 0.25)
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000
        ]
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        try file.write(from: buffer)
    }
}

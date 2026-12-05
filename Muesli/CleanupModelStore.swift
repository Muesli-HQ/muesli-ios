import CryptoKit
import Foundation
import Observation

/// The user's choices to clean dictations and voice notes after transcription.
enum TranscriptCleanupPreferences {
    static let dictationKey = "muesli.cleanup.dictation.enabled"
    static let voiceNotesKey = "muesli.cleanup.voiceNotes.enabled"

    enum Target {
        case dictation
        case voiceNote
    }

    static func isEnabled(for target: Target, in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: target == .dictation ? dictationKey : voiceNotesKey)
    }
}

/// The pinned cleanup model release. Files are checked against these sizes and
/// SHA-256 digests before the model is used.
struct CleanupModelRelease: Sendable {
    struct File: Sendable {
        let path: String
        let size: Int64
        let sha256: String
    }

    let name: String
    let repo: String
    let revision: String
    let files: [File]

    var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }
    var folderName: String { repo.split(separator: "/").last.map(String.init) ?? repo }

    func remoteURL(for file: File) -> URL {
        URL(string: "https://huggingface.co/\(repo)/resolve/\(revision)/\(file.path)")!
    }

    /// Muesli Cleanup Lite v15: Qwen3.5 0.8B fine-tuned on Muesli dictation
    /// cleanup, 8-bit MLX. The same family macOS ships as its default.
    static let qwen08V15 = CleanupModelRelease(
        name: "Muesli Cleanup Lite",
        repo: "Muesli-HQ/qwen35-0.8b-muesli-cleanup-v15-mlx-8bit",
        revision: "a9f44b724f67ece8194be572c306ce00a60058cb",
        files: [
            File(path: "config.json", size: 1979, sha256: "6e7a421cfb63183ae494a529f209b4d35e53a459d486f3583f9e8c92d3e2841c"),
            File(path: "generation_config.json", size: 116, sha256: "e1b6129cc934dbc0a6e8f5fbc279e69cbc50d116a92ceb843db9caa68d40ffd0"),
            File(path: "model.safetensors.index.json", size: 48244, sha256: "da53ed4abc2fe881f790e190725fb24d9893973f8a9ea846b4dde53ba57f1c16"),
            File(path: "tokenizer_config.json", size: 1466, sha256: "f6fdf337c2c5f4ed8190168a772c83f5c9364d225abae63223fde372e3cfb71f"),
            File(path: "chat_template.jinja", size: 7755, sha256: "273d8e0e683b885071fb17e08d71e5f2a5ddfb5309756181681de4f5a1822d80"),
            File(path: "tokenizer.json", size: 19_989_339, sha256: "a5cd9732badce41de57e6efce8302930ded1c1188c5f81feb2bd6c24c4a1941f"),
            File(path: "model.safetensors", size: 799_963_376, sha256: "31dead9f43d541008aa774347bf0db665b839070ea4f799572521cdde333cf41"),
        ]
    )
}

/// Downloads, checks and removes the cleanup model, and publishes its state
/// for Settings.
@MainActor @Observable
final class CleanupModelStore {
    enum State: Equatable {
        case notDownloaded
        case downloading(receivedBytes: Int64)
        case verifying
        case ready
        case failed(String)
    }

    static let shared = CleanupModelStore()

    let release = CleanupModelRelease.qwen08V15
    private(set) var state: State
    private var downloadTask: Task<Void, Never>?

    private init() {
        state = Self.isInstalled(.qwen08V15) ? .ready : .notDownloaded
    }

    var isReady: Bool { state == .ready }
    var directory: URL { Self.directory(for: release) }

    var progress: Double {
        guard case .downloading(let received) = state, release.totalBytes > 0 else { return 0 }
        return min(1, Double(received) / Double(release.totalBytes))
    }

    func download() {
        guard downloadTask == nil, state != .ready else { return }
        state = .downloading(receivedBytes: 0)
        let release = release
        downloadTask = Task { [weak self] in
            do {
                try await Self.install(release) { received in
                    Task { @MainActor in
                        guard let self, case .downloading = self.state else { return }
                        self.state = .downloading(receivedBytes: received)
                    }
                } verifying: {
                    Task { @MainActor in self?.state = .verifying }
                }
                self?.finish(.ready)
            } catch is CancellationError {
                self?.finish(.notDownloaded)
            } catch let error as URLError where error.code == .cancelled {
                self?.finish(.notDownloaded)
            } catch {
                self?.finish(.failed(Self.message(for: error)))
            }
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
    }

    func remove() async {
        cancelDownload()
        await QwenCleanupEngine.shared.unload()
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(at: Self.stagingDirectory(for: release))
        state = .notDownloaded
    }

    private func finish(_ state: State) {
        downloadTask = nil
        self.state = state
    }

    private static func message(for error: Error) -> String {
        if let error = error as? URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost: return "No internet connection. Try again."
            case .timedOut: return "The download timed out. Try again."
            default: break
            }
        }
        if (error as NSError).code == NSFileWriteOutOfSpaceError { return "Not enough free space." }
        if error is CleanupModelError { return "The download was damaged. Try again." }
        return "The download failed. Try again."
    }

    // MARK: - Files

    nonisolated static func directory(for release: CleanupModelRelease) -> URL {
        root.appendingPathComponent(release.folderName, isDirectory: true)
    }

    private nonisolated static func stagingDirectory(for release: CleanupModelRelease) -> URL {
        root.appendingPathComponent(release.folderName + ".partial", isDirectory: true)
    }

    private nonisolated static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CleanupModels", isDirectory: true)
    }

    private nonisolated static let markerName = ".muesli-installed"

    /// Installed means every file is present at its pinned size and the
    /// marker written after a full digest check exists.
    nonisolated static func isInstalled(_ release: CleanupModelRelease) -> Bool {
        let directory = directory(for: release)
        guard let marker = try? String(contentsOf: directory.appendingPathComponent(markerName), encoding: .utf8),
              marker == release.revision else { return false }
        return release.files.allSatisfy { file in
            let attributes = try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(file.path).path)
            return (attributes?[.size] as? NSNumber)?.int64Value == file.size
        }
    }

    /// Downloads every file that isn't already in the staging folder with the
    /// right digest, checks it, then moves the folder into place.
    private nonisolated static func install(
        _ release: CleanupModelRelease,
        progress: @escaping @Sendable (Int64) -> Void,
        verifying: @escaping @Sendable () -> Void
    ) async throws {
        let fileManager = FileManager.default
        let staging = stagingDirectory(for: release)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        var finishedBytes: Int64 = 0
        for file in release.files {
            try Task.checkCancellation()
            let destination = staging.appendingPathComponent(file.path)
            if (try? sha256(of: destination)) == file.sha256 {
                finishedBytes += file.size
                progress(finishedBytes)
                continue
            }
            try? fileManager.removeItem(at: destination)
            let base = finishedBytes
            try await FileDownload.run(from: release.remoteURL(for: file), to: destination) { written in
                progress(base + written)
            }
            if file.size > 50_000_000 { verifying() }
            let attributes = try fileManager.attributesOfItem(atPath: destination.path)
            guard (attributes[.size] as? NSNumber)?.int64Value == file.size,
                  try sha256(of: destination) == file.sha256 else {
                try? fileManager.removeItem(at: destination)
                throw CleanupModelError.digestMismatch(file.path)
            }
            finishedBytes += file.size
            progress(finishedBytes)
        }
        try release.revision.write(to: staging.appendingPathComponent(markerName), atomically: true, encoding: .utf8)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var stagingURL = staging
        try? stagingURL.setResourceValues(values)
        let live = directory(for: release)
        try? fileManager.removeItem(at: live)
        try fileManager.moveItem(at: staging, to: live)
    }

    private nonisolated static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

enum CleanupModelError: Error {
    case digestMismatch(String)
}

/// One file download with byte progress, moved to `destination` on success.
private final class FileDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let progress: @Sendable (Int64) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var moveError: Error?

    private init(destination: URL, progress: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination
        self.progress = progress
    }

    static func run(from url: URL, to destination: URL, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let download = FileDownload(destination: destination, progress: progress)
        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = true
        configuration.timeoutIntervalForResource = 60 * 60
        let session = URLSession(configuration: configuration, delegate: download, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                download.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        progress(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let response = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(response.statusCode) {
            moveError = URLError(.badServerResponse)
            return
        }
        do {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            moveError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error ?? moveError {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume()
        }
        continuation = nil
    }
}

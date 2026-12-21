import CryptoKit
import Foundation
import Observation

/// Whether the user turned on cleanup for voice notes recorded in the app.
/// Keyboard dictation isn't cleaned: it is transcribed while Muesli is in the
/// background, where iOS doesn't allow the GPU work the model needs.
enum TranscriptCleanupPreferences {
    static let voiceNotesKey = "muesli.cleanup.voiceNotes.enabled"

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: voiceNotesKey)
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
    /// The folder the model's own folder goes in.
    var root: URL = CleanupModelFiles.root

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

/// Publishes the cleanup model's download state for Settings and the
/// dictation code. The download itself runs in `CleanupModelDownloader`.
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
    private let downloader = CleanupModelDownloader.shared

    private init() {
        state = CleanupModelFiles.isInstalled(.qwen08V15) ? .ready : .notDownloaded
        downloader.onEvent = { event in
            Task { @MainActor in CleanupModelStore.shared.apply(event) }
        }
        downloader.reportCurrentState()
    }

    var isReady: Bool { state == .ready }
    var directory: URL { CleanupModelFiles.directory(for: release) }

    var progress: Double {
        guard case .downloading(let received) = state, release.totalBytes > 0 else { return 0 }
        return min(1, Double(received) / Double(release.totalBytes))
    }

    func download() {
        switch state {
        case .notDownloaded, .failed:
            state = .downloading(receivedBytes: 0)
            downloader.start()
        case .downloading, .verifying, .ready:
            break
        }
    }

    func cancelDownload() {
        downloader.cancel()
    }

    func remove() async {
        downloader.cancel()
        await QwenCleanupEngine.shared.unload()
        CleanupModelFiles.removeAll(for: release)
        // If the files couldn't be removed, keep showing the model as installed.
        state = CleanupModelFiles.isInstalled(release) ? .ready : .notDownloaded
    }

    private func apply(_ event: CleanupModelDownloader.Event) {
        switch event {
        case .progress(let received):
            // Late progress after cancel or completion must not reopen the bar.
            // After one file is checked, other files can still be downloading.
            switch state {
            case .downloading, .notDownloaded, .verifying: state = .downloading(receivedBytes: received)
            case .ready, .failed: break
            }
        case .verifying:
            state = .verifying
        case .installed:
            state = .ready
        case .cancelled:
            if state != .ready { state = .notDownloaded }
        case .failed(let message):
            if state != .ready { state = .failed(message) }
        }
    }
}

/// Where the cleanup model lives on disk, and the install check.
enum CleanupModelFiles {
    static let markerName = ".muesli-installed"

    static func directory(for release: CleanupModelRelease) -> URL {
        release.root.appendingPathComponent(release.folderName, isDirectory: true)
    }

    /// Checked files collect here until the whole model is present.
    static func stagingDirectory(for release: CleanupModelRelease) -> URL {
        release.root.appendingPathComponent(release.folderName + ".partial", isDirectory: true)
    }

    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CleanupModels", isDirectory: true)
    }

    /// Installed means every file is present at its pinned size and the
    /// marker written after a full digest check exists.
    static func isInstalled(_ release: CleanupModelRelease) -> Bool {
        let directory = directory(for: release)
        guard let marker = try? String(contentsOf: directory.appendingPathComponent(markerName), encoding: .utf8),
              marker == release.revision else { return false }
        return release.files.allSatisfy { hasPinnedSize($0, in: directory) }
    }

    static func hasPinnedSize(_ file: CleanupModelRelease.File, in directory: URL) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(file.path).path)
        return (attributes?[.size] as? NSNumber)?.int64Value == file.size
    }

    static func removeAll(for release: CleanupModelRelease) {
        try? FileManager.default.removeItem(at: directory(for: release))
        try? FileManager.default.removeItem(at: stagingDirectory(for: release))
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Downloads the cleanup model with a background URL session, so iOS keeps
/// downloading while the screen is locked or the app is closed, and relaunches
/// the app to finish. Each file is checked by size and SHA-256 as it arrives
/// and kept in the staging folder; once all are there, the folder moves into
/// place. A failed file keeps its resume data, so Try again continues it.
///
/// All state is touched only on `queue`, which is also the session's delegate queue.
final class CleanupModelDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    enum Event: Sendable {
        case progress(Int64)
        case verifying
        case installed
        case cancelled
        case failed(String)
    }

    static let shared = CleanupModelDownloader(release: .qwen08V15, sessionIdentifier: sessionIdentifier)
    static let sessionIdentifier = "\(Bundle.main.bundleIdentifier ?? "com.phequals7.muesli.ios").cleanup-model-downloads"

    /// Set once by `CleanupModelStore`; called on `queue`.
    var onEvent: (@Sendable (Event) -> Void)? {
        get { queue.sync { eventHandler } }
        set { queue.sync { eventHandler = newValue } }
    }

    private let release: CleanupModelRelease
    private let queue: DispatchQueue
    private var eventHandler: (@Sendable (Event) -> Void)?
    private var receivedBytes: [String: Int64] = [:]
    private var isCancelling = false
    /// Set once the user starts a download, so a stale failure from the launch
    /// check doesn't land on it.
    private var startRequested = false
    private var failure: String?
    private var backgroundCompletionHandler: (() -> Void)?

    private var session: URLSession!

    private static func makeSession(delegate: CleanupModelDownloader, identifier: String, queue: DispatchQueue) -> URLSession {
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.allowsCellularAccess = true
        configuration.waitsForConnectivity = true
        configuration.timeoutIntervalForResource = 24 * 60 * 60
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.underlyingQueue = queue
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: delegateQueue)
    }

    private var staging: URL { CleanupModelFiles.stagingDirectory(for: release) }

    /// One downloader per release, each with its own background session.
    init(release: CleanupModelRelease, sessionIdentifier: String) {
        self.release = release
        queue = DispatchQueue(label: "com.phequals7.muesli.model-download.\(release.folderName)")
        super.init()
        // Creating the session reconnects to downloads iOS kept running while the app was closed.
        session = Self.makeSession(delegate: self, identifier: sessionIdentifier, queue: queue)
    }

    /// Called from the app delegate when iOS relaunches the app for this session.
    func setBackgroundCompletionHandler(_ handler: @escaping () -> Void) {
        queue.async { self.backgroundCompletionHandler = handler }
    }

    /// Tells the store about downloads still running from an earlier launch.
    func reportCurrentState() {
        session.getAllTasks { tasks in
            self.queue.async {
                let running = tasks.filter { $0.state == .running || $0.state == .suspended }
                if !running.isEmpty {
                    self.emit(.progress(self.totalReceived()))
                } else if self.finishIfComplete() == false, !self.startRequested, self.hasStagedFiles() {
                    // Leftover partial work from an earlier attempt: show it as resumable.
                    self.emit(.failed("The download stopped. Try again to continue."))
                }
            }
        }
    }

    func start() {
        queue.sync { startRequested = true }
        session.getAllTasks { tasks in
            self.queue.async {
                self.isCancelling = false
                self.failure = nil
                let active = Set(tasks.filter { $0.state == .running || $0.state == .suspended }.compactMap(\.taskDescription))
                do {
                    try FileManager.default.createDirectory(at: self.staging, withIntermediateDirectories: true)
                    var values = URLResourceValues()
                    values.isExcludedFromBackup = true
                    var staging = self.staging
                    try? staging.setResourceValues(values)
                } catch {
                    self.emit(.failed("Couldn't save the model. Check your free space."))
                    return
                }
                guard self.finishIfComplete() == false else { return }
                for file in self.release.files
                where !CleanupModelFiles.hasPinnedSize(file, in: self.staging) && !active.contains(file.path) {
                    let task: URLSessionDownloadTask
                    if let resumeData = try? Data(contentsOf: self.resumeDataURL(for: file)) {
                        task = self.session.downloadTask(withResumeData: resumeData)
                        try? FileManager.default.removeItem(at: self.resumeDataURL(for: file))
                    } else {
                        task = self.session.downloadTask(with: self.release.remoteURL(for: file))
                    }
                    task.taskDescription = file.path
                    task.countOfBytesClientExpectsToReceive = file.size
                    task.resume()
                }
                self.emit(.progress(self.totalReceived()))
            }
        }
    }

    /// Stops the download and deletes its partial files. With
    /// `removingInstalledFiles`, also deletes the installed model, after any
    /// install step already queued, so a download that was finishing can't
    /// leave it behind.
    func cancel(removingInstalledFiles: Bool = false) {
        session.getAllTasks { tasks in
            self.queue.async {
                self.isCancelling = true
                self.receivedBytes = [:]
                for task in tasks { task.cancel() }
                for file in self.release.files {
                    try? FileManager.default.removeItem(at: self.resumeDataURL(for: file))
                }
                // Cancel discards the download, so finished files don't stay
                // on disk with no way to delete them.
                try? FileManager.default.removeItem(at: self.staging)
                if removingInstalledFiles {
                    try? FileManager.default.removeItem(at: CleanupModelFiles.directory(for: self.release))
                }
                self.emit(.cancelled)
            }
        }
    }

    // MARK: - URLSessionDownloadDelegate (on `queue`)

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let path = downloadTask.taskDescription, !isCancelling else { return }
        receivedBytes[path] = totalBytesWritten
        emit(.progress(totalReceived()))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // `location` is deleted when this returns, so check and move it now.
        guard !isCancelling, let path = downloadTask.taskDescription,
              let file = release.files.first(where: { $0.path == path }) else { return }
        if let response = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(response.statusCode) {
            failure = "The download failed. Try again."
            return
        }
        if file.size > 50_000_000 { emit(.verifying) }
        guard (try? CleanupModelFiles.sha256(of: location)) == file.sha256 else {
            failure = "The download was damaged. Try again."
            return
        }
        let destination = staging.appendingPathComponent(file.path)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            if file.size > 50_000_000 { emit(.progress(totalReceived())) }
        } catch {
            failure = "Couldn't save the model. Check your free space."
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let path = task.taskDescription else { return }
        if isCancelling { return }
        if let error {
            if let resumeData = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
               let file = release.files.first(where: { $0.path == path }) {
                try? resumeData.write(to: resumeDataURL(for: file), options: .atomic)
            }
            failure = Self.message(for: error)
        }
        session.getAllTasks { tasks in
            self.queue.async { self.taskFinished(remaining: tasks.filter { $0.state == .running }.count) }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        // Install before telling iOS we're done, as it may suspend the app then.
        if !isCancelling { finishIfComplete() }
        let handler = backgroundCompletionHandler
        backgroundCompletionHandler = nil
        DispatchQueue.main.async { handler?() }
    }

    // MARK: - Helpers (on `queue`)

    private func taskFinished(remaining: Int) {
        guard !isCancelling else { return }
        if finishIfComplete() { return }
        guard remaining == 0 else { return }
        receivedBytes = [:]
        emit(.failed(failure ?? "The download stopped. Try again to continue."))
        failure = nil
    }

    /// Moves the staged model into place when every file is there. Returns
    /// whether the model is now installed.
    @discardableResult
    private func finishIfComplete() -> Bool {
        if CleanupModelFiles.isInstalled(release) {
            emit(.installed)
            return true
        }
        guard release.files.allSatisfy({ CleanupModelFiles.hasPinnedSize($0, in: staging) }) else { return false }
        do {
            try release.revision.write(to: staging.appendingPathComponent(CleanupModelFiles.markerName),
                                       atomically: true, encoding: .utf8)
            let live = CleanupModelFiles.directory(for: release)
            try? FileManager.default.removeItem(at: live)
            try FileManager.default.moveItem(at: staging, to: live)
        } catch {
            emit(.failed("Couldn't save the model. Check your free space."))
            return false
        }
        receivedBytes = [:]
        emit(.installed)
        return true
    }

    private func hasStagedFiles() -> Bool {
        release.files.contains { CleanupModelFiles.hasPinnedSize($0, in: staging) }
            || release.files.contains { FileManager.default.fileExists(atPath: resumeDataURL(for: $0).path) }
    }

    /// Bytes on disk from finished files plus bytes received for files in flight.
    private func totalReceived() -> Int64 {
        release.files.reduce(0) { total, file in
            CleanupModelFiles.hasPinnedSize(file, in: staging) ? total + file.size : total + (receivedBytes[file.path] ?? 0)
        }
    }

    private func resumeDataURL(for file: CleanupModelRelease.File) -> URL {
        release.root.appendingPathComponent("\(release.folderName).\(file.path).resume")
    }

    private func emit(_ event: Event) {
        eventHandler?(event)
    }

    private static func message(for error: Error) -> String {
        if let error = error as? URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost: return "No internet connection. Try again to continue."
            case .timedOut: return "The download timed out. Try again to continue."
            default: break
            }
        }
        return "The download stopped. Try again to continue."
    }
}

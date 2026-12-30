import Foundation
import UIKit
import WatchConnectivity
import WatchShared

/// Process-wide iPhone WatchConnectivity runtime.
///
/// Activated in `MuesliAppDelegate.application(_:didFinishLaunchingWithOptions:)` so
/// incoming `transferFile` / `transferUserInfo` / `sendMessage` wakeups stage audio and
/// persist `watch_import_jobs` / `watch_import_segments` in SQLite before SwiftUI mounts
/// `DictationCoordinator`.
final class WatchSessionRuntime: NSObject, @unchecked Sendable {
    static let shared = WatchSessionRuntime()

    let store: SharedStore
    let importSession: WatchImportSession

    private let lock = NSLock()
    private let sink: any WatchTransportSink
    private let liveBridge: WatchConnectivityTransportBridge?
    private var isActivated = false
    private var purgedCaptureIDs: Set<UUID> = []
    private var persistedSegmentIndicesByCaptureID: [UUID: Set<Int>] = [:]
    private var jobRevisionsByCaptureID: [UUID: Int64] = [:]

    private var _onStaged: (@Sendable (UUID) -> Void)?
    private var _onWatchStateChanged: (@Sendable (_ isPaired: Bool, _ isWatchAppInstalled: Bool, _ isReachable: Bool) -> Void)?

    var onStaged: (@Sendable (UUID) -> Void)? {
        get { withLock { _onStaged } }
        set { withLock { _onStaged = newValue } }
    }

    var onWatchStateChanged: (@Sendable (_ isPaired: Bool, _ isWatchAppInstalled: Bool, _ isReachable: Bool) -> Void)? {
        get { withLock { _onWatchStateChanged } }
        set { withLock { _onWatchStateChanged = newValue } }
    }

    var isPaired: Bool {
        liveBridge?.isPaired ?? false
    }

    var isWatchAppInstalled: Bool {
        liveBridge?.isWatchAppInstalled ?? false
    }

    var isReachable: Bool {
        liveBridge?.isReachable ?? true
    }

    init(
        store: SharedStore = SharedStore(),
        transportSink: (any WatchTransportSink)? = nil,
        usesLiveWCSession: Bool = true,
        persistJobOverride: (@Sendable (WatchImportJob) -> Bool)? = nil
    ) {
        self.store = store
        let bridge = (transportSink == nil && usesLiveWCSession)
            ? WatchConnectivityTransportBridge()
            : nil
        self.liveBridge = bridge
        let resolvedSink: any WatchTransportSink = transportSink ?? bridge ?? NoopWatchTransportSink()
        self.sink = resolvedSink

        let loaded = Self.loadPersistedJobs(from: store)
        self.persistedSegmentIndicesByCaptureID = loaded.persistedSegmentIndices
        self.jobRevisionsByCaptureID = loaded.jobRevisions
        let box = WeakRuntimeBox()
        self.importSession = WatchImportSession(
            jobs: loaded.jobs,
            sink: resolvedSink,
            stageFile: { captureID, index, data in
                Self.stageSegmentFile(store: store, captureID: captureID, index: index, data: data)
            },
            persistJob: { job in
                guard !(box.value?.isJobPurged(captureID: job.captureID) ?? false) else {
                    return true
                }
                if let persistJobOverride {
                    return persistJobOverride(job)
                }
                if let runtime = box.value {
                    return runtime.persistJob(job)
                }
                return Self.persistJob(job, revision: 1, alreadyPersistedIndices: [], to: store) != nil
            },
            onResult: { _ in },
            onStaged: { captureID in
                box.value?.onStaged?(captureID)
            }
        )
        super.init()
        box.value = self

        if let bridge {
            bridge.receiver = importSession
            bridge.onWatchStateChanged = { [weak self] paired, installed, reachable in
                self?.onWatchStateChanged?(paired, installed, reachable)
            }
            bridge.onMessageWithReply = { [weak self] envelope, reply in
                self?.handleInteractiveMessage(envelope, reply: reply)
            }
            bridge.onMessageDataWithReply = { [weak self] messageData, reply in
                self?.handleIncomingFastFileMessageData(messageData, reply: reply)
            }
        }
    }

    func activate() {
        let shouldActivate: Bool = withLock {
            guard !isActivated else { return false }
            isActivated = true
            return true
        }
        guard shouldActivate else { return }
        liveBridge?.activate()
    }

    func setRemoteCommandHandler(
        _ handler: (@Sendable (WatchRemoteCommand) async -> WatchRemoteCommandAck)?
    ) {
        importSession.asyncRemoteCommandHandler = handler
    }

    private func isJobPurged(captureID: UUID) -> Bool {
        withLock { purgedCaptureIDs.contains(captureID) }
    }

    func job(captureID: UUID) -> WatchImportJob? {
        let isPurged = withLock { purgedCaptureIDs.contains(captureID) }
        guard !isPurged else { return nil }
        return importSession.snapshot[captureID]
    }

    /// Removes a deleted capture's durable Watch import job, verified segment rows,
    /// and staged audio files so it can never resurrect on a subsequent queue drain
    /// or app relaunch.
    func purgeJob(captureID: UUID) {
        withLock {
            _ = purgedCaptureIDs.insert(captureID)
            persistedSegmentIndicesByCaptureID.removeValue(forKey: captureID)
            jobRevisionsByCaptureID.removeValue(forKey: captureID)
        }
        try? store.deleteWatchImportJob(captureID: captureID)
        try? store.deleteWatchStagingDirectory(captureID: captureID)
    }

    /// Capture IDs whose segments are fully staged and awaiting local transcription
    /// (oldest first so Watch captures drain in FIFO order).
    func pendingImportCaptureIDs() -> [UUID] {
        let purged = withLock { purgedCaptureIDs }
        return importSession.snapshot.values
            .filter { job in
                !purged.contains(job.captureID)
                    && job.allExpectedSegmentsVerified
                    && [.staged, .queued, .transcribing].contains(job.state)
            }
            .sorted { $0.updatedAt < $1.updatedAt }
            .map(\.captureID)
    }

    func publishAvailability(_ availability: WatchPhoneAvailability) {
        importSession.publishAvailability(availability)
    }

    func publishStandaloneStatusUpdate(_ update: WatchCaptureStatusUpdate) {
        guard let envelope = try? WatchTransportEnvelope.encode(update, type: .statusUpdate) else {
            return
        }
        sink.enqueueReliable(envelope)
    }

    func publishStandaloneResultSummary(_ summary: WatchResultSummary) {
        guard let envelope = try? WatchTransportEnvelope.encode(summary, type: .resultSummary) else {
            return
        }
        sink.enqueueReliable(envelope)
    }

    /// Pushes up to the 20 most recent Watch-originated summaries from `SharedStore`
    /// so the Watch history converges after reinstalls, remote captures, or iPhone retries.
    func publishRecentWatchHistory(limit: Int = WatchResultSummary.watchHistoryLimit) {
        guard let persisted = try? store.recentWatchResultSummaries(limit: limit) else { return }
        let summaries = persisted.map(Self.makeWatchResultSummary(from:))
        guard !summaries.isEmpty else { return }
        importSession.publishHistorySync(summaries)
    }

    static func makeWatchResultSummary(from persisted: PersistedWatchHistorySummary) -> WatchResultSummary {
        let kind: WatchCaptureKind = persisted.kind == .meeting ? .meeting : .quickDictation
        let source: WatchCaptureSource = persisted.source == WatchCaptureSource.watchRemoteIPhone.rawValue
            ? .watchRemoteIPhone
            : .watch
        return WatchResultSummary(
            captureID: persisted.captureID,
            kind: kind,
            source: source,
            terminalState: persisted.isCompleted ? .completed : .failed,
            resolvedTitle: persisted.resolvedTitle,
            durationSeconds: persisted.durationSeconds,
            wordCount: persisted.wordCount,
            transcriptPreview: persisted.transcriptPreview,
            failureReason: persisted.failureReason,
            updatedAt: persisted.updatedAt
        )
    }

    /// Handles one incoming `WatchFastFileFrame` binary payload synchronously,
    /// returning the encoded `WatchTransferReceipt` envelope bytes (or empty
    /// `Data` when no receipt applies).
    func receiveFastFileData(_ messageData: Data) -> Data {
        guard let receiptEnvelope = importSession.handleIncomingFastFileData(messageData),
              let encoded = try? WatchFastFileFrame.encodeEnvelope(receiptEnvelope)
        else {
            return Data()
        }
        return encoded
    }

    // MARK: - Interactive Message Handling

    private func handleIncomingFastFileMessageData(
        _ messageData: Data,
        reply: @escaping @Sendable (Data) -> Void
    ) {
        Task {
            let bgToken = await Self.beginShortBackgroundTask(name: "Muesli Watch fast file")
            defer {
                Task { @MainActor in Self.endShortBackgroundTask(bgToken) }
            }
            let replyData = self.receiveFastFileData(messageData)
            reply(replyData)
        }
    }

    private func handleInteractiveMessage(
        _ envelope: WatchTransportEnvelope,
        reply: @escaping @Sendable (WatchTransportEnvelope?) -> Void
    ) {
        guard envelope.type == .remoteCommand,
              let command = try? envelope.decode(WatchRemoteCommand.self)
        else {
            importSession.receive(envelope)
            reply(nil)
            return
        }

        let importSession = importSession
        Task {
            let bgToken = await Self.beginShortBackgroundTask(name: "Muesli Watch remote command")
            defer {
                Task { @MainActor in Self.endShortBackgroundTask(bgToken) }
            }
            let ack = await importSession.handleRemoteCommand(command)
            let replyEnvelope = try? WatchTransportEnvelope.encode(ack, type: .remoteCommandAck)
            reply(replyEnvelope)
        }
    }

    // MARK: - Durable Staging & SQLite Persistence

    private static func stageSegmentFile(
        store: SharedStore,
        captureID: UUID,
        index: Int,
        data: Data
    ) -> Bool {
        do {
            let destinationURL = try store.watchStagedSegmentURL(captureID: captureID, index: index)
            try data.write(to: destinationURL, options: .atomic)
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: destinationURL.path
            )
            return true
        } catch {
            return false
        }
    }

    private func persistJob(_ job: WatchImportJob) -> Bool {
        let (alreadyPersisted, nextRevision): (Set<Int>, Int64) = withLock {
            let persisted = persistedSegmentIndicesByCaptureID[job.captureID] ?? []
            let currentRevision = jobRevisionsByCaptureID[job.captureID] ?? 0
            return (persisted, currentRevision + 1)
        }
        guard let newlyPersistedIndices = Self.persistJob(
            job,
            revision: nextRevision,
            alreadyPersistedIndices: alreadyPersisted,
            to: store
        ) else {
            return false
        }
        withLock {
            guard !purgedCaptureIDs.contains(job.captureID) else { return }
            jobRevisionsByCaptureID[job.captureID] = nextRevision
            if !newlyPersistedIndices.isEmpty {
                persistedSegmentIndicesByCaptureID[job.captureID, default: []]
                    .formUnion(newlyPersistedIndices)
            }
        }
        return true
    }

    private static func persistJob(
        _ job: WatchImportJob,
        revision: Int64,
        alreadyPersistedIndices: Set<Int>,
        to store: SharedStore
    ) -> [Int]? {
        do {
            let payload = try WatchCoders.encoder.encode(job)
            let manifestPayload = try job.manifest.map { try WatchCoders.encoder.encode($0) }
            let resultPayload = try job.result.map { try WatchCoders.encoder.encode($0) }
            let persistedJob = PersistedWatchImportJob(
                captureID: job.captureID,
                kind: job.manifest?.kind.rawValue ?? WatchCaptureKind.quickDictation.rawValue,
                source: job.manifest?.source.rawValue ?? WatchCaptureSource.watch.rawValue,
                state: job.state.rawValue,
                expectedSegmentCount: job.expectedSegmentCount,
                sessionID: job.captureID,
                manifestPayload: manifestPayload,
                resultPayload: resultPayload,
                failureReason: job.failureReason,
                updatedAt: job.updatedAt,
                revision: revision,
                payload: payload
            )
            let newSegments = try job.verifiedSegments
                .filter { !alreadyPersistedIndices.contains($0.key) }
                .sorted { $0.key < $1.key }
                .map { index, descriptor -> PersistedWatchImportSegment in
                    let descriptorPayload = try WatchCoders.encoder.encode(descriptor)
                    return PersistedWatchImportSegment(
                        captureID: job.captureID,
                        segmentIndex: index,
                        fileName: WatchAudioConcatenator.segmentFileName(index: index),
                        byteCount: descriptor.byteCount,
                        sha256Hex: descriptor.sha256Hex,
                        descriptorPayload: descriptorPayload,
                        verifiedAt: job.updatedAt
                    )
                }
            guard try store.saveWatchImportJobAndSegments(persistedJob, segments: newSegments) else {
                return nil
            }
            return newSegments.map(\.segmentIndex)
        } catch {
            return nil
        }
    }

    private static func loadPersistedJobs(
        from store: SharedStore
    ) -> (
        jobs: [UUID: WatchImportJob],
        persistedSegmentIndices: [UUID: Set<Int>],
        jobRevisions: [UUID: Int64]
    ) {
        guard let rows = try? store.watchImportJobs() else { return ([:], [:], [:]) }
        var jobs: [UUID: WatchImportJob] = [:]
        var persistedSegmentIndices: [UUID: Set<Int>] = [:]
        var jobRevisions: [UUID: Int64] = [:]
        for row in rows {
            jobRevisions[row.captureID] = row.revision
            var job: WatchImportJob
            if !row.payload.isEmpty,
               let decoded = try? WatchCoders.decoder.decode(WatchImportJob.self, from: row.payload) {
                job = decoded
            } else {
                job = WatchImportJob(captureID: row.captureID, now: row.updatedAt)
                if let manifestData = row.manifestPayload {
                    job.manifest = try? WatchCoders.decoder.decode(WatchCaptureManifest.self, from: manifestData)
                }
                if let resultData = row.resultPayload {
                    job.result = try? WatchCoders.decoder.decode(WatchResultSummary.self, from: resultData)
                }
                job.expectedSegmentCount = row.expectedSegmentCount
                job.failureReason = row.failureReason
                if let state = WatchImportState(rawValue: row.state) {
                    job.state = state
                }
            }

            if let segments = try? store.watchImportSegments(captureID: row.captureID) {
                var indices: Set<Int> = []
                for segment in segments {
                    indices.insert(segment.segmentIndex)
                    if job.verifiedSegments[segment.segmentIndex] == nil,
                       let descriptor = try? WatchCoders.decoder.decode(
                           WatchAudioSegmentDescriptor.self,
                           from: segment.descriptorPayload
                       )
                    {
                        job.verifiedSegments[segment.segmentIndex] = descriptor
                    }
                }
                if !indices.isEmpty {
                    persistedSegmentIndices[row.captureID] = indices
                }
            }
            jobs[row.captureID] = job
        }
        return (jobs, persistedSegmentIndices, jobRevisions)
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    @MainActor
    private static func beginShortBackgroundTask(name: String) -> UIBackgroundTaskIdentifier {
        var identifier: UIBackgroundTaskIdentifier = .invalid
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) {
            let expired = identifier
            identifier = .invalid
            if expired != .invalid {
                UIApplication.shared.endBackgroundTask(expired)
            }
        }
        return identifier
    }

    @MainActor
    private static func endShortBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
    }

    private final class WeakRuntimeBox: @unchecked Sendable {
        weak var value: WatchSessionRuntime?
    }
}

// MARK: - Live WCSession Bridge

private final class WatchConnectivityTransportBridge: NSObject, WatchTransportSink, WCSessionDelegate, @unchecked Sendable {
    var receiver: (any WatchTransportReceiver)?
    var onWatchStateChanged: (@Sendable (_ isPaired: Bool, _ isWatchAppInstalled: Bool, _ isReachable: Bool) -> Void)?
    var onMessageWithReply: (
        @Sendable (
            _ envelope: WatchTransportEnvelope,
            _ reply: @escaping @Sendable (WatchTransportEnvelope?) -> Void
        ) -> Void
    )?
    var onMessageDataWithReply: (
        @Sendable (
            _ messageData: Data,
            _ reply: @escaping @Sendable (Data) -> Void
        ) -> Void
    )?

    private var session: WCSession? {
        WCSession.isSupported() ? WCSession.default : nil
    }

    var isPaired: Bool {
        guard let session, session.activationState == .activated else { return false }
        return session.isPaired
    }

    var isWatchAppInstalled: Bool {
        guard let session, session.activationState == .activated else { return false }
        return session.isWatchAppInstalled
    }

    var isReachable: Bool {
        guard let session, session.activationState == .activated else { return false }
        return session.isReachable
    }

    func activate() {
        guard let session else { return }
        session.delegate = self
        session.activate()
    }

    // MARK: WatchTransportSink

    func enqueueReliable(_ envelope: WatchTransportEnvelope) {
        guard let session, session.activationState == .activated, session.isPaired else { return }
        session.transferUserInfo(envelope.asDictionary())
    }

    func enqueueFile(_ file: WatchFilePayload, envelope: WatchTransportEnvelope) {
        // iPhone never sends audio files to Apple Watch.
    }

    func publishContext(_ envelope: WatchTransportEnvelope) {
        guard let session, session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else {
            return
        }
        try? session.updateApplicationContext(envelope.asDictionary())
    }

    func sendImmediate(_ envelope: WatchTransportEnvelope) {
        sendImmediate(envelope, fallbackToReliable: true, replyHandler: nil)
    }

    func sendImmediate(
        _ envelope: WatchTransportEnvelope,
        fallbackToReliable: Bool,
        replyHandler: (@Sendable (Result<WatchTransportEnvelope, Error>) -> Void)?
    ) {
        guard let session, session.activationState == .activated, session.isReachable else {
            if fallbackToReliable {
                enqueueReliable(envelope)
            }
            replyHandler?(.failure(WatchTransportError.notReachable))
            return
        }

        if let replyHandler {
            session.sendMessage(
                envelope.asDictionary(),
                replyHandler: { reply in
                    if let decoded = WatchTransportEnvelope(dictionary: reply) {
                        replyHandler(.success(decoded))
                    } else {
                        replyHandler(.failure(WatchTransportError.invalidReply))
                    }
                },
                errorHandler: { [weak self] error in
                    if fallbackToReliable {
                        self?.enqueueReliable(envelope)
                    }
                    replyHandler(.failure(error))
                }
            )
        } else {
            session.sendMessage(envelope.asDictionary(), replyHandler: nil) { [weak self] _ in
                if fallbackToReliable {
                    self?.enqueueReliable(envelope)
                }
            }
        }
    }

    // MARK: WCSessionDelegate

    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        guard activationState == .activated else { return }
        onWatchStateChanged?(session.isPaired, session.isWatchAppInstalled, session.isReachable)
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        onWatchStateChanged?(session.isPaired, session.isWatchAppInstalled, session.isReachable)
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        onWatchStateChanged?(session.isPaired, session.isWatchAppInstalled, session.isReachable)
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let envelope = WatchTransportEnvelope(dictionary: userInfo) else { return }
        receiver?.receive(envelope)
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let envelope = WatchTransportEnvelope(dictionary: message) else { return }
        receiver?.receive(envelope)
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        guard let envelope = WatchTransportEnvelope(dictionary: message) else {
            replyHandler([:])
            return
        }
        if let onMessageWithReply {
            let replyBox = WatchReplyBox(replyHandler)
            onMessageWithReply(envelope) { replyEnvelope in
                replyBox.call(replyEnvelope?.asDictionary() ?? [:])
            }
        } else {
            receiver?.receive(envelope)
            replyHandler([:])
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
        onMessageDataWithReply?(messageData) { _ in }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessageData messageData: Data,
        replyHandler: @escaping (Data) -> Void
    ) {
        if let onMessageDataWithReply {
            let replyBox = WatchDataReplyBox(replyHandler)
            onMessageDataWithReply(messageData) { replyData in
                replyBox.call(replyData)
            }
        } else {
            replyHandler(Data())
        }
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard let metadata = file.metadata,
              let envelope = WatchTransportEnvelope(dictionary: metadata)
        else { return }
        // Copy incoming temporary file bytes synchronously before returning —
        // watchOS/iOS may delete `file.fileURL` as soon as this delegate exits.
        guard let data = try? Data(contentsOf: file.fileURL) else { return }
        receiver?.receiveFile(
            WatchFilePayload(suggestedName: file.fileURL.lastPathComponent, data: data),
            envelope: envelope
        )
    }
}

private final class NoopWatchTransportSink: WatchTransportSink, @unchecked Sendable {
    func enqueueReliable(_ envelope: WatchTransportEnvelope) {}
    func enqueueFile(_ file: WatchFilePayload, envelope: WatchTransportEnvelope) {}
    func publishContext(_ envelope: WatchTransportEnvelope) {}
    func sendImmediate(_ envelope: WatchTransportEnvelope) {}
}

private struct WatchReplyBox: @unchecked Sendable {
    private let handler: ([String: Any]) -> Void

    init(_ handler: @escaping ([String: Any]) -> Void) {
        self.handler = handler
    }

    func call(_ reply: [String: Any]) {
        handler(reply)
    }
}

private struct WatchDataReplyBox: @unchecked Sendable {
    private let handler: (Data) -> Void

    init(_ handler: @escaping (Data) -> Void) {
        self.handler = handler
    }

    func call(_ data: Data) {
        handler(data)
    }
}

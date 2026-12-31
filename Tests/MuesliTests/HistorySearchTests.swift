import XCTest
@testable import Muesli

final class HistorySearchTests: XCTestCase {
    func testInlineKeyboardResultIsADictationWithoutARecordingSession() async throws {
        let result = Muesli.DictationResult(requestID: UUID(), text: "Project follow-up",
                                            engineIdentifier: "apple-speech-keyboard", source: "keyboard_inline")
        let input = HistorySearchInput(query: "project", history: [result], sessions: [], transcripts: [:])
        let hits = try await input.matches()
        XCTAssertEqual(hits.map(\.id), [.result(result.id)])
        XCTAssertEqual(hits.first?.kind, "Dictation")
    }

    func testDiscardedRecordingsStayOutOfSearchWhileFailedNotesRemainRecoverable() async throws {
        for kind: Muesli.RecordingSessionKind in [.quickDictation, .keyboardDictation, .meeting] {
            let discarded = Muesli.RecordingSession(requestID: UUID(), kind: kind, title: "Discarded project",
                                                    phase: .cancelled, scratchpadText: "project draft")
            let transcript = Muesli.Transcript(sessionID: discarded.id, text: "project transcript", engineIdentifier: "local")
            let failed = Muesli.RecordingSession(kind: kind, phase: .failed, scratchpadText: "project recovery")
            for linkedID: UUID? in [nil, discarded.id] {
                let result = Muesli.DictationResult(requestID: discarded.requestID!, sessionID: linkedID,
                                                    text: "project result", engineIdentifier: "local")
                for history in [[result], []] {
                    let input = HistorySearchInput(query: "project", history: history, sessions: [discarded, failed],
                                                   transcripts: [discarded.id: transcript])
                    let hits = try await input.matches()
                    XCTAssertEqual(hits.map(\.id), [.session(failed.id)])
                }
            }
        }
    }

    func testEditedAndClearedNotepadsNeverMatchOriginalDictation() async throws {
        let start = Date()
        var note = Muesli.RecordingSession(kind: .quickDictation, startedAt: start, phase: .completed,
                                           isLongForm: true, longFormActivatedAt: start,
                                           longFormThresholdSeconds: 60, scratchpadText: "edited document")
        let original = Muesli.Transcript(sessionID: note.id, text: "removed phrase", engineIdentifier: "local")
        let result = Muesli.DictationResult(requestID: UUID(), sessionID: note.id, text: original.text, engineIdentifier: "local")
        for document in ["edited document", ""] {
            note.scratchpadText = document
            for history in [[result], []] {
                let removed = HistorySearchInput(query: "removed", history: history, sessions: [note], transcripts: [note.id: original])
                let oldHits = try await removed.matches()
                XCTAssertTrue(oldHits.isEmpty)
                let edited = HistorySearchInput(query: "edited", history: history, sessions: [note], transcripts: [note.id: original])
                let hits = try await edited.matches()
                XCTAssertEqual(hits.map(\.excerpt), document.isEmpty ? [] : [document])
            }
        }
    }

    func testLegacyResultLinksToRecordingByRequestAndAppearsOnce() async throws {
        let request = UUID()
        let session = Muesli.RecordingSession(requestID: request, kind: .keyboardDictation, title: "Project call")
        for previousID: UUID? in [nil, UUID()] {
            let result = Muesli.DictationResult(requestID: request, sessionID: previousID, text: "Project discussion", engineIdentifier: "local")
            let input = HistorySearchInput(query: "project", history: [result], sessions: [session], transcripts: [:])
            let hits = try await input.matches()
            XCTAssertEqual(hits.map(\.id), [.result(result.id)])
            XCTAssertEqual(hits.first?.title, session.title)
            XCTAssertEqual(hits.first?.kind, "Dictation")
        }
    }

    func testSyncedDeletionHidesRetainedTranscriptButKeepsUnfinishedNoteSearchable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Muesli.SharedStore(containerURL: directory)
        let requestID = UUID()
        let session = Muesli.RecordingSession(requestID: requestID, kind: .quickDictation, phase: .completed)
        let draft = Muesli.RecordingSession(kind: .quickDictation, scratchpadText: "dentist tomorrow")
        try store.saveSession(session)
        try store.saveSession(draft)
        try store.saveResult(.init(requestID: requestID, sessionID: session.id, text: "older result", engineIdentifier: "local"))
        try store.saveTranscript(.init(sessionID: session.id, text: "dentist appointment", engineIdentifier: "local"))

        func search() async throws -> [HistorySearchMatch] {
            let snapshot = try store.historySnapshot()
            let input = HistorySearchInput(query: "dentist", history: snapshot.history, sessions: snapshot.sessions,
                                           transcripts: Dictionary(uniqueKeysWithValues: snapshot.transcripts.map { ($0.sessionID, $0) }),
                                           deletedResultSessionIDs: snapshot.deletedResultSessionIDs)
            return try await input.matches()
        }

        let before = try await search()
        XCTAssertEqual(before.count, 2)
        XCTAssertTrue(before.contains { $0.excerpt == "dentist appointment" })
        var deletion = try XCTUnwrap(store.textRecordsNeedingSync().first { $0.kind == .dictation })
        deletion.updatedAt = Date().addingTimeInterval(60)
        deletion.isDeleted = true
        XCTAssertTrue(try store.upsertSyncedTextRecord(deletion))
        XCTAssertNotNil(try store.transcript(for: session.id))
        let after = try await search()
        XCTAssertEqual(after.map(\.id), [.session(draft.id)])
    }

    func testOneQueryFindsNotesLegacyDictationsAndMeetingContentOnceEach() async throws {
        let note = Muesli.RecordingSession(kind: .quickDictation, phase: .completed, scratchpadText: "café draft")
        let result = Muesli.DictationResult(requestID: UUID(), sessionID: note.id, text: "Final words", engineIdentifier: "local")
        let legacy = Muesli.DictationResult(requestID: UUID(), text: "Mac CAFÉ", engineIdentifier: "icloud")
        let meeting = Muesli.RecordingSession(kind: .meeting, title: "Planning", phase: .completed)
        let transcript = Muesli.Transcript(sessionID: meeting.id, text: "Discussion",
                                         engineIdentifier: "local", summaryText: String(repeating: "background ", count: 80) + "Café next month")
        let input = HistorySearchInput(query: " cafe ", history: [result, legacy], sessions: [note, meeting],
                                       transcripts: [meeting.id: transcript])
        let hits = try await input.matches()
        XCTAssertEqual(hits.count, 3)
        XCTAssertEqual(hits.first(where: { $0.id == .result(result.id) })?.kind, "Voice Note")
        XCTAssertEqual(hits.first(where: { $0.id == .result(legacy.id) })?.kind, "Dictation")
        let hit = try XCTUnwrap(hits.first(where: { $0.id == .session(meeting.id) }))
        XCTAssertTrue(hit.excerpt.contains("Café next month"))
        XCTAssertTrue(hit.excerpt.hasPrefix("…"))
    }

    func testWatchVoiceNotesAndMeetingsRemainSearchableWithExpectedKinds() async throws {
        let watchNoteSession = Muesli.RecordingSession(
            requestID: UUID(),
            kind: .quickDictation,
            title: "Quick Dictation",
            phase: .completed,
            source: "watch"
        )
        let watchNoteResult = Muesli.DictationResult(
            requestID: watchNoteSession.requestID!,
            sessionID: watchNoteSession.id,
            text: "Remember the quarterly wrist checklist",
            engineIdentifier: "parakeet",
            source: "watch"
        )
        let watchMeeting = Muesli.RecordingSession(
            kind: .meeting,
            title: "Wrist Sync",
            phase: .completed,
            source: "watch-remote-iphone"
        )
        let watchMeetingTranscript = Muesli.Transcript(
            sessionID: watchMeeting.id,
            text: "Reviewing the quarterly wrist roadmap",
            engineIdentifier: "parakeet"
        )

        let input = HistorySearchInput(
            query: "quarterly wrist",
            history: [watchNoteResult],
            sessions: [watchNoteSession, watchMeeting],
            transcripts: [watchMeeting.id: watchMeetingTranscript]
        )
        let hits = try await input.matches()
        XCTAssertEqual(hits.count, 2)
        XCTAssertEqual(hits.first(where: { $0.id == .result(watchNoteResult.id) })?.kind, "Voice Note")
        XCTAssertEqual(hits.first(where: { $0.id == .session(watchMeeting.id) })?.kind, "Meeting")
    }
}

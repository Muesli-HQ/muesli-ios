import CloudKit
import XCTest
@testable import Muesli

private final class SettingsPendingState: Muesli.MuesliCKSyncPendingState, @unchecked Sendable {
    private(set) var pendingRecordZoneChanges: [CKSyncEngine.PendingRecordZoneChange] = []

    func add(pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange]) {
        for change in changes where !pendingRecordZoneChanges.contains(change) {
            pendingRecordZoneChanges.append(change)
        }
    }

    func remove(pendingRecordZoneChanges changes: [CKSyncEngine.PendingRecordZoneChange]) {
        pendingRecordZoneChanges.removeAll { changes.contains($0) }
    }
}

/// iCloud settings sync (docs/icloud-settings-sync.md). The contract test pins the
/// same literals as muesli for Mac's `SettingsSyncTests`.
final class SettingsSyncTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private var directory: URL!
    private var store: Muesli.SharedStore!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-settings-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = Muesli.SharedStore(containerURL: directory)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func remoteWord(_ word: Muesli.CustomWord, updatedAt: Date, deleted: Bool = false) -> Muesli.SyncSettingsItem {
        Muesli.SyncSettingsItem(
            itemType: .vocabulary,
            itemID: Muesli.SettingsSyncContract.vocabularyItemID(word.id),
            payload: Muesli.SettingsSyncContract.payload(known: Muesli.SettingsSyncContract.vocabularyFields(word), base: nil),
            createdAt: t0,
            updatedAt: updatedAt,
            isDeleted: deleted
        )
    }

    // MARK: Contract

    func testContractLiteralsMatchTheMacApp() {
        XCTAssertEqual(Muesli.SettingsSyncContract.recordType, "MuesliSettingsItem")
        XCTAssertEqual(Muesli.SettingsSyncContract.Field.itemType, "itemType")
        XCTAssertEqual(Muesli.SettingsSyncContract.Field.payload, "payload")
        XCTAssertEqual(Muesli.SettingsSyncContract.Field.schemaVersion, "schemaVersion")
        XCTAssertEqual(Muesli.SettingsSyncContract.Field.createdAt, "createdAt")
        XCTAssertEqual(Muesli.SettingsSyncContract.Field.updatedAt, "updatedAt")
        XCTAssertEqual(Muesli.SettingsSyncContract.Field.isDeleted, "isDeleted")
        XCTAssertEqual(Muesli.SettingsSyncContract.replayMarkerKey, "cksyncengine.settingsItems.replay.v1")
        XCTAssertEqual(Muesli.SyncSettingsItemType.vocabulary.rawValue, "vocabulary")
        XCTAssertEqual(Muesli.SyncSettingsItemType.template.rawValue, "template")
        let id = UUID(uuidString: "6F1C2E3A-0000-4000-8000-00000000ABCD")!
        XCTAssertEqual(
            Muesli.SettingsSyncContract.recordName(itemType: .vocabulary, itemID: Muesli.SettingsSyncContract.vocabularyItemID(id)),
            "vocabulary-6f1c2e3a-0000-4000-8000-00000000abcd"
        )
        let payload = Muesli.SettingsSyncContract.payload(
            known: Muesli.SettingsSyncContract.vocabularyFields(Muesli.CustomWord(id: id, word: "muesli")),
            base: nil
        )
        // Byte-identical to the Mac test: both apps must produce the same payload.
        XCTAssertEqual(
            String(data: payload, encoding: .utf8),
            #"{"aliases":[],"id":"6F1C2E3A-0000-4000-8000-00000000ABCD","is_enabled":true,"kind":"vocabulary","matching_threshold":0.85,"replacement":null,"word":"muesli"}"#
        )
    }

    func testPayloadKeepsKeysWrittenByANewerApp() throws {
        let merged = Muesli.SettingsSyncContract.payload(
            known: ["word": "new"],
            base: Data(#"{"future_flag":true,"word":"old"}"#.utf8)
        )
        let object = try XCTUnwrap(Muesli.SettingsSyncContract.payloadObject(merged))
        XCTAssertEqual(object["future_flag"] as? Bool, true)
        XCTAssertEqual(object["word"] as? String, "new")
    }

    // MARK: Matching parity with the Mac

    func testShortcutsAndAliasesMatchLikeTheMac() {
        let shortcut = Muesli.CustomWord(word: "my address", replacement: "1 Infinite Loop\nCupertino", kind: .shortcut)
        XCTAssertEqual(
            Muesli.CustomWordMatcher.apply(text: "send it to my address please", customWords: [shortcut]),
            "send it to 1 Infinite Loop\nCupertino please"
        )
        let word = Muesli.CustomWord(word: "Kubernetes", aliases: ["cube ernetes"])
        XCTAssertEqual(Muesli.CustomWordMatcher.apply(text: "deploy to cube ernetes", customWords: [word]), "deploy to Kubernetes")
        var disabled = word
        disabled.isEnabled = false
        XCTAssertEqual(Muesli.CustomWordMatcher.apply(text: "deploy to cube ernetes", customWords: [disabled]), "deploy to cube ernetes")
    }

    func testOlderRowsWithoutKindOrAliasesStillDecode() throws {
        let legacy = Data(#"{"id":"6F1C2E3A-0000-4000-8000-00000000ABCD","word":"muesli","replacement":"Muesli","matching_threshold":0.8,"created_at":0,"is_enabled":true}"#.utf8)
        let word = try JSONDecoder().decode(Muesli.CustomWord.self, from: legacy)
        XCTAssertEqual(word.kind, .vocabulary)
        XCTAssertEqual(word.aliases, [])
    }

    // MARK: Outbox

    func testDictionaryEditsAreRecordedOnlyWhenContentChanges() throws {
        var word = Muesli.CustomWord(word: "Kubernetes")
        try store.addCustomWord(word)
        XCTAssertEqual(try store.settingsItemsNeedingSync().count, 1)
        let first = try XCTUnwrap(try store.settingsItemsNeedingSync().first)

        // Rewriting the same list (as the settings screen does) is not an edit.
        try store.saveCustomWords([word])
        XCTAssertEqual(try store.settingsItemsNeedingSync().first?.updatedAt, first.updatedAt)

        word.aliases = ["cube ernetes"]
        try store.updateCustomWord(word)
        XCTAssertNotEqual(try store.settingsItemsNeedingSync().first?.payload, first.payload)

        try store.removeCustomWord(id: word.id)
        let tombstone = try XCTUnwrap(try store.settingsItemsNeedingSync().first)
        XCTAssertTrue(tombstone.isDeleted)
        XCTAssertNil(tombstone.payload)
    }

    func testAcknowledgingAnOlderUploadKeepsANewerEditDirty() throws {
        var word = Muesli.CustomWord(word: "Kubernetes")
        try store.addCustomWord(word)
        let sent = try XCTUnwrap(try store.settingsItemsNeedingSync().first)
        Thread.sleep(forTimeInterval: 0.01)
        word.aliases = ["cube"]
        try store.updateCustomWord(word)
        XCTAssertFalse(try store.markSettingsItemSynced(
            recordName: sent.recordName, changeTag: "a", systemFields: nil, recordUpdatedAt: sent.updatedAt
        ))
        XCTAssertTrue(try store.hasSettingsItemsNeedingSync())
    }

    // MARK: Incoming

    func testRemoteWordsReachTheDictionaryAndOlderRemotesLose() throws {
        var word = Muesli.CustomWord(word: "Kubernetes")
        XCTAssertEqual(try store.upsertSyncedSettingsItems([remoteWord(word, updatedAt: t0)]).count, 1)
        XCTAssertEqual(try store.customWords().map(\.word), ["Kubernetes"])
        XCTAssertFalse(try store.hasSettingsItemsNeedingSync())

        word.aliases = ["older"]
        XCTAssertTrue(try store.upsertSyncedSettingsItems([remoteWord(word, updatedAt: t0 - 5)]).isEmpty)
        XCTAssertEqual(try store.customWords().first?.aliases, [])

        XCTAssertEqual(try store.upsertSyncedSettingsItems([remoteWord(word, updatedAt: t0 + 5, deleted: true)]).count, 1)
        XCTAssertEqual(try store.customWords(), [])
    }

    func testAnUnsentLocalEditBeatsAnOlderRemoteChange() throws {
        var word = Muesli.CustomWord(word: "Kubernetes")
        try store.upsertSyncedSettingsItems([remoteWord(word, updatedAt: t0)])
        word.aliases = ["local"]
        try store.updateCustomWord(word)
        let localEdit = try XCTUnwrap(try store.settingsItemsNeedingSync().first).updatedAt

        var remote = word
        remote.aliases = ["remote"]
        // Older than the unsent edit, then an exact tie: the local edit wins both.
        XCTAssertTrue(try store.upsertSyncedSettingsItems([remoteWord(remote, updatedAt: localEdit - 1)]).isEmpty)
        XCTAssertTrue(try store.upsertSyncedSettingsItems([remoteWord(remote, updatedAt: localEdit)]).isEmpty)
        XCTAssertEqual(try store.customWords().first?.aliases, ["local"])
        XCTAssertTrue(try store.hasSettingsItemsNeedingSync())
    }

    func testTheSameWordOnBothDevicesMergesIntoOneEntry() throws {
        let local = Muesli.CustomWord(word: "Muesli")
        try store.addCustomWord(local)
        let remote = Muesli.CustomWord(word: "muesli ", aliases: ["mew sli"])
        try store.upsertSyncedSettingsItems([remoteWord(remote, updatedAt: Date().addingTimeInterval(60))])

        let words = try store.customWords()
        XCTAssertEqual(words.count, 1)
        XCTAssertEqual(words.first?.aliases, ["mew sli"])
        let names = [local, remote].map {
            Muesli.SettingsSyncContract.recordName(itemType: .vocabulary, itemID: Muesli.SettingsSyncContract.vocabularyItemID($0.id))
        }
        XCTAssertEqual(words.first.map { Muesli.SettingsSyncContract.vocabularyItemID($0.id) },
                       names.min().map { String($0.dropFirst("vocabulary-".count)) })
        let loser = try XCTUnwrap(try store.settingsItemForSync(recordName: names.max()!))
        XCTAssertTrue(loser.isDeleted)
        XCTAssertTrue(try store.settingsItemsNeedingSync().contains { $0.recordName == loser.recordName })
    }

    private func duplicate(
        _ recordName: String, _ word: Muesli.CustomWord, at offset: TimeInterval
    ) -> Muesli.SettingsSyncDuplicateResolver.Candidate {
        .init(recordName: recordName,
              payload: Muesli.SettingsSyncContract.payload(known: Muesli.SettingsSyncContract.vocabularyFields(word), base: nil),
              updatedAt: t0.addingTimeInterval(offset))
    }

    func testThreeCopiesOfAWordKeepTheNewestContentAndEveryHeardAsInAnyOrder() throws {
        let oldest = Muesli.CustomWord(word: "Thiruvallikeni", aliases: ["Tirwalikeni"])
        let middle = Muesli.CustomWord(word: "thiruvallikeni", aliases: ["thiruvallu kenya"])
        let newest = Muesli.CustomWord(word: "Thiruvallikeni", matchingThreshold: 0.9, aliases: ["Trollic Kenny", "TIRWALIKENI"])
        let group = [duplicate("vocabulary-a", oldest, at: 1), duplicate("vocabulary-b", middle, at: 2), duplicate("vocabulary-c", newest, at: 3)]

        let results = [group, group.reversed(), [group[1], group[0], group[2]]].map { Muesli.SettingsSyncDuplicateResolver.resolve($0) }
        XCTAssertEqual(Set(results.map { $0?.survivorPayload }).count, 1, "read order must not matter")
        let resolution = try XCTUnwrap(results[0])
        XCTAssertEqual(resolution.survivorRecordName, "vocabulary-a")
        XCTAssertEqual(Set(resolution.tombstonedRecordNames), ["vocabulary-b", "vocabulary-c"])
        let merged = try XCTUnwrap(Muesli.SettingsSyncContract.customWord(fromPayload: resolution.survivorPayload))
        XCTAssertEqual(merged.id, oldest.id)
        XCTAssertEqual(merged.matchingThreshold, 0.9, accuracy: 0.001)
        XCTAssertEqual(merged.aliases, ["Trollic Kenny", "TIRWALIKENI", "thiruvallu kenya"])
    }

    func testDuplicateShortcutsKeepOnlyTheNewestExpansion() throws {
        let older = Muesli.CustomWord(word: "my email", replacement: "a@example.org", aliases: ["mail me"], kind: .shortcut)
        let newer = Muesli.CustomWord(word: "My Email", replacement: "b@example.org", kind: .shortcut)
        let resolution = try XCTUnwrap(Muesli.SettingsSyncDuplicateResolver.resolve(
            [duplicate("vocabulary-a", older, at: 1), duplicate("vocabulary-b", newer, at: 2)]
        ))
        let merged = try XCTUnwrap(Muesli.SettingsSyncContract.customWord(fromPayload: resolution.survivorPayload))
        XCTAssertEqual(merged.replacement, "b@example.org")
        XCTAssertEqual(merged.aliases, [])
        XCTAssertEqual(resolution.tombstonedRecordNames, ["vocabulary-b"])
    }

    func testTemplatesFromTheMacAreListedAndRemoved() throws {
        let template = Muesli.SyncedMeetingTemplate(id: "ABC", name: "Board update", prompt: "## Decisions", icon: "doc.text")
        let item = Muesli.SyncSettingsItem(
            itemType: .template,
            itemID: "ABC",
            payload: Muesli.SettingsSyncContract.payload(known: Muesli.SettingsSyncContract.templateFields(template), base: nil),
            createdAt: t0,
            updatedAt: t0,
            isDeleted: false
        )
        try store.upsertSyncedSettingsItems([item])
        XCTAssertEqual(try store.syncedMeetingTemplates(), [template])

        let choice = MeetingTemplateChoice.resolve("mac:ABC", syncedTemplates: [template])
        XCTAssertEqual(choice.label, "Board update")
        XCTAssertEqual(choice.instructions, "## Decisions")
        XCTAssertEqual(choice.telemetryValue, "mac_custom")

        var deleted = item
        deleted.isDeleted = true
        deleted.payload = nil
        deleted.updatedAt = t0 + 1
        try store.upsertSyncedSettingsItems([deleted])
        XCTAssertEqual(try store.syncedMeetingTemplates(), [])
        XCTAssertEqual(MeetingTemplateChoice.resolve("mac:ABC", syncedTemplates: []).id, "general")
    }

    // MARK: CloudKit mapping and engine

    func testCloudRecordRoundTripKeepsShortcutTextExactly() throws {
        let word = Muesli.CustomWord(word: "brb", replacement: "be right back\n", kind: .shortcut)
        let item = remoteWord(word, updatedAt: t0)
        let record = ICloudTextSyncEngine.settingsCloudRecord(from: item)
        XCTAssertEqual(record.recordType, "MuesliSettingsItem")
        XCTAssertEqual(record.recordID.zoneID.zoneName, "MuesliSyncZone")
        let decoded = try XCTUnwrap(ICloudTextSyncEngine.syncSettingsItem(from: record))
        // Byte-identical after a round trip, or devices would re-upload forever.
        XCTAssertEqual(decoded.payload, item.payload)
        let payload = try XCTUnwrap(decoded.payload)
        XCTAssertEqual(Muesli.SettingsSyncContract.customWord(fromPayload: payload)?.replacement, "be right back\n")

        let unknown = CKRecord(
            recordType: "MuesliSettingsItem",
            recordID: CKRecord.ID(recordName: "snippet-1", zoneID: ICloudTextSyncEngine.Schema.syncZoneID)
        )
        unknown["itemType"] = "snippet" as NSString
        unknown["createdAt"] = Date() as NSDate
        unknown["updatedAt"] = Date() as NSDate
        XCTAssertNil(ICloudTextSyncEngine.syncSettingsItem(from: unknown))
    }

    func testEngineUploadsSettingsAndAcknowledgesFromWhatWasSent() async throws {
        try store.addCustomWord(Muesli.CustomWord(word: "Kubernetes"))
        let item = try XCTUnwrap(try store.settingsItemsNeedingSync().first)
        let engine = MuesliCKSyncEngine(store: store)
        let recordID = CKRecord.ID(recordName: item.recordName, zoneID: ICloudTextSyncEngine.Schema.syncZoneID)

        let batch = await engine.makeRecordBatch(pendingChanges: [.saveRecord(recordID)])
        XCTAssertEqual(batch.recordsToSave.map(\.recordType), ["MuesliSettingsItem"])

        // A partial server reply (no fields) is still acknowledged.
        let partial = CKRecord(recordType: "MuesliSettingsItem", recordID: recordID)
        try await engine.handleSentRecordChanges(savedRecords: [partial], failedRecordSaves: [], state: SettingsPendingState())
        XCTAssertFalse(try store.hasSettingsItemsNeedingSync())
    }
}

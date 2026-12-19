import CryptoKit
import Foundation

// Ported from muesli for Mac (MuesliCore/SettingsSync.swift). Keep the two in step.

/// The kinds of user settings that sync between muesli for Mac and iPhone.
/// See `docs/icloud-settings-sync.md`; muesli for Mac pins the same literals.
enum SyncSettingsItemType: String, Codable, Sendable, CaseIterable {
    case vocabulary
    case template
}

/// One synced settings item as it is stored in the local outbox and in CloudKit.
/// `payload` is canonical JSON (sorted keys) and is nil for tombstones.
struct SyncSettingsItem: Equatable, Sendable {
    var itemType: SyncSettingsItemType
    var itemID: String
    var payload: Data?
    var createdAt: Date
    var updatedAt: Date
    var isDeleted: Bool
    var cloudChangeTag: String?
    var cloudSystemFields: Data?

    init(
        itemType: SyncSettingsItemType,
        itemID: String,
        payload: Data?,
        createdAt: Date,
        updatedAt: Date,
        isDeleted: Bool,
        cloudChangeTag: String? = nil,
        cloudSystemFields: Data? = nil
    ) {
        self.itemType = itemType
        self.itemID = itemID
        self.payload = isDeleted ? nil : payload
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.isDeleted = isDeleted
        self.cloudChangeTag = cloudChangeTag
        self.cloudSystemFields = cloudSystemFields
    }

    var recordName: String {
        SettingsSyncContract.recordName(itemType: itemType, itemID: itemID)
    }
}

/// Literal names and payload rules shared with muesli for Mac. Changing anything here
/// requires the same change in muesli (Mac) and, for CloudKit fields, a schema deploy.
enum SettingsSyncContract {
    static let recordType = "MuesliSettingsItem"
    static let schemaVersion = 1
    /// Stored next to the CKSyncEngine state. Its presence means this build has
    /// already replayed the sync zone once to pick up items older builds skipped.
    static let replayMarkerKey = "cksyncengine.settingsItems.replay.v1"

    enum Field {
        static let itemType = "itemType"
        static let payload = "payload"
        static let schemaVersion = "schemaVersion"
        static let createdAt = "createdAt"
        static let updatedAt = "updatedAt"
        static let isDeleted = "isDeleted"
    }

    static func recordName(itemType: SyncSettingsItemType, itemID: String) -> String {
        "\(itemType.rawValue)-\(itemID)"
    }

    static func vocabularyItemID(_ id: UUID) -> String {
        id.uuidString.lowercased()
    }

    // MARK: Payload encoding

    /// Overlays the keys this build understands on the last known payload, so keys
    /// written by a newer app survive an edit made here.
    static func payload(known: [String: Any], base: Data?) -> Data {
        var object = base.flatMap(payloadObject) ?? [:]
        for (key, value) in known { object[key] = value }
        return canonicalJSON(object)
    }

    static func payloadObject(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Sorted keys, and fractional numbers written in their shortest form, so
    /// decoding and re-encoding a payload gives identical bytes on every device.
    /// Without this, `0.85` re-encodes as `0.84999999999999998` and two devices
    /// would keep re-uploading the same item to each other.
    static func canonicalJSON(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(
            withJSONObject: normalizedJSONValue(object),
            options: [.sortedKeys, .withoutEscapingSlashes]
        )) ?? Data("{}".utf8)
    }

    private static func normalizedJSONValue(_ value: Any) -> Any {
        switch value {
        case let dictionary as [String: Any]:
            return dictionary.mapValues(normalizedJSONValue)
        case let array as [Any]:
            return array.map(normalizedJSONValue)
        case let decimal as NSDecimalNumber:
            return NSDecimalNumber(string: "\(decimal.doubleValue)")
        case let number as NSNumber:
            guard CFGetTypeID(number) != CFBooleanGetTypeID(), CFNumberIsFloatType(number) else {
                return number
            }
            return NSDecimalNumber(string: "\(number.doubleValue)")
        default:
            return value
        }
    }

    // MARK: Vocabulary

    static func vocabularyFields(_ word: CustomWord) -> [String: Any] {
        [
            "id": word.id.uuidString,
            "kind": word.kind.rawValue,
            "word": word.word,
            "aliases": word.aliases,
            "replacement": word.replacement.map { $0 as Any } ?? NSNull(),
            // Rounded to two decimals; canonicalJSON writes it as "0.85".
            "matching_threshold": (word.matchingThreshold * 100).rounded() / 100,
            "is_enabled": word.isEnabled,
        ]
    }

    /// Decodes a vocabulary payload. `createdAt` is local bookkeeping, not payload.
    static func customWord(fromPayload data: Data, createdAt: Date = .now) -> CustomWord? {
        guard let object = payloadObject(data),
              let idString = object["id"] as? String,
              let id = UUID(uuidString: idString),
              let word = object["word"] as? String else {
            return nil
        }
        let kind = (object["kind"] as? String).flatMap(CustomWord.Kind.init(rawValue:))
        return CustomWord(
            id: id,
            word: word,
            replacement: object["replacement"] as? String,
            matchingThreshold: (object["matching_threshold"] as? NSNumber)?.doubleValue ?? 0.85,
            aliases: (object["aliases"] as? [String]) ?? [],
            kind: kind,
            createdAt: createdAt,
            isEnabled: (object["is_enabled"] as? Bool) ?? true
        )
    }

    /// Two live vocabulary items with the same key are one entry (contract rule 4).
    static func vocabularyMergeKey(kind: CustomWord.Kind, word: String) -> String {
        let collapsed = word
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return "\(kind.rawValue)|\(collapsed)"
    }

    static func vocabularyMergeKey(payload: Data) -> String? {
        guard let entry = customWord(fromPayload: payload) else { return nil }
        return vocabularyMergeKey(kind: entry.kind, word: entry.word)
    }

    // MARK: Templates

    static func templateFields(_ template: SyncedMeetingTemplate) -> [String: Any] {
        [
            "id": template.id,
            "name": template.name,
            "prompt": template.prompt,
            "icon": template.icon,
        ]
    }

    static func template(fromPayload data: Data) -> SyncedMeetingTemplate? {
        guard let object = payloadObject(data),
              let id = object["id"] as? String, !id.isEmpty,
              let name = object["name"] as? String,
              let prompt = object["prompt"] as? String else {
            return nil
        }
        return SyncedMeetingTemplate(
            id: id,
            name: name,
            prompt: prompt,
            icon: (object["icon"] as? String) ?? SyncedMeetingTemplate.fallbackIcon
        )
    }

    // MARK: Stable fallback identity

    /// A content-derived UUID for entries saved without an id, so repeated loads of
    /// the same file keep one identity instead of looking like delete + insert.
    static func derivedUUID(_ parts: [String]) -> UUID {
        let digest = SHA256.hash(data: Data(parts.joined(separator: "\u{1F}").utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50 // version 5 style
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // RFC 4122 variant
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

/// Deterministic duplicate resolution for vocabulary (contract rule 4). Both apps
/// run the same rule, so they converge without coordinating.
enum SettingsSyncDuplicateResolver {
    struct Candidate: Equatable, Sendable {
        var recordName: String
        var payload: Data
        var updatedAt: Date

        init(recordName: String, payload: Data, updatedAt: Date) {
            self.recordName = recordName
            self.payload = payload
            self.updatedAt = updatedAt
        }
    }

    struct Resolution: Equatable, Sendable {
        /// The surviving record and the payload it should carry.
        var survivorRecordName: String
        var survivorPayload: Data
        /// True when the survivor's content changed and must be uploaded.
        var survivorChanged: Bool
        var tombstonedRecordNames: [String]
    }

    /// Resolves a whole group of duplicates in one step, so the result never
    /// depends on the order rows were read in. Returns nil for fewer than two records.
    static func resolve(_ group: [Candidate]) -> Resolution? {
        var seenRecords = Set<String>()
        let candidates = group.filter { seenRecords.insert($0.recordName).inserted }
        guard candidates.count > 1,
              let survivor = candidates.min(by: { $0.recordName < $1.recordName }) else { return nil }
        // Newest edit first. Equal times prefer the smaller record name, so the survivor.
        let byRecency = candidates.sorted {
            $0.updatedAt != $1.updatedAt ? $0.updatedAt > $1.updatedAt : $0.recordName < $1.recordName
        }
        let survivorObject = SettingsSyncContract.payloadObject(survivor.payload) ?? [:]
        var object = SettingsSyncContract.payloadObject(byRecency[0].payload) ?? [:]
        // Keep the survivor's id inside its payload; only content moves across.
        if let survivorID = survivorObject["id"] {
            object["id"] = survivorID
        }
        // A word keeps every "heard as" spelling any copy had, newest first.
        if object["kind"] as? String == CustomWord.Kind.vocabulary.rawValue {
            var seenAliases: Set<String> = [(object["word"] as? String ?? "").lowercased()]
            var aliases: [String] = []
            for candidate in byRecency {
                let candidateAliases = SettingsSyncContract.payloadObject(candidate.payload)?["aliases"] as? [String] ?? []
                for alias in candidateAliases where seenAliases.insert(alias.lowercased()).inserted {
                    aliases.append(alias)
                }
            }
            object["aliases"] = aliases
        }
        let unchanged = (object as NSDictionary).isEqual(to: survivorObject)
        let payload = unchanged ? survivor.payload : SettingsSyncContract.canonicalJSON(object)
        return Resolution(
            survivorRecordName: survivor.recordName,
            survivorPayload: payload,
            survivorChanged: !unchanged,
            tombstonedRecordNames: candidates.map(\.recordName).filter { $0 != survivor.recordName }
        )
    }
}

/// A custom meeting template made on the Mac. The iPhone uses these but does
/// not edit them (see docs/icloud-settings-sync.md).
struct SyncedMeetingTemplate: Codable, Equatable, Identifiable, Sendable {
    static let fallbackIcon = "square.and.pencil"

    var id: String
    var name: String
    var prompt: String
    var icon: String
}

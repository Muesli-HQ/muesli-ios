import Foundation
import TinyASR

enum TinyASRModelLoader {
    /// Loads an uncompressed TinyASR pack from `directory` (`<packID>.tzf`, `silero_vad.onnx`,
    /// optional `tinypar.tpar`, and optional `tinylid.bin`).
    static func loadRuntime(
        from directory: URL,
        packID: String? = nil,
        threads: Int? = nil
    ) throws -> TinyASRRuntime {
        let fm = FileManager.default
        let asrURL: URL
        if let packID {
            let candidate = directory.appendingPathComponent("\(packID).tzf")
            if fm.fileExists(atPath: candidate.path) {
                asrURL = candidate
            } else if let found = firstModelFile(in: directory) {
                asrURL = found
            } else {
                throw TinyASRError.loadFailed("Missing TinyASR model file \(packID).tzf")
            }
        } else if let found = firstModelFile(in: directory) {
            asrURL = found
        } else {
            throw TinyASRError.loadFailed("Missing TinyASR .tzf model file")
        }

        let vadURL = directory.appendingPathComponent(TinyASRPackCatalog.vadFileName)
        guard fm.fileExists(atPath: vadURL.path) else {
            throw TinyASRError.loadFailed("Missing \(TinyASRPackCatalog.vadFileName)")
        }

        let paraCandidate = directory.appendingPathComponent(TinyASRPackCatalog.paraFileName)
        let paraURL = fm.fileExists(atPath: paraCandidate.path) ? paraCandidate : nil

        let lidCandidate = directory.appendingPathComponent(TinyASRPackCatalog.lidFileName)
        let lidURL = fm.fileExists(atPath: lidCandidate.path) ? lidCandidate : nil

        return try TinyASRRuntime(
            asrURL: asrURL,
            vadURL: vadURL,
            paraURL: paraURL,
            lidURL: lidURL,
            threads: threads
        )
    }

    /// Builds a TinyASR context-biasing payload from enabled vocabulary entries.
    /// Shortcuts are excluded so expansions aren't fed into acoustic biasing.
    static func contextBiasing(from customWords: [CustomWord], enabled: Bool) -> TinyASRContext? {
        guard enabled else { return nil }
        let terms = customWords
            .filter { $0.isEnabled && $0.kind == .vocabulary }
            .map { $0.word.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !terms.isEmpty else { return nil }
        return TinyASRContext(title: terms.prefix(128).joined(separator: ", "))
    }

    private static func firstModelFile(in directory: URL) -> URL? {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )) ?? []
        return items
            .filter { $0.pathExtension.lowercased() == "tzf" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .first
    }
}

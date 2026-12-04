#if DEBUG
import Foundation
import Observation
import SwiftUI
import UIKit

/// Debug-only benchmark for Apple Intelligence cleanup, run on a physical device
/// in the development app.
///
/// Copy `Documents/apple-cleanup-bench/input.jsonl` into the app container
/// (one `{"id", "text", "app_context"}` object per line), then launch with
/// `--muesli-apple-cleanup-bench`. Each row is cleaned with every prompt in
/// turn, and results are appended to `results.jsonl` as they finish, so an
/// interrupted run resumes where it stopped. `status.json` reports progress.
/// See `scripts/apple-cleanup-bench.sh`.
@MainActor
enum AppleCleanupBench {
    static let launchArgument = "--muesli-apple-cleanup-bench"
    static let display = AppleCleanupBenchDisplay()
    private static var started = false

    static var isRequested: Bool {
        Bundle.main.bundleIdentifier == "com.phequals7.muesli.ios.dev"
            && ProcessInfo.processInfo.arguments.contains(launchArgument)
    }

    private static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("apple-cleanup-bench", isDirectory: true)
    }

    static func runIfRequested() async {
        guard isRequested, !started else { return }
        started = true
        let previousIdleTimer = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = previousIdleTimer }

        let inputURL = directory.appendingPathComponent("input.jsonl")
        let resultsURL = directory.appendingPathComponent("results.jsonl")
        guard let input = try? String(contentsOf: inputURL, encoding: .utf8) else {
            finish(state: "failed", detail: "Missing \(inputURL.path)")
            return
        }
        let rows: [[String: Any]] = input.split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
        let prompts = AppleCleanupPrompt.allCases
        var done = Set<String>()
        if let existing = try? String(contentsOf: resultsURL, encoding: .utf8) {
            for line in existing.split(separator: "\n") {
                if let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                   let id = object["id"] as? String, let prompt = object["prompt"] as? String {
                    done.insert("\(id)|\(prompt)")
                }
            }
        }
        let total = rows.count * prompts.count
        display.total = total
        display.completed = done.count
        display.availability = AppleIntelligenceCleaner.availabilitySummary
        writeStatus(state: "running", completed: done.count, total: total)
        guard AppleIntelligenceCleaner.isAvailable else {
            finish(state: "failed", detail: display.availability)
            return
        }

        // Warm the model once so the first row's time isn't the cold start.
        if let first = rows.first?["text"] as? String {
            _ = await AppleIntelligenceCleaner.clean(first, prompt: .adapted)
        }

        for row in rows {
            guard let id = row["id"] as? String, let text = row["text"] as? String else { continue }
            let appContext = row["app_context"] as? String
            for prompt in prompts where !done.contains("\(id)|\(prompt.rawValue)") {
                display.detail = "\(prompt.title) · \(id)"
                let result = await AppleIntelligenceCleaner.clean(text, appContext: appContext, prompt: prompt)
                var record: [String: Any] = [
                    "id": id,
                    "prompt": prompt.rawValue,
                    "output": result.text,
                    "seconds": result.seconds,
                    "app_state": UIApplication.shared.applicationState == .active ? "active" : "background",
                ]
                if let raw = result.rawOutput { record["raw_output"] = raw }
                if let reason = result.fallbackReason { record["fallback"] = reason }
                append(record, to: resultsURL)
                done.insert("\(id)|\(prompt.rawValue)")
                display.completed = done.count
                writeStatus(state: "running", completed: done.count, total: total)
            }
        }
        finish(state: "finished", detail: "\(done.count) of \(total)")
    }

    private static func finish(state: String, detail: String) {
        display.detail = detail
        display.isFinished = true
        writeStatus(state: state, completed: display.completed, total: display.total, detail: detail)
        print("MUESLI_APPLE_CLEANUP_BENCH \(state) \(detail)")
    }

    private static func append(_ record: [String: Any], to url: URL) {
        guard var data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    private static func writeStatus(state: String, completed: Int, total: Int, detail: String? = nil) {
        var status: [String: Any] = [
            "state": state,
            "completed": completed,
            "total": total,
            "availability": display.availability,
            "updatedAt": Date.now.ISO8601Format(),
        ]
        if let detail { status["detail"] = detail }
        if let data = try? JSONSerialization.data(withJSONObject: status, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: directory.appendingPathComponent("status.json"), options: .atomic)
        }
    }
}

@MainActor @Observable
final class AppleCleanupBenchDisplay {
    var completed = 0
    var total = 0
    var detail = "Starting"
    var availability = ""
    var isFinished = false
}

struct AppleCleanupBenchProgressView: View {
    private var display: AppleCleanupBenchDisplay { AppleCleanupBench.display }

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
            Text(display.isFinished ? "Cleanup bench finished" : "Cleanup bench · keep the app open")
                .font(MuesliTheme.headline())
            ProgressView(value: Double(display.completed), total: Double(max(display.total, 1)))
            Text("\(display.completed)/\(display.total) · \(display.detail)")
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textSecondary)
                .lineLimit(1)
        }
        .padding(MuesliTheme.spacing12)
        .background(MuesliTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .padding(.horizontal, MuesliTheme.spacing16)
    }
}

/// Debug screen to try Apple Intelligence cleanup on pasted text.
struct AppleCleanupPlaygroundView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var input = "um so i think we should ship it on friday no wait thursday and uh send the notes to priya"
    @State private var appContext = ""
    @State private var prompt: AppleCleanupPrompt = .adapted
    @State private var result: AppleCleanupResult?
    @State private var isRunning = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Model") {
                    Text(AppleIntelligenceCleaner.availabilitySummary)
                    Picker("Prompt", selection: $prompt) {
                        ForEach(AppleCleanupPrompt.allCases) { Text($0.title).tag($0) }
                    }
                }
                Section("Dictated text") {
                    TextEditor(text: $input).frame(minHeight: 120)
                }
                Section("App context (optional)") {
                    TextField("App: Mail", text: $appContext, axis: .vertical)
                }
                Section {
                    Button(isRunning ? "Cleaning…" : "Clean up") {
                        isRunning = true
                        Task {
                            result = await AppleIntelligenceCleaner.clean(
                                input, appContext: appContext.isEmpty ? nil : appContext, prompt: prompt)
                            isRunning = false
                        }
                    }
                    .disabled(isRunning || input.isEmpty)
                }
                if let result {
                    Section(String(format: "Result · %.2f s", result.seconds)) {
                        Text(result.text).textSelection(.enabled)
                        if let reason = result.fallbackReason {
                            Text("Kept the raw text: \(reason)").foregroundStyle(MuesliTheme.destructive)
                            if let raw = result.rawOutput {
                                Text(raw).font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textSecondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Apple cleanup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
#endif

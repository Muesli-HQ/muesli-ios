import UIKit

/// All distances are in key pitches. Only the current word has a tap trace.
/// The bias estimates live in memory for this keyboard process.
struct KeyboardTouch {
    struct Tap {
        let letter: Character
        let raw: Character
        let offset: CGPoint
        let fast: Bool
        let candidates: [(Character, Double)]
    }

    private struct Bias {
        var mean = CGPoint.zero
        var count = 0

        mutating func add(_ p: CGPoint) {
            count = min(40, count + 1)
            mean.x += (p.x - mean.x) / CGFloat(count)
            mean.y += (p.y - mean.y) / CGFloat(count)
        }

        var shift: CGPoint {
            let scale = min(0.8, CGFloat(count) / 24)
            return CGPoint(x: max(-0.16, min(0.16, mean.x * scale)), y: max(-0.16, min(0.16, mean.y * scale)))
        }
    }

    private var keys = [Character: Bias]()
    private var zones = [Int: Bias]()
    private var lastTime: TimeInterval = 0
    private(set) var trace = [Tap]()
    var odds = [Character: Double]()
    var enabled = false
    private static let positions = KeyboardSuggestionEngine.keyPositions
    private static let nearby = positions.mapValues { origin in
        positions.filter { abs($0.value.x - origin.x) <= 1 && abs($0.value.y - origin.y) <= 1 }
    }

    private func zone(_ x: Double, _ fast: Bool) -> Int {
        (x < 4.5 ? 0 : 1) + (fast ? 2 : 0)
    }

    mutating func resolve(_ raw: Character, offset: CGPoint, pitch: CGSize, time: TimeInterval) -> Tap? {
        guard enabled, let origin = Self.positions[raw], let nearby = Self.nearby[raw] else { return nil }
        let fast = time - lastTime < 0.18
        lastTime = time
        let x = origin.x + offset.x, y = origin.y + offset.y
        var best = raw
        var bestScore = -Double.infinity
        var choices = [(Character, Double)]()
        for (letter, center) in nearby {
            let dx = x - center.x, dy = y - center.y
            guard letter == raw || abs(dx) <= 1.12 && abs(dy) <= 1.05 else { continue }
            let local = keys[letter]?.shift ?? .zero
            let group = zones[zone(center.x, fast)]?.shift ?? .zero
            let u = dx - 0.55 * local.x - 0.45 * group.x
            let v = dy - 0.55 * local.y - 0.45 * group.y
            let cost = (u * u * 6.5 + v * v * 8.5) * (fast ? 0.90 : 1)
            choices.append((letter, cost))
            // Only ambiguous edges may change. Never take a deliberate central tap.
            let edge = max((abs(dx) - 0.5) * pitch.width, (abs(dy) - 0.5) * pitch.height)
            guard letter == raw || edge < 6 && max(abs(offset.x), abs(offset.y)) > 0.33 else { continue }
            let score = (odds[letter] ?? 0) * 0.55 - cost
            if score > bestScore || score == bestScore && letter == raw {
                best = letter
                bestScore = score
            }
        }
        return Tap(letter: best, raw: raw, offset: offset, fast: fast, candidates: choices)
    }

    mutating func append(_ tap: Tap?) {
        guard let tap, trace.count < 24 else { trace.removeAll(); return }
        trace.append(tap)
    }

    mutating func sync(_ partial: String) {
        if !enabled || !partial.lowercased().elementsEqual(trace.map(\.letter)) { trace.removeAll() }
    }

    mutating func learn(_ confirmed: String) {
        defer { trace.removeAll() }
        guard enabled, confirmed.count == trace.count else { return }
        for (letter, tap) in zip(confirmed.lowercased(), trace) {
            guard tap.raw == letter, tap.letter == letter, let center = Self.positions[letter],
                  abs(tap.offset.x) < 0.5, abs(tap.offset.y) < 0.5 else { continue }
            keys[letter, default: Bias()].add(tap.offset)
            zones[zone(center.x, tap.fast), default: Bias()].add(tap.offset)
        }
    }
}

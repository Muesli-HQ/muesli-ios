import SwiftUI
import UIKit

/// The letter keys. One UIKit view tracks every finger, because fast typing
/// overlaps touches and lands between keys, which a button per key drops.
struct KeyboardKeys: UIViewRepresentable {
    let typing: KeyboardTypingController
    let haptics: KeyboardHaptics
    let onNextKeyboard: () -> Void

    func makeUIView(context: Context) -> KeyboardKeysView {
        KeyboardKeysView(typing: typing, haptics: haptics, onNextKeyboard: onNextKeyboard)
    }

    func updateUIView(_ view: KeyboardKeysView, context: Context) {
        view.update(content)
    }

    // Read here so SwiftUI observes them.
    private var content: KeyboardKeysView.Content {
        .init(page: typing.page, shift: typing.shift, field: typing.field, returnKey: typing.returnKey,
              showsNextKeyboard: typing.showsNextKeyboard, metrics: typing.metrics)
    }
}

final class KeyboardKeysView: UIView {
    struct Content: Equatable {
        var page: KeyboardPage
        var shift: KeyboardShift
        var field: KeyboardLayout.Field
        var returnKey: UIReturnKeyType
        var showsNextKeyboard: Bool
        var metrics: KeyboardMetrics
    }

    private struct Press {
        var key: Int
        var tap: KeyboardTouch.Tap?
        var origin: CGPoint
        /// Extra letters are showing and the finger is choosing one.
        var isChoosing = false
        var isMovingCursor = false
        var movedSteps = 0
        var timer: Timer?
    }

    private static let holdDelay: TimeInterval = 0.4
    private static let repeatInterval: TimeInterval = 0.09
    private static let repeatsBeforeWords = 20
    private static let pointsPerCursorStep: CGFloat = 9

    private let typing: KeyboardTypingController
    private let haptics: KeyboardHaptics
    private let onNextKeyboard: () -> Void
    private var content: Content?
    private var laidOutWidth: CGFloat = 0
    private var laidOutLetterSize: CGFloat = 0
    private var keys: [KeyboardKey] = []
    private var caps: [KeyCapView] = []
    /// Touch areas: they meet, so no tap falls between keys.
    private var touchAreas: [CGRect] = []
    private var letterIndices = [Character: Int]()
    private var presses: [UITouch: Press] = [:]
    private let preview = KeyPreviewView()

    init(typing: KeyboardTypingController, haptics: KeyboardHaptics, onNextKeyboard: @escaping () -> Void) {
        self.typing = typing
        self.haptics = haptics
        self.onNextKeyboard = onNextKeyboard
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        preview.isHidden = true
        addSubview(preview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func update(_ new: Content) {
        guard new != content else { return }
        var previous = content
        content = new
        previous?.shift = new.shift
        if previous == new { refreshCaps() } else { rebuild() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width != laidOutWidth { rebuild() }
    }

    private func rebuild() {
        guard let content, bounds.width > 0 else { return }
        laidOutWidth = bounds.width
        let rows = KeyboardLayout.rows(page: content.page, field: content.field, showsNextKeyboard: content.showsNextKeyboard)
        let frames = content.metrics.frames(for: rows, width: bounds.width)
        let nextKeys = rows.flatMap { $0 }
        // Keep the original tap and hold timer unless its slot changed actions.
        for (touch, press) in presses {
            if !nextKeys.indices.contains(press.key) || nextKeys[press.key] != keys[press.key] {
                release(touch)
            }
        }
        defer { restorePressedCaps() }
        // Intermediate host widths and field changes can leave the key set
        // intact. Reuse its labels, symbol views and accessibility elements.
        if keys == nextKeys, laidOutLetterSize == content.metrics.letterSize {
            for (cap, frame) in zip(caps, frames.joined()) { cap.frame = frame }
            touchAreas = Self.touchAreas(frames: frames, rowHeight: content.metrics.rowHeight, width: bounds.width)
            refreshCaps()
            return
        }
        keys = nextKeys
        laidOutLetterSize = content.metrics.letterSize
        letterIndices.removeAll()
        for (i, key) in keys.enumerated() {
            if case .character(let value) = key.action, let c = value.first { letterIndices[c] = i }
        }
        caps.forEach { $0.removeFromSuperview() }
        caps = zip(keys, frames.flatMap { $0 }).map { key, frame in
            let cap = KeyCapView(key: key, letterSize: content.metrics.letterSize)
            cap.frame = frame
            cap.onActivate = { [weak self] in
                self?.haptics.play(.key)
                self?.perform(key)
            }
            insertSubview(cap, belowSubview: preview)
            return cap
        }
        touchAreas = Self.touchAreas(frames: frames, rowHeight: content.metrics.rowHeight, width: bounds.width)
        refreshCaps()
    }

    private func restorePressedCaps() {
        for press in presses.values {
            let cap = caps[press.key]
            cap.isPressed = true
            if press.isMovingCursor {
                caps.forEach { $0.contentAlpha = 0.25 }
            } else if press.isChoosing {
                preview.reposition(over: cap.frame, in: bounds)
            } else if case .character = keys[press.key].action {
                showPreview(for: press.key)
            }
        }
    }

    static func touchAreas(frames: [[CGRect]], rowHeight: CGFloat, width: CGFloat) -> [CGRect] {
        frames.enumerated().flatMap { row, frames in
            frames.enumerated().map { index, frame in
                let left = index == 0 ? 0 : (frames[index - 1].maxX + frame.minX) / 2
                let right = index == frames.count - 1 ? width : (frame.maxX + frames[index + 1].minX) / 2
                return CGRect(x: left, y: CGFloat(row) * rowHeight, width: right - left, height: rowHeight)
            }
        }
    }

    private func refreshCaps() {
        guard let content else { return }
        for cap in caps { cap.update(shift: content.shift, page: content.page, returnKey: content.returnKey) }
    }

    // MARK: - Touches

    private func key(at point: CGPoint) -> Int? {
        guard !touchAreas.isEmpty else { return nil }
        let clamped = CGPoint(x: min(max(point.x, 0), bounds.width - 0.5), y: min(max(point.y, 0), bounds.height - 0.5))
        return touchAreas.firstIndex { $0.contains(clamped) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let indexAtTouch = key(at: touch.location(in: self)) else { continue }
            haptics.play(.key)
            // The next finger down finishes the previous key, so fast typing keeps its order.
            for (other, press) in presses where commitsOnRelease(keys[press.key]) && !press.isMovingCursor {
                finish(other)
            }
            let point = touch.location(in: self)
            var index = indexAtTouch
            var tap: KeyboardTouch.Tap?
            if content?.page == .letters, typing.shift != .locked,
               case .character(let value) = keys[index].action, let raw = value.first {
                let frame = caps[index].frame
                let pitch = CGSize(width: frame.width + typing.metrics.keyGap, height: typing.metrics.rowHeight)
                let offset = CGPoint(x: (point.x - frame.midX) / pitch.width, y: (point.y - frame.midY) / pitch.height)
                tap = typing.touch.resolve(raw, offset: offset, pitch: pitch, time: touch.timestamp)
                if let tap, let adjusted = letterIndices[tap.letter] { index = adjusted }
            }
            UIDevice.current.playInputClick()
            var press = Press(key: index, tap: tap, origin: point)
            let key = keys[index]
            switch key.action {
            case .character, .space:
                press.timer = schedule(after: Self.holdDelay) { [weak self] in self?.hold(touch) }
            case .delete:
                press.timer = schedule(after: Self.holdDelay) { [weak self] in self?.repeatDelete(touch, count: 0) }
            default:
                break
            }
            presses[touch] = press
            caps[index].isPressed = true
            showPreview(for: index)
            if !commitsOnRelease(key) { perform(key) }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard var press = presses[touch] else { continue }
            let point = touch.location(in: self)
            if press.isMovingCursor {
                let steps = Int((point.x - press.origin.x) / Self.pointsPerCursorStep)
                typing.moveCursor(by: steps - press.movedSteps)
                press.movedSteps = steps
                presses[touch] = press
            } else if press.isChoosing {
                preview.select(at: convert(point, to: preview).x)
            } else if (press.tap == nil || hypot(point.x - press.origin.x, point.y - press.origin.y) > 6),
                      case .character = keys[press.key].action, let index = key(at: point), index != press.key,
                      case .character = keys[index].action {
                caps[press.key].isPressed = false
                caps[index].isPressed = true
                press.tap = nil
                press.key = index
                press.timer?.invalidate()
                press.timer = schedule(after: Self.holdDelay) { [weak self] in self?.hold(touch) }
                presses[touch] = press
                showPreview(for: index)
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        touches.forEach(finish)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        touches.forEach { release($0) }
        if presses.isEmpty { typing.documentChanged() }
    }

    private func commitsOnRelease(_ key: KeyboardKey) -> Bool {
        switch key.action {
        case .character, .space, .enter, .nextKeyboard: true
        case .shift, .delete, .page: false
        }
    }

    private func finish(_ touch: UITouch) {
        let choice = preview.selection
        guard let press = release(touch) else { return }
        let key = keys[press.key]
        if press.isChoosing, let choice {
            typing.type(choice)
        } else if press.isMovingCursor {
            typing.documentChanged()
        } else if commitsOnRelease(key) {
            perform(key, tap: press.tap)
        }
    }

    @discardableResult
    private func release(_ touch: UITouch) -> Press? {
        guard let press = presses.removeValue(forKey: touch) else { return nil }
        press.timer?.invalidate()
        caps[press.key].isPressed = false
        preview.isHidden = true
        if press.isMovingCursor { caps.forEach { $0.contentAlpha = 1 } }
        return press
    }

    private func perform(_ key: KeyboardKey, tap: KeyboardTouch.Tap? = nil) {
        switch key.action {
        case .character(let text): typing.type(typing.shift == .off ? text : text.uppercased(), tap: tap)
        case .shift: typing.tapShift()
        case .delete: typing.delete()
        case .page(let page): typing.show(page)
        case .nextKeyboard: onNextKeyboard()
        case .space: typing.space()
        case .enter: typing.enter()
        }
    }

    // MARK: - Holding a key

    private func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: delay, repeats: false) { _ in MainActor.assumeIsolated(action) }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func hold(_ touch: UITouch) {
        guard var press = presses[touch] else { return }
        switch keys[press.key].action {
        case .space:
            press.isMovingCursor = true
            haptics.play(.cursorMode)
            press.origin = touch.location(in: self)
            caps.forEach { $0.contentAlpha = 0.25 }
        case .character(let text):
            let choices = KeyboardLayout.alternates(for: typing.shift == .off ? text : text.uppercased())
            guard !choices.isEmpty else { return }
            press.isChoosing = true
            preview.show(choices, over: caps[press.key].frame, in: bounds)
        default:
            return
        }
        presses[touch] = press
    }

    private func repeatDelete(_ touch: UITouch, count: Int) {
        guard presses[touch] != nil else { return }
        if count < Self.repeatsBeforeWords { typing.delete() } else { typing.deleteWord() }
        let interval = count < Self.repeatsBeforeWords ? Self.repeatInterval : Self.repeatInterval * 3
        presses[touch]?.timer = schedule(after: interval) { [weak self] in self?.repeatDelete(touch, count: count + 1) }
    }

    private func showPreview(for index: Int) {
        guard content?.metrics.showsKeyPreview == true, case .character(let text) = keys[index].action else {
            preview.isHidden = true
            return
        }
        preview.show([typing.shift == .off ? text : text.uppercased()], over: caps[index].frame, in: bounds)
    }
}

// MARK: - Key

private final class KeyCapView: UIView {
    var onActivate: (() -> Void)?
    var isPressed = false { didSet { refreshColors() } }
    var contentAlpha: CGFloat = 1 {
        didSet { label.alpha = contentAlpha; icon.alpha = contentAlpha }
    }

    private let key: KeyboardKey
    private let label = UILabel()
    private let icon = UIImageView()
    private var isHighlighted = false
    private var isAccented = false

    init(key: KeyboardKey, letterSize: CGFloat) {
        self.key = key
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        layer.cornerRadius = 6
        layer.cornerCurve = .continuous
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.28
        layer.shadowRadius = 0
        layer.shadowOffset = CGSize(width: 0, height: 1)
        if case .character = key.action {
            label.font = .systemFont(ofSize: letterSize, weight: .regular)
        } else {
            label.font = .systemFont(ofSize: 16, weight: .regular)
        }
        label.textAlignment = .center
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.7
        icon.contentMode = .center
        icon.preferredSymbolConfiguration = .init(pointSize: 18, weight: .regular)
        addSubview(label)
        addSubview(icon)
        isAccessibilityElement = true
        accessibilityTraits = .keyboardKey
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.insetBy(dx: 2, dy: 0)
        icon.frame = bounds
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: layer.cornerRadius).cgPath
    }

    override func accessibilityActivate() -> Bool {
        onActivate?()
        return true
    }

    func update(shift: KeyboardShift, page: KeyboardPage, returnKey: UIReturnKeyType) {
        var symbol: String?
        var title: String?
        switch key.action {
        case .character(let text):
            title = shift == .off ? text : text.uppercased()
            accessibilityLabel = title
        case .shift:
            symbol = switch shift {
            case .off: "shift"
            case .on: "shift.fill"
            case .locked: "capslock.fill"
            }
            isHighlighted = shift != .off
            accessibilityLabel = "shift"
            accessibilityValue = switch shift {
            case .off: "off"
            case .on: "on"
            case .locked: "caps lock"
            }
        case .delete:
            symbol = "delete.left"
            accessibilityLabel = "delete"
        case .page(let page):
            if page == .emoji { symbol = "face.smiling" }
            title = switch page {
            case .emoji: nil
            case .letters: "ABC"
            case .numbers: "123"
            case .symbols: "#+="
            }
            accessibilityLabel = switch page {
            case .emoji: "Emoji"
            case .letters: "letters"
            case .numbers: "numbers"
            case .symbols: "symbols"
            }
        case .nextKeyboard:
            symbol = "globe"
            accessibilityLabel = "Next keyboard"
        case .space:
            title = "space"
            accessibilityLabel = "space"
        case .enter:
            title = Self.title(for: returnKey)
            isAccented = returnKey != .default && returnKey != .next && returnKey != .continue
            accessibilityLabel = title
        }
        label.text = title
        icon.image = symbol.flatMap { UIImage(systemName: $0) }
        refreshColors()
    }

    private func refreshColors() {
        let isLetter = switch key.action {
        case .character, .space: true
        default: false
        }
        let foreground: UIColor
        if isAccented {
            backgroundColor = isPressed ? KeyboardColors.key : UIColor(MuesliTheme.recording)
            foreground = isPressed ? KeyboardColors.text : .white
        } else if isHighlighted {
            backgroundColor = KeyboardColors.highlightedKey
            foreground = KeyboardColors.highlightedText
        } else {
            // Pressed keys swap shades, as on Apple's keyboard.
            backgroundColor = isLetter != isPressed ? KeyboardColors.key : KeyboardColors.functionKey
            foreground = KeyboardColors.text
        }
        label.textColor = foreground
        icon.tintColor = foreground
    }

    private static func title(for key: UIReturnKeyType) -> String {
        switch key {
        case .go: "go"
        case .google, .yahoo, .search: "search"
        case .join: "join"
        case .next: "next"
        case .route: "route"
        case .send: "send"
        case .done: "done"
        case .emergencyCall: "SOS"
        case .continue: "continue"
        default: "return"
        }
    }
}

enum KeyboardColors {
    static let key = adaptive(dark: 0x3A3E46, light: 0xFFFFFF)
    static let functionKey = adaptive(dark: 0x24272C, light: 0xC8CDD6)
    static let highlightedKey = adaptive(dark: 0xF1F3F6, light: 0xFFFFFF)
    static let highlightedText = UIColor.black
    static let text = adaptive(dark: 0xFFFFFF, light: 0x101114)

    private static func adaptive(dark: Int, light: Int) -> UIColor {
        UIColor(Color.adaptive(dark: dark, light: light))
    }
}

// MARK: - Bubble

/// Shows the pressed letter above the finger, or the letters a held key offers.
private final class KeyPreviewView: UIView {
    private var labels: [UILabel] = []
    private var originalChoices: [String] = []
    private var choices: [String] = []
    private var selected = 0
    private var isChoosing: Bool { choices.count > 1 }

    var selection: String? { isChoosing && !isHidden ? choices[selected] : nil }

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = KeyboardColors.key
        layer.cornerRadius = 9
        layer.cornerCurve = .continuous
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.35
        layer.shadowRadius = 5
        layer.shadowOffset = CGSize(width: 0, height: 2)
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ choices: [String], over key: CGRect, in bounds: CGRect) {
        originalChoices = choices
        self.choices = choices
        selected = 0
        labels.forEach { $0.removeFromSuperview() }
        let cell = CGSize(width: max(key.width, 32) + (choices.count > 1 ? 2 : 14), height: 50)
        let width = cell.width * CGFloat(choices.count)
        // Starts over the key and runs right, or left near the right edge.
        let runsLeft = choices.count > 1 && key.midX - cell.width / 2 + width > bounds.width
        var x = runsLeft ? key.midX + cell.width / 2 - width : key.midX - cell.width / 2
        x = min(max(x, 1), max(bounds.width - width - 1, 1))
        frame = CGRect(x: x, y: key.minY - cell.height - 4, width: width, height: cell.height)
        if runsLeft {
            self.choices.reverse()
            selected = choices.count - 1
        }
        labels = self.choices.enumerated().map { index, text in
            let label = UILabel(frame: CGRect(x: CGFloat(index) * cell.width, y: 0, width: cell.width, height: cell.height).insetBy(dx: 3, dy: 5))
            label.text = text
            label.textAlignment = .center
            label.font = .systemFont(ofSize: choices.count > 1 ? 23 : 32)
            label.layer.cornerRadius = 6
            label.clipsToBounds = true
            addSubview(label)
            return label
        }
        layer.shadowPath = UIBezierPath(roundedRect: CGRect(origin: .zero, size: frame.size), cornerRadius: layer.cornerRadius).cgPath
        refreshSelection()
        isHidden = false
    }

    func reposition(over key: CGRect, in bounds: CGRect) {
        let previous = choices[selected]
        show(originalChoices, over: key, in: bounds)
        selected = choices.firstIndex(of: previous) ?? selected
        refreshSelection()
    }

    func select(at x: CGFloat) {
        guard isChoosing else { return }
        selected = min(max(Int(x / (frame.width / CGFloat(choices.count))), 0), choices.count - 1)
        refreshSelection()
    }

    private func refreshSelection() {
        for (index, label) in labels.enumerated() {
            let isSelected = isChoosing && index == selected
            label.backgroundColor = isSelected ? UIColor(MuesliTheme.recording) : .clear
            label.textColor = isSelected ? .white : KeyboardColors.text
        }
    }
}

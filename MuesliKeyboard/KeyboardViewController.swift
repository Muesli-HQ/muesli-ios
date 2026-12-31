import SwiftUI
import UIKit

final class KeyboardViewController: UIInputViewController {
    private let chime = ChimePredictor()
    private let controller = KeyboardController()
    private let typing = KeyboardTypingController(
        engine: KeyboardSuggestionEngine(
            model: .bundled, isSpelledCorrectly: KeyboardSpelling.isCorrect, spellingGuesses: KeyboardSpelling.guesses
        )
    )
    private lazy var textTarget = KeyboardProxyTarget(viewController: self)
    private var inKeyboardDictation: InKeyboardDictationSession?
    private var hostingController: UIHostingController<KeyboardRootView>?
    private var keyboardHeightConstraint: NSLayoutConstraint?
    private var surfaceHeightConstraint: NSLayoutConstraint?
    private var isKeyboardPresented = false
    private var hasActivatedKeyboardRuntime = false
    private var vocabularyTask: Task<Void, Never>?
    private var appearanceGuard = MuesliKeyboardAppearanceGuard()

    override func viewDidLoad() {
        super.viewDidLoad()
        controller.onResultsChanged = { [weak self] in
            guard let self, self.isKeyboardPresented else { return }
            self.reloadVocabulary()
        }

        // Keep UIKit's system-created input view, but declare the keyboard's
        // settled height before its first presentation. The host temporarily
        // supplies full-screen and intermediate required heights on iOS 26;
        // this 999-priority request declares the final envelope without
        // fighting those required constraints. Keep a single live surface
        // pinned to the bottom while the host negotiates intermediate heights.
        inputView?.allowsSelfSizing = false
        inputView?.backgroundColor = .clear
        inputView?.isOpaque = false
        view.backgroundColor = .clear
        view.isOpaque = false
        updateMetrics()
        if let inputView {
            let heightConstraint = inputView.heightAnchor.constraint(
                equalToConstant: typing.metrics.totalHeight
            )
            heightConstraint.priority = UILayoutPriority(999)
            heightConstraint.isActive = true
            keyboardHeightConstraint = heightConstraint
        }

        controller.textInserter = { [weak self] text in
            self?.textDocumentProxy.insertText(text)
            self?.typing.documentChanged()
        }
        typing.target = textTarget
        typing.engine.dictionaryCompletions = KeyboardSpelling.completions
        typing.predictWords = { [weak self] context, words in
            guard let self, self.isKeyboardPresented else { return [:] }
            // Reserve Parakeet's loading budget plus Chime's cold-load allowance.
            if KeyboardParakeetEngine.shared.isPreparing,
               KeyboardParakeetEngine.availableMemory() < KeyboardSpeechModel.requiredAvailableBytes + 28 * 1_048_576 {
                self.typing.waitingForSpeech = true
                return [:]
            }
            if self.controller.showsActiveWaveform && KeyboardParakeetEngine.availableMemory() < 32 * 1_048_576 {
                await self.chime.unload()
                return [:]
            }
            return (try? await self.chime.predict(context, words: words)) ?? [:]
        }
        controller.inputModeSwitcher = { [weak self] in
            self?.advanceToNextInputMode()
        }
        controller.keyboardDismisser = { [weak self] in
            self?.dismissKeyboard()
        }
        controller.currentFullAccess = { [weak self] in self?.hasFullAccess ?? false }

        let hostingController = UIHostingController(
            rootView: KeyboardRootView(controller: controller, typing: typing)
        )
        hostingController.sizingOptions = []
        hostingController.view.backgroundColor = .clear
        hostingController.view.isOpaque = false
        self.hostingController = hostingController

        addChild(hostingController)
        view.addSubview(hostingController.view)
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        let surfaceHeight = hostingController.view.heightAnchor.constraint(equalToConstant: typing.metrics.totalHeight)
        surfaceHeightConstraint = surfaceHeight
        NSLayoutConstraint.activate([
            surfaceHeight,
            hostingController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        hostingController.didMove(toParent: self)
    }

    private func configureInlineDictation() {
        guard hasFullAccess else {
            inKeyboardDictation?.tearDown()
            controller.inKeyboardDictation = nil
            controller.keyboardRunnableModelIDs = nil
            inKeyboardDictation = nil
            KeyboardParakeetEngine.shared.unload()
            return
        }
        controller.keyboardRunnableModelIDs = { KeyboardSpeechModel.runnableModelIDs() }
        let parakeet = KeyboardParakeetEngine.shared
        parakeet.onReady = { [weak self] in
            self?.controller.refreshInKeyboardAvailability()
        }
        parakeet.onPreparationFinished = { [weak self] in
            guard let self, self.isKeyboardPresented else { return }
            self.typing.retryAfterSpeech()
        }
        parakeet.prepareIfPossible()
        controller.onTranscriptionModelChanged = {
            KeyboardParakeetEngine.shared.prepareIfPossible()
        }
        guard inKeyboardDictation == nil else { return }
        let session = InKeyboardDictationSession(model: parakeet)
        session.onReady = { [weak self] in
            self?.controller.refreshInKeyboardAvailability()
        }
        inKeyboardDictation = session
        controller.inKeyboardDictation = session
        session.attach(to: view)
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        typing.clearPredictions()
        Task { [chime] in await chime.memoryWarning() }
        guard controller.isInKeyboardCaptureActive == false else { return }
        KeyboardDiagnosticsLog.record("parakeet.memoryWarning", [
            "footprintMB": String(KeyboardParakeetEngine.footprint() / 1_048_576)
        ])
        KeyboardParakeetEngine.shared.unload()
        controller.refreshInKeyboardAvailability()
    }

    deinit {
        MainActor.assumeIsolated { inKeyboardDictation?.tearDown() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        appearanceGuard.beginAppearance()
        isKeyboardPresented = true
        hasActivatedKeyboardRuntime = false
        controller.isLaunchSettled = false
        updateMetrics()

        // The active field and typing preferences are needed for the first key.
        // Leave database reconciliation to the single observer startup after presentation.
        let access = hasFullAccess
        controller.haptics.configure(access ? KeyboardTypingPreferences.haptics() : .off)
        if !access, inKeyboardDictation != nil { configureInlineDictation() }
        typing.engine.personal = KeyboardPersonalWords()
        controller.prepareLaunchRequestIfNeeded()
        typing.begin()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        updateMetrics()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        activateKeyboardRuntimeIfNeeded()
        updateNextKeyboardKey()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        typing.documentChanged()
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        typing.hostSelectionChanged()
    }

    override func viewWillDisappear(_ animated: Bool) {
        controller.haptics.configure(.off)
        appearanceGuard.endAppearance()
        super.viewWillDisappear(animated)

        isKeyboardPresented = false
        vocabularyTask?.cancel()
        typing.engine.personal = KeyboardPersonalWords()
        typing.clearPredictions()
        Task { [chime] in await chime.unload() }
        controller.isLaunchSettled = false

        controller.stopObservingSharedState()
    }
}

private extension KeyboardViewController {
    /// Only accurate once connected to the app being typed in, so not before the keyboard appears.
    func updateNextKeyboardKey() {
        let isNeeded = needsInputModeSwitchKey
        if typing.showsNextKeyboard != isNeeded { typing.showsNextKeyboard = isNeeded }
    }

    func updateMetrics() {
        guard view.bounds.width > 0 else { return }
        let metrics = KeyboardMetrics.current(
            width: view.bounds.width, verticalSizeClass: traitCollection.verticalSizeClass
        )
        guard metrics != typing.metrics else { return }
        typing.metrics = metrics
        surfaceHeightConstraint?.constant = metrics.totalHeight
        keyboardHeightConstraint?.constant = metrics.totalHeight
    }

    /// Teaches suggestions the user's dictionary, recent dictations, contact
    /// names and text replacements. All of it is already on the device.
    func loadPersonalWords() {
        let generation = appearanceGuard.generation
        // The callback can arrive off-main, but UIKit isolates lexicon entries to the main actor.
        requestSupplementaryLexicon { @Sendable [weak self] lexicon in
            DispatchQueue.main.async {
                guard let self, self.appearanceGuard.generation == generation else { return }
                var words: Set<String> = [], replacements: [String: String] = [:]
                for entry in lexicon.entries {
                    let input = KeyboardPersonalWords.key(entry.userInput)
                    if input == KeyboardPersonalWords.key(entry.documentText) { words.insert(input) } else { replacements[input] = entry.documentText }
                }
                self.typing.engine.lexicon = words
                self.typing.engine.replacements = replacements
                self.typing.documentChanged()
            }
        }
        reloadVocabulary()
    }

    private func reloadVocabulary() {
        vocabularyTask?.cancel()
        typing.engine.personal = KeyboardPersonalWords()
        typing.documentChanged()
        guard hasFullAccess else { return }
        let generation = appearanceGuard.generation
        vocabularyTask = Task { [weak self] in
            let read = Task.detached(priority: .utility) { () -> KeyboardPersonalWords? in
                guard !Task.isCancelled else { return nil }
                let store = SharedStore()
                let results = try? store.recentResults(limit: 300)
                guard !Task.isCancelled else { return nil }
                let words = try? store.customWords()
                guard !Task.isCancelled else { return nil }
                return KeyboardPersonalWords(
                    dictations: results?.map(\.text) ?? [],
                    customWords: words?.filter(\.isEnabled).map { $0.replacement ?? $0.word } ?? []
                )
            }
            let personal = await withTaskCancellationHandler {
                await read.value
            } onCancel: {
                read.cancel()
            }
            guard let personal, !Task.isCancelled, let self, self.appearanceGuard.generation == generation, self.hasFullAccess else { return }
            self.typing.engine.personal = personal
            self.typing.documentChanged()
        }
    }

    func activateKeyboardRuntimeIfNeeded() {
        guard isKeyboardPresented, !hasActivatedKeyboardRuntime else { return }
        let generation = appearanceGuard.generation
        hasActivatedKeyboardRuntime = true

        // A layout pass can happen at the beginning of the slide-in. Wait for
        // viewDidAppear before starting SQLite, WebKit and speech model work.
        // A rapid app switch invalidates work belonging to the previous field.
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.appearanceGuard.acceptsDeferredWork(
                    from: generation,
                    isPresented: self.isKeyboardPresented,
                    hasActivatedRuntime: self.hasActivatedKeyboardRuntime
                  ) else { return }
            self.controller.startObservingSharedState(hasOpenAccess: self.hasFullAccess)
            self.loadPersonalWords()
            // Give touch handling a turn between observer setup and creating WebKit.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.appearanceGuard.acceptsDeferredWork(
                    from: generation, isPresented: self.isKeyboardPresented,
                    hasActivatedRuntime: self.hasActivatedKeyboardRuntime
                ) else { return }
                self.configureInlineDictation()
                self.controller.refreshInKeyboardAvailability()
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self,
                      self.appearanceGuard.acceptsDeferredWork(
                        from: generation,
                        isPresented: self.isKeyboardPresented,
                        hasActivatedRuntime: self.hasActivatedKeyboardRuntime
                      ) else { return }
                self.controller.isLaunchSettled = true
            }
        }
    }

}

/// Lets the keys click, if the user has keyboard clicks on.
extension UIInputView: @retroactive UIInputViewAudioFeedback {
    public var enableInputClicksWhenVisible: Bool { true }
}

@MainActor
private final class KeyboardProxyTarget: KeyboardTextTarget {
    private weak var viewController: UIInputViewController?
    private var proxy: (any UITextDocumentProxy)? { viewController?.textDocumentProxy }

    init(viewController: UIInputViewController) {
        self.viewController = viewController
    }

    var documentID: UUID? { proxy?.documentIdentifier }
    var textBeforeCursor: String { proxy?.documentContextBeforeInput ?? "" }
    var textAfterCursor: String { proxy?.documentContextAfterInput ?? "" }
    var hasSelection: Bool { proxy?.selectedText?.isEmpty == false }
    var capitalization: UITextAutocapitalizationType { proxy?.autocapitalizationType ?? .sentences }
    var autocorrection: UITextAutocorrectionType { proxy?.autocorrectionType ?? .default }
    var fieldType: UIKeyboardType { proxy?.keyboardType ?? .default }
    var returnKey: UIReturnKeyType { proxy?.returnKeyType ?? .default }
    func insert(_ text: String) { proxy?.insertText(text) }
    func deleteBackward() { proxy?.deleteBackward() }
    func moveCursor(by offset: Int) { proxy?.adjustTextPosition(byCharacterOffset: offset) }
}

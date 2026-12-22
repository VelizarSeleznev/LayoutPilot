import AppKit
import Carbon
import CoreGraphics
import Foundation
import OSLog
import os

public final class SmartInputService: @unchecked Sendable {
    public static let shared = SmartInputService()

    /// Invoked (on the tap thread) when the global Rewrite hotkey fires.
    /// Set once at launch; the handler hops to the main actor itself.
    public var onRewriteHotkey: (@Sendable () -> Void)?

    /// Invoked after an instant Globe press successfully selects a new input source.
    /// The app layer is responsible for hopping to the main actor before showing UI.
    public var onInstantGlobeSwitch: (@Sendable (InputSourceInfo) -> Void)?
    /// Learns which layout is typed where; set once before `start()`.
    public var layoutMemory: LayoutMemory?
    /// The focused field was looked up again. `requestedAt` is when the focus may have moved.
    public var onFocusedField: (@Sendable (FocusedField, _ bundleID: String, _ requestedAt: Date) -> Void)?
    public var onDictationCommand: (@Sendable (DictationCommand) -> Void)?

    private let magicEventTag: Int64 = 0x44414E495348 // "DANISH"
    /// A real key event re-posted behind a running replay; it already went through the logic.
    private let deferredRealEventTag: Int64 = 0x4445464552 // "DEFER"
    /// Longest time a replay may hold real keys behind it.
    private static let replayDeferralTimeout: TimeInterval = 0.5
    private let globeKeyCode: Int64 = 63
    private static let eventTapWatchdogInterval: TimeInterval = 5.0
    /// macOS disables a tap after roughly a second without an answer; act a little later.
    private static let stuckCallbackThresholdNanoseconds: UInt64 = 1_500_000_000
    private static let eventTapReassertMinimumInterval: TimeInterval = 10
    public static let reassertEventTapNotification = Notification.Name(
        "com.velizard.LayoutPilot.reassertEventTap"
    )
    private let logger = Logger(
        subsystem: "com.velizard.LayoutPilot",
        category: "SmartInputService"
    )
    private let instantInputSourceCycler = InstantInputSourceCycler()
    private let usInputSources = Set(["com.apple.keylayout.US", "com.apple.keylayout.ABC"])
    private let danishLanguage = "da"

    /// Godot/Summer game windows poll held keys every frame. Their non-text
    /// key-down events bypass Smart Input, while cached AX focus lets editor text
    /// fields keep snippets and RU/EN correction without blocking the tap thread.
    static let realtimeInputBundleIDs: Set<String> = [
        "org.godotengine.godot",
        "org.summerengine.editor",
    ]

    struct InputContextSnapshot: Sendable, Equatable {
        var bundleID = ""
        var processIdentifier: pid_t?
        var inputSourceID: String?
        var keyboardTextMap: KeyboardEventTextMap?
        var focusedElementKind: AXFocusedElementKind = .unknown
        var terminalPane: TerminalPaneFocus?
        /// The focused window belongs to an app whose own editor must not be rewritten
        /// (see `excludedWindowTitleMarkers`), e.g. the Regn math editor in a browser tab.
        var windowExcludesSmartInput = false

        /// The herdr pane whose agent prompt has the keyboard, if any. The pane is only trusted
        /// while its terminal is still the frontmost application.
        var agentPaneID: String? {
            guard let terminalPane,
                  terminalPane.isAgent,
                  terminalPane.hostBundleID == bundleID else {
                return nil
            }
            return terminalPane.paneID
        }
    }

    /// Ghostty consumes Cmd-V as a text paste before omp can inspect an image.
    /// Restrict the translation to an active omp pane and an image-only clipboard.
    static func shouldRouteImagePasteToOmp(
        keyCode: Int64, flags: CGEventFlags, context: InputContextSnapshot,
        containsImage: Bool, containsText: Bool
    ) -> Bool {
        let blocked: CGEventFlags = [.maskShift, .maskAlternate, .maskControl]
        return keyCode == 9 && flags.contains(.maskCommand) && flags.intersection(blocked).isEmpty
            && context.bundleID == "com.mitchellh.ghostty"
            && context.agentPaneID != nil && context.terminalPane?.agent == "omp"
            && containsImage && !containsText
    }
    
    private let excludedBundleIDs = TextSnippetPolicy.securityExcludedBundleIDs
    
    private let triggerMap: [Character: Character] = [
        ";": "æ",
        "'": "ø",
        "‘": "ø",
        "’": "ø",
        "[": "å",
        ":": "Æ",
        "\"": "Ø",
        "{": "Å",
    ]
    
    private let uppercaseTriggers = Set<Character>([":", "\"", "{"])
    
    private let commonRussianShortWords: Set<String> = [
        "а", "в", "и", "к", "о", "с", "у", "я",
        "бы", "во", "вы", "да", "до", "ее", "её", "же", "за", "из", "им", "их", "ли", "мы", "на", "не", "ни", "но", "ну", "ок", "ой", "он", "от", "по", "со", "та", "те", "то", "ту", "ты",
        "об", "уж", "ей", "ею", "ко"
    ]

    private let commonEnglishShortWords: Set<String> = [
        "a", "i",
        "am", "an", "as", "at", "be", "by", "do", "go", "he", "hi", "if", "in", "is", "it", "me", "my", "no", "of", "ok", "on", "or", "so", "to", "up", "us", "we",
        "ah", "oh"
    ]

    
    final class WordBuffer {
        var token = ""
        func append(_ text: String) {
            token += text
        }
        func reset() {
            token = ""
        }
        func removeLast() {
            if !token.isEmpty {
                token.removeLast()
            }
        }
    }
    
    final class ContextHistory {
        private var words: [String] = []
        private let maxCount = 8
        
        func append(_ word: String) {
            words.append(word)
            if words.count > maxCount {
                words.removeFirst()
            }
        }
        
        func reset() {
            words.removeAll()
        }

        func replaceLast(_ expectedWord: String, with replacement: String) {
            guard words.last == expectedWord else { return }
            words[words.count - 1] = replacement
        }

        /// Several words at once, both given as text with whitespace between the words.
        func replaceLastWords(_ expected: String, with replacement: String) {
            let old = expected.split(whereSeparator: \.isWhitespace).map(String.init)
            let new = replacement.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !old.isEmpty, old.count == new.count, Array(words.suffix(old.count)) == old else { return }
            words.replaceSubrange((words.count - old.count)..., with: new)
        }

        func replaceLast(with word: String) {
            guard !words.isEmpty else {
                append(word)
                return
            }
            words[words.count - 1] = word
        }
        
        func getWords() -> [String] {
            return words
        }
    }

    struct CommitTokenResolution {
        let token: String
        let hasCompleteFocusedWord: Bool
    }

    final class EditedWordTracker {
        private(set) var isEditingExistingWord = false
        private var hasReachableCommittedBoundary = false

        func noteCommittedBoundary(hadWord: Bool) {
            isEditingExistingWord = false
            hasReachableCommittedBoundary = hadWord
        }

        func noteBackspace(bufferWasEmpty: Bool) {
            guard !isEditingExistingWord,
                  hasReachableCommittedBoundary,
                  bufferWasEmpty else {
                return
            }
            isEditingExistingWord = true
            hasReachableCommittedBoundary = false
        }

        func noteReplacementUndo() {
            isEditingExistingWord = true
            hasReachableCommittedBoundary = false
        }

        func shouldSuppressFragmentConversion(hasCompleteFocusedWord: Bool) -> Bool {
            isEditingExistingWord && !hasCompleteFocusedWord
        }

        func reset() {
            isEditingExistingWord = false
            hasReachableCommittedBoundary = false
        }
    }
    
    private let buffer = WordBuffer()
    private let editedWordTracker = EditedWordTracker()
    let contextHistory = ContextHistory()
    private let checker = NSSpellChecker.shared
    let learningStore: SmartInputLearningStore
    private let probabilityRoll: @Sendable () -> Double
    private let cooldownWordCount: @Sendable () -> Int
    
    private let lock = NSLock()
    private var probabilisticSnippetWordsRemaining = 0
    private var probabilisticSnippetWordsSinceReplacement = 0
    private var _isEnabled = true
    private var _instantGlobeSwitchingEnabled = false
    private var globeKeyState = GlobeKeyStateMachine()
    private var dictationGestures = DictationGestureMachine(dictationEnabled: false)
    private var layoutBeforeDictationTap: String?
    private var eventRunLoop: CFRunLoop?
    private var eventTapCreatedAt: Date?
    private var eventTapGeneration = 0
    /// A recreate was requested and the tap thread has not built the new tap yet.
    private var eventTapReassertPending = false
    /// Uptime (ns) at which the current tap callback began, 0 while idle. Read by the watchdog.
    private let callbackStartedAt = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private let tapWatchdogQueue = DispatchQueue(
        label: "com.velizard.LayoutPilot.event-tap-watchdog",
        qos: .utility
    )
    private var tapWatchdogTimer: DispatchSourceTimer?
    /// Only touched on tapWatchdogQueue.
    private var tapDisabledForStuckCallback = false
    /// Text Input Sources calls can stall on IPC, so they never run on the event-tap thread.
    /// Serial, so layout switches keep their order.
    private let inputSourceQueue = DispatchQueue(
        label: "com.velizard.LayoutPilot.input-source",
        qos: .userInteractive
    )
    private var agentPrompt = AgentPromptTracker()
    
    public var isEnabled: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            return _isEnabled
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _isEnabled = newValue
        }
    }

    public var instantGlobeSwitchingEnabled: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            return _instantGlobeSwitchingEnabled
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _instantGlobeSwitchingEnabled = newValue
            globeKeyState.reset()
        }
    }

    // MARK: - Spelling Autocorrect properties
    public var onShowSuggestions: (@Sendable (SpellingSuggestionContext) -> Void)?
    public var onHideSuggestions: (@Sendable () -> Void)?

    private var _spellingAutocorrectEnabled = false
    public var spellingAutocorrectEnabled: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            return _spellingAutocorrectEnabled
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _spellingAutocorrectEnabled = newValue
        }
    }

    private var _suggestionsActive = false
    public var isSuggestionsActive: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            return _suggestionsActive
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _suggestionsActive = newValue
        }
    }

    private var _activeSuggestions: [String] = []
    private var activeSuggestions: [String] {
        get {
            lock.lock(); defer { lock.unlock() }
            return _activeSuggestions
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _activeSuggestions = newValue
        }
    }

    private var _activeSelectCallback: (@Sendable (String) -> Void)?
    private var activeSelectCallback: (@Sendable (String) -> Void)? {
        get {
            lock.lock(); defer { lock.unlock() }
            return _activeSelectCallback
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _activeSelectCallback = newValue
        }
    }

    // MARK: - Thread-safe wrappers
    func getBufferToken() -> String {
        lock.lock(); defer { lock.unlock() }
        return buffer.token
    }
    
    func appendToBuffer(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        buffer.append(text)
    }
    
    private func resetBuffer() {
        lock.lock(); defer { lock.unlock() }
        buffer.reset()
    }
    
    private func removeLastFromBuffer() {
        lock.lock(); defer { lock.unlock() }
        buffer.removeLast()
    }

    private func storeContextWord(_ word: String, replacingLast: Bool) {
        lock.lock(); defer { lock.unlock() }
        if replacingLast {
            contextHistory.replaceLast(with: word)
        } else {
            contextHistory.append(word)
        }
    }

    private func resetContextHistory() {
        lock.lock(); defer { lock.unlock() }
        contextHistory.reset()
    }

    private func getContextHistoryWords() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return contextHistory.getWords()
    }

    private func replaceLastContextWord(_ expectedWord: String, with replacement: String) {
        lock.lock(); defer { lock.unlock() }
        contextHistory.replaceLastWords(expectedWord, with: replacement)
    }

    private func getLastReplacement() -> LastReplacementInfo? {
        lock.lock(); defer { lock.unlock() }
        return _lastReplacement
    }

    private func setLastReplacement(_ info: LastReplacementInfo?) {
        lock.lock(); defer { lock.unlock() }
        _lastReplacement = info
    }

    private func deactivateLastReplacement() {
        lock.lock(); defer { lock.unlock() }
        _lastReplacement?.isActive = false
    }

    private func clearErasureWatch() {
        lock.lock(); defer { lock.unlock() }
        _erasureWatch = nil
    }

    private func noteErasureWatchTypedCharacter(bundleID: String) {
        lock.lock(); defer { lock.unlock() }
        guard var watch = _erasureWatch else { return }
        guard watch.bundleID == nil || watch.bundleID == bundleID,
              !watch.isExpired(at: Date()) else {
            _erasureWatch = nil
            return
        }
        watch.noteTypedCharacter()
        _erasureWatch = watch
    }

    private func noteErasureWatchBackspace(bundleID: String, flags: CGEventFlags) {
        lock.lock()
        guard var watch = _erasureWatch else {
            lock.unlock()
            return
        }
        // Option/Command+Backspace delete words or lines: the count is lost.
        guard watch.bundleID == nil || watch.bundleID == bundleID,
              !watch.isExpired(at: Date()),
              flags.intersection([.maskAlternate, .maskCommand, .maskControl]).isEmpty else {
            _erasureWatch = nil
            lock.unlock()
            return
        }
        let erasedNow = watch.noteBackspace(at: Date())
        _erasureWatch = watch
        let last = _lastReplacement
        lock.unlock()
        if erasedNow, let last {
            recordTraceAction(
                "replacement_erased_after_undo_window",
                bundleID: last.bundleID,
                sourceLayoutID: last.originalLayoutID,
                targetLayoutID: last.targetLayoutID,
                original: last.original,
                replacement: last.replacement,
                boundary: last.boundary,
                details: ["mode": last.mode]
            )
        }
    }

    /// Learns a rejection when the word being committed retypes the original of a
    /// conversion the user has just erased.
    private func learnRejectionIfRetyped(_ token: String, bundleID: String) {
        lock.lock()
        guard let watch = _erasureWatch else {
            lock.unlock()
            return
        }
        let matches = (watch.bundleID == nil || watch.bundleID == bundleID) &&
            !watch.isExpired(at: Date()) &&
            watch.isRetype(of: token)
        let last = _lastReplacement
        if watch.isErased || watch.isExpired(at: Date()) {
            _erasureWatch = nil
        }
        lock.unlock()
        guard matches, let last, last.original.lowercased() == watch.original.lowercased() else {
            return
        }
        recordRejectedConversionIfNeeded(last)
        SmartInputEventLog.shared.record(.init(
            kind: "replacement_rejected_by_retype",
            mode: last.mode,
            reason: "converted word was erased and the original typed again",
            bundleID: last.bundleID,
            sourceLayoutID: last.originalLayoutID,
            targetLayoutID: last.targetLayoutID,
            original: last.original,
            replacement: last.replacement,
            boundary: last.boundary,
            replacementAgeLimit: _smartBilingualUndoDelay,
            suppressionReason: "learned_user_rejection"
        ))
    }

    private func getDeferredShortTokenConversion() -> DeferredShortTokenConversion? {
        lock.lock(); defer { lock.unlock() }
        return _deferredShortTokenConversion
    }

    private func setDeferredShortTokenConversion(_ conversion: DeferredShortTokenConversion?) {
        lock.lock(); defer { lock.unlock() }
        _deferredShortTokenConversion = conversion
    }

    public func resetTransientInputState() {
        lock.lock()
        buffer.reset()
        editedWordTracker.reset()
        contextHistory.reset()
        _deferredShortTokenConversion = nil
        _lastReplacement = nil
        _erasureWatch = nil
        physicalSnippets.reset()
        _fieldProbe = nil
        _promptIsEmpty = false
        _suggestionsActive = false
        _activeSuggestions = []
        _activeSelectCallback = nil
        lock.unlock()

        recordTraceState("transient_input_state_reset")
        onHideSuggestions?()
    }

    /// Zen reports no focus change for fields inside a page, so look again after a click or Tab.
    /// The second look catches pages that move focus themselves.
    private func refreshBrowserFieldSoon() {
        let context = inputContextSnapshot()
        guard layoutMemory != nil, BrowserURLService.isBrowser(bundleID: context.bundleID) else { return }
        let requestedAt = Date()
        for delay in [0.08, 0.45] {
            focusInspectionQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.refreshFocusedElement(expectedPID: context.processIdentifier, requestedAt: requestedAt)
            }
        }
    }

    private func resetWordAfterPointerClick() {
        lock.lock()
        let hadWord = !buffer.token.isEmpty
        buffer.reset()
        editedWordTracker.reset()
        contextHistory.reset()
        _deferredShortTokenConversion = nil
        _lastReplacement?.isActive = false
        _erasureWatch = nil
        physicalSnippets.reset()
        _fieldProbe = nil
        _promptIsEmpty = false
        lock.unlock()
        if hadWord {
            recordTraceState("word_reset_after_pointer_click")
        }
    }

    private var _allowedBundleIDs = Set<String>()
    
    public var allowedBundleIDs: Set<String> {
        get {
            lock.lock(); defer { lock.unlock() }
            return _allowedBundleIDs
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _allowedBundleIDs = newValue
        }
    }


    private var _smartBilingualApplyToAll = false
    private var _danishApplyToAll = false

    /// When true, smart RU/EN autocorrection runs in every app except `excludedBundleIDs`.
    public var smartBilingualApplyToAll: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            return _smartBilingualApplyToAll
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _smartBilingualApplyToAll = newValue
        }
    }

    /// When true, smart Danish input runs in every app except `excludedBundleIDs`.
    public var danishApplyToAll: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            return _danishApplyToAll
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _danishApplyToAll = newValue
        }
    }

    private var _smartBilingualEnabled = true
    private var _smartBilingualAllowedBundleIDs = Set<String>()
    private var _smartInputLearningScope = SmartInputLearningScope.global

    public var smartBilingualEnabled: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            return _smartBilingualEnabled
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _smartBilingualEnabled = newValue
        }
    }

    public var smartBilingualAllowedBundleIDs: Set<String> {
        get {
            lock.lock(); defer { lock.unlock() }
            return _smartBilingualAllowedBundleIDs
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _smartBilingualAllowedBundleIDs = newValue
        }
    }

    public var smartInputLearningScope: SmartInputLearningScope {
        get {
            lock.lock(); defer { lock.unlock() }
            return _smartInputLearningScope
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _smartInputLearningScope = newValue
        }
    }

    private var _textSnippetsEnabled = true
    private var _textSnippetExpansionMode = TextSnippetExpansionMode.immediately
    private var _textSnippets: [TextSnippet] = []
    private var _textSnippetGroups: [TextSnippetGroup] = []
    private var _remoteSnippetIDs: Set<UUID> = []

    public var textSnippetsEnabled: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            return _textSnippetsEnabled
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _textSnippetsEnabled = newValue
        }
    }

    public var textSnippetExpansionMode: TextSnippetExpansionMode {
        get {
            lock.lock(); defer { lock.unlock() }
            return _textSnippetExpansionMode
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _textSnippetExpansionMode = newValue
        }
    }

    public var textSnippets: [TextSnippet] {
        get {
            lock.lock(); defer { lock.unlock() }
            return _textSnippets
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _textSnippets = newValue
            rebuildSnippetIndexLocked()
        }
    }

    public var textSnippetGroups: [TextSnippetGroup] {
        get {
            lock.lock(); defer { lock.unlock() }
            return _textSnippetGroups
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _textSnippetGroups = newValue
            rebuildSnippetIndexLocked()
        }
    }

    /// Lookup tables rebuilt whenever the snippet configuration changes.
    ///
    /// Every keystroke asks whether the buffered token is a snippet trigger or a prefix of one.
    /// Answering that by scanning the whole snippet list meant, per keystroke, resolving each
    /// snippet's application scope from scratch — including building a `SnippetApplicationScope`,
    /// which allocates a `Set` and sorts an array. With a real snippet library that dominated
    /// the event tap callback and showed up as input latency.
    private struct SnippetIndex {
        /// Snippets whose trigger lowercases to the key, in configuration order.
        var exactMatches: [String: [TextSnippet]] = [:]
        /// Proper prefixes of every lowercased trigger, mapped to the snippets that could still
        /// grow into them, in configuration order.
        var continuations: [String: [TextSnippet]] = [:]
        /// Triggers that may be recognized by their keys on a Russian layout.
        var physical: [TextSnippet] = []
    }

    private var snippetIndex = SnippetIndex()
    private var allowedSnippetsCacheKey: (bundleID: String, isRestricted: Bool)?
    private var allowedSnippetIDs: Set<UUID> = []

    private func rebuildSnippetIndexLocked() {
        var index = SnippetIndex()
        for snippet in _textSnippets {
            let normalized = snippet.trigger.lowercased()
            guard !normalized.isEmpty else { continue }
            index.exactMatches[normalized, default: []].append(snippet)
            if snippet.isEnabled, !snippet.requiresWordBoundary, PhysicalSnippetMatcher.isEligible(snippet.trigger) {
                index.physical.append(snippet)
            }

            var prefix = ""
            for character in normalized.dropLast() {
                prefix.append(character)
                index.continuations[prefix, default: []].append(snippet)
            }
        }
        snippetIndex = index
        allowedSnippetsCacheKey = nil
        allowedSnippetIDs = []
    }

    /// The set of snippets usable in `bundleID`, cached because the frontmost app and herdr
    /// pane change orders of magnitude less often than keys are pressed.
    private func allowedSnippetIDsLocked(for bundleID: String) -> Set<UUID> {
        let isRestricted = isSecurityExcludedLocked(bundleID)
        if let key = allowedSnippetsCacheKey, key.bundleID == bundleID, key.isRestricted == isRestricted {
            return allowedSnippetIDs
        }
        let groups = _textSnippetGroups
        allowedSnippetIDs = Set(
            _textSnippets
                .lazy
                .filter {
                    TextSnippetPolicy.allows(
                        $0,
                        in: bundleID,
                        groups: groups,
                        isRestrictedContext: isRestricted
                    )
                }
                .map(\.id)
        )
        allowedSnippetsCacheKey = (bundleID, isRestricted)
        return allowedSnippetIDs
    }

    /// Security-excluded terminals stay excluded, except for a herdr pane running a coding
    /// agent: that prompt is chat text, while a plain shell can be asked for a password.
    private func isSecurityExcluded(_ bundleID: String, in context: InputContextSnapshot) -> Bool {
        excludedBundleIDs.contains(bundleID)
            && !(context.bundleID == bundleID && context.agentPaneID != nil)
    }

    private func isSecurityExcludedLocked(_ bundleID: String) -> Bool {
        isSecurityExcluded(bundleID, in: _inputContext)
    }

    private func isSecurityExcluded(_ bundleID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return isSecurityExcludedLocked(bundleID)
    }

    private func isSnippetAllowedLocked(_ snippet: TextSnippet, bundleID: String?) -> Bool {
        guard let bundleID else { return snippet.isEnabled }
        return allowedSnippetIDsLocked(for: bundleID).contains(snippet.id)
    }

    public var remoteSnippetIDs: Set<UUID> {
        get {
            lock.lock(); defer { lock.unlock() }
            return _remoteSnippetIDs
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _remoteSnippetIDs = newValue
        }
    }

    private var _smartBilingualUndoDelay = 3.0

    public var smartBilingualUndoDelay: Double {
        get {
            lock.lock(); defer { lock.unlock() }
            return _smartBilingualUndoDelay
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _smartBilingualUndoDelay = newValue
        }
    }

    private var _cachedEnglishLayoutID: String?
    private var _cachedRussianLayoutID: String?
    private var _inputContext = InputContextSnapshot()
    private var _lastInputSourceCacheChange = Date.distantPast
    private var _lastStaleCacheReverify = Date.distantPast
    private var _pendingSyntheticKeyDowns = 0
    private var _lastSyntheticPostAt = Date.distantPast
    private var keyboardTextMaps: [String: KeyboardEventTextMap] = [:]
    /// Snippet triggers recognized by their keys on a Russian layout. Guarded by `lock`.
    private var physicalSnippets = PhysicalSnippetMatcher()
    /// Whether the field was empty when a possible trigger started; `nil` until known.
    private var _fieldProbe: (id: UUID, isEmpty: Bool?)?
    /// The last key that mattered was Return, so a chat prompt is empty.
    private var _promptIsEmpty = false
    private var _focusedFieldIsEmail = false

    private var cachedEnglishLayoutID: String? {
        get {
            lock.lock(); defer { lock.unlock() }
            return _cachedEnglishLayoutID
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _cachedEnglishLayoutID = newValue
        }
    }

    private var cachedRussianLayoutID: String? {
        get {
            lock.lock(); defer { lock.unlock() }
            return _cachedRussianLayoutID
        }
        set {
            lock.lock(); defer { lock.unlock() }
            _cachedRussianLayoutID = newValue
        }
    }

    /// Follows the text after a layout conversion after its undo window has closed: when
    /// the user deletes the converted word and types the original again, the conversion
    /// was wrong, even though no immediate Backspace undid it.
    struct ReplacementErasureTracker: Equatable {
        static let eraseWindow: TimeInterval = 30
        static let retypeWindow: TimeInterval = 30

        let replacementLength: Int
        let original: String
        let bundleID: String?
        let startedAt: Date
        private(set) var charactersAfter: Int
        private(set) var erasedCharacters = 0
        private(set) var erasedAt: Date?

        init(original: String, replacement: String, boundary: String, bundleID: String?, startedAt: Date) {
            self.original = original
            self.replacementLength = replacement.count
            self.bundleID = bundleID
            self.startedAt = startedAt
            self.charactersAfter = boundary.count
        }

        var isErased: Bool { erasedAt != nil }

        func isExpired(at now: Date) -> Bool {
            if let erasedAt {
                return now.timeIntervalSince(erasedAt) > Self.retypeWindow
            }
            return now.timeIntervalSince(startedAt) > Self.eraseWindow
        }

        mutating func noteTypedCharacter() {
            charactersAfter += 1
        }

        /// Returns true when this Backspace deleted the last character of the replacement.
        mutating func noteBackspace(at now: Date) -> Bool {
            if charactersAfter > 0 {
                charactersAfter -= 1
                return false
            }
            erasedCharacters += 1
            guard erasedAt == nil, erasedCharacters >= replacementLength else {
                return false
            }
            erasedAt = now
            return true
        }

        func isRetype(of token: String) -> Bool {
            isErased && !token.isEmpty &&
                token.lowercased() == original.lowercased()
        }
    }

    private struct LastReplacementInfo {
        let mode: String
        let reason: String
        let original: String
        let replacement: String
        var boundary: String
        var timestamp: Date
        let bundleID: String?
        let originalLayoutID: String?
        let targetLayoutID: String?
        let allowsBackspaceUndo: Bool
        var isActive: Bool
        var boundaryBackspaceConsumed: Bool
    }

    struct SnippetExpansion {
        let snippet: TextSnippet
        let original: String
        let replacement: String
        let replacingToken: String
        let boundary: String
    }

    enum ReplacementBackspaceAction: Equatable {
        case deleteNormally
        case deleteBoundary
        case undo(deleteBoundary: Bool)
    }

    enum ReplacementFollowUpAction: Equatable {
        case deactivate
        case preserveAsBoundary
    }

    struct ContextualPhraseConversion {
        let original: String
        let replacement: String
        let precedingReplacement: String
        let targetLayoutID: String?
    }

    private struct DeferredShortTokenConversion {
        let original: String
        let replacement: String
        let separator: String
        let sourceLayoutID: String
        let bundleID: String?
        let targetLayoutID: String?
        let targetLanguage: WordLanguage
    }

    private var _lastReplacement: LastReplacementInfo?
    private var _erasureWatch: ReplacementErasureTracker?
    private var _deferredShortTokenConversion: DeferredShortTokenConversion?
    
    private var eventTap: CFMachPort?
    private var isStarted = false
    private let focusInspectionQueue = DispatchQueue(
        label: "com.velizard.LayoutPilot.input-context",
        qos: .userInitiated
    )
    private var focusObserver: AXObserver?
    private var focusObserverApplication: AXUIElement?
    private var workspaceNotificationTokens: [NSObjectProtocol] = []
    private var defaultNotificationTokens: [NSObjectProtocol] = []
    private var mouseDownMonitor: Any?
    private var distributedNotificationTokens: [NSObjectProtocol] = []
    
    public init() {
        self.learningStore = .shared
        self.probabilityRoll = { Double.random(in: 0..<1) }
        self.cooldownWordCount = { Int.random(in: 15...25) }
    }

    init(
        learningStore: SmartInputLearningStore,
        probabilityRoll: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
        cooldownWordCount: @escaping @Sendable () -> Int = { Int.random(in: 15...25) }
    ) {
        self.learningStore = learningStore
        self.probabilityRoll = probabilityRoll
        self.cooldownWordCount = cooldownWordCount
    }
    
    public func start() {
        guard !isStarted else { return }
        isStarted = true
        recordTraceState("smart_input_service_start")
        
        requestAccessibilityPermissionIfNeeded()
        cacheLayouts()
        learningStore.bootstrapFromEventLogIfNeeded()

        // A click moves the caret or focuses another field without a key press, so the word
        // being typed no longer continues. Without this, in Zen (whose web fields expose no AX
        // focus change) the last word of the previous field was glued to the next one:
        // "name" + "l'ven" matched no Danish word. A global monitor is passive and never sees
        // clicks on LayoutPilot's own windows, so its suggestion list keeps working.
        mouseDownMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            self?.layoutMemory?.resume()
            self?.resetWordAfterPointerClick()
            self?.refreshBrowserFieldSoon()
        }

        defaultNotificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: NSTextInputContext.keyboardSelectionDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.performLayoutCaching()
            }
        )
        distributedNotificationTokens.append(
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(
                    rawValue: kTISNotifySelectedKeyboardInputSourceChanged as String
                ),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.refreshCurrentInputSource()
            }
        )
        distributedNotificationTokens.append(
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(
                    rawValue: kTISNotifyEnabledKeyboardInputSourcesChanged as String
                ),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.performLayoutCaching()
            }
        )
        workspaceNotificationTokens.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication
                self?.refreshApplicationContext(
                    application ?? NSWorkspace.shared.frontmostApplication
                )
            }
        )
        if Thread.isMainThread {
            refreshApplicationContext(NSWorkspace.shared.frontmostApplication)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.refreshApplicationContext(NSWorkspace.shared.frontmostApplication)
            }
        }
        
        workspaceNotificationTokens.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication
                // Claude installs its own Option double-tap listener at launch; recreate the
                // tap once so it sits in front of it. The tap created below already sits in
                // front of listeners that exist now, so there is no reassert at startup.
                if application?.bundleIdentifier == "com.anthropic.claudefordesktop" {
                    self?.reassertEventTap(reason: "claude_launched")
                }
            }
        )

        // Lets a local script exercise the recreate path (see docs/RUNBOOK.md). Coalesced like
        // every other reassert, so it cannot multiply taps.
        distributedNotificationTokens.append(
            DistributedNotificationCenter.default().addObserver(
                forName: Self.reassertEventTapNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.reassertEventTap(reason: "distributed_notification")
            }
        )

        startEventTapWatchdog()
        Thread.detachNewThread { [weak self] in
            self?.runEventLoop()
        }
    }

    private func cacheLayouts() {
        if Thread.isMainThread {
            self.performLayoutCaching()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.performLayoutCaching()
            }
        }
    }

    private func performLayoutCaching() {
        let sources = instantInputSourceCycler.refreshSources()
        let textMaps = Dictionary(uniqueKeysWithValues: sources.compactMap { source in
            KeyboardEventTextMap.load(sourceID: source.sourceID).map { (source.sourceID, $0) }
        })
        
        let english = sources.first { source in
            let id = source.sourceID.lowercased()
            return (id.contains(".us") || id.contains(".abc") || source.languageTag?.hasPrefix("en") == true) &&
                   !id.contains("characterpalette") && !id.contains("ink")
        }?.sourceID ?? "com.apple.keylayout.US"
        
        let russian = sources.first { source in
            let id = source.sourceID.lowercased()
            return (id.contains("russian") || source.languageTag?.hasPrefix("ru") == true) &&
                   !id.contains("characterpalette") && !id.contains("ink")
        }?.sourceID ?? "com.apple.keylayout.RussianWin"
        
        let currentSourceID = currentInputSourceIDOnMainThread()
        let textMap = currentSourceID.flatMap { KeyboardEventTextMap.load(sourceID: $0) }
        let previous = inputContextSnapshot()
        lock.lock()
        keyboardTextMaps = textMaps
        _cachedEnglishLayoutID = english
        _cachedRussianLayoutID = russian
        _inputContext.inputSourceID = currentSourceID
        _inputContext.keyboardTextMap = textMap
        _lastInputSourceCacheChange = Date()
        lock.unlock()
        recordTraceState(
            "layout_cache_refresh",
            details: [
                "previousSource": previous.inputSourceID ?? "nil",
                "currentSource": currentSourceID ?? "nil",
                "englishSource": english,
                "russianSource": russian,
            ]
        )
    }

    private func refreshCurrentInputSource() {
        precondition(Thread.isMainThread)
        let currentSourceID = currentInputSourceIDOnMainThread()
        let textMap = currentSourceID.flatMap { KeyboardEventTextMap.load(sourceID: $0) }
        let previousSourceID = inputContextSnapshot().inputSourceID
        lock.lock()
        _inputContext.inputSourceID = currentSourceID
        _inputContext.keyboardTextMap = textMap
        _lastInputSourceCacheChange = Date()
        lock.unlock()
        recordTraceState(
            "selected_input_source_notification",
            details: [
                "previousSource": previousSourceID ?? "nil",
                "currentSource": currentSourceID ?? "nil",
            ]
        )
        // TIS can report a stale source right after a programmatic switch. Read it
        // once more after the switch settles so a late value does not stick.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.reverifyCurrentInputSource()
        }
    }

    private func reverifyCurrentInputSource() {
        precondition(Thread.isMainThread)
        guard let currentSourceID = currentInputSourceIDOnMainThread(),
              currentSourceID != inputContextSnapshot().inputSourceID else {
            return
        }
        updateCachedInputSourceID(currentSourceID, reason: "layout_cache_reverified")
    }

    private func requestStaleCacheReverify() {
        lock.lock()
        let now = Date()
        guard now.timeIntervalSince(_lastStaleCacheReverify) > 1 else {
            lock.unlock()
            return
        }
        _lastStaleCacheReverify = now
        lock.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.reverifyCurrentInputSource()
        }
    }

    private func noteSyntheticKeyDownPosted() {
        lock.lock()
        _pendingSyntheticKeyDowns += 1
        _lastSyntheticPostAt = Date()
        lock.unlock()
    }

    private func noteSyntheticKeyDownDelivered() {
        lock.lock()
        _pendingSyntheticKeyDowns = max(0, _pendingSyntheticKeyDowns - 1)
        lock.unlock()
    }

    private func isReplayInFlight() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard _pendingSyntheticKeyDowns > 0 else { return false }
        if Date().timeIntervalSince(_lastSyntheticPostAt) > Self.replayDeferralTimeout {
            _pendingSyntheticKeyDowns = 0
            return false
        }
        return true
    }

    /// A word replay posts backspaces and text into the same queue as the keyboard.
    /// A real key typed meanwhile would land between them (a space eaten by a
    /// backspace, a letter left behind), so re-post it behind the replay.
    fileprivate func deferBehindReplayIfNeeded(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        let tag = event.getIntegerValueField(.eventSourceUserData)
        guard tag != magicEventTag, tag != deferredRealEventTag,
              isReplayInFlight(),
              let copy = event.copy() else {
            return Unmanaged.passUnretained(event)
        }
        copy.setIntegerValueField(.eventSourceUserData, value: deferredRealEventTag)
        copy.post(tap: .cghidEventTap)
        return nil
    }

    private func secondsSinceInputSourceCacheChange() -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(_lastInputSourceCacheChange)
    }

    enum LetterScript: Equatable { case latin, cyrillic }

    /// Hardware keys are translated through the cached layout because raw Unicode
    /// can lag right after a confirmed switch. Once the cache has been stable for a
    /// while, a letter whose raw script disagrees with the mapped one means the cache
    /// itself is stale, so the raw text wins.
    static func staleLayoutCacheScript(
        rawText: String?,
        mappedText: String?,
        secondsSinceCacheChange: TimeInterval
    ) -> LetterScript? {
        guard secondsSinceCacheChange > 0.5,
              let rawText, let mappedText,
              rawText.count == 1, mappedText.count == 1,
              let rawScript = letterScript(rawText),
              let mappedScript = letterScript(mappedText),
              rawScript != mappedScript else {
            return nil
        }
        return rawScript
    }

    private static func letterScript(_ text: String) -> LetterScript? {
        guard let scalar = text.unicodeScalars.first, text.unicodeScalars.count == 1 else { return nil }
        if (0x0400...0x04FF).contains(scalar.value) { return .cyrillic }
        if scalar.isASCII, CharacterSet.letters.contains(scalar) { return .latin }
        return nil
    }

    private func inputContextSnapshot() -> InputContextSnapshot {
        lock.lock(); defer { lock.unlock() }
        return _inputContext
    }

    private func refreshApplicationContext(_ application: NSRunningApplication?) {
        precondition(Thread.isMainThread)
        let bundleID = application?.bundleIdentifier ?? ""
        let processIdentifier = application?.processIdentifier
        let previous = inputContextSnapshot()

        lock.lock()
        _inputContext.bundleID = bundleID
        _inputContext.processIdentifier = processIdentifier
        _inputContext.focusedElementKind = .unknown
        _inputContext.windowExcludesSmartInput = false
        lock.unlock()
        if previous.bundleID != bundleID || previous.processIdentifier != processIdentifier {
            resetTransientInputState()
        }
        recordTraceState(
            "frontmost_application_changed",
            details: [
                "previousBundleID": previous.bundleID,
                "currentBundleID": bundleID,
                "previousPID": previous.processIdentifier.map(String.init) ?? "nil",
                "currentPID": processIdentifier.map(String.init) ?? "nil",
            ]
        )

        installFocusObserver(for: application)
        scheduleFocusedElementRefresh(expectedPID: processIdentifier)
    }

    /// Another part of LayoutPilot selected `sourceID`. The system notification does not
    /// reach the process that made the switch, so the cached layout would otherwise go stale.
    public func inputSourceActivatedByAutomation(_ sourceID: String) {
        updateCachedInputSourceID(sourceID, reason: "automation_layout_activated")
    }

    /// The herdr pane that owns the keyboard changed, or its agent started or exited.
    public func updateTerminalPaneFocus(_ focus: TerminalPaneFocus?) {
        precondition(Thread.isMainThread)
        lock.lock()
        let previous = _inputContext.terminalPane
        _inputContext.terminalPane = focus
        if previous?.paneID != focus?.paneID {
            agentPrompt.focusChanged()
        }
        // An agent that just started in the focused pane shows an empty prompt.
        if let focus, focus.isAgent, let previous, previous.paneID == focus.paneID, !previous.isAgent {
            agentPrompt.markEmpty(paneID: focus.paneID)
        }
        lock.unlock()

        guard previous != focus else { return }
        resetTransientInputState()
        recordTraceState(
            "terminal_pane_changed",
            details: [
                "previousPane": previous?.paneID ?? "nil",
                "previousAgent": previous?.agent ?? "nil",
                "currentPane": focus?.paneID ?? "nil",
                "currentAgent": focus?.agent ?? "nil",
                "hostBundleID": focus?.hostBundleID ?? "nil",
            ]
        )
    }

    private func installFocusObserver(for application: NSRunningApplication?) {
        precondition(Thread.isMainThread)
        if let focusObserver {
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(focusObserver),
                .commonModes
            )
        }
        focusObserver = nil
        focusObserverApplication = nil

        guard let application else { return }
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let service = Unmanaged<SmartInputService>
                .fromOpaque(refcon)
                .takeUnretainedValue()
            let expectedPID = service.inputContextSnapshot().processIdentifier
            service.invalidateFocusedElement(expectedPID: expectedPID)
            service.scheduleFocusedElementRefresh(expectedPID: expectedPID)
        }
        var observer: AXObserver?
        guard AXObserverCreate(application.processIdentifier, callback, &observer) == .success,
              let observer else {
            return
        }

        let appElement = AXUIElementCreateApplication(application.processIdentifier)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let focusResult = AXObserverAddNotification(
            observer,
            appElement,
            kAXFocusedUIElementChangedNotification as CFString,
            refcon
        )
        let windowResult = AXObserverAddNotification(
            observer,
            appElement,
            kAXFocusedWindowChangedNotification as CFString,
            refcon
        )
        // A browser tab switch (Ctrl+Tab) moves no AX focus, but the window title follows the tab.
        _ = AXObserverAddNotification(
            observer,
            appElement,
            kAXTitleChangedNotification as CFString,
            refcon
        )
        guard focusResult == .success || windowResult == .success else { return }

        focusObserver = observer
        focusObserverApplication = appElement
        CFRunLoopAddSource(
            CFRunLoopGetMain(),
            AXObserverGetRunLoopSource(observer),
            .commonModes
        )
    }

    private func invalidateFocusedElement(expectedPID: pid_t?) {
        guard let expectedPID else { return }
        lock.lock()
        if _inputContext.processIdentifier == expectedPID {
            _inputContext.focusedElementKind = .unknown
        }
        lock.unlock()
    }

    private func scheduleFocusedElementRefresh(expectedPID: pid_t?) {
        guard let expectedPID else { return }
        let requestedAt = Date()
        focusInspectionQueue.async { [weak self] in
            self?.refreshFocusedElement(expectedPID: expectedPID, requestedAt: requestedAt)
        }
    }

    /// The Firefox or Zen process already asked to show its pages. Used on focusInspectionQueue only.
    private var geckoAnnouncedPID: pid_t?

    /// Runs on focusInspectionQueue.
    private func refreshFocusedElement(expectedPID: pid_t?, requestedAt: Date) {
        guard let expectedPID, inputContextSnapshot().processIdentifier == expectedPID else { return }
        let bundleID = inputContextSnapshot().bundleID
        let isBrowser = BrowserURLService.isBrowser(bundleID: bundleID)
        let field = AXFocusInspector.focusedField(expectedPID: expectedPID, includesPage: isBrowser)
        if isBrowser, field.role != nil, field.pageURL == nil, BrowserURLService.isGecko(bundleID: bundleID),
           geckoAnnouncedPID != expectedPID {
            geckoAnnouncedPID = expectedPID
            AXFocusInspector.announceToGecko(pid: expectedPID)
            for delay in [0.3, 1.0] {
                focusInspectionQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.refreshFocusedElement(expectedPID: expectedPID, requestedAt: requestedAt)
                }
            }
        }
        let kind = field.kind
        let excluded = Self.isExcludedWindowTitle(Self.focusedWindowTitle(pid: expectedPID))
        self.lock.lock()
        var entered = false
        if self._inputContext.processIdentifier == expectedPID {
            entered = excluded && !self._inputContext.windowExcludesSmartInput
            self._inputContext.focusedElementKind = kind
            self._inputContext.windowExcludesSmartInput = excluded
            self._focusedFieldIsEmail = LayoutContextResolver.isEmailField(field)
        }
        self.lock.unlock()
        // Regn is typed in Latin letters: switch to English once on entering its window,
        // and leave a layout the user picks while inside it alone.
        if entered {
            self.activatePreferredUSInputSource()
            self.recordTraceState("excluded_window_entered", details: ["expectedPID": String(expectedPID)])
        }
        if isBrowser, !excluded {
            self.onFocusedField?(field, bundleID, requestedAt)
        }
        self.recordTraceState(
            "focused_element_classified",
            details: [
                "expectedPID": String(expectedPID),
                "focusKind": self.traceFocusKindName(kind),
            ]
        )
    }
    
    // MARK: - Event tap lifecycle
    //
    // The process owns at most one keyboard tap at a time. When macOS disables it
    // (.tapDisabledByTimeout / .tapDisabledByUserInput) it is re-enabled in place. It is only
    // recreated deliberately (Claude launched, or the Mach port died), and the old tap is always
    // disabled, removed from the run loop and invalidated first. Until 2026-09-30 a recreate only
    // removed the run-loop source: WindowServer kept every old, unserviced tap in the keyboard
    // chain and waited on each of them per keystroke until the whole keyboard stopped responding.

    private func runEventLoop() {
        guard let runLoop = CFRunLoopGetCurrent() else {
            logger.error("Failed to get smart input event tap run loop")
            return
        }
        lock.lock()
        eventRunLoop = runLoop
        lock.unlock()

        while isStarted {
            if !AXIsProcessTrusted() {
                Thread.sleep(forTimeInterval: 5)
                continue
            }

            let callback: CGEventTapCallBack = { _, type, event, refcon in
                guard let refcon else {
                    return Unmanaged.passUnretained(event)
                }
                let service = Unmanaged<SmartInputService>.fromOpaque(refcon).takeUnretainedValue()
                service.eventTapCallbackStarted()
                defer { service.eventTapCallbackFinished() }
                if type == .keyUp {
                    return service.deferBehindReplayIfNeeded(event)
                }
                guard let result = service.handleEvent(type: type, event: event) else {
                    return nil
                }
                if type == .keyDown {
                    return service.deferBehindReplayIfNeeded(result.takeUnretainedValue())
                }
                return result
            }

            let selfOpaque = Unmanaged.passUnretained(self).toOpaque()

            let eventMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
                | CGEventMask(1 << CGEventType.keyUp.rawValue)
                | CGEventMask(1 << CGEventType.flagsChanged.rawValue)
            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: eventMask,
                callback: callback,
                userInfo: selfOpaque
            ) else {
                logger.error("Failed to create smart input event tap")
                Thread.sleep(forTimeInterval: 5)
                continue
            }
            guard let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
                logger.error("Failed to create smart input event tap run loop source")
                CGEvent.tapEnable(tap: tap, enable: false)
                CFMachPortInvalidate(tap)
                Thread.sleep(forTimeInterval: 5)
                continue
            }

            CFRunLoopAddSource(runLoop, runLoopSource, .commonModes)
            lock.lock()
            eventTap = tap
            eventTapCreatedAt = Date()
            eventTapGeneration += 1
            eventTapReassertPending = false
            let generation = eventTapGeneration
            lock.unlock()

            CGEvent.tapEnable(tap: tap, enable: true)
            logger.info("Smart input event tap started (generation \(generation, privacy: .public))")
            recordTraceState("event_tap_started", details: ["generation": String(generation)])

            CFRunLoopRun()

            tearDownEventTap(tap, runLoopSource: runLoopSource, runLoop: runLoop)
        }
    }

    /// Removes `tap` from WindowServer's event chain for good. Removing only the run-loop source
    /// leaves an enabled tap that nobody services, and every keystroke waits for it to time out.
    private func tearDownEventTap(_ tap: CFMachPort, runLoopSource: CFRunLoopSource, runLoop: CFRunLoop) {
        CGEvent.tapEnable(tap: tap, enable: false)
        CFRunLoopRemoveSource(runLoop, runLoopSource, .commonModes)
        CFRunLoopSourceInvalidate(runLoopSource)
        CFMachPortInvalidate(tap)
        lock.lock()
        if eventTap === tap {
            eventTap = nil
        }
        lock.unlock()
        recordTraceState("event_tap_torn_down")
    }

    private func currentEventTap() -> CFMachPort? {
        lock.lock(); defer { lock.unlock() }
        return eventTap
    }

    private func eventTapCallbackStarted() {
        let now = DispatchTime.now().uptimeNanoseconds
        callbackStartedAt.withLock { $0 = now }
    }

    private func eventTapCallbackFinished() {
        callbackStartedAt.withLock { $0 = 0 }
    }

    /// Recreates the tap so it sits at the head of the chain again (in front of listeners that
    /// were installed after it). Coalesced: a burst of requests produces at most one recreate.
    public func reassertEventTap(reason: String = "requested") {
        lock.lock()
        let loop = eventRunLoop
        let hasTap = eventTap != nil
        let age = eventTapCreatedAt.map { Date().timeIntervalSince($0) } ?? .infinity
        let alreadyPending = eventTapReassertPending
        let shouldReassert = loop != nil && hasTap && !alreadyPending
            && age >= Self.eventTapReassertMinimumInterval
        if shouldReassert {
            eventTapReassertPending = true
        }
        lock.unlock()
        guard let loop, hasTap else { return }
        guard shouldReassert else {
            recordTraceState(
                "event_tap_reassert_skipped",
                details: [
                    "reason": reason,
                    "tapAgeSeconds": String(format: "%.1f", age),
                    "pending": String(alreadyPending),
                ]
            )
            return
        }
        recordTraceState("event_tap_reassert", details: ["reason": reason])
        CFRunLoopStop(loop)
    }

    private func startEventTapWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: tapWatchdogQueue)
        timer.schedule(
            deadline: .now() + Self.eventTapWatchdogInterval,
            repeating: Self.eventTapWatchdogInterval,
            leeway: .milliseconds(Int(Self.eventTapWatchdogInterval * 500))
        )
        timer.setEventHandler { [weak self] in
            self?.checkEventTapHealth()
        }
        tapWatchdogTimer = timer
        timer.resume()
    }

    /// Runs off the tap thread, so it still works when the tap callback is stuck.
    private func checkEventTapHealth() {
        guard isStarted else { return }
        let tap = currentEventTap()

        // 1. A callback that does not return holds every keystroke in the system. Take the tap out
        //    of the chain until the callback finishes, then put it back.
        let startedAt = callbackStartedAt.withLock { $0 }
        let now = DispatchTime.now().uptimeNanoseconds
        if let tap, startedAt != 0, now > startedAt,
           now - startedAt > Self.stuckCallbackThresholdNanoseconds {
            if !tapDisabledForStuckCallback {
                tapDisabledForStuckCallback = true
                CGEvent.tapEnable(tap: tap, enable: false)
                let stuckMs = (now - startedAt) / 1_000_000
                logger.error("Smart input event tap callback stuck for \(stuckMs, privacy: .public) ms; tap disabled so the keyboard keeps working")
                recordTraceState("event_tap_callback_stuck_disabled", details: ["stuckMilliseconds": String(stuckMs)])
            }
            return
        }
        if tapDisabledForStuckCallback {
            tapDisabledForStuckCallback = false
            if let tap, CFMachPortIsValid(tap) {
                CGEvent.tapEnable(tap: tap, enable: true)
                logger.warning("Smart input event tap callback recovered; tap re-enabled")
                recordTraceState("event_tap_callback_recovered_reenable")
            }
        }

        // 2. A dead Mach port cannot be re-enabled: let the tap thread tear it down and recreate.
        if let tap, !CFMachPortIsValid(tap) {
            resetGlobeKeyState()
            logger.error("Smart input event tap became invalid; recreating")
            recordTraceState("event_tap_invalid_recreate")
            lock.lock()
            let loop = eventRunLoop
            lock.unlock()
            if let loop { CFRunLoopStop(loop) }
            return
        }

        // 3. Disabled without a callback telling us.
        if let tap, !CGEvent.tapIsEnabled(tap: tap) {
            resetGlobeKeyState()
            logger.warning("Smart input event tap was disabled without callback; re-enabling")
            recordTraceState("event_tap_silently_disabled_reenable")
            CGEvent.tapEnable(tap: tap, enable: true)
        }

        // 4. Count what WindowServer actually holds for this process: never more than one tap.
        let owned = Self.eventTapsOwnedByCurrentProcess()
        let expected = tap == nil ? 0 : 1
        if owned.count != expected {
            let enabled = owned.filter(\.enabled).count
            let worstLatency = owned.map(\.avgUsecLatency).max() ?? 0
            logger.error("Smart input event tap anomaly: process owns \(owned.count, privacy: .public) taps (\(enabled, privacy: .public) enabled), expected \(expected, privacy: .public)")
            recordTraceState(
                "event_tap_count_anomaly",
                details: [
                    "owned": String(owned.count),
                    "enabled": String(enabled),
                    "expected": String(expected),
                    "worstAvgLatencyMicroseconds": String(Int(worstLatency)),
                ]
            )
        }
    }

    static func eventTapsOwnedByCurrentProcess() -> [CGEventTapInformation] {
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return [] }
        var taps = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count))
        guard CGGetEventTapList(count, &taps, &count) == .success else { return [] }
        let pid = getpid()
        return taps.prefix(Int(count)).filter { $0.tappingProcess == pid }
    }

    /// Test hook: the number of taps this process holds, per WindowServer.
    public var ownedEventTapCount: Int {
        Self.eventTapsOwnedByCurrentProcess().count
    }

    private func requestAccessibilityPermissionIfNeeded() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }
    
    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let traceStarted = DispatchTime.now().uptimeNanoseconds
        let traceSequence = SmartInputTraceLog.shared.nextSequence()
        let traceContext = inputContextSnapshot()
        let traceKeyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let traceRawText = type == .keyDown ? eventText(event) : nil
        let traceCapturesText = shouldCaptureTraceText(in: traceContext)
        let traceCapturesKeyIdentity = shouldCaptureTraceKeyIdentity(in: traceContext)
        let traceLastReplacement = getLastReplacement().flatMap { replacement in
            replacement.bundleID == nil || replacement.bundleID == traceContext.bundleID
                ? replacement
                : nil
        }
        var traceDecision = "pass_through"
        var traceDisposition = "passed"

        SmartInputTraceLog.shared.record(.init(
            sequence: traceSequence,
            phase: "event_received",
            eventType: traceEventTypeName(type),
            keyCode: traceCapturesKeyIdentity ? traceKeyCode : nil,
            text: traceCapturesText ? traceRawText : nil,
            textRedacted: traceRawText == nil ? nil : !traceCapturesText,
            flagsRaw: event.flags.rawValue,
            flags: traceFlagNames(event.flags),
            isAutoRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
            isSynthetic: event.getIntegerValueField(.eventSourceUserData) == magicEventTag,
            sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID),
            bundleID: traceContext.bundleID,
            processIdentifier: traceContext.processIdentifier,
            cachedSourceLayoutID: traceContext.inputSourceID,
            observedSourceLayoutID: traceRawText.flatMap {
                resolvedSourceLayoutID(for: $0, fallback: traceContext.inputSourceID)
            },
            focusedElementKind: traceFocusKindName(traceContext.focusedElementKind),
            bufferBefore: traceCapturesText ? getBufferToken() : nil,
            lastReplacementMode: traceLastReplacement?.mode,
            lastReplacementOriginal: traceCapturesText ? traceLastReplacement?.original : nil,
            lastReplacementText: traceCapturesText ? traceLastReplacement?.replacement : nil,
            lastReplacementBoundary: traceCapturesText ? traceLastReplacement?.boundary : nil,
            details: [
                "smartDanishEnabled": String(isEnabled),
                "smartBilingualEnabled": String(smartBilingualEnabled),
                "snippetsEnabled": String(textSnippetsEnabled),
            ]
        ))

        defer {
            let elapsed = DispatchTime.now().uptimeNanoseconds - traceStarted
            SmartInputTraceLog.shared.record(.init(
                sequence: traceSequence,
                phase: "callback_complete",
                eventType: traceEventTypeName(type),
                decision: traceDecision,
                disposition: traceDisposition,
                keyCode: traceCapturesKeyIdentity ? traceKeyCode : nil,
                bundleID: traceContext.bundleID,
                processIdentifier: traceContext.processIdentifier,
                cachedSourceLayoutID: traceContext.inputSourceID,
                focusedElementKind: traceFocusKindName(traceContext.focusedElementKind),
                bufferAfter: traceCapturesText ? getBufferToken() : nil,
                latencyMicroseconds: Double(elapsed) / 1_000
            ))
        }

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            traceDecision = type == .tapDisabledByTimeout
                ? "recover_tap_disabled_by_timeout"
                : "recover_tap_disabled_by_user_input"
            resetGlobeKeyState()
            recoverEventTapAfterDisable(reason: type == .tapDisabledByTimeout ? "timeout" : "user_input")
            return Unmanaged.passUnretained(event)
        }

        if type == .flagsChanged {
            traceDecision = "handle_flags_changed"
            traceDisposition = "delegated"
            return handleGlobeFlagsChanged(event)
        }
        
        guard type == .keyDown else {
            traceDecision = "ignore_non_key_event"
            return Unmanaged.passUnretained(event)
        }
        
        if event.getIntegerValueField(.eventSourceUserData) == deferredRealEventTag {
            traceDecision = "pass_deferred_real_event"
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == magicEventTag {
            traceDecision = "pass_synthetic_layoutpilot_event"
            noteSyntheticKeyDownDelivered()
            // A replacement changes the prompt's length by an amount the tracker does not follow.
            if let paneID = traceContext.agentPaneID {
                lock.lock()
                agentPrompt.markUnknown(paneID: paneID)
                lock.unlock()
            }
            return Unmanaged.passUnretained(event)
        }
        lock.lock()
        dictationGestures.foreignKey()
        lock.unlock()

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        let inputContext = inputContextSnapshot()
        let activeBundleID = inputContext.bundleID

        if keyCode == 9, flags.contains(.maskCommand), inputContext.agentPaneID != nil,
           inputContext.terminalPane?.agent == "omp", activeBundleID == "com.mitchellh.ghostty" {
            let pasteboard = NSPasteboard.general
            let image = pasteboard.availableType(from: [.png, .tiff]) != nil
            let text = pasteboard.availableType(from: [.string]) != nil
            if Self.shouldRouteImagePasteToOmp(
                keyCode: keyCode, flags: flags, context: inputContext,
                containsImage: image, containsText: text
            ) {
                traceDecision = "route_omp_clipboard_image"
                traceDisposition = "consumed"
                routeImagePasteToOmp(context: inputContext)
                return nil
            }
        }

        if shouldForceUSForSpotlight(keyCode: keyCode, flags: flags) {
            traceDecision = "force_us_for_spotlight"
            layoutMemory?.pause()
            activatePreferredUSInputSource()
            resetBuffer()
            resetContextHistory()
            editedWordTracker.reset()
            setDeferredShortTokenConversion(nil)
            deactivateLastReplacement()
            if isSuggestionsActive {
                isSuggestionsActive = false
                onHideSuggestions?()
            }
            return Unmanaged.passUnretained(event)
        }

        if [36, 53, 76].contains(keyCode) {
            // Return and Escape close Spotlight.
            layoutMemory?.resume()
        }

        if shouldForceUSForBrowserNewTab(keyCode: keyCode, flags: flags, bundleID: activeBundleID) {
            traceDecision = "force_us_for_browser_new_tab"
            activatePreferredUSInputSource()
            resetBuffer()
            resetContextHistory()
            editedWordTracker.reset()
            setDeferredShortTokenConversion(nil)
            deactivateLastReplacement()
            if isSuggestionsActive {
                isSuggestionsActive = false
                onHideSuggestions?()
            }
            return Unmanaged.passUnretained(event)
        }

        // Global Rewrite hotkey: Option+Shift+R (swallowed, handled in app layer).
        if keyCode == 15 {
            if flags.contains(.maskAlternate), flags.contains(.maskShift),
               !flags.contains(.maskCommand), !flags.contains(.maskControl),
               let handler = onRewriteHotkey {
                traceDecision = "consume_rewrite_hotkey"
                traceDisposition = "consumed"
                handler()
                return nil
            }
        }

        if inputContext.windowExcludesSmartInput {
            traceDecision = "bypass_excluded_window"
            resetBuffer()
            resetContextHistory()
            editedWordTracker.reset()
            setDeferredShortTokenConversion(nil)
            deactivateLastReplacement()
            return Unmanaged.passUnretained(event)
        }

        if Self.shouldBypassSmartInput(
            for: activeBundleID,
            focusedElementKind: inputContext.focusedElementKind
        ) {
            traceDecision = "bypass_secure_or_realtime_context"
            resetBuffer()
            resetContextHistory()
            editedWordTracker.reset()
            setDeferredShortTokenConversion(nil)
            deactivateLastReplacement()
            return Unmanaged.passUnretained(event)
        }

        if let paneID = inputContext.agentPaneID {
            let key = AgentPromptTracker.classify(keyCode: keyCode, flags: flags, text: traceRawText)
            lock.lock()
            let action = agentPrompt.handle(
                key,
                keyCode: keyCode,
                flags: flags,
                paneID: paneID,
                sourceID: inputContext.inputSourceID,
                usSourceIDs: usInputSources
            )
            lock.unlock()
            switch action {
            case .none:
                break
            case .insertSlash:
                traceDecision = "agent_prompt_slash_command"
                traceDisposition = "modified"
                var slash = Array("/".utf16)
                event.keyboardSetUnicodeString(stringLength: slash.count, unicodeString: &slash)
                activatePreferredUSInputSource()
                resetBuffer()
                resetContextHistory()
                editedWordTracker.reset()
                setDeferredShortTokenConversion(nil)
                deactivateLastReplacement()
                return Unmanaged.passUnretained(event)
            case .restoreLayout(let sourceID):
                // The command word is not prose: nothing to convert or learn from it.
                resetBuffer()
                setDeferredShortTokenConversion(nil)
                restoreLayoutAfterAgentCommand(sourceID)
            }
        }

        // Intercept suggestions keys when panel is active
        if isSuggestionsActive {
            if keyCode == 53 { // Escape
                traceDecision = "consume_suggestions_escape"
                traceDisposition = "consumed"
                isSuggestionsActive = false
                onHideSuggestions?()
                return nil // Swallow Escape to close the panel
            }
            
            if flags.contains(.maskAlternate) {
                var selectedIndex: Int? = nil
                if keyCode == 18 { selectedIndex = 0 }      // ⌥1
                else if keyCode == 19 { selectedIndex = 1 } // ⌥2
                else if keyCode == 20 { selectedIndex = 2 } // ⌥3
                else if keyCode == 21 { selectedIndex = 3 } // ⌥4
                else if keyCode == 23 { selectedIndex = 4 } // ⌥5
                
                if let idx = selectedIndex {
                    let suggs = activeSuggestions
                    let callback = activeSelectCallback
                    if idx < suggs.count {
                        traceDecision = "consume_suggestion_selection_\(idx)"
                        traceDisposition = "consumed"
                        let selected = suggs[idx]
                        isSuggestionsActive = false
                        onHideSuggestions?()
                        callback?(selected)
                        return nil // Swallow hotkey
                    }
                }
            }
            
            // Hide on any other key except Backspace (handled below)
            if keyCode != 51 {
                isSuggestionsActive = false
                onHideSuggestions?()
            }
        }

        if keyCode == 51 { // Backspace / Delete
            traceDecision = "backspace_normal"
            setDeferredShortTokenConversion(nil)
            if isSuggestionsActive {
                isSuggestionsActive = false
                onHideSuggestions?()
            }
            if let last = getLastReplacement(), last.isActive {
                let elapsed = Date().timeIntervalSince(last.timestamp)
                if last.bundleID == nil || last.bundleID == activeBundleID,
                   elapsed <= _smartBilingualUndoDelay {
                    switch Self.replacementBackspaceAction(
                        mode: last.mode,
                        boundary: last.boundary,
                        boundaryBackspaceConsumed: last.boundaryBackspaceConsumed,
                        allowsBackspaceUndo: last.allowsBackspaceUndo
                    ) {
                    case .deleteNormally:
                        traceDecision = "backspace_delete_normally_replacement_disallows_undo"
                        deactivateLastReplacement()
                    case .deleteBoundary:
                        traceDecision = "backspace_delete_snippet_boundary_before_undo"
                        markReplacementBoundaryBackspaceConsumed(last, elapsed: elapsed, keyCode: keyCode)
                        return Unmanaged.passUnretained(event)
                    case .undo(let deleteBoundary):
                        traceDecision = "consume_backspace_replacement_undo"
                        traceDisposition = "consumed"
                        performReplacementUndo(
                            last,
                            elapsed: elapsed,
                            keyCode: keyCode,
                            deleteBoundary: deleteBoundary
                        )
                        return nil // Swallow event.
                    }
                } else {
                    traceDecision = last.bundleID != nil && last.bundleID != activeBundleID
                        ? "backspace_replacement_from_different_app"
                        : "backspace_after_undo_window"
                    deactivateLastReplacement()
                    SmartInputEventLog.shared.record(.init(
                        kind: last.bundleID != nil && last.bundleID != activeBundleID
                            ? "backspace_after_replacement_app_change"
                            : "backspace_after_replacement_window",
                        mode: last.mode,
                        reason: last.bundleID != nil && last.bundleID != activeBundleID
                            ? "replacement belonged to another application; no undo attempted"
                            : "next input was backspace after undo window; no rejection learned",
                        bundleID: last.bundleID,
                        sourceLayoutID: last.originalLayoutID,
                        targetLayoutID: last.targetLayoutID,
                        original: last.original,
                        replacement: last.replacement,
                        boundary: last.boundary,
                        keyCode: keyCode,
                        bufferBefore: getBufferToken(),
                        elapsedSinceReplacement: elapsed,
                        replacementAgeLimit: _smartBilingualUndoDelay
                    ))
                }
            }
            noteErasureWatchBackspace(bundleID: activeBundleID, flags: flags)
            lock.lock()
            // What precedes the caret now is unknown.
            physicalSnippets.reset(atWordStart: false)
            lock.unlock()
            if flags.intersection([.maskCommand, .maskAlternate, .maskControl]).isEmpty {
                layoutMemory?.noteBackspace()
            }
            let bufferBefore = getBufferToken()
            editedWordTracker.noteBackspace(bufferWasEmpty: bufferBefore.isEmpty)
            removeLastFromBuffer()
            let bufferAfter = getBufferToken()
            if bufferBefore != bufferAfter {
                SmartInputEventLog.shared.record(.init(
                    kind: "backspace_buffer_update",
                    reason: "removed last buffered character",
                    bundleID: activeBundleID,
                    sourceLayoutID: inputContext.inputSourceID,
                    keyCode: traceCapturesKeyIdentity ? keyCode : nil,
                    bufferBefore: bufferBefore,
                    bufferAfter: bufferAfter
                ))
            }
            return Unmanaged.passUnretained(event)
        } else if keyCode == 123 || keyCode == 124 || keyCode == 125 || keyCode == 126 || keyCode == 53 || keyCode == 48 || keyCode == 36 {
            traceDecision = "navigation_or_commit_key_reset"
            // Arrow keys (123-126), Escape (53), Tab (48), Return (36)
            if keyCode == 48 || keyCode == 36 {
                refreshBrowserFieldSoon()
            }
            lock.lock()
            physicalSnippets.reset()
            _promptIsEmpty = keyCode == 36
                && flags.intersection([.maskShift, .maskAlternate, .maskControl]).isEmpty
            lock.unlock()
            clearErasureWatch()
            resetBuffer()
            resetContextHistory()
            editedWordTracker.reset()
            setDeferredShortTokenConversion(nil)
            deactivateLastReplacement()
        }

        guard isEnabled || smartBilingualEnabled || textSnippetsEnabled else {
            traceDecision = "all_smart_input_features_disabled"
            resetBuffer()
            resetContextHistory()
            editedWordTracker.reset()
            setDeferredShortTokenConversion(nil)
            deactivateLastReplacement()
            return Unmanaged.passUnretained(event)
        }
        
        if flags.contains(.maskCommand) || flags.contains(.maskControl) || flags.contains(.maskAlternate) {
            traceDecision = "modifier_shortcut_reset"
            clearErasureWatch()
            resetBuffer()
            resetContextHistory()
            editedWordTracker.reset()
            setDeferredShortTokenConversion(nil)
            deactivateLastReplacement()
            return Unmanaged.passUnretained(event)
        }
        
        let rawText = eventText(event)
        // Preserve explicitly injected Unicode (accessibility tools, dictation, etc.).
        let isHardwareKey = event.getIntegerValueField(.eventSourceUnixProcessID) == 0
        let mappedText = isHardwareKey ? (inputContext.keyboardTextMap?.text(
            keyCode: keyCode, flags: flags, fallback: rawText
        ) ?? rawText) : rawText
        if isHardwareKey,
           Self.staleLayoutCacheScript(
               rawText: rawText,
               mappedText: mappedText,
               secondsSinceCacheChange: secondsSinceInputSourceCacheChange()
           ) != nil {
            // Raw Unicode in the tap often keeps the previous layout for seconds after a
            // switch, so it cannot overrule the cache. Ask TIS again instead.
            requestStaleCacheReverify()
        }
        guard let text = mappedText, text.count == 1 else {
            traceDecision = "missing_or_multi_character_event_text"
            deactivateLastReplacement()
            return Unmanaged.passUnretained(event)
        }

        if isHardwareKey, let sourceID = inputContext.inputSourceID, text.first?.isLetter == true {
            layoutMemory?.noteLetter(layoutID: sourceID)
        }

        guard shouldHandleCurrentContext(inputContext) else {
            traceDecision = "context_not_eligible"
            resetBuffer()
            resetContextHistory()
            editedWordTracker.reset()
            setDeferredShortTokenConversion(nil)
            deactivateLastReplacement()
            return Unmanaged.passUnretained(event)
        }

        noteErasureWatchTypedCharacter(bundleID: activeBundleID)

        if text != rawText {
            recordTraceState("physical_key_text_resolved", details: [
                "sourceLayout": inputContext.inputSourceID ?? "nil"
            ])
        }

        if let last = getLastReplacement(), last.isActive {
            switch Self.replacementFollowUpAction(
                mode: last.mode,
                boundary: last.boundary,
                allowsBackspaceUndo: last.allowsBackspaceUndo,
                inputText: text
            ) {
            case .deactivate:
                deactivateLastReplacement()
            case .preserveAsBoundary:
                preserveReplacementUndo(last, withBoundary: text)
            }
        }

        let snippetsAllowed = isTextSnippetsAllowed(for: activeBundleID)
        let bufferToken = getBufferToken()

        if snippetsAllowed,
           let expansion = physicalSnippetExpansion(
               text: text, keyCode: keyCode, flags: flags, context: inputContext
           ) {
            traceDecision = "consume_physical_snippet_expansion"
            traceDisposition = "consumed"
            setDeferredShortTokenConversion(nil)
            replaceToken(
                replacing: expansion.replacingToken,
                with: expansion.replacement,
                boundary: expansion.boundary
            )
            recordReplacementForUndo(
                mode: "snippet",
                reason: "expanded text snippet trigger typed on a Russian layout",
                original: expansion.original,
                replacement: expansion.replacement,
                boundary: expansion.boundary,
                bundleID: activeBundleID,
                originalLayoutID: inputContext.inputSourceID,
                targetLayoutID: nil,
                contextBefore: getContextHistoryWords(),
                allowsBackspaceUndo: shouldAllowBackspaceUndo(for: expansion.snippet)
            )
            editedWordTracker.noteCommittedBoundary(hadWord: true)
            return nil
        }

        if snippetsAllowed,
           let expansion = snippetExpansion(
               bufferedToken: bufferToken,
               inputText: text,
               bundleID: activeBundleID
           ) {
            traceDecision = "consume_snippet_expansion"
            traceDisposition = "consumed"
            setDeferredShortTokenConversion(nil)
            replaceToken(
                replacing: expansion.replacingToken,
                with: expansion.replacement,
                boundary: expansion.boundary
            )
            recordReplacementForUndo(
                mode: "snippet",
                reason: "expanded text snippet trigger",
                original: expansion.original,
                replacement: expansion.replacement,
                boundary: expansion.boundary,
                bundleID: activeBundleID,
                originalLayoutID: inputContext.inputSourceID,
                targetLayoutID: nil,
                contextBefore: getContextHistoryWords(),
                allowsBackspaceUndo: shouldAllowBackspaceUndo(for: expansion.snippet)
            )
            editedWordTracker.noteCommittedBoundary(hadWord: true)
            return nil
        }

        if snippetsAllowed, shouldBufferSnippetInput(bufferToken + text, bundleID: activeBundleID) {
            traceDecision = "buffer_snippet_input"
            appendToBuffer(text)
            return Unmanaged.passUnretained(event)
        }

        if smartBilingualEnabled,
           isBilingualAllowed(for: activeBundleID),
           let sourceID = inputContext.inputSourceID,
           shouldBufferBilingualInput(text, sourceLayoutID: sourceID) {
            traceDecision = "buffer_bilingual_punctuation_key"
            appendToBuffer(text)
            return Unmanaged.passUnretained(event)
        }
        
        if shouldCommitBufferedWord(after: text) {
            traceDecision = "commit_boundary_without_replacement"
            let isDanishAllowed = isDanishAllowed(for: activeBundleID)
            let isBilingualAllowed = isBilingualAllowed(for: activeBundleID)
            let cachedSourceID = inputContext.inputSourceID
            let wasEditingExistingWord = editedWordTracker.isEditingExistingWord
            let tokenResolution: CommitTokenResolution
            if wasEditingExistingWord {
                tokenResolution = resolveCommitToken(
                    bufferedToken: bufferToken,
                    focusedTextBeforeCaret: nil
                )
            } else {
                tokenResolution = CommitTokenResolution(
                    token: bufferToken,
                    hasCompleteFocusedWord: true
                )
            }
            let originalToken = tokenResolution.token
            learnRejectionIfRetyped(originalToken, bundleID: activeBundleID)
            // The buffer uses physical-key translation for supported direct layouts.
            // Raw session-tap Unicode can lag behind a confirmed layout switch. For
            // other layouts retain script inference to avoid same-text conversions.
            let sourceID = resolvedSourceLayoutID(
                for: originalToken,
                fallback: cachedSourceID
            )
            if sourceID != cachedSourceID {
                SmartInputTraceLog.shared.record(.init(
                    sequence: traceSequence,
                    phase: "layout_mismatch",
                    decision: "observed_token_script_overrode_cached_layout",
                    keyCode: traceCapturesKeyIdentity ? keyCode : nil,
                    text: traceCapturesText ? originalToken : nil,
                    textRedacted: !traceCapturesText,
                    bundleID: activeBundleID,
                    processIdentifier: inputContext.processIdentifier,
                    cachedSourceLayoutID: cachedSourceID,
                    observedSourceLayoutID: sourceID,
                    focusedElementKind: traceFocusKindName(inputContext.focusedElementKind)
                ))
            }
            let suppressFragmentConversion = editedWordTracker.shouldSuppressFragmentConversion(
                hasCompleteFocusedWord: tokenResolution.hasCompleteFocusedWord
            )
            let storedDeferredShortToken = wasEditingExistingWord
                ? nil
                : getDeferredShortTokenConversion()
            let deferredShortToken: DeferredShortTokenConversion? = storedDeferredShortToken.flatMap { candidate in
                guard candidate.bundleID == nil || candidate.bundleID == activeBundleID else {
                    return nil
                }
                return candidate
            }
            if wasEditingExistingWord ||
               (storedDeferredShortToken != nil && deferredShortToken == nil) {
                setDeferredShortTokenConversion(nil)
            }

            // Perform logical conversion / healing
            var healedWord: String? = nil
            var conversionMode: String? = nil
            var conversionReason: String? = nil
            var targetLayoutID: String? = nil
            var detectedLanguage: String? = nil
            
            // Check Danish replacement
            if !suppressFragmentConversion,
               isDanishAllowed,
               let sourceID,
               usInputSources.contains(sourceID),
               let replacement = replacementForToken(originalToken) {
                healedWord = replacement
                conversionMode = "danish"
                conversionReason = "valid Danish boundary replacement"
                detectedLanguage = "da"
            }
            // Check Capitalization Correction
            else if !suppressFragmentConversion,
                    smartBilingualEnabled,
                    isBilingualAllowed,
                    let sourceID,
                    let correctedToken = capitalizationCorrection(for: originalToken, sourceLayoutID: sourceID) {
                healedWord = correctedToken
                conversionMode = "capitalization"
                conversionReason = "corrected accidental double initial uppercase"
                detectedLanguage = detectLanguage(of: correctedToken) == .russian ? "ru" : "en"
            }
            // Check Bilingual Layout Conversion
            else if !suppressFragmentConversion,
                    smartBilingualEnabled,
                    isBilingualAllowed,
                    let sourceID,
                    let bilingualResult = checkBilingualConversion(
                        for: originalToken,
                        sourceLayoutID: sourceID,
                        contextWords: getContextHistoryWords(),
                        bundleID: activeBundleID,
                        logSuppression: true
                    ) {
                healedWord = bilingualResult.replacement
                conversionMode = "bilingual"
                conversionReason = "converted token is more likely in opposing layout"
                targetLayoutID = bilingualResult.targetLayoutID
                
                let (_, russianLayoutID) = findLayouts()
                detectedLanguage = (bilingualResult.targetLayoutID == russianLayoutID) ? "ru" : "en"
            }
            
            let wordToCheck = healedWord ?? originalToken
            
            // Determine language for spell check
            if detectedLanguage == nil {
                let lang = detectLanguage(of: wordToCheck)
                if lang == .russian {
                    detectedLanguage = "ru"
                } else if lang == .english {
                    detectedLanguage = "en"
                } else if let sourceID {
                    detectedLanguage = sourceID.localizedCaseInsensitiveContains("Russian") ||
                                       sourceID.hasSuffix(".ru") ||
                                       sourceID.contains(".ru.") ||
                                       sourceID == "ru" ? "ru" : "en"
                } else {
                    detectedLanguage = "en"
                }
            }
            
            // Run spelling autocorrection check
            var finalWord = wordToCheck
            var spellingApplied = false
            var spellingSuggestions: [String] = []
            
            if !suppressFragmentConversion,
               spellingAutocorrectEnabled,
               !wordToCheck.isEmpty,
               let lang = detectedLanguage,
               isMisspelled(
                   wordToCheck,
                   language: lang,
                   layoutID: sourceID,
                   bundleID: activeBundleID
               ) {
                
                let guesses = suggestionsForWord(wordToCheck, language: lang)
                if !guesses.isEmpty {
                    spellingSuggestions = guesses
                    finalWord = guesses[0]
                    spellingApplied = true
                }
            }

            let contextualPhrase: ContextualPhraseConversion?
            if spellingApplied || !smartBilingualEnabled || !isBilingualAllowed {
                contextualPhrase = nil
            } else {
                contextualPhrase = deferredShortToken.flatMap { candidate in
                    contextualPhraseConversion(
                        candidate: candidate,
                        followingOriginal: originalToken,
                        followingReplacement: finalWord,
                        followingTargetLayoutID: targetLayoutID
                    )
                }
            }
            
            // Perform actual replacement
            if conversionMode != nil || spellingApplied || contextualPhrase != nil {
                traceDecision = "consume_word_replacement"
                traceDisposition = "consumed"
                let contextBefore = getContextHistoryWords()
                let effectiveTargetLayoutID = contextualPhrase?.targetLayoutID ?? targetLayoutID
                
                var convertedBoundary = text
                if (conversionMode == "bilingual" || contextualPhrase != nil),
                   let effectiveTargetLayoutID {
                    let (_, russianLayoutID) = findLayouts()
                    if effectiveTargetLayoutID == russianLayoutID {
                        convertedBoundary = translateEnglishToRussian(text)
                    } else {
                        convertedBoundary = translateRussianToEnglish(text)
                    }
                }

                let replacementOriginal = contextualPhrase?.original ?? originalToken
                let replacementFinal = contextualPhrase?.replacement ?? finalWord
                if replacementOriginal == replacementFinal && convertedBoundary == text {
                    traceDecision = "block_noop_replacement"
                    traceDisposition = "passed"
                    recordTraceAction(
                        "noop_replacement_blocked",
                        bundleID: activeBundleID,
                        sourceLayoutID: sourceID,
                        targetLayoutID: effectiveTargetLayoutID,
                        original: replacementOriginal,
                        replacement: replacementFinal,
                        boundary: convertedBoundary,
                        details: ["mode": conversionMode ?? "unknown"]
                    )
                    setDeferredShortTokenConversion(nil)
                    resetBuffer()
                    editedWordTracker.noteCommittedBoundary(hadWord: !originalToken.isEmpty)
                    return Unmanaged.passUnretained(event)
                }

                if let contextualPhrase {
                    replaceContextualPhrase(
                        replacing: contextualPhrase.original,
                        with: contextualPhrase.replacement,
                        boundary: convertedBoundary
                    )
                    replaceLastContextWord(
                        deferredShortToken?.original ?? "",
                        with: contextualPhrase.precedingReplacement
                    )
                } else {
                    replaceToken(
                        replacing: originalToken,
                        with: finalWord,
                        boundary: convertedBoundary
                    )
                }
                setDeferredShortTokenConversion(nil)

                let mode = contextualPhrase != nil
                    ? "bilingual_context"
                    : (spellingApplied ? "spelling" : (conversionMode ?? "unknown"))
                let reason = contextualPhrase != nil
                    ? "following word confirmed the intended layout for a short preceding token"
                    : (spellingApplied
                        ? "spelling auto-corrected '\(wordToCheck)' to '\(finalWord)' after \(conversionMode ?? "no") conversion"
                        : (conversionReason ?? ""))
                recordReplacementForUndo(
                    mode: mode,
                    reason: reason,
                    original: replacementOriginal,
                    replacement: replacementFinal,
                    boundary: convertedBoundary,
                    bundleID: activeBundleID,
                    originalLayoutID: sourceID,
                    targetLayoutID: effectiveTargetLayoutID,
                    contextBefore: contextBefore
                )
                
                storeContextWord(
                    finalWord,
                    replacingLast: wasEditingExistingWord && tokenResolution.hasCompleteFocusedWord
                )
                
                if let effectiveTargetLayoutID {
                    if let sourceID {
                        layoutMemory?.noteConversion(
                            letters: replacementOriginal.count,
                            from: sourceID,
                            to: effectiveTargetLayoutID
                        )
                    }
                    if shouldSwitchLayout(to: effectiveTargetLayoutID, replacement: finalWord) {
                        DispatchQueue.main.async { [weak self] in
                            self?.activateInputSourceAndUpdateCache(
                                effectiveTargetLayoutID,
                                reason: "replacement_target_layout_activated"
                            )
                        }
                    }
                }
                
                if spellingApplied {
                    let finalConvertedBoundary = convertedBoundary
                    let autocorrectedWord = finalWord
                    
                    // Show Suggestions UI
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        
                        // We also provide the original word as a choice to revert!
                        // Put original word at the very end of active suggestions
                        var suggList = spellingSuggestions
                        if !suggList.contains(originalToken) {
                            suggList.append(originalToken)
                        }
                        
                        self.activeSuggestions = suggList
                        self.activeSelectCallback = { [weak self] selectedWord in
                            guard let self else { return }
                            self.replaceAutoCorrectedWord(
                                original: originalToken,
                                autocorrected: autocorrectedWord,
                                replacement: selectedWord,
                                boundary: finalConvertedBoundary
                            )
                            if selectedWord == originalToken {
                                self.learningStore.recordRejectedConversion(
                                    mode: "spelling",
                                    original: originalToken,
                                    replacement: autocorrectedWord,
                                    sourceLayoutID: sourceID,
                                    targetLayoutID: nil,
                                    bundleID: activeBundleID
                                )
                            } else {
                                self.recordAcceptedTypedWord(
                                    selectedWord,
                                    layoutID: sourceID,
                                    bundleID: activeBundleID,
                                    replacingLastContextWord: wasEditingExistingWord && tokenResolution.hasCompleteFocusedWord
                                )
                            }
                        }
                        
                        let context = SpellingSuggestionContext(
                            originalWord: originalToken,
                            suggestions: suggList,
                            selectCallback: self.activeSelectCallback!
                        )
                        self.isSuggestionsActive = true
                        self.onShowSuggestions?(context)
                    }
                } else {
                    DispatchQueue.main.async { [weak self] in
                        self?.isSuggestionsActive = false
                        self?.onHideSuggestions?()
                    }
                }

                editedWordTracker.noteCommittedBoundary(hadWord: !originalToken.isEmpty)
                
                return nil
            }
            
            if !originalToken.isEmpty && !suppressFragmentConversion {
                recordAcceptedTypedWord(
                    originalToken,
                    layoutID: sourceID,
                    bundleID: activeBundleID,
                    replacingLastContextWord: wasEditingExistingWord && tokenResolution.hasCompleteFocusedWord
                )
            }
            if !suppressFragmentConversion,
               smartBilingualEnabled,
               isBilingualAllowed,
               let sourceID {
                setDeferredShortTokenConversion(chained(
                    deferredShortToken,
                    with: deferredShortTokenConversion(
                        for: originalToken,
                        separator: text,
                        sourceLayoutID: sourceID,
                        bundleID: activeBundleID
                    )
                ))
            } else {
                setDeferredShortTokenConversion(nil)
            }
            resetBuffer()
            editedWordTracker.noteCommittedBoundary(hadWord: !originalToken.isEmpty)
            DispatchQueue.main.async { [weak self] in
                self?.isSuggestionsActive = false
                self?.onHideSuggestions?()
            }
            return Unmanaged.passUnretained(event)
        }
        
        if let character = text.first, isWordCharacter(character) {
            traceDecision = "buffer_word_character"
            appendToBuffer(text)
            return Unmanaged.passUnretained(event)
        }
        
        traceDecision = "non_word_character_reset"
        resetBuffer()
        editedWordTracker.reset()
        setDeferredShortTokenConversion(nil)
        return Unmanaged.passUnretained(event)
    }

    func shouldCaptureTraceText(in context: InputContextSnapshot) -> Bool {
        guard !isSecurityExcluded(context.bundleID, in: context) else { return false }
        switch context.focusedElementKind {
        case .secureText, .nonText:
            return false
        case .text:
            return true
        case .unknown:
            // Accessibility classification is asynchronous after an app/focus change. An
            // unknown control can therefore be a password field that has not been classified
            // yet. Preserve event timing, flags, app and layout, but never record Unicode text
            // until AX confirms an ordinary text control.
            return false
        }
    }

    func shouldCaptureTraceKeyIdentity(in context: InputContextSnapshot) -> Bool {
        guard !isSecurityExcluded(context.bundleID, in: context) else { return false }
        switch context.focusedElementKind {
        case .secureText, .unknown:
            // A key code plus layout and modifiers is enough to reconstruct secret text.
            // Keep the fact/timing/result of the event, but redact its identity until AX has
            // classified the focused control.
            return false
        case .text, .nonText:
            return true
        }
    }

    private func traceEventTypeName(_ type: CGEventType) -> String {
        switch type {
        case .keyDown: return "key_down"
        case .flagsChanged: return "flags_changed"
        case .tapDisabledByTimeout: return "tap_disabled_by_timeout"
        case .tapDisabledByUserInput: return "tap_disabled_by_user_input"
        default: return "cg_event_\(type.rawValue)"
        }
    }

    private func traceFocusKindName(_ kind: AXFocusedElementKind) -> String {
        switch kind {
        case .unknown: return "unknown"
        case .secureText: return "secure_text"
        case .text: return "text"
        case .nonText: return "non_text"
        }
    }

    private func traceFlagNames(_ flags: CGEventFlags) -> [String] {
        var names: [String] = []
        if flags.contains(.maskCommand) { names.append("command") }
        if flags.contains(.maskShift) { names.append("shift") }
        if flags.contains(.maskAlternate) { names.append("option") }
        if flags.contains(.maskControl) { names.append("control") }
        if flags.contains(.maskAlphaShift) { names.append("caps_lock") }
        if flags.contains(.maskSecondaryFn) { names.append("fn") }
        if flags.contains(.maskNumericPad) { names.append("numeric_pad") }
        if flags.contains(.maskHelp) { names.append("help") }
        if flags.contains(.maskNonCoalesced) { names.append("non_coalesced") }
        return names
    }

    private func recordTraceState(
        _ decision: String,
        details: [String: String]? = nil
    ) {
        let context = inputContextSnapshot()
        SmartInputTraceLog.shared.record(.init(
            sequence: SmartInputTraceLog.shared.nextSequence(),
            phase: "state_change",
            decision: decision,
            bundleID: context.bundleID,
            processIdentifier: context.processIdentifier,
            cachedSourceLayoutID: context.inputSourceID,
            focusedElementKind: traceFocusKindName(context.focusedElementKind),
            details: details
        ))
    }

    private func recordTraceAction(
        _ decision: String,
        bundleID: String? = nil,
        sourceLayoutID: String? = nil,
        targetLayoutID: String? = nil,
        original: String? = nil,
        replacement: String? = nil,
        boundary: String? = nil,
        details: [String: String]? = nil
    ) {
        let context = inputContextSnapshot()
        let capturesText = shouldCaptureTraceText(in: context)
        var traceDetails = details ?? [:]
        if let targetLayoutID {
            traceDetails["targetLayoutID"] = targetLayoutID
        }
        SmartInputTraceLog.shared.record(.init(
            sequence: SmartInputTraceLog.shared.nextSequence(),
            phase: "action",
            decision: decision,
            textRedacted: (original != nil || replacement != nil) ? !capturesText : nil,
            bundleID: bundleID ?? context.bundleID,
            processIdentifier: context.processIdentifier,
            cachedSourceLayoutID: context.inputSourceID,
            observedSourceLayoutID: sourceLayoutID,
            focusedElementKind: traceFocusKindName(context.focusedElementKind),
            lastReplacementOriginal: capturesText ? original : nil,
            lastReplacementText: capturesText ? replacement : nil,
            lastReplacementBoundary: capturesText ? boundary : nil,
            details: traceDetails.isEmpty ? nil : traceDetails
        ))
    }

    private func updateCachedInputSourceID(_ sourceID: String, reason: String) {
        let previousSourceID = inputContextSnapshot().inputSourceID
        lock.lock()
        _inputContext.inputSourceID = sourceID
        _inputContext.keyboardTextMap = keyboardTextMaps[sourceID]
        _lastInputSourceCacheChange = Date()
        lock.unlock()
        recordTraceState(
            reason,
            details: [
                "previousSource": previousSourceID ?? "nil",
                "currentSource": sourceID,
            ]
        )
    }

    private func activateInputSourceAndUpdateCache(_ sourceID: String, reason: String) {
        precondition(Thread.isMainThread)
        do {
            try SystemInputSourceClient().activateInputSource(withID: sourceID)
            updateCachedInputSourceID(sourceID, reason: reason)
        } catch {
            recordTraceState(
                "input_source_activation_failed",
                details: [
                    "requestedSource": sourceID,
                    "reason": reason,
                    "error": error.localizedDescription,
                ]
            )
        }
    }

    private func recoverEventTapAfterDisable(reason: String) {
        guard let eventTap = currentEventTap() else { return }
        logger.warning("Smart input event tap disabled by \(reason, privacy: .public); re-enabling")
        recordTraceState("event_tap_disabled_reenable", details: ["reason": reason])
        CGEvent.tapEnable(tap: eventTap, enable: true)
    }

    private func handleGlobeFlagsChanged(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let now = Date().timeIntervalSinceReferenceDate
        if keyCode == globeKeyCode {
            let isDown = event.flags.contains(.maskSecondaryFn)
            lock.lock()
            let enabled = _instantGlobeSwitchingEnabled
            let effects = enabled
                ? dictationGestures.handleFn(isDown: isDown, at: now)
                : []
            if !enabled {
                dictationGestures.reset()
            }
            lock.unlock()
            guard enabled else { return Unmanaged.passUnretained(event) }
            applyDictationEffects(effects)
            // Let the global dictation app observe Fn holds. LayoutPilot only handles short taps.
            return Unmanaged.passUnretained(event)
        }
        if keyCode == 58 || keyCode == 61 {
            let isDown = event.flags.contains(.maskAlternate)
            let blocked: CGEventFlags = [.maskCommand, .maskShift, .maskControl, .maskSecondaryFn]
            let alone = event.flags.intersection(blocked).isEmpty && (isDown ? event.flags.contains(.maskAlternate) : true)
            lock.lock()
            let effects = dictationGestures.handleOption(
                keyCode: keyCode,
                isDown: isDown,
                isAlone: alone,
                at: now
            )
            lock.unlock()
            applyDictationEffects(effects)
            return effects.contains(.consume) ? nil : Unmanaged.passUnretained(event)
        }
        lock.lock()
        dictationGestures.foreignKey()
        lock.unlock()
        return Unmanaged.passUnretained(event)
    }

    private func applyDictationEffects(_ effects: [DictationGestureEffect]) {
        for effect in effects {
            switch effect {
            case .switchLayout:
                if undoFreshReplacementForGlobe() {
                    continue
                }
                inputSourceQueue.async { [weak self] in
                    self?.switchLayoutForDictationGesture()
                }
            case .revertLayout:
                inputSourceQueue.async { [weak self] in
                    self?.revertLayoutForDictationGesture()
                }
            case .command(let command):
                // Dictated text reaches the prompt without key events the tracker could follow.
                lock.lock()
                if let paneID = _inputContext.agentPaneID {
                    agentPrompt.markUnknown(paneID: paneID)
                }
                lock.unlock()
                let callback = onDictationCommand
                DispatchQueue.global(qos: .userInteractive).async {
                    callback?(command)
                }
            case .armHold(let token):
                let delay = DictationGestureMachine().holdThreshold
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.dictationHoldDeadline(token)
                }
            case .consume:
                break
            }
        }
    }

    /// Globe right after a layout conversion means the conversion was wrong: put the
    /// original text back and return to its layout instead of switching layouts.
    private func undoFreshReplacementForGlobe() -> Bool {
        guard let last = getLastReplacement(),
              Self.shouldUndoReplacementOnGlobe(
                  mode: last.mode,
                  isActive: last.isActive,
                  allowsBackspaceUndo: last.allowsBackspaceUndo,
                  elapsed: Date().timeIntervalSince(last.timestamp),
                  undoWindow: _smartBilingualUndoDelay,
                  sameApplication: last.bundleID == nil ||
                      last.bundleID == inputContextSnapshot().bundleID
              ) else {
            return false
        }
        performReplacementUndo(
            last,
            elapsed: Date().timeIntervalSince(last.timestamp),
            keyCode: Int64(globeKeyCode),
            deleteBoundary: !last.boundaryBackspaceConsumed,
            restoreBoundary: true,
            reason: "globe pressed within undo window"
        )
        // A second tap (dictation) must not restore a layout from an older Globe tap.
        inputSourceQueue.async { [weak self] in
            self?.layoutBeforeDictationTap = nil
        }
        return true
    }

    static func shouldUndoReplacementOnGlobe(
        mode: String,
        isActive: Bool,
        allowsBackspaceUndo: Bool,
        elapsed: TimeInterval,
        undoWindow: TimeInterval,
        sameApplication: Bool
    ) -> Bool {
        isActive && allowsBackspaceUndo && sameApplication &&
            mode.hasPrefix("bilingual") && elapsed <= undoWindow
    }

    private func dictationHoldDeadline(_ token: UUID) {
        let now = Date().timeIntervalSinceReferenceDate
        lock.lock()
        let effects = dictationGestures.holdFired(token: token, at: now)
        lock.unlock()
        applyDictationEffects(effects)
    }

    /// Runs on inputSourceQueue, which also owns layoutBeforeDictationTap.
    private func switchLayoutForDictationGesture() {
        let previous = SystemInputSourceClient().currentInputSourceID()
        do {
            if let selectedSource = try instantInputSourceCycler.cycleToNextSource() {
                layoutBeforeDictationTap = previous
                updateCachedInputSourceID(
                    selectedSource.sourceID,
                    reason: "instant_globe_layout_activated"
                )
                layoutMemory?.noteManualSwitch(to: selectedSource.sourceID)
                onInstantGlobeSwitch?(selectedSource)
            }
        } catch {
            logger.error("Instant Globe input-source switch failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func revertLayoutForDictationGesture() {
        guard let previous = layoutBeforeDictationTap else { return }
        layoutBeforeDictationTap = nil
        do {
            try SystemInputSourceClient().activateInputSource(withID: previous)
            layoutMemory?.noteManualSwitch(to: nil)
            updateCachedInputSourceID(previous, reason: "dictation_gesture_reverted_layout")
        } catch {
            logger.error("Dictation gesture could not restore the layout: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func restoreLayoutAfterAgentCommand(_ sourceID: String) {
        inputSourceQueue.async { [weak self] in
            guard let self else { return }
            do {
                try SystemInputSourceClient().activateInputSource(withID: sourceID)
                self.updateCachedInputSourceID(sourceID, reason: "agent_command_layout_restored")
            } catch {
                self.logger.error("Could not restore the layout after an agent command: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Ghostty derives Ctrl-V from the active input source, not just the event's
    /// Unicode string. Temporarily select an English layout, then restore it.
    private func routeImagePasteToOmp(context: InputContextSnapshot) {
        guard let pid = context.processIdentifier else { return }
        inputSourceQueue.async { [weak self] in
            guard let self, self.inputContextSnapshot().agentPaneID == context.agentPaneID,
                  self.inputContextSnapshot().processIdentifier == pid else { return }
            let client = SystemInputSourceClient()
            let previous = client.currentInputSourceID()
            Self.activatePreferredUSInputSource(using: client)
            guard let selected = client.currentInputSourceID(), self.usInputSources.contains(selected) else { return }
            let source = CGEventSource(stateID: .hidSystemState)
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else { return }
            down.flags = .maskControl
            up.flags = .maskControl
            down.setIntegerValueField(.eventSourceUserData, value: self.magicEventTag)
            up.setIntegerValueField(.eventSourceUserData, value: self.magicEventTag)
            down.postToPid(pid)
            up.postToPid(pid)
            if let previous, previous != selected {
                self.inputSourceQueue.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    guard let self, client.currentInputSourceID() == selected else { return }
                    if (try? client.activateInputSource(withID: previous)) != nil {
                        self.updateCachedInputSourceID(previous, reason: "omp_image_paste_layout_restored")
                    }
                }
            }
        }
    }

    private func resetGlobeKeyState() {
        lock.lock()
        globeKeyState.reset()
        dictationGestures.reset()
        lock.unlock()
    }

    static func shouldForceUSForSpotlight(keyCode: Int64, flags: CGEventFlags) -> Bool {
        keyCode == 49 &&
            flags.contains(.maskCommand) &&
            !flags.contains(.maskAlternate) &&
            !flags.contains(.maskControl)
    }

    private func shouldForceUSForSpotlight(keyCode: Int64, flags: CGEventFlags) -> Bool {
        Self.shouldForceUSForSpotlight(keyCode: keyCode, flags: flags)
    }

    static func shouldForceUSForBrowserNewTab(keyCode: Int64, flags: CGEventFlags, bundleID: String) -> Bool {
        keyCode == 17 &&
            flags.contains(.maskCommand) &&
            !flags.contains(.maskAlternate) &&
            !flags.contains(.maskControl) &&
            BrowserURLService.isBrowser(bundleID: bundleID)
    }

    private func shouldForceUSForBrowserNewTab(keyCode: Int64, flags: CGEventFlags, bundleID: String) -> Bool {
        Self.shouldForceUSForBrowserNewTab(keyCode: keyCode, flags: flags, bundleID: bundleID)
    }

    /// Windows whose title contains one of these run an editor with its own input handling,
    /// where rewriting typed text breaks it. Regn (a math editor at localhost) titles its tab
    /// "<document> – Regn"; browsers put the tab title into the window title.
    static let excludedWindowTitleMarkers = [" – Regn"]

    static func isExcludedWindowTitle(_ title: String?) -> Bool {
        guard let title else { return false }
        return excludedWindowTitleMarkers.contains { marker in
            title.hasSuffix(marker) || title.contains(marker + " ")
        }
    }

    private static func focusedWindowTitle(pid: pid_t) -> String? {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.25)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window,
              CFGetTypeID(window) == AXUIElementGetTypeID() else {
            return nil
        }
        var title: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title) == .success else {
            return nil
        }
        return title as? String
    }

    static func shouldBypassSmartInput(
        for bundleID: String,
        focusedElementKind: AXFocusedElementKind
    ) -> Bool {
        switch focusedElementKind {
        case .secureText:
            return true
        case .text:
            return false
        case .unknown, .nonText:
            return realtimeInputBundleIDs.contains(bundleID)
        }
    }

    /// Called from the tap callback: the TIS work happens on inputSourceQueue.
    private func activatePreferredUSInputSource() {
        inputSourceQueue.async { [weak self] in
            guard let self else { return }
            let client = SystemInputSourceClient()
            Self.activatePreferredUSInputSource(using: client)
            if let selectedSourceID = client.currentInputSourceID(),
               self.usInputSources.contains(selectedSourceID) {
                self.updateCachedInputSourceID(
                    selectedSourceID,
                    reason: "forced_us_layout_activated"
                )
            }
        }
    }

    static func activatePreferredUSInputSource(using client: InputSourceClient) {
        let preferredSources = [
            "com.apple.keylayout.US",
            "com.apple.keylayout.ABC",
        ]
        guard let currentSourceID = client.currentInputSourceID(),
              !preferredSources.contains(currentSourceID) else {
            return
        }

        for sourceID in preferredSources {
            if (try? client.activateInputSource(withID: sourceID)) != nil {
                return
            }
        }
    }

    private func currentInputSourceID() -> String? {
        if Thread.isMainThread {
            return currentInputSourceIDOnMainThread()
        }

        return DispatchQueue.main.sync {
            currentInputSourceIDOnMainThread()
        }
    }

    private func currentInputSourceIDOnMainThread() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let rawID = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else {
            return nil
        }
        return Unmanaged<CFString>.fromOpaque(rawID).takeUnretainedValue() as String
    }
    
    private func shouldHandleCurrentContext(_ context: InputContextSnapshot) -> Bool {
        let bundleID = context.bundleID
        guard !context.windowExcludesSmartInput, !Self.shouldBypassSmartInput(
            for: bundleID,
            focusedElementKind: context.focusedElementKind
        ) else {
            return false
        }

        let hasEligibleFeature: Bool
        if isTextSnippetsAllowed(for: bundleID) {
            hasEligibleFeature = true
        } else {
            guard !isSecurityExcluded(bundleID, in: context),
                  isDanishAllowed(for: bundleID) || isBilingualAllowed(for: bundleID),
                  let sourceID = context.inputSourceID else {
                return false
            }

            let isRussian = sourceID.localizedCaseInsensitiveContains("Russian") ||
                            sourceID.hasSuffix(".ru") ||
                            sourceID.contains(".ru.") ||
                            sourceID == "ru"
            hasEligibleFeature = usInputSources.contains(sourceID) || isRussian
        }

        return hasEligibleFeature
    }

    /// Smart Danish input applies when globally allowed for all apps, or this app is allow-listed.
    func isDanishAllowed(for bundleID: String) -> Bool {
        if isSecurityExcluded(bundleID) { return false }
        return isEnabled && (danishApplyToAll || allowedBundleIDs.contains(bundleID))
    }

    /// Smart RU/EN autocorrection applies when globally allowed for all apps, or this app is allow-listed.
    private func isBilingualAllowed(for bundleID: String) -> Bool {
        if isSecurityExcluded(bundleID) { return false }
        return smartBilingualApplyToAll || smartBilingualAllowedBundleIDs.contains(bundleID)
    }

    func isTextSnippetsAllowed(for bundleID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return _textSnippetsEnabled && !allowedSnippetIDsLocked(for: bundleID).isEmpty
    }

    func textSnippet(for token: String, bundleID: String? = nil) -> TextSnippet? {
        guard !token.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let candidates = snippetIndex.exactMatches[token.lowercased()] else { return nil }
        return candidates.first { snippet in
            isSnippetAllowedLocked(snippet, bundleID: bundleID)
                && snippetMatches(snippet, token: token)
                && !snippet.replacement.isEmpty
        }
    }

    func snippetExpansion(
        bufferedToken: String,
        inputText: String,
        bundleID: String? = nil
    ) -> SnippetExpansion? {
        if isSnippetWordBoundary(inputText), !bufferedToken.isEmpty {
            if let snippet = textSnippet(for: bufferedToken, bundleID: bundleID),
               snippet.requiresWordBoundary {
                guard shouldApplySnippet(snippet) else { return nil }
                return SnippetExpansion(
                    snippet: snippet,
                    original: bufferedToken,
                    replacement: Self.renderedSnippetReplacement(snippet, original: bufferedToken),
                    replacingToken: bufferedToken,
                    boundary: inputText
                )
            }
            noteCompletedWordForProbabilisticSnippetCooldown()
        }

        let immediateOriginal = bufferedToken + inputText
        if let snippet = textSnippet(for: immediateOriginal, bundleID: bundleID),
           !snippet.requiresWordBoundary,
           effectiveExpansionMode(for: snippet) == .immediately {
            return SnippetExpansion(
                snippet: snippet,
                original: immediateOriginal,
                replacement: Self.renderedSnippetReplacement(snippet, original: immediateOriginal),
                replacingToken: bufferedToken,
                boundary: ""
            )
        }

        if inputText == " ",
           let snippet = textSnippet(for: bufferedToken, bundleID: bundleID),
           !snippet.requiresWordBoundary,
           effectiveExpansionMode(for: snippet) == .afterSpace {
            return SnippetExpansion(
                snippet: snippet,
                original: bufferedToken,
                replacement: Self.renderedSnippetReplacement(snippet, original: bufferedToken),
                replacingToken: bufferedToken,
                boundary: inputText
            )
        }

        return nil
    }

    /// A snippet whose trigger keys were pressed while a Russian layout is selected.
    private func physicalSnippetExpansion(
        text: String,
        keyCode: Int64,
        flags: CGEventFlags,
        context: InputContextSnapshot
    ) -> SnippetExpansion? {
        lock.lock()
        let promptWasEmpty = _promptIsEmpty
        _promptIsEmpty = false
        guard let sourceID = context.inputSourceID,
              ["com.apple.keylayout.Russian", "com.apple.keylayout.RussianWin"].contains(sourceID),
              let usMap = keyboardTextMaps["com.apple.keylayout.ABC"] ?? keyboardTextMaps["com.apple.keylayout.US"] else {
            physicalSnippets.reset(atWordStart: text == " ")
            lock.unlock()
            return nil
        }
        let snippets = snippetIndex.physical.filter { isSnippetAllowedLocked($0, bundleID: context.bundleID) }
        let triggers = Dictionary(
            snippets.map {
                ($0.trigger, ($0.expansionModeOverride ?? _textSnippetExpansionMode) == .afterSpace)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let probe = _fieldProbe
        let result = physicalSnippets.handle(
            text: text,
            usText: usMap.text(keyCode: keyCode, flags: flags, fallback: text),
            triggers: triggers,
            quotesAreUnlikely: { _focusedFieldIsEmail || (probe?.isEmpty ?? false) }
        )
        var probeID: UUID?
        if result == .started {
            let id = UUID()
            probeID = id
            _fieldProbe = (id, promptWasEmpty ? true : nil)
        }
        lock.unlock()

        if let probeID, !promptWasEmpty {
            // Asked on the first key, so the answer is there by the second without waiting for it.
            focusInspectionQueue.async { [weak self] in
                guard let before = AXFocusInspector.focusedTextBeforeCaret(maxUTF16Length: 8) else { return }
                // The first key may or may not have reached the field yet.
                let isEmpty = before.allSatisfy { $0.isWhitespace || String($0) == text }
                guard let self else { return }
                self.lock.lock()
                if self._fieldProbe?.id == probeID { self._fieldProbe?.isEmpty = isEmpty }
                self.lock.unlock()
            }
        }

        guard case .matched(let match) = result,
              let snippet = snippets.first(where: { $0.trigger == match.trigger }) else { return nil }
        return SnippetExpansion(
            snippet: snippet,
            original: match.typed,
            replacement: Self.renderedSnippetReplacement(snippet, original: snippet.trigger),
            // The key being handled has not reached the field yet.
            replacingToken: match.boundary.isEmpty ? String(match.typed.dropLast()) : match.typed,
            boundary: match.boundary
        )
    }

    private func shouldApplySnippet(_ snippet: TextSnippet) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let wasInCooldown = advanceProbabilisticSnippetWordLocked()
        if snippet.replacementProbability >= 1 {
            return true
        }
        if wasInCooldown {
            return false
        }
        guard probabilisticSnippetWordsSinceReplacement >= 25
            || probabilityRoll() < snippet.replacementProbability else {
            return false
        }
        probabilisticSnippetWordsSinceReplacement = 0
        probabilisticSnippetWordsRemaining = min(25, max(15, cooldownWordCount()))
        return true
    }

    func shouldAllowBackspaceUndo(for snippet: TextSnippet) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !_remoteSnippetIDs.contains(snippet.id)
    }

    private func noteCompletedWordForProbabilisticSnippetCooldown() {
        lock.lock()
        _ = advanceProbabilisticSnippetWordLocked()
        lock.unlock()
    }

    private func advanceProbabilisticSnippetWordLocked() -> Bool {
        probabilisticSnippetWordsSinceReplacement = min(
            25,
            probabilisticSnippetWordsSinceReplacement + 1
        )
        let wasInCooldown = probabilisticSnippetWordsRemaining > 0
        if probabilisticSnippetWordsRemaining > 0 {
            probabilisticSnippetWordsRemaining -= 1
        }
        return wasInCooldown
    }

    func shouldBufferSnippetInput(_ token: String, bundleID: String? = nil) -> Bool {
        if isSnippetTriggerContinuation(token, bundleID: bundleID) {
            return true
        }
        if let snippet = textSnippet(for: token, bundleID: bundleID),
           snippet.requiresWordBoundary {
            return true
        }
        guard let snippet = textSnippet(for: token, bundleID: bundleID) else {
            return false
        }
        return effectiveExpansionMode(for: snippet) == .afterSpace
    }

    func effectiveExpansionMode(for snippet: TextSnippet) -> TextSnippetExpansionMode {
        snippet.expansionModeOverride ?? textSnippetExpansionMode
    }

    func isSnippetTriggerContinuation(_ token: String, bundleID: String? = nil) -> Bool {
        guard !token.isEmpty else {
            return false
        }
        lock.lock(); defer { lock.unlock() }
        // The index is keyed by lowercased prefixes, which is a superset of the case-sensitive
        // matches, so case-sensitive snippets still get their exact check below.
        guard let candidates = snippetIndex.continuations[token.lowercased()] else { return false }
        return candidates.contains { snippet in
            guard isSnippetAllowedLocked(snippet, bundleID: bundleID) else { return false }
            if snippet.isCaseSensitive {
                return snippet.trigger.hasPrefix(token) && snippet.trigger != token
            }
            let normalizedTrigger = snippet.trigger.lowercased()
            let normalizedToken = token.lowercased()
            return normalizedTrigger.hasPrefix(normalizedToken) && normalizedTrigger != normalizedToken
        }
    }

    static func renderedSnippetReplacement(_ snippet: TextSnippet, original: String) -> String {
        guard snippet.preservesTypedCase else {
            return snippet.replacement
        }

        var rendered = snippet.replacement.replacingOccurrences(
            of: snippet.trigger,
            with: original,
            options: [.caseInsensitive]
        )
        guard let originalFirstLetter = original.first(where: { character in
            character.unicodeScalars.allSatisfy(CharacterSet.letters.contains)
        }),
        let replacementFirstLetterIndex = rendered.firstIndex(where: { character in
            character.unicodeScalars.allSatisfy(CharacterSet.letters.contains)
        }) else {
            return rendered
        }

        rendered.replaceSubrange(
            replacementFirstLetterIndex...replacementFirstLetterIndex,
            with: String(originalFirstLetter)
        )
        return rendered
    }

    private func snippetMatches(_ snippet: TextSnippet, token: String) -> Bool {
        if snippet.isCaseSensitive {
            return snippet.trigger == token
        }
        return snippet.trigger.caseInsensitiveCompare(token) == .orderedSame
    }

    private func isSnippetWordBoundary(_ text: String) -> Bool {
        text.count == 1 && text.allSatisfy { !isWordCharacter($0) }
    }
    
    private func eventText(_ event: CGEvent) -> String? {
        var length = 0
        event.keyboardGetUnicodeString(maxStringLength: 0, actualStringLength: &length, unicodeString: nil)
        guard length > 0 else {
            return nil
        }
        
        var chars = Array<UniChar>(repeating: 0, count: length)
        event.keyboardGetUnicodeString(maxStringLength: length, actualStringLength: &length, unicodeString: &chars)
        return String(utf16CodeUnits: chars, count: length)
    }
    
    private func isWordCharacter(_ character: Character) -> Bool {
        if triggerMap.keys.contains(character) {
            return true
        }
        return character.unicodeScalars.allSatisfy { scalar in
            CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar)
        }
    }
    
    private func isBoundary(_ text: String) -> Bool {
        guard text.count == 1, let character = text.first else {
            return false
        }
        return !isWordCharacter(character)
    }

    func shouldCommitBufferedWord(after text: String) -> Bool {
        isBoundary(text)
    }

    func shouldBufferBilingualInput(
        _ text: String,
        sourceLayoutID: String
    ) -> Bool {
        guard usInputSources.contains(sourceLayoutID),
              text.count == 1,
              let character = text.first else {
            return false
        }
        return Self.usKeysProducingRussianLetters.contains(character)
    }

    func resolveCommitToken(
        bufferedToken: String,
        focusedTextBeforeCaret: String?
    ) -> CommitTokenResolution {
        guard !bufferedToken.isEmpty,
              let focusedTextBeforeCaret else {
            return CommitTokenResolution(
                token: bufferedToken,
                hasCompleteFocusedWord: false
            )
        }

        let focusedToken = String(
            focusedTextBeforeCaret.reversed().prefix { isWordCharacter($0) }.reversed()
        )
        guard !focusedToken.isEmpty,
              focusedToken.hasSuffix(bufferedToken) else {
            return CommitTokenResolution(
                token: bufferedToken,
                hasCompleteFocusedWord: false
            )
        }

        return CommitTokenResolution(
            token: focusedToken,
            hasCompleteFocusedWord: true
        )
    }
    
    private func containsTrigger(_ token: String) -> Bool {
        token.contains { triggerMap.keys.contains($0) }
    }
    
    private func replacementCandidate(for token: String) -> String? {
        guard containsTrigger(token) else {
            return nil
        }
        
        let chars = Array(token)
        for (index, character) in chars.enumerated() where triggerMap.keys.contains(character) {
            let atEnd = index == chars.count - 1
            let nextIsWord = !atEnd && isWordCharacter(chars[index + 1])
            if index == 0 {
                if atEnd || !nextIsWord {
                    return nil
                }
                continue
            }
            
            let previousIsWord = index > 0 && isWordCharacter(chars[index - 1])
            if !previousIsWord || (!nextIsWord && !atEnd) {
                return nil
            }
        }
        
        let replaced = String(chars.map { triggerMap[$0] ?? $0 })
        return replaced == token ? nil : replaced
    }
    
    private func containsScalar(from set: CharacterSet, in text: String) -> Bool {
        text.unicodeScalars.contains { set.contains($0) }
    }

    private func isUppercaseLetter(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { CharacterSet.uppercaseLetters.contains($0) }
    }

    private func isLowercaseLetter(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { CharacterSet.lowercaseLetters.contains($0) }
    }

    private func correctingDoubleInitialUppercase(in token: String) -> String? {
        let chars = Array(token)
        guard chars.count >= 3,
              isUppercaseLetter(chars[0]),
              isUppercaseLetter(chars[1]),
              isLowercaseLetter(chars[2]) else {
            return nil
        }

        var corrected = String(chars[0])
        corrected += String(chars[1]).lowercased()
        corrected += String(chars.dropFirst(2))
        return corrected == token ? nil : corrected
    }
    
    private func isSingleInitialUppercaseAaToken(_ token: String) -> Bool {
        let chars = Array(token)
        guard chars.count == 2, chars[1] == "[" else {
            return false
        }
        return chars[0].unicodeScalars.allSatisfy { CharacterSet.uppercaseLetters.contains($0) }
    }
    
    private func isEnglishContractionToken(_ token: String) -> Bool {
        let normalized = token
            .replacingOccurrences(of: "‘", with: "'")
            .replacingOccurrences(of: "’", with: "'")
            .lowercased()
        let suffixes = ["'s", "'t", "'d", "'l", "'ll", "'re", "'ve", "'m"]

        guard let apostrophe = normalized.lastIndex(of: "'") else {
            return false
        }
        let prefix = normalized[..<apostrophe]
        let suffix = normalized[apostrophe...]
        guard !prefix.isEmpty,
              prefix.unicodeScalars.allSatisfy({ scalar in
                  (65...90).contains(scalar.value) || (97...122).contains(scalar.value)
              }) else {
            return false
        }

        // Real English contractions have an English word before the apostrophe.
        // Requiring that prefix keeps "I'm" and "he'd" intact without stealing
        // Danish shortcuts such as "'l" -> "øl" or "br'd" -> "brød".
        if normalized.hasSuffix("n't") {
            return true
        }
        return suffixes.contains(String(suffix)) && isValidEnglishWord(String(prefix))
    }
    
    private func isPlausibleDanishToken(_ token: String) -> Bool {
        if isEnglishContractionToken(token) {
            return false
        }
        
        if containsScalar(from: .decimalDigits, in: token) {
            return false
        }
        
        let hasLowercase = containsScalar(from: .lowercaseLetters, in: token)
        let hasUppercase = containsScalar(from: .uppercaseLetters, in: token)
        if hasUppercase && !hasLowercase {
            return isSingleInitialUppercaseAaToken(token)
        }
        
        let chars = Array(token)
        for (index, character) in chars.enumerated() where uppercaseTriggers.contains(character) {
            if index != 0 {
                return false
            }
        }
        
        return true
    }
    
    private func isValidDanishWord(_ word: String) -> Bool {
        let range = checker.checkSpelling(
            of: word,
            startingAt: 0,
            language: danishLanguage,
            wrap: false,
            inSpellDocumentWithTag: 0,
            wordCount: nil
        )
        return range.location == NSNotFound
    }

    func capitalizationCorrection(for token: String, sourceLayoutID: String) -> String? {
        guard let corrected = correctingDoubleInitialUppercase(in: token) else {
            return nil
        }

        let isUS = usInputSources.contains(sourceLayoutID)
        let isRussian = sourceLayoutID.localizedCaseInsensitiveContains("Russian") ||
                        sourceLayoutID.hasSuffix(".ru") ||
                        sourceLayoutID.contains(".ru.") ||
                        sourceLayoutID == "ru"

        if isUS {
            guard isLatinWord(token), isValidEnglishWord(corrected) else { return nil }
            return corrected
        }

        if isRussian {
            guard isCyrillicWord(token), isValidRussianWord(corrected) else { return nil }
            return corrected
        }

        return nil
    }
    
    private func replacementForCurrentToken() -> String? {
        replacementForToken(buffer.token)
    }
    
    func replacementForToken(_ token: String) -> String? {
        guard isPlausibleDanishToken(token) else {
            return nil
        }
        guard let candidate = replacementCandidate(for: token) else {
            return nil
        }
        return isValidDanishWord(candidate) ? candidate : nil
    }
    
    private func postKey(_ keyCode: CGKeyCode) {
        let source = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        down?.setIntegerValueField(.eventSourceUserData, value: magicEventTag)
        up?.setIntegerValueField(.eventSourceUserData, value: magicEventTag)
        if down != nil { noteSyntheticKeyDownPosted() }
        down?.post(tap: .cghidEventTap)
        usleep(3000)
        up?.post(tap: .cghidEventTap)
        usleep(3000)
    }
    
    private func postText(_ text: String) {
        guard !text.isEmpty else {
            return
        }
        let source = CGEventSource(stateID: .hidSystemState)
        var utf16 = Array(text.utf16)
        let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
        down?.setIntegerValueField(.eventSourceUserData, value: magicEventTag)
        up?.setIntegerValueField(.eventSourceUserData, value: magicEventTag)
        down?.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
        up?.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
        if down != nil { noteSyntheticKeyDownPosted() }
        down?.post(tap: .cghidEventTap)
        usleep(3000)
        up?.post(tap: .cghidEventTap)
        usleep(3000)
    }
    
    private func replaceToken(replacing token: String, with replacement: String, boundary: String) {
        for _ in token {
            postKey(51) // Delete / Backspace
        }
        postText(replacement + boundary)
        buffer.reset()
    }

    private func replaceContextualPhrase(
        replacing original: String,
        with replacement: String,
        boundary: String
    ) {
        for _ in original {
            postKey(51) // Delete / Backspace
        }
        postText(replacement + boundary)
        buffer.reset()
    }
    
    private static let qwertyToYuken: [Character: Character] = [
        "q": "й", "w": "ц", "e": "у", "r": "к", "t": "е", "y": "н", "u": "г", "i": "ш", "o": "щ", "p": "з", "[": "х", "]": "ъ",
        "a": "ф", "s": "ы", "d": "в", "f": "а", "g": "п", "h": "р", "j": "о", "k": "л", "l": "д", ";": "ж", "'": "э",
        "z": "я", "x": "ч", "c": "с", "v": "м", "b": "и", "n": "т", "m": "ь", ",": "б", ".": "ю", "/": ".",
        "Q": "Й", "W": "Ц", "E": "У", "R": "К", "T": "Е", "Y": "Н", "U": "Г", "I": "Ш", "O": "Щ", "P": "З", "{": "Х", "}": "Ъ",
        "A": "Ф", "S": "Ы", "D": "В", "F": "А", "G": "П", "H": "Р", "J": "О", "K": "Л", "L": "Д", ":": "Ж", "\"": "Э",
        "Z": "Я", "X": "Ч", "C": "С", "V": "М", "B": "И", "N": "Т", "M": "Ь", "<": "Б", ">": "Ю", "?": ",",
        "`": "ё", "~": "Ё",
        "@": "\"", "#": "№", "$": ";", "^": ":", "&": "?",
    ]

    private static let usKeysProducingRussianLetters = Set<Character>([
        "[", "]", ";", "'", ",", ".", "`",
        "{", "}", ":", "\"", "<", ">", "~",
    ])

    private static let yukenToQwerty: [Character: Character] = {
        var map = [Character: Character]()
        for (k, v) in qwertyToYuken {
            map[v] = k
        }
        return map
    }()

    private func translateEnglishToRussian(_ token: String) -> String {
        return String(token.map { Self.qwertyToYuken[$0] ?? $0 })
    }

    private func translateRussianToEnglish(_ token: String) -> String {
        return String(token.map { Self.yukenToQwerty[$0] ?? $0 })
    }

    private func findLayouts() -> (english: String?, russian: String?) {
        let english = cachedEnglishLayoutID ?? "com.apple.keylayout.US"
        let russian = cachedRussianLayoutID ?? "com.apple.keylayout.RussianWin"
        return (english, russian)
    }

    func isValidEnglishWord(_ word: String) -> Bool {
        if word.count == 1 {
            return commonEnglishShortWords.contains(word.lowercased())
        }
        if word.lowercased() == "i" {
            return true
        }
        let range = checker.checkSpelling(
            of: word,
            startingAt: 0,
            language: "en",
            wrap: false,
            inSpellDocumentWithTag: 0,
            wordCount: nil
        )
        return range.location == NSNotFound
    }

    func isValidRussianWord(_ word: String) -> Bool {
        if word.count == 1 {
            return commonRussianShortWords.contains(word.lowercased())
        }
        let range = checker.checkSpelling(
            of: word,
            startingAt: 0,
            language: "ru",
            wrap: false,
            inSpellDocumentWithTag: 0,
            wordCount: nil
        )
        return range.location == NSNotFound
    }

    /// The macOS spell checker accepts any word written in capitals, so "ЬФЛУК" passed as
    /// Russian. Check capitals in lowercase instead.
    /// Two or more capitals ("ЬФЛУКб" from "MAKER,") count as capitals: a plain
    /// capitalized word ("Кут") is checked as typed.
    static func spellingForm(of word: String) -> String {
        isAllUppercaseWord(word) ? word.lowercased() : word
    }

    static func isAllUppercaseWord(_ word: String) -> Bool {
        word.filter { $0.isLetter && $0.isUppercase }.count >= 2
    }

    static func isLettersOnly(_ word: String) -> Bool {
        !word.isEmpty && word.allSatisfy { $0.isLetter }
    }

    private func hasGuesses(for word: String, language: String) -> Bool {
        let range = NSRange(location: 0, length: word.utf16.count)
        let guesses = checker.guesses(forWordRange: range, in: word, language: language, inSpellDocumentWithTag: 0)
        return guesses != nil && !guesses!.isEmpty
    }

    private func isLatinWord(_ word: String) -> Bool {
        word.unicodeScalars.allSatisfy { scalar in
            (65...90).contains(scalar.value) || (97...122).contains(scalar.value)
        }
    }

    private func isASCIIEnglishLetter(_ character: Character) -> Bool {
        guard character.unicodeScalars.count == 1,
              let value = character.unicodeScalars.first?.value else {
            return false
        }
        return (65...90).contains(value) || (97...122).contains(value)
    }

    private func isEnglishLexicalToken(_ word: String) -> Bool {
        let characters = Array(word)
        guard let first = characters.first,
              let last = characters.last,
              isASCIIEnglishLetter(first),
              isASCIIEnglishLetter(last) else {
            return false
        }

        var previousWasApostrophe = false
        for character in characters {
            if isASCIIEnglishLetter(character) {
                previousWasApostrophe = false
                continue
            }
            guard character == "'" || character == "’",
                  !previousWasApostrophe else {
                return false
            }
            previousWasApostrophe = true
        }
        return true
    }

    private func isEnglishLayoutWordToken(_ token: String) -> Bool {
        !token.isEmpty && token.allSatisfy { Self.qwertyToYuken[$0] != nil }
    }

    private func isCyrillicWord(_ word: String) -> Bool {
        !word.isEmpty && word.unicodeScalars.allSatisfy { scalar in
            (0x0400...0x04FF).contains(scalar.value)
        }
    }

    func resolvedSourceLayoutID(for token: String, fallback: String?) -> String? {
        if isCyrillicWord(token) {
            let (_, russianLayoutID) = findLayouts()
            return russianLayoutID ?? fallback
        }
        if isEnglishLayoutWordToken(token) {
            let (englishLayoutID, _) = findLayouts()
            return englishLayoutID ?? fallback
        }
        return fallback
    }

    public struct BilingualResult {
        public let replacement: String
        public let targetLayoutID: String?
        public let sourceLayoutID: String?

        public init(
            replacement: String,
            targetLayoutID: String?,
            sourceLayoutID: String? = nil
        ) {
            self.replacement = replacement
            self.targetLayoutID = targetLayoutID
            self.sourceLayoutID = sourceLayoutID
        }
    }

    public func checkBilingualConversion(for token: String) -> BilingualResult? {
        guard !token.isEmpty else { return nil }
        guard let sourceID = currentInputSourceID() else { return nil }
        return checkBilingualConversion(
            for: token,
            sourceLayoutID: sourceID,
            contextWords: contextHistory.getWords(),
            bundleID: nil,
            logSuppression: false
        )
    }

    func checkBilingualConversion(
        for token: String,
        sourceLayoutID: String,
        contextWords: [String] = [],
        bundleID: String? = nil,
        logSuppression: Bool = false
    ) -> BilingualResult? {
        let effectiveSourceLayoutID = resolvedSourceLayoutID(
            for: token,
            fallback: sourceLayoutID
        ) ?? sourceLayoutID
        guard let candidate = bilingualCandidate(
            for: token,
            sourceLayoutID: effectiveSourceLayoutID,
            contextWords: contextWords
        ), candidate.replacement != token else {
            return nil
        }

        if let suppressionReason = learningStore.suppressionReason(
            mode: "bilingual",
            original: token,
            replacement: candidate.replacement,
            sourceLayoutID: effectiveSourceLayoutID,
            targetLayoutID: candidate.targetLayoutID,
            bundleID: learningLookupBundleID(for: bundleID)
        ) {
            var shouldBypass = isForcedBilingualConversion(
                original: token,
                replacement: candidate.replacement,
                sourceLayoutID: effectiveSourceLayoutID
            )
            if !shouldBypass, suppressionReason == "accepted_word_dictionary" {
                let isUS = usInputSources.contains(effectiveSourceLayoutID)
                let isRussian = effectiveSourceLayoutID.localizedCaseInsensitiveContains("Russian") ||
                                effectiveSourceLayoutID.hasSuffix(".ru") ||
                                effectiveSourceLayoutID.contains(".ru.") ||
                                effectiveSourceLayoutID == "ru"
                
                if isUS {
                    shouldBypass = !isValidEnglishWord(token) && isValidRussianWord(candidate.replacement)
                } else if isRussian {
                    shouldBypass = !isValidRussianWord(token) && isValidEnglishWord(candidate.replacement)
                }
            }
            
            if !shouldBypass {
                if logSuppression {
                    SmartInputEventLog.shared.record(.init(
                        kind: "conversion_suppressed",
                        mode: "bilingual",
                        reason: "learned conversion should not be applied",
                        bundleID: bundleID,
                        sourceLayoutID: effectiveSourceLayoutID,
                        targetLayoutID: candidate.targetLayoutID,
                        original: token,
                        replacement: candidate.replacement,
                        contextBefore: contextWords,
                        suppressionReason: suppressionReason
                    ))
                }
                return nil
            }
        }

        return BilingualResult(
            replacement: candidate.replacement,
            targetLayoutID: candidate.targetLayoutID,
            sourceLayoutID: effectiveSourceLayoutID
        )
    }

    private func isForcedBilingualConversion(
        original: String,
        replacement: String,
        sourceLayoutID: String
    ) -> Bool {
        usInputSources.contains(sourceLayoutID) &&
            original.lowercased() == "rfr" &&
            replacement.lowercased() == "как"
    }

    private func checkBilingualConversion(
        for token: String,
        bundleID: String?,
        logSuppression: Bool
    ) -> BilingualResult? {
        guard !token.isEmpty else { return nil }
        guard let sourceID = currentInputSourceID() else { return nil }
        return checkBilingualConversion(
            for: token,
            sourceLayoutID: sourceID,
            contextWords: contextHistory.getWords(),
            bundleID: bundleID,
            logSuppression: logSuppression
        )
    }

    private func bilingualCandidate(
        for token: String,
        sourceLayoutID: String,
        contextWords: [String]
    ) -> BilingualResult? {
        let exactCandidate = exactBilingualCandidate(
            for: token,
            sourceLayoutID: sourceLayoutID,
            contextWords: contextWords
        )
        guard usInputSources.contains(sourceLayoutID),
              token.last.map(Self.usKeysProducingRussianLetters.contains) == true else {
            return exactCandidate
        }

        if let exactCandidate,
           isValidRussianWord(Self.spellingForm(of: exactCandidate.replacement)) {
            return exactCandidate
        }

        var core = token
        var punctuationSuffix = ""
        while let last = core.last,
              Self.usKeysProducingRussianLetters.contains(last) {
            core.removeLast()
            punctuationSuffix.insert(last, at: punctuationSuffix.startIndex)
            guard !core.isEmpty,
                  let prefixCandidate = exactBilingualCandidate(
                      for: core,
                      sourceLayoutID: sourceLayoutID,
                      contextWords: contextWords
                  ),
                  isValidRussianWord(Self.spellingForm(of: prefixCandidate.replacement)) else {
                continue
            }
            return BilingualResult(
                replacement: prefixCandidate.replacement + punctuationSuffix,
                targetLayoutID: prefixCandidate.targetLayoutID
            )
        }

        return exactCandidate
    }

    private func exactBilingualCandidate(
        for token: String,
        sourceLayoutID: String,
        contextWords: [String]
    ) -> BilingualResult? {
        let isUS = usInputSources.contains(sourceLayoutID)
        let isRussian = sourceLayoutID.localizedCaseInsensitiveContains("Russian") ||
                        sourceLayoutID.hasSuffix(".ru") ||
                        sourceLayoutID.contains(".ru.") ||
                        sourceLayoutID == "ru"
        
        if token.count == 1 {
            return contextualSingleCharacterConversion(
                for: token,
                isUS: isUS,
                isRussian: isRussian,
                contextWords: contextWords
            )
        }

        if token.count < 3 {
            if isUS {
                guard isEnglishLayoutWordToken(token) else { return nil }
                if isLatinWord(token), isValidEnglishWord(token) {
                    return nil
                }
                let translated = translateEnglishToRussian(token)
                if translated == token {
                    return nil
                }
                guard isCyrillicWord(translated) else { return nil }
                if commonRussianShortWords.contains(translated.lowercased()) && isValidRussianWord(translated) {
                    let (_, russianLayoutID) = findLayouts()
                    return BilingualResult(replacement: translated, targetLayoutID: russianLayoutID)
                }
            } else if isRussian {
                guard isCyrillicWord(token) else { return nil }
                if isValidRussianWord(token) {
                    return nil
                }
                let translated = translateRussianToEnglish(token)
                if translated == token {
                    return nil
                }
                guard isEnglishLexicalToken(translated) else { return nil }
                if commonEnglishShortWords.contains(translated.lowercased()) && isValidEnglishWord(translated) {
                    let (englishLayoutID, _) = findLayouts()
                    return BilingualResult(replacement: translated, targetLayoutID: englishLayoutID)
                }
            }
            return nil
        }
        
        if isUS {
            guard isEnglishLayoutWordToken(token) else { return nil }
            if isLatinWord(token), isValidEnglishWord(token) {
                return nil
            }
            // "MAKER," is an English word followed by a comma, even though "," is "б".
            let letterCore = token.trimmingCharacters(in: CharacterSet.letters.inverted)
            if letterCore != token, letterCore.count >= 2,
               isLatinWord(letterCore), isValidEnglishWord(letterCore) {
                return nil
            }
            
            let rawTranslated = translateEnglishToRussian(token)
            let translated = correctingDoubleInitialUppercase(in: rawTranslated) ?? rawTranslated
            guard isCyrillicWord(translated) else { return nil }
            let isWord = isValidRussianWord(Self.spellingForm(of: translated))
            let isLikelyWord = token.count >= 4 &&
                               !Self.isAllUppercaseWord(token) &&
                               Self.isLettersOnly(token) &&
                               hasGuesses(for: translated, language: "ru") &&
                               !hasGuesses(for: token, language: "en")
            
            if isWord || isLikelyWord {
                let (_, russianLayoutID) = findLayouts()
                return BilingualResult(replacement: translated, targetLayoutID: russianLayoutID)
            }
        } else if isRussian {
            guard isCyrillicWord(token) else { return nil }
            if isValidRussianWord(token) {
                return nil
            }
            
            let rawTranslated = translateRussianToEnglish(token)
            let translated = correctingDoubleInitialUppercase(in: rawTranslated) ?? rawTranslated
            guard isEnglishLexicalToken(translated) else { return nil }
            let isWord = isValidEnglishWord(Self.spellingForm(of: translated))
            let isLikelyWord = token.count >= 4 &&
                               !Self.isAllUppercaseWord(token) &&
                               hasGuesses(for: translated, language: "en") &&
                               !hasGuesses(for: token, language: "ru")
            
            if isWord || isLikelyWord {
                let (englishLayoutID, _) = findLayouts()
                return BilingualResult(replacement: translated, targetLayoutID: englishLayoutID)
            }
        }
        
        return nil
    }

    private func contextualSingleCharacterConversion(
        for token: String,
        isUS: Bool,
        isRussian: Bool,
        contextWords: [String]
    ) -> BilingualResult? {
        guard (isUS && !isValidEnglishWord(token)) ||
              (isRussian && !isValidRussianWord(token)),
              let candidate = deferredShortTokenConversion(
                  for: token,
                  separator: " ",
                  sourceLayoutID: isUS ? "com.apple.keylayout.US" : "com.apple.keylayout.RussianWin"
              ),
              contextStronglySuggests(candidate.targetLanguage, in: contextWords) else {
            return nil
        }

        return BilingualResult(
            replacement: candidate.replacement,
            targetLayoutID: candidate.targetLayoutID
        )
    }

    func contextualPhraseConversion(
        precedingToken: String,
        separator: String,
        precedingSourceLayoutID: String,
        followingOriginal: String,
        followingReplacement: String,
        followingTargetLayoutID: String?
    ) -> ContextualPhraseConversion? {
        let candidate = precedingToken.split(separator: " ").reduce(nil) { previous, token in
            chained(previous, with: deferredShortTokenConversion(
                for: String(token),
                separator: separator,
                sourceLayoutID: precedingSourceLayoutID
            ))
        }
        guard let candidate else { return nil }

        return contextualPhraseConversion(
            candidate: candidate,
            followingOriginal: followingOriginal,
            followingReplacement: followingReplacement,
            followingTargetLayoutID: followingTargetLayoutID
        )
    }

    private func contextualPhraseConversion(
        candidate: DeferredShortTokenConversion,
        followingOriginal: String,
        followingReplacement: String,
        followingTargetLayoutID: String?
    ) -> ContextualPhraseConversion? {
        guard followingReplacement.count >= 2,
              detectLanguage(of: followingReplacement) == candidate.targetLanguage else {
            return nil
        }

        let conversionConfirmsLanguage = candidate.targetLayoutID != nil &&
            followingTargetLayoutID == candidate.targetLayoutID
        let wordConfirmsLanguage: Bool
        switch candidate.targetLanguage {
        case .russian:
            wordConfirmsLanguage = isValidRussianWord(followingReplacement)
        case .english:
            wordConfirmsLanguage = isValidEnglishWord(followingReplacement)
        case .unknown:
            wordConfirmsLanguage = false
        }

        guard conversionConfirmsLanguage || wordConfirmsLanguage else {
            return nil
        }

        let original = candidate.original + candidate.separator + followingOriginal
        let replacement = candidate.replacement + candidate.separator + followingReplacement
        guard learningStore.suppressionReason(
            mode: "bilingual_context",
            original: original,
            replacement: replacement,
            sourceLayoutID: candidate.sourceLayoutID,
            targetLayoutID: candidate.targetLayoutID,
            bundleID: learningLookupBundleID(for: candidate.bundleID)
        ) == nil else {
            return nil
        }

        return ContextualPhraseConversion(
            original: original,
            replacement: replacement,
            precedingReplacement: candidate.replacement,
            targetLayoutID: candidate.targetLayoutID
        )
    }

    /// Short words in a row ("b z yt", "и я не") wait together for the word that confirms them.
    private func chained(
        _ previous: DeferredShortTokenConversion?,
        with next: DeferredShortTokenConversion?
    ) -> DeferredShortTokenConversion? {
        guard let previous, let next,
              previous.sourceLayoutID == next.sourceLayoutID,
              previous.targetLanguage == next.targetLanguage else { return next }
        let words = previous.original.split(whereSeparator: \.isWhitespace).map(String.init)
        // A real word in the typed language ends the run: only the nearest one is in doubt then.
        guard words.count < 4, let last = words.last,
              !(next.targetLanguage == .russian ? isValidEnglishWord(last) : isValidRussianWord(last)) else {
            return next
        }
        return DeferredShortTokenConversion(
            original: previous.original + previous.separator + next.original,
            replacement: previous.replacement + previous.separator + next.replacement,
            separator: next.separator,
            sourceLayoutID: next.sourceLayoutID,
            bundleID: next.bundleID,
            targetLayoutID: next.targetLayoutID,
            targetLanguage: next.targetLanguage
        )
    }

    private func deferredShortTokenConversion(
        for token: String,
        separator: String,
        sourceLayoutID: String,
        bundleID: String? = nil
    ) -> DeferredShortTokenConversion? {
        guard (1...3).contains(token.count),
              !separator.isEmpty,
              separator.unicodeScalars.allSatisfy({ CharacterSet.whitespaces.contains($0) }) else {
            return nil
        }

        let isUS = usInputSources.contains(sourceLayoutID)
        let isRussian = sourceLayoutID.localizedCaseInsensitiveContains("Russian") ||
                        sourceLayoutID.hasSuffix(".ru") ||
                        sourceLayoutID.contains(".ru.") ||
                        sourceLayoutID == "ru"

        if isUS {
            guard isLatinWord(token) else { return nil }
            let translated = translateEnglishToRussian(token)
            guard translated != token,
                  isCyrillicWord(translated),
                  isPlausibleContextualShortWord(translated, language: .russian) else {
                return nil
            }
            let (_, russianLayoutID) = findLayouts()
            let candidate = DeferredShortTokenConversion(
                original: token,
                replacement: translated,
                separator: separator,
                sourceLayoutID: sourceLayoutID,
                bundleID: bundleID,
                targetLayoutID: russianLayoutID,
                targetLanguage: .russian
            )
            // A standalone-token undo is checked by checkBilingualConversion.
            // Keep the deferred candidate: the following word supplies new
            // evidence, and that phrase has its own bilingual_context undo key.
            return candidate
        }

        if isRussian {
            guard isCyrillicWord(token) else { return nil }
            let translated = translateRussianToEnglish(token)
            guard translated != token,
                  isLatinWord(translated),
                  isPlausibleContextualShortWord(translated, language: .english) else {
                return nil
            }
            let (englishLayoutID, _) = findLayouts()
            let candidate = DeferredShortTokenConversion(
                original: token,
                replacement: translated,
                separator: separator,
                sourceLayoutID: sourceLayoutID,
                bundleID: bundleID,
                targetLayoutID: englishLayoutID,
                targetLanguage: .english
            )
            return candidate
        }

        return nil
    }

    private func learningLookupBundleID(for bundleID: String?) -> String? {
        guard smartInputLearningScope == .perApplication,
              let bundleID,
              !bundleID.isEmpty else {
            return nil
        }
        return bundleID
    }

    private func isPlausibleContextualShortWord(_ word: String, language: WordLanguage) -> Bool {
        if word.count <= 2 {
            switch language {
            case .russian:
                return commonRussianShortWords.contains(word.lowercased()) && isValidRussianWord(word)
            case .english:
                return commonEnglishShortWords.contains(word.lowercased()) && isValidEnglishWord(word)
            case .unknown:
                return false
            }
        }

        switch language {
        case .russian:
            return isValidRussianWord(word)
        case .english:
            return isValidEnglishWord(word)
        case .unknown:
            return false
        }
    }

    private func contextStronglySuggests(_ language: WordLanguage, in words: [String]) -> Bool {
        var targetCount = 0
        var opposingCount = 0

        for word in words.suffix(8) {
            let detected = detectLanguage(of: word)
            if detected == language {
                targetCount += 1
            } else if detected != .unknown {
                opposingCount += 1
            }
        }

        return targetCount >= 2 && targetCount >= opposingCount + 1
    }

    private func recordAcceptedTypedWord(
        _ word: String,
        layoutID: String?,
        bundleID: String?,
        replacingLastContextWord: Bool = false
    ) {
        storeContextWord(word, replacingLast: replacingLastContextWord)

        let outcome = learningStore.recordAcceptedWord(
            word,
            layoutID: layoutID,
            bundleID: bundleID
        )
        if outcome.wasPromoted {
            SmartInputEventLog.shared.record(.init(
                kind: "accepted_word_promoted",
                mode: "bilingual",
                reason: "word was typed repeatedly without conversion",
                bundleID: bundleID,
                sourceLayoutID: layoutID,
                original: word,
                contextBefore: getContextHistoryWords(),
                learnedWordCount: outcome.count
            ))
        }
    }

    private func recordReplacementForUndo(
        mode: String,
        reason: String,
        original: String,
        replacement: String,
        boundary: String,
        bundleID: String?,
        originalLayoutID: String?,
        targetLayoutID: String?,
        contextBefore: [String],
        allowsBackspaceUndo: Bool = true
    ) {
        recordTraceAction(
            "replacement_recorded_for_undo",
            bundleID: bundleID,
            sourceLayoutID: originalLayoutID,
            targetLayoutID: targetLayoutID,
            original: original,
            replacement: replacement,
            boundary: boundary,
            details: [
                "mode": mode,
                "reason": reason,
                "allowsBackspaceUndo": String(allowsBackspaceUndo),
                "undoWindowSeconds": String(_smartBilingualUndoDelay),
            ]
        )
        setLastReplacement(LastReplacementInfo(
            mode: mode,
            reason: reason,
            original: original,
            replacement: replacement,
            boundary: boundary,
            timestamp: Date(),
            bundleID: bundleID,
            originalLayoutID: originalLayoutID,
            targetLayoutID: targetLayoutID,
            allowsBackspaceUndo: allowsBackspaceUndo,
            isActive: true,
            boundaryBackspaceConsumed: false
        ))
        lock.lock()
        _erasureWatch = mode == "snippet" ? nil : ReplacementErasureTracker(
            original: original,
            replacement: replacement,
            boundary: boundary,
            bundleID: bundleID,
            startedAt: Date()
        )
        lock.unlock()

        SmartInputEventLog.shared.record(.init(
            kind: "replacement",
            mode: mode,
            reason: reason,
            bundleID: bundleID,
            sourceLayoutID: originalLayoutID,
            targetLayoutID: targetLayoutID,
            original: original,
            replacement: replacement,
            boundary: boundary,
            replacementAgeLimit: _smartBilingualUndoDelay,
            contextBefore: contextBefore
        ))
    }

    static func replacementBackspaceAction(
        mode: String,
        boundary: String,
        boundaryBackspaceConsumed: Bool,
        allowsBackspaceUndo: Bool = true
    ) -> ReplacementBackspaceAction {
        if !allowsBackspaceUndo {
            return .deleteNormally
        }
        if mode == "snippet" {
            if !boundary.isEmpty, !boundaryBackspaceConsumed {
                return .deleteBoundary
            }
            return .undo(deleteBoundary: false)
        }
        return .undo(deleteBoundary: !boundary.isEmpty && !boundaryBackspaceConsumed)
    }

    static func replacementFollowUpAction(
        mode: String,
        boundary: String,
        allowsBackspaceUndo: Bool,
        inputText: String
    ) -> ReplacementFollowUpAction {
        guard mode == "snippet",
              allowsBackspaceUndo,
              boundary.isEmpty,
              inputText.count == 1,
              inputText.unicodeScalars.allSatisfy({
                  !CharacterSet.letters.contains($0) &&
                      !CharacterSet.decimalDigits.contains($0)
              }) else {
            return .deactivate
        }
        return .preserveAsBoundary
    }

    private func preserveReplacementUndo(
        _ last: LastReplacementInfo,
        withBoundary boundary: String
    ) {
        var updated = last
        updated.boundary = boundary
        updated.timestamp = Date()
        updated.boundaryBackspaceConsumed = false
        setLastReplacement(updated)
    }

    private func markReplacementBoundaryBackspaceConsumed(
        _ last: LastReplacementInfo,
        elapsed: Double,
        keyCode: Int64
    ) {
        recordTraceAction(
            "replacement_boundary_deleted_before_undo",
            bundleID: last.bundleID,
            sourceLayoutID: last.originalLayoutID,
            targetLayoutID: last.targetLayoutID,
            original: last.original,
            replacement: last.replacement,
            boundary: last.boundary,
            details: [
                "mode": last.mode,
                "elapsedSeconds": String(elapsed),
                "keyCode": String(keyCode),
            ]
        )
        var updated = last
        updated.boundaryBackspaceConsumed = true
        updated.timestamp = Date()
        setLastReplacement(updated)

        SmartInputEventLog.shared.record(.init(
            kind: "replacement_boundary_backspace",
            mode: last.mode,
            reason: "first backspace after replacement deletes boundary before undo",
            bundleID: last.bundleID,
            sourceLayoutID: last.originalLayoutID,
            targetLayoutID: last.targetLayoutID,
            original: last.original,
            replacement: last.replacement,
            boundary: last.boundary,
            keyCode: keyCode,
            bufferBefore: getBufferToken(),
            elapsedSinceReplacement: elapsed,
            replacementAgeLimit: _smartBilingualUndoDelay
        ))
    }

    private func performReplacementUndo(
        _ last: LastReplacementInfo,
        elapsed: Double,
        keyCode: Int64,
        deleteBoundary: Bool,
        restoreBoundary: Bool = false,
        reason: String = "backspace within undo window"
    ) {
        recordTraceAction(
            "replacement_undo_started",
            bundleID: last.bundleID,
            sourceLayoutID: last.originalLayoutID,
            targetLayoutID: last.targetLayoutID,
            original: last.original,
            replacement: last.replacement,
            boundary: last.boundary,
            details: [
                "mode": last.mode,
                "elapsedSeconds": String(elapsed),
                "deleteBoundary": String(deleteBoundary),
                "deleteCount": String(last.replacement.count + (deleteBoundary ? last.boundary.count : 0)),
                "keyCode": String(keyCode),
            ]
        )
        deactivateLastReplacement()
        clearErasureWatch()
        recordRejectedConversionIfNeeded(last)
        
        let charsToDeleteCount = last.replacement.count + (deleteBoundary ? last.boundary.count : 0)
        for _ in 0..<charsToDeleteCount {
            postKey(51) // Post Backspace
        }
        
        postText(last.original + (deleteBoundary && restoreBoundary ? last.boundary : ""))
        
        if let originalLayoutID = last.originalLayoutID {
            if let targetLayoutID = last.targetLayoutID {
                layoutMemory?.noteConversion(
                    letters: last.original.count,
                    from: targetLayoutID,
                    to: originalLayoutID
                )
            }
            DispatchQueue.main.async { [weak self] in
                self?.activateInputSourceAndUpdateCache(
                    originalLayoutID,
                    reason: "replacement_undo_original_layout_activated"
                )
            }
        }
        
        buffer.reset()
        editedWordTracker.noteReplacementUndo()

        SmartInputEventLog.shared.record(.init(
            kind: "replacement_undo",
            mode: last.mode,
            reason: reason,
            bundleID: last.bundleID,
            sourceLayoutID: last.originalLayoutID,
            targetLayoutID: last.targetLayoutID,
            original: last.original,
            replacement: last.replacement,
            boundary: last.boundary,
            keyCode: keyCode,
            bufferAfter: buffer.token,
            elapsedSinceReplacement: elapsed,
            replacementAgeLimit: _smartBilingualUndoDelay,
            suppressionReason: "learned_user_rejection"
        ))
    }

    private func recordRejectedConversionIfNeeded(_ last: LastReplacementInfo) {
        guard last.mode != "snippet" else {
            return
        }
        learningStore.recordRejectedConversion(
            mode: last.mode,
            original: last.original,
            replacement: last.replacement,
            sourceLayoutID: last.originalLayoutID,
            targetLayoutID: last.targetLayoutID,
            bundleID: last.bundleID
        )
    }

    enum WordLanguage {
        case english
        case russian
        case unknown
    }

    func detectLanguage(of word: String) -> WordLanguage {
        let hasCyrillic = word.unicodeScalars.contains { scalar in
            (0x0400...0x04FF).contains(scalar.value)
        }
        let hasLatin = word.unicodeScalars.contains { scalar in
            let val = scalar.value
            return (97...122).contains(val) || (65...90).contains(val)
        }
        if hasCyrillic && !hasLatin { return .russian }
        if hasLatin && !hasCyrillic { return .english }
        return .unknown
    }

    func shouldSwitchLayout(to targetLayoutID: String, replacement: String) -> Bool {
        let targetLang = detectLanguage(of: replacement)
        guard targetLang != .unknown else { return true }
        
        let opposingLang: WordLanguage = (targetLang == .english) ? .russian : .english
        let history = contextHistory.getWords()
        
        // Count opposing words in history
        let opposingCount = history.filter { detectLanguage(of: $0) == opposingLang }.count
        if opposingCount == 0 {
            return true
        }
        
        // Check if last word in history is also of target language (making it 2 consecutive target words)
        if let lastWord = history.last, detectLanguage(of: lastWord) == targetLang {
            return true
        }
        
        return false
    }

    // MARK: - Spelling Autocorrect helpers
    
    public func isMisspelled(
        _ word: String,
        language: String,
        layoutID: String?,
        bundleID: String? = nil
    ) -> Bool {
        if word.count <= 1 {
            return false
        }
        
        let normalized = word.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        
        // 1. Check if word is accepted in our learning store
        if learningStore.isWordAccepted(
            normalized,
            layoutID: layoutID,
            bundleID: learningLookupBundleID(for: bundleID)
        ) {
            return false
        }
        
        // 2. Check common short words list
        if language == "en" && commonEnglishShortWords.contains(normalized) {
            return false
        }
        if language == "ru" && commonRussianShortWords.contains(normalized) {
            return false
        }
        
        // 3. Check spell checker
        let range = checker.checkSpelling(
            of: word,
            startingAt: 0,
            language: language,
            wrap: false,
            inSpellDocumentWithTag: 0,
            wordCount: nil
        )
        return range.location != NSNotFound
    }
    
    public func suggestionsForWord(_ word: String, language: String) -> [String] {
        let range = NSRange(location: 0, length: word.utf16.count)
        return checker.guesses(forWordRange: range, in: word, language: language, inSpellDocumentWithTag: 0) ?? []
    }
    
    private func replaceAutoCorrectedWord(original: String, autocorrected: String, replacement: String, boundary: String) {
        let charsToDeleteCount = autocorrected.count + boundary.count
        for _ in 0..<charsToDeleteCount {
            postKey(51) // Backspace
        }
        postText(replacement + boundary)
        
        if let last = getLastReplacement() {
            recordReplacementForUndo(
                mode: last.mode,
                reason: "user selected alternative suggestion '\(replacement)'",
                original: original,
                replacement: replacement,
                boundary: boundary,
                bundleID: last.bundleID,
                originalLayoutID: last.originalLayoutID,
                targetLayoutID: last.targetLayoutID,
                contextBefore: getContextHistoryWords()
            )
        }
    }
}

public struct SpellingSuggestionContext: Sendable {
    public let originalWord: String
    public let suggestions: [String]
    public let selectCallback: @Sendable (String) -> Void
    
    public init(originalWord: String, suggestions: [String], selectCallback: @escaping @Sendable (String) -> Void) {
        self.originalWord = originalWord
        self.suggestions = suggestions
        self.selectCallback = selectCallback
    }
}

@testable import LayoutPilotCore
import XCTest

@MainActor
final class ReplacementRejectionTests: XCTestCase {
    private func makeStore() -> SmartInputLearningStore {
        SmartInputLearningStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("learning.json"))
    }

    // MARK: Conversions that should not happen

    func testCapitalWordWithTrailingPunctuationIsNotConverted() {
        let service = SmartInputService(learningStore: makeStore())
        // Logged on 15.12.2026: "MAKER," -> "ЬФЛУКб".
        XCTAssertNil(service.checkBilingualConversion(
            for: "MAKER,",
            sourceLayoutID: "com.apple.keylayout.US"
        ))
        XCTAssertNil(service.checkBilingualConversion(
            for: "maker,",
            sourceLayoutID: "com.apple.keylayout.US"
        ))
    }

    func testCapitalNonsenseIsNotConverted() {
        let service = SmartInputService(learningStore: makeStore())
        XCTAssertNil(service.checkBilingualConversion(
            for: "QWXZV",
            sourceLayoutID: "com.apple.keylayout.US"
        ))
    }

    func testWrongLayoutWordsStillConvert() {
        let service = SmartInputService(learningStore: makeStore())
        XCTAssertEqual(service.checkBilingualConversion(
            for: "ghbdtn,",
            sourceLayoutID: "com.apple.keylayout.US"
        )?.replacement, "привет,")
        XCTAssertEqual(service.checkBilingualConversion(
            for: "ye;yj",
            sourceLayoutID: "com.apple.keylayout.US"
        )?.replacement, "нужно")
    }

    func testSpellingFormLowersShoutedWordsOnly() {
        XCTAssertEqual(SmartInputService.spellingForm(of: "ЬФЛУКб"), "ьфлукб")
        XCTAssertEqual(SmartInputService.spellingForm(of: "ПРИВЕТ"), "привет")
        XCTAssertEqual(SmartInputService.spellingForm(of: "Кут"), "Кут")
        XCTAssertEqual(SmartInputService.spellingForm(of: "нужно"), "нужно")
    }

    // MARK: Rejections

    func testOneRejectionSuppressesConversion() {
        let store = makeStore()
        store.recordRejectedConversion(
            mode: "bilingual",
            original: "Ren",
            replacement: "Кут",
            sourceLayoutID: "com.apple.keylayout.ABC",
            targetLayoutID: "com.apple.keylayout.RussianWin",
            bundleID: "app.zen-browser.zen"
        )
        // Global learning (the default) looks up without an application.
        for bundleID in ["app.zen-browser.zen", nil] {
            XCTAssertEqual(store.suppressionReason(
                mode: "bilingual",
                original: "ren",
                replacement: "кут",
                sourceLayoutID: "com.apple.keylayout.ABC",
                targetLayoutID: "com.apple.keylayout.RussianWin",
                bundleID: bundleID
            ), "user_rejected_conversion")
        }
    }

    func testOneUndoOfAWordTheUserTypesIsNotEnough() {
        let store = makeStore()
        let service = SmartInputService(learningStore: store)
        for _ in 0..<5 {
            store.recordAcceptedWord("меня", layoutID: "com.apple.keylayout.RussianWin", bundleID: nil)
        }
        func reject() {
            store.recordRejectedConversion(
                mode: "bilingual",
                original: "vtyz",
                replacement: "меня",
                sourceLayoutID: "com.apple.keylayout.US",
                targetLayoutID: "com.apple.keylayout.RussianWin",
                bundleID: "com.openai.codex"
            )
        }
        // Logged on 15.12.2026: one undo on 04.12 blocked "vtyz" -> "меня".
        reject()
        XCTAssertEqual(service.checkBilingualConversion(
            for: "vtyz",
            sourceLayoutID: "com.apple.keylayout.US"
        )?.replacement, "меня")
        reject()
        XCTAssertNil(service.checkBilingualConversion(
            for: "vtyz",
            sourceLayoutID: "com.apple.keylayout.US"
        ))
    }

    // MARK: Late erasure

    func testErasingReplacementAfterTypingMoreThenRetypingIsRejection() {
        let now = Date()
        // "MAKER," -> "ЬФЛУКб " then "Re" typed, then everything erased.
        var tracker = SmartInputService.ReplacementErasureTracker(
            original: "MAKER,",
            replacement: "ЬФЛУКб",
            boundary: " ",
            bundleID: "app.zen-browser.zen",
            startedAt: now
        )
        tracker.noteTypedCharacter()
        tracker.noteTypedCharacter()
        var erasedAt: Int?
        for index in 1...9 where tracker.noteBackspace(at: now) {
            erasedAt = index
        }
        XCTAssertEqual(erasedAt, 9)
        XCTAssertTrue(tracker.isRetype(of: "MAKER,"))
        XCTAssertTrue(tracker.isRetype(of: "maker,"))
        XCTAssertFalse(tracker.isRetype(of: "MAKE"))
    }

    func testPartialErasureIsNotRejection() {
        let now = Date()
        var tracker = SmartInputService.ReplacementErasureTracker(
            original: "ren",
            replacement: "кут",
            boundary: " ",
            bundleID: nil,
            startedAt: now
        )
        tracker.noteTypedCharacter()
        for _ in 0..<3 {
            XCTAssertFalse(tracker.noteBackspace(at: now))
        }
        XCTAssertFalse(tracker.isErased)
        XCTAssertFalse(tracker.isRetype(of: "ren"))
    }

    func testErasureWatchExpires() {
        let now = Date()
        let tracker = SmartInputService.ReplacementErasureTracker(
            original: "ren",
            replacement: "кут",
            boundary: " ",
            bundleID: nil,
            startedAt: now
        )
        XCTAssertFalse(tracker.isExpired(at: now.addingTimeInterval(10)))
        XCTAssertTrue(tracker.isExpired(at: now.addingTimeInterval(31)))
    }

    // MARK: Globe

    func testGlobeUndoesOnlyFreshBilingualReplacement() {
        func check(
            mode: String = "bilingual",
            isActive: Bool = true,
            elapsed: TimeInterval = 1,
            sameApplication: Bool = true
        ) -> Bool {
            SmartInputService.shouldUndoReplacementOnGlobe(
                mode: mode,
                isActive: isActive,
                allowsBackspaceUndo: true,
                elapsed: elapsed,
                undoWindow: 3,
                sameApplication: sameApplication
            )
        }
        XCTAssertTrue(check())
        XCTAssertTrue(check(mode: "bilingual_context"))
        XCTAssertFalse(check(mode: "snippet"))
        XCTAssertFalse(check(isActive: false))
        XCTAssertFalse(check(elapsed: 4))
        XCTAssertFalse(check(sameApplication: false))
    }
}

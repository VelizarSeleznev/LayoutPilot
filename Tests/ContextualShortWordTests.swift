@testable import LayoutPilotCore
import XCTest

@MainActor
final class ContextualShortWordTests: XCTestCase {
    func testRejectedStandaloneLetterStillUsesFollowingWordContext() throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("smart-input-learning.json")
        let store = SmartInputLearningStore(fileURL: storeURL)
        let service = SmartInputService(learningStore: store)

        // A past undo of a letter alone must not veto a later confirmed phrase.
        for _ in 0..<2 {
            store.recordRejectedConversion(
                mode: "bilingual",
                original: "e",
                replacement: "у",
                sourceLayoutID: "com.apple.keylayout.US",
                targetLayoutID: "com.apple.keylayout.RussianWin",
                bundleID: "company.thebrowser.Browser"
            )
        }

        XCTAssertNil(service.checkBilingualConversion(
            for: "e",
            sourceLayoutID: "com.apple.keylayout.US",
            contextWords: ["привет", "как"]
        ))

        for preceding in ["e", "E"] {
            let conversion = service.contextualPhraseConversion(
                precedingToken: preceding,
                separator: " ",
                precedingSourceLayoutID: "com.apple.keylayout.US",
                followingOriginal: "vtyz",
                followingReplacement: "меня",
                followingTargetLayoutID: "com.apple.keylayout.RussianWin"
            )
            XCTAssertEqual(conversion?.original, preceding + " vtyz")
            XCTAssertEqual(conversion?.replacement, preceding == "E" ? "У меня" : "у меня")
        }

        XCTAssertEqual(service.contextualPhraseConversion(
            precedingToken: "e",
            separator: " ",
            precedingSourceLayoutID: "com.apple.keylayout.US",
            followingOriginal: "меня",
            followingReplacement: "меня",
            followingTargetLayoutID: nil
        )?.replacement, "у меня")

        XCTAssertNil(service.contextualPhraseConversion(
            precedingToken: "e",
            separator: " ",
            precedingSourceLayoutID: "com.apple.keylayout.US",
            followingOriginal: "mail",
            followingReplacement: "mail",
            followingTargetLayoutID: nil
        ))
    }

    func testSingleLetterIsRecoveredWhenFollowingWordConfirmsRussianLayout() throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("smart-input-learning.json")
        let service = SmartInputService(learningStore: SmartInputLearningStore(fileURL: storeURL))

        let conversion = service.contextualPhraseConversion(
            precedingToken: "f",
            separator: " ",
            precedingSourceLayoutID: "com.apple.keylayout.US",
            followingOriginal: "rfr",
            followingReplacement: "как",
            followingTargetLayoutID: "com.apple.keylayout.RussianWin"
        )

        XCTAssertEqual(conversion?.original, "f rfr")
        XCTAssertEqual(conversion?.replacement, "а как")
        XCTAssertEqual(conversion?.precedingReplacement, "а")
    }

    private func makeStore() -> SmartInputLearningStore {
        SmartInputLearningStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("smart-input-learning.json"))
    }

    func testSeveralShortWordsInARowAreRecoveredTogether() {
        let service = SmartInputService(learningStore: makeStore())
        func phrase(_ preceding: String, _ following: String, _ replacement: String) -> String? {
            service.contextualPhraseConversion(
                precedingToken: preceding,
                separator: " ",
                precedingSourceLayoutID: "com.apple.keylayout.US",
                followingOriginal: following,
                followingReplacement: replacement,
                followingTargetLayoutID: "com.apple.keylayout.RussianWin"
            )?.replacement
        }
        XCTAssertEqual(phrase("B nfr", ";t", "же"), "И так же")
        XCTAssertEqual(phrase("b z", "yt", "не"), "и я не")
    }

    func testAnOldUndoDoesNotBlockAnEverydayWord() {
        let store = makeStore()
        let service = SmartInputService(learningStore: store)
        let us = "com.apple.keylayout.US", russian = "com.apple.keylayout.RussianWin", app = "com.example.Chat"
        func undo(_ original: String, _ replacement: String) {
            store.recordRejectedConversion(
                mode: "bilingual", original: original, replacement: replacement,
                sourceLayoutID: us, targetLayoutID: russian, bundleID: app
            )
        }
        func converted(_ token: String) -> String? {
            service.checkBilingualConversion(for: token, sourceLayoutID: us, contextWords: [])?.replacement
        }

        undo("nfr", "так")
        undo("nfr", "так")
        XCTAssertNil(converted("nfr"))
        for _ in 0..<60 { _ = store.recordAcceptedWord("так", layoutID: russian, bundleID: app) }
        XCTAssertEqual(converted("nfr"), "так")
        for _ in 0..<3 { undo("nfr", "так") }
        XCTAssertNil(converted("nfr"), "undoing it again and again still wins")
    }

    func testValidEnglishSingleLetterIsNotRewrittenByRussianFollowingWord() throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("smart-input-learning.json")
        let service = SmartInputService(learningStore: SmartInputLearningStore(fileURL: storeURL))

        XCTAssertNil(service.contextualPhraseConversion(
            precedingToken: "a",
            separator: " ",
            precedingSourceLayoutID: "com.apple.keylayout.US",
            followingOriginal: "rfr",
            followingReplacement: "как",
            followingTargetLayoutID: "com.apple.keylayout.RussianWin"
        ))
    }

    func testTwoAndThreeLetterTokensUseTheSameFollowingWordContext() throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("smart-input-learning.json")
        let service = SmartInputService(learningStore: SmartInputLearningStore(fileURL: storeURL))

        let cases = [
            (original: "nj", expected: "то как"),
            (original: "xnj", expected: "что как"),
        ]

        for item in cases {
            let conversion = service.contextualPhraseConversion(
                precedingToken: item.original,
                separator: " ",
                precedingSourceLayoutID: "com.apple.keylayout.US",
                followingOriginal: "rfr",
                followingReplacement: "как",
                followingTargetLayoutID: "com.apple.keylayout.RussianWin"
            )
            XCTAssertEqual(conversion?.replacement, item.expected)
        }
    }

    func testCommonTwoLetterRussianTokensUseFollowingWordContext() throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("smart-input-learning.json")
        let service = SmartInputService(learningStore: SmartInputLearningStore(fileURL: storeURL))

        let cases = [
            (original: "Ye", following: "lkbyyfz", followingReplacement: "длинная", expected: "Ну длинная"),
            (original: "Yb", following: "rfr", followingReplacement: "как", expected: "Ни как"),
            (original: "Jr", following: "rfr", followingReplacement: "как", expected: "Ок как"),
            (original: "Jq", following: "rfr", followingReplacement: "как", expected: "Ой как"),
        ]

        for item in cases {
            let conversion = service.contextualPhraseConversion(
                precedingToken: item.original,
                separator: " ",
                precedingSourceLayoutID: "com.apple.keylayout.US",
                followingOriginal: item.following,
                followingReplacement: item.followingReplacement,
                followingTargetLayoutID: "com.apple.keylayout.RussianWin"
            )
            XCTAssertEqual(conversion?.replacement, item.expected, "failed to recover \(item.original)")
        }
    }

    func testCommonTwoLetterEnglishTokensUseFollowingWordContext() throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("smart-input-learning.json")
        let service = SmartInputService(learningStore: SmartInputLearningStore(fileURL: storeURL))

        let cases = [
            (original: "щл", expected: "ok world"),
            (original: "рш", expected: "hi world"),
        ]

        for item in cases {
            let conversion = service.contextualPhraseConversion(
                precedingToken: item.original,
                separator: " ",
                precedingSourceLayoutID: "com.apple.keylayout.RussianWin",
                followingOriginal: "цщкдв",
                followingReplacement: "world",
                followingTargetLayoutID: "com.apple.keylayout.US"
            )
            XCTAssertEqual(conversion?.replacement, item.expected, "failed to recover \(item.original)")
        }
    }

    func testSingleLetterIsNotRewrittenWithoutMatchingFollowingLanguage() throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("smart-input-learning.json")
        let service = SmartInputService(learningStore: SmartInputLearningStore(fileURL: storeURL))

        XCTAssertNil(service.contextualPhraseConversion(
            precedingToken: "f",
            separator: " ",
            precedingSourceLayoutID: "com.apple.keylayout.US",
            followingOriginal: "hello",
            followingReplacement: "hello",
            followingTargetLayoutID: nil
        ))
    }

    func testContextualRecoveryAlsoWorksFromRussianLayoutToEnglish() throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("smart-input-learning.json")
        let service = SmartInputService(learningStore: SmartInputLearningStore(fileURL: storeURL))

        let conversion = service.contextualPhraseConversion(
            precedingToken: "ш",
            separator: " ",
            precedingSourceLayoutID: "com.apple.keylayout.RussianWin",
            followingOriginal: "цщкдв",
            followingReplacement: "world",
            followingTargetLayoutID: "com.apple.keylayout.US"
        )

        XCTAssertEqual(conversion?.replacement, "i world")
    }

    func testRepeatedUndoSuppressesTheSameContextualPhrase() throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("smart-input-learning.json")
        let store = SmartInputLearningStore(fileURL: storeURL)
        let service = SmartInputService(learningStore: store)

        for _ in 0..<2 {
            store.recordRejectedConversion(
                mode: "bilingual_context",
                original: "f rfr",
                replacement: "а как",
                sourceLayoutID: "com.apple.keylayout.US",
                targetLayoutID: "com.apple.keylayout.RussianWin",
                bundleID: "com.example.Editor"
            )
        }

        XCTAssertNil(service.contextualPhraseConversion(
            precedingToken: "f",
            separator: " ",
            precedingSourceLayoutID: "com.apple.keylayout.US",
            followingOriginal: "rfr",
            followingReplacement: "как",
            followingTargetLayoutID: "com.apple.keylayout.RussianWin"
        ))
    }
}

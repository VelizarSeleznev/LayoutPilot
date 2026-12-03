@testable import LayoutPilotCore
import XCTest

@MainActor
final class StaleLayoutCacheTests: XCTestCase {
    func testRawLetterScriptOverridesStableButStaleCache() {
        // Cache said RussianWin while the keys really produced Latin letters.
        XCTAssertEqual(SmartInputService.staleLayoutCacheScript(
            rawText: "x", mappedText: "ч", secondsSinceCacheChange: 5
        ), .latin)
        XCTAssertEqual(SmartInputService.staleLayoutCacheScript(
            rawText: "ч", mappedText: "x", secondsSinceCacheChange: 5
        ), .cyrillic)
    }

    func testFreshSwitchKeepsPhysicalKeyTranslation() {
        // Raw Unicode may lag right after a confirmed switch.
        XCTAssertNil(SmartInputService.staleLayoutCacheScript(
            rawText: "x", mappedText: "ч", secondsSinceCacheChange: 0.1
        ))
    }

    func testMatchingScriptsAndPunctuationAreLeftAlone() {
        XCTAssertNil(SmartInputService.staleLayoutCacheScript(
            rawText: "x", mappedText: "x", secondsSinceCacheChange: 5
        ))
        XCTAssertNil(SmartInputService.staleLayoutCacheScript(
            rawText: ";", mappedText: "ж", secondsSinceCacheChange: 5
        ))
        XCTAssertNil(SmartInputService.staleLayoutCacheScript(
            rawText: "&", mappedText: "?", secondsSinceCacheChange: 5
        ))
    }
}

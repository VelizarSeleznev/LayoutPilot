@testable import LayoutPilotCore
import XCTest

private let abc = "com.apple.keylayout.ABC"
private let russian = "com.apple.keylayout.RussianWin"
private let start = Date(timeIntervalSince1970: 1_800_000_000)
private let later = start.addingTimeInterval(3_600)

private func type(_ count: Int, _ layout: String, into memory: LayoutMemory, at date: Date = start) {
    for _ in 0..<count { memory.noteLetter(layoutID: layout, now: date) }
}

private func textField(_ label: String?, id: String? = nil, role: String = "AXTextField") -> FocusedField {
    FocusedField(kind: .text, role: role, domIdentifier: id, label: label, pageURL: "https://example.dk/")
}

final class LayoutMemoryTests: XCTestCase {
    private let chat = LayoutContextResolver.application(bundleID: "com.example.Chat")

    func testUnknownPlaceKeepsTheCurrentLayout() {
        XCTAssertNil(LayoutMemory(fileURL: nil).choice(for: chat, now: later))
    }

    func testDominantLayoutWinsOverTheLastWord() {
        let memory = LayoutMemory(fileURL: nil)
        memory.enter(chat)
        type(100, russian, into: memory)
        type(5, abc, into: memory)
        XCTAssertEqual(memory.choice(for: chat, now: start), .layout(abc), "still in the same conversation")
        XCTAssertEqual(memory.choice(for: chat, now: later), .layout(russian))
    }

    func testMixedPlaceKeepsTheLastLayout() {
        let memory = LayoutMemory(fileURL: nil)
        memory.enter(chat)
        type(50, abc, into: memory)
        type(50, russian, into: memory)
        XCTAssertEqual(memory.choice(for: chat, now: later), .layout(russian))
    }

    func testErasedLettersTeachNothing() {
        let memory = LayoutMemory(fileURL: nil)
        memory.enter(chat)
        type(6, russian, into: memory)
        for _ in 0..<6 { memory.noteBackspace(now: start) }
        XCTAssertNil(memory.choice(for: chat, now: start))
        type(6, abc, into: memory)
        XCTAssertEqual(memory.choice(for: chat, now: start), .layout(abc))
    }

    func testConvertedWordCountsForItsNewLayout() {
        let memory = LayoutMemory(fileURL: nil)
        memory.enter(chat)
        type(6, abc, into: memory)
        memory.noteConversion(letters: 6, from: abc, to: russian, now: start)
        XCTAssertEqual(memory.choice(for: chat, now: later), .layout(russian))
    }

    func testManualSwitchWinsUntilTheUserTypes() {
        let memory = LayoutMemory(fileURL: nil)
        let site = LayoutContextResolver.website(host: "example.dk", field: nil)
        let comment = LayoutContextResolver.website(host: "example.dk", field: textField("Comment", role: "AXTextArea"))
        let email = LayoutContextResolver.website(host: "example.dk", field: textField("Email"))
        memory.enter(comment)
        type(50, abc, into: memory)
        memory.enter(site)
        memory.noteManualSwitch(to: russian, now: later)
        XCTAssertEqual(memory.choice(for: comment, now: later), .layout(russian))
        XCTAssertEqual(memory.choice(for: email, now: later), .latin)
        XCTAssertNotEqual(memory.choice(for: chat, now: later), .layout(russian), "another app is not affected")
        memory.enter(comment)
        type(1, abc, into: memory, at: later.addingTimeInterval(1))
        XCTAssertEqual(memory.choice(for: comment, now: later.addingTimeInterval(2)), .layout(abc))
    }

    func testTypingInSpotlightDoesNotCountForTheAppBehindIt() {
        let memory = LayoutMemory(fileURL: nil)
        memory.enter(chat)
        type(20, russian, into: memory)
        memory.pause()
        type(5, "com.apple.keylayout.ABC", into: memory)
        XCTAssertEqual(memory.choice(for: chat, now: start), .layout(russian))
        memory.resume()
        type(5, "com.apple.keylayout.ABC", into: memory)
        XCTAssertEqual(memory.choice(for: chat, now: start), .layout("com.apple.keylayout.ABC"))
    }

    func testSurvivesRestart() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("memory.json")
        let memory = LayoutMemory(fileURL: url)
        memory.enter(chat)
        type(10, russian, into: memory)
        memory.save()
        XCTAssertEqual(LayoutMemory(fileURL: url).choice(for: chat, now: later), .layout(russian))
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testNewAgentStartsWithTheHabitFromOtherAgents() {
        let memory = LayoutMemory(fileURL: nil)
        memory.enter(LayoutContextResolver.application(bundleID: "com.anthropic.claudefordesktop"))
        type(40, russian, into: memory)
        let omp = LayoutContextResolver.agent("omp", paneContextKey: "ghostty#1#omp")
        XCTAssertEqual(memory.choice(for: omp, now: later), .layout(russian))
    }
}

final class LayoutContextResolverTests: XCTestCase {
    private func context(_ field: FocusedField) -> LayoutContext {
        LayoutContextResolver.website(host: "example.dk", field: field)
    }

    func testSignInFieldsAreLatin() {
        for field in [
            textField("USER ID"), textField(nil, id: "userId"), textField(nil, id: "user_name"),
            textField("Bruger-ID"), textField("E-mail"), textField("Логин"), textField("Электронная почта"),
            FocusedField(kind: .secureText, role: "AXTextField", subrole: "AXSecureTextField"),
        ] {
            XCTAssertTrue(context(field).isAlwaysLatin, "\(field)")
        }
        for field in [
            textField("Comment"), textField("Navn"), textField("Search email"),
            textField("Write an email", role: "AXTextArea"),
        ] {
            XCTAssertFalse(context(field).isAlwaysLatin, "\(field)")
        }
    }

    func testUnknownFormFieldPrefersLatinButTextAreaAndSearchDoNot() {
        let memory = LayoutMemory(fileURL: nil)
        XCTAssertEqual(memory.choice(for: context(textField("Navn")), now: later), .latin)
        XCTAssertNil(memory.choice(for: context(textField("Kommentar", role: "AXTextArea")), now: later))
        XCTAssertNil(memory.choice(for: context(textField("Search")), now: later))
    }

    func testFieldsOnOneSiteAreLearnedApart() {
        let memory = LayoutMemory(fileURL: nil)
        let anna = context(textField("Message Anna", role: "AXTextArea"))
        let team = context(textField("Message #team", role: "AXTextArea"))
        memory.enter(anna); type(20, russian, into: memory)
        memory.enter(team); type(20, abc, into: memory)
        XCTAssertEqual(memory.choice(for: anna, now: later), .layout(russian))
        XCTAssertEqual(memory.choice(for: team, now: later), .layout(abc))
    }

    func testGeneratedIdentifiersDoNotSplitAField() {
        XCTAssertEqual(context(textField("Navn", id: ":r1:")), context(textField("Navn", id: ":r27:")))
    }

    func testPasswordScreensAreLatin() {
        XCTAssertTrue(LayoutContextResolver.application(bundleID: "com.apple.loginwindow").isAlwaysLatin)
        XCTAssertTrue(LayoutContextResolver.application(bundleID: "com.apple.SecurityAgentHelper.arm64").isAlwaysLatin)
    }
}

final class TerminalAgentDetectorTests: XCTestCase {
    func testAgentNames() {
        XCTAssertEqual(TerminalAgentDetector.agentName(arguments: ["claude", "--resume"]), "claude")
        XCTAssertEqual(TerminalAgentDetector.agentName(arguments: ["node", "--no-warnings", "/opt/bin/codex.js"]), "codex")
        XCTAssertNil(TerminalAgentDetector.agentName(arguments: ["-zsh"]))
        XCTAssertNil(TerminalAgentDetector.agentName(arguments: ["vim", "claude"]))
    }

    func testFindsForegroundAgentPerTerminal() {
        typealias Process = TerminalAgentDetector.Process
        let processes = [
            Process(pid: 10, parent: 1, group: 10, foregroundGroup: 0, device: -1),
            Process(pid: 11, parent: 10, group: 11, foregroundGroup: 13, device: 5),
            Process(pid: 13, parent: 11, group: 13, foregroundGroup: 13, device: 5),
            Process(pid: 21, parent: 10, group: 21, foregroundGroup: 21, device: 6),
            Process(pid: 31, parent: 1, group: 31, foregroundGroup: 31, device: 7),
        ]
        let terminals = TerminalAgentDetector.terminals(
            under: 10,
            processes: processes,
            deviceName: { "ttys00\($0)" },
            arguments: { $0 == 13 ? ["omp"] : ["-zsh"] }
        )
        XCTAssertEqual(terminals, [.init(name: "ttys005", agent: "omp"), .init(name: "ttys006", agent: nil)])
        XCTAssertEqual(TerminalAgentDetector.focused(among: terminals) { "/dev/ttys005" }?.agent, "omp")
        XCTAssertNil(TerminalAgentDetector.focused(among: terminals) { nil }, "unknown stays unknown")
    }

    func testParsesKernelArgumentBuffer() {
        var buffer: [UInt8] = [2, 0, 0, 0]
        buffer += Array("/bin/x".utf8) + [0, 0, 0] + Array("claude".utf8) + [0] + Array("-c".utf8) + [0] + Array("A=1".utf8) + [0]
        XCTAssertEqual(TerminalAgentDetector.parseArguments(buffer), ["claude", "-c"])
    }
}

final class PhysicalSnippetMatcherTests: XCTestCase {
    private let triggers = ["@@": false, "@tacent": false]

    private func run(
        _ keys: [(String, String)], emptyField: Bool, atWordStart: Bool = true
    ) -> [PhysicalSnippetMatcher.Match] {
        var matcher = PhysicalSnippetMatcher()
        matcher.reset(atWordStart: atWordStart)
        return keys.compactMap { text, us in
            guard case .matched(let match) = matcher.handle(
                text: text, usText: us, triggers: triggers, quotesAreUnlikely: { emptyField }
            ) else { return nil }
            return match
        }
    }

    private let quote = ("\"", "@")

    func testQuotesInAnEmptyFieldExpandAtOnce() {
        XCTAssertEqual(run([quote, quote], emptyField: true), [.init(trigger: "@@", typed: "\"\"", boundary: "")])
    }

    func testQuotesInsideTextNeedASpace() {
        XCTAssertEqual(run([quote, quote], emptyField: false), [])
        XCTAssertEqual(
            run([quote, quote, (" ", " ")], emptyField: false),
            [.init(trigger: "@@", typed: "\"\"", boundary: " ")]
        )
        XCTAssertEqual(run([quote, quote, ("п", "g"), (" ", " ")], emptyField: false), [])
    }

    func testRealQuotationsAreLeftAlone() {
        XCTAssertEqual(run([quote, ("д", "l"), ("а", "f"), quote, (" ", " ")], emptyField: true), [])
        XCTAssertEqual(run([("д", "l"), quote, quote, (" ", " ")], emptyField: false), [])
    }

    func testTriggerWithLettersIsUnambiguous() {
        let keys = [quote, ("е", "t"), ("ф", "a"), ("с", "c"), ("у", "e"), ("т", "n"), ("е", "t")]
        XCTAssertEqual(run(keys, emptyField: false), [.init(trigger: "@tacent", typed: "\"ефсуте", boundary: "")])
    }

    func testPlainWordTriggersAreNotEligible() {
        XCTAssertFalse(PhysicalSnippetMatcher.isEligible("NEXT"))
        XCTAssertTrue(PhysicalSnippetMatcher.isEligible("@@"))
    }
}

@MainActor
final class LearnedLayoutEngineTests: XCTestCase {
    private final class Client: InputSourceClient {
        var current = russian
        func currentInputSourceID() -> String? { current }
        func availableInputSources() -> [InputSourceInfo] {
            [abc, russian].map { InputSourceInfo(sourceID: $0, localizedName: $0) }
        }
        func activateInputSource(withID id: String) throws { current = id }
    }

    private func makeEngine(_ client: Client, _ memory: LayoutMemory) -> LayoutAutomationEngine {
        let store = LayoutPilotStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("configuration.json"))
        store.configuration = LayoutPilotConfiguration(
            automationEnabled: true, defaultAutoSwitchEnabled: true, defaultAutoSwitchTarget: .lastUsed,
            profiles: [InputLayoutProfile(name: "U.S.", inputSourceID: abc)], rules: []
        )
        let engine = LayoutAutomationEngine(
            store: store, inputSourceClient: client, layoutMemory: memory,
            activeContextProvider: { RecentApplicationContext(applicationName: "Zen", bundleID: "app.zen-browser.zen") }
        )
        engine.refreshNow()
        return engine
    }

    func testMitIDUserIDSwitchesToLatinAndChatKeepsRussian() {
        let client = Client()
        let engine = makeEngine(client, LayoutMemory(fileURL: nil))
        engine.focusedFieldChanged(textField("USER ID"), bundleID: "app.zen-browser.zen", requestedAt: Date())
        XCTAssertEqual(client.current, abc)

        client.current = russian
        engine.focusedFieldChanged(textField("USER ID"), bundleID: "app.zen-browser.zen", requestedAt: Date())
        XCTAssertEqual(client.current, russian, "a manual switch in the same field is not fought")
    }

    func testNeverSwitchesAfterTypingStarted() {
        let client = Client()
        let memory = LayoutMemory(fileURL: nil)
        let engine = makeEngine(client, memory)
        let clicked = Date()
        memory.noteLetter(layoutID: russian, now: clicked.addingTimeInterval(0.05))
        engine.focusedFieldChanged(textField("Navn"), bundleID: "app.zen-browser.zen", requestedAt: clicked)
        XCTAssertEqual(client.current, russian)
    }
}

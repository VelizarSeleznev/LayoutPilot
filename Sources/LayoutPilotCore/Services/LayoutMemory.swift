import Foundation

/// The place the user is typing in, as far as choosing a layout is concerned: a web form field,
/// a site, an application or a coding agent's prompt.
public struct LayoutContext: Equatable, Sendable {
    /// Where typing is remembered, from the most specific place to the most general one.
    public var keys: [String]
    /// The site or application visit a manual layout switch stays in force for.
    public var visitKey: String
    /// Sign-in names, email addresses and passwords: always typed in Latin letters.
    public var isAlwaysLatin: Bool
    /// A single-line form field. Unless something is known about it, Latin is the safer guess:
    /// smart input repairs Russian typed on a Latin layout, and nothing repairs the opposite
    /// in a name or an ID.
    public var prefersLatin: Bool

    public init(keys: [String], visitKey: String, isAlwaysLatin: Bool = false, prefersLatin: Bool = false) {
        self.keys = keys
        self.visitKey = visitKey
        self.isAlwaysLatin = isAlwaysLatin
        self.prefersLatin = prefersLatin
    }
}

public enum LayoutChoice: Equatable, Sendable {
    case latin
    case layout(String)
}

/// Remembers which layout the user really types with in each context, and picks one from that.
///
/// Only letters count, per layout and context. Deleted letters are taken back, and a word that
/// smart input converts counts for the layout it was converted to, so words started on the wrong
/// layout do not teach the wrong thing. The typed text itself is never stored.
public final class LayoutMemory: @unchecked Sendable {
    struct Entry: Codable, Equatable {
        var letters: [String: Double] = [:]
        var lastLayout: String
        var lastTyped: Date
    }

    private struct File: Codable {
        var version = 1
        var entries: [String: Entry] = [:]
    }

    /// Fewer letters than this say nothing about a context.
    static let minimumLetters = 3.0
    /// A layout with this share of the letters is what the context is typed in.
    static let dominantShare = 0.85
    /// For this long after typing, a context keeps the layout it was last typed with.
    static let recentInterval: TimeInterval = 10 * 60
    /// Counts are halved at this total, so newer habits outweigh older ones.
    static let letterCap = 400.0
    static let entryLimit = 1_500

    private struct ManualSwitch {
        var context: LayoutContext?
        var layoutID: String
        var at: Date
    }

    private let fileURL: URL?
    private let lock = NSLock()
    private let saveQueue = DispatchQueue(label: "com.velizard.LayoutPilot.layout-memory", qos: .utility)
    private var entries: [String: Entry] = [:]
    private var context: LayoutContext?
    private var lastLetterAt = Date.distantPast
    private var lastLetterLayout: String?
    private var manualSwitch: ManualSwitch?
    private var saveScheduled = false
    /// Spotlight is open over the active context: typing there says nothing about it.
    private var isPaused = false

    public static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LayoutPilot/layout-memory.json")
    }

    /// `nil` keeps everything in memory.
    public init(fileURL: URL?) {
        self.fileURL = fileURL
        if let fileURL,
           let data = try? Data(contentsOf: fileURL),
           let file = try? Self.decoder.decode(File.self, from: data) {
            entries = file.entries
        }
    }

    public var activeContext: LayoutContext? {
        lock.lock(); defer { lock.unlock() }
        return context
    }

    /// Letters typed from now on belong to `context`.
    public func enter(_ context: LayoutContext?) {
        lock.lock(); defer { lock.unlock() }
        guard self.context != context else { return }
        self.context = context
        lastLetterLayout = nil
        isPaused = false
    }

    /// Typing goes to a panel over the active context until `resume` or until the context changes.
    public func pause() {
        lock.lock(); defer { lock.unlock() }
        isPaused = true
        lastLetterLayout = nil
    }

    public func resume() {
        lock.lock(); defer { lock.unlock() }
        isPaused = false
    }

    public func hasTyped(since date: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return lastLetterAt > date
    }

    // MARK: - What the user does

    public func noteLetter(layoutID: String, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        guard !isPaused else { return }
        lastLetterAt = now
        lastLetterLayout = layoutID
        add(1, layoutID: layoutID, now: now)
    }

    /// The last typed letter was deleted.
    public func noteBackspace(now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        guard let lastLetterLayout else { return }
        add(-1, layoutID: lastLetterLayout, now: now)
    }

    /// Smart input turned `letters` typed on one layout into the other one, or undid that.
    public func noteConversion(letters: Int, from sourceID: String, to targetID: String, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        guard !isPaused, sourceID != targetID else { return }
        add(-Double(letters), layoutID: sourceID, now: now)
        add(Double(letters), layoutID: targetID, now: now)
        lastLetterLayout = targetID
    }

    /// The user picked a layout by hand. It wins until they type, and what they type is learned.
    /// `nil` takes the last switch back.
    public func noteManualSwitch(to layoutID: String?, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        guard !isPaused else { return }
        manualSwitch = layoutID.map { ManualSwitch(context: context, layoutID: $0, at: now) }
    }

    // MARK: - Choosing a layout

    /// The layout for `context`, or `nil` when nothing speaks for changing the current one.
    public func choice(for context: LayoutContext, now: Date = Date()) -> LayoutChoice? {
        lock.lock(); defer { lock.unlock() }

        if let manualSwitch, manualSwitch.at > lastLetterAt, let origin = manualSwitch.context {
            if origin.keys == context.keys || (origin.visitKey == context.visitKey && !context.isAlwaysLatin) {
                return .layout(manualSwitch.layoutID)
            }
        }
        if context.isAlwaysLatin { return .latin }

        for (index, key) in context.keys.enumerated() {
            guard let entry = entries[key],
                  let top = entry.letters.max(by: { $0.value < $1.value }) else { continue }
            let total = entry.letters.values.reduce(0, +)
            guard total >= Self.minimumLetters else { continue }

            let last = entry.letters[entry.lastLayout, default: 0] > 0 ? entry.lastLayout : top.key
            if now.timeIntervalSince(entry.lastTyped) < Self.recentInterval { return .layout(last) }
            if top.value / total >= Self.dominantShare { return .layout(top.key) }
            // Mixed typing elsewhere on the site says little about a new form field.
            if index > 0, context.prefersLatin { return .latin }
            return .layout(last)
        }
        return context.prefersLatin ? .latin : nil
    }

    // MARK: - Storage

    private func add(_ letters: Double, layoutID: String, now: Date) {
        guard let context, !context.isAlwaysLatin else { return }
        for key in context.keys {
            guard var entry = entries[key] ?? (letters > 0 ? Entry(lastLayout: layoutID, lastTyped: now) : nil) else {
                continue
            }
            let updated = max(0, entry.letters[layoutID, default: 0] + letters)
            entry.letters[layoutID] = updated > 0 ? updated : nil
            if letters > 0 {
                entry.lastLayout = layoutID
                entry.lastTyped = now
            }
            if entry.letters.values.reduce(0, +) > Self.letterCap {
                entry.letters = entry.letters.mapValues { $0 / 2 }
            }
            entries[key] = entry.letters.isEmpty ? nil : entry
        }
        if entries.count > Self.entryLimit {
            let oldest = entries.sorted { $0.value.lastTyped < $1.value.lastTyped }
            for (key, _) in oldest.prefix(entries.count - Self.entryLimit * 9 / 10) {
                entries[key] = nil
            }
        }
        scheduleSave()
    }

    /// Called with the lock held.
    private func scheduleSave() {
        guard fileURL != nil, !saveScheduled else { return }
        saveScheduled = true
        saveQueue.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.save()
        }
    }

    /// Writes the memory out now, readable by the user only.
    public func save() {
        guard let fileURL else { return }
        lock.lock()
        saveScheduled = false
        let file = File(entries: entries)
        lock.unlock()

        guard let data = try? Self.encoder.encode(file) else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard (try? data.write(to: fileURL, options: .atomic)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

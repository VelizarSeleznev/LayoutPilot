import Foundation

/// The focused element, reduced to what identifies a form field. Never holds its contents.
public struct FocusedField: Equatable, Sendable {
    public var kind: AXFocusedElementKind = .unknown
    public var role: String?
    public var subrole: String?
    public var domIdentifier: String?
    /// The accessible name: a label, title or placeholder.
    public var label: String?
    /// The address of the page the element is in; `nil` outside web content.
    public var pageURL: String?

    public init(
        kind: AXFocusedElementKind = .unknown,
        role: String? = nil,
        subrole: String? = nil,
        domIdentifier: String? = nil,
        label: String? = nil,
        pageURL: String? = nil
    ) {
        self.kind = kind
        self.role = role
        self.subrole = subrole
        self.domIdentifier = domIdentifier
        self.label = label
        self.pageURL = pageURL
    }
}

public enum LayoutContextResolver {
    /// Desktop apps whose main text field is a coding agent's or assistant's prompt.
    static let agentAppBundleIDs: Set<String> = [
        "com.anthropic.claudefordesktop",
        "com.openai.codex",
    ]
    /// Screens that only ever ask for the Mac password.
    static let passwordScreenBundleIDPrefixes = ["com.apple.loginwindow", "com.apple.SecurityAgent"]
    /// What is typed to any agent. A new agent starts with this habit.
    static let agentKey = "agent"

    public static func application(bundleID: String) -> LayoutContext {
        LayoutContext(
            keys: agentAppBundleIDs.contains(bundleID) ? ["app:\(bundleID)", agentKey] : ["app:\(bundleID)"],
            visitKey: "app:\(bundleID)",
            isAlwaysLatin: passwordScreenBundleIDPrefixes.contains { bundleID.hasPrefix($0) }
        )
    }

    public static func agent(_ name: String, paneContextKey: String) -> LayoutContext {
        LayoutContext(keys: ["pane:\(paneContextKey)", "agent:\(name)", agentKey], visitKey: paneContextKey)
    }

    /// `field` is `nil`, or outside any text field, when only the site is known.
    public static func website(host: String, field: FocusedField?) -> LayoutContext {
        let siteKey = "site:\(host)"
        guard let field, field.kind == .text || field.kind == .secureText else {
            return LayoutContext(keys: [siteKey], visitKey: siteKey)
        }
        let isSingleLine = field.role == "AXTextField"
        let isSearch = field.subrole == "AXSearchField" || matches(field, searchExpression)
        return LayoutContext(
            keys: ["\(siteKey) field:\(signature(of: field))", siteKey],
            visitKey: siteKey,
            isAlwaysLatin: field.kind == .secureText
                || (field.role != "AXTextArea" && !isSearch && matches(field, credentialExpression)),
            prefersLatin: isSingleLine && !isSearch
        )
    }

    static func isEmailField(_ field: FocusedField) -> Bool {
        field.kind == .text && field.role != "AXTextArea" && matches(field, emailExpression)
    }

    static func signature(of field: FocusedField) -> String {
        // Frameworks generate identifiers such as ":r12:" anew on every load.
        let identifier = field.domIdentifier.flatMap { id in
            id.contains(where: \.isNumber) ? nil : id
        }
        let label = field.label?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(80)
            .replacingOccurrences(of: "\n", with: " ")
        return [field.role ?? "", identifier ?? "", label ?? ""].joined(separator: "|")
    }

    private static func matches(_ field: FocusedField, _ expression: NSRegularExpression) -> Bool {
        // "userId" and "user_id" read like "user id".
        let identifier = (field.domIdentifier ?? "")
            .replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
            .replacingOccurrences(of: "[_\\-.:]+", with: " ", options: .regularExpression)
        return [identifier, field.label ?? ""].contains { text in
            expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }
    }

    private static let credentialExpression = regex(
        #"\b(user ?-?id|user ?name|bruger ?-?id|brugernavn|log ?in|e-?mail|email|mail ?adresse|password|passcode|adgangskode|kodeord|otp|url|iban|cpr)\b|логин|имя пользователя|эл\. ?почт|электронн\S* почт|парол"#
    )
    private static let emailExpression = regex(#"\b(e-?mail|mail ?adresse)\b|эл\. ?почт|электронн\S* почт"#)
    private static let searchExpression = regex(#"\b(search|søg|søgning|query|find)\b|поиск|найти|искать"#)

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // The patterns are constants, covered by tests.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }
}

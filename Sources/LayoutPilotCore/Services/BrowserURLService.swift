import AppKit
import ApplicationServices
import Foundation

public enum BrowserURLService {
    private static let appleScriptCache = NSCache<NSString, NSAppleScript>()
    private static let appleScriptExecutionLock = NSLock()

    public static func domain(from urlString: String) -> String? {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        return host
    }

    public static func activeURL(for app: NSRunningApplication) -> String? {
        guard let bundleID = app.bundleIdentifier else { return nil }
        
        if let url = getURLUsingAppleScript(bundleID: bundleID) {
            return url
        }
        
        guard AXIsProcessTrusted() else { return nil }
        
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        var windowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowRef) == .success else {
            return nil
        }
        let window = windowRef as! AXUIElement
        
        if bundleID == "com.apple.Safari" {
            return getSafariURL(window)
        } else if isChromiumOrFirefox(bundleID) {
            // Zen shortens the address bar to the domain and can hide it; the page itself
            // always knows its address.
            return webAreaURL(in: window) ?? getChromiumOrFirefoxURL(window)
        }
        
        return nil
    }
    
    private static func getURLUsingAppleScript(bundleID: String) -> String? {
        let scriptSource: String
        if bundleID == "com.apple.Safari" {
            scriptSource = "tell application id \"\(bundleID)\" to return URL of front document"
        } else if bundleID == "com.google.Chrome" ||
                    bundleID == "company.thebrowser.Browser" ||
                    bundleID == "com.microsoft.edgemac" ||
                    bundleID == "com.brave.Browser" {
            scriptSource = "tell application id \"\(bundleID)\" to return URL of active tab of front window"
        } else {
            return nil
        }
        
        return runCachedAppleScript(scriptSource)
    }

    /// Runs one of LayoutPilot's own constant scripts and returns its text result.
    static func runCachedAppleScript(_ scriptSource: String) -> String? {
        appleScriptExecutionLock.lock()
        defer { appleScriptExecutionLock.unlock() }

        let cacheKey = scriptSource as NSString
        let script: NSAppleScript
        if let cached = appleScriptCache.object(forKey: cacheKey) {
            script = cached
        } else {
            guard let compiled = NSAppleScript(source: scriptSource) else { return nil }
            appleScriptCache.setObject(compiled, forKey: cacheKey)
            script = compiled
        }
        var errorInfo: NSDictionary?
        let result = script.executeAndReturnError(&errorInfo)
        if errorInfo != nil {
            return nil
        }
        return result.stringValue
    }
    
    public static func isBrowser(bundleID: String) -> Bool {
        let browsers = Set([
            "com.apple.Safari",
            "com.google.Chrome",
            "company.thebrowser.Browser", // Arc
            "org.mozilla.firefox",
            "com.microsoft.edgemac",
            "com.brave.Browser",
            "app.zen-browser.zen"
        ])
        return browsers.contains(bundleID)
    }
    
    static func isGecko(bundleID: String) -> Bool {
        bundleID == "app.zen-browser.zen" || bundleID == "org.mozilla.firefox"
    }

    private static func isChromiumOrFirefox(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return isBrowser(bundleID: bundleID) && bundleID != "com.apple.Safari"
    }
    
    private static func getSafariURL(_ window: AXUIElement) -> String? {
        // In Safari, the window's AXDocument attribute directly contains the URL of the active tab.
        var docRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &docRef) == .success,
           let docURLString = docRef as? String {
            return docURLString
        }
        
        // Fallback: Traverse window elements
        return findAddressBarURL(window)
    }
    
    private static func getChromiumOrFirefoxURL(_ window: AXUIElement) -> String? {
        return findAddressBarURL(window)
    }
    
    /// The address of the first web page inside `element`, without descending into any page.
    private static func webAreaURL(in element: AXUIElement, depth: Int = 0) -> String? {
        guard depth <= 30 else { return nil }
        var roleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success else {
            return nil
        }
        if roleRef as? String == "AXWebArea" {
            var urlRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &urlRef) == .success else {
                return nil
            }
            let url = (urlRef as? URL)?.absoluteString ?? urlRef as? String
            return url.flatMap { domain(from: $0) == nil ? nil : $0 }
        }
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement] else {
            return nil
        }
        return children.lazy.compactMap { webAreaURL(in: $0, depth: depth + 1) }.first
    }

    private static func findAddressBarURL(_ element: AXUIElement, depth: Int = 0) -> String? {
        if depth > 30 { return nil } // Prevent too deep recursion
        
        var roleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
              let role = roleRef as? String else {
            return nil
        }
        
        // CRITICAL PERFORMANCE OPTIMIZATION:
        // Skip traversing the web content hierarchy entirely.
        // Web pages contain thousands of elements; traversing them will freeze the main thread.
        if role == "AXWebArea" || role == "AXWebView" {
            return nil
        }
        
        if role == "AXTextField" || role == "AXTextArea" {
            var valueRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
               let valStr = valueRef as? String {
                let trimmed = valStr.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.starts(with: "http://") || trimmed.starts(with: "https://") {
                    return trimmed
                }
                // Check if it looks like a domain name (e.g. github.com, google.com)
                if trimmed.contains("."), !trimmed.contains(" "), !trimmed.contains("@"), !trimmed.contains("/") {
                    return "https://" + trimmed
                }
            }
        }
        
        // Traverse children
        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            for child in children {
                if let url = findAddressBarURL(child, depth: depth + 1) {
                    return url
                }
            }
        }
        
        return nil
    }
}

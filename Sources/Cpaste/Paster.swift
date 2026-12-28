import AppKit
import Carbon.HIToolbox
import CpasteCore

@MainActor
enum Paster {
    static var permissionPane: String {
        if #available(macOS 27.3, *) { return "System & App Protection Override" }
        if #available(macOS 27, *) { return "Device Control and Data Access" }
        return "Accessibility"
    }

    // The general check can succeed for just one app. Only use it for general status.
    static var hasAnyAccess: Bool { AXIsProcessTrusted() }

    static func accessOptions(for bundleID: String, prompt: Bool) -> [String: Any] {
        var options: [String: Any] = [:]
        if #available(macOS 27.3, *) {
            options[kAXTrustedCheckOptionTargetBundleIdentifier as String] = bundleID
        }
        if prompt { options["AXTrustedCheckOptionPrompt"] = true }
        return options
    }

    static func hasAccess(to bundleID: String, check: (CFDictionary?) -> Bool = AXIsProcessTrustedWithOptions) -> Bool {
        check(accessOptions(for: bundleID, prompt: false) as CFDictionary)
    }

    static func canPaste(into app: NSRunningApplication?) -> Bool {
        guard let app, !app.isTerminated, app != .current else { return false }
        guard let id = app.bundleIdentifier else {
            if #available(macOS 27.3, *) { return false }
            return hasAnyAccess
        }
        return hasAccess(to: id)
    }

    static func requestDirectPaste(into app: NSRunningApplication? = nil) {
        if #available(macOS 27.3, *) {
            if let app, app != .current, let id = app.bundleIdentifier {
                let options = accessOptions(for: id, prompt: true)
                if AXIsProcessTrustedWithOptions(options as CFDictionary) { return }
            }
            // A request can be delivered without showing a dialog. Keep manual setup reachable.
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        } else {
            AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
    }

    static func write(_ clip: Clip, imageFiles: ImageFiles, to pasteboard: NSPasteboard = .general) throws {
        pasteboard.clearContents()
        switch clip.content {
        case .text(let string):
            pasteboard.setString(string, forType: .string)
        case .link(let url):
            pasteboard.setString(url.absoluteString, forType: .string)
        case .file(let path):
            pasteboard.writeObjects([URL(fileURLWithPath: path) as NSURL])
        case .image(let sha, _, _, _):
            let png = try Data(contentsOf: imageFiles.imageURL(sha256: sha))
            let item = NSPasteboardItem()
            item.setData(png, forType: .png)
            // Some apps only accept TIFF from the clipboard.
            if let tiff = NSImage(data: png)?.tiffRepresentation {
                item.setData(tiff, forType: .tiff)
            }
            pasteboard.writeObjects([item])
        }
    }

    /// Recheck focus and permission after the shelf has released the keyboard.
    static func sendCommandV(to app: NSRunningApplication) {
        guard app == NSWorkspace.shared.frontmostApplication, canPaste(into: app) else { return }
        let source = CGEventSource(stateID: .combinedSessionState)
        for keyDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: keyDown)
            event?.flags = .maskCommand
            if #available(macOS 27.3, *) {
                event?.postToPid(app.processIdentifier)
            } else {
                event?.post(tap: .cgAnnotatedSessionEventTap)
            }
        }
    }
}

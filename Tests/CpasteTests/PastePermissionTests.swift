import AppKit
import Testing
@testable import Cpaste

@MainActor
struct PastePermissionTests {
    @Test func missingDestinationAndCpasteItselfAreCopyOnly() {
        #expect(!Paster.canPaste(into: nil))
        #expect(!Paster.canPaste(into: .current))
    }

    @Test func scopedGrantOnlyAllowsItsOwnTarget() {
        guard #available(macOS 27.3, *) else { return }
        let check: (CFDictionary?) -> Bool = { options in
            let values = options as? [String: Any]
            #expect(values?["AXTrustedCheckOptionPrompt"] == nil)
            return values?[kAXTrustedCheckOptionTargetBundleIdentifier as String] as? String == "com.apple.TextEdit"
        }
        #expect(Paster.hasAccess(to: "com.apple.TextEdit", check: check))
        #expect(!Paster.hasAccess(to: "com.apple.Safari", check: check))
    }

    @Test func explicitRequestNamesOnlyTheDestination() {
        guard #available(macOS 27.3, *) else { return }
        let options = Paster.accessOptions(for: "com.apple.TextEdit", prompt: true)
        #expect(options["AXTrustedCheckOptionPrompt"] as? Bool == true)
        #expect(options[kAXTrustedCheckOptionTargetBundleIdentifier as String] as? String == "com.apple.TextEdit")
    }
}

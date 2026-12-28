import AppKit
import CpasteCore
import Testing
@testable import Cpaste

@MainActor
// Run separately because the modal AppKit event loop owns the main thread.
@Test(.enabled(if: ProcessInfo.processInfo.environment["CPASTE_TEST_SERVICE_UI"] == "1"))
func insertServiceUsesOnlyTheServicePasteboard() throws {
    let app = NSApplication.shared
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    try store.insert(.text("Cpaste service test"), sourceBundleID: nil)
    let settings = AppSettings(defaults: UserDefaults(suiteName: UUID().uuidString)!)
    let panel = PanelController(store: store, settings: settings) { _ in
        Issue.record("Service selection triggered a normal clipboard paste")
    }
    for (key, expected) in [(53, nil), (36, "Cpaste service test")] {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let timer = Timer(timeInterval: 0.25, repeats: false) { _ in
            MainActor.assumeIsolated {
                guard let window = NSApp.modalWindow else { return }
                let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: key == 36 ? "\r" : "\u{1b}", charactersIgnoringModifiers: "",
                    isARepeat: false, keyCode: UInt16(key))!
                NSApp.postEvent(event, atStart: true)
            }
        }
        let timeout = Timer(timeInterval: 3, repeats: false) { _ in
            MainActor.assumeIsolated { NSApp.abortModal() }
            Issue.record("Shelf did not respond to key event")
        }
        for t in [timer, timeout] { RunLoop.main.add(t, forMode: .modalPanel) }
        defer { timer.invalidate(); timeout.invalidate() }
        let before = NSPasteboard.general.changeCount
        var error: NSString?
        panel.insertFromCpaste(board, userData: nil, error: &error)
        #expect(error == nil)
        #expect(board.string(forType: .string) == expected)
        #expect(NSPasteboard.general.changeCount == before)
        #expect(app.modalWindow == nil)
    }
}

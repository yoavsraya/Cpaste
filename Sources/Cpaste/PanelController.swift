import AppKit
import LocalAuthentication
import QuartzCore
import Carbon.HIToolbox
import CpasteCore
import SwiftUI

private final class ShelfPanel: NSPanel {
    // A borderless panel refuses key status by default, and the shelf needs the keyboard.
    override var canBecomeKey: Bool { true }
}

@MainActor
final class PanelController: NSObject, NSWindowDelegate {
    private static let margin: CGFloat = 8

    private let store: ClipStore
    private let settings: AppSettings
    private let model = ShelfModel()
    private let panel: NSPanel
    private let preview: PreviewPanel
    private let onPasted: (Clip) -> Void
    private var serviceText: String?
    private var pasteDestination: NSRunningApplication?
    private var keyMonitor: Any?
    /// The last delete, kept until the shelf closes or another delete replaces it, so Command-Z can undo it.
    private var lastDeleted: DeletedClips?
    /// True while the shelf slides away, when it is still on screen but already closed to the user.
    private var isClosing = false
    private var isAuthenticating = false
    private var unlocks = Unlocks()

    /// `onPasted` runs after a clip was written to the clipboard and before Command-V is sent.
    init(store: ClipStore, settings: AppSettings, onPasted: @escaping (Clip) -> Void) {
        self.store = store
        self.settings = settings
        self.onPasted = onPasted
        // Non-activating, so the app the user came from stays frontmost and receives the paste.
        panel = ShelfPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        preview = PreviewPanel(model: model, imageFiles: store.imageFiles)
        super.init()
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.delegate = self
        let actions = ShelfActions(
            paste: { [weak self] in self?.paste($0) },
            copy: { [weak self] in self?.paste($0, into: .clipboard) },
            open: { [weak self] in self?.open($0) },
            requestDirectPaste: { [weak self] in
                let destination = self?.pasteDestination
                self?.close()
                Paster.requestDirectPaste(into: destination)
            },
            reload: { [weak self] in self?.reload() },
            assign: { [weak self] clips, categoryID in self?.assign(clips, to: categoryID) },
            delete: { [weak self] in self?.delete($0) },
            beginNaming: { [weak self] in self?.beginNaming($0) },
            deleteCategory: { [weak self] category in
                // Deleting a category returns its clips to the open history, so a private one needs proof first.
                self?.afterUnlocking(category, reason: "delete the private category “\(category.name)”") {
                    self?.change("delete the category") { try $0.deleteCategory(id: category.id) }
                }
            },
            recolor: { [weak self] category, colorHex in
                self?.change("recolour the category") { try $0.recolorCategory(id: category.id, to: colorHex) }
            },
            setPrivate: { [weak self] category, isPrivate in
                let update = { self?.change("change the category") { try $0.setCategoryPrivate(id: category.id, to: isPrivate) } }
                if isPrivate {
                    _ = update()
                } else {
                    self?.afterUnlocking(category, reason: "make “\(category.name)” public") { _ = update() }
                }
            },
            showFilter: { [weak self] in self?.show($0) },
            setIcon: { [weak self] category, icon in
                self?.change("set the category icon") { try $0.setCategoryIcon(id: category.id, to: icon) }
            },
            beginEditing: { [weak self] in self?.beginEditing($0) },
            commitEdit: { [weak self] in self?.commitEdit() },
            cancelEdit: { [weak self] in self?.endEditing() },
            compose: { [weak self] in self?.beginComposing() },
            setPinned: { [weak self] clips, isPinned in self?.setPinned(clips, to: isPinned) },
            moveCategory: { [weak self] category, targetID in
                self?.change("move the category") { try $0.moveCategory(id: category.id, toPlaceOf: targetID) }
            },
            moveClip: { [weak self] clip, target in
                self?.change("move the clip") { try $0.moveClip(id: clip.id, toPlaceOf: target.id) }
            },
            merge: { [weak self] in self?.merge($0) },
            copyImageText: { [weak self] in self?.copyImageText(of: $0) },
            showPreview: { [weak self] in
                if self?.preview.isVisible == false { self?.togglePreview() }
            },
            pickColor: { [weak self] in self?.pickColor() }
        )
        panel.contentView = NSHostingView(rootView: ShelfView(model: model, imageFiles: store.imageFiles, actions: actions))
    }

    /// Closes the shelf so every pixel can be reached, then copies the code of the pixel the user clicks.
    func pickColor() {
        if panel.isVisible { close() }
        NSColorSampler().show { color in
            guard let color = color?.usingColorSpace(.sRGB) else { return }
            let code = hexColorCode(red: color.redComponent, green: color.greenComponent, blue: color.blueComponent)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
        }
    }

    /// Opens the shelf with the edit box ready for a new clip.
    func compose() {
        if !panel.isVisible || isClosing { show() }
        beginComposing()
    }

    func toggle() {
        panel.isVisible && !isClosing ? close(animated: true) : show()
    }

    // Services are synchronous. Return only the user's explicit selection on the caller's pasteboard.
    @objc func insertFromCpaste(_ board: NSPasteboard, userData: String?,
                                error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard !model.insertingText, !panel.isVisible, NSApp.modalWindow == nil else {
            error.pointee = "Close the current Cpaste window and try again."
            return
        }
        model.insertingText = true
        defer {
            model.insertingText = false
            serviceText = nil
        }
        show()
        let timeout = Timer(timeInterval: 55, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
        RunLoop.main.add(timeout, forMode: .modalPanel)
        defer { timeout.invalidate() }
        NSApp.runModal(for: panel)
        if panel.isVisible { close() }
        guard let serviceText else { return }
        board.clearContents()
        if !board.setString(serviceText, forType: .string) {
            error.pointee = "Could not return the selected text."
        }
    }

    private func show() {
        model.query = ""
        model.filter = .all
        model.kindFilter = nil
        model.appFilter = nil
        model.order = .shelf
        model.unlocked = unlocks.open()
        model.naming = nil
        model.editor = nil
        model.cardSize = settings.cardSize
        model.position = settings.shelfPosition
        pasteDestination = NSWorkspace.shared.frontmostApplication
        model.canPasteDirectly = model.insertingText || !pastesIntoActiveApp || Paster.canPaste(into: pasteDestination)
        panel.sharingType = settings.showsDuringScreenSharing ? .readOnly : .none
        reload()

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? .zero
        let frame = shelfFrame(in: visible)
        isClosing = false
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.alphaValue = 1
            panel.setFrame(frame, display: true)
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.alphaValue = 0
            panel.setFrame(frame.offsetBy(dx: offscreen.dx, dy: offscreen.dy), display: true)
            panel.makeKeyAndOrderFront(nil)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(frame, display: true)
                panel.animator().alphaValue = 1
            }
        }
        model.focusToken += 1
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return handled ? nil : event
        }
    }

    private func shelfFrame(in visible: NSRect) -> NSRect {
        switch settings.shelfPosition {
        case .bottom:
            return NSRect(x: visible.minX + Self.margin, y: visible.minY + Self.margin,
                          width: visible.width - 2 * Self.margin, height: settings.cardSize.shelfHeight)
        case .right:
            let width = settings.cardSize.drawerWidth
            return NSRect(x: visible.maxX - width - Self.margin, y: visible.minY + Self.margin,
                          width: width, height: visible.height - 2 * Self.margin)
        }
    }

    private func togglePreview() {
        guard !preview.isVisible, let visible = panel.screen?.visibleFrame else { return preview.hide() }
        // The frame is worked out again, because the shelf may still be sliding in.
        preview.show(beside: shelfFrame(in: visible), in: visible, position: settings.shelfPosition, sharingType: panel.sharingType)
    }

    /// How far the shelf travels when it slides in from its screen edge.
    private var offscreen: (dx: CGFloat, dy: CGFloat) {
        settings.shelfPosition == .bottom ? (0, -60) : (60, 0)
    }

    /// `animated` slides the shelf away. A paste closes without it, because the app behind needs the keyboard back at once.
    private func close(animated: Bool = false) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        preview.hide()
        forgetLastDelete()
        if model.insertingText, NSApp.modalWindow === panel { NSApp.stopModal() }
        guard animated, !model.insertingText, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            isClosing = false
            panel.orderOut(nil)
            return
        }
        isClosing = true
        let target = panel.frame.offsetBy(dx: offscreen.dx, dy: offscreen.dy)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.13
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrame(target, display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                // Reopened during the slide, so the shelf must stay.
                guard let self, self.isClosing else { return }
                self.isClosing = false
                self.panel.orderOut(nil)
            }
        })
    }

    func windowDidResignKey(_ notification: Notification) {
        // The Touch ID dialog takes the keyboard, and the shelf must still be there when it is done.
        if !isAuthenticating { close() }
    }

    // MARK: Private categories

    private func show(_ filter: ClipFilter) {
        guard case .category(let id) = filter, let category = model.categories.first(where: { $0.id == id }) else {
            model.filter = filter
            return reload()
        }
        afterUnlocking(category, reason: "show the private category “\(category.name)”") { [weak self] in
            self?.model.filter = filter
            self?.reload()
        }
    }

    /// Takes the keyboard back after the Touch ID dialog, and only then lets a lost keyboard close the shelf again.
    /// The dialog hands the keyboard to the app behind as it goes away, sometimes after its answer has arrived,
    /// so one attempt is not enough. The shelf counts as settled once it has held the keyboard for a moment.
    private func reclaimKeyboard(attempts: Int) {
        panel.makeKeyAndOrderFront(nil)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            if panel.isKeyWindow || attempts <= 1 {
                log.notice("shelf has the keyboard back after Touch ID: \(self.panel.isKeyWindow)")
                isAuthenticating = false
                model.focusToken += 1
            } else {
                reclaimKeyboard(attempts: attempts - 1)
            }
        }
    }

    /// Runs `action` at once for an open category, and after Touch ID or the login password for a locked private one.
    private func afterUnlocking(_ category: ClipCategory, reason: String, _ action: @escaping @MainActor () -> Void) {
        guard category.isPrivate, !model.unlocked.contains(category.id) else { return action() }
        isAuthenticating = true
        let context = LAContext()
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { [weak self] success, error in
            Task { @MainActor in
                guard let self else { return }
                if success {
                    self.unlocks.unlock(category.id)
                    self.model.unlocked.insert(category.id)
                    action()
                } else {
                    log.notice("private category stays locked: \(String(describing: error), privacy: .public)")
                }
                self.reclaimKeyboard(attempts: 8)
            }
        }
    }

    private func reload() {
        do {
            model.categories = try store.categories()
            if case .category(let id) = model.filter, !model.categories.contains(where: { $0.id == id }) {
                model.filter = .all
            }
            model.sourceApps = try store.sourceBundleIDs()
            model.clips = try store.search(model.query, in: model.filter, kind: model.kindFilter,
                                           sourceBundleID: model.appFilter, order: model.order,
                                           hiding: model.lockedCategoryIDs, limit: 200)
            if model.insertingText {
                model.clips.removeAll { $0.content.kind != .text && $0.content.kind != .link }
            }
            model.errorMessage = nil
        } catch {
            log.error("cannot load clips: \(String(describing: error), privacy: .public)")
            model.clips = []
            model.errorMessage = "Cpaste could not read its history. \(error.localizedDescription)"
        }
        model.select(at: 0)
    }

    /// Runs a change to the store and redraws. A failure is shown in the shelf.
    private func change(_ what: String, _ body: (ClipStore) throws -> Void) {
        do {
            try body(store)
            reload()
        } catch {
            log.error("cannot \(what, privacy: .public): \(String(describing: error), privacy: .public)")
            model.errorMessage = "Cpaste could not \(what). \(error.localizedDescription)"
        }
    }

    // MARK: Keyboard

    private func handle(_ event: NSEvent) -> Bool {
        let key = Int(event.keyCode)
        let command = event.modifierFlags.contains(.command)
        if model.editor != nil {
            switch key {
            case kVK_Return where command: commitEdit()
            case kVK_Escape: endEditing()
            default: return false
            }
            return true
        }
        if model.naming != nil {
            switch key {
            case kVK_Return, kVK_ANSI_KeypadEnter: commitName()
            case kVK_Escape: endNaming()
            default: return false
            }
            return true
        }
        if settings.nextCategoryShortcut.matches(event) {
            cycleFilter(by: 1)
            return true
        }
        if settings.previousCategoryShortcut.matches(event) {
            cycleFilter(by: -1)
            return true
        }
        switch key {
        case kVK_LeftArrow: move(by: -1)
        case kVK_RightArrow: move(by: 1)
        case kVK_UpArrow where settings.shelfPosition == .right: move(by: -1)
        case kVK_DownArrow where settings.shelfPosition == .right: move(by: 1)
        case kVK_Return, kVK_ANSI_KeypadEnter: selectedClip.map { paste($0) }
        case kVK_Tab: cycleFilter(by: event.modifierFlags.contains(.shift) ? -1 : 1)
        // In a search, Space is a character of the query.
        case kVK_Space where preview.isVisible || model.query.isEmpty: togglePreview()
        case kVK_Escape where preview.isVisible: preview.hide()
        case kVK_Escape:
            if model.query.isEmpty { close(animated: true) } else { model.query = "" }
        case kVK_ANSI_S where command: showSaveMenu(for: model.selectedClips)
        case kVK_Delete where command: delete(model.selectedClips)
        case kVK_ANSI_Z where command && lastDeleted != nil: undoDelete()
        case kVK_ANSI_J where command: merge(model.selectedClips)
        case kVK_ANSI_C where command && event.modifierFlags.contains(.shift): selectedClip.map(copyImageText)
        case kVK_ANSI_C where command: selectedClip.map { paste($0, into: .clipboard) }
        case kVK_ANSI_O where command: selectedClip.map(open)
        case kVK_ANSI_N where command: beginComposing()
        case kVK_ANSI_E where command: selectedClip.map(beginEditing)
        case kVK_ANSI_R where command: selectedClip.map { beginNaming(.renameClip($0)) }
        case kVK_ANSI_P where command:
            let clips = model.selectedClips
            setPinned(clips, to: !clips.allSatisfy(\.isPinned))
        default:
            guard settings.quickPasteModifier.isHeld(alone: event.modifierFlags),
                  let digit = event.characters(byApplyingModifiers: []).flatMap(Int.init),
                  (1...9).contains(digit), model.clips.indices.contains(digit - 1)
            else { return false }
            paste(model.clips[digit - 1])
        }
        return true
    }

    private var pastesIntoActiveApp: Bool { settings.pasteTarget == .activeApp }

    private var selectedClip: Clip? {
        model.clips.indices.contains(model.selection) ? model.clips[model.selection] : nil
    }

    private func move(by delta: Int) {
        if let moved = movedSelection(from: model.selection, by: delta, count: model.clips.count) {
            model.select(at: moved)
        }
    }

    private func cycleFilter(by delta: Int) {
        // A locked private category is skipped, since Tab should not raise a Touch ID dialog.
        let locked = model.lockedCategoryIDs
        let filters = [ClipFilter.all] + model.categories.filter { !locked.contains($0.id) }.map { .category($0.id) }
        let current = filters.firstIndex(of: model.filter) ?? 0
        model.filter = filters[(current + delta + filters.count) % filters.count]
        reload()
    }

    // MARK: Clips

    private func open(_ clip: Clip) {
        switch clip.content {
        case .text: return
        case .link(let url):
            // Only web addresses are opened, whatever a clip row claims to be.
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
            NSWorkspace.shared.open(url)
        case .file(let path): NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        case .image(let sha, _, _, _): NSWorkspace.shared.open(store.imageFiles.imageURL(sha256: sha))
        }
        close()
    }

    /// Puts the clip on the clipboard and closes. With `.activeApp` it also presses Command-V in the app the user came from.
    private func paste(_ clip: Clip, into target: PasteTarget? = nil) {
        if model.insertingText, target == nil {
            switch clip.content {
            case .text(let text): serviceText = text
            case .link(let url): serviceText = url.absoluteString
            case .image, .file: return
            }
            close()
            return
        }
        do {
            try Paster.write(clip, imageFiles: store.imageFiles)
        } catch {
            log.error("cannot put clip on the clipboard: \(String(describing: error), privacy: .public)")
            model.errorMessage = "That clip could not be copied. \(error.localizedDescription)"
            return
        }
        onPasted(clip)
        close()
        guard (target ?? settings.pasteTarget) == .activeApp, let destination = pasteDestination else { return }
        Task { @MainActor in
            // The previous app needs a moment to become key again before it can take the keystroke.
            try? await Task.sleep(for: .milliseconds(80))
            Paster.sendCommandV(to: destination)
        }
    }

    private func assign(_ clips: [Clip], to categoryID: Int64?) {
        change("save the clips") { try $0.setCategory(clipIDs: clips.map(\.id), to: categoryID) }
    }

    private func delete(_ clips: [Clip]) {
        guard !clips.isEmpty else { return }
        let selection = model.selection
        forgetLastDelete()
        change("delete the clips") { lastDeleted = try $0.delete(clipIDs: clips.map(\.id)) }
        model.selection = movedSelection(from: selection, by: 0, count: model.clips.count) ?? 0
        if let lastDeleted {
            model.undoHint = "Deleted \(lastDeleted.count == 1 ? "1 clip" : "\(lastDeleted.count) clips")    ⌘Z undo"
        }
    }

    private func undoDelete() {
        guard let deleted = lastDeleted else { return }
        lastDeleted = nil
        model.undoHint = nil
        change("bring the clips back") { try $0.restore(deleted) }
    }

    /// After this the last delete cannot be undone, and its image files are removed.
    private func forgetLastDelete() {
        model.undoHint = nil
        guard let deleted = lastDeleted else { return }
        lastDeleted = nil
        do {
            try store.discard(deleted)
        } catch {
            log.error("image files of deleted clips not removed: \(String(describing: error), privacy: .public)")
        }
    }

    private func merge(_ clips: [Clip]) {
        let texts = clips.compactMap(\.editableText)
        guard texts.count > 1 else { return }
        change("merge the clips") { try $0.insert(.text(texts.joined(separator: "\n")), sourceBundleID: nil) }
    }

    private func copyImageText(of clip: Clip) {
        guard let text = clip.imageText, !text.isEmpty else { return }
        // Written without telling the monitor to skip it, so the text is recorded as a new clip.
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        close()
    }

    private func setPinned(_ clips: [Clip], to isPinned: Bool) {
        guard !clips.isEmpty else { return }
        change(isPinned ? "pin the clips" : "unpin the clips") { try $0.setPinned(clipIDs: clips.map(\.id), to: isPinned) }
    }

    private func beginEditing(_ clip: Clip) {
        guard let text = clip.editableText else { return }
        model.naming = nil
        model.editDraft = text
        model.editError = nil
        model.editor = .editing(clip)
        model.focusToken += 1
    }

    private func endEditing() {
        model.editor = nil
        model.focusToken += 1
    }

    /// Opens the edit box empty, to type a new clip by hand.
    private func beginComposing() {
        model.naming = nil
        model.editDraft = ""
        model.editError = nil
        model.editor = .composing
        model.focusToken += 1
    }

    private func commitEdit() {
        guard let editor = model.editor else { return }
        guard !model.editDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if editor == .composing { return endEditing() }
            model.editError = "A clip cannot be empty. Delete it instead."
            return
        }
        do {
            switch editor {
            case .composing:
                let clip = try store.add(text: model.editDraft)
                // A clip typed while a category is open belongs in that category.
                if case .category(let id) = model.filter { try store.setCategory(clipIDs: [clip.id], to: id) }
            case .editing(let clip):
                guard model.editDraft != clip.editableText else { return endEditing() }
                try store.updateText(clipID: clip.id, to: model.editDraft)
            }
        } catch {
            log.error("cannot save the clip: \(String(describing: error), privacy: .public)")
            model.editError = error.localizedDescription
            return
        }
        let selection = editor == .composing ? 0 : model.selection
        endEditing()
        reload()
        model.select(at: movedSelection(from: selection, by: 0, count: model.clips.count) ?? 0)
    }

    // MARK: Categories

    private func showSaveMenu(for clips: [Clip]) {
        guard !clips.isEmpty else { return }
        let menu = NSMenu()
        func add(_ title: String, _ target: SavePick.Target) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: #selector(saveMenuPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = SavePick(clips: clips, target: target)
            return item
        }
        for category in model.categories {
            add(category.name, .category(category.id)).state = clips.allSatisfy { $0.categoryID == category.id } ? .on : .off
        }
        if !model.categories.isEmpty { menu.addItem(.separator()) }
        _ = add("New category…", .newCategory)
        if clips.contains(where: { $0.categoryID != nil }) {
            _ = add("Remove from category", .none)
        }
        let origin = NSPoint(x: 16 + CGFloat(model.selection) * 40, y: panel.frame.height - 60)
        menu.popUp(positioning: nil, at: origin, in: panel.contentView)
    }

    private final class SavePick {
        enum Target { case category(Int64), newCategory, none }
        let clips: [Clip]
        let target: Target
        init(clips: [Clip], target: Target) {
            self.clips = clips
            self.target = target
        }
    }

    @objc private func saveMenuPicked(_ item: NSMenuItem) {
        guard let pick = item.representedObject as? SavePick else { return }
        switch pick.target {
        case .category(let id): assign(pick.clips, to: id)
        case .none: assign(pick.clips, to: nil)
        case .newCategory: beginNaming(.new(assignTo: pick.clips))
        }
    }

    private func beginNaming(_ naming: ShelfModel.Naming) {
        model.nameDraft = switch naming {
        case .new: ""
        case .rename(let category): category.name
        case .renameClip(let clip): clip.title ?? ""
        }
        model.naming = naming
        model.focusToken += 1
    }

    private func endNaming() {
        model.naming = nil
        model.focusToken += 1
    }

    private func commitName() {
        let name = model.nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let naming = model.naming else { return }
        if case .renameClip(let clip) = naming {
            let selection = model.selection
            change("rename the clip") { try $0.rename(clipID: clip.id, to: name) }
            model.select(at: movedSelection(from: selection, by: 0, count: model.clips.count) ?? 0)
            return endNaming()
        }
        guard !name.isEmpty else { return endNaming() }
        let color = CategoryPalette.colors[model.categories.count % CategoryPalette.colors.count].hex
        change("save the category") { store in
            switch naming {
            case .new(let clips):
                let category = try store.createCategory(name: name, colorHex: color)
                try store.setCategory(clipIDs: clips.map(\.id), to: category.id)
            case .rename(let category):
                try store.renameCategory(id: category.id, to: name)
            case .renameClip:
                break
            }
        }
        endNaming()
    }
}

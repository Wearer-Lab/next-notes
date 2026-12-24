import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

/// Puts text into a text field — by default whatever currently has keyboard focus, or,
/// when an `Origin` is supplied, back into the app the dictation started in.
///
/// Two strategies, in order:
/// 1. **Accessibility** — set `kAXSelectedTextAttribute` on the focused element. Clean and
///    instant, and it leaves the pasteboard untouched.
/// 2. **Pasteboard + ⌘V** — works in Electron apps and anything else with a half-hearted
///    AX implementation. The previous pasteboard contents are restored afterwards.
///
/// The catch that makes this non-obvious: **many apps return `.success` from the AX write
/// and then do nothing.** Electron (Cursor, VS Code, Slack, Discord), Chrome, and most
/// terminal emulators all report `kAXSelectedTextAttribute` as settable, accept the write,
/// and silently drop it. So the return value is not evidence of anything — strategy 1 is
/// only trusted when the insertion point can be *observed* to have moved.
///
/// This all works because the HUD is a non-activating panel: focus never leaves the user's
/// target app, so "the focused element" is still their text field.
@MainActor
enum TextInjector {
    /// The app a dictation started in, so its text can be put back there.
    ///
    /// Dictation is not instant: draining, transcribing and cleaning up take seconds, and
    /// the user is free to switch away in the middle. Resolving the target at *insertion*
    /// time — which is all `insert(_:)` can do on its own — then means the text lands
    /// wherever they happen to be looking, or nowhere at all if that is not a text field.
    /// Capturing the app at key-down is what makes "put it where I started" possible.
    struct Origin {
        let app: NSRunningApplication
        let displayName: String

        var isFrontmost: Bool {
            NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
        }
    }

    /// The frontmost app, including Next Notes when a meeting editor has focus.
    /// Capturing our own app matters too: the user can leave Notes or Ask while the
    /// tail is running, and the words still belong in the app where the hold began.
    static func captureOrigin() -> Origin? {
        origin(for: NSWorkspace.shared.frontmostApplication)
    }

    /// Kept separate from the workspace read so the own-app case can be checked
    /// without changing focus or requesting Accessibility in a self-test.
    static func origin(for app: NSRunningApplication?) -> Origin? {
        guard let app else { return nil }
        return Origin(app: app, displayName: app.localizedName ?? app.bundleIdentifier ?? "that app")
    }

    /// Where the text ended up.
    enum Outcome: Equatable {
        case inserted
        /// The hold was canceled during delivery. No later paste or Return is sent;
        /// text may already have landed if cancellation followed the paste itself.
        case superseded
        /// The origin app could not be brought back — it quit, or refused to come forward.
        /// The text is on the clipboard as a rescue, and the previous contents are
        /// deliberately *not* restored: a clipboard the user can paste is the difference
        /// between recoverable and lost.
        case couldNotReturn(appName: String)
        /// The user switched away and has asked for the clipboard in that case. Not a
        /// failure — this is the setting doing what it says.
        case copiedByChoice(appName: String)
    }

    /// Inserts `text`, first returning to the app the dictation started in.
    ///
    /// The common case costs nothing: if the user never left, `origin.isFrontmost` is true
    /// and this takes the same path it always did — the behaviour setting is not even read,
    /// because it only describes what to do about a switch that did not happen.
    @discardableResult
    static func insert(
        _ text: String,
        returningTo origin: Origin?,
        whenSwitched behavior: SwitchAwayBehavior = Settings.shared.switchAwayBehavior,
        whileCurrent: @MainActor () -> Bool = { true }
    ) async -> Outcome {
        guard !text.isEmpty else { return .inserted }
        guard whileCurrent() else { return .superseded }

        if let origin, !origin.isFrontmost {
            switch behavior {
            case .insertWhereFocused:
                Log.inject.info("switched away — inserting at the current caret by preference")

            case .copyToClipboard:
                guard whileCurrent() else { return .superseded }
                Log.inject.info("switched away — copying by preference, leaving \(origin.displayName, privacy: .public) alone")
                leaveOnClipboard(text)
                return .copiedByChoice(appName: origin.displayName)

            case .returnToApp:
                Log.inject.info("switched away — returning to \(origin.displayName, privacy: .public)")
                guard await restoreFocus(to: origin, whileCurrent: whileCurrent) else {
                    guard whileCurrent() else { return .superseded }
                    Log.inject.error("could not return to \(origin.displayName, privacy: .public) — leaving the text on the clipboard")
                    leaveOnClipboard(text)
                    return .couldNotReturn(appName: origin.displayName)
                }
            }
        }

        guard whileCurrent() else { return .superseded }
        guard let placement = await place(text, whileCurrent: whileCurrent) else {
            return .superseded
        }
        guard whileCurrent() else { return .superseded }
        await maybeAutoSend(after: placement, origin: origin, whileCurrent: whileCurrent)
        return .inserted
    }

    /// Brings `origin` back to the front, and waits until it actually is.
    ///
    /// Two mechanisms, because one is not enough. `NSRunningApplication.activate()` is the
    /// polite one, but under macOS's cooperative activation a *background* app often cannot
    /// raise another — and Next Notes is always background here, by design: the HUD is a
    /// non-activating panel precisely so focus never leaves the user's field. So when that
    /// is refused, ask the accessibility API instead, which answers to the Accessibility
    /// grant this app already requires in order to see the hotkey at all.
    ///
    /// Polling rather than trusting the return value: activation is asynchronous, and
    /// pasting into an app that has not finished coming forward puts ⌘V somewhere else.
    private static func restoreFocus(
        to origin: Origin,
        whileCurrent: @MainActor () -> Bool
    ) async -> Bool {
        guard whileCurrent(), !origin.app.isTerminated else { return false }

        origin.app.activate()
        if await waitUntilFrontmost(origin, within: .milliseconds(600), whileCurrent: whileCurrent) {
            return true
        }

        guard whileCurrent() else { return false }
        let element = AXUIElementCreateApplication(origin.app.processIdentifier)
        AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        return await waitUntilFrontmost(origin, within: .milliseconds(400), whileCurrent: whileCurrent)
    }

    /// Event-driven focus wait using `NSWorkspace.didActivateApplicationNotification`
    /// instead of a 25 ms polling loop (Roadmap 03 C2.4).
    private static func waitUntilFrontmost(
        _ origin: Origin,
        within budget: Duration,
        whileCurrent: @MainActor () -> Bool
    ) async -> Bool {
        guard whileCurrent() else { return false }
        if origin.isFrontmost {
            try? await Task.sleep(for: .milliseconds(20))
            return whileCurrent()
        }
        @MainActor
        final class FocusWaitState {
            var resumed = false
            var observer: NSObjectProtocol?
            var timeoutTask: Task<Void, Never>?
            let continuation: CheckedContinuation<Bool, Never>

            init(_ continuation: CheckedContinuation<Bool, Never>) {
                self.continuation = continuation
            }

            func finish(_ result: Bool) {
                guard !resumed else { return }
                resumed = true
                timeoutTask?.cancel()
                timeoutTask = nil
                if let token = observer {
                    NSWorkspace.shared.notificationCenter.removeObserver(token)
                    observer = nil
                }
                continuation.resume(returning: result)
            }
        }

        let targetPID = origin.app.processIdentifier
        let activated = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let state = FocusWaitState(continuation)

            state.observer = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let matched = app?.processIdentifier == targetPID
                Task { @MainActor in
                    let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID
                    if matched || frontmost {
                        state.finish(true)
                    }
                }
            }

            state.timeoutTask = Task { @MainActor in
                try? await Task.sleep(for: budget)
                state.finish(NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID)
            }

            if NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID {
                state.finish(true)
            }
        }
        guard activated, whileCurrent() else { return origin.isFrontmost && whileCurrent() }
        try? await Task.sleep(for: .milliseconds(20))
        return whileCurrent()
    }

    /// The last resort: make the text recoverable rather than lost.
    private static func leaveOnClipboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// A snapshot of the editable selection that was focused when Command Mode began.
    /// Keeping the AX element and range lets us refuse to edit if focus or selection moved
    /// while speech recognition and the model were running.
    struct Selection {
        fileprivate let element: AXUIElement
        fileprivate let range: CFRange
        let text: String
    }

    static func captureSelection() -> Selection? {
        guard let element = focusedElement(),
              let range = selectedRange(of: element),
              range.length > 0,
              let text = selectedText(of: element),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }

        return Selection(element: element, range: range, text: text)
    }

    /// Replaces only the selection captured at command-key down.
    ///
    /// The user may change focus while the model is working. In that case inserting into the
    /// new target would be surprising and destructive, so the edit is abandoned.
    @discardableResult
    static func replace(_ selection: Selection, with text: String) -> Bool {
        guard !text.isEmpty,
              let focused = focusedElement(),
              CFEqual(focused, selection.element),
              let currentRange = selectedRange(of: focused),
              currentRange.location == selection.range.location,
              currentRange.length == selection.range.length,
              selectedText(of: focused) == selection.text
        else { return false }

        insert(text)
        return true
    }

    static func insert(_ text: String) {
        guard !text.isEmpty else { return }

        switch insertViaAccessibility(text) {
        case .inserted:
            Log.inject.info("inserted via AX (\(text.count) chars)")
        case .unverified(let reason):
            Log.inject.info("AX insert not verified (\(reason, privacy: .public)) — pasting")
            Task { @MainActor in
                await insertViaPasteboard(text)
            }
        }
    }

    private enum Placement {
        case accessibility
        case pasteboard
    }

    /// The dictation path: wait for the paste to land before Return can follow it.
    private static func place(
        _ text: String,
        whileCurrent: @MainActor () -> Bool
    ) async -> Placement? {
        switch insertViaAccessibility(text) {
        case .inserted:
            Log.inject.info("inserted via AX (\(text.count) chars)")
            return .accessibility
        case .unverified(let reason):
            Log.inject.info("AX insert not verified (\(reason, privacy: .public)) — pasting")
            guard await insertViaPasteboard(text, whileCurrent: whileCurrent) != nil else {
                return nil
            }
            return .pasteboard
        }
    }

    /// Presses Return after a successful insert, when the setting says to.
    ///
    /// Skipped for Command Mode (`replace`) and for the clipboard-only outcomes, because
    /// those never typed anything. The bundle id is the app the text actually landed in:
    /// the origin captured at key-down, or the frontmost app when the user asked to insert
    /// wherever they are.
    private static func maybeAutoSend(
        after placement: Placement,
        origin: Origin?,
        whileCurrent: @MainActor () -> Bool
    ) async {
        let bundleID: String?
        if let origin, origin.isFrontmost {
            bundleID = origin.app.bundleIdentifier
        } else {
            let front = NSWorkspace.shared.frontmostApplication
            bundleID = front?.bundleIdentifier
        }
        guard Settings.shared.shouldAutoSend(to: bundleID) else { return }

        switch placement {
        case .accessibility:
            try? await Task.sleep(for: .milliseconds(50))
        case .pasteboard:
            break
        }
        guard whileCurrent() else { return }
        postReturn()
        Log.inject.info("auto-send Return in \(bundleID ?? "unknown", privacy: .public)")
    }

    private enum AXOutcome {
        case inserted
        case unverified(String)
    }

    // MARK: - Strategy 1: Accessibility, verified

    private static func insertViaAccessibility(_ text: String) -> AXOutcome {
        guard let element = focusedElement() else {
            return .unverified("no focused element")
        }

        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(
            element,
            kAXSelectedTextAttribute as CFString,
            &settable
        ) == .success, settable.boolValue else {
            return .unverified("selected text not settable")
        }

        // Without a readable insertion point there's no way to tell a real insert from a
        // silently-dropped one, so don't gamble — go straight to the fallback.
        guard let before = selectedRange(of: element) else {
            return .unverified("no readable selection range")
        }

        guard AXUIElementSetAttributeValue(
            element,
            kAXSelectedTextAttribute as CFString,
            text as CFString
        ) == .success else {
            return .unverified("set attribute failed")
        }

        guard let after = selectedRange(of: element) else {
            return .unverified("selection range unreadable after write")
        }

        // Deliberately a *movement* check, not an exact-length check. Falling back after a
        // write that actually landed would paste the text a second time, and a duplicated
        // paragraph is far worse than a missing one. Some apps normalize newlines or run
        // autocorrect, so the caret can legitimately advance by something other than the
        // UTF-16 count — only a completely unmoved selection proves nothing happened.
        let unchanged = after.location == before.location && after.length == before.length
        guard !unchanged else {
            return .unverified("selection unmoved at \(before.location)")
        }

        return .inserted
    }

    private static func focusedElement() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &value
        ) == .success, let value else { return nil }
        return unsafeDowncast(value as AnyObject, to: AXUIElement.self)
    }

    private static func selectedText(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextAttribute as CFString,
            &value
        ) == .success else { return nil }
        return value as? String
    }

    private static func selectedRange(of element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &value
        ) == .success, let value else { return nil }

        let axValue = unsafeDowncast(value as AnyObject, to: AXValue.self)
        guard AXValueGetType(axValue) == .cfRange else { return nil }

        var range = CFRange()
        guard AXValueGetValue(axValue, .cfRange, &range) else { return nil }
        return range
    }

    // MARK: - Strategy 2: Pasteboard + ⌘V

    /// Writes the text to the pasteboard, posts ⌘V, and puts the previous contents back.
    ///
    /// The restore is conditional, and that is the whole point of this function. The 40 /
    /// 80 / 420 ms shape is unchanged — it is the tail half of the "the text lands, then
    /// the clipboard goes back" story — but between the write and the restore the user is
    /// free to press ⌘C, and the old unconditional restore threw their copy away.
    /// `changeCount` is the pasteboard's own generation counter and moves on every write by
    /// anyone, so the restore runs only while the contents are still the ones this function
    /// put there.
    ///
    /// Three of the four arguments exist so `--selftest-dictation-hygiene` can drive this
    /// without a pasteboard of its own and without typing into whatever is focused: a
    /// private `NSPasteboard`, a no-op `postPaste`, and a short `restoreDelay`. The returned
    /// `Task` is the restore, handed back so the test can await it instead of guessing how
    /// long 420 ms is; the two production call sites discard it.
    @discardableResult
    static func insertViaPasteboard(
        _ text: String,
        pasteboard: NSPasteboard = .general,
        postPaste: @MainActor () -> Void = postCommandV,
        restoreDelay: Duration = .milliseconds(420),
        whileCurrent: @MainActor () -> Bool = { true }
    ) async -> Task<Void, Never>? {
        guard whileCurrent() else { return nil }
        let saved = pasteboard.pasteboardItems?.compactMap { item -> [NSPasteboard.PasteboardType: Data] in
            var copy: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { copy[type] = data }
            }
            return copy
        }

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        // Read after the write, not before: this is the generation the restore is allowed
        // to undo, and anything that moves it since belongs to the user.
        let ourGeneration = pasteboard.changeCount

        // Give the target app a moment to observe the new pasteboard generation before
        // ⌘V arrives, or a fast paste can grab the *previous* contents.
        try? await Task.sleep(for: .milliseconds(40))
        guard whileCurrent() else {
            if pasteboard.changeCount == ourGeneration { restore(saved, to: pasteboard) }
            return nil
        }
        postPaste()
        Log.inject.info("pasted (\(text.count) chars)")

        // Long enough for the paste to land, short enough that Return can follow it
        // before the clipboard is restored. The restore itself waits out the rest of
        // the original 500 ms budget in the background.
        try? await Task.sleep(for: .milliseconds(80))
        return Task { @MainActor in
            try? await Task.sleep(for: restoreDelay)
            guard pasteboard.changeCount == ourGeneration else {
                // Something wrote to the pasteboard while the dictated text was on it —
                // almost always the user pressing ⌘C. Their copy is what belongs there.
                Log.inject.info("clipboard changed during the restore window; left it alone")
                return
            }
            restore(saved, to: pasteboard)
        }
    }

    private static func postCommandV() {
        guard let source = CGEventSource(stateID: .privateState) else { return }
        let vKey: CGKeyCode = 9 // kVK_ANSI_V

        guard let down = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: false)
        else { return }

        // Set explicitly rather than inheriting live hardware modifier state — the user may
        // still be resting a finger on something.
        down.flags = .maskCommand
        up.flags = .maskCommand

        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private static func postReturn() {
        guard let source = CGEventSource(stateID: .privateState) else { return }
        let keyCode = CGKeyCode(kVK_Return)

        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        else { return }

        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private static func restore(
        _ saved: [[NSPasteboard.PasteboardType: Data]]?,
        to pasteboard: NSPasteboard
    ) {
        guard let saved, !saved.isEmpty else { return }
        pasteboard.clearContents()
        let items = saved.map { entry -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in entry { item.setData(data, forType: type) }
            return item
        }
        pasteboard.writeObjects(items)
    }
}

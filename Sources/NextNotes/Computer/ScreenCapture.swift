import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

#if canImport(ScreenCaptureKit)
import ScreenCaptureKit
#endif

// MARK: - LLMImage

/// One screenshot, held in memory only.
///
/// Defined here — not in `Formatting/LLM/LLMProvider.swift`, which is owned by another
/// workstream — so the vision providers gain images without a protocol change: each
/// provider file (`OpenRouterLLMProvider.swift`, `OpenAICompatibleLLMProvider.swift`) has
/// its own extension point that accepts this value.
///
/// Privacy contract: an `LLMImage` is never written to disk, never logged, and never
/// uploaded unless `VisionScope.maySend` *and* the per-run `VisionConsentGate` both say
/// so. With the default settings both are off, so a screenshot backs the live working
/// view (P1-1) and goes no further.
struct LLMImage: Sendable {
    /// The capture, downscaled to ≤1280px on the long edge.
    var data: Data
    /// `"image/jpeg"` or `"image/png"`.
    var mimeType: String
    /// Small preview of exactly what would be sent, shown on the per-run consent sheet.
    var thumbnail: Data
    var pixelWidth: Int
    var pixelHeight: Int

    /// `image_url` content part for an OpenAI-compatible chat request, or nil when the
    /// image must not leave the Mac. The fail-closed shape: callers build vision
    /// requests through this, never by hand-rolling a data URL.
    func contentPart(consent: Bool) -> [String: Any]? {
        guard VisionScope.maySend(self, consent: consent) else { return nil }
        return [
            "type": "image_url",
            "image_url": ["url": "data:\(mimeType);base64,\(data.base64EncodedString())"],
        ]
    }
}

// MARK: - VisionScope

/// Which model may be shown a screenshot: set by whoever resolved the planner.
///
/// Mirrors `KnowledgeGraphScope` on purpose. A screenshot of the user's screen is at
/// least as sensitive as the distilled meeting graph, so it gets the same shape: local
/// readers (including the loopback `localServer`, where nothing leaves the machine) may
/// see it; a cloud reader — or an unknown one — only with explicit consent. That consent
/// is twofold: the persistent `visionCloudConsent` switch (off by default) *and* the
/// per-run `VisionConsentGate` sheet showing the thumbnail.
enum VisionScope {
    @TaskLocal static var reader: LLMProviderID?

    static func maySend(_ image: LLMImage?, consent: Bool) -> Bool {
        guard image != nil else { return false }
        return switch reader {
        // `localServer` is a loopback-only server on this same Mac, so it is on-device
        // in the sense that matters here: nothing leaves the machine.
        case .appLLM, .appleFoundation, .localServer: true
        case .openRouter, nil: consent
        }
    }
}

// MARK: - VisionConsentGate

/// What the surface agent shows before a screenshot leaves the Mac.
struct VisionConsentRequest: Sendable {
    /// Exact bytes that would be sent.
    var thumbnail: Data
    var reason: String?
}

/// Per-run vision consent. The hook is wired by the surface agent (P1-1) to a sheet
/// showing `request.thumbnail` next to the step list's "sent 1 screenshot" line.
///
/// Nil by default, and nil denies: without a surface to show the thumbnail on, no
/// screenshot is uploaded. Screenshots still work locally for the live view.
enum VisionConsentGate {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _hook: (@Sendable (VisionConsentRequest) async -> Bool)?

    /// Wired by the surface agent to a sheet showing the thumbnail. Never set by the
    /// model path.
    static var hook: (@Sendable (VisionConsentRequest) async -> Bool)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _hook
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _hook = newValue
        }
    }

    static func requestApproval(thumbnail: Data, reason: String?) async -> Bool {
        guard let hook = hook else { return false }
        return await hook(VisionConsentRequest(thumbnail: thumbnail, reason: reason))
    }
}

// MARK: - VisionStepLine

/// The step-list line the working surface renders when a screenshot is uploaded.
/// A string API on purpose: the island and Agent pane are owned by the surface agent,
/// which owns the rendering; this keeps the wording identical everywhere.
enum VisionStepLine {
    static func sentScreenshot(_ count: Int) -> String {
        count == 1 ? "sent 1 screenshot" : "sent \(count) screenshots"
    }
}

// MARK: - ScreenshotPolicy

/// Screenshots are a last resort, not the default (roadmap P1-2): take one only after
/// an accessibility snapshot came back a stub tree, or when the model explicitly asked
/// for pixels with a reason.
///
/// A pure function of strings so the self-test runs anywhere, without a grant or a
/// window. The stub check mirrors `AccessibilitySnapshot.isStub` without depending on
/// its `@MainActor` isolation.
enum ScreenshotPolicy {
    static func isNeeded(snapshotSummary: String, reason: String?) -> Bool {
        let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty { return true }
        return snapshotSummary.contains("stub tree, 0 names")
            || snapshotSummary.contains("no focused window")
    }
}

// MARK: - ScreenshotStore

/// Where an executor parks a capture so the vision call can pick it up without the
/// image crossing `AgentToolResult` (whose shape is owned elsewhere).
///
/// Memory only, last-write-wins per key, consumed on read: a screenshot that nobody
/// picks up for a vision call evaporates instead of accumulating.
enum ScreenshotStore {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var images: [String: LLMImage] = [:]

    static func store(_ image: LLMImage, for key: String) {
        lock.lock()
        defer { lock.unlock() }
        images[key] = image
    }

    /// Removes and returns the parked image, if any.
    static func take(for key: String) -> LLMImage? {
        lock.lock()
        defer {
            images.removeValue(forKey: key)
            lock.unlock()
        }
        return images[key]
    }

    static func peek(for key: String) -> LLMImage? {
        lock.lock()
        defer { lock.unlock() }
        return images[key]
    }
}

// MARK: - C1.1 Fail-Closed SecureFieldMask

/// Fail-closed privacy filter for screenshots: blocks password manager apps and holds
/// frames whenever the focused element is a secure password field or AX cannot be verified.
enum SecureFieldMask {
    static let blockedBundleIDs: Set<String> = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "org.keepassxc.keepassxc",
        "com.lastpass.LastPass",
        "com.dashlane.Dashlane",
    ]

    /// Returns a refusal reason if capturing the window would expose credentials.
    /// Fails closed on password managers, disabled AX, AX timeout (> 0.08 s), or focused secure fields.
    static func refusalReason(pid: pid_t, bundleID: String?) -> String? {
        if let bundleID, blockedBundleIDs.contains(bundleID) {
            return "Screen capture is blocked while a password manager is focused."
        }
        guard AXIsProcessTrusted() else {
            return "Accessibility is required to verify no password field is exposed before capturing."
        }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.08)
        var focusedRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRef)
        if err == .cannotComplete {
            return "Screen capture paused: accessibility check timed out (fail-closed privacy guard)."
        }
        if err == .success, let focusedRef {
            let element = unsafeDowncast(focusedRef as AnyObject, to: AXUIElement.self)
            var roleRef: CFTypeRef?
            var subroleRef: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
            _ = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef)
            let role = (roleRef as? String ?? "").lowercased()
            let subrole = (subroleRef as? String ?? "").lowercased()
            if role.contains("secure") || subrole.contains("secure") || subrole.contains("password") {
                return "Screen capture is blocked while a password field is focused."
            }
        }
        return nil
    }
}

// MARK: - C2.2 Warm SCStream Frame Cache (30s idle auto-stop)

/// Caches the most recent captured window frame per PID for rapid follow-up reads,
/// automatically expiring stale frames after 30 s of idle time.
actor WarmCaptureCache {
    static let shared = WarmCaptureCache()
    static let idleTTL: TimeInterval = 30.0
    static let freshWindow: TimeInterval = 0.25

    private struct Entry {
        let image: LLMImage
        let capturedAt: Date
    }

    private var entries: [pid_t: Entry] = [:]

    func freshFrame(for pid: pid_t) -> LLMImage? {
        let now = Date()
        entries = entries.filter { now.timeIntervalSince($0.value.capturedAt) < Self.idleTTL }
        guard let entry = entries[pid],
              now.timeIntervalSince(entry.capturedAt) <= Self.freshWindow else { return nil }
        return entry.image
    }

    func store(_ image: LLMImage, for pid: pid_t) {
        entries[pid] = Entry(image: image, capturedAt: Date())
    }

    func invalidateAll() {
        entries.removeAll()
    }
}

// MARK: - ScreenCapture

/// Focused-window screenshots for the moments Accessibility cannot describe: a canvas,
/// a seat-picker, a custom control.
///
/// Fully async (zero `DispatchSemaphore`), fail-closed via `SecureFieldMask`, and encoded
/// directly via `ImageIO` (`CGImageDestination`) hardware JPEG.
enum ScreenCapture {
    /// Long edge of the captured image. A seat grid stays readable; a token bill stays
    /// small.
    static let maxEdge = 1_280
    static let thumbnailEdge = 256

    // MARK: Async (ScreenCaptureKit)

    /// Capture the focused window of the frontmost application. Throws when there is
    /// no frontmost app, a password manager/secure field is active, or capture fails.
    @MainActor
    static func captureFocusedWindow() async throws -> LLMImage {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            throw AgentError.backendUnavailable("There is no frontmost application to screenshot.")
        }
        return try await captureWindow(pid: app.processIdentifier, bundleID: app.bundleIdentifier)
    }

    /// The one capture implementation: the focused window of the given process, or any
    /// on-screen window of its bundle when the pid is gone. Usable from any executor.
    static func captureWindow(pid: pid_t, bundleID: String?) async throws -> LLMImage {
        if let blocked = SecureFieldMask.refusalReason(pid: pid, bundleID: bundleID) {
            throw AgentError.permissionDenied(blocked)
        }
        if let cached = await WarmCaptureCache.shared.freshFrame(for: pid) {
            return cached
        }
#if canImport(ScreenCaptureKit)
        let content = try await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: true
        )
        guard let window = content.windows.first(where: {
            ($0.owningApplication?.processID == pid
                || (bundleID != nil && $0.owningApplication?.bundleIdentifier == bundleID))
                && $0.isOnScreen
        }) else {
            throw AgentError.backendUnavailable(
                "The frontmost application has no on-screen window to screenshot."
            )
        }
        let configuration = SCStreamConfiguration()
        let frame = window.frame
        let (width, height) = ScaledSize.fit(
            width: Int(frame.width), height: Int(frame.height), maxEdge: maxEdge
        )
        configuration.width = width
        configuration.height = height
        configuration.showsCursor = false
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter, configuration: configuration
        )
        let encoded = try encode(cgImage: image)
        await WarmCaptureCache.shared.store(encoded, for: pid)
        return encoded
#else
        throw AgentError.backendUnavailable("Screen capture is not available on this system.")
#endif
    }

    // MARK: Direct ImageIO Hardware JPEG Encoding (C2.2)

    static func encode(cgImage: CGImage) throws -> LLMImage {
        let (width, height) = ScaledSize.fit(
            width: cgImage.width, height: cgImage.height, maxEdge: maxEdge
        )
        let fullImage = (width == cgImage.width && height == cgImage.height)
            ? cgImage
            : try downscale(cgImage: cgImage, width: width, height: height)
        let jpeg = try encodeJPEG(fullImage, quality: 0.8)

        let (thumbWidth, thumbHeight) = ScaledSize.fit(
            width: width, height: height, maxEdge: thumbnailEdge
        )
        let thumbImage = (thumbWidth == fullImage.width && thumbHeight == fullImage.height)
            ? fullImage
            : try downscale(cgImage: fullImage, width: thumbWidth, height: thumbHeight)
        let thumb = try encodeJPEG(thumbImage, quality: 0.7)

        return LLMImage(
            data: jpeg, mimeType: "image/jpeg",
            thumbnail: thumb, pixelWidth: width, pixelHeight: height
        )
    }

    private static func encodeJPEG(_ cgImage: CGImage, quality: Double) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil
        ) else {
            throw AgentError.backendUnavailable("The screenshot encoder could not be initialized.")
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw AgentError.backendUnavailable("The screenshot could not be encoded.")
        }
        return data as Data
    }

    private static func downscale(cgImage: CGImage, width: Int, height: Int) throws -> CGImage {
        guard width > 0, height > 0,
              let context = CGContext(
                  data: nil, width: width, height: height,
                  bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            throw AgentError.backendUnavailable("The screenshot could not be scaled.")
        }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else {
            throw AgentError.backendUnavailable("The screenshot could not be scaled.")
        }
        return scaled
    }

    /// Pure downscale math, so the self-test pins the pixel budget without a window.
    enum ScaledSize {
        static func fit(width: Int, height: Int, maxEdge: Int) -> (Int, Int) {
            let longEdge = max(width, height)
            guard longEdge > maxEdge, longEdge > 0 else { return (width, height) }
            let scale = Double(maxEdge) / Double(longEdge)
            return (
                max(1, Int((Double(width) * scale).rounded(.down))),
                max(1, Int((Double(height) * scale).rounded(.down)))
            )
        }
    }
}

// MARK: - VerifyRetry (P1-4)

/// The existing verification seam: one delivered action, optional fresh observation,
/// then an honest uncertainty sentence. An unverified result never licenses replay.
/// Keeping the existing call sites avoids a second action/recovery owner.
enum VerifyRetry {
    struct Attempt: Sendable {
        var summary: String
        var verification: String?
    }

    /// Run the effect exactly once. A refreshed observation can help explain an
    /// uncertain result; it cannot establish that the first effect never happened.
    static func run(
        risk: AgentRisk,
        title: String,
        expected: String,
        observed: () -> String,
        reinspect: () -> Void,
        act: () throws -> Attempt
    ) throws -> (attempts: [Attempt], mismatchMessage: String?) {
        let first = try act()
        guard first.verification == nil, risk <= .modify else { return ([first], nil) }
        reinspect()
        return ([first], "I clicked \(title), but could not confirm \(expected). I saw \(observed()). "
            + "It may have changed. Let me look again before another action.")
    }
}

// MARK: - Self-test (owned; wired by the integrator)

/// Pure checks: no grant, no window, no network. The live capture path is exercised by
/// `--selftest-computer` / `--selftest-browser` (integration later); what is pinned
/// here is the policy that makes those tests meaningful.
enum ComputerVisionSelfTest {
    static func run() -> Bool {
        var failures: [String] = []
        func check(_ name: String, _ condition: Bool) {
            if !condition { failures.append(name) }
        }

        // Screenshot only after a stub tree — or when the model asked with a reason.
        let stub = "Window: Example\nstub tree, 0 names. No elements were invented."
        check("stub tree did not license a screenshot",
              ScreenshotPolicy.isNeeded(snapshotSummary: stub, reason: nil))
        check("a real tree licensed a screenshot without a reason",
              !ScreenshotPolicy.isNeeded(snapshotSummary: "Window: Example\nid: 1.1 button OK", reason: nil))
        check("an explicit reason was refused",
              ScreenshotPolicy.isNeeded(snapshotSummary: "Window: Example\nid: 1.1 button OK", reason: "seat-picker"))

        // Consent gate mirrors KnowledgeGraphScope: local readers pass, cloud needs
        // consent, nothing passes without an image.
        let fake = LLMImage(
            data: Data([0xFF, 0xD8]), mimeType: "image/jpeg",
            thumbnail: Data([0xFF, 0xD8]), pixelWidth: 2, pixelHeight: 1
        )
        check("nil image may send", !VisionScope.maySend(nil, consent: true))
        let local = VisionScope.$reader.withValue(.appleFoundation) {
            VisionScope.maySend(fake, consent: false)
        }
        check("local reader was gated by cloud consent", local)
        let cloudOff = VisionScope.$reader.withValue(.openRouter) {
            VisionScope.maySend(fake, consent: false)
        }
        check("cloud reader sent without consent", !cloudOff)
        let cloudOn = VisionScope.$reader.withValue(.openRouter) {
            VisionScope.maySend(fake, consent: true)
        }
        check("cloud reader with consent was blocked", cloudOn)
        check("image part built without consent", fake.contentPart(consent: false) == nil)

        // Pixel budget.
        let (wide, tall) = ScreenCapture.ScaledSize.fit(width: 2560, height: 1600, maxEdge: 1280)
        check("downscale broke the budget", wide == 1280 && tall == 800)
        let (smallW, smallH) = ScreenCapture.ScaledSize.fit(width: 800, height: 600, maxEdge: 1280)
        check("small capture was upscaled", smallW == 800 && smallH == 600)

        // Step-list wording the surface agent renders.
        check("step line wrong", VisionStepLine.sentScreenshot(1) == "sent 1 screenshot")

        // CU02: retain the original first-miss/second-success scenario. The second
        // action must never be fired just because the first effect was not observed.
        var calls = 0
        let fixtureResult = try? VerifyRetry.run(
            risk: .modify, title: "C2", expected: "C2 selected",
            observed: { "C1 selected" }, reinspect: {},
            act: {
                calls += 1
                return VerifyRetry.Attempt(
                    summary: "attempt \(calls)",
                    verification: calls >= 2 ? "Browser page reached the expected post-click state" : nil
                )
            }
        )
        let attempts = fixtureResult?.attempts ?? []
        // No `?? "threw"` fallback: optional chaining already flattens to `String?`, so
        // the default would replace the legitimate nil this very check is about.
        let message = fixtureResult?.mismatchMessage
        check("an unverified click was replayed",
              calls == 1 && attempts.count == 1)
        check("an unverified click lost its honest uncertainty", message?.contains("could not confirm") == true)
        check("an unverified first click invented a verified effect", attempts.last?.verification == nil)
        var sendCalls = 0
        let sendFixture = try? VerifyRetry.run(
            risk: .send, title: "Pay", expected: "receipt",
            observed: { "nothing" }, reinspect: {},
            act: {
                sendCalls += 1
                return VerifyRetry.Attempt(summary: "send attempt", verification: nil)
            }
        )
        let sendAttempts = sendFixture?.attempts ?? []
        check("a send was retried", sendCalls == 1 && sendAttempts.count == 1)

        for failure in failures {
            print("COMPUTER_VISION_CHECK_FAILED: \(failure)")
            Log.agent.error("computer-vision selftest: \(failure, privacy: .public)")
        }
        return failures.isEmpty
    }
}

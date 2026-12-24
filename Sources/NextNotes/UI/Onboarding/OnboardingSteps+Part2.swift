import AppKit
import SwiftUI

struct OnboardingBrainStep: View {
    @Environment(\.onboardingVisualFixture) var visualFixture
    let onContinue: () -> Void

    @Environment(\.accessibilityReduceMotion) var reduceMotion

    @State var models = LocalModelStore.shared
    /// Free space. Re-read while the screen is up, because "free some space and Next Notes
    /// will pick this up" is only true if something is actually looking — a user who empties
    /// the Bin in the next window must not have to come back through setup.
    @State var freeBytes = ModelDownloader.availableDiskBytes()

    var body: some View {
        OnboardingScreen(
            symbol: "sparkles",
            // Once the model is on disk the setup is over even though the screen
            // is still up: saying "Setting up" beside a full bar and "Ready."
            // reads as a stuck download. The done headline names the state.
            headline: isReady ? "Your companion is" : (hasRoom ? "Setting up" : "Your Mac is"),
            headlineAccent: isReady ? "ready." : (hasRoom ? "your companion." : "nearly full."),
            subhead: subhead,
            primaryTitle: "Continue",
            primary: onContinue
        ) {
            OnboardingFigure(scene: .brain)
            OnboardingCard {
                VStack(alignment: .leading, spacing: DS.Space.s) {
                    if hasRoom {
                        ProgressView(value: fraction) {
                            Text(statusLine)
                                .font(DS.Font.subheadline)
                        }
                        .progressViewStyle(.linear)
                        .frame(width: DS.Onboarding.barWidth)
                        .accessibilityLabel("Setting up your assistant")
                        .accessibilityValue(statusLine)
                    } else {
                        Label(statusLine, systemImage: "externaldrive.badge.exclamationmark")
                            .font(DS.Font.subheadline)
                            .foregroundStyle(DS.Color.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text(footnote)
                        .font(DS.Font.caption)
                        .foregroundStyle(DS.Theme.Palette.mutedForeground)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, DS.Space.m)
                .padding(.vertical, DS.Space.m)
            }
        }
        .task {
            guard visualFixture == nil else { return }
            await watch()
        }
        .animation(reduceMotion ? nil : DS.Motion.standard, value: statusLine)
    }

    var headline: String {
        hasRoom ? "Setting up your assistant" : "Your Mac is nearly full"
    }

    var subhead: String {
        hasRoom
            ? "This is the part that understands you and writes your notes. It lives on "
                + "this Mac and never leaves it."
            : "Next Notes needs a little room for the part that understands you. Everything "
                + "else already works."
    }

    /// Whether there is room, in the terms `ModelDownloader` itself refuses on — so the
    /// screen never promises a download that the downloader will then decline.
    var hasRoom: Bool {
        if visualFixture != nil { return true }
        return isReady || freeBytes >= neededBytes + ModelDownloader.minimumFreeBytesAfterDownload
    }

    var neededBytes: Int64 { NotesModels.spec.expectedBytes }

    var isReady: Bool {
        if visualFixture != nil { return false }
        if hasSharedBrain { return true }
        if case .ready = models.notesModelState { return true }
        return false
    }

    /// Owner decision 2026-10-04: the MiniCPM file, when it is already here, is the brain
    /// every role defaults to — so setup is done and the built-in model is not fetched.
    var hasSharedBrain: Bool { ModelRoleStore.shared.sharedLocalModelID != nil }

    /// The one line the user reads. Never the store's own message: that one names the model
    /// and its file size, which is exactly the vocabulary this flow exists to avoid.
    var statusLine: String {
        if visualFixture != nil { return "Setting up…" }
        if !hasRoom {
            let short = neededBytes + ModelDownloader.minimumFreeBytesAfterDownload - freeBytes
            return "About \(bytes(short)) more free space is needed."
        }
        switch models.notesModelState {
        case .ready:
            return "Ready."
        case .notDownloaded:
            return "Starting…"
        case .failed:
            // True, and only since `OnboardingModelResume` existed: reaching this screen is
            // what makes the app pick the transfer up again by itself.
            return "That didn't finish. Next Notes will try again on its own."
        case .preparing(let message):
            if let percent = Self.percentage(in: message) {
                return "Setting up… \(Int((percent * 100).rounded()))%"
            }
            return "Setting up…"
        }
    }

    var fraction: Double {
        if visualFixture != nil { return 0 }
        if isReady { return 1 }
        if case .preparing(let message) = models.notesModelState,
           let percent = Self.percentage(in: message) {
            return percent
        }
        return 0
    }

    var footnote: String {
        if visualFixture != nil { return "Carry on — this finishes in the background." }
        if !hasRoom {
            return "Free some space and Next Notes will pick this up on its own. "
                + "Dictation works in the meantime."
        }
        if isReady { return "All set. Nothing you say is sent anywhere." }
        if case .failed = models.notesModelState {
            return "Dictation works in the meantime. Next Notes tries again each time you "
                + "come back to it, and Settings has a button if you'd rather not wait."
        }
        return "About \(bytes(neededBytes)), once. Carry on — this finishes in the background."
    }

    /// Re-reads the disk while the screen is on, and starts as soon as there is room.
    ///
    /// Cancelled when the screen goes away, so this is a while-you-are-looking loop rather
    /// than a timer the app carries around. Once setup has been through here,
    /// `OnboardingModelResume` takes over for good.
    func watch() async {
        while !Task.isCancelled {
            freeBytes = ModelDownloader.availableDiskBytes()
            start()
            try? await Task.sleep(for: .seconds(DS.Onboarding.poll))
        }
    }

    /// Starts the download, unless it is already done, already running, already failed, or
    /// there is no room.
    ///
    /// A failed transfer is deliberately not retried from here: the loop above runs every
    /// couple of seconds, and a screen that reconnected that often would be hammering a
    /// network that has just told it no. Retrying is `OnboardingModelResume`'s job, on its
    /// own interval.
    ///
    /// Never under a self-test: a first run must not be able to pull gigabytes onto a
    /// machine that only asked a question about a state machine.
    func start() {
        guard !AppRuntimeEnvironment.isSelfTestActive, hasRoom else { return }
        if !hasSharedBrain, case .notDownloaded = models.notesModelState {
            models.prepareNotesModel()
        }
        // The speech model only when it is the one dictation will actually use — the other
        // engine is built into macOS and has nothing to fetch.
        if Settings.shared.engine == .parakeet || Settings.shared.compareMode,
           case .notDownloaded = models.parakeetState {
            models.prepareParakeet()
        }
    }

    func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, count), countStyle: .file)
    }

    /// Pulls the percentage out of the store's progress message and throws the rest away.
    static func percentage(in message: String) -> Double? {
        guard let range = message.range(of: "[0-9]{1,3}%", options: .regularExpression),
              let value = Double(message[range].dropLast())
        else { return nil }
        return min(1, max(0, value / 100))
    }
}

// MARK: - 7. All set

struct OnboardingAllSetStep: View {
    @Environment(\.onboardingVisualFixture) var visualFixture
    let assistantName: String
    let controller: DictationController
    /// Read for what the user passed over, so the ending never names a thing they declined.
    let model: OnboardingModel
    let onDone: () -> Void

    @Environment(\.accessibilityReduceMotion) var reduceMotion

    @State var settings = Settings.shared
    @State var problem: String?
    @State var hasMicrophone = Permissions.hasMicrophone
    @State var hasAccessibility = Permissions.hasAccessibility
    @State var isTypingBlocked = false
    @State var hasCalendar = Permissions.hasCalendar
    @State var folders = IndexedFoldersStore.shared

    var body: some View {
        OnboardingScreen(
            symbol: outcome.canDictate ? "checkmark.circle.fill" : "exclamationmark.circle",
            headline: outcome.canDictate ? "You’re" : "Nearly",
            headlineAccent: outcome.canDictate ? "all set." : "there.",
            subhead: outcome.subhead,
            primaryTitle: "Done",
            primary: onDone
        ) {
            VStack(alignment: .leading, spacing: DS.Space.m) {
                OnboardingFigure(scene: .allSet)
                OnboardingCard {
                    ForEach(Array(outcome.tips.enumerated()), id: \.element.id) { index, row in
                        if index > 0 { OnboardingRowDivider() }
                        tip(row)
                    }
                }

                // The follow-through shape: ask → approve → done, labelled as the
                // example it is. Static — no button here acts, and nothing here is
                // the owner's data.
                OnboardingExampleCard()

                // First door: where they want to begin. Setup is done either way —
                // these finish first run and open the chosen section, so the same
                // seven screens end at a different door for each person.
                OnboardingCard {
                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        Text("Where to begin?")
                            .font(DS.Font.subheadline.weight(.semibold))
                        Text("Setup is done. Open the door you want first.")
                            .font(DS.Font.caption)
                            .foregroundStyle(DS.Theme.Palette.mutedForeground)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: DS.Space.s) {
                            intentButton("Dictate", section: .dictation)
                            intentButton("Ask", section: .agent)
                            intentButton("Meetings", section: .meetings)
                        }
                    }
                    .padding(.horizontal, DS.Space.m)
                    .padding(.vertical, DS.Space.s)
                }

                OnboardingCard {
                    OnboardingToggleRow(
                        title: "Open Next Notes when I log in",
                        detail: "So it's ready without you having to think about it.",
                        symbol: "power",
                        isOn: Binding(
                            get: { visualFixture == nil ? settings.agentLaunchAtLogin : false },
                            set: { enabled in
                                settings.agentLaunchAtLogin = enabled
                                problem = LaunchAtLogin.apply(enabled)
                            }
                        )
                    )
                }

                if let problem {
                    OnboardingHint(text: problem, symbol: "exclamationmark.circle")
                }
            }
        }
        .task {
            guard visualFixture == nil else { return }
            await watch()
        }
        // Somebody who reads the last screen, realises a switch is off and goes to fix it
        // comes back to a screen that already knows.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard visualFixture == nil else { return }
            refresh()
        }
        .animation(reduceMotion ? nil : DS.Motion.standard, value: outcome)
    }

    /// What setup actually achieved, read rather than assumed. The old version of this
    /// screen congratulated everybody identically — see `OnboardingOutcome`.
    var outcome: OnboardingOutcome {
        if let visualFixture { return visualFixture.outcome }
        // Read so this summary follows a folder being added or removed.
        _ = folders.revision
        return .live(
            assistantName: assistantName,
            hasMicrophone: hasMicrophone,
            hasAccessibility: hasAccessibility,
            isTypingBlocked: isTypingBlocked,
            hasCalendar: hasCalendar,
            model: model,
            settings: settings,
            folders: folders
        )
    }

    func watch() async {
        while !Task.isCancelled {
            refresh()
            try? await Task.sleep(for: .seconds(DS.Onboarding.poll))
        }
    }

    /// The same honest test the dictation screen makes: trusted is not the same as armed,
    /// and only an armed key is dictation.
    func refresh() {
        hasMicrophone = Permissions.hasMicrophone
        hasCalendar = Permissions.hasCalendar
        let trusted = Permissions.hasAccessibility
        hasAccessibility = trusted
        guard trusted else {
            isTypingBlocked = false
            return
        }
        isTypingBlocked = controller.hotkeyReady ? false : !controller.activate()
    }

    /// A first door out of setup: finishes first run and opens the chosen section
    /// in the main window. Module policy may resolve a disabled section elsewhere —
    /// that is the honest landing, not a second promise.
    func intentButton(_ title: String, section: SidebarSection) -> some View {
        Button(title) {
            NavigationState.shared.selectedSection = section
            onDone()
        }
        .buttonStyle(.bordered)
    }

    func tip(_ row: OnboardingTip) -> some View {        HStack(alignment: .center, spacing: DS.Space.m) {
            Image(systemName: row.symbol)
                .font(DS.Font.body)
                .foregroundStyle(row.isOutstanding ? DS.Color.warning : DS.Theme.Palette.foreground)
                .frame(width: DS.Size.iconLarge)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                Text(row.title)
                    .font(DS.Font.subheadline.weight(.semibold))
                Text(row.detail)
                    .font(DS.Font.caption)
                    .foregroundStyle(DS.Theme.Palette.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DS.Space.m)
        .padding(.vertical, DS.Space.s)
        .frame(minHeight: DS.Onboarding.rowMinHeight)
        .accessibilityElement(children: .combine)
    }
}

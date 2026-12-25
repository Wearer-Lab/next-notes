import SwiftUI
import NextNotesDictionary

/// The Dictation section: record, watch the level, read what came out.
///
/// The band, the counter and the meter stay above the list rather than inside the toolbar
/// because recording state is the one thing here that has to be readable at a glance from
/// across the desk, and toolbar items are sized for icons.
///
/// The screen carries **one** animating orb and it moves between two homes: the band's,
/// while there are rows to read, and the empty state's, while there are not. Both are
/// saying the same word, so drawing both would cost a second canvas to repeat a sentence.
struct DictationView: View {
    @Bindable var controller: DictationController

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var store = RunStore.shared
    @State private var settings = Settings.shared
    @State private var query = ""
    @State private var isConfirmingClear = false
    /// Which rows are selected, by run id. Native `List` selection rather than a bespoke
    /// edit mode, so click, shift-click, command-click, arrow keys and command-A all behave
    /// the way they do everywhere else on the system without this view implementing any of
    /// them.
    @State private var selection: Set<UUID> = []
    /// Set while a multi-row delete waits for confirmation. Holds the ids rather than
    /// reading `selection` when the dialog fires, so a selection change behind the sheet
    /// cannot redirect the delete at something the user never saw.
    @State private var pendingDeletion: Set<UUID> = []
    @State private var isConfirmingSelection = false
    @State private var elapsed: TimeInterval = 0
    @State private var startedAt: Date?
    /// The correction sheet's two steps, owned here rather than by a row.
    ///
    /// A row in a `List` is created and destroyed as the list scrolls, and a sheet
    /// presented from one goes with it. This view outlives every row, and it is also where
    /// the context menu lives — so both ways into the editor lead to the same place.
    @State private var correcting: CorrectionStep?
    /// Which learned rules are ticked on the second step. Pre-ticked from the edit itself.
    @State private var chosenCorrections: Set<String> = []

    private enum CorrectionStep: Identifiable {
        /// Editing the transcript of one past dictation.
        case edit(DictationRun)
        /// What that edit taught, offered for a yes.
        case learn([LearnedCorrection])

        var id: String {
            switch self {
            case .edit(let run): "edit:\(run.id)"
            case .learn(let candidates): "learn:\(candidates.map(\.id).joined(separator: "|"))"
            }
        }
    }

    private var canStopRecording: Bool {
        controller.state == .starting || controller.state == .listening
    }

    private var isFinishing: Bool { controller.state == .finishing }

    /// What the list is actually filtered on, and what the "no results" message quotes back.
    /// One property so the two can never disagree about what was searched for.
    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var runs: [DictationRun] {
        let all = store.newestFirst
        guard !trimmedQuery.isEmpty else { return all }
        return all.filter { $0.text.localizedStandardContains(trimmedQuery) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !controller.hotkeyReady {
                AccessibilityNotice(controller: controller)
                Divider()
            }

            DictationStatusBand(
                state: controller.state,
                isCapturingAudio: controller.isCapturingAudio,
                elapsed: elapsed,
                holdKey: settings.pushToTalkKey.displayName,
                delivery: controller.latestDelivery,
                // The empty state below is already drawing the screen's orb, and it is
                // drawing the same one.
                showsOrb: !runs.isEmpty
            )
            Divider()

            if case .error = controller.state, !store.runs.isEmpty {
                HStack(spacing: DS.Space.m) {
                    Text("If your words were saved, select the recording below and choose Copy.")
                        .font(DS.Font.caption)
                        .foregroundStyle(DS.Color.textSecondary)
                    Spacer(minLength: DS.Space.m)
                    if controller.canRetryLastHold {
                        // The failed hold's recording was kept (D-03); this replays it
                        // through a fresh engine and the normal tail. Same entry point
                        // the island's problem card uses — no second path.
                        Button("Try again") { controller.retryLastFailedHold() }
                            .buttonStyle(.link)
                    }
                    if !trimmedQuery.isEmpty {
                        Button("Show recordings") { query = "" }
                            .buttonStyle(.link)
                    }
                }
                .padding(.horizontal, DS.Space.l)
                .padding(.vertical, DS.Space.s)
            }

            if controller.state.isActive {
                liveTranscript
            } else if runs.isEmpty {
                emptyState
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                transcriptionList
            }

            Divider()
            footer
        }
        .navigationTitle(SidebarSection.dictation.title)
        .searchable(text: $query, prompt: Text("Search transcriptions"))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                recordButton
            }
        }
        .onChange(of: controller.state.isActive) { _, _ in syncCounter() }
        // The key works from every section, so this view can be built while a recording is
        // already running — in which case the transition that starts the counter happened
        // before the view existed.
        .onAppear { syncCounter() }
        // Rows can leave under the selection — "Delete All", or a delete from the context
        // menu of a row that was not itself selected. A selection holding ids that no longer
        // exist would report a count the list cannot show.
        .onChange(of: store.runs.count) { _, _ in
            selection = DictationSelectionPolicy.pruned(selection, existing: store.runs)
        }
        .sheet(item: $correcting) { step in
            switch step {
            case .edit(let run):
                TranscriptEditorSheet(
                    original: run.displayText,
                    onSave: { save($0, to: run) },
                    onCancel: { correcting = nil }
                )
            case .learn(let candidates):
                LearnedCorrectionsSheet(
                    corrections: candidates,
                    chosen: $chosenCorrections,
                    onAdd: {
                        for candidate in candidates where chosenCorrections.contains(candidate.id) {
                            DictionaryStore.shared.add(candidate.entry)
                        }
                        correcting = nil
                    },
                    onSkip: { correcting = nil }
                )
            }
        }
        .task(id: startedAt) {
            guard let startedAt else { return }
            while !Task.isCancelled {
                elapsed = Date().timeIntervalSince(startedAt)
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// Matches the counter to the controller, seeding it from the hold's real start so a
    /// recording already in flight continues rather than restarting at zero.
    private func syncCounter() {
        guard controller.state.isActive else {
            startedAt = nil
            elapsed = 0
            return
        }
        if startedAt == nil {
            let start = controller.holdStarted ?? Date()
            startedAt = start
            elapsed = Date().timeIntervalSince(start)
        }
    }

    // MARK: - Pieces

    /// The same transcript the HUD reads, kept visible throughout final polishing.
    /// History never hides the words of the hold that is happening now.
    private var liveTranscript: some View {
        VStack(alignment: .leading, spacing: DS.Space.m) {
            if let stage = LiveDictationStage.of(
                controller.state, isCapturing: controller.isCapturingAudio,
                finishing: controller.finishingStage
            ) {
                Text(stage.label)
                    .font(DS.Font.headline)
                    .foregroundStyle(DS.Color.textSecondary)
            }
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(controller.transcript.isEmpty ? "Your words will appear here as you speak." : controller.transcript)
                            .font(DS.Font.body)
                            .foregroundStyle(controller.transcript.isEmpty ? DS.Color.textSecondary : DS.Color.text)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear.frame(height: 1).id("dictation-live-tail")
                    }
                }
                .onChange(of: controller.transcript) { _, _ in
                    scroll.scrollTo("dictation-live-tail", anchor: .bottom)
                }
            }
        }
        .padding(DS.Space.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var recordButton: some View {
        Button {
            if canStopRecording {
                controller.stopButtonRecording()
            } else if !isFinishing {
                controller.startButtonRecording()
            }
        } label: {
            Label(
                isFinishing ? "Finishing…" : canStopRecording ? "Stop" : "Record",
                systemImage: canStopRecording ? "stop.fill" : "record.circle"
            )
        }
        .buttonStyle(.borderedProminent)
        .tint(controller.isCapturingAudio ? DS.Color.record : DS.Color.accent)
        .disabled(isFinishing)
        .keyboardShortcut(canStopRecording ? KeyboardShortcut(.return, modifiers: []) : nil)
        .help(isFinishing ? "Preparing your text" : canStopRecording
            ? "Stop recording" : "Record without holding the key")
    }

    private var transcriptionList: some View {
        List(selection: $selection) {
            ForEach(runs) { run in
                TranscriptionRow(run: run) { correcting = .edit(run) }
                    .tag(run.id)
            }
        }
        .listStyle(.inset)
        .alternatingRowBackgrounds()
        // `forSelectionType` rather than a per-row menu: right-clicking a row that is not in
        // the selection has to act on that row alone, and right-clicking one that is has to
        // act on the whole selection. That rule is the system's, and this hands it over
        // instead of re-deriving it.
        .contextMenu(forSelectionType: UUID.self) { ids in
            if ids.isEmpty {
                Button("Delete All…") { isConfirmingClear = true }
            } else {
                Button(ids.count == 1 ? "Copy" : "Copy \(ids.count) Transcriptions") {
                    copy(ids)
                }
                // One row only: the editor edits one transcript, and a menu item that
                // silently acted on the first of six would be worse than not being there.
                if ids.count == 1, let run = runs.first(where: { ids.contains($0.id) }) {
                    Button("Correct\u{2026}") { correcting = .edit(run) }
                }
                Button(
                    ids.count == 1 ? "Delete" : "Delete \(ids.count) Transcriptions…",
                    role: .destructive
                ) { requestDelete(ids) }
            }
        }
        // The Delete key is what a list of things is expected to answer to.
        .onDeleteCommand { requestDelete(selection) }
        // Respect a reader's motion preference while the native list receives a new row.
        .animation(reduceMotion ? nil : DS.Motion.fluid, value: runs.map(\.id))
    }

    // MARK: - Correcting

    /// Files the correction, then asks about the dictionary rules it implies — if it
    /// implies any and the user asked to be asked.
    private func save(_ text: String, to run: DictationRun) {
        let candidates = TranscriptCorrection.save(text, to: run)
        correcting = nil
        guard !candidates.isEmpty else { return }
        chosenCorrections = Set(candidates.map(\.id))
        // One sheet closes before the next opens. Swapping the value straight over asks
        // AppKit to dismiss and present in the same pass, and what comes back is a sheet
        // with nothing in it. The hop is short enough to read as one motion.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            correcting = .learn(candidates)
        }
    }

    // MARK: - Selection

    private func copy(_ ids: Set<UUID>) {
        let text = DictationSelectionPolicy.copyText(for: ids, from: runs)
        guard !text.isEmpty else { return }
        text.copyToPasteboard()
    }

    /// One row goes immediately; several ask first.
    ///
    /// The asymmetry is deliberate and matches "Delete All…" below: a single row is trivially
    /// re-recorded, so a dialog on every delete is friction with no payoff, while losing a
    /// dozen at once is not recoverable — there is no undo behind any of this.
    private func requestDelete(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        if !DictationSelectionPolicy.needsConfirmation(ids) {
            performDelete(ids)
        } else {
            pendingDeletion = ids
            isConfirmingSelection = true
        }
    }

    private func performDelete(_ ids: Set<UUID>) {
        withAnimation(DS.Motion.standard) { RunLog.delete(ids: ids) }
        selection.subtract(ids)
        pendingDeletion = []
    }

    private var footerCount: String {
        if selection.isEmpty {
            return "\(store.runs.count) recording\(store.runs.count == 1 ? "" : "s")"
        }
        return "\(selection.count) of \(store.runs.count) selected"
    }

    /// An empty list follows the actual hold while one is active, so it cannot keep saying
    /// "No recordings" beside a live microphone. With no hold, an untouched list invites
    /// speech and a filtered list reports the search; a stopped hold shows its real error.
    private var activeEmptyMessage: String {
        trimmedQuery.isEmpty
            ? "Your recording will appear here."
            : "Clear search to see new recordings."
    }

    @ViewBuilder
    private var emptyState: some View {
        if case .error(let message) = controller.state, store.runs.isEmpty {
            ContentUnavailableView {
                Label("No recording saved", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                // First hold failed before anything was saved: the kept
                // recording is the only recovery. Same entry point as above.
                if controller.canRetryLastHold {
                    Button("Try again") { controller.retryLastFailedHold() }
                        .buttonStyle(.borderedProminent)
                }
            }
        } else if controller.state == .starting {
            OrbUnavailableView(
                controller.isCapturingAudio ? .listening : .working,
                title: controller.isCapturingAudio ? "Listening…" : "Getting ready…",
                message: activeEmptyMessage
            )
        } else if controller.state == .listening {
            OrbUnavailableView(
                .listening,
                title: "Listening…",
                message: activeEmptyMessage
            )
        } else if controller.state == .finishing {
            OrbUnavailableView(
                .working,
                title: "Finishing your words…",
                message: trimmedQuery.isEmpty
                    ? "Your recording will appear here when the text is ready."
                    : activeEmptyMessage
            )
        } else if store.runs.isEmpty {
            OrbUnavailableView(
                .listening,
                title: "No recordings",
                message: "Hold \(settings.pushToTalkKey.displayName), or press Record."
            )
        } else {
            OrbUnavailableView(
                .searching,
                title: "No results",
                message: "No transcription matches “\(trimmedQuery)”."
            )
        }
    }

    private var footer: some View {
        HStack {
            // The count becomes the selection's while there is one. Two counts side by side
            // is the thing to avoid: the number that matters is the number about to be
            // deleted, and it should be in the place the eye already goes.
            Text(footerCount)
                .font(DS.Font.caption)
                .foregroundStyle(DS.Color.textSecondary)
            Spacer()
            if !selection.isEmpty {
                Button("Deselect") { selection = [] }
                    .buttonStyle(.link)
                Button(
                    selection.count == 1 ? "Delete" : "Delete \(selection.count)…",
                    role: .destructive
                ) { requestDelete(selection) }
                    .buttonStyle(.link)
            }
            Button("Delete All…") { isConfirmingClear = true }
                .buttonStyle(.link)
                .disabled(store.runs.isEmpty)
        }
        .padding(.horizontal, DS.Space.l)
        .padding(.vertical, DS.Space.s)
        // Confirmed, unlike a single row: one row is trivially re-recorded, the whole
        // history is not, and there's no undo.
        .confirmationDialog(
            "Delete all \(store.runs.count) recordings?",
            isPresented: $isConfirmingClear,
            titleVisibility: .visible
        ) {
            Button("Delete All", role: .destructive) { RunLog.clear() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This can't be undone.")
        }
        .confirmationDialog(
            "Delete \(pendingDeletion.count) recordings?",
            isPresented: $isConfirmingSelection,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { performDelete(pendingDeletion) }
            Button("Cancel", role: .cancel) { pendingDeletion = [] }
        } message: {
            Text("This can't be undone.")
        }
    }
}

/// Shown when the event tap isn't armed. Accessibility can read as granted in System
/// Settings while a re-signed binary is no longer trusted, so this offers the retry too.
private struct AccessibilityNotice: View {
    @Bindable var controller: DictationController

    var body: some View {
        HStack(spacing: DS.Space.m) {
            Image(systemName: "keyboard.badge.ellipsis")
                .foregroundStyle(DS.Color.warning)
            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                Text("Push-to-talk is not armed")
                    .font(DS.Font.headline)
                Text("Grant Accessibility to this build. The Record button still works.")
                    .font(DS.Font.caption)
                    .foregroundStyle(DS.Color.textSecondary)
            }
            Spacer()
            Button("Open Accessibility…") {
                Permissions.promptForAccessibility()
                Permissions.openAccessibilitySettings()
            }
            Button("Retry") { controller.reloadHotkey() }
        }
        .padding(.horizontal, DS.Space.l)
        .padding(.vertical, DS.Space.m)
        .background(DS.Color.groupedFill)
    }
}

/// The rules the dictation list's selection follows.
///
/// Lifted out of the view so they can be asserted headlessly. Next Notes cannot be driven by
/// UI automation on this machine, so "clicking two rows and pressing delete removes exactly
/// those two" is not something a test can perform — but every rule that decision rests on is
/// a pure function, and those are checked by `--selftest-dictation`.
enum DictationSelectionPolicy {
    /// One row goes immediately; several ask first.
    ///
    /// A single row is trivially re-recorded, so a dialog on every delete is friction with no
    /// payoff. Losing a dozen at once is not recoverable — there is no undo behind any of
    /// this — so that one asks.
    static func needsConfirmation(_ ids: Set<UUID>) -> Bool { ids.count > 1 }

    /// Newest first, in the order the list is showing, not the order the set iterates in.
    /// A `Set<UUID>` has no order at all, so copying straight from it would paste the rows
    /// shuffled.
    static func copyText(for ids: Set<UUID>, from runs: [DictationRun]) -> String {
        runs.filter { ids.contains($0.id) }
            .map(\.text)
            .joined(separator: "\n\n")
    }

    /// Drops ids that no longer exist. Rows can leave under the selection — "Delete All", or
    /// a delete from the context menu of a row that was not itself selected — and a selection
    /// holding vanished ids would report a count the list cannot show.
    static func pruned(_ selection: Set<UUID>, existing: [DictationRun]) -> Set<UUID> {
        selection.intersection(Set(existing.map(\.id)))
    }
}

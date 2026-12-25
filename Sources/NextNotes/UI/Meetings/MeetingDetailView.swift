import AppKit
import SwiftUI
import UniformTypeIdentifiers
import NextNotesOrbGeometry

/// One finished meeting: what it was, what it produced, and what to do about it.
///
/// Notes come first in the picker because they are the point of recording a meeting; the
/// transcript is the evidence behind them; the actions are what the meeting asked for, and
/// they come last because nothing there should be approved before the notes have been read.
struct MeetingDetailView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let meeting: Meeting

    @State private var store = MeetingStore.shared
    @State private var notesService = NotesService.shared
    @State private var diarization = DiarizationService.shared
    @State private var agent = AgentService.shared
    @State private var contextStore: MeetingContextStore
    @State private var settings = Settings.shared
    @State private var models = LocalModelStore.shared
    @State private var navigation = NavigationState.shared
    @State private var tab = Tab.notes
    @State private var isConfirmingDelete = false
    @State private var isExporting = false
    @State private var isRenamingSpeakers = false
    @State private var speakerNamesProblem: String?
    @State private var isRenamingMeeting = false
    @State private var followUpSummary: (message: String, action: String)? = nil

    init(meeting: Meeting, store: MeetingStore = .shared,
         contextStore: MeetingContextStore = .shared) {
        self.meeting = meeting
        _store = State(initialValue: store)
        _contextStore = State(initialValue: contextStore)
    }

    private enum Tab: String, CaseIterable, Identifiable {
        case notes
        case transcript
        /// What the agent has offered to do about this meeting. Last because it is the only
        /// one that can change something outside Next Notes, and because a meeting usually
        /// gets read before it gets acted on.
        case actions

        var id: String { rawValue }
        var title: String {
            switch self {
            case .notes: "Notes"
            case .transcript: "Transcript"
            case .actions: "Actions"
            }
        }
    }

    /// Reading `diarization.revision` is what re-evaluates this view when a clustering pass
    /// rewrites the transcript's speaker labels: `MeetingStore` caches transcripts, and
    /// nothing observes that cache.
    private var segments: [TranscriptSegment] {
        _ = diarization.revision
        return store.transcript(for: meeting.id)
    }

    /// The jump a search result asked for, when it is into this meeting.
    private var transcriptFocus: NavigationState.TranscriptFocus? {
        navigation.transcriptFocus.flatMap { $0.meetingID == meeting.id ? $0 : nil }
    }

    /// The generated labels a rename sheet would list, in the order they were assigned.
    private var speakerLabels: [String] { MeetingDiarizer.labels(in: segments) }

    /// Read once per meeting rather than in `body`: notes are a file, and a computed
    /// property here would re-read it on every keystroke of the picker.
    @State private var notes: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            picker
            Divider()
            // Above the content rather than inside the empty state: a Regenerate that failed
            // on a meeting that already has notes leaves the previous model's notes on
            // screen, and without a banner the only thing the user sees is the spinner going
            // away and nothing changing.
            if let summary = meeting.captureSummary {
                HStack(alignment: .top, spacing: DS.Space.s) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    VStack(alignment: .leading, spacing: DS.Space.xxs) {
                        Text(summary)
                        if let micThrough = MeetingCaptureCoverage.savedThrough(
                            meeting.captureIntegrity, meetingStart: meeting.start, source: .mic
                        ) {
                            Text("Microphone saved through \(micThrough.formatted(date: .omitted, time: .standard)).")
                        }
                        if let systemThrough = MeetingCaptureCoverage.savedThrough(
                            meeting.captureIntegrity, meetingStart: meeting.start, source: .system
                        ) {
                            Text("Other speakers’ audio saved through \(systemThrough.formatted(date: .omitted, time: .standard)).")
                        }
                    }
                    Spacer()
                }
                .font(DS.Font.caption)
                .foregroundStyle(DS.Color.warning)
                .padding(DS.Space.m)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let problem = speakerNamesProblem {
                ProblemBanner(message: problem, retry: nil) {
                    speakerNamesProblem = nil
                }
            }
            if let problem = notesService.problem(for: meeting.id) {
                ProblemBanner(
                    message: problem,
                    retryTitle: "Write again",
                    retry: canWriteNotes ? { notesService.summarize(meeting) } : nil
                ) {
                    notesService.clearProblem(for: meeting.id)
                }
            }
            if let problem = diarization.problem(for: meeting.id) {
                ProblemBanner(
                    message: problem,
                    retryTitle: "Identify again",
                    retry: canIdentifySpeakers ? { diarization.identifySpeakers(in: meeting) } : nil
                ) {
                    diarization.clearProblem(for: meeting.id)
                }
            }
            if let refusal = refusalToShow {
                // A refusal is not a failure: there is nothing to retry, and
                // nothing is being held because of it.
                ProblemBanner(
                    message: refusal,
                    retryTitle: nil,
                    retry: nil
                ) {
                    // A derived refusal is recomputed from the meeting's own
                    // facts on every render, so dismissing it has to remember
                    // that it was dismissed.
                    if diarization.refusal(for: meeting.id) != nil {
                        diarization.clearRefusal(for: meeting.id)
                    }
                    dismissedRefusal = true
                }
            }
            if let problem = agent.problem(for: meeting.id) {
                ProblemBanner(
                    message: problem,
                    retryTitle: "Review again",
                    retry: agent.isReady ? { agent.review(meeting, force: true) } : nil
                ) {
                    agent.clearProblem(for: meeting.id)
                }
            }
            if diarization.isRunning(meeting.id) {
                identifyingSpeakers
            }
            if let offer = diarizeOffer {
                diarizeOfferCard(offer)
            }
            if tab != .actions, let followUp = followUpSummary {
                followUpLink(followUp)
            }
            content
        }
        // The switch between Notes and Transcript is a change of subject, not a redraw:
        // it, the banners and the progress strip all move on the same spring.
        .animation(reduceMotion ? nil : DS.Motion.fluid, value: tab)
        .animation(reduceMotion ? nil : DS.Motion.fluid, value: isWritingNotes)
        .animation(reduceMotion ? nil : DS.Motion.fluid, value: diarization.isRunning(meeting.id))
        // Keyed on the revision as well as the meeting: `notes.md` is a file, so a
        // regeneration that rewrites it changes nothing this view observes.
        .task(id: notesKey) { notes = store.notes(for: meeting.id) }
        // Reconciliation may load the saved meeting context. Do it when a real action or
        // context revision changes, rather than on every redraw of the notes pane.
        .task(id: followUpKey) { followUpSummary = currentFollowUpSummary() }
        // A search result that cites a second of this meeting opens the transcript there.
        .onChange(of: transcriptFocus, initial: true) { _, focus in
            if focus != nil { tab = .transcript }
        }
        .confirmationDialog(
            "Delete \u{201c}\(meeting.title)\u{201d}?",
            isPresented: $isConfirmingDelete,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { store.delete(meeting) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The transcript, notes and any recorded audio are deleted. This can't be undone.")
        }
        .sheet(isPresented: $isRenamingSpeakers) {
            SpeakerNamesSheet(
                labels: speakerLabels,
                suggestions: meeting.attendees,
                initialNames: meeting.speakerNames,
                canReidentify: store.audioURL(for: meeting) != nil,
                isReidentifying: diarization.isRunning(meeting.id),
                onReidentify: { count in
                    diarization.reidentify(meeting, speakers: count)
                }
            ) { names in
                speakerNamesProblem = Self.commitSpeakerNames(names, meeting: meeting,
                    store: store, contextStore: contextStore)
            }
        }
        .sheet(isPresented: $isRenamingMeeting) {
            RenameMeetingSheet(meeting: meeting) { title in
                store.rename(meeting, to: title)
            }
        }
        .fileExporter(
            isPresented: $isExporting,
            document: TextDocument(text: exportText, contentType: exportType),
            contentType: exportType,
            defaultFilename: exportName
        ) { result in
            if case .failure(let error) = result {
                Log.meeting.error("export failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// The sheet and isolated regression use the same admitted save consumer.
    /// A partial save keeps its accepted names, previous context and recording.
    @MainActor
    static func commitSpeakerNames(_ names: [String: String], meeting: Meeting,
                                   store: MeetingStore, contextStore: MeetingContextStore) -> String? {
        // The sheet can outlive another metadata edit or the meeting itself.
        guard var renamed = store.meeting(id: meeting.id) else {
            return "This meeting is no longer available. The speaker names couldn’t be saved."
        }
        renamed.speakerNames = names
        guard store.save(renamed) else {
            return "The speaker names couldn’t be saved."
        }
        guard contextStore.refreshSpeakers(meetingID: renamed.id) else {
            return "The speaker names were saved, but some meeting details couldn’t be updated."
        }
        // Speakers confirmed (M-10): release only after both existing saves accept.
        // The recording's kept/temporary choice and diarization guard remain owned
        // by the existing release rule; there is no additional retry or save here.
        store.releaseAudio(for: renamed.id)
        return nil
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: DS.Space.s) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.m) {
                // The heading carries the meeting's state as a shape, so the pane says what
                // it is doing before anyone reads the chip below it. `lineLimit` is on the
                // heading rather than inside it: the only text here that can run to two
                // lines is the title, since no subtitle is passed.
                SectionHeading(
                    title: meeting.title,
                    orb: meeting.status.orb,
                    orbSize: DS.Size.orbSmall,
                    isOrbAnimated: isHeaderOrbAnimated
                )
                .lineLimit(2)
                .onTapGesture(count: 2) { isRenamingMeeting = true }
                .help("Double-click to rename")
                Spacer()
                actions
            }

            HStack(spacing: DS.Space.s) {
                Text(meeting.start.formatted(date: .abbreviated, time: .shortened))
                    .font(DS.Font.caption)
                    .foregroundStyle(DS.Color.textSecondary)
                if let duration = meeting.duration {
                    Text(duration.counterText)
                        .font(DS.Font.timestamp)
                        .foregroundStyle(DS.Color.textTertiary)
                }
                if meeting.status != .done {
                    StatusChip(text: meeting.status.displayName, color: meeting.status.chipColor)
                }
                if case .failed(let reason) = meeting.status {
                    Text(reason)
                        .font(DS.Font.caption)
                        .foregroundStyle(DS.Color.warning)
                        .lineLimit(1)
                }
            }

            if meeting.transcriptPass == "live-only:audio-incomplete" {
                Text("The recording stopped saving. Your live transcript was kept, but some audio may be missing.")
                    .font(DS.Font.caption)
                    .foregroundStyle(DS.Color.warning)
            }

            if let url = meeting.conferenceURL {
                Link(destination: url) {
                    Label(url.host() ?? url.absoluteString, systemImage: "video")
                        .font(DS.Font.caption)
                }
            }

            if !meeting.attendees.isEmpty {
                // Wraps rather than scrolls: an invite with a dozen people should push the
                // transcript down a line, not hide half the room behind a scroll bar.
                FlowLayout(spacing: DS.Space.xs) {
                    ForEach(meeting.attendees, id: \.self) { attendee in
                        StatusChip(text: attendee, systemImage: "person")
                    }
                }
            }
        }
        .padding(DS.Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        // The page's texture rather than a second orb. A header band is exactly what
        // `DottedField` is for — it is drawn once and then costs nothing, where a backdrop
        // orb here would be a second canvas competing with the one the heading already has.
        .dottedField(opacity: DS.Opacity.fieldFaint, fade: .top)
    }

    /// Which view owns this pane's one animating orb.
    ///
    /// `writingNotes` and the diarizing strip each draw the orb for the job they are
    /// reporting on, and they draw it larger and beside the progress. While either is up,
    /// the heading's mark is still: the same word twice, on two canvases, is a redundancy
    /// and a battery cost rather than emphasis.
    private var isHeaderOrbAnimated: Bool {
        meeting.status.isActive && !isWritingNotes && !diarization.isRunning(meeting.id)
    }

    private var actions: some View {
        HStack(spacing: DS.Space.s) {
            CopyButton(text: copyText, help: "Copy \(tab.title.lowercased()) to clipboard")

            Menu {
                ForEach(LLMProviderID.allCases) { provider in
                    Button(regenerateTitle(provider)) {
                        // Switch to Notes first: the progress this starts is only visible
                        // there, and starting it from the Transcript tab otherwise looks
                        // like the button did nothing.
                        tab = .notes
                        notesService.summarize(meeting, using: provider)
                    }
                }
            } label: {
                Label("Regenerate", systemImage: "arrow.triangle.2.circlepath")
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(!canWriteNotes)
            .help("Write the notes again with a chosen model")

            Menu {
                Button("Rename…") { isRenamingMeeting = true }
                Button("Identify speakers") { diarization.identifySpeakers(in: meeting) }
                    .disabled(!canIdentifySpeakers)
                Button("Rename speakers…") { isRenamingSpeakers = true }
                    .disabled(speakerLabels.isEmpty)
                Divider()
                Button("Export…") { isExporting = true }
                    .disabled(exportText.isEmpty)
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([store.directory(for: meeting.id)])
                }
                if let audio = store.audioURL(for: meeting) {
                    Button("Reveal Recording") {
                        NSWorkspace.shared.activateFileViewerSelecting([audio])
                    }
                }
                Divider()
                Button("Delete…", role: .destructive) { isConfirmingDelete = true }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    private var picker: some View {
        Picker("View", selection: $tab) {
            ForEach(Tab.allCases) { tab in
                Text(tab.title).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, DS.Space.l)
        .padding(.vertical, DS.Space.s)
    }

    /// Uses the same reconciled rows as the Actions tab. A candidate remains something
    /// to prepare, a proposal remains a draft to review, and only an action record counts
    /// as completed. This strip is a doorway to those records, never another approval.
    private var followUpKey: String {
        let liveCandidates = contextStore.current?.meetingID == meeting.id
            ? contextStore.current?.candidateActions.count ?? 0 : 0
        let actions = (store.meeting(id: meeting.id) ?? meeting).agentActions
        let completed = actions.count
        return "\(meeting.id)-\(meeting.status.displayName)-\(agent.revision)-"
            + "\(agent.isThinking(meeting.id))-\(liveCandidates)-\(completed)"
    }

    private func currentFollowUpSummary() -> (message: String, action: String)? {
        let pending = agent.reconciled(for: meeting.id).rowCount
        if pending > 0 {
            return (pending == 1 ? "A follow-up needs your review."
                                 : "\(pending) follow-ups need your review.", "Review follow-ups")
        }
        if agent.isThinking(meeting.id) {
            return ("Checking this meeting for follow-ups…", "View progress")
        }
        let records = (store.meeting(id: meeting.id) ?? meeting).agentActions
        let failed = records.filter { !$0.succeeded }.count
        if failed > 0 {
            return (failed == 1 ? "A follow-up needs attention."
                                : "\(failed) follow-ups need attention.", "See what happened")
        }
        let completed = records.count
        if completed > 0 {
            return (completed == 1 ? "A follow-up is complete."
                                   : "\(completed) follow-ups are complete.", "See what happened")
        }
        return nil
    }

    private func followUpLink(_ summary: (message: String, action: String)) -> some View {
        HStack(spacing: DS.Space.m) {
            Image(systemName: "arrow.turn.down.right")
                .foregroundStyle(DS.Color.textSecondary)
                .accessibilityHidden(true)
            Text(summary.message)
                .font(DS.Font.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: DS.Space.s)
            Button(summary.action) { tab = .actions }
                .buttonStyle(.bordered)
        }
        .padding(.horizontal, DS.Space.l)
        .padding(.vertical, DS.Space.s)
        .background(DS.Color.groupedFill)
        .overlay(alignment: .bottom) { Divider() }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .notes:
            if isWritingNotes {
                writingNotes
            } else if let notes, !notes.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: DS.Space.m) {
                        MarkdownView(markdown: notes)
                        if let model = meeting.notesModel {
                            Text("Written by \(model)")
                                .font(DS.Font.caption)
                                .foregroundStyle(DS.Color.textTertiary)
                        }
                    }
                    .padding(DS.Space.l)
                    // Notes are prose, and a detail pane on a wide display is far wider
                    // than a line anyone wants to read. Nothing else goes behind them: a
                    // dotted field under long-form text is texture in the way of reading.
                    .frame(maxWidth: DS.Size.readingWidth, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                OrbUnavailableView(
                    emptyOrb,
                    title: "No notes",
                    message: notesPlaceholder
                )
            }
        case .transcript:
            if segments.isEmpty {
                OrbUnavailableView(
                    emptyOrb,
                    title: "No transcript",
                    message: transcriptPlaceholder
                )
            } else {
                VStack(spacing: 0) {
                    // The finals verification in the final pass's own words. `transcriptPass`
                    // is what `FinalTranscriptService` recorded after Stop: whether the
                    // transcript was checked again against the recording, or the live tier
                    // was kept and why. Nil (older meetings) is unknown, so the slot stays
                    // empty rather than claiming either.
                    if let verification = transcriptVerification {
                        Text(verification)
                            .font(DS.Font.caption)
                            .foregroundStyle(DS.Color.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, DS.Space.l)
                            .padding(.vertical, DS.Space.s)
                        Divider()
                    }
                    TranscriptView(segments: segments, speakerNames: meeting.speakerNames, focus: transcriptFocus,
                                   onFocusHandled: { navigation.transcriptFocus = nil })
                }
            }
        case .actions:
            MeetingActionsView(meeting: meeting)
        }
    }

    /// The `.summarizing` state, with whatever the generator last said it was doing.
    ///
    /// A meeting summarised in one pass has no measurable progress — it is one generation
    /// of unknown length — so the bar is indeterminate until the map step gives it a
    /// fraction to show.
    private var writingNotes: some View {
        VStack(spacing: DS.Space.m) {
            // An orb rather than a spinner, because this wait is minutes long and a spinner
            // that has been turning for four minutes tells you nothing you didn't know a
            // second in. The determinate bar still appears underneath once the map step has
            // a fraction to report.
            ThinkingOrb(state: .composing, isInline: false)
            if let fraction = notesService.step(for: meeting.id)?.fraction {
                ProgressView(value: fraction)
                    .frame(width: DS.Size.progressWidth)
            }
            Text(notesService.step(for: meeting.id)?.message ?? MeetingStatus.summarizing.displayName)
                .font(DS.Font.callout)
                .foregroundStyle(DS.Color.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .dottedField(opacity: DS.Opacity.fieldFaint)
    }

    /// The orb an empty tab shows: the state of whatever is standing between the user and
    /// the thing that is missing, not the emptiness itself.
    ///
    /// A transcript that is empty because the recording is still being transcribed shows
    /// `working`, not a shrug — the tab is then telling the same story as the heading and
    /// the list row, in the same shape. Once nothing is running, the cause is simply that
    /// there is nothing yet, which is `breathing`.
    private var emptyOrb: OrbGeometry.State { meeting.status.orb ?? .breathing }

    /// The `.diarizing` state. Progress is a real fraction here — the segmentation model
    /// works through the recording in fixed chunks and says how many it has done — so the
    /// bar is determinate from the first one.
    private var identifyingSpeakers: some View {
        HStack(spacing: DS.Space.m) {
            // `solving` means diarization and only diarization, so this strip is where a
            // person learns that shape. At the inline size, because it can overlap with
            // the notes orb — a user can ask for speakers while a regeneration runs — and
            // twenty points of inline tuning is a tenth of the dots of the one below it.
            LabeledOrb(
                state: .solving,
                title: MeetingStatus.diarizing.displayName,
                size: DS.Size.orbInline
            )
            ProgressView(value: diarization.fraction(for: meeting.id) ?? 0)
                .frame(width: DS.Size.progressWidth)
            Spacer()
        }
        .padding(.horizontal, DS.Space.l)
        .padding(.vertical, DS.Space.s)
        .background(DS.Color.groupedFill)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var isWritingNotes: Bool { notesService.isRunning(meeting.id) }

    /// The one-time offer (M-15), or nil when this meeting does not earn it.
    ///
    /// Asked here rather than shown over the list because this is the one screen where
    /// the transcript that proves there was somebody else is already on the words. The
    /// decision itself is `DiarizationOffer`'s, which is pure and therefore testable
    /// without a window.
    private var diarizeOffer: DiarizationOffer.Offer? {
        guard DiarizationOffer.shouldOffer(
            segments: segments,
            isFinished: meeting.status == .done,
            diarizationEnabled: settings.meetingsDiarize,
            dismissed: settings.meetingsDiarizeOfferDismissed
        ) else { return nil }
        return DiarizationOffer.offer
    }

    /// What turning it on costs, in the words it costs, with the two answers.
    ///
    /// "Turn On" records an explicit answer before it fetches anything, so the offer
    /// cannot come back on the next meeting and the switch cannot fall back to the
    /// default underneath the download. Nothing is fetched without this press — a
    /// feature that is on by default must still be *offered*, and offered once.
    private func diarizeOfferCard(_ offer: DiarizationOffer.Offer) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            Text(offer.title)
                .font(DS.Font.body)
            Text(offer.message)
                .font(DS.Font.caption)
                .foregroundStyle(DS.Color.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: DS.Space.s) {
                Spacer()
                Button(offer.notNowTitle) { settings.meetingsDiarizeOfferDismissed = true }
                Button(offer.turnOnTitle) {
                    settings.chooseDiarization(true)
                    models.prepareDiarizer()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, DS.Space.l)
        .padding(.vertical, DS.Space.m)
        .background(DS.Color.groupedFill)
        .overlay(alignment: .bottom) { Divider() }
    }

    /// Not while extracting either: that pass still owns the meeting, and Regenerate would do
    /// nothing until it finished.
    private var canWriteNotes: Bool { !isWritingNotes && !segments.isEmpty && meeting.status != .extracting }

    /// Speakers can only be identified while the recording still exists — the transcript
    /// alone has nothing to cluster.
    /// A refusal the person has dismissed, and the derived refusal it silences.
    @State private var dismissedRefusal = false

    /// What to show as the refusal: the service's own, or the one the meeting's
    /// facts imply — unless the person has dismissed it.
    private var refusalToShow: String? {
        if dismissedRefusal { return nil }
        return diarization.refusal(for: meeting.id) ?? derivedRefusal
    }

    /// The refusal the meeting's own facts imply, when the service has none in
    /// memory — a refusal recorded in a previous session is still true.
    private var derivedRefusal: String? {
        guard meeting.status != .recording else { return nil }
        let decision = DiarizationEligibility.decision(
            for: .system,
            captureIntegrity: meeting.captureIntegrity,
            hasAudio: store.audioURL(for: meeting) != nil,
            recordingSeconds: meeting.captureIntegrity?.recordedSeconds)
        // Only the incomplete-remote-audio refusal is worth a banner. A meeting
        // whose recording was released is a normal configuration — keep-audio is
        // off by default — and a banner on every finished meeting is a banner
        // nobody reads.
        guard decision == .refuseIncompleteRemoteAudio else { return nil }
        return decision.problem
    }

    private var canIdentifySpeakers: Bool {
        !diarization.isRunning(meeting.id)
            && !segments.isEmpty
            && store.audioURL(for: meeting) != nil
            && DiarizationEligibility.decision(
                captureIntegrity: meeting.captureIntegrity,
                hasAudio: true,
                recordingSeconds: meeting.captureIntegrity?.recordedSeconds)
                != .refuseIncompleteRemoteAudio
    }

    /// The key `.task` watches: model writes, plus the finishing status change that puts
    /// hand-written notes on the page when automatic generation is off.
    private var notesKey: String {
        "\(meeting.id)-\(meeting.status.displayName)-\(notesService.revision)"
    }

    /// The provider the meeting-notes role resolves to right now — the effective choice, so
    /// a role pointed at something unavailable marks the model that would actually run.
    /// Read from the role store, not a stored provider setting: the role screen is the one
    /// place that choice lives, and a second copy is how this menu marked the wrong row as
    /// "(default)".
    private var defaultNotesProvider: LLMProviderID {
        switch ModelRoleStore.shared.resolution(for: .meetingNotes).effective {
        case .builtIn, .installedModel, .app: .appLLM
        case .appleFoundation: .appleFoundation
        case .cloud: .openRouter
        case .localServer: .localServer
        }
    }

    private func regenerateTitle(_ provider: LLMProviderID) -> String {
        // The app-model row names the file the runtime will actually load — the built-in
        // download or an installed model — rather than the kind's generic name.
        let name = provider == .appLLM
            ? ModelRoleStore.shared.displayName(for: .builtIn, role: .meetingNotes)
            : provider.displayName
        return provider == defaultNotesProvider ? "\(name) (default)" : name
    }

    /// Says why there is nothing to read. A failure is not one of the cases: that is the
    /// banner's job, and it belongs there whether or not there are older notes underneath.
    private var notesPlaceholder: String {
        switch meeting.status {
        case .recording, .transcribing: return "Notes are written once the recording is transcribed."
        case .failed(let reason): return reason
        default:
            return segments.isEmpty
                ? "There is nothing in this transcript to write notes from."
                : "Nothing has been written yet. Regenerate writes notes from the transcript."
        }
    }

    private var transcriptPlaceholder: String {
        switch meeting.status {
        case .recording: "Speech appears here as each window of audio is transcribed."
        case .transcribing: "Finishing the last windows of audio…"
        case .diarizing: "Telling the speakers apart…"
        case .failed(let reason): reason
        default: "Nothing was recognised in this recording."
        }
    }

    /// Whether the finished transcript was checked again after the meeting, in plain
    /// words. Read off the store rather than the captured copy — the final pass saves
    /// while this pane may be open — and nil whenever the pass has not reported, so an
    /// in-flight or pre-pass meeting shows no claim at all. The `live-only:` values are
    /// the pass's own documented reasons; "audio-incomplete" already has its header
    /// warning and is not repeated here.
    private var transcriptVerification: String? {
        let pass = store.meeting(id: meeting.id)?.transcriptPass ?? meeting.transcriptPass
        switch pass {
        case "long-window":
            return "Checked again against the recording after the meeting."
        case "live-only:rejected":
            return "Checked again after the meeting, but the live transcript was kept for "
                + "the part of the recording that was incomplete."
        case "live-only:failed":
            return "The re-check could not finish, so the live transcript was kept."
        case "live-only:no-audio":
            return "No recording was kept to check against — this is the live transcript."
        case "live-only:audio-incomplete":
            // The recording stopped saving; the live transcript was kept and
            // never checked again, which is its own sentence.
            return "The recording stopped saving, so the live transcript was kept and not "
                + "checked again."
        default:
            if let pass, pass.hasPrefix("live-only:") {
                return "This is the live transcript; it was not checked again."
            }
            return nil
        }
    }

    // MARK: - Export

    private var copyText: String {
        switch tab {
        case .notes: notes ?? ""
        case .transcript: segments.plainText(speakerNames: meeting.speakerNames)
        // Nothing on the Actions tab is text the user would want on the clipboard: the
        // proposals are questions and the records are links, both of which have their own
        // buttons.
        case .actions: ""
        }
    }

    private var exportText: String { copyText }

    private var exportType: UTType {
        tab == .notes ? TextDocument.markdown : .plainText
    }

    private var exportName: String {
        let date = meeting.start.formatted(.iso8601.year().month().day())
        return "\(date) \(meeting.title) \(tab.title)"
    }
}

/// The document `fileExporter` needs. Text either way; the content type decides whether the
/// saved file is `.md` or `.txt`.
struct TextDocument: FileDocument {
    static let markdown = UTType(filenameExtension: "md") ?? .plainText
    static var readableContentTypes: [UTType] { [.plainText, markdown] }

    let text: String
    let contentType: UTType

    init(text: String, contentType: UTType = .plainText) {
        self.text = text
        self.contentType = contentType
    }

    init(configuration: ReadConfiguration) throws {
        let data = configuration.file.regularFileContents ?? Data()
        text = String(decoding: data, as: UTF8.self)
        contentType = configuration.contentType
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

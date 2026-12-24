import SwiftUI

/// The meeting that is recording right now.
///
/// Two meters stacked rather than one: the whole design rests on keeping your microphone
/// and the room's audio apart, and seeing both move is the only way to notice that the tap
/// never started — a single mixed meter would look perfectly healthy while half the
/// conversation went missing.
struct MeetingLiveView: View {
    @Bindable var session: MeetingSession

    @State private var controller = MeetingController.shared
    @State private var store = MeetingStore.shared
    @State private var isRenamingMeeting = false
    @State private var followsLatest = true
    @State private var readerIsScrolling = false

    var body: some View {
        base
    }

    private var base: some View {
        VStack(spacing: 0) {
            header
            Divider()
            transcript
        }
        .sheet(isPresented: $isRenamingMeeting) {
            RenameMeetingSheet(meeting: session.meeting) { title in
                store.rename(session.meeting, to: title)
            }
        }
    }

    /// A self-test must not end up with a button that opens a window.
    private var showsConsole: Bool {
        MeetingConsolePolicy.shouldPresent(isSelfTest: AppRuntimeEnvironment.isSelfTestActive)
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: DS.Space.m) {
            HStack(spacing: DS.Space.l) {
                // `weaving` rather than `listening`: a meeting arrives on two channels, and
                // three strands plaiting is what the app is actually doing with them — your
                // microphone and the room's output braided into one ordered transcript.
                // Dictation, which has one voice, gets `listening` instead.
                ThinkingOrb(state: .weaving, isInline: false, isAnimated: session.isRecording)

                VStack(alignment: .leading, spacing: DS.Space.xxs) {
                    Text(session.meeting.title)
                        .font(DS.Font.title3)
                        .onTapGesture(count: 2) { isRenamingMeeting = true }
                        .help("Double-click to rename")
                    // The red dot means capture is running. Between Stop and the last
                    // transcription window the session still exists but is no longer
                    // recording, so the dot must go and words must say what is
                    // happening instead — otherwise the mark, and its VoiceOver label,
                    // claim a recording that has already stopped.
                    if session.isRecording {
                        RecordingIndicator(elapsed: session.elapsed)
                    } else {
                        HStack(spacing: DS.Space.s) {
                            Image(systemName: "hourglass")
                                .foregroundStyle(DS.Color.textSecondary)
                                .accessibilityHidden(true)
                            Text("Finishing this recording.")
                                .font(DS.Font.subheadline)
                                .foregroundStyle(DS.Color.textSecondary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Finishing this recording.")
                    }
                }
                Spacer()
                // Grouped rather than left in the row's own spacing: the two controls at
                // the end answer the same question — what happens to this recording next
                // — and a loose gap between them reads as two unrelated things.
                HStack(spacing: DS.Space.s) {
                    // Gated with the sheet, not only the sheet. A self-test that drew the
                    // button without the panel behind it would carry a control that does
                    // nothing, which is the one state this whole gate exists to prevent.
                    if showsConsole { consoleButton }
                    Button {
                        Task { await controller.stop() }
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DS.Color.record)
                }
            }

            VStack(spacing: DS.Space.s) {
                track(label: "You", level: session.micLevel, isActive: session.isRecording)
                track(
                    label: "Others",
                    level: session.systemLevel,
                    isActive: session.isRecording && session.systemAudioProblem == nil
                )
            }

            if let problem = session.systemAudioProblem {
                HStack(spacing: DS.Space.s) {
                    Image(systemName: "speaker.slash")
                        .foregroundStyle(DS.Color.warning)
                    Text(problem)
                        .font(DS.Font.caption)
                        .foregroundStyle(DS.Color.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Open Settings…") { Permissions.openSystemAudioSettings() }
                        .buttonStyle(.link)
                }
            }

            // The recording's own file, not the tap: skipped for disk space at start,
            // or stopped by the writer's first write error (M-10). Same shape as the
            // row above, without the settings button — there is no single pane to open.
            if session.liveTranscriptPaused {
                Label("Recording continues. Some live transcription may pause.", systemImage: "pause.circle")
                    .font(DS.Font.caption)
                    .foregroundStyle(DS.Color.warning)
            }
            // The actionable coverage sentence, when there is one: it names the
            // channel and the problem, which the generic banner does not.
            if let coverage = session.coverageWarningMessage {
                Label(coverage, systemImage: "exclamationmark.triangle")
                    .font(DS.Font.caption)
                    .foregroundStyle(DS.Color.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(session.healthWarnings.filter { $0.message != session.audioProblem }, id: \.self) { issue in
                Label(issue.message, systemImage: "exclamationmark.triangle")
                    .font(DS.Font.caption)
                    .foregroundStyle(DS.Color.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let problem = session.audioProblem {
                HStack(spacing: DS.Space.s) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(DS.Color.warning)
                    Text(problem)
                        .font(DS.Font.caption)
                        .foregroundStyle(DS.Color.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
            }
        }
        .padding(DS.Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Texture, not a second animation. The `weaving` orb above is the one canvas this
        // pane is allowed to turn, and it has to keep turning for as long as the meeting
        // runs; a field is drawn once and then free, which is the only kind of decoration
        // a screen that is also transcribing two audio tracks can afford.
        .dottedField(opacity: DS.Opacity.fieldFaint, fade: .top)
    }

    private func track(label: String, level: Float, isActive: Bool) -> some View {
        HStack(spacing: DS.Space.m) {
            Text(label)
                .font(DS.Font.caption)
                .foregroundStyle(DS.Color.textSecondary)
                .frame(width: DS.Size.trackLabelWidth, alignment: .leading)
            LevelBar(level: level, isActive: isActive)
        }
    }

    // MARK: - The meeting panel

    /// Opens the panel over the meeting that is still running.
    ///
    /// Bordered, not prominent, and never red: the one prominent control in this header is
    /// Stop, and a second prominent button would make stopping a choice rather than the
    /// obvious one. The panel is the thing you *may* open, not the thing that is happening.
    private var consoleButton: some View {
        Button {
            MeetingConsoleWindowController.shared.show(session: session)
        } label: {
            Label("Meeting panel", systemImage: "sidebar.trailing")
        }
        .buttonStyle(.bordered)
        // ⌘⇧M, checked free: the app's own shortcuts are ⌘⇧R (record or stop a meeting),
        // ⌘O, ⌘, and ⌘Q in `NextNotesApp`, and ⌘N in the dictionary panel. Nothing else
        // in the tree takes a ⇧-modified letter, and there is no menu item behind it —
        // like ⌘⇧R, it only fires while Next Notes is frontmost, which is where you are.
        .keyboardShortcut("m", modifiers: [.command, .shift])
        .help("Notes, actions, earlier meetings and your assistant, over the meeting")
    }

    // MARK: - Transcript

    private var hasProvisional: Bool {
        session.provisionalText.values.contains { !$0.isEmpty }
    }

    @ViewBuilder
    private var transcript: some View {
        if session.segments.isEmpty && !hasProvisional {
            waiting
        } else {
            // Follow only while the reader is at the latest line. A new final may arrive
            // while someone is reading an earlier decision; content growth alone must not
            // turn that into a request to jump back to the bottom.
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    TranscriptView(
                        segments: session.segments,
                        speakerNames: session.meeting.speakerNames,
                        onLiveScrollPosition: { isNearBottom in
                            // A final grows the content, too. Only the person's scroll
                            // changes the choice to follow the latest line.
                            followsLatest = LiveTranscriptFollow.choice(
                                current: followsLatest,
                                readerIsScrolling: readerIsScrolling,
                                isNearBottom: isNearBottom
                            )
                        },
                        onLiveScrollPhase: { phase, isNearBottom in
                            if phase == .interacting || phase == .decelerating {
                                readerIsScrolling = true
                                followsLatest = isNearBottom
                            } else if phase == .idle, readerIsScrolling {
                                readerIsScrolling = false
                                followsLatest = isNearBottom
                            }
                        }
                    )
                        .onChange(of: session.segments.count, initial: true) { _, _ in
                            guard followsLatest, !readerIsScrolling,
                                  let last = session.segments.last else { return }
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if !followsLatest, let last = session.segments.last {
                                Button("Latest line", systemImage: "arrow.down.to.line") {
                                    followsLatest = true
                                    proxy.scrollTo(last.id, anchor: .bottom)
                                }
                                .buttonStyle(.bordered)
                                .padding(DS.Space.m)
                            }
                        }
                }
                if hasProvisional {
                    provisionalBand
                }
            }
        }
    }

    /// Early ASR for the open window — italic secondary ink so it does not read as a
    /// committed turn. Finals replace it as soon as the sentence split lands.
    private var provisionalBand: some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            Divider()
            if let you = session.provisionalText[.mic], !you.isEmpty {
                provisionalLine(speaker: "You", text: you)
            }
            if let others = session.provisionalText[.system], !others.isEmpty {
                provisionalLine(speaker: "Others", text: others)
            }
        }
        .padding(.horizontal, DS.Space.l)
        .padding(.vertical, DS.Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func provisionalLine(speaker: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.xxs) {
            Text(speaker)
                .font(DS.Font.caption)
                .foregroundStyle(DS.Color.textTertiary)
            Text(text)
                .font(DS.Font.transcript)
                .foregroundStyle(DS.Color.textSecondary)
                .italic()
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: DS.Size.readingWidth, alignment: .leading)
        }
    }

    /// Before any provisional or final has come back.
    ///
    /// Set in the empty state's own type on the empty state's own field, but deliberately
    /// **without an orb**. `OrbUnavailableView` would put a 96pt `weaving` orb here while
    /// the header is already turning a 64pt one four inches above it: the same word said
    /// twice, on a second canvas, on the one screen in the app that is simultaneously
    /// recording two audio streams and running Parakeet over them.
    ///
    /// The words follow capture, not colour: once Stop has been pressed the meeting is
    /// finishing rather than listening, even when no line has arrived yet.
    private var waiting: some View {
        VStack(spacing: DS.Space.s) {
            Text(session.isRecording ? "Listening" : "Finishing")
                .font(DS.Font.emptyStateTitle)
                .foregroundStyle(DS.Color.text)
            Text(session.isRecording
                 ? "Speech is transcribed in short windows, so the first lines appear within "
                   + "a few seconds."
                 : "Finishing the last windows of audio…")
                .font(DS.Font.emptyStateMessage)
                .foregroundStyle(DS.Color.textSecondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: DS.Size.emptyStateWidth)
        .padding(DS.Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .dottedField(opacity: DS.Opacity.fieldFaint)
    }
}

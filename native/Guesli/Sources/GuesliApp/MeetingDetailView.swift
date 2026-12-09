import SwiftUI
import GuesliCore

private enum MeetingDocumentMode: Hashable {
    case notes
    case transcript
}

private enum RecordingContentMode: Hashable {
    case notes
    case live
}

private enum ManualNotesSaveStatus {
    case saved
    case saving

    var label: String {
        switch self {
        case .saved: return String(localized: "Saved")
        case .saving: return String(localized: "Saving...")
        }
    }
}

// Wrapper views that isolate observation of liveMeetingTranscript.
// Without these, MeetingDetailView.body would observe the property and
// re-evaluate on every chunk (every ~5s), re-rendering the entire detail view.
// Each wrapper is the sole observer — MeetingDetailView passes appState by
// reference and never reads liveMeetingTranscript in its own body.
private struct LiveTranscriptSection: View {
    let appState: AppState
    let transcriptPrefix: String

    init(appState: AppState, transcriptPrefix: String = "") {
        self.appState = appState
        self.transcriptPrefix = transcriptPrefix
    }

    var body: some View {
        let prior = transcriptPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let live = appState.liveMeetingTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let transcript = [prior, live].filter { !$0.isEmpty }.joined(separator: "\n\n— Resumed —\n\n")
        LiveTranscriptView(
            transcript: transcript,
            placeholder: appState.config.resolvedMeetingProcessingMode == .post
                ? String(localized: "Recording… transcript after meeting")
                : String(localized: "Waiting for speech…"),
            partialYou: appState.liveMeetingPartialYou,
            partialOthers: appState.liveMeetingPartialOthers
        )
    }
}

struct MeetingDetailView: View {
    let meeting: MeetingRecord?
    let controller: GuesliController
    let appState: AppState
    let onBack: (() -> Void)?
    let backLabel: String
    @State private var isSummarizing = false
    @State private var isRetranscribing = false
    @State private var isEditingNotes = false
    @State private var isEditingTranscript = false
    @State private var editableTitle: String
    @State private var editableNotes: String
    @State private var editableTranscript: String
    @State private var editableManualNotes: String
    @State private var loadedMeetingID: Int64?
    @State private var manualNotesSaveStatus: ManualNotesSaveStatus = .saved
    @State private var manualEditorCommand: MarkdownEditorCommand?
    @State private var pendingTemplateID: String
    @State private var documentMode: MeetingDocumentMode
    @State private var recordingMode: RecordingContentMode = .notes
    @State private var titleSaveTask: DispatchWorkItem?
    @State private var notesSaveTask: DispatchWorkItem?
    @State private var transcriptSaveTask: DispatchWorkItem?
    @State private var manualNotesSaveStatusTask: DispatchWorkItem?
    @State private var summaryErrorMessage: String?
    @State private var retranscriptionErrorMessage: String?
    @State private var showDeleteConfirmation = false
    @State private var transcriptResummaryPromptMeetingID: Int64?
    @State private var transcriptEditOriginalTranscript: String?
    @State private var transcriptEditHadStructuredNotes = false
    @State private var showFolderPopover = false
    @State private var showNewFolderPrompt = false
    @State private var newFolderName = ""
    @State private var threadContext: MeetingThreadContext?
    @State private var recordingSeekRequest: MeetingRecordingSeekRequest?
    @State private var previousMeeting: MeetingRecord?
    @State private var showsArchiveChat = false
    @State private var pendingRetranscription: MeetingRecord?

    init(
        meeting: MeetingRecord?,
        controller: GuesliController,
        appState: AppState,
        onBack: (() -> Void)? = nil,
        backLabel: String = String(localized: "Back to Meetings")
    ) {
        self.meeting = meeting
        self.controller = controller
        self.appState = appState
        self.onBack = onBack
        self.backLabel = backLabel
        let initialTemplateID = meeting.map { controller.meetingTemplateSnapshot(for: $0).id } ?? controller.defaultMeetingTemplate().id
        _editableTitle = State(initialValue: meeting?.title ?? "")
        _editableNotes = State(initialValue: meeting.map { Self.notesContent(for: $0) } ?? "")
        _editableTranscript = State(initialValue: meeting?.rawTranscript ?? "")
        _editableManualNotes = State(initialValue: meeting?.manualNotes ?? "")
        _loadedMeetingID = State(initialValue: meeting?.id)
        _pendingTemplateID = State(initialValue: initialTemplateID)
        _documentMode = State(initialValue: meeting.map(Self.defaultDocumentMode(for:)) ?? .notes)
    }

    var body: some View {
        Group {
            if let meeting {
                VStack(alignment: .leading, spacing: 0) {
                    header(meeting)

                    if let predecessor = previousMeeting {
                        PreviousMeetingContextView(meeting: predecessor) {
                            controller.showMeetingDocument(id: predecessor.id)
                        }
                    }

                    Divider()
                        .background(GuesliTheme.surfaceBorder)

                    if let summaryError = meeting.summaryError,
                       !summaryError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        summaryFailureBanner(message: summaryError, meeting: meeting)
                    }

                    if meeting.status == .failed {
                        MeetingProcessingFailedBanner(
                            canRetry: Self.showsRetranscribeAction(for: meeting),
                            isRetrying: isRetranscribing,
                            onRetry: { pendingRetranscription = meeting }
                        )
                    }

                    if meeting.summaryIsStale,
                       meeting.summaryStalenessDismissedRevision != meeting.contentRevision {
                        summaryStalenessBanner(meeting)
                    }

                    MeetingProcessingHistoryView(meeting: meeting, attempts: controller.meetingProcessingAttempts(id: meeting.id),
                        onCancel: { controller.cancelMeetingProcessing(id: meeting.id) })
                        .padding(.horizontal, 40)
                        .padding(.vertical, GuesliTheme.spacing8)

                    MeetingQuickActionsView(appState: appState, meeting: meeting)
                        .padding(GuesliTheme.spacing16)
                    if let source = appState.archiveChatSource, source.meetingID == meeting.id {
                        VStack(alignment: .trailing, spacing: 0) {
                            Button {
                                appState.archiveChatSource = nil
                            } label: {
                                Label("Close Source", systemImage: "xmark")
                            }
                            .buttonStyle(.plain)
                            ArchiveChatSourceView(source: source, meeting: meeting)
                        }
                        .frame(maxHeight: 340)
                        .padding(.horizontal, 40)
                    }
                    content(for: meeting)
                }
                .background(GuesliTheme.backgroundBase)
                .onAppear {
                    threadContext = controller.meetingThreadContext(for: meeting.id)
                    previousMeeting = threadContext?.predecessor ?? controller.previousRecurringMeeting(for: meeting.id)
                }
                .onChange(of: meeting.id) { _, _ in
                    syncLocalState(with: meeting)
                }
                .onChange(of: meeting.status) { _, _ in
                    syncLocalState(with: meeting)
                }
                .onChange(of: meeting.followUpToID) { _, _ in
                    syncLocalState(with: meeting)
                }
                .onChange(of: meeting.manualNotes) { _, _ in
                    syncManualNotesState(with: meeting)
                }
                .onChange(of: appState.config.customMeetingTemplates) { _, _ in
                    syncPendingTemplateSelectionIfNeeded(for: meeting)
                }
            } else {
                VStack(spacing: GuesliTheme.spacing12) {
                    Text("No meeting selected")
                        .font(GuesliTheme.title3())
                        .foregroundStyle(GuesliTheme.textSecondary)
                    Text("Choose a meeting from the Meetings browser to open it here.")
                        .font(GuesliTheme.callout())
                        .foregroundStyle(GuesliTheme.textTertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(GuesliTheme.backgroundBase)
            }
        }
        .sheet(isPresented: $showsArchiveChat) {
            if let meeting {
                MeetingArchiveChatView(appState: appState, controller: controller, scope: .meeting(meeting.id))
            }
        }
        .alert("Couldn't Save Summary", isPresented: summaryErrorBinding) {
            Button("OK", role: .cancel) {
                summaryErrorMessage = nil
            }
        } message: {
            Text(summaryErrorMessage ?? String(localized: "The updated meeting notes could not be saved."))
        }
        .alert("Re-transcribe Meeting?", isPresented: Binding(
            get: { pendingRetranscription != nil },
            set: { if !$0 { pendingRetranscription = nil } }
        )) {
            Button("Re-transcribe") {
                if let pendingRetranscription { startRetranscription(for: pendingRetranscription) }
                pendingRetranscription = nil
            }
            Button("Cancel", role: .cancel) { pendingRetranscription = nil }
        } message: {
            Text("Re-transcription creates new speaker groups. Names may need to be assigned again. Your saved transcript stays available until a new result succeeds.")
        }
        .alert("Couldn't Re-transcribe Meeting", isPresented: retranscriptionErrorBinding) {
            Button("OK", role: .cancel) {
                retranscriptionErrorMessage = nil
            }
        } message: {
            Text(retranscriptionErrorMessage ?? String(localized: "The saved recording could not be re-transcribed."))
        }
        .alert("Re-summarize Notes?", isPresented: transcriptResummaryPromptBinding) {
            Button("Re-summarize") {
                resummarizeAfterTranscriptEdit()
            }
            Button("Not Now", role: .cancel) {
                transcriptResummaryPromptMeetingID = nil
            }
        } message: {
            Text("Your transcript edits may change the generated notes. Re-summarize now to update them from the edited transcript.")
        }
        .alert("Delete Meeting", isPresented: $showDeleteConfirmation) {
            Button("Delete", role: .destructive) {
                if let meeting {
                    controller.deleteMeeting(id: meeting.id)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Are you sure you want to delete this meeting? Saved notes, transcript, and any retained recording will be removed.")
        }
    }

    private func summaryFailureBanner(message: String, meeting: MeetingRecord) -> some View {
        HStack(alignment: .top, spacing: GuesliTheme.spacing8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(GuesliTheme.transcribing)
            VStack(alignment: .leading, spacing: 3) {
                Text("Summary failed — previous notes were kept")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(GuesliTheme.textPrimary)
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(GuesliTheme.textSecondary)
                    .lineLimit(3)
            }
            Spacer(minLength: GuesliTheme.spacing8)
            Button("Try Again") {
                retryFailedSummary(for: meeting)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isSummarizing)
        }
        .padding(.horizontal, 40)
        .padding(.vertical, GuesliTheme.spacing8)
        .background(GuesliTheme.transcribing.opacity(0.10))
    }

    private func summaryStalenessBanner(_ meeting: MeetingRecord) -> some View {
        HStack(alignment: .top, spacing: GuesliTheme.spacing12) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(GuesliTheme.transcribing)
            VStack(alignment: .leading, spacing: 4) {
                Text("Meeting content changed after this summary was created")
                    .font(GuesliTheme.callout())
                    .foregroundStyle(GuesliTheme.textPrimary)
                Text("The saved summary may still contain earlier names or notes.")
                    .font(GuesliTheme.caption())
                    .foregroundStyle(GuesliTheme.textSecondary)
            }
            Spacer(minLength: GuesliTheme.spacing8)
            Button("Update Summary") { retryFailedSummary(for: meeting) }
                .disabled(isSummarizing || isRetranscribing)
            Button("Keep As Is") { controller.dismissMeetingSummaryStaleness(id: meeting.id, expectedContentRevision: meeting.contentRevision) }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.horizontal, 40)
        .padding(.vertical, GuesliTheme.spacing8)
        .background(GuesliTheme.transcribing.opacity(0.10))
    }

    private func retryFailedSummary(for meeting: MeetingRecord) {
        guard !isSummarizing else { return }
        isSummarizing = true
        controller.resummarize(meeting: meeting) { result in
            isSummarizing = false
            switch result {
            case .success:
                if let updated = controller.meeting(id: meeting.id) {
                    syncLocalState(with: updated)
                }
            case .failure(let error):
                if !(error is CancellationError) {
                    summaryErrorMessage = error.localizedDescription
                }
            }
        }
    }

    @ViewBuilder
    private func header(_ meeting: MeetingRecord) -> some View {
        let appliedTemplate = controller.meetingTemplateSnapshot(for: meeting)
        let participants = controller.meetingParticipants(meetingID: meeting.id)
        VStack(alignment: .leading, spacing: GuesliTheme.spacing16) {
            if let onBack {
                Button(action: onBack) {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text(backLabel)
                            .font(GuesliTheme.callout())
                    }
                    .foregroundStyle(GuesliTheme.textSecondary)
                }
                .buttonStyle(.plain)
            }

            HStack(alignment: .top, spacing: GuesliTheme.spacing24) {
                VStack(alignment: .leading, spacing: GuesliTheme.spacing8) {
                    MarqueeTitleTextField(
                        text: $editableTitle,
                        onSubmit: {
                            controller.updateMeetingTitle(id: meeting.id, title: editableTitle)
                        },
                        onTextChange: {
                            debounceSaveTitle(meetingID: meeting.id)
                        }
                    )

                    HStack(spacing: GuesliTheme.spacing8) {
                        Text(formatMeta(meeting))
                            .font(GuesliTheme.callout())
                            .foregroundStyle(GuesliTheme.textSecondary)
                        if let label = SyncOriginDisplay.badgeLabel(forMeetingSource: meeting.source) {
                            SyncOriginBadge(label: label)
                        }
                        templateChip(for: appliedTemplate)
                    }

                    folderPill(for: meeting)

                    if meeting.status == .completed || !meeting.rawTranscript.isEmpty {
                        Button {
                            showsArchiveChat = true
                        } label: {
                            Label("Ask About This Meeting", systemImage: "bubble.left.and.bubble.right")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if !participants.isEmpty {
                        Label {
                            Text(participants.map(\.displayName).joined(separator: ", "))
                                .lineLimit(1)
                                .help(
                                    participants.map { participant in
                                        participant.emailAddress.map { "\(participant.displayName) <\($0)>" }
                                            ?? participant.displayName
                                    }.joined(separator: "\n")
                                )
                        } icon: {
                            Image(systemName: "person.2.fill")
                        }
                        .font(GuesliTheme.callout())
                        .foregroundStyle(GuesliTheme.textSecondary)
                    }

                    threadBreadcrumb
                }

                Spacer(minLength: GuesliTheme.spacing16)

                VStack(alignment: .trailing, spacing: 10) {
                    if showsManualNotesEditor(for: meeting) {
                        recordingControlGroup(for: meeting)
                        if meeting.status == .recording {
                            recordingModePicker
                        }
                    } else {
                        documentModePicker

                        headerActions(for: meeting, appliedTemplate: appliedTemplate)
                    }
                }
            }

            if let savedRecordingPath = meeting.savedRecordingPath,
               FileManager.default.fileExists(atPath: savedRecordingPath) {
                MeetingRecordingPlayerView(
                    recordingPath: savedRecordingPath,
                    meetingID: meeting.id,
                    seekRequest: $recordingSeekRequest
                )
                .id(meeting.id)
            }

            activeMeetingAudioWarningBanner(for: meeting)

            if !showsManualNotesEditor(for: meeting), isRawTranscript(meeting), documentMode == .notes {
                transcriptCTA
            }
        }
        .frame(maxWidth: 980, alignment: .leading)
        .padding(.horizontal, 40)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    @ViewBuilder
    private func content(for meeting: MeetingRecord) -> some View {
        if showsManualNotesEditor(for: meeting) {
            if meeting.status == .recording {
                let isManualNotesEditable = canEditManualNotes(for: meeting)
                let persistedNotes = Self.notesContent(for: meeting)
                let hasPersistedNotes = !meeting.formattedNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !meeting.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ZStack {
                    VStack(alignment: .leading, spacing: GuesliTheme.spacing12) {
                        if hasPersistedNotes {
                            MeetingNotesView(markdown: persistedNotes)
                                .frame(maxWidth: 980, maxHeight: .infinity, alignment: .topLeading)
                        }
                        VStack(alignment: .leading, spacing: GuesliTheme.spacing12) {
                            manualNotesToolbar(for: meeting)
                                .disabled(!isManualNotesEditable)
                            MarkdownRichTextEditor(
                                text: $editableManualNotes,
                                command: $manualEditorCommand,
                                shouldFocus: isManualNotesEditable,
                                isEditable: isManualNotesEditable,
                                onTextChange: { notes in
                                    guard isManualNotesEditable else { return }
                                    saveManualNotes(meetingID: meeting.id, notes: notes)
                                }
                            )
                            .background(GuesliTheme.backgroundBase)
                            .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
                            .overlay(
                                RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall)
                                    .strokeBorder(GuesliTheme.surfaceBorder, lineWidth: 1)
                            )
                            .frame(maxHeight: hasPersistedNotes ? 260 : .infinity)
                        }
                        .frame(maxWidth: 980, maxHeight: hasPersistedNotes ? nil : .infinity, alignment: .topLeading)
                    }
                    .padding(.horizontal, 40)
                    .padding(.top, 12)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .opacity(recordingMode == .notes ? 1 : 0)
                    .allowsHitTesting(recordingMode == .notes)
                    .accessibilityHidden(recordingMode != .notes)

                    LiveTranscriptSection(appState: appState, transcriptPrefix: meeting.rawTranscript)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(recordingMode == .live ? 1 : 0)
                        .allowsHitTesting(recordingMode == .live)
                        .accessibilityHidden(recordingMode != .live)

                }
            } else {
                let isManualNotesEditable = canEditManualNotes(for: meeting)
                let isProcessing = meeting.status == .processing
                VStack(alignment: .leading, spacing: GuesliTheme.spacing12) {
                    if isProcessing {
                        MeetingProcessingDraftSection(
                            appState: appState,
                            controller: controller,
                            meetingID: meeting.id,
                            transcriptPrefix: meeting.rawTranscript
                        )
                    }

                    // Manual notes are read-only while processing; hide the empty editor so the draft gets the space.
                    if !isProcessing || !editableManualNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    manualNotesToolbar(for: meeting)
                        .disabled(!isManualNotesEditable)

                    MarkdownRichTextEditor(
                        text: $editableManualNotes,
                        command: $manualEditorCommand,
                        shouldFocus: false,
                        isEditable: isManualNotesEditable,
                        onTextChange: { notes in
                            guard isManualNotesEditable else { return }
                            saveManualNotes(meetingID: meeting.id, notes: notes)
                        }
                    )
                    .frame(maxWidth: 980, maxHeight: .infinity, alignment: .topLeading)
                    .background(GuesliTheme.backgroundBase)
                    .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
                    .overlay(
                        RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall)
                            .strokeBorder(GuesliTheme.surfaceBorder, lineWidth: 1)
                    )
                    }
                }
                .padding(.horizontal, 40)
                .padding(.top, 12)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        } else if isEditingNotes {
            VStack(alignment: .leading, spacing: GuesliTheme.spacing12) {
                contentToolbar(for: meeting)

                TextEditor(text: $editableNotes)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(GuesliTheme.textPrimary)
                    .scrollContentBackground(.hidden)
                    .padding(GuesliTheme.spacing24)
                    .background(GuesliTheme.backgroundBase)
                    .frame(maxWidth: 980, maxHeight: .infinity, alignment: .topLeading)
                    .onChange(of: editableNotes) { _, _ in
                        debounceSaveNotes(meetingID: meeting.id)
                    }
            }
            .padding(.horizontal, 40)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else if isEditingTranscript {
            VStack(alignment: .leading, spacing: GuesliTheme.spacing12) {
                contentToolbar(for: meeting)

                TextEditor(text: $editableTranscript)
                    .font(.system(size: 14))
                    .foregroundStyle(GuesliTheme.textPrimary)
                    .scrollContentBackground(.hidden)
                    .padding(GuesliTheme.spacing24)
                    .background(GuesliTheme.backgroundBase)
                    .frame(maxWidth: 980, maxHeight: .infinity, alignment: .topLeading)
                    .onChange(of: editableTranscript) { _, _ in
                        debounceSaveTranscript(meetingID: meeting.id)
                    }
            }
            .padding(.horizontal, 40)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            VStack(alignment: .leading, spacing: GuesliTheme.spacing12) {
                contentToolbar(for: meeting)

                ZStack(alignment: .topLeading) {
                    MeetingNotesView(markdown: Self.notesContent(for: meeting))
                        .opacity(documentMode == .notes ? 1 : 0)
                        .allowsHitTesting(documentMode == .notes)
                        .accessibilityHidden(documentMode != .notes)

                    MeetingTranscriptView(
                        transcript: meeting.rawTranscript,
                        attribution: MeetingSpeakerAttribution.decode(meeting.speakerAttributionJSON),
                        seekUnavailableReason: TranscriptRecordingSeek.unavailableReason(for: meeting),
                        onSeekTimestamp: { timestamp in
                            recordingSeekRequest = MeetingRecordingSeekRequest(meeting: meeting, timestamp: timestamp)
                        },
                        onRenameSpeaker: meeting.status == .completed ? { speakerID, newName in
                            controller.renameMeetingSpeaker(id: meeting.id, speakerID: speakerID, expectedTranscriptRevision: meeting.transcriptRevision, to: newName)
                        } : nil
                    )
                        .opacity(documentMode == .transcript ? 1 : 0)
                        .allowsHitTesting(documentMode == .transcript)
                        .accessibilityHidden(documentMode != .transcript)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: 1080, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 40)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private var documentModePicker: some View {
        Picker("", selection: $documentMode) {
            Text("Notes").tag(MeetingDocumentMode.notes)
            Text("Transcript").tag(MeetingDocumentMode.transcript)
        }
        .pickerStyle(.segmented)
        .tint(GuesliTheme.accent)
        .frame(width: 220)
        .disabled(isEditingNotes || isEditingTranscript)
    }

    private var recordingModePicker: some View {
        Picker("", selection: $recordingMode) {
            Text("Notes").tag(RecordingContentMode.notes)
            Text("Live").tag(RecordingContentMode.live)
        }
        .pickerStyle(.segmented)
        .tint(GuesliTheme.accent)
        .frame(width: 180)
    }

    private func showsManualNotesEditor(for meeting: MeetingRecord) -> Bool {
        switch meeting.status {
        case .recording, .processing, .noteOnly, .failed:
            return true
        case .completed:
            return false
        }
    }

    private func canEditManualNotes(for meeting: MeetingRecord) -> Bool {
        meeting.status == .recording || meeting.status == .noteOnly || meeting.status == .failed
    }

    private func isPreparingThisMeeting(_ meeting: MeetingRecord) -> Bool {
        meeting.status == .recording
            && appState.isMeetingStarting
            && !appState.isMeetingRecording
    }

    @ViewBuilder
    private func headerActions(for meeting: MeetingRecord, appliedTemplate: MeetingTemplateSnapshot) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: GuesliTheme.spacing8) {
                resumeChooserIfAvailable(for: meeting)
                templateMenu(for: meeting, appliedTemplate: appliedTemplate)
                exportMenu(for: meeting)
                summaryAction(for: meeting)
                editButton(for: meeting)
                moreActionsMenu(for: meeting)
            }

            VStack(alignment: .trailing, spacing: GuesliTheme.spacing8) {
                HStack(spacing: GuesliTheme.spacing8) {
                    resumeChooserIfAvailable(for: meeting)
                    templateMenu(for: meeting, appliedTemplate: appliedTemplate)
                    exportMenu(for: meeting)
                    summaryAction(for: meeting)
                }
                HStack(spacing: GuesliTheme.spacing8) {
                    editButton(for: meeting)
                    moreActionsMenu(for: meeting)
                }
            }
        }
    }

    @ViewBuilder
    private func summaryAction(for meeting: MeetingRecord) -> some View {
        if isSummarizing {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Summarizing...")
                    .font(.system(size: 11))
                    .foregroundStyle(GuesliTheme.textTertiary)
            }
            .padding(.horizontal, GuesliTheme.spacing8)
        } else {
            iconButton("sparkles", label: primarySummaryActionLabel(for: meeting)) {
                isSummarizing = true
                let completion: (Result<Void, Error>) -> Void = { [meeting] result in
                    isSummarizing = false
                    switch result {
                    case .success:
                        if let updated = controller.meeting(id: meeting.id) {
                            syncLocalState(with: updated)
                        }
                    case .failure(let error):
                        syncPendingTemplateSelectionIfNeeded(
                            for: controller.meeting(id: meeting.id) ?? meeting
                        )
                        if !(error is CancellationError) {
                            summaryErrorMessage = error.localizedDescription
                        }
                    }
                }
                if hasPendingTemplateChange(for: meeting) {
                    controller.applyMeetingTemplate(id: pendingTemplateID, to: meeting, completion: completion)
                } else {
                    controller.resummarize(meeting: meeting, completion: completion)
                }
            }
        }
    }

    @ViewBuilder
    private func editButton(for meeting: MeetingRecord) -> some View {
        iconButton(
            isEditingNotes || isEditingTranscript ? "checkmark.circle" : "pencil",
            label: editButtonLabel
        ) {
            if isEditingNotes {
                notesSaveTask?.cancel()
                notesSaveTask = nil
                controller.updateMeetingNotes(id: meeting.id, notes: editableNotes)
                isEditingNotes = false
            } else if isEditingTranscript {
                guard !isRetranscribing else { return }
                transcriptSaveTask?.cancel()
                transcriptSaveTask = nil
                let shouldPromptForResummary = Self.shouldPromptForTranscriptResummary(
                    hadStructuredNotes: transcriptEditHadStructuredNotes,
                    originalTranscript: transcriptEditOriginalTranscript,
                    editedTranscript: editableTranscript
                )
                controller.updateMeetingTranscript(id: meeting.id, transcript: editableTranscript)
                isEditingTranscript = false
                transcriptEditOriginalTranscript = nil
                transcriptEditHadStructuredNotes = false
                if shouldPromptForResummary {
                    transcriptResummaryPromptMeetingID = meeting.id
                }
            } else if documentMode == .transcript {
                editableTranscript = meeting.rawTranscript
                transcriptEditOriginalTranscript = meeting.rawTranscript
                transcriptEditHadStructuredNotes = meeting.notesState == .structuredNotes
                isEditingTranscript = true
            } else {
                documentMode = .notes
                editableNotes = Self.notesContent(for: meeting)
                isEditingNotes = true
            }
        }
        .disabled(isRetranscribing && !isEditingNotes && !isEditingTranscript)
    }

    @ViewBuilder
    private func retranscribeAction(for meeting: MeetingRecord) -> some View {
        if Self.showsRetranscribeAction(for: meeting) {
            if isRetranscribing {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Re-transcribing...")
                        .font(.system(size: 11))
                        .foregroundStyle(GuesliTheme.textTertiary)
                }
                .padding(.horizontal, GuesliTheme.spacing8)
            } else {
                iconButton("arrow.clockwise", label: "Re-transcribe") {
                    pendingRetranscription = meeting
                }
                .disabled(meeting.status == .recording || meeting.status == .processing || isEditingNotes || isEditingTranscript)
            }
        }
    }

    static func showsRetranscribeAction(for meeting: MeetingRecord) -> Bool {
        [meeting.savedRecordingPath, meeting.micAudioPath, meeting.systemAudioPath].contains {
            $0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
    }

    private func startRetranscription(for meeting: MeetingRecord) {
        isRetranscribing = true
        controller.retranscribe(meeting: meeting) { [meeting] result in
            isRetranscribing = false
            switch result {
            case .success:
                if let updated = controller.meeting(id: meeting.id) {
                    syncLocalState(with: updated)
                }
            case .failure(let error):
                retranscriptionErrorMessage = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func templateMenu(for meeting: MeetingRecord, appliedTemplate: MeetingTemplateSnapshot) -> some View {
        Menu {
            Button {
                pendingTemplateID = MeetingTemplates.autoID
            } label: {
                templateMenuItem(
                    title: MeetingTemplates.auto.title,
                    systemImage: MeetingTemplates.auto.icon,
                    isSelected: pendingTemplateID == MeetingTemplates.autoID
                )
            }

            Section("Built-in Templates") {
                ForEach(controller.builtInMeetingTemplates()) { template in
                    Button {
                        pendingTemplateID = template.id
                    } label: {
                        templateMenuItem(
                            title: template.title,
                            systemImage: template.icon,
                            isSelected: pendingTemplateID == template.id
                        )
                    }
                }
            }

            if !controller.customMeetingTemplates().isEmpty {
                Section("Custom Templates") {
                    ForEach(controller.customMeetingTemplates()) { template in
                        Button {
                            pendingTemplateID = template.id
                        } label: {
                            let resolved = MeetingTemplates.customDefinition(from: template)
                            templateMenuItem(
                                title: template.name,
                                systemImage: resolved.icon,
                                isSelected: pendingTemplateID == template.id,
                                verbatim: true
                            )
                        }
                    }
                }
            }

            Divider()

            Button("Manage Templates…") {
                controller.showMeetingTemplatesManager()
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: iconName(forSelectionOn: meeting, appliedTemplate: appliedTemplate))
                    .font(.system(size: 10))
                Text(labelForSelection(on: meeting, appliedTemplate: appliedTemplate))
                    .font(.system(size: 11, weight: .medium))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9))
            }
            .foregroundStyle(GuesliTheme.textSecondary)
            .padding(.horizontal, GuesliTheme.spacing8)
            .padding(.vertical, 5)
            .background(GuesliTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall)
                    .strokeBorder(GuesliTheme.surfaceBorder, lineWidth: 1)
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    @ViewBuilder
    private func contentToolbar(for meeting: MeetingRecord) -> some View {
        HStack {
            Spacer()

            retranscribeAction(for: meeting)

            if meeting.status == .completed && meeting.notesState == .structuredNotes {
                MeetingFollowUpEmailButton(meeting: meeting, controller: controller, isBackendConfigured: hasApiKey)
            }

            Button(action: {
                controller.copyToClipboard(activeCopyText(for: meeting))
            }) {
                HStack(spacing: 6) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10, weight: .semibold))
                    Text(copyButtonLabel)
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(GuesliTheme.textPrimary)
                .padding(.horizontal, GuesliTheme.spacing12)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall)
                        .fill(GuesliTheme.accent.opacity(0.18))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall)
                        .strokeBorder(GuesliTheme.accent.opacity(0.35), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: 980, alignment: .leading)
    }

    @ViewBuilder
    private func manualNotesToolbar(for meeting: MeetingRecord) -> some View {
        HStack(spacing: GuesliTheme.spacing8) {
            if canEditManualNotes(for: meeting) {
                Text(manualNotesSaveStatus.label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(GuesliTheme.textTertiary)
            }

            Spacer()

            markdownToolbarButton(systemImage: "textformat.size", label: "Heading") {
                manualEditorCommand = MarkdownEditorCommand(kind: .heading)
            }
            markdownToolbarButton(systemImage: "bold", label: "Bold") {
                manualEditorCommand = MarkdownEditorCommand(kind: .bold)
            }
            markdownToolbarButton(systemImage: "list.bullet", label: "Bullet") {
                manualEditorCommand = MarkdownEditorCommand(kind: .bullet)
            }
            markdownToolbarButton(systemImage: "checklist", label: "Checkbox") {
                manualEditorCommand = MarkdownEditorCommand(kind: .checkbox)
            }
        }
        .frame(maxWidth: 980, alignment: .leading)
    }

    @ViewBuilder
    private func statusChip(for meeting: MeetingRecord) -> some View {
        let isPreparing = isPreparingThisMeeting(meeting)
        let isPaused = meeting.status == .recording && appState.isMeetingRecordingPaused
        let label = isPreparing ? String(localized: "Preparing") : isPaused ? String(localized: "Paused") : meeting.status.displayLabel
        let color = isPreparing || isPaused ? GuesliTheme.transcribing : meeting.status.displayColor
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(GuesliTheme.textSecondary)
        }
        .padding(.horizontal, GuesliTheme.spacing8)
        .padding(.vertical, 6)
        .background(GuesliTheme.surfacePrimary)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(GuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func recordingControlGroup(for meeting: MeetingRecord) -> some View {
        if meeting.status == .recording {
            if isPreparingThisMeeting(meeting) {
                meetingPreparationControlGroup(for: meeting)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: GuesliTheme.spacing8) {
                        statusChip(for: meeting)
                        pauseResumeRecordingButton
                        stopRecordingButton
                        discardRecordingButton
                    }
                    .recordingControlsBackground()

                    VStack(alignment: .trailing, spacing: GuesliTheme.spacing8) {
                        statusChip(for: meeting)
                        HStack(spacing: GuesliTheme.spacing8) {
                            pauseResumeRecordingButton
                            stopRecordingButton
                            discardRecordingButton
                        }
                        .recordingControlsBackground()
                    }
                }
            }
        } else if meeting.status == .noteOnly || meeting.status == .failed {
            HStack(spacing: GuesliTheme.spacing8) {
                statusChip(for: meeting)
                retranscribeAction(for: meeting)
                if controller.canDeleteMeeting(meeting) {
                    deleteButton
                }
            }
        } else {
            statusChip(for: meeting)
        }
    }

    @ViewBuilder
    private func resumeChooserIfAvailable(for meeting: MeetingRecord) -> some View {
        if controller.canResumeFinishedMeeting(meeting),
           !appState.isMeetingRecording,
           !appState.isMeetingStarting,
           !isEditingNotes,
           !isEditingTranscript,
           !isSummarizing,
           !isRetranscribing {
            resumeRecordingButton(for: meeting)
        }
    }

    @ViewBuilder
    private func meetingPreparationControlGroup(for meeting: MeetingRecord) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: GuesliTheme.spacing8) {
                statusChip(for: meeting)
                meetingPreparationStatus
                cancelMeetingPreparationButton
            }
            .recordingControlsBackground()

            VStack(alignment: .trailing, spacing: GuesliTheme.spacing8) {
                statusChip(for: meeting)
                HStack(spacing: GuesliTheme.spacing8) {
                    meetingPreparationStatus
                    cancelMeetingPreparationButton
                }
                .recordingControlsBackground()
            }
        }
    }

    @ViewBuilder
    private func markdownToolbarButton(systemImage: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(GuesliTheme.textSecondary)
            .frame(width: 34, height: 30)
            .background(GuesliTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall)
                    .strokeBorder(GuesliTheme.surfaceBorder, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .help(LocalizedStringKey(label))
    }

    @ViewBuilder
    private func exportMenu(for meeting: MeetingRecord) -> some View {
        let currentContent: MeetingExportContent = documentMode == .transcript ? .transcript : .notes
        let currentLabel = documentMode == .transcript ? String(localized: "Export Transcript") : String(localized: "Export Notes")
        Menu {
            Button {
                MeetingExporter.export(meeting: meeting, content: currentContent)
            } label: {
                Label(currentLabel, systemImage: documentMode == .transcript ? "text.quote" : "doc.text")
            }
            Button {
                MeetingExporter.export(meeting: meeting, content: .fullMeeting)
            } label: {
                Label("Export Full Meeting", systemImage: "doc.on.doc")
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 10, weight: .semibold))
                Text("Export")
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(GuesliTheme.textPrimary)
            .padding(.horizontal, GuesliTheme.spacing12)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall)
                    .fill(GuesliTheme.accent.opacity(0.18))
            )
            .overlay(
                RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall)
                    .strokeBorder(GuesliTheme.accent.opacity(0.35), lineWidth: 1)
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(isEditingNotes || isEditingTranscript)
    }

    @ViewBuilder
    private func moreActionsMenu(for meeting: MeetingRecord) -> some View {
        if meeting.savedRecordingPath != nil || controller.canDeleteMeeting(meeting) {
            Menu {
                if let savedRecordingPath = meeting.savedRecordingPath {
                    Button {
                        controller.revealMeetingRecordingInFinder(path: savedRecordingPath)
                    } label: {
                        Label("Show Recording", systemImage: "folder")
                    }
                }

                if controller.canDeleteMeeting(meeting) {
                    if meeting.savedRecordingPath != nil {
                        Divider()
                    }
                    Button(role: .destructive) {
                        showDeleteConfirmation = true
                    } label: {
                        Label("Delete Meeting", systemImage: "trash")
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(GuesliTheme.textSecondary)
                .frame(width: 30, height: 28)
                .background(GuesliTheme.surfacePrimary)
                .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
                .overlay(
                    RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall)
                        .strokeBorder(GuesliTheme.surfaceBorder, lineWidth: 1)
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("More actions")
        }
    }

    private func templateMenuItem(title: String, systemImage: String, isSelected: Bool, verbatim: Bool = false) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isSelected ? "checkmark" : systemImage)
                .frame(width: 12)
            if verbatim {
                Text(verbatim: title)
            } else {
                Text(LocalizedStringKey(title))
            }
        }
    }

    @ViewBuilder
    private func iconButton(_ systemImage: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 10))
                Text(LocalizedStringKey(label))
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(GuesliTheme.textSecondary)
            .padding(.horizontal, GuesliTheme.spacing8)
            .padding(.vertical, 5)
            .background(GuesliTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall)
                    .strokeBorder(GuesliTheme.surfaceBorder, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var deleteButton: some View {
        iconButton("trash", label: "Delete") {
            showDeleteConfirmation = true
        }
    }

    private var meetingPreparationStatus: some View {
        HStack(spacing: 6) {
            ProgressView()
                .controlSize(.small)
                .frame(width: 14, height: 14)
                .accessibilityLabel("Preparing transcription")
            Text(appState.meetingStartStatus ?? String(localized: "Meeting transcription will start shortly."))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(GuesliTheme.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, GuesliTheme.spacing12)
        .padding(.vertical, 7)
        .background(GuesliTheme.surfacePrimary)
        .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
        .overlay(
            RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall)
                .strokeBorder(GuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }

    private var cancelMeetingPreparationButton: some View {
        iconButton("xmark", label: "Cancel") {
            controller.cancelMeetingPreparation()
        }
        .help("Cancel meeting preparation")
    }

    private var pauseResumeRecordingButton: some View {
        let isPaused = appState.isMeetingRecordingPaused
        return Button {
            controller.toggleMeetingRecordingPause()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 10, weight: .semibold))
                Text(isPaused ? "Resume" : "Pause")
                    .font(.system(size: 12, weight: .semibold))
            }
            .fixedSize()
            .foregroundStyle(isPaused ? GuesliTheme.backgroundBase : GuesliTheme.textPrimary)
            .padding(.horizontal, GuesliTheme.spacing12)
            .padding(.vertical, 7)
            .background(isPaused ? GuesliTheme.accent : GuesliTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall)
                    .strokeBorder(isPaused ? GuesliTheme.accent.opacity(0.35) : GuesliTheme.surfaceBorder, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(!appState.isMeetingRecording)
        .help(isPaused ? "Resume recording" : "Pause recording")
    }

    private func resumeRecordingButton(for meeting: MeetingRecord) -> some View {
        Menu {
            Button {
                controller.resumeFinishedMeeting(meetingID: meeting.id)
            } label: {
                Label("Resume recording", systemImage: "record.circle")
            }
            Button {
                controller.startFollowUpMeeting(fromMeetingID: meeting.id)
            } label: {
                Label("Start a follow-up", systemImage: "arrow.turn.down.right")
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "record.circle")
                    .font(.system(size: 10, weight: .semibold))
                Text("Continue")
                    .font(.system(size: 12, weight: .semibold))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(GuesliTheme.backgroundBase)
            .padding(.horizontal, GuesliTheme.spacing12)
            .padding(.vertical, 7)
            .background(GuesliTheme.accent)
            .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Resume recording, or start a follow-up meeting")
    }

    private var stopRecordingButton: some View {
        Button {
            if let meeting {
                flushTitleSave(meetingID: meeting.id)
            }
            controller.stopMeetingRecording()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "stop.fill")
                    .font(.system(size: 10, weight: .semibold))
                Text("Stop")
                    .font(.system(size: 12, weight: .semibold))
            }
            .fixedSize()
            .foregroundStyle(.white)
            .padding(.horizontal, GuesliTheme.spacing12)
            .padding(.vertical, 7)
            .background(GuesliTheme.recording)
            .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
        }
        .buttonStyle(.plain)
        .disabled(!appState.isMeetingRecording)
        .help("Stop recording")
    }

    private var discardRecordingButton: some View {
        iconButton("xmark", label: "Discard") {
            controller.discardMeetingWithConfirmation()
        }
    }

    @ViewBuilder
    private func templateChip(for snapshot: MeetingTemplateSnapshot) -> some View {
        HStack(spacing: 5) {
            Image(systemName: iconName(for: snapshot))
                .font(.system(size: 10))
            Text(snapshot.name)
                .font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(GuesliTheme.accent)
        .padding(.horizontal, GuesliTheme.spacing8)
        .padding(.vertical, 4)
        .background(GuesliTheme.accentSubtle)
        .clipShape(Capsule())
    }

    @ViewBuilder
    private var threadBreadcrumb: some View {
        if let threadContext {
            VStack(alignment: .leading, spacing: 4) {
                if let predecessor = threadContext.predecessor {
                    threadLink(
                        icon: "arrow.turn.left.up",
                        text: String(localized: "Follow-up to: \(predecessor.title)"),
                        targetID: predecessor.id
                    )
                }
                Text("Part \(threadContext.position) of \(threadContext.count)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(GuesliTheme.textTertiary)
                ForEach(threadContext.successors) { successor in
                    threadLink(
                        icon: "arrow.turn.left.down",
                        text: String(localized: "Followed by: \(successor.title)"),
                        targetID: successor.id
                    )
                }
            }
        }
    }

    private func threadLink(icon: String, text: String, targetID: Int64) -> some View {
        Button {
            controller.showMeetingDocument(id: targetID)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .semibold))
                Text(text)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(GuesliTheme.accent)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func folderPill(for meeting: MeetingRecord) -> some View {
        let currentFolder = meeting.folderID.flatMap { fid in
            appState.folders.first(where: { $0.id == fid })
        }
        let hasFolder = currentFolder != nil
        Button {
            showFolderPopover.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: hasFolder ? "folder.fill" : "folder.badge.plus")
                    .font(.system(size: 10))
                Text(currentFolder?.name ?? String(localized: "Add to folder"))
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(hasFolder ? GuesliTheme.accent : GuesliTheme.textSecondary)
            .padding(.horizontal, GuesliTheme.spacing8)
            .padding(.vertical, 4)
            .background(hasFolder ? GuesliTheme.accentSubtle : GuesliTheme.backgroundRaised)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(hasFolder ? Color.clear : GuesliTheme.surfaceBorder, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .help(hasFolder ? "Change folder" : "Add to folder")
        .popover(isPresented: $showFolderPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                if !appState.folders.isEmpty {
                    ForEach(appState.folders) { folder in
                        let isActive = meeting.folderID == folder.id
                        folderPopoverRow(icon: "folder", label: folder.name, isActive: isActive, verbatim: true) {
                            controller.moveMeeting(id: meeting.id, toFolder: isActive ? nil : folder.id)
                            showFolderPopover = false
                        }
                    }
                    Divider().padding(.vertical, 4)
                }
                folderPopoverRow(icon: "folder.badge.plus", label: "New Folder...") {
                    showFolderPopover = false
                    newFolderName = ""
                    showNewFolderPrompt = true
                }
            }
            .padding(8)
            .frame(minWidth: 200)
        }
        .alert("New Folder", isPresented: $showNewFolderPrompt) {
            TextField("Folder name", text: $newFolderName)
            Button("Create") {
                let trimmed = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                controller.createFolderAndMoveMeeting(name: trimmed, meetingID: meeting.id)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Create a new folder and move this meeting into it.")
        }
    }

    @ViewBuilder
    private func folderPopoverRow(icon: String, label: String, isActive: Bool = false, verbatim: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                    .frame(width: 16)
                if verbatim {
                    Text(verbatim: label)
                        .font(GuesliTheme.callout())
                } else {
                    Text(LocalizedStringKey(label))
                        .font(GuesliTheme.callout())
                }
                Spacer()
                if isActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(GuesliTheme.accent)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var transcriptCTA: some View {
        HStack(spacing: GuesliTheme.spacing8) {
            if hasApiKey {
                Image(systemName: "sparkles")
                    .foregroundStyle(GuesliTheme.accent)
                Text("Use \(primarySummaryActionLabel) to turn this raw transcript into AI meeting notes and a cleaned-up title.")
                    .font(GuesliTheme.callout())
                    .foregroundStyle(GuesliTheme.textSecondary)
            } else {
                Image(systemName: "key.fill")
                    .foregroundStyle(GuesliTheme.accent)
                Text("Add your API key in Settings to generate meeting notes")
                    .font(GuesliTheme.callout())
                    .foregroundStyle(GuesliTheme.textSecondary)
                Spacer()
                Button("Open Settings") {
                    controller.openHistoryWindow(tab: .settings)
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(GuesliTheme.accent)
                .buttonStyle(.plain)
            }
        }
        .padding(GuesliTheme.spacing12)
        .background(GuesliTheme.accent.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
    }

    @ViewBuilder
    private func activeMeetingAudioWarningBanner(for meeting: MeetingRecord) -> some View {
        if meeting.status == .recording,
           let warning = appState.activeMeetingAudioWarning,
           warning.meetingID == meeting.id {
            HStack(alignment: .top, spacing: GuesliTheme.spacing8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.orange)
                Text(warning.message)
                    .font(GuesliTheme.callout())
                    .foregroundStyle(GuesliTheme.textPrimary)
                Spacer(minLength: GuesliTheme.spacing8)
            }
            .padding(GuesliTheme.spacing12)
            .background(Color.orange.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall)
                    .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
            )
        }
    }

    private var hasApiKey: Bool {
        let config = appState.config
        if appState.selectedMeetingSummaryBackend == .chatGPT {
            return appState.isChatGPTAuthenticated
        } else if appState.selectedMeetingSummaryBackend == .openAI {
            return !config.openAIAPIKey.isEmpty || ProcessInfo.processInfo.environment["OPENAI_API_KEY"] != nil
        } else if appState.selectedMeetingSummaryBackend == .ollama {
            return true
        } else if appState.selectedMeetingSummaryBackend == .lmStudio {
            return MeetingSummaryClient.lmStudioHasRequiredSettings(config: config)
        } else if appState.selectedMeetingSummaryBackend == .customLLM {
            return MeetingSummaryClient.customLLMHasRequiredSettings(config: config)
        } else {
            return !config.openRouterAPIKey.isEmpty || ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"] != nil
        }
    }

    private var primarySummaryActionLabel: String {
        guard let meeting else { return String(localized: "Re-summarize") }
        return primarySummaryActionLabel(for: meeting)
    }

    private var copyButtonLabel: String {
        String(localized: "Copy")
    }

    private var editButtonLabel: String {
        if isEditingNotes || isEditingTranscript {
            return String(localized: "Done")
        }
        return documentMode == .transcript ? String(localized: "Edit Transcript") : String(localized: "Edit Notes")
    }

    private func primarySummaryActionLabel(for meeting: MeetingRecord) -> String {
        hasPendingTemplateChange(for: meeting) ? String(localized: "Apply Template") : String(localized: "Re-summarize")
    }

    private func activeCopyText(for meeting: MeetingRecord) -> String {
        switch documentMode {
        case .notes:
            return isEditingNotes ? editableNotes : Self.notesContent(for: meeting)
        case .transcript:
            return isEditingTranscript ? editableTranscript : meeting.rawTranscript
        }
    }

    private func isRawTranscript(_ meeting: MeetingRecord) -> Bool {
        meeting.notesState != .structuredNotes
    }

    private func hasPendingTemplateChange(for meeting: MeetingRecord) -> Bool {
        resolvedPendingTemplateDefinition(for: meeting).id != controller.meetingTemplateSnapshot(for: meeting).id
    }

    private func labelForSelection(on meeting: MeetingRecord, appliedTemplate: MeetingTemplateSnapshot) -> String {
        if pendingTemplateID == appliedTemplate.id {
            return appliedTemplate.name
        }
        return resolvedPendingTemplateDefinition(for: meeting).title
    }

    private func iconName(forSelectionOn meeting: MeetingRecord, appliedTemplate: MeetingTemplateSnapshot) -> String {
        if pendingTemplateID == appliedTemplate.id {
            return iconName(for: appliedTemplate)
        }
        return resolvedPendingTemplateDefinition(for: meeting).icon
    }

    private func iconName(for snapshot: MeetingTemplateSnapshot) -> String {
        switch snapshot.kind {
        case .auto:
            return MeetingTemplates.auto.icon
        case .builtin, .custom:
            return MeetingTemplates.resolveDefinition(
                id: snapshot.id,
                customTemplates: appState.config.customMeetingTemplates
            ).icon
        }
    }

    static func notesContent(for meeting: MeetingRecord) -> String {
        if meeting.status == .noteOnly {
            return meeting.manualNotes
        }
        if meeting.notesState != .structuredNotes {
            return "# \(meeting.title)\n\n## Raw Transcript\n\n\(meeting.rawTranscript)"
        }
        return meeting.formattedNotes
    }

    private static func defaultDocumentMode(for meeting: MeetingRecord) -> MeetingDocumentMode {
        if meeting.status == .noteOnly || meeting.status == .recording || meeting.status == .processing || meeting.status == .failed {
            return .notes
        }
        return meeting.notesState == .structuredNotes
            ? MeetingDocumentMode.notes
            : MeetingDocumentMode.transcript
    }

    private func debounceSaveTitle(meetingID: Int64) {
        titleSaveTask?.cancel()
        let title = editableTitle
        let c = controller
        c.cacheMeetingTitle(id: meetingID, title: title)
        let item = DispatchWorkItem { c.updateMeetingTitle(id: meetingID, title: title) }
        titleSaveTask = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    private func flushTitleSave(meetingID: Int64) {
        titleSaveTask?.cancel()
        titleSaveTask = nil
        controller.updateMeetingTitle(id: meetingID, title: editableTitle)
    }

    private func debounceSaveNotes(meetingID: Int64) {
        notesSaveTask?.cancel()
        let notes = editableNotes
        let c = controller
        let item = DispatchWorkItem { c.updateMeetingNotes(id: meetingID, notes: notes) }
        notesSaveTask = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    private func debounceSaveTranscript(meetingID: Int64) {
        transcriptSaveTask?.cancel()
        let transcript = editableTranscript
        let c = controller
        let item = DispatchWorkItem { c.updateMeetingTranscript(id: meetingID, transcript: transcript) }
        transcriptSaveTask = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    private func saveManualNotes(meetingID: Int64, notes: String) {
        manualNotesSaveStatus = .saving
        controller.cacheMeetingManualNotes(id: meetingID, notes: notes)
        scheduleManualNotesSaveStatusCheck(meetingID: meetingID, notes: notes)
    }

    private func scheduleManualNotesSaveStatusCheck(meetingID: Int64, notes: String) {
        manualNotesSaveStatusTask?.cancel()
        let item = DispatchWorkItem {
            guard loadedMeetingID == meetingID else { return }
            guard editableManualNotes == notes else { return }
            if controller.hasPersistedMeetingManualNotes(id: meetingID, notes: notes) {
                manualNotesSaveStatus = .saved
            }
        }
        manualNotesSaveStatusTask = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: item)
    }

    private var summaryErrorBinding: Binding<Bool> {
        Binding(
            get: { summaryErrorMessage != nil },
            set: { isPresented in
                if !isPresented {
                    summaryErrorMessage = nil
                }
            }
        )
    }

    private var retranscriptionErrorBinding: Binding<Bool> {
        Binding(
            get: { retranscriptionErrorMessage != nil },
            set: { isPresented in
                if !isPresented {
                    retranscriptionErrorMessage = nil
                }
            }
        )
    }

    private var transcriptResummaryPromptBinding: Binding<Bool> {
        Binding(
            get: { transcriptResummaryPromptMeetingID != nil },
            set: { isPresented in
                if !isPresented {
                    transcriptResummaryPromptMeetingID = nil
                }
            }
        )
    }

    private static func shouldPromptForTranscriptResummary(
        hadStructuredNotes: Bool,
        originalTranscript: String?,
        editedTranscript: String
    ) -> Bool {
        guard hadStructuredNotes, let originalTranscript else { return false }
        return originalTranscript != editedTranscript
    }

    private func resummarizeAfterTranscriptEdit() {
        guard let meetingID = transcriptResummaryPromptMeetingID else { return }
        transcriptResummaryPromptMeetingID = nil
        guard let updatedMeeting = controller.meeting(id: meetingID) else { return }
        isSummarizing = true
        controller.resummarize(meeting: updatedMeeting) { [meetingID] result in
            isSummarizing = false
            switch result {
            case .success:
                if let refreshed = controller.meeting(id: meetingID) {
                    syncLocalState(with: refreshed)
                }
            case .failure(let error):
                summaryErrorMessage = error.localizedDescription
            }
        }
    }

    private func resolvedPendingTemplateDefinition(for meeting: MeetingRecord) -> MeetingTemplateDefinition {
        if let resolved = MeetingTemplates.resolveExactDefinition(
            id: pendingTemplateID,
            customTemplates: appState.config.customMeetingTemplates
        ) {
            return resolved
        }
        return MeetingTemplates.resolveDefinition(
            id: controller.meetingTemplateSnapshot(for: meeting).id,
            customTemplates: appState.config.customMeetingTemplates
        )
    }

    private func syncPendingTemplateSelectionIfNeeded(for meeting: MeetingRecord?) {
        guard let meeting else { return }
        guard MeetingTemplates.resolveExactDefinition(
            id: pendingTemplateID,
            customTemplates: appState.config.customMeetingTemplates
        ) == nil else {
            return
        }
        pendingTemplateID = controller.meetingTemplateSnapshot(for: meeting).id
    }

    private func syncLocalState(with meeting: MeetingRecord?) {
        let previousMeetingID = loadedMeetingID
        let meetingChanged = previousMeetingID != meeting?.id
        loadedMeetingID = meeting?.id
        threadContext = meeting.flatMap { controller.meetingThreadContext(for: $0.id) }
        previousMeeting = threadContext?.predecessor ?? meeting.flatMap { controller.previousRecurringMeeting(for: $0.id) }
        editableTitle = meeting?.title ?? ""
        if meetingChanged || !isEditingNotes {
            editableNotes = meeting.map { Self.notesContent(for: $0) } ?? ""
        }
        if meetingChanged || !isEditingTranscript {
            editableTranscript = meeting?.rawTranscript ?? ""
        }
        if meetingChanged {
            recordingSeekRequest = nil
            editableManualNotes = meeting?.manualNotes ?? ""
            manualNotesSaveStatus = .saved
            transcriptResummaryPromptMeetingID = nil
            transcriptEditOriginalTranscript = nil
            transcriptEditHadStructuredNotes = false
        } else {
            syncManualNotesState(with: meeting)
        }
        pendingTemplateID = meeting.map { controller.meetingTemplateSnapshot(for: $0).id } ?? controller.defaultMeetingTemplate().id
        if meetingChanged {
            documentMode = meeting.map(Self.defaultDocumentMode(for:)) ?? .notes
            isEditingNotes = false
            isEditingTranscript = false
            showFolderPopover = false
            showNewFolderPrompt = false
            newFolderName = ""
        }
    }

    private func syncManualNotesState(with meeting: MeetingRecord?) {
        let persistedManualNotes = meeting?.manualNotes ?? ""
        // A controller-side write (e.g. a bookmark) makes the persisted notes the latest value.
        if manualNotesSaveStatus == .saving, editableManualNotes != persistedManualNotes,
           meeting.map({ controller.manualNotesForLiveMeeting(id: $0.id) }) != persistedManualNotes {
            return
        }
        editableManualNotes = persistedManualNotes
        manualNotesSaveStatus = .saved
    }

    private func formatMeta(_ meeting: MeetingRecord) -> String {
        let time = MeetingBrowserLogic.formatStartTime(meeting.startTime)
        let duration = formatDuration(meeting.durationSeconds)
        return String(localized: "\(time)  \u{2022}  \(duration)  \u{2022}  \(meeting.wordCount) words")
    }

    private func formatDuration(_ seconds: Double) -> String {
        let rounded = Int(seconds.rounded())
        if rounded >= 3600 {
            return String(localized: "\(rounded / 3600)h \((rounded % 3600) / 60)m")
        }
        if rounded >= 60 {
            let m = rounded / 60
            let s = rounded % 60
            return s == 0 ? String(localized: "\(m)m") : String(localized: "\(m)m \(s)s")
        }
        return String(localized: "\(rounded)s")
    }
}

private extension View {
    func recordingControlsBackground() -> some View {
        padding(5)
            .background(GuesliTheme.backgroundRaised)
            .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall)
                    .strokeBorder(GuesliTheme.surfaceBorder, lineWidth: 1)
            )
    }
}

private struct MarqueeTitleTextField: View {
    @Binding var text: String
    let onSubmit: () -> Void
    let onTextChange: () -> Void

    @State private var isHovering = false
    @State private var contentWidth: CGFloat = 0
    @State private var containerWidth: CGFloat = 0
    @State private var marqueeOffset: CGFloat = 0
    @State private var marqueeRunID = UUID()
    @FocusState private var isTitleFocused: Bool

    private let titleFont = Font.system(size: 30, weight: .bold)

    var body: some View {
        ZStack(alignment: .leading) {
            TextField("Meeting Title", text: $text)
                .font(titleFont)
                .foregroundStyle(GuesliTheme.textPrimary)
                .textFieldStyle(.plain)
                .lineLimit(1)
                .opacity(shouldShowMarquee ? 0 : 1)
                .focused($isTitleFocused)
                .onSubmit(onSubmit)
                .onChange(of: text) { _, _ in
                    onTextChange()
                    restartMarqueeIfNeeded()
                }
                .onChange(of: isTitleFocused) { _, _ in
                    restartMarqueeIfNeeded()
                }

            Text(text.isEmpty ? String(localized: "Meeting Title") : text)
                .font(titleFont)
                .fontWeight(.bold)
                .foregroundStyle(GuesliTheme.textPrimary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .offset(x: marqueeOffset)
                .opacity(shouldShowMarquee ? 1 : 0)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
        .clipped()
        .contentShape(Rectangle())
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: TitleContainerWidthPreferenceKey.self, value: proxy.size.width)
            }
        )
        .overlay(
            Text(text.isEmpty ? String(localized: "Meeting Title") : text)
                .font(titleFont)
                .fontWeight(.bold)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .hidden()
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(key: TitleContentWidthPreferenceKey.self, value: proxy.size.width)
                    }
                )
                .allowsHitTesting(false)
        )
        .onTapGesture {
            isTitleFocused = true
        }
        .onPreferenceChange(TitleContainerWidthPreferenceKey.self) { width in
            guard abs(containerWidth - width) > 0.5 else { return }
            containerWidth = width
            restartMarqueeIfNeeded()
        }
        .onPreferenceChange(TitleContentWidthPreferenceKey.self) { width in
            guard abs(contentWidth - width) > 0.5 else { return }
            contentWidth = width
            restartMarqueeIfNeeded()
        }
        .onHover { hovering in
            isHovering = hovering
            restartMarqueeIfNeeded()
        }
    }

    private var overflowDistance: CGFloat {
        max(contentWidth - containerWidth, 0)
    }

    private var shouldShowMarquee: Bool {
        containerWidth > 0 && isHovering && !isTitleFocused && overflowDistance > 24
    }

    private func restartMarqueeIfNeeded() {
        guard shouldShowMarquee else {
            if marqueeOffset != 0 {
                let runID = UUID()
                marqueeRunID = runID
                withAnimation(.easeOut(duration: 0.18)) {
                    marqueeOffset = 0
                }
            }
            return
        }

        let runID = UUID()
        marqueeRunID = runID

        marqueeOffset = 0
        let distance = overflowDistance + 28
        let duration = min(max(Double(distance) / 42.0, 3.0), 12.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard marqueeRunID == runID, shouldShowMarquee else { return }
            withAnimation(.linear(duration: duration).repeatForever(autoreverses: false)) {
                marqueeOffset = -distance
            }
        }
    }
}

private struct TitleContainerWidthPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct TitleContentWidthPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct TranscriptChatMessage: Identifiable, Equatable {
    let id: Int
    let timestamp: String?
    let speaker: String?
    let text: String
    var speakerID: String? = nil
    var speakerSource: MeetingSpeakerAttribution.Source = .unknown

    var isUser: Bool {
        speaker?.localizedCaseInsensitiveCompare("You") == .orderedSame
    }

    static func messages(from transcript: String, attribution: MeetingSpeakerAttribution? = nil) -> [TranscriptChatMessage] {
        let normalized = transcript.replacingOccurrences(of: "\r\n", with: "\n")
        let rawLines = normalized
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        var messages: [TranscriptChatMessage] = []
        for (lineIndex, rawLine) in rawLines.enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            var parsed = parseLine(line, id: messages.count)
            let speaker = attribution?.speaker(atLine: lineIndex)
            parsed.speakerID = speaker?.id
            parsed.speakerSource = speaker?.source ?? .unknown
            messages.append(parsed)
        }

        return messages
    }

    private static func parseLine(_ line: String, id: Int) -> TranscriptChatMessage {
        if line.hasPrefix("["),
           let timestampEnd = line.firstIndex(of: "]") {
            let timestamp = String(line[line.index(after: line.startIndex)..<timestampEnd])
            let remainderStart = line.index(after: timestampEnd)
            let remainder = line[remainderStart...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let speakerText = splitSpeakerAndText(remainder, isTimestamped: true)
            return TranscriptChatMessage(
                id: id,
                timestamp: timestamp.isEmpty ? nil : timestamp,
                speaker: speakerText.speaker,
                text: speakerText.text
            )
        }

        let speakerText = splitSpeakerAndText(line)
        return TranscriptChatMessage(
            id: id,
            timestamp: nil,
            speaker: speakerText.speaker,
            text: speakerText.text
        )
    }

    private static func splitSpeakerAndText(_ text: String, isTimestamped: Bool = false) -> (speaker: String?, text: String) {
        guard let separator = text.firstIndex(of: ":") else {
            return (nil, text)
        }

        let candidate = text[..<separator].trimmingCharacters(in: .whitespacesAndNewlines)
        // Timestamped lines always carry a label, including manually renamed speakers.
        guard isLikelySpeakerLabel(candidate) || (isTimestamped && !candidate.isEmpty && candidate.count <= MeetingSpeakerRename.maxNameLength) else {
            return (nil, text)
        }

        let bodyStart = text.index(after: separator)
        let body = text[bodyStart...].trimmingCharacters(in: .whitespacesAndNewlines)
        return (candidate, body.isEmpty ? text : body)
    }

    private static func isLikelySpeakerLabel(_ label: String) -> Bool {
        guard !label.isEmpty, label.count <= 32 else { return false }
        if label.localizedCaseInsensitiveCompare("You") == .orderedSame { return true }
        if label.localizedCaseInsensitiveCompare("Others") == .orderedSame { return true }
        if label.range(of: #"^Speaker\s+\d+$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        return false
    }
}

private struct MeetingTranscriptView: View {
    let transcript: String
    let attribution: MeetingSpeakerAttribution
    let hasLegacyAttribution: Bool
    let seekUnavailableReason: String?
    let onSeekTimestamp: (String) -> Void
    var onRenameSpeaker: ((String, String) -> Void)? = nil
    @State private var messages: [TranscriptChatMessage]
    @State private var speakerToRename: String?

    init(
        transcript: String,
        attribution: MeetingSpeakerAttribution? = nil,
        seekUnavailableReason: String?,
        onSeekTimestamp: @escaping (String) -> Void,
        onRenameSpeaker: ((String, String) -> Void)? = nil
    ) {
        self.transcript = transcript
        let resolved = attribution?.validated(for: transcript)
        self.attribution = resolved ?? MeetingSpeakerAttribution.legacy(transcript: transcript)
        self.hasLegacyAttribution = resolved == nil
        self.seekUnavailableReason = seekUnavailableReason
        self.onSeekTimestamp = onSeekTimestamp
        self.onRenameSpeaker = onRenameSpeaker
        _messages = State(initialValue: TranscriptChatMessage.messages(from: transcript, attribution: self.attribution))
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: GuesliTheme.spacing8) {
                if hasLegacyAttribution && !messages.isEmpty {
                    Text("Name sources were not saved for this transcript. Identical legacy labels cannot be corrected separately.")
                        .font(GuesliTheme.caption())
                        .foregroundStyle(GuesliTheme.textSecondary)
                        .frame(maxWidth: 860, alignment: .leading)
                        .padding(.vertical, GuesliTheme.spacing8)
                }
                if messages.isEmpty {
                    Text("No transcript available")
                        .font(GuesliTheme.body())
                        .foregroundStyle(GuesliTheme.textTertiary)
                        .frame(maxWidth: 860, alignment: .leading)
                        .padding(GuesliTheme.spacing24)
                } else {
                    ForEach(messages) { message in
                        TranscriptChatBubble(
                            message: message,
                            seekUnavailableReason: seekUnavailableReason,
                            onSeekTimestamp: onSeekTimestamp,
                            onRenameSpeaker: onRenameSpeaker == nil ? nil : { speakerToRename = $0 }
                        )
                    }
                }
            }
            .frame(maxWidth: 860, alignment: .leading)
            .padding(.horizontal, GuesliTheme.spacing24)
            .padding(.vertical, GuesliTheme.spacing16)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .onChange(of: transcript) { _, newTranscript in
            messages = TranscriptChatMessage.messages(from: newTranscript, attribution: attribution)
        }
        .onChange(of: attribution) { _, newAttribution in
            messages = TranscriptChatMessage.messages(from: transcript, attribution: newAttribution)
        }
        .speakerRenameAlert(speaker: $speakerToRename, displayName: { id in
            attribution.speakers.first { $0.id == id }?.displayName ?? id
        }) { speakerID, newName in
            onRenameSpeaker?(speakerID, newName)
        }
    }
}

struct TranscriptChatBubble: View {
    let message: TranscriptChatMessage
    let seekUnavailableReason: String?
    let onSeekTimestamp: (String) -> Void
    var onRenameSpeaker: ((String) -> Void)? = nil

    var body: some View {
        HStack(alignment: .bottom, spacing: GuesliTheme.spacing8) {
            if message.isUser {
                Spacer(minLength: 80)
            }

            VStack(alignment: .leading, spacing: 4) {
                if message.speaker != nil || message.timestamp != nil {
                    HStack(spacing: 4) {
                        if let speaker = message.speaker {
                            // The mic speaker stays "You" so user bubbles keep their alignment.
                            if message.timestamp != nil, !message.isUser, let speakerID = message.speakerID, let onRenameSpeaker {
                                Button {
                                    onRenameSpeaker(speakerID)
                                } label: {
                                    Text(verbatim: Self.displayName(for: speaker))
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(GuesliTheme.textTertiary)
                                }
                                .buttonStyle(.plain)
                                .help("Rename Speaker…")
                            } else {
                                Text(verbatim: Self.displayName(for: speaker))
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(GuesliTheme.textTertiary)
                                    .textSelection(.enabled)
                            }
                        }
                        if message.speaker != nil, !message.isUser {
                            Text(message.speakerSource.displayLabel)
                                .font(.system(size: 10))
                                .foregroundStyle(GuesliTheme.textSecondary)
                                .help(message.speakerSource.explanation)
                        }
                        if let timestamp = message.timestamp {
                            TranscriptTimestampButton(timestamp: timestamp, unavailableReason: seekUnavailableReason) {
                                onSeekTimestamp(timestamp)
                            }
                        }
                    }
                }
                Text(message.text)
                    .font(.system(size: 14))
                    .foregroundStyle(GuesliTheme.textPrimary)
                    .lineSpacing(2)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, GuesliTheme.spacing12)
            .padding(.vertical, 8)
            .background(message.isUser ? GuesliTheme.accent.opacity(0.18) : GuesliTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall)
                    .strokeBorder(message.isUser ? GuesliTheme.accent.opacity(0.25) : GuesliTheme.surfaceBorder, lineWidth: 1)
            )
            .frame(maxWidth: 680, alignment: message.isUser ? .trailing : .leading)

            if !message.isUser {
                Spacer(minLength: 80)
            }
        }
        .frame(maxWidth: .infinity, alignment: message.isUser ? .trailing : .leading)
    }

    /// System labels match LiveTranscriptView; other names (renamed speakers) stay verbatim.
    private static func displayName(for speaker: String) -> String {
        switch speaker {
        case "You": return String(localized: "You")
        case "Others": return String(localized: "Others")
        default:
            if speaker.hasPrefix("Speaker "), let number = Int(speaker.dropFirst("Speaker ".count)) {
                return String(localized: "Speaker \(number)")
            }
            return speaker
        }
    }
}

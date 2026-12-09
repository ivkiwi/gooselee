import SwiftUI
import GuesliCore

enum MeetingBrowserFilter: Hashable {
    case all, last2Days, lastWeek, last2Weeks, lastMonth, last3Months

    var label: String {
        switch self {
        case .all: return String(localized: "All time")
        case .last2Days: return String(localized: "Last 2 days")
        case .lastWeek: return String(localized: "Last week")
        case .last2Weeks: return String(localized: "Last 2 weeks")
        case .lastMonth: return String(localized: "Last month")
        case .last3Months: return String(localized: "Last 3 months")
        }
    }
}

enum MeetingBrowserSort: Hashable {
    case newestFirst
    case oldestFirst

    var label: String {
        switch self {
        case .newestFirst: return String(localized: "Newest first")
        case .oldestFirst: return String(localized: "Oldest first")
        }
    }
}

enum MeetingActiveBannerPhase: Equatable {
    case preparing
    case recording
    case paused
    case finalizing
}

enum MeetingBrowserLogic {
    static func activeBannerPhase(
        meetingStatus: MeetingStatus,
        isStarting: Bool,
        isRecording: Bool,
        isPaused: Bool
    ) -> MeetingActiveBannerPhase {
        guard meetingStatus == .recording else { return .finalizing }
        if isStarting && !isRecording { return .preparing }
        guard isRecording else { return .finalizing }
        return isPaused ? .paused : .recording
    }

    static func availableFilters(
        for meetings: [MeetingRecord],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [MeetingBrowserFilter] {
        var filters: [MeetingBrowserFilter] = [.all]
        let oldestDate = meetings.compactMap { parseDate($0.startTime) }.min()

        guard let oldest = oldestDate else { return filters }
        let daysSinceOldest = calendar.dateComponents([.day], from: oldest, to: now).day ?? 0

        if daysSinceOldest >= 1 { filters.append(.last2Days) }
        if daysSinceOldest >= 3 { filters.append(.lastWeek) }
        if daysSinceOldest >= 8 { filters.append(.last2Weeks) }
        if daysSinceOldest >= 15 { filters.append(.lastMonth) }
        if daysSinceOldest >= 31 { filters.append(.last3Months) }

        return filters
    }

    static func filteredMeetings(
        from meetings: [MeetingRecord],
        filter: MeetingBrowserFilter,
        sort: MeetingBrowserSort,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [MeetingRecord] {
        let threshold = threshold(for: filter, now: now, calendar: calendar)
        let filtered = meetings.filter { isAfterThreshold($0, threshold: threshold) }

        return filtered.sorted { lhs, rhs in
            let lhsDate = parseDate(lhs.startTime) ?? .distantPast
            let rhsDate = parseDate(rhs.startTime) ?? .distantPast
            switch sort {
            case .newestFirst:
                return lhsDate > rhsDate
            case .oldestFirst:
                return lhsDate < rhsDate
            }
        }
    }

    private static func threshold(
        for filter: MeetingBrowserFilter,
        now: Date,
        calendar: Calendar
    ) -> Date? {
        switch filter {
        case .all:
            return nil
        case .last2Days:
            return calendar.date(byAdding: .day, value: -2, to: now)
        case .lastWeek:
            return calendar.date(byAdding: .day, value: -7, to: now)
        case .last2Weeks:
            return calendar.date(byAdding: .day, value: -14, to: now)
        case .lastMonth:
            return calendar.date(byAdding: .month, value: -1, to: now)
        case .last3Months:
            return calendar.date(byAdding: .month, value: -3, to: now)
        }
    }

    private static func isAfterThreshold(_ meeting: MeetingRecord, threshold: Date?) -> Bool {
        guard let threshold else { return true }
        guard let date = parseDate(meeting.startTime) else { return false }
        return date >= threshold
    }

    static func parseDate(_ raw: String) -> Date? {
        isoParsers.lazy.compactMap { $0.date(from: raw) }.first
            ?? localParsers.lazy.compactMap { $0.date(from: raw) }.first
    }

    static func formatStartTime(
        _ raw: String,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        guard let date = parseDate(raw) else {
            return formatStartTimeFallback(raw)
        }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .medium
        formatter.timeStyle = .medium
        return formatter.string(from: date)
    }

    private static func formatStartTimeFallback(_ raw: String) -> String {
        let clean = raw.replacingOccurrences(of: "T", with: " ")
        if clean.count > 16 {
            return String(clean.prefix(16))
        }
        return clean
    }

    private static let isoParsers: [ISO8601DateFormatter] = {
        let iso1 = ISO8601DateFormatter()
        iso1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let iso2 = ISO8601DateFormatter()
        iso2.formatOptions = [.withInternetDateTime]
        return [iso1, iso2]
    }()

    private static let localParsers: [DateFormatter] = {
        let local1: DateFormatter = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = .current
            f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSS"
            return f
        }()
        let local2: DateFormatter = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = .current
            f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
            return f
        }()
        return [local1, local2]
    }()
}

struct MeetingsView: View {
    let appState: AppState
    let controller: GuesliController
    @State private var selectedFilter: MeetingBrowserFilter = .all
    @State private var selectedSort: MeetingBrowserSort = .newestFirst
    @State private var isArchiveChatPresented = false

    private var scopedMeetings: [MeetingRecord] {
        appState.meetingRows
    }

    private var filteredMeetings: [MeetingRecord] {
        MeetingBrowserLogic.filteredMeetings(
            from: scopedMeetings,
            filter: selectedFilter,
            sort: selectedSort
        )
    }

    private var meetingIDsWithFollowUps: Set<Int64> {
        Set(scopedMeetings.compactMap(\.followUpToID))
    }

    private var currentFolderName: String {
        guard let folderID = appState.selectedFolderID else { return String(localized: "All Meetings") }
        return appState.folders.first(where: { $0.id == folderID })?.name ?? String(localized: "All Meetings")
    }

    private var currentDocumentMeeting: MeetingRecord? {
        guard case let .document(id) = appState.meetingsNavigationState else { return nil }
        if appState.selectedMeetingID == id, let selectedMeeting = appState.selectedMeeting {
            return selectedMeeting
        }
        return controller.meeting(id: id)
    }

    private var activeLiveMeeting: MeetingRecord? {
        controller.activeLiveMeetingRecord()
    }

    var body: some View {
        Group {
            if let meeting = currentDocumentMeeting {
                MeetingDetailView(
                    meeting: meeting,
                    controller: controller,
                    appState: appState,
                    onBack: { controller.showMeetingsHome(folderID: appState.selectedFolderID) }
                )
                .id(meeting.id)
            } else {
                browserView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(GuesliTheme.backgroundBase)
        .sheet(isPresented: $isArchiveChatPresented) {
            MeetingArchiveChatView(appState: appState, controller: controller, scope: .all)
        }
        .sheet(
            isPresented: Binding(
                get: { appState.isMeetingTemplatesManagerPresented },
                set: { appState.isMeetingTemplatesManagerPresented = $0 }
            )
        ) {
            MeetingTemplatesManagerView(
                appState: appState,
                controller: controller,
                onClose: { appState.isMeetingTemplatesManagerPresented = false }
            )
        }
    }

    @ViewBuilder
    private var browserView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: GuesliTheme.spacing24) {
                if !appState.upcomingCalendarEvents.isEmpty {
                    comingUpSection
                }

                if appState.isMeetingStarting {
                    MeetingPreparationBanner(
                        status: appState.meetingStartStatus,
                        onCancel: { controller.cancelMeetingPreparation() }
                    )
                }

                if let activeLiveMeeting {
                    activeMeetingBanner(activeLiveMeeting)
                }

                browserHeader

                if filteredMeetings.isEmpty {
                    emptyState
                } else {
                    let meetingIDsWithFollowUps = self.meetingIDsWithFollowUps
                    LazyVStack(spacing: GuesliTheme.spacing12) {
                        ForEach(filteredMeetings) { meeting in
                            MeetingListItemView(
                                record: meeting,
                                isSelected: appState.selectedMeetingID == meeting.id,
                                hasFollowUps: meetingIDsWithFollowUps.contains(meeting.id),
                                folders: appState.folders,
                                onSelect: { controller.showMeetingDocument(id: meeting.id) },
                                onMove: { folderID in
                                    controller.moveMeeting(id: meeting.id, toFolder: folderID)
                                },
                                onCreateFolderAndMove: { name in
                                    controller.createFolderAndMoveMeeting(name: name, meetingID: meeting.id)
                                },
                                onDelete: controller.canDeleteMeeting(meeting) ? {
                                    controller.deleteMeeting(id: meeting.id)
                                } : nil
                            )
                        }
                    }
                }
            }
            .frame(maxWidth: 960, alignment: .leading)
            .padding(.horizontal, 40)
            .padding(.vertical, 32)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .onDrop(of: ["public.file-url"], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            provider.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                guard let data = item as? Data,
                      let urlString = String(data: data, encoding: .utf8),
                      let url = URL(string: urlString) else { return }
                guard AudioFileImportController.isSupportedFileURL(url) else { return }
                DispatchQueue.main.async {
                    controller.importAudioFileFromURL(url)
                }
            }
            return true
        }
    }

    // MARK: - Coming Up

    private struct UpcomingEventGroup: Identifiable {
        let id: String
        let date: Date
        let dayLabel: String
        let dayNumber: String
        let dayOfWeek: String
        let isToday: Bool
        let events: [UnifiedCalendarEvent]
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "d"; return f
    }()
    private static let monthFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MMM"; return f
    }()
    private static let weekdayFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "EEE"; return f
    }()

    private static let maxUpcomingEvents = 5

    private var groupedUpcomingEvents: [UpcomingEventGroup] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let timedEvents = appState.upcomingCalendarEvents.filter { !$0.isAllDay && !appState.hiddenCalendarEventIDs.contains($0.id) }
        let grouped = Dictionary(grouping: timedEvents) { event in
            calendar.startOfDay(for: event.startDate)
        }
        let dayFormatter = Self.dayFormatter
        let monthFormatter = Self.monthFormatter
        let weekdayFormatter = Self.weekdayFormatter

        let sortedDates = grouped.keys.sorted()
        var result: [UpcomingEventGroup] = []
        var remaining = Self.maxUpcomingEvents

        for date in sortedDates {
            guard remaining > 0 else { break }
            let sortedEvents = grouped[date]!.sorted { $0.startDate < $1.startDate }
            let limitedEvents = Array(sortedEvents.prefix(remaining))
            remaining -= limitedEvents.count

            let isToday = calendar.isDate(date, inSameDayAs: today)
            let isTomorrow = calendar.date(byAdding: .day, value: 1, to: today).map { calendar.isDate(date, inSameDayAs: $0) } ?? false
            let dayLabel: String
            if isToday {
                dayLabel = String(localized: "Today")
            } else if isTomorrow {
                dayLabel = String(localized: "Tomorrow")
            } else {
                dayLabel = monthFormatter.string(from: date)
            }
            result.append(UpcomingEventGroup(
                id: date.description,
                date: date,
                dayLabel: dayLabel,
                dayNumber: dayFormatter.string(from: date),
                dayOfWeek: weekdayFormatter.string(from: date),
                isToday: isToday,
                events: limitedEvents
            ))
        }

        return result
    }

    @ViewBuilder
    private var comingUpSection: some View {
        VStack(alignment: .leading, spacing: GuesliTheme.spacing16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Coming Up")
                    .font(.custom("Cormorant Garamond", size: 22).weight(.medium))
                    .foregroundStyle(GuesliTheme.textPrimary)

                if appState.isGoogleCalendarAuthenticated {
                    Button {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Internet-Accounts-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 9))
                            Text("Add Google to macOS Calendar for real-time sync")
                                .font(.system(size: 11))
                        }
                        .foregroundStyle(GuesliTheme.accent)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, 4)

            let groups = groupedUpcomingEvents
            let lastGroupId = groups.last?.id
            ForEach(groups) { group in
                HStack(alignment: .top, spacing: 20) {
                    // Date column
                    VStack(alignment: .center, spacing: 2) {
                        Text(group.dayNumber)
                            .font(.system(size: 24, weight: .light, design: .default))
                            .foregroundStyle(group.isToday ? GuesliTheme.accent : GuesliTheme.textPrimary)
                        Text(group.dayLabel)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(group.isToday ? GuesliTheme.accent : GuesliTheme.textSecondary)
                        Text(group.dayOfWeek)
                            .font(.system(size: 10))
                            .foregroundStyle(GuesliTheme.textSecondary)
                    }
                    .frame(width: 60)

                    // Events column
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(group.events) { event in
                            HStack(spacing: 8) {
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(group.isToday ? GuesliTheme.accent : GuesliTheme.textSecondary.opacity(0.4))
                                    .frame(width: 3, height: 36)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(event.title)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(GuesliTheme.textPrimary)
                                        .lineLimit(1)

                                    Text(formatTimeRange(event))
                                        .font(.system(size: 11))
                                        .foregroundStyle(GuesliTheme.textSecondary)
                                }

                                Spacer()

                                if let meetingURL = event.meetingURL,
                                   !appState.isMeetingRecording,
                                   !appState.isMeetingStarting {
                                    joinActionControl(for: event, meetingURL: meetingURL)
                                }

                                Menu {
                                    Button("All Meetings") {
                                        controller.createMeetingFromCalendarEvent(event, folderID: nil)
                                    }
                                    Divider()
                                    ForEach(appState.folders) { folder in
                                        Button(folder.name) {
                                            controller.createMeetingFromCalendarEvent(event, folderID: folder.id)
                                        }
                                    }
                                } label: {
                                    Text("Add to folder")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(GuesliTheme.textSecondary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(GuesliTheme.surfacePrimary)
                                        .clipShape(RoundedRectangle(cornerRadius: 4))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 4)
                                                .strokeBorder(GuesliTheme.surfaceBorder, lineWidth: 0.5)
                                        )
                                }
                                .menuStyle(.borderlessButton)
                                .fixedSize()

                                hideEventButton(event)
                            }
                        }
                    }
                }

                if group.id != lastGroupId {
                    Divider()
                        .foregroundStyle(GuesliTheme.surfaceBorder)
                }
            }
        }
        .padding(20)
        .background(GuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(GuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f
    }()

    private func formatTimeRange(_ event: UnifiedCalendarEvent) -> String {
        let f = Self.timeFormatter
        return "\(f.string(from: event.startDate)) – \(f.string(from: event.endDate))"
    }

    private static let joinActionGreen = Color(nsColor: NSColor(red: 0.20, green: 0.72, blue: 0.53, alpha: 1.0))
    private static let joinActionGreenDarker = Color(nsColor: NSColor(red: 0.15, green: 0.58, blue: 0.42, alpha: 1.0))

    /// Split control mirroring the meeting notification panel: the primary segment runs
    /// the default action from Settings, the chevron offers the other two.
    /// (Not `Menu(primaryAction:)` — with a plain custom label on macOS the chevron
    /// segment doesn't render, leaving the menu unreachable.)
    @ViewBuilder
    private func joinActionControl(for event: UnifiedCalendarEvent, meetingURL: URL) -> some View {
        let configured = appState.config.meetingJoinDefaultAction
        let armed = configured.resolved(hasJoinAndRecord: true, hasJoinOnly: true)
        let alternatives = configured.availableAlternatives(hasJoinAndRecord: true, hasJoinOnly: true)

        HStack(spacing: 1) {
            Button {
                performJoinAction(armed, for: event, meetingURL: meetingURL)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: armed.symbolName)
                        .font(.system(size: 9))
                    Text(armed.buttonLabel)
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Self.joinActionGreen)
            }
            .buttonStyle(.plain)

            Menu {
                ForEach(alternatives, id: \.self) { action in
                    Button {
                        performJoinAction(action, for: event, meetingURL: meetingURL)
                    } label: {
                        Label(action.buttonLabel, systemImage: action.symbolName)
                    }
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 5)
                    .frame(maxHeight: .infinity)
                    .background(Self.joinActionGreenDarker)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: true, vertical: false)
            .help(alternatives.map(\.buttonLabel).joined(separator: " · "))
        }
        .fixedSize()
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }

    private func performJoinAction(
        _ action: MeetingJoinDefaultAction,
        for event: UnifiedCalendarEvent,
        meetingURL: URL
    ) {
        // Both recording actions must carry calendar occurrence identity: it is
        // what keeps the calendar title (MeetingSession.calendarTitleCandidate)
        // and what createMeetingFromCalendarEvent dedupes against. Without it
        // the same event can end up as two meetings.
        switch action {
        case .joinAndRecord:
            controller.joinAndRecord(
                title: event.title,
                meetingURL: meetingURL,
                endDate: event.endDate,
                calendarOccurrence: event.resolvedCalendarOccurrence
            )
        case .joinOnly:
            controller.joinOnly(meetingURL: meetingURL, endDate: event.endDate)
        case .recordOnly:
            controller.recordOnly(
                title: event.title,
                meetingURL: meetingURL,
                endDate: event.endDate,
                calendarOccurrence: event.resolvedCalendarOccurrence
            )
        }
    }

    private func hideEventButton(_ event: UnifiedCalendarEvent) -> some View {
        Button {
            withAnimation(.easeOut(duration: 0.2)) {
                controller.hideCalendarEvent(event)
            }
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(GuesliTheme.textSecondary.opacity(0.6))
                .frame(width: 20, height: 20)
        }
        .buttonStyle(.plain)
        .help("Hide from Coming Up")
    }

    @ViewBuilder
    private var browserHeader: some View {
        VStack(alignment: .leading, spacing: GuesliTheme.spacing8) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: GuesliTheme.spacing16) {
                    browserHeaderTitle
                    Spacer(minLength: GuesliTheme.spacing16)
                    browserHeaderActions
                }

                VStack(alignment: .leading, spacing: GuesliTheme.spacing12) {
                    browserHeaderTitle
                    HStack {
                        Spacer(minLength: 0)
                        browserHeaderActions
                    }
                }
            }

            browserHeaderMeta
        }
    }

    @ViewBuilder
    private var browserHeaderTitle: some View {
        Text(currentFolderName)
            .font(.system(size: 30, weight: .bold))
            .foregroundStyle(GuesliTheme.textPrimary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var browserHeaderMeta: some View {
        HStack(spacing: GuesliTheme.spacing8) {
            (filteredMeetings.count == 1 ? Text("1 meeting") : Text("\(filteredMeetings.count) meetings"))
                .font(GuesliTheme.callout())
                .foregroundStyle(GuesliTheme.textSecondary)
                .fixedSize()

            Text("\u{2022}")
                .font(GuesliTheme.callout())
                .foregroundStyle(GuesliTheme.textTertiary)
                .fixedSize()

            Text("Open a meeting to review notes, transcript, and template-driven summaries")
                .font(GuesliTheme.callout())
                .foregroundStyle(GuesliTheme.textTertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var browserHeaderActions: some View {
        HStack(spacing: GuesliTheme.spacing8) {
            Button {
                isArchiveChatPresented = true
            } label: {
                Label("Ask meetings", systemImage: "text.bubble")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()

            Button {
                controller.startQuickNoteMeeting()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Quick Note")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(GuesliTheme.backgroundBase)
                .padding(.horizontal, GuesliTheme.spacing12)
                .padding(.vertical, 8)
                .background(appState.isMeetingRecording || appState.isMeetingStarting ? GuesliTheme.surfacePrimary : GuesliTheme.accent)
                .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
            }
            .buttonStyle(.plain)
            .disabled(appState.isMeetingRecording || appState.isMeetingStarting)
            .help("Start a quick meeting note")
            .fixedSize()

            Button {
                controller.importAudioFile()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Import Audio")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(GuesliTheme.textPrimary)
                .padding(.horizontal, GuesliTheme.spacing12)
                .padding(.vertical, 8)
                .background(GuesliTheme.surfacePrimary)
                .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
                .overlay(
                    RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall)
                        .strokeBorder(GuesliTheme.surfaceBorder, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .disabled(appState.isMeetingRecording || appState.isMeetingStarting)
            .help("Import an audio file for offline transcription")
            .fixedSize()

            sortButton
            dateFilterButton

            Button {
                controller.showMeetingTemplatesManager()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 11, weight: .medium))
                    Text("Manage Templates")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(GuesliTheme.textPrimary)
                .padding(.horizontal, GuesliTheme.spacing12)
                .padding(.vertical, 8)
                .background(GuesliTheme.surfacePrimary)
                .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
                .overlay(
                    RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall)
                        .strokeBorder(GuesliTheme.surfaceBorder, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func activeMeetingBanner(_ meeting: MeetingRecord) -> some View {
        let phase = activeMeetingBannerPhase(for: meeting)
        HStack(spacing: GuesliTheme.spacing12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(activeMeetingStatusColor(for: meeting))
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(meeting.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(GuesliTheme.textPrimary)
                        .lineLimit(1)
                    Text(activeMeetingStatusText(for: meeting))
                        .font(GuesliTheme.caption())
                        .foregroundStyle(GuesliTheme.textSecondary)
                }
            }

            Spacer(minLength: GuesliTheme.spacing12)

            Button {
                controller.showMeetingDocument(id: meeting.id)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Open Notes")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(GuesliTheme.textPrimary)
                .padding(.horizontal, GuesliTheme.spacing12)
                .padding(.vertical, 8)
                .background(GuesliTheme.surfacePrimary)
                .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
            }
            .buttonStyle(.plain)

            if phase == .recording || phase == .paused {
                Button {
                    controller.toggleMeetingRecordingPause()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: appState.isMeetingRecordingPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text(appState.isMeetingRecordingPaused ? "Resume" : "Pause")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .fixedSize()
                    .foregroundStyle(appState.isMeetingRecordingPaused ? GuesliTheme.backgroundBase : GuesliTheme.textPrimary)
                    .padding(.horizontal, GuesliTheme.spacing12)
                    .padding(.vertical, 8)
                    .background(appState.isMeetingRecordingPaused ? GuesliTheme.accent : GuesliTheme.surfacePrimary)
                    .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
                    .overlay(
                        RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall)
                            .strokeBorder(appState.isMeetingRecordingPaused ? GuesliTheme.accent.opacity(0.35) : GuesliTheme.surfaceBorder, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!appState.isMeetingRecording)

                Button {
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
                    .padding(.vertical, 8)
                    .background(GuesliTheme.recording)
                    .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerSmall))
                }
                .buttonStyle(.plain)
                .disabled(!appState.isMeetingRecording)
            }
        }
        .padding(GuesliTheme.spacing12)
        .background(GuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerLarge))
        .overlay(
            RoundedRectangle(cornerRadius: GuesliTheme.cornerLarge)
                .strokeBorder(GuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }

    private func activeMeetingBannerPhase(for meeting: MeetingRecord) -> MeetingActiveBannerPhase {
        MeetingBrowserLogic.activeBannerPhase(
            meetingStatus: meeting.status,
            isStarting: appState.isMeetingStarting,
            isRecording: appState.isMeetingRecording,
            isPaused: appState.isMeetingRecordingPaused
        )
    }

    private func activeMeetingStatusText(for meeting: MeetingRecord) -> String {
        switch activeMeetingBannerPhase(for: meeting) {
        case .preparing: return String(localized: "Preparing recording")
        case .recording: return String(localized: "Recording now")
        case .paused: return String(localized: "Recording paused")
        case .finalizing: return String(localized: "Finalizing notes")
        }
    }

    private func activeMeetingStatusColor(for meeting: MeetingRecord) -> Color {
        switch activeMeetingBannerPhase(for: meeting) {
        case .preparing, .paused: return GuesliTheme.transcribing
        case .recording: return GuesliTheme.recording
        case .finalizing: return GuesliTheme.accent
        }
    }

    @ViewBuilder
    private var sortButton: some View {
        Menu {
            ForEach([MeetingBrowserSort.newestFirst, .oldestFirst], id: \.self) { option in
                Button {
                    selectedSort = option
                } label: {
                    HStack {
                        Text(option.label)
                        if selectedSort == option {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 11))
                Text(selectedSort.label)
                    .font(.system(size: 11))
            }
            .foregroundStyle(selectedSort != .newestFirst ? GuesliTheme.accent : GuesliTheme.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(selectedSort != .newestFirst ? GuesliTheme.accent.opacity(0.12) : GuesliTheme.surfacePrimary.opacity(0.5))
            .clipShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    @ViewBuilder
    private var dateFilterButton: some View {
        Menu {
            ForEach(availableFilters, id: \.self) { filter in
                Button {
                    selectedFilter = filter
                } label: {
                    HStack {
                        Text(filter.label)
                        if selectedFilter == filter {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 11))
                if selectedFilter != .all {
                    Text(selectedFilter.label)
                        .font(.system(size: 11))
                }
            }
            .foregroundStyle(selectedFilter != .all ? GuesliTheme.accent : GuesliTheme.textTertiary)
            .padding(.horizontal, selectedFilter != .all ? 8 : 0)
            .padding(.vertical, 3)
            .background(selectedFilter != .all ? GuesliTheme.accent.opacity(0.12) : Color.clear)
            .clipShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var availableFilters: [MeetingBrowserFilter] {
        MeetingBrowserLogic.availableFilters(for: scopedMeetings)
    }

    @ViewBuilder
    private var emptyState: some View {
        VStack(alignment: .leading, spacing: GuesliTheme.spacing12) {
            Image(systemName: appState.selectedFolderID == nil ? "person.2.wave.2" : "folder")
                .font(.system(size: 30, weight: .thin))
                .foregroundStyle(GuesliTheme.textTertiary)

            Text(appState.selectedFolderID == nil ? "No meetings yet" : "No meetings in this folder")
                .font(GuesliTheme.title3())
                .foregroundStyle(GuesliTheme.textSecondary)

            Text(
                appState.selectedFolderID == nil
                    ? "Start a recording from the menu bar to create your first meeting note."
                    : "Choose another folder or move a meeting here from the browser."
            )
            .font(GuesliTheme.callout())
            .foregroundStyle(GuesliTheme.textTertiary)
            .frame(maxWidth: 320, alignment: .leading)
        }
        .padding(GuesliTheme.spacing24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(GuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: GuesliTheme.cornerXL))
        .overlay(
            RoundedRectangle(cornerRadius: GuesliTheme.cornerXL)
                .strokeBorder(GuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }
}

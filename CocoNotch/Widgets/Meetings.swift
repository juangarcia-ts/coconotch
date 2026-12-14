import CocoNotchCore
import EventKit
import SwiftUI

extension NotchWidget {
    static let meetings = NotchWidget(
        id: "meetings",
        title: String(localized: "Meetings"),
        systemImage: "calendar",
        makeView: { AnyView(MeetingsView()) },
        makeSettings: { AnyView(MeetingsSettings()) },
        makeSummary: { AnyView(MeetingsSummary()) },
        makeSummarySettings: { AnyView(MeetingsSummarySettings()) }
    )
}

private let hidesAllDayKey = "meetings.hidesAllDay"
private let hidesDeclinedKey = "meetings.hidesDeclined"
private let hidesWithoutLinkKey = "meetings.hidesWithoutLink"
private let hiddenCalendarIDsKey = "meetings.hiddenCalendarIDs"
/// Enough for the calendar icon and the first few letters of a title in a split notch.
private let compactTitleMinWidth: CGFloat = 50
private let headsUpMinutesKey = "meetings.headsUpMinutes"
private let showsPastEventsKey = "meetings.showsPastEvents"
private let headsUpSticksKey = "meetings.headsUpSticks"
private let alertLeadSecondsKey = "meetings.alertLeadSeconds"
private let showsNextMeetingKey = "meetings.showsNextMeeting"
private let homeCountKey = "meetings.homeCount"
private let agendaLimit = 3
private let defaultHidesAllDay = true
private let defaultHidesDeclined = true
private let defaultHidesWithoutLink = false
private let defaultHeadsUpMinutes = 10
private let defaultShowsPastEvents = true
private let defaultHeadsUpSticks = true
private let defaultAlertLeadSeconds = 0
private let defaultHomeCount = 2
private let headsUpGrace: TimeInterval = 10 * 60
private let headsUpActivityID = "meetings.headsUp"
private let nextMeetingActivityID = "meetings.next"

// One store for the whole app: Apple recommends reusing it, and creating one is slow.
private let eventStore = EKEventStore()

private func getMeetings(on day: Date) -> [Meeting] {
    guard EKEventStore.authorizationStatus(for: .event) == .fullAccess,
        let interval = getDayInterval(for: day, calendar: .current)
    else { return [] }
    let predicate = eventStore.predicateForEvents(withStart: interval.start, end: interval.end, calendars: nil)
    return eventStore.events(matching: predicate).map { event in
        Meeting(
            // Occurrences of a repeating event share an identifier, so the start time keeps each one unique.
            id: "\(event.eventIdentifier ?? "")-\(event.startDate.timeIntervalSince1970)",
            title: event.title ?? String(localized: "Untitled"),
            start: event.startDate,
            end: event.endDate,
            isAllDay: event.isAllDay,
            calendarID: event.calendar?.calendarIdentifier ?? "",
            isDeclined: event.attendees?.first(where: \.isCurrentUser)?.participantStatus == .declined,
            link: findMeetingLink(in: [event.url?.absoluteString, event.location, event.notes])
        )
    }
}

/// Loads today's meetings for the whole app, so the closed notch can use them too, not just the Meetings tab.
@Observable
final class MeetingsStore {
    static let shared = MeetingsStore()

    private(set) var accessStatus = EKEventStore.authorizationStatus(for: .event)
    // Fetched once a minute and when calendars change, not on every render.
    private(set) var todaysMeetings: [Meeting] = []
    /// The day picked in the Meetings tab; nil follows today. The heads-up always uses today.
    private(set) var selectedDay: Date?
    private(set) var selectedDaysMeetings: [Meeting] = []
    private var refreshTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?
    /// The meeting shown in the closed notch, if any.
    private(set) var headsUpMeetingID: String?
    private var dismissedHeadsUpIDs: Set<String> = []
    private(set) var isRefreshing = false

    /// Reloads meetings once a minute and re-checks the heads-up every 15 seconds, without querying EventKit that
    /// often; the heads-up and its card get their own wake-ups. Never asks for access; that happens from the Meetings tab.
    func start() {
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.refreshAccessStatus()
                for _ in 0..<4 {
                    try? await Task.sleep(for: .seconds(15))
                    self?.updateHeadsUp()
                }
            }
        }
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: eventStore, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAccessStatus() }
        }
    }

    /// Re-reads access, which the user may have changed in System Settings, then reloads meetings.
    func refreshAccessStatus() {
        accessStatus = EKEventStore.authorizationStatus(for: .event)
        todaysMeetings = getMeetings(on: .now)
        // A picked day becomes today at midnight, and then follows today like an unpicked one.
        selectedDay = selectedDay.flatMap { getSelectedDay(picked: $0, now: .now, calendar: .current) }
        loadSelectedDay()
        updateHeadsUp()
    }

    func select(_ day: Date) {
        selectedDay = getSelectedDay(picked: day, now: .now, calendar: .current)
        loadSelectedDay()
    }

    private func loadSelectedDay() {
        selectedDaysMeetings = selectedDay.map(getMeetings(on:)) ?? todaysMeetings
    }

    func dismissHeadsUp() {
        if let headsUpMeetingID { dismissedHeadsUpIDs.insert(headsUpMeetingID) }
        updateHeadsUp()
    }

    func updateHeadsUp() {
        let now = Date.now
        let defaults = UserDefaults.standard
        let upcoming = getUpcomingMeetings(
            todaysMeetings,
            now: now,
            hidesAllDay: defaults.object(forKey: hidesAllDayKey) as? Bool ?? defaultHidesAllDay,
            hidesDeclined: defaults.object(forKey: hidesDeclinedKey) as? Bool ?? defaultHidesDeclined,
            hidesWithoutLink: defaults.object(forKey: hidesWithoutLinkKey) as? Bool ?? defaultHidesWithoutLink,
            hiddenCalendarIDs: decodeIDSet(defaults.string(forKey: hiddenCalendarIDsKey) ?? "")
        )
        let leadMinutes = defaults.object(forKey: headsUpMinutesKey) as? Int ?? defaultHeadsUpMinutes
        let alertLead = TimeInterval(defaults.object(forKey: alertLeadSecondsKey) as? Int ?? defaultAlertLeadSeconds)
        let sticks = defaults.object(forKey: headsUpSticksKey) as? Bool ?? defaultHeadsUpSticks
        let meeting = getHeadsUpMeeting(
            upcoming,
            now: now,
            leadTime: TimeInterval(leadMinutes * 60),
            // A sticky heads-up stays until dismissed or the meeting ends.
            grace: sticks ? .infinity : headsUpGrace,
            dismissedIDs: dismissedHeadsUpIDs
        )
        headsUpMeetingID = meeting?.id
        updateNextMeeting(
            meeting == nil && defaults.object(forKey: showsNextMeetingKey) as? Bool ?? true
                ? getNextMeeting(upcoming, now: now) : nil)
        wakeTask?.cancel()
        if let wake = getNextHeadsUpChange(
            upcoming, now: now, leadTime: TimeInterval(leadMinutes * 60), alertLead: alertLead,
            dismissedIDs: dismissedHeadsUpIDs)
        {
            // The 15-second poll could be up to 15 seconds late, so wake right when the heads-up changes.
            wakeTask = Task { [weak self] in
                guard (try? await Task.sleep(for: .seconds(wake.timeIntervalSince(now)))) != nil else { return }
                self?.updateHeadsUp()
            }
        }
        guard let meeting else {
            ActivityCenter.shared.remove(id: headsUpActivityID)
            return
        }
        let priority = getHeadsUpPriority(start: meeting.start, now: now, alertLead: alertLead)
        ActivityCenter.shared.post(
            NotchActivity(
                id: headsUpActivityID,
                widgetID: NotchWidget.meetings.id,
                priority: priority,
                sortDate: meeting.start,
                makeLeading: { AnyView(HeadsUpTitle(meeting: meeting)) },
                makeTrailing: { AnyView(HeadsUpCountdown(meeting: meeting)) },
                makeCompact: {
                    AnyView(
                        // The countdown keeps its width; the title takes what's left, but always its first letters.
                        HStack(spacing: 5) {
                            HeadsUpTitle(meeting: meeting).frame(minWidth: compactTitleMinWidth, alignment: .leading)
                            HeadsUpCountdown(meeting: meeting).fixedSize().layoutPriority(1)
                        }
                    )
                },
                makeAlert: { AnyView(HeadsUpAlert(meeting: meeting, isUrgent: priority == .urgent)) },
                isAlertSticky: sticks && priority == .urgent
            )
        )
    }

    /// Until the heads-up takes over, the next meeting sits in the closed notch whenever nothing else wants it.
    private func updateNextMeeting(_ meeting: Meeting?) {
        guard let meeting else {
            ActivityCenter.shared.remove(id: nextMeetingActivityID)
            return
        }
        ActivityCenter.shared.post(
            NotchActivity(
                id: nextMeetingActivityID,
                widgetID: NotchWidget.meetings.id,
                priority: .low,
                sortDate: meeting.start,
                makeLeading: { AnyView(NextMeetingTitle(meeting: meeting)) },
                makeTrailing: { AnyView(NextMeetingCountdown(meeting: meeting)) },
                makeCompact: {
                    AnyView(
                        HStack(spacing: 5) {
                            NextMeetingTitle(meeting: meeting).frame(
                                minWidth: compactTitleMinWidth, alignment: .leading)
                            NextMeetingCountdown(meeting: meeting).fixedSize().layoutPriority(1)
                        }
                    )
                }
            )
        )
    }

    /// Asks remote calendars such as Google to sync now; `EKEventStoreChanged` reloads meetings if anything changed.
    func refresh() async {
        isRefreshing = true
        eventStore.refreshSourcesIfNecessary()
        // The sync runs in the background with no completion callback, so give it a moment before reloading.
        try? await Task.sleep(for: .seconds(2))
        refreshAccessStatus()
        isRefreshing = false
    }

    func requestAccess() async {
        _ = try? await eventStore.requestFullAccessToEvents()
        refreshAccessStatus()
    }
}

private struct MeetingsView: View {
    @AppStorage(hidesAllDayKey) private var hidesAllDay = defaultHidesAllDay
    @AppStorage(hidesDeclinedKey) private var hidesDeclined = defaultHidesDeclined
    @AppStorage(hidesWithoutLinkKey) private var hidesWithoutLink = defaultHidesWithoutLink
    @AppStorage(hiddenCalendarIDsKey) private var storedHiddenCalendarIDs = ""
    @AppStorage(showsPastEventsKey) private var showsPastEvents = defaultShowsPastEvents
    private let store = MeetingsStore.shared

    var body: some View {
        Group {
            switch store.accessStatus {
            case .fullAccess:
                agenda
            case .notDetermined:
                WidgetPrompt(
                    systemImage: NotchWidget.meetings.systemImage,
                    message: String(localized: "See your next meetings and join them from the notch.")
                ) {
                    Button("Allow Calendar Access") { Task { await store.requestAccess() } }
                }
            default:
                WidgetPrompt(
                    systemImage: NotchWidget.meetings.systemImage,
                    message: String(
                        localized: "CocoNotch can't read your calendars. You can allow it in System Settings.")
                ) {
                    Button("Open Privacy Settings") { openPrivacySettings("Privacy_Calendars") }
                }
            }
        }
        // Access may have been granted in System Settings since the notch last opened.
        .onAppear { store.refreshAccessStatus() }
    }

    private var agenda: some View {
        TimelineView(.everyMinute) { context in
            let agenda = makeAgenda(
                getAgendaMeetings(
                    store.selectedDaysMeetings,
                    day: store.selectedDay,
                    now: context.date,
                    showsPastEvents: showsPastEvents,
                    hidesAllDay: hidesAllDay,
                    hidesDeclined: hidesDeclined,
                    hidesWithoutLink: hidesWithoutLink,
                    hiddenCalendarIDs: decodeIDSet(storedHiddenCalendarIDs)
                ),
                now: context.date,
                limit: agendaLimit
            )
            HStack(alignment: .top, spacing: 12) {
                MonthCalendar(selectedDay: store.selectedDay, now: context.date, select: store.select)
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(formatAgendaTitle(day: store.selectedDay))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        if store.selectedDay != nil {
                            Button("Today") { store.select(context.date) }
                                .buttonStyle(.borderless)
                                .font(.caption)
                                .help("Go back to today")
                        }
                        Spacer()
                        Group {
                            if store.isRefreshing {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Button("Refresh", systemImage: "arrow.clockwise") { Task { await store.refresh() } }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.borderless)
                                    .help("Sync your calendars now")
                            }
                        }
                        // Same slot as the Settings button above, so the two icons line up.
                        .frame(width: 40)
                    }
                    .padding(.leading, 10)
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(agenda.earlier) { meeting in
                            PastMeetingRow(meeting: meeting)
                        }
                    }
                    if let next = agenda.next {
                        NextMeetingCard(meeting: next, now: context.date)
                    }
                    ForEach(agenda.rest) { meeting in
                        MeetingRow(meeting: meeting)
                    }
                    if agenda.hiddenCount > 0 {
                        Text("+\(agenda.hiddenCount) more")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if agenda.isEmpty {
                        Text(formatEmptyAgenda(day: store.selectedDay))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                    }
                }
            }
        }
    }

}

private struct NextMeetingCard: View {
    let meeting: Meeting
    let now: Date

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(meeting.title)
                    .font(.headline)
                    .lineLimit(1)
                Text("\(formatTimeRange(meeting)) · \(formatCountdown(now: now, start: meeting.start))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if MeetingsStore.shared.headsUpMeetingID == meeting.id {
                Button("Dismiss", systemImage: "bell.slash") { MeetingsStore.shared.dismissHeadsUp() }
                    .buttonStyle(.bordered)
                    .help("Hide this meeting's reminder in the closed notch")
            }
            if let link = meeting.link {
                Link(destination: link) {
                    Label("Join", systemImage: "video.fill")
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct MeetingRow: View {
    let meeting: Meeting

    var body: some View {
        HStack(spacing: 10) {
            Text(formatStartTime(meeting))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
                .frame(minWidth: 56, alignment: .leading)
            Text(meeting.title)
                .lineLimit(1)
            Spacer()
            if let link = meeting.link {
                Link(destination: link) {
                    Image(systemName: "video")
                }
                .help("Join")
                .accessibilityLabel("Join meeting")
            }
        }
        .padding(.horizontal, 10)
    }
}

/// The next meetings today, for the Home tab.
private struct MeetingsSummary: View {
    @AppStorage(hidesAllDayKey) private var hidesAllDay = defaultHidesAllDay
    @AppStorage(hidesDeclinedKey) private var hidesDeclined = defaultHidesDeclined
    @AppStorage(hidesWithoutLinkKey) private var hidesWithoutLink = defaultHidesWithoutLink
    @AppStorage(hiddenCalendarIDsKey) private var storedHiddenCalendarIDs = ""
    @AppStorage(homeCountKey) private var homeCount = defaultHomeCount
    private let store = MeetingsStore.shared

    var body: some View {
        TimelineView(.everyMinute) { context in
            let meetings = getUpcomingMeetings(
                store.todaysMeetings,
                now: context.date,
                hidesAllDay: hidesAllDay,
                hidesDeclined: hidesDeclined,
                hidesWithoutLink: hidesWithoutLink,
                hiddenCalendarIDs: decodeIDSet(storedHiddenCalendarIDs)
            )
            .prefix(homeCount)
            VStack(alignment: .leading, spacing: 5) {
                if let next = meetings.first {
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(getCalendarColor(id: next.calendarID))
                            .frame(width: 3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(next.title)
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                            Text(formatTimeRange(next))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        VStack(alignment: .trailing, spacing: 4) {
                            Text(formatCountdown(now: context.date, start: next.start))
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Color.accentColor)
                            if let link = next.link {
                                Link(destination: link) {
                                    Image(systemName: "video")
                                }
                                .help("Join")
                                .accessibilityLabel("Join meeting")
                            }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    ForEach(meetings.dropFirst()) { meeting in
                        HStack(spacing: 8) {
                            Text(formatStartTime(meeting))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.tertiary)
                                // Translated "All day" labels can be wider than the times, so they widen the column.
                                .fixedSize()
                                .frame(minWidth: 44, alignment: .leading)
                            Text(meeting.title)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .padding(.leading, 13)
                    }
                } else {
                    SummaryMessage(formatMeetingsSummaryEmpty(hasCalendarAccess: store.accessStatus == .fullAccess))
                }
            }
        }
    }
}

private func getCalendarColor(id: String) -> Color {
    Color(nsColor: eventStore.calendar(withIdentifier: id)?.color ?? .controlAccentColor)
}

private struct MeetingsSummarySettings: View {
    @AppStorage(homeCountKey) private var homeCount = defaultHomeCount

    var body: some View {
        Picker("Meetings shown", selection: $homeCount) {
            ForEach(1...3, id: \.self) { Text("\($0)").tag($0) }
        }
    }
}

/// An ended meeting: smaller and struck through, with no join link.
private struct PastMeetingRow: View {
    let meeting: Meeting

    var body: some View {
        HStack(spacing: 10) {
            Text(formatStartTime(meeting))
                .font(.caption2.monospacedDigit())
                .fixedSize()
                .frame(minWidth: 56, alignment: .leading)
            Text(meeting.title)
                .font(.caption)
                .strikethrough()
                .lineLimit(1)
        }
        .foregroundStyle(.tertiary)
        .padding(.horizontal, 10)
    }
}

/// A compact month grid for picking the agenda's day, drawn to match the panel instead of the stock date picker.
private struct MonthCalendar: View {
    /// nil for today.
    let selectedDay: Date?
    let now: Date
    let select: (Date) -> Void
    @State private var monthOffset = 0
    private let calendar = Calendar.current
    private let cellSize: CGFloat = 22

    var body: some View {
        let selection = selectedDay ?? now
        let grid = makeMonthGrid(around: selection, monthOffset: monthOffset, calendar: calendar)
        VStack(spacing: 4) {
            HStack(spacing: 2) {
                Text(grid.month.formatted(.dateTime.month(.wide).year()))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Previous Month", systemImage: "chevron.left") { monthOffset -= 1 }
                Button("Next Month", systemImage: "chevron.right") { monthOffset += 1 }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .font(.caption.weight(.semibold))
            .padding(.leading, 4)
            .padding(.bottom, 2)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(cellSize), spacing: 2), count: 7), spacing: 2) {
                ForEach(Array(getWeekdaySymbols(calendar: calendar).enumerated()), id: \.offset) { _, symbol in
                    Text(symbol)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.tertiary)
                }
                ForEach(grid.days.indices, id: \.self) { index in
                    if let day = grid.days[index] {
                        DayCell(
                            day: day,
                            mark: getDayMark(day, selection: selection, now: now, calendar: calendar),
                            size: cellSize
                        ) { select(day) }
                    } else {
                        Color.clear.frame(width: cellSize, height: cellSize)
                    }
                }
            }
        }
        .frame(width: cellSize * 7 + 12)
        // Picking a day, or going back to today, shows that day's month again.
        .onChange(of: selectedDay) { monthOffset = 0 }
    }
}

private struct DayCell: View {
    let day: Date
    let mark: DayMark
    let size: CGFloat
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(day.formatted(.dateTime.day()))
                .font(.caption.monospacedDigit().weight(mark == .plain ? .regular : .semibold))
                .foregroundStyle(mark == .selected ? Color.white : mark == .today ? Color.accentColor : Color.primary)
                .frame(width: size, height: size)
                .background {
                    Circle().fill(
                        mark == .selected ? Color.accentColor : Color.primary.opacity(isHovering ? 0.12 : 0))
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovering)
    }
}

private struct MeetingsSettings: View {
    @AppStorage(hidesAllDayKey) private var hidesAllDay = defaultHidesAllDay
    @AppStorage(hidesDeclinedKey) private var hidesDeclined = defaultHidesDeclined
    @AppStorage(hidesWithoutLinkKey) private var hidesWithoutLink = defaultHidesWithoutLink
    @AppStorage(hiddenCalendarIDsKey) private var storedHiddenCalendarIDs = ""
    @AppStorage(headsUpMinutesKey) private var headsUpMinutes = defaultHeadsUpMinutes
    @AppStorage(showsPastEventsKey) private var showsPastEvents = defaultShowsPastEvents
    @AppStorage(showsNextMeetingKey) private var showsNextMeeting = true
    @AppStorage(headsUpSticksKey) private var headsUpSticks = defaultHeadsUpSticks
    @AppStorage(alertLeadSecondsKey) private var alertLeadSeconds = defaultAlertLeadSeconds

    var body: some View {
        Form {
            Toggle("Show past events", isOn: $showsPastEvents)
            Toggle("Hide all-day events", isOn: $hidesAllDay)
            Toggle("Hide events I declined", isOn: $hidesDeclined)
            Toggle("Hide events without a Meet, Zoom or Teams link", isOn: $hidesWithoutLink)
                .onChange(of: hidesWithoutLink) { MeetingsStore.shared.updateHeadsUp() }
            Toggle("Show the next meeting in the closed notch when nothing else is", isOn: $showsNextMeeting)
                .onChange(of: showsNextMeeting) { MeetingsStore.shared.updateHeadsUp() }
            Picker("Heads-up in the closed notch", selection: $headsUpMinutes) {
                Text("Off").tag(0)
                ForEach([1, 5, 10, 15], id: \.self) { minutes in
                    Text("\(minutes) min before").tag(minutes)
                }
            }
            Toggle("Keep the heads-up open once the meeting starts, until I dismiss it", isOn: $headsUpSticks)
                .disabled(headsUpMinutes == 0)
                .onChange(of: headsUpSticks) { MeetingsStore.shared.updateHeadsUp() }
            Picker("Show the meeting card", selection: $alertLeadSeconds) {
                Text("When it starts").tag(0)
                ForEach([10, 30, 60], id: \.self) { seconds in
                    Text("\(seconds) sec before").tag(seconds)
                }
            }
            .disabled(headsUpMinutes == 0)
            .onChange(of: alertLeadSeconds) { MeetingsStore.shared.updateHeadsUp() }
            Section("Calendars") {
                if EKEventStore.authorizationStatus(for: .event) != .fullAccess {
                    Text("Open the Meetings tab in the notch and allow calendar access to choose calendars here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(eventStore.calendars(for: .event), id: \.calendarIdentifier) { calendar in
                    Toggle(isOn: makeVisibilityBinding(for: calendar.calendarIdentifier)) {
                        HStack {
                            Circle()
                                .fill(Color(nsColor: calendar.color ?? .gray))
                                .frame(width: 8, height: 8)
                            Text(calendar.title)
                            Text(calendar.source?.title ?? "")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // Stores hidden calendars rather than shown ones, so calendars added later appear by default.
    private func makeVisibilityBinding(for calendarID: String) -> Binding<Bool> {
        Binding(
            get: { !decodeIDSet(storedHiddenCalendarIDs).contains(calendarID) },
            set: { isVisible in
                var hiddenIDs = decodeIDSet(storedHiddenCalendarIDs)
                if isVisible {
                    hiddenIDs.remove(calendarID)
                } else {
                    hiddenIDs.insert(calendarID)
                }
                storedHiddenCalendarIDs = encodeIDSet(hiddenIDs)
            }
        )
    }
}

/// The left side of the meeting heads-up in the closed notch.
private struct HeadsUpTitle: View {
    let meeting: Meeting

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "calendar")
                .foregroundStyle(.orange)
            Text(meeting.title)
        }
    }
}

private struct NextMeetingTitle: View {
    let meeting: Meeting

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "calendar")
                .foregroundStyle(.secondary)
            Text(meeting.title)
        }
    }
}

private struct NextMeetingCountdown: View {
    let meeting: Meeting

    var body: some View {
        TimelineView(.everyMinute) { context in
            Text(formatCountdown(now: context.date, start: meeting.start))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }
}

/// The right side of the meeting heads-up: a seconds countdown, then a pulsing camera once the meeting starts.
private struct HeadsUpCountdown: View {
    let meeting: Meeting

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            if context.date >= meeting.start {
                Image(systemName: "video.fill")
                    .foregroundStyle(.green)
                    .symbolEffect(.pulse)
            } else {
                Text(formatTimer(seconds: Int(meeting.start.timeIntervalSince(context.date).rounded(.up))))
                    .monospacedDigit()
            }
        }
    }
}

/// Drops down under the heads-up when it appears and when the meeting starts, so it is hard to miss.
private struct HeadsUpAlert: View {
    let meeting: Meeting
    let isUrgent: Bool

    var body: some View {
        if isUrgent {
            StartedMeetingAlert(meeting: meeting)
        } else {
            upcoming
        }
    }

    private var upcoming: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(meeting.title)
                .font(.title3.bold())
                .lineLimit(1)
            Text("\(formatTimeRange(meeting)) · \(formatCountdown(now: .now, start: meeting.start))")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 18)
        .padding(.top, 4)
        .padding(.bottom, 16)
    }
}

/// The alert once the meeting has started: a red, pulsing card, since it stays open until dismissed.
private struct StartedMeetingAlert: View {
    let meeting: Meeting
    @State private var isPulsing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(systemName: "video.fill")
                    .font(.title)
                    .foregroundStyle(.white)
                    .frame(width: 56, height: 56)
                    .background(Color.red, in: Circle())
                    .symbolEffect(.pulse)
                VStack(alignment: .leading, spacing: 2) {
                    TimelineView(.everyMinute) { context in
                        Text(formatStartedAgo(now: context.date, start: meeting.start).uppercased())
                            .font(.callout.weight(.heavy))
                            .foregroundStyle(.red)
                    }
                    Text(meeting.title)
                        .font(.title.bold())
                    Text(formatTimeRange(meeting))
                        .font(.body.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 10) {
                if let link = meeting.link {
                    Button {
                        NSWorkspace.shared.open(link)
                        MeetingsStore.shared.dismissHeadsUp()
                    } label: {
                        Label("Join", systemImage: "video.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                }
                Button {
                    MeetingsStore.shared.dismissHeadsUp()
                } label: {
                    Label("Dismiss", systemImage: "xmark").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.large)
        }
        // Wider than the island's row, which follows the short closed-notch titles.
        .frame(minWidth: 460, maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.red.opacity(0.18), in: RoundedRectangle(cornerRadius: 22))
        .overlay(
            RoundedRectangle(cornerRadius: 22)
                .strokeBorder(Color.red.opacity(isPulsing ? 1 : 0.3), lineWidth: 2)
        )
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .padding(.bottom, 12)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.8).repeatForever()) { isPulsing = true }
        }
    }
}

import Foundation
import NookCore

/// Your schedule across accounts, fetched from Google Calendar a few weeks at a time and kept in memory,
/// so the agenda and the day view open instantly and refresh behind the scenes.
@MainActor
final class CalendarModel: ObservableObject {
    @Published private(set) var events: [CalendarEvent] = []
    /// What each account allowed, from the last fetch.
    @Published private(set) var access: [String: CalendarAccess] = [:]
    /// Whether a fetch has finished at least once, so "nothing today" isn't shown before anything arrived.
    @Published private(set) var loaded = false
    @Published private(set) var isLoading = false

    /// One calendar per signed-in account.
    var makeSources: () -> [String: CalendarSource] = { [:] }

    private var range: (start: Date, end: Date)?
    private var fetchedAt: Date?
    /// The days the fetch under way covers, if one is.
    private var fetching: (start: Date, end: Date)?
    private var generation = 0

    /// Fetches the weeks around `day` unless they're already here and recent.
    /// - Parameters:
    ///   - maxAge: How old what's here may be. Moving around reuses it for minutes; a sync round wants it fresh.
    ///   - quietly: No spinner, for refreshes nobody asked for (after a sync round).
    func refresh(around day: Date = Date(), force: Bool = false, maxAge: TimeInterval = CalendarFreshness.browsing, quietly: Bool = false) {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: day)
        // Enough around the day for the month it's in, shown as up to six weeks.
        guard let needStart = calendar.date(byAdding: .day, value: -37, to: today),
              let needEnd = calendar.date(byAdding: .day, value: 42, to: today) else { return }
        let need = (start: needStart, end: needEnd)
        if !force {
            guard CalendarFreshness.needsFetch(have: range, fetchedAt: fetchedAt, need: need, maxAge: maxAge) else { return }
            // A fetch already under way covers these days: its answer is as fresh as this one's would be.
            if let fetching, fetching.start <= needStart, fetching.end >= needEnd { return }
        }
        guard let start = calendar.date(byAdding: .day, value: -42, to: today),
              let end = calendar.date(byAdding: .day, value: 56, to: today) else { return }
        let sources = makeSources()
        generation += 1
        let current = generation
        fetching = (start, end)
        if !quietly { isLoading = true }
        Task {
            let result = await CalendarSync.run(sources: sources, from: start, to: end)
            // A newer fetch (another day, say) has started; its answer wins.
            guard current == generation else { return }
            // Accounts that couldn't be reached keep what they had.
            let kept = events.filter { result.failed.contains($0.account) }
            let merged = CalendarSync.merged(result.events + kept)
            var access = result.access
            for account in result.failed { access[account] = self.access[account] }
            // Every sync round refetches: redraw only when something changed.
            if merged != events { events = merged }
            if access != self.access { self.access = access }
            range = (start, end)
            fetchedAt = Date()
            fetching = nil
            if !loaded { loaded = true }
            if isLoading { isLoading = false }
        }
    }

    /// After signing in again or adding an account: the next look fetches afresh.
    func invalidate() {
        fetchedAt = nil
    }

    /// The day's all-day events and timed events, in order.
    func events(on day: Date) -> (allDay: [CalendarEvent], timed: [CalendarEvent]) {
        let start = Calendar.current.startOfDay(for: day)
        let onDay = events.filter { $0.overlaps(dayStart: start) }
        return (onDay.filter(\.isAllDay), onDay.filter { !$0.isAllDay })
    }

    /// Accounts that have to sign in again before their calendar shows.
    var needsPermission: [String] {
        access.filter { $0.value == .needsPermission }.map(\.key).sorted()
    }

    /// The Calendar API is off in the Google Cloud project; the link turns it on.
    var apiDisabledLink: URL? {
        for value in access.values {
            if case .apiDisabled(let link) = value {
                return link ?? URL(string: "https://console.cloud.google.com/apis/library/calendar-json.googleapis.com")
            }
        }
        return nil
    }
}

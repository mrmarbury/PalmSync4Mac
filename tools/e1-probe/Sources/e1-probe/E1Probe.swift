import EventKit
import Foundation

// E1 PROBE — live EventKit measurement of recurring-series exception behavior
// (issue #54, datebook one-way sync contract, macOS only).
//
// WHY THIS EXISTS: the ratified sync laws require that deleting or editing a
// single occurrence of an Apple recurring series becomes Palm exception
// machinery. The macOS EventKit HEADERS expose no EXDATE surface (verified
// twice against the SDK headers: zero matches for exception/EXDATE), so the
// open question is whether the same information is observable at runtime —
// through the identifiers and detachment flags the fetch API does expose.
// This probe measures that on a real calendar store, on a throwaway calendar
// it creates and removes itself. It gathers EVIDENCE ONLY: no contract
// interpretation lives here; the engineer decides what the data means.
//
// SAFETY (absolute, non-negotiable):
//   - The probe writes ONLY to a calendar named "PalmSync E1 Probe" on a
//     LOCAL ("On My Mac") source — never iCloud/Exchange/CalDAV.
//   - A leftover calendar of that name is deleted before the run starts.
//   - All fetches are scoped to the probe calendar.
//   - A defer block removes the probe calendar on EVERY exit path.
//
// All EventKit calls below were verified against the macOS SDK headers, not
// from memory (AGENTS.md hard constraint): requestFullAccessToEvents
// (EKEventStore.h, macOS 14+ async import), EKSpan thisEvent/futureEvents
// (EKEventStore.h lines 17-29), saveEvent:span:error: / removeEvent:span:error:
// (auto-committing, macOS 10.14+), saveCalendar:commit:error: /
// removeCalendar:commit:error:, eventWithIdentifier:, calendarItemWithIdentifier:,
// EKCalendarItem's calendarItemIdentifier/calendarItemExternalIdentifier/
// hasRecurrenceRules, EKEvent's eventIdentifier/occurrenceDate/isDetached.

let probeCalendarTitle = "PalmSync E1 Probe"

// MARK: - Formatting helpers

/// One line per rule, enough to compare rules before/after mutations without
/// inventing an interpretation: raw EventKit values as-is.
func ruleDump(_ rule: EKRecurrenceRule) -> String {
    var parts: [String] = []
    parts.append("frequency=\(rule.frequency.rawValue)")
    parts.append("interval=\(rule.interval)")
    parts.append("firstDayOfTheWeek=\(rule.firstDayOfTheWeek)")
    if let dows = rule.daysOfTheWeek {
        parts.append(
            "daysOfTheWeek=["
                + dows.map { "\($0.dayOfTheWeek.rawValue)/weekNumber=\($0.weekNumber)" }
                    .joined(separator: ", ") + "]")
    } else {
        parts.append("daysOfTheWeek=nil")
    }
    parts.append("daysOfTheMonth=\(rule.daysOfTheMonth?.map { $0.intValue } ?? [])")
    parts.append("daysOfTheYear=\(rule.daysOfTheYear?.map { $0.intValue } ?? [])")
    parts.append("weeksOfTheYear=\(rule.weeksOfTheYear?.map { $0.intValue } ?? [])")
    parts.append("monthsOfTheYear=\(rule.monthsOfTheYear?.map { $0.intValue } ?? [])")
    parts.append("setPositions=\(rule.setPositions?.map { $0.intValue } ?? [])")
    if let end = rule.recurrenceEnd {
        if let endDate = end.endDate {
            parts.append("recurrenceEnd=endDate(\(dateFormatter.string(from: endDate)))")
        } else {
            parts.append("recurrenceEnd=occurrenceCount(\(end.occurrenceCount))")
        }
    } else {
        parts.append("recurrenceEnd=nil(never)")
    }
    return parts.joined(separator: " ")
}

/// Fixed-format dates so the raw evidence lines are diffable across scenarios.
let dateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss ZZZ"
    formatter.locale = Locale(identifier: "en_US_POSIX")
    return formatter
}()

/// Raw field dump of one fetched event — every identifier, date and flag the
/// exception question could possibly hinge on, with zero analysis baked in.
func dumpEvent(_ event: EKEvent, index: Int) {
    print("  event[\(index)] {")
    print("    eventIdentifier:            \(event.eventIdentifier ?? "<nil>")")
    print("    calendarItemIdentifier:     \(event.calendarItemIdentifier)")
    print("    calendarItemExternalIdentifier: \(event.calendarItemExternalIdentifier ?? "<nil>")")
    print("    title:                      \(event.title ?? "<nil>")")
    print("    startDate:                  \(dateFormatter.string(from: event.startDate))")
    print("    endDate:                    \(dateFormatter.string(from: event.endDate))")
    print("    occurrenceDate:            \(event.occurrenceDate.map { dateFormatter.string(from: $0) } ?? "<nil>")")
    print("    isDetached:                 \(event.isDetached)")
    print("    hasRecurrenceRules:         \(event.hasRecurrenceRules)")
    print("    recurrenceRules:            \(event.recurrenceRules?.count ?? 0) rule(s)")
    for rule in event.recurrenceRules ?? [] {
        print("      rule: \(ruleDump(rule))")
    }
    print("  }")
}

/// The decisive series-link question, as a side-by-side summary: do all
/// occurrences — detached or not — share one eventIdentifier?
func dumpIdentifierSummary(_ events: [EKEvent], label: String) {
    let eventIds = Set(events.map { $0.eventIdentifier ?? "<nil>" })
    let itemIds = Set(events.map { $0.calendarItemIdentifier })
    print("--- identifiers [\(label)]: \(events.count) occurrence(s) fetched, "
        + "\(eventIds.count) distinct eventIdentifier(s), "
        + "\(itemIds.count) distinct calendarItemIdentifier(s) ---")
    for id in eventIds.sorted() {
        let occurrencesWithId = events.filter { ($0.eventIdentifier ?? "<nil>") == id }
        let detached = occurrencesWithId.filter { $0.isDetached }
        print("  eventIdentifier \(id): \(occurrencesWithId.count) occurrence(s), "
            + "\(detached.count) detached")
    }
}

/// Fetches the probe calendar's events in [windowStart, windowEnd] and dumps
/// every occurrence plus the identifier summary. Scoped to the probe calendar
/// so nothing outside the throwaway calendar is ever read.
func dumpWindow(_ store: EKEventStore, calendar: EKCalendar, label: String,
                windowStart: Date, windowEnd: Date) {
    let predicate = store.predicateForEvents(withStart: windowStart, end: windowEnd,
                                              calendars: [calendar])
    let events = store.events(matching: predicate).sorted { $0.startDate < $1.startDate }
    print("--- window dump [\(label)]: \(events.count) event(s) fetched ---")
    for (index, event) in events.enumerated() {
        dumpEvent(event, index: index)
    }
    dumpIdentifierSummary(events, label: label)
}

/// Looks an identifier up BOTH ways EventKit offers and dumps what comes
/// back — does the store hand back the series "master"? With which rule?
func lookupAndDump(_ store: EKEventStore, identifier: String, label: String) {
    print("--- lookup [\(label)] for identifier \(identifier) ---")
    if let event = store.event(withIdentifier: identifier) {
        print("  event(withIdentifier:) returned an EKEvent:")
        dumpEvent(event, index: 0)
    } else {
        print("  event(withIdentifier:) returned nil")
    }
    if let item = store.calendarItem(withIdentifier: identifier) {
        print("  calendarItem(withIdentifier:) returned a \(type(of: item)) "
            + "with calendarItemIdentifier \(item.calendarItemIdentifier)")
    } else {
        print("  calendarItem(withIdentifier:) returned nil")
    }
}

/// Fetches the probe calendar's current events (unsorted — callers pick what
/// they need from the expansion).
func probeEvents(_ store: EKEventStore, calendar: EKCalendar,
                 windowStart: Date, windowEnd: Date) -> [EKEvent] {
    let predicate = store.predicateForEvents(withStart: windowStart, end: windowEnd,
                                              calendars: [calendar])
    return store.events(matching: predicate)
}

/// Day-relative helper: the given day offset from today at the given local hour.
func dateAt(dayOffset: Int, hour: Int) -> Date {
    let calendar = Calendar.current
    let startOfToday = calendar.startOfDay(for: Date())
    let day = calendar.date(byAdding: .day, value: dayOffset, to: startOfToday)!
    return calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day)!
}

/// The occurrence whose start day matches the target day (daily series:
/// exactly one per day in the window, unless a scenario changed that).
func occurrence(onDay target: Date, in events: [EKEvent]) -> EKEvent? {
    events.first { Calendar.current.isDate($0.startDate, inSameDayAs: target) }
}

// MARK: - Probe

@main
struct E1Probe {
    static func main() async {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        print("=== E1 PROBE START (macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion), "
            + "build \(ProcessInfo.processInfo.operatingSystemVersionString)) ===")

        let store = EKEventStore()
        var probeCalendar: EKCalendar? = nil

        // Cleanup on EVERY exit path: the engineer's calendar store must look
        // untouched after the probe. The calendar removal takes its events
        // with it, so one call restores the world.
        defer {
            print("=== CLEANUP ===")
            if let calendar = probeCalendar {
                do {
                    try store.removeCalendar(calendar, commit: true)
                    print("[cleanup] probe calendar '\(probeCalendarTitle)' removed and committed")
                } catch {
                    print("[cleanup] FAILED to remove probe calendar: \(error)")
                }
            } else {
                print("[cleanup] no probe calendar was created; nothing to remove")
            }
        }

        // Step 1 — request full access to events. A TCC prompt may appear for
        // the engineer to approve; that is the expected flow. If access is
        // denied or the request fails outright, stop: no improvising.
        print("=== STEP 1: request full access to events ===")
        print("authorizationStatus(for: .event) before request: "
            + "\(EKEventStore.authorizationStatus(for: .event).rawValue)")
        let granted: Bool
        do {
            granted = try await store.requestFullAccessToEvents()
        } catch {
            print("[STOP] full-access request threw: \(error)")
            return
        }
        guard granted else {
            print("[STOP] full access denied (TCC). Probe not run — "
                + "the fallback is running this probe manually from a terminal.")
            return
        }
        print("full access granted")

        // EventKit gotcha (header-verified — EKEventStore.h, reset discussion):
        // a store created before the access grant can hold a stale source list,
        // because it "brings it back to its initial state" only on reset.
        // Since this store object was created above, possibly before the TCC
        // answer landed, reset it so the source list reflects what the store
        // would return for a fresh, fully-authorized store.
        print("authorizationStatus(for: .event) after request: "
            + "\(EKEventStore.authorizationStatus(for: .event).rawValue)")
        store.reset()
        print("store.reset() called (stale-source-list remedy)")
        print("sources visible after reset: "
            + store.sources.map { "'\($0.title)' (type \($0.sourceType.rawValue))" }
                  .joined(separator: ", "))

        // Step 2 — throwaway calendar on a LOCAL source only.
        print("=== STEP 2: create throwaway calendar on local source ===")
        guard let localSource = store.sources.first(where: { $0.sourceType == .local }) else {
            print("[STOP] no local (On My Mac) source exists — the probe refuses "
                + "to create its calendar on iCloud/Exchange/CalDAV. Probe not run.")
            return
        }
        print("local source found: '\(localSource.title)'")
        for leftover in store.calendars(for: .event) where leftover.title == probeCalendarTitle {
            print("[setup] deleting leftover probe calendar on source '\(leftover.source.title)'")
            do {
                try store.removeCalendar(leftover, commit: true)
            } catch {
                print("[STOP] could not delete leftover probe calendar: \(error)")
                return
            }
        }
        let calendar = EKCalendar(for: .event, eventStore: store)
        calendar.title = probeCalendarTitle
        calendar.source = localSource
        do {
            try store.saveCalendar(calendar, commit: true)
        } catch {
            print("[STOP] could not save probe calendar: \(error)")
            return
        }
        probeCalendar = calendar
        print("probe calendar created and committed on local source '\(localSource.title)'")

        // Step 3 — daily series: 10:00-11:00 starting today+2, no end.
        // A plain daily rule with no recurrenceEnd is the simplest possible
        // series, so any exception behavior we observe is minimal and not an
        // artifact of a complex rule.
        print("=== STEP 3: create daily series 'E1 Probe Series' (today+2, 10:00-11:00, never ends) ===")
        let series = EKEvent(eventStore: store)
        series.title = "E1 Probe Series"
        series.startDate = dateAt(dayOffset: 2, hour: 10)
        series.endDate = dateAt(dayOffset: 2, hour: 11)
        series.calendar = calendar
        series.recurrenceRules = [EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: nil)]
        do {
            try store.save(series, span: .thisEvent)
        } catch {
            print("[STOP] could not save series: \(error)")
            return
        }
        print("series saved (span irrelevant on create). eventIdentifier: \(series.eventIdentifier ?? "<nil>")")

        let windowStart = Calendar.current.startOfDay(for: Date())
        let windowEnd = dateAt(dayOffset: 40, hour: 12)

        // Step 4 — baseline dump of the whole window.
        print("=== STEP 4: BASELINE window dump ===")
        dumpWindow(store, calendar: calendar, label: "baseline",
                   windowStart: windowStart, windowEnd: windowEnd)
        let baselineEvents = probeEvents(store, calendar: calendar,
                                         windowStart: windowStart, windowEnd: windowEnd)
        guard let anyOccurrence = baselineEvents.first else {
            print("[STOP] no occurrences fetched right after creating the series — "
                + "EventKit contradicts its own expansion contract; nothing to measure.")
            return
        }
        let seriesIdentifier = anyOccurrence.eventIdentifier ?? ""
        lookupAndDump(store, identifier: seriesIdentifier,
                      label: "baseline, occurrence identifier")

        // Step 5 — Scenario A: delete ONE occurrence (~today+6, the 5th one)
        // with span .thisEvent. Measures: does the series rule change? Is
        // there ANY trace of the deleted occurrence, or is it simply absent
        // from the expansion? (If it is simply absent, an EXDATE is being
        // applied invisibly — the decisive fact this probe exists for.)
        print("=== STEP 5: SCENARIO A — delete one occurrence (~today+6), span .thisEvent ===")
        if let victim = occurrence(onDay: dateAt(dayOffset: 6, hour: 0), in: baselineEvents) {
            do {
                try store.remove(victim, span: .thisEvent)
                print("removed occurrence starting \(dateFormatter.string(from: victim.startDate))")
            } catch {
                print("[unexpected] removeEvent(.thisEvent) threw: \(error)")
            }
        } else {
            print("[unexpected] no occurrence found on today+6; scenario A skipped")
        }
        dumpWindow(store, calendar: calendar, label: "after scenario A (single delete)",
                   windowStart: windowStart, windowEnd: windowEnd)
        lookupAndDump(store, identifier: seriesIdentifier,
                      label: "after scenario A, baseline occurrence identifier")

        // Step 6 — Scenario B: edit ONE occurrence (~today+12) with span
        // .thisEvent. Measures: does the edited occurrence appear as its own
        // EKEvent? isDetached? occurrenceDate vs startDate? And the decisive
        // question: is its eventIdentifier the same as the unmodified
        // occurrences' identifier?
        print("=== STEP 6: SCENARIO B — edit one occurrence (~today+12), span .thisEvent ===")
        let eventsBeforeB = probeEvents(store, calendar: calendar,
                                        windowStart: windowStart, windowEnd: windowEnd)
        if let target = occurrence(onDay: dateAt(dayOffset: 12, hour: 0), in: eventsBeforeB) {
            do {
                target.title = "E1 Probe Series (edited)"
                try store.save(target, span: .thisEvent)
                print("edited occurrence starting \(dateFormatter.string(from: target.startDate))")
            } catch {
                print("[unexpected] saveEvent(.thisEvent) threw: \(error)")
            }
        } else {
            print("[unexpected] no occurrence found on today+12; scenario B skipped")
        }
        dumpWindow(store, calendar: calendar, label: "after scenario B (single edit)",
                   windowStart: windowStart, windowEnd: windowEnd)
        lookupAndDump(store, identifier: seriesIdentifier,
                      label: "after scenario B, baseline occurrence identifier")

        // Step 7 — Scenario C: delete this-and-all-future (~today+22) with
        // span .futureEvents. Measures: does the series' rule gain an end /
        // truncate (which our stored-rule re-sync detection would catch), or
        // does the change manifest some other way?
        print("=== STEP 7: SCENARIO C — delete this+all future (~today+22), span .futureEvents ===")
        let eventsBeforeC = probeEvents(store, calendar: calendar,
                                        windowStart: windowStart, windowEnd: windowEnd)
        if let victim = occurrence(onDay: dateAt(dayOffset: 22, hour: 0), in: eventsBeforeC) {
            do {
                print("removing occurrence starting \(dateFormatter.string(from: victim.startDate)) with span .futureEvents")
                try store.remove(victim, span: .futureEvents)
                print("removeEvent(.futureEvents) returned without error")
            } catch {
                print("[unexpected] removeEvent(.futureEvents) threw: \(error)")
            }
        } else {
            print("[unexpected] no occurrence found on today+22; scenario C skipped")
        }
        dumpWindow(store, calendar: calendar, label: "after scenario C (this+future delete)",
                   windowStart: windowStart, windowEnd: windowEnd)
        lookupAndDump(store, identifier: seriesIdentifier,
                      label: "after scenario C, baseline occurrence identifier")

        print("=== E1 PROBE COMPLETE ===")
    }
}

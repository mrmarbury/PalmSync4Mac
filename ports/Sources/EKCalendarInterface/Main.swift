import EventKit
import Foundation
import os

var store = EKEventStore()
var outputHandle = FileHandle.standardOutput
let logger = Logger(subsystem: "com.palmsync.EKCalendarInterface", category: "Port")

/// Sends a message with a 4-byte big-endian length prefix followed by UTF-8 data.
/// - Parameters:
///   - message: The string to send.
///   - output: The file handle to write to. Defaults to `outputHandle` (stdout in production).
func sendMessage(_ message: String, to output: FileHandle? = nil) {
    let target = output ?? outputHandle
    guard let data = message.data(using: .utf8) else { return }
    var length = UInt32(data.count).bigEndian
    let lengthData = Data(bytes: &length, count: 4)
    let outputData = lengthData + data
    target.write(outputData)
}

func readMessage(from input: FileHandle = FileHandle.standardInput) -> [String: Any]? {
    // Read the 4-byte length header
    let lengthData = input.readData(ofLength: 4)
    guard lengthData.count == 4 else {
        return nil
    }

    let length = lengthData.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }

    // Read the message data
    let messageData = input.readData(ofLength: Int(length))
    guard messageData.count == length else {
        return nil
    }

    if let messageString = String(data: messageData, encoding: .utf8),
       let data = messageString.data(using: .utf8) {
        // Parse the JSON message
        do {
            if let json = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] {
                return json
            }
        } catch {
            sendMessage("{\"error\": \"invalid_json\", \"details\": \"\(error.localizedDescription)\"}", to: FileHandle.standardError)
        }
    } else {
        sendMessage("{\"error\": \"invalid_encoding\"}", to: FileHandle.standardError)
    }
    return nil
}


// Function to get calendar events
// Days are 0-based meaning:
//  0 -> today
//  1 -> today & tomorrow
//  2 -> today, tomorrow & the day after
//  6 -> next 7 days
// 13 -> next 14 days
// and so on
func getCalendarEvents(days: Int, calendar: String?, requestId: Int?) async {
    // Request full access to events
    do {
        let granted = try await store.requestFullAccessToEvents()
        guard granted else {
            sendMessage("{\"error\": \"access_denied\", \"request_id\": \(requestId ?? -1)}")
            return
        }
    } catch {
        sendMessage(
            "{\"error\": \"\(error.localizedDescription)\", \"request_id\": \(requestId ?? -1)}")
        return
    }

    // Set startDate to today at 00:00
    let startDate = Calendar.current.startOfDay(for: Date())

    // Compute endDate based on the days parameter
    let endDate = Calendar.current.date(byAdding: .day, value: days + 1, to: startDate)!

    // Get the calendar object if specified
    let selectedCalendars = getSelectedCalendars(named: calendar, store: store)

    if calendar != nil, selectedCalendars == nil {
        sendMessage("{\"error\": \"calendar_not_found\", \"request_id\": \(requestId ?? -1)}")
        return
    }

    let predicate = store.predicateForEvents(
        withStart: startDate, end: endDate, calendars: selectedCalendars)
    let events = store.events(matching: predicate)

    let eventList = events.map { event -> [String: Any] in
        return [
            "title": event.title ?? "Event",
            "start_date": ISO8601DateFormatter().string(from: event.startDate),
            "end_date": ISO8601DateFormatter().string(from: event.endDate),
            "calendar_name": event.calendar.title,
            "invitees": event.attendees?.map { $0.url.absoluteString } ?? [],
            "url": event.url?.absoluteString ?? "",
            "location": event.location ?? "",
            "notes": event.notes ?? "",
            "apple_event_id": event.eventIdentifier ?? "",
            "last_modified": ISO8601DateFormatter().string(from: event.lastModifiedDate ?? Date()),
            "alarms_seconds": (event.alarms?.map { alarmOffsetSeconds($0, eventStart: event.startDate) })?.sorted() ?? [],
            // Datebook one-way sync payload (issue #54). The recurrence
            // serialization timezone is the Mac system timezone: macOS
            // EventKit has no per-calendar timezone API at all (verified
            // against the SDK headers, run 01), and EventKit itself returns
            // floating events such as all-day events in the default time
            // zone (EKEvent.h, occurrenceDate discussion). The sync therefore
            // computes every date in the Mac system timezone, which is also
            // the Mac-local write timezone of the time-frame law. There is
            // deliberately NO calendar_timezone payload key: a field that can
            // never carry a value on the only target platform is dead weight
            // (engineer decision, 2026-12-01).
            "is_all_day": event.isAllDay,
            "recurrence_rule": recurrenceRulePayload(for: event, timeZone: TimeZone.current),
            "multi_recurrence_rule": multiRecurrenceRule(for: event),
            "exception_dates": exceptionDatesPayload(for: event),
                // we are not supporting attachments for now
        ]
    }

    let responseDict: [String: Any] = [
        "events": eventList,
        "request_id": requestId ?? -1,
    ]

    if let jsonData = try? JSONSerialization.data(withJSONObject: responseDict, options: []) {
        if let jsonString = String(data: jsonData, encoding: .utf8) {
            sendMessage(jsonString)
        } else {
            sendMessage("{\"error\": \"json_encoding_failed\", \"request_id\": \(requestId ?? -1)}")
        }
    } else {
        sendMessage(
            "{\"error\": \"json_serialization_failed\", \"request_id\": \(requestId ?? -1)}")
    }
}

/// extracts the alarm offset from an event
/// relativeOffset is always set but if absoluteDate is set, then relativeOffset is meaningless
/// so we have to check if absoluteDate is set first
func alarmOffsetSeconds(_ alarm: EKAlarm, eventStart: Date) -> Int {
    if let absDate = alarm.absoluteDate {
        return Int(absDate.timeIntervalSince(eventStart).rounded())
    }
    return Int(alarm.relativeOffset.rounded())
}

// MARK: - Datebook payload extraction (issue #54)
//
// Everything below feeds the Apple -> Palm datebook sync contract
// (docs/contracts/datebook-one-way-parity/laws.md). These functions only
// EXTRACT data in a canonical shape; every classification decision (is this
// rule representable on a Palm? which repeat type does it map to?) lives in
// the Elixir sync worker, never here. The canonical JSON object is the pinned
// interface between the Swift port and the Elixir side, so its exact key set
// is a contract: it must never grow or rename keys on a whim.

/// The exception dates (EXDATEs) of a recurring series.
///
/// Always empty today, and that is a VERIFIED FINDING, not a TODO: macOS
/// EventKit has no public surface for a series' exception dates. The headers
/// contain no exception/EXDATE API at all. The only related public members are
/// EKEvent.isDetached and EKEvent.occurrenceDate, which describe ONE fetched
/// occurrence (is this a detached modification? which series slot did it come
/// from?) — there is no public way to walk from a detached occurrence back to
/// its parent series, so "diff detached occurrences against the series over
/// the fetch window" would be a guess-based heuristic the sync contract does
/// not authorize. Returning [] is the contract-safe behavior: the Palm record
/// simply gets no exception list until a contract AMEND defines how (or
/// whether) exception dates are extracted. See the task-2 result report for
/// the candidate approaches considered.
func exceptionDatesPayload(for event: EKEvent) -> [String] {
    _ = event
    return []
}

/// Formats a date as "YYYY-MM-DD" in the given timezone.
///
/// Used for the recurrence rule's UNTIL value. The contract wanted the date
/// part in the event's calendar timezone, but macOS EventKit cannot provide a
/// calendar timezone (no such accessor exists in the SDK headers; EKCalendar's
/// timeZone is iOS-only), so the caller passes the Mac system timezone —
/// which is also the timezone EventKit itself uses for floating (all-day)
/// events and the timezone all written event times use anyway. A fixed
/// en_US_POSIX locale keeps the formatter from emitting localized digits or
/// calendar systems; DateFormatter instances are cheap enough to build per
/// call (the payload is built once per event, not in a hot loop).
func dateString(_ date: Date, in timeZone: TimeZone) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd"
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    return formatter.string(from: date)
}

/// The two-letter uppercase weekday code the canonical payload uses
/// (RFC 5545 BYDAY naming, which is also what the Elixir mapper consumes).
func dayOfWeekCode(_ weekday: EKWeekday) -> String {
    switch weekday {
    case .monday: return "MO"
    case .tuesday: return "TU"
    case .wednesday: return "WE"
    case .thursday: return "TH"
    case .friday: return "FR"
    case .saturday: return "SA"
    case .sunday: return "SU"
    @unknown default: return ""
    }
}

/// Serializes one EKRecurrenceRule into the pinned canonical payload object.
///
/// The shape is fixed by contract and consumed field-by-field by the Elixir
/// RecurrenceMapper:
///   - "frequency": the four EKRecurrenceFrequency values map to lowercase
///     strings. EventKit guarantees exactly these four (the enum has no other
///     cases), so the switch is exhaustive.
///   - "interval": EventKit guarantees a positive integer (rules cannot be
///     constructed with interval 0 or negative values).
///   - "firstDayOfTheWeek" is deliberately NOT serialized: it only affects
///     weekly expansion order and the Palm device has no concept of it.
///   - Selector lists: EventKit returns nil for selectors not valid for the
///     rule's frequency (e.g. daysOfTheWeek on a daily rule); the payload
///     contract requires [] instead of null, because [] means "selector not
///     used" to the Elixir mapper.
///   - "days_of_the_week": each entry is {"week": <int>, "day": "MO"...}.
///     The week number passes through AS-IS. EventKit's documented range is
///     0 or (+/-)1..53: 0 means "every such weekday" (ordinals are
///     meaningless for that entry), positive values are the nth week, and
///     NEGATIVE values count from the end — for a monthly rule -1 is
///     documented as the LAST week of the month. EventKit documents nothing
///     special about week 5: it stays a literal "fifth", which a month
///     frequently does not have, and the ratified representability law
///     (monthly-by-day may select "first to fourth, or last") makes it the
///     Elixir mapper's job to reject it. The pass-through is intentionally
///     lossless here so that the "last" ordinal (-1) survives to Elixir.
///   - "count"/"until": EventKit's EKRecurrenceEnd is exclusive-or — an end
///     built with a date has endDate set and occurrenceCount 0; an end built
///     with a count has occurrenceCount > 0 and a nil endDate; a rule with no
///     end has a nil recurrenceEnd. All three cases map onto the payload's
///     count/until null pair.
func canonicalRecurrenceRulePayload(for rule: EKRecurrenceRule, timeZone: TimeZone) -> [String: Any] {
    var end: [String: Any] = [
        "count": NSNull(),
        "until": NSNull(),
    ]
    if let endDate = rule.recurrenceEnd?.endDate {
        // Date-based end: until is the date part in the sync timezone
        // (calendar timezone where EventKit offers one, else Mac system).
        end = ["count": NSNull(), "until": dateString(endDate, in: timeZone)]
    } else if let recurrenceEnd = rule.recurrenceEnd, recurrenceEnd.occurrenceCount > 0 {
        // Count-based end: EventKit guarantees the count is positive.
        end = ["count": Int(recurrenceEnd.occurrenceCount), "until": NSNull()]
    }

    return [
        "frequency": frequencyString(rule.frequency),
        "interval": rule.interval,
        "days_of_the_week": (rule.daysOfTheWeek ?? []).map { entry in
            [
                // weekNumber is always populated (0 for plain weekday entries);
                // see the doc comment above for the pass-through semantics.
                "week": entry.weekNumber,
                "day": dayOfWeekCode(entry.dayOfTheWeek),
            ]
        },
        "days_of_the_month": (rule.daysOfTheMonth ?? []).map { $0.intValue },
        "days_of_the_year": (rule.daysOfTheYear ?? []).map { $0.intValue },
        "weeks_of_the_year": (rule.weeksOfTheYear ?? []).map { $0.intValue },
        "months": (rule.monthsOfTheYear ?? []).map { $0.intValue },
        "set_positions": (rule.setPositions ?? []).map { $0.intValue },
        "count": end["count"] ?? NSNull(),
        "until": end["until"] ?? NSNull(),
    ]
}

/// The lowercase frequency string for an EKRecurrenceFrequency. The payload
/// contract pins these four spellings; they feed the representability
/// decision tree in the Elixir RecurrenceMapper.
func frequencyString(_ frequency: EKRecurrenceFrequency) -> String {
    switch frequency {
    case .daily: return "daily"
    case .weekly: return "weekly"
    case .monthly: return "monthly"
    case .yearly: return "yearly"
    @unknown default: return "daily"
    }
}

/// The event's recurrence rule as the canonical payload value: the canonical
/// object, or JSON null when the event does not recur.
///
/// PLATFORM NOTE: macOS EventKit exposes `recurrenceRules` (an array, on
/// EKCalendarItem), not the iOS-style singular `recurrenceRule`. Apple's
/// Calendar UI only ever writes a single rule per event, so the array holds
/// one rule for everything the sync will see in practice. The exotic
/// remainder (multi-RRULE events imported from foreign ICS files) cannot be
/// expressed on the device — a second rule has no Palm representation — and
/// that behavior is DECIDED (engineer, 2026-12-01; amended law, branch 1.2):
/// this function serializes the FIRST rule so the event's real cadence
/// travels with the payload, `multiRecurrenceRule` reports true, and the
/// Elixir RecurrenceMapper then returns :unsupported_recurrence_rule for the
/// event. Nothing is written; the failed join row keeps rec_id 0, the next
/// sync retries, and the failure clears by itself once the user fixes the
/// event to a single rule.
func recurrenceRulePayload(for event: EKEvent, timeZone: TimeZone) -> Any {
    guard let rule = event.recurrenceRules?.first else {
        return NSNull()
    }
    return canonicalRecurrenceRulePayload(for: rule, timeZone: timeZone)
}

/// Whether the event carries more than one recurrence rule (the multi-RRULE
/// case; nil or an empty rule list counts as no rule at all).
///
/// This marker exists because the canonical recurrence_rule object is a
/// single-rule shape: the Elixir RecurrenceMapper needs a reliable signal
/// that a serialized rule is only the FIRST of several, so it can stop the
/// write with :unsupported_recurrence_rule (amended law, branch 1.2 — a
/// second rule has no representation on the device) instead of silently
/// syncing a partial series. See the PLATFORM NOTE on
/// recurrenceRulePayload for the full decided behavior.
func multiRecurrenceRule(for event: EKEvent) -> Bool {
    (event.recurrenceRules?.count ?? 0) > 1
}


func getSelectedCalendars(named calendarName: String?, store: EKEventStore) -> [EKCalendar]? {
    // Fetch all calendars
    let allCalendars = store.calendars(for: .event)

    // If no calendar name is provided, return nil (indicating all calendars)
    guard let calendarName = calendarName else {
        return nil
    }

    // Filter calendars by the specified name
    let selectedCalendars = allCalendars.filter { $0.title == calendarName }

    // Return nil if no matching calendars are found
    return selectedCalendars.isEmpty ? nil : selectedCalendars
}

func processMessage(_ message: [String: Any]) -> String {
    if let command = message["command"] as? String {
        let requestId = message["request_id"] as? Int
        logger.info("Processing command: \(command, privacy: .public), request_id: \(requestId ?? -1)")

        switch command {
        case "get_events":
            let days = message["days"] as? Int ?? 13
            let calendar = message["calendar"] as? String ?? nil
            logger.info("get_events - days: \(days), calendar: \(calendar ?? "nil", privacy: .public)")

            Task {
                await getCalendarEvents(
                    days: days, calendar: calendar, requestId: requestId)
            }
            return ""
        default:
            logger.warning("Unknown command received: \(command, privacy: .public)")
            return "{\"error\": \"unknown_command\", \"request_id\": \(requestId ?? -1)}"
        }
    } else {
        logger.error("Invalid message format - missing 'command' field")
        return "{\"error\": \"invalid_message_format\"}"
    }
}

func startMainLoop() {
    DispatchQueue.global(qos: .userInitiated).async {
        while let message = readMessage() {
            logger.info("Received message: \(message, privacy: .public)")
            let _ = processMessage(message)
        }
        logger.info("stdin closed, exiting")
        Foundation.exit(0)
    }
    RunLoop.main.run()
}

@main
struct EKCalendarInterfaceMain {
    static func main() {
        startMainLoop()
    }
}

import XCTest
@testable import EKCalendarInterface
import EventKit

final class CalendarEventsTests: XCTestCase {

    var mockStore: MockEventStore!
    var savedOutputHandle: FileHandle?

    override func setUp() {
        super.setUp()
        mockStore = MockEventStore()
        store = mockStore
        savedOutputHandle = outputHandle
    }

    override func tearDown() {
        if let saved = savedOutputHandle {
            outputHandle = saved
        }
        store = EKEventStore()
        mockStore = nil
        savedOutputHandle = nil
        super.tearDown()
    }

    // MARK: - Helpers

    func withCapturedOutput(_ block: () async -> Void) async -> String {
        let pipe = Pipe()
        outputHandle = pipe.fileHandleForWriting

        await block()

        pipe.fileHandleForWriting.closeFile()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard data.count >= 4 else { return "" }
        let payload = data.subdata(in: 4..<data.count)
        return String(data: payload, encoding: .utf8) ?? ""
    }

    func withRawCapturedOutput(_ block: () async -> Void) async -> Data {
        let pipe = Pipe()
        outputHandle = pipe.fileHandleForWriting

        await block()

        pipe.fileHandleForWriting.closeFile()
        return pipe.fileHandleForReading.readDataToEndOfFile()
    }

    func captureError(_ block: () -> Void) -> String {
        let tmpFile = NSTemporaryDirectory() + "ektest_stderr_\(UUID().uuidString)"
        let originalStderr = dup(STDERR_FILENO)
        freopen(tmpFile, "w", stderr)

        block()

        fflush(stderr)
        dup2(originalStderr, STDERR_FILENO)
        close(originalStderr)

        let data = FileManager.default.contents(atPath: tmpFile)
        try? FileManager.default.removeItem(atPath: tmpFile)
        guard let data = data, data.count >= 4 else {
            return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
        let payload = data.subdata(in: 4..<data.count)
        return String(data: payload, encoding: .utf8) ?? ""
    }

    func createInputPipe(with json: [String: Any]) -> FileHandle {
        let pipe = Pipe()
        let writeHandle = pipe.fileHandleForWriting
        do {
            let jsonData = try JSONSerialization.data(withJSONObject: json, options: [])
            var length = UInt32(jsonData.count).bigEndian
            let lengthData = Data(bytes: &length, count: 4)
            writeHandle.write(lengthData + jsonData)
        } catch {
            XCTFail("Failed to serialize JSON: \(error)")
        }
        writeHandle.closeFile()
        return pipe.fileHandleForReading
    }

    // MARK: - Existing Tests (Fixed)

    func testAccessDenied() async {
        mockStore.shouldGrantAccess = false
        let output = await withCapturedOutput {
            await getCalendarEvents(days: 0, calendar: nil, requestId: 999)
        }
        XCTAssertTrue(output.contains("\"error\": \"access_denied\""), "got: \(output)")
        XCTAssertTrue(output.contains("\"request_id\": 999"), "got: \(output)")
    }

    func testCalendarNotFound() async {
        mockStore.shouldGrantAccess = true
        let output = await withCapturedOutput {
            await getCalendarEvents(days: 3, calendar: "NonExistent", requestId: 123)
        }
        XCTAssertTrue(output.contains("\"error\": \"calendar_not_found\""), "got: \(output)")
        XCTAssertTrue(output.contains("\"request_id\": 123"), "got: \(output)")
    }

    func testCalendarFoundNoEvents() async {
        mockStore.shouldGrantAccess = true
        let testCalendar = EKCalendar(for: .event, eventStore: mockStore)
        testCalendar.title = "Test Calendar"
        mockStore.mockCalendars = [testCalendar]

        let output = await withCapturedOutput {
            await getCalendarEvents(days: 2, calendar: "Test Calendar", requestId: 789)
        }

        guard let jsonData = output.data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let events = jsonObject["events"] as? [[String: Any]]
        else {
            XCTFail("Unable to parse JSON. Output: \(output)")
            return
        }
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(jsonObject["request_id"] as? Int, 789)
    }

    func testCalendarFoundWithEvents() async {
        mockStore.shouldGrantAccess = true
        let calendar = EKCalendar(for: .event, eventStore: mockStore)
        calendar.title = "Work"
        mockStore.mockCalendars = [calendar]

        let e1 = EKEvent(eventStore: mockStore)
        e1.title = "Meeting"
        e1.startDate = Date()
        e1.endDate = Date().addingTimeInterval(3600)
        e1.calendar = calendar

        let e2 = EKEvent(eventStore: mockStore)
        e2.title = "Code Review"
        e2.startDate = Date().addingTimeInterval(7200)
        e2.endDate = Date().addingTimeInterval(10800)
        e2.calendar = calendar

        mockStore.mockEvents = [e1, e2]

        let output = await withCapturedOutput {
            await getCalendarEvents(days: 7, calendar: "Work", requestId: 555)
        }

        guard let jsonData = output.data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let events = jsonObject["events"] as? [[String: Any]]
        else {
            XCTFail("JSON parsing failed. Output: \(output)")
            return
        }

        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0]["title"] as? String, "Meeting")
        XCTAssertEqual(events[1]["title"] as? String, "Code Review")
        XCTAssertEqual(jsonObject["request_id"] as? Int, 555)
    }

    // MARK: - Alarm Extraction Tests

    func testAlarmExtractionNoAlarms() async {
        mockStore.shouldGrantAccess = true
        let calendar = EKCalendar(for: .event, eventStore: mockStore)
        calendar.title = "Work"
        mockStore.mockCalendars = [calendar]

        let event = EKEvent(eventStore: mockStore)
        event.title = "No Alarm"
        event.startDate = Date()
        event.endDate = Date().addingTimeInterval(3600)
        event.calendar = calendar
        mockStore.mockEvents = [event]

        let output = await withCapturedOutput {
            await getCalendarEvents(days: 7, calendar: "Work", requestId: 1)
        }

        guard let jsonData = output.data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let events = jsonObject["events"] as? [[String: Any]]
        else {
            XCTFail("JSON parsing failed. Output: \(output)")
            return
        }

        XCTAssertEqual(events[0]["alarms_seconds"] as? [Int], [])
    }

    func testAlarmExtractionNegativeOffset() async {
        mockStore.shouldGrantAccess = true
        let calendar = EKCalendar(for: .event, eventStore: mockStore)
        calendar.title = "Work"
        mockStore.mockCalendars = [calendar]

        let event = EKEvent(eventStore: mockStore)
        event.title = "Meeting with alarm"
        event.startDate = Date()
        event.endDate = Date().addingTimeInterval(3600)
        event.calendar = calendar

        let alarm = EKAlarm()
        alarm.relativeOffset = -900
        event.alarms = [alarm]
        mockStore.mockEvents = [event]

        let output = await withCapturedOutput {
            await getCalendarEvents(days: 7, calendar: "Work", requestId: 1)
        }

        guard let jsonData = output.data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let events = jsonObject["events"] as? [[String: Any]]
        else {
            XCTFail("JSON parsing failed. Output: \(output)")
            return
        }

        XCTAssertEqual(events[0]["alarms_seconds"] as? [Int], [-900])
    }

    func testAlarmExtractionPositiveOffset() async {
        mockStore.shouldGrantAccess = true
        let calendar = EKCalendar(for: .event, eventStore: mockStore)
        calendar.title = "Work"
        mockStore.mockCalendars = [calendar]

        let event = EKEvent(eventStore: mockStore)
        event.title = "Follow-up"
        event.startDate = Date()
        event.endDate = Date().addingTimeInterval(3600)
        event.calendar = calendar

        let alarm = EKAlarm()
        alarm.relativeOffset = 600
        event.alarms = [alarm]
        mockStore.mockEvents = [event]

        let output = await withCapturedOutput {
            await getCalendarEvents(days: 7, calendar: "Work", requestId: 1)
        }

        guard let jsonData = output.data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let events = jsonObject["events"] as? [[String: Any]]
        else {
            XCTFail("JSON parsing failed. Output: \(output)")
            return
        }

        XCTAssertEqual(events[0]["alarms_seconds"] as? [Int], [600])
    }

    func testAlarmExtractionMultipleAlarmsSorted() async {
        mockStore.shouldGrantAccess = true
        let calendar = EKCalendar(for: .event, eventStore: mockStore)
        calendar.title = "Work"
        mockStore.mockCalendars = [calendar]

        let event = EKEvent(eventStore: mockStore)
        event.title = "Multiple alarms"
        event.startDate = Date()
        event.endDate = Date().addingTimeInterval(3600)
        event.calendar = calendar

        let alarm1 = EKAlarm()
        alarm1.relativeOffset = 600
        let alarm2 = EKAlarm()
        alarm2.relativeOffset = -900
        let alarm3 = EKAlarm()
        alarm3.relativeOffset = -1800
        event.alarms = [alarm1, alarm2, alarm3]
        mockStore.mockEvents = [event]

        let output = await withCapturedOutput {
            await getCalendarEvents(days: 7, calendar: "Work", requestId: 1)
        }

        guard let jsonData = output.data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let events = jsonObject["events"] as? [[String: Any]]
        else {
            XCTFail("JSON parsing failed. Output: \(output)")
            return
        }

        XCTAssertEqual(events[0]["alarms_seconds"] as? [Int], [-1800, -900, 600])
    }

    func testAlarmExtractionAbsoluteDate() async {
        mockStore.shouldGrantAccess = true
        let calendar = EKCalendar(for: .event, eventStore: mockStore)
        calendar.title = "Work"
        mockStore.mockCalendars = [calendar]

        let startDate = Date()
        let event = EKEvent(eventStore: mockStore)
        event.title = "Absolute alarm"
        event.startDate = startDate
        event.endDate = startDate.addingTimeInterval(3600)
        event.calendar = calendar

        let alarm = EKAlarm()
        alarm.absoluteDate = startDate.addingTimeInterval(-3600)
        event.alarms = [alarm]
        mockStore.mockEvents = [event]

        let output = await withCapturedOutput {
            await getCalendarEvents(days: 7, calendar: "Work", requestId: 1)
        }

        guard let jsonData = output.data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let events = jsonObject["events"] as? [[String: Any]]
        else {
            XCTFail("JSON parsing failed. Output: \(output)")
            return
        }

        let alarmSeconds = events[0]["alarms_seconds"] as? [Int] ?? []
        XCTAssertEqual(alarmSeconds.count, 1)
        XCTAssertEqual(alarmSeconds[0], -3600)
    }

    // MARK: - alarmOffsetSeconds Unit Tests

    func testAlarmOffsetSecondsNegativeRelativeOffset() {
        let alarm = EKAlarm()
        alarm.relativeOffset = -900
        let result = alarmOffsetSeconds(alarm, eventStart: Date())
        XCTAssertEqual(result, -900)
    }

    func testAlarmOffsetSecondsPositiveRelativeOffset() {
        let alarm = EKAlarm()
        alarm.relativeOffset = 600
        let result = alarmOffsetSeconds(alarm, eventStart: Date())
        XCTAssertEqual(result, 600)
    }

    func testAlarmOffsetSecondsZeroRelativeOffset() {
        let alarm = EKAlarm()
        alarm.relativeOffset = 0
        let result = alarmOffsetSeconds(alarm, eventStart: Date())
        XCTAssertEqual(result, 0)
    }

    func testAlarmOffsetSecondsAbsoluteDateBeforeStart() {
        // Fixed whole-second date: Date() carries a sub-second fraction, and
        // EKAlarm.absoluteDate round-trips through EventKit at whole-second
        // precision — with a live Date() the expected offset lands ±0.5s away
        // from the rounding boundary and the test flakes ~50% of runs.
        let start = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let alarm = EKAlarm()
        alarm.absoluteDate = start.addingTimeInterval(-3600)
        let result = alarmOffsetSeconds(alarm, eventStart: start)
        XCTAssertEqual(result, -3600)
    }

    func testAlarmOffsetSecondsAbsoluteDateAfterStart() {
        let start = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let alarm = EKAlarm()
        alarm.absoluteDate = start.addingTimeInterval(1800)
        let result = alarmOffsetSeconds(alarm, eventStart: start)
        XCTAssertEqual(result, 1800)
    }

    func testAlarmOffsetSecondsAbsoluteDateTakesPrecedenceOverRelativeOffset() {
        let start = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let alarm = EKAlarm()
        alarm.relativeOffset = -900
        alarm.absoluteDate = start.addingTimeInterval(-7200)
        let result = alarmOffsetSeconds(alarm, eventStart: start)
        XCTAssertEqual(result, -7200)
    }

    // MARK: - getSelectedCalendars Tests

    func testGetSelectedCalendarsAllCalendars() {
        let result = getSelectedCalendars(named: nil, store: mockStore)
        XCTAssertNil(result)
    }

    func testGetSelectedCalendarsByName() {
        let testCalendar = EKCalendar(for: .event, eventStore: mockStore)
        testCalendar.title = "Work"
        mockStore.mockCalendars = [testCalendar]

        let result = getSelectedCalendars(named: "Work", store: mockStore)
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.count, 1)
        XCTAssertEqual(result?.first?.title, "Work")
    }

    func testGetSelectedCalendarsNotFound() {
        let testCalendar = EKCalendar(for: .event, eventStore: mockStore)
        testCalendar.title = "Work"
        mockStore.mockCalendars = [testCalendar]

        let result = getSelectedCalendars(named: "Personal", store: mockStore)
        XCTAssertNil(result)
    }

    // MARK: - sendMessage Tests

    func testSendMessageLengthPrefix() async {
        let testJSON = "{\"status\": \"ok\"}"
        let outputData = await withRawCapturedOutput {
            sendMessage(testJSON)
        }

        guard outputData.count >= 4 else {
            XCTFail("Output too short for length prefix")
            return
        }

        let lengthPrefix = outputData.prefix(4).withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
        let payload = outputData.subdata(in: 4..<outputData.count)
        let payloadString = String(data: payload, encoding: .utf8)

        XCTAssertEqual(Int(lengthPrefix), payload.count)
        XCTAssertEqual(payloadString, testJSON)
    }

    // MARK: - readMessage Tests

    func testReadMessageValidJSON() {
        let inputHandle = createInputPipe(with: ["command": "test", "request_id": 1])
        let result = readMessage(from: inputHandle)
        XCTAssertNotNil(result)
        XCTAssertEqual(result?["command"] as? String, "test")
        XCTAssertEqual(result?["request_id"] as? Int, 1)
    }

    func testReadMessageInvalidLength() {
        let pipe = Pipe()
        let writeHandle = pipe.fileHandleForWriting
        writeHandle.write(Data([0x00, 0x01]))
        writeHandle.closeFile()
        let result = readMessage(from: pipe.fileHandleForReading)
        XCTAssertNil(result)
    }

    func testReadMessageInvalidJSON() {
        let pipe = Pipe()
        let writeHandle = pipe.fileHandleForWriting
        let invalidJSON = "not valid json!"
        let bodyData = invalidJSON.data(using: .utf8)!
        var length = UInt32(bodyData.count).bigEndian
        let lengthData = Data(bytes: &length, count: 4)
        writeHandle.write(lengthData + bodyData)
        writeHandle.closeFile()

        let readHandle = pipe.fileHandleForReading
        let errorOutput = captureError {
            let result = readMessage(from: readHandle)
            XCTAssertNil(result)
        }
        XCTAssertTrue(errorOutput.contains("invalid_json"), "got: \(errorOutput)")
    }

    func testReadMessageTruncatedBody() {
        let pipe = Pipe()
        let writeHandle = pipe.fileHandleForWriting
        var length = UInt32(100).bigEndian
        let lengthData = Data(bytes: &length, count: 4)
        let shortBody = Data(repeating: 0x41, count: 10)
        writeHandle.write(lengthData + shortBody)
        writeHandle.closeFile()
        let result = readMessage(from: pipe.fileHandleForReading)
        XCTAssertNil(result)
    }

    // MARK: - Command Dispatch Tests

    func testUnknownCommand() {
        let response = processMessage(["command": "fly_to_moon", "request_id": 42])
        XCTAssertTrue(response.contains("unknown_command"))
        XCTAssertTrue(response.contains("\"request_id\": 42"))
    }

    func testInvalidMessageFormat() {
        let response = processMessage(["not_command": true])
        XCTAssertTrue(response.contains("invalid_message_format"))
    }

    // MARK: - Datebook Payload Contract Tests (#54)
    //
    // The per-event JSON object must carry, next to the existing keys, exactly:
    //   is_all_day (bool), recurrence_rule (null or canonical object),
    //   multi_recurrence_rule (bool), exception_dates ([YYYY-MM-DD]).
    // calendar_timezone was REMOVED by engineer decision (2026-12-01, run 02):
    // macOS EventKit has no calendar-timezone surface, so the field could
    // never carry a value on the only target platform.
    // These tests assert the payload end-to-end through getCalendarEvents.

    /// Runs getCalendarEvents over a single fixture event and returns the
    /// per-event payload dict. Fails the test if the response is not parseable.
    func payloadForFirstEvent(_ event: EKEvent, calendar: EKCalendar? = nil) async -> [String: Any]? {
        mockStore.shouldGrantAccess = true
        let cal = calendar ?? {
            let c = EKCalendar(for: .event, eventStore: mockStore)
            c.title = "Work"
            mockStore.mockCalendars = [c]
            return c
        }()
        event.calendar = cal
        mockStore.mockEvents = [event]

        let output = await withCapturedOutput {
            await getCalendarEvents(days: 7, calendar: "Work", requestId: 1)
        }

        guard let jsonData = output.data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let events = jsonObject["events"] as? [[String: Any]]
        else {
            XCTFail("JSON parsing failed. Output: \(output)")
            return nil
        }
        guard events.count == 1 else {
            XCTFail("Expected exactly 1 event, got \(events.count)")
            return nil
        }
        return events[0]
    }

    /// Runs getCalendarEvents over the given events and returns one payload
    /// dictionary per event, in fetch order. Used by tests that pin
    /// cross-occurrence payload shape (e.g. the unmodified-occurrence shape,
    /// where two simulated occurrences must serialize against each other).
    func payloadsForEvents(_ events: [EKEvent]) async -> [[String: Any]] {
        mockStore.shouldGrantAccess = true
        let cal = EKCalendar(for: .event, eventStore: mockStore)
        cal.title = "Work"
        mockStore.mockCalendars = [cal]
        for event in events {
            event.calendar = cal
        }
        mockStore.mockEvents = events

        let output = await withCapturedOutput {
            await getCalendarEvents(days: 7, calendar: "Work", requestId: 1)
        }

        guard let jsonData = output.data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let list = jsonObject["events"] as? [[String: Any]]
        else {
            XCTFail("JSON parsing failed. Output: \(output)")
            return []
        }
        XCTAssertEqual(list.count, events.count,
                       "expected \(events.count) event(s), got \(list.count)")
        return list
    }

    func makeTimedEvent() -> EKEvent {
        let event = EKEvent(eventStore: mockStore)
        event.title = "Timed"
        event.startDate = Date(timeIntervalSinceReferenceDate: 700_000_000)
        event.endDate = event.startDate.addingTimeInterval(3600)
        return event
    }

    func testPayloadCarriesIsAllDayFalseForTimedEvent() async {
        let payload = await payloadForFirstEvent(makeTimedEvent())
        XCTAssertEqual(payload?["is_all_day"] as? Bool, false)
    }

    func testPayloadCarriesIsAllDayTrueForAllDayEvent() async {
        let event = makeTimedEvent()
        event.isAllDay = true
        let payload = await payloadForFirstEvent(event)
        XCTAssertEqual(payload?["is_all_day"] as? Bool, true)
    }

    func testPayloadRecurrenceRuleNullWhenNoRule() async {
        let payload = await payloadForFirstEvent(makeTimedEvent())
        // No recurrence rule on the fixture: the key must exist and be JSON null.
        XCTAssertTrue(payload?.keys.contains("recurrence_rule") == true,
                      "recurrence_rule key missing from payload")
        XCTAssertTrue(payload?["recurrence_rule"] is NSNull,
                      "expected null, got: \(payload?["recurrence_rule"] ?? "nil")")
    }

    func testPayloadExceptionDatesEmptyArray() async {
        let payload = await payloadForFirstEvent(makeTimedEvent())
        let exceptions = payload?["exception_dates"] as? [Any]
        XCTAssertTrue(exceptions != nil, "exception_dates key missing from payload")
        XCTAssertTrue(exceptions?.isEmpty == true,
                      "expected empty array, got: \(exceptions.map { "\($0)" } ?? "nil")")
    }

    func testPayloadCalendarTimezoneKeyRemoved() async {
        // Engineer decision 2026-12-01 (run-02): the calendar_timezone key is
        // gone from the payload entirely. macOS EventKit has no per-calendar
        // timezone API (verified against the SDK headers in run 01), so the
        // field could never carry a value on the only target platform. The
        // sync computes all date logic in the Mac system timezone instead.
        let payload = await payloadForFirstEvent(makeTimedEvent())
        XCTAssertTrue(payload != nil, "payload missing entirely")
        XCTAssertTrue(payload?.keys.contains("calendar_timezone") == false,
                      "calendar_timezone must not appear in the payload, got keys: \(payload?.keys.joined(separator: ", ") ?? "")")
    }

    func testPayloadMultiRecurrenceRuleMarkerTrueForTwoRules() async {
        let event = makeTimedEvent()
        // An exotic multi-RRULE event (only importable from foreign ICS
        // files — Apple's UI writes one rule): the marker must be true so the
        // Elixir RecurrenceMapper classifies the event
        // :unsupported_recurrence_rule (amended law, branch 1.2), and one
        // rule must still serialize as recurrence_rule so the event's real
        // cadence travels with the payload.
        //
        // The test deliberately does NOT assert WHICH of the two rules
        // serializes as the payload's single rule. EKEvent.recurrenceRules
        // preserves neither array order nor object identity through
        // set/read-back (verified with a standalone scratch binary against
        // the installed SDK — a [daily, weekly] array set on an event reads
        // back with the weekly rule first, as fresh copies; see the fix-m
        // run-01 result file,
        // .agents/results/result-mobile-fix-m-01-20261201-201728.md). The
        // port's contract is only: the FIRST rule as the platform returns
        // it serializes. So this test asserts membership instead: whichever
        // rule serialized must be one of the two rules that were set,
        // recognizable by its own field values. Production never consumes
        // this rule anyway — the multi_recurrence_rule marker makes the
        // Elixir side refuse the event before any rule is interpreted.
        let dailyRule = EKRecurrenceRule(recurrenceWith: .daily, interval: 1,
                                         end: EKRecurrenceEnd(occurrenceCount: 5))
        let weeklyRule = EKRecurrenceRule(recurrenceWith: .weekly, interval: 1,
                                          daysOfTheWeek: [EKRecurrenceDayOfWeek(dayOfTheWeek: .monday, weekNumber: 0)],
                                          daysOfTheMonth: nil, monthsOfTheYear: nil,
                                          weeksOfTheYear: nil, daysOfTheYear: nil,
                                          setPositions: nil, end: nil)
        event.recurrenceRules = [dailyRule, weeklyRule]

        let payload = await payloadForFirstEvent(event)
        XCTAssertEqual(payload?["multi_recurrence_rule"] as? Bool, true)
        let rule = payload?["recurrence_rule"] as? [String: Any]
        XCTAssertNotNil(rule, "one rule must still serialize, got: \(payload?["recurrence_rule"] ?? "nil")")

        // Membership: the serialized rule must carry the field values of
        // the set rule matching its frequency — the platform cannot
        // smuggle in a rule that was not set.
        let frequency = rule?["frequency"] as? String
        XCTAssertTrue(frequency == "daily" || frequency == "weekly",
                      "serialized rule is neither of the two set rules: \(String(describing: rule))")
        XCTAssertEqual(rule?["interval"] as? Int, 1,
                       "both set rules carry interval 1, so the serialized rule must too")
        if frequency == "daily" {
            XCTAssertEqual(rule?["count"] as? Int, 5,
                           "the daily rule was set to end after 5 occurrences")
        } else if frequency == "weekly" {
            let dows = rule?["days_of_the_week"] as? [[String: Any]]
            XCTAssertEqual(dows?.count, 1,
                           "the weekly rule was set with one BYDAY entry")
            XCTAssertEqual(dows?.first?["day"] as? String, "MO",
                           "the weekly rule was set with a plain Monday entry")
            XCTAssertTrue(rule?["count"] is NSNull,
                          "the weekly rule was set never-ending")
        }
    }

    func testPayloadMultiRecurrenceRuleMarkerFalseForSingleRule() async {
        let event = makeTimedEvent()
        event.recurrenceRules = [EKRecurrenceRule(recurrenceWith: .weekly, interval: 1,
                                                 end: EKRecurrenceEnd(occurrenceCount: 3))]
        let payload = await payloadForFirstEvent(event)
        XCTAssertEqual(payload?["multi_recurrence_rule"] as? Bool, false)
    }

    func testPayloadMultiRecurrenceRuleMarkerFalseForNoRule() async {
        let payload = await payloadForFirstEvent(makeTimedEvent())
        XCTAssertEqual(payload?["multi_recurrence_rule"] as? Bool, false)
    }

    func testPayloadWeeklyRuleCanonicalObject() async {
        let event = makeTimedEvent()
        // Weekly, every 2nd week, on Monday and Friday (plain BYDAY, no ordinals),
        // never ends.
        event.recurrenceRules = [EKRecurrenceRule(
            recurrenceWith: .weekly, interval: 2,
            daysOfTheWeek: [EKRecurrenceDayOfWeek(dayOfTheWeek: .monday, weekNumber: 0),
                            EKRecurrenceDayOfWeek(dayOfTheWeek: .friday, weekNumber: 0)],
            daysOfTheMonth: nil, monthsOfTheYear: nil, weeksOfTheYear: nil,
            daysOfTheYear: nil, setPositions: nil, end: nil)]

        let payload = await payloadForFirstEvent(event)
        let rule = payload?["recurrence_rule"] as? [String: Any]
        XCTAssertNotNil(rule, "expected canonical object, got: \(payload?["recurrence_rule"] ?? "nil")")

        XCTAssertEqual(rule?["frequency"] as? String, "weekly")
        XCTAssertEqual(rule?["interval"] as? Int, 2)
        let dows = rule?["days_of_the_week"] as? [[String: Any]]
        XCTAssertEqual(dows?.count, 2)
        XCTAssertEqual(dows?[0]["day"] as? String, "MO")
        XCTAssertEqual(dows?[0]["week"] as? Int, 0)
        XCTAssertEqual(dows?[1]["day"] as? String, "FR")
        XCTAssertEqual(dows?[1]["week"] as? Int, 0)
        // Empty selectors must serialize as [] (never null, never absent).
        for key in ["days_of_the_month", "days_of_the_year", "weeks_of_the_year",
                    "months", "set_positions"] {
            let selector = rule?[key] as? [Any]
            XCTAssertTrue(selector != nil, "\(key) key missing from canonical object")
            XCTAssertTrue(selector?.isEmpty == true,
                          "\(key) must be [], got: \(selector.map { "\($0)" } ?? "nil")")
        }
        // Never-ending rule: count and until are both null.
        XCTAssertTrue(rule?["count"] is NSNull)
        XCTAssertTrue(rule?["until"] is NSNull)
    }

    func testPayloadDailyRuleWithCountEnd() async {
        let event = makeTimedEvent()
        // Daily, every day, ends after 10 occurrences.
        event.recurrenceRules = [EKRecurrenceRule(
            recurrenceWith: .daily, interval: 1,
            end: EKRecurrenceEnd(occurrenceCount: 10))]

        let payload = await payloadForFirstEvent(event)
        let rule = payload?["recurrence_rule"] as? [String: Any]
        XCTAssertNotNil(rule)
        XCTAssertEqual(rule?["frequency"] as? String, "daily")
        XCTAssertEqual(rule?["interval"] as? Int, 1)
        XCTAssertTrue((rule?["days_of_the_week"] as? [[String: Any]])?.isEmpty == true,
                      "days_of_the_week must be [] for a daily rule")
        XCTAssertEqual(rule?["count"] as? Int, 10)
        XCTAssertTrue(rule?["until"] is NSNull)
    }

    func testPayloadYearlyRuleWithDateEnd() async {
        let event = makeTimedEvent()
        // Yearly, every July, ends on a fixed date. The date part must be
        // formatted YYYY-MM-DD in the Mac system timezone (macOS EventKit
        // exposes no calendar timezone — see testPayloadCalendarTimezoneEmptyOnMacOS).
        var components = DateComponents()
        components.year = 2027
        components.month = 7
        components.day = 15
        components.hour = 12
        let end = Calendar.current.date(from: components)!
        event.recurrenceRules = [EKRecurrenceRule(
            recurrenceWith: .yearly, interval: 1,
            daysOfTheWeek: nil, daysOfTheMonth: nil, monthsOfTheYear: [7],
            weeksOfTheYear: nil, daysOfTheYear: nil, setPositions: nil,
            end: EKRecurrenceEnd(end: end))]

        let payload = await payloadForFirstEvent(event)
        let rule = payload?["recurrence_rule"] as? [String: Any]
        XCTAssertNotNil(rule)
        XCTAssertEqual(rule?["frequency"] as? String, "yearly")
        XCTAssertEqual(rule?["months"] as? [Int], [7])
        XCTAssertEqual(rule?["until"] as? String, "2027-07-15")
        XCTAssertTrue(rule?["count"] is NSNull)
    }

    // MARK: - Datebook Payload Unit Tests (#54)
    //
    // Field-by-field tests of the extracted canonical serialization functions.
    // These construct EKRecurrenceRule fixtures directly (publicly
    // constructible) so the mapping is proven per field, independent of the
    // EventStore plumbing.

    func testFrequencyStringMapping() {
        XCTAssertEqual(frequencyString(.daily), "daily")
        XCTAssertEqual(frequencyString(.weekly), "weekly")
        XCTAssertEqual(frequencyString(.monthly), "monthly")
        XCTAssertEqual(frequencyString(.yearly), "yearly")
    }

    func testDayOfWeekCodeMapping() {
        XCTAssertEqual(dayOfWeekCode(.monday), "MO")
        XCTAssertEqual(dayOfWeekCode(.tuesday), "TU")
        XCTAssertEqual(dayOfWeekCode(.wednesday), "WE")
        XCTAssertEqual(dayOfWeekCode(.thursday), "TH")
        XCTAssertEqual(dayOfWeekCode(.friday), "FR")
        XCTAssertEqual(dayOfWeekCode(.saturday), "SA")
        XCTAssertEqual(dayOfWeekCode(.sunday), "SU")
    }

    func testExceptionDatesPayloadAlwaysEmpty() {
        // Verified finding: no public EXDATE surface on macOS EventKit.
        // The payload ships [] (contract-safe) until an AMEND defines
        // exception-date extraction; see the function's doc comment.
        let event = makeTimedEvent()
        XCTAssertEqual(exceptionDatesPayload(for: event), [])
    }

    func testMultiRecurrenceRuleMarkerFunction() {
        // No rule at all (nil list) and one rule both count as "single";
        // only a list holding more than one rule marks the event.
        let noRules = makeTimedEvent()
        XCTAssertFalse(multiRecurrenceRule(for: noRules))

        let emptyRules = makeTimedEvent()
        emptyRules.recurrenceRules = []
        XCTAssertFalse(multiRecurrenceRule(for: emptyRules))

        let singleRule = makeTimedEvent()
        singleRule.recurrenceRules = [EKRecurrenceRule(recurrenceWith: .daily, interval: 1,
                                                       end: EKRecurrenceEnd(occurrenceCount: 2))]
        XCTAssertFalse(multiRecurrenceRule(for: singleRule))

        let twoRules = makeTimedEvent()
        twoRules.recurrenceRules = [
            EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: nil),
            EKRecurrenceRule(recurrenceWith: .weekly, interval: 1, end: nil),
        ]
        XCTAssertTrue(multiRecurrenceRule(for: twoRules))
    }

    func testDateStringFormatsInGivenTimeZone() {
        // 2026-12-01 23:30 UTC is still 2026-12-01 in New York but already
        // 2026-12-02 in Tokyo — pins the date-part-in-timezone behavior.
        var components = DateComponents()
        components.year = 2026
        components.month = 12
        components.day = 1
        components.hour = 23
        components.minute = 30
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(identifier: "UTC")!
        let date = utcCalendar.date(from: components)!
        XCTAssertEqual(dateString(date, in: TimeZone(identifier: "America/New_York")!), "2026-12-01")
        XCTAssertEqual(dateString(date, in: TimeZone(identifier: "Asia/Tokyo")!), "2026-12-02")
    }

    func testRecurrenceRulePayloadNullWhenEventHasNoRule() {
        let event = makeTimedEvent()
        XCTAssertTrue(recurrenceRulePayload(for: event, timeZone: .current) is NSNull)
    }

    func testCanonicalDailyRuleIntervalAndCountEnd() {
        let rule = EKRecurrenceRule(recurrenceWith: .daily, interval: 1,
                                    end: EKRecurrenceEnd(occurrenceCount: 10))
        let payload = canonicalRecurrenceRulePayload(for: rule, timeZone: .current)
        XCTAssertEqual(payload["frequency"] as? String, "daily")
        XCTAssertEqual(payload["interval"] as? Int, 1)
        // Daily rules cannot carry weekday selectors; EventKit returns nil,
        // which must serialize as [].
        XCTAssertTrue((payload["days_of_the_week"] as? [[String: Any]])?.isEmpty == true)
        XCTAssertTrue((payload["days_of_the_month"] as? [Int])?.isEmpty == true)
        XCTAssertEqual(payload["count"] as? Int, 10)
        XCTAssertTrue(payload["until"] is NSNull)
    }

    func testCanonicalWeeklyRuleIntervalGreaterThanOne() {
        let rule = EKRecurrenceRule(
            recurrenceWith: .weekly, interval: 3,
            daysOfTheWeek: [EKRecurrenceDayOfWeek(dayOfTheWeek: .wednesday, weekNumber: 0)],
            daysOfTheMonth: nil, monthsOfTheYear: nil, weeksOfTheYear: nil,
            daysOfTheYear: nil, setPositions: nil, end: nil)
        let payload = canonicalRecurrenceRulePayload(for: rule, timeZone: .current)
        XCTAssertEqual(payload["frequency"] as? String, "weekly")
        XCTAssertEqual(payload["interval"] as? Int, 3)
        let dows = payload["days_of_the_week"] as? [[String: Any]]
        XCTAssertEqual(dows?.count, 1)
        XCTAssertEqual(dows?[0]["day"] as? String, "WE")
        XCTAssertEqual(dows?[0]["week"] as? Int, 0)
        // Never ends: count and until both null.
        XCTAssertTrue(payload["count"] is NSNull)
        XCTAssertTrue(payload["until"] is NSNull)
    }

    func testCanonicalMonthlyByDateRule() {
        let rule = EKRecurrenceRule(
            recurrenceWith: .monthly, interval: 1,
            daysOfTheWeek: nil,
            daysOfTheMonth: [1, -1], monthsOfTheYear: nil, weeksOfTheYear: nil,
            daysOfTheYear: nil, setPositions: nil, end: nil)
        let payload = canonicalRecurrenceRulePayload(for: rule, timeZone: .current)
        XCTAssertEqual(payload["frequency"] as? String, "monthly")
        // Negative month days (count from the month's end) must survive as-is:
        // the Elixir mapper needs them to classify representability.
        XCTAssertEqual(payload["days_of_the_month"] as? [Int], [1, -1])
        XCTAssertTrue((payload["days_of_the_week"] as? [[String: Any]])?.isEmpty == true)
    }

    func testCanonicalMonthlyByDayOrdinalWeekdays() {
        // Ordinal BYDAY entries: third Tuesday (week 3) and last Friday
        // (EventKit documents -1 in a monthly rule as the last week of the
        // month). Both pass through untouched so Elixir can accept the
        // law-approved ordinals (first-fourth or last) and reject the rest.
        let rule = EKRecurrenceRule(
            recurrenceWith: .monthly, interval: 1,
            daysOfTheWeek: [EKRecurrenceDayOfWeek(dayOfTheWeek: .tuesday, weekNumber: 3),
                            EKRecurrenceDayOfWeek(dayOfTheWeek: .friday, weekNumber: -1)],
            daysOfTheMonth: nil, monthsOfTheYear: nil, weeksOfTheYear: nil,
            daysOfTheYear: nil, setPositions: nil, end: nil)
        let payload = canonicalRecurrenceRulePayload(for: rule, timeZone: .current)
        let dows = payload["days_of_the_week"] as? [[String: Any]]
        XCTAssertEqual(dows?.count, 2)
        XCTAssertEqual(dows?[0]["day"] as? String, "TU")
        XCTAssertEqual(dows?[0]["week"] as? Int, 3)
        XCTAssertEqual(dows?[1]["day"] as? String, "FR")
        XCTAssertEqual(dows?[1]["week"] as? Int, -1)
    }

    func testCanonicalYearlyRuleWithSetPositionsAndDateEnd() {
        var components = DateComponents()
        components.year = 2027
        components.month = 7
        components.day = 15
        components.hour = 12
        let end = Calendar(identifier: .gregorian).date(from: components)!
        let rule = EKRecurrenceRule(
            recurrenceWith: .yearly, interval: 2,
            daysOfTheWeek: [EKRecurrenceDayOfWeek(dayOfTheWeek: .thursday, weekNumber: 0)],
            daysOfTheMonth: nil, monthsOfTheYear: [7], weeksOfTheYear: [28],
            daysOfTheYear: [196], setPositions: [-1],
            end: EKRecurrenceEnd(end: end))
        let payload = canonicalRecurrenceRulePayload(for: rule, timeZone: .current)
        XCTAssertEqual(payload["frequency"] as? String, "yearly")
        XCTAssertEqual(payload["interval"] as? Int, 2)
        XCTAssertEqual(payload["months"] as? [Int], [7])
        XCTAssertEqual(payload["weeks_of_the_year"] as? [Int], [28])
        XCTAssertEqual(payload["days_of_the_year"] as? [Int], [196])
        XCTAssertEqual(payload["set_positions"] as? [Int], [-1])
        // Date end: until carries the date part in the given timezone,
        // count stays null.
        XCTAssertEqual(payload["until"] as? String, "2027-07-15")
        XCTAssertTrue(payload["count"] is NSNull)
    }

    func testCanonicalRuleUntilDatePartInSyncTimezone() {
        // UNTIL date part is taken in the sync timezone. 2027-07-15 23:30 UTC
        // renders as 2027-07-15 in New York and 2027-07-16 in Tokyo.
        var components = DateComponents()
        components.year = 2027
        components.month = 7
        components.day = 15
        components.hour = 23
        components.minute = 30
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(identifier: "UTC")!
        let end = utcCalendar.date(from: components)!
        let rule = EKRecurrenceRule(recurrenceWith: .daily, interval: 1,
                                    end: EKRecurrenceEnd(end: end))
        let newYork = canonicalRecurrenceRulePayload(for: rule, timeZone: TimeZone(identifier: "America/New_York")!)
        XCTAssertEqual(newYork["until"] as? String, "2027-07-15")
        let tokyo = canonicalRecurrenceRulePayload(for: rule, timeZone: TimeZone(identifier: "Asia/Tokyo")!)
        XCTAssertEqual(tokyo["until"] as? String, "2027-07-16")
    }

    func testRecurrenceRulePayloadSerializesFirstRule() {
        // macOS exposes recurrenceRules (an array); the payload contract has
        // a single rule slot. A one-rule event (everything Apple's UI creates)
        // serializes that rule.
        let event = makeTimedEvent()
        event.recurrenceRules = [EKRecurrenceRule(recurrenceWith: .daily, interval: 1,
                                                  end: EKRecurrenceEnd(occurrenceCount: 3))]
        let payload = recurrenceRulePayload(for: event, timeZone: .current)
        let rule = payload as? [String: Any]
        XCTAssertNotNil(rule)
        XCTAssertEqual(rule?["frequency"] as? String, "daily")
        XCTAssertEqual(rule?["count"] as? Int, 3)
    }

    func testCanonicalRecurrenceRuleObjectKeySetIsExactlyTheContractShape() {
        // The Elixir side compares the whole serialized rule object with
        // is_distinct_from in its stored-rule upsert condition. Any key that
        // enters the canonical object outside this pinned set — whether
        // from a future edit here or from an SDK change surfacing a new
        // rule field someone wires in — changes the comparison result for
        // every synced event without any test at the value level noticing.
        // Set equality over the literal contract key set is what catches
        // that: an unexpected EXTRA key makes the sets unequal and fails
        // this test, as does a missing or renamed key. Both a never-ending
        // rule (count/until null paths) and a count-ended rule must produce
        // the identical shape.
        //
        // The rules are serialized directly as EKRecurrenceRule objects,
        // NOT read back through an EKEvent: the recurrenceRules setter does
        // not guarantee array order or object identity on read-back
        // (scratch-verified: a [daily, weekly] array set on an event read
        // back with the weekly rule first, as fresh copies), and any test
        // that reaches through the event would then depend on that
        // unspecified ordering. The canonical serializer takes the rule
        // object itself, so the shape is pinned at the rule level.
        let neverEnding = EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: nil)
        let countEnded = EKRecurrenceRule(
            recurrenceWith: .weekly, interval: 2,
            daysOfTheWeek: [EKRecurrenceDayOfWeek(dayOfTheWeek: .monday, weekNumber: 0)],
            daysOfTheMonth: nil, monthsOfTheYear: nil, weeksOfTheYear: nil,
            daysOfTheYear: nil, setPositions: nil,
            end: EKRecurrenceEnd(occurrenceCount: 3))

        let contractKeys: Set<String> = [
            "frequency", "interval", "days_of_the_week", "days_of_the_month",
            "days_of_the_year", "weeks_of_the_year", "months", "set_positions",
            "count", "until",
        ]

        for rule in [neverEnding, countEnded] {
            let payload = canonicalRecurrenceRulePayload(for: rule, timeZone: TimeZone.current)
            guard let object = payload as? [String: Any] else {
                XCTFail("canonical rule payload is not an object: \(payload)")
                continue
            }
            XCTAssertEqual(Set(object.keys), contractKeys,
                           "key drift in canonical rule object for frequency \(String(describing: object["frequency"])) — extra or missing keys break the Elixir stored-rule is_distinct_from upsert comparison")
        }

        // The nested days_of_the_week entries feed the same comparison and
        // are pinned to their literal shape as well.
        let weeklyPayload = canonicalRecurrenceRulePayload(for: countEnded,
                                                           timeZone: TimeZone.current) as! [String: Any]
        let entries = weeklyPayload["days_of_the_week"] as? [[String: Any]]
        XCTAssertEqual(entries?.count, 1)
        if let entry = entries?.first {
            XCTAssertEqual(Set(entry.keys), ["week", "day"],
                           "day-entry key drift: \(entry)")
        } else {
            XCTFail("days_of_the_week did not serialize an entry")
        }
    }

    // MARK: - Series-Exception Payload Tests (E1 AMEND, #54)
    //
    // The amended "Series exceptions on the Apple side" law derives
    // exception dates on the Elixir side from three signals the payload
    // carries: the VERBATIM identifier (an edited occurrence's identifier is
    // "<series-id>/RID=<number>"; the law strips the suffix and requires the
    // prefix to match a fetched event), is_detached, and occurrence_date
    // (the originally scheduled slot of a detached occurrence). These tests
    // pin all three end-to-end through getCalendarEvents.

    func testPayloadDetachedOccurrenceCarriesVerbatimRidIdentifierAndExceptionFields() async {
        // Reproduce the exact detached shape the E1 probe observed on
        // macOS 26.6.2 (local source): an edited occurrence of the probe
        // series fetched with identifier
        // "033259E0-...:42BB230B-.../RID=818931600" — the RID being the
        // original slot (2026-12-14 10:00 +0100) as seconds since the
        // 2001-01-01 epoch — isDetached true, and occurrenceDate equal to
        // the originally scheduled date. apple_event_id must carry the
        // identifier UNCHANGED: the port never strips or normalizes the
        // RID suffix, because the suffix matching (with its
        // prefix-must-match guard) is the law's job on the Elixir side.
        let event = makeMockDetachedEvent(
            store: mockStore,
            identifier: "033259E0-F8CB-4A0F-BAB2-5D8485394565:42BB230B-B293-450F-98E9-B684DAC52BFD/RID=818931600",
            isDetached: true,
            occurrenceDate: Date(timeIntervalSinceReferenceDate: 700_000_000))
        event.title = "E1 Probe Series (edited)"
        event.startDate = Date(timeIntervalSinceReferenceDate: 700_000_000)
        event.endDate = event.startDate.addingTimeInterval(3600)

        let payload = await payloadForFirstEvent(event)

        XCTAssertEqual(
            payload?["apple_event_id"] as? String,
            "033259E0-F8CB-4A0F-BAB2-5D8485394565:42BB230B-B293-450F-98E9-B684DAC52BFD/RID=818931600",
            "identifier must pass through verbatim, no RID stripping in the port")
        XCTAssertEqual(payload?["is_detached"] as? Bool, true)
        XCTAssertEqual(payload?["occurrence_date"] as? String,
                       ISO8601DateFormatter().string(from: Date(timeIntervalSinceReferenceDate: 700_000_000)))
    }

    func testPayloadIsDetachedFalseForPlainEvent() async {
        // Header guarantee (EKEvent.h isDetached): an event that is not a
        // repeating occurrence reports false — a plain non-recurring event
        // must serialize is_detached false.
        let payload = await payloadForFirstEvent(makeTimedEvent())
        XCTAssertEqual(payload?["is_detached"] as? Bool, false)
    }

    func testPayloadOccurrenceDateNullWhenAbsent() async {
        // occurrenceDate is null_unspecified in the headers ("only set if the
        // event is part of a recurring series... nil for new events until
        // you set startDate"). When absent, the payload carries JSON null —
        // the same nil convention recurrence_rule uses.
        let event = makeMockDetachedEvent(
            store: mockStore,
            identifier: nil,
            isDetached: false,
            occurrenceDate: nil)
        event.title = "No occurrence date"
        event.startDate = Date(timeIntervalSinceReferenceDate: 700_000_000)
        event.endDate = event.startDate.addingTimeInterval(3600)
        // occurrenceDate deliberately absent (nil above).

        let payload = await payloadForFirstEvent(event)
        XCTAssertTrue(payload?.keys.contains("occurrence_date") == true,
                      "occurrence_date key missing from payload")
        XCTAssertTrue(payload?["occurrence_date"] is NSNull,
                      "expected null, got: \(payload?["occurrence_date"] ?? "nil")")
    }

    func testPayloadUnmodifiedOccurrencesShareIdentifierAndCarryRuleAndOccurrenceDate() async {
        // The E1 probe (result-mobile-probe-e1-01) measured that UNMODIFIED
        // occurrences of one series fetch as separate EKEvent objects that
        // all share the ONE series eventIdentifier (39 occurrences, 1
        // distinct identifier) and that each unmodified occurrence reports
        // isDetached false. EKEvent.h states occurrenceDate equals the
        // start date for occurrences unmodified from the series. This test
        // simulates two occurrences of one series and pins the payload
        // shape the Elixir exception-date derivation must be able to rely
        // on for the NOT-detached case: identical apple_event_id across
        // occurrences (the bare series identifier — no /RID= suffix),
        // is_detached false, occurrence_date serialized for each occurrence
        // (equal to its own start_date, so the exception-date derivation
        // sees the slot), and the recurrence rule present on both.
        let seriesId = "033259E0-F8CB-4A0F-BAB2-5D8485394565:42BB230B-B293-450F-98E9-B684DAC52BFD"
        let firstSlot = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let secondSlot = firstSlot.addingTimeInterval(86400)

        let first = makeMockDetachedEvent(store: mockStore, identifier: seriesId,
                                          isDetached: false, occurrenceDate: firstSlot)
        first.title = "E1 Probe Series"
        first.startDate = firstSlot
        first.endDate = firstSlot.addingTimeInterval(3600)
        first.recurrenceRules = [EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: nil)]

        let second = makeMockDetachedEvent(store: mockStore, identifier: seriesId,
                                            isDetached: false, occurrenceDate: secondSlot)
        second.title = "E1 Probe Series"
        second.startDate = secondSlot
        second.endDate = secondSlot.addingTimeInterval(3600)
        second.recurrenceRules = [EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: nil)]

        let payloads = await payloadsForEvents([first, second])
        guard payloads.count == 2 else { return }

        XCTAssertEqual(payloads[0]["apple_event_id"] as? String, seriesId)
        XCTAssertEqual(payloads[1]["apple_event_id"] as? String, seriesId)
        XCTAssertFalse((payloads[0]["apple_event_id"] as? String)?.contains("/RID=") ?? true)
        XCTAssertFalse((payloads[1]["apple_event_id"] as? String)?.contains("/RID=") ?? true)

        XCTAssertEqual(payloads[0]["is_detached"] as? Bool, false)
        XCTAssertEqual(payloads[1]["is_detached"] as? Bool, false)

        XCTAssertEqual(payloads[0]["occurrence_date"] as? String,
                       ISO8601DateFormatter().string(from: firstSlot))
        XCTAssertEqual(payloads[1]["occurrence_date"] as? String,
                       ISO8601DateFormatter().string(from: secondSlot))

        let rule1 = payloads[0]["recurrence_rule"] as? [String: Any]
        let rule2 = payloads[1]["recurrence_rule"] as? [String: Any]
        XCTAssertNotNil(rule1, "unmodified occurrence must carry the series rule")
        XCTAssertNotNil(rule2, "unmodified occurrence must carry the series rule")
        XCTAssertEqual(rule1?["frequency"] as? String, "daily")
        XCTAssertEqual(rule2?["frequency"] as? String, "daily")
    }

    func testPayloadAppleEventIdEmptyStringWhenIdentifierNil() async {
        // apple_event_id serializes as "" when EventKit reports no
        // identifier (EKEvent.eventIdentifier is null_unspecified in
        // EKEvent.h, so a nil return is representable). The
        // makeMockDetachedEvent factory reproduces that case; the payload
        // must keep the long-standing ""-not-null convention, which the
        // Elixir side treats as "no upstream identifier to link against".
        let event = makeMockDetachedEvent(store: mockStore, identifier: nil,
                                          isDetached: false, occurrenceDate: nil)
        event.title = "No identifier"
        event.startDate = Date(timeIntervalSinceReferenceDate: 700_000_000)
        event.endDate = event.startDate.addingTimeInterval(3600)

        let payload = await payloadForFirstEvent(event)
        XCTAssertEqual(payload?["apple_event_id"] as? String, "",
                       "nil identifier must serialize as the empty string, not null")
    }
}

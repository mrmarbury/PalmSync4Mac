import EventKit
import ObjectiveC

class MockEventStore: EKEventStore {
    var shouldGrantAccess: Bool = false
    var mockCalendars: [EKCalendar] = []
    var mockEvents: [EKEvent] = []

    override func requestFullAccessToEvents() async throws -> Bool {
        return shouldGrantAccess
    }

    override func calendars(for entityType: EKEntityType) -> [EKCalendar] {
        return mockCalendars
    }

    override func predicateForEvents(
        withStart startDate: Date, end endDate: Date, calendars: [EKCalendar]?
    ) -> NSPredicate {
        return NSPredicate(value: true)
    }

    override func events(matching predicate: NSPredicate) -> [EKEvent] {
        return mockEvents
    }
}

/// Builds an EKEvent whose read-only series-exception fields report the given
/// values: `eventIdentifier` (verbatim, e.g. the observed detached-occurrence
/// encoding "<series-id>/RID=<seconds since 2001-01-01>"), `isDetached`, and
/// `occurrenceDate`.
///
/// Why this is a runtime construct instead of a simple Swift subclass:
/// EKEvent's only usable initializer is the imported class-factory
/// convenience initializer `+[EKEvent eventWithEventStore:]` (EKEvent.h:43,
/// "Creates a new autoreleased event object" — imported into Swift as
/// `init(eventStore:)`). Swift subclasses neither inherit nor can call
/// superclass convenience initializers, and EKEvent's designated `-[EKEvent
/// init]` deliberately throws NSInvalidArgumentException ("You must use
/// [EKEvent eventWithEventStore:] to create an event"). EKEvent instances
/// are also not KVC-compliant for these keys (setValue:forKey: throws
/// NSUnknownKeyException). The remaining sound technique is the OCMock one:
/// allocate a per-instance dynamic subclass of the real EKEvent runtime
/// class, install getter overrides backed by associated objects, and swap
/// the instance's class pointer (safe: the subclass adds no ivars). The
/// blocks MUST be explicitly `@convention(block)` — a plain Swift closure
/// converted to a block at the imp_implementationWithBlock call site gets a
/// mismatched invoke signature and the trampoline segfaults on call
/// (verified both ways with scratch binaries before this helper was
/// written).
///
/// This exists for the series-exception payload tests (E1 AMEND, #54). The
/// E1 probe (.agents/results/result-mobile-probe-e1-01-20261201-201728.md,
/// macOS 26.6.2, local source) observed that an EDITED occurrence of a
/// recurring series fetches as its own EKEvent with isDetached true,
/// occurrenceDate = the originally scheduled date, and an identifier of the
/// form "<series-identifier>/RID=<seconds since 2001-01-01 of the original
/// slot>" — the shape the amended "Series exceptions on the Apple side" law
/// (docs/contracts/datebook-one-way-parity/laws.md) has the Elixir side
/// derive exception dates from. These tests reproduce that exact shape.
private enum MockDetachedEventKeys {
    static var eventIdentifier: UInt8 = 0
    static var isDetached: UInt8 = 0
    static var occurrenceDate: UInt8 = 0
}

func makeMockDetachedEvent(
    store: EKEventStore,
    identifier: String?,
    isDetached: Bool,
    occurrenceDate: Date?
) -> EKEvent {
    let event = EKEvent(eventStore: store)
    let className = "EKEventMock_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
    let cls = objc_allocateClassPair(object_getClass(event), className, 0)!

    let identifierBlock: @convention(block) (AnyObject) -> NSString? = { slf in
        objc_getAssociatedObject(slf, &MockDetachedEventKeys.eventIdentifier) as? NSString
    }
    class_addMethod(cls, Selector(("eventIdentifier")),
                    imp_implementationWithBlock(identifierBlock), "@@:")

    let isDetachedBlock: @convention(block) (AnyObject) -> Bool = { slf in
        (objc_getAssociatedObject(slf, &MockDetachedEventKeys.isDetached) as? NSNumber)?.boolValue ?? false
    }
    class_addMethod(cls, Selector(("isDetached")),
                    imp_implementationWithBlock(isDetachedBlock), "B@:")

    let occurrenceDateBlock: @convention(block) (AnyObject) -> NSDate? = { slf in
        objc_getAssociatedObject(slf, &MockDetachedEventKeys.occurrenceDate) as? NSDate
    }
    class_addMethod(cls, Selector(("occurrenceDate")),
                    imp_implementationWithBlock(occurrenceDateBlock), "@@:")

    objc_registerClassPair(cls)
    object_setClass(event, cls)

    objc_setAssociatedObject(event, &MockDetachedEventKeys.eventIdentifier,
                             identifier as NSString?, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    objc_setAssociatedObject(event, &MockDetachedEventKeys.isDetached,
                             NSNumber(value: isDetached), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    objc_setAssociatedObject(event, &MockDetachedEventKeys.occurrenceDate,
                             occurrenceDate as NSDate?, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    return event
}

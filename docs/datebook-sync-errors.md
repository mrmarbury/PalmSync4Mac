# Datebook Sync — Error and Warning Catalog

Every named error atom and warning flag the Apple → Palm datebook sync can
return, written for the person whose calendar event triggered it: what the
sync did, why it happened, and how to fix the appointment in Apple Calendar
so it syncs. The sync itself never writes partial or approximate data —
when an event cannot be held on the device without distortion, it is skipped
with one of the errors below and retried on the next sync until the event
is fixed.

Errors stop the write: nothing reaches the device for that event. Warnings
do not stop the write: the event syncs, with one detail adjusted, and the
warning tells you which detail.

This file grows with the sync: every task that introduces a new atom or
warning flag documents it here in the same commit.

---

## Errors

### `:unsupported_recurrence_rule`

**What happened:** The event was skipped. Nothing was written to the Palm,
the failed entry is recorded, and the next sync retries — so the event syncs
by itself as soon as its repeat rule is fixed.

**Why it appears:** The event repeats in a way the Palm Date Book cannot
express without distorting it. The Date Book supports exactly these repeat
shapes:

- every N **days**
- every N **weeks**, on any selection of weekdays (Mon/Wed/Fri style)
- every N **months**, on one ordinal weekday ("the second Tuesday", "the
  last Friday") — first through fourth, or last
- every N **months**, on one day of the month ("the 15th")
- every N **years**, on a single fixed date

An Apple event is refused when its repeat rule falls outside that set.
Typical causes:

- **"every hour" / "every minute"** — the Date Book has no sub-daily repeat.
- **A rule with an interval above 255** (every 300 weeks, say) — the repeat
  frequency field is a single byte.
- **Complex weekday selections**: a weekly rule with an ordinal ("the first
  Monday of every week"), a monthly rule selecting more than one weekday
  ("2nd and 4th Tuesday"), or day-of-year/week-of-year selectors.
- **A monthly rule with several days** ("the 1st and the 15th"), or with
  both weekday and day-of-month conditions.
- **A yearly rule that does not simply repeat one fixed date** — for
  example "the third Monday of May", several months, or a day other than
  the event's own.
- **More than one repeat rule on a single event.** Apple Calendar's own UI
  never creates these, but events imported from foreign calendar files can
  carry them; the device has no way to hold a second rule.
- **A malformed repeat description**, usually from an imported calendar
  file: a repeat count of zero, both a count and an end date at once, an
  end date that is not a date, or a weekday code the sync does not
  recognize.

**How to fix it:** Open the event in Apple Calendar, open the repeat
customization, and re-create the rule in one of the five supported shapes
above. For an event that came from an imported calendar file, the fastest
fix is usually to delete the imported rule and re-enter it through Apple's
UI — that guarantees a single, well-formed rule.

---

## Warnings

### `:count_clamped`

**What happened:** The event synced, but its repeat ends on the device at
**December 31, 2031** — earlier than the full series on your Mac.

**Why it appears:** The repeat rule ends after a number of occurrences, and
the Nth occurrence lands after December 31, 2031. The Palm stores dates as
a year-from-1904 counter that runs out at the end of 2031, so the sync cuts
the series at the last date the device can hold.

**How to fix it:** Nothing is wrong with your event. If you want the event
to end earlier and match the device exactly, set the rule's end date in
Apple Calendar to a date before the end of 2031. Otherwise, accept that the
device shows the series through 2031.

### `:repeat_end_clamped`

**What happened:** The event synced, but its repeat end on the device sits
on a range boundary — **January 1, 1904** or **December 31, 2031** — instead
of the exact date the rule asked for.

**Why it appears:** The repeat rule ends on a specific date, and that date
lies outside the Palm's date range (1904 through 2031). End dates beyond
2031 usually come from imported calendar files or from "never"-flavored
dates; end dates before 1904 can only come from imported files.

**How to fix it:** If the rule's end date matters to you, open the event in
Apple Calendar and set the repeat end to a date inside 1904–2031 — the sync
then writes the exact date. An end date beyond 2031 is harmless if you
accept the series being cut at the device's last day.

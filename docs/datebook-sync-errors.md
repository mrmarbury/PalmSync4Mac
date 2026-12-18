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

Every per-event error and warning below travels with the **full calendar
event record** attached — errors as `{:error, reason, event}`, warnings as
their flag plus the event — so a future reporting UI can show and repair
the appointment without fetching it again. The one exception is the
device-level `:calendar_db_unavailable`, which names no single event and
keeps its bare reason shape.

---

## Errors

### `:date_out_of_device_range`

**What happened:** The event was skipped. Nothing was written to the Palm,
the failed entry is recorded, and the next sync retries — the event syncs
as soon as its dates fit the device.

**Why it appears:** The Palm stores a date as a small counter that only
covers **1904 through 2031**. The event's start — or the end of the span
the sync would have to write for it — falls outside that window. Events
starting in 2032 or later, or a multi-day event whose last day lands
after the end of 2031, are the typical cases; events before 1904 can only
come from imported calendar files.

**How to fix it:** Open the event in Apple Calendar and move it inside the
1904–2031 window, or delete it if it is not meant to sync. A long-running
series that simply runs past 2031 is better expressed with a repeat rule
than with far-future single events — repeat ends are clamped to the
device's last day (see `:count_clamped` / `:repeat_end_clamped` below)
instead of failing.

### `:day_frame_unavailable`

**What happened:** The event was skipped. Nothing was written to the Palm,
the failed entry is recorded, and the next sync retries automatically.

**Why it appears:** The event is an all-day event. All-day records are
written as timed records from the device's own "Day Start" and "Day End"
hours, and the sync could not read those hours from the Date Book
preferences of the connected device — the preference read failed or the
device reported none. The sync refuses to guess a frame, because a guessed
one would place every all-day record at wrong hours with no way to spot
the distortion afterwards. Timed events are not affected.

**How to fix it:** On the Palm, open the Date Book (or Calendar)
application once — this creates the preferences the sync reads — set the
Day Start and Day End hours, and sync again. If it persists, the device's
preference storage may be damaged; a re-onboarding usually restores it.

### `:calendar_db_unavailable`

**What happened:** The sync stopped for this device. Nothing was written
this round; every pending event got a failed sync record, and the next sync
retries all of them automatically once the database is available. The sync
deliberately does NOT fall back to the old Date Book database on this
device.

**Why it appears:** This Palm runs Palm OS 5.2 or newer, which keeps its
calendar in the Calendar database (CalendarDB-PDat) — and that database
did not open. The Calendar application on these devices creates its
database **lazily on first launch**: a device that has never had its
Calendar app opened genuinely has no database for the sync to write into.

**How to fix it:** This one is an operator action rather than an event
fix: start the Calendar application once on the device, then sync again.
If the error persists after the app has been opened, the device's calendar
database may be damaged — a device reset/restore path is the last resort.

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
- **A monthly rule that repeats day 29, 30 or 31 of the month** ("the
  31st"), or **a yearly rule on February 29**. The Palm does not skip
  the months that lack the day — it clamps to the month's last day — so
  the device would show repeat occurrences on days the Apple series
  does not have (for example a "31st of every month" series shows up on
  the 30th, and on February's last day). The sync refuses the rule
  rather than writing phantom occurrences. Day 1 through 28, and any
  non-February-29 yearly date, sync normally. Support that mirrors the
  Apple behavior exactly is planned as a follow-up ticket (#55).
- **More than one repeat rule on a single event.** Apple Calendar's own UI
  never creates these, but events imported from foreign calendar files can
  carry them; the device has no way to hold a second rule.
- **A malformed repeat description**, usually from an imported calendar
  file: a repeat count of zero, both a count and an end date at once, an
  end date that is not a date, or a weekday code the sync does not
  recognize.

**How to fix it:** Open the event in Apple Calendar, open the repeat
customization, and re-create the rule in one of the five supported shapes
above — for a monthly day-29/30/31 rule, move the event to a day the Palm
can repeat cleanly (the 1st through the 28th, or a "first Monday"-style
weekday rule); for a yearly February 29 event, move it to a fixed date the
Palm can replay every year, or accept that it will not sync. For an event
that came from an imported calendar file, the fastest fix is usually to
delete the imported rule and re-enter it through Apple's UI — that
guarantees a single, well-formed rule.

---

## Warnings

### `:unfiled_fallback`

**What happened:** The event synced, but it landed in the device's
**Unfiled** category instead of a category matching its Apple calendar.

**Why it appears:** The Palm reserves exactly 16 category slots per
calendar database, and every one of them was already taken — the sync had
no free slot to create a category for the event's Apple calendar. Writing
the record under Unfiled keeps it on the device; this warning is what
makes the fallback visible.

**How to fix it:** Free a device category slot: delete or rename a
category you no longer need (in the Palm's calendar application, or
during a sync through this app's category handling). The next sync then
creates a category for the Apple calendar, and the event's category
corrects on its next edit. Until a slot is freed, further events from the
same calendar also land in Unfiled with this same warning.

### `:lossy_substitution`

**What happened:** The event synced, but some characters in its text could
not be shown on the device: every character that has no form in the
device's Latin-1 (ISO-8859-1) character set was replaced with a `?`.

**Why it appears:** The Palm's text encoding covers Western European
languages only. Characters outside that set — Cyrillic, CJK (Chinese,
Japanese, Korean), emoji, and various symbols — have no byte the device
can display. The sync substitutes rather than skips: a mangled but visible
event beats a missing one, and this warning is what makes the distortion
findable.

**How to fix it:** If the substituted characters matter to you, reword the
event's title or note in Apple Calendar to use characters your device can
display (plain Latin letters, common Western accents). Otherwise, accept
the `?` placeholders on the device — the full text always remains intact
in Apple Calendar.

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

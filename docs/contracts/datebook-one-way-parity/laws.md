# Datebook One-Way Sync (Apple → Palm) — Laws

How to read this file:

- Bulleted rules are global laws. All global laws must be true together.
- Numbered rules are one decision tree. Exactly one numbered branch must be
  true for each Apple calendar event.
- "The device" is the connected Palm. "A push candidate" is a calendar event
  that the sync worker selected for a write. "Day Start" and "Day End" are
  the day start and day end hours from the Date Book preferences of the
  device.
- The alarm laws are NOT in this file. They live in
  docs/contracts/ek-alarms-to-palm/. The username and user_id laws live in
  docs/contracts/palm-identity-onboarding/laws.md. This file does not
  restate them.
- Status: RATIFIED (gate chain: DRAFT → RATIFY → BUILD → VERIFY). Signed by
  the engineer, 2026-12-01. No law may change without the AMEND gate: a
  separate commit that lands before the code it governs.

## Global laws

### Direction and scope

- Events flow from Apple Calendar to the device. The device is never the
  source of an event. (The reverse direction is a different contract.)
- The device must not get a record for an Apple calendar event that the
  device cannot hold without distortion. When a law below stops a write, the
  system must say so with a named error. The system must not write partial
  or approximate data as if it were the original event.
- Every named error atom and every warning flag the sync can return must be
  documented in the user-facing error catalog
  (docs/datebook-sync-errors.md): the atom, the reason it appears, and how
  the user can fix their macOS appointment. The catalog entry lands with the
  task that introduces the atom. (Engineer direction, 2026-12-01. Enforced:
  the catalog file, extended by every task that adds an atom. Failure
  shape: an error the UI can show but the user cannot understand or fix.)
- Every per-event named error and every warning flag the sync returns must
  carry the full calendar event record (the stored CalendarEvent) instead
  of a bare headline/date pair, so a future UI can show and repair
  everything about a failed or warned event without a re-fetch. The error
  shape is {:error, reason, event}; a warning carries its flag and the
  event. Worker-level errors that name no single event
  (:calendar_db_unavailable) keep their existing shape. (Engineer decision,
  2026-12-02, recorded with the BUILD plan: collectables carry the full
  event from birth. Failure shape: a UI that must re-fetch an event to
  explain why it failed.)

### Time frame

- The system writes every event time in the Mac's local timezone. The device
  must run the same timezone as the Mac. When the device timezone differs,
  the device shows wrong wall-clock times. The engineer accepts this gap:
  wrong dates are shown until the timezone is set on the device. The system
  does not detect or correct the difference. (GAP — see gaps: the device
  timezone is not readable over the current NIF surface. Engineer direction,
  review session 2026-12-01: accept, no code change.)

### Sync window

- By default, the system must not push an event whose end date is in the
  past. For a push candidate that carries a recurrence rule, the
  candidate's end date under this law is the rule's repeat end: the
  UNTIL date, the computed COUNT end, or 2031-12-31 when the rule has no
  end. For every other candidate, the end date is the event's own end
  date. (Engineer decision, VERIFY ruling 2026-12-18: the stored end
  instant of a series row comes from one fetched occurrence; without this
  clause the window excludes a synced series permanently once that
  instant passes, and occurrence deletes and series edits never
  re-write the device record. Enforced: AppointmentWorker
  apply_sync_window via the recurrence mapper's repeat-end function.
  Failure shape: a synced recurring series that stops receiving device
  re-writes while its rule can still produce occurrences inside the
  device horizon.) When the sync runs with sync_expired set to true, the
  system pushes
  all events regardless of date. The documentation of sync_expired must
  state that it is a dangerous flag, for testing and for edge cases only:
  a full push can fill the memory of the device, because the window exists
  to keep the number of device records small. (Engineer direction, review
  session 2026-12-01. Enforced: the sync configuration documentation and
  the future UI copy. Failure shape: an operator runs a full push on a
  full device without a warning.) An event outside the window is not an
  error. An event outside the window gets no join row. (Enforced:
  AppointmentWorker list_unsynced_for_device + sync config.
  Failure shape: none — exclusion is normal behavior.)

### Deletion

- The system must never push an event that carries the deleted flag.
  (Enforced: the unsynced query. Failure shape: a deleted event that reaches
  the write path is a contract violation, caught by test.)
- For a deleted event with a join row and rec_id other than 0, the system
  must delete the device record. When the delete succeeds, the system must
  remove the join row. When the device answers "record not found", the
  system must treat the answer as success and remove the join row, and the
  system must log a warning. When the delete fails for another reason, the
  system must keep the join row, and the next sync retries the delete.
  (Enforced: AppointmentWorker deletion pass + the new delete_record NIF.
  Failure shape: a deleted Apple event with a surviving device record after
  a successful sync is a contract violation. VERIFY ruling 2026-12-18:
  the not-found answer stays log-only — it is a success outcome; no UI
  collectable exists for it, because a signal without a corrective
  action produces noise.)
- The deletion of a whole series must delete the one device record that
  holds the series. The deletion of one occurrence must add the occurrence
  date to the exception list and re-write the record in place under its
  rec_id. (Enforced: delete path and exception update path. Failure shape:
  leftover occurrences on the device are a contract violation.)

### Series exceptions on the Apple side

- The system must derive the exception dates of a recurring series from the
  events the fetch returns, fresh on every sync. The derived set replaces
  the stored set each sync; the system must never accumulate exception
  dates across syncs. A wrong entry from one sync — a transient fetch gap,
  an expansion mismatch — must disappear on the next sync that sees the
  occurrence. (Probe evidence, 2026-12-02: macOS EventKit carries no
  exception or EXDATE surface; the only observable signals are the
  detached-event identifier and the absence of a predicted occurrence.)
- Edited occurrence: macOS fetches an edited occurrence of a series as its
  own event with isDetached set and an identifier of the form
  <series-identifier>/RID=<number>. The system must link it to its series by
  stripping the "/RID=..." suffix, and must accept the stripped match only
  when the prefix is the identifier of an event the same fetch returned —
  the system must never guess a link. The detached event's occurrenceDate
  is the originally scheduled date; the system must add that date to the
  exception dates of the series. The detached event itself syncs as its own
  record: the edit shows at its new time, the series no longer shows the
  original slot. (Probe-verified, macOS 26.6.2, local source. The /RID=
  suffix is an observed encoding, not a documented Apple contract — the
  prefix-must-match guard is the containment.)
- Deleted occurrence: macOS leaves no trace of a single-occurrence delete —
  the series rule is unchanged and the date is simply absent from the fetch.
  The system must detect it by expansion: expand the stored recurrence rule
  of the series across the fetch window; every predicted occurrence date
  the fetch does not return is an exception date. The diff applies only
  inside the fetch window: a predicted occurrence outside the window is
  never claimed deleted.
- A detached event whose identifier prefix matches no fetched event is not
  an exception source; it syncs as a standalone record and the system must
  log a warning naming it. (Logger warning only — no new UI collectable.)

### Device database and version split

- The system must hold one rule for the database choice: devices with
  Palm OS 5.2 and newer (rom_version >= 0x05020000) use CalendarDB-PDat and
  the CalendarDB write path. Older devices use DatebookDB and the DateBook
  v1 write path.
- When CalendarDB-PDat does not open on a device with Palm OS 5.2 or newer,
  the sync must stop for this worker with the error
  :calendar_db_unavailable. The system must not fall back to DatebookDB. The
  error message must tell the operator to start the Calendar application
  once on the device and sync again. (Enforced: AppointmentWorker
  write_records. Failure shape: pending events get failed join rows and are
  retried next sync.)

### Categories

- Every written record must carry the category that matches the name of the
  Apple calendar of its event.
- The system must read the device category list once per sync. The system
  must match the calendar name byte for byte after cutting it to 15
  characters. When no category holds the name and a free slot exists, the
  system must create the category with that name. When no slot is free, the
  system must write category 0 ("Unfiled"), must log a warning, and must
  return a collectable warning with the :unfiled_fallback flag and the
  full calendar event (collectable payload law, UI collection).
  (Engineer decision, VERIFY ruling 2026-12-18: a UI will exist; the
  user must see that an event landed in Unfiled and why. Failure shape:
  an event in Unfiled with no user-visible cause.)
  (Layout verified from the pilot-link CategoryAppInfo source in
  docs/references/: 16 slots of 15 characters plus null, unique IDs per
  slot, rename flags. Slot 0 is "Unfiled".)
- The system must write categories on every Palm OS version. (The stock Date
  Book application on old devices hides them. Third-party calendar
  applications use them.)
- Two Apple calendars that cut to the same 15 characters share one Palm
  category. (GAP — see gaps.)

### Location

- On devices with Palm OS 5.2 and newer, the system must write the location
  to the native location field of CalendarDB-PDat.
- On older devices, the system must append the location to the note as a new
  line with the form "Location: <value>". The location must never disappear
  without a trace on any device.
- The note is built in this order: the event note, then the URL line, then
  the location line (pre-5.2 only). The note is cut at 4000 characters.

### Data that never propagates

- The system must not propagate availability/busy status. The device has no
  concept for it. (Documented limitation, engineer decision.)
- The system must not propagate attendees. (Known limitation, kept from the
  gap analysis.)

### Encoding and byte limits

- Every string written to the device must be encoded ISO-8859-1. The system
  must not write UTF-8 bytes. When a string cannot be encoded in full — a
  character has no ISO-8859-1 form — the system must not skip the event
  and must not write UTF-8: it must write the string with "?" in place of
  every character that does not convert, and the sync result must carry a
  collectable warning with the :lossy_substitution flag and the full
  calendar event (collectable payload law, UI collection). (Engineer decision R5,
  ratification session 2026-12-01: a mangled but visible event is worth
  more than a missing one, and the flag makes the distortion findable.
  The current fallback — writing the unconverted string — is a contract
  violation and is removed by this contract.)
- The system must cut the description at 255 bytes. (Verified: the Date
  Book application's record layer checks the description against
  maxDescLen = tableMaxTextItemSize = 255 bytes, excluding the terminating
  null, and treats a longer string as a fatal database integrity error —
  the application crashes when it opens the day that holds such a record.
  Sources: DateDB.c ApptPack ErrFatalDisplayIf; Palm OS SDK Table.h. The
  wire format and pilot-link impose no limit — the device application
  does, with a crash.) When the system cuts a description, the system must
  log a warning. (Engineer decision R1, re-revised 2026-12-01: the
  intermediate "no cap" revision was withdrawn when research for the
  engineer review found the device application's fatal check.)
- The note must stay under 4096 bytes. (Same fatal check, DateDB.c
  ApptPack: maxNoteLen = noteViewMaxLength = 4096, UIResources.h. The
  existing 4000-character cut keeps every note inside the limit.)
- The device stores a date as one 2-byte word: 7 bits hold the year,
  counted from 1904; 4 bits hold the month; 5 bits hold the day. The
  device can hold dates from 1904 through 2031. The system must not write
  a date outside this range. (Verified from the pilot-link pack and
  unpack code in docs/references/. Begin, repeat end and exceptions use
  this word. This is the "device date range" of the COUNT law below.)
- The device stores the repeat frequency as one byte. The system must not
  write a repeat frequency above 255. An Apple rule with an interval above
  255 is unrepresentable. (Enforced: the recurrence mapper. Failure shape:
  :unsupported_recurrence_rule.)

### Day frame for all-day events

- The begin of an all-day record must be the Day Start hour of the device,
  at minute 00. The end must be the Day End hour of the device, at minute
  00. The system must read Day Start and Day End once per sync from the
  Date Book preferences of the device.
- The saved preferences of the Date Book live under the creator 'date'
  (sysFileCDatebook) with pref ID 0x00. The structure is
  DatebookPreferenceType; the read accepts any preference version from
  1 through 4 and refuses a higher version exactly as the device
  application refuses it. dayStartHour and dayEndHour are the first
  fields in every version from 1 through 4. (Verified from the Date Book
  application source in docs/references/: the structure appends fields
  per version and never moves a leading field; the application reads any
  version of at most 4 and uses the stored day frame, treating only a
  higher version as not found. Engineer decision, VERIFY ruling
  2026-12-18: version 1-3 records occur on pre-3.5 hardware, the
  population the DateBook v1 write path serves. The 'DB' / WPdaCreator
  variant in that source is the Fossil WristPDA special case. It does
  not apply to Palm handhelds.)
  The Garnet Calendar application on Palm OS 5.2+ may hold its day frame
  under its own creator. The system reads 'date' / 0x00 first. A hardware
  probe on a Palm OS 5.2+ device during VERIFY confirms the slot; the
  constants live in one call site.
- When the pref read fails or returns no preference, every all-day push
  candidate must stop with the error :day_frame_unavailable. The payload
  must carry the full calendar event (collectable payload law, UI
  collection). The system must
  not write an all-day record with a guessed day frame. Timed events are
  not affected. The error is logged and returned. The join row keeps
  rec_id 0, and the next sync retries. (Engineer decision R2, 2026-12-01:
  no factory-default fallback — a clean skip beats approximate data.)
- The system must not write the timeless flag for an Apple all-day event.
  Apple has no "no-time" events. The timeless flag is free for the Palm →
  Apple direction. (One exception: branch 3.2 of the decision tree.)

## Classification decision tree

For every push candidate, the rules below run in order. Rule 1 applies
before rule 2 and rule 3. Exactly one branch must hold. When the day frame
read failed (global law above), every all-day push candidate stops with
:day_frame_unavailable before this tree runs.

1. If the event carries a recurrence rule:

   1. If the rule is representable AND the event base fits one day:

      A "representable" rule uses a daily, weekly, monthly-by-day,
      monthly-by-date, or yearly frequency; the interval is 255 or less; a
      weekly rule selects weekdays only; a monthly-by-day rule selects one
      ordinal weekday (first to fourth, or last); a monthly-by-date rule
      selects one day of the month; a yearly rule repeats one date.
      "Fits one day" has the same meaning as in rule 3.1 (same-day pair, or
      an overnight pair with an end time before the begin time).

      The system writes a repeat record: the base pair per rule 2 or 3, plus
      the repeat fields. When the rule ends after N occurrences (COUNT), the
      system must compute the date of the Nth occurrence and must write it
      as the repeat end. When the Nth occurrence is beyond the date range of
      the device (1904 through 2031), the system must write the repeat end
      at 2031-12-31 and must return a warning carrying the full calendar
      event (collectable payload law, UI collection). When the rule ends by
      date, the repeat end is that
      date. When the rule has no end, repeat_forever is true. The system
      must write every exception date of the series. The record size of the
      device bounds the exception list: a record that does not fit fails the
      write, and the join row records the failure.

   2. If the rule is not representable — the rule uses an hourly or minutely
      frequency, or BYSETPOS, or more than one BYDAY ordinal ("2nd and 4th
      Tuesday"), or more than one BYMONTHDAY value, or a yearly rule with
      month and weekday combinations, or an interval above 255, or more
      than one recurrence rule (macOS EventKit exposes the rules as a
      list; a second rule has no representation on the device), or a
      monthly-by-date rule whose base day is 29, 30 or 31, or a yearly
      rule whose base date is February 29 (the device does not skip
      months that lack the day — it clamps the day to the month end, so
      the device would show occurrences the Apple series does not have;
      verified from the Palm SDK DateDB.c repeat paths. Engineer
      decision, VERIFY ruling 2026-12-18: refuse these shapes; future
      support that mirrors the Apple expansion is ticketed as #55) — OR
      the event spans more than one day and carries a recurrence rule
      (the device cannot repeat a multi-day span):

      The converter must return {:error, :unsupported_recurrence_rule,
      event} — the full calendar event as the payload (collectable payload
      law). Nothing is written. The
      worker logs the failure and returns the payload (a future UI shows the
      failed dates). The join row keeps rec_id 0, and the next sync retries.

2. If the event carries no recurrence rule and is an all-day event
   (isAllDay is true):

   1. If the event fits in one day: the system writes a timed record with
      begin = Day Start and end = Day End. The timeless flag stays false.

   2. If the event spans several days: the system writes the same Day Start
      to Day End pair with repeat type Daily, frequency 1, and repeat end =
      the last day of the event. Every day of the span shows the all-day
      record.

3. If the event carries no recurrence rule and is a timed event:

   1. If the event fits in one day: the system writes a plain record with
      begin and end from the event. "Fits one day" means: the end falls on
      the same date as the begin, or the end falls on the next date and the
      end time is before the begin time (the Palm overnight convention: the
      device reads an end before the begin as "next day").

   2. If the event spans more than one day beyond the overnight convention:
      the system writes a timeless record (timeless flag true) with repeat
      type Daily, frequency 1, and repeat end = the last day of the event.
      The system must log a warning. The device does not show the start and
      end times of this event. (Documented tradeoff, engineer decision: a
      clean "this happens on these days" beats distorted clock times.)

## Gaps and limits that live in this file

- Device timezone: not readable over the current NIF surface. Times are
  Mac-local. The device must run the same timezone as the Mac.
- Unrepresentable recurrence rules: skipped with
  :unsupported_recurrence_rule. The payload carries the full calendar event
  for a future cleanup UI.
- Multi-day timed events lose their clock times (branch 3.2, warned).
- Availability and attendees: no Palm concept, never propagated.
- Attachments: deferred to #37. Nothing in this contract syncs them.
- Category names cut to 15 characters can collide. Colliding calendars share
  one category. 16 slots exist. When all slots are taken, new calendars go
  to "Unfiled" with a warning.
- Encoding: a string that Codepagex cannot convert to ISO-8859-1 syncs with
  "?" in place of every character that does not convert, and the result
  carries a collectable :lossy_substitution warning (engineer decision R5,
  ratification session 2026-12-01). The current fallback — writing the
  unconverted string — violates the encoding law and is removed by this
  contract.
- A series with so many exceptions that the record exceeds the device record
  size fails the write. The join row records the failure.
- Server-backed calendar sources (iCloud, CalDAV) are unmeasured: the probe
  verified the /RID= encoding and the absence behavior on a local source
  only. The prefix-must-match guard keeps an unverified source safe: an
  unknown encoding degrades to standalone events, never to wrong exception
  dates.
- A recurrence expansion that disagrees with EventKit's writes a false
  exception for one sync. Fresh derivation self-heals it as soon as the
  occurrence is fetched again.

## Ratification record

Engineer review session 2026-12-01. All review questions answered:

1. **Description length** (R1): cut at 255 bytes with a warning. Fully
   verified across the whole chain: pilot-link packs the description with
   no cap and the wire format has none, but the Date Book application's
   own record layer enforces maxDescLen = 255 (tableMaxTextItemSize,
   fatal integrity error on a longer string — DateDB.c + Palm OS SDK
   Table.h). The note limit is 4096 (noteViewMaxLength); the existing
   4000-character cut is inside it. History: the first draft proposed the
   255 cut with an unverified justification, an intermediate revision
   removed the cap after checking only pilot-link (incomplete
   verification), and the engineer review round (hunk session, 2026-12-01)
   surfaced the device-app check that restored the cap.
2. **Day Start / Day End read failure** (R2): no factory-default fallback.
   All-day push candidates stop with :day_frame_unavailable, payload for
   UI collection, retried next sync.
3. **Pref constants** (R3): verified from the Date Book application source
   in docs/references/ — creator 'date' (sysFileCDatebook), pref ID 0x00,
   DatebookPreferenceType v4. The 'DB'/WPdaCreator line is the Fossil
   WristPDA special case and does not apply. The Garnet Calendar
   (Palm OS 5.2+) pref slot is probed on hardware during VERIFY; a wrong
   guess is safe via the R2 error path and the constants sit in one call
   site.
4. **COUNT clamping** (R4): clamp kept — repeat end at the last device date
   with a warning payload for UI collection.
5. **Unconvertible strings** (R5): lossy substitution. Characters without
   an ISO-8859-1 form become "?" — the event still syncs. The sync result
   carries a collectable warning with the :lossy_substitution flag plus
   the event headline and date for UI collection. The current UTF-8
   fallback is a contract violation and is removed. (Engineer decision,
   ratification session 2026-12-01.)

Status: RATIFIED — signed by the engineer, 2026-12-01, in the session
that opened BUILD ("use the laws.md to orchestrate a full ADP session",
ultrawork + ADP). The signature covers every law in this file including
R5, resolved in the same session. Implementation may start. Any law
change from here goes through the AMEND gate: a separate commit that
lands before the code it governs.

# Palm format reference sources

Vendored read-only copies of the authoritative sources used to verify the
datebook sync laws (`docs/contracts/datebook-one-way-parity/laws.md`).
These files are reference material only — nothing links against or imports
them.

## Provenance

| File | Source | License status |
|---|---|---|
| `palm-sdk/Datebook.h` | [PumpkinOS](https://github.com/migueletto/PumpkinOS) `src/DateBook/Datebook.h` — port of the original Palm OS SDK header | © Palm/Access originals; PumpkinOS redistribution |
| `palm-sdk/Datebook.c` | PumpkinOS `src/DateBook/Datebook.c` — Date Book app source (pref load/save: creator + pref ID `'DB'`) | same as above |
| `palm-sdk/DateBook2-Datebook.h` | PumpkinOS `src/DateBook2/Datebook.h` | same as above |
| `palm-sdk/DateBook2-Datebook.c` | PumpkinOS `src/DateBook2/Datebook.c` — confirms the identical pref path (sysFileCDatebook, pref ID 0x00) in the Calendar-era app | same as above |
| `palm-sdk/DateDB.h` | PumpkinOS `src/DateBook/DateDB.h` — Date Book record layer header | same as above |
| `palm-sdk/DateDB.c` | PumpkinOS `src/DateBook/DateDB.c` — Date Book record layer: pack/unpack with fatal integrity checks (`maxDescLen`, `maxNoteLen`), `ApptAddException` (single-occurrence delete = exception list + in-place re-write) | same as above |
| `palm-sdk/Table.h` | PumpkinOS `src/PalmOS/Core/UI/Table.h` — `tableMaxTextItemSize = 255` (the Date Book Day View is a UI table; this is `maxDescLen`) | same as above |
| `palm-sdk/UIResources.h` | PumpkinOS `src/PalmOS/Core/UI/UIResources.h` — `noteViewMaxLength = 4096` (this is `maxNoteLen`) | same as above |
| `pilot-link/pi-datebook.h` | [pilot-link](https://github.com/desrod/pilot-link) `include/pi-datebook.h` — DateBook DB struct + repeat/alarm enums | pilot-link (LGPL) |
| `pilot-link/pi-datebook.c` | pilot-link `libpisock/datebook.c` — pack/unpack wire format (byte sizes) | same as above |
| `pilot-link/pi-appinfo.h` | pilot-link `include/pi-appinfo.h` — CategoryAppInfo layout (16 slots, 15 chars + null, unique IDs) | same as above |
| `pilot-link/pi-calendar.h` | pilot-link `include/pi-calendar.h` — CalendarDB-PDat struct (location, tz, blob) | same as above |
| `pilot-link/pi-calendar.c` | pilot-link `libpisock/calendar.c` — CalendarDB-PDat pack/unpack | same as above |

## Facts pinned by these sources (issue #54)

- Repeat types: None / Daily / Weekly / MonthlyByDay / MonthlyByDate / Yearly
  (`pi-datebook.h` `enum repeatTypes`)
- DayOfMonthType: 1st–4th + Last, Sun–sat (35 values, `pi-datebook.h`)
- Alarm units: minutes / hours / days; advance one byte (`pi-datebook.h`)
- `repeatFrequency` is one byte on the wire (`pi-datebook.c` pack)
- Exception count is a uint16, each exception a 2-byte packed date
  (`pi-datebook.c`)
- Date Book preferences: `DatebookPreferenceType` with `dayStartHour` /
  `dayEndHour` (hour granularity); saved pref read via
  `PrefGetAppPreferences(sysFileCDatebook, datebookPrefID, …)` where
  `datebookPrefID = 0x00`, struct version 4 (`Datebook.h:73-74` +
  `Datebook.c:445-451`). The `WPdaCreator` / `'DB'` line is the Fossil
  WristPDA special case (guarded by `#if WRISTPDA`) — not applicable to
  Palm handhelds.
- CalendarDB-PDat (Palm OS 5.2+, `pi-calendar.h`): native `location`,
  `blob` slots, `tz` (pilot-link writes ours as NULL)

- Category AppInfo: 16 slots of 15 characters + null, unique IDs per slot
  (device-side 0–127), rename flags (`pi-appinfo.h` `CategoryAppInfo_t`)
- Packed date word: 2 bytes — 7 bits year from 1904, 4 bits month, 5 bits
  day; representable range 1904–2031 (`pi-datebook.c` pack/unpack; used by
  begin, repeat end and exceptions)
- Description and note: variable-length strings in the record format —
  pilot-link packs them with no cap. But the Date Book application's
  record layer enforces device-side limits with fatal integrity checks
  (`ErrFatalDisplayIf` in `DateDB.c` ApptPack): description
  `maxDescLen = tableMaxTextItemSize = 255` bytes (`Table.h:29`), note
  `maxNoteLen = noteViewMaxLength = 4096` bytes (`UIResources.h:232`).
  A longer string crashes the device application when it opens the day
  that holds the record — the cap is the application's, not the format's.
- Single-occurrence delete on the device: the Date Book app itself calls
  `ApptAddException` (DateDB.c:856) — appends the date to the record's
  exception list and re-writes the record in place. There is no simpler
  platform primitive; the sync law mirrors the device's own semantics.

Do not edit these files. Refresh by re-fetching from the sources above.

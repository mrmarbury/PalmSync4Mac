defmodule PalmSync4Mac.Comms.Pidlp.DatebookAppointment do
  @moduledoc """
  Elixir struct that mirrors the Palm DateBook Appointment_t
  """

  use TypedStruct

  require Logger

  alias PalmSync4Mac.Comms.Pidlp.AlarmAdvanceUnit
  alias PalmSync4Mac.Comms.Pidlp.DayOfMonthType
  alias PalmSync4Mac.Comms.Pidlp.RepeatType
  alias PalmSync4Mac.Comms.Pidlp.TM
  alias PalmSync4Mac.Entity.EventKit.CalendarEvent
  alias PalmSync4Mac.EventKit.RecurrenceMapper
  alias PalmSync4Mac.Utils.AlarmPicker
  alias PalmSync4Mac.Utils.Iso88591
  alias PalmSync4Mac.Utils.TmDate
  alias PalmSync4Mac.Utils.TMTime

  # The device's date word holds 1904 through 2031 (7 bits of year counted
  # from 1904, 4 bits of month, 5 bits of day — verified against the
  # pilot-link pack/unpack code). Every date this module emits — begins,
  # repeat ends, exception dates — stays inside the range; dates that
  # cannot, stop the write with :date_out_of_device_range.
  @device_min ~D[1904-01-01]
  @device_max ~D[2031-12-31]

  typedstruct do
    plugin(TypedStructLens)
    plugin(TypedStructNimbleOptions)

    field(:event, boolean(), default: false, doc: "True if this is a timeless event")

    field(:begin, TM.t(),
      default: TMTime.unix_to_tm(DateTime.utc_now() |> DateTime.to_unix()),
      doc: "Start time of the appointment as a TM struct. Default is current time"
    )

    field(:end, TM.t(),
      default: TMTime.unix_to_tm(DateTime.utc_now() |> DateTime.to_unix()),
      doc: "End time of the appointment as a TM struct. Default is current time"
    )

    field(:alarm, boolean(), default: false, doc: "True if this appointment has an alarm")

    field(:alarm_advance, non_neg_integer(),
      default: 0,
      doc: "Alarm advance time by X units. Default is 0"
    )

    # The three enum-typed fields below carry the INTEGER wire values, not
    # the enum modules' type unions: every write path stores `.value()`
    # integers (the mapper's fields_of/1 clauses, unit_to_advance_value/1,
    # and the struct defaults), the NIF copies each integer into the C
    # Appointment_t enum field untranslated (pidlp.c assigns
    # `pilot_appointment.repeatDay = appointment.repeat_day` and its
    # CalendarDB twin), and pilot-link packs the raw enum number onto the
    # wire. The ranges are verified against the vendored pilot-link
    # reference pi-datebook.h: `enum alarmTypes { advMinutes, advHours,
    # advDays }` is 0..2 and `enum repeatTypes` is 0..5 (repeatNone
    # through repeatYearly), matching this project's Elixir enums
    # exactly. For repeat_day the stored values are the Elixir
    # DayOfMonthType slots 0..34 (FirstSun=0 .. LastSat=34) and the
    # monthly-by-date family's day number 1..28 (capped by the
    # ruling-1 refusal), a subset of the same range. The DayOfMonthType
    # numbering MATCHES the wire because the engineer ruled on
    # 2026-12-18 (task fix-d, Refs: #54) that the enum be renumbered
    # 0-based to match pi-datebook.h exactly: the enum had been 1-based
    # (FirstSun=1 .. LastSat=35), which wrote every monthly-by-day
    # record one weekday off on the device — the device decodes the
    # byte with its own arithmetic (DateDB.c UnDayOfMonth: weekday =
    # byte % 7 with Sunday=0, week = byte / 7 with week 4 meaning the
    # last) and byte 35 decoded as a fifth-week date the device never
    # produces. The exhaustive device-oracle test
    # (test/palmsync4mac/comms/pidlp/day_of_month_type_test.exs) now
    # pins every slot against that decode.
    field(:alarm_advance_units, 0..2,
      default: AlarmAdvanceUnit.Minutes.value(),
      doc:
        "Alarm advance units as its integer wire value (0=Minutes, 1=Hours, 2=Days, per pi-datebook.h enum alarmTypes). Default is Minutes"
    )

    field(:repeat_type, 0..5,
      default: RepeatType.None.value(),
      doc:
        "Repeat type as its integer wire value (0=None .. 5=Yearly, per pi-datebook.h enum repeatTypes). Default is None"
    )

    field(:repeat_forever, boolean(),
      default: false,
      doc: "True if this appointment repeats forever. Default is false"
    )

    field(:repeat_end, TM.t(),
      default: TMTime.unix_to_tm(DateTime.utc_now() |> DateTime.to_unix()),
      doc: "End time of the repeat as a TM struct. Default is current time"
    )

    field(:repeat_frequency, non_neg_integer(),
      default: 0,
      doc: "Repeat frequency, i.e. how many times to repeat. Default is 0"
    )

    field(:repeat_day, 0..34,
      default: DayOfMonthType.FirstSun.value(),
      doc:
        "Repeat day as its integer wire value: the DayOfMonthType ordinal-weekday slots 0..34 (FirstSun=0 .. LastSat=34, matching the device's own decode); the monthly-by-date family stores its day number 1..28, a subset. Default is FirstSun"
    )

    field(:repeat_days, list(non_neg_integer()),
      default: [0, 0, 0, 0, 0, 0, 0],
      doc: "Days of the week to repeat. List of 7 integers for Sun-Sat"
    )

    field(:repeat_weekstart, non_neg_integer(),
      default: 0,
      doc: "Start of the week as an integer, where 0 is Sunday. Default is 0"
    )

    field(:exceptions_count, non_neg_integer(),
      default: 0,
      doc: "Number of exceptions. Default is 0"
    )

    field(:exceptions_actual, list(TM.t()),
      default: [],
      doc: "List of exceptions as TM structs. Default is empty list"
    )

    field(:description, String.t(),
      default: "",
      enforce: true,
      doc: "Description text of the appointment. Must be set"
    )

    field(:note, String.t(),
      default: "",
      doc:
        "Note text of the appointment. Default is empty string which becomes NULL in C and therefore won't create a note on the Palm device"
    )

    field(:location, String.t(),
      default: "",
      doc: "Location of the appointment"
    )

    field(:rec_id, non_neg_integer(),
      default: 0,
      doc:
        "The record id of the palm record. If the record is new, this will be zero by default. After writing the appointment to the palm it has a rec_id which should be used when referring to that appointment later"
    )

    field(:category, non_neg_integer(),
      default: 0,
      doc:
        "Palm category id 0-15 that the record is written into (the low bits of the record attributes byte). 0 means \"Unfiled\". The sync sets it from the category that matches the name of the Apple calendar of the event"
    )
  end

  # The conversion context the sync worker builds per device: which Date
  # Book flavor the record targets (the Palm OS 5.2 rom_version split) and
  # the Day Start / Day End hours read once per sync from the device's Date
  # Book preferences. A nil hour means the preference read failed or found
  # no preference — the all-day conversion refuses to run on a nil frame
  # rather than guessing one (engineer decision R2).
  @type conversion_ctx :: %{
          device_kind: :calendar | :datebook,
          day_start_hour: non_neg_integer() | nil,
          day_end_hour: non_neg_integer() | nil
        }

  # Collectable payloads for the future cleanup UI (the contract's UI
  # collection law): every warning and error carries the full stored
  # CalendarEvent — the collectable payload law (engineer decision,
  # 2026-12-02) — so a future UI can show and repair everything about a
  # failed or warned event without a re-fetch. The flag/reason sets are
  # the contract's named atoms; each one is documented in user-facing
  # prose in docs/datebook-sync-errors.md. Worker-level errors that name
  # no single event (:calendar_db_unavailable) keep their bare shape and
  # never pass through here.
  @type sync_warning :: %{
          flag: :lossy_substitution | :count_clamped | :repeat_end_clamped,
          event: CalendarEvent.t()
        }

  @type sync_reason ::
          :day_frame_unavailable
          | :unsupported_recurrence_rule
          | :date_out_of_device_range

  # The appointment type is referenced as t() — the bare alias form
  # DatebookAppointment.t() never gets alias-expanded into the beam's spec
  # chunk, which made mix dialyzer report an unknown type here (issue #50).
  @doc """
  Converts a stored Apple calendar event into the Palm Date Book record.

  Implements the datebook one-way parity contract's classification decision
  tree: the recurrence branch first (delegating rule representability to
  PalmSync4Mac.EventKit.RecurrenceMapper), then the all-day branches, then
  the timed branches. Returns the record plus any collectable warnings, or
  a named error payload — nothing is produced when the conversion stops;
  the caller logs the failure and records it in the join row.
  """
  @spec from_calendar_event(CalendarEvent.t(), non_neg_integer(), conversion_ctx()) ::
          {:ok, t(), [sync_warning()]} | {:error, sync_reason(), CalendarEvent.t()}
  def from_calendar_event(%CalendarEvent{} = event, rec_id \\ 0, ctx) when is_map(ctx) do
    headline = event.title || ""

    # The port delivers ISO8601 UTC instants; every span date in this
    # converter comes from the Mac-local broken-down time (the E2
    # resolution — TMTime's system-tz path), never from the raw UTC
    # calendar dates. A Mac in a positive-offset zone holds its local
    # midnights on the previous UTC date, so raw-UTC arithmetic would
    # shift every all-day span by a day.
    begin_tm = TMTime.unix_to_tm(DateTime.to_unix(event.start_date))
    end_tm = TMTime.unix_to_tm(DateTime.to_unix(event.end_date))
    base_date = TmDate.date_of(begin_tm)
    end_date = TmDate.date_of(end_tm)

    with :ok <- check_base_range(event, base_date),
         :ok <- check_day_frame(event, ctx),
         {:ok, plan, warnings} <-
           plan_branch(event, ctx, begin_tm, end_tm, base_date, end_date, headline),
         {:ok, strings, lossy?} <- encode_strings(event, ctx, headline) do
      # The collectable payload law: every warning entry carries the full
      # stored event, whatever internal shape the mapper used for it.
      warnings = Enum.map(warnings, &%{flag: &1.flag, event: event})

      warnings =
        if lossy?,
          do: warnings ++ [%{flag: :lossy_substitution, event: event}],
          else: warnings

      {:ok, build_record(event, rec_id, strings, plan), warnings}
    end
  end

  ## Range and day-frame gates (run before the decision tree)

  # The device stores a date as one 2-byte word holding 1904 through 2031;
  # a record whose begin sits outside that range cannot exist on the device
  # at all, so the write stops with the named error instead of producing a
  # record the device cannot hold (A5).
  defp check_base_range(%CalendarEvent{} = event, base_date) do
    if in_device_range?(base_date) do
      :ok
    else
      {:error, :date_out_of_device_range, event}
    end
  end

  defp check_repeat_end_range(%CalendarEvent{} = event, date) do
    if in_device_range?(date) do
      :ok
    else
      {:error, :date_out_of_device_range, event}
    end
  end

  defp in_device_range?(%Date{} = date) do
    Date.compare(date, @device_min) != :lt and Date.compare(date, @device_max) != :gt
  end

  # R2: a missing Day Start or Day End must stop every all-day push
  # candidate before the decision tree runs — no factory-default
  # fallback, because a guessed frame would place every all-day record at
  # a wrong hour with nothing to find it by. A clean skip beats
  # approximate data; the failed join row keeps rec_id 0 and the next
  # sync retries. Timed events never need the frame and are unaffected.
  defp check_day_frame(%CalendarEvent{} = event, ctx) do
    if event.is_all_day and (is_nil(ctx.day_start_hour) or is_nil(ctx.day_end_hour)) do
      {:error, :day_frame_unavailable, event}
    else
      :ok
    end
  end

  ## The decision tree — rule 1 before rule 2 before rule 3, one branch

  defp plan_branch(event, ctx, begin_tm, end_tm, base_date, end_date, headline) do
    cond do
      event.recurrence_rule ->
        recurrence_plan(event, ctx, begin_tm, end_tm, base_date, end_date, headline)

      event.is_all_day ->
        all_day_plan(event, ctx, begin_tm, base_date, end_date, headline)

      true ->
        timed_plan(event, begin_tm, end_tm, base_date, end_date, headline)
    end
  end

  # Branch 1: the event carries a recurrence rule. The multi-RRULE gate
  # runs FIRST (amended branch 1.2): macOS EventKit exposes rules as a list
  # and the stored multi_recurrence_rule boolean reports more than one — a
  # second rule has no device representation, and the single serialized rule
  # alone would be a partial series, so the write stops without ever
  # asking the mapper. Then the base must fit one day (the device cannot
  # repeat a multi-day span), and only then does the mapper classify the
  # one rule.
  defp recurrence_plan(event, ctx, begin_tm, end_tm, base_date, end_date, headline) do
    cond do
      event.multi_recurrence_rule ->
        {:error, :unsupported_recurrence_rule, event}

      not fits_one_day?(event, begin_tm, end_tm, base_date, end_date) ->
        {:error, :unsupported_recurrence_rule, event}

      true ->
        case RecurrenceMapper.classify(event.recurrence_rule, base_date, headline) do
          {:ok, repeat_fields, rule_warnings} ->
            {pair_begin, pair_end} = base_pair(event, ctx, begin_tm, end_tm)

            {:ok,
             %{
               begin: pair_begin,
               end: pair_end,
               timeless: false,
               repeat: repeat_fields,
               exceptions: exception_tms(event.exception_dates, headline)
             }, rule_warnings}

          # The mapper reports with its own internal headline/date shape;
          # the collectable payload law re-wraps every error as
          # {:error, reason, event} before it leaves the converter.
          {:error, %{reason: :unsupported_recurrence_rule}} ->
            {:error, :unsupported_recurrence_rule, event}
        end
    end
  end

  # Branch 2: an all-day event without a rule. Apple serializes all-day
  # ends exclusively — a single-day event ends at the next midnight — so
  # the instant span in days is exactly the number of days the record
  # shows.
  defp all_day_plan(event, ctx, begin_tm, base_date, end_date, _headline) do
    if Date.diff(end_date, base_date) <= 1 do
      # 2.1: a timed record spanning Day Start to Day End at minute 00 on
      # the one day. The timeless flag stays false — Apple has no "no-time"
      # events; the flag belongs to branch 3.2 only.
      {pair_begin, pair_end} = day_frame_pair(begin_tm, ctx)

      {:ok,
       %{
         begin: pair_begin,
         end: pair_end,
         timeless: false,
         repeat: plain_repeat(base_date),
         exceptions: []
       }, []}
    else
      # 2.2: the same Day Start to Day End pair repeats daily so every day
      # of the span shows the record; the repeat end is the LAST SHOWN day,
      # the day before the exclusive end instant.
      last_shown = Date.add(end_date, -1)

      with :ok <- check_repeat_end_range(event, last_shown) do
        {pair_begin, pair_end} = day_frame_pair(begin_tm, ctx)

        {:ok,
         %{
           begin: pair_begin,
           end: pair_end,
           timeless: false,
           repeat: daily_repeat(last_shown),
           exceptions: []
         }, []}
      end
    end
  end

  # Branch 3: a timed event without a rule. "Fits one day" is the Palm
  # overnight convention: the end on the same date, or on the next date
  # with the end time before the begin time (the device reads an
  # end-before-begin pair as next day).
  defp timed_plan(%CalendarEvent{} = event, begin_tm, end_tm, base_date, end_date, headline) do
    if fits_one_day?(%{is_all_day: false}, begin_tm, end_tm, base_date, end_date) do
      {:ok,
       %{
         begin: begin_tm,
         end: end_tm,
         timeless: false,
         repeat: plain_repeat(base_date),
         exceptions: []
       }, []}
    else
      # 3.2: the documented tradeoff — the device cannot repeat a span
      # with clock times, so the record becomes timeless ("this happens on
      # these days") with a daily repeat ending on the event's last day.
      Logger.warning(
        "Event #{inspect(headline)} on #{base_date} spans more than one day; " <>
          "writing a timeless daily record without clock times"
      )

      with :ok <- check_repeat_end_range(event, end_date) do
        {:ok,
         %{
           begin: begin_tm,
           end: end_tm,
           timeless: true,
           repeat: daily_repeat(end_date),
           exceptions: []
         }, []}
      end
    end
  end

  # The base pair branch 1 writes per rule 2 or 3: an all-day event's
  # record runs Day Start to Day End on the base date; a timed event keeps
  # its own clock times, overnight pairs included.
  defp base_pair(event, ctx, begin_tm, end_tm) do
    if event.is_all_day, do: day_frame_pair(begin_tm, ctx), else: {begin_tm, end_tm}
  end

  defp day_frame_pair(begin_tm, ctx) do
    {
      %{begin_tm | tm_hour: ctx.day_start_hour, tm_min: 0, tm_sec: 0},
      %{begin_tm | tm_hour: ctx.day_end_hour, tm_min: 0, tm_sec: 0}
    }
  end

  defp fits_one_day?(event, begin_tm, end_tm, base_date, end_date) do
    if event.is_all_day do
      # The all-day exclusive-end convention: an instant span of one day
      # shows the record on exactly one day.
      Date.diff(end_date, base_date) <= 1
    else
      Date.compare(end_date, base_date) == :eq or
        (Date.diff(end_date, base_date) == 1 and
           seconds_of_day(end_tm) < seconds_of_day(begin_tm))
    end
  end

  ## Repeat field shapes (the mapper's map shape, for the non-mapper branches)

  # A non-repeating record still gets an explicit repeat end from the
  # begin: the struct default is the conversion moment ('now'), and a
  # record that silently carried it would misstate the series. The device
  # ignores repeatEnd for a None repeat type; what matters is that no
  # produced record ever carries a wall-clock default.
  defp plain_repeat(end_date) do
    %{
      repeat_type: RepeatType.None.value(),
      repeat_frequency: 0,
      repeat_days: [0, 0, 0, 0, 0, 0, 0],
      repeat_day: DayOfMonthType.FirstSun.value(),
      repeat_weekstart: 0,
      repeat_forever: false,
      repeat_end: end_date
    }
  end

  # The branch 2.2 / 3.2 span shape: daily at frequency 1, ending on the
  # last day of the span so every day in between shows the record.
  defp daily_repeat(last_day) do
    %{plain_repeat(last_day) | repeat_type: RepeatType.Daily.value(), repeat_frequency: 1}
  end

  # Branch 1.1's exception law: every exception date of the series must
  # ride the record so a deleted single occurrence stays deleted on the
  # device. A date outside the device range is skipped and logged (A6) —
  # the record's date word cannot hold it, and dropping only those dates
  # keeps the rest of the series' deletions intact.
  defp exception_tms(nil, _headline), do: []

  defp exception_tms(dates, headline) do
    Enum.flat_map(dates, fn date ->
      if in_device_range?(date) do
        [date_to_tm(date)]
      else
        Logger.warning(
          "Skipping exception date #{date} of #{inspect(headline)}: " <>
            "outside the device date range"
        )

        []
      end
    end)
  end

  ## Strings: R5 encoding, the note law, the description cap

  defp encode_strings(event, ctx, headline) do
    {description, title_lossy?} = encoded(event.title || "")
    description = cut_description(description, headline)

    # The note is assembled in the law's order — event note, URL line,
    # location line (pre-5.2 devices only) — and cut at 4000 characters,
    # which keeps every note under the device app's fatal 4096 check.
    raw_note = assemble_note(event, ctx) |> String.slice(0, 4000)
    {note, note_lossy?} = encoded(raw_note)

    # The location never disappears without a trace: CalendarDB devices
    # carry it in the native field; DatebookDB devices have no such field,
    # so it rides the note instead and the record's location stays empty.
    {location, location_lossy?} =
      if ctx.device_kind == :calendar do
        encoded(event.location || "")
      else
        {"", false}
      end

    {:ok, %{description: description, note: note, location: location},
     title_lossy? or note_lossy? or location_lossy?}
  end

  defp assemble_note(event, ctx) do
    location_line =
      if ctx.device_kind == :datebook and event.location not in [nil, ""] do
        ["Location: #{event.location}"]
      else
        []
      end

    [event.notes, if(event.url, do: "URL: #{event.url}")]
    |> Enum.reject(&is_nil/1)
    |> Enum.concat(location_line)
    |> Enum.join("\n")
  end

  # R5 lives in PalmSync4Mac.Utils.Iso88591 now: the same lossy
  # substitution serves the event strings here and the calendar (category)
  # names in the sync worker. The converter still reports the lossy flag so
  # exactly one :lossy_substitution warning is collected per event.
  defp encoded(string) do
    Iso88591.encode_lossy(string)
  end

  # The Date Book application's own record layer enforces maxDescLen = 255
  # bytes as a fatal integrity check — a longer description crashes the
  # device app the moment it opens that day (DateDB.c ApptPack, Palm OS SDK
  # Table.h). The cut runs on the ENCODED string: ISO-8859-1 is
  # single-byte, so a byte cut can never split a source character.
  defp cut_description(description, headline) do
    if byte_size(description) > 255 do
      Logger.warning(
        "Description of #{inspect(headline)} exceeds 255 bytes; cut to the device limit"
      )

      binary_part(description, 0, 255)
    else
      description
    end
  end

  ## Record assembly

  defp build_record(event, rec_id, strings, plan) do
    pick = Application.fetch_env!(:palm_sync_4_mac, :pick_alarm)
    {alarm, advance, unit} = AlarmPicker.to_palm_alarm(event.alarms_seconds, pick_alarm: pick)

    %__MODULE__{
      description: strings.description,
      begin: plan.begin,
      end: plan.end,
      note: strings.note,
      location: strings.location,
      # The timeless flag is branch 3.2's shape alone — never the old
      # start == end heuristic, and never an Apple all-day event.
      event: plan.timeless,
      alarm: alarm,
      alarm_advance: advance,
      alarm_advance_units: unit_to_advance_value(unit),
      repeat_type: plan.repeat.repeat_type,
      repeat_frequency: plan.repeat.repeat_frequency,
      repeat_days: plan.repeat.repeat_days,
      repeat_day: plan.repeat.repeat_day,
      repeat_weekstart: plan.repeat.repeat_weekstart,
      repeat_forever: plan.repeat.repeat_forever,
      repeat_end: date_to_tm(plan.repeat.repeat_end),
      exceptions_count: length(plan.exceptions),
      exceptions_actual: plan.exceptions,
      rec_id: rec_id
    }
  end

  @spec unit_to_advance_value(AlarmPicker.unit()) :: 0 | 1 | 2
  defp unit_to_advance_value(:minutes), do: AlarmAdvanceUnit.Minutes.value()
  defp unit_to_advance_value(:hours), do: AlarmAdvanceUnit.Hours.value()
  defp unit_to_advance_value(:days), do: AlarmAdvanceUnit.Days.value()

  ## Small helpers

  # The record's date word packs year/month/day only, so repeat ends and
  # exception dates travel as midnight TMs (tm_mon 0-based, tm_year since
  # 1900 — the C struct tm convention, enforced by the TM struct).
  defp date_to_tm(%Date{} = date),
    do: %TM{tm_year: date.year - 1900, tm_mon: date.month - 1, tm_mday: date.day}

  defp seconds_of_day(%TM{} = tm), do: tm.tm_hour * 3600 + tm.tm_min * 60 + tm.tm_sec
end
